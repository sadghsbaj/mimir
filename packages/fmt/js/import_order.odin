#+vet explicit-allocators
package fmt_js

import "core:mem"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import toml "../../toml"

// Import-order configuration diagnostic codes partitioned in formatter bucket F6100..=F6149.
IMPORT_ORDER_DIAG_CODE_MIN :: diag.Diag_Code(6100)
IMPORT_ORDER_DIAG_CODE_MAX :: diag.Diag_Code(6149)

DIAG_F_IMPORT_ORDER_UNKNOWN_KEY   :: diag.Diag_Code(6101)
DIAG_F_IMPORT_ORDER_MISSING_KEY   :: diag.Diag_Code(6102)
DIAG_F_IMPORT_ORDER_TYPE_MISMATCH :: diag.Diag_Code(6103)
DIAG_F_IMPORT_ORDER_INVALID_VALUE :: diag.Diag_Code(6104)
DIAG_F_IMPORT_ORDER_EMPTY_GROUPS  :: diag.Diag_Code(6105)
DIAG_F_IMPORT_ORDER_TOO_LARGE     :: diag.Diag_Code(6106)

#assert(IMPORT_ORDER_DIAG_CODE_MIN >= ir.FMT_DIAG_CODE_MIN && IMPORT_ORDER_DIAG_CODE_MAX <= ir.FMT_DIAG_CODE_MAX)
#assert(DIAG_F_IMPORT_ORDER_UNKNOWN_KEY   >= IMPORT_ORDER_DIAG_CODE_MIN && DIAG_F_IMPORT_ORDER_UNKNOWN_KEY   <= IMPORT_ORDER_DIAG_CODE_MAX)
#assert(DIAG_F_IMPORT_ORDER_MISSING_KEY   >= IMPORT_ORDER_DIAG_CODE_MIN && DIAG_F_IMPORT_ORDER_MISSING_KEY   <= IMPORT_ORDER_DIAG_CODE_MAX)
#assert(DIAG_F_IMPORT_ORDER_TYPE_MISMATCH >= IMPORT_ORDER_DIAG_CODE_MIN && DIAG_F_IMPORT_ORDER_TYPE_MISMATCH <= IMPORT_ORDER_DIAG_CODE_MAX)
#assert(DIAG_F_IMPORT_ORDER_INVALID_VALUE >= IMPORT_ORDER_DIAG_CODE_MIN && DIAG_F_IMPORT_ORDER_INVALID_VALUE <= IMPORT_ORDER_DIAG_CODE_MAX)
#assert(DIAG_F_IMPORT_ORDER_EMPTY_GROUPS  >= IMPORT_ORDER_DIAG_CODE_MIN && DIAG_F_IMPORT_ORDER_EMPTY_GROUPS  <= IMPORT_ORDER_DIAG_CODE_MAX)
#assert(DIAG_F_IMPORT_ORDER_TOO_LARGE     >= IMPORT_ORDER_DIAG_CODE_MIN && DIAG_F_IMPORT_ORDER_TOO_LARGE     <= IMPORT_ORDER_DIAG_CODE_MAX)

// Hard upper size limit for import-order.toml files (256 KiB DoS guard).
MAX_IMPORT_ORDER_FILE_BYTES :: 256 * 1024

// Source_Id assigned to the parsed import-order.toml Source_File and its diagnostics.
IMPORT_ORDER_SOURCE_ID :: sp.Source_Id(1)

// Placement policy for TypeScript `import type` declarations (and inline `type` specifiers) within each group.
Type_Import_Position :: enum u8 {
	Separate_After  = 0, // Value imports first, then `import type` within each group.
	Separate_Before = 1, // `import type` first, then value imports within each group.
	Inline          = 2, // Sorted together with value imports (value before type on identical specifier).
}

// Single explicit import-order group matching module specifiers by specificity-scored glob patterns.
Import_Order_Group :: struct {
	name:     string,
	patterns: []string,
}

// Validated, self-contained import-order configuration owning its cloned strings and slices in `arena`.
// Release with `import_order_destroy(&cfg)`.
Import_Order_Config :: struct {
	groups:                     []Import_Order_Group,
	arena:                      arena.Arena,
	type_imports:               Type_Import_Position,
	sort_specifiers:            bool,
	blank_lines_between_groups: bool,
}

