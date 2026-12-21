#+vet explicit-allocators
package fmt_order

import "core:mem"
import "core:strings"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_props "mimir_css:props"
import toml "../../toml"

// Sentinel rank indicating a property (or "--*") is not explicitly listed in css-order.toml.
CSS_RANK_UNSPECIFIED :: u16(0xFFFF)

// Hard upper bound on css-order.toml file size (1 MiB DoS guard).
MAX_CSS_ORDER_FILE_BYTES :: 1024 * 1024

// Source_Id assigned to the loaded css-order.toml Source_File and its diagnostics.
CSS_ORDER_SOURCE_ID :: sp.Source_Id(1)

// Formatter order diagnostic codes partitioned in mimir:diag bucket X9200..=X9299.
// (9201 is reserved by mimir_config for DIAG_X_FMT_CSS_ORDER_OUTDATED.)
ORDER_DIAG_CODE_MIN :: diag.Diag_Code(9200)
ORDER_DIAG_CODE_MAX :: diag.Diag_Code(9299)

DIAG_X_CSS_ORDER_TOO_LARGE       :: diag.Diag_Code(9210)
DIAG_X_CSS_ORDER_UNKNOWN_KEY     :: diag.Diag_Code(9211)
DIAG_X_CSS_ORDER_MISSING_KEY     :: diag.Diag_Code(9212)
DIAG_X_CSS_ORDER_TYPE_MISMATCH   :: diag.Diag_Code(9213)
DIAG_X_CSS_ORDER_INVALID_VALUE   :: diag.Diag_Code(9214)
DIAG_X_CSS_ORDER_UNKNOWN_PROP    :: diag.Diag_Code(9215)
DIAG_X_CSS_ORDER_DUPLICATE_PROP  :: diag.Diag_Code(9216)
DIAG_X_CSS_ORDER_SHORTHAND_ORDER :: diag.Diag_Code(9217)
DIAG_X_CSS_ORDER_EMPTY_GROUP     :: diag.Diag_Code(9218)

#assert(DIAG_X_CSS_ORDER_TOO_LARGE       >= ORDER_DIAG_CODE_MIN && DIAG_X_CSS_ORDER_TOO_LARGE       <= ORDER_DIAG_CODE_MAX)
#assert(DIAG_X_CSS_ORDER_UNKNOWN_KEY     >= ORDER_DIAG_CODE_MIN && DIAG_X_CSS_ORDER_UNKNOWN_KEY     <= ORDER_DIAG_CODE_MAX)
#assert(DIAG_X_CSS_ORDER_MISSING_KEY     >= ORDER_DIAG_CODE_MIN && DIAG_X_CSS_ORDER_MISSING_KEY     <= ORDER_DIAG_CODE_MAX)
#assert(DIAG_X_CSS_ORDER_TYPE_MISMATCH   >= ORDER_DIAG_CODE_MIN && DIAG_X_CSS_ORDER_TYPE_MISMATCH   <= ORDER_DIAG_CODE_MAX)
#assert(DIAG_X_CSS_ORDER_INVALID_VALUE   >= ORDER_DIAG_CODE_MIN && DIAG_X_CSS_ORDER_INVALID_VALUE   <= ORDER_DIAG_CODE_MAX)
#assert(DIAG_X_CSS_ORDER_UNKNOWN_PROP    >= ORDER_DIAG_CODE_MIN && DIAG_X_CSS_ORDER_UNKNOWN_PROP    <= ORDER_DIAG_CODE_MAX)
#assert(DIAG_X_CSS_ORDER_DUPLICATE_PROP  >= ORDER_DIAG_CODE_MIN && DIAG_X_CSS_ORDER_DUPLICATE_PROP  <= ORDER_DIAG_CODE_MAX)
#assert(DIAG_X_CSS_ORDER_SHORTHAND_ORDER >= ORDER_DIAG_CODE_MIN && DIAG_X_CSS_ORDER_SHORTHAND_ORDER <= ORDER_DIAG_CODE_MAX)
#assert(DIAG_X_CSS_ORDER_EMPTY_GROUP     >= ORDER_DIAG_CODE_MIN && DIAG_X_CSS_ORDER_EMPTY_GROUP     <= ORDER_DIAG_CODE_MAX)

