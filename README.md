# Helmsman ⎈

Steering Debian toward Kubernetes. A tiny, read-only OS whose only job is to run your pods.

## Goals
- Minimal userland
- s6 instead of systemd
- containerd + kubelet, nothing more
- Read-only root

## Status
✅ Milestone 1: a minimal debootstrap (trixie) rootfs boots in QEMU.
✅ Milestone 2: systemd is gone. PID 1 is a tiny shell stage-1 that hands over to `s6-svscan`; services (serial getty, DHCP) live in `overlay/etc/s6/service`. `poweroff`/`reboot` work.
✅ Milestone 3: containerd + runc and a pinned kubelet run as s6 services, both on the cgroupfs driver (no systemd), with the kernel prerequisites checked at boot (`helmsman-kernel-check`).
✅ Milestone 4: read-only root. `/` is mounted `ro` and never remounted; all mutable state lives on a separate data partition mounted at `/var`.
✅ Milestone 5: joining a cluster. `helmsman-join` takes a kubeadm bootstrap token and CA pin, and the kubelet switches to cluster mode (TLS bootstrap, webhook authn/authz). An image can carry the join settings so every machine joins on first boot.
✅ Milestone 6: A/B updates. Two root slots; `helmsman-update` writes a new OS into the slot that is not running and boots it once. The update is kept only if containerd and the kubelet come up healthy; otherwise the node reboots into the previous slot by itself.
✅ Milestone 7: machine config. One image fits every machine: `helmsman-config` keeps each machine's host name, static or DHCP network, DNS, NTP servers and Kubernetes node labels and taints on the data partition, so they survive A/B updates.
✅ Milestone 8: logs and remote access. Every service keeps timestamped, rotated logs on the data partition, read with `helmsman-logs`, and an SSH server (dropbear) takes key logins only, with its host keys and authorized keys on `/var` so a node keeps both across updates.
✅ Milestone 9: watchdog. A node that hangs without panicking is reset by a watchdog it stops feeding: the board's hardware watchdog when it has one, the kernel's softdog otherwise. A hung trial boot after an update falls back to the previous slot like a panicking one, and each boot says whether the previous one ended cleanly.

## Joining a cluster
On a kubeadm control plane, `kubeadm token create --print-join-command` prints a token and a CA pin. On the node:

```sh
helmsman-join --server https://10.0.0.1:6443 --token abcdef.0123456789abcdef \
              --ca-cert-hash sha256:<hex> [--node-name NAME] [--cluster-dns 10.96.0.10] [--cluster-domain cluster.local]
```

It does what `kubeadm join` does for a worker, without touching the read-only root:
1. fetches the CA from the `kube-public/cluster-info` ConfigMap,
2. refuses it unless its public-key hash matches `--ca-cert-hash`,
3. writes the CA, a bootstrap kubeconfig and a kubelet drop-in (`clusterDNS`, `clusterDomain`) under `/var`,
4. restarts the kubelet, which requests its client certificate with the token (TLS bootstrap).

The kubelet then runs `/etc/kubernetes/kubelet-cluster.yaml` instead of the standalone config. kubeadm clusters approve node CSRs from bootstrap tokens on their own; elsewhere, run `kubectl certificate approve`. The node name defaults to `helmsman-` plus the last 6 hex digits of the first NIC's MAC address, because every machine booted from one image has the same hostname.

To join without logging in, put the same settings in a `join.env` and build the image with it:

```sh
cat > join.env <<EOF
SERVER=https://10.0.0.1:6443
TOKEN=abcdef.0123456789abcdef
CA_HASH=sha256:<hex>
EOF
JOIN_ENV=join.env scripts/make-image.sh
```

The file lands on the data partition (`/var/lib/helmsman/join.env`, mode 600) and the kubelet service runs `helmsman-join --from-env` on boot until it succeeds. It is read as `KEY=VALUE` data, never executed. Bootstrap tokens expire (24h by default), so make a longer-lived one for images: `kubeadm token create --ttl 0` or a TTL of your choice.

## Updating
Every image build also writes an update payload: `build/helmsman-root.ext4` (the root filesystem, shrunk to fit) and its `.sha256`. Serve both over HTTP and, on a node:

```sh
helmsman-update install https://updates.example/helmsman-root.ext4   # fetches .sha256 next to it, or pass --sha256 HEX
helmsman-update status
```

1. The payload is downloaded to `/var`, its checksum verified, and checked to be a Helmsman root that fits the slot. Downloads without a checksum are refused.
2. It is written to the slot that is not running (B if you run A), grown to fill it and relabelled. The running slot is never touched, so a power cut mid-write only leaves a half-written slot that nothing boots.
3. GRUB is told to try that slot once (`try_slot` in its environment block), and the node reboots.
4. GRUB clears `try_slot` as it boots the new slot. The `helmsman-health` service waits for containerd and the kubelet's `/healthz` and, once both answer, marks the slot good: it becomes the default.
5. If they never get healthy (default 10 minutes, `HEALTH_TIMEOUT=<seconds>` in `/var/lib/helmsman/update.conf`), it reboots, and since `try_slot` is already gone GRUB boots the old slot. A kernel panic reboots too (`panic=10`) and lands in the same place.