@(private = "file")
MAX_SUGGESTION_DIST :: 2

@(private = "file")
MAX_SUGGESTION_KEY_LEN :: 64

@(private = "file")
@(rodata)
_IMPORT_ORDER_TOP_KEYS := [4]string{
	"sort_specifiers",
	"blank_lines_between_groups",
	"type_imports",
	"group",
}

@(private = "file")
@(rodata)
_IMPORT_ORDER_GROUP_KEYS := [2]string{
	"name",
	"patterns",
}

@(private = "file")
@(rodata)
_TYPE_IMPORT_VALUES := [3]string{
	"separate-after",
	"separate-before",
	"inline",
}

#assert(int(Type_Import_Position.Separate_After) == 0)
#assert(int(Type_Import_Position.Separate_Before) == 1)
#assert(int(Type_Import_Position.Inline) == 2)

// Releases all memory owned by `cfg` and zeroes the struct. Safe to call on a zero-initialized or failed config.
import_order_destroy :: proc(cfg: ^Import_Order_Config) {
	if cfg == nil {
		return
	}
	arena.destroy(&cfg.arena)
	cfg^ = {}
}

// Strictly parses and validates an explicit `import-order.toml` document (zero silent defaults).
//
// Ownership contract:
// - `bag` owns cloned diagnostic strings on `alloc`; caller frees with `diag.bag_destroy(&bag)`.
// - `sf` borrows `path` and `src`; caller frees any lazy line index with `source.destroy(&sf)`.
// - When `ok == true`, `cfg.arena` owns all cloned group names and pattern strings; caller frees with `import_order_destroy(&cfg)`.
// - When `ok == false`, `cfg` is zeroed with no live arena allocation (`import_order_destroy(&cfg)` is a safe no-op).
@(require_results)
parse_import_order :: proc(
	path: string,
	src: string,
	alloc: mem.Allocator = context.allocator,
) -> (
	cfg: Import_Order_Config,
	bag: diag.Diag_Bag,
	sf: source.Source_File,
	ok: bool,
) {
	if bag_err := diag.bag_init(&bag, {}, alloc); bag_err != .None {
		return cfg, bag, sf, false
	}

	if len(src) > MAX_IMPORT_ORDER_FILE_BYTES {
		diag.bag_push(&bag, diag.Diagnostic{
			span      = sp.SPAN_EMPTY,
			source_id = IMPORT_ORDER_SOURCE_ID,
			code      = DIAG_F_IMPORT_ORDER_TOO_LARGE,
			severity  = .Error,
			flags     = {.Fatal},
			tag       = "fmt.import_order.too_large",
			expected  = "<= 262144 bytes",
			found     = "file too large",
			hint      = "import-order.toml exceeds 256 KiB size limit",
		})
		return cfg, bag, sf, false
	}

	sf_val, sf_err := source.from_string(IMPORT_ORDER_SOURCE_ID, path, src, {})
	if sf_err != nil {
		diag.bag_push(&bag, diag.Diagnostic{
			span      = sp.SPAN_EMPTY,
			source_id = IMPORT_ORDER_SOURCE_ID,
			code      = DIAG_F_IMPORT_ORDER_TOO_LARGE,
			severity  = .Error,
			flags     = {.Fatal},
			tag       = "fmt.import_order.too_large",
			expected  = "<= 262144 bytes",
			found     = "file too large",
			hint      = "import-order.toml exceeds source span limit",
		})
		return cfg, bag, sf, false
	}
	sf = sf_val

	parse_arena: arena.Arena
	if a_err := arena.init(&parse_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
		commit_size  = 32 * mem.Kilobyte,
	}); a_err != nil {
		_push_oom_diag(&bag)
		return cfg, bag, sf, false
	}
	defer arena.destroy(&parse_arena)

	parse_bag: diag.Diag_Bag
	if p_err := diag.bag_init(&parse_bag, {}, arena.allocator(&parse_arena)); p_err != .None {
		_push_oom_diag(&bag)
		return cfg, bag, sf, false
	}

	parse_res := toml.parse(&parse_arena, &sf, &parse_bag)
	if parse_res.oom_hit {
		_push_oom_diag(&bag)
		return cfg, bag, sf, false
	}
	if parse_res.has_errors || parse_res.doc == nil || parse_res.doc.root == nil {
		_ = diag.bag_merge_cloned(&bag, &parse_bag)
		return cfg, bag, sf, false
	}

	tmp_cfg := Import_Order_Config{}
	raw_groups: []Import_Order_Group
	_validate_import_order_root(&parse_arena, &parse_bag, parse_res.doc.root, &tmp_cfg, &raw_groups)

	if parse_bag.error_count > 0 {
		_ = diag.bag_merge_cloned(&bag, &parse_bag)
		return cfg, bag, sf, false
	}

	// Clone validated strings and slices into cfg.arena so cfg outlives src/path and owns minimal memory.
	if a_err := arena.init(&cfg.arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 64 * mem.Kilobyte,
		commit_size  = 16 * mem.Kilobyte,
	}); a_err != nil {
		_push_oom_diag(&bag)
		return cfg, bag, sf, false
	}

	cloned_groups, g_err := arena.alloc_slice(&cfg.arena, Import_Order_Group, len(raw_groups))
	if g_err != nil {
		import_order_destroy(&cfg)
		_push_oom_diag(&bag)
		return cfg, bag, sf, false
	}

	for g, gi in raw_groups {
		cname, n_err := arena.alloc_string(&cfg.arena, g.name)
		if n_err != nil {
			import_order_destroy(&cfg)
			_push_oom_diag(&bag)
			return cfg, bag, sf, false
		}
		cpats, ps_err := arena.alloc_slice(&cfg.arena, string, len(g.patterns))
		if ps_err != nil {
			import_order_destroy(&cfg)
			_push_oom_diag(&bag)
			return cfg, bag, sf, false
		}
		for p, pi in g.patterns {
			cp, p_err := arena.alloc_string(&cfg.arena, p)
			if p_err != nil {
				import_order_destroy(&cfg)
				_push_oom_diag(&bag)
				return cfg, bag, sf, false
			}
			cpats[pi] = cp
		}
		cloned_groups[gi] = Import_Order_Group{
			name     = cname,
			patterns = cpats,
		}
	}

	cfg.sort_specifiers = tmp_cfg.sort_specifiers
	cfg.blank_lines_between_groups = tmp_cfg.blank_lines_between_groups
	cfg.type_imports = tmp_cfg.type_imports
	cfg.groups = cloned_groups

	return cfg, bag, sf, true
}

