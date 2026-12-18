#+vet explicit-allocators
package mimir_yaml

import "core:math"
import "core:strconv"
import "core:unicode/utf8"
import "mimir:arena"
import sp "mimir:span"

// YAML 1.2.2 standard tag URIs (Core Schema §10.3).
TAG_YAML_PREFIX :: "tag:yaml.org,2002:"
TAG_YAML_NULL   :: "tag:yaml.org,2002:null"
TAG_YAML_BOOL   :: "tag:yaml.org,2002:bool"
TAG_YAML_INT    :: "tag:yaml.org,2002:int"
TAG_YAML_FLOAT  :: "tag:yaml.org,2002:float"
TAG_YAML_STR    :: "tag:yaml.org,2002:str"
TAG_YAML_SEQ    :: "tag:yaml.org,2002:seq"
TAG_YAML_MAP    :: "tag:yaml.org,2002:map"

// Threshold at or above which document %TAG handles use an O(1) open-addressing hash index.
@(private)
TAG_HANDLE_INDEX_THRESHOLD :: 16

// Document-scoped %TAG handle mapping.
@(private)
Tag_Handle_Entry :: struct {
	handle: string,
	prefix: string,
}

// Document-scoped %TAG handle lookup table (optional seeded hash index for large directive sets).
@(private)
Tag_Handle_Table :: struct {
	entries: []Tag_Handle_Entry,
	index:   []u32,
	seed:    u64,
}

// Growable arena-backed byte buffer for scalar decoding (zero context.allocator usage).
// Keeps stack inline storage and arena overflow strictly disjoint for static escape safety.
@(private)
Arena_Byte_Buf :: struct {
	a:          ^arena.Arena,
	inline_buf: []u8,
	arena_buf:  []u8,
	len:        u32,
	oom_hit:    bool,
}

@(private)
buf_init :: #force_inline proc "contextless" (b: ^Arena_Byte_Buf, a: ^arena.Arena, inline_buf: []u8) {
	b.a = a
	b.inline_buf = inline_buf
	b.arena_buf = nil
	b.len = 0
	b.oom_hit = false
}

@(private)
buf_reserve :: proc(b: ^Arena_Byte_Buf, extra: u32) -> bool {
	if b.oom_hit {
		return false
	}
	needed := u64(b.len) + u64(extra)
	cur_cap := u64(len(b.arena_buf)) if b.arena_buf != nil else u64(len(b.inline_buf))
	if needed <= cur_cap {
		return true
	}
	if needed > u64(max(u32) - 1) || b.a == nil {
		b.oom_hit = true
		return false
	}
	new_cap := max(cur_cap * 2, needed)
	if new_cap < 64 {
		new_cap = 64
	}
	if new_cap > u64(max(u32) - 1) {
		new_cap = needed
	}
	slice, err := arena.alloc_slice(b.a, u8, int(new_cap))
	if err != nil {
		b.oom_hit = true
		return false
	}
	if b.len > 0 {
		if b.arena_buf != nil {
			copy(slice[:b.len], b.arena_buf[:b.len])
		} else {
			copy(slice[:b.len], b.inline_buf[:b.len])
		}
	}
	b.arena_buf = slice
	return true
}

@(private)
buf_push_byte :: #force_inline proc(b: ^Arena_Byte_Buf, c: u8) -> bool {
	if !buf_reserve(b, 1) {
		return false
	}
	if b.arena_buf != nil {
		b.arena_buf[b.len] = c
	} else {
		b.inline_buf[b.len] = c
	}
	b.len += 1
	return true
}

@(private)
buf_push_bytes :: proc(b: ^Arena_Byte_Buf, s: []u8) -> bool {
	if len(s) == 0 {
		return true
	}
	if !buf_reserve(b, u32(len(s))) {
		return false
	}
	if b.arena_buf != nil {
		copy(b.arena_buf[b.len:b.len + u32(len(s))], s)
	} else {
		copy(b.inline_buf[b.len:b.len + u32(len(s))], s)
	}
	b.len += u32(len(s))
	return true
}

