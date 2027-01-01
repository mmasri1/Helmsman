#!/usr/bin/env bash
# Acceptance for a node that stands alone, without any network beyond its own machine: an image
# built with PODS=, IMAGES= and MACHINE_CONF= (in build/node-test), booted in QEMU with the
# network restricted to SSH into the node and one log server.
#  1. first boot: the images are loaded and the pods run, with no registry to ask; the kernel
#     settings and modules are in effect; helmsman-doctor finds nothing but the pod with a bad image,
#  2. helmsman-pod add, list, logs and remove; a support bundle over SSH; containerd down is a FAIL,
#  3. the logs of the services and the kernel arrived at the log server,
#  4. a crash right after the boot: the kernel settings are left out at the next one, and come back,
#  5. after a clean reboot the pods run again, and so after helmsman-reset cluster; images that
#     cannot be loaded do not keep the kubelet from starting.
# Needs sudo, for make-image.sh. KEEP=1 uses the image of the last run. TIMEOUT is per phase (seconds).
cd "$(dirname "$0")/.."
export PATH="$PATH:/usr/sbin:/sbin"
TIMEOUT=${TIMEOUT:-420}
PORT=${PORT:-$((20000 + RANDOM % 10000))}
OUT=build/node-test
LOG=build/node-boot.log
fail() { echo "FAIL: $1"; tail -n 25 "$LOG"; exit 1; }
[ -d build/rootfs ] || { echo "run scripts/build-rootfs.sh first"; exit 1; }
mkdir -p "$OUT"; ln -sfn ../rootfs "$OUT/rootfs"
T=$(mktemp -d) || exit 1; QPID=
trap 'kill $QPID 2>/dev/null; rm -rf "${T:?}" "$OUT/test.img"' EXIT

pod() { # NAME IMAGE TEXT: prints TEXT, then a line every second
  printf 'apiVersion: v1\nkind: Pod\nmetadata:\n  name: %s\nspec:\n  hostNetwork: true\n  terminationGracePeriodSeconds: 1\n  containers:\n  - name: c\n    image: %s\n    command: [/bin/busybox, sh, -c, "echo %s; i=0; while :; do i=$((i+1)); echo tick $i; /bin/busybox sleep 1; done"]\n' "$1" "$2" "$3"
}
if [ -z "${KEEP-}" ] || [ ! -s "$OUT/helmsman.img" ]; then
  mkdir -p "$T/pods" "$T/images"
  pod web box:1 hello-web > "$T/pods/web.yaml"; pod broken nowhere.lan/none:1 never > "$T/pods/broken.yaml"
  python3 scripts/fake-image.py "$T/images/box.tar" docker.io/library/box:1 --format new
  python3 scripts/fake-image.py "$T/images/pause.tar" registry.k8s.io/pause:3.10 --text pause; gzip "$T/images/pause.tar"
  echo 'SYSCTLS=vm.max_map_count=262144,net.ipv4.ip_local_port_range=20000 60001
MODULES=wireguard
LOG_SERVER=10.0.2.100:514' > "$T/machine.conf"
  ssh-keygen -q -t ed25519 -N "" -f "$T/key"; cp "$T/key" "$OUT/key"; chmod 600 "$OUT/key"
  OUT=$OUT PODS=$T/pods IMAGES=$T/images MACHINE_CONF=$T/machine.conf AUTHORIZED_KEYS=$T/key.pub \
    scripts/make-image.sh > "$T/make.log" 2>&1 || { tail "$T/make.log"; exit 1; }
  grep -q 'broken: nowhere.lan/none:1' "$T/make.log" && ! grep -q 'web: ' "$T/make.log" && echo "ok: the build names the one image it lacks" || { cat "$T/make.log"; fail "make-image said nothing about the missing image"; }
