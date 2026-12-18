#+vet explicit-allocators
package css_semantic

import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

// Selectors Level 4/5 specificity triple `(id, class, type)` packed into 8 bytes.
// Matches W3C Selectors L4 §16 specificity ordering: compare `id`, then `class`, then `type`.
Specificity :: struct {
	id:    u16,
	class: u16,
	type:  u16,
	_pad:  u16,
}

#assert(size_of(Specificity) == 8 && align_of(Specificity) == 2)

SPECIFICITY_ZERO  :: Specificity{0, 0, 0, 0}
SPECIFICITY_ID    :: Specificity{1, 0, 0, 0}
SPECIFICITY_CLASS :: Specificity{0, 1, 0, 0}
SPECIFICITY_TYPE  :: Specificity{0, 0, 1, 0}

@(private = "file")
MAX_SPECIFICITY_DEPTH :: 128

// Pack Specificity into a monotonically comparable 64-bit integer: `(id << 32) | (class << 16) | type`.
@(require_results)
specificity_pack :: #force_inline proc "contextless" (s: Specificity) -> u64 {
	return (u64(s.id) << 32) | (u64(s.class) << 16) | u64(s.type)
}

// Compare two specificities, returning -1 if a < b, 0 if a == b, or 1 if a > b.
@(require_results)
specificity_cmp :: #force_inline proc "contextless" (a, b: Specificity) -> int {
	pa := specificity_pack(a)
	pb := specificity_pack(b)
	if pa < pb {
		return -1
	}
	if pa > pb {
		return 1
	}
	return 0
}

// Saturating component-wise addition of two specificities (immune to u16 overflow on adversarial nesting).
@(require_results)
specificity_add :: #force_inline proc "contextless" (a, b: Specificity) -> Specificity {
	return Specificity{
		id    = _sat_add_u16(a.id, b.id),
		class = _sat_add_u16(a.class, b.class),
		type  = _sat_add_u16(a.type, b.type),
	}
}

// Return the greater of two specificities.
@(require_results)
specificity_max :: #force_inline proc "contextless" (a, b: Specificity) -> Specificity {
	return a if specificity_pack(a) >= specificity_pack(b) else b
}

// Compute Selectors L4/L5 + CSS Nesting L1 specificity of a Complex_Selector.
// Each `&` (Nesting_Selector) occurrence contributes `parent_max` (the max specificity among
// the parent style rule's selectors). Callers resolving an implicit nested selector without `&`
// should add `parent_max` once for the implicit leading `&`.
@(require_results)
compute_selector_specificity :: proc "contextless" (
	sel: css_ast.Complex_Selector,
	parent_max: Specificity = {},
) -> Specificity {
	return _compute_complex_specificity(sel, parent_max, 0)
}

// Compute Selectors L4/L5 specificity of a single Compound_Selector.
@(require_results)
compute_compound_specificity :: proc "contextless" (
	comp: css_ast.Compound_Selector,
	parent_max: Specificity = {},
) -> Specificity {
	return _compute_compound_specificity(comp, parent_max, 0)
}

// Compute the maximum specificity across a slice of Complex_Selectors (used by `:is()`, `:not()`,
// `:has()`, `:nth-child(... of S)`, and parent rule specificity context for CSS Nesting).
@(require_results)
compute_selector_list_max_specificity :: proc "contextless" (
	sels: []css_ast.Complex_Selector,
	parent_max: Specificity = {},
) -> Specificity {
	return _compute_list_max_specificity(sels, parent_max, 0)
}

// =============================================================================
// Internal Selectors L4/L5 Recursive Evaluators
// =============================================================================

@(private = "file", require_results)
_sat_add_u16 :: #force_inline proc "contextless" (a, b: u16) -> u16 {
	sum := u32(a) + u32(b)
	return max(u16) if sum > u32(max(u16)) else u16(sum)
}

@(private = "file", require_results)
_compute_list_max_specificity :: proc "contextless" (
	sels: []css_ast.Complex_Selector,
	parent_max: Specificity,
	depth: int,
) -> Specificity {
	if depth >= MAX_SPECIFICITY_DEPTH {
		return SPECIFICITY_ZERO
	}
	best := SPECIFICITY_ZERO
	for sel in sels {
		spec := _compute_complex_specificity(sel, parent_max, depth + 1)
		best = specificity_max(best, spec)
	}
	return best
}

@(private = "file", require_results)
_compute_complex_specificity :: proc "contextless" (
	sel: css_ast.Complex_Selector,
	parent_max: Specificity,
	depth: int,
) -> Specificity {
	if depth >= MAX_SPECIFICITY_DEPTH {
		return SPECIFICITY_ZERO
	}
	total := SPECIFICITY_ZERO
	for comp in sel.compounds {
		total = specificity_add(total, _compute_compound_specificity(comp, parent_max, depth + 1))
	}
	return total
}

