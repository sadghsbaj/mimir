#+vet explicit-allocators
package lint_js

import "core:mem"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:parser"
import "mimir:semantic"
import "mimir:source"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import lint_core "mimir_lint:core"

// Configuration for JS/TS/JSX/TSX linting.
JS_Lint_Options :: struct {
	rules:                  ^lint_core.Rule_Config, // nil -> strict defaults from lint_core.ALL_RULES
	complexity:             Complexity_Thresholds,  // zero fields default to {15, 25, 4, 6}
	extra_globals:          []string,               // e.g., Astro, Svelte runes, define:vars names
	template_used_names:    []string,               // top-level bindings referenced by host templates
	template_mutated_names: []string,               // top-level/module bindings mutated by host templates (e.g. Svelte bind:*, event handlers)
	base_offset:            u32,                    // added to emitted spans/fixes for embedded scripts
	scope_start:          syntax.Scope_Id,        // inclusive lower bound for scope-scoped checks (0 -> root)
	scope_end:            syntax.Scope_Id,        // exclusive upper bound for scope-scoped checks (0 -> all scopes)
	is_embedded:          bool,                   // skips top-level no-unused-vars and Svelte `$:` label
	is_svelte_component:  bool,                   // enables .svelte-only script rules (no-document-query, $$slots)
	is_astro_frontmatter: bool,                   // Astro frontmatter: enables await entry.render() & delegates ViewTransitions to lint_web
	is_ts:                bool,
	is_jsx:               bool,
}

// Return true iff any enabled JS/TS (or Svelte-component) lint rule requires semantic analysis.
@(require_results)
needs_semantic :: proc "contextless" (
	cfg: ^lint_core.Rule_Config,
	is_svelte_component := false,
) -> bool {
	return _mask_needs_semantic(_compute_js_enabled_mask(cfg), is_svelte_component)
}

// Collect top-level binding names declared inside `declare global { ... }` blocks of `prog` into `out`.
collect_declare_global_names :: proc(prog: ^ast.Program, out: ^[dynamic]string) {
	if prog == nil || out == nil || (.Ts_Module_Declaration not_in prog.present_kinds) {
		return
	}
	for stmt in prog.body {
		if s, ok := stmt.(^ast.Ts_Module_Declaration); ok && s != nil && s.kind == .Global {
			_collect_declare_global_names(out, s)
		}
	}
}

// Lint a pre-parsed JS/TS/JSX/TSX Program using a single-pass AST visitor plus semantic checks.
// Supports reusable per-worker `scratch_arena` (P11) with aliasing guards and fast-skips disabled rules.
lint_program :: proc(
	prog: ^ast.Program,
	sem: ^semantic.Semantic,
	src: string,
	sf: ^source.Source_File,
	opts: JS_Lint_Options,
	bag: ^diag.Diag_Bag,
	scratch_arena: ^arena.Arena = nil,
	alloc := context.allocator,
) {
	if prog == nil || bag == nil {
		return
	}
	if bag.allocator.procedure == nil && cap(bag.items) == 0 {
		bag.truncated = true
		return
	}

	enabled_mask := _compute_js_enabled_mask(opts.rules)
	if enabled_mask == {} {
		return
	}

	// P11 aliasing guard: borrow scratch_arena only if it does not alias bag or caller alloc.
	use_ext_scratch :=
		scratch_arena != nil &&
		bag.allocator.data != rawptr(scratch_arena) &&
		alloc.data != rawptr(scratch_arena)

	local_arena: arena.Arena
	local_arena_inited := false
	active_arena: ^arena.Arena
	tmp: arena.Temp
	if use_ext_scratch {
		active_arena = scratch_arena
		tmp = arena.temp_begin(scratch_arena)
	} else {
		if init_err := arena.init(&local_arena, {mode = .Growing_VM}); init_err != nil {
			bag.truncated = true
			return
		}
		local_arena_inited = true
		active_arena = &local_arena
	}
	defer {
		if use_ext_scratch {
			arena.temp_end(tmp)
		} else if local_arena_inited {
			arena.destroy(&local_arena)
		}
	}

	work_alloc := arena.allocator(active_arena)

	// Build semantic model lazily ONLY when sem == nil and a semantic-dependent rule is enabled.
	need_sem := _mask_needs_semantic(enabled_mask, opts.is_svelte_component)
	active_sem := sem
	local_sem: semantic.Semantic
	if active_sem == nil && need_sem {
		sem_res := semantic.analyze(
			active_arena,
			prog,
			nil,
			{
				skip_syntax_checks = true,
				skip_class_table   = true,
			},
		)
		local_sem = sem_res.semantic
		active_sem = &local_sem
	}

	source_id := prog.source_id
	if sp.source_id_is_none(source_id) && sf != nil {
		source_id = sf.id
	}

	is_ts := opts.is_ts || source.descriptor_is_ts(prog.source_desc)
	is_dts := source.descriptor_is_dts(prog.source_desc)
	is_jsx := opts.is_jsx || source.descriptor_is_jsx(prog.source_desc)

	ctrl_buf: [128]_Control_Frame = ---
	reduce_buf: [16]_Reduce_Frame = ---

	l := _Linter{
		prog           = prog,
		sem            = active_sem,
		src            = src,
		sf             = sf,
		opts           = opts,
		enabled        = enabled_mask,
		bag            = bag,
		a              = active_arena,
		work_alloc     = work_alloc,
		source_id      = source_id,
		prog_base      = prog.source_desc.base_offset,
		emit_base      = opts.base_offset,
		is_ts          = is_ts,
		is_dts         = is_dts,
		is_jsx         = is_jsx,
		direct_push    = bag.owns_cloned_strings,
		ctrl_stack     = &ctrl_buf,
		reduce_stack   = &reduce_buf,
		declared_globs   = make([dynamic]string, 0, 0, work_alloc),
		cp_exec_ids      = make([dynamic]string, 0, 0, work_alloc),
		cp_spawn_ids     = make([dynamic]string, 0, 0, work_alloc),
		cp_ns_ids        = make([dynamic]string, 0, 0, work_alloc),
		non_cp_local_ids = make([dynamic]string, 0, 0, work_alloc),
	}

	if active_sem != nil && (.No_Unused_Vars in enabled_mask) {
		sym_count := int(semantic.scoping_symbol_count(&active_sem.scoping))
		if sym_count > 0 {
			exempt, ex_err := make([]bool, sym_count, work_alloc)
			if ex_err == nil {
				l.exempt_symbols = exempt
			}
		}
	}

	defer if l.local_inited {
		if len(l.local_bag.items) > 0 {
			_ = diag.bag_merge_cloned(bag, &l.local_bag)
		}
		if l.local_bag.truncated {
			bag.truncated = true
		}
		diag.bag_destroy(&l.local_bag)
	}

	// Pre-scan top-level `declare global { ... }` blocks and `child_process` imports.
	_prescan_program(&l, prog)

	// Single-pass AST walk running all AST-based rules and recording exempt symbols.
	_visit_program(&l, prog)

	// Complexity pass (`complexity/max-cognitive`, `complexity/max-nesting`) — zero overhead when disabled.
	_check_complexity(&l)

	// Semantic post-pass for `no-unused-vars`.
	if (.No_Unused_Vars in l.enabled) && l.sem != nil && !l.is_dts {
		_check_unused_vars(&l)
	}
}

