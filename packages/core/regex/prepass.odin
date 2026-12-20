#+vet explicit-allocators
#+private
package regex

import "core:unicode/utf8"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"
import "mimir:syntax"

PREPASS_INLINE_GROUPS :: 16
PREPASS_INLINE_DEPTH  :: 64

Alternative_Pos :: struct {
	disjunction_id:  u32,
	alternative_idx: u32,
}

Named_Group_Entry :: struct {
	name:     string,
	span:     sp.Span,
	alt_path: []Alternative_Pos,
}

// Pre-pass scan metadata collected before recursive-descent parsing.
Prepass_State :: struct {
	unicode_mode:         bool,
	unicode_sets_mode:    bool,
	named_capture_groups: bool,
	num_capturing_groups: u32,
	inline_groups:        [dynamic; PREPASS_INLINE_GROUPS]Named_Group_Entry,
	heap_groups:          [dynamic]Named_Group_Entry,
	group_index:          map[string]int,
	groups_spilled:       bool,
}

Unicode_Escape_Kind :: enum u8 {
	Invalid  = 0,
	Value    = 1,
	Overflow = 2,
}

@(require_results)
prepass_groups_slice :: #force_inline proc "contextless" (s: ^Prepass_State) -> []Named_Group_Entry {
	if s.groups_spilled {
		return s.heap_groups[:]
	}
	return s.inline_groups[:]
}

@(require_results)
prepass_has_group_name :: proc "contextless" (s: ^Prepass_State, name: string) -> bool {
	if s.groups_spilled {
		_, ok := s.group_index[name]
		return ok
	}
	for g in s.inline_groups {
		if len(g.name) == len(name) && g.name == name {
			return true
		}
	}
	return false
}

