#+vet explicit-allocators
package lint_type_aware

import "core:mem"
import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import astro_check "mimir_check:astro"
import binder "mimir_check:binder"
import checker "mimir_check:checker"
import program "mimir_check:program"
import svelte_check "mimir_check:svelte"
import lint_core "mimir_lint:core"

// Configuration for the type-aware lint pass.
Type_Aware_Options :: struct {
	rules: ^lint_core.Rule_Config,
}

// Run all enabled type-aware `ts/*` rules over every eligible user source file in `prog`.
// Skips lib files, `.d.ts` declaration files, external libs, and `node_modules`.
// Maps diagnostics from preprocessed `.svelte` and `.astro` virtual TS back to host file spans.
lint_checked_program :: proc(
	prog: ^program.Program,
	opts: Type_Aware_Options,
	bag: ^diag.Diag_Bag,
	scratch_arena: ^arena.Arena = nil,
	alloc := context.allocator,
) {
	if prog == nil || bag == nil {
		return
	}
	if !_any_ts_rule_enabled(opts.rules) {
		return
	}
	if !_has_eligible_files(prog) {
		return
	}

	chk: checker.Checker
	if err := checker.checker_init(&chk, prog, nil, alloc); err != nil {
		return
	}
	defer checker.checker_destroy(&chk)

	// Type-check every eligible user file to populate `chk.node_types` and symbol/flow caches.
	for meta in prog.files {
		if !_is_eligible_user_file(meta) {
			continue
		}
		checker.check_file(&chk, meta.file_id)
	}

	lint_checked_program_with_checker(prog, &chk, opts, bag, scratch_arena, alloc)
}

// Run all enabled type-aware `ts/*` rules reusing an already-checked `Checker` on `prog`.
// Caller retains ownership of `prog` and `chk`; emitted diagnostics are deep-cloned into `bag`.
lint_checked_program_with_checker :: proc(
	prog: ^program.Program,
	chk: ^checker.Checker,
	opts: Type_Aware_Options,
	bag: ^diag.Diag_Bag,
	scratch_arena: ^arena.Arena = nil,
	alloc := context.allocator,
) {
	if prog == nil || chk == nil || bag == nil {
		return
	}
	if !_any_ts_rule_enabled(opts.rules) {
		return
	}
	if bag.allocator.procedure == nil && cap(bag.items) == 0 {
		bag.truncated = true
		return
	}

	// P11 aliasing guard: only bracket scratch_arena with temp_begin/temp_end when it does
	// not alias `bag.allocator` or `alloc`.
	use_scratch :=
		scratch_arena != nil &&
		bag.allocator.data != rawptr(scratch_arena) &&
		alloc.data != rawptr(scratch_arena)

	tmp: arena.Temp
	work_alloc := alloc
	if use_scratch {
		tmp = arena.temp_begin(scratch_arena)
		work_alloc = arena.allocator(scratch_arena)
	}
	defer if use_scratch {
		arena.temp_end(tmp)
	}

	local_bag: diag.Diag_Bag
	if init_err := diag.bag_init(&local_bag, diag.Bag_Options{unlimited = true}, work_alloc); init_err != .None {
		bag.truncated = true
		return
	}
	local_bag.owns_cloned_strings = true
	defer if !use_scratch {
		diag.bag_destroy(&local_bag)
	}

	// Suppress any stray checker diagnostics during ad-hoc type queries.
	save_diags := chk.diags
	chk.diags = nil
	defer chk.diags = save_diags

	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, work_alloc)
	defer if !use_scratch {
		ast.walk_ctx_destroy(&wctx)
	}

	for meta in prog.files {
		if !_is_eligible_user_file(meta) {
			continue
		}
		_lint_single_file(prog, chk, meta, opts.rules, &local_bag, &wctx, work_alloc)
	}

	if len(local_bag.items) > 0 {
		if merge_err := diag.bag_merge_cloned(bag, &local_bag); merge_err != .None {
			bag.truncated = true
		}
	}
	if local_bag.truncated {
		bag.truncated = true
	}
}