// Convenience entry point: parse JS/TS/JSX/TSX source according to `desc`, then run `lint_program`.
lint_source :: proc(
	src: string,
	desc: source.Source_Descriptor,
	sf: ^source.Source_File,
	opts: JS_Lint_Options,
	bag: ^diag.Diag_Bag,
	scratch_arena: ^arena.Arena = nil,
	alloc := context.allocator,
) {
	if bag == nil || len(src) == 0 {
		return
	}
	if uint(len(src)) > uint(sp.MAX_SOURCE_LEN) {
		return
	}
	if bag.allocator.procedure == nil && cap(bag.items) == 0 {
		bag.truncated = true
		return
	}

	enabled_mask := _compute_js_enabled_mask(opts.rules)
	if enabled_mask == {} {
		return
	}

	use_ext_scratch :=
		scratch_arena != nil &&
		bag.allocator.data != rawptr(scratch_arena) &&
		alloc.data != rawptr(scratch_arena)

	local_arena: arena.Arena
	local_arena_inited := false
	active_arena: ^arena.Arena
	tmp: arena.Temp
	if use_ext_scratch {
		active_arena = scratch_arena
		tmp = arena.temp_begin(scratch_arena)
	} else {
		if init_err := arena.init(&local_arena, {mode = .Growing_VM}); init_err != nil {
			bag.truncated = true
			return
		}
		local_arena_inited = true
		active_arena = &local_arena
	}
	defer {
		if use_ext_scratch {
			arena.temp_end(tmp)
		} else if local_arena_inited {
			arena.destroy(&local_arena)
		}
	}

	parse_desc := desc
	parse_desc.base_offset = 0

	parse_sf := source.Source_File{
		text = src,
		path = sf.path if sf != nil else "",
		desc = parse_desc,
		id   = sf.id if sf != nil else sp.SOURCE_ID_NONE,
	}

	parse_res := parser.parse(
		active_arena,
		&parse_sf,
		nil,
		{
			skip_module_record = true,
			recovery_mode      = .Sync_Statements,
		},
	)
	if parse_res.program == nil {
		return
	}

	eff_opts := opts
	eff_opts.is_ts = eff_opts.is_ts || source.descriptor_is_ts(desc)
	eff_opts.is_jsx = eff_opts.is_jsx || source.descriptor_is_jsx(desc)
	if eff_opts.base_offset == 0 && sf != nil && sf.desc.base_offset != 0 {
		eff_opts.base_offset = sf.desc.base_offset
	}

	lint_program(parse_res.program, nil, src, sf, eff_opts, bag, active_arena, alloc)
}

// =============================================================================
// Internal Linter State & Rule Mask
// =============================================================================

