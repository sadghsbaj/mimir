#+vet explicit-allocators
package css_values

import "core:math"
import "core:mem"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

// Binary arithmetic operator in CSS math expressions.
Math_Op :: enum u8 {
	Add = 0,
	Sub,
	Mul,
	Div,
}

// Recognized CSS Values Level 4 & 5 math functions.
Math_Func_Kind :: enum u8 {
	Calc = 0,
	Min,
	Max,
	Clamp,
	Round,
	Mod,
	Rem,
	Abs,
	Sign,
	Sin,
	Cos,
	Tan,
	Asin,
	Acos,
	Atan,
	Atan2,
	Pow,
	Sqrt,
	Hypot,
	Log,
	Exp,
	Calc_Size,
	Progress,
}

// Rounding strategy keyword for `round(<strategy>, a, b)`.
Round_Strategy :: enum u8 {
	Nearest = 0,
	Up,
	Down,
	To_Zero,
}

// CSS Values L4 mathematical constants (`e`, `pi`, `infinity`, `-infinity`, `NaN`).
Math_Constant :: enum u8 {
	None = 0,
	E,
	Pi,
	Infinity,
	Neg_Infinity,
	Nan,
}

// Discriminant for arena-allocated `Math_Expr` DAG nodes.
Math_Expr_Kind :: enum u8 {
	Number = 0,
	Dimension,
	Percentage,
	Constant,
	Size_Keyword, // Contextual `size` keyword inside `calc-size(basis, expr)`
	Var_Ref,      // `var(--...)` / dynamic runtime function term
	Neg,          // Unary negation
	Binary,       // `left op right`
	Func,         // Nested or top-level math function call
	Calc_Size,    // `calc-size(<basis>, <expr>?)`
}

// Arena-allocated CSS math expression node.
Math_Expr :: struct {
	span:           sp.Span,
	kind:           Math_Expr_Kind,
	op:             Math_Op,
	func_kind:      Math_Func_Kind,
	round_strategy: Round_Strategy,
	constant:       Math_Constant,
	unit:           css_syntax.Unit_Kind,
	_pad:           [2]u8,
	value:          f64,
	ident:          string,
	left:           ^Math_Expr,
	right:          ^Math_Expr,
	args:           []^Math_Expr,
}

// Result category of `simplify_math_expr`.
Simplified_Value_Kind :: enum u8 {
	Number = 0,
	Dimension,
	Percentage,
}

// Constant-folded result of a CSS math expression.
Simplified_Value :: struct {
	value: f64,
	kind:  Simplified_Value_Kind,
	unit:  css_syntax.Unit_Kind,
	_pad:  [6]u8,
}

@(private = "file")
Math_Func_Entry :: struct {
	name: string,
	kind: Math_Func_Kind,
}

// Sorted strictly ascending by lowercase ASCII name.
@(rodata)
MATH_FUNC_TABLE := [?]Math_Func_Entry{
	{"abs", .Abs},
	{"acos", .Acos},
	{"asin", .Asin},
	{"atan", .Atan},
	{"atan2", .Atan2},
	{"calc", .Calc},
	{"calc-size", .Calc_Size},
	{"clamp", .Clamp},
	{"cos", .Cos},
	{"exp", .Exp},
	{"hypot", .Hypot},
	{"log", .Log},
	{"max", .Max},
	{"min", .Min},
	{"mod", .Mod},
	{"pow", .Pow},
	{"progress", .Progress},
	{"rem", .Rem},
	{"round", .Round},
	{"sign", .Sign},
	{"sin", .Sin},
	{"sqrt", .Sqrt},
	{"tan", .Tan},
}

// Look up a CSS math function kind by name (ASCII case-insensitive).
@(require_results)
lookup_math_func :: proc "contextless" (name: string) -> (Math_Func_Kind, bool) {
	if len(name) < 3 || len(name) > 9 {
		return .Calc, false
	}
	lo := 0
	hi := len(MATH_FUNC_TABLE)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		cmp := _ascii_icmp_lower_key(name, MATH_FUNC_TABLE[mid].name)
		if cmp == 0 {
			return MATH_FUNC_TABLE[mid].kind, true
		}
		if cmp < 0 {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return .Calc, false
}

// Parse a CSS Values L4/5 math function Component_Value (`calc(...)`, `min(...)`, `calc-size(...)`, etc.)
// into an arena-allocated `Math_Expr` tree.
@(require_results)
parse_math_expr :: proc(
	a: ^arena.Arena,
	cv: css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
) -> (
	^Math_Expr,
	bool,
) {
	if a == nil {
		return nil, false
	}
	return _parse_math_expr_alloc(arena.allocator(a), cv, sf, bag)
}

@(private, require_results)
_parse_math_expr_alloc :: proc(
	alloc: mem.Allocator,
	cv: css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
) -> (
	^Math_Expr,
	bool,
) {
	if alloc.procedure == nil {
		return nil, false
	}
	if cv.kind != .Function || cv.payload.func == nil {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CALC, cv.span, "expected_math_function", expected = "<math-function>")
		return nil, false
	}
	return _parse_math_function(alloc, cv.payload.func, sf, bag, allow_size_kw = false, depth = 0)
}

// Constant-fold a `Math_Expr` tree into a `Simplified_Value`.
// Supports pure numeric folding, same-unit & convertible-unit arithmetic, 2025/2026 typed dimension
// cancellation (`100px / 10px -> 10`), trig, exp, abs, sign, min, max, clamp, round, mod, rem, progress.
@(require_results)
simplify_math_expr :: proc "contextless" (expr: ^Math_Expr) -> (Simplified_Value, bool) {
	return _simplify_inner(expr, has_size_val = false, size_val = {}, depth = 0)
}

