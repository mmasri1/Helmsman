#!/usr/bin/env bash
# Host-side test of helmsman-registry with the image's real containerd: crictl pulls over CRI, as
# the kubelet does, from fake registries (scripts/fake-registry.py) with a private CA, a basic or
# token login, or plain HTTP. Needs build/rootfs and sudo: containerd runs as root in its own mount
# namespace, with its state in a temp dir and test names in /etc/hosts. No image or QEMU needed;
# crictl is downloaded on first use, the pulls stay on loopback.
set -uo pipefail
cd "$(dirname "$0")/.."
CRICTL_VERSION=${CRICTL_VERSION:-v1.37.0}
CRICTL=$PWD/build/k8s-bin/crictl-$CRICTL_VERSION
CONTAINERD=$PWD/build/rootfs/usr/bin/containerd
REG=$PWD/overlay/usr/sbin/helmsman-registry
[ -x "$CONTAINERD" ] || { echo "run scripts/build-rootfs.sh first" >&2; exit 1; }
if [ ! -x "$CRICTL" ]; then
  echo "downloading crictl $CRICTL_VERSION"
  mkdir -p "${CRICTL%/*}"
  url=https://github.com/kubernetes-sigs/cri-tools/releases/download/$CRICTL_VERSION/crictl-$CRICTL_VERSION-linux-amd64.tar.gz
  curl -fsSL -o "$CRICTL.tgz" "$url" && echo "$(curl -fsSL "$url.sha256")  $CRICTL.tgz" | sha256sum -c --quiet \
    || { echo "cannot download crictl" >&2; exit 1; }
  tar -xzf "$CRICTL.tgz" -O crictl > "$CRICTL.part" && chmod +x "$CRICTL.part" && mv "$CRICTL.part" "$CRICTL"
  rm -f "$CRICTL.tgz"
fi
[ -n "${IN_NS-}" ] || exec sudo env IN_NS=1 unshare --mount --propagation private bash "$0"

T=$(mktemp -d)
P=$((20000 + RANDOM % 20000)); MIRROR=mirror.lan:$P REGLAN=reg.lan:$((P+1)) PLAIN=plain.lan:$((P+2))
PIDS=() CTD=
trap 'kill $CTD "${PIDS[@]}" 2>/dev/null; wait 2>/dev/null; rm -rf "$T"' EXIT
pass=0; failed=0
ok()  { echo "ok: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; failed=$((failed+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1: $(tail -n 5 "$T/out" 2>/dev/null)"; fi; }
until_ok() { for _ in $(seq 100); do eval "$1" && return 0; sleep 0.2; done; return 1; }
said() { grep -q -e "$1" "$T/out"; }

{ echo "127.0.0.1 localhost mirror.lan reg.lan plain.lan"; } > "$T/hosts"
mount --bind "$T/hosts" /etc/hosts
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$T/ca.key" -out "$T/ca.crt" -days 2 -subj "/CN=lab ca" 2>/dev/null
openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$T/tls.key" -subj /CN=lan 2>/dev/null \
  | openssl x509 -req -CA "$T/ca.crt" -CAkey "$T/ca.key" -days 2 -out "$T/tls.crt" -extfile <(echo "subjectAltName=DNS:mirror.lan,DNS:reg.lan") 2>/dev/null
serve() { # NAME PORT ARGS...
  python3 scripts/fake-registry.py --port "$2" --log "$T/$1.log" "${@:3}" & PIDS+=($!)
  : > "$T/$1.log"
}
serve mirror "$P" --cert "$T/tls.crt" --key "$T/tls.key" --auth token --login 'robot$ci:t0k:en' --repo library/box --repo hub/library/box --repo pause --repo shared
serve reg $((P+1)) --cert "$T/tls.crt" --key "$T/tls.key" --auth basic --login me:pw --repo app --repo shared
serve plain $((P+2)) --repo app --repo any/thing

# containerd as on a node, with its paths moved under $T.
export HELMSMAN_ROOT=$T/root
mkdir -p "$T/root/etc/containerd"
{ echo 'disabled_plugins = ["io.containerd.internal.v1.opt"]'
  sed "s|\"/var/lib/containerd\"|\"$T/lib\"|; s|\"/run/containerd|\"$T/run|; s|\"/run/helmsman|\"$T/root/run/helmsman|" overlay/etc/containerd/config.toml
} > "$T/root/etc/containerd/config.toml"
: > "$T/crictl.yaml"
reg() { sh "$REG" "$@" >"$T/out" 2>&1; }
cri() { "$CRICTL" --config "$T/crictl.yaml" --timeout 60s --runtime-endpoint "unix://$T/run/containerd.sock" --image-endpoint "unix://$T/run/containerd.sock" "$@"; }
restart() { # what the service does
  [ -z "$CTD" ] || { kill "$CTD"; wait "$CTD" 2>/dev/null; }
  sh "$REG" apply
  "$CONTAINERD" --config "$T/root/run/helmsman/registry/containerd.toml" >> "$T/containerd.log" 2>&1 & CTD=$!
  until_ok 'cri version >/dev/null 2>&1' || { echo "FAIL: containerd does not start"; tail -n 20 "$T/containerd.log"; exit 1; }
}
pull() { cri rmi --all >/dev/null 2>&1; : > "$T/mirror.log"; : > "$T/reg.log"; : > "$T/plain.log"; cri pull "$1" >"$T/out" 2>&1; }
served() { grep -q "^GET /v2/.* 200$" "$T/$1.log"; }   # handed out an image
asked() { grep -q "/v2/" "$T/$1.log"; }

