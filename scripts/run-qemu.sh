#!/usr/bin/env bash
# Boot build/helmsman.img (or $IMG) in QEMU on the serial console (no KVM: TCG, slow).
# NETDEV_OPTS adds user-network options, e.g. NETDEV_OPTS=hostfwd=tcp:127.0.0.1:2222-:22 for SSH.
# WATCHDOG_DEVICE is the emulated hardware watchdog (default i6300esb, which resets the VM
# when it fires, like a real board); WATCHDOG_DEVICE= boots without one (softdog is used).
cd "$(dirname "$0")/.."
IMG=${IMG:-build/helmsman.img}
WATCHDOG_DEVICE=${WATCHDOG_DEVICE-i6300esb}
wdt=()
[ -z "$WATCHDOG_DEVICE" ] || wdt=(-device "$WATCHDOG_DEVICE" -action watchdog=reset)
exec qemu-system-x86_64 -machine accel=tcg -cpu max -m 1024 -smp 2 -nographic \
  -drive file="$IMG",format=raw,if=virtio \
  -netdev user,id=n0${NETDEV_OPTS:+,$NETDEV_OPTS} -device virtio-net-pci,netdev=n0 "${wdt[@]}" "$@"
