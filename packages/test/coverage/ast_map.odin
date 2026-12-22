#+vet explicit-allocators
package test_coverage

import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import "mimir:arena"
import "mimir:ast"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"
import astro "../../astro"
import svelte "../../svelte"

// Half-open UTF-8 byte span [start, end) in an original source file.
Ast_Span :: struct {
	start: u32,
	end:   u32,
}

// Execution scope tag distinguishing V8's `<static_initializer>` vs `<instance_members_initializer>`
// ranges, which share the identical class-body span `{ ... }` in V8 precise coverage (P1-1).
Ast_Site_Scope :: enum u8 {
	Normal         = 0,
	Class_Static   = 1,
	Class_Instance = 2,
}

// Executable statement site extracted from an original JS/TS/JSX/TSX/Svelte/Astro AST.
Ast_Stmt_Site :: struct {
	span:       Ast_Span,       // Tight fallback lookup span (never bleeds into nested function bodies)
	probe_byte: u32,            // Primary executable UTF-8 byte offset
	line:       u32,            // 1-based start line in original source
	end_line:   u32,            // 1-based end line in original source
	scope:      Ast_Site_Scope, // Disambiguates static vs instance class initializer statements
}

Ast_Branch_Kind :: enum u8 {
	If             = 0,
	Conditional    = 1,
	Logical        = 2,
	Switch         = 3,
	Default_Param  = 4,
	Optional_Chain = 5,
}

// Single arm of a branch construct (e.g. `then`, `else`, implicit `else`, `case`, RHS of `&&`/`||`/`??`, optional chain).
Ast_Branch_Arm :: struct {
	span:        Ast_Span, // Tight fallback lookup span inside this arm
	probe_byte:  u32,      // Primary executable UTF-8 byte offset inside this arm
	line:        u32,      // 1-based start line of this arm
	is_implicit: bool,     // True for implicit `else` / nullish short-circuit arm (hit iff parent_count > arm0_count)
	ignored:     bool,     // True if excluded by an inline ignore directive (excluded from both hit and total)
}

// Executable branch construct with 1+ arms extracted from the original AST.
Ast_Branch_Site :: struct {
	span:         Ast_Span,       // Enclosing construct header span (e.g. `if (cond)`)
	parent_probe: u32,            // Byte offset carrying parent execution count (used for implicit arms)
	line:         u32,            // 1-based line of the branch construct
	kind:         Ast_Branch_Kind,
	scope:        Ast_Site_Scope, // Disambiguates static vs instance class initializer branches
	arms:         []Ast_Branch_Arm,
}

// Executable function/method/arrow site extracted from the original AST.
Ast_Func_Site :: struct {
	name:       string,
	decl_span:  Ast_Span, // Full function/method/arrow span (starting at `function`/method/arrow, excluding `export`)
	body_span:  Ast_Span, // Body `{ ... }` or concise arrow expression span
	probe_span: Ast_Span, // Tight body lookup span
	probe_byte: u32,      // Primary byte offset inside function body
	line:       u32,      // 1-based declaration line
	end_line:   u32,      // 1-based end line
}

// Half-open UTF-8 byte range [start, end) excluded by inline coverage ignore directives.
Ignore_Range :: struct {
	start: u32,
	end:   u32,
}

// Compact arena-owned coverage site table for one original workspace source file.
Ast_Cov_Sites :: struct {
	source_text:   string,
	stmts:         []Ast_Stmt_Site,
	branches:      []Ast_Branch_Site,
	funcs:         []Ast_Func_Site,
	ignore_ranges: []Ignore_Range,
	line_starts:   []u32, // 0-based line -> UTF-8 byte start offset
	is_ascii:      bool,
	valid:         bool,
}

// Disjoint, sorted original-file byte interval carrying a merged V8 execution count.
Orig_Cov_Range :: struct {
	start: u32,
	end:   u32,
	count: u64,
}

@(private = "file")
_MAX_AST_WALK_DEPTH :: u32(256)

// Extracts exact executable statements, branches, functions, and inline ignore ranges
// from `source_text` (supporting `.js`/`.mjs`/`.cjs`/`.jsx`/`.ts`/`.mts`/`.cts`/`.tsx`,
// `.svelte` `<script>` + `<script module>`, and `.astro` frontmatter) into arena `a`.
// Optional `reuse_parse_arena` avoids per-file VM arena mmap/munmap overhead on batch workloads.
// Returns `(sites, false)` cleanly if parsing fails fatally so callers can fall back gracefully.
@(require_results)
extract_ast_cov_sites :: proc(
	a: ^arena.Arena,
	source_text: string,
	path: string,
	scratch_alloc: mem.Allocator,
	reuse_parse_arena: ^arena.Arena = nil,
) -> (
	sites: Ast_Cov_Sites,
	ok: bool,
) {
	if a == nil || len(source_text) == 0 {
		return {}, false
	}

	desc, desc_ok := source.descriptor_from_path(path)
	if !desc_ok {
		desc = source.descriptor_js(.Unambiguous)
	}

	// Build compact line start table in `a` and clone source_text into `a`.
	src_clone, sc_err := arena.alloc_string(a, source_text)
	if sc_err != nil {
		return {}, false
	}
	line_starts, is_ascii, ls_ok := _build_orig_line_starts(a, src_clone, scratch_alloc)
	if !ls_ok {
		return {}, false
	}

	// TypeScript declaration files (`.d.ts`/`.d.mts`/`.d.cts`) contain zero executable runtime code.
	if source.descriptor_is_dts(desc) {
		return Ast_Cov_Sites{
			source_text = src_clone,
			line_starts = line_starts,
			is_ascii    = is_ascii,
			valid       = true,
		}, true
	}

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, path, src_clone, desc)
	if sf_err != nil {
		return {}, false
	}

	local_parse_arena: arena.Arena
	parse_arena := reuse_parse_arena
	if parse_arena == nil {
		if aerr := arena.init(&local_parse_arena, arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = 4 * mem.Megabyte,
			commit_size  = 128 * mem.Kilobyte,
		}); aerr != nil {
			return {}, false
		}
		parse_arena = &local_parse_arena
	} else {
		arena.reset(parse_arena)
	}
	defer if reuse_parse_arena == nil {
		arena.destroy(&local_parse_arena)
	}

	progs, p_err := make([dynamic]^ast.Program, 0, 2, scratch_alloc)
	if p_err != .None {
		return {}, false
	}
	defer delete(progs)

	#partial switch desc.extension {
	case .Svelte:
		sres := svelte.parse(parse_arena, &sf, nil, svelte.Parse_Options{
			allow_async         = true,
			loose               = true,
			parse_scripts       = true,
			parse_styles        = false,
			parse_inline_styles = false,
		})
		if sres.doc == nil || sres.oom_hit {
			return {}, false
		}
		if sres.doc.module_script != nil && sres.doc.module_script.parsed &&
		   sres.doc.module_script.parse.program != nil && !sres.doc.module_script.parse.has_fatal_error {
			_, _ = append(&progs, sres.doc.module_script.parse.program)
		}
		if sres.doc.instance_script != nil && sres.doc.instance_script.parsed &&
		   sres.doc.instance_script.parse.program != nil && !sres.doc.instance_script.parse.has_fatal_error {
			_, _ = append(&progs, sres.doc.instance_script.parse.program)
		}
		for extra in sres.doc.extra_scripts {
			if extra != nil && extra.parsed && extra.parse.program != nil && !extra.parse.has_fatal_error {
				_, _ = append(&progs, extra.parse.program)
			}
		}

	case .Astro:
		ares := astro.parse(parse_arena, &sf, nil, astro.Parse_Options{
			loose               = true,
			parse_frontmatter   = true,
			parse_expressions   = false,
			parse_scripts       = false,
			parse_styles        = false,
			parse_inline_styles = false,
		})
		if ares.doc == nil || ares.oom_hit {
			return {}, false
		}
		if ares.doc.frontmatter != nil && ares.doc.frontmatter.program != nil {
			_, _ = append(&progs, ares.doc.frontmatter.program)
		}

	case:
		pres := parser.parse(parse_arena, &sf, nil, parser.Parse_Options{
			skip_module_record    = true,
			skip_regex_validation = true,
			recovery_mode         = .Fail_Fast,
		})
		if pres.has_errors || pres.has_fatal_error || pres.program == nil {
			return {}, false
		}
		_, _ = append(&progs, pres.program)
	}

	ext := _Ast_Extractor{
		out_arena   = a,
		alloc       = scratch_alloc,
		source_text = src_clone,
		line_starts = line_starts,
		stmts       = make([dynamic]Ast_Stmt_Site, 0, 32, scratch_alloc),
		branches    = make([dynamic]Ast_Branch_Site, 0, 16, scratch_alloc),
		funcs       = make([dynamic]Ast_Func_Site, 0, 16, scratch_alloc),
		ign_ranges  = make([dynamic]Ignore_Range, 0, 8, scratch_alloc),
		point_igns  = make([dynamic]_Point_Ignore, 0, 8, scratch_alloc),
	}
	defer {
		delete(ext.stmts)
		delete(ext.branches)
		delete(ext.funcs)
		delete(ext.ign_ranges)
		delete(ext.point_igns)
	}

	for prog in progs {
		if prog == nil {
			continue
		}
		_collect_ignore_directives(&ext, prog)
		_walk_program_body(&ext, prog)
	}

	sites = Ast_Cov_Sites{
		source_text = src_clone,
		line_starts = line_starts,
		is_ascii    = is_ascii,
		valid       = true,
	}
	if len(ext.stmts) > 0 {
		if cloned, cerr := arena.alloc_slice_clone(a, ext.stmts[:]); cerr == nil {
			sites.stmts = cloned
		} else {
			return {}, false
		}
	}
	if len(ext.branches) > 0 {
		if cloned, cerr := arena.alloc_slice_clone(a, ext.branches[:]); cerr == nil {
			sites.branches = cloned
		} else {
			return {}, false
		}
	}
	if len(ext.funcs) > 0 {
		if cloned, cerr := arena.alloc_slice_clone(a, ext.funcs[:]); cerr == nil {
			sites.funcs = cloned
		} else {
			return {}, false
		}
	}
	if len(ext.ign_ranges) > 0 {
		if cloned, cerr := arena.alloc_slice_clone(a, ext.ign_ranges[:]); cerr == nil {
			sites.ignore_ranges = cloned
		} else {
			return {}, false
		}
	}
	return sites, true
}

// =============================================================================
// Coordinate Conversion & O(R log R) Orig_Cov_Range Normalization / Lookup
// =============================================================================

// Converts a UTF-8 byte offset in `sites.source_text` to a 1-based line number in O(log L).
@(require_results)
orig_byte_to_line_1based :: proc "contextless" (sites: ^Ast_Cov_Sites, byte_off: u32) -> u32 {
	if sites == nil || len(sites.line_starts) == 0 {
		return 1
	}
	return _byte_to_line_0based(sites.line_starts, byte_off) + 1
}

// Converts a 0-based `(line_0based, col_u16_0based)` SourceMap coordinate to a UTF-8 byte offset.
@(require_results)
orig_line_col_to_byte :: proc "contextless" (
	sites: ^Ast_Cov_Sites,
	line_0based: u32,
	col_u16_0based: u32,
) -> u32 {
	if sites == nil || len(sites.line_starts) == 0 {
		return 0
	}
	text_len := u32(len(sites.source_text))
	if int(line_0based) >= len(sites.line_starts) {
		return text_len
	}
	start := sites.line_starts[line_0based]
	end := sites.line_starts[line_0based + 1] if int(line_0based) + 1 < len(sites.line_starts) else text_len
	// Strip trailing line break from line end.
	if end > start && sites.source_text[end - 1] == '\n' {
		end -= 1
		if end > start && sites.source_text[end - 1] == '\r' {
			end -= 1
		}
	} else if end > start && sites.source_text[end - 1] == '\r' {
		end -= 1
	}

	if sites.is_ascii {
		return min(start + col_u16_0based, end)
	}

	u16_col: u32 = 0
	pos := int(start)
	limit := int(end)
	for pos < limit {
		if u16_col >= col_u16_0based {
			return u32(pos)
		}
		b := sites.source_text[pos]
		if b < 0x80 {
			u16_col += 1
			pos += 1
			continue
		}
		r, sz := utf8.decode_rune_in_string(sites.source_text[pos:limit])
		if sz <= 0 {
			pos += 1
			u16_col += 1
			continue
		}
		u16_col += 2 if r > 0xffff else 1
		pos += sz
	}
	return end
}