restart
check "a private CA is refused until it is trusted" '! pull "$REGLAN/app:1" && said "certificate signed by unknown authority"'
check "ca: trusted at the next pull, without a restart" 'reg ca "$REGLAN" "$T/ca.crt" && ! pull "$REGLAN/app:1" && asked reg && ! said "unknown authority"'
check "no login: refused" 'said 401 || said "authorization failed" || said "no basic auth"'
check "basic login" 'echo pw | reg login "$REGLAN" me && restart && pull "$REGLAN/app:1" && served reg'
check "a wrong password is refused" 'echo no | reg login "$REGLAN" me && restart && ! pull "$REGLAN/app:1"'
echo pw | reg login "$REGLAN" me
check "token login; a mirror that is a project on a server, for Docker Hub" 'reg ca "$MIRROR" "$T/ca.crt" && echo t0k:en | reg login "$MIRROR" "robot\$ci" && reg mirror docker.io "https://$MIRROR/hub" --only && restart && pull docker.io/library/box:1 && grep -q "^GET /v2/hub/library/box/.* 200" "$T/mirror.log"'
check "--only: an image the mirror lacks is not pulled from Docker Hub" '! pull docker.io/library/busybox:1.36 && asked mirror && said "not found"'
check "the pause image goes through a mirror too" 'reg mirror registry.k8s.io "https://$MIRROR" --only && pull registry.k8s.io/pause:3.10 && served mirror'
check "the mirror is asked first, the registry not at all" 'reg mirror "$REGLAN" "https://$MIRROR" && pull "$REGLAN/shared:1" && served mirror && ! asked reg'
check "the registry is asked, with its CA and login, when the mirror has no such image" 'pull "$REGLAN/app:1" && asked mirror && served reg'
check "and when the mirror is down" 'reg mirror "$REGLAN" http://plain.lan:1 && pull "$REGLAN/app:1" && served reg'
check "the second mirror when the first is down" 'reg mirror "$REGLAN" http://plain.lan:1 "http://$PLAIN" && pull "$REGLAN/app:1" && served plain && ! asked reg'
check "a plain HTTP registry, as its own --only mirror" 'reg mirror "$PLAIN" "http://$PLAIN" --only && pull "$PLAIN/app:1" && served plain'
check "default: any other registry, told which one is meant" 'reg mirror default "http://$PLAIN" --only && pull other.example/any/thing:1 && grep -q "ns=other.example" "$T/plain.log" && served plain'
check "remove: the registry is asked directly again" 'reg remove mirror "$REGLAN" && pull "$REGLAN/app:1" && served reg && ! asked plain'
check "a pod's own pull secret replaces the node's login, on a mirror too" 'reg mirror "$REGLAN" "https://$MIRROR" && cri rmi --all >/dev/null 2>&1; : > "$T/mirror.log"; : > "$T/reg.log"; cri pull --creds me:pw "$REGLAN/shared:1" >"$T/out" 2>&1 && grep -q "/token.* 401$" "$T/mirror.log" && ! served mirror && served reg'

# helmsman-registry test: the same answers as the pulls, without pulling.
reg mirror "$REGLAN" http://plain.lan:1 "https://$MIRROR"
check "test: each server's answer, and the one a pull would use" 'reg test "$REGLAN/app:1" && said "plain.lan:1  .*connect" && said "$MIRROR  404, no such image" && said "reg.lan:[0-9]*  has it (logged in): sha256:[0-9a-f]\{64\}  <- pulled from here"'
check "test: only the first server that has it is used" 'reg test "$REGLAN/shared:1" && [ "$(grep -c "has it" "$T/out")" = 2 ] && [ "$(grep "pulled from" "$T/out" | grep -c "$MIRROR")" = 1 ]'
check "test: token login, Docker Hub short name, project path" 'reg test box && said "^docker.io/library/box, latest:" && said "hub  has it (logged in)"'
check "test: default mirror, by digest" 'D=$(grep -o "sha256:[0-9a-f]*" "$T/out" | head -1); reg test "other.example/any/thing:1@$D" && said "has it: $D"'
check "test: no server has it: exit 1" '! reg test box/none:2 && said "404, no such image" && said "no server has docker.io/box/none 2"'
check "test: a wrong password is told from a missing login" 'echo no | reg login "$REGLAN" me; ! reg test "$REGLAN/app:1" && said "401, login refused" && reg remove login "$REGLAN" && ! reg test "$REGLAN/app:1" && said "wants a login and there is none"'
check "test: an untrusted CA is named" 'reg remove ca "$REGLAN"; ! reg test "$REGLAN/app:1" && said "reg.lan:[0-9]*  .*certificate"'
check "test: an odd image name refused" '! reg test "box\"x" && said "not an image reference"'
check "crictl info: containerd runs with the CRI settings of the image" '[ "$(cri info | jq -r ".config.containerd.runtimes.runc.options.SystemdCgroup, .config.sandboxImage" | tr "\n" " ")" = "false registry.k8s.io/pause:3.10 " ]'

echo "$pass passed, $failed failed"
[ $failed -eq 0 ] && echo PASS
