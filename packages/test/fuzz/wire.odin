#+vet explicit-allocators
package fuzz

import "core:encoding/endian"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

// Hard bounds protecting wire decoding against malformed or adversarial payloads.
MAX_WIRE_DEPTH :: 32
MAX_WIRE_ELEMS :: 65536
MAX_WIRE_BYTES :: 16 * 1024 * 1024 // 16 MiB

// Compact binary wire value tags shared identically with worker_js.odin.
Wire_Tag :: enum u8 {
	Undefined = 0,
	Null      = 1,
	Bool      = 2,
	Int53     = 3,
	Float64   = 4,
	String    = 5,
	Bytes     = 6,
	Array     = 7,
	Object    = 8,
	Map       = 9,
	Set       = 10,
	Date      = 11,
	BigInt    = 12,
}

Wire_Obj_Prop :: struct {
	key: string,
	val: Wire_Value,
}

Wire_Map_Entry :: struct {
	key: Wire_Value,
	val: Wire_Value,
}

Wire_Value :: struct {
	tag:       Wire_Tag,
	bool_val:  bool,
	int_val:   i64,
	float_val: f64,
	str_val:   string,         // owned when .String or .BigInt
	bytes_val: []u8,           // owned when .Bytes
	elems:     []Wire_Value,   // owned when .Array or .Set
	props:     []Wire_Obj_Prop, // owned when .Object
	entries:   []Wire_Map_Entry, // owned when .Map
}

// Recursively free all memory owned by a single Wire_Value.
wire_destroy_value :: proc(v: ^Wire_Value, allocator: mem.Allocator) {
	if v == nil {
		return
	}
	#partial switch v.tag {
	case .String, .BigInt:
		if len(v.str_val) > 0 {
			delete(v.str_val, allocator)
		}
	case .Bytes:
		if len(v.bytes_val) > 0 {
			delete(v.bytes_val, allocator)
		}
	case .Array, .Set:
		for &e in v.elems {
			wire_destroy_value(&e, allocator)
		}
		if len(v.elems) > 0 {
			delete(v.elems, allocator)
		}
	case .Object:
		for &p in v.props {
			if len(p.key) > 0 {
				delete(p.key, allocator)
			}
			wire_destroy_value(&p.val, allocator)
		}
		if len(v.props) > 0 {
			delete(v.props, allocator)
		}
	case .Map:
		for &ent in v.entries {
			wire_destroy_value(&ent.key, allocator)
			wire_destroy_value(&ent.val, allocator)
		}
		if len(v.entries) > 0 {
			delete(v.entries, allocator)
		}
	}
	v^ = {}
}

// Destroy a slice of argument Wire_Values and free the slice itself.
wire_destroy_args :: proc(args: []Wire_Value, allocator: mem.Allocator) {
	if len(args) == 0 {
		return
	}
	for i in 0 ..< len(args) {
		wire_destroy_value(&args[i], allocator)
	}
	delete(args, allocator)
}

