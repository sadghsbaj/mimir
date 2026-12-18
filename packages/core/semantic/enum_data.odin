#+vet explicit-allocators
package semantic

import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"
import "mimir:ast"
import "mimir:ecmascript"
import "mimir:str"
import "mimir:syntax"

// Dense 0-based enum identifier; max(u32) is ENUM_ID_NONE.
Enum_Id :: distinct u32
#assert(size_of(Enum_Id) == 4 && align_of(Enum_Id) == 4)

ENUM_ID_NONE :: Enum_Id(max(u32))

// Return true iff id is ENUM_ID_NONE.
@(require_results)
enum_id_is_none :: #force_inline proc "contextless" (id: Enum_Id) -> bool {
	return id == ENUM_ID_NONE
}

// Compile-time classification of an evaluated TypeScript enum member value.
Enum_Member_Value_Kind :: enum u8 {
	Unknown = 0,
	Number  = 1,
	String  = 2,
}

// Pre-computed constant value of a TypeScript enum member.
Enum_Member_Value :: struct {
	kind:    Enum_Member_Value_Kind,
	number:  f64,
	str_val: string,
}

// Pre-computed enum member values, merged enum body scopes, and `const enum` flags.
Enum_Data :: struct {
	member_values: map[syntax.Symbol_Id]Enum_Member_Value,
	body_scopes:   map[syntax.Symbol_Id][dynamic]syntax.Scope_Id,
	const_enums:   map[syntax.Symbol_Id]struct{},
	owned_strings: [dynamic]string,
	allocator:     mem.Allocator,
}

@(require_results)
enum_data_init :: proc(
	ed: ^Enum_Data,
	allocator: mem.Allocator = context.allocator,
) -> mem.Allocator_Error {
	ed^ = {}
	ed.allocator = allocator

	member_values, mv_err := make(map[syntax.Symbol_Id]Enum_Member_Value, 0, allocator)
	if mv_err != nil {
		enum_data_destroy(ed)
		return mv_err
	}
	ed.member_values = member_values

	body_scopes, bs_err := make(map[syntax.Symbol_Id][dynamic]syntax.Scope_Id, 0, allocator)
	if bs_err != nil {
		enum_data_destroy(ed)
		return bs_err
	}
	ed.body_scopes = body_scopes

	const_enums, ce_err := make(map[syntax.Symbol_Id]struct{}, 0, allocator)
	if ce_err != nil {
		enum_data_destroy(ed)
		return ce_err
	}
	ed.const_enums = const_enums

	owned_strings, os_err := make([dynamic]string, 0, 0, allocator)
	if os_err != nil {
		enum_data_destroy(ed)
		return os_err
	}
	ed.owned_strings = owned_strings

	return nil
}

enum_data_destroy :: proc(ed: ^Enum_Data) {
	if ed == nil {
		return
	}
	delete(ed.member_values)
	for _, &scopes in ed.body_scopes {
		delete(scopes)
	}
	delete(ed.body_scopes)
	delete(ed.const_enums)
	if ed.allocator.procedure != nil {
		for s in ed.owned_strings {
			delete(s, ed.allocator)
		}
	}
	delete(ed.owned_strings)
	ed^ = {}
}

// Associate an enum body scope with `enum_sym` (supports multiple merged enum declarations).
enum_data_register_body :: proc(
	ed: ^Enum_Data,
	enum_sym: syntax.Symbol_Id,
	body_scope: syntax.Scope_Id,
) {
	if syntax.symbol_id_is_none(enum_sym) || syntax.scope_id_is_none(body_scope) {
		return
	}
	_, val_ptr, just_inserted, err := map_entry(&ed.body_scopes, enum_sym)
	if err != nil {
		return
	}
	if just_inserted {
		val_ptr^ = make([dynamic]syntax.Scope_Id, 0, 1, ed.allocator)
	}
	for existing in val_ptr^ {
		if existing == body_scope {
			return
		}
	}
	append(val_ptr, body_scope)
}

// Mark `enum_sym` as a `const enum` declaration.
enum_data_mark_const :: proc(ed: ^Enum_Data, enum_sym: syntax.Symbol_Id) {
	if syntax.symbol_id_is_none(enum_sym) {
		return
	}
	ed.const_enums[enum_sym] = {}
}

// Return true iff `enum_sym` was declared as a `const enum`.
@(require_results)
enum_data_is_const :: #force_inline proc(ed: ^Enum_Data, enum_sym: syntax.Symbol_Id) -> bool {
	if syntax.symbol_id_is_none(enum_sym) {
		return false
	}
	_, ok := ed.const_enums[enum_sym]
	return ok
}

