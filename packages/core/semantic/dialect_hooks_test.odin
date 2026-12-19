#+vet explicit-allocators
package semantic

import "base:runtime"
import "core:testing"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"

@(private = "file")
_Sfc_Scripts_State :: struct {
	instance_stmts: []ast.Stmt,
	instance_scope: syntax.Scope_Id,
}

@(private = "file")
_sfc_scripts_on_exit :: proc(ctx: ^Dialect_Ctx, prog: ^ast.Program) {
	st := (^_Sfc_Scripts_State)(ctx.user_data)
	st.instance_scope = dialect_push_scope(ctx, prog.id, {.Script_Setup})
	dialect_visit_extra_stmts(ctx, st.instance_stmts)
	dialect_pop_scope(ctx)
}

@(test)
test_dialect_visit_extra_stmts_module_and_instance_script :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	mod_sf, m_err := source.from_string(
		sp.Source_Id(1),
		"Card.svelte",
		"export const SHARED = 42; const MOD_ONLY = 1;",
		source.descriptor_ts(.Module),
	)
	testing.expect_value(t, m_err, nil)
	mod_res := parser.parse(&a, &mod_sf, &bag)
	testing.expect_value(t, mod_res.has_errors, false)

	inst_sf, i_err := source.from_string(
		sp.Source_Id(1),
		"Card.svelte",
		"let count = SHARED + 1; const local = count * 2;",
		source.descriptor_ts(.Module),
	)
	testing.expect_value(t, i_err, nil)
	inst_res := parser.parse(&a, &inst_sf, &bag)
	testing.expect_value(t, inst_res.has_errors, false)

	state := _Sfc_Scripts_State{
		instance_stmts = inst_res.program.body,
	}
	hooks := Dialect_Hooks{
		user_data    = &state,
		on_exit_root = _sfc_scripts_on_exit,
	}

	sem_res := analyze(&a, mod_res.program, &bag, Semantic_Options{
		dialect_hooks = &hooks,
		build_nodes   = true,
		build_cfg     = true,
	})
	defer destroy(&sem_res.semantic)

	testing.expect_value(t, sem_res.has_errors, false)
	sc := &sem_res.semantic.scoping
	testing.expect_value(t, len(sc.root_unresolved_refs), 0)

	shared_sym, ok_shared := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "SHARED")
	testing.expect(t, ok_shared, "SHARED in root module scope")
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, shared_sym)), 1)

	mod_only_sym, ok_mod := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "MOD_ONLY")
	testing.expect(t, ok_mod, "MOD_ONLY in root module scope")
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, mod_only_sym)), 0)

	// Instance bindings live in the child Script_Setup scope, not root.
	_, count_in_root := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "count")
	testing.expect(t, !count_in_root, "count must not leak into module scope")

	count_sym, ok_count := find_binding_str(sc, state.instance_scope, "count")
	testing.expect(t, ok_count, "count in instance scope")
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, count_sym)), 1)

	local_sym, ok_local := find_binding_str(sc, state.instance_scope, "local")
	testing.expect(t, ok_local, "local in instance scope")
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, local_sym)), 0)
}

@(private = "file")
_Each_Hook_State :: struct {
	each_pat:   ast.Binding_Pattern,
	each_type:  ^ast.Ts_Type_Annotation,
	idx_pat:    ast.Binding_Pattern,
	body_expr:  ast.Expr,
	each_scope: syntax.Scope_Id,
}

@(private = "file")
_each_on_exit :: proc(ctx: ^Dialect_Ctx, prog: ^ast.Program) {
	st := (^_Each_Hook_State)(ctx.user_data)
	st.each_scope = dialect_push_scope(ctx, prog.id, {.Template_Scope})
	dialect_visit_extra_binding_pattern(ctx, st.each_pat, {.Block_Scoped_Variable}, st.each_type)
	dialect_visit_extra_binding_pattern(ctx, st.idx_pat, {.Block_Scoped_Variable})
	dialect_visit_extra_expr(ctx, st.body_expr)
	dialect_pop_scope(ctx)
}

