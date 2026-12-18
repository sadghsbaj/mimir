#+vet explicit-allocators
package mimir_html

import "core:mem"
import "core:strings"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"

// WHATWG §13.2.5 HTML5 tokenizer states.
Tokenizer_State :: enum u8 {
	Data                       = 0,
	Rcdata                     = 1,
	Rawtext                    = 2,
	Script_Data                = 3,
	Plaintext                  = 4,
	Cdata_Section              = 5,
	Script_Data_Escaped        = 6,
	Script_Data_Double_Escaped = 7,
}

// Token kinds produced by the HTML5 tokenizer.
Token_Kind :: enum u8 {
	Eof                    = 0,
	Doctype                = 1,
	Start_Tag              = 2,
	End_Tag                = 3,
	Text                   = 4,
	Comment                = 5,
	Cdata                  = 6,
	Processing_Instruction = 7,
	Interpolation          = 8,
}

// Single HTML5 token with exact host-coordinate spans and arena-backed slices.
Token :: struct {
	kind:            Token_Kind,
	span:            sp.Span,
	name_span:       sp.Span,
	data_span:       sp.Span,
	public_id_span:  sp.Span,
	system_id_span:  sp.Span,
	raw:             string,
	name:            string,
	lower_name:      string,
	data:            string,
	public_id:       string,
	system_id:       string,
	attrs:           []Attribute,
	self_closing:    bool,
	has_entities:    bool,
	is_bogus:        bool,
	has_name:        bool,
	has_public_id:   bool,
	has_system_id:   bool,
	force_quirks:    bool,
	is_double_brace: bool,
	is_invalid_pi:   bool,
	is_unclosed:     bool,
}

// Configuration flags for the standalone HTML5 tokenizer.
Tokenizer_Options :: struct {
	initial_state:      Tokenizer_State,
	last_start_tag:     string,
	allow_cdata:        bool, // True in foreign content (SVG/MathML) or explicit CDATA mode
	emit_cdata_tokens:  bool, // True in AST builder to emit Token_Kind.Cdata instead of switching to Cdata_Section
	preserve_pi:        bool, // True to parse `<?target data?>` as Processing_Instruction
	template_exprs:     bool, // True to tokenize `{expr}` as Interpolation
	double_mustache:    bool, // True to tokenize `{{expr}}` as Interpolation
	decode_text:        bool, // True to decode character references in text/attributes
	strict_diagnostics: bool, // True to push WHATWG tokenizer parse errors to diag bag
}

// Stack-allocated HTML5 state-machine tokenizer; all allocated strings/slices live in `a`.
Tokenizer :: struct {
	a:                  ^arena.Arena,
	alloc:              mem.Allocator,
	src:                string,
	pos:                int,
	end:                int,
	base_offset:        u32,
	source_id:          sp.Source_Id,
	state:              Tokenizer_State,
	last_start_tag:     string,
	bag:                ^diag.Diag_Bag,
	allow_cdata:        bool,
	emit_cdata_tokens:  bool,
	preserve_pi:        bool,
	template_exprs:     bool,
	double_mustache:    bool,
	decode_text:        bool,
	strict_diagnostics: bool,
	error_count:        u32,
	eof_in_tag:         bool,
	eof_tag_start:      int,
	has_errors:         bool,
	oom_hit:            bool,
}

// Fallback allocator used when `tokenizer_init` is called with `a == nil`:
// rejects every allocation cleanly with `.Out_Of_Memory` instead of nil-dereferencing.
@(private = "file")
oom_allocator_proc :: proc(
	allocator_data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	_ = allocator_data
	_ = size
	_ = alignment
	_ = old_memory
	_ = old_size
	_ = loc
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		return nil, .Out_Of_Memory
	}
	return nil, .None
}

@(private = "file", require_results)
oom_allocator :: proc "contextless" () -> mem.Allocator {
	return mem.Allocator{
		procedure = oom_allocator_proc,
		data      = nil,
	}
}

// Initialize a Tokenizer over `src[start_pos:len(src)]` with host `base_offset`.
// Clamps `base_offset` / `end` so `tok_span` never overflows 32-bit span bounds,
// guards `a == nil` safely with an OOM allocator, and normalizes `opts.last_start_tag` to lowercase.
tokenizer_init :: proc(
	t: ^Tokenizer,
	a: ^arena.Arena,
	src: string,
	start_pos: int = 0,
	base_offset: u32 = 0,
	source_id: sp.Source_Id = sp.SOURCE_ID_NONE,
	bag: ^diag.Diag_Bag = nil,
	opts: Tokenizer_Options = {decode_text = true},
) {
	eff_base := min(base_offset, max(u32) - 1)
	max_len := u64(max(u32) - 1) - u64(eff_base)
	bounds_overflow := u64(base_offset) + u64(len(src)) > u64(max(u32) - 1)
	eff_end := len(src)
	if u64(eff_end) > max_len {
		eff_end = int(max_len)
	}
	eff_pos := min(max(start_pos, 0), eff_end)

	t^ = Tokenizer{
		a                  = a,
		alloc              = arena.allocator(a) if a != nil else oom_allocator(),
		src                = src,
		pos                = eff_pos,
		end                = eff_end,
		base_offset        = eff_base,
		source_id          = source_id,
		state              = opts.initial_state,
		bag                = bag,
		allow_cdata        = opts.allow_cdata,
		emit_cdata_tokens  = opts.emit_cdata_tokens,
		preserve_pi        = opts.preserve_pi,
		template_exprs     = opts.template_exprs,
		double_mustache    = opts.double_mustache,
		decode_text        = opts.decode_text,
		strict_diagnostics = opts.strict_diagnostics,
	}

	if bounds_overflow {
		t.has_errors = true
		if bag != nil {
			diag.bag_push(bag, diag.Diagnostic{
				span      = sp.empty_at(eff_base),
				source_id = source_id,
				code      = DIAG_M_HTML_FILE_TOO_LARGE,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "html.file_too_large",
				hint      = "input length or base_offset exceeds 32-bit span bounds",
			})
		}
	}

	if len(opts.last_start_tag) > 0 {
		t.last_start_tag = tok_lowercase_ascii(t, opts.last_start_tag)
	}
}

@(require_results)
tok_span :: #force_inline proc "contextless" (t: ^Tokenizer, s, e: int) -> sp.Span {
	return sp.from_bounds(t.base_offset + u32(s), t.base_offset + u32(e))
}

@(private = "file")
tok_emit_oom :: proc(t: ^Tokenizer) {
	if t.oom_hit {
		return
	}
	t.oom_hit = true
	t.has_errors = true
	if t.bag != nil {
		diag.bag_push(t.bag, diag.Diagnostic{
			span      = tok_span(t, t.pos, t.pos),
			source_id = t.source_id,
			code      = diag.DIAG_X_ENGINE_OOM,
			severity  = .Error,
			flags     = {.Fatal},
			tag       = "html.oom",
			hint      = "arena exhausted while tokenizing HTML",
		})
	}
}

@(private = "file")
tok_emit_diag :: proc(
	t: ^Tokenizer,
	code: diag.Diag_Code,
	span: sp.Span,
	tag: string,
	hint: string,
	strict_only: bool = false,
) {
	t.error_count += 1
	if strict_only && !t.strict_diagnostics {
		return
	}
	t.has_errors = true
	if t.bag != nil {
		diag.bag_push(t.bag, diag.Diagnostic{
			span      = span,
			source_id = t.source_id,
			code      = code,
			severity  = .Error,
			tag       = tag,
			hint      = hint,
		})
	}
}

// Allocate lowercase ASCII copy of `s` into tokenizer arena, or return `s` zero-copy if already lowercase.
@(private = "package", require_results)
tok_lowercase_ascii :: proc(t: ^Tokenizer, s: string) -> string #no_bounds_check {
	if len(s) == 0 {
		return s
	}
	first_up := simd_find_uppercase(s, 0, len(s))
	if first_up == len(s) {
		return s
	}
	if t.a == nil {
		tok_emit_oom(t)
		return ""
	}
	buf, err := arena.alloc_slice(t.a, u8, len(s))
	if err != nil {
		tok_emit_oom(t)
		return ""
	}
	if first_up > 0 {
		copy(buf[:first_up], s[:first_up])
	}
	for i in first_up ..< len(s) {
		buf[i] = ascii_to_lower(s[i])
	}
	return string(buf)
}

// Allocate a copy of `s` with NUL replaced by U+FFFD and CRLF/CR normalized to LF.
// Returns `s` zero-copy when neither NUL nor CR appears in `s`.
@(private = "file", require_results)
tok_normalize_nul_cr :: proc(t: ^Tokenizer, s: string, replace_nul: bool) -> string #no_bounds_check {
	if len(s) == 0 {
		return s
	}
	first := -1
	for i in 0 ..< len(s) {
		b := s[i]
		if b == '\r' || (replace_nul && b == 0) {
			first = i
			break
		}
	}
	if first < 0 {
		return s
	}

	sb, err := strings.builder_make_len_cap(0, len(s) + 8, t.alloc)
	if err != .None {
		tok_emit_oom(t)
		return s
	}
	if first > 0 {
		if _, werr := strings.write_string(&sb, s[:first]); werr != .None {
			tok_emit_oom(t)
			return s
		}
	}
	i := first
	for i < len(s) {
		b := s[i]
		if b == '\r' {
			if i + 1 < len(s) && s[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
			if _, werr := strings.write_byte(&sb, '\n'); werr != .None {
				tok_emit_oom(t)
				return s
			}
		} else if replace_nul && b == 0 {
			i += 1
			if _, werr := strings.write_string(&sb, "\uFFFD"); werr != .None {
				tok_emit_oom(t)
				return s
			}
		} else {
			run_start := i
			i += 1
			for i < len(s) {
				c := s[i]
				if c == '\r' || (replace_nul && c == 0) {
					break
				}
				i += 1
			}
			if _, werr := strings.write_string(&sb, s[run_start:i]); werr != .None {
				tok_emit_oom(t)
				return s
			}
		}
	}
	return strings.to_string(sb)
}

@(private = "file")
sb_write_str :: #force_inline proc(t: ^Tokenizer, sb: ^strings.Builder, s: string) -> bool {
	if len(s) == 0 {
		return true
	}
	if _, err := strings.write_string(sb, s); err != .None {
		tok_emit_oom(t)
		return false
	}
	return true
}

@(private = "file")
sb_write_byte :: #force_inline proc(t: ^Tokenizer, sb: ^strings.Builder, b: u8) -> bool {
	if _, err := strings.write_byte(sb, b); err != .None {
		tok_emit_oom(t)
		return false
	}
	return true
}

// Advance past a CR or CRLF sequence at `pos` (assumes `src[pos] == '\r'`).
@(private = "file", require_results)
skip_cr_or_crlf :: #force_inline proc "contextless" (src: string, pos, end: int) -> int #no_bounds_check {
	if pos + 1 < end && src[pos + 1] == '\n' {
		return pos + 2
	}
	return pos + 1
}

// Check if `src[pos:end]` starts with an ASCII case-insensitive prefix `lit`.
@(private = "file", require_results)
has_ascii_prefix_ci :: proc "contextless" (src: string, pos, end: int, lit: string) -> bool #no_bounds_check {
	if pos + len(lit) > end {
		return false
	}
	for i in 0 ..< len(lit) {
		if ascii_to_lower(src[pos + i]) != ascii_to_lower(lit[i]) {
			return false
		}
	}
	return true
}