// Deterministically matches an unquoted module specifier against `cfg.groups` by specificity:
//   1. Exact literal match (no `*`): `10000 + len(pattern)`
//   2. Specific glob (has `*` and non-wildcard chars, e.g. `"node:*"`, `"$lib/*"`, `"@/*"`, `"../*"`, `"./*"`): `1000 + non_wildcard_len`
//   3. Bare wildcard (`"*"`): matches only bare package specifiers (non-empty, not starting with `.` or `/`), score `1`
// On equal specificity tie, earlier group index wins. If no group matches, returns `len(cfg.groups)`.
@(require_results)
match_import_group :: proc "contextless" (cfg: ^Import_Order_Config, specifier: string) -> int {
	if cfg == nil || len(cfg.groups) == 0 {
		return 0
	}

	best_score := 0
	best_group := len(cfg.groups)

	for &group, gi in cfg.groups {
		for pat in group.patterns {
			score := _match_pattern_specificity(pat, specifier)
			if score > best_score {
				best_score = score
				best_group = gi
			}
		}
	}

	return best_group
}

// =============================================================================
// Specificity-Based Glob Matching
// =============================================================================

@(private = "file", require_results)
_match_pattern_specificity :: proc "contextless" (pattern: string, specifier: string) -> int #no_bounds_check {
	pn := len(pattern)
	if pn == 0 {
		return 0
	}

	star_count := 0
	for i in 0 ..< pn {
		if pattern[i] == '*' {
			star_count += 1
		}
	}

	// 1. Exact literal match (highest priority).
	if star_count == 0 {
		if pattern == specifier {
			return 10000 + pn
		}
		return 0
	}

	non_wildcard_len := pn - star_count

	// 3. Bare wildcard ("*" / "**"): matches only bare package specifiers (not relative or absolute paths).
	if non_wildcard_len == 0 {
		if len(specifier) > 0 && specifier[0] != '.' && specifier[0] != '/' {
			return 1
		}
		return 0
	}

	// 2. Specific prefix/suffix/infix glob.
	if _glob_match_star(pattern, specifier) {
		return 1000 + non_wildcard_len
	}
	return 0
}

