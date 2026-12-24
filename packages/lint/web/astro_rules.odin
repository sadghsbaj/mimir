#+vet explicit-allocators
package lint_web

import "core:mem"
import "core:slice"
import "core:strings"
import js_ast "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import css_ast "mimir_css:ast"
import lint_core "mimir_lint:core"
import astro "../../astro"

// =============================================================================
// Astro Rules:
// - astro/no-unused-define-vars           (X14601) — unused vars in <script>/<style define:vars={{ ... }}>
// - astro/no-non-serializable-client-prop (X14602) — non-serializable props on client:* islands (inline + frontmatter bindings)
// - astro/no-deprecated-view-transitions  (X14604) — ViewTransitions import from astro:transitions (atomic frontmatter+template safe fix)
// - astro/no-set-html-directive           (X14607) — set:html XSS sink directive in Astro templates
// - astro/no-conflict-set-directives      (X14608) — set:html + set:text conflict or set:* with meaningful children
// Plus shared HTML5 & security rules on template elements, and CSS rules on <style>.
// =============================================================================

@(private = "file")
MAX_ASTRO_WALK_DEPTH :: 512

@(private = "file")
_Fm_Non_Serializable_Entry :: struct {
	name: string,
	desc: string,
}

@(private = "file")
_Fm_Non_Serializable_Cache :: struct {
	items:   [dynamic]_Fm_Non_Serializable_Entry,
	scanned: bool,
}

@(private = "file")
_Shadow_Stack :: struct {
	names: [64]string,
	len:   int,
}

@(private = "file")
_shadow_push :: #force_inline proc "contextless" (s: ^_Shadow_Stack, name: string) {
	if s != nil && len(name) > 0 && s.len < len(s.names) {
		#no_bounds_check s.names[s.len] = name
		s.len += 1
	}
}

@(private = "file", require_results)
_shadow_contains :: proc "contextless" (s: ^_Shadow_Stack, name: string) -> bool {
	if s == nil || s.len == 0 || len(name) == 0 {
		return false
	}
	for i in 0 ..< s.len {
		#no_bounds_check if s.names[i] == name {
			return true
		}
	}
	return false
}

@(private = "file")
_shadow_push_pattern :: proc "contextless" (s: ^_Shadow_Stack, pat: js_ast.Binding_Pattern) {
	if s == nil || pat == nil {
		return
	}
	switch p in pat {
	case ^js_ast.Binding_Ident:
		if p != nil {
			_shadow_push(s, p.name)
		}
	case ^js_ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				_shadow_push_pattern(s, prop.value)
			}
			if p.rest != nil {
				_shadow_push_pattern(s, p.rest.argument)
			}
		}
	case ^js_ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(js_ast.Binding_Pattern); ok {
					_shadow_push_pattern(s, bp)
				}
			}
			if p.rest != nil {
				_shadow_push_pattern(s, p.rest.argument)
			}
		}
	case ^js_ast.Assignment_Pattern:
		if p != nil {
			_shadow_push_pattern(s, p.left)
		}
	case ^js_ast.Invalid_Binding:
	}
}

@(private = "file")
_shadow_push_params :: proc "contextless" (s: ^_Shadow_Stack, params: ^js_ast.Formal_Parameters) {
	if s == nil || params == nil {
		return
	}
	for &item in params.items {
		_shadow_push_pattern(s, item.pattern)
	}
	if params.rest != nil && params.rest.rest != nil {
		_shadow_push_pattern(s, params.rest.rest.argument)
	}
}

@(private = "file")
_shadow_push_stmt_decls :: proc "contextless" (s: ^_Shadow_Stack, stmts: []js_ast.Stmt) {
	if s == nil {
		return
	}
	for stmt in stmts {
		#partial switch st in stmt {
		case ^js_ast.Variable_Declaration:
			if st != nil {
				for &vd in st.declarations {
					_shadow_push_pattern(s, vd.binding)
				}
			}
		case ^js_ast.Function_Node:
			if st != nil && st.name != nil {
				_shadow_push(s, st.name.name)
			}
		case ^js_ast.Class_Node:
			if st != nil && st.name != nil {
				_shadow_push(s, st.name.name)
			}
		}
	}
}

@(private = "package")
_lint_astro_doc :: proc(ctx: ^Web_Ctx, doc: ^astro.Document) {
	if doc == nil || ctx.stopped {
		return
	}

	// 1. Template walk (Astro client:* props, set:html / set:* conflicts, HTML5 & markup security rules).
	ids: Id_Tracker
	defer id_tracker_destroy(&ids)
	fm_ns: _Fm_Non_Serializable_Cache
	defer delete(fm_ns.items)
	shadowed: _Shadow_Stack
	_walk_astro_nodes(ctx, doc, doc.children, &ids, &fm_ns, &shadowed, 0)

	// 2. astro/no-unused-define-vars on <script> and <style> blocks.
	if lint_core.rule_enabled(ctx.rules, .Astro_No_Unused_Define_Vars) && !ctx.stopped {
		for sc in doc.scripts {
			if sc != nil && sc.has_define_vars {
				_check_astro_script_define_vars(ctx, sc)
			}
		}
		for st in doc.styles {
			if st != nil && st.has_define_vars {
				_check_astro_style_define_vars(ctx, doc, st)
			}
		}
	}

	// 3. astro/no-deprecated-view-transitions (atomic frontmatter + template safe multi-fix).
	if lint_core.rule_enabled(ctx.rules, .Astro_No_Deprecated_View_Transitions) &&
		!ctx.stopped &&
		doc.frontmatter != nil &&
		doc.frontmatter.program != nil {
		_check_astro_view_transitions(ctx, doc)
	}
}

// =============================================================================
// Astro Template Walker
// =============================================================================

@(private = "file")
_walk_astro_nodes :: proc(
	ctx: ^Web_Ctx,
	doc: ^astro.Document,
	nodes: []astro.Node,
	ids: ^Id_Tracker,
	fm_ns: ^_Fm_Non_Serializable_Cache,
	shadowed: ^_Shadow_Stack,
	depth: int,
) {
	if ctx.stopped || depth > MAX_ASTRO_WALK_DEPTH {
		return
	}

	for node in nodes {
		if ctx.stopped {
			return
		}
		_walk_astro_single_node(ctx, doc, node, ids, fm_ns, shadowed, depth)
	}
}

@(private = "file")
_walk_astro_single_node :: proc(
	ctx: ^Web_Ctx,
	doc: ^astro.Document,
	node: astro.Node,
	ids: ^Id_Tracker,
	fm_ns: ^_Fm_Non_Serializable_Cache,
	shadowed: ^_Shadow_Stack,
	depth: int,
) {
	if ctx.stopped || depth > MAX_ASTRO_WALK_DEPTH {
		return
	}
	#partial switch n in node {
	case ^astro.Element:
		if n == nil {
			return
		}
		_lint_astro_element(ctx, n, ids)
		_walk_astro_attrs_host_exprs(ctx, doc, n.attrs, ids, fm_ns, shadowed, depth + 1)
		if len(n.children) > 0 {
			_walk_astro_nodes(ctx, doc, n.children, ids, fm_ns, shadowed, depth + 1)
		}

	case ^astro.Component:
		if n == nil {
			return
		}
		_lint_astro_component(ctx, doc, n, fm_ns, shadowed)
		_walk_astro_attrs_host_exprs(ctx, doc, n.attrs, ids, fm_ns, shadowed, depth + 1)
		if len(n.children) > 0 {
			_walk_astro_nodes(ctx, doc, n.children, ids, fm_ns, shadowed, depth + 1)
		}

	case ^astro.Fragment:
		if n != nil && len(n.children) > 0 {
			_walk_astro_nodes(ctx, doc, n.children, ids, fm_ns, shadowed, depth + 1)
		}

	case ^astro.Slot:
		if n != nil {
			_check_astro_set_directives(ctx, n.attrs, _has_meaningful_astro_children(n.children))
			_walk_astro_attrs_host_exprs(ctx, doc, n.attrs, ids, fm_ns, shadowed, depth + 1)
			if len(n.children) > 0 {
				_walk_astro_nodes(ctx, doc, n.children, ids, fm_ns, shadowed, depth + 1)
			}
		}

	case ^astro.Script_Block:
		if n != nil {
			_check_astro_set_directives(ctx, n.attrs, _has_meaningful_raw_code(n.raw, true))
			_walk_astro_attrs_host_exprs(ctx, doc, n.attrs, ids, fm_ns, shadowed, depth + 1)
		}

	case ^astro.Style_Block:
		if n != nil {
			_check_astro_set_directives(ctx, n.attrs, _has_meaningful_raw_code(n.raw, false))
			_walk_astro_attrs_host_exprs(ctx, doc, n.attrs, ids, fm_ns, shadowed, depth + 1)
		}

	case ^astro.Expression:
		if n != nil {
			if len(n.implicit_children) > 0 {
				_walk_astro_nodes(ctx, doc, n.implicit_children, ids, fm_ns, shadowed, depth + 1)
			}
			if n.expr != nil {
				_walk_astro_expr_host_nodes(ctx, doc, n.expr, ids, fm_ns, shadowed, depth + 1)
			}
		}
	}
}

