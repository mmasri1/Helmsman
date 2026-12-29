#!/usr/bin/env bash
# Acceptance for helmsman-shutdown, on a throwaway copy of build/helmsman.img and a real control
# plane on the build host (scripts/test-control-plane.sh, 10.0.2.2 in QEMU):
#  1. the node joins and runs a service pod with a preStop hook that takes a while, and a pod that
#     runs once (restartPolicy Never), as a Job makes them; both exit with 0 when asked to stop,
#  2. `reboot`: while the hook runs the API server has the node and the pod as not ready; the pod
#     gets its hook, then its signal, and time for both,
#  3. after the reboot the service pod is ready again, and the other one failed: it did not complete,
#  4. Ctrl-Alt-Del reboots the same way,
#  5. the power button (QEMU's system_powerdown, as a hypervisor sends it) powers off the same way.
# Images come from scripts/fake-registry.py. TIMEOUT is per phase (seconds).
cd "$(dirname "$0")/.."
export PATH="$PATH:/usr/sbin:/sbin"
TIMEOUT=${TIMEOUT:-240}
APIPORT=${APIPORT:-$((30000 + RANDOM % 10000))}
PORT=${PORT:-$((20000 + RANDOM % 10000))}
LOG=build/shutdown-boot.log
FIFO=build/shutdown-stdin.fifo
CP=build/shutdown-cp
TESTIMG=build/shutdown-test.img
MON=$(mktemp -u /tmp/helmsman-mon.XXXXXX)
QPID= RPID=
k() { "$CP/kubectl" --kubeconfig "$CP/admin.conf" "$@"; }
fail() { echo "FAIL: $1"; tail -n 25 "$LOG"; k get nodes,pods -o wide 2>/dev/null; k get events 2>/dev/null | tail -n 5; exit 1; }
[ -s build/helmsman.img ] || { echo "run scripts/make-image.sh first"; exit 1; }
scripts/test-control-plane.sh stop "$CP"
rm -rf "$FIFO" "$CP"; mkfifo "$FIFO"; : > "$LOG"
trap 'kill $QPID $RPID 2>/dev/null; scripts/test-control-plane.sh stop "$CP"; rm -rf "$FIFO" "$TESTIMG" "$CP" "$MON"' EXIT
cp --sparse=always build/helmsman.img "$TESTIMG"
python3 scripts/fake-registry.py --port "$PORT" --repo pause --repo library/box & RPID=$!
scripts/test-control-plane.sh start "$CP" "$APIPORT" || fail "no control plane"

