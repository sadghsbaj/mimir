#+vet explicit-allocators
package lint_js

import "core:math"
import "mimir:ast"
import "mimir:diag"
import "mimir:ecmascript"
import "mimir:regex"
import "mimir:source"
import sp "mimir:span"
import "mimir:str"
import lint_core "mimir_lint:core"

// =============================================================================
// Rule 17: `security/no-eval` (X11001)
// =============================================================================

@(private = "package")
_check_no_eval_call :: proc(l: ^_Linter, call: ^ast.Call_Expr) {
	if !(.Security_No_Eval in l.enabled) || call == nil {
		return
	}
	callee := ast.expr_without_parens(call.callee)

	// Direct `eval(...)`, `Function(...)`, `execScript(...)`, or string-arg `setTimeout`/`setInterval`.
	#partial switch c in callee {
	case ^ast.Ident_Ref:
		if c == nil {
			return
		}
		switch c.name {
		case "eval":
			_emit_diag(
				l,
				.Security_No_Eval,
				call.span,
				found = "eval()",
				hint  = "avoid eval() due to arbitrary code execution risk",
			)
		case "Function":
			_emit_diag(
				l,
				.Security_No_Eval,
				call.span,
				found = "Function()",
				hint  = "avoid Function() constructor due to arbitrary code execution risk",
			)
		case "execScript":
			_emit_diag(
				l,
				.Security_No_Eval,
				call.span,
				found = "execScript()",
				hint  = "avoid execScript() due to arbitrary code execution risk",
			)
		case "setTimeout", "setInterval":
			_check_timer_string_eval(l, call, c.name)
		}
	case ^ast.Sequence_Expr:
		// Indirect eval: `(0, eval)(code)`
		if c != nil && len(c.expressions) > 0 {
			last := ast.expr_without_parens(c.expressions[len(c.expressions) - 1])
			if id, ok := last.(^ast.Ident_Ref); ok && id != nil && id.name == "eval" {
				_emit_diag(
					l,
					.Security_No_Eval,
					call.span,
					found = "indirect eval()",
					hint  = "avoid indirect eval() due to arbitrary code execution risk",
				)
			}
		}
	case ^ast.Static_Member_Expr:
		if c == nil || !_is_global_object_expr(c.object) {
			return
		}
		switch c.property.name {
		case "eval":
			_emit_diag(
				l,
				.Security_No_Eval,
				call.span,
				found = "global eval()",
				hint  = "avoid eval() due to arbitrary code execution risk",
			)
		case "Function":
			_emit_diag(
				l,
				.Security_No_Eval,
				call.span,
				found = "global Function()",
				hint  = "avoid Function() constructor due to arbitrary code execution risk",
			)
		case "execScript":
			_emit_diag(
				l,
				.Security_No_Eval,
				call.span,
				found = "execScript()",
				hint  = "avoid execScript() due to arbitrary code execution risk",
			)
		case "setTimeout", "setInterval":
			_check_timer_string_eval(l, call, c.property.name)
		}
	}
}

@(private = "package")
_check_no_eval_new :: proc(l: ^_Linter, n: ^ast.New_Expr) {
	if !(.Security_No_Eval in l.enabled) || n == nil {
		return
	}
	callee := ast.expr_without_parens(n.callee)
	#partial switch c in callee {
	case ^ast.Ident_Ref:
		if c != nil && c.name == "Function" {
			_emit_diag(
				l,
				.Security_No_Eval,
				n.span,
				found = "new Function()",
				hint  = "avoid new Function() due to arbitrary code execution risk",
			)
		}
	case ^ast.Static_Member_Expr:
		if c != nil && c.property.name == "Function" && _is_global_object_expr(c.object) {
			_emit_diag(
				l,
				.Security_No_Eval,
				n.span,
				found = "new Function()",
				hint  = "avoid new Function() due to arbitrary code execution risk",
			)
		}
	}
}

@(private = "file")
_check_timer_string_eval :: proc(l: ^_Linter, call: ^ast.Call_Expr, fn_name: string) {
	if len(call.arguments) == 0 {
		return
	}
	arg0, is_expr := ast.argument_as_expr(call.arguments[0])
	if !is_expr {
		return
	}
	if _is_string_valued_expr(arg0) {
		_emit_diag(
			l,
			.Security_No_Eval,
			call.span,
			expected = "function callback",
			found    = fn_name,
			hint     = "passing a string to setTimeout/setInterval triggers implied eval; pass a function instead",
		)
	}
}

@(private = "file", require_results)
_is_string_valued_expr :: proc "contextless" (expr: ast.Expr) -> bool {
	e := ast.expr_without_parens(expr)
	#partial switch v in e {
	case ^ast.String_Literal, ^ast.Template_Literal:
		return v != nil
	case ^ast.Binary_Expr:
		if v != nil && v.op == .Addition {
			return _is_string_valued_expr(v.left) || _is_string_valued_expr(v.right)
		}
	}
	return false
}

@(private = "package", require_results)
_is_global_object_expr :: proc "contextless" (expr: ast.Expr) -> bool {
	if id, ok := ast.expr_without_parens(expr).(^ast.Ident_Ref); ok && id != nil {
		switch id.name {
		case "window", "globalThis", "global", "self":
			return true
		}
	}
	return false
}

// =============================================================================
// Rule 18: `security/no-redos` (X11002)
// =============================================================================

// Compact 128-bit ASCII character set + non-ASCII flag for fast ReDoS overlap analysis.
@(private = "file")
_Char_Set :: struct {
	lo:      u64, // ASCII 0..63
	hi:      u64, // ASCII 64..127
	non_asc: bool,
}

@(private = "file")
_CS_ALL :: _Char_Set{lo = max(u64), hi = max(u64), non_asc = true}

@(private = "file")
_cs_add_byte :: proc "contextless" (cs: ^_Char_Set, b: u32) {
	if b < 64 {
		cs.lo |= u64(1) << b
	} else if b < 128 {
		cs.hi |= u64(1) << (b - 64)
	} else {
		cs.non_asc = true
	}
}

@(private = "file", require_results)
_cs_union :: #force_inline proc "contextless" (a, b: _Char_Set) -> _Char_Set {
	return _Char_Set{
		lo      = a.lo | b.lo,
		hi      = a.hi | b.hi,
		non_asc = a.non_asc || b.non_asc,
	}
}

@(private = "file", require_results)
_cs_overlaps :: #force_inline proc "contextless" (a, b: _Char_Set) -> bool {
	return ((a.lo & b.lo) != 0) || ((a.hi & b.hi) != 0) || (a.non_asc && b.non_asc)
}

@(private = "file", require_results)
_cs_invert :: #force_inline proc "contextless" (a: _Char_Set) -> _Char_Set {
	return _Char_Set{
		lo      = ~a.lo,
		hi      = ~a.hi,
		non_asc = !a.non_asc,
	}
}

@(private = "package")
_check_no_redos :: proc(
	l: ^_Linter,
	pattern: string,
	rx_flags: regex.Flags,
	report_span: sp.Span,
) {
	if !(.Security_No_Redos in l.enabled) || len(pattern) < 3 {
		return
	}
	// Fast skip: ReDoS requires an unbounded quantifier (`*`, `+`, `{`) wrapping a group (`(`)
	// with either an inner quantifier or overlapping alternation. Patterns without both cannot
	// trigger `_disjunction_has_redos`, avoiding regex AST parsing on simple character-class regexes.
	has_quant := false
	has_group := false
	for i in 0 ..< len(pattern) {
		#no_bounds_check b := pattern[i]
		if b == '+' || b == '*' || b == '{' {
			has_quant = true
		} else if b == '(' {
			has_group = true
		}
		if has_quant && has_group {
			break
		}
	}
	if !has_quant || !has_group {
		return
	}

	res := regex.parse_pattern(l.a, pattern, rx_flags)
	if res.has_errors || res.pattern == nil {
		return
	}

	if _disjunction_has_redos(&res.pattern.body, false, false, false, {}, 0) {
		_emit_diag(
			l,
			.Security_No_Redos,
			report_span,
			expected = "linear-time regular expression",
			found    = "catastrophic backtracking pattern",
			hint     = "regular expression is vulnerable to ReDoS (nested quantifiers or overlapping alternation inside quantifier)",
		)
	}
}

