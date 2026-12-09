#!/usr/bin/env bash
# Generates an app's API sources from its API/openapi.yaml (--write, the default), or checks that the committed ones
# are what the generators produce now (--check, the gate's `generated` step). Generated output is committed.
# One pinned package graph (Packages/AppAutomation) builds both generators, for every app.
#
#   scripts/generate-api.sh [--write|--check]     from an app folder (its wrapper), or
#   MACAPP_ROOT=<app> tools/automation/generate-api.sh
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=../lib/macapp.sh
source "$SCRIPT_DIR/../lib/macapp.sh"
macapp_resolve_root
export MACAPP_ROOT="$APP_ROOT"
cd "$APP_ROOT"
mode="${1:---write}"
[[ "$mode" == --write || "$mode" == --check ]] || { echo "usage: $0 [--write|--check]" >&2; exit 2; }
package="$MONOREPO_ROOT/Packages/AppAutomation"
generation() { python3 -c 'import json, sys; print(json.load(open("API/generation.json")).get(sys.argv[1]) or "")' "$1"; }
module="$(generation coreModule)"
http="$(generation http)"
# The spec has one fixed JSON form, so scripted edits (load, change, dump) touch only their own lines.
spec_before="$(cksum < API/openapi.yaml)"
python3 "$SCRIPT_DIR/format-openapi.py" "$mode"
swift build --package-path "$package" --product app-interface >&2
swift build --package-path "$package" --product swift-openapi-generator >&2
binary_dir="$(swift build --package-path "$package" --show-bin-path)"
output="$(mktemp -d)"
trap 'rm -rf "$output"' EXIT
types="$output/Sources/Shared/API/Generated"
openapi() { "$binary_dir/swift-openapi-generator" generate "$@" --access-modifier public >&2; }
# The spec says each operation's result and body fields and leaves out the HTTP wrapping every one would repeat
# (format-openapi.py). The Swift generator gets the document it needs for what is being built.
document="$output/openapi.json"
if [[ -n "$http" ]]; then
    # An HTTP server: the full document, with each operation's responses, envelope, and request body.
    python3 "$SCRIPT_DIR/format-openapi.py" --expand "$document"
    openapi "$document" --mode types --output-directory "$types"
    openapi "$document" --mode server --additional-import "$module" --output-directory "$output/Sources/HTTP/Generated"
else
    # No HTTP: only the schemas have a caller (APIData is Components.Schemas), so only they are generated, with no
    # envelope or body types. The generator has no option to skip files, so drop the empty rest of its fixed set
    # (APIProtocol in Types.swift, Types+Operations.swift, and the parameter, body, response, and header namespaces).
    python3 "$SCRIPT_DIR/format-openapi.py" --schemas "$document"
    openapi "$document" --mode types --output-directory "$types"
    find "$types" -type f ! -name 'Types+Components.swift' ! -name 'Types+Components+Schemas.swift' -delete
fi
"$binary_dir/app-interface" API/openapi.yaml "$output" "$module" ${http:+--http "$document"} >&2
rm -f "$document"
# An app's own generation step, when it has one (forwarding methods written from the operations).
if [[ -f scripts/generate-forwarding.py ]]; then python3 scripts/generate-forwarding.py "$output"; fi
changed="$output/changed-files"
python3 "$SCRIPT_DIR/generated-files.py" "$mode" "$output" "$changed"
# Run from an Agents chat, claim what this run rewrote, so the chat's ledger counts the generated lines (and the spec,
# when it was edited by script or reformatted here) as the chat's, without a separate `agents chat claim`. Only the
# files this run changed, so another chat's unclaimed lines elsewhere stay unknown. Best effort: a chat whose folder
# isn't this app, or an older agents CLI, leaves them unclaimed and says so.
if [[ "$mode" == --write && -n "${AGENTS_CHAT_ID:-}" ]] && command -v agents >/dev/null 2>&1; then
    [[ "$(cksum < API/openapi.yaml)" == "$spec_before" ]] || echo "API/openapi.yaml" >> "$changed"
    if [[ -s "$changed" ]]; then
        claim=()
        while IFS= read -r file; do claim+=("$APP_ROOT/$file"); done < "$changed"
        if agents chat claim "$AGENTS_CHAT_ID" "${claim[@]}" >/dev/null 2>&1; then
            echo "Claimed ${#claim[@]} changed file(s) for chat $AGENTS_CHAT_ID." >&2
        else
            echo "Couldn't claim the changed files for chat $AGENTS_CHAT_ID; run agents chat claim on them." >&2
        fi
    fi
fi
