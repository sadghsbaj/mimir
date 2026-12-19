#+vet explicit-allocators
package mimir_astro

import "core:mem"
import "core:strings"
import "mimir:arena"
import js_ast "mimir:ast"
import "mimir:diag"
import js_sem "mimir:semantic"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"
import css_semantic "mimir_css:semantic"
import html "../html"

// =============================================================================
// Astro Semantic Diagnostics Partition (H5750..=H5849)
// =============================================================================

DIAG_H_ASTRO_CLIENT_ON_HTML           :: diag.Diag_Code(5750)
DIAG_H_ASTRO_SERVER_DEFER_INVALID     :: diag.Diag_Code(5751)
DIAG_H_ASTRO_MULTIPLE_CLIENT_DIRS     :: diag.Diag_Code(5752)
DIAG_H_ASTRO_CLIENT_ONLY_MISSING_VAL  :: diag.Diag_Code(5753)
DIAG_H_ASTRO_CLIENT_MEDIA_MISSING_VAL :: diag.Diag_Code(5754)
DIAG_H_ASTRO_CLIENT_ONLY_NO_IMPORT    :: diag.Diag_Code(5755)
DIAG_H_ASTRO_IS_GLOBAL_INVALID_TARGET :: diag.Diag_Code(5756)
DIAG_H_ASTRO_IS_INLINE_INVALID_TARGET :: diag.Diag_Code(5757)
DIAG_H_ASTRO_DEFINE_VARS_INVALID      :: diag.Diag_Code(5758)
DIAG_H_ASTRO_DEFINE_VARS_NO_TARGET    :: diag.Diag_Code(5759)
DIAG_H_ASTRO_SET_WITH_CHILDREN        :: diag.Diag_Code(5760)
DIAG_H_ASTRO_SET_CONFLICT             :: diag.Diag_Code(5761)
DIAG_H_ASTRO_SET_ON_VOID              :: diag.Diag_Code(5762)
DIAG_H_ASTRO_TRANSITION_PERSIST_PROPS :: diag.Diag_Code(5763)
DIAG_H_ASTRO_INVALID_RELOAD_TARGET    :: diag.Diag_Code(5764)
DIAG_H_ASTRO_CANNOT_RERUN             :: diag.Diag_Code(5765)
DIAG_H_ASTRO_DEPRECATED_DIRECTIVE     :: diag.Diag_Code(5766)
DIAG_H_ASTRO_IMPLICIT_INLINE_SCRIPT   :: diag.Diag_Code(5767)
DIAG_H_ASTRO_DYNAMIC_SCRIPT_SRC       :: diag.Diag_Code(5768)
DIAG_H_ASTRO_DYNAMIC_PRERENDER        :: diag.Diag_Code(5769)
DIAG_H_ASTRO_DEPRECATED_GLOB          :: diag.Diag_Code(5770)

// =============================================================================
// Public Semantic Options, Models & Results
// =============================================================================

// Configuration for Astro semantic analysis.
Semantic_Options :: struct {
	check_directives:            bool,
	check_unused_css:            bool,
	emit_implicit_inline_hints:  bool,
	synthetic_custom_properties: []css_semantic.Synthetic_Custom_Property,
	css_custom_properties_open:  bool,
}

ASTRO_SEMANTIC_OPTIONS_DEFAULT :: Semantic_Options{
	check_directives           = true,
	check_unused_css           = true,
	emit_implicit_inline_hints = false,
}

Prerender_State :: enum u8 {
	Unspecified  = 0,
	Static_True  = 1,
	Static_False = 2,
	Dynamic      = 3,
}

// High-signal summary extracted from an Astro component's frontmatter script.
Frontmatter_Info :: struct {
	has_props_type:       bool,
	has_get_static_paths: bool,
	prerender:            Prerender_State,
	is_partial:           bool,
	has_top_level_await:  bool,
	has_top_level_return: bool,
	uses_astro_global:    bool,
	imported_bindings:    []string,
}

// Unified cross-section semantic model for an Astro component document
// (frontmatter TS + template expressions/components + `<script>` blocks + `<style>` CSS + scoped matcher).
Semantic_Model :: struct {
	frontmatter_sem:       ^js_sem.Semantic,
	frontmatter_has_sem:   bool,
	frontmatter_info:      Frontmatter_Info,
	template_scope:        syntax.Scope_Id,
	script_sems:           []^js_sem.Semantic,
	css_sems:              []^css_semantic.Semantic_Model,
	unused_css:            []Unused_Css_Selector,
	has_scopeable_element: bool,
	has_errors:            bool,
	oom_hit:               bool,
}

// Output returned by `analyze`.
Semantic_Result :: struct {
	model:      ^Semantic_Model,
	has_errors: bool,
	oom_hit:    bool,
}

// =============================================================================
// Public Entrypoint
// =============================================================================

