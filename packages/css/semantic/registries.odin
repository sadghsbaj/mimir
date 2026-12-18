#+vet explicit-allocators
package css_semantic

import sp "mimir:span"
import "mimir:str"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

// =============================================================================
// `@layer` Cascade Tree, `@keyframes`, `@container`, and `@function` Registries
// =============================================================================

// Cascade `@layer` hierarchy node with first-seen cascade priority (`cascade_order`).
Layer_Entry :: struct {
	atom:          str.Atom,
	short_name:    string,
	full_name:     string,
	parent_id:     css_syntax.Layer_Id,
	node_id:       css_syntax.Node_Id,
	span:          sp.Span,
	cascade_order: u32,
	decl_count:    u32,
	is_anonymous:  bool,
	_pad:          [3]u8,
}

// Registered `@keyframes` animation (including `-webkit-`/`-moz-`/`-ms-`/`-o-` and Svelte `-global-`).
Keyframe_Entry :: struct {
	atom:             str.Atom,
	name:             string,
	raw_name:         string,
	node_id:          css_syntax.Node_Id,
	span:             sp.Span,
	at_kind:          css_syntax.At_Rule_Kind,
	is_prefixed:      bool,
	is_svelte_global: bool,
	is_used:          bool,
	_pad:             u8,
	use_count:        u32,
}

// Reference to a `@keyframes` animation name from `animation-name` or `animation` shorthand.
Keyframe_Ref_Entry :: struct {
	atom:         str.Atom,
	name:         string,
	rule_id:      css_syntax.Rule_Id,
	decl_node_id: css_syntax.Node_Id,
	span:         sp.Span,
	resolved_id:  css_syntax.Keyframe_Id,
}

// Named container entry aggregating `container-name`/`container` declarations and `@container <name>` queries.
Container_Entry :: struct {
	atom:       str.Atom,
	name:       string,
	node_id:    css_syntax.Node_Id,
	rule_id:    css_syntax.Rule_Id,
	span:       sp.Span,
	decl_count: u32,
	ref_count:  u32,
}

// 2025/2026 CSS Custom Function (`@function --name(...)`) registry entry.
Function_Entry :: struct {
	atom:        str.Atom,
	name:        string,
	node_id:     css_syntax.Node_Id,
	rule_id:     css_syntax.Rule_Id,
	span:        sp.Span,
	param_count: u16,
	has_return:  bool,
	_pad:        u8,
}

// =============================================================================
// `@layer` Registration (Dotted Hierarchy + Anonymous Layers + Cascade Order)
// =============================================================================

// Register an anonymous `@layer { ... }` block (or `@import ... layer;`) under `parent_layer`.
@(private, require_results)
_register_anonymous_layer :: proc(
	b: ^_Semantic_Builder,
	parent_layer: css_syntax.Layer_Id,
	node_id: css_syntax.Node_Id,
	span: sp.Span,
) -> css_syntax.Layer_Id {
	id := css_syntax.Layer_Id(len(b.sem.layers))
	order := b.next_layer_order
	b.next_layer_order += 1

	if _, err := append(
		&b.sem.layers,
		Layer_Entry{
			atom          = str.ATOM_EMPTY,
			short_name    = "",
			full_name     = "",
			parent_id     = parent_layer,
			node_id       = node_id,
			span          = span,
			cascade_order = order,
			decl_count    = 1,
			is_anonymous  = true,
		},
	); err != nil {
		b.oom_hit = true
		return css_syntax.LAYER_ID_NONE
	}
	return id
}

