---
name: timescaledb-cnpg-extension-upgrade
description: 'Upgrade the TimescaleDB or TimescaleDB Toolkit extension version used by the CNPG-managed "postgres" cluster in this home-ops repo. USE FOR: bumping timescaledb/timescaledb_toolkit extension images, building the bridge image in the home-operations/containers repo (apps/timescaledb-bridge, apps/timescaledb-toolkit), running ALTER EXTENSION UPDATE against CNPG safely. Prevents the class of outage caused by version-string mismatches, wrong build sources, and writing to a replica instead of the primary.'
---

# TimescaleDB / Toolkit extension upgrade (CNPG)

The authoritative, current procedure is `docs/cnpg-timescaledb-extension-upgrade.md`
(classify the PR with §3, check §6, follow P1/P2/P3 in §5, helpers in §4). The
background below explains why those steps exist.

## How to present steps to the user (mandatory)

Whenever you give the user steps to run (upgrade plans, rollbacks, recovery):

1. **Split blocks only where something has to happen in between.** If commands can run
   back to back with no intermediate step or check (no output to verify, no manual
   action, no decision), they **must** share one block, chained with `&&` (so a
   failure stops the rest), piped, or on separate lines. Start a new block only where
   the user has to verify output or do something before the next command. A command
   whose output is checked (**Expect:** / **STOP if:**) ends its block.
   - Combine, for example: setting variables and the commands that use them, a
     command and the pipe that filters its output, several read-only lookups whose
     results are checked together at the end.
   - Keep apart, for example: two commands that each need their output checked;
     a check and an action that should only run if the check passed (merge after
     `rollout_wait`, or the `ALTER` before its verification). Each gets its own step,
     so a failure is pinned to one label.
2. **Label every step** with its phase number plus a letter (`1a`, `1b`, `1c`, `2a`, …),
   so steps stay distinct and the user can name the exact one that failed. Put the
   label before the block and follow the block with what it should print
   (**Expect:**) and when to stop (**STOP if:**). **End every command with a comment
   made of the tag `cnpg-ext-upgrade` and the step label**
   (`pgbackup pre-timescaledb-2-32-2  # cnpg-ext-upgrade 2e`). The label shows in the
   terminal next to the output. The tag lets the user find every command of these runs
   in shell history (atuin) by searching `cnpg-ext-upgrade`, or one step with
   `cnpg-ext-upgrade 2e`. Use exactly this tag, for every procedure in this skill
   (P1, P2, P3, rollback, recovery sub-steps such as `# cnpg-ext-upgrade 2f.1`). In a block with several
   lines, put the comment on the last line, after the closing quote of any multi-line
   argument (never inside a quoted string or a heredoc). The user's zsh has
   `interactivecomments` on; in a shell without it, `#` would become an argument. Step `0a` loads the helpers. Say
   that it must be re-run in every new shell, and point to the step that set any
   variable a later step uses.
3. **Verification commands print their result and return on their own.** Never give
   `while true` loops, `watch`, `kubectl get -w`, `kubectl logs -f`, or anything the
   user has to stop with Ctrl-C / Ctrl-Z to read the output. **Pagers count too**:
   `gh` and `git` open output in `less` (`(END)`) unless paging is off. Loading the
   helpers (step `0a`) exports `GH_PAGER=cat GIT_PAGER=cat` for that shell. Have 0a
   print both values so the user can see it took effect, and remind the user that a
   new shell needs 0a again. Use the guide's self-terminating helpers:
   - `rollout_wait <new tag or digest prefix>` (after `flux_apply`) instead of
     looping `pgstate`. It prints `OK` or `STOP` and returns within 30 min.
   - `jobs_verify` instead of `T0=$(jobs_kick …); sleep 300; jobs_check "$T0"`.
   - `sync_pr` as the **first** command of P1 step 10 (the containers `OLD_VERSION`
     sync PR), never a bare `gh pr list` with dispatching only as a fallback. The
     workflow is scheduled only at :23 past the hour, so after a merge the PR usually
     doesn't exist yet. That happened in both P1s on 2026-12-04, and `N` came back
     empty, so `gh pr view ""` complained about the current branch. `sync_pr`
     dispatches the workflow, waits for that run, sets `N`, and prints `OK` only if
     the PR title names the installed versions. It's safe to repeat. Don't dispatch
     it earlier, right after the home-ops merge: the workflow reads `main` through
     raw.githubusercontent.com, which serves a stale copy for up to ~5 min.
     Steps that use `$N` (checks, merge, release) must run in the same shell.
   - A PR's `mergeStateStatus` of `UNKNOWN` only means GitHub hasn't computed it yet.
     The recovery step is the same query again after ~10 s; it is not a STOP.
   - `pgbackup`, `rehearse`, `gh pr checks N --watch`, `gh run watch --exit-status` and
     `kubectl rollout status --timeout=…` are fine: they wait, then exit by themselves.
