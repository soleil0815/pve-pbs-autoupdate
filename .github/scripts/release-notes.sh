#!/bin/sh
# Prints the version of the tool, or with "notes" its section of CHANGELOG.md.
# Run from the root of the repository. Used by .github/workflows/ci.yml.
set -eu

version=$(sed -n 's/^VERSION=\([0-9]\{1,4\}\.[0-9]\{1,4\}\.[0-9]\{1,4\}\)$/\1/p' pve-auto-update.sh)
[ -n "$version" ] || { echo "No valid VERSION in pve-auto-update.sh." >&2; exit 1; }

notes=$(awk -v v="$version" '
    /^## / { if (found) exit; if ($2 == v) { found = 1; next } }
    found' CHANGELOG.md)
[ -n "$notes" ] || { echo "CHANGELOG.md has no section for $version." >&2; exit 1; }

if [ "${1:-}" = notes ]; then printf '%s\n' "$notes"; else printf '%s\n' "$version"; fi
