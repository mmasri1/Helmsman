#!/usr/bin/env bash
# Fast host-side test of overlay/usr/sbin/helmsman-reset. No image or QEMU needed: /var lives in
# a temp dir through HELMSMAN_ROOT, and stand-ins answer for drain, update and reboot. With sudo
# it also checks files made immutable (skipped without).
set -uo pipefail
cd "$(dirname "$0")/.."
RESET=$PWD/overlay/usr/sbin/helmsman-reset
T=$(mktemp -d)
trap 'sudo -n chattr -R -i "$T" 2>/dev/null; rm -rf "$T"' EXIT
export HELMSMAN_ROOT=$T/root HELMSMAN_REBOOT="touch $T/rebooted" \
       HELMSMAN_DRAIN="sh $T/drain" HELMSMAN_UPDATE="sh $T/update"
V=$T/root/var
H=$V/lib/helmsman
REQ=$H/reset

pass=0; failed=0
ok()  { echo "ok: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; failed=$((failed+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1: $(tail -n 5 "$T/out" 2>/dev/null)"; fi; }
r() { sh "$RESET" "$@" >"$T/out" 2>&1 </dev/null; }
said() { grep -q -e "$1" "$T/out"; }
put() { for f in "$@"; do mkdir -p "$(dirname "$V/$f")"; echo "$f" > "$V/$f"; done; }
gone() { for f in "$@"; do [ ! -e "$V/$f" ] && [ ! -L "$V/$f" ] || { echo "still there: $f" >> "$T/out"; return 1; }; done; }
there() { for f in "$@"; do [ "$(cat "$V/$f" 2>/dev/null)" = "$f" ] || { echo "gone or changed: $f" >> "$T/out"; return 1; }; done; }

echo 'echo "drain $*" >> '"$T/calls"'; exit $(cat '"$T/drain.rc"')' > "$T/drain"
echo "cat $T/status" > "$T/update"
slots() { printf 'BOOTED=%s\nDEFAULT=%s\nTRIAL=%s\nNEXT=%s\n' "$1" "$2" "$3" "$4" > "$T/status"; }

# The /var of a build, and a node that has been in use.
mkdir -p "$T/pristine/lib/dpkg" "$T/pristine/lib/kubelet" "$T/pristine/log" "$T/pristine/tmp" "$T/root/usr/lib/helmsman"
chmod 1777 "$T/pristine/tmp"; ln -s /run "$T/pristine/run"; echo as-built > "$T/pristine/lib/dpkg/status"
PRISTINE=$T/root/usr/lib/helmsman/var.tar.gz
CLUSTER="lib/kubelet/kubeconfig lib/kubelet/pki/kubelet-client-current.pem lib/kubelet/pods/uid/volumes/secret
  lib/helmsman/join.env lib/helmsman/pki/ca.crt lib/helmsman/kubelet.conf.d/10-helmsman-join.conf
  lib/helmsman/cni/net.d/10-net.conflist lib/helmsman/cni/bin/plugin lib/helmsman/drain.cordoned
  lib/containerd/meta.db lib/cni/networks/net/10.0.0.2 log/pods/web/0.log log/containers/web.log"
SETTINGS="lib/helmsman/machine.conf lib/helmsman/ssh/authorized_keys lib/helmsman/ssh/dropbear_ed25519_host_key
  lib/helmsman/registries.conf lib/helmsman/update.conf lib/helmsman/update/failed"
# Stays with the machine when it leaves a cluster, and goes with a factory reset.
OURS="lib/helmsman/pods/web.yaml lib/helmsman/images/0123.tar lib/helmsman/images/0123.names"
REST="lib/helmsman/update/channel lib/chrony/drift lib/storage/volume log/helmsman/kubelet/current .hidden/file ..odd"
used() {
  sudo -n chattr -R -i "$V" 2>/dev/null; rm -rf "$V" "$T/rebooted" "$T/calls"; mkdir -p "$V"
  tar -C "$T/pristine" -czf "$PRISTINE" .; tar -C "$V" -xzf "$PRISTINE"
  # shellcheck disable=SC2086
  put $CLUSTER $SETTINGS $REST $OURS
  echo changed > "$V/lib/dpkg/status"
  echo 0 > "$T/drain.rc"; slots a a no a
}

# Asking for a reset.
used
mkdir -p "$T/root/run/helmsman"; echo edge-7 > "$T/root/run/helmsman/hostname"
check "no arguments: usage" '! r && said "helmsman-reset cluster"'
check "not confirmed: nothing happens" '! r cluster && said "not confirmed" && [ ! -e "$REQ" ] && [ ! -e "$T/rebooted" ] && [ ! -e "$T/calls" ]'
check "another machine's name does not confirm" '! echo edge-8 | sh "$RESET" factory >"$T/out" 2>&1 && said "not confirmed" && [ ! -e "$REQ" ]'
check "this machine's name does: drain, request, reboot" 'echo edge-7 | sh "$RESET" cluster >"$T/out" 2>&1 && [ "$(cat "$REQ")" = cluster ] && [ -e "$T/rebooted" ] && [ "$(cat "$T/calls")" = "drain drain" ]'
check "nothing is removed before the reboot" 'there $CLUSTER $SETTINGS $REST'
used; check "factory warns that the network settings go" 'r factory --yes && said "comes back with DHCP and no SSH" && [ "$(cat "$REQ")" = factory ]'
used; check "factory --keep-settings" 'r factory --keep-settings --yes && [ "$(cat "$REQ")" = "factory keep-settings" ]'
check "cluster --keep-settings refused" '! r cluster --keep-settings --yes && said "is for factory"'
check "unknown argument refused" '! r cluster --now && said "unknown argument"'
used; echo 1 > "$T/drain.rc"
check "pods that cannot leave stop the reset" '! r cluster --yes && said "not resetting" && [ ! -e "$REQ" ] && [ ! -e "$T/rebooted" ]'
check "--force resets anyway" 'r cluster --yes --force && [ -e "$REQ" ] && [ -e "$T/rebooted" ]'