// --- Internal math parser ---

@(private = "file")
Math_Cursor :: struct {
	vals:          []css_ast.Component_Value,
	pos:           int,
	alloc:         mem.Allocator,
	sf:            ^source.Source_File,
	bag:           ^diag.Diag_Bag,
	allow_size_kw: bool,
	depth:         u32,
}

@(private = "file", require_results)
_parse_math_function :: proc(
	alloc: mem.Allocator,
	fn: ^css_ast.Function_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	allow_size_kw: bool,
	depth: u32,
) -> (
	^Math_Expr,
	bool,
) {
	if depth >= MAX_VALUE_DEPTH {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CALC, fn.span, "calc_depth_limit")
		return nil, false
	}

	fk, is_math := lookup_math_func(fn.name)
	if !is_math {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CALC, fn.span, "unknown_math_function", expected = "<math-function>", found = fn.name)
		return nil, false
	}

	if fk == .Calc_Size {
		return _parse_calc_size(alloc, fn, sf, bag, depth + 1)
	}

	if fk == .Calc {
		inner, ok := _parse_calc_sum_slice(alloc, fn.args, sf, bag, allow_size_kw, depth + 1)
		if !ok {
			return nil, false
		}
		args_slice, err := make([]^Math_Expr, 1, alloc)
		if err != nil {
			return nil, false
		}
		args_slice[0] = inner
		node, node_err := new_clone(Math_Expr{
			span      = fn.span,
			kind      = .Func,
			func_kind = .Calc,
			args      = args_slice,
		}, alloc)
		if node_err != nil {
			return nil, false
		}
		return node, true
	}

	if fk == .Round {
		return _parse_round_func(alloc, fn, sf, bag, allow_size_kw, depth + 1)
	}

	// Split comma-separated argument slices.
	arg_count := _count_top_level_args(fn.args)
	if !_check_math_arity(fk, arg_count) {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CALC, fn.span, "invalid_math_func_arity", found = fn.name)
		return nil, false
	}

	parsed_args, err := make([]^Math_Expr, arg_count, alloc)
	if err != nil {
		return nil, false
	}

	idx := 0
	seg_start := 0
	for i := 0; i <= len(fn.args); i += 1 {
		if i < len(fn.args) && !_cv_is_comma(fn.args[i]) {
			continue
		}
		seg := fn.args[seg_start:i]
		seg_start = i + 1

		// `clamp(none, val, max)` / `clamp(min, val, none)` allows `none` for min/max bounds.
		if fk == .Clamp && (idx == 0 || idx == 2) && len(seg) == 1 && seg[0].kind == .Ident && css_syntax.ascii_ieq(_cv_ident_text(seg[0], sf), "none") {
			c_val := Math_Constant.Neg_Infinity if idx == 0 else Math_Constant.Infinity
			n_node, n_err := new_clone(Math_Expr{
				span     = seg[0].span,
				kind     = .Constant,
				constant = c_val,
			}, alloc)
			if n_err != nil {
				return nil, false
			}
			parsed_args[idx] = n_node
		} else {
			arg_expr, ok := _parse_calc_sum_slice(alloc, seg, sf, bag, allow_size_kw, depth + 1)
			if !ok {
				return nil, false
			}
			parsed_args[idx] = arg_expr
		}
		idx += 1
	}

	node, node_err := new_clone(Math_Expr{
		span      = fn.span,
		kind      = .Func,
		func_kind = fk,
		args      = parsed_args,
	}, alloc)
	if node_err != nil {
		return nil, false
	}
	return node, true
}

@(private = "file", require_results)
_parse_round_func :: proc(
	alloc: mem.Allocator,
	fn: ^css_ast.Function_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	allow_size_kw: bool,
	depth: u32,
) -> (
	^Math_Expr,
	bool,
) {
	arg_count := _count_top_level_args(fn.args)
	if arg_count < 1 || arg_count > 3 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CALC, fn.span, "invalid_round_arity", expected = "round([strategy,] value [, step])")
		return nil, false
	}

	// Extract up to 3 comma-separated slices on stack.
	segs: [3][]css_ast.Component_Value
	idx := 0
	seg_start := 0
	for i := 0; i <= len(fn.args); i += 1 {
		if i < len(fn.args) && !_cv_is_comma(fn.args[i]) {
			continue
		}
		segs[idx] = fn.args[seg_start:i]
		idx += 1
		seg_start = i + 1
	}

	strategy := Round_Strategy.Nearest
	val_start := 0
	if len(segs[0]) == 1 && segs[0][0].kind == .Ident {
		kw := _cv_ident_text(segs[0][0], sf)
		if css_syntax.ascii_ieq(kw, "nearest") {
			strategy = .Nearest
			val_start = 1
		} else if css_syntax.ascii_ieq(kw, "up") {
			strategy = .Up
			val_start = 1
		} else if css_syntax.ascii_ieq(kw, "down") {
			strategy = .Down
			val_start = 1
		} else if css_syntax.ascii_ieq(kw, "to-zero") {
			strategy = .To_Zero
			val_start = 1
		}
	}

	expr_count := arg_count - val_start
	if expr_count < 1 || expr_count > 2 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CALC, fn.span, "invalid_round_args", expected = "round([strategy,] value [, step])")
		return nil, false
	}

	parsed_args, err := make([]^Math_Expr, expr_count, alloc)
	if err != nil {
		return nil, false
	}
	for j in 0 ..< expr_count {
		e, ok := _parse_calc_sum_slice(alloc, segs[val_start + j], sf, bag, allow_size_kw, depth + 1)
		if !ok {
			return nil, false
		}
		parsed_args[j] = e
	}

	node, node_err := new_clone(Math_Expr{
		span           = fn.span,
		kind           = .Func,
		func_kind      = .Round,
		round_strategy = strategy,
		args           = parsed_args,
	}, alloc)
	if node_err != nil {
		return nil, false
	}
	return node, true
}