@(test)
test_dialect_visit_extra_binding_pattern :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	script_sf, s_err := source.from_string(
		sp.Source_Id(1),
		"Each.svelte",
		"type ItemType = { label?: string }; const keyName = 'k'; const fallback = 'none'; const val = 0;",
		source.descriptor_ts(.Module),
	)
	testing.expect_value(t, s_err, nil)
	script_res := parser.parse(&a, &script_sf, &bag)
	testing.expect_value(t, script_res.has_errors, false)

	// Parse `{ [keyName]: val, label = fallback }: ItemType` and `idx` via embedded parser hook.
	tpl_src := "{#each items as { [keyName]: val, label = fallback }: ItemType, idx}{val + label + idx}{/each}"
	tpl_sf, t_err := source.from_string(sp.Source_Id(1), "Each.svelte", tpl_src, source.descriptor_ts(.Module))
	testing.expect_value(t, t_err, nil)

	pat_res := parser.parse_binding_pattern_prefix(&a, &tpl_sf, 16, {.R_Curly}, source.descriptor_ts(.Module), &bag)
	testing.expect_value(t, pat_res.has_errors, false)

	idx_res := parser.parse_binding_pattern_prefix(&a, &tpl_sf, pat_res.next_tok.end, {.R_Curly}, source.descriptor_ts(.Module), &bag)
	testing.expect_value(t, idx_res.has_errors, false)

	expr_res := parser.parse_expression_prefix(&a, &tpl_sf, 69, {.R_Curly}, source.descriptor_ts(.Module), &bag)
	testing.expect_value(t, expr_res.has_errors, false)

	state := _Each_Hook_State{
		each_pat  = pat_res.pattern,
		each_type = pat_res.type_ann,
		idx_pat   = idx_res.pattern,
		body_expr = expr_res.expr,
	}
	hooks := Dialect_Hooks{
		user_data    = &state,
		on_exit_root = _each_on_exit,
	}

	sem_res := analyze(&a, script_res.program, &bag, Semantic_Options{
		dialect_hooks = &hooks,
	})
	defer destroy(&sem_res.semantic)

	testing.expect_value(t, sem_res.has_errors, false)
	sc := &sem_res.semantic.scoping
	testing.expect_value(t, len(sc.root_unresolved_refs), 0)

	// Computed key `keyName`, default `fallback`, and TS annotation `ItemType` all resolved to root script bindings!
	key_sym, ok_k := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "keyName")
	testing.expect(t, ok_k)
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, key_sym)), 1)

	fb_sym, ok_fb := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "fallback")
	testing.expect(t, ok_fb)
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, fb_sym)), 1)

	ty_sym, ok_ty := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "ItemType")
	testing.expect(t, ok_ty)
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, ty_sym)), 1)

	// Outer `val` is shadowed by `{ [keyName]: val }` in each_scope, so outer `val` has 0 refs while inner `val` has 1!
	outer_val, ok_ov := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "val")
	testing.expect(t, ok_ov)
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, outer_val)), 0)

	inner_val, ok_iv := find_binding_str(sc, state.each_scope, "val")
	testing.expect(t, ok_iv)
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, inner_val)), 1)

	label_sym, ok_lb := find_binding_str(sc, state.each_scope, "label")
	testing.expect(t, ok_lb)
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, label_sym)), 1)

	idx_sym, ok_idx := find_binding_str(sc, state.each_scope, "idx")
	testing.expect(t, ok_idx)
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, idx_sym)), 1)
}

@(private = "file")
_Snippet_Hook_State :: struct {
	script_generics: ^ast.Ts_Type_Parameter_Declaration,
	snippet_name:    string,
	snippet_span:    sp.Span,
	snippet_tparams: ^ast.Ts_Type_Parameter_Declaration,
	snippet_params:  ^ast.Formal_Parameters,
	snippet_body:    ast.Expr,
	snippet_sym:     syntax.Symbol_Id,
	snippet_scope:   syntax.Scope_Id,
}

@(private = "file")
_snippet_on_enter :: proc(ctx: ^Dialect_Ctx, prog: ^ast.Program) {
	_ = prog
	st := (^_Snippet_Hook_State)(ctx.user_data)
	// Inject `<script lang="ts" generics="T extends Base">` into root scope before script body!
	dialect_visit_extra_params(ctx, nil, st.script_generics)
}