@(private = "file")
_walk_astro_attrs_host_exprs :: proc(
	ctx: ^Web_Ctx,
	doc: ^astro.Document,
	attrs: []astro.Attr_Item,
	ids: ^Id_Tracker,
	fm_ns: ^_Fm_Non_Serializable_Cache,
	shadowed: ^_Shadow_Stack,
	depth: int,
) {
	if ctx.stopped || depth > MAX_ASTRO_WALK_DEPTH {
		return
	}
	for item in attrs {
		switch it in item {
		case ^astro.Attribute:
			if it != nil && it.expr != nil {
				_walk_astro_expr_host_nodes(ctx, doc, it.expr, ids, fm_ns, shadowed, depth)
			}
		case ^astro.Directive:
			if it != nil && it.expr != nil {
				_walk_astro_expr_host_nodes(ctx, doc, it.expr, ids, fm_ns, shadowed, depth)
			}
		case ^astro.Spread_Attribute:
			if it != nil && it.expr != nil {
				_walk_astro_expr_host_nodes(ctx, doc, it.expr, ids, fm_ns, shadowed, depth)
			}
		case ^astro.Shorthand_Attribute:
			if it != nil && it.expr != nil {
				_walk_astro_expr_host_nodes(ctx, doc, it.expr, ids, fm_ns, shadowed, depth)
			}
		case ^astro.Tag_Comment:
		}
	}
}

@(private = "file")
_walk_astro_expr_host_nodes :: proc(
	ctx: ^Web_Ctx,
	doc: ^astro.Document,
	expr: js_ast.Expr,
	ids: ^Id_Tracker,
	fm_ns: ^_Fm_Non_Serializable_Cache,
	shadowed: ^_Shadow_Stack,
	depth: int,
) {
	if expr == nil || ctx.stopped || depth > MAX_ASTRO_WALK_DEPTH {
		return
	}
	if he, is_host := expr.(^js_ast.Host_Expr); is_host {
		if child, ok := astro.host_expr_to_node(he); ok {
			_walk_astro_single_node(ctx, doc, child, ids, fm_ns, shadowed, depth)
		}
		return
	}
	// Fast path: leaf literals/identifiers cannot contain Host_Expr.
	#partial switch _ in expr {
	case ^js_ast.Ident_Ref, ^js_ast.Boolean_Literal, ^js_ast.Null_Literal,
	     ^js_ast.Numeric_Literal, ^js_ast.String_Literal, ^js_ast.This_Expr:
		return
	}

	Bridge :: struct {
		ctx:         ^Web_Ctx,
		doc:         ^astro.Document,
		ids:         ^Id_Tracker,
		fm_ns:       ^_Fm_Non_Serializable_Cache,
		shadowed:    ^_Shadow_Stack,
		depth:       int,
		saved_lens:  [32]int,
		saved_depth: int,
	}
	b := Bridge{ctx = ctx, doc = doc, ids = ids, fm_ns = fm_ns, shadowed = shadowed, depth = depth}
	wctx: js_ast.Walk_Ctx
	js_ast.walk_ctx_init(&wctx, ctx.tmp_alloc, &b)
	defer js_ast.walk_ctx_destroy(&wctx)
	js_v := js_ast.Visitor{
		kind_filter = {.Host_Expr, .Arrow_Function_Expr, .Function_Node, .Function_Body, .Block_Stmt},
		enter_node = proc(wctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) -> js_ast.Walk_Control {
			br := (^Bridge)(wctx.user_data)
			if br.ctx.stopped {
				return .Stop
			}
			#partial switch n in node {
			case ^js_ast.Arrow_Function_Expr:
				if br.saved_depth < len(br.saved_lens) {
					#no_bounds_check br.saved_lens[br.saved_depth] = br.shadowed.len
				}
				br.saved_depth += 1
				if n != nil {
					_shadow_push_params(br.shadowed, n.params)
				}
			case ^js_ast.Function_Node:
				if br.saved_depth < len(br.saved_lens) {
					#no_bounds_check br.saved_lens[br.saved_depth] = br.shadowed.len
				}
				br.saved_depth += 1
				if n != nil {
					if n.name != nil {
						_shadow_push(br.shadowed, n.name.name)
					}
					_shadow_push_params(br.shadowed, n.params)
				}
			case ^js_ast.Function_Body:
				if br.saved_depth < len(br.saved_lens) {
					#no_bounds_check br.saved_lens[br.saved_depth] = br.shadowed.len
				}
				br.saved_depth += 1
				if n != nil {
					_shadow_push_stmt_decls(br.shadowed, n.statements)
				}
			case ^js_ast.Block_Stmt:
				if br.saved_depth < len(br.saved_lens) {
					#no_bounds_check br.saved_lens[br.saved_depth] = br.shadowed.len
				}
				br.saved_depth += 1
				if n != nil {
					_shadow_push_stmt_decls(br.shadowed, n.body)
				}
			case ^js_ast.Host_Expr:
				if child, has_child := astro.host_expr_to_node(n); has_child {
					_walk_astro_single_node(br.ctx, br.doc, child, br.ids, br.fm_ns, br.shadowed, br.depth)
				}
			}
			return .Continue
		},
		leave_node = proc(wctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) {
			br := (^Bridge)(wctx.user_data)
			#partial switch _ in node {
			case ^js_ast.Arrow_Function_Expr, ^js_ast.Function_Node, ^js_ast.Function_Body, ^js_ast.Block_Stmt:
				if br.saved_depth > 0 {
					br.saved_depth -= 1
					if br.saved_depth < len(br.saved_lens) {
						#no_bounds_check br.shadowed.len = br.saved_lens[br.saved_depth]
					}
				}
			}
		},
	}
	js_ast.walk_expr(expr, &js_v, &wctx)
}

// =============================================================================
// Rules:
// - astro/no-set-html-directive      (X14607)
// - astro/no-conflict-set-directives (X14608)
// =============================================================================

@(private = "file")
_check_astro_set_directives :: proc(
	ctx: ^Web_Ctx,
	attrs: []astro.Attr_Item,
	has_meaningful_children: bool,
) {
	if ctx.stopped || len(attrs) == 0 {
		return
	}
	check_html := lint_core.rule_enabled(ctx.rules, .Astro_No_Set_Html_Directive)
	check_conflict := lint_core.rule_enabled(ctx.rules, .Astro_No_Conflict_Set_Directives)
	if !check_html && !check_conflict {
		return
	}

	first_set: ^astro.Directive = nil
	reported_pair_conflict := false

	for item in attrs {
		dir, is_dir := item.(^astro.Directive)
		if !is_dir || dir == nil {
			continue
		}
		if dir.prefix != .Set_Html && dir.prefix != .Set_Text {
			continue
		}

		if dir.prefix == .Set_Html && check_html {
			emit_rule(
				ctx,
				.Astro_No_Set_Html_Directive,
				dir.span,
				found = "set:html",
				hint  = "avoid set:html with untrusted input; sanitize HTML before injecting into the DOM",
			)
		}

		if check_conflict {
			if first_set == nil {
				first_set = dir
			} else if !reported_pair_conflict && dir.prefix != first_set.prefix {
				reported_pair_conflict = true
				emit_rule(
					ctx,
					.Astro_No_Conflict_Set_Directives,
					dir.span,
					found           = dir.full_name,
					expected        = "at most one of set:html or set:text",
					hint            = "cannot use both set:html and set:text on the same element",
					prev_span       = first_set.span,
					prev_label_text = "first set:* directive here",
				)
			}
		}
	}

	if check_conflict && first_set != nil && has_meaningful_children {
		emit_rule(
			ctx,
			.Astro_No_Conflict_Set_Directives,
			first_set.span,
			found    = first_set.full_name,
			expected = "empty or self-closing tag",
			hint     = "elements with set:html or set:text cannot have children; child content is overwritten by Astro",
		)
	}
}

