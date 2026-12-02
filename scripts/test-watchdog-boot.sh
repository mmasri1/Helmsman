#!/usr/bin/env bash
# Acceptance for Milestone 9 (watchdog), on a throwaway copy of build/helmsman.img:
#  1. first boot (QEMU's emulated i6300esb): the watchdog service loads its driver and arms
#     it with the default 60s; the previous boot is unknown,
#  2. WATCHDOG_TIMEOUT=20 and a clean reboot: armed with 20s, the previous boot was clean,
#  3. the feeder is frozen (a hang that never panics): the node resets on its own, with no
#     shutdown in between, and the next boot says the watchdog reset it,
#  4. WATCHDOG_TIMEOUT=0: the device is disarmed and a frozen-feeder-length wait does not reset,
#  5. booted without a hardware watchdog: softdog takes over, and a frozen feeder resets too
#     (softdog cannot report the reset, so that boot only knows it ended uncleanly).
# TIMEOUT is per phase (seconds).
cd "$(dirname "$0")/.."
TIMEOUT=${TIMEOUT:-600}
LOG=build/watchdog-boot.log
FIFO=build/watchdog-stdin.fifo
TESTIMG=build/watchdog-test.img
QPID=
fail() { echo "FAIL: $1"; tail -25 "$LOG"; exit 1; }
[ -s build/helmsman.img ] || { echo "run scripts/make-image.sh first"; exit 1; }
cp --sparse=always build/helmsman.img "$TESTIMG"
trap 'kill $QPID 2>/dev/null; rm -f "$FIFO" "$TESTIMG"' EXIT

start() { # [env...]: boot the test image with stdin from the fifo
  rm -f "$FIFO"; mkfifo "$FIFO"; : > "$LOG"
  env IMG=$TESTIMG "$@" scripts/run-qemu.sh < "$FIFO" > "$LOG" 2>&1 &
  QPID=$!
  exec 3> "$FIFO"
}
wait_for() { # pattern, label
  for ((i=0; i<TIMEOUT; i+=2)); do
    grep -q -e "$1" "$LOG" && { echo "ok: $2 (~${i}s)"; return; }
    kill -0 $QPID 2>/dev/null || fail "qemu exited waiting for: $2"
    sleep 2
  done
  fail "timeout waiting for: $2"
}
wait_n() { # login-count, label: a shell prompt after the Nth autologin in this QEMU run
  for ((i=0; i<TIMEOUT; i+=2)); do
    awk -v n="$1" '/automatic login/{c++} c>=n && /root@helmsman/{f=1} END{exit !f}' "$LOG" \
      && { echo "ok: $2 (~${i}s)"; return; }
    kill -0 $QPID 2>/dev/null || fail "qemu exited waiting for: $2"
    sleep 2
  done
  fail "timeout waiting for: $2"
}
logins() { grep -c 'automatic login' "$LOG"; }
# One line of watchdog status, once the service has armed it (or settled on off).
probe() {
  echo "echo $1_\$(for i in \$(seq 90); do helmsman-watchdog status | grep -qE 'STATE=(armed|off)' && break; sleep 1; done; helmsman-watchdog status | tr '\\n' _)" >&3
}
freeze() { # stop feeding the watchdog, as a hung node would
  echo 'echo FROZEN_$(pkill -STOP -f "busybox watchdog" && echo yes)_' >&3
  wait_for 'FROZEN_yes_' "the watchdog feeder is frozen"
}

# 1. First boot on the emulated i6300esb.
start
wait_n 1 "first boot reaches a shell prompt"
probe W1
wait_for 'W1_STATE=armed_DEVICE=/dev/watchdog0_IDENTITY=i6300ESB timer_KIND=hardware_TIMEOUT=60_LAST_BOOT=unknown_' \
  "i6300esb loaded and armed with the default 60s; no previous boot"
echo 'echo L1_$(helmsman-logs watchdog --all | grep -c "arming /dev/watchdog0 (i6300ESB timer, hardware): reset after 60s without a feed, fed every 15s")_' >&3
wait_for 'L1_1_' "the watchdog log says how it armed the device"

# 2. A shorter timeout, applied by a clean reboot.
echo 'helmsman-config set WATCHDOG_TIMEOUT=20 && reboot' >&3
wait_n 2 "second boot reaches a shell prompt"
probe W2
wait_for 'W2_STATE=armed_DEVICE=/dev/watchdog0_IDENTITY=i6300ESB timer_KIND=hardware_TIMEOUT=20_LAST_BOOT=clean_' \
  "armed with WATCHDOG_TIMEOUT=20; the previous boot shut down cleanly"

# 3. A hang: nothing feeds the watchdog any more, and nobody asks for a reboot.
stops=$(grep -c 'helmsman: stopping' "$LOG")
freeze
t0=$SECONDS
wait_n 3 "the watchdog reset the node and the third boot reaches a shell prompt"
[ "$(grep -c 'helmsman: stopping' "$LOG")" = "$stops" ] && echo "ok: no shutdown ran before the reset ($((SECONDS - t0))s from the freeze to a prompt)" \
  || fail "a shutdown ran: this was not a watchdog reset"
probe W3
wait_for 'W3_STATE=armed_.*_TIMEOUT=20_LAST_BOOT=watchdog_' "the next boot knows the watchdog reset it (the i6300esb reports it)"
echo 'echo L3_$(helmsman-logs watchdog --boot | grep -c "previous boot did not shut down cleanly\|i6300ESB timer reset the machine at the end of the previous boot")_' >&3
wait_for 'L3_2_' "and says so in the watchdog log"

# 4. Off: the device is disarmed, and a frozen system is left alone.
echo 'helmsman-config set WATCHDOG_TIMEOUT=0 && s6-svc -r /run/service/watchdog' >&3
probe W4
wait_for 'W4_STATE=off_TIMEOUT=0_LAST_BOOT=watchdog_' "WATCHDOG_TIMEOUT=0 turns it off"
echo 'echo D4_$(cat /sys/class/watchdog/watchdog0/state)_' >&3
wait_for 'D4_inactive_' "the device is disarmed"
n=$(logins); sleep 60
[ "$(logins)" = "$n" ] && echo "ok: no reset in 60s with the watchdog off" || fail "the node reset with WATCHDOG_TIMEOUT=0"
echo 'helmsman-config unset WATCHDOG_TIMEOUT && poweroff' >&3
for ((i=0; i<TIMEOUT; i+=2)); do kill -0 $QPID 2>/dev/null || break; sleep 2; done
kill -0 $QPID 2>/dev/null && fail "qemu still running after poweroff"
echo "ok: clean poweroff"
exec 3>&-

# 5. No hardware watchdog: softdog.
start WATCHDOG_DEVICE=
wait_n 1 "boot without a hardware watchdog reaches a shell prompt"
probe W5
wait_for 'W5_STATE=armed_DEVICE=/dev/watchdog0_IDENTITY=Software Watchdog_KIND=software_TIMEOUT=60_LAST_BOOT=clean_' \
  "softdog armed with the default 60s; the previous boot was clean"
freeze
wait_n 2 "softdog reset the node and the next boot reaches a shell prompt"
probe W6
wait_for 'W6_STATE=armed_.*_KIND=software_.*LAST_BOOT=unclean_' "the next boot knows the previous one did not end cleanly (softdog cannot say it was the one)"

echo 'poweroff' >&3
for ((i=0; i<TIMEOUT; i+=2)); do
  kill -0 $QPID 2>/dev/null || { echo "ok: clean poweroff (~${i}s)"; echo PASS; exit 0; }
  sleep 2
done
fail "qemu still running after poweroff"