// Convenient single-file in-memory entry point that loads `src` at `file_path`, type-checks it
// with strict defaults + built-in core prelude, and runs all enabled `ts/*` rules into `bag`.
lint_single_ts_source :: proc(
	src: string,
	file_path: string,
	opts: Type_Aware_Options,
	bag: ^diag.Diag_Bag,
	scratch_arena: ^arena.Arena = nil,
	alloc := context.allocator,
) {
	if bag == nil {
		return
	}
	if !_any_ts_rule_enabled(opts.rules) {
		return
	}

	effective_path := file_path if len(file_path) > 0 else "/virtual.ts"
	files := [1]program.Memory_File{
		{path = effective_path, content = src},
	}
	roots := [1]string{effective_path}

	cfg := program.default_load_config()
	cfg.emit_unresolved_module_diags = false

	prog, _ := program.program_load_memory(files[:], roots[:], cfg, alloc)
	if prog == nil {
		return
	}
	defer program.program_destroy(prog)

	lint_checked_program(prog, opts, bag, scratch_arena, alloc)
}

// =============================================================================
// Internal File Walker & Host-Span Remapping Context
// =============================================================================

@(private = "package")
_Fn_Frame :: struct {
	is_async:  bool,
	try_depth: int,
}

@(private = "package")
_Lint_Ctx :: struct {
	prog:        ^program.Program,
	chk:         ^checker.Checker,
	rules:       ^lint_core.Rule_Config,
	bag:         ^diag.Diag_Bag,
	work_alloc:  mem.Allocator,
	file_id:     binder.File_Id,
	sf:          ^source.Source_File,
	host_format: source.Host_Format,
	svelte_data: ^svelte_check.Svelte_File_Data,
	astro_data:  ^astro_check.Astro_File_Data,

	// Lexical function / try-block stack (zero heap allocation up to 64 nested functions).
	fn_stack:    [dynamic; 64]_Fn_Frame,
	fn_overflow: [dynamic]_Fn_Frame,
	has_overflow: bool,

	// Precomputed rule enablement flags for O(1) hot-path checks.
	en_floating_promises:  bool,
	en_misused_promises:   bool,
	en_await_thenable:     bool,
	en_unnecessary_cond:   bool,
	en_switch_exhaustive:  bool,
	en_base_to_string:     bool,
	en_return_await:       bool,
	en_unnecessary_assert: bool,
}

@(private = "package", require_results)
_any_ts_rule_enabled :: proc "contextless" (rules: ^lint_core.Rule_Config) -> bool {
	return lint_core.rule_enabled(rules, .Ts_No_Floating_Promises) ||
		lint_core.rule_enabled(rules, .Ts_No_Misused_Promises) ||
		lint_core.rule_enabled(rules, .Ts_Await_Thenable) ||
		lint_core.rule_enabled(rules, .Ts_No_Unnecessary_Condition) ||
		lint_core.rule_enabled(rules, .Ts_Switch_Exhaustiveness) ||
		lint_core.rule_enabled(rules, .Ts_No_Base_To_String) ||
		lint_core.rule_enabled(rules, .Ts_Return_Await) ||
		lint_core.rule_enabled(rules, .Ts_No_Unnecessary_Type_Assertion)
}

