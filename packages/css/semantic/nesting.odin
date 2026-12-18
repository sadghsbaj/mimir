#+vet explicit-allocators
package css_semantic

import "core:mem"
import "core:strconv"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

// Default cap on expanded selectors per style rule to prevent adversarial combinatorial DoS
// from deeply nested comma-separated selector lists (e.g., 20-deep `a, b { c, d { ... } }`).
DEFAULT_MAX_EXPANDED_SELECTORS_PER_RULE :: u32(64)

// Hard byte budget for a single canonical selector string to prevent exponential O(2^N) memory bombs
// on nested self-duplicating selectors (e.g., 30-deep `.a { & & { ... } }`).
MAX_CANONICAL_SELECTOR_BYTES :: 4096

@(private = "file")
MAX_NESTING_SERIALIZE_DEPTH :: 64

// Nesting-resolved selector attached to a CSS Style_Rule with precomputed Selectors L4 specificity
// and arena-allocated trivia-normalized canonical representation (e.g. `.card > .title`, `.btn:hover`).
Resolved_Selector :: struct {
	rule_id:     css_syntax.Rule_Id,
	span:        sp.Span,
	specificity: Specificity,
	canonical:   string,
	has_nesting: bool,
	_pad:        [3]u8,
}

// Return true iff two Resolved_Selectors represent the same normalized selector.
// Suitable for downstream `noDuplicateSelectors` and `noDescendingSpecificity` rules.
@(require_results)
resolved_selectors_equal :: #force_inline proc "contextless" (a, b: Resolved_Selector) -> bool {
	return a.canonical == b.canonical
}

// Return true iff `sel` contains an explicit `&` Nesting_Selector anywhere, including inside
// functional pseudo-classes or pseudo-elements (`:is(&)`, `:not(&)`, `:has(&)`, `:nth-child(... of &)`).
@(require_results)
selector_has_nesting :: proc "contextless" (sel: css_ast.Complex_Selector) -> bool {
	if .Has_Nesting in sel.flags {
		return true
	}
	return _complex_has_nesting(sel, 0)
}

@(private = "file", require_results)
_complex_has_nesting :: proc "contextless" (sel: css_ast.Complex_Selector, depth: int) -> bool {
	if depth >= MAX_NESTING_SERIALIZE_DEPTH {
		return false
	}
	if .Has_Nesting in sel.flags {
		return true
	}
	for comp in sel.compounds {
		if .Has_Nesting in comp.flags {
			return true
		}
		for sub in comp.sub_selectors {
			switch s in sub {
			case ^css_ast.Nesting_Selector:
				if s != nil {
					return true
				}
			case ^css_ast.Pseudo_Class_Selector:
				if s != nil && _pseudo_arg_has_nesting(s.arg, depth + 1) {
					return true
				}
			case ^css_ast.Pseudo_Element_Selector:
				if s != nil && _pseudo_arg_has_nesting(s.arg, depth + 1) {
					return true
				}
			case ^css_ast.Type_Selector,
			     ^css_ast.Id_Selector,
			     ^css_ast.Class_Selector,
			     ^css_ast.Attr_Selector,
			     ^css_ast.Bogus_Sub_Selector:
			}
		}
	}
	return false
}

