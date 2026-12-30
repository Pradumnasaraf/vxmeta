# vxmeta

A metadata service for [virtax](https://github.com/boxd-sh/virtax). Stock cloud images set
themselves up from it at first boot, as on a public cloud, and every fork of a machine gets
an identity of its own.

[![ci](https://github.com/Pradumnasaraf/vxmeta/actions/workflows/ci.yml/badge.svg)](https://github.com/Pradumnasaraf/vxmeta/actions/workflows/ci.yml)

## The problem

- **An `efi` machine boots knowing nothing.** Today each one needs a cloud-init seed ISO
  written for it alone and served from a public address
  ([docs: build/efi](https://docs.virtax.dev/build/efi.md)). Without one it boots to
  `localhost login:`.
- **A fork is a copy of its origin.** It keeps the origin's `/etc/machine-id`, SSH host keys
  and host name ([docs: build/fork](https://docs.virtax.dev/build/fork.md)). Without the
  `vmgenid` driver, which Debian 12's cloud kernel lacks on virtax, it also keeps drawing
  the origin's random numbers: in one CI run, two forks made the very same SSH host key.

## What vxmeta does

- Runs as a virtax **host service** at `169.254.169.254` on every worker, and knows which
  machine asks from its address, through the worker's `Hosted.WhoIs`.
- Gives every machine, from **one shared seed disk**, its host name, SSH keys and
  user-data.
- Installs a small **agent** in every machine. When the machine is forked, the agent
  reseeds the kernel's random generator with host entropy, then makes a new machine id,
  new SSH host keys and the fork's host name.

```mermaid
flowchart LR
  subgraph worker["virtax worker"]
    vm1["web-1<br/>efi machine"] -- "HTTP 169.254.169.254" --> vxmeta["vxmeta<br/>host service"]
    vm2["web-1-fork-1<br/>fork"] -- "HTTP 169.254.169.254" --> vxmeta
    vxmeta -- "Hosted.WhoIs(caller address)" --> w["worker socket"]
  end
  op["cluster.toml<br/>profiles"] -. config .-> vxmeta
```

## Before and after

| | Without vxmeta | With vxmeta |
| - | - | - |
| Set up a new `efi` machine | write a seed ISO for that machine, upload it to a public address, make a disk from it, attach it ([docs](https://docs.virtax.dev/build/efi.md)) | attach a copy of the one shared seed |
| Boot stock Ubuntu (qcow2) | convert it elsewhere, then serve it from a public address | `scripts/import-image.sh`, inside the cluster |
| A fork's machine id, SSH host keys, host name | the origin's ([docs](https://docs.virtax.dev/build/fork.md)) | its own, renewed in about 2 s |
| A fork's random numbers, without `vmgenid` | the origin's: two forks made the same SSH host key in CI | reseeded from 256 bits of host entropy |
| A fork's new network card | left down: the first-boot configuration matches the origin's card | brought up, and kept up across reboots |

Measured on every change, on a real single-node cluster in CI:

| | Debian 12 | Ubuntu 24.04 |
| - | - | - |
| Stock image, create to SSH | 13.6 s | 21.8 s |
| Forks with their own instance id, machine id, SSH host key and host name | ✓ | ✓ |
| Fork renews its identity in | about 2 s | about 2 s |
| Fork of a fork, and a rebooted fork keeps its identity | ✓ | ✓ |

## Quick start

**1. Add the host service** to `cluster.toml`, then `virtax-install up cluster.toml`:

```toml
[[cluster.host_services]]
name = "vxmeta"
at = "169.254.169.254"
image = "ghcr.io/pradumnasaraf/vxmeta:latest"
config = { profiles = { default = { ssh_authorized_keys = ["ssh-ed25519 AAAA… you@laptop"] } } }
```

**2. Make the seed disk once:**

```bash
SEED=$(./scripts/make-seed.sh)
```

**3. Boot a stock cloud image** with a copy of it:

```bash
NET=$(vx network create --name web --json | jq -r .id)
BOOT=$(vx disk from-url https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.raw --json | jq -r .id)
vx disk grow "$BOOT" 8G
vx machine create "$BOOT" --kind efi --name web-1 \
  --block "seed=$(vx disk copy "$SEED" --json | jq -r .id)" --net "eth0=$NET" --wait
```

`web-1` boots with its name and your key. Fork it as usual
([docs: build/fork](https://docs.virtax.dev/build/fork.md)) and every fork renews itself.

<details>
<summary><b>Profiles</b>: different keys and user-data for different machines</summary>

A profile has `ssh_authorized_keys` and `user_data`, a `#cloud-config` document or a `#!`
script. A machine gets the profile its `vxmeta.profile` label names, or `default`:

```toml
config = { profiles = {
  default = { ssh_authorized_keys = ["ssh-ed25519 AAAA… ops"] },
  db = { ssh_authorized_keys = ["ssh-ed25519 AAAA… dba"], user_data = "#cloud-config\npackages: [postgresql]\n" },
} }
```

```bash
vx machine create "$BOOT" --kind efi --name db-1 --label vxmeta.profile=db ...
```

</details>

<details>
<summary><b>qcow2 images</b>, such as Ubuntu's</summary>

`vx disk from-url` stores the bytes it is sent, so it boots only raw images, and fetches
only from public addresses. `scripts/import-image.sh` converts a qcow2 image inside the
cluster instead: a short-lived machine downloads it and writes it, as raw, onto a new disk.

```bash
BOOT=$(./scripts/import-image.sh https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img ubuntu 8)
```

</details>

<details>
<summary><b>The image</b>: published or built yourself</summary>

`.github/workflows/release.yml` publishes the image for x86-64 and arm64 at every version
tag. To build it yourself, `docker build -t REGISTRY/vxmeta .` and name that image in
`cluster.toml`. The worker fetches a host service's image for the operator, so a registry
at a private address works.

</details>

## How it works

<details>
<summary><b>First boot</b>, step by step</summary>

```mermaid
sequenceDiagram
  participant C as cloud-init
  participant M as vxmeta
  participant W as worker
  C->>C: read the seed disk (CIDATA): #include vxmeta
  C->>M: GET /nocloud/user-data
  M->>W: WhoIs(caller address)
  W-->>M: machine id, name, labels
  M-->>C: profile + identity + agent
  C->>C: host name, SSH keys, install the agent
```

1. The machine boots with its copy of the seed: a FAT disk labelled `CIDATA` whose
   user-data is `#include http://169.254.169.254/nocloud/user-data`.
2. Once the network is up, cloud-init fetches it. vxmeta asks the worker which machine has
   the caller's address and answers that machine's user-data in three parts:

   | Part | What it holds |
   | - | - |
   | the profile | the operator's `#cloud-config` or `#!` script, as written |
   | the identity | `hostname`, the machine's name as a DNS label, and the profile's SSH keys |
   | the agent | the files and commands that install the agent |

3. The agent records the identity vxmeta gave, and from then on keeps the host name and
   `/etc/hosts` itself.

The seed uses `#include`, not a `seedfrom` address: Debian 12's cloud-init (22.4) follows a
network `seedfrom` on a seed disk, but Ubuntu 24.04's (26.2) takes one only from the kernel
command line or SMBIOS, and boots with no data at all when it finds one on a disk. vxmeta
also serves `/nocloud/meta-data` for setups that can pass
`ds=nocloud;s=http://169.254.169.254/nocloud/` that way.

</details>

<details>
<summary><b>A fork</b>, step by step</summary>

```mermaid
sequenceDiagram
  participant V as virtax
  participant U as udev, in the fork
  participant A as agent
  participant M as vxmeta
  V->>U: start from a point: new card, new generation id
  U->>A: start (vmgenid change, or new card)
  A->>A: DHCP on the new card
  A->>M: GET /vxmeta/v1/identity
  M->>M: WhoIs(caller) on the worker
  M-->>A: new instance id, host name, 32 bytes of entropy
  A->>A: reseed the kernel's random generator
  A->>A: new machine id, SSH host keys, host name
```

1. virtax starts the fork from a point, with a new network card and a new VM generation id.
2. udev starts the agent: on the `vmgenid` change event, or, for kernels without the driver,
   on the new card.
3. The agent brings up the new card, which the network configuration written at first boot
   does not match: it has a new MAC address, and often a new name. The agent gives it DHCP
   with the image's own network tool; for networkd it writes a `.network` file matching
   the card's MAC address, so the card is configured at boot after a reboot, whatever name
   it takes then.
4. It asks vxmeta who the machine is now. A new instance id, or none recorded in a machine
   that started from a point, means a fork.
5. It mixes the 32 bytes of host entropy vxmeta sent into the kernel's pool and reseeds it
   at once, so the fork stops drawing its origin's random numbers.
6. Then it writes a new `/etc/machine-id`, makes new SSH host keys, sets the host name and
   `/etc/hosts` to the fork's name, steps the clock and records the new identity.

</details>

## How it is checked

<details>
<summary><b>CI</b>: a real virtax cluster on a GitHub-hosted runner</summary>

GitHub's runners have KVM and a recent enough kernel for a single-node cluster.
`.github/workflows/ci.yml`, for Debian 12 and Ubuntu 24.04 in parallel:

1. `ci/cluster-up.sh` installs virtax on the runner.
2. `ci/vxmeta-up.sh` builds the image, serves it from a registry on the runner and adds
   the host service.
3. `ci/e2e.sh` boots the stock image with the shared seed and checks that:
   - the machine took its host name and keys from vxmeta;
   - three forks of one point and a fork of a fork each have their own instance id,
     machine id, SSH host key and host name;
   - a rebooted fork is back on SSH in under 60 s, with all four unchanged, and systemd
     found no ordering cycle at boot.

The timings go to the job summary. Unit tests cover the HTTP answers and the user-data
(`go test ./...`), and every decision the agent makes: first boot, fork, fork of a point
taken before the agent ran, fork of a fork, reboot, rename, along with the network file
and the agent's boot ordering (`python3 -m unittest discover -s guest`).

</details>

<details>
<summary><b>Trade-offs</b></summary>

- **The agent comes in through user-data**, as a Python script with no dependencies,
  since every image with cloud-init has Python 3. An image without cloud-init gets nothing.
- **The host name is the machine's virtax name** and wins over a `hostname` in a profile,
  since the agent keeps it after every fork. virtax names need not be unique, and neither
  are these host names.
- **Every machine has the seed's instance id as far as cloud-init knows**, so cloud-init
  runs its per-instance modules once, at first boot, and never again in a fork. The agent
  keeps the identity from there, and tells cloud-init to leave the host name and
  `/etc/hosts` alone (`preserve_hostname: true`, `manage_etc_hosts: false`).
- **While vxmeta is out of reach**, as while its worker restarts, a fork keeps its origin's
  identity. The agent is retried every 10 seconds until vxmeta answers.
- **Anything in a machine can read its user-data**, as on a public cloud with IMDSv1. Keep
  secrets out of profiles.
- **Only `oci` machines get virtax's guest services**, so vxmeta knows an `efi` machine by
  its address alone, and refuses an address no machine on the worker has.
- **Checked on Debian 12 and Ubuntu 24.04, on one node.** Other images with cloud-init,
  systemd and Python 3 should work the same, and a cluster runs one vxmeta per worker, but
  neither has been run.

</details>

<details>
<summary><b>Layout</b></summary>

| Path | What |
| - | - |
| `cmd/vxmeta` | the host service |
| `internal/meta` | the HTTP answers, profiles, user-data and the worker client |
| `internal/hostedpb` | generated from `proto/`, the part of virtax's `Hosted` service vxmeta calls |
| `guest` | the agent installed in every machine, and its tests |
| `scripts/make-seed.sh` | makes the shared seed disk |
| `scripts/import-image.sh` | makes a bootable disk from a qcow2 image, inside the cluster |
| `ci` | the end-to-end check on a runner |

</details>

## License

Apache-2.0. `proto/virtax/cluster/hosted.proto` is cut down from virtax's own protocol
files, published under Apache-2.0 in the `virtax-cluster-proto` crate.