@(private)
buf_push_rune :: proc(b: ^Arena_Byte_Buf, r: rune) -> bool {
	enc, n := utf8.encode_rune(r)
	return buf_push_bytes(b, enc[:n])
}

@(private)
buf_trim_trailing_blanks :: #force_inline proc "contextless" (b: ^Arena_Byte_Buf, floor: u32) #no_bounds_check {
	if b.arena_buf != nil {
		for b.len > floor && (b.arena_buf[b.len - 1] == ' ' || b.arena_buf[b.len - 1] == '\t') {
			b.len -= 1
		}
	} else {
		for b.len > floor && (b.inline_buf[b.len - 1] == ' ' || b.inline_buf[b.len - 1] == '\t') {
			b.len -= 1
		}
	}
}

// Finalize Arena_Byte_Buf into a permanent arena string (never aliases stack inline_buf).
@(private, require_results)
buf_finish :: proc(b: ^Arena_Byte_Buf) -> (string, bool) {
	if b.oom_hit {
		return "", false
	}
	if b.len == 0 {
		return "", true
	}
	if b.arena_buf != nil {
		return string(b.arena_buf[:b.len]), true
	}
	if b.a == nil {
		b.oom_hit = true
		return "", false
	}
	dst, err := arena.alloc_slice(b.a, u8, int(b.len))
	if err != nil {
		b.oom_hit = true
		return "", false
	}
	copy(dst, b.inline_buf[:b.len])
	return string(dst), true
}

// Parse n hex digits from bytes[pos:pos+n] into a u32 codepoint.
@(private, require_results)
parse_hex_digits :: proc "contextless" (bytes: []u8, pos: u32, count: u32) -> (u32, bool) #no_bounds_check {
	if u64(pos) + u64(count) > u64(len(bytes)) {
		return 0, false
	}
	val: u32 = 0
	for i in u32(0) ..< count {
		c := bytes[pos + i]
		d: u32
		switch c {
		case '0' ..= '9':
			d = u32(c - '0')
		case 'a' ..= 'f':
			d = u32(c - 'a' + 10)
		case 'A' ..= 'F':
			d = u32(c - 'A' + 10)
		case:
			return 0, false
		}
		val = (val << 4) | d
	}
	return val, true
}

// Decode a URI percent-encoded tag suffix into arena memory if '%' is present, else zero-copy.
@(private, require_results)
decode_tag_percent :: proc(a: ^arena.Arena, s: string) -> (res: string, valid: bool, oom: bool) {
	has_pct := false
	for i in 0 ..< len(s) {
		if s[i] == '%' {
			has_pct = true
			break
		}
	}
	if !has_pct {
		return s, true, false
	}
	if a == nil {
		return "", false, true
	}
	dst, err := arena.alloc_slice(a, u8, len(s))
	if err != nil {
		return "", false, true
	}
	bytes := transmute([]u8)s
	w := 0
	i := 0
	for i < len(bytes) {
		if bytes[i] == '%' {
			val, ok := parse_hex_digits(bytes, u32(i + 1), 2)
			if !ok {
				return "", false, false
			}
			dst[w] = u8(val)
			w += 1
			i += 3
		} else {
			dst[w] = bytes[i]
			w += 1
			i += 1
		}
	}
	return string(dst[:w]), true, false
}

