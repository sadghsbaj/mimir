#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

FILES_CSV="100,500"
RUNS=5
OUT_DIR="/tmp/mimir-bench-tsgo"
TSGO_PATH="${TSGO:-}"
LIB_DIR="${MIMIR_TS_LIB_DIR:-}"
NO_BUILD=0

usage() {
	cat <<'EOF'
Usage: scripts/bench-vs-tsgo.sh [OPTIONS]

Run a cross-machine head-to-head cold-CLI typecheck benchmark: Mimir vs tsgo.

Options:
  --files LIST     Comma-separated file counts or presets (medium=24, large=100,
                   xlarge=500) to benchmark (default: 100,500)
  --runs N         Measured cold-CLI trials per tool after 1 warmup (default: 5)
  --out-dir DIR    Reusable directory for binaries & fixtures
                   (default: /tmp/mimir-bench-tsgo)
  --tsgo PATH      Path to tsgo binary (auto-detects: --tsgo, $TSGO, PATH,
                   $OUT_DIR/bin/tsgo, or builds references/typescript-go)
  --lib-dir DIR    Path to TypeScript .d.ts libs (auto-detects: --lib-dir,
                   $MIMIR_TS_LIB_DIR, references/typescript/src/lib,
                   node_modules/typescript/lib, references/typescript-go/internal/bundled/libs)
  --no-build       Reuse existing $OUT_DIR/bin/mimir-check without rebuilding
  -h, --help       Show this help message

Examples:
  ./scripts/bench-vs-tsgo.sh
  ./scripts/bench-vs-tsgo.sh --files 100,500 --runs 7
  ./scripts/bench-vs-tsgo.sh --files 24,100,500 --tsgo /usr/local/bin/tsgo
EOF
}

while [[ $# -gt 0 ]]; do
	case "$1" in
		--files)
			if [[ $# -lt 2 ]]; then
				echo "error: --files requires a comma-separated list" >&2
				exit 1
			fi
			FILES_CSV="$2"
			shift 2
			;;
		--files=*)
			FILES_CSV="${1#*=}"
			shift
			;;
		--runs)
			if [[ $# -lt 2 ]]; then
				echo "error: --runs requires a positive integer" >&2
				exit 1
			fi
			RUNS="$2"
			shift 2
			;;
		--runs=*)
			RUNS="${1#*=}"
			shift
			;;
		--out-dir)
			if [[ $# -lt 2 ]]; then
				echo "error: --out-dir requires a directory path" >&2
				exit 1
			fi
			OUT_DIR="$2"
			shift 2
			;;
		--out-dir=*)
			OUT_DIR="${1#*=}"
			shift
			;;
		--tsgo)
			if [[ $# -lt 2 ]]; then
				echo "error: --tsgo requires a binary path" >&2
				exit 1
			fi
			TSGO_PATH="$2"
			shift 2
			;;
		--tsgo=*)
			TSGO_PATH="${1#*=}"
			shift
			;;
		--lib-dir)
			if [[ $# -lt 2 ]]; then
				echo "error: --lib-dir requires a directory path" >&2
				exit 1
			fi
			LIB_DIR="$2"
			shift 2
			;;
		--lib-dir=*)
			LIB_DIR="${1#*=}"
			shift
			;;
		--no-build)
			NO_BUILD=1
			shift
			;;
		-h|--help)
			usage
			exit 0
			;;
		*)
			echo "error: unknown option '$1' (run with --help)" >&2
			exit 1
			;;
	esac
done

if ! [[ "$RUNS" =~ ^[1-9][0-9]*$ ]]; then
	echo "error: --runs must be a positive integer, got '$RUNS'" >&2
	exit 1
fi

# Parse and validate --files list
FILE_COUNTS=()
IFS=',' read -r -a raw_counts <<< "$FILES_CSV"
for item in "${raw_counts[@]}"; do
	item="${item#"${item%%[![:space:]]*}"}"
	item="${item%"${item##*[![:space:]]}"}"
	case "$item" in
		medium) FILE_COUNTS+=("24") ;;
		large)  FILE_COUNTS+=("100") ;;
		xlarge) FILE_COUNTS+=("500") ;;
		"")     continue ;;
		*)
			if ! [[ "$item" =~ ^[1-9][0-9]*$ ]]; then
				echo "error: invalid --files entry '$item' (expected positive integer or medium|large|xlarge)" >&2
				exit 1
			fi
			FILE_COUNTS+=("$item")
			;;
	esac
done

if [[ "${#FILE_COUNTS[@]}" -eq 0 ]]; then
	echo "error: --files must specify at least one workload" >&2
	exit 1
fi

mkdir -p "$OUT_DIR/bin"

