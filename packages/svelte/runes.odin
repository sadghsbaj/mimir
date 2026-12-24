#+vet explicit-allocators
package mimir_svelte

import "core:mem"
import "mimir:arena"
import js_ast "mimir:ast"
import "mimir:diag"
import js_sem "mimir:semantic"
import sp "mimir:span"
import "mimir:syntax"

// =============================================================================
// Svelte Semantic & Runes Diagnostic Codes (H5150..=H5249)
// =============================================================================
// Note: DIAG_H_SVELTE_RUNE_INVALID_USAGE (5150), DIAG_H_SVELTE_CONST_INVALID_PLACEMENT (5151),
// and DIAG_H_SVELTE_AWAIT_REQUIRES_ASYNC (5152) are defined in types.odin.

DIAG_H_SVELTE_LEGACY_EXPORT_IN_RUNES_MODE        :: diag.Diag_Code(5153)
DIAG_H_SVELTE_LEGACY_REACTIVE_STMT_IN_RUNES_MODE :: diag.Diag_Code(5154)
DIAG_H_SVELTE_INVALID_BIND_NAME                  :: diag.Diag_Code(5155)

// =============================================================================
// Svelte 5.61.1 Runes Catalog (18 Compiler-Recognized Forms)
// =============================================================================

Rune_Kind :: enum u8 {
	None            = 0,
	State           = 1,  // $state(init?)
	State_Raw       = 2,  // $state.raw(init?)
	State_Snapshot  = 3,  // $state.snapshot(val)
	State_Eager     = 4,  // $state.eager(val)
	Derived         = 5,  // $derived(expr)
	Derived_By      = 6,  // $derived.by(fn)
	Effect          = 7,  // $effect(fn)
	Effect_Pre      = 8,  // $effect.pre(fn)
	Effect_Tracking = 9,  // $effect.tracking()
	Effect_Root     = 10, // $effect.root(fn)
	Effect_Pending  = 11, // $effect.pending()
	Props           = 12, // $props()
	Props_Id        = 13, // $props.id()
	Bindable        = 14, // $bindable(fallback?)
	Inspect         = 15, // $inspect(...vals)
	Inspect_With    = 16, // $inspect(...vals).with(fn)
	Inspect_Trace   = 17, // $inspect.trace(label?)
	Host            = 18, // $host()
}

#assert(size_of(Rune_Kind) == 1 && align_of(Rune_Kind) == 1)

// Compact record of a compiler-recognized Svelte 5 rune call site.
Rune_Call :: struct {
	kind:        Rune_Kind,
	span:        sp.Span,
	call:        ^js_ast.Call_Expr,
	symbol_id:   syntax.Symbol_Id,
	in_module:   bool,
	in_template: bool,
}

// Canonical Svelte rune spelling for diagnostics and tooling.
@(require_results)
rune_kind_name :: proc "contextless" (kind: Rune_Kind) -> string {
	switch kind {
	case .None:            return ""
	case .State:           return "$state"
	case .State_Raw:       return "$state.raw"
	case .State_Snapshot:  return "$state.snapshot"
	case .State_Eager:     return "$state.eager"
	case .Derived:         return "$derived"
	case .Derived_By:      return "$derived.by"
	case .Effect:          return "$effect"
	case .Effect_Pre:      return "$effect.pre"
	case .Effect_Tracking: return "$effect.tracking"
	case .Effect_Root:     return "$effect.root"
	case .Effect_Pending:  return "$effect.pending"
	case .Props:           return "$props"
	case .Props_Id:        return "$props.id"
	case .Bindable:        return "$bindable"
	case .Inspect:         return "$inspect"
	case .Inspect_With:    return "$inspect(...).with"
	case .Inspect_Trace:   return "$inspect.trace"
	case .Host:            return "$host"
	}
	return ""
}

// Return true iff `name` is one of the 7 Svelte 5 root rune identifiers.
@(require_results)
is_rune_root_ident :: proc "contextless" (name: string) -> bool {
	switch name {
	case "$state", "$derived", "$effect", "$props", "$bindable", "$inspect", "$host":
		return true
	}
	return false
}

// Classify a JS/TS Call_Expr into one of the 18 Svelte 5.61.1 compiler-recognized rune forms.
// Optional-chaining calls (`$state?.(0)`, `$state?.raw(0)`) are never runes and return `.None`.
@(require_results)
classify_rune_call :: proc "contextless" (call: ^js_ast.Call_Expr) -> Rune_Kind {
	if call == nil || call.optional || call.callee == nil {
		return .None
	}

	#partial switch c in call.callee {
	case ^js_ast.Ident_Ref:
		if c == nil {
			return .None
		}
		switch c.name {
		case "$state":    return .State
		case "$derived":  return .Derived
		case "$effect":   return .Effect
		case "$props":    return .Props
		case "$bindable": return .Bindable
		case "$inspect":  return .Inspect
		case "$host":     return .Host
		}

	case ^js_ast.Static_Member_Expr:
		if c == nil || c.optional {
			return .None
		}
		prop := c.property.name

		#partial switch obj in c.object {
		case ^js_ast.Ident_Ref:
			if obj == nil {
				return .None
			}
			switch obj.name {
			case "$state":
				switch prop {
				case "raw":      return .State_Raw
				case "snapshot": return .State_Snapshot
				case "eager":    return .State_Eager
				}
			case "$derived":
				if prop == "by" {
					return .Derived_By
				}
			case "$effect":
				switch prop {
				case "pre":      return .Effect_Pre
				case "tracking": return .Effect_Tracking
				case "root":     return .Effect_Root
				case "pending":  return .Effect_Pending
				}
			case "$props":
				if prop == "id" {
					return .Props_Id
				}
			case "$inspect":
				if prop == "trace" {
					return .Inspect_Trace
				}
			}

		case ^js_ast.Call_Expr:
			if prop == "with" && obj != nil && !obj.optional && classify_rune_call(obj) == .Inspect {
				return .Inspect_With
			}
		}
	}

	return .None
}