// Resolve a YAML 1.2.2 tag token using the current document's %TAG handle table.
// Returns (resolved_tag, ok, oom).
@(private, require_results)
resolve_tag_uri :: proc(
	a: ^arena.Arena,
	handle: string,
	suffix: string,
	is_verbatim: bool,
	handles: Tag_Handle_Table,
) -> (
	resolved: string,
	ok: bool,
	oom: bool,
) {
	if is_verbatim {
		// Verbatim tag `!<...>` uses the inner URI directly.
		return suffix, true, false
	}

	// Non-specific tag `!` (empty handle and suffix == "!" or handle == "!" and suffix == "").
	if handle == "!" && len(suffix) == 0 {
		return "!", true, false
	}

	// Look up handle in document %TAG directives (O(1) hash index when large, else linear scan).
	prefix := ""
	found := false
	if len(handles.index) > 0 {
		mask := u32(len(handles.index) - 1)
		slot := u32(hash_string_seeded(handle, handles.seed)) & mask
		for {
			v := handles.index[slot]
			if v == 0 {
				break
			}
			entry := handles.entries[v - 1]
			if entry.handle == handle {
				prefix = entry.prefix
				found = true
				break
			}
			slot = (slot + 1) & mask
		}
	} else {
		for i := len(handles.entries) - 1; i >= 0; i -= 1 {
			if handles.entries[i].handle == handle {
				prefix = handles.entries[i].prefix
				found = true
				break
			}
		}
	}
	if !found {
		if handle == "!" {
			prefix = "!"
			found = true
		} else if handle == "!!" {
			prefix = TAG_YAML_PREFIX
			found = true
		}
	}
	if !found {
		return "", false, false
	}

	decoded_suffix, pct_ok, pct_oom := decode_tag_percent(a, suffix)
	if pct_oom {
		return "", false, true
	}
	if !pct_ok {
		return "", false, false
	}

	// Fast path for standard YAML Core Schema tags (zero allocation!).
	if prefix == TAG_YAML_PREFIX {
		switch decoded_suffix {
		case "null":
			return TAG_YAML_NULL, true, false
		case "bool":
			return TAG_YAML_BOOL, true, false
		case "int":
			return TAG_YAML_INT, true, false
		case "float":
			return TAG_YAML_FLOAT, true, false
		case "str":
			return TAG_YAML_STR, true, false
		case "seq":
			return TAG_YAML_SEQ, true, false
		case "map":
			return TAG_YAML_MAP, true, false
		}
	}

	if a == nil {
		return "", false, true
	}
	total_len := len(prefix) + len(decoded_suffix)
	dst, err := arena.alloc_slice(a, u8, total_len)
	if err != nil {
		return "", false, true
	}
	copy(dst[:len(prefix)], prefix)
	copy(dst[len(prefix):], decoded_suffix)
	return string(dst), true, false
}

// =============================================================================
// Strict YAML 1.2.2 Core Schema (§10.3.2) Resolution
// =============================================================================

@(private, require_results)
is_core_null :: proc "contextless" (s: string) -> bool {
	switch len(s) {
	case 0:
		return true
	case 1:
		return s[0] == '~'
	case 4:
		return s == "null" || s == "Null" || s == "NULL"
	}
	return false
}

// Strict YAML 1.2.2 boolean matching: ONLY true/True/TRUE/false/False/FALSE.
// Explicitly does NOT match YAML 1.1 Norway words (yes/no/NO/on/off/y/n).
@(private, require_results)
parse_core_bool :: proc "contextless" (s: string) -> (val: bool, ok: bool) {
	switch len(s) {
	case 4:
		if s == "true" || s == "True" || s == "TRUE" {
			return true, true
		}
	case 5:
		if s == "false" || s == "False" || s == "FALSE" {
			return false, true
		}
	}
	return false, false
}

