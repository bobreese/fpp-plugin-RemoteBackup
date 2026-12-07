#!/bin/bash
# Probe FPP's MultiSync system list for candidate remotes to back up.
# Uses the local fppd HTTP API (GET /api/fppd/multiSyncSystems). Falls
# back gracefully (empty list) if the endpoint is unavailable so the UI
# can still offer the "manually add a remote" path.
#
# FPP reports each system it has seen as one array entry PER ADDRESS it's
# been seen at - a dual-stack device shows up as two (or more) separate
# entries sharing the same hostname/uuid, one for its IPv4 and one for its
# IPv6. A naive per-entry parse (this script's own earlier version) treats
# those as independent candidates and lets whichever one happens to sort
# last silently win - in practice that was always the IPv6 entry, since it
# consistently sorts after the IPv4 one in FPP's own output. Grouping by
# hostname and explicitly picking the best address per group fixes that:
#   1. An address on the same subnet as one of THIS Host's own interfaces,
#      if the group has one (see HOST_RANGES_JSON below - added after a
#      real, confirmed field case).
#   2. Otherwise a real (non-link-local) IPv4 address.
#   3. Otherwise a link-local IPv4 (169.254.x.x) - still IPv4-shaped, but
#      deprioritized below a routable address.
#   4. Otherwise IPv6.
# Then, only if the winning address is STILL not IPv4 (a genuinely
# IPv6-only remote, no IPv4 entry anywhere in its group), try resolving
# <hostname>.local via mDNS/Avahi for an IPv4 A record - FPP images ship
# with Avahi and this is usually how these boxes are reachable by name
# anyway. Falls back to the IPv6 address (which works fine end-to-end) if
# mDNS resolution doesn't turn up anything.
#
# Tier 1 exists because of a real, confirmed field case: a remote dual-homed
# between its built-in eth0 (a private per-remote network it uses to drive
# its own downstream Falcon controllers, e.g. 10.10.10.1/24 - never meant to
# be reached from anywhere but that remote's own hardware behind it) and a
# USB dongle eth1 (the actual LAN the Backup Host can reach it on, e.g.
# 192.168.4.11) gets BOTH addresses reported by FPP's multiSyncSystems API
# under the same hostname. Both are genuinely that remote's own addresses,
# so the old "real IPv4 > link-local > IPv6" priority alone can't tell them
# apart - they tie - and whichever happened to sort first in FPP's own API
# response won silently. In the field that was consistently the private
# output-network address, which can never be SSH'd into from here, so the
# Config page's auto-discovery kept "finding" remotes at an address that
# could never actually work, forcing a manual fix every time. Scoring an
# address that shares a subnet with one of the Host's OWN interfaces above
# a merely-real IPv4 address settles that tie correctly without needing to
# know anything about which interface is "built-in" vs "a dongle" on the
# remote side, or which of its networks is the private one - it only needs
# to know what network the Host itself is actually on.
#
# Deliberately does NOT filter out entries flagged "local" (the Backup
# Host's own system, i.e. itself): that flag is serialized as a plain 0/1
# integer, not a JSON boolean, and a naive `!= true` comparison against it
# silently never matched anything on any FPP version - the Host has
# always leaked through as a candidate regardless. Loopback addresses
# (127.0.0.1/::1) are still dropped outright since they're never a useful
# backup target, but the Host showing up under its real address is fine
# on purpose now: it gets recognized (rb_is_host_address() in
# lib_common.sh) and backed up as a local copy, with a "Host" badge on
# the Config page, instead of being scanned out entirely.
#
# Output JSON: { "remotes": [ {hostname, address, source}... ], "apiOk": bool }

. "$(dirname "$0")/lib_common.sh"

RAW=$(curl -s -m 5 "http://localhost/api/fppd/multiSyncSystems" 2>/dev/null || true)

if [ -z "$RAW" ] || ! echo "$RAW" | jq -e . >/dev/null 2>&1; then
    echo '{"remotes":[],"apiOk":false}'
    exit 0
fi

IPV4RE='^([0-9]{1,3}\.){3}[0-9]{1,3}$'

