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

// Merges multiple arena-owned `Coverage_Report`s (e.g. from multi-package polyglot runs)
// into a single `Coverage_Report` rooted at `project_root`, combining duplicate `rel_path`
// entries, sorting lowest `line_pct` first, and recomputing totals.
@(require_results)
merge_coverage_reports :: proc(
	reports: []Coverage_Report,
	project_root: string,
	provider: Provider_Kind,
	alloc: mem.Allocator,
) -> (
	merged: Coverage_Report,
	err: Coverage_Error,
) {
	if !_coverage_report_init_arena(&merged, alloc) {
		return {}, .OOM
	}
	merged.provider = provider
	if merged.provider == .Unknown {
		for r in reports {
			if r.provider != .Unknown {
				merged.provider = r.provider
				break
			}
		}
	}

	canon_root, cr_ok := _canonicalize_path_alloc(project_root, alloc)
	defer if cr_ok && len(canon_root) > 0 {
		delete(canon_root, alloc)
	}
	if len(project_root) > 0 {
		pr, perr := arena.alloc_string(merged._arena, canon_root if (cr_ok && len(canon_root) > 0) else project_root)
		if perr != nil {
			coverage_report_destroy(&merged)
			return {}, .OOM
		}
		merged.project_root = pr
	}

	total_in := 0
	for r in reports {
		total_in += len(r.files)
	}
	if total_in == 0 {
		return merged, .None
	}

	// Group input files by `rel_path` while preserving deterministic insertion order.
	path_to_idx, pm_err := make(map[string]int, max(16, total_in), alloc)
	if pm_err != .None {
		coverage_report_destroy(&merged)
		return {}, .OOM
	}
	defer delete(path_to_idx)

	groups, g_err := make([dynamic][dynamic]File_Coverage, 0, total_in, alloc)
	if g_err != .None {
		coverage_report_destroy(&merged)
		return {}, .OOM
	}
	defer {
		for g in groups {
			delete(g)
		}
		delete(groups)
	}

	for r in reports {
		for fc in r.files {
			if idx, exists := path_to_idx[fc.rel_path]; exists {
				if _, aerr := append(&groups[idx], fc); aerr != .None {
					coverage_report_destroy(&merged)
					return {}, .OOM
				}
			} else {
				new_grp, ng_err := make([dynamic]File_Coverage, 0, 2, alloc)
				if ng_err != .None {
					coverage_report_destroy(&merged)
					return {}, .OOM
				}
				if _, aerr := append(&new_grp, fc); aerr != .None {
					delete(new_grp)
					coverage_report_destroy(&merged)
					return {}, .OOM
				}
				idx_new := len(groups)
				if _, aerr := append(&groups, new_grp); aerr != .None {
					delete(new_grp)
					coverage_report_destroy(&merged)
					return {}, .OOM
				}
				path_to_idx[fc.rel_path] = idx_new
			}
		}
	}

	out_files, of_err := arena.alloc_slice(merged._arena, File_Coverage, len(groups))
	if of_err != nil {
		coverage_report_destroy(&merged)
		return {}, .OOM
	}

	for g, gi in groups {
		fc, ok := _merge_file_coverage_group(merged._arena, g[:], alloc)
		if !ok {
			coverage_report_destroy(&merged)
			return {}, .OOM
		}
		out_files[gi] = fc
	}

	sort_coverage_files(out_files)
	merged.files = out_files
	merged.totals = compute_coverage_totals(merged.files)
	return merged, .None
}

@(private = "file", require_results)
_clone_file_coverage_arena :: proc(a: ^arena.Arena, src: File_Coverage) -> (dst: File_Coverage, ok: bool) {
	dst = src
	rp, e1 := arena.alloc_string(a, src.rel_path)
	if e1 != nil {
		return {}, false
	}
	dst.rel_path = rp

	if len(src.covered_lines) > 0 {
		cl, e2 := arena.alloc_slice_clone(a, src.covered_lines)
		if e2 != nil {
			return {}, false
		}
		dst.covered_lines = cl
	} else {
		dst.covered_lines = nil
	}

	if len(src.uncovered_lines) > 0 {
		ul, e3 := arena.alloc_slice_clone(a, src.uncovered_lines)
		if e3 != nil {
			return {}, false
		}
		dst.uncovered_lines = ul
	} else {
		dst.uncovered_lines = nil
	}

	if len(src.uncovered_funcs) > 0 {
		uf, e4 := arena.alloc_slice(a, Uncovered_Function, len(src.uncovered_funcs))
		if e4 != nil {
			return {}, false
		}
		for fn, i in src.uncovered_funcs {
			nm, en := arena.alloc_string(a, fn.name)
			if en != nil {
				return {}, false
			}
			uf[i] = Uncovered_Function{name = nm, line = fn.line, end_line = fn.end_line}
		}
		dst.uncovered_funcs = uf
	} else {
		dst.uncovered_funcs = nil
	}

	if len(src.uncovered_exports) > 0 {
		ue, e5 := arena.alloc_slice(a, Uncovered_Export, len(src.uncovered_exports))
		if e5 != nil {
			return {}, false
		}
		for ex, i in src.uncovered_exports {
			qn, eq := arena.alloc_string(a, ex.qualname)
			kd, ek := arena.alloc_string(a, ex.kind)
			if eq != nil || ek != nil {
				return {}, false
			}
			ue[i] = Uncovered_Export{qualname = qn, kind = kd, start_line = ex.start_line, end_line = ex.end_line}
		}
		dst.uncovered_exports = ue
	} else {
		dst.uncovered_exports = nil
	}

	return dst, true
}