# Auto-detect portable high-resolution clock (nanoseconds)
CLOCK_MODE="sec"
if [[ "$(date +%s%N 2>/dev/null || true)" =~ ^[0-9]{15,}$ ]]; then
	CLOCK_MODE="date"
elif command -v gdate >/dev/null 2>&1 && [[ "$(gdate +%s%N 2>/dev/null || true)" =~ ^[0-9]{15,}$ ]]; then
	CLOCK_MODE="gdate"
elif command -v perl >/dev/null 2>&1 && perl -MTime::HiRes=time -e 'exit 0' 2>/dev/null; then
	CLOCK_MODE="perl"
elif command -v python3 >/dev/null 2>&1; then
	CLOCK_MODE="python3"
fi

now_ns() {
	case "$CLOCK_MODE" in
		date)    date +%s%N ;;
		gdate)   gdate +%s%N ;;
		perl)    perl -MTime::HiRes=time -e 'printf "%.0f\n", time * 1e9' ;;
		python3) python3 -c 'import time; print(time.perf_counter_ns())' ;;
		*)       printf '%s000000000\n' "$(date +%s)" ;;
	esac
}

# Detect optional /usr/bin/time RSS support (Linux -v in KiB, macOS -l in bytes)
# Prefer Python posix_spawnp+wait4 timing (sub-0.05ms harness overhead, exact rusage MaxRSS).
OS_NAME="$(uname -s)"
ARCH_NAME="$(uname -m)"
USE_PYTHON_TIMER=0
if command -v python3 >/dev/null 2>&1 && python3 -c 'import os, sys, time; assert hasattr(os, "posix_spawnp") and hasattr(os, "wait4")' 2>/dev/null; then
	USE_PYTHON_TIMER=1
	CLOCK_MODE="python3-wait4"
	TIME_RSS_MODE="wait4"
else
	TIME_RSS_MODE="none"
	if [[ -x "/usr/bin/time" ]]; then
		if [[ "$OS_NAME" == "Linux" ]] && /usr/bin/time -v true >/dev/null 2>&1; then
			TIME_RSS_MODE="linux"
		elif [[ "$OS_NAME" == "Darwin" ]] && /usr/bin/time -l true >/dev/null 2>&1; then
			TIME_RSS_MODE="darwin"
		fi
	fi
fi

# Resolve tsgo binary
resolve_tsgo() {
	if [[ -n "$TSGO_PATH" ]]; then
		if [[ ! -x "$TSGO_PATH" ]]; then
			echo "error: --tsgo='$TSGO_PATH' is not executable" >&2
			exit 1
		fi
		return 0
	fi

	if command -v tsgo >/dev/null 2>&1; then
		TSGO_PATH="$(command -v tsgo)"
		return 0
	fi

	local cached="$OUT_DIR/bin/tsgo"
	if [[ -x "$cached" ]]; then
		TSGO_PATH="$cached"
		return 0
	fi

	local tsgo_src="$REPO_ROOT/references/typescript-go"
	if [[ -d "$tsgo_src/cmd/tsgo" ]] && command -v go >/dev/null 2>&1; then
		echo "[bench-tsgo] building tsgo from $tsgo_src -> $cached"
		(cd "$tsgo_src" && go build -o "$cached" ./cmd/tsgo)
		TSGO_PATH="$cached"
		return 0
	fi

	cat >&2 <<EOF
error: tsgo binary not found.
Provide tsgo via one of:
  1. Fetch references & build automatically (requires Go):
       make refs REFS=check
  2. Install tsgo on PATH (e.g. npm install -g @typescript/native-preview)
  3. Pass an explicit path:
       ./scripts/bench-vs-tsgo.sh --tsgo /path/to/tsgo
EOF
	exit 1
}

# Resolve TypeScript .d.ts lib directory for Mimir
has_ts_libs() {
	local dir="$1"
	[[ -d "$dir" && ( -f "$dir/es5.d.ts" || -f "$dir/lib.es5.d.ts" ) ]]
}

resolve_lib_dir() {
	if [[ -n "$LIB_DIR" ]]; then
		if ! has_ts_libs "$LIB_DIR"; then
			echo "error: --lib-dir='$LIB_DIR' does not contain es5.d.ts or lib.es5.d.ts" >&2
			exit 1
		fi
		return 0
	fi

	local candidates=(
		"$REPO_ROOT/references/typescript/src/lib"
		"$REPO_ROOT/node_modules/typescript/lib"
		"$REPO_ROOT/references/typescript-go/internal/bundled/libs"
	)
	local c
	for c in "${candidates[@]}"; do
		if has_ts_libs "$c"; then
			LIB_DIR="$c"
			return 0
		fi
	done

	cat >&2 <<EOF
error: TypeScript standard library (.d.ts) directory not found.
Provide official TypeScript libs for an apples-to-apples ES2022 comparison via one of:
  1. Fetch references:
       make refs REFS=check
  2. Set MIMIR_TS_LIB_DIR or pass --lib-dir:
       ./scripts/bench-vs-tsgo.sh --lib-dir /path/to/typescript/lib
EOF
	exit 1
}