4. **When the user reports an error, a failure, or unexpected output,** always answer
   with next steps, never with a diagnosis alone. Name the failed step's label, say
   what the output means (guide §8 Troubleshooting), and give the recovery as new
   labelled sub-steps of that step in the same format (`2f.1`, `2f.2`, …). End with
   where to resume (e.g. "then continue at 2g"), or with the rollback (guide §7)
   when the failure is a STOP.

5. **GitHub actions: give the link and the `gh` command.** Every step that acts on a PR
   (review, approve, merge, update the branch, resolve a review thread, watch checks)
   includes the PR's full GitHub URL
   (`https://github.com/mrdynamo/home-ops/pull/N`, `https://github.com/mrdynamo/containers/pull/N`)
   **and** the equivalent `gh` command. The user runs the `gh` command (always for
   merges); the link is for reviewing in the browser.
   - **Release notes:** use a `gh` command when one can show them, for example
     `gh release view 2.32.2 -R timescale/timescaledb`, or
     `gh pr view N -R mrdynamo/home-ops` for the release notes Renovate puts in its PR
     body. Give a link (`https://github.com/<owner>/<repo>/releases/tag/<tag>`) only
     when `gh` can't show them.

Example:

**2a.** Merge the bridge PR. Review: https://github.com/mrdynamo/home-ops/pull/4215
```sh
gh pr merge 4215 -R mrdynamo/home-ops --squash  # cnpg-ext-upgrade 2a
```
**Expect:** `✓ Squashed and merged pull request mrdynamo/home-ops#4215`.
**STOP if:** it is refused (not `APPROVED` / `CLEAN`): check with `gh pr view 4215 -R mrdynamo/home-ops --json reviewDecision,mergeStateStatus`.

**2c.** Wait for the rollout:
```sh
rollout_wait 2.32.2  # cnpg-ext-upgrade 2c
```
**Expect:** both instances list `timescaledb-bridge:2.32.2@…`, then `OK    rollout complete`.
**STOP if:** it prints `STOP` (go to guide §7, before the `ALTER`).

Image build sources live in `home-operations/containers`:
`apps/timescaledb-bridge/` (core `timescaledb`, needs a bridge) and
`apps/timescaledb-toolkit/` (`timescaledb_toolkit`, no bridge needed).
This repo (home-ops) only references the built image digest in the CNPG
`Cluster` manifest's `spec.postgresql.extensions[]` list.

## Why this is dangerous if done carelessly

`timescaledb` is loaded via `shared_preload_libraries`. On **every** new
backend connection (not just calls to its functions), Postgres compares:
- the version string **compiled into** the `.so` file, against
- `pg_extension.extversion`, and (for timescaledb specifically) also against
- `_timescaledb_catalog.metadata` (`key = 'timescaledb_version'`).

Any mismatch between these three FATALs the connection immediately — this
breaks every client, app, and the CNPG metrics collector at once, before any
query runs. `timescaledb_toolkit` is NOT in `shared_preload_libraries`, so a
mismatch there only breaks sessions that call its functions, not all
connections — lower blast radius, same discipline still applies.

## Step 0 — gather facts, don't assume

Never guess versions or upgrade paths. Verify all of this first, read-only:

```bash
# Identify the actual primary (writes will fail on a replica)
kubectl cnpg status postgres -n database
# or: kubectl get pods -n database -l cnpg.io/cluster=postgres,cnpg.io/instanceRole=primary

# Current installed extension versions
kubectl exec -n database <primary-pod> -c postgres -- psql -U postgres -d <db> -c \
  "SELECT extname, extversion FROM pg_extension WHERE extname LIKE 'timescaledb%';"

# For core timescaledb only — a SECOND version record that must also match
kubectl exec -n database <primary-pod> -c postgres -- psql -U postgres -d <db> -c \
  "SELECT key, value FROM _timescaledb_catalog.metadata WHERE key = 'timescaledb_version';"
```

Then confirm a real upgrade path exists **before** building anything:
- Core timescaledb: check `sql/updates/` in the target tag's GitHub tree for a
  chain of `<from>--<to>.sql` files connecting your current version to target.
  `https://api.github.com/repos/timescale/timescaledb/contents/sql/updates?ref=<TARGET_TAG>`
- Toolkit: fetch `extension/timescaledb_toolkit.control` at the target tag and
  check the `upgradeable_from` field lists your current version.
  `https://raw.githubusercontent.com/timescale/timescaledb-toolkit/<TARGET_TAG>/extension/timescaledb_toolkit.control`

**Known upstream gotcha**: a TimescaleDB git tag's `version.config` does not
always match the tag name — e.g. tag `2.27.0` embeds `version = 2.27.0-dev`.
If you land on a `-dev`-suffixed version, there is no upgrade script starting
from that exact string upstream, and you must relabel both `pg_extension` and
`_timescaledb_catalog.metadata` to the clean version before upgrading further
(see Recovery section below). Toolkit's version comes cleanly from
`Cargo.toml` and does not have this quirk.

## Step 1 — build the image (containers repo)

### Core timescaledb (bridge pattern required)