# This Host's own IPv4 subnets, as [network_int, broadcast_int] pairs - the
# tiebreaker for tier 1 above. Built from `ip addr` directly (not FPP's API -
# this is about what *this* box is on, nothing a remote reported), skipping
# loopback and anything without a usable prefix. Deliberately best-effort:
# if `ip` is missing/fails, or every address's prefix is somehow /0, this
# just comes out `[]` and addr_priority below falls back to its old
# behavior (tier 2 for any real IPv4) rather than erroring the whole probe.
HOST_RANGES_JSON=$(
    ip -4 -o addr show scope global 2>/dev/null \
    | awk '{print $4}' \
    | grep -vE '^127\.' \
    | while IFS=/ read -r net_ip prefix; do
        [ -z "$net_ip" ] && continue
        [ -z "$prefix" ] && prefix=32
        [ "$prefix" -le 0 ] 2>/dev/null && continue
        [ "$prefix" -ge 32 ] 2>/dev/null && prefix=32
        IFS='.' read -r o1 o2 o3 o4 <<< "$net_ip"
        [ -z "$o4" ] && continue
        ip_int=$(( ((o1*256+o2)*256+o3)*256+o4 ))
        mask=$(( prefix == 32 ? 4294967295 : ((0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF) ))
        net=$(( ip_int & mask ))
        size=$(( 1 << (32 - prefix) ))
        max=$(( net + size - 1 ))
        echo "[$net,$max]"
    done | jq -s -c '.' 2>/dev/null
)
[ -z "$HOST_RANGES_JSON" ] && HOST_RANGES_JSON='[]'

# Pass 1: group every reported entry by hostname, and within each group
# pick the single best address (same subnet as this Host > real IPv4 >
# link-local IPv4 > IPv6).
PARSED=$(echo "$RAW" | jq -c --argjson ranges "$HOST_RANGES_JSON" '
  def ipv4re: "^([0-9]{1,3}\\.){3}[0-9]{1,3}$";
  def is_linklocal_v4: test("^169\\.254\\.");
  def ip_to_int:
    split(".") | map(tonumber) | (.[0]*16777216 + .[1]*65536 + .[2]*256 + .[3]);
  def in_host_subnet:
    ( . | ip_to_int ) as $i | any($ranges[]; $i >= .[0] and $i <= .[1]);
  def addr_priority:
    if (. | test(ipv4re)) then
      (if (. | in_host_subnet) then 3
       elif (. | is_linklocal_v4) then 1
       else 2 end)
    else 0 end;

  ( .systems? // .remoteSystems? // (if type=="array" then . else [] end) ) as $list
  | ( $list
      | map(select(.address != "127.0.0.1" and .address != "::1" and (.address | startswith("127.") | not)))
    ) as $candidates
  | ( $candidates | group_by(.hostname // .hostName // .HostName // .address // "unknown") ) as $groups
  | [ $groups[] | (sort_by(-(.address | addr_priority)) | .[0]) ]
  | map({
      hostname: (.hostname // .hostName // .HostName // .address // "unknown"),
      address: (.address // .ipAddress // .IP // .ip // ""),
      version: (.version // .Version // ""),
      fppMode: (.mode // .fppMode // "")
    })
  | map(select(.address != ""))
')

# Pass 2: for anything still not IPv4 after picking the best per-group
# address (a genuinely IPv6-only remote), try mDNS by hostname.
echo "$PARSED" | jq -c '.[]' | while IFS= read -r item; do
    addr=$(echo "$item" | jq -r '.address')
    host=$(echo "$item" | jq -r '.hostname')
    if ! echo "$addr" | grep -qE "$IPV4RE"; then
        resolved=$(timeout 2 getent ahostsv4 "${host}.local" 2>/dev/null | awk '{print $1}' | head -1)
        if [ -n "$resolved" ]; then
            item=$(echo "$item" | jq -c --arg a "$resolved" '. + {address: $a, addressSource: "mdns"}')
        fi
    fi
    echo "$item"
done | jq -s '{remotes: ., apiOk: true}'
