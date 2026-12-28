#+vet explicit-allocators
package lint_react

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

// Configuration for modern React 19 AST lint passes (`X14801..X14810`, `X14812..X14814`).
React_Lint_Options :: struct {
	rules:       ^lint_core.Rule_Config, // nil -> strict defaults from lint_core.ALL_RULES
	base_offset: u32,                    // added to emitted spans for embedded sources
	is_ts:       bool,
	is_jsx:      bool,
}

// Execution mode returned by `classify_program` for zero-overhead gating on non-React files.
React_Run_Flag :: enum u8 {
	JSX,
	Hooks,
}

React_Run_Mode :: bit_set[React_Run_Flag; u8]

// Zero-allocation fast gate classifying whether a parsed Program should run React JSX and/or Hooks rules.
// O(1) reject when rules are disabled or no JSX/Call_Expr nodes exist; otherwise O(len(prog.body)) prescan.
@(require_results)
classify_program :: proc "contextless" (
	prog: ^ast.Program,
	is_jsx: bool,
	cfg: ^lint_core.Rule_Config,
) -> React_Run_Mode {
	if prog == nil {
		return {}
	}
	enabled := _compute_react_enabled_mask(cfg)
	if enabled == {} {
		return {}
	}

	eff_jsx := is_jsx || source.descriptor_is_jsx(prog.source_desc)
	has_jsx_nodes := (.Jsx_Element in prog.present_kinds) || (.Jsx_Fragment in prog.present_kinds)

	jsx_cand := eff_jsx && has_jsx_nodes && ((enabled & _JSX_RULE_MASK) != {})
	hooks_cand := ((enabled & _HOOK_RULE_MASK) != {}) && (.Call_Expr in prog.present_kinds)
	if !jsx_cand && !hooks_cand {
		return {}
	}

	has_react_import, has_other_fw, has_local_custom_hook, has_imported_hook := _prescan_program_signals(prog)
	not_other_fw := has_react_import || !has_other_fw

	mode: React_Run_Mode

	// .JSX: ONLY if is_jsx AND JSX nodes are present AND at least one JSX/component rule is enabled
	// AND the file is not owned by another JSX framework (SolidJS / Vue JSX).
	if jsx_cand && not_other_fw {
		mode += {.JSX}
	}

	// .Hooks:
	// - In JSX files: activate on react import, local/imported custom hook, or JSX nodes (unless other framework).
	// - In non-JSX files: activate ONLY on react import OR local custom hook declaration (never on imported non-React `use*` utils).
	if hooks_cand && not_other_fw {
		if eff_jsx {
			if has_react_import || has_local_custom_hook || has_imported_hook || has_jsx_nodes {
				mode += {.Hooks}
			}
		} else {
			if has_react_import || has_local_custom_hook {
				mode += {.Hooks}
			}
		}
	}

	return mode
}

// Return true iff running React lint rules on `prog` requires `semantic.Semantic`.
@(require_results)
needs_semantic :: proc "contextless" (
	prog: ^ast.Program,
	is_jsx: bool,
	cfg: ^lint_core.Rule_Config,
) -> bool {
	mode := classify_program(prog, is_jsx, cfg)
	if mode == {} {
		return false
	}
	enabled := _compute_react_enabled_mask(cfg)
	if (.Hooks in mode) && ((enabled & _HOOK_SEMANTIC_MASK) != {}) {
		return true
	}
	if (.JSX in mode) && (.No_Array_Index_Key in enabled) && (.Call_Expr in prog.present_kinds) {
		return true
	}
	return false
}