// FP GUARD: Ignore pure-whitespace and comment-only bodies on <script>/<style> blocks with set:*.
@(private = "file", require_results)
_has_meaningful_raw_code :: proc "contextless" (raw: string, allow_line_comments: bool) -> bool {
	n := len(raw)
	i := 0
	for i < n {
		c := raw[i]
		if is_ascii_ws(c) {
			i += 1
			continue
		}
		if c == '/' && i + 1 < n {
			if raw[i + 1] == '*' {
				i += 2
				for i + 1 < n && !(raw[i] == '*' && raw[i + 1] == '/') {
					i += 1
				}
				i = min(i + 2, n)
				continue
			}
			if allow_line_comments && raw[i + 1] == '/' {
				i += 2
				for i < n && raw[i] != '\n' {
					i += 1
				}
				continue
			}
		}
		return true
	}
	return false
}

// FP GUARD: Ignore pure-whitespace Text nodes, Comment nodes, and empty/comment-only Expression nodes.
@(private = "file", require_results)
_has_meaningful_astro_children :: proc "contextless" (children: []astro.Node) -> bool {
	for ch in children {
		#partial switch c in ch {
		case ^astro.Text:
			if c != nil && len(ascii_trim_space(c.raw)) > 0 {
				return true
			}
		case ^astro.Comment:
			continue
		case ^astro.Expression:
			if c != nil && !c.is_empty && !c.is_comment_only {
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

@(private = "file")
_lint_astro_element :: proc(ctx: ^Web_Ctx, elem: ^astro.Element, ids: ^Id_Tracker) {
	_check_astro_set_directives(ctx, elem.attrs, _has_meaningful_astro_children(elem.children))

	is_img := elem.ns == .HTML && elem.name_lower == "img"
	is_link := elem.ns == .HTML && (elem.name_lower == "a" || elem.name_lower == "area")

	has_spread := false
	has_alt := false
	is_decorative := false

	has_target_blank := false
	target_span := sp.SPAN_NONE
	has_rel := false
	rel_safe := false

	for item in elem.attrs {
		#partial switch it in item {
		case ^astro.Spread_Attribute:
			has_spread = true

		case ^astro.Shorthand_Attribute:
			if is_img && it != nil && ascii_ieq(it.name, "alt") {
				has_alt = true
			}
			if is_link && it != nil && ascii_ieq(it.name, "rel") {
				has_rel = true
				rel_safe = true
			}

		case ^astro.Attribute:
			if it == nil {
				continue
			}
			name := it.name_lower
			is_static := it.value_kind == .Quoted || it.value_kind == .Unquoted

			// 1. html/no-duplicate-id (static non-empty id only).
			if name == "id" && is_static && len(it.decoded_value) > 0 {
				id_tracker_check(ctx, ids, it.decoded_value, it.span)
			}

			// 2. security/no-unsafe-href
			if is_url_sink_attr(name) {
				target := it.value_span if sp.is_valid(it.value_span) else it.span
				if is_static {
					check_unsafe_href_value(ctx, name, it.decoded_value, target)
				} else if (it.value_kind == .Expression || it.value_kind == .Template_Literal) && it.expr != nil {
					if prefix, ok := _extract_static_js_string_prefix(it.expr); ok {
						check_unsafe_href_value(ctx, name, prefix, target)
					}
				}
			}

			// 3. html/require-img-alt
			if is_img {
				if name == "alt" {
					has_alt = true
				} else if name == "aria-hidden" && is_static && ascii_ieq(ascii_trim_space(it.decoded_value), "true") {
					is_decorative = true
				} else if name == "role" && is_static && is_decorative_role(it.decoded_value) {
					is_decorative = true
				}
			}

			// 4. security/no-target-blank
			if is_link {
				if name == "target" && is_static && ascii_ieq(ascii_trim_space(it.decoded_value), "_blank") {
					has_target_blank = true
					target_span = it.span
				} else if name == "rel" {
					has_rel = true
					if is_static {
						if rel_has_noopener_or_noreferrer(it.decoded_value) {
							rel_safe = true
						}
					} else if it.value_kind == .Expression || it.value_kind == .Template_Literal {
						rel_safe = true
					}
				}
			}
		}
	}

	if is_img && !has_alt && !is_decorative && !has_spread {
		open_s := elem.open_span if sp.is_valid(elem.open_span) else elem.span
		emit_img_alt_diag(ctx, open_s)
	}

	if is_link && has_target_blank && !rel_safe && !has_spread {
		emit_target_blank_diag(ctx, target_span, has_rel)
	}
}

// =============================================================================
// Rule: astro/no-non-serializable-client-prop (X14602)
// =============================================================================

@(private = "file")
_lint_astro_component :: proc(
	ctx: ^Web_Ctx,
	doc: ^astro.Document,
	comp: ^astro.Component,
	fm_ns: ^_Fm_Non_Serializable_Cache,
	shadowed: ^_Shadow_Stack,
) {
	_check_astro_set_directives(ctx, comp.attrs, _has_meaningful_astro_children(comp.children))

	has_client_directive := false
	for item in comp.attrs {
		if dir, is_dir := item.(^astro.Directive); is_dir && dir != nil && dir.prefix == .Client {
			has_client_directive = true
			break
		}
	}

	// FP GUARD: Server-only Astro components (without client:*) CAN receive functions, Maps, Sets, etc.
	if !has_client_directive || !lint_core.rule_enabled(ctx.rules, .Astro_No_Non_Serializable_Client_Prop) || ctx.stopped {
		return
	}

	// Lazily scan frontmatter top-level non-serializable bindings once per document with client:* islands.
	if !fm_ns.scanned {
		fm_ns.scanned = true
		if doc != nil && doc.frontmatter != nil && doc.frontmatter.program != nil {
			_scan_fm_non_serializable(fm_ns, doc.frontmatter.program, ctx.tmp_alloc)
		}
	}

	fm_entries := fm_ns.items[:]
	for item in comp.attrs {
		#partial switch it in item {
		case ^astro.Attribute:
			if it == nil || it.value_kind != .Expression || it.expr == nil {
				continue
			}
			if kind_desc, bad := _classify_non_serializable_expr(it.expr, fm_entries, shadowed, 0); bad {
				emit_rule(
					ctx,
					.Astro_No_Non_Serializable_Client_Prop,
					it.span,
					found = kind_desc,
					hint  = "props passed to Astro client:* island components must be serializable across the server/client boundary",
				)
			}
		case ^astro.Shorthand_Attribute:
			if it == nil || it.expr == nil {
				continue
			}
			if kind_desc, bad := _classify_non_serializable_expr(it.expr, fm_entries, shadowed, 0); bad {
				emit_rule(
					ctx,
					.Astro_No_Non_Serializable_Client_Prop,
					it.span,
					found = kind_desc,
					hint  = "props passed to Astro client:* island components must be serializable across the server/client boundary",
				)
			}
		case ^astro.Spread_Attribute:
			if it == nil || it.expr == nil {
				continue
			}
			if kind_desc, bad := _classify_non_serializable_expr(it.expr, fm_entries, shadowed, 0); bad {
				emit_rule(
					ctx,
					.Astro_No_Non_Serializable_Client_Prop,
					it.span,
					found = kind_desc,
					hint  = "props passed to Astro client:* island components must be serializable across the server/client boundary",
				)
			}
		}
	}
}

@(private = "file")
_scan_fm_non_serializable :: proc(
	cache: ^_Fm_Non_Serializable_Cache,
	prog: ^js_ast.Program,
	alloc: mem.Allocator,
) {
	if prog == nil || len(prog.body) == 0 {
		return
	}
	for stmt in prog.body {
		#partial switch s in stmt {
		case ^js_ast.Function_Node:
			if s != nil && !(.Declare in s.flags) && s.body != nil && s.name != nil {
				if !_ident_reassigned_in_program(prog, s.name.name, nil, alloc) {
					_fm_ns_record(cache, s.name.name, "function", alloc)
				}
			}
		case ^js_ast.Class_Node:
			if s != nil && !(.Declare in s.flags) && s.name != nil {
				if !_ident_reassigned_in_program(prog, s.name.name, nil, alloc) {
					_fm_ns_record(cache, s.name.name, "class", alloc)
				}
			}
		case ^js_ast.Variable_Declaration:
			_scan_fm_var_decl_non_serializable(cache, prog, s, alloc)
		case ^js_ast.Export_Declaration:
			if s == nil {
				continue
			}
			#partial switch d in s.declaration {
			case ^js_ast.Function_Node:
				if d != nil && !(.Declare in d.flags) && d.body != nil && d.name != nil {
					if !_ident_reassigned_in_program(prog, d.name.name, nil, alloc) {
						_fm_ns_record(cache, d.name.name, "function", alloc)
					}
				}
			case ^js_ast.Class_Node:
				if d != nil && !(.Declare in d.flags) && d.name != nil {
					if !_ident_reassigned_in_program(prog, d.name.name, nil, alloc) {
						_fm_ns_record(cache, d.name.name, "class", alloc)
					}
				}
			case ^js_ast.Variable_Declaration:
				_scan_fm_var_decl_non_serializable(cache, prog, d, alloc)
			}
		}
	}
}

