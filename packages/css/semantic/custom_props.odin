#+vet explicit-allocators
package css_semantic

import "mimir:source"
import sp "mimir:span"
import "mimir:str"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"
import css_values "mimir_css:values"

// Optional override callback for `@property` `syntax` and `initial-value` validation.
// When nil, `mimir_css:values` (`parse_property_syntax` + `validate_property_value`) is used by default.
Property_Syntax_Validator :: proc(
	syntax_raw: string,
	initial_values: []css_ast.Component_Value,
	sf: ^source.Source_File,
	user_data: rawptr,
) -> (
	syntax_ok: bool,
	initial_ok: bool,
)

// Host-injected synthetic custom property (e.g., Svelte/Vue/Tailwind `@theme` or design tokens).
Synthetic_Custom_Property :: struct {
	name:      string,
	is_global: bool,
}

// Columnar SoA record for a custom property (`--*`) declaration.
// `#soa_split` decomposes `span` into parallel `start`/`end` u32 columns.
Custom_Prop_Entry :: struct {
	atom:            str.Atom,
	rule_id:         css_syntax.Rule_Id,
	decl_node_id:    css_syntax.Node_Id,
	#soa_split span: sp.Span,
	prev_same_atom:  u32,
	is_global:       bool,
	is_important:    bool,
	_pad:            [2]u8,
}

// Registered `@property --name { ... }` descriptor record.
At_Property_Entry :: struct {
	atom:               str.Atom,
	node_id:            css_syntax.Node_Id,
	span:               sp.Span,
	name:               string,
	syntax_raw:         string,
	parsed_syntax:      css_values.Property_Syntax,
	inherits_val:       string,
	initial_value_span: sp.Span,
	has_syntax:         bool,
	has_parsed_syntax:  bool,
	has_inherits:       bool,
	has_initial_value:  bool,
	is_valid:           bool,
}

// Columnar SoA record for a `var(--name, fallback?)` reference.
Var_Ref_Entry :: struct {
	atom:             str.Atom,
	rule_id:          css_syntax.Rule_Id,
	decl_node_id:     css_syntax.Node_Id,
	#soa_split span:  sp.Span,
	resolved_prop:    css_syntax.Custom_Prop_Id,
	resolved_at_prop: css_syntax.At_Property_Id,
	has_fallback:     bool,
	is_synthetic:     bool,
	is_resolved:      bool,
	is_cyclic:        bool,
}

// =============================================================================
// Internal Helpers: Source Slicing, Global Scope Detection, `@property`, `var()`
// =============================================================================

@(private = "file")
MAX_VALUE_SCAN_DEPTH :: 128

@(private, require_results)
_pack_rule_atom :: #force_inline proc "contextless" (
	rule_id: css_syntax.Rule_Id,
	atom: str.Atom,
) -> u64 {
	return (u64(rule_id) << 32) | u64(atom)
}

@(private, require_results)
_slice_source_span :: #force_inline proc "contextless" (
	sf: ^source.Source_File,
	span: sp.Span,
) -> string {
	if sf == nil || !sp.is_valid(span) {
		return ""
	}
	local, ok := sp.unshift(span, sf.desc.base_offset)
	if !ok {
		return ""
	}
	text, s_ok := sp.slice(local, sf.text)
	return text if s_ok else ""
}

@(private, require_results)
_cv_ident_text :: #force_inline proc "contextless" (
	sf: ^source.Source_File,
	cv: css_ast.Component_Value,
) -> string {
	if cv.kind != .Ident && cv.kind != .Dashed_Ident {
		return ""
	}
	if .Escaped in cv.flags && cv.payload.decoded != nil {
		return cv.payload.decoded.text
	}
	return _slice_source_span(sf, cv.span)
}

@(private, require_results)
_cv_string_text :: proc "contextless" (
	sf: ^source.Source_File,
	cv: css_ast.Component_Value,
) -> (
	string,
	bool,
) {
	if cv.kind != .String {
		return "", false
	}
	if .Escaped in cv.flags && cv.payload.decoded != nil {
		return cv.payload.decoded.text, true
	}
	raw := _slice_source_span(sf, cv.span)
	if len(raw) >= 2 && (raw[0] == '"' || raw[0] == '\'') && raw[len(raw) - 1] == raw[0] {
		return raw[1:len(raw) - 1], true
	}
	return raw, len(raw) > 0
}