// Store the evaluated value for an enum member symbol.
enum_data_set_value :: proc(
	ed: ^Enum_Data,
	member_sym: syntax.Symbol_Id,
	val: Enum_Member_Value,
) {
	if syntax.symbol_id_is_none(member_sym) {
		return
	}
	ed.member_values[member_sym] = val
}

// Retrieve the evaluated value for an enum member symbol.
@(require_results)
enum_data_get_value :: #force_inline proc(
	ed: ^Enum_Data,
	member_sym: syntax.Symbol_Id,
) -> (
	Enum_Member_Value,
	bool,
) {
	if syntax.symbol_id_is_none(member_sym) {
		return {}, false
	}
	val, ok := ed.member_values[member_sym]
	if !ok || val.kind == .Unknown {
		return {}, false
	}
	return val, true
}

// Return all registered body scopes for `enum_sym` (merged declarations).
@(require_results)
enum_data_body_scopes :: #force_inline proc(
	ed: ^Enum_Data,
	enum_sym: syntax.Symbol_Id,
) -> []syntax.Scope_Id {
	if syntax.symbol_id_is_none(enum_sym) {
		return nil
	}
	scopes, ok := ed.body_scopes[enum_sym]
	if !ok {
		return nil
	}
	return scopes[:]
}

// Compute the auto-incremented value for an uninitialized enum member given the previous
// member's value. When `has_prev` is false, returns 0. Returns `({}, false)` after a
// string or unknown member.
@(require_results)
enum_data_next_auto_value :: proc "contextless" (
	prev: Enum_Member_Value,
	has_prev: bool,
) -> (
	Enum_Member_Value,
	bool,
) {
	if !has_prev {
		return Enum_Member_Value{kind = .Number, number = 0}, true
	}
	if prev.kind != .Number {
		return {}, false
	}
	return Enum_Member_Value{kind = .Number, number = prev.number + 1}, true
}

// Evaluate all members of a `Ts_Enum_Declaration`, populating body scopes, const flags,
// and constant/auto-incremented member values in `ed`.
evaluate_enum_members :: proc(
	ed: ^Enum_Data,
	scoping: ^Scoping,
	decl: ^ast.Ts_Enum_Declaration,
	is_ambient: bool,
	allocator: mem.Allocator,
) {
	if decl == nil || decl.body == nil || decl.name == nil {
		return
	}
	body_scope := decl.body.scope_id
	if syntax.scope_id_is_none(body_scope) {
		return
	}
	enum_sym := decl.name.symbol_id
	if !syntax.symbol_id_is_none(enum_sym) {
		enum_data_register_body(ed, enum_sym, body_scope)
		if decl.is_const {
			enum_data_mark_const(ed, enum_sym)
		}
	}

	auto_increment := !is_ambient || decl.is_const
	has_prev := false
	prev_val: Enum_Member_Value

	for member in decl.body.members {
		if member == nil {
			continue
		}

		val: Enum_Member_Value
		ok := false
		if member.initializer != nil {
			val, ok = evaluate_enum_expr(ed, scoping, enum_sym, member.initializer, allocator)
		} else if auto_increment {
			val, ok = enum_data_next_auto_value(prev_val, has_prev)
		}

		if ok {
			if name, name_ok := _enum_member_static_name(member.name); name_ok {
				if member_sym, found := find_binding_str(scoping, body_scope, name); found {
					enum_data_set_value(ed, member_sym, val)
				}
			}
			prev_val = val
			has_prev = true
		} else {
			prev_val = {}
			has_prev = true
		}
	}
}

// Constant-fold a TypeScript enum member initializer expression.
// Supports numeric/string/template literals, unary `+`/`-`/`~`, binary arithmetic/bitwise/shift/
// exponentiation/string-concatenation, `Infinity`/`NaN`, sibling member refs, and `E.A` / `E["A"]`.
@(require_results)
evaluate_enum_expr :: proc(
	ed: ^Enum_Data,
	scoping: ^Scoping,
	enum_sym: syntax.Symbol_Id,
	expr: ast.Expr,
	allocator: mem.Allocator,
) -> (
	Enum_Member_Value,
	bool,
) {
	val, owned, ok := _eval_enum_expr(ed, scoping, enum_sym, expr, allocator, 0)
	if !ok {
		return {}, false
	}
	if owned && ed != nil && _same_allocator(ed.allocator, allocator) {
		append(&ed.owned_strings, val.str_val)
	}
	return val, true
}