// Extract the root `$...` Ident_Ref of a classified rune call (e.g. `$inspect` from `$inspect(x).with(fn)`).
@(private = "package", require_results)
_rune_root_ident_ref :: proc "contextless" (call: ^js_ast.Call_Expr) -> ^js_ast.Ident_Ref {
	if call == nil || call.callee == nil {
		return nil
	}
	#partial switch c in call.callee {
	case ^js_ast.Ident_Ref:
		return c
	case ^js_ast.Static_Member_Expr:
		if c == nil {
			return nil
		}
		#partial switch obj in c.object {
		case ^js_ast.Ident_Ref:
			return obj
		case ^js_ast.Call_Expr:
			return _rune_root_ident_ref(obj)
		}
	}
	return nil
}

// Return true iff the root `$...` identifier of `call` resolved to a user-declared local binding
// rather than a synthetic Svelte Host_Global (e.g. `function f($state) { $state(0); }`).
@(private = "package", require_results)
_is_rune_locally_shadowed :: proc "contextless" (
	sc: ^js_sem.Scoping,
	call: ^js_ast.Call_Expr,
) -> bool {
	if sc == nil {
		return false
	}
	ident := _rune_root_ident_ref(call)
	if ident == nil || syntax.reference_id_is_none(ident.reference_id) {
		return false
	}
	sym_id := js_sem.scoping_reference_symbol(sc, ident.reference_id)
	if syntax.symbol_id_is_none(sym_id) {
		return false
	}
	return .Host_Global not_in js_sem.scoping_symbol_flags(sc, sym_id)
}

// =============================================================================
// Component `<svelte:options>` & Mode Detection Metadata
// =============================================================================

@(private = "package")
_Svelte_Options_Meta :: struct {
	has_runes_override: bool,
	runes_override:     bool,
	has_custom_element: bool,
}

@(private = "package")
_Mode_Signals :: struct {
	options:               _Svelte_Options_Meta,
	has_modern_template:   bool, // `{const}`, `{let}`, `{@attach}`
	has_legacy_script:     bool, // `export let`, `$:`
	has_legacy_dollar_ref: bool, // `$$props`, `$$restProps`, `$$slots`
}

// Scan `doc` for `<svelte:options runes=... customElement=... />`, modern-only template constructs,
// and legacy instance-script constructs (`export let`, `$:`).
@(private = "package", require_results)
_scan_doc_mode_signals :: proc(doc: ^Document) -> _Mode_Signals {
	sig: _Mode_Signals
	if doc == nil {
		return sig
	}

	// 1. Inspect instance `<script>` top-level statements for legacy `export let` / `$:`.
	if doc.instance_script != nil && doc.instance_script.parsed && doc.instance_script.parse.program != nil {
		for stmt in doc.instance_script.parse.program.body {
			if _stmt_is_legacy_export_let(stmt) || _stmt_is_legacy_reactive_label(stmt) {
				sig.has_legacy_script = true
				break
			}
		}
	}

	// 2. Walk template AST for `<svelte:options>` and modern-only constructs.
	v := Visitor{
		user_data = &sig,
		enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
			_ = depth
			s := (^_Mode_Signals)(v.user_data)
			#partial switch n in node {
			case ^Svelte_Element:
				if n != nil && n.element_kind == .Options {
					_extract_svelte_options_attrs(n.attrs, &s.options)
				}
			case ^Const_Tag:
				if n != nil && !n.is_legacy_at_const {
					s.has_modern_template = true
				}
			case ^Let_Tag, ^Attach_Tag:
				s.has_modern_template = true
			}
			return .Continue
		},
	}
	walk_document(doc, &v)

	return sig
}

@(private = "file")
_extract_svelte_options_attrs :: proc(attrs: []Attr_Item, out: ^_Svelte_Options_Meta) {
	for item in attrs {
		attr, ok := item.(^Attribute)
		if !ok || attr == nil || attr.is_duplicate {
			continue
		}
		switch attr.lower_name {
		case "runes":
			if !attr.has_value {
				out.has_runes_override = true
				out.runes_override = true
			} else if len(attr.parts) == 1 {
				switch part in attr.parts[0] {
				case ^Expression_Tag:
					if part != nil {
						if bl, is_bl := part.expr.(^js_ast.Boolean_Literal); is_bl && bl != nil {
							out.has_runes_override = true
							out.runes_override = bl.value
						}
					}
				case ^Text:
					if part != nil {
						if part.value == "true" {
							out.has_runes_override = true
							out.runes_override = true
						} else if part.value == "false" {
							out.has_runes_override = true
							out.runes_override = false
						}
					}
				}
			}

		case "customelement":
			if !attr.has_value {
				out.has_custom_element = true
			} else if len(attr.parts) == 1 {
				switch part in attr.parts[0] {
				case ^Expression_Tag:
					if part != nil {
						if _, is_null := part.expr.(^js_ast.Null_Literal); !is_null && part.expr != nil {
							out.has_custom_element = true
						}
					}
				case ^Text:
					if part != nil && len(part.value) > 0 {
						out.has_custom_element = true
					}
				}
			} else if len(attr.parts) > 1 {
				out.has_custom_element = true
			}
		}
	}
}

@(private = "package", require_results)
_stmt_is_legacy_export_let :: proc "contextless" (stmt: js_ast.Stmt) -> bool {
	exp, is_exp := stmt.(^js_ast.Export_Declaration)
	if !is_exp || exp == nil {
		return false
	}
	vd, is_vd := exp.declaration.(^js_ast.Variable_Declaration)
	return is_vd && vd != nil && vd.kind == .Let
}

@(private = "package", require_results)
_stmt_is_legacy_reactive_label :: proc "contextless" (stmt: js_ast.Stmt) -> bool {
	lbl, is_lbl := stmt.(^js_ast.Labeled_Stmt)
	return is_lbl && lbl != nil && lbl.label != nil && lbl.label.name == "$"
}

// =============================================================================
// Rune Collection & Context Validation
// =============================================================================

