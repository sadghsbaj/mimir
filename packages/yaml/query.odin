#+vet explicit-allocators
package mimir_yaml

import sp "mimir:span"

// Threshold at or above which a Mapping builds its open-addressing FNV-1a lookup index.
@(private)
MAPPING_INDEX_THRESHOLD :: 16

// Maximum alias dereferencing hops permitted by zero-alloc query helpers.
MAX_ALIAS_HOPS :: 64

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
	return mix_u64((u64(ptr_addr) ~ (u64(src_len) << 32)) | 1)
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

// Transparently dereference `.Alias` chains up to MAX_ALIAS_HOPS, stopping cleanly on nil,
// undefined aliases, or cyclic aliases (`is_cycle == true`).
@(require_results)
resolve_alias :: proc "contextless" (v: ^Value) -> (^Value, bool) {
	cur := v
	for _ in 0 ..< MAX_ALIAS_HOPS {
		if cur == nil {
			return nil, false
		}
		if cur.kind != .Alias {
			return cur, true
		}
		aref := cur.payload.alias_ptr
		if aref == nil || aref.is_cycle || aref.target == nil {
			return nil, false
		}
		cur = aref.target
	}
	return nil, false
}

// Return the resolved Value_Kind of v (following non-cyclic aliases), or .Null if unresolvable.
@(require_results)
value_kind :: #force_inline proc "contextless" (v: ^Value) -> Value_Kind {
	r, ok := resolve_alias(v)
	if !ok {
		return .Null
	}
	return r.kind
}

// Return the decoded string of v (following aliases), or ("", false) if not a .String.
@(require_results)
value_string :: #force_inline proc "contextless" (v: ^Value) -> (string, bool) {
	r, ok := resolve_alias(v)
	if !ok || r.kind != .String {
		return "", false
	}
	if r._len == 0 || r.payload.str_ptr == nil {
		return "", true
	}
	return string(r.payload.str_ptr[:r._len]), true
}

// Return the element slice of v (following aliases), or (nil, false) if not a .Sequence.
@(require_results)
value_seq :: #force_inline proc "contextless" (v: ^Value) -> ([]Value, bool) {
	r, ok := resolve_alias(v)
	if !ok || r.kind != .Sequence {
		return nil, false
	}
	if r._len == 0 || r.payload.seq_ptr == nil {
		return nil, true
	}
	return r.payload.seq_ptr[:r._len], true
}

// Return the Mapping pointer of v (following aliases), or (nil, false) if not a .Mapping.
@(require_results)
value_map :: #force_inline proc "contextless" (v: ^Value) -> (^Mapping, bool) {
	r, ok := resolve_alias(v)
	if !ok || r.kind != .Mapping || r.payload.map_ptr == nil {
		return nil, false
	}
	return r.payload.map_ptr, true
}

// Return the integer value of v (following aliases), or (0, false) if not an .Int.
@(require_results)
value_int :: #force_inline proc "contextless" (v: ^Value) -> (i64, bool) {
	r, ok := resolve_alias(v)
	if !ok || r.kind != .Int {
		return 0, false
	}
	return r.payload.int_val, true
}

// Return the float value of v (following aliases), or (0, false) if not a .Float.
@(require_results)
value_float :: #force_inline proc "contextless" (v: ^Value) -> (f64, bool) {
	r, ok := resolve_alias(v)
	if !ok || r.kind != .Float {
		return 0, false
	}
	return r.payload.float_val, true
}

// Return any numeric (.Int or .Float) value of v as f64 (following aliases), or (0, false).
@(require_results)
value_number :: #force_inline proc "contextless" (v: ^Value) -> (f64, bool) {
	r, ok := resolve_alias(v)
	if !ok {
		return 0, false
	}
	#partial switch r.kind {
	case .Int:
		return f64(r.payload.int_val), true
	case .Float:
		return r.payload.float_val, true
	}
	return 0, false
}

// Return the boolean value of v (following aliases), or (false, false) if not a .Bool.
@(require_results)
value_bool :: #force_inline proc "contextless" (v: ^Value) -> (bool, bool) {
	r, ok := resolve_alias(v)
	if !ok || r.kind != .Bool {
		return false, false
	}
	return r.payload.bool_val, true
}

// Return true iff v resolves to a .Null value.
@(require_results)
value_is_null :: #force_inline proc "contextless" (v: ^Value) -> bool {
	r, ok := resolve_alias(v)
	return ok && r.kind == .Null
}

// Return the exact host-coordinate span of v (does NOT dereference aliases), or sp.SPAN_NONE.
@(require_results)
value_span :: #force_inline proc "contextless" (v: ^Value) -> sp.Span {
	if v == nil {
		return sp.SPAN_NONE
	}
	return v.span
}

// Return the anchor name attached to v, or ("", false) if unanchored.
@(require_results)
value_anchor :: #force_inline proc "contextless" (v: ^Value) -> (string, bool) {
	if v == nil || v.props == nil || len(v.props.anchor) == 0 {
		return "", false
	}
	return v.props.anchor, true
}

