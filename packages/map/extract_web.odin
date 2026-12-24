#+vet explicit-allocators
package mimir_map

import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:complexity"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_parser "mimir_css:parser"
import css_semantic "mimir_css:semantic"
import astro "../astro"
import html "../html"
import json "../json"
import md "../md"
import svelte "../svelte"
import toml "../toml"
import workspace "../workspace"
import xml "../xml"
import yaml "../yaml"

// =============================================================================
// Public Language Indexer Entrypoint for Svelte 5, Astro, CSS, HTML, MD & Data
// =============================================================================

@(require_results)
extract_web_file :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	abs_path: string,
	rel_path: string,
	text: string,
	kind: workspace.File_Kind,
	include_locals: bool,
) -> Extracted_File {
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)

	scratch_alloc := arena.allocator(scratch)

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, abs_path, text, {})
	if sf_err != nil {
		return _make_empty_extracted_file(out_arena, abs_path, rel_path, text, kind, 1)
	}
	_ = source.line_index_ensure(&sf, scratch_alloc)

	st := _js_state_init(out_arena, scratch, &sf, include_locals)

	#partial switch kind {
	case .Svelte:
		_extract_svelte_into(&st, &sf, rel_path)
	case .Astro:
		_extract_astro_into(&st, &sf, rel_path)
	case .CSS:
		_extract_css_into(&st, &sf, "css")
	case .HTML:
		_extract_html_into(&st, &sf)
	case .MD:
		_extract_md_into(&st, &sf)
	case .JSON, .JSONC:
		_extract_json_into(&st, &sf, rel_path)
	case .TOML:
		_extract_toml_into(&st, &sf)
	case .YAML:
		_extract_yaml_into(&st, &sf)
	case .XML:
		_extract_xml_into(&st, &sf)
	}

	return _finalize_extracted_file(&st, abs_path, rel_path, text, kind)
}

// =============================================================================
// Svelte 5 Extraction (Red-Team B7)
// =============================================================================

@(private = "file")
_Svelte_Tpl_Ctx :: struct {
	st:            ^_JS_Extract_State,
	sf:            ^source.Source_File,
	comp_sym_idx:  u32,
	owner_stack:   [dynamic]u32,
	expr_prog_ctx: _JS_Prog_Ctx,
}

@(private = "file")
_merge_top_level_metrics :: proc "contextless" (
	acc: ^complexity.Function_Metrics,
	m: complexity.Function_Metrics,
) {
	if m.cognitive == 0 && m.cyclomatic <= 1 && m.max_nesting == 0 {
		return
	}
	if acc.cyclomatic == 0 {
		acc^ = m
		return
	}
	acc.cognitive += m.cognitive
	if m.cyclomatic > 1 {
		acc.cyclomatic += m.cyclomatic - 1
	}
	if m.max_nesting > acc.max_nesting {
		acc.max_nesting = m.max_nesting
	}
}

@(private = "file")
_merge_svelte_effect_metrics :: proc "contextless" (
	acc: ^complexity.Function_Metrics,
	prog: ^ast.Program,
) {
	if prog == nil {
		return
	}
	for stmt in prog.body {
		es, is_es := stmt.(^ast.Expr_Stmt)
		if !is_es || es == nil {
			continue
		}
		u := complexity.unwrap_expr(es.expression)
		call, is_call := u.(^ast.Call_Expr)
		if !is_call || call == nil || len(call.arguments) == 0 {
			continue
		}
		callee := complexity.unwrap_expr(call.callee)
		is_effect := false
		#partial switch c in callee {
		case ^ast.Ident_Ref:
			if c != nil && c.name == "$effect" {
				is_effect = true
			}
		case ^ast.Static_Member_Expr:
			if c != nil {
				if obj, is_id := complexity.unwrap_expr(c.object).(^ast.Ident_Ref); is_id && obj != nil {
					if obj.name == "$effect" && (c.property.name == "pre" || c.property.name == "root") {
						is_effect = true
					}
				}
			}
		}
		if !is_effect {
			continue
		}
		if arg0, ok := ast.argument_as_expr(call.arguments[0]); ok {
			_merge_top_level_metrics(acc, _callable_expr_metrics(arg0, "", false))
		}
	}
}

