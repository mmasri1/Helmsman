#!/usr/bin/env bash
# Host-side test of helmsman-drain against a real control plane (scripts/test-control-plane.sh):
# the node's own certificate, the Node authorizer, NodeRestriction, PodDisruptionBudgets, the
# scheduler and the ReplicaSet controller are the real ones. The nodes are API objects without
# a kubelet: the test writes their status, and pods have no grace period so that they go at once.
# No image or QEMU needed. Needs curl, jq and openssl; downloads the control plane on first use.
set -uo pipefail
cd "$(dirname "$0")/.."
DRAIN=$PWD/overlay/usr/sbin/helmsman-drain
CFG=$PWD/overlay/usr/sbin/helmsman-config
T=$(mktemp -d)
PORT=${PORT:-$((20000 + RANDOM % 20000))}
trap 'scripts/test-control-plane.sh stop "$T/cp"; rm -rf "$T"' EXIT
scripts/test-control-plane.sh start "$T/cp" "$PORT" || exit 1
k() { "$T/cp/kubectl" --kubeconfig "$T/cp/admin.conf" "$@"; }

pass=0; failed=0
ok()  { echo "ok: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; failed=$((failed+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1: $(tail -n 5 "$T/out" 2>/dev/null)"; fi; }
until_ok() { for _ in $(seq 100); do eval "$1" && return 0; sleep 0.2; done; return 1; }

export HELMSMAN_ROOT=$T/root HELMSMAN_REBOOT="touch $T/rebooted" HELMSMAN_CONFIG="sh $CFG" \
       HELMSMAN_BOOT_ID=$T/boot_id HELMSMAN_DRAIN_INTERVAL=0.3
R=$T/root/var/lib
MARK=$R/helmsman/drain.cordoned
mkdir -p "$R/kubelet/pki" "$R/helmsman/pki" "$T/root/run"
d() { sh "$DRAIN" "$@" >"$T/out" 2>&1; }
val() { sh "$DRAIN" status 2>/dev/null | sed -n "s/^$1=//p"; }
said() { grep -q -e "$1" "$T/out"; }

# Not joined.
check "not joined: status says so" '[ "$(val JOINED)" = no ]'
check "not joined: drain has nothing to do" 'd drain && said "not joined to a cluster; nothing to drain"'
check "not joined: cordon fails" '! d cordon && said "not joined"'
check "not joined: offline has nothing to report" 'd offline && [ ! -s "$T/out" ]'
check "not joined: a condition has nowhere to go" 'd condition HelmsmanHealthy True Fine "" && [ ! -s "$T/out" ]'
check "not joined: reboot reboots" 'd reboot && [ -e "$T/rebooted" ]'; rm -f "$T/rebooted"

# Two nodes; this machine is node-1, with the kubeconfig a kubelet writes after its TLS bootstrap.
node_status() { # name boot-id ready
  k patch node "$1" --subresource=status --type=merge -p '{"status":{
    "capacity":{"cpu":"4","memory":"8Gi","pods":"50"},"allocatable":{"cpu":"4","memory":"8Gi","pods":"50"},
    "nodeInfo":{"bootID":"'"$2"'","machineID":"","systemUUID":"","kernelVersion":"","osImage":"","containerRuntimeVersion":"","kubeletVersion":"","kubeProxyVersion":"","operatingSystem":"","architecture":""},
    "conditions":[{"type":"Ready","status":"'"$3"'","reason":"Test","message":"","lastHeartbeatTime":null,"lastTransitionTime":null}]}}' >/dev/null
}
for n in node-1 node-2; do
  k create -f - >/dev/null <<Y
{apiVersion: v1, kind: Node, metadata: {name: $n, labels: {kubernetes.io/hostname: $n}}}
Y
  node_status $n boot-1 True
done
echo boot-1 > "$T/boot_id"
scripts/test-control-plane.sh node-cert "$T/cp" node-1
cp "$T/cp/node-1.pem" "$R/kubelet/pki/kubelet-client-current.pem"; cp "$T/cp/ca.crt" "$R/helmsman/pki/ca.crt"
cat > "$R/kubelet/kubeconfig" <<Y
apiVersion: v1
clusters:
- cluster:
    certificate-authority: $R/helmsman/pki/ca.crt
    server: https://127.0.0.1:$PORT
  name: default-cluster
