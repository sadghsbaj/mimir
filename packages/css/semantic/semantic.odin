#+vet explicit-allocators
package css_semantic

import "core:mem"
import "core:slice"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import "mimir:str"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"
import css_values "mimir_css:values"

// Semantic rule classification for CSS style rules, conditional/grouping at-rules, and `@function`.
Rule_Kind :: enum u8 {
	Style          = 0,
	Media          = 1,
	Supports       = 2,
	Container      = 3,
	Scope          = 4,
	Starting_Style = 5,
	Layer          = 6,
	Document       = 7,
	Function       = 8,
}

#assert(size_of(Rule_Kind) == 1)

// Columnar SoA record representing a CSS rule in the rule tree.
// `#soa_split` decomposes `span` into parallel `start`/`end` u32 columns.
Rule_Entry :: struct {
	#soa_split span:   sp.Span,
	node_id:           css_syntax.Node_Id,
	parent_id:         css_syntax.Rule_Id,
	first_child:       css_syntax.Rule_Id,
	next_sibling:      css_syntax.Rule_Id,
	layer_id:          css_syntax.Layer_Id,
	selector_start:    u32,
	selector_count:    u32,
	decl_start:        u32,
	decl_count:        u32,
	max_specificity:   Specificity,
	conditional_depth: u16,
	kind:              Rule_Kind,
	is_global_scope:   bool,
}

// Compact span-index record sorted by `(span.start ASC, span.end DESC, rule_id ASC)` for O(log R) `rule_at_offset`.
Rule_Span_Entry :: struct {
	span:    sp.Span,
	rule_id: css_syntax.Rule_Id,
}

// Configuration for `css_semantic.analyze`. Zero value `{}` provides safe defaults:
// max_expanded_selectors_per_rule = 64, diagnostics off, closed custom-property universe, `mimir_css:values` `@property` validator.
Css_Semantic_Options :: struct {
	synthetic_custom_properties:     []Synthetic_Custom_Property,
	custom_properties_open:          bool,
	check_diagnostics:               bool,
	max_expanded_selectors_per_rule: u32,
	property_syntax_validator:       Property_Syntax_Validator,
	property_syntax_user_data:       rawptr,
}

// Complete arena-allocated semantic model for a CSS stylesheet or embedded style fragment.
Semantic_Model :: struct {
	interner:               str.Interner,
	rules:                  #soa[dynamic]Rule_Entry,
	rule_spans:             [dynamic]Rule_Span_Entry,
	selectors:              [dynamic]Resolved_Selector,
	declarations:           [dynamic]^css_ast.Declaration,
	root_declarations:      [dynamic]^css_ast.Declaration,

	// Custom properties, `@property` registrations, and `var()` references
	custom_props:           #soa[dynamic]Custom_Prop_Entry,
	custom_prop_head:       map[str.Atom]css_syntax.Custom_Prop_Id,
	global_custom_props:    map[str.Atom]css_syntax.Custom_Prop_Id,
	rule_custom_props:      map[u64]css_syntax.Custom_Prop_Id,
	at_properties:          [dynamic]At_Property_Entry,
	last_valid_at_property: map[str.Atom]css_syntax.At_Property_Id,
	synthetic_props:        map[str.Atom]bool,
	var_refs:               #soa[dynamic]Var_Ref_Entry,

	// Cascade & name registries
	layers:                 [dynamic]Layer_Entry,
	layer_by_full_name:     map[str.Atom]css_syntax.Layer_Id,
	keyframes:              [dynamic]Keyframe_Entry,
	keyframes_by_atom:      map[str.Atom]css_syntax.Keyframe_Id,
	keyframe_refs:          [dynamic]Keyframe_Ref_Entry,
	containers:             [dynamic]Container_Entry,
	containers_by_atom:     map[str.Atom]css_syntax.Container_Id,
	functions:              [dynamic]Function_Entry,
	functions_by_atom:      map[str.Atom]u32,

	// Metadata
	source_id:              sp.Source_Id,
	embedding:              css_syntax.Css_Embedding_Kind,
	custom_properties_open: bool,
	allocator:              mem.Allocator,
}

// Output returned by `css_semantic.analyze`.
Semantic_Result :: struct {
	sem:        ^Semantic_Model,
	has_errors: bool,
	oom_hit:    bool,
}

