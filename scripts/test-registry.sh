#!/usr/bin/env bash
# Fast host-side test of overlay/usr/sbin/helmsman-registry: the settings file and the files
# written for containerd. No image, containerd, QEMU or root needed (HELMSMAN_ROOT).
# scripts/test-registry-pull.sh pulls through them with the real containerd.
set -uo pipefail
cd "$(dirname "$0")/.."
REG=$PWD/overlay/usr/sbin/helmsman-registry
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export HELMSMAN_ROOT=$T/root
CONF=$T/root/var/lib/helmsman/registries.conf
RUN=$T/root/run/helmsman/registry
mkdir -p "$T/root/etc"; cp -r overlay/etc/containerd "$T/root/etc/"

pass=0; failed=0
ok()  { echo "ok: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; failed=$((failed+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1: $(tail -n 5 "$T/out" 2>/dev/null)"; fi; }
reg() { sh "$REG" "$@" >"$T/out" 2>&1; }
said() { grep -q -e "$1" "$T/out"; }
expect_fail() { # label pattern args...
  local label=$1 pat=$2; shift 2
  if reg "$@" </dev/null; then bad "$label (exit 0)"; elif said "$pat"; then ok "$label"; else bad "$label: $(cat "$T/out")"; fi
}
# toml FILE EXPR: a Python expression over the parsed file (d)
toml() { python3 -c 'import sys,tomllib; d=tomllib.load(open(sys.argv[1],"rb")); print(eval(sys.argv[2]))' "$1" "$2"; }
hosts() { toml "$RUN/certs.d/$1/hosts.toml" "$2"; }
AUTHS='{k: v["auth"]["auth"] for k, v in d["plugins"]["io.containerd.grpc.v1.cri"]["registry"].get("configs", {}).items()}'
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$T/ca.key" -out "$T/ca.crt" -days 2 -subj "/CN=lab ca" 2>/dev/null

# Nothing set.
check "nothing set: list is empty" '[ -z "$(sh "$REG" list)" ]'
check "nothing set: containerd gets the image's own config" 'reg apply && cmp -s "$RUN/containerd.toml" overlay/etc/containerd/config.toml && [ -z "$(ls "$RUN/certs.d")" ]'
check "containerd looks for mirrors where they are written" '[ "$(toml overlay/etc/containerd/config.toml "d[\"plugins\"][\"io.containerd.grpc.v1.cri\"][\"registry\"][\"config_path\"]")" = /run/helmsman/registry/certs.d ]'

# Mirrors.
check "mirrors are tried in order, then the registry" 'reg mirror docker.io https://a.lan http://b.lan:5000/ && [ "$(hosts docker.io "list(d[\"host\"]), d.get(\"server\")")" = "(['"'https://a.lan', 'http://b.lan:5000'"'], None)" ]'
check "a mirror is only for pulls" '[ "$(hosts docker.io "d[\"host\"][\"https://a.lan\"]")" = "{'"'capabilities': ['pull', 'resolve']"'}" ]'
check "--only: the last mirror takes the registry's place" 'reg mirror registry.k8s.io https://a.lan https://b.lan --only && [ "$(hosts registry.k8s.io "list(d[\"host\"]), d[\"server\"]")" = "(['"'https://a.lan'], 'https://b.lan'"')" ]'
check "--only with one mirror" 'reg mirror --only ghcr.io https://b.lan && [ "$(hosts ghcr.io "d")" = "{'"'server': 'https://b.lan', 'capabilities': ['pull', 'resolve'], 'host': {}"'}" ]'
check "a path is a project under /v2" 'reg mirror quay.io https://harbor.lan/quay https://art.lan/api/docker/q/v2 && [ "$(hosts quay.io "[(k, v[\"override_path\"]) for k, v in d[\"host\"].items()]")" = "[('"'https://harbor.lan/v2/quay', True), ('https://art.lan/api/docker/q/v2'"', True)]" ]'
check "default is for every other registry" 'reg mirror default https://all.lan && [ "$(hosts _default "list(d[\"host\"])")" = "['"'https://all.lan'"']" ]'
check "setting a mirror again replaces it" 'reg mirror docker.io https://c.lan && [ "$(hosts docker.io "list(d[\"host\"])")" = "['"'https://c.lan'"']" ] && [ "$(grep -c "^mirror docker.io" "$CONF")" = 1 ]'

# CAs: by host name, for the registry itself and wherever the host is a mirror.
check "ca for a registry" 'reg ca reg.lan:5000 "$T/ca.crt" && said "1 CA certificate" && [ "$(hosts reg.lan:5000 "d")" = "{'"'ca': '$RUN/ca/reg.lan:5000.crt', 'host': {}"'}" ] && cmp -s "$RUN/ca/reg.lan:5000.crt" "$T/ca.crt"'
check "ca for a mirror, from stdin" 'reg ca c.lan - < "$T/ca.crt" && [ "$(hosts docker.io "d[\"host\"][\"https://c.lan\"][\"ca\"]")" = "$RUN/ca/c.lan.crt" ]'
check "ca for an --only mirror" 'reg ca b.lan "$T/ca.crt" && [ "$(hosts ghcr.io "d[\"ca\"]")" = "$RUN/ca/b.lan.crt" ]'
check "a private key next to the certificate is not kept" 'cat "$T/ca.key" "$T/ca.crt" | reg ca k.lan - && ! grep -rq PRIVATE "$RUN/ca" && ! sed -n "s/^ca k.lan //p" "$CONF" | base64 -d | grep -q PRIVATE'

