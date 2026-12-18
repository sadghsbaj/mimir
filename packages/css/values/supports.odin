#+vet explicit-allocators
package css_values

import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

// Discriminant for a typed `@supports` query condition node.
Supports_Query_Kind :: enum u8 {
	Not = 0,
	And,
	Or,
	Declaration,      // `(display: grid)`
	Selector,         // `selector(:has(> img))`
	Font_Tech,        // `font-tech(color-COLRv1)`
	Font_Format,      // `font-format(woff2)` / `font-format("woff2")`
	At_Rule,          // 2026 `at-rule(@starting-style)`
	Named_Feature,    // 2026 `named-feature(anchor-position-follows-transforms)`
	General_Enclosed, // Unknown / forward-compatible test (evaluates to false per spec)
}

// Arena-allocated typed `@supports` condition node.
Supports_Query :: struct {
	span:          sp.Span,
	kind:          Supports_Query_Kind,
	at_rule_kind:  css_syntax.At_Rule_Kind,
	_pad:          [6]u8,
	inner:         ^Supports_Query,
	operands:      []^Supports_Query,
	property:      string,
	property_span: sp.Span,
	value_values:  []css_ast.Component_Value,
	selector:      ^css_ast.Complex_Selector,
	feature_name:  string,
	feature_span:  sp.Span,
}

// Caller-supplied static feature-support oracle for `evaluate_supports`.
// Any nil callback evaluates that feature kind to false.
Supports_Evaluator :: struct {
	user_data:     rawptr,
	declaration:   proc(user_data: rawptr, property: string, values: []css_ast.Component_Value) -> bool,
	selector:      proc(user_data: rawptr, sel: ^css_ast.Complex_Selector) -> bool,
	font_tech:     proc(user_data: rawptr, tech: string) -> bool,
	font_format:   proc(user_data: rawptr, format: string) -> bool,
	at_rule:       proc(user_data: rawptr, name: string, kind: css_syntax.At_Rule_Kind) -> bool,
	named_feature: proc(user_data: rawptr, name: string) -> bool,
}

// Analyze a parsed `^css_ast.Supports_Rule` into a typed `^Supports_Query` tree.
@(require_results)
parse_supports_rule :: proc(
	a: ^arena.Arena,
	rule: ^css_ast.Supports_Rule,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
) -> (
	^Supports_Query,
	bool,
) {
	if rule == nil || rule.condition == nil {
		span := rule.prelude_span if rule != nil else sp.SPAN_NONE
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_SUPPORTS_CONDITION, span, "missing_supports_condition")
		return nil, false
	}
	return parse_supports_condition(a, rule.condition, sf, bag)
}

// Analyze a `css_ast.Supports_Condition` AST tree into a typed `^Supports_Query` tree.
@(require_results)
parse_supports_condition :: proc(
	a: ^arena.Arena,
	cond: css_ast.Supports_Condition,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
) -> (
	^Supports_Query,
	bool,
) {
	if a == nil || cond == nil {
		return nil, false
	}
	return _lower_supports_condition(a, cond, sf, bag, depth = 0)
}

// Statically evaluate a `Supports_Query` tree using caller-supplied feature-support callbacks.
// Follows CSS Conditional Rules L3/4/5 boolean semantics (`General_Enclosed` always returns false).
@(require_results)
evaluate_supports :: proc(q: ^Supports_Query, eval: Supports_Evaluator) -> bool {
	return _evaluate_supports_inner(q, eval, 0)
}

@(private = "file", require_results)
_evaluate_supports_inner :: proc(q: ^Supports_Query, eval: Supports_Evaluator, depth: u32) -> bool {
	if q == nil || depth >= MAX_EVAL_DEPTH {
		return false
	}

	switch q.kind {
	case .Not:
		return !_evaluate_supports_inner(q.inner, eval, depth + 1)

	case .And:
		if len(q.operands) == 0 {
			return false
		}
		for op in q.operands {
			if !_evaluate_supports_inner(op, eval, depth + 1) {
				return false
			}
		}
		return true

	case .Or:
		for op in q.operands {
			if _evaluate_supports_inner(op, eval, depth + 1) {
				return true
			}
		}
		return false

	case .Declaration:
		if eval.declaration == nil {
			return false
		}
		return eval.declaration(eval.user_data, q.property, q.value_values)

	case .Selector:
		if eval.selector == nil || q.selector == nil {
			return false
		}
		return eval.selector(eval.user_data, q.selector)

	case .Font_Tech:
		if eval.font_tech == nil {
			return false
		}
		return eval.font_tech(eval.user_data, q.feature_name)

	case .Font_Format:
		if eval.font_format == nil {
			return false
		}
		return eval.font_format(eval.user_data, q.feature_name)

	case .At_Rule:
		if eval.at_rule == nil {
			return false
		}
		return eval.at_rule(eval.user_data, q.feature_name, q.at_rule_kind)

	case .Named_Feature:
		if eval.named_feature == nil {
			return false
		}
		return eval.named_feature(eval.user_data, q.feature_name)

	case .General_Enclosed:
		return false
	}

	return false
}

