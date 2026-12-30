#!/usr/bin/env bash
# Boots a stock Debian cloud image as an efi machine with vxmeta's shared seed, then forks
# it and checks that every fork renewed what must be unique: instance id, /etc/machine-id,
# SSH host key and host name. Prints the timings to the job summary.
#
# Needs vx signed in and HOST_ADDR. Run cluster-up.sh and vxmeta-up.sh first.
set -euo pipefail

# The image to boot: IMAGE_URL, its FORMAT (raw or qcow2) and the user its cloud-init makes
# (GUEST_USER). Debian 12 unless given.
readonly image=${IMAGE_URL:-https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.raw}
readonly format=${FORMAT:-raw}
readonly guest_user=${GUEST_USER:-debian}
readonly forks=${FORKS:-3}
summary=${GITHUB_STEP_SUMMARY:-/dev/stdout}

group() { echo "::group::$*"; }
endgroup() { echo "::endgroup::"; }
fail() {
	echo "::error::$*"
	exit 1
}
now() { date +%s.%N; }
since() { printf '%.1f' "$(echo "$(now) - $1" | bc)"; }

# The runner cannot reach its own public ports (a connection to one is refused on the host
# itself), and a machine reaches its network's machines directly. So every check runs from a
# small alpine machine on the same network, over SSH to the machine's own address.
ssh_opts=(-o BatchMode=yes -o ConnectTimeout=2 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -i /root/.ssh/id_ed25519)

# start_jump NETWORK: the machine the checks run from.
start_jump() {
	local boot
	boot=$(vx disk from-image docker.io/library/alpine:3.21 --name jump-boot --json | jq -r .id)
	vx disk wait "$boot" >&2
	jump=$(vx machine create "$boot" --name jump --net "eth0=$1" --wait --json -- sleep 3600 | jq -r .id)
	vx machine exec "$jump" --no-terminal -- apk add --no-cache -q openssh-client >&2
	vx machine exec "$jump" --no-terminal -- mkdir -p /root/.ssh
	vx machine fs write "$jump" /root/.ssh/id_ed25519 --input ~/.ssh/id_ed25519 --mode 600
}

# address MACHINE: the machine's address on its eth0.
address() {
	vx machine get "$1" --json |
		jq -r '[.. | objects | .address? // empty | strings | select(test("^10\\.64\\."))][0]'
}

# on ADDRESS COMMAND: run a shell command in the machine, as the image's user. The command
# goes on standard input, so it needs no quoting for the two shells on the way.
on() {
	printf '%s\n' "$2" | vx machine exec "$jump" --no-terminal --input -- ssh "${ssh_opts[@]}" "$guest_user@$1" sh
}

# wait_for SECONDS ADDRESS COMMAND: until the command succeeds in the machine.
wait_for() {
	local deadline=$((SECONDS + $1))
	until on "$2" "$3" >/dev/null 2>&1; do
		((SECONDS < deadline)) || return 1
		sleep 0.5
	done
}

# record_console MACHINE: keep what the machine's serial console prints, from now on, in
# console-MACHINE.log. The console shows only what is printed while it is attached.
record_console() {
	script -qfec "vx machine console $1" /dev/null </dev/null >"console-$1.log" 2>&1 &
}

# explain MACHINE: what a failed check needs to be understood.
explain() {
	vx machine get "$1" || true
	echo "--- console of $1"
	sed 's/\x1b\[[0-9;]*[a-zA-Z]//g' "console-$1.log" 2>/dev/null | tr -d '\r' | tail -n 80 || true
}

# The guest has python3 (cloud-init needs it) but no jq.
readonly recorded_instance='python3 -c "import json; print(json.load(open(\"/var/lib/vxmeta/identity.json\"))[\"instance_id\"])"'

# facts ADDRESS: instance id, machine id, SSH host key fingerprint and host name.
facts() {
	on "$1" "$recorded_instance;"'
		cat /etc/machine-id;
		ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub | cut -d" " -f2;
		hostname' | paste -sd' '
}

group "seed, system disk and jump machine"
seed=$(./scripts/make-seed.sh)
net=$(vx network create --name e2e --json | jq -r .id)
start_jump "$net"
case $format in
raw)
	system=$(vx disk from-url "$image" --name system --json | jq -r .id)
	vx disk wait "$system"
	vx disk grow "$system" 8G
	;;
qcow2) system=$(./scripts/import-image.sh "$image" system 8) ;;
*) fail "FORMAT=$format, want raw or qcow2" ;;
esac
endgroup

