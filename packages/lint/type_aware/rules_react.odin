#+vet explicit-allocators
package lint_type_aware

import "core:math"
import "core:strings"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import checker "mimir_check:checker"
import ct "mimir_check:types"

// =============================================================================
// Rule: react/no-leaked-conditional-rendering (X14811)
// =============================================================================
//
// In React JSX children (`<div>{count && <Badge />}</div>` or `<>{items.length && <List />}</>`),
// JS `&&` short-circuits to its falsy LHS (`0`, `-0`, `NaN`, or `0n`), which React renders
// literally as `"0"` or `"NaN"` into the DOM.
//
// Precision & zero-overhead invariants:
// - Activated ONLY when `react/no-leaked-conditional-rendering` is enabled AND the file's
//   `present_kinds` contains `.Jsx_Element` or `.Jsx_Fragment` (zero cost on non-JSX files).
// - Inspects ONLY direct `.Expression_Container` children of `Jsx_Element` and `Jsx_Fragment`
//   (NEVER JSX attributes like `<button disabled={count && ready} />`).
// - Triggers ONLY when the resolved LHS type can evaluate to numeric `0`, `-0`, `NaN`, or `0n`
//   (never on `boolean`, `string`, objects/arrays/functions/symbols, `null`/`undefined`/`void`,
//   non-zero numeric/bigint literals, or `any`/`unknown`/unresolved/error types).

@(private = "file")
MAX_REACT_TYPE_WALK_DEPTH :: 12

@(private = "file")
MAX_REACT_EXPR_WALK_DEPTH :: 256

@(private = "package")
_check_react_leaked_cond_children :: proc(ctx: ^_Lint_Ctx, children: []ast.Jsx_Child) {
	for &child in children {
		if child.kind != .Expression_Container || child.payload.expr == nil {
			continue
		}
		_check_react_leaked_cond_expr(ctx, child.payload.expr, is_lhs_of_and = false)
	}
}

// Unwrap outer parentheses and, when `unwrap_ts_wrappers` is true (descending into a JSX child
// container expression rather than evaluating the LHS operand of `&&`), also unwrap TS type
// assertion / satisfies / non-null wrappers such as `{(count && <Badge />) as any}` or
// `{(count && <Badge />)!}`.
@(private = "file", require_results)
_unwrap_react_cond_expr :: proc "contextless" (e: ast.Expr, unwrap_ts_wrappers: bool) -> ast.Expr {
	cur := e
	for cur != nil {
		#partial switch n in cur {
		case ^ast.Paren_Expr:
			if n == nil {
				return nil
			}
			cur = n.expression
		case ^ast.Ts_As_Expr:
			if !unwrap_ts_wrappers || n == nil {
				return cur
			}
			cur = n.expression
		case ^ast.Ts_Satisfies_Expr:
			if !unwrap_ts_wrappers || n == nil {
				return cur
			}
			cur = n.expression
		case ^ast.Ts_Non_Null_Expr:
			if !unwrap_ts_wrappers || n == nil {
				return cur
			}
			cur = n.expression
		case ^ast.Ts_Type_Assertion:
			if !unwrap_ts_wrappers || n == nil {
				return cur
			}
			cur = n.expression
		case:
			return cur
		}
	}
	return nil
}

