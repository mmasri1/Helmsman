#!/usr/bin/env bash
# Build a minimal Debian (trixie) rootfs into build/rootfs with debootstrap.
# KERNEL=cloud (default) is Debian's kernel for virtual machines: small, but without USB and most
# physical NICs and disk controllers. KERNEL=generic has the drivers of physical machines.
# OUT is the build directory, so both kinds can be kept: OUT=build/metal KERNEL=generic ...
set -euo pipefail
export PATH="$PATH:/usr/sbin:/sbin"
cd "$(dirname "$0")/.."

OUT=${OUT:-build}
ROOTFS=$OUT/rootfs
SUITE=${SUITE:-trixie}
MIRROR=${MIRROR:-http://deb.debian.org/debian}
# Init is s6 (Milestone 2): no systemd-sysv; init and services come from overlay/.
case ${KERNEL:-cloud} in
  cloud)   KERNEL_PKG=linux-image-cloud-amd64 ;;
  generic) KERNEL_PKG=linux-image-amd64 ;;
  *) echo "KERNEL must be cloud or generic, not '$KERNEL'" >&2; exit 1 ;;
esac
# fdisk has sfdisk, for helmsman-disk.
INCLUDE=$KERNEL_PKG,fdisk,s6,execline,busybox-static,isc-dhcp-client,iproute2,e2fsprogs,initramfs-tools

sudo rm -rf "$ROOTFS"
mkdir -p "$OUT"
sudo debootstrap --variant=minbase --include="$INCLUDE" "$SUITE" "$ROOTFS" "$MIRROR"

# Basic config
echo helmsman | sudo tee "$ROOTFS/etc/hostname" >/dev/null
echo "127.0.0.1 localhost helmsman" | sudo tee "$ROOTFS/etc/hosts" >/dev/null
# Test-only: empty root password (serial autologin is in the s6 getty service).
sudo chroot "$ROOTFS" passwd -d root

# Make sure systemd is gone, then install the s6 init and service tree.
if sudo chroot "$ROOTFS" dpkg -s systemd >/dev/null 2>&1; then
  sudo chroot "$ROOTFS" env DEBIAN_FRONTEND=noninteractive apt-get purge -y --allow-remove-essential systemd systemd-sysv
  sudo chroot "$ROOTFS" env DEBIAN_FRONTEND=noninteractive apt-get autoremove -y --purge
fi

# Milestone 3: container runtime (Debian's containerd + runc) and kubelet (upstream apt repo, pinned).
K8S_MINOR=${K8S_MINOR:-v1.37}
KUBELET_VERSION=${KUBELET_VERSION:-1.37.2-1.1}
sudo chroot "$ROOTFS" env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates containerd runc
# Milestone 5: helmsman-join fetches cluster-info with curl and pins the CA with openssl.
sudo chroot "$ROOTFS" env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends curl openssl
# Milestone 7: chrony keeps time when machine.conf names NTP servers (the ntp s6 service).
sudo chroot "$ROOTFS" env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends chrony
# Milestone 8: SSH with keys only (the ssh s6 service); dropbear-bin has no init scripts or keys.
sudo chroot "$ROOTFS" env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends dropbear-bin
# jq reads the API server's answers for helmsman-drain.
sudo chroot "$ROOTFS" env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends jq
sudo mkdir -p "$ROOTFS/etc/apt/keyrings"
curl -fsSL "https://pkgs.k8s.io/core:/stable:/$K8S_MINOR/deb/Release.key" | sudo tee "$ROOTFS/etc/apt/keyrings/kubernetes-apt-keyring.asc" >/dev/null
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.asc] https://pkgs.k8s.io/core:/stable:/$K8S_MINOR/deb/ /" \
  | sudo tee "$ROOTFS/etc/apt/sources.list.d/kubernetes.list" >/dev/null
sudo chroot "$ROOTFS" env DEBIAN_FRONTEND=noninteractive sh -c \
  "apt-get update -qq && apt-get install -y --no-install-recommends kubelet=$KUBELET_VERSION && apt-mark hold kubelet"

# systemd must not have crept back in via the new packages.
if sudo chroot "$ROOTFS" dpkg -s systemd >/dev/null 2>&1; then echo "systemd got installed" >&2; exit 1; fi
# Install the overlay owned by root and without group/other write: a plain `cp -a`
# would carry the builder's uid and umask onto /, /usr/sbin/init and the services.
tar -C overlay --owner=0 --group=0 --numeric-owner --mode=go-w -cf - . | sudo tar -C "$ROOTFS" -xpf -

# Prune
sudo chroot "$ROOTFS" apt-get clean
sudo rm -rf "$ROOTFS"/var/lib/apt/lists/* "$ROOTFS"/usr/share/doc/* "$ROOTFS"/usr/share/man/*
echo "rootfs ready: $(sudo du -sh "$ROOTFS" | cut -f1)"
