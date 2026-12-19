#+vet explicit-allocators
package mimir_svelte

import "core:mem"
import "mimir:arena"
import js_ast "mimir:ast"
import "mimir:diag"
import js_parser "mimir:parser"
import js_sem "mimir:semantic"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"
import css_semantic "mimir_css:semantic"
import html "../html"

// =============================================================================
// Public Semantic Options, Models & Results
// =============================================================================

// Configuration for Svelte SFC and `.svelte.ts`/`.svelte.js` semantic analysis.
// Use `SVELTE_SEMANTIC_OPTIONS_DEFAULT` (the default parameter value) for standard checks.
Semantic_Options :: struct {
	check_runes:                 bool,
	check_unused_css:            bool,
	synthetic_custom_properties: []css_semantic.Synthetic_Custom_Property,
	css_custom_properties_open:  bool,
}

SVELTE_SEMANTIC_OPTIONS_DEFAULT :: Semantic_Options{
	check_runes      = true,
	check_unused_css = true,
}

// Record of a `$store` auto-subscription reference linked to its backing `store` symbol.
Store_Sub :: struct {
	store_name:  string,
	span:        sp.Span,
	symbol_id:   syntax.Symbol_Id,
	ref_id:      syntax.Reference_Id,
	in_template: bool,
}

// Unified cross-section semantic model for a Svelte Single File Component
// (`<script module>` + `<script>` + template markup + `<style>` + Svelte 5 runes).
Semantic_Model :: struct {
	js:                  ^js_sem.Semantic,
	css:                 ^css_semantic.Semantic_Model,
	runes:               []Rune_Call,
	is_runes_mode:       bool,
	has_custom_element:  bool,
	store_subscriptions: []Store_Sub,
	unused_css:          []Unused_Css_Selector,
	module_scope:        syntax.Scope_Id,
	instance_scope:      syntax.Scope_Id,
	template_scope:      syntax.Scope_Id,
	has_errors:          bool,
	oom_hit:             bool,
}

// Output returned by `analyze`.
Semantic_Result :: struct {
	model:      ^Semantic_Model,
	has_errors: bool,
	oom_hit:    bool,
}

// Output returned by `analyze_svelte_module` for standalone `.svelte.ts` / `.svelte.js` files.
Module_Semantic_Result :: struct {
	program:    ^js_ast.Program,
	js:         ^js_sem.Semantic,
	runes:      []Rune_Call,
	has_errors: bool,
	oom_hit:    bool,
}

// =============================================================================
// Public Entrypoints
// =============================================================================

