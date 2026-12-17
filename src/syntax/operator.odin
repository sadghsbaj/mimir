#+vet explicit-allocators
package syntax

// ECMAScript assignment operators (§13.15).
Assignment_Op :: enum u8 {
	Assign                = 0,  // =
	Addition              = 1,  // +=
	Subtraction           = 2,  // -=
	Multiplication        = 3,  // *=
	Division              = 4,  // /=
	Remainder             = 5,  // %=
	Exponential           = 6,  // **=
	Shift_Left            = 7,  // <<=
	Shift_Right           = 8,  // >>=
	Shift_Right_Zero_Fill = 9,  // >>>=
	Bitwise_Or            = 10, // |=
	Bitwise_Xor           = 11, // ^=
	Bitwise_And           = 12, // &=
	Logical_Or            = 13, // ||=
	Logical_And           = 14, // &&=
	Logical_Nullish       = 15, // ??=
}

#assert(size_of(Assignment_Op) == 1 && len(Assignment_Op) == 16)

// ECMAScript binary operators (excluding logical operators in Logical_Op).
Binary_Op :: enum u8 {
	Equality              = 0,  // ==
	Inequality            = 1,  // !=
	Strict_Equality       = 2,  // ===
	Strict_Inequality     = 3,  // !==
	Less_Than             = 4,  // <
	Less_Equal_Than       = 5,  // <=
	Greater_Than          = 6,  // >
	Greater_Equal_Than    = 7,  // >=
	Addition              = 8,  // +
	Subtraction           = 9,  // -
	Multiplication        = 10, // *
	Division              = 11, // /
	Remainder             = 12, // %
	Exponential           = 13, // **
	Shift_Left            = 14, // <<
	Shift_Right           = 15, // >>
	Shift_Right_Zero_Fill = 16, // >>>
	Bitwise_Or            = 17, // |
	Bitwise_Xor           = 18, // ^
	Bitwise_And           = 19, // &
	In                    = 20, // in
	Instanceof            = 21, // instanceof
}

#assert(size_of(Binary_Op) == 1 && len(Binary_Op) == 22)

// ECMAScript binary logical operators.
Logical_Op :: enum u8 {
	Or       = 0, // ||
	And      = 1, // &&
	Coalesce = 2, // ??
}

#assert(size_of(Logical_Op) == 1 && len(Logical_Op) == 3)

// ECMAScript prefix unary operators (excluding ++/-- in Update_Op).
Unary_Op :: enum u8 {
	Unary_Plus     = 0, // +
	Unary_Negation = 1, // -
	Logical_Not    = 2, // !
	Bitwise_Not    = 3, // ~
	Typeof         = 4, // typeof
	Void           = 5, // void
	Delete         = 6, // delete
}

#assert(size_of(Unary_Op) == 1 && len(Unary_Op) == 7)

// ECMAScript update operators (++ / --).
Update_Op :: enum u8 {
	Increment = 0, // ++
	Decrement = 1, // --
}

#assert(size_of(Update_Op) == 1 && len(Update_Op) == 2)

// Strictly ordered ECMAScript operator precedence levels (0 = Lowest .. 22 = Member).
Precedence :: enum u8 {
	Lowest             = 0,
	Comma              = 1,
	Spread             = 2,
	Yield              = 3,
	Assign             = 4,
	Conditional        = 5,
	Nullish_Coalescing = 6,
	Logical_Or         = 7,
	Logical_And        = 8,
	Bitwise_Or         = 9,
	Bitwise_Xor        = 10,
	Bitwise_And        = 11,
	Equals             = 12,
	Compare            = 13,
	Shift              = 14,
	Add                = 15,
	Multiply           = 16,
	Exponentiation     = 17,
	Prefix             = 18,
	Postfix            = 19,
	New                = 20,
	Call               = 21,
	Member             = 22,
}

#assert(size_of(Precedence) == 1 && len(Precedence) == 23)

@(rodata)
ASSIGNMENT_OP_STR := [Assignment_Op]string{
	.Assign                = "=",
	.Addition              = "+=",
	.Subtraction           = "-=",
	.Multiplication        = "*=",
	.Division              = "/=",
	.Remainder             = "%=",
	.Exponential           = "**=",
	.Shift_Left            = "<<=",
	.Shift_Right           = ">>=",
	.Shift_Right_Zero_Fill = ">>>=",
	.Bitwise_Or            = "|=",
	.Bitwise_Xor           = "^=",
	.Bitwise_And           = "&=",
	.Logical_Or            = "||=",
	.Logical_And           = "&&=",
	.Logical_Nullish       = "??=",
}