resolve_tsgo
resolve_lib_dir

# Build Mimir bench/check at -o:speed
MIMIR_BIN="$OUT_DIR/bin/mimir-check"
if [[ "$NO_BUILD" -eq 0 || ! -x "$MIMIR_BIN" ]]; then
	echo "[bench-tsgo] building mimir bench/check (-o:speed) -> $MIMIR_BIN"
	(
		cd "$REPO_ROOT"
		"$ODIN" build bench/check \
			-o:speed \
			"${MIMIR_COLLECTIONS_ARRAY[@]}" \
			-out:"$MIMIR_BIN"
	)
fi

# Compute median of newline- or space-separated numbers via sort + awk.
calc_median() {
	printf '%s\n' "$@" | LC_ALL=C sort -n | awk '
		{ a[NR] = $1 }
		END {
			if (NR == 0) { print "0"; exit }
			if (NR % 2 == 1) {
				printf "%.2f\n", a[(NR + 1) / 2]
			} else {
				printf "%.2f\n", (a[NR / 2] + a[NR / 2 + 1]) / 2.0
			}
		}
	'
}

# Measure a single cold-CLI invocation.
# Sets LAST_MS, LAST_RSS_MIB ("n/a" if unavailable), LAST_OUT.
measure_cmd() {
	local out_file="$OUT_DIR/last-cmd.out"
	local time_file="$OUT_DIR/last-time.err"
	local t0 t1

	LAST_RSS_MIB="n/a"
	if [[ "$USE_PYTHON_TIMER" -eq 1 ]]; then
		local py_res
		if ! py_res="$(python3 -c '
import os, sys, time
out_path, os_name = sys.argv[1], sys.argv[2]
cmd = sys.argv[3:]
fd = os.open(out_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
try:
    t0 = time.perf_counter_ns()
    pid = os.posix_spawnp(cmd[0], cmd, os.environ, file_actions=[
        (os.POSIX_SPAWN_DUP2, fd, 1),
        (os.POSIX_SPAWN_DUP2, fd, 2),
    ])
    _, status, ru = os.wait4(pid, 0)
    t1 = time.perf_counter_ns()
finally:
    os.close(fd)
rc = os.waitstatus_to_exitcode(status)
if rc != 0:
    sys.exit(rc if rc > 0 else 1)
ms = (t1 - t0) / 1_000_000.0
rss_mib = (ru.ru_maxrss / 1048576.0) if os_name == "Darwin" else (ru.ru_maxrss / 1024.0)
print(f"{ms:.2f} {rss_mib:.1f}")
' "$out_file" "$OS_NAME" "$@")"; then
			echo "error: benchmarked command failed: $*" >&2
			cat "$out_file" >&2
			exit 1
		fi
		read -r LAST_MS LAST_RSS_MIB <<< "$py_res"
		LAST_OUT="$(cat "$out_file")"
		return 0
	fi

	if [[ "$TIME_RSS_MODE" == "linux" ]]; then
		t0="$(now_ns)"
		if ! /usr/bin/time -v -o "$time_file" "$@" >"$out_file" 2>&1; then
			echo "error: benchmarked command failed: $*" >&2
			cat "$out_file" >&2
			exit 1
		fi
		t1="$(now_ns)"
		local rss_kb
		rss_kb="$(awk -F: '/Maximum resident set size/ { gsub(/[^0-9]/, "", $2); print $2; exit }' "$time_file")"
		if [[ -n "$rss_kb" ]]; then
			LAST_RSS_MIB="$(awk -v kb="$rss_kb" 'BEGIN { printf "%.1f", kb / 1024.0 }')"
		fi
	elif [[ "$TIME_RSS_MODE" == "darwin" ]]; then
		t0="$(now_ns)"
		if ! /usr/bin/time -l "$@" >"$out_file" 2>"$time_file"; then
			echo "error: benchmarked command failed: $*" >&2
			cat "$out_file" >&2
			cat "$time_file" >&2
			exit 1
		fi
		t1="$(now_ns)"
		local rss_bytes
		rss_bytes="$(awk '/maximum resident set size/ { print $1; exit }' "$time_file")"
		if [[ -n "$rss_bytes" ]]; then
			LAST_RSS_MIB="$(awk -v b="$rss_bytes" 'BEGIN { printf "%.1f", b / 1048576.0 }')"
		fi
	else
		t0="$(now_ns)"
		if ! "$@" >"$out_file" 2>&1; then
			echo "error: benchmarked command failed: $*" >&2
			cat "$out_file" >&2
			exit 1
		fi
		t1="$(now_ns)"
	fi

	LAST_MS="$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.2f", (b - a) / 1000000.0 }')"
	LAST_OUT="$(cat "$out_file")"
}

