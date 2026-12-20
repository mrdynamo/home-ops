---
title: Gateway Stream Resets (UCG Ultra Fast Path vs BGP ECMP)
description: Why long-lived HTTPS streams through the Cilium Gateways are reset about every 5 minutes, the evidence that pins it on the UniFi gateway's fast path disagreeing with its own ECMP route, the options to fix it while keeping ECMP, and the MTU blackhole the same fast path causes on DSR LoadBalancer IPs (§10).
---

# Gateway Stream Resets (UCG Ultra Fast Path vs BGP ECMP)

> **Status (2026-11-16, evening): Hardware Acceleration is back on, and the resets are worked around, not fixed.** Turning acceleration off stopped the resets, but a ~200 Mbps sabnzbd download then drove the UCG CPU to 80–91% and WAN latency to 250–450 ms, which starved every provider stream (§6.1a). Acceleration was turned back on the same evening. Internal streaming clients point at the Dispatcharr LoadBalancer IP (§6.3); external clients use the external FQDN. No decision yet on the pod-based Gateway (§6.2), the router-independent fix.
>
> Root cause of the resets identified with packet captures on the client, the router, and the nodes.
>
> **Acceleration-off test, 2026-11-16 13:41–13:59**, with ynoTV back on the Gateway FQDN: ynoTV and two parallel `curl` streams through `.201` all stayed up across four reset marks (13:42, 13:47, 13:52, 13:57). The `curl` streams ran their full 17.6 min (~880 MB each, ended only by `--max-time`); mpv logged no curl failures, rebuffers, or reconnects. Before the change, every one of those marks reset all of them.
>
> **Workaround (current):** internal clients use the Dispatcharr LoadBalancer IP (`http://192.168.30.112:9191`), verified with ynoTV 13:03–13:30 across five marks.
>
> **Watch:** with acceleration on, any long-lived stream through a Gateway IP or FQDN from the LAN is reset about every 5 minutes. A new streaming client must be pointed at the LB IP.
>
> **2026-12-16:** the fast path also blackholes full-size client packets on the DSR LoadBalancer IPs when it moves a flow to a node that forwards to a remote pod (§10). Fixed with Cilium `pmtuDiscovery.enabled: true`, plus the `CiliumFIBLookupDrops` and `CiliumDSRFragNeededRepeating` alerts.

---

## 1. Symptom

- Dispatcharr channels played in **ynoTV** (Windows desktop, mpv sidecar) stopped, rebuffered, and restarted repeatedly. TiviMate and AerioTV looked fine.
- Dispatcharr logs showed overlapping client connections from the desktop (shown as `TiviMate/4.6.0` because ynoTV spoofs that user agent), channels being stopped and re-initialised, and client connections that stayed "connected" long after ynoTV had moved on.
- mpv's log showed `[curl] transfer failed: Failure when receiving data from the peer` before most reconnects.

## 2. Root cause (summary)

