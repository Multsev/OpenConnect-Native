#!/bin/bash
set -euo pipefail

# One system helper owns at most one tunnel. Record its IPv4 gateway route
# before adding it, so a crash between add and disconnect is recoverable.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
script_directory=$(cd "$(dirname "$0")" && pwd)
route_state=/Library/PrivilegedHelperTools/com.max.openconnectnative.gateway
umask 077

valid_ipv4() {
  local octet
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local IFS=.
  for octet in $1; do (( 10#$octet <= 255 )) || return 1; done
}

# A lookup can return a cloned/scoped route. Inspect the exact unscoped
# static host entry in the table, including our protocol marker.
host_entry() {
  netstat -rnW -f inet | awk -v host="$1" '$1 == host && $3 ~ /H/ && $3 !~ /I/ {print $2, $3, $4}'
}

matches_owned() {
  local current flags interface
  read -r current flags interface <<< "$1"
  [[ "$current" == "$2" && "$flags" == *2* && "$flags" == *S* && "$flags" == *G* ]]
}

remove_gateway() {
  [[ -f "$route_state" ]] || return 0
  local host router entry
  read -r host router < "$route_state" || return 1
  valid_ipv4 "$host" && valid_ipv4 "$router" || return 1
  entry=$(host_entry "$host") || return 1
  if matches_owned "$entry" "$router"; then
    route -n delete -host "$host" "$router" || return 1
    entry=$(host_entry "$host") || return 1
    if matches_owned "$entry" "$router"; then return 1; fi
  fi
  rm -f "$route_state"
}

add_gateway() {
  local host=$1 router=$2 entry flags selected
  valid_ipv4 "$host" || return 1
  # Prefer the same active physical uplink as the transport sockets.
  if selected=$("$script_directory/bin/CiscoConnectHelper" --uplink-router); then
    router=$selected
  fi
  remove_gateway || return 1
  entry=$(host_entry "$host") || return 1
  # A pre-existing static host route belongs to its original owner.
  read -r _ flags _ <<< "$entry"
  if [[ "$flags" == *S* ]]; then return 0; fi
  valid_ipv4 "$router" || return 1
  printf '%s %s\n' "$host" "$router" > "$route_state.new"
  mv -f "$route_state.new" "$route_state"
  route -n add -host -proto2 "$host" "$router" || return 1
  entry=$(host_entry "$host") || return 1
  matches_owned "$entry" "$router"
}

case "${1:-}" in
  gateway-add) add_gateway "$2" "$3"; exit ;;
  gateway-remove) remove_gateway; exit ;;
esac

# Other route and interface setup remains delegated to upstream.
# DNS is deliberately withheld: its Darwin implementation mutates the active
# network service, which may be Wi-Fi or an unrelated VPN. CiscoConnectHelper
# installs scoped DNS directly on the OpenConnect utun interface instead.
upstream_script="$script_directory/vpnc-script.upstream"
[[ -x "$upstream_script" ]] || exit 78

INTERNAL_IP4_DNS="" "$upstream_script" "$@"
