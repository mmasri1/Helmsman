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
expect_fail "DRAIN_TIMEOUT under 10 seconds refused" "0 (do not drain) or a number of seconds from 10 to 3600" set DRAIN_TIMEOUT=5
expect_fail "DRAIN_TIMEOUT over an hour refused" "from 10 to 3600" set DRAIN_TIMEOUT=3601
expect_fail "SHUTDOWN_TIMEOUT under 10 seconds refused" "0 (do not wait for pods) or a number of seconds from 10 to 3600" set SHUTDOWN_TIMEOUT=9
expect_fail "SHUTDOWN_TIMEOUT over an hour refused" "from 10 to 3600" set SHUTDOWN_TIMEOUT=3601
expect_fail "GROW_DATA other than yes or no refused" "must be yes or no" set GROW_DATA=0
expect_fail "unknown key refused" "unknown setting FOO" set FOO=1
expect_fail "set without = refused" "expected KEY=VALUE" set HOSTNAME
expect_fail "unsetting ADDRESS while GATEWAY is set refused" "GATEWAY: needs ADDRESS" unset ADDRESS
check "LOG_MAX_MB is saved" 'cfg set LOG_MAX_MB=64 && [ "$(get LOG_MAX_MB)" = 64 ] && cfg unset LOG_MAX_MB && [ -z "$(get LOG_MAX_MB)" ]'
check "DRAIN_TIMEOUT is saved, and 0 turns draining off" 'cfg set DRAIN_TIMEOUT=900 && [ "$(get DRAIN_TIMEOUT)" = 900 ] && cfg set DRAIN_TIMEOUT=0 && [ "$(get DRAIN_TIMEOUT)" = 0 ] && cfg unset DRAIN_TIMEOUT && [ -z "$(get DRAIN_TIMEOUT)" ]'
check "SHUTDOWN_TIMEOUT is saved, and 0 turns waiting off" 'cfg set SHUTDOWN_TIMEOUT=600 && [ "$(get SHUTDOWN_TIMEOUT)" = 600 ] && cfg set SHUTDOWN_TIMEOUT=0 && [ "$(get SHUTDOWN_TIMEOUT)" = 0 ] && cfg unset SHUTDOWN_TIMEOUT && [ -z "$(get SHUTDOWN_TIMEOUT)" ]'
check "GROW_DATA is saved" 'cfg set GROW_DATA=no && [ "$(get GROW_DATA)" = no ] && cfg unset GROW_DATA && [ -z "$(get GROW_DATA)" ]'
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

