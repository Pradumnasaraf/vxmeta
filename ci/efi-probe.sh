#!/usr/bin/env bash
# Boots a stock Debian cloud image as an efi machine with no cloud-init seed, and records
# what cloud-init looks for: the serial console for three minutes, and every packet the
# machine sends to 169.254.169.254. It answers whether a metadata service at that address
# would be asked at all, before one exists.
#
# Needs vx signed in (VIRTAX_API, VIRTAX_API_KEY). Run cluster-up.sh first. Writes
# console.log and imds.pcap.txt to OUT (default ./out).
set -euo pipefail

readonly image=https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.raw
readonly name=probe-1
readonly out=${OUT:-$PWD/out}

group() { echo "::group::$*"; }
endgroup() { echo "::endgroup::"; }

mkdir -p "$out"

group "disk"
net=$(vx network create --name probe --json | jq -r .id)
boot=$(vx disk from-url "$image" --name "$name-boot" --json | jq -r .id)
vx disk wait "$boot"
vx disk grow "$boot" 8G
endgroup

group "boot with no seed"
sudo timeout 200 tcpdump -lni any host 169.254.169.254 >"$out/imds.pcap.txt" 2>/dev/null &
tcpdump_pid=$!
machine=$(vx machine create "$boot" --kind efi --name "$name" --cpus 2 --memory 2G \
	--net "eth0=$net" --wait --json | jq -r .id)
echo "machine=$machine"
# console wants a terminal; script gives it one and keeps a copy of what it prints.
timeout 180 script -qfec "vx machine console $machine" /dev/null </dev/null >"$out/console.log" || true
wait "$tcpdump_pid" || true
endgroup

group "what cloud-init did"
grep -a -i -E 'cloud-init|datasource|ds-identify|169\.254\.169\.254|ec2|nocloud' "$out/console.log" | head -60 || true
endgroup

packets=$(grep -c . "$out/imds.pcap.txt" || true)
{
	echo "packets to 169.254.169.254 in 200 s: $packets"
	head -5 "$out/imds.pcap.txt"
} | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
