#+vet explicit-allocators
#+private
package css_semantic

import "core:mem"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import "mimir:str"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

MAX_SEMANTIC_DEPTH :: u32(512)

_Semantic_Builder :: struct {
	a:                     ^arena.Arena,
	sem:                   ^Semantic_Model,
	sf:                    ^source.Source_File,
	bag:                   ^diag.Diag_Bag,
	opts:                  Css_Semantic_Options,
	alloc:                 mem.Allocator,
	had_errors:            bool,
	oom_hit:               bool,

	// Active rule / cascade traversal state
	current_rule_id:       css_syntax.Rule_Id,
	current_layer_id:      css_syntax.Layer_Id,
	conditional_depth:     u16,
	next_layer_order:      u32,
	max_expanded:          u32,

	// Parent-scoped layer lookup `(parent_id << 32) | short_atom` so anonymous sub-layers never collide.
	layer_by_parent_short: map[u64]css_syntax.Layer_Id,

	// Reusable arena-backed byte buffer for canonical selector & dotted layer formatting
	scratch:               [dynamic]u8,
}

_map_set :: proc(b: ^_Semantic_Builder, m: ^map[$K]$V, key: K, val: V) -> bool {
	_, val_ptr, _, err := map_entry(m, key)
	if err != nil {
		b.oom_hit = true
		return false
	}
	val_ptr^ = val
	return true
}