// Lint a pre-parsed JS/TS/JSX/TSX Program for modern React 19 rules.
// Supports reusable per-worker `scratch_arena` (P11) with aliasing guards and fast-skips non-React files.
lint_program :: proc(
	prog: ^ast.Program,
	sem: ^semantic.Semantic,
	src: string,
	sf: ^source.Source_File,
	opts: React_Lint_Options,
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

	is_jsx := opts.is_jsx || source.descriptor_is_jsx(prog.source_desc)
	mode := classify_program(prog, is_jsx, opts.rules)
	if mode == {} {
		return
	}

	enabled := _compute_react_enabled_mask(opts.rules)

	// P11 aliasing guard: borrow scratch_arena only when it does not alias bag or caller alloc.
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

	// Lazily build semantic model if caller passed nil and an enabled rule requires symbol resolution.
	need_sem :=
		((.Hooks in mode) && ((enabled & _HOOK_SEMANTIC_MASK) != {})) ||
		((.JSX in mode) && (.No_Array_Index_Key in enabled) && (.Call_Expr in prog.present_kinds))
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

	fn_buf: [64]_Fn_Frame = ---
	idx_buf: [16]_Index_Param_Frame = ---

	l := _React_Linter{
		prog             = prog,
		sem              = active_sem,
		src              = src,
		sf               = sf,
		opts             = opts,
		enabled          = enabled,
		mode             = mode,
		bag              = bag,
		a                = active_arena,
		work_alloc       = work_alloc,
		source_id        = source_id,
		prog_base        = prog.source_desc.base_offset,
		emit_base        = opts.base_offset,
		is_ts            = opts.is_ts || source.descriptor_is_ts(prog.source_desc),
		is_jsx           = is_jsx,
		direct_push      = bag.owns_cloned_strings,
		fn_stack         = &fn_buf,
		idx_stack        = &idx_buf,
		tracked_bindings = make([dynamic]_Tracked_Binding, 0, 0, work_alloc),
		react_ns_names   = make([dynamic]string, 0, 0, work_alloc),
		react_use_names  = make([dynamic]string, 0, 0, work_alloc),
	}

	if active_sem != nil {
		sym_count := int(semantic.scoping_symbol_count(&active_sem.scoping))
		if sym_count > 0 {
			apis, err := make([]_React_Api, sym_count, work_alloc)
			if err == nil {
				l.sym_apis = apis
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

	// Prescan top-level React imports & bindings.
	_prescan_react_imports(&l, prog)

	// Push top-level module frame and walk the AST once.
	_push_fn_frame(&l, _Fn_Frame{
		kind     = .Top_Level,
		scope_id = prog.scope_id,
		self_sym = syntax.SYMBOL_ID_NONE,
		props_sym = syntax.SYMBOL_ID_NONE,
	})
	_visit_stmts(&l, prog.body, true)
	_pop_fn_frame(&l)
}

// Convenience entry point: parse JS/TS/JSX/TSX source according to `desc`, then run `lint_program`.
lint_source :: proc(
	src: string,
	desc: source.Source_Descriptor,
	sf: ^source.Source_File,
	opts: React_Lint_Options,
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
	if _compute_react_enabled_mask(opts.rules) == {} {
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
// Internal Rule Masks, Types & Linter State
// =============================================================================

@(private = "package")
MAX_REACT_WALK_DEPTH :: 512

@(private = "package")
_React_Rule :: enum u8 {
	Rules_Of_Hooks,
	Jsx_Key,
	Jsx_No_Duplicate_Props,
	No_Nested_Component_Definitions,
	No_Danger_With_Children,
	Void_Dom_Elements_No_Children,
	No_Set_State_In_Render,
	Exhaustive_Deps,
	No_Set_State_In_Effect,
	No_Refs_During_Render,
	No_Array_Index_Key,
	No_Unstable_Default_Props,
	No_Children_Prop,
}

#assert(len(_React_Rule) == 13)

@(private = "package")
_React_Rule_Mask :: bit_set[_React_Rule; u16]

@(private = "package")
_JSX_RULE_MASK :: _React_Rule_Mask{
	.Jsx_Key,
	.Jsx_No_Duplicate_Props,
	.No_Danger_With_Children,
	.Void_Dom_Elements_No_Children,
	.No_Array_Index_Key,
	.No_Children_Prop,
	.No_Nested_Component_Definitions,
	.No_Unstable_Default_Props,
}

@(private = "package")
_HOOK_RULE_MASK :: _React_Rule_Mask{
	.Rules_Of_Hooks,
	.No_Set_State_In_Render,
	.Exhaustive_Deps,
	.No_Set_State_In_Effect,
	.No_Refs_During_Render,
	.No_Nested_Component_Definitions,
	.No_Unstable_Default_Props,
}

@(private = "package")
_HOOK_SEMANTIC_MASK :: _React_Rule_Mask{
	.Rules_Of_Hooks,
	.No_Set_State_In_Render,
	.Exhaustive_Deps,
	.No_Set_State_In_Effect,
	.No_Refs_During_Render,
}

@(private = "package", rodata)
_REACT_RULE_TO_CORE := [_React_Rule]lint_core.Rule_Id{
	.Rules_Of_Hooks                  = .React_Rules_Of_Hooks,
	.Jsx_Key                         = .React_Jsx_Key,
	.Jsx_No_Duplicate_Props          = .React_Jsx_No_Duplicate_Props,
	.No_Nested_Component_Definitions = .React_No_Nested_Component_Definitions,
	.No_Danger_With_Children         = .React_No_Danger_With_Children,
	.Void_Dom_Elements_No_Children   = .React_Void_Dom_Elements_No_Children,
	.No_Set_State_In_Render          = .React_No_Set_State_In_Render,
	.Exhaustive_Deps                 = .React_Exhaustive_Deps,
	.No_Set_State_In_Effect          = .React_No_Set_State_In_Effect,
	.No_Refs_During_Render           = .React_No_Refs_During_Render,
	.No_Array_Index_Key              = .React_No_Array_Index_Key,
	.No_Unstable_Default_Props       = .React_No_Unstable_Default_Props,
	.No_Children_Prop                = .React_No_Children_Prop,
}

@(private = "file", require_results)
_compute_react_enabled_mask :: proc "contextless" (cfg: ^lint_core.Rule_Config) -> _React_Rule_Mask {
	mask: _React_Rule_Mask
	for r in _React_Rule {
		if lint_core.rule_enabled(cfg, _REACT_RULE_TO_CORE[r]) {
			mask += {r}
		}
	}
	return mask
}

@(private = "package")
_React_Api :: enum u8 {
	None = 0,
	React_Namespace,
	Use, // React 19 use() — ONLY when explicitly imported from "react" or React.use()
	Use_State,
	Use_Reducer,
	Use_Ref,
	Create_Ref,
	Use_Effect,
	Use_Layout_Effect,
	Use_Insertion_Effect,
	Use_Memo,
	Use_Callback,
	Use_Imperative_Handle,
	Use_Transition,
	Use_Action_State,
	Use_Optimistic,
	Use_Effect_Event,
	Memo,
	Forward_Ref,
}

@(private = "package")
_Fn_Context_Kind :: enum u8 {
	Top_Level,
	Component,
	Custom_Hook,
	Render_Hook,
	Memo_Callback,
	Class_Render,
	Other,
}

@(private = "package")
_Tracked_Binding_Kind :: enum u8 {
	State_Setter,
	Ref,
	Stable_Dispatch,
	Effect_Event,
}

@(private = "package")
_Tracked_Binding :: struct {
	sym_id: syntax.Symbol_Id,
	name:   string,
	kind:   _Tracked_Binding_Kind,
}

@(private = "package")
_Fn_Frame :: struct {
	kind:            _Fn_Context_Kind,
	scope_id:        syntax.Scope_Id,
	self_sym:        syntax.Symbol_Id,
	props_sym:       syntax.Symbol_Id,
	props_name:      string,
	branch_depth:    u16,
	loop_depth:      u16,
	try_catch_depth: u16,
	finally_depth:   u16,
	bindings_start:  int,
	seen_early_exit: bool,
	is_hook_host:    bool,
	is_render_sync:  bool,
	is_comp_or_hook: bool,
}

@(private = "package")
_Index_Param_Frame :: struct {
	sym_id: syntax.Symbol_Id,
	name:   string,
}

@(private = "package")
_React_Linter :: struct {
	prog:                   ^ast.Program,
	sem:                    ^semantic.Semantic,
	src:                    string,
	sf:                     ^source.Source_File,
	opts:                   React_Lint_Options,
	enabled:                _React_Rule_Mask,
	mode:                   React_Run_Mode,
	bag:                    ^diag.Diag_Bag,
	local_bag:              diag.Diag_Bag,
	a:                      ^arena.Arena,
	work_alloc:             mem.Allocator,
	source_id:              sp.Source_Id,
	prog_base:              u32,
	emit_base:              u32,
	is_ts:                  bool,
	is_jsx:                 bool,
	direct_push:            bool,
	local_inited:           bool,
	stopped:                bool,
	enclosing_comp_or_hook: int,
	walk_depth:             int,

	// Stack-backed function & array-index-param stacks (zero memset, zero alloc).
	fn_stack:         ^[64]_Fn_Frame,
	fn_len:           int,
	idx_stack:        ^[16]_Index_Param_Frame,
	idx_len:          int,

	// Per-component tracked bindings (state setters, refs, stable dispatches, effect events).
	tracked_bindings: [dynamic]_Tracked_Binding,

	// Resolved React API kind per Symbol_Id (indexed by Symbol_Id when sem != nil).
	sym_apis:         []_React_Api,
	react_ns_names:   [dynamic]string,
	react_use_names:  [dynamic]string,
}

// =============================================================================
// Zero-Allocation Top-Level Classification Prescan
// =============================================================================

@(private = "file", require_results)
_str_has_prefix :: #force_inline proc "contextless" (s, prefix: string) -> bool {
	return len(s) >= len(prefix) && s[:len(prefix)] == prefix
}

@(private = "package", require_results)
_is_react_module :: proc "contextless" (mod: string) -> bool {
	return mod == "react" ||
		_str_has_prefix(mod, "react/") ||
		mod == "react-dom" ||
		_str_has_prefix(mod, "react-dom/") ||
		mod == "preact/hooks" ||
		mod == "preact/compat"
}

@(private = "package", require_results)
_is_react_core_module :: proc "contextless" (mod: string) -> bool {
	return mod == "react" || mod == "preact/hooks" || mod == "preact/compat"
}

@(private = "file", require_results)
_is_other_framework_module :: proc "contextless" (mod: string) -> bool {
	return mod == "vue" ||
		_str_has_prefix(mod, "@vue/") ||
		_str_has_prefix(mod, "@vueuse/") ||
		mod == "vue-router" ||
		mod == "pinia" ||
		mod == "nuxt" ||
		_str_has_prefix(mod, "nuxt/") ||
		mod == "#imports" ||
		mod == "svelte" ||
		_str_has_prefix(mod, "svelte/") ||
		mod == "solid-js" ||
		_str_has_prefix(mod, "solid-js/") ||
		_str_has_prefix(mod, "@angular/")
}

@(private = "package", require_results)
_is_hook_name :: #force_inline proc "contextless" (name: string) -> bool {
	return len(name) >= 4 && name[0] == 'u' && name[1] == 's' && name[2] == 'e' && name[3] >= 'A' && name[3] <= 'Z'
}

@(private = "package", require_results)
_is_component_name :: #force_inline proc "contextless" (name: string) -> bool {
	return len(name) >= 1 && name[0] >= 'A' && name[0] <= 'Z'
}

@(private = "package", require_results)
_string_lit_value :: #force_inline proc "contextless" (lit: ^ast.String_Literal) -> (string, bool) {
	if lit == nil || .Has_Lone_Surrogate in lit.flags {
		return "", false
	}
	return str.js_str_as_utf8(lit.value)
}

@(private = "package", require_results)
_module_export_name_str :: proc "contextless" (name: ast.Module_Export_Name) -> string {
	switch n in name {
	case ^ast.Ident_Name:
		return n.name if n != nil else ""
	case ^ast.Ident_Ref:
		return n.name if n != nil else ""
	case ^ast.String_Literal:
		if v, ok := _string_lit_value(n); ok {
			return v
		}
		return ""
	}
	return ""
}

@(private = "file", require_results)
_extract_require_specifier :: proc "contextless" (e: ast.Expr) -> (string, bool) {
	unwrapped := ast.expr_without_parens(e)
	call, ok := unwrapped.(^ast.Call_Expr)
	if !ok || call == nil || len(call.arguments) != 1 {
		return "", false
	}
	callee_id, is_id := ast.expr_without_parens(call.callee).(^ast.Ident_Ref)
	if !is_id || callee_id == nil || callee_id.name != "require" {
		return "", false
	}
	arg_expr, is_expr := ast.argument_as_expr(call.arguments[0])
	if !is_expr {
		return "", false
	}
	lit, is_lit := ast.expr_without_parens(arg_expr).(^ast.String_Literal)
	if !is_lit {
		return "", false
	}
	return _string_lit_value(lit)
}

@(private = "file")
_prescan_var_decl_signals :: proc "contextless" (
	vd_decl: ^ast.Variable_Declaration,
	has_react: ^bool,
	has_other: ^bool,
	has_hook: ^bool,
) {
	if vd_decl == nil {
		return
	}
	for &vd in vd_decl.declarations {
		if id, ok := vd.binding.(^ast.Binding_Ident); ok && id != nil {
			if _is_hook_name(id.name) {
				has_hook^ = true
			}
		}
		if vd.init != nil {
			if mod, ok := _extract_require_specifier(vd.init); ok {
				if _is_react_module(mod) {
					has_react^ = true
				} else if _is_other_framework_module(mod) {
					has_other^ = true
				}
			}
		}
	}
}

@(private = "file", require_results)
_prescan_program_signals :: proc "contextless" (
	prog: ^ast.Program,
) -> (
	has_react_import: bool,
	has_other_fw: bool,
	has_local_custom_hook: bool,
	has_imported_hook: bool,
) {
	for stmt in prog.body {
		#partial switch s in stmt {
		case ^ast.Import_Declaration:
			if s == nil || s.import_kind == .Type || s.source == nil {
				continue
			}
			if mod, ok := _string_lit_value(s.source); ok {
				if _is_react_module(mod) {
					has_react_import = true
				} else if _is_other_framework_module(mod) {
					has_other_fw = true
				}
			}
			for spec in s.specifiers {
				if sp_item, ok := spec.(^ast.Import_Specifier); ok && sp_item != nil && sp_item.import_kind != .Type {
					if sp_item.local != nil && _is_hook_name(sp_item.local.name) {
						has_imported_hook = true
					} else if _is_hook_name(_module_export_name_str(sp_item.imported)) {
						has_imported_hook = true
					}
				}
			}
		case ^ast.Function_Node:
			if s != nil && s.name != nil && _is_hook_name(s.name.name) {
				has_local_custom_hook = true
			}
		case ^ast.Variable_Declaration:
			_prescan_var_decl_signals(s, &has_react_import, &has_other_fw, &has_local_custom_hook)
		case ^ast.Export_Declaration:
			if s == nil || s.export_kind == .Type {
				continue
			}
			#partial switch d in s.declaration {
			case ^ast.Function_Node:
				if d != nil && d.name != nil && _is_hook_name(d.name.name) {
					has_local_custom_hook = true
				}
			case ^ast.Variable_Declaration:
				_prescan_var_decl_signals(d, &has_react_import, &has_other_fw, &has_local_custom_hook)
			}
		case ^ast.Export_Default_Declaration:
			if s != nil {
				if fn, ok := s.declaration.(^ast.Function_Node); ok && fn != nil && fn.name != nil && _is_hook_name(fn.name.name) {
					has_local_custom_hook = true
				}
			}
		}
	}
	return
}

