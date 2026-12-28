#+vet explicit-allocators
package lint_type_aware

import "core:mem"
import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import "mimir:str"
import astro_check "mimir_check:astro"
import binder "mimir_check:binder"
import checker "mimir_check:checker"
import program "mimir_check:program"
import svelte_check "mimir_check:svelte"
import ct "mimir_check:types"
import lint_core "mimir_lint:core"

// Configuration for the type-aware lint pass.
Type_Aware_Options :: struct {
	rules: ^lint_core.Rule_Config,
}

// Memory budget watermark per checker instance during whole-program type-aware linting.
// When exceeded between files, the checker is destroyed and re-initialized to cap RSS.
TYPE_AWARE_CHECKER_BUDGET_BYTES :: uint(256 * mem.Megabyte)

// Run all enabled type-aware `ts/*` rules over every eligible user source file in `prog`.
// Skips lib files, `.d.ts` declaration files, external libs, and `node_modules`.
// Type-checks and lints each file immediately, resetting `&chk` whenever estimated memory
// exceeds `TYPE_AWARE_CHECKER_BUDGET_BYTES` (256 MiB) so large repos stay memory-bounded.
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
	any_non_react := _any_non_react_ts_rule_enabled(opts.rules)
	if !_has_eligible_files(prog, any_non_react) {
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

	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, work_alloc)
	defer if !use_scratch {
		ast.walk_ctx_destroy(&wctx)
	}

	chk: checker.Checker
	if err := checker.checker_init(&chk, prog, nil, alloc); err != nil {
		return
	}
	checker_alive := true
	defer if checker_alive {
		checker.checker_destroy(&chk)
	}

	files_in_chk := 0
	for meta in prog.files {
		if !_is_eligible_user_file(meta) {
			continue
		}
		if !any_non_react && !_file_eligible_for_react_leaked_cond(meta) {
			continue
		}

		// Reset checker BEFORE starting the next file if memory budget was exceeded.
		if files_in_chk > 0 && checker.checker_estimated_bytes(&chk) > TYPE_AWARE_CHECKER_BUDGET_BYTES {
			checker.checker_destroy(&chk)
			checker_alive = false
			if err := checker.checker_init(&chk, prog, nil, alloc); err != nil {
				break
			}
			checker_alive = true
			files_in_chk = 0
		}

		checker.check_file(&chk, meta.file_id)
		files_in_chk += 1

		// Suppress any stray checker diagnostics during ad-hoc type queries while linting.
		save_diags := chk.diags
		chk.diags = nil
		_lint_single_file(prog, &chk, meta, opts.rules, &local_bag, &wctx, work_alloc)
		chk.diags = save_diags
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

	any_non_react := _any_non_react_ts_rule_enabled(opts.rules)
	for meta in prog.files {
		if !_is_eligible_user_file(meta) {
			continue
		}
		if !any_non_react && !_file_eligible_for_react_leaked_cond(meta) {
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
	is_async:         bool,
	has_seen_await:   bool,
	try_depth:        int,
	fn_span:          sp.Span,
	return_type_node: ast.Ts_Type,
}

@(private = "package")
_Derived_Binding :: struct {
	sym:  binder.Symbol_Id,
	expr: ast.Expr,
}

@(private = "package")
_Def_Assign_Range :: struct {
	sym:        binder.Symbol_Id,
	fn_span:    sp.Span,
	assign_end: u32,
	scope_end:  u32,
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

	// Symbols mutated inside a nested closure/function (FP guard for CFA-narrowed `let` booleans),
	// binding roots whose properties are mutated in closures (e.g. `state.open = false`),
	// whether `this.<prop>` is mutated inside a nested closure/arrow,
	// Svelte `$derived(expr)` bindings whose reactivity depends on closure-mutated state,
	// bindings initialized from unchecked indexed/index-signature reads (when !noUncheckedIndexedAccess),
	// bindings whose explicit type annotation widens the initializer to include null/undefined,
	// and uninitialized `let`/`var` bindings + their dominating assignment ranges (definite-assignment `!` FP guard for X15008).
	closure_mutated_syms:       [dynamic]binder.Symbol_Id,
	closure_mutated_prop_roots: [dynamic]binder.Symbol_Id,
	closure_mutated_this_spans: [dynamic]sp.Span,
	svelte_derived_bindings:    [dynamic]_Derived_Binding,
	unchecked_index_syms:       [dynamic]binder.Symbol_Id,
	annotated_nullable_syms:    [dynamic]binder.Symbol_Id,
	uninit_var_syms:            [dynamic]binder.Symbol_Id,
	def_assign_ranges:          [dynamic]_Def_Assign_Range,

	// Precomputed rule enablement flags for O(1) hot-path checks.
	en_floating_promises:  bool,
	en_misused_promises:   bool,
	en_await_thenable:     bool,
	en_unnecessary_cond:   bool,
	en_switch_exhaustive:  bool,
	en_base_to_string:     bool,
	en_return_await:       bool,
	en_unnecessary_assert: bool,
	en_no_constant_cond:   bool,
	en_react_leaked_cond:  bool,
}

// Return true iff any type-aware rule (`ts/*` or `react/no-leaked-conditional-rendering`) is enabled.
@(private = "package", require_results)
_any_ts_rule_enabled :: proc "contextless" (rules: ^lint_core.Rule_Config) -> bool {
	return _any_non_react_ts_rule_enabled(rules) ||
		lint_core.rule_enabled(rules, .React_No_Leaked_Conditional_Rendering)
}

@(private = "file", require_results)
_any_non_react_ts_rule_enabled :: proc "contextless" (rules: ^lint_core.Rule_Config) -> bool {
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
_file_has_jsx :: #force_inline proc "contextless" (meta: program.Program_File_Meta) -> bool {
	return meta.prog != nil &&
		((.Jsx_Element in meta.prog.present_kinds) || (.Jsx_Fragment in meta.prog.present_kinds))
}

@(private = "file", require_results)
_str_has_prefix :: #force_inline proc "contextless" (s, prefix: string) -> bool {
	return len(s) >= len(prefix) && s[:len(prefix)] == prefix
}

@(private = "file", require_results)
_is_react_jsx_module :: proc "contextless" (mod: string) -> bool {
	return mod == "react" ||
		_str_has_prefix(mod, "react/") ||
		mod == "react-dom" ||
		_str_has_prefix(mod, "react-dom/") ||
		mod == "preact/hooks" ||
		mod == "preact/compat"
}

@(private = "file", require_results)
_is_other_jsx_framework_module :: proc "contextless" (mod: string) -> bool {
	return mod == "solid-js" ||
		_str_has_prefix(mod, "solid-js/") ||
		mod == "vue" ||
		_str_has_prefix(mod, "@vue/") ||
		_str_has_prefix(mod, "@vueuse/") ||
		mod == "vue-router" ||
		mod == "pinia" ||
		mod == "nuxt" ||
		_str_has_prefix(mod, "nuxt/") ||
		mod == "#imports" ||
		mod == "svelte" ||
		_str_has_prefix(mod, "svelte/") ||
		_str_has_prefix(mod, "@angular/")
}

@(private = "file", require_results)
_import_lit_utf8 :: #force_inline proc "contextless" (lit: ^ast.String_Literal) -> (string, bool) {
	if lit == nil || .Has_Lone_Surrogate in lit.flags {
		return "", false
	}
	return str.js_str_as_utf8(lit.value)
}

// Zero-alloc O(top-level statements) check matching `packages/lint/react/react.odin`.
// Returns true iff `prog` imports a non-React JSX framework (SolidJS, Vue/Nuxt, Svelte, Angular)
// without also importing React/Preact.
@(private = "file", require_results)
_file_uses_other_jsx_framework_without_react :: proc "contextless" (prog: ^ast.Program) -> bool {
	if prog == nil {
		return false
	}
	has_other := false
	for stmt in prog.body {
		mod_lit: ^ast.String_Literal
		#partial switch s in stmt {
		case ^ast.Import_Declaration:
			if s != nil {
				mod_lit = s.source
			}
		case ^ast.Ts_Import_Equals_Declaration:
			if s != nil {
				if ext, ok := s.module_reference.(^ast.Ts_External_Module_Reference); ok && ext != nil {
					mod_lit = ext.expression
				}
			}
		}
		if mod_lit == nil {
			continue
		}
		if mod, ok := _import_lit_utf8(mod_lit); ok {
			if _is_react_jsx_module(mod) {
				return false
			}
			if _is_other_jsx_framework_module(mod) {
				has_other = true
			}
		}
	}
	return has_other
}

@(private = "file", require_results)
_file_eligible_for_react_leaked_cond :: #force_inline proc "contextless" (meta: program.Program_File_Meta) -> bool {
	return _file_has_jsx(meta) && !_file_uses_other_jsx_framework_without_react(meta.prog)
}