// Return true iff a Style_Rule's selector list declares a global custom-property scope:
// `:root`, `html`, `:host`, `:host(...)`, `:global(:root)`, `:global(html)`, `:where(:root)`.
@(private, require_results)
_style_rule_is_global_scope :: proc "contextless" (sels: []css_ast.Complex_Selector) -> bool {
	for sel in sels {
		if _complex_selector_is_global_scope(sel, 0) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_complex_selector_is_global_scope :: proc "contextless" (
	sel: css_ast.Complex_Selector,
	depth: int,
) -> bool {
	if depth >= 16 || len(sel.compounds) != 1 {
		return false
	}
	comp := sel.compounds[0]
	if comp.combinator_before != .None {
		return false
	}

	// `html` (bare type selector with no extra restrictive sub-selectors)
	if comp.type_sel != nil {
		if len(comp.sub_selectors) == 0 &&
		   !(.Universal in comp.type_sel.flags) &&
		   css_syntax.ascii_ieq(comp.type_sel.name, "html") {
			return true
		}
		return false
	}

	if len(comp.sub_selectors) != 1 {
		return false
	}

	pc, is_pc := comp.sub_selectors[0].(^css_ast.Pseudo_Class_Selector)
	if !is_pc || pc == nil {
		return false
	}

	if css_syntax.ascii_ieq(pc.name, "root") || css_syntax.ascii_ieq(pc.name, "host") {
		return true
	}

	// Unwrap `:global(:root)`, `:global(html)`, `:where(:root)`, `:is(:root)`.
	if (.Functional in pc.flags) &&
	   pc.arg.form == .Selector_List &&
	   (css_syntax.ascii_ieq(pc.name, "global") ||
	    css_syntax.ascii_ieq(pc.name, "where") ||
	    css_syntax.ascii_ieq(pc.name, "is")) {
		for inner in pc.arg.data.selectors {
			if _complex_selector_is_global_scope(inner, depth + 1) {
				return true
			}
		}
	}

	return false
}

// Register a custom property declaration (`--*`) into the semantic model and return its interned atom.
@(private)
_register_custom_prop :: proc(
	b: ^_Semantic_Builder,
	name: string,
	rule_id: css_syntax.Rule_Id,
	decl_node_id: css_syntax.Node_Id,
	span: sp.Span,
	is_global: bool,
	is_important: bool,
) -> str.Atom {
	if len(name) == 0 {
		return str.ATOM_EMPTY
	}
	atom, err := str.interner_intern_copy(&b.sem.interner, name)
	if err != nil {
		b.oom_hit = true
		return str.ATOM_EMPTY
	}

	prev_id := u32(css_syntax.CUSTOM_PROP_ID_NONE)
	if existing, ok := b.sem.custom_prop_head[atom]; ok {
		prev_id = u32(existing)
	}

	id := css_syntax.Custom_Prop_Id(len(b.sem.custom_props))
	if _, a_err := append_soa(
		&b.sem.custom_props,
		Custom_Prop_Entry{
			atom           = atom,
			rule_id        = rule_id,
			decl_node_id   = decl_node_id,
			span           = span,
			prev_same_atom = prev_id,
			is_global      = is_global,
			is_important   = is_important,
		},
	); a_err != nil {
		b.oom_hit = true
		return str.ATOM_EMPTY
	}

	if !_map_set(b, &b.sem.custom_prop_head, atom, id) {
		return atom
	}
	if !css_syntax.rule_id_is_none(rule_id) {
		if !_map_set(b, &b.sem.rule_custom_props, _pack_rule_atom(rule_id, atom), id) {
			return atom
		}
	}
	if is_global {
		_ = _map_set(b, &b.sem.global_custom_props, atom, id)
	}
	return atom
}

// Validate and register an `@property --name { ... }` at-rule.
@(private)
_register_at_property :: proc(b: ^_Semantic_Builder, rule: ^css_ast.Property_Rule) {
	if rule == nil || len(rule.name) == 0 {
		return
	}
	atom, err := str.interner_intern_copy(&b.sem.interner, rule.name)
	if err != nil {
		b.oom_hit = true
		return
	}

	syntax_raw := ""
	syntax_vals: []css_ast.Component_Value
	syntax_str_ok := false
	has_syntax := false
	syntax_span := sp.SPAN_NONE

	inherits_val := ""
	inherits_ok := false
	has_inherits := false
	inherits_span := sp.SPAN_NONE

	initial_values: []css_ast.Component_Value
	initial_span := sp.SPAN_NONE
	has_initial := false
	initial_important := false

	for decl in rule.declarations {
		if decl == nil {
			continue
		}
		is_imp := .Is_Important in decl.flags
		if css_syntax.ascii_ieq(decl.name, "syntax") {
			has_syntax = true
			syntax_span = decl.span
			if !is_imp && len(decl.values) == 1 && decl.values[0].kind == .String {
				s, ok := _cv_string_text(b.sf, decl.values[0])
				if ok {
					syntax_raw = s
					syntax_vals = decl.values
					syntax_str_ok = true
				} else {
					syntax_raw = ""
					syntax_vals = nil
					syntax_str_ok = false
				}
			} else {
				syntax_raw = ""
				syntax_vals = nil
				syntax_str_ok = false
			}
		} else if css_syntax.ascii_ieq(decl.name, "inherits") {
			has_inherits = true
			inherits_span = decl.span
			if !is_imp && len(decl.values) == 1 && decl.values[0].kind == .Ident {
				val := _cv_ident_text(b.sf, decl.values[0])
				inherits_val = val
				inherits_ok = css_syntax.ascii_ieq(val, "true") || css_syntax.ascii_ieq(val, "false")
			} else {
				inherits_val = ""
				inherits_ok = false
			}
		} else if css_syntax.ascii_ieq(decl.name, "initial-value") {
			has_initial = true
			initial_important = is_imp
			initial_values = decl.values
			if len(decl.values) > 0 {
				initial_span = sp.merge(decl.values[0].span, decl.values[len(decl.values) - 1].span)
			} else {
				initial_span = decl.span
			}
		}
	}

	parsed_syntax: css_values.Property_Syntax
	has_parsed_syntax := false
	syntax_valid := false
	initial_valid := false
	if b.opts.property_syntax_validator != nil {
		if has_syntax && syntax_str_ok {
			syntax_valid, initial_valid = b.opts.property_syntax_validator(
				syntax_raw,
				initial_values,
				b.sf,
				b.opts.property_syntax_user_data,
			)
			if initial_important {
				initial_valid = false
			}
		}
	} else if has_syntax && syntax_str_ok {
		parsed_syntax, syntax_valid = css_values.parse_css_type_values(b.a, syntax_vals, b.sf, nil, &b.oom_hit)
		if b.oom_hit {
			return
		}
		if syntax_valid {
			has_parsed_syntax = true
			if initial_important {
				initial_valid = false
			} else if parsed_syntax.is_universal {
				if has_initial {
					initial_valid = css_values.validate_property_value(parsed_syntax, initial_values, b.sf)
				} else {
					initial_valid = true
				}
			} else {
				initial_valid = has_initial && css_values.validate_property_value(parsed_syntax, initial_values, b.sf)
			}
		}
	}

	is_valid := syntax_valid && has_inherits && inherits_ok && initial_valid

	id := css_syntax.At_Property_Id(len(b.sem.at_properties))
	if _, a_err := append(
		&b.sem.at_properties,
		At_Property_Entry{
			atom               = atom,
			node_id            = rule.id,
			span               = rule.span,
			name               = rule.name,
			syntax_raw         = syntax_raw,
			parsed_syntax      = parsed_syntax,
			inherits_val       = inherits_val,
			initial_value_span = initial_span,
			has_syntax         = has_syntax,
			has_parsed_syntax  = has_parsed_syntax,
			has_inherits       = has_inherits,
			has_initial_value  = has_initial,
			is_valid           = is_valid,
		},
	); a_err != nil {
		b.oom_hit = true
		return
	}

	if is_valid {
		_ = _map_set(b, &b.sem.last_valid_at_property, atom, id)
		return
	}

	if b.opts.check_diagnostics {
		if !has_syntax {
			_emit_diag(
				b,
				css_syntax.DIAG_C_INVALID_AT_PROPERTY,
				rule.name_span,
				"missing_at_property_syntax",
				found = rule.name,
				expected = "syntax descriptor",
			)
		} else if !syntax_valid {
			_emit_diag(
				b,
				css_syntax.DIAG_C_INVALID_AT_PROPERTY,
				syntax_span,
				"invalid_at_property_syntax",
				found = syntax_raw,
				expected = "valid CSS property syntax string",
			)
		} else if !has_inherits {
			_emit_diag(
				b,
				css_syntax.DIAG_C_INVALID_AT_PROPERTY,
				rule.name_span,
				"missing_at_property_inherits",
				found = rule.name,
				expected = "inherits: true | false",
			)
		} else if !inherits_ok {
			_emit_diag(
				b,
				css_syntax.DIAG_C_INVALID_AT_PROPERTY,
				inherits_span,
				"invalid_at_property_inherits",
				found = inherits_val,
				expected = "true | false",
			)
		} else if !has_initial {
			_emit_diag(
				b,
				css_syntax.DIAG_C_INVALID_AT_PROPERTY,
				rule.name_span,
				"missing_at_property_initial_value",
				found = rule.name,
				expected = "initial-value descriptor",
			)
		} else if !initial_valid {
			_emit_diag(
				b,
				css_syntax.DIAG_C_INVALID_AT_PROPERTY,
				initial_span if sp.is_valid(initial_span) else rule.name_span,
				"invalid_at_property_initial_value",
				found = rule.name,
				expected = "computationally independent initial-value",
			)
		}
	}
}

// Collect all `var(--name, fallback?)` references recursively from a Component_Value list.
@(private)
_collect_var_refs_in_values :: proc(
	b: ^_Semantic_Builder,
	values: []css_ast.Component_Value,
	rule_id: css_syntax.Rule_Id,
	decl_node_id: css_syntax.Node_Id,
	decl_prop_atom: str.Atom,
	depth: int,
) {
	if depth >= MAX_VALUE_SCAN_DEPTH {
		return
	}
	for cv in values {
		#partial switch cv.kind {
		case .Function:
			fn := cv.payload.func
			if fn == nil {
				continue
			}
			if css_syntax.ascii_ieq(fn.name, "var") {
				_record_var_function(b, fn, rule_id, decl_node_id, decl_prop_atom)
			}
			// Always descend into arguments so nested `var(--a, var(--b))` and `calc(var(--x))` are captured.
			_collect_var_refs_in_values(b, fn.args, rule_id, decl_node_id, decl_prop_atom, depth + 1)

		case .Simple_Block:
			if cv.payload.block != nil {
				_collect_var_refs_in_values(b, cv.payload.block.values, rule_id, decl_node_id, decl_prop_atom, depth + 1)
			}

		case .If_Function:
			if cv.payload.if_fn != nil {
				for br in cv.payload.if_fn.branches {
					_collect_var_refs_in_values(b, br.test_values, rule_id, decl_node_id, decl_prop_atom, depth + 1)
					_collect_var_refs_in_values(b, br.result_values, rule_id, decl_node_id, decl_prop_atom, depth + 1)
				}
			}

		case .Attr_Function:
			if cv.payload.attr_fn != nil {
				_collect_var_refs_in_values(b, cv.payload.attr_fn.type_values, rule_id, decl_node_id, decl_prop_atom, depth + 1)
				_collect_var_refs_in_values(b, cv.payload.attr_fn.fallback, rule_id, decl_node_id, decl_prop_atom, depth + 1)
			}
		}
	}
}

@(private = "file")
_record_var_function :: proc(
	b: ^_Semantic_Builder,
	fn: ^css_ast.Function_Value,
	rule_id: css_syntax.Rule_Id,
	decl_node_id: css_syntax.Node_Id,
	decl_prop_atom: str.Atom,
) {
	if len(fn.args) == 0 || fn.args[0].kind != .Dashed_Ident {
		return
	}
	prop_name := _cv_ident_text(b.sf, fn.args[0])
	if len(prop_name) < 2 || prop_name[0] != '-' || prop_name[1] != '-' {
		return
	}
	atom, err := str.interner_intern_copy(&b.sem.interner, prop_name)
	if err != nil {
		b.oom_hit = true
		return
	}

	has_fallback := false
	for i in 1 ..< len(fn.args) {
		if fn.args[i].kind == .Delim && fn.args[i].delim == ',' {
			has_fallback = true
			break
		}
	}

	// Direct self-cycle (`--a: var(--a)`): per CSS Variables L1 §3, cyclic custom properties are guaranteed-invalid.
	is_cyclic := decl_prop_atom != str.ATOM_EMPTY && atom == decl_prop_atom

	if _, a_err := append_soa(
		&b.sem.var_refs,
		Var_Ref_Entry{
			atom             = atom,
			rule_id          = rule_id,
			decl_node_id     = decl_node_id,
			span             = fn.args[0].span,
			resolved_prop    = css_syntax.CUSTOM_PROP_ID_NONE,
			resolved_at_prop = css_syntax.AT_PROPERTY_ID_NONE,
			has_fallback     = has_fallback,
			is_synthetic     = false,
			is_resolved      = false,
			is_cyclic        = is_cyclic,
		},
	); a_err != nil {
		b.oom_hit = true
	}
}

// Resolve every collected `var(--x)` reference in priority order:
// 1. Same rule -> 2. Ancestor rules -> 3. Global (`:root`/`html`/`:host`/root) -> 4. `@property` (with `initial-value`) -> 5. Synthetic host props.
@(private)
_resolve_all_var_refs :: proc(b: ^_Semantic_Builder) {
	sem := b.sem
	n := len(sem.var_refs)
	max_steps := len(sem.rules)

	for i in 0 ..< n {
		atom := sem.var_refs.atom[i]
		rule_id := sem.var_refs.rule_id[i]
		is_cyclic := sem.var_refs.is_cyclic[i]

		resolved_prop := css_syntax.CUSTOM_PROP_ID_NONE
		resolved_at := css_syntax.AT_PROPERTY_ID_NONE
		is_synthetic := false
		is_resolved := false

		if !is_cyclic {
			// 1 & 2. Same rule -> ancestor rules.
			cur := rule_id
			steps := 0
			for !css_syntax.rule_id_is_none(cur) && int(cur) < len(sem.rules) && steps <= max_steps {
				if prop_id, ok := sem.rule_custom_props[_pack_rule_atom(cur, atom)]; ok {
					resolved_prop = prop_id
					is_resolved = true
					break
				}
				cur = sem.rules.parent_id[cur]
				steps += 1
			}

			// 3. Global custom property (`:root`, `html`, `:host`, `:global(:root)`, root inline/snippet).
			if !is_resolved {
				if prop_id, ok := sem.global_custom_props[atom]; ok {
					resolved_prop = prop_id
					is_resolved = true
				}
			}

			// 4. Valid `@property` registration: always attach metadata, but only mark `is_resolved`
			// when an `initial-value` exists (universal `syntax: "*"` without `initial-value` is guaranteed-invalid).
			if at_id, ok := sem.last_valid_at_property[atom]; ok {
				resolved_at = at_id
				if int(at_id) < len(sem.at_properties) && sem.at_properties[at_id].has_initial_value {
					is_resolved = true
				}
			}

			// 5. Synthetic host custom property.
			if !is_resolved {
				if _, ok := sem.synthetic_props[atom]; ok {
					is_synthetic = true
					is_resolved = true
				}
			}
		}

		sem.var_refs.resolved_prop[i] = resolved_prop
		sem.var_refs.resolved_at_prop[i] = resolved_at
		sem.var_refs.is_synthetic[i] = is_synthetic
		sem.var_refs.is_resolved[i] = is_resolved

		if !is_resolved && b.opts.check_diagnostics && !b.opts.custom_properties_open {
			span := sp.Span{
				start = sem.var_refs.span.start[i],
				end   = sem.var_refs.span.end[i],
			}
			_emit_diag(
				b,
				css_syntax.DIAG_C_UNDEFINED_CUSTOM_PROP,
				span,
				"cyclic_custom_property" if is_cyclic else "undefined_custom_property",
				found = str.interner_str(&sem.interner, atom),
				hint = "remove self-reference cycle" if is_cyclic else "declare in :root, ancestor rule, or @property",
			)
		}
	}
}