@(private = "file")
MAX_SUGGESTION_DIST :: 2

@(private = "file")
MAX_SUGGESTION_KEY_LEN :: 64

@(private = "file", rodata)
_TOP_LEVEL_KEYS := [2]string{"unspecified", "group"}

@(private = "file", rodata)
_GROUP_KEYS := [2]string{"name", "properties"}

@(private = "file", rodata)
_UNSPECIFIED_VALUES := [3]string{"bottom", "top", "preserve"}

// Placement policy for CSS properties not explicitly listed in css-order.toml.
Unspecified_Mode :: enum u8 {
	Bottom   = 0,
	Top      = 1,
	Preserve = 2,
}

// Single named semantic group declared via `[[group]]` in css-order.toml.
Css_Order_Group :: struct {
	name:       string,
	properties: []string,
}

// Validated CSS property ordering table with O(1) flat rank lookup.
// Owns all cloned group/property strings inside `arena`; release via `css_order_destroy`.
Css_Order_Config :: struct {
	prop_rank:        [css_props.CSS_PROP_COUNT]u16,
	groups:           []Css_Order_Group,
	arena:            arena.Arena,
	custom_prop_rank: u16,
	total_listed:     u16,
	unspecified:      Unspecified_Mode,
}

// Release all memory owned by `cfg` and zero it.
css_order_destroy :: proc(cfg: ^Css_Order_Config) {
	if cfg == nil {
		return
	}
	arena.destroy(&cfg.arena)
	cfg^ = {}
}

// Parse and strictly validate a `css-order.toml` document.
// Caller owns all three returned resources independently (`css_order_destroy(&cfg)`,
// `diag.bag_destroy(&bag)`, `source.destroy(&sf)`) and may destroy them in any order.
@(require_results)
parse_css_order :: proc(
	path: string,
	src: string,
	alloc: mem.Allocator = context.allocator,
	scratch_arena: ^arena.Arena = nil,
) -> (
	cfg: Css_Order_Config,
	bag: diag.Diag_Bag,
	sf: source.Source_File,
	ok: bool,
) {
	cfg.custom_prop_rank = CSS_RANK_UNSPECIFIED
	for &r in cfg.prop_rank {
		r = CSS_RANK_UNSPECIFIED
	}

	if bag_err := diag.bag_init(&bag, {}, alloc); bag_err != .None {
		return cfg, bag, sf, false
	}
	bag.owns_cloned_strings = true

	if len(src) > MAX_CSS_ORDER_FILE_BYTES {
		_emit_order_error(
			&bag,
			DIAG_X_CSS_ORDER_TOO_LARGE,
			sp.SPAN_EMPTY,
			"css_order.too_large",
			"<= 1048576 bytes",
			"file too large",
			"css-order.toml exceeds 1 MiB size limit",
			{.Fatal},
		)
		return cfg, bag, sf, false
	}

	cloned_path, p_err := strings.clone(path, alloc)
	if p_err != .None {
		_emit_order_oom(&bag)
		return cfg, bag, sf, false
	}
	cloned_src, s_err := strings.clone(src, alloc)
	if s_err != .None {
		delete(cloned_path, alloc)
		_emit_order_oom(&bag)
		return cfg, bag, sf, false
	}

	raw_sf, sf_err := source.from_string(CSS_ORDER_SOURCE_ID, cloned_path, cloned_src, {})
	if sf_err != nil {
		delete(cloned_path, alloc)
		delete(cloned_src, alloc)
		_emit_order_error(
			&bag,
			DIAG_X_CSS_ORDER_TOO_LARGE,
			sp.SPAN_EMPTY,
			"css_order.too_large",
			"<= 1048576 bytes",
			"file too large",
			"source text exceeds span limits",
			{.Fatal},
		)
		return cfg, bag, sf, false
	}
	raw_sf.allocator = alloc
	raw_sf.owns_path = true
	raw_sf.owns_text = true
	sf = raw_sf

	// Initialize cfg's owning arena for validated group names and property slices.
	if a_err := arena.init(&cfg.arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
		commit_size  = 64 * mem.Kilobyte,
	}); a_err != nil {
		_emit_order_oom(&bag)
		return cfg, bag, sf, false
	}

	// Temporary scratch arena for TOML AST (supports P11 reusable scratch_arena).
	local_scratch: arena.Arena
	active_scratch: ^arena.Arena
	tmp: arena.Temp
	use_ext_scratch := scratch_arena != nil &&
		scratch_arena != &cfg.arena &&
		alloc.data != rawptr(scratch_arena)
	if use_ext_scratch {
		active_scratch = scratch_arena
		tmp = arena.temp_begin(active_scratch)
	} else {
		if init_err := arena.init(&local_scratch, arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = 512 * mem.Kilobyte,
			commit_size  = 64 * mem.Kilobyte,
		}); init_err != nil {
			_emit_order_oom(&bag)
			return cfg, bag, sf, false
		}
		active_scratch = &local_scratch
	}
	defer if use_ext_scratch {
		arena.temp_end(tmp)
	} else {
		arena.destroy(&local_scratch)
	}

	parse_res := toml.parse(active_scratch, &sf, &bag)
	if parse_res.oom_hit {
		_emit_order_oom(&bag)
		return cfg, bag, sf, false
	}
	if parse_res.has_errors || parse_res.doc == nil || parse_res.doc.root == nil {
		return cfg, bag, sf, false
	}

	_validate_css_order_root(&cfg, &bag, active_scratch, parse_res.doc.root)

	ok = bag.error_count == 0
	return cfg, bag, sf, ok
}

