#+vet explicit-allocators
package fuzz

import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"

MAX_GEN_DEPTH      :: 5
DEFAULT_MAX_STRLEN :: 64
DEFAULT_MAX_ARRLEN :: 12

SAFE_INT53_MIN_F64 :: -9007199254740991.0
SAFE_INT53_MAX_F64 :: 9007199254740991.0
SAFE_INT53_MIN     :: i64(-9007199254740991)
SAFE_INT53_MAX     :: i64(9007199254740991)

@(rodata)
BOUNDARY_STRINGS := [18]string{
	"",
	" ",
	"a",
	"\x00",
	"\n\r\t",
	"__proto__",
	"constructor",
	"prototype",
	"toString",
	"valueOf",
	"hasOwnProperty",
	"null",
	"undefined",
	"NaN",
	"-0",
	"0",
	"true",
	"\xF0\x9F\x9A\x80", // UTF-8 rocket emoji
}

@(rodata)
PROTO_POLLUTION_KEYS := [3]string{
	"__proto__",
	"constructor",
	"prototype",
}

@(rodata)
BOUNDARY_INTS := [17]i64{
	0,
	1,
	-1,
	2,
	-2,
	10,
	42,
	43,
	127,
	128,
	255,
	256,
	32767,
	65535,
	2147483647,
	-2147483648,
	9007199254740991,
}

@(rodata)
BOUNDARY_FLOATS := [11]f64{
	0.0,
	-0.0,
	1.0,
	-1.0,
	0.5,
	-0.5,
	42.5,
	1e-308,
	1e308,
	math.F64_MAX,
	-math.F64_MAX,
}

@(private = "package", require_results)
_safe_i64_from_f64 :: proc "contextless" (v: f64) -> i64 {
	if math.is_nan(v) {
		return 0
	}
	if v <= SAFE_INT53_MIN_F64 {
		return SAFE_INT53_MIN
	}
	if v >= SAFE_INT53_MAX_F64 {
		return SAFE_INT53_MAX
	}
	return i64(v)
}

@(private = "package", require_results)
_clamp_f64 :: proc "contextless" (v: f64, s: ^Fuzz_Schema) -> f64 {
	if s == nil {
		return v
	}
	res := v
	if math.is_nan(res) || math.is_inf(res, 0) {
		if s.has_min || s.has_max {
			if s.has_min {
				return s.min_val
			}
			return s.max_val
		}
		return res
	}
	if s.has_min && res < s.min_val {
		res = s.min_val
	}
	if s.has_max && res > s.max_val {
		res = s.max_val
	}
	return res
}

@(private = "package", require_results)
_clamp_int :: proc "contextless" (v: i64, s: ^Fuzz_Schema) -> i64 {
	res := clamp(v, SAFE_INT53_MIN, SAFE_INT53_MAX)
	if s == nil {
		return res
	}
	if s.has_min {
		lo := _safe_i64_from_f64(math.ceil(s.min_val))
		if res < lo {
			res = lo
		}
	}
	if s.has_max {
		hi := _safe_i64_from_f64(math.floor(s.max_val))
		if res > hi {
			res = hi
		}
	}
	return clamp(res, SAFE_INT53_MIN, SAFE_INT53_MAX)
}

@(private = "package", require_results)
_effective_str_bounds :: proc "contextless" (s: ^Fuzz_Schema) -> (min_l, max_l: int) {
	min_l = 0
	max_l = DEFAULT_MAX_STRLEN
	if s != nil {
		if s.has_min_len && s.min_len >= 0 {
			min_l = min(s.min_len, 4096)
		}
		if s.has_max_len && s.max_len >= 0 {
			max_l = min(s.max_len, 4096)
		}
	}
	if max_l < min_l {
		max_l = min_l
	}
	return min_l, max_l
}

@(private = "package", require_results)
_effective_arr_bounds :: proc "contextless" (s: ^Fuzz_Schema) -> (min_l, max_l: int) {
	min_l = 0
	max_l = DEFAULT_MAX_ARRLEN
	if s != nil {
		if s.has_min_len && s.min_len >= 0 {
			min_l = min(s.min_len, 128)
		}
		if s.has_max_len && s.max_len >= 0 {
			max_l = min(s.max_len, 128)
		}
	}
	if max_l < min_l {
		max_l = min_l
	}
	return min_l, max_l
}

@(private = "file", require_results)
_fit_string_bounds :: proc(s: string, schema: ^Fuzz_Schema, rng: ^Rng, allocator: mem.Allocator) -> string {
	min_l, max_l := _effective_str_bounds(schema)
	cur := s
	if len(cur) > max_l {
		cur = cur[:max_l]
	}
	if len(cur) >= min_l {
		out, _ := strings.clone(cur, allocator)
		return out
	}
	buf, err := make([]u8, min_l, allocator)
	if err != .None {
		return ""
	}
	copy(buf[:len(cur)], cur)
	for i in len(cur) ..< min_l {
		buf[i] = u8('a' + rng_index(rng, 26))
	}
	return string(buf)
}

// =============================================================================
// Schema Variant Matching for Union / Optional / Nullable Preservation (P0-14)
// =============================================================================

@(private = "file", require_results)
_value_matches_schema :: proc(v: Wire_Value, s: ^Fuzz_Schema, depth: int = 0) -> bool {
	if s == nil || depth > 8 {
		return true
	}
	switch s.kind {
	case .Any, .Unknown:
		return true
	case .Undefined:
		return v.tag == .Undefined
	case .Null:
		return v.tag == .Null
	case .Boolean:
		return v.tag == .Bool
	case .Literal_Bool:
		return v.tag == .Bool && v.bool_val == s.lit_bool
	case .Literal_Number:
		if v.tag == .Int53 {
			return f64(v.int_val) == s.lit_num
		}
		return v.tag == .Float64 && v.float_val == s.lit_num
	case .Literal_String:
		return v.tag == .String && v.str_val == s.lit_str
	case .Int:
		return v.tag == .Int53
	case .Float:
		return v.tag == .Float64
	case .Number:
		return v.tag == .Int53 || v.tag == .Float64
	case .String:
		return v.tag == .String
	case .BigInt:
		return v.tag == .BigInt
	case .Bytes:
		return v.tag == .Bytes
	case .Date:
		return v.tag == .Date
	case .Optional:
		return v.tag == .Undefined || _value_matches_schema(v, s.elem, depth + 1)
	case .Nullable:
		return v.tag == .Null || _value_matches_schema(v, s.elem, depth + 1)
	case .Union:
		for m in s.variants {
			if _value_matches_schema(v, m, depth + 1) {
				return true
			}
		}
		return false
	case .Tuple:
		if v.tag != .Array || len(v.elems) != len(s.variants) {
			return false
		}
		for m, i in s.variants {
			if !_value_matches_schema(v.elems[i], m, depth + 1) {
				return false
			}
		}
		return true
	case .Array:
		return v.tag == .Array
	case .Set:
		return v.tag == .Set
	case .Map:
		return v.tag == .Map
	case .Record:
		return v.tag == .Object
	case .Object:
		if v.tag != .Object {
			return false
		}
		for f in s.fields {
			if f.optional {
				continue
			}
			found := false
			for p in v.props {
				if p.key == f.name {
					found = true
					break
				}
			}
			if !found {
				return false
			}
		}
		return true
	}
	return false
}

