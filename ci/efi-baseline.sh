#!/usr/bin/env bash
# Boots a Debian cloud image as an efi machine the way virtax documents it today
# (docs: build/efi): a cloud-init seed ISO built for this one machine and served over
# HTTP, then SSH through a public port. It prints how long the machine took from
# create to SSH, the number vxmeta is measured against.
#
# Needs vx signed in (VIRTAX_API, VIRTAX_API_KEY) and HOST_ADDR, the address the
# worker and this script reach this host at. Run cluster-up.sh first.
set -euo pipefail

readonly image=https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.raw
readonly name=baseline-1
readonly http_port=8099
readonly scratch=$(mktemp -d)

cleanup() {
	[[ -n ${http_pid:-} ]] && kill "$http_pid" 2>/dev/null
	rm -rf "$scratch"
}
trap cleanup EXIT

group() { echo "::group::$*"; }
endgroup() { echo "::endgroup::"; }

group "seed"
sudo apt-get install -y -qq genisoimage >/dev/null
cat >"$scratch/meta-data" <<EOF
instance-id: $name
local-hostname: $name
EOF
cat >"$scratch/user-data" <<EOF
#cloud-config
ssh_authorized_keys:
  - $(<~/.ssh/id_ed25519.pub)
EOF
genisoimage -quiet -output "$scratch/seed.iso" -volid cidata -joliet -rock \
	"$scratch/user-data" "$scratch/meta-data"
python3 -m http.server "$http_port" --bind "$HOST_ADDR" --directory "$scratch" >/dev/null 2>&1 &
http_pid=$!
endgroup

group "disks"
net=$(vx network create --name baseline --json | jq -r .id)
boot=$(vx disk from-url "$image" --name "$name-boot" --json | jq -r .id)
seed=$(vx disk from-url "http://$HOST_ADDR:$http_port/seed.iso" --name "$name-seed" --json | jq -r .id)
vx disk wait "$boot"
vx disk wait "$seed"
vx disk grow "$boot" 8G
endgroup

group "machine"
range=$(vx range list --json | jq -r '.ranges[] | select(.use == "ports") | .name' | head -n 1)
start=$(date +%s.%N)
machine=$(vx machine create "$boot" --kind efi --name "$name" --cpus 2 --memory 2G \
	--block "seed=$seed" --net "eth0=$net" --wait --json | jq -r .id)
port_id=$(vx port allocate "$range" tcp --to "$machine:eth0:22" --json | jq -r .id)
port=$(vx port get "$port_id" --json | jq -r .port)
echo "machine=$machine port=$port"
endgroup

group "wait for ssh"
ssh_opts=(-o BatchMode=yes -o ConnectTimeout=2 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -p "$port")
deadline=$((SECONDS + 300))
until ssh "${ssh_opts[@]}" "debian@$HOST_ADDR" true 2>/dev/null; do
	if ((SECONDS > deadline)); then
		echo "no SSH after 300 s" >&2
		exit 1
	fi
	sleep 1
done
seconds=$(echo "$(date +%s.%N) - $start" | bc)
ssh "${ssh_opts[@]}" "debian@$HOST_ADDR" 'hostname; cat /etc/machine-id'
endgroup

printf 'efi machine from create to SSH, documented way: %.1f s\n' "$seconds" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
