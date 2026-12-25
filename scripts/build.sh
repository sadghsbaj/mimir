#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
cd "$REPO_ROOT"

OUT="${OUT:-bin/mimir}"
mkdir -p "$(dirname "$OUT")"

"$REPO_ROOT/scripts/ensure-sqlite.sh"

MIMIR_GIT_SHA="$(git rev-parse --short=12 HEAD 2>/dev/null || true)"
MIMIR_COMMIT_TIME="$(TZ=UTC git show -s --format=%cd --date=format-local:%Y-%m-%dT%H:%M:%SZ HEAD 2>/dev/null || true)"
MIMIR_BUILD_TIME="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
MIMIR_GIT_DIRTY="false"
if [[ -n "$(git status --porcelain 2>/dev/null || true)" ]]; then
	MIMIR_GIT_DIRTY="true"
fi

echo "[build] cmd/mimir -> $OUT"
"$ODIN" build cmd/mimir \
	-out:"$OUT" \
	-o:speed \
	-define:MIMIR_GIT_SHA="$MIMIR_GIT_SHA" \
	-define:MIMIR_COMMIT_TIME="$MIMIR_COMMIT_TIME" \
	-define:MIMIR_BUILD_TIME="$MIMIR_BUILD_TIME" \
	-define:MIMIR_GIT_DIRTY="$MIMIR_GIT_DIRTY" \
	"${MIMIR_COLLECTIONS_ARRAY[@]}" \
	"${STRICT_VET_FLAGS_ARRAY[@]}"