| Command | Does |
|---|---|
| `helmsman-update status` | booted slot, default slot, whether this boot is a trial, next boot, version in each slot |
| `helmsman-update install SOURCE [--sha256 HEX] [--no-reboot]` | install a payload from a file or http(s) URL into the other slot and try it |
| `helmsman-update mark-good` | keep the running slot (what the health gate does) |
| `helmsman-update rollback [--no-reboot]` | make the other slot the default again |

Each slot carries its version in `/etc/helmsman-release` (`HELMSMAN_VERSION` at build time, else date and git commit). `/var` is shared by both slots, so the node keeps its containers, kubelet state and cluster membership across updates. A trial boot that hangs without panicking is reset by the watchdog (see Watchdog) and lands back in the previous slot too.

## Machine config
Everything that differs between machines lives in `/var/lib/helmsman/machine.conf`, on the data partition, so the OS image stays identical and read-only and the settings survive A/B updates. It is `KEY=VALUE` data, never executed; `helmsman-config` validates every change.

```sh
helmsman-config set HOSTNAME=edge-7 ADDRESS=192.168.1.20/24 GATEWAY=192.168.1.1 DNS=192.168.1.1
helmsman-config set NTP=pool.ntp.org NODE_LABELS=zone=a,disk=ssd NODE_TAINTS=dedicated=db:NoSchedule
helmsman-config show      # what is in effect
reboot                    # settings apply at boot
```

| Key | Effect | Default |
|---|---|---|
| `HOSTNAME` | host name, `/etc/hosts`, and the Kubernetes node name (unless `join.env` has `NODE_NAME`) | `helmsman`; the node is named after its MAC |
| `INTERFACE` | the NIC to configure | the first non-loopback NIC |
| `ADDRESS` | static IPv4 address with prefix, e.g. `192.168.1.20/24` | DHCP |
| `GATEWAY`, `DNS` | default route and name servers (comma-separated), static only | none |
| `NTP` | time servers for chrony (comma-separated); TLS needs a sane clock | none (no time sync) |
| `NODE_LABELS` | kubelet `--node-labels`, `key=value,...` | none |
| `NODE_TAINTS` | kubelet `--register-with-taints`, `key[=value]:Effect,...` | none |
| `LOG_MAX_MB` | size cap of each service's logs (see Logs) | 10 |
| `SSH_PORT` | port of the SSH server (see Remote access) | 22 |
| `WATCHDOG_TIMEOUT` | seconds without a feed before the watchdog resets the node, 10 to 600; `0` turns it off (see Watchdog) | 60 |

`helmsman-config set` and `unset` refuse invalid values and leave the file as it was; `helmsman-config check FILE` validates a file. A hand-edited file with bad lines still boots: those lines are ignored and `show` says which. Labels and taints are applied when the kubelet registers the node, so for an already registered node change them with `kubectl` too. To seed settings at build time (every machine from that image gets them):

```sh
MACHINE_CONF=machine.conf scripts/make-image.sh
```

## Logs
Each s6 service has an `s6-log` logger that writes `/var/log/helmsman/<service>/current`, every line prefixed with an ISO 8601 timestamp, and rotates it into `@<tai64n>.s` files. Each service keeps at most `LOG_MAX_MB` (machine.conf, default 10 MiB). Logs live on the data partition, so they survive reboots and A/B updates.

```sh
helmsman-logs                            # services, log size, files, time of the last line
helmsman-logs kubelet                    # last 100 lines, oldest first across rotated files
helmsman-logs kubelet -n 20 -f           # last 20, then follow
helmsman-logs containerd --boot          # only this boot
helmsman-logs network --since "2026-11-30 10:00"
helmsman-logs kernel                     # dmesg
helmsman-logs update                     # helmsman-update's log
```

## Remote access
The serial console logs in as root without a password: that is for tests and labs. For real use there is SSH (dropbear), and it takes keys only. Password logins are refused, including root's empty test password. Nothing listens until a key is added:

```sh
helmsman-config ssh-key add 'ssh-ed25519 AAAA... me@laptop'   # or a file of keys, or - for stdin
helmsman-config ssh-key list       # number, type, SHA256 fingerprint (as ssh-keygen -l), comment
helmsman-config ssh-key remove 1   # or remove SHA256:...
helmsman-config set SSH_PORT=2200  # optional, applies on the next boot
```

Adding or removing a key restarts the SSH service at once. Keys must be plain public keys (no `command=` or other options) and are checked down to the key data, so a truncated paste is refused. They are kept in `/var/lib/helmsman/ssh/authorized_keys` (mode 600). The host keys (ed25519 and ECDSA) are made on the first boot that needs them and kept next to it, so clients see the same host key after reboots and updates. To log in from the first boot, seed keys at build time:

```sh
AUTHORIZED_KEYS=~/.ssh/id_ed25519.pub scripts/make-image.sh
```