// Dense bit_set covering all 55 JS/TS/JSX/TSX (+ Svelte/Astro-in-JS) rules for O(1) per-node dispatch.
@(private = "package")
_JS_Rule :: enum u8 {
	// Correctness (18)
	No_Undef,
	No_Unreachable,
	No_Constant_Condition,
	No_Compare_Neg_Zero,
	Use_Isnan,
	Valid_Typeof,
	No_Self_Assign,
	No_Self_Compare,
	No_Dupe_Keys,
	No_Dupe_Case,
	No_Fallthrough,
	No_Unsafe_Finally,
	No_Unsafe_Negation,
	No_Async_Promise_Executor,
	No_Cond_Assign,
	No_Empty_Character_Class,
	No_Invalid_Remove_Event_Listener,
	Throw_New_Error,
	// Security (8)
	Security_No_Eval,
	Security_No_Redos,
	Security_No_Hardcoded_Secret,
	Security_No_Inner_Html,
	Security_No_Unsafe_Href,
	Security_No_Proto_Pollution,
	Security_No_Shell_Injection,
	Security_No_Target_Blank,
	// Suspicious (15)
	No_Unused_Vars,
	No_Debugger,
	Eqeqeq,
	No_Var,
	No_Empty,
	No_Explicit_Any,
	No_Unused_Labels,
	No_Shadow_Restricted_Names,
	No_Duplicate_Imports,
	No_Non_Null_Assertion,
	Prefer_Const,
	No_Console,
	Explicit_Function_Return_Type,
	Prefer_Node_Protocol,
	No_Useless_Promise_Resolve_Reject,
	// Perf (5)
	Perf_No_Await_In_Loop,
	Perf_No_Accumulating_Spread,
	Perf_No_Regex_In_Loop,
	Perf_No_Delete,
	Perf_No_Sync_Fs_In_Async,
	// Complexity (2)
	Complexity_Max_Cognitive,
	Complexity_Max_Nesting,
	// Svelte-in-JS (3)
	Svelte_No_Legacy_Context,
	Svelte_No_Document_Query,
	Svelte_No_Legacy_Slots,
	// Astro-in-JS (4)
	Astro_No_Deprecated_Astro_Glob,
	Astro_No_Deprecated_View_Transitions,
	Astro_No_Deprecated_Zod_Import,
	Astro_No_Deprecated_Entry_Render,
}

#assert(len(_JS_Rule) <= 64)

@(private = "package")
_JS_Rule_Mask :: bit_set[_JS_Rule; u64]

@(private = "package")
_JS_RULE_TO_CORE := [_JS_Rule]lint_core.Rule_Id{
	.No_Undef                          = .No_Undef,
	.No_Unreachable                    = .No_Unreachable,
	.No_Constant_Condition             = .No_Constant_Condition,
	.No_Compare_Neg_Zero               = .No_Compare_Neg_Zero,
	.Use_Isnan                         = .Use_Isnan,
	.Valid_Typeof                      = .Valid_Typeof,
	.No_Self_Assign                    = .No_Self_Assign,
	.No_Self_Compare                   = .No_Self_Compare,
	.No_Dupe_Keys                      = .No_Dupe_Keys,
	.No_Dupe_Case                      = .No_Dupe_Case,
	.No_Fallthrough                    = .No_Fallthrough,
	.No_Unsafe_Finally                 = .No_Unsafe_Finally,
	.No_Unsafe_Negation                = .No_Unsafe_Negation,
	.No_Async_Promise_Executor         = .No_Async_Promise_Executor,
	.No_Cond_Assign                    = .No_Cond_Assign,
	.No_Empty_Character_Class          = .No_Empty_Character_Class,
	.No_Invalid_Remove_Event_Listener  = .No_Invalid_Remove_Event_Listener,
	.Throw_New_Error                   = .Throw_New_Error,
	.Security_No_Eval                  = .Security_No_Eval,
	.Security_No_Redos                 = .Security_No_Redos,
	.Security_No_Hardcoded_Secret      = .Security_No_Hardcoded_Secret,
	.Security_No_Inner_Html            = .Security_No_Inner_Html,
	.Security_No_Unsafe_Href           = .Security_No_Unsafe_Href,
	.Security_No_Proto_Pollution       = .Security_No_Proto_Pollution,
	.Security_No_Shell_Injection       = .Security_No_Shell_Injection,
	.Security_No_Target_Blank          = .Security_No_Target_Blank,
	.No_Unused_Vars                    = .No_Unused_Vars,
	.No_Debugger                       = .No_Debugger,
	.Eqeqeq                            = .Eqeqeq,
	.No_Var                            = .No_Var,
	.No_Empty                          = .No_Empty,
	.No_Explicit_Any                   = .No_Explicit_Any,
	.No_Unused_Labels                  = .No_Unused_Labels,
	.No_Shadow_Restricted_Names        = .No_Shadow_Restricted_Names,
	.No_Duplicate_Imports              = .No_Duplicate_Imports,
	.No_Non_Null_Assertion             = .No_Non_Null_Assertion,
	.Prefer_Const                      = .Prefer_Const,
	.No_Console                        = .No_Console,
	.Explicit_Function_Return_Type     = .Explicit_Function_Return_Type,
	.Prefer_Node_Protocol              = .Prefer_Node_Protocol,
	.No_Useless_Promise_Resolve_Reject = .No_Useless_Promise_Resolve_Reject,
	.Perf_No_Await_In_Loop             = .Perf_No_Await_In_Loop,
	.Perf_No_Accumulating_Spread       = .Perf_No_Accumulating_Spread,
	.Perf_No_Regex_In_Loop             = .Perf_No_Regex_In_Loop,
	.Perf_No_Delete                    = .Perf_No_Delete,
	.Perf_No_Sync_Fs_In_Async             = .Perf_No_Sync_Fs_In_Async,
	.Complexity_Max_Cognitive             = .Complexity_Max_Cognitive,
	.Complexity_Max_Nesting               = .Complexity_Max_Nesting,
	.Svelte_No_Legacy_Context             = .Svelte_No_Legacy_Context,
	.Svelte_No_Document_Query             = .Svelte_No_Document_Query,
	.Svelte_No_Legacy_Slots               = .Svelte_No_Legacy_Slots,
	.Astro_No_Deprecated_Astro_Glob       = .Astro_No_Deprecated_Astro_Glob,
	.Astro_No_Deprecated_View_Transitions = .Astro_No_Deprecated_View_Transitions,
	.Astro_No_Deprecated_Zod_Import       = .Astro_No_Deprecated_Zod_Import,
	.Astro_No_Deprecated_Entry_Render     = .Astro_No_Deprecated_Entry_Render,
}