// Scan `r` once before parsing to count capturing groups, collect valid capturing group names,
// and validate ES2025 duplicate named capture group rules.
// Rewinds `r` back to its initial checkpoint on return.
@(require_results)
prepass_run :: proc(
	s: ^Prepass_State,
	r: ^Reader,
	unicode_mode: bool,
	unicode_sets_mode: bool,
	opts: Parse_Options,
	a: ^arena.Arena,
	bag: ^diag.Diag_Bag,
) -> bool {
	s.unicode_mode = unicode_mode
	s.unicode_sets_mode = unicode_sets_mode
	s.named_capture_groups = false
	s.num_capturing_groups = 0
	clear(&s.inline_groups)
	s.heap_groups = nil
	s.group_index = nil
	s.groups_spilled = false

	// Fast path: provably no capturing groups if no literal `(` code point exists.
	if !reader_contains(r, '(') {
		s.named_capture_groups = unicode_mode || unicode_sets_mode
		return true
	}

	saved := reader_checkpoint(r)
	defer reader_rewind(r, saved)

	max_depth := opts.max_depth if opts.max_depth > 0 else DEFAULT_MAX_DEPTH
	tracker: Alternative_Tracker = ---
	tracker_init(&tracker)

	in_escape := false
	char_class_depth: u32 = 0

	for {
		cp, has := reader_peek(r)
		if !has {
			break
		}

		if in_escape {
			in_escape = false
		} else if cp == '\\' {
			in_escape = true
		} else if cp == '[' {
			// Unicode sets allow nested classes; their `|` string separators are not disjunctions.
			if unicode_sets_mode || char_class_depth == 0 {
				char_class_depth += 1
				if unicode_sets_mode && tracker_depth(&tracker) + char_class_depth > max_depth {
					_prepass_emit_depth_limit(opts, bag, r.offset, r.offset)
					return false
				}
			}
		} else if cp == ']' {
			if char_class_depth > 0 {
				char_class_depth -= 1
			}
		} else if char_class_depth == 0 && cp == '|' {
			tracker_mark_alternative(&tracker)
		} else if char_class_depth == 0 && cp == ')' {
			tracker_exit_group(&tracker)
		} else if char_class_depth == 0 && cp == '(' {
			open_offset := r.offset
			reader_advance(r)
			if tracker_depth(&tracker) >= max_depth {
				_prepass_emit_depth_limit(opts, bag, open_offset, r.offset)
				return false
			}
			if !tracker_enter_group(&tracker, a) {
				return false
			}

			// Non-capturing groups, lookarounds, and ES2025 modifier groups do not capture.
			if reader_eat2(r, '?', ':') ||
			   reader_eat2(r, '?', '=') ||
			   reader_eat2(r, '?', '!') ||
			   reader_eat3(r, '?', '<', '=') ||
			   reader_eat3(r, '?', '<', '!') ||
			   reader_eat2(r, '?', 'i') ||
			   reader_eat2(r, '?', 'm') ||
			   reader_eat2(r, '?', 's') ||
			   reader_eat2(r, '?', '-') {
				continue
			}

			// ECMA-262 §22.2.1.1: Syntax Error if CountLeftCapturingParensWithin >= 2^32 - 1.
			if s.num_capturing_groups == max(u32) {
				if bag != nil {
					diag.bag_push(bag, diag.Diagnostic{
						span      = sp.from_bounds(opts.pattern_base_offset + open_offset, opts.pattern_base_offset + r.offset),
						source_id = opts.source_id,
						code      = diag.DIAG_R_TOO_MANY_GROUPS,
						severity  = .Error,
						tag       = "too_many_capturing_groups",
						expected  = "fewer than 2^32 - 1 capturing groups",
						found     = "capturing group overflow",
						hint      = "Use non-capturing groups (?:...) to reduce the count",
					})
				}
				return false
			}
			s.num_capturing_groups += 1

			// Named capturing group: `(?<name>...)`.
			if reader_eat2(r, '?', '<') {
				span_start := r.offset
				name_cp := reader_checkpoint(r)
				for {
					ch, ch_ok := reader_peek(r)
					if !ch_ok || ch == '>' {
						break
					}
					reader_advance(r)
				}
				span_end := r.offset

				if next_ch, next_ok := reader_peek(r); next_ok && next_ch == '>' {
					raw := reader_slice(r, span_start, span_end)
					name_units := reader_units_since(r, name_cp)
					decoded_name, name_ok := decode_capturing_group_name(raw, name_units, unicode_mode, a)
					reader_advance(r) // consume '>'

					if !name_ok {
						continue
					}

					entry_span := sp.from_bounds(opts.pattern_base_offset + span_start, opts.pattern_base_offset + span_end)
					alt_path, path_ok := tracker_snapshot_path(&tracker, a)
					if !path_ok {
						return false
					}

					if existing := prepass_find_group_ptr(s, decoded_name); existing != nil {
						if alternative_paths_can_participate(existing.alt_path, alt_path) {
							if bag != nil {
								labels, lbl_err := arena.alloc_slice(a, diag.Diag_Label, 1)
								if lbl_err == nil && len(labels) == 1 {
									labels[0] = diag.Diag_Label{
										text      = "previous capture group with same name",
										span      = existing.span,
										source_id = opts.source_id,
										kind      = .Prev_Decl,
									}
								}
								diag.bag_push(bag, diag.Diagnostic{
									span      = entry_span,
									source_id = opts.source_id,
									code      = diag.DIAG_R_DUPLICATE_GROUP_NAME,
									severity  = .Error,
									tag       = "duplicate_group_name",
									expected  = "unique capture group name in participating alternatives",
									found     = decoded_name,
									hint      = "Duplicate capture group names are only valid in separate disjunction alternatives",
									labels    = labels if lbl_err == nil else nil,
								})
							}
							return false
						}
						// Update to latest occurrence: earlier ones are pairwise exclusive with this one.
						existing.span = entry_span
						existing.alt_path = alt_path
					} else {
						if !prepass_push_group(s, Named_Group_Entry{
							name     = decoded_name,
							span     = entry_span,
							alt_path = alt_path,
						}, a) {
							return false
						}
					}
					continue
				}
			}

			continue
		}

		reader_advance(r)
	}

	// Annex B: NamedCaptureGroups is enabled when u/v is set OR at least one valid GroupName exists.
	s.named_capture_groups = unicode_mode || unicode_sets_mode || len(prepass_groups_slice(s)) > 0
	return true
}