`apps/timescaledb-bridge/docker-bake.hcl` variables:
- `VERSION` — target version to upgrade TO.
- `OLD_VERSION` — must equal the **exact current `extversion`**, not
  necessarily the raw git tag (see the `-dev` gotcha above).
- `RUNTIME_IMAGE` — must match the CNPG cluster's postgres image exactly
  (same tag+digest as `spec.imageName` in the `Cluster` manifest).
- `PG_DEV_PKG_VERSION` — must match the PGDG `postgresql-server-dev-<major>`
  package version available for that exact runtime minor version.

The Dockerfile builds **both** the new (`VERSION`) and old (`OLD_VERSION`)
loaders from source (never from a pre-built image) — this guarantees the
compiled-in version string matches the label exactly, and both the main
`timescaledb-<version>.so` and the separate `timescaledb-tsl-<version>.so`
(community-licensed functions, a distinct file) are captured.

```bash
cd apps/timescaledb-bridge
docker buildx bake --push image
```

### Toolkit (no bridge, simpler)

`apps/timescaledb-toolkit/docker-bake.hcl`: bump `VERSION`, keep `PG_IMAGE`
and `PG_DEV_PKG_VERSION` matching the CNPG runtime's exact minor version.

```bash
cd apps/timescaledb-toolkit
docker buildx bake --push image
```

Optional pre-flight verification (no cluster access needed) before pushing to
production — inspect what the build actually produced:
```bash
docker buildx bake --load image-local
CID=$(docker create <app>:<version>)
docker cp "$CID:/lib" /tmp/check-lib   # or /share/extension
docker rm "$CID"
ls /tmp/check-lib
```

## Step 2 — deploy (home-ops repo)

Update the extension's `image.reference` (with digest) in the CNPG `Cluster`
manifest under `kubernetes/apps/database/cloudnative-pg/cluster/`, commit,
let Flux reconcile, then confirm health before touching SQL:

```bash
kubectl get pods -n database -l cnpg.io/cluster=postgres -w
```

## Step 3 — run the upgrade (one command at a time, primary only)

Rules that prevent outages:
- Always target the **primary** pod explicitly (`kubectl cnpg status` to
  confirm which one) — writes to a replica fail with
  `cannot execute UPDATE in a read-only transaction`, and CNPG can fail over
  between sessions.
- Never go through pgBouncer/pooler for these commands.
- `ALTER EXTENSION ... UPDATE;` must be the **only** statement in its psql
  invocation — a fresh session, first command, nothing else run before it
  (not even a `SELECT`). Combining commands or reusing a session that already
  touched the extension causes:
  `ERROR: extension "..." cannot be updated after the old version has already been loaded`
- Each step below is its own separate `kubectl exec`/`psql -c` invocation —
  never combine into one `-c "...; ...;"` string, never paste multiple
  statements into one interactive `psql` session.

```bash
# Verify (read-only)
kubectl exec -n database <primary-pod> -c postgres -- psql -U postgres -d <db> -c \
  "SELECT extname, extversion FROM pg_extension WHERE extname='<ext>';"

# Run the upgrade — first and only statement in this session
kubectl exec -n database <primary-pod> -c postgres -- psql -U postgres -d <db> -c \
  "ALTER EXTENSION <ext> UPDATE;"

# Verify
kubectl exec -n database <primary-pod> -c postgres -- psql -U postgres -d <db> -c \
  "SELECT extversion FROM pg_extension WHERE extname='<ext>';"
```

## Recovery: relabeling a `-dev`-tagged version (core timescaledb only)

Only needed if you land on a `2.x.y-dev`-style installed version with no
upstream upgrade script. Do this only when connections are healthy (a
matching `.so` must already be on disk for the label you're about to set —
verify the built image contains it before relabeling, or every connection
will FATAL immediately):

```bash
# 1. Relabel the SQL-level catalog
kubectl exec -n database <primary-pod> -c postgres -- psql -U postgres -d <db> -c \
  "UPDATE pg_extension SET extversion = '<clean-version>' WHERE extname = 'timescaledb';"

# 2. Relabel TimescaleDB's own internal metadata table (separate check!)
kubectl exec -n database <primary-pod> -c postgres -- psql -U postgres -d <db> -c \
  "UPDATE _timescaledb_catalog.metadata SET value = '<clean-version>' WHERE key = 'timescaledb_version';"

# 3. Now the standard upgrade path applies (Step 3 above)
```

If you rebuild the old-loader from source, patch its `version.config` in the
Dockerfile (`sed -i "s/^version[[:space:]]*=.*/version = ${OLD_VERSION}/" version.config`
before `./bootstrap`) so the compiled binary's internal string matches the
label you intend to set — never just rename/copy `.so` bytes to a new
filename, the internal compiled-in version string is checked independently
of the filename and will still FATAL on mismatch.

## Post-upgrade

- Confirm application connectivity, not just `extversion`.
- Retire the bridge image reference once the final version is confirmed
  stable (or keep reusing the same bridge image going forward if that's your
  practice — it already contains the correct final-version files).
