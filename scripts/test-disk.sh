#!/usr/bin/env bash
# Host-side test of overlay/usr/sbin/helmsman-disk on loop devices. Needs sudo (loop devices,
# mounts), but no image and no QEMU: the "boot disk" is a small one with the image's partitions.
#  1. grow: the data partition and /var take the rest of a larger disk, once, with nothing lost;
#     GROW_DATA=no and a partition behind the data partition keep it as it is.
set -uo pipefail
cd "$(dirname "$0")/.."
export PATH="$PATH:/usr/sbin:/sbin"
[ "$(id -u)" = 0 ] || exec sudo "$0" "$@"
T=$(mktemp -d); LOOPS=()
cleanup() {
  for m in "$T"/m/*; do umount "$m" 2>/dev/null; done
  for l in "${LOOPS[@]}"; do losetup -d "$l"; done
  rm -rf "$T"
}
trap cleanup EXIT
mkdir -p "$T"/m/{var,a,b,d}
export HELMSMAN_ROOT=$T/root HELMSMAN_CONFIG="sh $PWD/overlay/usr/sbin/helmsman-config"
H=$T/root/var/lib/helmsman

pass=0; failed=0
ok()  { echo "ok: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; [ ! -s "$T/out" ] || sed 's/^/  | /' "$T/out"; failed=$((failed+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
disk() { sh overlay/usr/sbin/helmsman-disk "$@" >"$T/out" 2>&1 </dev/null; }
said() { grep -q -e "$1" "$T/out"; }
attach() { # FILE [losetup options]: sets L
  L=$(losetup --find --show --partscan "${@:2}" "$1") || exit 1
  LOOPS+=("$L"); udevadm settle 2>/dev/null
}
uuid() { blkid -p -s "$2" -o value "$1"; }
sectors() { cat "/sys/class/block/${1##*/}/size"; }
sum() { sha256sum < "$1"; }

# The boot disk: the image's partition numbers and order, with small slots.
I=$T/src.img; truncate -s 400M "$I"
sfdisk -q "$I" <<P
label: gpt
first-lba: 2048
${I}14 : start=1MiB, size=1MiB, type=21686148-6449-6E6F-744E-656564454649, name="bios"
${I}15 : start=2MiB, size=40MiB, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="helmsman-esp"
${I}1 : start=42MiB, size=16MiB, type=L, name="helmsman-boot"
${I}2 : start=58MiB, size=64MiB, type=L, name="helmsman-root-a"
${I}3 : start=122MiB, size=64MiB, type=L, name="helmsman-root-b"
${I}4 : start=186MiB, type=L, name="helmsman-data"
P
dd if=/dev/urandom of="$I" bs=440 count=1 conv=notrunc status=none
attach "$I"; S=$L
dd if=/dev/urandom of="${S}p14" bs=64k count=1 status=none
mkfs.vfat -F 32 "${S}p15" >/dev/null; mkfs.ext2 -q -L helmsman-boot "${S}p1"
# The OS filesystem is smaller than its slot, as after an update that failed to grow it.
mkfs.ext4 -q -L helmsman-root-a "${S}p2" 40M; mkfs.ext4 -q "${S}p3"; mkfs.ext4 -q -L helmsman-data "${S}p4"
mount "${S}p2" "$T/m/a"; echo VERSION=test > "$T/m/a/helmsman-release"; umount "$T/m/a"
mount "${S}p1" "$T/m/b"; mkdir "$T/m/b/grub"; grub-editenv "$T/m/b/grub/grubenv" create
grub-editenv "$T/m/b/grub/grubenv" set slot=b try_slot=a; umount "$T/m/b"
export HELMSMAN_BOOT_DISK=$S

# 1. grow. The disk gets larger, as when an image is written to a real one.
mount "${S}p4" "$T/m/var"; echo kept > "$T/m/var/token"
check "nothing to grow into: no change" 'disk grow && [ ! -s "$T/out" ]'
truncate -s 1200M "$I"; losetup -c "$S"
before=$(sectors "${S}p4"); id=$(uuid "$S" PTUUID)
mkdir -p "$H"; echo GROW_DATA=no > "$H/machine.conf"
check "GROW_DATA=no leaves the disk alone" 'disk grow && [ "$(sectors "${S}p4")" = "$before" ]'
rm "$H/machine.conf"
check "status shows the unused space" 'disk status && said "^UNUSED=79[0-9] MiB$\|^UNUSED=800 MiB$"'
check "the data partition grows to the end of the disk" 'disk grow && said "extended by" && [ "$(sectors "${S}p4")" -gt $((1000 * 2048)) ]'
check "/var grew with it, while mounted" '[ "$(df --output=size -m "$T/m/var" | tail -1)" -gt 900 ]'
check "its files are still there" '[ "$(cat "$T/m/var/token")" = kept ]'
check "the disk and partition ids did not change, and the table is valid" '[ "$(uuid "$S" PTUUID)" = "$id" ] && sfdisk --verify "$S" >"$T/out" 2>&1 && ! said "not on the end"'
check "a second run changes nothing" 'disk grow && [ ! -s "$T/out" ]'
umount "$T/m/var"
check "refused while /var is not mounted" '! disk grow && said "not mounted"'
check "data names the boot disk's partition" 'disk data && [ "$(cat "$T/out")" = "${S}p4" ]'

# A grown partition whose filesystem was not (a power cut in between), and one with a neighbour.
truncate -s 600M "$T/half.img"
sfdisk -q "$T/half.img" <<<'label: gpt
start=1MiB, size=1MiB
start=2MiB, size=1MiB
start=3MiB, size=1MiB
start=4MiB, size=300MiB
start=400MiB, size=1MiB'
attach "$T/half.img"; HALF=$L
mkfs.ext4 -q -L helmsman-data "${HALF}p4" 100M; mount "${HALF}p4" "$T/m/d"
check "a filesystem left behind is grown; a partition behind it stays" \
  'HELMSMAN_BOOT_DISK=$HALF disk grow && ! said extended && said "/var grew" && [ "$(sectors "${HALF}p4")" = $((300 * 2048)) ]'
umount "$T/m/d"

# The MBR images from before UEFI support grow too.
truncate -s 700M "$T/mbr.img"
sfdisk -q "$T/mbr.img" <<<'label: dos
start=1MiB, size=1MiB
start=2MiB, size=1MiB
start=3MiB, size=1MiB
start=4MiB, size=100MiB'
attach "$T/mbr.img"; MBR=$L
mkfs.ext4 -q -L helmsman-data "${MBR}p4"; mount "${MBR}p4" "$T/m/d"
check "an MBR disk grows as well" 'HELMSMAN_BOOT_DISK=$MBR disk grow && [ "$(df --output=size -m "$T/m/d" | tail -1)" -gt 550 ]'
umount "$T/m/d"

echo "$pass passed, $failed failed"
[ $failed -eq 0 ] && echo PASS || exit 1
