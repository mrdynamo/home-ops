set quiet := true
set shell := ['bash', '-euo', 'pipefail', '-c']

talos_dir := justfile_dir() + '/talos'
topf_config := talos_dir + '/topf.yaml'
# Read from topf.yaml, not the talosconfig: on a fresh machine there is no talosconfig yet.
controller := shell('yq -e "[.nodes[] | select(.role == \"control-plane\")][0].ip" "$1"', topf_config)
kubernetes_version := shell('yq -e ".kubernetesVersion" "$1"', topf_config)

export TOPFCONFIG := topf_config
# Register every schematic with the Image Factory instead of only computing its ID locally,
# so the installer image (factory.talos.dev/metal-installer/<id>) always exists before
# apply-node or upgrade-node points a node at it.
export TOPF_SUBMIT_TO_FACTORY := "true"
# A healthy drain took up to ~4 minutes on k8s-05 (2026-12-10) while Longhorn detached volumes and
# released its instance-manager PDB; topf's 5-minute default left little margin. Override per run
# with TOPF_DRAIN_TIMEOUT=15m just talos upgrade-node <node>.
export TOPF_DRAIN_TIMEOUT := env("TOPF_DRAIN_TIMEOUT", "10m")

# Recipes take the node's host name from topf.yaml (k8s-01), not its IP.

[private]
default:
    just -l talos

[doc('Apply Talos config to a node')]
apply-node node *args: secrets
    topf --nodes-filter "^{{ node }}$" apply {{ args }}

[doc('Show the config changes apply-node would make, without applying them')]
diff-node node:
    topf --nodes-filter "^{{ node }}$" apply --dry-run || [[ $? -eq 2 ]]

[doc('Download Talos machine image')]
download-image version schematic:
    gum spin --title "Downloading Talos {{ version }} ..." -- \
    curl -sSLo "{{ talos_dir }}/talos-{{ version }}-{{ replace_regex(schematic, '^(.{8}).*', '$1') }}.iso" \
        --retry 5 --retry-delay 5 \
        "https://factory.talos.dev/image/{{ schematic }}/{{ version }}/metal-amd64.iso"
    just log info "Downloaded Talos" version "{{ version }}" schematic "{{ schematic }}"

[doc('Show the schematic ID of every node')]
schematic-ids:
    topf schematic-ids

[doc('List nodes and their state')]
nodes:
    topf nodes

[doc('Reboot a node')]
reboot-node node:
    gum confirm "Reboot node {{ node }}?" --default="No" && \
        talosctl -n "$(just talos node-ip {{ node }})" reboot -m powercycle || exit 0

[doc('Render Talos configs to talos/output (all nodes, or one)')]
render-config node="": secrets
    topf {{ if node == "" { "" } else { "--nodes-filter '^" + node + "$'" } }} render --output "{{ talos_dir }}/output"
    just log info "Rendered Talos config" "dir" "{{ talos_dir }}/output"

# Since topf 0.7.0, `topf reset` shuts the node down unless `--reboot=true` is set. The wipe
# defaults to the whole system disk; `false` keeps everything but STATE and EPHEMERAL.
# Positional: `just talos reset true`. `full=true` would be passed literally, so the pattern rejects it.
[arg('full', pattern='true|false')]
[doc('Reset every node back to maintenance mode, destroying the cluster (true wipes the whole disk)')]
reset full="false":
    gum confirm "Reset ALL nodes to maintenance mode? This destroys the cluster." --default="No" && \
        topf --confirm=false reset --graceful=false --reboot=true {{ if full == "true" { "" } else { "--system-labels-to-wipe STATE --system-labels-to-wipe EPHEMERAL" } }} || exit 0

[doc('Reset a node')]
reset-node node:
    gum confirm "Reset node {{ node }}?" --default="No" && \
        topf --confirm=false --nodes-filter "^{{ node }}$" reset --graceful=false --reboot=true || exit 0

[doc('Shutdown a node')]
shutdown-node node:
    gum confirm "Shutdown node {{ node }}?" --default="No" && \
        talosctl -n "$(just talos node-ip {{ node }})" shutdown --force || exit 0

# Written via a 0600 `<dest>.render-tmp` file (gitignored), so the talosconfig is only readable by its
# owner and a failed run never leaves an empty one behind.
[doc('Write the talosconfig to $TALOSCONFIG')]
talosconfig: secrets
    mkdir -p "$(dirname "$TALOSCONFIG")"; tmp="$TALOSCONFIG.render-tmp"; rm -f "$tmp"; umask 077; \
    topf talosconfig > "$tmp" && mv "$tmp" "$TALOSCONFIG" || { rm -f "$tmp"; exit 1; }
    just log info "Wrote talosconfig" "file" "$TALOSCONFIG"

[doc('Upgrade Kubernetes on the cluster (defaults to kubernetesVersion in topf.yaml)')]
upgrade-k8s version=kubernetes_version:
    talosctl -n "{{ controller }}" upgrade-k8s --to {{ version }}

[doc('Upgrade Talos on a node to the talosVersion in topf.yaml')]
upgrade-node node: (drain-preflight node)
    topf --nodes-filter "^{{ node }}$" upgrade --reboot-mode powercycle

# Longhorn keeps a node's instance-manager PDB until every volume engine on the node detaches. A
# non-CSI attachment ticket (snapshot, rebuild, backup) pins an engine there, so topf's drain times
# out and leaves the node cordoned with the upgrade staged but not applied. Snapshot tickets whose
# snapshot no longer exists never clear on their own (five turned up on 2026-12-10).
[private]
drain-preflight node:
    tickets="$(kubectl -n storage get volumeattachments.longhorn.io -o json \
        | jq -r --arg node "{{ node }}" '.items[] | .metadata.name as $v | (.spec.attachmentTickets // {}) | to_entries[] | select(.value.nodeID == $node and .value.type != "csi-attacher") | [$v, .value.type, .key] | @tsv')"; \
    [[ -z "$tickets" ]] && exit 0; \
    while IFS=$'\t' read -r vol type key; do \
        if [[ "$type" == "snapshot-controller" ]] && ! kubectl -n storage get snapshots.longhorn.io "${key#snapshot-controller-}" &>/dev/null; then \
            just log error "Orphaned Longhorn ticket pins a volume to the node; remove it with the command below" node "{{ node }}" volume "$vol" type "$type"; \
            echo "  kubectl -n storage patch volumeattachments.longhorn.io $vol --type=json -p '[{\"op\":\"remove\",\"path\":\"/spec/attachmentTickets/$key\"}]'" >&2; \
        else \
            just log error "Longhorn ticket pins a volume to the node; wait for it to finish (check the volume in the Longhorn UI if it persists)" node "{{ node }}" volume "$vol" type "$type"; \
        fi; \
    done <<< "$tickets"; \
    just log fatal "Clear these Longhorn tickets before draining" node "{{ node }}"; \
    exit 1

[private]
node-ip node:
    yq -e '.nodes[] | select(.host == "{{ node }}") | .ip' "{{ topf_config }}"

# topf generates the secrets bundle on first use. Since 0.7.0 it stops when `sops encrypt` fails
# instead of writing the bundle in plaintext; this check stays as a second guard. Never carry on
# with a bundle that is not encrypted.
[private]
secrets:
    file="{{ talos_dir }}/$(yq '.secretsPath // "secrets.yaml"' "{{ topf_config }}")"; \
    [[ -f "$file" ]] || topf --confirm=false secrets >/dev/null; \
    yq -e 'has("sops")' "$file" &>/dev/null || { just log fatal "Secrets bundle is not SOPS-encrypted" "file" "$file"; exit 1; }
