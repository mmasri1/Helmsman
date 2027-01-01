#!/usr/bin/env bash
# Fast host-side test of overlay/usr/sbin/helmsman-doctor. No image, QEMU or root needed: the node
# is a directory (HELMSMAN_ROOT), and stand-ins answer for the programs it asks. Each of them
# prints $T/say/NAME and exits with $T/rc/NAME, so a check can be given any node to look at.
set -uo pipefail
cd "$(dirname "$0")/.."
T=$(mktemp -d) || exit 1
WPID=
trap 'kill $WPID 2>/dev/null; rm -rf "${T:?}"' EXIT
mkdir -p "$T"/{bin,say,rc,root}
# The script sets its own PATH: put the stand-ins in front of it, and leave the rest as it is.
DOC=$T/helmsman-doctor
sed "s|^export PATH=|export PATH=$T/bin:|" overlay/usr/sbin/helmsman-doctor > "$DOC"
for c in ip ctr curl chronyc s6-svstat df helmsman-config helmsman-drain helmsman-registry helmsman-pod helmsman-image \
  helmsman-watchdog helmsman-kernel helmsman-disk helmsman-update helmsman-logs; do
  cat > "$T/bin/$c" <<E
#!/bin/sh
k=$c
echo "\$k \$*" >> $T/calls
for a in "\$@"; do case \$a in -*) ;; *) [ ! -f "$T/say/\$k-\$a" ] && [ ! -f "$T/rc/\$k-\$a" ] || k=\$k-\$a ;; esac; done
cat $T/say/\$k 2>/dev/null
exit \$(cat $T/rc/\$k 2>/dev/null || echo 0)
E
done
chmod +x "$T"/bin/*
R=$T/root; H=$R/var/lib/helmsman
export HELMSMAN_ROOT=$R

pass=0; failed=0
ok()  { echo "ok: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; failed=$((failed+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1: $(cat "$T/out")"; fi; }
d() { sh "$DOC" "$@" >"$T/out" 2>&1; }
said() { grep -Eq -e "$1" "$T/out"; }
says() { printf '%s' "${2:+$2
}" > "$T/say/$1"; }
fails() { echo "${2:-1}" > "$T/rc/$1"; }

healthy() { # a node in a cluster with nothing wrong
  rm -rf "${R:?}" "${T:?}/say" "${T:?}/rc" "${T:?}/calls"
  mkdir -p "$T/say" "$T/rc" "$H" "$R"/{proc,etc,run/helmsman,run/service/kubelet,run/service/ssh,var/lib/kubelet,sys/fs/ext4/vda4}
  echo "/dev/vda4 /var ext4 rw,relatime 0 0" > "$R/proc/mounts"
  echo 0 > "$R/sys/fs/ext4/vda4/errors_count"; echo 0 > "$R/run/helmsman-fsck-var"
  printf 'MemTotal: 1000 kB\nMemAvailable: 500 kB\n' > "$R/proc/meminfo"; echo "90061.5 1" > "$R/proc/uptime"
  echo VERSION=v1 > "$R/etc/helmsman-release"; echo "nameserver 1.1.1.1" > "$R/etc/resolv.conf"
  echo edge-7 > "$R/run/helmsman/hostname"
  says df $'Filesystem 1K Used Avail Use% Mounted\n/dev/vda4 100 40 60 40% /var'
  says ip '2: ens3 inet 10.0.0.5/24 brd x scope global ens3'
  says s6-svstat 'true true 5000'; says curl ok
  says helmsman-watchdog $'STATE=armed\nLAST_BOOT=clean'
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$T/key" -out "$T/crt" -days "${DAYS:-30}" -subj /CN=x 2>/dev/null
  echo "    client-certificate: $T/crt" > "$R/var/lib/kubelet/kubeconfig"
  says helmsman-drain $'JOINED=yes\nNODE=edge-7\nSCHEDULABLE=yes\nREADY=True'
  says helmsman-drain-condition ''
}
one() { # LABEL LEVEL-AND-TEXT EXIT: what the check says on the node as it is now
  d --problems; local rc=$?
  if [ "$rc" = "$3" ] && said "^$2"; then ok "$1"; else bad "$1 (exit $rc): $(cat "$T/out")"; fi
}

healthy
check "a healthy node: exit 0, nothing wrong" 'd && said "^helmsman-doctor: nothing wrong$" && ! said "^(warn|FAIL)"'
check "every check says ok" '[ "$(grep -c "^ok " "$T/out")" -ge 13 ]'
check "--problems leaves out what is fine" 'd --problems && [ "$(cat "$T/out")" = "helmsman-doctor: nothing wrong" ]'
check "unknown arguments are refused" '! d check --all && said "unknown argument" && ! d nonsense && said "helmsman-doctor bundle"'

echo "tmpfs /var tmpfs rw 0 0" > "$R/proc/mounts"; one "/var not on the disk" 'FAIL +data .*not on the data partition' 1
healthy; echo "/dev/vda4 /var ext4 ro,relatime 0 0" > "$R/proc/mounts"; one "/var read-only" 'FAIL +data .*read-only' 1
healthy; echo 3 > "$R/sys/fs/ext4/vda4/errors_count"; one "filesystem errors" 'FAIL +data +3 filesystem' 1
healthy; echo 4 > "$R/run/helmsman-fsck-var"; one "a failed fsck" 'FAIL +data .*returned 4' 1
healthy; says df $'x\n/dev/vda4 1 1 1 87% /var'; one "disk getting full: a warning" 'warn +space .*87% full' 0
says df $'x\n/dev/vda4 1 1 1 93% /var'; one "disk full" 'FAIL +space .*93% full' 1
healthy; printf 'MemTotal: 1000 kB\nMemAvailable: 30 kB\n' > "$R/proc/meminfo"; one "memory short" 'warn +memory +only 3%' 0
healthy; touch "$H/machine.conf"; says helmsman-config-check '/x/machine.conf: FOO: unknown setting'; fails helmsman-config-check
one "a bad line in machine.conf" 'warn +settings +machine.conf: FOO: unknown setting' 0
healthy; touch "$H/registries.conf"; says helmsman-registry-check 'login x s3cret is bad'; fails helmsman-registry-check
one "a bad registries.conf" 'warn +settings +registries.conf' 0
check "without showing the line, which may be a login" '! said s3cret'
healthy; says ip ''; one "no address" 'FAIL +network +no IPv4' 1
healthy; : > "$R/etc/resolv.conf"; one "no name server" 'warn +network .*no name server' 0
healthy; touch -d '2100-01-01' "$R/etc/helmsman-release"; one "a clock before the build" 'FAIL +time .*before this OS was built' 1
healthy; says helmsman-config-NTP pool; says chronyc 'Leap status     : Normal'; check "in sync with NTP" 'd && said "^ok +time +in sync"'
says chronyc 'Leap status     : Not synchronised'; one "not in sync" 'warn +time .*Not synchronised' 0
healthy; says helmsman-config-LOG_SERVER logs.lan; echo up > "$R/run/helmsman/log-forward"
check "the log server is reached" 'd && said "^ok +logs +sent to logs.lan"'
echo "down Connection refused" > "$R/run/helmsman/log-forward"; one "the log server is not" 'warn +logs +not sent to logs.lan: Connection refused' 0
rm "$R/run/helmsman/log-forward"; one "nor asked yet" 'warn +logs .*yet' 0
healthy; says helmsman-config-SYSCTLS vm.x=1; check "kernel settings in effect" 'd && said "^ok +kernel"'
says helmsman-kernel 'differs  vm.x = 1, but it is 2'; fails helmsman-kernel; one "kernel settings that are not" 'warn +kernel +differs vm.x = 1, but it is 2' 0
says helmsman-kernel $'skipped  the node went down\nmissing  module nbd'; one "skipped after a crash" 'warn +kernel +the node went down' 0
healthy; says s6-svstat 'false true 3'; one "services down" 'FAIL +services +not running: kubelet ssh' 1
healthy; says s6-svstat 'true true 5'; one "services that keep restarting" 'warn +services +started less than 30s' 0
echo "100.0 1" > "$R/proc/uptime"; check "which is normal right after the boot" 'd && said "^ok +services"'
healthy; fails ctr; one "containerd does not answer" 'FAIL +containerd' 1
healthy; says curl ''; one "the kubelet is not healthy" 'FAIL +kubelet' 1

# The cluster.
healthy; rm "$R/var/lib/kubelet/kubeconfig"; check "not joined is fine" 'd && said "^ok +cluster +not joined"'
touch "$R/var/lib/kubelet/bootstrap-kubeconfig"; one "waiting for the certificate" 'FAIL +cluster +waiting for the cluster to sign' 1
healthy; says helmsman-drain $'NODE=edge-7\nSCHEDULABLE=yes\nREADY=False'; one "the node is not ready" 'FAIL +cluster .*edge-7 is not ready' 1
healthy; says helmsman-drain $'NODE=edge-7\nSCHEDULABLE=no\nREADY=True'; one "cordoned" 'warn +cluster .*takes no new pods' 0
healthy; says helmsman-drain 'helmsman-drain: cannot read node edge-7: timed out'; fails helmsman-drain; one "no API server" 'FAIL +cluster +cannot read node edge-7: timed out' 1
DAYS=1 healthy; one "a certificate about to expire" 'warn +certificate +expires on' 0
healthy; echo "client-certificate: /none" > "$R/var/lib/kubelet/kubeconfig"; one "no certificate" 'FAIL +certificate +cannot read' 1

# Our own pods and images.
healthy; mkdir "$H/pods"; touch "$H/pods/web.yaml"
says helmsman-pod $'NAME STATE READY RESTARTS IMAGES\nweb Running 1/1 0 x\njob Completed 0/1 0 x'; check "pods that run or are done" 'd && said "^ok +pods .* 2 running"'
says helmsman-pod $'NAME STATE READY RESTARTS IMAGES\nweb Running 1/1 0 x\nbad ErrImagePull 0/1 0 x\ntwo Running 1/2 0 x'
one "pods in trouble" 'warn +pods +bad \(ErrImagePull, 0/1 ready\), two \(Running, 1/2 ready\)' 0
healthy; mkdir "$H/images"; touch "$H/images/a.names"; : > "$R/run/helmsman/images.loaded"
says helmsman-image $'STATE SIZE ARCHIVE IMAGE\nLoaded 1M a x:1\nNotLoaded 1M b y:1'; one "an image that is not loaded" 'warn +images +not loaded: y:1' 0
rm "$R/run/helmsman/images.loaded"; one "or not yet" 'warn +images +still being loaded: y:1' 0

# Updates and the last boot.
healthy; mkdir "$H/update"; echo v2 > "$H/update/postponed"; one "an update that waits" 'warn +update +v2 waits' 0
healthy; mkdir "$H/update"; sleep 0.01; echo v2 > "$H/update/failed"; one "an update that failed" 'warn +update +v2 did not come up' 0
touch -d '2000-01-01' "$H/update/failed"; check "but not one from before this OS" 'd && said "^ok +update +running v1"'
healthy; says helmsman-watchdog $'STATE=none\nLAST_BOOT=unclean'; one "no watchdog" 'warn +watchdog' 0
check "and an unclean end of the last boot" 'said "^warn +boot .*without a shutdown"'

# report: logs what changed, and tells the cluster.
healthy; check "report: the first time it says how things are" 'd report && said "^helmsman-doctor: nothing wrong$"'
check "and the condition is True" 'grep -q "^helmsman-drain condition HelmsmanHealthy True AllChecksPassed nothing wrong$" "$T/calls"'
check "nothing new: nothing logged" 'd report && [ ! -s "$T/out" ]'
fails ctr; : > "$T/calls"; check "a new problem is logged, and the condition is False" 'd report && said "FAIL containerd" && grep -q "condition HelmsmanHealthy False ChecksFailed containerd: does not answer" "$T/calls"'
check "once" 'd report && [ ! -s "$T/out" ]'
rm "$T/rc/ctr"; printf 'MemTotal: 1000 kB\nMemAvailable: 30 kB\n' > "$R/proc/meminfo"; : > "$T/calls"
check "only warnings: True, with what they are" 'd report && grep -q "HelmsmanHealthy True Warnings memory: only 3%" "$T/calls"'
touch "$R/run/helmsman-shutdown"; fails ctr; : > "$T/calls"; check "going down is not reported" 'd report && ! grep -q condition "$T/calls"'

# watch: clears the note of helmsman-kernel, and stops at once.
healthy; sed 's/sleep 120 /sleep 0.1 /; s/sleep 300;/sleep 0.2;/' "$DOC" > "$DOC.fast"
says helmsman-config-DOCTOR_INTERVAL 0
setsid sh "$DOC.fast" watch > "$T/out" 2>&1 & WPID=$!; sleep 1
check "DOCTOR_INTERVAL=0: no checks, but the kernel settings are kept" 'grep -q "^helmsman-kernel keep" "$T/calls" && ! grep -q "^ctr" "$T/calls"'
says helmsman-config-DOCTOR_INTERVAL 1; for _ in $(seq 50); do grep -q condition "$T/calls" && break; sleep 0.1; done
check "switched on again, it checks" 'grep -q "condition HelmsmanHealthy" "$T/calls"'
s=$(date +%s%N); kill -TERM $WPID; wait $WPID 2>/dev/null
check "TERM ends it at once, its sleep too" '[ $(( ($(date +%s%N) - s) / 1000000 )) -lt 1000 ] && ! pgrep -s $WPID >/dev/null'

# The bundle.
healthy; mkdir -p "$R/var/log/helmsman/kubelet"
printf 'SERVER=https://10.0.0.1:6443\nTOKEN=abcdef.0123456789abcdef\n' > "$H/join.env"
says helmsman-logs 'join with abcdef.0123456789abcdef; Authorization: Bearer eyJhbGciOi.J9 x
pull https://me:hunter2@reg.lan/v2 password=hunter3 {"token":"hunter4"}
-----BEGIN EC PRIVATE KEY-----
hunter5
-----END EC PRIVATE KEY-----
the last line'
check "bundle: a file, private" 'd bundle "$T/b.tar.gz" && said "wrote $T/b.tar.gz" && [ "$(stat -c %a "$T/b.tar.gz")" = 600 ]'
mkdir "$T/x"; tar -C "$T/x" -xzf "$T/b.tar.gz"
check "holds the checks, settings and logs" 'B=$(ls -d "$T"/x/helmsman-edge-7-*) && grep -q "nothing wrong" "$B/doctor.txt" && [ -f "$B/helmsman/settings" ] && [ -f "$B/helmsman/kernel" ] && grep -q "the last line" "$B/logs/kubelet"'
check "and no token, password or key" '! grep -rE "0123456789abcdef|hunter|eyJ|PRIVATE" "$T/x" > "$T/out"'
check "it says where something was left out" 'grep -rq REDACTED "$T/x"'
check "bundle - writes it to stdout" 'sh "$DOC" bundle - 2>/dev/null | tar -tzf - > "$T/out" && said doctor.txt'
check "nothing is left in /tmp" '! ls -d "${TMPDIR:-/tmp}"/tmp.*/helmsman-edge-7-* >/dev/null 2>&1'

echo "$pass passed, $failed failed"
[ $failed -eq 0 ] && echo PASS