@(private = "file")
_extract_svelte_into :: proc(st: ^_JS_Extract_State, sf: ^source.Source_File, rel_path: string) {
	sres := svelte.parse(st.scratch, sf, nil, svelte.SVELTE_OPTIONS_LOOSE)
	if sres.has_errors {
		st.parse_errors += 1
	}

	// Emit synthetic default component symbol (`component:default`).
	comp_name := _file_stem(rel_path)
	sl, sc, el, ec := _span_to_1based(sf, sp.from_bounds(0, u32(len(sf.text))))
	comp_idx := _emit_default_symbol(st, "component", Extracted_Symbol{
		name        = comp_name,
		qualname    = comp_name,
		kind        = .Component,
		visibility  = .Default_Export,
		ns          = .Value,
		export_name = "default",
		has_export  = true,
		is_default  = true,
		parent_idx  = INDEX_NONE,
		start_line  = sl,
		start_col   = sc,
		end_line    = el,
		end_col     = ec,
		byte_start  = 0,
		byte_end    = u32(len(sf.text)),
	})

	if sres.doc == nil {
		return
	}
	doc := sres.doc
	script_metrics: complexity.Function_Metrics

	// 1. `<script module>` (`region = "mod"`, real ES exports!).
	if doc.module_script != nil && doc.module_script.parse.program != nil {
		if doc.module_script.parse.has_errors {
			st.parse_errors += 1
		}
		_merge_top_level_metrics(
			&script_metrics,
			complexity.compute_program_top_level_metrics(doc.module_script.parse.program),
		)
		_js_extract_program_into(st, sf, doc.module_script.parse.program, "mod", false, false, comp_idx)
	}

	// 2. `<script>` instance (`region = "inst"`, `$props()`/`export let` emitted as `.Prop`, NOT ES exports!).
	if doc.instance_script != nil && doc.instance_script.parse.program != nil {
		if doc.instance_script.parse.has_errors {
			st.parse_errors += 1
		}
		_merge_top_level_metrics(
			&script_metrics,
			complexity.compute_program_top_level_metrics(doc.instance_script.parse.program),
		)
		_merge_svelte_effect_metrics(&script_metrics, doc.instance_script.parse.program)
		_js_extract_program_into(st, sf, doc.instance_script.parse.program, "inst", true, false, comp_idx)
	}

	for es in doc.extra_scripts {
		if es != nil && es.parse.program != nil {
			_merge_top_level_metrics(
				&script_metrics,
				complexity.compute_program_top_level_metrics(es.parse.program),
			)
			is_inst := es.script_context == .Instance
			if is_inst {
				_merge_svelte_effect_metrics(&script_metrics, es.parse.program)
			}
			_js_extract_program_into(st, sf, es.parse.program, "inst" if is_inst else "mod", is_inst, false, comp_idx)
		}
	}

	if script_metrics.cognitive > 0 || script_metrics.cyclomatic > 1 {
		st.symbols[comp_idx].cognitive_complexity = script_metrics.cognitive
		st.symbols[comp_idx].cyclomatic_complexity = script_metrics.cyclomatic
		st.symbols[comp_idx].max_nesting = script_metrics.max_nesting
		st.symbols[comp_idx].param_count = script_metrics.param_count
	}

	// 3. Embedded `<style>` via CSS extractor.
	if doc.style != nil && doc.style.parse.sheet != nil {
		_extract_css_sheet_into(st, sf, doc.style.parse.sheet, "style")
	}
	for st_blk in doc.extra_styles {
		if st_blk != nil && st_blk.parse.sheet != nil {
			_extract_css_sheet_into(st, sf, st_blk.parse.sheet, "style")
		}
	}

	// 4. Template traversal: `{#snippet}`, `<Comp />`, `<ns.Comp />`, and embedded JS expressions!
	scratch_alloc := arena.allocator(st.scratch)
	tctx := _Svelte_Tpl_Ctx{
		st           = st,
		sf           = sf,
		comp_sym_idx = comp_idx,
		owner_stack  = make([dynamic]u32, 0, 8, scratch_alloc),
		expr_prog_ctx = _JS_Prog_Ctx{
			st              = st,
			region          = "tpl",
			module_sym_idx  = comp_idx,
			enclosing_stack = make([dynamic]u32, 0, 8, scratch_alloc),
			handled_idents  = make(map[rawptr]struct{}, 32, scratch_alloc),
		},
	}
	_, _ = append(&tctx.owner_stack, comp_idx)
	_, _ = append(&tctx.expr_prog_ctx.enclosing_stack, comp_idx)

	v := svelte.Visitor{
		user_data = &tctx,
		enter     = _svelte_tpl_enter,
		leave     = _svelte_tpl_leave,
	}
	svelte.walk_document(doc, &v)
}

@(private = "file")
_svelte_tpl_enter :: proc(v: ^svelte.Visitor, node: svelte.Node, depth: u32) -> svelte.Walk_Action {
	_ = depth
	tctx := (^_Svelte_Tpl_Ctx)(v.user_data)
	cur_owner := tctx.owner_stack[len(tctx.owner_stack) - 1]
	tctx.expr_prog_ctx.enclosing_stack[len(tctx.expr_prog_ctx.enclosing_stack) - 1] = cur_owner

	#partial switch n in node {
	case ^svelte.Snippet_Block:
		if n != nil && len(n.name) > 0 {
			sl, sc, el, ec := _span_to_1based(tctx.sf, n.span)
			sig := _normalize_compact_text(tctx.st.scratch, tctx.sf, n.name_span, MAX_SIGNATURE_BYTES)
			s_idx := _emit_symbol(tctx.st, "tpl", "snippet", "", n.name, n.name, Extracted_Symbol{
				name       = n.name,
				qualname   = n.name,
				kind       = .Snippet,
				visibility = .Internal,
				ns         = .Value,
				parent_idx = tctx.comp_sym_idx,
				start_line = sl,
				start_col  = sc,
				end_line   = el,
				end_col    = ec,
				byte_start = n.span.start,
				byte_end   = n.span.end,
				signature  = sig,
			})
			tctx.st.syms_by_name[n.name] = s_idx
			_, _ = append(&tctx.owner_stack, s_idx)
		}

	case ^svelte.Component:
		if n != nil {
			sl, sc, _, _ := _span_to_1based(tctx.sf, n.open_name_span if sp.is_valid(n.open_name_span) else n.span)
			if n.is_member_expr && len(n.name_parts) >= 2 {
				_emit_component_member_ref(tctx.st, cur_owner, n.name_parts[0], n.name_parts[1], sl, sc)
			} else if len(n.name) > 0 {
				_emit_component_tag_ref(tctx.st, cur_owner, n.name, sl, sc)
			}
			_walk_svelte_attrs(tctx, n.attrs)
		}

	case ^svelte.Element:
		if n != nil {
			_walk_svelte_attrs(tctx, n.attrs)
		}

	case ^svelte.Svelte_Element:
		if n != nil {
			_walk_svelte_attrs(tctx, n.attrs)
			_walk_expr_refs(&tctx.expr_prog_ctx, n.tag_expr)
		}

	case ^svelte.Slot_Element:
		if n != nil {
			_walk_svelte_attrs(tctx, n.attrs)
		}

	case ^svelte.Expression_Tag:
		if n != nil {
			_walk_expr_refs(&tctx.expr_prog_ctx, n.expr)
		}

	case ^svelte.Html_Tag:
		if n != nil {
			_walk_expr_refs(&tctx.expr_prog_ctx, n.expr)
		}

	case ^svelte.Render_Tag:
		if n != nil {
			_walk_expr_refs(&tctx.expr_prog_ctx, n.expr)
		}

	case ^svelte.Attach_Tag:
		if n != nil {
			_walk_expr_refs(&tctx.expr_prog_ctx, n.expr)
		}

	case ^svelte.If_Block:
		if n != nil {
			_walk_expr_refs(&tctx.expr_prog_ctx, n.test)
		}

	case ^svelte.Each_Block:
		if n != nil {
			_walk_expr_refs(&tctx.expr_prog_ctx, n.expr)
			_walk_expr_refs(&tctx.expr_prog_ctx, n.key_expr)
		}

	case ^svelte.Await_Block:
		if n != nil {
			_walk_expr_refs(&tctx.expr_prog_ctx, n.expr)
		}

	case ^svelte.Key_Block:
		if n != nil {
			_walk_expr_refs(&tctx.expr_prog_ctx, n.expr)
		}
	}

	return .Continue
}