contexts:
- context:
    cluster: default-cluster
    namespace: default
    user: default-auth
  name: default-context
current-context: default-context
kind: Config
users:
- name: default-auth
  user:
    client-certificate: $R/kubelet/pki/kubelet-client-current.pem
    client-key: $R/kubelet/pki/kubelet-client-current.pem
Y
unsched() { k get node "$1" -o jsonpath='{.spec.unschedulable}'; }
tainted() { k get node "$1" -o jsonpath='{.spec.taints[*].key}' | grep -q node.kubernetes.io/; }
until_ok '! tainted node-1 && ! tainted node-2' || { echo "FAIL: the nodes never became schedulable"; exit 1; }

# Pods of every kind on node-1; web starts there because node-2 is cordoned for now.
k cordon node-2 >/dev/null
SPEC='terminationGracePeriodSeconds: 0, automountServiceAccountToken: false, containers: [{name: c, image: none}]'
k apply -f - >/dev/null <<Y
{apiVersion: apps/v1, kind: Deployment, metadata: {name: web}, spec: {replicas: 2, selector: {matchLabels: {app: web}}, template: {metadata: {labels: {app: web}}, spec: {$SPEC}}}}
---
{apiVersion: apps/v1, kind: DaemonSet, metadata: {name: agent}, spec: {selector: {matchLabels: {app: agent}}, template: {metadata: {labels: {app: agent}}, spec: {$SPEC}}}}
---
{apiVersion: v1, kind: Pod, metadata: {name: bare}, spec: {nodeName: node-1, $SPEC}}
---
{apiVersion: v1, kind: Pod, metadata: {name: static-node-1, annotations: {kubernetes.io/config.mirror: x, kubernetes.io/config.source: file}}, spec: {nodeName: node-1, $SPEC}}
---
{apiVersion: batch/v1, kind: Job, metadata: {name: done}, spec: {template: {spec: {restartPolicy: Never, nodeName: node-1, $SPEC}}}}
Y
on() { k get pods -l "app=$2" --field-selector "spec.nodeName=$1" --no-headers 2>/dev/null | wc -l; }
run_pods() { # what the kubelets would report: every placed pod runs and is ready
  for p in $(k get pods -o json | jq -r '.items[] | select(.spec.nodeName and .status.phase == "Pending") | .metadata.name'); do
    k patch pod "$p" --subresource=status --type=merge -p '{"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}' >/dev/null
  done
}
until_ok '[ "$(on node-1 web)$(on node-1 agent)" = 21 ] && k get pods -l job-name=done --no-headers 2>/dev/null | grep -q .' || { echo "FAIL: the pods were not placed"; k get pods -o wide; exit 1; }
run_pods
k patch pod "$(k get pods -l job-name=done -o name | cut -d/ -f2)" --subresource=status --type=merge -p '{"status":{"phase":"Succeeded"}}' >/dev/null
k uncordon node-2 >/dev/null

check "status: node name from the certificate, schedulable, ready" '[ "$(val JOINED)|$(val NODE)|$(val SCHEDULABLE)|$(val READY)|$(val UNCORDON_AT_BOOT)" = "yes|node-1|yes|True|no" ]'
check "status: would evict the two web pods and leave static, daemonset and bare" '[ "$(val WOULD_EVICT)|$(val WOULD_STAY)" = "2|3" ]'

# cordon and uncordon by hand.
check "cordon, as the node itself" 'd cordon && [ "$(unsched node-1)" = true ] && [ ! -e "$MARK" ]'
check "uncordon" 'd uncordon && [ -z "$(unsched node-1)" ]'

# A budget that allows nothing: the drain gives up in time and says why.
k create poddisruptionbudget web --selector=app=web --min-available=2 >/dev/null
until_ok '[ "$(k get pdb web -o jsonpath="{.status.currentHealthy}")" = 2 ]'
check "a drain that the budget blocks fails in time" '! d drain --until-boot --timeout 2 && said "not drained after 2s; still here: default/web"'
check "it names the budget, once per pod" 'said "HTTP 429: .*disruption budget" && [ "$(grep -c "cannot evict" "$T/out")" = 2 ]'
check "no pod was evicted" '[ "$(on node-1 web)" = 2 ]'
check "the node takes pods again, with no marker left" '[ -z "$(unsched node-1)" ] && [ ! -e "$MARK" ]'
check "reboot does not reboot then" '! d reboot --timeout 1 && said "not rebooting" && [ ! -e "$T/rebooted" ]'
check "reboot --force does" 'd reboot --timeout 1 --force && [ -e "$T/rebooted" ]'; rm -f "$T/rebooted"
check "a drain by hand leaves the node cordoned when it fails" '! d drain --timeout 1 && [ "$(unsched node-1)" = true ] && [ ! -e "$MARK" ]'
d uncordon

