#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export REPO_ROOT

if [[ -n "${ODIN:-}" ]]; then
	if [[ ! -x "$ODIN" ]]; then
		echo "error: ODIN='$ODIN' is not executable" >&2
		exit 1
	fi
elif command -v odin >/dev/null 2>&1; then
	ODIN="$(command -v odin)"
elif [[ -n "${HOME:-}" && -x "${HOME}/.local/bin/odin" ]]; then
	ODIN="${HOME}/.local/bin/odin"
else
	echo "error: odin compiler not found in PATH or ${HOME:-~}/.local/bin/odin" >&2
	exit 1
fi
export ODIN

export MIMIR_CORE_DIR="packages/core"
export MIMIR_CSS_DIR="packages/css"
export MIMIR_CHECK_DIR="packages/check"
export MIMIR_FMT_DIR="packages/fmt"
export MIMIR_LINT_DIR="packages/lint"
export MIMIR_SQLITE_DIR="packages/sqlite"
export MIMIR_MAP_DIR="packages/map"
export MIMIR_TEST_DIR="packages/test"
export MIMIR_BROWSER_DIR="packages/browser"
export MIMIR_COLLECTION="-collection:mimir=packages/core"
export MIMIR_COLLECTIONS="-collection:mimir=packages/core -collection:mimir_css=packages/css -collection:mimir_check=packages/check -collection:mimir_fmt=packages/fmt -collection:mimir_lint=packages/lint -collection:mimir_sqlite=packages/sqlite -collection:mimir_map=packages/map -collection:mimir_test=packages/test -collection:mimir_browser=packages/browser"
export STRICT_VET_FLAGS="-vet -vet-using-param -vet-tabs -vet-uninitialized -vet-nil-deref -vet-atomic-access -strict-style -disallow-do -warnings-as-errors"

read -r -a MIMIR_COLLECTIONS_ARRAY <<< "$MIMIR_COLLECTIONS"
read -r -a STRICT_VET_FLAGS_ARRAY <<< "$STRICT_VET_FLAGS"

ensure_sqlite_for_dirs() {
	local dir
	for dir in "$@"; do
		case "$dir" in
			packages/sqlite|packages/sqlite/*|packages/map|packages/map/*|packages/refactor|packages/refactor/*|packages/test|packages/test/*|packages/perf|packages/perf/*|packages/cli|packages/cli/*|cmd|cmd/*)
				"$REPO_ROOT/scripts/ensure-sqlite.sh"
				return 0
				;;
		esac
	done
}

_normalize_pkg_dir() {
	local root="$1"
	local pkg="$2"
	pkg="${pkg#${root}/}"
	pkg="${pkg%/}"
	printf '%s/%s\n' "$root" "$pkg"
}

_resolve_pkg_target() {
	local pkg="${1%/}"
	if [[ -d "${MIMIR_CORE_DIR}/${pkg}" ]]; then
		printf '%s/%s\n' "$MIMIR_CORE_DIR" "$pkg"
	elif [[ -d "packages/${pkg}" ]]; then
		printf 'packages/%s\n' "$pkg"
	elif [[ -d "$pkg" ]]; then
		printf '%s\n' "$pkg"
	else
		echo "error: package directory '$pkg' not found under '${MIMIR_CORE_DIR}/', 'packages/', or repo root" >&2
		return 1
	fi
}

discover_pkg_dirs() {
	local pkg="${1:-}"
	if [[ -n "$pkg" ]]; then
		local target
		target="$(_resolve_pkg_target "$pkg")" || return 1
		if [[ -z "$(find "$target" -maxdepth 1 -type f -name '*.odin' -print -quit)" ]]; then
			# Allow targeting a monorepo group like PKG=core or PKG=packages/core
			local subdirs
			subdirs="$(find "$target" -type f -name '*.odin' -exec dirname {} + | LC_ALL=C sort -u)"
			if [[ -z "$subdirs" ]]; then
				echo "error: package directory '$target' contains no .odin files" >&2
				return 1
			fi
			printf '%s\n' "$subdirs"
			return 0
		fi
		printf '%s\n' "$target"
		return 0
	fi

	local roots=()
	if [[ -d "packages" ]]; then
		roots+=("packages")
	fi
	if [[ -d "cmd" ]]; then
		roots+=("cmd")
	fi
	if [[ -d "examples" ]]; then
		roots+=("examples")
	fi
	if [[ "${#roots[@]}" -eq 0 ]]; then
		return 0
	fi
	find "${roots[@]}" -type f -name '*.odin' -exec dirname {} + | LC_ALL=C sort -u
}

discover_test_dirs() {
	local pkg="${1:-}"
	if [[ -n "$pkg" ]]; then
		local target
		target="$(_resolve_pkg_target "$pkg")" || return 1
		find "$target" -type f -name '*_test.odin' -exec dirname {} + | LC_ALL=C sort -u
		return 0
	fi

	local roots=()
	if [[ -d "packages" ]]; then
		roots+=("packages")
	fi
	if [[ -d "cmd" ]]; then
		roots+=("cmd")
	fi
	if [[ -d "examples" ]]; then
		roots+=("examples")
	fi
	if [[ "${#roots[@]}" -eq 0 ]]; then
		return 0
	fi
	find "${roots[@]}" -type f -name '*_test.odin' -exec dirname {} + | LC_ALL=C sort -u
}

discover_bench_dirs() {
	local pkg="${1:-}"
	if [[ -n "$pkg" ]]; then
		local target
		target="$(_normalize_pkg_dir "bench" "$pkg")"
		if [[ ! -d "$target" ]]; then
			echo "error: benchmark directory '$target' does not exist" >&2
			return 1
		fi
		if [[ -z "$(find "$target" -maxdepth 1 -type f -name '*.odin' -print -quit)" ]]; then
			# Allow targeting a nested benchmark group like PKG=css or PKG=bench/css
			local subdirs
			subdirs="$(find "$target" -type f -name '*.odin' -exec dirname {} + | LC_ALL=C sort -u)"
			if [[ -n "$subdirs" ]]; then
				printf '%s\n' "$subdirs"
			fi
			return 0
		fi
		printf '%s\n' "$target"
		return 0
	fi

	if [[ ! -d "bench" ]]; then
		return 0
	fi
	find bench -type f -name '*.odin' -exec dirname {} + | LC_ALL=C sort -u
}