@(private = "file")
_scan_fm_var_decl_non_serializable :: proc(
	cache: ^_Fm_Non_Serializable_Cache,
	prog: ^js_ast.Program,
	decl: ^js_ast.Variable_Declaration,
	alloc: mem.Allocator,
) {
	if decl == nil || decl.declare {
		return
	}
	for &vd in decl.declarations {
		id, is_id := vd.binding.(^js_ast.Binding_Ident)
		if !is_id || id == nil || len(id.name) == 0 {
			continue
		}
		if vd.init == nil {
			continue
		}
		desc, bad := _classify_non_serializable_expr(vd.init, cache.items[:], nil, 0)
		if !bad {
			// Evict any prior `var`/function record if redeclared with a serializable initializer.
			_fm_ns_evict(cache, id.name)
			continue
		}
		// FP GUARD: Only trust `const`, or `let`/`var` bindings never reassigned or redeclared in frontmatter.
		if decl.kind != .Const {
			if _ident_reassigned_in_program(prog, id.name, decl, alloc) {
				_fm_ns_evict(cache, id.name)
				continue
			}
		}
		_fm_ns_record(cache, id.name, desc, alloc)
	}
}

@(private = "file")
_fm_ns_evict :: proc(cache: ^_Fm_Non_Serializable_Cache, name: string) {
	for i := 0; i < len(cache.items); i += 1 {
		if cache.items[i].name == name {
			unordered_remove(&cache.items, i)
			return
		}
	}
}

@(private = "file")
_fm_ns_record :: proc(
	cache: ^_Fm_Non_Serializable_Cache,
	name: string,
	desc: string,
	alloc: mem.Allocator,
) {
	if len(name) == 0 {
		return
	}
	for &it in cache.items {
		if it.name == name {
			it.desc = desc
			return
		}
	}
	if cap(cache.items) == 0 {
		items, err := make([dynamic]_Fm_Non_Serializable_Entry, 0, 8, alloc)
		if err != .None {
			return
		}
		cache.items = items
	}
	_, _ = append(&cache.items, _Fm_Non_Serializable_Entry{name = name, desc = desc})
}

@(private = "file", require_results)
_ident_reassigned_in_program :: proc(
	prog: ^js_ast.Program,
	name: string,
	decl_node: ^js_ast.Variable_Declaration,
	alloc: mem.Allocator,
) -> bool {
	if prog == nil || len(name) == 0 {
		return false
	}
	State :: struct {
		target:     string,
		decl_node:  ^js_ast.Variable_Declaration,
		reassigned: bool,
	}
	st := State{target = name, decl_node = decl_node}
	wctx: js_ast.Walk_Ctx
	js_ast.walk_ctx_init(&wctx, alloc, &st)
	defer js_ast.walk_ctx_destroy(&wctx)

	v := js_ast.Visitor{
		enter_node = proc(wctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) -> js_ast.Walk_Control {
			s := (^State)(wctx.user_data)
			#partial switch n in node {
			case ^js_ast.Assignment_Expr:
				if n != nil && _assign_target_mentions_ident(n.left, s.target) {
					s.reassigned = true
					return .Stop
				}
			case ^js_ast.Update_Expr:
				if n != nil {
					if id, ok := n.argument.(^js_ast.Ident_Ref); ok && id != nil && id.name == s.target {
						s.reassigned = true
						return .Stop
					}
				}
			case ^js_ast.For_In_Stmt:
				if n != nil {
					if target, ok := n.left.(js_ast.Assign_Target); ok && _assign_target_mentions_ident(target, s.target) {
						s.reassigned = true
						return .Stop
					}
				}
			case ^js_ast.For_Of_Stmt:
				if n != nil {
					if target, ok := n.left.(js_ast.Assign_Target); ok && _assign_target_mentions_ident(target, s.target) {
						s.reassigned = true
						return .Stop
					}
				}
			case ^js_ast.Variable_Declaration:
				if n != nil && n.kind == .Var && n != s.decl_node {
					for &vd in n.declarations {
						if _binding_pattern_mentions_ident(vd.binding, s.target) {
							s.reassigned = true
							return .Stop
						}
					}
				}
			}
			return .Continue
		},
	}
	js_ast.walk_program(prog, &v, &wctx)
	return st.reassigned
}

@(private = "file", require_results)
_binding_pattern_mentions_ident :: proc "contextless" (pat: js_ast.Binding_Pattern, name: string) -> bool {
	if pat == nil {
		return false
	}
	switch p in pat {
	case ^js_ast.Binding_Ident:
		return p != nil && p.name == name
	case ^js_ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				if _binding_pattern_mentions_ident(prop.value, name) {
					return true
				}
			}
			if p.rest != nil && _binding_pattern_mentions_ident(p.rest.argument, name) {
				return true
			}
		}
	case ^js_ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(js_ast.Binding_Pattern); ok && _binding_pattern_mentions_ident(bp, name) {
					return true
				}
			}
			if p.rest != nil && _binding_pattern_mentions_ident(p.rest.argument, name) {
				return true
			}
		}
	case ^js_ast.Assignment_Pattern:
		if p != nil {
			return _binding_pattern_mentions_ident(p.left, name)
		}
	case ^js_ast.Invalid_Binding:
	}
	return false
}

