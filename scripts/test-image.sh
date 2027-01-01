#!/usr/bin/env bash
# Host-side test of overlay/usr/sbin/helmsman-image. First with a stand-in for ctr that only
# remembers names; then, with sudo and build/rootfs, against the image's real containerd, in its
# own mount namespace and with its state in a temp directory (skipped without). No QEMU needed.
set -uo pipefail
cd "$(dirname "$0")/.."
T=$(mktemp -d) || exit 1
CTD=
trap '[ -z "$CTD" ] || { sudo kill $CTD; wait $CTD 2>/dev/null; }; sudo -n rm -rf "${T:?}" 2>/dev/null || rm -rf "${T:?}"' EXIT
IMG=$PWD/overlay/usr/sbin/helmsman-image
R=$T/root; D=$R/var/lib/helmsman/images; P=$R/var/lib/helmsman/pods
mkdir -p "$T/a" "$R/var/lib/helmsman" "$R/etc/containerd"
cp overlay/etc/containerd/config.toml "$R/etc/containerd/"

pass=0; failed=0
ok()  { echo "ok: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; failed=$((failed+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1: $(cat "$T/out")"; fi; }
i() { sh "$IMG" "$@" >"$T/out" 2>&1; }
said() { grep -q -e "$1" "$T/out"; }
make() { f=$1; shift; python3 scripts/fake-image.py "$T/a/$f" "$@"; }

# The stand-in: $T/have is what it holds. It reads the names as containerd does.
cat > "$T/ctr" <<E
[ ! -e $T/broken ] || { echo "ctr: broken" >&2; exit 1; }
shift 2
case "\$1 \$2" in
  "images ls") cat $T/have ;;
  "images label") echo "\$3 \$4" >> $T/labels ;;
  "images import") cat > $T/imported; echo import >> $T/imports
    [ -e $T/mute ] || tar -xOf $T/imported --wildcards '*manifest.json' 2>/dev/null | jq -r '.[].RepoTags[]' | sed 's|^[^/]*\$|library/&|; s|^|docker.io/|' >> $T/have
    [ -e $T/mute ] || tar -xOf $T/imported --wildcards '*index.json' 2>/dev/null | jq -r '.manifests[].annotations["io.containerd.image.name"] // empty' >> $T/have ;;
esac
E
export HELMSMAN_ROOT=$R HELMSMAN_CTR="sh $T/ctr"
: > "$T/have"; : > "$T/labels"; : > "$T/imports"
B=docker.io/library/box
make one.tar $B:1; make two.tar $B:2 --text two; make both.tar $B:1 $B:2 --text both; make pair.tar $B:2 $B:3 --text pair
make noname.tar; make arm.tar $B:1 --arch arm64; make oci.tar reg.lan:5000/x/app:1 --format oci; make short.tar app:1 --format oci
make new.tar $B:9 --format new; make one-again.tar $B:1 --text newer
head -c 200000 "$T/a/one.tar" > "$T/a/cut.tar"; gzip -c "$T/a/two.tar" > "$T/a/two.tar.gz"; head -c 100000 "$T/a/two.tar.gz" > "$T/a/cut.tar.gz"
echo hello > "$T/a/text"; tar -cf "$T/a/other.tar" -C "$T/a" text
mkdir "$T/a/u" && tar -C "$T/a/u" -xf "$T/a/one.tar" && tar -C "$T/a/u" -cf "$T/a/dot.tar" .

check "check: docker, OCI, both, gzip, ./ in front of the names" 'i check "$T"/a/{one,oci,new,dot}.tar "$T/a/two.tar.gz" && said "one.tar: ok, $B:1$" && said "oci.tar: ok, reg.lan:5000/x/app:1$"'
check "no names" '! i check "$T/a/noname.tar" && said "images have no names"'
check "another architecture" '! i check "$T/a/arm.tar" && said "has images for .arm64."'
check "cut short, plain and gzipped" '! i check "$T/a/cut.tar" && said "incomplete\|not all of it" && ! i check "$T/a/cut.tar.gz" && said "not all of it"'
check "not an archive of images" '! i check "$T/a/text" && said "not a tar archive" && ! i check "$T/a/other.tar" && said "holds no container images"'
check "an OCI name that is not in full" '! i check "$T/a/short.tar" && said "not a full name"'

check "add: kept, loaded and pinned" 'i add "$T/a/one.tar" && said "$B:1 added" && [ "$(ls "$D" | wc -l)" = 2 ] && grep -qx "$B:1" "$T/have" && grep -q "^$B:1 io.cri-containerd.pinned=pinned$" "$T/labels"'
check "readable by root only" '[ "$(stat -c %a "$D" "$D"/*.tar | tr "\n" " ")" = "700 600 " ]'
check "add a bad one: nothing changes" '! i add "$T/a/two.tar" "$T/a/cut.tar" && said "nothing was changed" && [ "$(ls "$D" | wc -l)" = 2 ]'
check "the same again: still one" 'i add "$T/a/one.tar" && [ "$(ls "$D" | wc -l)" = 2 ]'
check "newer, with the same name, from stdin: replaces" 'sh "$IMG" add - < "$T/a/one-again.tar" >"$T/out" 2>&1 && said "$B:1 replaced" && [ "$(ls "$D" | wc -l)" = 2 ]'
check "one image in two archives at once: refused" '! i add "$T/a/two.tar" "$T/a/pair.tar" && said "in two of these archives"'
check "an archive with all of them replaces" 'i add "$T/a/both.tar" && [ "$(ls "$D" | wc -l)" = 2 ]'
check "one with only a part of them does not" '! i add "$T/a/pair.tar" && said "which also has $B:1" && [ "$(cat "$D"/*.names | wc -l)" = 2 ]'
check "list" 'i list && said "^Loaded .*$B:1$" && said "^Loaded .*$B:2$"'
touch "$T/broken"
check "containerd refuses: not kept" '! i add "$T/a/oci.tar" && said "was not added" && [ "$(ls -A "$D" | wc -l)" = 2 ]'
check "containerd does not answer: Unknown" 'i list && said "^Unknown"'; rm "$T/broken"
touch "$T/mute"; check "containerd says yes, but the image is not there: not kept" '! i add "$T/a/oci.tar" && said "did not make reg.lan" && [ "$(ls -A "$D" | wc -l)" = 2 ]'; rm "$T/mute"