// Run unified semantic analysis over a parsed Astro `doc` into arena `a`.
// Connects frontmatter TS + template expressions (including nested `Host_Expr` arrows/conditionals),
// validates Astro 5/6/7 directive & frontmatter semantics, analyzes embedded `<script>`/`<style>`
// blocks, and runs scoped CSS unused-selector matching.
@(require_results)
analyze :: proc(
	a: ^arena.Arena,
	doc: ^Document,
	host_sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
	opts: Semantic_Options = ASTRO_SEMANTIC_OPTIONS_DEFAULT,
) -> Semantic_Result {
	if a == nil {
		return Semantic_Result{has_errors = true, oom_hit = true}
	}
	if doc == nil {
		return {}
	}

	alloc := arena.allocator(a)
	model, merr := arena.alloc_clone(a, Semantic_Model{
		template_scope = syntax.SCOPE_ID_NONE,
	})
	if merr != nil || model == nil {
		return Semantic_Result{has_errors = true, oom_hit = true}
	}

	// 1. Extract frontmatter metadata (`Props`, `getStaticPaths`, `prerender`, `partial`, imports, `await`/`return`, `Astro.glob`).
	if doc.frontmatter != nil && doc.frontmatter.program != nil {
		fm_errs, fm_oom := _analyze_frontmatter_info(a, doc.frontmatter.program, doc.source_id, bag, opts, &model.frontmatter_info)
		if fm_oom {
			model.oom_hit = true
			model.has_errors = true
			return Semantic_Result{model = model, has_errors = true, oom_hit = true}
		}
		if fm_errs {
			model.has_errors = true
		}
	}

	// 2. Select frontmatter Program as JS semantic root, or synthesize an empty module Program.
	root_prog: ^js_ast.Program
	if doc.frontmatter != nil && doc.frontmatter.program != nil {
		root_prog = doc.frontmatter.program
	} else {
		desc := source.descriptor_ts(.Module)
		desc.host = .Astro
		desc.extension = .Astro
		desc.features += {.Embedded_Script}
		synth, serr := arena.alloc_clone(a, js_ast.Program{
			span        = doc.span,
			id          = syntax.NODE_ID_ROOT,
			scope_id    = syntax.SCOPE_ID_NONE,
			node_count  = 1,
			flags       = {.Is_Module},
			source_desc = desc,
			source_id   = doc.source_id,
		})
		if serr != nil || synth == nil {
			model.oom_hit = true
			model.has_errors = true
			return Semantic_Result{model = model, has_errors = true, oom_hit = true}
		}
		root_prog = synth
	}

	// 3. Run unified frontmatter + template JS/TS scoping via `mimir:semantic` Dialect_Hooks.
	hook_state := _Astro_Hook_State{
		doc            = doc,
		prog_id        = root_prog.id,
		template_scope = syntax.SCOPE_ID_NONE,
	}
	hooks := js_sem.Dialect_Hooks{
		user_data     = &hook_state,
		on_enter_root = _astro_on_enter_root,
		on_exit_root  = _astro_on_exit_root,
		on_host_expr  = _astro_on_host_expr,
	}

	sem_res := js_sem.analyze(a, root_prog, bag, js_sem.Semantic_Options{
		dialect_hooks = &hooks,
	})
	js_model, jerr := arena.alloc_clone(a, sem_res.semantic)
	if jerr != nil || js_model == nil {
		model.oom_hit = true
		model.has_errors = true
		return Semantic_Result{model = model, has_errors = true, oom_hit = true}
	}
	model.frontmatter_sem = js_model
	model.frontmatter_has_sem = true
	model.template_scope = hook_state.template_scope
	if sem_res.has_errors {
		model.has_errors = true
	}

	// Record `uses_astro_global` accurately from resolved references to synthetic `Astro` symbol.
	if !syntax.symbol_id_is_none(hook_state.astro_sym_id) {
		refs := js_sem.scoping_symbol_resolved_references(&js_model.scoping, hook_state.astro_sym_id)
		if len(refs) > 0 {
			model.frontmatter_info.uses_astro_global = true
		}
	}

	// 4. Build template index once (provides `has_scopeable_element` + feeds scoped CSS matcher).
	tidx: _Template_Index
	if !_template_index_build(&tidx, a, doc, alloc) {
		model.oom_hit = true
		model.has_errors = true
		return Semantic_Result{model = model, has_errors = true, oom_hit = true}
	}
	model.has_scopeable_element = tidx.has_scopeable_element

	// 5. Validate template directives, special attributes, and Astro 5/6/7 rules.
	if opts.check_directives {
		dir_errs := _validate_template_semantics(doc, model, bag, opts)
		if dir_errs {
			model.has_errors = true
		}
	}

	// 6. Analyze embedded `<script>` blocks independently.
	if len(doc.scripts) > 0 {
		script_sems, serr := make([]^js_sem.Semantic, len(doc.scripts), alloc)
		if serr != nil {
			model.oom_hit = true
			model.has_errors = true
			return Semantic_Result{model = model, has_errors = true, oom_hit = true}
		}
		for sb, i in doc.scripts {
			if sb == nil || sb.program == nil {
				continue
			}
			// Inject `define:vars` keys as synthetic read-only bindings inside `<script define:vars={{ ... }}>`.
			var_names: [16]string = ---
			var_count := _extract_define_vars_names(sb.attrs, var_names[:])
			if var_count > 0 {
				sb_state := _Script_Vars_Hook_State{
					names = var_names[:var_count],
				}
				sb_hooks := js_sem.Dialect_Hooks{
					user_data     = &sb_state,
					on_enter_root = _script_define_vars_on_enter_root,
				}
				sres := js_sem.analyze(a, sb.program, bag, js_sem.Semantic_Options{dialect_hooks = &sb_hooks})
				sm, sm_err := arena.alloc_clone(a, sres.semantic)
				if sm_err != nil {
					model.oom_hit = true
					model.has_errors = true
					return Semantic_Result{model = model, has_errors = true, oom_hit = true}
				}
				script_sems[i] = sm
				if sres.has_errors {
					model.has_errors = true
				}
			} else {
				sres := js_sem.analyze(a, sb.program, bag)
				sm, sm_err := arena.alloc_clone(a, sres.semantic)
				if sm_err != nil {
					model.oom_hit = true
					model.has_errors = true
					return Semantic_Result{model = model, has_errors = true, oom_hit = true}
				}
				script_sems[i] = sm
				if sres.has_errors {
					model.has_errors = true
				}
			}
		}
		model.script_sems = script_sems
	}

	// 7. Analyze embedded `<style>` blocks via `mimir_css:semantic` and match scoped selectors.
	if len(doc.styles) > 0 {
		css_sems, cerr := make([]^css_semantic.Semantic_Model, len(doc.styles), alloc)
		if cerr != nil {
			model.oom_hit = true
			model.has_errors = true
			return Semantic_Result{model = model, has_errors = true, oom_hit = true}
		}
		unused_all, uerr := make([dynamic]Unused_Css_Selector, 0, 8, alloc)
		if uerr != nil {
			model.oom_hit = true
			model.has_errors = true
			return Semantic_Result{model = model, has_errors = true, oom_hit = true}
		}

		for st, i in doc.styles {
			if st == nil || st.stylesheet == nil {
				continue
			}

			// Synthesize `--<name>` custom properties from `<style define:vars={{ ... }}>`.
			synth_props, synth_ok := _build_style_synthetic_props(a, st, opts.synthetic_custom_properties)
			if !synth_ok {
				model.oom_hit = true
				model.has_errors = true
				return Semantic_Result{model = model, has_errors = true, oom_hit = true}
			}

			css_opts := css_semantic.Css_Semantic_Options{
				synthetic_custom_properties = synth_props,
				custom_properties_open      = opts.css_custom_properties_open,
			}
			cres := css_semantic.analyze(a, st.stylesheet, host_sf, bag, css_opts)
			css_sems[i] = cres.sem
			if cres.oom_hit {
				model.oom_hit = true
				model.has_errors = true
				return Semantic_Result{model = model, has_errors = true, oom_hit = true}
			}
			if cres.has_errors {
				model.has_errors = true
			}

			if opts.check_unused_css && st.is_scoped && cres.sem != nil {
				mres := _match_scoped_css_with_index(
					a,
					doc,
					st,
					cres.sem,
					&tidx,
					bag,
					Css_Match_Options{emit_diagnostics = true},
					u32(i),
				)
				if mres.oom_hit {
					model.oom_hit = true
					model.has_errors = true
					return Semantic_Result{model = model, has_errors = true, oom_hit = true}
				}
				for u in mres.unused {
					if _, aerr := append(&unused_all, u); aerr != nil {
						model.oom_hit = true
						model.has_errors = true
						return Semantic_Result{model = model, has_errors = true, oom_hit = true}
					}
				}
			}
		}

		model.css_sems = css_sems
		if len(unused_all) > 0 {
			model.unused_css = unused_all[:]
		}
	}

	return Semantic_Result{
		model      = model,
		has_errors = model.has_errors,
		oom_hit    = model.oom_hit,
	}
}

