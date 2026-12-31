#!/usr/bin/env bash
# Pack build/rootfs into a raw GPT disk image that boots on BIOS and UEFI: build/helmsman.img
# Layout (A/B, see helmsman-update). The numbers of p1 to p4 are also those of the MBR images
# that came before, so an OS update boots on either kind of disk:
#   p14 bios            GRUB's core image, for BIOS
#   p15 helmsman-esp    EFI system partition: GRUB for UEFI, which goes on to p1
#   p1 helmsman-boot    GRUB and its environment block (which slot to boot)
#   p2 helmsman-root-a  the OS, slot A, mounted read-only
#   p3 helmsman-root-b  the OS, slot B, empty until the first update
#   p4 helmsman-data    /var, read-write; last on the disk, so it can grow (helmsman-disk)
# It also writes the update payload: build/helmsman-root.ext4 (+ .sha256), the slot A
# filesystem shrunk to fit, which `helmsman-update install` writes into the other slot.
# With UPDATE_SIGN_KEY it is signed too (+ .sig). build/latest is the update channel file
# that names this payload: publish it last, next to the payload, for nodes that follow it
# (UPDATE_CHANNEL in helmsman-config; see helmsman-update auto).
set -euo pipefail
export PATH="$PATH:/usr/sbin:/sbin"
cd "$(dirname "$0")/.."

OUT=${OUT:-build}               # the build directory, as for build-rootfs.sh
ROOTFS=$OUT/rootfs
IMG=$OUT/helmsman.img
PAYLOAD=$OUT/helmsman-root.ext4
SIZE=${SIZE:-4G}
BOOT_MIB=${BOOT_MIB:-64}
SLOT_MIB=${SLOT_MIB:-1280}      # each root slot; the rest of the image goes to the data partition
VERSION=${HELMSMAN_VERSION:-$(date -u +%Y%m%d)-$(git rev-parse --short HEAD 2>/dev/null || echo local)}
ESP_MIB=40                      # the smallest round size mkfs.vfat takes for FAT32
MNT=$OUT/mnt
# Optional: a join.env (SERVER, TOKEN, CA_HASH, ...; see helmsman-join) seeded onto the data
# partition, so every machine booted from this image joins the cluster on its first boot.
JOIN_ENV=${JOIN_ENV:-}
# Optional: a machine.conf (HOSTNAME, ADDRESS, NTP, NODE_LABELS, ...; see helmsman-config)
# seeded onto the data partition. Checked here so a typo fails the build, not the boot.
MACHINE_CONF=${MACHINE_CONF:-}
# Optional: an authorized_keys file (public keys only; see helmsman-config ssh-key) seeded onto
# the data partition, so SSH key logins work from the first boot.
AUTHORIZED_KEYS=${AUTHORIZED_KEYS:-}
# Optional: a registries.conf (mirrors, private CAs, logins; see helmsman-registry) seeded onto the
# data partition, so even the first image is pulled through them. Prepare one with
#   HELMSMAN_REGISTRIES=registries.conf sh overlay/usr/sbin/helmsman-registry mirror docker.io https://...
REGISTRIES=${REGISTRIES:-}
# Optional: pods that every machine from this image runs, joined to a cluster or not (helmsman-pod):
# one manifest, or a directory of *.yaml, *.yml and *.json files with one pod each.
PODS=${PODS:-}
# Optional: container images that every machine from this image has from the first boot, without a
# registry (helmsman-image): one archive as `docker save` writes it, or a directory of *.tar,
# *.tar.gz and *.tgz files. They go on the data partition: raise SIZE if they do not fit.
IMAGES=${IMAGES:-}
# Optional: update keys (Ed25519 public keys from scripts/sign-update.sh keygen; one file, or
# a directory of *.pub) baked into the read-only root. An image with keys only installs
# updates signed by one of them, and so does every update made from it.
UPDATE_KEYS=${UPDATE_KEYS:-}
# Optional: the private key that signs this build's update payload (build/helmsman-root.ext4.sig).
UPDATE_SIGN_KEY=${UPDATE_SIGN_KEY:-}

[ -d "$ROOTFS" ] || { echo "run scripts/build-rootfs.sh first" >&2; exit 1; }
if [ -n "$JOIN_ENV" ]; then
  for k in SERVER TOKEN CA_HASH; do
    grep -q "^$k=" "$JOIN_ENV" || { echo "JOIN_ENV $JOIN_ENV has no $k=" >&2; exit 1; }
  done
  grep -q '^NODE_NAME=' "$JOIN_ENV" && echo "note: NODE_NAME in $JOIN_ENV gives every machine from this image the same node name" >&2