// Match a concrete Wire_Value to the most specific matching variant in a `.Union` schema.
@(private = "package", require_results)
_match_union_variant :: proc(v: Wire_Value, schema: ^Fuzz_Schema) -> ^Fuzz_Schema {
	if schema == nil || schema.kind != .Union || len(schema.variants) == 0 {
		return schema
	}
	// Pass 1: exact literal / null / undefined / tuple / fixed-object matches first.
	for m in schema.variants {
		if m == nil {
			continue
		}
		#partial switch m.kind {
		case .Literal_String, .Literal_Number, .Literal_Bool, .Undefined, .Null, .Tuple, .Object:
			if _value_matches_schema(v, m, 0) {
				return m
			}
		}
	}
	// Pass 2: general typed variants (excluding Any/Unknown).
	for m in schema.variants {
		if m == nil || m.kind == .Any || m.kind == .Unknown {
			continue
		}
		if _value_matches_schema(v, m, 0) {
			return m
		}
	}
	// Pass 3: Any/Unknown catch-all variant.
	for m in schema.variants {
		if m != nil && (m.kind == .Any || m.kind == .Unknown) {
			return m
		}
	}
	return schema.variants[0]
}

// Generate a fresh schema-conforming Wire_Value.
@(require_results)
gen_value :: proc(
	rng: ^Rng,
	schema: ^Fuzz_Schema,
	dict: ^Fuzz_Dict,
	depth: int,
	allocator: mem.Allocator,
) -> Wire_Value {
	if schema == nil {
		return _gen_any(rng, dict, depth, allocator)
	}

	switch schema.kind {
	case .Any, .Unknown:
		return _gen_any(rng, dict, depth, allocator)
	case .Undefined:
		return Wire_Value{tag = .Undefined}
	case .Null:
		return Wire_Value{tag = .Null}
	case .Boolean:
		return Wire_Value{tag = .Bool, bool_val = rng_bool(rng)}
	case .Literal_Bool:
		return Wire_Value{tag = .Bool, bool_val = schema.lit_bool}
	case .Literal_Number:
		iv := _safe_i64_from_f64(schema.lit_num)
		if f64(iv) == schema.lit_num && math.abs(schema.lit_num) <= SAFE_INT53_MAX_F64 {
			return Wire_Value{tag = .Int53, int_val = iv}
		}
		return Wire_Value{tag = .Float64, float_val = schema.lit_num}
	case .Literal_String:
		cloned, _ := strings.clone(schema.lit_str, allocator)
		return Wire_Value{tag = .String, str_val = cloned}
	case .Int:
		return _gen_int(rng, schema, dict)
	case .Float:
		return _gen_float(rng, schema, dict)
	case .Number:
		if rng_chance(rng, 7, 10) {
			return _gen_int(rng, schema, dict)
		}
		return _gen_float(rng, schema, dict)
	case .String:
		return _gen_string(rng, schema, dict, allocator)
	case .BigInt:
		return _gen_bigint(rng, allocator)
	case .Bytes:
		return _gen_bytes(rng, schema, allocator)
	case .Date:
		return _gen_date(rng)
	case .Optional:
		if depth >= MAX_GEN_DEPTH || rng_chance(rng, 1, 5) {
			return Wire_Value{tag = .Undefined}
		}
		return gen_value(rng, schema.elem, dict, depth + 1, allocator)
	case .Nullable:
		if depth >= MAX_GEN_DEPTH || rng_chance(rng, 1, 5) {
			return Wire_Value{tag = .Null}
		}
		return gen_value(rng, schema.elem, dict, depth + 1, allocator)
	case .Union:
		if len(schema.variants) == 0 {
			return Wire_Value{tag = .Undefined}
		}
		if depth >= MAX_GEN_DEPTH {
			for v in schema.variants {
				if v != nil && v.kind != .Array && v.kind != .Object && v.kind != .Record && v.kind != .Map && v.kind != .Set {
					return gen_value(rng, v, dict, depth + 1, allocator)
				}
			}
		}
		pick := schema.variants[rng_index(rng, len(schema.variants))]
		return gen_value(rng, pick, dict, depth + 1, allocator)
	case .Array:
		return _gen_array(rng, schema, dict, depth, false, allocator)
	case .Set:
		return _gen_array(rng, schema, dict, depth, true, allocator)
	case .Tuple:
		n := len(schema.variants)
		if n == 0 {
			return Wire_Value{tag = .Array}
		}
		elems, err := make([]Wire_Value, n, allocator)
		if err != .None {
			return Wire_Value{tag = .Array}
		}
		for v, i in schema.variants {
			elems[i] = gen_value(rng, v, dict, depth + 1, allocator)
		}
		return Wire_Value{tag = .Array, elems = elems}
	case .Object:
		return _gen_object(rng, schema, dict, depth, allocator)
	case .Record:
		return _gen_record(rng, schema, dict, depth, allocator)
	case .Map:
		return _gen_map(rng, schema, dict, depth, allocator)
	}
	return Wire_Value{tag = .Undefined}
}

@(private = "file", require_results)
_gen_any :: proc(rng: ^Rng, dict: ^Fuzz_Dict, depth: int, allocator: mem.Allocator) -> Wire_Value {
	max_choice := 9 if depth < MAX_GEN_DEPTH else 6
	switch rng_index(rng, max_choice) {
	case 0:
		return _gen_string(rng, nil, dict, allocator)
	case 1:
		return _gen_int(rng, nil, dict)
	case 2:
		return _gen_float(rng, nil, dict)
	case 3:
		return Wire_Value{tag = .Bool, bool_val = rng_bool(rng)}
	case 4:
		return Wire_Value{tag = .Null}
	case 5:
		return Wire_Value{tag = .Undefined}
	case 6:
		return _gen_record(rng, nil, dict, depth + 1, allocator)
	case 7:
		return _gen_array(rng, nil, dict, depth + 1, false, allocator)
	case:
		return _gen_bytes(rng, nil, allocator)
	}
}

@(private = "file", require_results)
_gen_int :: proc(rng: ^Rng, schema: ^Fuzz_Schema, dict: ^Fuzz_Dict) -> Wire_Value {
	if schema != nil && schema.has_min && schema.has_max {
		lo := _safe_i64_from_f64(math.ceil(schema.min_val))
		hi := _safe_i64_from_f64(math.floor(schema.max_val))
		if hi < lo {
			hi = lo
		}
		if rng_chance(rng, 1, 5) {
			return Wire_Value{tag = .Int53, int_val = lo if rng_bool(rng) else hi}
		}
		if dict != nil && len(dict.numbers) > 0 && rng_chance(rng, 1, 4) {
			cand := _safe_i64_from_f64(dict.numbers[rng_index(rng, len(dict.numbers))])
			if cand >= lo && cand <= hi {
				return Wire_Value{tag = .Int53, int_val = cand}
			}
		}
		return Wire_Value{tag = .Int53, int_val = rng_int_range(rng, lo, hi)}
	}
	if dict != nil && len(dict.numbers) > 0 && rng_chance(rng, 1, 3) {
		dv := dict.numbers[rng_index(rng, len(dict.numbers))]
		return Wire_Value{tag = .Int53, int_val = _clamp_int(_safe_i64_from_f64(dv), schema)}
	}
	if rng_chance(rng, 1, 3) {
		iv := BOUNDARY_INTS[rng_index(rng, len(BOUNDARY_INTS))]
		return Wire_Value{tag = .Int53, int_val = _clamp_int(iv, schema)}
	}
	raw := rng_int_range(rng, -1000, 1000)
	return Wire_Value{tag = .Int53, int_val = _clamp_int(raw, schema)}
}