@(private = "file", require_results)
_is_unbounded_quant :: #force_inline proc "contextless" (q: ^regex.Quantifier) -> bool {
	return q != nil && q.max == regex.QUANTIFIER_UNBOUNDED
}

@(private = "file", require_results)
_disjunction_has_redos :: proc "contextless" (
	d: ^regex.Disjunction,
	in_quant_nested: bool,
	in_quant_alt: bool,
	has_prefix_guard: bool,
	prefix_cs: _Char_Set,
	depth: int,
) -> bool {
	if d == nil || depth > 64 {
		return false
	}

	// Check overlapping alternation inside an unbounded quantifier: `(a|a)+`, `(\w|\d)+`, `(.*|a)+`, `(?:x(a|a))+`.
	if in_quant_alt && len(d.body) >= 2 {
		max_alts := min(len(d.body), 32)
		for i in 0 ..< max_alts {
			for j in i + 1 ..< max_alts {
				if _alts_can_ambiguate(&d.body[i], &d.body[j], has_prefix_guard, prefix_cs) {
					return true
				}
			}
		}
	}

	for i in 0 ..< len(d.body) {
		if _alt_has_redos(&d.body[i], in_quant_nested, in_quant_alt, depth + 1) {
			return true
		}
	}
	return false
}

// Return true iff two alternatives in the same quantified disjunction can match ambiguously.
// Compares leading mandatory single-character terms position-by-position so disjoint multi-char
// keywords like `(declare|abstract|async)` or `(//...|/*...)` do not false-positive.
@(private = "file", require_results)
_alts_can_ambiguate :: proc "contextless" (
	a, b: ^regex.Alternative,
	has_prefix_guard: bool,
	prefix_cs: _Char_Set,
) -> bool {
	// Check if either alternative is a pure boundary/anchor (e.g., `$` in `(?:\r\n|[\s\S]|$)`).
	// A pure anchor never consumes characters and cannot overlap with a mandatory char-consuming branch.
	a_empty := _alt_is_zero_width(a)
	b_empty := _alt_is_zero_width(b)
	if a_empty && b_empty {
		return true
	}
	if a_empty != b_empty {
		// Only ambiguous if the non-empty branch can also match empty.
		other := b if a_empty else a
		_, other_nullable := _alt_first_chars(other, 0)
		return other_nullable
	}

	// When preceded by a mandatory prefix guard (e.g., `\\(?:\r\n|[\s\S]|$)` inside a quantified loop),
	// two fixed-length branches of DIFFERENT lengths (e.g., `\r\n` len 2 vs `[\s\S]` len 1) cannot
	// cause exponential backtracking if the longer branch's extra suffix character is disjoint from the prefix!
	if has_prefix_guard {
		la, fa_ok := _alt_fixed_char_len(a)
		lb, fb_ok := _alt_fixed_char_len(b)
		if fa_ok && fb_ok && la != lb {
			longer := a if la > lb else b
			short_len := min(la, lb)
			if extra_cs, has_extra := _alt_nth_char_set(longer, short_len); has_extra && !_cs_overlaps(extra_cs, prefix_cs) {
				return false
			}
		}
	}

	// Compare leading mandatory single-char terms in lockstep.
	ai := 0
	bi := 0
	for {
		for ai < len(a.body) && _is_assertion_term(a.body[ai]) {
			ai += 1
		}
		for bi < len(b.body) && _is_assertion_term(b.body[bi]) {
			bi += 1
		}
		if ai >= len(a.body) || bi >= len(b.body) {
			// One alternative is a prefix of the other (e.g., `a` vs `aa` or `a` vs `a`).
			return true
		}
		ta := a.body[ai]
		tb := b.body[bi]
		if _is_single_char_term(ta) && _is_single_char_term(tb) {
			if !_cs_overlaps(_term_char_set(ta, 0), _term_char_set(tb, 0)) {
				return false
			}
			ai += 1
			bi += 1
			continue
		}
		// Fallback to first-char overlap from remaining tails.
		fa, na := _alt_first_chars_from(a, ai, 0)
		fb, nb := _alt_first_chars_from(b, bi, 0)
		if _cs_overlaps(fa, fb) || (na && nb) {
			return true
		}
		return false
	}
}

@(private = "file", require_results)
_is_assertion_term :: #force_inline proc "contextless" (term: regex.Term) -> bool {
	#partial switch _ in term {
	case ^regex.Boundary_Assertion, ^regex.Look_Around_Assertion:
		return true
	}
	return false
}

@(private = "file", require_results)
_is_single_char_term :: #force_inline proc "contextless" (term: regex.Term) -> bool {
	#partial switch t in term {
	case ^regex.Character, ^regex.Dot, ^regex.Character_Class_Escape, ^regex.Unicode_Property_Escape, ^regex.Character_Class:
		return t != nil
	}
	return false
}