// Parse `calc-size(<calc-size-basis> [, <calc-sum>])` where `<calc-sum>` enables contextual `size` keyword.
@(private = "file", require_results)
_parse_calc_size :: proc(
	alloc: mem.Allocator,
	fn: ^css_ast.Function_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	depth: u32,
) -> (
	^Math_Expr,
	bool,
) {
	arg_count := _count_top_level_args(fn.args)
	if arg_count < 1 || arg_count > 2 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CALC, fn.span, "invalid_calc_size_arity", expected = "calc-size(<basis>, <calc-sum>)")
		return nil, false
	}

	segs: [2][]css_ast.Component_Value
	idx := 0
	seg_start := 0
	for i := 0; i <= len(fn.args); i += 1 {
		if i < len(fn.args) && !_cv_is_comma(fn.args[i]) {
			continue
		}
		segs[idx] = fn.args[seg_start:i]
		idx += 1
		seg_start = i + 1
	}

	basis_seg := segs[0]
	if len(basis_seg) == 0 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CALC, fn.span, "empty_calc_size_basis", expected = "<calc-size-basis>")
		return nil, false
	}

	basis_ident := ""
	basis_expr: ^Math_Expr

	if len(basis_seg) == 1 && basis_seg[0].kind == .Ident {
		kw := _cv_ident_text(basis_seg[0], sf)
		if _is_calc_size_basis_keyword(kw) {
			basis_ident = kw
		} else {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CALC, basis_seg[0].span, "invalid_calc_size_basis", expected = "auto | min-content | max-content | fit-content | stretch | contain | any", found = kw)
			return nil, false
		}
	} else {
		ok_b: bool
		basis_expr, ok_b = _parse_calc_sum_slice(alloc, basis_seg, sf, bag, allow_size_kw = false, depth = depth + 1)
		if !ok_b {
			return nil, false
		}
	}

	calc_expr: ^Math_Expr
	if arg_count == 2 {
		ok_c: bool
		calc_expr, ok_c = _parse_calc_sum_slice(alloc, segs[1], sf, bag, allow_size_kw = true, depth = depth + 1)
		if !ok_c {
			return nil, false
		}
	}

	node, err := new_clone(Math_Expr{
		span      = fn.span,
		kind      = .Calc_Size,
		func_kind = .Calc_Size,
		ident     = basis_ident,
		left      = basis_expr,
		right     = calc_expr,
	}, alloc)
	if err != nil {
		return nil, false
	}
	return node, true
}

@(private = "file", require_results)
_is_calc_size_basis_keyword :: proc "contextless" (kw: string) -> bool {
	return css_syntax.ascii_ieq(kw, "auto") ||
		css_syntax.ascii_ieq(kw, "min-content") ||
		css_syntax.ascii_ieq(kw, "max-content") ||
		css_syntax.ascii_ieq(kw, "fit-content") ||
		css_syntax.ascii_ieq(kw, "stretch") ||
		css_syntax.ascii_ieq(kw, "contain") ||
		css_syntax.ascii_ieq(kw, "any")
}

@(private = "file", require_results)
_count_top_level_args :: proc "contextless" (vals: []css_ast.Component_Value) -> int {
	if len(vals) == 0 {
		return 0
	}
	count := 1
	for cv in vals {
		if _cv_is_comma(cv) {
			count += 1
		}
	}
	return count
}

@(private = "file", require_results)
_check_math_arity :: proc "contextless" (fk: Math_Func_Kind, n: int) -> bool {
	switch fk {
	case .Calc:
		return n == 1
	case .Min, .Max, .Hypot:
		return n >= 1
	case .Clamp, .Progress:
		return n == 3
	case .Round:
		return n >= 1 && n <= 3
	case .Mod, .Rem, .Atan2, .Pow:
		return n == 2
	case .Log:
		return n == 1 || n == 2
	case .Abs, .Sign, .Sin, .Cos, .Tan, .Asin, .Acos, .Atan, .Sqrt, .Exp:
		return n == 1
	case .Calc_Size:
		return n == 1 || n == 2
	}
	return false
}

@(private = "file", require_results)
_parse_calc_sum_slice :: proc(
	alloc: mem.Allocator,
	vals: []css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	allow_size_kw: bool,
	depth: u32,
) -> (
	^Math_Expr,
	bool,
) {
	if len(vals) == 0 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CALC, sp.SPAN_NONE, "empty_calc_expr", expected = "<calc-sum>")
		return nil, false
	}
	if depth >= MAX_VALUE_DEPTH {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CALC, _values_span(vals), "calc_depth_limit")
		return nil, false
	}
	c := Math_Cursor{
		vals          = vals,
		pos           = 0,
		alloc         = alloc,
		sf            = sf,
		bag           = bag,
		allow_size_kw = allow_size_kw,
		depth         = depth,
	}
	expr, ok := _parse_sum(&c)
	if !ok {
		return nil, false
	}
	if c.pos != len(c.vals) {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CALC, c.vals[c.pos].span, "unexpected_calc_token", expected = "operator or ')'")
		return nil, false
	}
	return expr, true
}

