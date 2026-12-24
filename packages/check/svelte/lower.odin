#+vet explicit-allocators
package svelte_check

import "core:mem"
import "core:slice"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import svelte "../../svelte"

// Output of lowering a parsed Svelte 5 SFC into pure TypeScript (no JSX).
Lower_Result :: struct {
	ts_text:       string,
	span_map:      Span_Map,
	is_ts:         bool,
	is_runes_mode: bool,
	has_generics:  bool,
	oom_hit:       bool,
}

// Lower a parsed Svelte 5 SFC `doc` into pure, syntax-valid TypeScript with a sorted
// byte-span map (`Span_Map`) and suppressed synthetic ignore ranges (`Ignore_Range`).
// Final `ts_text`, `span_map.entries`, and `span_map.ignore_ranges` are allocated in `a`.
@(require_results)
lower_svelte_to_ts :: proc(
	a: ^arena.Arena,
	doc: ^svelte.Document,
	raw_text: string,
	sem: ^svelte.Semantic_Model = nil,
	scratch_alloc: mem.Allocator = context.allocator,
	diags: ^diag.Diag_Bag = nil,
	source_id: sp.Source_Id = sp.SOURCE_ID_NONE,
) -> Lower_Result {
	if a == nil {
		return Lower_Result{oom_hit = true}
	}
	if doc == nil {
		return Lower_Result{}
	}

	init_cap := max(len(raw_text) * 2 + 256, 512)
	buf, berr := make([dynamic]u8, 0, init_cap, scratch_alloc)
	if berr != .None {
		return Lower_Result{oom_hit = true}
	}
	defer delete(buf)

	entries, eerr := make([dynamic]Span_Map_Entry, 0, 64, scratch_alloc)
	if eerr != .None {
		return Lower_Result{oom_hit = true}
	}
	defer delete(entries)

	ignore_ranges, ierr := make([dynamic]Ignore_Range, 0, 16, scratch_alloc)
	if ierr != .None {
		return Lower_Result{oom_hit = true}
	}
	defer delete(ignore_ranges)

	e := _Emitter{
		scratch_alloc = scratch_alloc,
		raw_text      = raw_text,
		base_offset   = doc.span.start,
		buf           = buf,
		entries       = entries,
		ignore_ranges = ignore_ranges,
		diags         = diags,
		source_id     = source_id if source_id != sp.SOURCE_ID_NONE else doc.source_id,
	}
	// Transfer ownership back to defer-deleted locals on return.
	defer {
		buf = e.buf
		entries = e.entries
		ignore_ranges = e.ignore_ranges
	}

	is_runes_mode := sem.is_runes_mode if sem != nil else _detect_runes_mode(doc)
	inst := doc.instance_script
	has_generics := inst != nil &&
		!sp.is_empty(inst.generics_span) &&
		inst.generics != nil &&
		len(inst.generics.params) > 0

	// Scratch metadata collected while lowering instance `<script>`.
	exports := make([dynamic]_Export_Item, 0, 4, scratch_alloc)
	defer delete(exports)

	bindables := make([dynamic]_Bindable_Item, 0, 4, scratch_alloc)
	defer delete(bindables)

	untyped_props := make([dynamic]_Untyped_Prop, 0, 8, scratch_alloc)
	defer delete(untyped_props)

	legacy_props := make([dynamic]_Legacy_Prop, 0, 8, scratch_alloc)
	defer delete(legacy_props)

	hoisted_stmts := make([dynamic]ast.Stmt, 0, 4, scratch_alloc)
	defer delete(hoisted_stmts)

	hoisted_helpers := make([dynamic]_Hoisted_Generic_Helper, 0, 4, scratch_alloc)
	defer delete(hoisted_helpers)

	meta := _Script_Meta{
		is_runes_mode   = is_runes_mode,
		props_type_span = sp.SPAN_NONE,
		exports         = &exports,
		bindables       = &bindables,
		untyped_props   = &untyped_props,
		legacy_props    = &legacy_props,
		hoisted_stmts   = &hoisted_stmts,
		hoisted_helpers = &hoisted_helpers,
	}

	// 1. Top-level `<script module>` body (emitted verbatim at module scope).
	if doc.module_script != nil && !sp.is_empty(doc.module_script.body_span) {
		_emit_verbatim_span(&e, doc.module_script.body_span)
		_emit_str(&e, "\n")
	}

	// 2. Hoist top-level imports (and re-exports) from instance `<script>`.
	if inst != nil && inst.parsed && inst.parse.program != nil {
		for stmt in inst.parse.program.body {
			if _is_hoisted_module_stmt(stmt) {
				_emit_stmt_verbatim(&e, stmt)
			}
		}
	}

	// 2b. For generic components (`<script generics="...">`), hoist local `interface Props` /
	//     `type Props` parameterized with `<Generics>` so the exported generic call signature
	//     infers `T` directly into props and snippet arguments without opaque indirection.
	if has_generics && inst != nil && inst.parsed && inst.parse.program != nil {
		_hoist_generic_props_decl(&e, inst, &meta)
	}

	// 3. Render function wrapper (`function __mimir_render<Generics>() { ... }`).
	_emit_str(&e, "function __mimir_render")
	if has_generics {
		_emit_byte(&e, '<')
		_emit_verbatim_span(&e, inst.generics_span)
		_emit_byte(&e, '>')
	}
	_emit_str(&e, "() {\n")
	for h in meta.hoisted_helpers^ {
		_emit_str(&e, "type ")
		_emit_str(&e, h.orig_name)
		_emit_str(&e, " = __MimirGenericHelper")
		_emit_u32(&e, h.id)
		_emit_byte(&e, '<')
		_emit_generic_param_names(&e, inst.generics.params)
		_emit_str(&e, ">;\n")
	}
	if meta.has_hoisted_generic_props && len(meta.hoisted_props_name) > 0 {
		_emit_str(&e, "type ")
		_emit_str(&e, meta.hoisted_props_name)
		_emit_str(&e, " = __MimirGenericProps<")
		_emit_generic_param_names(&e, inst.generics.params)
		_emit_str(&e, ">;\n")
	}

	// 4. Instance `<script>` body statements (stripping `export`, recording props/exports/bindables)
	//    interleaved with `$store` auto-subscriptions:
	//    - Stores declared outside instance `<script>` (imports, `<script module>`, globals) are
	//      emitted BEFORE `<script>` statements so `$store` reads in `<script>` never hit TDZ (TS2448).
	//    - Stores declared by an instance `<script>` statement are emitted IMMEDIATELY AFTER their
	//      declaring statement so both `store` and `$store` are initialized in declaration order.
	pending_subs := make([dynamic]_Pending_Store_Sub, 0, 4, scratch_alloc)
	defer delete(pending_subs)
	script_declared_names := make(map[string]struct{}, 0, scratch_alloc)
	defer delete(script_declared_names)
	stmt_declared_names := make(map[string]struct{}, 0, scratch_alloc)
	defer delete(stmt_declared_names)

	if sem != nil && len(sem.store_subscriptions) > 0 && !e.oom_hit {
		_collect_unique_store_subscriptions(&e, sem.store_subscriptions, &pending_subs)
		if inst != nil && inst.parsed && inst.parse.program != nil && len(pending_subs) > 0 {
			for stmt in inst.parse.program.body {
				if !_is_hoisted_module_stmt(stmt) {
					_collect_stmt_declared_names(stmt, &script_declared_names)
				}
			}
		}
		for &ps in pending_subs {
			if e.oom_hit {
				break
			}
			if _, in_script := script_declared_names[ps.sub.store_name]; !in_script {
				_emit_single_store_subscription(&e, ps.sub)
				ps.emitted = true
			}
		}
	}

	if inst != nil && inst.parsed && inst.parse.program != nil {
		for stmt in inst.parse.program.body {
			if e.oom_hit {
				break
			}
			_lower_instance_stmt(&e, stmt, &meta)
			if len(pending_subs) > 0 && !_is_hoisted_module_stmt(stmt) && !e.oom_hit {
				clear(&stmt_declared_names)
				_collect_stmt_declared_names(stmt, &stmt_declared_names)
				if len(stmt_declared_names) > 0 {
					for &ps in pending_subs {
						if ps.emitted || e.oom_hit {
							continue
						}
						if _, declared_here := stmt_declared_names[ps.sub.store_name]; declared_here {
							_emit_single_store_subscription(&e, ps.sub)
							ps.emitted = true
						}
					}
				}
			}
		}
	}

	// 5. Fallback: emit any remaining unemitted `$store` auto-subscriptions.
	if len(pending_subs) > 0 && !e.oom_hit {
		for &ps in pending_subs {
			if ps.emitted || e.oom_hit {
				continue
			}
			_emit_single_store_subscription(&e, ps.sub)
			ps.emitted = true
		}
	}

	// 6. Hoist top-level `{#snippet ...}` blocks so `<script>` / earlier template code can invoke them.
	if !e.oom_hit {
		for child in doc.children {
			if sn, ok := child.(^svelte.Snippet_Block); ok && sn != nil {
				_lower_snippet_decl(&e, sn)
			}
		}
	}

	// 7. Lower template markup (wrap in `async () => { ... }` only when `{#await}` or template `await` is used).
	if !e.oom_hit {
		needs_async := _nodes_need_async(doc.children, skip_top_snippets = true)
		if needs_async {
			_emit_str(&e, "const __mimir_tpl = async () => {\n")
		}
		for child in doc.children {
			if e.oom_hit {
				break
			}
			if _, is_sn := child.(^svelte.Snippet_Block); is_sn {
				continue // already hoisted
			}
			_lower_node(&e, child, depth = 0)
		}
		if needs_async {
			_emit_str(&e, "};\nvoid __mimir_tpl;\n")
		}
	}

	// 8. Return component descriptor from `__mimir_render`.
	//    For generic components, return the exports object directly so `ReturnType<typeof __mimir_render>`
	//    resolves cleanly without an unreduced `["exports"]` indexed-access over generic `Props<T>`.
	if has_generics {
		_emit_str(&e, "void ({} as ")
		_emit_props_type(&e, &meta)
		_emit_str(&e, ");\nreturn {")
		for exp, idx in meta.exports^ {
			if idx > 0 {
				_emit_str(&e, ", ")
			}
			_emit_prop_key(&e, exp.exported, exp.span)
			_emit_str(&e, ": ")
			_emit_mapped_str(&e, exp.local, exp.span)
		}
		_emit_str(&e, "};\n}\n")
	} else {
		_emit_str(&e, "return { props: {} as ")
		_emit_props_type(&e, &meta)
		_emit_str(&e, ", exports: {")
		for exp, idx in meta.exports^ {
			if idx > 0 {
				_emit_str(&e, ", ")
			}
			_emit_prop_key(&e, exp.exported, exp.span)
			_emit_str(&e, ": ")
			_emit_mapped_str(&e, exp.local, exp.span)
		}
		_emit_str(&e, "}, bindings: __mimir_svelte_bindings(")
		for b, idx in meta.bindables^ {
			if idx > 0 {
				_emit_str(&e, ", ")
			}
			_emit_js_string_lit_mapped(&e, b.name, b.span)
		}
		_emit_str(&e, ") };\n}\n")
	}

	// 9. Default component export (generic or non-generic).
	if has_generics {
		_emit_generic_component_export(&e, inst, &meta)
	} else {
		_emit_str(&e, "const __mimir_r = __mimir_render();\n")
		_emit_str(&e, "declare const __mimir_component: import(\"svelte\").Component<typeof __mimir_r[\"props\"], typeof __mimir_r[\"exports\"], typeof __mimir_r[\"bindings\"]>;\n")
		_emit_str(&e, "export default __mimir_component;\n")
	}

	if e.oom_hit {
		return Lower_Result{
			is_ts         = doc.is_ts,
			is_runes_mode = is_runes_mode,
			has_generics  = has_generics,
			oom_hit       = true,
		}
	}

	// Finalize arena copies.
	ts_text, terr := arena.alloc_string(a, string(e.buf[:]))
	if terr != nil {
		return Lower_Result{oom_hit = true}
	}
	final_entries, fe_err := arena.alloc_slice_clone(a, e.entries[:])
	if fe_err != nil {
		return Lower_Result{oom_hit = true}
	}
	final_ignores, fi_err := arena.alloc_slice_clone(a, e.ignore_ranges[:])
	if fi_err != nil {
		return Lower_Result{oom_hit = true}
	}

	return Lower_Result{
		ts_text = ts_text,
		span_map = Span_Map{
			entries       = final_entries,
			ignore_ranges = final_ignores,
		},
		is_ts         = doc.is_ts,
		is_runes_mode = is_runes_mode,
		has_generics  = has_generics,
		oom_hit       = false,
	}
}

// =============================================================================
// Internal Emitter & Metadata Structures
// =============================================================================

@(private = "file")
_MAX_LOWER_DEPTH :: u32(512)

@(private = "file")
_Emitter :: struct {
	scratch_alloc: mem.Allocator,
	raw_text:      string,
	base_offset:   u32,
	buf:           [dynamic]u8,
	entries:       [dynamic]Span_Map_Entry,
	ignore_ranges: [dynamic]Ignore_Range,
	diags:         ^diag.Diag_Bag,
	source_id:     sp.Source_Id,
	tmp_counter:   u32,
	ignore_depth:  u32,
	oom_hit:       bool,
}

@(private = "file")
_Export_Item :: struct {
	local:    string,
	exported: string,
	span:     sp.Span,
}

@(private = "file")
_Bindable_Item :: struct {
	name: string,
	span: sp.Span,
}

@(private = "file")
_Untyped_Prop :: struct {
	name:        string,
	span:        sp.Span,
	is_optional: bool,
}

@(private = "file")
_Legacy_Prop :: struct {
	name:      string,
	name_span: sp.Span,
	type_span: sp.Span,
	has_init:  bool,
}

@(private = "file")
_Hoisted_Generic_Helper :: struct {
	orig_name: string,
	id:        u32,
}

@(private = "file")
_Script_Meta :: struct {
	is_runes_mode:              bool,
	has_props_rune:             bool,
	has_rest_props:             bool,
	has_hoisted_generic_props:  bool,
	generic_props_hoist_aborted: bool,
	hoisted_props_name:         string,
	props_type_span:            sp.Span,
	exports:                    ^[dynamic]_Export_Item,
	bindables:                  ^[dynamic]_Bindable_Item,
	untyped_props:              ^[dynamic]_Untyped_Prop,
	legacy_props:               ^[dynamic]_Legacy_Prop,
	hoisted_stmts:              ^[dynamic]ast.Stmt,
	hoisted_helpers:            ^[dynamic]_Hoisted_Generic_Helper,
}

@(private = "file", require_results)
_cur_gen_pos :: #force_inline proc "contextless" (e: ^_Emitter) -> u32 {
	return u32(len(e.buf))
}

@(private = "file", require_results)
_next_tmp :: #force_inline proc "contextless" (e: ^_Emitter) -> u32 {
	id := e.tmp_counter
	e.tmp_counter += 1
	return id
}

