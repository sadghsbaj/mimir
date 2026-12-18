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

// =============================================================================
// Internal Nesting Expansion & Trivia-Normalized Canonical Serializer
// =============================================================================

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
		if added >= cap_limit {
			break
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
		rule_max_spec = specificity_max(rule_max_spec, spec)

		if !has_parent {
			canonical, ok := _format_canonical_selector(scratch, sel, "", false, sf, alloc)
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

		for p_idx in u32(0) ..< parent_sel_count {
			if added >= cap_limit {
				break
			}
			parent_canonical := out[parent_sel_start + p_idx].canonical
			canonical, ok := _format_canonical_selector(scratch, sel, parent_canonical, !has_amp, sf, alloc)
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
_format_canonical_selector :: proc(
	scratch: ^[dynamic]u8,
	sel: css_ast.Complex_Selector,
	parent_canonical: string,
	prepend_parent: bool,
	sf: ^source.Source_File,
	alloc: mem.Allocator,
) -> (
	string,
	bool,
) {
	clear(scratch)
	if prepend_parent && len(parent_canonical) > 0 {
		_buf_write_str(scratch, parent_canonical)
		if len(sel.compounds) > 0 && sel.compounds[0].combinator_before != .None {
			_buf_write_combinator(scratch, sel.compounds[0].combinator_before)
		} else {
			_buf_write_byte(scratch, ' ')
		}
		_write_complex_selector(scratch, sel, parent_canonical, sf, skip_leading_comb = true, depth = 0)
	} else {
		_write_complex_selector(scratch, sel, parent_canonical, sf, skip_leading_comb = false, depth = 0)
	}

	if len(scratch^) == 0 {
		return "", true
	}
	dup, err := make([]u8, len(scratch^), alloc)
	if err != nil {
		return "", false
	}
	copy(dup, scratch[:])
	return string(dup), true
}

@(private)
_buf_write_byte :: #force_inline proc(buf: ^[dynamic]u8, b: u8) {
	_, _ = append(buf, b)
}

@(private)
_buf_write_str :: #force_inline proc(buf: ^[dynamic]u8, s: string) {
	if len(s) > 0 {
		_, _ = append(buf, ..transmute([]u8)s)
	}
}

@(private = "file")
_buf_write_lower :: proc(buf: ^[dynamic]u8, s: string) {
	for i in 0 ..< len(s) {
		_buf_write_byte(buf, css_syntax.ascii_to_lower(s[i]))
	}
}

@(private = "file")
_buf_write_i32 :: proc(buf: ^[dynamic]u8, v: i32) {
	tmp: [16]u8 = ---
	s := strconv.write_int(tmp[:], i64(v), 10)
	_buf_write_str(buf, s)
}

@(private = "file")
_buf_write_combinator :: proc(buf: ^[dynamic]u8, comb: css_ast.Combinator) {
	switch comb {
	case .None:
	case .Descendant:
		_buf_write_byte(buf, ' ')
	case .Child:
		_buf_write_str(buf, " > ")
	case .Next_Sibling:
		_buf_write_str(buf, " + ")
	case .Subsequent_Sibling:
		_buf_write_str(buf, " ~ ")
	case .Column:
		_buf_write_str(buf, " || ")
	case .Deep_Vue:
		_buf_write_str(buf, " >>> ")
	}
}

@(private = "file")
_buf_write_leading_combinator :: proc(buf: ^[dynamic]u8, comb: css_ast.Combinator) {
	switch comb {
	case .None, .Descendant:
	case .Child:
		_buf_write_str(buf, "> ")
	case .Next_Sibling:
		_buf_write_str(buf, "+ ")
	case .Subsequent_Sibling:
		_buf_write_str(buf, "~ ")
	case .Column:
		_buf_write_str(buf, "|| ")
	case .Deep_Vue:
		_buf_write_str(buf, ">>> ")
	}
}

@(private = "file")
_write_complex_selector :: proc(
	buf: ^[dynamic]u8,
	sel: css_ast.Complex_Selector,
	parent_canonical: string,
	sf: ^source.Source_File,
	skip_leading_comb: bool,
	depth: int,
) {
	if depth >= MAX_NESTING_SERIALIZE_DEPTH {
		return
	}
	for comp, idx in sel.compounds {
		if idx == 0 {
			if !skip_leading_comb && comp.combinator_before != .None {
				_buf_write_leading_combinator(buf, comp.combinator_before)
			}
		} else {
			_buf_write_combinator(buf, comp.combinator_before)
		}
		_write_compound_selector(buf, comp, parent_canonical, sf, depth + 1)
	}
}

@(private = "file")
_write_compound_selector :: proc(
	buf: ^[dynamic]u8,
	comp: css_ast.Compound_Selector,
	parent_canonical: string,
	sf: ^source.Source_File,
	depth: int,
) {
	if depth >= MAX_NESTING_SERIALIZE_DEPTH {
		return
	}
	if comp.type_sel != nil {
		if .Has_Ns in comp.type_sel.flags {
			_buf_write_str(buf, comp.type_sel.ns)
			_buf_write_byte(buf, '|')
		}
		_buf_write_lower(buf, comp.type_sel.name)
	}

	for sub in comp.sub_selectors {
		switch s in sub {
		case ^css_ast.Type_Selector:
			if s == nil {
				continue
			}
			// Glued suffix after `&` (e.g., `&__title`, `&--mod`): preserve exact case.
			if .Has_Ns in s.flags {
				_buf_write_str(buf, s.ns)
				_buf_write_byte(buf, '|')
			}
			_buf_write_str(buf, s.name)

		case ^css_ast.Id_Selector:
			if s == nil {
				continue
			}
			_buf_write_byte(buf, '#')
			_buf_write_str(buf, s.name)

		case ^css_ast.Class_Selector:
			if s == nil {
				continue
			}
			_buf_write_byte(buf, '.')
			_buf_write_str(buf, s.name)

		case ^css_ast.Nesting_Selector:
			if s == nil {
				continue
			}
			if len(parent_canonical) > 0 {
				_buf_write_str(buf, parent_canonical)
			} else {
				_buf_write_byte(buf, '&')
			}

		case ^css_ast.Attr_Selector:
			if s == nil {
				continue
			}
			_write_attr_selector(buf, s, sf)

		case ^css_ast.Pseudo_Class_Selector:
			if s == nil {
				continue
			}
			_buf_write_byte(buf, ':')
			_buf_write_lower(buf, s.name)
			if .Functional in s.flags {
				_buf_write_byte(buf, '(')
				_write_pseudo_arg(buf, s.arg, parent_canonical, sf, depth + 1)
				_buf_write_byte(buf, ')')
			}

		case ^css_ast.Pseudo_Element_Selector:
			if s == nil {
				continue
			}
			if .Legacy_Single in s.flags {
				_buf_write_byte(buf, ':')
			} else {
				_buf_write_str(buf, "::")
			}
			_buf_write_lower(buf, s.name)
			if .Functional in s.flags {
				_buf_write_byte(buf, '(')
				_write_pseudo_arg(buf, s.arg, parent_canonical, sf, depth + 1)
				_buf_write_byte(buf, ')')
			}

		case ^css_ast.Bogus_Sub_Selector:
			if s != nil {
				_buf_write_str(buf, _slice_source_span(sf, s.span))
			}
		}
	}
}

@(private = "file")
_write_attr_selector :: proc(buf: ^[dynamic]u8, attr: ^css_ast.Attr_Selector, sf: ^source.Source_File) {
	_buf_write_byte(buf, '[')
	if .Has_Ns in attr.flags {
		_buf_write_str(buf, attr.ns)
		_buf_write_byte(buf, '|')
	}
	_buf_write_str(buf, attr.name)
	if attr.matcher != .None {
		switch attr.matcher {
		case .None:
		case .Exact:
			_buf_write_byte(buf, '=')
		case .Includes:
			_buf_write_str(buf, "~=")
		case .Dash_Match:
			_buf_write_str(buf, "|=")
		case .Prefix:
			_buf_write_str(buf, "^=")
		case .Suffix:
			_buf_write_str(buf, "$=")
		case .Substring:
			_buf_write_str(buf, "*=")
		}
		raw_val := _slice_source_span(sf, attr.value_span)
		if len(raw_val) > 0 {
			_buf_write_str(buf, raw_val)
		} else {
			_buf_write_str(buf, attr.value)
		}
		switch attr.modifier {
		case .None:
		case .I:
			_buf_write_str(buf, " i")
		case .S:
			_buf_write_str(buf, " s")
		}
	}
	_buf_write_byte(buf, ']')
}

@(private = "file")
_write_pseudo_arg :: proc(
	buf: ^[dynamic]u8,
	arg: css_ast.Pseudo_Arg,
	parent_canonical: string,
	sf: ^source.Source_File,
	depth: int,
) {
	if depth >= MAX_NESTING_SERIALIZE_DEPTH {
		return
	}
	switch arg.form {
	case .None:
	case .Selector_List:
		for inner, idx in arg.data.selectors {
			if idx > 0 {
				_buf_write_str(buf, ", ")
			}
			_write_complex_selector(buf, inner, parent_canonical, sf, skip_leading_comb = false, depth = depth + 1)
		}
	case .Nth:
		nth := arg.data.nth
		if nth == nil {
			return
		}
		if .Is_Odd in nth.flags {
			_buf_write_str(buf, "odd")
		} else if .Is_Even in nth.flags {
			_buf_write_str(buf, "even")
		} else if nth.a == 0 {
			_buf_write_i32(buf, nth.b)
		} else {
			if nth.a == 1 {
				_buf_write_byte(buf, 'n')
			} else if nth.a == -1 {
				_buf_write_str(buf, "-n")
			} else {
				_buf_write_i32(buf, nth.a)
				_buf_write_byte(buf, 'n')
			}
			if nth.b > 0 {
				_buf_write_byte(buf, '+')
				_buf_write_i32(buf, nth.b)
			} else if nth.b < 0 {
				_buf_write_i32(buf, nth.b)
			}
		}
		if len(nth.of_selectors) > 0 {
			_buf_write_str(buf, " of ")
			for inner, idx in nth.of_selectors {
				if idx > 0 {
					_buf_write_str(buf, ", ")
				}
				_write_complex_selector(buf, inner, parent_canonical, sf, skip_leading_comb = false, depth = depth + 1)
			}
		}
	case .Values:
		_write_component_values_canonical(buf, arg.data.values, sf, depth + 1)
	}
}

@(private = "file")
_write_component_values_canonical :: proc(
	buf: ^[dynamic]u8,
	values: []css_ast.Component_Value,
	sf: ^source.Source_File,
	depth: int,
) {
	if depth >= MAX_NESTING_SERIALIZE_DEPTH {
		return
	}
	for cv, idx in values {
		if idx > 0 && (.Preceding_Whitespace in cv.flags) {
			_buf_write_byte(buf, ' ')
		}
		switch cv.kind {
		case .Function:
			if cv.payload.func != nil {
				_buf_write_str(buf, cv.payload.func.name)
				_buf_write_byte(buf, '(')
				_write_component_values_canonical(buf, cv.payload.func.args, sf, depth + 1)
				_buf_write_byte(buf, ')')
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
				_buf_write_byte(buf, open_b)
				_write_component_values_canonical(buf, cv.payload.block.values, sf, depth + 1)
				_buf_write_byte(buf, close_b)
			}
		case .If_Function, .Attr_Function, .Ident, .Dashed_Ident, .String, .Number, .Percentage,
		     .Dimension, .Hash, .Url, .Unicode_Range, .Delim, .At_Keyword, .Bogus:
			_buf_write_str(buf, _slice_source_span(sf, cv.span))
		}
	}
}
