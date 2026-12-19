#!/usr/bin/env bash
set -euo pipefail

export GIT_TERMINAL_PROMPT=0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

MANIFEST="$SCRIPT_DIR/references.manifest"
DEST_DIR="$REPO_ROOT/references"
JOBS=4
MODE="fetch"
DRY_RUN=0
FORCE=0
TARGETS=()

usage() {
	cat <<'EOF'
Usage: scripts/fetch-references.sh [OPTIONS] [TARGET...]

Fetch pinned third-party reference repositories into references/ (gitignored)
using shallow blobless sparse checkouts.

Targets:
  One or more repository names (e.g. typescript typescript-go) or group tags
  (e.g. check, ts, core, svelte, html, css, json, yaml, md, all).
  Targets are deduplicated and processed in manifest order.

Options:
  --list            List manifest entries, groups, pinned revs, and local status
  --status          Verify installed refs against pinned SHAs (exit 1 on drift)
  --dry-run         Print planned git actions without modifying disk or network
  --jobs N, -j N    Parallel fetch concurrency (default: 4)
  --dest DIR        Override destination directory (default: <repo>/references)
  --manifest FILE   Override manifest file (default: scripts/references.manifest)
  --force, -f       Re-sync/re-checkout even if already at pinned rev
  -h, --help        Show this help message

Examples:
  ./scripts/fetch-references.sh --list
  ./scripts/fetch-references.sh --status
  ./scripts/fetch-references.sh --dry-run all
  ./scripts/fetch-references.sh check
  ./scripts/fetch-references.sh --jobs 6 svelte css
  ./scripts/fetch-references.sh --dest /tmp/mimir-refs commonmark-spec
EOF
}

trim() {
	local s="$1"
	s="${s#"${s%%[![:space:]]*}"}"
	s="${s%"${s##*[![:space:]]}"}"
	printf '%s' "$s"
}

is_sha40() {
	[[ "$1" =~ ^[0-9a-fA-F]{40}$ ]]
}

short_rev() {
	local rev="$1"
	if is_sha40 "$rev"; then
		printf '%s' "${rev:0:12}"
	else
		printf '%s' "$rev"
	fi
}

group_contains() {
	local groups_csv="$1"
	local needle="$2"
	case ",$groups_csv," in
		*",$needle,"*) return 0 ;;
		*) return 1 ;;
	esac
}

# Parse CLI flags
while [[ $# -gt 0 ]]; do
	case "$1" in
		--list)
			MODE="list"
			shift
			;;
		--status)
			MODE="status"
			shift
			;;
		--dry-run)
			DRY_RUN=1
			shift
			;;
		--force|-f)
			FORCE=1
			shift
			;;
		--jobs|-j)
			if [[ $# -lt 2 ]]; then
				echo "error: $1 requires an integer argument" >&2
				exit 1
			fi
			JOBS="$2"
			shift 2
			;;
		--jobs=*)
			JOBS="${1#*=}"
			shift
			;;
		--dest)
			if [[ $# -lt 2 ]]; then
				echo "error: --dest requires a directory path" >&2
				exit 1
			fi
			DEST_DIR="$2"
			shift 2
			;;
		--dest=*)
			DEST_DIR="${1#*=}"
			shift
			;;
		--manifest)
			if [[ $# -lt 2 ]]; then
				echo "error: --manifest requires a file path" >&2
				exit 1
			fi
			MANIFEST="$2"
			shift 2
			;;
		--manifest=*)
			MANIFEST="${1#*=}"
			shift
			;;
		-h|--help)
			usage
			exit 0
			;;
		--)
			shift
			while [[ $# -gt 0 ]]; do
				TARGETS+=("$1")
				shift
			done
			;;
		-*)
			echo "error: unknown option '$1' (run with --help)" >&2
			exit 1
			;;
		*)
			TARGETS+=("$1")
			shift
			;;
	esac
done

