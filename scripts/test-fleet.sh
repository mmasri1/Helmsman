#!/usr/bin/env bash
# Fast host-side test of scripts/helmsman-fleet.sh. No node or sshd needed: a stand-in for ssh
# plays the nodes, each a directory with what it would answer. An install, a reboot and the boot
# after it are played too, as the directory says: see "ssh" below.
set -uo pipefail
cd "$(dirname "$0")/.."
T=$(mktemp -d) || exit 1
trap 'rm -rf "${T:?}"' EXIT
export HELMSMAN_SSH="bash $T/ssh" HELMSMAN_FLEET=$T/fleet.conf POLL=0 WAIT=3 N=$T/n
mkdir "$T/n"

pass=0; failed=0
ok()  { echo "ok: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; failed=$((failed+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1: $(cat "$T/out")"; fi; }
f() { scripts/helmsman-fleet.sh "$@" >"$T/out" 2>&1 </dev/null; }
said() { grep -Eq -e "$1" "$T/out"; }
touched() { grep -q "$2" "$N/$1/log" 2>/dev/null; }

cat > "$T/ssh" <<'S'
# The last two arguments are root@HOST and the command. Each node is $N/HOST:
#   boot version health(ok|sick)  what it says;  log  the commands it got
#   next      the version an install or the channel offers;  after  what it runs after the reboot (default: next)
#   install   printed instead of a normal install, with the exit status in install.rc
#   stays     it never comes back from a reboot;  keeps=no  the new OS is never marked good
cmd=${*: -1} d=$N/$(t=${*: -2:1}; echo "${t#root@}")
[ -d "$d" ] && [ ! -e "$d/gone" ] || { echo "ssh: connect to host: No route to host" >&2; exit 255; }
echo "$* " >> "$d/args"; echo "$cmd" >> "$d/log"
v=$(cat "$d/version")
down() { [ ! -e "$d/stays" ] || { touch "$d/gone"; exit 255; }; echo "$RANDOM$RANDOM" > "$d/boot"; }
case $cmd in
  'cat /proc/sys/kernel/random/boot_id') cat "$d/boot" ;;
  'echo BOOT='*) echo "BOOT=$(cat "$d/boot")"; echo "VERSION=$v"; echo UP=7300
    if [ "$(cat "$d/health")" = ok ]; then echo HEALTH=ok; echo "WARN=time         no sync"; else echo HEALTH=FAIL; echo "FAIL=containerd   does not answer"; fi ;;
  'curl -fs --max-time 5'*) [ "$(cat "$d/health")" = ok ] || { echo "containerd   does not answer"; exit 1; } ;;
  'helmsman-drain reboot') [ ! -e "$d/nodrain" ] || { echo "helmsman-drain: not rebooting"; exit 1; }
    echo "helmsman-drain: node is drained"; down; exit 255 ;;
  'helmsman-update '*)
    if [ -e "$d/install" ]; then cat "$d/install"; exit "$(cat "$d/install.rc" 2>/dev/null || echo 0)"; fi
    n=$(cat "$d/next")
    [ "$n" != "$v" ] || { echo "helmsman-update: up to date ($v)"; exit 0; }
    echo "helmsman-update: slot b ($n) will be tried on the next boot; slot a stays the default until it is marked good"
    cat "$d/after" 2>/dev/null > "$d/v" || echo "$n" > "$d/v"; mv "$d/v" "$d/version"; down; exit 255 ;;
  'sed -n s/^VERSION=//p /etc/helmsman-release') echo "$v" ;;
  'grep -F '*) [ ! -e "$d/unkept" ] ;;
  'helmsman-doctor bundle -') if [ -e "$d/nobundle" ]; then echo "not gzip"; else echo bundle | gzip; fi ;;
  'helmsman-pod add -'|'helmsman-image add -') cat > "$d/stdin"; [ "$(cat "$d/health")" = ok ] || { echo "no space" >&2; exit 1; }; echo added ;;
  *) echo "did: $cmd"; [ "$(cat "$d/health")" = ok ] ;;