@(private = "file", require_results)
_assign_target_mentions_ident :: proc "contextless" (target: js_ast.Assign_Target, name: string) -> bool {
	#partial switch t in target {
	case ^js_ast.Ident_Ref:
		return t != nil && t.name == name
	case ^js_ast.Array_Assign_Target:
		if t != nil {
			for elem in t.elements {
				switch el in elem {
				case ^js_ast.Elision:
				case ^js_ast.Assign_Target_With_Default:
					if el != nil && _assign_target_mentions_ident(el.binding, name) {
						return true
					}
				case js_ast.Assign_Target:
					if _assign_target_mentions_ident(el, name) {
						return true
					}
				}
			}
			if t.rest != nil && _assign_target_mentions_ident(t.rest.target, name) {
				return true
			}
		}
	case ^js_ast.Object_Assign_Target:
		if t != nil {
			for prop in t.properties {
				switch p in prop {
				case ^js_ast.Assign_Target_Property_Ident:
					if p != nil && p.binding != nil && p.binding.name == name {
						return true
					}
				case ^js_ast.Assign_Target_Property_Property:
					if p != nil {
						switch b in p.binding {
						case ^js_ast.Assign_Target_With_Default:
							if b != nil && _assign_target_mentions_ident(b.binding, name) {
								return true
							}
						case js_ast.Assign_Target:
							if _assign_target_mentions_ident(b, name) {
								return true
							}
						}
					}
				}
			}
			if t.rest != nil && _assign_target_mentions_ident(t.rest.target, name) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_classify_non_serializable_expr :: proc "contextless" (
	expr: js_ast.Expr,
	fm_entries: []_Fm_Non_Serializable_Entry,
	shadowed: ^_Shadow_Stack,
	depth: int,
) -> (desc: string, bad: bool) {
	if expr == nil || depth > 8 {
		return "", false
	}
	e := _unwrap_js_expr(expr)
	#partial switch v in e {
	case ^js_ast.Ident_Ref:
		if v != nil && !_shadow_contains(shadowed, v.name) {
			for entry in fm_entries {
				if entry.name == v.name {
					return entry.desc, true
				}
			}
		}

	case ^js_ast.Arrow_Function_Expr:
		return "arrow function", true

	case ^js_ast.Function_Node:
		return "function expression", true

	case ^js_ast.Class_Node:
		return "class expression", true

	case ^js_ast.Call_Expr:
		if v != nil {
			callee := _unwrap_js_expr(v.callee)
			if id, is_id := callee.(^js_ast.Ident_Ref); is_id && id != nil && id.name == "Symbol" {
				return "Symbol()", true
			}
			if sm, is_sm := callee.(^js_ast.Static_Member_Expr); is_sm && sm != nil {
				if obj_id, ok := _unwrap_js_expr(sm.object).(^js_ast.Ident_Ref); ok && obj_id != nil && obj_id.name == "Promise" {
					switch sm.property.name {
					case "resolve":
						return "Promise.resolve()", true
					case "reject":
						return "Promise.reject()", true
					case "all":
						return "Promise.all()", true
					case "allSettled":
						return "Promise.allSettled()", true
					case "race":
						return "Promise.race()", true
					case "any":
						return "Promise.any()", true
					case "try":
						return "Promise.try()", true
					}
				}
			}
		}

	case ^js_ast.New_Expr:
		if v != nil {
			callee := _unwrap_js_expr(v.callee)
			if id, is_id := callee.(^js_ast.Ident_Ref); is_id && id != nil {
				// Astro's `serializeProps` natively serializes Map, Set, Date, RegExp, URL,
				// URLSearchParams, plain built-in wrappers, and TypedArrays across the server/client boundary.
				// Promises, Errors, Weak* refs, Function, and custom class instances are NOT serializable.
				switch id.name {
				case "Map", "Set", "Date", "RegExp", "URL", "URLSearchParams",
				     "Object", "Array", "String", "Number", "Boolean",
				     "Int8Array", "Uint8Array", "Uint8ClampedArray",
				     "Int16Array", "Uint16Array", "Int32Array", "Uint32Array",
				     "Float16Array", "Float32Array", "Float64Array",
				     "BigInt64Array", "BigUint64Array":
					return "", false
				case "WeakMap":
					return "new WeakMap()", true
				case "WeakSet":
					return "new WeakSet()", true
				case "WeakRef":
					return "new WeakRef()", true
				case "Function":
					return "new Function()", true
				case "Promise":
					return "new Promise()", true
				case "Error", "TypeError", "RangeError", "SyntaxError", "ReferenceError", "EvalError", "URIError", "AggregateError":
					return "new Error()", true
				case:
					return "class instance", true
				}
			} else if _, is_sm := callee.(^js_ast.Static_Member_Expr); is_sm {
				return "class instance", true
			}
		}

	case ^js_ast.Object_Expr:
		if v != nil {
			for prop in v.properties {
				switch p in prop {
				case ^js_ast.Object_Property:
					if p != nil {
						if d, ok := _classify_non_serializable_expr(p.value, fm_entries, shadowed, depth + 1); ok {
							return d, true
						}
					}
				case ^js_ast.Object_Method_Property:
					if p != nil {
						return "object method", true
					}
				case ^js_ast.Spread_Element:
					// Unknown runtime keys/values.
				}
			}
		}

	case ^js_ast.Array_Expr:
		if v != nil {
			for elem in v.elements {
				if ee, ee_ok := js_ast.array_elem_as_expr(elem); ee_ok && ee != nil {
					if d, ok := _classify_non_serializable_expr(ee, fm_entries, shadowed, depth + 1); ok {
						return d, true
					}
				}
			}
		}
	}
	return "", false
}

// =============================================================================
// Rule: astro/no-deprecated-view-transitions (X14604) — .astro Atomic Handler
// =============================================================================

@(private = "file")
_check_astro_view_transitions :: proc(ctx: ^Web_Ctx, doc: ^astro.Document) {
	prog := doc.frontmatter.program
	for stmt in prog.body {
		if ctx.stopped {
			return
		}
		imp, is_imp := stmt.(^js_ast.Import_Declaration)
		if !is_imp || imp == nil || imp.source == nil {
			continue
		}
		mod_spec, ok := _js_string_lit_utf8(imp.source)
		if !ok || mod_spec != "astro:transitions" {
			continue
		}

		for spec in imp.specifiers {
			sp_item, is_named := spec.(^js_ast.Import_Specifier)
			if !is_named || sp_item == nil {
				continue
			}
			imp_name, imp_span, is_str_lit := _js_module_export_name_info(sp_item.imported)
			if imp_name != "ViewTransitions" {
				continue
			}

			is_aliased := sp_item.local != nil && (sp_item.local.name != "ViewTransitions" || imp_span != sp_item.local.span)

			// Case A (aliased import): local binding unchanged -> 100% safe single inline edit!
			if is_aliased {
				has_fix := false
				fix_edit: diag.Fix_Edit
				if sp.is_valid(imp_span) {
					if raw, r_ok := slice_span(ctx, imp_span); r_ok {
						if !is_str_lit && raw == "ViewTransitions" {
							has_fix = true
							fix_edit = diag.Fix_Edit{span = imp_span, replacement = "ClientRouter"}
						} else if is_str_lit && len(raw) >= 2 && (raw[0] == '"' || raw[0] == '\'') && raw[len(raw) - 1] == raw[0] {
							has_fix = true
							fix_edit = diag.Fix_Edit{
								span        = imp_span,
								replacement = "\"ClientRouter\"" if raw[0] == '"' else "'ClientRouter'",
							}
						}
					}
				}
				emit_rule(
					ctx,
					.Astro_No_Deprecated_View_Transitions,
					sp_item.span,
					found      = "ViewTransitions",
					expected   = "ClientRouter",
					hint       = "ViewTransitions was renamed to ClientRouter in Astro 5; import { ClientRouter } from \"astro:transitions\" instead",
					fix_edit   = fix_edit,
					has_fix    = has_fix,
					fix_safety = .Safe,
				)
				continue
			}

			// Case B (unaliased import in .astro): atomic Fix_Multi renaming import + template tags
			// ONLY when ClientRouter is unbound and ViewTransitions is not referenced in JS expressions.
			can_fix := !is_str_lit && sp.is_valid(imp_span)
			if can_fix {
				if raw, r_ok := slice_span(ctx, imp_span); !r_ok || raw != "ViewTransitions" {
					can_fix = false
				}
			}
			if can_fix {
				can_fix = _astro_vt_frontmatter_safe_to_rename(prog, sp_item, ctx.tmp_alloc)
			}

			edits: [dynamic]diag.Fix_Edit
			defer delete(edits)

			if can_fix {
				if ed_buf, alloc_err := make([dynamic]diag.Fix_Edit, 0, 8, ctx.tmp_alloc); alloc_err == .None {
					edits = ed_buf
					_, _ = append(&edits, diag.Fix_Edit{span = imp_span, replacement = "ClientRouter"})
					can_fix = _astro_vt_collect_template_edits(ctx, doc, &edits)
				} else {
					can_fix = false
				}
			}

			if can_fix && len(edits) > 0 {
				slice.sort_by(edits[:], _fix_edit_less)
				for i in 1 ..< len(edits) {
					if edits[i - 1].span.end > edits[i].span.start {
						can_fix = false
						break
					}
				}
			}

			if can_fix && len(edits) > 0 {
				emit_rule_multi_fix(
					ctx,
					.Astro_No_Deprecated_View_Transitions,
					sp_item.span,
					edits[:],
					found      = "ViewTransitions",
					expected   = "ClientRouter",
					hint       = "ViewTransitions was renamed to ClientRouter in Astro 5; import { ClientRouter } from \"astro:transitions\" instead",
					fix_safety = .Safe,
				)
			} else {
				emit_rule(
					ctx,
					.Astro_No_Deprecated_View_Transitions,
					sp_item.span,
					found    = "ViewTransitions",
					expected = "ClientRouter",
					hint     = "ViewTransitions was renamed to ClientRouter in Astro 5; import { ClientRouter } from \"astro:transitions\" instead",
				)
			}
		}
	}
}

@(private = "file", require_results)
_astro_vt_frontmatter_safe_to_rename :: proc(
	prog: ^js_ast.Program,
	target_spec: ^js_ast.Import_Specifier,
	alloc: mem.Allocator,
) -> bool {
	if prog == nil || target_spec == nil {
		return false
	}

	target_imp_ref, _ := target_spec.imported.(^js_ast.Ident_Ref)
	State :: struct {
		target_local:   ^js_ast.Binding_Ident,
		target_imp_ref: ^js_ast.Ident_Ref,
		unsafe:         bool,
	}
	st := State{
		target_local   = target_spec.local,
		target_imp_ref = target_imp_ref,
	}

	wctx: js_ast.Walk_Ctx
	js_ast.walk_ctx_init(&wctx, alloc, &st)
	defer js_ast.walk_ctx_destroy(&wctx)
	v := js_ast.Visitor{
		enter_node = proc(wctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) -> js_ast.Walk_Control {
			s := (^State)(wctx.user_data)
			#partial switch n in node {
			case ^js_ast.Binding_Ident:
				if n == nil || n == s.target_local {
					return .Continue
				}
				if n.name == "ClientRouter" || n.name == "ViewTransitions" {
					s.unsafe = true
					return .Stop
				}
			case ^js_ast.Ident_Ref:
				if n == nil || n == s.target_imp_ref {
					return .Continue
				}
				if n.name == "ClientRouter" || n.name == "ViewTransitions" {
					s.unsafe = true
					return .Stop
				}
			case ^js_ast.Ts_Type_Reference:
				if n != nil && (n.ident.name == "ClientRouter" || n.ident.name == "ViewTransitions") {
					s.unsafe = true
					return .Stop
				}
			}
			return .Continue
		},
	}
	js_ast.walk_program(prog, &v, &wctx)
	if st.unsafe {
		return false
	}

	// Extra guard: explicitly inspect top-level Export_Named_Declaration specifiers.
	for stmt in prog.body {
		if exp, is_exp := stmt.(^js_ast.Export_Named_Declaration); is_exp && exp != nil {
			for sp_it in exp.specifiers {
				if sp_it == nil {
					continue
				}
				name, _, _ := _js_module_export_name_info(sp_it.local)
				if name == "ViewTransitions" || name == "ClientRouter" {
					return false
				}
			}
		}
	}

	return true
}

