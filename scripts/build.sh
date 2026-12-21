#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
cd "$REPO_ROOT"

OUT="${OUT:-bin/mimir}"
mkdir -p "$(dirname "$OUT")"

"$REPO_ROOT/scripts/ensure-sqlite.sh"

echo "[build] cmd/mimir -> $OUT"
"$ODIN" build cmd/mimir \
	-out:"$OUT" \
	-o:speed \
	"${MIMIR_COLLECTIONS_ARRAY[@]}" \
	"${STRICT_VET_FLAGS_ARRAY[@]}"
