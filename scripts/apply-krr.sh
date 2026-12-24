#!/usr/bin/env bash
set -euo pipefail

# Runs the embedded Python script in an isolated, temporary virtualenv so it
# doesn't modify or rely on the repo's or system's persistent python
# environments. This mirrors generate-paperless-asns.sh behavior.

TMPDIR=$(mktemp -d)
cleanup() {
  rm -rf "$TMPDIR"
}
trap cleanup EXIT

# If the user requests fetching krr.json from the 'krr' PVC in the observability
# namespace, either pass `--from-pvc`/`--krr-from-pvc` or set
# `--krr-json pvc://<claimName>`. If `--krr-json` is omitted entirely we
# will NOT fetch automatically (explicit flag is safer).
FETCH_KRR=0
KRR_PVC_NAME="krr"
KRR_PVC_NS="observability"
LOCAL_KRR=""

# Build a new argv array while detecting special flags/values
NEW_ARGS=()
while [ "$#" -gt 0 ]; do
	case "$1" in
		--from-pvc|--krr-from-pvc)
			FETCH_KRR=1
			shift
			;;
		--krr-json)
			if [ -z "${2:-}" ]; then
				echo "ERROR: --krr-json requires a value" >&2
				exit 2
			fi
			if [ "${2#pvc://}" != "$2" ]; then
				# value like pvc://claimName
				FETCH_KRR=1
				KRR_PVC_NAME="${2#pvc://}"
				shift 2
			elif [ "${2}" = "pvc" ]; then
				FETCH_KRR=1
				shift 2
			else
				NEW_ARGS+=("--krr-json" "$2")
				shift 2
			fi
			;;
		*)
			NEW_ARGS+=("$1")
			shift
			;;
	esac
done

if [ "$FETCH_KRR" -eq 1 ]; then
	if ! command -v kubectl >/dev/null 2>&1; then
		echo "ERROR: kubectl not found in PATH; cannot fetch krr.json from PVC" >&2
		exit 2
	fi
	# If a k8s CronJob named 'krr' exists, trigger it as a one-off Job so it
	# writes the latest /data/krr.json into the PVC before we copy it out.
	if kubectl get cronjob krr -n "$KRR_PVC_NS" >/dev/null 2>&1; then
		JOB_TS=$(date -u +%Y%m%d%H%M%S)
		JOB_NAME="krr-manual-${JOB_TS}"
		echo "Triggering cronjob krr as job/${JOB_NAME} in namespace ${KRR_PVC_NS}..."
		if ! kubectl create job --from=cronjob/krr "${JOB_NAME}" -n "$KRR_PVC_NS" >/dev/null 2>&1; then
			echo "ERROR: failed to create job from cronjob/krr" >&2
			exit 2
		fi

		# wait for completion (5 minute timeout)
		if ! kubectl wait --for=condition=complete job/"${JOB_NAME}" -n "$KRR_PVC_NS" --timeout=300s >/dev/null 2>&1; then
			echo "ERROR: job ${JOB_NAME} did not complete within timeout" >&2
			kubectl get pods -n "$KRR_PVC_NS" -l job-name="${JOB_NAME}" -o name | xargs -r -n1 kubectl logs -n "$KRR_PVC_NS" || true
			kubectl delete job "${JOB_NAME}" -n "$KRR_PVC_NS" --ignore-not-found >/dev/null 2>&1 || true
			exit 2
		fi

		echo "Job ${JOB_NAME} completed; cleaning up job resource..."
		kubectl delete job "${JOB_NAME}" -n "$KRR_PVC_NS" --ignore-not-found >/dev/null 2>&1 || true
	fi

POD_MANIFEST="$TMPDIR/pod-krr-fetch.yaml"
cat > "$POD_MANIFEST" <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: krr-fetch
  namespace: ${KRR_PVC_NS}
spec:
  restartPolicy: Never
  containers:
  - name: krr
    image: alpine:latest
    command: ["sh", "-c", "sleep 3600"]
    volumeMounts:
    - name: krr
      mountPath: /data
  volumes:
  - name: krr
    persistentVolumeClaim:
      claimName: ${KRR_PVC_NAME}