// Register a dotted `@layer` name (e.g., `["a", "b", "c"]`) relative to `parent_layer`,
// creating any missing intermediate parent layers in first-seen cascade order.
@(private, require_results)
_register_layer_parts :: proc(
	b: ^_Semantic_Builder,
	parent_layer: css_syntax.Layer_Id,
	parts: []string,
	node_id: css_syntax.Node_Id,
	span: sp.Span,
) -> css_syntax.Layer_Id {
	if len(parts) == 0 {
		return _register_anonymous_layer(b, parent_layer, node_id, span)
	}

	cur_parent := parent_layer
	prefix := ""
	if !css_syntax.layer_id_is_none(parent_layer) && int(parent_layer) < len(b.sem.layers) {
		prefix = b.sem.layers[parent_layer].full_name
	}

	clear(&b.scratch)
	if len(prefix) > 0 {
		_buf_write_str(&b.scratch, prefix)
	}

	for seg in parts {
		if len(seg) == 0 {
			continue
		}
		if len(b.scratch) > 0 {
			_buf_write_byte(&b.scratch, '.')
		}
		_buf_write_str(&b.scratch, seg)

		full_candidate := string(b.scratch[:])
		atom, i_err := str.interner_intern_copy(&b.sem.interner, full_candidate)
		if i_err != nil {
			b.oom_hit = true
			return css_syntax.LAYER_ID_NONE
		}

		if existing_id, exists := b.sem.layer_by_full_name[atom]; exists {
			if int(existing_id) < len(b.sem.layers) {
				b.sem.layers[existing_id].decl_count += 1
			}
			cur_parent = existing_id
			continue
		}

		// Interner owns the stable arena-allocated copy of `full_candidate`.
		stable_full := str.interner_str(&b.sem.interner, atom)
		id := css_syntax.Layer_Id(len(b.sem.layers))
		order := b.next_layer_order
		b.next_layer_order += 1

		if _, a_err := append(
			&b.sem.layers,
			Layer_Entry{
				atom          = atom,
				short_name    = seg,
				full_name     = stable_full,
				parent_id     = cur_parent,
				node_id       = node_id,
				span          = span,
				cascade_order = order,
				decl_count    = 1,
				is_anonymous  = false,
			},
		); a_err != nil {
			b.oom_hit = true
			return css_syntax.LAYER_ID_NONE
		}

		b.sem.layer_by_full_name[atom] = id
		cur_parent = id
	}

	return cur_parent
}

// Register a dotted layer name given as a single `"a.b.c"` string (used by `@import ... layer(a.b.c)`).
@(private, require_results)
_register_layer_dotted_string :: proc(
	b: ^_Semantic_Builder,
	parent_layer: css_syntax.Layer_Id,
	dotted: string,
	node_id: css_syntax.Node_Id,
	span: sp.Span,
) -> css_syntax.Layer_Id {
	if len(dotted) == 0 {
		return _register_anonymous_layer(b, parent_layer, node_id, span)
	}
	parts: [dynamic; 16]string
	start := 0
	for i := 0; i <= len(dotted); i += 1 {
		if i == len(dotted) || dotted[i] == '.' {
			seg := dotted[start:i]
			if len(seg) > 0 {
				_ = append(&parts, seg)
			}
			start = i + 1
		}
	}
	return _register_layer_parts(b, parent_layer, parts[:], node_id, span)
}

// =============================================================================
// `@keyframes` Registry & `animation` / `animation-name` Usage Tracking
// =============================================================================

@(private = "file")
SVELTE_GLOBAL_KF_PREFIX :: "-global-"

@(private)
_register_keyframes :: proc(b: ^_Semantic_Builder, rule: ^css_ast.Keyframes_Rule) {
	if rule == nil || len(rule.name) == 0 {
		return
	}

	raw_name := rule.name
	norm_name := raw_name
	is_svelte_global := false
	if len(raw_name) > len(SVELTE_GLOBAL_KF_PREFIX) &&
	   raw_name[:len(SVELTE_GLOBAL_KF_PREFIX)] == SVELTE_GLOBAL_KF_PREFIX {
		norm_name = raw_name[len(SVELTE_GLOBAL_KF_PREFIX):]
		is_svelte_global = true
	}

	atom, err := str.interner_intern_copy(&b.sem.interner, norm_name)
	if err != nil {
		b.oom_hit = true
		return
	}

	is_prefixed := rule.at_kind != .Keyframes
	id := css_syntax.Keyframe_Id(len(b.sem.keyframes))
	if _, a_err := append(
		&b.sem.keyframes,
		Keyframe_Entry{
			atom             = atom,
			name             = str.interner_str(&b.sem.interner, atom),
			raw_name         = raw_name,
			node_id          = rule.id,
			span             = rule.span,
			at_kind          = rule.at_kind,
			is_prefixed      = is_prefixed,
			is_svelte_global = is_svelte_global,
			is_used          = false,
			use_count        = 0,
		},
	); a_err != nil {
		b.oom_hit = true
		return
	}

	// Prefer standard unprefixed `@keyframes` in primary lookup map when both prefixed and unprefixed exist.
	if existing_id, exists := b.sem.keyframes_by_atom[atom]; !exists || !is_prefixed || b.sem.keyframes[existing_id].is_prefixed {
		b.sem.keyframes_by_atom[atom] = id
	}
}