// Deep-clone a single Wire_Value onto `allocator`.
@(require_results)
wire_clone_value :: proc(v: Wire_Value, allocator: mem.Allocator) -> (Wire_Value, mem.Allocator_Error) {
	out := Wire_Value{
		tag       = v.tag,
		bool_val  = v.bool_val,
		int_val   = v.int_val,
		float_val = v.float_val,
	}
	#partial switch v.tag {
	case .String, .BigInt:
		if len(v.str_val) > 0 {
			s, err := strings.clone(v.str_val, allocator)
			if err != .None {
				return {}, err
			}
			out.str_val = s
		}
	case .Bytes:
		if len(v.bytes_val) > 0 {
			b, err := make([]u8, len(v.bytes_val), allocator)
			if err != .None {
				return {}, err
			}
			copy(b, v.bytes_val)
			out.bytes_val = b
		}
	case .Array, .Set:
		if len(v.elems) > 0 {
			elems, err := make([]Wire_Value, len(v.elems), allocator)
			if err != .None {
				return {}, err
			}
			for e, i in v.elems {
				ce, cerr := wire_clone_value(e, allocator)
				if cerr != .None {
					for j in 0 ..< i {
						wire_destroy_value(&elems[j], allocator)
					}
					delete(elems, allocator)
					return {}, cerr
				}
				elems[i] = ce
			}
			out.elems = elems
		}
	case .Object:
		if len(v.props) > 0 {
			props, err := make([]Wire_Obj_Prop, len(v.props), allocator)
			if err != .None {
				return {}, err
			}
			for p, i in v.props {
				ck := ""
				if len(p.key) > 0 {
					k_cloned, kerr := strings.clone(p.key, allocator)
					if kerr != .None {
						for j in 0 ..< i {
							if len(props[j].key) > 0 {
								delete(props[j].key, allocator)
							}
							wire_destroy_value(&props[j].val, allocator)
						}
						delete(props, allocator)
						return {}, kerr
					}
					ck = k_cloned
				}
				cv, verr := wire_clone_value(p.val, allocator)
				if verr != .None {
					if len(ck) > 0 {
						delete(ck, allocator)
					}
					for j in 0 ..< i {
						if len(props[j].key) > 0 {
							delete(props[j].key, allocator)
						}
						wire_destroy_value(&props[j].val, allocator)
					}
					delete(props, allocator)
					return {}, verr
				}
				props[i] = Wire_Obj_Prop{key = ck, val = cv}
			}
			out.props = props
		}
	case .Map:
		if len(v.entries) > 0 {
			entries, err := make([]Wire_Map_Entry, len(v.entries), allocator)
			if err != .None {
				return {}, err
			}
			for ent, i in v.entries {
				ck, kerr := wire_clone_value(ent.key, allocator)
				if kerr != .None {
					for j in 0 ..< i {
						wire_destroy_value(&entries[j].key, allocator)
						wire_destroy_value(&entries[j].val, allocator)
					}
					delete(entries, allocator)
					return {}, kerr
				}
				cv, verr := wire_clone_value(ent.val, allocator)
				if verr != .None {
					wire_destroy_value(&ck, allocator)
					for j in 0 ..< i {
						wire_destroy_value(&entries[j].key, allocator)
						wire_destroy_value(&entries[j].val, allocator)
					}
					delete(entries, allocator)
					return {}, verr
				}
				entries[i] = Wire_Map_Entry{key = ck, val = cv}
			}
			out.entries = entries
		}
	}
	return out, .None
}

// Deep-clone an argument slice onto `allocator`.
@(require_results)
wire_clone_args :: proc(args: []Wire_Value, allocator: mem.Allocator) -> ([]Wire_Value, mem.Allocator_Error) {
	if len(args) == 0 {
		return nil, .None
	}
	out, err := make([]Wire_Value, len(args), allocator)
	if err != .None {
		return nil, err
	}
	for a, i in args {
		ca, cerr := wire_clone_value(a, allocator)
		if cerr != .None {
			for j in 0 ..< i {
				wire_destroy_value(&out[j], allocator)
			}
			delete(out, allocator)
			return nil, cerr
		}
		out[i] = ca
	}
	return out, .None
}

// =============================================================================
// Binary Wire Encode / Decode
// =============================================================================

@(private = "file")
_append_u16_le :: proc(buf: ^[dynamic]u8, v: u16) -> mem.Allocator_Error {
	tmp: [2]u8 = ---
	endian.unchecked_put_u16le(tmp[:], v)
	_, err := append(buf, ..tmp[:])
	return err
}

@(private = "file")
_append_u32_le :: proc(buf: ^[dynamic]u8, v: u32) -> mem.Allocator_Error {
	tmp: [4]u8 = ---
	endian.unchecked_put_u32le(tmp[:], v)
	_, err := append(buf, ..tmp[:])
	return err
}

@(private = "file")
_append_i64_le :: proc(buf: ^[dynamic]u8, v: i64) -> mem.Allocator_Error {
	tmp: [8]u8 = ---
	endian.unchecked_put_u64le(tmp[:], u64(v))
	_, err := append(buf, ..tmp[:])
	return err
}

@(private = "file")
_append_f64_le :: proc(buf: ^[dynamic]u8, v: f64) -> mem.Allocator_Error {
	tmp: [8]u8 = ---
	endian.unchecked_put_u64le(tmp[:], transmute(u64)v)
	_, err := append(buf, ..tmp[:])
	return err
}