// --- Internal lowering from css_ast.Supports_Condition ---

@(private = "file", require_results)
_lower_supports_condition :: proc(
	a: ^arena.Arena,
	cond: css_ast.Supports_Condition,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	depth: u32,
) -> (
	^Supports_Query,
	bool,
) {
	if depth >= MAX_EVAL_DEPTH {
		return nil, false
	}

	switch c in cond {
	case ^css_ast.Supports_Not:
		inner, ok := _lower_supports_condition(a, c.inner, sf, bag, depth + 1)
		if !ok {
			return nil, false
		}
		node, err := arena.alloc_clone(a, Supports_Query{
			span  = c.span,
			kind  = .Not,
			inner = inner,
		})
		if err != nil {
			return nil, false
		}
		return node, true

	case ^css_ast.Supports_Binary:
		op_kind := Supports_Query_Kind.And if c.op == .And else Supports_Query_Kind.Or
		count, count_ok := _count_supports_chain(c, c.op, depth)
		if !count_ok || count <= 0 {
			return nil, false
		}
		ops, err := arena.alloc_slice(a, ^Supports_Query, count)
		if err != nil {
			return nil, false
		}
		end_idx := count
		if !_flatten_supports_chain(a, c, c.op, ops, &end_idx, sf, bag, depth + 1) {
			return nil, false
		}
		node, n_err := arena.alloc_clone(a, Supports_Query{
			span     = c.span,
			kind     = op_kind,
			operands = ops[end_idx:],
		})
		if n_err != nil {
			return nil, false
		}
		return node, true

	case ^css_ast.Supports_Decl:
		if c.decl == nil {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_SUPPORTS_CONDITION, c.span, "empty_supports_declaration")
			return nil, false
		}
		node, err := arena.alloc_clone(a, Supports_Query{
			span          = c.span,
			kind          = .Declaration,
			property      = c.decl.name,
			property_span = c.decl.name_span,
			value_values  = c.decl.values,
		})
		if err != nil {
			return nil, false
		}
		return node, true

	case ^css_ast.Supports_Feature_Test:
		return _lower_supports_feature_test(a, c, sf, bag)
	}

	return nil, false
}

@(private = "file", require_results)
_count_supports_chain :: proc "contextless" (
	c: css_ast.Supports_Condition,
	op: css_ast.Logical_Op,
	depth: u32 = 0,
) -> (
	int,
	bool,
) {
	if depth >= MAX_EVAL_DEPTH {
		return 0, false
	}
	count := 0
	cur := c
	for {
		bin, is_bin := cur.(^css_ast.Supports_Binary)
		if !is_bin || bin == nil || bin.op != op {
			count += 1
			return count, true
		}
		if rbin, r_is_bin := bin.right.(^css_ast.Supports_Binary); r_is_bin && rbin != nil && rbin.op == op {
			rc, ok := _count_supports_chain(bin.right, op, depth + 1)
			if !ok {
				return 0, false
			}
			count += rc
		} else {
			count += 1
		}
		cur = bin.left
	}
}

@(private = "file", require_results)
_flatten_supports_chain :: proc(
	a: ^arena.Arena,
	c: css_ast.Supports_Condition,
	op: css_ast.Logical_Op,
	out: []^Supports_Query,
	end_idx: ^int,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	depth: u32,
) -> bool {
	if depth >= MAX_EVAL_DEPTH {
		return false
	}
	cur := c
	for {
		bin, is_bin := cur.(^css_ast.Supports_Binary)
		if !is_bin || bin == nil || bin.op != op {
			node, ok := _lower_supports_condition(a, cur, sf, bag, depth)
			if !ok || end_idx^ <= 0 {
				return false
			}
			end_idx^ -= 1
			out[end_idx^] = node
			return true
		}
		if rbin, r_is_bin := bin.right.(^css_ast.Supports_Binary); r_is_bin && rbin != nil && rbin.op == op {
			if !_flatten_supports_chain(a, bin.right, op, out, end_idx, sf, bag, depth + 1) {
				return false
			}
		} else {
			node, ok := _lower_supports_condition(a, bin.right, sf, bag, depth)
			if !ok || end_idx^ <= 0 {
				return false
			}
			end_idx^ -= 1
			out[end_idx^] = node
		}
		cur = bin.left
	}
}

