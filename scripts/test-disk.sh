#!/usr/bin/env bash
# Host-side test of overlay/usr/sbin/helmsman-disk on loop devices. Needs sudo (loop devices,
# mounts), but no image and no QEMU: the "boot disk" is a small one with the image's partitions.
#  1. grow: the data partition and /var take the rest of a larger disk, once, with nothing lost;
#     GROW_DATA=no and a partition behind the data partition keep it as it is,
#  2. install: unfit disks and bad settings are refused with the disk untouched; a good one gets
#     the partitions under new ids, the OS in slot A, GRUB, and a /var with the settings only.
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

# 2. install. What this machine has on /var, and what of it must not reach another disk.
mkdir -p "$H"/{ssh,update,pki} "$T"/root/var/{lib/{kubelet/pki,containerd,dpkg,chrony},log/{helmsman,apt},tmp}
printf 'HOSTNAME=stick\nADDRESS=10.0.0.5/24\n' > "$H/machine.conf"
printf 'SERVER=https://10.0.0.1:6443\nTOKEN=a.b\nCA_HASH=sha256:0\nNODE_NAME=stick\n' > "$H/join.env"; chmod 600 "$H/join.env"
echo 'ssh-ed25519 AAAA me' > "$H/ssh/authorized_keys"
mkdir -p "$H/pods" "$H/images"; echo pod > "$H/pods/web.yaml"; echo tar > "$H/images/0123.tar"; echo x:1 > "$H/images/0123.names"
chmod 700 "$H/pods" "$H/images"; chmod 600 "$H/pods/web.yaml" "$H"/images/*
for f in lib/helmsman/ssh/dropbear_ed25519_host_key lib/helmsman/update/failed lib/helmsman/pki/ca.crt lib/kubelet/pki/key.pem lib/containerd/meta.db lib/chrony/drift log/helmsman/current log/apt/history.log tmp/x; do echo secret > "$T/root/var/$f"; done
echo status > "$T/root/var/lib/dpkg/status"

truncate -s 3G "$T/dst.img"; attach "$T/dst.img"; D=$L
mkfs.ext4 -q -L precious "$D"; mount "$D" "$T/m/d"; echo photo > "$T/m/d/photo"
refused() { # label pattern args...: exit non-zero, say why, and leave D as it was
  local label=$1 pat=$2; shift 2
  if disk install "$@"; then bad "$label (exit 0)"; elif said "$pat" && [ "$(uuid "$D" LABEL)" = precious ]; then ok "$label"; else bad "$label"; fi
}
refused "a disk in use is refused" "is in use" "$D" --yes
umount "$T/m/d"
refused "the boot disk is refused" "the disk this system runs from" "$S" --yes
refused "a partition is refused" "not a whole disk" "${S}p3" --yes
refused "something that is not a disk is refused" "not a disk" "$T/dst.img" --yes
truncate -s 1G "$T/small.img"; attach "$T/small.img"
refused "a disk that is too small is refused" "too small" "$L" --yes
truncate -s 3G "$T/4k.img"; attach "$T/4k.img" --sector-size 4096
refused "a disk with other sectors is refused" "its sectors are 4096 bytes" "$L" --yes
attach "$T/dst.img" --read-only
refused "a read-only disk is refused" "read-only" "$L" --yes
refused "a bad setting is refused before anything is written" "HOSTNAME must be" "$D" --set HOSTNAME=Bad_Name --yes
refused "without --yes or an answer nothing is written" "not confirmed" "$D"
check "it shows what the disk holds" 'said "precious"'
fallocate -l 1100M "$H/images/big.tar"
refused "a disk without room for the images kept here is refused" "with the images kept here" "$D" --yes
rm "$H/images/big.tar"
HELMSMAN_BOOT_DISK=$MBR refused "installing from an image from before UEFI support is refused" "before UEFI support" "$D" --yes
echo wrong | sh overlay/usr/sbin/helmsman-disk install "$D" >"$T/out" 2>&1
check "a wrong answer writes nothing" 'said "not confirmed" && [ "$(uuid "$D" LABEL)" = precious ]'

echo "${D##*/}" | sh overlay/usr/sbin/helmsman-disk install "$D" --set HOSTNAME=edge-7 --set GATEWAY=10.0.0.1 >"$T/out" 2>&1; rc=$?
udevadm settle 2>/dev/null
check "the disk name as the answer installs" '[ $rc = 0 ] && said "is ready"'
cp "$T/out" "$T/install.out"
start() { cat "/sys/class/block/${1##*/}/start"; }
same=1; for n in 1 2 3 14 15; do [ "$(start "${S}p$n") $(sectors "${S}p$n")" = "$(start "${D}p$n") $(sectors "${D}p$n")" ] || same=; done
check "partitions sit where they do on the boot disk, the data partition fills the disk" '[ -n "$same" ] && [ "$(sectors "${D}p4")" -gt $((2800 * 2048)) ] && sfdisk --verify "$D" >"$T/out" 2>&1'
types() { sfdisk -d "$1" | sed -n 's/.*\(type=[^,]*\),.*\(name=.*\)/\1 \2/p'; }
check "with the same types and names" '[ -n "$(types "$S")" ] && [ "$(types "$S")" = "$(types "$D")" ]'
ids() { uuid "$1" PTUUID; for n in 1 2 3 4 14 15; do uuid "${1}p$n" PART_ENTRY_UUID; done; for n in 1 2 3 4; do uuid "${1}p$n" UUID; done; }
check "every disk, partition and filesystem id is new" '[ "$(ids "$D" | wc -l)" = 11 ] && [ -z "$( { ids "$S"; ids "$D"; } | sort | uniq -d)" ]'
check "BIOS boot code, GRUB core and the EFI partition are copied" \
  'cmp -n 440 "$S" "$D" && [ "$(sum "${S}p14")" = "$(sum "${D}p14")" ] && [ "$(sum "${S}p15")" = "$(sum "${D}p15")" ]'
