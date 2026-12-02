#!/bin/bash
# Runs the shared tools/automation/generate-api.sh for this app; fix behavior there, not here.
app="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
MACAPP_ROOT="$app" exec "$app/../tools/automation/generate-api.sh" "$@"