@(private = "file", require_results)
_parse_sum :: proc(c: ^Math_Cursor) -> (^Math_Expr, bool) {
	lhs, ok := _parse_product(c)
	if !ok {
		return nil, false
	}

	for c.pos < len(c.vals) {
		tok := c.vals[c.pos]
		op: Math_Op
		if _cv_is_plus(tok) {
			op = .Add
		} else if _cv_is_minus(tok) {
			op = .Sub
		} else {
			break
		}

		// CSS Values L4 §10.2: binary `+` and `-` MUST be surrounded by whitespace.
		if !(.Preceding_Whitespace in tok.flags) {
			_emit_diag(c.bag, c.sf, css_syntax.DIAG_C_INVALID_CALC, tok.span, "missing_space_before_calc_op", expected = "whitespace before +/-")
			return nil, false
		}
		if c.pos + 1 >= len(c.vals) {
			_emit_diag(c.bag, c.sf, css_syntax.DIAG_C_INVALID_CALC, tok.span, "missing_calc_rhs", expected = "<calc-product>")
			return nil, false
		}
		if !(.Preceding_Whitespace in c.vals[c.pos + 1].flags) {
			_emit_diag(c.bag, c.sf, css_syntax.DIAG_C_INVALID_CALC, c.vals[c.pos + 1].span, "missing_space_after_calc_op", expected = "whitespace after +/-")
			return nil, false
		}

		c.pos += 1
		rhs, rhs_ok := _parse_product(c)
		if !rhs_ok {
			return nil, false
		}
		node, err := new_clone(Math_Expr{
			span  = sp.merge(lhs.span, rhs.span),
			kind  = .Binary,
			op    = op,
			left  = lhs,
			right = rhs,
		}, c.alloc)
		if err != nil {
			return nil, false
		}
		lhs = node
	}

	return lhs, true
}

@(private = "file", require_results)
_parse_product :: proc(c: ^Math_Cursor) -> (^Math_Expr, bool) {
	lhs, ok := _parse_value(c)
	if !ok {
		return nil, false
	}

	for c.pos < len(c.vals) {
		tok := c.vals[c.pos]
		op: Math_Op
		if _cv_is_star(tok) {
			op = .Mul
		} else if _cv_is_slash(tok) {
			op = .Div
		} else {
			break
		}
		c.pos += 1
		if c.pos >= len(c.vals) {
			_emit_diag(c.bag, c.sf, css_syntax.DIAG_C_INVALID_CALC, tok.span, "missing_calc_rhs", expected = "<calc-value>")
			return nil, false
		}
		rhs, rhs_ok := _parse_value(c)
		if !rhs_ok {
			return nil, false
		}
		node, err := new_clone(Math_Expr{
			span  = sp.merge(lhs.span, rhs.span),
			kind  = .Binary,
			op    = op,
			left  = lhs,
			right = rhs,
		}, c.alloc)
		if err != nil {
			return nil, false
		}
		lhs = node
	}

	return lhs, true
}

@(private = "file", require_results)
_parse_value :: proc(c: ^Math_Cursor) -> (^Math_Expr, bool) {
	if c.pos >= len(c.vals) {
		_emit_diag(c.bag, c.sf, css_syntax.DIAG_C_INVALID_CALC, sp.SPAN_NONE, "expected_calc_value", expected = "<calc-value>")
		return nil, false
	}

	// Iteratively fold any chain of unary `+` / `-` tokens to prevent stack overflow on pathological inputs.
	negate := false
	has_sign := false
	sign_start := sp.SPAN_NONE
	for c.pos < len(c.vals) && (_cv_is_minus(c.vals[c.pos]) || _cv_is_plus(c.vals[c.pos])) {
		if !has_sign {
			sign_start = c.vals[c.pos].span
			has_sign = true
		}
		if _cv_is_minus(c.vals[c.pos]) {
			negate = !negate
		}
		c.pos += 1
	}

	if c.pos >= len(c.vals) {
		_emit_diag(c.bag, c.sf, css_syntax.DIAG_C_INVALID_CALC, sign_start, "expected_calc_value", expected = "<calc-value>")
		return nil, false
	}

	inner, ok := _parse_primary_value(c)
	if !ok {
		return nil, false
	}
	if !negate {
		return inner, true
	}
	node, err := new_clone(Math_Expr{
		span = sp.merge(sign_start, inner.span),
		kind = .Neg,
		left = inner,
	}, c.alloc)
	if err != nil {
		return nil, false
	}
	return node, true
}