@(private = "file")
_Rune_Collect_Ctx :: struct {
	sc:                    ^js_sem.Scoping,
	bag:                   ^diag.Diag_Bag,
	source_id:             sp.Source_Id,
	host_text:             string,
	base_offset:           u32,
	runes:                 ^[dynamic]Rune_Call,
	wctx:                  js_ast.Walk_Ctx,
	wctx_ready:            bool,
	check_runes:           bool,
	is_svelte_module_file: bool,
	in_module:             bool,
	in_template:           bool,
	has_custom_element:    bool,
	force_legacy_mode:     bool,
	props_count:           u32,
	first_props_span:      sp.Span,
	has_errors:            bool,
	oom_hit:               bool,
}

@(private = "file")
_emit_rune_diag :: proc(
	c: ^_Rune_Collect_Ctx,
	code: diag.Diag_Code,
	span: sp.Span,
	severity: diag.Severity,
	tag: string,
	hint: string,
	found: string = "",
) {
	if severity == .Error {
		c.has_errors = true
	}
	if c.bag == nil {
		return
	}
	diag.bag_push(c.bag, diag.Diagnostic{
		span      = span,
		source_id = c.source_id,
		code      = code,
		severity  = severity,
		tag       = tag,
		found     = found,
		hint      = hint,
	})
}

// Unwrap transparent TypeScript type assertions / non-null assertions / parentheses around an expression.
@(private = "file", require_results)
_unwrap_transparent_expr :: proc "contextless" (e: js_ast.Expr) -> js_ast.Expr {
	cur := e
	for cur != nil {
		#partial switch v in cur {
		case ^js_ast.Paren_Expr:
			if v == nil {
				return nil
			}
			cur = v.expression
		case ^js_ast.Ts_As_Expr:
			if v == nil {
				return nil
			}
			cur = v.expression
		case ^js_ast.Ts_Satisfies_Expr:
			if v == nil {
				return nil
			}
			cur = v.expression
		case ^js_ast.Ts_Type_Assertion:
			if v == nil {
				return nil
			}
			cur = v.expression
		case ^js_ast.Ts_Non_Null_Expr:
			if v == nil {
				return nil
			}
			cur = v.expression
		case:
			return cur
		}
	}
	return nil
}

// Skip transparent TypeScript wrapper ancestors (`Paren_Expr`, `Ts_As_Expr`, `Ts_Satisfies_Expr`, `Ts_Type_Assertion`, `Ts_Non_Null_Expr`)
// starting at `start_level` (0 = immediate parent) and return `(ancestor, level, ok)`.
@(private = "file", require_results)
_effective_ancestor :: proc "contextless" (
	wctx: ^js_ast.Walk_Ctx,
	start_level: int = 0,
) -> (js_ast.Ast_Node, int, bool) {
	lvl := start_level
	for {
		anc, ok := js_ast.walk_ctx_ancestor(wctx, lvl)
		if !ok {
			return nil, lvl, false
		}
		#partial switch _ in anc {
		case ^js_ast.Paren_Expr, ^js_ast.Ts_As_Expr, ^js_ast.Ts_Satisfies_Expr, ^js_ast.Ts_Type_Assertion, ^js_ast.Ts_Non_Null_Expr:
			lvl += 1
			continue
		}
		return anc, lvl, true
	}
}

// Return true iff `call` is the inner `$inspect(...)` inside `$inspect(...).with(...)`.
@(private = "file", require_results)
_is_inner_inspect_of_with :: proc "contextless" (wctx: ^js_ast.Walk_Ctx, call: ^js_ast.Call_Expr) -> bool {
	p0, ok0 := js_ast.walk_ctx_ancestor(wctx, 0)
	if !ok0 {
		return false
	}
	mem_expr, is_mem := p0.(^js_ast.Static_Member_Expr)
	if !is_mem || mem_expr == nil || mem_expr.optional {
		return false
	}
	if mem_expr.property.name != "with" {
		return false
	}
	if inner, is_call := mem_expr.object.(^js_ast.Call_Expr); !is_call || inner != call {
		return false
	}
	p1, ok1 := js_ast.walk_ctx_ancestor(wctx, 1)
	if !ok1 {
		return false
	}
	outer, is_outer := p1.(^js_ast.Call_Expr)
	if !is_outer || outer == nil || outer.optional {
		return false
	}
	outer_callee, is_callee_mem := outer.callee.(^js_ast.Static_Member_Expr)
	return is_callee_mem && outer_callee == mem_expr
}