// Run single-pass CSS semantic analysis over `sheet` into caller-supplied arena `a`.
// Total on malformed/partial ASTs containing Bogus_* nodes. Zero implicit `context.allocator` usage.
@(require_results)
analyze :: proc(
	a: ^arena.Arena,
	sheet: ^css_ast.Stylesheet,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
	opts: Css_Semantic_Options = {},
) -> Semantic_Result {
	if a == nil || sheet == nil {
		return {}
	}

	alloc := arena.allocator(a)
	sem, sem_err := new(Semantic_Model, alloc)
	if sem_err != nil || sem == nil {
		return Semantic_Result{
			sem        = nil,
			has_errors = true,
			oom_hit    = true,
		}
	}

	b: _Semantic_Builder
	if !_builder_init(&b, a, sem, sheet, sf, bag, opts, alloc) {
		return Semantic_Result{
			sem        = sem,
			has_errors = true,
			oom_hit    = true,
		}
	}

	_builder_analyze_stylesheet(&b, sheet)
	_finalize_layer_cascade_order(&b)
	_resolve_all_var_refs(&b)
	_resolve_all_keyframe_refs(&b)

	if len(sem.rule_spans) > 1 {
		slice.sort_by(sem.rule_spans[:], proc(x, y: Rule_Span_Entry) -> bool {
			if x.span.start != y.span.start {
				return x.span.start < y.span.start
			}
			if x.span.end != y.span.end {
				return x.span.end > y.span.end
			}
			return x.rule_id < y.rule_id
		})
	}

	return Semantic_Result{
		sem        = sem,
		has_errors = b.had_errors || b.oom_hit,
		oom_hit    = b.oom_hit,
	}
}

// =============================================================================
// Public Query API (AI-Agent-First, Zero-Allocation Read-Only Queries)
// =============================================================================

// Return the innermost CSS rule containing byte `offset` in O(log R + depth), or RULE_ID_NONE.
@(require_results)
rule_at_offset :: proc "contextless" (
	sem: ^Semantic_Model,
	offset: u32,
) -> css_syntax.Rule_Id {
	if sem == nil || len(sem.rule_spans) == 0 {
		return css_syntax.RULE_ID_NONE
	}

	spans := sem.rule_spans[:]
	// Binary search for the first index `hi` with `spans[hi].span.start > offset`.
	lo := 0
	hi := len(spans)
	for lo < hi {
		mid := lo + (hi - lo) >> 1
		if spans[mid].span.start <= offset {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo == 0 {
		return css_syntax.RULE_ID_NONE
	}

	// Because rules form a nested span tree sorted by (start ASC, end DESC), the deepest rule
	// containing `offset` lies on the ancestor chain starting at `spans[lo - 1].rule_id`.
	cur := spans[lo - 1].rule_id
	max_steps := len(sem.rules)
	steps := 0
	for !css_syntax.rule_id_is_none(cur) && int(cur) < len(sem.rules) && steps <= max_steps {
		s := sp.Span{
			start = sem.rules.span.start[cur],
			end   = sem.rules.span.end[cur],
		}
		if _span_contains_rule_offset(s, offset) {
			return cur
		}
		cur = sem.rules.parent_id[cur]
		steps += 1
	}

	return css_syntax.RULE_ID_NONE
}

// Return the nesting-resolved selectors belonging to `rule_id`, or nil if invalid/none.
@(require_results)
rule_selectors :: #force_inline proc "contextless" (
	sem: ^Semantic_Model,
	rule_id: css_syntax.Rule_Id,
) -> []Resolved_Selector {
	if sem == nil || css_syntax.rule_id_is_none(rule_id) || int(rule_id) >= len(sem.rules) {
		return nil
	}
	count := sem.rules.selector_count[rule_id]
	if count == 0 {
		return nil
	}
	start := sem.rules.selector_start[rule_id]
	end := start + count
	if int(end) > len(sem.selectors) {
		return nil
	}
	return sem.selectors[start:end]
}

// Return the direct declarations (including interleaved Nested_Declarations) belonging to `rule_id`.
@(require_results)
rule_declarations :: #force_inline proc "contextless" (
	sem: ^Semantic_Model,
	rule_id: css_syntax.Rule_Id,
) -> []^css_ast.Declaration {
	if sem == nil || css_syntax.rule_id_is_none(rule_id) || int(rule_id) >= len(sem.rules) {
		return nil
	}
	count := sem.rules.decl_count[rule_id]
	if count == 0 {
		return nil
	}
	start := sem.rules.decl_start[rule_id]
	end := start + count
	if int(end) > len(sem.declarations) {
		return nil
	}
	return sem.declarations[start:end]
}