// Check if `src[pos:end]` starts with an exact byte prefix `lit`.
@(private = "file", require_results)
has_exact_prefix :: proc "contextless" (src: string, pos, end: int, lit: string) -> bool #no_bounds_check {
	if pos + len(lit) > end {
		return false
	}
	for i in 0 ..< len(lit) {
		if src[pos + i] != lit[i] {
			return false
		}
	}
	return true
}

// Check if `src[lt_pos:end]` begins an appropriate end tag matching `t.last_start_tag`
// (i.e., `</` + `last_start_tag` case-insensitively + HTML whitespace / `/` / `>`).
@(private = "file", require_results)
is_appropriate_end_tag_at :: proc "contextless" (t: ^Tokenizer, lt_pos: int) -> bool #no_bounds_check {
	if len(t.last_start_tag) == 0 {
		return false
	}
	name_start := lt_pos + 2
	name_end := name_start + len(t.last_start_tag)
	if name_end >= t.end {
		return false
	}
	if t.src[lt_pos] != '<' || t.src[lt_pos + 1] != '/' {
		return false
	}
	for i in 0 ..< len(t.last_start_tag) {
		if ascii_to_lower(t.src[name_start + i]) != t.last_start_tag[i] {
			return false
		}
	}
	next_b := t.src[name_end]
	return is_html_whitespace(next_b) || next_b == '/' || next_b == '>'
}

// Check if `src[pos:end]` matches `lit` case-insensitively followed by HTML ws, `/`, or `>`.
@(private = "file", require_results)
matches_tag_delim_ci :: proc "contextless" (src: string, pos, end: int, lit: string) -> bool #no_bounds_check {
	after := pos + len(lit)
	if after >= end {
		return false
	}
	for i in 0 ..< len(lit) {
		if ascii_to_lower(src[pos + i]) != lit[i] {
			return false
		}
	}
	nb := src[after]
	return is_html_whitespace(nb) || nb == '/' || nb == '>'
}

// Advance the tokenizer and populate `out` in-place (avoids copying the 176B Token by value).
// Sets `out.kind = .Eof` when input is exhausted or OOM occurred.
tokenizer_next_into :: proc(t: ^Tokenizer, out: ^Token) {
	for {
		if t.oom_hit || t.pos >= t.end {
			out^ = Token{
				kind = .Eof,
				span = tok_span(t, t.pos, t.pos),
			}
			return
		}

		switch t.state {
		case .Data:
			if scan_data_state(t, out) {
				return
			}
		case .Rcdata:
			if scan_rcdata_state(t, out) {
				return
			}
		case .Rawtext:
			if scan_rawtext_state(t, out) {
				return
			}
		case .Script_Data, .Script_Data_Escaped, .Script_Data_Double_Escaped:
			if scan_script_data_state(t, out) {
				return
			}
		case .Plaintext:
			scan_plaintext_state(t, out)
			return
		case .Cdata_Section:
			if scan_cdata_section_state(t, out) {
				return
			}
		}
	}
}

// Advance the tokenizer and return the next Token. Returns `.Eof` when input is exhausted or OOM occurred.
@(require_results)
tokenizer_next :: proc(t: ^Tokenizer) -> Token {
	tok: Token
	tokenizer_next_into(t, &tok)
	return tok
}

// =============================================================================
// Data State (§13.2.5.1)
// =============================================================================

@(private = "file", require_results)
scan_data_state :: proc(t: ^Tokenizer, out: ^Token) -> bool #no_bounds_check {
	src := t.src
	end := t.end
	start := t.pos
	b := src[start]

	// Check template interpolation at start of token if enabled.
	if b == '{' && (t.template_exprs || t.double_mustache) {
		if t.double_mustache && start + 1 < end && src[start + 1] == '{' {
			scan_interpolation(t, true, out)
			return true
		}
		if t.template_exprs {
			scan_interpolation(t, false, out)
			return true
		}
	}

	// Markup open: '<'
	if b == '<' {
		if start + 1 >= end {
			tok_emit_diag(t, DIAG_M_HTML_UNEXPECTED_EOF, tok_span(t, start, end), "html.eof_before_tag_name", "unexpected EOF after `<`", strict_only = true)
			t.pos = end
			out^ = Token{
				kind = .Text,
				span = tok_span(t, start, end),
				raw  = src[start:end],
				data = src[start:end],
			}
			return true
		}

		nb := src[start + 1]
		if is_ascii_alpha(nb) {
			return scan_tag(t, false, out)
		}
		if nb == '/' {
			if start + 2 >= end {
				tok_emit_diag(t, DIAG_M_HTML_UNEXPECTED_EOF, tok_span(t, start, end), "html.eof_before_tag_name", "unexpected EOF after `</`", strict_only = true)
				t.pos = end
				out^ = Token{
					kind = .Text,
					span = tok_span(t, start, end),
					raw  = src[start:end],
					data = src[start:end],
				}
				return true
			}
			nb2 := src[start + 2]
			if is_ascii_alpha(nb2) {
				return scan_tag(t, true, out)
			}
			if nb2 == '>' {
				// `</>` -> missing-end-tag-name; emits no token in WHATWG.
				tok_emit_diag(t, DIAG_M_HTML_INVALID_TAG_NAME, tok_span(t, start, start + 3), "html.missing_end_tag_name", "empty closing tag `</>`", strict_only = true)
				t.pos = start + 3
				return false
			}
			tok_emit_diag(t, DIAG_M_HTML_BOGUS_COMMENT, tok_span(t, start, start + 2), "html.invalid_first_char_of_tag_name", "invalid character after `</`", strict_only = true)
			t.pos = start + 2
			scan_bogus_comment(t, start, out)
			return true
		}
		if nb == '!' {
			return scan_markup_declaration(t, start, out)
		}
		if nb == '?' {
			if t.preserve_pi {
				return scan_processing_instruction(t, start, out)
			}
			tok_emit_diag(t, DIAG_M_HTML_BOGUS_COMMENT, tok_span(t, start, start + 2), "html.unexpected_question_mark", "unexpected `<?` in HTML", strict_only = true)
			// Reconsume '?' in bogus comment state.
			t.pos = start + 1
			scan_bogus_comment(t, start, out)
			return true
		}
		// Any other char after '<': coalesce '<' with following plain text below.
	}

	// Scan a coalesced Data text run.
	has_template := t.template_exprs || t.double_mustache
	use_sb := false
	sb: strings.Builder
	has_entities := false
	pos := start

	for pos < end {
		next_stop := simd_find_text_stop_template(src, pos, end) if has_template else simd_find_text_stop(src, pos, end)
		if use_sb && next_stop > pos {
			if !sb_write_str(t, &sb, src[pos:next_stop]) {
				return false
			}
		}
		pos = next_stop
		if pos >= end {
			break
		}

		c := src[pos]
		if c == '<' {
			// Check if '<' starts a real tag / markup declaration / PI / end tag.
			if pos + 1 < end {
				nc := src[pos + 1]
				if is_ascii_alpha(nc) || nc == '/' || nc == '!' || nc == '?' {
					break
				}
				// Invalid first char of tag name: '<' stays as literal text; continue scanning after '<'.
				tok_emit_diag(t, DIAG_M_HTML_INVALID_TAG_NAME, tok_span(t, pos, pos + 1), "html.invalid_first_char_of_tag_name", "invalid character after `<`", strict_only = true)
				if use_sb {
					if !sb_write_byte(t, &sb, '<') {
						return false
					}
				}
				pos += 1
				continue
			}
			// '<' at EOF: emit eof-before-tag-name error, include '<' in text, finish.
			tok_emit_diag(t, DIAG_M_HTML_UNEXPECTED_EOF, tok_span(t, pos, end), "html.eof_before_tag_name", "unexpected EOF after `<`", strict_only = true)
			if use_sb {
				if !sb_write_byte(t, &sb, '<') {
					return false
				}
			}
			pos = end
			break
		}

		if c == '{' {
			if (t.double_mustache && pos + 1 < end && src[pos + 1] == '{') || t.template_exprs {
				break
			}
			if use_sb {
				if !sb_write_byte(t, &sb, '{') {
					return false
				}
			}
			pos += 1
			continue
		}

		if c == '\r' {
			if !use_sb {
				sb_err: mem.Allocator_Error
				sb, sb_err = strings.builder_make_len_cap(0, (pos - start) + 32, t.alloc)
				if sb_err != .None {
					tok_emit_oom(t)
					return false
				}
				use_sb = true
				if pos > start && !sb_write_str(t, &sb, src[start:pos]) {
					return false
				}
			}
			if !sb_write_byte(t, &sb, '\n') {
				return false
			}
			pos = skip_cr_or_crlf(src, pos, end)
			continue
		}

		if c == 0 {
			// WHATWG Data state: U+0000 is emitted as U+0000 with unexpected-null-character error.
			tok_emit_diag(t, DIAG_M_HTML_UNEXPECTED_NULL, tok_span(t, pos, pos + 1), "html.unexpected_null", "unexpected NUL character in text", strict_only = true)
			if use_sb {
				if !sb_write_byte(t, &sb, 0) {
					return false
				}
			}
			pos += 1
			continue
		}

		// c == '&'
		if !t.decode_text {
			if use_sb {
				if !sb_write_byte(t, &sb, '&') {
					return false
				}
			}
			pos += 1
			continue
		}

		ref := decode_char_ref(src, pos + 1, end, in_attr = false)
		if ref.errors != {} {
			tok_emit_diag(t, DIAG_M_HTML_INVALID_CHAR_REF, tok_span(t, pos, pos + 1 + ref.consumed), "html.invalid_char_ref", "invalid or malformed character reference", strict_only = true)
		}
		if ref.matched {
			has_entities = true
			if !use_sb {
				sb_err: mem.Allocator_Error
				sb, sb_err = strings.builder_make_len_cap(0, (pos - start) + 32, t.alloc)
				if sb_err != .None {
					tok_emit_oom(t)
					return false
				}
				use_sb = true
				if pos > start && !sb_write_str(t, &sb, src[start:pos]) {
					return false
				}
			}
			if !sb_write_str(t, &sb, entity_result_string(&ref)) {
				return false
			}
			pos += 1 + ref.consumed
		} else {
			lit_end := pos + 1 + ref.consumed
			if use_sb {
				if !sb_write_str(t, &sb, src[pos:lit_end]) {
					return false
				}
			}
			pos = lit_end
		}
	}

	t.pos = pos
	raw := src[start:pos]
	data := strings.to_string(sb) if use_sb else raw
	out^ = Token{
		kind         = .Text,
		span         = tok_span(t, start, pos),
		raw          = raw,
		data         = data,
		has_entities = has_entities,
	}
	return true
}

// =============================================================================
// Template Interpolation Scanner (`{expr}` and `{{expr}}`)
// =============================================================================

