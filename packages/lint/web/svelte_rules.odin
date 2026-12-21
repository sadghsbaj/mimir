#+vet explicit-allocators
package lint_web

import js_ast "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import lint_core "mimir_lint:core"
import svelte "../../svelte"

// =============================================================================
// Svelte 5 Rules:
// - svelte/require-each-key               (X14401) — {#each} without (key)
// - svelte/no-state-mutated-in-derived    (X14402) — mutating $state/$state.raw inside $derived/$derived.by
// - svelte/no-debug-tag                   (X14403) — {@debug} with .Safe deletion fix
// - svelte/no-class-directive             (X14404) — deprecated class: directive
// - svelte/no-use-action                  (X14405) — deprecated use:action directive
// - svelte/no-document-query              (X14407) — document.querySelector*/getElement(s)By* in templates
// - svelte/no-const-tag                   (X14408) — legacy {@const} tag
// - svelte/no-reactive-template-const     (X14409) — {const x = $derived/$state(...)}
// - svelte/require-rune-in-template-let   (X14410) — {let x = non-rune}
// - svelte/no-event-directive             (X14411) — deprecated on: event directive
// - svelte/no-let-directive               (X14412) — deprecated let: slot directive
// - svelte/no-script-context-module       (X14413) — <script context="module"> with .Safe fix
// - svelte/no-legacy-slots                (X14414) — <slot>, slot="...", <svelte:fragment>, $$slots
// - svelte/no-svelte-component            (X14415) — deprecated <svelte:component>
// - svelte/no-svelte-self                 (X14416) — deprecated <svelte:self>
// - svelte/no-legacy-options              (X14417) — deprecated accessors/immutable/runes={false}
// Plus shared HTML5 & security rules on template elements/{@html}, and CSS rules on <style>.
// =============================================================================

@(private = "file")
MAX_SVELTE_WALK_DEPTH :: 512

@(private = "file")
MAX_JS_WALK_DEPTH :: 256

@(private = "package")
_lint_svelte_doc :: proc(ctx: ^Web_Ctx, doc: ^svelte.Document) {
	if doc == nil || ctx.stopped {
		return
	}

	// 0. Check deprecated `<script context="module">` on top-level script blocks.
	if lint_core.rule_enabled(ctx.rules, .Svelte_No_Script_Context_Module) && !ctx.stopped {
		_check_svelte_script_context_module(ctx, doc.module_script)
		_check_svelte_script_context_module(ctx, doc.instance_script)
		for extra in doc.extra_scripts {
			_check_svelte_script_context_module(ctx, extra)
		}
	}

	// 1. Template walk (Svelte rules + HTML5 rules + markup security rules).
	ids: Id_Tracker
	defer id_tracker_destroy(&ids)

	escan := _Template_Expr_Scanner{
		ctx                = ctx,
		check_doc_query    = lint_core.rule_enabled(ctx.rules, .Svelte_No_Document_Query),
		check_legacy_slots = lint_core.rule_enabled(ctx.rules, .Svelte_No_Legacy_Slots),
	}
	defer _template_expr_scanner_destroy(&escan)

	_walk_svelte_nodes(ctx, doc.children, &ids, &escan, false, 0)

	// 2. Runes check on <script> blocks: svelte/no-state-mutated-in-derived.
	if lint_core.rule_enabled(ctx.rules, .Svelte_No_State_Mutated_In_Derived) && !ctx.stopped {
		if doc.instance_script != nil && doc.instance_script.parsed && doc.instance_script.parse.program != nil {
			_check_svelte_script_derived_mutations(ctx, doc.instance_script.parse.program)
		}
		if doc.module_script != nil && doc.module_script.parsed && doc.module_script.parse.program != nil {
			_check_svelte_script_derived_mutations(ctx, doc.module_script.parse.program)
		}
		for extra in doc.extra_scripts {
			if extra != nil && extra.parsed && extra.parse.program != nil {
				_check_svelte_script_derived_mutations(ctx, extra.parse.program)
			}
		}
	}
}

// =============================================================================
// Svelte Template Walker
// =============================================================================

@(private = "file")
_walk_svelte_nodes :: proc(
	ctx: ^Web_Ctx,
	nodes: []svelte.Node,
	ids: ^Id_Tracker,
	escan: ^_Template_Expr_Scanner,
	parent_is_custom_el: bool,
	depth: int,
) {
	if ctx.stopped || depth > MAX_SVELTE_WALK_DEPTH {
		return
	}

	for node in nodes {
		if ctx.stopped {
			return
		}
		#partial switch n in node {
		case ^svelte.Element:
			if n == nil {
				continue
			}
			_lint_svelte_element(ctx, n, ids, escan, parent_is_custom_el)
			if len(n.children) > 0 {
				is_custom := n.namespace == .Html && _tag_has_hyphen(n.lower_tag_name)
				_walk_svelte_nodes(ctx, n.children, ids, escan, is_custom, depth + 1)
			}

		case ^svelte.Component:
			if n == nil {
				continue
			}
			_lint_svelte_common_attrs(ctx, n.attrs, escan, check_slot_attr = !parent_is_custom_el)
			if len(n.children) > 0 {
				_walk_svelte_nodes(ctx, n.children, ids, escan, false, depth + 1)
			}

		case ^svelte.Svelte_Element:
			if n == nil {
				continue
			}
			_lint_svelte_meta_element(ctx, n, escan, parent_is_custom_el)
			if len(n.children) > 0 {
				_walk_svelte_nodes(ctx, n.children, ids, escan, false, depth + 1)
			}

		case ^svelte.Slot_Element:
			if n == nil {
				continue
			}
			if lint_core.rule_enabled(ctx.rules, .Svelte_No_Legacy_Slots) {
				slot_span := n.open_span if sp.is_valid(n.open_span) else n.span
				emit_rule(
					ctx,
					.Svelte_No_Legacy_Slots,
					slot_span,
					found    = "<slot>",
					expected = "{@render children?.()}",
					hint     = "replace legacy <slot> with Svelte 5 {@render ...} and snippet props",
				)
			}
			_lint_svelte_common_attrs(ctx, n.attrs, escan, check_slot_attr = false)
			if len(n.children) > 0 {
				_walk_svelte_nodes(ctx, n.children, ids, escan, false, depth + 1)
			}

		case ^svelte.Expression_Tag:
			if n != nil {
				_scan_template_js_expr(escan, n.expr)
			}

		case ^svelte.Html_Tag:
			if n != nil {
				if lint_core.rule_enabled(ctx.rules, .Security_No_Inner_Html) {
					emit_rule(
						ctx,
						.Security_No_Inner_Html,
						n.span,
						found = "{@html ...}",
						hint  = "avoid {@html} with untrusted input; sanitize HTML before injecting into the DOM",
					)
				}
				_scan_template_js_expr(escan, n.expr)
			}

		case ^svelte.Render_Tag:
			if n != nil {
				_scan_template_js_expr(escan, n.expr)
			}

		case ^svelte.Attach_Tag:
			if n != nil {
				_scan_template_js_expr(escan, n.expr)
			}

		case ^svelte.Const_Tag:
			if n != nil {
				if n.is_legacy_at_const {
					if lint_core.rule_enabled(ctx.rules, .Svelte_No_Const_Tag) {
						emit_rule(
							ctx,
							.Svelte_No_Const_Tag,
							n.span,
							found    = "{@const ...}",
							expected = "{let x = $derived(...)} or {const x = ...}",
							hint     = "replace legacy {@const} tag with {let x = $derived(...)} for reactive values or {const x = ...} for static one-time values",
						)
					}
				} else if lint_core.rule_enabled(ctx.rules, .Svelte_No_Reactive_Template_Const) {
					_check_reactive_template_const(ctx, n)
				}
				_scan_template_var_decl(escan, n.decl)
			}

		case ^svelte.Let_Tag:
			if n != nil {
				if lint_core.rule_enabled(ctx.rules, .Svelte_Require_Rune_In_Template_Let) {
					_check_require_rune_in_template_let(ctx, n)
				}
				_scan_template_var_decl(escan, n.decl)
			}

		case ^svelte.Debug_Tag:
			if n != nil && lint_core.rule_enabled(ctx.rules, .Svelte_No_Debug_Tag) {
				emit_rule(
					ctx,
					.Svelte_No_Debug_Tag,
					n.span,
					found      = "{@debug}",
					hint       = "remove {@debug} tag before shipping",
					fix_edit   = diag.Fix_Edit{span = n.span, replacement = ""},
					has_fix    = sp.is_valid(n.span),
					fix_safety = .Safe,
				)
			}

		case ^svelte.Each_Block:
			if n == nil {
				continue
			}
			if !n.has_key && lint_core.rule_enabled(ctx.rules, .Svelte_Require_Each_Key) {
				diag_span := _each_header_span(n)
				emit_rule(
					ctx,
					.Svelte_Require_Each_Key,
					diag_span,
					found    = "{#each ...}",
					expected = "{#each items as item (item.id)}",
					hint     = "provide a unique (key) expression in {#each} for stable DOM reconciliation",
				)
			}
			_scan_template_js_expr(escan, n.expr)
			_scan_template_js_expr(escan, n.key_expr)
			branches := [2][]svelte.Node{n.body, n.fallback}
			_walk_svelte_exclusive_branches(ctx, branches[:], ids, escan, parent_is_custom_el, depth + 1)

		case ^svelte.If_Block:
			if n == nil {
				continue
			}
			_scan_template_js_expr(escan, n.test)
			branches := [2][]svelte.Node{n.consequent, n.alternate}
			_walk_svelte_exclusive_branches(ctx, branches[:], ids, escan, parent_is_custom_el, depth + 1)

		case ^svelte.Await_Block:
			if n == nil {
				continue
			}
			_scan_template_js_expr(escan, n.expr)
			branches := [3][]svelte.Node{n.pending, n.then_body, n.catch_body}
			_walk_svelte_exclusive_branches(ctx, branches[:], ids, escan, parent_is_custom_el, depth + 1)

		case ^svelte.Key_Block:
			if n != nil {
				_scan_template_js_expr(escan, n.expr)
				if len(n.body) > 0 {
					_walk_svelte_nodes(ctx, n.body, ids, escan, parent_is_custom_el, depth + 1)
				}
			}

		case ^svelte.Snippet_Block:
			if n != nil && len(n.body) > 0 {
				_walk_svelte_nodes(ctx, n.body, ids, escan, false, depth + 1)
			}
		}
	}
}