// =============================================================================
// React Import & API Resolution
// =============================================================================

@(private = "package", require_results)
_api_from_name :: proc "contextless" (name: string, allow_use: bool) -> _React_Api {
	switch name {
	case "use":
		return .Use if allow_use else .None
	case "useState":
		return .Use_State
	case "useReducer":
		return .Use_Reducer
	case "useRef":
		return .Use_Ref
	case "createRef":
		return .Create_Ref
	case "useEffect":
		return .Use_Effect
	case "useLayoutEffect":
		return .Use_Layout_Effect
	case "useInsertionEffect":
		return .Use_Insertion_Effect
	case "useMemo":
		return .Use_Memo
	case "useCallback":
		return .Use_Callback
	case "useImperativeHandle":
		return .Use_Imperative_Handle
	case "useTransition":
		return .Use_Transition
	case "useActionState":
		return .Use_Action_State
	case "useOptimistic":
		return .Use_Optimistic
	case "useEffectEvent":
		return .Use_Effect_Event
	case "memo":
		return .Memo
	case "forwardRef":
		return .Forward_Ref
	}
	return .None
}

@(private = "file")
_record_sym_api :: proc(l: ^_React_Linter, id: ^ast.Binding_Ident, api: _React_Api) {
	if id == nil || api == .None {
		return
	}
	if !syntax.symbol_id_is_none(id.symbol_id) && int(id.symbol_id) < len(l.sym_apis) {
		l.sym_apis[id.symbol_id] = api
	}
	if api == .React_Namespace {
		_, _ = append(&l.react_ns_names, id.name)
	} else if api == .Use {
		_, _ = append(&l.react_use_names, id.name)
	}
}