@(private = "file")
scan_interpolation :: proc(t: ^Tokenizer, is_double: bool, out: ^Token) #no_bounds_check {
	src := t.src
	end := t.end
	start := t.pos
	open_len := 2 if is_double else 1
	expr_start := start + open_len
	pos := expr_start

	brace_depth := 0
	in_quote: u8 = 0
	tpl_brace_stack: [64]int = ---
	tpl_depth := 0
	closed := false

	for pos < end {
		c := src[pos]
		if in_quote != 0 {
			if c == '\\' && pos + 1 < end {
				pos += 2
				continue
			}
			if in_quote == '`' {
				if c == '$' && pos + 1 < end && src[pos + 1] == '{' {
					if tpl_depth < len(tpl_brace_stack) {
						tpl_brace_stack[tpl_depth] = brace_depth
						tpl_depth += 1
					}
					in_quote = 0
					pos += 2
					continue
				}
				if c == '`' {
					in_quote = 0
				}
				pos += 1
				continue
			}
			if c == in_quote {
				in_quote = 0
			}
			pos += 1
			continue
		}

		// Skip JS line comments `//...\n` and block comments `/*...*/` inside expressions.
		if c == '/' && pos + 1 < end {
			nc := src[pos + 1]
			if nc == '/' {
				pos += 2
				for pos < end && src[pos] != '\n' && src[pos] != '\r' {
					pos += 1
				}
				continue
			}
			if nc == '*' {
				pos += 2
				for pos + 1 < end && !(src[pos] == '*' && src[pos + 1] == '/') {
					pos += 1
				}
				if pos + 1 < end {
					pos += 2
				} else {
					pos = end
				}
				continue
			}
		}

		if c == '"' || c == '\'' || c == '`' {
			in_quote = c
			pos += 1
			continue
		}
		if c == '{' {
			brace_depth += 1
			pos += 1
			continue
		}
		if c == '}' {
			if tpl_depth > 0 && brace_depth == tpl_brace_stack[tpl_depth - 1] {
				tpl_depth -= 1
				in_quote = '`'
				pos += 1
				continue
			}
			if brace_depth > 0 {
				brace_depth -= 1
				pos += 1
				continue
			}
			if is_double {
				if pos + 1 < end && src[pos + 1] == '}' {
					expr_end := pos
					t.pos = pos + 2
					closed = true
					out^ = Token{
						kind            = .Interpolation,
						span            = tok_span(t, start, t.pos),
						data_span       = tok_span(t, expr_start, expr_end),
						raw             = src[start:t.pos],
						data            = src[expr_start:expr_end],
						is_double_brace = true,
					}
					return
				}
				pos += 1
				continue
			}
			expr_end := pos
			t.pos = pos + 1
			closed = true
			out^ = Token{
				kind            = .Interpolation,
				span            = tok_span(t, start, t.pos),
				data_span       = tok_span(t, expr_start, expr_end),
				raw             = src[start:t.pos],
				data            = src[expr_start:expr_end],
				is_double_brace = false,
			}
			return
		}
		pos += 1
	}

	if !closed {
		tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_INTERPOLATION, tok_span(t, start, end), "html.unclosed_interpolation", "unclosed template interpolation")
	}
	t.pos = end
	out^ = Token{
		kind            = .Interpolation,
		span            = tok_span(t, start, end),
		data_span       = tok_span(t, expr_start, end),
		raw             = src[start:end],
		data            = src[expr_start:end],
		is_double_brace = is_double,
		is_unclosed     = !closed,
	}
}

// =============================================================================
// Tag & Attribute Scanner (§13.2.5.6 - §13.2.5.41)
// =============================================================================

@(private = "file", require_results)
attr_hash_fnv1a :: #force_inline proc "contextless" (s: string) -> u32 #no_bounds_check {
	h := u32(2166136261)
	for i in 0 ..< len(s) {
		h = (h ~ u32(s[i])) * 16777619
	}
	return h
}

@(private = "file")
Attr_Dedup_Table :: struct {
	slots:        []u32, // 0 = empty, idx + 1 = index into attr_dyn
	mask:         u32,
	unique_count: int,
}

@(private = "file", require_results)
attr_dedup_grow :: proc(t: ^Tokenizer, tbl: ^Attr_Dedup_Table, dyn: []Attribute, new_cap: int) -> bool #no_bounds_check {
	if t.a == nil {
		tok_emit_oom(t)
		return false
	}
	slots, err := arena.alloc_slice(t.a, u32, new_cap)
	if err != nil {
		tok_emit_oom(t)
		return false
	}
	mask := u32(new_cap - 1)
	unique := 0
	for i in 0 ..< len(dyn) {
		if dyn[i].is_duplicate {
			continue
		}
		idx := attr_hash_fnv1a(dyn[i].lower_name) & mask
		for slots[idx] != 0 {
			idx = (idx + 1) & mask
		}
		slots[idx] = u32(i + 1)
		unique += 1
	}
	tbl.slots = slots
	tbl.mask = mask
	tbl.unique_count = unique
	return true
}

@(private = "file", require_results)
scan_tag :: proc(t: ^Tokenizer, is_end: bool, out: ^Token) -> bool #no_bounds_check {
	src := t.src
	end := t.end
	start := t.pos
	pos := start + (2 if is_end else 1)

	// Tag name state (§13.2.5.8) with branchless uppercase detection.
	name_start := pos
	name_has_nul := false
	name_flags: u8 = 0
	for pos < end {
		c := src[pos]
		f := ASCII_CLASS_LUT[c]
		if (f & ASCII_FLAG_TAG_NAME_STOP) != 0 {
			if c == 0 {
				name_has_nul = true
				tok_emit_diag(t, DIAG_M_HTML_UNEXPECTED_NULL, tok_span(t, pos, pos + 1), "html.unexpected_null", "unexpected NUL in tag name", strict_only = true)
				pos += 1
				continue
			}
			break
		}
		name_flags |= f
		pos += 1
	}
	name_end := pos

	if pos >= end {
		tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_TAG, tok_span(t, start, end), "html.eof_in_tag", "unexpected EOF in tag name")
		t.eof_in_tag = true
		t.eof_tag_start = start
		t.pos = end
		return false
	}

	raw_name := src[name_start:name_end]
	tag_name := tok_normalize_nul_cr(t, raw_name, replace_nul = true) if name_has_nul else raw_name
	lower_name := tok_lowercase_ascii(t, tag_name) if (name_flags & ASCII_FLAG_UPPER) != 0 else tag_name
	if t.oom_hit {
		return false
	}

	// Fast path: `<tag>` or `</tag>` with no attributes or trailing solidus (avoids 832B attr_stack frame).
	if src[pos] == '>' {
		pos += 1
		t.pos = pos
		if !is_end {
			t.last_start_tag = lower_name
		}
		out^ = Token{
			kind       = .End_Tag if is_end else .Start_Tag,
			span       = tok_span(t, start, pos),
			name_span  = tok_span(t, name_start, name_end),
			raw        = src[start:pos],
			name       = tag_name,
			lower_name = lower_name,
		}
		return true
	}

	return scan_tag_with_attrs(t, is_end, start, name_start, name_end, pos, tag_name, lower_name, out)
}