YAML

	# A krr-fetch pod left over from an earlier interrupted/failed run will have
	# exited after its sleep (phase Succeeded) and can never become Ready again;
	# `kubectl apply` would just report "configured" and the wait would time out.
	# Always start from a fresh pod.
	kubectl delete pod krr-fetch -n "$KRR_PVC_NS" --ignore-not-found --wait=true >/dev/null 2>&1 || true

	# Delete the pod on any exit from here on (including failures and Ctrl-C),
	# so a failed run doesn't leave a stale pod behind.
	cleanup() {
		rm -rf "$TMPDIR"
		kubectl delete pod krr-fetch -n "$KRR_PVC_NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
	}

	kubectl apply -f "$POD_MANIFEST"
	# The RWO Longhorn volume has to detach from the KRR job's node and attach
	# to this pod's node, which can take well over 30s.
	if ! kubectl wait --for=condition=Ready pod/krr-fetch -n "$KRR_PVC_NS" --timeout=180s; then
		echo "ERROR: pod krr-fetch did not become Ready" >&2
		kubectl get events -n "$KRR_PVC_NS" --field-selector involvedObject.name=krr-fetch --sort-by=.lastTimestamp >&2 || true
		exit 2
	fi

	LOCAL_KRR="$TMPDIR/krr.json"
	if ! kubectl cp "${KRR_PVC_NS}/krr-fetch:/data/krr.json" "$LOCAL_KRR" >/dev/null 2>&1; then
		echo "ERROR: failed to copy /data/krr.json from PVC ${KRR_PVC_NAME} in namespace ${KRR_PVC_NS}" >&2
		exit 2
	fi

	NEW_ARGS+=("--krr-json" "$LOCAL_KRR")
fi

# Replace positional params with the rebuilt args
set -- "${NEW_ARGS[@]:-}"

PYTHON_BIN=$(command -v python3 || command -v python) || {
  echo "python3 or python not found in PATH" >&2
  exit 1
}

"$PYTHON_BIN" -m venv "$TMPDIR/venv"
. "$TMPDIR/venv/bin/activate"

pip install --upgrade pip setuptools wheel

# Install ruamel.yaml which the script requires
pip install ruamel.yaml

# Run the embedded Python script using the venv's Python. Pass through args.
python - "$@" <<'PYCODE'
from __future__ import annotations

import argparse
import json
import math
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from ruamel.yaml import YAML
from ruamel.yaml.comments import CommentedMap


# -----------------------------
# Data types
# -----------------------------

@dataclass(frozen=True)
class HrRef:
	namespace: str
	name: str


@dataclass(frozen=True)
class TargetKey:
	hr: HrRef
	controller: str
	container: str


@dataclass
class RecommendedResources:
	req_cpu_cores: Optional[float] = None
	req_mem_bytes: Optional[float] = None
	lim_cpu_cores: Optional[float] = None
	lim_mem_bytes: Optional[float] = None


@dataclass
class HrDocLoc:
	path: Path
	doc_index: int
	doc: CommentedMap


# -----------------------------
# Git helpers
# -----------------------------

def _run(cmd: List[str], *, cwd: Path, check: bool = True) -> subprocess.CompletedProcess:
	return subprocess.run(
		cmd,
		cwd=str(cwd),
		check=check,
		stdout=subprocess.PIPE,
		stderr=subprocess.PIPE,
		text=True,
	)


def _git_root(repo: Path) -> Path:
	p = _run(["git", "-C", str(repo), "rev-parse", "--show-toplevel"], cwd=repo)
	return Path(p.stdout.strip())


def _git_ls_yaml_files(repo_root: Path) -> List[Path]:
	p = _run(
		["git", "-C", str(repo_root), "ls-files", "-z", "--", "*.yml", "*.yaml"],
		cwd=repo_root,
	)
	parts = [x for x in p.stdout.split("\0") if x]
	return [repo_root / x for x in parts]


# -----------------------------
# YAML helpers
# -----------------------------

def _mk_yaml(explicit_start: bool) -> YAML:
	yaml = YAML(typ="rt")
	yaml.preserve_quotes = True
	yaml.width = 4096
	yaml.explicit_start = explicit_start
	# keep mapping indentation sane; ruamel will still mostly preserve what exists
	yaml.indent(mapping=2, sequence=4, offset=2)
	return yaml


def _read_all_yaml_docs(path: Path) -> Tuple[str, List[Any], YAML]:
	raw = path.read_text(encoding="utf-8")
	explicit_start = raw.lstrip().startswith("---")
	yaml = _mk_yaml(explicit_start=explicit_start)
	docs = list(yaml.load_all(raw))
	return raw, docs, yaml