// Decode a RegExpUnicodeEscapeSequence from cooked `units` beginning with `'u'`.
@(require_results)
decode_regexp_unicode_escape :: proc "contextless" (
	units: []Code_Point,
	unicode_mode: bool,
) -> (
	kind: Unicode_Escape_Kind,
	code_point: u32,
	length_or_digits: int,
) {
	if len(units) == 0 || units[0].value != 'u' {
		return .Invalid, 0, 0
	}

	if val, ok := decode_fixed_hex4(units, 1); ok {
		if unicode_mode &&
		   is_lead_surrogate(val) &&
		   len(units) >= 11 &&
		   units[5].value == '\\' &&
		   units[6].value == 'u' {
			if trail, trail_ok := decode_fixed_hex4(units, 7); trail_ok && is_trail_surrogate(trail) {
				return .Value, combine_surrogate_pair(val, trail), 11
			}
		}
		return .Value, val, 5
	}

	if unicode_mode && len(units) >= 2 && units[1].value == '{' {
		idx := 2
		val: u64 = 0
		for idx < len(units) {
			d, is_hex := map_hex_digit_u32(units[idx].value)
			if !is_hex {
				break
			}
			next := val * 16 + u64(d)
			if next > u64(max(u32)) {
				return .Overflow, 0, idx - 2
			}
			val = next
			idx += 1
		}
		if idx > 2 && idx < len(units) && units[idx].value == '}' && val <= 0x10FFFF {
			return .Value, u32(val), idx + 1
		}
	}

	return .Invalid, 0, 0
}

@(require_results)
map_hex_digit_u32 :: #force_inline proc "contextless" (cp: u32) -> (u32, bool) {
	switch cp {
	case '0' ..= '9':
		return cp - '0', true
	case 'a' ..= 'f':
		return cp - 'a' + 10, true
	case 'A' ..= 'F':
		return cp - 'A' + 10, true
	}
	return 0, false
}

// ECMA-262 IdentifierStartChar (`$` | `_` | UnicodeIDStart).
@(require_results)
is_regexp_id_start :: #force_inline proc "contextless" (cp: u32) -> bool {
	if cp > 0x10FFFF || is_surrogate(cp) {
		return false
	}
	return syntax.is_id_start(rune(cp))
}

// ECMA-262 IdentifierPartChar (`$` | UnicodeIDContinue | ZWNJ | ZWJ).
@(require_results)
is_regexp_id_part :: #force_inline proc "contextless" (cp: u32) -> bool {
	if cp > 0x10FFFF || is_surrogate(cp) {
		return false
	}
	return syntax.is_id_continue(rune(cp))
}

// --- Internal helpers ---

@(private = "file", require_results)
decode_fixed_hex4 :: proc "contextless" (units: []Code_Point, start: int) -> (u32, bool) {
	if start + 4 > len(units) {
		return 0, false
	}
	val: u32 = 0
	for i in 0 ..< 4 {
		d, ok := map_hex_digit_u32(units[start + i].value)
		if !ok {
			return 0, false
		}
		val = val * 16 + d
	}
	return val, true
}

@(private = "file", require_results)
decode_capturing_group_name :: proc(
	raw: string,
	units: []Code_Point,
	unicode_mode: bool,
	a: ^arena.Arena,
) -> (
	string,
	bool,
) {
	if len(units) == 0 {
		return "", false
	}

	needs_alloc := false
	for i in 0 ..< len(raw) {
		if raw[i] == '\\' {
			needs_alloc = true
			break
		}
	}

	buf: [dynamic; 64]u8
	heap_buf: [dynamic]u8
	spilled := false
	expected_utf8_len := 0

	idx := 0
	for idx < len(units) {
		val: u32
		next: int

		if units[idx].value == '\\' {
			kind, cp, length := decode_regexp_unicode_escape(units[idx + 1:], true)
			if kind != .Value {
				return "", false
			}
			val = cp
			next = idx + 1 + length
		} else {
			val = units[idx].value
			next = idx + 1
			// In non-Unicode mode, RegExpIdentifierCodePoint combines raw surrogate pairs.
			if !unicode_mode &&
			   is_lead_surrogate(val) &&
			   next < len(units) &&
			   is_trail_surrogate(units[next].value) {
				val = combine_surrogate_pair(val, units[next].value)
				next += 1
			}
		}

		valid := is_regexp_id_start(val) if idx == 0 else is_regexp_id_part(val)
		if !valid {
			return "", false
		}

		enc, w := utf8.encode_rune(rune(val))
		expected_utf8_len += w
		if needs_alloc {
			if !append_bytes_inline(&buf, &heap_buf, &spilled, enc[:w], a) {
				return "", false
			}
		}
		idx = next
	}

	if !needs_alloc && expected_utf8_len == len(raw) {
		return raw, true
	}

	if !needs_alloc {
		// Rare case: constructor literal with line continuation or cooked escape whose raw didn't contain '\\'
		// (cannot actually happen without '\\', but handled defensively).
		return raw, true
	}

	src := heap_buf[:] if spilled else buf[:]
	out, err := arena.alloc_string(a, string(src))
	if err != nil {
		return "", false
	}
	return out, true
}