// Linear-time backtracking-free two-pointer `*` glob matcher (zero recursion, zero allocations).
@(private = "file", require_results)
_glob_match_star :: proc "contextless" (pattern: string, text: string) -> bool #no_bounds_check {
	pi := 0
	ti := 0
	star_idx := -1
	match_idx := 0
	pn := len(pattern)
	tn := len(text)

	for ti < tn {
		if pi < pn && pattern[pi] == '*' {
			star_idx = pi
			match_idx = ti
			pi += 1
		} else if pi < pn && pattern[pi] == text[ti] {
			pi += 1
			ti += 1
		} else if star_idx != -1 {
			pi = star_idx + 1
			match_idx += 1
			ti = match_idx
		} else {
			return false
		}
	}

	for pi < pn && pattern[pi] == '*' {
		pi += 1
	}
	return pi == pn
}

// =============================================================================
// Strict TOML Schema Validation
// =============================================================================

@(private = "file")
_validate_import_order_root :: proc(
	a: ^arena.Arena,
	bag: ^diag.Diag_Bag,
	root: ^toml.Table,
	out_cfg: ^Import_Order_Config,
	out_groups: ^[]Import_Order_Group,
) {
	seen_sort_specifiers := false
	seen_blank_lines := false
	seen_type_imports := false
	seen_group := false

	for &entry in root.entries {
		switch entry.key {
		case "sort_specifiers":
			seen_sort_specifiers = true
			if entry.value.kind != .Bool {
				_emit_io_error(
					bag,
					DIAG_F_IMPORT_ORDER_TYPE_MISMATCH,
					entry.value.span,
					"fmt.import_order.type_mismatch",
					"bool",
					_toml_value_kind_name(entry.value.kind),
					"sort_specifiers must be a boolean",
				)
			} else {
				out_cfg.sort_specifiers = entry.value.bool_val
			}

		case "blank_lines_between_groups":
			seen_blank_lines = true
			if entry.value.kind != .Bool {
				_emit_io_error(
					bag,
					DIAG_F_IMPORT_ORDER_TYPE_MISMATCH,
					entry.value.span,
					"fmt.import_order.type_mismatch",
					"bool",
					_toml_value_kind_name(entry.value.kind),
					"blank_lines_between_groups must be a boolean",
				)
			} else {
				out_cfg.blank_lines_between_groups = entry.value.bool_val
			}

		case "type_imports":
			seen_type_imports = true
			if idx, ok := _validate_type_imports_value(a, bag, &entry.value); ok {
				out_cfg.type_imports = Type_Import_Position(idx)
			}

		case "group":
			seen_group = true
			if entry.value.kind != .Array {
				_emit_io_error(
					bag,
					DIAG_F_IMPORT_ORDER_TYPE_MISMATCH,
					entry.value.span,
					"fmt.import_order.type_mismatch",
					"array of tables [[group]]",
					_toml_value_kind_name(entry.value.kind),
					"group must be an array of tables ([[group]])",
				)
			} else {
				_validate_group_array(a, bag, entry.value.span, entry.value.array, out_groups)
			}

		case:
			_emit_io_unknown_key(
				a,
				bag,
				entry.key_span,
				"sort_specifiers | blank_lines_between_groups | type_imports | group",
				entry.key,
				_IMPORT_ORDER_TOP_KEYS[:],
			)
		}
	}

	if !seen_sort_specifiers {
		_emit_io_missing_key(a, bag, sp.SPAN_EMPTY, "sort_specifiers", "root")
	}
	if !seen_blank_lines {
		_emit_io_missing_key(a, bag, sp.SPAN_EMPTY, "blank_lines_between_groups", "root")
	}
	if !seen_type_imports {
		_emit_io_missing_key(a, bag, sp.SPAN_EMPTY, "type_imports", "root")
	}
	if !seen_group {
		_emit_io_error(
			bag,
			DIAG_F_IMPORT_ORDER_EMPTY_GROUPS,
			sp.SPAN_EMPTY,
			"fmt.import_order.empty_groups",
			"at least one [[group]] table",
			"missing",
			"add at least one [[group]] section to import-order.toml",
		)
	}
}