// =============================================================================
// Internal Constant Evaluation Helpers
// =============================================================================

@(private = "file", require_results)
_same_allocator :: #force_inline proc "contextless" (a, b: mem.Allocator) -> bool {
	return a.procedure == b.procedure && a.data == b.data
}

@(private = "file", require_results)
_enum_member_static_name :: proc "contextless" (name: ast.Ts_Enum_Member_Name) -> (string, bool) {
	switch n in name {
	case ^ast.Ident_Name:
		if n == nil {
			return "", false
		}
		return n.name, true
	case ^ast.String_Literal:
		if n == nil || .Has_Lone_Surrogate in n.flags {
			return "", false
		}
		return str.js_str_as_utf8(n.value)
	case ^ast.Template_Literal:
		return _static_template_utf8(n)
	}
	return "", false
}

@(private = "file", require_results)
_static_template_utf8 :: proc "contextless" (lit: ^ast.Template_Literal) -> (string, bool) {
	if lit == nil || len(lit.expressions) != 0 || len(lit.quasis) != 1 {
		return "", false
	}
	q := lit.quasis[0]
	if q == nil || .Cooked_Invalid in q.flags || .Has_Lone_Surrogate in q.flags {
		return "", false
	}
	return str.js_str_as_utf8(q.cooked)
}

// Maximum recursion depth when constant-folding nested enum expressions.
@(private = "file")
MAX_ENUM_EVAL_DEPTH :: 128

@(private = "file", require_results)
_eval_enum_expr :: proc(
	ed: ^Enum_Data,
	scoping: ^Scoping,
	enum_sym: syntax.Symbol_Id,
	expr: ast.Expr,
	allocator: mem.Allocator,
	depth: int,
) -> (
	val: Enum_Member_Value,
	owned: bool,
	ok: bool,
) {
	if depth >= MAX_ENUM_EVAL_DEPTH {
		return {}, false, false
	}
	unwrapped := ast.expr_without_parens(expr)
	if unwrapped == nil {
		return {}, false, false
	}

	#partial switch e in unwrapped {
	case ^ast.Numeric_Literal:
		if e == nil {
			return {}, false, false
		}
		return Enum_Member_Value{kind = .Number, number = e.value}, false, true

	case ^ast.String_Literal:
		if e == nil || .Has_Lone_Surrogate in e.flags {
			return {}, false, false
		}
		s, utf8_ok := str.js_str_as_utf8(e.value)
		if !utf8_ok {
			return {}, false, false
		}
		return Enum_Member_Value{kind = .String, str_val = s}, false, true

	case ^ast.Template_Literal:
		return _eval_template_literal(ed, scoping, enum_sym, e, allocator, depth + 1)

	case ^ast.Unary_Expr:
		return _eval_unary_expr(ed, scoping, enum_sym, e, allocator, depth + 1)

	case ^ast.Binary_Expr:
		return _eval_binary_expr(ed, scoping, enum_sym, e, allocator, depth + 1)

	case ^ast.Ident_Ref:
		v, found := _eval_ident_ref(ed, scoping, enum_sym, e)
		return v, false, found

	case ^ast.Static_Member_Expr:
		v, found := _eval_static_member(ed, scoping, enum_sym, e)
		return v, false, found

	case ^ast.Computed_Member_Expr:
		v, found := _eval_computed_member(ed, scoping, enum_sym, e)
		return v, false, found
	}

	return {}, false, false
}