@(private = "file")
_emit_byte :: proc(e: ^_Emitter, b: u8) {
	if e.oom_hit {
		return
	}
	if _, err := append(&e.buf, b); err != nil {
		e.oom_hit = true
	}
}

@(private = "file")
_emit_str :: proc(e: ^_Emitter, s: string) {
	if e.oom_hit || len(s) == 0 {
		return
	}
	if _, err := append(&e.buf, ..transmute([]u8)s); err != nil {
		e.oom_hit = true
	}
}

@(private = "file")
_emit_u32 :: proc(e: ^_Emitter, n: u32) {
	if e.oom_hit {
		return
	}
	var_buf: [12]u8 = ---
	v := n
	i := len(var_buf)
	if v == 0 {
		_emit_byte(e, '0')
		return
	}
	for v > 0 {
		i -= 1
		var_buf[i] = u8('0' + (v % 10))
		v /= 10
	}
	_emit_str(e, string(var_buf[i:]))
}

@(private = "file", require_results)
_slice_raw :: proc "contextless" (e: ^_Emitter, s: sp.Span) -> (text: string, ok: bool) {
	if !sp.is_valid(s) || s.start < e.base_offset {
		return "", false
	}
	lo := int(s.start - e.base_offset)
	hi := int(s.end - e.base_offset)
	if lo < 0 || hi < lo || hi > len(e.raw_text) {
		return "", false
	}
	return e.raw_text[lo:hi], true
}

@(private = "file")
_push_map_entry :: proc(e: ^_Emitter, gen_start, gen_end, orig_start, orig_end: u32) {
	if e.oom_hit || gen_end <= gen_start {
		return
	}
	// Preserve strict sorted non-overlapping invariant.
	if len(e.entries) > 0 && gen_start < e.entries[len(e.entries) - 1].gen_end {
		return
	}
	if _, err := append(&e.entries, Span_Map_Entry{
		gen_start  = gen_start,
		gen_end    = gen_end,
		orig_start = orig_start,
		orig_end   = orig_end,
	}); err != nil {
		e.oom_hit = true
	}
}

@(private = "file")
_emit_verbatim_span :: proc(e: ^_Emitter, orig_span: sp.Span) -> bool {
	if e.oom_hit {
		return false
	}
	txt, ok := _slice_raw(e, orig_span)
	if !ok || len(txt) == 0 {
		return false
	}
	gs := _cur_gen_pos(e)
	_emit_str(e, txt)
	ge := _cur_gen_pos(e)
	_push_map_entry(e, gs, ge, orig_span.start, orig_span.end)
	return true
}

@(private = "file")
_emit_mapped_str :: proc(e: ^_Emitter, text: string, orig_span: sp.Span) {
	if e.oom_hit || len(text) == 0 {
		return
	}
	gs := _cur_gen_pos(e)
	_emit_str(e, text)
	ge := _cur_gen_pos(e)
	if sp.is_valid(orig_span) && orig_span.end > orig_span.start {
		_push_map_entry(e, gs, ge, orig_span.start, orig_span.end)
	}
}

@(private = "file", require_results)
_begin_ignore :: proc(e: ^_Emitter) -> u32 {
	e.ignore_depth += 1
	return _cur_gen_pos(e)
}

@(private = "file")
_end_ignore :: proc(e: ^_Emitter, start: u32) {
	if e.ignore_depth == 0 {
		return
	}
	e.ignore_depth -= 1
	if e.ignore_depth > 0 || e.oom_hit {
		return
	}
	end := _cur_gen_pos(e)
	if end <= start {
		return
	}
	if len(e.ignore_ranges) > 0 && start < e.ignore_ranges[len(e.ignore_ranges) - 1].gen_end {
		return
	}
	if _, err := append(&e.ignore_ranges, Ignore_Range{
		gen_start = start,
		gen_end   = end,
	}); err != nil {
		e.oom_hit = true
	}
}

@(private = "file")
_emit_js_string_lit :: proc(e: ^_Emitter, s: string) {
	_emit_byte(e, '"')
	for i := 0; i < len(s); i += 1 {
		b := s[i]
		switch b {
		case '\\':
			_emit_str(e, "\\\\")
		case '"':
			_emit_str(e, "\\\"")
		case '\n':
			_emit_str(e, "\\n")
		case '\r':
			_emit_str(e, "\\r")
		case '\t':
			_emit_str(e, "\\t")
		case 0:
			_emit_str(e, "\\u0000")
		case 0xE2:
			// Escape U+2028 (E2 80 A8) and U+2029 (E2 80 A9) line terminators.
			if i + 2 < len(s) && s[i + 1] == 0x80 && (s[i + 2] == 0xA8 || s[i + 2] == 0xA9) {
				if s[i + 2] == 0xA8 {
					_emit_str(e, "\\u2028")
				} else {
					_emit_str(e, "\\u2029")
				}
				i += 2
			} else {
				_emit_byte(e, b)
			}
		case:
			_emit_byte(e, b)
		}
	}
	_emit_byte(e, '"')
}

@(private = "file")
_emit_js_string_lit_mapped :: proc(e: ^_Emitter, s: string, orig_span: sp.Span) {
	gs := _cur_gen_pos(e)
	_emit_js_string_lit(e, s)
	ge := _cur_gen_pos(e)
	if sp.is_valid(orig_span) && orig_span.end > orig_span.start {
		_push_map_entry(e, gs, ge, orig_span.start, orig_span.end)
	}
}

@(private = "file")
_emit_template_text :: proc(e: ^_Emitter, s: string) {
	for i := 0; i < len(s); i += 1 {
		b := s[i]
		switch b {
		case '\\':
			_emit_str(e, "\\\\")
		case '`':
			_emit_str(e, "\\`")
		case '$':
			if i + 1 < len(s) && s[i + 1] == '{' {
				_emit_str(e, "\\$")
			} else {
				_emit_byte(e, '$')
			}
		case '\r':
			_emit_str(e, "\\r")
		case:
			_emit_byte(e, b)
		}
	}
}

@(private = "file", require_results)
_is_valid_js_ident :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	b0 := s[0]
	if !((b0 >= 'a' && b0 <= 'z') || (b0 >= 'A' && b0 <= 'Z') || b0 == '_' || b0 == '$') {
		return false
	}
	for i := 1; i < len(s); i += 1 {
		b := s[i]
		if !((b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b == '$') {
			return false
		}
	}
	return true
}

@(private = "file")
_emit_prop_key :: proc(e: ^_Emitter, name: string, name_span: sp.Span) {
	if _is_valid_js_ident(name) {
		_emit_mapped_str(e, name, name_span)
	} else {
		_emit_js_string_lit_mapped(e, name, name_span)
	}
}

// =============================================================================
// Runes Mode Detection Fallback (when `sem == nil`)
// =============================================================================

@(private = "file", require_results)
_detect_runes_mode :: proc(doc: ^svelte.Document) -> bool {
	if doc == nil {
		return false
	}
	// Check `<svelte:options runes={true/false}>` first.
	for child in doc.children {
		se, ok := child.(^svelte.Svelte_Element)
		if !ok || se == nil || se.element_kind != .Options {
			continue
		}
		for item in se.attrs {
			attr, is_a := item.(^svelte.Attribute)
			if !is_a || attr == nil || attr.lower_name != "runes" {
				continue
			}
			if !attr.has_value {
				return true
			}
			if len(attr.parts) == 1 {
				if et, is_et := attr.parts[0].(^svelte.Expression_Tag); is_et && et != nil {
					if bl, is_bl := et.expr.(^ast.Boolean_Literal); is_bl && bl != nil {
						return bl.value
					}
				}
			}
		}
	}
	// Otherwise scan instance `<script>` for any Svelte 5 rune call.
	if doc.instance_script != nil && doc.instance_script.parsed && doc.instance_script.parse.program != nil {
		for stmt in doc.instance_script.parse.program.body {
			if _stmt_has_rune_call(stmt) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_is_rune_name :: proc "contextless" (name: string) -> bool {
	switch name {
	case "$state", "$derived", "$effect", "$props", "$bindable", "$inspect", "$host":
		return true
	}
	return false
}

@(private = "file", require_results)
_is_rune_bare_name :: proc "contextless" (name: string) -> bool {
	switch name {
	case "state", "derived", "effect", "props", "bindable", "inspect", "host":
		return true
	}
	return false
}

@(private = "file", require_results)
_stmt_has_rune_call :: proc(stmt: ast.Stmt) -> bool {
	#partial switch s in stmt {
	case ^ast.Variable_Declaration:
		if s == nil {
			return false
		}
		for &d in s.declarations {
			if _expr_has_rune_call(d.init) {
				return true
			}
		}
	case ^ast.Expr_Stmt:
		if s != nil {
			return _expr_has_rune_call(s.expression)
		}
	case ^ast.Export_Declaration:
		if s != nil {
			return _stmt_has_rune_call(ast.decl_to_stmt(s.declaration))
		}
	}
	return false
}

@(private = "file", require_results)
_expr_has_rune_call :: proc(expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	#partial switch x in expr {
	case ^ast.Call_Expr:
		if x == nil {
			return false
		}
		if id, ok := x.callee.(^ast.Ident_Ref); ok && id != nil && _is_rune_name(id.name) {
			return true
		}
		if mem_expr, ok := x.callee.(^ast.Static_Member_Expr); ok && mem_expr != nil {
			if id, ok2 := mem_expr.object.(^ast.Ident_Ref); ok2 && id != nil && _is_rune_name(id.name) {
				return true
			}
		}
	case ^ast.Ts_As_Expr:
		if x != nil {
			return _expr_has_rune_call(x.expression)
		}
	case ^ast.Ts_Satisfies_Expr:
		if x != nil {
			return _expr_has_rune_call(x.expression)
		}
	case ^ast.Paren_Expr:
		if x != nil {
			return _expr_has_rune_call(x.expression)
		}
	}
	return false
}

// =============================================================================
// Instance `<script>` Lowering & Props / Exports / Bindables Extraction
// =============================================================================

@(private = "file", require_results)
_is_hoisted_module_stmt :: proc "contextless" (stmt: ast.Stmt) -> bool {
	#partial switch s in stmt {
	case ^ast.Import_Declaration,
	     ^ast.Ts_Import_Equals_Declaration,
	     ^ast.Export_From_Declaration,
	     ^ast.Export_All_Declaration:
		return s != nil
	}
	return false
}

@(private = "file")
_emit_stmt_verbatim :: proc(e: ^_Emitter, stmt: ast.Stmt) {
	span := ast.stmt_span(stmt)
	if sp.is_empty(span) {
		return
	}
	txt, ok := _slice_raw(e, span)
	if !ok || len(txt) == 0 {
		return
	}
	_emit_verbatim_span(e, span)
	last := txt[len(txt) - 1]
	if last == ';' || last == '}' {
		_emit_byte(e, '\n')
		return
	}
	#partial switch _ in stmt {
	case ^ast.Block_Stmt,
	     ^ast.Empty_Stmt,
	     ^ast.If_Stmt,
	     ^ast.For_Stmt,
	     ^ast.For_In_Stmt,
	     ^ast.For_Of_Stmt,
	     ^ast.While_Stmt,
	     ^ast.Switch_Stmt,
	     ^ast.Try_Stmt,
	     ^ast.Function_Node,
	     ^ast.Class_Node,
	     ^ast.Ts_Interface_Declaration,
	     ^ast.Ts_Enum_Declaration,
	     ^ast.Ts_Module_Declaration:
		_emit_byte(e, '\n')
	case:
		_emit_str(e, ";\n")
	}
}

@(private = "file")
_emit_decl_verbatim :: proc(e: ^_Emitter, decl: ast.Decl) {
	_emit_stmt_verbatim(e, ast.decl_to_stmt(decl))
}

@(private = "file")
_lower_instance_stmt :: proc(e: ^_Emitter, stmt: ast.Stmt, meta: ^_Script_Meta) {
	if stmt == nil || _is_hoisted_module_stmt(stmt) {
		return
	}
	if meta.hoisted_stmts != nil {
		for hs in meta.hoisted_stmts^ {
			if stmt == hs {
				return
			}
		}
	}

	#partial switch s in stmt {
	case ^ast.Export_Declaration:
		if s == nil {
			return
		}
		_lower_export_declaration(e, s, meta)

	case ^ast.Export_Named_Declaration:
		if s == nil || s.export_kind == .Type {
			return
		}
		for spec in s.specifiers {
			if spec == nil || spec.export_kind == .Type {
				continue
			}
			local_name, local_span := _module_export_name(spec.local)
			exported_name, _ := _module_export_name(spec.exported)
			if len(exported_name) == 0 {
				exported_name = local_name
			}
			if len(local_name) > 0 {
				if _, err := append(meta.exports, _Export_Item{
					local    = local_name,
					exported = exported_name,
					span     = local_span,
				}); err != nil {
					e.oom_hit = true
				}
			}
		}

	case ^ast.Export_Default_Declaration:
		if s == nil {
			return
		}
		// Strip `export default ` so it remains syntax-valid inside `__mimir_render`.
		inner_span := ast.export_default_decl_kind_span(s.declaration)
		if !sp.is_empty(inner_span) {
			_emit_str(e, "void (")
			_emit_verbatim_span(e, inner_span)
			_emit_str(e, ");\n")
		}

	case ^ast.Ts_Export_Assignment, ^ast.Ts_Namespace_Export_Declaration:
		// Not valid inside function body; omit.

	case ^ast.Variable_Declaration:
		if s != nil {
			_inspect_var_decl_for_props(e, s, meta)
		}
		_emit_stmt_verbatim(e, stmt)

	case:
		_emit_stmt_verbatim(e, stmt)
	}
}

@(private = "file")
_emit_legacy_prop_var_decl :: proc(e: ^_Emitter, vd: ^ast.Variable_Declaration) {
	if vd == nil || len(vd.declarations) == 0 {
		return
	}
	_emit_str(e, "let ")
	first := true
	for &decl in vd.declarations {
		if sp.is_empty(decl.span) {
			continue
		}
		if !first {
			_emit_str(e, ", ")
		}
		first = false
		_emit_verbatim_span(e, decl.span)
		if decl.init == nil {
			_emit_str(e, " = __mimir_svelte_any()")
		}
	}
	if first {
		_emit_str(e, "__mimir_legacy_empty = __mimir_svelte_any()")
	}
	_emit_str(e, ";\n")
}