// =============================================================================
// Strict Schema & Semantic Validator
// =============================================================================

@(private = "file")
_validate_css_order_root :: proc(
	cfg: ^Css_Order_Config,
	bag: ^diag.Diag_Bag,
	scratch: ^arena.Arena,
	root: ^toml.Table,
) {
	saw_unspecified := false
	saw_group := false

	first_prop_span: [css_props.CSS_PROP_COUNT]sp.Span
	for &s in first_prop_span {
		s = sp.SPAN_NONE
	}
	custom_prop_span := sp.SPAN_NONE
	next_rank: u16 = 0

	for &entry in root.entries {
		switch entry.key {
		case "unspecified":
			saw_unspecified = true
			if entry.value.kind != .String {
				_emit_order_error(
					bag,
					DIAG_X_CSS_ORDER_TYPE_MISMATCH,
					entry.value.span,
					"css_order.type_mismatch",
					`"bottom" | "top" | "preserve"`,
					_toml_kind_name(entry.value.kind),
					"unspecified must be a string",
				)
				continue
			}
			switch entry.value.str_val {
			case "bottom":
				cfg.unspecified = .Bottom
			case "top":
				cfg.unspecified = .Top
			case "preserve":
				cfg.unspecified = .Preserve
			case:
				_emit_invalid_enum_value(
					bag,
					scratch,
					entry.value.span,
					entry.value.str_val,
					`"bottom" | "top" | "preserve"`,
					_UNSPECIFIED_VALUES[:],
					"unspecified",
				)
			}

		case "group":
			saw_group = true
			if entry.value.kind != .Array || !entry.value.is_array_of_tables {
				_emit_order_error(
					bag,
					DIAG_X_CSS_ORDER_TYPE_MISMATCH,
					entry.value.span,
					"css_order.type_mismatch",
					"array of tables [[group]]",
					_toml_kind_name(entry.value.kind),
					"group must be an array of tables ([[group]])",
				)
				continue
			}
			if len(entry.value.array) == 0 {
				_emit_order_error(
					bag,
					DIAG_X_CSS_ORDER_EMPTY_GROUP,
					entry.value.span,
					"css_order.empty_groups",
					"at least 1 [[group]] entry",
					"0 groups",
					"css-order.toml must define at least one [[group]] table",
				)
				continue
			}
			_validate_groups(
				cfg,
				bag,
				scratch,
				entry.value.array,
				&first_prop_span,
				&custom_prop_span,
				&next_rank,
			)

		case:
			_emit_unknown_key(
				bag,
				scratch,
				entry.key_span,
				"css_order.unknown_key",
				"unspecified | group",
				entry.key,
				_TOP_LEVEL_KEYS[:],
			)
		}
	}

	if !saw_unspecified {
		_emit_order_error(
			bag,
			DIAG_X_CSS_ORDER_MISSING_KEY,
			root.span,
			"css_order.missing_key",
			"unspecified",
			"missing at top level",
			`add required key 'unspecified = "bottom"' (or "top" | "preserve")`,
		)
	}
	if !saw_group {
		_emit_order_error(
			bag,
			DIAG_X_CSS_ORDER_MISSING_KEY,
			root.span,
			"css_order.missing_key",
			"[[group]]",
			"missing at top level",
			"define at least one [[group]] table with name and properties",
		)
	}

	// Shorthand-after-longhand invariant check across all 572 directed shorthand edges.
	_validate_shorthand_order(cfg, bag, scratch, &first_prop_span)
}

