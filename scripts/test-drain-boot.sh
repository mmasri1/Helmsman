#!/usr/bin/env bash
# Acceptance for draining before an update, on a throwaway copy of build/helmsman.img and a
# real control plane on the build host (scripts/test-control-plane.sh, 10.0.2.2 in QEMU):
#  1. the node joins with a bootstrap token and gets ready once a CNI config is installed,
#     which only works with the CNI directories on /var; it runs two web pods,
#  2. a PodDisruptionBudget keeps the pods there: the agent installs v2 from the channel but
#     postpones the reboot, and the node takes pods again,
#  3. the budget allows one pod at a time: the agent drains the node and reboots into v2,
#  4. v2 is kept, the node gets ready and is uncordoned; the pods run on the other node.
# The other node is an API object without a kubelet; the test marks its pods running.
# The guest pulls registry.k8s.io/pause, so it needs the internet. TIMEOUT is per phase (seconds).
cd "$(dirname "$0")/.."
export PATH="$PATH:/usr/sbin:/sbin"
TIMEOUT=${TIMEOUT:-1200}
PORT=${PORT:-$((20000 + RANDOM % 10000))}
APIPORT=${APIPORT:-$((30000 + RANDOM % 10000))}
LOG=build/drain-boot.log
FIFO=build/drain-stdin.fifo
WWW=build/drain-www
CP=build/drain-cp
TESTIMG=build/drain-test.img
PAYLOAD=build/helmsman-root.ext4
NODE=drain-node
QPID= HPID= RPID=
fail() { echo "FAIL: $1"; tail -n 25 "$LOG"; k get nodes,pods,pdb -o wide 2>/dev/null; exit 1; }
k() { "$CP/kubectl" --kubeconfig "$CP/admin.conf" "$@"; }
[ -s "$PAYLOAD" ] && [ -s build/helmsman.img ] || { echo "run scripts/make-image.sh first"; exit 1; }
scripts/test-control-plane.sh stop "$CP"
rm -rf "$WWW" "$FIFO" "$CP"; mkdir -p "$WWW"; mkfifo "$FIFO"; : > "$LOG"
trap 'kill $QPID $HPID $RPID 2>/dev/null; scripts/test-control-plane.sh stop "$CP"; rm -rf "$FIFO" "$TESTIMG" "$WWW" "$CP"' EXIT

# v2 is the image's own root with a new VERSION, unsigned: update keys are taken out of both.
V1=$(debugfs -R 'cat /etc/helmsman-release' "$PAYLOAD" 2>/dev/null | sed -n 's/^VERSION=//p')
V2=$V1-drain
drop_keys() { debugfs -R 'ls -p /etc/helmsman/update-keys' "$1" 2>/dev/null | awk -F/ '$6 ~ /\.pub$/ {print "rm /etc/helmsman/update-keys/" $6}'; }
cp --sparse=always "$PAYLOAD" "$WWW/v2.ext4"
printf 'NAME=Helmsman\nVERSION=%s\n' "$V2" > "$WWW/release"
{ echo "rm /etc/helmsman-release"; echo "write $WWW/release /etc/helmsman-release"
  echo "sif /etc/helmsman-release uid 0"; echo "sif /etc/helmsman-release gid 0"; drop_keys "$WWW/v2.ext4"; } > "$WWW/cmds"
debugfs -w -f "$WWW/cmds" "$WWW/v2.ext4" >/dev/null 2>&1
[ "$(debugfs -R 'cat /etc/helmsman-release' "$WWW/v2.ext4" 2>/dev/null | sed -n 's/^VERSION=//p')" = "$V2" ] || fail "could not make the payload"
printf 'helmsman-channel-v1\nVERSION=%s\nPAYLOAD=v2.ext4\nSHA256=%s\n' "$V2" "$(sha256sum "$WWW/v2.ext4" | cut -d' ' -f1)" > "$WWW/latest"
cp --sparse=always build/helmsman.img "$TESTIMG"
SLOT_A="$TESTIMG?offset=$(( $(sfdisk -l -o Start "$TESTIMG" | tail -n 3 | head -n 1) * 512 ))"
drop_keys "$SLOT_A" > "$WWW/cmds"; debugfs -w -f "$WWW/cmds" "$SLOT_A" >/dev/null 2>&1
python3 -m http.server "$PORT" --directory "$WWW" >/dev/null 2>&1 & HPID=$!
scripts/test-control-plane.sh start "$CP" "$APIPORT" || fail "no control plane"