// Run unified cross-section semantic analysis over a parsed Svelte SFC `doc` into arena `a`.
// Connects `<script module>`, `<script>`, `<script generics="...">`, template scopes/expressions/
// directives/components/`$store` subscriptions, `<style>` CSS semantics, and Svelte 5.61.1 runes.
@(require_results)
analyze :: proc(
	a: ^arena.Arena,
	doc: ^Document,
	host_sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
	opts: Semantic_Options = SVELTE_SEMANTIC_OPTIONS_DEFAULT,
) -> Semantic_Result {
	if a == nil {
		return Semantic_Result{has_errors = true, oom_hit = true}
	}
	if doc == nil {
		return {}
	}

	alloc := arena.allocator(a)
	model, merr := arena.alloc_clone(a, Semantic_Model{
		module_scope   = syntax.SCOPE_ID_NONE,
		instance_scope = syntax.SCOPE_ID_NONE,
		template_scope = syntax.SCOPE_ID_NONE,
	})
	if merr != nil || model == nil {
		return Semantic_Result{model = nil, has_errors = true, oom_hit = true}
	}

	// 1. Pre-scan `<svelte:options>` and template/script mode signals.
	mode_sig := _scan_doc_mode_signals(doc)
	model.has_custom_element = mode_sig.options.has_custom_element

	// 2. Select `<script module>` Program as JS semantic root, or synthesize an empty module Program.
	root_prog: ^js_ast.Program
	if doc.module_script != nil && doc.module_script.parsed && doc.module_script.parse.program != nil {
		root_prog = doc.module_script.parse.program
	} else {
		desc := source.descriptor_ts(.Module) if doc.is_ts else source.descriptor_js(.Module)
		desc.host = .Svelte
		desc.extension = .Svelte
		desc.features += {.Embedded_Script, .Svelte_Runes}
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

	// 3. Run unified JS/TS + template semantic analysis via `mimir:semantic` Dialect_Hooks.
	store_subs, ss_err := make([dynamic]Store_Sub, 0, 4, alloc)
	if ss_err != .None {
		model.oom_hit = true
		model.has_errors = true
		return Semantic_Result{model = model, has_errors = true, oom_hit = true}
	}

	host_text := host_sf.text if host_sf != nil else ""
	base_offset := host_sf.desc.base_offset if host_sf != nil else 0

	hook_state := _Svelte_Hook_State{
		doc            = doc,
		bag            = bag,
		alloc          = alloc,
		host_text      = host_text,
		base_offset    = base_offset,
		source_id      = doc.source_id,
		prog_id        = root_prog.id,
		module_scope   = syntax.SCOPE_ID_ROOT,
		instance_scope = syntax.SCOPE_ID_NONE,
		template_scope = syntax.SCOPE_ID_NONE,
		store_subs     = &store_subs,
	}
	hook_state.tpl_dollar_shadows.allocator = alloc
	hook_state.store_sc.shadow_names.allocator = alloc
	hook_state.store_sc.shadow_marks.allocator = alloc

	hooks := js_sem.Dialect_Hooks{
		user_data     = &hook_state,
		on_enter_root = _svelte_on_enter_root,
		on_exit_root  = _svelte_on_exit_root,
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

	model.js = js_model
	model.module_scope = hook_state.module_scope
	model.instance_scope = hook_state.instance_scope
	model.template_scope = hook_state.template_scope

	if sem_res.has_errors || hook_state.has_errors {
		model.has_errors = true
	}
	if hook_state.oom_hit {
		model.oom_hit = true
		model.has_errors = true
	}

	// Link every recorded `$store` auto-subscription to its resolved backing `store` Symbol_Id.
	if len(store_subs) > 0 {
		for &sub in store_subs {
			if !syntax.reference_id_is_none(sub.ref_id) {
				sub.symbol_id = js_sem.scoping_reference_symbol(&js_model.scoping, sub.ref_id)
			}
		}
		model.store_subscriptions = store_subs[:]
	}

	// 4. Collect & validate Svelte 5.61.1 runes and runes-mode legacy conflicts.
	runes, is_runes_mode, rune_errs, rune_oom := _analyze_document_runes(
		a,
		doc,
		&js_model.scoping,
		bag,
		opts.check_runes,
		mode_sig,
		host_text,
		base_offset,
	)
	model.runes = runes
	model.is_runes_mode = is_runes_mode
	if rune_oom {
		model.oom_hit = true
		model.has_errors = true
	} else if rune_errs {
		model.has_errors = true
	}

	// 5. Analyze embedded `<style>` CSS semantics if parsed.
	if doc.style != nil && doc.style.parsed && doc.style.parse.sheet != nil {
		css_opts := css_semantic.Css_Semantic_Options{
			synthetic_custom_properties = opts.synthetic_custom_properties,
			custom_properties_open      = opts.css_custom_properties_open,
		}
		css_res := css_semantic.analyze(a, doc.style.parse.sheet, host_sf, bag, css_opts)
		model.css = css_res.sem
		if css_res.oom_hit {
			model.oom_hit = true
			model.has_errors = true
		} else if css_res.has_errors {
			model.has_errors = true
		}

		// 6. Match scoped `<style>` selectors against template elements.
		if opts.check_unused_css && model.css != nil && !model.oom_hit {
			match_res := match_scoped_css(a, doc, model.css, bag, Css_Match_Options{
				emit_diagnostics = true,
			})
			model.unused_css = match_res.unused
			if match_res.oom_hit {
				model.oom_hit = true
				model.has_errors = true
			}
		}
	}

	return Semantic_Result{
		model      = model,
		has_errors = model.has_errors,
		oom_hit    = model.oom_hit,
	}
}

// Parse and analyze a standalone Svelte runes module file (`.svelte.ts` / `.svelte.js`).
// Injects module-valid rune globals (`$state`, `$derived`, `$effect`, `$inspect`), runs `mimir:parser`
// + `mimir:semantic`, and rejects component-only runes (`$props`, `$props.id`, `$bindable`, `$host`).
@(require_results)
analyze_svelte_module :: proc(
	a: ^arena.Arena,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
	opts: Semantic_Options = SVELTE_SEMANTIC_OPTIONS_DEFAULT,
) -> Module_Semantic_Result {
	if a == nil {
		return Module_Semantic_Result{has_errors = true, oom_hit = true}
	}
	if sf == nil {
		return {}
	}

	sf_mod := sf^
	if _path_has_ts_ext(sf_mod.path) && !source.descriptor_is_ts(sf_mod.desc) {
		sf_mod.desc.language = .TypeScript
		sf_mod.desc.features += {.TypeScript}
	}
	sf_mod.desc.module_kind = .Module
	sf_mod.desc.host = .Svelte
	sf_mod.desc.features += {.Svelte_Runes}

	parse_res := js_parser.parse(a, &sf_mod, bag)
	if parse_res.program == nil {
		return Module_Semantic_Result{
			has_errors = true,
			oom_hit    = parse_res.has_fatal_error,
		}
	}

	hooks := js_sem.Dialect_Hooks{
		on_enter_root = _svelte_module_on_enter_root,
	}

	sem_res := js_sem.analyze(a, parse_res.program, bag, js_sem.Semantic_Options{
		dialect_hooks = &hooks,
	})

	js_model, jerr := arena.alloc_clone(a, sem_res.semantic)
	if jerr != nil || js_model == nil {
		return Module_Semantic_Result{
			program    = parse_res.program,
			has_errors = true,
			oom_hit    = true,
		}
	}

	runes, rune_errs, rune_oom := _analyze_module_runes(
		a,
		parse_res.program,
		&js_model.scoping,
		bag,
		opts.check_runes,
	)

	has_err := parse_res.has_errors || sem_res.has_errors || rune_errs || rune_oom
	return Module_Semantic_Result{
		program    = parse_res.program,
		js         = js_model,
		runes      = runes,
		has_errors = has_err,
		oom_hit    = rune_oom,
	}
}

// =============================================================================
// Public Query Helpers (Zero-Allocation Read-Only Queries)
// =============================================================================

// Return true iff script symbol `sym_id` (declared in `<script module>` or `<script>`)
// has at least one resolved reference inside the component template.
@(require_results)
is_script_symbol_used_in_template :: proc "contextless" (
	model: ^Semantic_Model,
	sym_id: syntax.Symbol_Id,
) -> bool {
	if model == nil || model.js == nil || syntax.symbol_id_is_none(sym_id) ||
	   syntax.scope_id_is_none(model.template_scope) {
		return false
	}
	sc := &model.js.scoping
	sym_scope := js_sem.scoping_symbol_scope(sc, sym_id)
	if syntax.scope_id_is_none(sym_scope) || _scope_is_in_template(sc, sym_scope, model.template_scope) {
		return false
	}

	refs := js_sem.scoping_symbol_resolved_references(sc, sym_id)
	for ref_id in refs {
		ref_scope := js_sem.scoping_reference_scope(sc, ref_id)
		if _scope_is_in_template(sc, ref_scope, model.template_scope) {
			return true
		}
	}
	return false
}

// Populate caller-provided `out_buf` with all `Rune_Call` entries matching `kind`
// and return `out_buf[:]`.
@(require_results)
find_runes_by_kind :: proc(
	model: ^Semantic_Model,
	kind: Rune_Kind,
	out_buf: ^[dynamic]Rune_Call,
) -> []Rune_Call {
	if out_buf == nil {
		return nil
	}
	clear(out_buf)
	if model == nil {
		return out_buf[:]
	}
	for rc in model.runes {
		if rc.kind == kind {
			_, _ = append(out_buf, rc)
		}
	}
	return out_buf[:]
}

// =============================================================================
// Dialect Hook State & Callbacks
// =============================================================================

@(private = "file")
_SVELTE_COMPONENT_RUNE_GLOBALS :: [7]string{
	"$state",
	"$derived",
	"$effect",
	"$props",
	"$bindable",
	"$inspect",
	"$host",
}

@(private = "file")
_SVELTE_MODULE_RUNE_GLOBALS :: [4]string{
	"$state",
	"$derived",
	"$effect",
	"$inspect",
}

@(private = "file")
_SVELTE_LEGACY_GLOBALS :: [3]string{
	"$$props",
	"$$restProps",
	"$$slots",
}

@(private = "file")
_Svelte_Hook_State :: struct {
	doc:                ^Document,
	bag:                ^diag.Diag_Bag,
	alloc:              mem.Allocator,
	host_text:          string,
	base_offset:        u32,
	source_id:          sp.Source_Id,
	prog_id:            syntax.Node_Id,
	module_scope:       syntax.Scope_Id,
	instance_scope:     syntax.Scope_Id,
	template_scope:     syntax.Scope_Id,
	store_subs:         ^[dynamic]Store_Sub,
	tpl_dollar_shadows: [dynamic]string,
	store_sc:           _Store_Scan_Ctx,
	store_wctx:         js_ast.Walk_Ctx,
	store_wctx_ready:   bool,
	has_errors:         bool,
	oom_hit:            bool,
}

// Fast O(len) pre-check: returns false iff `span` within `host_text` contains neither '$' nor '\\'
// (so neither `$store` auto-subscriptions nor `$rune` calls — even via `\u0024` — can occur inside it).
// Returns true conservatively when `host_text` is empty or `span` is out of bounds.
@(private = "package", require_results)
_span_has_dollar_or_escape :: proc "contextless" (
	host_text: string,
	base_offset: u32,
	span: sp.Span,
) -> bool #no_bounds_check {
	if len(host_text) == 0 || span.end <= span.start || span.start < base_offset {
		return true
	}
	lo := int(span.start - base_offset)
	hi := int(span.end - base_offset)
	if lo < 0 || hi > len(host_text) {
		return true
	}
	for i in lo ..< hi {
		b := host_text[i]
		if b == '$' || b == '\\' {
			return true
		}
	}
	return false
}

@(private = "file")
_svelte_module_on_enter_root :: proc(ctx: ^js_sem.Dialect_Ctx, prog: ^js_ast.Program) {
	span := sp.empty_at(prog.span.start) if prog != nil else sp.SPAN_EMPTY
	for name in _SVELTE_MODULE_RUNE_GLOBALS {
		_ = js_sem.dialect_declare_synthetic_symbol(ctx, name, span, {.Function, .Host_Global, .Reactive_Binding})
	}
}

@(private = "file")
_svelte_on_enter_root :: proc(ctx: ^js_sem.Dialect_Ctx, prog: ^js_ast.Program) {
	st := (^_Svelte_Hook_State)(ctx.user_data)
	span := sp.empty_at(prog.span.start) if prog != nil else sp.SPAN_EMPTY

	// 1. Inject synthetic Svelte 5 rune globals & legacy component globals in Root Scope.
	for name in _SVELTE_COMPONENT_RUNE_GLOBALS {
		_ = js_sem.dialect_declare_synthetic_symbol(ctx, name, span, {.Function, .Host_Global, .Reactive_Binding})
	}
	for name in _SVELTE_LEGACY_GLOBALS {
		_ = js_sem.dialect_declare_synthetic_symbol(ctx, name, span, {.Block_Scoped_Variable, .Const_Variable, .Host_Global})
	}

	// 2. Inject `<script module generics="...">` (if any) into module Root Scope.
	//    Instance `<script generics="...">` type parameters are injected into `instance_scope`
	//    inside `_svelte_on_exit_root` so they never leak into `<script module>`.
	if st != nil && st.doc != nil {
		if st.doc.module_script != nil && st.doc.module_script.generics != nil {
			js_sem.dialect_visit_extra_params(ctx, nil, st.doc.module_script.generics)
		}
	}
}

@(private = "file")
_svelte_on_exit_root :: proc(ctx: ^js_sem.Dialect_Ctx, prog: ^js_ast.Program) {
	st := (^_Svelte_Hook_State)(ctx.user_data)
	if st == nil || st.doc == nil {
		return
	}

	// Note: `$store` auto-subscriptions are disallowed in `<script module>` in Svelte 5,
	// so module statements are intentionally NOT scanned for `$store` subscriptions.

	// Push Instance Scope (child of Root Scope) so module bindings flow into instance `<script>`
	// while instance bindings and `<script generics="...">` never leak back into `<script module>`.
	st.instance_scope = js_sem.dialect_push_scope(ctx, prog.id, {.Script_Setup, .Strict_Mode})

	if st.doc.instance_script != nil {
		if st.doc.instance_script.generics != nil {
			js_sem.dialect_visit_extra_params(ctx, nil, st.doc.instance_script.generics)
		}
		if st.doc.instance_script.parsed && st.doc.instance_script.parse.program != nil {
			inst_stmts := st.doc.instance_script.parse.program.body
			js_sem.dialect_visit_extra_stmts(ctx, inst_stmts)
			_scan_store_subs_in_stmts(st, ctx, inst_stmts, in_template = false)
		}
	}

	// Push Template Root Scope (child of Instance Scope).
	st.template_scope = js_sem.dialect_push_scope(ctx, prog.id, {.Template_Scope, .Strict_Mode})
	_walk_template_fragment(st, ctx, st.doc.children, parent_allows_at_const = false, depth = 0)
	js_sem.dialect_pop_scope(ctx)

	js_sem.dialect_pop_scope(ctx)
}

// =============================================================================
// Recursive Template Semantic Walk
// =============================================================================

@(private = "file")
_emit_semantic_error :: proc(
	st: ^_Svelte_Hook_State,
	code: diag.Diag_Code,
	span: sp.Span,
	tag: string,
	hint: string,
) {
	st.has_errors = true
	if st.bag == nil {
		return
	}
	diag.bag_push(st.bag, diag.Diagnostic{
		span      = span,
		source_id = st.source_id,
		code      = code,
		severity  = .Error,
		tag       = tag,
		hint      = hint,
	})
}

@(private = "file")
_walk_template_fragment :: proc(
	st: ^_Svelte_Hook_State,
	ctx: ^js_sem.Dialect_Ctx,
	nodes: []Node,
	parent_allows_at_const: bool,
	depth: u32,
) {
	if len(nodes) == 0 || st.oom_hit || depth > MAX_HARD_DEPTH {
		return
	}

	frag_shadow_mark := len(st.tpl_dollar_shadows)
	defer {
		if !st.oom_hit && frag_shadow_mark <= len(st.tpl_dollar_shadows) {
			resize(&st.tpl_dollar_shadows, frag_shadow_mark)
		}
	}

	// Pass 1: Hoist `{#snippet name(...)}` names in the enclosing fragment scope
	// and validate legacy `{@const}` direct-parent placement.
	for node in nodes {
		if st.oom_hit {
			return
		}
		#partial switch n in node {
		case ^Snippet_Block:
			if n != nil && len(n.name) > 0 {
				_ = js_sem.dialect_declare_synthetic_symbol(ctx, n.name, n.name_span, {.Function})
				_push_tpl_dollar_shadow(st, n.name)
			}
		case ^Const_Tag:
			if n != nil && n.is_legacy_at_const && !parent_allows_at_const {
				_emit_semantic_error(
					st,
					DIAG_H_SVELTE_CONST_INVALID_PLACEMENT,
					n.span,
					"svelte.const_invalid_placement",
					"{@const ...} is only valid as an immediate child of a block, component, or <svelte:boundary>",
				)
			}
		}
	}

	// Pass 2: Visit declarations, expressions, elements, components, directives, and blocks.
	for node in nodes {
		if st.oom_hit {
			return
		}
		_walk_template_node(st, ctx, node, depth)
	}
}