// Walk mutually exclusive Svelte template branches ({#if}/{:else}, {#await}/{:then}/{:catch}, {#each}/{:else})
// so identical static `id="..."` attributes in sibling branches do not trigger html/no-duplicate-id,
// while duplicates against outer siblings (before or after the block) or within the same branch are still caught.
@(private = "file")
_walk_svelte_exclusive_branches :: proc(
	ctx: ^Web_Ctx,
	branches: [][]svelte.Node,
	ids: ^Id_Tracker,
	escan: ^_Template_Expr_Scanner,
	parent_is_custom_el: bool,
	depth: int,
) {
	non_empty := 0
	only_idx := -1
	for b, idx in branches {
		if len(b) > 0 {
			non_empty += 1
			only_idx = idx
		}
	}
	if non_empty == 0 {
		return
	}
	if non_empty == 1 {
		_walk_svelte_nodes(ctx, branches[only_idx], ids, escan, parent_is_custom_el, depth)
		return
	}

	base_len := id_tracker_len(ids)
	union_ids: [dynamic]Id_Entry
	union_inited := false
	defer if union_inited {
		delete(union_ids)
	}

	for b in branches {
		if ctx.stopped {
			return
		}
		if len(b) == 0 {
			continue
		}
		_walk_svelte_nodes(ctx, b, ids, escan, parent_is_custom_el, depth)
		if id_tracker_len(ids) > base_len {
			id_tracker_copy_from(ctx, ids, base_len, &union_ids, &union_inited)
			id_tracker_rewind(ids, base_len)
		}
	}

	if union_inited {
		for entry in union_ids {
			id_tracker_record_no_diag(ctx, ids, entry)
		}
	}
}

@(private = "file", require_results)
_each_header_span :: proc "contextless" (n: ^svelte.Each_Block) -> sp.Span {
	end := n.span.start
	if sp.is_valid(n.expr_span) && n.expr_span.end > end {
		end = n.expr_span.end
	}
	if sp.is_valid(n.binding_span) && n.binding_span.end > end {
		end = n.binding_span.end
	}
	if sp.is_valid(n.index_span) && n.index_span.end > end {
		end = n.index_span.end
	}
	if sp.is_valid(n.span) && end > n.span.start && end <= n.span.end {
		return sp.from_bounds(n.span.start, end)
	}
	return n.expr_span if sp.is_valid(n.expr_span) else n.span
}

// Extract static text value of a Svelte attribute (returns ("", false) for empty/dynamic attrs).
@(private = "file", require_results)
_svelte_attr_static_value :: proc "contextless" (attr: ^svelte.Attribute) -> (string, bool) {
	if attr == nil || !attr.has_value || attr.is_shorthand || len(attr.parts) != 1 {
		return "", false
	}
	if txt, is_txt := attr.parts[0].(^svelte.Text); is_txt && txt != nil {
		return txt.value, true
	}
	return "", false
}

// Extract leading static text or static string-literal expression for URL security checks.
@(private = "file", require_results)
_svelte_attr_url_prefix :: proc "contextless" (attr: ^svelte.Attribute) -> (string, bool) {
	if attr == nil || !attr.has_value || len(attr.parts) == 0 {
		return "", false
	}
	switch p in attr.parts[0] {
	case ^svelte.Text:
		if p != nil {
			return p.value, true
		}
	case ^svelte.Expression_Tag:
		if p != nil && p.expr != nil {
			return _extract_static_js_string_prefix(p.expr)
		}
	}
	return "", false
}

