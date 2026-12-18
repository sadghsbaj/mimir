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

// Return true iff `layer_id` is anonymous or nested beneath an anonymous `@layer {}` block.
@(private = "file", require_results)
_layer_has_anon_ancestor :: proc "contextless" (
	layers: []Layer_Entry,
	layer_id: css_syntax.Layer_Id,
) -> bool {
	if css_syntax.layer_id_is_none(layer_id) || int(layer_id) >= len(layers) {
		return false
	}
	// Named layers under an anonymous ancestor keep `full_name == ""`, so checking `is_anonymous || len(full_name) == 0` is O(1).
	l := layers[layer_id]
	return l.is_anonymous || len(l.full_name) == 0
}

@(private = "file", require_results)
_pack_layer_short_key :: #force_inline proc "contextless" (
	parent_id: css_syntax.Layer_Id,
	short_atom: str.Atom,
) -> u64 {
	return (u64(parent_id) << 32) | u64(short_atom)
}

// Register a single layer name segment `seg` beneath `cur_parent`, updating `b.scratch` for named layers.
@(private = "file", require_results)
_register_layer_segment :: proc(
	b: ^_Semantic_Builder,
	cur_parent: css_syntax.Layer_Id,
	seg: string,
	has_anon_ancestor: bool,
	node_id: css_syntax.Node_Id,
	span: sp.Span,
) -> css_syntax.Layer_Id {
	short_atom, sa_err := str.interner_intern_copy(&b.sem.interner, seg)
	if sa_err != nil {
		b.oom_hit = true
		return css_syntax.LAYER_ID_NONE
	}
	stable_short := str.interner_str(&b.sem.interner, short_atom)

	if !has_anon_ancestor {
		if len(b.scratch) > 0 {
			if !_buf_write_byte(&b.scratch, '.') {
				b.oom_hit = true
				return css_syntax.LAYER_ID_NONE
			}
		}
		if !_buf_write_str(&b.scratch, seg) {
			b.oom_hit = true
			return css_syntax.LAYER_ID_NONE
		}
	}

	pk := _pack_layer_short_key(cur_parent, short_atom)
	if existing_id, exists := b.layer_by_parent_short[pk]; exists {
		if int(existing_id) < len(b.sem.layers) {
			b.sem.layers[existing_id].decl_count += 1
		}
		return existing_id
	}

	full_atom := str.ATOM_EMPTY
	stable_full := ""
	if !has_anon_ancestor {
		full_candidate := string(b.scratch[:])
		fa, fa_err := str.interner_intern_copy(&b.sem.interner, full_candidate)
		if fa_err != nil {
			b.oom_hit = true
			return css_syntax.LAYER_ID_NONE
		}
		full_atom = fa
		stable_full = str.interner_str(&b.sem.interner, full_atom)
	}

	id := css_syntax.Layer_Id(len(b.sem.layers))
	order := b.next_layer_order
	b.next_layer_order += 1

	if _, a_err := append(
		&b.sem.layers,
		Layer_Entry{
			atom          = full_atom,
			short_name    = stable_short,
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

	if !_map_set(b, &b.layer_by_parent_short, pk, id) {
		return css_syntax.LAYER_ID_NONE
	}
	if !has_anon_ancestor {
		if !_map_set(b, &b.sem.layer_by_full_name, full_atom, id) {
			return css_syntax.LAYER_ID_NONE
		}
	}
	return id
}

// Register a dotted `@layer` name (e.g., `["a", "b", "c"]`) relative to `parent_layer`,
// creating any missing intermediate parent layers in first-seen declaration order.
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
	has_anon := _layer_has_anon_ancestor(b.sem.layers[:], parent_layer)
	clear(&b.scratch)
	if !has_anon && !css_syntax.layer_id_is_none(parent_layer) && int(parent_layer) < len(b.sem.layers) {
		if !_buf_write_str(&b.scratch, b.sem.layers[parent_layer].full_name) {
			b.oom_hit = true
			return css_syntax.LAYER_ID_NONE
		}
	}

	seg_count := 0
	for seg in parts {
		if len(seg) == 0 {
			continue
		}
		seg_count += 1
		cur_parent = _register_layer_segment(b, cur_parent, seg, has_anon, node_id, span)
		if b.oom_hit {
			return css_syntax.LAYER_ID_NONE
		}
	}
	if seg_count == 0 {
		return _register_anonymous_layer(b, parent_layer, node_id, span)
	}
	return cur_parent
}

// Register a dotted layer name given as a single `"a.b.c"` string (used by `@import ... layer(a.b.c)`).
// Iterates dot segments directly with no fixed depth limit.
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

	cur_parent := parent_layer
	has_anon := _layer_has_anon_ancestor(b.sem.layers[:], parent_layer)
	clear(&b.scratch)
	if !has_anon && !css_syntax.layer_id_is_none(parent_layer) && int(parent_layer) < len(b.sem.layers) {
		if !_buf_write_str(&b.scratch, b.sem.layers[parent_layer].full_name) {
			b.oom_hit = true
			return css_syntax.LAYER_ID_NONE
		}
	}

	seg_count := 0
	start := 0
	for i := 0; i <= len(dotted); i += 1 {
		if i == len(dotted) || dotted[i] == '.' {
			seg := dotted[start:i]
			start = i + 1
			if len(seg) == 0 {
				continue
			}
			seg_count += 1
			cur_parent = _register_layer_segment(b, cur_parent, seg, has_anon, node_id, span)
			if b.oom_hit {
				return css_syntax.LAYER_ID_NONE
			}
		}
	}
	if seg_count == 0 {
		return _register_anonymous_layer(b, parent_layer, node_id, span)
	}
	return cur_parent
}