@(private = "file", require_results)
_compute_compound_specificity :: proc "contextless" (
	comp: css_ast.Compound_Selector,
	parent_max: Specificity,
	depth: int,
) -> Specificity {
	if depth >= MAX_SPECIFICITY_DEPTH {
		return SPECIFICITY_ZERO
	}
	total := _compute_type_specificity(comp.type_sel)
	for sub in comp.sub_selectors {
		total = specificity_add(total, _compute_sub_specificity(sub, parent_max, depth + 1))
	}
	return total
}

@(private = "file", require_results)
_compute_type_specificity :: #force_inline proc "contextless" (ts: ^css_ast.Type_Selector) -> Specificity {
	if ts == nil {
		return SPECIFICITY_ZERO
	}
	if .Universal in ts.flags || ts.name == "*" || len(ts.name) == 0 {
		return SPECIFICITY_ZERO
	}
	return SPECIFICITY_TYPE
}

@(private = "file", require_results)
_compute_sub_specificity :: proc "contextless" (
	sub: css_ast.Sub_Selector,
	parent_max: Specificity,
	depth: int,
) -> Specificity {
	if depth >= MAX_SPECIFICITY_DEPTH {
		return SPECIFICITY_ZERO
	}
	switch s in sub {
	case ^css_ast.Type_Selector:
		// Glued BEM/type suffix immediately following `&` (e.g. `&__title` or `&div`):
		// BEM suffixes (`&__title`, `&--mod`) extend the parent's class/id rather than adding a type selector,
		// whereas a bare element type after `&` (`&div`) is parsed identically; treat universal `*` as 0.
		if s == nil || .Universal in s.flags || s.name == "*" || len(s.name) == 0 {
			return SPECIFICITY_ZERO
		}
		if s.name[0] == '-' || s.name[0] == '_' {
			return SPECIFICITY_ZERO
		}
		return SPECIFICITY_TYPE
	case ^css_ast.Id_Selector:
		return SPECIFICITY_ID if s != nil else SPECIFICITY_ZERO
	case ^css_ast.Class_Selector:
		return SPECIFICITY_CLASS if s != nil else SPECIFICITY_ZERO
	case ^css_ast.Attr_Selector:
		return SPECIFICITY_CLASS if s != nil else SPECIFICITY_ZERO
	case ^css_ast.Nesting_Selector:
		return parent_max if s != nil else SPECIFICITY_ZERO
	case ^css_ast.Pseudo_Class_Selector:
		return _compute_pseudo_class_specificity(s, parent_max, depth + 1)
	case ^css_ast.Pseudo_Element_Selector:
		return _compute_pseudo_element_specificity(s, parent_max, depth + 1)
	case ^css_ast.Bogus_Sub_Selector:
		return SPECIFICITY_ZERO
	}
	return SPECIFICITY_ZERO
}