wait_for() { # pattern, label
  for ((i=0; i<TIMEOUT; i+=2)); do
    grep -q -e "$1" "$LOG" && { echo "ok: $2 (~${i}s)"; return; }
    kill -0 $QPID 2>/dev/null || fail "qemu exited waiting for: $2"
    sleep 2
  done
  fail "timeout waiting for: $2"
}
wait_true() { # shell condition, label
  for ((i=0; i<TIMEOUT; i+=2)); do
    eval "$1" && { echo "ok: $2 (~${i}s)"; return; }
    kill -0 $QPID 2>/dev/null || fail "qemu exited waiting for: $2"
    sleep 2
  done
  fail "timeout waiting for: $2"
}
logins() { grep -c 'automatic login' "$LOG"; }
field() { k get node "$NODE" -o jsonpath="$1" 2>/dev/null; }
ready() { field '{.status.conditions[?(@.type=="Ready")].status}'; }
running_on() { k get pods -l app=web -o json 2>/dev/null | jq --arg n "$1" '[.items[] | select(.spec.nodeName == $n and .metadata.deletionTimestamp == null and any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | length'; }

# 1. Join, and the part of a network add-on that matters here: a CNI config from outside the OS.
IMG=$TESTIMG scripts/run-qemu.sh < "$FIFO" > "$LOG" 2>&1 & QPID=$!
exec 3> "$FIFO"
wait_for 'root@helmsman' "first boot reaches a shell prompt"
echo "printf 'CHECK_DELAY=5\n' > /var/lib/helmsman/update.conf; helmsman-config set DRAIN_TIMEOUT=60 UPDATE_INTERVAL=5 >/dev/null" >&3
echo "printf 'SERVER=https://10.0.2.2:$APIPORT\nTOKEN=abcdef.0123456789abcdef\nCA_HASH=$(cat "$CP/ca-hash")\nNODE_NAME=$NODE\n' > /var/lib/helmsman/join.env; s6-svc -r /run/service/kubelet" >&3
wait_true '[ -n "$(ready)" ]' "the node joined with a signed client certificate"
[ "$(ready)" = False ] && echo "ok: without a CNI config it is not ready" || fail "ready without a CNI config"
echo "echo '{\"cniVersion\":\"1.0.0\",\"name\":\"test\",\"plugins\":[{\"type\":\"loopback\"}]}' > /etc/cni/net.d/10-test.conflist && echo CNI_\$(ls /var/lib/helmsman/cni/net.d)_\$(touch /opt/cni/bin/.probe && echo rw)_\$(touch /etc/.probe 2>/dev/null || echo ro)_" >&3
wait_for 'CNI_10-test.conflist_rw_ro_' "the CNI directories are writable and on /var, the root is not"
wait_true '[ "$(ready)" = True ]' "the node is ready"