@(private = "file")
_lint_svelte_element :: proc(
	ctx: ^Web_Ctx,
	elem: ^svelte.Element,
	ids: ^Id_Tracker,
	escan: ^_Template_Expr_Scanner,
	parent_is_custom_el: bool,
) {
	is_img := elem.namespace == .Html && elem.lower_tag_name == "img"
	is_link := elem.namespace == .Html && (elem.lower_tag_name == "a" || elem.lower_tag_name == "area")

	has_spread := false
	has_alt := false
	is_decorative := false

	has_target_blank := false
	target_span := sp.SPAN_NONE
	has_rel := false
	rel_safe := false

	for item in elem.attrs {
		switch it in item {
		case ^svelte.Spread_Attr:
			has_spread = true
			if it != nil {
				_scan_template_js_expr(escan, it.expr)
			}

		case ^svelte.Directive:
			if it == nil {
				continue
			}
			_check_svelte_directive(ctx, it)
			_scan_svelte_directive_exprs(escan, it)

		case ^svelte.Attach_Tag:
			if it != nil {
				_scan_template_js_expr(escan, it.expr)
			}

		case ^svelte.Attribute:
			if it == nil {
				continue
			}
			name := it.lower_name

			// 0. svelte/no-legacy-slots (`slot="..."` attribute, skipping native custom-element children).
			if name == "slot" && !parent_is_custom_el && lint_core.rule_enabled(ctx.rules, .Svelte_No_Legacy_Slots) {
				emit_rule(
					ctx,
					.Svelte_No_Legacy_Slots,
					it.span,
					found    = "slot",
					expected = "{#snippet name()}",
					hint     = "replace legacy slot=\"...\" attribute with Svelte 5 {#snippet ...}",
				)
			}

			// Scan any dynamic `{expr}` parts inside the attribute value.
			_scan_svelte_attr_parts(escan, it.parts)

			// 1. html/no-duplicate-id (static non-empty id only).
			if name == "id" {
				if static_id, ok := _svelte_attr_static_value(it); ok && len(static_id) > 0 {
					id_tracker_check(ctx, ids, static_id, it.span)
				}
			}

			// 2. security/no-unsafe-href
			if is_url_sink_attr(name) {
				if url_val, ok := _svelte_attr_url_prefix(it); ok {
					target := it.value_span if sp.is_valid(it.value_span) else it.span
					check_unsafe_href_value(ctx, name, url_val, target)
				}
			}

			// 3. html/require-img-alt
			if is_img {
				if name == "alt" {
					has_alt = true
				} else if name == "aria-hidden" {
					if val, ok := _svelte_attr_static_value(it); ok && ascii_ieq(ascii_trim_space(val), "true") {
						is_decorative = true
					}
				} else if name == "role" {
					if val, ok := _svelte_attr_static_value(it); ok && is_decorative_role(val) {
						is_decorative = true
					}
				}
			}

			// 4. security/no-target-blank
			if is_link {
				if name == "target" {
					if val, ok := _svelte_attr_static_value(it); ok && ascii_ieq(ascii_trim_space(val), "_blank") {
						has_target_blank = true
						target_span = it.span
					}
				} else if name == "rel" {
					has_rel = true
					if val, ok := _svelte_attr_static_value(it); ok {
						if rel_has_noopener_or_noreferrer(val) {
							rel_safe = true
						}
					} else if it.has_value {
						// Dynamic rel expression: skip to avoid false positive.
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

@(private = "file")
_lint_svelte_common_attrs :: proc(
	ctx: ^Web_Ctx,
	attrs: []svelte.Attr_Item,
	escan: ^_Template_Expr_Scanner,
	check_slot_attr: bool,
) {
	for item in attrs {
		if ctx.stopped {
			return
		}
		switch it in item {
		case ^svelte.Attribute:
			if it == nil {
				continue
			}
			if check_slot_attr && it.lower_name == "slot" && lint_core.rule_enabled(ctx.rules, .Svelte_No_Legacy_Slots) {
				emit_rule(
					ctx,
					.Svelte_No_Legacy_Slots,
					it.span,
					found    = "slot",
					expected = "{#snippet name()}",
					hint     = "replace legacy slot=\"...\" attribute with Svelte 5 {#snippet ...}",
				)
			}
			_scan_svelte_attr_parts(escan, it.parts)

		case ^svelte.Directive:
			if it == nil {
				continue
			}
			_check_svelte_directive(ctx, it)
			_scan_svelte_directive_exprs(escan, it)

		case ^svelte.Spread_Attr:
			if it != nil {
				_scan_template_js_expr(escan, it.expr)
			}

		case ^svelte.Attach_Tag:
			if it != nil {
				_scan_template_js_expr(escan, it.expr)
			}
		}
	}
}

@(private = "file")
_lint_svelte_meta_element :: proc(
	ctx: ^Web_Ctx,
	elem: ^svelte.Svelte_Element,
	escan: ^_Template_Expr_Scanner,
	parent_is_custom_el: bool,
) {
	diag_span := elem.open_span if sp.is_valid(elem.open_span) else elem.span
	#partial switch elem.element_kind {
	case .Fragment:
		if lint_core.rule_enabled(ctx.rules, .Svelte_No_Legacy_Slots) {
			emit_rule(
				ctx,
				.Svelte_No_Legacy_Slots,
				diag_span,
				found    = "<svelte:fragment>",
				expected = "{#snippet name()}",
				hint     = "replace legacy <svelte:fragment> with Svelte 5 {#snippet ...}",
			)
		}
	case .Component:
		if lint_core.rule_enabled(ctx.rules, .Svelte_No_Svelte_Component) {
			emit_rule(
				ctx,
				.Svelte_No_Svelte_Component,
				diag_span,
				found    = "<svelte:component>",
				expected = "<Component />",
				hint     = "replace deprecated <svelte:component this={Comp} /> with dynamic component tag <Comp />",
			)
		}
	case .Self:
		if lint_core.rule_enabled(ctx.rules, .Svelte_No_Svelte_Self) {
			emit_rule(
				ctx,
				.Svelte_No_Svelte_Self,
				diag_span,
				found    = "<svelte:self>",
				expected = "import Self from './Self.svelte'",
				hint     = "replace deprecated <svelte:self /> by importing the component directly",
			)
		}
	case .Options:
		_check_svelte_legacy_options(ctx, elem)
	}

	// Avoid double-reporting slot="..." on <svelte:fragment>; still check directives & expressions.
	_lint_svelte_common_attrs(ctx, elem.attrs, escan, check_slot_attr = !parent_is_custom_el && elem.element_kind != .Fragment)
}

@(private = "file")
_check_svelte_directive :: proc(ctx: ^Web_Ctx, dir: ^svelte.Directive) {
	if dir == nil || ctx.stopped {
		return
	}
	#partial switch dir.kind {
	case .Class:
		if lint_core.rule_enabled(ctx.rules, .Svelte_No_Class_Directive) {
			emit_rule(
				ctx,
				.Svelte_No_Class_Directive,
				dir.span,
				found    = dir.name if len(dir.name) > 0 else "class:",
				expected = "class={{ ... }} or class={[...]}",
				hint     = "replace deprecated class: directive with class object or array syntax",
			)
		}
	case .Use:
		if lint_core.rule_enabled(ctx.rules, .Svelte_No_Use_Action) {
			emit_rule(
				ctx,
				.Svelte_No_Use_Action,
				dir.span,
				found    = dir.name if len(dir.name) > 0 else "use:",
				expected = "{@attach ...}",
				hint     = "replace deprecated use:action directive with Svelte 5 {@attach ...} attachment",
			)
		}
	case .On:
		if lint_core.rule_enabled(ctx.rules, .Svelte_No_Event_Directive) {
			emit_rule(
				ctx,
				.Svelte_No_Event_Directive,
				dir.span,
				found    = dir.name if len(dir.name) > 0 else "on:",
				expected = "on<event>={...}",
				hint     = "replace deprecated on: event directive with event attribute (e.g. onclick={...}), callback prop, or on() from 'svelte/events'",
			)
		}
	case .Let:
		if lint_core.rule_enabled(ctx.rules, .Svelte_No_Let_Directive) {
			emit_rule(
				ctx,
				.Svelte_No_Let_Directive,
				dir.span,
				found    = dir.name if len(dir.name) > 0 else "let:",
				expected = "{#snippet name(param)}",
				hint     = "replace deprecated let: directive with {#snippet ...} parameters",
			)
		}
	}
}

// =============================================================================
// Rule: svelte/no-script-context-module (X14413, .Safe fix)
// =============================================================================

@(private = "file")
_check_svelte_script_context_module :: proc(ctx: ^Web_Ctx, blk: ^svelte.Script_Block) {
	if blk == nil || ctx.stopped || len(blk.attrs) == 0 {
		return
	}
	has_module_attr := false
	for item in blk.attrs {
		if attr, ok := item.(^svelte.Attribute); ok && attr != nil && attr.lower_name == "module" {
			has_module_attr = true
			break
		}
	}
	for item in blk.attrs {
		attr, ok := item.(^svelte.Attribute)
		if !ok || attr == nil || attr.lower_name != "context" {
			continue
		}
		if val, has_val := _svelte_attr_static_value(attr); has_val && val == "module" {
			emit_rule(
				ctx,
				.Svelte_No_Script_Context_Module,
				attr.span,
				found      = "context=\"module\"",
				expected   = "module",
				hint       = "use <script module> instead of deprecated <script context=\"module\">",
				fix_edit   = diag.Fix_Edit{span = attr.span, replacement = "module"},
				has_fix    = sp.is_valid(attr.span) && !has_module_attr,
				fix_safety = .Safe,
			)
		}
	}
}

// =============================================================================
// Rules: svelte/no-reactive-template-const (X14409) & svelte/require-rune-in-template-let (X14410)
// =============================================================================

@(private = "file", require_results)
_classify_template_reactive_rune :: proc "contextless" (init: js_ast.Expr) -> (svelte.Rune_Kind, bool) {
	if init == nil {
		return .None, false
	}
	expr := _unwrap_js_expr(init)
	call, is_call := expr.(^js_ast.Call_Expr)
	if !is_call || call == nil {
		return .None, false
	}
	kind := svelte.classify_rune_call(call)
	#partial switch kind {
	case .Derived, .Derived_By, .State, .State_Raw:
		return kind, true
	}
	return .None, false
}

@(private = "file")
_check_reactive_template_const :: proc(ctx: ^Web_Ctx, tag: ^svelte.Const_Tag) {
	if tag == nil || tag.is_legacy_at_const || tag.decl == nil {
		return
	}
	multi := len(tag.decl.declarations) > 1
	for &vd in tag.decl.declarations {
		if kind, is_reactive := _classify_template_reactive_rune(vd.init); is_reactive {
			diag_span := vd.span if (multi && sp.is_valid(vd.span)) else tag.span
			emit_rule(
				ctx,
				.Svelte_No_Reactive_Template_Const,
				diag_span,
				found    = svelte.rune_kind_name(kind),
				expected = "{let ...}",
				hint     = "reactive runes ($derived/$state) must use {let ...} instead of {const ...}; reactive updates break in {const}",
			)
		}
	}
}

@(private = "file")
_check_require_rune_in_template_let :: proc(ctx: ^Web_Ctx, tag: ^svelte.Let_Tag) {
	if tag == nil || tag.decl == nil {
		return
	}
	multi := len(tag.decl.declarations) > 1
	for &vd in tag.decl.declarations {
		if _, is_reactive := _classify_template_reactive_rune(vd.init); !is_reactive {
			diag_span := vd.span if (multi && sp.is_valid(vd.span)) else tag.span
			emit_rule(
				ctx,
				.Svelte_Require_Rune_In_Template_Let,
				diag_span,
				found    = "{let ...}",
				expected = "{let x = $derived(...)} or {const x = ...}",
				hint     = "template {let} without $derived/$state evaluates only once at mount; wrap in $derived(...)/$state(...) or use {const ...}",
			)
		}
	}
}

// =============================================================================
// Rule: svelte/no-legacy-options (X14417)
// =============================================================================

@(private = "file")
_check_svelte_legacy_options :: proc(ctx: ^Web_Ctx, elem: ^svelte.Svelte_Element) {
	if elem == nil || !lint_core.rule_enabled(ctx.rules, .Svelte_No_Legacy_Options) {
		return
	}
	for item in elem.attrs {
		attr, ok := item.(^svelte.Attribute)
		if !ok || attr == nil || attr.is_duplicate {
			continue
		}
		switch attr.lower_name {
		case "accessors":
			emit_rule(
				ctx,
				.Svelte_No_Legacy_Options,
				attr.span,
				found = "accessors",
				hint  = "accessors option is deprecated in Svelte 5 runes mode",
			)
		case "immutable":
			emit_rule(
				ctx,
				.Svelte_No_Legacy_Options,
				attr.span,
				found = "immutable",
				hint  = "immutable option is deprecated in Svelte 5; $state provides fine-grained reactivity",
			)
		case "runes":
			if _svelte_attr_is_static_false(attr) {
				emit_rule(
					ctx,
					.Svelte_No_Legacy_Options,
					attr.span,
					found    = "runes={false}",
					expected = "runes={true} or omit runes option",
					hint     = "runes={false} legacy mode is deprecated; migrate component to Svelte 5 runes",
				)
			}
		}
	}
}

@(private = "file", require_results)
_svelte_attr_is_static_false :: proc "contextless" (attr: ^svelte.Attribute) -> bool {
	if attr == nil || !attr.has_value || len(attr.parts) != 1 {
		return false
	}
	switch p in attr.parts[0] {
	case ^svelte.Expression_Tag:
		if p != nil && p.expr != nil {
			if bl, is_bl := _unwrap_js_expr(p.expr).(^js_ast.Boolean_Literal); is_bl && bl != nil {
				return !bl.value
			}
		}
	case ^svelte.Text:
		if p != nil {
			return ascii_ieq(ascii_trim_space(p.value), "false")
		}
	}
	return false
}

@(private = "file", require_results)
_tag_has_hyphen :: #force_inline proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == '-' {
			return true
		}
	}
	return false
}

