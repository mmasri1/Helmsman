# Helmsman ⎈

A tiny, read-only Debian-based OS whose only job is to run Kubernetes pods.

## What you get
- Minimal Debian (trixie) userland, s6 instead of systemd
- containerd + kubelet, nothing more
- Read-only root; all state lives on a data partition at `/var`
- A/B updates that roll back by themselves if the node does not come up healthy
- Signed updates: a node only installs an OS image signed by a key it was built with
- One image for every machine: per-machine settings are kept on `/var`
- Rotated service logs, key-only SSH, and a watchdog that resets a hung node

## Build and run
```sh
scripts/setup-host.sh     # install build tooling
scripts/build-rootfs.sh   # build the root filesystem
scripts/make-image.sh     # build/helmsman.img and the update payload build/helmsman-root.ext4
scripts/run-qemu.sh       # boot it on the serial console (root, no password)
```

Tests are the `scripts/test-*.sh` scripts. The `*-boot.sh` ones boot QEMU and take several minutes.

## On a node
Join a kubeadm cluster (values come from `kubeadm token create --print-join-command`):
```sh
helmsman-join --server https://10.0.0.1:6443 --token <token> --ca-cert-hash sha256:<hex>
```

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

Configure the machine (applies on the next boot):
```sh
helmsman-config set HOSTNAME=edge-7 ADDRESS=192.168.1.20/24 GATEWAY=192.168.1.1 DNS=192.168.1.1
helmsman-config show
```
Other keys: `INTERFACE`, `NTP`, `NODE_LABELS`, `NODE_TAINTS`, `LOG_MAX_MB`, `SSH_PORT`, `WATCHDOG_TIMEOUT`. Without `ADDRESS` the node uses DHCP.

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