def _dump_all_yaml_docs(yaml: YAML, docs: List[Any]) -> str:
	from io import StringIO

	buf = StringIO()
	yaml.dump_all(docs, buf)
	return buf.getvalue()


def _insert_if_missing(m: CommentedMap, key: str, value: Any, *, after_keys: List[str]) -> None:
	if key in m:
		return
	insert_at = len(m)
	for ak in after_keys:
		if ak in m:
			insert_at = list(m.keys()).index(ak) + 1
	m.insert(insert_at, key, value)


# -----------------------------
# KRR parsing
# -----------------------------

def _safe_float(v: Any) -> Optional[float]:
	if v is None:
		return None
	if isinstance(v, str):
		s = v.strip()
		if s in ("", "?"):
			return None
		try:
			return float(s)
		except ValueError:
			return None
	try:
		return float(v)
	except (TypeError, ValueError):
		return None


def _extract_rec(scan: Dict[str, Any]) -> RecommendedResources:
	"""
	KRR structure we try to support:
	- scan["recommended"]["requests"]["cpu"]["value"]
	- scan["recommended"]["requests"]["memory"]["value"]
	- scan["recommended"]["limits"]["cpu"]["value"]
	- scan["recommended"]["limits"]["memory"]["value"]

	Also handles value == "?" safely.
	"""
	rec = scan.get("recommended") or {}
	out = RecommendedResources()

	def _num(section: str, resource: str) -> Optional[float]:
		if not isinstance(rec, dict):
			return None
		sec = rec.get(section)
		if not isinstance(sec, dict):
			return None
		res = sec.get(resource)
		if not isinstance(res, dict):
			return None
		return _safe_float(res.get("value"))

	out.req_cpu_cores = _num("requests", "cpu")
	out.req_mem_bytes = _num("requests", "memory")
	out.lim_cpu_cores = _num("limits", "cpu")
	out.lim_mem_bytes = _num("limits", "memory")
	return out


def _merge_max(a: Optional[float], b: Optional[float]) -> Optional[float]:
	if a is None:
		return b
	if b is None:
		return a
	return max(a, b)


def _aggregate_krr(
	json_path: Path, *, min_severity: str
) -> Tuple[Dict[TargetKey, RecommendedResources], List[Tuple[str, Optional[HrRef]]]]:
	"""
	Returns a tuple of:
	  - map: (HR ns/name, controller, container) -> max(recommended resources)
	  - skipped_entries: list of (severity, HrRef|None) for scans dropped by severity filter
	    HrRef is None when the scan lacks Flux labels (can never match a HR).

	We rely on Flux labels:
	- helm.toolkit.fluxcd.io/name
	- helm.toolkit.fluxcd.io/namespace

	And try to map controller using:
	- app.kubernetes.io/controller
	- app.kubernetes.io/name
	- app.kubernetes.io/instance
	- fallback to object.name
	"""
	data = json.loads(json_path.read_text(encoding="utf-8"))
	scans = data.get("scans") or []
	out: Dict[TargetKey, RecommendedResources] = {}
	skipped_entries: List[Tuple[str, Optional[HrRef]]] = []

	severity_rank = {
		"UNKNOWN": -1,
		"OK": 0,
		"GOOD": 0,
		"WARNING": 1,
		"CRITICAL": 2,
	}
	min_rank = severity_rank.get(min_severity.upper(), 1)

	for scan in scans:
		if not isinstance(scan, dict):
			continue
		sev = str(scan.get("severity") or "UNKNOWN").upper()
		if severity_rank.get(sev, -1) < min_rank:
			obj = scan.get("object") or {}
			labels = obj.get("labels") or {}
			hr_name = labels.get("helm.toolkit.fluxcd.io/name") if isinstance(labels, dict) else None
			hr_ns = labels.get("helm.toolkit.fluxcd.io/namespace") if isinstance(labels, dict) else None
			hr_ref = HrRef(namespace=str(hr_ns), name=str(hr_name)) if hr_name and hr_ns else None
			skipped_entries.append((sev, hr_ref))
			continue

		obj = scan.get("object") or {}
		labels = obj.get("labels") or {}
		if not isinstance(labels, dict):
			labels = {}

		hr_name = labels.get("helm.toolkit.fluxcd.io/name")
		hr_ns = labels.get("helm.toolkit.fluxcd.io/namespace")
		if not hr_name or not hr_ns:
			continue

		controller = (
			labels.get("app.kubernetes.io/controller")
			or labels.get("app.kubernetes.io/name")
			or labels.get("app.kubernetes.io/instance")
			or obj.get("name")
			or ""
		)
		controller = str(controller)

		# container name is usually scan["container"]; sometimes it may exist under object
		container = scan.get("container") or obj.get("container") or ""
		container = str(container)

		if not controller or not container:
			continue

		rec = _extract_rec(scan)

		# skip entirely empty recs (all unknown)
		if (
			rec.req_cpu_cores is None
			and rec.req_mem_bytes is None
			and rec.lim_cpu_cores is None
			and rec.lim_mem_bytes is None
		):
			continue

		key = TargetKey(hr=HrRef(namespace=str(hr_ns), name=str(hr_name)), controller=controller, container=container)

		prev = out.get(key)
		if prev is None:
			out[key] = rec
		else:
			prev.req_cpu_cores = _merge_max(prev.req_cpu_cores, rec.req_cpu_cores)
			prev.req_mem_bytes = _merge_max(prev.req_mem_bytes, rec.req_mem_bytes)
			prev.lim_cpu_cores = _merge_max(prev.lim_cpu_cores, rec.lim_cpu_cores)
			prev.lim_mem_bytes = _merge_max(prev.lim_mem_bytes, rec.lim_mem_bytes)

	return out, skipped_entries