// Check if a `$state` / `$derived` call is in a valid Svelte 5 position:
//   - Variable_Declarator.init (including `{let}` / `{const}` template declaration tags)
//   - Property_Definition.value (class field init)
//   - `this.x = $state(...)` / `this.#x = $state(...)` statement inside a class constructor
@(private = "file", require_results)
_is_valid_state_or_derived_context :: proc "contextless" (
	wctx: ^js_ast.Walk_Ctx,
	call: ^js_ast.Call_Expr,
) -> (valid: bool, bound_sym: syntax.Symbol_Id, bound_pat: js_ast.Binding_Pattern) {
	bound_sym = syntax.SYMBOL_ID_NONE
	parent, lvl, ok := _effective_ancestor(wctx, 0)
	if !ok {
		return false, syntax.SYMBOL_ID_NONE, nil
	}

	#partial switch p in parent {
	case ^js_ast.Variable_Declarator:
		if p != nil && _unwrap_transparent_expr(p.init) == call {
			if bi, is_bi := p.binding.(^js_ast.Binding_Ident); is_bi && bi != nil {
				bound_sym = bi.symbol_id
			}
			return true, bound_sym, p.binding
		}
		return false, syntax.SYMBOL_ID_NONE, nil

	case ^js_ast.Property_Definition:
		if p != nil && _unwrap_transparent_expr(p.value) == call {
			return true, syntax.SYMBOL_ID_NONE, nil
		}
		return false, syntax.SYMBOL_ID_NONE, nil

	case ^js_ast.Assignment_Expr:
		if p == nil || p.op != .Assign || _unwrap_transparent_expr(p.right) != call {
			return false, syntax.SYMBOL_ID_NONE, nil
		}
		// Must assign to `this.prop` or `this.#prop`.
		is_this_field := false
		#partial switch lhs in p.left {
		case ^js_ast.Static_Member_Expr:
			if lhs != nil {
				_, is_this := lhs.object.(^js_ast.This_Expr)
				is_this_field = is_this
			}
		case ^js_ast.Private_Field_Expr:
			if lhs != nil {
				_, is_this := lhs.object.(^js_ast.This_Expr)
				is_this_field = is_this
			}
		}
		if !is_this_field {
			return false, syntax.SYMBOL_ID_NONE, nil
		}
		// Assignment must be direct child of Expr_Stmt inside a class constructor (not nested in a sub-function).
		gp, gp_lvl, gp_ok := _effective_ancestor(wctx, lvl + 1)
		if !gp_ok {
			return false, syntax.SYMBOL_ID_NONE, nil
		}
		if _, is_es := gp.(^js_ast.Expr_Stmt); !is_es {
			return false, syntax.SYMBOL_ID_NONE, nil
		}
		for cur_lvl := gp_lvl + 1; ; cur_lvl += 1 {
			anc, aok := js_ast.walk_ctx_ancestor(wctx, cur_lvl)
			if !aok {
				break
			}
			#partial switch a in anc {
			case ^js_ast.Method_Definition:
				return a != nil && a.kind == .Constructor, syntax.SYMBOL_ID_NONE, nil
			case ^js_ast.Arrow_Function_Expr:
				return false, syntax.SYMBOL_ID_NONE, nil
			case ^js_ast.Function_Node:
				// Only allow the constructor's own Function_Node (direct parent is Method_Definition).
				next_anc, nok := js_ast.walk_ctx_ancestor(wctx, cur_lvl + 1)
				if nok {
					if md, is_md := next_anc.(^js_ast.Method_Definition); is_md && md != nil && md.kind == .Constructor {
						return true, syntax.SYMBOL_ID_NONE, nil
					}
				}
				return false, syntax.SYMBOL_ID_NONE, nil
			}
		}
	}

	return false, syntax.SYMBOL_ID_NONE, nil
}

// Return true iff `wctx` ancestors above `start_level` contain only top-level script nodes
// (Program + Variable_Declaration), i.e. not inside any function, arrow, class, block, or control stmt.
@(private = "file", require_results)
_is_top_level_script_declarator :: proc "contextless" (
	wctx: ^js_ast.Walk_Ctx,
	decl_level: int,
) -> bool {
	vd_anc, ok1 := js_ast.walk_ctx_ancestor(wctx, decl_level + 1)
	if !ok1 {
		return false
	}
	if _, is_vd := vd_anc.(^js_ast.Variable_Declaration); !is_vd {
		return false
	}
	root_anc, ok2 := js_ast.walk_ctx_ancestor(wctx, decl_level + 2)
	if !ok2 {
		// When walking individual top-level statements via walk_stmt, Variable_Declaration is at root.
		return true
	}
	_, is_prog := root_anc.(^js_ast.Program)
	return is_prog
}

// Check if `$bindable(...)` is a direct default initializer inside a `$props()` object destructuring:
//   `let { a = $bindable(), b: c = $bindable(1) } = $props()`
@(private = "file", require_results)
_is_valid_bindable_context :: proc "contextless" (
	wctx: ^js_ast.Walk_Ctx,
	call: ^js_ast.Call_Expr,
) -> (valid: bool, bound_sym: syntax.Symbol_Id, bound_pat: js_ast.Binding_Pattern) {
	bound_sym = syntax.SYMBOL_ID_NONE
	a0, l0, ok0 := _effective_ancestor(wctx, 0)
	if !ok0 {
		return false, syntax.SYMBOL_ID_NONE, nil
	}
	ap, is_ap := a0.(^js_ast.Assignment_Pattern)
	if !is_ap || ap == nil || _unwrap_transparent_expr(ap.right) != call {
		return false, syntax.SYMBOL_ID_NONE, nil
	}
	bound_pat = ap.left
	if bi, is_bi := ap.left.(^js_ast.Binding_Ident); is_bi && bi != nil {
		bound_sym = bi.symbol_id
	}

	// Must be direct property value of Object_Pattern -> Variable_Declarator with init `$props()`.
	a1, ok1 := js_ast.walk_ctx_ancestor(wctx, l0 + 1)
	if !ok1 {
		return false, bound_sym, bound_pat
	}
	bp, is_bp := a1.(^js_ast.Binding_Property)
	if !is_bp || bp == nil {
		return false, bound_sym, bound_pat
	}

	a2, ok2 := js_ast.walk_ctx_ancestor(wctx, l0 + 2)
	if !ok2 {
		return false, bound_sym, bound_pat
	}
	if _, is_op := a2.(^js_ast.Object_Pattern); !is_op {
		return false, bound_sym, bound_pat
	}

	a3, ok3 := js_ast.walk_ctx_ancestor(wctx, l0 + 3)
	if !ok3 {
		return false, bound_sym, bound_pat
	}
	vd, is_vd := a3.(^js_ast.Variable_Declarator)
	if !is_vd || vd == nil {
		return false, bound_sym, bound_pat
	}
	init_expr := _unwrap_transparent_expr(vd.init)
	init_call, is_call := init_expr.(^js_ast.Call_Expr)
	if !is_call || classify_rune_call(init_call) != .Props {
		return false, bound_sym, bound_pat
	}

	return _is_top_level_script_declarator(wctx, l0 + 3), bound_sym, bound_pat
}