// =============================================================================
// Public Query Helper
// =============================================================================

// Return true iff frontmatter symbol `sym_id` has at least one resolved reference inside the template.
@(require_results)
is_frontmatter_symbol_used_in_template :: proc "contextless" (
	model: ^Semantic_Model,
	sym_id: syntax.Symbol_Id,
) -> bool {
	if model == nil || model.frontmatter_sem == nil || syntax.symbol_id_is_none(sym_id) ||
	   syntax.scope_id_is_none(model.template_scope) {
		return false
	}
	sc := &model.frontmatter_sem.scoping
	sym_scope := js_sem.scoping_symbol_scope(sc, sym_id)
	if syntax.scope_id_is_none(sym_scope) || _scope_is_descendant_of(sc, sym_scope, model.template_scope) {
		return false
	}
	refs := js_sem.scoping_symbol_resolved_references(sc, sym_id)
	for ref_id in refs {
		ref_scope := js_sem.scoping_reference_scope(sc, ref_id)
		if _scope_is_descendant_of(sc, ref_scope, model.template_scope) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_scope_is_descendant_of :: proc "contextless" (
	sc: ^js_sem.Scoping,
	scope_id: syntax.Scope_Id,
	ancestor: syntax.Scope_Id,
) -> bool {
	cur := scope_id
	for steps := 0; !syntax.scope_id_is_none(cur) && steps < 1024; steps += 1 {
		if cur == ancestor {
			return true
		}
		cur = js_sem.scoping_scope_parent(sc, cur)
	}
	return false
}

// =============================================================================
// Dialect Hooks: Unified Frontmatter + Template Scoping
// =============================================================================

@(private = "file")
_Astro_Hook_State :: struct {
	doc:            ^Document,
	prog_id:        syntax.Node_Id,
	template_scope: syntax.Scope_Id,
	astro_sym_id:   syntax.Symbol_Id,
}

@(private = "file")
_astro_on_enter_root :: proc(ctx: ^js_sem.Dialect_Ctx, prog: ^js_ast.Program) {
	st := (^_Astro_Hook_State)(ctx.user_data)
	span := sp.empty_at(prog.span.start) if prog != nil else sp.SPAN_EMPTY
	st.astro_sym_id = js_sem.dialect_declare_synthetic_symbol(ctx, "Astro", span, {.Block_Scoped_Variable, .Const_Variable, .Host_Global})
	_ = js_sem.dialect_declare_synthetic_symbol(ctx, "Fragment", span, {.Block_Scoped_Variable, .Const_Variable, .Host_Global})
}

@(private = "file")
_astro_on_exit_root :: proc(ctx: ^js_sem.Dialect_Ctx, prog: ^js_ast.Program) {
	st := (^_Astro_Hook_State)(ctx.user_data)
	if st == nil || st.doc == nil {
		return
	}
	_ = prog
	st.template_scope = js_sem.dialect_push_scope(ctx, st.prog_id, {.Template_Scope})
	_visit_template_nodes_in_sem(ctx, st.doc.children, st.prog_id, 0)
	js_sem.dialect_pop_scope(ctx)
}

// Called synchronously by `mimir:semantic` inside the active scope (e.g. arrow function callback
// `items.map((item) => <li title={item.t}>{item.name}</li>)`) whenever a `^js_ast.Host_Expr` is visited.
@(private = "file")
_astro_on_host_expr :: proc(ctx: ^js_sem.Dialect_Ctx, expr: ^js_ast.Host_Expr) {
	st := (^_Astro_Hook_State)(ctx.user_data)
	if st == nil || expr == nil {
		return
	}
	if child, ok := host_expr_to_node(expr); ok {
		one := [1]Node{child}
		_visit_template_nodes_in_sem(ctx, one[:], st.prog_id, 0)
	}
}

@(private = "file")
_visit_template_nodes_in_sem :: proc(ctx: ^js_sem.Dialect_Ctx, nodes: []Node, prog_id: syntax.Node_Id, depth: u32) {
	if depth >= MAX_HARD_DEPTH {
		return
	}
	for node in nodes {
		if node == nil {
			continue
		}
		#partial switch n in node {
		case ^Element:
			if n != nil {
				_visit_attrs_in_sem(ctx, n.attrs, prog_id)
				_visit_template_nodes_in_sem(ctx, n.children, prog_id, depth + 1)
			}
		case ^Component:
			if n != nil {
				_record_component_root_ref(ctx, n.name, prog_id)
				_visit_attrs_in_sem(ctx, n.attrs, prog_id)
				_visit_template_nodes_in_sem(ctx, n.children, prog_id, depth + 1)
			}
		case ^Fragment:
			if n != nil {
				_visit_template_nodes_in_sem(ctx, n.children, prog_id, depth + 1)
			}
		case ^Slot:
			if n != nil {
				_visit_attrs_in_sem(ctx, n.attrs, prog_id)
				_visit_template_nodes_in_sem(ctx, n.children, prog_id, depth + 1)
			}
		case ^Script_Block:
			if n != nil {
				_visit_attrs_in_sem(ctx, n.attrs, prog_id)
			}
		case ^Style_Block:
			if n != nil {
				_visit_attrs_in_sem(ctx, n.attrs, prog_id)
			}
		case ^Expression:
			if n != nil {
				if len(n.implicit_children) > 0 {
					_visit_template_nodes_in_sem(ctx, n.implicit_children, prog_id, depth + 1)
				}
				if n.expr != nil {
					js_sem.dialect_visit_extra_expr(ctx, n.expr)
				}
			}
		}
	}
}

@(private = "file")
_record_component_root_ref :: proc(ctx: ^js_sem.Dialect_Ctx, name: string, prog_id: syntax.Node_Id) {
	if len(name) == 0 {
		return
	}
	root := _component_root_ident(name)
	if len(root) > 0 {
		_ = js_sem.dialect_record_extra_ident_ref(ctx, root, prog_id, {.Read})
	}
}

@(private = "file")
_visit_attrs_in_sem :: proc(ctx: ^js_sem.Dialect_Ctx, attrs: []Attr_Item, prog_id: syntax.Node_Id) {
	for item in attrs {
		switch it in item {
		case ^Attribute:
			if it != nil && it.expr != nil {
				js_sem.dialect_visit_extra_expr(ctx, it.expr)
			}
		case ^Directive:
			if it != nil && it.expr != nil {
				js_sem.dialect_visit_extra_expr(ctx, it.expr)
			}
		case ^Spread_Attribute:
			if it != nil && it.expr != nil {
				js_sem.dialect_visit_extra_expr(ctx, it.expr)
			}
		case ^Shorthand_Attribute:
			if it != nil {
				if it.expr != nil {
					js_sem.dialect_visit_extra_expr(ctx, it.expr)
				} else if len(it.name) > 0 {
					_ = js_sem.dialect_record_extra_ident_ref(ctx, it.name, prog_id, {.Read})
				}
			}
		case ^Tag_Comment:
		}
	}
}

@(private = "file")
_Script_Vars_Hook_State :: struct {
	names: []string,
}

@(private = "file")
_script_define_vars_on_enter_root :: proc(ctx: ^js_sem.Dialect_Ctx, prog: ^js_ast.Program) {
	st := (^_Script_Vars_Hook_State)(ctx.user_data)
	span := sp.empty_at(prog.span.start) if prog != nil else sp.SPAN_EMPTY
	for name in st.names {
		_ = js_sem.dialect_declare_synthetic_symbol(ctx, name, span, {.Block_Scoped_Variable, .Const_Variable, .Host_Global})
	}
}

// =============================================================================
// Frontmatter Info & Static Diagnostics
// =============================================================================

@(private = "file", require_results)
_analyze_frontmatter_info :: proc(
	a: ^arena.Arena,
	prog: ^js_ast.Program,
	source_id: sp.Source_Id,
	bag: ^diag.Diag_Bag,
	opts: Semantic_Options,
	info: ^Frontmatter_Info,
) -> (
	has_errors: bool,
	oom_hit: bool,
) {
	alloc := arena.allocator(a)
	imports, ierr := make([dynamic]string, 0, 8, alloc)
	if ierr != nil {
		return false, true
	}

	for stmt in prog.body {
		#partial switch s in stmt {
		case ^js_ast.Import_Declaration:
			if s == nil {
				continue
			}
			for spec in s.specifiers {
				switch sp_node in spec {
				case ^js_ast.Import_Specifier:
					if sp_node != nil && sp_node.local != nil {
						if sp_node.local.name == "Props" {
							info.has_props_type = true
						}
						if s.import_kind != .Type && sp_node.import_kind != .Type {
							if _, aerr := append(&imports, sp_node.local.name); aerr != nil {
								return has_errors, true
							}
						}
					}
				case ^js_ast.Import_Default_Specifier:
					if sp_node != nil && sp_node.local != nil {
						if sp_node.local.name == "Props" {
							info.has_props_type = true
						}
						if s.import_kind != .Type {
							if _, aerr := append(&imports, sp_node.local.name); aerr != nil {
								return has_errors, true
							}
						}
					}
				case ^js_ast.Import_Namespace_Specifier:
					if sp_node != nil && sp_node.local != nil && s.import_kind != .Type {
						if _, aerr := append(&imports, sp_node.local.name); aerr != nil {
							return has_errors, true
						}
					}
				}
			}

		case ^js_ast.Ts_Interface_Declaration:
			if s != nil && s.name != nil && s.name.name == "Props" {
				info.has_props_type = true
			}

		case ^js_ast.Ts_Type_Alias_Declaration:
			if s != nil && s.name != nil && s.name.name == "Props" {
				info.has_props_type = true
			}

		case ^js_ast.Export_Declaration:
			if s != nil {
				_inspect_exported_decl(s.declaration, source_id, bag, opts, info)
			}

		case ^js_ast.Export_Named_Declaration:
			if s != nil {
				for spec in s.specifiers {
					if spec == nil {
						continue
					}
					exp_name := _module_export_name_str(spec.exported)
					if exp_name == "getStaticPaths" {
						info.has_get_static_paths = true
					} else if exp_name == "Props" {
						info.has_props_type = true
					} else if exp_name == "prerender" && info.prerender == .Unspecified {
						info.prerender = .Dynamic
					} else if exp_name == "partial" {
						info.is_partial = true
					}
				}
			}

		case ^js_ast.Return_Stmt:
			info.has_top_level_return = true

		case ^js_ast.For_Of_Stmt:
			if s != nil && s.await {
				info.has_top_level_await = true
			}

		case ^js_ast.Variable_Declaration:
			if s != nil && s.kind == .Await_Using {
				info.has_top_level_await = true
			}
		}
	}

	// Walk frontmatter AST once to detect top-level `await` (skipping nested functions) and deprecated `Astro.glob()`.
	Scan_Ctx :: struct {
		info:      ^Frontmatter_Info,
		source_id: sp.Source_Id,
		bag:       ^diag.Diag_Bag,
		check:     bool,
		fn_depth:  u32,
	}
	sctx := Scan_Ctx{
		info      = info,
		source_id = source_id,
		bag       = bag,
		check     = opts.check_directives,
	}
	wctx: js_ast.Walk_Ctx
	wctx.user_data = &sctx

	v := js_ast.Visitor{
		enter_node = proc(ctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) -> js_ast.Walk_Control {
			c := (^Scan_Ctx)(ctx.user_data)
			#partial switch n in node {
			case ^js_ast.Function_Node, ^js_ast.Arrow_Function_Expr:
				c.fn_depth += 1
			case ^js_ast.Await_Expr:
				if c.fn_depth == 0 {
					c.info.has_top_level_await = true
				}
			case ^js_ast.Return_Stmt:
				if c.fn_depth == 0 {
					c.info.has_top_level_return = true
				}
			case ^js_ast.Call_Expr:
				if c.check && c.bag != nil && n != nil {
					if sm, ok := n.callee.(^js_ast.Static_Member_Expr); ok && sm != nil && sm.property != nil && sm.property.name == "glob" {
						if obj, is_id := sm.object.(^js_ast.Ident_Ref); is_id && obj != nil && obj.name == "Astro" {
							diag.bag_push(
								c.bag,
								diag.Diagnostic{
									span      = n.span,
									source_id = c.source_id,
									code      = DIAG_H_ASTRO_DEPRECATED_GLOB,
									severity  = .Warning,
									tag       = "astro.deprecated_glob",
									found     = "Astro.glob()",
									hint      = "Astro.glob() was removed in Astro 6; use import.meta.glob() or Content Collections",
								},
							)
						}
					}
				}
			}
			return .Continue
		},
		leave_node = proc(ctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) {
			c := (^Scan_Ctx)(ctx.user_data)
			#partial switch _ in node {
			case ^js_ast.Function_Node, ^js_ast.Arrow_Function_Expr:
				if c.fn_depth > 0 {
					c.fn_depth -= 1
				}
			}
		},
	}
	js_ast.walk_program(prog, &v, &wctx)

	if len(imports) > 0 {
		info.imported_bindings = imports[:]
	}
	return has_errors, false
}

