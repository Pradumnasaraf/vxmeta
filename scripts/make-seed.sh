#!/usr/bin/env bash
# Makes the one cloud-init seed disk every efi machine can boot with, and prints its id.
#
# The seed is a FAT file system labelled CIDATA, which cloud-init's NoCloud data source
# reads at first boot. Its user-data is one #include of vxmeta's user-data, which cloud-init
# fetches once the network is up, so every machine gets its own. It holds nothing about any
# one machine, so a copy of the same disk serves every machine: `vx disk copy SEED`.
#
# A seedfrom address in meta-data would be simpler, and Debian 12's cloud-init (22.4)
# follows it, but newer cloud-init (Ubuntu 24.04's 26.2) takes a network seedfrom only from
# the kernel command line or SMBIOS, and boots with no data at all when it finds one on a
# seed disk. Every cloud-init version follows #include.
#
# virtax fetches disks only from public addresses, so the seed is written inside the
# cluster instead: a short-lived busybox machine formats a new disk and writes the file.
#
# Needs vx signed in. VXMETA_ADDRESS is the host service's address (default
# 169.254.169.254).
set -euo pipefail

readonly address=${VXMETA_ADDRESS:-169.254.169.254}
readonly name=${SEED_NAME:-vxmeta-seed}

seed=$(vx disk create 64M --name "$name" --json | jq -r .id)
boot=$(vx disk from-image docker.io/library/busybox:1.37 --name "$name-maker-boot" --json | jq -r .id)
vx disk wait "$seed" >&2
vx disk wait "$boot" >&2

maker=$(vx machine create "$boot" --name "$name-maker" --block "seed=$seed" --wait --json \
	-- sleep 600 | jq -r .id)
# The maker and its boot disk go when it is done; the seed disk stays.
trap 'vx machine stop "$maker" --force --wait >/dev/null 2>&1 && vx machine remove "$maker" --disks boot >/dev/null 2>&1 || true' EXIT

# The seed is the only disk of 64 MiB in the maker; find it by size rather than by name.
vx machine exec "$maker" --no-terminal -- sh -euc "
	dev=\$(for d in /sys/block/vd*; do
		[ \$(cat \$d/size) -eq 131072 ] && echo /dev/\${d##*/}
	done | head -n 1)
	[ -n \"\$dev\" ] || { echo 'no 64 MiB disk in the maker' >&2; exit 1; }
	mkfs.vfat -n CIDATA \"\$dev\" >/dev/null
	mkdir -p /seed
	mount -t vfat \"\$dev\" /seed
	printf 'instance-id: vxmeta-seed\n' >/seed/meta-data
	printf '#include\nhttp://$address/nocloud/user-data\n' >/seed/user-data
	umount /seed
	sync
" >&2

echo "$seed"
