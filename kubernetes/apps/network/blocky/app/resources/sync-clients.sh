#!/bin/sh
# Syncs UniFi client aliases into ConfigMap blocky-clients (key zz-clients.yaml),
# which Blocky merges into its config as clientLookup.clients.
#
# - Only clients with an alias set in UniFi are included; others keep the
#   gateway's DHCP host name via Blocky's PTR lookup.
# - Aliases are slugged into DNS-style names ("Living Room TV" -> living-room-tv).
# - IPs are sticky: each alias keeps every IP it has been seen with, so devices
#   that drop off Wi-Fi or alternate between IPs (wired/Wi-Fi, two NICs, VLAN
#   moves) don't churn the map. An IP is only dropped from an alias once UniFi
#   shows a different client (aliased or not) holding it.
# - The ConfigMap is only patched when the map changes; Reloader then restarts
#   Blocky, so every change is logged as "alias: old -> new" first.
set -eu

cm=blocky-clients
key=zz-clients.yaml

clients=$(curl -fsSk --max-time 30 \
  -H "X-API-KEY: ${UNIFI_API_KEY}" \
  "${UNIFI_HOST%/}/proxy/network/api/s/default/stat/sta")

current=$(kubectl get configmap "$cm" -o json | jq -r --arg k "$key" '.data[$k] // ""')

new=$(jq -cnS --argjson sta "$clients" --arg cur "$current" '
  def slug: ascii_downcase | gsub("[^a-z0-9]+"; "-") | gsub("^-+|-+$"; "");
  # Every online client with an IP; n is "" when it has no UniFi alias.
  ($sta.data | map(select((.ip // "") != "") | {n: ((.name // "") | slug), ip: .ip})) as $online
  | ($online
      | map(select(.n != ""))
      | group_by(.n)
      | map({key: .[0].n, value: (map(.ip) | unique)})
      | from_entries) as $now
  | ($online | map({key: .ip, value: .n}) | from_entries) as $holder
  # Previous IPs, minus any now held by a different client.
  | (($cur | fromjson? // {}) | .clientLookup.clients // {}
      | with_entries(.key as $k | .value |= map(select(($holder[.] // $k) == $k))))
      as $old
  | {clientLookup: {clients: (
      [([$old, $now] | map(keys[]) | unique)[] as $k
        | {key: $k, value: ((($old[$k] // []) + ($now[$k] // [])) | unique)}
        | select(.value | length > 0)]
      | from_entries)}}')

count=$(printf '%s' "$new" | jq '.clientLookup.clients | length')

if [ "$new" = "$current" ]; then
  echo "blocky-clients: unchanged (${count} clients)"
  exit 0
fi

jq -rn --arg a "$current" --arg b "$new" '
  (($a | fromjson? // {}) | .clientLookup.clients // {}) as $o
  | ($b | fromjson | .clientLookup.clients) as $n
  | ([$o, $n] | map(keys[]) | unique)[] as $k
  | select($o[$k] != $n[$k])
  | "  \($k): \($o[$k] // [] | join(",") | if . == "" then "(none)" else . end) -> \($n[$k] // [] | join(",") | if . == "" then "(none)" else . end)"'

kubectl patch configmap "$cm" --type merge \
  -p "$(jq -cn --arg k "$key" --arg v "$new" '{data: {($k): $v}}')"
echo "blocky-clients: updated (${count} clients)"