@(private = "file")
_svelte_tpl_leave :: proc(v: ^svelte.Visitor, node: svelte.Node, depth: u32) {
	_ = depth
	tctx := (^_Svelte_Tpl_Ctx)(v.user_data)
	if sn, ok := node.(^svelte.Snippet_Block); ok && sn != nil && len(sn.name) > 0 {
		if len(tctx.owner_stack) > 1 {
			_ = pop(&tctx.owner_stack)
		}
	}
}

@(private = "file")
_walk_svelte_attrs :: proc(tctx: ^_Svelte_Tpl_Ctx, attrs: []svelte.Attr_Item) {
	for item in attrs {
		switch a in item {
		case ^svelte.Attribute:
			if a != nil {
				for part in a.parts {
					if et, ok := part.(^svelte.Expression_Tag); ok && et != nil {
						_walk_expr_refs(&tctx.expr_prog_ctx, et.expr)
					}
				}
			}
		case ^svelte.Directive:
			if a != nil {
				_walk_expr_refs(&tctx.expr_prog_ctx, a.expr)
				for part in a.parts {
					if et, ok := part.(^svelte.Expression_Tag); ok && et != nil {
						_walk_expr_refs(&tctx.expr_prog_ctx, et.expr)
					}
				}
			}
		case ^svelte.Spread_Attr:
			if a != nil {
				_walk_expr_refs(&tctx.expr_prog_ctx, a.expr)
			}
		case ^svelte.Attach_Tag:
		}
	}
}

// =============================================================================
// Astro Extraction (Red-Team B7)
// =============================================================================

@(private = "file")
_extract_astro_into :: proc(st: ^_JS_Extract_State, sf: ^source.Source_File, rel_path: string) {
	ares := astro.parse(st.scratch, sf, nil, astro.ASTRO_OPTIONS_LOOSE)
	if ares.has_errors {
		st.parse_errors += 1
	}

	comp_name := _file_stem(rel_path)
	sl, sc, el, ec := _span_to_1based(sf, sp.from_bounds(0, u32(len(sf.text))))
	comp_idx := _emit_default_symbol(st, "component", Extracted_Symbol{
		name        = comp_name,
		qualname    = comp_name,
		kind        = .Component,
		visibility  = .Default_Export,
		ns          = .Value,
		export_name = "default",
		has_export  = true,
		is_default  = true,
		parent_idx  = INDEX_NONE,
		start_line  = sl,
		start_col   = sc,
		end_line    = el,
		end_col     = ec,
		byte_start  = 0,
		byte_end    = u32(len(sf.text)),
	})

	if ares.doc == nil {
		return
	}
	doc := ares.doc

	// 1. Frontmatter TypeScript (`region = "fm"`, `export interface/type Props` as `'type'` export!).
	if doc.frontmatter != nil && doc.frontmatter.program != nil {
		fm_metrics := complexity.compute_program_top_level_metrics(doc.frontmatter.program)
		if fm_metrics.cognitive > 0 || fm_metrics.cyclomatic > 1 {
			st.symbols[comp_idx].cognitive_complexity = fm_metrics.cognitive
			st.symbols[comp_idx].cyclomatic_complexity = fm_metrics.cyclomatic
			st.symbols[comp_idx].max_nesting = fm_metrics.max_nesting
			st.symbols[comp_idx].param_count = fm_metrics.param_count
		}
		_js_extract_program_into(st, sf, doc.frontmatter.program, "fm", false, true, comp_idx)
	}

	// 2. `<script>` blocks (`<script src>` edges + inline script bodies).
	for s in doc.scripts {
		if s == nil {
			continue
		}
		if len(s.src_static) > 0 {
			ssl, ssc, _, _ := _span_to_1based(sf, s.open_span)
			_, _ = append(&st.edges, Extracted_Edge{
				kind      = .Script_Src,
				specifier = s.src_static,
				line      = ssl,
				col       = ssc,
			})
		}
		if s.program != nil {
			_js_extract_program_into(st, sf, s.program, "script", false, false, comp_idx)
		}
	}

	// 3. Embedded `<style>` blocks via CSS extractor.
	for sb in doc.styles {
		if sb != nil && sb.stylesheet != nil {
			_extract_css_sheet_into(st, sf, sb.stylesheet, "style")
		}
	}

	// 4. Walk Astro template for `<Comp />`, `<ns.Comp />`, and `{expr}`!
	scratch_alloc := arena.allocator(st.scratch)
	expr_ctx := _JS_Prog_Ctx{
		st              = st,
		region          = "tpl",
		module_sym_idx  = comp_idx,
		enclosing_stack = make([dynamic]u32, 0, 8, scratch_alloc),
		handled_idents  = make(map[rawptr]struct{}, 32, scratch_alloc),
	}
	_, _ = append(&expr_ctx.enclosing_stack, comp_idx)
	_walk_astro_node_refs(st, sf, &expr_ctx, comp_idx, doc, 0)
}

@(private = "file")
_walk_astro_node_refs :: proc(
	st: ^_JS_Extract_State,
	sf: ^source.Source_File,
	expr_ctx: ^_JS_Prog_Ctx,
	owner_idx: u32,
	node: astro.Node,
	depth: u32,
) {
	if node == nil || depth > astro.MAX_HARD_DEPTH {
		return
	}
	#partial switch n in node {
	case ^astro.Document:
		if n != nil {
			for child in n.children {
				_walk_astro_node_refs(st, sf, expr_ctx, owner_idx, child, depth + 1)
			}
		}
	case ^astro.Component:
		if n != nil {
			sl, sc, _, _ := _span_to_1based(sf, n.name_span if sp.is_valid(n.name_span) else n.span)
			if n.is_member_expr {
				if root, member, ok := _split_first_dot(n.name); ok {
					_emit_component_member_ref(st, owner_idx, root, member, sl, sc)
				}
			} else if len(n.name) > 0 {
				_emit_component_tag_ref(st, owner_idx, n.name, sl, sc)
			}
			_walk_astro_attrs_refs(expr_ctx, n.attrs)
			for child in n.children {
				_walk_astro_node_refs(st, sf, expr_ctx, owner_idx, child, depth + 1)
			}
		}
	case ^astro.Element:
		if n != nil {
			_walk_astro_attrs_refs(expr_ctx, n.attrs)
			for child in n.children {
				_walk_astro_node_refs(st, sf, expr_ctx, owner_idx, child, depth + 1)
			}
		}
	case ^astro.Fragment:
		if n != nil {
			for child in n.children {
				_walk_astro_node_refs(st, sf, expr_ctx, owner_idx, child, depth + 1)
			}
		}
	case ^astro.Slot:
		if n != nil {
			_walk_astro_attrs_refs(expr_ctx, n.attrs)
			for child in n.children {
				_walk_astro_node_refs(st, sf, expr_ctx, owner_idx, child, depth + 1)
			}
		}
	case ^astro.Script_Block:
		if n != nil {
			_walk_astro_attrs_refs(expr_ctx, n.attrs)
		}
	case ^astro.Style_Block:
		if n != nil {
			_walk_astro_attrs_refs(expr_ctx, n.attrs)
		}
	case ^astro.Expression:
		if n != nil {
			for child in n.implicit_children {
				_walk_astro_node_refs(st, sf, expr_ctx, owner_idx, child, depth + 1)
			}
			if n.expr != nil {
				_walk_expr_refs(expr_ctx, n.expr)
				_walk_astro_host_exprs_in_js(st, sf, expr_ctx, owner_idx, n.expr, depth + 1)
			}
		}
	}
}