@(private = "file")
_prescan_react_imports :: proc(l: ^_React_Linter, prog: ^ast.Program) {
	for stmt in prog.body {
		#partial switch s in stmt {
		case ^ast.Import_Declaration:
			if s == nil || s.import_kind == .Type || s.source == nil {
				continue
			}
			mod, ok := _string_lit_value(s.source)
			if !ok || !_is_react_core_module(mod) {
				continue
			}
			allow_use := mod == "react"
			for spec in s.specifiers {
				switch sp_item in spec {
				case ^ast.Import_Default_Specifier:
					if sp_item != nil {
						_record_sym_api(l, sp_item.local, .React_Namespace)
					}
				case ^ast.Import_Namespace_Specifier:
					if sp_item != nil {
						_record_sym_api(l, sp_item.local, .React_Namespace)
					}
				case ^ast.Import_Specifier:
					if sp_item != nil && sp_item.import_kind != .Type {
						imp_name := _module_export_name_str(sp_item.imported)
						api := _api_from_name(imp_name, allow_use)
						if api != .None {
							_record_sym_api(l, sp_item.local, api)
						}
					}
				}
			}
		case ^ast.Variable_Declaration:
			_prescan_require_react(l, s)
		case ^ast.Export_Declaration:
			if s != nil {
				if vd, ok := s.declaration.(^ast.Variable_Declaration); ok {
					_prescan_require_react(l, vd)
				}
			}
		}
	}
}

