#!/usr/bin/env bash
# Acceptance for Milestone 6 (A/B updates), on a throwaway copy of build/helmsman.img:
#  1. boot slot A; install update "v2" over HTTP from the build host (10.0.2.2 in QEMU),
#  2. it reboots into slot B on trial; helmsman-health finds containerd and the kubelet
#     healthy and keeps it; /var survived the switch,
#  3. install a broken "v3" (its kubelet exits at once) into slot A; the trial boot never
#     gets healthy, so helmsman-health reboots and GRUB is back on slot B (v2),
#  4. rollback flips the default without a reboot; mark-good flips it back.
# The update payloads are made from build/helmsman-root.ext4 with debugfs (no root needed).
# These updates are unsigned: update keys baked into the image (UPDATE_KEYS) are taken out
# of the copy and the payloads first. Signed updates have test-signed-update-boot.sh.
# TIMEOUT is per phase (seconds).
cd "$(dirname "$0")/.."
export PATH="$PATH:/usr/sbin:/sbin"
TIMEOUT=${TIMEOUT:-600}
PORT=${PORT:-$((20000 + RANDOM % 20000))}
LOG=build/update-boot.log
FIFO=build/update-stdin.fifo
WWW=build/update-www
TESTIMG=build/update-test.img
PAYLOAD=build/helmsman-root.ext4
fail() { echo "FAIL: $1"; tail -25 "$LOG"; exit 1; }
[ -s "$PAYLOAD" ] && [ -s build/helmsman.img ] || { echo "run scripts/make-image.sh first"; exit 1; }
V1=$(debugfs -R 'cat /etc/helmsman-release' "$PAYLOAD" 2>/dev/null | sed -n 's/^VERSION=//p')
V2=$V1-update V3=$V1-broken

# Payloads: the image's own root with a new VERSION; v3 also gets a kubelet that cannot start.
rm -rf "$WWW" "$FIFO"; mkdir -p "$WWW"; mkfifo "$FIFO"; : > "$LOG"
# debugfs commands that remove the update keys of filesystem $1.
drop_keys() { debugfs -R 'ls -p /etc/helmsman/update-keys' "$1" 2>/dev/null | awk -F/ '$6 ~ /\.pub$/ {print "rm /etc/helmsman/update-keys/" $6}'; }
mkpayload() { # name version [debugfs commands...]
  local name=$1 ver=$2 out=$WWW/$1.ext4; shift 2
  cp --sparse=always "$PAYLOAD" "$out"
  printf 'NAME=Helmsman\nVERSION=%s\n' "$ver" > "$WWW/release"
  { echo "rm /etc/helmsman-release"; echo "write $WWW/release /etc/helmsman-release"
    echo "sif /etc/helmsman-release uid 0"; echo "sif /etc/helmsman-release gid 0"
    drop_keys "$out"; for c in "$@"; do echo "$c"; done; } > "$WWW/cmds"
  debugfs -w -f "$WWW/cmds" "$out" >/dev/null 2>&1
  [ "$(debugfs -R 'cat /etc/helmsman-release' "$out" 2>/dev/null | sed -n 's/^VERSION=//p')" = "$ver" ] || fail "could not make payload $name"
  (cd "$WWW" && sha256sum "$name.ext4" > "$name.ext4.sha256")
  rm -f "$WWW/release" "$WWW/cmds"
}
mkpayload v2 "$V2"
printf '#!/bin/sh\necho "broken kubelet (test-update-boot.sh)"; exit 1\n' > "$WWW/kubelet"
mkpayload v3 "$V3" "rm /usr/bin/kubelet" "write $WWW/kubelet /usr/bin/kubelet" \
  "sif /usr/bin/kubelet mode 0100755" "sif /usr/bin/kubelet uid 0" "sif /usr/bin/kubelet gid 0"
rm -f "$WWW/kubelet"
echo "ok: payloads $V2 and $V3 (broken kubelet)"

python3 -m http.server "$PORT" --directory "$WWW" >/dev/null 2>&1 &
HPID=$!
cp --sparse=always build/helmsman.img "$TESTIMG"
SLOT_A="$TESTIMG?offset=$(( $(sfdisk -l -o Start "$TESTIMG" | tail -3 | head -1) * 512 ))"
drop_keys "$SLOT_A" > "$WWW/cmds"
[ ! -s "$WWW/cmds" ] || { debugfs -w -f "$WWW/cmds" "$SLOT_A" >/dev/null 2>&1; echo "ok: update keys removed from the test copy"; }
rm -f "$WWW/cmds"
IMG=$TESTIMG scripts/run-qemu.sh < "$FIFO" > "$LOG" 2>&1 &
QPID=$!
exec 3> "$FIFO"
trap 'kill $QPID $HPID 2>/dev/null; rm -rf "$FIFO" "$TESTIMG" "$WWW"' EXIT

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
# One line of state: status, release, root device. ($(...) keeps the tty echo from matching.)
probe() { echo "echo $1_\$(helmsman-update status | tr '\\n' _)VER=\$(sed -n 's/^VERSION=//p' /etc/helmsman-release)_ROOT=\$(awk '\$2==\"/\"{d=\$1} END{print d}' /proc/mounts)_" >&3; }