# Interrupted (the agent is stopped, or Ctrl-C).
HELMSMAN_DRAIN_INTERVAL=0.3 sh "$DRAIN" drain --until-boot --timeout 60 > "$T/out" 2>&1 & p=$!
until_ok '[ "$(unsched node-1)" = true ]'; kill -TERM $p; wait $p
check "an interrupted drain uncordons the node" '[ -z "$(unsched node-1)" ] && [ ! -e "$MARK" ]'

# A budget that lets one pod go at a time: the second leaves once the first runs elsewhere.
k patch pdb web --type=merge -p '{"spec":{"minAvailable":1}}' >/dev/null
until_ok '[ "$(k get pdb web -o jsonpath="{.status.disruptionsAllowed}")" = 1 ]'
( while [ -e "$T/boot_id" ]; do run_pods; sleep 0.3; done ) & RP=$!
check "drain: evicts within the budget until the node is drained, then reboots" 'd reboot --timeout 60 && said "node node-1 is drained" && [ -e "$T/rebooted" ]'
rm -f "$T/rebooted"
check "both web pods run on node-2 now" 'until_ok "[ \$(on node-2 web) = 2 ]" && [ "$(on node-1 web)" = 0 ]'
check "the second eviction had to wait for the budget" 'said "cannot evict .*HTTP 429"'
check "static, daemonset and bare pods are still there" '[ "$(on node-1 agent)" = 1 ] && k get pod bare static-node-1 >/dev/null'
check "it said that the bare pod stays" 'said "left on the node.*default/bare"'
check "the node is cordoned until it is back" '[ "$(unsched node-1)" = true ] && [ "$(cat "$MARK")" = node-1 ] && [ "$(val UNCORDON_AT_BOOT)" = yes ]'

# The boot after it: wait for this boot's kubelet, not the status from before the reboot.
echo boot-2 > "$T/boot_id"
sh "$DRAIN" resume > "$T/out" 2>&1 & p=$!
sleep 2
check "resume waits while the node status is from the last boot" '[ "$(unsched node-1)" = true ] && said "not ready yet"'
node_status node-1 boot-2 False; sleep 1
check "resume waits while the node is not ready" '[ "$(unsched node-1)" = true ]'
node_status node-1 boot-2 True
check "resume uncordons once the node is ready" 'until_ok "[ ! -e $MARK ]" && wait $p && [ -z "$(unsched node-1)" ] && said "ready and takes pods again"'
check "resume does nothing on a boot without a drain" 'd resume && [ ! -s "$T/out" ]'

# A trial boot that is going down again must not take pods.
d drain --until-boot --timeout 30; touch "$T/root/run/helmsman-shutdown"
check "resume leaves the node cordoned when it is shutting down" 'd resume && [ "$(unsched node-1)" = true ] && [ -e "$MARK" ]'
rm -f "$T/root/run/helmsman-shutdown"
check "the next boot uncordons it" 'd resume && [ -z "$(unsched node-1)" ]'

# Someone else's cordon is not ours to undo.
k cordon node-1 >/dev/null
check "a node cordoned by someone else drains" 'd drain --until-boot --timeout 30 && said "already cordoned; it stays cordoned" && [ ! -e "$MARK" ]'
check "and stays cordoned after the reboot" 'd resume && [ "$(unsched node-1)" = true ]'
k uncordon node-1 >/dev/null