@(private = "file")
_lower_export_declaration :: proc(e: ^_Emitter, exp: ^ast.Export_Declaration, meta: ^_Script_Meta) {
	inner := exp.declaration
	if inner == nil {
		return
	}

	if exp.export_kind != .Type {
		if vd, is_vd := inner.(^ast.Variable_Declaration); is_vd && vd != nil && !meta.is_runes_mode && vd.kind == .Let {
			// Legacy Svelte 4 prop (`export let foo: string; export let count = 1;`):
			// Initialize uninitialized props so strict definite-assignment (TS2454) does not fire.
			_emit_legacy_prop_var_decl(e, vd)
			for &decl in vd.declarations {
				if id, ok := decl.binding.(^ast.Binding_Ident); ok && id != nil {
					ts := sp.SPAN_NONE
					if decl.type_annotation != nil {
						ts = ast.ts_type_span(decl.type_annotation)
					}
					if _, err := append(meta.legacy_props, _Legacy_Prop{
						name      = id.name,
						name_span = id.span,
						type_span = ts,
						has_init  = decl.init != nil,
					}); err != nil {
						e.oom_hit = true
					}
				}
			}
			return
		}
	}

	// Emit inner declaration without the leading `export ` keyword (1:1 span preserved).
	_emit_decl_verbatim(e, inner)

	if exp.export_kind == .Type {
		return
	}

	#partial switch d in inner {
	case ^ast.Variable_Declaration:
		if d == nil {
			return
		}
		// Component instance export (`export const ...`, or `export let ...` in runes mode).
		for &decl in d.declarations {
			_collect_pattern_exports(e, decl.binding, meta.exports)
		}

	case ^ast.Function_Node:
		if d != nil && d.name != nil {
			if _, err := append(meta.exports, _Export_Item{
				local    = d.name.name,
				exported = d.name.name,
				span     = d.name.span,
			}); err != nil {
				e.oom_hit = true
			}
		}

	case ^ast.Class_Node:
		if d != nil && d.name != nil {
			if _, err := append(meta.exports, _Export_Item{
				local    = d.name.name,
				exported = d.name.name,
				span     = d.name.span,
			}); err != nil {
				e.oom_hit = true
			}
		}

	case ^ast.Ts_Enum_Declaration:
		if d != nil && d.name != nil {
			if _, err := append(meta.exports, _Export_Item{
				local    = d.name.name,
				exported = d.name.name,
				span     = d.name.span,
			}); err != nil {
				e.oom_hit = true
			}
		}
	}
}

@(private = "file")
_collect_pattern_exports :: proc(e: ^_Emitter, pat: ast.Binding_Pattern, out: ^[dynamic]_Export_Item) {
	if pat == nil || e.oom_hit {
		return
	}
	#partial switch p in pat {
	case ^ast.Binding_Ident:
		if p != nil && len(p.name) > 0 {
			if _, err := append(out, _Export_Item{
				local    = p.name,
				exported = p.name,
				span     = p.span,
			}); err != nil {
				e.oom_hit = true
			}
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			_collect_pattern_exports(e, p.left, out)
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				_collect_pattern_exports(e, prop.value, out)
			}
			if p.rest != nil {
				_collect_pattern_exports(e, p.rest.argument, out)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(ast.Binding_Pattern); ok {
					_collect_pattern_exports(e, bp, out)
				}
			}
			if p.rest != nil {
				_collect_pattern_exports(e, p.rest.argument, out)
			}
		}
	}
}

@(private = "file", require_results)
_module_export_name :: proc "contextless" (m: ast.Module_Export_Name) -> (name: string, span: sp.Span) {
	switch v in m {
	case ^ast.Ident_Name:
		if v != nil {
			return v.name, v.span
		}
	case ^ast.Ident_Ref:
		if v != nil {
			return v.name, v.span
		}
	case ^ast.String_Literal:
		if v != nil {
			return string(v.value), v.span
		}
	}
	return "", sp.SPAN_NONE
}

@(private = "file", require_results)
_is_call_to_ident :: proc "contextless" (expr: ast.Expr, name: string) -> bool {
	inner := ast.expr_without_parens(expr)
	if inner == nil {
		return false
	}
	#partial switch x in inner {
	case ^ast.Call_Expr:
		if x == nil {
			return false
		}
		if id, ok := x.callee.(^ast.Ident_Ref); ok && id != nil {
			return id.name == name
		}
	case ^ast.Ts_As_Expr:
		if x != nil {
			return _is_call_to_ident(x.expression, name)
		}
	case ^ast.Ts_Satisfies_Expr:
		if x != nil {
			return _is_call_to_ident(x.expression, name)
		}
	}
	return false
}

@(private = "file", require_results)
_props_init_as_type_span :: proc "contextless" (expr: ast.Expr) -> sp.Span {
	inner := ast.expr_without_parens(expr)
	if as_e, ok := inner.(^ast.Ts_As_Expr); ok && as_e != nil {
		return ast.ts_type_span(as_e.type_annotation)
	}
	return sp.SPAN_NONE
}

@(private = "file", require_results)
_prop_key_name :: proc "contextless" (key: ast.Property_Key) -> (name: string, span: sp.Span, ok: bool) {
	#partial switch k in key {
	case ^ast.Ident_Name:
		if k != nil {
			return k.name, k.span, true
		}
	case ^ast.Private_Ident:
		if k != nil {
			return k.name, k.span, true
		}
	case ^ast.String_Literal:
		if k != nil {
			return string(k.value), k.span, true
		}
	}
	return "", sp.SPAN_NONE, false
}

@(private = "file")
_inspect_var_decl_for_props :: proc(e: ^_Emitter, vd: ^ast.Variable_Declaration, meta: ^_Script_Meta) {
	for &decl in vd.declarations {
		if !_is_call_to_ident(decl.init, "$props") {
			continue
		}
		meta.has_props_rune = true
		meta.is_runes_mode = true

		// Capture explicit type annotation: `let { ... }: Props = $props()` or `let props = $props() as Props`.
		if decl.type_annotation != nil {
			ts := ast.ts_type_span(decl.type_annotation)
			if !sp.is_empty(ts) {
				meta.props_type_span = ts
			}
		} else {
			as_span := _props_init_as_type_span(decl.init)
			if !sp.is_empty(as_span) {
				meta.props_type_span = as_span
			}
		}

		// Walk Object_Pattern properties for `$bindable(...)` defaults and untyped prop synthesis.
		if obj, is_obj := decl.binding.(^ast.Object_Pattern); is_obj && obj != nil {
			if obj.rest != nil {
				meta.has_rest_props = true
			}
			for &prop in obj.properties {
				if prop.computed {
					continue
				}
				pname, pspan, has_key := _prop_key_name(ast.binding_property_key(&prop))
				if !has_key || len(pname) == 0 {
					continue
				}
				is_optional := false
				if ap, is_ap := prop.value.(^ast.Assignment_Pattern); is_ap && ap != nil {
					is_optional = true
					if _is_call_to_ident(ap.right, "$bindable") {
						if _, err := append(meta.bindables, _Bindable_Item{
							name = pname,
							span = pspan,
						}); err != nil {
							e.oom_hit = true
						}
					}
				}
				if _, err := append(meta.untyped_props, _Untyped_Prop{
					name        = pname,
					span        = pspan,
					is_optional = is_optional,
				}); err != nil {
					e.oom_hit = true
				}
			}
		}
	}
}

@(private = "file")
_emit_props_type :: proc(e: ^_Emitter, meta: ^_Script_Meta) {
	if !sp.is_empty(meta.props_type_span) {
		_emit_verbatim_span(e, meta.props_type_span)
		return
	}

	// Untyped `$props()` destructuring: synthesize `{ a: any; b?: any; [key: string]: any }`.
	if meta.has_props_rune {
		if len(meta.untyped_props^) == 0 {
			_emit_str(e, "Record<string, any>")
			return
		}
		_emit_str(e, "{ ")
		for p in meta.untyped_props^ {
			_emit_prop_key(e, p.name, p.span)
			if p.is_optional {
				_emit_str(e, "?: any; ")
			} else {
				_emit_str(e, ": any; ")
			}
		}
		if meta.has_rest_props {
			_emit_str(e, "[key: string]: any; ")
		}
		_emit_byte(e, '}')
		return
	}

	// Legacy Svelte 4 `export let` props.
	if len(meta.legacy_props^) > 0 {
		_emit_str(e, "{ ")
		for lp in meta.legacy_props^ {
			_emit_prop_key(e, lp.name, lp.name_span)
			if lp.has_init {
				_emit_str(e, "?: ")
			} else {
				_emit_str(e, ": ")
			}
			if !sp.is_empty(lp.type_span) {
				_emit_verbatim_span(e, lp.type_span)
			} else if lp.has_init {
				_emit_str(e, "typeof ")
				_emit_mapped_str(e, lp.name, lp.name_span)
			} else {
				_emit_str(e, "any")
			}
			_emit_str(e, "; ")
		}
		_emit_byte(e, '}')
		return
	}

	if meta.is_runes_mode {
		_emit_str(e, "Record<string, never>")
	} else {
		_emit_str(e, "Record<string, any>")
	}
}

@(private = "file")
_emit_generic_param_names :: proc(e: ^_Emitter, params: []ast.Ts_Type_Parameter) {
	for &tp, idx in params {
		if idx > 0 {
			_emit_str(e, ", ")
		}
		if tp.name != nil {
			_emit_str(e, tp.name.name)
		} else {
			_emit_str(e, "any")
		}
	}
}

@(private = "file", require_results)
_unwrap_local_type_decl :: proc "contextless" (
	stmt: ast.Stmt,
) -> (
	iface: ^ast.Ts_Interface_Declaration,
	alias: ^ast.Ts_Type_Alias_Declaration,
	name: string,
) {
	inner := stmt
	if exp, is_exp := stmt.(^ast.Export_Declaration); is_exp && exp != nil {
		inner = ast.decl_to_stmt(exp.declaration)
	}
	#partial switch s in inner {
	case ^ast.Ts_Interface_Declaration:
		if s != nil && s.name != nil && len(s.name.name) > 0 {
			return s, nil, s.name.name
		}
	case ^ast.Ts_Type_Alias_Declaration:
		if s != nil && s.name != nil && len(s.name.name) > 0 {
			return nil, s, s.name.name
		}
	}
	return nil, nil, ""
}

@(private = "file", require_results)
_qualified_root_ident :: proc "contextless" (q: ^ast.Ts_Qualified_Name) -> string {
	cur := q
	for cur != nil {
		#partial switch l in cur.left {
		case ^ast.Ident_Ref:
			return l.name if l != nil else ""
		case ^ast.Ts_Qualified_Name:
			cur = l
		case:
			return ""
		}
	}
	return ""
}

@(private = "file", require_results)
_expr_root_ident :: proc "contextless" (expr: ast.Expr) -> string {
	cur := expr
	for cur != nil {
		#partial switch x in cur {
		case ^ast.Ident_Ref:
			return x.name if x != nil else ""
		case ^ast.Static_Member_Expr:
			cur = x.object if x != nil else nil
		case ^ast.Paren_Expr:
			cur = x.expression if x != nil else nil
		case:
			return ""
		}
	}
	return ""
}

@(private = "file", require_results)
_type_query_root_ident :: proc "contextless" (q: ast.Ts_Type_Query_Expr_Name) -> string {
	#partial switch x in q {
	case ^ast.Ident_Ref:
		return x.name if x != nil else ""
	case ^ast.Ts_Qualified_Name:
		return _qualified_root_ident(x)
	}
	return ""
}

@(private = "file")
_Local_Type_Decl :: struct {
	stmt:          ast.Stmt,
	iface:         ^ast.Ts_Interface_Declaration,
	alias:         ^ast.Ts_Type_Alias_Declaration,
	name:          string,
	needed:        bool,
	uses_generics: bool,
	blocked:       bool,
	has_helper_id: bool,
	helper_id:     u32,
}

@(private = "file")
_Generic_Ref_Subst :: struct {
	span:      sp.Span,
	helper_id: u32,
}

@(private = "file")
_collect_type_decl_refs :: proc(
	stmt: ast.Stmt,
	out_type_refs: ^[dynamic]string,
	out_typeof_refs: ^[dynamic]string,
	alloc: mem.Allocator,
) -> (oom_hit: bool) {
	Scan :: struct {
		type_refs:   ^[dynamic]string,
		typeof_refs: ^[dynamic]string,
		oom_hit:     bool,
	}
	scan := Scan{type_refs = out_type_refs, typeof_refs = out_typeof_refs}
	wctx: ast.Walk_Ctx
	wctx.user_data = &scan
	wctx.allocator = alloc

	v := ast.Visitor{
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			s := (^Scan)(ctx.user_data)
			#partial switch n in node {
			case ^ast.Ts_Type_Reference:
				if n == nil {
					return .Continue
				}
				rname := _qualified_root_ident(n.qualified) if n.qualified != nil else n.ident.name
				if len(rname) > 0 {
					if _, err := append(s.type_refs, rname); err != nil {
						s.oom_hit = true
						return .Stop
					}
				}
			case ^ast.Ts_Interface_Heritage:
				if n == nil {
					return .Continue
				}
				rname := _expr_root_ident(n.expression)
				if len(rname) > 0 {
					if _, err := append(s.type_refs, rname); err != nil {
						s.oom_hit = true
						return .Stop
					}
				}
			case ^ast.Ts_Type_Query:
				if n == nil {
					return .Continue
				}
				rname := _type_query_root_ident(n.expr_name)
				if len(rname) > 0 {
					if _, err := append(s.typeof_refs, rname); err != nil {
						s.oom_hit = true
						return .Stop
					}
				}
			}
			return .Continue
		},
	}
	ast.walk_stmt(stmt, &v, &wctx)
	return scan.oom_hit
}

@(private = "file")
_collect_local_value_names :: proc(prog: ^ast.Program, out: ^map[string]struct{}) {
	if prog == nil || out == nil {
		return
	}
	for stmt in prog.body {
		if _is_hoisted_module_stmt(stmt) {
			continue
		}
		inner := stmt
		if exp, is_exp := stmt.(^ast.Export_Declaration); is_exp && exp != nil {
			inner = ast.decl_to_stmt(exp.declaration)
		}
		#partial switch s in inner {
		case ^ast.Variable_Declaration:
			if s != nil {
				for &d in s.declarations {
					_collect_binding_names(d.binding, out)
				}
			}
		case ^ast.Function_Node:
			if s != nil && s.name != nil && len(s.name.name) > 0 {
				out^[s.name.name] = {}
			}
		case ^ast.Class_Node:
			if s != nil && s.name != nil && len(s.name.name) > 0 {
				out^[s.name.name] = {}
			}
		case ^ast.Ts_Enum_Declaration:
			if s != nil && s.name != nil && len(s.name.name) > 0 {
				out^[s.name.name] = {}
			}
		}
	}
}

@(private = "file")
_collect_binding_names :: proc(pat: ast.Binding_Pattern, out: ^map[string]struct{}, depth: u32 = 0) {
	if pat == nil || out == nil || depth > 64 {
		return
	}
	#partial switch p in pat {
	case ^ast.Binding_Ident:
		if p != nil && len(p.name) > 0 {
			out^[p.name] = {}
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			_collect_binding_names(p.left, out, depth + 1)
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				_collect_binding_names(prop.value, out, depth + 1)
			}
			if p.rest != nil {
				_collect_binding_names(p.rest.argument, out, depth + 1)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(ast.Binding_Pattern); ok {
					_collect_binding_names(bp, out, depth + 1)
				}
			}
			if p.rest != nil {
				_collect_binding_names(p.rest.argument, out, depth + 1)
			}
		}
	}
}