// Returns the exclusive UTF-8 byte end (excluding line break) of `line_0based`.
@(require_results)
orig_line_end_byte :: proc "contextless" (sites: ^Ast_Cov_Sites, line_0based: u32) -> u32 {
	if sites == nil || len(sites.line_starts) == 0 {
		return 0
	}
	text_len := u32(len(sites.source_text))
	if int(line_0based) >= len(sites.line_starts) {
		return text_len
	}
	start := sites.line_starts[line_0based]
	end := sites.line_starts[line_0based + 1] if int(line_0based) + 1 < len(sites.line_starts) else text_len
	if end > start && sites.source_text[end - 1] == '\n' {
		end -= 1
		if end > start && sites.source_text[end - 1] == '\r' {
			end -= 1
		}
	} else if end > start && sites.source_text[end - 1] == '\r' {
		end -= 1
	}
	return end
}

// Returns the UTF-16 code-unit length (excluding line break) of `line_0based` in `sites.source_text`.
@(require_results)
orig_line_u16_len :: proc "contextless" (sites: ^Ast_Cov_Sites, line_0based: u32) -> u32 {
	if sites == nil || len(sites.line_starts) == 0 || int(line_0based) >= len(sites.line_starts) {
		return 0
	}
	start := sites.line_starts[line_0based]
	end := orig_line_end_byte(sites, line_0based)
	if end <= start {
		return 0
	}
	if sites.is_ascii {
		return end - start
	}
	u16_len: u32 = 0
	pos := int(start)
	limit := int(end)
	for pos < limit {
		b := sites.source_text[pos]
		if b < 0x80 {
			u16_len += 1
			pos += 1
			continue
		}
		r, sz := utf8.decode_rune_in_string(sites.source_text[pos:limit])
		if sz <= 0 {
			pos += 1
			u16_len += 1
			continue
		}
		u16_len += 2 if r > 0xffff else 1
		pos += sz
	}
	return u16_len
}

// Flattens possibly-overlapping `raw` intervals from a single script group into a strictly
// sorted, disjoint, coalesced slice in O(R log R) time.
// P0-5: Always selects the narrowest active interval (`min(end - start)`, tie-breaking on lowest
// `count` so coverage holes win over equal-width covering segments), handling non-nested partial
// overlaps accurately. Caller owns returned slice on `alloc`.
@(require_results)
normalize_orig_cov_ranges :: proc(
	raw: []Orig_Cov_Range,
	alloc: mem.Allocator,
) -> (
	flat: []Orig_Cov_Range,
	ok: bool,
) {
	if len(raw) == 0 {
		return nil, true
	}

	// Fast path: already strictly sorted and disjoint (e.g., untransformed JS without sourcemap).
	already_disjoint := true
	for i in 0 ..< len(raw) {
		if raw[i].end <= raw[i].start {
			already_disjoint = false
			break
		}
		if i > 0 && raw[i].start < raw[i - 1].end {
			already_disjoint = false
			break
		}
	}
	if already_disjoint {
		out, oerr := make([dynamic]Orig_Cov_Range, 0, len(raw), alloc)
		if oerr != .None {
			return nil, false
		}
		for r in raw {
			if len(out) > 0 && out[len(out) - 1].end == r.start && out[len(out) - 1].count == r.count {
				out[len(out) - 1].end = r.end
			} else {
				_, _ = append(&out, r)
			}
		}
		return out[:], true
	}

	// General O(R log R) sweep with narrowest-active selection across arbitrary overlaps.
	sorted, serr := make([dynamic]Orig_Cov_Range, 0, len(raw), alloc)
	if serr != .None {
		return nil, false
	}
	defer delete(sorted)

	pts, perr := make([dynamic]u32, 0, len(raw) * 2, alloc)
	if perr != .None {
		return nil, false
	}
	defer delete(pts)

	for r in raw {
		if r.end <= r.start {
			continue
		}
		_, _ = append(&sorted, r)
		_, _ = append(&pts, r.start)
		_, _ = append(&pts, r.end)
	}
	if len(sorted) == 0 || len(pts) < 2 {
		return nil, true
	}

	slice.sort_by(sorted[:], proc(a, b: Orig_Cov_Range) -> bool {
		if a.start != b.start {
			return a.start < b.start
		}
		return a.end > b.end
	})

	// Deduplicate identical `(start, end)` spans keeping lowest count if a hole exists,
	// or wait: identical `(start, end)` from 2 generated pieces mapping to the same original token
	// keeps max count when executed on either path.
	dedup_n := 1
	for i in 1 ..< len(sorted) {
		prev := &sorted[dedup_n - 1]
		cur := sorted[i]
		if cur.start == prev.start && cur.end == prev.end {
			if cur.count > prev.count {
				prev.count = cur.count
			}
		} else {
			sorted[dedup_n] = cur
			dedup_n += 1
		}
	}
	rs := sorted[:dedup_n]

	slice.sort(pts[:])
	uniq_n := 1
	for i in 1 ..< len(pts) {
		if pts[i] != pts[uniq_n - 1] {
			pts[uniq_n] = pts[i]
			uniq_n += 1
		}
	}
	u_pts := pts[:uniq_n]

	active, act_err := make([dynamic]Orig_Cov_Range, 0, 16, alloc)
	if act_err != .None {
		return nil, false
	}
	defer delete(active)

	out, oerr := make([dynamic]Orig_Cov_Range, 0, len(u_pts), alloc)
	if oerr != .None {
		return nil, false
	}

	cursor := 0
	for seg_i in 0 ..< len(u_pts) - 1 {
		seg_s := u_pts[seg_i]
		seg_e := u_pts[seg_i + 1]
		if seg_e <= seg_s {
			continue
		}
		// Compact expired intervals in place (handles non-nested partial overlaps cleanly!).
		w := 0
		for r in active {
			if r.end > seg_s {
				active[w] = r
				w += 1
			}
		}
		resize(&active, w)

		for cursor < len(rs) && rs[cursor].start <= seg_s {
			if rs[cursor].end > seg_s {
				_, _ = append(&active, rs[cursor])
			}
			cursor += 1
		}
		if len(active) == 0 {
			continue
		}

		// Pick the narrowest active interval (tie-breaking on lowest count to preserve holes!).
		best := active[0]
		best_len := best.end - best.start
		for ai in 1 ..< len(active) {
			cand := active[ai]
			cand_len := cand.end - cand.start
			if cand_len < best_len || (cand_len == best_len && cand.count < best.count) {
				best = cand
				best_len = cand_len
			}
		}

		cnt := best.count
		if len(out) > 0 && out[len(out) - 1].end == seg_s && out[len(out) - 1].count == cnt {
			out[len(out) - 1].end = seg_e
		} else {
			_, _ = append(&out, Orig_Cov_Range{start = seg_s, end = seg_e, count = cnt})
		}
	}
	return out[:], true
}

// Exact point lookup in sorted, disjoint `ranges`: returns `(count, true)` iff `byte_off` is covered.
@(require_results)
lookup_orig_byte_count :: proc "contextless" (
	ranges: []Orig_Cov_Range,
	byte_off: u32,
) -> (
	count: u64,
	found: bool,
) {
	lo := 0
	hi := len(ranges)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		r := ranges[mid]
		if byte_off < r.start {
			hi = mid
		} else if byte_off >= r.end {
			lo = mid + 1
		} else {
			return r.count, true
		}
	}
	return 0, false
}

// Resolves hit count for an AST site `(span, probe_byte)` in O(log R):
// 1. Exact binary-search point lookup at `probe_byte`.
// 2. Only when `probe_byte` lands in an unmapped sourcemap gap (`found == false`),
//    falls back to the first interval overlapping `[span.start, span.end)`.
@(require_results)
lookup_site_count :: proc "contextless" (
	ranges: []Orig_Cov_Range,
	span: Ast_Span,
	probe_byte: u32,
) -> (
	count: u64,
	found: bool,
) {
	if c, ok := lookup_orig_byte_count(ranges, probe_byte); ok {
		return c, true
	}
	if len(ranges) == 0 || span.end <= span.start {
		return 0, false
	}
	lo := 0
	hi := len(ranges)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if ranges[mid].end <= span.start {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo < len(ranges) && ranges[lo].start < span.end {
		return ranges[lo].count, true
	}
	return 0, false
}

// =============================================================================
// Internal AST Site Extractor & Inline Ignore Directive Scanner
// =============================================================================

@(private = "file")
_Point_Ignore_Kind :: enum u8 {
	Next_Node   = 0,
	Ignore_If   = 1,
	Ignore_Else = 2,
}

@(private = "file")
_Point_Ignore :: struct {
	target_byte: u32,
	kind:        _Point_Ignore_Kind,
}

@(private = "file")
_Ast_Extractor :: struct {
	out_arena:   ^arena.Arena,
	alloc:       mem.Allocator,
	source_text: string,
	line_starts: []u32,
	stmts:       [dynamic]Ast_Stmt_Site,
	branches:    [dynamic]Ast_Branch_Site,
	funcs:       [dynamic]Ast_Func_Site,
	ign_ranges:  [dynamic]Ignore_Range,
	point_igns:  [dynamic]_Point_Ignore,
	cur_scope:   Ast_Site_Scope,
	depth:       u32,
}

@(private = "file", require_results)
_build_orig_line_starts :: proc(
	a: ^arena.Arena,
	text: string,
	scratch_alloc: mem.Allocator,
) -> (
	starts: []u32,
	is_ascii: bool,
	ok: bool,
) {
	dyn, err := make([dynamic]u32, 0, len(text) / 40 + 16, scratch_alloc)
	if err != .None {
		return nil, true, false
	}
	defer delete(dyn)

	_, _ = append(&dyn, 0)
	ascii := true
	n := len(text)
	i := 0
	for i < n {
		b := text[i]
		if b >= 0x80 {
			ascii = false
		}
		if b == '\n' {
			i += 1
			_, _ = append(&dyn, u32(i))
		} else if b == '\r' {
			if i + 1 < n && text[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
			_, _ = append(&dyn, u32(i))
		} else {
			i += 1
		}
	}

	cloned, cerr := arena.alloc_slice_clone(a, dyn[:])
	if cerr != nil {
		return nil, ascii, false
	}
	return cloned, ascii, true
}

@(private = "file", require_results)
_byte_to_line_0based :: proc "contextless" (line_starts: []u32, byte_off: u32) -> u32 {
	if len(line_starts) == 0 {
		return 0
	}
	lo: u32 = 0
	hi := u32(len(line_starts))
	for lo + 1 < hi {
		mid := lo + (hi - lo) / 2
		if line_starts[mid] <= byte_off {
			lo = mid
		} else {
			hi = mid
		}
	}
	return lo
}

@(private = "file", require_results)
_line_1based :: #force_inline proc "contextless" (ext: ^_Ast_Extractor, byte_off: u32) -> u32 {
	return _byte_to_line_0based(ext.line_starts, byte_off) + 1
}

@(private = "file", require_results)
_span_end_line_1based :: #force_inline proc "contextless" (ext: ^_Ast_Extractor, s: sp.Span) -> u32 {
	if s.end > s.start {
		return _byte_to_line_0based(ext.line_starts, s.end - 1) + 1
	}
	return _byte_to_line_0based(ext.line_starts, s.start) + 1
}

// =============================================================================
// Comment Scanning for Coverage Ignore Directives
// =============================================================================

