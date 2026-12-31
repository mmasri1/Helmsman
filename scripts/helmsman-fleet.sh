#!/usr/bin/env bash
# helmsman-fleet: look after many Helmsman nodes from your own machine, over SSH.
#
#   helmsman-fleet.sh list [NODES]                  # the nodes in the list, with address and groups
#   helmsman-fleet.sh add NAME ADDRESS[:PORT] [GROUP,...]   # put a node in the list, or change it
#   helmsman-fleet.sh remove NAME                   # take it off the list; the node itself is left alone
#   helmsman-fleet.sh run NODES COMMAND...          # run a command on each node, all at once
#   helmsman-fleet.sh status [NODES]                # version, uptime and health of each node
#   helmsman-fleet.sh doctor [NODES]                # what helmsman-doctor finds wrong on each node
#   helmsman-fleet.sh set NODES KEY=VALUE...        # machine settings, as helmsman-config set
#   helmsman-fleet.sh pod NODES FILE...             # run these pods on each node, as helmsman-pod add
#   helmsman-fleet.sh image NODES FILE...           # keep these container images on each node, as helmsman-image add
#   helmsman-fleet.sh bundle NODES [DIR]            # a support bundle from each node, into DIR (default: .)
#   helmsman-fleet.sh reboot NODES [--yes]          # drain and reboot, one node at a time
#   helmsman-fleet.sh update NODES URL|--channel [--yes]    # update the OS, one node at a time
#
# NODES is all, a name, a @group, or several of them: edge-1,@lab
#
# The list is fleet.conf in the current directory, else ~/.config/helmsman/fleet.conf;
# HELMSMAN_FLEET names another file. One node per line, read as data and never sourced:
#   NAME ADDRESS[:PORT] [GROUP,GROUP...]
#
# Each node needs your SSH key (helmsman-config ssh-key add). Your ssh settings, agent and
# known_hosts are used as they are. A node seen for the first time is trusted and remembered; one
# whose host key changed, as after a factory reset, is refused until you clear it with ssh-keygen -R.
# HELMSMAN_SSH_OPTS adds options for ssh, like "-i KEY" or "-J JUMPHOST".
#
# reboot and update do one node after the other. A node with a problem is not touched, and the next one only
# follows when this one is back, healthy and taking pods again. At the first problem everything stops.
set -euo pipefail

PARALLEL=${PARALLEL:-16}        # how many nodes at once
SSH=${HELMSMAN_SSH:-ssh}        # tests put a stand-in here