if ! [[ "$JOBS" =~ ^[1-9][0-9]*$ ]]; then
	echo "error: --jobs must be a positive integer, got '$JOBS'" >&2
	exit 1
fi

if ! command -v git >/dev/null 2>&1; then
	echo "error: git is required but was not found in PATH" >&2
	exit 1
fi

if [[ ! -f "$MANIFEST" ]]; then
	echo "error: manifest not found: $MANIFEST" >&2
	exit 1
fi

# Load manifest into parallel indexed arrays (Bash 3.2+ compatible)
M_NAMES=()
M_GROUPS=()
M_URLS=()
M_REVS=()
M_SPARSE=()
ALL_GROUPS=()

add_unique_group() {
	local g="$1"
	local existing
	for existing in "${ALL_GROUPS[@]+"${ALL_GROUPS[@]}"}"; do
		if [[ "$existing" == "$g" ]]; then
			return 0
		fi
	done
	ALL_GROUPS+=("$g")
}

line_no=0
while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
	line_no=$((line_no + 1))
	raw_line="${raw_line%$'\r'}"
	trimmed="$(trim "$raw_line")"
	if [[ -z "$trimmed" || "${trimmed#\#}" != "$trimmed" ]]; then
		continue
	fi

	IFS='|' read -r f_name f_groups f_url f_rev f_sparse f_extra <<< "$trimmed"
	if [[ -n "${f_extra:-}" ]]; then
		echo "error: $MANIFEST:$line_no: unexpected extra '|' column" >&2
		exit 1
	fi

	f_name="$(trim "${f_name:-}")"
	f_groups="$(trim "${f_groups:-}")"
	f_url="$(trim "${f_url:-}")"
	f_rev="$(trim "${f_rev:-}")"
	f_sparse="$(trim "${f_sparse:-}")"

	if [[ -z "$f_name" || -z "$f_groups" || -z "$f_url" || -z "$f_rev" || -z "$f_sparse" ]]; then
		echo "error: $MANIFEST:$line_no: expected 5 pipe-delimited fields (name|groups|url|rev|sparse_paths)" >&2
		exit 1
	fi

	M_NAMES+=("$f_name")
	M_GROUPS+=("$f_groups")
	M_URLS+=("$f_url")
	M_REVS+=("$f_rev")
	M_SPARSE+=("$f_sparse")

	IFS=',' read -r -a parsed_groups <<< "$f_groups"
	for g in "${parsed_groups[@]}"; do
		g="$(trim "$g")"
		if [[ -n "$g" ]]; then
			add_unique_group "$g"
		fi
	done
done < "$MANIFEST"

ENTRY_COUNT="${#M_NAMES[@]}"
if [[ "$ENTRY_COUNT" -eq 0 ]]; then
	echo "error: manifest contains no entries: $MANIFEST" >&2
	exit 1
fi

# Inspect local state of manifest entry index $1.
# Sets global INSPECT_STATUS and INSPECT_HEAD.
inspect_entry() {
	local idx="$1"
	local name="${M_NAMES[$idx]}"
	local rev="${M_REVS[$idx]}"
	local repo_dir="$DEST_DIR/$name"

	INSPECT_STATUS="missing"
	INSPECT_HEAD="-"

	if [[ ! -d "$repo_dir" ]]; then
		return 0
	fi

	if [[ ! -e "$repo_dir/.git" ]]; then
		INSPECT_STATUS="unmanaged"
		INSPECT_HEAD="no-git"
		return 0
	fi

	local head_sha
	head_sha="$(git -C "$repo_dir" rev-parse HEAD 2>/dev/null || true)"
	if [[ -z "$head_sha" ]]; then
		INSPECT_STATUS="drift"
		INSPECT_HEAD="unborn"
		return 0
	fi

	INSPECT_HEAD="$head_sha"
	if is_sha40 "$rev"; then
		if [[ "$head_sha" == "$rev" ]]; then
			INSPECT_STATUS="ok"
		else
			INSPECT_STATUS="drift"
		fi
	else
		INSPECT_STATUS="ok"
	fi
}