@(private = "file")
_Directive_Kind :: enum u8 {
	None = 0,
	Start,
	Stop,
	Next_Node,
	Next_Lines,
	Ignore_If,
	Ignore_Else,
	Ignore_File,
}

@(private = "file")
_collect_ignore_directives :: proc(ext: ^_Ast_Extractor, prog: ^ast.Program) {
	if prog == nil || len(prog.comments) == 0 {
		return
	}
	text := ext.source_text
	text_len := u32(len(text))

	open_start: u32 = 0
	in_ignore_block := false

	for c, idx in prog.comments {
		if !sp.is_valid(c.content_span) || c.content_span.end > text_len {
			continue
		}
		raw := text[c.content_span.start:c.content_span.end]
		kind, line_count := _parse_comment_ignore_directive(raw)
		switch kind {
		case .None:
			continue

		case .Ignore_File:
			_, _ = append(&ext.ign_ranges, Ignore_Range{start = 0, end = text_len})

		case .Start:
			if !in_ignore_block {
				open_start = c.span.start
				in_ignore_block = true
			}

		case .Stop:
			if in_ignore_block {
				_, _ = append(&ext.ign_ranges, Ignore_Range{start = open_start, end = c.span.end})
				in_ignore_block = false
			}

		case .Next_Lines:
			end_byte := c.span.end - 1 if c.span.end > c.span.start else c.span.start
			end_line := _byte_to_line_0based(ext.line_starts, end_byte)
			first_ign_line := end_line + 1
			if int(first_ign_line) < len(ext.line_starts) {
				start_b := ext.line_starts[first_ign_line]
				after_line := first_ign_line + line_count
				end_b := ext.line_starts[after_line] if int(after_line) < len(ext.line_starts) else text_len
				if end_b > start_b {
					_, _ = append(&ext.ign_ranges, Ignore_Range{start = start_b, end = end_b})
				}
			}

		case .Next_Node:
			target := _skip_trivia_to_node_target(text, c.span.end, prog.comments, idx, skip_branch_ops = true)
			if target < text_len {
				_, _ = append(&ext.point_igns, _Point_Ignore{target_byte = target, kind = .Next_Node})
			}

		case .Ignore_If:
			target := _skip_trivia_to_node_target(text, c.span.end, prog.comments, idx, skip_branch_ops = false)
			if target < text_len {
				_, _ = append(&ext.point_igns, _Point_Ignore{target_byte = target, kind = .Ignore_If})
			}

		case .Ignore_Else:
			// Handle BOTH `/* istanbul ignore else */ if (...)` AND `if (...) {} /* istanbul ignore else */ else {}`.
			raw_target := _skip_trivia_to_node_target(text, c.span.end, prog.comments, idx, skip_branch_ops = false)
			if raw_target < text_len {
				if _match_keyword_at(text, raw_target, "else") {
					after_else := _skip_trivia_to_node_target(text, raw_target + 4, prog.comments, idx, skip_branch_ops = false)
					if after_else < text_len {
						_, _ = append(&ext.point_igns, _Point_Ignore{target_byte = after_else, kind = .Next_Node})
					}
				} else {
					_, _ = append(&ext.point_igns, _Point_Ignore{target_byte = raw_target, kind = .Ignore_Else})
				}
			}
		}
	}

	if in_ignore_block {
		end_b := prog.span.end if (sp.is_valid(prog.span) && prog.span.end <= text_len) else text_len
		if end_b > open_start {
			_, _ = append(&ext.ign_ranges, Ignore_Range{start = open_start, end = end_b})
		}
	}

	if len(ext.ign_ranges) > 1 {
		slice.sort_by(ext.ign_ranges[:], proc(a, b: Ignore_Range) -> bool {
			if a.start != b.start {
				return a.start < b.start
			}
			return a.end < b.end
		})
	}
	if len(ext.point_igns) > 1 {
		slice.sort_by(ext.point_igns[:], proc(a, b: _Point_Ignore) -> bool {
			if a.target_byte != b.target_byte {
				return a.target_byte < b.target_byte
			}
			return u8(a.kind) < u8(b.kind)
		})
	}
}

@(private = "file", require_results)
_parse_comment_ignore_directive :: proc(raw: string) -> (kind: _Directive_Kind, count: u32) {
	s := strings.trim_space(raw)
	if len(s) == 0 {
		return .None, 0
	}

	// Tokenize up to 4 whitespace-separated ASCII words.
	toks: [4]string
	ntoks := 0
	i := 0
	for i < len(s) && ntoks < 4 {
		for i < len(s) && _is_ascii_ws(s[i]) {
			i += 1
		}
		start := i
		for i < len(s) && !_is_ascii_ws(s[i]) {
			i += 1
		}
		if i > start {
			toks[ntoks] = s[start:i]
			ntoks += 1
		}
	}
	if ntoks == 0 {
		return .None, 0
	}

	// `mimir-cov-ignore-*` single-token directives (stripping trailing `:` / `,` / `;`).
	kw0 := _strip_trailing_directive_punct(toks[0])
	if _ascii_eq_ci(kw0, "mimir-cov-ignore-next-line") {
		return .Next_Lines, 1
	}
	if _ascii_eq_ci(kw0, "mimir-cov-ignore-start") {
		return .Start, 0
	}
	if _ascii_eq_ci(kw0, "mimir-cov-ignore-end") || _ascii_eq_ci(kw0, "mimir-cov-ignore-stop") {
		return .Stop, 0
	}

	if ntoks < 3 || !_ascii_eq_ci(toks[1], "ignore") {
		return .None, 0
	}

	kw2 := _strip_trailing_directive_punct(toks[2])

	// `v8 ignore ...` / `c8 ignore ...` (supports start/stop/end/next [N]/if/else/file).
	if _ascii_eq_ci(kw0, "v8") || _ascii_eq_ci(kw0, "c8") {
		if _ascii_eq_ci(kw2, "start") {
			return .Start, 0
		}
		if _ascii_eq_ci(kw2, "stop") || _ascii_eq_ci(kw2, "end") {
			return .Stop, 0
		}
		if _ascii_eq_ci(kw2, "next") {
			if ntoks >= 4 {
				if n, ok := _parse_positive_u32(_strip_trailing_directive_punct(toks[3])); ok {
					return .Next_Lines, n
				}
			}
			return .Next_Node, 0
		}
		if _ascii_eq_ci(kw2, "if") {
			return .Ignore_If, 0
		}
		if _ascii_eq_ci(kw2, "else") {
			return .Ignore_Else, 0
		}
		if _ascii_eq_ci(kw2, "file") {
			return .Ignore_File, 0
		}
		return .None, 0
	}

	// `istanbul ignore ...`
	if _ascii_eq_ci(kw0, "istanbul") {
		if _ascii_eq_ci(kw2, "next") {
			return .Next_Node, 0
		}
		if _ascii_eq_ci(kw2, "if") {
			return .Ignore_If, 0
		}
		if _ascii_eq_ci(kw2, "else") {
			return .Ignore_Else, 0
		}
		if _ascii_eq_ci(kw2, "file") {
			return .Ignore_File, 0
		}
		return .None, 0
	}

	return .None, 0
}

@(private = "file", require_results)
_strip_trailing_directive_punct :: proc "contextless" (s: string) -> string {
	end := len(s)
	for end > 0 {
		ch := s[end - 1]
		if ch == ':' || ch == ',' || ch == ';' {
			end -= 1
		} else {
			break
		}
	}
	return s[:end]
}

@(private = "file", require_results)
_skip_trivia_to_node_target :: proc "contextless" (
	text: string,
	start_pos: u32,
	comments: []ast.Comment,
	comment_idx: int,
	skip_branch_ops: bool,
) -> u32 {
	pos := start_pos
	n := u32(len(text))
	c_idx := comment_idx + 1

	// Skip whitespace and adjacent comments (advancing `c_idx` past any already-passed comments).
	for pos < n {
		for pos < n && _is_ascii_ws(text[pos]) {
			pos += 1
		}
		for c_idx < len(comments) && comments[c_idx].span.end <= pos {
			c_idx += 1
		}
		if c_idx < len(comments) && comments[c_idx].span.start == pos {
			pos = comments[c_idx].span.end
			c_idx += 1
			continue
		}
		break
	}

	if !skip_branch_ops || pos >= n {
		return pos
	}

	// Allow `/* v8 ignore next */ else { ... }`, `/* v8 ignore next */ finally { ... }`,
	// `a /* v8 ignore next */ || b`, `a /* v8 ignore next */ ?.b`, etc.
	advanced := false
	if _match_keyword_at(text, pos, "else") {
		pos += 4
		advanced = true
	} else if _match_keyword_at(text, pos, "finally") {
		pos += 7
		advanced = true
	} else if pos + 1 < n && ((text[pos] == '&' && text[pos + 1] == '&') ||
	                          (text[pos] == '|' && text[pos + 1] == '|') ||
	                          (text[pos] == '?' && text[pos + 1] == '?') ||
	                          (text[pos] == '?' && text[pos + 1] == '.')) {
		pos += 2
		advanced = true
	} else if text[pos] == '?' || text[pos] == ':' {
		pos += 1
		advanced = true
	}

	if advanced {
		for pos < n {
			for pos < n && _is_ascii_ws(text[pos]) {
				pos += 1
			}
			for c_idx < len(comments) && comments[c_idx].span.end <= pos {
				c_idx += 1
			}
			if c_idx < len(comments) && comments[c_idx].span.start == pos {
				pos = comments[c_idx].span.end
				c_idx += 1
				continue
			}
			break
		}
	}
	return pos
}