@(private = "file", require_results)
_gen_float :: proc(rng: ^Rng, schema: ^Fuzz_Schema, dict: ^Fuzz_Dict) -> Wire_Value {
	if schema != nil && schema.has_min && schema.has_max {
		u := rng_f64_unit(rng)
		v := schema.min_val + u * (schema.max_val - schema.min_val)
		return Wire_Value{tag = .Float64, float_val = _clamp_f64(v, schema)}
	}
	if dict != nil && len(dict.numbers) > 0 && rng_chance(rng, 1, 3) {
		dv := dict.numbers[rng_index(rng, len(dict.numbers))]
		return Wire_Value{tag = .Float64, float_val = _clamp_f64(dv, schema)}
	}
	if rng_chance(rng, 1, 4) {
		if schema == nil || (!schema.has_min && !schema.has_max) {
			switch rng_index(rng, 4) {
			case 0:
				return Wire_Value{tag = .Float64, float_val = math.nan_f64()}
			case 1:
				return Wire_Value{tag = .Float64, float_val = math.inf_f64(1)}
			case 2:
				return Wire_Value{tag = .Float64, float_val = math.inf_f64(-1)}
			case:
			}
		}
		fv := BOUNDARY_FLOATS[rng_index(rng, len(BOUNDARY_FLOATS))]
		return Wire_Value{tag = .Float64, float_val = _clamp_f64(fv, schema)}
	}
	v := (rng_f64_unit(rng) - 0.5) * 2000.0
	return Wire_Value{tag = .Float64, float_val = _clamp_f64(v, schema)}
}

@(private = "file", require_results)
_gen_string :: proc(rng: ^Rng, schema: ^Fuzz_Schema, dict: ^Fuzz_Dict, allocator: mem.Allocator) -> Wire_Value {
	if dict != nil && len(dict.pumps) > 0 && rng_chance(rng, 1, 8) {
		p := dict.pumps[rng_index(rng, len(dict.pumps))]
		return Wire_Value{tag = .String, str_val = _fit_string_bounds(p, schema, rng, allocator)}
	}
	if dict != nil && len(dict.strings) > 0 && rng_chance(rng, 2, 5) {
		ds := dict.strings[rng_index(rng, len(dict.strings))]
		return Wire_Value{tag = .String, str_val = _fit_string_bounds(ds, schema, rng, allocator)}
	}
	if rng_chance(rng, 1, 3) {
		bs := BOUNDARY_STRINGS[rng_index(rng, len(BOUNDARY_STRINGS))]
		return Wire_Value{tag = .String, str_val = _fit_string_bounds(bs, schema, rng, allocator)}
	}

	min_l, max_l := _effective_str_bounds(schema)
	target_max := min(max_l, min_l + 24)
	n := int(rng_int_range(rng, i64(min_l), i64(target_max)))
	if n == 0 {
		return Wire_Value{tag = .String}
	}
	buf, err := make([]u8, n, allocator)
	if err != .None {
		return Wire_Value{tag = .String}
	}
	for i in 0 ..< n {
		buf[i] = u8(0x20 + rng_index(rng, 95))
	}
	return Wire_Value{tag = .String, str_val = string(buf)}
}

@(private = "file", require_results)
_gen_bigint :: proc(rng: ^Rng, allocator: mem.Allocator) -> Wire_Value {
	INTERESTING := [6]string{"0", "1", "-1", "9007199254740993", "-9007199254740993", "18446744073709551616"}
	if rng_chance(rng, 1, 2) {
		s, _ := strings.clone(INTERESTING[rng_index(rng, len(INTERESTING))], allocator)
		return Wire_Value{tag = .BigInt, str_val = s}
	}
	num_buf: [32]u8 = ---
	v := rng_int_range(rng, -1_000_000, 1_000_000)
	s, _ := strings.clone(strconv.write_int(num_buf[:], v, 10), allocator)
	return Wire_Value{tag = .BigInt, str_val = s}
}

@(private = "file", require_results)
_gen_bytes :: proc(rng: ^Rng, schema: ^Fuzz_Schema, allocator: mem.Allocator) -> Wire_Value {
	min_l, max_l := _effective_str_bounds(schema)
	n := int(rng_int_range(rng, i64(min_l), i64(min(max_l, min_l + 32))))
	if n == 0 {
		return Wire_Value{tag = .Bytes}
	}
	buf, err := make([]u8, n, allocator)
	if err != .None {
		return Wire_Value{tag = .Bytes}
	}
	for i in 0 ..< n {
		buf[i] = rng_u8(rng)
	}
	return Wire_Value{tag = .Bytes, bytes_val = buf}
}

@(private = "file", require_results)
_gen_date :: proc(rng: ^Rng) -> Wire_Value {
	switch rng_index(rng, 5) {
	case 0:
		return Wire_Value{tag = .Date, float_val = 0}
	case 1:
		return Wire_Value{tag = .Date, float_val = math.nan_f64()}
	case 2:
		return Wire_Value{tag = .Date, float_val = 1700000000000.0}
	case 3:
		return Wire_Value{tag = .Date, float_val = -8640000000000000.0}
	case:
		return Wire_Value{tag = .Date, float_val = f64(rng_int_range(rng, 0, 2_000_000_000_000))}
	}
}

@(private = "file", require_results)
_gen_array :: proc(
	rng: ^Rng,
	schema: ^Fuzz_Schema,
	dict: ^Fuzz_Dict,
	depth: int,
	is_set: bool,
	allocator: mem.Allocator,
) -> Wire_Value {
	tag := Wire_Tag.Set if is_set else Wire_Tag.Array
	min_l, max_l := _effective_arr_bounds(schema)
	if depth >= MAX_GEN_DEPTH {
		max_l = min_l
	}
	n := int(rng_int_range(rng, i64(min_l), i64(min(max_l, min_l + 6))))
	if n == 0 {
		return Wire_Value{tag = tag}
	}
	elems, err := make([]Wire_Value, n, allocator)
	if err != .None {
		return Wire_Value{tag = tag}
	}
	elem_schema := schema.elem if schema != nil else nil
	for i in 0 ..< n {
		elems[i] = gen_value(rng, elem_schema, dict, depth + 1, allocator)
	}
	return Wire_Value{tag = tag, elems = elems}
}