@(private = "file", require_results)
scan_tag_with_attrs :: proc(
	t: ^Tokenizer,
	is_end: bool,
	start, name_start, name_end, start_pos: int,
	tag_name, lower_name: string,
	out: ^Token,
) -> bool #no_bounds_check {
	src := t.src
	end := t.end
	pos := start_pos

	// Parse attributes & self-closing flag using stack-backed buffer for common tags (<= 8 attrs),
	// spilling to dynamic array and switching duplicate detection to an O(1) hash table at >= 16 attrs.
	attr_stack: [8]Attribute = ---
	attr_count := 0
	attr_dyn: [dynamic]Attribute
	using_dyn := false
	dedup: Attr_Dedup_Table

	push_attr :: proc(
		t: ^Tokenizer,
		stack: ^[8]Attribute,
		count: ^int,
		dyn: ^[dynamic]Attribute,
		using_dyn: ^bool,
		dedup: ^Attr_Dedup_Table,
		attr: Attribute,
	) -> bool #no_bounds_check {
		a := attr
		if !using_dyn^ {
			for i in 0 ..< count^ {
				if stack[i].lower_name == a.lower_name {
					a.is_duplicate = true
					break
				}
			}
			if a.is_duplicate {
				tok_emit_diag(t, DIAG_M_HTML_DUPLICATE_ATTR, a.name_span, "html.duplicate_attr", "duplicate attribute name", strict_only = true)
			}
			if count^ < len(stack) {
				stack[count^] = a
				count^ += 1
				return true
			}
			d, derr := make([dynamic]Attribute, 0, 16, t.alloc)
			if derr != .None {
				tok_emit_oom(t)
				return false
			}
			if _, aerr := append(&d, ..stack[:count^]); aerr != .None {
				tok_emit_oom(t)
				return false
			}
			dyn^ = d
			using_dyn^ = true
		} else if len(dyn^) < 16 {
			for i in 0 ..< len(dyn^) {
				if dyn^[i].lower_name == a.lower_name {
					a.is_duplicate = true
					break
				}
			}
			if a.is_duplicate {
				tok_emit_diag(t, DIAG_M_HTML_DUPLICATE_ATTR, a.name_span, "html.duplicate_attr", "duplicate attribute name", strict_only = true)
			}
		} else {
			if len(dedup.slots) == 0 {
				if !attr_dedup_grow(t, dedup, dyn^[:], 64) {
					return false
				}
			} else if (dedup.unique_count + 1) * 2 > len(dedup.slots) {
				if !attr_dedup_grow(t, dedup, dyn^[:], len(dedup.slots) * 2) {
					return false
				}
			}
			idx := attr_hash_fnv1a(a.lower_name) & dedup.mask
			for {
				slot := dedup.slots[idx]
				if slot == 0 {
					dedup.slots[idx] = u32(len(dyn^) + 1)
					dedup.unique_count += 1
					break
				}
				if dyn^[slot - 1].lower_name == a.lower_name {
					a.is_duplicate = true
					tok_emit_diag(t, DIAG_M_HTML_DUPLICATE_ATTR, a.name_span, "html.duplicate_attr", "duplicate attribute name", strict_only = true)
					break
				}
				idx = (idx + 1) & dedup.mask
			}
		}
		if _, aerr := append(dyn, a); aerr != .None {
			tok_emit_oom(t)
			return false
		}
		return true
	}

	self_closing := false
	tag_closed := false

	for pos < end {
		// Before attribute name state (§13.2.5.32).
		pos = simd_skip_html_ws(src, pos, end)
		if pos >= end {
			break
		}

		c := src[pos]
		if c == '>' {
			pos += 1
			tag_closed = true
			break
		}
		if c == '/' {
			// Self-closing start tag state (§13.2.5.40).
			pos += 1
			if pos >= end {
				break
			}
			if src[pos] == '>' {
				self_closing = true
				pos += 1
				tag_closed = true
				break
			}
			tok_emit_diag(t, DIAG_M_HTML_UNEXPECTED_ATTR_CHAR, tok_span(t, pos - 1, pos), "html.unexpected_solidus_in_tag", "unexpected `/` in tag", strict_only = true)
			continue
		}

		// Start a new attribute (§13.2.5.33).
		attr_start := pos
		attr_name_has_nul := false
		attr_flags: u8 = 0
		if c == '=' {
			tok_emit_diag(t, DIAG_M_HTML_INVALID_ATTR_NAME, tok_span(t, pos, pos + 1), "html.unexpected_equals_before_attr", "unexpected `=` before attribute name", strict_only = true)
			pos += 1
		}
		for pos < end {
			ac := src[pos]
			af := ASCII_CLASS_LUT[ac]
			if (af & ASCII_FLAG_ATTR_NAME_STOP) != 0 {
				if ac == 0 {
					attr_name_has_nul = true
					tok_emit_diag(t, DIAG_M_HTML_UNEXPECTED_NULL, tok_span(t, pos, pos + 1), "html.unexpected_null", "unexpected NUL in attribute name", strict_only = true)
					pos += 1
					continue
				}
				break
			}
			attr_flags |= af
			if ac == '"' || ac == '\'' || ac == '<' {
				tok_emit_diag(t, DIAG_M_HTML_INVALID_ATTR_NAME, tok_span(t, pos, pos + 1), "html.unexpected_char_in_attr_name", "unexpected quote or `<` in attribute name", strict_only = true)
			}
			pos += 1
		}
		attr_name_end := pos
		raw_aname := src[attr_start:attr_name_end]
		aname := tok_normalize_nul_cr(t, raw_aname, replace_nul = true) if attr_name_has_nul else raw_aname
		alower := tok_lowercase_ascii(t, aname) if (attr_flags & ASCII_FLAG_UPPER) != 0 else aname
		if t.oom_hit {
			return false
		}

		// After attribute name state (§13.2.5.34).
		pos = simd_skip_html_ws(src, pos, end)
		if pos >= end {
			break
		}

		attr := Attribute{
			span           = tok_span(t, attr_start, attr_name_end),
			name_span      = tok_span(t, attr_start, attr_name_end),
			value_span     = sp.SPAN_NONE,
			raw_value_span = sp.SPAN_NONE,
			name           = aname,
			lower_name     = alower,
			quote          = .None,
			has_value      = false,
		}

		if src[pos] != '=' {
			if !push_attr(t, &attr_stack, &attr_count, &attr_dyn, &using_dyn, &dedup, attr) {
				return false
			}
			continue
		}

		// Consume '=' and enter Before attribute value state (§13.2.5.35).
		pos += 1
		pos = simd_skip_html_ws(src, pos, end)
		if pos >= end {
			break
		}

		vc := src[pos]
		if vc == '>' {
			tok_emit_diag(t, DIAG_M_HTML_MISSING_ATTR_VALUE, tok_span(t, attr_start, pos), "html.missing_attr_value", "missing attribute value after `=`")
			if !push_attr(t, &attr_stack, &attr_count, &attr_dyn, &using_dyn, &dedup, attr) {
				return false
			}
			pos += 1
			tag_closed = true
			break
		}

		if vc == '"' || vc == '\'' {
			quote_char := vc
			raw_val_start := pos
			pos += 1
			val_start := pos

			val_sb: strings.Builder
			val_use_sb := false
			val_has_entities := false
			quote_closed := false

			for pos < end {
				stop := simd_find_attr_double_stop(src, pos, end) if quote_char == '"' else simd_find_attr_single_stop(src, pos, end)
				if val_use_sb && stop > pos {
					if !sb_write_str(t, &val_sb, src[pos:stop]) {
						return false
					}
				}
				pos = stop
				if pos >= end {
					break
				}
				sc := src[pos]
				if sc == quote_char {
					quote_closed = true
					break
				}
				if sc == '\r' {
					if !val_use_sb {
						sb_err: mem.Allocator_Error
						val_sb, sb_err = strings.builder_make_len_cap(0, (pos - val_start) + 16, t.alloc)
						if sb_err != .None {
							tok_emit_oom(t)
							return false
						}
						val_use_sb = true
						if pos > val_start && !sb_write_str(t, &val_sb, src[val_start:pos]) {
							return false
						}
					}
					if !sb_write_byte(t, &val_sb, '\n') {
						return false
					}
					pos = skip_cr_or_crlf(src, pos, end)
					continue
				}
				if sc == 0 {
					tok_emit_diag(t, DIAG_M_HTML_UNEXPECTED_NULL, tok_span(t, pos, pos + 1), "html.unexpected_null", "unexpected NUL in attribute value", strict_only = true)
					if !val_use_sb {
						sb_err: mem.Allocator_Error
						val_sb, sb_err = strings.builder_make_len_cap(0, (pos - val_start) + 16, t.alloc)
						if sb_err != .None {
							tok_emit_oom(t)
							return false
						}
						val_use_sb = true
						if pos > val_start && !sb_write_str(t, &val_sb, src[val_start:pos]) {
							return false
						}
					}
					if !sb_write_str(t, &val_sb, "\uFFFD") {
						return false
					}
					pos += 1
					continue
				}
				// sc == '&'
				if !t.decode_text {
					if val_use_sb && !sb_write_byte(t, &val_sb, '&') {
						return false
					}
					pos += 1
					continue
				}
				ref := decode_char_ref(src, pos + 1, end, in_attr = true)
				if ref.errors != {} {
					tok_emit_diag(t, DIAG_M_HTML_INVALID_CHAR_REF, tok_span(t, pos, pos + 1 + ref.consumed), "html.invalid_char_ref", "invalid or malformed character reference in attribute", strict_only = true)
				}
				if ref.matched {
					val_has_entities = true
					if !val_use_sb {
						sb_err: mem.Allocator_Error
						val_sb, sb_err = strings.builder_make_len_cap(0, (pos - val_start) + 16, t.alloc)
						if sb_err != .None {
							tok_emit_oom(t)
							return false
						}
						val_use_sb = true
						if pos > val_start && !sb_write_str(t, &val_sb, src[val_start:pos]) {
							return false
						}
					}
					if !sb_write_str(t, &val_sb, entity_result_string(&ref)) {
						return false
					}
					pos += 1 + ref.consumed
				} else {
					lit_end := pos + 1 + ref.consumed
					if val_use_sb && !sb_write_str(t, &val_sb, src[pos:lit_end]) {
						return false
					}
					pos = lit_end
				}
			}

			if !quote_closed {
				// EOF inside quoted attribute value -> eof-in-tag.
				break
			}

			val_end := pos
			pos += 1 // consume closing quote
			raw_val_end := pos

			attr.quote = .Double if quote_char == '"' else .Single
			attr.has_value = true
			attr.has_entities = val_has_entities
			attr.value_span = tok_span(t, val_start, val_end)
			attr.raw_value_span = tok_span(t, raw_val_start, raw_val_end)
			attr.span = tok_span(t, attr_start, raw_val_end)
			attr.raw_value = src[val_start:val_end]
			attr.value = strings.to_string(val_sb) if val_use_sb else attr.raw_value

			if !push_attr(t, &attr_stack, &attr_count, &attr_dyn, &using_dyn, &dedup, attr) {
				return false
			}

			// After attribute value (quoted) state (§13.2.5.39).
			if pos < end {
				after_b := src[pos]
				if !is_html_whitespace(after_b) && after_b != '/' && after_b != '>' {
					tok_emit_diag(t, DIAG_M_HTML_UNEXPECTED_ATTR_CHAR, tok_span(t, pos, pos + 1), "html.missing_ws_between_attrs", "missing whitespace between attributes", strict_only = true)
				}
			}
			continue
		}

		// Unquoted attribute value state (§13.2.5.38).
		val_start := pos
		val_sb: strings.Builder
		val_use_sb := false
		val_has_entities := false
		hit_eof := false
		hit_gt := false

		for {
			if pos >= end {
				hit_eof = true
				break
			}
			sc := src[pos]
			if is_html_whitespace(sc) {
				break
			}
			if sc == '>' {
				hit_gt = true
				break
			}
			if sc == 0 {
				tok_emit_diag(t, DIAG_M_HTML_UNEXPECTED_NULL, tok_span(t, pos, pos + 1), "html.unexpected_null", "unexpected NUL in unquoted attribute value", strict_only = true)
				if !val_use_sb {
					sb_err: mem.Allocator_Error
					val_sb, sb_err = strings.builder_make_len_cap(0, (pos - val_start) + 16, t.alloc)
					if sb_err != .None {
						tok_emit_oom(t)
						return false
					}
					val_use_sb = true
					if pos > val_start && !sb_write_str(t, &val_sb, src[val_start:pos]) {
						return false
					}
				}
				if !sb_write_str(t, &val_sb, "\uFFFD") {
					return false
				}
				pos += 1
				continue
			}
			if sc == '&' {
				if !t.decode_text {
					if val_use_sb && !sb_write_byte(t, &val_sb, '&') {
						return false
					}
					pos += 1
					continue
				}
				ref := decode_char_ref(src, pos + 1, end, in_attr = true)
				if ref.errors != {} {
					tok_emit_diag(t, DIAG_M_HTML_INVALID_CHAR_REF, tok_span(t, pos, pos + 1 + ref.consumed), "html.invalid_char_ref", "invalid or malformed character reference in attribute", strict_only = true)
				}
				if ref.matched {
					val_has_entities = true
					if !val_use_sb {
						sb_err: mem.Allocator_Error
						val_sb, sb_err = strings.builder_make_len_cap(0, (pos - val_start) + 16, t.alloc)
						if sb_err != .None {
							tok_emit_oom(t)
							return false
						}
						val_use_sb = true
						if pos > val_start && !sb_write_str(t, &val_sb, src[val_start:pos]) {
							return false
						}
					}
					if !sb_write_str(t, &val_sb, entity_result_string(&ref)) {
						return false
					}
					pos += 1 + ref.consumed
				} else {
					lit_end := pos + 1 + ref.consumed
					if val_use_sb && !sb_write_str(t, &val_sb, src[pos:lit_end]) {
						return false
					}
					pos = lit_end
				}
				continue
			}
			if sc == '"' || sc == '\'' || sc == '<' || sc == '=' || sc == '`' {
				tok_emit_diag(t, DIAG_M_HTML_UNEXPECTED_ATTR_CHAR, tok_span(t, pos, pos + 1), "html.unexpected_char_in_unquoted_attr", "unexpected character in unquoted attribute value", strict_only = true)
			}
			if val_use_sb {
				if !sb_write_byte(t, &val_sb, sc) {
					return false
				}
			}
			pos += 1
		}

		if hit_eof {
			break
		}

		val_end := pos
		attr.quote = .Unquoted
		attr.has_value = true
		attr.has_entities = val_has_entities
		attr.value_span = tok_span(t, val_start, val_end)
		attr.raw_value_span = attr.value_span
		attr.span = tok_span(t, attr_start, val_end)
		attr.raw_value = src[val_start:val_end]
		attr.value = strings.to_string(val_sb) if val_use_sb else attr.raw_value

		if !push_attr(t, &attr_stack, &attr_count, &attr_dyn, &using_dyn, &dedup, attr) {
			return false
		}

		if hit_gt {
			pos += 1
			tag_closed = true
			break
		}
	}

	if !tag_closed {
		tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_TAG, tok_span(t, start, end), "html.eof_in_tag", "unexpected EOF inside tag")
		t.eof_in_tag = true
		t.eof_tag_start = start
		t.pos = end
		return false
	}

	t.pos = pos

	// Finalize attribute slice into arena.
	attrs: []Attribute
	if using_dyn {
		attrs = attr_dyn[:]
	} else if attr_count > 0 {
		if t.a == nil {
			tok_emit_oom(t)
			return false
		}
		s_attrs, aerr := arena.alloc_slice_clone_fast(t.a, attr_stack[:attr_count])
		if aerr != nil {
			tok_emit_oom(t)
			return false
		}
		attrs = s_attrs
	}

	if is_end {
		if len(attrs) > 0 {
			tok_emit_diag(t, DIAG_M_HTML_END_TAG_WITH_ATTRS, tok_span(t, start, pos), "html.end_tag_with_attrs", "end tag cannot have attributes", strict_only = true)
		}
		if self_closing {
			tok_emit_diag(t, DIAG_M_HTML_END_TAG_SELF_CLOSING, tok_span(t, start, pos), "html.end_tag_with_trailing_solidus", "end tag cannot have trailing `/`", strict_only = true)
		}
	} else {
		t.last_start_tag = lower_name
	}

	out^ = Token{
		kind         = .End_Tag if is_end else .Start_Tag,
		span         = tok_span(t, start, pos),
		name_span    = tok_span(t, name_start, name_end),
		raw          = src[start:pos],
		name         = tag_name,
		lower_name   = lower_name,
		attrs        = attrs,
		self_closing = self_closing,
	}
	return true
}