# Resolve target names/groups to deduplicated manifest indices in SELECTED_INDICES.
SELECTED_INDICES=()
resolve_targets() {
	if [[ "${#TARGETS[@]}" -eq 0 ]]; then
		local i
		for ((i = 0; i < ENTRY_COUNT; i++)); do
			SELECTED_INDICES+=("$i")
		done
		return 0
	fi

	# Validate every target matches at least one name or group
	local t i matched
	for t in "${TARGETS[@]}"; do
		matched=0
		for ((i = 0; i < ENTRY_COUNT; i++)); do
			if [[ "${M_NAMES[$i]}" == "$t" ]] || group_contains "${M_GROUPS[$i]}" "$t"; then
				matched=1
				break
			fi
		done
		if [[ "$matched" -eq 0 ]]; then
			echo "error: unknown target '$t'" >&2
			echo "  groups: ${ALL_GROUPS[*]}" >&2
			echo "  names:  ${M_NAMES[*]}" >&2
			exit 1
		fi
	done

	# Collect matching indices in manifest order (deduplicated)
	for ((i = 0; i < ENTRY_COUNT; i++)); do
		for t in "${TARGETS[@]}"; do
			if [[ "${M_NAMES[$i]}" == "$t" ]] || group_contains "${M_GROUPS[$i]}" "$t"; then
				SELECTED_INDICES+=("$i")
				break
			fi
		done
	done
}

if [[ "$MODE" == "list" ]]; then
	resolve_targets
	printf '%-18s %-11s %-14s %s\n' "NAME" "STATUS" "PINNED" "GROUPS"
	printf '%-18s %-11s %-14s %s\n' "------------------" "-----------" "--------------" "--------------------"
	for idx in "${SELECTED_INDICES[@]}"; do
		inspect_entry "$idx"
		printf '%-18s %-11s %-14s %s\n' \
			"${M_NAMES[$idx]}" \
			"[$INSPECT_STATUS]" \
			"$(short_rev "${M_REVS[$idx]}")" \
			"${M_GROUPS[$idx]}"
	done
	printf '\nDestination: %s\n' "$DEST_DIR"
	printf 'Groups:      %s\n' "${ALL_GROUPS[*]}"
	exit 0
fi

if [[ "$MODE" == "status" ]]; then
	resolve_targets
	ok_count=0
	missing_count=0
	drift_count=0
	unmanaged_count=0

	printf '%-18s %-11s %-14s %-14s\n' "NAME" "STATUS" "PINNED" "INSTALLED"
	printf '%-18s %-11s %-14s %-14s\n' "------------------" "-----------" "--------------" "--------------"
	for idx in "${SELECTED_INDICES[@]}"; do
		inspect_entry "$idx"
		case "$INSPECT_STATUS" in
			ok) ok_count=$((ok_count + 1)) ;;
			missing) missing_count=$((missing_count + 1)) ;;
			drift) drift_count=$((drift_count + 1)) ;;
			unmanaged) unmanaged_count=$((unmanaged_count + 1)) ;;
		esac
		installed_disp="$INSPECT_HEAD"
		if is_sha40 "$installed_disp"; then
			installed_disp="${installed_disp:0:12}"
		fi
		printf '%-18s %-11s %-14s %-14s\n' \
			"${M_NAMES[$idx]}" \
			"[$INSPECT_STATUS]" \
			"$(short_rev "${M_REVS[$idx]}")" \
			"$installed_disp"
	done
	printf '\nSummary: ok=%d missing=%d drift=%d unmanaged=%d (dest=%s)\n' \
		"$ok_count" "$missing_count" "$drift_count" "$unmanaged_count" "$DEST_DIR"
	if [[ "$drift_count" -gt 0 ]]; then
		exit 1
	fi
	exit 0