@(private = "file", require_results)
_eval_template_literal :: proc(
	ed: ^Enum_Data,
	scoping: ^Scoping,
	enum_sym: syntax.Symbol_Id,
	lit: ^ast.Template_Literal,
	allocator: mem.Allocator,
	depth: int,
) -> (
	val: Enum_Member_Value,
	owned: bool,
	ok: bool,
) {
	if lit == nil || depth >= MAX_ENUM_EVAL_DEPTH {
		return {}, false, false
	}
	if len(lit.expressions) == 0 {
		s, s_ok := _static_template_utf8(lit)
		if !s_ok {
			return {}, false, false
		}
		return Enum_Member_Value{kind = .String, str_val = s}, false, true
	}

	b: strings.Builder
	if _, err := strings.builder_init(&b, allocator); err != nil {
		return {}, false, false
	}
	num_buf: [64]u8

	for q, i in lit.quasis {
		if q == nil || .Cooked_Invalid in q.flags || .Has_Lone_Surrogate in q.flags {
			strings.builder_destroy(&b)
			return {}, false, false
		}
		part, part_ok := str.js_str_as_utf8(q.cooked)
		if !part_ok {
			strings.builder_destroy(&b)
			return {}, false, false
		}
		strings.write_string(&b, part)

		if i < len(lit.expressions) {
			sub, sub_owned, sub_ok := _eval_enum_expr(
				ed,
				scoping,
				enum_sym,
				lit.expressions[i],
				allocator,
				depth + 1,
			)
			if !sub_ok {
				strings.builder_destroy(&b)
				return {}, false, false
			}
			switch sub.kind {
			case .String:
				strings.write_string(&b, sub.str_val)
			case .Number:
				strings.write_string(&b, _format_js_number(num_buf[:], sub.number))
			case .Unknown:
				if sub_owned {
					delete(sub.str_val, allocator)
				}
				strings.builder_destroy(&b)
				return {}, false, false
			}
			if sub_owned {
				delete(sub.str_val, allocator)
			}
		}
	}

	res := strings.to_string(b)
	return Enum_Member_Value{kind = .String, str_val = res}, true, true
}

@(private = "file", require_results)
_eval_unary_expr :: proc(
	ed: ^Enum_Data,
	scoping: ^Scoping,
	enum_sym: syntax.Symbol_Id,
	e: ^ast.Unary_Expr,
	allocator: mem.Allocator,
	depth: int,
) -> (
	val: Enum_Member_Value,
	owned: bool,
	ok: bool,
) {
	if e == nil || depth >= MAX_ENUM_EVAL_DEPTH {
		return {}, false, false
	}
	arg, arg_owned, arg_ok := _eval_enum_expr(ed, scoping, enum_sym, e.argument, allocator, depth + 1)
	if !arg_ok {
		return {}, false, false
	}
	if arg.kind != .Number {
		if arg_owned {
			delete(arg.str_val, allocator)
		}
		return {}, false, false
	}

	#partial switch e.op {
	case .Unary_Plus:
		return Enum_Member_Value{kind = .Number, number = arg.number}, false, true
	case .Unary_Negation:
		return Enum_Member_Value{kind = .Number, number = -arg.number}, false, true
	case .Bitwise_Not:
		return Enum_Member_Value{kind = .Number, number = f64(~ecmascript.to_int32(arg.number))}, false, true
	}
	return {}, false, false
}