@(private = "file")
_walk_astro_attrs_refs :: proc(expr_ctx: ^_JS_Prog_Ctx, attrs: []astro.Attr_Item) {
	for item in attrs {
		switch a in item {
		case ^astro.Attribute:
			if a != nil && a.expr != nil {
				_walk_expr_refs(expr_ctx, a.expr)
			}
		case ^astro.Directive:
			if a != nil && a.expr != nil {
				_walk_expr_refs(expr_ctx, a.expr)
			}
		case ^astro.Spread_Attribute:
			if a != nil && a.expr != nil {
				_walk_expr_refs(expr_ctx, a.expr)
			}
		case ^astro.Shorthand_Attribute:
			if a != nil && a.expr != nil {
				_walk_expr_refs(expr_ctx, a.expr)
			}
		case ^astro.Tag_Comment:
		}
	}
}

@(private = "file")
_walk_astro_host_exprs_in_js :: proc(
	st: ^_JS_Extract_State,
	sf: ^source.Source_File,
	expr_ctx: ^_JS_Prog_Ctx,
	owner_idx: u32,
	expr: ast.Expr,
	depth: u32,
) {
	if expr == nil || depth > astro.MAX_HARD_DEPTH {
		return
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, arena.allocator(st.scratch), nil)
	defer ast.walk_ctx_destroy(&wctx)

	Host_Walk_Data :: struct {
		st:        ^_JS_Extract_State,
		sf:        ^source.Source_File,
		expr_ctx:  ^_JS_Prog_Ctx,
		owner_idx: u32,
		depth:     u32,
	}
	hdata := Host_Walk_Data{
		st        = st,
		sf        = sf,
		expr_ctx  = expr_ctx,
		owner_idx = owner_idx,
		depth     = depth,
	}
	wctx.user_data = &hdata

	v := ast.Visitor{
		kind_filter = ast.Ast_Kind_Set{.Host_Expr},
		enter_node = proc(wc: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			hd := (^Host_Walk_Data)(wc.user_data)
			if he, ok := node.(^ast.Host_Expr); ok && he != nil {
				if child, c_ok := astro.host_expr_to_node(he); c_ok {
					_walk_astro_node_refs(hd.st, hd.sf, hd.expr_ctx, hd.owner_idx, child, hd.depth + 1)
				}
			}
			return .Continue
		},
	}
	ast.walk_expr(expr, &v, &wctx)
}

@(private = "file")
_emit_component_tag_ref :: proc(
	st: ^_JS_Extract_State,
	owner_idx: u32,
	comp_name: string,
	line, col: u32,
) {
	if imp, is_imp := st.imports_by_name[comp_name]; is_imp {
		_, _ = append(&st.refs, Extracted_Ref{
			src_sym_idx       = owner_idx,
			local_dst_sym_idx = INDEX_NONE,
			import_edge_idx   = imp.edge_idx,
			target_name       = imp.imported_name,
			target_ns         = .Value,
			kind              = .Component_Tag,
			confidence        = .Exact,
			line              = line,
			col               = col,
		})
		return
	}
	if sym_idx, is_local := st.syms_by_name[comp_name]; is_local {
		_, _ = append(&st.refs, Extracted_Ref{
			src_sym_idx       = owner_idx,
			local_dst_sym_idx = sym_idx,
			import_edge_idx   = INDEX_NONE,
			target_name       = st.symbols[sym_idx].name,
			target_ns         = .Value,
			kind              = .Component_Tag,
			confidence        = .Exact,
			line              = line,
			col               = col,
		})
	}
}

@(private = "file")
_emit_component_member_ref :: proc(
	st: ^_JS_Extract_State,
	owner_idx: u32,
	root_name: string,
	member_name: string,
	line, col: u32,
) {
	if imp, is_imp := st.imports_by_name[root_name]; is_imp && imp.is_namespace {
		_, _ = append(&st.refs, Extracted_Ref{
			src_sym_idx       = owner_idx,
			local_dst_sym_idx = INDEX_NONE,
			import_edge_idx   = imp.edge_idx,
			target_name       = member_name,
			target_ns         = .Value,
			kind              = .Component_Tag,
			confidence        = .Exact,
			line              = line,
			col               = col,
		})
	}
}

@(private = "file", require_results)
_split_first_dot :: proc "contextless" (s: string) -> (string, string, bool) {
	for i in 0 ..< len(s) {
		if s[i] == '.' && i > 0 && i + 1 < len(s) {
			rest := s[i + 1:]
			for j in 0 ..< len(rest) {
				if rest[j] == '.' {
					return s[:i], rest[:j], true
				}
			}
			return s[:i], rest, true
		}
	}
	return "", "", false
}

// =============================================================================
// CSS Extraction (`@import`, `--custom-props`, `var(--x)`, `@keyframes`, `@layer`, selectors)
// =============================================================================

@(private = "file")
_extract_css_into :: proc(st: ^_JS_Extract_State, sf: ^source.Source_File, region: string) {
	cres := css_parser.parse(st.scratch, sf, nil, {})
	if cres.has_errors {
		st.parse_errors += 1
	}
	if cres.sheet != nil {
		_extract_css_sheet_into(st, sf, cres.sheet, region)
	}
}