@(private = "file", require_results)
_compute_js_enabled_mask :: proc "contextless" (cfg: ^lint_core.Rule_Config) -> _JS_Rule_Mask {
	mask: _JS_Rule_Mask
	for r in _JS_Rule {
		if lint_core.rule_enabled(cfg, _JS_RULE_TO_CORE[r]) {
			mask += {r}
		}
	}
	return mask
}

@(private = "file", require_results)
_mask_needs_semantic :: #force_inline proc "contextless" (
	enabled_mask: _JS_Rule_Mask,
	is_svelte_component: bool,
) -> bool {
	return (.No_Undef in enabled_mask) ||
		(.No_Unused_Vars in enabled_mask) ||
		(.Prefer_Const in enabled_mask) ||
		(.No_Console in enabled_mask) ||
		(.Throw_New_Error in enabled_mask) ||
		(.Astro_No_Deprecated_Astro_Glob in enabled_mask) ||
		(is_svelte_component && ((.Svelte_No_Document_Query in enabled_mask) || (.Svelte_No_Legacy_Slots in enabled_mask)))
}

// Control-flow context frame tracked during single-pass AST traversal.
@(private = "package")
_Control_Kind :: enum u8 {
	Function_Sync,
	Function_Async,
	Loop,
	Switch,
	Finally,
	Label,
}

@(private = "package")
_Control_Frame :: struct {
	label_name:         string,
	label_span:         sp.Span,
	prev_loop_depth:    u16,
	prev_finally_depth: u16,
	prev_label_depth:   u16,
	kind:               _Control_Kind,
	label_used:         bool,
	prev_in_async:      bool,
}

// Reduce accumulator frame tracked for `perf/no-accumulating-spread`.
@(private = "package")
_Reduce_Frame :: struct {
	acc_name: string,
	fn_depth: int,
}

@(private = "package")
_Linter :: struct {
	prog:           ^ast.Program,
	sem:            ^semantic.Semantic,
	src:            string,
	sf:             ^source.Source_File,
	opts:           JS_Lint_Options,
	enabled:        _JS_Rule_Mask,
	bag:            ^diag.Diag_Bag,
	local_bag:      diag.Diag_Bag,
	a:              ^arena.Arena,
	work_alloc:     mem.Allocator,
	source_id:      sp.Source_Id,
	prog_base:      u32,
	emit_base:      u32,
	is_ts:          bool,
	is_dts:         bool,
	is_jsx:         bool,
	direct_push:    bool,
	local_inited:   bool,
	stopped:        bool,
	ambient_depth:  int,
	type_ctx_depth: int,
	fn_depth:       int,
	in_expr_stmt:   bool,
	in_stmt_list:   bool,
	prev_list_stmt: ast.Stmt,
	in_async_fn:    bool,
	loop_depth:     u16,
	finally_depth:  u16,
	label_depth:    u16,

	// Uninitialized stack-backed control/reduce stacks (zero 4.5 KiB memset, zero runtime append calls).
	ctrl_stack:     ^[128]_Control_Frame,
	ctrl_len:       int,
	reduce_stack:   ^[16]_Reduce_Frame,
	reduce_len:     int,

	// Symbol exemption bitset indexed by Symbol_Id (for `no-unused-vars`).
	exempt_symbols: []bool,

	// Names declared inside top-level `declare global { ... }` blocks (for `no-undef`).
	declared_globs: [dynamic]string,

	// Local identifiers imported from `child_process` / `node:child_process` (and shadowed non-cp locals).
	cp_exec_ids:      [dynamic]string, // direct exec/execSync imports from child_process
	cp_spawn_ids:     [dynamic]string, // direct spawn/spawnSync imports from child_process
	cp_ns_ids:        [dynamic]string, // namespace/default child_process imports
	non_cp_local_ids: [dynamic]string, // top-level non-child_process exec/execSync/spawn/spawnSync bindings

	// Astro JS/TS rule tracking (zero alloc).
	astro_await_render_call:  ^ast.Call_Expr,
	astro_promise_depth:      u16,
	has_astro_content_import: bool,
	has_astro_zod_import:     bool,
	emitted_astro_zod_insert: bool,
}

// =============================================================================
// Shared Source Slicing, Control-Flow & Diagnostic Helpers
// =============================================================================

// Extract raw source text for AST span `s` (handles prog_base cleanly).
@(private = "package", require_results)
_src_slice :: #force_inline proc "contextless" (l: ^_Linter, s: sp.Span) -> (string, bool) {
	if !sp.is_valid(s) {
		return "", false
	}
	local, ok := sp.unshift(s, l.prog_base)
	if !ok {
		return "", false
	}
	return sp.slice(local, l.src)
}

// Extract UTF-8 string value from a String_Literal (returns "", false on lone surrogates).
@(private = "package", require_results)
_string_lit_value :: #force_inline proc "contextless" (lit: ^ast.String_Literal) -> (string, bool) {
	if lit == nil || .Has_Lone_Surrogate in lit.flags {
		return "", false
	}
	return str.js_str_as_utf8(lit.value)
}

