#!/usr/bin/env bash
# Acceptance for Milestone 10 (signed updates), on a throwaway copy of build/helmsman.img:
#  1. slot A trusts one update key ("release"). It refuses an unsigned update, one signed by
#     a stranger and one carrying another payload's signature, each before any download,
#  2. it installs an update signed by the release key. That update rotates the key: its
#     root trusts only "next". It boots on trial and the health gate keeps it,
#  3. slot B now refuses what the retired release key signs, and installs what next signs.
# The test brings its own keys: it writes them into the copy's slot A and into the payloads
# with debugfs (no root needed), so it runs on an image built with or without UPDATE_KEYS.
# TIMEOUT is per phase (seconds).
cd "$(dirname "$0")/.."
export PATH="$PATH:/usr/sbin:/sbin"
TIMEOUT=${TIMEOUT:-600}
PORT=${PORT:-$((20000 + RANDOM % 20000))}
LOG=build/signed-update-boot.log
FIFO=build/signed-update-stdin.fifo
WWW=build/signed-update-www
KEYDIR=build/signed-update-keys
TESTIMG=build/signed-update-test.img
PAYLOAD=build/helmsman-root.ext4
SIGN=scripts/sign-update.sh
KD=/etc/helmsman/update-keys
fail() { echo "FAIL: $1"; tail -25 "$LOG"; exit 1; }
[ -s "$PAYLOAD" ] && [ -s build/helmsman.img ] || { echo "run scripts/make-image.sh first"; exit 1; }
V1=$(debugfs -R 'cat /etc/helmsman-release' "$PAYLOAD" 2>/dev/null | sed -n 's/^VERSION=//p')
V2=$V1-rotated V3=$V1-next

rm -rf "$WWW" "$FIFO" "$KEYDIR"; mkdir -p "$WWW" "$KEYDIR"; mkfifo "$FIFO"; : > "$LOG"
for k in release next stranger; do "$SIGN" keygen "$KEYDIR/$k.key" >/dev/null || fail "keygen $k"; done
REL=$("$SIGN" keyid "$KEYDIR/release.key"); NEXT=$("$SIGN" keyid "$KEYDIR/next.key")

# Make filesystem $1 trust exactly the keys $2...: drop the *.pub it has, write these.
set_keys() {
  local fs=$1 k; shift
  debugfs -R "ls -p $KD" "$fs" 2>/dev/null | grep -q '/README/' || fail "no $KD in $fs: rebuild the rootfs and the image"
  { debugfs -R "ls -p $KD" "$fs" 2>/dev/null | awk -F/ '$6 ~ /\.pub$/ {print "rm '"$KD"'/" $6}'
    for k in "$@"; do
      echo "write $KEYDIR/$k.key.pub $KD/$k.pub"
      echo "sif $KD/$k.pub mode 0100644"; echo "sif $KD/$k.pub uid 0"; echo "sif $KD/$k.pub gid 0"
    done; } > "$WWW/cmds"
  debugfs -w -f "$WWW/cmds" "$fs" >/dev/null 2>&1
  rm -f "$WWW/cmds"
  [ "$(debugfs -R "ls -p $KD" "$fs" 2>/dev/null | awk -F/ '$6 ~ /\.pub$/ {print $6}' | sort | tr '\n' ' ')" = "$(printf '%s.pub\n' "$@" | sort | tr '\n' ' ')" ] \
    || fail "could not set the update keys in $fs"
}
mkpayload() { # name version signer key...
  local name=$1 ver=$2 signer=$3 out=$WWW/$1.ext4; shift 3
  cp --sparse=always "$PAYLOAD" "$out"
  printf 'NAME=Helmsman\nVERSION=%s\n' "$ver" > "$WWW/release"
  printf '%s\n' "rm /etc/helmsman-release" "write $WWW/release /etc/helmsman-release" \
    "sif /etc/helmsman-release uid 0" "sif /etc/helmsman-release gid 0" > "$WWW/cmds"
  debugfs -w -f "$WWW/cmds" "$out" >/dev/null 2>&1
  rm -f "$WWW/release"
  set_keys "$out" "$@"
  "$SIGN" sign "$KEYDIR/$signer.key" "$out" >/dev/null || fail "could not sign payload $name"
}
mkpayload v2 "$V2" release next      # signed by release; from then on the node trusts next only
mkpayload v3 "$V3" next next
# The refused updates never get as far as a download, so a few bytes stand in for each.
for n in unsigned stranger swapped retired; do echo "payload $n" > "$WWW/$n.ext4"; (cd "$WWW" && sha256sum "$n.ext4" > "$n.ext4.sha256"); done
"$SIGN" sign "$KEYDIR/stranger.key" "$WWW/stranger.ext4" >/dev/null
cp "$WWW/v2.ext4.sig" "$WWW/swapped.ext4.sig"       # a real release signature, of another payload
"$SIGN" sign "$KEYDIR/release.key" "$WWW/retired.ext4" >/dev/null
echo "ok: payloads $V2 (signed by release $REL, trusts next) and $V3 (signed by next $NEXT)"

cp --sparse=always build/helmsman.img "$TESTIMG"
OFF=$(( $(sfdisk -l -o Start "$TESTIMG" | tail -3 | head -1) * 512 ))
set_keys "$TESTIMG?offset=$OFF" release
echo "ok: slot A of the test image trusts the release key only"