@(private = "file")
_inspect_exported_decl :: proc(
	decl: js_ast.Decl,
	source_id: sp.Source_Id,
	bag: ^diag.Diag_Bag,
	opts: Semantic_Options,
	info: ^Frontmatter_Info,
) {
	#partial switch d in decl {
	case ^js_ast.Ts_Interface_Declaration:
		if d != nil && d.name != nil && d.name.name == "Props" {
			info.has_props_type = true
		}
	case ^js_ast.Ts_Type_Alias_Declaration:
		if d != nil && d.name != nil && d.name.name == "Props" {
			info.has_props_type = true
		}
	case ^js_ast.Function_Node:
		if d != nil && d.name != nil && d.name.name == "getStaticPaths" {
			info.has_get_static_paths = true
		}
	case ^js_ast.Variable_Declaration:
		if d == nil {
			return
		}
		for declarator in d.declarations {
			if declarator == nil {
				continue
			}
			bi, ok := declarator.binding.(^js_ast.Binding_Ident)
			if !ok || bi == nil {
				continue
			}
			switch bi.name {
			case "getStaticPaths":
				info.has_get_static_paths = true
			case "prerender":
				if bl, is_bool := declarator.init.(^js_ast.Boolean_Literal); is_bool && bl != nil {
					info.prerender = .Static_True if bl.value else .Static_False
				} else {
					info.prerender = .Dynamic
					if opts.check_directives && bag != nil {
						diag.bag_push(
							bag,
							diag.Diagnostic{
								span      = declarator.span,
								source_id = source_id,
								code      = DIAG_H_ASTRO_DYNAMIC_PRERENDER,
								severity  = .Warning,
								tag       = "astro.dynamic_prerender",
								found     = "prerender",
								expected  = "boolean literal (true or false)",
								hint      = "export const prerender must be statically analyzable",
							},
						)
					}
				}
			case "partial":
				if bl, is_bool := declarator.init.(^js_ast.Boolean_Literal); is_bool && bl != nil {
					info.is_partial = bl.value
				}
			}
		}
	}
}