// Collect animation keyframe references from `animation-name` or `animation` shorthand declarations.
@(private)
_collect_animation_refs :: proc(
	b: ^_Semantic_Builder,
	decl: ^css_ast.Declaration,
	rule_id: css_syntax.Rule_Id,
) {
	if decl == nil || len(decl.values) == 0 {
		return
	}
	is_anim_name := css_syntax.ascii_ieq(decl.name, "animation-name") ||
		css_syntax.ascii_ieq(decl.name, "-webkit-animation-name") ||
		css_syntax.ascii_ieq(decl.name, "-moz-animation-name")
	is_anim_shorthand := !is_anim_name && (
		css_syntax.ascii_ieq(decl.name, "animation") ||
		css_syntax.ascii_ieq(decl.name, "-webkit-animation") ||
		css_syntax.ascii_ieq(decl.name, "-moz-animation"))

	if !is_anim_name && !is_anim_shorthand {
		return
	}

	for cv in decl.values {
		if cv.kind == .Delim && cv.delim == ',' {
			continue
		}
		name := ""
		if cv.kind == .Ident {
			name = _cv_ident_text(b.sf, cv)
			if len(name) == 0 || css_syntax.lookup_css_wide_keyword(name) != .None {
				continue
			}
			if css_syntax.ascii_ieq(name, "none") {
				continue
			}
			if is_anim_shorthand && _is_animation_shorthand_keyword(name) {
				continue
			}
		} else if cv.kind == .String {
			s, ok := _cv_string_text(b.sf, cv)
			if !ok || len(s) == 0 {
				continue
			}
			name = s
		} else {
			continue
		}

		atom, err := str.interner_intern_copy(&b.sem.interner, name)
		if err != nil {
			b.oom_hit = true
			return
		}
		if _, a_err := append(
			&b.sem.keyframe_refs,
			Keyframe_Ref_Entry{
				atom         = atom,
				name         = str.interner_str(&b.sem.interner, atom),
				rule_id      = rule_id,
				decl_node_id = decl.id,
				span         = cv.span,
				resolved_id  = css_syntax.KEYFRAME_ID_NONE,
			},
		); a_err != nil {
			b.oom_hit = true
			return
		}
	}
}

@(private = "file", require_results)
_is_animation_shorthand_keyword :: proc "contextless" (name: string) -> bool {
	return css_syntax.ascii_ieq(name, "infinite") ||
		css_syntax.ascii_ieq(name, "normal") ||
		css_syntax.ascii_ieq(name, "reverse") ||
		css_syntax.ascii_ieq(name, "alternate") ||
		css_syntax.ascii_ieq(name, "alternate-reverse") ||
		css_syntax.ascii_ieq(name, "forwards") ||
		css_syntax.ascii_ieq(name, "backwards") ||
		css_syntax.ascii_ieq(name, "both") ||
		css_syntax.ascii_ieq(name, "running") ||
		css_syntax.ascii_ieq(name, "paused") ||
		css_syntax.ascii_ieq(name, "ease") ||
		css_syntax.ascii_ieq(name, "ease-in") ||
		css_syntax.ascii_ieq(name, "ease-out") ||
		css_syntax.ascii_ieq(name, "ease-in-out") ||
		css_syntax.ascii_ieq(name, "linear") ||
		css_syntax.ascii_ieq(name, "step-start") ||
		css_syntax.ascii_ieq(name, "step-end") ||
		css_syntax.ascii_ieq(name, "auto")
}

// Resolve all collected `animation` / `animation-name` references against registered `@keyframes`.
@(private)
_resolve_all_keyframe_refs :: proc(b: ^_Semantic_Builder) {
	sem := b.sem
	for i in 0 ..< len(sem.keyframe_refs) {
		atom := sem.keyframe_refs[i].atom
		if kf_id, ok := sem.keyframes_by_atom[atom]; ok {
			sem.keyframe_refs[i].resolved_id = kf_id
			if int(kf_id) < len(sem.keyframes) {
				sem.keyframes[kf_id].is_used = true
				sem.keyframes[kf_id].use_count += 1
			}
		}
	}
}