fi
IMG=$OUT/test.img; cp --sparse=always "$OUT/helmsman.img" "$IMG"
# The log server: what each connection sends goes to one file.
: > "$T/got"; printf '#!/bin/sh\nexec cat >> %s\n' "$T/got" > "$T/recv"; chmod +x "$T/recv"
start() { # a VM, its output after that of the one before
  IMG=$IMG NETDEV_OPTS="restrict=on,hostfwd=tcp:127.0.0.1:$PORT-:22,guestfwd=tcp:10.0.2.100:514-cmd:$T/recv" \
    scripts/run-qemu.sh < /dev/null >> "$LOG" 2>&1 & QPID=$!
}
n() { ssh -i "$OUT/key" -p "$PORT" -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR root@127.0.0.1 "$@"; }
wait_true() { # shell condition, label
  local t=$SECONDS
  while [ $((SECONDS - t)) -lt "$TIMEOUT" ]; do
    eval "$1" && { echo "ok: $2 (~$((SECONDS - t))s)"; return; }
    kill -0 $QPID 2>/dev/null || fail "qemu exited waiting for: $2"
    sleep 2
  done
  n 'helmsman-doctor; helmsman-pod list; helmsman-image list; tail -n 5 /var/log/helmsman/images/current /var/log/helmsman/kubelet/current' 2>&1 | tail -n 40
  fail "timeout waiting for: $2"
}
now() { eval "$1" && echo "ok: $2" || { n 'helmsman-doctor; helmsman-pod list' 2>&1 | tail -n 30; fail "$2"; }; }
up() { wait_true '[ "$(n "cat /proc/sys/kernel/random/boot_id" 2>/dev/null)" != "$BOOT" ] && n true 2>/dev/null' "$1"; BOOT=$(n 'cat /proc/sys/kernel/random/boot_id'); }
running() { n 'helmsman-pod list' 2>/dev/null | grep -Eq "^$1 +Running +1/1"; }

# 1. The first boot.
: > "$LOG"; BOOT=; start; up "first boot: SSH answers"
wait_true 'running web' "the pod runs, with no registry"
now 'n "helmsman-image list" | grep -c "^Loaded" | grep -qx 2 && n "helmsman-logs images" | grep -q "loading docker.io/library/box:1"' "both images were loaded from the archives"
now '[ "$(n "cat /proc/sys/vm/max_map_count; tr \"\\t\" - < /proc/sys/net/ipv4/ip_local_port_range; ls -d /sys/module/wireguard" | tr "\n" " ")" = "262144 20000-60001 /sys/module/wireguard " ] && n helmsman-kernel status >/dev/null' "the kernel settings and the module are in effect"
now 'n "helmsman-logs kubelet --all" | grep -m1 -n "helmsman-kernel: vm.max_map_count = 262144" >/dev/null' "set by the kubelet's service"
wait_true 'n helmsman-doctor > "$T/doctor"' "helmsman-doctor: nothing failed"
now 'grep -q "^warn  pods  *broken (.*0/1 ready)" "$T/doctor" && [ "$(grep "^warn" "$T/doctor" | awk "{print \$2}" | tr "\n" " ")" = "network pods " ] && grep -q "no default route" "$T/doctor"' "it warns of the pod whose image is not there, and that this network leads nowhere"
now 'grep -q "^ok  *services  *all 1[0-9] running" "$T/doctor" && grep -q "^ok  *logs  *sent to 10.0.2.100:514" "$T/doctor"' "services and log server are fine"

# 2. Pods and the bundle.
now '[ "$(n "helmsman-pod logs web --all" | sed -n 1p | cut -d" " -f2-)" = hello-web ] && n "timeout 4 helmsman-pod logs web -n 1 -f" | grep -c tick | grep -q "[2-9]"' "helmsman-pod logs, and -f"
pod more box:1 hello-more | n 'helmsman-pod add -' >/dev/null
wait_true 'running more' "a pod added over SSH runs"
n 'helmsman-pod remove more' >/dev/null
wait_true '! n "ps -eo args" | grep -q "[h]ello-more"' "and is gone after remove"
n 'helmsman-doctor bundle -' > "$T/b.tar.gz" 2>/dev/null
now 'tar -tzf "$T/b.tar.gz" > "$T/list" && grep -q doctor.txt "$T/list" && grep -q logs/kubelet "$T/list" && ! tar -xOzf "$T/b.tar.gz" | grep -aq "PRIVATE KEY"' "a support bundle over SSH"
n 's6-svc -d /run/service/containerd'
wait_true '! n helmsman-doctor > "$T/doctor" && grep -q "^FAIL  containerd" "$T/doctor" && grep -q "^FAIL  services .*containerd" "$T/doctor"' "containerd down: helmsman-doctor fails and says so"
n 's6-svc -u /run/service/containerd'
wait_true 'n helmsman-doctor >/dev/null' "up again: it does not"