@(private = "file", require_results)
_astro_vt_collect_template_edits :: proc(
	ctx: ^Web_Ctx,
	doc: ^astro.Document,
	edits: ^[dynamic]diag.Fix_Edit,
) -> bool {
	// Guard: ensure no <script> block references ViewTransitions or ClientRouter.
	for sc in doc.scripts {
		if sc == nil {
			continue
		}
		if sc.program != nil {
			if _js_program_mentions_vt_or_cr(sc.program, ctx.tmp_alloc) {
				return false
			}
		} else if len(sc.raw) > 0 {
			if strings.contains(sc.raw, "ViewTransitions") || strings.contains(sc.raw, "ClientRouter") {
				return false
			}
		}
	}

	Collect_Ctx :: struct {
		ctx:    ^Web_Ctx,
		edits:  ^[dynamic]diag.Fix_Edit,
		unsafe: bool,
	}
	cctx := Collect_Ctx{ctx = ctx, edits = edits}

	v := astro.Visitor{
		user_data = &cctx,
		enter = proc(v: ^astro.Visitor, node: astro.Node, depth: u32) -> astro.Walk_Action {
			_ = depth
			c := (^Collect_Ctx)(v.user_data)
			if c.unsafe {
				return .Stop
			}
			#partial switch n in node {
			case ^astro.Component:
				if n == nil {
					return .Continue
				}
				if n.name == "ClientRouter" || (n.is_member_expr && strings.has_prefix(n.name, "ClientRouter.")) {
					c.unsafe = true
					return .Stop
				}
				if n.is_member_expr && strings.has_prefix(n.name, "ViewTransitions.") {
					c.unsafe = true
					return .Stop
				}
				if n.name == "ViewTransitions" && !n.is_member_expr {
					if !sp.is_valid(n.name_span) {
						c.unsafe = true
						return .Stop
					}
					if raw, r_ok := slice_span(c.ctx, n.name_span); !r_ok || raw != "ViewTransitions" {
						c.unsafe = true
						return .Stop
					}
					if _, a_err := append(c.edits, diag.Fix_Edit{span = n.name_span, replacement = "ClientRouter"}); a_err != .None {
						c.unsafe = true
						return .Stop
					}
					if !n.is_self_closing {
						close_name_span, ok_cl := _find_close_tag_name_span(c.ctx, n.close_span, "ViewTransitions")
						if !ok_cl {
							c.unsafe = true
							return .Stop
						}
						if _, a_err := append(c.edits, diag.Fix_Edit{span = close_name_span, replacement = "ClientRouter"}); a_err != .None {
							c.unsafe = true
							return .Stop
						}
					}
				}
				if _astro_attrs_mention_vt_or_cr(n.attrs, c.ctx.tmp_alloc) {
					c.unsafe = true
					return .Stop
				}
			case ^astro.Element:
				if n != nil && _astro_attrs_mention_vt_or_cr(n.attrs, c.ctx.tmp_alloc) {
					c.unsafe = true
					return .Stop
				}
			case ^astro.Slot:
				if n != nil && _astro_attrs_mention_vt_or_cr(n.attrs, c.ctx.tmp_alloc) {
					c.unsafe = true
					return .Stop
				}
			case ^astro.Script_Block:
				if n != nil && _astro_attrs_mention_vt_or_cr(n.attrs, c.ctx.tmp_alloc) {
					c.unsafe = true
					return .Stop
				}
			case ^astro.Style_Block:
				if n != nil && _astro_attrs_mention_vt_or_cr(n.attrs, c.ctx.tmp_alloc) {
					c.unsafe = true
					return .Stop
				}
			case ^astro.Expression:
				if n != nil && n.expr != nil && _js_expr_mentions_vt_or_cr(n.expr, c.ctx.tmp_alloc) {
					c.unsafe = true
					return .Stop
				}
			}
			return .Continue
		},
	}

	astro.walk_document(doc, &v)
	return !cctx.unsafe
}

@(private = "file", require_results)
_find_close_tag_name_span :: proc "contextless" (
	ctx: ^Web_Ctx,
	close_span: sp.Span,
	expected_name: string,
) -> (sp.Span, bool) {
	raw, ok := slice_span(ctx, close_span)
	if !ok || len(raw) < len(expected_name) + 3 {
		return sp.SPAN_NONE, false
	}
	if raw[0] != '<' || raw[1] != '/' {
		return sp.SPAN_NONE, false
	}
	i := 2
	for i < len(raw) && is_ascii_ws(raw[i]) {
		i += 1
	}
	end := i + len(expected_name)
	if end >= len(raw) || raw[i:end] != expected_name {
		return sp.SPAN_NONE, false
	}
	next_ch := raw[end]
	if next_ch != '>' && !is_ascii_ws(next_ch) {
		return sp.SPAN_NONE, false
	}
	return sp.from_bounds(close_span.start + u32(i), close_span.start + u32(end)), true
}