@(private = "file", require_results)
_lower_supports_feature_test :: proc(
	a: ^arena.Arena,
	ft: ^css_ast.Supports_Feature_Test,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
) -> (
	^Supports_Query,
	bool,
) {
	switch ft.kind {
	case .Selector:
		if ft.selector == nil {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_SUPPORTS_CONDITION, ft.span, "invalid_supports_selector", expected = "selector(<complex-selector>)")
			return nil, false
		}
		node, err := arena.alloc_clone(a, Supports_Query{
			span         = ft.span,
			kind         = .Selector,
			selector     = ft.selector,
			value_values = ft.values,
			feature_name = ft.name,
			feature_span = ft.name_span,
		})
		if err != nil {
			return nil, false
		}
		return node, true

	case .Font_Tech:
		if len(ft.values) != 1 || ft.values[0].kind != .Ident {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_SUPPORTS_CONDITION, ft.span, "invalid_supports_font_tech", expected = "font-tech(<font-tech>)")
			return nil, false
		}
		tech := _cv_ident_text(ft.values[0], sf)
		node, err := arena.alloc_clone(a, Supports_Query{
			span         = ft.span,
			kind         = .Font_Tech,
			feature_name = tech,
			feature_span = ft.values[0].span,
			value_values = ft.values,
		})
		if err != nil {
			return nil, false
		}
		return node, true

	case .Font_Format:
		if len(ft.values) != 1 || (ft.values[0].kind != .Ident && ft.values[0].kind != .String) {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_SUPPORTS_CONDITION, ft.span, "invalid_supports_font_format", expected = "font-format(<ident> | <string>)")
			return nil, false
		}
		fmt_name := _cv_ident_text(ft.values[0], sf) if ft.values[0].kind == .Ident else _cv_string_text(ft.values[0], sf)
		node, err := arena.alloc_clone(a, Supports_Query{
			span         = ft.span,
			kind         = .Font_Format,
			feature_name = fmt_name,
			feature_span = ft.values[0].span,
			value_values = ft.values,
		})
		if err != nil {
			return nil, false
		}
		return node, true

	case .At_Rule:
		// 2026 `at-rule(@starting-style)` (and optional descriptor tail `at-rule(@counter-style; system: cyclic)`).
		if len(ft.values) == 0 || ft.values[0].kind != .At_Keyword {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_SUPPORTS_CONDITION, ft.span, "invalid_supports_at_rule", expected = "at-rule(@<at-rule-name>)")
			return nil, false
		}
		at_name := _cv_at_keyword_text(ft.values[0], sf)
		at_kind := css_syntax.lookup_at_rule(at_name)
		node, err := arena.alloc_clone(a, Supports_Query{
			span         = ft.span,
			kind         = .At_Rule,
			at_rule_kind = at_kind,
			feature_name = at_name,
			feature_span = ft.values[0].span,
			value_values = ft.values,
		})
		if err != nil {
			return nil, false
		}
		return node, true

	case .Named_Feature:
		// 2026 `named-feature(anchor-position-follows-transforms)`.
		if len(ft.values) != 1 || ft.values[0].kind != .Ident {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_SUPPORTS_CONDITION, ft.span, "invalid_supports_named_feature", expected = "named-feature(<ident>)")
			return nil, false
		}
		feat := _cv_ident_text(ft.values[0], sf)
		node, err := arena.alloc_clone(a, Supports_Query{
			span         = ft.span,
			kind         = .Named_Feature,
			feature_name = feat,
			feature_span = ft.values[0].span,
			value_values = ft.values,
		})
		if err != nil {
			return nil, false
		}
		return node, true

	case .General_Enclosed:
		node, err := arena.alloc_clone(a, Supports_Query{
			span         = ft.span,
			kind         = .General_Enclosed,
			feature_name = ft.name,
			feature_span = ft.name_span,
			value_values = ft.values,
		})
		if err != nil {
			return nil, false
		}
		return node, true
	}

	return nil, false
}
