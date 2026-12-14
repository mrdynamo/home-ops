#!/usr/bin/env bash
# Edit Blocky's private config (1Password Document "blocky", file private.yaml)
# in your editor, then upload it and make External Secrets pick it up.
#
#   scripts/blocky-private-edit.sh                       # edit in VS Code, validate, upload, force-sync
#   BLOCKY_EDITOR=nano scripts/blocky-private-edit.sh    # any other editor
#
# The file never touches the repo: it lives in a private temp dir that is removed on exit.
# (private: dns-blocky-migration.md D3.2)
set -euo pipefail

VAULT="${VAULT:-kubernetes-connect}"
ITEM="${ITEM:-blocky}"
FILE_NAME="private.yaml"
# VS Code when available (--wait blocks until the tab is closed); otherwise $VISUAL/$EDITOR.
# Not $EDITOR first: shells often set it to a terminal editor for git and the like.
if [[ -n "${BLOCKY_EDITOR:-}" ]]; then
	EDITOR_CMD="$BLOCKY_EDITOR"
elif command -v code >/dev/null; then
	EDITOR_CMD="code --wait"
else
	EDITOR_CMD="${VISUAL:-${EDITOR:-vi}}"
fi

for cmd in op python3; do
	command -v "$cmd" >/dev/null || { echo "missing: $cmd" >&2; exit 1; }
done

dir=$(mktemp -d)
chmod 700 "$dir"
trap 'rm -rf "$dir"' EXIT
file="$dir/$FILE_NAME"

op document get "$ITEM" --vault "$VAULT" --out-file "$file" --force >/dev/null
cp "$file" "$dir/original"

while true; do
	[[ "$EDITOR_CMD" == code* ]] && echo "Opened in VS Code; close the tab to continue."
	# shellcheck disable=SC2086 # EDITOR_CMD may carry flags (code --wait)
	$EDITOR_CMD "$file"
	if python3 -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1]))' "$file"; then
		break
	fi
	read -r -p "Invalid YAML. Edit again? [Y/n] " answer
	[[ "${answer:-y}" =~ ^[Nn] ]] && { echo "Aborted, nothing uploaded."; exit 1; }
done

if cmp -s "$file" "$dir/original"; then
	echo "No changes."
	exit 0
fi

diff -u --label before --label after "$dir/original" "$file" || true
read -r -p "Upload to 1Password ($VAULT/$ITEM)? [y/N] " answer
[[ "${answer:-n}" =~ ^[Yy] ]] || { echo "Aborted, nothing uploaded."; exit 1; }

op document edit "$ITEM" "$file" --vault "$VAULT" --file-name "$FILE_NAME" >/dev/null
echo "Uploaded."

if ! command -v kubectl >/dev/null; then
	echo "kubectl not found; External Secrets picks up the change within its 1h refresh."
elif kubectl -n network get externalsecret blocky >/dev/null 2>&1; then
	kubectl -n network annotate externalsecret blocky force-sync="$(date +%s)" --overwrite >/dev/null
	echo "External Secrets re-sync requested; Reloader restarts Blocky once the Secret changes."
else
	echo "ExternalSecret network/blocky not deployed yet; it reads this file when it is created."
fi