// Strict YAML 1.2.2 Core Schema integer: `[-+]?[0-9]+`, `0o[0-7]+`, `0x[0-9a-fA-F]+`.
// Returns (val, matched_syntax, fit_i64).
@(private, require_results)
parse_core_int :: proc "contextless" (s: string) -> (val: i64, matched: bool, fit: bool) #no_bounds_check {
	n := len(s)
	if n == 0 {
		return 0, false, false
	}

	// Octal `0o[0-7]+` or Hex `0x[0-9a-fA-F]+` (no sign per YAML 1.2.2 §10.3.2).
	if n >= 3 && s[0] == '0' && (s[1] == 'o' || s[1] == 'x') {
		if s[1] == 'o' {
			acc: u64 = 0
			overflow := false
			for i in 2 ..< n {
				c := s[i]
				if c < '0' || c > '7' {
					return 0, false, false
				}
				d := u64(c - '0')
				if acc > (u64(max(i64)) - d) / 8 {
					overflow = true
				} else {
					acc = acc * 8 + d
				}
			}
			if overflow {
				return 0, true, false
			}
			return i64(acc), true, true
		}
		// Hex
		acc: u64 = 0
		overflow := false
		for i in 2 ..< n {
			c := s[i]
			d: u64
			switch c {
			case '0' ..= '9':
				d = u64(c - '0')
			case 'a' ..= 'f':
				d = u64(c - 'a' + 10)
			case 'A' ..= 'F':
				d = u64(c - 'A' + 10)
			case:
				return 0, false, false
			}
			if acc > (u64(max(i64)) - d) / 16 {
				overflow = true
			} else {
				acc = acc * 16 + d
			}
		}
		if overflow {
			return 0, true, false
		}
		return i64(acc), true, true
	}

	// Base-10 `[-+]?[0-9]+`
	i := 0
	neg := false
	if s[0] == '-' {
		neg = true
		i = 1
	} else if s[0] == '+' {
		i = 1
	}
	if i >= n {
		return 0, false, false
	}

	limit: u64 = u64(max(i64)) + 1 if neg else u64(max(i64))
	acc: u64 = 0
	overflow := false
	for i < n {
		c := s[i]
		if c < '0' || c > '9' {
			return 0, false, false
		}
		d := u64(c - '0')
		if acc > (limit - d) / 10 {
			overflow = true
		} else {
			acc = acc * 10 + d
		}
		i += 1
	}
	if overflow {
		return 0, true, false
	}
	if neg {
		if acc == u64(max(i64)) + 1 {
			return min(i64), true, true
		}
		return -i64(acc), true, true
	}
	return i64(acc), true, true
}

// Strict YAML 1.2.2 Core Schema float:
// `[-+]?(\.[0-9]+|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?` (with at least `.` or `e`/`E`)
// OR `[-+]?(\.inf|\.Inf|\.INF)` OR `\.nan|\.NaN|\.NAN`.
@(private, require_results)
parse_core_float :: proc(s: string) -> (val: f64, neg_zero: bool, ok: bool) #no_bounds_check {
	n := len(s)
	if n == 0 {
		return 0, false, false
	}

	// Special floats: .nan, .inf, +.inf, -.inf
	if n == 4 {
		if s == ".nan" || s == ".NaN" || s == ".NAN" {
			return math.nan_f64(), false, true
		}
		if s == ".inf" || s == ".Inf" || s == ".INF" {
			return math.inf_f64(1), false, true
		}
	} else if n == 5 && (s[0] == '+' || s[0] == '-') {
		tail := s[1:]
		if tail == ".inf" || tail == ".Inf" || tail == ".INF" {
			sign := -1 if s[0] == '-' else 1
			return math.inf_f64(sign), false, true
		}
	}

	// Validate exact YAML 1.2.2 float grammar before handing to strconv.parse_f64.
	i := 0
	neg := false
	if s[0] == '-' {
		neg = true
		i = 1
	} else if s[0] == '+' {
		i = 1
	}
	if i >= n {
		return 0, false, false
	}

	has_dot := false
	has_exp := false
	int_digits := 0
	frac_digits := 0

	for i < n && s[i] >= '0' && s[i] <= '9' {
		int_digits += 1
		i += 1
	}
	if i < n && s[i] == '.' {
		has_dot = true
		i += 1
		for i < n && s[i] >= '0' && s[i] <= '9' {
			frac_digits += 1
			i += 1
		}
	}
	if int_digits == 0 && frac_digits == 0 {
		return 0, false, false
	}
	if i < n && (s[i] == 'e' || s[i] == 'E') {
		has_exp = true
		i += 1
		if i < n && (s[i] == '+' || s[i] == '-') {
			i += 1
		}
		exp_digits := 0
		for i < n && s[i] >= '0' && s[i] <= '9' {
			exp_digits += 1
			i += 1
		}
		if exp_digits == 0 {
			return 0, false, false
		}
	}
	if i != n || (!has_dot && !has_exp) {
		return 0, false, false
	}

	parsed, parse_ok := strconv.parse_f64(s)
	if !parse_ok && !math.is_inf(parsed, 0) {
		return 0, false, false
	}
	is_nz := neg && parsed == 0.0
	return parsed, is_nz, true
}