@(private = "file", require_results)
_compute_pseudo_class_specificity :: proc "contextless" (
	pc: ^css_ast.Pseudo_Class_Selector,
	parent_max: Specificity,
	depth: int,
) -> Specificity {
	if pc == nil || depth >= MAX_SPECIFICITY_DEPTH {
		return SPECIFICITY_ZERO
	}

	name := pc.name

	// Legacy single-colon pseudo-elements (:before, :after, :first-line, :first-letter).
	if .Legacy_Single in pc.flags || _is_legacy_pseudo_element_name(name) {
		return SPECIFICITY_TYPE
	}

	// `:where(...)` ALWAYS has zero specificity.
	if css_syntax.ascii_ieq(name, "where") {
		return SPECIFICITY_ZERO
	}

	// `:is(...)`, `:not(...)`, `:has(...)`, `:matches(...)`, `:-webkit-any(...)`, `:-moz-any(...)`:
	// specificity equals the max specificity of their selector arguments (zero base).
	if css_syntax.ascii_ieq(name, "is") ||
	   css_syntax.ascii_ieq(name, "not") ||
	   css_syntax.ascii_ieq(name, "has") ||
	   css_syntax.ascii_ieq(name, "matches") ||
	   css_syntax.ascii_ieq(name, "-webkit-any") ||
	   css_syntax.ascii_ieq(name, "-moz-any") {
		if pc.arg.form == .Selector_List {
			return _compute_list_max_specificity(pc.arg.data.selectors, parent_max, depth + 1)
		}
		return SPECIFICITY_ZERO
	}

	// CSS Modules `:local(S)` / `:global(S)` and Vue `:deep(S)`: unwrap inner selector specificity.
	if css_syntax.ascii_ieq(name, "local") ||
	   css_syntax.ascii_ieq(name, "global") ||
	   css_syntax.ascii_ieq(name, "deep") {
		if (.Functional in pc.flags) && pc.arg.form == .Selector_List {
			return _compute_list_max_specificity(pc.arg.data.selectors, parent_max, depth + 1)
		}
		// Bare `:local` / `:global` switch contributes no specificity.
		return SPECIFICITY_ZERO
	}

	// Vue `:slotted(S)` single-colon form mirrors `::slotted(S)` -> (0, 0, 1) + max(S).
	if css_syntax.ascii_ieq(name, "slotted") {
		inner := SPECIFICITY_ZERO
		if pc.arg.form == .Selector_List {
			inner = _compute_list_max_specificity(pc.arg.data.selectors, parent_max, depth + 1)
		}
		return specificity_add(SPECIFICITY_TYPE, inner)
	}

	// `:nth-child(An+B of S)` / `:nth-last-child(An+B of S)` -> (0, 1, 0) + max(S).
	if css_syntax.ascii_ieq(name, "nth-child") || css_syntax.ascii_ieq(name, "nth-last-child") {
		inner := SPECIFICITY_ZERO
		if pc.arg.form == .Nth && pc.arg.data.nth != nil && len(pc.arg.data.nth.of_selectors) > 0 {
			inner = _compute_list_max_specificity(pc.arg.data.nth.of_selectors, parent_max, depth + 1)
		}
		return specificity_add(SPECIFICITY_CLASS, inner)
	}

	// `:host(S)` / `:host-context(S)` -> (0, 1, 0) + spec(S).
	if css_syntax.ascii_ieq(name, "host") || css_syntax.ascii_ieq(name, "host-context") {
		inner := SPECIFICITY_ZERO
		if (.Functional in pc.flags) && pc.arg.form == .Selector_List {
			inner = _compute_list_max_specificity(pc.arg.data.selectors, parent_max, depth + 1)
		}
		return specificity_add(SPECIFICITY_CLASS, inner)
	}

	// All other pseudo-classes contribute (0, 1, 0).
	return SPECIFICITY_CLASS
}

@(private = "file", require_results)
_compute_pseudo_element_specificity :: proc "contextless" (
	pe: ^css_ast.Pseudo_Element_Selector,
	parent_max: Specificity,
	depth: int,
) -> Specificity {
	if pe == nil || depth >= MAX_SPECIFICITY_DEPTH {
		return SPECIFICITY_ZERO
	}

	name := pe.name

	// Vue `::v-deep(S)` / `::v-global(S)` unwrap inner selector specificity cleanly.
	if css_syntax.ascii_ieq(name, "v-deep") || css_syntax.ascii_ieq(name, "v-global") {
		if (.Functional in pe.flags) && pe.arg.form == .Selector_List {
			return _compute_list_max_specificity(pe.arg.data.selectors, parent_max, depth + 1)
		}
		return SPECIFICITY_ZERO
	}

	// `::slotted(S)` and Vue `::v-slotted(S)` -> (0, 0, 1) + spec(S).
	if css_syntax.ascii_ieq(name, "slotted") || css_syntax.ascii_ieq(name, "v-slotted") {
		inner := SPECIFICITY_ZERO
		if (.Functional in pe.flags) && pe.arg.form == .Selector_List {
			inner = _compute_list_max_specificity(pe.arg.data.selectors, parent_max, depth + 1)
		}
		return specificity_add(SPECIFICITY_TYPE, inner)
	}

	// `::cue(S)` / `::cue-region(S)` -> (0, 0, 1) + max(S).
	if css_syntax.ascii_ieq(name, "cue") || css_syntax.ascii_ieq(name, "cue-region") {
		inner := SPECIFICITY_ZERO
		if (.Functional in pe.flags) && pe.arg.form == .Selector_List {
			inner = _compute_list_max_specificity(pe.arg.data.selectors, parent_max, depth + 1)
		}
		return specificity_add(SPECIFICITY_TYPE, inner)
	}

	// All other pseudo-elements (including legacy `:before`/`:after`/`:first-line`/`:first-letter`) -> (0, 0, 1).
	return SPECIFICITY_TYPE
}

@(private = "file", require_results)
_is_legacy_pseudo_element_name :: #force_inline proc "contextless" (name: string) -> bool {
	return css_syntax.ascii_ieq(name, "before") ||
		css_syntax.ascii_ieq(name, "after") ||
		css_syntax.ascii_ieq(name, "first-line") ||
		css_syntax.ascii_ieq(name, "first-letter")
}