// Encode a single Wire_Value into `buf`.
@(require_results)
wire_encode_value :: proc(v: Wire_Value, buf: ^[dynamic]u8, depth: int = 0) -> mem.Allocator_Error {
	if depth > MAX_WIRE_DEPTH {
		_, err := append(buf, u8(Wire_Tag.Undefined))
		return err
	}
	if _, err := append(buf, u8(v.tag)); err != .None {
		return err
	}
	switch v.tag {
	case .Undefined, .Null:
		return .None
	case .Bool:
		_, err := append(buf, u8(1) if v.bool_val else u8(0))
		return err
	case .Int53:
		return _append_i64_le(buf, v.int_val)
	case .Float64, .Date:
		return _append_f64_le(buf, v.float_val)
	case .String, .BigInt:
		if err := _append_u32_le(buf, u32(len(v.str_val))); err != .None {
			return err
		}
		if len(v.str_val) > 0 {
			if _, err := append(buf, v.str_val); err != .None {
				return err
			}
		}
		return .None
	case .Bytes:
		if err := _append_u32_le(buf, u32(len(v.bytes_val))); err != .None {
			return err
		}
		if len(v.bytes_val) > 0 {
			if _, err := append(buf, ..v.bytes_val); err != .None {
				return err
			}
		}
		return .None
	case .Array, .Set:
		if err := _append_u32_le(buf, u32(len(v.elems))); err != .None {
			return err
		}
		for e in v.elems {
			if err := wire_encode_value(e, buf, depth + 1); err != .None {
				return err
			}
		}
		return .None
	case .Object:
		if err := _append_u32_le(buf, u32(len(v.props))); err != .None {
			return err
		}
		for p in v.props {
			if err := _append_u32_le(buf, u32(len(p.key))); err != .None {
				return err
			}
			if len(p.key) > 0 {
				if _, err := append(buf, p.key); err != .None {
					return err
				}
			}
			if err := wire_encode_value(p.val, buf, depth + 1); err != .None {
				return err
			}
		}
		return .None
	case .Map:
		if err := _append_u32_le(buf, u32(len(v.entries))); err != .None {
			return err
		}
		for ent in v.entries {
			if err := wire_encode_value(ent.key, buf, depth + 1); err != .None {
				return err
			}
			if err := wire_encode_value(ent.val, buf, depth + 1); err != .None {
				return err
			}
		}
		return .None
	}
	return .None
}

// Encode an argument tuple into `buf`: u16 arg_count + encoded values.
@(require_results)
wire_encode_args :: proc(args: []Wire_Value, buf: ^[dynamic]u8) -> mem.Allocator_Error {
	if len(args) > int(max(u16)) {
		return .Invalid_Argument
	}
	if err := _append_u16_le(buf, u16(len(args))); err != .None {
		return err
	}
	for a in args {
		if err := wire_encode_value(a, buf, 0); err != .None {
			return err
		}
	}
	return .None
}

@(private = "file")
_Wire_Reader :: struct {
	data:   []u8,
	offset: int,
	budget: int,
}

@(private = "file", require_results)
_read_u8 :: proc "contextless" (r: ^_Wire_Reader) -> (u8, bool) {
	if r.offset + 1 > len(r.data) {
		return 0, false
	}
	v := r.data[r.offset]
	r.offset += 1
	return v, true
}

@(private = "file", require_results)
_read_u16_le :: proc "contextless" (r: ^_Wire_Reader) -> (u16, bool) {
	if r.offset + 2 > len(r.data) {
		return 0, false
	}
	v := endian.unchecked_get_u16le(r.data[r.offset:r.offset + 2])
	r.offset += 2
	return v, true
}

@(private = "file", require_results)
_read_u32_le :: proc "contextless" (r: ^_Wire_Reader) -> (u32, bool) {
	if r.offset + 4 > len(r.data) {
		return 0, false
	}
	v := endian.unchecked_get_u32le(r.data[r.offset:r.offset + 4])
	r.offset += 4
	return v, true
}

