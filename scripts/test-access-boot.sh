#!/usr/bin/env bash
# Acceptance for Milestone 8 (logs and remote access), on a throwaway copy of build/helmsman.img:
#  1. first boot: every service logs to /var/log/helmsman, the SSH service idles without keys,
#  2. helmsman-config ssh-key add over the console starts SSH; from the build host a key login
#     works, a password login and an unknown key are refused,
#  3. helmsman-logs works over SSH,
#  4. after a reboot: the same host key (strict checking), the logs kept the first boot and
#     --boot shows only this one, SSH_PORT moves the server,
#  5. removing the last key stops SSH.
# TIMEOUT is per phase (seconds).
cd "$(dirname "$0")/.."
TIMEOUT=${TIMEOUT:-600}
P22=${P22:-$((20000 + RANDOM % 20000))}
P2200=$((P22 + 1))
LOG=build/access-boot.log
FIFO=build/access-stdin.fifo
TESTIMG=build/access-test.img
K=$(mktemp -d)
fail() { echo "FAIL: $1"; tail -25 "$LOG"; exit 1; }
[ -s build/helmsman.img ] || { echo "run scripts/make-image.sh first"; exit 1; }

rm -f "$FIFO"; mkfifo "$FIFO"; : > "$LOG"
ssh-keygen -q -t ed25519 -N "" -C helmsman-test -f "$K/id" && ssh-keygen -q -t ed25519 -N "" -f "$K/other"
cp --sparse=always build/helmsman.img "$TESTIMG"
NETDEV_OPTS="hostfwd=tcp:127.0.0.1:$P22-:22,hostfwd=tcp:127.0.0.1:$P2200-:2200" \
  IMG=$TESTIMG scripts/run-qemu.sh < "$FIFO" > "$LOG" 2>&1 &
QPID=$!
exec 3> "$FIFO"
trap 'kill $QPID 2>/dev/null; rm -rf "$FIFO" "$TESTIMG" "$K"' EXIT

wait_for() { # pattern, label
  for ((i=0; i<TIMEOUT; i+=2)); do
    grep -q -e "$1" "$LOG" && { echo "ok: $2 (~${i}s)"; return; }
    kill -0 $QPID 2>/dev/null || fail "qemu exited waiting for: $2"
    sleep 2
  done
  fail "timeout waiting for: $2"
}
wait_n() { # login-count, label: a shell prompt after the Nth autologin
  for ((i=0; i<TIMEOUT; i+=2)); do
    awk -v n="$1" '/automatic login/{c++} c>=n && /root@helmsman/{f=1} END{exit !f}' "$LOG" \
      && { echo "ok: $2 (~${i}s)"; return; }
    kill -0 $QPID 2>/dev/null || fail "qemu exited waiting for: $2"
    sleep 2
  done
  fail "timeout waiting for: $2"
}
SSH_OPTS=(-o BatchMode=yes -o HostKeyAlias=helmsman-test -o ConnectTimeout=20 -o UserKnownHostsFile="$K/known_hosts" -o LogLevel=ERROR)
on() { # port, command...: run a command on the node over SSH with the test key
  local p=$1; shift
  ssh "${SSH_OPTS[@]}" -o StrictHostKeyChecking="${STRICT:-accept-new}" -i "$K/id" -p "$p" root@127.0.0.1 "$@"
}
wait_ssh() { # port, label: until a key login answers
  for ((i=0; i<TIMEOUT; i+=5)); do
    [ "$(on "$1" echo up 2>/dev/null)" = up ] && { echo "ok: $2 (~${i}s)"; return; }
    kill -0 $QPID 2>/dev/null || fail "qemu exited waiting for: $2"
    sleep 5
  done
  fail "timeout waiting for: $2"
}
expect() { # label, expected, actual
  [ "$2" = "$3" ] && echo "ok: $1" || fail "$1: expected '$2', got '$3'"
}

# 1. First boot.
wait_n 1 "first boot reaches a shell prompt"
echo 'echo KUBE_$(for i in $(seq 150); do busybox wget -qO- http://127.0.0.1:10248/healthz 2>/dev/null | grep -q ok && { echo healthy; exit; }; sleep 2; done)' >&3
wait_for 'KUBE_healthy' "kubelet healthy"
echo 'echo L1_$(for s in containerd kubelet network ntp helmsman-health ssh; do test -s /var/log/helmsman/$s/current && printf %s- $s; done)_' >&3
wait_for 'L1_containerd-kubelet-network-ntp-helmsman-health-ssh-_' "every service writes its own log under /var/log/helmsman"
echo 'echo S1_$(pgrep -c dropbear)_$(helmsman-logs ssh -n 1 | grep -c "no authorized keys")_$(helmsman-logs | grep -c "^kubelet ")_' >&3
wait_for 'S1_0_1_1_' "no keys: SSH idles and says why; helmsman-logs lists the services"
ssh "${SSH_OPTS[@]}" -o StrictHostKeyChecking=no -i "$K/id" -p "$P22" root@127.0.0.1 true 2>/dev/null \
  && fail "SSH answered without any authorized key"