// Extract static UTF-8 string from a String_Literal or no-substitution Template_Literal.
@(private = "package", require_results)
_static_string_expr :: proc "contextless" (e: ast.Expr) -> (string, bool) {
	unwrapped := ast.expr_without_parens(e)
	#partial switch v in unwrapped {
	case ^ast.String_Literal:
		return _string_lit_value(v)
	case ^ast.Template_Literal:
		if v == nil || len(v.expressions) != 0 || len(v.quasis) != 1 {
			return "", false
		}
		q := &v.quasis[0]
		if .Cooked_Invalid in q.flags || .Has_Lone_Surrogate in q.flags {
			return "", false
		}
		return str.js_str_as_utf8(q.cooked)
	}
	return "", false
}

// Return true iff currently inside a loop without crossing a function boundary.
@(private = "package", require_results)
_in_loop :: #force_inline proc "contextless" (l: ^_Linter) -> bool {
	return l.loop_depth > 0
}

// Return true iff the innermost enclosing function is `async`.
@(private = "package", require_results)
_in_async_fn :: #force_inline proc "contextless" (l: ^_Linter) -> bool {
	return l.in_async_fn
}

@(private = "package")
_push_ctrl :: #force_inline proc "contextless" (l: ^_Linter, frame: _Control_Frame) -> bool {
	if l.ctrl_len >= len(l.ctrl_stack) {
		return false
	}
	f := frame
	switch f.kind {
	case .Loop:
		l.loop_depth += 1
	case .Finally:
		l.finally_depth += 1
	case .Label:
		l.label_depth += 1
	case .Function_Sync:
		f.prev_loop_depth = l.loop_depth
		f.prev_finally_depth = l.finally_depth
		f.prev_label_depth = l.label_depth
		f.prev_in_async = l.in_async_fn
		l.loop_depth = 0
		l.finally_depth = 0
		l.label_depth = 0
		l.in_async_fn = false
	case .Function_Async:
		f.prev_loop_depth = l.loop_depth
		f.prev_finally_depth = l.finally_depth
		f.prev_label_depth = l.label_depth
		f.prev_in_async = l.in_async_fn
		l.loop_depth = 0
		l.finally_depth = 0
		l.label_depth = 0
		l.in_async_fn = true
	case .Switch:
	}
	#no_bounds_check l.ctrl_stack[l.ctrl_len] = f
	l.ctrl_len += 1
	return true
}

@(private = "package")
_pop_ctrl :: #force_inline proc "contextless" (l: ^_Linter, pushed: bool) {
	if !pushed || l.ctrl_len <= 0 {
		return
	}
	l.ctrl_len -= 1
	#no_bounds_check f := l.ctrl_stack[l.ctrl_len]
	switch f.kind {
	case .Loop:
		l.loop_depth -= 1
	case .Finally:
		l.finally_depth -= 1
	case .Label:
		l.label_depth -= 1
	case .Function_Sync, .Function_Async:
		l.loop_depth = f.prev_loop_depth
		l.finally_depth = f.prev_finally_depth
		l.label_depth = f.prev_label_depth
		l.in_async_fn = f.prev_in_async
	case .Switch:
	}
}

@(private = "package")
_mark_symbol_exempt :: #force_inline proc "contextless" (l: ^_Linter, sym_id: syntax.Symbol_Id) {
	if !syntax.symbol_id_is_none(sym_id) && int(sym_id) < len(l.exempt_symbols) {
		l.exempt_symbols[sym_id] = true
	}
}

@(private = "package")
_mark_pattern_exempt :: proc(l: ^_Linter, pat: ast.Binding_Pattern) {
	if len(l.exempt_symbols) == 0 || pat == nil {
		return
	}
	switch p in pat {
	case ^ast.Binding_Ident:
		if p != nil {
			_mark_symbol_exempt(l, p.symbol_id)
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				_mark_pattern_exempt(l, prop.value)
			}
			if p.rest != nil {
				_mark_pattern_exempt(l, p.rest.argument)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(ast.Binding_Pattern); ok {
					_mark_pattern_exempt(l, bp)
				}
			}
			if p.rest != nil {
				_mark_pattern_exempt(l, p.rest.argument)
			}
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			_mark_pattern_exempt(l, p.left)
		}
	case ^ast.Invalid_Binding:
	}
}

@(private = "package")
_mark_params_exempt :: proc(l: ^_Linter, params: ^ast.Formal_Parameters) {
	if len(l.exempt_symbols) == 0 || params == nil {
		return
	}
	for &item in params.items {
		_mark_pattern_exempt(l, item.pattern)
	}
	if params.rest != nil && params.rest.rest != nil {
		_mark_pattern_exempt(l, params.rest.rest.argument)
	}
}

@(private = "package")
_mark_type_params_exempt :: proc(l: ^_Linter, tp: ^ast.Ts_Type_Parameter_Declaration) {
	if len(l.exempt_symbols) == 0 || tp == nil {
		return
	}
	for &p in tp.params {
		if p.name != nil {
			_mark_symbol_exempt(l, p.name.symbol_id)
		}
	}
}