@(private = "file", require_results)
_module_export_name_str :: proc "contextless" (name: js_ast.Module_Export_Name) -> string {
	switch v in name {
	case ^js_ast.Ident_Name:
		return v.name if v != nil else ""
	case ^js_ast.Ident_Ref:
		return v.name if v != nil else ""
	case ^js_ast.String_Literal:
		return string(v.value) if v != nil else ""
	}
	return ""
}

// =============================================================================
// Template Directive & Special Attribute Validation
// =============================================================================

@(private = "file")
_Node_Target_Kind :: enum u8 {
	Html_Element   = 0,
	Custom_Element = 1,
	Component      = 2,
	Fragment_Named = 3,
	Slot           = 4,
	Script         = 5,
	Style          = 6,
}

@(private = "file")
_Validate_Ctx :: struct {
	doc:        ^Document,
	model:      ^Semantic_Model,
	bag:        ^diag.Diag_Bag,
	opts:       Semantic_Options,
	has_errors: bool,
}

@(private = "file", require_results)
_validate_template_semantics :: proc(
	doc: ^Document,
	model: ^Semantic_Model,
	bag: ^diag.Diag_Bag,
	opts: Semantic_Options,
) -> bool {
	vctx := _Validate_Ctx{
		doc   = doc,
		model = model,
		bag   = bag,
		opts  = opts,
	}

	v := Visitor{
		user_data = &vctx,
		enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
			_ = depth
			c := (^_Validate_Ctx)(v.user_data)
			#partial switch n in node {
			case ^Element:
				if n != nil {
					kind := _Node_Target_Kind.Custom_Element if n.is_custom_element else .Html_Element
					_validate_node_attrs(c, kind, n.name_lower, n.is_void, n.attrs, n.children, nil, nil)
				}
			case ^Component:
				if n != nil {
					kind := _Node_Target_Kind.Fragment_Named if n.is_fragment_named else .Component
					_validate_node_attrs(c, kind, n.name, false, n.attrs, n.children, nil, nil)
				}
			case ^Slot:
				if n != nil {
					_validate_node_attrs(c, .Slot, "slot", false, n.attrs, n.children, nil, nil)
				}
			case ^Script_Block:
				if n != nil {
					_validate_node_attrs(c, .Script, "script", false, n.attrs, nil, n, nil)
				}
			case ^Style_Block:
				if n != nil {
					_validate_node_attrs(c, .Style, "style", false, n.attrs, nil, nil, n)
				}
			}
			return .Continue
		},
	}
	walk_document(doc, &v)
	return vctx.has_errors
}

