#!/usr/bin/env bash
# Fast host-side test of overlay/usr/lib/helmsman/log-forward, against a small syslog server here.
# No image, QEMU or root needed. The kernel's log is a pipe that keeps records apart, as /dev/kmsg does.
set -uo pipefail
cd "$(dirname "$0")/.."
T=$(mktemp -d) || exit 1
SRV= FWD= KMSG=
trap 'kill -CONT $SRV 2>/dev/null; kill $SRV $FWD $KMSG 2>/dev/null; rm -rf "${T:?}"' EXIT
R=$T/root; D=$R/var/log/helmsman; H=$R/var/lib/helmsman
export HELMSMAN_ROOT=$R HELMSMAN_CONFIG="sh $PWD/overlay/usr/sbin/helmsman-config"
mkdir -p "$D/kubelet" "$D/net" "$H" "$R/run/helmsman" "$R/dev" "$R/proc/sys/kernel/random"
echo n1 > "$R/run/helmsman/hostname"; cp /proc/uptime "$R/proc/"; echo boot-1 > "$R/proc/sys/kernel/random/boot_id"

pass=0; failed=0
ok()  { echo "ok: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; failed=$((failed+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1: $(tail -n 5 "$T/got" "$T/out")"; fi; }
until_ok() { for _ in $(seq "${2:-50}"); do eval "$1" && return 0; sleep 0.2; done; return 1; }
got() { until_ok "grep -qF -e '$1' '$T/got'" "${2:-}"; }

cat > "$T/server.py" <<'PY'
# server.py KIND PORT FILE [CUT]: what arrives goes to FILE. CUT: hang up, with a reset, after that many bytes, once.
import socket, struct, sys
kind, port, out = sys.argv[1], int(sys.argv[2]), open(sys.argv[3], "ab", 0)
cut = int(sys.argv[4]) if len(sys.argv) > 4 else 0
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM if kind == "udp" else socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 16384)
s.bind(("127.0.0.1", port))
if kind == "udp":
    while True: out.write(s.recv(65536) + b"\n")
s.listen()
while True:
    c, _ = s.accept(); n = 0
    while d := c.recv(4096):
        out.write(d); n += len(d)
        if cut and n > cut:
            c.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0)); cut = 0; out.write(b"\n"); break
    c.close()
PY
PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
serve() { python3 "$T/server.py" "${1:-tcp}" "$PORT" "$T/got" ${2:-} & SRV=$!; until_ok "ss -Hlntu 'sport = :$PORT' | grep -q ." ; }
stop_server() { kill $SRV; wait $SRV 2>/dev/null; }
start() { perl overlay/usr/lib/helmsman/log-forward >> "$T/out" 2>&1 & FWD=$!; }
stop() { kill -TERM $FWD; wait $FWD; }
server() { echo "LOG_SERVER=$1" > "$H/machine.conf"; }
TS='2027-01-01 10:00:00.123456789  '
log() { printf '%s%s\n' "$TS" "$2" >> "$D/$1/current"; }
: > "$T/got"; : > "$T/out"

log kubelet 'E0101 10:00:00.1 1 x.go:1] bad'; log kubelet 'W0101 careful'; log net 'time="x" level=warning msg=x'; log net plain
serve; server "127.0.0.1:$PORT"; start
check "a line as an RFC 5424 message" 'got "<30>1 2027-01-01T10:00:00.123456Z n1 net - - - plain"'
check "the kubelet's severity" 'got "<27>1 2027-01-01T10:00:00.123456Z n1 kubelet - - - E0101" && got "<28>1 2027-01-01T10:00:00.123456Z n1 kubelet - - - W0101"'
check "containerd's severity" 'got "<28>1 2027-01-01T10:00:00.123456Z n1 net - - - time="'
check "status for helmsman-doctor" 'until_ok "[ \"\$(cat $R/run/helmsman/log-forward)\" = up ]"'
log net later; check "new lines follow" 'got "- - - later"'
printf '%shalf' "$TS" >> "$D/net/current"; sleep 1.5; check "half a line waits" '! grep -q half "$T/got"'
echo " a line" >> "$D/net/current"; check "for its other half" 'got "- - - half a line"'