@(private = "file")
_check_react_leaked_cond_expr :: proc(
	ctx: ^_Lint_Ctx,
	raw_expr: ast.Expr,
	is_lhs_of_and: bool,
	depth: int = 0,
) {
	if raw_expr == nil || depth >= MAX_REACT_EXPR_WALK_DEPTH {
		return
	}

	cur_raw := raw_expr
	cur_is_lhs := is_lhs_of_and

	// Peel left-leaning logical chains (`&&`, `??`) and tail branches (`||`, ternary alternate)
	// iteratively so arbitrarily deep chains (e.g., 30k+ `a && a && ... && <span />`) execute
	// in O(1) C stack space without risking stack overflow.
	for cur_raw != nil {
		inner := _unwrap_react_cond_expr(cur_raw, unwrap_ts_wrappers = !cur_is_lhs)
		if inner == nil {
			return
		}

		#partial switch e in inner {
		case ^ast.Logical_Expr:
			if e == nil {
				return
			}
			if e.op == .And {
				// In a chain `a && b && <JSX />`, every operand before the final RHS
				// short-circuits directly into the JSX child container if falsy.
				// Recurse on `e.right` (depth-bounded) and iterate down the left spine.
				_check_react_leaked_cond_expr(ctx, e.right, is_lhs_of_and = cur_is_lhs, depth = depth + 1)
				cur_raw = e.left
				cur_is_lhs = true
				continue
			}
			if !cur_is_lhs && e.op == .Or {
				// In `{fallback || (count && <Badge />)}`, a falsy numeric LHS falls through to RHS,
				// so only the right branch can short-circuit to a falsy numeric value via `&&`.
				cur_raw = e.right
				continue
			}
			if !cur_is_lhs && e.op == .Coalesce {
				// In `{(count && <Badge />) ?? <Fallback />}` or `{val ?? (count && <Badge />)}`,
				// `0 ?? <Fallback />` evaluates to `0` (not nullish!) and leaks `"0"` into the DOM,
				// so BOTH left and right branches must be checked.
				_check_react_leaked_cond_expr(ctx, e.right, is_lhs_of_and = false, depth = depth + 1)
				cur_raw = e.left
				continue
			}

		case ^ast.Conditional_Expr:
			if !cur_is_lhs && e != nil {
				// In `{show ? (count && <Badge />) : null}`, both branches flow directly into JSX.
				_check_react_leaked_cond_expr(ctx, e.consequent, is_lhs_of_and = false, depth = depth + 1)
				cur_raw = e.alternate
				continue
			}
		}

		if !cur_is_lhs {
			return
		}

		tid := query_expr_type(ctx.chk, ctx.file_id, inner)
		if !_type_can_leak_numeric(&ctx.chk.store, ctx.chk, tid) {
			return
		}

		_emit_react_leaked_cond_diag(ctx, cur_raw, inner)
		return
	}
}

// Return true iff `tid` can evaluate at runtime to `0`, `-0`, `NaN`, or `0n`.
// Unwraps substitution/mapped/conditional/indexed-access wrappers, unions, intersections,
// and type parameter constraints. Returns false for `any`/`unknown`/`error`/unresolved types,
// `boolean`, `string`, objects, functions, symbols, nullish types, and non-zero literals.
@(private = "file", require_results)
_type_can_leak_numeric :: proc(
	ta: ^ct.Type_Store,
	c: ^checker.Checker,
	tid: ct.Type_Id,
	depth: int = 0,
) -> bool {
	if ta == nil || c == nil || depth >= MAX_REACT_TYPE_WALK_DEPTH || is_any_or_unknown_or_error(ta, tid) {
		return false
	}
	cur := unwrap_query_type(c, tid)
	if is_any_or_unknown_or_error(ta, cur) {
		return false
	}
	h := ct.store_header(ta, cur)
	if h == nil {
		return false
	}

	#partial switch h.kind {
	case .Intrinsic:
		return (h.flags & ct.Type_Flags{.Number, .BigInt, .Enum}) != {}

	case .Literal:
		lit := ct.store_literal(ta, cur)
		if lit == nil {
			return false
		}
		#partial switch lit.kind {
		case .Number:
			return lit.num_val == 0 || math.is_nan(lit.num_val)
		case .BigInt:
			return _is_zero_bigint_text(lit.raw_text)
		}
		return false

	case .Union:
		u := ct.store_union(ta, cur)
		if u == nil {
			return false
		}
		for m in u.types {
			if _type_can_leak_numeric(ta, c, m, depth + 1) {
				return true
			}
		}
		return false

	case .Intersection:
		inter := ct.store_intersection(ta, cur)
		if inter == nil || len(inter.types) == 0 {
			return false
		}
		has_leaking := false
		for m in inter.types {
			mc := unwrap_query_type(c, m)
			if is_any_or_unknown_or_error(ta, mc) {
				continue
			}
			mh := ct.store_header(ta, mc)
			if mh == nil {
				continue
			}
			// If any constituent excludes numeric 0/NaN/0n (e.g., `number & 1` or impossible
			// primitive intersections like `number & string`), the intersection cannot leak 0.
			if mh.kind == .Literal {
				if !_type_can_leak_numeric(ta, c, mc, depth + 1) {
					return false
				}
				has_leaking = true
				continue
			}
			if mh.kind == .Intrinsic {
				if (mh.flags & ct.Type_Flags{.String, .Boolean, .Null, .Undefined, .Void, .Never, .ES_Symbol}) != {} {
					return false
				}
			}
			if _type_can_leak_numeric(ta, c, mc, depth + 1) {
				has_leaking = true
			}
		}
		return has_leaking

	case .Type_Parameter:
		con := checker.get_type_param_constraint(c, cur)
		if con != ct.TYPE_NONE && con != cur {
			return _type_can_leak_numeric(ta, c, con, depth + 1)
		}
		return false
	}

	return false
}

