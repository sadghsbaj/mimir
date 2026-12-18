#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
cd "$REPO_ROOT"

PKG="${PKG:-${1:-}}"
raw_dirs="$(discover_bench_dirs "$PKG")"

if [[ -z "$raw_dirs" ]]; then
	if [[ -n "$PKG" ]]; then
		echo "[bench] no .odin benchmarks found for PKG=$PKG (skipping)"
	else
		echo "[bench] no .odin benchmarks found under bench/ (skipping)"
	fi
	exit 0
fi

mapfile -t dirs <<< "$raw_dirs"

for dir in "${dirs[@]}"; do
	echo "[bench] $dir"
	"$ODIN" run "$dir" \
		-o:speed \
		"${MIMIR_COLLECTIONS_ARRAY[@]}"
done