python3 -m http.server "$PORT" --directory "$WWW" >/dev/null 2>&1 &
HPID=$!
IMG=$TESTIMG scripts/run-qemu.sh < "$FIFO" > "$LOG" 2>&1 &
QPID=$!
exec 3> "$FIFO"
trap 'kill $QPID $HPID 2>/dev/null; rm -rf "$FIFO" "$TESTIMG" "$WWW" "$KEYDIR"' EXIT

wait_for() { # pattern, label
  for ((i=0; i<TIMEOUT; i+=2)); do
    grep -q -e "$1" "$LOG" && { echo "ok: $2 (~${i}s)"; return; }
    kill -0 $QPID 2>/dev/null || fail "qemu exited waiting for: $2"
    sleep 2
  done
  fail "timeout waiting for: $2"
}
wait_n() { # login-count, label: wait for a shell prompt after the Nth autologin
  for ((i=0; i<TIMEOUT; i+=2)); do
    awk -v n="$1" '/automatic login/{c++} c>=n && /root@helmsman/{f=1} END{exit !f}' "$LOG" \
      && { echo "ok: $2 (~${i}s)"; return; }
    kill -0 $QPID 2>/dev/null || fail "qemu exited waiting for: $2"
    sleep 2
  done
  fail "timeout waiting for: $2"
}
U=http://10.0.2.2:$PORT
# Try an install that must be refused: one line with its exit code, whether a download began,
# and the next boot. ($(...) keeps the tty echo from matching.)
refused() { # tag payload
  echo "echo $1_\$(helmsman-update install $U/$2.ext4 --no-reboot > /tmp/$1.out 2>&1; echo rc\$?)_\$(grep -c downloading /tmp/$1.out)_\$(helmsman-update status | grep NEXT)_; cat /tmp/$1.out" >&3
}

# 1. Slot A trusts the release key, and nothing else gets in.
wait_for 'root@helmsman' "first boot reaches a shell prompt"
echo 'echo K1_$(helmsman-update keys | tr "\n" _)' >&3
wait_for "K1_SIGNED_UPDATES=required_KEY=$REL release.pub_" "slot A requires signatures and trusts the release key"
refused R1 unsigned
wait_for 'R1_rc1_0_NEXT=a_' "an unsigned update is refused before any download"
wait_for "no http://10.0.2.2:$PORT/unsigned.ext4.sig: this image only installs signed updates" "... because it has no signature"
refused R2 stranger
wait_for 'R2_rc1_0_NEXT=a_' "an update signed by a stranger is refused before any download"
wait_for 'which this image does not trust' "... because the key is not trusted"
refused R3 swapped
wait_for 'R3_rc1_0_NEXT=a_' "an update carrying another payload's signature is refused before any download"
wait_for "signature by key $REL does not match this payload" "... because the signature is not this payload's"
echo 'echo S1_$(helmsman-update status | grep SLOT_B | cut -d" " -f1)_' >&3
wait_for 'S1_SLOT_B=empty_' "slot B is still empty"

# 2. The signed update goes in, and brings the new key with it.
echo "echo keep-$$ > /var/lib/update-test-token; sync; helmsman-update install $U/v2.ext4" >&3
wait_for "signature verified (key $REL, release.pub)" "the release signature is verified"
wait_for 'payload sha256 verified' "payload downloaded and its checksum verified"
wait_for "slot b ($V2) will be tried on the next boot" "v2 written to slot B, trial boot set"
wait_n 2 "second boot reaches a shell prompt"
echo 'echo B2WAIT_$(for i in $(seq 200); do helmsman-update status | grep -q DEFAULT=b && { echo kept; exit; }; sleep 2; done)' >&3
wait_for 'B2WAIT_kept' "helmsman-health marked slot B good"
echo 'echo K2_$(sed -n "s/^VERSION=//p" /etc/helmsman-release)_$(cat /var/lib/update-test-token)_$(helmsman-update keys | tr "\n" _)' >&3
wait_for "K2_${V2}_keep-$$_SIGNED_UPDATES=required_KEY=$NEXT next.pub_" "slot B runs $V2 and trusts the next key only"
echo 'echo L2_$(grep -c "signature verified (key" /var/log/helmsman-update.log)_' >&3
wait_for 'L2_1_' "the verified signature is in the update log"

# 3. The retired key is out; the next key is in.
refused R4 retired
wait_for 'R4_rc1_0_NEXT=b_' "an update signed by the retired release key is refused"
wait_for 'which this image does not trust' "... because slot B no longer trusts it"
echo "helmsman-update install $U/v3.ext4 --no-reboot; echo I3_\$(helmsman-update status | grep -E 'NEXT|SLOT_A' | cut -d' ' -f1 | tr '\\n' _)" >&3
wait_for "signature verified (key $NEXT, next.pub)" "the next key's signature is verified"
wait_for "I3_NEXT=a_SLOT_A=${V3}_" "v3, signed by the next key, is written to slot A"

echo 'poweroff' >&3
for ((i=0; i<TIMEOUT; i+=2)); do
  kill -0 $QPID 2>/dev/null || { echo "ok: clean poweroff (~${i}s)"; echo PASS; exit 0; }
  sleep 2
done
fail "qemu still running after poweroff"