@(private = "file", require_results)
_gen_object :: proc(
	rng: ^Rng,
	schema: ^Fuzz_Schema,
	dict: ^Fuzz_Dict,
	depth: int,
	allocator: mem.Allocator,
) -> Wire_Value {
	if schema == nil || len(schema.fields) == 0 {
		return _gen_record(rng, nil, dict, depth, allocator)
	}
	props, err := make([dynamic]Wire_Obj_Prop, 0, len(schema.fields), allocator)
	if err != .None {
		return Wire_Value{tag = .Object}
	}
	for f in schema.fields {
		if f.optional && (depth >= MAX_GEN_DEPTH || rng_chance(rng, 1, 3)) {
			continue
		}
		kc, kerr := strings.clone(f.name, allocator)
		if kerr != .None {
			continue
		}
		v := gen_value(rng, f.schema, dict, depth + 1, allocator)
		if _, aerr := append(&props, Wire_Obj_Prop{key = kc, val = v}); aerr != .None {
			delete(kc, allocator)
			wire_destroy_value(&v, allocator)
		}
	}
	// Avoid both empty-slice leak and len != cap sized-free mismatch (P0-12)!
	if len(props) == 0 {
		delete(props)
		return Wire_Value{tag = .Object}
	}
	shrink(&props)
	return Wire_Value{tag = .Object, props = props[:]}
}

@(private = "file", require_results)
_gen_record_key :: proc(
	rng: ^Rng,
	key_schema: ^Fuzz_Schema,
	dict: ^Fuzz_Dict,
	depth: int,
	allocator: mem.Allocator,
) -> string {
	if key_schema != nil && !_schema_accepts_string(key_schema) {
		kv := gen_value(rng, key_schema, dict, depth + 1, allocator)
		if kv.tag == .String {
			return kv.str_val
		}
		wire_destroy_value(&kv, allocator)
		fallback, _ := strings.clone("k", allocator)
		return fallback
	}
	if rng_chance(rng, 1, 4) {
		ks, _ := strings.clone(PROTO_POLLUTION_KEYS[rng_index(rng, len(PROTO_POLLUTION_KEYS))], allocator)
		return ks
	}
	if dict != nil && len(dict.strings) > 0 && rng_chance(rng, 1, 2) {
		ks, _ := strings.clone(dict.strings[rng_index(rng, len(dict.strings))], allocator)
		return ks
	}
	kv := _gen_string(rng, key_schema, dict, allocator)
	return kv.str_val
}

@(private = "file", require_results)
_gen_record :: proc(
	rng: ^Rng,
	schema: ^Fuzz_Schema,
	dict: ^Fuzz_Dict,
	depth: int,
	allocator: mem.Allocator,
) -> Wire_Value {
	max_n := 4
	if schema != nil && schema.has_max_len {
		max_n = min(max_n, max(0, schema.max_len))
	}
	if depth >= MAX_GEN_DEPTH || max_n <= 0 {
		return Wire_Value{tag = .Object}
	}
	n := int(rng_int_range(rng, 0, i64(max_n)))
	if n == 0 {
		return Wire_Value{tag = .Object}
	}
	props, err := make([]Wire_Obj_Prop, n, allocator)
	if err != .None {
		return Wire_Value{tag = .Object}
	}
	key_schema := schema.key_schema if schema != nil else nil
	val_schema := schema.val_schema if schema != nil else nil
	for i in 0 ..< n {
		props[i] = Wire_Obj_Prop{
			key = _gen_record_key(rng, key_schema, dict, depth, allocator),
			val = gen_value(rng, val_schema, dict, depth + 1, allocator),
		}
	}
	return Wire_Value{tag = .Object, props = props}
}

@(private = "file", require_results)
_gen_map :: proc(
	rng: ^Rng,
	schema: ^Fuzz_Schema,
	dict: ^Fuzz_Dict,
	depth: int,
	allocator: mem.Allocator,
) -> Wire_Value {
	max_n := 4
	if schema != nil && schema.has_max_len {
		max_n = min(max_n, max(0, schema.max_len))
	}
	if depth >= MAX_GEN_DEPTH || max_n <= 0 {
		return Wire_Value{tag = .Map}
	}
	n := int(rng_int_range(rng, 0, i64(max_n)))
	if n == 0 {
		return Wire_Value{tag = .Map}
	}
	entries, err := make([]Wire_Map_Entry, n, allocator)
	if err != .None {
		return Wire_Value{tag = .Map}
	}
	ks := schema.key_schema if schema != nil else nil
	vs := schema.val_schema if schema != nil else nil
	for i in 0 ..< n {
		entries[i] = Wire_Map_Entry{
			key = gen_value(rng, ks, dict, depth + 1, allocator),
			val = gen_value(rng, vs, dict, depth + 1, allocator),
		}
	}
	return Wire_Value{tag = .Map, entries = entries}
}

// Generate an argument tuple matching `params`.
@(require_results)
gen_args :: proc(
	rng: ^Rng,
	params: []^Fuzz_Schema,
	dict: ^Fuzz_Dict,
	allocator: mem.Allocator,
) -> []Wire_Value {
	if len(params) == 0 {
		return nil
	}
	args, err := make([]Wire_Value, len(params), allocator)
	if err != .None {
		return nil
	}
	for p, i in params {
		if p != nil && p.optional && rng_chance(rng, 1, 6) {
			args[i] = Wire_Value{tag = .Undefined}
		} else {
			args[i] = gen_value(rng, p, dict, 0, allocator)
		}
	}
	return args
}

// =============================================================================
// Initial Deterministic Seed Bank (ReDoS pumps + Dictionary + Proto Pollution)
// =============================================================================

@(private = "file", require_results)
_schema_accepts_string :: proc(s: ^Fuzz_Schema) -> bool {
	if s == nil {
		return true
	}
	#partial switch s.kind {
	case .String, .Any, .Unknown:
		return true
	case .Optional, .Nullable:
		return _schema_accepts_string(s.elem)
	case .Union:
		for v in s.variants {
			if _schema_accepts_string(v) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_schema_accepts_bool_true :: proc(s: ^Fuzz_Schema, depth: int = 0) -> bool {
	if s == nil {
		return true
	}
	if depth > 8 {
		return false
	}
	#partial switch s.kind {
	case .Any, .Unknown, .Boolean:
		return true
	case .Literal_Bool:
		return s.lit_bool
	case .Optional, .Nullable:
		return _schema_accepts_bool_true(s.elem, depth + 1)
	case .Union:
		for v in s.variants {
			if _schema_accepts_bool_true(v, depth + 1) {
				return true
			}
		}
	}
	return false
}

// Return true ONLY when `s` accepts an arbitrary object payload such as `{ "polluted": true }`.
@(private = "package", require_results)
_schema_accepts_object_payload :: proc(s: ^Fuzz_Schema, depth: int = 0) -> bool {
	if s == nil {
		return true
	}
	if depth > 8 {
		return false
	}
	#partial switch s.kind {
	case .Any, .Unknown:
		return true
	case .Record:
		if s.has_max_len && s.max_len == 0 {
			return false
		}
		if s.key_schema != nil && !_schema_accepts_string(s.key_schema) {
			return false
		}
		return _schema_accepts_bool_true(s.val_schema, depth + 1)
	case .Object:
		return len(s.fields) == 0
	case .Optional, .Nullable:
		return _schema_accepts_object_payload(s.elem, depth + 1)
	case .Union:
		for v in s.variants {
			if _schema_accepts_object_payload(v, depth + 1) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_schema_is_unconstrained_object :: proc(s: ^Fuzz_Schema, depth: int = 0) -> bool {
	if s == nil {
		return true
	}
	if depth > 8 {
		return false
	}
	#partial switch s.kind {
	case .Any, .Unknown:
		return true
	case .Record:
		if s.has_max_len && s.max_len == 0 {
			return false
		}
		if s.key_schema != nil && !_schema_accepts_string(s.key_schema) {
			return false
		}
		return _schema_accepts_object_payload(s.val_schema, depth + 1)
	case .Object:
		return len(s.fields) == 0
	case .Optional, .Nullable:
		return _schema_is_unconstrained_object(s.elem, depth + 1)
	case .Union:
		for v in s.variants {
			if _schema_is_unconstrained_object(v, depth + 1) {
				return true
			}
		}
	}
	return false
}

// Find a typed `.Record` whose values do NOT accept arbitrary object payloads (e.g. `Record<string, number>`).
@(private = "file", require_results)
_schema_typed_record :: proc(s: ^Fuzz_Schema, depth: int = 0) -> ^Fuzz_Schema {
	if s == nil || depth > 8 {
		return nil
	}
	#partial switch s.kind {
	case .Record:
		if s.has_max_len && s.max_len == 0 {
			return nil
		}
		if s.key_schema != nil && !_schema_accepts_string(s.key_schema) {
			return nil
		}
		if !_schema_accepts_object_payload(s.val_schema, depth + 1) {
			return s
		}
	case .Optional, .Nullable:
		return _schema_typed_record(s.elem, depth + 1)
	case .Union:
		for v in s.variants {
			if rec := _schema_typed_record(v, depth + 1); rec != nil {
				return rec
			}
		}
	}
	return nil
}

@(private = "file", require_results)
_schema_fixed_object :: proc(s: ^Fuzz_Schema) -> ^Fuzz_Schema {
	if s == nil {
		return nil
	}
	#partial switch s.kind {
	case .Object:
		if len(s.fields) > 0 {
			return s
		}
	case .Optional, .Nullable:
		return _schema_fixed_object(s.elem)
	case .Union:
		for v in s.variants {
			if fo := _schema_fixed_object(v); fo != nil {
				return fo
			}
		}
	}
	return nil
}