@(private = "file", require_results)
_parse_primary_value :: proc(c: ^Math_Cursor) -> (^Math_Expr, bool) {
	cv := c.vals[c.pos]

	#partial switch cv.kind {
	case .Number:
		c.pos += 1
		node, err := new_clone(Math_Expr{
			span  = cv.span,
			kind  = .Number,
			value = cv.payload.num,
		}, c.alloc)
		if err != nil {
			return nil, false
		}
		return node, true

	case .Percentage:
		c.pos += 1
		node, err := new_clone(Math_Expr{
			span  = cv.span,
			kind  = .Percentage,
			value = cv.payload.num,
		}, c.alloc)
		if err != nil {
			return nil, false
		}
		return node, true

	case .Dimension:
		c.pos += 1
		if cv.unit == .Unknown {
			_emit_diag(c.bag, c.sf, css_syntax.DIAG_C_INVALID_CALC, cv.span, "unknown_calc_unit", expected = "<dimension>")
			return nil, false
		}
		node, err := new_clone(Math_Expr{
			span  = cv.span,
			kind  = .Dimension,
			unit  = cv.unit,
			value = cv.payload.num,
		}, c.alloc)
		if err != nil {
			return nil, false
		}
		return node, true

	case .Ident:
		c.pos += 1
		ident := _cv_ident_text(cv, c.sf)
		if c.allow_size_kw && css_syntax.ascii_ieq(ident, "size") {
			node, err := new_clone(Math_Expr{
				span  = cv.span,
				kind  = .Size_Keyword,
				ident = ident,
			}, c.alloc)
			if err != nil {
				return nil, false
			}
			return node, true
		}
		if mc, ok_c := _lookup_math_constant(ident); ok_c {
			node, err := new_clone(Math_Expr{
				span     = cv.span,
				kind     = .Constant,
				constant = mc,
				ident    = ident,
			}, c.alloc)
			if err != nil {
				return nil, false
			}
			return node, true
		}
		_emit_diag(c.bag, c.sf, css_syntax.DIAG_C_INVALID_CALC, cv.span, "unknown_calc_keyword", expected = "<calc-value>", found = ident)
		return nil, false

	case .Simple_Block:
		c.pos += 1
		blk := cv.payload.block
		if blk == nil || blk.delim != .Paren {
			_emit_diag(c.bag, c.sf, css_syntax.DIAG_C_INVALID_CALC, cv.span, "expected_paren_block", expected = "( <calc-sum> )")
			return nil, false
		}
		return _parse_calc_sum_slice(c.alloc, blk.values, c.sf, c.bag, c.allow_size_kw, c.depth + 1)

	case .Function:
		c.pos += 1
		fn := cv.payload.func
		if fn == nil {
			_emit_diag(c.bag, c.sf, css_syntax.DIAG_C_INVALID_CALC, cv.span, "invalid_calc_function")
			return nil, false
		}
		if _, is_math := lookup_math_func(fn.name); is_math {
			return _parse_math_function(c.alloc, fn, c.sf, c.bag, c.allow_size_kw, c.depth + 1)
		}
		// Dynamic runtime functions allowed inside math expressions: var(), env(), sibling-index(), sibling-count(), anchor-size(), custom `--fn()`.
		if css_syntax.ascii_ieq(fn.name, "var") ||
			css_syntax.ascii_ieq(fn.name, "env") ||
			css_syntax.ascii_ieq(fn.name, "sibling-index") ||
			css_syntax.ascii_ieq(fn.name, "sibling-count") ||
			css_syntax.ascii_ieq(fn.name, "anchor-size") ||
			css_syntax.ascii_ieq(fn.name, "random") ||
			(.Is_Custom_Func in fn.flags) {
			node, err := new_clone(Math_Expr{
				span  = cv.span,
				kind  = .Var_Ref,
				ident = fn.name,
			}, c.alloc)
			if err != nil {
				return nil, false
			}
			return node, true
		}
		_emit_diag(c.bag, c.sf, css_syntax.DIAG_C_INVALID_CALC, cv.span, "unknown_calc_function", found = fn.name)
		return nil, false

	case .Attr_Function, .If_Function:
		c.pos += 1
		node, err := new_clone(Math_Expr{
			span  = cv.span,
			kind  = .Var_Ref,
			ident = "attr" if cv.kind == .Attr_Function else "if",
		}, c.alloc)
		if err != nil {
			return nil, false
		}
		return node, true
	}

	_emit_diag(c.bag, c.sf, css_syntax.DIAG_C_INVALID_CALC, cv.span, "invalid_calc_token", expected = "<calc-value>")
	return nil, false
}

@(private = "file", require_results)
_lookup_math_constant :: proc "contextless" (ident: string) -> (Math_Constant, bool) {
	if css_syntax.ascii_ieq(ident, "e") {
		return .E, true
	}
	if css_syntax.ascii_ieq(ident, "pi") {
		return .Pi, true
	}
	if css_syntax.ascii_ieq(ident, "infinity") {
		return .Infinity, true
	}
	if css_syntax.ascii_ieq(ident, "-infinity") {
		return .Neg_Infinity, true
	}
	if css_syntax.ascii_ieq(ident, "nan") {
		return .Nan, true
	}
	return .None, false
}

// --- Internal constant folder ---