die() { echo "helmsman-fleet: $*" >&2; exit 1; }
say() { echo "helmsman-fleet: $*"; }
usage() { sed -n '4,15p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

if [ -n "${HELMSMAN_FLEET-}" ]; then FLEET=$HELMSMAN_FLEET
elif [ -f fleet.conf ]; then FLEET=fleet.conf
else FLEET=${XDG_CONFIG_HOME:-$HOME/.config}/helmsman/fleet.conf; fi

NAME_RE='^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$'
is_name() { [[ $1 =~ $NAME_RE ]]; }
is_address() { [[ $1 =~ ^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?(:[1-9][0-9]{0,4})?$ ]]; }   # also keeps options out of ssh's arguments

# The list as "NAME ADDRESS GROUPS" lines (- for no group). A bad line stops everything: leaving
# a node out without a word would be worse.
nodes() {
  [ -f "$FLEET" ] || return 0
  local n a g rest i=0 seen=' '
  while read -r n a g rest || [ -n "$n" ]; do
    i=$((i + 1))
    case $n in ''|'#'*) continue ;; esac
    is_name "$n" && [ "$n" != all ] || die "$FLEET:$i: '$n' is not a node name"
    is_address "$a" || die "$FLEET:$i: '$a' is not an address"
    [ -z "$rest" ] || die "$FLEET:$i: too many words; groups are separated by commas only"
    case $seen in *" $n "*) die "$FLEET:$i: $n is there twice" ;; esac
    seen="$seen$n "
    echo "$n $a ${g:--}"
  done < <(tr -d '\r' < "$FLEET")
}
# select_nodes NODES: the chosen lines, in the order of the list, into SELECTED.
SELECTED=
select_nodes() {
  local list want w
  list=$(nodes) || exit 1
  [ -n "$list" ] || die "no nodes in $FLEET yet: helmsman-fleet.sh add NAME ADDRESS"
  SELECTED=
  IFS=, read -r -a want <<< "$1"
  [ ${#want[@]} -gt 0 ] || die "no nodes given"
  for w in "${want[@]}"; do
    local hit
    hit=$(awk -v w="$w" '
      w == "all" || w == $1 { print; next }
      substr(w, 1, 1) == "@" { n = split($3, g, ","); for (i = 1; i <= n; i++) if (g[i] == substr(w, 2)) { print; next } }' <<< "$list")
    [ -n "$hit" ] || die "no such node or group: '$w' (see helmsman-fleet.sh list)"
    SELECTED="$SELECTED$hit"$'\n'
  done
  SELECTED=$(awk 'NR == FNR { if ($1) want[$1] = 1; next } $1 in want' <(printf '%s' "$SELECTED") <(printf '%s\n' "$list"))
}

cmd_list() {
  [ $# -le 1 ] || usage
  select_nodes "${1:-all}"
  { echo "NAME ADDRESS GROUPS"; echo "$SELECTED"; } | awk '{ printf "%-24s %-28s %s\n", $1, $2, $3 }'
}
write_fleet() { # stdin -> the list
  mkdir -p "$(dirname "$FLEET")"
  cat > "$FLEET.new"; mv "$FLEET.new" "$FLEET"
}
cmd_add() {
  [ $# -ge 2 ] && [ $# -le 3 ] || usage
  is_name "$1" && [ "$1" != all ] || die "'$1' is not a node name"
  is_address "$2" || die "'$2' is not a host name or IPv4 address, with :PORT if it is not 22"
  local g groups=${3-}
  for g in ${groups//,/ }; do is_name "$g" || die "'$g' is not a group name"; done
  nodes >/dev/null
  { [ ! -f "$FLEET" ] || awk -v n="$1" '$1 != n' "$FLEET"; echo "$1 $2${groups:+ $groups}"; } | write_fleet
  say "$1 is in $FLEET"
}
cmd_remove() {
  [ $# -eq 1 ] || usage
  nodes | awk -v n="$1" '$1 == n { f = 1 } END { exit !f }' || die "no node $1 in $FLEET"
  awk -v n="$1" '$1 != n' "$FLEET" | write_fleet
  say "$1 is off the list; the node itself was not changed"
}

# on ADDRESS COMMAND: run a shell command line as root on a node.
on() {
  local host=${1%:*} port=22
  case $1 in *:*) port=${1##*:} ;; esac
  # shellcheck disable=SC2086
  $SSH -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 \
    -o StrictHostKeyChecking=accept-new ${HELMSMAN_SSH_OPTS-} -p "$port" "root@$host" "$2"
}
quoted() { local s; printf -v s '%q ' "$@"; echo "${s% }"; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
# each COMMAND [FILE]: run it on every selected node, PARALLEL at a time, with FILE as its input.
# What it prints goes to $T/NAME.out, errors to $T/NAME.err and the exit status to $T/NAME.rc.
each() {
  local n a g i=0
  while read -r n a g; do
    { rc=0; on "$a" "$1" < "${2:-/dev/null}" > "$T/$n.out" 2> "$T/$n.err" || rc=$?; echo "$rc" > "$T/$n.rc"; } &
    i=$((i + 1))
    [ $((i % PARALLEL)) -ne 0 ] || wait
  done <<< "$SELECTED"
  wait
}
rc_of() { cat "$T/$1.rc"; }
# Print what each node said, with its name in front. Fails when one of them failed.
show_each() {
  local n a g bad=
  while read -r n a g; do
    cat "$T/$n.out" "$T/$n.err" | sed "s/^/$n: /"
    [ "$(rc_of "$n")" = 0 ] || bad="$bad $n"
  done <<< "$SELECTED"
  [ -z "$bad" ] || { echo "helmsman-fleet: failed on:$bad" >&2; return 1; }
}

cmd_run() {
  [ $# -ge 2 ] || usage
  select_nodes "$1"; shift
  # One word is a command line for the shell there, several are a command and its arguments.
  if [ $# -eq 1 ]; then each "$1"; else each "$(quoted "$@")"; fi
  show_each
}

# What a node says about itself, as KEY=VALUE lines. Images from before helmsman-doctor only have
# the kubelet's word.
PROBE='echo BOOT=$(cat /proc/sys/kernel/random/boot_id)
echo VERSION=$(sed -n s/^VERSION=//p /etc/helmsman-release)
echo UP=$(cut -d. -f1 /proc/uptime)
if command -v helmsman-doctor >/dev/null; then
  if d=$(helmsman-doctor --problems); then echo HEALTH=ok; else echo HEALTH=FAIL; fi
  echo "$d" | sed -n "s/^warn  */WARN=/p; s/^FAIL  */FAIL=/p"
elif curl -fs --max-time 5 http://127.0.0.1:10248/healthz >/dev/null; then echo HEALTH=ok
else echo HEALTH=FAIL; echo "FAIL=kubelet not healthy"; fi'
key() { sed -n "s/^$2=//p" "$1" | head -1; }

cmd_status() {
  [ $# -le 1 ] || usage
  select_nodes "${1:-all}"; each "$PROBE"
  local n a g bad= up
  printf '%-24s %-24s %-9s %-12s %s\n' NAME VERSION UP HEALTH PROBLEMS
  while read -r n a g; do
    if [ "$(rc_of "$n")" != 0 ]; then
      bad=1
      printf '%-24s %-24s %-9s %-12s %s\n' "$n" - - unreachable "$(tail -1 "$T/$n.err")"; continue
    fi
    up=$(key "$T/$n.out" UP | awk '{ if ($1 >= 86400) printf "%dd", $1 / 86400; else if ($1 >= 3600) printf "%dh", $1 / 3600; else printf "%dm", $1 / 60 }')
    [ "$(key "$T/$n.out" HEALTH)" = ok ] || bad=1
    # The names of the checks; helmsman-fleet.sh doctor has the rest.
    printf '%-24s %-24s %-9s %-12s %s\n' "$n" "$(key "$T/$n.out" VERSION)" "$up" "$(key "$T/$n.out" HEALTH)" \
      "$(sed -nE 's/^(WARN|FAIL)=([^ ]*).*/\2/p' "$T/$n.out" | paste -sd, -)"
  done <<< "$SELECTED"
  [ -z "$bad" ]
}
cmd_doctor() {
  [ $# -le 1 ] || usage
  select_nodes "${1:-all}"; each 'helmsman-doctor --problems'; show_each
}

several() { [ "$(wc -l <<< "$SELECTED")" -gt 1 ]; }
cmd_set() {
  [ $# -ge 2 ] || usage
  select_nodes "$1"; shift
  local a
  for a in "$@"; do
    case $a in
      HOSTNAME=*|ADDRESS=*) ! several || die "${a%%=*} is different on every machine: set it on one node at a time" ;;
      *=*) ;;
      *) die "expected KEY=VALUE, got '$a'" ;;
    esac
  done
  # Each node checks them itself, and changes nothing if one is wrong.
  each "$(quoted helmsman-config set "$@")"; show_each
}
cmd_pod() {
  [ $# -ge 2 ] || usage
  select_nodes "$1"; shift
  local f here ok=0
  here=$(dirname "$0")/../overlay/usr/sbin/helmsman-pod
  for f in "$@"; do [ -r "$f" ] || die "cannot read $f"; done
  # Mistakes are found here, before the first node gets anything. (The notes about a missing pod
  # network are for the nodes to make: they know whether they are in a cluster.)
  if [ -f "$here" ]; then sh "$here" check "$@" >/dev/null 2> "$T/check" || { cat "$T/check" >&2; die "nothing was changed"; }; fi
  for f in "$@"; do each 'helmsman-pod add -' "$f"; show_each || ok=1; done
  return $ok
}
cmd_image() {
  [ $# -ge 2 ] || usage
  select_nodes "$1"; shift
  local f ok=0
  for f in "$@"; do [ -f "$f" ] && [ -r "$f" ] || die "cannot read $f"; done
  # Each node looks the archive over, also whether all of it arrived, before it keeps it.
  # One that fails does not keep the others from getting theirs.
  for f in "$@"; do
    say "sending $f ($(($(wc -c < "$f") / 1048576)) MiB) to $(wc -l <<< "$SELECTED" | tr -d ' ') node(s), $PARALLEL at a time"
    each 'helmsman-image add -' "$f"; show_each || ok=1
  done
  return $ok
}

cmd_bundle() {
  [ $# -ge 1 ] && [ $# -le 2 ] || usage
  select_nodes "$1"
  local dir=${2:-.} n a g f bad= t
  mkdir -p "$dir"
  t=$(date -u +%Y%m%dT%H%M%SZ)
  say "collecting, this can take a minute"
  each 'helmsman-doctor bundle -'
  while read -r n a g; do
    f=$dir/helmsman-$n-$t.tar.gz
    if [ "$(rc_of "$n")" = 0 ] && gzip -t "$T/$n.out" 2>/dev/null; then
      (umask 077; cat "$T/$n.out" > "$f"); echo "$n: $f"
    else
      bad="$bad $n"; echo "$n: no bundle: $(tail -1 "$T/$n.err")" >&2
    fi
  done <<< "$SELECTED"
  [ -z "$bad" ] || die "failed on:$bad"
  say "look through them before you send them to anyone"
}

WAIT=${WAIT:-1800}               # seconds a node gets to come back healthy
POLL=${POLL:-10}
# Fit to go on with: healthy, ready if it is in a cluster, and taking pods again after its drain.
SETTLED='curl -fs --max-time 5 http://127.0.0.1:10248/healthz >/dev/null || { echo "the kubelet is not healthy"; exit 1; }
[ ! -e /var/lib/helmsman/drain.cordoned ] || { echo "it does not take pods yet"; exit 1; }
s=$(helmsman-drain status 2>&1) || { echo "$s" | tail -1; exit 1; }
case $s in *JOINED=no*|*READY=True*) ;; *) echo "the cluster says it is not ready"; exit 1 ;; esac
! command -v helmsman-doctor >/dev/null || d=$(helmsman-doctor --problems) || { echo "$d" | sed -n "s/^FAIL  *//p" | head -1; exit 1; }'

confirm() { # WHAT
  say "$1, one at a time: $(awk '{ print $1 }' <<< "$SELECTED" | paste -sd' ' -)"
  [ -z "$YES" ] || return 0
  local a=
  read -r -p "Go on? [y/N] " a || true
  case $a in y|Y|yes) ;; *) die "nothing was changed" ;; esac
}
boot_id() { on "$1" 'cat /proc/sys/kernel/random/boot_id' < /dev/null 2>/dev/null; }
# back NAME ADDRESS OLD-BOOT-ID: wait until the node has rebooted and settled.
back() {
  local why='it has not gone down yet' last= id end=$((SECONDS + WAIT))
  while [ $SECONDS -lt $end ]; do
    sleep "$POLL"
    if ! id=$(boot_id "$2") || [ -z "$id" ]; then why='it does not answer'
    elif [ "$id" = "$3" ]; then why='it has not gone down yet'
    elif why=$(on "$2" "$SETTLED" < /dev/null 2>&1); then return 0
    else why=$(tail -1 <<< "$why"); fi
    [ "$why" = "$last" ] || { echo "$1: waiting: $why"; last=$why; }
  done
  echo "$1: not back after ${WAIT}s: $why" >&2
  return 1
}
# one_by_one FUNCTION: FUNCTION NAME ADDRESS for each node; the first failure ends it.
one_by_one() {
  local n a g finished= why
  # The list is on descriptor 3, as ssh would read it from stdin.
  while read -r n a g <&3; do
    if ! why=$(on "$a" "$SETTLED" < /dev/null 2>&1); then
      echo "$n: not touched: $(tail -1 <<< "$why")" >&2; stopped "$n" "$finished"
    fi
    "$1" "$n" "$a" || stopped "$n" "$finished"
    finished="$finished $n"
  done 3<<< "$SELECTED"
  say "done:$finished"
}
stopped() { die "stopped at $1; done before it:${2:- none}. The nodes after it were not touched"; }

YES=
reboot_node() {
  local id rc=0
  id=$(boot_id "$2") && [ -n "$id" ] || { echo "$1: does not answer" >&2; return 1; }
  echo "$1: draining and rebooting"
  on "$2" 'helmsman-drain reboot' < /dev/null 2>&1 | sed "s/^/$1: /" || rc=${PIPESTATUS[0]}
  # 255 is ssh's own: the connection went down with the node. back finds out if it was not that.
  [ "$rc" = 0 ] || [ "$rc" = 255 ] || return 1
  back "$1" "$2" "$id" || return 1
  echo "$1: back and healthy"
}
cmd_reboot() {
  [ $# -ge 1 ] || usage
  local which=$1; shift
  while [ $# -gt 0 ]; do case $1 in --yes) YES=1 ;; *) usage ;; esac; shift; done
  select_nodes "$which"; confirm reboot; one_by_one reboot_node
}

UPDATE=
update_node() {
  local id rc=0 out=$T/$1.update target now
  id=$(boot_id "$2") && [ -n "$id" ] || { echo "$1: does not answer" >&2; return 1; }
  echo "$1: updating from $(on "$2" 'sed -n s/^VERSION=//p /etc/helmsman-release' < /dev/null)"
  on "$2" "$UPDATE" < /dev/null 2>&1 | tr '\r' '\n' | tee "$out" | sed -n "s/^helmsman-/$1: helmsman-/p" || rc=${PIPESTATUS[0]}
  [ "$rc" = 0 ] || [ "$rc" = 255 ] || { echo "$1: the update did not install" >&2; return 1; }
  # Two ways to say it: install names the slot, and auto the version (also one it had installed before).
  target=$(sed -nE 's/^helmsman-update: (slot [ab] \()?([^ )]+)(\)| from the channel) will be tried on the next boot.*/\2/p' "$out" | tail -1)
  if [ -z "$target" ]; then
    [ "$rc" = 0 ] || { echo "$1: the connection was lost before the update was installed" >&2; return 1; }
    grep -q '^helmsman-update: up to date' "$out" && return 0
    # An earlier trial of it failed here, or another version waits for a reboot.
    echo "$1: was not updated, for the reason above" >&2; return 1
  fi
  ! grep -q 'reboot postponed' "$out" || { echo "$1: pods could not be moved away; $target waits for a reboot" >&2; return 1; }
  back "$1" "$2" "$id" || return 1
  # Healthy may still be the old OS, after the new one was given up.
  now=$(on "$2" 'sed -n s/^VERSION=//p /etc/helmsman-release' < /dev/null)
  [ "$now" = "$target" ] || { echo "$1: runs $now again: $target did not come up healthy (helmsman-logs update)" >&2; return 1; }
  # The node keeps it by itself (helmsman-update health); until then the next boot is the old OS.
  # Read from the log: helmsman-update status may get in the way of that.
  local i
  for ((i = 0; i < 30; i++)); do
    if on "$2" "grep -F ' will be tried on the next boot' -A 1000 /var/log/helmsman-update.log | tac | sed '/will be tried on the next boot/q' | grep -qF '($target) marked good'" < /dev/null; then
      echo "$1: runs $target and keeps it"; return 0
    fi
    sleep "$POLL"
  done
  echo "$1: runs $target, but has not marked it good: the next boot would go back" >&2
  return 1
}
cmd_update() {
  [ $# -ge 2 ] || usage
  local which=$1 src= channel=; shift
  while [ $# -gt 0 ]; do
    case $1 in
      --yes) YES=1 ;;
      --channel) channel=1 ;;
      http://*|https://*) [ -z "$src" ] || usage; src=$1 ;;
      *) die "expected the http(s) URL of an update, or --channel; got '$1'" ;;
    esac
    shift
  done
  if [ -n "$channel" ]; then
    [ -z "$src" ] || die "a URL or --channel, not both"
    UPDATE='helmsman-update auto --now'; src='what their channel offers'
  else
    [ -n "$src" ] || usage
    UPDATE=$(quoted helmsman-update install "$src")
  fi
  select_nodes "$which"; confirm "update to $src"; one_by_one update_node
}

[ $# -gt 0 ] || usage
cmd=$1; shift
case $cmd in
  list|add|remove|run|status|doctor|set|pod|image|bundle|reboot|update) "cmd_$cmd" "$@" ;;
  *) usage ;;
esac