@(private = "file", require_results)
_alt_is_zero_width :: proc "contextless" (alt: ^regex.Alternative) -> bool {
	if alt == nil {
		return true
	}
	for term in alt.body {
		if !_is_assertion_term(term) {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_alt_fixed_char_len :: proc "contextless" (alt: ^regex.Alternative) -> (int, bool) {
	if alt == nil {
		return 0, false
	}
	count := 0
	for term in alt.body {
		if _is_assertion_term(term) {
			continue
		}
		if _is_single_char_term(term) {
			count += 1
			continue
		}
		return 0, false
	}
	return count, true
}

@(private = "file", require_results)
_alt_nth_char_set :: proc "contextless" (alt: ^regex.Alternative, n: int) -> (_Char_Set, bool) {
	if alt == nil || n < 0 {
		return {}, false
	}
	idx := 0
	for term in alt.body {
		if _is_assertion_term(term) {
			continue
		}
		if _is_single_char_term(term) {
			if idx == n {
				return _term_char_set(term, 0), true
			}
			idx += 1
		} else {
			return {}, false
		}
	}
	return {}, false
}

@(private = "file", require_results)
_alt_has_disjoint_mandatory_sibling :: proc "contextless" (alt: ^regex.Alternative, target_idx: int, target_cs: _Char_Set) -> bool {
	for sib, sidx in alt.body {
		if sidx == target_idx {
			continue
		}
		if !_term_is_mandatory(sib, 0) {
			continue
		}
		sib_cs := _term_char_set(sib, 0)
		if !_cs_overlaps(target_cs, sib_cs) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_alt_has_redos :: proc "contextless" (alt: ^regex.Alternative, in_quant_nested: bool, in_quant_alt: bool, depth: int) -> bool {
	if alt == nil || depth > 64 {
		return false
	}

	if in_quant_nested {
		// Check if any term in this alternative contains an inner unbounded quantifier
		// without a mandatory disjoint separator sibling in the same alternative.
		for term, idx in alt.body {
			inner_cs, has_inner := _term_inner_unbounded_charset(term, 0)
			if !has_inner {
				continue
			}
			if !_alt_has_disjoint_mandatory_sibling(alt, idx, inner_cs) {
				return true
			}
		}
	}

	// Recurse into sub-terms. If a term has a mandatory disjoint separator sibling in this
	// alternative (e.g., `\.` in `(?:\.(?:0|[1-9]\d*|[a-z-][a-z0-9-]*))*`), the outer quantifier
	// cannot backtrack across iterations into an inner quantifier (`child_nested = false`), while
	// overlapping alternations like `(?:x(a|a))+` still remain checked via `in_quant_alt`.
	for term, idx in alt.body {
		child_nested := in_quant_nested
		has_prefix := false
		prefix_cs: _Char_Set
		if in_quant_nested {
			t_cs := _term_char_set(term, 0)
			if _alt_has_disjoint_mandatory_sibling(alt, idx, t_cs) {
				child_nested = false
			}
		}
		if in_quant_alt && idx > 0 {
			// Record leading mandatory prefix charset if one precedes this term (e.g., `\\` before `(?:\r\n|[\s\S]|$)`).
			for prev_i in 0 ..< idx {
				if _term_is_mandatory(alt.body[prev_i], 0) {
					has_prefix = true
					prefix_cs = _term_char_set(alt.body[prev_i], 0)
					break
				}
			}
		}

		#partial switch t in term {
		case ^regex.Quantifier:
			if t == nil {
				continue
			}
			unbounded := _is_unbounded_quant(t)
			if _term_has_redos(t.body, child_nested || unbounded, in_quant_alt || unbounded, depth + 1) {
				return true
			}
		case ^regex.Capturing_Group:
			if t != nil && _disjunction_has_redos(&t.body, child_nested, in_quant_alt, has_prefix, prefix_cs, depth + 1) {
				return true
			}
		case ^regex.Ignore_Group:
			if t != nil && _disjunction_has_redos(&t.body, child_nested, in_quant_alt, has_prefix, prefix_cs, depth + 1) {
				return true
			}
		case ^regex.Look_Around_Assertion:
			if t != nil && _disjunction_has_redos(&t.body, false, false, false, {}, depth + 1) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_term_has_redos :: proc "contextless" (term: regex.Term, in_quant_nested: bool, in_quant_alt: bool, depth: int) -> bool {
	if depth > 64 {
		return false
	}
	#partial switch t in term {
	case ^regex.Quantifier:
		if t == nil {
			return false
		}
		if in_quant_nested && _is_unbounded_quant(t) {
			return true
		}
		unbounded := _is_unbounded_quant(t)
		return _term_has_redos(t.body, in_quant_nested || unbounded, in_quant_alt || unbounded, depth + 1)
	case ^regex.Capturing_Group:
		return t != nil && _disjunction_has_redos(&t.body, in_quant_nested, in_quant_alt, false, {}, depth + 1)
	case ^regex.Ignore_Group:
		return t != nil && _disjunction_has_redos(&t.body, in_quant_nested, in_quant_alt, false, {}, depth + 1)
	case ^regex.Look_Around_Assertion:
		return t != nil && _disjunction_has_redos(&t.body, false, false, false, {}, depth + 1)
	}
	return false
}

@(private = "file", require_results)
_term_inner_unbounded_charset :: proc "contextless" (term: regex.Term, depth: int) -> (_Char_Set, bool) {
	if depth > 32 {
		return {}, false
	}
	#partial switch t in term {
	case ^regex.Quantifier:
		if t != nil && _is_unbounded_quant(t) {
			return _term_char_set(t.body, 0), true
		}
		if t != nil {
			return _term_inner_unbounded_charset(t.body, depth + 1)
		}
	case ^regex.Capturing_Group:
		if t != nil {
			return _disj_inner_unbounded_charset(&t.body, depth + 1)
		}
	case ^regex.Ignore_Group:
		if t != nil {
			return _disj_inner_unbounded_charset(&t.body, depth + 1)
		}
	}
	return {}, false
}

@(private = "file", require_results)
_disj_inner_unbounded_charset :: proc "contextless" (d: ^regex.Disjunction, depth: int) -> (_Char_Set, bool) {
	if d == nil || depth > 32 {
		return {}, false
	}
	for i in 0 ..< len(d.body) {
		alt := &d.body[i]
		for term in alt.body {
			if cs, ok := _term_inner_unbounded_charset(term, depth + 1); ok {
				return cs, true
			}
		}
	}
	return {}, false
}

@(private = "file", require_results)
_term_is_mandatory :: proc "contextless" (term: regex.Term, depth: int) -> bool {
	if depth > 32 {
		return false
	}
	#partial switch t in term {
	case ^regex.Character, ^regex.Dot, ^regex.Character_Class_Escape, ^regex.Unicode_Property_Escape, ^regex.Character_Class:
		return t != nil
	case ^regex.Quantifier:
		return t != nil && t.min >= 1 && _term_is_mandatory(t.body, depth + 1)
	case ^regex.Capturing_Group:
		return t != nil && _disj_is_mandatory(&t.body, depth + 1)
	case ^regex.Ignore_Group:
		return t != nil && _disj_is_mandatory(&t.body, depth + 1)
	}
	return false
}

@(private = "file", require_results)
_disj_is_mandatory :: proc "contextless" (d: ^regex.Disjunction, depth: int) -> bool {
	if d == nil || len(d.body) == 0 || depth > 32 {
		return false
	}
	for i in 0 ..< len(d.body) {
		alt := &d.body[i]
		alt_has_mand := false
		for term in alt.body {
			if _term_is_mandatory(term, depth + 1) {
				alt_has_mand = true
				break
			}
		}
		if !alt_has_mand {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_alt_first_chars :: proc "contextless" (alt: ^regex.Alternative, depth: int) -> (cs: _Char_Set, nullable: bool) {
	return _alt_first_chars_from(alt, 0, depth)
}

@(private = "file", require_results)
_alt_first_chars_from :: proc "contextless" (alt: ^regex.Alternative, start: int, depth: int) -> (cs: _Char_Set, nullable: bool) {
	if alt == nil || depth > 32 {
		return {}, true
	}
	nullable = true
	for i := start; i < len(alt.body); i += 1 {
		term := alt.body[i]
		#partial switch _ in term {
		case ^regex.Boundary_Assertion, ^regex.Look_Around_Assertion:
			continue
		}
		t_cs := _term_first_chars(term, depth + 1)
		cs = _cs_union(cs, t_cs)
		if _term_is_mandatory(term, 0) {
			nullable = false
			break
		}
	}
	return cs, nullable
}

@(private = "file", require_results)
_term_first_chars :: proc "contextless" (term: regex.Term, depth: int) -> _Char_Set {
	if depth > 32 {
		return _CS_ALL
	}
	#partial switch t in term {
	case ^regex.Quantifier:
		if t != nil {
			return _term_first_chars(t.body, depth + 1)
		}
	case ^regex.Capturing_Group:
		if t != nil {
			res: _Char_Set
			for i in 0 ..< len(t.body.body) {
				a_cs, _ := _alt_first_chars(&t.body.body[i], depth + 1)
				res = _cs_union(res, a_cs)
			}
			return res
		}
	case ^regex.Ignore_Group:
		if t != nil {
			res: _Char_Set
			for i in 0 ..< len(t.body.body) {
				a_cs, _ := _alt_first_chars(&t.body.body[i], depth + 1)
				res = _cs_union(res, a_cs)
			}
			return res
		}
	}
	return _term_char_set(term, depth)
}

@(private = "file", require_results)
_term_char_set :: proc "contextless" (term: regex.Term, depth: int) -> _Char_Set {
	if depth > 32 {
		return _CS_ALL
	}
	switch t in term {
	case ^regex.Character:
		if t == nil {
			return {}
		}
		res: _Char_Set
		_cs_add_byte(&res, t.value)
		return res
	case ^regex.Dot:
		return _CS_ALL
	case ^regex.Character_Class_Escape:
		if t == nil {
			return {}
		}
		return _class_escape_charset(t.kind)
	case ^regex.Unicode_Property_Escape:
		return _unicode_property_charset(t)
	case ^regex.Character_Class:
		if t == nil {
			return {}
		}
		res: _Char_Set
		for item in t.body {
			switch c in item {
			case ^regex.Character:
				if c != nil {
					_cs_add_byte(&res, c.value)
				}
			case ^regex.Character_Class_Range:
				if c != nil {
					lo := c.min.value
					hi := min(c.max.value, u32(127))
					for b := lo; b <= hi; b += 1 {
						_cs_add_byte(&res, b)
					}
					if c.max.value >= 128 {
						res.non_asc = true
					}
				}
			case ^regex.Character_Class_Escape:
				if c != nil {
					res = _cs_union(res, _class_escape_charset(c.kind))
				}
			case ^regex.Unicode_Property_Escape:
				res = _cs_union(res, _unicode_property_charset(c))
			case ^regex.Character_Class:
				res = _CS_ALL
			case ^regex.Class_String_Disjunction:
				res = _CS_ALL
			}
		}
		if t.negative {
			return _cs_invert(res)
		}
		return res
	case ^regex.Quantifier:
		if t != nil {
			return _term_char_set(t.body, depth + 1)
		}
	case ^regex.Capturing_Group:
		if t != nil {
			return _disj_char_set(&t.body, depth + 1)
		}
	case ^regex.Ignore_Group:
		if t != nil {
			return _disj_char_set(&t.body, depth + 1)
		}
	case ^regex.Boundary_Assertion, ^regex.Look_Around_Assertion:
		return {}
	case ^regex.Indexed_Reference, ^regex.Named_Reference:
		return _CS_ALL
	}
	return {}
}

@(private = "file", require_results)
_disj_char_set :: proc "contextless" (d: ^regex.Disjunction, depth: int) -> _Char_Set {
	if d == nil || depth > 32 {
		return _CS_ALL
	}
	res: _Char_Set
	for i in 0 ..< len(d.body) {
		alt := &d.body[i]
		for term in alt.body {
			res = _cs_union(res, _term_char_set(term, depth + 1))
		}
	}
	return res
}

@(private = "file", require_results)
_unicode_property_charset :: proc "contextless" (p: ^regex.Unicode_Property_Escape) -> _Char_Set {
	if p == nil {
		return _CS_ALL
	}
	prop := p.value if p.has_value else p.name
	res: _Char_Set
	switch prop {
	case "ID_Start", "IDS", "L", "Letter":
		for b in u32('A') ..= u32('Z') {
			_cs_add_byte(&res, b)
		}
		for b in u32('a') ..= u32('z') {
			_cs_add_byte(&res, b)
		}
		res.non_asc = true
	case "ID_Continue", "IDC":
		for b in u32('0') ..= u32('9') {
			_cs_add_byte(&res, b)
		}
		for b in u32('A') ..= u32('Z') {
			_cs_add_byte(&res, b)
		}
		for b in u32('a') ..= u32('z') {
			_cs_add_byte(&res, b)
		}
		_cs_add_byte(&res, '_')
		res.non_asc = true
	case "Lu", "Uppercase_Letter":
		for b in u32('A') ..= u32('Z') {
			_cs_add_byte(&res, b)
		}
		res.non_asc = true
	case "Ll", "Lowercase_Letter":
		for b in u32('a') ..= u32('z') {
			_cs_add_byte(&res, b)
		}
		res.non_asc = true
	case "N", "Nd", "Number", "Decimal_Number":
		for b in u32('0') ..= u32('9') {
			_cs_add_byte(&res, b)
		}
		res.non_asc = true
	case "White_Space", "WSpace":
		return _cs_invert(_class_escape_charset(.S)) if p.negative else _class_escape_charset(.S)
	case "ASCII":
		res = _Char_Set{lo = max(u64), hi = max(u64), non_asc = false}
	case "ASCII_Hex_Digit", "AHex", "Hex_Digit", "Hex":
		for b in u32('0') ..= u32('9') {
			_cs_add_byte(&res, b)
		}
		for b in u32('A') ..= u32('F') {
			_cs_add_byte(&res, b)
		}
		for b in u32('a') ..= u32('f') {
			_cs_add_byte(&res, b)
		}
		res.non_asc = prop == "Hex_Digit" || prop == "Hex"
	case:
		return _CS_ALL
	}
	return _cs_invert(res) if p.negative else res
}

@(private = "file", require_results)
_class_escape_charset :: proc "contextless" (kind: regex.Class_Escape_Kind) -> _Char_Set {
	res: _Char_Set
	switch kind {
	case .D:
		for b in u32('0') ..= u32('9') {
			_cs_add_byte(&res, b)
		}
		return res
	case .Negative_D:
		return _cs_invert(_class_escape_charset(.D))
	case .W:
		for b in u32('0') ..= u32('9') {
			_cs_add_byte(&res, b)
		}
		for b in u32('A') ..= u32('Z') {
			_cs_add_byte(&res, b)
		}
		for b in u32('a') ..= u32('z') {
			_cs_add_byte(&res, b)
		}
		_cs_add_byte(&res, '_')
		return res
	case .Negative_W:
		return _cs_invert(_class_escape_charset(.W))
	case .S:
		_cs_add_byte(&res, ' ')
		_cs_add_byte(&res, '\t')
		_cs_add_byte(&res, '\n')
		_cs_add_byte(&res, '\r')
		_cs_add_byte(&res, '\v')
		_cs_add_byte(&res, '\f')
		res.non_asc = true
		return res
	case .Negative_S:
		return _cs_invert(_class_escape_charset(.S))
	}
	return _CS_ALL
}

// =============================================================================
// Rule 19: `security/no-hardcoded-secret` (X11003) + Standalone Fast Scanner
// =============================================================================

// Standalone fast scanner for `security/no-hardcoded-secret` (X11003), usable directly on
// JSON, TOML, YAML, XML, Markdown, .env, or any raw text format without JS parsing.
lint_hardcoded_secrets :: proc(
	src: string,
	sf: ^source.Source_File,
	rules: ^lint_core.Rule_Config,
	bag: ^diag.Diag_Bag,
	base_offset: u32 = 0,
	alloc := context.allocator,
) {
	if bag == nil || len(src) == 0 {
		return
	}
	if uint(len(src)) > uint(sp.MAX_SOURCE_LEN) {
		return
	}
	sev, enabled := lint_core.to_diag_severity(
		lint_core.rule_severity(rules, .Security_No_Hardcoded_Secret),
	)
	if !enabled {
		return
	}
	if bag.allocator.procedure == nil && cap(bag.items) == 0 {
		bag.truncated = true
		return
	}
	_ = alloc

	source_id := sf.id if sf != nil else sp.SOURCE_ID_NONE
	eff_base := base_offset
	if eff_base == 0 && sf != nil && sf.desc.base_offset != 0 {
		eff_base = sf.desc.base_offset
	}

	// Track last emitted end offset to avoid double-reporting overlapping Tier 1 + Tier 2 matches.
	last_end := 0
	n := len(src)
	i := 0
	for i < n {
		// Tier 1: Check high-confidence provider prefixes at position i.
		if match_len, kind_label, matched := _match_provider_secret_at(src, i); matched {
			_emit_standalone_secret(bag, source_id, sev, eff_base, u32(i), u32(i + match_len), kind_label)
			if bag.truncated {
				return
			}
			last_end = i + match_len
			i = last_end
			continue
		}

		// Tier 2: Detect `key = "val"` / `"key": "val"` / `key: "val"` / `key: val` patterns.
		if i >= last_end && _is_key_start_byte(src[i]) {
			if key_end, val_start, val_end, ok := _try_parse_kv_secret(src, i); ok {
				key_str := src[i:key_end]
				val_str := src[val_start:val_end]
				if _is_secret_key_name(key_str) && _is_high_entropy_non_placeholder_secret(val_str) {
					// If value contains a Tier 1 provider prefix, let Tier 1 report it cleanly or report once.
					if _, kind_lbl, has_t1 := _find_provider_secret_in_str(val_str); has_t1 {
						_emit_standalone_secret(bag, source_id, sev, eff_base, u32(val_start), u32(val_end), kind_lbl)
					} else {
						_emit_standalone_secret(bag, source_id, sev, eff_base, u32(val_start), u32(val_end), "hardcoded secret")
					}
					if bag.truncated {
						return
					}
					last_end = val_end
					i = val_end
					continue
				}
			}
		}

		i += 1
	}
}

@(private = "file")
_emit_standalone_secret :: proc(
	bag: ^diag.Diag_Bag,
	source_id: sp.Source_Id,
	sev: diag.Severity,
	base_offset: u32,
	start: u32,
	end: u32,
	found_label: string,
) {
	shifted, ok := sp.shift(sp.from_bounds(start, end), base_offset)
	if !ok {
		return
	}
	meta := lint_core.ALL_RULES[.Security_No_Hardcoded_Secret]
	diag.bag_push(
		bag,
		diag.Diagnostic{
			span      = shifted,
			source_id = source_id,
			code      = diag.Diag_Code(meta.code),
			severity  = sev,
			tag       = meta.name,
			expected  = "environment variable or secret manager reference",
			found     = found_label,
			hint      = "do not hardcode API keys, tokens, or secrets in source files",
		},
	)
}

// Check any JS string literal / static template literal for Tier 1 provider prefixes.
@(private = "package")
_check_string_provider_secret :: proc(l: ^_Linter, value: string, span: sp.Span) -> bool {
	if !(.Security_No_Hardcoded_Secret in l.enabled) || len(value) < 12 {
		return false
	}
	if _, kind_lbl, ok := _find_provider_secret_in_str(value); ok {
		_emit_diag(
			l,
			.Security_No_Hardcoded_Secret,
			span,
			expected = "environment variable or secret manager reference",
			found    = kind_lbl,
			hint     = "do not hardcode API keys, tokens, or private keys in source files",
		)
		return true
	}
	return false
}

// Check secret-named JS variable / assignment / object property / class field against Tier 2 rules.
@(private = "package")
_check_named_secret_assignment :: proc(l: ^_Linter, key_name: string, val_expr: ast.Expr) {
	if !(.Security_No_Hardcoded_Secret in l.enabled) || val_expr == nil || len(key_name) < 6 {
		return
	}
	// Fast exit: 95%+ of variable/property initializers are not string literals >= 16 bytes.
	val_str, ok := _static_string_expr(val_expr)
	if !ok || len(val_str) < 16 {
		return
	}
	if !_is_secret_key_name(key_name) {
		return
	}
	// Avoid double-reporting if Tier 1 provider prefix already matches this literal (visited in AST).
	if _, _, is_t1 := _find_provider_secret_in_str(val_str); is_t1 {
		return
	}
	if _is_high_entropy_non_placeholder_secret(val_str) {
		_emit_diag(
			l,
			.Security_No_Hardcoded_Secret,
			ast.expr_span(val_expr),
			expected = "environment variable or secret manager reference",
			found    = "hardcoded secret",
			hint     = "high-entropy string assigned to secret-named identifier",
		)
	}
}

// Fast 1-byte trigger table for Tier 1 provider secret prefixes:
// sk_live_, rk_live_, ghp_/gho_/ghu_/ghs_/github_pat_, AKIA/ASIA/AIza, xox[baprs]-, SG., -----BEGIN
@(private = "file", rodata)
_SECRET_T1_START := [256]u8{
	's' = 1,
	'r' = 1,
	'g' = 1,
	'A' = 1,
	'x' = 1,
	'S' = 1,
	'-' = 1,
}

@(private = "file", require_results)
_find_provider_secret_in_str :: proc "contextless" (s: string) -> (idx: int, label: string, ok: bool) {
	n := len(s)
	if n < 12 {
		return 0, "", false
	}
	// Any valid Tier 1 secret is at least 15 bytes long (`xoxb-...`), keep margin `n - 11` safe.
	limit := n - 11
	for i := 0; i < limit; i += 1 {
		#no_bounds_check b := s[i]
		#no_bounds_check if _SECRET_T1_START[b] == 0 {
			continue
		}
		// Quick 2nd-byte filter rejects ~99.5% of trigger-byte hits before calling full matcher.
		#no_bounds_check b1 := s[i + 1]
		switch b {
		case 's', 'r':
			if b1 != 'k' { continue }
		case 'g':
			if b1 != 'h' && b1 != 'i' { continue }
		case 'A':
			if b1 != 'K' && b1 != 'S' && b1 != 'I' { continue }
		case 'x':
			if b1 != 'o' { continue }
		case 'S':
			if b1 != 'G' { continue }
		case '-':
			if b1 != '-' { continue }
		}
		if _, lbl, matched := _match_provider_secret_at(s, i); matched {
			return i, lbl, true
		}
	}
	return 0, "", false
}

@(private = "file", require_results)
_match_provider_secret_at :: proc "contextless" (s: string, i: int) -> (match_len: int, label: string, ok: bool) {
	n := len(s)
	if i >= n {
		return 0, "", false
	}
	// Require word-like boundary before prefix so mid-word occurrences don't false-positive.
	if i > 0 && _is_alnum(s[i - 1]) {
		return 0, "", false
	}
	b := s[i]
	switch b {
	case 's':
		// Stripe live secret key `sk_live_...` (explicitly skip `sk_test_`).
		if _has_prefix_at(s, i, "sk_live_") {
			end := _scan_token_chars(s, i + 8)
			if end - (i + 8) >= 8 {
				return end - i, "Stripe live secret key", true
			}
		}
	case 'r':
		// Stripe restricted live key `rk_live_...`.
		if _has_prefix_at(s, i, "rk_live_") {
			end := _scan_token_chars(s, i + 8)
			if end - (i + 8) >= 8 {
				return end - i, "Stripe restricted live key", true
			}
		}
	case 'g':
		// GitHub tokens: `ghp_`, `gho_`, `ghu_`, `ghs_`, `github_pat_`.
		if _has_prefix_at(s, i, "ghp_") || _has_prefix_at(s, i, "gho_") || _has_prefix_at(s, i, "ghu_") || _has_prefix_at(s, i, "ghs_") {
			end := _scan_alnum_chars(s, i + 4)
			if end - (i + 4) >= 20 {
				return end - i, "GitHub token", true
			}
		} else if _has_prefix_at(s, i, "github_pat_") {
			end := _scan_token_chars(s, i + 11)
			if end - (i + 11) >= 20 {
				return end - i, "GitHub personal access token", true
			}
		}
	case 'A':
		// AWS access key IDs: `AKIA[0-9A-Z]{16}`, `ASIA[0-9A-Z]{16}`.
		if (_has_prefix_at(s, i, "AKIA") || _has_prefix_at(s, i, "ASIA")) && i + 20 <= n {
			all_upper_alnum := true
			for k in i + 4 ..< i + 20 {
				c := s[k]
				if !((c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z')) {
					all_upper_alnum = false
					break
				}
			}
			if all_upper_alnum && (i + 20 == n || !_is_alnum(s[i + 20])) {
				return 20, "AWS access key ID", true
			}
		} else if _has_prefix_at(s, i, "AIza") && i + 39 <= n {
			// Google API key: `AIza[0-9A-Za-z_-]{35}`.
			valid := true
			for k in i + 4 ..< i + 39 {
				if !_is_token_char(s[k]) {
					valid = false
					break
				}
			}
			if valid && (i + 39 == n || !_is_token_char(s[i + 39])) {
				return 39, "Google API key", true
			}
		}
	case 'x':
		// Slack tokens: `xox[baprs]-...`
		if i + 5 < n && s[i + 1] == 'o' && s[i + 2] == 'x' && s[i + 4] == '-' {
			kind_ch := s[i + 3]
			if kind_ch == 'b' || kind_ch == 'a' || kind_ch == 'p' || kind_ch == 'r' || kind_ch == 's' {
				end := _scan_token_chars(s, i + 5)
				if end - (i + 5) >= 10 {
					return end - i, "Slack token", true
				}
			}
		}
	case 'S':
		// SendGrid API key: `SG.[A-Za-z0-9_-]{16,}`
		if _has_prefix_at(s, i, "SG.") {
			end := _scan_token_or_dot_chars(s, i + 3)
			if end - (i + 3) >= 16 {
				return end - i, "SendGrid API key", true
			}
		}
	case '-':
		// PEM private key header: `-----BEGIN (RSA |EC |OPENSSH |DSA |)?PRIVATE KEY-----`
		if _has_prefix_at(s, i, "-----BEGIN ") {
			j := i + 11
			if _has_prefix_at(s, j, "RSA ") {
				j += 4
			} else if _has_prefix_at(s, j, "EC ") {
				j += 3
			} else if _has_prefix_at(s, j, "OPENSSH ") {
				j += 8
			} else if _has_prefix_at(s, j, "DSA ") {
				j += 4
			}
			if _has_prefix_at(s, j, "PRIVATE KEY-----") {
				return (j + 16) - i, "PEM private key", true
			}
		}
	}
	return 0, "", false
}

@(private = "file", require_results)
_has_prefix_at :: #force_inline proc "contextless" (s: string, i: int, prefix: string) -> bool {
	if i + len(prefix) > len(s) {
		return false
	}
	return s[i:i + len(prefix)] == prefix
}

@(private = "file", require_results)
_is_alnum :: #force_inline proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
}

@(private = "file", require_results)
_is_token_char :: #force_inline proc "contextless" (c: u8) -> bool {
	return _is_alnum(c) || c == '_' || c == '-'
}

@(private = "file", require_results)
_scan_alnum_chars :: proc "contextless" (s: string, start: int) -> int {
	i := start
	for i < len(s) && _is_alnum(s[i]) {
		i += 1
	}
	return i
}

@(private = "file", require_results)
_scan_token_chars :: proc "contextless" (s: string, start: int) -> int {
	i := start
	for i < len(s) && _is_token_char(s[i]) {
		i += 1
	}
	return i
}

@(private = "file", require_results)
_scan_token_or_dot_chars :: proc "contextless" (s: string, start: int) -> int {
	i := start
	for i < len(s) && (_is_token_char(s[i]) || s[i] == '.') {
		i += 1
	}
	return i
}

@(private = "file", require_results)
_is_key_start_byte :: #force_inline proc "contextless" (b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_'
}

@(private = "file", require_results)
_try_parse_kv_secret :: proc "contextless" (src: string, start: int) -> (key_end, val_start, val_end: int, ok: bool) {
	n := len(src)
	// Require boundary before key (start of line, quote, whitespace, `{`, `,`).
	if start > 0 {
		prev := src[start - 1]
		if _is_alnum(prev) || prev == '_' || prev == '-' {
			return 0, 0, 0, false
		}
	}

	i := start
	for i < n && (_is_alnum(src[i]) || src[i] == '_' || src[i] == '-') {
		i += 1
	}
	key_end = i
	if key_end - start < 6 || key_end - start > 64 {
		return 0, 0, 0, false
	}

	// Optional closing quote on key (JSON/TOML `"api_key": "..."`).
	if i < n && (src[i] == '"' || src[i] == '\'') {
		i += 1
	}
	// Skip horizontal whitespace.
	for i < n && (src[i] == ' ' || src[i] == '\t') {
		i += 1
	}
	if i >= n || (src[i] != '=' && src[i] != ':') {
		return 0, 0, 0, false
	}
	i += 1
	// Skip horizontal whitespace after `=` / `:`.
	for i < n && (src[i] == ' ' || src[i] == '\t') {
		i += 1
	}
	if i >= n {
		return 0, 0, 0, false
	}

	if src[i] == '"' || src[i] == '\'' {
		quote := src[i]
		i += 1
		val_start = i
		for i < n && src[i] != quote && src[i] != '\n' && src[i] != '\r' {
			if src[i] == '\\' && i + 1 < n {
				i += 2
				continue
			}
			i += 1
		}
		if i >= n || src[i] != quote {
			return 0, 0, 0, false
		}
		val_end = i
		return key_end, val_start, val_end, true
	}

	// Unquoted YAML / .env scalar value until whitespace, comment, or line terminator.
	val_start = i
	for i < n && src[i] != ' ' && src[i] != '\t' && src[i] != '\n' && src[i] != '\r' && src[i] != '#' && src[i] != ',' && src[i] != '}' {
		i += 1
	}
	val_end = i
	if val_end - val_start >= 16 {
		return key_end, val_start, val_end, true
	}
	return 0, 0, 0, false
}

@(private = "file", rodata)
_SECRET_KEYS := [?]string{
	"apikey",
	"secret",
	"secretkey",
	"privatekey",
	"password",
	"passwd",
	"accesstoken",
	"authtoken",
	"clientsecret",
	"bearertoken",
	"jwtsecret",
	"signingsecret",
	"encryptionkey",
	"dbpassword",
}

@(private = "file", rodata)
_SECRET_PLACEHOLDERS := [?]string{
	"example",
	"test",
	"dummy",
	"fake",
	"mock",
	"placeholder",
	"changeme",
	"your_",
	"your-",
	"xxxx",
	"0000",
	"1234",
	"todo",
	"redacted",
	"${",
	"process.env",
	"localhost",
	"sample",
	"replace_me",
}

// Match secret-indicating key names case-insensitively (ignoring underscores/hyphens).
@(private = "file", require_results)
_is_secret_key_name :: proc "contextless" (name: string) -> bool {
	// Normalize into stack buffer (lowercase, strip `_` and `-`).
	buf: [64]u8 = ---
	pos := 0
	for i in 0 ..< len(name) {
		b := name[i]
		if b == '_' || b == '-' {
			continue
		}
		if pos >= len(buf) {
			break
		}
		buf[pos] = _ascii_lower_byte(b)
		pos += 1
	}
	norm := string(buf[:pos])
	if len(norm) < 6 {
		return false
	}

	for sk in _SECRET_KEYS {
		if norm == sk || _str_ends_with(norm, sk) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_high_entropy_non_placeholder_secret :: proc "contextless" (val: string) -> bool {
	if len(val) < 16 {
		return false
	}
	// Skip URLs, file paths, or values with whitespace.
	if _has_prefix_at(val, 0, "http://") || _has_prefix_at(val, 0, "https://") ||
		_has_prefix_at(val, 0, "./") || _has_prefix_at(val, 0, "../") || val[0] == '/' {
		return false
	}
	for i in 0 ..< len(val) {
		if val[i] == ' ' || val[i] == '\t' || val[i] == '\n' || val[i] == '\r' {
			return false
		}
	}
	if _contains_placeholder_word(val) {
		return false
	}
	return _shannon_entropy(val) >= 3.3
}

@(private = "file", require_results)
_contains_placeholder_word :: proc "contextless" (val: string) -> bool {
	for p in _SECRET_PLACEHOLDERS {
		if _contains_ascii_ci(val, p) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_shannon_entropy :: proc "contextless" (s: string) -> f64 {
	n := len(s)
	if n == 0 {
		return 0
	}
	counts: [256]u32
	for i in 0 ..< n {
		counts[s[i]] += 1
	}
	nf := f64(n)
	ent: f64 = 0
	for c in counts {
		if c > 0 {
			p := f64(c) / nf
			ent -= p * math.log2(p)
		}
	}
	return ent
}

@(private = "file", require_results)
_contains_ascii_ci :: proc "contextless" (haystack, needle_lower: string) -> bool {
	hn := len(haystack)
	nn := len(needle_lower)
	if nn == 0 || nn > hn {
		return false
	}
	for i := 0; i <= hn - nn; i += 1 {
		match := true
		for j in 0 ..< nn {
			if _ascii_lower_byte(haystack[i + j]) != needle_lower[j] {
				match = false
				break
			}
		}
		if match {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_str_ends_with :: proc "contextless" (s, suffix: string) -> bool {
	if len(suffix) > len(s) {
		return false
	}
	return s[len(s) - len(suffix):] == suffix
}

// =============================================================================
// Rule 20: `security/no-inner-html` (X11004)
// Rule 21: `security/no-unsafe-href` (X11005)
// Rule 22: `security/no-proto-pollution` (X11006)
// =============================================================================

@(private = "package")
_check_security_assignment :: proc(l: ^_Linter, assign: ^ast.Assignment_Expr) {
	if assign == nil {
		return
	}

	// Rule 20: `security/no-inner-html` (`.innerHTML =` / `.outerHTML =`)
	if .Security_No_Inner_Html in l.enabled {
		prop_name, is_html_sink := _assign_target_html_sink(assign.left)
		if is_html_sink {
			// FP GUARD: Allow clearing with empty static string (`el.innerHTML = ""`).
			if s, is_str := _static_string_expr(assign.right); !(is_str && len(s) == 0) {
				_emit_diag(
					l,
					.Security_No_Inner_Html,
					assign.span,
					expected = "textContent or sanitized DOM API",
					found    = prop_name,
					hint     = "assigning to innerHTML/outerHTML risks XSS",
				)
			}
		}
	}

	// Rule 21: `security/no-unsafe-href` (`el.href = "javascript:..."`, `location.href = "..."`)
	if .Security_No_Unsafe_Href in l.enabled {
		if prop_name, ok := _assign_target_url_sink(assign.left); ok {
			if url_str, is_str := _static_string_expr(assign.right); is_str && _is_unsafe_url(url_str) {
				_emit_diag(
					l,
					.Security_No_Unsafe_Href,
					ast.expr_span(assign.right),
					expected = "safe URL scheme (https:, http:, relative path)",
					found    = prop_name,
					hint     = "avoid javascript:, vbscript:, or data:text/html URLs",
				)
			}
		}
	}

	// Rule 22: `security/no-proto-pollution`
	if .Security_No_Proto_Pollution in l.enabled {
		if _assign_target_is_proto_pollution(assign.left) {
			_emit_diag(
				l,
				.Security_No_Proto_Pollution,
				assign.span,
				found = "prototype mutation",
				hint  = "avoid assigning to __proto__, constructor.prototype, or Object.prototype",
			)
		}
	}

	// Rule 19 Tier 2: secret-named assignment (`config.apiKey = "..."` / `apiKey = "..."`).
	if .Security_No_Hardcoded_Secret in l.enabled && assign.op == .Assign {
		#partial switch t in assign.left {
		case ^ast.Ident_Ref:
			if t != nil {
				_check_named_secret_assignment(l, t.name, assign.right)
			}
		case ^ast.Static_Member_Expr:
			if t != nil {
				_check_named_secret_assignment(l, t.property.name, assign.right)
			}
		case ^ast.Computed_Member_Expr:
			if t != nil {
				if k, ok := _static_string_expr(t.expression); ok {
					_check_named_secret_assignment(l, k, assign.right)
				}
			}
		}
	}
}

@(private = "package")
_check_security_call :: proc(l: ^_Linter, call: ^ast.Call_Expr) {
	if call == nil {
		return
	}

	// Rule 17: `security/no-eval`
	_check_no_eval_call(l, call)

	// Rule 20: `security/no-inner-html` (`document.write`, `document.writeln`, `*.insertAdjacentHTML`)
	if .Security_No_Inner_Html in l.enabled {
		if sm, ok := ast.expr_without_parens(call.callee).(^ast.Static_Member_Expr); ok && sm != nil {
			pname := sm.property.name
			if pname == "insertAdjacentHTML" {
				_emit_diag(
					l,
					.Security_No_Inner_Html,
					call.span,
					expected = "safe DOM manipulation",
					found    = "insertAdjacentHTML()",
					hint     = "avoid insertAdjacentHTML() with unsanitized HTML",
				)
			} else if (pname == "write" || pname == "writeln") && _is_document_expr(sm.object) {
				_emit_diag(
					l,
					.Security_No_Inner_Html,
					call.span,
					expected = "safe DOM manipulation",
					found    = "document.write()" if pname == "write" else "document.writeln()",
					hint     = "avoid document.write()/writeln() due to XSS risk",
				)
			}
		}
	}

	// Rule 23: `security/no-shell-injection`
	if .Security_No_Shell_Injection in l.enabled {
		_check_shell_injection(l, call)
	}
}

@(private = "file", require_results)
_assign_target_html_sink :: proc "contextless" (target: ast.Assign_Target) -> (string, bool) {
	#partial switch t in target {
	case ^ast.Static_Member_Expr:
		if t != nil && (t.property.name == "innerHTML" || t.property.name == "outerHTML") {
			return t.property.name, true
		}
	case ^ast.Computed_Member_Expr:
		if t != nil {
			if s, ok := _static_string_expr(t.expression); ok && (s == "innerHTML" || s == "outerHTML") {
				return s, true
			}
		}
	}
	return "", false
}

@(private = "file", require_results)
_assign_target_url_sink :: proc "contextless" (target: ast.Assign_Target) -> (string, bool) {
	#partial switch t in target {
	case ^ast.Static_Member_Expr:
		if t != nil && (t.property.name == "href" || t.property.name == "src") {
			return t.property.name, true
		}
	case ^ast.Computed_Member_Expr:
		if t != nil {
			if s, ok := _static_string_expr(t.expression); ok && (s == "href" || s == "src") {
				return s, true
			}
		}
	}
	return "", false
}

@(private = "file", require_results)
_is_document_expr :: proc "contextless" (expr: ast.Expr) -> bool {
	e := ast.expr_without_parens(expr)
	#partial switch v in e {
	case ^ast.Ident_Ref:
		return v != nil && v.name == "document"
	case ^ast.Static_Member_Expr:
		return v != nil && v.property.name == "document" && _is_global_object_expr(v.object)
	}
	return false
}

@(private = "package", require_results)
_is_unsafe_url :: proc "contextless" (s: string) -> bool {
	// Trim leading whitespace and ASCII control characters (browsers strip control chars in URL schemes).
	i := 0
	for i < len(s) && s[i] <= 0x20 {
		i += 1
	}
	trimmed := s[i:]
	return _has_prefix_ascii_ci(trimmed, "javascript:") ||
		_has_prefix_ascii_ci(trimmed, "vbscript:") ||
		_has_prefix_ascii_ci(trimmed, "data:text/html")
}

@(private = "file", require_results)
_has_prefix_ascii_ci :: proc "contextless" (s, lower_prefix: string) -> bool {
	if len(s) < len(lower_prefix) {
		return false
	}
	for i in 0 ..< len(lower_prefix) {
		if _ascii_lower_byte(s[i]) != lower_prefix[i] {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_assign_target_is_proto_pollution :: proc "contextless" (target: ast.Assign_Target) -> bool {
	#partial switch t in target {
	case ^ast.Static_Member_Expr:
		if t == nil {
			return false
		}
		if t.property.name == "__proto__" {
			return true
		}
		// `x.constructor.prototype = ...` or `Object.prototype.x = ...` or `x.constructor.prototype.y = ...`
		if t.property.name == "prototype" && _expr_ends_with_constructor(t.object) {
			return true
		}
		return _expr_is_proto_root(t.object)
	case ^ast.Computed_Member_Expr:
		if t == nil {
			return false
		}
		if k, ok := _static_string_expr(t.expression); ok {
			if k == "__proto__" {
				return true
			}
			if k == "prototype" && _expr_ends_with_constructor(t.object) {
				return true
			}
		}
		// `Object.prototype[dynamicKey] = ...`, `obj.__proto__[k] = ...`, `obj.constructor.prototype[k] = ...`
		return _expr_is_proto_root(t.object)
	}
	return false
}

@(private = "file", require_results)
_expr_ends_with_constructor :: proc "contextless" (expr: ast.Expr) -> bool {
	e := ast.expr_without_parens(expr)
	#partial switch v in e {
	case ^ast.Static_Member_Expr:
		return v != nil && v.property.name == "constructor"
	case ^ast.Computed_Member_Expr:
		if v != nil {
			if k, ok := _static_string_expr(v.expression); ok && k == "constructor" {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_expr_is_proto_root :: proc "contextless" (expr: ast.Expr) -> bool {
	e := ast.expr_without_parens(expr)
	#partial switch v in e {
	case ^ast.Static_Member_Expr:
		if v == nil {
			return false
		}
		if v.property.name == "__proto__" {
			return true
		}
		if v.property.name == "prototype" {
			if obj_id, ok := ast.expr_without_parens(v.object).(^ast.Ident_Ref); ok && obj_id != nil && obj_id.name == "Object" {
				return true
			}
			if _expr_ends_with_constructor(v.object) {
				return true
			}
		}
		return _expr_is_proto_root(v.object)
	case ^ast.Computed_Member_Expr:
		if v == nil {
			return false
		}
		if k, ok := _static_string_expr(v.expression); ok {
			if k == "__proto__" {
				return true
			}
			if k == "prototype" {
				if obj_id, is_id := ast.expr_without_parens(v.object).(^ast.Ident_Ref); is_id && obj_id != nil && obj_id.name == "Object" {
					return true
				}
				if _expr_ends_with_constructor(v.object) {
					return true
				}
			}
		}
		return _expr_is_proto_root(v.object)
	}
	return false
}

// =============================================================================
// Rule 23: `security/no-shell-injection` (X11007)
// =============================================================================

@(private = "file")
_check_shell_injection :: proc(l: ^_Linter, call: ^ast.Call_Expr) {
	if len(call.arguments) == 0 {
		return
	}
	callee := ast.expr_without_parens(call.callee)
	fn_kind := 0 // 1 = exec/execSync, 2 = spawn/spawnSync
	fn_name := ""

	#partial switch c in callee {
	case ^ast.Ident_Ref:
		if c == nil {
			return
		}
		if _slice_contains_str(l.cp_exec_ids[:], c.name) {
			fn_kind = 1
			fn_name = c.name
		} else if _slice_contains_str(l.cp_spawn_ids[:], c.name) {
			fn_kind = 2
			fn_name = c.name
		} else if !_slice_contains_str(l.non_cp_local_ids[:], c.name) {
			switch c.name {
			case "execSync":
				fn_kind = 1
				fn_name = "execSync"
			case "exec":
				fn_kind = 1
				fn_name = "exec"
			case "spawn", "spawnSync":
				fn_kind = 2
				fn_name = c.name
			}
		}
	case ^ast.Static_Member_Expr:
		if c == nil {
			return
		}
		pname := c.property.name
		switch pname {
		case "execSync":
			fn_kind = 1
			fn_name = "execSync"
		case "exec":
			// FP GUARD: Avoid flagging `regex.exec(str)`! Only flag child_process-like receivers.
			if _is_child_process_receiver(l, c.object) {
				fn_kind = 1
				fn_name = "exec"
			}
		case "spawn", "spawnSync":
			fn_kind = 2
			fn_name = pname
		}
	}

	if fn_kind == 0 {
		return
	}

	arg0, is_expr := ast.argument_as_expr(call.arguments[0])
	if !is_expr {
		return
	}
	// FP GUARD: Static literal commands like `execSync("git status")` are safe.
	if _, is_static := _static_string_expr(arg0); is_static {
		return
	}
	// FP GUARD: `exec([...])` passing an array literal is a custom helper, not Node's `child_process.exec(cmdStr)`.
	if fn_kind == 1 {
		if _, is_arr := ast.expr_without_parens(arg0).(^ast.Array_Expr); is_arr {
			return
		}
	}

	if fn_kind == 2 {
		// `spawn` / `spawnSync` only risks shell injection when `{ shell: true }` (or truthy shell option) is passed.
		if !_args_have_shell_option(call.arguments[1:]) {
			return
		}
	}

	_emit_diag(
		l,
		.Security_No_Shell_Injection,
		call.span,
		expected = "execFile/spawn with argument array and shell: false",
		found    = fn_name,
		hint     = "dynamic command passed to shell execution risks command injection",
	)
}

@(private = "file", require_results)
_is_child_process_receiver :: proc(l: ^_Linter, obj: ast.Expr) -> bool {
	u := ast.expr_without_parens(obj)
	#partial switch v in u {
	case ^ast.Ident_Ref:
		if v == nil {
			return false
		}
		switch v.name {
		case "child_process", "childProcess", "cp", "proc", "shell", "sh":
			return true
		}
		return _slice_contains_str(l.cp_ns_ids[:], v.name)
	case ^ast.Call_Expr:
		return _is_require_child_process(u)
	}
	return false
}

@(private = "file", require_results)
_args_have_shell_option :: proc "contextless" (args: []ast.Argument) -> bool {
	for arg in args {
		expr, ok := ast.argument_as_expr(arg)
		if !ok {
			continue
		}
		obj, is_obj := ast.expr_without_parens(expr).(^ast.Object_Expr)
		if !is_obj || obj == nil {
			continue
		}
		for prop in obj.properties {
			op, is_op := prop.(^ast.Object_Property)
			if !is_op || op == nil || op.kind != .Init {
				continue
			}
			k, k_ok := ecmascript.prop_name(ast.object_property_key(op), .Computed in op.flags)
			if !k_ok || k != "shell" {
				continue
			}
			val := ast.expr_without_parens(op.value)
			if b, is_b := val.(^ast.Boolean_Literal); is_b && b != nil {
				return b.value
			}
			if s, is_s := _static_string_expr(val); is_s {
				return len(s) > 0
			}
			// Dynamic `shell: expr` or truthy value -> conservative skip unless literal true/string.
		}
	}
	return false
}

// =============================================================================
// Rule 20/21/24: JSX Security Rules (`dangerouslySetInnerHTML`, `href="javascript:"`, `target="_blank"`)
// =============================================================================

@(private = "package")
_check_jsx_security :: proc(l: ^_Linter, open: ^ast.Jsx_Opening_Element) {
	if open == nil || len(open.attributes) == 0 {
		return
	}

	check_inner := .Security_No_Inner_Html in l.enabled
	check_href := .Security_No_Unsafe_Href in l.enabled
	check_blank := .Security_No_Target_Blank in l.enabled

	if !check_inner && !check_href && !check_blank {
		return
	}

	is_anchor := false
	if id, ok := open.name.(ast.Jsx_Identifier); ok && id.name == "a" {
		is_anchor = true
	}

	has_href := false
	has_target_blank := false
	target_attr_span := sp.SPAN_NONE
	has_rel := false
	rel_is_safe := false
	has_spread := false

	for &attr in open.attributes {
		if attr.kind == .Spread {
			has_spread = true
			continue
		}
		if attr.is_namespaced {
			continue
		}
		aname := attr.name.ident

		// Rule 20: `dangerouslySetInnerHTML`
		if check_inner && aname == "dangerouslySetInnerHTML" {
			_emit_diag(
				l,
				.Security_No_Inner_Html,
				attr.span,
				expected = "escaped JSX children or sanitized HTML",
				found    = "dangerouslySetInnerHTML",
				hint     = "avoid dangerouslySetInnerHTML due to XSS risk",
			)
		}

		// Rule 21: `security/no-unsafe-href`
		if check_href && (aname == "href" || aname == "src" || aname == "action" || aname == "formAction") {
			if val_str, ok := _jsx_attr_static_string(&attr); ok && _is_unsafe_url(val_str) {
				_emit_diag(
					l,
					.Security_No_Unsafe_Href,
					attr.value_span if sp.is_valid(attr.value_span) else attr.span,
					expected = "safe URL scheme",
					found    = aname,
					hint     = "avoid javascript:, vbscript:, or data:text/html URLs in JSX attributes",
				)
			}
		}

		// Rule 24: collect anchor attributes for `security/no-target-blank`
		if check_blank && is_anchor {
			switch aname {
			case "href":
				if val_str, ok := _jsx_attr_static_string(&attr); ok {
					// Skip pure fragment links `#section`
					if len(val_str) > 0 && val_str[0] != '#' {
						has_href = true
					}
				} else {
					// Dynamic `href={url}`
					has_href = true
				}
			case "target":
				if val_str, ok := _jsx_attr_static_string(&attr); ok && _ascii_eq_ci(val_str, "_blank") {
					has_target_blank = true
					target_attr_span = attr.span
				}
			case "rel":
				has_rel = true
				if val_str, ok := _jsx_attr_static_string(&attr); ok {
					if _rel_contains_safe_token(val_str) {
						rel_is_safe = true
					}
				} else {
					// Dynamic `rel={...}`: avoid false positive.
					rel_is_safe = true
				}
			}
		}
	}

	if check_blank && is_anchor && has_target_blank && has_href && !rel_is_safe {
		has_fix := !has_rel && !has_spread && sp.is_valid(target_attr_span)
		fix_span := sp.empty_at(target_attr_span.end) if has_fix else sp.SPAN_NONE
		_emit_diag(
			l,
			.Security_No_Target_Blank,
			target_attr_span,
			expected        = `rel="noopener noreferrer"`,
			found           = `target="_blank" without rel="noopener"`,
			hint            = `add rel="noopener noreferrer" to links with target="_blank"`,
			has_fix         = has_fix,
			fix_span        = fix_span,
			fix_replacement = ` rel="noopener noreferrer"`,
			fix_safety      = .Safe,
		)
	}
}

@(private = "file", require_results)
_jsx_attr_static_string :: proc "contextless" (attr: ^ast.Jsx_Attribute_Item) -> (string, bool) {
	#partial switch attr.kind {
	case .String:
		if .Has_Lone_Surrogate in attr.str_flags {
			return "", false
		}
		return str.js_str_as_utf8(attr.value.str)
	case .Expr:
		if attr.value.expr != nil {
			return _static_string_expr(attr.value.expr)
		}
	}
	return "", false
}

@(private = "file", require_results)
_ascii_eq_ci :: proc "contextless" (a, lower_b: string) -> bool {
	if len(a) != len(lower_b) {
		return false
	}
	for i in 0 ..< len(a) {
		if _ascii_lower_byte(a[i]) != lower_b[i] {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_rel_contains_safe_token :: proc "contextless" (rel: string) -> bool {
	n := len(rel)
	i := 0
	for i < n {
		for i < n && (rel[i] == ' ' || rel[i] == '\t' || rel[i] == '\n' || rel[i] == '\r') {
			i += 1
		}
		start := i
		for i < n && rel[i] != ' ' && rel[i] != '\t' && rel[i] != '\n' && rel[i] != '\r' {
			i += 1
		}
		if i > start {
			tok := rel[start:i]
			if _ascii_eq_ci(tok, "noopener") || _ascii_eq_ci(tok, "noreferrer") {
				return true
			}
		}
	}
	return false
}
