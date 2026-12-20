#+vet explicit-allocators
package mimir_json

import "base:intrinsics"
import sp "mimir:span"

// Threshold at or above which an Object builds its seeded open-addressing lookup index.
@(private)
OBJECT_INDEX_THRESHOLD :: 16

@(private = "file")
g_hash_seed_counter: u64 = 0

// Splitmix64 finalizer for strong avalanche and collision-resistant seeded hashing.
@(private, require_results)
mix_u64 :: #force_inline proc "contextless" (x: u64) -> u64 {
	z := x
	z ~= z >> 30
	z *= 0xbf58476d1ce4e5b9
	z ~= z >> 27
	z *= 0x94d049bb133111eb
	z ~= z >> 31
	return z
}

@(private, require_results)
make_hash_seed :: #force_inline proc "contextless" (ptr_addr: uintptr, src_len: int) -> u64 {
	seq := intrinsics.atomic_add_explicit(&g_hash_seed_counter, 1, .Relaxed)
	return mix_u64((u64(ptr_addr) ~ (u64(src_len) << 32) ~ (seq * 0x9e3779b97f4a7c15)) | 1)
}

@(private, require_results)
hash_string_seeded :: proc "contextless" (s: string, seed: u64) -> u64 #no_bounds_check {
	h: u64 = 0xcbf29ce484222325 ~ seed
	for i in 0 ..< len(s) {
		h ~= u64(s[i])
		h *= 0x100000001b3
	}
	return mix_u64(h)
}

// Return the decoded string of v, or ("", false) if v == nil or v.kind != .String.
@(require_results)
value_string :: #force_inline proc "contextless" (v: ^Value) -> (string, bool) {
	if v == nil || v.kind != .String {
		return "", false
	}
	if v._len == 0 || v.payload.str_ptr == nil {
		return "", true
	}
	return string(v.payload.str_ptr[:v._len]), true
}

// Return the element slice of v, or (nil, false) if v == nil or v.kind != .Array.
@(require_results)
value_array :: #force_inline proc "contextless" (v: ^Value) -> ([]Value, bool) {
	if v == nil || v.kind != .Array {
		return nil, false
	}
	if v._len == 0 || v.payload.arr_ptr == nil {
		return nil, true
	}
	return v.payload.arr_ptr[:v._len], true
}

// Return the Object pointer of v, or (nil, false) if v == nil or v.kind != .Object.
@(require_results)
value_object :: #force_inline proc "contextless" (v: ^Value) -> (^Object, bool) {
	if v == nil || v.kind != .Object || v.payload.obj == nil {
		return nil, false
	}
	return v.payload.obj, true
}

// Return the integer value of v, or (0, false) if v == nil or v.kind != .Int.
@(require_results)
value_int :: #force_inline proc "contextless" (v: ^Value) -> (i64, bool) {
	if v == nil || v.kind != .Int {
		return 0, false
	}
	return v.payload.int_val, true
}

// Return the float value of v, or (0, false) if v == nil or v.kind != .Float.
@(require_results)
value_float :: #force_inline proc "contextless" (v: ^Value) -> (f64, bool) {
	if v == nil || v.kind != .Float {
		return 0, false
	}
	return v.payload.float_val, true
}

// Return any JSON number (.Int or .Float) as f64, or (0, false) if v is not numeric.
@(require_results)
value_number :: #force_inline proc "contextless" (v: ^Value) -> (f64, bool) {
	if v == nil {
		return 0, false
	}
	#partial switch v.kind {
	case .Int:
		return f64(v.payload.int_val), true
	case .Float:
		return v.payload.float_val, true
	}
	return 0, false
}

// Return the boolean value of v, or (false, false) if v == nil or v.kind != .Bool.
@(require_results)
value_bool :: #force_inline proc "contextless" (v: ^Value) -> (bool, bool) {
	if v == nil || v.kind != .Bool {
		return false, false
	}
	return v.payload.bool_val, true
}

// Return true iff v != nil and v.kind == .Null.
@(require_results)
value_is_null :: #force_inline proc "contextless" (v: ^Value) -> bool {
	return v != nil && v.kind == .Null
}

// Return the exact host-coordinate span of v, or sp.SPAN_NONE if v == nil.
@(require_results)
value_span :: #force_inline proc "contextless" (v: ^Value) -> sp.Span {
	if v == nil {
		return sp.SPAN_NONE
	}
	return v.span
}