fi

# Fetch mode requires explicit targets to prevent accidental full download
if [[ "${#TARGETS[@]}" -eq 0 ]]; then
	usage
	echo ""
	echo "error: specify at least one target or group (e.g. 'check', 'all') or use --list / --status" >&2
	exit 1
fi

resolve_targets

# Build --no-cone root-anchored sparse patterns from a space-separated path list.
# Stores result in SPARSE_PATTERNS array.
build_sparse_patterns() {
	local raw="$1"
	SPARSE_PATTERNS=()
	local p
	# Intentional word splitting on space-separated manifest paths
	for p in $raw; do
		p="${p#./}"
		p="${p#/}"
		if [[ -n "$p" ]]; then
			SPARSE_PATTERNS+=("/$p")
		fi
	done
}

fetch_one() {
	local idx="$1"
	local name="${M_NAMES[$idx]}"
	local url="${M_URLS[$idx]}"
	local rev="${M_REVS[$idx]}"
	local sparse="${M_SPARSE[$idx]}"
	local repo_dir="$DEST_DIR/$name"
	local rev_short
	rev_short="$(short_rev "$rev")"

	inspect_entry "$idx"

	if [[ "$DRY_RUN" -eq 1 ]]; then
		local action="clone-sparse"
		if [[ "$sparse" == "." ]]; then
			action="clone-full"
		fi
		if [[ "$INSPECT_STATUS" == "ok" ]] && is_sha40 "$rev" && [[ "$FORCE" -eq 0 ]]; then
			printf '[dry-run] %-18s skip (already at %s)\n' "$name" "$rev_short"
			return 0
		elif [[ "$INSPECT_STATUS" == "unmanaged" && "$FORCE" -eq 0 ]]; then
			printf '[dry-run] %-18s skip-unmanaged (pass --force to attach git)\n' "$name"
			return 0
		elif [[ "$INSPECT_STATUS" != "missing" ]]; then
			action="sync"
		fi
		printf '[dry-run] %-18s %-12s rev=%-12s dest=%s\n' "$name" "$action" "$rev_short" "$repo_dir"
		printf '          url=%s\n' "$url"
		if [[ "$sparse" == "." ]]; then
			printf '          sparse=(full shallow checkout)\n'
		else
			build_sparse_patterns "$sparse"
			printf '          sparse(--no-cone)=%s\n' "${SPARSE_PATTERNS[*]}"
		fi
		return 0
	fi

	# Already up-to-date pinned SHA
	if [[ "$INSPECT_STATUS" == "ok" ]] && is_sha40 "$rev" && [[ "$FORCE" -eq 0 ]]; then
		printf '[skip] %-18s already at %s\n' "$name" "$rev_short"
		return 0
	fi

	if [[ "$INSPECT_STATUS" == "unmanaged" && "$FORCE" -eq 0 ]]; then
		printf '[warn] %-18s exists without .git (skipping; pass --force to attach git)\n' "$name" >&2
		return 0
	fi

	printf '[fetch] %-17s %s @ %s\n' "$name" "$url" "$rev_short"

	mkdir -p "$repo_dir"
	if [[ ! -e "$repo_dir/.git" ]]; then
		git -C "$repo_dir" init -q
	fi

	if git -C "$repo_dir" remote get-url origin >/dev/null 2>&1; then
		git -C "$repo_dir" remote set-url origin "$url"
	else
		git -C "$repo_dir" remote add origin "$url"
	fi

	# Configure sparse checkout before fetching so blobless fetch only downloads needed files.
	if [[ "$sparse" == "." ]]; then
		if [[ "$(git -C "$repo_dir" config --bool core.sparseCheckout 2>/dev/null || echo false)" == "true" ]]; then
			git -C "$repo_dir" sparse-checkout disable
		fi
	else
		build_sparse_patterns "$sparse"
		git -C "$repo_dir" sparse-checkout init --no-cone
		git -C "$repo_dir" sparse-checkout set --no-cone "${SPARSE_PATTERNS[@]}"
	fi

	# Fetch pinned commit or ref with graceful fallbacks for older/stricter git servers.
	local checkout_ref="FETCH_HEAD"
	if git -C "$repo_dir" fetch -q --depth 1 --filter=blob:none --no-tags origin "$rev" 2>/dev/null; then
		checkout_ref="FETCH_HEAD"
	elif git -C "$repo_dir" fetch -q --depth 1 --no-tags origin "$rev" 2>/dev/null; then
		checkout_ref="FETCH_HEAD"
	else
		git -C "$repo_dir" fetch -q --filter=blob:none --no-tags origin
		checkout_ref="$rev"
	fi

	if [[ "$FORCE" -eq 1 ]]; then
		git -C "$repo_dir" checkout -q --force --detach "$checkout_ref"
	else
		git -C "$repo_dir" checkout -q --detach "$checkout_ref"
	fi

	local actual_sha
	actual_sha="$(git -C "$repo_dir" rev-parse HEAD)"
	if is_sha40 "$rev" && [[ "$actual_sha" != "$rev" ]]; then
		printf '[fail] %-18s expected %s, got %s\n' "$name" "$rev" "$actual_sha" >&2
		return 1
	fi

	printf '[ok]   %-18s checked out %s\n' "$name" "${actual_sha:0:12}"
}