@(private = "file")
_snippet_on_exit :: proc(ctx: ^Dialect_Ctx, prog: ^ast.Program) {
	st := (^_Snippet_Hook_State)(ctx.user_data)
	st.snippet_sym = dialect_declare_synthetic_symbol(ctx, st.snippet_name, st.snippet_span, {.Function})
	st.snippet_scope = dialect_push_scope(ctx, prog.id, {.Function, .Template_Scope})
	dialect_visit_extra_params(ctx, st.snippet_params, st.snippet_tparams)
	dialect_visit_extra_expr(ctx, st.snippet_body)
	dialect_pop_scope(ctx)
}

@(test)
test_dialect_visit_extra_params_snippet_and_generics :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	// Script uses generic `T` declared in `<script lang="ts" generics="T extends Base">`.
	script_sf, s_err := source.from_string(
		sp.Source_Id(1),
		"List.svelte",
		"interface Base { id: string } const defaultLabel = 'hi'; let current: T;",
		source.descriptor_ts(.Module),
	)
	testing.expect_value(t, s_err, nil)
	script_res := parser.parse(&a, &script_sf, &bag)
	testing.expect_value(t, script_res.has_errors, false)

	gen_src := `<script lang="ts" generics="T extends Base">`
	gen_sf, g_err := source.from_string(sp.Source_Id(1), "List.svelte", gen_src, source.descriptor_ts(.Module))
	testing.expect_value(t, g_err, nil)
	gen_res := parser.parse_ts_type_params_section(&a, &gen_sf, sp.from_bounds(28, 42), &bag)
	testing.expect_value(t, gen_res.has_errors, false)

	snip_src := "{#snippet row<U extends T>(item: U, label = defaultLabel, ...rest: U[])}{item && label && rest}{/snippet}"
	snip_sf, sn_err := source.from_string(sp.Source_Id(1), "List.svelte", snip_src, source.descriptor_ts(.Module))
	testing.expect_value(t, sn_err, nil)
	hdr := parser.parse_snippet_header_until(&a, &snip_sf, 10, {.R_Curly}, source.descriptor_ts(.Module), &bag)
	testing.expect_value(t, hdr.has_errors, false)

	body_expr_res := parser.parse_expression_prefix(&a, &snip_sf, 73, {.R_Curly}, source.descriptor_ts(.Module), &bag)
	testing.expect_value(t, body_expr_res.has_errors, false)

	state := _Snippet_Hook_State{
		script_generics = gen_res.type_params,
		snippet_name    = hdr.name,
		snippet_span    = hdr.name_span,
		snippet_tparams = hdr.type_params,
		snippet_params  = hdr.params,
		snippet_body    = body_expr_res.expr,
	}
	hooks := Dialect_Hooks{
		user_data     = &state,
		on_enter_root = _snippet_on_enter,
		on_exit_root  = _snippet_on_exit,
	}

	sem_res := analyze(&a, script_res.program, &bag, Semantic_Options{
		dialect_hooks = &hooks,
	})
	defer destroy(&sem_res.semantic)

	testing.expect_value(t, sem_res.has_errors, false)
	sc := &sem_res.semantic.scoping
	testing.expect_value(t, len(sc.root_unresolved_refs), 0)

	base_sym, ok_base := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "Base")
	testing.expect(t, ok_base)
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, base_sym)), 1)

	t_sym, ok_t := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "T")
	testing.expect(t, ok_t)
	// Referenced in `let current: T` and `U extends T`.
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, t_sym)), 2)

	u_sym, ok_u := find_binding_str(sc, state.snippet_scope, "U")
	testing.expect(t, ok_u)
	// Referenced in `item: U` and `...rest: U[]`.
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, u_sym)), 2)

	def_sym, ok_def := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "defaultLabel")
	testing.expect(t, ok_def)
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, def_sym)), 1)

	item_sym, ok_item := find_binding_str(sc, state.snippet_scope, "item")
	testing.expect(t, ok_item)
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, item_sym)), 1)

	label_sym, ok_label := find_binding_str(sc, state.snippet_scope, "label")
	testing.expect(t, ok_label)
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, label_sym)), 1)

	rest_sym, ok_rest := find_binding_str(sc, state.snippet_scope, "rest")
	testing.expect(t, ok_rest)
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, rest_sym)), 1)
}