@(rodata)
BINARY_OP_STR := [Binary_Op]string{
	.Equality              = "==",
	.Inequality            = "!=",
	.Strict_Equality       = "===",
	.Strict_Inequality     = "!==",
	.Less_Than             = "<",
	.Less_Equal_Than       = "<=",
	.Greater_Than          = ">",
	.Greater_Equal_Than    = ">=",
	.Addition              = "+",
	.Subtraction           = "-",
	.Multiplication        = "*",
	.Division              = "/",
	.Remainder             = "%",
	.Exponential           = "**",
	.Shift_Left            = "<<",
	.Shift_Right           = ">>",
	.Shift_Right_Zero_Fill = ">>>",
	.Bitwise_Or            = "|",
	.Bitwise_Xor           = "^",
	.Bitwise_And           = "&",
	.In                    = "in",
	.Instanceof            = "instanceof",
}

@(rodata)
BINARY_OP_PREC := [Binary_Op]Precedence{
	.Equality              = .Equals,
	.Inequality            = .Equals,
	.Strict_Equality       = .Equals,
	.Strict_Inequality     = .Equals,
	.Less_Than             = .Compare,
	.Less_Equal_Than       = .Compare,
	.Greater_Than          = .Compare,
	.Greater_Equal_Than    = .Compare,
	.Addition              = .Add,
	.Subtraction           = .Add,
	.Multiplication        = .Multiply,
	.Division              = .Multiply,
	.Remainder             = .Multiply,
	.Exponential           = .Exponentiation,
	.Shift_Left            = .Shift,
	.Shift_Right           = .Shift,
	.Shift_Right_Zero_Fill = .Shift,
	.Bitwise_Or            = .Bitwise_Or,
	.Bitwise_Xor           = .Bitwise_Xor,
	.Bitwise_And           = .Bitwise_And,
	.In                    = .Compare,
	.Instanceof            = .Compare,
}

@(rodata)
BINARY_OP_LOWER_PREC := [Binary_Op]Precedence{
	.Equality              = .Bitwise_And,
	.Inequality            = .Bitwise_And,
	.Strict_Equality       = .Bitwise_And,
	.Strict_Inequality     = .Bitwise_And,
	.Less_Than             = .Equals,
	.Less_Equal_Than       = .Equals,
	.Greater_Than          = .Equals,
	.Greater_Equal_Than    = .Equals,
	.Addition              = .Shift,
	.Subtraction           = .Shift,
	.Multiplication        = .Add,
	.Division              = .Add,
	.Remainder             = .Add,
	.Exponential           = .Multiply,
	.Shift_Left            = .Compare,
	.Shift_Right           = .Compare,
	.Shift_Right_Zero_Fill = .Compare,
	.Bitwise_Or            = .Logical_And,
	.Bitwise_Xor           = .Bitwise_Or,
	.Bitwise_And           = .Bitwise_Xor,
	.In                    = .Equals,
	.Instanceof            = .Equals,
}

@(rodata)
LOGICAL_OP_STR := [Logical_Op]string{
	.Or       = "||",
	.And      = "&&",
	.Coalesce = "??",
}

@(rodata)
LOGICAL_OP_PREC := [Logical_Op]Precedence{
	.Or       = .Logical_Or,
	.And      = .Logical_And,
	.Coalesce = .Nullish_Coalescing,
}

@(rodata)
LOGICAL_OP_LOWER_PREC := [Logical_Op]Precedence{
	.Or       = .Nullish_Coalescing,
	.And      = .Logical_Or,
	.Coalesce = .Conditional,
}

@(rodata)
UNARY_OP_STR := [Unary_Op]string{
	.Unary_Plus     = "+",
	.Unary_Negation = "-",
	.Logical_Not    = "!",
	.Bitwise_Not    = "~",
	.Typeof         = "typeof",
	.Void           = "void",
	.Delete         = "delete",
}

@(rodata)
UPDATE_OP_STR := [Update_Op]string{
	.Increment = "++",
	.Decrement = "--",
}

@(require_results)
assignment_op_as_str :: #force_inline proc "contextless" (op: Assignment_Op) -> string {
	return ASSIGNMENT_OP_STR[op]
}

@(require_results)
assignment_op_precedence :: #force_inline proc "contextless" (op: Assignment_Op) -> Precedence {
	_ = op
	return .Assign
}

@(require_results)
assignment_op_is_logical :: #force_inline proc "contextless" (op: Assignment_Op) -> bool {
	return op >= .Logical_Or
}

