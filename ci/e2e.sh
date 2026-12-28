#!/usr/bin/env bash
# Boots a stock Debian cloud image as an efi machine with vxmeta's shared seed, then forks
# it and checks that every fork renewed what must be unique: instance id, /etc/machine-id,
# SSH host key and host name. Prints the timings to the job summary.
#
# Needs vx signed in and HOST_ADDR. Run cluster-up.sh and vxmeta-up.sh first.
set -euo pipefail

readonly image=https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.raw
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

ssh_opts=(-o BatchMode=yes -o ConnectTimeout=2 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
range=$(vx range list --json | jq -r '.ranges[] | select(.use == "ports") | .name' | head -n 1)

# ssh_port MACHINE: a public port to the machine's SSH server, as ADDRESS:PORT.
ssh_port() {
	local id
	id=$(vx port allocate "$range" tcp --to "$1:eth0:22" --json | jq -r .id)
	vx port get "$id" --json | jq -r '"\(.address):\(.port)"'
}

# on ADDRESS:PORT COMMAND: run a command in the machine behind the port, as the image's user.
on() {
	local at=$1
	shift
	ssh "${ssh_opts[@]}" -p "${at##*:}" "debian@${at%:*}" "$@"
}

# explain MACHINE ADDRESS:PORT: what a failed check needs to be understood.
explain() {
	vx machine get "$1" || true
	vx port list || true
	nc -vz -w 3 "${2%:*}" "${2##*:}" || true
	timeout 20 script -qfec "vx machine console $1" /dev/null </dev/null | tail -n 60 || true
}

# wait_for SECONDS PORT COMMAND: until the command succeeds in the machine.
wait_for() {
	local deadline=$((SECONDS + $1)) port=$2
	shift 2
	until on "$port" "$@" >/dev/null 2>&1; do
		((SECONDS < deadline)) || return 1
		sleep 0.5
	done
}

# The guest has python3 (cloud-init needs it) but no jq.
readonly recorded_instance='python3 -c "import json; print(json.load(open(\"/var/lib/vxmeta/identity.json\"))[\"instance_id\"])"'

# facts PORT: instance id, machine id, SSH host key fingerprint and host name.
facts() {
	on "$1" "$recorded_instance;"'
		cat /etc/machine-id;
		ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub | cut -d" " -f2;
		hostname' | paste -sd' '
}

group "seed and system disks"
seed=$(./scripts/make-seed.sh)
net=$(vx network create --name e2e --json | jq -r .id)
system=$(vx disk from-url "$image" --name debian-12 --json | jq -r .id)
vx disk wait "$system"
vx disk grow "$system" 8G
endgroup

group "boot web-1 with vxmeta"
boot=$(vx disk copy "$system" --name web-1-boot --json | jq -r .id)
seed1=$(vx disk copy "$seed" --name web-1-seed --json | jq -r .id)
vx disk wait "$boot"
vx disk wait "$seed1"
start=$(now)
origin=$(vx machine create "$boot" --kind efi --name web-1 --cpus 2 --memory 2G \
	--block "seed=$seed1" --net "eth0=$net" --wait --json | jq -r .id)
port=$(ssh_port "$origin")
wait_for 300 "$port" true || { explain "$origin" "$port"; fail "web-1: no SSH after 300 s"; }
boot_seconds=$(since "$start")
on "$port" 'cloud-init status --wait --long' || fail "web-1: cloud-init did not finish cleanly"
wait_for 60 "$port" 'test -f /var/lib/vxmeta/identity.json' || fail "web-1: the agent recorded nothing"
read -r o_instance o_machine_id o_key o_host < <(facts "$port")
[[ $o_instance == "$origin" ]] || fail "web-1: instance id $o_instance, want $origin"
[[ $o_host == web-1 ]] || fail "web-1: host name $o_host"
on "$port" 'ls /sys/bus/acpi/drivers/vmgenid/ 2>/dev/null | grep : || echo "no vmgenid device bound"'
endgroup

group "capture"
# conntrack entries of the SSH sessions would come along in the point; drop them first.
on "$port" 'sudo conntrack -F 2>/dev/null || true'
point=$(vx machine capture "$origin" --name web-1-ready --json | jq -r .id)
vx point wait "$point"
point_disk() { vx point get "$point" --json | jq -r ".disks[] | select(.name == \"$1\") | .disk"; }
endgroup

seen_machine_ids=("$o_machine_id")
seen_keys=("$o_key")
{
	echo "### vxmeta e2e"
	echo
	echo "Stock Debian 12 efi machine, create to SSH with vxmeta: **${boot_seconds} s**"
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
	port=$(ssh_port "$fork")
	wait_for 60 "$port" "test \"\$($recorded_instance)\" = $fork" ||
		{ explain "$fork" "$port"; fail "$name: the agent did not renew its identity in 60 s"; }
	read -r instance machine_id key host < <(facts "$port")
	renewed=$(on "$port" 'sudo journalctl -u vxmeta-reidentify -o cat | grep -o "renewed in [0-9]* ms" | tail -n 1' || true)
	[[ $host == "$name" ]] || fail "$name: host name $host"
	for seen in "${seen_machine_ids[@]}"; do [[ $machine_id != "$seen" ]] || fail "$name: machine-id not renewed"; done
	for seen in "${seen_keys[@]}"; do [[ $key != "$seen" ]] || fail "$name: SSH host key not renewed"; done
	seen_machine_ids+=("$machine_id")
	seen_keys+=("$key")
	echo "| $name | $instance | ${machine_id:0:12}… | ${key:7:12}… | $host | ${renewed#renewed in } |" >>"$summary"
	endgroup
done

echo "PASS: web-1 and $forks forks each have their own identity"
