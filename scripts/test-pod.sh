#!/usr/bin/env bash
# Fast host-side test of overlay/usr/sbin/helmsman-pod. No image, kubelet or root needed: what a
# kubelet or the API server would say comes from stand-ins for curl and helmsman-drain.
set -uo pipefail
cd "$(dirname "$0")/.."
T=$(mktemp -d) || exit 1
FPID=
trap 'kill $FPID 2>/dev/null; rm -rf "${T:?}"' EXIT
mkdir -p "$T/bin" "$T/m" "$T/root/var/lib/kubelet"
POD=$T/helmsman-pod
sed "s|^export PATH=|export PATH=$T/bin:|" overlay/usr/sbin/helmsman-pod > "$POD"
printf '#!/bin/sh\n[ -f %s ] && cat %s\n' "$T/pods.json" "$T/pods.json" | tee "$T/bin/curl" > "$T/bin/helmsman-drain"
chmod +x "$T"/bin/*
export HELMSMAN_ROOT=$T/root
D=$T/root/var/lib/helmsman/pods; M=$T/m

pass=0; failed=0
ok()  { echo "ok: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; failed=$((failed+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1: $(cat "$T/out")"; fi; }
p() { sh "$POD" "$@" >"$T/out" 2>&1; }
said() { grep -q -e "$1" "$T/out"; }
named() { # LABEL NAME: the manifest on stdin is a pod of that name
  cat > "$M/x"
  if p check "$M/x" && said "ok, pod $2\$"; then ok "$1"; else bad "$1: $(cat "$T/out")"; fi
}
refused() { # LABEL PATTERN: the manifest on stdin is not taken
  cat > "$M/x"
  if p add "$M/x"; then bad "$1 (exit 0)"; elif said "$2" && said "nothing was changed" && [ -z "$(ls "$D" 2>/dev/null)" ]; then ok "$1"; else bad "$1: $(cat "$T/out")"; fi
}
web() { printf 'apiVersion: v1\nkind: Pod\nmetadata:\n  name: %s\nspec:\n  hostNetwork: true\n  containers:\n  - name: c\n    image: %s\n' "$1" "${2:-box:1}"; }

web web | named "a plain manifest" web
web '"web"   # the front' | named "quotes and a comment" web
web "'web'" | sed 's/$/\r/' | named "CRLF" web
{ echo '# ours'; echo ---; web web; echo ---; } | named "a leading and a trailing ---" web
printf 'kind: Pod\nmetadata:\n    labels:\n        name: wrong\n    name: right\napiVersion: v1\nspec: {hostNetwork: true}\n' | named "labels before the name, another indent" right
printf '{"apiVersion":"v1","kind":"Pod","metadata":{"name":"js"},"spec":{"hostNetwork":true}}' | named "JSON" js
{ web a; echo ---; web b; } | refused "two documents" "holds 2 documents"
web a | sed 's/^  name/\tname/' | refused "tabs" "tabs"
web a | sed 's/kind: Pod/kind: Deployment/' | refused "a Deployment" "'Deployment', not a Pod"
web a | sed 's/: v1/: apps\/v1/' | refused "another apiVersion" "apiVersion must be v1"
web 'Bad_Name' | refused "a bad name" "valid metadata.name"
web a | grep -v ' name: a' | refused "no name" "valid metadata.name"
echo '{"kind": ' | refused "broken JSON" "not valid JSON"
: | refused "an empty file" "empty"
web a | sed 's/hostNetwork: true/hostNetwork: false/' > "$M/x"; check "without the host's network: a warning" 'p check "$M/x" && said "warning: without hostNetwork"'
{ web a; printf '    envFrom:\n    - secretRef: {name: s}\n'; } > "$M/x"; check "a Secret: a warning" 'p check "$M/x" && said "warning: uses secretRef"'

web web > "$M/web.yaml"; web two > "$M/two.yaml"; cp "$M/web.yaml" "$M/again.yaml"
check "two files with one pod are refused" '! p add "$M/web.yaml" "$M/again.yaml" && said "two pods are named web" && [ -z "$(ls "$D" 2>/dev/null)" ]'
check "one bad file and nothing is added" '! p add "$M/web.yaml" /none && said "cannot read" && [ -z "$(ls "$D" 2>/dev/null)" ]'
check "add two" 'p add "$M/web.yaml" "$M/two.yaml" && said "web added" && [ "$(ls "$D" | tr "\n" " ")" = "two.yaml web.yaml " ]'
check "readable by root only" '[ "$(stat -c %a "$D" "$D/web.yaml" | tr "\n" " ")" = "700 600 " ]'
check "add from stdin replaces" 'web web box:2 | sh "$POD" add - >"$T/out" 2>&1 && said "web replaced" && p show web && said "box:2"'
echo '{"apiVersion":"v1","kind":"Pod","metadata":{"name":"web"},"spec":{"hostNetwork":true}}' > "$M/web.json"
check "JSON in place of YAML: one file is left" 'p add "$M/web.json" && [ "$(ls "$D" | tr "\n" " ")" = "two.yaml web.json " ]'
check "remove" 'p remove web && [ "$(ls "$D")" = two.yaml ] && ! p remove web && said "no pod web"'
p add "$M/web.yaml"

# What a kubelet says: web runs, two cannot get its image; another pod is not one of ours.
pods() { # NODE, appended to the names as the kubelet does
  jq -n --arg n "$1" '{items: [
    {metadata: {name: "web-\($n)", namespace: "default", annotations: {"kubernetes.io/config.source": "file"}}, spec: {nodeName: $n, containers: [{image: "box:1"}]},
     status: {phase: "Running", containerStatuses: [{ready: true, restartCount: 3, state: {running: {}}}]}},
    {metadata: {name: "two-\($n)", namespace: "default", annotations: {"kubernetes.io/config.source": "file"}}, spec: {nodeName: $n, containers: [{image: "a"}, {image: "b"}]},
     status: {phase: "Pending", containerStatuses: [{ready: false, restartCount: 0, state: {waiting: {reason: "ErrImagePull"}}}]}},
    {metadata: {name: "other", namespace: "x", annotations: {"kubernetes.io/config.source": "api"}}, spec: {nodeName: $n, containers: [{image: "c"}]}, status: {phase: "Running"}}]}' > "$T/pods.json"
}
pods helmsman
check "list: state, ready, restarts, images" 'p list && said "^web  *Running  *1/1  *3  *box:1$" && said "^two  *ErrImagePull  *0/2  *0  *a,b$" && ! said other'
web new > "$M/n.yaml"; p add "$M/n.yaml"
check "one the kubelet does not have yet" 'p list && said "^new  *NotStarted"'
mv "$T/pods.json" "$T/away"; check "no kubelet: Unknown" 'p list && said "the kubelet does not answer" && said "^web  *Unknown"'; mv "$T/away" "$T/pods.json"

L=$T/root/var/log/pods; mkdir -p "$L/default_web-helmsman_old/c" "$L/default_web-helmsman_uid/c" "$L/default_two-helmsman_u/a" "$L/default_two-helmsman_u/b"
touch -d '1 day ago' "$L/default_web-helmsman_old"; echo "t stdout F old" > "$L/default_web-helmsman_old/c/0.log"
echo "t1 stdout F before" > "$L/default_web-helmsman_uid/c/2.log"
for i in $(seq 150); do echo "t$i stderr F line $i"; done > "$L/default_web-helmsman_uid/c/10.log"
check "logs: the newest start, the last 100 lines" 'p logs web && [ "$(wc -l < "$T/out")" = 100 ] && [ "$(tail -1 "$T/out")" = "t150 line 150" ]'
check "logs -n and --all" 'p logs web -n 2 && [ "$(wc -l < "$T/out")" = 2 ] && p logs web --all && [ "$(wc -l < "$T/out")" = 150 ]'
check "several containers: one has to be named" '! p logs two && said "several containers.*a b" && ! p logs two -c a && said "no logs of container"'
check "a container's name is no path" '! p logs web -c ../../x && said "not a container name"'
check "no such pod" '! p logs nope && said "no pod nope"'
sh "$POD" logs web -n 1 -f > "$T/follow" 2>&1 & FPID=$!
sleep 0.5; echo "t151 stdout F more" >> "$L/default_web-helmsman_uid/c/10.log"
for _ in $(seq 20); do grep -q more "$T/follow" && break; sleep 0.25; done
check "logs -f follows" '[ "$(tr "\n" "|" < "$T/follow")" = "t150 line 150|t151 more|" ]'

# In a cluster the API server is asked, where the node has another name.
echo x > "$T/root/var/lib/kubelet/kubeconfig"; pods edge-7
check "joined: the mirror pods" 'p list && said "^web  *Running"'
mkdir -p "$L/default_web-edge-7_h/c"; echo "t stdout F joined" > "$L/default_web-edge-7_h/c/0.log"
check "joined: logs" 'p logs web && [ "$(cat "$T/out")" = "t joined" ]'
echo NODE_NAME=edge-7 > "$T/root/var/lib/helmsman/join.env"
rm "$T/pods.json"; check "joined, and the API server is down: the logs are still on the disk" 'p logs web && said "t joined"'

echo "$pass passed, $failed failed"
[ $failed -eq 0 ] && echo PASS