## Watchdog
A kernel panic reboots the node (`panic=10`), but a node can also hang without panicking: a deadlock, a driver stuck with interrupts off, userland starved of memory. The `watchdog` service arms a watchdog timer and feeds it every `WATCHDOG_TIMEOUT`/4 seconds; when the node stops feeding it, the timer resets the machine `WATCHDOG_TIMEOUT` seconds later (machine.conf, default 60).

- **Hardware first.** The service loads any watchdog driver (a module under `drivers/watchdog`) that matches a device on the machine, unless the initramfs already did. A hardware watchdog resets the board even when the kernel itself hangs.
- **softdog otherwise.** With no hardware watchdog the kernel's softdog is used. It is a kernel timer, so it catches a stuck userland but not a kernel that hangs with interrupts off.
- **Updates.** GRUB clears `try_slot` before it boots a trial slot, so a trial boot that hangs and is reset boots the previous slot, as a panic or a failed health check does.
- **How the last boot ended.** The service leaves a marker on `/var` while the node runs and a clean shutdown removes it. If the next boot finds it, the previous boot ended in a watchdog reset, a panic or a power loss. That is logged and shown as `LAST_BOOT`.

```sh
helmsman-watchdog status
# STATE=armed  DEVICE=/dev/watchdog0  IDENTITY=i6300ESB timer  KIND=hardware  TIMEOUT=60  LAST_BOOT=clean
helmsman-config set WATCHDOG_TIMEOUT=30   # applies on the next boot; 0 turns the watchdog off
helmsman-logs watchdog
```

`STATE` is `armed`, `off` (`WATCHDOG_TIMEOUT=0`), `none` (no device, not even softdog), `disarmed` (the device stopped) or `starting`. `LAST_BOOT` is `clean`, `unclean`, `watchdog` (the driver reports that it made the reset) or `unknown` (first boot). A clean shutdown disarms the watchdog. The watchdog guards the machine. Whether containerd and the kubelet are healthy is the update health gate's job.

## Disk layout
| Partition | Label | Mounted at | Mode | Holds |
|---|---|---|---|---|
| p1 | `helmsman-boot` | (only while updating) | rw | GRUB, its config and its environment block (`slot`, `try_slot`) |
| p2 | `helmsman-root-a` | `/` when slot A runs | ro | the OS: kernel, `/etc` config (containerd, kubelet, s6 services) |
| p3 | `helmsman-root-b` | `/` when slot B runs | ro | the other copy of the OS; empty until the first update |
| p4 | `helmsman-data` | `/var` | rw | containerd images and snapshots, kubelet state and certificates, cluster join settings, machine config, SSH keys and host keys, the watchdog's boot marker, update downloads and log, DHCP leases, service logs |

The kernel finds its root by MBR partition id (`root=PARTUUID=<disk id>-02` or `-03`), so slot labels never decide what boots. `/run`, `/tmp` and `/dev/shm` are tmpfs. `/etc/resolv.conf` is a symlink to `/run/resolv.conf`, written by dhclient (its script follows the symlink) or, for a static address, by the network service. `/etc/hosts` is a symlink to `/run/hosts`, written at boot by `helmsman-config apply`. Init runs `fsck` on the data partition before mounting it, and shutdown unmounts it cleanly. If the data partition is missing, `/var` falls back to a tmpfs and nothing persists. Image size is set with `SIZE` (default 4G) and each slot with `SLOT_MIB` (default 1280); the data partition gets the rest.

```sh
scripts/setup-host.sh     # install tooling
scripts/build-rootfs.sh   # debootstrap minbase -> build/rootfs
scripts/make-image.sh     # BIOS/MBR A/B image -> build/helmsman.img, update payload -> build/helmsman-root.ext4
scripts/test-boot.sh      # headless boot + reboot check (no KVM, so several minutes)
scripts/test-join.sh      # helmsman-join on the host against a fake API server (seconds)
scripts/test-cluster-join.sh  # boot, join the fake API server from join.env, reboot (several minutes)
scripts/test-update.sh    # helmsman-update on the host with file-backed slots (seconds)
scripts/test-update-boot.sh   # update over HTTP, health-gated trial, broken update rolled back (several minutes)
scripts/test-config.sh    # helmsman-config on the host (seconds)
scripts/test-config-boot.sh   # host name, static network, NTP, node labels/taints, back to DHCP (several minutes)
scripts/test-logs.sh      # helmsman-logs on the host (seconds)
scripts/test-access-boot.sh   # service logs, SSH key login, password refused, logs and host key across a reboot (several minutes)
scripts/test-watchdog-boot.sh # i6300esb armed, a frozen feeder resets the node and the next boot knows, off disarms, softdog without hardware (several minutes)
scripts/run-qemu.sh       # boot interactively on the serial console (NETDEV_OPTS=hostfwd=tcp:127.0.0.1:2222-:22 for SSH; WATCHDOG_DEVICE= for no i6300esb)
```

## Not affiliated with Debian
Helmsman is an independent experiment built on Debian packages. It is not affiliated with or endorsed by the Debian project.

## Licenses
Helmsman's own code is MIT (see [LICENSE](LICENSE)). Packages included in images keep their own licenses.
