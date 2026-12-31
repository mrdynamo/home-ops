# Namespace segregation

Most apps live in the `default` namespace. This plan splits them into namespaces by purpose, so that access controls, network policy and pod security can be set per group instead of per app.

## Target namespaces

| Namespace    | Purpose                                                            | Exposure                        | Restrictions                                         |
|--------------|--------------------------------------------------------------------|---------------------------------|------------------------------------------------------|
| `downloads`  | Media acquisition: indexers, *arr apps, download clients, helpers  | Internal gateway, except Shelfmark | Container hardening baseline                       |
| `media`      | Media servers and the tools that manage or report on them          | External where users need it    | Container hardening baseline                         |
| `selfhosted` | Important or private apps: documents, finance, personal history    | Internal or external, per app   | Baseline, plus default-deny network policy and PSA (see below) |
| `default`    | Generic apps that are neither media nor private                    | Either                          | Container hardening baseline                         |

## Proposed app placement

Judgment calls are marked with a question mark. Apps listed as tools live inside another app's directory today (`<parent>/tools/<tool>`, with their Kustomization in the parent's `ks.yaml`). A move splits each tool out into its own entry at the namespace root, `kubernetes/apps/<ns>/<tool>/{ks.yaml,app/}`, so nothing stays under `tools/`. Its component paths lose one `../`, because Flux resolves them from `spec.path`. Disabled tools move too, with their line commented out of the namespace's `kustomization.yaml`, and their data comes across in the same move (checklist step 10).