@(private = "file")
_walk_template_node :: proc(
	st: ^_Svelte_Hook_State,
	ctx: ^js_sem.Dialect_Ctx,
	node: Node,
	depth: u32,
) {
	if node == nil || st.oom_hit || depth > MAX_HARD_DEPTH {
		return
	}

	#partial switch n in node {
	case ^Element:
		if n == nil {
			return
		}
		// Handle `<$StoreComp />` store-backed dynamic components (parsed as Element when no `.` in tag name).
		if len(n.tag_name) >= 2 && n.tag_name[0] == '$' && n.tag_name[1] != '$' {
			root_name := _member_root_ident(n.tag_name)
			if len(root_name) >= 2 && !is_rune_root_ident(root_name) {
				if _is_tpl_dollar_shadowed(st, root_name) {
					_ = js_sem.dialect_record_extra_ident_ref(ctx, root_name, st.prog_id, {.Read})
				} else {
					_record_store_sub_ref(st, ctx, root_name[1:], n.open_name_span, st.prog_id, {.Read}, in_template = true)
				}
			}
		}
		_visit_template_attrs(st, ctx, n.attrs)
		has_let := _attrs_have_let_directive(n.attrs)
		if has_let || _fragment_has_local_decls(n.children) {
			let_mark := len(st.tpl_dollar_shadows)
			_ = js_sem.dialect_push_scope(ctx, st.prog_id, {.Template_Scope, .Strict_Mode})
			if has_let {
				_declare_let_directives(st, ctx, n.attrs)
			}
			_walk_template_fragment(st, ctx, n.children, parent_allows_at_const = false, depth = depth + 1)
			js_sem.dialect_pop_scope(ctx)
			if !st.oom_hit && let_mark <= len(st.tpl_dollar_shadows) {
				resize(&st.tpl_dollar_shadows, let_mark)
			}
		} else {
			_walk_template_fragment(st, ctx, n.children, parent_allows_at_const = false, depth = depth + 1)
		}

	case ^Component:
		if n == nil {
			return
		}
		// Record reference to component root identifier (`<MyComp />`, `<UI.Card />`, `<$StoreComp />`).
		root_name := n.name_parts[0] if len(n.name_parts) > 0 else n.name
		if len(root_name) > 0 {
			if (n.is_store || (len(root_name) >= 2 && root_name[0] == '$' && root_name[1] != '$')) &&
			   !_is_tpl_dollar_shadowed(st, root_name) {
				_record_store_sub_ref(st, ctx, root_name[1:], n.open_name_span, st.prog_id, {.Read}, in_template = true)
			} else {
				_ = js_sem.dialect_record_extra_ident_ref(ctx, root_name, st.prog_id, {.Read})
			}
		}
		_visit_template_attrs(st, ctx, n.attrs)
		has_let := _attrs_have_let_directive(n.attrs)
		if len(n.children) > 0 || has_let {
			let_mark := len(st.tpl_dollar_shadows)
			_ = js_sem.dialect_push_scope(ctx, st.prog_id, {.Template_Scope, .Strict_Mode})
			if has_let {
				_declare_let_directives(st, ctx, n.attrs)
			}
			_walk_template_fragment(st, ctx, n.children, parent_allows_at_const = true, depth = depth + 1)
			js_sem.dialect_pop_scope(ctx)
			if !st.oom_hit && let_mark <= len(st.tpl_dollar_shadows) {
				resize(&st.tpl_dollar_shadows, let_mark)
			}
		}

	case ^Svelte_Element:
		if n == nil {
			return
		}
		// Note: `this={expr}` is retained in `n.attrs` (and mirrored into `n.tag_expr`),
		// so visiting `n.attrs` visits `this={expr}` exactly once.
		_visit_template_attrs(st, ctx, n.attrs)
		has_let := _attrs_have_let_directive(n.attrs)
		allows_at_const := n.element_kind == .Boundary || n.element_kind == .Fragment ||
		                   n.element_kind == .Component || n.element_kind == .Element
		if len(n.children) > 0 || has_let {
			let_mark := len(st.tpl_dollar_shadows)
			_ = js_sem.dialect_push_scope(ctx, st.prog_id, {.Template_Scope, .Strict_Mode})
			if has_let {
				_declare_let_directives(st, ctx, n.attrs)
			}
			_walk_template_fragment(st, ctx, n.children, parent_allows_at_const = allows_at_const, depth = depth + 1)
			js_sem.dialect_pop_scope(ctx)
			if !st.oom_hit && let_mark <= len(st.tpl_dollar_shadows) {
				resize(&st.tpl_dollar_shadows, let_mark)
			}
		}

	case ^Slot_Element:
		if n == nil {
			return
		}
		_visit_template_attrs(st, ctx, n.attrs)
		has_let := _attrs_have_let_directive(n.attrs)
		if len(n.children) > 0 || has_let {
			let_mark := len(st.tpl_dollar_shadows)
			_ = js_sem.dialect_push_scope(ctx, st.prog_id, {.Template_Scope, .Strict_Mode})
			if has_let {
				_declare_let_directives(st, ctx, n.attrs)
			}
			_walk_template_fragment(st, ctx, n.children, parent_allows_at_const = false, depth = depth + 1)
			js_sem.dialect_pop_scope(ctx)
			if !st.oom_hit && let_mark <= len(st.tpl_dollar_shadows) {
				resize(&st.tpl_dollar_shadows, let_mark)
			}
		}

	case ^Expression_Tag:
		if n != nil && n.expr != nil {
			_visit_template_expr(st, ctx, n.expr)
		}

	case ^Html_Tag:
		if n != nil && n.expr != nil {
			_visit_template_expr(st, ctx, n.expr)
		}

	case ^Render_Tag:
		if n != nil && n.expr != nil {
			_visit_template_expr(st, ctx, n.expr)
		}

	case ^Attach_Tag:
		if n != nil && n.expr != nil {
			_visit_template_expr(st, ctx, n.expr)
		}

	case ^Debug_Tag:
		if n != nil {
			for id in n.identifiers {
				if len(id.name) >= 2 && id.name[0] == '$' && id.name[1] != '$' &&
				   !is_rune_root_ident(id.name) && !_is_tpl_dollar_shadowed(st, id.name) {
					_record_store_sub_ref(st, ctx, id.name[1:], id.span, st.prog_id, {.Read}, in_template = true)
				} else if len(id.name) > 0 {
					_ = js_sem.dialect_record_extra_ident_ref(ctx, id.name, st.prog_id, {.Read})
				}
			}
		}

	case ^Const_Tag:
		if n != nil && n.decl != nil {
			stmts := [1]js_ast.Stmt{n.decl}
			js_sem.dialect_visit_extra_stmts(ctx, stmts[:])
			_scan_store_subs_in_stmts(st, ctx, stmts[:], in_template = true)
			for d in n.decl.declarations {
				if d != nil {
					_push_tpl_dollar_shadow_from_pattern(st, d.binding)
				}
			}
		}

	case ^Let_Tag:
		if n != nil && n.decl != nil {
			stmts := [1]js_ast.Stmt{n.decl}
			js_sem.dialect_visit_extra_stmts(ctx, stmts[:])
			_scan_store_subs_in_stmts(st, ctx, stmts[:], in_template = true)
			for d in n.decl.declarations {
				if d != nil {
					_push_tpl_dollar_shadow_from_pattern(st, d.binding)
				}
			}
		}

	case ^If_Block:
		if n == nil {
			return
		}
		if n.test != nil {
			_visit_template_expr(st, ctx, n.test)
		}
		_ = js_sem.dialect_push_scope(ctx, st.prog_id, {.Template_Scope, .Strict_Mode})
		_walk_template_fragment(st, ctx, n.consequent, parent_allows_at_const = true, depth = depth + 1)
		js_sem.dialect_pop_scope(ctx)

		if len(n.alternate) > 0 {
			_ = js_sem.dialect_push_scope(ctx, st.prog_id, {.Template_Scope, .Strict_Mode})
			_walk_template_fragment(st, ctx, n.alternate, parent_allows_at_const = true, depth = depth + 1)
			js_sem.dialect_pop_scope(ctx)
		}

	case ^Each_Block:
		if n == nil {
			return
		}
		// Iterable expression is evaluated in the outer scope.
		if n.expr != nil {
			_visit_template_expr(st, ctx, n.expr)
		}
		// Loop body scope holds item binding, optional index, and key expression.
		each_mark := len(st.tpl_dollar_shadows)
		_ = js_sem.dialect_push_scope(ctx, st.prog_id, {.Template_Scope, .Strict_Mode})
		if n.has_binding && n.binding != nil {
			js_sem.dialect_visit_extra_binding_pattern(ctx, n.binding, {.Block_Scoped_Variable}, n.binding_type)
			_scan_store_subs_in_binding_pattern(st, ctx, n.binding, in_template = true)
			_push_tpl_dollar_shadow_from_pattern(st, n.binding)
		}
		if n.has_index && len(n.index_name) > 0 {
			_ = js_sem.dialect_declare_synthetic_symbol(ctx, n.index_name, n.index_span, {.Block_Scoped_Variable})
			_push_tpl_dollar_shadow(st, n.index_name)
		}
		if n.has_key && n.key_expr != nil {
			_visit_template_expr(st, ctx, n.key_expr)
		}
		_walk_template_fragment(st, ctx, n.body, parent_allows_at_const = true, depth = depth + 1)
		js_sem.dialect_pop_scope(ctx)
		if !st.oom_hit && each_mark <= len(st.tpl_dollar_shadows) {
			resize(&st.tpl_dollar_shadows, each_mark)
		}

		// Fallback (`{:else}`) has its own isolated scope without loop bindings.
		if len(n.fallback) > 0 {
			_ = js_sem.dialect_push_scope(ctx, st.prog_id, {.Template_Scope, .Strict_Mode})
			_walk_template_fragment(st, ctx, n.fallback, parent_allows_at_const = true, depth = depth + 1)
			js_sem.dialect_pop_scope(ctx)
		}

	case ^Await_Block:
		if n == nil {
			return
		}
		if n.expr != nil {
			_visit_template_expr(st, ctx, n.expr)
		}
		if len(n.pending) > 0 {
			_ = js_sem.dialect_push_scope(ctx, st.prog_id, {.Template_Scope, .Strict_Mode})
			_walk_template_fragment(st, ctx, n.pending, parent_allows_at_const = true, depth = depth + 1)
			js_sem.dialect_pop_scope(ctx)
		}
		if n.has_then || len(n.then_body) > 0 || n.value_pattern != nil {
			then_mark := len(st.tpl_dollar_shadows)
			_ = js_sem.dialect_push_scope(ctx, st.prog_id, {.Template_Scope, .Strict_Mode})
			if n.value_pattern != nil {
				js_sem.dialect_visit_extra_binding_pattern(ctx, n.value_pattern, {.Block_Scoped_Variable}, n.value_type)
				_scan_store_subs_in_binding_pattern(st, ctx, n.value_pattern, in_template = true)
				_push_tpl_dollar_shadow_from_pattern(st, n.value_pattern)
			}
			_walk_template_fragment(st, ctx, n.then_body, parent_allows_at_const = true, depth = depth + 1)
			js_sem.dialect_pop_scope(ctx)
			if !st.oom_hit && then_mark <= len(st.tpl_dollar_shadows) {
				resize(&st.tpl_dollar_shadows, then_mark)
			}
		}
		if n.has_catch || len(n.catch_body) > 0 || n.error_pattern != nil {
			catch_mark := len(st.tpl_dollar_shadows)
			_ = js_sem.dialect_push_scope(ctx, st.prog_id, {.Template_Scope, .Strict_Mode})
			if n.error_pattern != nil {
				js_sem.dialect_visit_extra_binding_pattern(ctx, n.error_pattern, {.Block_Scoped_Variable}, n.error_type)
				_scan_store_subs_in_binding_pattern(st, ctx, n.error_pattern, in_template = true)
				_push_tpl_dollar_shadow_from_pattern(st, n.error_pattern)
			}
			_walk_template_fragment(st, ctx, n.catch_body, parent_allows_at_const = true, depth = depth + 1)
			js_sem.dialect_pop_scope(ctx)
			if !st.oom_hit && catch_mark <= len(st.tpl_dollar_shadows) {
				resize(&st.tpl_dollar_shadows, catch_mark)
			}
		}

	case ^Key_Block:
		if n == nil {
			return
		}
		if n.expr != nil {
			_visit_template_expr(st, ctx, n.expr)
		}
		_ = js_sem.dialect_push_scope(ctx, st.prog_id, {.Template_Scope, .Strict_Mode})
		_walk_template_fragment(st, ctx, n.body, parent_allows_at_const = true, depth = depth + 1)
		js_sem.dialect_pop_scope(ctx)

	case ^Snippet_Block:
		if n == nil {
			return
		}
		// Snippet name was hoisted in Pass 1; params & type_params live in the snippet body scope.
		snip_mark := len(st.tpl_dollar_shadows)
		_ = js_sem.dialect_push_scope(ctx, st.prog_id, {.Function, .Template_Scope, .Strict_Mode})
		js_sem.dialect_visit_extra_params(ctx, n.params, n.type_params)
		if n.params != nil {
			for param in n.params.items {
				if param != nil {
					if param.pattern != nil {
						_scan_store_subs_in_binding_pattern(st, ctx, param.pattern, in_template = true)
					}
					if param.initializer != nil {
						_scan_store_subs_in_expr(st, ctx, param.initializer, in_template = true)
					}
					if param.pattern != nil {
						_push_tpl_dollar_shadow_from_pattern(st, param.pattern)
					}
				}
			}
			if n.params.rest != nil && n.params.rest.rest != nil {
				_scan_store_subs_in_binding_pattern(st, ctx, n.params.rest.rest.argument, in_template = true)
				_push_tpl_dollar_shadow_from_pattern(st, n.params.rest.rest.argument)
			}
		}
		_walk_template_fragment(st, ctx, n.body, parent_allows_at_const = true, depth = depth + 1)
		js_sem.dialect_pop_scope(ctx)
		if !st.oom_hit && snip_mark <= len(st.tpl_dollar_shadows) {
			resize(&st.tpl_dollar_shadows, snip_mark)
		}
	}
}