# Logins.
PW='p"a\s$(id):w %1'
check "login, password from stdin" 'printf "%s\n" "$PW" | reg login c.lan robot\$puller && [ "$(toml "$RUN/containerd.toml" "$AUTHS[\"c.lan\"]" | base64 -d)" = "robot\$puller:$PW" ]'
check "login from a file; Docker Hub's goes to the host that answers" 'printf "hub\r\n" > "$T/pw" && reg login docker.io me "$T/pw" && [ "$(toml "$RUN/containerd.toml" "$AUTHS[\"registry-1.docker.io\"]" | base64 -d)" = me:hub ]'
check "the rest of containerd's config is still there" '[ "$(toml "$RUN/containerd.toml" "d[\"plugins\"][\"io.containerd.grpc.v1.cri\"][\"containerd\"][\"runtimes\"][\"runc\"][\"options\"][\"SystemdCgroup\"], d[\"root\"]")" = "(False, '"'/var/lib/containerd'"')" ]'
check "settings and containerd's config are private" '[ "$(stat -c %a "$CONF" "$RUN/containerd.toml" "$RUN" | tr "\n" " ")" = "600 600 700 " ]'
check "list shows everything but passwords" 'reg list && said "^mirror  docker.io -> https://c.lan (then" && said "^mirror  ghcr.io -> https://b.lan (only)" && said "^ca      c.lan  CN *= *lab ca, expires .* GMT$" && said "^login   c.lan  robot\$puller$" && ! grep -qF "$PW" "$T/out" && ! grep -q hub "$T/out"'

# Refused changes leave everything as it was.
cp "$CONF" "$T/before"; cp -r "$RUN" "$T/run.before"
expect_fail "a Docker Hub user is not a registry" "not a registry host name" mirror library https://a.lan
expect_fail "a registry with a path refused" "not a registry host name" mirror docker.io/library https://a.lan
expect_fail "a path out of certs.d refused" "not a registry host name" mirror ../../etc https://a.lan
expect_fail "a mirror without http(s) refused" "not an http(s) URL" mirror docker.io mirror.lan
expect_fail "a mirror with a quote refused" "not an http(s) URL" mirror docker.io 'https://a.lan/"x'
expect_fail "a mirror with a user in it refused" "not an http(s) URL" mirror docker.io https://u:p@a.lan
expect_fail "a newline in a mirror refused" "not a registry or a URL" mirror docker.io $'https://a.lan\nlogin'
expect_fail "mirror without a URL: usage" "helmsman-registry mirror" mirror docker.io
expect_fail "a key is not a CA" "no PEM certificate" ca a.lan "$T/ca.key"
expect_fail "a missing file refused" "cannot read" ca a.lan "$T/none"
expect_fail "default is only for mirrors" "not a registry host name" ca default "$T/ca.crt"
expect_fail "an empty password refused" "password is empty" login a.lan me
expect_fail "a user with a colon refused" "cannot be empty or contain" login a.lan me:x
printf 'a\nb\n' > "$T/two"
expect_fail "a password of two lines refused" "more than one line" login a.lan me "$T/two"
expect_fail "removing what is not there refused" "no login for a.lan" remove login a.lan
check "nothing changed by refused changes" 'cmp -s "$CONF" "$T/before" && diff -r "$RUN" "$T/run.before" >/dev/null'

# remove takes the files with it.
check "remove a mirror" 'reg remove mirror docker.io && [ ! -e "$RUN/certs.d/docker.io" ]'
check "remove a ca" 'reg remove ca reg.lan:5000 && [ ! -e "$RUN/certs.d/reg.lan:5000" ] && [ ! -e "$RUN/ca/reg.lan:5000.crt" ]'
check "remove a login" 'reg remove login c.lan && [ "$(toml "$RUN/containerd.toml" "list($AUTHS)")" = "['"'registry-1.docker.io'"']" ]'

# A seeded or hand-edited file is data: bad lines are dropped and named, without their secrets.
printf '# lab\r\nmirror docker.io only https://m.lan\r\nlogin m.lan SECRET*\r\nmirror quay.io fallback $(touch %s)\r\nmirror ghcr.io fallback *\r\nsudo x\r\n' "$T/pwned" > "$CONF"
check "good lines of a bad file still work" 'reg apply; [ "$(ls "$RUN/certs.d")" = docker.io ] && [ "$(hosts docker.io "d[\"server\"]")" = https://m.lan ]'
check "bad lines are named, not printed" 'said "ignored: line 3: login m.lan: is not base64" && said "line 6: sudo x: unknown" && ! said SECRET'
check "nothing in the file is run" '[ ! -e "$T/pwned" ]'
expect_fail "check fails on them" "line 3: login m.lan" check
check "another file can be prepared without touching this machine" 'cp -r "$RUN" "$T/run.seed"; HELMSMAN_REGISTRIES=$T/seed.conf reg mirror docker.io https://s.lan && diff -r "$RUN" "$T/run.seed" && reg check "$T/seed.conf" && said "ok, 1 setting"'

echo "$pass passed, $failed failed"
[ $failed -eq 0 ] && echo PASS