@(private = "file", require_results)
_has_eligible_files :: proc(prog: ^program.Program, include_non_jsx: bool) -> bool {
	for meta in prog.files {
		if !_is_eligible_user_file(meta) {
			continue
		}
		if include_non_jsx || _file_eligible_for_react_leaked_cond(meta) {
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
		en_no_constant_cond   = lint_core.rule_enabled(rules, .No_Constant_Condition),
		en_react_leaked_cond =
			lint_core.rule_enabled(rules, .React_No_Leaked_Conditional_Rendering) &&
			_file_has_jsx(meta) &&
			!_file_uses_other_jsx_framework_without_react(meta.prog),
	}
	if !(ctx.en_floating_promises ||
		ctx.en_misused_promises ||
		ctx.en_await_thenable ||
		ctx.en_unnecessary_cond ||
		ctx.en_switch_exhaustive ||
		ctx.en_base_to_string ||
		ctx.en_return_await ||
		ctx.en_unnecessary_assert ||
		ctx.en_react_leaked_cond) {
		return
	}
	defer if ctx.has_overflow {
		delete(ctx.fn_overflow)
	}
	defer if cap(ctx.closure_mutated_syms) > 0 {
		delete(ctx.closure_mutated_syms)
	}
	defer if cap(ctx.closure_mutated_prop_roots) > 0 {
		delete(ctx.closure_mutated_prop_roots)
	}
	defer if cap(ctx.closure_mutated_this_spans) > 0 {
		delete(ctx.closure_mutated_this_spans)
	}
	defer if cap(ctx.svelte_derived_bindings) > 0 {
		delete(ctx.svelte_derived_bindings)
	}
	defer if cap(ctx.unchecked_index_syms) > 0 {
		delete(ctx.unchecked_index_syms)
	}
	defer if cap(ctx.annotated_nullable_syms) > 0 {
		delete(ctx.annotated_nullable_syms)
	}
	defer if cap(ctx.uninit_var_syms) > 0 {
		delete(ctx.uninit_var_syms)
	}
	defer if cap(ctx.def_assign_ranges) > 0 {
		delete(ctx.def_assign_ranges)
	}

	if meta.user_data != nil {
		if meta.user_data_host == .Svelte {
			ctx.svelte_data = (^svelte_check.Svelte_File_Data)(meta.user_data)
		} else if meta.user_data_host == .Astro {
			ctx.astro_data = (^astro_check.Astro_File_Data)(meta.user_data)
		}
	}

	if ctx.en_unnecessary_cond || ctx.en_unnecessary_assert {
		_collect_closure_mutated_syms(&ctx, meta.prog, wctx)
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
_in_async_after_await :: proc "contextless" (ctx: ^_Lint_Ctx) -> bool {
	if top, ok := _fn_top(ctx); ok {
		return top.is_async && top.has_seen_await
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
		if n != nil && ctx.en_misused_promises {
			_check_misused_promise_var_decl(ctx, n)
		}

	case ^ast.Property_Definition:
		if n != nil && ctx.en_misused_promises {
			_check_misused_promise_prop_def(ctx, n)
		}

	case ^ast.Jsx_Element:
		if n != nil {
			if ctx.en_misused_promises {
				_check_misused_promise_jsx_element(ctx, n)
			}
			if ctx.en_react_leaked_cond {
				_check_react_leaked_cond_children(ctx, n.children)
			}
		}

	case ^ast.Jsx_Fragment:
		if n != nil && ctx.en_react_leaked_cond {
			_check_react_leaked_cond_children(ctx, n.children)
		}

	case ^ast.Class_Node:
		if n != nil && (.Declare in n.flags) {
			return .Skip_Children
		}
		if n != nil && ctx.en_misused_promises {
			_check_misused_promise_class_implements(ctx, n)
		}

	case ^ast.Function_Node:
		if n == nil || (.Declare in n.flags) || n.body == nil {
			return .Skip_Children
		}
		_fn_push(ctx, _Fn_Frame{
			is_async         = .Async in n.flags,
			fn_span          = n.span,
			return_type_node = n.return_type,
		})

	case ^ast.Arrow_Function_Expr:
		if n == nil {
			return .Skip_Children
		}
		_fn_push(ctx, _Fn_Frame{
			is_async         = .Async in n.flags,
			fn_span          = n.span,
			return_type_node = n.return_type,
		})
		if ctx.en_return_await && (.Async in n.flags) {
			if body_e, is_expr := n.body.(ast.Expr); is_expr && body_e != nil {
				_check_return_await_arrow_expr(ctx, body_e)
			}
		}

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
		if n != nil {
			if ctx.en_floating_promises {
				if n.init != nil {
					if init_e, is_expr := n.init.(ast.Expr); is_expr {
						_check_floating_expr(ctx, init_e)
					}
				}
				if n.update != nil {
					_check_floating_expr(ctx, n.update)
				}
			}
			if n.test != nil {
				if ctx.en_misused_promises {
					_check_misused_promise_cond(ctx, n.test)
				}
				if ctx.en_unnecessary_cond {
					_check_unnecessary_cond_expr(ctx, n.test, true)
				}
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
					_check_unnecessary_cond_expr(ctx, n.left, false, is_logical_lhs = true)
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
			_check_await_thenable(ctx, wctx, n)
		}

	case ^ast.Object_Expr:
		if n != nil && ctx.en_misused_promises {
			_check_misused_promise_object_spreads(ctx, n)
		}

	case ^ast.Ts_Satisfies_Expr:
		if n != nil && ctx.en_misused_promises {
			_check_misused_promise_satisfies(ctx, n)
		}

	case ^ast.Return_Stmt:
		if n != nil {
			if ctx.en_return_await {
				_check_return_await(ctx, wctx, n)
			}
			if ctx.en_misused_promises {
				_check_misused_promise_return(ctx, n)
			}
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
		if n != nil {
			if n.op == .Addition && ctx.en_base_to_string {
				_check_base_to_string_binary(ctx, n)
			}
			if ctx.en_unnecessary_cond {
				_check_unnecessary_binary_nullish_cmp(ctx, n)
			}
		}

	case ^ast.Assignment_Expr:
		if n != nil {
			if n.op == .Addition && ctx.en_base_to_string {
				_check_base_to_string_assign(ctx, n)
			}
			if n.op == .Assign && ctx.en_misused_promises {
				_check_misused_promise_assign(ctx, n)
			}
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
			_check_unnecessary_type_assertion(ctx, wctx, n)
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
	case ^ast.Await_Expr:
		if n != nil {
			if top, ok := _fn_top(ctx); ok && top.is_async {
				top.has_seen_await = true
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
	if has_fix {
		single := [1]diag.Fix_Edit{fix_edit}
		_emit_rule_diag_edits(ctx, rule_id, span, expected, found, hint, single[:], fix_safety)
	} else {
		_emit_rule_diag_edits(ctx, rule_id, span, expected, found, hint, nil, fix_safety)
	}
}

@(private = "package")
@(cold)
_emit_rule_diag_multi :: #force_no_inline proc(
	ctx: ^_Lint_Ctx,
	rule_id: lint_core.Rule_Id,
	span: sp.Span,
	expected: string,
	found: string,
	hint: string,
	edits: []diag.Fix_Edit,
	fix_safety: diag.Fix_Safety = .Safe,
) {
	_emit_rule_diag_edits(ctx, rule_id, span, expected, found, hint, edits, fix_safety)
}

@(private = "file")
@(cold)
_emit_rule_diag_edits :: proc(
	ctx: ^_Lint_Ctx,
	rule_id: lint_core.Rule_Id,
	span: sp.Span,
	expected: string,
	found: string,
	hint: string,
	edits: []diag.Fix_Edit,
	fix_safety: diag.Fix_Safety,
) {
	sev, ok := lint_core.to_diag_severity(lint_core.rule_severity(ctx.rules, rule_id))
	if !ok {
		return
	}
	meta := lint_core.ALL_RULES[rule_id]

	out_span := span

	// Remap virtual TypeScript diagnostic span back to original `.svelte` / `.astro` host coordinates.
	if ctx.svelte_data != nil {
		if svelte_check.span_map_is_ignored(&ctx.svelte_data.span_map, span) {
			return
		}
		mapped, mapped_ok := svelte_check.span_map_to_original(&ctx.svelte_data.span_map, span)
		if !mapped_ok {
			return
		}
		out_span = mapped
	} else if ctx.astro_data != nil {
		if astro_check.span_map_is_ignored(&ctx.astro_data.span_map, span) {
			return
		}
		mapped, mapped_ok := astro_check.span_map_to_original(&ctx.astro_data.span_map, span)
		if !mapped_ok {
			return
		}
		out_span = mapped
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

	// Hoist edit buffers and defer to procedure scope so they stay live across `diag.bag_push`.
	inline_buf: [8]diag.Fix_Edit = ---
	heap_buf: []diag.Fix_Edit
	defer if len(heap_buf) > 0 {
		delete(heap_buf, ctx.work_alloc)
	}

	if len(edits) > 0 {
		dst: []diag.Fix_Edit
		if len(edits) <= len(inline_buf) {
			// Safe: `inline_buf` lives until procedure return and `local_bag.owns_cloned_strings`
			// synchronously deep-clones `dst` inside `bag_push`.
			dst = ([^]diag.Fix_Edit)(rawptr(&inline_buf[0]))[:len(edits)]
		} else {
			alloc_buf, alloc_err := make([]diag.Fix_Edit, len(edits), ctx.work_alloc)
			if alloc_err == .None {
				heap_buf = alloc_buf
				dst = alloc_buf
			}
		}

		if len(dst) == len(edits) {
			edits_ok := false
			if ctx.svelte_data != nil {
				edits_ok = _remap_fix_edits_svelte(&ctx.svelte_data.span_map, edits, dst)
			} else if ctx.astro_data != nil {
				edits_ok = _remap_fix_edits_astro(&ctx.astro_data.span_map, edits, dst)
			} else {
				edits_ok = _validate_plain_fix_edits(edits, dst)
			}
			if edits_ok {
				diag.diag_set_fixes(&d, dst, fix_safety)
			}
		}
	}

	diag.bag_push(ctx.bag, d)
}

// =============================================================================
// Closure-Mutated Symbol Pre-Scan (FP guard for `ts/no-unnecessary-condition`)
// =============================================================================

@(private = "file")
_Closure_Decl_Info :: struct {
	fn_id:    u32,
	is_const: bool,
}

@(private = "file")
_Closure_Write :: struct {
	sym:         binder.Symbol_Id,
	fn_id:       u32,
	is_prop_mut: bool,
}

@(private = "file")
_Closure_Scan_Ctx :: struct {
	chk:                     ^checker.Checker,
	file_id:                 binder.File_Id,
	alloc:                   mem.Allocator,
	is_svelte:               bool,
	fn_id_stack:             [dynamic; 64]u32,
	fn_span_stack:           [dynamic; 64]sp.Span,
	class_span_stack:        [dynamic; 16]sp.Span,
	next_fn_id:              u32,
	cond_depth:              u32,
	arrow_depth:             int,
	decl_fn_map:             map[binder.Symbol_Id]_Closure_Decl_Info,
	pending_writes:          [dynamic]_Closure_Write,
	closure_this_mut_spans:  ^[dynamic]sp.Span,
	derived_bindings:        ^[dynamic]_Derived_Binding,
	unchecked_index_syms:    ^[dynamic]binder.Symbol_Id,
	annotated_nullable_syms: ^[dynamic]binder.Symbol_Id,
	uninit_var_syms:         ^[dynamic]binder.Symbol_Id,
	def_assign_ranges:       ^[dynamic]_Def_Assign_Range,
}

@(private = "file")
_append_unique_sym :: proc(arr: ^[dynamic]binder.Symbol_Id, sym: binder.Symbol_Id, alloc: mem.Allocator) {
	if arr == nil || sym == binder.SYMBOL_ID_NONE {
		return
	}
	for existing in arr^ {
		if existing == sym {
			return
		}
	}
	if arr.allocator.procedure == nil {
		arr^ = make([dynamic]binder.Symbol_Id, 0, 8, alloc)
	}
	_, _ = append(arr, sym)
}

@(private = "file")
_collect_closure_mutated_syms :: proc(ctx: ^_Lint_Ctx, prog: ^ast.Program, wctx: ^ast.Walk_Ctx) {
	if prog == nil || ctx.chk == nil || ctx.chk.pb == nil {
		return
	}
	decl_map, merr := make(map[binder.Symbol_Id]_Closure_Decl_Info, 32, ctx.work_alloc)
	if merr != .None {
		return
	}
	defer delete(decl_map)

	pending_writes, werr := make([dynamic]_Closure_Write, 0, 16, ctx.work_alloc)
	if werr != .None {
		return
	}
	defer delete(pending_writes)

	scan := _Closure_Scan_Ctx{
		chk                     = ctx.chk,
		file_id                 = ctx.file_id,
		alloc                   = ctx.work_alloc,
		is_svelte               = ctx.svelte_data != nil,
		next_fn_id              = 1,
		decl_fn_map             = decl_map,
		pending_writes          = pending_writes,
		closure_this_mut_spans  = &ctx.closure_mutated_this_spans,
		derived_bindings        = &ctx.svelte_derived_bindings,
		unchecked_index_syms    = &ctx.unchecked_index_syms,
		annotated_nullable_syms = &ctx.annotated_nullable_syms,
		uninit_var_syms         = &ctx.uninit_var_syms,
		def_assign_ranges       = &ctx.def_assign_ranges,
	}
	defer {
		decl_map = scan.decl_fn_map
		pending_writes = scan.pending_writes
	}
	append(&scan.fn_id_stack, u32(0)) // top-level module scope = 0
	append(&scan.fn_span_stack, sp.Span{})

	wctx.user_data = &scan
	visitor := ast.Visitor{
		enter_node = _closure_scan_enter,
		leave_node = _closure_scan_leave,
	}
	ast.walk_program(prog, &visitor, wctx)

	// Resolve all recorded writes against the complete declaration table so hoisted functions
	// and forward-referenced `let` bindings are handled accurately in a single AST pass.
	for w in scan.pending_writes {
		decl, has_decl := scan.decl_fn_map[w.sym]
		if !has_decl || decl.fn_id == w.fn_id {
			continue
		}
		if w.is_prop_mut {
			_append_unique_sym(&ctx.closure_mutated_prop_roots, w.sym, ctx.work_alloc)
		} else if !decl.is_const {
			_append_unique_sym(&ctx.closure_mutated_syms, w.sym, ctx.work_alloc)
		}
	}
}

@(private = "file", require_results)
_closure_scan_cur_fn :: #force_inline proc "contextless" (s: ^_Closure_Scan_Ctx) -> u32 {
	if len(s.fn_id_stack) == 0 {
		return 0
	}
	return s.fn_id_stack[len(s.fn_id_stack) - 1]
}

@(private = "file", require_results)
_closure_scan_cur_fn_span :: #force_inline proc "contextless" (s: ^_Closure_Scan_Ctx) -> sp.Span {
	if len(s.fn_span_stack) == 0 {
		return {}
	}
	return s.fn_span_stack[len(s.fn_span_stack) - 1]
}

@(private = "file")
_closure_scan_record_this_prop_mut :: proc(s: ^_Closure_Scan_Ctx, obj: ast.Expr) {
	if s == nil || s.closure_this_mut_spans == nil {
		return
	}
	if (s.arrow_depth > 0 || len(s.fn_id_stack) >= 3) && _member_root_is_this(obj) {
		scope_sp: sp.Span
		if len(s.class_span_stack) > 0 {
			scope_sp = s.class_span_stack[len(s.class_span_stack) - 1]
		} else if len(s.fn_span_stack) > 1 {
			scope_sp = s.fn_span_stack[1]
		} else {
			scope_sp = sp.Span{start = 0, end = max(u32)}
		}
		if !sp.is_valid(scope_sp) {
			scope_sp = sp.Span{start = 0, end = max(u32)}
		}
		for existing in s.closure_this_mut_spans^ {
			if existing == scope_sp {
				return
			}
		}
		if s.closure_this_mut_spans.allocator.procedure == nil {
			s.closure_this_mut_spans^ = make([dynamic]sp.Span, 0, 4, s.alloc)
		}
		_, _ = append(s.closure_this_mut_spans, scope_sp)
	}
}

// Return true iff `raw_expr` is a member chain rooted at `this` (e.g. `this.open`, `this.state.val`).
@(private = "file", require_results)
_member_root_is_this :: proc "contextless" (raw_expr: ast.Expr, depth: int = 0) -> bool {
	if raw_expr == nil || depth >= 16 {
		return false
	}
	inner := ast.expr_without_parens(raw_expr)
	if inner == nil {
		return false
	}
	#partial switch e in inner {
	case ^ast.This_Expr:
		return e != nil
	case ^ast.Static_Member_Expr:
		return _member_root_is_this(e.object, depth + 1) if e != nil else false
	case ^ast.Computed_Member_Expr:
		return _member_root_is_this(e.object, depth + 1) if e != nil else false
	case ^ast.Private_Field_Expr:
		return _member_root_is_this(e.object, depth + 1) if e != nil else false
	case ^ast.Ts_Non_Null_Expr:
		return _member_root_is_this(e.expression, depth + 1) if e != nil else false
	case ^ast.Ts_As_Expr:
		return _member_root_is_this(e.expression, depth + 1) if e != nil else false
	case ^ast.Ts_Satisfies_Expr:
		return _member_root_is_this(e.expression, depth + 1) if e != nil else false
	case ^ast.Ts_Type_Assertion:
		return _member_root_is_this(e.expression, depth + 1) if e != nil else false
	case ^ast.Chain_Expr:
		if e != nil {
			#partial switch ce in e.expression {
			case ^ast.Static_Member_Expr:
				return _member_root_is_this(ce.object, depth + 1) if ce != nil else false
			case ^ast.Computed_Member_Expr:
				return _member_root_is_this(ce.object, depth + 1) if ce != nil else false
			case ^ast.Private_Field_Expr:
				return _member_root_is_this(ce.object, depth + 1) if ce != nil else false
			case ^ast.Ts_Non_Null_Expr:
				return _member_root_is_this(ce.expression, depth + 1) if ce != nil else false
			}
		}
	}
	return false
}

@(private = "file")
_closure_scan_record_pattern :: proc(s: ^_Closure_Scan_Ctx, pat: ast.Binding_Pattern, fn_id: u32, is_const: bool) {
	if pat == nil {
		return
	}
	switch p in pat {
	case ^ast.Binding_Ident:
		if p != nil && len(p.name) > 0 {
			if atom, ok := _lookup_atom(s.chk, p.name); ok {
				sym_id := binder.resolve_name(s.chk.pb, s.file_id, p.id, atom, binder.SYMBOL_VALUE_MASK)
				if sym_id != binder.SYMBOL_ID_NONE {
					s.decl_fn_map[binder.get_canonical_symbol(s.chk.pb, sym_id)] = _Closure_Decl_Info{
						fn_id    = fn_id,
						is_const = is_const,
					}
				}
			}
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				_closure_scan_record_pattern(s, prop.value, fn_id, is_const)
			}
			if p.rest != nil {
				_closure_scan_record_pattern(s, p.rest.argument, fn_id, is_const)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(ast.Binding_Pattern); ok {
					_closure_scan_record_pattern(s, bp, fn_id, is_const)
				}
			}
			if p.rest != nil {
				_closure_scan_record_pattern(s, p.rest.argument, fn_id, is_const)
			}
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			_closure_scan_record_pattern(s, p.left, fn_id, is_const)
		}
	case ^ast.Invalid_Binding:
	}
}

@(private = "file")
_closure_scan_record_write :: proc(s: ^_Closure_Scan_Ctx, id: ^ast.Ident_Ref, is_prop_mut: bool) {
	if id == nil || len(id.name) == 0 {
		return
	}
	cur_fn := _closure_scan_cur_fn(s)
	if cur_fn == 0 {
		return
	}
	atom, ok := _lookup_atom(s.chk, id.name)
	if !ok {
		return
	}
	sym_id := binder.resolve_name(s.chk.pb, s.file_id, id.id, atom, binder.SYMBOL_VALUE_MASK)
	if sym_id == binder.SYMBOL_ID_NONE {
		return
	}
	canon := binder.get_canonical_symbol(s.chk.pb, sym_id)
	_, _ = append(&s.pending_writes, _Closure_Write{
		sym         = canon,
		fn_id       = cur_fn,
		is_prop_mut = is_prop_mut,
	})
}

// Unwrap member chains and TS assertion wrappers to find the root `Ident_Ref` of a property mutation.
@(private = "file", require_results)
_member_root_ident :: proc "contextless" (raw_expr: ast.Expr, depth: int = 0) -> ^ast.Ident_Ref {
	if raw_expr == nil || depth >= 16 {
		return nil
	}
	inner := ast.expr_without_parens(raw_expr)
	if inner == nil {
		return nil
	}
	#partial switch e in inner {
	case ^ast.Ident_Ref:
		return e
	case ^ast.Static_Member_Expr:
		return _member_root_ident(e.object, depth + 1) if e != nil else nil
	case ^ast.Computed_Member_Expr:
		return _member_root_ident(e.object, depth + 1) if e != nil else nil
	case ^ast.Private_Field_Expr:
		return _member_root_ident(e.object, depth + 1) if e != nil else nil
	case ^ast.Ts_Non_Null_Expr:
		return _member_root_ident(e.expression, depth + 1) if e != nil else nil
	case ^ast.Ts_As_Expr:
		return _member_root_ident(e.expression, depth + 1) if e != nil else nil
	case ^ast.Ts_Satisfies_Expr:
		return _member_root_ident(e.expression, depth + 1) if e != nil else nil
	case ^ast.Ts_Type_Assertion:
		return _member_root_ident(e.expression, depth + 1) if e != nil else nil
	case ^ast.Chain_Expr:
		if e != nil {
			#partial switch ce in e.expression {
			case ^ast.Static_Member_Expr:
				return _member_root_ident(ce.object, depth + 1) if ce != nil else nil
			case ^ast.Computed_Member_Expr:
				return _member_root_ident(ce.object, depth + 1) if ce != nil else nil
			case ^ast.Private_Field_Expr:
				return _member_root_ident(ce.object, depth + 1) if ce != nil else nil
			case ^ast.Ts_Non_Null_Expr:
				return _member_root_ident(ce.expression, depth + 1) if ce != nil else nil
			}
		}
	}
	return nil
}

@(private = "file")
_closure_scan_record_expr_write :: proc(s: ^_Closure_Scan_Ctx, raw_expr: ast.Expr, depth: int = 0) {
	if raw_expr == nil || depth >= 16 {
		return
	}
	inner := ast.expr_without_parens(raw_expr)
	if inner == nil {
		return
	}
	#partial switch e in inner {
	case ^ast.Ident_Ref:
		_closure_scan_record_write(s, e, is_prop_mut = false)
	case ^ast.Static_Member_Expr:
		if e != nil {
			if root := _member_root_ident(e.object); root != nil {
				_closure_scan_record_write(s, root, is_prop_mut = true)
			} else {
				_closure_scan_record_this_prop_mut(s, e.object)
			}
		}
	case ^ast.Computed_Member_Expr:
		if e != nil {
			if root := _member_root_ident(e.object); root != nil {
				_closure_scan_record_write(s, root, is_prop_mut = true)
			} else {
				_closure_scan_record_this_prop_mut(s, e.object)
			}
		}
	case ^ast.Private_Field_Expr:
		if e != nil {
			if root := _member_root_ident(e.object); root != nil {
				_closure_scan_record_write(s, root, is_prop_mut = true)
			} else {
				_closure_scan_record_this_prop_mut(s, e.object)
			}
		}
	case ^ast.Ts_As_Expr:
		if e != nil {
			_closure_scan_record_expr_write(s, e.expression, depth + 1)
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			_closure_scan_record_expr_write(s, e.expression, depth + 1)
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			_closure_scan_record_expr_write(s, e.expression, depth + 1)
		}
	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_closure_scan_record_expr_write(s, e.expression, depth + 1)
		}
	}
}