// =============================================================================
// Template JS Expression Scanner:
// - svelte/no-document-query (X14407) in template expressions
// - svelte/no-legacy-slots   (X14414) `$$slots` identifier in template expressions
// =============================================================================

@(private = "file")
_Template_Expr_Scanner :: struct {
	ctx:                ^Web_Ctx,
	wctx:               js_ast.Walk_Ctx,
	wctx_inited:        bool,
	check_doc_query:    bool,
	check_legacy_slots: bool,
}

@(private = "file")
_template_expr_scanner_destroy :: proc(escan: ^_Template_Expr_Scanner) {
	if escan.wctx_inited {
		js_ast.walk_ctx_destroy(&escan.wctx)
		escan.wctx_inited = false
	}
}

@(private = "file")
_scan_svelte_attr_parts :: proc(escan: ^_Template_Expr_Scanner, parts: []svelte.Attribute_Part) {
	if (!escan.check_doc_query && !escan.check_legacy_slots) || escan.ctx.stopped {
		return
	}
	for p in parts {
		if et, ok := p.(^svelte.Expression_Tag); ok && et != nil {
			_scan_template_js_expr(escan, et.expr)
		}
	}
}

@(private = "file")
_scan_svelte_directive_exprs :: proc(escan: ^_Template_Expr_Scanner, dir: ^svelte.Directive) {
	if dir == nil || (!escan.check_doc_query && !escan.check_legacy_slots) || escan.ctx.stopped {
		return
	}
	if dir.expr != nil {
		_scan_template_js_expr(escan, dir.expr)
	} else if len(dir.parts) > 0 {
		_scan_svelte_attr_parts(escan, dir.parts)
	}
}

@(private = "file")
_scan_template_var_decl :: proc(escan: ^_Template_Expr_Scanner, decl: ^js_ast.Variable_Declaration) {
	if decl == nil || (!escan.check_doc_query && !escan.check_legacy_slots) || escan.ctx.stopped {
		return
	}
	for &vd in decl.declarations {
		if vd.init != nil {
			_scan_template_js_expr(escan, vd.init)
		}
	}
}

@(private = "file")
_scan_template_js_expr :: proc(escan: ^_Template_Expr_Scanner, expr: js_ast.Expr) {
	if expr == nil || (!escan.check_doc_query && !escan.check_legacy_slots) || escan.ctx.stopped {
		return
	}
	if !escan.wctx_inited {
		js_ast.walk_ctx_init(&escan.wctx, escan.ctx.tmp_alloc, escan)
		escan.wctx_inited = true
	}
	v := js_ast.Visitor{
		enter_node = _template_js_expr_enter,
	}
	js_ast.walk_expr(expr, &v, &escan.wctx)
}

@(private = "file")
_template_js_expr_enter :: proc(wctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) -> js_ast.Walk_Control {
	escan := (^_Template_Expr_Scanner)(wctx.user_data)
	if escan == nil || escan.ctx.stopped {
		return .Stop
	}

	#partial switch n in node {
	case ^js_ast.Call_Expr:
		if escan.check_doc_query && n != nil {
			if found_label, ok := _match_document_query_call(n, wctx); ok {
				emit_rule(
					escan.ctx,
					.Svelte_No_Document_Query,
					n.span,
					found    = found_label,
					expected = "bind:this or {@attach ...}",
					hint     = "avoid direct document DOM queries in Svelte components; use bind:this, {@attach ...}, or element parameters",
				)
			}
		}

	case ^js_ast.Ident_Ref:
		if escan.check_legacy_slots && n != nil && n.name == "$$slots" {
			if !_is_ident_shadowed_in_walk_ctx(wctx, "$$slots") {
				emit_rule(
					escan.ctx,
					.Svelte_No_Legacy_Slots,
					n.span,
					found    = "$$slots",
					expected = "snippet props via $props()",
					hint     = "replace legacy $$slots with optional snippet props from $props()",
				)
			}
		}
	}

	return .Continue
}

@(private = "file", require_results)
_match_document_query_call :: proc "contextless" (
	call: ^js_ast.Call_Expr,
	wctx: ^js_ast.Walk_Ctx,
) -> (string, bool) {
	if call == nil || call.callee == nil {
		return "", false
	}
	callee := _unwrap_js_expr(call.callee)
	obj: js_ast.Expr = nil
	method := ""

	#partial switch c in callee {
	case ^js_ast.Static_Member_Expr:
		if c == nil {
			return "", false
		}
		obj = c.object
		method = c.property.name
	case ^js_ast.Computed_Member_Expr:
		if c == nil {
			return "", false
		}
		if sl, is_sl := _unwrap_js_expr(c.expression).(^js_ast.String_Literal); is_sl && sl != nil {
			obj = c.object
			method = string(sl.value)
		} else {
			return "", false
		}
	case:
		return "", false
	}

	found_label := ""
	switch method {
	case "querySelector":
		found_label = "document.querySelector"
	case "querySelectorAll":
		found_label = "document.querySelectorAll"
	case "getElementById":
		found_label = "document.getElementById"
	case "getElementsByClassName":
		found_label = "document.getElementsByClassName"
	case "getElementsByTagName":
		found_label = "document.getElementsByTagName"
	case:
		return "", false
	}

	obj_u := _unwrap_js_expr(obj)
	#partial switch o in obj_u {
	case ^js_ast.Ident_Ref:
		if o != nil && o.name == "document" && !_is_ident_shadowed_in_walk_ctx(wctx, "document") {
			return found_label, true
		}
	case ^js_ast.Static_Member_Expr:
		if o != nil && o.property.name == "document" {
			if base_id, is_id := _unwrap_js_expr(o.object).(^js_ast.Ident_Ref); is_id && base_id != nil {
				if (base_id.name == "window" || base_id.name == "globalThis") &&
				   !_is_ident_shadowed_in_walk_ctx(wctx, base_id.name) {
					return found_label, true
				}
			}
		}
	}

	return "", false
}

// Cold-path shadowing check for template JS expressions (e.g. `(document) => document.getElementById('x')`).
@(private = "file", require_results)
_is_ident_shadowed_in_walk_ctx :: proc "contextless" (wctx: ^js_ast.Walk_Ctx, name: string) -> bool {
	if wctx == nil {
		return false
	}
	for lvl := 0; ; lvl += 1 {
		anc, ok := js_ast.walk_ctx_ancestor(wctx, lvl)
		if !ok {
			return false
		}
		#partial switch a in anc {
		case ^js_ast.Arrow_Function_Expr:
			if a != nil && _formal_params_bind_name(a.params, name) {
				return true
			}
		case ^js_ast.Function_Node:
			if a != nil {
				if (a.name != nil && a.name.name == name) || _formal_params_bind_name(a.params, name) {
					return true
				}
			}
		case ^js_ast.Block_Stmt:
			if a != nil && _stmts_bind_name(a.body, name) {
				return true
			}
		case ^js_ast.Function_Body:
			if a != nil && _stmts_bind_name(a.statements, name) {
				return true
			}
		}
	}
}