@(private = "file", require_results)
_simplify_inner :: proc "contextless" (
	expr: ^Math_Expr,
	has_size_val: bool,
	size_val: Simplified_Value,
	depth: u32,
) -> (
	Simplified_Value,
	bool,
) {
	if expr == nil || depth >= MAX_VALUE_DEPTH {
		return {}, false
	}

	switch expr.kind {
	case .Number:
		return Simplified_Value{value = expr.value, kind = .Number}, true

	case .Percentage:
		return Simplified_Value{value = expr.value, kind = .Percentage}, true

	case .Dimension:
		return Simplified_Value{value = expr.value, kind = .Dimension, unit = expr.unit}, true

	case .Constant:
		switch expr.constant {
		case .E:
			return Simplified_Value{value = math.E, kind = .Number}, true
		case .Pi:
			return Simplified_Value{value = math.PI, kind = .Number}, true
		case .Infinity:
			return Simplified_Value{value = math.inf_f64(1), kind = .Number}, true
		case .Neg_Infinity:
			return Simplified_Value{value = math.inf_f64(-1), kind = .Number}, true
		case .Nan:
			return Simplified_Value{value = math.nan_f64(), kind = .Number}, true
		case .None:
			return {}, false
		}

	case .Size_Keyword:
		if has_size_val {
			return size_val, true
		}
		return {}, false

	case .Var_Ref:
		return {}, false

	case .Neg:
		v, ok := _simplify_inner(expr.left, has_size_val, size_val, depth + 1)
		if !ok {
			return {}, false
		}
		v.value = -v.value
		return v, true

	case .Binary:
		l, ok_l := _simplify_inner(expr.left, has_size_val, size_val, depth + 1)
		if !ok_l {
			return {}, false
		}
		r, ok_r := _simplify_inner(expr.right, has_size_val, size_val, depth + 1)
		if !ok_r {
			return {}, false
		}
		return _fold_binary(expr.op, l, r)

	case .Calc_Size:
		if expr.left == nil {
			// Intrinsic keyword basis (`auto`, `min-content`, etc.) is layout-dependent.
			return {}, false
		}
		basis, ok_b := _simplify_inner(expr.left, has_size_val, size_val, depth + 1)
		if !ok_b {
			return {}, false
		}
		if expr.right == nil {
			return basis, true
		}
		return _simplify_inner(expr.right, true, basis, depth + 1)

	case .Func:
		return _fold_func(expr, has_size_val, size_val, depth + 1)
	}

	return {}, false
}

// Align two Simplified_Values into a common unit when compatible (same kind & same or convertible unit).
@(private = "file", require_results)
_align_values :: proc "contextless" (
	a, b: Simplified_Value,
) -> (
	va, vb: f64,
	kind: Simplified_Value_Kind,
	unit: css_syntax.Unit_Kind,
	ok: bool,
) {
	if a.kind != b.kind {
		return 0, 0, .Number, .Unknown, false
	}
	if a.kind != .Dimension {
		return a.value, b.value, a.kind, .Unknown, true
	}
	if a.unit == b.unit {
		return a.value, b.value, .Dimension, a.unit, true
	}
	if css_syntax.unit_category(a.unit) != css_syntax.unit_category(b.unit) {
		return 0, 0, .Number, .Unknown, false
	}
	ca, ua, ok_a := _to_canonical_unit(a.value, a.unit)
	cb, ub, ok_b := _to_canonical_unit(b.value, b.unit)
	if ok_a && ok_b && ua == ub {
		return ca, cb, .Dimension, ua, true
	}
	return 0, 0, .Number, .Unknown, false
}

@(private = "file", require_results)
_fold_binary :: proc "contextless" (
	op: Math_Op,
	l, r: Simplified_Value,
) -> (
	Simplified_Value,
	bool,
) {
	switch op {
	case .Add:
		va, vb, kind, unit, ok := _align_values(l, r)
		if !ok {
			return {}, false
		}
		return Simplified_Value{value = va + vb, kind = kind, unit = unit}, true

	case .Sub:
		va, vb, kind, unit, ok := _align_values(l, r)
		if !ok {
			return {}, false
		}
		return Simplified_Value{value = va - vb, kind = kind, unit = unit}, true

	case .Mul:
		if l.kind == .Number {
			return Simplified_Value{value = l.value * r.value, kind = r.kind, unit = r.unit}, true
		}
		if r.kind == .Number {
			return Simplified_Value{value = l.value * r.value, kind = l.kind, unit = l.unit}, true
		}
		return {}, false

	case .Div:
		if r.kind == .Number {
			if r.value == 0 {
				return {}, false
			}
			return Simplified_Value{value = l.value / r.value, kind = l.kind, unit = l.unit}, true
		}
		// 2025/2026 CSS Values typed division cancellation: `100px / 10px -> 10`, `1in / 24px -> 4`, `50% / 25% -> 2`.
		va, vb, _, _, ok := _align_values(l, r)
		if !ok || vb == 0 {
			return {}, false
		}
		return Simplified_Value{value = va / vb, kind = .Number}, true
	}
	return {}, false
}

// CSS Values L4 §10.5: min()/max()/clamp() propagate NaN if any operand is NaN.
@(private = "file", require_results)
_css_min :: #force_inline proc "contextless" (a, b: f64) -> f64 {
	if math.is_nan(a) || math.is_nan(b) {
		return math.nan_f64()
	}
	return min(a, b)
}

@(private = "file", require_results)
_css_max :: #force_inline proc "contextless" (a, b: f64) -> f64 {
	if math.is_nan(a) || math.is_nan(b) {
		return math.nan_f64()
	}
	return max(a, b)
}

