#!/usr/bin/env bash
# Acceptance for physical machines: UEFI firmware, a USB stick, an NVMe disk and an Intel NIC, on
# an image with the generic kernel:
#   OUT=build/metal KERNEL=generic scripts/build-rootfs.sh && OUT=build/metal scripts/make-image.sh
#  1. the stick boots through UEFI, its /var fills the stick, the NIC gets an address,
#  2. helmsman-disk install puts the running OS on the NVMe disk, with a host name of its own,
#  3. the disk boots through UEFI with the stick still plugged in, and uses its own root and /var,
#  4. the disk boots through BIOS too, without the stick.
# TIMEOUT is per phase (seconds). The image itself is not changed.
cd "$(dirname "$0")/.."
TIMEOUT=${TIMEOUT:-600}
OUT=${OUT:-build/metal}
LOG=build/install-boot.log
T=build/install-test
fail() { echo "FAIL: $1"; tail -25 "$LOG"; exit 1; }
[ -s "$OUT/helmsman.img" ] || { echo "no $OUT/helmsman.img: see the top of $0"; exit 1; }
rm -rf "$T"; mkdir -p "$T"; : > "$LOG"; mkfifo "$T/stdin"
QPID=
trap 'kill $QPID 2>/dev/null; rm -rf "$T"' EXIT
cp --sparse=always "$OUT/helmsman.img" "$T/stick.img"; truncate -s 6G "$T/stick.img"
truncate -s 8G "$T/disk.img"
export MEM=2048 NIC=e1000e

boot() { # firmware disk-kind image [qemu options]: start a VM with a fresh log section
  : > "$LOG"
  FIRMWARE=$1 DISK=$2 IMG=$3 scripts/run-qemu.sh "${@:4}" < "$T/stdin" >> "$LOG" 2>&1 &
  QPID=$!; exec 3> "$T/stdin"
}
wait_for() { # pattern, label
  for ((i=0; i<TIMEOUT; i+=2)); do
    grep -aq -e "$1" "$LOG" && { echo "ok: $2 (~${i}s)"; return; }
    kill -0 $QPID 2>/dev/null || fail "qemu exited waiting for: $2"
    sleep 2
  done
  fail "timeout waiting for: $2"
}
off() {
  echo poweroff >&3
  for ((i=0; i<TIMEOUT; i+=2)); do
    kill -0 $QPID 2>/dev/null || { echo "ok: $1 powers off (~${i}s)"; return; }
    sleep 2
  done
  fail "qemu still running after poweroff"
}
# One line of state. (Result markers are built with $(...) so the tty echo cannot match.)
probe() { echo "echo $1_\$([ -d /sys/firmware/efi ] && echo uefi || echo bios)_ROOT=\$(awk '\$2==\"/\"{d=\$1} END{print d}' /proc/mounts)_VAR=\$(awk '\$2==\"/var\"{print \$1}' /proc/mounts)_\$(hostname)_" >&3; }
healthy() { # marker label
  echo "echo $1_\$(for i in \$(seq 200); do busybox wget -qO- http://127.0.0.1:10248/healthz 2>/dev/null | grep -q ok && { echo healthy; exit; }; sleep 2; done)" >&3
  wait_for "$1_healthy" "$2"
}

# 1. The stick.
boot uefi usb "$T/stick.img" -drive file="$T/disk.img",format=raw,if=none,id=d1 -device nvme,drive=d1,serial=internal
wait_for 'root@helmsman' "the stick boots to a shell prompt"
probe S1
wait_for 'S1_uefi_ROOT=/dev/sda2_VAR=/dev/sda4_helmsman_' "through UEFI, from USB"
echo 'echo S2_$(df --output=size -m /var | tail -1 | awk "{print (\$1 > 3000)}")_$(helmsman-disk status | grep ^UNUSED=)_' >&3
wait_for 'S2_1_UNUSED=0 MiB_' "/var fills the stick"
echo 'echo S3_$(for i in $(seq 60); do ip -4 addr show scope global | grep -q "inet 10.0.2" && { echo addr; exit; }; sleep 2; done)_$(basename $(readlink /sys/class/net/e*/device/driver))_' >&3
wait_for 'S3_addr_e1000e_' "the Intel NIC has an address"
echo 'echo S4_$(s6-svstat -u /run/service/getty-tty1)_$(ls -l /proc/[0-9]*/fd/0 2>/dev/null | grep -q "/dev/tty1$" && echo open)_' >&3
wait_for 'S4_true_open_' "a login on the attached screen"
echo 'helmsman-disk list | sed "s/^/LIST: /"' >&3
wait_for 'LIST: /dev/nvme0n1  8.0 GiB .* ok' "list offers the NVMe disk"
wait_for 'LIST: /dev/sda .* the disk this system runs from' "and not the stick"

# 2. Install.
echo 'helmsman-disk install /dev/nvme0n1 --set HOSTNAME=edge-7 --yes; echo I1_$?_' >&3
wait_for 'I1_0_' "installed on /dev/nvme0n1"
grep -aq '/dev/nvme0n1 is ready' "$LOG" || fail "install did not say that the disk is ready"
off "the stick"

# 3. The disk, with the stick still there: same labels on both, but other ids.
boot uefi nvme "$T/disk.img" -drive file="$T/stick.img",format=raw,if=none,id=u1 -device qemu-xhci -device usb-storage,drive=u1
wait_for 'root@edge-7' "the disk boots to a shell prompt, as edge-7"
probe D1
wait_for 'D1_uefi_ROOT=/dev/nvme0n1p2_VAR=/dev/nvme0n1p4_edge-7_' "through UEFI, with its own root and /var next to the stick"
echo 'echo D2_$(helmsman-update status | grep -E "^(BOOTED|DEFAULT|SLOT_B)=" | cut -d" " -f1 | tr "\n" _)$(helmsman-disk status | grep ^UNUSED=)_' >&3
wait_for 'D2_BOOTED=a_DEFAULT=a_SLOT_B=empty_UNUSED=0 MiB_' "helmsman-update finds its slots, and the disk is in full use"
healthy D3 "kubelet healthy"
off "the disk"

# 4. BIOS, alone.
boot bios nvme "$T/disk.img"
wait_for 'root@edge-7' "the disk boots to a shell prompt again"
probe B1
wait_for 'B1_bios_ROOT=/dev/nvme0n1p2_VAR=/dev/nvme0n1p4_edge-7_' "through BIOS, without the stick"
healthy B2 "kubelet healthy"
off "the disk"
echo PASS
