#+vet explicit-allocators
package test_coverage

import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "mimir:arena"

// Anchor symbol constants retained for backwards-compatible synthetic V8 fixtures
// (live Path B captures exact post-ssrTransform scripts via V8 Debugger.getScriptSource).
MIMIR_COV_ANCHOR_NAME   :: "__mimir_cov_anchor__"
MIMIR_COV_ANCHOR_PREFIX :: "function __mimir_cov_anchor__(){}\n"
MIMIR_COV_ANCHOR_LEN    :: u32(len(MIMIR_COV_ANCHOR_PREFIX))

#assert(MIMIR_COV_ANCHOR_LEN == 34)

// Strictly informative coverage provider identifier (zero hard threshold enforcement).
Provider_Kind :: enum u8 {
	Unknown = 0,
	Vitest_V8,
	Vitest_Istanbul,
	Mimir_V8,
}

Coverage_Error :: enum u8 {
	None = 0,
	Invalid_JSON,
	Invalid_Format,
	IO_Error,
	OOM,
}

Output_Format :: enum u8 {
	Compact = 0,
	Jsonl,
}

@(rodata)
PROVIDER_KIND_NAMES := [Provider_Kind]string{
	.Unknown         = "unknown",
	.Vitest_V8       = "vitest-v8",
	.Vitest_Istanbul = "vitest-istanbul",
	.Mimir_V8        = "mimir-v8",
}

@(require_results)
provider_kind_name :: #force_inline proc "contextless" (p: Provider_Kind) -> string {
	return PROVIDER_KIND_NAMES[p]
}

// Inclusive 1-based line range (`start == end` formats as `L44`; `start < end` as `L14-29`).
Line_Range :: struct {
	start: u32,
	end:   u32,
}

// 0-hit function reported by Istanbul or V8 coverage.
Uncovered_Function :: struct {
	name:     string,
	line:     u32,
	end_line: u32,
}

// 0-hit exported symbol joined from `<cache_dir>/map/index.v1.sqlite` (default `.mimir/cache/map/index.v1.sqlite`).
Uncovered_Export :: struct {
	qualname:   string,
	kind:       string,
	start_line: u32,
	end_line:   u32,
}

// Per-file informative coverage metrics (sorted lowest `line_pct` first in `Coverage_Report`).
File_Coverage :: struct {
	rel_path:          string,
	lines_hit:         u32,
	lines_total:       u32,
	branches_hit:      u32,
	branches_total:    u32,
	funcs_hit:         u32,
	funcs_total:       u32,
	stmts_hit:         u32,
	stmts_total:       u32,
	stmt_pct:          f64,
	line_pct:          f64,
	branch_pct:        f64,
	func_pct:          f64,
	covered_lines:     []Line_Range,
	uncovered_lines:   []Line_Range,
	uncovered_funcs:   []Uncovered_Function,
	uncovered_exports: []Uncovered_Export,
}

Coverage_Totals :: struct {
	lines_hit:      u32,
	lines_total:    u32,
	branches_hit:   u32,
	branches_total: u32,
	funcs_hit:      u32,
	funcs_total:    u32,
	stmts_hit:      u32,
	stmts_total:    u32,
	stmt_pct:       f64,
	line_pct:       f64,
	branch_pct:     f64,
	func_pct:       f64,
	files_total:    int,
	files_full_100: int,
}

// Arena-owned informative coverage report; release via `coverage_report_destroy`.
Coverage_Report :: struct {
	provider:     Provider_Kind,
	project_root: string,
	files:        []File_Coverage,
	totals:       Coverage_Totals,
	map_joined:   bool,
	_arena:       ^arena.Arena,
	_alloc:       mem.Allocator,
}

@(private = "package", require_results)
_coverage_report_init_arena :: proc(rep: ^Coverage_Report, alloc: mem.Allocator) -> bool {
	a, err := new(arena.Arena, alloc)
	if err != .None {
		return false
	}
	if aerr := arena.init(a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 128 * mem.Kilobyte,
	}); aerr != nil {
		free(a, alloc)
		return false
	}
	rep._arena = a
	rep._alloc = alloc
	return true
}

// Releases all arena-backed memory owned by `rep` and zeroes `rep^`.
coverage_report_destroy :: proc(rep: ^Coverage_Report) {
	if rep == nil {
		return
	}
	if rep._arena != nil {
		arena.destroy(rep._arena)
		free(rep._arena, rep._alloc)
	}
	rep^ = {}
}

