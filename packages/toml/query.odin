#+vet explicit-allocators
package mimir_toml

import sp "mimir:span"

@(private)
TABLE_INDEX_THRESHOLD :: 16

// Splitmix64 finalizer for strong avalanche and collision-resistant seeded hashing (mirrors yaml/query.odin).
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

@(private, require_results)
table_find_index :: proc "contextless" (t: ^Table, key: string) -> (int, bool) {
	if t == nil || len(t.entries) == 0 {
		return -1, false
	}
	if len(t._index) > 0 {
		mask := u32(len(t._index) - 1)
		slot := u32(hash_string_seeded(key, t._hash_seed)) & mask
		for {
			v := t._index[slot]
			if v == 0 {
				return -1, false
			}
			idx := int(v - 1)
			if t.entries[idx].key == key {
				return idx, true
			}
			slot = (slot + 1) & mask
		}
	}
	for i in 0 ..< len(t.entries) {
		if t.entries[i].key == key {
			return i, true
		}
	}
	return -1, false
}

// Look up an entry by direct key in t (O(1) for large tables, fast linear scan for small tables).
@(require_results)
table_get :: proc "contextless" (t: ^Table, key: string) -> (^Entry, bool) {
	idx, ok := table_find_index(t, key)
	if !ok {
		return nil, false
	}
	return &t.entries[idx], true
}

// Return true iff t directly contains an entry with key.
@(require_results)
table_has_key :: proc "contextless" (t: ^Table, key: string) -> bool {
	_, ok := table_find_index(t, key)
	return ok
}

// Traverse a sequence of table keys from t and return a pointer to the leaf Value.
@(require_results)
table_get_path :: proc "contextless" (t: ^Table, path: ..string) -> (^Value, bool) {
	if t == nil || len(path) == 0 {
		return nil, false
	}
	cur := t
	for i in 0 ..< len(path) - 1 {
		entry, ok := table_get(cur, path[i])
		if !ok || entry.value.kind != .Table || entry.value.table == nil {
			return nil, false
		}
		cur = entry.value.table
	}
	leaf, ok := table_get(cur, path[len(path) - 1])
	if !ok {
		return nil, false
	}
	return &leaf.value, true
}

// Return the string value of key in t, or ("", false) if missing or of a different kind.
@(require_results)
table_get_string :: proc "contextless" (t: ^Table, key: string) -> (string, bool) {
	entry, ok := table_get(t, key)
	if !ok || entry.value.kind != .String {
		return "", false
	}
	return entry.value.str_val, true
}

// Return the integer value of key in t, or (0, false) if missing or of a different kind.
@(require_results)
table_get_int :: proc "contextless" (t: ^Table, key: string) -> (i64, bool) {
	entry, ok := table_get(t, key)
	if !ok || entry.value.kind != .Integer {
		return 0, false
	}
	return entry.value.int_val, true
}

// Return the float value of key in t, or (0, false) if missing or of a different kind.
@(require_results)
table_get_float :: proc "contextless" (t: ^Table, key: string) -> (f64, bool) {
	entry, ok := table_get(t, key)
	if !ok || entry.value.kind != .Float {
		return 0, false
	}
	return entry.value.float_val, true
}

// Return the boolean value of key in t, or (false, false) if missing or of a different kind.
@(require_results)
table_get_bool :: proc "contextless" (t: ^Table, key: string) -> (bool, bool) {
	entry, ok := table_get(t, key)
	if !ok || entry.value.kind != .Bool {
		return false, false
	}
	return entry.value.bool_val, true
}

// Return the nested table value of key in t, or (nil, false) if missing or of a different kind.
@(require_results)
table_get_table :: proc "contextless" (t: ^Table, key: string) -> (^Table, bool) {
	entry, ok := table_get(t, key)
	if !ok || entry.value.kind != .Table || entry.value.table == nil {
		return nil, false
	}
	return entry.value.table, true
}

// Return the array value of key in t, or (nil, false) if missing or of a different kind.
@(require_results)
table_get_array :: proc "contextless" (t: ^Table, key: string) -> ([]Value, bool) {
	entry, ok := table_get(t, key)
	if !ok || entry.value.kind != .Array {
		return nil, false
	}
	return entry.value.array, true
}

// Return the Date_Time value of key in t (any of the 4 temporal kinds), or ({}, false) if not temporal.
@(require_results)
table_get_datetime :: proc "contextless" (t: ^Table, key: string) -> (Date_Time, bool) {
	entry, ok := table_get(t, key)
	if !ok {
		return {}, false
	}
	#partial switch entry.value.kind {
	case .Offset_Date_Time, .Local_Date_Time, .Local_Date, .Local_Time:
		return entry.value.dt_val, true
	}
	return {}, false
}

// Return the exact host-coordinate span of v, or sp.SPAN_NONE if v == nil.
@(require_results)
value_span :: #force_inline proc "contextless" (v: ^Value) -> sp.Span {
	if v == nil {
		return sp.SPAN_NONE
	}
	return v.span
}
