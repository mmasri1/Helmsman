#!/usr/bin/env bash
# Fast host-side test of overlay/usr/sbin/helmsman-logs. No image, QEMU or root needed:
# /var/log lives in a temp dir through HELMSMAN_ROOT, laid out the way s6-log writes it.
set -uo pipefail
cd "$(dirname "$0")/.."
LOGS=$PWD/overlay/usr/sbin/helmsman-logs
T=$(mktemp -d)
trap 'kill $FPID 2>/dev/null; rm -rf "$T"' EXIT
FPID=
export HELMSMAN_ROOT=$T/root TZ=UTC
D=$T/root/var/log/helmsman

pass=0; failed=0
ok()  { echo "ok: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; failed=$((failed+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
logs() { sh "$LOGS" "$@" 2>&1; }
msgs() { sh "$LOGS" "$@" 2>/dev/null | sed 's/^.*  //' | tr '\n' ' '; }   # just the messages
expect_fail() { # label pattern args...
  local label=$1 pat=$2; shift 2
  if out=$(logs "$@"); then bad "$label (exit 0)"; elif grep -q -e "$pat" <<<"$out"; then ok "$label"; else bad "$label: $out"; fi
}

check "no logs yet: list says so and succeeds" 'grep -q "no logs yet" <<<"$(logs)"'

# kubelet: two rotated files and current, written over three days (s6-log's T timestamps).
mkdir -p "$D/kubelet" "$D/network"
printf '2026-11-28 09:00:00.000000001  k1\n2026-11-28 23:59:59.999999999  k2\n' > "$D/kubelet/@4000000069290000aaaaaaaa.s"
printf '2026-11-29 08:00:00.000000001  k3\n2026-11-29 12:30:00.000000001  k4\n' > "$D/kubelet/@40000000692a0000aaaaaaaa.s"
printf '2026-11-30 10:00:00.000000001  k5\n2026-11-30 10:30:15.000000001  k6\n' > "$D/kubelet/current"
printf '2026-11-30 10:00:01.000000001  network: ens3 static 10.0.2.15/24\n' > "$D/network/current"
printf 'install: payload sha256 verified\nslot b marked good; it is the default\n' > "$T/root/var/log/helmsman-update.log"

check "list shows each service with its files and last line" \
  'grep -Eq "^kubelet +[0-9]+B +3  2026-11-30 10:30:15$" <<<"$(logs)" && grep -Eq "^network +[0-9]+B +1  2026-11-30 10:00:01$" <<<"$(logs)"'
check "list points at the kernel and update logs" 'grep -q "^(kernel)" <<<"$(logs)" && grep -q "^(update)" <<<"$(logs)"'
check "a service's log is oldest first across rotated files" '[ "$(msgs kubelet)" = "k1 k2 k3 k4 k5 k6 " ]'
check "-n takes the last lines across files" '[ "$(msgs kubelet -n 3)" = "k4 k5 k6 " ] && [ "$(msgs kubelet -n1)" = "k6 " ]'
check "--all shows everything" '[ "$(msgs kubelet --all)" = "k1 k2 k3 k4 k5 k6 " ]'
check "--since a day" '[ "$(msgs kubelet --since 2026-11-29)" = "k3 k4 k5 k6 " ]'
check "--since a minute, T separator too" '[ "$(msgs kubelet --since 2026-11-29T12:30)" = "k4 k5 k6 " ] && [ "$(msgs kubelet --since "2026-11-30 10:30:16")" = "" ]'
check "--since with -n" '[ "$(msgs kubelet --since 2026-11-29 -n 1)" = "k6 " ]'
# A crash: s6-log renames what it was writing to .u at the next start; the last line may be cut.
mkdir "$D/crash"; printf '2026-11-30 09:00:00.000000001  c1\n' > "$D/crash/@40000000692b0000aaaaaaaa.s"
printf '2026-11-30 10:00:00.000000001  c2\n2026-11-30 10:00:01.000000001  cut\0\0\0' > "$D/crash/@40000000692b1000aaaaaaaa.u"
printf '2026-11-30 11:00:00.000000001  c3\n' > "$D/crash/current"
check "what was written before a crash is shown, and a cut line stays one of its own" '[ "$(msgs crash)" = "c1 c2 cut c3 " ] && grep -Eq "^crash +[0-9]+B +3 " <<<"$(logs)" && [ "$(sh "$LOGS" crash | tr -dc "\0" | wc -c)" = 0 ]'
rm -r "${D:?}/crash"
# 1796032800 = 2026-11-30 10:00:00 UTC
check "--boot shows only this boot" '[ "$(HELMSMAN_BTIME=1796032800 msgs kubelet --boot)" = "k5 k6 " ]'
check "default is the last 100 lines" 'for i in $(seq 150); do echo "2026-11-30 11:00:00.000000001  n$i"; done >> "$D/network/current"; [ "$(logs network | wc -l)" = 100 ] && logs network | tail -1 | grep -q " n150$"'
check "update log" '[ "$(logs update -n 1)" = "slot b marked good; it is the default" ]'

expect_fail "bad -n refused" "needs a number" kubelet -n lots
expect_fail "bad --since refused" "YYYY-MM-DD" kubelet --since yesterday
expect_fail "unknown service names the known ones" "known: kubelet network kernel update" ntp
expect_fail "a path is not a service name" "not a service name" ../../etc
expect_fail "unknown option refused" "unknown option" kubelet --tail
expect_fail "--since on the update log refused" "only -n or --all" update --since 2026-11-30

# -f prints the last lines, then what is appended (s6-log appends to current).
sh "$LOGS" kubelet -n 1 -f > "$T/follow" 2>&1 &
FPID=$!
sleep 1; echo "2026-11-30 12:00:00.000000001  k7" >> "$D/kubelet/current"
for _ in $(seq 20); do grep -q k7 "$T/follow" && break; sleep 0.25; done
check "-f follows new lines" '[ "$(sed "s/^.*  //" "$T/follow" | tr "\n" " ")" = "k6 k7 " ]'

echo "$pass passed, $failed failed"
[ $failed -eq 0 ] && echo PASS