@(private = "package")
_mark_decl_exempt :: proc(l: ^_Linter, decl: ast.Decl) {
	if len(l.exempt_symbols) == 0 {
		return
	}
	switch d in decl {
	case ^ast.Variable_Declaration:
		if d != nil {
			for &vd in d.declarations {
				_mark_pattern_exempt(l, vd.binding)
			}
		}
	case ^ast.Function_Node:
		if d != nil && d.name != nil {
			_mark_symbol_exempt(l, d.name.symbol_id)
		}
	case ^ast.Class_Node:
		if d != nil && d.name != nil {
			_mark_symbol_exempt(l, d.name.symbol_id)
		}
	case ^ast.Ts_Enum_Declaration:
		if d != nil && d.name != nil {
			_mark_symbol_exempt(l, d.name.symbol_id)
		}
	case ^ast.Ts_Type_Alias_Declaration:
		if d != nil && d.name != nil {
			_mark_symbol_exempt(l, d.name.symbol_id)
		}
	case ^ast.Ts_Interface_Declaration:
		if d != nil && d.name != nil {
			_mark_symbol_exempt(l, d.name.symbol_id)
		}
	case ^ast.Ts_Module_Declaration:
		if d != nil {
			if id, ok := d.name.(^ast.Binding_Ident); ok && id != nil {
				_mark_symbol_exempt(l, id.symbol_id)
			}
		}
	case ^ast.Ts_Import_Equals_Declaration:
		if d != nil && d.name != nil {
			_mark_symbol_exempt(l, d.name.symbol_id)
		}
	}
}

// Emit a lint diagnostic (with optional single inline fix) on the cold path.
@(private = "package", cold)
_emit_diag :: #force_no_inline proc(
	l: ^_Linter,
	rule_id: lint_core.Rule_Id,
	node_span: sp.Span,
	expected: string = "",
	found: string = "",
	hint: string = "",
	has_fix: bool = false,
	fix_span: sp.Span = sp.SPAN_NONE,
	fix_replacement: string = "",
	fix_safety: diag.Fix_Safety = .Safe,
) {
	if l.stopped || !sp.is_valid(node_span) {
		return
	}
	sev, ok := lint_core.to_diag_severity(lint_core.rule_severity(l.opts.rules, rule_id))
	if !ok {
		return
	}
	shifted, shift_ok := sp.shift(node_span, l.emit_base)
	if !shift_ok {
		return
	}

	meta := lint_core.ALL_RULES[rule_id]
	d := diag.Diagnostic{
		span      = shifted,
		source_id = l.source_id,
		code      = diag.Diag_Code(meta.code),
		severity  = sev,
		tag       = meta.name,
		expected  = expected,
		found     = found,
		hint      = hint,
	}

	if has_fix && sp.is_valid(fix_span) {
		if shifted_fix, fix_ok := sp.shift(fix_span, l.emit_base); fix_ok {
			diag.diag_set_fix(
				&d,
				diag.Fix_Edit{span = shifted_fix, replacement = fix_replacement},
				fix_safety,
			)
		}
	}

	_push_diag(l, d)
}

// Emit a lint diagnostic with an explicit diag.Severity (used by 2-tier complexity rules).
@(private = "package", cold)
_emit_diag_with_severity :: #force_no_inline proc(
	l: ^_Linter,
	rule_id: lint_core.Rule_Id,
	sev: diag.Severity,
	node_span: sp.Span,
	expected: string = "",
	found: string = "",
	hint: string = "",
) {
	if l.stopped || !sp.is_valid(node_span) {
		return
	}
	shifted, shift_ok := sp.shift(node_span, l.emit_base)
	if !shift_ok {
		return
	}
	meta := lint_core.ALL_RULES[rule_id]
	d := diag.Diagnostic{
		span      = shifted,
		source_id = l.source_id,
		code      = diag.Diag_Code(meta.code),
		severity  = sev,
		tag       = meta.name,
		expected  = expected,
		found     = found,
		hint      = hint,
	}
	_push_diag(l, d)
}

// Emit a lint diagnostic with a multi-edit fix (shifted by emit_base) on the cold path.
@(private = "package", cold)
_emit_diag_multi_fix :: #force_no_inline proc(
	l: ^_Linter,
	rule_id: lint_core.Rule_Id,
	node_span: sp.Span,
	edits: []diag.Fix_Edit,
	expected: string = "",
	found: string = "",
	hint: string = "",
	fix_safety: diag.Fix_Safety = .Safe,
) {
	if l.stopped || !sp.is_valid(node_span) {
		return
	}
	sev, ok := lint_core.to_diag_severity(lint_core.rule_severity(l.opts.rules, rule_id))
	if !ok {
		return
	}
	shifted, shift_ok := sp.shift(node_span, l.emit_base)
	if !shift_ok {
		return
	}

	meta := lint_core.ALL_RULES[rule_id]
	d := diag.Diagnostic{
		span      = shifted,
		source_id = l.source_id,
		code      = diag.Diag_Code(meta.code),
		severity  = sev,
		tag       = meta.name,
		expected  = expected,
		found     = found,
		hint      = hint,
	}

	if len(edits) > 0 && len(edits) <= 8 {
		buf: [8]diag.Fix_Edit = ---
		valid := true
		for ed, i in edits {
			if !sp.is_valid(ed.span) {
				valid = false
				break
			}
			sh, ok_sh := sp.shift(ed.span, l.emit_base)
			if !ok_sh {
				valid = false
				break
			}
			buf[i] = diag.Fix_Edit{span = sh, replacement = ed.replacement}
		}
		if valid {
			// Safe: _push_diag always synchronously deep-clones fixes into an owns_cloned_strings bag.
			diag.diag_set_fixes(&d, ([^]diag.Fix_Edit)(rawptr(&buf[0]))[:len(edits)], fix_safety)
		}
	}

	_push_diag(l, d)
}