@(private = "file", require_results)
_eval_binary_expr :: proc(
	ed: ^Enum_Data,
	scoping: ^Scoping,
	enum_sym: syntax.Symbol_Id,
	e: ^ast.Binary_Expr,
	allocator: mem.Allocator,
	depth: int,
) -> (
	val: Enum_Member_Value,
	owned: bool,
	ok: bool,
) {
	if e == nil || depth >= MAX_ENUM_EVAL_DEPTH {
		return {}, false, false
	}
	left, left_owned, left_ok := _eval_enum_expr(ed, scoping, enum_sym, e.left, allocator, depth + 1)
	if !left_ok {
		return {}, false, false
	}
	right, right_owned, right_ok := _eval_enum_expr(ed, scoping, enum_sym, e.right, allocator, depth + 1)
	if !right_ok {
		if left_owned {
			delete(left.str_val, allocator)
		}
		return {}, false, false
	}

	if e.op == .Addition && (left.kind == .String || right.kind == .String) {
		l_buf: [64]u8
		r_buf: [64]u8
		l_str := left.str_val if left.kind == .String else _format_js_number(l_buf[:], left.number)
		r_str := right.str_val if right.kind == .String else _format_js_number(r_buf[:], right.number)

		total_len := len(l_str) + len(r_str)
		raw, alloc_err := non_zero_make([]u8, total_len, allocator)
		if alloc_err != nil {
			if left_owned {
				delete(left.str_val, allocator)
			}
			if right_owned {
				delete(right.str_val, allocator)
			}
			return {}, false, false
		}
		copy(raw[:len(l_str)], l_str)
		copy(raw[len(l_str):], r_str)

		if left_owned {
			delete(left.str_val, allocator)
		}
		if right_owned {
			delete(right.str_val, allocator)
		}
		return Enum_Member_Value{kind = .String, str_val = string(raw)}, true, true
	}

	if left.kind != .Number || right.kind != .Number {
		if left_owned {
			delete(left.str_val, allocator)
		}
		if right_owned {
			delete(right.str_val, allocator)
		}
		return {}, false, false
	}

	l := left.number
	r := right.number

	#partial switch e.op {
	case .Addition:
		return Enum_Member_Value{kind = .Number, number = l + r}, false, true
	case .Subtraction:
		return Enum_Member_Value{kind = .Number, number = l - r}, false, true
	case .Multiplication:
		return Enum_Member_Value{kind = .Number, number = l * r}, false, true
	case .Division:
		return Enum_Member_Value{kind = .Number, number = l / r}, false, true
	case .Remainder:
		return Enum_Member_Value{kind = .Number, number = math.mod_f64(l, r)}, false, true
	case .Exponential:
		if abs(l) == 1.0 && math.is_inf_f64(r, 0) {
			return Enum_Member_Value{kind = .Number, number = math.QNAN_F64}, false, true
		}
		return Enum_Member_Value{kind = .Number, number = math.pow_f64(l, r)}, false, true
	case .Shift_Left:
		shift := ecmascript.to_uint32(r) & 31
		res := i32(u32(ecmascript.to_int32(l)) << shift)
		return Enum_Member_Value{kind = .Number, number = f64(res)}, false, true
	case .Shift_Right:
		shift := ecmascript.to_uint32(r) & 31
		res := ecmascript.to_int32(l) >> shift
		return Enum_Member_Value{kind = .Number, number = f64(res)}, false, true
	case .Shift_Right_Zero_Fill:
		shift := ecmascript.to_uint32(r) & 31
		res := ecmascript.to_uint32(l) >> shift
		return Enum_Member_Value{kind = .Number, number = f64(res)}, false, true
	case .Bitwise_And:
		res := ecmascript.to_int32(l) & ecmascript.to_int32(r)
		return Enum_Member_Value{kind = .Number, number = f64(res)}, false, true
	case .Bitwise_Or:
		res := ecmascript.to_int32(l) | ecmascript.to_int32(r)
		return Enum_Member_Value{kind = .Number, number = f64(res)}, false, true
	case .Bitwise_Xor:
		res := ecmascript.to_int32(l) ~ ecmascript.to_int32(r)
		return Enum_Member_Value{kind = .Number, number = f64(res)}, false, true
	}

	return {}, false, false
}

@(private = "file", require_results)
_eval_ident_ref :: proc(
	ed: ^Enum_Data,
	scoping: ^Scoping,
	enum_sym: syntax.Symbol_Id,
	ident: ^ast.Ident_Ref,
) -> (
	Enum_Member_Value,
	bool,
) {
	if ident == nil {
		return {}, false
	}

	// 1. Check sibling / merged body scopes of the enclosing enum first.
	if ed != nil && scoping != nil && !syntax.symbol_id_is_none(enum_sym) {
		for body_scope in enum_data_body_scopes(ed, enum_sym) {
			if member_sym, found := find_binding_str(scoping, body_scope, ident.name); found {
				return enum_data_get_value(ed, member_sym)
			}
		}
	}

	// 2. Check resolved reference if already bound by semantic resolution.
	if ed != nil && scoping != nil && !syntax.reference_id_is_none(ident.reference_id) {
		sym_id := scoping_reference_symbol(scoping, ident.reference_id)
		if !syntax.symbol_id_is_none(sym_id) {
			return enum_data_get_value(ed, sym_id)
		}
	}

	// 3. Unbound JS numeric globals permitted in TS constant enum expressions.
	switch ident.name {
	case "Infinity":
		return Enum_Member_Value{kind = .Number, number = math.INF_F64}, true
	case "NaN":
		return Enum_Member_Value{kind = .Number, number = math.QNAN_F64}, true
	}

	return {}, false
}

@(private = "file", require_results)
_resolve_enum_obj_symbol :: proc(
	scoping: ^Scoping,
	enum_sym: syntax.Symbol_Id,
	obj_ident: ^ast.Ident_Ref,
) -> (
	syntax.Symbol_Id,
	bool,
) {
	if scoping == nil || obj_ident == nil {
		return syntax.SYMBOL_ID_NONE, false
	}

	if !syntax.reference_id_is_none(obj_ident.reference_id) {
		sym_id := scoping_reference_symbol(scoping, obj_ident.reference_id)
		if !syntax.symbol_id_is_none(sym_id) {
			return sym_id, true
		}
	}

	// Walk enclosing lexical scopes starting from `enum_sym`'s declaration scope.
	start_scope := scoping_symbol_scope(scoping, enum_sym)
	if syntax.scope_id_is_none(start_scope) && scoping_scope_count(scoping) > 0 {
		start_scope = syntax.SCOPE_ID_ROOT
	}

	cur := start_scope
	steps := 0
	max_steps := int(scoping_scope_count(scoping))
	for !syntax.scope_id_is_none(cur) && steps < max_steps {
		if sym_id, found := find_binding_str(scoping, cur, obj_ident.name); found {
			return sym_id, true
		}
		cur = scoping_scope_parent(scoping, cur)
		steps += 1
	}

	return syntax.SYMBOL_ID_NONE, false
}