esac
S
fresh() { # four nodes, all well, that an update takes from v1 to v2
  for h in "$N"/*; do [ ! -d "$h" ] || rm -rf "${h:?}"; done
  for h in h1 h2 h3 h4; do mkdir "$N/$h"; echo "b-$h" > "$N/$h/boot"; echo v1 > "$N/$h/version"; echo v2 > "$N/$h/next"; echo ok > "$N/$h/health"; done
}
fresh

# The list.
check "no list yet" '! f list && said "no nodes in"'
check "add" 'f add a h1 lab && f add b h2:2222 lab,x && f add c h3 && f add d h4 && f list && [ "$(wc -l < "$T/out")" = 5 ]'
check "add again changes it" 'f add d h4:22 y && f list d && said "^d +h4:22 +y$" && [ "$(grep -c "^d " "$T/fleet.conf")" = 1 ]'
check "groups and names, each node once, in the order of the list" 'f list c,@lab,a && [ "$(awk "NR>1 {print \$1}" "$T/out" | tr "\n" " ")" = "a b c " ]'
check "an unknown name or group" '! f list nope && said "no such node" && ! f list @nope && said "no such node"'
check "odd names and addresses are refused" '! f add all h1 && ! f add "x;y" h1 && ! f add x -oProxyCommand=id && ! f add x h1:0 && said "not a host name"'
cp "$T/fleet.conf" "$T/good"
for l in "a h9" "bad" "e h5 g g2" "e -o" "all h1"; do
  { cat "$T/good"; echo "$l"; } > "$T/fleet.conf"; check "a bad line stops everything: '$l'" '! f run all true && said "fleet.conf:5:" && ! touched h1 true'
done
{ echo '# ours'; echo; sed 's/$/\r/' "$T/good"; } > "$T/fleet.conf"; check "comments, empty lines and CRLF are fine" 'f list all && [ "$(wc -l < "$T/out")" = 5 ]'
cp "$T/good" "$T/fleet.conf"
check "remove" 'f add e h9 && f remove e && ! f remove e && said "no node e"'

# All at once.
check "run: each line with its node, arguments kept apart" 'f run @lab helmsman-pod list "a b" && said "^a: did: helmsman-pod list a\\\\ b$" && said "^b: did:"'
check "the port and the options reach ssh" 'grep -q -e "-p 2222 root@h2" "$N/h2/args" && HELMSMAN_SSH_OPTS="-J jump" f run b id && grep -q -e "-J jump" "$N/h2/args"'
check "fewer at once than nodes" 'PARALLEL=1 f run all id && [ "$(grep -c "did: id" "$T/out")" = 4 ] && PARALLEL=3 f run all id && [ "$(grep -c "did: id" "$T/out")" = 4 ]'
touch "$N/h3/gone"; check "run: one that fails is named, the others ran" '! f run all id && said "failed on: c$" && [ "$(grep -c "did: id" "$T/out")" = 3 ]'
echo sick > "$N/h2/health"
check "status: fine, sick and unreachable" '! f status && said "^a +v1 +2h +ok +time$" && said "^b +v1 +2h +FAIL +containerd$" && said "^c +- +- +unreachable +ssh: connect"'
fresh; check "status: exit 0 when all are well" 'f status && f doctor'
check "set" 'f set @lab NTP=pool.ntp.org "SYSCTLS=a.b=1 2" && touched h1 "^helmsman-config set NTP=pool.ntp.org SYSCTLS=a.b=1..2$"'
check "set: an address is for one node only" '! f set all HOSTNAME=x && said "one node at a time" && f set a HOSTNAME=x && ! f set a x && said "expected KEY=VALUE"'
printf 'apiVersion: v1\nkind: Pod\nmetadata:\n  name: web\nspec: {hostNetwork: true}\n' > "$T/web.yaml"; sed 's/Pod/Job/' "$T/web.yaml" > "$T/job.yaml"
check "pod: the manifest arrives" 'f pod @lab "$T/web.yaml" && cmp -s "$T/web.yaml" "$N/h1/stdin" && cmp -s "$T/web.yaml" "$N/h2/stdin"'
fresh; check "pod: a bad one reaches no node" '! f pod @lab "$T/web.yaml" "$T/job.yaml" && said "nothing was changed" && [ ! -e "$N/h1/stdin" ]'
head -c 3000000 /dev/urandom > "$T/img.tar"; echo sick > "$N/h1/health"
check "image: one node that fails does not keep the other from it" '! f image @lab "$T/img.tar" && said "failed on: a$" && cmp -s "$T/img.tar" "$N/h2/stdin"'
fresh; touch "$N/h2/nobundle"
check "bundle: a file from each, private; one that is none is named" '! f bundle @lab "$T/b" && said "failed on: b" && [ "$(ls "$T/b" | wc -l)" = 1 ] && gzip -t "$T"/b/helmsman-a-*.tar.gz && [ "$(stat -c %a "$T"/b/*.gz)" = 600 ]'

# reboot, one by one.
fresh; check "reboot asks first" '! f reboot all && said "nothing was changed" && ! touched h1 reboot'
check "reboot: all of them" 'f reboot all --yes && said "done: a b c d$" && [ "$(cat "$N/h4/boot")" != b-h4 ]'
fresh; echo sick > "$N/h2/health"; check "a sick node is not touched, and ends it" '! f reboot all --yes && said "b: not touched: containerd" && said "stopped at b; done before it: a" && ! touched h2 "drain reboot" && ! touched h3 .'
fresh; touch "$N/h1/nodrain"; check "a drain that fails ends it" '! f reboot all --yes && said "stopped at a; done before it: none" && ! touched h2 .'
fresh; touch "$N/h1/stays"; check "one that does not come back ends it, after WAIT" '! f reboot all --yes && said "a: not back after 3s: it does not answer" && ! touched h2 .'

# update.
U=https://u.example/x.ext4
fresh; check "update: each kept its new OS" 'f update @lab $U --yes && said "a: runs v2 and keeps it" && said "done: a b$" && touched h1 "^helmsman-update install https://u.example/x.ext4$"'
check "arguments" '! f update @lab x.ext4 && ! f update @lab $U --channel && said "not both" && ! f update @lab'
fresh; echo v1 > "$N/h1/after"; check "one that fell back ends it" '! f update all $U --yes && said "a: runs v1 again: v2 did not come up healthy" && ! touched h2 .'
fresh; touch "$N/h1/unkept"; check "one that is not marked good ends it" '! f update all $U --yes && said "has not marked it good" && ! touched h2 .'
play() { fresh; printf '%s\n' "$1" > "$N/h1/install"; echo "$2" > "$N/h1/install.rc"; }
play "helmsman-update: sha256 mismatch: expected x" 1; check "an install that fails" '! f update all $U --yes && said "a: the update did not install" && ! touched h2 .'
play "  12% downloading" 255; check "the connection is lost during the install" '! f update all $U --yes && said "connection was lost before the update was installed" && ! touched h2 .'
fresh; echo v1 > "$N/h1/next"; check "--channel: up to date is fine" 'f update @lab --channel --yes && said "done: a b$" && touched h1 "^helmsman-update auto --now$"'
play "helmsman-update: the channel offers v2, whose trial failed here before; staying on v1" 0; check "--channel: failed here before" '! f update all --channel --yes && said "a: was not updated" && ! touched h2 .'
play "helmsman-update: slot b is installed and waits for a reboot" 0; check "--channel: another one waits for a reboot" '! f update all --channel --yes && said "a: was not updated"'
play $'helmsman-update: slot b (v2) will be tried on the next boot; slot a stays the default until it is marked good\nhelmsman-update: reboot postponed: pods' 0
check "--channel: the pods could not leave" '! f update all --channel --yes && said "pods could not be moved away; v2 waits"'

# The words it looks for are still those of helmsman-update.
for w in 'will be tried on the next boot' 'marked good' 'up to date' 'reboot postponed'; do check "helmsman-update still says '$w'" 'grep -q "$w" overlay/usr/sbin/helmsman-update'; done

echo "$pass passed, $failed failed"
[ $failed -eq 0 ] && echo PASS