@(require_results)
_builder_init :: proc(
	b: ^_Semantic_Builder,
	a: ^arena.Arena,
	sem: ^Semantic_Model,
	sheet: ^css_ast.Stylesheet,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	opts: Css_Semantic_Options,
	alloc: mem.Allocator,
) -> bool {
	b^ = _Semantic_Builder{
		a                = a,
		sem              = sem,
		sf               = sf,
		bag              = bag,
		opts             = opts,
		alloc            = alloc,
		current_rule_id  = css_syntax.RULE_ID_NONE,
		current_layer_id = css_syntax.LAYER_ID_NONE,
		max_expanded     = opts.max_expanded_selectors_per_rule if opts.max_expanded_selectors_per_rule > 0 else DEFAULT_MAX_EXPANDED_SELECTORS_PER_RULE,
	}

	sem^ = Semantic_Model{
		source_id              = sheet.source_id,
		embedding              = sheet.embedding,
		custom_properties_open = opts.custom_properties_open,
		allocator              = alloc,
	}

	nc := int(sheet.node_count)
	top_est := len(sheet.items) + len(sheet.items) / 8
	rule_cap := min(max(top_est, nc / 6, 8), 262144)
	decl_cap := min(max(nc / 4, 16), 524288)
	interner_cap := u32(min(max(nc / 8, 64), 65536))

	if str.interner_init(&sem.interner, {initial_cap = interner_cap}, alloc) != nil {
		b.oom_hit = true
		return false
	}

	rules, r_err := make(#soa[dynamic]Rule_Entry, 0, rule_cap, alloc)
	if r_err != nil {
		b.oom_hit = true
		return false
	}
	sem.rules = rules

	rule_spans, rs_err := make([dynamic]Rule_Span_Entry, 0, rule_cap, alloc)
	if rs_err != nil {
		b.oom_hit = true
		return false
	}
	sem.rule_spans = rule_spans

	sels, sel_err := make([dynamic]Resolved_Selector, 0, rule_cap, alloc)
	if sel_err != nil {
		b.oom_hit = true
		return false
	}
	sem.selectors = sels

	decls, d_err := make([dynamic]^css_ast.Declaration, 0, decl_cap, alloc)
	if d_err != nil {
		b.oom_hit = true
		return false
	}
	sem.declarations = decls

	root_decls, rd_err := make([dynamic]^css_ast.Declaration, 0, 0, alloc)
	if rd_err != nil {
		b.oom_hit = true
		return false
	}
	sem.root_declarations = root_decls

	cprops, cp_err := make(#soa[dynamic]Custom_Prop_Entry, 0, 8, alloc)
	if cp_err != nil {
		b.oom_hit = true
		return false
	}
	sem.custom_props = cprops

	vrefs, vr_err := make(#soa[dynamic]Var_Ref_Entry, 0, 8, alloc)
	if vr_err != nil {
		b.oom_hit = true
		return false
	}
	sem.var_refs = vrefs

	sem.custom_prop_head = make(map[str.Atom]css_syntax.Custom_Prop_Id, 0, alloc)
	sem.global_custom_props = make(map[str.Atom]css_syntax.Custom_Prop_Id, 0, alloc)
	sem.rule_custom_props = make(map[u64]css_syntax.Custom_Prop_Id, 0, alloc)
	sem.at_properties = make([dynamic]At_Property_Entry, 0, 0, alloc)
	sem.last_valid_at_property = make(map[str.Atom]css_syntax.At_Property_Id, 0, alloc)
	syn_props, sp_err := make(map[str.Atom]bool, len(opts.synthetic_custom_properties), alloc)
	if sp_err != nil {
		b.oom_hit = true
		return false
	}
	sem.synthetic_props = syn_props

	sem.layers = make([dynamic]Layer_Entry, 0, 0, alloc)
	sem.layer_by_full_name = make(map[str.Atom]css_syntax.Layer_Id, 0, alloc)
	b.layer_by_parent_short = make(map[u64]css_syntax.Layer_Id, 0, alloc)
	sem.keyframes = make([dynamic]Keyframe_Entry, 0, 0, alloc)
	sem.keyframes_by_atom = make(map[str.Atom]css_syntax.Keyframe_Id, 0, alloc)
	sem.keyframe_refs = make([dynamic]Keyframe_Ref_Entry, 0, 0, alloc)
	sem.containers = make([dynamic]Container_Entry, 0, 0, alloc)
	sem.containers_by_atom = make(map[str.Atom]css_syntax.Container_Id, 0, alloc)
	sem.functions = make([dynamic]Function_Entry, 0, 0, alloc)
	sem.functions_by_atom = make(map[str.Atom]u32, 0, alloc)

	scratch, sc_err := make([dynamic]u8, 0, 128, alloc)
	if sc_err != nil {
		b.oom_hit = true
		return false
	}
	b.scratch = scratch

	// Seed host-provided synthetic custom properties.
	for sp_prop in opts.synthetic_custom_properties {
		if len(sp_prop.name) == 0 {
			continue
		}
		atom, i_err := str.interner_intern_copy(&sem.interner, sp_prop.name)
		if i_err != nil {
			b.oom_hit = true
			return false
		}
		if !_map_set(b, &sem.synthetic_props, atom, sp_prop.is_global) {
			return false
		}
	}

	return true
}

_emit_diag :: proc(
	b: ^_Semantic_Builder,
	code: diag.Diag_Code,
	span: sp.Span,
	tag: string,
	found: string = "",
	expected: string = "",
	hint: string = "",
	severity: diag.Severity = .Error,
) {
	if severity == .Error {
		b.had_errors = true
	}
	if b.bag == nil {
		return
	}
	diag.bag_push(
		b.bag,
		diag.Diagnostic{
			span      = span,
			source_id = b.sem.source_id,
			code      = code,
			severity  = severity,
			tag       = tag,
			expected  = expected,
			found     = found,
			hint      = hint,
		},
	)
}

// =============================================================================
// Rule Tree Construction & Single-Pass AST Traversal
// =============================================================================

_builder_analyze_stylesheet :: proc(b: ^_Semantic_Builder, sheet: ^css_ast.Stylesheet) {
	top_child_tail := css_syntax.RULE_ID_NONE
	_visit_top_level_items(b, sheet.items, &top_child_tail)
}

@(private = "file")
_visit_top_level_items :: proc(
	b: ^_Semantic_Builder,
	items: []css_ast.Block_Item,
	child_tail: ^css_syntax.Rule_Id,
) {
	for item in items {
		if b.oom_hit {
			return
		}
		switch n in item {
		case ^css_ast.Declaration:
			if n != nil {
				if _, err := append(&b.sem.root_declarations, n); err != nil {
					b.oom_hit = true
					return
				}
				_process_declaration(b, n, css_syntax.RULE_ID_NONE, is_global_scope = true)
			}
		case ^css_ast.Nested_Declarations:
			if n != nil {
				for d in n.declarations {
					if d != nil {
						if _, err := append(&b.sem.root_declarations, d); err != nil {
							b.oom_hit = true
							return
						}
						_process_declaration(b, d, css_syntax.RULE_ID_NONE, is_global_scope = true)
					}
				}
			}
		case ^css_ast.Style_Rule,
		     ^css_ast.Media_Rule,
		     ^css_ast.Supports_Rule,
		     ^css_ast.Container_Rule,
		     ^css_ast.Scope_Rule,
		     ^css_ast.Starting_Style_Rule,
		     ^css_ast.Layer_Block_Rule,
		     ^css_ast.Document_Rule,
		     ^css_ast.Layer_Statement_Rule,
		     ^css_ast.Import_Rule,
		     ^css_ast.Namespace_Rule,
		     ^css_ast.Charset_Rule,
		     ^css_ast.Custom_Media_Rule,
		     ^css_ast.Keyframes_Rule,
		     ^css_ast.Property_Rule,
		     ^css_ast.Position_Try_Rule,
		     ^css_ast.View_Transition_Rule,
		     ^css_ast.Font_Face_Rule,
		     ^css_ast.Counter_Style_Rule,
		     ^css_ast.Color_Profile_Rule,
		     ^css_ast.Font_Palette_Values_Rule,
		     ^css_ast.Font_Feature_Values_Rule,
		     ^css_ast.Font_Feature_Block_Rule,
		     ^css_ast.Page_Rule,
		     ^css_ast.Page_Margin_Rule,
		     ^css_ast.Viewport_Rule,
		     ^css_ast.Function_Rule,
		     ^css_ast.Css_Module_Value_Rule,
		     ^css_ast.Tailwind_At_Rule,
		     ^css_ast.Unknown_At_Rule,
		     ^css_ast.Empty_Stmt,
		     ^css_ast.Bogus_Rule,
		     ^css_ast.Bogus_Decl,
		     ^css_ast.Bogus_At_Rule:
			_visit_non_decl_item(b, item, child_tail, depth = 0)
		}
	}
}

@(private = "file", require_results)
_push_rule :: proc(
	b: ^_Semantic_Builder,
	node_id: css_syntax.Node_Id,
	span: sp.Span,
	kind: Rule_Kind,
	is_global_scope: bool,
	parent_child_tail: ^css_syntax.Rule_Id,
) -> css_syntax.Rule_Id {
	parent_id := b.current_rule_id
	rule_id := css_syntax.Rule_Id(len(b.sem.rules))

	if _, err := append_soa(
		&b.sem.rules,
		Rule_Entry{
			span              = span,
			node_id           = node_id,
			parent_id         = parent_id,
			first_child       = css_syntax.RULE_ID_NONE,
			next_sibling      = css_syntax.RULE_ID_NONE,
			layer_id          = b.current_layer_id,
			selector_start    = 0,
			selector_count    = 0,
			decl_start        = 0,
			decl_count        = 0,
			max_specificity   = SPECIFICITY_ZERO,
			conditional_depth = b.conditional_depth,
			kind              = kind,
			is_global_scope   = is_global_scope,
		},
	); err != nil {
		b.oom_hit = true
		return css_syntax.RULE_ID_NONE
	}

	if sp.is_valid(span) {
		if _, err := append(&b.sem.rule_spans, Rule_Span_Entry{span = span, rule_id = rule_id}); err != nil {
			b.oom_hit = true
		}
	}

	if !css_syntax.rule_id_is_none(parent_id) && int(parent_id) < len(b.sem.rules) && parent_child_tail != nil {
		if css_syntax.rule_id_is_none(parent_child_tail^) {
			b.sem.rules.first_child[parent_id] = rule_id
		} else if int(parent_child_tail^) < len(b.sem.rules) {
			b.sem.rules.next_sibling[parent_child_tail^] = rule_id
		}
		parent_child_tail^ = rule_id
	}

	return rule_id
}

// Find the nearest enclosing `.Style` rule above `start_rule_id`, skipping transparent
// conditional/grouping at-rules (`@media`, `@supports`, `@container`, `@scope`, `@starting-style`, `@layer`, `@document`).
@(private = "file", require_results)
_find_enclosing_style_rule :: proc "contextless" (
	sem: ^Semantic_Model,
	start_rule_id: css_syntax.Rule_Id,
) -> css_syntax.Rule_Id {
	cur := start_rule_id
	max_steps := len(sem.rules)
	steps := 0
	for !css_syntax.rule_id_is_none(cur) && int(cur) < len(sem.rules) && steps <= max_steps {
		if sem.rules.kind[cur] == .Style {
			return cur
		}
		cur = sem.rules.parent_id[cur]
		steps += 1
	}
	return css_syntax.RULE_ID_NONE
}

// Return true iff `rule_id` or its nearest enclosing `.Style` rule is a global custom-property scope.
@(private = "file", require_results)
_is_in_global_custom_prop_scope :: proc "contextless" (
	sem: ^Semantic_Model,
	rule_id: css_syntax.Rule_Id,
) -> bool {
	if css_syntax.rule_id_is_none(rule_id) || int(rule_id) >= len(sem.rules) {
		return false
	}
	if sem.rules.is_global_scope[rule_id] {
		return true
	}
	style_id := _find_enclosing_style_rule(sem, rule_id)
	if !css_syntax.rule_id_is_none(style_id) && int(style_id) < len(sem.rules) {
		return sem.rules.is_global_scope[style_id]
	}
	return false
}

// Collect all direct declarations (`Declaration` + interleaved `Nested_Declarations`) contiguously
// into `sem.declarations` for `rule_id`, then visit all nested child items.
@(private = "file")
_visit_rule_body :: proc(
	b: ^_Semantic_Builder,
	rule_id: css_syntax.Rule_Id,
	items: []css_ast.Block_Item,
	depth: u32,
) {
	if depth >= MAX_SEMANTIC_DEPTH {
		return
	}
	is_global := _is_in_global_custom_prop_scope(b.sem, rule_id)
	decl_start := u32(len(b.sem.declarations))
	decl_count: u32 = 0

	// Pass 1: collect all direct and interleaved declarations contiguously for this rule.
	for item in items {
		if b.oom_hit {
			return
		}
		#partial switch n in item {
		case ^css_ast.Declaration:
			if n != nil {
				if _, err := append(&b.sem.declarations, n); err != nil {
					b.oom_hit = true
					return
				}
				decl_count += 1
				_process_declaration(b, n, rule_id, is_global)
			}
		case ^css_ast.Nested_Declarations:
			if n != nil {
				for d in n.declarations {
					if d != nil {
						if _, err := append(&b.sem.declarations, d); err != nil {
							b.oom_hit = true
							return
						}
						decl_count += 1
						_process_declaration(b, d, rule_id, is_global)
					}
				}
			}
		}
	}

	b.sem.rules.decl_start[rule_id] = decl_start
	b.sem.rules.decl_count[rule_id] = decl_count

	// Pass 2: visit nested rules and at-rules in exact source order.
	saved_rule := b.current_rule_id
	b.current_rule_id = rule_id
	child_tail := css_syntax.RULE_ID_NONE
	for item in items {
		if b.oom_hit {
			break
		}
		#partial switch _ in item {
		case ^css_ast.Declaration, ^css_ast.Nested_Declarations:
			continue
		}
		_visit_non_decl_item(b, item, &child_tail, depth + 1)
	}
	b.current_rule_id = saved_rule
}

@(private = "file")
_process_declaration :: proc(
	b: ^_Semantic_Builder,
	decl: ^css_ast.Declaration,
	rule_id: css_syntax.Rule_Id,
	is_global_scope: bool,
) {
	if decl == nil {
		return
	}
	decl_prop_atom := str.ATOM_EMPTY
	if .Is_Custom_Property in decl.flags {
		decl_prop_atom = _register_custom_prop(
			b,
			decl.name,
			rule_id,
			decl.id,
			decl.name_span,
			is_global_scope,
			.Is_Important in decl.flags,
		)
	}
	// Always scan values recursively (covers nested var() inside calc/if/color-mix/fallback even if
	// a custom AST did not set Decl_Flag.Has_Var_Ref).
	_collect_var_refs_in_values(b, decl.values, rule_id, decl.id, decl_prop_atom, 0)
	_collect_animation_refs(b, decl, rule_id)
	_collect_container_decls(b, decl, rule_id)
}

@(private = "file")
_visit_non_decl_item :: proc(
	b: ^_Semantic_Builder,
	item: css_ast.Block_Item,
	parent_child_tail: ^css_syntax.Rule_Id,
	depth: u32,
) {
	if depth >= MAX_SEMANTIC_DEPTH {
		return
	}
	switch n in item {
	case ^css_ast.Style_Rule:
		if n != nil {
			_visit_style_rule(b, n, parent_child_tail, depth)
		}

	case ^css_ast.Media_Rule:
		if n != nil {
			_visit_conditional_rule(b, n.id, n.span, .Media, n.items, parent_child_tail, depth)
		}

	case ^css_ast.Supports_Rule:
		if n != nil {
			_visit_conditional_rule(b, n.id, n.span, .Supports, n.items, parent_child_tail, depth)
		}

	case ^css_ast.Container_Rule:
		if n != nil {
			saved_cond := b.conditional_depth
			if b.conditional_depth < max(u16) {
				b.conditional_depth += 1
			}
			rule_id := _push_rule(b, n.id, n.span, .Container, false, parent_child_tail)
			if !css_syntax.rule_id_is_none(rule_id) {
				_register_container_query_ref(b, n, rule_id)
				_visit_rule_body(b, rule_id, n.items, depth + 1)
			}
			b.conditional_depth = saved_cond
		}

	case ^css_ast.Scope_Rule:
		if n != nil {
			_visit_conditional_rule(b, n.id, n.span, .Scope, n.items, parent_child_tail, depth)
		}

	case ^css_ast.Starting_Style_Rule:
		if n != nil {
			_visit_conditional_rule(b, n.id, n.span, .Starting_Style, n.items, parent_child_tail, depth)
		}

	case ^css_ast.Document_Rule:
		if n != nil {
			_visit_conditional_rule(b, n.id, n.span, .Document, n.items, parent_child_tail, depth)
		}

	case ^css_ast.Layer_Block_Rule:
		if n != nil {
			_visit_layer_block_rule(b, n, parent_child_tail, depth)
		}

	case ^css_ast.Layer_Statement_Rule:
		if n != nil {
			for ln in n.names {
				_ = _register_layer_parts(b, b.current_layer_id, ln.parts, n.id, ln.span)
			}
		}

	case ^css_ast.Import_Rule:
		if n != nil && n.has_layer {
			if .Anonymous_Layer in n.flags || len(n.layer_name) == 0 {
				_ = _register_anonymous_layer(b, b.current_layer_id, n.id, n.layer_span)
			} else {
				_ = _register_layer_dotted_string(b, b.current_layer_id, n.layer_name, n.id, n.layer_span)
			}
		}

	case ^css_ast.Property_Rule:
		if n != nil {
			_register_at_property(b, n)
		}

	case ^css_ast.Keyframes_Rule:
		if n != nil {
			_register_keyframes(b, n)
			for blk in n.blocks {
				for d in blk.declarations {
					_process_declaration(b, d, b.current_rule_id, false)
				}
			}
		}

	case ^css_ast.Function_Rule:
		if n != nil {
			_visit_function_rule(b, n, parent_child_tail, depth)
		}

	case ^css_ast.Tailwind_At_Rule:
		if n != nil && n.has_block {
			is_theme := n.kind == .Theme
			_visit_auxiliary_items(b, n.items, is_global_scope = is_theme, parent_child_tail = parent_child_tail, depth = depth + 1)
		}

	case ^css_ast.Position_Try_Rule:
		if n != nil {
			_scan_descriptor_decls(b, n.declarations)
		}
	case ^css_ast.View_Transition_Rule:
		if n != nil {
			_scan_descriptor_decls(b, n.declarations)
		}
	case ^css_ast.Font_Face_Rule:
		if n != nil {
			_scan_descriptor_decls(b, n.declarations)
		}
	case ^css_ast.Counter_Style_Rule:
		if n != nil {
			_scan_descriptor_decls(b, n.declarations)
		}
	case ^css_ast.Color_Profile_Rule:
		if n != nil {
			_scan_descriptor_decls(b, n.declarations)
		}
	case ^css_ast.Font_Palette_Values_Rule:
		if n != nil {
			_scan_descriptor_decls(b, n.declarations)
		}
	case ^css_ast.Font_Feature_Block_Rule:
		if n != nil {
			_scan_descriptor_decls(b, n.declarations)
		}
	case ^css_ast.Viewport_Rule:
		if n != nil {
			_scan_descriptor_decls(b, n.declarations)
		}
	case ^css_ast.Font_Feature_Values_Rule:
		if n != nil {
			_visit_auxiliary_items(b, n.items, is_global_scope = false, parent_child_tail = parent_child_tail, depth = depth + 1)
		}
	case ^css_ast.Page_Rule:
		if n != nil {
			_visit_auxiliary_items(b, n.items, is_global_scope = false, parent_child_tail = parent_child_tail, depth = depth + 1)
		}
	case ^css_ast.Page_Margin_Rule:
		if n != nil {
			_visit_auxiliary_items(b, n.items, is_global_scope = false, parent_child_tail = parent_child_tail, depth = depth + 1)
		}
	case ^css_ast.Unknown_At_Rule:
		if n != nil && len(n.items) > 0 {
			_visit_auxiliary_items(b, n.items, is_global_scope = false, parent_child_tail = parent_child_tail, depth = depth + 1)
		}

	case ^css_ast.Declaration,
	     ^css_ast.Nested_Declarations,
	     ^css_ast.Namespace_Rule,
	     ^css_ast.Charset_Rule,
	     ^css_ast.Custom_Media_Rule,
	     ^css_ast.Css_Module_Value_Rule,
	     ^css_ast.Empty_Stmt,
	     ^css_ast.Bogus_Rule,
	     ^css_ast.Bogus_Decl,
	     ^css_ast.Bogus_At_Rule:
	}
}

@(private = "file")
_visit_style_rule :: proc(
	b: ^_Semantic_Builder,
	rule: ^css_ast.Style_Rule,
	parent_child_tail: ^css_syntax.Rule_Id,
	depth: u32,
) {
	parent_style_id := _find_enclosing_style_rule(b.sem, b.current_rule_id)
	has_parent_style := !css_syntax.rule_id_is_none(parent_style_id)

	is_global := !has_parent_style && _style_rule_is_global_scope(rule.selectors)
	rule_id := _push_rule(b, rule.id, rule.span, .Style, is_global, parent_child_tail)
	if css_syntax.rule_id_is_none(rule_id) {
		return
	}

	parent_sel_start: u32 = 0
	parent_sel_count: u32 = 0
	parent_max := SPECIFICITY_ZERO
	if has_parent_style {
		parent_sel_start = b.sem.rules.selector_start[parent_style_id]
		parent_sel_count = b.sem.rules.selector_count[parent_style_id]
		parent_max = b.sem.rules.max_specificity[parent_style_id]
	}

	sel_start := u32(len(b.sem.selectors))
	added, max_spec, oom := _expand_rule_selectors(
		&b.sem.selectors,
		&b.scratch,
		rule_id,
		rule.selectors,
		parent_sel_start,
		parent_sel_count,
		parent_max,
		b.max_expanded,
		b.sf,
		b.alloc,
	)
	if oom {
		b.oom_hit = true
		return
	}

	b.sem.rules.selector_start[rule_id] = sel_start
	b.sem.rules.selector_count[rule_id] = added
	b.sem.rules.max_specificity[rule_id] = max_spec

	_visit_rule_body(b, rule_id, rule.items, depth + 1)
}

@(private = "file")
_visit_conditional_rule :: proc(
	b: ^_Semantic_Builder,
	node_id: css_syntax.Node_Id,
	span: sp.Span,
	kind: Rule_Kind,
	items: []css_ast.Block_Item,
	parent_child_tail: ^css_syntax.Rule_Id,
	depth: u32,
) {
	saved_cond := b.conditional_depth
	if b.conditional_depth < max(u16) {
		b.conditional_depth += 1
	}
	rule_id := _push_rule(b, node_id, span, kind, false, parent_child_tail)
	if !css_syntax.rule_id_is_none(rule_id) {
		_visit_rule_body(b, rule_id, items, depth + 1)
	}
	b.conditional_depth = saved_cond
}

@(private = "file")
_visit_layer_block_rule :: proc(
	b: ^_Semantic_Builder,
	rule: ^css_ast.Layer_Block_Rule,
	parent_child_tail: ^css_syntax.Rule_Id,
	depth: u32,
) {
	saved_layer := b.current_layer_id
	layer_id: css_syntax.Layer_Id
	if .Anonymous_Layer in rule.flags || len(rule.name.parts) == 0 {
		layer_id = _register_anonymous_layer(b, saved_layer, rule.id, rule.span)
	} else {
		layer_id = _register_layer_parts(b, saved_layer, rule.name.parts, rule.id, rule.name.span)
	}
	b.current_layer_id = layer_id

	rule_id := _push_rule(b, rule.id, rule.span, .Layer, false, parent_child_tail)
	if !css_syntax.rule_id_is_none(rule_id) {
		_visit_rule_body(b, rule_id, rule.items, depth + 1)
	}

	b.current_layer_id = saved_layer
}

@(private = "file")
_visit_function_rule :: proc(
	b: ^_Semantic_Builder,
	rule: ^css_ast.Function_Rule,
	parent_child_tail: ^css_syntax.Rule_Id,
	depth: u32,
) {
	rule_id := _push_rule(b, rule.id, rule.span, .Function, false, parent_child_tail)
	if css_syntax.rule_id_is_none(rule_id) {
		return
	}
	_register_function_rule(b, rule, rule_id)

	// Register `@function` typed parameters (`--param`) in the function rule's local custom-property scope
	// so `var(--param)` inside `result: ...` resolves cleanly.
	for param in rule.params {
		param_atom := str.ATOM_EMPTY
		if len(param.name) > 0 {
			param_atom = _register_custom_prop(b, param.name, rule_id, rule.id, param.name_span, false, false)
		}
		_collect_var_refs_in_values(b, param.default_value, rule_id, rule.id, param_atom, 0)
	}

	_visit_rule_body(b, rule_id, rule.items, depth + 1)
}

@(private = "file")
_scan_descriptor_decls :: proc(b: ^_Semantic_Builder, decls: []^css_ast.Declaration) {
	for d in decls {
		if d != nil {
			_process_declaration(b, d, b.current_rule_id, false)
		}
	}
}

@(private = "file")
_visit_auxiliary_items :: proc(
	b: ^_Semantic_Builder,
	items: []css_ast.Block_Item,
	is_global_scope: bool,
	parent_child_tail: ^css_syntax.Rule_Id,
	depth: u32,
) {
	if depth >= MAX_SEMANTIC_DEPTH {
		return
	}
	for item in items {
		if b.oom_hit {
			return
		}
		#partial switch n in item {
		case ^css_ast.Declaration:
			if n != nil {
				_process_declaration(b, n, b.current_rule_id, is_global_scope)
			}
		case ^css_ast.Nested_Declarations:
			if n != nil {
				for d in n.declarations {
					_process_declaration(b, d, b.current_rule_id, is_global_scope)
				}
			}
		case:
			_visit_non_decl_item(b, item, parent_child_tail, depth + 1)
		}
	}
}