@(private = "file")
_prescan_require_react :: proc(l: ^_React_Linter, decl: ^ast.Variable_Declaration) {
	if decl == nil {
		return
	}
	for &vd in decl.declarations {
		if vd.init == nil {
			continue
		}
		mod, ok := _extract_require_specifier(vd.init)
		if !ok || !_is_react_core_module(mod) {
			continue
		}
		allow_use := mod == "react"
		#partial switch b in vd.binding {
		case ^ast.Binding_Ident:
			_record_sym_api(l, b, .React_Namespace)
		case ^ast.Object_Pattern:
			if b != nil {
				for &prop in b.properties {
					if id, is_id := prop.value.(^ast.Binding_Ident); is_id && id != nil {
						key_name := prop.ident_key.name
						if prop.key != nil {
							if kn, is_kn := prop.key.(^ast.Ident_Name); is_kn && kn != nil {
								key_name = kn.name
							}
						}
						api := _api_from_name(key_name, allow_use)
						if api != .None {
							_record_sym_api(l, id, api)
						}
					}
				}
			}
		}
	}
}

// Resolve `Ident_Ref` to its semantic `Symbol_Id` (or `SYMBOL_ID_NONE` if unresolved / no sem).
@(private = "package", require_results)
_resolve_ident_symbol :: #force_inline proc "contextless" (
	l: ^_React_Linter,
	ref: ^ast.Ident_Ref,
) -> syntax.Symbol_Id {
	if ref == nil || l.sem == nil || syntax.reference_id_is_none(ref.reference_id) {
		return syntax.SYMBOL_ID_NONE
	}
	return semantic.scoping_reference_symbol(&l.sem.scoping, ref.reference_id)
}

