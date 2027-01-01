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
- Graceful shutdown: pods get their preStop hooks and grace periods at every reboot and poweroff
- Private registries: mirrors, private CAs and logins, so a node can run without Internet access
- Boots on BIOS and UEFI, fills the disk it is on, and installs itself from a USB stick
- Pods without a cluster: put a manifest on a node, or in the image, and it runs there
- Images without a registry: keep container images on a node, or in the image, and pods start with no network at all
- Self-checks: one command says what is wrong with a node, and the cluster sees it as a node condition
- Resets: take a node out of its cluster, or make the machine as new, with one command
- Many nodes from one place: status, settings, and rolling reboots and updates over SSH, from your own machine
- One image for every machine: per-machine settings are kept on `/var`
- Kernel settings and modules per machine, for the pods that need them
- Logs on a syslog server too, so they are there when the node is not
- Rotated service logs, key-only SSH, and a watchdog that resets a hung node

## Build and run
```sh
scripts/setup-host.sh     # install build tooling
scripts/build-rootfs.sh   # build the root filesystem
scripts/make-image.sh     # build/helmsman.img and the update payload build/helmsman-root.ext4
scripts/run-qemu.sh       # boot it on the serial console (root, no password)
FIRMWARE=uefi scripts/run-qemu.sh   # the same through UEFI
```

Tests are the `scripts/test-*.sh` scripts. The `*-boot.sh` ones boot QEMU and take several minutes. The `test-drain*.sh` ones, `test-reset-boot.sh` and `test-shutdown-boot.sh` run a real Kubernetes control plane on the build host, downloaded on first use. `test-disk.sh` works on loop devices and needs sudo. `test-registry-pull.sh` and `test-shutdown.sh` run the image's containerd on the build host and need sudo.

## Physical machines
The default image has Debian's cloud kernel, which is for virtual machines. For physical ones, build with the generic kernel and write the image to a USB stick:
```sh
export OUT=build/metal
KERNEL=generic scripts/build-rootfs.sh
scripts/make-image.sh
sudo dd if=build/metal/helmsman.img of=/dev/sdX bs=4M conv=fsync   # erases the stick
```
Boot the machine from the stick, log in on the screen or the serial console, and install onto the internal disk:
```sh
helmsman-disk list                                             # which disks would do, and why not the others
helmsman-disk install /dev/nvme0n1 --set HOSTNAME=edge-7       # erases it, after asking for its name
```
The disk gets the running OS and the stick's settings, SSH keys, [pods](#pods-without-a-cluster), [kept images](#images-without-a-registry) and `join.env`; `--set` changes [machine settings](#machine-settings) on the way, so one stick does for many machines. Logs, other images and the kubelet's certificate stay behind. Then power off, take out the stick and boot. A stick with a `join.env` joins the cluster itself when it boots, so leave that out of the image and run `helmsman-join` after installing if you do not want that.

Secure Boot has to be off. Hardware that needs firmware files from Debian's `non-free-firmware` is not supported yet.

At every boot the data partition takes the free space behind it, so `/var` fills whatever disk the image is on, also after a virtual disk was enlarged. `helmsman-config set GROW_DATA=no` leaves that space alone (seed it with `MACHINE_CONF` to have it from the first boot). `helmsman-disk status` shows the disk.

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

## Pods without a cluster
A node also runs pods of its own, whether it joined a cluster or not:
```sh
helmsman-pod add web.yaml            # one Pod per file; the same name again replaces it
curl -fsS https://example.com/web.yaml | helmsman-pod add -
helmsman-pod list                    # state, containers ready, restarts
helmsman-pod logs web -f
helmsman-pod remove web
```
They start at every boot, without any API server, and stay through OS updates. To have them on every machine from an image, build it with `PODS=web.yaml` or `PODS=directory/`.

These are the kubelet's static pods, so:
- A manifest is a plain `Pod`, not a Deployment, and cannot use ConfigMaps, Secrets, service accounts or volume claims. Put settings in `env` and data in a `hostPath` volume under `/var/lib`.
- Without a cluster there is no pod network: set `hostNetwork: true`. `helmsman-pod add` warns about both.
- On a joined node they show up in `kubectl get pods` as `NAME-NODE`, but can only be changed on the node. A drain leaves them where they are.
- `helmsman-reset cluster` keeps them, `helmsman-reset factory` removes them, also with `--keep-settings`.