# -----------------------------
# HelmRelease matching
# -----------------------------

def _is_helmrelease(doc: Any) -> bool:
	if not isinstance(doc, dict):
		return False
	if str(doc.get("kind", "")) != "HelmRelease":
		return False
	api = str(doc.get("apiVersion", ""))
	return api.startswith("helm.toolkit.fluxcd.io/")


def _hr_ref_from_doc(doc: Dict[str, Any]) -> HrRef:
	meta = doc.get("metadata") or {}
	name = str(meta.get("name") or "")
	ns = str(meta.get("namespace") or "")
	if not ns:
		ns = "default"
	return HrRef(namespace=ns, name=name)


def _infer_namespace_from_path(repo_root: Path, file_path: Path) -> Optional[str]:
	"""
	Heuristics for common homelab repo layouts:
	- .../apps/<namespace>/<app>/...
	- .../namespaces/<namespace>/...
	"""
	try:
		rel = file_path.relative_to(repo_root)
	except Exception:
		rel = file_path

	parts = list(rel.parts)
	for i, p in enumerate(parts):
		if p == "apps" and i + 1 < len(parts):
			ns = parts[i + 1]
			if ns and ns not in ("base", "common", "_templates", "templates"):
				return ns
		if p in ("namespace", "namespaces") and i + 1 < len(parts):
			ns = parts[i + 1]
			if ns:
				return ns
	return None





def _is_app_template_hr(doc: Dict[str, Any], *, chart_name: str, chartref_kind: str, ocirepo_index: Optional[Dict[str, List[str]]] = None) -> bool:
	"""
	Determine if a HelmRelease doc uses the given app-template chart.
	If the HelmRelease references an OCIRepository by name (common pattern where
	each app has its own OCIRepository resource named after the app), we consult
	`ocirepo_index` to see whether that OCIRepository points to an upstream
	`app-template` chart URL.
	"""
	spec = doc.get("spec") or {}

	# chartRef style (your repo): spec.chartRef.kind/name
	chart_ref = spec.get("chartRef") or {}
	if isinstance(chart_ref, dict):
		cr_kind = str(chart_ref.get("kind") or "")
		cr_name = str(chart_ref.get("name") or "")
		if cr_kind == chartref_kind and cr_name == chart_name:
			return True
		# If the chartRef references an OCIRepository named after the app, try
		# to resolve that repo's URL and see if it points to the app-template
		if cr_kind == chartref_kind and ocirepo_index is not None and cr_name:
			urls = ocirepo_index.get(cr_name) or []
			for u in urls:
				if isinstance(u, str) and chart_name in u:
					return True

	chart = spec.get("chart") or {}
	if isinstance(chart, dict):
		chart_spec = chart.get("spec") or {}
		if isinstance(chart_spec, dict):
			# Inline OCIRepository chart template (helm-controller >= v1.7.0):
			# spec.chart.kind: OCIRepository, spec.chart.spec.url
			if str(chart.get("kind") or "") == "OCIRepository":
				url = chart_spec.get("url")
				if isinstance(url, str) and url.rstrip("/").rsplit("/", 1)[-1] == chart_name:
					return True
			# HelmChart template style: spec.chart.spec.chart
			ch = str(chart_spec.get("chart") or "")
			if ch == chart_name:
				return True

	return False