// Return true iff `ref` resolves to a React namespace import (`import React from "react"` / `import * as React`)
// or an unresolved global `React` identifier.
@(private = "package", require_results)
_is_react_namespace_ref :: proc "contextless" (l: ^_React_Linter, ref: ^ast.Ident_Ref) -> bool {
	if ref == nil {
		return false
	}
	if l.sem != nil {
		sym_id := _resolve_ident_symbol(l, ref)
		if !syntax.symbol_id_is_none(sym_id) {
			return int(sym_id) < len(l.sym_apis) && l.sym_apis[sym_id] == .React_Namespace
		}
		return ref.name == "React"
	}
	for ns in l.react_ns_names {
		if ns == ref.name {
			return true
		}
	}
	return ref.name == "React"
}

// Resolve a call callee to a known `_React_Api` plus whether it is a React hook call (`is_hook`)
// and its display name (`hook_name`).
// Strict FP guard: NEVER treats `obj.useFoo()` (unless `obj` is React namespace) or `app.use()` as hooks!
@(private = "package", require_results)
_classify_call_callee :: proc "contextless" (
	l: ^_React_Linter,
	callee: ast.Expr,
) -> (
	api: _React_Api,
	is_hook: bool,
	is_react_use: bool,
	hook_name: string,
) {
	unwrapped := _unwrap_expr(callee)
	#partial switch c in unwrapped {
	case ^ast.Ident_Ref:
		if c == nil {
			return .None, false, false, ""
		}
		if l.sem != nil {
			sym_id := _resolve_ident_symbol(l, c)
			if !syntax.symbol_id_is_none(sym_id) && int(sym_id) < len(l.sym_apis) {
				sym_api := l.sym_apis[sym_id]
				if sym_api != .None {
					if sym_api == .Use {
						return .Use, true, true, c.name
					}
					if sym_api == .Memo || sym_api == .Forward_Ref || sym_api == .Create_Ref || sym_api == .React_Namespace {
						return sym_api, false, false, c.name
					}
					return sym_api, true, false, c.name
				}
				// Symbol is declared locally (not imported directly from "react").
				// If it is named `use[A-Z]*`, it's a custom hook!
				if _is_hook_name(c.name) {
					// If imported from another module (e.g. re-exported wrapper or testing util),
					// still recognize standard React hook names only if it is an import.
					flags := semantic.scoping_symbol_flags(&l.sem.scoping, sym_id)
					if .Import in flags {
						return _api_from_name(c.name, false), true, false, c.name
					}
					return .None, true, false, c.name
				}
				// Local symbol named `use` or non-hook: NEVER React 19 `use()`.
				return .None, false, false, ""
			}
		} else {
			for u in l.react_use_names {
				if u == c.name {
					return .Use, true, true, c.name
				}
			}
		}

		// Unresolved global identifier (or no semantic info): match canonical names (except bare `use`).
		cand := _api_from_name(c.name, false)
		if cand != .None {
			if cand == .Memo || cand == .Forward_Ref || cand == .Create_Ref {
				return cand, false, false, c.name
			}
			return cand, true, false, c.name
		}
		if _is_hook_name(c.name) {
			return .None, true, false, c.name
		}
		return .None, false, false, ""

	case ^ast.Static_Member_Expr:
		if c == nil {
			return .None, false, false, ""
		}
		obj_id, is_id := _unwrap_expr(c.object).(^ast.Ident_Ref)
		if !is_id || !_is_react_namespace_ref(l, obj_id) {
			return .None, false, false, ""
		}
		prop := c.property.name
		if prop == "use" {
			return .Use, true, true, "React.use"
		}
		cand := _api_from_name(prop, false)
		if cand != .None {
			if cand == .Memo || cand == .Forward_Ref || cand == .Create_Ref {
				return cand, false, false, prop
			}
			return cand, true, false, prop
		}
		if _is_hook_name(prop) {
			return .None, true, false, prop
		}
		return .None, false, false, ""
	}
	return .None, false, false, ""
}