SPEC='terminationGracePeriodSeconds: 1, hostNetwork: true, automountServiceAccountToken: false, containers: [{name: c, image: "registry.k8s.io/pause:3.10"}]'
k create -f - >/dev/null <<Y
{apiVersion: apps/v1, kind: Deployment, metadata: {name: web}, spec: {replicas: 2, selector: {matchLabels: {app: web}}, template: {metadata: {labels: {app: web}}, spec: {$SPEC}}}}
---
{apiVersion: policy/v1, kind: PodDisruptionBudget, metadata: {name: web}, spec: {minAvailable: 2, selector: {matchLabels: {app: web}}}}
Y
wait_true '[ "$(running_on "$NODE")" = 2 ]' "two web pods run on the node"
k create -f - >/dev/null <<Y
{apiVersion: v1, kind: Node, metadata: {name: other}}
Y
k patch node other --subresource=status --type=merge -p '{"status":{"capacity":{"cpu":"4","memory":"8Gi","pods":"50"},"allocatable":{"cpu":"4","memory":"8Gi","pods":"50"},"conditions":[{"type":"Ready","status":"True","reason":"Test","message":"","lastHeartbeatTime":null,"lastTransitionTime":null}]}}' >/dev/null
( while sleep 2; do
    for p in $(k get pods --field-selector spec.nodeName=other,status.phase=Pending -o name 2>/dev/null); do
      k patch "$p" --subresource=status --type=merge -p '{"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}' >/dev/null 2>&1
    done
  done ) & RPID=$!
echo 'echo ST1_$(helmsman-drain status | tr -d " " | tr "\n" _)' >&3
wait_for "ST1_JOINED=yes_NODE=${NODE}_SCHEDULABLE=yes_READY=True_UNCORDON_AT_BOOT=no_WOULD_EVICT=2_" "helmsman-drain status on the node agrees"

# 2. The budget blocks the drain: v2 is installed, the reboot is postponed.
echo "helmsman-config set UPDATE_CHANNEL=http://10.0.2.2:$PORT/latest >/dev/null; s6-svc -r /run/service/update-agent" >&3
wait_true '[ "$(field "{.spec.unschedulable}")" = true ]' "the agent installed $V2 and cordoned the node"
[ "$(field '{.spec.taints[*].key}' | grep -c unschedulable)" = 1 ] || sleep 5
wait_true '[ -z "$(field "{.spec.unschedulable}")" ]' "the drain gave up and the node takes pods again"
echo 'echo PP_$(sleep 5; helmsman-update check | grep STATE)_$(grep -c "reboot postponed" /var/log/helmsman-update.log)_' >&3
wait_for 'PP_STATE=postponed_1_' "the update is postponed"
[ "$(running_on "$NODE")_$(logins)" = 2_1 ] && echo "ok: both web pods still run on the node, and it did not reboot" || fail "pods moved or node rebooted"

# 3. With room in the budget the same update goes through.
k patch pdb web --type=merge -p '{"spec":{"minAvailable":1}}' >/dev/null
wait_true '[ "$(k get pdb web -o jsonpath="{.status.disruptionsAllowed}")" = 1 ]' "the budget now allows one pod at a time"
echo 's6-svc -r /run/service/update-agent' >&3
wait_true '[ "$(running_on other)" = 2 ]' "both web pods moved to the other node"
[ "$(field '{.spec.unschedulable}')" = true ] && echo "ok: the node is cordoned for the reboot" || fail "node not cordoned"
wait_true '[ "$(logins)" = 2 ]' "then it rebooted"

# 4. Kept, ready, uncordoned.
wait_true '[ -z "$(field "{.spec.unschedulable}")" ]' "the node takes pods again after the reboot"
[ "$(ready)" = True ] && echo "ok: it is ready, with the CNI config from /var" || fail "uncordoned while not ready"
echo 'echo B2_$(helmsman-update status | grep -E "BOOTED|DEFAULT" | tr "\n" _)$(ls /var/lib/helmsman/drain.cordoned 2>/dev/null | wc -l)_$(helmsman-logs helmsman-health | grep -c "is ready and takes pods again")_' >&3
wait_for 'B2_BOOTED=b_DEFAULT=b_0_1_' "slot B ($V2) was kept, and no marker is left"
[ "$(running_on other)" = 2 ] && echo "ok: the web pods kept running on the other node" || fail "web pods lost"

echo 'poweroff' >&3
for ((i=0; i<TIMEOUT; i+=2)); do
  kill -0 $QPID 2>/dev/null || { echo "ok: clean poweroff (~${i}s)"; echo PASS; exit 0; }
  sleep 2
done
fail "qemu still running after poweroff"