@(private = "file")
_Refs_Hook_State :: struct {
	bind_ref_id: syntax.Reference_Id,
}

@(private = "file")
_refs_on_exit :: proc(ctx: ^Dialect_Ctx, prog: ^ast.Program) {
	st := (^_Refs_Hook_State)(ctx.user_data)
	_ = dialect_push_scope(ctx, prog.id, {.Template_Scope})
	// `<Button />`, `use:tooltip`, `transition:fade`, `bind:value`, `class:active`, `$count`, `<MissingComp />`
	dialect_record_extra_ident_ref(ctx, "Button", prog.id, {.Read})
	dialect_record_extra_ident_ref(ctx, "tooltip", prog.id, {.Read})
	dialect_record_extra_ident_ref(ctx, "fade", prog.id, {.Read})
	st.bind_ref_id = dialect_record_extra_ident_ref(ctx, "value", prog.id, {.Read, .Write})
	dialect_record_extra_ident_ref(ctx, "active", prog.id, {.Read})
	dialect_record_extra_ident_ref(ctx, "count", prog.id, {.Read})
	dialect_record_extra_ident_ref(ctx, "MissingComp", prog.id, {.Read})
	dialect_pop_scope(ctx)
}

@(test)
test_dialect_record_extra_ident_ref_directives_and_stores :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	script_sf, s_err := source.from_string(
		sp.Source_Id(1),
		"Directives.svelte",
		"import Button from './Button.svelte'; function tooltip() {} function fade() {} let value = ''; let active = true; const count = {}; const unused = 1;",
		source.descriptor_ts(.Module),
	)
	testing.expect_value(t, s_err, nil)
	script_res := parser.parse(&a, &script_sf, &bag)
	testing.expect_value(t, script_res.has_errors, false)

	state: _Refs_Hook_State
	hooks := Dialect_Hooks{
		user_data    = &state,
		on_exit_root = _refs_on_exit,
	}

	sem_res := analyze(&a, script_res.program, &bag, Semantic_Options{
		dialect_hooks = &hooks,
	})
	defer destroy(&sem_res.semantic)

	testing.expect_value(t, sem_res.has_errors, false)
	sc := &sem_res.semantic.scoping

	used_names := [?]string{"Button", "tooltip", "fade", "value", "active", "count"}
	for name in used_names {
		sym, ok := find_binding_str(sc, syntax.SCOPE_ID_ROOT, name)
		testing.expect(t, ok, "binding exists")
		testing.expect_value(t, len(scoping_symbol_resolved_references(sc, sym)), 1)
	}

	// `bind:value` retains Write + Read flags on the resolved reference.
	testing.expect(t, !syntax.reference_id_is_none(state.bind_ref_id), "bind_ref_id valid")
	bind_flags := scoping_reference_flags(sc, state.bind_ref_id)
	testing.expect(t, .Read in bind_flags && .Write in bind_flags, "bind:value is read+write")

	unused_sym, ok_unused := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "unused")
	testing.expect(t, ok_unused)
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, unused_sym)), 0)

	// MissingComp stays unresolved at root.
	testing.expect_value(t, len(scoping_root_unresolved_str(sc, "MissingComp")), 1)
}

@(test)
test_dialect_hooks_nil_safety :: proc(t: ^testing.T) {
	dialect_visit_extra_stmts(nil, nil)
	dialect_visit_extra_binding_pattern(nil, nil, {})
	dialect_visit_extra_params(nil, nil, nil)
	ref := dialect_record_extra_ident_ref(nil, "foo", syntax.NODE_ID_ROOT, {.Read})
	testing.expect_value(t, ref, syntax.REFERENCE_ID_NONE)

	empty_ctx: Dialect_Ctx
	dialect_visit_extra_stmts(&empty_ctx, nil)
	dialect_visit_extra_binding_pattern(&empty_ctx, nil, {})
	dialect_visit_extra_params(&empty_ctx, nil, nil)
	ref2 := dialect_record_extra_ident_ref(&empty_ctx, "", syntax.NODE_ID_ROOT, {.Read})
	testing.expect_value(t, ref2, syntax.REFERENCE_ID_NONE)
}