@(private = "file")
_push_encoded_args :: proc(out: ^[dynamic][]u8, args: []Wire_Value, allocator: mem.Allocator) {
	buf, berr := make([dynamic]u8, 0, 64, allocator)
	if berr != .None {
		return
	}
	if wire_encode_args(args, &buf) != .None {
		delete(buf)
		return
	}
	// Exact capacity before slicing so delete(slice, allocator) matches alloc size (P0-12).
	shrink(&buf)
	if _, aerr := append(out, buf[:]); aerr != .None {
		delete(buf)
	}
}

// Synthesize high-signal initial seeds: ReDoS pumps, dictionary tokens, schema-respecting proto probes, and boundaries.
@(require_results)
build_initial_seeds :: proc(
	rng: ^Rng,
	params: []^Fuzz_Schema,
	dict: ^Fuzz_Dict,
	allocator: mem.Allocator,
) -> [dynamic][]u8 {
	seeds, err := make([dynamic][]u8, 0, 32, allocator)
	if err != .None {
		return seeds
	}

	// 1. Always inject synthesized ReDoS pumps first for every string-accepting parameter!
	if dict != nil {
		for pump in dict.pumps {
			for p, pi in params {
				if !_schema_accepts_string(p) {
					continue
				}
				args := gen_args(rng, params, dict, allocator)
				if len(args) == len(params) {
					wire_destroy_value(&args[pi], allocator)
					args[pi] = Wire_Value{tag = .String, str_val = _fit_string_bounds(pump, p, rng, allocator)}
					_push_encoded_args(&seeds, args, allocator)
					wire_destroy_args(args, allocator)
				}
			}
		}
	}

	// 2. Schema-respecting prototype pollution probes (P0-13 + Study 3 P0):
	//    - Unconstrained Any/Unknown/empty Object or Record whose value accepts objects: emit { "__proto__": { "polluted": true } }
	//    - Primitive-valued Record (e.g. Record<string, string> / Record<string, number>): emit schema-valid { "__proto__": <val_schema> }
	//    - Fixed typed Object with fields: keep ALL required fields and append "__proto__" as an extra property!
	for p, pi in params {
		if _schema_is_unconstrained_object(p) {
			args := gen_args(rng, params, dict, allocator)
			if len(args) == len(params) {
				inner_props, ierr := make([]Wire_Obj_Prop, 1, allocator)
				outer_props, oerr := make([]Wire_Obj_Prop, 1, allocator)
				if ierr == .None && oerr == .None {
					k_in, _ := strings.clone("polluted", allocator)
					k_out, _ := strings.clone("__proto__", allocator)
					inner_props[0] = Wire_Obj_Prop{key = k_in, val = Wire_Value{tag = .Bool, bool_val = true}}
					outer_props[0] = Wire_Obj_Prop{key = k_out, val = Wire_Value{tag = .Object, props = inner_props}}
					wire_destroy_value(&args[pi], allocator)
					args[pi] = Wire_Value{tag = .Object, props = outer_props}
					_push_encoded_args(&seeds, args, allocator)
				} else {
					delete(inner_props, allocator)
					delete(outer_props, allocator)
				}
				wire_destroy_args(args, allocator)
			}
		} else if typed_rec := _schema_typed_record(p); typed_rec != nil {
			args := gen_args(rng, params, dict, allocator)
			if len(args) == len(params) {
				outer_props, oerr := make([]Wire_Obj_Prop, 1, allocator)
				if oerr == .None {
					k_out, _ := strings.clone("__proto__", allocator)
					outer_props[0] = Wire_Obj_Prop{
						key = k_out,
						val = gen_value(rng, typed_rec.val_schema, dict, 0, allocator),
					}
					wire_destroy_value(&args[pi], allocator)
					args[pi] = Wire_Value{tag = .Object, props = outer_props}
					_push_encoded_args(&seeds, args, allocator)
				}
				wire_destroy_args(args, allocator)
			}
		} else if fixed_obj := _schema_fixed_object(p); fixed_obj != nil {
			args := gen_args(rng, params, dict, allocator)
			if len(args) == len(params) {
				base_obj := _gen_object(rng, fixed_obj, dict, 0, allocator)
				inner_props, ierr := make([]Wire_Obj_Prop, 1, allocator)
				ext_props, eerr := make([]Wire_Obj_Prop, len(base_obj.props) + 1, allocator)
				if ierr == .None && eerr == .None {
					copy(ext_props[:len(base_obj.props)], base_obj.props)
					delete(base_obj.props, allocator)
					k_in, _ := strings.clone("polluted", allocator)
					k_out, _ := strings.clone("__proto__", allocator)
					inner_props[0] = Wire_Obj_Prop{key = k_in, val = Wire_Value{tag = .Bool, bool_val = true}}
					ext_props[len(ext_props) - 1] = Wire_Obj_Prop{
						key = k_out,
						val = Wire_Value{tag = .Object, props = inner_props},
					}
					wire_destroy_value(&args[pi], allocator)
					args[pi] = Wire_Value{tag = .Object, props = ext_props}
					_push_encoded_args(&seeds, args, allocator)
				} else {
					wire_destroy_value(&base_obj, allocator)
					delete(inner_props, allocator)
					delete(ext_props, allocator)
				}
				wire_destroy_args(args, allocator)
			}
		} else if _schema_accepts_string(p) {
			for pk in PROTO_POLLUTION_KEYS {
				args := gen_args(rng, params, dict, allocator)
				if len(args) == len(params) {
					wire_destroy_value(&args[pi], allocator)
					args[pi] = Wire_Value{tag = .String, str_val = _fit_string_bounds(pk, p, rng, allocator)}
					_push_encoded_args(&seeds, args, allocator)
					wire_destroy_args(args, allocator)
				}
			}
		}
	}

	// 3. Dictionary string tokens on string params (up to first 24 tokens).
	if dict != nil {
		limit := min(len(dict.strings), 24)
		for si in 0 ..< limit {
			tok := dict.strings[si]
			for p, pi in params {
				if !_schema_accepts_string(p) {
					continue
				}
				args := gen_args(rng, params, dict, allocator)
				if len(args) == len(params) {
					wire_destroy_value(&args[pi], allocator)
					args[pi] = Wire_Value{tag = .String, str_val = _fit_string_bounds(tok, p, rng, allocator)}
					_push_encoded_args(&seeds, args, allocator)
					wire_destroy_args(args, allocator)
				}
			}
		}
	}

	// 4. General diverse boundary/random seeds.
	for _ in 0 ..< 16 {
		args := gen_args(rng, params, dict, allocator)
		_push_encoded_args(&seeds, args, allocator)
		wire_destroy_args(args, allocator)
	}

	return seeds
}