@(private = "file")
_closure_scan_record_simple_target :: proc(s: ^_Closure_Scan_Ctx, target: ast.Simple_Assign_Target) {
	switch t in target {
	case ^ast.Ident_Ref:
		_closure_scan_record_write(s, t, is_prop_mut = false)
	case ^ast.Static_Member_Expr:
		if t != nil {
			if root := _member_root_ident(t.object); root != nil {
				_closure_scan_record_write(s, root, is_prop_mut = true)
			} else {
				_closure_scan_record_this_prop_mut(s, t.object)
			}
		}
	case ^ast.Computed_Member_Expr:
		if t != nil {
			if root := _member_root_ident(t.object); root != nil {
				_closure_scan_record_write(s, root, is_prop_mut = true)
			} else {
				_closure_scan_record_this_prop_mut(s, t.object)
			}
		}
	case ^ast.Private_Field_Expr:
		if t != nil {
			if root := _member_root_ident(t.object); root != nil {
				_closure_scan_record_write(s, root, is_prop_mut = true)
			} else {
				_closure_scan_record_this_prop_mut(s, t.object)
			}
		}
	case ^ast.Ts_As_Expr:
		if t != nil {
			_closure_scan_record_expr_write(s, t.expression)
		}
	case ^ast.Ts_Satisfies_Expr:
		if t != nil {
			_closure_scan_record_expr_write(s, t.expression)
		}
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			_closure_scan_record_expr_write(s, t.expression)
		}
	case ^ast.Ts_Type_Assertion:
		if t != nil {
			_closure_scan_record_expr_write(s, t.expression)
		}
	case ^ast.Invalid_Expr:
	}
}

