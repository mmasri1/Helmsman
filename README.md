# Helmsman ⎈

A tiny, read-only Debian-based OS whose only job is to run Kubernetes pods.

## What you get
- Minimal Debian (trixie) userland, s6 instead of systemd
- containerd + kubelet, nothing more
- Read-only root; all state lives on a data partition at `/var`
- A/B updates that roll back by themselves if the node does not come up healthy
- Signed updates: a node only installs an OS image signed by a key it was built with
- Automatic updates: nodes follow an update channel and update themselves in a maintenance window
- Drain before reboot: pods move to other nodes before an update restarts theirs, within their PodDisruptionBudgets
- One image for every machine: per-machine settings are kept on `/var`
- Rotated service logs, key-only SSH, and a watchdog that resets a hung node

## Build and run
```sh
scripts/setup-host.sh     # install build tooling
scripts/build-rootfs.sh   # build the root filesystem
scripts/make-image.sh     # build/helmsman.img and the update payload build/helmsman-root.ext4
scripts/run-qemu.sh       # boot it on the serial console (root, no password)
```

Tests are the `scripts/test-*.sh` scripts. The `*-boot.sh` ones boot QEMU and take several minutes. The `test-drain*.sh` ones run a real Kubernetes control plane on the build host, downloaded on first use.

## On a node
Join a kubeadm cluster (values come from `kubeadm token create --print-join-command`):
```sh
helmsman-join --server https://10.0.0.1:6443 --token <token> --ca-cert-hash sha256:<hex>
```

Then install your cluster's network add-on as usual; what it puts in `/opt/cni/bin` and `/etc/cni/net.d` is kept on `/var`.

Update to a new OS image (a `.sha256` file is expected next to the payload):
```sh
helmsman-update install https://updates.example/helmsman-root.ext4
helmsman-update status
helmsman-update rollback
```

## Signed updates
Make a key pair once, build the image with the public key, and sign each update with the private key:
```sh
scripts/sign-update.sh keygen release.key      # release.key (keep it safe) and release.key.pub
UPDATE_KEYS=release.key.pub UPDATE_SIGN_KEY=release.key scripts/make-image.sh
```
This writes `build/helmsman-root.ext4.sig`. Put it next to the payload and its `.sha256` on the update server.

A node built with a key refuses any update that is not signed by it, before it downloads anything. A node built without keys accepts unsigned updates, as before.
```sh
helmsman-update keys                 # the keys this node trusts
helmsman-update verify payload.ext4  # check a payload without installing it
```

To change the key, ship an update that is signed with the old key and built with the new one (`UPDATE_KEYS` also takes a directory of `.pub` files). `scripts/sign-update.sh sign KEY PAYLOAD --append` adds a second signature, for when some nodes trust the old key and some the new.

## Automatic updates
Every image build also writes `build/latest`, a small channel file naming its version, payload and checksum. Copy the payload (with its `.sha256` and `.sig`) to the update server first, then `latest`. Point nodes at it:
```sh
helmsman-config set UPDATE_CHANNEL=https://updates.example/stable/latest UPDATE_WINDOW=02:00-05:00
helmsman-update check                # what the channel offers and whether this node would take it
helmsman-update auto --now           # install it now, without waiting for the window
```
The `update-agent` service checks the channel a few minutes after boot and then every `UPDATE_INTERVAL` minutes (default 360). When the channel names a version that is not running, it installs it inside `UPDATE_WINDOW` (UTC, default any time) and reboots into it. The usual checks still apply: checksum, signature, health gate and fallback.

A version whose trial fell back is remembered and not installed again, so a broken release does not reboot nodes in a loop: publish a fixed version instead. Nodes run whatever the channel names, so pointing `latest` at an older build rolls them back. The agent's log is `helmsman-logs update-agent`.

## Draining
On a node that joined a cluster, `install`, `auto` and `rollback` first cordon the node and evict its pods. The node takes pods again after the reboot, once the new OS is kept (or the old one is back) and the node is ready.
```sh
helmsman-drain status                # is the node ready and schedulable, and what a drain would evict
helmsman-drain reboot                # the same for a reboot by hand
helmsman-drain drain                 # for maintenance: stays cordoned until helmsman-drain uncordon
```
Evictions honour PodDisruptionBudgets. If pods cannot leave within `DRAIN_TIMEOUT` seconds (default 300, `0` turns draining off):
- an automatic update is postponed: the node takes pods again and retries within 30 minutes, inside the window
- `install` keeps the new version for the next reboot but does not reboot
- `rollback` reboots anyway

`--no-drain` skips the drain. Static pods, DaemonSet pods and pods without a controller stay and come back with the node. `emptyDir` data is lost when a pod moves, as with any eviction. A plain `reboot` does not drain.

The node uses its kubelet certificate for this, so there is nothing to set up, and it cannot evict pods on other nodes.

## Machine settings
Configure the machine (applies on the next boot):
```sh
helmsman-config set HOSTNAME=edge-7 ADDRESS=192.168.1.20/24 GATEWAY=192.168.1.1 DNS=192.168.1.1
helmsman-config show
```
Other keys: `INTERFACE`, `NTP`, `NODE_LABELS`, `NODE_TAINTS`, `LOG_MAX_MB`, `SSH_PORT`, `WATCHDOG_TIMEOUT`, `UPDATE_CHANNEL`, `UPDATE_INTERVAL`, `UPDATE_WINDOW`, `DRAIN_TIMEOUT` (the update and drain settings take effect at the next check, without a reboot). Without `ADDRESS` the node uses DHCP.

Enable SSH by adding a key (nothing listens until you do):
```sh
helmsman-config ssh-key add 'ssh-ed25519 AAAA... me@laptop'
```

Read logs and check the watchdog:
```sh
helmsman-logs               # list services
helmsman-logs kubelet -f    # follow one
helmsman-watchdog status
```

## Settings baked into an image
```sh
JOIN_ENV=join.env MACHINE_CONF=machine.conf AUTHORIZED_KEYS=~/.ssh/id_ed25519.pub scripts/make-image.sh
```
`join.env` holds `SERVER=`, `TOKEN=` and `CA_HASH=`, so every machine joins on first boot.

## Disk layout
| Partition | Holds |
|---|---|
| p1 boot | GRUB and the slot it boots |
| p2 root A | the OS, read-only |
| p3 root B | the other OS copy, used by updates |
| p4 data (`/var`) | images, kubelet state, config, SSH keys, logs |

## License
MIT for Helmsman's own code (see [LICENSE](LICENSE)); packages in the image keep their own licenses. Helmsman is not affiliated with or endorsed by the Debian project.