@(private = "file")
_visit_template_expr :: proc(
	st: ^_Svelte_Hook_State,
	ctx: ^js_sem.Dialect_Ctx,
	expr: js_ast.Expr,
) {
	if expr == nil {
		return
	}
	js_sem.dialect_visit_extra_expr(ctx, expr)
	_scan_store_subs_in_expr(st, ctx, expr, in_template = true)
}

@(private = "file")
_visit_template_attrs :: proc(
	st: ^_Svelte_Hook_State,
	ctx: ^js_sem.Dialect_Ctx,
	attrs: []Attr_Item,
) {
	for item in attrs {
		if st.oom_hit {
			return
		}
		switch a in item {
		case ^Attribute:
			if a == nil {
				continue
			}
			for part in a.parts {
				if et, ok := part.(^Expression_Tag); ok && et != nil && et.expr != nil {
					_visit_template_expr(st, ctx, et.expr)
				}
			}

		case ^Spread_Attr:
			if a != nil && a.expr != nil {
				_visit_template_expr(st, ctx, a.expr)
			}

		case ^Attach_Tag:
			if a != nil && a.expr != nil {
				_visit_template_expr(st, ctx, a.expr)
			}

		case ^Directive:
			if a == nil {
				continue
			}
			_visit_template_directive(st, ctx, a)
		}
	}
}

