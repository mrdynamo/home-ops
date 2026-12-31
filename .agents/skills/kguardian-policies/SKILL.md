---
name: kguardian-policies
description: Generate, audit, review and commit network policies (and seccomp/PSS recommendations) from kguardian for workloads in this home-ops repo. Use when asked to implement kguardian recommendations, write a NetworkPolicy or CiliumNetworkPolicy for an app, query audit verdicts or traffic through the kguardian MCP tools, or promote an AuditNetworkPolicy to enforcement.
---

# kguardian policies for home-ops

kguardian observes pod traffic and syscalls with eBPF and writes least-privilege
policy YAML from what it saw. It never applies anything. You review the output,
turn it into hand-maintained manifests in this repo, and let Flux apply them.

This file is committed to a public repository. Never put secrets, internal
hostnames, IP addresses, or pod IPs in policies, comments, commit messages or
this skill. Generated output contains pod IPs and peer details: treat it as
scratch and never commit it as-is.

## Environment facts

- CNI is Cilium (`enable-policy: default`, `enable-k8s-networkpolicy: true`), so
  both `NetworkPolicy` and `CiliumNetworkPolicy` are enforced. They are additive
  and can coexist on a pod. `policy-cidr-match-mode` is unset, so `ipBlock` /
  `fromCIDR` never match nodes or the host; use entities for those.
- Ingress is Gateway API (`HTTPRoute`) served by Cilium gateways, not an ingress
  controller. Traffic from a gateway reaches pods as the Cilium `ingress`
  entity; it is easy to miss.
- **Apps behind Authentik's embedded outpost** (route backend
  `authentik-server` in `security`, a Proxy Provider in proxy mode, for example
  `selfhosted/idrac6` and the kguardian UI) are reached by Authentik's server
  pods, not by the gateway. Allow `io.kubernetes.pod.namespace: security`,
  `app.kubernetes.io/name: authentik`, `app.kubernetes.io/component: server`
  and nothing from `ingress`, or the login can be bypassed. New namespaces need
  an entry in the `authentik-outpost` ReferenceGrant
  (`kubernetes/apps/security/authentik/app/referencegrant.yaml`).
- Host-network pods and node IPs appear as `host` (same node) or `remote-node`.
  On control-plane nodes the identity also carries `kube-apiserver`
  (`reserved:kube-apiserver,reserved:remote-node`); a `remote-node` entity rule
  still matches it.
- kguardian is deployed from `kubernetes/apps/kguardian/`. The CRDs
  `AuditNetworkPolicy`, `AuditClusterNetworkPolicy` and `SeccompProfile`
  (group `kguardian.dev`) are installed. Broker auth is on (scoped tokens), and
  the UI sits behind Authentik.
- kguardian's controller excludes its own namespace, so it records nothing for
  `kguardian` pods. Use Hubble (below) for that namespace.
- The `kguardian` namespace is locked down by
  `kubernetes/apps/kguardian/kguardian/app/networkpolicy.yaml` (one CNP each
  for db, broker, llm-bridge, frontend and evaluator). If the CLI, MCP or UI
  stops working after a change, check those first.
- The CLI is pinned in `.mise.toml` as `github:kguardian-dev/kguardian` with
  `version_prefix = "advisor/v"` and `bin = "kubectl-kguardian"`. Renovate
  updates it. Run `mise install` in the repo, then use `kubectl kguardian`
  from inside the repo directory (outside it the mise shim has no version).
