#+vet explicit-allocators
package examples

import "core:mem"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_parser "mimir_css:parser"
import css_semantic "mimir_css:semantic"
import css_syntax "mimir_css:syntax"
import css_values "mimir_css:values"

// Stable CSS linter rule diagnostic codes (mimir_css:syntax C8800..C8999 domain).
CSS_RULE_NO_INVALID_AT_PROPERTY  :: css_syntax.DIAG_C_INVALID_AT_PROPERTY
CSS_RULE_NO_UNDEFINED_CUSTOM_PROP :: css_syntax.DIAG_C_UNDEFINED_CUSTOM_PROP
CSS_RULE_NO_UNKNOWN_KEYFRAMES    :: css_syntax.DIAG_C_UNKNOWN_KEYFRAMES
CSS_RULE_NO_DESCENDING_SPEC      :: css_syntax.DIAG_C_DESCENDING_SPECIFICITY
CSS_RULE_NO_DUPLICATE_SELECTORS  :: css_syntax.DIAG_C_DUPLICATE_SELECTOR

// Configuration for `lint_css_source` and `lint_css_semantic`.
Css_Lint_Options :: struct {
	parse_opts:                  css_parser.Css_Parse_Options,
	synthetic_custom_properties: []css_semantic.Synthetic_Custom_Property,
	custom_properties_open:      bool,
}

// Per-rule telemetry returned alongside parse & semantic outputs.
Css_Lint_Stats :: struct {
	rule_count:          u32,
	selector_count:      int,
	duplicate_selectors: int,
	descending_specs:    int,
	undefined_vars:      int,
	invalid_properties:  int,
	unknown_keyframes:   int,
	total_hits:          int,
}

// Output of `lint_css_source`.
Css_Lint_Result :: struct {
	parse: css_parser.Parse_Result,
	sem:   css_semantic.Semantic_Result,
	stats: Css_Lint_Stats,
}

// Parse CSS, build the semantic model, and run all 5 downstream CSS lint rules into `out_bag`:
// 1. `no-duplicate-selectors`     (C8806) via `css_semantic.resolved_selectors_equal` per conditional scope
// 2. `no-descending-specificity`  (C8805) via `css_semantic.specificity_cmp` across matching rule chains
// 3. `no-undefined-custom-property` (C8801) via `css_semantic.unresolved_var_refs` + `synthetic_custom_properties`
// 4. `no-invalid-at-property`     (C8800) via `sem.at_properties` + `css_values.parse_property_syntax`
// 5. `no-unknown-keyframes`       (C8804) via `sem.keyframe_refs` + `css_semantic.lookup_keyframes`
@(require_results)
lint_css_source :: proc(
	a: ^arena.Arena,
	sf: ^source.Source_File,
	out_bag: ^diag.Diag_Bag,
	opts: Css_Lint_Options = {},
) -> Css_Lint_Result {
	parse_res := css_parser.parse(a, sf, out_bag, opts.parse_opts)
	if parse_res.sheet == nil || parse_res.has_fatal_error {
		return Css_Lint_Result{parse = parse_res}
	}

	sem_res := css_semantic.analyze(
		a,
		parse_res.sheet,
		sf,
		nil,
		css_semantic.Css_Semantic_Options{
			synthetic_custom_properties = opts.synthetic_custom_properties,
			custom_properties_open      = opts.custom_properties_open,
			check_diagnostics           = false,
		},
	)
	if sem_res.sem == nil || sem_res.oom_hit {
		return Css_Lint_Result{parse = parse_res, sem = sem_res}
	}

	stats := lint_css_semantic(a, sf, sem_res.sem, out_bag, opts)
	if out_bag != nil {
		diag.bag_sort(out_bag)
	}

	return Css_Lint_Result{
		parse = parse_res,
		sem   = sem_res,
		stats = stats,
	}
}