# SSH keys: plain public keys only, checked against their own type, deduplicated, 0600.
KEYS=$T/root/var/lib/helmsman/ssh/authorized_keys
ssh-keygen -q -t ed25519 -N "" -C me@laptop -f "$T/k1" && ssh-keygen -q -t ecdsa -N "" -C ops -f "$T/k2"
fp() { ssh-keygen -lf "$1" | cut -d" " -f2; }
check "no keys: list is empty" '[ -z "$(sh "$CFG" ssh-key list)" ]'
check "add a key line" 'cfg ssh-key add "$(cat "$T/k1.pub")" && grep -q "added ssh-ed25519 $(fp "$T/k1.pub")" "$T/out"'
check "add from a file and from stdin, duplicates skipped" 'cat "$T/k1.pub" | cfg ssh-key add "$T/k2.pub" - && grep -q "already there" "$T/out" && [ "$(wc -l < "$KEYS")" = 2 ]'
check "list shows type, ssh-keygen fingerprint and comment" '[ "$(sh "$CFG" ssh-key list | sed -n 2p)" = "2  ecdsa-sha2-nistp256  $(fp "$T/k2.pub")  ops" ]'
check "keys file and its directory are private" '[ "$(stat -c %a "$KEYS")" = 600 ] && [ "$(stat -c %a "${KEYS%/*}")" = 700 ]'
cp "$KEYS" "$T/keys.before"
expect_fail "key with options refused" "neither a public key" ssh-key add "command=\"x\" $(cat "$T/k1.pub")"
expect_fail "blob of another type refused" "not a ssh-ed25519 key" ssh-key add "ssh-ed25519 $(cut -d" " -f2 "$T/k2.pub")"
expect_fail "truncated key refused" "truncated or mangled" ssh-key add "$(cut -c1-40 "$T/k1.pub")"
expect_fail "not base64 refused" "not base64" ssh-key add "ssh-ed25519 AAAA\$(id)"
expect_fail "unknown key type refused" "not a key type" ssh-key add "ssh-dss AAAAB3NzaC1kc3M="
expect_fail "removing a missing key refused" "no key 9" ssh-key remove 9
check "keys untouched by refused changes" 'cmp -s "$KEYS" "$T/keys.before"'
check "remove by fingerprint" 'cfg ssh-key remove "$(fp "$T/k1.pub")" && [ "$(sh "$CFG" ssh-key list | cut -d" " -f3)" = ecdsa-sha2-nistp256 ]'
check "remove by number" 'cfg ssh-key remove 1 && [ -z "$(sh "$CFG" ssh-key list)" ]'
check "check accepts a good file" 'printf "# keys\r\n%s\r\n\n" "$(cat "$T/k1.pub")" > "$T/seed.keys" && cfg ssh-key check "$T/seed.keys" && grep -q "ok, 1 key" "$T/out"'
{ cat "$T/k1.pub"; echo "ssh-rsa not-base64!"; } > "$T/bad.keys"
expect_fail "check names the bad key" "key 2: the key is not base64" ssh-key check "$T/bad.keys"
expect_fail "SSH_PORT 0 refused" "port from 1 to 65535" set SSH_PORT=0
check "SSH_PORT saved" ': > "$CONF" && cfg set SSH_PORT=2222 && [ "$(get SSH_PORT)" = 2222 ]'
expect_fail "WATCHDOG_TIMEOUT under 10 refused" "0 (off) or a number of seconds from 10 to 600" set WATCHDOG_TIMEOUT=5
expect_fail "WATCHDOG_TIMEOUT over 600 refused" "from 10 to 600" set WATCHDOG_TIMEOUT=601
expect_fail "WATCHDOG_TIMEOUT not a number refused" "from 10 to 600" set WATCHDOG_TIMEOUT=1m
expect_fail "WATCHDOG_TIMEOUT with a leading zero refused" "from 10 to 600" set WATCHDOG_TIMEOUT=030
check "WATCHDOG_TIMEOUT saved" 'cfg set WATCHDOG_TIMEOUT=30 && [ "$(get WATCHDOG_TIMEOUT)" = 30 ]'
check "WATCHDOG_TIMEOUT=0 (off) saved" 'cfg set WATCHDOG_TIMEOUT=0 && [ "$(get WATCHDOG_TIMEOUT)" = 0 ] && cfg check'