@(private = "file", require_results)
_formal_params_bind_name :: proc "contextless" (params: ^js_ast.Formal_Parameters, name: string) -> bool {
	if params == nil {
		return false
	}
	for &item in params.items {
		if _pattern_binds_name(item.pattern, name, 0) {
			return true
		}
	}
	if params.rest != nil && params.rest.rest != nil {
		return _pattern_binds_name(params.rest.rest.argument, name, 0)
	}
	return false
}

@(private = "file", require_results)
_stmts_bind_name :: proc "contextless" (stmts: []js_ast.Stmt, name: string) -> bool {
	for stmt in stmts {
		#partial switch s in stmt {
		case ^js_ast.Variable_Declaration:
			if s != nil {
				for &vd in s.declarations {
					if _pattern_binds_name(vd.binding, name, 0) {
						return true
					}
				}
			}
		case ^js_ast.Function_Node:
			if s != nil && s.name != nil && s.name.name == name {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_pattern_binds_name :: proc "contextless" (pat: js_ast.Binding_Pattern, name: string, depth: int) -> bool {
	if pat == nil || depth > 32 {
		return false
	}
	#partial switch p in pat {
	case ^js_ast.Binding_Ident:
		return p != nil && p.name == name
	case ^js_ast.Assignment_Pattern:
		return p != nil && _pattern_binds_name(p.left, name, depth + 1)
	case ^js_ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				if _pattern_binds_name(prop.value, name, depth + 1) {
					return true
				}
			}
			if p.rest != nil {
				return _pattern_binds_name(p.rest.argument, name, depth + 1)
			}
		}
	case ^js_ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(js_ast.Binding_Pattern); ok && _pattern_binds_name(bp, name, depth + 1) {
					return true
				}
			}
			if p.rest != nil {
				return _pattern_binds_name(p.rest.argument, name, depth + 1)
			}
		}
	}
	return false
}

// =============================================================================
// Rule: svelte/no-state-mutated-in-derived (X14402)
// =============================================================================

@(private = "file")
_State_Set :: struct {
	inline_names:    [32]string,
	inline_len:      int,
	overflow:        [dynamic]string,
	overflow_inited: bool,
}

@(private = "file")
_state_set_destroy :: proc(s: ^_State_Set) {
	if s.overflow_inited {
		delete(s.overflow)
		s.overflow_inited = false
	}
}

@(private = "file")
_state_set_add :: proc(ctx: ^Web_Ctx, s: ^_State_Set, name: string) {
	if len(name) == 0 || _state_set_has(s, name) {
		return
	}
	if s.inline_len < len(s.inline_names) {
		s.inline_names[s.inline_len] = name
		s.inline_len += 1
		return
	}
	if !s.overflow_inited {
		buf, err := make([dynamic]string, 0, 16, ctx.tmp_alloc)
		if err != .None {
			return
		}
		s.overflow = buf
		s.overflow_inited = true
	}
	_, _ = append(&s.overflow, name)
}

@(private = "file", require_results)
_state_set_has :: proc "contextless" (s: ^_State_Set, name: string) -> bool {
	for i in 0 ..< s.inline_len {
		if s.inline_names[i] == name {
			return true
		}
	}
	if s.overflow_inited {
		for n in s.overflow {
			if n == name {
				return true
			}
		}
	}
	return false
}

@(private = "file")
_Derived_Walker :: struct {
	ctx:         ^Web_Ctx,
	state_vars:  ^_State_Set,
	locals:      [dynamic]string,
}

@(private = "file")
_check_svelte_script_derived_mutations :: proc(ctx: ^Web_Ctx, prog: ^js_ast.Program) {
	if prog == nil || len(prog.body) == 0 {
		return
	}

	// Pass 1: collect all variables declared with `$state(...)` or `$state.raw(...)`.
	state_vars: _State_Set
	defer _state_set_destroy(&state_vars)

	_collect_state_vars_in_stmts(ctx, prog.body, &state_vars, 0)
	if state_vars.inline_len == 0 {
		return
	}

	// Pass 2: find all `$derived(...)` and `$derived.by(...)` calls and inspect their bodies.
	locals, l_err := make([dynamic]string, 0, 16, ctx.tmp_alloc)
	if l_err != .None {
		return
	}

	dw := _Derived_Walker{
		ctx        = ctx,
		state_vars = &state_vars,
		locals     = locals,
	}
	defer delete(dw.locals)

	wctx: js_ast.Walk_Ctx
	js_ast.walk_ctx_init(&wctx, ctx.tmp_alloc, &dw)
	defer js_ast.walk_ctx_destroy(&wctx)

	visitor := js_ast.Visitor{
		enter_node = _find_derived_enter,
	}
	js_ast.walk_program(prog, &visitor, &wctx)
}

@(private = "file")
_find_derived_enter :: proc(wctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) -> js_ast.Walk_Control {
	dw := (^_Derived_Walker)(wctx.user_data)
	if dw == nil || dw.ctx.stopped {
		return .Stop
	}

	call, is_call := node.(^js_ast.Call_Expr)
	if !is_call || call == nil || len(call.arguments) == 0 {
		return .Continue
	}

	kind := svelte.classify_rune_call(call)
	if kind != .Derived && kind != .Derived_By {
		return .Continue
	}

	arg0, arg0_ok := js_ast.argument_as_expr(call.arguments[0])
	if !arg0_ok || arg0 == nil {
		return .Continue
	}

	clear(&dw.locals)
	if kind == .Derived_By {
		inner := _unwrap_js_expr(arg0)
		#partial switch fn in inner {
		case ^js_ast.Arrow_Function_Expr:
			if fn != nil {
				base := len(dw.locals)
				_push_formal_params(dw, fn.params)
				switch body in fn.body {
				case ^js_ast.Function_Body:
					if body != nil {
						_scan_derived_stmts(dw, body.statements, 0)
					}
				case js_ast.Expr:
					_scan_derived_expr(dw, body, 0)
				}
				resize(&dw.locals, base)
			}
		case ^js_ast.Function_Node:
			if fn != nil {
				base := len(dw.locals)
				if fn.name != nil {
					_, _ = append(&dw.locals, fn.name.name)
				}
				_push_formal_params(dw, fn.params)
				if fn.body != nil {
					_scan_derived_stmts(dw, fn.body.statements, 0)
				}
				resize(&dw.locals, base)
			}
		case:
			_scan_derived_expr(dw, arg0, 0)
		}
	} else {
		_scan_derived_expr(dw, arg0, 0)
	}

	return .Skip_Children
}

@(private = "file")
_collect_state_vars_in_stmts :: proc(
	ctx: ^Web_Ctx,
	stmts: []js_ast.Stmt,
	out: ^_State_Set,
	depth: int,
) {
	if depth > MAX_JS_WALK_DEPTH {
		return
	}
	for stmt in stmts {
		#partial switch s in stmt {
		case ^js_ast.Variable_Declaration:
			if s == nil {
				continue
			}
			for &decl in s.declarations {
				if _is_state_rune_init(decl.init) {
					_collect_binding_names(ctx, decl.binding, out, 0)
				}
			}
		case ^js_ast.Export_Declaration:
			if s != nil {
				if vd, is_vd := s.declaration.(^js_ast.Variable_Declaration); is_vd && vd != nil {
					for &decl in vd.declarations {
						if _is_state_rune_init(decl.init) {
							_collect_binding_names(ctx, decl.binding, out, 0)
						}
					}
				}
			}
		case ^js_ast.Block_Stmt:
			if s != nil {
				_collect_state_vars_in_stmts(ctx, s.body, out, depth + 1)
			}
		}
	}
}

@(private = "file", require_results)
_is_state_rune_init :: proc "contextless" (init: js_ast.Expr) -> bool {
	expr := _unwrap_js_expr(init)
	call, is_call := expr.(^js_ast.Call_Expr)
	if !is_call || call == nil {
		return false
	}
	kind := svelte.classify_rune_call(call)
	return kind == .State || kind == .State_Raw
}

@(private = "file")
_collect_binding_names :: proc(
	ctx: ^Web_Ctx,
	pat: js_ast.Binding_Pattern,
	out: ^_State_Set,
	depth: int,
) {
	if pat == nil || depth > 32 {
		return
	}
	#partial switch p in pat {
	case ^js_ast.Binding_Ident:
		if p != nil {
			_state_set_add(ctx, out, p.name)
		}
	case ^js_ast.Assignment_Pattern:
		if p != nil {
			_collect_binding_names(ctx, p.left, out, depth + 1)
		}
	case ^js_ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				_collect_binding_names(ctx, prop.value, out, depth + 1)
			}
			if p.rest != nil {
				_collect_binding_names(ctx, p.rest.argument, out, depth + 1)
			}
		}
	case ^js_ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(js_ast.Binding_Pattern); ok {
					_collect_binding_names(ctx, bp, out, depth + 1)
				}
			}
			if p.rest != nil {
				_collect_binding_names(ctx, p.rest.argument, out, depth + 1)
			}
		}
	}
}