@(private = "file")
_validate_node_attrs :: proc(
	c: ^_Validate_Ctx,
	kind: _Node_Target_Kind,
	tag_name: string,
	is_void: bool,
	attrs: []Attr_Item,
	children: []Node,
	script: ^Script_Block,
	style: ^Style_Block,
) {
	client_count := 0
	has_client_dir := false
	server_defer_dir: ^Directive = nil
	set_html_dir: ^Directive = nil
	set_text_dir: ^Directive = nil
	has_transition_persist := false
	transition_persist_props_dir: ^Directive = nil

	for item in attrs {
		switch it in item {
		case ^Directive:
			if it == nil || it.is_duplicate {
				continue
			}
			switch it.prefix {
			case .Client:
				client_count += 1
				has_client_dir = true
				if kind != .Component && kind != .Custom_Element {
					_push_sem_diag(
						c,
						it.span,
						DIAG_H_ASTRO_CLIENT_ON_HTML,
						.Error,
						"astro.client_on_html",
						it.full_name,
						"framework component or custom element",
						"client:* directives are only valid on framework components and custom elements",
					)
				} else if client_count > 1 {
					_push_sem_diag(
						c,
						it.span,
						DIAG_H_ASTRO_MULTIPLE_CLIENT_DIRS,
						.Warning,
						"astro.multiple_client_directives",
						it.full_name,
						"",
						"only the first client:* directive on a component takes effect",
					)
				}

				if it.sub_name == "only" {
					if it.value_kind == .Boolean || (it.value_kind != .Expression && it.value_kind != .Template_Literal && len(strings.trim_space(it.decoded_value)) == 0) {
						_push_sem_diag(
							c,
							it.span,
							DIAG_H_ASTRO_CLIENT_ONLY_MISSING_VAL,
							.Error,
							"astro.client_only_missing_value",
							it.full_name,
							"framework name string (e.g. client:only=\"svelte\")",
							"client:only requires a framework renderer name",
						)
					}
					if kind == .Component && !_component_matches_import(tag_name, c.model.frontmatter_info.imported_bindings) {
						_push_sem_diag(
							c,
							it.span,
							DIAG_H_ASTRO_CLIENT_ONLY_NO_IMPORT,
							.Error,
							"astro.client_only_no_import",
							tag_name,
							"imported component binding",
							"client:only component must match a frontmatter import statement",
						)
					}
				} else if it.sub_name == "media" {
					if it.value_kind == .Boolean || (it.value_kind != .Expression && it.value_kind != .Template_Literal && len(strings.trim_space(it.decoded_value)) == 0) {
						_push_sem_diag(
							c,
							it.span,
							DIAG_H_ASTRO_CLIENT_MEDIA_MISSING_VAL,
							.Error,
							"astro.client_media_missing_value",
							it.full_name,
							"CSS media query string",
							"client:media requires a media query value",
						)
					}
				}

			case .Server_Defer:
				server_defer_dir = it
				if kind != .Component && kind != .Custom_Element {
					_push_sem_diag(
						c,
						it.span,
						DIAG_H_ASTRO_SERVER_DEFER_INVALID,
						.Error,
						"astro.server_defer_invalid_target",
						"server:defer",
						"component",
						"server:defer is only valid on components",
					)
				}

			case .Is_Global:
				if kind != .Style {
					_push_sem_diag(
						c,
						it.span,
						DIAG_H_ASTRO_IS_GLOBAL_INVALID_TARGET,
						.Warning,
						"astro.is_global_invalid_target",
						"is:global",
						"<style>",
						"is:global is only valid on <style> elements",
					)
				}

			case .Is_Inline:
				if kind != .Script && kind != .Style && kind != .Slot {
					_push_sem_diag(
						c,
						it.span,
						DIAG_H_ASTRO_IS_INLINE_INVALID_TARGET,
						.Warning,
						"astro.is_inline_invalid_target",
						"is:inline",
						"<script>, <style>, or <slot>",
						"is:inline is only valid on <script>, <style>, and <slot> elements",
					)
				}

			case .Define_Vars:
				if kind != .Script && kind != .Style {
					_push_sem_diag(
						c,
						it.span,
						DIAG_H_ASTRO_DEFINE_VARS_INVALID,
						.Warning,
						"astro.define_vars_invalid_target",
						"define:vars",
						"<script> or <style>",
						"define:vars is only valid on <script> and <style> elements",
					)
				} else if it.value_kind != .Expression || it.expr == nil {
					_push_sem_diag(
						c,
						it.span,
						DIAG_H_ASTRO_DEFINE_VARS_INVALID,
						.Warning,
						"astro.define_vars_missing_value",
						"define:vars",
						"object expression (e.g. define:vars={{ a }})",
						"define:vars requires an expression value",
					)
				} else if kind == .Style && style != nil && !style.is_inline && !c.model.has_scopeable_element {
					_push_sem_diag(
						c,
						it.span,
						DIAG_H_ASTRO_DEFINE_VARS_NO_TARGET,
						.Warning,
						"astro.define_vars_no_target",
						"define:vars",
						"",
						"<style define:vars> has no scopeable HTML element in template to attach CSS custom properties",
					)
				}

			case .Set_Html:
				set_html_dir = it
			case .Set_Text:
				set_text_dir = it
			case .Transition:
				if it.sub_name == "persist" {
					has_transition_persist = true
				} else if it.sub_name == "persist-props" {
					transition_persist_props_dir = it
				}
			case .Class_List, .Is_Raw:
			}

		case ^Attribute:
			if it == nil || it.is_duplicate {
				continue
			}
			if it.name_lower == "data-astro-reload" {
				if kind != .Html_Element || (tag_name != "a" && tag_name != "form" && tag_name != "area") {
					_push_sem_diag(
						c,
						it.span,
						DIAG_H_ASTRO_INVALID_RELOAD_TARGET,
						.Warning,
						"astro.invalid_reload_target",
						"data-astro-reload",
						"<a>, <form>, or <area>",
						"data-astro-reload is only supported on <a>, <form>, and <area> elements",
					)
				}
			} else if kind == .Script && it.name_lower == "hoist" {
				_push_sem_diag(
					c,
					it.span,
					DIAG_H_ASTRO_DEPRECATED_DIRECTIVE,
					.Warning,
					"astro.deprecated_directive",
					"hoist",
					"",
					"<script hoist> is deprecated; scripts are hoisted by default",
				)
			} else if kind == .Style && it.name_lower == "global" {
				_push_sem_diag(
					c,
					it.span,
					DIAG_H_ASTRO_DEPRECATED_DIRECTIVE,
					.Warning,
					"astro.deprecated_directive",
					"global",
					"is:global",
					"<style global> is deprecated; use <style is:global>",
				)
			}

		case ^Spread_Attribute, ^Shorthand_Attribute, ^Tag_Comment:
		}
	}

	// `server:defer` combined with `client:*` on the same component.
	if server_defer_dir != nil && has_client_dir {
		_push_sem_diag(
			c,
			server_defer_dir.span,
			DIAG_H_ASTRO_SERVER_DEFER_INVALID,
			.Error,
			"astro.server_defer_with_client",
			"server:defer",
			"",
			"server:defer cannot be combined with client:* on the same component",
		)
	}

	// `set:html` + `set:text` conflict, void element check, and non-whitespace children check.
	if set_html_dir != nil && set_text_dir != nil {
		_push_sem_diag(
			c,
			set_text_dir.span,
			DIAG_H_ASTRO_SET_CONFLICT,
			.Warning,
			"astro.set_conflict",
			"set:text",
			"",
			"element has both set:html and set:text; only one will take effect",
		)
	}
	active_set := set_html_dir if set_html_dir != nil else set_text_dir
	if active_set != nil {
		if is_void {
			_push_sem_diag(
				c,
				active_set.span,
				DIAG_H_ASTRO_SET_ON_VOID,
				.Warning,
				"astro.set_on_void",
				active_set.full_name,
				"",
				"set:html / set:text has no effect on void HTML elements",
			)
		} else if _has_non_whitespace_children(children) {
			_push_sem_diag(
				c,
				active_set.span,
				DIAG_H_ASTRO_SET_WITH_CHILDREN,
				.Warning,
				"astro.set_with_children",
				active_set.full_name,
				"",
				"element with set:html or set:text should not have children; children will be overwritten",
			)
		}
	}

	// `transition:persist-props` without `transition:persist`.
	if transition_persist_props_dir != nil && !has_transition_persist {
		_push_sem_diag(
			c,
			transition_persist_props_dir.span,
			DIAG_H_ASTRO_TRANSITION_PERSIST_PROPS,
			.Warning,
			"astro.transition_persist_props_without_persist",
			"transition:persist-props",
			"transition:persist",
			"transition:persist-props requires transition:persist on the same element",
		)
	}

	// `<script>`-specific diagnostics.
	if kind == .Script && script != nil {
		src_attr, has_src := attr_get(script.attrs, "src")
		type_attr, has_type := attr_get(script.attrs, "type")

		// `data-astro-rerun` cannot be used on external `<script type="module" src="...">`.
		if script.has_rerun && has_src && has_type &&
		   type_attr.value_kind != .Expression && html.ascii_eq_ignore_case(type_attr.decoded_value, "module") {
			if rerun_attr, ok := attr_get(script.attrs, "data-astro-rerun"); ok {
				_push_sem_diag(
					c,
					rerun_attr.span,
					DIAG_H_ASTRO_CANNOT_RERUN,
					.Warning,
					"astro.cannot_rerun",
					"data-astro-rerun",
					"",
					"data-astro-rerun cannot be used on external module scripts (<script type=\"module\" src=\"...\">)",
				)
			}
		}

		// `<script src={expr}>` without `is:inline`.
		if has_src && !script.is_inline_explicit && (src_attr.value_kind == .Expression || src_attr.value_kind == .Template_Literal) {
			_push_sem_diag(
				c,
				src_attr.span,
				DIAG_H_ASTRO_DYNAMIC_SCRIPT_SRC,
				.Warning,
				"astro.dynamic_script_src",
				"src={...}",
				"static string or is:inline",
				"dynamic src expression on <script> requires is:inline",
			)
		}

		// Opt-in hint for scripts implicitly treated as `is:inline`.
		if c.opts.emit_implicit_inline_hints && script.is_inline_implicit && !script.is_inline_explicit && !script.has_define_vars {
			_push_sem_diag(
				c,
				script.open_span,
				DIAG_H_ASTRO_IMPLICIT_INLINE_SCRIPT,
				.Hint,
				"astro.implicit_inline_script",
				"<script>",
				"is:inline",
				"script has attributes and will be treated as is:inline; add is:inline to silence",
			)
		}
	}
}