// Computes percentage `0.0..=100.0` (`100.0` when `total == 0`).
@(require_results)
compute_pct :: #force_inline proc "contextless" (hit, total: u32) -> f64 {
	if total == 0 {
		return 100.0
	}
	if hit >= total {
		return 100.0
	}
	return (f64(hit) * 100.0) / f64(total)
}

// Sorts, deduplicates, and coalesces 1-based line numbers into contiguous `Line_Range`s.
// Mutates `lines` in place for zero extra scratch allocation.
@(require_results)
coalesce_line_ranges :: proc(lines: []u32, a: ^arena.Arena) -> []Line_Range {
	if len(lines) == 0 || a == nil {
		return nil
	}
	slice.sort(lines)

	range_count := 0
	prev: u32 = 0
	have_prev := false
	for ln in lines {
		if ln == 0 {
			continue
		}
		if !have_prev {
			range_count = 1
			prev = ln
			have_prev = true
			continue
		}
		if ln == prev {
			continue
		}
		if ln == prev + 1 {
			prev = ln
			continue
		}
		range_count += 1
		prev = ln
	}
	if range_count == 0 {
		return nil
	}

	out, err := arena.alloc_slice(a, Line_Range, range_count)
	if err != nil {
		return nil
	}

	idx := -1
	for ln in lines {
		if ln == 0 {
			continue
		}
		if idx < 0 {
			idx = 0
			out[0] = Line_Range{start = ln, end = ln}
			continue
		}
		if ln <= out[idx].end {
			continue
		}
		if ln == out[idx].end + 1 {
			out[idx].end = ln
			continue
		}
		idx += 1
		out[idx] = Line_Range{start = ln, end = ln}
	}
	return out[:idx + 1]
}

// Returns true iff `line` falls within any coalesced range in `ranges` (sorted ascending).
@(require_results)
line_in_ranges :: proc "contextless" (line: u32, ranges: []Line_Range) -> bool {
	lo := 0
	hi := len(ranges)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		r := ranges[mid]
		if line < r.start {
			hi = mid
		} else if line > r.end {
			lo = mid + 1
		} else {
			return true
		}
	}
	return false
}

// Returns true iff ANY range in `ranges` (sorted ascending) overlaps `[start, end]` inclusive.
@(require_results)
any_line_in_ranges :: proc "contextless" (start, end: u32, ranges: []Line_Range) -> bool {
	if len(ranges) == 0 || end < start {
		return false
	}
	// Binary search for the first range with `r.end >= start`.
	lo := 0
	hi := len(ranges)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if ranges[mid].end < start {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo >= len(ranges) {
		return false
	}
	return ranges[lo].start <= end
}

// Sorts files lowest `line_pct` first, tie-breaking by `lines_total` descending then `rel_path` ascending.
sort_coverage_files :: proc(files: []File_Coverage) {
	if len(files) <= 1 {
		return
	}
	slice.sort_by(files, proc(a, b: File_Coverage) -> bool {
		if a.line_pct != b.line_pct {
			return a.line_pct < b.line_pct
		}
		if a.lines_total != b.lines_total {
			return a.lines_total > b.lines_total
		}
		return a.rel_path < b.rel_path
	})
}

// P1-10: Returns true iff `fc` has 100% lines, 100% statements (when tracked), 100% branches,
// AND 100% functions with zero uncovered lines/functions/exports (never hides partial-branch files!).
@(require_results)
file_is_full_100 :: #force_inline proc "contextless" (fc: File_Coverage) -> bool {
	return fc.lines_hit >= fc.lines_total &&
		(fc.stmts_total == 0 || fc.stmts_hit >= fc.stmts_total) &&
		fc.branches_hit >= fc.branches_total &&
		fc.funcs_hit >= fc.funcs_total &&
		len(fc.uncovered_lines) == 0 &&
		len(fc.uncovered_funcs) == 0 &&
		len(fc.uncovered_exports) == 0
}

// Aggregates totals across all files in `files`.
@(require_results)
compute_coverage_totals :: proc "contextless" (files: []File_Coverage) -> Coverage_Totals {
	t: Coverage_Totals
	t.files_total = len(files)
	for f in files {
		t.lines_hit += f.lines_hit
		t.lines_total += f.lines_total
		t.branches_hit += f.branches_hit
		t.branches_total += f.branches_total
		t.funcs_hit += f.funcs_hit
		t.funcs_total += f.funcs_total
		t.stmts_hit += f.stmts_hit
		t.stmts_total += f.stmts_total
		if file_is_full_100(f) {
			t.files_full_100 += 1
		}
	}
	t.stmt_pct = compute_pct(t.stmts_hit, t.stmts_total)
	t.line_pct = compute_pct(t.lines_hit, t.lines_total)
	t.branch_pct = compute_pct(t.branches_hit, t.branches_total)
	t.func_pct = compute_pct(t.funcs_hit, t.funcs_total)
	return t
}