- Existing hand-written policies to copy the style from (schema comment, a
  comment saying why the policy exists and where the baseline came from, one
  file per app at `kubernetes/apps/<ns>/<app>/app/networkpolicy.yaml`, listed
  in that directory's `kustomization.yaml`):
  - `storage/longhorn` (NetworkPolicy, Prometheus scrapes)
  - `network/kms` (CNP: LAN CIDRs and the `ingress` entity, egress denied)
  - `network/blocky` (CNP: LAN CIDRs, entities, `world` egress for upstreams)
  - `selfhosted/idrac6` (CNP behind the Authentik outpost)
  - `ai/speaches` (NetworkPolicy, one pod peer)
  - `selfhosted/norish` (NetworkPolicy: pod peers, egress to public addresses
    only via an `ipBlock` with private ranges excepted)
  - `kguardian/kguardian` (multi-component CNPs with host-network peers)
  - `components/dragonfly/instance` (shared component policy)

## MCP tools

The kguardian MCP endpoint (llm-bridge `/mcp`) is registered in the LiteLLM MCP
gateway under the alias `kguardian`, so clients show the tools as
`kguardian-<tool>`. They are read-only; the two generators only return YAML.
Prefer them to the CLI inside a session. Call the tool through the MCP client;
never `kubectl exec` into kguardian pods to get the same data.

| Workflow step | Tool | Notes |
| --- | --- | --- |
| Triage: which pods talk, where drops happen | `get_cluster_traffic` | Optional `namespace`. Per-pod counts and `drop_count` from the eBPF drop probe, not raw flows. |
| Peers of one pod | `get_pod_network_traffic` | Takes only `pod_name`, resolved cluster-wide (no namespace). |
| Draft a policy | `generate_network_policy` | `pod_name`, `policy_type: kubernetes` (for audit) or `cilium` (for enforcement). Output has pod IPs and per-pod selectors: clean it (below). |
| Audit loop | `get_audit_verdicts` | Filters `policy`, `namespace`, `verdict` (`Allow`/`WouldDeny`), `direction`, `limit` (max 500). Newest first. |
| IP to workload | `get_pod_details`, `get_service_details` | Resolve IPs in verdicts and drafts to labels instead of committing them. |
| Inventory | `list_services`, `get_cluster_pods`, `get_pods_on_node`, `get_pod_details_by_name` | |
| Seccomp / posture | `get_pod_syscalls`, `generate_seccomp_profile`, `list_workload_profiles`, `get_workload_security_profile` | |

Everything an MCP tool returns lands in the session context. The public-repo
rule above applies to it unchanged.

## CLI usage (verified against advisor v1.12.0)

The broker service in this cluster is named `kguardian-broker`, but the CLI
defaults to `broker`. Always pass `--broker-service kguardian-broker`.

Broker auth is on, so every CLI call needs the broker read token; without it
the CLI fails with `broker requires authentication (HTTP 401)`. Read it from
1Password into the environment for the shell session. Never write it to a
file, although the CLI's hint suggests a token file and names a Secret
(`kguardian-broker-auth`, key `read`) that doesn't exist here; the in-cluster
copy is `kguardian-secret`, key `BROKER_READ_TOKEN`.

```sh
# `op` is whatever the dotfiles provide on this machine; tr strips the CR that
# the Windows op.exe build adds
export KGUARDIAN_BROKER_TOKEN="$(op read 'op://kubernetes-connect/kguardian/KGUARDIAN_BROKER_READ_TOKEN' | tr -d '\r')"
```

```sh
# one pod / all pods in a namespace / everything; kubernetes (default) or cilium
kubectl kguardian --broker-service kguardian-broker -n <ns> \
  gen networkpolicy [pod] [-a | -A] [-t kubernetes|cilium] --output-dir <scratch-dir>

# syscall allow-list (SeccompProfile CR); default action SCMP_ACT_ERRNO
kubectl kguardian --broker-service kguardian-broker -n <ns> \
  gen seccomp [pod] [--all | -A] --output-dir <scratch-dir>

# posture / PSS view and a securityContext patch recommendation
kubectl kguardian --broker-service kguardian-broker profile get <ns>/<Kind>/<name>
kubectl kguardian --broker-service kguardian-broker profile export <ns>/<Kind>/<name> --format pss

# audit -> enforce (Kubernetes NetworkPolicy only)
kubectl kguardian audit promote <name> -n <ns> --output-dir <scratch-dir>
kubectl kguardian audit promote-cluster <name> --target-namespace <ns>
```

- `--dry-run` is on by default; output goes to files. Use a scratch directory
  outside the repo (for example under `$TMPDIR`), never `./network-policies`.
- The CLI reaches the broker through a port-forward, which the `kguardian`
  namespace policies don't affect.
- Generation is per pod. A pod with no recorded traffic returns
  "No pod traffic found in database"; that is normal for idle replicas and does
  not stop the other pods from being generated.
- Let kguardian observe for days, including periodic jobs (cron jobs, backups,
  cert renewals, Renovate/Flux reconciles), before trusting the baseline.

## Audit with Kubernetes semantics, enforce with Cilium

`AuditNetworkPolicy` uses plain Kubernetes NetworkPolicy semantics only: no
`fromEntities` (`ingress`, `host`, `remote-node`, `kube-apiserver`) and no
`toFQDNs`. So:

- Expect `WouldDeny` for gateway, probe, node and apiserver flows. Triage them
  as "covered by an entity rule at enforcement time"; they are not gaps.
- Don't add a node-CIDR `ipBlock` to the audit copy to quiet them. Cilium won't
  honour it once enforced (see `policy-cidr-match-mode` above), so the audit
  would show `Allow` for traffic that enforcement drops, and it puts node IPs
  in a public repo.
- The enforcement deliverable is a `CiliumNetworkPolicy` written from the
  audited spec plus the entity and FQDN rules. Keep `audit promote` for apps
  whose peers are all pods.
- Workloads whose peers are mostly entities (host-network controllers, apps
  behind the gateway or the Authentik outpost with few pod peers) can skip the
  audit: baseline with Hubble, enforce directly, one policy at a time.
- `WouldDeny` counts reset when the evaluator restarts, and history is not
  re-evaluated after an edit. After a change, wait until
  `metadata.generation == status.observedGeneration` and fresh traffic has
  flowed, and read verdicts newest-first.
- Inbound UDP is not observed (DNS servers show no ingress). Egress UDP is.

## Hubble

There is no `hubble` CLI on the workstation; run it in the Cilium agent of the
node that hosts the destination pod (or loop over all agents):

```sh
kubectl -n kube-system exec <cilium-pod> -c cilium-agent -- hubble observe ...
```

- Each agent's flow buffer holds only seconds to minutes. `--since 10m` or
  `--last N` silently covers far less than it says. For baselines and checks
  use a self-terminating watch: `timeout 300 hubble observe ... --follow`
  (exit code 124 at the end is normal).
- Connections opened before a policy keep flowing (conntrack), so packets seen
  right after a rollout prove little. Check new connections:
  `--type policy-verdict`, looking for `INGRESS ALLOWED (TCP Flags: SYN)` from
  every expected peer.
- Start the watch before triggering traffic (an MCP call, a UI reload):
  `kubectl exec` takes a few seconds to connect.

## Workflow

1. **Pick the workload** and read its manifests under `kubernetes/apps/<ns>/<app>/`
   (HelmRelease values, HTTPRoute, database/dragonfly components, ExternalSecrets,
   rendered chart env for service URLs) so you know what traffic is *expected*,
   not only what was observed.
2. **Generate** into a scratch directory or through `generate_network_policy`.
   For the audit step use `-t kubernetes` / `policy_type: kubernetes` (the
   audit CRDs are byte-identical to `NetworkPolicy` and cannot be Cilium). For
   final enforcement prefer Cilium.
3. **Consolidate by hand.** Generated output is a draft, not a deliverable.
   See "Cleaning generated output" below.
4. **Audit first** where the peers are pods. Commit the cleaned policy as an
   `AuditNetworkPolicy` (same spec as a `NetworkPolicy`) and work the
   `get_audit_verdicts verdict=WouldDeny policy=<app>` loop for a few days,
   including a backup window. Fix gaps, repeat.
5. **Enforce.** Write the `CiliumNetworkPolicy` from the audited spec (or
   `kubectl kguardian audit promote` when every peer is a pod). Commit it,
   remove the audit resource, and let Flux apply. Enforce one workload per PR,
   low-risk apps first.
6. **Verify after rollout**: the app is healthy, its HTTPRoute still serves,
   Prometheus targets are up, every expected peer shows `INGRESS ALLOWED` on a
   new connection, and a 5-minute `--verdict DROPPED --follow` watch on all
   agents (or the kguardian drop counts) shows nothing unexpected.

## Cleaning generated output

Observed in real generated Cilium output; fix all of these before committing:

- **Per-pod names and selectors.** The policy is named after one pod and the
  `endpointSelector` includes `pod-template-hash`, which changes on every
  rollout and would stop matching. Replace with a stable workload selector
  (`app.kubernetes.io/name`, `app.kubernetes.io/instance`, or the
  `controller` label) and a stable policy name such as `<app>`.
- **Duplicated replicas.** Generate for one pod per workload (or merge) and
  dedupe rules across replicas.
- **Peer IPs.** Ingress and egress may use `fromCIDR`/`toCIDR` with `/32` pod or
  service IPs. Pod IPs are ephemeral: replace with `toEndpoints`/`fromEndpoints`
  label selectors (include `io.kubernetes.pod.namespace` for cross-namespace
  peers). Never commit raw cluster IPs; this repo is public.
- **External egress.** Calls to SaaS or API providers appear as `/32` CIDRs
  that rotate. Rewrite as `toFQDNs` (`matchName`/`matchPattern`) and make sure a
  DNS rule with `rules.dns` is present so Cilium can learn the addresses.
  Anything you cannot name belongs in an explicit, commented `world` rule.
- **Host / node traffic.** Probes come from `host`; host-network peers from
  `host` or `remote-node`. Keep `fromEntities: [host]` for kubelet probes (an
  `exec` probe needs nothing), and add `remote-node` only for real host-network
  clients on other nodes. Don't include entities that exist only because the
  observer itself connected.
- **Gateway ingress.** Add the gateway path deliberately (`fromEntities:
  [ingress]`, or the Authentik server pods for outpost-protected apps) and
  confirm with a real request; the observed baseline may omit it.
- **Always-needed egress**: DNS to kube-dns, and the kube-apiserver
  (`toEntities: [kube-apiserver]`) for anything using the Kubernetes API.
- **Monitoring**: allow Prometheus scrapes (namespace `observability`,
  `app.kubernetes.io/name: prometheus`) to metrics ports, as the Longhorn
  policy does, but only where a ServiceMonitor, PodMonitor or scrape
  annotation actually exists.
- **Named ports.** Output may reference named ports (`http`, `pgbouncer`).
  Prefer numeric ports in committed policies unless you have confirmed
  Cilium resolves the name for that direction.
- **Datastores.** CNPG poolers/clusters (`database` namespace) and Dragonfly
  instances need explicit rules both ways; match their labels from the
  manifests in the repo rather than from observed pod labels.

## Conventions

- Add a short comment above each policy saying what it protects and where the
  baseline came from (kguardian, a Hubble capture, or the design).
- Keep one policy file per app in `app/networkpolicy.yaml` (several `---`
  documents for multi-component apps) and register it in the app's
  `kustomization.yaml`; no cluster-wide default-deny until most apps in the
  namespace have policies.
- Commit style: ALWAYS `chore(<app>): …`, for every change this skill makes
  (new policies, audit resources, promotions, tweaks, removals). `fix` and
  `feat` are reserved for Renovate; never use them.
- PRs: pass `--title` and `--body-file` to `gh pr create`. `--fill` only copies
  the commit when the branch has exactly one commit.
- Seccomp: only a `full`-capture profile is safe to enforce; start in audit
  mode, and apply the `SeccompProfile` CR before referencing it from a pod via
  `seccompProfile.type: Localhost`.
- PSS recommendations from `profile export --format pss` are patches to review,
  not to apply blindly; check them against the app's HelmRelease values.

## Rollback

Policies are plain manifests, so revert the commit and reconcile
(`flux reconcile kustomization <app> --with-source`). To unblock an app fast,
delete the offending `CiliumNetworkPolicy`/`NetworkPolicy` with `kubectl`
and then fix it in git, since Flux will otherwise recreate it.
