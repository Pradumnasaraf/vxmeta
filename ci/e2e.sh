#!/usr/bin/env bash
# Boots a stock cloud image as an efi machine with vxmeta's shared seed, forks it, forks a
# fork and reboots a fork, and checks that every machine has what must be unique of its
# own: instance id, /etc/machine-id, SSH host key and host name. Prints every timing to the
# job summary.
#
# Needs vx signed in and HOST_ADDR. Run cluster-up.sh and vxmeta-up.sh first.
set -euo pipefail

# The image to boot: IMAGE_URL, its FORMAT (raw or qcow2) and the user its cloud-init makes
# (GUEST_USER). Debian 12 unless given.
readonly image=${IMAGE_URL:-https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.raw}
readonly format=${FORMAT:-raw}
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

# shellcheck source=ci/lib.sh
source "$(dirname "$0")/lib.sh"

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
endgroup

group "capture"
# conntrack entries of the SSH sessions would come along in the point; drop them first.
on "$at" 'sudo conntrack -F 2>/dev/null || true'
point=$(vx machine capture "$origin" --name web-1-ready --json | jq -r .id)
vx point wait "$point"
endgroup

declare -A fork_facts fork_at fork_id
seen_machine_ids=("$o_machine_id")
seen_keys=("$o_key")
{
	echo "### vxmeta e2e: ${IMAGE_NAME:-Debian 12}"
	echo
	echo "Stock ${IMAGE_NAME:-Debian 12} efi machine, create to SSH with vxmeta: **${boot_seconds} s**"
	echo
	echo "| machine | instance id | machine-id | SSH host key | host name | agent renewed in | create to renewed |"
	echo "| - | - | - | - | - | - | - |"
	echo "| web-1 (origin) | $o_instance | ${o_machine_id:0:12}… | ${o_key:7:12}… | $o_host | at first boot | |"
} >>"$summary"

# fork POINT NAME: start a machine from the point, wait for the agent to renew it, check
# that it shares no id, key or name with any machine before it, and add it to the summary.
fork() {
	local point=$1 name=$2 boot seedn started id at end_to_end instance machine_id key host renewed seen
	group "fork $name"
	boot=$(vx disk copy "$(point_disk "$point" boot)" --name "$name-boot" --json | jq -r .id)
	seedn=$(vx disk copy "$(point_disk "$point" seed)" --name "$name-seed" --json | jq -r .id)
	vx disk wait "$boot"
	vx disk wait "$seedn"
	started=$(now)
	id=$(vx machine create "$boot" --point "$point" --name "$name" \
		--block "seed=$seedn" --net "eth0=$net" --wait --json | jq -r .id)
	record_console "$id"
	at=$(address "$id")
	wait_for 60 "$at" "test \"\$($recorded_instance)\" = $id" ||
		{ explain "$id"; fail "$name: the agent did not renew its identity in 60 s"; }
	end_to_end=$(since "$started")
	read -r instance machine_id key host < <(facts "$at")
	renewed=$(on "$at" 'sudo journalctl -u vxmeta-reidentify -o cat | grep -o "renewed in .* ms)" | tail -n 1' || true)
	[[ $host == "$name" ]] || fail "$name: host name $host"
	for seen in "${seen_machine_ids[@]}"; do [[ $machine_id != "$seen" ]] || fail "$name: machine-id not renewed"; done
	for seen in "${seen_keys[@]}"; do [[ $key != "$seen" ]] || fail "$name: SSH host key not renewed"; done
	seen_machine_ids+=("$machine_id")
	seen_keys+=("$key")
	echo "| $name | $instance | ${machine_id:0:12}… | ${key:7:12}… | $host | ${renewed#renewed in } | ${end_to_end} s |" >>"$summary"
	fork_facts["$name"]="$instance $machine_id $key $host"
	fork_at["$name"]=$at
	fork_id["$name"]=$id
	endgroup
}

for i in $(seq 1 "$forks"); do
	fork "$point" "web-1-fork-$i"
done

# A fork of a fork: the agent renews again, from the identity the first fork was given.
group "capture web-1-fork-2"
on "${fork_at[web-1-fork-2]}" 'sudo conntrack -F 2>/dev/null || true'
point2=$(vx machine capture "${fork_id[web-1-fork-2]}" --name web-1-fork-2-ready --json | jq -r .id)
vx point wait "$point2"
endgroup
fork "$point2" "web-1-fork-2-fork"

group "reboot a fork"
# A fork comes back from a reboot as fast as any boot, its card configured at boot, and keeps
# the identity it was given.
name=web-1-fork-1
at=${fork_at[$name]}
on "$at" 'sudo systemctl reboot' || true
started=$(now)
sleep 5
wait_for 300 "$at" true || { explain "${fork_id[$name]}"; fail "$name: no SSH 300 s after a reboot"; }
reboot_seconds=$(since "$started")
# The card has its configuration at boot. A reboot that only comes back after
# systemd-networkd-wait-online gives up (120 s) has left it unconfigured.
(($(echo "$reboot_seconds < 60" | bc))) ||
	{ explain "${fork_id[$name]}"; fail "$name: SSH only ${reboot_seconds} s after a reboot, want under 60 s"; }
# systemd breaks an ordering cycle at boot by dropping one of its jobs, often the agent's.
on "$at" '! sudo journalctl -b -o cat | grep -i "ordering cycle"' ||
	{ explain "${fork_id[$name]}"; fail "$name: systemd found an ordering cycle at boot"; }
# The command runs in the fork, where its $(...) expands.
# shellcheck disable=SC2016
wait_for 60 "$at" 'systemctl is-system-running --wait >/dev/null 2>&1; test "$(systemctl show -p ActiveState --value vxmeta-reidentify)" != activating' ||
	{ explain "${fork_id[$name]}"; fail "$name: the agent did not settle after the reboot"; }
after=$(facts "$at")
[[ $after == "${fork_facts[$name]}" ]] ||
	fail "$name changed across a reboot: before ${fork_facts[$name]}, after $after"
echo "Rebooted $name: SSH again after ${reboot_seconds} s, and it kept its instance id, machine-id, SSH host key and host name." >>"$summary"
endgroup

echo "PASS: web-1, $forks forks and a fork of a fork each have their own identity, and a rebooted fork kept its own"
# The timings, in the log as well as the job summary.
[[ $summary == /dev/stdout ]] || cat "$summary"