: > "$T/have"; : > "$T/imports"
check "load: what containerd lacks" 'i list && said "^NotLoaded" && i load && [ "$(wc -l < "$T/imports")" = 1 ] && i list && ! said NotLoaded'
check "load again: nothing to do" 'i load && [ "$(wc -l < "$T/imports")" = 1 ]'
mkdir "$D/.new.x"; echo x > "$D/.new.x/1.tar"; echo x > "$D/0123.tar"
check "what a power cut left is cleaned up" 'i load && [ "$(ls -A "$D" | wc -l)" = 2 ]'

mkdir "$P"; printf 'spec:\n  containers:\n  - name: c\n    image: "box:1"   # ours\n  - image: nginx\n' > "$P/web.yaml"
echo '{"spec":{"initContainers":[{"image":"box:2"}],"containers":[{"image":"reg.lan/x:1"}]}}' > "$P/js.json"
check "missing: what the pods need, pause too" '! i missing && [ "$(sort "$T/out" | tr "\n" "|")" = "every-pod: registry.k8s.io/pause:3.10|js: reg.lan/x:1|web: docker.io/library/nginx:latest|" ]'
check "remove, by a short name: not pinned any more" ': > "$T/labels"; i remove box:1 && [ "$(ls "$D" | wc -l)" = 0 ] && grep -q "^$B:1 io.cri-containerd.pinned=$" "$T/labels" && ! i remove box:1'
unset HELMSMAN_CTR
check "on a disk image, without containerd: only kept" 'i add "$T/a/one.tar" && i list && said "^Unknown .*$B:1$"'

# The real one.
BIN=$PWD/build/rootfs/usr/bin CRICTL=$(ls build/k8s-bin/crictl-* 2>/dev/null | head -1)
if ! sudo -n true 2>/dev/null || [ ! -x "$BIN/containerd" ] || [ -z "$CRICTL" ]; then
  echo "skipped: the real containerd (needs sudo, build/rootfs, and crictl from test-registry-pull.sh)"
else
  rm -f "${D:?}"/*; S=$T/run/containerd.sock
  { echo 'disabled_plugins = ["io.containerd.internal.v1.opt"]'
    sed "s|\"/var/lib/containerd\"|\"$T/lib\"|; s|\"/run/containerd|\"$T/run|" overlay/etc/containerd/config.toml; } > "$T/config.toml"
  sudo unshare --mount --propagation private "$BIN/containerd" --config "$T/config.toml" > "$T/containerd.log" 2>&1 & CTD=$!
  for _ in $(seq 100); do sudo "$BIN/ctr" -a "$S" version >/dev/null 2>&1 && break; sleep 0.2; done
  i() { sudo env HELMSMAN_ROOT="$R" HELMSMAN_CTR="$BIN/ctr -a $S" sh "$IMG" "$@" >"$T/out" 2>&1; }
  cri() { sudo "$CRICTL" --runtime-endpoint "unix://$S" --image-endpoint "unix://$S" "$@" 2>/dev/null; }
  pinned() { for _ in $(seq 20); do [ "$(cri images -o json | jq -r --arg n "$1" '.images[] | select(.repoTags | index($n)) | .pinned // false')" = "$2" ] && return 0; sleep 0.2; done; return 1; }
  make app.tar reg.lan:5000/x/app:1 --format oci --text app; gzip -c "$T/a/app.tar" > "$T/a/app.tar.gz"
  check "containerd takes an old docker archive" 'i add "$T/a/one.tar" && i list && said "^Loaded .*$B:1$"'
  check "the kubelet's side sees it, pinned" 'pinned $B:1 true'
  check "several archives, gzipped OCI, and one of a newer docker without its arm64 part" 'i add "$T/a/app.tar.gz" "$T/a/new.tar" "$T/a/two.tar" && [ "$(sudo sh -c "cat $D/*.names" | wc -l)" = 4 ] && pinned reg.lan:5000/x/app:1 true && pinned $B:9 true'
  check "replaced: the new one is what runs" 'a=$(cri inspecti -q $B:1 | jq -r .status.id); i add "$T/a/one-again.tar" && b=$(cri inspecti -q $B:1 | jq -r .status.id); [ -n "$b" ] && [ "$a" != "$b" ] && pinned $B:1 true'
  cri rmi $B:9 >/dev/null; check "gone from containerd: load brings it back" 'i list && said "^NotLoaded .*$B:9" && i load && pinned $B:9 true'
  check "remove: still there, but the kubelet may clean it up" 'i remove box:2 && pinned $B:2 false'
fi

echo "$pass passed, $failed failed"
[ $failed -eq 0 ] && echo PASS
