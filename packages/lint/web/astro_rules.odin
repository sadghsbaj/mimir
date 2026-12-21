#+vet explicit-allocators
package lint_web

import js_ast "mimir:ast"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import lint_core "mimir_lint:core"
import astro "../../astro"

// =============================================================================
// Astro Rules:
// - astro/no-unused-define-vars           (X14601) — unused vars in <script>/<style define:vars={{ ... }}>
// - astro/no-non-serializable-client-prop (X14602) — non-serializable props on client:* islands
// Plus shared HTML5 & security rules on template elements/set:html, and CSS rules on <style>.
// =============================================================================

@(private = "file")
MAX_ASTRO_WALK_DEPTH :: 512

@(private = "package")
_lint_astro_doc :: proc(ctx: ^Web_Ctx, doc: ^astro.Document) {
	if doc == nil || ctx.stopped {
		return
	}

	// 1. Template walk (Astro client:* props + HTML5 rules + markup security rules).
	ids: Id_Tracker
	defer id_tracker_destroy(&ids)
	_walk_astro_nodes(ctx, doc.children, &ids, 0)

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
}

// =============================================================================
// Astro Template Walker
// =============================================================================

@(private = "file")
_walk_astro_nodes :: proc(
	ctx: ^Web_Ctx,
	nodes: []astro.Node,
	ids: ^Id_Tracker,
	depth: int,
) {
	if ctx.stopped || depth > MAX_ASTRO_WALK_DEPTH {
		return
	}

	for node in nodes {
		if ctx.stopped {
			return
		}
		#partial switch n in node {
		case ^astro.Element:
			if n == nil {
				continue
			}
			_lint_astro_element(ctx, n, ids)
			if len(n.children) > 0 {
				_walk_astro_nodes(ctx, n.children, ids, depth + 1)
			}

		case ^astro.Component:
			if n == nil {
				continue
			}
			_lint_astro_component(ctx, n)
			if len(n.children) > 0 {
				_walk_astro_nodes(ctx, n.children, ids, depth + 1)
			}

		case ^astro.Fragment:
			if n != nil && len(n.children) > 0 {
				_walk_astro_nodes(ctx, n.children, ids, depth + 1)
			}

		case ^astro.Slot:
			if n != nil {
				_check_astro_set_html_attrs(ctx, n.attrs)
				if len(n.children) > 0 {
					_walk_astro_nodes(ctx, n.children, ids, depth + 1)
				}
			}

		case ^astro.Script_Block:
			if n != nil {
				_check_astro_set_html_attrs(ctx, n.attrs)
			}

		case ^astro.Style_Block:
			if n != nil {
				_check_astro_set_html_attrs(ctx, n.attrs)
			}

		case ^astro.Expression:
			if n != nil && len(n.implicit_children) > 0 {
				_walk_astro_nodes(ctx, n.implicit_children, ids, depth + 1)
			}
		}
	}
}

@(private = "file")
_check_astro_set_html_attrs :: proc(ctx: ^Web_Ctx, attrs: []astro.Attr_Item) {
	if !lint_core.rule_enabled(ctx.rules, .Security_No_Inner_Html) || ctx.stopped {
		return
	}
	for item in attrs {
		if dir, is_dir := item.(^astro.Directive); is_dir && dir != nil && dir.prefix == .Set_Html {
			emit_rule(
				ctx,
				.Security_No_Inner_Html,
				dir.span,
				found = "set:html",
				hint  = "avoid set:html with untrusted input; sanitize HTML before injecting into the DOM",
			)
		}
	}
}

@(private = "file")
_lint_astro_element :: proc(ctx: ^Web_Ctx, elem: ^astro.Element, ids: ^Id_Tracker) {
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

		case ^astro.Directive:
			if it != nil && it.prefix == .Set_Html {
				if lint_core.rule_enabled(ctx.rules, .Security_No_Inner_Html) {
					emit_rule(
						ctx,
						.Security_No_Inner_Html,
						it.span,
						found = "set:html",
						hint  = "avoid set:html with untrusted input; sanitize HTML before injecting into the DOM",
					)
				}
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
_lint_astro_component :: proc(ctx: ^Web_Ctx, comp: ^astro.Component) {
	has_client_directive := false
	for item in comp.attrs {
		if dir, is_dir := item.(^astro.Directive); is_dir && dir != nil {
			if dir.prefix == .Client {
				has_client_directive = true
			} else if dir.prefix == .Set_Html && lint_core.rule_enabled(ctx.rules, .Security_No_Inner_Html) {
				emit_rule(
					ctx,
					.Security_No_Inner_Html,
					dir.span,
					found = "set:html",
					hint  = "avoid set:html with untrusted input; sanitize HTML before injecting into the DOM",
				)
			}
		}
	}

	// FP GUARD: Server-only Astro components (without client:*) CAN receive functions, Maps, Sets, etc.
	if !has_client_directive || !lint_core.rule_enabled(ctx.rules, .Astro_No_Non_Serializable_Client_Prop) || ctx.stopped {
		return
	}

	for item in comp.attrs {
		attr, is_attr := item.(^astro.Attribute)
		if !is_attr || attr == nil || attr.value_kind != .Expression || attr.expr == nil {
			continue
		}
		if kind_desc, bad := _classify_non_serializable_expr(attr.expr, 0); bad {
			emit_rule(
				ctx,
				.Astro_No_Non_Serializable_Client_Prop,
				attr.span,
				found = kind_desc,
				hint  = "props passed to Astro client:* island components must be serializable across the server/client boundary",
			)
		}
	}
}

@(private = "file", require_results)
_classify_non_serializable_expr :: proc "contextless" (
	expr: js_ast.Expr,
	depth: int,
) -> (desc: string, bad: bool) {
	if expr == nil || depth > 8 {
		return "", false
	}
	e := _unwrap_js_expr(expr)
	#partial switch v in e {
	case ^js_ast.Arrow_Function_Expr:
		return "arrow function", true

	case ^js_ast.Function_Node:
		return "function expression", true

	case ^js_ast.Class_Node:
		return "class expression", true

	case ^js_ast.Call_Expr:
		if v != nil {
			if id, is_id := _unwrap_js_expr(v.callee).(^js_ast.Ident_Ref); is_id && id != nil && id.name == "Symbol" {
				return "Symbol()", true
			}
		}

	case ^js_ast.New_Expr:
		if v != nil {
			if id, is_id := _unwrap_js_expr(v.callee).(^js_ast.Ident_Ref); is_id && id != nil {
				switch id.name {
				case "Map":
					return "new Map()", true
				case "Set":
					return "new Set()", true
				case "WeakMap":
					return "new WeakMap()", true
				case "WeakSet":
					return "new WeakSet()", true
				case "WeakRef":
					return "new WeakRef()", true
				case "Function":
					return "new Function()", true
				}
			}
		}

	case ^js_ast.Object_Expr:
		if v != nil {
			for prop in v.properties {
				switch p in prop {
				case ^js_ast.Object_Property:
					if p != nil {
						if d, ok := _classify_non_serializable_expr(p.value, depth + 1); ok {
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
					if d, ok := _classify_non_serializable_expr(ee, depth + 1); ok {
						return d, true
					}
				}
			}
		}
	}
	return "", false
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
