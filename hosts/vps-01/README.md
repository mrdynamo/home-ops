# vps-01: the VPS edge (NPMplus)

The Oracle Cloud VPS that serves Plex, Emby and Dispatcharr (path B;
private: `external-exposure-hardening.md`): clients connect to the VPS's public IP, NPMplus
terminates TLS, and proxies over the site-to-site VPN to the cluster's `external-vps` gateway. It is not behind Cloudflare.

| File | Purpose |
| --- | --- |
| [compose.yaml](compose.yaml) | NPMplus and the CrowdSec agent (log parsing + AppSec for NPMplus), pinned by digest (Renovate updates them). |
| [vps-deploy.service](vps-deploy.service) | Pulls `hosts/vps-01` from `main` and runs `docker compose up -d`. |
| [vps-deploy.timer](vps-deploy.timer) | Runs the service 2 minutes after boot, then every 10 minutes. |
| [crowdsec-hub-upgrade.sh](crowdsec-hub-upgrade.sh) | Updates the CrowdSec hub (new AppSec virtual patches) and restarts the agent only when something changed. Identical to the edge-01 copy. |
| [crowdsec-hub-upgrade.service](crowdsec-hub-upgrade.service) | Runs the script from `/srv/vps/repo`, so script changes deploy with the next pull. |
| [crowdsec-hub-upgrade.timer](crowdsec-hub-upgrade.timer) | Runs the service hourly, at a random point in the first 20 minutes. |

On the VPS:

| Path | What |
| --- | --- |
| `/srv/vps/repo` | Sparse clone of this repository (only `hosts/vps-01`) |
| `/srv/vps/npmplus` | NPMplus data (configuration, certificates, logs) |
| `/srv/vps/crowdsec` | CrowdSec agent configuration and hub data |
| `/etc/vps/vps.env` | Deploy gate and `CROWDSEC_AGENT_PASSWORD` (root, `0600`). Never in Git. The deploy fails if the password is missing. |

Changes go through Git: edit `compose.yaml`, merge, and the VPS applies it within 10 minutes. Roll
back by reverting the commit.

This repository is public. Keep IPs, hostnames, tokens and passwords out of this folder; the steps
below use `<PLACEHOLDERS>`.

## Install and cutover

NPMplus starts empty: the three proxy hosts and their certificate (one wildcard) are recreated by hand, so there is no
database migration (an NPM 2.17 database needs an NPMplus `develop` build to migrate).

### A. Prepare (any time, no impact on the running proxy)

1. Merge this folder to `main`.
2. SSH to the VPS, then check the tools. Expect a version from each:

   ```sh
   docker compose version; git --version
   ```

3. Pull the NPMplus image now, so the cutover doesn't wait for the download:

   ```sh
   sudo docker pull docker.io/zoeyvid/npmplus:2026-12-09-r2@sha256:9a148e06f8e3a4d86dc5e41a692a430eca65f93d50db34bc841c1c2b4666e391
   ```

   Use the digest in `compose.yaml` if Renovate has updated it since.

4. Create the folders:

   ```sh
   sudo mkdir -p /srv/vps /etc/vps && sudo chmod 700 /etc/vps
   ```

5. Install the systemd units from `main`, then enable the timer. One command at a time:

   ```sh
   sudo curl -fsSL -o /etc/systemd/system/vps-deploy.service https://raw.githubusercontent.com/mrdynamo/home-ops/main/hosts/vps-01/vps-deploy.service
   ```

   ```sh
   sudo curl -fsSL -o /etc/systemd/system/vps-deploy.timer https://raw.githubusercontent.com/mrdynamo/home-ops/main/hosts/vps-01/vps-deploy.timer
   ```

   ```sh
   sudo systemctl daemon-reload && sudo systemctl enable --now vps-deploy.timer
   ```

