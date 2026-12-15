#!/bin/sh
# Copies the golden bridge fixtures from the extension repo (docs/fixtures) to tests/fixtures/bridge.
# Usage: scripts/sync-bridge-fixtures.sh [path to screenshot-note-chrome-extension]
# A relative path is resolved from the current directory; the copy always lands in this repo.
set -eu
source="$(cd "${1:-../screenshot-note-chrome-extension}/docs/fixtures" && pwd)"
target="$(cd "$(dirname "$0")/.." && pwd)/tests/fixtures/bridge"
[ -f "$source/contract.json" ] || { echo "no fixtures in $source" >&2; exit 1; }
mkdir -p "$target"
# Fixtures removed in the extension disappear here too.
rm -f "$target"/*.json
cp "$source"/*.json "$target"/
echo "copied $(ls "$source"/*.json | wc -l | tr -d ' ') fixtures from $source"