# Update channel settings (helmsman-update agent).
check "UPDATE_CHANNEL, UPDATE_INTERVAL and UPDATE_WINDOW saved" 'cfg set UPDATE_CHANNEL=https://updates.example:8443/stable/latest UPDATE_INTERVAL=60 UPDATE_WINDOW=22:30-04:00 && [ "$(get UPDATE_CHANNEL)|$(get UPDATE_INTERVAL)|$(get UPDATE_WINDOW)" = "https://updates.example:8443/stable/latest|60|22:30-04:00" ]'
expect_fail "UPDATE_CHANNEL that is not http(s) refused" "http(s) URL of a channel manifest" set UPDATE_CHANNEL=ftp://updates.example/latest
expect_fail "UPDATE_CHANNEL with shell characters refused" "http(s) URL" set 'UPDATE_CHANNEL=https://x.example/$(id)'
expect_fail "UPDATE_CHANNEL with a query string refused" "http(s) URL" set 'UPDATE_CHANNEL=https://x.example/latest?a=1&b=2'
expect_fail "UPDATE_INTERVAL under 5 minutes refused" "from 5 to 10080" set UPDATE_INTERVAL=4
expect_fail "UPDATE_INTERVAL over a week refused" "from 5 to 10080" set UPDATE_INTERVAL=10081
expect_fail "UPDATE_WINDOW with a bad hour refused" "HH:MM-HH:MM" set UPDATE_WINDOW=24:00-02:00
expect_fail "UPDATE_WINDOW without an end refused" "HH:MM-HH:MM" set UPDATE_WINDOW=02:00
expect_fail "UPDATE_WINDOW of no length refused" "HH:MM-HH:MM" set UPDATE_WINDOW=02:00-02:00
check "update settings unset" 'cfg unset UPDATE_CHANNEL UPDATE_INTERVAL UPDATE_WINDOW && [ -z "$(get UPDATE_CHANNEL)$(get UPDATE_INTERVAL)$(get UPDATE_WINDOW)" ]'

# The checks of helmsman-doctor.
check "DOCTOR_INTERVAL is saved, and 0 turns it off" 'cfg set DOCTOR_INTERVAL=15 && [ "$(get DOCTOR_INTERVAL)" = 15 ] && cfg set DOCTOR_INTERVAL=0 && [ "$(get DOCTOR_INTERVAL)" = 0 ] && cfg unset DOCTOR_INTERVAL'
expect_fail "DOCTOR_INTERVAL over a day refused" "from 1 to 1440" set DOCTOR_INTERVAL=1441

# Kernel settings and modules (helmsman-kernel).
check "SYSCTLS: several, spaces in a value, slashes" 'cfg set "SYSCTLS=vm.max_map_count=262144, net.ipv4.ip_local_port_range=1024 65000,net/ipv4/conf/eth0.100/rp_filter=2" && [ "$(get SYSCTLS)" = "vm.max_map_count=262144, net.ipv4.ip_local_port_range=1024 65000,net/ipv4/conf/eth0.100/rp_filter=2" ] && cfg check'
for v in kernel/../../etc/x=1 vm.a vm.a= 'vm.a=$(id)' '=1' 'vm.a=1;b'; do expect_fail "SYSCTLS: '$v' refused" "is not key=value" set "SYSCTLS=$v"; done
expect_fail "SYSCTLS: empty refused" "is empty" set SYSCTLS=,
expect_fail "SYSCTLS: what Helmsman needs refused" "Helmsman needs it" set SYSCTLS=vm.a=1,net.ipv4.ip_forward=0
expect_fail "SYSCTLS: also with slashes" "Helmsman needs it" set SYSCTLS=net/bridge/bridge-nf-call-iptables=0
expect_fail "SYSCTLS: what the kubelet sets refused" "set by the kubelet" set SYSCTLS=kernel.panic=3
expect_fail "SYSCTLS: one key twice refused" "there twice" set SYSCTLS=vm.a=1,vm/a=2
check "MODULES" 'cfg set MODULES=wireguard,iscsi_tcp,nvme-tcp && [ "$(get MODULES)" = wireguard,iscsi_tcp,nvme-tcp ]'
for v in -r a/b 'a;b'; do expect_fail "MODULES: '$v' refused" "not the name of a kernel module" set "MODULES=$v"; done

# The log server (log-forward).
for v in logs.lan 10.0.0.1:514 tcp://logs.lan udp://logs.lan:1514; do check "LOG_SERVER=$v" 'cfg set LOG_SERVER=$v && [ "$(get LOG_SERVER)" = "$v" ]'; done
for v in ftp://h h:0 h:70000 h: 'h;x' ''; do expect_fail "LOG_SERVER='$v' refused" "of a syslog server" set "LOG_SERVER=$v"; done

echo "$pass passed, $failed failed"
[ $failed -eq 0 ] && echo PASS
