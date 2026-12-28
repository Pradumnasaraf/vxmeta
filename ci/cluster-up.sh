#!/usr/bin/env bash
# Installs a single-node virtax cluster on this host, and signs vx in to it.
#
# Run it on a disposable Linux host with KVM, such as a GitHub-hosted runner: it changes
# the host's sysctl, firewall and SSH settings, and virtax has no uninstall.
#
# VIRTAX_VERSION pins the cluster's release (default below). WORK is where the installer,
# cluster.toml and .virtax-state go (default ./work). When GITHUB_ENV is set, the API
# address, the API key and PATH are written to it for later steps.
set -euo pipefail

readonly releases=https://storage.googleapis.com/virtax-releases
readonly version=${VIRTAX_VERSION:-0.1.25}
readonly work=${WORK:-$PWD/work}

group() { echo "::group::$*"; }
endgroup() { echo "::endgroup::"; }

# The card that carries the default route, and its IPv4 address.
read -r card addr < <(ip -4 route get 1.1.1.1 |
	awk '{ for (i = 1; i < NF; i++) { if ($i == "dev") d = $(i + 1); if ($i == "src") s = $(i + 1) } } END { print d, s }')

group "host"
uname -r
nproc
free -h
df -h /
ls -l /dev/kvm
grep -E '^CONFIG_MAPPING_DIRTY_HELPERS=' "/boot/config-$(uname -r)"
echo "card=$card addr=$addr"
endgroup

group "disk room"
# A worker keeps 20 GiB free on the file system that holds /var/lib/virtax/storage, and
# preflight refuses less. A runner ships about 14 GiB free; its preinstalled toolchains
# are the bulk of the rest, and nothing here uses them.
if [[ -n ${GITHUB_ACTIONS:-} ]]; then
	sudo rm -rf /usr/share/dotnet /usr/local/lib/android /opt/ghc /usr/local/.ghcup \
		/opt/hostedtoolcache/CodeQL /usr/share/swift
	df -h /
fi
endgroup

group "ssh from this host to itself"
# virtax-install sets up every node over SSH, this host included.
mkdir -p ~/.ssh
chmod 700 ~/.ssh
[[ -f ~/.ssh/id_ed25519 ]] || ssh-keygen -q -t ed25519 -N '' -f ~/.ssh/id_ed25519
cat ~/.ssh/id_ed25519.pub >>~/.ssh/authorized_keys
chmod 600 ~/.ssh/authorized_keys
chmod go-w ~
sudo systemctl start ssh
ssh-keyscan -H "$addr" >>~/.ssh/known_hosts 2>/dev/null
ssh -o BatchMode=yes "$USER@$addr" 'sudo -n true'
endgroup

group "network"
# Strict reverse path filtering drops the machines' replies (docs: setup/install/one-server).
sudo sysctl -w net.ipv4.conf.all.rp_filter=2
# The runner's default FORWARD policy is DROP; let the machines' block out and its replies in.
sudo iptables -I FORWARD -s 10.64.0.0/10 -j ACCEPT
sudo iptables -I FORWARD -d 10.64.0.0/10 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
endgroup

group "install virtax $version"
mkdir -p "$work"
cd "$work"
curl -fsSLO "$releases/latest/virtax-install-linux-x86_64"
curl -fsSLO "$releases/latest/SHA256SUMS"
grep ' virtax-install-linux-x86_64$' SHA256SUMS | sha256sum -c
chmod +x virtax-install-linux-x86_64
./virtax-install-linux-x86_64 init --example single-node
sed -i \
	-e "s/ubuntu@192\.0\.2\.10/$USER@$addr/" \
	-e "s/192\.0\.2\.10/$addr/g" \
	-e "s/^outside = .*/outside = \"$card\"/" \
	-e "/^\[release\]/,/^\[/ s/^version = .*/version = \"$version\"/" \
	cluster.toml
grep -A2 '^\[release\]' cluster.toml
./virtax-install-linux-x86_64 up cluster.toml
endgroup

group "vx"
curl -fsSL "$releases/install-vx.sh" | sh
export PATH="$HOME/.local/bin:$PATH"
key=$(<.virtax-state/api-key)
echo "::add-mask::$key"
export VIRTAX_API=$addr VIRTAX_API_KEY=$key
vx node list
endgroup

if [[ -n ${GITHUB_ENV:-} ]]; then
	{
		echo "VIRTAX_API=$addr"
		echo "VIRTAX_API_KEY=$key"
		echo "HOST_ADDR=$addr"
	} >>"$GITHUB_ENV"
	echo "$HOME/.local/bin" >>"$GITHUB_PATH"
fi
