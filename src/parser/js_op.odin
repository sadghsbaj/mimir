#+vet explicit-allocators
#+private
package parser

import "mimir:lexer"
import "mimir:syntax"

// 256-entry O(1) lookup table mapping u8(Token_Kind) to binary/logical operator precedence (0 = Lowest).
@(rodata)
PRECEDENCE_TABLE := [256]syntax.Precedence{
	u8(lexer.Token_Kind.Question2)    = .Nullish_Coalescing,
	u8(lexer.Token_Kind.Pipe2)        = .Logical_Or,
	u8(lexer.Token_Kind.Amp2)         = .Logical_And,
	u8(lexer.Token_Kind.Pipe)         = .Bitwise_Or,
	u8(lexer.Token_Kind.Caret)        = .Bitwise_Xor,
	u8(lexer.Token_Kind.Amp)          = .Bitwise_And,
	u8(lexer.Token_Kind.Eq2)          = .Equals,
	u8(lexer.Token_Kind.Neq)          = .Equals,
	u8(lexer.Token_Kind.Eq3)          = .Equals,
	u8(lexer.Token_Kind.Neq2)         = .Equals,
	u8(lexer.Token_Kind.L_Angle)      = .Compare,
	u8(lexer.Token_Kind.Lt_Eq)        = .Compare,
	u8(lexer.Token_Kind.R_Angle)      = .Compare,
	u8(lexer.Token_Kind.Gt_Eq)        = .Compare,
	u8(lexer.Token_Kind.In)           = .Compare,
	u8(lexer.Token_Kind.Instanceof)   = .Compare,
	u8(lexer.Token_Kind.Shift_Left)   = .Shift,
	u8(lexer.Token_Kind.Shift_Right)  = .Shift,
	u8(lexer.Token_Kind.Shift_Right3) = .Shift,
	u8(lexer.Token_Kind.Plus)         = .Add,
	u8(lexer.Token_Kind.Minus)        = .Add,
	u8(lexer.Token_Kind.Star)         = .Multiply,
	u8(lexer.Token_Kind.Slash)        = .Multiply,
	u8(lexer.Token_Kind.Percent)      = .Multiply,
	u8(lexer.Token_Kind.Star2)        = .Exponentiation,
}

// Return the binary/logical operator precedence of kind, or .Lowest if not a binary/logical operator.
@(require_results)
token_precedence :: #force_inline proc "contextless" (kind: lexer.Token_Kind) -> syntax.Precedence {
	return PRECEDENCE_TABLE[u8(kind)]
}

// Convert a lexer binary operator token kind to syntax.Binary_Op.
@(require_results)
token_to_binary_op :: #force_inline proc "contextless" (kind: lexer.Token_Kind) -> (syntax.Binary_Op, bool) {
	#partial switch kind {
	case .Eq2:          return .Equality, true
	case .Neq:          return .Inequality, true
	case .Eq3:          return .Strict_Equality, true
	case .Neq2:         return .Strict_Inequality, true
	case .L_Angle:      return .Less_Than, true
	case .Lt_Eq:        return .Less_Equal_Than, true
	case .R_Angle:      return .Greater_Than, true
	case .Gt_Eq:        return .Greater_Equal_Than, true
	case .Plus:         return .Addition, true
	case .Minus:        return .Subtraction, true
	case .Star:         return .Multiplication, true
	case .Slash:        return .Division, true
	case .Percent:      return .Remainder, true
	case .Star2:        return .Exponential, true
	case .Shift_Left:   return .Shift_Left, true
	case .Shift_Right:  return .Shift_Right, true
	case .Shift_Right3: return .Shift_Right_Zero_Fill, true
	case .Pipe:         return .Bitwise_Or, true
	case .Caret:        return .Bitwise_Xor, true
	case .Amp:          return .Bitwise_And, true
	case .In:           return .In, true
	case .Instanceof:   return .Instanceof, true
	}
	return .Equality, false
}

// Convert a lexer logical operator token kind (`||`, `&&`, `??`) to syntax.Logical_Op.
@(require_results)
token_to_logical_op :: #force_inline proc "contextless" (kind: lexer.Token_Kind) -> (syntax.Logical_Op, bool) {
	#partial switch kind {
	case .Pipe2:     return .Or, true
	case .Amp2:      return .And, true
	case .Question2: return .Coalesce, true
	}
	return .Or, false
}

// Convert a lexer prefix unary operator token kind to syntax.Unary_Op.
@(require_results)
token_to_unary_op :: #force_inline proc "contextless" (kind: lexer.Token_Kind) -> (syntax.Unary_Op, bool) {
	#partial switch kind {
	case .Plus:   return .Unary_Plus, true
	case .Minus:  return .Unary_Negation, true
	case .Bang:   return .Logical_Not, true
	case .Tilde:  return .Bitwise_Not, true
	case .Typeof: return .Typeof, true
	case .Void:   return .Void, true
	case .Delete: return .Delete, true
	}
	return .Unary_Plus, false
}

// Convert a lexer update operator token kind (`++`, `--`) to syntax.Update_Op.
@(require_results)
token_to_update_op :: #force_inline proc "contextless" (kind: lexer.Token_Kind) -> (syntax.Update_Op, bool) {
	#partial switch kind {
	case .Plus2:  return .Increment, true
	case .Minus2: return .Decrement, true
	}
	return .Increment, false
}

// Convert a lexer assignment operator token kind (`=` or compound) to syntax.Assignment_Op.
@(require_results)
token_to_assignment_op :: #force_inline proc "contextless" (
	kind: lexer.Token_Kind,
) -> (
	syntax.Assignment_Op,
	bool,
) {
	#partial switch kind {
	case .Eq:              return .Assign, true
	case .Plus_Eq:         return .Addition, true
	case .Minus_Eq:        return .Subtraction, true
	case .Star_Eq:         return .Multiplication, true
	case .Slash_Eq:        return .Division, true
	case .Percent_Eq:      return .Remainder, true
	case .Star2_Eq:        return .Exponential, true
	case .Shift_Left_Eq:   return .Shift_Left, true
	case .Shift_Right_Eq:  return .Shift_Right, true
	case .Shift_Right3_Eq: return .Shift_Right_Zero_Fill, true
	case .Pipe_Eq:         return .Bitwise_Or, true
	case .Caret_Eq:        return .Bitwise_Xor, true
	case .Amp_Eq:          return .Bitwise_And, true
	case .Pipe2_Eq:        return .Logical_Or, true
	case .Amp2_Eq:         return .Logical_And, true
	case .Question2_Eq:    return .Logical_Nullish, true
	}
	return .Assign, false
}