@(private = "file", require_results)
_read_i64_le :: proc "contextless" (r: ^_Wire_Reader) -> (i64, bool) {
	if r.offset + 8 > len(r.data) {
		return 0, false
	}
	v := i64(endian.unchecked_get_u64le(r.data[r.offset:r.offset + 8]))
	r.offset += 8
	return v, true
}

@(private = "file", require_results)
_read_f64_le :: proc "contextless" (r: ^_Wire_Reader) -> (f64, bool) {
	if r.offset + 8 > len(r.data) {
		return 0, false
	}
	bits := endian.unchecked_get_u64le(r.data[r.offset:r.offset + 8])
	r.offset += 8
	return transmute(f64)bits, true
}

@(private = "file", require_results)
_read_bytes_slice :: proc "contextless" (r: ^_Wire_Reader, n: u32) -> ([]u8, bool) {
	if n > MAX_WIRE_BYTES || int(n) > len(r.data) - r.offset {
		return nil, false
	}
	sl := r.data[r.offset:r.offset + int(n)]
	r.offset += int(n)
	return sl, true
}

@(private = "file", require_results)
_decode_value :: proc(r: ^_Wire_Reader, depth: int, allocator: mem.Allocator) -> (Wire_Value, bool) {
	if depth > MAX_WIRE_DEPTH || r.budget <= 0 {
		return {}, false
	}
	r.budget -= 1

	raw_tag, ok := _read_u8(r)
	if !ok || raw_tag > u8(Wire_Tag.BigInt) {
		return {}, false
	}
	tag := Wire_Tag(raw_tag)
	out := Wire_Value{tag = tag}

	switch tag {
	case .Undefined, .Null:
		return out, true
	case .Bool:
		b, bok := _read_u8(r)
		if !bok || (b != 0 && b != 1) {
			return {}, false
		}
		out.bool_val = b != 0
		return out, true
	case .Int53:
		iv, iok := _read_i64_le(r)
		if !iok {
			return {}, false
		}
		out.int_val = iv
		return out, true
	case .Float64, .Date:
		fv, fok := _read_f64_le(r)
		if !fok {
			return {}, false
		}
		out.float_val = fv
		return out, true
	case .String, .BigInt:
		slen, sok := _read_u32_le(r)
		if !sok {
			return {}, false
		}
		raw, rok := _read_bytes_slice(r, slen)
		if !rok {
			return {}, false
		}
		if len(raw) > 0 {
			cloned, cerr := strings.clone(string(raw), allocator)
			if cerr != .None {
				return {}, false
			}
			out.str_val = cloned
		}
		return out, true
	case .Bytes:
		blen, bok := _read_u32_le(r)
		if !bok {
			return {}, false
		}
		raw, rok := _read_bytes_slice(r, blen)
		if !rok {
			return {}, false
		}
		if len(raw) > 0 {
			buf, berr := make([]u8, len(raw), allocator)
			if berr != .None {
				return {}, false
			}
			copy(buf, raw)
			out.bytes_val = buf
		}
		return out, true
	case .Array, .Set:
		cnt, cok := _read_u32_le(r)
		rem_bytes := len(r.data) - r.offset
		if !cok || cnt > MAX_WIRE_ELEMS || int(cnt) > r.budget || int(cnt) > rem_bytes {
			return {}, false
		}
		if cnt > 0 {
			elems, eerr := make([]Wire_Value, int(cnt), allocator)
			if eerr != .None {
				return {}, false
			}
			for i in 0 ..< int(cnt) {
				ev, eok := _decode_value(r, depth + 1, allocator)
				if !eok {
					for j in 0 ..< i {
						wire_destroy_value(&elems[j], allocator)
					}
					delete(elems, allocator)
					return {}, false
				}
				elems[i] = ev
			}
			out.elems = elems
		}
		return out, true
	case .Object:
		cnt, cok := _read_u32_le(r)
		rem_bytes := len(r.data) - r.offset
		if !cok || cnt > MAX_WIRE_ELEMS || int(cnt) > r.budget || u64(cnt) * 5 > u64(rem_bytes) {
			return {}, false
		}
		if cnt > 0 {
			props, perr := make([]Wire_Obj_Prop, int(cnt), allocator)
			if perr != .None {
				return {}, false
			}
			for i in 0 ..< int(cnt) {
				klen, klok := _read_u32_le(r)
				if !klok {
					for j in 0 ..< i {
						if len(props[j].key) > 0 {
							delete(props[j].key, allocator)
						}
						wire_destroy_value(&props[j].val, allocator)
					}
					delete(props, allocator)
					return {}, false
				}
				kraw, krok := _read_bytes_slice(r, klen)
				if !krok {
					for j in 0 ..< i {
						if len(props[j].key) > 0 {
							delete(props[j].key, allocator)
						}
						wire_destroy_value(&props[j].val, allocator)
					}
					delete(props, allocator)
					return {}, false
				}
				kstr := ""
				if len(kraw) > 0 {
					kc, kcerr := strings.clone(string(kraw), allocator)
					if kcerr != .None {
						for j in 0 ..< i {
							if len(props[j].key) > 0 {
								delete(props[j].key, allocator)
							}
							wire_destroy_value(&props[j].val, allocator)
						}
						delete(props, allocator)
						return {}, false
					}
					kstr = kc
				}
				val, vok := _decode_value(r, depth + 1, allocator)
				if !vok {
					if len(kstr) > 0 {
						delete(kstr, allocator)
					}
					for j in 0 ..< i {
						if len(props[j].key) > 0 {
							delete(props[j].key, allocator)
						}
						wire_destroy_value(&props[j].val, allocator)
					}
					delete(props, allocator)
					return {}, false
				}
				props[i] = Wire_Obj_Prop{key = kstr, val = val}
			}
			out.props = props
		}
		return out, true
	case .Map:
		cnt, cok := _read_u32_le(r)
		rem_bytes := len(r.data) - r.offset
		if !cok || cnt > MAX_WIRE_ELEMS || u64(cnt) * 2 > u64(r.budget) || u64(cnt) * 2 > u64(rem_bytes) {
			return {}, false
		}
		if cnt > 0 {
			entries, merr := make([]Wire_Map_Entry, int(cnt), allocator)
			if merr != .None {
				return {}, false
			}
			for i in 0 ..< int(cnt) {
				kv, kok := _decode_value(r, depth + 1, allocator)
				if !kok {
					for j in 0 ..< i {
						wire_destroy_value(&entries[j].key, allocator)
						wire_destroy_value(&entries[j].val, allocator)
					}
					delete(entries, allocator)
					return {}, false
				}
				vv, vok := _decode_value(r, depth + 1, allocator)
				if !vok {
					wire_destroy_value(&kv, allocator)
					for j in 0 ..< i {
						wire_destroy_value(&entries[j].key, allocator)
						wire_destroy_value(&entries[j].val, allocator)
					}
					delete(entries, allocator)
					return {}, false
				}
				entries[i] = Wire_Map_Entry{key = kv, val = vv}
			}
			out.entries = entries
		}
		return out, true
	}
	return {}, false
}

