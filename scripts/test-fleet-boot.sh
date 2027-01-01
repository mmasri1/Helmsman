#!/usr/bin/env bash
# Acceptance for scripts/helmsman-fleet.sh with two real nodes: copies of build/helmsman.img in
# QEMU, each with SSH forwarded to this host, and updates served from here.
#  1. set, status, run, bundle, and a pod and an image on both,
#  2. a rolling reboot of both,
#  3. a broken update (its kubelet exits at once) falls back on the first node, and stops there,
#  4. a good one is installed on both, one after the other, and kept.
# The payloads are made from build/helmsman-root.ext4 with debugfs. TIMEOUT is for the first boot.
cd "$(dirname "$0")/.."
export PATH="$PATH:/usr/sbin:/sbin"
TIMEOUT=${TIMEOUT:-600}
PORT=${PORT:-$((20000 + RANDOM % 10000))}
D=build/fleet-test; PAYLOAD=build/helmsman-root.ext4
fail() { echo "FAIL: $1"; tail -n 30 "$T/out"; tail -n 5 "$D"/*.log; exit 1; }
[ -s "$PAYLOAD" ] && [ -s build/helmsman.img ] || { echo "run scripts/make-image.sh first"; exit 1; }
T=$(mktemp -d) || exit 1; mkdir -p "$D/www"; PIDS=(); : > "$T/out"
trap 'kill "${PIDS[@]}" 2>/dev/null; rm -rf "${T:?}" "$D"' EXIT
V1=$(debugfs -R 'cat /etc/helmsman-release' "$PAYLOAD" 2>/dev/null | sed -n 's/^VERSION=//p')

payload() { # NAME VERSION [debugfs commands...]
  local out=$D/www/$1.ext4 v=$2; shift 2
  cp --sparse=always "$PAYLOAD" "$out"; printf 'NAME=Helmsman\nVERSION=%s\n' "$v" > "$T/release"
  { echo "rm /etc/helmsman-release"; echo "write $T/release /etc/helmsman-release"; for c in "$@"; do echo "$c"; done; } > "$T/cmds"
  debugfs -w -f "$T/cmds" "$out" >/dev/null 2>&1
  (cd "$D/www" && sha256sum "${out##*/}" > "${out##*/}.sha256")
}
payload good "$V1-good"
printf '#!/bin/sh\necho "broken kubelet (test-fleet-boot.sh)"; exit 1\n' > "$T/kubelet"
payload bad "$V1-bad" "rm /usr/bin/kubelet" "write $T/kubelet /usr/bin/kubelet" "sif /usr/bin/kubelet mode 0100755"
python3 -m http.server $((PORT + 2)) --directory "$D/www" >/dev/null 2>&1 & PIDS+=($!)

# Two nodes, with this test's key on their data partition.
ssh-keygen -q -t ed25519 -N "" -f "$T/key"
printf 'HEALTH_TIMEOUT=200\nCHECK_DELAY=0\n' > "$T/update.conf"
for i in 0 1; do
  cp --sparse=always build/helmsman.img "$D/$i.img"
  DATA="$D/$i.img?offset=$(( $(partx -rgo START -n 4 "$D/$i.img") * 512 ))"
  printf 'HOSTNAME=edge-%s\n' $i > "$T/machine.conf"
  printf '%s\n' "mkdir /lib/helmsman" "mkdir /lib/helmsman/ssh" "write $T/key.pub /lib/helmsman/ssh/authorized_keys" \
    "write $T/machine.conf /lib/helmsman/machine.conf" "write $T/update.conf /lib/helmsman/update.conf" > "$T/cmds"
  debugfs -w -f "$T/cmds" "$DATA" >/dev/null 2>&1
  IMG=$D/$i.img NETDEV_OPTS="hostfwd=tcp:127.0.0.1:$((PORT + i))-:22" scripts/run-qemu.sh < /dev/null > "$D/$i.log" 2>&1 & PIDS+=($!)
done
export HELMSMAN_FLEET=$T/fleet.conf WAIT=900 POLL=5
export HELMSMAN_SSH_OPTS="-i $T/key -o UserKnownHostsFile=$T/known_hosts -o LogLevel=ERROR"
f() { scripts/helmsman-fleet.sh "$@" > "$T/out" 2>&1 < /dev/null; }
said() { grep -Eq -e "$1" "$T/out"; }
check() { local t=$SECONDS; eval "$2" && echo "ok: $1 (~$((SECONDS - t))s)" || fail "$1"; }
f add edge-0 "127.0.0.1:$PORT" lab; f add edge-1 "127.0.0.1:$((PORT + 1))" lab

t=$SECONDS; until f status; do [ $((SECONDS - t)) -lt "$TIMEOUT" ] || fail "the nodes did not get healthy"; sleep 5; done
echo "ok: both nodes are healthy (~$((SECONDS - t))s)"
check "status shows both, with this version" '[ "$(grep -Ec "^edge-[01] +$V1 +[0-9]+m +ok" "$T/out")" = 2 ]'
check "run" 'f run @lab hostname && said "^edge-0: edge-0$" && said "^edge-1: edge-1$"'
check "set" 'f set all LOG_MAX_MB=5 && f run all helmsman-config get LOG_MAX_MB && [ "$(grep -c ": 5$" "$T/out")" = 2 ]'
check "a bundle from each" 'f bundle all "$T/b" && [ "$(ls "$T"/b/helmsman-edge-[01]-*.tar.gz | wc -l)" = 2 ] && for b in "$T"/b/*.gz; do tar -tzf "$b" | grep -q doctor.txt || exit 1; done'
python3 scripts/fake-image.py "$T/i.tar" docker.io/library/box:1 registry.k8s.io/pause:3.10
printf 'apiVersion: v1\nkind: Pod\nmetadata:\n  name: web\nspec:\n  hostNetwork: true\n  containers:\n  - name: c\n    image: box:1\n' > "$T/web.yaml"
check "an image and a pod for both" 'f image all "$T/i.tar" && f pod all "$T/web.yaml"'
running() { f run all helmsman-pod list && [ "$(grep -Ec "^edge-[01]: web +Running +1/1" "$T/out")" = 2 ]; }
check "the pod runs on both" 'for _ in $(seq 60); do running && break; sleep 3; done; running'
check "reboot, one after the other" 'f reboot all --yes && said "edge-0: back and healthy" && said "^helmsman-fleet: done: edge-0 edge-1$"'
check "the pod runs again on both" 'for _ in $(seq 60); do running && break; sleep 3; done; running'
U=http://10.0.2.2:$((PORT + 2))
check "a broken update: the first node falls back, the second is left alone" '! f update all "$U/bad.ext4" --yes && said "edge-0: runs $V1 again: $V1-bad did not come up healthy" && said "stopped at edge-0; done before it: none" && ! said "^edge-1"'
check "a good update: both run it and keep it" 'f update all "$U/good.ext4" --yes && said "edge-0: runs $V1-good and keeps it" && said "edge-1: runs $V1-good and keeps it"'
check "status agrees" 'f status; [ "$(grep -Ec "^edge-[01] +$V1-good " "$T/out")" = 2 ]'
echo PASS