@(private = "file", require_results)
_tparams_contain :: proc "contextless" (tparams: ^ast.Ts_Type_Parameter_Declaration, name: string) -> bool {
	if tparams == nil || len(name) == 0 {
		return false
	}
	for &tp in tparams.params {
		if tp.name != nil && tp.name.name == name {
			return true
		}
	}
	return false
}

@(private = "file")
_emit_span_with_generic_helper_subst :: proc(
	e: ^_Emitter,
	root_stmt: ast.Stmt,
	span: sp.Span,
	params: []ast.Ts_Type_Parameter,
	helpers: []_Hoisted_Generic_Helper,
) {
	if len(helpers) == 0 {
		_emit_verbatim_span(e, span)
		return
	}

	substs, serr := make([dynamic]_Generic_Ref_Subst, 0, 4, e.scratch_alloc)
	if serr != .None {
		e.oom_hit = true
		return
	}
	defer delete(substs)

	Scan :: struct {
		helpers: []_Hoisted_Generic_Helper,
		span:    sp.Span,
		out:     ^[dynamic]_Generic_Ref_Subst,
		oom_hit: bool,
	}
	scan := Scan{helpers = helpers, span = span, out = &substs}
	wctx: ast.Walk_Ctx
	wctx.user_data = &scan
	wctx.allocator = e.scratch_alloc

	v := ast.Visitor{
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			s := (^Scan)(ctx.user_data)
			#partial switch n in node {
			case ^ast.Ts_Type_Reference:
				if n == nil || n.qualified != nil || n.type_arguments != nil {
					return .Continue
				}
				ispan := n.ident.span
				if !sp.is_valid(ispan) || ispan.start < s.span.start || ispan.end > s.span.end {
					return .Continue
				}
				for h in s.helpers {
					if h.orig_name == n.ident.name {
						if _, err := append(s.out, _Generic_Ref_Subst{span = ispan, helper_id = h.id}); err != nil {
							s.oom_hit = true
							return .Stop
						}
						break
					}
				}
			case ^ast.Ts_Interface_Heritage:
				if n == nil || n.type_arguments != nil {
					return .Continue
				}
				if id, ok := n.expression.(^ast.Ident_Ref); ok && id != nil {
					ispan := id.span
					if sp.is_valid(ispan) && ispan.start >= s.span.start && ispan.end <= s.span.end {
						for h in s.helpers {
							if h.orig_name == id.name {
								if _, err := append(s.out, _Generic_Ref_Subst{span = ispan, helper_id = h.id}); err != nil {
									s.oom_hit = true
									return .Stop
								}
								break
							}
						}
					}
				}
			}
			return .Continue
		},
	}
	ast.walk_stmt(root_stmt, &v, &wctx)
	if scan.oom_hit {
		e.oom_hit = true
		return
	}

	if len(substs) == 0 {
		_emit_verbatim_span(e, span)
		return
	}
	if len(substs) > 1 {
		slice.sort_by(substs[:], proc(a, b: _Generic_Ref_Subst) -> bool {
			return a.span.start < b.span.start
		})
	}

	cursor := span.start
	for sub in substs {
		if sub.span.start < cursor || sub.span.end > span.end {
			continue
		}
		if sub.span.start > cursor {
			_emit_verbatim_span(e, sp.from_bounds(cursor, sub.span.start))
		}
		gs := _cur_gen_pos(e)
		_emit_str(e, "__MimirGenericHelper")
		_emit_u32(e, sub.helper_id)
		_emit_byte(e, '<')
		_emit_generic_param_names(e, params)
		_emit_byte(e, '>')
		ge := _cur_gen_pos(e)
		_push_map_entry(e, gs, ge, sub.span.start, sub.span.end)
		cursor = sub.span.end
	}
	if cursor < span.end {
		_emit_verbatim_span(e, sp.from_bounds(cursor, span.end))
	}
}

@(private = "file")
_hoist_generic_props_decl :: proc(e: ^_Emitter, inst: ^svelte.Script_Block, meta: ^_Script_Meta) {
	// 1. Locate `$props()` explicit type reference name (e.g. `let { ... }: Props = $props()`
	//    or `let props = $props() as Props`).
	props_ref_name := ""
	for stmt in inst.parse.program.body {
		inner := stmt
		if exp, is_exp := stmt.(^ast.Export_Declaration); is_exp && exp != nil {
			inner = ast.decl_to_stmt(exp.declaration)
		}
		vd, is_vd := inner.(^ast.Variable_Declaration)
		if !is_vd || vd == nil {
			continue
		}
		for &decl in vd.declarations {
			if !_is_call_to_ident(decl.init, "$props") {
				continue
			}
			ta := decl.type_annotation
			if ta == nil {
				if as_e, is_as := ast.expr_without_parens(decl.init).(^ast.Ts_As_Expr); is_as && as_e != nil {
					ta = as_e.type_annotation
				}
			}
			if ta != nil {
				if tref, ok := ta.(^ast.Ts_Type_Reference); ok && tref != nil && tref.type_arguments == nil && tref.qualified == nil {
					props_ref_name = tref.ident.name
					break
				}
			}
		}
		if len(props_ref_name) > 0 {
			break
		}
	}
	if len(props_ref_name) == 0 {
		return
	}

	// 2. Find matching local non-generic `interface Props` or `type Props = ...` (including `export`ed).
	props_stmt: ast.Stmt
	props_iface: ^ast.Ts_Interface_Declaration
	props_alias: ^ast.Ts_Type_Alias_Declaration
	local_decls, ld_err := make([dynamic]_Local_Type_Decl, 0, 8, e.scratch_alloc)
	if ld_err != .None {
		e.oom_hit = true
		return
	}
	defer delete(local_decls)

	for stmt in inst.parse.program.body {
		iface, alias, dname := _unwrap_local_type_decl(stmt)
		if len(dname) == 0 {
			continue
		}
		if props_stmt == nil && dname == props_ref_name {
			if iface != nil && iface.type_parameters == nil && iface.body != nil {
				props_stmt = stmt
				props_iface = iface
				continue
			}
			if alias != nil && alias.type_parameters == nil && !sp.is_empty(ast.ts_type_span(alias.type_annotation)) {
				props_stmt = stmt
				props_alias = alias
				continue
			}
		}
		if _, aerr := append(&local_decls, _Local_Type_Decl{
			stmt  = stmt,
			iface = iface,
			alias = alias,
			name  = dname,
		}); aerr != nil {
			e.oom_hit = true
			return
		}
	}
	if props_stmt == nil {
		return
	}

	// 3. Always validate `Props` against script-local `typeof` references and collect transitively
	//    referenced local helper interfaces/type aliases so hoisting never produces out-of-scope TS2304.
	ref_scratch, rs_err := make([dynamic]string, 0, 16, e.scratch_alloc)
	if rs_err != .None {
		e.oom_hit = true
		return
	}
	defer delete(ref_scratch)

	typeof_scratch, ts_err := make([dynamic]string, 0, 4, e.scratch_alloc)
	if ts_err != .None {
		e.oom_hit = true
		return
	}
	defer delete(typeof_scratch)

	local_vals, lv_err := make(map[string]struct{}, 16, e.scratch_alloc)
	if lv_err != .None {
		e.oom_hit = true
		return
	}
	defer delete(local_vals)
	_collect_local_value_names(inst.parse.program, &local_vals)

	// Seed from `Props` AST and check whether `Props` directly references a script-local `typeof`.
	props_inner := ast.Stmt(props_iface) if props_iface != nil else ast.Stmt(props_alias)
	if _collect_type_decl_refs(props_inner, &ref_scratch, &typeof_scratch, e.scratch_alloc) {
		e.oom_hit = true
		return
	}
	for tname in typeof_scratch {
		if _, is_local := local_vals[tname]; is_local {
			meta.generic_props_hoist_aborted = true
			return
		}
	}

	if len(local_decls) > 0 {
		for rname in ref_scratch {
			for &ld in local_decls {
				if ld.name == rname {
					ld.needed = true
				}
			}
		}

		// Fixed-point transitive closure over local helper declarations.
		changed := true
		for changed {
			changed = false
			for &ld in local_decls {
				if !ld.needed {
					continue
				}
				clear(&ref_scratch)
				clear(&typeof_scratch)
				inner := ast.Stmt(ld.iface) if ld.iface != nil else ast.Stmt(ld.alias)
				if _collect_type_decl_refs(inner, &ref_scratch, &typeof_scratch, e.scratch_alloc) {
					e.oom_hit = true
					return
				}
				for rname in ref_scratch {
					for &other in local_decls {
						if other.name == rname && !other.needed {
							other.needed = true
							changed = true
						}
					}
				}
			}
		}

		// Classify each needed helper: `blocked` (local `typeof` or generic helper using outer component generics)
		// vs `uses_generics` (direct + transitive).
		for &ld in local_decls {
			if !ld.needed {
				continue
			}
			clear(&ref_scratch)
			clear(&typeof_scratch)
			inner := ast.Stmt(ld.iface) if ld.iface != nil else ast.Stmt(ld.alias)
			own_tparams := ld.iface.type_parameters if ld.iface != nil else ld.alias.type_parameters
			if _collect_type_decl_refs(inner, &ref_scratch, &typeof_scratch, e.scratch_alloc) {
				e.oom_hit = true
				return
			}
			for tname in typeof_scratch {
				if _, is_local := local_vals[tname]; is_local {
					ld.blocked = true
					break
				}
			}
			for rname in ref_scratch {
				if _tparams_contain(own_tparams, rname) {
					continue
				}
				if _tparams_contain(inst.generics, rname) {
					ld.uses_generics = true
					break
				}
			}
			if ld.uses_generics && own_tparams != nil {
				ld.blocked = true
			}
		}

		// Propagate `uses_generics` and `blocked` transitively across needed helpers.
		// If a generic helper (`own_tparams != nil`) transitively acquires `uses_generics`,
		// mark it `blocked` immediately inside this fixed-point loop so its dependents also become blocked.
		prop_changed := true
		for prop_changed {
			prop_changed = false
			for &ld in local_decls {
				if !ld.needed {
					continue
				}
				clear(&ref_scratch)
				clear(&typeof_scratch)
				inner := ast.Stmt(ld.iface) if ld.iface != nil else ast.Stmt(ld.alias)
				own_tparams := ld.iface.type_parameters if ld.iface != nil else ld.alias.type_parameters
				if _collect_type_decl_refs(inner, &ref_scratch, &typeof_scratch, e.scratch_alloc) {
					e.oom_hit = true
					return
				}
				for rname in ref_scratch {
					for &other in local_decls {
						if other.name != rname || !other.needed {
							continue
						}
						if other.blocked && !ld.blocked {
							ld.blocked = true
							prop_changed = true
						}
						if other.uses_generics && !ld.uses_generics {
							ld.uses_generics = true
							prop_changed = true
							if own_tparams != nil && !ld.blocked {
								ld.blocked = true
							}
						}
					}
				}
			}
		}

		// All-or-nothing hoisting: if ANY needed helper is un-hoistable, abort hoisting `Props`
		// and all helpers cleanly so no partial hoist can emit out-of-scope TS2304!
		for &ld in local_decls {
			if ld.needed && ld.blocked {
				meta.generic_props_hoist_aborted = true
				return
			}
		}

		// Assign helper IDs to generic-dependent non-generic helpers before emitting so mutual/forward refs work.
		next_hid := u32(0)
		for &ld in local_decls {
			if !ld.needed || !ld.uses_generics {
				continue
			}
			ld.has_helper_id = true
			ld.helper_id = next_hid
			next_hid += 1
			if _, aerr := append(meta.hoisted_helpers, _Hoisted_Generic_Helper{
				orig_name = ld.name,
				id        = ld.helper_id,
			}); aerr != nil {
				e.oom_hit = true
				return
			}
		}

		// Emit hoisted helper declarations in original order before `__MimirGenericProps`.
		for &ld in local_decls {
			if !ld.needed {
				continue
			}
			if !ld.uses_generics {
				// Self-contained helper: hoist inner declaration verbatim (stripping `export`).
				inner := ast.Stmt(ld.iface) if ld.iface != nil else ast.Stmt(ld.alias)
				_emit_stmt_verbatim(e, inner)
				if _, aerr := append(meta.hoisted_stmts, ld.stmt); aerr != nil {
					e.oom_hit = true
					return
				}
				continue
			}
			if ld.iface != nil && ld.iface.body != nil {
				_emit_str(e, "interface __MimirGenericHelper")
				_emit_u32(e, ld.helper_id)
				_emit_byte(e, '<')
				_emit_verbatim_span(e, inst.generics_span)
				_emit_byte(e, '>')
				if ld.iface.name.span.end < ld.iface.body.span.start {
					_emit_span_with_generic_helper_subst(
						e,
						ast.Stmt(ld.iface),
						sp.from_bounds(ld.iface.name.span.end, ld.iface.body.span.start),
						inst.generics.params,
						meta.hoisted_helpers^[:],
					)
				} else {
					_emit_byte(e, ' ')
				}
				_emit_span_with_generic_helper_subst(
					e,
					ast.Stmt(ld.iface),
					ld.iface.body.span,
					inst.generics.params,
					meta.hoisted_helpers^[:],
				)
				_emit_byte(e, '\n')
				if _, aerr := append(meta.hoisted_stmts, ld.stmt); aerr != nil {
					e.oom_hit = true
					return
				}
			} else if ld.alias != nil {
				rhs_span := ast.ts_type_span(ld.alias.type_annotation)
				if !sp.is_empty(rhs_span) {
					_emit_str(e, "type __MimirGenericHelper")
					_emit_u32(e, ld.helper_id)
					_emit_byte(e, '<')
					_emit_verbatim_span(e, inst.generics_span)
					_emit_str(e, "> = ")
					_emit_span_with_generic_helper_subst(
						e,
						ast.Stmt(ld.alias),
						rhs_span,
						inst.generics.params,
						meta.hoisted_helpers^[:],
					)
					_emit_str(e, ";\n")
					if _, aerr := append(meta.hoisted_stmts, ld.stmt); aerr != nil {
						e.oom_hit = true
						return
					}
				}
			}
		}
	}

	// 4. Emit hoisted `__MimirGenericProps<Generics>`.
	if props_iface != nil {
		_emit_str(e, "interface __MimirGenericProps<")
		_emit_verbatim_span(e, inst.generics_span)
		_emit_byte(e, '>')
		if props_iface.name.span.end < props_iface.body.span.start {
			_emit_span_with_generic_helper_subst(
				e,
				ast.Stmt(props_iface),
				sp.from_bounds(props_iface.name.span.end, props_iface.body.span.start),
				inst.generics.params,
				meta.hoisted_helpers^[:],
			)
		} else {
			_emit_byte(e, ' ')
		}
		_emit_span_with_generic_helper_subst(
			e,
			ast.Stmt(props_iface),
			props_iface.body.span,
			inst.generics.params,
			meta.hoisted_helpers^[:],
		)
		_emit_byte(e, '\n')
		meta.has_hoisted_generic_props = true
		meta.hoisted_props_name = props_ref_name
		if _, aerr := append(meta.hoisted_stmts, props_stmt); aerr != nil {
			e.oom_hit = true
		}
		return
	}

	if props_alias != nil {
		rhs_span := ast.ts_type_span(props_alias.type_annotation)
		_emit_str(e, "type __MimirGenericProps<")
		_emit_verbatim_span(e, inst.generics_span)
		_emit_str(e, "> = ")
		_emit_span_with_generic_helper_subst(
			e,
			ast.Stmt(props_alias),
			rhs_span,
			inst.generics.params,
			meta.hoisted_helpers^[:],
		)
		_emit_str(e, ";\n")
		meta.has_hoisted_generic_props = true
		meta.hoisted_props_name = props_ref_name
		if _, aerr := append(meta.hoisted_stmts, props_stmt); aerr != nil {
			e.oom_hit = true
		}
	}
}