@(private = "file", require_results)
_astro_attrs_mention_vt_or_cr :: proc(attrs: []astro.Attr_Item, alloc: mem.Allocator) -> bool {
	for item in attrs {
		switch it in item {
		case ^astro.Attribute:
			if it != nil && it.expr != nil && _js_expr_mentions_vt_or_cr(it.expr, alloc) {
				return true
			}
		case ^astro.Directive:
			if it != nil && it.expr != nil && _js_expr_mentions_vt_or_cr(it.expr, alloc) {
				return true
			}
		case ^astro.Spread_Attribute:
			if it != nil && it.expr != nil && _js_expr_mentions_vt_or_cr(it.expr, alloc) {
				return true
			}
		case ^astro.Shorthand_Attribute:
			if it != nil {
				if it.name == "ViewTransitions" || it.name == "ClientRouter" {
					return true
				}
				if it.expr != nil && _js_expr_mentions_vt_or_cr(it.expr, alloc) {
					return true
				}
			}
		case ^astro.Tag_Comment:
		}
	}
	return false
}

@(private = "file", require_results)
_js_expr_mentions_vt_or_cr :: proc(expr: js_ast.Expr, alloc: mem.Allocator) -> bool {
	if expr == nil {
		return false
	}
	State :: struct {
		found: bool,
	}
	st: State
	wctx: js_ast.Walk_Ctx
	js_ast.walk_ctx_init(&wctx, alloc, &st)
	defer js_ast.walk_ctx_destroy(&wctx)
	v := js_ast.Visitor{
		enter_node = proc(wctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) -> js_ast.Walk_Control {
			s := (^State)(wctx.user_data)
			#partial switch n in node {
			case ^js_ast.Ident_Ref:
				if n != nil && (n.name == "ViewTransitions" || n.name == "ClientRouter") {
					s.found = true
					return .Stop
				}
			case ^js_ast.Binding_Ident:
				if n != nil && (n.name == "ViewTransitions" || n.name == "ClientRouter") {
					s.found = true
					return .Stop
				}
			case ^js_ast.Ts_Type_Reference:
				if n != nil && (n.ident.name == "ViewTransitions" || n.ident.name == "ClientRouter") {
					s.found = true
					return .Stop
				}
			}
			return .Continue
		},
	}
	js_ast.walk_expr(expr, &v, &wctx)
	return st.found
}

@(private = "file", require_results)
_js_program_mentions_vt_or_cr :: proc(prog: ^js_ast.Program, alloc: mem.Allocator) -> bool {
	if prog == nil {
		return false
	}
	State :: struct {
		found: bool,
	}
	st: State
	wctx: js_ast.Walk_Ctx
	js_ast.walk_ctx_init(&wctx, alloc, &st)
	defer js_ast.walk_ctx_destroy(&wctx)
	v := js_ast.Visitor{
		enter_node = proc(wctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) -> js_ast.Walk_Control {
			s := (^State)(wctx.user_data)
			#partial switch n in node {
			case ^js_ast.Ident_Ref:
				if n != nil && (n.name == "ViewTransitions" || n.name == "ClientRouter") {
					s.found = true
					return .Stop
				}
			case ^js_ast.Binding_Ident:
				if n != nil && (n.name == "ViewTransitions" || n.name == "ClientRouter") {
					s.found = true
					return .Stop
				}
			}
			return .Continue
		},
	}
	js_ast.walk_program(prog, &v, &wctx)
	return st.found
}

@(private = "file", require_results)
_js_string_lit_utf8 :: #force_inline proc "contextless" (lit: ^js_ast.String_Literal) -> (string, bool) {
	if lit == nil || .Has_Lone_Surrogate in lit.flags {
		return "", false
	}
	return str.js_str_as_utf8(lit.value)
}

@(private = "file", require_results)
_js_module_export_name_info :: proc "contextless" (
	n: js_ast.Module_Export_Name,
) -> (name: string, span: sp.Span, is_str_lit: bool) {
	switch v in n {
	case ^js_ast.Ident_Name:
		if v != nil {
			return v.name, v.span, false
		}
	case ^js_ast.Ident_Ref:
		if v != nil {
			return v.name, v.span, false
		}
	case ^js_ast.String_Literal:
		if v != nil {
			if s, ok := _js_string_lit_utf8(v); ok {
				return s, v.span, true
			}
		}
	}
	return "", sp.SPAN_NONE, false
}

@(private = "file")
_fix_edit_less :: proc(a, b: diag.Fix_Edit) -> bool {
	if a.span.start != b.span.start {
		return a.span.start < b.span.start
	}
	return a.span.end < b.span.end
}

// =============================================================================
// Rule: astro/no-unused-define-vars (X14601)
// =============================================================================

@(private = "file")
_Define_Var_Entry :: struct {
	name: string,
	span: sp.Span,
	used: bool,
}

@(private = "file", require_results)
_extract_define_vars_entries :: proc(
	attrs: []astro.Attr_Item,
	out: ^[dynamic]_Define_Var_Entry,
) -> bool {
	dv: ^astro.Directive = nil
	for item in attrs {
		if dir, is_dir := item.(^astro.Directive); is_dir && dir != nil && dir.prefix == .Define_Vars {
			dv = dir
			break
		}
	}
	if dv == nil || dv.expr == nil {
		return false
	}

	obj, is_obj := _unwrap_js_expr(dv.expr).(^js_ast.Object_Expr)
	if !is_obj || obj == nil {
		return false
	}

	for prop in obj.properties {
		p, is_p := prop.(^js_ast.Object_Property)
		if !is_p || p == nil || (.Computed in p.flags) {
			continue
		}
		key_name := ""
		key_span := p.span
		#partial switch k in js_ast.object_property_key(p) {
		case ^js_ast.Ident_Name:
			if k != nil {
				key_name = k.name
				if sp.is_valid(k.span) {
					key_span = k.span
				}
			}
		case ^js_ast.String_Literal:
			if k != nil {
				key_name = string(k.value)
				if sp.is_valid(k.span) {
					key_span = k.span
				}
			}
		}
		if len(key_name) > 0 {
			_, _ = append(out, _Define_Var_Entry{name = key_name, span = key_span})
		}
	}
	return len(out^) > 0
}

@(private = "file")
_check_astro_script_define_vars :: proc(ctx: ^Web_Ctx, sc: ^astro.Script_Block) {
	entries, err := make([dynamic]_Define_Var_Entry, 0, 8, ctx.tmp_alloc)
	if err != .None {
		return
	}
	defer delete(entries)

	if !_extract_define_vars_entries(sc.attrs, &entries) {
		return
	}

	if sc.program != nil {
		_mark_used_js_ident_refs(ctx, sc.program, entries[:])
	} else if len(sc.raw) > 0 {
		_mark_used_js_idents_lexical(sc.raw, entries[:])
	}

	for &entry in entries {
		if !entry.used {
			emit_rule(
				ctx,
				.Astro_No_Unused_Define_Vars,
				entry.span,
				found = entry.name,
				hint  = "variable passed via define:vars is never referenced in this <script> block",
			)
		}
	}
}

@(private = "file")
_mark_used_js_ident_refs :: proc(
	ctx: ^Web_Ctx,
	prog: ^js_ast.Program,
	entries: []_Define_Var_Entry,
) {
	State :: struct {
		entries: []_Define_Var_Entry,
	}
	st := State{entries = entries}

	wctx: js_ast.Walk_Ctx
	js_ast.walk_ctx_init(&wctx, ctx.tmp_alloc, &st)
	defer js_ast.walk_ctx_destroy(&wctx)

	visitor := js_ast.Visitor{
		enter_node = proc(wctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) -> js_ast.Walk_Control {
			s := (^State)(wctx.user_data)
			if id, is_id := node.(^js_ast.Ident_Ref); is_id && id != nil {
				for &e in s.entries {
					if !e.used && e.name == id.name {
						e.used = true
					}
				}
			}
			return .Continue
		},
	}
	js_ast.walk_program(prog, &visitor, &wctx)
}