check "the boot disk itself did not change its slot" 'mount -o ro "${S}p1" "$T/m/b" && [ "$(grub-editenv "$T/m/b/grub/grubenv" list | grep ^slot=)" = slot=b ]; umount "$T/m/b"'
check "the new disk boots slot A, with no trial pending" 'mount -o ro "${D}p1" "$T/m/b" && [ "$(grub-editenv "$T/m/b/grub/grubenv" list | tr "\n" " ")" = "slot=a try_slot= " ]; umount "$T/m/b"'
check "slot A has the OS and fills its partition, slot B is empty" \
  'mount -o ro "${D}p2" "$T/m/a" && grep -q VERSION=test "$T/m/a/helmsman-release" && [ "$(df --output=size -m "$T/m/a" | tail -1)" -gt 50 ] && [ "$(uuid "${D}p3" LABEL)" = helmsman-root-b ]; umount "$T/m/a"'
mount "${D}p4" "$T/m/d"; N=$T/m/d/lib/helmsman
check "/var has the settings, with --set applied" '[ "$(grep -v "^#" "$N/machine.conf" | tr "\n" " ")" = "HOSTNAME=edge-7 ADDRESS=10.0.0.5/24 GATEWAY=10.0.0.1 " ] && [ -s "$N/ssh/authorized_keys" ]'
check "join.env is copied, private, without the old node name" 'grep -q ^TOKEN=a.b "$N/join.env" && ! grep -q NODE_NAME "$N/join.env" && [ "$(stat -c %a "$N/join.env")" = 600 ]'
check "the node's pods and kept images are copied, private" '[ "$(cat "$N/pods/web.yaml" "$N/images/0123.tar" "$N/images/0123.names" | tr "\n" " ")" = "pod tar x:1 " ] && [ "$(stat -c %a "$N/pods" "$N/images" "$N/pods/web.yaml" "$N/images/0123.tar" | tr "\n" " ")" = "700 700 600 600 " ]'
check "keys, certificates, other images and logs are not" '! grep -rq secret "$T/m/d" && [ -d "$T/m/d/log/apt" ] && [ -s "$T/m/d/lib/dpkg/status" ]'
check "this machine's own settings are as they were" 'grep -q ^HOSTNAME=stick "$H/machine.conf" && grep -q NODE_NAME "$H/join.env"'
umount "$T/m/d"
check "data still names the boot disk's partition, not the new one" 'disk data && [ "$(cat "$T/out")" = "${S}p4" ]'
check "installing again over it works" 'disk install "$D" --yes && said "is ready"'
check "nothing is left mounted or in /run" '! grep -q "^$D" /proc/mounts && [ -z "$(ls -d "$T"/root/run/helmsman-disk.* 2>/dev/null)" ]'

echo "$pass passed, $failed failed"
[ $failed -eq 0 ] && echo PASS || { echo "--- install output"; cat "$T/install.out"; exit 1; }