@(private = "file")
_closure_scan_record_assign_target :: proc(s: ^_Closure_Scan_Ctx, target: ast.Assign_Target, depth: int = 0) {
	if depth >= 16 {
		return
	}
	switch t in target {
	case ^ast.Ident_Ref:
		_closure_scan_record_write(s, t, is_prop_mut = false)
	case ^ast.Static_Member_Expr:
		if t != nil {
			if root := _member_root_ident(t.object); root != nil {
				_closure_scan_record_write(s, root, is_prop_mut = true)
			} else {
				_closure_scan_record_this_prop_mut(s, t.object)
			}
		}
	case ^ast.Computed_Member_Expr:
		if t != nil {
			if root := _member_root_ident(t.object); root != nil {
				_closure_scan_record_write(s, root, is_prop_mut = true)
			} else {
				_closure_scan_record_this_prop_mut(s, t.object)
			}
		}
	case ^ast.Private_Field_Expr:
		if t != nil {
			if root := _member_root_ident(t.object); root != nil {
				_closure_scan_record_write(s, root, is_prop_mut = true)
			} else {
				_closure_scan_record_this_prop_mut(s, t.object)
			}
		}
	case ^ast.Ts_As_Expr:
		if t != nil {
			_closure_scan_record_expr_write(s, t.expression)
		}
	case ^ast.Ts_Satisfies_Expr:
		if t != nil {
			_closure_scan_record_expr_write(s, t.expression)
		}
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			_closure_scan_record_expr_write(s, t.expression)
		}
	case ^ast.Ts_Type_Assertion:
		if t != nil {
			_closure_scan_record_expr_write(s, t.expression)
		}
	case ^ast.Object_Assign_Target:
		if t != nil {
			for prop in t.properties {
				switch pp in prop {
				case ^ast.Assign_Target_Property_Ident:
					if pp != nil {
						_closure_scan_record_write(s, pp.binding, is_prop_mut = false)
					}
				case ^ast.Assign_Target_Property_Property:
					if pp != nil {
						switch b in pp.binding {
						case ^ast.Assign_Target_With_Default:
							if b != nil {
								_closure_scan_record_assign_target(s, b.binding, depth + 1)
							}
						case ast.Assign_Target:
							_closure_scan_record_assign_target(s, b, depth + 1)
						}
					}
				}
			}
			if t.rest != nil {
				_closure_scan_record_assign_target(s, t.rest.target, depth + 1)
			}
		}
	case ^ast.Array_Assign_Target:
		if t != nil {
			for elem in t.elements {
				#partial switch el in elem {
				case ^ast.Assign_Target_With_Default:
					if el != nil {
						_closure_scan_record_assign_target(s, el.binding, depth + 1)
					}
				case ast.Assign_Target:
					_closure_scan_record_assign_target(s, el, depth + 1)
				}
			}
			if t.rest != nil {
				_closure_scan_record_assign_target(s, t.rest.target, depth + 1)
			}
		}
	case ^ast.Invalid_Expr:
	}
}

@(private = "file")
_closure_scan_record_svelte_derived :: proc(s: ^_Closure_Scan_Ctx, vd: ^ast.Variable_Declarator) {
	if !s.is_svelte || vd == nil || vd.init == nil || s.derived_bindings == nil {
		return
	}
	bi, is_bi := vd.binding.(^ast.Binding_Ident)
	if !is_bi || bi == nil || len(bi.name) == 0 {
		return
	}
	init_inner := ast.expr_without_parens(vd.init)
	call, is_call := init_inner.(^ast.Call_Expr)
	if !is_call || call == nil || len(call.arguments) != 1 {
		return
	}
	callee_id, is_id := ast.expr_without_parens(call.callee).(^ast.Ident_Ref)
	if !is_id || callee_id == nil || callee_id.name != "$derived" {
		return
	}
	arg_expr, ok_arg := ast.argument_as_expr(call.arguments[0])
	if !ok_arg || arg_expr == nil {
		return
	}
	atom, ok_atom := _lookup_atom(s.chk, bi.name)
	if !ok_atom {
		return
	}
	sym_id := binder.resolve_name(s.chk.pb, s.file_id, bi.id, atom, binder.SYMBOL_VALUE_MASK)
	if sym_id == binder.SYMBOL_ID_NONE {
		return
	}
	canon := binder.get_canonical_symbol(s.chk.pb, sym_id)
	if s.derived_bindings.allocator.procedure == nil {
		s.derived_bindings^ = make([dynamic]_Derived_Binding, 0, 8, s.alloc)
	}
	_, _ = append(s.derived_bindings, _Derived_Binding{sym = canon, expr = arg_expr})
}

@(private = "file")
_closure_scan_enter :: proc(wctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
	s := (^_Closure_Scan_Ctx)(wctx.user_data)
	if s == nil {
		return .Stop
	}
	#partial switch n in node {
	case ^ast.Ts_Interface_Declaration, ^ast.Ts_Type_Alias_Declaration:
		return .Skip_Children
	case ^ast.Class_Node:
		if n == nil || (.Declare in n.flags) {
			return .Skip_Children
		}
		if len(s.class_span_stack) < cap(s.class_span_stack) {
			append(&s.class_span_stack, n.span)
		}
	case ^ast.Function_Node:
		if n == nil || (.Declare in n.flags) || n.body == nil {
			return .Skip_Children
		}
		if len(s.fn_id_stack) < cap(s.fn_id_stack) {
			fid := s.next_fn_id
			s.next_fn_id += 1
			append(&s.fn_id_stack, fid)
			append(&s.fn_span_stack, n.span)
		}
		if n.params != nil {
			fid := _closure_scan_cur_fn(s)
			for &item in n.params.items {
				_closure_scan_record_pattern(s, item.pattern, fid, is_const = false)
			}
		}
	case ^ast.Arrow_Function_Expr:
		if n == nil {
			return .Skip_Children
		}
		s.arrow_depth += 1
		if len(s.fn_id_stack) < cap(s.fn_id_stack) {
			fid := s.next_fn_id
			s.next_fn_id += 1
			append(&s.fn_id_stack, fid)
			append(&s.fn_span_stack, n.span)
		}
		if n.params != nil {
			fid := _closure_scan_cur_fn(s)
			for &item in n.params.items {
				_closure_scan_record_pattern(s, item.pattern, fid, is_const = false)
			}
		}
	case ^ast.Catch_Clause:
		if n != nil && n.param != nil {
			_closure_scan_record_pattern(s, n.param.pattern, _closure_scan_cur_fn(s), is_const = false)
		}
	case ^ast.If_Stmt, ^ast.Switch_Stmt, ^ast.While_Stmt, ^ast.Do_While_Stmt, ^ast.For_Stmt, ^ast.Try_Stmt, ^ast.Conditional_Expr, ^ast.Logical_Expr:
		s.cond_depth += 1
	case ^ast.Variable_Declaration:
		if n != nil && !n.declare {
			fid := _closure_scan_cur_fn(s)
			is_const := n.kind == .Const
			is_var := n.kind == .Var
			is_for_loop_head := false
			if parent, has_p := ast.walk_ctx_parent(wctx); has_p {
				#partial switch p in parent {
				case ^ast.For_In_Stmt:
					if p != nil {
						if decl, ok := p.left.(^ast.Variable_Declaration); ok && decl == n {
							is_for_loop_head = true
						}
					}
				case ^ast.For_Of_Stmt:
					if p != nil {
						if decl, ok := p.left.(^ast.Variable_Declaration); ok && decl == n {
							is_for_loop_head = true
						}
					}
				}
			}
			decl_scope_end, has_decl_scope := _closure_scan_stmt_scope_end(wctx, 0)
			for &vd in n.declarations {
				_closure_scan_record_pattern(s, vd.binding, fid, is_const)
				if s.is_svelte {
					_closure_scan_record_svelte_derived(s, &vd)
				}
				if !is_const && !is_for_loop_head {
					if vd.init == nil {
						_closure_scan_record_uninit_var(s, &vd)
					} else if is_var && s.cond_depth > 0 {
						// Hoisted `var` initialized inside a conditional/loop/try/switch block is
						// NOT definitely assigned outside that block; mark it uninit and record
						// its definite-assign dominance ONLY within the enclosing block/case.
						_closure_scan_record_uninit_var(s, &vd)
						if has_decl_scope {
							if bi, is_bi := vd.binding.(^ast.Binding_Ident); is_bi && bi != nil {
								_closure_scan_record_def_assign_binding(s, bi, vd.span.end, decl_scope_end)
							}
						}
					}
				}
				_closure_scan_record_var_fp_guards(s, &vd)
			}
		}
	case ^ast.Assignment_Expr:
		if n != nil {
			_closure_scan_record_assign_target(s, n.left)
			if n.op == .Assign {
				if id, is_id := n.left.(^ast.Ident_Ref); is_id && id != nil {
					if scope_end, is_dom := _closure_scan_assign_scope_end(wctx, n); is_dom {
						_closure_scan_mark_definite_assign(s, id, n.span.end, scope_end)
					}
				}
				if !s.chk.opts.no_unchecked_indexed_access && n.right != nil {
					_closure_scan_record_assign_unchecked(s, n.left, n.right)
				}
			}
		}
	case ^ast.Update_Expr:
		if n != nil {
			_closure_scan_record_simple_target(s, n.argument)
		}
	case ^ast.Unary_Expr:
		if n != nil && n.op == .Delete {
			if root := _member_root_ident(n.argument); root != nil {
				_closure_scan_record_write(s, root, is_prop_mut = true)
			} else {
				_closure_scan_record_this_prop_mut(s, n.argument)
			}
		}
	case ^ast.For_In_Stmt:
		s.cond_depth += 1
		if n != nil {
			if target, is_target := n.left.(ast.Assign_Target); is_target {
				_closure_scan_record_assign_target(s, target)
			}
		}
	case ^ast.For_Of_Stmt:
		s.cond_depth += 1
		if n != nil {
			if target, is_target := n.left.(ast.Assign_Target); is_target {
				_closure_scan_record_assign_target(s, target)
			}
		}
	}
	return .Continue
}

@(private = "file")
_closure_scan_leave :: proc(wctx: ^ast.Walk_Ctx, node: ast.Ast_Node) {
	s := (^_Closure_Scan_Ctx)(wctx.user_data)
	if s == nil {
		return
	}
	#partial switch n in node {
	case ^ast.Class_Node:
		if n != nil && (.Declare not_in n.flags) && len(s.class_span_stack) > 0 {
			pop(&s.class_span_stack)
		}
	case ^ast.Function_Node:
		if n != nil && (.Declare not_in n.flags) && n.body != nil && len(s.fn_id_stack) > 1 {
			pop(&s.fn_id_stack)
			if len(s.fn_span_stack) > 1 {
				pop(&s.fn_span_stack)
			}
		}
	case ^ast.Arrow_Function_Expr:
		if n != nil {
			if s.arrow_depth > 0 {
				s.arrow_depth -= 1
			}
			if len(s.fn_id_stack) > 1 {
				pop(&s.fn_id_stack)
			}
			if len(s.fn_span_stack) > 1 {
				pop(&s.fn_span_stack)
			}
		}
	case ^ast.If_Stmt, ^ast.Switch_Stmt, ^ast.While_Stmt, ^ast.Do_While_Stmt, ^ast.For_Stmt, ^ast.For_In_Stmt, ^ast.For_Of_Stmt, ^ast.Try_Stmt, ^ast.Conditional_Expr, ^ast.Logical_Expr:
		if s.cond_depth > 0 {
			s.cond_depth -= 1
		}
	}
}

// Return the end byte offset of the enclosing statement-list scope (`Block_Stmt`, `Switch_Case`,
// or `Program`) at ancestor depth `anc_depth` above the current node, or `ok = false` if the
// statement is not a direct unconditional child of a statement list (e.g. body of braceless `if`).
@(private = "file", require_results)
_closure_scan_stmt_scope_end :: proc "contextless" (wctx: ^ast.Walk_Ctx, anc_depth: int) -> (u32, bool) {
	anc, ok := ast.walk_ctx_ancestor(wctx, anc_depth)
	if !ok {
		return 0, false
	}
	#partial switch s in anc {
	case ^ast.Block_Stmt:
		if s != nil {
			return s.span.end, true
		}
	case ^ast.Function_Body:
		if s != nil {
			return s.span.end, true
		}
	case ^ast.Switch_Case:
		if s != nil {
			return s.span.end, true
		}
	case ^ast.Program:
		if s != nil {
			return s.span.end, true
		}
	case ^ast.Static_Block:
		if s != nil {
			return s.span.end, true
		}
	case ^ast.Ts_Module_Block:
		if s != nil {
			return s.span.end, true
		}
	}
	return 0, false
}

