#!/usr/bin/env bash
# Acceptance for Milestone 7 (machine config), on a throwaway copy of build/helmsman.img:
#  1. first boot with no machine.conf: DHCP, host name helmsman, /etc/hosts from /run, ntp idle,
#  2. helmsman-config sets a host name, a static address, DNS, NTP, node labels and taints,
#  3. after a reboot: the prompt and /etc/hosts carry the new name, the NIC has the static
#     address (no dhclient), the build host is reachable through the static gateway,
#     resolv.conf has the static DNS, chronyd runs, the kubelet got the name/labels/taints,
#  4. unset the network settings, reboot: back on DHCP.
# TIMEOUT is per phase (seconds).
cd "$(dirname "$0")/.."
TIMEOUT=${TIMEOUT:-600}
PORT=${PORT:-$((20000 + RANDOM % 20000))}
LOG=build/config-boot.log
FIFO=build/config-stdin.fifo
WWW=build/config-www
TESTIMG=build/config-test.img
fail() { echo "FAIL: $1"; tail -25 "$LOG"; exit 1; }
[ -s build/helmsman.img ] || { echo "run scripts/make-image.sh first"; exit 1; }

rm -rf "$WWW" "$FIFO"; mkdir -p "$WWW"; mkfifo "$FIFO"; : > "$LOG"
echo "reached-$$" > "$WWW/probe"
python3 -m http.server "$PORT" --directory "$WWW" >/dev/null 2>&1 &
HPID=$!
cp --sparse=always build/helmsman.img "$TESTIMG"
IMG=$TESTIMG scripts/run-qemu.sh < "$FIFO" > "$LOG" 2>&1 &
QPID=$!
exec 3> "$FIFO"
trap 'kill $QPID $HPID 2>/dev/null; rm -rf "$FIFO" "$TESTIMG" "$WWW"' EXIT

wait_for() { # pattern, label
  for ((i=0; i<TIMEOUT; i+=2)); do
    grep -q -e "$1" "$LOG" && { echo "ok: $2 (~${i}s)"; return; }
    kill -0 $QPID 2>/dev/null || fail "qemu exited waiting for: $2"
    sleep 2
  done
  fail "timeout waiting for: $2"
}
wait_n() { # login-count, host name, label: a shell prompt after the Nth autologin
  for ((i=0; i<TIMEOUT; i+=2)); do
    awk -v n="$1" -v p="root@$2" '/automatic login/{c++} c>=n && index($0, p){f=1} END{exit !f}' "$LOG" \
      && { echo "ok: $3 (~${i}s)"; return; }
    kill -0 $QPID 2>/dev/null || fail "qemu exited waiting for: $3"
    sleep 2
  done
  fail "timeout waiting for: $3"
}
# Result markers are built with $(...) so the tty echo of the typed command cannot match.
KUBELET_HEALTHY='$(for i in $(seq 150); do busybox wget -qO- http://127.0.0.1:10248/healthz 2>/dev/null | grep -q ok && { echo healthy; exit; }; sleep 2; done)'

# 1. Defaults.
wait_n 1 helmsman "first boot reaches a shell prompt"
echo 'echo D1_$(readlink /etc/hosts)_$(hostname)_$(pgrep -c dhclient)_$(pgrep -c chronyd)_$(helmsman-config show | wc -l)_' >&3
wait_for 'D1_/run/hosts_helmsman_1_0_0_' "defaults: /etc/hosts -> /run/hosts, host name helmsman, DHCP, no chronyd, no settings"

# 2. Configure it.
echo "helmsman-config set HOSTNAME=edge-7 ADDRESS=10.0.2.15/24 GATEWAY=10.0.2.2 DNS=10.0.2.3 NTP=10.0.2.2 NODE_LABELS=zone=lab,helmsman.dev/test=yes NODE_TAINTS=dedicated=test:NoSchedule" >&3
echo 'helmsman-config set ADDRESS=10.0.2.999/24; echo REFUSED_$?_' >&3
wait_for 'REFUSED_1_' "an invalid change is refused"
echo 'echo SAVED_$(helmsman-config get HOSTNAME)_$(helmsman-config get ADDRESS | tr / -)_; sync; reboot' >&3
wait_for 'SAVED_edge-7_10.0.2.15-24_' "settings saved to /var"

# 3. Second boot with the settings.
wait_n 2 edge-7 "second boot: the prompt shows the new host name"
# The getty can win the race against the network service: wait for the address first.
echo 'echo UP_$(for i in $(seq 60); do ip -4 -o addr show | grep -q " 10.0.2.15/24 " && { echo addr; exit; }; sleep 2; done)' >&3
wait_for 'UP_addr' "network service configured the static address"
echo 'echo N2_$(hostname)_$(getent hosts edge-7 | cut -d" " -f1)_$(ip -4 -o addr show | grep -v " lo " | awk "{print \$4}")_$(ip route show default | awk "{print \$3}")_$(pgrep -c dhclient)_' >&3
wait_for 'N2_edge-7_127.0.1.1_10.0.2.15/24_10.0.2.2_0_' "host name, /etc/hosts, static address and gateway, no dhclient"
echo "echo HTTP_\$(curl -fsS --max-time 10 http://10.0.2.2:$PORT/probe)_" >&3
wait_for "HTTP_reached-$$_" "the build host answers through the static route"
echo 'echo DNS_$(grep -c "^nameserver 10.0.2.3$" /run/resolv.conf)_$(wc -l < /run/resolv.conf)_' >&3
wait_for 'DNS_1_1_' "resolv.conf holds the static DNS server"
echo 'echo NTP_$(pgrep -c chronyd)_$(grep -c "^server 10.0.2.2 iburst$" /run/helmsman/chrony.conf)_' >&3
wait_for 'NTP_[12]_1_' "chronyd runs against the configured NTP server"
echo "echo K2_$KUBELET_HEALTHY" >&3
wait_for 'K2_healthy' "kubelet healthy with the settings"
echo 'echo ARGS_$(tr "\0" " " < /proc/$(pgrep -o -x kubelet)/cmdline | grep -o -e "--hostname-override=[^ ]*" -e "--node-labels=[^ ]*" -e "--register-with-taints=[^ ]*" | tr "\n" _)' >&3
wait_for 'ARGS_--hostname-override=edge-7_--node-labels=zone=lab,helmsman.dev/test=yes_--register-with-taints=dedicated=test:NoSchedule_' "kubelet runs with the node name, labels and taints"

# 4. Back to DHCP.
echo 'helmsman-config unset ADDRESS GATEWAY DNS && sync && reboot' >&3
wait_n 3 edge-7 "third boot reaches a shell prompt"
echo 'echo D3_$(for i in $(seq 60); do pgrep dhclient >/dev/null && grep -q nameserver /run/resolv.conf && { echo dhcp; exit; }; sleep 2; done)_$(hostname)' >&3
wait_for 'D3_dhcp_edge-7' "network settings removed: DHCP again, host name kept"

echo 'poweroff' >&3
for ((i=0; i<TIMEOUT; i+=2)); do
  kill -0 $QPID 2>/dev/null || { echo "ok: clean poweroff (~${i}s)"; echo PASS; exit 0; }
  sleep 2
done
fail "qemu still running after poweroff"
