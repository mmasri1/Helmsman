#!/usr/bin/env bash
# Acceptance for helmsman-reset, on a throwaway copy of build/helmsman.img and a real control
# plane on the build host (scripts/test-control-plane.sh, 10.0.2.2 in QEMU):
#  1. the node joins, gets ready with a CNI config, and runs a pod that writes to the host,
#  2. `cluster` drains it and reboots: the kubelet is on its own again, with no credentials,
#     containers or images of the cluster, while the machine's settings and files stay,
#  3. it can join again, under another name,
#  4. `factory` leaves the /var of the build: no settings, no cluster, no files from pods, and
#     containerd and the kubelet come up on it; one more boot finds nothing left to do.
# The guest pulls registry.k8s.io/pause, so it needs the internet. TIMEOUT is per phase (seconds).
cd "$(dirname "$0")/.."
TIMEOUT=${TIMEOUT:-1200}
APIPORT=${APIPORT:-$((30000 + RANDOM % 10000))}
LOG=build/reset-boot.log
FIFO=build/reset-stdin.fifo
CP=build/reset-cp
TESTIMG=build/reset-test.img
QPID=
k() { "$CP/kubectl" --kubeconfig "$CP/admin.conf" "$@"; }
fail() { echo "FAIL: $1"; tail -n 25 "$LOG"; k get nodes,pods -o wide 2>/dev/null; exit 1; }
[ -s build/helmsman.img ] || { echo "run scripts/make-image.sh first"; exit 1; }
scripts/test-control-plane.sh stop "$CP"
rm -rf "$FIFO" "$CP"; mkfifo "$FIFO"; : > "$LOG"
trap 'kill $QPID 2>/dev/null; scripts/test-control-plane.sh stop "$CP"; rm -rf "$FIFO" "$TESTIMG" "$CP"' EXIT
cp --sparse=always build/helmsman.img "$TESTIMG"
scripts/test-control-plane.sh start "$CP" "$APIPORT" || fail "no control plane"