@(private = "file")
_validate_groups :: proc(
	cfg: ^Css_Order_Config,
	bag: ^diag.Diag_Bag,
	scratch: ^arena.Arena,
	group_vals: []toml.Value,
	first_prop_span: ^[css_props.CSS_PROP_COUNT]sp.Span,
	custom_prop_span: ^sp.Span,
	next_rank: ^u16,
) {
	groups, g_err := arena.alloc_slice(&cfg.arena, Css_Order_Group, len(group_vals))
	if g_err != nil {
		_emit_order_oom(bag)
		return
	}
	valid_groups := 0

	for &gv in group_vals {
		if gv.kind != .Table || gv.table == nil {
			_emit_order_error(
				bag,
				DIAG_X_CSS_ORDER_TYPE_MISMATCH,
				gv.span,
				"css_order.type_mismatch",
				"table [[group]]",
				_toml_kind_name(gv.kind),
				"each [[group]] entry must be a TOML table",
			)
			continue
		}

		tbl := gv.table
		anchor := tbl.header_span if !sp.is_none(tbl.header_span) else tbl.span
		saw_name := false
		saw_props := false
		group_name := ""
		props_slice: []string

		for &entry in tbl.entries {
			switch entry.key {
			case "name":
				saw_name = true
				if entry.value.kind != .String {
					_emit_order_error(
						bag,
						DIAG_X_CSS_ORDER_TYPE_MISMATCH,
						entry.value.span,
						"css_order.type_mismatch",
						"non-empty string",
						_toml_kind_name(entry.value.kind),
						"group.name must be a string",
					)
					continue
				}
				trimmed := strings.trim_space(entry.value.str_val)
				if len(trimmed) == 0 {
					_emit_order_error(
						bag,
						DIAG_X_CSS_ORDER_INVALID_VALUE,
						entry.value.span,
						"css_order.empty_group_name",
						"non-empty string",
						`""`,
						"group.name must not be empty",
					)
					continue
				}
				cloned, c_err := arena.alloc_string(&cfg.arena, entry.value.str_val)
				if c_err != nil {
					_emit_order_oom(bag)
					return
				}
				group_name = cloned

			case "properties":
				saw_props = true
				if entry.value.kind != .Array {
					_emit_order_error(
						bag,
						DIAG_X_CSS_ORDER_TYPE_MISMATCH,
						entry.value.span,
						"css_order.type_mismatch",
						"array of strings",
						_toml_kind_name(entry.value.kind),
						"group.properties must be an array of CSS property names",
					)
					continue
				}
				props_slice = _validate_group_properties(
					cfg,
					bag,
					scratch,
					entry.value.array,
					first_prop_span,
					custom_prop_span,
					next_rank,
				)

			case:
				_emit_unknown_key(
					bag,
					scratch,
					entry.key_span,
					"css_order.unknown_key",
					"name | properties",
					entry.key,
					_GROUP_KEYS[:],
				)
			}
		}

		if !saw_name {
			_emit_order_error(
				bag,
				DIAG_X_CSS_ORDER_MISSING_KEY,
				anchor,
				"css_order.missing_key",
				"name",
				"missing in [[group]]",
				"add required key 'name' to [[group]]",
			)
		}
		if !saw_props {
			_emit_order_error(
				bag,
				DIAG_X_CSS_ORDER_MISSING_KEY,
				anchor,
				"css_order.missing_key",
				"properties",
				"missing in [[group]]",
				"add required key 'properties' to [[group]]",
			)
		}

		groups[valid_groups] = Css_Order_Group{
			name       = group_name,
			properties = props_slice,
		}
		valid_groups += 1
	}

	cfg.groups = groups[:valid_groups]
}