@(private = "file")
_visit_template_directive :: proc(
	st: ^_Svelte_Hook_State,
	ctx: ^js_sem.Dialect_Ctx,
	d: ^Directive,
) {
	switch d.kind {
	case .Let:
		// Handled inside the owning element/component's child scope.
		return

	case .On:
		// `d.name` is an event name; only handler expression is a JS reference.
		if d.expr != nil {
			_visit_template_expr(st, ctx, d.expr)
		} else {
			_visit_attr_parts(st, ctx, d.parts)
		}

	case .Bind:
		if d.is_shorthand {
			if len(d.name) > 0 && d.name != "this" {
				_record_directive_ident(st, ctx, d.name, d.name_span, {.Read, .Write})
			}
		} else if d.expr != nil {
			// Direct identifier `bind:value={x}` or `bind:value={$store}` is a read+write binding.
			if ident, is_id := d.expr.(^js_ast.Ident_Ref); is_id && ident != nil {
				if len(ident.name) >= 2 && ident.name[0] == '$' && ident.name[1] != '$' &&
				   !is_rune_root_ident(ident.name) && !_is_tpl_dollar_shadowed(st, ident.name) {
					_record_store_sub_ref(st, ctx, ident.name[1:], ident.span, ident.id, {.Read, .Write}, in_template = true)
				} else {
					ident.reference_id = js_sem.dialect_record_extra_ident_ref(ctx, ident.name, ident.id, {.Read, .Write})
				}
			} else {
				_visit_template_expr(st, ctx, d.expr)
			}
		} else {
			_visit_attr_parts(st, ctx, d.parts)
		}

	case .Class:
		if d.is_shorthand {
			if len(d.name) > 0 {
				_record_directive_ident(st, ctx, d.name, d.name_span, {.Read})
			}
		} else if d.expr != nil {
			_visit_template_expr(st, ctx, d.expr)
		} else {
			_visit_attr_parts(st, ctx, d.parts)
		}

	case .Style:
		if d.is_shorthand {
			if _is_plain_ident_name(d.name) {
				_record_directive_ident(st, ctx, d.name, d.name_span, {.Read})
			}
		} else {
			if d.expr != nil {
				_visit_template_expr(st, ctx, d.expr)
			}
			_visit_attr_parts(st, ctx, d.parts)
		}

	case .Use, .Transition, .In, .Out, .Animate:
		// Directive name references a JS function/member (e.g. `use:tooltip`, `transition:ns.fade`).
		root := _member_root_ident(d.name)
		if len(root) > 0 {
			_record_directive_ident(st, ctx, root, d.name_span, {.Read})
		}
		if d.expr != nil {
			_visit_template_expr(st, ctx, d.expr)
		} else {
			_visit_attr_parts(st, ctx, d.parts)
		}
	}
}