@(require_results)
assignment_op_is_arithmetic :: #force_inline proc "contextless" (op: Assignment_Op) -> bool {
	return op >= .Addition && op <= .Exponential
}

@(require_results)
assignment_op_is_bitwise :: #force_inline proc "contextless" (op: Assignment_Op) -> bool {
	return op >= .Shift_Left && op <= .Bitwise_And
}

// Convert a compound arithmetic/bitwise Assignment_Op to its corresponding Binary_Op.
@(require_results)
assignment_op_to_binary_op :: proc "contextless" (op: Assignment_Op) -> (Binary_Op, bool) {
	switch op {
	case .Addition:
		return .Addition, true
	case .Subtraction:
		return .Subtraction, true
	case .Multiplication:
		return .Multiplication, true
	case .Division:
		return .Division, true
	case .Remainder:
		return .Remainder, true
	case .Exponential:
		return .Exponential, true
	case .Shift_Left:
		return .Shift_Left, true
	case .Shift_Right:
		return .Shift_Right, true
	case .Shift_Right_Zero_Fill:
		return .Shift_Right_Zero_Fill, true
	case .Bitwise_Or:
		return .Bitwise_Or, true
	case .Bitwise_Xor:
		return .Bitwise_Xor, true
	case .Bitwise_And:
		return .Bitwise_And, true
	case .Assign, .Logical_Or, .Logical_And, .Logical_Nullish:
		return .Equality, false
	}
	return .Equality, false
}

// Convert a logical Assignment_Op (`||=`, `&&=`, `??=`) to its corresponding Logical_Op.
@(require_results)
assignment_op_to_logical_op :: proc "contextless" (op: Assignment_Op) -> (Logical_Op, bool) {
	switch op {
	case .Logical_Or:
		return .Or, true
	case .Logical_And:
		return .And, true
	case .Logical_Nullish:
		return .Coalesce, true
	case .Assign,
	     .Addition,
	     .Subtraction,
	     .Multiplication,
	     .Division,
	     .Remainder,
	     .Exponential,
	     .Shift_Left,
	     .Shift_Right,
	     .Shift_Right_Zero_Fill,
	     .Bitwise_Or,
	     .Bitwise_Xor,
	     .Bitwise_And:
		return .Or, false
	}
	return .Or, false
}

@(require_results)
binary_op_as_str :: #force_inline proc "contextless" (op: Binary_Op) -> string {
	return BINARY_OP_STR[op]
}

@(require_results)
binary_op_precedence :: #force_inline proc "contextless" (op: Binary_Op) -> Precedence {
	return BINARY_OP_PREC[op]
}

@(require_results)
binary_op_lower_precedence :: #force_inline proc "contextless" (op: Binary_Op) -> Precedence {
	return BINARY_OP_LOWER_PREC[op]
}

@(require_results)
binary_op_is_equality :: #force_inline proc "contextless" (op: Binary_Op) -> bool {
	return op <= .Strict_Inequality
}

@(require_results)
binary_op_is_compare :: #force_inline proc "contextless" (op: Binary_Op) -> bool {
	return op >= .Less_Than && op <= .Greater_Equal_Than
}

@(require_results)
binary_op_is_arithmetic :: #force_inline proc "contextless" (op: Binary_Op) -> bool {
	return op >= .Addition && op <= .Exponential
}

@(require_results)
binary_op_is_bitwise :: #force_inline proc "contextless" (op: Binary_Op) -> bool {
	return op >= .Shift_Left && op <= .Bitwise_And
}

@(require_results)
binary_op_is_relational :: #force_inline proc "contextless" (op: Binary_Op) -> bool {
	return op == .In || op == .Instanceof
}

@(require_results)
binary_op_is_keyword :: #force_inline proc "contextless" (op: Binary_Op) -> bool {
	return op == .In || op == .Instanceof
}

// Return the negated equality operator (`==` <-> `!=`, `===` <-> `!==`).
@(require_results)
binary_op_inverse_equality :: proc "contextless" (op: Binary_Op) -> (Binary_Op, bool) {
	switch op {
	case .Equality:
		return .Inequality, true
	case .Inequality:
		return .Equality, true
	case .Strict_Equality:
		return .Strict_Inequality, true
	case .Strict_Inequality:
		return .Strict_Equality, true
	case .Less_Than,
	     .Less_Equal_Than,
	     .Greater_Than,
	     .Greater_Equal_Than,
	     .Addition,
	     .Subtraction,
	     .Multiplication,
	     .Division,
	     .Remainder,
	     .Exponential,
	     .Shift_Left,
	     .Shift_Right,
	     .Shift_Right_Zero_Fill,
	     .Bitwise_Or,
	     .Bitwise_Xor,
	     .Bitwise_And,
	     .In,
	     .Instanceof:
		return .Equality, false
	}
	return .Equality, false
}