// Strict base-10 integer fallback for explicit `!!float` tags (`[-+]?[0-9]+`).
// Rejects `0x`/`0o` prefixes and preserves `-0.0` + `.Negative_Zero` on `!!float -0`.
@(private, require_results)
parse_core_float_dec_int :: proc(s: string) -> (val: f64, neg_zero: bool, ok: bool) #no_bounds_check {
	n := len(s)
	if n == 0 {
		return 0, false, false
	}
	i := 0
	neg := false
	if s[0] == '-' {
		neg = true
		i = 1
	} else if s[0] == '+' {
		i = 1
	}
	if i >= n {
		return 0, false, false
	}
	for j in i ..< n {
		if s[j] < '0' || s[j] > '9' {
			return 0, false, false
		}
	}
	parsed, parse_ok := strconv.parse_f64(s)
	if !parse_ok && !math.is_inf(parsed, 0) {
		return 0, false, false
	}
	is_nz := neg && parsed == 0.0
	if is_nz {
		parsed = math.copy_sign(f64(0.0), -1.0)
	}
	return parsed, is_nz, true
}

// Construct a resolved Value from a decoded scalar string, its style, optional resolved tag,
// and exact span using YAML 1.2.2 Core Schema §10.3.2 rules.
@(private, require_results)
make_scalar_value :: proc(
	text: string,
	style: Scalar_Style,
	span: sp.Span,
	props: ^Node_Props,
	escaped: bool,
	implicit_null: bool,
) -> Value {
	base_flags: Value_Flags = {}
	if escaped {
		base_flags += {.Escaped}
	}
	if implicit_null {
		base_flags += {.Implicit_Null}
	}

	tag := props.tag if props != nil else ""

	// 1. Explicit non-specific tag `!` forces `.String` (disables Core Schema resolution).
	if tag == "!" || tag == TAG_YAML_STR {
		v := Value{
			props = props,
			span  = span,
			_len  = u32(len(text)),
			kind  = .String,
			style = style,
			flags = base_flags,
		}
		v.payload.str_ptr = raw_data(text)
		return v
	}

	// 2. Explicit Core Schema tags (`!!null`, `!!bool`, `!!int`, `!!float`) apply to any scalar style.
	if tag == TAG_YAML_NULL {
		if props != nil && (style != .Plain || escaped) {
			props.raw_text = text
			props.has_raw_text = true
		}
		return Value{
			props = props,
			span  = span,
			kind  = .Null,
			style = style,
			flags = base_flags,
		}
	}
	if tag == TAG_YAML_BOOL {
		if bval, bok := parse_core_bool(text); bok {
			if props != nil && (style != .Plain || escaped) {
				props.raw_text = text
				props.has_raw_text = true
			}
			v := Value{
				props = props,
				span  = span,
				kind  = .Bool,
				style = style,
				flags = base_flags,
			}
			v.payload.bool_val = bval
			return v
		}
	}
	if tag == TAG_YAML_INT {
		if ival, matched, fit := parse_core_int(text); matched && fit {
			if props != nil && (style != .Plain || escaped) {
				props.raw_text = text
				props.has_raw_text = true
			}
			v := Value{
				props = props,
				span  = span,
				kind  = .Int,
				style = style,
				flags = base_flags,
			}
			v.payload.int_val = ival
			return v
		}
	}
	if tag == TAG_YAML_FLOAT {
		if fval, is_nz, fok := parse_core_float(text); fok {
			if props != nil && (style != .Plain || escaped) {
				props.raw_text = text
				props.has_raw_text = true
			}
			f := base_flags
			if is_nz {
				f += {.Negative_Zero}
			}
			v := Value{
				props = props,
				span  = span,
				kind  = .Float,
				style = style,
				flags = f,
			}
			v.payload.float_val = fval
			return v
		}
		// !!float "42" / !!float -0 (strict base-10 integer representation only; rejects 0x/0o).
		if fval, is_nz, fok := parse_core_float_dec_int(text); fok {
			if props != nil && (style != .Plain || escaped) {
				props.raw_text = text
				props.has_raw_text = true
			}
			f := base_flags
			if is_nz {
				f += {.Negative_Zero}
			}
			v := Value{
				props = props,
				span  = span,
				kind  = .Float,
				style = style,
				flags = f,
			}
			v.payload.float_val = fval
			return v
		}
	}

	// 3. Any non-plain scalar or any scalar with an explicit tag (including mismatched Core Schema
	//    tags like `!!int true` or overflowing `!!int 99999999999999999999`) stays `.String` and
	//    NEVER falls through into untagged Core Schema resolution.
	if style != .Plain || len(tag) > 0 {
		v := Value{
			props = props,
			span  = span,
			_len  = u32(len(text)),
			kind  = .String,
			style = style,
			flags = base_flags,
		}
		v.payload.str_ptr = raw_data(text)
		return v
	}

	// 4. Untagged plain scalar: strict YAML 1.2.2 Core Schema with O(1) first-byte dispatch.
	if len(text) == 0 {
		return Value{
			props = props,
			span  = span,
			kind  = .Null,
			style = .Plain,
			flags = base_flags,
		}
	}

	switch text[0] {
	case '~', 'n', 'N':
		if is_core_null(text) {
			return Value{
				props = props,
				span  = span,
				kind  = .Null,
				style = .Plain,
				flags = base_flags,
			}
		}
	case 't', 'T', 'f', 'F':
		if bval, bok := parse_core_bool(text); bok {
			v := Value{
				props = props,
				span  = span,
				kind  = .Bool,
				style = .Plain,
				flags = base_flags,
			}
			v.payload.bool_val = bval
			return v
		}
	case '0' ..= '9', '+', '-':
		if ival, matched, fit := parse_core_int(text); matched {
			if fit {
				v := Value{
					props = props,
					span  = span,
					kind  = .Int,
					style = .Plain,
					flags = base_flags,
				}
				v.payload.int_val = ival
				return v
			}
			// Base-10 integer syntax larger than i64: fall back to f64 (including ±Inf overflow).
			is_radix := len(text) >= 2 && text[0] == '0' && (text[1] == 'x' || text[1] == 'o')
			if !is_radix {
				if fval, fok := strconv.parse_f64(text); fok || math.is_inf(fval, 0) {
					v := Value{
						props = props,
						span  = span,
						kind  = .Float,
						style = .Plain,
						flags = base_flags,
					}
					v.payload.float_val = fval
					return v
				}
			}
		}
		if fval, is_nz, fok := parse_core_float(text); fok {
			f := base_flags
			if is_nz {
				f += {.Negative_Zero}
			}
			v := Value{
				props = props,
				span  = span,
				kind  = .Float,
				style = .Plain,
				flags = f,
			}
			v.payload.float_val = fval
			return v
		}
	case '.':
		if fval, is_nz, fok := parse_core_float(text); fok {
			f := base_flags
			if is_nz {
				f += {.Negative_Zero}
			}
			v := Value{
				props = props,
				span  = span,
				kind  = .Float,
				style = .Plain,
				flags = f,
			}
			v.payload.float_val = fval
			return v
		}
	}

	v := Value{
		props = props,
		span  = span,
		_len  = u32(len(text)),
		kind  = .String,
		style = .Plain,
		flags = base_flags,
	}
	v.payload.str_ptr = raw_data(text)
	return v
}