@(private = "file")
_extract_css_sheet_into :: proc(
	st: ^_JS_Extract_State,
	sf: ^source.Source_File,
	sheet: ^css_ast.Stylesheet,
	region: string,
) {
	if sheet == nil {
		return
	}

	// Emit synthetic module symbol for standalone CSS files so CSS refs have an owner.
	owner_idx := u32(0)
	if len(st.symbols) == 0 {
		sl, sc, el, ec := _span_to_1based(sf, sheet.span)
		owner_idx = _emit_symbol(st, region, "module", "", "<stylesheet>", "<stylesheet>", Extracted_Symbol{
			name       = "<stylesheet>",
			qualname   = "<stylesheet>",
			kind       = .Module,
			visibility = .Internal,
			ns         = .Value,
			parent_idx = INDEX_NONE,
			start_line = sl,
			start_col  = sc,
			end_line   = el,
			end_col    = ec,
			byte_start = sheet.span.start,
			byte_end   = sheet.span.end,
		})
	}

	// 1. Walk stylesheet and all nested block at-rules (`@layer`, `@media`, `@container`,
	//    `@supports`, `@scope`, `@starting-style`, nested rules, etc.) for `@import` edges
	//    and AST-verified `.class` / `#id` selectors (deduplicated once per stylesheet at first occurrence).
	seen_selectors := make(map[string]struct{}, 16, arena.allocator(st.scratch))
	_walk_css_block_items(st, sf, sheet.items, region, &seen_selectors, 0)

	// 2. Semantic analysis for `--custom-props`, `var(--x)`, `@keyframes`, `@layer`.
	sres := css_semantic.analyze(st.scratch, sheet, sf, nil, {})
	if sres.sem == nil {
		return
	}
	sem := sres.sem
	scratch_alloc := arena.allocator(st.scratch)
	prop_sym_by_name := make(map[string]u32, len(sem.custom_props) + 4, scratch_alloc)

	for i in 0 ..< len(sem.custom_props) {
		atom := sem.custom_props.atom[i]
		name := css_semantic.atom_str(sem, atom)
		if len(name) == 0 {
			continue
		}
		pspan := sp.Span{
			start = sem.custom_props.span.start[i],
			end   = sem.custom_props.span.end[i],
		}
		sl, sc, el, ec := _span_to_1based(sf, pspan)
		sig := _normalize_compact_text(st.scratch, sf, pspan, MAX_SIGNATURE_BYTES)
		idx := _emit_symbol(st, region, "cssvar", "", name, name, Extracted_Symbol{
			name        = name,
			qualname    = name,
			kind        = .Css_Var,
			visibility  = .Exported,
			ns          = .Value,
			export_name = name,
			has_export  = true,
			parent_idx  = INDEX_NONE,
			start_line  = sl,
			start_col   = sc,
			end_line    = el,
			end_col     = ec,
			byte_start  = pspan.start,
			byte_end    = pspan.end,
			signature   = sig,
		})
		if _, exists := prop_sym_by_name[name]; !exists {
			prop_sym_by_name[name] = idx
		}
	}

	for i in 0 ..< len(sem.var_refs) {
		atom := sem.var_refs.atom[i]
		name := css_semantic.atom_str(sem, atom)
		if len(name) == 0 {
			continue
		}
		vspan := sp.Span{
			start = sem.var_refs.span.start[i],
			end   = sem.var_refs.span.end[i],
		}
		sl, sc, _, _ := _span_to_1based(sf, vspan)
		if local_idx, found := prop_sym_by_name[name]; found {
			_, _ = append(&st.refs, Extracted_Ref{
				src_sym_idx       = owner_idx,
				local_dst_sym_idx = local_idx,
				import_edge_idx   = INDEX_NONE,
				target_name       = name,
				target_ns         = .Value,
				kind              = .Css_Var_Ref,
				confidence        = .Exact,
				line              = sl,
				col               = sc,
			})
		} else {
			_, _ = append(&st.refs, Extracted_Ref{
				src_sym_idx       = owner_idx,
				local_dst_sym_idx = INDEX_NONE,
				import_edge_idx   = INDEX_NONE,
				target_name       = name,
				target_ns         = .Value,
				kind              = .Css_Var_Ref,
				confidence        = .Heuristic,
				line              = sl,
				col               = sc,
			})
		}
	}

	for &kf in sem.keyframes {
		if len(kf.name) == 0 {
			continue
		}
		sl, sc, el, ec := _span_to_1based(sf, kf.span)
		_ = _emit_symbol(st, region, "keyframe", "", kf.name, kf.name, Extracted_Symbol{
			name       = kf.name,
			qualname   = kf.name,
			kind       = .Keyframe,
			visibility = .Internal,
			ns         = .Value,
			parent_idx = INDEX_NONE,
			start_line = sl,
			start_col  = sc,
			end_line   = el,
			end_col    = ec,
			byte_start = kf.span.start,
			byte_end   = kf.span.end,
		})
	}

	for &lay in sem.layers {
		if lay.is_anonymous || len(lay.full_name) == 0 {
			continue
		}
		sl, sc, el, ec := _span_to_1based(sf, lay.span)
		_ = _emit_symbol(st, region, "layer", "", lay.full_name, lay.full_name, Extracted_Symbol{
			name       = lay.full_name,
			qualname   = lay.full_name,
			kind       = .Layer,
			visibility = .Internal,
			ns         = .Value,
			parent_idx = INDEX_NONE,
			start_line = sl,
			start_col  = sc,
			end_line   = el,
			end_col    = ec,
			byte_start = lay.span.start,
			byte_end   = lay.span.end,
		})
	}
}

