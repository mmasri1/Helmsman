#!/usr/bin/env bash
# Fast host-side test of overlay/usr/sbin/helmsman-config. No image, QEMU or root needed:
# machine.conf and /run live in a temp dir through HELMSMAN_ROOT.
set -uo pipefail
cd "$(dirname "$0")/.."
CFG=$PWD/overlay/usr/sbin/helmsman-config
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export HELMSMAN_ROOT=$T/root
CONF=$T/root/var/lib/helmsman/machine.conf
mkdir -p "$T/root/etc"; echo helmsman > "$T/root/etc/hostname"

pass=0; failed=0
ok()  { echo "ok: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; failed=$((failed+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
cfg() { sh "$CFG" "$@" >"$T/out" 2>&1; }
get() { sh "$CFG" get "$1" 2>/dev/null; }
expect_fail() { # label pattern args...
  local label=$1 pat=$2; shift 2
  if cfg "$@"; then bad "$label (exit 0)"; elif grep -q -e "$pat" "$T/out"; then ok "$label"; else bad "$label: $(cat "$T/out")"; fi
}

# No file: nothing set, apply falls back to the image's /etc/hostname.
check "no machine.conf: show is empty" '[ -z "$(sh "$CFG" show)" ]'
check "no machine.conf: apply uses /etc/hostname" 'cfg apply && grep -qP "^127\.0\.1\.1\thelmsman$" "$T/root/run/hosts"'

# set / get / unset.
check "set a full static config" 'cfg set HOSTNAME=node-7 ADDRESS=10.0.2.15/24 GATEWAY=10.0.2.2 DNS=10.0.2.3,1.1.1.1 NTP=pool.ntp.org,10.0.2.2 NODE_LABELS=zone=a,example.com/disk=ssd NODE_TAINTS=dedicated=db:NoSchedule,gpu:NoExecute'
check "get returns each value" '[ "$(get HOSTNAME)|$(get ADDRESS)|$(get DNS)|$(get NODE_TAINTS)" = "node-7|10.0.2.15/24|10.0.2.3,1.1.1.1|dedicated=db:NoSchedule,gpu:NoExecute" ]'
check "check accepts the saved file" 'cfg check'
check "set replaces a key instead of adding a second line" 'cfg set HOSTNAME=node-8 && [ "$(grep -c ^HOSTNAME= "$CONF")" = 1 ] && [ "$(get HOSTNAME)" = node-8 ]'
check "apply writes /run/hosts with the host name" 'cfg apply && grep -qP "^127\.0\.1\.1\tnode-8$" "$T/root/run/hosts" && [ "$(cat "$T/root/run/helmsman/hostname")" = node-8 ]'

# Refused changes leave the file as it was.
cp "$CONF" "$T/before"
expect_fail "upper-case host name refused" "HOSTNAME must be" set HOSTNAME=Node_8
expect_fail "address without a prefix refused" "IPv4/prefix" set ADDRESS=10.0.2.15
expect_fail "octet over 255 refused" "IPv4/prefix" set ADDRESS=10.0.2.256/24
expect_fail "prefix over 32 refused" "IPv4/prefix" set ADDRESS=10.0.2.1/33
expect_fail "DNS host name refused (addresses only)" "not an IPv4" set DNS=dns.example
expect_fail "bad taint effect refused" "NoSchedule|PreferNoSchedule|NoExecute" set NODE_TAINTS=a=b:Never
expect_fail "label without = refused" "not a key=value label" set NODE_LABELS=zone
expect_fail "LOG_MAX_MB of 0 refused" "from 1 to 1024" set LOG_MAX_MB=0
expect_fail "LOG_MAX_MB over 1024 refused" "from 1 to 1024" set LOG_MAX_MB=2048
expect_fail "unknown key refused" "unknown setting FOO" set FOO=1
expect_fail "set without = refused" "expected KEY=VALUE" set HOSTNAME
expect_fail "unsetting ADDRESS while GATEWAY is set refused" "GATEWAY: needs ADDRESS" unset ADDRESS
check "LOG_MAX_MB is saved" 'cfg set LOG_MAX_MB=64 && [ "$(get LOG_MAX_MB)" = 64 ] && cfg unset LOG_MAX_MB && [ -z "$(get LOG_MAX_MB)" ]'
check "machine.conf untouched by refused changes" 'cmp -s "$CONF" "$T/before"'
check "unset removes keys" 'cfg unset ADDRESS GATEWAY DNS && [ -z "$(get ADDRESS)$(get DNS)" ] && [ "$(get HOSTNAME)" = node-8 ]'

# A seeded or hand-edited file is data: quotes, comments, CRLF, last line wins, bad lines dropped.
printf '# hand edited\r\n  HOSTNAME="first"\r\nHOSTNAME=%s\r\nNODE_LABELS=%s\r\nDNS=1.1.1.1\r\nBOGUS=1\r\nNTP=$(touch %s)\r\n' \
  "'second'" "zone=b" "$T/pwned" > "$CONF"
check "quotes and CRLF stripped, last line wins" '[ "$(get HOSTNAME)" = second ] && [ "$(get NODE_LABELS)" = zone=b ]'
check "DNS without ADDRESS is dropped" '[ -z "$(get DNS)" ]'
check "show lists only the valid settings" '[ "$(sh "$CFG" show 2>/dev/null | tr "\n" " ")" = "HOSTNAME=second NODE_LABELS=zone=b " ]'
check "show reports what it ignored" 'sh "$CFG" show 2>&1 >/dev/null | grep -q "ignored: BOGUS: unknown setting"'
expect_fail "check fails on the bad lines" "BOGUS: unknown setting" check
check "no command substitution from machine.conf" 'cfg apply; [ ! -e "$T/pwned" ]'
check "apply still uses the valid HOSTNAME" 'grep -qP "\tsecond$" "$T/root/run/hosts"'
check "check of another file" 'printf "HOSTNAME=a\nADDRESS=192.168.1.9/24\nGATEWAY=192.168.1.1\n" > "$T/seed" && cfg check "$T/seed"'

echo "$pass passed, $failed failed"
[ $failed -eq 0 ] && echo PASS