wait_true() { # shell condition, label
  for ((i=0; i<TIMEOUT; i+=2)); do
    eval "$1" && { echo "ok: $2 (~${i}s)"; return; }
    kill -0 $QPID 2>/dev/null || fail "qemu exited waiting for: $2"
    sleep 2
  done
  fail "timeout waiting for: $2"
}
wait_for() { PATTERN=$1; wait_true 'grep -aq -e "$PATTERN" "$LOG"' "$2"; }
# A shell prompt of the Nth boot, as HOST.
wait_boot() { N=$1 HOST=$2; wait_true 'awk -v n="$N" -v h="root@$HOST" "/automatic login/{c++} c>=n && index(\$0, h){f=1} END{exit !f}" "$LOG"' "$3"; }
ready() { [ "$(k get node "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
join() { # node name
  echo "helmsman-join --server https://10.0.2.2:$APIPORT --token abcdef.0123456789abcdef --ca-cert-hash $(cat "$CP/ca-hash") --node-name $1" >&3
  echo "echo '{\"cniVersion\":\"1.0.0\",\"name\":\"test\",\"plugins\":[{\"type\":\"loopback\"}]}' > /etc/cni/net.d/10-test.conflist" >&3
}
# Healthy, and which config it runs with. (Markers are built with $(...) so the tty echo cannot match.)
kubelet() { # marker config label
  echo "echo $1_\$(for i in \$(seq 200); do busybox wget -qO- http://127.0.0.1:10248/healthz 2>/dev/null | grep -q ok && { echo healthy; exit; }; sleep 2; done)_\$(tr '\\0' ' ' < /proc/\$(s6-svstat -o pid /run/service/kubelet)/cmdline | grep -o 'kubelet[a-z-]*.yaml')_" >&3
  wait_for "$1_healthy_$2_" "$3"
}

# 1. A node in use.
IMG=$TESTIMG scripts/run-qemu.sh < "$FIFO" > "$LOG" 2>&1 & QPID=$!
exec 3> "$FIFO"
wait_boot 1 helmsman "first boot reaches a shell prompt"
kubelet K1 kubelet.yaml "the kubelet is healthy, standalone"
echo 'helmsman-config set HOSTNAME=edge-7 DRAIN_TIMEOUT=60 >/dev/null; echo mine > /var/lib/mine' >&3
join old-name
wait_true 'ready old-name' "the node joined and is ready"
k create -f - >/dev/null <<Y
{apiVersion: v1, kind: Pod, metadata: {name: web}, spec: {nodeName: old-name, hostNetwork: true, automountServiceAccountToken: false,
  containers: [{name: c, image: "registry.k8s.io/pause:3.10", volumeMounts: [{name: v, mountPath: /data}]}],
  volumes: [{name: v, hostPath: {path: /var/lib/from-pod, type: DirectoryOrCreate}}]}}
Y
wait_true '[ "$(k get pod web -o jsonpath="{.status.phase}")" = Running ]' "a pod with a hostPath volume runs on it"
echo 'echo U1_$(ls -d /var/lib/from-pod | wc -l)_$(ctr -n k8s.io containers ls -q | grep -c .)_$(ctr -n k8s.io images ls -q | grep -c pause)_' >&3
wait_for 'U1_1_[1-9][0-9]*_[1-9]' "containerd has its containers and images"

# 2. Out of the cluster.
echo 'echo no | helmsman-reset cluster; echo N1_$?_$(ls /var/lib/helmsman/reset 2>/dev/null | wc -l)_' >&3
wait_for 'N1_1_0_' "a reset that is not confirmed does nothing"
echo 'echo helmsman | helmsman-reset cluster' >&3
wait_for 'kubectl delete node old-name' "confirmed: it says which node to delete"
wait_boot 2 edge-7 "the machine is back, with its host name setting"
[ "$(k get node old-name -o jsonpath='{.spec.unschedulable}')" = true ] && echo "ok: the node was cordoned" || fail "old-name is not cordoned"
kubelet K2 kubelet.yaml "the kubelet is standalone again"
echo 'echo C2_$(ls -d /var/lib/kubelet/kubeconfig /var/lib/kubelet/bootstrap-kubeconfig /var/lib/kubelet/pki/kubelet-client* /var/lib/helmsman/join.env /var/lib/helmsman/pki /etc/cni/net.d/* /var/lib/helmsman/reset 2>/dev/null | wc -l)_$(ctr -n k8s.io containers ls -q | grep -c .)_$(ctr -n k8s.io images ls -q | grep -c .)_$(cat /var/lib/mine)_$(ls -d /var/lib/from-pod | wc -l)_$(grep -c "cluster reset: done" /var/log/helmsman-reset.log)_' >&3
wait_for 'C2_0_0_0_mine_1_1_' "no credentials, CNI config, containers or images are left; other files are"

# 3. Another life.
k delete node old-name >/dev/null
join new-name
wait_true 'ready new-name' "it joined again as new-name and is ready"
k get node old-name >/dev/null 2>&1 && fail "old-name came back" || echo "ok: old-name did not come back"

# 4. As new.
echo 'helmsman-reset factory --yes' >&3
wait_boot 3 helmsman "factory reset: the machine is back, without its host name setting"
kubelet K3 kubelet.yaml "containerd and the kubelet came up on the new /var, standalone"
echo 'echo F3_$(ls -d /var/lib/mine /var/lib/from-pod /var/lib/helmsman/machine.conf /var/lib/helmsman/join.env /var/lib/helmsman/reset /var/lib/kubelet/kubeconfig /etc/cni/net.d/* 2>/dev/null | wc -l)_$(wc -l < /var/log/helmsman-reset.log)_$(tar -tzf /usr/lib/helmsman/var.tar.gz | while read -r f; do [ -e "/var/$f" ] || [ -L "/var/$f" ] || echo x; done | wc -l)_$(touch /etc/.probe 2>/dev/null && echo rw || echo ro)_' >&3
wait_for 'F3_0_1_0_ro_' "nothing of the old node is left, and /var has all that the build put there"
echo 'echo again > /var/lib/mine; sync; reboot' >&3
wait_boot 4 helmsman "a plain reboot"
echo 'echo A4_$(cat /var/lib/mine)_$(wc -l < /var/log/helmsman-reset.log)_$(cat /run/helmsman-fsck-var)_' >&3
wait_for 'A4_again_1_0_' "resets nothing again"

echo 'poweroff' >&3
for ((i=0; i<TIMEOUT; i+=2)); do
  kill -0 $QPID 2>/dev/null || { echo "ok: clean poweroff (~${i}s)"; echo PASS; exit 0; }
  sleep 2
done
fail "qemu still running after poweroff"