// Return the operand-swapped comparison operator (`<` <-> `>`, `<=` <-> `>=`).
@(require_results)
binary_op_inverse_compare :: proc "contextless" (op: Binary_Op) -> (Binary_Op, bool) {
	switch op {
	case .Less_Than:
		return .Greater_Than, true
	case .Less_Equal_Than:
		return .Greater_Equal_Than, true
	case .Greater_Than:
		return .Less_Than, true
	case .Greater_Equal_Than:
		return .Less_Equal_Than, true
	case .Equality,
	     .Inequality,
	     .Strict_Equality,
	     .Strict_Inequality,
	     .Addition,
	     .Subtraction,
	     .Multiplication,
	     .Division,
	     .Remainder,
	     .Exponential,
	     .Shift_Left,
	     .Shift_Right,
	     .Shift_Right_Zero_Fill,
	     .Bitwise_Or,
	     .Bitwise_Xor,
	     .Bitwise_And,
	     .In,
	     .Instanceof:
		return .Equality, false
	}
	return .Equality, false
}

// Convert a Binary_Op to its corresponding compound Assignment_Op, if one exists.
@(require_results)
binary_op_to_assignment_op :: proc "contextless" (op: Binary_Op) -> (Assignment_Op, bool) {
	switch op {
	case .Addition:
		return .Addition, true
	case .Subtraction:
		return .Subtraction, true
	case .Multiplication:
		return .Multiplication, true
	case .Division:
		return .Division, true
	case .Remainder:
		return .Remainder, true
	case .Exponential:
		return .Exponential, true
	case .Shift_Left:
		return .Shift_Left, true
	case .Shift_Right:
		return .Shift_Right, true
	case .Shift_Right_Zero_Fill:
		return .Shift_Right_Zero_Fill, true
	case .Bitwise_Or:
		return .Bitwise_Or, true
	case .Bitwise_Xor:
		return .Bitwise_Xor, true
	case .Bitwise_And:
		return .Bitwise_And, true
	case .Equality,
	     .Inequality,
	     .Strict_Equality,
	     .Strict_Inequality,
	     .Less_Than,
	     .Less_Equal_Than,
	     .Greater_Than,
	     .Greater_Equal_Than,
	     .In,
	     .Instanceof:
		return .Assign, false
	}
	return .Assign, false
}

@(require_results)
logical_op_as_str :: #force_inline proc "contextless" (op: Logical_Op) -> string {
	return LOGICAL_OP_STR[op]
}

@(require_results)
logical_op_precedence :: #force_inline proc "contextless" (op: Logical_Op) -> Precedence {
	return LOGICAL_OP_PREC[op]
}

@(require_results)
logical_op_lower_precedence :: #force_inline proc "contextless" (op: Logical_Op) -> Precedence {
	return LOGICAL_OP_LOWER_PREC[op]
}

@(require_results)
logical_op_to_assignment_op :: proc "contextless" (op: Logical_Op) -> Assignment_Op {
	switch op {
	case .Or:
		return .Logical_Or
	case .And:
		return .Logical_And
	case .Coalesce:
		return .Logical_Nullish
	}
	return .Logical_Or
}

@(require_results)
unary_op_as_str :: #force_inline proc "contextless" (op: Unary_Op) -> string {
	return UNARY_OP_STR[op]
}

@(require_results)
unary_op_precedence :: #force_inline proc "contextless" (op: Unary_Op) -> Precedence {
	_ = op
	return .Prefix
}

@(require_results)
unary_op_is_keyword :: #force_inline proc "contextless" (op: Unary_Op) -> bool {
	return op >= .Typeof
}

@(require_results)
update_op_as_str :: #force_inline proc "contextless" (op: Update_Op) -> string {
	return UPDATE_OP_STR[op]
}

@(require_results)
precedence_is_right_associative :: #force_inline proc "contextless" (p: Precedence) -> bool {
	return p == .Exponentiation || p == .Conditional || p == .Assign
}

@(require_results)
precedence_is_left_associative :: #force_inline proc "contextless" (p: Precedence) -> bool {
	return !precedence_is_right_associative(p)
}