# 3. The log server.
wait_true 'grep -aq " helmsman kubelet - - - " "$T/got" && grep -aq " helmsman containerd - - - " "$T/got" && grep -aq "^<[0-7]>1 .* helmsman kernel - - - .*Linux version" "$T/got"' "the kubelet's, containerd's and the kernel's logs arrived"

# 4. Crashes. First one after the settings were kept, then one right after they were applied.
wait_true 'n "[ ! -e /var/lib/helmsman/kernel.trying ]"' "after two minutes the kernel settings are kept"
kill -KILL $QPID; wait $QPID 2>/dev/null; start; up "a crash later on: SSH answers again"
wait_true '[ "$(n "cat /proc/sys/vm/max_map_count")" = 262144 ]' "the settings are applied as before"
wait_true 'n "[ -e /var/lib/helmsman/kernel.trying ]"' "and are on trial again"
sleep 45   # what is logged in the last half minute or so before a crash is not on the disk yet
now 'n "sed -n 1p /proc/uptime; [ -e /var/lib/helmsman/kernel.trying ]"' "still on trial"
kill -KILL $QPID; wait $QPID 2>/dev/null; start; up "a crash within two minutes: SSH answers again"
wait_true 'n "[ -e /var/lib/helmsman/kernel.bad ]" && running web' "this time the settings are left out, and the pod runs"
now '[ "$(n "cat /proc/sys/vm/max_map_count")" != 262144 ] && n helmsman-doctor | grep -q "^warn  kernel .*went down"' "helmsman-doctor says so"
n "ls -l /var/log/helmsman/kubelet; helmsman-logs kubelet --all" > "$T/klog"
now 'grep -a "helmsman-kernel: \|^-.*@" "$T/klog"; [ "$(grep -c "helmsman-kernel: vm.max_map_count = 262144" "$T/klog")" = 2 ]' "helmsman-logs still has what was logged before both crashes"
now 'n helmsman-kernel apply >/dev/null && n helmsman-kernel status >/dev/null && n "[ ! -e /var/lib/helmsman/kernel.bad ]"' "helmsman-kernel apply brings them back"

# 5. Clean reboots: soon after the boot is fine then.
n reboot; up "a clean reboot: SSH answers again"
wait_true 'running web' "the pod runs again"
now 'n helmsman-kernel status >/dev/null' "with the kernel settings"
n reboot; up "another, within two minutes of the boot"
wait_true 'n helmsman-kernel status >/dev/null' "which does not count as a crash"
now 'grep -aq "n* log-forward - - - .*sending to" "$T/got"' "the log server was connected again"
n 'helmsman-reset cluster --yes' >/dev/null 2>&1; up "helmsman-reset cluster: SSH answers again"
wait_true 'running web && n "helmsman-logs images --all" | grep -c "loading docker.io/library/box:1" | grep -qx 2' "the images were loaded once more, and the pod runs"
n 'cd /var/lib/helmsman/images && for f in *.tar; do echo broken > "$f"; done; helmsman-reset cluster --yes' >/dev/null 2>&1; up "images that cannot be loaded: SSH answers"
wait_true 'n "helmsman-logs images" | grep -q "trying again" && n "curl -fs http://127.0.0.1:10248/healthz" | grep -q ok' "they do not keep the kubelet from starting"
n poweroff
t=$SECONDS; while kill -0 $QPID 2>/dev/null; do [ $((SECONDS - t)) -lt 120 ] || fail "qemu still running after poweroff"; sleep 1; done
echo "ok: clean poweroff (~$((SECONDS - t))s)"; echo PASS
