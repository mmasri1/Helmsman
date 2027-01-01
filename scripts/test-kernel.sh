#!/usr/bin/env bash
# Fast host-side test of overlay/usr/sbin/helmsman-kernel. No image, QEMU or root needed: /proc/sys
# is a directory and modprobe a stand-in, so nothing of this machine's kernel is touched.
set -uo pipefail
cd "$(dirname "$0")/.."
T=$(mktemp -d) || exit 1
trap 'chmod -R u+w "$T"; rm -rf "${T:?}"' EXIT
R=$T/root; H=$R/var/lib/helmsman; P=$R/proc/sys
export HELMSMAN_ROOT=$R HELMSMAN_CONFIG="sh $PWD/overlay/usr/sbin/helmsman-config" HELMSMAN_MODPROBE="sh $T/modprobe"
mkdir -p "$H" "$P/vm" "$P/net/ipv4/conf/eth0.100" "$R/sys/module/wireguard" "$R/lib/modules/$(uname -r)"
echo 'echo "$1" >> '"$T/modules"'; case $1 in no-such) echo "modprobe: FATAL: Module no-such not found."; exit 1 ;; esac' > "$T/modprobe"
echo "nbd 65536 0 - Live 0x0" > "$R/proc/modules"; echo "kernel/fs/some-thing.ko" > "$R/lib/modules/$(uname -r)/modules.builtin"
reset() { echo 65530 > "$P/vm/max_map_count"; printf '32768\t60999\n' > "$P/net/ipv4/ip_local_port_range"; echo 0 > "$P/net/ipv4/conf/eth0.100/rp_filter"; rm -f "$T/modules"; }
reset

pass=0; failed=0
ok()  { echo "ok: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; failed=$((failed+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1: $(cat "$T/out")"; fi; }
k() { sh overlay/usr/sbin/helmsman-kernel "$@" >"$T/out" 2>&1; }
said() { grep -qF -e "$1" "$T/out"; }
conf() { printf '%s\n' "$@" > "$H/machine.conf"; }
val() { cat "$P/$1"; }

check "nothing set: nothing to do" 'k status && said "no SYSCTLS or MODULES set" && k apply && k boot && [ ! -e "$T/modules" ]'
check "no argument, or an unknown one: usage" '! k && said "helmsman-kernel status" && ! k nonsense'
conf 'SYSCTLS=vm.max_map_count=262144, net.ipv4.ip_local_port_range=1024 65000,net/ipv4/conf/eth0.100/rp_filter=2' MODULES=wireguard,nbd,some_thing
check "status before: what differs, exit 1" '! k status && said "differs  vm.max_map_count = 262144, but it is 65530" && said "but it is 32768 60999"'
check "modules: loaded, listed in /proc/modules, built in" '[ "$(grep -c "^ok       module" "$T/out")" = 3 ]'
check "apply sets everything" 'k apply && [ "$(val vm/max_map_count),$(val net/ipv4/ip_local_port_range),$(val net/ipv4/conf/eth0.100/rp_filter)" = "262144,1024 65000,2" ] && [ "$(tr "\n" " " < "$T/modules")" = "wireguard nbd some_thing " ]'
check "status after: all ok" 'k status && ! said differs'
printf '1024\t65000\n' > "$P/net/ipv4/ip_local_port_range"
check "tabs, as the kernel writes them, are no difference" 'k status'

reset; conf SYSCTLS=vm.nope=1,vm.max_map_count=5 MODULES=no-such,nbd
check "one that fails is reported, the others are applied" '! k apply && said "cannot load module no-such: modprobe: FATAL" && said "this kernel has no vm.nope" && [ "$(val vm/max_map_count)" = 5 ] && grep -q nbd "$T/modules"'
check "status names what is missing" '! k status && said "missing  vm.nope = 1" && said "missing  module no-such"'
if [ "$(id -u)" != 0 ]; then
  reset; conf SYSCTLS=vm.max_map_count=5; chmod a-w "$P/vm/max_map_count"
  check "a value the kernel refuses" '! k apply && said "the kernel refused vm.max_map_count = 5"'; chmod u+w "$P/vm/max_map_count"
fi

# At boot, with the guard. A new boot is an empty /run.
boot() { reset; rm -f "$R/run/helmsman/kernel.done"; k boot; }
conf SYSCTLS=vm.max_map_count=7
check "boot applies them, and leaves a note first" 'boot && [ "$(val vm/max_map_count)" = 7 ] && [ -f "$H/kernel.trying" ]'
echo 1 > "$P/vm/max_map_count"; check "a restart of the kubelet does not do it again" 'k boot && [ ! -s "$T/out" ] && [ "$(val vm/max_map_count)" = 1 ]'
check "the node went down: the next boot leaves them out" '! boot && said "the node went down with these" && [ "$(val vm/max_map_count)" = 65530 ]'
check "status says so" '! k status && said "skipped  the node went down"'
check "and so does the boot after that" '! boot && [ "$(val vm/max_map_count)" = 65530 ]'
conf SYSCTLS=vm.max_map_count=8; check "changed settings are tried again" 'boot && [ "$(val vm/max_map_count)" = 8 ] && [ ! -e "$H/kernel.bad" ]'
echo "echo x >> $T/asked; exec $HELMSMAN_CONFIG \"\$@\"" > "$T/config"
check "the settings are read once: that is slow on a busy node" 'rm -f "$R/run/helmsman/kernel.done" "$H/kernel.trying"; HELMSMAN_CONFIG="sh $T/config" k boot && [ "$(wc -l < "$T/asked")" = 1 ]'
k keep; check "kept after two minutes: the next boot applies them" '[ ! -e "$H/kernel.trying" ] && boot && [ "$(val vm/max_map_count)" = 8 ]'
boot; check "apply by hand brings skipped ones back" '[ -e "$H/kernel.bad" ] && k apply && [ ! -e "$H/kernel.bad" ] && boot'
boot; conf; check "no settings any more: nothing is left behind" 'boot && [ -z "$(ls "$H"/kernel.* 2>/dev/null)" ]'
if [ "$(id -u)" != 0 ]; then
  conf SYSCTLS=vm.max_map_count=9; chmod a-w "$H"
  check "no note on the disk: not tried" '! boot && said "not applied" && [ "$(val vm/max_map_count)" = 65530 ]'; chmod u+w "$H"
fi

echo "$pass passed, $failed failed"
[ $failed -eq 0 ] && echo PASS