fi
if [ -n "$MACHINE_CONF" ]; then
  sh overlay/usr/sbin/helmsman-config check "$MACHINE_CONF" || exit 1
  grep -q '^[[:space:]]*\(HOSTNAME\|ADDRESS\)=' "$MACHINE_CONF" \
    && echo "note: HOSTNAME/ADDRESS in $MACHINE_CONF are the same on every machine from this image" >&2
fi
if [ -n "$AUTHORIZED_KEYS" ]; then
  sh overlay/usr/sbin/helmsman-config ssh-key check "$AUTHORIZED_KEYS" || exit 1
fi
if [ -n "$REGISTRIES" ]; then
  sh overlay/usr/sbin/helmsman-registry check "$REGISTRIES" || exit 1
fi
pods=()
if [ -n "$PODS" ]; then
  if [ -d "$PODS" ]; then
    for f in "$PODS"/*.yaml "$PODS"/*.yml "$PODS"/*.json; do [ ! -f "$f" ] || pods+=("$f"); done
  else pods=("$PODS"); fi
  [ ${#pods[@]} -gt 0 ] || { echo "PODS: no .yaml, .yml or .json file in $PODS" >&2; exit 1; }
  sh overlay/usr/sbin/helmsman-pod check "${pods[@]}" || exit 1
fi
images=()
if [ -n "$IMAGES" ]; then
  if [ -d "$IMAGES" ]; then
    for f in "$IMAGES"/*.tar "$IMAGES"/*.tar.gz "$IMAGES"/*.tgz; do [ ! -f "$f" ] || images+=("$f"); done
  else images=("$IMAGES"); fi
  [ ${#images[@]} -gt 0 ] || { echo "IMAGES: no .tar, .tar.gz or .tgz file in $IMAGES" >&2; exit 1; }
  sh overlay/usr/sbin/helmsman-image check "${images[@]}" || exit 1
fi
update_keys=()
if [ -n "$UPDATE_KEYS" ]; then
  if [ -d "$UPDATE_KEYS" ]; then update_keys=("$UPDATE_KEYS"/*.pub); else update_keys=("$UPDATE_KEYS"); fi
  for k in "${update_keys[@]}"; do
    [ -f "$k" ] || { echo "UPDATE_KEYS: no such key: $k" >&2; exit 1; }
    # A private key must never reach an image: only the public half belongs on a node.
    grep -q 'PRIVATE KEY' "$k" && { echo "UPDATE_KEYS: $k is a private key; give its .pub" >&2; exit 1; }
    openssl pkey -pubin -in "$k" -noout -text 2>/dev/null | grep -q '^ED25519 Public-Key' \
      || { echo "UPDATE_KEYS: $k is not an Ed25519 public key (scripts/sign-update.sh keygen)" >&2; exit 1; }
  done
fi
if [ -n "$UPDATE_SIGN_KEY" ]; then
  sign_id=$(scripts/sign-update.sh keyid "$UPDATE_SIGN_KEY") || exit 1
  openssl pkey -in "$UPDATE_SIGN_KEY" -noout 2>/dev/null || { echo "UPDATE_SIGN_KEY: $UPDATE_SIGN_KEY is not a private key" >&2; exit 1; }
  [ ${#update_keys[@]} -gt 0 ] || echo "note: UPDATE_SIGN_KEY without UPDATE_KEYS: the payload is signed, but this image itself installs unsigned updates" >&2
fi
LOOP=
cleanup() {
  set +e
  for m in mnt/efi dev/pts dev proc sys var mnt; do sudo umount "$MNT/$m" 2>/dev/null; done
  sudo umount "$MNT" 2>/dev/null
  [ -n "$LOOP" ] && sudo losetup -d "$LOOP"
}
trap cleanup EXIT

rm -f "$IMG" "$PAYLOAD" "$PAYLOAD.sha256" "$PAYLOAD.sig" "$OUT/latest"; truncate -s "$SIZE" "$IMG"
sfdisk -q "$IMG" <<T
label: gpt
first-lba: 2048
${IMG}14 : start=1MiB, size=1MiB, type=21686148-6449-6E6F-744E-656564454649, name="bios"
${IMG}15 : start=2MiB, size=${ESP_MIB}MiB, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="helmsman-esp"
${IMG}1 : start=$((2 + ESP_MIB))MiB, size=${BOOT_MIB}MiB, type=L, name="helmsman-boot"
${IMG}2 : start=$((2 + ESP_MIB + BOOT_MIB))MiB, size=${SLOT_MIB}MiB, type=L, name="helmsman-root-a"
${IMG}3 : start=$((2 + ESP_MIB + BOOT_MIB + SLOT_MIB))MiB, size=${SLOT_MIB}MiB, type=L, name="helmsman-root-b"
${IMG}4 : start=$((2 + ESP_MIB + BOOT_MIB + 2 * SLOT_MIB))MiB, type=L, name="helmsman-data"
T
LOOP=$(sudo losetup --find --show --partscan "$IMG")
sudo udevadm settle 2>/dev/null || true   # the partition nodes come from udev: mkfs must not race them
# GRUB rewrites its environment block in place, which it can do on plain ext2.
sudo mkfs.ext2 -q -L helmsman-boot "${LOOP}p1"
sudo mkfs.ext4 -q -L helmsman-root-a "${LOOP}p2"
sudo mkfs.ext4 -q -L helmsman-root-b "${LOOP}p3"
sudo mkfs.ext4 -q -L helmsman-data "${LOOP}p4"
sudo mkfs.vfat -F 32 -n HELMSMANESP "${LOOP}p15" >/dev/null
# The image's /var is seeded onto the data partition; the root keeps an empty mount point.
mkdir -p "$MNT"; sudo mount "${LOOP}p2" "$MNT"
sudo mkdir "$MNT/var"; sudo mount "${LOOP}p4" "$MNT/var"
sudo cp -a "$ROOTFS"/. "$MNT"/
sudo tee "$MNT/etc/fstab" >/dev/null <<F
# / is slot A or B, picked by the boot loader (see helmsman-update), and stays read-only.
LABEL=helmsman-data /var ext4 rw,errors=remount-ro 0 2
F
sudo tee "$MNT/etc/helmsman-release" >/dev/null <<R
NAME=Helmsman
VERSION=$VERSION
BUILD_DATE=$(date -u +%Y-%m-%dT%H:%M:%SZ)
R
# The update keys are this build's alone: none from an earlier build's rootfs, none unasked for.
sudo install -d -m 0755 -o 0 -g 0 "$MNT/etc/helmsman/update-keys"
sudo find "$MNT/etc/helmsman/update-keys" -name '*.pub' -delete
key_ids=
for k in "${update_keys[@]}"; do
  name=$(basename "$k" .pub); name=${name%.key}
  sudo install -m 0644 -o 0 -g 0 "$k" "$MNT/etc/helmsman/update-keys/$name.pub"
  key_ids="$key_ids $(scripts/sign-update.sh keyid "$k")"
done
[ -z "$key_ids" ] || echo "update keys:$key_ids: this image only installs updates signed by one of them"
# What a factory reset puts back (helmsman-reset): /var as built, before this image's own settings.
sudo install -d -m 0755 -o 0 -g 0 "$MNT/usr/lib/helmsman"
sudo tar -C "$ROOTFS/var" --numeric-owner -czf "$MNT/usr/lib/helmsman/var.tar.gz" .
if [ -n "$JOIN_ENV" ]; then
  sudo install -d -m 0755 "$MNT/var/lib/helmsman"
  sudo install -m 0600 -o 0 -g 0 "$JOIN_ENV" "$MNT/var/lib/helmsman/join.env"
  echo "seeded join.env: the node joins $(sed -n 's/^SERVER=//p' "$JOIN_ENV") on first boot"
fi
if [ -n "$MACHINE_CONF" ]; then
  sudo install -d -m 0755 "$MNT/var/lib/helmsman"
  sudo install -m 0644 -o 0 -g 0 "$MACHINE_CONF" "$MNT/var/lib/helmsman/machine.conf"
  echo "seeded machine.conf: $(grep -cE '^[A-Z_]+=' "$MACHINE_CONF") setting(s)"
fi
if [ -n "$AUTHORIZED_KEYS" ]; then
  sudo install -d -m 0700 -o 0 -g 0 "$MNT/var/lib/helmsman/ssh"
  tr -d '\r' < "$AUTHORIZED_KEYS" | grep -Ev '^[[:space:]]*(#|$)' \
    | sudo install -m 0600 -o 0 -g 0 /dev/stdin "$MNT/var/lib/helmsman/ssh/authorized_keys"
  echo "seeded authorized_keys: $(sudo cat "$MNT/var/lib/helmsman/ssh/authorized_keys" | wc -l) key(s) for SSH"
fi
if [ -n "$REGISTRIES" ]; then # 0600: it may hold passwords
  sudo install -d -m 0755 "$MNT/var/lib/helmsman"
  sudo install -m 0600 -o 0 -g 0 "$REGISTRIES" "$MNT/var/lib/helmsman/registries.conf"
  echo "seeded registries.conf: $(grep -cE '^[[:space:]]*(mirror|ca|login)[[:space:]]' "$REGISTRIES") registry setting(s)"
fi
if [ ${#pods[@]} -gt 0 ]; then # 0600: a manifest may hold passwords
  sudo env HELMSMAN_ROOT="$MNT" sh overlay/usr/sbin/helmsman-pod add "${pods[@]}" >/dev/null 2>&1 \
    || { echo "PODS: cannot put the pods on the data partition" >&2; exit 1; }
  echo "seeded pods: ${#pods[@]} manifest(s), run on every machine from this image"
fi
if [ ${#images[@]} -gt 0 ]; then
  sudo env HELMSMAN_ROOT="$MNT" sh overlay/usr/sbin/helmsman-image add "${images[@]}" >/dev/null \
    || { echo "IMAGES: cannot put the images on the data partition ($(df -Ph "$MNT/var" | awk 'NR == 2 { print $4 }') free; SIZE=$SIZE makes the whole image)" >&2; exit 1; }
  echo "seeded images: ${#images[@]} archive(s), loaded on the first boot"
  if [ ${#pods[@]} -gt 0 ] && ! missing=$(sudo env HELMSMAN_ROOT="$MNT" sh overlay/usr/sbin/helmsman-image missing); then
    echo "note: not in IMAGES, so these still come from a registry:" >&2
    printf '%s\n' "$missing" | sed 's/^/  /' >&2
  fi
fi

sudo mount --bind /dev "$MNT/dev"; sudo mount -t devpts devpts "$MNT/dev/pts"
sudo mount -t proc proc "$MNT/proc"; sudo mount -t sysfs sys "$MNT/sys"
sudo chroot "$MNT" env DEBIAN_FRONTEND=noninteractive sh -c 'apt-get update -qq && apt-get install -y -qq --no-install-recommends grub-pc grub-efi-amd64-bin >/dev/null'
# GRUB lives on the boot partition, not in a slot: one boot loader picks between both slots.
sudo mount "${LOOP}p1" "$MNT/mnt"
sudo chroot "$MNT" grub-install --target=i386-pc --boot-directory=/mnt \
  --modules="part_gpt ext2 regexp loadenv test" "$LOOP"
# UEFI: one file at the path firmware looks for on any disk, so no boot entry is needed. It holds
# every module it uses, and takes its menu and environment from p1 of the disk it was loaded from.
sudo tee "$MNT/tmp/efi.cfg" >/dev/null <<'G'
regexp --set=1:disk '^([^,]+),' "$root"
set root=$disk,gpt1
set prefix=($root)/grub
G
sudo mkdir -p "$MNT/mnt/efi"; sudo mount "${LOOP}p15" "$MNT/mnt/efi"
sudo mkdir -p "$MNT/mnt/efi/EFI/BOOT"
sudo chroot "$MNT" grub-mkimage -O x86_64-efi -o /mnt/efi/EFI/BOOT/BOOTX64.EFI -p /grub -c /tmp/efi.cfg \
  part_gpt ext2 fat regexp loadenv test probe normal linux serial terminal echo minicmd ls cat configfile all_video
sudo umount "$MNT/mnt/efi"; sudo rmdir "$MNT/mnt/efi"; sudo rm "$MNT/tmp/efi.cfg"
sudo chroot "$MNT" env DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq grub-efi-amd64-bin >/dev/null
sudo tee "$MNT/mnt/grub/grub.cfg" >/dev/null <<G
# Helmsman A/B boot. Written by make-image.sh; helmsman-update only edits grubenv:
#   slot=a|b      the slot that boots by default (the last one marked good)
#   try_slot=a|b  boot this slot once; cleared before booting it, so a trial that never
#                 gets marked good (panic, hang + reset, failed health check) falls back.
if serial --speed=115200; then   # not every machine has a serial port
  terminal_input serial console
  terminal_output serial console
fi
set timeout=1
load_env
if [ "\$slot" != "b" ]; then set slot=a; fi
set boot_slot=\$slot
if [ "\$try_slot" = "a" ]; then set boot_slot=a; fi
if [ "\$try_slot" = "b" ]; then set boot_slot=b; fi
if [ -n "\$try_slot" ]; then
  set try_slot=
  save_env try_slot
fi
set default=\$boot_slot
set disk=hd0
regexp --set=1:disk '^([^,]+),' "\$root"
# The kernel finds its root by partition id, read here from the disk GRUB booted from: the same
# files work on every disk (helmsman-disk install), and updates never depend on labels.
probe --set=root_a --part-uuid (\$disk,gpt2)
probe --set=root_b --part-uuid (\$disk,gpt3)
menuentry 'Helmsman (slot A)' --id a {
  linux (\$disk,gpt2)/vmlinuz root=PARTUUID=\$root_a ro helmsman.slot=a panic=10 quiet console=ttyS0,115200n8 console=tty0
  initrd (\$disk,gpt2)/initrd.img
}
menuentry 'Helmsman (slot B)' --id b {
  linux (\$disk,gpt3)/vmlinuz root=PARTUUID=\$root_b ro helmsman.slot=b panic=10 quiet console=ttyS0,115200n8 console=tty0
  initrd (\$disk,gpt3)/initrd.img
}
G
sudo chroot "$MNT" grub-editenv /mnt/grub/grubenv create
sudo chroot "$MNT" grub-editenv /mnt/grub/grubenv set slot=a
sudo umount "$MNT/mnt"
sudo chroot "$MNT" apt-get clean
sudo rm -rf "$MNT"/var/lib/apt/lists/*
# Last, now that nothing in the chroot needs DNS: resolv.conf lives in /run (dhclient-script follows the symlink).
sudo ln -sfn /run/resolv.conf "$MNT/etc/resolv.conf"
# /etc/hosts names this machine, whose HOSTNAME comes from /var: helmsman-config writes /run/hosts at boot.
sudo ln -sfn /run/hosts "$MNT/etc/hosts"

# Update payload: slot A as it is now (its /var is an empty mount point), shrunk to fit.
for m in dev/pts dev proc sys var; do sudo umount "$MNT/$m"; done
sudo umount "$MNT"
sudo dd if="${LOOP}p2" of="$PAYLOAD" bs=4M conv=sparse status=none
sudo chown "$(id -u):$(id -g)" "$PAYLOAD"
e2fsck -fy "$PAYLOAD" >/dev/null || [ $? -le 1 ]
resize2fs -M "$PAYLOAD" 2>/dev/null
e2label "$PAYLOAD" helmsman-root
tune2fs -U random "$PAYLOAD" >/dev/null   # never share a UUID with slot A
(cd "$OUT" && sha256sum "${PAYLOAD##*/}" > "${PAYLOAD##*/}.sha256")
if [ -n "$UPDATE_SIGN_KEY" ]; then
  scripts/sign-update.sh sign "$UPDATE_SIGN_KEY" "$PAYLOAD"
  case " $key_ids " in *" $sign_id "*|"  ") ;; *)
    echo "note: the payload is signed by $sign_id, which is not among this image's own update keys" >&2 ;; esac
elif [ -n "$key_ids" ]; then
  echo "note: this payload is unsigned; sign it with scripts/sign-update.sh sign KEY $PAYLOAD before nodes will install it" >&2
fi
printf 'helmsman-channel-v1\nVERSION=%s\nPAYLOAD=%s\nSHA256=%s\n' "$VERSION" "${PAYLOAD##*/}" \
  "$(cut -d' ' -f1 "$PAYLOAD.sha256")" > "$OUT/latest"
echo "image ready: $IMG ($(du -h "$IMG" | cut -f1) used of $SIZE), version $VERSION"
echo "update payload: $PAYLOAD ($(du -h --apparent-size "$PAYLOAD" | cut -f1)), $(cut -c1-16 "$PAYLOAD.sha256")..."
echo "update channel: $OUT/latest names $VERSION"