@(private = "file", require_results)
_match_keyword_at :: proc "contextless" (text: string, pos: u32, kw: string) -> bool {
	end := int(pos) + len(kw)
	if end > len(text) {
		return false
	}
	if text[pos:end] != kw {
		return false
	}
	if end < len(text) {
		ch := text[end]
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
		   (ch >= '0' && ch <= '9') || ch == '_' || ch == '$' {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_is_ascii_ws :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\r' || b == '\n' || b == '\v' || b == '\f'
}

@(private = "file", require_results)
_ascii_eq_ci :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		ca := a[i]
		cb := b[i]
		if ca >= 'A' && ca <= 'Z' {
			ca += 'a' - 'A'
		}
		if cb >= 'A' && cb <= 'Z' {
			cb += 'a' - 'A'
		}
		if ca != cb {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_parse_positive_u32 :: proc "contextless" (s: string) -> (val: u32, ok: bool) {
	if len(s) == 0 {
		return 0, false
	}
	acc: u64 = 0
	for i in 0 ..< len(s) {
		b := s[i]
		if b < '0' || b > '9' {
			return 0, false
		}
		acc = acc * 10 + u64(b - '0')
		if acc > 100_000 {
			return 0, false
		}
	}
	if acc == 0 {
		return 0, false
	}
	return u32(acc), true
}

@(private = "file", require_results)
_byte_in_ignore_ranges :: proc "contextless" (ext: ^_Ast_Extractor, byte_off: u32) -> bool {
	ranges := ext.ign_ranges[:]
	if len(ranges) == 0 {
		return false
	}
	// Binary search for first range with `r.start > byte_off`, then scan backward for overlapping range.
	lo := 0
	hi := len(ranges)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if ranges[mid].start <= byte_off {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	for i := lo - 1; i >= 0; i -= 1 {
		if ranges[i].end > byte_off {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_has_point_ignore :: proc "contextless" (
	ext: ^_Ast_Extractor,
	byte_off: u32,
	kind: _Point_Ignore_Kind,
) -> bool {
	igns := ext.point_igns[:]
	if len(igns) == 0 {
		return false
	}
	lo := 0
	hi := len(igns)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if igns[mid].target_byte < byte_off {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	for i := lo; i < len(igns) && igns[i].target_byte == byte_off; i += 1 {
		if igns[i].kind == kind {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_node_ignored :: #force_inline proc "contextless" (ext: ^_Ast_Extractor, start_byte: u32) -> bool {
	return _byte_in_ignore_ranges(ext, start_byte) || _has_point_ignore(ext, start_byte, .Next_Node)
}

// =============================================================================
// AST Walking & Site Extraction
// =============================================================================

@(private = "file")
_emit_stmt :: proc(ext: ^_Ast_Extractor, probe_span: Ast_Span, probe_byte: u32, full_span: sp.Span) {
	if !sp.is_valid(full_span) || full_span.end <= full_span.start {
		return
	}
	if _is_node_ignored(ext, full_span.start) {
		return
	}
	ps := probe_span
	if ps.end <= ps.start {
		ps = Ast_Span{start = full_span.start, end = full_span.end}
	}
	_, _ = append(&ext.stmts, Ast_Stmt_Site{
		span       = ps,
		probe_byte = probe_byte,
		line       = _line_1based(ext, full_span.start),
		end_line   = _span_end_line_1based(ext, full_span),
		scope      = ext.cur_scope,
	})
}

@(private = "file")
_emit_branch :: proc(
	ext: ^_Ast_Extractor,
	span: Ast_Span,
	parent_probe: u32,
	line: u32,
	kind: Ast_Branch_Kind,
	arms: []Ast_Branch_Arm,
) {
	if cloned_arms, cerr := arena.alloc_slice_clone(ext.out_arena, arms); cerr == nil {
		_, _ = append(&ext.branches, Ast_Branch_Site{
			span         = span,
			parent_probe = parent_probe,
			line         = line,
			kind         = kind,
			scope        = ext.cur_scope,
			arms         = cloned_arms,
		})
	}
}

@(private = "file")
_walk_program_body :: proc(ext: ^_Ast_Extractor, prog: ^ast.Program) {
	if prog == nil {
		return
	}
	for s in prog.body {
		_walk_stmt(ext, s)
	}
}

@(private = "file")
_walk_stmt :: proc(ext: ^_Ast_Extractor, stmt: ast.Stmt) {
	if stmt == nil || ext.depth >= _MAX_AST_WALK_DEPTH {
		return
	}
	s_span := ast.stmt_span(stmt)
	if !sp.is_valid(s_span) || _is_node_ignored(ext, s_span.start) {
		return
	}
	ext.depth += 1
	defer ext.depth -= 1

	switch n in stmt {
	case ^ast.Invalid_Stmt,
	     ^ast.Empty_Stmt,
	     ^ast.Ts_Interface_Declaration,
	     ^ast.Ts_Type_Alias_Declaration,
	     ^ast.Import_Declaration,
	     ^ast.Export_Named_Declaration,
	     ^ast.Export_From_Declaration,
	     ^ast.Export_All_Declaration,
	     ^ast.Ts_Namespace_Export_Declaration:
		return

	case ^ast.Block_Stmt:
		if n == nil {
			return
		}
		for child in n.body {
			_walk_stmt(ext, child)
		}

	case ^ast.Labeled_Stmt:
		if n == nil {
			return
		}
		_walk_stmt(ext, n.body)

	case ^ast.Expr_Stmt:
		if n == nil {
			return
		}
		pb, ps := _expr_stmt_probe(n)
		_emit_stmt(ext, ps, pb, n.span)
		_walk_expr(ext, n.expression, "")

	case ^ast.Variable_Declaration:
		if n == nil || n.declare {
			return
		}
		for &d in n.declarations {
			if d.init == nil {
				continue
			}
			if _is_node_ignored(ext, d.span.start) {
				continue
			}
			inferred := _binding_ident_name(d.binding)
			pb, ps := _var_declarator_probe(&d)
			_emit_stmt(ext, ps, pb, d.span)
			_walk_binding_pattern(ext, d.binding)
			_walk_expr(ext, d.init, inferred)
		}

	case ^ast.Return_Stmt:
		if n == nil {
			return
		}
		pb := n.span.start
		ps := Ast_Span{n.span.start, n.span.end}
		if n.argument != nil {
			pb, ps = _expr_probe_avoiding_fn_body(n.span, n.argument)
		}
		_emit_stmt(ext, ps, pb, n.span)
		if n.argument != nil {
			_walk_expr(ext, n.argument, "")
		}

	case ^ast.Throw_Stmt:
		if n == nil {
			return
		}
		_emit_stmt(ext, Ast_Span{n.span.start, n.span.end}, n.span.start, n.span)
		_walk_expr(ext, n.argument, "")

	case ^ast.Break_Stmt:
		if n == nil {
			return
		}
		_emit_stmt(ext, Ast_Span{n.span.start, n.span.end}, n.span.start, n.span)

	case ^ast.Continue_Stmt:
		if n == nil {
			return
		}
		_emit_stmt(ext, Ast_Span{n.span.start, n.span.end}, n.span.start, n.span)

	case ^ast.Debugger_Stmt:
		if n == nil {
			return
		}
		_emit_stmt(ext, Ast_Span{n.span.start, n.span.end}, n.span.start, n.span)

	case ^ast.If_Stmt:
		if n == nil {
			return
		}
		test_sp := ast.expr_span(n.test)
		hdr_end := test_sp.end if sp.is_valid(test_sp) else n.span.end
		parent_pb := test_sp.start if sp.is_valid(test_sp) else n.span.start
		hdr_span := Ast_Span{start = n.span.start, end = max(hdr_end, n.span.start + 1)}

		_emit_stmt(ext, hdr_span, parent_pb, sp.from_bounds(n.span.start, hdr_span.end))
		_walk_expr(ext, n.test, "")

		ignore_if := _has_point_ignore(ext, n.span.start, .Ignore_If)
		ignore_else := _has_point_ignore(ext, n.span.start, .Ignore_Else)

		cons_sp := ast.stmt_span(n.consequent)
		cons_ignored := ignore_if || (sp.is_valid(cons_sp) && _is_node_ignored(ext, cons_sp.start))
		cons_pb, cons_ps := _stmt_arm_probe(n.consequent)
		cons_line := _line_1based(ext, cons_sp.start if sp.is_valid(cons_sp) else n.span.start)

		arm0 := Ast_Branch_Arm{
			span       = cons_ps,
			probe_byte = cons_pb,
			line       = cons_line,
			ignored    = cons_ignored,
		}

		arm1: Ast_Branch_Arm
		alt_ignored := ignore_else
		if n.alternate != nil {
			alt_sp := ast.stmt_span(n.alternate)
			if sp.is_valid(alt_sp) && _is_node_ignored(ext, alt_sp.start) {
				alt_ignored = true
			}
			alt_pb, alt_ps := _stmt_arm_probe(n.alternate)
			arm1 = Ast_Branch_Arm{
				span       = alt_ps,
				probe_byte = alt_pb,
				line       = _line_1based(ext, alt_sp.start if sp.is_valid(alt_sp) else n.span.start),
				ignored    = alt_ignored,
			}
		} else {
			arm1 = Ast_Branch_Arm{
				span        = hdr_span,
				probe_byte  = parent_pb,
				line        = _line_1based(ext, n.span.start),
				is_implicit = true,
				ignored     = alt_ignored,
			}
		}

		if !arm0.ignored || !arm1.ignored {
			arms_buf := [2]Ast_Branch_Arm{arm0, arm1}
			_emit_branch(ext, hdr_span, parent_pb, _line_1based(ext, n.span.start), .If, arms_buf[:])
		}

		if !cons_ignored {
			_walk_stmt(ext, n.consequent)
		}
		if n.alternate != nil && !alt_ignored {
			_walk_stmt(ext, n.alternate)
		}

	case ^ast.Switch_Stmt:
		if n == nil {
			return
		}
		disc_sp := ast.expr_span(n.discriminant)
		hdr_end := disc_sp.end if sp.is_valid(disc_sp) else n.span.end
		parent_pb := disc_sp.start if sp.is_valid(disc_sp) else n.span.start
		hdr_span := Ast_Span{start = n.span.start, end = max(hdr_end, n.span.start + 1)}

		_emit_stmt(ext, hdr_span, parent_pb, sp.from_bounds(n.span.start, hdr_span.end))
		_walk_expr(ext, n.discriminant, "")

		if len(n.cases) > 0 {
			arms_dyn, aerr := make([dynamic]Ast_Branch_Arm, 0, len(n.cases), ext.alloc)
			if aerr == .None {
				defer delete(arms_dyn)
				any_active := false
				for sc in n.cases {
					if sc == nil {
						continue
					}
					c_ign := _is_node_ignored(ext, sc.span.start)
					c_pb, c_ps := _switch_case_probe(sc)
					_, _ = append(&arms_dyn, Ast_Branch_Arm{
						span       = c_ps,
						probe_byte = c_pb,
						line       = _line_1based(ext, sc.span.start),
						ignored    = c_ign,
					})
					if !c_ign {
						any_active = true
						if sc.test != nil {
							_walk_expr(ext, sc.test, "")
						}
						for cs in sc.consequent {
							_walk_stmt(ext, cs)
						}
					}
				}
				if any_active && len(arms_dyn) > 0 {
					_emit_branch(ext, hdr_span, parent_pb, _line_1based(ext, n.span.start), .Switch, arms_dyn[:])
				}
			}
		}

	case ^ast.While_Stmt:
		if n == nil {
			return
		}
		test_sp := ast.expr_span(n.test)
		hdr_end := test_sp.end if sp.is_valid(test_sp) else n.span.end
		pb := test_sp.start if sp.is_valid(test_sp) else n.span.start
		_emit_stmt(ext, Ast_Span{n.span.start, max(hdr_end, n.span.start + 1)}, pb, sp.from_bounds(n.span.start, max(hdr_end, n.span.start + 1)))
		_walk_expr(ext, n.test, "")
		_walk_stmt(ext, n.body)

	case ^ast.Do_While_Stmt:
		if n == nil {
			return
		}
		pb := n.span.start
		_emit_stmt(ext, Ast_Span{n.span.start, min(n.span.start + 2, n.span.end)}, pb, sp.from_bounds(n.span.start, min(n.span.start + 2, n.span.end)))
		_walk_stmt(ext, n.body)
		_walk_expr(ext, n.test, "")

	case ^ast.For_Stmt:
		if n == nil {
			return
		}
		body_sp := ast.stmt_span(n.body)
		hdr_end := body_sp.start if (sp.is_valid(body_sp) && body_sp.start > n.span.start) else n.span.end
		_emit_stmt(ext, Ast_Span{n.span.start, hdr_end}, n.span.start, sp.from_bounds(n.span.start, hdr_end))
		switch init_v in n.init {
		case ^ast.Variable_Declaration:
			if init_v != nil && !init_v.declare {
				for &d in init_v.declarations {
					_walk_binding_pattern(ext, d.binding)
					if d.init != nil {
						_walk_expr(ext, d.init, _binding_ident_name(d.binding))
					}
				}
			}
		case ast.Expr:
			_walk_expr(ext, init_v, "")
		}
		if n.test != nil {
			_walk_expr(ext, n.test, "")
		}
		if n.update != nil {
			_walk_expr(ext, n.update, "")
		}
		_walk_stmt(ext, n.body)

	case ^ast.For_In_Stmt:
		if n == nil {
			return
		}
		r_sp := ast.expr_span(n.right)
		hdr_end := r_sp.end if sp.is_valid(r_sp) else n.span.end
		pb := r_sp.start if sp.is_valid(r_sp) else n.span.start
		_emit_stmt(ext, Ast_Span{n.span.start, max(hdr_end, n.span.start + 1)}, pb, sp.from_bounds(n.span.start, max(hdr_end, n.span.start + 1)))
		switch lv in n.left {
		case ^ast.Variable_Declaration:
			if lv != nil {
				for &d in lv.declarations {
					_walk_binding_pattern(ext, d.binding)
					if d.init != nil {
						_walk_expr(ext, d.init, "")
					}
				}
			}
		case ast.Assign_Target:
			_walk_assign_target(ext, lv)
		}
		_walk_expr(ext, n.right, "")
		_walk_stmt(ext, n.body)

	case ^ast.For_Of_Stmt:
		if n == nil {
			return
		}
		r_sp := ast.expr_span(n.right)
		hdr_end := r_sp.end if sp.is_valid(r_sp) else n.span.end
		pb := r_sp.start if sp.is_valid(r_sp) else n.span.start
		_emit_stmt(ext, Ast_Span{n.span.start, max(hdr_end, n.span.start + 1)}, pb, sp.from_bounds(n.span.start, max(hdr_end, n.span.start + 1)))
		switch lv in n.left {
		case ^ast.Variable_Declaration:
			if lv != nil {
				for &d in lv.declarations {
					_walk_binding_pattern(ext, d.binding)
					if d.init != nil {
						_walk_expr(ext, d.init, "")
					}
				}
			}
		case ast.Assign_Target:
			_walk_assign_target(ext, lv)
		}
		_walk_expr(ext, n.right, "")
		_walk_stmt(ext, n.body)

	case ^ast.Try_Stmt:
		if n == nil {
			return
		}
		hdr_end := n.block.span.start + 1 if (n.block != nil && n.block.span.start >= n.span.start) else n.span.end
		pb := n.span.start
		if n.block != nil && len(n.block.body) > 0 {
			if f_pb, f_ok := _first_exec_stmt_probe(n.block.body); f_ok {
				pb = f_pb
			}
		}
		_emit_stmt(ext, Ast_Span{n.span.start, min(hdr_end, n.span.end)}, pb, sp.from_bounds(n.span.start, min(hdr_end, n.span.end)))
		if n.block != nil {
			_walk_stmt(ext, n.block)
		}
		if n.handler != nil && !_is_node_ignored(ext, n.handler.span.start) {
			if n.handler.param != nil {
				_walk_binding_pattern(ext, n.handler.param.pattern)
			}
			if n.handler.body != nil && !_is_node_ignored(ext, n.handler.body.span.start) {
				_walk_stmt(ext, n.handler.body)
			}
		}
		if n.finalizer != nil && !_is_node_ignored(ext, n.finalizer.span.start) {
			_walk_stmt(ext, n.finalizer)
		}

	case ^ast.With_Stmt:
		if n == nil {
			return
		}
		o_sp := ast.expr_span(n.object)
		hdr_end := o_sp.end if sp.is_valid(o_sp) else n.span.end
		pb := o_sp.start if sp.is_valid(o_sp) else n.span.start
		_emit_stmt(ext, Ast_Span{n.span.start, max(hdr_end, n.span.start + 1)}, pb, sp.from_bounds(n.span.start, max(hdr_end, n.span.start + 1)))
		_walk_expr(ext, n.object, "")
		_walk_stmt(ext, n.body)

	case ^ast.Function_Node:
		_extract_function_node(ext, n, "", n.span)

	case ^ast.Class_Node:
		_extract_class_node(ext, n)

	case ^ast.Ts_Enum_Declaration:
		if n == nil || n.declare || n.is_const {
			return
		}
		_emit_stmt(ext, Ast_Span{n.span.start, n.span.end}, n.span.start, n.span)
		if n.body != nil {
			for m in n.body.members {
				if m != nil && m.initializer != nil {
					_walk_expr(ext, m.initializer, "")
				}
			}
		}

	case ^ast.Ts_Module_Declaration:
		if n == nil || n.declare {
			return
		}
		_walk_ts_module_body(ext, n.body)

	case ^ast.Ts_Import_Equals_Declaration:
		if n == nil || n.import_kind == .Type {
			return
		}
		_emit_stmt(ext, Ast_Span{n.span.start, n.span.end}, n.span.start, n.span)

	case ^ast.Export_Declaration:
		if n == nil || n.export_kind == .Type {
			return
		}
		_walk_stmt(ext, ast.decl_to_stmt(n.declaration))

	case ^ast.Export_Default_Declaration:
		if n == nil {
			return
		}
		switch d in n.declaration {
		case ^ast.Function_Node:
			if d != nil {
				_extract_function_node(ext, d, "default", d.span)
			}
		case ^ast.Class_Node:
			_extract_class_node(ext, d)
		case ^ast.Ts_Interface_Declaration:
			return
		case ast.Expr:
			if d != nil {
				pb, ps := _expr_probe_avoiding_fn_body(n.span, d)
				_emit_stmt(ext, ps, pb, n.span)
				_walk_expr(ext, d, "default")
			}
		}

	case ^ast.Ts_Export_Assignment:
		if n == nil {
			return
		}
		pb, ps := _expr_probe_avoiding_fn_body(n.span, n.expression)
		_emit_stmt(ext, ps, pb, n.span)
		_walk_expr(ext, n.expression, "")
	}
}

@(private = "file")
_walk_ts_module_body :: proc(ext: ^_Ast_Extractor, body: ast.Ts_Module_Decl_Body) {
	if ext.depth >= _MAX_AST_WALK_DEPTH {
		return
	}
	switch b in body {
	case ^ast.Ts_Module_Declaration:
		if b != nil && !b.declare {
			ext.depth += 1
			_walk_ts_module_body(ext, b.body)
			ext.depth -= 1
		}
	case ^ast.Ts_Module_Block:
		if b != nil {
			for s in b.body {
				_walk_stmt(ext, s)
			}
		}
	}
}

@(private = "file")
_extract_function_node :: proc(
	ext: ^_Ast_Extractor,
	fn: ^ast.Function_Node,
	inferred_name: string,
	decl_span: sp.Span,
) {
	if fn == nil || fn.body == nil {
		return
	}
	if .Declare in fn.flags || fn.kind == .TS_Declare_Function || fn.kind == .TS_Empty_Body_Function {
		return
	}
	if _is_node_ignored(ext, decl_span.start) || _is_node_ignored(ext, fn.span.start) {
		return
	}

	raw_name := ""
	if fn.name != nil && len(fn.name.name) > 0 {
		raw_name = fn.name.name
	} else if len(inferred_name) > 0 {
		raw_name = inferred_name
	} else {
		raw_name = "(anonymous)"
	}
	name_a, _ := arena.alloc_string(ext.out_arena, raw_name)

	body_sp := fn.body.span
	pb, ps := _function_body_probe(fn.body)

	_, _ = append(&ext.funcs, Ast_Func_Site{
		name       = name_a,
		decl_span  = Ast_Span{decl_span.start, decl_span.end},
		body_span  = Ast_Span{body_sp.start, body_sp.end},
		probe_span = ps,
		probe_byte = pb,
		line       = _line_1based(ext, decl_span.start),
		end_line   = _span_end_line_1based(ext, decl_span),
	})

	prev_scope := ext.cur_scope
	ext.cur_scope = .Normal
	defer ext.cur_scope = prev_scope

	_walk_formal_params(ext, fn.params)
	for s in fn.body.statements {
		_walk_stmt(ext, s)
	}
}

@(private = "file")
_extract_arrow_function :: proc(
	ext: ^_Ast_Extractor,
	arrow: ^ast.Arrow_Function_Expr,
	inferred_name: string,
) {
	if arrow == nil {
		return
	}
	if _is_node_ignored(ext, arrow.span.start) {
		return
	}

	raw_name := inferred_name if len(inferred_name) > 0 else "(anonymous)"
	name_a, _ := arena.alloc_string(ext.out_arena, raw_name)

	body_sp := ast.arrow_body_span(arrow.body)
	pb: u32
	ps: Ast_Span
	is_curried_fn := false

	switch b in arrow.body {
	case ^ast.Function_Body:
		pb, ps = _function_body_probe(b)
	case ast.Expr:
		inner := ast.expr_without_parens(b)
		_, is_nested_arrow := inner.(^ast.Arrow_Function_Expr)
		_, is_nested_fn := inner.(^ast.Function_Node)
		if is_nested_arrow || is_nested_fn {
			is_curried_fn = true
			pb = arrow.span.start
			ps = Ast_Span{arrow.span.start, max(body_sp.start, arrow.span.start + 1)}
		} else {
			pb = body_sp.start
			ps = Ast_Span{body_sp.start, body_sp.end}
		}
	}

	_, _ = append(&ext.funcs, Ast_Func_Site{
		name       = name_a,
		decl_span  = Ast_Span{arrow.span.start, arrow.span.end},
		body_span  = Ast_Span{body_sp.start, body_sp.end},
		probe_span = ps,
		probe_byte = pb,
		line       = _line_1based(ext, arrow.span.start),
		end_line   = _span_end_line_1based(ext, arrow.span),
	})

	prev_scope := ext.cur_scope
	ext.cur_scope = .Normal
	defer ext.cur_scope = prev_scope

	_walk_formal_params(ext, arrow.params)

	switch b in arrow.body {
	case ^ast.Function_Body:
		if b != nil {
			for s in b.statements {
				_walk_stmt(ext, s)
			}
		}
	case ast.Expr:
		if b != nil {
			expr_sp := ast.expr_span(b)
			if is_curried_fn {
				// P1-2: Probe outer curried arrow span (before inner uncalled arrow range starts!).
				_emit_stmt(ext, ps, pb, expr_sp)
			} else {
				epb, eps := _expr_probe_avoiding_fn_body(expr_sp, b)
				_emit_stmt(ext, eps, epb, expr_sp)
			}
			_walk_expr(ext, b, "")
		}
	}
}

@(private = "file")
_extract_class_node :: proc(ext: ^_Ast_Extractor, cls: ^ast.Class_Node) {
	if cls == nil || .Declare in cls.flags {
		return
	}
	if _is_node_ignored(ext, cls.span.start) {
		return
	}
	for dec in cls.decorators {
		if dec != nil {
			_walk_expr(ext, dec.expression, "")
		}
	}
	if cls.super_class != nil {
		_walk_expr(ext, cls.super_class, "")
	}
	if cls.body == nil {
		return
	}

	for elem in cls.body.body {
		switch m in elem {
		case ^ast.Method_Definition:
			if m == nil || .Abstract in m.flags || .Declare in m.flags {
				continue
			}
			if _is_node_ignored(ext, m.span.start) {
				continue
			}
			for dec in m.decorators {
				if dec != nil {
					_walk_expr(ext, dec.expression, "")
				}
			}
			if .Computed in m.flags {
				if kexpr, ok := ast.property_key_as_expr(m.key); ok {
					_walk_expr(ext, kexpr, "")
				}
			}
			mname := _method_display_name(ext.out_arena, m.kind, m.key, ext.alloc)
			_extract_function_node(ext, m.value, mname, m.span)

		case ^ast.Property_Definition:
			if m == nil || .Abstract in m.flags || .Declare in m.flags {
				continue
			}
			if _is_node_ignored(ext, m.span.start) {
				continue
			}
			for dec in m.decorators {
				if dec != nil {
					_walk_expr(ext, dec.expression, "")
				}
			}
			if .Computed in m.flags {
				if kexpr, ok := ast.property_key_as_expr(m.key); ok {
					_walk_expr(ext, kexpr, "")
				}
			}
			if m.value != nil {
				fname := _property_key_name(m.key)
				pb, ps := _expr_probe_avoiding_fn_body(m.span, m.value)
				prev_scope := ext.cur_scope
				ext.cur_scope = .Class_Static if (.Static in m.flags) else .Class_Instance
				_emit_stmt(ext, ps, pb, m.span)
				_walk_expr(ext, m.value, fname)
				ext.cur_scope = prev_scope
			}

		case ^ast.Accessor_Property:
			if m == nil || .Abstract in m.flags || .Declare in m.flags {
				continue
			}
			if _is_node_ignored(ext, m.span.start) {
				continue
			}
			for dec in m.decorators {
				if dec != nil {
					_walk_expr(ext, dec.expression, "")
				}
			}
			if .Computed in m.flags {
				if kexpr, ok := ast.property_key_as_expr(m.key); ok {
					_walk_expr(ext, kexpr, "")
				}
			}
			if m.value != nil {
				fname := _property_key_name(m.key)
				pb, ps := _expr_probe_avoiding_fn_body(m.span, m.value)
				prev_scope := ext.cur_scope
				ext.cur_scope = .Class_Static if (.Static in m.flags) else .Class_Instance
				_emit_stmt(ext, ps, pb, m.span)
				_walk_expr(ext, m.value, fname)
				ext.cur_scope = prev_scope
			}

		case ^ast.Static_Block:
			if m == nil || _is_node_ignored(ext, m.span.start) {
				continue
			}
			prev_scope := ext.cur_scope
			ext.cur_scope = .Class_Static
			for s in m.body {
				_walk_stmt(ext, s)
			}
			ext.cur_scope = prev_scope

		case ^ast.Ts_Index_Signature:
			continue
		}
	}
}

@(private = "file")
_walk_formal_params :: proc(ext: ^_Ast_Extractor, params: ^ast.Formal_Parameters) {
	if params == nil {
		return
	}
	for &p in params.items {
		for dec in p.decorators {
			if dec != nil {
				_walk_expr(ext, dec.expression, "")
			}
		}
		_walk_binding_pattern(ext, p.pattern)
		// P0-3: Native V8 Ignition does not emit block coverage counters for JS default parameter
		// initializers; do not emit phantom Default_Param branches, while still walking `p.initializer`
		// so nested V8-tracked branches/functions inside defaults (e.g. `a = x || y`, `cb = () => 1`) are tracked.
		if p.initializer != nil {
			init_sp := ast.expr_span(p.initializer)
			if sp.is_valid(init_sp) && !_is_node_ignored(ext, p.span.start) && !_is_node_ignored(ext, init_sp.start) {
				_walk_expr(ext, p.initializer, _binding_ident_name(p.pattern))
			}
		}
	}
	if params.rest != nil {
		for dec in params.rest.decorators {
			if dec != nil {
				_walk_expr(ext, dec.expression, "")
			}
		}
		if params.rest.rest != nil {
			_walk_binding_pattern(ext, params.rest.rest.argument)
		}
	}
}

@(private = "file")
_walk_binding_pattern :: proc(ext: ^_Ast_Extractor, pat: ast.Binding_Pattern) {
	if pat == nil || ext.depth >= _MAX_AST_WALK_DEPTH {
		return
	}
	ext.depth += 1
	defer ext.depth -= 1

	switch p in pat {
	case ^ast.Invalid_Binding, ^ast.Binding_Ident:
		return
	case ^ast.Object_Pattern:
		if p == nil {
			return
		}
		for &prop in p.properties {
			if prop.computed {
				if kexpr, ok := ast.property_key_as_expr(ast.binding_property_key(&prop)); ok {
					_walk_expr(ext, kexpr, "")
				}
			}
			_walk_binding_pattern(ext, prop.value)
		}
		if p.rest != nil {
			_walk_binding_pattern(ext, p.rest.argument)
		}
	case ^ast.Array_Pattern:
		if p == nil {
			return
		}
		for elem in p.elements {
			if bp, ok := elem.(ast.Binding_Pattern); ok {
				_walk_binding_pattern(ext, bp)
			}
		}
		if p.rest != nil {
			_walk_binding_pattern(ext, p.rest.argument)
		}
	case ^ast.Assignment_Pattern:
		if p == nil {
			return
		}
		_walk_binding_pattern(ext, p.left)
		// P0-3: Do not emit phantom Default_Param branches for destructuring defaults; still walk `p.right`.
		if p.right != nil {
			rsp := ast.expr_span(p.right)
			if sp.is_valid(rsp) && !_is_node_ignored(ext, p.span.start) && !_is_node_ignored(ext, rsp.start) {
				_walk_expr(ext, p.right, _binding_ident_name(p.left))
			}
		}
	}
}

@(private = "file")
_walk_simple_assign_target :: proc(ext: ^_Ast_Extractor, target: ast.Simple_Assign_Target) {
	if target == nil || ext.depth >= _MAX_AST_WALK_DEPTH {
		return
	}
	switch t in target {
	case ^ast.Invalid_Expr, ^ast.Ident_Ref:
		return
	case ^ast.Computed_Member_Expr:
		if t != nil {
			_walk_expr(ext, t.object, "")
			_walk_expr(ext, t.expression, "")
		}
	case ^ast.Static_Member_Expr:
		if t != nil {
			_walk_expr(ext, t.object, "")
		}
	case ^ast.Private_Field_Expr:
		if t != nil {
			_walk_expr(ext, t.object, "")
		}
	case ^ast.Ts_As_Expr:
		if t != nil {
			_walk_expr(ext, t.expression, "")
		}
	case ^ast.Ts_Satisfies_Expr:
		if t != nil {
			_walk_expr(ext, t.expression, "")
		}
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			_walk_expr(ext, t.expression, "")
		}
	case ^ast.Ts_Type_Assertion:
		if t != nil {
			_walk_expr(ext, t.expression, "")
		}
	}
}

@(private = "file")
_walk_assign_target :: proc(ext: ^_Ast_Extractor, target: ast.Assign_Target) {
	if target == nil || ext.depth >= _MAX_AST_WALK_DEPTH {
		return
	}
	ext.depth += 1
	defer ext.depth -= 1

	switch t in target {
	case ^ast.Invalid_Expr, ^ast.Ident_Ref:
		return
	case ^ast.Computed_Member_Expr:
		if t != nil {
			_walk_expr(ext, t.object, "")
			_walk_expr(ext, t.expression, "")
		}
	case ^ast.Static_Member_Expr:
		if t != nil {
			_walk_expr(ext, t.object, "")
		}
	case ^ast.Private_Field_Expr:
		if t != nil {
			_walk_expr(ext, t.object, "")
		}
	case ^ast.Ts_As_Expr:
		if t != nil {
			_walk_expr(ext, t.expression, "")
		}
	case ^ast.Ts_Satisfies_Expr:
		if t != nil {
			_walk_expr(ext, t.expression, "")
		}
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			_walk_expr(ext, t.expression, "")
		}
	case ^ast.Ts_Type_Assertion:
		if t != nil {
			_walk_expr(ext, t.expression, "")
		}
	case ^ast.Array_Assign_Target:
		if t == nil {
			return
		}
		for elem in t.elements {
			switch ev in elem {
			case ^ast.Elision:
			case ^ast.Assign_Target_With_Default:
				if ev != nil {
					_walk_assign_target(ext, ev.binding)
					_walk_expr(ext, ev.init, "")
				}
			case ast.Assign_Target:
				_walk_assign_target(ext, ev)
			}
		}
		if t.rest != nil {
			_walk_assign_target(ext, t.rest.target)
		}
	case ^ast.Object_Assign_Target:
		if t == nil {
			return
		}
		for prop in t.properties {
			switch pv in prop {
			case ^ast.Assign_Target_Property_Ident:
				if pv != nil && pv.init != nil {
					_walk_expr(ext, pv.init, "")
				}
			case ^ast.Assign_Target_Property_Property:
				if pv != nil {
					if pv.computed {
						if kexpr, ok := ast.property_key_as_expr(pv.name); ok {
							_walk_expr(ext, kexpr, "")
						}
					}
					switch bv in pv.binding {
					case ^ast.Assign_Target_With_Default:
						if bv != nil {
							_walk_assign_target(ext, bv.binding)
							_walk_expr(ext, bv.init, "")
						}
					case ast.Assign_Target:
						_walk_assign_target(ext, bv)
					}
				}
			}
		}
		if t.rest != nil {
			_walk_assign_target(ext, t.rest.target)
		}
	}
}

@(private = "file")
_walk_expr :: proc(ext: ^_Ast_Extractor, expr: ast.Expr, inferred_name: string) {
	if expr == nil || ext.depth >= _MAX_AST_WALK_DEPTH {
		return
	}
	e_span := ast.expr_span(expr)
	if !sp.is_valid(e_span) || _is_node_ignored(ext, e_span.start) {
		return
	}
	ext.depth += 1
	defer ext.depth -= 1

	switch n in expr {
	case ^ast.Invalid_Expr,
	     ^ast.Host_Expr,
	     ^ast.Boolean_Literal,
	     ^ast.Null_Literal,
	     ^ast.Numeric_Literal,
	     ^ast.BigInt_Literal,
	     ^ast.String_Literal,
	     ^ast.RegExp_Literal,
	     ^ast.Ident_Ref,
	     ^ast.This_Expr,
	     ^ast.Super_Expr,
	     ^ast.Import_Meta,
	     ^ast.New_Target:
		return

	case ^ast.Function_Node:
		_extract_function_node(ext, n, inferred_name, n.span)

	case ^ast.Arrow_Function_Expr:
		_extract_arrow_function(ext, n, inferred_name)

	case ^ast.Class_Node:
		_extract_class_node(ext, n)

	case ^ast.Conditional_Expr:
		if n == nil {
			return
		}
		_walk_expr(ext, n.test, "")

		ignore_if := _has_point_ignore(ext, n.span.start, .Ignore_If)
		ignore_else := _has_point_ignore(ext, n.span.start, .Ignore_Else)

		cons_inner := ast.expr_without_parens(n.consequent)
		alt_inner := ast.expr_without_parens(n.alternate)
		cons_sp := ast.expr_span(cons_inner)
		alt_sp := ast.expr_span(alt_inner)
		cons_raw_sp := ast.expr_span(n.consequent)
		alt_raw_sp := ast.expr_span(n.alternate)

		cons_ign := ignore_if ||
			(sp.is_valid(cons_raw_sp) && _is_node_ignored(ext, cons_raw_sp.start)) ||
			(sp.is_valid(cons_sp) && _is_node_ignored(ext, cons_sp.start))
		alt_ign := ignore_else ||
			(sp.is_valid(alt_raw_sp) && _is_node_ignored(ext, alt_raw_sp.start)) ||
			(sp.is_valid(alt_sp) && _is_node_ignored(ext, alt_sp.start))

		if !cons_ign || !alt_ign {
			arms := [2]Ast_Branch_Arm{
				{
					span       = Ast_Span{cons_sp.start, cons_sp.end},
					probe_byte = cons_sp.start,
					line       = _line_1based(ext, cons_sp.start),
					ignored    = cons_ign,
				},
				{
					span       = Ast_Span{alt_sp.start, alt_sp.end},
					probe_byte = alt_sp.start,
					line       = _line_1based(ext, alt_sp.start),
					ignored    = alt_ign,
				},
			}
			test_sp := ast.expr_span(n.test)
			_emit_branch(
				ext,
				Ast_Span{n.span.start, n.span.end},
				test_sp.start if sp.is_valid(test_sp) else n.span.start,
				_line_1based(ext, n.span.start),
				.Conditional,
				arms[:],
			)
		}

		if !cons_ign {
			_walk_expr(ext, n.consequent, "")
		}
		if !alt_ign {
			_walk_expr(ext, n.alternate, "")
		}

	case ^ast.Logical_Expr:
		if n == nil {
			return
		}
		// Flatten consecutive left-associated Logical_Expr chains with the same operator (`a || b || c` -> 3 arms).
		operands, oerr := make([dynamic]ast.Expr, 0, 4, ext.alloc)
		if oerr != .None {
			return
		}
		defer delete(operands)
		_collect_logical_chain(n, n.op, &operands)

		arms_dyn, aerr := make([dynamic]Ast_Branch_Arm, 0, len(operands), ext.alloc)
		if aerr != .None {
			return
		}
		defer delete(arms_dyn)

		any_active := false
		for op_expr in operands {
			raw_sp := ast.expr_span(op_expr)
			inner := ast.expr_without_parens(op_expr)
			in_sp := ast.expr_span(inner)
			ign := (sp.is_valid(raw_sp) && _is_node_ignored(ext, raw_sp.start)) ||
				(sp.is_valid(in_sp) && _is_node_ignored(ext, in_sp.start))
			_, _ = append(&arms_dyn, Ast_Branch_Arm{
				span       = Ast_Span{in_sp.start, in_sp.end},
				probe_byte = in_sp.start,
				line       = _line_1based(ext, in_sp.start),
				ignored    = ign,
			})
			if !ign {
				any_active = true
			}
		}

		if any_active && len(arms_dyn) > 0 {
			_emit_branch(
				ext,
				Ast_Span{n.span.start, n.span.end},
				arms_dyn[0].probe_byte,
				_line_1based(ext, n.span.start),
				.Logical,
				arms_dyn[:],
			)
		}

		for op_expr, i in operands {
			if !arms_dyn[i].ignored {
				_walk_expr(ext, op_expr, "")
			}
		}

	case ^ast.Paren_Expr:
		if n != nil {
			_walk_expr(ext, n.expression, inferred_name)
		}

	case ^ast.Array_Expr:
		if n == nil {
			return
		}
		for elem in n.elements {
			if spread, is_sp := elem.(^ast.Spread_Element); is_sp {
				if spread != nil {
					_walk_expr(ext, spread.argument, "")
				}
			} else if ex, ok := ast.array_elem_as_expr(elem); ok {
				_walk_expr(ext, ex, "")
			}
		}

	case ^ast.Object_Expr:
		if n == nil {
			return
		}
		for prop in n.properties {
			switch pv in prop {
			case ^ast.Object_Property:
				if pv == nil || _is_node_ignored(ext, pv.span.start) {
					continue
				}
				pk := ast.object_property_key(pv)
				if .Computed in pv.flags {
					if kexpr, ok := ast.property_key_as_expr(pk); ok {
						_walk_expr(ext, kexpr, "")
					}
				}
				pname := _property_key_name(pk)
				_walk_expr(ext, pv.value, pname)

			case ^ast.Object_Method_Property:
				if pv == nil || _is_node_ignored(ext, pv.span.start) {
					continue
				}
				if .Computed in pv.flags {
					if kexpr, ok := ast.property_key_as_expr(pv.key); ok {
						_walk_expr(ext, kexpr, "")
					}
				}
				mname := _obj_method_display_name(ext.out_arena, pv.kind, pv.key, ext.alloc)
				_extract_function_node(ext, pv.value, mname, pv.span)

			case ^ast.Spread_Element:
				if pv != nil {
					_walk_expr(ext, pv.argument, "")
				}
			}
		}

	case ^ast.Template_Literal:
		if n != nil {
			for ex in n.expressions {
				_walk_expr(ext, ex, "")
			}
		}

	case ^ast.Tagged_Template_Expr:
		if n != nil {
			_walk_expr(ext, n.tag, "")
			if n.quasi != nil {
				for ex in n.quasi.expressions {
					_walk_expr(ext, ex, "")
				}
			}
		}

	case ^ast.Computed_Member_Expr:
		if n != nil {
			_walk_expr(ext, n.object, "")
			if n.optional {
				expr_sp := ast.expr_span(n.expression)
				tail_start := _optional_chain_tail_start(ext.source_text, ast.expr_span(n.object).end, n.span.end)
				tail_probe := expr_sp.start if sp.is_valid(expr_sp) else tail_start
				_emit_optional_chain_branch(ext, n.span, n.object, tail_start, tail_probe)
			}
			_walk_expr(ext, n.expression, "")
		}

	case ^ast.Static_Member_Expr:
		if n != nil {
			_walk_expr(ext, n.object, "")
			if n.optional {
				tail_start := _optional_chain_tail_start(ext.source_text, ast.expr_span(n.object).end, n.span.end)
				tail_probe := n.property.span.start if sp.is_valid(n.property.span) else tail_start
				_emit_optional_chain_branch(ext, n.span, n.object, tail_start, tail_probe)
			}
		}

	case ^ast.Private_Field_Expr:
		if n != nil {
			_walk_expr(ext, n.object, "")
			if n.optional {
				tail_start := _optional_chain_tail_start(ext.source_text, ast.expr_span(n.object).end, n.span.end)
				tail_probe := n.field.span.start if (n.field != nil && sp.is_valid(n.field.span)) else tail_start
				_emit_optional_chain_branch(ext, n.span, n.object, tail_start, tail_probe)
			}
		}

	case ^ast.Call_Expr:
		if n == nil {
			return
		}
		_walk_expr(ext, n.callee, "")
		if n.optional {
			tail_start := _optional_chain_tail_start(ext.source_text, ast.expr_span(n.callee).end, n.span.end)
			_emit_optional_chain_branch(ext, n.span, n.callee, tail_start, tail_start)
		}
		for arg in n.arguments {
			if spread, is_sp := arg.(^ast.Spread_Element); is_sp {
				if spread != nil {
					_walk_expr(ext, spread.argument, "")
				}
			} else if ex, ok := ast.argument_as_expr(arg); ok {
				_walk_expr(ext, ex, "")
			}
		}

	case ^ast.New_Expr:
		if n == nil {
			return
		}
		_walk_expr(ext, n.callee, "")
		for arg in n.arguments {
			if spread, is_sp := arg.(^ast.Spread_Element); is_sp {
				if spread != nil {
					_walk_expr(ext, spread.argument, "")
				}
			} else if ex, ok := ast.argument_as_expr(arg); ok {
				_walk_expr(ext, ex, "")
			}
		}

	case ^ast.Update_Expr:
		if n != nil {
			_walk_simple_assign_target(ext, n.argument)
		}

	case ^ast.Unary_Expr:
		if n != nil {
			_walk_expr(ext, n.argument, "")
		}

	case ^ast.Binary_Expr:
		if n != nil {
			_walk_expr(ext, n.left, "")
			_walk_expr(ext, n.right, "")
		}

	case ^ast.Private_In_Expr:
		if n != nil {
			_walk_expr(ext, n.right, "")
		}

	case ^ast.Assignment_Expr:
		if n == nil {
			return
		}
		_walk_assign_target(ext, n.left)
		aname := _assign_target_name(n.left)
		_walk_expr(ext, n.right, aname)

	case ^ast.Sequence_Expr:
		if n != nil {
			for ex in n.expressions {
				_walk_expr(ext, ex, "")
			}
		}

	case ^ast.Await_Expr:
		if n != nil {
			_walk_expr(ext, n.argument, "")
		}

	case ^ast.Chain_Expr:
		if n == nil {
			return
		}
		switch ce in n.expression {
		case ^ast.Call_Expr:
			_walk_expr(ext, ce, "")
		case ^ast.Ts_Non_Null_Expr:
			_walk_expr(ext, ce, "")
		case ^ast.Computed_Member_Expr:
			_walk_expr(ext, ce, "")
		case ^ast.Static_Member_Expr:
			_walk_expr(ext, ce, "")
		case ^ast.Private_Field_Expr:
			_walk_expr(ext, ce, "")
		}

	case ^ast.Yield_Expr:
		if n != nil && n.argument != nil {
			_walk_expr(ext, n.argument, "")
		}

	case ^ast.Import_Expr:
		if n != nil {
			_walk_expr(ext, n.source, "")
			if n.options != nil {
				_walk_expr(ext, n.options, "")
			}
		}

	case ^ast.V8_Intrinsic_Expr:
		if n != nil {
			for arg in n.arguments {
				if spread, is_sp := arg.(^ast.Spread_Element); is_sp {
					if spread != nil {
						_walk_expr(ext, spread.argument, "")
					}
				} else if ex, ok := ast.argument_as_expr(arg); ok {
					_walk_expr(ext, ex, "")
				}
			}
		}

	case ^ast.Ts_As_Expr:
		if n != nil {
			_walk_expr(ext, n.expression, inferred_name)
		}

	case ^ast.Ts_Satisfies_Expr:
		if n != nil {
			_walk_expr(ext, n.expression, inferred_name)
		}

	case ^ast.Ts_Type_Assertion:
		if n != nil {
			_walk_expr(ext, n.expression, inferred_name)
		}

	case ^ast.Ts_Non_Null_Expr:
		if n != nil {
			_walk_expr(ext, n.expression, inferred_name)
		}

	case ^ast.Ts_Instantiation_Expr:
		if n != nil {
			_walk_expr(ext, n.expression, inferred_name)
		}

	case ^ast.Jsx_Element:
		_walk_jsx_element(ext, n)

	case ^ast.Jsx_Fragment:
		_walk_jsx_fragment(ext, n)
	}
}

@(private = "file")
_walk_jsx_element :: proc(ext: ^_Ast_Extractor, el: ^ast.Jsx_Element) {
	if el == nil {
		return
	}
	for attr in el.opening_element.attributes {
		switch attr.kind {
		case .Boolean, .String:
		case .Expr:
			if attr.value.expr != nil {
				_walk_expr(ext, attr.value.expr, "")
			}
		case .Element:
			_walk_jsx_element(ext, attr.value.element)
		case .Fragment:
			_walk_jsx_fragment(ext, attr.value.fragment)
		case .Spread:
			if attr.value.spread != nil {
				_walk_expr(ext, attr.value.spread.argument, "")
			}
		}
	}
	_walk_jsx_children(ext, el.children)
}

@(private = "file")
_walk_jsx_fragment :: proc(ext: ^_Ast_Extractor, frag: ^ast.Jsx_Fragment) {
	if frag == nil {
		return
	}
	_walk_jsx_children(ext, frag.children)
}

@(private = "file")
_walk_jsx_children :: proc(ext: ^_Ast_Extractor, children: []ast.Jsx_Child) {
	for c in children {
		switch c.kind {
		case .Text:
		case .Element:
			_walk_jsx_element(ext, c.payload.element)
		case .Fragment:
			_walk_jsx_fragment(ext, c.payload.fragment)
		case .Expression_Container:
			if c.payload.expr != nil {
				_walk_expr(ext, c.payload.expr, "")
			}
		case .Spread_Child:
			if c.payload.spread != nil {
				_walk_expr(ext, c.payload.spread.expression, "")
			}
		}
	}
}

@(private = "file")
_collect_logical_chain :: proc(e: ast.Expr, op: syntax.Logical_Op, out: ^[dynamic]ast.Expr) {
	inner := ast.expr_without_parens(e)
	if lg, ok := inner.(^ast.Logical_Expr); ok && lg != nil && lg.op == op {
		_collect_logical_chain(lg.left, op, out)
		_collect_logical_chain(lg.right, op, out)
		return
	}
	_, _ = append(out, e)
}

// P1-3: Locates the `?.` start offset between `base_end` and `outer_end` for an optional chain link.
@(private = "file", require_results)
_optional_chain_tail_start :: proc "contextless" (text: string, base_end, outer_end: u32) -> u32 {
	pos := base_end
	limit := min(outer_end, u32(len(text)))
	for pos < limit && _is_ascii_ws(text[pos]) {
		pos += 1
	}
	return min(pos, limit)
}

// P1-3: Resolves the probe byte carrying the execution count reaching `base` in an optional chain.
// For chained `a?.b?.c`, probing `b` (the prior link's tail) ensures `?.c` only counts hits when
// `a?.b` actually evaluated rather than short-circuiting earlier at `a`!
@(private = "file", require_results)
_optional_chain_base_probe :: proc "contextless" (text: string, base: ast.Expr) -> (probe_byte: u32, probe_span: Ast_Span) {
	inner := ast.expr_without_parens(base)
	#partial switch b in inner {
	case ^ast.Static_Member_Expr:
		if b != nil && sp.is_valid(b.property.span) {
			return b.property.span.start, Ast_Span{b.property.span.start, b.property.span.end}
		}
	case ^ast.Computed_Member_Expr:
		if b != nil {
			esp := ast.expr_span(b.expression)
			if sp.is_valid(esp) {
				return esp.start, Ast_Span{esp.start, esp.end}
			}
		}
	case ^ast.Private_Field_Expr:
		if b != nil && b.field != nil && sp.is_valid(b.field.span) {
			return b.field.span.start, Ast_Span{b.field.span.start, b.field.span.end}
		}
	case ^ast.Call_Expr:
		if b != nil && b.optional {
			ts := _optional_chain_tail_start(text, ast.expr_span(b.callee).end, b.span.end)
			return ts, Ast_Span{ts, b.span.end}
		}
	}
	bsp := ast.expr_span(base)
	if !sp.is_valid(bsp) {
		return 0, {}
	}
	return bsp.start, Ast_Span{bsp.start, bsp.end}
}

// P1-3: Emits a 2-arm `.Optional_Chain` branch site (evaluated tail arm + implicit nullish short-circuit arm).
@(private = "file")
_emit_optional_chain_branch :: proc(
	ext: ^_Ast_Extractor,
	outer_span: sp.Span,
	base: ast.Expr,
	tail_start: u32,
	tail_probe: u32,
) {
	if !sp.is_valid(outer_span) || tail_start >= outer_span.end {
		return
	}
	parent_pb, parent_sp := _optional_chain_base_probe(ext.source_text, base)
	tail_sp := Ast_Span{start = tail_start, end = outer_span.end}
	tail_ign := _is_node_ignored(ext, tail_start) || _is_node_ignored(ext, tail_probe)
	nullish_ign := _has_point_ignore(ext, outer_span.start, .Ignore_Else)

	if tail_ign && nullish_ign {
		return
	}
	arms := [2]Ast_Branch_Arm{
		{
			span       = tail_sp,
			probe_byte = tail_probe,
			line       = _line_1based(ext, tail_start),
			ignored    = tail_ign,
		},
		{
			span        = parent_sp,
			probe_byte  = parent_pb,
			line        = _line_1based(ext, tail_start),
			is_implicit = true,
			ignored     = nullish_ign,
		},
	}
	_emit_branch(ext, parent_sp, parent_pb, _line_1based(ext, tail_start), .Optional_Chain, arms[:])
}

// =============================================================================
// Representative Probe-Point Helpers
// =============================================================================

@(private = "file", require_results)
_is_hoisted_or_non_exec_stmt :: proc "contextless" (stmt: ast.Stmt) -> bool {
	if stmt == nil {
		return true
	}
	#partial switch n in stmt {
	case ^ast.Invalid_Stmt,
	     ^ast.Empty_Stmt,
	     ^ast.Function_Node,
	     ^ast.Ts_Interface_Declaration,
	     ^ast.Ts_Type_Alias_Declaration,
	     ^ast.Import_Declaration,
	     ^ast.Export_Named_Declaration,
	     ^ast.Export_From_Declaration,
	     ^ast.Export_All_Declaration,
	     ^ast.Ts_Namespace_Export_Declaration:
		return true
	case ^ast.Variable_Declaration:
		if n == nil || n.declare {
			return true
		}
		for &d in n.declarations {
			if d.init != nil {
				return false
			}
		}
		return true
	case ^ast.Class_Node:
		return n == nil || (.Declare in n.flags)
	case ^ast.Ts_Module_Declaration:
		return n == nil || n.declare
	case ^ast.Ts_Enum_Declaration:
		return n == nil || n.declare || n.is_const
	case ^ast.Ts_Import_Equals_Declaration:
		return n == nil || n.import_kind == .Type
	}
	return false
}

@(private = "file", require_results)
_first_exec_stmt_probe :: proc "contextless" (stmts: []ast.Stmt) -> (probe_byte: u32, ok: bool) {
	for s in stmts {
		if _is_hoisted_or_non_exec_stmt(s) {
			continue
		}
		pb, _ := _stmt_arm_probe(s)
		return pb, true
	}
	return 0, false
}

@(private = "file", require_results)
_function_body_probe :: proc "contextless" (body: ^ast.Function_Body) -> (probe_byte: u32, probe_span: Ast_Span) {
	if body == nil {
		return 0, {}
	}
	for s in body.statements {
		if _is_hoisted_or_non_exec_stmt(s) {
			continue
		}
		return _stmt_arm_probe(s)
	}
	// Empty body or only hoisted inner declarations: probe `{` (tightly clamped before any inner function).
	end := min(body.span.start + 1, body.span.end)
	return body.span.start, Ast_Span{start = body.span.start, end = max(end, body.span.start)}
}

@(private = "file", require_results)
_switch_case_probe :: proc "contextless" (sc: ^ast.Switch_Case) -> (probe_byte: u32, probe_span: Ast_Span) {
	if sc == nil {
		return 0, {}
	}
	for s in sc.consequent {
		if _is_hoisted_or_non_exec_stmt(s) {
			continue
		}
		return _stmt_arm_probe(s)
	}
	return sc.span.start, Ast_Span{start = sc.span.start, end = sc.span.end}
}

@(private = "file", require_results)
_stmt_arm_probe :: proc "contextless" (stmt: ast.Stmt) -> (probe_byte: u32, probe_span: Ast_Span) {
	cur := stmt
	for depth := 0; depth < 32 && cur != nil; depth += 1 {
		#partial switch n in cur {
		case ^ast.Block_Stmt:
			if n == nil {
				return 0, {}
			}
			found_child := false
			for child in n.body {
				if !_is_hoisted_or_non_exec_stmt(child) {
					cur = child
					found_child = true
					break
				}
			}
			if !found_child {
				return n.span.start, Ast_Span{start = n.span.start, end = n.span.end}
			}
			continue
		case ^ast.Labeled_Stmt:
			if n == nil {
				return 0, {}
			}
			cur = n.body
			continue
		case ^ast.If_Stmt:
			if n == nil {
				return 0, {}
			}
			tsp := ast.expr_span(n.test)
			pb := tsp.start if sp.is_valid(tsp) else n.span.start
			end := tsp.end if sp.is_valid(tsp) else n.span.end
			return pb, Ast_Span{start = n.span.start, end = max(end, n.span.start + 1)}
		case ^ast.Switch_Stmt:
			if n == nil {
				return 0, {}
			}
			dsp := ast.expr_span(n.discriminant)
			pb := dsp.start if sp.is_valid(dsp) else n.span.start
			end := dsp.end if sp.is_valid(dsp) else n.span.end
			return pb, Ast_Span{start = n.span.start, end = max(end, n.span.start + 1)}
		case ^ast.While_Stmt:
			if n == nil {
				return 0, {}
			}
			tsp := ast.expr_span(n.test)
			pb := tsp.start if sp.is_valid(tsp) else n.span.start
			end := tsp.end if sp.is_valid(tsp) else n.span.end
			return pb, Ast_Span{start = n.span.start, end = max(end, n.span.start + 1)}
		case ^ast.Variable_Declaration:
			if n != nil {
				for &d in n.declarations {
					if d.init != nil {
						return _var_declarator_probe(&d)
					}
				}
			}
		case ^ast.Expr_Stmt:
			if n != nil {
				return _expr_stmt_probe(n)
			}
		case ^ast.Return_Stmt:
			if n != nil && n.argument != nil {
				return _expr_probe_avoiding_fn_body(n.span, n.argument)
			}
		}
		s := ast.stmt_span(cur)
		if !sp.is_valid(s) {
			return 0, {}
		}
		return s.start, Ast_Span{start = s.start, end = s.end}
	}
	s := ast.stmt_span(cur)
	if !sp.is_valid(s) {
		return 0, {}
	}
	return s.start, Ast_Span{start = s.start, end = s.end}
}

@(private = "file", require_results)
_var_declarator_probe :: proc "contextless" (d: ^ast.Variable_Declarator) -> (probe_byte: u32, probe_span: Ast_Span) {
	if d == nil {
		return 0, {}
	}
	return _expr_probe_avoiding_fn_body(d.span, d.init)
}

@(private = "file", require_results)
_expr_stmt_probe :: proc "contextless" (s: ^ast.Expr_Stmt) -> (probe_byte: u32, probe_span: Ast_Span) {
	if s == nil {
		return 0, {}
	}
	return _expr_probe_avoiding_fn_body(s.span, s.expression)
}

// Clamps fallback lookup span before any direct function/arrow/class initializer body so an uncalled
// closure assigned on the RHS never masks the enclosing declaration/assignment statement's count.
@(private = "file", require_results)
_expr_probe_avoiding_fn_body :: proc "contextless" (outer: sp.Span, expr: ast.Expr) -> (probe_byte: u32, probe_span: Ast_Span) {
	if !sp.is_valid(outer) {
		return 0, {}
	}
	inner := ast.expr_without_parens(expr)
	#partial switch f in inner {
	case ^ast.Arrow_Function_Expr:
		if f != nil && f.span.start > outer.start {
			return outer.start, Ast_Span{start = outer.start, end = f.span.start}
		}
	case ^ast.Function_Node:
		if f != nil && f.span.start > outer.start {
			return outer.start, Ast_Span{start = outer.start, end = f.span.start}
		}
	case ^ast.Class_Node:
		if f != nil && f.span.start > outer.start {
			return outer.start, Ast_Span{start = outer.start, end = f.span.start}
		}
	}
	return outer.start, Ast_Span{start = outer.start, end = outer.end}
}

// =============================================================================
// Function Name Inference Helpers
// =============================================================================

@(private = "file", require_results)
_binding_ident_name :: proc "contextless" (pat: ast.Binding_Pattern) -> string {
	if id, ok := pat.(^ast.Binding_Ident); ok && id != nil {
		return id.name
	}
	return ""
}

@(private = "file", require_results)
_assign_target_name :: proc "contextless" (target: ast.Assign_Target) -> string {
	#partial switch t in target {
	case ^ast.Ident_Ref:
		return t.name if t != nil else ""
	case ^ast.Static_Member_Expr:
		return t.property.name if t != nil else ""
	}
	return ""
}

@(private = "file", require_results)
_property_key_name :: proc "contextless" (key: ast.Property_Key) -> string {
	#partial switch k in key {
	case ^ast.Ident_Name:
		return k.name if k != nil else ""
	case ^ast.Ident_Ref:
		return k.name if k != nil else ""
	case ^ast.Private_Ident:
		return k.name if k != nil else ""
	case ^ast.String_Literal:
		if k != nil && len(k.raw) >= 2 {
			return k.raw[1 : len(k.raw) - 1]
		}
	case ^ast.Numeric_Literal:
		return k.raw if k != nil else ""
	}
	return ""
}

@(private = "file", require_results)
_method_display_name :: proc(
	a: ^arena.Arena,
	kind: ast.Method_Definition_Kind,
	key: ast.Property_Key,
	scratch_alloc: mem.Allocator,
) -> string {
	if kind == .Constructor {
		return "constructor"
	}
	base := _property_key_name(key)
	if len(base) == 0 {
		return "(anonymous)"
	}
	if kind == .Get {
		joined, err := strings.concatenate({"get ", base}, scratch_alloc)
		if err != .None {
			return base
		}
		defer delete(joined, scratch_alloc)
		out, _ := arena.alloc_string(a, joined)
		return out
	}
	if kind == .Set {
		joined, err := strings.concatenate({"set ", base}, scratch_alloc)
		if err != .None {
			return base
		}
		defer delete(joined, scratch_alloc)
		out, _ := arena.alloc_string(a, joined)
		return out
	}
	return base
}

@(private = "file", require_results)
_obj_method_display_name :: proc(
	a: ^arena.Arena,
	kind: ast.Property_Kind,
	key: ast.Property_Key,
	scratch_alloc: mem.Allocator,
) -> string {
	base := _property_key_name(key)
	if len(base) == 0 {
		return "(anonymous)"
	}
	if kind == .Get {
		joined, err := strings.concatenate({"get ", base}, scratch_alloc)
		if err != .None {
			return base
		}
		defer delete(joined, scratch_alloc)
		out, _ := arena.alloc_string(a, joined)
		return out
	}
	if kind == .Set {
		joined, err := strings.concatenate({"set ", base}, scratch_alloc)
		if err != .None {
			return base
		}
		defer delete(joined, scratch_alloc)
		out, _ := arena.alloc_string(a, joined)
		return out
	}
	return base
}
