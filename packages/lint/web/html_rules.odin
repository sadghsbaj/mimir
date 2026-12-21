#+vet explicit-allocators
package lint_web

import "mimir:diag"
import sp "mimir:span"
import lint_core "mimir_lint:core"
import html "../../html"

// =============================================================================
// HTML5 & Shared Markup Security Rules:
// - html/require-img-alt     (X14001) — alt="" / aria-hidden="true" / role=presentation|none / spread FP guards
// - html/no-duplicate-id     (X14002) — skip empty & dynamic id; secondary label to first declaration
// - security/no-unsafe-href  (X11005) — javascript:, vbscript:, data:text/html on href/src/action/formaction/xlink:href
// - security/no-target-blank (X11008) — target="_blank" without rel containing noopener/noreferrer + .Safe fix
// - security/no-inner-html   (X11004) — emitted by Svelte {@html} and Astro set:html
// =============================================================================

@(private = "file")
MAX_HTML_WALK_DEPTH :: 512

// Document-scoped tracker for static `id="..."` attribute declarations.
@(private = "package")
Id_Tracker :: struct {
	inline_entries:  [32]Id_Entry,
	inline_len:      int,
	overflow:        [dynamic]Id_Entry,
	overflow_inited: bool,
}

@(private = "package")
Id_Entry :: struct {
	value: string,
	span:  sp.Span,
}

@(private = "package")
id_tracker_destroy :: proc(t: ^Id_Tracker) {
	if t.overflow_inited {
		delete(t.overflow)
		t.overflow_inited = false
	}
}

@(private = "package", require_results)
id_tracker_len :: #force_inline proc "contextless" (t: ^Id_Tracker) -> int {
	return t.inline_len + (len(t.overflow) if t.overflow_inited else 0)
}

@(private = "package")
id_tracker_rewind :: proc(t: ^Id_Tracker, saved_len: int) {
	if saved_len <= len(t.inline_entries) {
		t.inline_len = saved_len
		if t.overflow_inited {
			clear(&t.overflow)
		}
		return
	}
	if t.overflow_inited {
		target_overflow := saved_len - len(t.inline_entries)
		if target_overflow < len(t.overflow) {
			resize(&t.overflow, target_overflow)
		}
	}
}

@(private = "package")
id_tracker_copy_from :: proc(
	ctx: ^Web_Ctx,
	t: ^Id_Tracker,
	from_idx: int,
	dst: ^[dynamic]Id_Entry,
	dst_inited: ^bool,
) {
	total := id_tracker_len(t)
	if from_idx >= total {
		return
	}
	if !dst_inited^ {
		buf, err := make([dynamic]Id_Entry, 0, total - from_idx, ctx.tmp_alloc)
		if err != .None {
			return
		}
		dst^ = buf
		dst_inited^ = true
	}
	for idx in from_idx ..< total {
		entry := t.inline_entries[idx] if idx < len(t.inline_entries) else t.overflow[idx - len(t.inline_entries)]
		_, _ = append(dst, entry)
	}
}

@(private = "package")
id_tracker_record_no_diag :: proc(ctx: ^Web_Ctx, t: ^Id_Tracker, entry: Id_Entry) {
	if len(entry.value) == 0 {
		return
	}
	for i in 0 ..< t.inline_len {
		if t.inline_entries[i].value == entry.value {
			return
		}
	}
	if t.overflow_inited {
		for existing in t.overflow {
			if existing.value == entry.value {
				return
			}
		}
	}
	if t.inline_len < len(t.inline_entries) {
		t.inline_entries[t.inline_len] = entry
		t.inline_len += 1
		return
	}
	if !t.overflow_inited {
		buf, err := make([dynamic]Id_Entry, 0, 32, ctx.tmp_alloc)
		if err != .None {
			return
		}
		t.overflow = buf
		t.overflow_inited = true
	}
	_, _ = append(&t.overflow, entry)
}

// Record a static non-empty id attribute value and emit html/no-duplicate-id on duplicates.
@(private = "package")
id_tracker_check :: proc(ctx: ^Web_Ctx, t: ^Id_Tracker, id_value: string, attr_span: sp.Span) {
	if !lint_core.rule_enabled(ctx.rules, .Html_No_Duplicate_Id) || ctx.stopped {
		return
	}
	if len(id_value) == 0 {
		return
	}

	// Check inline buffer first.
	for i in 0 ..< t.inline_len {
		if t.inline_entries[i].value == id_value {
			emit_rule(
				ctx,
				.Html_No_Duplicate_Id,
				attr_span,
				found           = id_value,
				hint            = "duplicate id attribute value; HTML id values must be unique within a document",
				prev_span       = t.inline_entries[i].span,
				prev_label_text = "first id declared here",
			)
			return
		}
	}

	if t.overflow_inited {
		for entry in t.overflow {
			if entry.value == id_value {
				emit_rule(
					ctx,
					.Html_No_Duplicate_Id,
					attr_span,
					found           = id_value,
					hint            = "duplicate id attribute value; HTML id values must be unique within a document",
					prev_span       = entry.span,
					prev_label_text = "first id declared here",
				)
				return
			}
		}
	}

	// Record first occurrence.
	entry := Id_Entry{value = id_value, span = attr_span}
	if t.inline_len < len(t.inline_entries) {
		t.inline_entries[t.inline_len] = entry
		t.inline_len += 1
		return
	}
	if !t.overflow_inited {
		buf, err := make([dynamic]Id_Entry, 0, 32, ctx.tmp_alloc)
		if err != .None {
			return
		}
		t.overflow = buf
		t.overflow_inited = true
	}
	_, _ = append(&t.overflow, entry)
}