// Return the enclosing scope end offset iff `assign` is an unconditional top-level expression
// statement (`x = expr;`) directly inside a `Block_Stmt`, `Switch_Case`, or `Program`.
@(private = "file", require_results)
_closure_scan_assign_scope_end :: proc "contextless" (wctx: ^ast.Walk_Ctx, assign: ^ast.Assignment_Expr) -> (u32, bool) {
	p0, has_p0 := ast.walk_ctx_ancestor(wctx, 0)
	if !has_p0 {
		return 0, false
	}
	es, is_es := p0.(^ast.Expr_Stmt)
	if !is_es || es == nil || ast.expr_rawptr(es.expression) != rawptr(assign) {
		return 0, false
	}
	return _closure_scan_stmt_scope_end(wctx, 1)
}

@(private = "file")
_closure_scan_record_uninit_var :: proc(s: ^_Closure_Scan_Ctx, vd: ^ast.Variable_Declarator) {
	if s.uninit_var_syms == nil || vd == nil {
		return
	}
	bi, is_bi := vd.binding.(^ast.Binding_Ident)
	if !is_bi || bi == nil || len(bi.name) == 0 {
		return
	}
	atom, ok_atom := _lookup_atom(s.chk, bi.name)
	if !ok_atom {
		return
	}
	sym_id := binder.resolve_name(s.chk.pb, s.file_id, bi.id, atom, binder.SYMBOL_VALUE_MASK)
	if sym_id == binder.SYMBOL_ID_NONE {
		return
	}
	_append_unique_sym(s.uninit_var_syms, binder.get_canonical_symbol(s.chk.pb, sym_id), s.alloc)
}

@(private = "file")
_closure_scan_record_def_assign_sym :: proc(
	s: ^_Closure_Scan_Ctx,
	canon: binder.Symbol_Id,
	assign_end: u32,
	scope_end: u32,
) {
	if s.def_assign_ranges == nil || canon == binder.SYMBOL_ID_NONE || assign_end > scope_end {
		return
	}
	if s.def_assign_ranges.allocator.procedure == nil {
		s.def_assign_ranges^ = make([dynamic]_Def_Assign_Range, 0, 8, s.alloc)
	}
	_, _ = append(s.def_assign_ranges, _Def_Assign_Range{
		sym        = canon,
		fn_span    = _closure_scan_cur_fn_span(s),
		assign_end = assign_end,
		scope_end  = scope_end,
	})
}

@(private = "file")
_closure_scan_record_def_assign_binding :: proc(
	s: ^_Closure_Scan_Ctx,
	bi: ^ast.Binding_Ident,
	assign_end: u32,
	scope_end: u32,
) {
	if bi == nil || len(bi.name) == 0 {
		return
	}
	atom, ok_atom := _lookup_atom(s.chk, bi.name)
	if !ok_atom {
		return
	}
	sym_id := binder.resolve_name(s.chk.pb, s.file_id, bi.id, atom, binder.SYMBOL_VALUE_MASK)
	if sym_id == binder.SYMBOL_ID_NONE {
		return
	}
	_closure_scan_record_def_assign_sym(s, binder.get_canonical_symbol(s.chk.pb, sym_id), assign_end, scope_end)
}

@(private = "file")
_closure_scan_mark_definite_assign :: proc(
	s: ^_Closure_Scan_Ctx,
	id: ^ast.Ident_Ref,
	assign_end: u32,
	scope_end: u32,
) {
	if s.def_assign_ranges == nil || id == nil || len(id.name) == 0 {
		return
	}
	atom, ok_atom := _lookup_atom(s.chk, id.name)
	if !ok_atom {
		return
	}
	sym_id := binder.resolve_name(s.chk.pb, s.file_id, id.id, atom, binder.SYMBOL_VALUE_MASK)
	if sym_id == binder.SYMBOL_ID_NONE {
		return
	}
	_closure_scan_record_def_assign_sym(s, binder.get_canonical_symbol(s.chk.pb, sym_id), assign_end, scope_end)
}

@(private = "file")
_closure_scan_record_binding_ident_unchecked :: proc(s: ^_Closure_Scan_Ctx, bi: ^ast.Binding_Ident) {
	if bi == nil || len(bi.name) == 0 {
		return
	}
	atom, ok_atom := _lookup_atom(s.chk, bi.name)
	if !ok_atom {
		return
	}
	sym_id := binder.resolve_name(s.chk.pb, s.file_id, bi.id, atom, binder.SYMBOL_VALUE_MASK)
	if sym_id == binder.SYMBOL_ID_NONE {
		return
	}
	_append_unique_sym(s.unchecked_index_syms, binder.get_canonical_symbol(s.chk.pb, sym_id), s.alloc)
}

@(private = "file")
_closure_scan_record_ident_ref_unchecked :: proc(s: ^_Closure_Scan_Ctx, id: ^ast.Ident_Ref) {
	if id == nil || len(id.name) == 0 {
		return
	}
	atom, ok_atom := _lookup_atom(s.chk, id.name)
	if !ok_atom {
		return
	}
	sym_id := binder.resolve_name(s.chk.pb, s.file_id, id.id, atom, binder.SYMBOL_VALUE_MASK)
	if sym_id == binder.SYMBOL_ID_NONE {
		return
	}
	_append_unique_sym(s.unchecked_index_syms, binder.get_canonical_symbol(s.chk.pb, sym_id), s.alloc)
}

@(private = "file", require_results)
_resolve_pattern_array_elem_type :: proc(c: ^checker.Checker, pat_t: ct.Type_Id, idx: int) -> ct.Type_Id {
	if c == nil || idx < 0 {
		return ct.TYPE_NONE
	}
	cur := unwrap_query_type(c, pat_t)
	ta := &c.store
	if is_opaque_or_unresolved(ta, cur) {
		return ct.TYPE_NONE
	}
	h := ct.store_header(ta, cur)
	if h == nil {
		return ct.TYPE_NONE
	}
	if h.kind == .Tuple {
		if tup := ct.store_tuple(ta, cur); tup != nil && idx < len(tup.elem_types) {
			return tup.elem_types[idx]
		}
		return ct.TYPE_NONE
	}
	if elem_t, _, ok := checker.get_array_element_type(c, cur); ok {
		return elem_t
	}
	if idx_t, ok := checker.get_index_value_of_type(c, cur, ct.TYPE_NUMBER); ok {
		return idx_t
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_resolve_pattern_object_prop_type :: proc(c: ^checker.Checker, pat_t: ct.Type_Id, prop_name: string) -> ct.Type_Id {
	if c == nil || len(prop_name) == 0 {
		return ct.TYPE_NONE
	}
	cur := unwrap_query_type(c, pat_t)
	if is_opaque_or_unresolved(&c.store, cur) {
		return ct.TYPE_NONE
	}
	if atom, ok := _lookup_atom(c, prop_name); ok {
		if prop, found := checker.get_property_of_type(c, cur, atom); found && prop.type_id != ct.TYPE_NONE {
			return prop.type_id
		}
	}
	if idx_t, ok := checker.get_index_value_of_type(c, cur, ct.TYPE_STRING); ok {
		return idx_t
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_extract_prop_key_name :: proc "contextless" (key: ast.Property_Key, computed: bool) -> string {
	if computed || key == nil {
		return ""
	}
	#partial switch k in key {
	case ^ast.Ident_Name:
		if k != nil {
			return k.name
		}
	case ^ast.String_Literal:
		if k != nil && (.Has_Lone_Surrogate not_in k.flags) {
			if s, ok := str.js_str_as_utf8(k.value); ok {
				return s
			}
		}
	}
	return ""
}

// Recursively record bindings extracted via unchecked array/index-signature destructuring
// (e.g. `const [[cell]] = matrix`, `const { a: { sub } } = rec`, `const { items: [first] } = obj`).
@(private = "file")
_closure_scan_record_pattern_unchecked :: proc(
	s: ^_Closure_Scan_Ctx,
	pat: ast.Binding_Pattern,
	pat_t: ct.Type_Id,
	is_unchecked: bool,
	depth: int = 0,
) {
	if pat == nil || depth >= 8 {
		return
	}
	switch p in pat {
	case ^ast.Binding_Ident:
		if p != nil && is_unchecked {
			_closure_scan_record_binding_ident_unchecked(s, p)
		}
	case ^ast.Assignment_Pattern:
		// Explicit default (`const [first = fallback] = xs`): binding itself is defaulted,
		// so only recurse into nested non-ident patterns (e.g. `const [[cell] = []] = matrix`).
		if p != nil && p.left != nil {
			if _, is_bi := p.left.(^ast.Binding_Ident); !is_bi {
				_closure_scan_record_pattern_unchecked(s, p.left, pat_t, false, depth + 1)
			}
		}
	case ^ast.Array_Pattern:
		if p == nil {
			return
		}
		cur_t := unwrap_query_type(s.chk, pat_t)
		for elem, idx in p.elements {
			bp, is_bp := elem.(ast.Binding_Pattern)
			if !is_bp || bp == nil {
				continue
			}
			elem_unchecked := is_unchecked || !_type_guarantees_index_present(s.chk, cur_t, true, idx, false, "")
			elem_t := _resolve_pattern_array_elem_type(s.chk, cur_t, idx)
			_closure_scan_record_pattern_unchecked(s, bp, elem_t, elem_unchecked, depth + 1)
		}
	case ^ast.Object_Pattern:
		if p == nil {
			return
		}
		cur_t := unwrap_query_type(s.chk, pat_t)
		for &prop in p.properties {
			if prop.value == nil {
				continue
			}
			prop_name := prop.ident_key.name if prop.key == nil else _extract_prop_key_name(prop.key, prop.computed)
			if len(prop_name) == 0 {
				continue
			}
			prop_unchecked := is_unchecked || _type_static_prop_via_index_sig(s.chk, cur_t, prop_name, 0)
			prop_t := _resolve_pattern_object_prop_type(s.chk, cur_t, prop_name)
			_closure_scan_record_pattern_unchecked(s, prop.value, prop_t, prop_unchecked, depth + 1)
		}
	case ^ast.Invalid_Binding:
	}
}

@(private = "file")
_closure_scan_record_assign_target_unchecked :: proc(
	s: ^_Closure_Scan_Ctx,
	target: ast.Assign_Target,
	rhs_t: ct.Type_Id,
	is_unchecked: bool,
	depth: int = 0,
) {
	if depth >= 8 {
		return
	}
	#partial switch t in target {
	case ^ast.Ident_Ref:
		if t != nil && is_unchecked {
			_closure_scan_record_ident_ref_unchecked(s, t)
		}
	case ^ast.Array_Assign_Target:
		if t == nil {
			return
		}
		cur_t := unwrap_query_type(s.chk, rhs_t)
		for elem, idx in t.elements {
			elem_unchecked := is_unchecked || !_type_guarantees_index_present(s.chk, cur_t, true, idx, false, "")
			elem_t := _resolve_pattern_array_elem_type(s.chk, cur_t, idx)
			#partial switch el in elem {
			case ^ast.Assign_Target_With_Default:
				if el != nil {
					if _, is_id := el.binding.(^ast.Ident_Ref); !is_id {
						_closure_scan_record_assign_target_unchecked(s, el.binding, elem_t, false, depth + 1)
					}
				}
			case ast.Assign_Target:
				_closure_scan_record_assign_target_unchecked(s, el, elem_t, elem_unchecked, depth + 1)
			}
		}
	case ^ast.Object_Assign_Target:
		if t == nil {
			return
		}
		cur_t := unwrap_query_type(s.chk, rhs_t)
		for prop in t.properties {
			switch pp in prop {
			case ^ast.Assign_Target_Property_Ident:
				if pp != nil && pp.binding != nil && pp.init == nil {
					prop_name := pp.binding.name
					if len(prop_name) > 0 && (is_unchecked || _type_static_prop_via_index_sig(s.chk, cur_t, prop_name, 0)) {
						_closure_scan_record_ident_ref_unchecked(s, pp.binding)
					}
				}
			case ^ast.Assign_Target_Property_Property:
				if pp != nil {
					prop_name := _extract_prop_key_name(pp.name, pp.computed)
					if len(prop_name) == 0 {
						continue
					}
					prop_unchecked := is_unchecked || _type_static_prop_via_index_sig(s.chk, cur_t, prop_name, 0)
					prop_t := _resolve_pattern_object_prop_type(s.chk, cur_t, prop_name)
					switch b in pp.binding {
					case ^ast.Assign_Target_With_Default:
						if b != nil {
							if _, is_id := b.binding.(^ast.Ident_Ref); !is_id {
								_closure_scan_record_assign_target_unchecked(s, b.binding, prop_t, false, depth + 1)
							}
						}
					case ast.Assign_Target:
						_closure_scan_record_assign_target_unchecked(s, b, prop_t, prop_unchecked, depth + 1)
					}
				}
			}
		}
	}
}

@(private = "file")
_closure_scan_record_assign_unchecked :: proc(s: ^_Closure_Scan_Ctx, target: ast.Assign_Target, rhs: ast.Expr) {
	if rhs == nil {
		return
	}
	existing_unchecked: []binder.Symbol_Id = s.unchecked_index_syms^[:] if s.unchecked_index_syms != nil else nil
	rhs_unchecked := _expr_is_unchecked_index_read(s.chk, s.file_id, rhs, existing_unchecked)
	#partial switch t in target {
	case ^ast.Ident_Ref:
		if t != nil && rhs_unchecked {
			_closure_scan_record_ident_ref_unchecked(s, t)
		}
	case ^ast.Array_Assign_Target, ^ast.Object_Assign_Target:
		rhs_t := unwrap_query_type(s.chk, query_expr_type(s.chk, s.file_id, rhs))
		_closure_scan_record_assign_target_unchecked(s, target, rhs_t, rhs_unchecked, 0)
	}
}

