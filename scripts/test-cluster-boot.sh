#!/usr/bin/env bash
# Acceptance for a node in a cluster: a copy of build/helmsman.img in QEMU, a real control plane on
# the build host (scripts/test-control-plane.sh), and a syslog server there (scripts/fake-syslog.py).
#  1. the node joins, and its HelmsmanHealthy condition appears and stays when the kubelet restarts,
#  2. containerd down makes it False, and up again True; the time it changed is kept in between,
#  3. helmsman-pod: a static pod is in the cluster as a mirror pod, and list and logs know it,
#  4. a reboot: the last lines of the services before it reach the log server, and none comes twice,
#  5. without the API server helmsman-pod logs still shows what is on the disk.
# Images come from scripts/fake-registry.py. TIMEOUT is per phase (seconds).
cd "$(dirname "$0")/.."
export PATH="$PATH:/usr/sbin:/sbin"
TIMEOUT=${TIMEOUT:-420}
PORT=${PORT:-$((20000 + RANDOM % 9000))}   # SSH; then the registry, the log server, and the API server (two)
APIPORT=$((PORT + 3))
LOG=build/cluster-boot.log
CP=build/cluster-cp
IMG=build/cluster-test.img
fail() { echo "FAIL: $1"; n 'helmsman-doctor; helmsman-pod list; tail -n 5 /var/log/helmsman/doctor/current' 2>&1 | tail -n 35; k get nodes,pods -A -o wide 2>/dev/null; tail -n 5 "$LOG"; exit 1; }
k() { "$CP/kubectl" --kubeconfig "$CP/admin.conf" "$@"; }
[ -s build/helmsman.img ] || { echo "run scripts/make-image.sh first"; exit 1; }
T=$(mktemp -d) || exit 1; PIDS=(); QPID=
trap 'kill $QPID "${PIDS[@]}" 2>/dev/null; scripts/test-control-plane.sh stop "$CP"; rm -rf "${T:?}" "$IMG" "$CP"' EXIT
scripts/test-control-plane.sh stop "$CP"; rm -rf "$CP"; : > "$LOG"

: > "$T/got"
python3 scripts/fake-syslog.py $((PORT + 2)) "$T/got" & PIDS+=($!)
python3 scripts/fake-registry.py --port $((PORT + 1)) --repo pause --repo library/box & PIDS+=($!)
scripts/test-control-plane.sh start "$CP" "$APIPORT" || { echo "FAIL: no control plane"; exit 1; }

ssh-keygen -q -t ed25519 -N "" -f "$T/key"
printf 'HOSTNAME=edge\nDOCTOR_INTERVAL=1\nLOG_SERVER=10.0.2.2:%s\n' $((PORT + 2)) > "$T/machine.conf"
cp --sparse=always build/helmsman.img "$IMG"
printf '%s\n' "mkdir /lib/helmsman" "mkdir /lib/helmsman/ssh" "write $T/key.pub /lib/helmsman/ssh/authorized_keys" \
  "write $T/machine.conf /lib/helmsman/machine.conf" > "$T/cmds"
debugfs -w -f "$T/cmds" "$IMG?offset=$(( $(partx -rgo START -n 4 "$IMG") * 512 ))" >/dev/null 2>&1
IMG=$IMG NETDEV_OPTS="hostfwd=tcp:127.0.0.1:$PORT-:22" scripts/run-qemu.sh < /dev/null > "$LOG" 2>&1 & QPID=$!

n() { ssh -i "$T/key" -p "$PORT" -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR root@127.0.0.1 "$@"; }
wait_true() { # shell condition, label
  local t=$SECONDS
  while [ $((SECONDS - t)) -lt "$TIMEOUT" ]; do
    eval "$1" && { echo "ok: $2 (~$((SECONDS - t))s)"; return; }
    kill -0 $QPID 2>/dev/null || fail "qemu exited waiting for: $2"
    sleep 2
  done
  fail "timeout waiting for: $2"
}
now() { eval "$1" && echo "ok: $2" || fail "$2"; }
cond() { k get node edge -o jsonpath="{.status.conditions[?(@.type==\"$1\")].$2}" 2>/dev/null; }

