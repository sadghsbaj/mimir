#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
cd "$REPO_ROOT"

PKG="${PKG:-${1:-}}"
raw_dirs="$(discover_test_dirs "$PKG")"

if [[ -z "$raw_dirs" ]]; then
	if [[ -n "$PKG" ]]; then
		echo "[asan] no *_test.odin files found for PKG=$PKG (skipping)"
	else
		echo "[asan] no *_test.odin packages found under packages/ (skipping)"
	fi
	exit 0
fi

mapfile -t dirs <<< "$raw_dirs"

if [[ -z "$PKG" ]]; then
	"$REPO_ROOT/scripts/ensure-sqlite.sh"
else
	ensure_sqlite_for_dirs "${dirs[@]}"
fi

for dir in "${dirs[@]}"; do
	echo "[asan] $dir"
	"$ODIN" test "$dir" \
		"${MIMIR_COLLECTIONS_ARRAY[@]}" \
		-sanitize:address \
		"${STRICT_VET_FLAGS_ARRAY[@]}" \
		-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true \
		-define:ODIN_TEST_FANCY=false
done