@(private = "file")
_push_binding_locals :: proc(dw: ^_Derived_Walker, pat: js_ast.Binding_Pattern, depth: int = 0) {
	if pat == nil || depth > 32 {
		return
	}
	#partial switch p in pat {
	case ^js_ast.Binding_Ident:
		if p != nil && len(p.name) > 0 {
			_, _ = append(&dw.locals, p.name)
		}
	case ^js_ast.Assignment_Pattern:
		if p != nil {
			_push_binding_locals(dw, p.left, depth + 1)
		}
	case ^js_ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				_push_binding_locals(dw, prop.value, depth + 1)
			}
			if p.rest != nil {
				_push_binding_locals(dw, p.rest.argument, depth + 1)
			}
		}
	case ^js_ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(js_ast.Binding_Pattern); ok {
					_push_binding_locals(dw, bp, depth + 1)
				}
			}
			if p.rest != nil {
				_push_binding_locals(dw, p.rest.argument, depth + 1)
			}
		}
	}
}

@(private = "file")
_push_formal_params :: proc(dw: ^_Derived_Walker, params: ^js_ast.Formal_Parameters) {
	if params == nil {
		return
	}
	for &item in params.items {
		_push_binding_locals(dw, item.pattern)
	}
	if params.rest != nil && params.rest.rest != nil {
		_push_binding_locals(dw, params.rest.rest.argument)
	}
}

@(private = "file", require_results)
_is_unshadowed_state :: proc "contextless" (dw: ^_Derived_Walker, name: string) -> bool {
	if len(name) == 0 || !_state_set_has(dw.state_vars, name) {
		return false
	}
	for local_name in dw.locals {
		if local_name == name {
			return false
		}
	}
	return true
}

@(private = "file")
_emit_derived_mutation :: proc(dw: ^_Derived_Walker, name: string, s: sp.Span) {
	emit_rule(
		dw.ctx,
		.Svelte_No_State_Mutated_In_Derived,
		s,
		found = name,
		hint  = "do not mutate $state inside $derived; derived computations must be pure",
	)
}

@(private = "file")
_scan_derived_stmts :: proc(dw: ^_Derived_Walker, stmts: []js_ast.Stmt, depth: int) {
	if dw.ctx.stopped || depth > MAX_JS_WALK_DEPTH {
		return
	}
	base := len(dw.locals)
	defer resize(&dw.locals, base)

	// Hoist local function declarations in this block so references/mutations don't misattribute them.
	for stmt in stmts {
		if fn, is_fn := stmt.(^js_ast.Function_Node); is_fn && fn != nil && fn.name != nil {
			_, _ = append(&dw.locals, fn.name.name)
		}
	}

	for stmt in stmts {
		if dw.ctx.stopped {
			return
		}
		_scan_derived_stmt(dw, stmt, depth)
	}
}

@(private = "file")
_scan_derived_stmt :: proc(dw: ^_Derived_Walker, stmt: js_ast.Stmt, depth: int) {
	if dw.ctx.stopped || stmt == nil || depth > MAX_JS_WALK_DEPTH {
		return
	}
	#partial switch s in stmt {
	case ^js_ast.Block_Stmt:
		if s != nil {
			_scan_derived_stmts(dw, s.body, depth + 1)
		}

	case ^js_ast.Variable_Declaration:
		if s != nil {
			for &decl in s.declarations {
				// Evaluate initializer before binding shadows outer name, then add local binding.
				_scan_derived_expr(dw, decl.init, depth + 1)
				_push_binding_locals(dw, decl.binding)
			}
		}

	case ^js_ast.Expr_Stmt:
		if s != nil {
			_scan_derived_expr(dw, s.expression, depth + 1)
		}

	case ^js_ast.Return_Stmt:
		if s != nil {
			_scan_derived_expr(dw, s.argument, depth + 1)
		}

	case ^js_ast.Throw_Stmt:
		if s != nil {
			_scan_derived_expr(dw, s.argument, depth + 1)
		}

	case ^js_ast.If_Stmt:
		if s != nil {
			_scan_derived_expr(dw, s.test, depth + 1)
			_scan_derived_stmt(dw, s.consequent, depth + 1)
			_scan_derived_stmt(dw, s.alternate, depth + 1)
		}

	case ^js_ast.While_Stmt:
		if s != nil {
			_scan_derived_expr(dw, s.test, depth + 1)
			_scan_derived_stmt(dw, s.body, depth + 1)
		}

	case ^js_ast.Do_While_Stmt:
		if s != nil {
			_scan_derived_stmt(dw, s.body, depth + 1)
			_scan_derived_expr(dw, s.test, depth + 1)
		}

	case ^js_ast.For_Stmt:
		if s != nil {
			base := len(dw.locals)
			defer resize(&dw.locals, base)
			switch init in s.init {
			case ^js_ast.Variable_Declaration:
				_scan_derived_stmt(dw, init, depth + 1)
			case js_ast.Expr:
				_scan_derived_expr(dw, init, depth + 1)
			}
			_scan_derived_expr(dw, s.test, depth + 1)
			_scan_derived_expr(dw, s.update, depth + 1)
			_scan_derived_stmt(dw, s.body, depth + 1)
		}

	case ^js_ast.For_In_Stmt:
		if s != nil {
			base := len(dw.locals)
			defer resize(&dw.locals, base)
			_scan_derived_expr(dw, s.right, depth + 1)
			switch l in s.left {
			case ^js_ast.Variable_Declaration:
				if l != nil {
					for &decl in l.declarations {
						_push_binding_locals(dw, decl.binding)
					}
				}
			case js_ast.Assign_Target:
				_check_assign_target_mutation(dw, l, s.span, 0)
			}
			_scan_derived_stmt(dw, s.body, depth + 1)
		}

	case ^js_ast.For_Of_Stmt:
		if s != nil {
			base := len(dw.locals)
			defer resize(&dw.locals, base)
			_scan_derived_expr(dw, s.right, depth + 1)
			switch l in s.left {
			case ^js_ast.Variable_Declaration:
				if l != nil {
					for &decl in l.declarations {
						_push_binding_locals(dw, decl.binding)
					}
				}
			case js_ast.Assign_Target:
				_check_assign_target_mutation(dw, l, s.span, 0)
			}
			_scan_derived_stmt(dw, s.body, depth + 1)
		}

	case ^js_ast.Switch_Stmt:
		if s != nil {
			_scan_derived_expr(dw, s.discriminant, depth + 1)
			for c in s.cases {
				if c != nil {
					_scan_derived_expr(dw, c.test, depth + 1)
					_scan_derived_stmts(dw, c.consequent, depth + 1)
				}
			}
		}

	case ^js_ast.Try_Stmt:
		if s != nil {
			if s.block != nil {
				_scan_derived_stmts(dw, s.block.body, depth + 1)
			}
			if s.handler != nil {
				base := len(dw.locals)
				if s.handler.param != nil {
					_push_binding_locals(dw, s.handler.param.pattern)
				}
				if s.handler.body != nil {
					_scan_derived_stmts(dw, s.handler.body.body, depth + 1)
				}
				resize(&dw.locals, base)
			}
			if s.finalizer != nil {
				_scan_derived_stmts(dw, s.finalizer.body, depth + 1)
			}
		}

	case ^js_ast.Labeled_Stmt:
		if s != nil {
			_scan_derived_stmt(dw, s.body, depth + 1)
		}

	case ^js_ast.Function_Node:
		// Nested function declarations are deferred closures (not executed synchronously during derived evaluation).
	}
}