// Canonicalizes `path` via kernel/POSIX realpath (`os.get_absolute_path`), falling back
// cleanly to `os.clean_path` when `path` does not exist on disk.
@(private = "package", require_results)
_canonicalize_path_alloc :: proc(path: string, alloc: mem.Allocator) -> (string, bool) {
	if len(path) == 0 {
		return "", true
	}
	if real, rerr := os.get_absolute_path(path, alloc); rerr == nil && len(real) > 0 {
		return real, true
	}
	cleaned, cerr := os.clean_path(path, alloc)
	if cerr != nil {
		return "", false
	}
	return cleaned, true
}

@(private = "file", require_results)
_is_win_drive_after_slash :: #force_inline proc "contextless" (s: string) -> bool {
	if len(s) < 3 || s[0] != '/' || s[2] != ':' {
		return false
	}
	ch := s[1]
	return (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z')
}

@(private = "file", require_results)
_strip_root_prefix :: proc "contextless" (norm: string, root: string) -> (string, bool) {
	if len(root) == 0 {
		return norm, false
	}
	root_end := len(root)
	for root_end > 1 && (root[root_end - 1] == '/' || root[root_end - 1] == '\\') {
		root_end -= 1
	}
	if root_end == 0 || len(norm) <= root_end || norm[root_end] != '/' {
		return norm, false
	}
	for k in 0 ..< root_end {
		rc := '/' if root[k] == '\\' else root[k]
		if norm[k] != rc {
			return norm, false
		}
	}
	return norm[root_end + 1:], true
}

// P1-2: Normalizes `raw_path` into arena `a`:
// - Strips `file://localhost/...` and `file://...`, decoding `%XX` ONLY when a URL scheme was present
//   (preserving literal filenames such as `src/100%20off.ts`).
// - Strips Vite's `/@fs/` prefix (preserving leading `/` on POSIX and removing `/` before `C:` on Windows).
// - Relativizes against both `project_root` and optional canonicalized `canon_root` (macOS `/var` -> `/private/var`).
@(require_results)
relativize_coverage_path :: proc(
	a: ^arena.Arena,
	raw_path: string,
	project_root: string,
	canon_root: string = "",
) -> string {
	if len(raw_path) == 0 || a == nil {
		return ""
	}
	p := raw_path
	is_url := false
	if strings.has_prefix(p, "file://localhost/") {
		p = p[len("file://localhost"):]
		is_url = true
	} else if strings.has_prefix(p, "file://") {
		p = p[len("file://"):]
		is_url = true
	}
	if q := strings.index_byte(p, '?'); q >= 0 {
		p = p[:q]
	}
	if strings.has_prefix(p, "/@fs/") {
		p = p[len("/@fs"):]
	}
	if _is_win_drive_after_slash(p) {
		p = p[1:]
	}

	buf, err := arena.alloc_slice(a, u8, len(p))
	if err != nil {
		return ""
	}
	w := 0
	i := 0
	for i < len(p) {
		ch := p[i]
		if is_url && ch == '%' && i + 2 < len(p) {
			hi := _hex_nibble(p[i + 1])
			lo := _hex_nibble(p[i + 2])
			if hi >= 0 && lo >= 0 {
				ch = u8((hi << 4) | lo)
				i += 3
			} else {
				i += 1
			}
		} else {
			i += 1
		}
		if ch == '\\' {
			ch = '/'
		}
		buf[w] = ch
		w += 1
	}
	norm := string(buf[:w])
	if _is_win_drive_after_slash(norm) {
		norm = norm[1:]
	}

	if rel, ok := _strip_root_prefix(norm, project_root); ok {
		return rel
	}
	if len(canon_root) > 0 && canon_root != project_root {
		if rel, ok := _strip_root_prefix(norm, canon_root); ok {
			return rel
		}
	}

	for len(norm) >= 2 && norm[0] == '.' && norm[1] == '/' {
		norm = norm[2:]
	}
	return norm
}

@(private = "file", require_results)
_hex_nibble :: #force_inline proc "contextless" (b: u8) -> int {
	switch b {
	case '0' ..= '9':
		return int(b - '0')
	case 'a' ..= 'f':
		return int(b - 'a') + 10
	case 'A' ..= 'F':
		return int(b - 'A') + 10
	}
	return -1
}
