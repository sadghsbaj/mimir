#+vet explicit-allocators
package ecmascript

import "core:math"
import "mimir:str"

// Sentinel payload for the ECMAScript `null` constant value.
Constant_Null :: struct {}

// Sentinel payload for the ECMAScript `undefined` constant value.
Constant_Undefined :: struct {}

// Unevaluated BigInt constant payload preserving its canonical literal text.
Constant_BigInt :: struct {
	raw: string,
}

// Compile-time ECMAScript primitive constant value.
Constant_Value :: union {
	f64,
	str.JS_String,
	bool,
	Constant_Null,
	Constant_Undefined,
	Constant_BigInt,
}

// Return true iff v holds a Number (f64) constant.
@(require_results)
constant_is_number :: #force_inline proc "contextless" (v: Constant_Value) -> bool {
	_, ok := v.(f64)
	return ok
}

// Return true iff v holds a String (str.JS_String) constant.
@(require_results)
constant_is_string :: #force_inline proc "contextless" (v: Constant_Value) -> bool {
	_, ok := v.(str.JS_String)
	return ok
}

// Return true iff v holds a Boolean constant.
@(require_results)
constant_is_boolean :: #force_inline proc "contextless" (v: Constant_Value) -> bool {
	_, ok := v.(bool)
	return ok
}

// Return true iff v holds Null.
@(require_results)
constant_is_null :: #force_inline proc "contextless" (v: Constant_Value) -> bool {
	_, ok := v.(Constant_Null)
	return ok
}

// Return true iff v holds Undefined.
@(require_results)
constant_is_undefined :: #force_inline proc "contextless" (v: Constant_Value) -> bool {
	_, ok := v.(Constant_Undefined)
	return ok
}

// Return true iff v holds a BigInt constant.
@(require_results)
constant_is_bigint :: #force_inline proc "contextless" (v: Constant_Value) -> bool {
	_, ok := v.(Constant_BigInt)
	return ok
}

// Evaluate ECMAScript §7.1.2 ToBoolean on a Constant_Value.
// Returns (false, false) when v is nil or holds a malformed BigInt raw string.
@(require_results)
constant_to_boolean :: proc "contextless" (v: Constant_Value) -> (val: bool, ok: bool) {
	switch x in v {
	case f64:
		return x != 0 && !math.is_nan(x), true
	case str.JS_String:
		return len(x) > 0, true
	case bool:
		return x, true
	case Constant_Null, Constant_Undefined:
		return false, true
	case Constant_BigInt:
		return _bigint_raw_to_boolean(x.raw)
	}
	return false, false
}

// Determine whether a BigInt literal string represents a non-zero BigInt.
@(private = "file", require_results)
_bigint_raw_to_boolean :: proc "contextless" (raw: string) -> (val: bool, ok: bool) {
	s := raw
	if len(s) == 0 {
		return false, false
	}

	if s[0] == '+' || s[0] == '-' {
		s = s[1:]
		if len(s) == 0 {
			return false, false
		}
	}

	if s[len(s) - 1] == 'n' {
		s = s[:len(s) - 1]
		if len(s) == 0 {
			return false, false
		}
	}

	radix := u8(10)
	if len(s) >= 2 && s[0] == '0' {
		switch s[1] | 32 {
		case 'x':
			radix = 16
			s = s[2:]
		case 'o':
			radix = 8
			s = s[2:]
		case 'b':
			radix = 2
			s = s[2:]
		}
	}

	if len(s) == 0 {
		return false, false
	}

	digits := 0
	non_zero := false
	for i in 0 ..< len(s) {
		b := s[i]
		if b == '_' {
			continue
		}
		d, valid := _radix_digit_value(b, radix)
		if !valid {
			return false, false
		}
		digits += 1
		if d != 0 {
			non_zero = true
		}
	}

	if digits == 0 {
		return false, false
	}
	return non_zero, true
}

@(private = "file", require_results)
_radix_digit_value :: #force_inline proc "contextless" (b: u8, radix: u8) -> (digit: u8, ok: bool) {
	v: u8
	switch b {
	case '0' ..= '9':
		v = b - '0'
	case 'a' ..= 'f':
		v = b - 'a' + 10
	case 'A' ..= 'F':
		v = b - 'A' + 10
	case:
		return 0, false
	}
	if v >= radix {
		return 0, false
	}
	return v, true
}