@(private = "file")
_prepass_emit_depth_limit :: proc(opts: Parse_Options, bag: ^diag.Diag_Bag, start, end: u32) {
	if bag == nil {
		return
	}
	diag.bag_push(bag, diag.Diagnostic{
		span      = sp.from_bounds(opts.pattern_base_offset + start, opts.pattern_base_offset + end),
		source_id = opts.source_id,
		code      = diag.DIAG_R_DEPTH_LIMIT,
		severity  = .Error,
		tag       = "depth_limit",
		expected  = "shallower nesting",
		found     = "excessive nesting",
		hint      = "Regular expression nesting depth exceeded max_depth",
	})
}

@(private = "file", require_results)
append_bytes_inline :: proc(
	inline_buf: ^[dynamic; 64]u8,
	heap_buf: ^[dynamic]u8,
	spilled: ^bool,
	data: []u8,
	a: ^arena.Arena,
) -> bool {
	if !spilled^ {
		if len(inline_buf^) + len(data) <= cap(inline_buf^) {
			append(inline_buf, ..data)
			return true
		}
		hb, make_err := make([dynamic]u8, 0, max(128, len(inline_buf^) + len(data)), arena.allocator(a))
		if make_err != nil {
			return false
		}
		if _, copy_err := append(&hb, ..inline_buf[:]); copy_err != nil {
			return false
		}
		heap_buf^ = hb
		spilled^ = true
	}
	_, err := append(heap_buf, ..data)
	return err == nil
}

@(private = "file", require_results)
prepass_find_group_ptr :: proc "contextless" (s: ^Prepass_State, name: string) -> ^Named_Group_Entry {
	if s.groups_spilled {
		if idx, ok := s.group_index[name]; ok && idx >= 0 && idx < len(s.heap_groups) {
			return &s.heap_groups[idx]
		}
		return nil
	}
	for &g in s.inline_groups {
		if len(g.name) == len(name) && g.name == name {
			return &g
		}
	}
	return nil
}

@(private = "file", require_results)
prepass_push_group :: proc(s: ^Prepass_State, entry: Named_Group_Entry, a: ^arena.Arena) -> bool {
	if !s.groups_spilled {
		if len(s.inline_groups) < PREPASS_INLINE_GROUPS {
			append(&s.inline_groups, entry)
			return true
		}
		alloc := arena.allocator(a)
		hb, make_err := make([dynamic]Named_Group_Entry, 0, PREPASS_INLINE_GROUPS * 2, alloc)
		if make_err != nil {
			return false
		}
		if _, copy_err := append(&hb, ..s.inline_groups[:]); copy_err != nil {
			return false
		}
		idx_map, map_err := make(map[string]int, PREPASS_INLINE_GROUPS * 2, alloc)
		if map_err != nil {
			return false
		}
		for g, i in hb {
			if _, put_err := map_insert(&idx_map, g.name, i); put_err != nil {
				return false
			}
		}
		s.heap_groups = hb
		s.group_index = idx_map
		s.groups_spilled = true
	}
	idx := len(s.heap_groups)
	if _, app_err := append(&s.heap_groups, entry); app_err != nil {
		return false
	}
	if _, put_err := map_insert(&s.group_index, entry.name, idx); put_err != nil {
		return false
	}
	return true
}