// Return true iff a BigInt literal's raw text represents zero (`0`, `-0`, `0n`, `0x0`, `0_0`, etc.).
@(private = "file", require_results)
_is_zero_bigint_text :: proc "contextless" (raw: string) -> bool {
	s := raw
	if len(s) == 0 {
		return false
	}
	if s[0] == '-' || s[0] == '+' {
		s = s[1:]
	}
	if len(s) > 0 && (s[len(s) - 1] == 'n' || s[len(s) - 1] == 'N') {
		s = s[:len(s) - 1]
	}
	if len(s) >= 2 && s[0] == '0' && (s[1] == 'x' || s[1] == 'X' || s[1] == 'b' || s[1] == 'B' || s[1] == 'o' || s[1] == 'O') {
		s = s[2:]
	}
	if len(s) == 0 {
		return false
	}
	has_digit := false
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch == '_' {
			continue
		}
		if ch != '0' {
			return false
		}
		has_digit = true
	}
	return has_digit
}

@(private = "file")
@(cold)
_emit_react_leaked_cond_diag :: proc(ctx: ^_Lint_Ctx, raw_lhs: ast.Expr, inner_lhs: ast.Expr) {
	raw_span := ast.expr_span(raw_lhs)
	inner_span := ast.expr_span(inner_lhs)

	has_fix :=
		ctx.sf != nil &&
		sp.is_valid(raw_span) &&
		raw_span.start < raw_span.end &&
		int(raw_span.end) <= len(ctx.sf.text)

	fix_b: strings.Builder
	fix_edit: diag.Fix_Edit
	if has_fix {
		arg_src := ctx.sf.text[raw_span.start:raw_span.end]
		// Strip redundant outer parentheses for cleaner `Boolean(a + b)` unless the inner
		// expression is a comma sequence `(a, b)` or comments sit between parens and inner.
		_, is_seq := inner_lhs.(^ast.Sequence_Expr)
		if !is_seq &&
			sp.is_valid(inner_span) &&
			raw_span.start < inner_span.start &&
			inner_span.end < raw_span.end &&
			!_has_comment_in_range(ctx.sf.text, raw_span.start, inner_span.start) &&
			!_has_comment_in_range(ctx.sf.text, inner_span.end, raw_span.end) {
			arg_src = ctx.sf.text[inner_span.start:inner_span.end]
		}

		strings.builder_init(&fix_b, 0, len(arg_src) + 9, ctx.work_alloc)
		strings.write_string(&fix_b, "Boolean(")
		strings.write_string(&fix_b, arg_src)
		strings.write_byte(&fix_b, ')')
		fix_edit = diag.Fix_Edit{
			span        = raw_span,
			replacement = strings.to_string(fix_b),
		}
	}
	defer strings.builder_destroy(&fix_b)

	_emit_rule_diag(
		ctx,
		.React_No_Leaked_Conditional_Rendering,
		raw_span,
		"boolean condition in JSX && rendering",
		"numeric/bigint condition that may leak 0 or NaN into DOM",
		"coerce condition with Boolean(...) or an explicit comparison (e.g., > 0)",
		has_fix = has_fix,
		fix_edit = fix_edit,
		fix_safety = .Suggestion,
	)
}