@(private = "file")
_walk_css_block_items :: proc(
	st: ^_JS_Extract_State,
	sf: ^source.Source_File,
	items: []css_ast.Block_Item,
	region: string,
	seen_selectors: ^map[string]struct{},
	depth: int,
) {
	if depth > css_ast.MAX_WALK_DEPTH {
		return
	}
	for item in items {
		#partial switch it in item {
		case ^css_ast.Import_Rule:
			if it != nil && len(it.url) > 0 {
				sl, sc, _, _ := _span_to_1based(sf, it.url_span if sp.is_valid(it.url_span) else it.span)
				_, _ = append(&st.edges, Extracted_Edge{
					kind      = .Css_Import,
					specifier = it.url,
					line      = sl,
					col       = sc,
				})
			}
		case ^css_ast.Style_Rule:
			if it != nil {
				_extract_css_rule_selectors(st, sf, it, region, seen_selectors)
				if len(it.items) > 0 {
					_walk_css_block_items(st, sf, it.items, region, seen_selectors, depth + 1)
				}
			}
		case ^css_ast.Layer_Block_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_block_items(st, sf, it.items, region, seen_selectors, depth + 1)
			}
		case ^css_ast.Media_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_block_items(st, sf, it.items, region, seen_selectors, depth + 1)
			}
		case ^css_ast.Supports_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_block_items(st, sf, it.items, region, seen_selectors, depth + 1)
			}
		case ^css_ast.Container_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_block_items(st, sf, it.items, region, seen_selectors, depth + 1)
			}
		case ^css_ast.Scope_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_block_items(st, sf, it.items, region, seen_selectors, depth + 1)
			}
		case ^css_ast.Starting_Style_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_block_items(st, sf, it.items, region, seen_selectors, depth + 1)
			}
		case ^css_ast.Document_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_block_items(st, sf, it.items, region, seen_selectors, depth + 1)
			}
		case ^css_ast.Tailwind_At_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_block_items(st, sf, it.items, region, seen_selectors, depth + 1)
			}
		case ^css_ast.Unknown_At_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_block_items(st, sf, it.items, region, seen_selectors, depth + 1)
			}
		case ^css_ast.Page_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_block_items(st, sf, it.items, region, seen_selectors, depth + 1)
			}
		case ^css_ast.Function_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_block_items(st, sf, it.items, region, seen_selectors, depth + 1)
			}
		}
	}
}

@(private = "file")
_extract_css_rule_selectors :: proc(
	st: ^_JS_Extract_State,
	sf: ^source.Source_File,
	rule: ^css_ast.Style_Rule,
	region: string,
	seen: ^map[string]struct{},
) {
	if rule == nil || len(rule.selectors) == 0 {
		return
	}
	sl, sc, el, ec := _span_to_1based(sf, rule.span)
	_extract_css_complex_selectors(st, rule.selectors, rule.span, sl, sc, el, ec, region, seen, 0)
}

@(private = "file")
_extract_css_complex_selectors :: proc(
	st: ^_JS_Extract_State,
	selectors: []css_ast.Complex_Selector,
	rule_span: sp.Span,
	sl, sc, el, ec: u32,
	region: string,
	seen: ^map[string]struct{},
	depth: int,
) {
	if depth > 64 {
		return
	}
	for &complex in selectors {
		for &comp in complex.compounds {
			for sub in comp.sub_selectors {
				#partial switch s in sub {
				case ^css_ast.Class_Selector:
					if s != nil && len(s.name) > 0 {
						if sel, err := arena.alloc_concat(st.scratch, ".", s.name); err == nil {
							if sel not_in seen^ {
								seen^[sel] = {}
								_ = _emit_symbol(st, region, "selector", "", sel, sel, Extracted_Symbol{
									name       = sel,
									qualname   = sel,
									kind       = .Selector,
									visibility = .Internal,
									ns         = .Value,
									parent_idx = INDEX_NONE,
									start_line = sl,
									start_col  = sc,
									end_line   = el,
									end_col    = ec,
									byte_start = rule_span.start,
									byte_end   = rule_span.end,
								})
							}
						}
					}
				case ^css_ast.Id_Selector:
					if s != nil && len(s.name) > 0 {
						if sel, err := arena.alloc_concat(st.scratch, "#", s.name); err == nil {
							if sel not_in seen^ {
								seen^[sel] = {}
								_ = _emit_symbol(st, region, "selector", "", sel, sel, Extracted_Symbol{
									name       = sel,
									qualname   = sel,
									kind       = .Selector,
									visibility = .Internal,
									ns         = .Value,
									parent_idx = INDEX_NONE,
									start_line = sl,
									start_col  = sc,
									end_line   = el,
									end_col    = ec,
									byte_start = rule_span.start,
									byte_end   = rule_span.end,
								})
							}
						}
					}
				case ^css_ast.Pseudo_Class_Selector:
					if s != nil {
						if s.arg.form == .Selector_List {
							_extract_css_complex_selectors(st, s.arg.data.selectors, rule_span, sl, sc, el, ec, region, seen, depth + 1)
						} else if s.arg.form == .Nth && s.arg.data.nth != nil {
							_extract_css_complex_selectors(st, s.arg.data.nth.of_selectors, rule_span, sl, sc, el, ec, region, seen, depth + 1)
						}
					}
				case ^css_ast.Pseudo_Element_Selector:
					if s != nil && s.arg.form == .Selector_List {
						_extract_css_complex_selectors(st, s.arg.data.selectors, rule_span, sl, sc, el, ec, region, seen, depth + 1)
					}
				}
			}
		}
	}
}

// =============================================================================
// HTML Extraction (`id`, `<script src>`, `<link href>`)
// =============================================================================

@(private = "file")
_extract_html_into :: proc(st: ^_JS_Extract_State, sf: ^source.Source_File) {
	hres := html.parse(st.scratch, sf, nil, html.HTML_OPTIONS_DEFAULT)
	if hres.has_errors {
		st.parse_errors += 1
	}
	if hres.doc == nil {
		return
	}
	_walk_html_nodes(st, sf, hres.doc.children, 0)
}

@(private = "file")
_walk_html_nodes :: proc(st: ^_JS_Extract_State, sf: ^source.Source_File, nodes: []html.Node, depth: u32) {
	if depth > html.MAX_HARD_DEPTH {
		return
	}
	for node in nodes {
		elem, ok := node.(^html.Element)
		if !ok || elem == nil {
			continue
		}
		sl, sc, el, ec := _span_to_1based(sf, elem.span)
		for &attr in elem.attrs {
			if !attr.has_value || len(attr.value) == 0 {
				continue
			}
			if attr.lower_name == "id" {
				_ = _emit_symbol(st, "html", "element_id", "", attr.value, attr.value, Extracted_Symbol{
					name       = attr.value,
					qualname   = attr.value,
					kind       = .Element_Id,
					visibility = .Exported,
					ns         = .Value,
					export_name = attr.value,
					has_export = true,
					parent_idx = INDEX_NONE,
					start_line = sl,
					start_col  = sc,
					end_line   = el,
					end_col    = ec,
					byte_start = elem.span.start,
					byte_end   = elem.span.end,
				})
			} else if elem.lower_tag_name == "script" && attr.lower_name == "src" {
				asl, asc, _, _ := _span_to_1based(sf, attr.span)
				_, _ = append(&st.edges, Extracted_Edge{
					kind      = .Script_Src,
					specifier = attr.value,
					line      = asl,
					col       = asc,
				})
			} else if elem.lower_tag_name == "link" && attr.lower_name == "href" {
				asl, asc, _, _ := _span_to_1based(sf, attr.span)
				_, _ = append(&st.edges, Extracted_Edge{
					kind      = .Link_Href,
					specifier = attr.value,
					line      = asl,
					col       = asc,
				})
			}
		}
		_walk_html_nodes(st, sf, elem.children, depth + 1)
	}
}

