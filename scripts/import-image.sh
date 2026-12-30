#!/usr/bin/env bash
# Makes a disk an efi machine can boot from a qcow2 cloud image, such as Ubuntu's, and
# prints its id. Usage: import-image.sh URL NAME [GIB]
#
# `vx disk from-url` stores the bytes it is sent, so it boots only raw images, and fetches
# only from public addresses; Ubuntu publishes qcow2. Instead of converting the image
# elsewhere and serving it from a public address, a short-lived alpine machine downloads
# it and writes it, converted to raw, onto a new disk of GIB GiB (default 10). cloud-init
# grows the root partition to fill the disk at first boot.
#
# Needs vx signed in. The maker downloads the image itself, so it gets a network of its
# own that lets it out, removed with it.
set -euo pipefail

readonly url=${1:?usage: import-image.sh URL NAME [GIB]}
readonly name=${2:?usage: import-image.sh URL NAME [GIB]}
readonly gib=${3:-10}
# The download goes to a scratch disk of its own size, so the maker tells the two apart by
# size; the maker's own boot disk is only as large as the alpine image.
readonly scratch_gib=4
((gib != scratch_gib)) || { echo "the image disk must not be ${scratch_gib} GiB" >&2; exit 2; }

disk=$(vx disk create "${gib}G" --name "$name" --json | jq -r .id)
scratch=$(vx disk create "${scratch_gib}G" --name "$name-scratch" --json | jq -r .id)
boot=$(vx disk from-image docker.io/library/alpine:3.21 --name "$name-maker-boot" --json | jq -r .id)
net=$(vx network create --name "$name-maker" --json | jq -r .id)
for d in "$disk" "$scratch" "$boot"; do vx disk wait "$d" >&2; done

maker=$(vx machine create "$boot" --name "$name-maker" --memory 1G \
	--block "image=$disk" --block "scratch=$scratch:/scratch" --net "eth0=$net" \
	--wait --json -- sleep 1800 | jq -r .id)

# The maker, its boot disk, the scratch disk and the network go when it is done; the
# image disk stays.
cleanup() {
	vx machine stop "$maker" --force --wait >/dev/null 2>&1 || true
	vx machine remove "$maker" --disks boot >/dev/null 2>&1 || true
	vx disk remove "$scratch" >/dev/null 2>&1 || true
	vx network remove "$net" >/dev/null 2>&1 || true
}
trap cleanup EXIT

# 512-byte sectors in GIB GiB, as /sys/block/*/size counts them.
sectors=$((gib * 1024 * 1024 * 2))
vx machine exec "$maker" --no-terminal -- sh -euc "
	dev=\$(for d in /sys/block/vd*; do
		[ \$(cat \$d/size) -eq $sectors ] && echo /dev/\${d##*/}
	done | head -n 1)
	[ -n \"\$dev\" ] || { echo 'no ${gib} GiB disk in the maker' >&2; exit 1; }
	apk add --no-cache -q qemu-img curl
	curl -fsSL -o /scratch/image '$url'
	qemu-img convert -O raw /scratch/image \"\$dev\"
	sync
" >&2

echo "$disk"
