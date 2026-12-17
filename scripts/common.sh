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
elif [[ -x "/home/Schaefer/.local/bin/odin" ]]; then
	ODIN="/home/Schaefer/.local/bin/odin"
else
	echo "error: odin compiler not found in PATH or /home/Schaefer/.local/bin/odin" >&2
	exit 1
fi
export ODIN

export MIMIR_COLLECTION="-collection:mimir=src"
export STRICT_VET_FLAGS="-vet -vet-using-param -vet-tabs -vet-uninitialized -vet-nil-deref -vet-atomic-access -strict-style -disallow-do -warnings-as-errors"

read -r -a STRICT_VET_FLAGS_ARRAY <<< "$STRICT_VET_FLAGS"

_normalize_pkg_dir() {
	local root="$1"
	local pkg="$2"
	pkg="${pkg#${root}/}"
	pkg="${pkg%/}"
	printf '%s/%s\n' "$root" "$pkg"
}

discover_pkg_dirs() {
	local pkg="${1:-}"
	if [[ -n "$pkg" ]]; then
		local target
		target="$(_normalize_pkg_dir "src" "$pkg")"
		if [[ ! -d "$target" ]]; then
			echo "error: package directory '$target' does not exist" >&2
			return 1
		fi
		if [[ -z "$(find "$target" -maxdepth 1 -type f -name '*.odin' -print -quit)" ]]; then
			echo "error: package directory '$target' contains no .odin files" >&2
			return 1
		fi
		printf '%s\n' "$target"
		return 0
	fi

	if [[ ! -d "src" ]]; then
		return 0
	fi
	find src -type f -name '*.odin' -exec dirname {} + | LC_ALL=C sort -u
}

discover_test_dirs() {
	local pkg="${1:-}"
	if [[ -n "$pkg" ]]; then
		local target
		target="$(_normalize_pkg_dir "src" "$pkg")"
		if [[ ! -d "$target" ]]; then
			echo "error: package directory '$target' does not exist" >&2
			return 1
		fi
		if [[ -n "$(find "$target" -maxdepth 1 -type f -name '*_test.odin' -print -quit)" ]]; then
			printf '%s\n' "$target"
		fi
		return 0
	fi

	if [[ ! -d "src" ]]; then
		return 0
	fi
	find src -type f -name '*_test.odin' -exec dirname {} + | LC_ALL=C sort -u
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
		if [[ -n "$(find "$target" -maxdepth 1 -type f -name '*.odin' -print -quit)" ]]; then
			printf '%s\n' "$target"
		fi
		return 0
	fi

	if [[ ! -d "bench" ]]; then
		return 0
	fi
	find bench -type f -name '*.odin' -exec dirname {} + | LC_ALL=C sort -u
}