@(private = "file", require_results)
_has_eligible_files :: proc(prog: ^program.Program) -> bool {
	for meta in prog.files {
		if _is_eligible_user_file(meta) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_eligible_user_file :: proc(meta: program.Program_File_Meta) -> bool {
	if meta.kind == .Lib || meta.kind == .Type_Def {
		return false
	}
	if meta.is_declaration_file || meta.is_external_lib {
		return false
	}
	if meta.prog == nil || meta.sf == nil {
		return false
	}
	if _path_in_node_modules(meta.path) {
		return false
	}
	return true
}

@(private = "file", require_results)
_path_in_node_modules :: proc(path: string) -> bool {
	if len(path) < 12 {
		return false
	}
	if strings.contains(path, "/node_modules/") || strings.contains(path, "\\node_modules\\") {
		return true
	}
	if strings.has_prefix(path, "node_modules/") || strings.has_prefix(path, "node_modules\\") {
		return true
	}
	return false
}

@(private = "file")
_lint_single_file :: proc(
	prog: ^program.Program,
	chk: ^checker.Checker,
	meta: program.Program_File_Meta,
	rules: ^lint_core.Rule_Config,
	local_bag: ^diag.Diag_Bag,
	wctx: ^ast.Walk_Ctx,
	work_alloc: mem.Allocator,
) {
	ctx := _Lint_Ctx{
		prog                  = prog,
		chk                   = chk,
		rules                 = rules,
		bag                   = local_bag,
		work_alloc            = work_alloc,
		file_id               = meta.file_id,
		sf                    = meta.sf,
		host_format           = meta.user_data_host,
		en_floating_promises  = lint_core.rule_enabled(rules, .Ts_No_Floating_Promises),
		en_misused_promises   = lint_core.rule_enabled(rules, .Ts_No_Misused_Promises),
		en_await_thenable     = lint_core.rule_enabled(rules, .Ts_Await_Thenable),
		en_unnecessary_cond   = lint_core.rule_enabled(rules, .Ts_No_Unnecessary_Condition),
		en_switch_exhaustive  = lint_core.rule_enabled(rules, .Ts_Switch_Exhaustiveness),
		en_base_to_string     = lint_core.rule_enabled(rules, .Ts_No_Base_To_String),
		en_return_await       = lint_core.rule_enabled(rules, .Ts_Return_Await),
		en_unnecessary_assert = lint_core.rule_enabled(rules, .Ts_No_Unnecessary_Type_Assertion),
	}
	defer if ctx.has_overflow {
		delete(ctx.fn_overflow)
	}

	if meta.user_data != nil {
		if meta.user_data_host == .Svelte {
			ctx.svelte_data = (^svelte_check.Svelte_File_Data)(meta.user_data)
		} else if meta.user_data_host == .Astro {
			ctx.astro_data = (^astro_check.Astro_File_Data)(meta.user_data)
		}
	}

	// Ensure `chk.cur_file` points at this file for any lazy type queries.
	save_file := chk.cur_file
	chk.cur_file = meta.file_id
	defer chk.cur_file = save_file

	wctx.user_data = &ctx
	visitor := ast.Visitor{
		enter_node = _enter_node,
		leave_node = _leave_node,
	}
	ast.walk_program(meta.prog, &visitor, wctx)
}

@(private = "package")
_fn_push :: proc(ctx: ^_Lint_Ctx, frame: _Fn_Frame) {
	if !ctx.has_overflow && len(ctx.fn_stack) < cap(ctx.fn_stack) {
		append(&ctx.fn_stack, frame)
		return
	}
	if !ctx.has_overflow {
		ctx.fn_overflow = make([dynamic]_Fn_Frame, 0, 16, ctx.work_alloc)
		ctx.has_overflow = true
	}
	_, _ = append(&ctx.fn_overflow, frame)
}

@(private = "package")
_fn_pop :: proc(ctx: ^_Lint_Ctx) {
	if ctx.has_overflow && len(ctx.fn_overflow) > 0 {
		pop(&ctx.fn_overflow)
		return
	}
	if len(ctx.fn_stack) > 0 {
		pop(&ctx.fn_stack)
	}
}

@(private = "package", require_results)
_fn_top :: proc "contextless" (ctx: ^_Lint_Ctx) -> (^_Fn_Frame, bool) {
	if ctx.has_overflow && len(ctx.fn_overflow) > 0 {
		return &ctx.fn_overflow[len(ctx.fn_overflow) - 1], true
	}
	if len(ctx.fn_stack) > 0 {
		return &ctx.fn_stack[len(ctx.fn_stack) - 1], true
	}
	return nil, false
}

@(private = "package", require_results)
_in_async_fn :: proc "contextless" (ctx: ^_Lint_Ctx) -> bool {
	if top, ok := _fn_top(ctx); ok {
		return top.is_async
	}
	return false
}

@(private = "package", require_results)
_try_depth :: proc "contextless" (ctx: ^_Lint_Ctx) -> int {
	if top, ok := _fn_top(ctx); ok {
		return top.try_depth
	}
	return 0
}

// Check if `block` is a try-protected body (either `try.block` when handler or finalizer exists,
// or `try.handler.body` when a finalizer exists).
@(private = "file", require_results)
_is_try_protected_block :: proc "contextless" (wctx: ^ast.Walk_Ctx, block: ^ast.Block_Stmt) -> bool {
	if block == nil {
		return false
	}
	parent, has_parent := ast.walk_ctx_parent(wctx)
	if !has_parent {
		return false
	}
	if try_s, is_try := parent.(^ast.Try_Stmt); is_try && try_s != nil {
		return block == try_s.block && (try_s.handler != nil || try_s.finalizer != nil)
	}
	if catch_c, is_catch := parent.(^ast.Catch_Clause); is_catch && catch_c != nil && block == catch_c.body {
		if gp, has_gp := ast.walk_ctx_ancestor(wctx, 1); has_gp {
			if try_s, is_try := gp.(^ast.Try_Stmt); is_try && try_s != nil {
				return try_s.finalizer != nil
			}
		}
	}
	return false
}

@(private = "file")
_enter_node :: proc(wctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
	ctx := (^_Lint_Ctx)(wctx.user_data)
	if ctx == nil {
		return .Stop
	}

	#partial switch n in node {
	// Skip pure type-only / ambient declarations cleanly.
	case ^ast.Ts_Interface_Declaration, ^ast.Ts_Type_Alias_Declaration:
		return .Skip_Children

	case ^ast.Variable_Declaration:
		if n != nil && n.declare {
			return .Skip_Children
		}

	case ^ast.Class_Node:
		if n != nil && (.Declare in n.flags) {
			return .Skip_Children
		}

	case ^ast.Function_Node:
		if n == nil || (.Declare in n.flags) || n.body == nil {
			return .Skip_Children
		}
		_fn_push(ctx, _Fn_Frame{is_async = .Async in n.flags})

	case ^ast.Arrow_Function_Expr:
		if n == nil {
			return .Skip_Children
		}
		_fn_push(ctx, _Fn_Frame{is_async = .Async in n.flags})

	case ^ast.Block_Stmt:
		if _is_try_protected_block(wctx, n) {
			if top, ok := _fn_top(ctx); ok {
				top.try_depth += 1
			}
		}

	case ^ast.Expr_Stmt:
		if ctx.en_floating_promises && n != nil {
			_check_floating_promises(ctx, n)
		}

	case ^ast.If_Stmt:
		if n != nil {
			if ctx.en_misused_promises {
				_check_misused_promise_cond(ctx, n.test)
			}
			if ctx.en_unnecessary_cond {
				_check_unnecessary_cond_expr(ctx, n.test, false)
			}
		}

	case ^ast.While_Stmt:
		if n != nil {
			if ctx.en_misused_promises {
				_check_misused_promise_cond(ctx, n.test)
			}
			if ctx.en_unnecessary_cond {
				_check_unnecessary_cond_expr(ctx, n.test, true)
			}
		}

	case ^ast.Do_While_Stmt:
		if n != nil {
			if ctx.en_misused_promises {
				_check_misused_promise_cond(ctx, n.test)
			}
			if ctx.en_unnecessary_cond {
				_check_unnecessary_cond_expr(ctx, n.test, true)
			}
		}

	case ^ast.For_Stmt:
		if n != nil && n.test != nil {
			if ctx.en_misused_promises {
				_check_misused_promise_cond(ctx, n.test)
			}
			if ctx.en_unnecessary_cond {
				_check_unnecessary_cond_expr(ctx, n.test, true)
			}
		}

	case ^ast.Conditional_Expr:
		if n != nil {
			if ctx.en_misused_promises {
				_check_misused_promise_cond(ctx, n.test)
			}
			if ctx.en_unnecessary_cond {
				_check_unnecessary_cond_expr(ctx, n.test, false)
			}
		}

	case ^ast.Unary_Expr:
		if n != nil && n.op == .Logical_Not {
			if ctx.en_misused_promises {
				_check_misused_promise_cond(ctx, n.argument)
			}
		}

	case ^ast.Logical_Expr:
		if n != nil {
			if n.op == .And || n.op == .Or {
				if ctx.en_misused_promises {
					_check_misused_promise_cond(ctx, n.left)
				}
				if ctx.en_unnecessary_cond {
					_check_unnecessary_cond_expr(ctx, n.left, false)
				}
			} else if n.op == .Coalesce {
				if ctx.en_unnecessary_cond {
					_check_unnecessary_nullish_coalesce(ctx, n)
				}
			}
		}

	case ^ast.Static_Member_Expr:
		if n != nil && n.optional && ctx.en_unnecessary_cond {
			_check_unnecessary_optional_chain(ctx, n.object, n.span)
		}

	case ^ast.Computed_Member_Expr:
		if n != nil && n.optional && ctx.en_unnecessary_cond {
			_check_unnecessary_optional_chain(ctx, n.object, n.span)
		}

	case ^ast.Private_Field_Expr:
		if n != nil && n.optional && ctx.en_unnecessary_cond {
			_check_unnecessary_optional_chain(ctx, n.object, n.span)
		}

	case ^ast.Call_Expr:
		if n != nil {
			if n.optional && ctx.en_unnecessary_cond {
				_check_unnecessary_optional_chain(ctx, n.callee, n.span)
			}
			if ctx.en_misused_promises {
				_check_misused_promise_call_args(ctx, n)
			}
			if ctx.en_base_to_string {
				_check_base_to_string_call(ctx, n)
			}
		}

	case ^ast.Await_Expr:
		if n != nil && ctx.en_await_thenable {
			_check_await_thenable(ctx, n)
		}

	case ^ast.Return_Stmt:
		if n != nil && ctx.en_return_await {
			_check_return_await(ctx, n)
		}

	case ^ast.Switch_Stmt:
		if n != nil && ctx.en_switch_exhaustive {
			_check_switch_exhaustiveness(ctx, n)
		}

	case ^ast.Template_Literal:
		if n != nil && ctx.en_base_to_string {
			// Skip tagged templates (tag function receives raw argument values, not ToString).
			parent, has_parent := ast.walk_ctx_parent(wctx)
			_, is_tagged := parent.(^ast.Tagged_Template_Expr)
			if !has_parent || !is_tagged {
				_check_base_to_string_template(ctx, n)
			}
		}

	case ^ast.Binary_Expr:
		if n != nil && n.op == .Addition && ctx.en_base_to_string {
			_check_base_to_string_binary(ctx, n)
		}

	case ^ast.Assignment_Expr:
		if n != nil && n.op == .Addition && ctx.en_base_to_string {
			_check_base_to_string_assign(ctx, n)
		}

	case ^ast.Ts_Non_Null_Expr:
		if n != nil && ctx.en_unnecessary_assert {
			_check_unnecessary_non_null(ctx, n)
		}

	case ^ast.Ts_As_Expr:
		if n != nil && ctx.en_unnecessary_assert {
			_check_unnecessary_as_expr(ctx, n)
		}

	case ^ast.Ts_Type_Assertion:
		if n != nil && ctx.en_unnecessary_assert {
			_check_unnecessary_type_assertion(ctx, n)
		}
	}

	return .Continue
}

@(private = "file")
_leave_node :: proc(wctx: ^ast.Walk_Ctx, node: ast.Ast_Node) {
	ctx := (^_Lint_Ctx)(wctx.user_data)
	if ctx == nil {
		return
	}

	#partial switch n in node {
	case ^ast.Function_Node:
		if n != nil && (.Declare not_in n.flags) && n.body != nil {
			_fn_pop(ctx)
		}
	case ^ast.Arrow_Function_Expr:
		if n != nil {
			_fn_pop(ctx)
		}
	case ^ast.Block_Stmt:
		if _is_try_protected_block(wctx, n) {
			if top, ok := _fn_top(ctx); ok && top.try_depth > 0 {
				top.try_depth -= 1
			}
		}
	}
}