// Mark every Binding_Ident inside a binding pattern (including nested destructuring/rest) with `.Reactive_Binding`.
@(private = "file")
_mark_pattern_reactive_bindings :: proc "contextless" (
	sc: ^js_sem.Scoping,
	pat: js_ast.Binding_Pattern,
	depth: u32 = 0,
) {
	if sc == nil || pat == nil || depth > MAX_HARD_DEPTH {
		return
	}
	#partial switch p in pat {
	case ^js_ast.Binding_Ident:
		if p != nil && !syntax.symbol_id_is_none(p.symbol_id) && int(p.symbol_id) < len(sc.symbols) {
			sc.symbols.flags[p.symbol_id] |= {.Reactive_Binding}
		}
	case ^js_ast.Assignment_Pattern:
		if p != nil {
			_mark_pattern_reactive_bindings(sc, p.left, depth + 1)
		}
	case ^js_ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				_mark_pattern_reactive_bindings(sc, prop.value, depth + 1)
			}
			if p.rest != nil {
				_mark_pattern_reactive_bindings(sc, p.rest.argument, depth + 1)
			}
		}
	case ^js_ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(js_ast.Binding_Pattern); ok {
					_mark_pattern_reactive_bindings(sc, bp, depth + 1)
				}
			}
			if p.rest != nil {
				_mark_pattern_reactive_bindings(sc, p.rest.argument, depth + 1)
			}
		}
	}
}

// Check if `$effect()` / `$effect.pre()` is directly an expression statement.
@(private = "file", require_results)
_is_valid_effect_context :: proc "contextless" (
	wctx: ^js_ast.Walk_Ctx,
	call: ^js_ast.Call_Expr,
) -> bool {
	parent, _, ok := _effective_ancestor(wctx, 0)
	if !ok {
		return false
	}
	es, is_es := parent.(^js_ast.Expr_Stmt)
	return is_es && es != nil && _unwrap_transparent_expr(es.expression) == call
}

// Check if `$inspect.trace()` is the first statement of a function body.
@(private = "file", require_results)
_is_valid_inspect_trace_context :: proc "contextless" (
	wctx: ^js_ast.Walk_Ctx,
	call: ^js_ast.Call_Expr,
) -> bool {
	p0, l0, ok0 := _effective_ancestor(wctx, 0)
	if !ok0 {
		return false
	}
	es, is_es := p0.(^js_ast.Expr_Stmt)
	if !is_es || es == nil || _unwrap_transparent_expr(es.expression) != call {
		return false
	}
	p1, ok1 := js_ast.walk_ctx_ancestor(wctx, l0 + 1)
	if !ok1 {
		return false
	}
	fb, is_fb := p1.(^js_ast.Function_Body)
	if !is_fb || fb == nil || len(fb.statements) == 0 {
		return false
	}
	first_es, is_first := fb.statements[0].(^js_ast.Expr_Stmt)
	return is_first && first_es == es
}