# Host summary
CPU_CORES="$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo "?")"
ODIN_VER="$("$ODIN" version 2>/dev/null | head -n 1 || echo "unknown")"
TSGO_VER="$("$TSGO_PATH" --version 2>/dev/null | head -n 1 || echo "unknown")"

echo ""
echo "=== Mimir vs tsgo Cold-CLI Typecheck Benchmark ==="
echo "Host:    $OS_NAME/$ARCH_NAME ($CPU_CORES cores)"
echo "Odin:    $ODIN_VER"
echo "tsgo:    $TSGO_VER ($TSGO_PATH)"
echo "Libs:    $LIB_DIR"
echo "Trials:  1 warmup + $RUNS measured cold-CLI runs (clock=$CLOCK_MODE, rss=$TIME_RSS_MODE)"
echo ""

TABLE_ROWS=()

for count in "${FILE_COUNTS[@]}"; do
	fixture_dir="$OUT_DIR/fixture-${count}"
	fixture_info="$("$MIMIR_BIN" --write-fixture "$fixture_dir" "$count")"
	echo "[bench-tsgo] $fixture_info"

	# Extract LOC count from "Wrote <name> fixture (<N> files, <LOC> LOC, <KB> KB) to <dir>"
	fixture_loc="$(printf '%s\n' "$fixture_info" | awk '{ for (i = 1; i <= NF; i++) if ($i == "LOC,") { print $(i-1); exit } }')"
	if [[ -z "$fixture_loc" ]]; then
		fixture_loc="-"
	fi

	tc_path="$fixture_dir/tsconfig.json"

	# Warmup (1 unmeasured run each to warm filesystem page cache)
	measure_cmd "$MIMIR_BIN" --check-tsconfig "$tc_path" "$LIB_DIR"
	measure_cmd "$TSGO_PATH" --project "$tc_path" --noEmit

	mimir_ms=()
	mimir_rss=()
	for ((r = 1; r <= RUNS; r++)); do
		measure_cmd "$MIMIR_BIN" --check-tsconfig "$tc_path" "$LIB_DIR"
		mimir_ms+=("$LAST_MS")
		# Fall back to Mimir's self-reported VmHWM rss=<X>MiB when /usr/bin/time is unavailable
		if [[ "$LAST_RSS_MIB" == "n/a" ]]; then
			self_rss="$(printf '%s\n' "$LAST_OUT" | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^rss=.*MiB$/) { s = $i; sub(/^rss=/, "", s); sub(/MiB$/, "", s); if (s + 0 > 0) print s; exit } }')"
			if [[ -n "$self_rss" ]]; then
				LAST_RSS_MIB="$self_rss"
			fi
		fi
		if [[ "$LAST_RSS_MIB" != "n/a" ]]; then
			mimir_rss+=("$LAST_RSS_MIB")
		fi
	done

	tsgo_ms=()
	tsgo_rss=()
	for ((r = 1; r <= RUNS; r++)); do
		measure_cmd "$TSGO_PATH" --project "$tc_path" --noEmit
		tsgo_ms+=("$LAST_MS")
		if [[ "$LAST_RSS_MIB" != "n/a" ]]; then
			tsgo_rss+=("$LAST_RSS_MIB")
		fi
	done

	m_med="$(calc_median "${mimir_ms[@]}")"
	t_med="$(calc_median "${tsgo_ms[@]}")"
	speedup="$(awk -v m="$m_med" -v t="$t_med" 'BEGIN { if (m <= 0) printf "n/a"; else printf "%.2fx", t / m }')"

	if [[ "${#mimir_rss[@]}" -gt 0 ]]; then
		m_rss_med="$(calc_median "${mimir_rss[@]}") MiB"
	else
		m_rss_med="n/a"
	fi

	if [[ "${#tsgo_rss[@]}" -gt 0 ]]; then
		t_rss_med="$(calc_median "${tsgo_rss[@]}") MiB"
	else
		t_rss_med="n/a"
	fi

	TABLE_ROWS+=("| fixture-${count} | ${count} | ${fixture_loc} | ${m_med} | ${t_med} | **${speedup}** | ${m_rss_med} | ${t_rss_med} |")
done

echo ""
echo "| Workload | Files | LOC | Mimir Median (ms) | tsgo Median (ms) | Speedup | Mimir Peak RSS | tsgo Peak RSS |"
echo "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"
for row in "${TABLE_ROWS[@]}"; do
	echo "$row"
done
echo ""