@(private = "file", require_results)
_validate_type_imports_value :: proc(
	a: ^arena.Arena,
	bag: ^diag.Diag_Bag,
	val: ^toml.Value,
) -> (
	idx: int,
	ok: bool,
) {
	if val.kind != .String {
		_emit_io_error(
			bag,
			DIAG_F_IMPORT_ORDER_TYPE_MISMATCH,
			val.span,
			"fmt.import_order.type_mismatch",
			`"separate-after"|"separate-before"|"inline"`,
			_toml_value_kind_name(val.kind),
			`type_imports must be one of "separate-after", "separate-before", or "inline"`,
		)
		return -1, false
	}

	for cand, i in _TYPE_IMPORT_VALUES {
		if val.str_val == cand {
			return i, true
		}
	}

	d := diag.Diagnostic{
		span      = val.span,
		source_id = IMPORT_ORDER_SOURCE_ID,
		code      = DIAG_F_IMPORT_ORDER_INVALID_VALUE,
		severity  = .Error,
		tag       = "fmt.import_order.invalid_value",
		expected  = `"separate-after"|"separate-before"|"inline"`,
		found     = val.str_val,
	}

	if suggestion, found_close := _io_closest_key(val.str_val, _TYPE_IMPORT_VALUES[:]); found_close {
		quoted, _ := arena.alloc_concat(a, `"`, suggestion, `"`)
		hint, _ := arena.alloc_concat(a, "Did you mean ", quoted, "?")
		d.hint = hint
		diag.diag_set_fix(&d, diag.Fix_Edit{
			span        = val.span,
			replacement = quoted,
		}, .Suggestion)
	} else {
		d.hint = `type_imports must be one of "separate-after", "separate-before", or "inline"`
	}

	diag.bag_push(bag, d)
	return -1, false
}

@(private = "file")
_validate_group_array :: proc(
	a: ^arena.Arena,
	bag: ^diag.Diag_Bag,
	arr_span: sp.Span,
	items: []toml.Value,
	out_groups: ^[]Import_Order_Group,
) {
	if len(items) == 0 {
		_emit_io_error(
			bag,
			DIAG_F_IMPORT_ORDER_EMPTY_GROUPS,
			arr_span,
			"fmt.import_order.empty_groups",
			"at least one [[group]] table",
			"[]",
			"import-order.toml requires at least one [[group]] entry",
		)
		return
	}

	groups, alloc_err := arena.alloc_slice(a, Import_Order_Group, len(items))
	if alloc_err != nil {
		_push_oom_diag(bag)
		return
	}

	for &elem, i in items {
		if elem.kind != .Table || elem.table == nil {
			_emit_io_error(
				bag,
				DIAG_F_IMPORT_ORDER_TYPE_MISMATCH,
				elem.span,
				"fmt.import_order.type_mismatch",
				"table [[group]]",
				_toml_value_kind_name(elem.kind),
				"each [[group]] entry must be a TOML table",
			)
			continue
		}
		groups[i] = _validate_group_table(a, bag, elem.table)
	}

	out_groups^ = groups
}

@(private = "file", require_results)
_validate_group_table :: proc(
	a: ^arena.Arena,
	bag: ^diag.Diag_Bag,
	tbl: ^toml.Table,
) -> Import_Order_Group {
	g := Import_Order_Group{}
	seen_name := false
	seen_patterns := false

	for &entry in tbl.entries {
		switch entry.key {
		case "name":
			seen_name = true
			if entry.value.kind != .String {
				_emit_io_error(
					bag,
					DIAG_F_IMPORT_ORDER_TYPE_MISMATCH,
					entry.value.span,
					"fmt.import_order.type_mismatch",
					"non-empty string",
					_toml_value_kind_name(entry.value.kind),
					"group.name must be a non-empty string",
				)
			} else if _is_blank_ascii(entry.value.str_val) {
				_emit_io_error(
					bag,
					DIAG_F_IMPORT_ORDER_INVALID_VALUE,
					entry.value.span,
					"fmt.import_order.invalid_value",
					"non-empty string",
					entry.value.str_val,
					"group.name must not be empty or whitespace-only",
				)
			} else {
				g.name = entry.value.str_val
			}

		case "patterns":
			seen_patterns = true
			g.patterns = _validate_pattern_array(a, bag, &entry.value)

		case:
			_emit_io_unknown_key(
				a,
				bag,
				entry.key_span,
				"name | patterns",
				entry.key,
				_IMPORT_ORDER_GROUP_KEYS[:],
			)
		}
	}

	anchor := tbl.header_span if !sp.is_none(tbl.header_span) else tbl.span
	if !seen_name {
		_emit_io_missing_key(a, bag, anchor, "name", "group")
	}
	if !seen_patterns {
		_emit_io_missing_key(a, bag, anchor, "patterns", "group")
	}

	return g
}