// =============================================================================
// Markup Declaration, Comments, Bogus Comments, PI, DOCTYPE (§13.2.5.42 - 67)
// =============================================================================

@(private = "file", require_results)
scan_markup_declaration :: proc(t: ^Tokenizer, start: int, out: ^Token) -> bool #no_bounds_check {
	src := t.src
	end := t.end
	after_bang := start + 2

	if has_exact_prefix(src, after_bang, end, "--") {
		t.pos = after_bang + 2
		scan_comment(t, start, out)
		return true
	}
	if has_ascii_prefix_ci(src, after_bang, end, "doctype") {
		t.pos = after_bang + 7
		scan_doctype(t, start, out)
		return true
	}
	if has_exact_prefix(src, after_bang, end, "[CDATA[") {
		if t.allow_cdata {
			t.pos = after_bang + 7
			if t.emit_cdata_tokens {
				scan_cdata_token(t, start, out)
				return true
			}
			t.state = .Cdata_Section
			return false
		}
		tok_emit_diag(t, DIAG_M_HTML_CDATA_IN_HTML, tok_span(t, start, after_bang + 7), "html.cdata_in_html_content", "CDATA section in HTML content", strict_only = true)
		if t.emit_cdata_tokens {
			t.pos = after_bang + 7
			scan_cdata_token(t, start, out)
			return true
		}
		t.pos = after_bang
		scan_bogus_comment(t, start, out)
		return true
	}

	tok_emit_diag(t, DIAG_M_HTML_BOGUS_COMMENT, tok_span(t, start, after_bang), "html.incorrectly_opened_comment", "incorrectly opened comment", strict_only = true)
	t.pos = after_bang
	scan_bogus_comment(t, start, out)
	return true
}

// Exact WHATWG §13.2.5.42-51 comment state machine with SIMD fast-skip inside Comment state.
@(private = "file")
scan_comment :: proc(t: ^Tokenizer, start: int, out: ^Token) #no_bounds_check {
	Comment_Sub :: enum u8 {
		Start,
		Start_Dash,
		Body,
		Less_Than,
		Less_Than_Bang,
		Less_Than_Bang_Dash,
		Less_Than_Bang_Dash_Dash,
		End_Dash,
		End,
		End_Bang,
	}

	src := t.src
	end := t.end
	data_start := t.pos
	pos := data_start

	// Fast path: standard `<!-- body -->` with no nested `<`, `--`, `\r`, `\x00`.
	if pos < end && src[pos] != '>' && src[pos] != '-' {
		scan_p := pos
		fast_ok := true
		for scan_p < end {
			stop := simd_find_comment_dash(src, scan_p, end)
			if stop >= end {
				fast_ok = false
				break
			}
			sc := src[stop]
			if sc == '-' && stop + 2 < end && src[stop + 1] == '-' && src[stop + 2] == '>' {
				t.pos = stop + 3
				out^ = Token{
					kind      = .Comment,
					span      = tok_span(t, start, t.pos),
					data_span = tok_span(t, data_start, stop),
					raw       = src[start:t.pos],
					data      = src[data_start:stop],
				}
				return
			}
			fast_ok = false
			break
		}
		_ = fast_ok
	}

	sb, sb_err := strings.builder_make_len_cap(0, 32, t.alloc)
	if sb_err != .None {
		tok_emit_oom(t)
		t.pos = end
		out^ = Token{kind = .Comment, span = tok_span(t, start, end)}
		return
	}

	sub := Comment_Sub.Start
	data_end := data_start

	loop: for {
		if pos >= end {
			tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_COMMENT, tok_span(t, start, end), "html.eof_in_comment", "unclosed HTML comment")
			data_end = end
			break
		}

		c := src[pos]
		switch sub {
		case .Start:
			if c == '-' {
				pos += 1
				sub = .Start_Dash
			} else if c == '>' {
				tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_COMMENT, tok_span(t, start, pos + 1), "html.abrupt_closing_of_empty_comment", "abrupt closing of empty comment", strict_only = true)
				data_end = pos
				pos += 1
				break loop
			} else {
				sub = .Body
			}

		case .Start_Dash:
			if c == '-' {
				pos += 1
				sub = .End
			} else if c == '>' {
				tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_COMMENT, tok_span(t, start, pos + 1), "html.abrupt_closing_of_empty_comment", "abrupt closing of empty comment", strict_only = true)
				data_end = pos
				pos += 1
				break loop
			} else {
				if !sb_write_byte(t, &sb, '-') {
					break loop
				}
				sub = .Body
			}

		case .Body:
			stop := simd_find_comment_dash(src, pos, end)
			if stop > pos {
				if !sb_write_str(t, &sb, src[pos:stop]) {
					break loop
				}
				pos = stop
				continue
			}
			if c == '<' {
				if !sb_write_byte(t, &sb, '<') {
					break loop
				}
				pos += 1
				sub = .Less_Than
			} else if c == '-' {
				pos += 1
				sub = .End_Dash
			} else if c == '\r' {
				if !sb_write_byte(t, &sb, '\n') {
					break loop
				}
				pos = skip_cr_or_crlf(src, pos, end)
			} else if c == 0 {
				tok_emit_diag(t, DIAG_M_HTML_UNEXPECTED_NULL, tok_span(t, pos, pos + 1), "html.unexpected_null", "unexpected NUL in comment", strict_only = true)
				if !sb_write_str(t, &sb, "\uFFFD") {
					break loop
				}
				pos += 1
			} else {
				if !sb_write_byte(t, &sb, c) {
					break loop
				}
				pos += 1
			}

		case .Less_Than:
			if c == '!' {
				if !sb_write_byte(t, &sb, '!') {
					break loop
				}
				pos += 1
				sub = .Less_Than_Bang
			} else if c == '<' {
				if !sb_write_byte(t, &sb, '<') {
					break loop
				}
				pos += 1
			} else {
				sub = .Body
			}

		case .Less_Than_Bang:
			if c == '-' {
				pos += 1
				sub = .Less_Than_Bang_Dash
			} else {
				sub = .Body
			}

		case .Less_Than_Bang_Dash:
			if c == '-' {
				pos += 1
				sub = .Less_Than_Bang_Dash_Dash
			} else {
				sub = .End_Dash
			}

		case .Less_Than_Bang_Dash_Dash:
			if c != '>' {
				tok_emit_diag(t, DIAG_M_HTML_BOGUS_COMMENT, tok_span(t, pos, pos + 1), "html.nested_comment", "nested `<!--` inside comment", strict_only = true)
			}
			sub = .End

		case .End_Dash:
			if c == '-' {
				pos += 1
				sub = .End
			} else {
				if !sb_write_byte(t, &sb, '-') {
					break loop
				}
				sub = .Body
			}

		case .End:
			if c == '>' {
				data_end = pos - 2 if pos >= data_start + 2 else data_start
				pos += 1
				break loop
			} else if c == '!' {
				pos += 1
				sub = .End_Bang
			} else if c == '-' {
				if !sb_write_byte(t, &sb, '-') {
					break loop
				}
				pos += 1
			} else {
				if !sb_write_str(t, &sb, "--") {
					break loop
				}
				sub = .Body
			}

		case .End_Bang:
			if c == '-' {
				if !sb_write_str(t, &sb, "--!") {
					break loop
				}
				pos += 1
				sub = .End_Dash
			} else if c == '>' {
				tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_COMMENT, tok_span(t, pos - 3, pos + 1), "html.incorrectly_closed_comment", "comment closed with `--!>`", strict_only = true)
				data_end = pos - 3 if pos >= data_start + 3 else data_start
				pos += 1
				break loop
			} else {
				if !sb_write_str(t, &sb, "--!") {
					break loop
				}
				sub = .Body
			}
		}
	}

	t.pos = pos
	out^ = Token{
		kind      = .Comment,
		span      = tok_span(t, start, pos),
		data_span = tok_span(t, data_start, max(data_start, data_end)),
		raw       = src[start:pos],
		data      = strings.to_string(sb),
	}
}

// Bogus comment state (§13.2.5.41): consumes until `>` or EOF; replaces NUL with U+FFFD and CR with LF.
@(private = "file")
scan_bogus_comment :: proc(t: ^Tokenizer, start: int, out: ^Token) #no_bounds_check {
	src := t.src
	end := t.end
	data_start := t.pos
	pos := data_start

	has_nul_or_cr := false
	for pos < end && src[pos] != '>' {
		if src[pos] == 0 {
			has_nul_or_cr = true
			tok_emit_diag(t, DIAG_M_HTML_UNEXPECTED_NULL, tok_span(t, pos, pos + 1), "html.unexpected_null", "unexpected NUL in bogus comment", strict_only = true)
		} else if src[pos] == '\r' {
			has_nul_or_cr = true
		}
		pos += 1
	}
	data_end := pos
	if pos < end && src[pos] == '>' {
		pos += 1
	}
	t.pos = pos

	raw_data := src[data_start:data_end]
	data := tok_normalize_nul_cr(t, raw_data, replace_nul = true) if has_nul_or_cr else raw_data
	out^ = Token{
		kind      = .Comment,
		span      = tok_span(t, start, pos),
		data_span = tok_span(t, data_start, data_end),
		raw       = src[start:pos],
		data      = data,
		is_bogus  = true,
	}
}

// Processing Instruction scanner (`<?target data?>` / `<?target>`) when `preserve_pi` is active.
// Matches 2026 html5lib-tests PI rules: ASCII-alpha target emits Processing_Instruction (EOF discards
// with `eof-in-processing-instruction`), while non-alpha after `<?` falls back to bogus comment.
@(private = "file", require_results)
scan_processing_instruction :: proc(t: ^Tokenizer, start: int, out: ^Token) -> bool #no_bounds_check {
	src := t.src
	end := t.end
	pos := start + 2

	if pos >= end {
		tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_PI, tok_span(t, start, end), "html.eof_in_pi", "unexpected EOF in processing instruction")
		t.pos = end
		return false
	}

	if !is_ascii_alpha(src[pos]) {
		tok_emit_diag(t, DIAG_M_HTML_INVALID_PI, tok_span(t, start, min(pos + 1, end)), "html.invalid_pi", "processing instruction must start with an ASCII letter immediately after `<?`")
		t.pos = start + 1
		scan_bogus_comment(t, start, out)
		return true
	}

	target_start := pos
	for pos < end && !is_html_whitespace(src[pos]) && src[pos] != '?' && src[pos] != '>' {
		pos += 1
	}
	target_end := pos

	if pos >= end {
		tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_PI, tok_span(t, start, end), "html.eof_in_pi", "unclosed processing instruction")
		t.pos = end
		return false
	}

	if src[pos] == '>' {
		pos += 1
		t.pos = pos
		out^ = Token{
			kind      = .Processing_Instruction,
			span      = tok_span(t, start, pos),
			name_span = tok_span(t, target_start, target_end),
			data_span = sp.SPAN_NONE,
			raw       = src[start:pos],
			name      = src[target_start:target_end],
			data      = "",
		}
		return true
	}

	if src[pos] == '?' && pos + 1 < end && src[pos + 1] == '>' {
		pos += 2
		t.pos = pos
		out^ = Token{
			kind      = .Processing_Instruction,
			span      = tok_span(t, start, pos),
			name_span = tok_span(t, target_start, target_end),
			data_span = sp.SPAN_NONE,
			raw       = src[start:pos],
			name      = src[target_start:target_end],
			data      = "",
		}
		return true
	}

	data_start := simd_skip_html_ws(src, pos, end)
	pos = data_start
	closed := false
	data_end := end
	for pos < end {
		if src[pos] == '>' {
			if pos > data_start && src[pos - 1] == '?' {
				data_end = pos - 1
			} else {
				data_end = pos
			}
			pos += 1
			closed = true
			break
		}
		pos += 1
	}

	if !closed {
		tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_PI, tok_span(t, start, end), "html.eof_in_pi", "unclosed processing instruction")
		t.pos = end
		return false
	}

	t.pos = pos
	raw_data := src[data_start:max(data_start, data_end)]
	data := tok_normalize_nul_cr(t, raw_data, replace_nul = true)
	out^ = Token{
		kind      = .Processing_Instruction,
		span      = tok_span(t, start, pos),
		name_span = tok_span(t, target_start, target_end),
		data_span = tok_span(t, data_start, max(data_start, data_end)),
		raw       = src[start:pos],
		name      = src[target_start:target_end],
		data      = data,
	}
	return true
}