@(private = "file", require_results)
_validate_group_properties :: proc(
	cfg: ^Css_Order_Config,
	bag: ^diag.Diag_Bag,
	scratch: ^arena.Arena,
	prop_vals: []toml.Value,
	first_prop_span: ^[css_props.CSS_PROP_COUNT]sp.Span,
	custom_prop_span: ^sp.Span,
	next_rank: ^u16,
) -> []string {
	if len(prop_vals) == 0 {
		return nil
	}

	out, alloc_err := arena.alloc_slice(&cfg.arena, string, len(prop_vals))
	if alloc_err != nil {
		_emit_order_oom(bag)
		return nil
	}
	count := 0

	for &pv in prop_vals {
		if pv.kind != .String {
			_emit_order_error(
				bag,
				DIAG_X_CSS_ORDER_TYPE_MISMATCH,
				pv.span,
				"css_order.type_mismatch",
				"string",
				_toml_kind_name(pv.kind),
				"each entry in group.properties must be a CSS property name string",
			)
			continue
		}

		raw_name := pv.str_val
		if raw_name == "--*" {
			if cfg.custom_prop_rank != CSS_RANK_UNSPECIFIED {
				d := diag.Diagnostic{
					span      = pv.span,
					source_id = CSS_ORDER_SOURCE_ID,
					code      = DIAG_X_CSS_ORDER_DUPLICATE_PROP,
					severity  = .Error,
					tag       = "css_order.duplicate_property",
					expected  = "unique property entry",
					found     = "--*",
					hint      = `duplicate custom property wildcard "--*" in css-order.toml`,
				}
				if !sp.is_none(custom_prop_span^) {
					if labels, l_err := arena.alloc_slice(scratch, diag.Diag_Label, 1); l_err == nil {
						labels[0] = diag.Diag_Label{
							text      = "first declared here",
							span      = custom_prop_span^,
							source_id = CSS_ORDER_SOURCE_ID,
							kind      = .Prev_Decl,
						}
						d.labels = labels
					}
				}
				diag.bag_push(bag, d)
				continue
			}

			cfg.custom_prop_rank = next_rank^
			next_rank^ += 1
			custom_prop_span^ = pv.span

			cloned, c_err := arena.alloc_string(&cfg.arena, raw_name)
			if c_err != nil {
				_emit_order_oom(bag)
				return out[:count]
			}
			out[count] = cloned
			count += 1
			continue
		}

		idx, found := css_props.lookup_css_prop_index(raw_name)
		if !found {
			d := diag.Diagnostic{
				span      = pv.span,
				source_id = CSS_ORDER_SOURCE_ID,
				code      = DIAG_X_CSS_ORDER_UNKNOWN_PROP,
				severity  = .Error,
				tag       = "css_order.unknown_property",
				expected  = `known CSS property or "--*"`,
				found     = raw_name,
			}
			if suggestion, ok := css_props.closest_css_property(raw_name); ok {
				quoted, _ := arena.alloc_concat(scratch, `"`, suggestion, `"`)
				hint, _ := arena.alloc_concat(scratch, "Did you mean ", quoted, "?")
				d.hint = hint
				diag.diag_set_fix(&d, diag.Fix_Edit{
					span        = pv.span,
					replacement = quoted,
				}, .Suggestion)
			} else {
				d.hint = "unknown CSS property name in css-order.toml"
			}
			diag.bag_push(bag, d)
			continue
		}

		if cfg.prop_rank[idx] != CSS_RANK_UNSPECIFIED {
			canonical := css_props.ALL_CSS_PROPS[idx].name
			hint, _ := arena.alloc_concat(scratch, "duplicate CSS property '", canonical, "' in css-order.toml")
			d := diag.Diagnostic{
				span      = pv.span,
				source_id = CSS_ORDER_SOURCE_ID,
				code      = DIAG_X_CSS_ORDER_DUPLICATE_PROP,
				severity  = .Error,
				tag       = "css_order.duplicate_property",
				expected  = "unique CSS property",
				found     = raw_name,
				hint      = hint,
			}
			if !sp.is_none(first_prop_span[idx]) {
				if labels, l_err := arena.alloc_slice(scratch, diag.Diag_Label, 1); l_err == nil {
					labels[0] = diag.Diag_Label{
						text      = "first declared here",
						span      = first_prop_span[idx],
						source_id = CSS_ORDER_SOURCE_ID,
						kind      = .Prev_Decl,
					}
					d.labels = labels
				}
			}
			diag.bag_push(bag, d)
			continue
		}

		cfg.prop_rank[idx] = next_rank^
		next_rank^ += 1
		cfg.total_listed += 1
		first_prop_span[idx] = pv.span

		cloned, c_err := arena.alloc_string(&cfg.arena, raw_name)
		if c_err != nil {
			_emit_order_oom(bag)
			return out[:count]
		}
		out[count] = cloned
		count += 1
	}

	return out[:count]
}