// Bounds-checked decode of a wire argument payload. Rejects truncated, oversized, or trailing garbage.
@(require_results)
wire_decode_args :: proc(data: []u8, allocator: mem.Allocator) -> ([]Wire_Value, bool) {
	if len(data) < 2 || len(data) > MAX_WIRE_BYTES {
		return nil, false
	}
	r := _Wire_Reader{
		data   = data,
		offset = 0,
		budget = MAX_WIRE_ELEMS,
	}
	arg_count, ok := _read_u16_le(&r)
	if !ok || int(arg_count) > 256 {
		return nil, false
	}
	if arg_count == 0 {
		if r.offset != len(data) {
			return nil, false
		}
		return nil, true
	}
	args, err := make([]Wire_Value, int(arg_count), allocator)
	if err != .None {
		return nil, false
	}
	for i in 0 ..< int(arg_count) {
		v, vok := _decode_value(&r, 0, allocator)
		if !vok {
			for j in 0 ..< i {
				wire_destroy_value(&args[j], allocator)
			}
			delete(args, allocator)
			return nil, false
		}
		args[i] = v
	}
	if r.offset != len(data) {
		wire_destroy_args(args, allocator)
		return nil, false
	}
	return args, true
}

// Measure structural complexity of a Wire_Value (smaller is simpler for shrinking).
@(require_results)
wire_value_complexity :: proc(v: Wire_Value, depth: int = 0) -> u64 {
	if depth > MAX_WIRE_DEPTH {
		return 1
	}
	switch v.tag {
	case .Undefined, .Null:
		return 1
	case .Bool:
		return 2 if v.bool_val else 1
	case .Int53:
		av := u64(v.int_val) if v.int_val >= 0 else u64(-v.int_val) + 1
		return 1 + av
	case .Float64, .Date:
		if math.is_nan(v.float_val) || math.is_inf(v.float_val, 0) {
			return 100
		}
		av := math.abs(v.float_val)
		if av > 1e15 {
			return 1_000_000_000
		}
		return 1 + u64(av)
	case .String, .BigInt:
		sum := u64(len(v.str_val)) * 16 + 1
		for i in 0 ..< len(v.str_val) {
			sum += u64(v.str_val[i])
		}
		return sum
	case .Bytes:
		sum := u64(len(v.bytes_val)) * 16 + 1
		for b in v.bytes_val {
			sum += u64(b)
		}
		return sum
	case .Array, .Set:
		sum := u64(len(v.elems)) * 32 + 1
		for e in v.elems {
			sum += wire_value_complexity(e, depth + 1)
		}
		return sum
	case .Object:
		sum := u64(len(v.props)) * 48 + 1
		for p in v.props {
			sum += u64(len(p.key)) * 8 + wire_value_complexity(p.val, depth + 1)
		}
		return sum
	case .Map:
		sum := u64(len(v.entries)) * 64 + 1
		for ent in v.entries {
			sum += wire_value_complexity(ent.key, depth + 1) + wire_value_complexity(ent.val, depth + 1)
		}
		return sum
	}
	return 1
}

