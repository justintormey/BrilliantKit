#!/usr/bin/env bash
# Checks that Sources/BrilliantKit/Resources/sdk-lua holds the SDK's Lua
# libraries byte for byte, at the commit named in its VENDORED.md.
# Usage: check.sh [path to a brilliant_sdk clone]   (clones one if not given)
set -euo pipefail
here="$(cd "$(dirname "$0")/../.." && pwd)"
vendored="$here/Sources/BrilliantKit/Resources/sdk-lua"
commit="$(grep -oE '[0-9a-f]{40}' "$vendored/VENDORED.md" | head -1)"
sdk="${1:-}"
if [ -z "$sdk" ]; then
    sdk="$(mktemp -d)/brilliant_sdk"
    git clone -q https://github.com/brilliantlabsAR/brilliant_sdk.git "$sdk"
fi
git -C "$sdk" -c advice.detachedHead=false checkout -q "$commit"
upstream="$sdk/python/packages/brilliant_msg/src/brilliant_msg/lua"
status=0
for file in "$upstream"/*.lua; do
    name="$(basename "$file")"
    if ! cmp -s "$file" "$vendored/$name"; then echo "differs or missing: $name"; status=1; fi
done
for file in "$vendored"/*.lua; do
    [ -e "$upstream/$(basename "$file")" ] || { echo "not upstream: $(basename "$file")"; status=1; }
done
cmp -s "$sdk/LICENSE" "$vendored/LICENSE" || { echo "LICENSE differs"; status=1; }
[ $status = 0 ] && echo "sdk-lua matches brilliant_sdk $commit"
exit $status
