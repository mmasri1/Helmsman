#!/usr/bin/env bash
# Acceptance for helmsman-registry, on a throwaway copy of build/helmsman.img and a fake private
# registry on the build host (TLS with its own CA, token login; scripts/fake-registry.py):
#  1. without settings the node cannot use it,
#  2. with its CA, a login and --only mirrors for registry.k8s.io and docker.io, a static pod runs:
#     the kubelet's images, the pause image included, come from the private registry alone,
#  3. a changed login restarts containerd and leaves the pod running,
#  4. after a reboot the settings are still there and a new pod is pulled with them.
# TIMEOUT is per phase (seconds).
cd "$(dirname "$0")/.."
TIMEOUT=${TIMEOUT:-600}
PORT=${PORT:-$((20000 + RANDOM % 20000))}
WPORT=$((PORT + 1))
LOG=build/registry-boot.log
TESTIMG=build/registry-test.img
fail() { echo "FAIL: $1"; tail -25 "$LOG"; echo "--- registry"; tail -10 "$T/reg.log"; exit 1; }
[ -s build/helmsman.img ] || { echo "run scripts/make-image.sh first"; exit 1; }

T=$(mktemp -d); FIFO=$T/stdin; WWW=$T/www
mkdir "$WWW"; mkfifo "$FIFO"; : > "$LOG"; : > "$T/reg.log"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$T/ca.key" -out "$WWW/ca.crt" -days 2 -subj "/CN=lab ca" 2>/dev/null
openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$T/tls.key" -subj /CN=lab 2>/dev/null \
  | openssl x509 -req -CA "$WWW/ca.crt" -CAkey "$T/ca.key" -days 2 -out "$T/tls.crt" -extfile <(echo "subjectAltName=IP:10.0.2.2") 2>/dev/null
pod() { # NAME IMAGE SECONDS: a static pod on the host network (a node that is not joined has no pod network)
  echo '{"apiVersion":"v1","kind":"Pod","metadata":{"name":"'"$1"'"},"spec":{"hostNetwork":true,"containers":[{"name":"c","image":"'"$2"'","imagePullPolicy":"Always","command":["/bin/busybox","sleep","'"$3"'"]}]}}' > "$WWW/$1.json"
}
pod one docker.io/library/box:1 777001
pod two docker.io/library/box:2 777002
python3 scripts/fake-registry.py --port "$PORT" --cert "$T/tls.crt" --key "$T/tls.key" --auth token --login node:s3cret \
  --repo pause --repo hub/library/box --log "$T/reg.log" & RPID=$!
python3 -m http.server "$WPORT" --directory "$WWW" >/dev/null 2>&1 & HPID=$!
cp --sparse=always build/helmsman.img "$TESTIMG"
IMG=$TESTIMG scripts/run-qemu.sh < "$FIFO" > "$LOG" 2>&1 & QPID=$!
exec 3> "$FIFO"
trap 'kill $QPID $HPID $RPID 2>/dev/null; rm -rf "$T" "$TESTIMG"' EXIT

wait_for() { # pattern, label
  for ((i=0; i<TIMEOUT; i+=2)); do
    grep -q -e "$1" "$LOG" && { echo "ok: $2 (~${i}s)"; return; }
    kill -0 $QPID 2>/dev/null || fail "qemu exited waiting for: $2"
    sleep 2
  done
  fail "timeout waiting for: $2"
}
wait_n() { # login-count, label: a shell prompt after the Nth autologin
  for ((i=0; i<TIMEOUT; i+=2)); do
    awk -v n="$1" '/automatic login/{c++} c>=n && /root@helmsman/{f=1} END{exit !f}' "$LOG" \
      && { echo "ok: $2 (~${i}s)"; return; }
    kill -0 $QPID 2>/dev/null || fail "qemu exited waiting for: $2"
    sleep 2
  done
  fail "timeout waiting for: $2"
}
served() { grep -q "^HEAD /v2/$1 200$" "$T/reg.log" && echo "ok: $2" || fail "$2"; }
# Result markers are built with $(...) so the tty echo of the typed command cannot match.
HEALTHY='$(for i in $(seq 150); do busybox wget -qO- http://127.0.0.1:10248/healthz 2>/dev/null | grep -q ok && { echo healthy; exit; }; sleep 2; done)'
start_pod() { # the manifest directory is on the read-only root: use a tmpfs over it
  echo "mountpoint -q /etc/kubernetes/manifests || mount -t tmpfs tmpfs /etc/kubernetes/manifests; curl -fsS -o /etc/kubernetes/manifests/$1.json http://10.0.2.2:$WPORT/$1.json" >&3
}
REG=10.0.2.2:$PORT