@(private = "file")
_rune_walk_enter :: proc(wctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) -> js_ast.Walk_Control {
	c := (^_Rune_Collect_Ctx)(wctx.user_data)
	if c == nil || c.oom_hit {
		return .Stop
	}

	call, is_call := node.(^js_ast.Call_Expr)
	if !is_call || call == nil {
		return .Continue
	}

	kind := classify_rune_call(call)
	if kind == .None {
		return .Continue
	}

	// Skip inner `$inspect(...)` when it is the receiver of `$inspect(...).with(...)`.
	if kind == .Inspect && _is_inner_inspect_of_with(wctx, call) {
		return .Continue
	}

	// Skip calls whose root `$...` identifier is shadowed by a user declaration.
	if _is_rune_locally_shadowed(c.sc, call) {
		return .Continue
	}

	bound_sym := syntax.SYMBOL_ID_NONE
	bound_pat: js_ast.Binding_Pattern
	rname := rune_kind_name(kind)

	// Extract bound symbol & validate rune context when enabled.
	switch kind {
	case .None:

	case .Props:
		parent, lvl, has_p := _effective_ancestor(wctx, 0)
		is_decl_init := false
		if has_p {
			if vd, is_vd := parent.(^js_ast.Variable_Declarator); is_vd && vd != nil && _unwrap_transparent_expr(vd.init) == call {
				is_decl_init = true
				bound_pat = vd.binding
				if bi, is_bi := vd.binding.(^js_ast.Binding_Ident); is_bi && bi != nil {
					bound_sym = bi.symbol_id
				}
			}
		}
		if c.check_runes {
			if c.is_svelte_module_file || c.in_module || c.in_template {
				_emit_rune_diag(
					c,
					DIAG_H_SVELTE_RUNE_INVALID_USAGE,
					call.span,
					.Error,
					"svelte.rune.props_placement",
					"$props() is only valid at the top level of a component instance <script>",
					found = rname,
				)
			} else if !is_decl_init || !_is_top_level_script_declarator(wctx, lvl) {
				_emit_rune_diag(
					c,
					DIAG_H_SVELTE_RUNE_INVALID_USAGE,
					call.span,
					.Error,
					"svelte.rune.props_placement",
					"$props() must be a top-level variable declarator initializer in instance <script>",
					found = rname,
				)
			} else if c.props_count > 0 {
				_emit_rune_diag(
					c,
					DIAG_H_SVELTE_RUNE_INVALID_USAGE,
					call.span,
					.Error,
					"svelte.rune.props_duplicate",
					"a component can only contain one $props() declaration",
					found = rname,
				)
			}
			if !c.is_svelte_module_file && !c.in_module && !c.in_template {
				if c.props_count == 0 {
					c.first_props_span = call.span
				}
				c.props_count += 1
			}
		}

	case .Props_Id:
		parent, lvl, has_p := _effective_ancestor(wctx, 0)
		is_decl_init := false
		if has_p {
			if vd, is_vd := parent.(^js_ast.Variable_Declarator); is_vd && vd != nil && _unwrap_transparent_expr(vd.init) == call {
				is_decl_init = true
				bound_pat = vd.binding
				if bi, is_bi := vd.binding.(^js_ast.Binding_Ident); is_bi && bi != nil {
					bound_sym = bi.symbol_id
				}
			}
		}
		if c.check_runes {
			if c.is_svelte_module_file || c.in_module || c.in_template ||
			   !is_decl_init || !_is_top_level_script_declarator(wctx, lvl) {
				_emit_rune_diag(
					c,
					DIAG_H_SVELTE_RUNE_INVALID_USAGE,
					call.span,
					.Error,
					"svelte.rune.props_id_placement",
					"$props.id() is only valid as a top-level variable declarator in component instance <script>",
					found = rname,
				)
			}
		}

	case .Bindable:
		valid_bindable, bsym, bpat := _is_valid_bindable_context(wctx, call)
		bound_sym = bsym
		bound_pat = bpat
		if c.check_runes {
			if c.is_svelte_module_file || c.in_module || c.in_template || !valid_bindable {
				_emit_rune_diag(
					c,
					DIAG_H_SVELTE_RUNE_INVALID_USAGE,
					call.span,
					.Error,
					"svelte.rune.bindable_placement",
					"$bindable() is only valid as a default initializer inside $props() destructuring",
					found = rname,
				)
			}
		}

	case .State, .State_Raw:
		valid_state, ssym, spat := _is_valid_state_or_derived_context(wctx, call)
		bound_sym = ssym
		bound_pat = spat
		if c.check_runes && !valid_state {
			_emit_rune_diag(
				c,
				DIAG_H_SVELTE_RUNE_INVALID_USAGE,
				call.span,
				.Error,
				"svelte.rune.state_placement",
				"$state() / $state.raw() is only valid as a variable declarator, class field, or {let}/{const} initializer",
				found = rname,
			)
		}

	case .Derived, .Derived_By:
		valid_derived, dsym, dpat := _is_valid_state_or_derived_context(wctx, call)
		bound_sym = dsym
		bound_pat = dpat
		if c.check_runes && !valid_derived {
			_emit_rune_diag(
				c,
				DIAG_H_SVELTE_RUNE_INVALID_USAGE,
				call.span,
				.Error,
				"svelte.rune.derived_placement",
				"$derived() / $derived.by() is only valid as a variable declarator, class field, or {let}/{const} initializer",
				found = rname,
			)
		}

	case .Effect, .Effect_Pre:
		if c.check_runes && (c.in_template || !_is_valid_effect_context(wctx, call)) {
			_emit_rune_diag(
				c,
				DIAG_H_SVELTE_RUNE_INVALID_USAGE,
				call.span,
				.Error,
				"svelte.rune.effect_placement",
				"$effect() / $effect.pre() is only valid as an expression statement",
				found = rname,
			)
		}

	case .Host:
		if c.check_runes {
			if c.is_svelte_module_file || c.in_module || c.in_template {
				_emit_rune_diag(
					c,
					DIAG_H_SVELTE_RUNE_INVALID_USAGE,
					call.span,
					.Error,
					"svelte.rune.host_placement",
					"$host() is only valid inside a component instance <script>",
					found = rname,
				)
			} else if !c.has_custom_element {
				_emit_rune_diag(
					c,
					DIAG_H_SVELTE_RUNE_INVALID_USAGE,
					call.span,
					.Warning,
					"svelte.rune.host_missing_custom_element",
					"$host() requires <svelte:options customElement=... />",
					found = rname,
				)
			}
		}

	case .Inspect_Trace:
		if c.check_runes && (c.in_template || !_is_valid_inspect_trace_context(wctx, call)) {
			_emit_rune_diag(
				c,
				DIAG_H_SVELTE_RUNE_INVALID_USAGE,
				call.span,
				.Error,
				"svelte.rune.inspect_trace_placement",
				"$inspect.trace() must be the first statement of a function body",
				found = rname,
			)
		}

	case .State_Snapshot, .State_Eager, .Effect_Tracking, .Effect_Root, .Effect_Pending, .Inspect, .Inspect_With:
		// Valid in any expression position (scripts, modules, and templates).
	}

	// Explicit `<svelte:options runes={false} />` forbids all rune calls.
	if c.check_runes && c.force_legacy_mode {
		_emit_rune_diag(
			c,
			DIAG_H_SVELTE_RUNE_INVALID_USAGE,
			call.span,
			.Error,
			"svelte.rune.disabled_in_legacy_mode",
			"runes cannot be used when <svelte:options runes={false} /> is set",
			found = rname,
		)
	}

	// Annotate reactive variable symbol(s) (including destructured bindings) with `.Reactive_Binding`.
	if c.sc != nil {
		if bound_pat != nil {
			_mark_pattern_reactive_bindings(c.sc, bound_pat)
		} else if !syntax.symbol_id_is_none(bound_sym) && int(bound_sym) < len(c.sc.symbols) {
			c.sc.symbols.flags[bound_sym] |= {.Reactive_Binding}
		}
	}

	if _, aerr := append(c.runes, Rune_Call{
		kind        = kind,
		span        = call.span,
		call        = call,
		symbol_id   = bound_sym,
		in_module   = c.in_module,
		in_template = c.in_template,
	}); aerr != .None {
		c.oom_hit = true
		c.has_errors = true
		return .Stop
	}

	return .Continue
}

// Collect and validate runes across a single JS/TS Program (used for `<script module>`,
// `<script>`, and standalone `.svelte.ts` / `.svelte.js` modules).
@(private = "file")
_prepare_rune_wctx :: proc(c: ^_Rune_Collect_Ctx, alloc: mem.Allocator) -> ^js_ast.Walk_Ctx {
	if !c.wctx_ready {
		js_ast.walk_ctx_init(&c.wctx, alloc, c)
		c.wctx_ready = true
	} else {
		clear(&c.wctx.inline_ancestors)
		clear(&c.wctx.overflow_ancestors)
		c.wctx.depth = 0
		c.wctx.stopped = false
		c.wctx.user_data = c
	}
	return &c.wctx
}