// Unwrap parentheses, TS assertions (`as`, `satisfies`, `<T>x`), non-null `!`, and instantiation expressions.
@(private = "package", require_results)
_unwrap_expr :: proc "contextless" (e: ast.Expr) -> ast.Expr {
	cur := e
	for cur != nil {
		#partial switch v in cur {
		case ^ast.Paren_Expr:
			cur = v.expression
		case ^ast.Ts_As_Expr:
			cur = v.expression
		case ^ast.Ts_Satisfies_Expr:
			cur = v.expression
		case ^ast.Ts_Type_Assertion:
			cur = v.expression
		case ^ast.Ts_Non_Null_Expr:
			cur = v.expression
		case ^ast.Ts_Instantiation_Expr:
			cur = v.expression
		case:
			return cur
		}
	}
	return cur
}

// =============================================================================
// Stack Management & Diagnostic Emission
// =============================================================================

@(private = "package")
_push_fn_frame :: proc(l: ^_React_Linter, frame: _Fn_Frame) -> bool {
	if l.fn_len >= len(l.fn_stack) {
		return false
	}
	f := frame
	f.bindings_start = len(l.tracked_bindings)
	f.is_hook_host = f.kind == .Component || f.kind == .Custom_Hook || f.kind == .Render_Hook
	f.is_render_sync = f.is_hook_host || f.kind == .Memo_Callback
	f.is_comp_or_hook = f.kind == .Component || f.kind == .Custom_Hook || f.kind == .Class_Render
	if f.kind == .Memo_Callback && l.fn_len > 0 {
		#no_bounds_check parent := l.fn_stack[l.fn_len - 1]
		f.branch_depth = parent.branch_depth
		f.loop_depth = parent.loop_depth
		f.seen_early_exit = parent.seen_early_exit
	}
	if f.is_comp_or_hook {
		l.enclosing_comp_or_hook += 1
	}
	#no_bounds_check l.fn_stack[l.fn_len] = f
	l.fn_len += 1
	return true
}

@(private = "package")
_pop_fn_frame :: proc(l: ^_React_Linter) {
	if l.fn_len <= 0 {
		return
	}
	l.fn_len -= 1
	#no_bounds_check f := l.fn_stack[l.fn_len]
	if f.is_comp_or_hook {
		l.enclosing_comp_or_hook -= 1
	}
	if len(l.tracked_bindings) > f.bindings_start {
		resize(&l.tracked_bindings, f.bindings_start)
	}
}