// Standalone CDATA token scanner (`<![CDATA[...]]>`) when `emit_cdata_tokens` is true.
@(private = "file")
scan_cdata_token :: proc(t: ^Tokenizer, start: int, out: ^Token) #no_bounds_check {
	src := t.src
	end := t.end
	data_start := t.pos
	pos := data_start

	closed := false
	data_end := end
	for pos < end {
		stop := simd_find_cdata_stop(src, pos, end)
		pos = stop
		if pos >= end {
			break
		}
		if src[pos] == ']' && pos + 2 < end && src[pos + 1] == ']' && src[pos + 2] == '>' {
			data_end = pos
			pos += 3
			closed = true
			break
		}
		pos += 1
	}

	if !closed {
		tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_CDATA, tok_span(t, start, end), "html.unclosed_cdata", "unclosed CDATA section")
		data_end = end
		pos = end
	}

	t.pos = pos
	raw_data := src[data_start:data_end]
	data := tok_normalize_nul_cr(t, raw_data, replace_nul = false)
	out^ = Token{
		kind      = .Cdata,
		span      = tok_span(t, start, pos),
		data_span = tok_span(t, data_start, data_end),
		raw       = src[start:pos],
		data      = data,
	}
}

// Exact WHATWG §13.2.5.53-67 DOCTYPE state machine.
@(private = "file")
scan_doctype :: proc(t: ^Tokenizer, start: int, out: ^Token) #no_bounds_check {
	out^ = scan_doctype_val(t, start)
}

@(private = "file", require_results)
scan_doctype_val :: proc(t: ^Tokenizer, start: int) -> Token #no_bounds_check {
	src := t.src
	end := t.end
	pos := t.pos

	tok := Token{
		kind           = .Doctype,
		name_span      = sp.SPAN_NONE,
		public_id_span = sp.SPAN_NONE,
		system_id_span = sp.SPAN_NONE,
	}

	// Scan a quoted DOCTYPE public/system identifier into `out_val`/`out_span`.
	// Returns (closed_ok, hit_gt, hit_eof).
	scan_doctype_quoted :: proc(
		t: ^Tokenizer,
		pos_ptr: ^int,
		quote: u8,
	) -> (val: string, span: sp.Span, hit_gt: bool, hit_eof: bool) #no_bounds_check {
		src := t.src
		end := t.end
		p := pos_ptr^ + 1 // skip opening quote
		vstart := p
		has_nul_or_cr := false
		for p < end {
			c := src[p]
			if c == quote {
				vend := p
				pos_ptr^ = p + 1
				raw := src[vstart:vend]
				v := tok_normalize_nul_cr(t, raw, replace_nul = true) if has_nul_or_cr else raw
				return v, tok_span(t, vstart, vend), false, false
			}
			if c == '>' {
				vend := p
				pos_ptr^ = p + 1
				tok_emit_diag(t, DIAG_M_HTML_MALFORMED_DOCTYPE, tok_span(t, p, p + 1), "html.abrupt_doctype_id", "abrupt `>` in DOCTYPE identifier", strict_only = true)
				raw := src[vstart:vend]
				v := tok_normalize_nul_cr(t, raw, replace_nul = true) if has_nul_or_cr else raw
				return v, tok_span(t, vstart, vend), true, false
			}
			if c == 0 {
				has_nul_or_cr = true
				tok_emit_diag(t, DIAG_M_HTML_UNEXPECTED_NULL, tok_span(t, p, p + 1), "html.unexpected_null", "unexpected NUL in DOCTYPE identifier", strict_only = true)
			} else if c == '\r' {
				has_nul_or_cr = true
			}
			p += 1
		}
		vend := end
		pos_ptr^ = end
		tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_DOCTYPE, tok_span(t, vstart, end), "html.eof_in_doctype", "EOF inside DOCTYPE identifier", strict_only = true)
		raw := src[vstart:vend]
		v := tok_normalize_nul_cr(t, raw, replace_nul = true) if has_nul_or_cr else raw
		return v, tok_span(t, vstart, vend), false, true
	}

	// Bogus DOCTYPE helper (§13.2.5.67): consume until `>` or EOF.
	skip_bogus_doctype :: proc(t: ^Tokenizer, pos_ptr: ^int) #no_bounds_check {
		p := pos_ptr^
		for p < t.end {
			if t.src[p] == '>' {
				pos_ptr^ = p + 1
				return
			}
			if t.src[p] == 0 {
				tok_emit_diag(t, DIAG_M_HTML_UNEXPECTED_NULL, tok_span(t, p, p + 1), "html.unexpected_null", "unexpected NUL in bogus DOCTYPE", strict_only = true)
			}
			p += 1
		}
		pos_ptr^ = t.end
	}

	// DOCTYPE state (§13.2.5.53).
	if pos >= end {
		tok.force_quirks = true
		tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_DOCTYPE, tok_span(t, start, end), "html.eof_in_doctype", "unclosed DOCTYPE")
		t.pos = end
		tok.span = tok_span(t, start, end)
		tok.raw = src[start:end]
		return tok
	}

	if is_html_whitespace(src[pos]) {
		pos = simd_skip_html_ws(src, pos, end)
	} else if src[pos] != '>' {
		tok_emit_diag(t, DIAG_M_HTML_MALFORMED_DOCTYPE, tok_span(t, pos, pos + 1), "html.missing_ws_before_doctype_name", "missing whitespace before DOCTYPE name", strict_only = true)
	}

	// Before DOCTYPE name state (§13.2.5.54).
	if pos >= end {
		tok.force_quirks = true
		tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_DOCTYPE, tok_span(t, start, end), "html.eof_in_doctype", "unclosed DOCTYPE")
		t.pos = end
		tok.span = tok_span(t, start, end)
		tok.raw = src[start:end]
		return tok
	}
	if src[pos] == '>' {
		tok.force_quirks = true
		tok_emit_diag(t, DIAG_M_HTML_MALFORMED_DOCTYPE, tok_span(t, start, pos + 1), "html.missing_doctype_name", "missing DOCTYPE name", strict_only = true)
		pos += 1
		t.pos = pos
		tok.span = tok_span(t, start, pos)
		tok.raw = src[start:pos]
		return tok
	}

	// DOCTYPE name state (§13.2.5.55).
	name_start := pos
	name_has_nul := false
	for pos < end && !is_html_whitespace(src[pos]) && src[pos] != '>' {
		if src[pos] == 0 {
			name_has_nul = true
			tok_emit_diag(t, DIAG_M_HTML_UNEXPECTED_NULL, tok_span(t, pos, pos + 1), "html.unexpected_null", "unexpected NUL in DOCTYPE name", strict_only = true)
		}
		pos += 1
	}
	name_end := pos
	raw_name := src[name_start:name_end]
	norm_name := tok_normalize_nul_cr(t, raw_name, replace_nul = true) if name_has_nul else raw_name
	tok.name = tok_lowercase_ascii(t, norm_name)
	tok.lower_name = tok.name
	tok.name_span = tok_span(t, name_start, name_end)
	tok.has_name = true

	if pos >= end {
		tok.force_quirks = true
		tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_DOCTYPE, tok_span(t, start, end), "html.eof_in_doctype", "unclosed DOCTYPE")
		t.pos = end
		tok.span = tok_span(t, start, end)
		tok.raw = src[start:end]
		return tok
	}
	if src[pos] == '>' {
		pos += 1
		t.pos = pos
		tok.span = tok_span(t, start, pos)
		tok.raw = src[start:pos]
		return tok
	}

	// After DOCTYPE name state (§13.2.5.56).
	pos = simd_skip_html_ws(src, pos, end)
	if pos >= end {
		tok.force_quirks = true
		tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_DOCTYPE, tok_span(t, start, end), "html.eof_in_doctype", "unclosed DOCTYPE")
		t.pos = end
		tok.span = tok_span(t, start, end)
		tok.raw = src[start:end]
		return tok
	}
	if src[pos] == '>' {
		pos += 1
		t.pos = pos
		tok.span = tok_span(t, start, pos)
		tok.raw = src[start:pos]
		return tok
	}

	if has_ascii_prefix_ci(src, pos, end, "public") {
		pos += 6
		// After DOCTYPE public keyword (§13.2.5.57).
		if pos >= end {
			tok.force_quirks = true
			tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_DOCTYPE, tok_span(t, start, end), "html.eof_in_doctype", "unclosed DOCTYPE")
			t.pos = end
			tok.span = tok_span(t, start, end)
			tok.raw = src[start:end]
			return tok
		}
		if is_html_whitespace(src[pos]) {
			pos = simd_skip_html_ws(src, pos, end)
		} else if src[pos] == '"' || src[pos] == '\'' {
			tok_emit_diag(t, DIAG_M_HTML_MALFORMED_DOCTYPE, tok_span(t, pos, pos + 1), "html.missing_ws_after_public", "missing whitespace after PUBLIC", strict_only = true)
		} else if src[pos] == '>' {
			tok.force_quirks = true
			tok_emit_diag(t, DIAG_M_HTML_MALFORMED_DOCTYPE, tok_span(t, pos, pos + 1), "html.missing_doctype_public_id", "missing DOCTYPE public identifier", strict_only = true)
			pos += 1
			t.pos = pos
			tok.span = tok_span(t, start, pos)
			tok.raw = src[start:pos]
			return tok
		} else {
			tok.force_quirks = true
			tok_emit_diag(t, DIAG_M_HTML_MALFORMED_DOCTYPE, tok_span(t, pos, pos + 1), "html.missing_quote_before_public_id", "missing quote before DOCTYPE public identifier", strict_only = true)
			skip_bogus_doctype(t, &pos)
			t.pos = pos
			tok.span = tok_span(t, start, pos)
			tok.raw = src[start:pos]
			return tok
		}

		// Before DOCTYPE public identifier (§13.2.5.58).
		if pos >= end {
			tok.force_quirks = true
			tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_DOCTYPE, tok_span(t, start, end), "html.eof_in_doctype", "unclosed DOCTYPE")
			t.pos = end
			tok.span = tok_span(t, start, end)
			tok.raw = src[start:end]
			return tok
		}
		if src[pos] == '>' {
			tok.force_quirks = true
			tok_emit_diag(t, DIAG_M_HTML_MALFORMED_DOCTYPE, tok_span(t, pos, pos + 1), "html.missing_doctype_public_id", "missing DOCTYPE public identifier", strict_only = true)
			pos += 1
			t.pos = pos
			tok.span = tok_span(t, start, pos)
			tok.raw = src[start:pos]
			return tok
		}
		if src[pos] != '"' && src[pos] != '\'' {
			tok.force_quirks = true
			tok_emit_diag(t, DIAG_M_HTML_MALFORMED_DOCTYPE, tok_span(t, pos, pos + 1), "html.missing_quote_before_public_id", "missing quote before DOCTYPE public identifier", strict_only = true)
			skip_bogus_doctype(t, &pos)
			t.pos = pos
			tok.span = tok_span(t, start, pos)
			tok.raw = src[start:pos]
			return tok
		}

		pub_val, pub_span, hit_gt, hit_eof := scan_doctype_quoted(t, &pos, src[pos])
		tok.public_id = pub_val
		tok.public_id_span = pub_span
		tok.has_public_id = true
		if hit_gt || hit_eof {
			tok.force_quirks = true
			t.pos = pos
			tok.span = tok_span(t, start, pos)
			tok.raw = src[start:pos]
			return tok
		}

		// After DOCTYPE public identifier (§13.2.5.61).
		if pos >= end {
			tok.force_quirks = true
			tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_DOCTYPE, tok_span(t, start, end), "html.eof_in_doctype", "unclosed DOCTYPE")
			t.pos = end
			tok.span = tok_span(t, start, end)
			tok.raw = src[start:end]
			return tok
		}
		if src[pos] == '>' {
			pos += 1
			t.pos = pos
			tok.span = tok_span(t, start, pos)
			tok.raw = src[start:pos]
			return tok
		}
		if is_html_whitespace(src[pos]) {
			pos = simd_skip_html_ws(src, pos, end)
		} else if src[pos] == '"' || src[pos] == '\'' {
			tok_emit_diag(t, DIAG_M_HTML_MALFORMED_DOCTYPE, tok_span(t, pos, pos + 1), "html.missing_ws_between_ids", "missing whitespace between PUBLIC and SYSTEM identifiers", strict_only = true)
		} else {
			tok.force_quirks = true
			tok_emit_diag(t, DIAG_M_HTML_MALFORMED_DOCTYPE, tok_span(t, pos, pos + 1), "html.missing_quote_before_system_id", "unexpected character after DOCTYPE public identifier", strict_only = true)
			skip_bogus_doctype(t, &pos)
			t.pos = pos
			tok.span = tok_span(t, start, pos)
			tok.raw = src[start:pos]
			return tok
		}

		// Between DOCTYPE public and system identifiers (§13.2.5.62).
		if pos >= end {
			tok.force_quirks = true
			tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_DOCTYPE, tok_span(t, start, end), "html.eof_in_doctype", "unclosed DOCTYPE")
			t.pos = end
			tok.span = tok_span(t, start, end)
			tok.raw = src[start:end]
			return tok
		}
		if src[pos] == '>' {
			pos += 1
			t.pos = pos
			tok.span = tok_span(t, start, pos)
			tok.raw = src[start:pos]
			return tok
		}
		if src[pos] != '"' && src[pos] != '\'' {
			tok.force_quirks = true
			tok_emit_diag(t, DIAG_M_HTML_MALFORMED_DOCTYPE, tok_span(t, pos, pos + 1), "html.missing_quote_before_system_id", "missing quote before DOCTYPE system identifier", strict_only = true)
			skip_bogus_doctype(t, &pos)
			t.pos = pos
			tok.span = tok_span(t, start, pos)
			tok.raw = src[start:pos]
			return tok
		}

		sys_val, sys_span, sys_gt, sys_eof := scan_doctype_quoted(t, &pos, src[pos])
		tok.system_id = sys_val
		tok.system_id_span = sys_span
		tok.has_system_id = true
		if sys_gt || sys_eof {
			tok.force_quirks = true
			t.pos = pos
			tok.span = tok_span(t, start, pos)
			tok.raw = src[start:pos]
			return tok
		}
	} else if has_ascii_prefix_ci(src, pos, end, "system") {
		pos += 6
		// After DOCTYPE system keyword (§13.2.5.63).
		if pos >= end {
			tok.force_quirks = true
			tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_DOCTYPE, tok_span(t, start, end), "html.eof_in_doctype", "unclosed DOCTYPE")
			t.pos = end
			tok.span = tok_span(t, start, end)
			tok.raw = src[start:end]
			return tok
		}
		if is_html_whitespace(src[pos]) {
			pos = simd_skip_html_ws(src, pos, end)
		} else if src[pos] == '"' || src[pos] == '\'' {
			tok_emit_diag(t, DIAG_M_HTML_MALFORMED_DOCTYPE, tok_span(t, pos, pos + 1), "html.missing_ws_after_system", "missing whitespace after SYSTEM", strict_only = true)
		} else if src[pos] == '>' {
			tok.force_quirks = true
			tok_emit_diag(t, DIAG_M_HTML_MALFORMED_DOCTYPE, tok_span(t, pos, pos + 1), "html.missing_doctype_system_id", "missing DOCTYPE system identifier", strict_only = true)
			pos += 1
			t.pos = pos
			tok.span = tok_span(t, start, pos)
			tok.raw = src[start:pos]
			return tok
		} else {
			tok.force_quirks = true
			tok_emit_diag(t, DIAG_M_HTML_MALFORMED_DOCTYPE, tok_span(t, pos, pos + 1), "html.missing_quote_before_system_id", "missing quote before DOCTYPE system identifier", strict_only = true)
			skip_bogus_doctype(t, &pos)
			t.pos = pos
			tok.span = tok_span(t, start, pos)
			tok.raw = src[start:pos]
			return tok
		}

		// Before DOCTYPE system identifier (§13.2.5.64).
		if pos >= end {
			tok.force_quirks = true
			tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_DOCTYPE, tok_span(t, start, end), "html.eof_in_doctype", "unclosed DOCTYPE")
			t.pos = end
			tok.span = tok_span(t, start, end)
			tok.raw = src[start:end]
			return tok
		}
		if src[pos] == '>' {
			tok.force_quirks = true
			tok_emit_diag(t, DIAG_M_HTML_MALFORMED_DOCTYPE, tok_span(t, pos, pos + 1), "html.missing_doctype_system_id", "missing DOCTYPE system identifier", strict_only = true)
			pos += 1
			t.pos = pos
			tok.span = tok_span(t, start, pos)
			tok.raw = src[start:pos]
			return tok
		}
		if src[pos] != '"' && src[pos] != '\'' {
			tok.force_quirks = true
			tok_emit_diag(t, DIAG_M_HTML_MALFORMED_DOCTYPE, tok_span(t, pos, pos + 1), "html.missing_quote_before_system_id", "missing quote before DOCTYPE system identifier", strict_only = true)
			skip_bogus_doctype(t, &pos)
			t.pos = pos
			tok.span = tok_span(t, start, pos)
			tok.raw = src[start:pos]
			return tok
		}

		sys_val, sys_span, sys_gt, sys_eof := scan_doctype_quoted(t, &pos, src[pos])
		tok.system_id = sys_val
		tok.system_id_span = sys_span
		tok.has_system_id = true
		if sys_gt || sys_eof {
			tok.force_quirks = true
			t.pos = pos
			tok.span = tok_span(t, start, pos)
			tok.raw = src[start:pos]
			return tok
		}
	} else {
		tok.force_quirks = true
		tok_emit_diag(t, DIAG_M_HTML_MALFORMED_DOCTYPE, tok_span(t, pos, pos + 1), "html.invalid_char_seq_after_doctype_name", "invalid character sequence after DOCTYPE name", strict_only = true)
		skip_bogus_doctype(t, &pos)
		t.pos = pos
		tok.span = tok_span(t, start, pos)
		tok.raw = src[start:pos]
		return tok
	}

	// After DOCTYPE system identifier (§13.2.5.66).
	pos = simd_skip_html_ws(src, pos, end)
	if pos >= end {
		tok.force_quirks = true
		tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_DOCTYPE, tok_span(t, start, end), "html.eof_in_doctype", "unclosed DOCTYPE")
		t.pos = end
		tok.span = tok_span(t, start, end)
		tok.raw = src[start:end]
		return tok
	}
	if src[pos] == '>' {
		pos += 1
		t.pos = pos
		tok.span = tok_span(t, start, pos)
		tok.raw = src[start:pos]
		return tok
	}
	// Unexpected character after DOCTYPE system identifier: does NOT set force_quirks!
	tok_emit_diag(t, DIAG_M_HTML_MALFORMED_DOCTYPE, tok_span(t, pos, pos + 1), "html.unexpected_char_after_doctype_system_id", "unexpected character after DOCTYPE system identifier", strict_only = true)
	skip_bogus_doctype(t, &pos)
	t.pos = pos
	tok.span = tok_span(t, start, pos)
	tok.raw = src[start:pos]
	return tok
}