# -----------------------------
# app-template patching
# -----------------------------

def _cpu_qty(cores: float) -> str:
	# cores -> millicores, round up to avoid undersizing
	m = int(math.ceil(cores * 1000.0))
	if m <= 0:
		m = 1
	if m % 1000 == 0:
		return str(m // 1000)
	return f"{m}m"


def _mem_qty(bytes_val: float) -> str:
	# bytes -> Mi, round up. Use Gi if divisible by 1024Mi.
	mib = int(math.ceil(bytes_val / (1024.0 * 1024.0)))
	if mib <= 0:
		mib = 1
	if mib % 1024 == 0:
		return f"{mib // 1024}Gi"
	return f"{mib}Mi"


def _find_key_by_str(m: CommentedMap, wanted: str) -> Optional[Any]:
	for k in m.keys():
		if str(k) == wanted:
			return k
	return None


def _norm_name(s: str) -> str:
	# Normalize common naming differences (case and '_' vs '-')
	return str(s).strip().lower().replace("_", "-")


def _pick_controller_key(controllers: CommentedMap, wanted: str, hr_name: str) -> Optional[Any]:
	k = _find_key_by_str(controllers, wanted)
	if k is not None:
		return k

	# Prefer normalized exact match first (case and '_' vs '-').
	nw = _norm_name(wanted)
	norm_to_keys: Dict[str, List[Any]] = {}
	for key in controllers.keys():
		norm_to_keys.setdefault(_norm_name(str(key)), []).append(key)

	exact_norm = norm_to_keys.get(nw) or []
	if len(exact_norm) == 1:
		return exact_norm[0]

	# Support names like "<workload>-<controller>" when KRR/controller labels
	# include prefixes but Helm values use short controller keys.
	if nw:
		suffix_matches: List[Any] = []
		for key in controllers.keys():
			nk = _norm_name(str(key))
			if nk and nw.endswith(f"-{nk}"):
				suffix_matches.append(key)
		if len(suffix_matches) == 1:
			return suffix_matches[0]

	# If controller label equals HR name and there is exactly one explicit
	# non-empty controller key, use it.
	if nw and nw == _norm_name(hr_name):
		non_empty_keys = [k for k in controllers.keys() if str(k).strip()]
		if len(non_empty_keys) == 1:
			return non_empty_keys[0]

	# Only allow single-controller fallback. For multi-controller charts,
	# forcing "main"/HR-name fallback can patch the wrong controller.
	if len(controllers.keys()) == 1:
		return next(iter(controllers.keys()))
	return None


def _pick_container_key(containers: CommentedMap, wanted: str) -> Optional[Any]:
	k = _find_key_by_str(containers, wanted)
	if k is not None:
		return k

	# Try normalized key matching and common KRR naming variants like
	# "<workload>-<container>" (for example: "dispatcharr-celery" -> "celery").
	nw = _norm_name(wanted)
	norm_to_keys: Dict[str, List[Any]] = {}
	for key in containers.keys():
		norm_to_keys.setdefault(_norm_name(str(key)), []).append(key)

	exact_norm = norm_to_keys.get(nw) or []
	if len(exact_norm) == 1:
		return exact_norm[0]

	if nw:
		suffix_matches: List[Any] = []
		for key in containers.keys():
			nk = _norm_name(str(key))
			if nk and nw.endswith(f"-{nk}"):
				suffix_matches.append(key)
		if len(suffix_matches) == 1:
			return suffix_matches[0]

	# Only allow single-container fallback. For multi-container controllers,
	# fallback-to-app/main is unsafe and can patch the wrong container.
	if len(containers.keys()) == 1:
		return next(iter(containers.keys()))
	return None


def _apply_to_hr_doc(
	doc: CommentedMap,
	*,
	target: TargetKey,
	rec: RecommendedResources,
	only_missing: bool,
) -> Tuple[str, List[str]]:
	"""Returns (status, notes) where status is 'changed', 'ok', or 'skip'."""
	changed = False
	notes: List[str] = []

	spec = doc.get("spec")
	if not isinstance(spec, CommentedMap):
		spec = CommentedMap()
		doc["spec"] = spec
		changed = True

	values = spec.get("values")
	if not isinstance(values, CommentedMap):
		values = CommentedMap()
		spec["values"] = values
		changed = True

	controllers = values.get("controllers")
	if not isinstance(controllers, CommentedMap):
		controllers = CommentedMap()
		values["controllers"] = controllers
		changed = True

	ctrl_key = _pick_controller_key(controllers, target.controller, target.hr.name)
	if ctrl_key is None:
		notes.append(f"SKIP: controller {target.controller!r} not found (controllers: {[str(k) for k in controllers.keys()]})")
		return "skip", notes
	if str(ctrl_key) != target.controller:
		notes.append(f"NOTE: mapped controller {target.controller!r} -> {str(ctrl_key)!r}")

	ctrl_def = controllers.get(ctrl_key)
	if not isinstance(ctrl_def, CommentedMap):
		ctrl_def = CommentedMap()
		controllers[ctrl_key] = ctrl_def
		changed = True

	containers = ctrl_def.get("containers")
	if not isinstance(containers, CommentedMap):
		containers = CommentedMap()
		_insert_if_missing(ctrl_def, "containers", containers, after_keys=["pod", "cronjob", "statefulset", "deployment", "type"])
		changed = True

	ctr_key = _pick_container_key(containers, target.container)
	if ctr_key is None:
		notes.append(f"SKIP: container {target.container!r} not found (containers: {[str(k) for k in containers.keys()]})")
		return "skip", notes
	if str(ctr_key) != target.container:
		notes.append(f"NOTE: mapped container {target.container!r} -> {str(ctr_key)!r}")

	ctr_def = containers.get(ctr_key)
	if not isinstance(ctr_def, CommentedMap):
		ctr_def = CommentedMap()
		containers[ctr_key] = ctr_def
		changed = True

	resources = ctr_def.get("resources")
	if not isinstance(resources, CommentedMap):
		resources = CommentedMap()
		_insert_if_missing(ctr_def, "resources", resources, after_keys=["securityContext", "probes", "envFrom", "env", "args", "command", "image"])
		changed = True

	def _set(section: str, field: str, new_val: str) -> None:
		nonlocal changed
		sec = resources.get(section)
		if not isinstance(sec, CommentedMap):
			sec = CommentedMap()
			_insert_if_missing(resources, section, sec, after_keys=["requests" if section == "limits" else ""])
			changed = True

		old = sec.get(field)
		if only_missing and old is not None:
			notes.append(f"SKIP: {section}.{field} already set ({old!r})")
			return

		if old != new_val:
			sec[field] = new_val
			changed = True
			notes.append(f"{section}.{field}: {old!r} -> {new_val!r}")

	if rec.req_cpu_cores is not None:
		_set("requests", "cpu", _cpu_qty(rec.req_cpu_cores))
	if rec.req_mem_bytes is not None:
		_set("requests", "memory", _mem_qty(rec.req_mem_bytes))
	if rec.lim_cpu_cores is not None:
		_set("limits", "cpu", _cpu_qty(rec.lim_cpu_cores))
	if rec.lim_mem_bytes is not None:
		_set("limits", "memory", _mem_qty(rec.lim_mem_bytes))

	return ("changed" if changed else "ok"), notes


# -----------------------------
# Main
# -----------------------------

def main() -> int:
	ap = argparse.ArgumentParser(
		description="Apply KRR resource recommendations to Flux HelmReleases using bjw-s app-template (git-aware).",
	)
	ap.add_argument("--krr-json", required=True, type=Path, help="Path to krr.json (KRR output JSON).")
	ap.add_argument("--repo", default=".", type=Path, help="Path anywhere inside the git repo (default: .).")
	ap.add_argument("--chart-name", default="app-template", help="Chart name to match (default: app-template).")
	ap.add_argument("--chartref-kind", default="OCIRepository", help="chartRef.kind to match (default: OCIRepository).")
	ap.add_argument("--min-severity", default="WARNING", help="Min severity: OK/GOOD/WARNING/CRITICAL (default: WARNING).")
	ap.add_argument("--only-missing", action="store_true", help="Only set fields that are currently missing.")
	ap.add_argument("--no-name-fallback", action="store_true", help="Disable unique name-only matching fallback.")
	ap.add_argument("--exclude", action="append", default=[], help="HelmRelease names to exclude; repeatable or comma-separated.")
	ap.add_argument("--write", action="store_true", help="Write changes (default: dry-run).")
	ap.add_argument("--stage", action="store_true", help="git add changed files (implies --write).")
	ap.add_argument("--commit", action="store_true", help="git commit changed files (implies --stage).")
	ap.add_argument("--commit-message", default="chore: apply krr resource recommendations", help="Commit message.")
	args = ap.parse_args()

	# Normalize exclude list into a set of names (supports repeated flags and comma-separated values)
	exclude_names = set()
	for ex in args.exclude:
		for part in str(ex).split(","):
			name = part.strip()
			if name:
				exclude_names.add(name)

	if args.commit:
		args.stage = True
	if args.stage:
		args.write = True

	try:
		repo_root = _git_root(args.repo)
	except subprocess.CalledProcessError:
		print("ERROR: not inside a git repo (or git unavailable).", file=sys.stderr)
		return 2

	krr_map, skipped_entries = _aggregate_krr(args.krr_json, min_severity=args.min_severity)
	if not krr_map:
		print("No applicable KRR entries found (after severity filter, or missing Flux labels).", file=sys.stderr)
		return 2

	yaml_files = _git_ls_yaml_files(repo_root)
	if not yaml_files:
		print("No tracked YAML files found in repo.", file=sys.stderr)
		return 2

	# Build an index of OCIRepository resources by name -> list of URLs
	ocirepo_index: Dict[str, List[str]] = {}
	for fp in yaml_files:
		try:
			_, docs, _ = _read_all_yaml_docs(fp)
		except Exception:
			continue

		for doc in docs:
			if not isinstance(doc, dict):
				continue
			if str(doc.get("kind", "")) != "OCIRepository":
				continue
			api = str(doc.get("apiVersion", ""))
			if not api.startswith("source.toolkit.fluxcd.io/"):
				continue

			meta = doc.get("metadata") or {}
			name = str(meta.get("name") or "")
			if not name:
				continue
			ns = str(meta.get("namespace") or "")
			if not ns:
				guess = _infer_namespace_from_path(repo_root, fp)
				if guess:
					ns = guess
				else:
					ns = "default"

			spec = doc.get("spec") or {}
			url = spec.get("url") if isinstance(spec, dict) else None
			if isinstance(url, str):
				ocirepo_index.setdefault(name, []).append(url)

	# Index HelmReleases that match app-template
	hr_index: Dict[HrRef, List[HrDocLoc]] = {}
	hr_index_by_name: Dict[str, List[HrDocLoc]] = {}

	for fp in yaml_files:
		try:
			_, docs, _ = _read_all_yaml_docs(fp)
		except Exception:
			continue

		for i, doc in enumerate(docs):
			if not _is_helmrelease(doc):
				continue
			if not _is_app_template_hr(doc, chart_name=args.chart_name, chartref_kind=args.chartref_kind, ocirepo_index=ocirepo_index):
				continue

			ref = _hr_ref_from_doc(doc)
			if not ref.name:
				continue

			# If metadata.namespace missing, infer from path to avoid "default/" mismatches
			meta = doc.get("metadata") or {}
			if (not meta.get("namespace")) and ref.namespace == "default":
				guess = _infer_namespace_from_path(repo_root, fp)
				if guess:
					ref = HrRef(namespace=guess, name=ref.name)

			loc = HrDocLoc(path=fp, doc_index=i, doc=doc)
			hr_index.setdefault(ref, []).append(loc)
			hr_index_by_name.setdefault(ref.name, []).append(loc)

	if not hr_index:
		print("No app-template HelmReleases found in repo (matching chartRef/chart name).", file=sys.stderr)
		return 2

	# We'll lazily load/write files only if we touch them
	changed_files: Dict[Path, Tuple[str, List[Any], YAML]] = {}
	total_changed_targets = 0
	total_matched_targets = 0
	total_already_ok_targets = 0
	total_skipped_targets = 0
	unmatched: List[TargetKey] = []

	def _ensure_loaded(fp: Path) -> Tuple[str, List[Any], YAML]:
		if fp in changed_files:
			return changed_files[fp]
		raw, docs, yaml = _read_all_yaml_docs(fp)
		changed_files[fp] = (raw, docs, yaml)
		return raw, docs, yaml

	for target, rec in krr_map.items():
		# Skip targets that the user requested to exclude by name
		if target.hr.name in exclude_names:
			print(f"NOTE: excluded {target.hr.namespace}/{target.hr.name} per --exclude")
			continue
		locs = hr_index.get(target.hr)

		if not locs and not args.no_name_fallback:
			cands = hr_index_by_name.get(target.hr.name, [])
			if len(cands) == 1:
				locs = cands
				print(f"NOTE: matched {target.hr.namespace}/{target.hr.name} by name-only (manifest likely missing metadata.namespace).")
			else:
				locs = None

		if not locs:
			unmatched.append(target)
			continue

		total_matched_targets += 1
		for loc in locs:
			raw, docs, yaml = _ensure_loaded(loc.path)
			doc = docs[loc.doc_index]
			if not isinstance(doc, CommentedMap):
				continue

			status, notes = _apply_to_hr_doc(
				doc,
				target=target,
				rec=rec,
				only_missing=args.only_missing,
			)

			if notes:
				print(f"- {target.hr.namespace}/{target.hr.name} controller={target.controller} container={target.container} @ {loc.path.relative_to(repo_root)}")
				for n in notes:
					print(f"\t{n}")

			if status == "changed":
				total_changed_targets += 1
			elif status == "skip":
				total_skipped_targets += 1
			else:
				total_already_ok_targets += 1

	if unmatched:
		print("\nUnmatched KRR targets (no matching app-template HelmRelease found):", file=sys.stderr)
		for t in unmatched[:200]:
			print(f"\t- {t.hr.namespace}/{t.hr.name} controller={t.controller} container={t.container}", file=sys.stderr)
		if len(unmatched) > 200:
			print(f"\t… and {len(unmatched) - 200} more", file=sys.stderr)

	# Filter skipped entries to only those whose HR is known to the index
	# (i.e. is an app-template HR we can actually patch). Entries without
	# Flux labels can never match and belong in the HR-matching bucket instead.
	all_known_hr_names = set(hr_index_by_name.keys())
	skipped_by_severity: Dict[str, int] = {}
	for sev, hr_ref in skipped_entries:
		if hr_ref is None:
			continue
		if hr_ref in hr_index or hr_ref.name in all_known_hr_names:
			skipped_by_severity[sev] = skipped_by_severity.get(sev, 0) + 1

	# Pre-compute which files actually have content changes (diff against original
	# raw text) so the summary can report accurate file counts before writing.
	actually_changed: List[Path] = [
		fp for fp, (raw, docs, yaml) in changed_files.items()
		if _dump_all_yaml_docs(yaml, docs) != raw
	]

	# ---- Summary ----
	print(f"\nSummary")
	print(f"  Severity filter (min: {args.min_severity.upper()})")
	print(f"    Passed  : {len(krr_map)} target(s) at or above threshold")
	for sev_label in ("OK", "GOOD", "UNKNOWN"):
		count = skipped_by_severity.get(sev_label, 0)
		if count:
			print(f"    Skipped : {count} target(s) at severity {sev_label} → use --min-severity {sev_label} to include")
	print(f"  HelmRelease matching")
	print(f"    Matched : {total_matched_targets} target(s) to app-template HelmReleases")
	if unmatched:
		print(f"    No match: {len(unmatched)} target(s) (not app-template or missing Flux labels)")
	print(f"  Resource values")
	print(f"    Changed : {total_changed_targets} target(s) need updates across {len(actually_changed)} file(s)")
	if total_already_ok_targets:
		print(f"    Already : {total_already_ok_targets} target(s) already at recommended values")
	if total_skipped_targets:
		print(f"    Skipped : {total_skipped_targets} target(s) — controller/container key not found in HelmRelease values")


	if total_changed_targets == 0:
		print("\nNo changes needed.")
		return 0

	if not args.write:
		print(f"\nDRY-RUN: would update {len(actually_changed)} file(s), {total_changed_targets} target(s). Use --write to apply.")
		return 0

	for fp, (raw, docs, yaml) in changed_files.items():
		if fp not in set(actually_changed):
			continue
		new_txt = _dump_all_yaml_docs(yaml, docs)
		fp.write_text(new_txt, encoding="utf-8")

	print(f"\nWROTE: updated {len(actually_changed)} file(s).")

	if args.stage and actually_changed:
		rel_paths = [str(p.relative_to(repo_root)) for p in actually_changed]
		_run(["git", "-C", str(repo_root), "add", "--", *rel_paths], cwd=repo_root)
		print("STAGED: git add on changed files.")

	if args.commit and actually_changed:
		_run(["git", "-C", str(repo_root), "commit", "-m", args.commit_message], cwd=repo_root)
		print("COMMITTED.")

	return 0


if __name__ == "__main__":
	raise SystemExit(main())
PYCODE

