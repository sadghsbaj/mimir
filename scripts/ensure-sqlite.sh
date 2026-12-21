#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_C="$REPO_ROOT/packages/sqlite/c/sqlite3.c"

if [[ "${MIMIR_SQLITE_SYSTEM:-0}" == "1" || "${MIMIR_SQLITE_SYSTEM:-false}" == "true" ]]; then
	exit 0
fi

if [[ ! -f "$SRC_C" ]]; then
	echo "error: vendored SQLite amalgamation not found at $SRC_C" >&2
	exit 1
fi

case "$(uname -s)" in
	Linux)  OS="linux" ;;
	Darwin) OS="darwin" ;;
	*)
		echo "error: unsupported OS '$(uname -s)' for vendored SQLite static build" >&2
		exit 1
		;;
esac

case "$(uname -m)" in
	x86_64|amd64)  ARCH="amd64" ;;
	aarch64|arm64) ARCH="arm64" ;;
	*)
		echo "error: unsupported architecture '$(uname -m)' for vendored SQLite static build" >&2
		exit 1
		;;
esac

TARGET="${OS}-${ARCH}"
OUT_DIR="$REPO_ROOT/packages/sqlite/lib/${TARGET}"
OUT_LIB="$OUT_DIR/libsqlite3.a"
STAMP_FILE="$OUT_DIR/libsqlite3.a.stamp"

CC_BIN="${CC:-cc}"
AR_BIN="${AR:-ar}"

# Compiled uninstrumented (NEVER -fsanitize=address) so Odin's Clang ASan links cleanly
# without GCC-vs-Clang __asan_* runtime symbol mismatches.
SQLITE_CFLAGS=(
	-O2
	-fPIC
	-c
	-Wno-unused-parameter
	-Wno-sign-compare
	-DSQLITE_ENABLE_FTS5
	-DSQLITE_ENABLE_MATH_FUNCTIONS
	-DSQLITE_THREADSAFE=1
	-DSQLITE_DQS=0
	-DSQLITE_DEFAULT_MEMSTATUS=0
	-DSQLITE_OMIT_DEPRECATED
	-DSQLITE_OMIT_LOAD_EXTENSION
	-DSQLITE_TEMP_STORE=2
)

if command -v sha256sum >/dev/null 2>&1; then
	SRC_SHA256="$(sha256sum "$SRC_C" | awk '{print $1}')"
elif command -v shasum >/dev/null 2>&1; then
	SRC_SHA256="$(shasum -a 256 "$SRC_C" | awk '{print $1}')"
else
	echo "error: neither sha256sum nor shasum found" >&2
	exit 1
fi

EXPECTED_STAMP="target=${TARGET}
sha256=${SRC_SHA256}
flags=${SQLITE_CFLAGS[*]}"

if [[ -f "$OUT_LIB" && -f "$STAMP_FILE" ]]; then
	CURRENT_STAMP="$(cat "$STAMP_FILE")"
	if [[ "$CURRENT_STAMP" == "$EXPECTED_STAMP" ]]; then
		exit 0
	fi
fi

mkdir -p "$OUT_DIR"

TMP_OBJ="$OUT_DIR/sqlite3.o.$$"
TMP_LIB="$OUT_DIR/libsqlite3.a.tmp.$$"
TMP_STAMP="$OUT_DIR/libsqlite3.a.stamp.tmp.$$"

cleanup() {
	rm -f "$TMP_OBJ" "$TMP_LIB" "$TMP_STAMP"
}
trap cleanup EXIT

echo "[sqlite] compiling vendored SQLite 3.55.0 -> packages/sqlite/lib/${TARGET}/libsqlite3.a"
CCACHE_DISABLE=1 "$CC_BIN" "${SQLITE_CFLAGS[@]}" "$SRC_C" -o "$TMP_OBJ"
"$AR_BIN" rcs "$TMP_LIB" "$TMP_OBJ"
printf '%s\n' "$EXPECTED_STAMP" > "$TMP_STAMP"

mv -f "$TMP_LIB" "$OUT_LIB"
mv -f "$TMP_STAMP" "$STAMP_FILE"
rm -f "$TMP_OBJ"