Manifests are kept in `/var/lib/helmsman/pods`, readable by root only. Images from a private registry need the [node's login](#private-registries-and-mirrors).

## Images without a registry
A node can keep container images itself, for a site without Internet access or a pod that must start whatever the network does. Save them where there is a registry, by name and for amd64:
```sh
docker pull --platform linux/amd64 nginx:1.27
docker pull --platform linux/amd64 registry.k8s.io/pause:3.10
docker save nginx:1.27 registry.k8s.io/pause:3.10 | gzip > web.tar.gz
```
Then give them to a node, or to every machine from an image:
```sh
ssh root@NODE helmsman-image add - < web.tar.gz
helmsman-image list                  # on the node: loaded or not, size, archive
helmsman-image missing               # what its own pods need that is not kept here
PODS=web.yaml IMAGES=web.tar.gz scripts/make-image.sh   # IMAGES also takes a directory
```
Every pod also needs the pause image, so keep that one too; `missing` and `make-image.sh` tell you when it is not there. The images are loaded on the first boot, before the pods start.

- An image tagged `latest`, or not at all, is asked for at the registry at every start. Use another tag, or set `imagePullPolicy: IfNotPresent` in the pod. A pod that names its image by digest (`@sha256:...`) does not find it here.
- The kubelet does not remove these images to make space. The archive stays on the node too, so an image takes about three times its size on `/var`. If the build says they do not fit, raise `SIZE` (default 4G).
- A new archive with the same names replaces the old one. `helmsman-image remove NAME` stops keeping an archive, with everything in it.
- `helmsman-reset cluster` keeps them and loads them again, `helmsman-reset factory` removes them, also with `--keep-settings`.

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

`--no-drain` skips the drain. Static pods, DaemonSet pods and pods without a controller stay and come back with the node. `emptyDir` data is lost when a pod moves, as with any eviction. A plain `reboot` does not drain, but [stops the pods properly](#reboot-and-poweroff).

The node uses its kubelet certificate for this, so there is nothing to set up, and it cannot evict pods on other nodes.

## Reboot and poweroff
```sh
reboot                       # or poweroff: stops the pods first, in the background
reboot --now                 # does not wait for them; also ends a wait that has begun
helmsman-shutdown status     # each container's grace period and hook
```
The node and its pods are first reported as not ready, so Services stop sending them traffic. Then each container gets its `preStop` hook, its stop signal, and as long as its pod's `terminationGracePeriodSeconds` say. Pods on the host's network, like network add-ons, go last. Updates, resets, the power button (also a hypervisor's shutdown request) and Ctrl-Alt-Del go the same way.

All pods together get `SHUTDOWN_TIMEOUT` seconds (default 90, `0` does not wait): raise it with `helmsman-config set` if yours need longer, and give the hypervisor at least as much. The log is `/var/log/helmsman-shutdown.log`.

## What is wrong with this node?
```sh
helmsman-doctor                      # every check, with what to do about each problem
helmsman-doctor bundle               # logs, settings and state in one .tar.gz
ssh root@NODE helmsman-doctor bundle - > node.tar.gz
```
It looks at the disk, memory, settings, kernel settings, network, clock, log server, services, containerd, the images of `helmsman-image`, the kubelet, the cluster connection and its certificate, the pods of `helmsman-pod`, updates, and how the last boot ended. It changes nothing, and exits with 1 when a check failed.

The `doctor` service does the same every `DOCTOR_INTERVAL` minutes (default 5, `0` turns it off) and logs what changed (`helmsman-logs doctor`). On a joined node it also sets the node condition `HelmsmanHealthy`, so the whole cluster can be seen at once:
```sh
kubectl get nodes -o custom-columns='NODE:.metadata.name,HEALTHY:.status.conditions[?(@.type=="HelmsmanHealthy")].status,WHY:.status.conditions[?(@.type=="HelmsmanHealthy")].message'
```
It is `False` when a check failed; warnings leave it `True` and are in the message. Kubernetes does not act on it. A node that is down cannot report, so look at `Ready` too.

The bundle leaves out private keys, registry passwords, the join token and pod logs, and blanks what looks like a token or password in the other logs. It does show addresses, host names and the pods' names and images: look through it before you send it to anyone.

## Many nodes
`scripts/helmsman-fleet.sh` runs on your own machine and reaches the nodes over SSH, so each needs your [SSH key](#machine-settings):
```sh
scripts/helmsman-fleet.sh add edge-7 192.168.1.20 lab        # name, address[:port], groups
scripts/helmsman-fleet.sh status                             # version, uptime and health of all nodes
scripts/helmsman-fleet.sh doctor @lab                        # what is wrong on each node of a group
scripts/helmsman-fleet.sh run edge-7,edge-8 helmsman-pod list
scripts/helmsman-fleet.sh set all NTP=pool.ntp.org           # applies on the next boot
scripts/helmsman-fleet.sh image @lab web.tar.gz
scripts/helmsman-fleet.sh pod @lab web.yaml
scripts/helmsman-fleet.sh reboot @lab
scripts/helmsman-fleet.sh update all https://updates.example/helmsman-root.ext4   # or --channel
```
`reboot` and `update` ask first, then take one node at a time: drain it, reboot it, and wait until it is healthy, ready and takes pods again. An update must also be kept by the node. The first node with a problem, or one that falls back to its old OS, stops everything, and the nodes after it are not touched. `WAIT` is how many seconds a node gets to come back (default 1800).

The nodes are listed in `fleet.conf`, in the current directory or in `~/.config/helmsman`. A node seen for the first time is trusted and remembered in your `known_hosts`. `HELMSMAN_SSH_OPTS="-J jumphost"` passes options to ssh.

## Leaving a cluster and factory reset
```sh
helmsman-reset cluster                    # leave the cluster; the machine's settings stay
helmsman-reset factory                    # erase all of /var: the machine comes back as new
helmsman-reset factory --keep-settings    # the same, but keep network, SSH, registry and update settings
```
Each asks for the machine's host name (skip that with `--yes`), drains the node and reboots. The files are removed during that boot, before anything uses them; a power cut only makes it start again. `--force` goes on when the pods cannot leave or the cluster no longer answers.

`cluster` removes the credentials, `join.env`, network add-on files, containers, pod logs and images, except the [kept ones](#images-without-a-registry). It leaves files that pods wrote elsewhere through `hostPath` volumes; `factory` removes those too. Without `--keep-settings` the machine comes back with DHCP and no SSH, so only do that where you can reach its console.

A node may not delete itself from the cluster, so do that before it joins again: `kubectl delete node NAME`. Settings [baked into the image](#settings-baked-into-an-image) do not come back. `/var/log/helmsman-reset.log` says what was done.

Files are deleted, not overwritten. Before a disk leaves your hands, erase the whole disk.

## Private registries and mirrors
```sh
helmsman-registry mirror docker.io https://mirror.lan            # ask the mirror first, then Docker Hub
helmsman-registry mirror registry.k8s.io https://harbor.lan/k8s --only   # a project on a server, and nothing else
helmsman-registry ca harbor.lan ca.crt                           # trust its private CA
helmsman-registry login harbor.lan 'robot$node'                  # asks for the password
helmsman-registry test registry.k8s.io/pause:3.10                # which server has it, and what is wrong with the others
helmsman-registry list
```
Names are as in an image reference, with the port if there is one. A mirror's CA and login go by the mirror's own name. `mirror default URL` is for every registry without settings of its own, and a registry that only speaks HTTP is its own mirror: `mirror reg.lan:5000 http://reg.lan:5000 --only`.

Mirrors and CAs take effect at the next pull. A changed login restarts containerd; running pods keep running. The settings also apply to the pause image, so a node with `--only` mirrors for `registry.k8s.io` and the registries of its pods needs no Internet access.

A pod's `imagePullSecrets` replace the node's login for its images, on mirrors too. Every pod on the node can use images the node's login can pull, and the password is stored readable by root in `/var/lib/helmsman/registries.conf`: use a read-only robot account.

## Machine settings
Configure the machine (applies on the next boot):
```sh
helmsman-config set HOSTNAME=edge-7 ADDRESS=192.168.1.20/24 GATEWAY=192.168.1.1 DNS=192.168.1.1
helmsman-config show
```
Other keys: `INTERFACE`, `NTP`, `NODE_LABELS`, `NODE_TAINTS`, `LOG_MAX_MB`, `LOG_SERVER` ([log server](#logs-on-another-machine)), `SSH_PORT`, `WATCHDOG_TIMEOUT`, `UPDATE_CHANNEL`, `UPDATE_INTERVAL`, `UPDATE_WINDOW`, `DRAIN_TIMEOUT`, `SHUTDOWN_TIMEOUT`, `DOCTOR_INTERVAL`, `SYSCTLS`, `MODULES` ([kernel settings](#kernel-settings-and-modules)), `GROW_DATA` (the log server, update, drain, shutdown and doctor settings take effect the next time they are used, without a reboot). Without `ADDRESS` the node uses DHCP.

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

## Logs on another machine
A node that is dead cannot show its logs, so send them to a syslog server as well:
```sh
helmsman-config set LOG_SERVER=logs.lan:514         # TCP; udp://logs.lan:514 for UDP
helmsman-logs log-forward                            # did it connect?
scripts/helmsman-fleet.sh set all LOG_SERVER=logs.lan:514   # the same on every node
```
It takes effect within seconds, without a reboot, and sends the logs of all services and of the kernel. Pod logs are not included: use your cluster's log collector for those.

Messages are RFC 5424, one per line, with the node's host name and the service's name; lines of the kubelet and containerd keep their severity. Over TCP, what the server missed is sent when it is back, as far as `LOG_MAX_MB` goes back, and a broken connection may repeat a few lines. Over UDP lines can be lost. `helmsman-doctor` warns while the server cannot be reached.

Nothing is encrypted, and logs can hold names and addresses, so keep this on a network you trust.

## Kernel settings and modules
Some pods need more from the node's kernel than its defaults, like Elasticsearch, WireGuard or iSCSI storage:
```sh
helmsman-config set SYSCTLS=vm.max_map_count=262144,fs.inotify.max_user_instances=1024 MODULES=wireguard,iscsi_tcp
helmsman-kernel apply                # now; at every boot it happens before the pods start
helmsman-kernel status               # what is set, and what the kernel made of it
```
`set` replaces the whole list. Quote a value with spaces: `'SYSCTLS=net.ipv4.ip_local_port_range=1024 65000'`. What you take out keeps its value until the next reboot. Settings that Helmsman or the kubelet need, like `net.ipv4.ip_forward`, are refused.

If the node goes down within about two minutes of applying them at boot, the next boot leaves them out, so a bad value does not keep a machine from starting. A power cut in that time looks the same. `helmsman-doctor` says so, and `helmsman-kernel apply` tries them again.

Modules come from the image's own kernel. The default cloud kernel has fewer than the generic one (see [Physical machines](#physical-machines)).

## Settings baked into an image
```sh
JOIN_ENV=join.env MACHINE_CONF=machine.conf AUTHORIZED_KEYS=~/.ssh/id_ed25519.pub scripts/make-image.sh
```
`join.env` holds `SERVER=`, `TOKEN=` and `CA_HASH=`, so every machine joins on first boot.

Registry settings can be prepared on the build host and baked in too:
```sh
export HELMSMAN_REGISTRIES=registries.conf
sh overlay/usr/sbin/helmsman-registry mirror docker.io https://mirror.lan --only
REGISTRIES=registries.conf scripts/make-image.sh
```

## Disk layout
| Partition | Holds |
|---|---|
| p14 | GRUB for BIOS |
| p15 EFI | GRUB for UEFI |
| p1 boot | GRUB's menu and the slot it boots |
| p2 root A | the OS, read-only |
| p3 root B | the other OS copy, used by updates |
| p4 data (`/var`) | images, kubelet state, config, SSH keys, logs; the rest of the disk |

Images from before UEFI support have an MBR disk with only p1 to p4. Nodes made from them keep working and take updates, but still boot through BIOS only.

## License
MIT for Helmsman's own code (see [LICENSE](LICENSE)); packages in the image keep their own licenses. Helmsman is not affiliated with or endorsed by the Debian project.
