#!/usr/bin/env bash
# Run hourly by crowdsec-hub-upgrade.timer. Keep this file identical in hosts/edge-01 and
# hosts/vps-01: each host's sparse clone only has its own folder.
#
# The CrowdSec image only updates the hub when the container starts, and skips even that while
# the index is less than 24 hours old, so new AppSec virtual-patching rules would wait for the
# next image bump or reboot. This updates the index, upgrades the installed items, and restarts
# the agent only when something changed. During the restart NPMplus passes requests through
# without AppSec (APPSEC_FAILURE_ACTION=passthrough) and the agent misses those log lines.
set -euo pipefail

container=crowdsec

installed() { docker exec "$container" cscli hub list -o raw; }

before=$(installed)

docker exec "$container" cscli --color no hub update

# -t: cscli only prints its "restart the container" notice (item content or data files changed)
# when stdout is a TTY. The full output lists every installed item, so it's only shown on failure.
if ! upgrade=$(docker exec -t "$container" cscli --color no hub upgrade | tr -d '\r'); then
  printf '%s\n' "$upgrade"
  exit 1
fi

after=$(installed)

if [[ "$before" == "$after" ]] && ! grep -q 'restart the container' <<<"$upgrade"; then
  echo "No hub change; agent left running."
  exit 0
fi

echo "Hub changed (installed items before/after):"
diff <(printf '%s\n' "$before") <(printf '%s\n' "$after") || true
echo "Restarting the agent."
docker restart "$container"