@(private = "file", require_results)
_merge_file_coverage_group :: proc(
	a: ^arena.Arena,
	group: []File_Coverage,
	alloc: mem.Allocator,
) -> (
	out: File_Coverage,
	ok: bool,
) {
	if len(group) == 0 {
		return {}, false
	}
	if len(group) == 1 {
		return _clone_file_coverage_arena(a, group[0])
	}

	rp, e1 := arena.alloc_string(a, group[0].rel_path)
	if e1 != nil {
		return {}, false
	}
	out.rel_path = rp

	cov_set, ce := make(map[u32]struct{}, 64, alloc)
	if ce != .None {
		return {}, false
	}
	defer delete(cov_set)

	uncov_set, ue := make(map[u32]struct{}, 64, alloc)
	if ue != .None {
		return {}, false
	}
	defer delete(uncov_set)

	has_line_ranges := false
	max_lines_total: u32 = 0
	max_lines_hit: u32 = 0
	max_stmts_total: u32 = 0
	max_stmts_hit: u32 = 0
	max_branches_total: u32 = 0
	max_branches_hit: u32 = 0
	max_funcs_total: u32 = 0
	max_funcs_hit: u32 = 0

	for fc in group {
		if len(fc.covered_lines) > 0 || len(fc.uncovered_lines) > 0 {
			has_line_ranges = true
		}
		for r in fc.covered_lines {
			for ln := r.start; ln <= r.end; ln += 1 {
				cov_set[ln] = {}
			}
		}
		for r in fc.uncovered_lines {
			for ln := r.start; ln <= r.end; ln += 1 {
				uncov_set[ln] = {}
			}
		}
		if fc.lines_total > max_lines_total {
			max_lines_total = fc.lines_total
		}
		if fc.lines_hit > max_lines_hit {
			max_lines_hit = fc.lines_hit
		}
		if fc.stmts_total > max_stmts_total {
			max_stmts_total = fc.stmts_total
		}
		if fc.stmts_hit > max_stmts_hit {
			max_stmts_hit = fc.stmts_hit
		}
		if fc.branches_total > max_branches_total {
			max_branches_total = fc.branches_total
		}
		if fc.branches_hit > max_branches_hit {
			max_branches_hit = fc.branches_hit
		}
		if fc.funcs_total > max_funcs_total {
			max_funcs_total = fc.funcs_total
		}
		if fc.funcs_hit > max_funcs_hit {
			max_funcs_hit = fc.funcs_hit
		}
	}

	if has_line_ranges {
		cov_list, cle := make([dynamic]u32, 0, len(cov_set), alloc)
		if cle != .None {
			return {}, false
		}
		defer delete(cov_list)
		for ln in cov_set {
			_, _ = append(&cov_list, ln)
		}

		uncov_list, ule := make([dynamic]u32, 0, len(uncov_set), alloc)
		if ule != .None {
			return {}, false
		}
		defer delete(uncov_list)
		for ln in uncov_set {
			if ln not_in cov_set {
				_, _ = append(&uncov_list, ln)
			}
		}

		out.covered_lines = coalesce_line_ranges(cov_list[:], a)
		out.uncovered_lines = coalesce_line_ranges(uncov_list[:], a)
		out.lines_hit = u32(len(cov_list))
		out.lines_total = u32(len(cov_list) + len(uncov_list))
	} else {
		out.lines_total = max_lines_total
		out.lines_hit = min(max_lines_hit, max_lines_total)
	}

	// Keep an uncovered function only if it remained uncovered in EVERY report entry for this file.
	if len(group[0].uncovered_funcs) > 0 {
		kept_fns, kfe := make([dynamic]Uncovered_Function, 0, len(group[0].uncovered_funcs), alloc)
		if kfe != .None {
			return {}, false
		}
		defer delete(kept_fns)

		for cand in group[0].uncovered_funcs {
			in_all := true
			for other in group[1:] {
				found := false
				for ofn in other.uncovered_funcs {
					if ofn.line == cand.line && ofn.name == cand.name {
						found = true
						break
					}
				}
				if !found {
					in_all = false
					break
				}
			}
			if in_all {
				nm, en := arena.alloc_string(a, cand.name)
				if en != nil {
					return {}, false
				}
				_, _ = append(&kept_fns, Uncovered_Function{
					name     = nm,
					line     = cand.line,
					end_line = cand.end_line,
				})
			}
		}
		if len(kept_fns) > 0 {
			cloned_fns, cfe := arena.alloc_slice_clone(a, kept_fns[:])
			if cfe != nil {
				return {}, false
			}
			out.uncovered_funcs = cloned_fns
		}
	}

	out.stmts_total = max_stmts_total
	out.stmts_hit = min(max_stmts_hit, max_stmts_total)
	out.branches_total = max_branches_total
	out.branches_hit = min(max_branches_hit, max_branches_total)
	out.funcs_total = max_funcs_total
	if max_funcs_total >= u32(len(out.uncovered_funcs)) {
		out.funcs_hit = max(max_funcs_hit, max_funcs_total - u32(len(out.uncovered_funcs)))
		out.funcs_hit = min(out.funcs_hit, max_funcs_total)
	} else {
		out.funcs_hit = min(max_funcs_hit, max_funcs_total)
	}

	out.stmt_pct = compute_pct(out.stmts_hit, out.stmts_total)
	out.line_pct = compute_pct(out.lines_hit, out.lines_total)
	out.branch_pct = compute_pct(out.branches_hit, out.branches_total)
	out.func_pct = compute_pct(out.funcs_hit, out.funcs_total)
	return out, true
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
