#+vet explicit-allocators
package mimir_md

import "core:hash/xxhash"
import "core:unicode/utf8"
import "mimir:arena"

// Arena-allocated open-addressing hash map from normalized link labels to Link_Ref_Def.
// First-definition-wins per CommonMark 0.31.2 §4.7.
Link_Ref_Entry :: struct {
	hash: u64,
	key:  string,
	def:  ^Link_Ref_Def,
}

Link_Ref_Map :: struct {
	entries:  []Link_Ref_Entry,
	count:    u32,
	defs:     []^Link_Ref_Def,
	defs_cap: u32,
}

// Return true iff byte is a CommonMark link-label whitespace (space, tab, LF, CR).
@(private = "file", require_results)
is_label_ws :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r'
}

// Normalize a CommonMark 0.31.2 link label (without outer '[' and ']'):
// - Strips leading/trailing spaces, tabs, and line endings.
// - Collapses internal runs of [ \t\r\n]+ to a single ASCII space ' '.
// - Applies full Unicode case folding (including 'ß' / 'ẞ' -> "ss").
// - Replaces NUL (0x00) with U+FFFD.
// Returns (normalized, ok, oom). ok is false if label is empty/whitespace-only or > 999 codepoints.
@(require_results)
normalize_link_label :: proc(
	a: ^arena.Arena,
	raw: string,
) -> (
	norm: string,
	ok: bool,
	oom: bool,
) {
	// Validate <= 999 characters and trim leading/trailing [ \t\r\n].
	n := len(raw)
	if n == 0 {
		return "", false, false
	}

	// Count codepoints on full raw content inside brackets per CommonMark §4.7.
	cp_count := 0
	i := 0
	for i < n {
		b := raw[i]
		if b < 0x80 {
			i += 1
		} else {
			_, sz := utf8.decode_rune_in_string(raw[i:])
			if sz <= 0 {
				sz = 1
			}
			i += sz
		}
		cp_count += 1
		if cp_count > 999 {
			return "", false, false
		}
	}

	start := 0
	for start < n && is_label_ws(raw[start]) {
		start += 1
	}
	end := n
	for end > start && is_label_ws(raw[end - 1]) {
		end -= 1
	}
	if start >= end {
		return "", false, false
	}

	trimmed := raw[start:end]

	// Fast check: if trimmed is pure lowercase ASCII with no tabs/newlines/NUL/double-spaces,
	// we can return a zero-copy slice directly!
	needs_alloc := false
	prev_space := false
	for j in 0 ..< len(trimmed) {
		b := trimmed[j]
		if b >= 0x80 || b == 0 || (b >= 'A' && b <= 'Z') || b == '\t' || b == '\n' || b == '\r' {
			needs_alloc = true
			break
		}
		if b == ' ' {
			if prev_space {
				needs_alloc = true
				break
			}
			prev_space = true
		} else {
			prev_space = false
		}
	}
	if !needs_alloc {
		return trimmed, true, false
	}

	// Worst-case UTF-8 expansion: 3x (e.g. NUL -> 3B U+FFFD or 1-char -> 3-char Unicode casefold).
	max_out := len(trimmed) * 3 + 8
	buf, err := arena.alloc_slice(a, u8, max_out)
	if err != nil {
		return "", false, true
	}

	w := 0
	in_ws := false
	pos := 0
	for pos < len(trimmed) {
		b := trimmed[pos]
		if is_label_ws(b) {
			if !in_ws {
				buf[w] = ' '
				w += 1
				in_ws = true
			}
			pos += 1
			continue
		}
		in_ws = false

		if b == 0 {
			// U+FFFD: 0xEF 0xBF 0xBD
			buf[w] = 0xEF
			buf[w + 1] = 0xBF
			buf[w + 2] = 0xBD
			w += 3
			pos += 1
			continue
		}

		if b < 0x80 {
			buf[w] = ascii_to_lower(b)
			w += 1
			pos += 1
			continue
		}

		r, sz := utf8.decode_rune_in_string(trimmed[pos:])
		if sz <= 0 {
			sz = 1
		}
		pos += sz

		folded, single, is_str := unicode_case_fold_rune(r)
		if is_str {
			copy(buf[w:], folded)
			w += len(folded)
		} else {
			enc_bytes, enc_len := utf8.encode_rune(single)
			copy(buf[w:], enc_bytes[:enc_len])
			w += enc_len
		}
	}

	return string(buf[:w]), true, false
}

