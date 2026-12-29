#!/usr/bin/env bash
# helmsman-fleet: look after many Helmsman nodes from your own machine, over SSH.
#
#   helmsman-fleet.sh list [NODES]                  # the nodes in the list, with address and groups
#   helmsman-fleet.sh add NAME ADDRESS[:PORT] [GROUP,...]   # put a node in the list, or change it
#   helmsman-fleet.sh remove NAME                   # take it off the list; the node itself is left alone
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
set -euo pipefail

PARALLEL=${PARALLEL:-16}        # how many nodes at once
SSH=${HELMSMAN_SSH:-ssh}        # tests put a stand-in here

die() { echo "helmsman-fleet: $*" >&2; exit 1; }
say() { echo "helmsman-fleet: $*"; }
usage() { sed -n '4,6p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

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

[ $# -gt 0 ] || usage
cmd=$1; shift
case $cmd in
  list|add|remove) "cmd_$cmd" "$@" ;;
  *) usage ;;
esac