@(private = "package", require_results)
_cur_fn :: #force_inline proc "contextless" (l: ^_React_Linter) -> ^_Fn_Frame {
	if l.fn_len <= 0 {
		return nil
	}
	#no_bounds_check return &l.fn_stack[l.fn_len - 1]
}

@(private = "package", require_results)
_active_comp_frame :: proc "contextless" (l: ^_React_Linter) -> ^_Fn_Frame {
	for i := l.fn_len - 1; i >= 0; i -= 1 {
		#no_bounds_check if l.fn_stack[i].is_hook_host {
			return &l.fn_stack[i]
		}
	}
	return nil
}

@(private = "package", require_results)
_lookup_tracked_binding :: proc "contextless" (
	l: ^_React_Linter,
	frame: ^_Fn_Frame,
	ref: ^ast.Ident_Ref,
) -> (_Tracked_Binding_Kind, bool) {
	if frame == nil || ref == nil {
		return .State_Setter, false
	}
	if l.sem != nil {
		sym_id := _resolve_ident_symbol(l, ref)
		if !syntax.symbol_id_is_none(sym_id) {
			for i := len(l.tracked_bindings) - 1; i >= frame.bindings_start; i -= 1 {
				b := l.tracked_bindings[i]
				if !syntax.symbol_id_is_none(b.sym_id) && b.sym_id == sym_id {
					return b.kind, true
				}
			}
			return .State_Setter, false
		}
	}
	for i := len(l.tracked_bindings) - 1; i >= frame.bindings_start; i -= 1 {
		b := l.tracked_bindings[i]
		if b.name == ref.name {
			return b.kind, true
		}
	}
	return .State_Setter, false
}

@(private = "package")
_push_idx_param :: proc "contextless" (l: ^_React_Linter, sym_id: syntax.Symbol_Id, name: string) -> bool {
	if l.idx_len >= len(l.idx_stack) {
		return false
	}
	#no_bounds_check l.idx_stack[l.idx_len] = _Index_Param_Frame{
		sym_id = sym_id,
		name   = name,
	}
	l.idx_len += 1
	return true
}

@(private = "package")
_pop_idx_param :: #force_inline proc "contextless" (l: ^_React_Linter, pushed: bool) {
	if pushed && l.idx_len > 0 {
		l.idx_len -= 1
	}
}

@(private = "package", require_results)
_matches_idx_param :: proc "contextless" (l: ^_React_Linter, ref: ^ast.Ident_Ref) -> bool {
	if ref == nil || l.idx_len <= 0 {
		return false
	}
	if l.sem != nil {
		sym_id := _resolve_ident_symbol(l, ref)
		if !syntax.symbol_id_is_none(sym_id) {
			for i := l.idx_len - 1; i >= 0; i -= 1 {
				#no_bounds_check f := l.idx_stack[i]
				if !syntax.symbol_id_is_none(f.sym_id) && f.sym_id == sym_id {
					return true
				}
			}
			return false
		}
	}
	for i := l.idx_len - 1; i >= 0; i -= 1 {
		#no_bounds_check if l.idx_stack[i].name == ref.name {
			return true
		}
	}
	return false
}

// Emit a React lint diagnostic on the cold path (P11 safe via deep-cloning).
@(private = "package", cold)
_emit_diag :: #force_no_inline proc(
	l: ^_React_Linter,
	rule_id: lint_core.Rule_Id,
	node_span: sp.Span,
	expected: string = "",
	found: string = "",
	hint: string = "",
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
	_push_diag(l, d)
}

@(private = "file", cold)
_push_diag :: #force_no_inline proc(l: ^_React_Linter, d: diag.Diagnostic) {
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

// Allocate a comma-joined string in the scratch arena (safe because _push_diag deep-clones).
@(private = "package", require_results)
_scratch_join :: proc(l: ^_React_Linter, items: []string, sep: string) -> string {
	if len(items) == 0 {
		return ""
	}
	if len(items) == 1 {
		return items[0]
	}
	total := len(sep) * (len(items) - 1)
	for it in items {
		total += len(it)
	}
	buf, err := non_zero_make([]u8, total, l.work_alloc)
	if err != nil {
		return items[0]
	}
	pos := 0
	for it, idx in items {
		if idx > 0 {
			copy(buf[pos:], sep)
			pos += len(sep)
		}
		copy(buf[pos:], it)
		pos += len(it)
	}
	return string(buf)
}