group "boot web-1 with vxmeta"
boot=$(vx disk copy "$system" --name web-1-boot --json | jq -r .id)
seed1=$(vx disk copy "$seed" --name web-1-seed --json | jq -r .id)
vx disk wait "$boot"
vx disk wait "$seed1"
start=$(now)
# A fork has its point's size. The runner gives machines about 7.6 GiB, so the origin, its
# forks and the jump machine fit at 1 GiB each.
origin=$(vx machine create "$boot" --kind efi --name web-1 --cpus 1 --memory 1G \
	--block "seed=$seed1" --net "eth0=$net" --wait --json | jq -r .id)
record_console "$origin"
at=$(address "$origin")
wait_for 300 "$at" true || { explain "$origin"; fail "web-1: no SSH after 300 s"; }
boot_seconds=$(since "$start")
on "$at" 'cloud-init status --wait --long' || fail "web-1: cloud-init did not finish cleanly"
wait_for 60 "$at" 'test -f /var/lib/vxmeta/identity.json' || fail "web-1: the agent recorded nothing"
read -r o_instance o_machine_id o_key o_host < <(facts "$at")
[[ $o_instance == "$origin" ]] || fail "web-1: instance id $o_instance, want $origin"
[[ $o_host == web-1 ]] || fail "web-1: host name $o_host"
on "$at" 'ls /sys/bus/acpi/drivers/vmgenid/ 2>/dev/null | grep : || echo "no vmgenid device bound"'
# What the image runs its network with, for reading a fork's failure against.
on "$at" 'networkctl list --no-pager 2>/dev/null; ls /etc/netplan /etc/systemd/network /etc/network/interfaces.d 2>/dev/null; sudo cat /etc/netplan/*.yaml 2>/dev/null' || true
endgroup

group "capture"
# conntrack entries of the SSH sessions would come along in the point; drop them first.
on "$at" 'sudo conntrack -F 2>/dev/null || true'
point=$(vx machine capture "$origin" --name web-1-ready --json | jq -r .id)
vx point wait "$point"
point_disk() { vx point get "$point" --json | jq -r ".disks[] | select(.name == \"$1\") | .disk"; }
endgroup

seen_machine_ids=("$o_machine_id")
seen_keys=("$o_key")
{
	echo "### vxmeta e2e: ${IMAGE_NAME:-Debian 12}"
	echo
	echo "Stock ${IMAGE_NAME:-Debian 12} efi machine, create to SSH with vxmeta: **${boot_seconds} s**"
	echo
	echo "| machine | instance id | machine-id | SSH host key | host name | renewed in |"
	echo "| - | - | - | - | - | - |"
	echo "| web-1 (origin) | $o_instance | ${o_machine_id:0:12}… | ${o_key:7:12}… | $o_host | at first boot |"
} >>"$summary"

for i in $(seq 1 "$forks"); do
	group "fork $i"
	name="web-1-fork-$i"
	boot=$(vx disk copy "$(point_disk boot)" --name "$name-boot" --json | jq -r .id)
	seedn=$(vx disk copy "$(point_disk seed)" --name "$name-seed" --json | jq -r .id)
	vx disk wait "$boot"
	vx disk wait "$seedn"
	fork=$(vx machine create "$boot" --point "$point" --name "$name" \
		--block "seed=$seedn" --net "eth0=$net" --wait --json | jq -r .id)
	record_console "$fork"
	at=$(address "$fork")
	wait_for 60 "$at" "test \"\$($recorded_instance)\" = $fork" ||
		{ explain "$fork"; fail "$name: the agent did not renew its identity in 60 s"; }
	read -r instance machine_id key host < <(facts "$at")
	renewed=$(on "$at" 'sudo journalctl -u vxmeta-reidentify -o cat | grep -o "renewed in [0-9]* ms" | tail -n 1' || true)
	[[ $host == "$name" ]] || fail "$name: host name $host"
	for seen in "${seen_machine_ids[@]}"; do [[ $machine_id != "$seen" ]] || fail "$name: machine-id not renewed"; done
	for seen in "${seen_keys[@]}"; do [[ $key != "$seen" ]] || fail "$name: SSH host key not renewed"; done
	seen_machine_ids+=("$machine_id")
	seen_keys+=("$key")
	echo "| $name | $instance | ${machine_id:0:12}… | ${key:7:12}… | $host | ${renewed#renewed in } |" >>"$summary"
	endgroup
done

echo "PASS: web-1 and $forks forks each have their own identity"