@(private = "file")
_emit_generic_component_export :: proc(e: ^_Emitter, inst: ^svelte.Script_Block, meta: ^_Script_Meta) {
	params := inst.generics.params
	_emit_str(e, "declare const __mimir_component: {\n\t<")
	_emit_verbatim_span(e, inst.generics_span)
	_emit_str(e, ">(this: void, internals: any, props: ")
	if meta.has_hoisted_generic_props {
		_emit_str(e, "__MimirGenericProps<")
		_emit_generic_param_names(e, params)
		_emit_byte(e, '>')
	} else if meta.generic_props_hoist_aborted {
		_emit_str(e, "Record<string, any>")
	} else if !sp.is_empty(meta.props_type_span) {
		_emit_verbatim_span(e, meta.props_type_span)
	} else {
		_emit_props_type(e, meta)
	}
	if len(meta.exports^) == 0 {
		_emit_str(e, "): __MimirSvelteComponentExports;\n\telement?: typeof HTMLElement;\n\tz_$$bindings?: ")
	} else {
		_emit_str(e, "): __MimirSvelteComponentExports<any, ReturnType<typeof __mimir_render>>;\n\telement?: typeof HTMLElement;\n\tz_$$bindings?: ")
	}
	if len(meta.bindables^) == 0 {
		_emit_str(e, "never")
	} else {
		for b, idx in meta.bindables^ {
			if idx > 0 {
				_emit_str(e, " | ")
			}
			_emit_js_string_lit_mapped(e, b.name, b.span)
		}
	}
	_emit_str(e, ";\n\treadonly __checkBinding?: (name: ")
	if len(meta.bindables^) == 0 {
		_emit_str(e, "never")
	} else {
		for b, idx in meta.bindables^ {
			if idx > 0 {
				_emit_str(e, " | ")
			}
			_emit_js_string_lit_mapped(e, b.name, b.span)
		}
	}
	_emit_str(e, ") => void;\n};\nexport default __mimir_component;\n")
}

// =============================================================================
// `$store` Auto-Subscriptions
// =============================================================================

@(private = "file")
_Pending_Store_Sub :: struct {
	sub:     svelte.Store_Sub,
	emitted: bool,
}

@(private = "file")
_collect_unique_store_subscriptions :: proc(
	e: ^_Emitter,
	subs: []svelte.Store_Sub,
	out: ^[dynamic]_Pending_Store_Sub,
) {
	for sub in subs {
		if e.oom_hit {
			return
		}
		name := sub.store_name
		if len(name) == 0 || _is_rune_bare_name(name) || !_is_valid_js_ident(name) {
			continue
		}
		dup := false
		for prev in out^ {
			if prev.sub.store_name == name {
				dup = true
				break
			}
		}
		if dup {
			continue
		}
		if _, err := append(out, _Pending_Store_Sub{sub = sub}); err != nil {
			e.oom_hit = true
			return
		}
	}
}

@(private = "file")
_emit_single_store_subscription :: proc(e: ^_Emitter, sub: svelte.Store_Sub) {
	if e.oom_hit {
		return
	}
	name := sub.store_name
	_emit_str(e, "let $")
	_emit_str(e, name)
	_emit_str(e, " = __mimir_svelte_store_get(")
	_emit_mapped_str(e, name, sub.span)
	_emit_str(e, ");\n")
}

@(private = "file")
_collect_stmt_declared_names :: proc(stmt: ast.Stmt, out: ^map[string]struct{}) {
	if stmt == nil || out == nil {
		return
	}
	#partial switch s in stmt {
	case ^ast.Variable_Declaration:
		if s != nil {
			for &d in s.declarations {
				_collect_binding_names(d.binding, out)
			}
		}
	case ^ast.Function_Node:
		if s != nil && s.name != nil && len(s.name.name) > 0 {
			out^[s.name.name] = {}
		}
	case ^ast.Class_Node:
		if s != nil && s.name != nil && len(s.name.name) > 0 {
			out^[s.name.name] = {}
		}
	case ^ast.Export_Declaration:
		if s != nil && s.declaration != nil {
			#partial switch d in s.declaration {
			case ^ast.Variable_Declaration:
				if d != nil {
					for &vd in d.declarations {
						_collect_binding_names(vd.binding, out)
					}
				}
			case ^ast.Function_Node:
				if d != nil && d.name != nil && len(d.name.name) > 0 {
					out^[d.name.name] = {}
				}
			case ^ast.Class_Node:
				if d != nil && d.name != nil && len(d.name.name) > 0 {
					out^[d.name.name] = {}
				}
			}
		}
	}
}

// =============================================================================
// Async Detection for Template Expressions & `{#await}`
// =============================================================================