// Assign true CSS Cascade Level 5 hierarchical `cascade_order` via an iterative post-order DFS
// over the `@layer` forest so sub-layers always sort strictly BEFORE their parent layer
// (e.g., `@layer a, b; @layer a.sub {}` -> `order(a.sub) < order(a) < order(b)`).
@(private)
_finalize_layer_cascade_order :: proc(b: ^_Semantic_Builder) {
	layers := b.sem.layers[:]
	n := len(layers)
	if n == 0 {
		return
	}
	if n == 1 {
		layers[0].cascade_order = 0
		return
	}

	NONE :: max(u32)
	first_child, err1 := make([]u32, n, b.alloc)
	last_child, err2 := make([]u32, n, b.alloc)
	next_sib, err3 := make([]u32, n, b.alloc)
	if err1 != nil || err2 != nil || err3 != nil {
		b.oom_hit = true
		return
	}
	for i in 0 ..< n {
		first_child[i] = NONE
		last_child[i] = NONE
		next_sib[i] = NONE
	}

	root_head := NONE
	root_tail := NONE
	for i in 0 ..< n {
		uid := u32(i)
		pid := layers[i].parent_id
		if css_syntax.layer_id_is_none(pid) || int(pid) >= n || int(pid) == i {
			if root_head == NONE {
				root_head = uid
			} else {
				next_sib[root_tail] = uid
			}
			root_tail = uid
		} else {
			p := u32(pid)
			if first_child[p] == NONE {
				first_child[p] = uid
			} else {
				next_sib[last_child[p]] = uid
			}
			last_child[p] = uid
		}
	}

	Frame :: struct {
		node:       u32,
		next_child: u32,
	}
	stack, err4 := make([dynamic]Frame, 0, min(n, 64), b.alloc)
	if err4 != nil {
		b.oom_hit = true
		return
	}

	order: u32 = 0
	cur_root := root_head
	for cur_root != NONE {
		if _, err := append(&stack, Frame{node = cur_root, next_child = first_child[cur_root]}); err != nil {
			b.oom_hit = true
			return
		}
		for len(stack) > 0 {
			top := &stack[len(stack) - 1]
			ch := top.next_child
			if ch != NONE {
				top.next_child = next_sib[ch]
				if _, err := append(&stack, Frame{node = ch, next_child = first_child[ch]}); err != nil {
					b.oom_hit = true
					return
				}
			} else {
				layers[top.node].cascade_order = order
				order += 1
				pop(&stack)
			}
		}
		cur_root = next_sib[cur_root]
	}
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
		_ = _map_set(b, &b.sem.keyframes_by_atom, atom, id)
	}
}

// Collect animation keyframe references from `animation-name` or `animation` shorthand declarations.
@(private)
_collect_animation_refs :: proc(
	b: ^_Semantic_Builder,
	decl: ^css_ast.Declaration,
	rule_id: css_syntax.Rule_Id,
) {
	if decl == nil || len(decl.values) == 0 || len(decl.name) < 9 {
		return
	}
	b0 := decl.name[0] | 0x20
	if b0 != 'a' && (decl.name[0] != '-' || decl.name[1] == '-') {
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
		if cv.kind == .Ident || cv.kind == .Dashed_Ident {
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
	if decl == nil || len(decl.values) == 0 || len(decl.name) < 9 {
		return
	}
	if (decl.name[0] | 0x20) != 'c' {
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
		if cv.kind != .Ident && cv.kind != .Dashed_Ident {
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

	_ = _map_set(b, &b.sem.containers_by_atom, atom, id)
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

	_ = _map_set(b, &b.sem.functions_by_atom, atom, idx)
}