// Return the source span of `rule_id`, or SPAN_NONE if invalid.
@(require_results)
rule_span :: #force_inline proc "contextless" (
	sem: ^Semantic_Model,
	rule_id: css_syntax.Rule_Id,
) -> sp.Span {
	if sem == nil || css_syntax.rule_id_is_none(rule_id) || int(rule_id) >= len(sem.rules) {
		return sp.SPAN_NONE
	}
	return sp.Span{
		start = sem.rules.span.start[rule_id],
		end   = sem.rules.span.end[rule_id],
	}
}

// Return the total number of semantic rules recorded in `sem`.
@(require_results)
rule_count :: #force_inline proc "contextless" (sem: ^Semantic_Model) -> u32 {
	if sem == nil {
		return 0
	}
	return u32(len(sem.rules))
}

// Resolve a custom property declaration (`--name`) visible at `rule_id` in priority order:
// same rule -> ancestor rules -> global (`:root`, `html`, `:host`, `:global(:root)`, root inline/snippet).
@(require_results)
resolve_custom_property :: proc(
	sem: ^Semantic_Model,
	rule_id: css_syntax.Rule_Id,
	name: string,
) -> (
	css_syntax.Custom_Prop_Id,
	bool,
) {
	if sem == nil || len(name) == 0 {
		return css_syntax.CUSTOM_PROP_ID_NONE, false
	}
	atom, found := str.interner_lookup(&sem.interner, name)
	if !found {
		return css_syntax.CUSTOM_PROP_ID_NONE, false
	}

	cur := rule_id
	max_steps := len(sem.rules)
	steps := 0
	for !css_syntax.rule_id_is_none(cur) && int(cur) < len(sem.rules) && steps <= max_steps {
		if id, ok := sem.rule_custom_props[_pack_rule_atom(cur, atom)]; ok {
			return id, true
		}
		cur = sem.rules.parent_id[cur]
		steps += 1
	}

	if id, ok := sem.global_custom_props[atom]; ok {
		return id, true
	}

	return css_syntax.CUSTOM_PROP_ID_NONE, false
}

// Look up the last valid `@property` registration for `name` (e.g., `"--accent"`).
@(require_results)
lookup_at_property :: proc(
	sem: ^Semantic_Model,
	name: string,
) -> (
	css_syntax.At_Property_Id,
	bool,
) {
	if sem == nil || len(name) == 0 {
		return css_syntax.AT_PROPERTY_ID_NONE, false
	}
	atom, found := str.interner_lookup(&sem.interner, name)
	if !found {
		return css_syntax.AT_PROPERTY_ID_NONE, false
	}
	id, ok := sem.last_valid_at_property[atom]
	if !ok {
		return css_syntax.AT_PROPERTY_ID_NONE, false
	}
	return id, true
}

// Return the parsed `Property_Syntax` for an `@property` entry, or `({}, false)` if invalid or overridden.
@(require_results)
at_property_syntax :: #force_inline proc "contextless" (
	sem: ^Semantic_Model,
	id: css_syntax.At_Property_Id,
) -> (
	css_values.Property_Syntax,
	bool,
) {
	if sem == nil || css_syntax.at_property_id_is_none(id) || int(id) >= len(sem.at_properties) {
		return {}, false
	}
	entry := sem.at_properties[id]
	if !entry.has_parsed_syntax {
		return {}, false
	}
	return entry.parsed_syntax, true
}

// Look up a named cascade `@layer` by its full dotted name (e.g., `"a.b.c"`).
@(require_results)
lookup_layer :: proc(
	sem: ^Semantic_Model,
	full_name: string,
) -> (
	css_syntax.Layer_Id,
	bool,
) {
	if sem == nil || len(full_name) == 0 {
		return css_syntax.LAYER_ID_NONE, false
	}
	atom, found := str.interner_lookup(&sem.interner, full_name)
	if !found {
		return css_syntax.LAYER_ID_NONE, false
	}
	id, ok := sem.layer_by_full_name[atom]
	if !ok {
		return css_syntax.LAYER_ID_NONE, false
	}
	return id, true
}