@(private = "file")
_closure_scan_record_var_fp_guards :: proc(s: ^_Closure_Scan_Ctx, vd: ^ast.Variable_Declarator) {
	if vd == nil || vd.init == nil {
		return
	}
	existing_unchecked: []binder.Symbol_Id = s.unchecked_index_syms^[:] if s.unchecked_index_syms != nil else nil

	// Handle array & index-signature object destructuring (including nested patterns like
	// `const [[cell]] = matrix`, `const { a: { sub } } = rec`) when `noUncheckedIndexedAccess`
	// is disabled so runtime-undefined slots do not trigger X15004/X15008 FPs.
	if !s.chk.opts.no_unchecked_indexed_access {
		#partial switch pat in vd.binding {
		case ^ast.Array_Pattern, ^ast.Object_Pattern:
			init_unchecked := _expr_is_unchecked_index_read(s.chk, s.file_id, vd.init, existing_unchecked)
			init_t := unwrap_query_type(s.chk, query_expr_type(s.chk, s.file_id, vd.init))
			_closure_scan_record_pattern_unchecked(s, vd.binding, init_t, init_unchecked, 0)
			return
		}
	}

	bi, is_bi := vd.binding.(^ast.Binding_Ident)
	if !is_bi || bi == nil || len(bi.name) == 0 {
		return
	}
	// Record variables initialized from unchecked indexed / index-signature reads when
	// `noUncheckedIndexedAccess` is disabled (e.g. `const fn = stack[i]; if (fn === undefined)`).
	need_index_check := !s.chk.opts.no_unchecked_indexed_access && _expr_is_unchecked_index_read(s.chk, s.file_id, vd.init, existing_unchecked)
	// Record variables with an explicit nullable type annotation (`const req: Promise<void> | undefined = fn()`)
	// whose initializer type is narrower than the annotation so CFA narrowing doesn't flag the intended check.
	need_annot_check := vd.type_annotation != nil
	if !need_index_check && !need_annot_check {
		return
	}
	atom, ok_atom := _lookup_atom(s.chk, bi.name)
	if !ok_atom {
		return
	}
	sym_id := binder.resolve_name(s.chk.pb, s.file_id, bi.id, atom, binder.SYMBOL_VALUE_MASK)
	if sym_id == binder.SYMBOL_ID_NONE {
		return
	}
	canon := binder.get_canonical_symbol(s.chk.pb, sym_id)
	if need_index_check {
		_append_unique_sym(s.unchecked_index_syms, canon, s.alloc)
	}
	if need_annot_check {
		ta := &s.chk.store
		annot_t := unwrap_query_type(s.chk, query_type_node(s.chk, s.file_id, vd.type_annotation))
		if !is_opaque_or_unresolved(ta, annot_t) && contains_nullish(ta, annot_t) {
			init_t := unwrap_query_type(s.chk, query_expr_type(s.chk, s.file_id, vd.init))
			if !is_opaque_or_unresolved(ta, init_t) && !contains_nullish(ta, init_t) {
				_append_unique_sym(s.annotated_nullable_syms, canon, s.alloc)
			}
		}
	}
}

@(private = "package", require_results)
_is_definitely_unassigned_at :: proc "contextless" (ctx: ^_Lint_Ctx, canon: binder.Symbol_Id, pos: u32) -> bool {
	if ctx == nil || canon == binder.SYMBOL_ID_NONE || len(ctx.uninit_var_syms) == 0 {
		return false
	}
	is_uninit := false
	for sym in ctx.uninit_var_syms {
		if sym == canon {
			is_uninit = true
			break
		}
	}
	if !is_uninit {
		return false
	}
	cur_fn_span: sp.Span
	if top, ok := _fn_top(ctx); ok {
		cur_fn_span = top.fn_span
	}
	for r in ctx.def_assign_ranges {
		if r.sym == canon && r.fn_span == cur_fn_span && pos >= r.assign_end && pos <= r.scope_end {
			return false
		}
	}
	return true
}