@(private = "file")
_validate_shorthand_order :: proc(
	cfg: ^Css_Order_Config,
	bag: ^diag.Diag_Bag,
	scratch: ^arena.Arena,
	first_prop_span: ^[css_props.CSS_PROP_COUNT]sp.Span,
) {
	for edge in css_props.SHORTHAND_EDGES {
		sh_rank := cfg.prop_rank[edge.shorthand]
		lh_rank := cfg.prop_rank[edge.longhand]
		if sh_rank == CSS_RANK_UNSPECIFIED || lh_rank == CSS_RANK_UNSPECIFIED {
			continue
		}
		if sh_rank <= lh_rank {
			continue
		}

		sh_name := css_props.ALL_CSS_PROPS[edge.shorthand].name
		lh_name := css_props.ALL_CSS_PROPS[edge.longhand].name
		expected, _ := arena.alloc_concat(scratch, "'", sh_name, "' before '", lh_name, "'")
		found, _ := arena.alloc_concat(scratch, "'", sh_name, "' after '", lh_name, "'")
		hint, _ := arena.alloc_concat(
			scratch,
			"shorthand '",
			sh_name,
			"' must precede longhand '",
			lh_name,
			"' in css-order.toml",
		)

		d := diag.Diagnostic{
			span      = first_prop_span[edge.shorthand],
			source_id = CSS_ORDER_SOURCE_ID,
			code      = DIAG_X_CSS_ORDER_SHORTHAND_ORDER,
			severity  = .Error,
			tag       = "css_order.shorthand_after_longhand",
			expected  = expected,
			found     = found,
			hint      = hint,
		}
		if !sp.is_none(first_prop_span[edge.longhand]) {
			lbl_text, _ := arena.alloc_concat(scratch, "longhand '", lh_name, "' listed earlier here")
			if labels, l_err := arena.alloc_slice(scratch, diag.Diag_Label, 1); l_err == nil {
				labels[0] = diag.Diag_Label{
					text      = lbl_text,
					span      = first_prop_span[edge.longhand],
					source_id = CSS_ORDER_SOURCE_ID,
					kind      = .Conflict,
				}
				d.labels = labels
			}
		}
		diag.bag_push(bag, d)
	}
}

// =============================================================================
// Bounded Levenshtein Suggestion & Diagnostic Helpers
// =============================================================================

@(private = "file", require_results)
_ascii_lower :: #force_inline proc "contextless" (b: u8) -> u8 {
	if b >= 'A' && b <= 'Z' {
		return b + ('a' - 'A')
	}
	return b
}