// =============================================================================
// Shared Markup Element & Attribute Checkers (reused by HTML, Svelte, Astro)
// =============================================================================

// Return true iff lowercase attribute name is a URL sink checked by security/no-unsafe-href.
@(private = "package", require_results)
is_url_sink_attr :: proc "contextless" (lower_name: string) -> bool {
	switch lower_name {
	case "href", "src", "action", "formaction", "xlink:href":
		return true
	}
	return false
}

// Return the matched unsafe URL scheme prefix (or "", false if safe).
// Strips leading ASCII whitespace & control characters (<= 0x20) and ignores embedded
// ASCII control characters (<= 0x1F) per HTML URL parsing rules.
@(private = "package", require_results)
match_unsafe_url_scheme :: proc "contextless" (val: string) -> (scheme: string, unsafe: bool) {
	// Skip leading whitespace and control characters (0x00..=0x20).
	i := 0
	for i < len(val) && val[i] <= 0x20 {
		i += 1
	}
	if i >= len(val) {
		return "", false
	}

	// Normalize up to 16 non-control lowercase bytes into a tiny stack buffer.
	norm: [16]u8 = ---
	n := 0
	for i < len(val) && n < len(norm) {
		b := val[i]
		i += 1
		if b <= 0x1F {
			continue
		}
		norm[n] = ascii_lower(b)
		n += 1
	}
	prefix := string(norm[:n])

	if _str_has_prefix(prefix, "javascript:") {
		return "javascript:", true
	}
	if _str_has_prefix(prefix, "vbscript:") {
		return "vbscript:", true
	}
	if _str_has_prefix(prefix, "data:text/html") {
		return "data:text/html", true
	}
	return "", false
}

@(private = "file", require_results)
_str_has_prefix :: #force_inline proc "contextless" (s, p: string) -> bool {
	return len(s) >= len(p) && s[:len(p)] == p
}

// Check a URL sink attribute value and emit security/no-unsafe-href if dangerous.
@(private = "package")
check_unsafe_href_value :: proc(
	ctx: ^Web_Ctx,
	attr_lower_name: string,
	val: string,
	attr_span: sp.Span,
) {
	if !lint_core.rule_enabled(ctx.rules, .Security_No_Unsafe_Href) || ctx.stopped {
		return
	}
	if !is_url_sink_attr(attr_lower_name) || len(val) == 0 {
		return
	}
	scheme, unsafe := match_unsafe_url_scheme(val)
	if !unsafe {
		return
	}
	emit_rule(
		ctx,
		.Security_No_Unsafe_Href,
		attr_span,
		found    = scheme,
		expected = "safe URL scheme (https:, http:, mailto:, tel:, or relative path)",
		hint     = "avoid javascript:, vbscript:, or data:text/html URLs in markup attributes",
	)
}

// Return true iff a space-separated HTML `rel` attribute value contains `noopener` or `noreferrer`.
@(private = "package", require_results)
rel_has_noopener_or_noreferrer :: proc "contextless" (rel_val: string) -> bool {
	n := len(rel_val)
	i := 0
	for i < n {
		for i < n && is_ascii_ws(rel_val[i]) {
			i += 1
		}
		start := i
		for i < n && !is_ascii_ws(rel_val[i]) {
			i += 1
		}
		if i > start {
			tok := rel_val[start:i]
			if ascii_ieq(tok, "noopener") || ascii_ieq(tok, "noreferrer") {
				return true
			}
		}
	}
	return false
}

// Emit security/no-target-blank with a .Safe auto-fix when no `rel` attribute is present.
@(private = "package")
emit_target_blank_diag :: proc(
	ctx: ^Web_Ctx,
	target_attr_span: sp.Span,
	has_rel_attr: bool,
) {
	if !lint_core.rule_enabled(ctx.rules, .Security_No_Target_Blank) || ctx.stopped {
		return
	}
	can_fix := !has_rel_attr && sp.is_valid(target_attr_span)
	fix := diag.Fix_Edit{
		span        = sp.empty_at(target_attr_span.end),
		replacement = " rel=\"noopener noreferrer\"",
	}
	emit_rule(
		ctx,
		.Security_No_Target_Blank,
		target_attr_span,
		found      = "target=\"_blank\"",
		expected   = "rel=\"noopener noreferrer\"",
		hint       = "add rel=\"noopener noreferrer\" to prevent reverse tabnabbing on target=\"_blank\" links",
		fix_edit   = fix,
		has_fix    = can_fix,
		fix_safety = .Safe,
	)
}