@(private = "package")
_collect_runes_in_program :: proc(
	prog: ^js_ast.Program,
	alloc: mem.Allocator,
	c: ^_Rune_Collect_Ctx,
) {
	if prog == nil || c == nil || c.oom_hit {
		return
	}
	if len(c.host_text) > 0 && !_span_has_dollar_or_escape(c.host_text, c.base_offset, prog.span) {
		return
	}
	wctx := _prepare_rune_wctx(c, alloc)
	v := js_ast.Visitor{
		enter_node = _rune_walk_enter,
	}
	js_ast.walk_program(prog, &v, wctx)
}

// Collect and validate runes across a template expression or declaration node.
@(private = "file")
_collect_runes_in_expr :: proc(
	expr: js_ast.Expr,
	alloc: mem.Allocator,
	c: ^_Rune_Collect_Ctx,
) {
	if expr == nil || c == nil || c.oom_hit {
		return
	}
	if len(c.host_text) > 0 && !_span_has_dollar_or_escape(c.host_text, c.base_offset, js_ast.expr_span(expr)) {
		return
	}
	wctx := _prepare_rune_wctx(c, alloc)
	v := js_ast.Visitor{
		enter_node = _rune_walk_enter,
	}
	js_ast.walk_expr(expr, &v, wctx)
}

@(private = "file")
_collect_runes_in_var_decl :: proc(
	decl: ^js_ast.Variable_Declaration,
	alloc: mem.Allocator,
	c: ^_Rune_Collect_Ctx,
) {
	if decl == nil || c == nil || c.oom_hit {
		return
	}
	if len(c.host_text) > 0 && !_span_has_dollar_or_escape(c.host_text, c.base_offset, decl.span) {
		return
	}
	wctx := _prepare_rune_wctx(c, alloc)
	v := js_ast.Visitor{
		enter_node = _rune_walk_enter,
	}
	js_ast.walk_stmt(decl, &v, wctx)
}

@(private = "file")
_collect_runes_in_binding_pattern :: proc(
	pat: js_ast.Binding_Pattern,
	alloc: mem.Allocator,
	c: ^_Rune_Collect_Ctx,
) {
	if pat == nil || c == nil || c.oom_hit {
		return
	}
	if len(c.host_text) > 0 && !_span_has_dollar_or_escape(c.host_text, c.base_offset, js_ast.pattern_span(pat)) {
		return
	}
	wctx := _prepare_rune_wctx(c, alloc)
	v := js_ast.Visitor{
		enter_node = _rune_walk_enter,
	}
	js_ast.walk_binding_pattern(pat, &v, wctx)
}

@(private = "file")
_collect_runes_in_attrs :: proc(
	attrs: []Attr_Item,
	alloc: mem.Allocator,
	c: ^_Rune_Collect_Ctx,
) {
	for item in attrs {
		if c.oom_hit {
			return
		}
		switch a in item {
		case ^Attribute:
			if a != nil {
				for part in a.parts {
					if et, ok := part.(^Expression_Tag); ok && et != nil {
						_collect_runes_in_expr(et.expr, alloc, c)
					}
				}
			}
		case ^Spread_Attr:
			if a != nil {
				_collect_runes_in_expr(a.expr, alloc, c)
			}
		case ^Attach_Tag:
			if a != nil {
				_collect_runes_in_expr(a.expr, alloc, c)
			}
		case ^Directive:
			if a != nil {
				if a.expr != nil {
					_collect_runes_in_expr(a.expr, alloc, c)
				} else {
					for part in a.parts {
						if et, ok := part.(^Expression_Tag); ok && et != nil {
							_collect_runes_in_expr(et.expr, alloc, c)
						}
					}
				}
			}
		}
	}
}