6. Check that the gate holds. The service must be skipped, not run:

   ```sh
   sudo systemctl start vps-deploy.service; systemctl status vps-deploy.service --no-pager | head -5
   ```

   Expect `start condition unmet` (or `ConditionPathExists=/etc/vps/vps.env was not met`), and no `npmplus` container in `sudo docker ps`.

7. Record what the current NPM serves. This reads its database read-only and prints no secrets. Check the volume path first:

   ```sh
   sudo docker volume inspect npm_proxydata --format '{{ .Mountpoint }}'
   ```

   Expect `/var/lib/docker/volumes/npm_proxydata/_data`. If it differs, change `DB=` in the next command to match. Then paste as one block:

   ```sh
   sudo DB=/var/lib/docker/volumes/npm_proxydata/_data/database.sqlite python3 - <<'EOF'
   import json, os, sqlite3
   db = sqlite3.connect("file:" + os.environ["DB"] + "?mode=ro", uri=True)
   db.row_factory = sqlite3.Row
   print("== certificates")
   for r in db.execute("select id, nice_name, domain_names, provider, meta from certificate where is_deleted = 0"):
       m = json.loads(r["meta"] or "{}")
       print(f'cert {r["id"]}: {json.loads(r["domain_names"])} provider={r["provider"]} dns={m.get("dns_provider")} email={m.get("letsencrypt_email")}')
   print("== proxy hosts")
   skip = {"created_on", "modified_on", "owner_user_id", "is_deleted", "meta"}
   for r in db.execute("select * from proxy_host where is_deleted = 0"):
       d = {k: r[k] for k in r.keys() if k not in skip}
       d["domain_names"] = json.loads(d["domain_names"])
       d["locations"] = json.loads(d["locations"] or "[]")
       print(json.dumps(d, indent=2))
   print("== other objects (recreate these too if not 0)")
   for t in ("redirection_host", "dead_host", "stream", "access_list"):
       print(t, db.execute(f"select count(*) from {t} where is_deleted = 0").fetchone()[0])
   EOF
   ```

   Save the output in your private note. It lists, per proxy host: domain names, `forward_scheme`, `forward_host`, `forward_port`, `certificate_id`, `ssl_forced`, `http2_support`, `hsts_enabled`, `hsts_subdomains`, `block_exploits`, `caching_enabled`, `allow_websocket_upgrade`, `access_list_id`, `advanced_config` and custom `locations`.

8. Create a Cloudflare API token for the DNS challenge (new token, so the old one can be revoked later):
   1. Cloudflare dashboard → **My Profile → API Tokens → Create Token**.
   2. Template **Edit zone DNS** → **Use template**.
   3. **Zone Resources**: Include → Specific zone → `<domain>`.
   4. **Continue to summary → Create Token**. Copy the token.
   5. Save it in 1Password.

### B. Cutover (quiet time; about 15 minutes without Plex, Emby and Dispatcharr through the VPS)

1. Stop the old NPM. `stop` keeps its container and volumes for rollback:

   ```sh
   cd /home/ubuntu/docker/npm && sudo docker compose stop && sudo docker ps --format '{{.Names}}'
   ```

   Expect no `reverse-proxy` in the list. The deploy service never stops it for you: it's a different Compose project (`npm`, from its folder), and `--remove-orphans` only touches the `vps` project. With it still running, the deploy just fails on the busy ports and the old proxy keeps serving. A manual stop also survives reboots (`restart: unless-stopped`).

2. Open the gate:

   ```sh
   echo '# vps-01 deploy gate (hosts/vps-01/README.md). Phase 2 secrets go here.' | sudo tee /etc/vps/vps.env >/dev/null && sudo chmod 600 /etc/vps/vps.env
   ```

3. Deploy now instead of waiting for the timer:

   ```sh
   sudo systemctl start vps-deploy.service; systemctl status vps-deploy.service --no-pager | head -5
   ```

   Expect `Deactivated successfully` (or `status=0/SUCCESS`). Then:

   ```sh
   sudo docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Ports}}\t{{.Status}}'
   ```

   Expect `npmplus`, `Up`, ports `443->443/tcp` and `85->81/tcp` only.