// =============================================================================
// RCDATA, RAWTEXT, Script Data, PLAINTEXT, CDATA Section States
// =============================================================================

@(private = "file", require_results)
scan_rcdata_state :: proc(t: ^Tokenizer, out: ^Token) -> bool #no_bounds_check {
	src := t.src
	end := t.end
	start := t.pos

	if is_appropriate_end_tag_at(t, start) {
		t.state = .Data
		return scan_tag(t, true, out)
	}

	use_sb := false
	sb: strings.Builder
	has_entities := false
	pos := start

	for pos < end {
		stop := simd_find_text_stop(src, pos, end)
		if use_sb && stop > pos {
			if !sb_write_str(t, &sb, src[pos:stop]) {
				return false
			}
		}
		pos = stop
		if pos >= end {
			break
		}
		c := src[pos]
		if c == '<' {
			if is_appropriate_end_tag_at(t, pos) {
				break
			}
			if use_sb && !sb_write_byte(t, &sb, '<') {
				return false
			}
			pos += 1
			continue
		}
		if c == '\r' {
			if !use_sb {
				sb_err: mem.Allocator_Error
				sb, sb_err = strings.builder_make_len_cap(0, (pos - start) + 32, t.alloc)
				if sb_err != .None {
					tok_emit_oom(t)
					return false
				}
				use_sb = true
				if pos > start && !sb_write_str(t, &sb, src[start:pos]) {
					return false
				}
			}
			if !sb_write_byte(t, &sb, '\n') {
				return false
			}
			pos = skip_cr_or_crlf(src, pos, end)
			continue
		}
		if c == 0 {
			tok_emit_diag(t, DIAG_M_HTML_UNEXPECTED_NULL, tok_span(t, pos, pos + 1), "html.unexpected_null", "unexpected NUL in RCDATA", strict_only = true)
			if !use_sb {
				sb_err: mem.Allocator_Error
				sb, sb_err = strings.builder_make_len_cap(0, (pos - start) + 32, t.alloc)
				if sb_err != .None {
					tok_emit_oom(t)
					return false
				}
				use_sb = true
				if pos > start && !sb_write_str(t, &sb, src[start:pos]) {
					return false
				}
			}
			if !sb_write_str(t, &sb, "\uFFFD") {
				return false
			}
			pos += 1
			continue
		}
		// c == '&'
		if !t.decode_text {
			if use_sb && !sb_write_byte(t, &sb, '&') {
				return false
			}
			pos += 1
			continue
		}
		ref := decode_char_ref(src, pos + 1, end, in_attr = false)
		if ref.errors != {} {
			tok_emit_diag(t, DIAG_M_HTML_INVALID_CHAR_REF, tok_span(t, pos, pos + 1 + ref.consumed), "html.invalid_char_ref", "invalid or malformed character reference", strict_only = true)
		}
		if ref.matched {
			has_entities = true
			if !use_sb {
				sb_err: mem.Allocator_Error
				sb, sb_err = strings.builder_make_len_cap(0, (pos - start) + 32, t.alloc)
				if sb_err != .None {
					tok_emit_oom(t)
					return false
				}
				use_sb = true
				if pos > start && !sb_write_str(t, &sb, src[start:pos]) {
					return false
				}
			}
			if !sb_write_str(t, &sb, entity_result_string(&ref)) {
				return false
			}
			pos += 1 + ref.consumed
		} else {
			lit_end := pos + 1 + ref.consumed
			if use_sb && !sb_write_str(t, &sb, src[pos:lit_end]) {
				return false
			}
			pos = lit_end
		}
	}

	t.pos = pos
	raw := src[start:pos]
	data := strings.to_string(sb) if use_sb else raw
	out^ = Token{
		kind         = .Text,
		span         = tok_span(t, start, pos),
		raw          = raw,
		data         = data,
		has_entities = has_entities,
	}
	return true
}