@(private = "file", require_results)
_pseudo_arg_has_nesting :: proc "contextless" (arg: css_ast.Pseudo_Arg, depth: int) -> bool {
	if depth >= MAX_NESTING_SERIALIZE_DEPTH {
		return false
	}
	switch arg.form {
	case .None, .Values:
		return false
	case .Selector_List:
		for inner in arg.data.selectors {
			if _complex_has_nesting(inner, depth + 1) {
				return true
			}
		}
	case .Nth:
		if arg.data.nth != nil {
			for inner in arg.data.nth.of_selectors {
				if _complex_has_nesting(inner, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_is_selector_list_pseudo :: #force_inline proc "contextless" (name: string) -> bool {
	return css_syntax.ascii_ieq(name, "not") ||
		css_syntax.ascii_ieq(name, "is") ||
		css_syntax.ascii_ieq(name, "where") ||
		css_syntax.ascii_ieq(name, "has")
}

// Return true iff `sel` contains `&` outside of `:not()`/`:is()`/`:where()`/`:has()`.
// When false (and `selector_has_nesting(sel)` is true), all `&` references live inside
// selector-list functional pseudo-classes and expand to the comma-joined parent list as a single selector.
@(private = "file", require_results)
_complex_has_direct_nesting :: proc "contextless" (sel: css_ast.Complex_Selector, depth: int) -> bool {
	if depth >= MAX_NESTING_SERIALIZE_DEPTH {
		return false
	}
	for comp in sel.compounds {
		for sub in comp.sub_selectors {
			switch s in sub {
			case ^css_ast.Nesting_Selector:
				if s != nil {
					return true
				}
			case ^css_ast.Pseudo_Class_Selector:
				if s != nil && !_is_selector_list_pseudo(s.name) && _pseudo_arg_has_direct_nesting(s.arg, depth + 1) {
					return true
				}
			case ^css_ast.Pseudo_Element_Selector:
				if s != nil && _pseudo_arg_has_direct_nesting(s.arg, depth + 1) {
					return true
				}
			case ^css_ast.Type_Selector,
			     ^css_ast.Id_Selector,
			     ^css_ast.Class_Selector,
			     ^css_ast.Attr_Selector,
			     ^css_ast.Bogus_Sub_Selector:
			}
		}
	}
	return false
}

@(private = "file", require_results)
_pseudo_arg_has_direct_nesting :: proc "contextless" (arg: css_ast.Pseudo_Arg, depth: int) -> bool {
	if depth >= MAX_NESTING_SERIALIZE_DEPTH {
		return false
	}
	switch arg.form {
	case .None, .Values:
		return false
	case .Selector_List:
		for inner in arg.data.selectors {
			if _complex_has_direct_nesting(inner, depth + 1) {
				return true
			}
		}
	case .Nth:
		if arg.data.nth != nil {
			for inner in arg.data.nth.of_selectors {
				if _complex_has_direct_nesting(inner, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

// Return true iff `s` contains a top-level combinator or comma outside `(...)` and `[...]`.
@(private = "file", require_results)
_selector_is_complex :: proc "contextless" (s: string) -> bool {
	paren_depth := 0
	bracket_depth := 0
	quote: u8 = 0
	escaped := false
	for i := 0; i < len(s); i += 1 {
		b := s[i]
		if escaped {
			escaped = false
			continue
		}
		if b == '\\' {
			escaped = true
			continue
		}
		if quote != 0 {
			if b == quote {
				quote = 0
			}
			continue
		}
		if b == '"' || b == '\'' {
			quote = b
			continue
		}
		if b == '(' {
			paren_depth += 1
			continue
		}
		if b == ')' {
			if paren_depth > 0 {
				paren_depth -= 1
			}
			continue
		}
		if b == '[' {
			bracket_depth += 1
			continue
		}
		if b == ']' {
			if bracket_depth > 0 {
				bracket_depth -= 1
			}
			continue
		}
		if paren_depth == 0 && bracket_depth == 0 {
			if b == ' ' || b == '>' || b == '+' || b == '~' || b == ',' {
				return true
			}
			if b == '|' && i + 1 < len(s) && s[i + 1] == '|' {
				return true
			}
		}
	}
	return false
}

// =============================================================================
// Internal Nesting Expansion & Trivia-Normalized Canonical Serializer
// =============================================================================

@(private = "file")
_Buf_Writer :: struct {
	buf:       ^[dynamic]u8,
	max_bytes: int,
	truncated: bool,
	oom:       bool,
}

// Expand `rule_selectors` against the parent's resolved selectors `out[parent_sel_start : parent_sel_start + parent_sel_count]`
// (indexed rather than sliced so `out` may safely grow/reallocate during expansion), appending up to
// `max_expanded` Resolved_Selector records to `out`. Returns (count_added, max_specificity, oom_hit).
@(private, require_results)
_expand_rule_selectors :: proc(
	out: ^[dynamic]Resolved_Selector,
	scratch: ^[dynamic]u8,
	rule_id: css_syntax.Rule_Id,
	rule_selectors: []css_ast.Complex_Selector,
	parent_sel_start: u32,
	parent_sel_count: u32,
	parent_max: Specificity,
	max_expanded: u32,
	sf: ^source.Source_File,
	alloc: mem.Allocator,
) -> (
	added: u32,
	rule_max_spec: Specificity,
	oom_hit: bool,
) {
	cap_limit := max_expanded if max_expanded > 0 else DEFAULT_MAX_EXPANDED_SELECTORS_PER_RULE
	has_parent := parent_sel_count > 0

	for sel in rule_selectors {
		if !has_parent {
			if canonical, spec, fast_ok := _try_fast_flat_selector(sel, sf); fast_ok {
				rule_max_spec = specificity_max(rule_max_spec, spec)
				if added < cap_limit {
					if _, err := append(out, Resolved_Selector{
						rule_id     = rule_id,
						span        = sel.span,
						specificity = spec,
						canonical   = canonical,
						has_nesting = false,
					}); err != nil {
						return added, rule_max_spec, true
					}
					added += 1
				}
				continue
			}
		}

		has_amp := selector_has_nesting(sel)
		spec: Specificity
		if has_parent {
			if has_amp {
				spec = compute_selector_specificity(sel, parent_max)
			} else {
				// Implicit leading `& ` (or `&` before relative combinator): add `parent_max` once.
				spec = specificity_add(parent_max, compute_selector_specificity(sel, parent_max))
			}
		} else {
			spec = compute_selector_specificity(sel, SPECIFICITY_ZERO)
		}
		// Always compute `rule_max_spec` across ALL selectors of the rule even after `cap_limit` is reached.
		rule_max_spec = specificity_max(rule_max_spec, spec)

		if added >= cap_limit {
			continue
		}

		if !has_parent {
			canonical, ok := _format_canonical_selector(scratch, sel, "", nil, false, sf, alloc)
			if !ok {
				return added, rule_max_spec, true
			}
			if _, err := append(out, Resolved_Selector{
				rule_id     = rule_id,
				span        = sel.span,
				specificity = spec,
				canonical   = canonical,
				has_nesting = has_amp,
			}); err != nil {
				return added, rule_max_spec, true
			}
			added += 1
			continue
		}

		// If `&` only appears inside `:not(&)`/`:is(&)`/`:where(&)`/`:has(&)`, expand once using the
		// comma-joined parent selector list instead of taking a bogus Cartesian product.
		if has_amp && !_complex_has_direct_nesting(sel, 0) {
			parent_sels := out[parent_sel_start : parent_sel_start + parent_sel_count]
			parent_canonical := parent_sels[0].canonical
			canonical, ok := _format_canonical_selector(scratch, sel, parent_canonical, parent_sels, false, sf, alloc)
			if !ok {
				return added, rule_max_spec, true
			}
			if _, err := append(out, Resolved_Selector{
				rule_id     = rule_id,
				span        = sel.span,
				specificity = spec,
				canonical   = canonical,
				has_nesting = true,
			}); err != nil {
				return added, rule_max_spec, true
			}
			added += 1
			continue
		}

		for p_idx in u32(0) ..< parent_sel_count {
			if added >= cap_limit {
				break
			}
			// Re-slice after every append to `out` so backing reallocation cannot invalidate the slice.
			parent_sels := out[parent_sel_start : parent_sel_start + parent_sel_count]
			parent_canonical := parent_sels[p_idx].canonical
			canonical, ok := _format_canonical_selector(scratch, sel, parent_canonical, parent_sels, !has_amp, sf, alloc)
			if !ok {
				return added, rule_max_spec, true
			}
			if _, err := append(out, Resolved_Selector{
				rule_id     = rule_id,
				span        = sel.span,
				specificity = spec,
				canonical   = canonical,
				has_nesting = true,
			}); err != nil {
				return added, rule_max_spec, true
			}
			added += 1
		}
	}

	return added, rule_max_spec, false
}

@(private = "file", require_results)
_has_ascii_upper :: #force_inline proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		b := s[i]
		if b >= 'A' && b <= 'Z' {
			return true
		}
	}
	return false
}

// Zero-copy fast path for flat, unescaped, single-compound simple selectors (`div`, `*`, `.cls`, `#id`):
// slices `sf.text` directly and returns exact specificity without scratch formatting or arena copying.
@(private = "file", require_results)
_try_fast_flat_selector :: #force_inline proc "contextless" (
	sel: css_ast.Complex_Selector,
	sf: ^source.Source_File,
) -> (
	canonical: string,
	spec: Specificity,
	ok: bool,
) {
	if len(sel.compounds) != 1 || (.Has_Nesting in sel.flags) || sf == nil {
		return "", {}, false
	}
	comp := sel.compounds[0]
	if comp.combinator_before != .None || (.Has_Nesting in comp.flags) {
		return "", {}, false
	}
	raw := _slice_source_span(sf, sel.span)
	if len(raw) == 0 || len(raw) > MAX_CANONICAL_SELECTOR_BYTES {
		return "", {}, false
	}

	if comp.type_sel != nil {
		if len(comp.sub_selectors) != 0 {
			return "", {}, false
		}
		ts := comp.type_sel
		if (.Has_Ns in ts.flags) || (.Escaped in ts.flags) {
			return "", {}, false
		}
		if len(raw) != len(ts.name) || _has_ascii_upper(raw) {
			return "", {}, false
		}
		is_univ := (.Universal in ts.flags) || ts.name == "*" || len(ts.name) == 0
		return raw, SPECIFICITY_ZERO if is_univ else SPECIFICITY_TYPE, true
	}

	if len(comp.sub_selectors) != 1 {
		return "", {}, false
	}
	#partial switch s in comp.sub_selectors[0] {
	case ^css_ast.Class_Selector:
		if s != nil && !(.Escaped in s.flags) && len(raw) == len(s.name) + 1 && raw[0] == '.' {
			return raw, SPECIFICITY_CLASS, true
		}
	case ^css_ast.Id_Selector:
		if s != nil && !(.Escaped in s.flags) && len(raw) == len(s.name) + 1 && raw[0] == '#' {
			return raw, SPECIFICITY_ID, true
		}
	}
	return "", {}, false
}

@(private = "file", require_results)
_format_canonical_selector :: proc(
	scratch: ^[dynamic]u8,
	sel: css_ast.Complex_Selector,
	parent_canonical: string,
	parent_sels: []Resolved_Selector,
	prepend_parent: bool,
	sf: ^source.Source_File,
	alloc: mem.Allocator,
) -> (
	string,
	bool,
) {
	clear(scratch)
	w := _Buf_Writer{
		buf       = scratch,
		max_bytes = MAX_CANONICAL_SELECTOR_BYTES,
	}
	if prepend_parent && len(parent_canonical) > 0 {
		_w_str(&w, parent_canonical)
		if len(sel.compounds) > 0 && sel.compounds[0].combinator_before != .None {
			_w_combinator(&w, sel.compounds[0].combinator_before)
		} else {
			_w_byte(&w, ' ')
		}
		_write_complex_selector(&w, sel, parent_canonical, parent_sels, sf, skip_leading_comb = true, in_sel_list_pseudo = false, depth = 0)
	} else {
		_write_complex_selector(&w, sel, parent_canonical, parent_sels, sf, skip_leading_comb = false, in_sel_list_pseudo = false, depth = 0)
	}

	if w.oom {
		return "", false
	}
	if len(scratch^) == 0 {
		return "", true
	}
	dup, err := non_zero_make([]u8, len(scratch^), alloc)
	if err != nil {
		return "", false
	}
	copy(dup, scratch[:])
	return string(dup), true
}

@(private, require_results)
_buf_write_byte :: #force_inline proc(buf: ^[dynamic]u8, b: u8) -> bool {
	_, err := append(buf, b)
	return err == nil
}

@(private, require_results)
_buf_write_str :: #force_inline proc(buf: ^[dynamic]u8, s: string) -> bool {
	if len(s) == 0 {
		return true
	}
	_, err := append(buf, ..transmute([]u8)s)
	return err == nil
}

@(private = "file")
_w_byte :: #force_inline proc(w: ^_Buf_Writer, b: u8) {
	if w.oom || w.truncated {
		return
	}
	if w.max_bytes > 0 && len(w.buf^) >= w.max_bytes {
		w.truncated = true
		return
	}
	if _, err := append(w.buf, b); err != nil {
		w.oom = true
	}
}

@(private = "file")
_w_str :: proc(w: ^_Buf_Writer, s: string) {
	if len(s) == 0 || w.oom || w.truncated {
		return
	}
	to_write := s
	if w.max_bytes > 0 {
		rem := w.max_bytes - len(w.buf^)
		if rem <= 0 {
			w.truncated = true
			return
		}
		if len(to_write) > rem {
			to_write = to_write[:rem]
			w.truncated = true
		}
	}
	if _, err := append(w.buf, ..transmute([]u8)to_write); err != nil {
		w.oom = true
	}
}

@(private = "file")
_w_lower :: proc(w: ^_Buf_Writer, s: string) {
	for i in 0 ..< len(s) {
		if w.oom || w.truncated {
			return
		}
		_w_byte(w, css_syntax.ascii_to_lower(s[i]))
	}
}

@(private = "file")
_w_i32 :: proc(w: ^_Buf_Writer, v: i32) {
	tmp: [16]u8 = ---
	s := strconv.write_int(tmp[:], i64(v), 10)
	_w_str(w, s)
}

@(private = "file")
_w_parent_list :: proc(w: ^_Buf_Writer, parent_sels: []Resolved_Selector) {
	for ps, idx in parent_sels {
		if w.oom || w.truncated {
			return
		}
		if idx > 0 {
			_w_str(w, ", ")
		}
		_w_str(w, ps.canonical)
	}
}

@(private = "file")
_w_combinator :: proc(w: ^_Buf_Writer, comb: css_ast.Combinator) {
	switch comb {
	case .None:
	case .Descendant:
		_w_byte(w, ' ')
	case .Child:
		_w_str(w, " > ")
	case .Next_Sibling:
		_w_str(w, " + ")
	case .Subsequent_Sibling:
		_w_str(w, " ~ ")
	case .Column:
		_w_str(w, " || ")
	case .Deep_Vue:
		_w_str(w, " >>> ")
	}
}

@(private = "file")
_w_leading_combinator :: proc(w: ^_Buf_Writer, comb: css_ast.Combinator) {
	switch comb {
	case .None, .Descendant:
	case .Child:
		_w_str(w, "> ")
	case .Next_Sibling:
		_w_str(w, "+ ")
	case .Subsequent_Sibling:
		_w_str(w, "~ ")
	case .Column:
		_w_str(w, "|| ")
	case .Deep_Vue:
		_w_str(w, ">>> ")
	}
}

@(private = "file")
_write_complex_selector :: proc(
	w: ^_Buf_Writer,
	sel: css_ast.Complex_Selector,
	parent_canonical: string,
	parent_sels: []Resolved_Selector,
	sf: ^source.Source_File,
	skip_leading_comb: bool,
	in_sel_list_pseudo: bool,
	depth: int,
) {
	if depth >= MAX_NESTING_SERIALIZE_DEPTH || w.oom || w.truncated {
		return
	}
	single_compound := len(sel.compounds) == 1
	for comp, idx in sel.compounds {
		if w.oom || w.truncated {
			return
		}
		if idx == 0 {
			if !skip_leading_comb && comp.combinator_before != .None {
				_w_leading_combinator(w, comp.combinator_before)
			}
		} else {
			_w_combinator(w, comp.combinator_before)
		}
		_write_compound_selector(w, comp, parent_canonical, parent_sels, sf, in_sel_list_pseudo, single_compound, depth + 1)
	}
}

@(private = "file")
_write_compound_selector :: proc(
	w: ^_Buf_Writer,
	comp: css_ast.Compound_Selector,
	parent_canonical: string,
	parent_sels: []Resolved_Selector,
	sf: ^source.Source_File,
	in_sel_list_pseudo: bool,
	single_compound: bool,
	depth: int,
) {
	if depth >= MAX_NESTING_SERIALIZE_DEPTH || w.oom || w.truncated {
		return
	}
	if comp.type_sel != nil {
		if .Has_Ns in comp.type_sel.flags {
			_w_str(w, comp.type_sel.ns)
			_w_byte(w, '|')
		}
		_w_lower(w, comp.type_sel.name)
	}

	for sub, sub_idx in comp.sub_selectors {
		if w.oom || w.truncated {
			return
		}
		switch s in sub {
		case ^css_ast.Type_Selector:
			if s == nil {
				continue
			}
			// Glued suffix after `&` (e.g., `&__title`, `&--mod`): preserve exact case.
			if .Has_Ns in s.flags {
				_w_str(w, s.ns)
				_w_byte(w, '|')
			}
			_w_str(w, s.name)

		case ^css_ast.Id_Selector:
			if s == nil {
				continue
			}
			_w_byte(w, '#')
			_w_str(w, s.name)

		case ^css_ast.Class_Selector:
			if s == nil {
				continue
			}
			_w_byte(w, '.')
			_w_str(w, s.name)

		case ^css_ast.Nesting_Selector:
			if s == nil {
				continue
			}
			attached := comp.type_sel != nil || sub_idx > 0
			if in_sel_list_pseudo && len(parent_sels) > 1 {
				// Inside `:not(&)`/`:is(&)`/`:where(&)`/`:has(&)` with a multi-selector parent list,
				// expand `&` to the full comma-joined parent list (wrapped in `:is(...)` if compound-attached or combined).
				if attached || len(comp.sub_selectors) > 1 || !single_compound {
					_w_str(w, ":is(")
					_w_parent_list(w, parent_sels)
					_w_byte(w, ')')
				} else {
					_w_parent_list(w, parent_sels)
				}
			} else if len(parent_canonical) > 0 {
				// When `&` is attached after another simple selector inside a compound (e.g. `.c&`)
				// and the parent selector is complex (e.g. `.a > .b`), wrap parent in `:is(...)`.
				if attached && _selector_is_complex(parent_canonical) {
					_w_str(w, ":is(")
					_w_str(w, parent_canonical)
					_w_byte(w, ')')
				} else {
					_w_str(w, parent_canonical)
				}
			} else {
				_w_byte(w, '&')
			}

		case ^css_ast.Attr_Selector:
			if s == nil {
				continue
			}
			_write_attr_selector(w, s, sf)

		case ^css_ast.Pseudo_Class_Selector:
			if s == nil {
				continue
			}
			_w_byte(w, ':')
			_w_lower(w, s.name)
			if .Functional in s.flags {
				_w_byte(w, '(')
				child_in_sel_list := in_sel_list_pseudo || _is_selector_list_pseudo(s.name)
				_write_pseudo_arg(w, s.arg, parent_canonical, parent_sels, sf, child_in_sel_list, depth + 1)
				_w_byte(w, ')')
			}

		case ^css_ast.Pseudo_Element_Selector:
			if s == nil {
				continue
			}
			if .Legacy_Single in s.flags {
				_w_byte(w, ':')
			} else {
				_w_str(w, "::")
			}
			_w_lower(w, s.name)
			if .Functional in s.flags {
				_w_byte(w, '(')
				_write_pseudo_arg(w, s.arg, parent_canonical, parent_sels, sf, false, depth + 1)
				_w_byte(w, ')')
			}

		case ^css_ast.Bogus_Sub_Selector:
			if s != nil {
				_w_str(w, _slice_source_span(sf, s.span))
			}
		}
	}
}

@(private = "file")
_write_attr_selector :: proc(w: ^_Buf_Writer, attr: ^css_ast.Attr_Selector, sf: ^source.Source_File) {
	_w_byte(w, '[')
	if .Has_Ns in attr.flags {
		_w_str(w, attr.ns)
		_w_byte(w, '|')
	}
	_w_str(w, attr.name)
	if attr.matcher != .None {
		switch attr.matcher {
		case .None:
		case .Exact:
			_w_byte(w, '=')
		case .Includes:
			_w_str(w, "~=")
		case .Dash_Match:
			_w_str(w, "|=")
		case .Prefix:
			_w_str(w, "^=")
		case .Suffix:
			_w_str(w, "$=")
		case .Substring:
			_w_str(w, "*=")
		}
		raw_val := _slice_source_span(sf, attr.value_span)
		if len(raw_val) > 0 {
			_w_str(w, raw_val)
		} else {
			_w_str(w, attr.value)
		}
		switch attr.modifier {
		case .None:
		case .I:
			_w_str(w, " i")
		case .S:
			_w_str(w, " s")
		}
	}
	_w_byte(w, ']')
}

@(private = "file")
_write_pseudo_arg :: proc(
	w: ^_Buf_Writer,
	arg: css_ast.Pseudo_Arg,
	parent_canonical: string,
	parent_sels: []Resolved_Selector,
	sf: ^source.Source_File,
	in_sel_list_pseudo: bool,
	depth: int,
) {
	if depth >= MAX_NESTING_SERIALIZE_DEPTH || w.oom || w.truncated {
		return
	}
	switch arg.form {
	case .None:
	case .Selector_List:
		for inner, idx in arg.data.selectors {
			if w.oom || w.truncated {
				return
			}
			if idx > 0 {
				_w_str(w, ", ")
			}
			_write_complex_selector(w, inner, parent_canonical, parent_sels, sf, skip_leading_comb = false, in_sel_list_pseudo = in_sel_list_pseudo, depth = depth + 1)
		}
	case .Nth:
		nth := arg.data.nth
		if nth == nil {
			return
		}
		if .Is_Odd in nth.flags {
			_w_str(w, "odd")
		} else if .Is_Even in nth.flags {
			_w_str(w, "even")
		} else if nth.a == 0 {
			_w_i32(w, nth.b)
		} else {
			if nth.a == 1 {
				_w_byte(w, 'n')
			} else if nth.a == -1 {
				_w_str(w, "-n")
			} else {
				_w_i32(w, nth.a)
				_w_byte(w, 'n')
			}
			if nth.b > 0 {
				_w_byte(w, '+')
				_w_i32(w, nth.b)
			} else if nth.b < 0 {
				_w_i32(w, nth.b)
			}
		}
		if len(nth.of_selectors) > 0 {
			_w_str(w, " of ")
			for inner, idx in nth.of_selectors {
				if w.oom || w.truncated {
					return
				}
				if idx > 0 {
					_w_str(w, ", ")
				}
				_write_complex_selector(w, inner, parent_canonical, parent_sels, sf, skip_leading_comb = false, in_sel_list_pseudo = false, depth = depth + 1)
			}
		}
	case .Values:
		_write_component_values_canonical(w, arg.data.values, sf, depth + 1)
	}
}

@(private = "file")
_write_component_values_canonical :: proc(
	w: ^_Buf_Writer,
	values: []css_ast.Component_Value,
	sf: ^source.Source_File,
	depth: int,
) {
	if depth >= MAX_NESTING_SERIALIZE_DEPTH || w.oom || w.truncated {
		return
	}
	for cv, idx in values {
		if w.oom || w.truncated {
			return
		}
		if idx > 0 && (.Preceding_Whitespace in cv.flags) {
			_w_byte(w, ' ')
		}
		switch cv.kind {
		case .Function:
			if cv.payload.func != nil {
				_w_str(w, cv.payload.func.name)
				_w_byte(w, '(')
				_write_component_values_canonical(w, cv.payload.func.args, sf, depth + 1)
				_w_byte(w, ')')
			}
		case .Simple_Block:
			if cv.payload.block != nil {
				open_b: u8 = '('
				close_b: u8 = ')'
				#partial switch cv.payload.block.delim {
				case .Brack:
					open_b = '['
					close_b = ']'
				case .Curly:
					open_b = '{'
					close_b = '}'
				}
				_w_byte(w, open_b)
				_write_component_values_canonical(w, cv.payload.block.values, sf, depth + 1)
				_w_byte(w, close_b)
			}
		case .If_Function, .Attr_Function, .Ident, .Dashed_Ident, .String, .Number, .Percentage,
		     .Dimension, .Hash, .Url, .Unicode_Range, .Delim, .At_Keyword, .Bogus:
			_w_str(w, _slice_source_span(sf, cv.span))
		}
	}
}