| | |
|---|---|
| **What breaks** | Every long-lived, high-volume TCP connection through a **Cilium Gateway** (`192.168.30.201`–`.204`) is reset about every 5 minutes (observed at hh:m2:14–19 / hh:m7:14–19 on 2026-11-16). |
| **Why** | The router (UniFi Cloud Gateway Ultra) has three equal-cost BGP paths to each LoadBalancer IP (k8s-04, k8s-05, k8s-06). Its kernel route decision sends a given client's flows to one node, but its **fast path** (Qualcomm ECM/SFE, which forwards established flows without the Linux network stack) periodically sends packets of that flow to a **different** node. |
| **Why that kills the connection** | The Cilium Gateway terminates TCP in the **node-local** `cilium-envoy`. The node that receives the misrouted packets has no socket for the flow, so its kernel answers with RSTs. The original node never learns the client is gone and keeps retransmitting (and keeps the Dispatcharr upstream open) until TCP gives up. |
| **Why other paths survive** | Plain LoadBalancer Services (Dispatcharr's `192.168.30.112`) use **maglev + DSR**: any node picks the same backend pod and the pod replies directly, so a flow that moves between nodes still reaches the same socket. |
| **Why it looked client-specific** | Only long, active streams are hit (a reset needs a packet to arrive during the misrouted window). ynoTV shows every reset as a visible reconnect; other players most likely recover silently. TiviMate uses the direct LB IP and is not affected at all. |

The BGP/FRR configuration is **not** at fault: the route was stable for 2d23h, all three neighbours stayed `REACHABLE`, and no route, nexthop, or neighbour events occurred at any reset (§4.6).

## 3. Topology

| Item | Value |
|---|---|
| Router | UniFi Cloud Gateway Ultra (Qualcomm IPQ5322, 4× Cortex-A53 @ 1.5 GHz), ASN 65100, `192.168.30.1` on the server-VLAN bridge |
| Cluster BGP | Cilium BGP control plane, ASN 65200, peering from worker nodes only (`kubernetes/apps/kube-system/cilium/app/bgp.yaml`); control-plane nodes are listed in the FRR config but never establish |
| ECMP on router | `maximum-paths 3`, `bgp bestpath as-path multipath-relax`; nexthop group `nhid 92` = `.26/.24/.25` |
| Router hashing | `net.ipv4.fib_multipath_hash_policy = 0` (L3: src/dst IP), `net.ipv4.fib_multipath_use_neigh = 0` |
| Cilium LB | `kubeProxyReplacement: true`, `loadBalancer.algorithm: maglev`, `loadBalancer.mode: dsr`, `routingMode: native` |
| Gateways | `gatewayClassName: cilium` — `internal` (`.201`), `external` (`.202`), `external-cf` (`.203`), `external-vps` (`.204`) in `kubernetes/apps/kube-system/cilium/gateway/` |
| Node MACs (server VLAN) | k8s-04 `84:a9:38:9d:b9:f3` (.24), k8s-05 `00:50:56:9e:7e:65` (.25), k8s-06 `00:50:56:9e:e9:f1` (.26) |
| Client | Windows desktop on a separate client VLAN, routed to the server VLAN via the UCG |

## 4. Investigation and evidence

### 4.1 First pass: Dispatcharr and ynoTV settings

Dispatcharr `proxy_settings` at the start: `buffering_timeout: 15`, `channel_shutdown_delay: 0`, `new_client_behind_seconds: 5`, `redis_chunk_ttl: 60`.

- The provider feed has real 10–14 s gaps (`Stream unhealthy ... no data for 13.7s`). With `buffering_timeout: 15` Dispatcharr never failed over for them. **Changed to `10`** (by the user).
- `channel_shutdown_delay: 0` tears the channel down the instant the last client leaves, so every ynoTV reconnect re-initialised the provider stream. **Left at 0 by choice** (only ynoTV was affected).
- These explained some rebuffering but not the reconnect pattern. The 5-minute resets (§4.3) are the main cause.

ynoTV settings applied: stall detection timeout 10 → 30 s, event-based reconnect off, `--network-timeout=30`. Two ynoTV bugs found along the way are in §7.

### 4.2 Ruled out early

| Suspect | Result |
|---|---|
| Router BGP session flaps | All three worker sessions up 70–147 h |
| Router L2 announcements | Not used (`l2announcements.enabled: false`; one stale lease from January) |
| HTTP/2 | The internal Gateway negotiates HTTP/1.1 only |
| Envoy timers / Gateway itself | An in-cluster stream through `.201` (from the Dispatcharr pod, `--resolve` to `.201`) ran 200 s across a reset mark without error |
| VPN / filtering software on the desktop | None active in the traffic path |
| ynoTV / mpv | A plain `curl` from WSL on the same desktop was reset at the same instants (§4.3) |

### 4.3 The 5-minute resets (A/B tests from the desktop)

Streams of the same channel (`/live/.../221.ts`) run in parallel:

| Mark | ynoTV (FQDN) | `curl` via FQDN (`.201`) | `curl` direct LB (`.112:9191`) | `curl` in-cluster via `.201` |
|---|---|---|---|---|
| 12:07:14 | reset | reset at 12:07:14 | survived | – |
| 12:12:14 | reset | reset at 12:12:15 | survived (8 min run, ended by `--max-time`) | – |
| 12:17:14 | reset at 12:17:17 | reset at 12:17:18 | – | survived |
| 12:37:14 | reset at 12:37:18 | 2 streams reset at 12:37:18.9 | – | – |

Earlier ynoTV drops the same day: 11:42:14, 11:47:16, 11:52:23, 11:57:14, 12:02:14 — wall-clock aligned, across two separate mpv processes.

### 4.4 Desktop packet capture (headers only, Npcap/dumpcap)

At 12:22:19 the desktop received a burst of RSTs from `192.168.30.201:443` with **TTL 63** (one hop behind the router) and **IP ID 0** — kernel-generated RSTs answering packets for a connection with no socket. Afterwards the *original* sender kept retransmitting (12:22:20, :22, :25, :32, :45, 12:23:12, exponential backoff), i.e. the owning node never saw the reset.

### 4.5 Node-side socket snapshots

Read from `/proc/net/tcp` in the `cilium-envoy` pods (host network) every ~5 s. Addresses are little-endian hex (e.g. `.201:443` is `C91EA8C0:01BB`); filter on the client's IP encoded the same way.

- All of the desktop's connections to `.201` (streams and idle keep-alives) were on **k8s-06**; its connections to `.202` were on k8s-05. Consistent with the router's L3 hash.
- At **12:37:20** three k8s-06 sockets (one stream with 1.6 MB queued, two light connections) started retransmitting at the same moment: the desktop's ACKs stopped arriving.
- Leftover sockets from earlier resets sat on k8s-06 for many minutes (e.g. 1.2 MB unsent, 10 retransmits), matching the "ghost" clients in Dispatcharr.

### 4.6 Router capture (the decisive data)

Collected on the UCG with `tcpdump` on the server-VLAN bridge, `ip -ts monitor neigh nexthop route`, and `conntrack -E` for 11 minutes (12:34–12:45).

| Finding | Detail |
|---|---|
| No control-plane trigger | No route, nexthop, or neighbour events for `.24/.25/.26` at 12:37 or 12:42 |
| Fast path in use | tcpdump on the server-VLAN bridge saw **4,373 packets in 11 min**; conntrack counted 17–20 k client packets and 58 k server packets (79–86 MB) **per test stream**. Established flows bypass the Linux stack. |
| Kernel path → k8s-06 | Every client→`.201` packet the CPU handled went to k8s-06's MAC |
| **Misrouted packets → k8s-05** | At **12:37:18.9**, **k8s-05** (`00:50:56:9e:7e:65`) sent bursts of RSTs *as `192.168.30.201`* for connections owned by k8s-06 (ports 51562, 51568, 59190, then 59223, 59195 at 12:37:22). k8s-05 can only do that if the router delivered those flows' packets to it — via the fast path, since the kernel path never did. |
| Conntrack | Normal lifecycle (`ESTABLISHED` → `CLOSE` at 12:37:18.93 → `DESTROY`); no `[OFFLOAD]` flag is exposed by this firmware |

Router info at capture time: `nft` not installed, no IPS (Suricata) process visible in the process list.

## 5. Why the direct LB path survives

| | Cilium Gateway (`.201`) | Dispatcharr LB Service (`.112`) |
|---|---|---|
| Where TCP terminates | `cilium-envoy` on the node that receives the packet (host network, BPF/TPROXY redirect to the **local** proxy) | The Dispatcharr pod |
| Packet arrives at another node mid-flow | That node has no socket → kernel RST | maglev picks the same backend pod on every node; packet is forwarded there |
| Return traffic | From the owning node's Envoy | DSR: straight from the pod |
| Result when the router moves a flow | Connection reset | Connection survives, **unless** the client then sends a full-size packet and the backend is on another node: before `pmtuDiscovery` that packet was dropped silently (§10) |

## 6. Fix options (all keep ECMP)

### 6.1 Router: stop the fast path from re-pathing flows

**UI options (unverified for UCG Ultra):**

- UniFi Network 10.5.x added a **Hardware Acceleration** option, documented for the UDM Beast; a later note says it is validated "only when Smart Queues or QoS are enabled". Check **Settings → Routing** and the gateway's advanced settings for it on the current Network version.
- Indirect: enabling **Smart Queues** (Settings → Internet → WAN) has been reported to disable acceleration (UCG Fiber report). Not confirmed for UCG Ultra or for inter-VLAN traffic.

**Confirm first (runtime only, reverts on reboot).** On the UCG:

```sh
lsmod | grep -iE 'ecm|sfe|nss|flow_table'
ls /sys/kernel/debug/ecm/ 2>/dev/null
# If ECM is present: stop new acceleration and flush accelerated flows
echo 1 > /sys/kernel/debug/ecm/front_end_ipv4_stop
echo 1 > /sys/kernel/debug/ecm/ecm_db/defunct_all
# Revert: echo 0 > /sys/kernel/debug/ecm/front_end_ipv4_stop   (or reboot)
```

Paths follow Qualcomm's `qca-nss-ecm` and may differ on UniFi firmware. With ECM paused, rerun the stream test across two 5-minute marks (§8). No resets = confirmed.

**Trade-offs of disabling acceleration:**

| Area | Impact |
|---|---|
| Router CPU | Every routed packet (WAN and inter-VLAN) takes the full kernel path |
| Throughput | Rated 1 Gbps with IDS/IPS, and that limit reportedly applies to LAN-to-LAN routing; LAN ports are 1 GbE, so likely little change for typical use |
| Latency/jitter | Slightly higher under load; negligible at streaming bitrates |
| Heavy inter-VLAN flows | Media, Longhorn/NFS backups, replication between VLANs now cost router CPU |
| Scope | Global; no per-flow exemption |
| Smart Queues route | Also caps WAN at the configured rate (~90–95% of line) and adds CPU, in exchange for less bufferbloat |
| SSH changes | Unsupported; lost on reboot/firmware/provision — testing only |

### 6.1a Observed side effect: router CPU saturation with acceleration off

On 2026-11-16, about three hours after acceleration was turned off, buffering came back for a different reason. There were no curl receive failures and no 5-minute resets; instead provider data stopped arriving.

| Time | sabnzbd download | UCG CPU | WAN latency | Streams |
|---|---|---|---|---|
| 16:40–16:54 | 0 | 12–22% | ~19 ms | normal |
| 16:55 | ~200 Mbps starts | 23% | 31 ms | |
| 16:57–16:58 | 70–200 Mbps | 91% | 99 ms | |
| 16:59–17:04 | 67–198 Mbps | 80–82% | 420–453 ms | Dispatcharr `Buffering timeout` at 17:00:13 on two channels from **two different providers** at once; every backup stream then gave `no data for 8.0s`; ynoTV ran dry at 17:04:43 and its retries got no data for ~50 s |
| 17:09–17:10 | 188–233 Mbps | 85% | 255 ms | still degraded |

Same download, acceleration **on** (Nov 13 → Nov 16 13:35, 63 five-minute windows with sabnzbd ≥ 100 Mbps): sabnzbd median 220 Mbps / max 352 Mbps, UCG CPU median **24%** / max 55%, WAN latency median **20 ms** / max 52 ms.

So the UCG Ultra cannot forward a sustained ~200 Mbps WAN download in software without saturating its CPU, and the resulting queueing delay starves the IPTV provider connections (the provider→Dispatcharr leg is WAN, so every client is affected, including TiviMate). Data: unpoller (`unpoller_device_cpu_utilization_ratio`, `unpoller_device_wan_monitor_latency_average_seconds`) and cAdvisor (`container_network_receive_bytes_total` for the sabnzbd pod) in Prometheus.

Options:

- **Acceleration back on + pod-based Gateway (§6.2).** Restores router performance; fixes the resets in the cluster. Until §6.2 is in place, point long-lived stream clients at the LB IP (§6.3).
- **Acceleration off + cap sabnzbd** (sabnzbd → Config → General → maximum line speed / percentage, or fewer server connections) low enough that the UCG stays well below saturation. Slower downloads; other bulk WAN transfers can still hit the same limit.

**Outcome:** acceleration was turned back on the same evening (2026-11-16), with internal stream clients on the LB IP (§6.3). The pod-based Gateway (§6.2) is not decided.

**Also:** report to Ubiquiti — "ECMP BGP route with `fib_multipath_hash_policy=0`; fast-path-forwarded flow is sent to a different nexthop than the kernel route decision about every 5 minutes, with no route/neighbour change; TCP-terminating backends reset."

### 6.2 Cluster: pod-based Envoy behind a maglev/DSR LoadBalancer

Make Gateway connections independent of which node the router picks, the same way the Dispatcharr LB Service already is.

**Design:** use a Gateway API implementation that runs Envoy as a Deployment behind a `type: LoadBalancer` Service (e.g. Envoy Gateway). Cilium then load-balances to the Envoy pods with BGP ECMP from all nodes + maglev + DSR. A flow moved by the router still lands on the same Envoy pod.

**Rollout outline:**

1. Add the controller (HelmRelease), a `GatewayClass`, and an `EnvoyProxy` config: Service `type: LoadBalancer` with `lbipam.cilium.io/ips`, `externalTrafficPolicy: Cluster`, 2–3 replicas spread across nodes, PodDisruptionBudget, resources per `home-ops` sizing rules.
2. Pilot: a test Gateway on a free pool IP, a second HTTPRoute for Dispatcharr, rerun the 5-minute test (§8).
3. Migrate one Gateway at a time by changing only `gatewayClassName` (and moving the IP), keeping names and namespaces. The 61 HTTPRoutes reference `kube-system/internal` etc. by name, so they need no edits. Order: `internal`, `external-vps`, `external`, `external-cf`.
4. Verify per Gateway: HTTPRoute timeouts (Dispatcharr uses 12 h), WebSockets (Dispatcharr UI, Grafana), client IPs (DSR preserves source IP; `DISPATCHARR_TRUSTED_PROXIES` already covers `10.42.0.0/16`), external-dns and gatus annotations, certificates.

The current Gateways use plain HTTP/HTTPS listeners with certificate secrets only — no TLSRoute/GRPCRoute or Cilium Envoy config resources — so the migration is mostly mechanical.

**Trade-offs:** one more controller plus Envoy pods to run and keep updated; Envoy Gateway images are on docker.io (check for a ghcr.io mirror first); Hubble loses HTTP-level flow visibility for gateway traffic; rolling Envoy pods drops connections on the replaced pod (same as restarting `cilium-envoy` today; mitigate with connection draining). In return, Gateway connections no longer depend on router behaviour.

### 6.3 Client workaround (in place)

Internal streaming clients point at the LB IP directly (`http://192.168.30.112:9191`). External clients keep using the external FQDN. In ynoTV, changing the source URL is not enough: the stored channel URLs must be refreshed by re-syncing the source.

### 6.4 Rejected

- **Single path / `maximum-paths 1`, or local-preference to prefer one node for all Gateway IPs.** Fixes it, but gives up having all nodes accept connections.

### 6.5 Single path for `external-vps` only (2026-12-20)

The only HTTPRoutes on `external-vps` (`.204`) are Plex, Emby and Dispatcharr. All three request `gpu.intel.com/i915`, and k8s-04 is the only node with an iGPU. If k8s-04 is down, those backends are down anyway, so the §6.4 objection does not apply to this Gateway.

`.204` is now advertised from k8s-04 only (`kubernetes/apps/kube-system/cilium/app/bgp.yaml`):

- `bgp-advertisement` excludes Services labelled `gateway.networking.k8s.io/gateway-name=external-vps`.
- `bgp-advertisement-k8s-04` selects that Service. Only `bgp-peer-config-k8s-04` uses it, together with the default advertisement.
- k8s-04 is removed from `bgp-cluster-config` and has its own `bgp-cluster-config-k8s-04`.

The UCG has a single nexthop (`.24`) for `.204`, so its fast path has no other node to send a flow to. Envoy on k8s-04 also forwards to a local backend pod, with no extra hop. `.201`–`.203` keep ECMP and the §6.3 workaround.

If another iGPU node is added, add it to `bgp-cluster-config-k8s-04`.

Verify:

- On the UCG: `vtysh -c 'show ip route 192.168.30.204/32'` shows one nexthop, `192.168.30.24`; `.201`–`.203` still show three.
- From outside the LAN, stream through the external-vps FQDN across two hh:m2:14 / hh:m7:14 marks (§8).

## 7. ynoTV findings (separate from the root cause)

- **`--cache*` params are dropped when Time Shift is on.** The frontend passes `--cache=yes`; the backend removes every custom param that *starts with* `--cache` (`packages/app/src-tauri/src/lib.rs`, prefix match without `=`), so `--cache-pause-initial` / `--cache-pause-wait` never reach mpv. Workaround: put them in `%LOCALAPPDATA%\ynoTV\mpv\mpv.conf` (mpv reads it; the filter cannot strip it), or turn Time Shift off.
- **Watchdog fires ~1 s into any rebuffer.** The idle check `(coreIdle || idleActive) && !madeProgress` treats mpv's paused-for-cache state as idle and ignores the stall timeout (`packages/ui/src/hooks/usePlayback.ts`).
- **mpv uses libcurl for HTTP** in this build; its retry path only covers seekable streams, so a dropped live stream becomes EOF. `--stream-lavf-o=reconnect*` has no effect unless `--curl-enabled=no` is set (and repeated `--stream-lavf-o=` lines overwrite each other; use `--stream-lavf-o-append=`).
- Logs: `%LOCALAPPDATA%\com.ynotv.app\logs\ynotv.log`, `%APPDATA%\com.ynotv.app\mpv.log` (rotates to `mpv.1.log` on each mpv start). Settings: `%APPDATA%\com.ynotv.app\.settings.dat`.

## 8. How to rerun the test

From WSL on the desktop, run a stream through the Gateway and one direct, across at least two hh:m2:14 / hh:m7:14 marks:

```sh
URL='https://dispatcharr.${INTERNAL_SECRET_DOMAIN}/live/<user>/<pass>/221.ts'   # fill in
curl -sS -o /dev/null --max-time 660 -w 'exit=%{exitcode} secs=%{time_total} err=%{errormsg}\n' "$URL" &
curl -sS -o /dev/null --max-time 660 -w 'exit=%{exitcode} secs=%{time_total} err=%{errormsg}\n' \
  "$(echo "$URL" | sed -E 's#https://[^/]+#http://192.168.30.112:9191#')" &
wait
```

Pass: both end with `exit=28` (hit `--max-time`). Fail: the Gateway stream ends early with `exit=56 ... Connection reset by peer`.

Router-side evidence collection (read-only, 11 min, headers only):

```sh
D=/tmp/ecmpdiag; rm -rf $D; mkdir -p $D; cd $D
timeout 660 tcpdump -i <server-bridge> -n -s 128 -w gw.pcap 'host <client-ip> and host 192.168.30.201 and tcp port 443' 2>tcpdump.err &
timeout 660 ip -ts monitor neigh nexthop route > monitor.txt 2>&1 &
timeout 660 conntrack -E -p tcp --orig-src <client-ip> --orig-dst 192.168.30.201 -o timestamp > conntrack.txt 2>&1 &
wait; tar czf /tmp/ecmpdiag.tgz -C /tmp ecmpdiag
```

In the pcap, RSTs from `192.168.30.201` whose source MAC is not the node holding the connection are the signature of this problem.

## 9. Open items

- [x] Confirm the fast path is the cause — confirmed by turning Hardware Acceleration off in the UniFi UI (2026-11-16); resets stopped.
- [x] Try router acceleration off (2026-11-16) — fixed the resets, but saturated the UCG CPU under a ~200 Mbps download (§6.1a). Turned back on the same evening.
- [x] Internal stream clients on the Dispatcharr LB IP (§6.3).
- [ ] Decide whether to build the pod-based Gateway (§6.2). Until then, the LB-IP workaround stays.
- [ ] `external-vps` single path (§6.5): after the rollout, check the UCG route and run the §8 test through the external-vps FQDN.
- [ ] Optional: report to Ubiquiti (§6.1) and file the two ynoTV bugs (§7).
- [ ] Optional: verify AerioTV is also reset (stream across a mark and watch Dispatcharr for a reconnect from that client).
- [ ] DSR MTU blackhole on split flows (§10): `pmtuDiscovery.enabled: true` and the `CiliumFIBLookupDrops` / `CiliumDSRFragNeededRepeating` alerts. After the rollout, check §10.5 and watch for a week that the FIB drops stay at zero.

## 10. DSR LB paths: MTU blackhole on split flows (2026-12-16)

The fast path doesn't only break the Gateways. On the maglev/DSR LoadBalancer IPs it can blackhole single packets, which stalls a connection for up to ~16 minutes instead of resetting it.

### 10.1 Symptom

`CrowdSecEdgeAgentHeartbeatStale` fired for edge-01 (heartbeat gap 21:18:35–21:35:28 CT) and cleared by itself. The edge host, its NPMplus bouncer and the LAPI were healthy throughout:

- The bouncer on the same host kept pulling `/v1/decisions/stream` every ~8 s for the whole gap.
- Other agents logged in to the LAPI in ~200 ms during the gap.
- The LAPI logged the agent's token refresh as `POST /v1/watchers/login 401 16m6.6s`: it received the headers at the start of the gap and never the body.
- The agent logged `read tcp …->192.168.30.195:8080: read: connection timed out` on that login, then `heartbeat error: … could not get jwt token`. Every agent API call waits behind the token refresh, so heartbeats stopped too.

### 10.2 Root cause

1. edge-01's connections to the LAPI LB IP (`.195`) normally enter the cluster through one node. The UCG fast path sent packets of some established connections to a **different** node: the same client ports were in Cilium conntrack on both nodes.
2. When a node's first packet of a connection is not a SYN, Cilium (`bpf/lib/lb.h`, `lb_need_dsr_info`) sets `need_dsr_info` on the entry ("forced DSR info") and adds the 8-byte DSR IPv4 option to **every** later packet of that connection, instead of only the SYN. `cilium-dbg bpf ct list global` prints that bit (0x4) as `Nat64`; in 1.20 it is `need_dsr_info`.
3. A full-size 1500-byte segment becomes 1508 bytes. `dsr_is_too_big()` only checks the size when `ENABLE_DSR_ICMP_ERRORS` is compiled in, which needs `pmtuDiscovery.enabled` (default `false`). Without it the option is added anyway, the kernel FIB lookup returns `FRAG_NEEDED`, and Cilium drops the packet as `FIB lookup failed`. No ICMP goes back, so the client never lowers its PMTU and retransmits the same segment until TCP gives up (`tcp_retries2`, ~16 min).
4. Small packets fit, so only large client→server requests hang. The agent's login is its only large request (the body lists every installed scenario).

It only bites when the backend pod is on another node, because a node that delivers to a local backend doesn't add the option. Replies (DSR, straight from the pod) are never affected.

### 10.3 Evidence

| Check | Result |
|---|---|
| `cilium_drop_count_total{reason="FIB lookup failed"}` | Only on the node the flows were moved to, only during the stall: 9 drops in the first 2 min, then 1 every 2 min. That is the TCP retransmission backoff of one segment (RTO doubling up to the 120 s cap). |
| Earlier edge-01 heartbeat gaps (2026-12-15 13:30, 2026-12-16 05:18 and 10:18) | Each matches a burst of the same drops on the same node. At 10:18 the login completed after 3m35s, once a retransmission took another path. |
| Conntrack on the entry node | Every edge-01 → `.195` entry had `need_dsr_info` set, including the stalled connection's port. None of the entries on the node the flows normally enter had it. |
| Other services | Forced entries also existed for Dispatcharr (`.112`) and Plex (`.110`) on nodes that forward to their pods. No drops so far: those clients mostly send small requests. |

### 10.4 Fix

`pmtuDiscovery.enabled: true` in the Cilium HelmRelease. The node that would add the option to an oversized packet answers ICMP fragmentation-needed (MTU 1492) instead. The client lowers its PMTU for that destination and resends, and the connection survives. It does nothing about the fast path itself; flows still get split.

Alerts (`kubernetes/apps/kube-system/cilium/app/prometheusrule.yaml`):

- `CiliumFIBLookupDrops`: any `FIB lookup failed` drop. After the fix, oversized DSR packets no longer reach the FIB lookup, so a drop here is a new problem.
- `CiliumDSRFragNeededRepeating`: ≥5 `Fragmentation needed` events on a node in 10 min, for 10 min. Each split flow should cost one ICMP reply. A steady rate means the replies are filtered somewhere between the cluster and the client.

Alternatives not taken: `externalTrafficPolicy: Local` (fixes one service only), `maximum-paths 1` (§6.4), MSS clamping on the clients (per host, hides the problem), a larger underlay MTU (every node, the switch and the vSwitch).

### 10.5 Verify after the rollout

- `kubectl -n kube-system get cm cilium-config -o jsonpath='{.data.enable-pmtu-discovery}'` prints `true`.
- Every cilium-agent has `#define ENABLE_DSR_ICMP_ERRORS 1` in `/var/run/cilium/state/globals/node_config.h`.
- Forced-mode entries on a node: `cilium-dbg bpf ct list global | grep '^TCP SVC' | grep -E 'Flags=0x[0-9a-f]*[4567cdef] '`.
- Live drops on a node: `cilium-dbg monitor --type drop` in its cilium-agent (with `timeout` so it ends by itself).

## Sources

- [UniFi Network Application 10.5.67 release notes](https://community.ui.com/releases/UniFi-Network-Application-10-5-67/375288b9-a4b4-46f1-a19d-5c787d342c2b)
- [UniFi OS – Cloud Gateways 5.0.12](https://community.ui.com/releases/UniFi-OS-Cloud-Gateways-5-0-12/cc83d900-1a8e-4844-a5c6-cfedc03c988d)
- [UCG Fiber Hardware Acceleration Issue (Ubiquiti Community)](https://community.ui.com/questions/73ae432a-a09b-48eb-8d4b-073818d98c5c)
- [Why Your Ubiquiti EFG Can't Push 25 Gbps Inter-VLAN (gist)](https://gist.github.com/galvesribeiro/89ce0232c8bc1971af84aee84746dc66)
- [UniFi Cloud Gateway Ultra – Tech Specs](https://techspecs.ui.com/unifi/unifi-cloud-gateways/ucg-ultra)
- [UniFi Cloud Gateway Ultra Review: The 1 Gbps Ceiling](https://unifiguide.com/posts/unifi-cloud-gateway-ultra-review/)
- [ynoTV source (tbeezy/ynotv)](https://github.com/tbeezy/ynotv)
- [mpv `stream_curl.c`](https://github.com/mpv-player/mpv/blob/master/stream/stream_curl.c)