@(private = "file")
_visit_attr_parts :: proc(
	st: ^_Svelte_Hook_State,
	ctx: ^js_sem.Dialect_Ctx,
	parts: []Attribute_Part,
) {
	for part in parts {
		if et, ok := part.(^Expression_Tag); ok && et != nil && et.expr != nil {
			_visit_template_expr(st, ctx, et.expr)
		}
	}
}

@(private = "file")
_record_directive_ident :: proc(
	st: ^_Svelte_Hook_State,
	ctx: ^js_sem.Dialect_Ctx,
	name: string,
	span: sp.Span,
	flags: syntax.Reference_Flags,
) {
	if len(name) >= 2 && name[0] == '$' && name[1] != '$' &&
	   !is_rune_root_ident(name) && !_is_tpl_dollar_shadowed(st, name) {
		_record_store_sub_ref(st, ctx, name[1:], span, st.prog_id, flags, in_template = true)
	} else if len(name) > 0 {
		_ = js_sem.dialect_record_extra_ident_ref(ctx, name, st.prog_id, flags)
	}
}

// =============================================================================
// Legacy `let:` Slot Prop Bindings
// =============================================================================

@(private = "file", require_results)
_attrs_have_let_directive :: proc "contextless" (attrs: []Attr_Item) -> bool {
	for item in attrs {
		if d, ok := item.(^Directive); ok && d != nil && d.kind == .Let {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_fragment_has_local_decls :: proc "contextless" (nodes: []Node) -> bool {
	for node in nodes {
		#partial switch _ in node {
		case ^Const_Tag, ^Let_Tag, ^Snippet_Block:
			return true
		}
	}
	return false
}

@(private = "file")
_declare_let_directives :: proc(st: ^_Svelte_Hook_State, ctx: ^js_sem.Dialect_Ctx, attrs: []Attr_Item) {
	for item in attrs {
		if st.oom_hit {
			return
		}
		d, ok := item.(^Directive)
		if !ok || d == nil || d.kind != .Let {
			continue
		}
		if d.is_shorthand || d.expr == nil {
			if len(d.name) > 0 {
				_ = js_sem.dialect_declare_synthetic_symbol(ctx, d.name, d.name_span, {.Block_Scoped_Variable})
				_push_tpl_dollar_shadow(st, d.name)
			}
		} else {
			_declare_let_expr_bindings(st, ctx, d.expr, depth = 0)
		}
	}
}

// Extract binding identifiers from a `let:prop={...}` expression (parsed as JS Expr:
// `Ident_Ref`, `Object_Expr`, `Array_Expr`, `Assignment_Expr`, `Spread_Element`).
@(private = "file")
_declare_let_expr_bindings :: proc(
	st: ^_Svelte_Hook_State,
	ctx: ^js_sem.Dialect_Ctx,
	expr: js_ast.Expr,
	depth: u32 = 0,
) {
	if expr == nil || st.oom_hit || depth > MAX_HARD_DEPTH {
		return
	}
	#partial switch e in expr {
	case ^js_ast.Ident_Ref:
		if e != nil && len(e.name) > 0 {
			_ = js_sem.dialect_declare_synthetic_symbol(ctx, e.name, e.span, {.Block_Scoped_Variable})
			_push_tpl_dollar_shadow(st, e.name)
		}
	case ^js_ast.Paren_Expr:
		if e != nil {
			_declare_let_expr_bindings(st, ctx, e.expression, depth + 1)
		}
	case ^js_ast.Assignment_Expr:
		if e != nil {
			if id, is_id := e.left.(^js_ast.Ident_Ref); is_id && id != nil && len(id.name) > 0 {
				_ = js_sem.dialect_declare_synthetic_symbol(ctx, id.name, id.span, {.Block_Scoped_Variable})
				_push_tpl_dollar_shadow(st, id.name)
			}
		}
	case ^js_ast.Object_Expr:
		if e != nil {
			for prop in e.properties {
				#partial switch p in prop {
				case ^js_ast.Object_Property:
					if p != nil {
						_declare_let_expr_bindings(st, ctx, p.value, depth + 1)
					}
				case ^js_ast.Spread_Element:
					if p != nil {
						_declare_let_expr_bindings(st, ctx, p.argument, depth + 1)
					}
				}
			}
		}
	case ^js_ast.Array_Expr:
		if e != nil {
			for elem in e.elements {
				if el, is_spread := elem.(^js_ast.Spread_Element); is_spread {
					if el != nil {
						_declare_let_expr_bindings(st, ctx, el.argument, depth + 1)
					}
				} else if el, is_expr := js_ast.array_elem_as_expr(elem); is_expr {
					_declare_let_expr_bindings(st, ctx, el, depth + 1)
				}
			}
		}
	}
}

// =============================================================================
// `$store` Auto-Subscription Detection
// =============================================================================

@(private = "file")
_Store_Scan_Ctx :: struct {
	st:            ^_Svelte_Hook_State,
	ctx:           ^js_sem.Dialect_Ctx,
	in_template:   bool,
	shadow_names:  [dynamic]string,
	shadow_marks:  [dynamic]int,
}

@(private = "file")
_record_store_sub_ref :: proc(
	st: ^_Svelte_Hook_State,
	ctx: ^js_sem.Dialect_Ctx,
	store_name: string,
	span: sp.Span,
	node_id: syntax.Node_Id,
	flags: syntax.Reference_Flags,
	in_template: bool,
) {
	if len(store_name) == 0 || st.oom_hit {
		return
	}
	ref_id := js_sem.dialect_record_extra_ident_ref(ctx, store_name, node_id, flags)
	if _, aerr := append(st.store_subs, Store_Sub{
		store_name  = store_name,
		span        = span,
		symbol_id   = syntax.SYMBOL_ID_NONE,
		ref_id      = ref_id,
		in_template = in_template,
	}); aerr != .None {
		st.oom_hit = true
		st.has_errors = true
	}
}

