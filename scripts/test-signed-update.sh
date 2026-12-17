#!/usr/bin/env bash
# Fast host-side test of signed updates: scripts/sign-update.sh and the signature checks in
# overlay/usr/sbin/helmsman-update. Like test-update.sh, no image, QEMU or root is needed:
# slots are ext4 image files and the update keys are a directory (HELMSMAN_UPDATE_KEYS).
# Needs e2fsprogs, grub-editenv (grub-common), openssl 3, curl and python3 on the host.
set -uo pipefail
cd "$(dirname "$0")/.."
UPD=$PWD/overlay/usr/sbin/helmsman-update
SIGN=$PWD/scripts/sign-update.sh
T=$(mktemp -d)
PORT=${PORT:-$((20000 + RANDOM % 20000))}
HPID=
trap 'kill $HPID 2>/dev/null; rm -rf "$T"' EXIT
export PATH="$PATH:/usr/sbin:/sbin"

pass=0; failed=0
ok()  { echo "ok: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; failed=$((failed+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

mkroot() { # image-file version [size]
  local d=$T/tree-$RANDOM
  mkdir -p "$d/etc" "$d/usr/sbin" "$d/boot" "$d/var"
  printf 'NAME=Helmsman\nVERSION=%s\n' "$2" > "$d/etc/helmsman-release"
  printf '#!/bin/sh\n' > "$d/usr/sbin/init"
  echo kernel > "$d/boot/vmlinuz-6"; echo initrd > "$d/boot/initrd.img-6"
  ln -s boot/vmlinuz-6 "$d/vmlinuz"; ln -s boot/initrd.img-6 "$d/initrd.img"
  mkfs.ext4 -q -F -L helmsman-root -d "$d" "$1" "${3:-24M}"
  rm -rf "$d"
}
export HELMSMAN_ROOT=$T/root HELMSMAN_CMDLINE=$T/cmdline HELMSMAN_GRUBENV=$T/grubenv \
       HELMSMAN_SLOT_A=$T/slot-a.img HELMSMAN_SLOT_B=$T/slot-b.img HELMSMAN_REBOOT="touch $T/rebooted" \
       HELMSMAN_DRAIN="${HELMSMAN_DRAIN:-sh $PWD/overlay/usr/sbin/helmsman-drain}" \
       HELMSMAN_UPDATE_KEYS=$T/keys
upd() { sh "$UPD" "$@" >"$T/out" 2>&1; }
st()  { sh "$UPD" status 2>/dev/null | sed -n "s/^$1=//p"; }
slotb() { st SLOT_B | cut -d' ' -f1; }
expect_fail() { # label pattern args...
  local label=$1 pat=$2; shift 2
  if upd "$@"; then bad "$label (exit 0)"; elif grep -q -e "$pat" "$T/out"; then ok "$label"; else bad "$label: $(cat "$T/out")"; fi
}
expect_ok() { local label=$1; shift; if upd "$@"; then ok "$label"; else bad "$label: $(cat "$T/out")"; fi; }
# Slot A boots v1 and stays booted: every install below goes into slot B.
reset() { mkfs.ext4 -q -F -L helmsman-root-b "$T/slot-b.img" 64M; grub-editenv "$T/grubenv" set slot=a try_slot=; }
mkroot "$T/slot-a.img" v1 64M
grub-editenv "$T/grubenv" create
echo "BOOT_IMAGE=/vmlinuz root=PARTUUID=0badc0de-02 ro helmsman.slot=a" > "$T/cmdline"
mkdir -p "$T/keys"; reset

# sign-update.sh: keys and signature files.
"$SIGN" keygen "$T/release.key" > "$T/out" 2>&1 && ok "keygen" || bad "keygen: $(cat "$T/out")"
"$SIGN" keygen "$T/next.key" >/dev/null 2>&1; "$SIGN" keygen "$T/stranger.key" >/dev/null 2>&1
check "keygen: private key is 0600, public key beside it" '[ "$(stat -c %a "$T/release.key")" = 600 ] && grep -q "BEGIN PUBLIC KEY" "$T/release.key.pub"'
check "keygen never overwrites a key" '! "$SIGN" keygen "$T/release.key" 2>/dev/null'
REL=$("$SIGN" keyid "$T/release.key"); NEXT=$("$SIGN" keyid "$T/next.key")
check "keyid: 16 hex chars, the same for both halves of a pair" '[[ $REL =~ ^[0-9a-f]{16}$ ]] && [ "$REL" = "$("$SIGN" keyid "$T/release.key.pub")" ]'
mkroot "$T/v2.ext4" v2
"$SIGN" sign "$T/release.key" "$T/v2.ext4" > "$T/out" 2>&1 && ok "sign v2" || bad "sign: $(cat "$T/out")"
check "sign wrote one signature line and the .sha256" '[ "$(grep -c "^helmsman-sig-v1 $REL " "$T/v2.ext4.sig")" = 1 ] && (cd "$T" && sha256sum -c --quiet v2.ext4.sha256)'
check "sign refuses a public key" '! "$SIGN" sign "$T/release.key.pub" "$T/v2.ext4" 2>/dev/null'
mkroot "$T/stale.ext4" stale; echo "$(printf 'b%.0s' $(seq 64))  stale.ext4" > "$T/stale.ext4.sha256"
check "sign refuses a payload whose .sha256 is stale" '! "$SIGN" sign "$T/release.key" "$T/stale.ext4" 2>/dev/null && [ ! -e "$T/stale.ext4.sig" ]'
check "sign-update verify: good for its key, not for another" '"$SIGN" verify "$T/v2.ext4" "$T/release.key.pub" >/dev/null 2>&1 && ! "$SIGN" verify "$T/v2.ext4" "$T/stranger.key.pub" >/dev/null 2>&1'

# No keys in the image: unsigned updates work as before, and nothing pretends to check.
check "keys: no keys, signatures off" '[ "$(sh "$UPD" keys)" = SIGNED_UPDATES=off ]'
expect_ok "without keys a signed payload installs" install "$T/v2.ext4" --no-reboot
check "without keys it says the signature was not checked" 'grep -q "no update keys, so the signature was not checked" "$T/out"'
reset

# One key in the image: signatures are required.
cp "$T/release.key.pub" "$T/keys/release.pub"
check "keys: one key, signatures required" '[ "$(sh "$UPD" keys | tr "\n" _)" = "SIGNED_UPDATES=required_KEY=$REL release.pub_" ]'
mkroot "$T/unsigned.ext4" unsigned; (cd "$T" && sha256sum unsigned.ext4 > unsigned.ext4.sha256)
cp "$T/slot-b.img" "$T/slot-b.before"
expect_fail "an unsigned payload is refused, checksum or not" "only installs signed updates" install "$T/unsigned.ext4" --no-reboot
"$SIGN" sign "$T/stranger.key" "$T/unsigned.ext4" >/dev/null 2>&1
expect_fail "a payload signed by an unknown key is refused" "which this image does not trust" install "$T/unsigned.ext4" --no-reboot
mkroot "$T/evil.ext4" evil; cp "$T/v2.ext4.sig" "$T/evil.ext4.sig"
expect_fail "another payload's signature is refused" "does not match this payload" install "$T/evil.ext4" --no-reboot
expect_fail "the same with a matching --sha256" "does not match this payload" install "$T/evil.ext4" --sha256 "$(sha256sum "$T/evil.ext4" | cut -d' ' -f1)" --no-reboot
sed "s/ [A-Za-z0-9+\/=]*$/ $(head -c 64 /dev/zero | base64 -w0)/" "$T/v2.ext4.sig" > "$T/forged.sig"
expect_fail "a forged signature under a trusted key id is refused" "does not match this payload" install "$T/v2.ext4" --sig "$T/forged.sig" --no-reboot
echo "not a signature" > "$T/junk.sig"
expect_fail "a signature file with no signature is refused" "holds no helmsman-sig-v1 signature" install "$T/v2.ext4" --sig "$T/junk.sig" --no-reboot
expect_fail "a missing --sig file is refused" "no such signature file" install "$T/v2.ext4" --sig "$T/nowhere.sig" --no-reboot
check "slot B untouched and nothing set to boot after the refusals" 'cmp -s "$T/slot-b.img" "$T/slot-b.before" && [ "$(st NEXT)" = a ]'

LOGLINES=$(wc -l < "$T/root/var/log/helmsman-update.log")
expect_ok "verify accepts the signed v2" verify "$T/v2.ext4"
check "verify names the version and changes nothing, not even the update log" 'grep -q "is Helmsman v2 and would be installed" "$T/out" && cmp -s "$T/slot-b.img" "$T/slot-b.before" && [ "$(wc -l < "$T/root/var/log/helmsman-update.log")" = "$LOGLINES" ]'
expect_fail "verify refuses the unsigned-by-us payload" "does not trust" verify "$T/unsigned.ext4"
expect_ok "the signed v2 installs" install "$T/v2.ext4" --no-reboot
check "signature verified by the release key, and logged" 'grep -q "signature verified (key $REL, release.pub)" "$T/out" && grep -q "signature verified (key $REL" "$T/root/var/log/helmsman-update.log"'
check "slot B holds v2 and boots next" '[ "$(slotb)$(st NEXT)" = v2b ]'
reset
mkroot "$T/v3.ext4" v3; "$SIGN" sign "$T/release.key" "$T/v3.ext4" >/dev/null 2>&1
mv "$T/v3.ext4.sig" "$T/elsewhere.sig"; rm "$T/v3.ext4.sha256"
expect_ok "--sig takes the signature from another file, with no .sha256 at all" install "$T/v3.ext4" --sig "$T/elsewhere.sig" --no-reboot
check "no 'not verified' warning for a signed payload" '! grep -q "not verified" "$T/out"'
reset

# Key rotation: a payload signed by the old and the new key suits nodes trusting either.
mkroot "$T/v4.ext4" v4
"$SIGN" sign "$T/release.key" "$T/v4.ext4" >/dev/null 2>&1; "$SIGN" sign "$T/next.key" "$T/v4.ext4" --append >/dev/null 2>&1
"$SIGN" sign "$T/next.key" "$T/v4.ext4" --append >/dev/null 2>&1
check "--append adds a signer once" '[ "$(grep -c "^helmsman-sig-v1 " "$T/v4.ext4.sig")" = 2 ]'
expect_ok "a node with the old key takes the doubly signed v4" install "$T/v4.ext4" --no-reboot
check "verified with the old key" 'grep -q "signature verified (key $REL" "$T/out"'
reset; rm "$T/keys/release.pub"; cp "$T/next.key.pub" "$T/keys/next.pub"
expect_ok "a node with only the new key takes it too" install "$T/v4.ext4" --no-reboot
check "verified with the new key" 'grep -q "signature verified (key $NEXT, next.pub)" "$T/out"'
reset
expect_fail "the retired key no longer installs anything" "which this image does not trust" install "$T/v2.ext4" --no-reboot
cp "$T/release.key.pub" "$T/keys/release.pub"
check "keys: two keys listed" '[ "$(sh "$UPD" keys | grep -c "^KEY=")" = 2 ]'
expect_ok "with both keys either signer is enough" install "$T/v2.ext4" --no-reboot
reset

# A damaged key directory refuses updates instead of accepting unsigned ones.
rm "$T/keys"/*.pub; echo garbage > "$T/keys/broken.pub"
check "keys: an unusable key file is shown and still requires signatures" '[ "$(sh "$UPD" keys | tr "\n" _)" = "SIGNED_UPDATES=required_INVALID=broken.pub_" ]'
expect_fail "with only an unusable key nothing installs" "does not trust" install "$T/v2.ext4" --no-reboot
openssl genpkey -algorithm RSA -out "$T/rsa.key" 2>/dev/null
openssl pkey -in "$T/rsa.key" -pubout -out "$T/keys/broken.pub" 2>/dev/null
check "keys: only Ed25519 keys count" 'sh "$UPD" keys | grep -q "^INVALID=broken.pub"'
rm "$T/keys/broken.pub"; cp "$T/release.key.pub" "$T/keys/release.pub"

# Downloads: the server holds payload, .sha256 and .sig. Whoever controls it cannot sign.
mkdir -p "$T/www"; W=$T/www
mkroot "$W/v5.ext4" v5; "$SIGN" sign "$T/release.key" "$W/v5.ext4" >/dev/null 2>&1
mkroot "$W/nosig.ext4" nosig; (cd "$W" && sha256sum nosig.ext4 > nosig.ext4.sha256)
# swapped: the attacker's payload and its own true checksum, under v5's signature.
mkroot "$W/swapped.ext4" swapped; (cd "$W" && sha256sum swapped.ext4 > swapped.ext4.sha256); cp "$W/v5.ext4.sig" "$W/swapped.ext4.sig"
# bitflip: the signed checksum and signature are served, the payload is not the signed one.
cp "$W/swapped.ext4" "$W/bitflip.ext4"; sed 's/v5/bitflip/' "$W/v5.ext4.sha256" > "$W/bitflip.ext4.sha256"; cp "$W/v5.ext4.sig" "$W/bitflip.ext4.sig"
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$W" >/dev/null 2>&1 &
HPID=$!
for _ in $(seq 50); do curl -fs "http://127.0.0.1:$PORT/" >/dev/null && break; sleep 0.1; done
U=http://127.0.0.1:$PORT
cp "$T/slot-b.img" "$T/slot-b.before"
expect_fail "a download with no .sig is refused" "only installs signed updates" install "$U/nosig.ext4" --no-reboot
check "... before anything is downloaded" '! grep -q downloading "$T/out"'
expect_fail "a swapped payload with its own checksum is refused" "does not match this payload" install "$U/swapped.ext4" --no-reboot
check "... before anything is downloaded" '! grep -q downloading "$T/out"'
expect_fail "a payload that is not the signed one fails its checksum" "sha256 mismatch" install "$U/bitflip.ext4" --no-reboot
check "slot B untouched, nothing left in the work directory" 'cmp -s "$T/slot-b.img" "$T/slot-b.before" && [ -z "$(ls "$T/root/var/lib/helmsman/update" 2>/dev/null)" ]'
expect_ok "a signed download installs" install "$U/v5.ext4" --no-reboot
check "signature checked first, then downloaded, then the checksum" '[ "$(grep -o -e "signature verified" -e downloading -e "sha256 verified" "$T/out" | tr "\n" ,)" = "signature verified,downloading,sha256 verified," ]'
check "slot B holds v5; the downloaded payload and signature are gone" '[ "$(slotb)" = v5 ] && [ -z "$(ls "$T/root/var/lib/helmsman/update")" ]'
reset
cp "$W/v5.ext4" "$W/bare.ext4"
expect_ok "--sha256 and --sig on the command line: only the payload is fetched" install "$U/bare.ext4" --sha256 "$(cut -d' ' -f1 "$W/v5.ext4.sha256")" --sig "$W/v5.ext4.sig" --no-reboot
reset
expect_fail "... and they do not carry over to another payload" "sha256 mismatch" install "$U/nosig.ext4" --sha256 "$(cut -d' ' -f1 "$W/v5.ext4.sha256")" --sig "$W/v5.ext4.sig" --no-reboot
check "no temporary signature directories left behind" '[ -z "$(ls -d "$T"/root/run/helmsman-sig.* 2>/dev/null)" ]'

echo "$pass passed, $failed failed"
[ "$failed" -eq 0 ] && echo PASS