@(private = "file", require_results)
scan_rawtext_state :: proc(t: ^Tokenizer, out: ^Token) -> bool #no_bounds_check {
	src := t.src
	end := t.end
	start := t.pos

	if is_appropriate_end_tag_at(t, start) {
		t.state = .Data
		return scan_tag(t, true, out)
	}

	use_sb := false
	sb: strings.Builder
	pos := start

	for pos < end {
		stop := simd_find_rawtext_lt(src, pos, end)
		if use_sb && stop > pos {
			if !sb_write_str(t, &sb, src[pos:stop]) {
				return false
			}
		}
		pos = stop
		if pos >= end {
			break
		}
		c := src[pos]
		if c == '<' {
			if is_appropriate_end_tag_at(t, pos) {
				break
			}
			if use_sb && !sb_write_byte(t, &sb, '<') {
				return false
			}
			pos += 1
			continue
		}
		if c == '\r' {
			if !use_sb {
				sb_err: mem.Allocator_Error
				sb, sb_err = strings.builder_make_len_cap(0, (pos - start) + 32, t.alloc)
				if sb_err != .None {
					tok_emit_oom(t)
					return false
				}
				use_sb = true
				if pos > start && !sb_write_str(t, &sb, src[start:pos]) {
					return false
				}
			}
			if !sb_write_byte(t, &sb, '\n') {
				return false
			}
			pos = skip_cr_or_crlf(src, pos, end)
			continue
		}
		// c == 0
		tok_emit_diag(t, DIAG_M_HTML_UNEXPECTED_NULL, tok_span(t, pos, pos + 1), "html.unexpected_null", "unexpected NUL in RAWTEXT", strict_only = true)
		if !use_sb {
			sb_err: mem.Allocator_Error
			sb, sb_err = strings.builder_make_len_cap(0, (pos - start) + 32, t.alloc)
			if sb_err != .None {
				tok_emit_oom(t)
				return false
			}
			use_sb = true
			if pos > start && !sb_write_str(t, &sb, src[start:pos]) {
				return false
			}
		}
		if !sb_write_str(t, &sb, "\uFFFD") {
			return false
		}
		pos += 1
	}

	t.pos = pos
	raw := src[start:pos]
	data := strings.to_string(sb) if use_sb else raw
	out^ = Token{
		kind = .Text,
		span = tok_span(t, start, pos),
		raw  = raw,
		data = data,
	}
	return true
}

// Script data, Script data escaped, and Script data double-escaped states (§13.2.5.4, 15-31).
@(private = "file", require_results)
scan_script_data_state :: proc(t: ^Tokenizer, out: ^Token) -> bool #no_bounds_check {
	src := t.src
	end := t.end
	start := t.pos

	if (t.state == .Script_Data || t.state == .Script_Data_Escaped) && is_appropriate_end_tag_at(t, start) {
		t.state = .Data
		return scan_tag(t, true, out)
	}

	use_sb := false
	sb: strings.Builder
	pos := start
	state := t.state
	dash_count := 0

	for pos < end {
		if state == .Script_Data {
			stop := simd_find_rawtext_lt(src, pos, end)
			if use_sb && stop > pos {
				if !sb_write_str(t, &sb, src[pos:stop]) {
					return false
				}
			}
			pos = stop
			if pos >= end {
				break
			}
			c := src[pos]
			if c == '<' {
				if is_appropriate_end_tag_at(t, pos) {
					break
				}
				if has_exact_prefix(src, pos, end, "<!--") {
					if use_sb && !sb_write_str(t, &sb, "<!--") {
						return false
					}
					pos += 4
					state = .Script_Data_Escaped
					// WHATWG §13.2.5.19 -> §13.2.5.22: enter Script data escaped dash dash state
					// so `<!-->` and `<!--->` immediately return to `.Script_Data`.
					dash_count = 2
					continue
				}
				if use_sb && !sb_write_byte(t, &sb, '<') {
					return false
				}
				pos += 1
				continue
			}
			if c == '\r' {
				if !use_sb {
					sb_err: mem.Allocator_Error
					sb, sb_err = strings.builder_make_len_cap(0, (pos - start) + 32, t.alloc)
					if sb_err != .None {
						tok_emit_oom(t)
						return false
					}
					use_sb = true
					if pos > start && !sb_write_str(t, &sb, src[start:pos]) {
						return false
					}
				}
				if !sb_write_byte(t, &sb, '\n') {
					return false
				}
				pos = skip_cr_or_crlf(src, pos, end)
				continue
			}
			// c == 0
			tok_emit_diag(t, DIAG_M_HTML_UNEXPECTED_NULL, tok_span(t, pos, pos + 1), "html.unexpected_null", "unexpected NUL in script data", strict_only = true)
			if !use_sb {
				sb_err: mem.Allocator_Error
				sb, sb_err = strings.builder_make_len_cap(0, (pos - start) + 32, t.alloc)
				if sb_err != .None {
					tok_emit_oom(t)
					return false
				}
				use_sb = true
				if pos > start && !sb_write_str(t, &sb, src[start:pos]) {
					return false
				}
			}
			if !sb_write_str(t, &sb, "\uFFFD") {
				return false
			}
			pos += 1
			continue
		}

		// Script_Data_Escaped or Script_Data_Double_Escaped.
		if dash_count == 0 {
			stop := simd_find_script_escaped_stop(src, pos, end)
			if use_sb && stop > pos {
				if !sb_write_str(t, &sb, src[pos:stop]) {
					return false
				}
			}
			pos = stop
			if pos >= end {
				break
			}
		}

		c := src[pos]
		if c == '-' {
			if use_sb && !sb_write_byte(t, &sb, '-') {
				return false
			}
			if dash_count < 2 {
				dash_count += 1
			}
			pos += 1
			continue
		}
		if c == '>' && dash_count == 2 {
			if use_sb && !sb_write_byte(t, &sb, '>') {
				return false
			}
			dash_count = 0
			state = .Script_Data
			pos += 1
			continue
		}
		dash_count = 0

		if c == '<' {
			if state == .Script_Data_Escaped {
				if is_appropriate_end_tag_at(t, pos) {
					break
				}
				if matches_tag_delim_ci(src, pos + 1, end, "script") {
					// Enter Script_Data_Double_Escaped (consume "<script" + delimiter).
					if use_sb && !sb_write_str(t, &sb, src[pos:pos + 7]) {
						return false
					}
					pos += 7
					state = .Script_Data_Double_Escaped
					continue
				}
			} else {
				// Script_Data_Double_Escaped: `</script[ws|/|> ]` returns to Script_Data_Escaped.
				if pos + 2 < end && src[pos + 1] == '/' && matches_tag_delim_ci(src, pos + 2, end, "script") {
					if use_sb && !sb_write_str(t, &sb, src[pos:pos + 8]) {
						return false
					}
					pos += 8
					state = .Script_Data_Escaped
					continue
				}
			}
			if use_sb && !sb_write_byte(t, &sb, '<') {
				return false
			}
			pos += 1
			continue
		}

		if c == '\r' {
			if !use_sb {
				sb_err: mem.Allocator_Error
				sb, sb_err = strings.builder_make_len_cap(0, (pos - start) + 32, t.alloc)
				if sb_err != .None {
					tok_emit_oom(t)
					return false
				}
				use_sb = true
				if pos > start && !sb_write_str(t, &sb, src[start:pos]) {
					return false
				}
			}
			if !sb_write_byte(t, &sb, '\n') {
				return false
			}
			pos = skip_cr_or_crlf(src, pos, end)
			continue
		}

		if c == 0 {
			tok_emit_diag(t, DIAG_M_HTML_UNEXPECTED_NULL, tok_span(t, pos, pos + 1), "html.unexpected_null", "unexpected NUL in script data", strict_only = true)
			if !use_sb {
				sb_err: mem.Allocator_Error
				sb, sb_err = strings.builder_make_len_cap(0, (pos - start) + 32, t.alloc)
				if sb_err != .None {
					tok_emit_oom(t)
					return false
				}
				use_sb = true
				if pos > start && !sb_write_str(t, &sb, src[start:pos]) {
					return false
				}
			}
			if !sb_write_str(t, &sb, "\uFFFD") {
				return false
			}
			pos += 1
			continue
		}

		if use_sb && !sb_write_byte(t, &sb, c) {
			return false
		}
		pos += 1
	}

	t.pos = pos
	t.state = state
	raw := src[start:pos]
	data := strings.to_string(sb) if use_sb else raw
	out^ = Token{
		kind = .Text,
		span = tok_span(t, start, pos),
		raw  = raw,
		data = data,
	}
	return true
}

// PLAINTEXT state (§13.2.5.5): consumes all remaining bytes as text; replaces NUL with U+FFFD and CR with LF.
@(private = "file")
scan_plaintext_state :: proc(t: ^Tokenizer, out: ^Token) #no_bounds_check {
	src := t.src
	start := t.pos
	end := t.end
	t.pos = end

	raw := src[start:end]
	data := tok_normalize_nul_cr(t, raw, replace_nul = true)
	out^ = Token{
		kind = .Text,
		span = tok_span(t, start, end),
		raw  = raw,
		data = data,
	}
}

// CDATA section state (§13.2.5.68-70): emits text until `]]>`, then switches back to Data state.
@(private = "file", require_results)
scan_cdata_section_state :: proc(t: ^Tokenizer, out: ^Token) -> bool #no_bounds_check {
	src := t.src
	end := t.end
	start := t.pos

	if has_exact_prefix(src, start, end, "]]>") {
		t.pos = start + 3
		t.state = .Data
		return false
	}

	pos := start
	has_cr := false
	closed := false
	data_end := end

	for pos < end {
		stop := simd_find_cdata_stop(src, pos, end)
		pos = stop
		if pos >= end {
			break
		}
		c := src[pos]
		if c == ']' && pos + 2 < end && src[pos + 1] == ']' && src[pos + 2] == '>' {
			data_end = pos
			closed = true
			break
		}
		if c == '\r' {
			has_cr = true
		}
		pos += 1
	}

	if closed {
		t.pos = data_end + 3
		t.state = .Data
	} else {
		data_end = end
		t.pos = end
		tok_emit_diag(t, DIAG_M_HTML_UNCLOSED_CDATA, tok_span(t, start, end), "html.eof_in_cdata", "unexpected EOF in CDATA section", strict_only = true)
	}

	raw := src[start:data_end]
	if len(raw) == 0 {
		return false
	}
	data := tok_normalize_nul_cr(t, raw, replace_nul = false) if has_cr else raw
	out^ = Token{
		kind = .Text,
		span = tok_span(t, start, data_end),
		raw  = raw,
		data = data,
	}
	return true
}