@(private = "file")
_push_tpl_dollar_shadow :: proc(st: ^_Svelte_Hook_State, name: string) {
	if st.oom_hit || len(name) < 2 || name[0] != '$' || name[1] == '$' {
		return
	}
	if _, err := append(&st.tpl_dollar_shadows, name); err != .None {
		st.oom_hit = true
		st.has_errors = true
	}
}

@(private = "file")
_push_tpl_dollar_shadow_from_pattern :: proc(
	st: ^_Svelte_Hook_State,
	pat: js_ast.Binding_Pattern,
	depth: u32 = 0,
) {
	if pat == nil || st.oom_hit || depth > MAX_HARD_DEPTH {
		return
	}
	#partial switch p in pat {
	case ^js_ast.Binding_Ident:
		if p != nil {
			_push_tpl_dollar_shadow(st, p.name)
		}
	case ^js_ast.Assignment_Pattern:
		if p != nil {
			_push_tpl_dollar_shadow_from_pattern(st, p.left, depth + 1)
		}
	case ^js_ast.Object_Pattern:
		if p != nil {
			for prop in p.properties {
				if prop != nil {
					_push_tpl_dollar_shadow_from_pattern(st, prop.value, depth + 1)
				}
			}
			if p.rest != nil {
				_push_tpl_dollar_shadow_from_pattern(st, p.rest.argument, depth + 1)
			}
		}
	case ^js_ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(js_ast.Binding_Pattern); ok {
					_push_tpl_dollar_shadow_from_pattern(st, bp, depth + 1)
				}
			}
			if p.rest != nil {
				_push_tpl_dollar_shadow_from_pattern(st, p.rest.argument, depth + 1)
			}
		}
	}
}

@(private = "file", require_results)
_is_tpl_dollar_shadowed :: proc "contextless" (st: ^_Svelte_Hook_State, name: string) -> bool {
	for s in st.tpl_dollar_shadows {
		if s == name {
			return true
		}
	}
	return false
}

@(private = "file")
_store_shadow_push_name :: proc(sc: ^_Store_Scan_Ctx, name: string) {
	if sc.st.oom_hit || len(name) < 2 || name[0] != '$' || name[1] == '$' {
		return
	}
	if _, err := append(&sc.shadow_names, name); err != .None {
		sc.st.oom_hit = true
		sc.st.has_errors = true
	}
}

@(private = "file", require_results)
_store_shadow_push_mark :: proc(sc: ^_Store_Scan_Ctx) -> bool {
	if sc.st.oom_hit {
		return false
	}
	if _, err := append(&sc.shadow_marks, len(sc.shadow_names)); err != .None {
		sc.st.oom_hit = true
		sc.st.has_errors = true
		return false
	}
	return true
}

@(private = "file")
_push_dollar_shadow_from_pattern :: proc(
	sc: ^_Store_Scan_Ctx,
	pat: js_ast.Binding_Pattern,
	depth: u32 = 0,
) {
	if pat == nil || sc.st.oom_hit || depth > MAX_HARD_DEPTH {
		return
	}
	#partial switch p in pat {
	case ^js_ast.Binding_Ident:
		if p != nil {
			_store_shadow_push_name(sc, p.name)
		}
	case ^js_ast.Assignment_Pattern:
		if p != nil {
			_push_dollar_shadow_from_pattern(sc, p.left, depth + 1)
		}
	case ^js_ast.Object_Pattern:
		if p != nil {
			for prop in p.properties {
				if prop != nil {
					_push_dollar_shadow_from_pattern(sc, prop.value, depth + 1)
				}
			}
			if p.rest != nil {
				_push_dollar_shadow_from_pattern(sc, p.rest.argument, depth + 1)
			}
		}
	case ^js_ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(js_ast.Binding_Pattern); ok {
					_push_dollar_shadow_from_pattern(sc, bp, depth + 1)
				}
			}
			if p.rest != nil {
				_push_dollar_shadow_from_pattern(sc, p.rest.argument, depth + 1)
			}
		}
	}
}

@(private = "file")
_push_dollar_shadow_from_params :: proc(sc: ^_Store_Scan_Ctx, params: ^js_ast.Formal_Parameters) {
	if params == nil || sc.st.oom_hit {
		return
	}
	for item in params.items {
		if item != nil {
			_push_dollar_shadow_from_pattern(sc, item.pattern)
		}
	}
	if params.rest != nil && params.rest.rest != nil {
		_push_dollar_shadow_from_pattern(sc, params.rest.rest.argument)
	}
}

@(private = "file", require_results)
_is_dollar_shadowed :: proc "contextless" (sc: ^_Store_Scan_Ctx, name: string) -> bool {
	for s in sc.shadow_names {
		if s == name {
			return true
		}
	}
	if sc.in_template && sc.st != nil {
		return _is_tpl_dollar_shadowed(sc.st, name)
	}
	return false
}

@(private = "file")
_store_scan_enter :: proc(wctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) -> js_ast.Walk_Control {
	sc := (^_Store_Scan_Ctx)(wctx.user_data)
	if sc == nil || sc.st.oom_hit {
		return .Stop
	}

	#partial switch n in node {
	case ^js_ast.Function_Node:
		if n != nil {
			if n.kind == .Declaration && n.name != nil {
				_store_shadow_push_name(sc, n.name.name)
			}
			if !_store_shadow_push_mark(sc) {
				return .Stop
			}
			if n.kind != .Declaration && n.name != nil {
				_store_shadow_push_name(sc, n.name.name)
			}
			_push_dollar_shadow_from_params(sc, n.params)
		}
	case ^js_ast.Class_Node:
		if n != nil {
			if n.kind == .Declaration && n.name != nil {
				_store_shadow_push_name(sc, n.name.name)
			}
			if !_store_shadow_push_mark(sc) {
				return .Stop
			}
			if n.kind != .Declaration && n.name != nil {
				_store_shadow_push_name(sc, n.name.name)
			}
		}
	case ^js_ast.Arrow_Function_Expr:
		if n != nil {
			if !_store_shadow_push_mark(sc) {
				return .Stop
			}
			_push_dollar_shadow_from_params(sc, n.params)
		}
	case ^js_ast.Block_Stmt:
		if n != nil {
			if !_store_shadow_push_mark(sc) {
				return .Stop
			}
		}
	case ^js_ast.For_Stmt:
		if n != nil {
			if !_store_shadow_push_mark(sc) {
				return .Stop
			}
		}
	case ^js_ast.For_In_Stmt:
		if n != nil {
			if !_store_shadow_push_mark(sc) {
				return .Stop
			}
		}
	case ^js_ast.For_Of_Stmt:
		if n != nil {
			if !_store_shadow_push_mark(sc) {
				return .Stop
			}
		}
	case ^js_ast.Variable_Declarator:
		if n != nil {
			_push_dollar_shadow_from_pattern(sc, n.binding)
		}
	case ^js_ast.Catch_Clause:
		if n != nil {
			if !_store_shadow_push_mark(sc) {
				return .Stop
			}
			if n.param != nil {
				_push_dollar_shadow_from_pattern(sc, n.param.pattern)
			}
		}
	case ^js_ast.Ident_Ref:
		if n == nil || len(n.name) < 2 || n.name[0] != '$' || n.name[1] == '$' {
			return .Continue
		}
		if is_rune_root_ident(n.name) || _is_dollar_shadowed(sc, n.name) {
			return .Continue
		}

		// Determine read/write flags from immediate parent (e.g. `$count = 1`, `$count++`).
		flags := syntax.Reference_Flags{.Read}
		if parent, ok := js_ast.walk_ctx_parent(wctx); ok {
			#partial switch p in parent {
			case ^js_ast.Assignment_Expr:
				if p != nil {
					if lhs, is_id := p.left.(^js_ast.Ident_Ref); is_id && lhs == n {
						flags = {.Write} if p.op == .Assign else {.Read, .Write}
					}
				}
			case ^js_ast.Update_Expr:
				if p != nil {
					if arg, is_id := p.argument.(^js_ast.Ident_Ref); is_id && arg == n {
						flags = {.Read, .Write}
					}
				}
			}
		}

		_record_store_sub_ref(sc.st, sc.ctx, n.name[1:], n.span, n.id, flags, sc.in_template)
	}
	if sc.st.oom_hit {
		return .Stop
	}
	return .Continue
}

