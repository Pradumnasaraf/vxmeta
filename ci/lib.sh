#!/usr/bin/env bash
# Helpers for reaching machines on a single-node cluster on this host, sourced by e2e.sh.
# Needs vx signed in; on() needs GUEST_USER (default debian) and start_jump.

guest_user=${GUEST_USER:-debian}

# The runner cannot reach its own public ports (a connection to one is refused on the host
# itself), and a machine reaches its network's machines directly. So every check runs from a
# small alpine machine on the same network, over SSH to the machine's own address.
ssh_opts=(-o BatchMode=yes -o ConnectTimeout=2 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -i /root/.ssh/id_ed25519)

# start_jump NETWORK: the machine the checks run from.
start_jump() {
	local boot
	boot=$(vx disk from-image docker.io/library/alpine:3.21 --name jump-boot --json | jq -r .id)
	vx disk wait "$boot" >&2
	jump=$(vx machine create "$boot" --name jump --memory 512M --net "eth0=$1" --wait --json -- sleep 3600 | jq -r .id)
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

# explain MACHINE: what a failed check needs to be understood. The whole console, since the
# cause is usually early in the boot; the job also keeps every console-*.log as an artifact.
explain() {
	vx machine get "$1" || true
	echo "--- console of $1"
	sed 's/\x1b\[[0-9;]*[a-zA-Z]//g' "console-$1.log" 2>/dev/null | tr -d '\r' || true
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

# point_disk POINT NAME: the id of the point's frozen disk of that name.
point_disk() { vx point get "$1" --json | jq -r ".disks[] | select(.name == \"$2\") | .disk"; }