@(private = "file", require_results)
_validate_pattern_array :: proc(
	a: ^arena.Arena,
	bag: ^diag.Diag_Bag,
	val: ^toml.Value,
) -> []string {
	if val.kind != .Array {
		_emit_io_error(
			bag,
			DIAG_F_IMPORT_ORDER_TYPE_MISMATCH,
			val.span,
			"fmt.import_order.type_mismatch",
			"non-empty string[]",
			_toml_value_kind_name(val.kind),
			"group.patterns must be a non-empty array of glob pattern strings",
		)
		return nil
	}

	if len(val.array) == 0 {
		_emit_io_error(
			bag,
			DIAG_F_IMPORT_ORDER_INVALID_VALUE,
			val.span,
			"fmt.import_order.invalid_value",
			"non-empty string[]",
			"[]",
			"group.patterns must contain at least one pattern",
		)
		return nil
	}

	out, alloc_err := arena.alloc_slice(a, string, len(val.array))
	if alloc_err != nil {
		_push_oom_diag(bag)
		return nil
	}

	for &elem, i in val.array {
		if elem.kind != .String {
			_emit_io_error(
				bag,
				DIAG_F_IMPORT_ORDER_TYPE_MISMATCH,
				elem.span,
				"fmt.import_order.type_mismatch",
				"non-empty string",
				_toml_value_kind_name(elem.kind),
				"group.patterns elements must be strings",
			)
			continue
		}
		if len(elem.str_val) == 0 || _contains_byte(elem.str_val, 0) {
			_emit_io_error(
				bag,
				DIAG_F_IMPORT_ORDER_INVALID_VALUE,
				elem.span,
				"fmt.import_order.invalid_value",
				"non-empty pattern string",
				elem.str_val,
				"group.patterns elements must be non-empty strings without NUL bytes",
			)
			continue
		}
		out[i] = elem.str_val
	}

	return out
}

// =============================================================================
// Bounded Stack-DP Levenshtein Key/Enum Suggestions (Zero Allocations)
// =============================================================================

@(private = "file", require_results)
_io_ascii_lower :: #force_inline proc "contextless" (b: u8) -> u8 {
	if b >= 'A' && b <= 'Z' {
		return b + ('a' - 'A')
	}
	return b
}

@(private = "file", require_results)
_io_levenshtein :: proc "contextless" (a, b: string, case_insensitive: bool) -> int #no_bounds_check {
	na := len(a)
	nb := len(b)
	if na > MAX_SUGGESTION_KEY_LEN || nb > MAX_SUGGESTION_KEY_LEN {
		return MAX_SUGGESTION_DIST + 1
	}

	prev: [MAX_SUGGESTION_KEY_LEN + 1]u8 = ---
	curr: [MAX_SUGGESTION_KEY_LEN + 1]u8 = ---

	for j in 0 ..= nb {
		prev[j] = u8(j)
	}

	for i in 1 ..= na {
		curr[0] = u8(i)
		ca := _io_ascii_lower(a[i - 1]) if case_insensitive else a[i - 1]
		for j in 1 ..= nb {
			cb := _io_ascii_lower(b[j - 1]) if case_insensitive else b[j - 1]
			cost: u8 = 0 if ca == cb else 1
			del_cost := prev[j] + 1
			ins_cost := curr[j - 1] + 1
			sub_cost := prev[j - 1] + cost
			m := del_cost
			if ins_cost < m {
				m = ins_cost
			}
			if sub_cost < m {
				m = sub_cost
			}
			curr[j] = m
		}
		for j in 0 ..= nb {
			prev[j] = curr[j]
		}
	}

	return int(prev[nb])
}