**downloads**
- flaresolverr, shelfmark, prowlarr, sonarr, radarr, bazarr, sabnzbd, recyclarr, chaptarr (moved, see [Status](#status))

**media**
- plex, imagemaid, nexroll, emby (moved, see [Status](#status))
- tautulli, tracearr, maintainerr, kometa, wizarr (moved, see [Status](#status))
- seerr (user-facing on the external gateway; it drives sonarr and radarr like maintainerr and kometa do; moved, see [Status](#status))
- calibre, calibre-web-automated, goodreads-cookie-refresher (moved, see [Status](#status))
- dispatcharr, enhanced-channel-manager, teamarr, swaparr and the disabled Live TV tools (moved, see [Status](#status))

**selfhosted**, in two moves:
- documents: paperless with paperless-gpt, tika, gotenberg and the disabled paperless-ai, invoiceninja (finance), stirling-pdf (handles the same documents) (moved, see [Status](#status))
- personal: atuin (shell history), syncthing (files), karakeep (bookmarks), lubelogger (vehicle records), mealie (household data) (moved, see [Status](#status))
- new, no move: norish (household data, Mealie's intended replacement) is the first app deployed into `selfhosted`, and its change creates the namespace. Its page-rendering browser (Obscura) is a second controller in the same release; the component cert mounts stay on the norish container, and a network policy limits who can reach the browser and what it can reach

**Other existing namespaces**
- `ai`: open-webui, next to LiteLLM and SearXNG, which it already calls. Its conversations make `ai` a private-data namespace, so it gets the same network policy as `selfhosted` (moved, see [Status](#status))
- `storage`: truenas-cert (pushes the cluster's certificate to the NAS; moved, see [Status](#status))
- `observability`: krr (resource recommendations from Prometheus; moved, see [Status](#status))

**default** (whatever fits nowhere else)
- homepage, twitchpoints
- your-spotify (listening history, not very sensitive; decided 2026-12-29 to keep it here)
- minecraft, later, with its move into the cluster (Agones is configured to watch `default` and `shulker-system`, so a move needs that list updated)

## Container hardening baseline (all namespaces)

Apply wherever the image allows it, and record the reason in a comment where it doesn't.

- `runAsNonRoot: true` with an explicit `runAsUser`/`runAsGroup`/`fsGroup`
- `readOnlyRootFilesystem: true`, with an `emptyDir` for each path the app writes to
- `allowPrivilegeEscalation: false` and `capabilities.drop: ["ALL"]`, adding back only what the app needs
- `seccompProfile: RuntimeDefault`
- `automountServiceAccountToken: false` unless the app calls the Kubernetes API
- Memory request equal to the limit at the smallest size that works, CPU request only
- Data the app can fetch again (poster and artwork caches) goes on NFS, not on the VolSync PVC. Sonarr and Radarr keep `MediaCover` in the `tank/media/metadata` export, under `<app>/MediaCover`. Their in-app backups go to an `emptyDir`: VolSync already snapshots the same database, and the zips hold API keys and download client credentials

Finding the write paths: start the app with a writable root, use it, and run `find / -xdev -newer /proc/1 -type f 2>/dev/null` in the container. Apps that patch their own binaries need an init container that copies the binary to a writable volume. FlareSolverr does this for `chromedriver`.

## selfhosted restrictions

These are proposals, not yet applied.

- **Pod Security Admission:** label the namespace `enforce: baseline` and `warn`/`audit: restricted`. `restricted` rejects inline `nfs` volumes, so enforcing it needs NFS mounted through a PersistentVolume and PVC instead.
- **Network policy:** a default-deny `CiliumNetworkPolicy` for ingress, then explicit allows from the internal gateway, from the same namespace and from Prometheus. Restrict egress per app once kguardian has a traffic baseline. Pod traffic leaves the node masqueraded as the node IP, so UniFi firewall rules can't tell namespaces apart. This has to be enforced in Cilium.
- **Exposure:** per app. karakeep and norish are on the `external` gateway (norish took over `recipes.${SECRET_DOMAIN}` from mealie, which moved to the `internal` gateway). A namespace network policy can't separate the two gateways anyway: Envoy reaches the pods with the same Cilium `ingress` identity for both, so exposure is controlled by which gateway a route attaches to.
- **Secrets:** the `onepassword` ClusterSecretStore serves every namespace. Consider a separate vault and a SecretStore that only `selfhosted` can use.

## Moving an app: checklist

Move apps that call each other in the same change, so short service names keep working.

1. `git mv kubernetes/apps/default/<app> kubernetes/apps/<ns>/<app>`, then update its `ks.yaml`: `metadata.namespace`, `path`, and any `dependsOn` entries. A dependency that stays behind needs an explicit `namespace: default`, because `*namespace` now points at the new namespace.
2. Move the `ks.yaml` entry from `kubernetes/apps/default/kustomization.yaml` to the new namespace's `kustomization.yaml`. A new namespace also needs `namespace.yaml` and the `alerts` and `common` components. `common` creates the `cluster-secrets` Secret that `substituteFrom` reads.
3. **Data:** Flux prunes the old Kustomization, so the old PVC is deleted at merge. The new PVC restores from VolSync, but Kopia snapshots are stored as `<app>@<old-namespace>`. Add a one-time patch in the app's `kustomization.yaml`:

   ```yaml
   patches:
     - target:
         kind: ReplicationDestination
       patch: |-
         - op: add
           path: /spec/kopia/sourceIdentity/sourceNamespace
           value: default
   ```

   VolSync builds the identity from `sourceName` and `sourceNamespace` only, so the patch still works after the old ReplicationSource is gone. Take a manual snapshot just before merging. As a fallback, set the old PV's `persistentVolumeReclaimPolicy` to `Retain`, so the Longhorn volume survives the prune without writing the app's secrets to a tar file. Delete it once the move is verified. Delete any helper pod that mounts the old PVC before merging, or the PVC can't be pruned. After the first backup in the new namespace succeeds, remove the patch. Otherwise a later restore would read the stale snapshots.
4. **Manual snapshots pause the schedule:** `just kube snapshot <ns> <app>` sets `spec.trigger.manual`, and VolSync then skips the cron schedule (`WaitingForManual`) until Flux reconciles the ReplicationSource and drops the field. Reconcile the app's Kustomization afterwards and confirm the condition reads `WaitingForSchedule`. Flux can also drop the field on its own before you do, so to wait for a manual snapshot, watch for a `lastSyncTime` later than the trigger, not for `lastManualSync` to match `spec.trigger.manual`.
5. **References by full DNS name:** app-to-app references always use `<app>.<namespace>.svc.cluster.local`, in Git and in app settings, even inside one namespace. Search for `<app>.default.svc`. Known ones outside the app's own directory are the homepage widgets, the CoreDNS rewrite for game-thumbs, and the LiteLLM MCP entry for enhanced-channel-manager. The Homepage `namespace:` field for the app needs updating too. So do the scripts in `scripts/` and `.github/workflows/` that name the app's namespace or path: `apply-krr.sh` fetched its report from `default` until the krr move, and `generate-paperless-asns.sh` wrote to `kubernetes/apps/default/paperless` until the documents move.
6. **References stored in app databases:** the *arr apps, Prowlarr, Seerr, Tautulli, Maintainerr and Bazarr keep the addresses of other apps in their own settings, not in Git. Read them from each app's API before the move (Sonarr and Radarr: `/api/v3/downloadclient` and `/api/v3/indexer`; Prowlarr: `/api/v1/applications` and `/api/v1/downloadclient`), and update each one in its UI afterwards. Changing a Prowlarr app's URLs and running **Sync App Indexers** rewrites the Prowlarr-managed indexers in Sonarr and Radarr.
7. Namespaced objects that belong to the app move with it: Dragonfly NetworkPolicies, Silences, the NFS scaler HPA. The NFS scaler's `probe_success` metric isn't namespaced, so it works from any namespace.
8. **Sizing:** a move recreates the PVC, so it's the time to shrink it. Size from the 7-day peaks of both `kubelet_volume_stats_used_bytes` and `longhorn_volume_actual_size_bytes`. On small volumes the binding alert is `LonghornVolumeActualSpaceUsedWarning` (on-disk size above 90% of capacity), not `KubePersistentVolumeFillingUp`: the on-disk size adds ext4 metadata (about 50 MiB per GiB) and data the filesystem freed but Longhorn keeps until the 6-hourly trim. A daily SQLite cleanup can add up to twice the database size for a few hours. Keep the estimated on-disk peak under about 70% of the new size. The restored data must fit too, so move or delete anything that leaves the PVC before the last snapshot. Update the VolSync table in `kubernetes/components/volsync/README.md` with the new size.
9. Expect one-off Flux alerts while the old Kustomization points at a path that no longer exists. They clear once it is pruned.
10. **Disabled apps move with their data:** a disabled app with a VolSync volume has no PVC, only Kopia snapshots under `<app>@<old-namespace>`, so enabling it later in the new namespace would start it empty. Handle every disabled app as part of the move, in two PRs:
    - **Enable:** uncomment it, add the one-time `sourceNamespace` patch from step 3 and the [hardening baseline](#container-hardening-baseline-all-namespaces). An app that changes other apps on its own (stream reordering, EPG matching) gets `replicas: 0` for this pass: `longhorn-fast` binds without a consumer, and the backup is a CSI snapshot, so neither needs a pod.
    - **Check and back up:** confirm the restored volume has data (an empty one means the app was never backed up), check that the running apps start with the hardening, then take a manual snapshot in the new namespace.
    - **Disable:** comment it out again, and remove the patch and any `replicas: 0`. The hardening and sizing stay. Flux prunes the volume, and its data lives on as `<app>@<new-namespace>` snapshots.

    Enabling it later is then just uncommenting its line.

What doesn't need changing: the `external` gateway's `https` listener accepts routes from all namespaces, and the `onepassword` ClusterSecretStore has no namespace conditions.

## Status

| Date       | Change                                                                                     |
|------------|--------------------------------------------------------------------------------------------|
| 2026-12-21 | `downloads` created. FlareSolverr added, Shelfmark moved from `default`.                    |
| 2026-12-21 | Prowlarr, Sonarr, Radarr, Bazarr, SABnzbd, Recyclarr and Chaptarr moved from `default`, with smaller PVCs. Sonarr and Radarr posters moved to NFS. |
| 2026-12-22 | `media` created. Calibre (still disabled), Calibre-Web Automated and goodreads-cookie-refresher moved from `default`; goodreads-cookie-refresher split out of CWA's `tools/`. Calibre's PVC shrunk to 768Mi. |
| 2026-12-22 | Dispatcharr, Enhanced Channel Manager, Teamarr and Swaparr moved from `default`, with the 8 disabled Live TV tools; each tool split out of Dispatcharr's `tools/`. PVCs resized: Dispatcharr 2Gi → 1536Mi, ECM 20Gi → 3Gi, Teamarr 6Gi → 3Gi. |
| 2026-12-22 | The 8 disabled Live TV tools enabled once: the four with a volume (channel-identifiarr, classic4kast, epg-matcharr, streamflow) restored from their `default` snapshots and backed up from `media`, all eight hardened, then disabled again. classic4kast's PVC grown 1Gi → 1536Mi (restored data 763 MiB). |
| 2026-12-23 | Plex, Emby, Tautulli, Tracearr, Kometa, Maintainerr, Seerr and Wizarr moved from `default`; ImageMaid and NeXroll split out of Plex's `tools/`. Plex and Emby artwork stays on NFS (`tank/media/metadata`), so the `artwork-sync` init containers are gone. Kometa's artwork moves there too: its original-poster backups (`kometa/overlays`, 3.1 GiB) off the PVC and its asset folders (`kometa/assets`) out of the library export. Emby's logs (about 1 GB a day) move off its PVC to the library export (`emby/logs`). PVCs resized: Plex 18Gi → 4Gi, Emby 12Gi → 3Gi, Kometa 6Gi → 512Mi, Tautulli 4Gi → 2Gi (image cache → `emptyDir`), Maintainerr and Seerr 1Gi → 256Mi, Wizarr 1Gi → 512Mi, NeXroll 1Gi → 256Mi. |
| 2026-12-24 | truenas-cert moved from `default` to `storage`, krr to `observability`. Both CronJobs hardened (seccomp `RuntimeDefault`; krr now runs as non-root with a read-only root filesystem and a 384Mi memory limit). krr's PVC shrunk 1Gi → 256Mi. |
| 2026-12-29 | open-webui moved from `default` to `ai`. Hardened as far as it goes while it still runs as root (seccomp `RuntimeDefault`, no privilege escalation, no service account token); non-root and a read-only root filesystem follow separately. PVC stays 3Gi (on-disk peak 58%, most of it the embedding model cache). |
| 2026-12-30 | atuin, syncthing, karakeep, lubelogger and mealie moved from `default` to `selfhosted`. All five get `automountServiceAccountToken: false` and seccomp `RuntimeDefault`; karakeep's `capabilities` key was written `DROP` and never applied, now `drop: ["ALL"]`. syncthing keeps its LoadBalancer IP. PVCs resized: atuin, syncthing and lubelogger 1Gi → 256Mi, mealie 1Gi → 512Mi; karakeep stays 1Gi. your-spotify stays in `default`. |
| 2026-12-31 | paperless (with tika and gotenberg), paperless-gpt, invoiceninja and stirling-pdf moved from `default` to `selfhosted`; paperless-gpt split out of paperless's `tools/`. The disabled paperless-ai split out too and was enabled once at `replicas: 0` to bring its data across, then disabled again. All pods get seccomp `RuntimeDefault` and `automountServiceAccountToken: false` (already off by the chart default); paperless and stirling-pdf still start as root and drop to UID 1000 themselves, so they only lose privilege escalation, while tika and gotenberg now run with `runAsNonRoot` and `drop: ["ALL"]`. PVCs resized: paperless 2Gi → 1Gi, paperless-gpt 1Gi → 256Mi, invoiceninja 1Gi → 256Mi, its MariaDB 1Gi → 384Mi, stirling-pdf 1Gi → 256Mi, paperless-ai 1Gi → 256Mi (its snapshots hold about 12 MB). |