@(private = "file")
_scan_derived_expr :: proc(dw: ^_Derived_Walker, expr: js_ast.Expr, depth: int) {
	if dw.ctx.stopped || expr == nil || depth > MAX_JS_WALK_DEPTH {
		return
	}

	#partial switch e in expr {
	case ^js_ast.Assignment_Expr:
		if e == nil {
			return
		}
		_check_assign_target_mutation(dw, e.left, e.span, 0)
		_scan_derived_expr(dw, e.right, depth + 1)

	case ^js_ast.Update_Expr:
		if e == nil {
			return
		}
		if root_name, ok := _simple_assign_root_ident(e.argument); ok && _is_unshadowed_state(dw, root_name) {
			_emit_derived_mutation(dw, root_name, e.span)
		}

	case ^js_ast.Unary_Expr:
		if e == nil {
			return
		}
		if e.op == .Delete {
			if root_name, ok := _member_chain_root_ident(e.argument); ok && _is_unshadowed_state(dw, root_name) {
				_emit_derived_mutation(dw, root_name, e.span)
			}
		}
		_scan_derived_expr(dw, e.argument, depth + 1)

	case ^js_ast.Call_Expr:
		if e == nil {
			return
		}
		if root_name, ok := _mutating_method_call_root(e); ok && _is_unshadowed_state(dw, root_name) {
			_emit_derived_mutation(dw, root_name, e.span)
		}
		// Immediately-invoked function expressions (IIFEs) execute synchronously during derived evaluation.
		unwrapped_callee := _unwrap_js_expr(e.callee)
		if _is_fn_expr(unwrapped_callee) {
			_scan_derived_fn_expr(dw, unwrapped_callee, depth + 1)
		} else {
			_scan_derived_expr(dw, e.callee, depth + 1)
		}
		sync_cb := _is_sync_callback_call(e)
		for arg in e.arguments {
			if sp_elem, is_sp := arg.(^js_ast.Spread_Element); is_sp && sp_elem != nil {
				_scan_derived_expr(dw, sp_elem.argument, depth + 1)
			} else if ae, ae_ok := js_ast.argument_as_expr(arg); ae_ok && ae != nil {
				if sync_cb {
					unwrapped_arg := _unwrap_js_expr(ae)
					if _is_fn_expr(unwrapped_arg) {
						_scan_derived_fn_expr(dw, unwrapped_arg, depth + 1)
						continue
					}
				}
				_scan_derived_expr(dw, ae, depth + 1)
			}
		}

	case ^js_ast.New_Expr:
		if e != nil {
			_scan_derived_expr(dw, e.callee, depth + 1)
			for arg in e.arguments {
				if sp_elem, is_sp := arg.(^js_ast.Spread_Element); is_sp && sp_elem != nil {
					_scan_derived_expr(dw, sp_elem.argument, depth + 1)
				} else if ae, ae_ok := js_ast.argument_as_expr(arg); ae_ok && ae != nil {
					_scan_derived_expr(dw, ae, depth + 1)
				}
			}
		}

	case ^js_ast.Binary_Expr:
		if e != nil {
			_scan_derived_expr(dw, e.left, depth + 1)
			_scan_derived_expr(dw, e.right, depth + 1)
		}

	case ^js_ast.Logical_Expr:
		if e != nil {
			_scan_derived_expr(dw, e.left, depth + 1)
			_scan_derived_expr(dw, e.right, depth + 1)
		}

	case ^js_ast.Conditional_Expr:
		if e != nil {
			_scan_derived_expr(dw, e.test, depth + 1)
			_scan_derived_expr(dw, e.consequent, depth + 1)
			_scan_derived_expr(dw, e.alternate, depth + 1)
		}

	case ^js_ast.Sequence_Expr:
		if e != nil {
			for sub in e.expressions {
				_scan_derived_expr(dw, sub, depth + 1)
			}
		}

	case ^js_ast.Paren_Expr:
		if e != nil {
			_scan_derived_expr(dw, e.expression, depth + 1)
		}

	case ^js_ast.Await_Expr:
		if e != nil {
			_scan_derived_expr(dw, e.argument, depth + 1)
		}

	case ^js_ast.Chain_Expr:
		if e != nil {
			#partial switch ce in e.expression {
			case ^js_ast.Call_Expr:
				_scan_derived_expr(dw, ce, depth + 1)
			case ^js_ast.Static_Member_Expr:
				_scan_derived_expr(dw, ce, depth + 1)
			case ^js_ast.Computed_Member_Expr:
				_scan_derived_expr(dw, ce, depth + 1)
			}
		}

	case ^js_ast.Static_Member_Expr:
		if e != nil {
			_scan_derived_expr(dw, e.object, depth + 1)
		}

	case ^js_ast.Computed_Member_Expr:
		if e != nil {
			_scan_derived_expr(dw, e.object, depth + 1)
			_scan_derived_expr(dw, e.expression, depth + 1)
		}

	case ^js_ast.Array_Expr:
		if e != nil {
			for elem in e.elements {
				if sp_elem, is_sp := elem.(^js_ast.Spread_Element); is_sp && sp_elem != nil {
					_scan_derived_expr(dw, sp_elem.argument, depth + 1)
				} else if ee, ee_ok := js_ast.array_elem_as_expr(elem); ee_ok && ee != nil {
					_scan_derived_expr(dw, ee, depth + 1)
				}
			}
		}

	case ^js_ast.Object_Expr:
		if e != nil {
			for prop in e.properties {
				switch p in prop {
				case ^js_ast.Object_Property:
					if p != nil {
						if .Computed in p.flags {
							if ke, ke_ok := js_ast.property_key_as_expr(p.key); ke_ok && ke != nil {
								_scan_derived_expr(dw, ke, depth + 1)
							}
						}
						_scan_derived_expr(dw, p.value, depth + 1)
					}
				case ^js_ast.Object_Method_Property:
					// Object methods are deferred closures; only computed property keys execute synchronously.
					if p != nil && (.Computed in p.flags) {
						if ke, ke_ok := js_ast.property_key_as_expr(p.key); ke_ok && ke != nil {
							_scan_derived_expr(dw, ke, depth + 1)
						}
					}
				case ^js_ast.Spread_Element:
					if p != nil {
						_scan_derived_expr(dw, p.argument, depth + 1)
					}
				}
			}
		}

	case ^js_ast.Template_Literal:
		if e != nil {
			for sub in e.expressions {
				_scan_derived_expr(dw, sub, depth + 1)
			}
		}

	case ^js_ast.Tagged_Template_Expr:
		if e != nil {
			_scan_derived_expr(dw, e.tag, depth + 1)
			if e.quasi != nil {
				_scan_derived_expr(dw, e.quasi, depth + 1)
			}
		}

	case ^js_ast.Arrow_Function_Expr, ^js_ast.Function_Node:
		// FP GUARD: Deferred closures / event handlers returned from or stored inside $derived
		// are not invoked during derived evaluation (IIFEs and synchronous callbacks like .map()
		// are explicitly scanned in Call_Expr above).

	case ^js_ast.Ts_As_Expr:
		if e != nil {
			_scan_derived_expr(dw, e.expression, depth + 1)
		}

	case ^js_ast.Ts_Satisfies_Expr:
		if e != nil {
			_scan_derived_expr(dw, e.expression, depth + 1)
		}

	case ^js_ast.Ts_Type_Assertion:
		if e != nil {
			_scan_derived_expr(dw, e.expression, depth + 1)
		}

	case ^js_ast.Ts_Non_Null_Expr:
		if e != nil {
			_scan_derived_expr(dw, e.expression, depth + 1)
		}
	}
}

@(private = "file", require_results)
_is_fn_expr :: proc "contextless" (expr: js_ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	#partial switch e in expr {
	case ^js_ast.Arrow_Function_Expr:
		return e != nil
	case ^js_ast.Function_Node:
		return e != nil
	}
	return false
}

@(private = "file")
_scan_derived_fn_expr :: proc(dw: ^_Derived_Walker, expr: js_ast.Expr, depth: int) {
	if dw.ctx.stopped || expr == nil || depth > MAX_JS_WALK_DEPTH {
		return
	}
	#partial switch e in expr {
	case ^js_ast.Arrow_Function_Expr:
		if e != nil {
			base := len(dw.locals)
			_push_formal_params(dw, e.params)
			switch body in e.body {
			case ^js_ast.Function_Body:
				if body != nil {
					_scan_derived_stmts(dw, body.statements, depth + 1)
				}
			case js_ast.Expr:
				_scan_derived_expr(dw, body, depth + 1)
			}
			resize(&dw.locals, base)
		}
	case ^js_ast.Function_Node:
		if e != nil {
			base := len(dw.locals)
			if e.name != nil {
				_, _ = append(&dw.locals, e.name.name)
			}
			_push_formal_params(dw, e.params)
			if e.body != nil {
				_scan_derived_stmts(dw, e.body.statements, depth + 1)
			}
			resize(&dw.locals, base)
		}
	}
}

// Return true iff `call` invokes a standard synchronous higher-order iteration/transform method
// whose callback argument executes immediately during `$derived` evaluation.
@(private = "file", require_results)
_is_sync_callback_call :: proc "contextless" (call: ^js_ast.Call_Expr) -> bool {
	if call == nil || call.callee == nil {
		return false
	}
	callee := _unwrap_js_expr(call.callee)
	method_name := ""
	#partial switch c in callee {
	case ^js_ast.Static_Member_Expr:
		if c != nil {
			method_name = c.property.name
		}
	case ^js_ast.Computed_Member_Expr:
		if c != nil {
			if sl, is_sl := _unwrap_js_expr(c.expression).(^js_ast.String_Literal); is_sl && sl != nil {
				method_name = string(sl.value)
			}
		}
	}
	switch method_name {
	case "map",
	     "forEach",
	     "filter",
	     "reduce",
	     "reduceRight",
	     "find",
	     "findIndex",
	     "findLast",
	     "findLastIndex",
	     "some",
	     "every",
	     "flatMap",
	     "sort",
	     "toSorted",
	     "from":
		return true
	}
	return false
}

