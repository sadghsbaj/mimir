#+vet explicit-allocators
package css_props

// Return the index in ALL_CSS_PROPS for `name` (ASCII case-insensitive).
@(require_results)
lookup_css_prop_index :: proc "contextless" (name: string) -> (u16, bool) {
	if len(name) == 0 {
		return 0, false
	}
	#no_bounds_check c0 := u32(_ascii_lower(name[0])) - 'a'
	if c0 >= 26 {
		return 0, false
	}
	#no_bounds_check r := CSS_PROP_LETTER_INDEX[c0]
	return _binary_search_props_range(int(r.start), int(r.end), name)
}

// Return the full Css_Prop_Info metadata for `name` (ASCII case-insensitive).
@(require_results)
lookup_css_prop :: proc "contextless" (name: string) -> (Css_Prop_Info, bool) {
	idx, ok := lookup_css_prop_index(name)
	if !ok {
		return {}, false
	}
	#no_bounds_check return ALL_CSS_PROPS[idx], true
}

// Return true iff `name` is a known standard CSS property (ASCII case-insensitive).
@(require_results)
is_known_css_property :: proc "contextless" (name: string) -> bool {
	_, ok := lookup_css_prop_index(name)
	return ok
}

// Return true iff `name` is a known standard CSS at-rule descriptor (ASCII case-insensitive).
@(require_results)
is_known_css_descriptor :: proc "contextless" (name: string) -> bool {
	return _binary_search_strings_range(KNOWN_CSS_DESCRIPTORS[:], 0, len(KNOWN_CSS_DESCRIPTORS), name)
}

// Return true iff `name` starts with a standard CSS vendor prefix (ASCII case-insensitive).
@(require_results)
is_vendor_prefixed_css_name :: proc "contextless" (name: string) -> bool {
	if len(name) < 4 || name[0] != '-' {
		return false
	}
	return _ascii_has_iprefix(name, "-webkit-") ||
		_ascii_has_iprefix(name, "-moz-") ||
		_ascii_has_iprefix(name, "-ms-") ||
		_ascii_has_iprefix(name, "-o-") ||
		_ascii_has_iprefix(name, "-apple-") ||
		_ascii_has_iprefix(name, "-khtml-")
}

// Return the closest standard CSS property name within OSA/Damerau-Levenshtein
// edit distance <= `max_dist` (zero allocations, ASCII case-insensitive).
// Returns ("", false) when `name` is empty, `max_dist < 0`, or no property matches.
@(require_results)
closest_css_property :: proc "contextless" (name: string, max_dist := 2) -> (string, bool) {
	n := len(name)
	if n == 0 || max_dist < 0 {
		return "", false
	}
	// Exact match fast path.
	if idx, ok := lookup_css_prop_index(name); ok {
		#no_bounds_check return ALL_CSS_PROPS[idx].name, true
	}
	if max_dist == 0 {
		return "", false
	}

	// Longest standard CSS property name is 41 bytes; cap stack buffer at 64.
	MAX_LEN :: 64
	if n > MAX_LEN {
		return "", false
	}
	lower_buf: [MAX_LEN]u8 = ---
	for i in 0 ..< n {
		#no_bounds_check lower_buf[i] = _ascii_lower(name[i])
	}
	query := string(lower_buf[:n])

	limit := min(max_dist, MAX_LEN)
	best_dist := limit + 1
	best_name := ""

	for i in 0 ..< CSS_PROP_COUNT {
		#no_bounds_check cand := ALL_CSS_PROPS[i].name
		m := len(cand)
		diff := n - m if n >= m else m - n
		if diff >= best_dist {
			continue
		}
		d := _osa_distance_bounded(query, cand, best_dist - 1)
		if d < best_dist {
			best_dist = d
			best_name = cand
			if best_dist == 1 {
				// Distance 0 was already checked above, so 1 is the optimal possible match.
				return best_name, true
			}
		}
	}
	if best_dist <= limit {
		return best_name, true
	}
	return "", false
}

@(private = "file", require_results)
_ascii_lower :: #force_inline proc "contextless" (c: u8) -> u8 {
	if c >= 'A' && c <= 'Z' {
		return c + 32
	}
	return c
}