// Run all 5 CSS lint rules directly on an existing `css_semantic.Semantic_Model`.
@(require_results)
lint_css_semantic :: proc(
	a: ^arena.Arena,
	sf: ^source.Source_File,
	sem: ^css_semantic.Semantic_Model,
	out_bag: ^diag.Diag_Bag,
	opts: Css_Lint_Options = {},
) -> Css_Lint_Stats {
	if a == nil || sem == nil {
		return {}
	}
	alloc := arena.allocator(a)
	src_id := sf.id if sf != nil else sem.source_id

	stats := Css_Lint_Stats{
		rule_count     = css_semantic.rule_count(sem),
		selector_count = len(sem.selectors),
	}

	stats.duplicate_selectors = _check_css_duplicate_selectors(sem, src_id, out_bag, alloc)
	stats.descending_specs = _check_css_descending_specificity(sem, src_id, out_bag, alloc)
	stats.undefined_vars = _check_css_undefined_custom_props(sem, src_id, out_bag, opts.custom_properties_open, alloc)
	stats.invalid_properties = _check_css_invalid_at_properties(sem, src_id, out_bag)
	stats.unknown_keyframes = _check_css_unknown_keyframes(sem, src_id, out_bag)

	stats.total_hits =
		stats.duplicate_selectors +
		stats.descending_specs +
		stats.undefined_vars +
		stats.invalid_properties +
		stats.unknown_keyframes
	return stats
}

// --- Rule 1: `no-duplicate-selectors` ---

@(private = "file", require_results)
_check_css_duplicate_selectors :: proc(
	sem: ^css_semantic.Semantic_Model,
	src_id: sp.Source_Id,
	bag: ^diag.Diag_Bag,
	alloc: mem.Allocator,
) -> int {
	hits := 0
	seen_by_scope := make(map[css_syntax.Rule_Id][dynamic]css_semantic.Resolved_Selector, 8, alloc)

	n_rules := css_semantic.rule_count(sem)
	for i in u32(0) ..< n_rules {
		rid := css_syntax.Rule_Id(i)
		if sem.rules.kind[rid] != .Style {
			continue
		}
		scope_id := _conditional_scope_of(sem, rid)
		sels := css_semantic.rule_selectors(sem, rid)
		if len(sels) == 0 {
			continue
		}

		_, bucket, just_inserted, map_err := map_entry(&seen_by_scope, scope_id)
		if map_err != nil {
			break
		}
		if just_inserted {
			bucket^ = make([dynamic]css_semantic.Resolved_Selector, 0, len(sels), alloc)
		}

		for sel in sels {
			is_dup := false
			for prev in bucket^ {
				if css_semantic.resolved_selectors_equal(prev, sel) {
					is_dup = true
					break
				}
			}
			if is_dup {
				hits += 1
				if bag != nil {
					diag.bag_push(
						bag,
						diag.Diagnostic{
							span      = sel.span,
							source_id = src_id,
							code      = CSS_RULE_NO_DUPLICATE_SELECTORS,
							severity  = .Warning,
							tag       = "no_duplicate_selectors",
							found     = sel.canonical,
							hint      = "merge_duplicate_selector_rule",
						},
					)
				}
			} else {
				_, _ = append(bucket, sel)
			}
		}
	}

	return hits
}

// --- Rule 2: `no-descending-specificity` ---

@(private = "file")
_Spec_Chain_Key :: struct {
	scope_id: css_syntax.Rule_Id,
	subject:  string,
}