// =============================================================================
// Structure-Aware Mutators & 2-Parent Crossover
// =============================================================================

// Mutate a cloned argument list in-place according to parameter schemas and dictionary.
@(require_results)
mutate_args :: proc(
	rng: ^Rng,
	base: []Wire_Value,
	params: []^Fuzz_Schema,
	dict: ^Fuzz_Dict,
	allocator: mem.Allocator,
) -> []Wire_Value {
	if len(base) == 0 {
		return gen_args(rng, params, dict, allocator)
	}
	out, err := wire_clone_args(base, allocator)
	if err != .None {
		return nil
	}
	steps := 1 + rng_index(rng, 3)
	for _ in 0 ..< steps {
		idx := rng_index(rng, len(out))
		schema := params[idx] if idx < len(params) else nil
		_mutate_value(rng, &out[idx], schema, dict, 0, allocator)
	}
	return out
}

@(private = "file")
_mutate_value :: proc(
	rng: ^Rng,
	v: ^Wire_Value,
	schema: ^Fuzz_Schema,
	dict: ^Fuzz_Dict,
	depth: int,
	allocator: mem.Allocator,
) {
	if v == nil || depth > MAX_GEN_DEPTH {
		return
	}

	// Strictly enforce immutable literals and dispatch unions through matched variant (P0-14)!
	if schema != nil {
		#partial switch schema.kind {
		case .Literal_String, .Literal_Number, .Literal_Bool, .Undefined, .Null:
			return
		case .Optional:
			if rng_chance(rng, 1, 6) {
				wire_destroy_value(v, allocator)
				v^ = Wire_Value{tag = .Undefined}
				return
			}
			if v.tag == .Undefined {
				v^ = gen_value(rng, schema.elem, dict, depth + 1, allocator)
				return
			}
			_mutate_value(rng, v, schema.elem, dict, depth + 1, allocator)
			return
		case .Nullable:
			if rng_chance(rng, 1, 6) {
				wire_destroy_value(v, allocator)
				v^ = Wire_Value{tag = .Null}
				return
			}
			if v.tag == .Null {
				v^ = gen_value(rng, schema.elem, dict, depth + 1, allocator)
				return
			}
			_mutate_value(rng, v, schema.elem, dict, depth + 1, allocator)
			return
		case .Union:
			if len(schema.variants) == 0 {
				return
			}
			if rng_chance(rng, 1, 3) {
				wire_destroy_value(v, allocator)
				pick := schema.variants[rng_index(rng, len(schema.variants))]
				v^ = gen_value(rng, pick, dict, depth + 1, allocator)
				return
			}
			matched := _match_union_variant(v^, schema)
			_mutate_value(rng, v, matched, dict, depth + 1, allocator)
			return
		}
	}

	// Occasional complete regeneration respecting schema.
	if rng_chance(rng, 1, 10) {
		wire_destroy_value(v, allocator)
		v^ = gen_value(rng, schema, dict, depth, allocator)
		return
	}

	switch v.tag {
	case .Undefined, .Null:
		if schema != nil && schema.kind != .Undefined && schema.kind != .Null {
			v^ = gen_value(rng, schema, dict, depth, allocator)
		}
	case .Bool:
		v.bool_val = !v.bool_val
	case .Int53:
		_mutate_int(rng, v, schema, dict)
	case .Float64:
		_mutate_float(rng, v, schema, dict)
	case .String:
		_mutate_string(rng, v, schema, dict, allocator)
	case .BigInt:
		wire_destroy_value(v, allocator)
		v^ = _gen_bigint(rng, allocator)
	case .Bytes:
		_mutate_bytes(rng, v, schema, allocator)
	case .Date:
		switch rng_index(rng, 3) {
		case 0:
			v.float_val += f64(rng_int_range(rng, -86_400_000, 86_400_000))
		case 1:
			v.float_val = 0
		case:
			v.float_val = math.nan_f64()
		}
	case .Array, .Set:
		_mutate_array(rng, v, schema, dict, depth, allocator)
	case .Object:
		_mutate_object(rng, v, schema, dict, depth, allocator)
	case .Map:
		_mutate_map(rng, v, schema, dict, depth, allocator)
	}
}

@(private = "file")
_mutate_int :: proc(rng: ^Rng, v: ^Wire_Value, schema: ^Fuzz_Schema, dict: ^Fuzz_Dict) {
	switch rng_index(rng, 7) {
	case 0:
		delta := rng_int_range(rng, -8, 8)
		v.int_val = _clamp_int(v.int_val + delta, schema)
	case 1:
		delta := rng_int_range(rng, -256, 256)
		v.int_val = _clamp_int(v.int_val + delta, schema)
	case 2:
		bit := u64(1) << u64(rng_index(rng, 31))
		v.int_val = _clamp_int(i64(u64(v.int_val) ~ bit), schema)
	case 3:
		v.int_val = _clamp_int(-v.int_val, schema)
	case 4:
		v.int_val = _clamp_int(v.int_val * 2, schema)
	case 5:
		if dict != nil && len(dict.numbers) > 0 {
			dv := dict.numbers[rng_index(rng, len(dict.numbers))]
			v.int_val = _clamp_int(_safe_i64_from_f64(dv), schema)
		} else {
			v.int_val = _clamp_int(BOUNDARY_INTS[rng_index(rng, len(BOUNDARY_INTS))], schema)
		}
	case:
		v.int_val = _clamp_int(BOUNDARY_INTS[rng_index(rng, len(BOUNDARY_INTS))], schema)
	}
}

@(private = "file")
_mutate_float :: proc(rng: ^Rng, v: ^Wire_Value, schema: ^Fuzz_Schema, dict: ^Fuzz_Dict) {
	if math.is_nan(v.float_val) || math.is_inf(v.float_val, 0) {
		v^ = _gen_float(rng, schema, dict)
		return
	}
	switch rng_index(rng, 5) {
	case 0:
		v.float_val = _clamp_f64(v.float_val + (rng_f64_unit(rng) - 0.5) * 10.0, schema)
	case 1:
		v.float_val = _clamp_f64(v.float_val * 2.0, schema)
	case 2:
		v.float_val = _clamp_f64(-v.float_val, schema)
	case 3:
		if dict != nil && len(dict.numbers) > 0 {
			v.float_val = _clamp_f64(dict.numbers[rng_index(rng, len(dict.numbers))], schema)
		}
	case:
		v^ = _gen_float(rng, schema, dict)
	}
}

