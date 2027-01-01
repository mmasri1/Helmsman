#!/usr/bin/env bash
# Host-side test of helmsman-shutdown with the image's real containerd: pods made over CRI with the
# annotations a kubelet gives them, stopped by grace period, hook and signal, and what containerd
# makes of them after the reboot. Needs build/rootfs and sudo, like test-registry-pull.sh (which
# downloads crictl); the images come from scripts/fake-registry.py. No image or QEMU needed.
set -uo pipefail
cd "$(dirname "$0")/.."
CRICTL=$PWD/build/k8s-bin/crictl-${CRICTL_VERSION:-v1.37.0}
BIN=$PWD/build/rootfs/usr/bin
DOWN=$PWD/overlay/usr/sbin/helmsman-shutdown
[ -x "$BIN/containerd" ] || { echo "run scripts/build-rootfs.sh first" >&2; exit 1; }
[ -x "$CRICTL" ] || { echo "run scripts/test-registry-pull.sh first: it downloads crictl" >&2; exit 1; }
[ "$(id -u)" = 0 ] || exec sudo bash "$0"

T=$(mktemp -d); PORT=$((20000 + RANDOM % 20000)); CTD= REGP= WEBP=
SOCK=$T/run/containerd.sock
shims() { pkill -KILL -f "containerd-shim-runc-v2 .*$SOCK"; }
unmount() { grep -F "$1" /proc/mounts | cut -d' ' -f2 | sort -r | xargs -r -n1 umount -l; }
kill_pods() { for f in $(cat /sys/fs/cgroup/helmsman-test/*/cgroup.procs 2>/dev/null); do kill -KILL "$f" 2>/dev/null; done; }
cleanup() {
  shims; kill_pods
  kill $CTD $REGP $WEBP 2>/dev/null; wait 2>/dev/null
  unmount "$T/"; rm -rf "$T"
  rmdir /sys/fs/cgroup/helmsman-test/* /sys/fs/cgroup/helmsman-test 2>/dev/null
}
trap cleanup EXIT
pass=0; failed=0
ok()  { echo "ok: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; failed=$((failed+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; tail -n 15 "$T/console" "$T/out"; fi; }
until_ok() { for _ in $(seq 100); do eval "$1" && return 0; sleep 0.2; done; return 1; }

python3 scripts/fake-registry.py --port "$PORT" --repo pause --repo box & REGP=$!
mkdir -p "$T/www" "$T/share"; : > "$T/console"; : > "$T/out"
python3 -m http.server $((PORT + 1)) --bind 127.0.0.1 --directory "$T/www" >"$T/web.log" 2>&1 & WEBP=$!
export HELMSMAN_ROOT=$T/root
certs=$T/root/run/helmsman/registry/certs.d/127.0.0.1:$PORT
mkdir -p "$certs" "$T/root/var/lib" "$T/root/var/log"
printf '[host."http://127.0.0.1:%s"]\n  capabilities = ["pull", "resolve"]\n' "$PORT" > "$certs/hosts.toml"
{ echo 'disabled_plugins = ["io.containerd.internal.v1.opt"]'
  sed "s|\"/var/lib/containerd\"|\"$T/root/var/lib/containerd\"|; s|\"/run/containerd|\"$T/run|; s|\"/run/helmsman|\"$T/root/run/helmsman|; s|registry.k8s.io|127.0.0.1:$PORT|" overlay/etc/containerd/config.toml
} > "$T/containerd.toml"
: > "$T/crictl.yaml"
cri() { "$CRICTL" --config "$T/crictl.yaml" --timeout 60s --runtime-endpoint "unix://$SOCK" --image-endpoint "unix://$SOCK" "$@"; }
start() {
  PATH=$BIN:$PWD/build/rootfs/usr/sbin:$PATH "$BIN/containerd" --config "$T/containerd.toml" >> "$T/containerd.log" 2>&1 & CTD=$!
  echo $CTD > "$T/ctd.pid"
  until_ok 'cri version >/dev/null 2>&1' || { echo "FAIL: containerd does not start"; tail -n 20 "$T/containerd.log"; exit 1; }
}
start
for i in box:1 pause:3.10; do until_ok 'cri pull "127.0.0.1:$PORT/$i" >"$T/out" 2>&1' || { echo "FAIL: cannot pull $i"; cat "$T/out"; exit 1; }; done

# What stands in for s6 and the cluster; each notes when it was called.
cat > "$T/svc" <<S
#!/bin/sh
echo "down \$1" >> $T/calls
[ "\$1" = containerd ] || exit 0
p=\$(cat $T/ctd.pid); kill \$p 2>/dev/null
while grep -q '^State:.[^Z]' /proc/\$p/status 2>/dev/null; do sleep 0.1; done
S
printf '#!/bin/sh\necho "drain $*" >> %s/calls\n' "$T" > "$T/drain"
printf '#!/bin/sh\necho stage3 >> %s/calls\n' "$T" > "$T/stage3"
export HELMSMAN_SVC_DOWN=$T/svc HELMSMAN_DRAIN=$T/drain HELMSMAN_STAGE3=$T/stage3 HELMSMAN_CTR=$T/ctr \
       HELMSMAN_CONSOLE=$T/console HELMSMAN_CONFIG=$PWD/overlay/usr/sbin/helmsman-config
down() { sh "$DOWN" "$@" >"$T/out" 2>&1; }
timeout_is() { sh "$HELMSMAN_CONFIG" set "SHUTDOWN_TIMEOUT=$1" >/dev/null; }
fresh() { rm -rf "$T/root/run/helmsman/shutdown" "$T/root/run/helmsman-shutdown" "$T"/share/*; : > "$T/calls"; : > "$T/console"; }
finished() { until_ok 'grep -q stage3 "$T/calls"'; }
said() { grep -q -e "$1" "$T/console"; }
secs() { sed -n "s|.*d/$1/c: [a-z]* after \([0-9]*\)s.*|\1|p" "$T/console"; }
# The boot after a shutdown: /run is gone, /var is what the shutdown left.
boot() { shims; kill_pods; sleep 0.5; unmount "$T/run"; rm -rf "$T/run"; start; }
state() { cri inspect "$(cat "$T/id.$1")" | jq -r '"\(.status.state) \(.status.exitCode)"'; }

# pod NAME host|own GRACE HOOK SCRIPT: a pod with one container, c. "own" stands for a pod on the
# pod network: there is no CNI here, so it is made on the host's and then relabelled by the ctr below.
pod() {
  local p c
  jq -n --arg n "$1" --arg logs "$T" \
    '{metadata:{name:$n,namespace:"d",uid:$n},log_directory:$logs,linux:{cgroup_parent:"/helmsman-test",security_context:{namespace_options:{network:2}}}}' > "$T/p.json"
  jq -n --arg g "$3" --arg h "$4" --arg s "$5" --arg share "$T/share" --arg i "127.0.0.1:$PORT/box:1" --argjson web $((PORT + 1)) \
    '{metadata:{name:"c"},image:{image:$i},command:["/bin/busybox","sh","-c",$s],log_path:"c.log",envs:[{key:"WHO",value:"me"}],
      mounts:[{container_path:"/share",host_path:$share}],linux:{},
      annotations:({"io.kubernetes.pod.terminationGracePeriod":$g,"io.kubernetes.container.ports":([{name:"web",containerPort:$web}] | tojson)}
        + (if $h == "" then {} else {"io.kubernetes.container.preStopHandler":$h} end))}' > "$T/c.json"
  p=$(cri runp "$T/p.json") && c=$(cri create "$p" "$T/c.json" "$T/p.json") && cri start "$c" >/dev/null \
    || { echo "FAIL: cannot start pod $1"; exit 1; }
  echo "$c" > "$T/id.$1"; [ "$2" = host ] || echo "$p" >> "$T/own"
}
cat > "$T/ctr" <<S
#!/bin/sh
case "\$3 \$4" in
  "container info")
    # As on a machine too busy to answer in time: each fails the first time, or one always does.
    [ ! -e $T/busy ] || [ -e "$T/busy/\$5" ] || { echo '{"ID":' ; : > "$T/busy/\$5"; exit 1; }
    ! grep -qx "\$5" $T/mute 2>/dev/null || exit 1
    if grep -qx "\$5" $T/own 2>/dev/null; then
      $BIN/ctr -a $SOCK "\$@" | jq '.Extensions["io.cri-containerd.sandbox.metadata"].value |= (@base64d | fromjson | .Metadata.Config.linux.security_context.namespace_options.network = 0 | tojson | @base64)'
      exit
    fi ;;
esac
exec $BIN/ctr -a $SOCK "\$@"
S
chmod +x "$T/svc" "$T/drain" "$T/stage3" "$T/ctr"
B=/bin/busybox
trapper() { echo "trap '$B date +%s > /share/$1; $B cat /proc/uptime > /share/$1.up; exit 0' TERM; while :; do $B sleep 0.1; done"; }
deaf="trap '' TERM; while :; do $B sleep 0.1; done"
before() { awk 'NR == FNR { a = $1; next } { exit !(a < $1) }' "$T/share/$1.up" "$T/share/$2.up"; }

fresh
pod web own 30 '{"exec":{"command":["/bin/busybox","sh","-c","echo \"$WHO it'"'"'s $0\" > /share/hook; /bin/busybox sleep 1; /bin/busybox cat /proc/uptime > /share/hooked.up","a b"]}}' "$(trapper web)"
pod net host 30 '{"httpGet":{"path":"/bye?x=1","port":"web"}}' "$(trapper net)"
pod deaf own 3 '' "$deaf"
pod slow own 3 '{"exec":{"command":["/bin/busybox","sleep","60"]}}' "$(trapper slow)"
check "status: each container with its grace period and hook, the host's network last" 'down status && [ "$(tr "\n" "|" < "$T/out")" = "TIMEOUT=90|d/deaf/c  3s  SIGTERM  -  first|d/slow/c  3s  SIGTERM  preStop:exec  first|d/web/c  30s  SIGTERM  preStop:exec  first|d/net/c  30s  SIGTERM  preStop:httpGet  last|" ]'
cp "$T/out" "$T/all"; mkdir "$T/busy"
check "status: the same on a machine too busy to answer at once" 'down status && [ "$(ls "$T/busy" | wc -l)" = 8 ] && cmp "$T/all" "$T/out"'
rm -r "${T:?}/busy"; cp "$T/id.deaf" "$T/mute"
check "status: a container that cannot be read is named, not left out silently" 'down status && grep -q "does not say what these are: $(cat "$T/mute")" "$T/out" && grep -q "^d/web/c " "$T/out"'
rm "$T/mute"
t0=$(date +%s); down reboot; t1=$(date +%s)
check "reboot returns at once and says what it waits for" '[ $((t1 - t0)) -le 2 ] && grep -q "reboot once the pods have stopped, in 90s at most" "$T/out" && [ "$(cat "$T/root/run/helmsman-shutdown")" = reboot ]'
check "a second one changes nothing" 'down poweroff && grep -q "already going down (reboot)" "$T/out" && [ "$(cat "$T/root/run/helmsman-shutdown")" = reboot ]'
check "the machine goes down" finished
check "kubelet first, containerd after the pods, then stage 3" '[ "$(grep -v ^drain "$T/calls" | tr "\n" " ")" = "down update-agent down helmsman-health down kubelet down containerd stage3 " ]'
check "the node was reported as not ready" 'grep -q "^drain offline$" "$T/calls"'
check "an exec hook ran, with the container's environment and its arguments intact" '[ "$(cat "$T/share/hook")" = "me it'"'"'s a b" ]'
check "the signal came after the hook" 'before hooked web'
check "an httpGet hook reached the named port" 'grep -q "GET /bye?x=1 " "$T/web.log"'
check "the pod on the host's network stopped after the others" 'before web net && before slow net'
check "a pod that ignores SIGTERM is killed after its own grace period" 'said "d/deaf/c: killed after" && [ "$(secs deaf)" -ge 3 ] && [ "$(secs deaf)" -le 5 ]'
check "a hook that hangs does not keep the pod from its signal" 'said "d/slow/c: its preStop hook did not finish in time" && said "d/slow/c: stopped" && [ "$(secs slow)" -le 6 ]'
check "it is all in the log" 'grep -q "^20..-.*Z d/deaf/c: killed after" "$T/root/var/log/helmsman-shutdown.log"'
boot
check "after the reboot an interrupted container that exited with 0 counts as failed, not completed" '[ "$(state web)" = "CONTAINER_EXITED 255" ]'

fresh; timeout_is 10
pod done own 30 '' "exit 0"; until_ok '[ "$(state done)" = "CONTAINER_EXITED 0" ]'
pod long own 600 '' "$deaf"
pod host host 600 '{"sleep":{"seconds":1}}' "$(trapper host)"
down poweroff
check "SHUTDOWN_TIMEOUT ends a longer grace period" 'finished && said "d/long/c: killed after" && [ "$(secs long)" -le 9 ]'
check "and leaves the pods on the host's network time to stop" 'said "d/host/c: stopped after [123]s"'
boot
check "a container that had completed before the shutdown stays so" '[ "$(state done)" = "CONTAINER_EXITED 0" ]'

fresh; timeout_is 600
pod long2 own 600 '' "$deaf"
down reboot; until_ok 'said "stopping 1 container"'; sleep 1
check "--now ends the wait, and may change the mode" 'down poweroff --now && finished && [ "$(secs long2)" -le 5 ] && [ "$(cat "$T/root/run/helmsman-shutdown")" = poweroff ]'
boot; fresh; pod now own 600 '' "$(trapper now)"
check "--now at once does not stop pods first" 'down reboot --now && finished && said "not waiting for pods" && [ ! -e "$T/share/now" ]'
timeout_is 0; fresh; down reboot
check "nor does SHUTDOWN_TIMEOUT=0" 'finished && said "not waiting for pods"'
boot; timeout_is 30; fresh; down reboot
check "no pods: nothing to wait for" 'finished && said "no pods run"'
fresh; down halt
check "a containerd that does not answer does not keep the machine up" 'finished && said "containerd does not answer"'
check "an unknown argument is refused" '! down reboot --soon && grep -q "unknown argument: --soon" "$T/out"'
check "shutdown refuses a delay" '! sh overlay/usr/sbin/shutdown -r +5 2>/dev/null'

echo "$pass passed, $failed failed"
[ $failed -eq 0 ] && echo PASS