@(private = "file", require_results)
_lookup_enum_member_value :: proc(
	ed: ^Enum_Data,
	scoping: ^Scoping,
	target_enum_sym: syntax.Symbol_Id,
	member_name: string,
) -> (
	Enum_Member_Value,
	bool,
) {
	if ed == nil || scoping == nil || syntax.symbol_id_is_none(target_enum_sym) {
		return {}, false
	}
	for body_scope in enum_data_body_scopes(ed, target_enum_sym) {
		if member_sym, found := find_binding_str(scoping, body_scope, member_name); found {
			return enum_data_get_value(ed, member_sym)
		}
	}
	return {}, false
}

@(private = "file", require_results)
_eval_static_member :: proc(
	ed: ^Enum_Data,
	scoping: ^Scoping,
	enum_sym: syntax.Symbol_Id,
	mem_expr: ^ast.Static_Member_Expr,
) -> (
	Enum_Member_Value,
	bool,
) {
	if mem_expr == nil || mem_expr.property == nil {
		return {}, false
	}
	obj_ident, is_ident := ast.expr_without_parens(mem_expr.object).(^ast.Ident_Ref)
	if !is_ident || obj_ident == nil {
		return {}, false
	}
	target_enum, ok := _resolve_enum_obj_symbol(scoping, enum_sym, obj_ident)
	if !ok {
		return {}, false
	}
	return _lookup_enum_member_value(ed, scoping, target_enum, mem_expr.property.name)
}

@(private = "file", require_results)
_eval_computed_member :: proc(
	ed: ^Enum_Data,
	scoping: ^Scoping,
	enum_sym: syntax.Symbol_Id,
	mem_expr: ^ast.Computed_Member_Expr,
) -> (
	Enum_Member_Value,
	bool,
) {
	if mem_expr == nil {
		return {}, false
	}
	obj_ident, is_ident := ast.expr_without_parens(mem_expr.object).(^ast.Ident_Ref)
	if !is_ident || obj_ident == nil {
		return {}, false
	}

	prop_name: string
	prop_ok := false
	#partial switch prop in ast.expr_without_parens(mem_expr.expression) {
	case ^ast.String_Literal:
		if prop != nil && !(.Has_Lone_Surrogate in prop.flags) {
			prop_name, prop_ok = str.js_str_as_utf8(prop.value)
		}
	case ^ast.Template_Literal:
		prop_name, prop_ok = _static_template_utf8(prop)
	}
	if !prop_ok {
		return {}, false
	}

	target_enum, ok := _resolve_enum_obj_symbol(scoping, enum_sym, obj_ident)
	if !ok {
		return {}, false
	}
	return _lookup_enum_member_value(ed, scoping, target_enum, prop_name)
}

// Format an f64 following ECMAScript Number::toString rules for enum string concatenation.
@(private = "file", require_results)
_format_js_number :: proc(buf: []u8, v: f64) -> string {
	if math.is_nan_f64(v) {
		return "NaN"
	}
	if math.is_inf_f64(v, 1) {
		return "Infinity"
	}
	if math.is_inf_f64(v, -1) {
		return "-Infinity"
	}
	if v == 0.0 {
		return "0"
	}

	av := abs(v)
	if av >= 1e-6 && av < 1e21 {
		s, ok := strconv.write_float(buf, v, 'f', -1, 64, flags = {})
		if ok {
			return s
		}
	}

	s, ok := strconv.write_float(buf, v, 'e', -1, 64, flags = {})
	if !ok {
		return ""
	}
	// Strip leading zero in 2-digit exponents (`1e-07` -> `1e-7`, `1e+07` -> `1e+7`) to match JS.
	n := len(s)
	if n >= 4 && s[n - 2] == '0' && (s[n - 3] == '+' || s[n - 3] == '-') && s[n - 4] == 'e' {
		buf[n - 2] = buf[n - 1]
		return string(buf[:n - 1])
	}
	return s
}