echo "ok: nothing logs in before a key is added"

# 2. Add the key on the console.
echo "helmsman-config ssh-key add '$(cat "$K/id.pub")'" >&3
wait_for 'helmsman-config: ssh restarted' "ssh-key add restarts the SSH service"
wait_ssh "$P22" "key login over SSH"
expect "logged in as root on the node" "0 helmsman" "$(on "$P22" 'echo $(id -u) $(hostname)')"
out=$(ssh "${SSH_OPTS[@]}" -o StrictHostKeyChecking=no -o PubkeyAuthentication=no \
  -o PreferredAuthentications=password,keyboard-interactive -p "$P22" root@127.0.0.1 true 2>&1) \
  && fail "a password login got in"
grep -q "Permission denied (publickey)" <<<"$out" && echo "ok: password logins refused (publickey only)" || fail "password login: $out"
ssh "${SSH_OPTS[@]}" -o StrictHostKeyChecking=no -i "$K/other" -p "$P22" root@127.0.0.1 true 2>/dev/null \
  && fail "an unknown key got in"
echo "ok: an unknown key is refused"
hostkey=$(ssh-keygen -lf "$K/known_hosts" | awk '{print $2}' | sort | head -1)

# 3. Logs over SSH.
expect "helmsman-logs kubelet -n 5 gives 5 timestamped lines" 5 \
  "$(on "$P22" helmsman-logs kubelet -n 5 | grep -cE '^20[0-9]{2}-[0-9]{2}-[0-9]{2} [0-9:]{8}\.[0-9]{9}  ')"
expect "the SSH log names the key login" 1 \
  "$(on "$P22" helmsman-logs ssh --all | grep -c -m1 "auth succeeded for 'root'")"
expect "the kernel log is readable" 1 "$(on "$P22" helmsman-logs kernel --all | grep -c -m1 'Linux version')"
before=$(on "$P22" helmsman-logs kubelet --all | wc -l)
on "$P22" "helmsman-config set SSH_PORT=2200 && sync && setsid -f sh -c \"sleep 1; reboot\" </dev/null >/dev/null 2>&1" || true

# 4. Second boot.
wait_n 2 "second boot reaches a shell prompt"
STRICT=yes wait_ssh "$P2200" "SSH on SSH_PORT 2200 with the same host key (strict checking)"
expect "host key unchanged across the reboot" "$hostkey" "$(ssh-keygen -lf "$K/known_hosts" | awk '{print $2}' | sort | head -1)"
expect "the SSH log kept both boots; --boot shows only this one" "22 2200|2200" \
  "$(STRICT=yes on "$P2200" 'echo $(helmsman-logs ssh --all | sed -n "s/.*listening on port \([0-9]*\),.*/\1/p")"|"$(helmsman-logs ssh --boot | sed -n "s/.*listening on port \([0-9]*\),.*/\1/p")')"
expect "kubelet healthy after the reboot" healthy \
  "$(STRICT=yes on "$P2200" 'for i in $(seq 150); do busybox wget -qO- http://127.0.0.1:10248/healthz 2>/dev/null | grep -q ok && { echo healthy; exit; }; sleep 2; done')"
all=$(STRICT=yes on "$P2200" helmsman-logs kubelet --all | wc -l)
boot=$(STRICT=yes on "$P2200" helmsman-logs kubelet --boot | wc -l)
[ "$all" -gt "$before" ] && [ "$boot" -gt 0 ] && [ "$boot" -lt "$all" ] && [ $((all - boot)) -ge "$before" ] \
  && echo "ok: the kubelet log kept the first boot ($before lines); --boot shows only this one ($boot of $all)" \
  || fail "logs across the reboot: before=$before all=$all boot=$boot"
ssh "${SSH_OPTS[@]}" -i "$K/id" -p "$P22" root@127.0.0.1 true 2>/dev/null && fail "port 22 still answers after SSH_PORT=2200"
echo "ok: port 22 no longer answers"

# 5. Remove the key: SSH stops.
echo 'helmsman-config ssh-key remove 1; echo K5_$(helmsman-config ssh-key list | wc -l)_' >&3
wait_for 'K5_0_' "last key removed"
for ((i=0; i<60; i+=2)); do
  STRICT=yes on "$P2200" true 2>/dev/null || break
  sleep 2
done
STRICT=yes on "$P2200" true 2>/dev/null && fail "SSH still logs in after the key was removed"
echo "ok: no key, no SSH"

echo 'poweroff' >&3
for ((i=0; i<TIMEOUT; i+=2)); do
  kill -0 $QPID 2>/dev/null || { echo "ok: clean poweroff (~${i}s)"; echo PASS; exit 0; }
  sleep 2
done
fail "qemu still running after poweroff"