@(private = "package", cold)
_push_diag :: #force_no_inline proc(l: ^_Linter, d: diag.Diagnostic) {
	if l.stopped {
		return
	}
	if l.direct_push {
		diag.bag_push(l.bag, d)
		if l.bag.truncated {
			l.stopped = true
		}
		return
	}

	if !l.local_inited {
		opts := diag.Bag_Options{
			unlimited = l.bag.unlimited,
		}
		if !l.bag.unlimited {
			limit := l.bag.max_diagnostics if l.bag.max_diagnostics > 0 else diag.DEFAULT_MAX_DIAGNOSTICS
			cur := u32(len(l.bag.items))
			if cur >= limit {
				l.bag.truncated = true
				l.stopped = true
				return
			}
			opts.max_diagnostics = limit - cur
		}
		if err := diag.bag_init(&l.local_bag, opts, l.work_alloc); err != .None {
			l.bag.truncated = true
			l.stopped = true
			return
		}
		l.local_bag.owns_cloned_strings = true
		l.local_inited = true
	}

	diag.bag_push(&l.local_bag, d)
	if l.local_bag.truncated {
		l.stopped = true
	}
}

// Concatenate up to 3 strings into a scratch arena slice (safe because _push_diag deep-clones).
@(private = "package", require_results)
_scratch_concat3 :: proc(l: ^_Linter, a, b, c: string) -> (string, bool) {
	total := len(a) + len(b) + len(c)
	if total == 0 {
		return "", true
	}
	buf, err := non_zero_make([]u8, total, l.work_alloc)
	if err != nil {
		return "", false
	}
	pos := 0
	if len(a) > 0 {
		copy(buf[pos:], a)
		pos += len(a)
	}
	if len(b) > 0 {
		copy(buf[pos:], b)
		pos += len(b)
	}
	if len(c) > 0 {
		copy(buf[pos:], c)
	}
	return string(buf), true
}

// Check if `name` appears in a string slice.
@(private = "package", require_results)
_slice_contains_str :: proc "contextless" (items: []string, target: string) -> bool {
	for it in items {
		if it == target {
			return true
		}
	}
	return false
}

// Scan top-level statements for `declare global { ... }`, `child_process`, and Astro imports.
@(private = "file")
_prescan_program :: proc(l: ^_Linter, prog: ^ast.Program) {
	need_global := (.No_Undef in l.enabled) && (.Ts_Module_Declaration in prog.present_kinds)
	need_cp := .Security_No_Shell_Injection in l.enabled
	need_astro_imports :=
		(.Astro_No_Deprecated_Zod_Import in l.enabled) ||
		(.Astro_No_Deprecated_Entry_Render in l.enabled)

	if !need_global && !need_cp && !need_astro_imports {
		return
	}

	for stmt in prog.body {
		#partial switch s in stmt {
		case ^ast.Ts_Module_Declaration:
			if need_global && s != nil && s.kind == .Global {
				_collect_declare_global_names(&l.declared_globs, s)
			}
		case ^ast.Import_Declaration:
			if (need_cp || need_astro_imports) && s != nil && s.source != nil {
				if mod, ok := _string_lit_value(s.source); ok {
					if need_astro_imports {
						if mod == "astro:content" {
							l.has_astro_content_import = true
						} else if mod == "astro/zod" {
							l.has_astro_zod_import = true
						}
					}
					if need_cp {
						if _is_child_process_module(mod) {
							for spec in s.specifiers {
								switch sp_item in spec {
								case ^ast.Import_Default_Specifier:
									if sp_item != nil && sp_item.local != nil {
										_, _ = append(&l.cp_ns_ids, sp_item.local.name)
									}
								case ^ast.Import_Namespace_Specifier:
									if sp_item != nil && sp_item.local != nil {
										_, _ = append(&l.cp_ns_ids, sp_item.local.name)
									}
								case ^ast.Import_Specifier:
									if sp_item != nil && sp_item.local != nil {
										imp_name := _module_export_name_str(sp_item.imported)
										if imp_name == "exec" || imp_name == "execSync" {
											_, _ = append(&l.cp_exec_ids, sp_item.local.name)
										} else if imp_name == "spawn" || imp_name == "spawnSync" {
											_, _ = append(&l.cp_spawn_ids, sp_item.local.name)
										}
									}
								}
							}
						} else {
							for spec in s.specifiers {
								switch sp_item in spec {
								case ^ast.Import_Default_Specifier:
									if sp_item != nil && sp_item.local != nil && _is_shell_fn_name(sp_item.local.name) {
										_, _ = append(&l.non_cp_local_ids, sp_item.local.name)
									}
								case ^ast.Import_Namespace_Specifier:
									if sp_item != nil && sp_item.local != nil && _is_shell_fn_name(sp_item.local.name) {
										_, _ = append(&l.non_cp_local_ids, sp_item.local.name)
									}
								case ^ast.Import_Specifier:
									if sp_item != nil && sp_item.local != nil && _is_shell_fn_name(sp_item.local.name) {
										_, _ = append(&l.non_cp_local_ids, sp_item.local.name)
									}
								}
							}
						}
					}
				}
			}
		case ^ast.Function_Node:
			if need_cp && s != nil && s.name != nil && _is_shell_fn_name(s.name.name) {
				_, _ = append(&l.non_cp_local_ids, s.name.name)
			}
		case ^ast.Variable_Declaration:
			if need_cp && s != nil {
				_prescan_require_child_process(l, s)
			}
		case ^ast.Export_Declaration:
			if need_cp && s != nil {
				#partial switch d in s.declaration {
				case ^ast.Function_Node:
					if d != nil && d.name != nil && _is_shell_fn_name(d.name.name) {
						_, _ = append(&l.non_cp_local_ids, d.name.name)
					}
				case ^ast.Variable_Declaration:
					if d != nil {
						_prescan_require_child_process(l, d)
					}
				}
			}
		}
	}
}