wait_true() { # shell condition, label
  local t=$SECONDS
  while [ $((SECONDS - t)) -lt "$TIMEOUT" ]; do
    eval "$1" && { echo "ok: $2 (~$((SECONDS - t))s)"; return; }
    kill -0 $QPID 2>/dev/null || fail "qemu exited waiting for: $2"
    sleep 1
  done
  fail "timeout waiting for: $2"
}
wait_for() { PATTERN=$1; wait_true 'grep -aq -e "$PATTERN" "$LOG"' "$2"; }
wait_boot() { N=$1; wait_true 'awk -v n="$N" "/automatic login/{c++} c>=n && /root@edge/{f=1} END{exit !f}" "$LOG"' "$2"; }
monitor() { python3 -c 'import socket,sys,time; s=socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); time.sleep(.5); s.sendall((sys.argv[2]+"\n").encode()); time.sleep(.5)' "$MON" "$1"; }
cond() { k get "$1" "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null; }
hooks() { echo "echo $1_\$(tr '\\n' - < /var/lib/seen/order)_\$(grep -c 'default/web/c: stopped' /var/log/helmsman-shutdown.log)_\$(cat /run/helmsman-fsck-var)_" >&3; }

# 1. A node in use.
IMG=$TESTIMG scripts/run-qemu.sh -monitor "unix:$MON,server,nowait" -serial stdio < "$FIFO" > "$LOG" 2>&1 & QPID=$!
exec 3> "$FIFO"
wait_for 'root@helmsman' "first boot reaches a shell prompt"
echo "helmsman-config set HOSTNAME=edge >/dev/null; helmsman-registry mirror default http://10.0.2.2:$PORT --only; echo '{\"cniVersion\":\"1.0.0\",\"name\":\"test\",\"plugins\":[{\"type\":\"loopback\"}]}' > /etc/cni/net.d/10-test.conflist" >&3
echo "helmsman-join --server https://10.0.2.2:$APIPORT --token abcdef.0123456789abcdef --ca-cert-hash $(cat "$CP/ca-hash") --node-name edge" >&3
wait_true '[ "$(cond node edge)" = True ]' "the node joined and is ready"
k create -f - >/dev/null <<Y
apiVersion: v1
kind: Pod
metadata: {name: web}
spec:
  nodeName: edge
  hostNetwork: true
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 40
  volumes: [{name: v, hostPath: {path: /var/lib/seen, type: DirectoryOrCreate}}]
  containers:
  - name: c
    image: box:1
    command: [/bin/busybox, sh, -c, "trap '/bin/busybox sleep 2; echo stopped >> /seen/order; exit 0' TERM; echo started >> /seen/order; while :; do /bin/busybox sleep 1; done"]
    volumeMounts: [{name: v, mountPath: /seen}]
    lifecycle: {preStop: {exec: {command: [/bin/busybox, sh, -c, "/bin/busybox sleep 12; echo hook >> /seen/order"]}}}
---
apiVersion: v1
kind: Pod
metadata: {name: once}
spec:
  nodeName: edge
  hostNetwork: true
  automountServiceAccountToken: false
  restartPolicy: Never
  containers:
  - {name: c, image: "box:1", command: [/bin/busybox, sh, -c, "trap 'exit 0' TERM; while :; do /bin/busybox sleep 1; done"]}
Y
wait_true '[ "$(cond pod web)$(cond pod once)" = TrueTrue ]' "a service pod and a pod that runs once are running"
echo 'helmsman-shutdown status' >&3
wait_for '^default/web/c  40s  SIGTERM  preStop:exec  last' "helmsman-shutdown status knows the grace period and the hook"

# 2. Reboot.
echo reboot >&3
wait_true '[ "$(cond node edge)$(cond pod web)" = FalseFalse ]' "the node and the pod are reported as not ready"
grep -aq 'default/web/c: stopped' "$LOG" && fail "too late: the pod had already stopped" || echo "ok: while the pod still runs"
wait_for 'default/web/c: stopped after [1-3][0-9]s' "it had time for its hook and its own shutdown"
wait_boot 2 "the machine is back"

# 3. What became of the pods.
wait_true '[ "$(cond node edge)$(cond pod web)" = TrueTrue ]' "the node and the service pod are ready again"
hooks S2; wait_for 'S2_started-hook-stopped-started-_1_0_' "first the hook, then the signal; /var was clean"
wait_true '[ "$(k get pod once -o jsonpath="{.status.phase}")" = Failed ]' "the pod that runs once failed: it was interrupted, not completed"

# 4 and 5. From the outside.
monitor 'sendkey ctrl-alt-delete'
wait_boot 3 "Ctrl-Alt-Del: the machine is back"
wait_true '[ "$(cond node edge)$(cond pod web)" = TrueTrue ]' "the service pod is ready again"
hooks S3; wait_for 'S3_started-hook-stopped-started-hook-stopped-started-_2_0_' "the pod had its hook and its signal"
monitor system_powerdown
t=$SECONDS
while kill -0 $QPID 2>/dev/null; do [ $((SECONDS - t)) -lt "$TIMEOUT" ] || fail "qemu still running after the power button"; sleep 1; done
echo "ok: the power button powers off (~$((SECONDS - t))s)"
[ "$(grep -ac 'default/web/c: stopped' "$LOG")" = 3 ] && echo "ok: and the pod stopped first" || fail "the pod was not stopped"
DATA="$TESTIMG?offset=$(( $(partx -rgo START -n 4 "$TESTIMG") * 512 ))"
[ "$(debugfs -R 'cat /lib/seen/order' "$DATA" 2>/dev/null | grep -c stopped)" = 3 ] && echo "ok: what it wrote last is on the disk" || fail "lost what the pod wrote"
echo PASS
