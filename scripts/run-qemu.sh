#!/usr/bin/env bash
# Boot build/helmsman.img (or $IMG) in QEMU on the serial console (no KVM: TCG, slow).
# NETDEV_OPTS adds user-network options, e.g. NETDEV_OPTS=hostfwd=tcp:127.0.0.1:2222-:22 for SSH.
# WATCHDOG_DEVICE is the emulated hardware watchdog (default i6300esb, which resets the VM
# when it fires, like a real board); WATCHDOG_DEVICE= boots without one (softdog is used).
# FIRMWARE=uefi boots through UEFI (OVMF) instead of BIOS; its settings last as long as the VM.
# DISK=nvme|usb attaches the image as an NVMe disk or a USB stick instead of a virtio disk, and
# NIC picks the network card (virtio-net-pci; e1000e is one the generic kernel drives). MEM is in MiB.
cd "$(dirname "$0")/.."
IMG=${IMG:-build/helmsman.img}
WATCHDOG_DEVICE=${WATCHDOG_DEVICE-i6300esb}
wdt=()
[ -z "$WATCHDOG_DEVICE" ] || wdt=(-device "$WATCHDOG_DEVICE" -action watchdog=reset)
fw=()
case ${FIRMWARE:-bios} in
  bios) ;;
  uefi)
    OVMF=${OVMF:-/usr/share/OVMF/OVMF_CODE_4M.fd}
    [ -r "$OVMF" ] || { echo "no UEFI firmware at $OVMF: run scripts/setup-host.sh" >&2; exit 1; }
    # snapshot=on: writes to the settings go to a temporary file
    fw=(-drive if=pflash,unit=0,format=raw,readonly=on,file="$OVMF"
        -drive if=pflash,unit=1,format=raw,snapshot=on,file="${OVMF/CODE/VARS}") ;;
  *) echo "FIRMWARE must be bios or uefi" >&2; exit 1 ;;
esac
case ${DISK:-virtio} in
  virtio) disk=(-drive file="$IMG",format=raw,if=virtio) ;;
  nvme) disk=(-drive file="$IMG",format=raw,if=none,id=d0 -device nvme,drive=d0,serial=helmsman,bootindex=0) ;;
  usb) disk=(-drive file="$IMG",format=raw,if=none,id=d0 -device qemu-xhci -device usb-storage,drive=d0,bootindex=0) ;;
  *) echo "DISK must be virtio, nvme or usb" >&2; exit 1 ;;
esac
exec qemu-system-x86_64 -machine accel=tcg -cpu max -m "${MEM:-1024}" -smp 2 -nographic \
  "${fw[@]}" "${disk[@]}" \
  -netdev user,id=n0${NETDEV_OPTS:+,$NETDEV_OPTS} -device "${NIC:-virtio-net-pci}",netdev=n0 "${wdt[@]}" "$@"