// Find the index of key in obj using O(1) FNV-1a index when present, or reverse linear scan
// (last-write-wins for duplicate keys in both paths).
@(private, require_results)
object_find_index :: proc "contextless" (obj: ^Object, key: string) -> (int, bool) {
	if obj == nil || len(obj.members) == 0 {
		return -1, false
	}
	if len(obj._index) > 0 {
		mask := u32(len(obj._index) - 1)
		slot := u32(hash_string_seeded(key, obj._hash_seed)) & mask
		for {
			v := obj._index[slot]
			if v == 0 {
				return -1, false
			}
			idx := int(v - 1)
			if obj.members[idx].key == key {
				return idx, true
			}
			slot = (slot + 1) & mask
		}
	}
	// Small object (< 16 members): scan in reverse so duplicate keys follow last-write-wins.
	for i := len(obj.members) - 1; i >= 0; i -= 1 {
		if obj.members[i].key == key {
			return i, true
		}
	}
	return -1, false
}

// Look up a member by direct key in obj (O(1) for large objects, last-write-wins).
@(require_results)
object_get :: proc "contextless" (obj: ^Object, key: string) -> (^Member, bool) {
	idx, ok := object_find_index(obj, key)
	if !ok {
		return nil, false
	}
	return &obj.members[idx], true
}

// Return true iff obj directly contains a member with key.
@(require_results)
object_has_key :: proc "contextless" (obj: ^Object, key: string) -> bool {
	_, ok := object_find_index(obj, key)
	return ok
}

// Traverse a sequence of object keys from obj and return a pointer to the leaf Value.
@(require_results)
object_get_path :: proc "contextless" (obj: ^Object, path: ..string) -> (^Value, bool) {
	if obj == nil || len(path) == 0 {
		return nil, false
	}
	cur := obj
	for i in 0 ..< len(path) - 1 {
		member, ok := object_get(cur, path[i])
		if !ok || member.value.kind != .Object || member.value.payload.obj == nil {
			return nil, false
		}
		cur = member.value.payload.obj
	}
	leaf, ok := object_get(cur, path[len(path) - 1])
	if !ok {
		return nil, false
	}
	return &leaf.value, true
}

// Return the string value of key in obj, or ("", false) if missing or of another kind.
@(require_results)
object_get_string :: proc "contextless" (obj: ^Object, key: string) -> (string, bool) {
	member, ok := object_get(obj, key)
	if !ok {
		return "", false
	}
	return value_string(&member.value)
}

// Return the integer value of key in obj, or (0, false) if missing or of another kind.
@(require_results)
object_get_int :: proc "contextless" (obj: ^Object, key: string) -> (i64, bool) {
	member, ok := object_get(obj, key)
	if !ok {
		return 0, false
	}
	return value_int(&member.value)
}

// Return the float value of key in obj, or (0, false) if missing or of another kind.
@(require_results)
object_get_float :: proc "contextless" (obj: ^Object, key: string) -> (f64, bool) {
	member, ok := object_get(obj, key)
	if !ok {
		return 0, false
	}
	return value_float(&member.value)
}

// Return the numeric (.Int or .Float) value of key in obj as f64, or (0, false).
@(require_results)
object_get_number :: proc "contextless" (obj: ^Object, key: string) -> (f64, bool) {
	member, ok := object_get(obj, key)
	if !ok {
		return 0, false
	}
	return value_number(&member.value)
}

// Return the boolean value of key in obj, or (false, false) if missing or of another kind.
@(require_results)
object_get_bool :: proc "contextless" (obj: ^Object, key: string) -> (bool, bool) {
	member, ok := object_get(obj, key)
	if !ok {
		return false, false
	}
	return value_bool(&member.value)
}

// Return the nested Object pointer of key in obj, or (nil, false) if missing or of another kind.
@(require_results)
object_get_object :: proc "contextless" (obj: ^Object, key: string) -> (^Object, bool) {
	member, ok := object_get(obj, key)
	if !ok {
		return nil, false
	}
	return value_object(&member.value)
}

// Return the array slice of key in obj, or (nil, false) if missing or of another kind.
@(require_results)
object_get_array :: proc "contextless" (obj: ^Object, key: string) -> ([]Value, bool) {
	member, ok := object_get(obj, key)
	if !ok {
		return nil, false
	}
	return value_array(&member.value)
}

// Return a pointer to arr[index], or (nil, false) if index is out of bounds.
@(require_results)
array_get :: #force_inline proc "contextless" (arr: []Value, index: int) -> (^Value, bool) {
	if index < 0 || index >= len(arr) {
		return nil, false
	}
	return &arr[index], true
}