@(private = "file", require_results)
_fold_func :: proc "contextless" (
	expr: ^Math_Expr,
	has_size_val: bool,
	size_val: Simplified_Value,
	depth: u32,
) -> (
	Simplified_Value,
	bool,
) {
	args := expr.args
	if len(args) == 0 {
		return {}, false
	}

	switch expr.func_kind {
	case .Calc:
		return _simplify_inner(args[0], has_size_val, size_val, depth)

	case .Min, .Max:
		acc, ok0 := _simplify_inner(args[0], has_size_val, size_val, depth)
		if !ok0 {
			return {}, false
		}
		for i in 1 ..< len(args) {
			cur, ok_i := _simplify_inner(args[i], has_size_val, size_val, depth)
			if !ok_i {
				return {}, false
			}
			va, vb, kind, unit, ok_align := _align_values(acc, cur)
			if !ok_align {
				return {}, false
			}
			chosen := _css_min(va, vb) if expr.func_kind == .Min else _css_max(va, vb)
			acc = Simplified_Value{value = chosen, kind = kind, unit = unit}
		}
		return acc, true

	case .Clamp:
		if len(args) != 3 {
			return {}, false
		}
		lo, ok0 := _simplify_inner(args[0], has_size_val, size_val, depth)
		val, ok1 := _simplify_inner(args[1], has_size_val, size_val, depth)
		hi, ok2 := _simplify_inner(args[2], has_size_val, size_val, depth)
		if !(ok0 && ok1 && ok2) {
			return {}, false
		}
		// Support `none` sentinel (folded as +/-infinity `.Number`) alongside dimensioned `val`.
		if lo.kind == .Number && math.is_inf(lo.value, -1) {
			lo = Simplified_Value{value = lo.value, kind = val.kind, unit = val.unit}
		}
		if hi.kind == .Number && math.is_inf(hi.value, 1) {
			hi = Simplified_Value{value = hi.value, kind = val.kind, unit = val.unit}
		}
		v_val, v_hi, kind, unit, ok_vh := _align_values(val, hi)
		if !ok_vh {
			return {}, false
		}
		mid := Simplified_Value{value = _css_min(v_val, v_hi), kind = kind, unit = unit}
		v_lo, v_mid, kind2, unit2, ok_lm := _align_values(lo, mid)
		if !ok_lm {
			return {}, false
		}
		return Simplified_Value{value = _css_max(v_lo, v_mid), kind = kind2, unit = unit2}, true

	case .Abs:
		v, ok := _simplify_inner(args[0], has_size_val, size_val, depth)
		if !ok {
			return {}, false
		}
		v.value = abs(v.value)
		return v, true

	case .Sign:
		v, ok := _simplify_inner(args[0], has_size_val, size_val, depth)
		if !ok {
			return {}, false
		}
		if math.is_nan(v.value) {
			return Simplified_Value{value = math.nan_f64(), kind = .Number}, true
		}
		res: f64 = 0
		if v.value > 0 {
			res = 1
		} else if v.value < 0 {
			res = -1
		}
		return Simplified_Value{value = res, kind = .Number}, true

	case .Sin, .Cos, .Tan:
		v, ok := _simplify_inner(args[0], has_size_val, size_val, depth)
		if !ok {
			return {}, false
		}
		rad: f64
		if v.kind == .Number {
			rad = v.value
		} else if v.kind == .Dimension && css_syntax.unit_category(v.unit) == .Angle {
			deg, deg_ok := angle_to_deg(Angle{value = v.value, unit = v.unit})
			if !deg_ok {
				return {}, false
			}
			rad = deg * (math.PI / 180.0)
		} else {
			return {}, false
		}
		out: f64
		#partial switch expr.func_kind {
		case .Sin:
			out = math.sin(rad)
		case .Cos:
			out = math.cos(rad)
		case .Tan:
			out = math.tan(rad)
		}
		return Simplified_Value{value = out, kind = .Number}, true

	case .Asin, .Acos, .Atan:
		v, ok := _simplify_inner(args[0], has_size_val, size_val, depth)
		if !ok || v.kind != .Number {
			return {}, false
		}
		rad: f64
		#partial switch expr.func_kind {
		case .Asin:
			rad = math.asin(v.value)
		case .Acos:
			rad = math.acos(v.value)
		case .Atan:
			rad = math.atan(v.value)
		}
		return Simplified_Value{value = rad * (180.0 / math.PI), kind = .Dimension, unit = .Deg}, true

	case .Atan2:
		if len(args) != 2 {
			return {}, false
		}
		y, ok_y := _simplify_inner(args[0], has_size_val, size_val, depth)
		x, ok_x := _simplify_inner(args[1], has_size_val, size_val, depth)
		if !(ok_y && ok_x) {
			return {}, false
		}
		vy, vx, _, _, ok_a := _align_values(y, x)
		if !ok_a {
			return {}, false
		}
		return Simplified_Value{value = math.atan2(vy, vx) * (180.0 / math.PI), kind = .Dimension, unit = .Deg}, true

	case .Pow:
		if len(args) != 2 {
			return {}, false
		}
		base, ok0 := _simplify_inner(args[0], has_size_val, size_val, depth)
		exp_v, ok1 := _simplify_inner(args[1], has_size_val, size_val, depth)
		if !(ok0 && ok1) || base.kind != .Number || exp_v.kind != .Number {
			return {}, false
		}
		return Simplified_Value{value = math.pow(base.value, exp_v.value), kind = .Number}, true

	case .Sqrt:
		v, ok := _simplify_inner(args[0], has_size_val, size_val, depth)
		if !ok || v.kind != .Number {
			return {}, false
		}
		return Simplified_Value{value = math.sqrt(v.value), kind = .Number}, true

	case .Hypot:
		first, ok0 := _simplify_inner(args[0], has_size_val, size_val, depth)
		if !ok0 {
			return {}, false
		}
		cur_kind := first.kind
		cur_unit := first.unit
		acc := abs(first.value)
		for i in 1 ..< len(args) {
			v, ok_i := _simplify_inner(args[i], has_size_val, size_val, depth)
			if !ok_i {
				return {}, false
			}
			if v.kind != cur_kind {
				return {}, false
			}
			cur_val := v.value
			if cur_kind == .Dimension && v.unit != cur_unit {
				if css_syntax.unit_category(v.unit) != css_syntax.unit_category(cur_unit) {
					return {}, false
				}
				scale, canon_u, ok_cur := _to_canonical_unit(1.0, cur_unit)
				vb, canon_v, ok_v := _to_canonical_unit(v.value, v.unit)
				if !(ok_cur && ok_v) || canon_u != canon_v {
					return {}, false
				}
				acc *= scale
				cur_unit = canon_u
				cur_val = vb
			}
			acc = math.hypot(acc, cur_val)
		}
		return Simplified_Value{value = acc, kind = cur_kind, unit = cur_unit}, true

	case .Log:
		v, ok0 := _simplify_inner(args[0], has_size_val, size_val, depth)
		if !ok0 || v.kind != .Number {
			return {}, false
		}
		if len(args) == 1 {
			return Simplified_Value{value = math.ln(v.value), kind = .Number}, true
		}
		base, ok1 := _simplify_inner(args[1], has_size_val, size_val, depth)
		if !ok1 || base.kind != .Number {
			return {}, false
		}
		return Simplified_Value{value = math.ln(v.value) / math.ln(base.value), kind = .Number}, true

	case .Exp:
		v, ok := _simplify_inner(args[0], has_size_val, size_val, depth)
		if !ok || v.kind != .Number {
			return {}, false
		}
		return Simplified_Value{value = math.exp(v.value), kind = .Number}, true

	case .Round:
		a_val, ok_a := _simplify_inner(args[0], has_size_val, size_val, depth)
		if !ok_a {
			return {}, false
		}
		b_val: Simplified_Value
		if len(args) == 2 {
			ok_b: bool
			b_val, ok_b = _simplify_inner(args[1], has_size_val, size_val, depth)
			if !ok_b {
				return {}, false
			}
		} else {
			if a_val.kind != .Number {
				return {}, false
			}
			b_val = Simplified_Value{value = 1.0, kind = .Number}
		}
		va, vb, kind, unit, ok_align := _align_values(a_val, b_val)
		if !ok_align || vb == 0 {
			return {}, false
		}
		step := abs(vb)
		q := va / step
		res: f64
		switch expr.round_strategy {
		case .Nearest:
			// CSS Values L4 §10.6: round halfway values toward +infinity.
			res = math.floor(q + 0.5) * step
		case .Up:
			res = math.ceil(q) * step
		case .Down:
			res = math.floor(q) * step
		case .To_Zero:
			res = math.trunc(q) * step
		}
		return Simplified_Value{value = res, kind = kind, unit = unit}, true

	case .Mod:
		if len(args) != 2 {
			return {}, false
		}
		a_val, ok_a := _simplify_inner(args[0], has_size_val, size_val, depth)
		b_val, ok_b := _simplify_inner(args[1], has_size_val, size_val, depth)
		if !(ok_a && ok_b) {
			return {}, false
		}
		va, vb, kind, unit, ok_align := _align_values(a_val, b_val)
		if !ok_align || vb == 0 {
			return {}, false
		}
		res := va - vb * math.floor(va / vb)
		return Simplified_Value{value = res, kind = kind, unit = unit}, true

	case .Rem:
		if len(args) != 2 {
			return {}, false
		}
		a_val, ok_a := _simplify_inner(args[0], has_size_val, size_val, depth)
		b_val, ok_b := _simplify_inner(args[1], has_size_val, size_val, depth)
		if !(ok_a && ok_b) {
			return {}, false
		}
		va, vb, kind, unit, ok_align := _align_values(a_val, b_val)
		if !ok_align || vb == 0 {
			return {}, false
		}
		res := va - vb * math.trunc(va / vb)
		return Simplified_Value{value = res, kind = kind, unit = unit}, true

	case .Progress:
		if len(args) != 3 {
			return {}, false
		}
		v, ok0 := _simplify_inner(args[0], has_size_val, size_val, depth)
		s, ok1 := _simplify_inner(args[1], has_size_val, size_val, depth)
		e, ok2 := _simplify_inner(args[2], has_size_val, size_val, depth)
		if !(ok0 && ok1 && ok2) {
			return {}, false
		}
		if v.kind != s.kind || v.kind != e.kind {
			return {}, false
		}
		vv, vs, ve: f64
		if v.kind != .Dimension || (v.unit == s.unit && v.unit == e.unit) {
			vv, vs, ve = v.value, s.value, e.value
		} else {
			cat := css_syntax.unit_category(v.unit)
			if css_syntax.unit_category(s.unit) != cat || css_syntax.unit_category(e.unit) != cat {
				return {}, false
			}
			cv, uv, ok_v := _to_canonical_unit(v.value, v.unit)
			cs, us, ok_s := _to_canonical_unit(s.value, s.unit)
			ce, ue, ok_e := _to_canonical_unit(e.value, e.unit)
			if !(ok_v && ok_s && ok_e) || uv != us || uv != ue {
				return {}, false
			}
			vv, vs, ve = cv, cs, ce
		}
		denom := ve - vs
		if denom == 0 {
			return {}, false
		}
		return Simplified_Value{value = (vv - vs) / denom, kind = .Number}, true

	case .Calc_Size:
		return {}, false
	}

	return {}, false
}