// Look up a registered `@keyframes` entry by normalized name.
@(require_results)
lookup_keyframes :: proc(
	sem: ^Semantic_Model,
	name: string,
) -> (
	css_syntax.Keyframe_Id,
	bool,
) {
	if sem == nil || len(name) == 0 {
		return css_syntax.KEYFRAME_ID_NONE, false
	}
	atom, found := str.interner_lookup(&sem.interner, name)
	if !found {
		return css_syntax.KEYFRAME_ID_NONE, false
	}
	id, ok := sem.keyframes_by_atom[atom]
	if !ok {
		return css_syntax.KEYFRAME_ID_NONE, false
	}
	return id, true
}

// Look up a named `@container` entry by container name.
@(require_results)
lookup_container :: proc(
	sem: ^Semantic_Model,
	name: string,
) -> (
	css_syntax.Container_Id,
	bool,
) {
	if sem == nil || len(name) == 0 {
		return css_syntax.CONTAINER_ID_NONE, false
	}
	atom, found := str.interner_lookup(&sem.interner, name)
	if !found {
		return css_syntax.CONTAINER_ID_NONE, false
	}
	id, ok := sem.containers_by_atom[atom]
	if !ok {
		return css_syntax.CONTAINER_ID_NONE, false
	}
	return id, true
}

// Look up a registered 2025/2026 `@function --name(...)` entry by function name (e.g., `"--fluid"`).
@(require_results)
lookup_function :: proc(
	sem: ^Semantic_Model,
	name: string,
) -> (
	u32,
	bool,
) {
	if sem == nil || len(name) == 0 {
		return max(u32), false
	}
	atom, found := str.interner_lookup(&sem.interner, name)
	if !found {
		return max(u32), false
	}
	idx, ok := sem.functions_by_atom[atom]
	if !ok {
		return max(u32), false
	}
	return idx, true
}

// Populate caller-provided `out_buf` with all unresolved `Var_Ref_Id` entries and return `out_buf[:]`.
@(require_results)
unresolved_var_refs :: proc(
	sem: ^Semantic_Model,
	out_buf: ^[dynamic]css_syntax.Var_Ref_Id,
) -> []css_syntax.Var_Ref_Id {
	if out_buf == nil {
		return nil
	}
	clear(out_buf)
	if sem == nil {
		return out_buf[:]
	}
	n := len(sem.var_refs)
	for i in 0 ..< n {
		if !sem.var_refs.is_resolved[i] {
			_, _ = append(out_buf, css_syntax.Var_Ref_Id(i))
		}
	}
	return out_buf[:]
}

// Return total count of `var(--*)` references recorded in `sem`.
@(require_results)
var_ref_count :: #force_inline proc "contextless" (sem: ^Semantic_Model) -> u32 {
	if sem == nil {
		return 0
	}
	return u32(len(sem.var_refs))
}

// Return the source span of a `Var_Ref_Id`, or SPAN_NONE if invalid.
@(require_results)
var_ref_span :: #force_inline proc "contextless" (
	sem: ^Semantic_Model,
	id: css_syntax.Var_Ref_Id,
) -> sp.Span {
	if sem == nil || css_syntax.var_ref_id_is_none(id) || int(id) >= len(sem.var_refs) {
		return sp.SPAN_NONE
	}
	return sp.Span{
		start = sem.var_refs.span.start[id],
		end   = sem.var_refs.span.end[id],
	}
}

// Return the source span of a `Custom_Prop_Id`, or SPAN_NONE if invalid.
@(require_results)
custom_prop_span :: #force_inline proc "contextless" (
	sem: ^Semantic_Model,
	id: css_syntax.Custom_Prop_Id,
) -> sp.Span {
	if sem == nil || css_syntax.custom_prop_id_is_none(id) || int(id) >= len(sem.custom_props) {
		return sp.SPAN_NONE
	}
	return sp.Span{
		start = sem.custom_props.span.start[id],
		end   = sem.custom_props.span.end[id],
	}
}

// Resolve an interned atom from `sem` back to its UTF-8 string slice.
@(require_results)
atom_str :: #force_inline proc "contextless" (sem: ^Semantic_Model, atom: str.Atom) -> string {
	if sem == nil {
		return ""
	}
	return str.interner_str(&sem.interner, atom)
}

@(private = "file", require_results)
_span_contains_rule_offset :: #force_inline proc "contextless" (s: sp.Span, offset: u32) -> bool {
	if !sp.is_valid(s) {
		return false
	}
	if s.start == s.end {
		return offset == s.start
	}
	return s.start <= offset && offset < s.end
}