# The next boot has to be this OS.
used; slots b a no a; sed -i s/TRIAL=no/TRIAL=yes/ "$T/status"
check "refused during a trial boot" '! r cluster --yes && said "trial of slot b" && [ ! -e "$REQ" ]'
slots a a no b
check "refused while an update waits for its reboot" '! r factory --yes && said "an update waits in slot b" && [ ! -e "$REQ" ]'
slots a a no a
check "refused while helmsman-update runs" '! flock "$T/root/run/helmsman-update.lock" sh "$RESET" cluster --yes >"$T/out" 2>&1 && said "helmsman-update is running"'
echo broken > "$PRISTINE"
check "factory refused when the OS has no good copy of /var" '! r factory --yes && said "missing or damaged" && [ ! -e "$REQ" ] && [ ! -e "$T/rebooted" ]'

# The name of the node, for the admin who deletes it.
used
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout /dev/null \
  -subj "/O=system:nodes/CN=system:node:node-1" -out "$T/node.pem" 2>/dev/null
echo "    client-certificate: $T/node.pem" > "$V/lib/kubelet/kubeconfig"
check "says how to delete the node, by its certificate's name" 'r cluster --yes && said "kubectl delete node node-1$"'

# At boot.
used
check "a boot without a request does nothing" 'r apply && [ ! -s "$T/out" ] && there $CLUSTER $SETTINGS $REST'
echo cluster > "$REQ"
check "cluster: the cluster is gone" 'r apply && gone $CLUSTER'
check "cluster: settings and everything else stay" 'there $SETTINGS $REST $OURS && [ "$(cat "$V/lib/dpkg/status")" = changed ]'
check "cluster: the request is gone, and the log says so" '[ ! -e "$REQ" ] && grep -q "Z cluster reset: done$" "$V/log/helmsman-reset.log"'
used; echo factory > "$REQ"
check "factory: everything is gone" 'r apply && gone $CLUSTER $SETTINGS $REST $OURS lib/helmsman/reset'
check "factory: /var is as built" 'rm "$V/log/helmsman-reset.log" && rmdir "$H" && diff -r --no-dereference "$T/pristine" "$V" && [ "$(stat -c %a "$V/tmp")" = 1777 ] && [ "$(readlink "$V/run")" = /run ]'
used; echo "factory keep-settings" > "$REQ"; put "lib/helmsman/machine.conf ssh"
check "factory --keep-settings: the settings stay" 'r apply && there $SETTINGS'
check "factory --keep-settings: the rest is gone" 'gone $CLUSTER $REST $OURS lib/helmsman/reset && [ "$(cat "$V/lib/dpkg/status")" = as-built ]'
check "a file named like two kept ones is not kept" 'gone "lib/helmsman/machine.conf ssh"'

# Trouble.
used; echo factory > "$REQ"; rm -rf "$V/lib/dpkg" "$V/lib/kubelet" "$V/log"
check "a reset that was cut short is finished at the next boot" 'r apply && gone $CLUSTER $SETTINGS $REST && [ "$(cat "$V/lib/dpkg/status")" = as-built ] && [ ! -e "$REQ" ]'
used; echo factory > "$REQ"; echo broken > "$PRISTINE"
check "factory without a good copy of /var erases nothing" '! r apply && said "nothing was erased" && there $CLUSTER $SETTINGS $REST && [ ! -e "$REQ" ]'
used; echo 'factory; rm -rf /' > "$REQ"
check "a damaged request is dropped, not guessed at" '! r apply && said "ignored a request" && there $CLUSTER $SETTINGS $REST && [ ! -e "$REQ" ]'
used; mkdir "$T/outside"; echo x > "$T/outside/f"; ln -s "$T/outside" "$V/lib/link"; echo factory > "$REQ"
check "symbolic links are removed, not followed" 'r apply && gone lib/link && [ -e "$T/outside/f" ]'
if sudo -n true 2>/dev/null; then
  used; sudo chattr +i "$V/lib/containerd/meta.db"; echo cluster > "$REQ"
  check "what cannot be removed is reported, once" '! r apply && said "could not remove /var/lib/containerd" && grep -q "could not remove /var/lib/containerd$" "$V/log/helmsman-reset.log" && [ ! -e "$REQ" ]'
  used; sudo chattr +i "$V/lib/storage/volume"; echo factory > "$REQ"
  check "as root, immutable files go too" 'sudo env HELMSMAN_ROOT="$T/root" sh "$RESET" apply >"$T/out" 2>&1 && gone lib/storage'
  sudo chown -R "$(id -u):$(id -g)" "$T"
fi

echo "$pass passed, $failed failed"
[ $failed -eq 0 ] && echo PASS