// =============================================================================
// `@container` Registry (`container-name`, `container`, and `@container <name>`)
// =============================================================================

@(private)
_collect_container_decls :: proc(
	b: ^_Semantic_Builder,
	decl: ^css_ast.Declaration,
	rule_id: css_syntax.Rule_Id,
) {
	if decl == nil || len(decl.values) == 0 {
		return
	}
	is_container_name := css_syntax.ascii_ieq(decl.name, "container-name")
	is_container_short := !is_container_name && css_syntax.ascii_ieq(decl.name, "container")
	if !is_container_name && !is_container_short {
		return
	}

	for cv in decl.values {
		// In `container: <container-name> [ / <container-type> ]?`, stop at `/`.
		if is_container_short && cv.kind == .Delim && cv.delim == '/' {
			break
		}
		if cv.kind != .Ident {
			continue
		}
		name := _cv_ident_text(b.sf, cv)
		if len(name) == 0 ||
		   css_syntax.ascii_ieq(name, "none") ||
		   css_syntax.lookup_css_wide_keyword(name) != .None {
			continue
		}
		_record_container_entry(b, name, decl.id, rule_id, cv.span, is_decl = true)
	}
}

@(private)
_register_container_query_ref :: proc(
	b: ^_Semantic_Builder,
	rule: ^css_ast.Container_Rule,
	rule_id: css_syntax.Rule_Id,
) {
	if rule == nil || len(rule.name) == 0 {
		return
	}
	_record_container_entry(b, rule.name, rule.id, rule_id, rule.name_span, is_decl = false)
}

@(private = "file")
_record_container_entry :: proc(
	b: ^_Semantic_Builder,
	name: string,
	node_id: css_syntax.Node_Id,
	rule_id: css_syntax.Rule_Id,
	span: sp.Span,
	is_decl: bool,
) {
	atom, err := str.interner_intern_copy(&b.sem.interner, name)
	if err != nil {
		b.oom_hit = true
		return
	}

	if existing_id, ok := b.sem.containers_by_atom[atom]; ok {
		if int(existing_id) < len(b.sem.containers) {
			entry := &b.sem.containers[existing_id]
			if is_decl {
				if entry.decl_count == 0 {
					entry.node_id = node_id
					entry.rule_id = rule_id
					entry.span = span
				}
				entry.decl_count += 1
			} else {
				entry.ref_count += 1
			}
		}
		return
	}

	id := css_syntax.Container_Id(len(b.sem.containers))
	if _, a_err := append(
		&b.sem.containers,
		Container_Entry{
			atom       = atom,
			name       = str.interner_str(&b.sem.interner, atom),
			node_id    = node_id,
			rule_id    = rule_id,
			span       = span,
			decl_count = 1 if is_decl else 0,
			ref_count  = 0 if is_decl else 1,
		},
	); a_err != nil {
		b.oom_hit = true
		return
	}

	b.sem.containers_by_atom[atom] = id
}

// =============================================================================
// 2025/2026 `@function --name(...)` Registry
// =============================================================================

@(private)
_register_function_rule :: proc(
	b: ^_Semantic_Builder,
	rule: ^css_ast.Function_Rule,
	rule_id: css_syntax.Rule_Id,
) {
	if rule == nil || len(rule.name) == 0 {
		return
	}
	atom, err := str.interner_intern_copy(&b.sem.interner, rule.name)
	if err != nil {
		b.oom_hit = true
		return
	}

	idx := u32(len(b.sem.functions))
	param_count := u16(min(len(rule.params), int(max(u16))))
	if _, a_err := append(
		&b.sem.functions,
		Function_Entry{
			atom        = atom,
			name        = str.interner_str(&b.sem.interner, atom),
			node_id     = rule.id,
			rule_id     = rule_id,
			span        = rule.span,
			param_count = param_count,
			has_return  = len(rule.return_type) > 0,
		},
	); a_err != nil {
		b.oom_hit = true
		return
	}

	b.sem.functions_by_atom[atom] = idx
}