@(private = "file", require_results)
_levenshtein :: proc "contextless" (a, b: string, case_insensitive: bool) -> int {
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
		ca := _ascii_lower(a[i - 1]) if case_insensitive else a[i - 1]
		for j in 1 ..= nb {
			cb := _ascii_lower(b[j - 1]) if case_insensitive else b[j - 1]
			cost: u8 = 0 if ca == cb else 1
			del_cost := prev[j] + 1
			ins_cost := curr[j - 1] + 1
			sub_cost := prev[j - 1] + cost
			m := min(del_cost, min(ins_cost, sub_cost))
			curr[j] = m
		}
		for j in 0 ..= nb {
			prev[j] = curr[j]
		}
	}

	return int(prev[nb])
}

@(private = "file", require_results)
_closest_candidate :: proc "contextless" (needle: string, candidates: []string) -> (best: string, ok: bool) {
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

		ci := _levenshtein(needle, cand, case_insensitive = true)
		if ci > MAX_SUGGESTION_DIST {
			continue
		}
		cs := _levenshtein(needle, cand, case_insensitive = false)
		if ci < best_ci || (ci == best_ci && cs < best_cs) {
			best_ci = ci
			best_cs = cs
			best = cand
			ok = true
		}
	}
	return best, ok
}

@(private = "file", require_results)
_toml_kind_name :: proc "contextless" (kind: toml.Value_Kind) -> string {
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
_emit_order_error :: proc(
	bag: ^diag.Diag_Bag,
	code: diag.Diag_Code,
	span: sp.Span,
	tag: string,
	expected: string,
	found: string,
	hint: string,
	flags: diag.Diag_Flags = {},
) {
	diag.bag_push(bag, diag.Diagnostic{
		span      = span,
		source_id = CSS_ORDER_SOURCE_ID,
		code      = code,
		severity  = .Error,
		flags     = flags,
		tag       = tag,
		expected  = expected,
		found     = found,
		hint      = hint,
	})
}

@(private = "file")
_emit_unknown_key :: proc(
	bag: ^diag.Diag_Bag,
	scratch: ^arena.Arena,
	key_span: sp.Span,
	tag: string,
	expected: string,
	found: string,
	candidates: []string,
) {
	d := diag.Diagnostic{
		span      = key_span,
		source_id = CSS_ORDER_SOURCE_ID,
		code      = DIAG_X_CSS_ORDER_UNKNOWN_KEY,
		severity  = .Error,
		tag       = tag,
		expected  = expected,
		found     = found,
	}

	if suggestion, ok := _closest_candidate(found, candidates); ok {
		hint, _ := arena.alloc_concat(scratch, `Did you mean "`, suggestion, `"?`)
		d.hint = hint
		diag.diag_set_fix(&d, diag.Fix_Edit{
			span        = key_span,
			replacement = suggestion,
		}, .Suggestion)
	}

	diag.bag_push(bag, d)
}

@(private = "file")
_emit_invalid_enum_value :: proc(
	bag: ^diag.Diag_Bag,
	scratch: ^arena.Arena,
	val_span: sp.Span,
	found: string,
	expected_union: string,
	candidates: []string,
	field_name: string,
) {
	d := diag.Diagnostic{
		span      = val_span,
		source_id = CSS_ORDER_SOURCE_ID,
		code      = DIAG_X_CSS_ORDER_INVALID_VALUE,
		severity  = .Error,
		tag       = "css_order.invalid_value",
		expected  = expected_union,
		found     = found,
	}

	if suggestion, ok := _closest_candidate(found, candidates); ok {
		quoted, _ := arena.alloc_concat(scratch, `"`, suggestion, `"`)
		hint, _ := arena.alloc_concat(scratch, "Did you mean ", quoted, "?")
		d.hint = hint
		diag.diag_set_fix(&d, diag.Fix_Edit{
			span        = val_span,
			replacement = quoted,
		}, .Suggestion)
	} else {
		hint, _ := arena.alloc_concat(scratch, field_name, " must be one of ", expected_union)
		d.hint = hint
	}

	diag.bag_push(bag, d)
}

@(private = "file")
_emit_order_oom :: proc(bag: ^diag.Diag_Bag) {
	_emit_order_error(
		bag,
		diag.DIAG_X_ENGINE_OOM,
		sp.SPAN_EMPTY,
		"css_order.oom",
		"",
		"",
		"out of memory while parsing css-order.toml",
		{.Fatal},
	)
}