# The server goes away; meanwhile a file is rotated.
stop_server; check "the server is gone: the status says so" 'until_ok "grep -q ^down $R/run/helmsman/log-forward"'
log net during1; mv "$D/net/current" "$D/net/@4001.s"; log net during2; : > "$T/got"; serve
check "back again: what it missed arrives, over the rotation" 'got "- - - during2" 100 && [ "$(cat "$T/got" | sed "s/.* - - - //" | tr "\n" " ")" = "during1 during2 " ]'
stop; check "stopped cleanly, and where it got is kept" 'grep -q "^net [0-9]* [0-9]*$" "$H/log-forward.pos"'
log net after-stop; : > "$T/got"; start; check "started again: only what is new" 'got after-stop && [ "$(wc -l < "$T/got")" = 1 ]'

# A connection that breaks in the middle of a lot of lines: none may be missing.
stop; stop_server; : > "$T/got"; seq -f "${TS}big%.0f." 30000 >> "$D/net/current"
serve tcp 300000; start
check "a reset in the middle of 30000 lines: all of them arrive" 'got "big30000." 150 && [ "$(grep -o "big[0-9]*\.$" "$T/got" | sort -u | wc -l)" = 30000 ]'
# A server that takes nothing: the forwarder still stops in time.
kill -STOP $SRV; seq -f "${TS}more%.0f." 60000 >> "$D/net/current"; sleep 2; s=$SECONDS; stop
check "a server that hangs does not hold up a shutdown" '[ $((SECONDS - s)) -le 5 ]'
: > "$T/got"; kill -CONT $SRV; start; check "and its lines are not lost" 'got "more60000." 150'

# Where it was is gone: from the oldest file there is.
stop; echo "net 1 5" > "$H/log-forward.pos"; : > "$T/got"; start
check "rotated away meanwhile: from the oldest that is left" 'got "- - - during1"'

# The machine crashes: what was not sent yet is in a .u file after the boot (s6-log).
stop; stop_server; log net before-crash; printf "\0\0\0" >> "$D/net/current"; mv "$D/net/current" "$D/net/@4009.u"; log net after-crash; : > "$T/got"; serve; start
check "the last lines before a crash arrive after it" 'got "- - - before-crash" 100 && got "- - - after-crash" && [ "$(tr -dc "\0" < "$T/got" | wc -c)" = 0 ]'
rm "$D/net/@4009.u"

# Settings.
echo > "$H/machine.conf"; check "switched off while it runs: nothing is kept" 'until_ok "[ ! -e $H/log-forward.pos ] && [ ! -e $R/run/helmsman/log-forward ]"'
stop; stop_server; rm "$D/net/@4001.s"; echo "${TS}fresh" > "$D/net/current"; : > "$T/got"; serve udp; server "udp://127.0.0.1:$PORT"; start
check "UDP: one message in each packet" 'got "<30>1 2027-01-01T10:00:00.123456Z n1 net - - - fresh"'
stop_server; log net lost1; sleep 1.5; log net lost2; check "UDP with nobody there is noticed" 'until_ok "grep -q ^down $R/run/helmsman/log-forward"'
stop

# The kernel's log.
mkfifo "$R/dev/kmsg"
python3 - "$R/dev/kmsg" "$T/go" <<'PY' & KMSG=$!
import fcntl, os, sys, time
f = os.open(sys.argv[1], os.O_RDWR); fcntl.fcntl(f, fcntl.F_SETFL, os.O_DIRECT)
def rec(n):
    for i in range(n): os.write(f, b"%d,%d,%d,-;msg %d\n SUBSYSTEM=x\n" % (3 if i == 1 else 6, i, 1500000 + i, i))
rec(3)
while not os.path.exists(sys.argv[2]): time.sleep(.1)
rec(5); time.sleep(60)
PY
: > "$T/got"; serve; server "127.0.0.1:$PORT"; start
check "the kernel's messages, without their details" 'got "n1 kernel - - - msg 2" && grep -q "^<3>1 20[0-9T:.-]*Z n1 kernel - - - msg 1$" "$T/got" && ! grep -q SUBSYSTEM "$T/got"'
stop; : > "$T/got"; touch "$T/go"; start
check "started again: not the same ones" 'got "msg 4" && ! grep -q "msg 2" "$T/got" && grep -q "msg 3" "$T/got"'
stop

echo "$pass passed, $failed failed"
[ $failed -eq 0 ] && echo PASS