@(private = "file")
_push_sem_diag :: proc(
	c: ^_Validate_Ctx,
	span: sp.Span,
	code: diag.Diag_Code,
	sev: diag.Severity,
	tag: string,
	found: string,
	expected: string,
	hint: string,
) {
	if sev == .Error {
		c.has_errors = true
	}
	if c.bag == nil {
		return
	}
	diag.bag_push(
		c.bag,
		diag.Diagnostic{
			span      = span,
			source_id = c.doc.source_id,
			code      = code,
			severity  = sev,
			tag       = tag,
			found     = found,
			expected  = expected,
			hint      = hint,
		},
	)
}

@(private = "file", require_results)
_component_root_ident :: proc "contextless" (name: string) -> string {
	for i in 0 ..< len(name) {
		if name[i] == '.' || name[i] == ':' {
			return name[:i]
		}
	}
	return name
}

@(private = "file", require_results)
_component_matches_import :: proc "contextless" (comp_name: string, imported: []string) -> bool {
	root := _component_root_ident(comp_name)
	for imp in imported {
		if imp == root {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_has_non_whitespace_children :: proc "contextless" (children: []Node) -> bool {
	for child in children {
		if child == nil {
			continue
		}
		if t, ok := child.(^Text); ok && t != nil {
			for i in 0 ..< len(t.raw) {
				b := t.raw[i]
				if b != ' ' && b != '\t' && b != '\n' && b != '\r' && b != '\f' {
					return true
				}
			}
			continue
		}
		return true
	}
	return false
}

// =============================================================================
// `define:vars` Property Name Extraction (for `<script>` & `<style>`)
// =============================================================================

@(private = "file", require_results)
_extract_define_vars_names :: proc "contextless" (attrs: []Attr_Item, out: []string) -> int {
	dv, ok := directive_get(attrs, .Define_Vars)
	if !ok || dv == nil || dv.expr == nil {
		return 0
	}
	obj, is_obj := dv.expr.(^js_ast.Object_Expr)
	if !is_obj || obj == nil {
		return 0
	}
	n := 0
	for prop in obj.properties {
		if n >= len(out) {
			break
		}
		p, is_p := prop.(^js_ast.Object_Property)
		if !is_p || p == nil || (.Computed in p.flags) {
			continue
		}
		key_name := ""
		#partial switch k in p.key {
		case ^js_ast.Ident_Name:
			if k != nil { key_name = k.name }
		case js_ast.Expr:
			if sl, is_sl := k.(^js_ast.String_Literal); is_sl && sl != nil {
				key_name = string(sl.value)
			}
		}
		if len(key_name) > 0 {
			out[n] = key_name
			n += 1
		}
	}
	return n
}

@(private = "file", require_results)
_build_style_synthetic_props :: proc(
	a: ^arena.Arena,
	st: ^Style_Block,
	base: []css_semantic.Synthetic_Custom_Property,
) -> (
	[]css_semantic.Synthetic_Custom_Property,
	bool,
) {
	if !st.has_define_vars {
		return base, true
	}
	names_buf: [32]string = ---
	count := _extract_define_vars_names(st.attrs, names_buf[:])
	if count == 0 {
		return base, true
	}

	alloc := arena.allocator(a)
	combined, err := make([]css_semantic.Synthetic_Custom_Property, len(base) + count, alloc)
	if err != nil {
		return nil, false
	}
	if len(base) > 0 {
		copy(combined[:len(base)], base)
	}
	for i in 0 ..< count {
		raw_name := names_buf[i]
		prefixed, perr := _prefix_double_dash(a, raw_name)
		if perr != nil {
			return nil, false
		}
		combined[len(base) + i] = css_semantic.Synthetic_Custom_Property{
			name      = prefixed,
			is_global = true,
		}
	}
	return combined, true
}

@(private = "file", require_results)
_prefix_double_dash :: proc(a: ^arena.Arena, name: string) -> (string, mem.Allocator_Error) {
	if len(name) >= 2 && name[0] == '-' && name[1] == '-' {
		return name, .None
	}
	buf, err := arena.alloc_slice(a, u8, len(name) + 2)
	if err != nil {
		return "", err
	}
	buf[0] = '-'
	buf[1] = '-'
	copy(buf[2:], transmute([]u8)name)
	return string(buf), .None
}
