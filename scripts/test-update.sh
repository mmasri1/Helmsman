#!/usr/bin/env bash
# Fast host-side test of overlay/usr/sbin/helmsman-update. No image, QEMU or root needed:
# the two slots are ext4 image files, the GRUB environment is a plain grubenv file,
# the kernel command line is a file, and payloads are small filesystems from mkfs.ext4 -d.
# Needs e2fsprogs, grub-editenv (grub-common), curl and python3 on the host.
set -uo pipefail
cd "$(dirname "$0")/.."
UPD=$PWD/overlay/usr/sbin/helmsman-update
T=$(mktemp -d)
PORT=${PORT:-$((20000 + RANDOM % 20000))}
HPID=
trap 'kill $HPID 2>/dev/null; rm -rf "$T"' EXIT
export PATH="$PATH:/usr/sbin:/sbin"

pass=0; failed=0
ok()  { echo "ok: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; failed=$((failed+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# A fake Helmsman root filesystem with VERSION $2 in image file $1 (size $3, default 24M).
mkroot() {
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
       HELMSMAN_DRAIN="${HELMSMAN_DRAIN:-sh $PWD/overlay/usr/sbin/helmsman-drain}"
upd() { sh "$UPD" "$@" >"$T/out" 2>&1; }
st()  { sh "$UPD" status 2>/dev/null | sed -n "s/^$1=//p"; }
expect_fail() { # label pattern args...
  local label=$1 pat=$2; shift 2
  if upd "$@"; then bad "$label (exit 0)"; elif grep -q -e "$pat" "$T/out"; then ok "$label"; else bad "$label: $(cat "$T/out")"; fi
}

# Fresh image: slot A has V1, slot B is an empty filesystem, GRUB defaults to A.
mkroot "$T/slot-a.img" v1 64M; e2label "$T/slot-a.img" helmsman-root-a
mkfs.ext4 -q -F -L helmsman-root-b "$T/slot-b.img" 64M
grub-editenv "$T/grubenv" create; grub-editenv "$T/grubenv" set slot=a
boot a

check "status: booted A, default A, no trial" '[ "$(st BOOTED)$(st DEFAULT)$(st TRIAL)$(st NEXT)" = aanoa ]'
check "status: slot A is v1, slot B is empty" '[ "$(st SLOT_A | cut -d" " -f1)_$(st SLOT_B | cut -d" " -f1)" = v1_empty ]'
expect_fail "rollback refuses an empty slot B" "holds no Helmsman OS" rollback --no-reboot

mkroot "$T/v2.ext4" v2
(cd "$T" && sha256sum v2.ext4 > v2.ext4.sha256)
SUM=$(cut -d' ' -f1 "$T/v2.ext4.sha256")
cp "$T/slot-b.img" "$T/slot-b.before"
expect_fail "wrong --sha256 is refused" "sha256 mismatch" install "$T/v2.ext4" --sha256 "$(printf 'a%.0s' $(seq 64))" --no-reboot
check "slot B untouched after a refused install" 'cmp -s "$T/slot-b.img" "$T/slot-b.before"'
head -c 1M /dev/urandom > "$T/junk.ext4"
expect_fail "a file that is not ext4 is refused" "not an ext4" install "$T/junk.ext4" --no-reboot
mkdir -p "$T/notos"; echo hi > "$T/notos/hello"; mkfs.ext4 -q -F -d "$T/notos" "$T/notos.ext4" 8M
expect_fail "an ext4 without a Helmsman OS is refused" "not a Helmsman root" install "$T/notos.ext4" --no-reboot
mkroot "$T/huge.ext4" vhuge 96M
expect_fail "a payload bigger than the slot is refused" "does not fit slot b" install "$T/huge.ext4" --no-reboot
check "default and next boot still A" '[ "$(st DEFAULT)$(st NEXT)" = aa ]'

# Install from a local file; its .sha256 is picked up on its own.
if upd install "$T/v2.ext4"; then ok "install v2 from a file"; else bad "install v2: $(cat "$T/out")"; fi
check "checksum from v2.ext4.sha256 was verified" 'grep -q "sha256 verified ($SUM)" "$T/out"'
check "it rebooted" '[ -e "$T/rebooted" ]'; rm -f "$T/rebooted"
check "next boot tries B, default stays A" '[ "$(st NEXT)$(st DEFAULT)" = ba ]'
check "slot B holds v2, labelled helmsman-root-b" '[ "$(st SLOT_B | cut -d" " -f1)_$(e2label "$T/slot-b.img")" = v2_helmsman-root-b ]'
fs_bytes() { dumpe2fs -h "$1" 2>/dev/null | awk -F': *' '/^Block count/{n=$2} /^Block size/{b=$2} END{print n*b}'; }
check "slot B filesystem grown to the whole slot" '[ "$(fs_bytes "$T/slot-b.img")" -eq "$(stat -c %s "$T/slot-b.img")" ]'
check "slot B has its own filesystem UUID" '[ "$(blkid -s UUID -o value "$T/slot-b.img")" != "$(blkid -s UUID -o value "$T/v2.ext4")" ]'

# The trial boot: B runs, GRUB has cleared try_slot, A is still the default.
boot b
check "status during the trial: booted B, default A, trial" '[ "$(st BOOTED)$(st DEFAULT)$(st TRIAL)$(st NEXT)" = bayesa ]'
expect_fail "no second install during a trial" "is a trial of slot b" install "$T/v2.ext4" --no-reboot
if upd mark-good; then ok "mark-good"; else bad "mark-good: $(cat "$T/out")"; fi
check "B is the default now" '[ "$(st DEFAULT)$(st TRIAL)$(st NEXT)" = bnob ]'
check "mark-good was logged" 'grep -q "slot b (v2) marked good" "$T/root/var/log/helmsman-update.log"'

# An update that is never marked good falls back: install v3 into A, boot it, do not mark it.
mkroot "$T/v3.ext4" v3
upd install "$T/v3.ext4" --no-reboot && ok "install v3 into slot A from B" || bad "install v3: $(cat "$T/out")"
check "unverified local payload is allowed with a warning" 'grep -q "warning: .* not verified" "$T/out"'
check "--no-reboot did not reboot" '[ ! -e "$T/rebooted" ]'
check "next boot tries A" '[ "$(st NEXT)$(st DEFAULT)" = ab ]'
boot a                      # trial of v3 ... which dies before anyone marks it good
boot b                      # so GRUB boots the default again
check "after a failed trial, B (v2) is booted and default again" '[ "$(st BOOTED)$(st DEFAULT)$(st TRIAL)" = bbno ]'
check "slot A still holds v3 for inspection" '[ "$(st SLOT_A | cut -d" " -f1)" = v3 ]'

# Manual rollback to the other slot.
upd rollback --no-reboot && ok "rollback to slot A" || bad "rollback: $(cat "$T/out")"
check "A is the default after rollback" '[ "$(st DEFAULT)$(st NEXT)" = aa ]'

# Downloads: over HTTP, with the .sha256 fetched next to the payload; never unverified.
mkdir -p "$T/www"; mkroot "$T/www/v4.ext4" v4
(cd "$T/www" && sha256sum v4.ext4 > v4.ext4.sha256 && cp v4.ext4 nosum.ext4)
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$T/www" >/dev/null 2>&1 &
HPID=$!
for _ in $(seq 50); do curl -fs "http://127.0.0.1:$PORT/" >/dev/null && break; sleep 0.1; done
boot a
expect_fail "a download without a checksum is refused" "refusing an unverified download" install "http://127.0.0.1:$PORT/nosum.ext4" --no-reboot
if upd install "http://127.0.0.1:$PORT/v4.ext4" --no-reboot; then ok "install v4 over HTTP"; else bad "install over HTTP: $(cat "$T/out")"; fi
check "download verified and removed" 'grep -q "sha256 verified" "$T/out" && [ ! -e "$T/root/var/lib/helmsman/update/payload.ext4" ]'
check "slot B holds v4, next boot tries it" '[ "$(st SLOT_B | cut -d" " -f1)$(st NEXT)" = v4b ]'

# Health gate (the helmsman-health service): v4 in B is on trial now.
boot b
mkdir -p "$T/root/var/lib/helmsman"; printf 'HEALTH_TIMEOUT=1\n' > "$T/root/var/lib/helmsman/update.conf"
rm -f "$T/rebooted"
HELMSMAN_HEALTH_CHECK=false HELMSMAN_HEALTH_INTERVAL=0.2 upd health
check "health: unhealthy trial reboots after HEALTH_TIMEOUT" '[ -e "$T/rebooted" ] && grep -q "did not become healthy in 1s; going back to slot a" "$T/out"'
check "health: default is still A" '[ "$(st DEFAULT)" = a ]'
boot a; rm -f "$T/rebooted"
HELMSMAN_HEALTH_CHECK=false upd health
check "health: a normal boot checks nothing and never reboots" '[ ! -e "$T/rebooted" ] && grep -q "nothing to check" "$T/out"'
upd install "$T/www/v4.ext4" --no-reboot; boot b
# A real timeout here: with HEALTH_TIMEOUT=1 and whole-second clocks, three tries can run out.
printf 'HEALTH_TIMEOUT=30\n' > "$T/root/var/lib/helmsman/update.conf"
printf '#!/bin/sh\nn=$(cat %s/n 2>/dev/null || echo 0); echo $((n+1)) > %s/n; [ $n -ge 2 ]\n' "$T" "$T" > "$T/flaky"
HELMSMAN_HEALTH_CHECK="sh $T/flaky" HELMSMAN_HEALTH_INTERVAL=0.1 timeout 20 sh "$UPD" health > "$T/out" 2>&1
check "health: a trial that becomes healthy is marked good" '[ "$(st DEFAULT)$(st TRIAL)" = bno ] && [ ! -e "$T/rebooted" ]'
check "health: it waited for the check to pass (3 tries)" '[ "$(cat "$T/n")" = 3 ]'
printf 'HEALTH_TIMEOUT=$(reboot)\n' > "$T/root/var/lib/helmsman/update.conf"
boot b; upd install "$T/v3.ext4" --no-reboot; boot a
HELMSMAN_HEALTH_CHECK=true upd health
check "health: update.conf is read as data, not run" '[ ! -e "$T/rebooted" ] && grep -q "up to 600s" "$T/out"'

echo "$pass passed, $failed failed"
[ "$failed" -eq 0 ] && echo PASS