// Return the resolved tag URI attached to v, or ("", false) if untagged.
@(require_results)
value_tag :: #force_inline proc "contextless" (v: ^Value) -> (string, bool) {
	if v == nil || v.props == nil || len(v.props.tag) == 0 {
		return "", false
	}
	return v.props.tag, true
}

// Find the index of string key in m using O(1) FNV-1a index when present, or reverse linear scan
// (last-write-wins for duplicate keys in both paths).
@(private, require_results)
map_find_index :: proc "contextless" (m: ^Mapping, key: string) -> (int, bool) {
	if m == nil || len(m.entries) == 0 {
		return -1, false
	}
	if len(m._index) > 0 {
		mask := u32(len(m._index) - 1)
		slot := u32(hash_string_seeded(key, m._hash_seed)) & mask
		for {
			v := m._index[slot]
			if v == 0 {
				return -1, false
			}
			idx := int(v - 1)
			if ks, ok := value_string(&m.entries[idx].key); ok && ks == key {
				return idx, true
			}
			slot = (slot + 1) & mask
		}
	}
	for i := len(m.entries) - 1; i >= 0; i -= 1 {
		if ks, ok := value_string(&m.entries[i].key); ok && ks == key {
			return i, true
		}
	}
	return -1, false
}

// Look up a Mapping_Entry by string key in m (O(1) for large mappings, last-write-wins).
@(require_results)
map_get :: proc "contextless" (m: ^Mapping, key: string) -> (^Mapping_Entry, bool) {
	idx, ok := map_find_index(m, key)
	if !ok {
		return nil, false
	}
	return &m.entries[idx], true
}

// Return true iff m directly contains a string key equal to key.
@(require_results)
map_has_key :: proc "contextless" (m: ^Mapping, key: string) -> bool {
	_, ok := map_find_index(m, key)
	return ok
}

// Traverse a sequence of string keys from m (following aliases) and return a pointer to the leaf Value.
@(require_results)
map_get_path :: proc "contextless" (m: ^Mapping, path: ..string) -> (^Value, bool) {
	if m == nil || len(path) == 0 {
		return nil, false
	}
	cur := m
	for i in 0 ..< len(path) - 1 {
		entry, ok := map_get(cur, path[i])
		if !ok {
			return nil, false
		}
		next_map, mok := value_map(&entry.value)
		if !mok {
			return nil, false
		}
		cur = next_map
	}
	leaf, ok := map_get(cur, path[len(path) - 1])
	if !ok {
		return nil, false
	}
	return &leaf.value, true
}

// Return the string value of key in m (following aliases), or ("", false).
@(require_results)
map_get_string :: proc "contextless" (m: ^Mapping, key: string) -> (string, bool) {
	entry, ok := map_get(m, key)
	if !ok {
		return "", false
	}
	return value_string(&entry.value)
}

// Return the integer value of key in m (following aliases), or (0, false).
@(require_results)
map_get_int :: proc "contextless" (m: ^Mapping, key: string) -> (i64, bool) {
	entry, ok := map_get(m, key)
	if !ok {
		return 0, false
	}
	return value_int(&entry.value)
}

// Return the float value of key in m (following aliases), or (0, false).
@(require_results)
map_get_float :: proc "contextless" (m: ^Mapping, key: string) -> (f64, bool) {
	entry, ok := map_get(m, key)
	if !ok {
		return 0, false
	}
	return value_float(&entry.value)
}

// Return the numeric (.Int or .Float) value of key in m as f64 (following aliases), or (0, false).
@(require_results)
map_get_number :: proc "contextless" (m: ^Mapping, key: string) -> (f64, bool) {
	entry, ok := map_get(m, key)
	if !ok {
		return 0, false
	}
	return value_number(&entry.value)
}

// Return the boolean value of key in m (following aliases), or (false, false).
@(require_results)
map_get_bool :: proc "contextless" (m: ^Mapping, key: string) -> (bool, bool) {
	entry, ok := map_get(m, key)
	if !ok {
		return false, false
	}
	return value_bool(&entry.value)
}

// Return the nested Mapping pointer of key in m (following aliases), or (nil, false).
@(require_results)
map_get_map :: proc "contextless" (m: ^Mapping, key: string) -> (^Mapping, bool) {
	entry, ok := map_get(m, key)
	if !ok {
		return nil, false
	}
	return value_map(&entry.value)
}

// Return the sequence slice of key in m (following aliases), or (nil, false).
@(require_results)
map_get_seq :: proc "contextless" (m: ^Mapping, key: string) -> ([]Value, bool) {
	entry, ok := map_get(m, key)
	if !ok {
		return nil, false
	}
	return value_seq(&entry.value)
}

// Return a pointer to seq[index], or (nil, false) if index is out of bounds.
@(require_results)
seq_get :: #force_inline proc "contextless" (seq: []Value, index: int) -> (^Value, bool) {
	if index < 0 || index >= len(seq) {
		return nil, false
	}
	return &seq[index], true
}