# 1. No settings.
wait_n 1 "first boot reaches a shell prompt"
echo "echo K1_$HEALTHY" >&3
wait_for 'K1_healthy' "kubelet healthy"
echo "helmsman-registry test $REG/pause:3.10; echo T1_\$?_" >&3
wait_for 'T1_1_' "without settings the private registry is refused"
grep -q "$REG  .*certificate" "$LOG" && echo "ok: and helmsman-registry test says it is the certificate" || fail "no word about the certificate"

# 2. CA, login, mirrors; then a pod.
echo "curl -fsS http://10.0.2.2:$WPORT/ca.crt | helmsman-registry ca $REG -; echo s3cret | helmsman-registry login $REG node" >&3
wait_for 'helmsman-registry: containerd restarted' "login restarts containerd"
echo "helmsman-registry mirror registry.k8s.io https://$REG --only; helmsman-registry mirror docker.io https://$REG/hub --only; echo L2_\$(helmsman-registry list | wc -l)_" >&3
wait_for 'L2_4_' "CA, login and two mirrors set"
echo "helmsman-registry test registry.k8s.io/pause:3.10; echo T2_\$?_" >&3
wait_for 'T2_0_' "helmsman-registry test finds the pause image on the mirror"
: > "$T/reg.log"
start_pod one
echo 'echo P2_$(for i in $(seq 150); do pgrep -f "sleep 777001" >/dev/null && { echo running; exit; }; sleep 2; done)' >&3
wait_for 'P2_running' "a static pod runs"
served 'pause/manifests/3.10?ns=registry.k8s.io' "its pause image came from the mirror"
served 'hub/library/box/manifests/1?ns=docker.io' "its image came from the mirror's project, for docker.io"

# 3. Another login: containerd restarts, the pod does not.
echo 'A=$(pgrep -f "sleep 777001"); C=$(pgrep -o -x containerd); echo x | helmsman-registry login other.lan me; for i in $(seq 60); do N=$(pgrep -o -x containerd); [ -n "$N" ] && [ "$N" != "$C" ] && ctr version >/dev/null 2>&1 && break; sleep 2; done; sleep 10; echo R3_$([ "$N" != "$C" ] && echo new)_$([ "$A" = "$(pgrep -f "sleep 777001")" ] && echo same)_' >&3
wait_for 'R3_new_same_' "a changed login restarts containerd; the pod keeps running"

# 4. After a reboot.
echo 'sync; reboot' >&3
wait_n 2 "second boot reaches a shell prompt"
echo "echo K4_$HEALTHY" >&3
wait_for 'K4_healthy' "kubelet healthy again"
echo 'echo L4_$(helmsman-registry list | wc -l)_$(stat -c %a /var/lib/helmsman/registries.conf /run/helmsman/registry/containerd.toml | tr "\n" -)_' >&3
wait_for 'L4_5_600-600-_' "the settings survived the reboot, private"
: > "$T/reg.log"
start_pod two
echo 'echo P4_$(for i in $(seq 150); do pgrep -f "sleep 777002" >/dev/null && { echo running; exit; }; sleep 2; done)' >&3
wait_for 'P4_running' "a new pod runs"
served 'hub/library/box/manifests/2?ns=docker.io' "its image came from the mirror, with the login from before the reboot"

echo 'poweroff' >&3
for ((i=0; i<TIMEOUT; i+=2)); do
  kill -0 $QPID 2>/dev/null || { echo "ok: clean poweroff (~${i}s)"; echo PASS; exit 0; }
  sleep 2
done
fail "qemu still running after poweroff"