@(private = "file")
_mutate_string :: proc(
	rng: ^Rng,
	v: ^Wire_Value,
	schema: ^Fuzz_Schema,
	dict: ^Fuzz_Dict,
	allocator: mem.Allocator,
) {
	min_l, max_l := _effective_str_bounds(schema)
	cur := v.str_val

	switch rng_index(rng, 9) {
	case 0:
		if dict != nil && len(dict.pumps) > 0 && rng_chance(rng, 1, 4) {
			p := dict.pumps[rng_index(rng, len(dict.pumps))]
			next := _fit_string_bounds(p, schema, rng, allocator)
			delete(v.str_val, allocator)
			v.str_val = next
			return
		}
		if dict != nil && len(dict.strings) > 0 {
			tok := dict.strings[rng_index(rng, len(dict.strings))]
			next := _fit_string_bounds(tok, schema, rng, allocator)
			delete(v.str_val, allocator)
			v.str_val = next
			return
		}
	case 1:
		if dict != nil && len(dict.strings) > 0 {
			tok := dict.strings[rng_index(rng, len(dict.strings))]
			// Favor boundary concatenation (append/prepend) half the time for protocol/prefix parsers.
			pos: int
			switch rng_index(rng, 4) {
			case 0:
				pos = len(cur)
			case 1:
				pos = 0
			case:
				pos = rng_index(rng, len(cur) + 1)
			}
			buf, err := make([dynamic]u8, 0, len(cur) + len(tok), allocator)
			if err == .None {
				_, _ = append(&buf, cur[:pos])
				_, _ = append(&buf, tok)
				_, _ = append(&buf, cur[pos:])
				next := _fit_string_bounds(string(buf[:]), schema, rng, allocator)
				delete(buf)
				delete(v.str_val, allocator)
				v.str_val = next
				return
			}
		}
	case 2:
		if len(cur) > 0 {
			buf, err := make([]u8, len(cur), allocator)
			if err == .None {
				copy(buf, cur)
				pos := rng_index(rng, len(buf))
				buf[pos] = u8(0x20 + rng_index(rng, 95))
				delete(v.str_val, allocator)
				v.str_val = string(buf)
				return
			}
		}
	case 3:
		if len(cur) < max_l {
			pos := rng_index(rng, len(cur) + 1)
			buf, err := make([]u8, len(cur) + 1, allocator)
			if err == .None {
				copy(buf[:pos], cur[:pos])
				buf[pos] = u8(0x20 + rng_index(rng, 95))
				copy(buf[pos + 1:], cur[pos:])
				delete(v.str_val, allocator)
				v.str_val = string(buf)
				return
			}
		}
	case 4:
		if len(cur) > min_l {
			del_len := 1 + rng_index(rng, min(4, len(cur) - min_l))
			pos := rng_index(rng, len(cur) - del_len + 1)
			buf, err := make([]u8, len(cur) - del_len, allocator)
			if err == .None {
				copy(buf[:pos], cur[:pos])
				copy(buf[pos:], cur[pos + del_len:])
				delete(v.str_val, allocator)
				v.str_val = string(buf)
				return
			}
		}
	case 5:
		if len(cur) > 0 && len(cur) < max_l {
			reps := 2 + rng_index(rng, 6)
			sub_len := min(len(cur), 4)
			start := rng_index(rng, len(cur) - sub_len + 1)
			sub := cur[start:start + sub_len]
			buf, err := make([dynamic]u8, 0, min(max_l, len(cur) + sub_len * reps + 1), allocator)
			if err == .None {
				_, _ = append(&buf, cur[:start])
				for _ in 0 ..< reps {
					_, _ = append(&buf, sub)
				}
				_, _ = append(&buf, cur[start + sub_len:])
				next := _fit_string_bounds(string(buf[:]), schema, rng, allocator)
				delete(buf)
				delete(v.str_val, allocator)
				v.str_val = next
				return
			}
		}
	case 6:
		if len(cur) > 0 {
			buf, err := make([]u8, len(cur), allocator)
			if err == .None {
				copy(buf, cur)
				pos := rng_index(rng, len(buf))
				c := buf[pos]
				if c >= 'a' && c <= 'z' {
					buf[pos] = c - 32
				} else if c >= 'A' && c <= 'Z' {
					buf[pos] = c + 32
				}
				delete(v.str_val, allocator)
				v.str_val = string(buf)
				return
			}
		}
	case 7:
		bs := BOUNDARY_STRINGS[rng_index(rng, len(BOUNDARY_STRINGS))]
		next := _fit_string_bounds(bs, schema, rng, allocator)
		delete(v.str_val, allocator)
		v.str_val = next
		return
	case:
		next := _gen_string(rng, schema, dict, allocator)
		delete(v.str_val, allocator)
		v^ = next
		return
	}
}

@(private = "file")
_mutate_bytes :: proc(rng: ^Rng, v: ^Wire_Value, schema: ^Fuzz_Schema, allocator: mem.Allocator) {
	min_l, max_l := _effective_str_bounds(schema)
	cur := v.bytes_val
	switch rng_index(rng, 3) {
	case 0:
		if len(cur) > 0 {
			pos := rng_index(rng, len(cur))
			cur[pos] ~= u8(1) << u8(rng_index(rng, 8))
			return
		}
	case 1:
		if len(cur) < max_l {
			next, err := make([]u8, len(cur) + 1, allocator)
			if err == .None {
				copy(next, cur)
				next[len(cur)] = rng_u8(rng)
				delete(v.bytes_val, allocator)
				v.bytes_val = next
				return
			}
		}
	case:
		if len(cur) > min_l && len(cur) > 0 {
			pos := rng_index(rng, len(cur))
			next, err := make([]u8, len(cur) - 1, allocator)
			if err == .None {
				copy(next[:pos], cur[:pos])
				copy(next[pos:], cur[pos + 1:])
				delete(v.bytes_val, allocator)
				v.bytes_val = next
				return
			}
		}
	}
}

