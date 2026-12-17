#!/usr/bin/env bash
# Acceptance for automatic updates (the update channel), on a throwaway copy of build/helmsman.img:
#  1. the node trusts one update key. It is pointed at a channel on the build host (10.0.2.2
#     in QEMU) that names a signed v2; the update-agent service installs it and reboots by itself,
#  2. v2's trial is kept by the health gate, and the agent records the update as kept,
#  3. the channel moves to a signed but broken v3 (its kubelet exits at once). The agent picks
#     it up at its next interval, the trial never gets healthy and the node falls back to v2,
#  4. the agent remembers v3 as failed and stays on v2 instead of rebooting in a loop.
# The test brings its own key and writes it into the copy's slot A and into the payloads with
# debugfs (no root needed), so it runs on an image built with or without UPDATE_KEYS.
# TIMEOUT is per phase (seconds).
cd "$(dirname "$0")/.."
export PATH="$PATH:/usr/sbin:/sbin"
TIMEOUT=${TIMEOUT:-1200}
PORT=${PORT:-$((20000 + RANDOM % 20000))}
LOG=build/auto-update-boot.log
FIFO=build/auto-update-stdin.fifo
WWW=build/auto-update-www
KEYDIR=build/auto-update-keys
TESTIMG=build/auto-update-test.img
PAYLOAD=build/helmsman-root.ext4
SIGN=scripts/sign-update.sh
KD=/etc/helmsman/update-keys
fail() { echo "FAIL: $1"; tail -25 "$LOG"; exit 1; }
[ -s "$PAYLOAD" ] && [ -s build/helmsman.img ] || { echo "run scripts/make-image.sh first"; exit 1; }
V1=$(debugfs -R 'cat /etc/helmsman-release' "$PAYLOAD" 2>/dev/null | sed -n 's/^VERSION=//p')
V2=$V1-auto V3=$V1-auto-broken

rm -rf "$WWW" "$FIFO" "$KEYDIR"; mkdir -p "$WWW" "$KEYDIR"; mkfifo "$FIFO"; : > "$LOG"
"$SIGN" keygen "$KEYDIR/release.key" >/dev/null || fail "keygen"

# Make filesystem $1 trust the release key only.
set_key() {
  debugfs -R "ls -p $KD" "$1" 2>/dev/null | grep -q '/README/' || fail "no $KD in $1: rebuild the rootfs and the image"
  { debugfs -R "ls -p $KD" "$1" 2>/dev/null | awk -F/ '$6 ~ /\.pub$/ {print "rm '"$KD"'/" $6}'
    echo "write $KEYDIR/release.key.pub $KD/release.pub"
    echo "sif $KD/release.pub mode 0100644"; echo "sif $KD/release.pub uid 0"; echo "sif $KD/release.pub gid 0"
  } > "$WWW/cmds"
  debugfs -w -f "$WWW/cmds" "$1" >/dev/null 2>&1
  rm -f "$WWW/cmds"
  [ "$(debugfs -R "ls -p $KD" "$1" 2>/dev/null | awk -F/ '$6 ~ /\.pub$/ {print $6}')" = release.pub ] || fail "could not set the update key in $1"
}
mkpayload() { # name version [debugfs commands...]: a signed payload of the image's root with a new VERSION
  local name=$1 ver=$2 out=$WWW/$1.ext4; shift 2
  cp --sparse=always "$PAYLOAD" "$out"
  printf 'NAME=Helmsman\nVERSION=%s\n' "$ver" > "$WWW/release"
  { printf '%s\n' "rm /etc/helmsman-release" "write $WWW/release /etc/helmsman-release" \
      "sif /etc/helmsman-release uid 0" "sif /etc/helmsman-release gid 0"
    for c in "$@"; do echo "$c"; done; } > "$WWW/cmds"
  debugfs -w -f "$WWW/cmds" "$out" >/dev/null 2>&1
  rm -f "$WWW/release" "$WWW/cmds"
  [ "$(debugfs -R 'cat /etc/helmsman-release' "$out" 2>/dev/null | sed -n 's/^VERSION=//p')" = "$ver" ] || fail "could not make payload $name"
  set_key "$out"
  "$SIGN" sign "$KEYDIR/release.key" "$out" >/dev/null || fail "could not sign payload $name"
}
channel() { # name version: point the channel at a payload (written whole, then moved into place)
  printf 'helmsman-channel-v1\nVERSION=%s\nPAYLOAD=%s.ext4\nSHA256=%s\n' "$2" "$1" "$(cut -d' ' -f1 "$WWW/$1.ext4.sha256")" > "$WWW/latest.new"
  mv "$WWW/latest.new" "$WWW/latest"
}
mkpayload v2 "$V2"
printf '#!/bin/sh\necho "broken kubelet (test-auto-update-boot.sh)"; exit 1\n' > "$KEYDIR/kubelet"
mkpayload v3 "$V3" "rm /usr/bin/kubelet" "write $KEYDIR/kubelet /usr/bin/kubelet" \
  "sif /usr/bin/kubelet mode 0100755" "sif /usr/bin/kubelet uid 0" "sif /usr/bin/kubelet gid 0"
channel v2 "$V2"
echo "ok: signed payloads $V2 and $V3 (broken kubelet); the channel names $V2"

