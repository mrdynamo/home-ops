#!/bin/sh
# Syncs UniFi client aliases into ConfigMap blocky-clients (key zz-clients.yaml),
# which Blocky merges into its config as clientLookup.clients.
#
# - Only clients with an alias set in UniFi are included; others keep the
#   gateway's DHCP host name via Blocky's PTR lookup.
# - Aliases are slugged into DNS-style names ("Living Room TV" -> living-room-tv).
# - Offline clients are kept from the previous run, minus any IP now held by
#   another aliased client, so devices dropping off Wi-Fi don't churn the map.
# - The ConfigMap is only patched when the map changes; Reloader then restarts Blocky.
set -eu

cm=blocky-clients
key=zz-clients.yaml

clients=$(curl -fsSk --max-time 30 \
  -H "X-API-KEY: ${UNIFI_API_KEY}" \
  "${UNIFI_HOST%/}/proxy/network/api/s/default/stat/sta")

current=$(kubectl get configmap "$cm" -o json | jq -r --arg k "$key" '.data[$k] // ""')

new=$(jq -cnS --argjson sta "$clients" --arg cur "$current" '
  ($sta.data
    | map(select((.name // "") != "" and (.ip // "") != "")
        | {n: (.name | ascii_downcase | gsub("[^a-z0-9]+"; "-") | gsub("^-+|-+$"; "")), ip: .ip})
    | map(select(.n != ""))
    | group_by(.n)
    | map({key: .[0].n, value: (map(.ip) | unique)})
    | from_entries) as $now
  | [$now[][]] as $taken
  | (($cur | fromjson? // {}) | .clientLookup.clients // {}
      | map_values(map(select(IN($taken[]) | not)))
      | with_entries(select(.value | length > 0))) as $old
  | {clientLookup: {clients: ($old + $now)}}')

count=$(printf '%s' "$new" | jq '.clientLookup.clients | length')

if [ "$new" = "$current" ]; then
  echo "blocky-clients: unchanged (${count} clients)"
  exit 0
fi

kubectl patch configmap "$cm" --type merge \
  -p "$(jq -cn --arg k "$key" --arg v "$new" '{data: {($k): $v}}')"
echo "blocky-clients: updated (${count} clients)"