// Collect and validate all runes across an entire Svelte Document (module script, instance script,
// and every template expression / `{let}` / `{const}` / directive / attribute).
@(private = "package")
_analyze_document_runes :: proc(
	a: ^arena.Arena,
	doc: ^Document,
	sc: ^js_sem.Scoping,
	bag: ^diag.Diag_Bag,
	check_runes: bool,
	sig: _Mode_Signals,
	host_text: string = "",
	base_offset: u32 = 0,
) -> (
	runes: []Rune_Call,
	is_runes_mode: bool,
	has_errors: bool,
	oom_hit: bool,
) {
	alloc := arena.allocator(a)
	list, lerr := make([dynamic]Rune_Call, 0, 8, alloc)
	if lerr != .None {
		return nil, false, true, true
	}

	c := _Rune_Collect_Ctx{
		sc                    = sc,
		bag                   = bag,
		source_id             = doc.source_id,
		host_text             = host_text,
		base_offset           = base_offset,
		runes                 = &list,
		check_runes           = check_runes,
		is_svelte_module_file = false,
		has_custom_element    = sig.options.has_custom_element,
		force_legacy_mode     = sig.options.has_runes_override && !sig.options.runes_override,
	}

	// 1. `<script module>`
	if doc.module_script != nil && doc.module_script.parsed && doc.module_script.parse.program != nil {
		c.in_module = true
		c.in_template = false
		_collect_runes_in_program(doc.module_script.parse.program, alloc, &c)
	}

	// 2. Instance `<script>`
	if doc.instance_script != nil && doc.instance_script.parsed && doc.instance_script.parse.program != nil {
		c.in_module = false
		c.in_template = false
		_collect_runes_in_program(doc.instance_script.parse.program, alloc, &c)
	}

	// 3. Template markup (expressions, `{const}`, `{let}`, attributes, directives, blocks)
	c.in_module = false
	c.in_template = true

	Tpl_Rune_Ctx :: struct {
		c:     ^_Rune_Collect_Ctx,
		alloc: mem.Allocator,
	}
	tctx := Tpl_Rune_Ctx{c = &c, alloc = alloc}

	tv := Visitor{
		user_data = &tctx,
		enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
			_ = depth
			tc := (^Tpl_Rune_Ctx)(v.user_data)
			if tc.c.oom_hit {
				return .Stop
			}
			#partial switch n in node {
			case ^Script_Block, ^Style_Block:
				return .Skip_Children
			case ^Element:
				if n != nil {
					_collect_runes_in_attrs(n.attrs, tc.alloc, tc.c)
				}
			case ^Component:
				if n != nil {
					_collect_runes_in_attrs(n.attrs, tc.alloc, tc.c)
				}
			case ^Svelte_Element:
				if n != nil {
					_collect_runes_in_attrs(n.attrs, tc.alloc, tc.c)
				}
			case ^Slot_Element:
				if n != nil {
					_collect_runes_in_attrs(n.attrs, tc.alloc, tc.c)
				}
			case ^Expression_Tag:
				if n != nil {
					_collect_runes_in_expr(n.expr, tc.alloc, tc.c)
				}
			case ^Html_Tag:
				if n != nil {
					_collect_runes_in_expr(n.expr, tc.alloc, tc.c)
				}
			case ^Render_Tag:
				if n != nil {
					_collect_runes_in_expr(n.expr, tc.alloc, tc.c)
				}
			case ^Attach_Tag:
				if n != nil {
					_collect_runes_in_expr(n.expr, tc.alloc, tc.c)
				}
			case ^Const_Tag:
				if n != nil {
					_collect_runes_in_var_decl(n.decl, tc.alloc, tc.c)
				}
			case ^Let_Tag:
				if n != nil {
					_collect_runes_in_var_decl(n.decl, tc.alloc, tc.c)
				}
			case ^If_Block:
				if n != nil {
					_collect_runes_in_expr(n.test, tc.alloc, tc.c)
				}
			case ^Each_Block:
				if n != nil {
					_collect_runes_in_expr(n.expr, tc.alloc, tc.c)
					if n.has_binding && n.binding != nil {
						_collect_runes_in_binding_pattern(n.binding, tc.alloc, tc.c)
					}
					if n.has_key {
						_collect_runes_in_expr(n.key_expr, tc.alloc, tc.c)
					}
				}
			case ^Await_Block:
				if n != nil {
					_collect_runes_in_expr(n.expr, tc.alloc, tc.c)
					if n.value_pattern != nil {
						_collect_runes_in_binding_pattern(n.value_pattern, tc.alloc, tc.c)
					}
					if n.error_pattern != nil {
						_collect_runes_in_binding_pattern(n.error_pattern, tc.alloc, tc.c)
					}
				}
			case ^Key_Block:
				if n != nil {
					_collect_runes_in_expr(n.expr, tc.alloc, tc.c)
				}
			case ^Snippet_Block:
				if n != nil && n.params != nil {
					for &param in n.params.items {
						if param.pattern != nil {
							_collect_runes_in_binding_pattern(param.pattern, tc.alloc, tc.c)
						}
						if param.initializer != nil {
							_collect_runes_in_expr(param.initializer, tc.alloc, tc.c)
						}
					}
					if n.params.rest != nil && n.params.rest.rest != nil {
						_collect_runes_in_binding_pattern(n.params.rest.rest.argument, tc.alloc, tc.c)
					}
				}
			}
			return .Continue
		},
	}
	walk_document(doc, &tv)

	// 4. Determine effective runes mode:
	//    - Explicit `<svelte:options runes={true|false} />` always wins.
	//    - Otherwise `true` iff any rune call or modern-only template syntax (`{const}`, `{let}`, `{@attach}`) is present.
	//    - Otherwise `false` (legacy mode when `export let` / `$:` / `$$props` or no runes; `{#snippet}` is valid in legacy mode).
	if sig.options.has_runes_override {
		is_runes_mode = sig.options.runes_override
	} else {
		is_runes_mode = len(list) > 0 || sig.has_modern_template
	}

	// 5. Legacy conflicts in runes mode (`export let` and `$:` in instance `<script>`).
	if check_runes && is_runes_mode &&
	   doc.instance_script != nil && doc.instance_script.parsed && doc.instance_script.parse.program != nil {
		for stmt in doc.instance_script.parse.program.body {
			if _stmt_is_legacy_export_let(stmt) {
				_emit_rune_diag(
					&c,
					DIAG_H_SVELTE_LEGACY_EXPORT_IN_RUNES_MODE,
					js_ast.stmt_span(stmt),
					.Error,
					"svelte.legacy_export_in_runes_mode",
					"`export let` is not allowed in runes mode; use `$props()` instead",
					found = "export let",
				)
			} else if _stmt_is_legacy_reactive_label(stmt) {
				_emit_rune_diag(
					&c,
					DIAG_H_SVELTE_LEGACY_REACTIVE_STMT_IN_RUNES_MODE,
					js_ast.stmt_span(stmt),
					.Error,
					"svelte.legacy_reactive_stmt_in_runes_mode",
					"`$:` reactive statements are not allowed in runes mode; use `$derived()` or `$effect()` instead",
					found = "$:",
				)
			}
		}
	}

	out_runes: []Rune_Call
	if len(list) > 0 {
		out_runes = list[:]
	}
	return out_runes, is_runes_mode, c.has_errors, c.oom_hit
}

// Collect and validate runes for a standalone `.svelte.ts` / `.svelte.js` module file.
@(private = "package")
_analyze_module_runes :: proc(
	a: ^arena.Arena,
	prog: ^js_ast.Program,
	sc: ^js_sem.Scoping,
	bag: ^diag.Diag_Bag,
	check_runes: bool,
) -> (
	runes: []Rune_Call,
	has_errors: bool,
	oom_hit: bool,
) {
	if prog == nil {
		return nil, false, false
	}
	alloc := arena.allocator(a)
	list, lerr := make([dynamic]Rune_Call, 0, 8, alloc)
	if lerr != .None {
		return nil, true, true
	}

	c := _Rune_Collect_Ctx{
		sc                    = sc,
		bag                   = bag,
		source_id             = prog.source_id,
		runes                 = &list,
		check_runes           = check_runes,
		is_svelte_module_file = true,
		in_module             = true,
		in_template           = false,
	}

	_collect_runes_in_program(prog, alloc, &c)

	out_runes: []Rune_Call
	if len(list) > 0 {
		out_runes = list[:]
	}
	return out_runes, c.has_errors, c.oom_hit
}