python3 -m http.server "$PORT" --directory "$WWW" >/dev/null 2>&1 &
HPID=$!
cp --sparse=always build/helmsman.img "$TESTIMG"
OFF=$(( $(sfdisk -l -o Start "$TESTIMG" | tail -3 | head -1) * 512 ))
set_key "$TESTIMG?offset=$OFF"
echo "ok: slot A of the test image trusts the test's release key only"
IMG=$TESTIMG scripts/run-qemu.sh < "$FIFO" > "$LOG" 2>&1 &
QPID=$!
exec 3> "$FIFO"
trap 'kill $QPID $HPID 2>/dev/null; rm -rf "$FIFO" "$TESTIMG" "$WWW" "$KEYDIR"' EXIT

wait_for() { # pattern, label
  for ((i=0; i<TIMEOUT; i+=2)); do
    grep -q -e "$1" "$LOG" && { echo "ok: $2 (~${i}s)"; return; }
    kill -0 $QPID 2>/dev/null || fail "qemu exited waiting for: $2"
    sleep 2
  done
  fail "timeout waiting for: $2"
}
wait_n() { # login-count, label: wait for a shell prompt after the Nth autologin
  for ((i=0; i<TIMEOUT; i+=2)); do
    awk -v n="$1" '/automatic login/{c++} c>=n && /root@helmsman/{f=1} END{exit !f}' "$LOG" \
      && { echo "ok: $2 (~${i}s)"; return; }
    kill -0 $QPID 2>/dev/null || fail "qemu exited waiting for: $2"
    sleep 2
  done
  fail "timeout waiting for: $2"
}
logins() { grep -c 'automatic login' "$LOG"; }

# 1. Point the node at the channel; the agent does the rest.
wait_for 'root@helmsman' "first boot reaches a shell prompt"
echo 'echo AGENT_$(s6-svstat -o up /run/service/update-agent)_' >&3
wait_for 'AGENT_true_' "the update-agent service runs"
echo 'echo CHK0_$(helmsman-update check 2>&1 | tr "\n" _)' >&3
wait_for 'CHK0_helmsman-update: no update channel' "without a channel, check says how to set one"
# Short delays for the test (update.conf is on /var, so both slots see them).
echo "mkdir -p /var/lib/helmsman; printf 'HEALTH_TIMEOUT=150\nCHECK_DELAY=5\n' > /var/lib/helmsman/update.conf; sync" >&3
echo "helmsman-config set UPDATE_CHANNEL=http://10.0.2.2:$PORT/latest UPDATE_INTERVAL=5 >/dev/null" >&3
echo 'echo CHK1_$(helmsman-update check | grep -E "RUNNING|AVAILABLE|STATE" | tr "\n" _)' >&3
wait_for "CHK1_RUNNING=${V1}_AVAILABLE=${V2}_STATE=update-available_" "check sees $V2 on the channel"
echo 's6-svc -r /run/service/update-agent' >&3
wait_n 2 "the agent installed $V2 and rebooted; the second boot reaches a shell prompt"

# 2. The trial is kept, then the agent says so.
echo 'echo B2_$(for i in $(seq 200); do grep -q "the update to '"$V2"' was kept" /var/log/helmsman-update.log && { echo kept; exit; }; sleep 2; done)_$(helmsman-update status | grep -E "BOOTED|DEFAULT" | tr "\n" _)' >&3
wait_for "B2_kept_BOOTED=b_DEFAULT=b_" "slot B ($V2) kept by the health gate, and the agent recorded the update as kept"
echo 'echo B2LOG_$(helmsman-logs update-agent | grep -q "up to date ('"$V2"')" && echo uptodate)_$(grep -c "from the channel will be tried" /var/log/helmsman-update.log)_' >&3
wait_for "B2LOG_uptodate_1_" "the agent log says up to date, the update log has one channel install"

# 3. The channel moves to the broken v3; the agent installs it at its next interval.
channel v3 "$V3"
echo "ok: the channel names $V3 now"
wait_n 3 "the agent installed $V3 by itself; its trial boot reaches a shell prompt"
echo 'echo B3_$(grep -o "helmsman\.slot=[ab]" /proc/cmdline)_$(helmsman-update status | grep TRIAL)_$(helmsman-update auto)' >&3
wait_for "B3_helmsman.slot=a_TRIAL=yes_helmsman-update: slot a is on trial" "the broken $V3 is on trial in slot A, and auto leaves it to the health gate"
wait_n 4 "the health gate gave up; the fourth boot reaches a shell prompt"

# 4. Back on v2, v3 remembered as failed, no more reboots.
echo 'echo B4_$(for i in $(seq 120); do grep -q "the update to '"$V3"' did not stay" /var/log/helmsman-update.log && { echo failed; exit; }; sleep 2; done)_$(helmsman-update status | grep -E "BOOTED|DEFAULT|NEXT" | tr "\n" _)$(helmsman-update check | grep STATE)_' >&3
wait_for "B4_failed_BOOTED=b_DEFAULT=b_NEXT=b_STATE=failed-before_" "the node fell back to $V2 and the agent marked $V3 failed"
echo 'echo B4AGAIN_$(helmsman-update auto)_' >&3
wait_for "B4AGAIN_helmsman-update: the channel offers $V3, whose trial failed here before; staying on $V2_" "auto does not install $V3 again"
n=$(logins); sleep 60
[ "$(logins)" = "$n" ] || fail "the node rebooted again after the failed update"
echo "ok: no further reboot"

echo 'poweroff' >&3
for ((i=0; i<TIMEOUT; i+=2)); do
  kill -0 $QPID 2>/dev/null || { echo "ok: clean poweroff (~${i}s)"; echo PASS; exit 0; }
  sleep 2
done
fail "qemu still running after poweroff"