4. Open the admin UI from home: `https://<VPS_PRIVATE_IP>:85` (https now; accept the self-signed certificate warning).
   - A setup page: create the admin account (your email, a new password from 1Password).
   - A login page: the initial credentials are in the log: `sudo docker logs npmplus 2>&1 | grep -i -E 'password|login|admin'`. Log in, then change the email and password.

5. **Settings → Default Site → No Response (444)** → Save (as 0.7.7).

6. Create the certificate. As of 2026-12-13 (A.7) there is one: a wildcard for the domain, used by all three hosts.
   1. **SSL Certificates → Add SSL Certificate → Let's Encrypt** (NPMplus may call it **Add Certificate**).
   2. **Domain Names**: `*.<domain>`
   3. Turn on **Use a DNS Challenge**. **DNS Provider**: Cloudflare.
   4. **Credentials File Content**: replace the example with `dns_cloudflare_api_token = <token from A.8>`.
   5. Leave **Propagation Seconds** empty. Accept the terms. **Save**.
   6. Wait for it to finish (up to 2 minutes). It must show an expiry date about 90 days out.

7. Create the proxy hosts: `emby.<domain>`, `plex.<domain>` and `dispatcharr.<domain>`, all with the same settings (A.7, 2026-12-13). For each, **Hosts → Proxy Hosts → Add Proxy Host**:
   - **Details** tab:
     - **Domain Names**: the one host name
     - **Scheme**: `https`
     - **Forward Hostname / IP**: `192.168.30.204` (the `external-vps` gateway)
     - **Forward Port**: `443`
     - **Access List**: none (Publicly Accessible), if the field is shown
     - NPMplus has no **Cache Assets**, **Block Common Exploits** or **Websockets Support** switches. Websockets are always on; caching was off on the old NPM; CrowdSec AppSec replaces the exploit filter in Phase 2 (hardening 2.4.5).
   - **Custom Locations** tab: none.
   - **SSL** tab:
     - **SSL Certificate**: `*.<domain>` (step 6)
     - **Force SSL**: on
     - **HTTP/3**: off (NPMplus always serves HTTP/2 and has no switch for it; HTTP/3 needs UDP 443, which isn't published or allowed by the security list)
     - **HSTS Enabled**: off; **HSTS Subdomains**: off
   - **Advanced** tab, exactly these two lines. The gateway only completes TLS when the request carries the host name (SNI), and NPM doesn't send it to an IP by default:

     ```nginx
     proxy_ssl_server_name on;
     proxy_ssl_name $host;
     ```

   - **Save**. The host must show **Online**.
   - If saving fails or the host goes **Offline** with an nginx error about a `duplicate` `proxy_ssl_server_name`, NPMplus already sets it: remove that line, keep `proxy_ssl_name $host;`, and save again.

8. Verify:
   1. From your Mac, each host has a fresh certificate. At home, split DNS sends these names to the home gateway instead of the VPS, so connect to the VPS's public IP explicitly (replace `<VPS public IP>` and `<domain>`):

      ```sh
      V=<VPS public IP>; D=<domain>; for h in plex emby dispatcharr; do printf "%-14s " "$h"; echo | openssl s_client -connect "$V:443" -servername "$h.$D" 2>/dev/null | openssl x509 -noout -enddate; done
      ```

      Expect a `notAfter=` date about 90 days out for each.
   2. On a phone on cellular (Wi-Fi off), play something in Plex, Emby and Dispatcharr for about 30 seconds each.
      - Emby's apps connect to the address Emby advertises, not the one you typed. If the browser works but the app hangs on "connecting", set Emby → **Settings → Network**: **Public https port** `443` and secure connections handled by the reverse proxy, then restart Emby. Emby itself doesn't listen on 443; the VPS and the cluster gateway terminate TLS. If the app still hangs, remove the server in the app and add it again with host `https://emby.<domain>` and port `443`.
   3. Real client IPs reach NPMplus: `sudo tail -n 5 /srv/vps/npmplus/nginx/logs/access.log` shows the phone's public IP, not a `172.x` Docker address.
   4. Gatus: the Plex, Emby and Dispatcharr checks stay green.
   5. The VPS firewall policies still behave (hardening 0.5.6 test block).

9. Update the home reverse proxy's entry for the VPS admin UI (hardening 0.7.3): scheme **https** (NPMplus serves its admin UI over https), same host and port `85`.

10. After step 8 passes, turn on HSTS (browsers then refuse plain HTTP and certificate click-through for these hosts). For each of the three proxy hosts: **Edit → SSL** tab → **HSTS Enabled** on, **HSTS Subdomains** off → **Save**. Check from your Mac (replace `<VPS public IP>` and `<domain>`):

    ```sh
    V=<VPS public IP>; D=<domain>; for h in emby plex dispatcharr; do printf "%-14s " "$h"; curl -sI --resolve "$h.$D:443:$V" "https://$h.$D/" | grep -i '^strict-transport-security' || echo "no HSTS header"; done
    ```

    `--resolve` sends the request to the VPS; without it, split DNS at home sends it to the home gateway, which doesn't add the header.

    Expect a `strict-transport-security: max-age=…` line for each.

### Rollback (during or after the cutover)

```sh
sudo rm -f /etc/vps/vps.env
```

```sh
sudo docker compose -f /srv/vps/repo/hosts/vps-01/compose.yaml down
```

```sh
cd /home/ubuntu/docker/npm && sudo docker compose start
```

The old NPM comes back with its own data and certificates. NPMplus's data stays in `/srv/vps/npmplus` for another try.

### C. Clean up (a week after a good cutover)

1. Remove the old NPM container, its volumes and folder. Check the volume names first:

   ```sh
   sudo docker volume ls | grep npm_
   ```

   ```sh
   cd /home/ubuntu/docker/npm && sudo docker compose down && sudo docker volume rm npm_proxydata npm_letsencrypt
   ```

   ```sh
   cd ~ && rm -rf /home/ubuntu/docker/npm && sudo docker image rm jc21/nginx-proxy-manager:latest
   ```

2. Cloudflare → **My Profile → API Tokens**: delete the token the old NPM used (keep the new one from A.8).

## CrowdSec hub refresh

The CrowdSec image only updates its hub items when the container starts, so new AppSec virtual-patching rules would wait for the next image bump. `crowdsec-hub-upgrade.timer` checks hourly and restarts the agent only when an item or data file changed; the restart takes seconds, and NPMplus passes requests through uninspected meanwhile (`APPSEC_FAILURE_ACTION=passthrough`). Existing connections are not affected.

Install once, after the files are on `main` and `vps-deploy` has pulled them (within 10 minutes). One command at a time:

```sh
sudo curl -fsSL -o /etc/systemd/system/crowdsec-hub-upgrade.service https://raw.githubusercontent.com/mrdynamo/home-ops/main/hosts/vps-01/crowdsec-hub-upgrade.service
```

```sh
sudo curl -fsSL -o /etc/systemd/system/crowdsec-hub-upgrade.timer https://raw.githubusercontent.com/mrdynamo/home-ops/main/hosts/vps-01/crowdsec-hub-upgrade.timer
```

```sh
sudo systemctl daemon-reload && sudo systemctl enable --now crowdsec-hub-upgrade.timer
```

Run it once and read the result. Expect `No hub change; agent left running.` or `Restarting the agent.`:

```sh
sudo systemctl start crowdsec-hub-upgrade.service; journalctl -u crowdsec-hub-upgrade.service -n 20 --no-pager
```