@(private = "file")
_collect_declare_global_names :: proc(dst: ^[dynamic]string, mod: ^ast.Ts_Module_Declaration) {
	if mod == nil {
		return
	}
	blk, ok := mod.body.(^ast.Ts_Module_Block)
	if !ok || blk == nil {
		return
	}
	for stmt in blk.body {
		#partial switch s in stmt {
		case ^ast.Variable_Declaration:
			if s != nil {
				for &vd in s.declarations {
					_collect_pattern_names(dst, vd.binding)
				}
			}
		case ^ast.Function_Node:
			if s != nil && s.name != nil {
				_, _ = append(dst, s.name.name)
			}
		case ^ast.Class_Node:
			if s != nil && s.name != nil {
				_, _ = append(dst, s.name.name)
			}
		case ^ast.Ts_Enum_Declaration:
			if s != nil && s.name != nil {
				_, _ = append(dst, s.name.name)
			}
		case ^ast.Ts_Module_Declaration:
			if s != nil {
				if id, is_id := s.name.(^ast.Binding_Ident); is_id && id != nil {
					_, _ = append(dst, id.name)
				}
			}
		}
	}
}

@(private = "file")
_collect_pattern_names :: proc(dst: ^[dynamic]string, pat: ast.Binding_Pattern) {
	switch p in pat {
	case ^ast.Binding_Ident:
		if p != nil {
			_, _ = append(dst, p.name)
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				_collect_pattern_names(dst, prop.value)
			}
			if p.rest != nil {
				_collect_pattern_names(dst, p.rest.argument)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(ast.Binding_Pattern); ok {
					_collect_pattern_names(dst, bp)
				}
			}
			if p.rest != nil {
				_collect_pattern_names(dst, p.rest.argument)
			}
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			_collect_pattern_names(dst, p.left)
		}
	case ^ast.Invalid_Binding:
	}
}

@(private = "file")
_prescan_require_child_process :: proc(l: ^_Linter, decl: ^ast.Variable_Declaration) {
	for &vd in decl.declarations {
		if vd.init == nil || !_is_require_child_process(vd.init) {
			// Record locally declared `const exec = ...` / `let spawn = ...` that do NOT come from child_process.
			if id, is_id := vd.binding.(^ast.Binding_Ident); is_id && id != nil && _is_shell_fn_name(id.name) {
				_, _ = append(&l.non_cp_local_ids, id.name)
			}
			continue
		}
		#partial switch b in vd.binding {
		case ^ast.Binding_Ident:
			if b != nil {
				_, _ = append(&l.cp_ns_ids, b.name)
			}
		case ^ast.Object_Pattern:
			if b != nil {
				for &prop in b.properties {
					if id, ok := prop.value.(^ast.Binding_Ident); ok && id != nil {
						key_name := prop.ident_key.name
						if prop.key != nil {
							if kn, is_kn := prop.key.(^ast.Ident_Name); is_kn && kn != nil {
								key_name = kn.name
							}
						}
						if key_name == "exec" || key_name == "execSync" {
							_, _ = append(&l.cp_exec_ids, id.name)
						} else if key_name == "spawn" || key_name == "spawnSync" {
							_, _ = append(&l.cp_spawn_ids, id.name)
						}
					}
				}
			}
		}
	}
}

@(private = "file", require_results)
_is_shell_fn_name :: #force_inline proc "contextless" (name: string) -> bool {
	return name == "exec" || name == "execSync" || name == "spawn" || name == "spawnSync"
}

@(private = "package", require_results)
_is_child_process_module :: #force_inline proc "contextless" (mod: string) -> bool {
	return mod == "child_process" || mod == "node:child_process"
}

@(private = "package", require_results)
_is_require_child_process :: proc "contextless" (e: ast.Expr) -> bool {
	call, ok := ast.expr_without_parens(e).(^ast.Call_Expr)
	if !ok || call == nil || len(call.arguments) != 1 {
		return false
	}
	callee, is_id := ast.expr_without_parens(call.callee).(^ast.Ident_Ref)
	if !is_id || callee == nil || callee.name != "require" {
		return false
	}
	arg_expr, is_expr := ast.argument_as_expr(call.arguments[0])
	if !is_expr {
		return false
	}
	mod, is_str := _static_string_expr(arg_expr)
	return is_str && _is_child_process_module(mod)
}

@(private = "file", require_results)
_module_export_name_str :: proc "contextless" (n: ast.Module_Export_Name) -> string {
	switch v in n {
	case ^ast.Ident_Name:
		return v.name if v != nil else ""
	case ^ast.Ident_Ref:
		return v.name if v != nil else ""
	case ^ast.String_Literal:
		if s, ok := _string_lit_value(v); ok {
			return s
		}
		return ""
	}
	return ""
}

@(private = "package", require_results)
_ascii_lower_byte :: #force_inline proc "contextless" (b: u8) -> u8 {
	if b >= 'A' && b <= 'Z' {
		return b + ('a' - 'A')
	}
	return b
}

@(private = "package", require_results)
_has_comment_in_range :: proc "contextless" (src: string, start, end: u32) -> bool {
	if end <= start || uint(end) > uint(len(src)) {
		return false
	}
	s := src[start:end]
	n := len(s)
	for i := 0; i + 1 < n; i += 1 {
		if s[i] == '/' && (s[i + 1] == '/' || s[i + 1] == '*') {
			return true
		}
	}
	return false
}