@(private = "file", require_results)
_check_css_descending_specificity :: proc(
	sem: ^css_semantic.Semantic_Model,
	src_id: sp.Source_Id,
	bag: ^diag.Diag_Bag,
	alloc: mem.Allocator,
) -> int {
	hits := 0
	max_spec_by_chain := make(map[_Spec_Chain_Key]css_semantic.Specificity, 16, alloc)
	scratch := make([dynamic]u8, 0, 64, alloc)

	n_rules := css_semantic.rule_count(sem)
	for i in u32(0) ..< n_rules {
		rid := css_syntax.Rule_Id(i)
		if sem.rules.kind[rid] != .Style {
			continue
		}
		sels := css_semantic.rule_selectors(sem, rid)
		if len(sels) == 0 {
			continue
		}
		scope_id := _conditional_scope_of(sem, rid)

		// Pass 1: compare each selector in this rule against higher-specificity predecessors in the same chain.
		for sel in sels {
			subj := _selector_subject_key(&scratch, sel.canonical, alloc)
			if len(subj) == 0 {
				continue
			}
			key := _Spec_Chain_Key{scope_id = scope_id, subject = subj}
			if prev_max, exists := max_spec_by_chain[key]; exists {
				if css_semantic.specificity_cmp(sel.specificity, prev_max) < 0 {
					hits += 1
					if bag != nil {
						diag.bag_push(
							bag,
							diag.Diagnostic{
								span      = sel.span,
								source_id = src_id,
								code      = CSS_RULE_NO_DESCENDING_SPEC,
								severity  = .Warning,
								tag       = "no_descending_specificity",
								expected  = "specificity >= previous matching rule",
								found     = sel.canonical,
								hint      = "order_selectors_by_ascending_specificity",
							},
						)
					}
				}
			}
		}

		// Pass 2: record max specificity per chain after checking the rule so comma-siblings do not self-conflict.
		for sel in sels {
			subj := _selector_subject_key(&scratch, sel.canonical, alloc)
			if len(subj) == 0 {
				continue
			}
			key := _Spec_Chain_Key{scope_id = scope_id, subject = subj}
			_, val_ptr, just_inserted, map_err := map_entry(&max_spec_by_chain, key)
			if map_err != nil {
				break
			}
			if just_inserted {
				val_ptr^ = sel.specificity
			} else {
				val_ptr^ = css_semantic.specificity_max(val_ptr^, sel.specificity)
			}
		}
	}

	return hits
}

// --- Rule 3: `no-undefined-custom-property` ---

@(private = "file", require_results)
_check_css_undefined_custom_props :: proc(
	sem: ^css_semantic.Semantic_Model,
	src_id: sp.Source_Id,
	bag: ^diag.Diag_Bag,
	custom_properties_open: bool,
	alloc: mem.Allocator,
) -> int {
	ref_count := int(css_semantic.var_ref_count(sem))
	if ref_count == 0 {
		return 0
	}

	unresolved_buf := make([dynamic]css_syntax.Var_Ref_Id, 0, ref_count, alloc)
	unresolved := css_semantic.unresolved_var_refs(sem, &unresolved_buf)

	hits := 0
	for ref_id in unresolved {
		is_cyclic := sem.var_refs.is_cyclic[ref_id]
		if custom_properties_open && !is_cyclic {
			continue
		}

		has_fallback := sem.var_refs.has_fallback[ref_id]
		name := css_semantic.atom_str(sem, sem.var_refs.atom[ref_id])
		span := css_semantic.var_ref_span(sem, ref_id)
		sev := diag.Severity.Error if (is_cyclic || !has_fallback) else diag.Severity.Warning

		hits += 1
		if bag != nil {
			diag.bag_push(
				bag,
				diag.Diagnostic{
					span      = span,
					source_id = src_id,
					code      = CSS_RULE_NO_UNDEFINED_CUSTOM_PROP,
					severity  = sev,
					tag       = "no_undefined_custom_property",
					expected  = "declared custom property or @property",
					found     = name,
					hint      = "remove_custom_property_cycle" if is_cyclic else "define_in_root_or_at_property",
				},
			)
		}
	}

	return hits
}

// --- Rule 4: `no-invalid-at-property` ---