@(private = "file", require_results)
_io_closest_key :: proc "contextless" (needle: string, candidates: []string) -> (best: string, ok: bool) {
	if len(needle) == 0 || len(needle) > MAX_SUGGESTION_KEY_LEN {
		return "", false
	}

	best_ci := MAX_SUGGESTION_DIST + 1
	best_cs := MAX_SUGGESTION_KEY_LEN + 1

	for cand in candidates {
		if len(cand) == 0 || len(cand) > MAX_SUGGESTION_KEY_LEN {
			continue
		}
		diff := len(needle) - len(cand)
		if diff < 0 {
			diff = -diff
		}
		if diff > MAX_SUGGESTION_DIST {
			continue
		}
		ci := _io_levenshtein(needle, cand, case_insensitive = true)
		if ci > MAX_SUGGESTION_DIST {
			continue
		}
		cs := _io_levenshtein(needle, cand, case_insensitive = false)
		if ci < best_ci || (ci == best_ci && cs < best_cs) {
			best_ci = ci
			best_cs = cs
			best = cand
			ok = true
		}
	}
	return best, ok
}

// =============================================================================
// Diagnostic Helpers
// =============================================================================

@(private = "file", require_results)
_is_blank_ascii :: proc "contextless" (s: string) -> bool #no_bounds_check {
	for i in 0 ..< len(s) {
		c := s[i]
		if c != ' ' && c != '\t' && c != '\r' && c != '\n' {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_toml_value_kind_name :: proc "contextless" (kind: toml.Value_Kind) -> string {
	switch kind {
	case .String:
		return "string"
	case .Integer:
		return "int"
	case .Float:
		return "float"
	case .Bool:
		return "bool"
	case .Offset_Date_Time, .Local_Date_Time, .Local_Date, .Local_Time:
		return "datetime"
	case .Array:
		return "array"
	case .Table:
		return "table"
	}
	return "unknown"
}

@(private = "file")
_emit_io_error :: proc(
	bag: ^diag.Diag_Bag,
	code: diag.Diag_Code,
	span: sp.Span,
	tag: string,
	expected: string,
	found: string,
	hint: string,
) {
	diag.bag_push(bag, diag.Diagnostic{
		span      = span,
		source_id = IMPORT_ORDER_SOURCE_ID,
		code      = code,
		severity  = .Error,
		tag       = tag,
		expected  = expected,
		found     = found,
		hint      = hint,
	})
}

@(private = "file")
_emit_io_missing_key :: proc(a: ^arena.Arena, bag: ^diag.Diag_Bag, span: sp.Span, key: string, section: string) {
	found, _ := arena.alloc_concat(a, "missing in ", section)
	hint, _ := arena.alloc_concat(a, "add required key '", key, "'")
	_emit_io_error(bag, DIAG_F_IMPORT_ORDER_MISSING_KEY, span, "fmt.import_order.missing_key", key, found, hint)
}

@(private = "file")
_emit_io_unknown_key :: proc(
	a: ^arena.Arena,
	bag: ^diag.Diag_Bag,
	key_span: sp.Span,
	expected: string,
	found: string,
	candidates: []string,
) {
	d := diag.Diagnostic{
		span      = key_span,
		source_id = IMPORT_ORDER_SOURCE_ID,
		code      = DIAG_F_IMPORT_ORDER_UNKNOWN_KEY,
		severity  = .Error,
		tag       = "fmt.import_order.unknown_key",
		expected  = expected,
		found     = found,
	}

	if suggestion, ok := _io_closest_key(found, candidates); ok {
		hint, _ := arena.alloc_concat(a, `Did you mean "`, suggestion, `"?`)
		d.hint = hint
		diag.diag_set_fix(&d, diag.Fix_Edit{
			span        = key_span,
			replacement = suggestion,
		}, .Suggestion)
	}

	diag.bag_push(bag, d)
}

@(private = "file")
_push_oom_diag :: proc(bag: ^diag.Diag_Bag) {
	diag.bag_push(bag, diag.Diagnostic{
		span      = sp.SPAN_EMPTY,
		source_id = IMPORT_ORDER_SOURCE_ID,
		code      = ir.DIAG_F_OOM,
		severity  = .Error,
		flags     = {.Fatal},
		tag       = "fmt.import_order.oom",
		hint      = "out of memory while parsing import-order.toml",
	})
}
