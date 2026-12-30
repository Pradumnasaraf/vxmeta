# vxmeta

A metadata service for [virtax](https://github.com/boxd-sh/virtax) machines. Stock cloud
images such as Debian's and Ubuntu's set themselves up from it at first boot, as they do on
a public cloud, and every fork of a machine renews what has to be unique to it.

vxmeta is a virtax **host service**: one process on every worker, at `169.254.169.254`. It
serves cloud-init's NoCloud data source over HTTP, and knows which machine is asking from
the address the request comes from, through the worker's `Hosted.WhoIs`.

## What it changes

**Without vxmeta**, an `efi` machine gets its cloud-init settings from a seed disk written
for that machine alone: an ISO with its host name and SSH key, uploaded to a web server at a
public address, since virtax fetches disks only from public addresses
([docs: build/efi](https://docs.virtax.dev/build/efi.md)). A machine with no seed boots to
`localhost login:` and asks nothing of anyone.

**With vxmeta**, every machine boots with a copy of one seed disk that holds no settings at
all. Its user-data is a single `#include` of vxmeta's address, which cloud-init fetches once
the network is up, and vxmeta answers each machine with its own:

| Part of the user-data | What it holds |
| - | - |
| the machine's profile | the operator's own `#cloud-config` or `#!` script, as written |
| its identity | `hostname`, the machine's name as a DNS label, and the profile's SSH keys |
| the agent | the files and commands that install the agent below |

The seed uses `#include` rather than a `seedfrom` address. Debian 12's cloud-init (22.4)
follows a network `seedfrom` found on a seed disk, but Ubuntu 24.04's (26.2) takes one only
from the kernel command line or SMBIOS, and given one on a seed disk boots with no data at
all; both follow `#include`. vxmeta also serves
`/nocloud/meta-data`, with the machine's id as `instance-id`, for setups that can pass
`ds=nocloud;s=http://169.254.169.254/nocloud/` that way.

**On a fork**, virtax gives the new machine new addresses, new hardware addresses and a new
VM generation id. It does not touch `/etc/machine-id`, and the SSH host keys are the
origin's ([docs: build/fork](https://docs.virtax.dev/build/fork.md)). The guest kernel
reseeds its random generator only if it has the `vmgenid` driver; Debian 12's cloud kernel
on virtax does not, so its forks resume drawing the same random numbers, and in one CI run
two forks made the very same SSH host key. vxmeta's agent renews all of it: when udev sees
the fork, it asks vxmeta who the machine is now, and when that is a new instance it first
reseeds the kernel's random generator with 32 bytes vxmeta drew from the host's own random
source, then writes a new machine id, makes new SSH host keys, sets the host name to the
fork's name and steps the clock. udev also starts it when the fork's new network card
appears, for guest kernels without the `vmgenid` driver.

## Use it

**1. Add the host service** to `cluster.toml` and run `virtax-install up cluster.toml`:

```toml
[[cluster.host_services]]
name = "vxmeta"
at = "169.254.169.254"
image = "ghcr.io/pradumnasaraf/vxmeta:latest"
config = { profiles = { default = { ssh_authorized_keys = ["ssh-ed25519 AAAA… you@laptop"] } } }
```

The image is published for x86-64 and arm64 by `.github/workflows/release.yml` at every
version tag. To build it yourself instead, `docker build -t REGISTRY/vxmeta .` and name that
image. The worker fetches it for the operator, so a registry at a private address works.

A profile has `ssh_authorized_keys` and `user_data` (a `#cloud-config` document or a `#!`
script). A machine gets the profile its `vxmeta.profile` label names, or `default`.

**2. Make the seed disk once:**

```bash
SEED=$(./scripts/make-seed.sh)
```

It formats a 64 MiB disk as FAT with the label `CIDATA` and writes a `meta-data` with a
fixed `instance-id` and a `user-data` that is `#include http://169.254.169.254/nocloud/user-data`.
The disk is written inside the cluster by a short-lived busybox machine, so nothing has to
be put at a public address.

**3. Boot any cloud image** with a copy of it. A raw image comes straight from its URL. A
qcow2 image, as Ubuntu publishes, goes through `scripts/import-image.sh URL NAME [GIB]`,
which converts it inside the cluster onto a new disk, since `vx disk from-url` stores bytes
as they come and fetches only from public addresses:

```bash
BOOT=$(vx disk from-url https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.raw --json | jq -r .id)
vx disk grow "$BOOT" 8G
M=$(vx machine create "$BOOT" --kind efi --name web-1 --label vxmeta.profile=default \
    --block "seed=$(vx disk copy "$SEED" --json | jq -r .id)" --net "eth0=$NET" --wait --json | jq -r .id)
```

## How it is checked

`.github/workflows/ci.yml` runs on a GitHub-hosted runner, which has KVM and a recent enough
kernel to run a single-node cluster:

1. `ci/cluster-up.sh` installs virtax on the runner.
2. `ci/vxmeta-up.sh` builds vxmeta's image, serves it from a registry on the runner and adds
   the host service.
3. `ci/e2e.sh` boots a stock cloud image with the shared seed, once for Debian 12 and once
   for Ubuntu 24.04, checks that it took its name,
   keys and instance id from vxmeta, captures a point, starts forks from it, and checks
   that every fork has its own instance id, machine id, SSH host key and host name. The
   timings go to the job summary.

Unit tests cover the HTTP answers, profile choice and the user-data document:
`go test ./...`.

## Trade-offs

- **The agent is installed through user-data.** It is a short Python script with no
  dependencies, since every image that runs cloud-init has Python 3. An image without
  cloud-init gets nothing from vxmeta.
- **The fork is noticed through udev**, on two events: the `vmgenid` driver's change event
  when the VM generation id changes, and the new network card an `efi` fork is given. The
  agent asks vxmeta before it changes anything, so either event alone is enough, and both
  at once renew the identity once.
- **A fork's new network card can come up under a new name** (`ens2` in the origin, `ens6`
  in the fork), which the network configuration cloud-init wrote at first boot does not
  name. When vxmeta is out of reach, the agent asks for an address on every card that has
  none, with the first DHCP client the image has: NetworkManager, systemd-networkd,
  `dhclient` or `dhcpcd`. The lease lasts until the next boot, when cloud-init writes a
  configuration for the new card itself.
- **Every machine has the seed's instance id as far as cloud-init knows**, so cloud-init
  runs its per-instance modules once, at a machine's first boot, and never again in a fork,
  even after a reboot. The agent keeps the identity from there: it renews what a fork must
  not share, and from the first boot it tells cloud-init to leave the host name alone
  (`preserve_hostname: true`), since cloud-init would otherwise set the origin's cached name
  again at a fork's next boot.
- **Only `oci` machines get virtax's own guest services**, so vxmeta reaches `efi` machines
  through the network address alone. A request from an address no machine on the worker
  has is refused.

## Layout

| Path | What |
| - | - |
| `cmd/vxmeta` | the host service |
| `internal/meta` | the HTTP answers, profiles, user-data and the worker client |
| `internal/hostedpb` | generated from `proto/`, the part of virtax's `Hosted` service vxmeta calls |
| `guest` | the agent installed in every machine |
| `scripts/make-seed.sh` | makes the shared seed disk |
| `scripts/import-image.sh` | makes a bootable disk from a qcow2 cloud image, inside the cluster |
| `ci` | the end-to-end check on a runner |

## License

Apache-2.0. `proto/virtax/cluster/hosted.proto` is cut down from virtax's own protocol
files, published under Apache-2.0 in the `virtax-cluster-proto` crate.