// =============================================================================
// Markdown Extraction (Heading Hierarchy & Links)
// =============================================================================

@(private = "file")
_Md_Heading_Entry :: struct {
	level:   u8,
	sym_idx: u32,
	title:   string,
}

@(private = "file")
_extract_md_into :: proc(st: ^_JS_Extract_State, sf: ^source.Source_File) {
	mres := md.parse(st.scratch, sf, nil, md.MD_OPTIONS_DOCS)
	if mres.has_errors {
		st.parse_errors += 1
	}
	if mres.doc == nil {
		return
	}
	stack := make([dynamic]_Md_Heading_Entry, 0, 8, arena.allocator(st.scratch))
	_walk_md_blocks(st, sf, mres.doc.blocks, &stack, 0)
}

@(private = "file")
_walk_md_blocks :: proc(
	st: ^_JS_Extract_State,
	sf: ^source.Source_File,
	blocks: []md.Block_Node,
	h_stack: ^[dynamic]_Md_Heading_Entry,
	depth: u32,
) {
	if depth > md.MAX_HARD_DEPTH {
		return
	}
	for blk in blocks {
		#partial switch b in blk {
		case ^md.Heading:
			if b == nil {
				continue
			}
			title := _md_inlines_plain_text(st.scratch, b.inlines)
			if len(title) == 0 {
				title = _normalize_compact_text(st.scratch, sf, b.content_span, MAX_SIGNATURE_BYTES)
			}
			if len(title) > 0 {
				for len(h_stack^) > 0 && h_stack^[len(h_stack^) - 1].level >= b.level {
					_ = pop(h_stack)
				}
				parent_idx := INDEX_NONE
				parent_chain := ""
				if len(h_stack^) > 0 {
					parent_idx = h_stack^[len(h_stack^) - 1].sym_idx
					parent_chain = h_stack^[len(h_stack^) - 1].title
				}
				qual := title
				if len(parent_chain) > 0 {
					if q, qerr := arena.alloc_concat(st.scratch, parent_chain, " > ", title); qerr == nil {
						qual = q
					}
				}
				sl, sc, el, ec := _span_to_1based(sf, b.span)
				sym_idx := _emit_symbol(st, "md", "heading", parent_chain, title, qual, Extracted_Symbol{
					name       = title,
					qualname   = qual,
					kind       = .Heading,
					visibility = .Exported,
					ns         = .Value,
					export_name = title,
					has_export = true,
					parent_idx = parent_idx,
					start_line = sl,
					start_col  = sc,
					end_line   = el,
					end_col    = ec,
					byte_start = b.span.start,
					byte_end   = b.span.end,
				})
				_, _ = append(h_stack, _Md_Heading_Entry{level = b.level, sym_idx = sym_idx, title = title})
			}
			_walk_md_inlines(st, sf, b.inlines)

		case ^md.Paragraph:
			if b != nil {
				_walk_md_inlines(st, sf, b.inlines)
			}
		case ^md.Block_Quote:
			if b != nil {
				_walk_md_blocks(st, sf, b.blocks, h_stack, depth + 1)
			}
		case ^md.List:
			if b != nil {
				for item in b.items {
					if item != nil {
						_walk_md_blocks(st, sf, item.blocks, h_stack, depth + 1)
					}
				}
			}
		case ^md.Table:
			if b != nil {
				for row in b.rows {
					if row != nil {
						for cell in row.cells {
							if cell != nil {
								_walk_md_inlines(st, sf, cell.inlines)
							}
						}
					}
				}
			}
		}
	}
}

@(private = "file")
_walk_md_inlines :: proc(st: ^_JS_Extract_State, sf: ^source.Source_File, inlines: []md.Inline_Node) {
	for inl in inlines {
		#partial switch n in inl {
		case ^md.Link:
			if n != nil {
				if len(n.dest) > 0 {
					sl, sc, _, _ := _span_to_1based(sf, n.dest_span if sp.is_valid(n.dest_span) else n.span)
					_, _ = append(&st.edges, Extracted_Edge{
						kind      = .Md_Link,
						specifier = n.dest,
						line      = sl,
						col       = sc,
					})
				}
				_walk_md_inlines(st, sf, n.children)
			}
		case ^md.Emphasis:
			if n != nil {
				_walk_md_inlines(st, sf, n.children)
			}
		case ^md.Strong:
			if n != nil {
				_walk_md_inlines(st, sf, n.children)
			}
		case ^md.Strikethrough:
			if n != nil {
				_walk_md_inlines(st, sf, n.children)
			}
		}
	}
}

@(private = "file", require_results)
_md_inlines_plain_text :: proc(a: ^arena.Arena, inlines: []md.Inline_Node) -> string {
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, 64, arena.allocator(a))
	_collect_md_text(&b, inlines)
	return strings.trim_space(strings.to_string(b))
}

@(private = "file")
_collect_md_text :: proc(b: ^strings.Builder, inlines: []md.Inline_Node) {
	for inl in inlines {
		#partial switch n in inl {
		case ^md.Text:
			if n != nil {
				_ = strings.write_string(b, n.text)
			}
		case ^md.Code_Span:
			if n != nil {
				_ = strings.write_string(b, n.code)
			}
		case ^md.Emphasis:
			if n != nil {
				_collect_md_text(b, n.children)
			}
		case ^md.Strong:
			if n != nil {
				_collect_md_text(b, n.children)
			}
		case ^md.Link:
			if n != nil {
				_collect_md_text(b, n.children)
			}
		case ^md.Strikethrough:
			if n != nil {
				_collect_md_text(b, n.children)
			}
		case ^md.Soft_Break, ^md.Hard_Break:
			_ = strings.write_byte(b, ' ')
		}
	}
}

