#+vet explicit-allocators
package ecmascript

import "mimir:ast"
import "mimir:str"

// Zero-allocation callback invoked for every Binding_Ident in BoundNames order.
Bound_Name_Callback :: #type proc(ident: ^ast.Binding_Ident, user_data: rawptr)

// Walk all ECMAScript §8.2.1 BoundNames of a Binding_Pattern without allocating.
bound_names_of_pattern :: proc(pattern: ast.Binding_Pattern, cb: Bound_Name_Callback, user_data: rawptr) {
	if cb == nil {
		return
	}

	switch p in pattern {
	case ^ast.Binding_Ident:
		if p != nil {
			cb(p, user_data)
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for prop in p.properties {
				if prop != nil {
					bound_names_of_pattern(prop.value, cb, user_data)
				}
			}
			if p.rest != nil {
				bound_names_of_pattern(p.rest.argument, cb, user_data)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				switch e in elem {
				case ast.Binding_Pattern:
					bound_names_of_pattern(e, cb, user_data)
				case ^ast.Elision:
				}
			}
			if p.rest != nil {
				bound_names_of_pattern(p.rest.argument, cb, user_data)
			}
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			bound_names_of_pattern(p.left, cb, user_data)
		}
	case ^ast.Invalid_Binding:
	}
}

// Walk all BoundNames of a Formal_Parameters list (items followed by optional rest parameter).
bound_names_of_formal_params :: proc(params: ^ast.Formal_Parameters, cb: Bound_Name_Callback, user_data: rawptr) {
	if params == nil || cb == nil {
		return
	}

	for item in params.items {
		if item != nil {
			bound_names_of_pattern(item.pattern, cb, user_data)
		}
	}
	if params.rest != nil && params.rest.rest != nil {
		bound_names_of_pattern(params.rest.rest.argument, cb, user_data)
	}
}

// Walk all BoundNames of a Variable_Declaration across all its declarators.
bound_names_of_var_decl :: proc(decl: ^ast.Variable_Declaration, cb: Bound_Name_Callback, user_data: rawptr) {
	if decl == nil || cb == nil {
		return
	}

	for declarator in decl.declarations {
		if declarator != nil {
			bound_names_of_pattern(declarator.binding, cb, user_data)
		}
	}
}

// Walk all BoundNames of any JS or TS declaration in ast.Decl.
bound_names_of_decl :: proc(decl: ast.Decl, cb: Bound_Name_Callback, user_data: rawptr) {
	if cb == nil {
		return
	}

	switch d in decl {
	case ^ast.Variable_Declaration:
		bound_names_of_var_decl(d, cb, user_data)
	case ^ast.Function_Node:
		if d != nil && d.name != nil {
			cb(d.name, user_data)
		}
	case ^ast.Class_Node:
		if d != nil && d.name != nil {
			cb(d.name, user_data)
		}
	case ^ast.Ts_Enum_Declaration:
		if d != nil && d.name != nil {
			cb(d.name, user_data)
		}
	case ^ast.Ts_Type_Alias_Declaration:
		if d != nil && d.name != nil {
			cb(d.name, user_data)
		}
	case ^ast.Ts_Interface_Declaration:
		if d != nil && d.name != nil {
			cb(d.name, user_data)
		}
	case ^ast.Ts_Module_Declaration:
		if d != nil {
			if ident, ok := d.name.(^ast.Binding_Ident); ok && ident != nil {
				cb(ident, user_data)
			}
		}
	case ^ast.Ts_Import_Equals_Declaration:
		if d != nil && d.name != nil {
			cb(d.name, user_data)
		}
	}
}

// Walk all BoundNames introduced by a for-in / for-of left-hand side.
bound_names_of_for_left :: proc(left: ast.For_Left, cb: Bound_Name_Callback, user_data: rawptr) {
	if cb == nil {
		return
	}
	if decl, ok := left.(^ast.Variable_Declaration); ok {
		bound_names_of_var_decl(decl, cb, user_data)
	}
}

// Return true iff params is a simple parameter list per ECMAScript §15.1.1:
// params == nil, or (params.rest == nil and every item has initializer == nil
// and pattern is a non-nil ^ast.Binding_Ident).
@(require_results)
is_simple_parameter_list :: proc "contextless" (params: ^ast.Formal_Parameters) -> bool {
	if params == nil {
		return true
	}
	if params.rest != nil {
		return false
	}

	for item in params.items {
		if item == nil || item.initializer != nil {
			return false
		}
		ident, ok := item.pattern.(^ast.Binding_Ident)
		if !ok || ident == nil {
			return false
		}
	}
	return true
}

// Extract the static property name from a Property_Key, matching ECMAScript PropName
// and static computed string/template keys.
//
// - Non-computed: ^ast.Ident_Name, UTF-8 ^ast.String_Literal, ^ast.Numeric_Literal, ^ast.BigInt_Literal.
// - Computed: UTF-8 ^ast.String_Literal or no-substitution ^ast.Template_Literal with valid UTF-8 cooked value.
// - Dynamic expressions, invalid/lone-surrogate strings, and ^ast.Private_Ident return ("", false).
@(require_results)
prop_name :: proc "contextless" (key: ast.Property_Key, computed: bool) -> (name: string, ok: bool) {
	if computed {
		expr, is_expr := key.(ast.Expr)
		if !is_expr {
			return "", false
		}
		#partial switch e in expr {
		case ^ast.String_Literal:
			return _string_lit_utf8(e)
		case ^ast.Template_Literal:
			return _static_template_utf8(e)
		}
		return "", false
	}

	switch k in key {
	case ^ast.Ident_Name:
		if k == nil {
			return "", false
		}
		return k.name, true
	case ^ast.Private_Ident:
		return "", false
	case ast.Expr:
		#partial switch e in k {
		case ^ast.String_Literal:
			return _string_lit_utf8(e)
		case ^ast.Numeric_Literal:
			if e == nil || len(e.raw) == 0 {
				return "", false
			}
			return e.raw, true
		case ^ast.BigInt_Literal:
			if e == nil {
				return "", false
			}
			if len(e.value) > 0 {
				return e.value, true
			}
			if len(e.raw) > 0 {
				return e.raw, true
			}
			return "", false
		}
	}

	return "", false
}

@(private = "file", require_results)
_string_lit_utf8 :: proc "contextless" (lit: ^ast.String_Literal) -> (name: string, ok: bool) {
	if lit == nil || .Has_Lone_Surrogate in lit.flags {
		return "", false
	}
	return str.js_str_as_utf8(lit.value)
}

@(private = "file", require_results)
_static_template_utf8 :: proc "contextless" (lit: ^ast.Template_Literal) -> (name: string, ok: bool) {
	if lit == nil || len(lit.expressions) != 0 || len(lit.quasis) != 1 {
		return "", false
	}
	q := lit.quasis[0]
	if q == nil || .Cooked_Invalid in q.flags || .Has_Lone_Surrogate in q.flags {
		return "", false
	}
	return str.js_str_as_utf8(q.cooked)
}