@(private = "file")
_Host_Expr_Hook_State :: struct {
	nested_expr: ast.Expr,
	hook_calls:  int,
}

@(private = "file")
_host_expr_on_visit :: proc(ctx: ^Dialect_Ctx, expr: ^ast.Host_Expr) {
	st := (^_Host_Expr_Hook_State)(ctx.user_data)
	st.hook_calls += 1
	if expr.payload != nil {
		inner := (^ast.Expr)(expr.payload)
		dialect_visit_extra_expr(ctx, inner^)
	}
}

@(test)
test_dialect_hooks_on_host_expr :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), nil)
	defer diag.bag_destroy(&bag)

	// Parse a nested expression `x` that will live inside the Host_Expr payload.
	inner_sf, i_err := source.from_string(sp.Source_Id(1), "inner.ts", "x", source.descriptor_ts(.Module))
	testing.expect_value(t, i_err, nil)
	inner_res := parser.parse_expression(&a, &inner_sf, &bag)
	testing.expect_value(t, inner_res.has_errors, false)

	// Parse outer code `const items = [1]; items.map(x => <li/>);` with a mock host primary hook.
	Mock_Parse_State :: struct {
		src:        string,
		payload:    rawptr,
	}
	mock_hook :: proc(user_data: rawptr, host_offset: u32) -> (u32, rawptr, bool) {
		ms := (^Mock_Parse_State)(user_data)
		idx := int(host_offset)
		for i := idx + 1; i + 1 < len(ms.src); i += 1 {
			if ms.src[i] == '/' && ms.src[i + 1] == '>' {
				return u32(i + 2), ms.payload, true
			}
		}
		return 0, nil, false
	}

	nested_slot := inner_res.expr
	outer_src := "const items = [1]; items.map(x => <li/>);"
	outer_sf, o_err := source.from_string(sp.Source_Id(0), "Page.astro", outer_src, source.descriptor_ts(.Module))
	testing.expect_value(t, o_err, nil)
	pstate := Mock_Parse_State{src = outer_src, payload = &nested_slot}
	pres := parser.parse(
		&a,
		&outer_sf,
		&bag,
		parser.Parse_Options{
			host_primary_expr_hook      = mock_hook,
			host_primary_expr_user_data = &pstate,
		},
	)
	testing.expect_value(t, pres.has_errors, false)

	hstate := _Host_Expr_Hook_State{nested_expr = nested_slot}
	hooks := Dialect_Hooks{
		user_data    = &hstate,
		on_host_expr = _host_expr_on_visit,
	}

	sem_res := analyze(&a, pres.program, &bag, Semantic_Options{
		build_nodes   = true,
		dialect_hooks = &hooks,
	})
	defer destroy(&sem_res.semantic)

	testing.expect_value(t, sem_res.has_errors, false)
	testing.expect_value(t, hstate.hook_calls, 1)

	sc := &sem_res.semantic.scoping
	items_sym, items_ok := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "items")
	testing.expect(t, items_ok, "items binding exists")
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, items_sym)), 1)

	// `x` inside Host_Expr payload must resolve to the arrow parameter `x`, NOT root unresolved!
	testing.expect_value(t, len(scoping_root_unresolved_str(sc, "x")), 0)
	found_x_ref := false
	for sid_idx in u32(0) ..< scoping_symbol_count(sc) {
		sid := syntax.Symbol_Id(sid_idx)
		if scoping_symbol_name(sc, sid) == "x" {
			testing.expect_value(t, len(scoping_symbol_resolved_references(sc, sid)), 1)
			found_x_ref = true
		}
	}
	testing.expect(t, found_x_ref, "arrow parameter x must have 1 resolved reference from Host_Expr")
}