@(private = "package", require_results)
_is_unchecked_index_sym :: proc "contextless" (ctx: ^_Lint_Ctx, canon: binder.Symbol_Id) -> bool {
	if ctx == nil || canon == binder.SYMBOL_ID_NONE || len(ctx.unchecked_index_syms) == 0 {
		return false
	}
	for m in ctx.unchecked_index_syms {
		if m == canon {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_is_annotated_nullable_sym :: proc "contextless" (ctx: ^_Lint_Ctx, canon: binder.Symbol_Id) -> bool {
	if ctx == nil || canon == binder.SYMBOL_ID_NONE || len(ctx.annotated_nullable_syms) == 0 {
		return false
	}
	for m in ctx.annotated_nullable_syms {
		if m == canon {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_resolve_ident_canon_sym :: proc(ctx: ^_Lint_Ctx, id: ^ast.Ident_Ref) -> binder.Symbol_Id {
	if ctx == nil || id == nil || ctx.chk == nil || ctx.chk.pb == nil || len(id.name) == 0 {
		return binder.SYMBOL_ID_NONE
	}
	atom, ok := _lookup_atom(ctx.chk, id.name)
	if !ok {
		return binder.SYMBOL_ID_NONE
	}
	sym_id := binder.resolve_name(ctx.chk.pb, ctx.file_id, id.id, atom, binder.SYMBOL_VALUE_MASK)
	if sym_id == binder.SYMBOL_ID_NONE {
		return binder.SYMBOL_ID_NONE
	}
	return binder.get_canonical_symbol(ctx.chk.pb, sym_id)
}

@(private = "package", require_results)
_is_closure_mutated_sym :: proc "contextless" (ctx: ^_Lint_Ctx, canon: binder.Symbol_Id) -> bool {
	if ctx == nil || canon == binder.SYMBOL_ID_NONE || len(ctx.closure_mutated_syms) == 0 {
		return false
	}
	for m in ctx.closure_mutated_syms {
		if m == canon {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_is_closure_mutated_prop_root_sym :: proc "contextless" (ctx: ^_Lint_Ctx, canon: binder.Symbol_Id) -> bool {
	if ctx == nil || canon == binder.SYMBOL_ID_NONE || len(ctx.closure_mutated_prop_roots) == 0 {
		return false
	}
	for m in ctx.closure_mutated_prop_roots {
		if m == canon {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_lookup_svelte_derived_expr :: proc "contextless" (ctx: ^_Lint_Ctx, canon: binder.Symbol_Id) -> (ast.Expr, bool) {
	if ctx == nil || canon == binder.SYMBOL_ID_NONE || len(ctx.svelte_derived_bindings) == 0 {
		return nil, false
	}
	for db in ctx.svelte_derived_bindings {
		if db.sym == canon {
			return db.expr, true
		}
	}
	return nil, false
}

@(private = "package", require_results)
_expr_member_root_ident :: proc "contextless" (raw_expr: ast.Expr) -> ^ast.Ident_Ref {
	return _member_root_ident(raw_expr)
}

@(private = "package", require_results)
_expr_member_root_is_this :: proc "contextless" (raw_expr: ast.Expr) -> bool {
	return _member_root_is_this(raw_expr)
}

// =============================================================================
// Shared Autofix Token-Fusion, Statement-Ambiguity & Comment-Safety Helpers
// =============================================================================

@(private = "package", require_results)
_is_word_byte :: #force_inline proc "contextless" (b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b == '$' || b >= 0x80
}

// Return true iff deleting the span between `prev` and `next` would fuse adjacent tokens or
// operators into a different lexical token (`return`+`n`, `return`+`π`, `return`+`\uXXXX`,
// `+`+`+`, `-`+`-`, `/`+`/`, `/`+`*`, `<`+`!`, `<`+`<`).
@(private = "package", require_results)
_needs_space_between :: #force_inline proc "contextless" (prev, next: u8) -> bool {
	if _is_word_byte(prev) && (_is_word_byte(next) || next == '\\') {
		return true
	}
	switch prev {
	case '+':
		return next == '+'
	case '-':
		return next == '-'
	case '/':
		return next == '/' || next == '*'
	case '<':
		return next == '!' || next == '<'
	}
	return false
}

// Return `" "` when deleting `[del_start, del_end)` in `src` would fuse bordering tokens, else `""`.
@(private = "package", require_results)
_deletion_replacement :: #force_inline proc "contextless" (src: string, del_start, del_end: u32) -> string {
	if del_start > 0 && int(del_end) < len(src) {
		if _needs_space_between(src[del_start - 1], src[del_end]) {
			return " "
		}
	}
	return ""
}

// Return true iff deleting a prefix (`<T>` / `await`) from `current_node` with inner operand
// `inner` would expose an unparenthesized `{...}`, `function`, `class`, or `let[` at statement
// start or `{...}` as an expression-bodied arrow function body.
@(private = "package", require_results)
_prefix_deletion_needs_parens :: proc "contextless" (
	wctx: ^ast.Walk_Ctx,
	current_node: ast.Ast_Node,
	inner: ast.Expr,
) -> bool {
	if wctx == nil || inner == nil {
		return false
	}

	is_obj_start := false
	is_stmt_only_danger := false

	cur := inner
	for _ in 0 ..< 64 {
		if cur == nil {
			break
		}
		#partial switch e in cur {
		case ^ast.Paren_Expr:
			return false
		case ^ast.Object_Expr:
			is_obj_start = true
			cur = nil
		case ^ast.Function_Node, ^ast.Class_Node:
			is_stmt_only_danger = true
			cur = nil
		case ^ast.Computed_Member_Expr:
			if e != nil {
				if id, ok := e.object.(^ast.Ident_Ref); ok && id != nil && id.name == "let" {
					is_stmt_only_danger = true
					cur = nil
				} else {
					cur = e.object
				}
			} else {
				cur = nil
			}
		case ^ast.Static_Member_Expr:
			cur = e.object if e != nil else nil
		case ^ast.Private_Field_Expr:
			cur = e.object if e != nil else nil
		case ^ast.Call_Expr:
			cur = e.callee if e != nil else nil
		case ^ast.Tagged_Template_Expr:
			cur = e.tag if e != nil else nil
		case ^ast.Ts_Non_Null_Expr:
			cur = e.expression if e != nil else nil
		case ^ast.Ts_As_Expr:
			cur = e.expression if e != nil else nil
		case ^ast.Ts_Satisfies_Expr:
			cur = e.expression if e != nil else nil
		case ^ast.Ts_Instantiation_Expr:
			cur = e.expression if e != nil else nil
		case ^ast.Chain_Expr:
			if e != nil {
				switch ce in e.expression {
				case ^ast.Call_Expr:
					cur = ce
				case ^ast.Ts_Non_Null_Expr:
					cur = ce
				case ^ast.Computed_Member_Expr:
					cur = ce
				case ^ast.Static_Member_Expr:
					cur = ce
				case ^ast.Private_Field_Expr:
					cur = ce
				}
			} else {
				cur = nil
			}
		case ^ast.Update_Expr:
			if e != nil && !e.prefix {
				#partial switch arg in e.argument {
				case ^ast.Ident_Ref:
					cur = arg
				case ^ast.Static_Member_Expr:
					cur = arg
				case ^ast.Computed_Member_Expr:
					cur = arg
				case ^ast.Private_Field_Expr:
					cur = arg
				case:
					cur = nil
				}
			} else {
				cur = nil
			}
		case ^ast.Binary_Expr:
			cur = e.left if e != nil else nil
		case ^ast.Logical_Expr:
			cur = e.left if e != nil else nil
		case ^ast.Conditional_Expr:
			cur = e.test if e != nil else nil
		case ^ast.Sequence_Expr:
			cur = e.expressions[0] if (e != nil && len(e.expressions) > 0) else nil
		case ^ast.Assignment_Expr:
			if e != nil {
				#partial switch lhs in e.left {
				case ^ast.Ident_Ref:
					cur = lhs
				case ^ast.Static_Member_Expr:
					cur = lhs
				case ^ast.Computed_Member_Expr:
					cur = lhs
				case ^ast.Private_Field_Expr:
					cur = lhs
				case:
					cur = nil
				}
			} else {
				cur = nil
			}
		case:
			cur = nil
		}
	}

	if !is_obj_start && !is_stmt_only_danger {
		return false
	}

	child_ptr := ast.node_rawptr(current_node)
	for depth in 0 ..< 64 {
		anc, ok := ast.walk_ctx_ancestor(wctx, depth)
		if !ok {
			return false
		}
		#partial switch p in anc {
		case ^ast.Expr_Stmt:
			return p != nil && ast.expr_rawptr(p.expression) == child_ptr
		case ^ast.Arrow_Function_Expr:
			if p != nil {
				if body_e, is_expr := p.body.(ast.Expr); is_expr && ast.expr_rawptr(body_e) == child_ptr {
					return is_obj_start
				}
			}
			return false
		case ^ast.Binary_Expr:
			if p == nil || ast.expr_rawptr(p.left) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Logical_Expr:
			if p == nil || ast.expr_rawptr(p.left) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Conditional_Expr:
			if p == nil || ast.expr_rawptr(p.test) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Sequence_Expr:
			if p == nil || len(p.expressions) == 0 || ast.expr_rawptr(p.expressions[0]) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Ts_As_Expr:
			if p == nil || ast.expr_rawptr(p.expression) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Ts_Satisfies_Expr:
			if p == nil || ast.expr_rawptr(p.expression) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Ts_Non_Null_Expr:
			if p == nil || ast.expr_rawptr(p.expression) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Static_Member_Expr:
			if p == nil || ast.expr_rawptr(p.object) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Computed_Member_Expr:
			if p == nil || ast.expr_rawptr(p.object) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Call_Expr:
			if p == nil || ast.expr_rawptr(p.callee) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Chain_Expr:
			if p == nil {
				return false
			}
			ce_ptr: rawptr
			switch ce in p.expression {
			case ^ast.Call_Expr:
				ce_ptr = rawptr(ce)
			case ^ast.Ts_Non_Null_Expr:
				ce_ptr = rawptr(ce)
			case ^ast.Computed_Member_Expr:
				ce_ptr = rawptr(ce)
			case ^ast.Static_Member_Expr:
				ce_ptr = rawptr(ce)
			case ^ast.Private_Field_Expr:
				ce_ptr = rawptr(ce)
			}
			if ce_ptr != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case:
			return false
		}
	}
	return false
}

@(private = "package", require_results)
_expr_starts_with_object_literal :: proc "contextless" (raw_expr: ast.Expr) -> bool {
	cur := raw_expr
	for _ in 0 ..< 64 {
		if cur == nil {
			return false
		}
		#partial switch e in cur {
		case ^ast.Paren_Expr:
			return false
		case ^ast.Object_Expr:
			return e != nil
		case ^ast.Static_Member_Expr:
			cur = e.object if e != nil else nil
		case ^ast.Computed_Member_Expr:
			cur = e.object if e != nil else nil
		case ^ast.Private_Field_Expr:
			cur = e.object if e != nil else nil
		case ^ast.Call_Expr:
			cur = e.callee if e != nil else nil
		case ^ast.Tagged_Template_Expr:
			cur = e.tag if e != nil else nil
		case ^ast.Ts_Non_Null_Expr:
			cur = e.expression if e != nil else nil
		case ^ast.Ts_As_Expr:
			cur = e.expression if e != nil else nil
		case ^ast.Ts_Satisfies_Expr:
			cur = e.expression if e != nil else nil
		case ^ast.Ts_Instantiation_Expr:
			cur = e.expression if e != nil else nil
		case ^ast.Binary_Expr:
			cur = e.left if e != nil else nil
		case ^ast.Logical_Expr:
			cur = e.left if e != nil else nil
		case ^ast.Conditional_Expr:
			cur = e.test if e != nil else nil
		case ^ast.Sequence_Expr:
			cur = e.expressions[0] if (e != nil && len(e.expressions) > 0) else nil
		case:
			return false
		}
	}
	return false
}

@(private = "file", require_results)
_stmt_ends_with_non_expr_block :: proc "contextless" (stmt: ast.Stmt, depth: int = 0) -> bool {
	if stmt == nil || depth >= 16 {
		return false
	}
	#partial switch s in stmt {
	case ^ast.Empty_Stmt,
	     ^ast.Block_Stmt,
	     ^ast.Function_Node,
	     ^ast.Class_Node,
	     ^ast.Switch_Stmt,
	     ^ast.Try_Stmt,
	     ^ast.Ts_Interface_Declaration,
	     ^ast.Ts_Enum_Declaration,
	     ^ast.Ts_Module_Declaration:
		return s != nil
	case ^ast.If_Stmt:
		if s == nil {
			return false
		}
		if s.alternate != nil {
			return _stmt_ends_with_non_expr_block(s.alternate, depth + 1)
		}
		return _stmt_ends_with_non_expr_block(s.consequent, depth + 1)
	case ^ast.While_Stmt:
		return s != nil && _stmt_ends_with_non_expr_block(s.body, depth + 1)
	case ^ast.For_Stmt:
		return s != nil && _stmt_ends_with_non_expr_block(s.body, depth + 1)
	case ^ast.For_In_Stmt:
		return s != nil && _stmt_ends_with_non_expr_block(s.body, depth + 1)
	case ^ast.For_Of_Stmt:
		return s != nil && _stmt_ends_with_non_expr_block(s.body, depth + 1)
	case ^ast.With_Stmt:
		return s != nil && _stmt_ends_with_non_expr_block(s.body, depth + 1)
	case ^ast.Labeled_Stmt:
		return s != nil && _stmt_ends_with_non_expr_block(s.body, depth + 1)
	}
	return false
}

@(private = "file", require_results)
_has_semicolon_between :: proc "contextless" (src: string, start, end: u32) -> bool {
	if start >= end || int(end) > len(src) {
		return false
	}
	i := int(start)
	limit := int(end)
	for i < limit {
		b := src[i]
		if b == ';' {
			return true
		}
		if b == '/' && i + 1 < limit {
			next := src[i + 1]
			if next == '/' {
				i += 2
				for i < limit && src[i] != '\n' && src[i] != '\r' {
					i += 1
				}
				continue
			}
			if next == '*' {
				i += 2
				for i + 1 < limit && !(src[i] == '*' && src[i + 1] == '/') {
					i += 1
				}
				i += 2
				continue
			}
		}
		i += 1
	}
	return false
}

// Return true iff deleting a statement-start prefix (`await `, `<T>`) from `current_node` at
// `prefix_start` would expose an ASI-continuing leading byte (`(`, `[`, `` ` ``, `/`, `+`, `-`)
// immediately after an unterminated preceding sibling statement in a block/program/switch-case.
@(private = "package", require_results)
_prefix_deletion_needs_asi_semi :: proc "contextless" (
	wctx: ^ast.Walk_Ctx,
	src: string,
	current_node: ast.Ast_Node,
	prefix_start: u32,
	exposed_first_byte: u8,
) -> bool {
	if wctx == nil {
		return false
	}
	switch exposed_first_byte {
	case '(', '[', '`', '/', '+', '-':
	case:
		return false
	}

	child_ptr := ast.node_rawptr(current_node)
	expr_stmt_ptr: rawptr
	expr_stmt_depth := -1
	for depth in 0 ..< 64 {
		anc, ok := ast.walk_ctx_ancestor(wctx, depth)
		if !ok {
			return false
		}
		#partial switch p in anc {
		case ^ast.Expr_Stmt:
			if p == nil || ast.expr_rawptr(p.expression) != child_ptr {
				return false
			}
			expr_stmt_ptr = rawptr(p)
			expr_stmt_depth = depth
		case ^ast.Binary_Expr:
			if p == nil || ast.expr_rawptr(p.left) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Logical_Expr:
			if p == nil || ast.expr_rawptr(p.left) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Conditional_Expr:
			if p == nil || ast.expr_rawptr(p.test) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Sequence_Expr:
			if p == nil || len(p.expressions) == 0 || ast.expr_rawptr(p.expressions[0]) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Ts_As_Expr:
			if p == nil || ast.expr_rawptr(p.expression) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Ts_Satisfies_Expr:
			if p == nil || ast.expr_rawptr(p.expression) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Ts_Non_Null_Expr:
			if p == nil || ast.expr_rawptr(p.expression) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Static_Member_Expr:
			if p == nil || ast.expr_rawptr(p.object) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Computed_Member_Expr:
			if p == nil || ast.expr_rawptr(p.object) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Private_Field_Expr:
			if p == nil || ast.expr_rawptr(p.object) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Call_Expr:
			if p == nil || ast.expr_rawptr(p.callee) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Tagged_Template_Expr:
			if p == nil || ast.expr_rawptr(p.tag) != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case ^ast.Chain_Expr:
			if p == nil {
				return false
			}
			ce_ptr: rawptr
			switch ce in p.expression {
			case ^ast.Call_Expr:
				ce_ptr = rawptr(ce)
			case ^ast.Ts_Non_Null_Expr:
				ce_ptr = rawptr(ce)
			case ^ast.Computed_Member_Expr:
				ce_ptr = rawptr(ce)
			case ^ast.Static_Member_Expr:
				ce_ptr = rawptr(ce)
			case ^ast.Private_Field_Expr:
				ce_ptr = rawptr(ce)
			}
			if ce_ptr != child_ptr {
				return false
			}
			child_ptr = rawptr(p)
		case:
			return false
		}
		if expr_stmt_ptr != nil {
			break
		}
	}
	if expr_stmt_ptr == nil {
		return false
	}

	parent, has_parent := ast.walk_ctx_ancestor(wctx, expr_stmt_depth + 1)
	if !has_parent {
		return false
	}

	stmts: []ast.Stmt
	#partial switch p in parent {
	case ^ast.Block_Stmt:
		if p != nil {
			stmts = p.body
		}
	case ^ast.Function_Body:
		if p != nil {
			stmts = p.statements
		}
	case ^ast.Program:
		if p != nil {
			stmts = p.body
		}
	case ^ast.Switch_Case:
		if p != nil {
			stmts = p.consequent
		}
	case ^ast.Static_Block:
		if p != nil {
			stmts = p.body
		}
	case ^ast.Ts_Module_Block:
		if p != nil {
			stmts = p.body
		}
	case:
		return false
	}

	stmt_idx := -1
	for st, idx in stmts {
		if ast.stmt_rawptr(st) == expr_stmt_ptr {
			stmt_idx = idx
			break
		}
	}
	if stmt_idx <= 0 {
		return false
	}

	prev_stmt := stmts[stmt_idx - 1]
	if _stmt_ends_with_non_expr_block(prev_stmt) {
		return false
	}
	prev_span := ast.stmt_span(prev_stmt)
	if !sp.is_valid(prev_span) {
		return true
	}
	if prev_span.end > prev_span.start && int(prev_span.end) <= len(src) && src[prev_span.end - 1] == ';' {
		return false
	}
	if _has_semicolon_between(src, prev_span.end, prefix_start) {
		return false
	}
	return true
}

// Return true iff `[start, end)` in `src` contains a `//` or `/*` comment outside string/template
// literal text (still detecting comments inside template literal `${ ... }` interpolations).
@(private = "package", require_results)
_has_comment_in_range :: proc "contextless" (src: string, start, end: u32) -> bool {
	if start >= end || int(end) > len(src) {
		return false
	}
	tmpl_braces: [16]int
	tmpl_depth := 0
	in_tmpl_text := false

	i := int(start)
	limit := int(end)
	for i < limit {
		if in_tmpl_text {
			b := src[i]
			if b == '\\' {
				i += 2
				continue
			}
			if b == '`' {
				in_tmpl_text = false
				i += 1
				continue
			}
			if b == '$' && i + 1 < limit && src[i + 1] == '{' {
				if tmpl_depth < len(tmpl_braces) {
					tmpl_braces[tmpl_depth] = 0
					tmpl_depth += 1
				}
				in_tmpl_text = false
				i += 2
				continue
			}
			i += 1
			continue
		}

		b := src[i]
		if b == '"' || b == '\'' {
			quote := b
			i += 1
			for i < limit {
				if src[i] == '\\' {
					i += 2
					continue
				}
				if src[i] == quote {
					i += 1
					break
				}
				i += 1
			}
			continue
		}
		if b == '`' {
			in_tmpl_text = true
			i += 1
			continue
		}
		if b == '{' && tmpl_depth > 0 {
			tmpl_braces[tmpl_depth - 1] += 1
			i += 1
			continue
		}
		if b == '}' && tmpl_depth > 0 {
			if tmpl_braces[tmpl_depth - 1] > 0 {
				tmpl_braces[tmpl_depth - 1] -= 1
			} else {
				tmpl_depth -= 1
				in_tmpl_text = true
			}
			i += 1
			continue
		}
		if b == '/' && i + 1 < limit {
			next := src[i + 1]
			if next == '/' || next == '*' {
				return true
			}
		}
		i += 1
	}
	return false
}

// =============================================================================
// Strict 1:1 Single-Entry Host Span Remapping for Svelte / Astro Autofixes
// =============================================================================

@(private = "file", require_results)
_ordered_pair_ok :: #force_inline proc "contextless" (prev, cur: sp.Span) -> bool {
	if prev.end > cur.start {
		return false
	}
	if prev.start == prev.end && cur.start == cur.end && prev.start == cur.start {
		return false
	}
	return true
}