@(private = "file")
_check_assign_target_mutation :: proc(
	dw: ^_Derived_Walker,
	target: js_ast.Assign_Target,
	report_span: sp.Span,
	depth: int,
) {
	if target == nil || depth > 32 {
		return
	}
	#partial switch t in target {
	case ^js_ast.Ident_Ref:
		if t != nil && _is_unshadowed_state(dw, t.name) {
			_emit_derived_mutation(dw, t.name, report_span)
		}
	case ^js_ast.Static_Member_Expr:
		if t != nil {
			if root, ok := _expr_root_ident(t.object); ok && _is_unshadowed_state(dw, root) {
				_emit_derived_mutation(dw, root, report_span)
			}
		}
	case ^js_ast.Computed_Member_Expr:
		if t != nil {
			if root, ok := _expr_root_ident(t.object); ok && _is_unshadowed_state(dw, root) {
				_emit_derived_mutation(dw, root, report_span)
			}
		}
	case ^js_ast.Private_Field_Expr:
		if t != nil {
			if root, ok := _expr_root_ident(t.object); ok && _is_unshadowed_state(dw, root) {
				_emit_derived_mutation(dw, root, report_span)
			}
		}
	case ^js_ast.Ts_As_Expr:
		if t != nil {
			if root, ok := _expr_root_ident(t.expression); ok && _is_unshadowed_state(dw, root) {
				_emit_derived_mutation(dw, root, report_span)
			}
		}
	case ^js_ast.Ts_Non_Null_Expr:
		if t != nil {
			if root, ok := _expr_root_ident(t.expression); ok && _is_unshadowed_state(dw, root) {
				_emit_derived_mutation(dw, root, report_span)
			}
		}
	case ^js_ast.Array_Assign_Target:
		if t != nil {
			for elem in t.elements {
				#partial switch ae in elem {
				case ^js_ast.Assign_Target_With_Default:
					if ae != nil {
						_check_assign_target_mutation(dw, ae.binding, report_span, depth + 1)
					}
				case js_ast.Assign_Target:
					_check_assign_target_mutation(dw, ae, report_span, depth + 1)
				}
			}
			if t.rest != nil {
				_check_assign_target_mutation(dw, t.rest.target, report_span, depth + 1)
			}
		}
	case ^js_ast.Object_Assign_Target:
		if t != nil {
			for prop in t.properties {
				switch p in prop {
				case ^js_ast.Assign_Target_Property_Ident:
					if p != nil && p.binding != nil && _is_unshadowed_state(dw, p.binding.name) {
						_emit_derived_mutation(dw, p.binding.name, report_span)
					}
				case ^js_ast.Assign_Target_Property_Property:
					if p != nil {
						#partial switch b in p.binding {
						case ^js_ast.Assign_Target_With_Default:
							if b != nil {
								_check_assign_target_mutation(dw, b.binding, report_span, depth + 1)
							}
						case js_ast.Assign_Target:
							_check_assign_target_mutation(dw, b, report_span, depth + 1)
						}
					}
				}
			}
			if t.rest != nil {
				_check_assign_target_mutation(dw, t.rest.target, report_span, depth + 1)
			}
		}
	}
}

@(private = "file", require_results)
_simple_assign_root_ident :: proc "contextless" (target: js_ast.Simple_Assign_Target) -> (string, bool) {
	#partial switch t in target {
	case ^js_ast.Ident_Ref:
		if t != nil {
			return t.name, true
		}
	case ^js_ast.Static_Member_Expr:
		if t != nil {
			return _expr_root_ident(t.object)
		}
	case ^js_ast.Computed_Member_Expr:
		if t != nil {
			return _expr_root_ident(t.object)
		}
	case ^js_ast.Private_Field_Expr:
		if t != nil {
			return _expr_root_ident(t.object)
		}
	case ^js_ast.Ts_Non_Null_Expr:
		if t != nil {
			return _expr_root_ident(t.expression)
		}
	case ^js_ast.Ts_As_Expr:
		if t != nil {
			return _expr_root_ident(t.expression)
		}
	}
	return "", false
}

// Follow member access chain (`obj.a[0].b`) to root Ident_Ref; returns ("", false) for non-member expressions.
@(private = "file", require_results)
_member_chain_root_ident :: proc "contextless" (expr: js_ast.Expr) -> (string, bool) {
	e := _unwrap_js_expr(expr)
	#partial switch m in e {
	case ^js_ast.Static_Member_Expr:
		if m != nil {
			return _expr_root_ident(m.object)
		}
	case ^js_ast.Computed_Member_Expr:
		if m != nil {
			return _expr_root_ident(m.object)
		}
	case ^js_ast.Private_Field_Expr:
		if m != nil {
			return _expr_root_ident(m.object)
		}
	}
	return "", false
}

// Follow an Ident_Ref or pure member chain (`x`, `x.y`, `x[0].y`) to its root Ident_Ref.
// Deliberately stops at Call_Expr / Array_Expr so `items.slice().sort()` and `[...items].sort()` return false.
@(private = "file", require_results)
_expr_root_ident :: proc "contextless" (expr: js_ast.Expr) -> (string, bool) {
	cur := expr
	for _ in 0 ..< 32 {
		cur = _unwrap_js_expr(cur)
		if cur == nil {
			return "", false
		}
		#partial switch e in cur {
		case ^js_ast.Ident_Ref:
			if e != nil {
				return e.name, true
			}
			return "", false
		case ^js_ast.Static_Member_Expr:
			if e == nil {
				return "", false
			}
			cur = e.object
		case ^js_ast.Computed_Member_Expr:
			if e == nil {
				return "", false
			}
			cur = e.object
		case ^js_ast.Private_Field_Expr:
			if e == nil {
				return "", false
			}
			cur = e.object
		case:
			return "", false
		}
	}
	return "", false
}

// Return (root_ident, true) iff `call` invokes a known mutating Array/Map/Set method on a root identifier chain.
@(private = "file", require_results)
_mutating_method_call_root :: proc "contextless" (call: ^js_ast.Call_Expr) -> (string, bool) {
	if call == nil || call.callee == nil {
		return "", false
	}
	callee := _unwrap_js_expr(call.callee)
	method_name := ""
	receiver: js_ast.Expr = nil

	#partial switch c in callee {
	case ^js_ast.Static_Member_Expr:
		if c != nil {
			method_name = c.property.name
			receiver = c.object
		}
	case ^js_ast.Computed_Member_Expr:
		if c != nil {
			if sl, is_sl := _unwrap_js_expr(c.expression).(^js_ast.String_Literal); is_sl && sl != nil {
				method_name = string(sl.value)
				receiver = c.object
			}
		}
	}

	if len(method_name) == 0 || !_is_mutating_collection_method(method_name) {
		return "", false
	}
	return _expr_root_ident(receiver)
}

@(private = "file", require_results)
_is_mutating_collection_method :: proc "contextless" (name: string) -> bool {
	switch name {
	case "push",
	     "pop",
	     "splice",
	     "shift",
	     "unshift",
	     "sort",
	     "reverse",
	     "fill",
	     "copyWithin",
	     "set",
	     "delete",
	     "add",
	     "clear":
		return true
	}
	return false
}

// Shared JS helper: unwrap transparent parentheses & TypeScript type assertions.
@(private = "package", require_results)
_unwrap_js_expr :: proc "contextless" (expr: js_ast.Expr) -> js_ast.Expr {
	cur := expr
	for _ in 0 ..< 32 {
		if cur == nil {
			return nil
		}
		#partial switch e in cur {
		case ^js_ast.Paren_Expr:
			if e == nil { return nil }
			cur = e.expression
		case ^js_ast.Ts_As_Expr:
			if e == nil { return nil }
			cur = e.expression
		case ^js_ast.Ts_Satisfies_Expr:
			if e == nil { return nil }
			cur = e.expression
		case ^js_ast.Ts_Type_Assertion:
			if e == nil { return nil }
			cur = e.expression
		case ^js_ast.Ts_Non_Null_Expr:
			if e == nil { return nil }
			cur = e.expression
		case:
			return cur
		}
	}
	return cur
}

// Shared JS helper: extract static string or leading template quasi prefix from a JS expression.
@(private = "package", require_results)
_extract_static_js_string_prefix :: proc "contextless" (expr: js_ast.Expr) -> (string, bool) {
	e := _unwrap_js_expr(expr)
	#partial switch v in e {
	case ^js_ast.String_Literal:
		if v != nil {
			return string(v.value), true
		}
	case ^js_ast.Template_Literal:
		if v != nil && len(v.quasis) > 0 {
			if len(v.quasis[0].cooked) > 0 {
				return string(v.quasis[0].cooked), true
			}
			return v.quasis[0].raw, true
		}
	}
	return "", false
}