// Emit html/require-img-alt diagnostic on an <img> element missing accessible alt text.
@(private = "package")
emit_img_alt_diag :: proc(ctx: ^Web_Ctx, elem_open_span: sp.Span) {
	if !lint_core.rule_enabled(ctx.rules, .Html_Require_Img_Alt) || ctx.stopped {
		return
	}
	emit_rule(
		ctx,
		.Html_Require_Img_Alt,
		elem_open_span,
		found    = "<img>",
		expected = "alt attribute",
		hint     = "add an alt attribute describing the image (or alt=\"\" for decorative images)",
	)
}

// Return true iff `role` value marks an element as decorative (`presentation` or `none`).
@(private = "package", require_results)
is_decorative_role :: proc "contextless" (role_val: string) -> bool {
	trimmed := ascii_trim_space(role_val)
	return ascii_ieq(trimmed, "presentation") || ascii_ieq(trimmed, "none")
}

// =============================================================================
// HTML5 Document Walker
// =============================================================================

@(private = "package")
_lint_html_doc :: proc(ctx: ^Web_Ctx, doc: ^html.Document) {
	if doc == nil || ctx.stopped {
		return
	}

	ids: Id_Tracker
	defer id_tracker_destroy(&ids)

	_walk_html_nodes(ctx, doc.children, &ids, 0)
}

@(private = "file")
_walk_html_nodes :: proc(
	ctx: ^Web_Ctx,
	nodes: []html.Node,
	ids: ^Id_Tracker,
	depth: int,
) {
	if ctx.stopped || depth > MAX_HTML_WALK_DEPTH {
		return
	}

	for node in nodes {
		if ctx.stopped {
			return
		}
		#partial switch n in node {
		case ^html.Element:
			if n == nil {
				continue
			}
			_lint_html_element(ctx, n, ids)
			if len(n.children) > 0 {
				_walk_html_nodes(ctx, n.children, ids, depth + 1)
			}
		case ^html.Directive_Block:
			if n != nil && len(n.children) > 0 {
				_walk_html_nodes(ctx, n.children, ids, depth + 1)
			}
		}
	}
}

@(private = "file")
_lint_html_element :: proc(ctx: ^Web_Ctx, elem: ^html.Element, ids: ^Id_Tracker) {
	is_img := elem.namespace == .Html && elem.lower_tag_name == "img"
	is_link := elem.namespace == .Html && (elem.lower_tag_name == "a" || elem.lower_tag_name == "area")

	has_alt := false
	is_decorative := false

	has_target_blank := false
	target_span := sp.SPAN_NONE
	has_rel := false
	rel_safe := false

	for &attr in elem.attrs {
		name := attr.lower_name

		// 1. html/no-duplicate-id
		if name == "id" && attr.has_value && len(attr.value) > 0 {
			// Skip template-interpolated placeholders if HTML template dialect or mustache syntax is present.
			if !_looks_like_dynamic_template_id(attr.value) {
				id_tracker_check(ctx, ids, attr.value, attr.span)
			}
		}

		// 2. security/no-unsafe-href
		if attr.has_value && is_url_sink_attr(name) {
			target := attr.value_span if sp.is_valid(attr.value_span) else attr.span
			check_unsafe_href_value(ctx, name, attr.value, target)
		}

		// 3. html/require-img-alt tracking
		if is_img {
			if name == "alt" {
				has_alt = true
			} else if name == "aria-hidden" && attr.has_value && ascii_ieq(ascii_trim_space(attr.value), "true") {
				is_decorative = true
			} else if name == "role" && attr.has_value && is_decorative_role(attr.value) {
				is_decorative = true
			}
		}

		// 4. security/no-target-blank tracking
		if is_link {
			if name == "target" && attr.has_value && ascii_ieq(ascii_trim_space(attr.value), "_blank") {
				has_target_blank = true
				target_span = attr.span
			} else if name == "rel" {
				has_rel = true
				if attr.has_value && rel_has_noopener_or_noreferrer(attr.value) {
					rel_safe = true
				}
			}
		}
	}

	if is_img && !has_alt && !is_decorative {
		open_s := elem.open_span if sp.is_valid(elem.open_span) else elem.span
		emit_img_alt_diag(ctx, open_s)
	}

	if is_link && has_target_blank && !rel_safe {
		emit_target_blank_diag(ctx, target_span, has_rel)
	}
}

@(private = "file", require_results)
_looks_like_dynamic_template_id :: proc "contextless" (val: string) -> bool {
	for i in 0 ..< len(val) {
		if val[i] == '{' {
			return true
		}
	}
	return false
}