# 1. Join.
wait_true 'n true 2>/dev/null' "SSH answers"
n "helmsman-registry mirror default http://10.0.2.2:$((PORT + 1)) --only; echo '{\"cniVersion\":\"1.0.0\",\"name\":\"test\",\"plugins\":[{\"type\":\"loopback\"}]}' > /etc/cni/net.d/10-test.conflist
  helmsman-join --server https://10.0.2.2:$APIPORT --token abcdef.0123456789abcdef --ca-cert-hash $(cat "$CP/ca-hash") --node-name edge" > "$T/join" 2>&1 || { cat "$T/join"; fail "helmsman-join"; }
wait_true '[ "$(cond Ready status)" = True ]' "the node joined and is ready"
wait_true '[ "$(cond HelmsmanHealthy status)" = True ]' "HelmsmanHealthy is True"
since=$(cond HelmsmanHealthy lastTransitionTime); beat=$(cond Ready lastHeartbeatTime)
n 's6-svc -r /run/service/kubelet'
wait_true '[ "$(cond Ready lastHeartbeatTime)" != "$beat" ] && [ "$(cond Ready status)" = True ]' "the kubelet restarted and reported the node"
now '[ "$(cond HelmsmanHealthy status)" = True ] && [ "$(cond HelmsmanHealthy lastTransitionTime)" = "$since" ]' "and left our condition alone"

# 2. Something breaks.
n 's6-svc -d /run/service/containerd'
wait_true '[ "$(cond HelmsmanHealthy status),$(cond HelmsmanHealthy reason)" = False,ChecksFailed ]' "containerd down: HelmsmanHealthy is False"
now 'cond HelmsmanHealthy message | grep -q containerd && [ "$(cond HelmsmanHealthy lastTransitionTime)" != "$since" ]' "it says why, and since when"
n 's6-svc -u /run/service/containerd'
wait_true '[ "$(cond HelmsmanHealthy status)" = True ]' "up again: True"

# 3. A static pod.
printf 'apiVersion: v1\nkind: Pod\nmetadata:\n  name: web\nspec:\n  hostNetwork: true\n  containers:\n  - name: c\n    image: box:1\n    command: [/bin/busybox, sh, -c, "echo hello-web; while :; do /bin/busybox sleep 1; done"]\n' | n 'helmsman-pod add -' >/dev/null
wait_true '[ "$(k get pod web-edge -o jsonpath="{.status.phase}" 2>/dev/null)" = Running ]' "a static pod is in the cluster as a mirror pod"
wait_true 'n helmsman-pod list | grep -Eq "^web +Running +1/1"' "helmsman-pod list shows it running"
now 'n helmsman-pod logs web | grep -q "hello-web"' "helmsman-pod logs finds its log"

# 4. The logs, across a reboot.
wait_true 'grep -q " edge kubelet " "$T/got" && grep -q " edge containerd " "$T/got" && grep -q " edge kernel .*Linux version" "$T/got"' "the log server has the lines of the kubelet, containerd and the kernel"
now '! grep -a "^BAD" "$T/got"' "every one a valid RFC 5424 message"
boot=$(n 'cat /proc/sys/kernel/random/boot_id'); n reboot
wait_true 'b=$(n "cat /proc/sys/kernel/random/boot_id" 2>/dev/null) && [ -n "$b" ] && [ "$b" != "$boot" ]' "rebooted"
wait_true '[ "$(cond Ready status)" = True ] && n helmsman-pod list | grep -Eq "^web +Running +1/1"' "the node is ready and the pod runs again"
n 'helmsman-logs containerd --all' > "$T/all"
awk '/msg="starting containerd"/ { start = NR; last = prev } { prev = $0 } END { print last }' "$T/all" | sed 's/^[^ ]* *[^ ]* *//' | cut -c1-120 > "$T/last"
now '[ -s "$T/last" ]' "containerd's last line before the reboot: $(cut -c1-60 "$T/last")"
wait_true 'grep -Fq -f "$T/last" "$T/got"' "it reached the log server"
now '[ -z "$(grep -v " edge kernel " "$T/got" | sort | uniq -d | tee "$T/twice" | head -n 1)" ] || { head -n 5 "$T/twice"; false; }' "no line came twice"

# 5. The cluster is gone; this node is not.
scripts/test-control-plane.sh stop "$CP"
wait_true 'n helmsman-pod logs web 2>/dev/null | grep -q "hello-web"' "without the API server helmsman-pod logs still answers"
n poweroff
t=$SECONDS; while kill -0 $QPID 2>/dev/null; do [ $((SECONDS - t)) -lt 180 ] || fail "qemu still running after poweroff"; sleep 1; done
echo "ok: clean poweroff (~$((SECONDS - t))s)"; echo PASS