# 1. Slot A, then the update.
wait_for 'root@helmsman' "first boot reaches a shell prompt"
probe P1
wait_for "P1_BOOTED=a_DEFAULT=a_TRIAL=no_NEXT=a_SLOT_A=$V1 /dev/vda2_SLOT_B=empty /dev/vda3_VER=${V1}_ROOT=/dev/vda2_" "slot A runs $V1, slot B is empty"
# A shorter health timeout for the broken update (data partition, so it applies to both slots).
echo "mkdir -p /var/lib/helmsman; printf 'HEALTH_TIMEOUT=150\nCHECK_DELAY=0\n' > /var/lib/helmsman/update.conf; echo keep-$$ > /var/lib/update-test-token; sync" >&3
# The update agent now sleeps for hours between checks: that must not hold up the reboots below.
echo 's6-svc -r /run/service/update-agent; sleep 5; p=$(s6-svstat -o pid /run/service/update-agent); echo AG_$(awk -v p=$p "{print (\$5 == p)}" /proc/$p/stat)_$(helmsman-logs update-agent | grep -c "looking again in 360 min")_' >&3
wait_for 'AG_1_1_' "the update agent sleeps until its next check, in its own process group"
echo "helmsman-update install http://10.0.2.2:$PORT/v2.ext4" >&3
wait_for 'payload sha256 verified' "payload downloaded and its .sha256 verified"
wait_for "slot b ($V2) will be tried on the next boot" "v2 written to slot B, trial boot set"

# 2. Trial of slot B; the health gate keeps it.
wait_n 2 "second boot reaches a shell prompt"
echo 'echo B2WAIT_$(for i in $(seq 200); do helmsman-update status | grep -q DEFAULT=b && { echo kept; exit; }; sleep 2; done)' >&3
wait_for 'B2WAIT_kept' "helmsman-health marked slot B good"
probe P2
wait_for "P2_BOOTED=b_DEFAULT=b_TRIAL=no_NEXT=b_SLOT_A=$V1 /dev/vda2_SLOT_B=$V2 /dev/vda3_VER=${V2}_ROOT=/dev/vda3_" "slot B runs $V2 and is the default"
echo 'echo B2STATE_$(cat /var/lib/update-test-token)_$(touch /etc/.probe 2>/dev/null && echo rw || echo ro)_$(grep -c "marked good; it is the default" /var/log/helmsman-update.log)' >&3
wait_for "B2STATE_keep-$$_ro_1" "/var kept across the update, root read-only, mark-good logged"

# 3. A broken update falls back on its own.
echo "helmsman-update install http://10.0.2.2:$PORT/v3.ext4" >&3
wait_for "slot a ($V3) will be tried on the next boot" "broken v3 written to slot A, trial boot set"
wait_n 3 "third boot (trial of the broken slot A) reaches a shell prompt"
echo 'echo B3_$(grep -o "helmsman\.slot=[ab]" /proc/cmdline)_$(helmsman-update status | grep TRIAL)' >&3
wait_for 'B3_helmsman.slot=a_TRIAL=yes' "the broken update is on trial in slot A"
wait_n 4 "helmsman-health gave up and the fourth boot reaches a shell prompt"
probe P4
wait_for "P4_BOOTED=b_DEFAULT=b_TRIAL=no_NEXT=b_SLOT_A=$V3 /dev/vda2_SLOT_B=$V2 /dev/vda3_VER=${V2}_ROOT=/dev/vda3_" "GRUB fell back to slot B ($V2)"
echo 'echo B4LOG_$(grep -c "did not become healthy in 150s; going back to slot b" /var/log/helmsman-update.log)_' >&3
wait_for 'B4LOG_1_' "the failed trial is in the update log"
echo 'echo B4KUBELET_$(for i in $(seq 120); do busybox wget -qO- http://127.0.0.1:10248/healthz 2>/dev/null | grep -q ok && { echo healthy; exit; }; sleep 2; done)' >&3
wait_for 'B4KUBELET_healthy' "kubelet healthy again on slot B"

# 4. Manual rollback (without the reboot: slot A holds the broken v3).
echo 'helmsman-update rollback --no-reboot; echo RB_$(helmsman-update status | grep -E "DEFAULT|NEXT" | tr "\n" _)' >&3
wait_for 'RB_DEFAULT=a_NEXT=a_' "rollback makes slot A the default"
echo 'helmsman-update mark-good; echo RB2_$(helmsman-update status | grep DEFAULT)' >&3
wait_for 'RB2_DEFAULT=b' "mark-good on the running slot undoes it"

echo 'poweroff' >&3
for ((i=0; i<TIMEOUT; i+=2)); do
  kill -0 $QPID 2>/dev/null || { echo "ok: clean poweroff (~${i}s)"; echo PASS; exit 0; }
  sleep 2
done
fail "qemu still running after poweroff"