@(private = "file", require_results)
_nodes_need_async :: proc(nodes: []svelte.Node, skip_top_snippets := false, depth: u32 = 0) -> bool {
	if depth > _MAX_LOWER_DEPTH {
		return false
	}
	for node in nodes {
		#partial switch n in node {
		case ^svelte.Await_Block:
			if n != nil {
				return true
			}
		case ^svelte.Snippet_Block:
			// Snippets handle their own async wrapper internally so their outer return type stays synchronous.
			_ = skip_top_snippets
			continue
		case ^svelte.Expression_Tag:
			if n != nil && _expr_contains_await(n.expr) {
				return true
			}
		case ^svelte.Html_Tag:
			if n != nil && _expr_contains_await(n.expr) {
				return true
			}
		case ^svelte.Render_Tag:
			if n != nil && _expr_contains_await(n.expr) {
				return true
			}
		case ^svelte.Const_Tag:
			if n != nil && n.decl != nil {
				for &d in n.decl.declarations {
					if _expr_contains_await(d.init) {
						return true
					}
				}
			}
		case ^svelte.Let_Tag:
			if n != nil && n.decl != nil {
				for &d in n.decl.declarations {
					if _expr_contains_await(d.init) {
						return true
					}
				}
			}
		case ^svelte.If_Block:
			if n != nil {
				if _expr_contains_await(n.test) ||
				   _nodes_need_async(n.consequent, false, depth + 1) ||
				   _nodes_need_async(n.alternate, false, depth + 1) {
					return true
				}
			}
		case ^svelte.Each_Block:
			if n != nil {
				if _expr_contains_await(n.expr) ||
				   _expr_contains_await(n.key_expr) ||
				   _nodes_need_async(n.body, false, depth + 1) ||
				   _nodes_need_async(n.fallback, false, depth + 1) {
					return true
				}
			}
		case ^svelte.Key_Block:
			if n != nil {
				if _expr_contains_await(n.expr) || _nodes_need_async(n.body, false, depth + 1) {
					return true
				}
			}
		case ^svelte.Element:
			if n != nil {
				if _attrs_need_async(n.attrs) || _nodes_need_async(n.children, false, depth + 1) {
					return true
				}
			}
		case ^svelte.Component:
			if n != nil {
				if _attrs_need_async(n.attrs) || _nodes_need_async(n.children, false, depth + 1) {
					return true
				}
			}
		case ^svelte.Svelte_Element:
			if n != nil {
				if _expr_contains_await(n.tag_expr) ||
				   _attrs_need_async(n.attrs) ||
				   _nodes_need_async(n.children, false, depth + 1) {
					return true
				}
			}
		case ^svelte.Slot_Element:
			if n != nil {
				if _attrs_need_async(n.attrs) || _nodes_need_async(n.children, false, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_attrs_need_async :: proc(attrs: []svelte.Attr_Item) -> bool {
	for item in attrs {
		switch a in item {
		case ^svelte.Attribute:
			if a != nil {
				for part in a.parts {
					if et, ok := part.(^svelte.Expression_Tag); ok && et != nil && _expr_contains_await(et.expr) {
						return true
					}
				}
			}
		case ^svelte.Directive:
			if a != nil {
				if _expr_contains_await(a.expr) {
					return true
				}
				for part in a.parts {
					if et, ok := part.(^svelte.Expression_Tag); ok && et != nil && _expr_contains_await(et.expr) {
						return true
					}
				}
			}
		case ^svelte.Spread_Attr:
			if a != nil && _expr_contains_await(a.expr) {
				return true
			}
		case ^svelte.Attach_Tag:
			if a != nil && _expr_contains_await(a.expr) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_expr_contains_await :: proc(expr: ast.Expr, depth: u32 = 0) -> bool {
	if expr == nil || depth > 128 {
		return false
	}
	#partial switch x in expr {
	case ^ast.Await_Expr:
		return x != nil
	case ^ast.Arrow_Function_Expr, ^ast.Function_Node, ^ast.Class_Node:
		// Do not cross function/class boundaries.
		return false
	case ^ast.Paren_Expr:
		return x != nil && _expr_contains_await(x.expression, depth + 1)
	case ^ast.Unary_Expr:
		return x != nil && _expr_contains_await(x.argument, depth + 1)
	case ^ast.Binary_Expr:
		return x != nil && (_expr_contains_await(x.left, depth + 1) || _expr_contains_await(x.right, depth + 1))
	case ^ast.Logical_Expr:
		return x != nil && (_expr_contains_await(x.left, depth + 1) || _expr_contains_await(x.right, depth + 1))
	case ^ast.Conditional_Expr:
		return x != nil && (_expr_contains_await(x.test, depth + 1) || _expr_contains_await(x.consequent, depth + 1) || _expr_contains_await(x.alternate, depth + 1))
	case ^ast.Call_Expr:
		if x == nil {
			return false
		}
		if _expr_contains_await(x.callee, depth + 1) {
			return true
		}
		for arg in x.arguments {
			if a, is_spread := arg.(^ast.Spread_Element); is_spread {
				if a != nil && _expr_contains_await(a.argument, depth + 1) {
					return true
				}
			} else if a, is_expr := ast.argument_as_expr(arg); is_expr {
				if _expr_contains_await(a, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Static_Member_Expr:
		return x != nil && _expr_contains_await(x.object, depth + 1)
	case ^ast.Computed_Member_Expr:
		return x != nil && (_expr_contains_await(x.object, depth + 1) || _expr_contains_await(x.expression, depth + 1))
	case ^ast.Chain_Expr:
		if x == nil {
			return false
		}
		switch ce in x.expression {
		case ^ast.Call_Expr:
			return _expr_contains_await(ce, depth + 1)
		case ^ast.Static_Member_Expr:
			return _expr_contains_await(ce, depth + 1)
		case ^ast.Computed_Member_Expr:
			return _expr_contains_await(ce, depth + 1)
		case ^ast.Ts_Non_Null_Expr:
			return ce != nil && _expr_contains_await(ce.expression, depth + 1)
		case ^ast.Private_Field_Expr:
			return ce != nil && _expr_contains_await(ce.object, depth + 1)
		}
	case ^ast.Array_Expr:
		if x != nil {
			for el in x.elements {
				if v, is_spread := el.(^ast.Spread_Element); is_spread {
					if v != nil && _expr_contains_await(v.argument, depth + 1) {
						return true
					}
				} else if v, is_expr := ast.array_elem_as_expr(el); is_expr {
					if _expr_contains_await(v, depth + 1) {
						return true
					}
				}
			}
		}
	case ^ast.Object_Expr:
		if x != nil {
			for prop in x.properties {
				switch p in prop {
				case ^ast.Object_Property:
					if p != nil && _expr_contains_await(p.value, depth + 1) {
						return true
					}
				case ^ast.Object_Method_Property:
				case ^ast.Spread_Element:
					if p != nil && _expr_contains_await(p.argument, depth + 1) {
						return true
					}
				}
			}
		}
	case ^ast.Template_Literal:
		if x != nil {
			for sub in x.expressions {
				if _expr_contains_await(sub, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Sequence_Expr:
		if x != nil {
			for sub in x.expressions {
				if _expr_contains_await(sub, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_As_Expr:
		return x != nil && _expr_contains_await(x.expression, depth + 1)
	case ^ast.Ts_Satisfies_Expr:
		return x != nil && _expr_contains_await(x.expression, depth + 1)
	case ^ast.Ts_Non_Null_Expr:
		return x != nil && _expr_contains_await(x.expression, depth + 1)
	case ^ast.Assignment_Expr:
		return x != nil && _expr_contains_await(x.right, depth + 1)
	}
	return false
}

// =============================================================================
// Template Fragment & Node Lowering
// =============================================================================

@(private = "file")
_lower_fragment :: proc(e: ^_Emitter, nodes: []svelte.Node, depth: u32) {
	if e.oom_hit || len(nodes) == 0 || depth > _MAX_LOWER_DEPTH {
		return
	}
	// Hoist sibling `{#snippet}` declarations within this block scope.
	for node in nodes {
		if sn, ok := node.(^svelte.Snippet_Block); ok && sn != nil {
			_lower_snippet_decl(e, sn, depth)
		}
	}
	for node in nodes {
		if e.oom_hit {
			return
		}
		if _, is_sn := node.(^svelte.Snippet_Block); is_sn {
			continue
		}
		_lower_node(e, node, depth)
	}
}

@(private = "file")
_lower_node :: proc(e: ^_Emitter, node: svelte.Node, depth: u32) {
	if node == nil || e.oom_hit || depth > _MAX_LOWER_DEPTH {
		return
	}

	#partial switch n in node {
	case ^svelte.Text, ^svelte.Comment, ^svelte.Bogus, ^svelte.Script_Block, ^svelte.Style_Block, ^svelte.Document:
		// Non-code markup or already handled top-level blocks.

	case ^svelte.Expression_Tag:
		if n != nil && !sp.is_empty(n.expr_span) {
			_emit_str(e, "void (")
			_emit_verbatim_span(e, n.expr_span)
			_emit_str(e, ");\n")
		}

	case ^svelte.Html_Tag:
		if n != nil && !sp.is_empty(n.expr_span) {
			_emit_str(e, "void (")
			_emit_verbatim_span(e, n.expr_span)
			_emit_str(e, ");\n")
		}

	case ^svelte.Debug_Tag:
		if n != nil && len(n.identifiers) > 0 {
			_emit_str(e, "void (")
			first := true
			for id in n.identifiers {
				if sp.is_empty(id.span) {
					continue
				}
				if !first {
					_emit_str(e, ", ")
				}
				first = false
				_emit_verbatim_span(e, id.span)
			}
			if first {
				_emit_str(e, "0")
			}
			_emit_str(e, ");\n")
		}

	case ^svelte.Const_Tag:
		if n != nil && !sp.is_empty(n.decl_span) {
			if n.is_legacy_at_const {
				// `decl_span` in `{@const a = 1}` covers `a = 1` without `const`.
				_emit_str(e, "const ")
				_emit_verbatim_span(e, n.decl_span)
				_emit_str(e, ";\n")
			} else {
				// Svelte 5.56 `{const b = 2}` already includes `const`.
				_emit_verbatim_span(e, n.decl_span)
				_emit_str(e, ";\n")
			}
		}

	case ^svelte.Let_Tag:
		if n != nil && !sp.is_empty(n.decl_span) {
			_emit_verbatim_span(e, n.decl_span)
			_emit_str(e, ";\n")
		}

	case ^svelte.Render_Tag:
		if n != nil && !sp.is_empty(n.expr_span) {
			_emit_str(e, "__mimir_svelte_ensure_snippet(")
			_emit_verbatim_span(e, n.expr_span)
			_emit_str(e, ");\n")
		}

	case ^svelte.Attach_Tag:
		if n != nil && !sp.is_empty(n.expr_span) {
			_emit_str(e, "void (")
			_emit_verbatim_span(e, n.expr_span)
			_emit_str(e, ");\n")
		}

	case ^svelte.If_Block:
		if n != nil {
			_lower_if_block(e, n, depth)
		}

	case ^svelte.Each_Block:
		if n != nil {
			_lower_each_block(e, n, depth)
		}

	case ^svelte.Await_Block:
		if n != nil {
			_lower_await_block(e, n, depth)
		}

	case ^svelte.Key_Block:
		if n != nil {
			_emit_str(e, "{\n")
			if !sp.is_empty(n.expr_span) {
				_emit_str(e, "void (")
				_emit_verbatim_span(e, n.expr_span)
				_emit_str(e, ");\n")
			}
			_lower_fragment(e, n.body, depth + 1)
			_emit_str(e, "}\n")
		}

	case ^svelte.Snippet_Block:
		if n != nil {
			_lower_snippet_decl(e, n, depth)
		}

	case ^svelte.Component:
		if n != nil {
			_lower_component(e, n.open_name_span, n.attrs, n.children, skip_this_attr = false, depth = depth)
		}

	case ^svelte.Element:
		if n != nil {
			// Store-backed dynamic component `<$StoreComp />` (parsed as Element when no `.` in tag name).
			if len(n.tag_name) >= 2 && n.tag_name[0] == '$' && n.tag_name[1] != '$' {
				_lower_component(e, n.open_name_span, n.attrs, n.children, skip_this_attr = false, depth = depth)
			} else {
				el_tag := n.tag_name if (n.namespace == .Svg || !_is_standard_html_element_tag(n.tag_name)) else n.lower_tag_name
				_lower_element(e, el_tag, n.open_name_span, n.attrs, n.children, is_boundary = false, skip_this_attr = false, depth = depth)
			}
		}

	case ^svelte.Svelte_Element:
		if n != nil {
			_lower_svelte_element(e, n, depth)
		}

	case ^svelte.Slot_Element:
		if n != nil {
			_emit_str(e, "{\n")
			for item in n.attrs {
				if attr, ok := item.(^svelte.Attribute); ok && attr != nil && attr.has_value {
					_emit_str(e, "void (")
					_emit_attr_value(e, attr)
					_emit_str(e, ");\n")
				}
			}
			_lower_fragment(e, n.children, depth + 1)
			_emit_str(e, "}\n")
		}
	}
}

@(private = "file")
_lower_if_block :: proc(e: ^_Emitter, n: ^svelte.If_Block, depth: u32) {
	_emit_str(e, "if (")
	if !sp.is_empty(n.test_span) {
		_emit_verbatim_span(e, n.test_span)
	} else {
		_emit_str(e, "true")
	}
	_emit_str(e, ") {\n")
	_lower_fragment(e, n.consequent, depth + 1)
	_emit_byte(e, '}')

	if len(n.alternate) == 1 {
		if next_if, ok := n.alternate[0].(^svelte.If_Block); ok && next_if != nil && next_if.is_else_if {
			_emit_str(e, " else ")
			_lower_if_block(e, next_if, depth + 1)
			return
		}
	}

	if n.has_else || len(n.alternate) > 0 {
		_emit_str(e, " else {\n")
		_lower_fragment(e, n.alternate, depth + 1)
		_emit_str(e, "}\n")
	} else {
		_emit_byte(e, '\n')
	}
}

@(private = "file")
_lower_each_block :: proc(e: ^_Emitter, n: ^svelte.Each_Block, depth: u32) {
	id := _next_tmp(e)
	_emit_str(e, "{\nconst __mimir_e")
	_emit_u32(e, id)
	_emit_str(e, " = __mimir_svelte_ensure_array(")
	if !sp.is_empty(n.expr_span) {
		_emit_verbatim_span(e, n.expr_span)
	} else {
		_emit_str(e, "[]")
	}
	_emit_str(e, ");\n")

	if n.has_binding && !sp.is_empty(n.binding_span) {
		// TS forbids type annotations directly on `for-of` loop variables (`for (const x: T of arr)`).
		if n.binding_type != nil {
			_emit_str(e, "for (const __mimir_it")
			_emit_u32(e, id)
			_emit_str(e, " of __mimir_e")
			_emit_u32(e, id)
			_emit_str(e, ") {\nconst ")
			_emit_verbatim_span(e, n.binding_span)
			_emit_str(e, " = __mimir_it")
			_emit_u32(e, id)
			_emit_str(e, ";\n")
		} else {
			_emit_str(e, "for (const ")
			_emit_verbatim_span(e, n.binding_span)
			_emit_str(e, " of __mimir_e")
			_emit_u32(e, id)
			_emit_str(e, ") {\n")
		}
	} else {
		// Svelte 5 count-only `{#each { length: N }}` without `as` binding.
		_emit_str(e, "for (const __mimir_it")
		_emit_u32(e, id)
		_emit_str(e, " of __mimir_e")
		_emit_u32(e, id)
		_emit_str(e, ") {\nvoid __mimir_it")
		_emit_u32(e, id)
		_emit_str(e, ";\n")
	}

	if n.has_index && !sp.is_empty(n.index_span) {
		_emit_str(e, "const ")
		_emit_verbatim_span(e, n.index_span)
		_emit_str(e, ": number = 0;\n")
	}

	if n.has_key && !sp.is_empty(n.key_span) {
		txt, ok := _slice_raw(e, n.key_span)
		if ok && len(txt) > 0 && txt[0] == '(' {
			_emit_str(e, "void ")
			_emit_verbatim_span(e, n.key_span)
			_emit_str(e, ";\n")
		} else {
			_emit_str(e, "void (")
			_emit_verbatim_span(e, n.key_span)
			_emit_str(e, ");\n")
		}
	}

	_lower_fragment(e, n.body, depth + 1)
	_emit_str(e, "}\n")

	if n.has_fallback && len(n.fallback) > 0 {
		_emit_str(e, "{\n")
		_lower_fragment(e, n.fallback, depth + 1)
		_emit_str(e, "}\n")
	}
	_emit_str(e, "}\n")
}

@(private = "file")
_lower_await_block :: proc(e: ^_Emitter, n: ^svelte.Await_Block, depth: u32) {
	id := _next_tmp(e)
	if n.has_pending && len(n.pending) > 0 {
		_emit_str(e, "{\n")
		_lower_fragment(e, n.pending, depth + 1)
		_emit_str(e, "}\n")
	}

	_emit_str(e, "try {\nconst __mimir_aw")
	_emit_u32(e, id)
	_emit_str(e, " = await (")
	if !sp.is_empty(n.expr_span) {
		_emit_verbatim_span(e, n.expr_span)
	} else {
		_emit_str(e, "undefined")
	}
	_emit_str(e, ");\n")

	if n.has_then {
		_emit_str(e, "{\n")
		if !sp.is_empty(n.value_span) {
			_emit_str(e, "const ")
			_emit_verbatim_span(e, n.value_span)
			_emit_str(e, " = __mimir_aw")
			_emit_u32(e, id)
			_emit_str(e, ";\n")
		} else {
			_emit_str(e, "void __mimir_aw")
			_emit_u32(e, id)
			_emit_str(e, ";\n")
		}
		_lower_fragment(e, n.then_body, depth + 1)
		_emit_str(e, "}\n")
	} else {
		_emit_str(e, "void __mimir_aw")
		_emit_u32(e, id)
		_emit_str(e, ";\n")
	}

	if n.has_catch {
		_emit_str(e, "} catch (__mimir_err")
		_emit_u32(e, id)
		_emit_str(e, ") {\n")
		if !sp.is_empty(n.error_span) {
			_emit_str(e, "const ")
			_emit_verbatim_span(e, n.error_span)
			_emit_str(e, " = __mimir_err")
			_emit_u32(e, id)
			_emit_str(e, " as unknown;\n")
		} else {
			_emit_str(e, "void __mimir_err")
			_emit_u32(e, id)
			_emit_str(e, ";\n")
		}
		_lower_fragment(e, n.catch_body, depth + 1)
		_emit_str(e, "}\n")
	} else {
		_emit_str(e, "} catch (__mimir_err")
		_emit_u32(e, id)
		_emit_str(e, ") {\nvoid __mimir_err")
		_emit_u32(e, id)
		_emit_str(e, ";\n}\n")
	}
}

@(private = "file")
_lower_snippet_decl :: proc(e: ^_Emitter, sn: ^svelte.Snippet_Block, depth: u32 = 0) {
	if sn == nil || sp.is_empty(sn.name_span) || e.oom_hit {
		return
	}
	_emit_str(e, "const ")
	_emit_verbatim_span(e, sn.name_span)
	_emit_str(e, " = ")
	_emit_snippet_arrow(e, sn, depth, annotate_return = true)
	_emit_str(e, ";\n")
}

@(private = "file")
_emit_snippet_arrow :: proc(e: ^_Emitter, sn: ^svelte.Snippet_Block, depth: u32, annotate_return: bool = false) {
	if sn.type_params != nil && !sp.is_empty(sn.type_params.span) {
		_emit_verbatim_span(e, sn.type_params.span)
	}
	if sn.params != nil && !sp.is_empty(sn.params.span) {
		_emit_verbatim_span(e, sn.params.span)
	} else {
		_emit_str(e, "()")
	}
	if annotate_return {
		_emit_str(e, ": __MimirSvelteSnippetReturn => {\n")
	} else {
		_emit_str(e, " => {\n")
	}

	if _nodes_need_async(sn.body, false, depth + 1) {
		sid := _next_tmp(e)
		_emit_str(e, "const __mimir_stpl")
		_emit_u32(e, sid)
		_emit_str(e, " = async () => {\n")
		_lower_fragment(e, sn.body, depth + 1)
		_emit_str(e, "};\nvoid __mimir_stpl")
		_emit_u32(e, sid)
		_emit_str(e, ";\n")
	} else {
		_lower_fragment(e, sn.body, depth + 1)
	}
	_emit_str(e, "return __mimir_svelte_any();\n}")
}

// =============================================================================
// Component, Element & `<svelte:*>` Lowering
// =============================================================================

@(private = "file", require_results)
_is_whitespace_only :: proc "contextless" (s: string) -> bool {
	for i := 0; i < len(s); i += 1 {
		switch s[i] {
		case ' ', '\t', '\n', '\r', '\f':
		case:
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_has_meaningful_non_snippet_children :: proc(children: []svelte.Node) -> bool {
	for ch in children {
		#partial switch n in ch {
		case ^svelte.Snippet_Block, ^svelte.Comment:
			continue
		case ^svelte.Text:
			if n != nil && !_is_whitespace_only(n.raw) {
				return true
			}
		case:
			if ch != nil {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_has_explicit_prop :: proc(attrs: []svelte.Attr_Item, children: []svelte.Node, target: string) -> bool {
	for item in attrs {
		#partial switch a in item {
		case ^svelte.Attribute:
			if a != nil && a.name == target {
				return true
			}
		case ^svelte.Directive:
			if a != nil && a.kind == .Bind && a.name == target {
				return true
			}
		}
	}
	for ch in children {
		if sn, ok := ch.(^svelte.Snippet_Block); ok && sn != nil && sn.name == target {
			return true
		}
	}
	return false
}

@(private = "file")
_lower_component :: proc(
	e: ^_Emitter,
	comp_expr_span: sp.Span,
	attrs: []svelte.Attr_Item,
	children: []svelte.Node,
	skip_this_attr: bool,
	depth: u32,
) {
	cid := _next_tmp(e)
	_emit_str(e, "{\nconst __mimir_c")
	_emit_u32(e, cid)
	_emit_str(e, " = ")
	if !sp.is_empty(comp_expr_span) {
		_emit_verbatim_span(e, comp_expr_span)
	} else {
		_emit_str(e, "__mimir_svelte_any")
	}
	_emit_str(e, "(__mimir_svelte_internals, ")
	props_gen_start := _cur_gen_pos(e)
	entries_before := len(e.entries)
	_emit_byte(e, '{')

	first_prop := true
	for item in attrs {
		switch a in item {
		case ^svelte.Attribute:
			if a == nil || (skip_this_attr && a.name == "this") || (a.is_shorthand && len(a.name) == 0) {
				continue
			}
			if !first_prop {
				_emit_str(e, ", ")
			}
			first_prop = false
			_emit_attr_prop_entry(e, a)

		case ^svelte.Spread_Attr:
			if a == nil || sp.is_empty(a.expr_span) {
				continue
			}
			if !first_prop {
				_emit_str(e, ", ")
			}
			first_prop = false
			_emit_str(e, "...")
			_emit_verbatim_span(e, a.expr_span)

		case ^svelte.Directive:
			if a == nil || a.kind != .Bind || a.name == "this" || len(a.name) == 0 {
				continue
			}
			if !first_prop {
				_emit_str(e, ", ")
			}
			first_prop = false
			_emit_prop_key(e, a.name, a.name_span)
			_emit_str(e, ": ")
			_emit_bind_value_expr(e, a)

		case ^svelte.Attach_Tag:
			// Checked post-call.
		}
	}

	// Direct `{#snippet ...}` children become component props.
	for ch in children {
		sn, ok := ch.(^svelte.Snippet_Block)
		if !ok || sn == nil || sp.is_empty(sn.name_span) {
			continue
		}
		if !first_prop {
			_emit_str(e, ", ")
		}
		first_prop = false
		_emit_verbatim_span(e, sn.name_span)
		_emit_str(e, ": ")
		_emit_snippet_arrow(e, sn, depth + 1)
	}

	// Implicit `children` snippet prop when non-snippet markup exists and no explicit `children` was passed.
	if _has_meaningful_non_snippet_children(children) && !_has_explicit_prop(attrs, children, "children") {
		if !first_prop {
			_emit_str(e, ", ")
		}
		first_prop = false
		_emit_str(e, "children: () => __mimir_svelte_any()")
	}

	_emit_byte(e, '}')
	if len(e.entries) == entries_before && !sp.is_empty(comp_expr_span) {
		_push_map_entry(e, props_gen_start, _cur_gen_pos(e), comp_expr_span.start, comp_expr_span.end)
	}
	_emit_str(e, ");\nvoid __mimir_c")
	_emit_u32(e, cid)
	_emit_str(e, ";\n")

	// Post-call directive checks (`bind:this`, `bind:*`, `on:*`, `let:*`, `{@attach}`).
	for item in attrs {
		#partial switch a in item {
		case ^svelte.Directive:
			if a == nil {
				continue
			}
			#partial switch a.kind {
			case .Bind:
				if a.name == "this" {
					_emit_str(e, "() => { ")
					if _emit_bind_target(e, a) {
						_emit_str(e, " = __mimir_c")
						_emit_u32(e, cid)
						_emit_str(e, "; };\n")
					} else {
						_emit_str(e, "};\n")
					}
				} else if len(a.name) > 0 {
					if !sp.is_empty(comp_expr_span) {
						_emit_str(e, "__mimir_svelte_check_binding(")
						_emit_verbatim_span(e, comp_expr_span)
						_emit_str(e, ", ")
						_emit_js_string_lit_mapped(e, a.name, a.span)
						_emit_str(e, ");\n")
					}
					if !_is_get_set_bind(a) {
						_emit_ignored_bind_widening(e, a)
					}
				}
			case .On:
				if a.has_value && !sp.is_empty(a.expr_span) {
					_emit_str(e, "void (")
					_emit_verbatim_span(e, a.expr_span)
					_emit_str(e, ");\n")
				}
			case .Let:
				_emit_let_directive(e, a)
			}

		case ^svelte.Attach_Tag:
			if a != nil && !sp.is_empty(a.expr_span) {
				_emit_str(e, "void (")
				_emit_verbatim_span(e, a.expr_span)
				_emit_str(e, ");\n")
			}
		}
	}

	// Lower non-snippet children inside the component block so expressions in default children are checked.
	for ch in children {
		if _, is_sn := ch.(^svelte.Snippet_Block); is_sn {
			continue
		}
		_lower_node(e, ch, depth + 1)
	}
	_emit_str(e, "}\n")
}

@(private = "file", require_results)
_is_custom_element_tag :: proc "contextless" (tag: string) -> bool {
	for i := 0; i < len(tag); i += 1 {
		if tag[i] == '-' {
			return true
		}
	}
	return false
}

// Validate `bind:<prop>` on native HTML/SVG/MathML/`<svelte:window>`/`<svelte:document>` elements
// against Svelte 5's real set of valid DOM bindings (never called for custom components).
@(private = "file", require_results)
_is_valid_dom_bind_for_tag :: proc "contextless" (tag_name: string, bind_name: string) -> bool {
	if len(bind_name) == 0 {
		return true
	}
	if bind_name == "this" || bind_name == "focused" {
		return true
	}
	switch tag_name {
	case "svelte:window":
		switch bind_name {
		case "innerWidth", "innerHeight", "outerWidth", "outerHeight",
		     "scrollX", "scrollY", "online", "devicePixelRatio":
			return true
		}
		return false
	case "svelte:document":
		switch bind_name {
		case "activeElement", "fullscreenElement", "pointerLockElement", "visibilityState":
			return true
		}
		return false
	}
	switch bind_name {
	case "value", "checked", "group", "files", "indeterminate", "open",
	     "innerHTML", "innerText", "textContent",
	     "clientWidth", "clientHeight", "offsetWidth", "offsetHeight",
	     "contentRect", "contentBoxSize", "borderBoxSize", "devicePixelContentBoxSize",
	     "naturalWidth", "naturalHeight",
	     "currentTime", "duration", "paused", "buffered", "seekable", "played",
	     "volume", "muted", "playbackRate", "seeking", "ended", "readyState",
	     "videoWidth", "videoHeight":
		return true
	}
	return false
}

@(private = "file", require_results)
_is_el_attr_checked_bind :: proc "contextless" (name: string) -> bool {
	switch name {
	case "value", "checked", "files", "indeterminate", "open",
	     "paused", "muted", "volume", "currentTime", "playbackRate",
	     "innerWidth", "innerHeight", "outerWidth", "outerHeight",
	     "scrollX", "scrollY", "online", "devicePixelRatio":
		return true
	}
	return false
}

@(private = "file", require_results)
_is_html_passthrough_attr :: proc "contextless" (lower_name: string) -> bool {
	if len(lower_name) >= 5 && lower_name[:5] == "data-" {
		return true
	}
	if len(lower_name) >= 2 && lower_name[:2] == "--" {
		return true
	}
	return false
}

@(private = "file")
_lower_element :: proc(
	e: ^_Emitter,
	tag_name: string,
	tag_span: sp.Span,
	attrs: []svelte.Attr_Item,
	children: []svelte.Node,
	is_boundary: bool,
	skip_this_attr: bool,
	depth: u32,
) {
	eid := _next_tmp(e)
	_emit_str(e, "{\nconst __mimir_e")
	_emit_u32(e, eid)
	_emit_str(e, " = __mimir_svelte_el(")
	_emit_js_string_lit_mapped(e, tag_name, tag_span)
	_emit_str(e, ", {")

	is_standard_html := _is_standard_html_element_tag(tag_name)
	first_attr := true
	for item in attrs {
		switch a in item {
		case ^svelte.Attribute:
			if a == nil || (skip_this_attr && a.name == "this") || (a.is_shorthand && len(a.name) == 0) {
				continue
			}
			if _is_html_passthrough_attr(a.lower_name) {
				// `data-*` and CSS custom properties `--*` are checked post-call so they do not
				// force known HTML elements onto the loose string-tag fallback overload.
				continue
			}
			if !first_attr {
				_emit_str(e, ", ")
			}
			first_attr = false
			if is_standard_html {
				_emit_html_attr_prop_entry(e, a)
			} else {
				_emit_attr_prop_entry(e, a)
			}

		case ^svelte.Spread_Attr:
			if a == nil || sp.is_empty(a.expr_span) {
				continue
			}
			if !first_attr {
				_emit_str(e, ", ")
			}
			first_attr = false
			_emit_str(e, "...")
			_emit_verbatim_span(e, a.expr_span)

		case ^svelte.Directive:
			if a != nil && a.kind == .Bind && _is_el_attr_checked_bind(a.name) {
				if !first_attr {
					_emit_str(e, ", ")
				}
				first_attr = false
				_emit_prop_key(e, a.name, a.name_span)
				_emit_str(e, ": ")
				_emit_bind_value_expr(e, a)
			}

		case ^svelte.Attach_Tag:
			// Checked via `__mimir_svelte_attach` right after element construction.
		}
	}

	// For `<svelte:boundary>`, direct `{#snippet failed}` / `{#snippet pending}` map onto boundary attrs.
	if is_boundary {
		for ch in children {
			sn, ok := ch.(^svelte.Snippet_Block)
			if !ok || sn == nil || (sn.name != "failed" && sn.name != "pending") {
				continue
			}
			if !first_attr {
				_emit_str(e, ", ")
			}
			first_attr = false
			_emit_verbatim_span(e, sn.name_span)
			_emit_str(e, ": ")
			_emit_snippet_arrow(e, sn, depth + 1)
		}
	}

	_emit_str(e, "});\nvoid __mimir_e")
	_emit_u32(e, eid)
	_emit_str(e, ";\n")

	// Post-call directive & attachment checks.
	for item in attrs {
		#partial switch a in item {
		case ^svelte.Attribute:
			if a != nil && _is_html_passthrough_attr(a.lower_name) && a.has_value {
				_emit_str(e, "void (")
				_emit_attr_value(e, a)
				_emit_str(e, ");\n")
			}

		case ^svelte.Directive:
			if a == nil {
				continue
			}
			switch a.kind {
			case .Class:
				if a.has_value && !sp.is_empty(a.expr_span) {
					_emit_str(e, "void (")
					_emit_verbatim_span(e, a.expr_span)
					_emit_str(e, ");\n")
				} else if a.is_shorthand && _is_valid_js_ident(a.name) {
					_emit_str(e, "void (")
					_emit_mapped_str(e, a.name, a.name_span)
					_emit_str(e, ");\n")
				}

			case .Style:
				if len(a.parts) > 0 {
					_emit_str(e, "__mimir_svelte_style_val(")
					_emit_parts_value(e, a.parts, .Double, a.expr_span)
					_emit_str(e, ");\n")
				} else if a.has_value && !sp.is_empty(a.expr_span) {
					_emit_str(e, "__mimir_svelte_style_val(")
					_emit_verbatim_span(e, a.expr_span)
					_emit_str(e, ");\n")
				} else if a.is_shorthand && _is_valid_js_ident(a.name) {
					_emit_str(e, "__mimir_svelte_style_val(")
					_emit_mapped_str(e, a.name, a.name_span)
					_emit_str(e, ");\n")
				}

			case .Use:
				if len(a.name) > 0 {
					has_param := a.has_value && !sp.is_empty(a.expr_span)
					if has_param {
						_emit_str(e, "__mimir_svelte_action_param(__mimir_e")
					} else {
						_emit_str(e, "__mimir_svelte_action(__mimir_e")
					}
					_emit_u32(e, eid)
					_emit_str(e, ", ")
					_emit_mapped_str(e, a.name, a.name_span)
					if has_param {
						_emit_str(e, ", ")
						_emit_verbatim_span(e, a.expr_span)
					}
					_emit_str(e, ");\n")
				}

			case .Transition, .In, .Out, .Animate:
				if len(a.name) > 0 {
					_emit_str(e, "void (")
					_emit_mapped_str(e, a.name, a.name_span)
					_emit_str(e, ");\n")
				}
				if a.has_value && !sp.is_empty(a.expr_span) {
					_emit_str(e, "void (")
					_emit_verbatim_span(e, a.expr_span)
					_emit_str(e, ");\n")
				}

			case .On:
				if a.has_value && !sp.is_empty(a.expr_span) {
					_emit_str(e, "void (")
					_emit_verbatim_span(e, a.expr_span)
					_emit_str(e, ");\n")
				}

			case .Bind:
				if len(a.name) > 0 && !_is_custom_element_tag(tag_name) && !_is_valid_dom_bind_for_tag(tag_name, a.name) {
					if e.diags != nil {
						diag.bag_push(e.diags, diag.Diagnostic{
							span      = a.span,
							source_id = e.source_id,
							code      = svelte.DIAG_H_SVELTE_INVALID_BIND_NAME,
							severity  = .Error,
							tag       = "svelte.bind_invalid_name",
							expected  = "valid Svelte DOM binding",
							found     = a.name,
							hint      = "invalid DOM `bind:` property on native element",
						})
					}
				}
				if a.name == "this" {
					_emit_str(e, "() => { ")
					if _emit_bind_target(e, a) {
						_emit_str(e, " = __mimir_e")
						_emit_u32(e, eid)
						_emit_str(e, "; };\n")
					} else {
						_emit_str(e, "};\n")
					}
				} else if _is_el_attr_checked_bind(a.name) {
					// Already typechecked via `__mimir_svelte_el` attrs; emit ignored widening.
					if !_is_get_set_bind(a) {
						_emit_ignored_bind_widening(e, a)
					}
				} else {
					_emit_str(e, "void (")
					_emit_bind_value_expr(e, a)
					_emit_str(e, ");\n")
					if !_is_get_set_bind(a) {
						_emit_ignored_bind_widening(e, a)
					}
				}

			case .Let:
				_emit_let_directive(e, a)
			}

		case ^svelte.Attach_Tag:
			if a != nil && !sp.is_empty(a.expr_span) {
				_emit_str(e, "__mimir_svelte_attach(__mimir_e")
				_emit_u32(e, eid)
				_emit_str(e, ", ")
				_emit_verbatim_span(e, a.expr_span)
				_emit_str(e, ");\n")
			}
		}
	}

	if is_boundary {
		// Lower non-boundary-hook children (`failed` / `pending` were already emitted as boundary attrs).
		for ch in children {
			if sn, ok := ch.(^svelte.Snippet_Block); ok && sn != nil && (sn.name == "failed" || sn.name == "pending") {
				continue
			}
			_lower_node(e, ch, depth + 1)
		}
	} else {
		_lower_fragment(e, children, depth + 1)
	}
	_emit_str(e, "}\n")
}

@(private = "file")
_lower_svelte_element :: proc(e: ^_Emitter, n: ^svelte.Svelte_Element, depth: u32) {
	switch n.element_kind {
	case .Window:
		_lower_element(e, "svelte:window", n.open_name_span, n.attrs, n.children, is_boundary = false, skip_this_attr = false, depth = depth)
	case .Document:
		_lower_element(e, "svelte:document", n.open_name_span, n.attrs, n.children, is_boundary = false, skip_this_attr = false, depth = depth)
	case .Body:
		_lower_element(e, "svelte:body", n.open_name_span, n.attrs, n.children, is_boundary = false, skip_this_attr = false, depth = depth)
	case .Head:
		_emit_str(e, "{\n")
		_lower_fragment(e, n.children, depth + 1)
		_emit_str(e, "}\n")
	case .Options:
		// Compiler pragma; nothing to emit.
	case .Fragment:
		_emit_str(e, "{\n")
		for item in n.attrs {
			if d, ok := item.(^svelte.Directive); ok && d != nil && d.kind == .Let {
				_emit_let_directive(e, d)
			}
		}
		_lower_fragment(e, n.children, depth + 1)
		_emit_str(e, "}\n")
	case .Boundary:
		_lower_element(e, "svelte:boundary", n.open_name_span, n.attrs, n.children, is_boundary = true, skip_this_attr = false, depth = depth)
	case .Element:
		_emit_str(e, "{\n")
		if !sp.is_empty(n.tag_expr_span) {
			_emit_str(e, "void (")
			_emit_verbatim_span(e, n.tag_expr_span)
			_emit_str(e, ");\n")
		}
		_lower_element(e, "div", n.open_name_span, n.attrs, n.children, is_boundary = false, skip_this_attr = true, depth = depth + 1)
		_emit_str(e, "}\n")
	case .Component:
		if !sp.is_empty(n.tag_expr_span) {
			_lower_component(e, n.tag_expr_span, n.attrs, n.children, skip_this_attr = true, depth = depth)
		} else {
			_emit_str(e, "{\n")
			_lower_fragment(e, n.children, depth + 1)
			_emit_str(e, "}\n")
		}
	case .Self:
		_emit_str(e, "{\n")
		for item in n.attrs {
			switch a in item {
			case ^svelte.Attribute:
				if a == nil {
					continue
				}
				if a.is_shorthand {
					if _is_valid_js_ident(a.name) && !sp.is_empty(a.name_span) {
						_emit_str(e, "void (")
						_emit_verbatim_span(e, a.name_span)
						_emit_str(e, ");\n")
					}
				} else if a.has_value {
					_emit_str(e, "void (")
					_emit_attr_value(e, a)
					_emit_str(e, ");\n")
				}
			case ^svelte.Spread_Attr:
				if a != nil && !sp.is_empty(a.expr_span) {
					_emit_str(e, "void (")
					_emit_verbatim_span(e, a.expr_span)
					_emit_str(e, ");\n")
				}
			case ^svelte.Directive:
				if a == nil {
					continue
				}
				switch a.kind {
				case .Bind:
					if a.name == "this" {
						_emit_str(e, "() => { ")
						if _emit_bind_target(e, a) {
							_emit_str(e, " = __mimir_svelte_any(); };\n")
						} else {
							_emit_str(e, "};\n")
						}
					} else {
						_emit_str(e, "void (")
						_emit_bind_value_expr(e, a)
						_emit_str(e, ");\n")
						if !_is_get_set_bind(a) {
							_emit_ignored_bind_widening(e, a)
						}
					}
				case .On:
					if a.has_value && !sp.is_empty(a.expr_span) {
						_emit_str(e, "void (")
						_emit_verbatim_span(e, a.expr_span)
						_emit_str(e, ");\n")
					}
				case .Let:
					_emit_let_directive(e, a)
				case .Class:
					if a.has_value && !sp.is_empty(a.expr_span) {
						_emit_str(e, "void (")
						_emit_verbatim_span(e, a.expr_span)
						_emit_str(e, ");\n")
					} else if a.is_shorthand && _is_valid_js_ident(a.name) {
						_emit_str(e, "void (")
						_emit_mapped_str(e, a.name, a.name_span)
						_emit_str(e, ");\n")
					}
				case .Style:
					if len(a.parts) > 0 {
						_emit_str(e, "__mimir_svelte_style_val(")
						_emit_parts_value(e, a.parts, .Double, a.expr_span)
						_emit_str(e, ");\n")
					} else if a.has_value && !sp.is_empty(a.expr_span) {
						_emit_str(e, "__mimir_svelte_style_val(")
						_emit_verbatim_span(e, a.expr_span)
						_emit_str(e, ");\n")
					} else if a.is_shorthand && _is_valid_js_ident(a.name) {
						_emit_str(e, "__mimir_svelte_style_val(")
						_emit_mapped_str(e, a.name, a.name_span)
						_emit_str(e, ");\n")
					}
				case .Use, .Transition, .In, .Out, .Animate:
					if len(a.name) > 0 {
						_emit_str(e, "void (")
						_emit_mapped_str(e, a.name, a.name_span)
						_emit_str(e, ");\n")
					}
					if a.has_value && !sp.is_empty(a.expr_span) {
						_emit_str(e, "void (")
						_emit_verbatim_span(e, a.expr_span)
						_emit_str(e, ");\n")
					}
				}
			case ^svelte.Attach_Tag:
				if a != nil && !sp.is_empty(a.expr_span) {
					_emit_str(e, "void (")
					_emit_verbatim_span(e, a.expr_span)
					_emit_str(e, ");\n")
				}
			}
		}
		_lower_fragment(e, n.children, depth + 1)
		_emit_str(e, "}\n")
	case .Unknown:
		_emit_str(e, "{\n")
		_lower_fragment(e, n.children, depth + 1)
		_emit_str(e, "}\n")
	}
}

// =============================================================================
// Attribute & Directive Value Helpers
// =============================================================================

// Return true for standard HTML elements whose attribute names are case-insensitive in DOM/Svelte
// (excludes custom elements containing `-`, `svelte:*` special tags, and SVG tags).
@(private = "file", require_results)
_is_standard_html_element_tag :: proc "contextless" (tag: string) -> bool {
	if len(tag) == 0 {
		return false
	}
	for i := 0; i < len(tag); i += 1 {
		if tag[i] == '-' || tag[i] == ':' {
			return false
		}
	}
	switch tag {
	case "svg", "path", "circle", "rect", "g", "line", "polyline", "polygon",
	     "ellipse", "text", "tspan", "textPath", "defs", "use", "symbol",
	     "clipPath", "linearGradient", "radialGradient", "stop", "mask",
	     "filter", "pattern", "foreignObject", "marker", "image", "animate",
	     "animateMotion", "animateTransform", "mpath", "set", "discard",
	     "feBlend", "feColorMatrix", "feComponentTransfer", "feComposite",
	     "feConvolveMatrix", "feDiffuseLighting", "feDisplacementMap",
	     "feDistantLight", "feDropShadow", "feFlood", "feFuncA", "feFuncB",
	     "feFuncG", "feFuncR", "feGaussianBlur", "feImage", "feMerge",
	     "feMergeNode", "feMorphology", "feOffset", "fePointLight",
	     "feSpecularLighting", "feSpotLight", "feTile", "feTurbulence",
	     "metadata", "desc", "switch", "view":
		return false
	}
	return true
}

// HTML attributes typed strictly as `number | null | undefined` in Svelte's intrinsic element typings,
// matching svelte2tsx's `numberOnlyAttributes` so static numeric strings (e.g. `rows="3"`, `colspan="2"`)
// lower as numeric literals while non-numeric strings (`rows="abc"`) remain strings and error.
@(private = "file", require_results)
_is_html_number_only_attr :: proc "contextless" (lower_name: string) -> bool {
	switch lower_name {
	case "cols", "rows", "colspan", "rowspan", "maxlength", "minlength", "size",
	     "span", "start", "border", "high", "low", "optimum", "results",
	     "marginheight", "marginwidth", "tabindex",
	     "aria-colcount", "aria-colindex", "aria-colspan", "aria-level",
	     "aria-posinset", "aria-rowcount", "aria-rowindex", "aria-rowspan",
	     "aria-setsize", "aria-valuemax", "aria-valuemin", "aria-valuenow":
		return true
	}
	return false
}

// Return the trimmed numeric literal slice iff `raw` parses as a finite decimal JS number literal
// (e.g. "3", " 42 ", "-1", "0.5", "1e2"); returns ("", false) for empty or non-numeric strings.
@(private = "file", require_results)
_trim_html_numeric_attr :: proc "contextless" (raw: string) -> (num: string, ok: bool) {
	s := 0
	end := len(raw)
	for s < end && (raw[s] == ' ' || raw[s] == '\t' || raw[s] == '\n' || raw[s] == '\r' || raw[s] == '\f') {
		s += 1
	}
	for end > s && (raw[end - 1] == ' ' || raw[end - 1] == '\t' || raw[end - 1] == '\n' || raw[end - 1] == '\r' || raw[end - 1] == '\f') {
		end -= 1
	}
	if s >= end {
		return "", false
	}
	trimmed := raw[s:end]
	i := 0
	if trimmed[i] == '+' || trimmed[i] == '-' {
		i += 1
	}
	if i >= len(trimmed) {
		return "", false
	}
	digits_before := 0
	for i < len(trimmed) && trimmed[i] >= '0' && trimmed[i] <= '9' {
		digits_before += 1
		i += 1
	}
	digits_after := 0
	if i < len(trimmed) && trimmed[i] == '.' {
		i += 1
		for i < len(trimmed) && trimmed[i] >= '0' && trimmed[i] <= '9' {
			digits_after += 1
			i += 1
		}
	}
	if digits_before == 0 && digits_after == 0 {
		return "", false
	}
	if i < len(trimmed) && (trimmed[i] == 'e' || trimmed[i] == 'E') {
		i += 1
		if i < len(trimmed) && (trimmed[i] == '+' || trimmed[i] == '-') {
			i += 1
		}
		exp_digits := 0
		for i < len(trimmed) && trimmed[i] >= '0' && trimmed[i] <= '9' {
			exp_digits += 1
			i += 1
		}
		if exp_digits == 0 {
			return "", false
		}
	}
	if i != len(trimmed) {
		return "", false
	}
	return trimmed, true
}

@(private = "file")
_emit_html_attr_prop_entry :: proc(e: ^_Emitter, attr: ^svelte.Attribute) {
	// Svelte 5 event handlers (`on*`) keep exact case; other HTML attributes normalize to lowercase
	// (matching svelte2tsx's `transformAttributeCase`, e.g. `colSpan={3}` -> `colspan: 3`).
	keep_case := len(attr.name) >= 2 && attr.name[0] == 'o' && attr.name[1] == 'n'
	key_name := attr.name if (keep_case || len(attr.lower_name) == 0) else attr.lower_name

	if attr.is_shorthand {
		if !sp.is_empty(attr.name_span) && _is_valid_js_ident(attr.name) {
			if key_name == attr.name {
				_emit_verbatim_span(e, attr.name_span)
			} else {
				_emit_prop_key(e, key_name, attr.name_span)
				_emit_str(e, ": ")
				_emit_verbatim_span(e, attr.name_span)
			}
		} else if len(attr.name) > 0 {
			_emit_prop_key(e, key_name, attr.name_span)
			_emit_str(e, ": ")
			_emit_attr_value(e, attr)
		}
		return
	}

	_emit_prop_key(e, key_name, attr.name_span)
	_emit_str(e, ": ")
	if !attr.has_value {
		_emit_str(e, "true")
		return
	}
	if len(attr.parts) == 1 && _is_html_number_only_attr(attr.lower_name) {
		if txt, ok := attr.parts[0].(^svelte.Text); ok && txt != nil {
			if num_lit, is_num := _trim_html_numeric_attr(txt.value); is_num {
				_emit_mapped_str(e, num_lit, attr.value_span)
				return
			}
		}
	}
	_emit_attr_value(e, attr)
}

@(private = "file")
_emit_attr_prop_entry :: proc(e: ^_Emitter, attr: ^svelte.Attribute) {
	if attr.is_shorthand {
		if !sp.is_empty(attr.name_span) && _is_valid_js_ident(attr.name) {
			_emit_verbatim_span(e, attr.name_span)
		} else if len(attr.name) > 0 {
			_emit_prop_key(e, attr.name, attr.name_span)
			_emit_str(e, ": ")
			_emit_attr_value(e, attr)
		}
		return
	}

	_emit_prop_key(e, attr.name, attr.name_span)
	_emit_str(e, ": ")
	if !attr.has_value {
		_emit_str(e, "true")
		return
	}
	_emit_attr_value(e, attr)
}

@(private = "file")
_emit_attr_value :: proc(e: ^_Emitter, attr: ^svelte.Attribute) {
	_emit_parts_value(e, attr.parts, attr.quote, attr.value_span)
}

@(private = "file")
_emit_parts_value :: proc(e: ^_Emitter, parts: []svelte.Attribute_Part, quote: svelte.Quote_Kind, val_span: sp.Span) {
	if len(parts) == 0 {
		_emit_mapped_str(e, "\"\"", val_span)
		return
	}

	// Unquoted single expression: `attr={expr}` -> verbatim `expr`.
	if len(parts) == 1 && quote == .None {
		if et, ok := parts[0].(^svelte.Expression_Tag); ok && et != nil && !sp.is_empty(et.expr_span) {
			_emit_verbatim_span(e, et.expr_span)
			return
		}
	}

	// Static single text part: `attr="hello"` -> `"hello"`.
	if len(parts) == 1 {
		if txt, ok := parts[0].(^svelte.Text); ok && txt != nil {
			_emit_js_string_lit_mapped(e, txt.value, val_span)
			return
		}
	}

	// Interpolated attribute value: `attr="prefix {expr} suffix"` -> `` `prefix ${expr} suffix` ``.
	_emit_byte(e, '`')
	for part in parts {
		switch p in part {
		case ^svelte.Text:
			if p != nil {
				_emit_template_text(e, p.value)
			}
		case ^svelte.Expression_Tag:
			if p != nil && !sp.is_empty(p.expr_span) {
				_emit_str(e, "${")
				_emit_verbatim_span(e, p.expr_span)
				_emit_byte(e, '}')
			}
		}
	}
	_emit_byte(e, '`')
}

@(private = "file", require_results)
_is_get_set_bind :: proc "contextless" (dir: ^svelte.Directive) -> bool {
	if dir == nil || dir.expr == nil {
		return false
	}
	seq, ok := ast.expr_without_parens(dir.expr).(^ast.Sequence_Expr)
	return ok && seq != nil && len(seq.expressions) == 2
}

@(private = "file")
_emit_bind_value_expr :: proc(e: ^_Emitter, dir: ^svelte.Directive) {
	if _is_get_set_bind(dir) {
		seq := ast.expr_without_parens(dir.expr).(^ast.Sequence_Expr)
		_emit_str(e, "__mimir_svelte_get_set(")
		_emit_verbatim_span(e, ast.expr_span(seq.expressions[0]))
		_emit_str(e, ", ")
		_emit_verbatim_span(e, ast.expr_span(seq.expressions[1]))
		_emit_byte(e, ')')
		return
	}
	if !_emit_bind_target(e, dir) {
		_emit_str(e, "__mimir_svelte_any()")
	}
}

@(private = "file", require_results)
_emit_bind_target :: proc(e: ^_Emitter, dir: ^svelte.Directive) -> bool {
	if dir == nil {
		return false
	}
	if dir.has_value && !sp.is_empty(dir.expr_span) {
		return _emit_verbatim_span(e, dir.expr_span)
	}
	if dir.is_shorthand && _is_valid_js_ident(dir.name) {
		_emit_mapped_str(e, dir.name, dir.name_span)
		return true
	}
	return false
}

@(private = "file")
_emit_ignored_bind_widening :: proc(e: ^_Emitter, dir: ^svelte.Directive) {
	if dir == nil {
		return
	}
	if !dir.has_value && !(dir.is_shorthand && _is_valid_js_ident(dir.name)) {
		return
	}
	if dir.has_value && sp.is_empty(dir.expr_span) {
		return
	}
	ig := _begin_ignore(e)
	_emit_str(e, "() => { ")
	_ = _emit_bind_target(e, dir)
	_emit_str(e, " = __mimir_svelte_any(); };\n")
	_end_ignore(e, ig)
}

@(private = "file")
_emit_let_directive :: proc(e: ^_Emitter, dir: ^svelte.Directive) {
	if dir == nil {
		return
	}
	if dir.has_value && !sp.is_empty(dir.expr_span) {
		_emit_str(e, "const ")
		_emit_verbatim_span(e, dir.expr_span)
		_emit_str(e, " = __mimir_svelte_any();\n")
	} else if _is_valid_js_ident(dir.name) {
		_emit_str(e, "const ")
		_emit_mapped_str(e, dir.name, dir.name_span)
		_emit_str(e, " = __mimir_svelte_any();\n")
	}
}