@(private = "file")
_store_scan_leave :: proc(wctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) {
	sc := (^_Store_Scan_Ctx)(wctx.user_data)
	if sc == nil || sc.st.oom_hit {
		return
	}
	#partial switch _ in node {
	case ^js_ast.Function_Node,
	     ^js_ast.Class_Node,
	     ^js_ast.Arrow_Function_Expr,
	     ^js_ast.Catch_Clause,
	     ^js_ast.Block_Stmt,
	     ^js_ast.For_Stmt,
	     ^js_ast.For_In_Stmt,
	     ^js_ast.For_Of_Stmt:
		if len(sc.shadow_marks) > 0 {
			mark := pop(&sc.shadow_marks)
			if mark <= len(sc.shadow_names) {
				resize(&sc.shadow_names, mark)
			}
		}
	}
}

@(private = "file")
_prepare_store_scan :: proc(
	st: ^_Svelte_Hook_State,
	ctx: ^js_sem.Dialect_Ctx,
	in_template: bool,
) -> ^js_ast.Walk_Ctx {
	st.store_sc.st = st
	st.store_sc.ctx = ctx
	st.store_sc.in_template = in_template
	clear(&st.store_sc.shadow_names)
	clear(&st.store_sc.shadow_marks)
	if !st.store_wctx_ready {
		js_ast.walk_ctx_init(&st.store_wctx, st.alloc, &st.store_sc)
		st.store_wctx_ready = true
	} else {
		clear(&st.store_wctx.inline_ancestors)
		clear(&st.store_wctx.overflow_ancestors)
		st.store_wctx.depth = 0
		st.store_wctx.stopped = false
		st.store_wctx.user_data = &st.store_sc
	}
	return &st.store_wctx
}

@(private = "file")
_scan_store_subs_in_expr :: proc(
	st: ^_Svelte_Hook_State,
	ctx: ^js_sem.Dialect_Ctx,
	expr: js_ast.Expr,
	in_template: bool,
) {
	if expr == nil || st.oom_hit {
		return
	}
	if !_span_has_dollar_or_escape(st.host_text, st.base_offset, js_ast.expr_span(expr)) {
		return
	}
	wctx := _prepare_store_scan(st, ctx, in_template)
	v := js_ast.Visitor{
		enter_node = _store_scan_enter,
		leave_node = _store_scan_leave,
	}
	js_ast.walk_expr(expr, &v, wctx)
}

@(private = "file")
_scan_store_subs_in_stmts :: proc(
	st: ^_Svelte_Hook_State,
	ctx: ^js_sem.Dialect_Ctx,
	stmts: []js_ast.Stmt,
	in_template: bool,
) {
	if len(stmts) == 0 || st.oom_hit {
		return
	}
	// Fast skip for single-statement `{const}` / `{let}` decls with no '$'.
	if len(stmts) == 1 && !_span_has_dollar_or_escape(st.host_text, st.base_offset, js_ast.stmt_span(stmts[0])) {
		return
	}
	wctx := _prepare_store_scan(st, ctx, in_template)
	v := js_ast.Visitor{
		enter_node = _store_scan_enter,
		leave_node = _store_scan_leave,
	}
	for s in stmts {
		if st.oom_hit {
			break
		}
		if !_span_has_dollar_or_escape(st.host_text, st.base_offset, js_ast.stmt_span(s)) {
			continue
		}
		js_ast.walk_stmt(s, &v, wctx)
	}
}

@(private = "file")
_scan_store_subs_in_binding_pattern :: proc(
	st: ^_Svelte_Hook_State,
	ctx: ^js_sem.Dialect_Ctx,
	pat: js_ast.Binding_Pattern,
	in_template: bool,
) {
	if pat == nil || st.oom_hit {
		return
	}
	if !_span_has_dollar_or_escape(st.host_text, st.base_offset, js_ast.pattern_span(pat)) {
		return
	}
	wctx := _prepare_store_scan(st, ctx, in_template)
	v := js_ast.Visitor{
		enter_node = _store_scan_enter,
		leave_node = _store_scan_leave,
	}
	js_ast.walk_binding_pattern(pat, &v, wctx)
}

// =============================================================================
// Internal Scope & Name Utilities
// =============================================================================

@(private = "file", require_results)
_scope_is_in_template :: proc "contextless" (
	sc: ^js_sem.Scoping,
	scope_id: syntax.Scope_Id,
	template_root: syntax.Scope_Id,
) -> bool {
	if syntax.scope_id_is_none(scope_id) || syntax.scope_id_is_none(template_root) {
		return false
	}
	cur := scope_id
	max_steps := int(js_sem.scoping_scope_count(sc))
	steps := 0
	for !syntax.scope_id_is_none(cur) && steps <= max_steps {
		if cur == template_root || .Template_Scope in js_sem.scoping_scope_flags(sc, cur) {
			return true
		}
		cur = js_sem.scoping_scope_parent(sc, cur)
		steps += 1
	}
	return false
}

@(private = "file", require_results)
_member_root_ident :: proc "contextless" (name: string) -> string {
	for i in 0 ..< len(name) {
		if name[i] == '.' {
			return name[:i]
		}
	}
	return name
}

@(private = "file", require_results)
_is_plain_ident_name :: proc "contextless" (name: string) -> bool {
	if len(name) == 0 {
		return false
	}
	b0 := name[0]
	if !(html.is_ascii_alpha(b0) || b0 == '_' || b0 == '$' || b0 >= 0x80) {
		return false
	}
	for i in 1 ..< len(name) {
		b := name[i]
		if !(html.is_ascii_alpha(b) || (b >= '0' && b <= '9') || b == '_' || b == '$' || b >= 0x80) {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_path_has_ts_ext :: proc "contextless" (path: string) -> bool {
	n := len(path)
	if n >= 3 && path[n - 3] == '.' && html.ascii_eq_ignore_case(path[n - 2:], "ts") {
		return true
	}
	if n >= 4 && path[n - 4] == '.' &&
	   (html.ascii_eq_ignore_case(path[n - 3:], "mts") || html.ascii_eq_ignore_case(path[n - 3:], "cts")) {
		return true
	}
	return false
}