@(private = "file", require_results)
_validate_plain_fix_edits :: proc "contextless" (
	edits: []diag.Fix_Edit,
	out_buf: []diag.Fix_Edit,
) -> bool {
	if len(edits) == 0 || len(out_buf) < len(edits) {
		return false
	}
	for ed, i in edits {
		if !sp.is_valid(ed.span) {
			return false
		}
		out_buf[i] = ed
		if i > 0 && !_ordered_pair_ok(out_buf[i - 1].span, out_buf[i].span) {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_overlaps_svelte_ignore :: proc "contextless" (sm: ^svelte_check.Span_Map, gen_span: sp.Span) -> bool {
	if svelte_check.span_map_is_ignored(sm, gen_span) {
		return true
	}
	if gen_span.start == gen_span.end || len(sm.ignore_ranges) == 0 {
		return false
	}
	ranges := sm.ignore_ranges
	lo := 0
	hi := len(ranges)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if ranges[mid].gen_end <= gen_span.start {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo < len(ranges) && ranges[lo].gen_start < gen_span.end
}

@(private = "file", require_results)
_overlaps_astro_ignore :: proc "contextless" (sm: ^astro_check.Span_Map, gen_span: sp.Span) -> bool {
	if astro_check.span_map_is_ignored(sm, gen_span) {
		return true
	}
	if gen_span.start == gen_span.end || len(sm.ignore_ranges) == 0 {
		return false
	}
	ranges := sm.ignore_ranges
	lo := 0
	hi := len(ranges)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if ranges[mid].gen_end <= gen_span.start {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo < len(ranges) && ranges[lo].gen_start < gen_span.end
}

// Remap a single edit strictly within ONE 1:1 verbatim Svelte `Span_Map_Entry`.
// Rejects non-1:1 entries, cross-entry edits, synthetic-glue overlaps, and ignored spans.
@(private = "package", require_results)
_remap_fix_edit_svelte :: proc "contextless" (
	sm: ^svelte_check.Span_Map,
	ed: diag.Fix_Edit,
) -> (diag.Fix_Edit, bool) {
	if sm == nil || len(sm.entries) == 0 || !sp.is_valid(ed.span) {
		return {}, false
	}
	if _overlaps_svelte_ignore(sm, ed.span) {
		return {}, false
	}

	entries := sm.entries
	lo := 0
	hi := len(entries)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if entries[mid].gen_start <= ed.span.start {
			lo = mid + 1
		} else {
			hi = mid
		}
	}

	idx := lo - 1
	if idx < 0 {
		return {}, false
	}
	e := entries[idx]
	// Reject ambiguous zero-width insertion sitting on a seam after a disjoint or non-1:1 entry.
	if ed.span.start == ed.span.end && idx > 0 && ed.span.start == e.gen_start {
		prev := entries[idx - 1]
		if prev.gen_end == ed.span.start {
			if prev.orig_end != e.orig_start ||
				prev.gen_end <= prev.gen_start ||
				prev.orig_end <= prev.orig_start ||
				(prev.gen_end - prev.gen_start) != (prev.orig_end - prev.orig_start) {
				return {}, false
			}
		}
	}
	if e.gen_end <= e.gen_start || e.orig_end <= e.orig_start {
		return {}, false
	}
	if e.gen_start > ed.span.start || ed.span.end > e.gen_end {
		return {}, false
	}
	if (e.gen_end - e.gen_start) != (e.orig_end - e.orig_start) {
		return {}, false
	}

	orig := sp.from_bounds(
		e.orig_start + (ed.span.start - e.gen_start),
		e.orig_start + (ed.span.end - e.gen_start),
	)
	return diag.Fix_Edit{span = orig, replacement = ed.replacement}, true
}

// Remap a single edit strictly within ONE 1:1 verbatim Astro `Span_Map_Entry`.
// Rejects non-1:1 entries, cross-entry edits, synthetic-glue overlaps, and ignored spans.
@(private = "package", require_results)
_remap_fix_edit_astro :: proc "contextless" (
	sm: ^astro_check.Span_Map,
	ed: diag.Fix_Edit,
) -> (diag.Fix_Edit, bool) {
	if sm == nil || len(sm.entries) == 0 || !sp.is_valid(ed.span) {
		return {}, false
	}
	if _overlaps_astro_ignore(sm, ed.span) {
		return {}, false
	}

	entries := sm.entries
	lo := 0
	hi := len(entries)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if entries[mid].gen_start <= ed.span.start {
			lo = mid + 1
		} else {
			hi = mid
		}
	}

	idx := lo - 1
	if idx < 0 {
		return {}, false
	}
	e := entries[idx]
	// Reject ambiguous zero-width insertion sitting on a seam after a disjoint or non-1:1 entry.
	if ed.span.start == ed.span.end && idx > 0 && ed.span.start == e.gen_start {
		prev := entries[idx - 1]
		if prev.gen_end == ed.span.start {
			if prev.orig_end != e.orig_start ||
				prev.gen_end <= prev.gen_start ||
				prev.orig_end <= prev.orig_start ||
				(prev.gen_end - prev.gen_start) != (prev.orig_end - prev.orig_start) {
				return {}, false
			}
		}
	}
	if e.gen_end <= e.gen_start || e.orig_end <= e.orig_start {
		return {}, false
	}
	if e.gen_start > ed.span.start || ed.span.end > e.gen_end {
		return {}, false
	}
	if (e.gen_end - e.gen_start) != (e.orig_end - e.orig_start) {
		return {}, false
	}

	orig := sp.from_bounds(
		e.orig_start + (ed.span.start - e.gen_start),
		e.orig_start + (ed.span.end - e.gen_start),
	)
	return diag.Fix_Edit{span = orig, replacement = ed.replacement}, true
}

// Atomically remap all edits of a Svelte fix; returns false if any edit fails strict 1:1
// remapping, spans multiple/non-1:1 entries, overlaps an ignore range, or violates ordering.
@(private = "package", require_results)
_remap_fix_edits_svelte :: proc "contextless" (
	sm: ^svelte_check.Span_Map,
	edits: []diag.Fix_Edit,
	out_buf: []diag.Fix_Edit,
) -> bool {
	if len(edits) == 0 || len(out_buf) < len(edits) {
		return false
	}
	if len(edits) > 1 {
		for ed, i in edits {
			if !sp.is_valid(ed.span) {
				return false
			}
			if i > 0 && !_ordered_pair_ok(edits[i - 1].span, ed.span) {
				return false
			}
		}
		enclosing := sp.from_bounds(edits[0].span.start, edits[len(edits) - 1].span.end)
		if _, enc_ok := _remap_fix_edit_svelte(sm, diag.Fix_Edit{span = enclosing}); !enc_ok {
			return false
		}
	}
	for ed, i in edits {
		remapped, ok := _remap_fix_edit_svelte(sm, ed)
		if !ok {
			return false
		}
		out_buf[i] = remapped
		if i > 0 && !_ordered_pair_ok(out_buf[i - 1].span, out_buf[i].span) {
			return false
		}
	}
	return true
}

// Atomically remap all edits of an Astro fix; returns false if any edit fails strict 1:1
// remapping, spans multiple/non-1:1 entries, overlaps an ignore range, or violates ordering.
@(private = "package", require_results)
_remap_fix_edits_astro :: proc "contextless" (
	sm: ^astro_check.Span_Map,
	edits: []diag.Fix_Edit,
	out_buf: []diag.Fix_Edit,
) -> bool {
	if len(edits) == 0 || len(out_buf) < len(edits) {
		return false
	}
	if len(edits) > 1 {
		for ed, i in edits {
			if !sp.is_valid(ed.span) {
				return false
			}
			if i > 0 && !_ordered_pair_ok(edits[i - 1].span, ed.span) {
				return false
			}
		}
		enclosing := sp.from_bounds(edits[0].span.start, edits[len(edits) - 1].span.end)
		if _, enc_ok := _remap_fix_edit_astro(sm, diag.Fix_Edit{span = enclosing}); !enc_ok {
			return false
		}
	}
	for ed, i in edits {
		remapped, ok := _remap_fix_edit_astro(sm, ed)
		if !ok {
			return false
		}
		out_buf[i] = remapped
		if i > 0 && !_ordered_pair_ok(out_buf[i - 1].span, out_buf[i].span) {
			return false
		}
	}
	return true
}
