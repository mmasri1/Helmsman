#!/usr/bin/env bash
# Sign Helmsman update payloads, so nodes only install updates from someone holding the key.
#
#   scripts/sign-update.sh keygen KEY                # new Ed25519 key pair: KEY (private) and KEY.pub
#   scripts/sign-update.sh sign KEY PAYLOAD [--append]   # write PAYLOAD.sig (and PAYLOAD.sha256 if missing)
#   scripts/sign-update.sh verify PAYLOAD PUB...     # is PAYLOAD.sig good for one of these public keys?
#   scripts/sign-update.sh keyid KEY|KEY.pub         # the 16 hex chars that name a key
#
# The private key stays with whoever releases updates. The public key goes into the image
# (UPDATE_KEYS=KEY.pub scripts/make-image.sh), on the read-only root, and from then on
# `helmsman-update install` refuses any payload without a signature from a key it carries.
#
# PAYLOAD.sig is text, one line per signer: "helmsman-sig-v1 KEYID BASE64". The signature
# covers the payload's sha256 (not the payload bytes, so a node can check it before it
# downloads anything). --append adds a signer instead of replacing the file: sign with the
# old and the new key while nodes move from one to the other.
# Needs openssl 3 on the host.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
die() { echo "sign-update: $*" >&2; exit 1; }
usage() { sed -n '4,7p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

is_private() { openssl pkey -in "$1" -noout -text 2>/dev/null | grep -q '^ED25519 Private-Key'; }
is_public()  { openssl pkey -pubin -in "$1" -noout -text 2>/dev/null | grep -q '^ED25519 Public-Key'; }
# Key id: the first 16 hex chars of the sha256 of the public key (DER). Same for both halves.
keyid() {
  if is_private "$1"; then openssl pkey -in "$1" -pubout -outform DER
  elif is_public "$1"; then openssl pkey -pubin -in "$1" -outform DER
  else die "$1 is not an Ed25519 key"; fi | sha256sum | cut -c1-16
}

[ $# -gt 0 ] || usage
cmd=$1; shift
case $cmd in
  keygen)
    [ $# -eq 1 ] || usage
    key=$1
    [ ! -e "$key" ] && [ ! -e "$key.pub" ] || die "$key or $key.pub exists: not overwriting a key"
    (umask 077 && openssl genpkey -algorithm ED25519 -out "$key")
    openssl pkey -in "$key" -pubout -out "$key.pub"
    echo "private key: $key (keep it off the nodes and out of git)"
    echo "public key:  $key.pub (id $(keyid "$key.pub")); bake it in with UPDATE_KEYS=$key.pub scripts/make-image.sh"
    ;;
  sign)
    append=; args=()
    for a in "$@"; do case $a in --append) append=1 ;; -*) die "unknown argument: $a" ;; *) args+=("$a") ;; esac; done
    [ ${#args[@]} -eq 2 ] || usage
    key=${args[0]} payload=${args[1]}
    [ -f "$key" ] || die "no such key: $key"
    is_private "$key" || die "$key is not an Ed25519 private key"
    [ -f "$payload" ] || die "no such payload: $payload"
    sum=$(sha256sum "$payload" | cut -d' ' -f1)
    if [ -f "$payload.sha256" ]; then
      [ "$(head -1 "$payload.sha256" | cut -d' ' -f1)" = "$sum" ] || die "$payload.sha256 does not match $payload"
    else
      (cd "$(dirname "$payload")" && sha256sum "$(basename "$payload")" > "$(basename "$payload").sha256")
    fi
    t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
    printf 'helmsman-update-v1\nsha256:%s\n' "$sum" > "$t/msg"
    openssl pkeyutl -sign -inkey "$key" -rawin -in "$t/msg" -out "$t/sig" || die "signing failed"
    id=$(keyid "$key")
    line="helmsman-sig-v1 $id $(base64 -w0 "$t/sig")"
    if [ -n "$append" ] && [ -f "$payload.sig" ]; then
      { grep -v "^helmsman-sig-v1 $id " "$payload.sig" || true; echo "$line"; } > "$t/new"
      cat "$t/new" > "$payload.sig"
    else
      echo "$line" > "$payload.sig"
    fi
    echo "signed $payload with key $id: $payload.sig ($(grep -c '^helmsman-sig-v1 ' "$payload.sig") signature(s))"
    ;;
  verify)
    [ $# -ge 2 ] || usage
    payload=$1; shift
    [ -f "$payload" ] || die "no such payload: $payload"
    # The check itself is the node's: helmsman-update verify, pointed at these keys.
    t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
    mkdir "$t/keys"
    n=0
    for pub in "$@"; do
      is_public "$pub" || die "$pub is not an Ed25519 public key"
      n=$((n+1)); cp "$pub" "$t/keys/$n-$(basename "$pub" .pub).pub"
    done
    HELMSMAN_ROOT=$t HELMSMAN_UPDATE_KEYS=$t/keys sh "$here/../overlay/usr/sbin/helmsman-update" verify "$payload"
    ;;
  keyid)
    [ $# -eq 1 ] || usage
    [ -f "$1" ] || die "no such key: $1"
    keyid "$1"
    ;;
  -h|--help|help) usage ;;
  *) die "unknown command: $cmd" ;;
esac