// =============================================================================
// Human-Readable JS Literal Formatter
// =============================================================================

@(private = "file")
_write_js_quoted_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	hex := "0123456789abcdef"
	for i := 0; i < len(s); {
		ch := s[i]
		if ch < 0x80 {
			switch ch {
			case '"':
				strings.write_string(b, `\"`)
			case '\\':
				strings.write_string(b, `\\`)
			case '\n':
				strings.write_string(b, `\n`)
			case '\r':
				strings.write_string(b, `\r`)
			case '\t':
				strings.write_string(b, `\t`)
			case 0:
				strings.write_string(b, `\x00`)
			case:
				if ch < 0x20 || ch == 0x7F {
					strings.write_string(b, `\x`)
					strings.write_byte(b, hex[ch >> 4])
					strings.write_byte(b, hex[ch & 0x0F])
				} else {
					strings.write_byte(b, ch)
				}
			}
			i += 1
			continue
		}

		r, width := utf8.decode_rune_in_string(s[i:])
		if r == utf8.RUNE_ERROR && width == 1 {
			// Escape invalid UTF-8 byte cleanly as \xHH.
			strings.write_string(b, `\x`)
			strings.write_byte(b, hex[ch >> 4])
			strings.write_byte(b, hex[ch & 0x0F])
			i += 1
			continue
		}
		if r == 0x2028 {
			strings.write_string(b, `\u2028`)
		} else if r == 0x2029 {
			strings.write_string(b, `\u2029`)
		} else {
			strings.write_string(b, s[i:i + width])
		}
		i += width
	}
	strings.write_byte(b, '"')
}

