#!/usr/bin/env bash
# Builds vxmeta's image, serves it from a registry on this host, and adds vxmeta to the
# cluster cluster-up.sh installed, as the host service at 169.254.169.254. Its default
# profile lets in this host's SSH key.
#
# A host service's image is fetched by the worker for the operator, so a registry at a
# private address is allowed; a plain-HTTP one is, at an RFC 1918 address.
set -euo pipefail

readonly work=${WORK:-$PWD/work}
readonly registry="$HOST_ADDR:5000"
readonly image="$registry/vxmeta:ci-${GITHUB_SHA:-local}"

group() { echo "::group::$*"; }
endgroup() { echo "::endgroup::"; }

group "image"
docker run -d --name registry --restart always -p 127.0.0.1:5000:5000 -p "$HOST_ADDR:5000:5000" registry:2 >/dev/null
docker build -t "$image" .
# dockerd refuses plain HTTP except to 127.0.0.0/8; push there, the worker pulls from HOST_ADDR.
docker tag "$image" "127.0.0.1:5000/${image#*/}"
docker push -q "127.0.0.1:5000/${image#*/}"
endgroup

group "host service"
key=$(<~/.ssh/id_ed25519.pub)
cat >>"$work/cluster.toml" <<EOF

[[cluster.host_services]]
name = "vxmeta"
at = "169.254.169.254"
image = "$image"
config = { profiles = { default = { ssh_authorized_keys = ["$key"] } } }
EOF
cd "$work"
./virtax-install-linux-x86_64 up cluster.toml
vx host-service get vxmeta
endgroup