# Going down: the cluster hears it at once, and stops sending traffic to the pods.
k run here --image=x --overrides='{"spec":{"nodeName":"node-1","terminationGracePeriodSeconds":0}}' >/dev/null
k patch pod here --subresource=status --type=merge -p '{"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}' >/dev/null
cond() { k get "$1" "$2" -o jsonpath="{.status.conditions[?(@.type==\"$3\")].$4}"; }
check "offline: the node is not ready, and says why" 'd offline && [ "$(cond node node-1 Ready status),$(cond node node-1 Ready reason)" = "False,NodeShutdown" ]'
check "offline: its other conditions and its status stay" '[ "$(k get node node-1 -o jsonpath={.status.nodeInfo.bootID},{.status.capacity.cpu})" = boot-2,4 ]'
check "offline: Services drop its pods" 'until_ok "[ \"\$(cond pod here Ready status)\" = False ]"'
# A condition of our own (helmsman-doctor).
check "condition: set" 'd condition HelmsmanHealthy True AllChecksPassed "nothing wrong" && [ "$(cond node node-1 HelmsmanHealthy status),$(cond node node-1 HelmsmanHealthy reason),$(cond node node-1 HelmsmanHealthy message)" = "True,AllChecksPassed,nothing wrong" ]'
t1=$(cond node node-1 HelmsmanHealthy lastTransitionTime); sleep 1.1
check "condition: the same status again keeps the time it changed" 'd condition HelmsmanHealthy True Warnings "say \"hi\"" && [ -n "$t1" ] && [ "$(cond node node-1 HelmsmanHealthy lastTransitionTime)" = "$t1" ] && [ "$(cond node node-1 HelmsmanHealthy message)" = "say \"hi\"" ]'
check "condition: another status does not" 'd condition HelmsmanHealthy False ChecksFailed x && [ "$(cond node node-1 HelmsmanHealthy lastTransitionTime)" != "$t1" ]'
check "condition: the kubelet's own stay as they are, and are refused" '[ "$(cond node node-1 Ready reason)" = NodeShutdown ] && ! d condition Ready True X y && said "is the kubelet.s"'
check "condition: odd arguments refused" '! d condition "a b" True X y && ! d condition Mine Maybe X y && ! d condition Mine True "x y" z && said "not a reason"'
check "pods: this node's only" 'd pods && jq -e "[.items[].spec.nodeName] | unique == [\"node-1\"]" "$T/out" >/dev/null'
k delete pod here --force --grace-period=0 >/dev/null; node_status node-1 boot-2 True

# Settings.
sh "$CFG" set DRAIN_TIMEOUT=0 >/dev/null
check "DRAIN_TIMEOUT=0: updates do not drain" 'd drain --until-boot && said "not draining" && [ -z "$(unsched node-1)" ]'
check "DRAIN_TIMEOUT=0: a drain by hand still does" 'd drain && said "is drained" && [ "$(unsched node-1)" = true ]'
d uncordon; sh "$CFG" unset DRAIN_TIMEOUT >/dev/null
check "a bad --timeout is refused" '! d drain --timeout soon && said "must be a number of seconds"'

# The node's identity reaches no further than the node, and it only talks to its own cluster.
rm -f "$T/boot_id"; wait $RP 2>/dev/null
other=$(k get pods -l app=web -o name | head -1 | cut -d/ -f2)
code=$(curl -s -o /dev/null -w '%{http_code}' --cacert "$T/cp/ca.crt" --cert "$T/cp/node-1.pem" -X POST -H 'Content-Type: application/json' \
  -d '{"apiVersion":"policy/v1","kind":"Eviction","metadata":{"name":"'"$other"'","namespace":"default"}}' "https://127.0.0.1:$PORT/api/v1/namespaces/default/pods/$other/eviction")
check "the node's certificate cannot evict a pod on another node (HTTP $code)" '[ "$code" = 403 ]'
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout /dev/null -subj /CN=other -out "$R/helmsman/pki/ca.crt" 2>/dev/null
check "an API server with another CA is refused" '! d drain --timeout 2 && said "cannot read node node-1.*certificate"'
cp "$T/cp/ca.crt" "$R/helmsman/pki/ca.crt"
scripts/test-control-plane.sh stop "$T/cp"
check "an API server that does not answer: drain fails" '! d drain --until-boot --timeout 2 && said "cannot read node node-1"'
s=$SECONDS
check "and offline fails, without waiting long" '! d offline && said "cannot report node node-1" && [ $((SECONDS - s)) -lt 15 ]'
check "and reboot --force still reboots" 'd reboot --force && [ -e "$T/rebooted" ]'

echo "$pass passed, $failed failed"
[ "$failed" -eq 0 ] && echo PASS