// Fallback comment/string-aware JS identifier scanner when Script_Block.program is nil.
@(private = "file")
_mark_used_js_idents_lexical :: proc "contextless" (src: string, entries: []_Define_Var_Entry) {
	n := len(src)
	i := 0
	for i < n {
		c := src[i]
		// Skip single-line comment.
		if c == '/' && i + 1 < n && src[i + 1] == '/' {
			i += 2
			for i < n && src[i] != '\n' {
				i += 1
			}
			continue
		}
		// Skip block comment.
		if c == '/' && i + 1 < n && src[i + 1] == '*' {
			i += 2
			for i + 1 < n && !(src[i] == '*' && src[i + 1] == '/') {
				i += 1
			}
			i = min(i + 2, n)
			continue
		}
		// Skip quoted strings.
		if c == '\'' || c == '"' {
			q := c
			i += 1
			for i < n && src[i] != q {
				if src[i] == '\\' && i + 1 < n {
					i += 2
				} else {
					i += 1
				}
			}
			if i < n {
				i += 1
			}
			continue
		}
		// Identifier token.
		if _is_js_ident_start(c) {
			start := i
			i += 1
			for i < n && _is_js_ident_continue(src[i]) {
				i += 1
			}
			word := src[start:i]
			for &e in entries {
				if !e.used && e.name == word {
					e.used = true
				}
			}
			continue
		}
		i += 1
	}
}

@(private = "file", require_results)
_is_js_ident_start :: #force_inline proc "contextless" (b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_' || b == '$'
}

@(private = "file", require_results)
_is_js_ident_continue :: #force_inline proc "contextless" (b: u8) -> bool {
	return _is_js_ident_start(b) || (b >= '0' && b <= '9')
}

@(private = "file")
_check_astro_style_define_vars :: proc(ctx: ^Web_Ctx, doc: ^astro.Document, st: ^astro.Style_Block) {
	// FP GUARD: `<style is:global define:vars={{ ... }}>` intentionally exports CSS custom
	// properties to child components and global styles outside this block.
	if st.is_global {
		return
	}

	entries, err := make([dynamic]_Define_Var_Entry, 0, 8, ctx.tmp_alloc)
	if err != .None {
		return
	}
	defer delete(entries)

	if !_extract_define_vars_entries(st.attrs, &entries) {
		return
	}

	// Astro attaches `define:vars` custom properties to the component's root elements,
	// so any `<style>` block in the component (or inline `style="..."` attribute in its template)
	// can reference `var(--<name>)`.
	for style_blk in doc.styles {
		if style_blk == nil {
			continue
		}
		if style_blk.stylesheet != nil {
			_mark_used_css_define_vars_ast(ctx, style_blk.stylesheet, entries[:])
		} else if len(style_blk.raw) > 0 {
			_mark_used_css_define_vars_lexical(style_blk.raw, entries[:])
		}
	}

	if !_all_define_vars_used(entries[:]) {
		_mark_used_css_define_vars_in_template(doc.children, entries[:], 0)
	}

	for &entry in entries {
		if !entry.used {
			emit_rule(
				ctx,
				.Astro_No_Unused_Define_Vars,
				entry.span,
				found = entry.name,
				hint  = "variable passed via define:vars is never referenced as var(--<name>) in this <style> block",
			)
		}
	}
}

@(private = "file", require_results)
_all_define_vars_used :: proc "contextless" (entries: []_Define_Var_Entry) -> bool {
	for e in entries {
		if !e.used {
			return false
		}
	}
	return true
}

@(private = "file")
_mark_used_css_define_vars_in_template :: proc "contextless" (
	nodes: []astro.Node,
	entries: []_Define_Var_Entry,
	depth: int,
) {
	if depth > MAX_ASTRO_WALK_DEPTH {
		return
	}
	for node in nodes {
		#partial switch n in node {
		case ^astro.Element:
			if n == nil {
				continue
			}
			for item in n.attrs {
				if attr, is_attr := item.(^astro.Attribute); is_attr && attr != nil && attr.name_lower == "style" {
					if len(attr.decoded_value) > 0 {
						_mark_used_css_define_vars_lexical(attr.decoded_value, entries)
					} else if len(attr.raw_value) > 0 {
						_mark_used_css_define_vars_lexical(attr.raw_value, entries)
					}
				}
			}
			if len(n.children) > 0 {
				_mark_used_css_define_vars_in_template(n.children, entries, depth + 1)
			}
		case ^astro.Component:
			if n != nil && len(n.children) > 0 {
				_mark_used_css_define_vars_in_template(n.children, entries, depth + 1)
			}
		case ^astro.Fragment:
			if n != nil && len(n.children) > 0 {
				_mark_used_css_define_vars_in_template(n.children, entries, depth + 1)
			}
		case ^astro.Slot:
			if n != nil && len(n.children) > 0 {
				_mark_used_css_define_vars_in_template(n.children, entries, depth + 1)
			}
		case ^astro.Expression:
			if n != nil && len(n.implicit_children) > 0 {
				_mark_used_css_define_vars_in_template(n.implicit_children, entries, depth + 1)
			}
		}
	}
}

@(private = "file")
_mark_used_css_define_vars_ast :: proc(
	ctx: ^Web_Ctx,
	sheet: ^css_ast.Stylesheet,
	entries: []_Define_Var_Entry,
) {
	State :: struct {
		ctx:     ^Web_Ctx,
		entries: []_Define_Var_Entry,
	}
	st := State{ctx = ctx, entries = entries}

	wctx: css_ast.Walk_Ctx
	css_ast.walk_ctx_init(&wctx, ctx.tmp_alloc, &st)
	defer css_ast.walk_ctx_destroy(&wctx)

	visitor := css_ast.Visitor{
		visit_component_value = proc(
			wctx: ^css_ast.Walk_Ctx,
			cv: ^css_ast.Component_Value,
		) -> css_ast.Walk_Control {
			s := (^State)(wctx.user_data)
			if cv == nil || cv.kind != .Dashed_Ident {
				return .Continue
			}
			ident := ""
			if .Escaped in cv.flags && cv.payload.decoded != nil {
				ident = cv.payload.decoded.text
			} else if raw, ok := slice_span(s.ctx, cv.span); ok {
				ident = raw
			}
			if len(ident) > 2 && ident[0] == '-' && ident[1] == '-' {
				var_name := ident[2:]
				for &e in s.entries {
					if !e.used && e.name == var_name {
						e.used = true
					}
				}
			}
			return .Continue
		},
	}
	css_ast.walk_stylesheet(sheet, &visitor, &wctx)
}

// Fallback comment/string-aware CSS custom-property reference scanner when Style_Block.stylesheet is nil.
@(private = "file")
_mark_used_css_define_vars_lexical :: proc "contextless" (src: string, entries: []_Define_Var_Entry) {
	n := len(src)
	i := 0
	for i < n {
		c := src[i]
		// Skip CSS block comment.
		if c == '/' && i + 1 < n && src[i + 1] == '*' {
			i += 2
			for i + 1 < n && !(src[i] == '*' && src[i + 1] == '/') {
				i += 1
			}
			i = min(i + 2, n)
			continue
		}
		// Skip CSS quoted string.
		if c == '\'' || c == '"' {
			q := c
			i += 1
			for i < n && src[i] != q {
				if src[i] == '\\' && i + 1 < n {
					i += 2
				} else {
					i += 1
				}
			}
			if i < n {
				i += 1
			}
			continue
		}
		// Match `--<ident>` not immediately followed by `:` (which would be a declaration, not a reference).
		if c == '-' && i + 1 < n && src[i + 1] == '-' {
			start := i + 2
			j := start
			for j < n && _is_css_ident_byte(src[j]) {
				j += 1
			}
			if j > start {
				k := j
				for k < n && is_ascii_ws(src[k]) {
					k += 1
				}
				if k >= n || src[k] != ':' {
					var_name := src[start:j]
					for &e in entries {
						if !e.used && e.name == var_name {
							e.used = true
						}
					}
				}
				i = j
				continue
			}
		}
		i += 1
	}
}

@(private = "file", require_results)
_is_css_ident_byte :: #force_inline proc "contextless" (b: u8) -> bool {
	return (b >= 'a' && b <= 'z') ||
		(b >= 'A' && b <= 'Z') ||
		(b >= '0' && b <= '9') ||
		b == '-' ||
		b == '_'
}