@(private = "file")
_mutate_array :: proc(
	rng: ^Rng,
	v: ^Wire_Value,
	schema: ^Fuzz_Schema,
	dict: ^Fuzz_Dict,
	depth: int,
	allocator: mem.Allocator,
) {
	if schema != nil && schema.kind == .Tuple {
		if len(v.elems) > 0 {
			i := rng_index(rng, len(v.elems))
			slot_schema := schema.variants[i] if i < len(schema.variants) else nil
			_mutate_value(rng, &v.elems[i], slot_schema, dict, depth + 1, allocator)
		}
		return
	}

	min_l, max_l := _effective_arr_bounds(schema)
	elem_schema := schema.elem if schema != nil else nil

	switch rng_index(rng, 4) {
	case 0:
		if len(v.elems) > 0 {
			i := rng_index(rng, len(v.elems))
			_mutate_value(rng, &v.elems[i], elem_schema, dict, depth + 1, allocator)
			return
		}
	case 1:
		if len(v.elems) < max_l {
			next, err := make([]Wire_Value, len(v.elems) + 1, allocator)
			if err == .None {
				copy(next, v.elems)
				next[len(v.elems)] = gen_value(rng, elem_schema, dict, depth + 1, allocator)
				delete(v.elems, allocator)
				v.elems = next
				return
			}
		}
	case 2:
		if len(v.elems) > min_l && len(v.elems) > 0 {
			pos := rng_index(rng, len(v.elems))
			wire_destroy_value(&v.elems[pos], allocator)
			next, err := make([]Wire_Value, len(v.elems) - 1, allocator)
			if err == .None {
				copy(next[:pos], v.elems[:pos])
				copy(next[pos:], v.elems[pos + 1:])
				delete(v.elems, allocator)
				v.elems = next
				return
			}
		}
	case:
		if len(v.elems) >= 2 {
			a := rng_index(rng, len(v.elems))
			b := rng_index(rng, len(v.elems))
			v.elems[a], v.elems[b] = v.elems[b], v.elems[a]
		}
	}
}

@(private = "file")
_mutate_object :: proc(
	rng: ^Rng,
	v: ^Wire_Value,
	schema: ^Fuzz_Schema,
	dict: ^Fuzz_Dict,
	depth: int,
	allocator: mem.Allocator,
) {
	is_fixed_obj := schema != nil && schema.kind == .Object && len(schema.fields) > 0
	if is_fixed_obj {
		if len(v.props) > 0 {
			pi := rng_index(rng, len(v.props))
			var_schema: ^Fuzz_Schema = nil
			for f in schema.fields {
				if f.name == v.props[pi].key {
					var_schema = f.schema
					break
				}
			}
			_mutate_value(rng, &v.props[pi].val, var_schema, dict, depth + 1, allocator)
		}
		return
	}

	max_props := 8
	if schema != nil && schema.has_max_len {
		max_props = min(max_props, max(0, schema.max_len))
	}
	if max_props == 0 {
		for &p in v.props {
			delete(p.key, allocator)
			wire_destroy_value(&p.val, allocator)
		}
		delete(v.props, allocator)
		v.props = nil
		return
	}

	key_schema := schema.key_schema if schema != nil else nil
	val_schema := schema.val_schema if schema != nil else nil
	switch rng_index(rng, 3) {
	case 0:
		if len(v.props) > 0 {
			pi := rng_index(rng, len(v.props))
			_mutate_value(rng, &v.props[pi].val, val_schema, dict, depth + 1, allocator)
			return
		}
	case 1:
		if len(v.props) < max_props {
			next, err := make([]Wire_Obj_Prop, len(v.props) + 1, allocator)
			if err == .None {
				copy(next, v.props)
				next[len(v.props)] = Wire_Obj_Prop{
					key = _gen_record_key(rng, key_schema, dict, depth, allocator),
					val = gen_value(rng, val_schema, dict, depth + 1, allocator),
				}
				delete(v.props, allocator)
				v.props = next
				return
			}
		}
	case:
		if len(v.props) > 0 {
			pos := rng_index(rng, len(v.props))
			delete(v.props[pos].key, allocator)
			wire_destroy_value(&v.props[pos].val, allocator)
			next, err := make([]Wire_Obj_Prop, len(v.props) - 1, allocator)
			if err == .None {
				copy(next[:pos], v.props[:pos])
				copy(next[pos:], v.props[pos + 1:])
				delete(v.props, allocator)
				v.props = next
				return
			}
		}
	}
}

@(private = "file")
_mutate_map :: proc(
	rng: ^Rng,
	v: ^Wire_Value,
	schema: ^Fuzz_Schema,
	dict: ^Fuzz_Dict,
	depth: int,
	allocator: mem.Allocator,
) {
	max_entries := 8
	if schema != nil && schema.has_max_len {
		max_entries = min(max_entries, max(0, schema.max_len))
	}
	if max_entries == 0 {
		for &ent in v.entries {
			wire_destroy_value(&ent.key, allocator)
			wire_destroy_value(&ent.val, allocator)
		}
		delete(v.entries, allocator)
		v.entries = nil
		return
	}
	ks := schema.key_schema if schema != nil else nil
	vs := schema.val_schema if schema != nil else nil
	switch rng_index(rng, 3) {
	case 0:
		if len(v.entries) > 0 {
			i := rng_index(rng, len(v.entries))
			_mutate_value(rng, &v.entries[i].val, vs, dict, depth + 1, allocator)
		}
	case 1:
		if len(v.entries) < max_entries {
			next, err := make([]Wire_Map_Entry, len(v.entries) + 1, allocator)
			if err == .None {
				copy(next, v.entries)
				next[len(v.entries)] = Wire_Map_Entry{
					key = gen_value(rng, ks, dict, depth + 1, allocator),
					val = gen_value(rng, vs, dict, depth + 1, allocator),
				}
				delete(v.entries, allocator)
				v.entries = next
			}
		}
	case:
		if len(v.entries) > 0 {
			pos := rng_index(rng, len(v.entries))
			wire_destroy_value(&v.entries[pos].key, allocator)
			wire_destroy_value(&v.entries[pos].val, allocator)
			next, err := make([]Wire_Map_Entry, len(v.entries) - 1, allocator)
			if err == .None {
				copy(next[:pos], v.entries[:pos])
				copy(next[pos:], v.entries[pos + 1:])
				delete(v.entries, allocator)
				v.entries = next
			}
		}
	}
}

// 2-parent structural crossover combining arguments / splicing general strings (never corrupting literal/enum unions!).
@(require_results)
crossover_args :: proc(
	rng: ^Rng,
	a: []Wire_Value,
	b: []Wire_Value,
	params: []^Fuzz_Schema,
	allocator: mem.Allocator,
) -> []Wire_Value {
	n := min(len(a), len(b))
	if n == 0 {
		out, _ := wire_clone_args(a, allocator)
		return out
	}
	out, err := make([]Wire_Value, n, allocator)
	if err != .None {
		return nil
	}
	for i in 0 ..< n {
		schema := params[i] if i < len(params) else nil
		can_splice_str := schema == nil || schema.kind == .String || schema.kind == .Any || schema.kind == .Unknown
		if can_splice_str && a[i].tag == .String && b[i].tag == .String && len(a[i].str_val) > 0 && len(b[i].str_val) > 0 && rng_bool(rng) {
			cut_a := rng_index(rng, len(a[i].str_val) + 1)
			cut_b := rng_index(rng, len(b[i].str_val) + 1)
			buf, berr := make([dynamic]u8, 0, cut_a + (len(b[i].str_val) - cut_b), allocator)
			if berr == .None {
				_, _ = append(&buf, a[i].str_val[:cut_a])
				_, _ = append(&buf, b[i].str_val[cut_b:])
				spliced := _fit_string_bounds(string(buf[:]), schema, rng, allocator)
				delete(buf)
				out[i] = Wire_Value{tag = .String, str_val = spliced}
				continue
			}
		}
		src := a[i] if rng_bool(rng) else b[i]
		cloned, cerr := wire_clone_value(src, allocator)
		if cerr == .None {
			out[i] = cloned
		}
	}
	return out
}