// =============================================================================
// Unified Diagnostic Emission with Host-Format (.svelte / .astro) Span Remapping
// =============================================================================

@(private = "package")
@(cold)
_emit_rule_diag :: #force_no_inline proc(
	ctx: ^_Lint_Ctx,
	rule_id: lint_core.Rule_Id,
	span: sp.Span,
	expected: string,
	found: string,
	hint: string,
	has_fix: bool = false,
	fix_edit: diag.Fix_Edit = {},
	fix_safety: diag.Fix_Safety = .Safe,
) {
	sev, ok := lint_core.to_diag_severity(lint_core.rule_severity(ctx.rules, rule_id))
	if !ok {
		return
	}
	meta := lint_core.ALL_RULES[rule_id]

	out_span := span
	out_has_fix := has_fix
	out_fix := fix_edit

	// Remap virtual TypeScript spans back to original `.svelte` / `.astro` host coordinates.
	if ctx.svelte_data != nil {
		if svelte_check.span_map_is_ignored(&ctx.svelte_data.span_map, span) {
			return
		}
		mapped, mapped_ok := svelte_check.span_map_to_original(&ctx.svelte_data.span_map, span)
		if !mapped_ok {
			return
		}
		out_span = mapped
		if out_has_fix {
			remapped_edit, edit_ok := _remap_fix_edit_svelte(&ctx.svelte_data.span_map, out_fix)
			if edit_ok {
				out_fix = remapped_edit
			} else {
				out_has_fix = false
			}
		}
	} else if ctx.astro_data != nil {
		if astro_check.span_map_is_ignored(&ctx.astro_data.span_map, span) {
			return
		}
		mapped, mapped_ok := astro_check.span_map_to_original(&ctx.astro_data.span_map, span)
		if !mapped_ok {
			return
		}
		out_span = mapped
		if out_has_fix {
			remapped_edit, edit_ok := _remap_fix_edit_astro(&ctx.astro_data.span_map, out_fix)
			if edit_ok {
				out_fix = remapped_edit
			} else {
				out_has_fix = false
			}
		}
	}

	d := diag.Diagnostic{
		span      = out_span,
		source_id = ctx.sf.id if ctx.sf != nil else sp.SOURCE_ID_NONE,
		code      = diag.Diag_Code(meta.code),
		severity  = sev,
		tag       = meta.name,
		expected  = expected,
		found     = found,
		hint      = hint,
	}
	if out_has_fix {
		diag.diag_set_fix(&d, out_fix, fix_safety)
	}
	diag.bag_push(ctx.bag, d)
}

@(private = "file", require_results)
_remap_fix_edit_svelte :: proc "contextless" (
	sm: ^svelte_check.Span_Map,
	ed: diag.Fix_Edit,
) -> (diag.Fix_Edit, bool) {
	if svelte_check.span_map_is_ignored(sm, ed.span) {
		return {}, false
	}
	orig, ok := svelte_check.span_map_to_original(sm, ed.span)
	if !ok || (orig.end - orig.start) != (ed.span.end - ed.span.start) {
		return {}, false
	}
	return diag.Fix_Edit{span = orig, replacement = ed.replacement}, true
}

@(private = "file", require_results)
_remap_fix_edit_astro :: proc "contextless" (
	sm: ^astro_check.Span_Map,
	ed: diag.Fix_Edit,
) -> (diag.Fix_Edit, bool) {
	if astro_check.span_map_is_ignored(sm, ed.span) {
		return {}, false
	}
	orig, ok := astro_check.span_map_to_original(sm, ed.span)
	if !ok || (orig.end - orig.start) != (ed.span.end - ed.span.start) {
		return {}, false
	}
	return diag.Fix_Edit{span = orig, replacement = ed.replacement}, true
}
