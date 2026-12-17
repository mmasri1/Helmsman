#!/usr/bin/env bash
# Fast host-side test of the update channel: helmsman-update check and auto, and the agent's
# settings from helmsman-config. Same fakes as test-update.sh (slot image files, a grubenv
# file, a cmdline file) and a local HTTP server holding the payloads and the channel file.
# Needs e2fsprogs, grub-editenv (grub-common), curl, openssl 3 and python3 on the host.
set -uo pipefail
cd "$(dirname "$0")/.."
UPD=$PWD/overlay/usr/sbin/helmsman-update
CFG=$PWD/overlay/usr/sbin/helmsman-config
SIGN=$PWD/scripts/sign-update.sh
T=$(mktemp -d)
PORT=${PORT:-$((20000 + RANDOM % 20000))}
HPID=
trap 'kill $HPID 2>/dev/null; rm -rf "$T"' EXIT
export PATH="$PATH:/usr/sbin:/sbin"

pass=0; failed=0
ok()  { echo "ok: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; failed=$((failed+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

mkroot() { # image-file version [size]
  local d=$T/tree-$RANDOM
  mkdir -p "$d/etc" "$d/usr/sbin" "$d/boot" "$d/var"
  printf 'NAME=Helmsman\nVERSION=%s\n' "$2" > "$d/etc/helmsman-release"
  printf '#!/bin/sh\n' > "$d/usr/sbin/init"
  echo kernel > "$d/boot/vmlinuz-6"; echo initrd > "$d/boot/initrd.img-6"
  ln -s boot/vmlinuz-6 "$d/vmlinuz"; ln -s boot/initrd.img-6 "$d/initrd.img"
  mkfs.ext4 -q -F -L helmsman-root -d "$d" "$1" "${3:-24M}"
  rm -rf "$d"
}
boot() { # pretend the boot loader started slot $1
  echo "BOOT_IMAGE=/vmlinuz root=PARTUUID=0badc0de-0$([ "$1" = a ] && echo 2 || echo 3) ro helmsman.slot=$1 panic=10" > "$T/cmdline"
  local try; try=$(grub-editenv "$T/grubenv" list | sed -n 's/^try_slot=//p')
  [ -z "$try" ] || grub-editenv "$T/grubenv" set try_slot=   # what grub.cfg does
}
export HELMSMAN_ROOT=$T/root HELMSMAN_CMDLINE=$T/cmdline HELMSMAN_GRUBENV=$T/grubenv \
       HELMSMAN_SLOT_A=$T/slot-a.img HELMSMAN_SLOT_B=$T/slot-b.img HELMSMAN_REBOOT="touch $T/rebooted" \
       HELMSMAN_DRAIN="${HELMSMAN_DRAIN:-sh $PWD/overlay/usr/sbin/helmsman-drain}" \
       HELMSMAN_CONFIG="sh $CFG" HELMSMAN_UPDATE_KEYS=$T/keys
mkdir -p "$T/keys"
upd() { sh "$UPD" "$@" >"$T/out" 2>&1; }
cfg() { sh "$CFG" "$@" >/dev/null; }
chk() { sh "$UPD" check 2>/dev/null | sed -n "s/^$1=//p"; }
st()  { sh "$UPD" status 2>/dev/null | sed -n "s/^$1=//p"; }
slotver() { st "SLOT_$1" | cut -d' ' -f1; }
expect_fail() { # label pattern args...
  local label=$1 pat=$2; shift 2
  if upd "$@"; then bad "$label (exit 0)"; elif grep -q -e "$pat" "$T/out"; then ok "$label"; else bad "$label: $(cat "$T/out")"; fi
}
WORK=$T/root/var/lib/helmsman/update

# The update server: payloads, their .sha256, and a channel file per release track.
WWW=$T/www; mkdir -p "$WWW"
publish() { # payload-name version [channel-file]: build a payload and point the channel at it
  mkroot "$WWW/$1" "$2"
  (cd "$WWW" && sha256sum "$1" > "$1.sha256")
  printf 'helmsman-channel-v1\nVERSION=%s\nPAYLOAD=%s\nSHA256=%s\n' "$2" "$1" "$(cut -d' ' -f1 "$WWW/$1.sha256")" > "$WWW/${3:-latest}"
}
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$WWW" >/dev/null 2>&1 &
HPID=$!
for _ in $(seq 50); do curl -fs "http://127.0.0.1:$PORT/" >/dev/null && break; sleep 0.1; done
CH=http://127.0.0.1:$PORT/latest

# Fresh node: slot A runs v1, slot B is empty, no channel configured.
mkroot "$T/slot-a.img" v1 64M
mkfs.ext4 -q -F -L helmsman-root-b "$T/slot-b.img" 64M
grub-editenv "$T/grubenv" create; grub-editenv "$T/grubenv" set slot=a
boot a

expect_fail "check without a channel says how to set one" "set UPDATE_CHANNEL" check
expect_fail "auto without a channel says how to set one" "set UPDATE_CHANNEL" auto
expect_fail "--channel must be an http(s) URL" "not a channel URL" check --channel 'file:///etc/passwd'

# The channel names the running version: nothing to do.
publish v1.ext4 v1
cfg set UPDATE_CHANNEL="$CH"
check "check: channel from machine.conf, running v1, up to date" '[ "$(chk CHANNEL)|$(chk RUNNING)|$(chk AVAILABLE)|$(chk STATE)|$(chk WINDOW)" = "$CH|v1|v1|up-to-date|any" ]'
check "auto: up to date, no install, no reboot" 'upd auto && grep -q "up to date (v1)" "$T/out" && [ ! -e "$T/rebooted" ] && [ "$(slotver B)" = empty ]'

# Bad channel files are refused before anything is fetched or written.
printf 'VERSION=v9\nPAYLOAD=v1.ext4\nSHA256=%064d\n' 0 > "$WWW/latest"
expect_fail "a channel without its header is refused" "not a Helmsman update channel" auto
printf 'helmsman-channel-v1\nVERSION=v9\nPAYLOAD=../../etc/shadow\nSHA256=%064d\n' 0 > "$WWW/latest"
expect_fail "a PAYLOAD path outside the channel is refused" "PAYLOAD must be a file name" auto
printf 'helmsman-channel-v1\nVERSION=v9;reboot\nPAYLOAD=v1.ext4\nSHA256=%064d\n' 0 > "$WWW/latest"
expect_fail "a VERSION with odd characters is refused" "VERSION is missing or not a version" auto
printf 'helmsman-channel-v1\nVERSION=v9\nPAYLOAD=v1.ext4\n' > "$WWW/latest"
expect_fail "a channel without SHA256 is refused" "SHA256 is missing" auto
expect_fail "a channel that is not there is refused" "cannot fetch the update channel" auto --channel "http://127.0.0.1:$PORT/nope"
check "slot B untouched by refused channels" '[ "$(slotver B)" = empty ] && [ ! -e "$T/rebooted" ]'

# A channel whose VERSION is not what the payload holds: refused after the checks, nothing booted.
printf 'helmsman-channel-v1\nVERSION=v9\nPAYLOAD=v1.ext4\nSHA256=%s\n' "$(cut -d' ' -f1 "$WWW/v1.ext4.sha256")" > "$WWW/latest"
expect_fail "a payload of another version than the channel says is refused" "payload is Helmsman v1, but v9 was expected" auto
check "no trial set and nothing remembered after the refusal" '[ "$(st NEXT)" = a ] && [ ! -e "$WORK/attempt" ] && [ ! -e "$T/rebooted" ]'
publish v2.ext4 v2
sed "s/^SHA256=.*/SHA256=$(printf '%064d' 0)/" "$WWW/latest" > "$WWW/latest-badsum"
expect_fail "a channel SHA256 that does not match the payload is refused" "sha256 mismatch" auto --channel "http://127.0.0.1:$PORT/latest-badsum"

# The update window (UTC, may wrap midnight).
cfg set UPDATE_WINDOW=02:00-05:00
check "check: v2 available, window closed at 12:00" '[ "$(HELMSMAN_NOW=12:00 chk STATE)|$(HELMSMAN_NOW=12:00 chk WINDOW)" = "update-available|02:00-05:00 closed" ]'
check "auto outside the window waits" 'HELMSMAN_NOW=12:00 upd auto && grep -q "waiting for the update window 02:00-05:00" "$T/out" && [ "$(slotver B)" = empty ]'
check "the window end is not in the window" 'HELMSMAN_NOW=05:00 upd auto && grep -q "waiting for the update window" "$T/out"'
cfg set UPDATE_WINDOW=23:00-01:30
check "a window that wraps midnight is open at 00:15" '[ "$(HELMSMAN_NOW=00:15 chk WINDOW)" = "23:00-01:30 open" ]'
check "a window that wraps midnight is open at 23:00" '[ "$(HELMSMAN_NOW=23:00 chk WINDOW)" = "23:00-01:30 open" ]'
check "a window that wraps midnight is closed at 01:30" '[ "$(HELMSMAN_NOW=01:30 chk WINDOW)" = "23:00-01:30 closed" ]'

# Inside the window: auto installs v2 into slot B and reboots into its trial.
if HELMSMAN_NOW=00:15 upd auto; then ok "auto inside the window installs v2"; else bad "auto install: $(cat "$T/out")"; fi
check "it verified the channel's checksum and rebooted" 'grep -q "sha256 verified" "$T/out" && [ -e "$T/rebooted" ]'; rm -f "$T/rebooted"
check "slot B holds v2 and is tried next; the attempt is remembered" '[ "$(slotver B)|$(st NEXT)|$(cat "$WORK/attempt")" = "v2|b|v2" ]'
check "the download is gone from /var" '[ ! -e "$WORK/payload.ext4" ]'
check "auto waits while the installed slot waits for its reboot" 'upd auto --now && grep -q "slot b is installed and waits for a reboot" "$T/out"'
check "check says trial while it waits" '[ "$(chk STATE)" = trial ]'
boot b
check "auto does nothing during the trial" 'upd auto --now && grep -q "slot b is on trial" "$T/out" && [ -e "$WORK/attempt" ]'
check "check says trial during the trial" '[ "$(chk STATE)" = trial ]'
upd mark-good    # helmsman-health
check "after the trial is kept, auto records it and is up to date" 'upd auto && grep -q "the update to v2 was kept" "$T/out" && grep -q "up to date (v2)" "$T/out" && [ ! -e "$WORK/attempt" ]'
check "the kept update is in the update log" 'grep -q "the update to v2 was kept" "$T/root/var/log/helmsman-update.log"'

# A broken v3: its trial falls back, and auto never installs it again.
publish v3.ext4 v3
if upd auto --now; then ok "--now installs v3 outside the window"; else bad "auto --now: $(cat "$T/out")"; fi
rm -f "$T/rebooted"
boot a      # the trial of v3 ... which never gets healthy
boot b      # so GRUB boots the default again
check "back on v2 after the failed trial" '[ "$(st BOOTED)$(st DEFAULT)$(slotver B)" = bbv2 ]'
check "auto records v3 as failed and does not install it again" 'upd auto --now && grep -q "the update to v3 did not stay (running v2)" "$T/out" && grep -q "whose trial failed here before; staying on v2" "$T/out" && [ "$(st NEXT)" = b ] && [ ! -e "$T/rebooted" ]'
check "check says failed-before" '[ "$(chk STATE)" = failed-before ]'
check "the next auto skips it quietly" 'upd auto --now && grep -q "failed here before" "$T/out" && ! grep -q "did not stay" "$T/out"'
check "install by hand still takes it" 'upd install "$WWW/v3.ext4" --no-reboot && [ "$(st NEXT)" = a ]'
boot a; boot b   # fell back again
check "a hand install leaves no attempt for auto to judge" '[ ! -e "$WORK/attempt" ] && [ "$(grep -c "^v3$" "$WORK/failed")" = 1 ]'

# A fixed v4 is installed as usual; the failed list keeps only the last 20 versions.
publish v4.ext4 v4
check "a new version after a failed one is installed" 'upd auto --now --no-reboot && [ "$(slotver A)|$(st NEXT)" = "v4|a" ] && [ ! -e "$T/rebooted" ]'
boot a; upd mark-good
check "v4 kept" 'upd auto --now && grep -q "the update to v4 was kept" "$T/out" && grep -q "up to date (v4)" "$T/out"'
seq 1 30 | sed 's/^/old-/' > "$WORK/failed"; echo v5 > "$WORK/attempt"
check "an attempt that is not running goes to the failed list, which keeps the last 20" 'upd auto --now && [ "$(wc -l < "$WORK/failed")" = 20 ] && [ "$(tail -1 "$WORK/failed")" = v5 ]'

# A full payload URL in the channel, on another path.
mkdir -p "$WWW/pool"; mkroot "$WWW/pool/v6.ext4" v6; (cd "$WWW/pool" && sha256sum v6.ext4 > v6.ext4.sha256)
printf 'helmsman-channel-v1\r\nVERSION=v6\r\nPAYLOAD=http://127.0.0.1:%s/pool/v6.ext4\r\nSHA256=%s\r\n' "$PORT" \
  "$(cut -d' ' -f1 "$WWW/pool/v6.ext4.sha256" | tr a-f A-F)" > "$WWW/beta"
check "check reads a CRLF channel with a full PAYLOAD URL" '[ "$(sh "$UPD" check --channel "http://127.0.0.1:$PORT/beta" | sed -n "s/^PAYLOAD=//p")" = "http://127.0.0.1:$PORT/pool/v6.ext4" ]'
check "auto --channel installs from it" 'upd auto --now --no-reboot --channel "http://127.0.0.1:$PORT/beta" && [ "$(slotver B)" = v6 ]'
boot b; upd mark-good

# With update keys, a channel update must be signed like any other.
scripts/sign-update.sh keygen "$T/release.key" >/dev/null
cp "$T/release.key.pub" "$T/keys/release.pub"
publish v7.ext4 v7
expect_fail "with update keys, an unsigned channel update is refused" "only installs signed updates" auto --now
check "nothing installed and nothing remembered" '[ "$(slotver A)" = v4 ] && [ ! -e "$WORK/attempt" ]'
$SIGN sign "$T/release.key" "$WWW/v7.ext4" >/dev/null
check "signed, it is installed" 'upd auto --now --no-reboot && grep -q "signature verified" "$T/out" && [ "$(slotver A)" = v7 ]'

# Settings come from machine.conf as data.
check "check reads the window from machine.conf" 'cfg set UPDATE_WINDOW=01:00-02:00 && [ "$(HELMSMAN_NOW=01:59 chk WINDOW)" = "01:00-02:00 open" ]'
printf 'UPDATE_CHANNEL=$(touch %s/pwned)\n' "$T" > "$T/root/var/lib/helmsman/machine.conf"
expect_fail "an invalid UPDATE_CHANNEL in machine.conf is ignored, not run" "no update channel" check
check "nothing ran from machine.conf" '[ ! -e "$T/pwned" ]'

# The agent (update-agent service): one pass with CHECK_DELAY from update.conf.
printf 'CHECK_DELAY=0\n' > "$T/root/var/lib/helmsman/update.conf"
: > "$T/root/var/lib/helmsman/machine.conf"
check "agent without a channel only looks again later" 'HELMSMAN_AGENT_ONCE=1 timeout 10 sh "$UPD" agent > "$T/out" 2>&1 && grep -q "first check in 0s" "$T/out" && grep -q "no UPDATE_CHANNEL set; looking again in 360 min" "$T/out"'
boot a; upd mark-good; publish v8.ext4 v8; $SIGN sign "$T/release.key" "$WWW/v8.ext4" >/dev/null
cfg set UPDATE_CHANNEL="$CH" UPDATE_INTERVAL=30
check "agent with a channel installs the update and reboots" 'HELMSMAN_AGENT_ONCE=1 timeout 30 sh "$UPD" agent > "$T/out" 2>&1 && [ "$(slotver B)|$(st NEXT)" = "v8|b" ] && [ -e "$T/rebooted" ]'
rm -f "$T/rebooted"; rm -rf "$T/www"/*
check "agent leaves the installed slot alone until the reboot" 'HELMSMAN_AGENT_ONCE=1 timeout 10 sh "$UPD" agent > "$T/out" 2>&1 && grep -q "waits for a reboot" "$T/out" && [ ! -e "$T/rebooted" ]'
boot b; upd mark-good
check "agent reports a failed check and the interval" 'HELMSMAN_AGENT_ONCE=1 timeout 10 sh "$UPD" agent > "$T/out" 2>&1 && grep -q "cannot fetch the update channel" "$T/out" && grep -q "the check failed; trying again in 30 min" "$T/out"'

# Shutdown: s6 stops only the agent's own process, then waits for its log pipe to close. A
# child that outlives the agent (its long sleep, a download) would hold up every reboot.
stops() { # seconds until the pipe closes after a TERM to the agent, at most 10
  rm -f "$T/pipe"; mkfifo "$T/pipe"
  setsid sh "$UPD" agent > "$T/pipe" 2>&1 & local p=$! t
  ( timeout 20 cat "$T/pipe" > "$T/out"; touch "$T/eof" ) &
  for _ in $(seq 100); do grep -q "$1" "$T/out" 2>/dev/null && break; sleep 0.1; done
  sleep 0.5; kill -TERM $p
  for t in $(seq 0 100); do [ -e "$T/eof" ] && break; sleep 0.1; done
  pkill -g $p 2>/dev/null; rm -f "$T/eof"
  [ "$t" -lt 50 ]
}
: > "$T/out"
check "the agent stops at once while it waits for the next check" 'stops "trying again in 30 min"'
printf 'CHECK_DELAY=600\n' > "$T/root/var/lib/helmsman/update.conf"; : > "$T/out"
check "and while it waits for the first one" 'stops "first check in 600s"'
printf 'CHECK_DELAY=0\n' > "$T/root/var/lib/helmsman/update.conf"

# Draining before the reboot, with a stand-in for helmsman-drain that does what $T/drain says
# (the real one has its own test, test-drain.sh).
printf '#!/bin/sh\necho "$*" >> %s/drained\nexit "$(cat %s/drain)"\n' "$T" "$T" > "$T/drain.sh"
export HELMSMAN_DRAIN="sh $T/drain.sh"
drains() { cat "$T/drained" 2>/dev/null | wc -l; }
signed() { publish "$1.ext4" "$1"; $SIGN sign "$T/release.key" "$WWW/$1.ext4" >/dev/null; }
upd auto --channel "$CH" || true   # settle v8
rm -f "$T/drained" "$T/rebooted"; echo 1 > "$T/drain"; signed v9
check "pods cannot move away: v9 is installed, the reboot is postponed" 'upd auto --now && grep -q "v9 is installed, but the pods could not be moved away: reboot postponed" "$T/out" && [ "$(slotver A)|$(st NEXT)|$(drains)" = "v9|a|1" ] && [ ! -e "$T/rebooted" ]'
check "the drain is one that ends with the reboot" '[ "$(cat "$T/drained")" = "drain --until-boot" ]'
check "check says postponed" '[ "$(chk STATE)" = postponed ]'
cfg set UPDATE_WINDOW=02:00-05:00
check "outside the window a postponed update is not drained for again" 'HELMSMAN_NOW=12:00 upd auto && grep -q "v9 is installed; waiting for the update window" "$T/out" && [ "$(drains)" = 1 ]'
check "inside the window it tries again, without a new download" 'HELMSMAN_NOW=03:00 upd auto && [ "$(drains)" = 2 ] && ! grep -q downloading "$T/out" && [ ! -e "$T/rebooted" ]'
echo 0 > "$T/drain"
check "once the pods can leave, it reboots" 'HELMSMAN_NOW=03:00 upd auto && [ "$(drains)" = 3 ] && [ -e "$T/rebooted" ] && [ ! -e "$WORK/postponed" ] && [ "$(cat "$WORK/attempt")" = v9 ]'
cfg unset UPDATE_WINDOW
boot a; upd mark-good; rm -f "$T/rebooted"
check "v9 kept" 'upd auto && grep -q "the update to v9 was kept" "$T/out"'

echo 1 > "$T/drain"; signed v10; upd auto
check "v10 is postponed" '[ "$(chk STATE)|$(st NEXT)" = "postponed|b" ]'
cfg set UPDATE_INTERVAL=360
check "the agent tries a postponed update again after 30 minutes, not 360" 'HELMSMAN_AGENT_ONCE=1 timeout 10 sh "$UPD" agent > "$T/out" 2>&1 && grep -q "postponed; trying again in 30 min" "$T/out" && [ "$(chk STATE)" = postponed ]'
signed v9
check "the channel goes back to v9: v10 is dropped, not tried and not failed" 'upd auto && grep -q "dropping v10" "$T/out" && grep -q "up to date (v9)" "$T/out" && [ "$(st NEXT)" = a ] && [ ! -e "$WORK/attempt" ] && ! grep -qx v10 "$WORK/failed"'
signed v10; upd auto; signed v11; echo 0 > "$T/drain"
check "the channel moves on to v11: it replaces the postponed v10" 'upd auto && grep -q "dropping v10" "$T/out" && [ "$(slotver B)|$(st NEXT)|$(cat "$WORK/attempt")" = "v11|b|v11" ] && [ -e "$T/rebooted" ]'
boot b; upd mark-good; upd auto; rm -f "$T/rebooted"

echo 1 > "$T/drain"; signed v12; upd auto
check "install by hand replaces a postponed version" 'upd install "$WWW/v10.ext4" --no-reboot && [ "$(slotver A)|$(st NEXT)" = "v10|a" ] && [ ! -e "$WORK/postponed" ] && [ ! -e "$WORK/attempt" ]'
expect_fail "install by hand does not reboot when the pods cannot leave" "v10 is installed, but the pods could not be moved away: not rebooting" install "$WWW/v10.ext4"
check "but keeps the new slot for the next reboot" '[ ! -e "$T/rebooted" ] && [ "$(st NEXT)" = a ]'
n=$(drains)
check "install --no-drain reboots without asking" 'upd install "$WWW/v10.ext4" --no-drain && [ "$(drains)" = "$n" ] && [ -e "$T/rebooted" ]'; rm -f "$T/rebooted"
check "--no-reboot does not drain" 'upd install "$WWW/v10.ext4" --no-reboot && [ "$(drains)" = "$n" ]'
check "rollback drains, and reboots even if that fails" 'upd rollback && grep -q "rolling back anyway" "$T/out" && [ "$(drains)" -gt "$n" ] && [ -e "$T/rebooted" ]'

echo "$pass passed, $failed failed"
[ "$failed" -eq 0 ] && echo PASS