if [[ "$DRY_RUN" -eq 1 || "$JOBS" -le 1 || "${#SELECTED_INDICES[@]}" -le 1 ]]; then
	failures=0
	for idx in "${SELECTED_INDICES[@]}"; do
		if ! fetch_one "$idx"; then
			failures=$((failures + 1))
		fi
	done
	if [[ "$failures" -gt 0 ]]; then
		echo "error: $failures reference(s) failed to fetch" >&2
		exit 1
	fi
	exit 0
fi

# Bounded parallel execution (Bash 3.2+ compatible, zero temp files)
mkdir -p "$DEST_DIR"
ACTIVE_PIDS=()
ACTIVE_NAMES=()
failures=0

reap_finished() {
	local next_pids=()
	local next_names=()
	local i p n
	for ((i = 0; i < ${#ACTIVE_PIDS[@]}; i++)); do
		p="${ACTIVE_PIDS[$i]}"
		n="${ACTIVE_NAMES[$i]}"
		if kill -0 "$p" 2>/dev/null; then
			next_pids+=("$p")
			next_names+=("$n")
		else
			if ! wait "$p"; then
				printf '[fail] %-18s worker exited with error\n' "$n" >&2
				failures=$((failures + 1))
			fi
		fi
	done
	ACTIVE_PIDS=("${next_pids[@]+"${next_pids[@]}"}")
	ACTIVE_NAMES=("${next_names[@]+"${next_names[@]}"}")
}

for idx in "${SELECTED_INDICES[@]}"; do
	while [[ "${#ACTIVE_PIDS[@]}" -ge "$JOBS" ]]; do
		reap_finished
		if [[ "${#ACTIVE_PIDS[@]}" -ge "$JOBS" ]]; then
			sleep 0.1
		fi
	done

	(fetch_one "$idx") &
	ACTIVE_PIDS+=("$!")
	ACTIVE_NAMES+=("${M_NAMES[$idx]}")
done

# Wait for remaining workers
for ((i = 0; i < ${#ACTIVE_PIDS[@]}; i++)); do
	p="${ACTIVE_PIDS[$i]}"
	n="${ACTIVE_NAMES[$i]}"
	if ! wait "$p"; then
		printf '[fail] %-18s worker exited with error\n' "$n" >&2
		failures=$((failures + 1))
	fi
done

if [[ "$failures" -gt 0 ]]; then
	echo "error: $failures reference(s) failed to fetch" >&2
	exit 1
fi