@(private = "file", require_results)
_check_css_invalid_at_properties :: proc(
	sem: ^css_semantic.Semantic_Model,
	src_id: sp.Source_Id,
	bag: ^diag.Diag_Bag,
) -> int {
	hits := 0
	for entry in sem.at_properties {
		if entry.is_valid {
			continue
		}
		hits += 1
		if bag == nil {
			continue
		}

		diag_span := entry.span
		expected := "valid @property rule"
		found := entry.name
		hint := "fix_at_property_descriptors"

		if !entry.has_syntax {
			expected = "syntax descriptor"
			hint = "add_syntax_descriptor"
		} else if !entry.has_parsed_syntax {
			// Re-verify raw syntax string via `mimir_css:values` with zero arena allocation.
			_, syntax_ok := css_values.parse_property_syntax(nil, entry.syntax_raw)
			if !syntax_ok {
				expected = "valid <syntax> string"
				found = entry.syntax_raw
				hint = "fix_at_property_syntax"
			}
		} else if !entry.has_inherits {
			expected = "inherits: true | false"
			hint = "add_inherits_descriptor"
		} else if !css_syntax.ascii_ieq(entry.inherits_val, "true") &&
			!css_syntax.ascii_ieq(entry.inherits_val, "false") {
			expected = "true | false"
			found = entry.inherits_val
			hint = "fix_inherits_boolean"
		} else if !entry.has_initial_value {
			expected = "initial-value descriptor"
			hint = "add_initial_value_descriptor"
		} else {
			if sp.is_valid(entry.initial_value_span) {
				diag_span = entry.initial_value_span
			}
			expected = "initial-value matching syntax"
			hint = "fix_initial_value_type"
		}

		diag.bag_push(
			bag,
			diag.Diagnostic{
				span      = diag_span,
				source_id = src_id,
				code      = CSS_RULE_NO_INVALID_AT_PROPERTY,
				severity  = .Error,
				tag       = "no_invalid_at_property",
				expected  = expected,
				found     = found,
				hint      = hint,
			},
		)
	}

	return hits
}

// --- Rule 5: `no-unknown-keyframes` ---

@(private = "file", require_results)
_check_css_unknown_keyframes :: proc(
	sem: ^css_semantic.Semantic_Model,
	src_id: sp.Source_Id,
	bag: ^diag.Diag_Bag,
) -> int {
	hits := 0
	for ref in sem.keyframe_refs {
		if _, found := css_semantic.lookup_keyframes(sem, ref.name); found {
			continue
		}
		hits += 1
		if bag != nil {
			diag.bag_push(
				bag,
				diag.Diagnostic{
					span      = ref.span,
					source_id = src_id,
					code      = CSS_RULE_NO_UNKNOWN_KEYFRAMES,
					severity  = .Error,
					tag       = "no_unknown_keyframes",
					expected  = "declared @keyframes name",
					found     = ref.name,
					hint      = "declare_keyframes_or_fix_name",
				},
			)
		}
	}
	return hits
}

// --- Internal Scope & Subject Key Helpers ---

// Return the nearest enclosing non-Style conditional/grouping rule (`@media`, `@supports`, `@container`,
// `@scope`, `@starting-style`, `@layer`, `@document`), or `RULE_ID_NONE` for top-level rules.
@(private = "file", require_results)
_conditional_scope_of :: proc "contextless" (
	sem: ^css_semantic.Semantic_Model,
	rule_id: css_syntax.Rule_Id,
) -> css_syntax.Rule_Id {
	cur := sem.rules.parent_id[rule_id]
	max_steps := len(sem.rules)
	steps := 0
	for !css_syntax.rule_id_is_none(cur) && int(cur) < len(sem.rules) && steps <= max_steps {
		if sem.rules.kind[cur] != .Style {
			return cur
		}
		cur = sem.rules.parent_id[cur]
		steps += 1
	}
	return css_syntax.RULE_ID_NONE
}