// Look up a link reference definition by its already-normalized label.
@(require_results)
refmap_get :: proc(m: ^Link_Ref_Map, norm_key: string) -> ^Link_Ref_Def {
	if m == nil || len(m.entries) == 0 || len(norm_key) == 0 {
		return nil
	}
	h := xxhash.XXH3_64(transmute([]u8)norm_key)
	if h == 0 {
		h = 1
	}
	mask := u64(len(m.entries) - 1)
	idx := h & mask
	for {
		e := &m.entries[idx]
		if e.def == nil {
			return nil
		}
		if e.hash == h && e.key == norm_key {
			return e.def
		}
		idx = (idx + 1) & mask
	}
}

// Insert a Link_Ref_Def into `m` using first-definition-wins semantics.
// Returns (inserted, oom). Always records `def` in `m.defs` (even if duplicate) unless OOM.
@(require_results)
refmap_insert :: proc(
	m: ^Link_Ref_Map,
	a: ^arena.Arena,
	def: ^Link_Ref_Def,
) -> (
	inserted: bool,
	oom: bool,
) {
	if m == nil || a == nil || def == nil {
		return false, false
	}

	// Append to ordered definitions slice.
	if !refmap_append_def(m, a, def) {
		return false, true
	}

	key := def.normalized_label
	if len(key) == 0 {
		return false, false
	}

	// Grow hash table at > 70% load factor.
	if len(m.entries) == 0 || (u64(m.count) + 1) * 10 > u64(len(m.entries)) * 7 {
		new_cap := max(len(m.entries) * 2, 16)
		if !refmap_rehash(m, a, new_cap) {
			return false, true
		}
	}

	h := xxhash.XXH3_64(transmute([]u8)key)
	if h == 0 {
		h = 1
	}
	mask := u64(len(m.entries) - 1)
	idx := h & mask
	for {
		e := &m.entries[idx]
		if e.def == nil {
			e.hash = h
			e.key = key
			e.def = def
			m.count += 1
			return true, false
		}
		if e.hash == h && e.key == key {
			// First definition wins!
			return false, false
		}
		idx = (idx + 1) & mask
	}
}

@(private = "file", require_results)
refmap_rehash :: proc(m: ^Link_Ref_Map, a: ^arena.Arena, new_cap: int) -> bool {
	new_entries, err := arena.alloc_slice(a, Link_Ref_Entry, new_cap)
	if err != nil {
		return false
	}
	mask := u64(new_cap - 1)
	for old in m.entries {
		if old.def == nil {
			continue
		}
		idx := old.hash & mask
		for new_entries[idx].def != nil {
			idx = (idx + 1) & mask
		}
		new_entries[idx] = old
	}
	m.entries = new_entries
	return true
}

@(private = "file", require_results)
refmap_append_def :: proc(m: ^Link_Ref_Map, a: ^arena.Arena, def: ^Link_Ref_Def) -> bool {
	cur_len := len(m.defs)
	if u32(cur_len) >= m.defs_cap {
		new_cap := max(int(m.defs_cap) * 2, 8)
		backing, err := arena.alloc_slice(a, ^Link_Ref_Def, new_cap)
		if err != nil {
			return false
		}
		if cur_len > 0 {
			copy(backing, m.defs)
		}
		m.defs = backing[:cur_len]
		m.defs_cap = u32(new_cap)
	}
	full := raw_data(m.defs)[:int(m.defs_cap)]
	full[cur_len] = def
	m.defs = full[:cur_len + 1]
	return true
}
