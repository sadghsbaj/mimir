#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
cd "$REPO_ROOT"

PKG="${PKG:-${1:-}}"
raw_dirs="$(discover_pkg_dirs "$PKG")"

if [[ -z "$raw_dirs" ]]; then
	echo "[check] no .odin packages found under packages/ (skipping)"
	exit 0
fi

mapfile -t dirs <<< "$raw_dirs"

if [[ "${#dirs[@]}" -eq 1 ]]; then
	echo "[check] ${dirs[0]}"
	"$ODIN" check "${dirs[0]}" \
		-no-entry-point \
		"${MIMIR_COLLECTIONS_ARRAY[@]}" \
		"${STRICT_VET_FLAGS_ARRAY[@]}"
else
	echo "[check] workspace (${#dirs[@]} packages): ${dirs[*]}"
	"$ODIN" check "${dirs[@]}" \
		-workspace \
		-no-entry-point \
		"${MIMIR_COLLECTIONS_ARRAY[@]}" \
		"${STRICT_VET_FLAGS_ARRAY[@]}"
fi