@(private = "file")
_format_value_js :: proc(b: ^strings.Builder, v: Wire_Value, depth: int) {
	if depth > 16 {
		strings.write_string(b, "/*...*/")
		return
	}
	num_buf: [64]u8 = ---
	switch v.tag {
	case .Undefined:
		strings.write_string(b, "undefined")
	case .Null:
		strings.write_string(b, "null")
	case .Bool:
		strings.write_string(b, "true" if v.bool_val else "false")
	case .Int53:
		strings.write_string(b, strconv.write_int(num_buf[:], v.int_val, 10))
	case .Float64:
		if math.is_nan(v.float_val) {
			strings.write_string(b, "NaN")
		} else if math.is_inf(v.float_val, 1) {
			strings.write_string(b, "Infinity")
		} else if math.is_inf(v.float_val, -1) {
			strings.write_string(b, "-Infinity")
		} else if v.float_val == 0 && (transmute(u64)v.float_val >> 63) == 1 {
			strings.write_string(b, "-0")
		} else {
			strings.write_string(b, strconv.write_float(num_buf[:], v.float_val, 'g', 17, 64, {}))
		}
	case .String:
		_write_js_quoted_string(b, v.str_val)
	case .BigInt:
		if len(v.str_val) == 0 {
			strings.write_string(b, "0n")
		} else {
			strings.write_string(b, v.str_val)
			strings.write_byte(b, 'n')
		}
	case .Bytes:
		strings.write_string(b, "new Uint8Array([")
		limit := min(len(v.bytes_val), 64)
		for i in 0 ..< limit {
			if i > 0 {
				strings.write_string(b, ", ")
			}
			strings.write_string(b, strconv.write_uint(num_buf[:], u64(v.bytes_val[i]), 10))
		}
		if len(v.bytes_val) > limit {
			strings.write_string(b, ", /*+")
			strings.write_string(b, strconv.write_int(num_buf[:], i64(len(v.bytes_val) - limit), 10))
			strings.write_string(b, "*/")
		}
		strings.write_string(b, "])")
	case .Array:
		strings.write_byte(b, '[')
		for e, i in v.elems {
			if i > 0 {
				strings.write_string(b, ", ")
			}
			_format_value_js(b, e, depth + 1)
		}
		strings.write_byte(b, ']')
	case .Set:
		strings.write_string(b, "new Set([")
		for e, i in v.elems {
			if i > 0 {
				strings.write_string(b, ", ")
			}
			_format_value_js(b, e, depth + 1)
		}
		strings.write_string(b, "])")
	case .Object:
		strings.write_byte(b, '{')
		for p, i in v.props {
			if i > 0 {
				strings.write_string(b, ", ")
			}
			if p.key == "__proto__" {
				strings.write_string(b, `["__proto__"]`)
			} else {
				_write_js_quoted_string(b, p.key)
			}
			strings.write_string(b, ": ")
			_format_value_js(b, p.val, depth + 1)
		}
		strings.write_byte(b, '}')
	case .Map:
		strings.write_string(b, "new Map([")
		for ent, i in v.entries {
			if i > 0 {
				strings.write_string(b, ", ")
			}
			strings.write_byte(b, '[')
			_format_value_js(b, ent.key, depth + 1)
			strings.write_string(b, ", ")
			_format_value_js(b, ent.val, depth + 1)
			strings.write_byte(b, ']')
		}
		strings.write_string(b, "])")
	case .Date:
		strings.write_string(b, "new Date(")
		if math.is_nan(v.float_val) || math.is_inf(v.float_val, 0) {
			strings.write_string(b, "NaN")
		} else {
			strings.write_string(b, strconv.write_float(num_buf[:], v.float_val, 'g', 17, 64, {}))
		}
		strings.write_byte(b, ')')
	}
}

// Format a Wire_Value argument list as a compact JS call argument tuple: `(arg0, arg1, ...)`.
// When `has_rest` is true and the final argument is an Array, spreads its elements directly into the call list.
@(require_results)
wire_format_args_js_ex :: proc(args: []Wire_Value, has_rest: bool, allocator: mem.Allocator) -> string {
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, 64, allocator)
	strings.write_byte(&b, '(')
	wrote := 0
	for a, i in args {
		if has_rest && i == len(args) - 1 && a.tag == .Array {
			for elem in a.elems {
				if wrote > 0 {
					strings.write_string(&b, ", ")
				}
				_format_value_js(&b, elem, 0)
				wrote += 1
			}
			continue
		}
		if wrote > 0 {
			strings.write_string(&b, ", ")
		}
		_format_value_js(&b, a, 0)
		wrote += 1
	}
	strings.write_byte(&b, ')')
	return strings.to_string(b)
}

@(require_results)
wire_format_args_js :: proc(args: []Wire_Value, allocator: mem.Allocator) -> string {
	return wire_format_args_js_ex(args, false, allocator)
}