// Extract the target subject key from a canonical selector by isolating the rightmost compound
// selector and stripping non-pseudo-element `:pseudo-class(...)` qualifiers (e.g.,
// `.nav > a:hover` -> `a`, `#hdr .btn:focus::before` -> `.btn::before`).
@(private = "file", require_results)
_selector_subject_key :: proc(
	scratch: ^[dynamic]u8,
	canonical: string,
	alloc: mem.Allocator,
) -> string {
	if len(canonical) == 0 {
		return ""
	}

	// Find the start of the rightmost compound selector (after the last top-level combinator).
	last_comp_start := 0
	paren_depth := 0
	brack_depth := 0
	quote: u8 = 0
	escaped := false

	for i := 0; i < len(canonical); i += 1 {
		b := canonical[i]
		if escaped {
			escaped = false
			continue
		}
		if b == '\\' {
			escaped = true
			continue
		}
		if quote != 0 {
			if b == quote {
				quote = 0
			}
			continue
		}
		if b == '"' || b == '\'' {
			quote = b
			continue
		}
		if b == '(' {
			paren_depth += 1
			continue
		}
		if b == ')' {
			if paren_depth > 0 {
				paren_depth -= 1
			}
			continue
		}
		if b == '[' {
			brack_depth += 1
			continue
		}
		if b == ']' {
			if brack_depth > 0 {
				brack_depth -= 1
			}
			continue
		}
		if paren_depth == 0 && brack_depth == 0 {
			if b == ' ' || b == '>' || b == '+' || b == '~' {
				last_comp_start = i + 1
			} else if b == '|' && i + 1 < len(canonical) && canonical[i + 1] == '|' {
				last_comp_start = i + 2
				i += 1
			}
		}
	}

	comp := canonical[last_comp_start:]
	if len(comp) == 0 {
		return ""
	}

	// Strip single-colon pseudo-classes while preserving `::pseudo-element` and legacy pseudo-elements.
	clear(scratch)
	i := 0
	brack := 0
	q: u8 = 0
	esc := false
	for i < len(comp) {
		b := comp[i]
		if esc {
			_, _ = append(scratch, b)
			esc = false
			i += 1
			continue
		}
		if b == '\\' {
			_, _ = append(scratch, b)
			esc = true
			i += 1
			continue
		}
		if q != 0 {
			_, _ = append(scratch, b)
			if b == q {
				q = 0
			}
			i += 1
			continue
		}
		if b == '"' || b == '\'' {
			_, _ = append(scratch, b)
			q = b
			i += 1
			continue
		}
		if b == '[' {
			brack += 1
			_, _ = append(scratch, b)
			i += 1
			continue
		}
		if b == ']' {
			if brack > 0 {
				brack -= 1
			}
			_, _ = append(scratch, b)
			i += 1
			continue
		}

		if brack == 0 && b == ':' {
			// Double-colon `::pseudo-element` is preserved intact.
			if i + 1 < len(comp) && comp[i + 1] == ':' {
				_, _ = append(scratch, ':', ':')
				i += 2
				for i < len(comp) && comp[i] != ':' {
					_, _ = append(scratch, comp[i])
					i += 1
				}
				continue
			}

			// Single-colon pseudo-class: scan name and optional `(...)` argument.
			name_start := i + 1
			j := name_start
			for j < len(comp) && _is_ident_char(comp[j]) {
				j += 1
			}
			pname := comp[name_start:j]
			is_legacy_pe :=
				css_syntax.ascii_ieq(pname, "before") ||
				css_syntax.ascii_ieq(pname, "after") ||
				css_syntax.ascii_ieq(pname, "first-line") ||
				css_syntax.ascii_ieq(pname, "first-letter")

			end_j := j
			if end_j < len(comp) && comp[end_j] == '(' {
				depth := 1
				end_j += 1
				for end_j < len(comp) && depth > 0 {
					if comp[end_j] == '(' {
						depth += 1
					} else if comp[end_j] == ')' {
						depth -= 1
					}
					end_j += 1
				}
			}

			if is_legacy_pe {
				// Normalize legacy `:before` -> `::before` so both match the same pseudo-element chain.
				_, _ = append(scratch, ':', ':')
				for k in name_start ..< j {
					_, _ = append(scratch, css_syntax.ascii_to_lower(comp[k]))
				}
			}
			i = end_j
			continue
		}

		_, _ = append(scratch, b)
		i += 1
	}

	if len(scratch^) == 0 {
		return ""
	}
	dup, err := non_zero_make([]u8, len(scratch^), alloc)
	if err != nil {
		return ""
	}
	copy(dup, scratch[:])
	return string(dup)
}

@(private = "file", require_results)
_is_ident_char :: #force_inline proc "contextless" (b: u8) -> bool {
	return (b >= 'a' && b <= 'z') ||
		(b >= 'A' && b <= 'Z') ||
		(b >= '0' && b <= '9') ||
		b == '-' ||
		b == '_'
}