// =============================================================================
// Structured Data Extraction (JSON / JSONC, TOML, YAML, XML)
// =============================================================================

@(private = "file")
_extract_json_into :: proc(st: ^_JS_Extract_State, sf: ^source.Source_File, rel_path: string) {
	jres := json.parse(st.scratch, sf, nil, json.JSON_OPTIONS_JSONC)
	if jres.has_errors {
		st.parse_errors += 1
	}
	if jres.doc == nil || !jres.doc.has_root {
		return
	}
	obj, ok := json.value_object(&jres.doc.root)
	if !ok || obj == nil {
		return
	}

	base := _path_basename(rel_path)
	is_tsconfig := _str_has_prefix(base, "tsconfig") && _str_has_suffix(base, ".json")

	for &m in obj.members {
		if len(m.key) == 0 {
			continue
		}
		sl, sc, el, ec := _span_to_1based(sf, m.span)
		kind := Symbol_Kind.Section if m.value.kind == .Object else Symbol_Kind.Key
		_ = _emit_symbol(st, "json", "section" if kind == .Section else "key", "", m.key, m.key, Extracted_Symbol{
			name       = m.key,
			qualname   = m.key,
			kind       = kind,
			visibility = .Internal,
			ns         = .Value,
			parent_idx = INDEX_NONE,
			start_line = sl,
			start_col  = sc,
			end_line   = el,
			end_col    = ec,
			byte_start = m.span.start,
			byte_end   = m.span.end,
		})

		if is_tsconfig && m.key == "extends" {
			if s, is_s := json.value_string(&m.value); is_s && len(s) > 0 {
				_, _ = append(&st.edges, Extracted_Edge{
					kind      = .Tsconfig_Extends,
					specifier = s,
					line      = sl,
					col       = sc,
				})
			} else if arr, is_arr := json.value_array(&m.value); is_arr {
				for &item in arr {
					if s2, is_s2 := json.value_string(&item); is_s2 && len(s2) > 0 {
						_, _ = append(&st.edges, Extracted_Edge{
							kind      = .Tsconfig_Extends,
							specifier = s2,
							line      = sl,
							col       = sc,
						})
					}
				}
			}
		}
	}
}

@(private = "file")
_extract_toml_into :: proc(st: ^_JS_Extract_State, sf: ^source.Source_File) {
	tres := toml.parse(st.scratch, sf, nil, {})
	if tres.has_errors {
		st.parse_errors += 1
	}
	if tres.doc == nil || tres.doc.root == nil {
		return
	}
	for &ent in tres.doc.root.entries {
		if len(ent.key) == 0 {
			continue
		}
		sl, sc, el, ec := _span_to_1based(sf, ent.span)
		kind := Symbol_Kind.Section if ent.value.kind == .Table else Symbol_Kind.Key
		_ = _emit_symbol(st, "toml", "section" if kind == .Section else "key", "", ent.key, ent.key, Extracted_Symbol{
			name       = ent.key,
			qualname   = ent.key,
			kind       = kind,
			visibility = .Internal,
			ns         = .Value,
			parent_idx = INDEX_NONE,
			start_line = sl,
			start_col  = sc,
			end_line   = el,
			end_col    = ec,
			byte_start = ent.span.start,
			byte_end   = ent.span.end,
		})
	}
}

@(private = "file")
_extract_yaml_into :: proc(st: ^_JS_Extract_State, sf: ^source.Source_File) {
	yres := yaml.parse(st.scratch, sf, nil, {})
	if yres.has_errors {
		st.parse_errors += 1
	}
	if yres.doc == nil || !yres.doc.has_root {
		return
	}
	m, ok := yaml.value_map(&yres.doc.root)
	if !ok || m == nil {
		return
	}
	for &ent in m.entries {
		k_str, is_s := yaml.value_string(&ent.key)
		if !is_s || len(k_str) == 0 {
			continue
		}
		sl, sc, el, ec := _span_to_1based(sf, ent.span)
		kind := Symbol_Kind.Section if ent.value.kind == .Mapping else Symbol_Kind.Key
		_ = _emit_symbol(st, "yaml", "section" if kind == .Section else "key", "", k_str, k_str, Extracted_Symbol{
			name       = k_str,
			qualname   = k_str,
			kind       = kind,
			visibility = .Internal,
			ns         = .Value,
			parent_idx = INDEX_NONE,
			start_line = sl,
			start_col  = sc,
			end_line   = el,
			end_col    = ec,
			byte_start = ent.span.start,
			byte_end   = ent.span.end,
		})
	}
}

@(private = "file")
_extract_xml_into :: proc(st: ^_JS_Extract_State, sf: ^source.Source_File) {
	xres := xml.parse(st.scratch, sf, nil, xml.XML_OPTIONS_DEFAULT)
	if xres.has_errors {
		st.parse_errors += 1
	}
	if xres.doc == nil || xres.doc.root == nil {
		return
	}
	root := xres.doc.root
	sl, sc, el, ec := _span_to_1based(sf, root.span)
	root_idx := _emit_symbol(st, "xml", "section", "", root.qualified_name, root.qualified_name, Extracted_Symbol{
		name       = root.qualified_name,
		qualname   = root.qualified_name,
		kind       = .Section,
		visibility = .Internal,
		ns         = .Value,
		parent_idx = INDEX_NONE,
		start_line = sl,
		start_col  = sc,
		end_line   = el,
		end_col    = ec,
		byte_start = root.span.start,
		byte_end   = root.span.end,
	})
	for child in root.children {
		elem, ok := child.(^xml.Element)
		if !ok || elem == nil || len(elem.qualified_name) == 0 {
			continue
		}
		csl, csc, cel, cec := _span_to_1based(sf, elem.span)
		_ = _emit_symbol(st, "xml", "section", root.qualified_name, elem.qualified_name, elem.qualified_name, Extracted_Symbol{
			name       = elem.qualified_name,
			qualname   = elem.qualified_name,
			kind       = .Section,
			visibility = .Internal,
			ns         = .Value,
			parent_idx = root_idx,
			start_line = csl,
			start_col  = csc,
			end_line   = cel,
			end_col    = cec,
			byte_start = elem.span.start,
			byte_end   = elem.span.end,
		})
	}
}