@(private = "file", require_results)
_ascii_has_iprefix :: proc "contextless" (s, lower_prefix: string) -> bool {
	if len(s) < len(lower_prefix) {
		return false
	}
	for i in 0 ..< len(lower_prefix) {
		#no_bounds_check if _ascii_lower(s[i]) != lower_prefix[i] {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_ascii_icmp_lower_key :: proc "contextless" (input, lower_key: string) -> int {
	n := min(len(input), len(lower_key))
	for i in 0 ..< n {
		#no_bounds_check a := _ascii_lower(input[i])
		#no_bounds_check b := lower_key[i]
		if a != b {
			return -1 if a < b else 1
		}
	}
	if len(input) != len(lower_key) {
		return -1 if len(input) < len(lower_key) else 1
	}
	return 0
}

@(private = "file", require_results)
_binary_search_props_range :: proc "contextless" (lo_init, hi_init: int, input: string) -> (u16, bool) {
	if len(input) == 0 || lo_init >= hi_init {
		return 0, false
	}
	has_upper := false
	for i in 0 ..< len(input) {
		#no_bounds_check b := input[i]
		if b >= 'A' && b <= 'Z' {
			has_upper = true
			break
		}
	}
	lo := lo_init
	hi := hi_init
	if !has_upper {
		for lo < hi {
			mid := int(uint(lo + hi) >> 1)
			#no_bounds_check if ALL_CSS_PROPS[mid].name < input {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		if lo < hi_init {
			#no_bounds_check if ALL_CSS_PROPS[lo].name == input {
				return u16(lo), true
			}
		}
		return 0, false
	}
	for lo < hi {
		mid := int(uint(lo + hi) >> 1)
		#no_bounds_check cmp := _ascii_icmp_lower_key(input, ALL_CSS_PROPS[mid].name)
		if cmp == 0 {
			return u16(mid), true
		}
		if cmp < 0 {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return 0, false
}

@(private = "file", require_results)
_binary_search_strings_range :: proc "contextless" (table: []string, lo_init, hi_init: int, input: string) -> bool {
	if len(input) == 0 || lo_init >= hi_init {
		return false
	}
	has_upper := false
	for i in 0 ..< len(input) {
		#no_bounds_check b := input[i]
		if b >= 'A' && b <= 'Z' {
			has_upper = true
			break
		}
	}
	lo := lo_init
	hi := hi_init
	if !has_upper {
		for lo < hi {
			mid := int(uint(lo + hi) >> 1)
			#no_bounds_check if table[mid] < input {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		if lo < hi_init {
			#no_bounds_check return table[lo] == input
		}
		return false
	}
	for lo < hi {
		mid := int(uint(lo + hi) >> 1)
		#no_bounds_check cmp := _ascii_icmp_lower_key(input, table[mid])
		if cmp == 0 {
			return true
		}
		if cmp < 0 {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return false
}

// Optimal String Alignment (restricted Damerau-Levenshtein) distance with early-exit bound.
// Returns `max_dist + 1` if the true distance exceeds `max_dist`.
// Both `a` and `b` must have len <= 64.
@(private = "file", require_results)
_osa_distance_bounded :: proc "contextless" (a, b: string, max_dist: int) -> int {
	n := len(a)
	m := len(b)
	if m > 64 {
		return max_dist + 1
	}
	limit := u8(max_dist)
	inf := u8(max_dist + 1)

	prev2: [65]u8 = ---
	prev1: [65]u8 = ---
	curr: [65]u8 = ---

	for j in 0 ..= m {
		#no_bounds_check prev1[j] = u8(j)
		#no_bounds_check prev2[j] = inf
	}

	for i in 1 ..= n {
		#no_bounds_check ai := a[i - 1]
		#no_bounds_check curr[0] = u8(i)
		row_min := curr[0]
		for j in 1 ..= m {
			#no_bounds_check bj := b[j - 1]
			cost: u8 = 0 if ai == bj else 1
			#no_bounds_check del_cost := prev1[j] + 1
			#no_bounds_check ins_cost := curr[j - 1] + 1
			#no_bounds_check sub_cost := prev1[j - 1] + cost
			best := min(del_cost, min(ins_cost, sub_cost))
			if i > 1 && j > 1 {
				#no_bounds_check if ai == b[j - 2] && a[i - 2] == bj {
					#no_bounds_check trans_cost := prev2[j - 2] + 1
					if trans_cost < best {
						best = trans_cost
					}
				}
			}
			#no_bounds_check curr[j] = best
			if best < row_min {
				row_min = best
			}
		}
		if row_min > limit {
			return max_dist + 1
		}
		for j in 0 ..= m {
			#no_bounds_check prev2[j] = prev1[j]
			#no_bounds_check prev1[j] = curr[j]
		}
	}
	#no_bounds_check return int(prev1[m])
}