@(private = "file")
Tracker_Frame :: struct {
	pos:             Alternative_Pos,
	cached_snapshot: []Alternative_Pos,
}

@(private = "file")
Alternative_Tracker :: struct {
	next_disjunction_id: u32,
	inline_stack:        [dynamic; PREPASS_INLINE_DEPTH]Tracker_Frame,
	heap_stack:          [dynamic]Tracker_Frame,
	spilled:             bool,
}

@(private = "file")
tracker_init :: proc "contextless" (t: ^Alternative_Tracker) {
	t.next_disjunction_id = 1
	clear(&t.inline_stack)
	t.heap_stack = nil
	t.spilled = false
	append(&t.inline_stack, Tracker_Frame{pos = Alternative_Pos{disjunction_id = 0, alternative_idx = 0}})
}

@(private = "file", require_results)
tracker_depth :: #force_inline proc "contextless" (t: ^Alternative_Tracker) -> u32 {
	if t.spilled {
		return u32(len(t.heap_stack))
	}
	return u32(len(t.inline_stack))
}

@(private = "file", require_results)
tracker_enter_group :: proc(t: ^Alternative_Tracker, a: ^arena.Arena) -> bool {
	frame := Tracker_Frame{pos = Alternative_Pos{disjunction_id = t.next_disjunction_id, alternative_idx = 0}}
	t.next_disjunction_id += 1
	if !t.spilled {
		if len(t.inline_stack) < PREPASS_INLINE_DEPTH {
			append(&t.inline_stack, frame)
			return true
		}
		hs, make_err := make([dynamic]Tracker_Frame, 0, PREPASS_INLINE_DEPTH * 2, arena.allocator(a))
		if make_err != nil {
			return false
		}
		if _, copy_err := append(&hs, ..t.inline_stack[:]); copy_err != nil {
			return false
		}
		t.heap_stack = hs
		t.spilled = true
	}
	_, err := append(&t.heap_stack, frame)
	return err == nil
}

@(private = "file")
tracker_exit_group :: proc "contextless" (t: ^Alternative_Tracker) {
	if t.spilled {
		if len(t.heap_stack) > 1 {
			_, _ = pop_safe(&t.heap_stack)
		}
		return
	}
	if len(t.inline_stack) > 1 {
		_, _ = pop_safe(&t.inline_stack)
	}
}

@(private = "file")
tracker_mark_alternative :: proc "contextless" (t: ^Alternative_Tracker) {
	if t.spilled {
		if len(t.heap_stack) > 0 {
			top := &t.heap_stack[len(t.heap_stack) - 1]
			top.pos.alternative_idx += 1
			top.cached_snapshot = nil
		}
		return
	}
	if len(t.inline_stack) > 0 {
		top := &t.inline_stack[len(t.inline_stack) - 1]
		top.pos.alternative_idx += 1
		top.cached_snapshot = nil
	}
}

@(private = "file", require_results)
tracker_snapshot_path :: proc(t: ^Alternative_Tracker, a: ^arena.Arena) -> ([]Alternative_Pos, bool) {
	full := t.heap_stack[:] if t.spilled else t.inline_stack[:]
	if len(full) <= 1 {
		return nil, true
	}
	// GroupSpecifier sits outside its own group's disjunction; capture enclosing alternatives only.
	parent := &full[len(full) - 2]
	if parent.cached_snapshot != nil {
		return parent.cached_snapshot, true
	}
	enclosing_len := len(full) - 1
	cloned, err := arena.alloc_slice(a, Alternative_Pos, enclosing_len)
	if err != nil {
		return nil, false
	}
	for i in 0 ..< enclosing_len {
		cloned[i] = full[i].pos
	}
	parent.cached_snapshot = cloned
	return cloned, true
}

@(private = "file", require_results)
alternative_paths_can_participate :: proc "contextless" (alt1, alt2: []Alternative_Pos) -> bool {
	n := min(len(alt1), len(alt2))
	for i in 0 ..< n {
		if alt1[i].disjunction_id != alt2[i].disjunction_id {
			// Paths diverged into separate sequential groups, not branches of the same disjunction.
			break
		}
		if alt1[i].alternative_idx != alt2[i].alternative_idx {
			return false
		}
	}
	return true
}
