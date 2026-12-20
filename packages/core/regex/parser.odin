#+vet explicit-allocators
package regex

import "core:unicode/utf8"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"

// Default maximum nesting depth for groups and v-mode nested character classes.
DEFAULT_MAX_DEPTH :: u32(512)

// Options configuring span offsets, source attribution, and nesting guard.
Parse_Options :: struct {
	pattern_base_offset: u32,
	flags_base_offset:   u32,
	source_id:           sp.Source_Id,
	max_depth:           u32,
}

// Output of parsing a regular expression pattern and optional flags.
Parse_Result :: struct {
	pattern:              ^Pattern,
	flags:                Flags,
	num_capturing_groups: u32,
	has_errors:           bool,
}

// Parse a raw regular expression `pattern` with pre-validated `flags` into `a`.
@(require_results)
parse_pattern :: proc(
	a: ^arena.Arena,
	pattern: string,
	flags: Flags,
	opts: Parse_Options = {},
	bag: ^diag.Diag_Bag = nil,
) -> Parse_Result {
	unicode_sets_mode := .Unicode_Sets in flags
	unicode_mode := (.Unicode in flags) || unicode_sets_mode

	effective_pattern := "(?:)" if len(pattern) == 0 else pattern
	reader: Reader = ---
	reader_init_literal(&reader, effective_pattern, unicode_mode, a)
	if reader.oom {
		return Parse_Result{flags = flags, has_errors = true}
	}

	return parse_with_reader(a, &reader, flags, unicode_mode, unicode_sets_mode, opts, bag)
}

// Fast-path validation for regular expression `pattern` with pre-validated `flags`.
// Returns the exact same `ok` result and pushes identical diagnostics to `bag` as `parse_pattern`,
// skipping AST construction and arena allocation for common valid ASCII patterns.
@(require_results)
validate_pattern :: proc(
	a: ^arena.Arena,
	pattern: string,
	flags: Flags,
	opts: Parse_Options = {},
	bag: ^diag.Diag_Bag = nil,
) -> (ok: bool) {
	if opts.max_depth == 0 || opts.max_depth >= 2 {
		if len(pattern) == 0 {
			return true
		}
		if !(.Unicode_Sets in flags) && _validate_ascii_fast(pattern, .Unicode in flags) {
			return true
		}
	}
	res := parse_pattern(a, pattern, flags, opts, bag)
	return !res.has_errors
}

@(private = "file", require_results)
_validate_ascii_fast :: proc "contextless" (pattern: string, unicode_mode: bool) -> bool #no_bounds_check {
	n := len(pattern)
	i := 0
	prev_quantifiable := false

	for i < n {
		b := pattern[i]
		if b >= 0x80 {
			return false
		}
		switch b {
		case '\\', '(', ')', '{', '}', '\r', '\n':
			return false
		case '^', '$', '|':
			prev_quantifiable = false
			i += 1
		case '*', '+', '?':
			if !prev_quantifiable {
				return false
			}
			i += 1
			if i < n && pattern[i] == '?' {
				i += 1
			}
			prev_quantifiable = false
		case '[':
			i += 1
			if i < n && pattern[i] == '^' {
				i += 1
			}
			closed := false
			for i < n {
				c := pattern[i]
				if c == ']' {
					i += 1
					closed = true
					break
				}
				if c >= 0x80 || c == '\\' || c == '\r' || c == '\n' {
					return false
				}
				lo := c
				i += 1
				if i < n && pattern[i] == '-' {
					if i + 1 >= n {
						return false
					}
					hi := pattern[i + 1]
					if hi == ']' {
						i += 1
					} else {
						if hi >= 0x80 || hi == '\\' || hi == '\r' || hi == '\n' || lo > hi {
							return false
						}
						i += 2
					}
				}
			}
			if !closed {
				return false
			}
			prev_quantifiable = true
		case ']':
			if unicode_mode {
				return false
			}
			prev_quantifiable = true
			i += 1
		case:
			prev_quantifiable = true
			i += 1
		}
	}
	return true
}

// Parse a `/pattern/flags` literal: validates `flags_text` first, then parses `pattern`.
@(require_results)
parse_literal :: proc(
	a: ^arena.Arena,
	pattern: string,
	flags_text: string,
	opts: Parse_Options = {},
	bag: ^diag.Diag_Bag = nil,
) -> Parse_Result {
	flags, flags_ok := parse_flags(flags_text, opts, bag)
	if !flags_ok {
		return Parse_Result{has_errors = true}
	}
	return parse_pattern(a, pattern, flags, opts, bag)
}

// Parse `new RegExp(pattern_lit, flags_lit)` constructor string/template literal arguments.
// Both `pattern_lit` and (when `has_flags`) `flags_lit` must be quoted strings (`"..."`/`'...'`)
// or untagged no-substitution templates (`` `...` ``).
@(require_results)
parse_constructor :: proc(
	a: ^arena.Arena,
	pattern_lit: string,
	flags_lit: string,
	has_flags: bool,
	opts: Parse_Options = {},
	bag: ^diag.Diag_Bag = nil,
) -> Parse_Result {
	flags: Flags
	if has_flags {
		flags_reader: Reader = ---
		if !reader_init_constructor(&flags_reader, flags_lit, true, a) {
			if bag != nil {
				diag.bag_push(bag, diag.Diagnostic{
					span      = sp.from_bounds(opts.flags_base_offset, opts.flags_base_offset + u32(len(flags_lit))),
					source_id = opts.source_id,
					code      = diag.DIAG_R_INVALID_INPUT,
					severity  = .Error,
					tag       = "invalid_flags_literal",
					expected  = "valid string or untagged template literal",
					found     = flags_lit,
					hint      = "RegExp constructor flags must be a valid string or no-substitution template literal",
				})
			}
			return Parse_Result{has_errors = true}
		}

		flags_ok: bool
		flags, flags_ok = parse_flags_from_reader(&flags_reader, opts, bag)
		if !flags_ok {
			return Parse_Result{has_errors = true}
		}
	}

	unicode_sets_mode := .Unicode_Sets in flags
	unicode_mode := (.Unicode in flags) || unicode_sets_mode

	reader: Reader = ---
	if !reader_init_constructor(&reader, pattern_lit, unicode_mode, a) {
		if bag != nil {
			diag.bag_push(bag, diag.Diagnostic{
				span      = sp.from_bounds(opts.pattern_base_offset, opts.pattern_base_offset + u32(len(pattern_lit))),
				source_id = opts.source_id,
				code      = diag.DIAG_R_INVALID_INPUT,
				severity  = .Error,
				tag       = "invalid_pattern_literal",
				expected  = "valid string or untagged template literal",
				found     = pattern_lit,
				hint      = "RegExp constructor pattern must be a valid string or no-substitution template literal",
			})
		}
		return Parse_Result{flags = flags, has_errors = true}
	}

	// Empty cooked value (e.g. `""` or line-continuation-only `"\\\n"`) normalizes to `(?:)`.
	if _, has := reader_peek(&reader); !has {
		_ = reader_init_constructor(&reader, `"(?:)"`, unicode_mode, a)
	}

	return parse_with_reader(a, &reader, flags, unicode_mode, unicode_sets_mode, opts, bag)
}

// =============================================================================
// Internal Recursive-Descent Pattern Parser
// =============================================================================

@(private = "file")
SMALL_BUF_CAP :: 8

@(private = "file")
Small_Buf :: struct($T: typeid) {
	inline_items: [dynamic; SMALL_BUF_CAP]T,
	heap_items:   [dynamic]T,
	spilled:      bool,
}

@(private = "file")
small_buf_push :: #force_inline proc(b: ^Small_Buf($T), val: T, p: ^Pattern_Parser) {
	if !b.spilled {
		if len(b.inline_items) < SMALL_BUF_CAP {
			append(&b.inline_items, val)
			return
		}
		hb, make_err := make([dynamic]T, 0, SMALL_BUF_CAP * 2, arena.allocator(p.a))
		if make_err != nil {
			p.has_errors = true
			return
		}
		if _, copy_err := append(&hb, ..b.inline_items[:]); copy_err != nil {
			p.has_errors = true
			return
		}
		b.heap_items = hb
		b.spilled = true
	}
	if _, err := append(&b.heap_items, val); err != nil {
		p.has_errors = true
	}
}

@(private = "file", require_results)
small_buf_to_slice :: proc(b: ^Small_Buf($T), p: ^Pattern_Parser) -> []T {
	if b.spilled {
		return b.heap_items[:]
	}
	if len(b.inline_items) == 0 {
		return nil
	}
	res, err := arena.alloc_slice_clone(p.a, b.inline_items[:])
	if err != nil {
		p.has_errors = true
		return nil
	}
	return res
}

@(private = "file")
Pattern_Parser :: struct {
	a:                       ^arena.Arena,
	r:                       ^Reader,
	state:                   Prepass_State,
	opts:                    Parse_Options,
	bag:                     ^diag.Diag_Bag,
	max_depth:               u32,
	depth:                   u32,
	has_errors:              bool,
	general_category_string: string,
}

@(private = "file")
Class_Atom :: union {
	Character,
	^Character_Class_Escape,
	^Unicode_Property_Escape,
}

@(private = "file", require_results)
parse_with_reader :: proc(
	a: ^arena.Arena,
	r: ^Reader,
	flags: Flags,
	unicode_mode: bool,
	unicode_sets_mode: bool,
	opts: Parse_Options,
	bag: ^diag.Diag_Bag,
) -> Parse_Result {
	if r.oom {
		return Parse_Result{flags = flags, has_errors = true}
	}

	p: Pattern_Parser = ---
	p.a = a
	p.r = r
	p.opts = opts
	p.bag = bag
	p.max_depth = opts.max_depth if opts.max_depth > 0 else DEFAULT_MAX_DEPTH
	p.depth = 0
	p.has_errors = false
	p.general_category_string = ""

	if !prepass_run(&p.state, r, unicode_mode, unicode_sets_mode, opts, a, bag) {
		return Parse_Result{
			flags                = flags,
			num_capturing_groups = p.state.num_capturing_groups,
			has_errors           = true,
		}
	}

	span_start := p.r.offset
	disj, ok := parse_disjunction(&p)
	if !ok || p.has_errors {
		return Parse_Result{
			flags                = flags,
			num_capturing_groups = p.state.num_capturing_groups,
			has_errors           = true,
		}
	}

	if _, rem := reader_peek(p.r); rem {
		pos := p.r.offset
		parser_error(
			&p,
			diag.DIAG_R_INVALID_PATTERN,
			pos,
			pos,
			"incomplete_pattern",
			"end of pattern",
			reader_slice(p.r, pos, min(pos + 1, u32(len(p.r.source_text)))),
			"Unexpected trailing character; check for unbalanced delimiters or invalid escapes",
		)
		return Parse_Result{
			flags                = flags,
			num_capturing_groups = p.state.num_capturing_groups,
			has_errors           = true,
		}
	}

	pat, alloc_err := arena.alloc_clone(a, Pattern{
		span = make_span(&p, span_start, p.r.offset),
		body = disj,
	})
	if alloc_err != nil || p.has_errors {
		return Parse_Result{
			flags                = flags,
			num_capturing_groups = p.state.num_capturing_groups,
			has_errors           = true,
		}
	}

	return Parse_Result{
		pattern              = pat,
		flags                = flags,
		num_capturing_groups = p.state.num_capturing_groups,
		has_errors           = false,
	}
}

@(private = "file", require_results)
make_span :: #force_inline proc "contextless" (p: ^Pattern_Parser, start, end: u32) -> sp.Span {
	return sp.from_bounds(p.opts.pattern_base_offset + start, p.opts.pattern_base_offset + end)
}

@(private = "file")
parser_error :: proc(
	p: ^Pattern_Parser,
	code: diag.Diag_Code,
	start, end: u32,
	tag, expected, found, hint: string,
) {
	p.has_errors = true
	if p.bag == nil {
		return
	}
	diag.bag_push(p.bag, diag.Diagnostic{
		span      = make_span(p, start, end),
		source_id = p.opts.source_id,
		code      = code,
		severity  = .Error,
		tag       = tag,
		expected  = expected,
		found     = found,
		hint      = hint,
	})
}

@(private = "file")
parser_error_span :: proc(
	p: ^Pattern_Parser,
	code: diag.Diag_Code,
	span: sp.Span,
	tag, expected, found, hint: string,
) {
	p.has_errors = true
	if p.bag == nil {
		return
	}
	diag.bag_push(p.bag, diag.Diagnostic{
		span      = span,
		source_id = p.opts.source_id,
		code      = code,
		severity  = .Error,
		tag       = tag,
		expected  = expected,
		found     = found,
		hint      = hint,
	})
}

@(private = "file", require_results)
enter_depth :: proc(p: ^Pattern_Parser, start: u32) -> bool {
	p.depth += 1
	if p.depth > p.max_depth {
		parser_error(
			p,
			diag.DIAG_R_DEPTH_LIMIT,
			start,
			p.r.offset,
			"depth_limit",
			"shallower nesting",
			"excessive nesting",
			"Regular expression nesting depth exceeded max_depth",
		)
		return false
	}
	return true
}

@(private = "file", require_results)
escape_kind_to_char_kind :: #force_inline proc "contextless" (k: Escape_Kind) -> Character_Kind {
	switch k {
	case .None:
		return .Symbol
	case .Unicode:
		return .Unicode_Escape
	case .Hexadecimal:
		return .Hexadecimal_Escape
	}
	return .Symbol
}

@(private = "file", require_results)
alloc_node :: #force_inline proc(p: ^Pattern_Parser, val: $T) -> ^T {
	ptr, err := arena.alloc_clone(p.a, val)
	if err != nil {
		p.has_errors = true
		return nil
	}
	return ptr
}

// Disjunction :: Alternative | Alternative '|' Disjunction
@(private = "file", require_results)
parse_disjunction :: proc(p: ^Pattern_Parser) -> (Disjunction, bool) {
	span_start := p.r.offset
	if !enter_depth(p, span_start) {
		return {}, false
	}
	defer p.depth -= 1

	buf: Small_Buf(Alternative)
	for {
		alt, ok := parse_alternative(p)
		if !ok {
			return {}, false
		}
		small_buf_push(&buf, alt, p)
		if !reader_eat(p.r, '|') {
			break
		}
	}

	return Disjunction{
		span = make_span(p, span_start, p.r.offset),
		body = small_buf_to_slice(&buf, p),
	}, true
}

// Alternative :: [empty] | Alternative Term
@(private = "file", require_results)
parse_alternative :: proc(p: ^Pattern_Parser) -> (Alternative, bool) {
	span_start := p.r.offset
	buf: Small_Buf(Term)
	for {
		term, matched, ok := parse_term(p)
		if !ok {
			return {}, false
		}
		if !matched {
			break
		}
		small_buf_push(&buf, term, p)
	}

	return Alternative{
		span = make_span(p, span_start, p.r.offset),
		body = small_buf_to_slice(&buf, p),
	}, true
}

// Term (ECMA-262 + Annex B)
@(private = "file", require_results)
parse_term :: proc(p: ^Pattern_Parser) -> (Term, bool, bool) {
	// Fast path: non-SyntaxCharacter is always a PatternCharacter / ExtendedPatternCharacter.
	span_start := p.r.offset
	if ch_term, is_char := parse_pattern_character(p, span_start); is_char {
		qmin, qmax, greedy, has_q, q_ok := consume_quantifier(p)
		if !q_ok {
			return nil, false, false
		}
		if !has_q {
			return ch_term, true, true
		}
		q := alloc_node(p, Quantifier{
			span   = make_span(p, span_start, p.r.offset),
			min    = qmin,
			max    = qmax,
			body   = ch_term,
			greedy = greedy,
		})
		if q == nil {
			return nil, false, false
		}
		return q, true, true
	}

	if p.state.unicode_mode {
		if assertion, has_assert, assert_ok := parse_assertion(p); !assert_ok {
			return nil, false, false
		} else if has_assert {
			return assertion, true, true
		}

		atom_start := p.r.offset
		atom, has_atom, atom_ok := parse_atom(p)
		if !atom_ok {
			return nil, false, false
		}
		qmin, qmax, greedy, has_q, q_ok := consume_quantifier(p)
		if !q_ok {
			return nil, false, false
		}
		if has_atom {
			if !has_q {
				return atom, true, true
			}
			q := alloc_node(p, Quantifier{
				span   = make_span(p, atom_start, p.r.offset),
				min    = qmin,
				max    = qmax,
				body   = atom,
				greedy = greedy,
			})
			if q == nil {
				return nil, false, false
			}
			return q, true, true
		}
		if has_q {
			parser_error(
				p,
				diag.DIAG_R_INVALID_QUANTIFIER,
				atom_start,
				p.r.offset,
				"lone_quantifier",
				"Atom before quantifier",
				reader_slice(p.r, atom_start, p.r.offset),
				"Quantifiers must follow a quantifiable atom; escape with '\\' to match literally",
			)
			return nil, false, false
		}
		return nil, false, true
	}

	// Annex B (~UnicodeMode)
	ext_start := p.r.offset
	if assertion, has_assert, assert_ok := parse_assertion(p); !assert_ok {
		return nil, false, false
	} else if has_assert {
		// QuantifiableAssertion: positive or negative lookahead may be quantified in Annex B.
		if la, is_la := assertion.(^Look_Around_Assertion);
		   is_la && (la.kind == .Lookahead || la.kind == .Negative_Lookahead) {
			qmin, qmax, greedy, has_q, q_ok := consume_quantifier(p)
			if !q_ok {
				return nil, false, false
			}
			if has_q {
				q := alloc_node(p, Quantifier{
					span   = make_span(p, ext_start, p.r.offset),
					min    = qmin,
					max    = qmax,
					body   = assertion,
					greedy = greedy,
				})
				if q == nil {
					return nil, false, false
				}
				return q, true, true
			}
		}
		return assertion, true, true
	}

	ext_atom, has_ext, ext_ok := parse_extended_atom(p)
	if !ext_ok {
		return nil, false, false
	}
	qmin, qmax, greedy, has_q, q_ok := consume_quantifier(p)
	if !q_ok {
		return nil, false, false
	}
	if has_ext {
		if !has_q {
			return ext_atom, true, true
		}
		q := alloc_node(p, Quantifier{
			span   = make_span(p, ext_start, p.r.offset),
			min    = qmin,
			max    = qmax,
			body   = ext_atom,
			greedy = greedy,
		})
		if q == nil {
			return nil, false, false
		}
		return q, true, true
	}
	if has_q {
		parser_error(
			p,
			diag.DIAG_R_INVALID_QUANTIFIER,
			ext_start,
			p.r.offset,
			"lone_quantifier",
			"ExtendedAtom before quantifier",
			reader_slice(p.r, ext_start, p.r.offset),
			"Quantifiers must follow a quantifiable atom; escape with '\\' to match literally",
		)
		return nil, false, false
	}
	return nil, false, true
}

// Assertion (incl. u/v buffer boundaries \A, \z, \Z and lookarounds)
@(private = "file", require_results)
parse_assertion :: proc(p: ^Pattern_Parser) -> (Term, bool, bool) {
	span_start := p.r.offset

	bkind: Boundary_Kind
	matched_boundary := false
	if reader_eat(p.r, '^') {
		bkind = .Start
		matched_boundary = true
	} else if reader_eat(p.r, '$') {
		bkind = .End
		matched_boundary = true
	} else if reader_eat2(p.r, '\\', 'b') {
		bkind = .Boundary
		matched_boundary = true
	} else if reader_eat2(p.r, '\\', 'B') {
		bkind = .Negative_Boundary
		matched_boundary = true
	} else if p.state.unicode_mode && reader_eat2(p.r, '\\', 'A') {
		bkind = .Start_Buffer
		matched_boundary = true
	} else if p.state.unicode_mode && reader_eat2(p.r, '\\', 'z') {
		bkind = .End_Buffer
		matched_boundary = true
	} else if p.state.unicode_mode && reader_eat2(p.r, '\\', 'Z') {
		bkind = .End_Buffer_Optional_Newline
		matched_boundary = true
	}

	if matched_boundary {
		node := alloc_node(p, Boundary_Assertion{
			span = make_span(p, span_start, p.r.offset),
			kind = bkind,
		})
		if node == nil {
			return nil, false, false
		}
		return node, true, true
	}

	lkind: Look_Around_Kind
	matched_look := false
	if reader_eat3(p.r, '(', '?', '=') {
		lkind = .Lookahead
		matched_look = true
	} else if reader_eat3(p.r, '(', '?', '!') {
		lkind = .Negative_Lookahead
		matched_look = true
	} else if reader_eat4(p.r, '(', '?', '<', '=') {
		lkind = .Lookbehind
		matched_look = true
	} else if reader_eat4(p.r, '(', '?', '<', '!') {
		lkind = .Negative_Lookbehind
		matched_look = true
	}

	if matched_look {
		disj, disj_ok := parse_disjunction(p)
		if !disj_ok {
			return nil, false, false
		}
		if !reader_eat(p.r, ')') {
			parser_error(
				p,
				diag.DIAG_R_UNCLOSED_GROUP,
				span_start,
				p.r.offset,
				"unterminated_lookaround",
				"')'",
				"end of pattern",
				"Add the missing closing ')' for the lookaround assertion",
			)
			return nil, false, false
		}
		node := alloc_node(p, Look_Around_Assertion{
			span = make_span(p, span_start, p.r.offset),
			body = disj,
			kind = lkind,
		})
		if node == nil {
			return nil, false, false
		}
		return node, true, true
	}

	return nil, false, true
}

// Atom (+UnicodeMode)
@(private = "file", require_results)
parse_atom :: proc(p: ^Pattern_Parser) -> (Term, bool, bool) {
	span_start := p.r.offset

	if reader_eat(p.r, '.') {
		node := alloc_node(p, Dot{span = make_span(p, span_start, p.r.offset)})
		if node == nil {
			return nil, false, false
		}
		return node, true, true
	}

	if reader_eat(p.r, '\\') {
		esc, matched, ok := parse_atom_escape(p, span_start)
		if !ok {
			return nil, false, false
		}
		if !matched {
			parser_error(
				p,
				diag.DIAG_R_INVALID_ESCAPE,
				span_start,
				p.r.offset,
				"invalid_atom_escape",
				"valid escape sequence",
				reader_slice(p.r, span_start, p.r.offset),
				"Use a valid escape sequence or escape the backslash with '\\\\'",
			)
			return nil, false, false
		}
		return esc, true, true
	}

	if cc, has_cc, cc_ok := parse_character_class(p); !cc_ok {
		return nil, false, false
	} else if has_cc {
		return cc, true, true
	}

	if cg, has_cg, cg_ok := parse_capturing_group(p); !cg_ok {
		return nil, false, false
	} else if has_cg {
		return cg, true, true
	}

	if ig, has_ig, ig_ok := parse_ignore_group(p); !ig_ok {
		return nil, false, false
	} else if has_ig {
		return ig, true, true
	}

	return nil, false, true
}

// PatternCharacter :: SourceCharacter but not SyntaxCharacter
@(private = "file", require_results)
parse_pattern_character :: proc(p: ^Pattern_Parser, span_start: u32) -> (Term, bool) {
	cp, has := reader_peek(p.r)
	if !has || is_syntax_character(cp) {
		return nil, false
	}
	kind := escape_kind_to_char_kind(reader_peek_escape_kind(p.r))
	reader_advance(p.r)
	node := alloc_node(p, Character{
		span  = make_span(p, span_start, p.r.offset),
		value = cp,
		kind  = kind,
	})
	if node == nil {
		return nil, false
	}
	return node, true
}

// ExtendedAtom (Annex B ~UnicodeMode)
@(private = "file", require_results)
parse_extended_atom :: proc(p: ^Pattern_Parser) -> (Term, bool, bool) {
	span_start := p.r.offset

	if reader_eat(p.r, '.') {
		node := alloc_node(p, Dot{span = make_span(p, span_start, p.r.offset)})
		if node == nil {
			return nil, false, false
		}
		return node, true, true
	}

	if reader_eat(p.r, '\\') {
		if esc, matched, ok := parse_atom_escape(p, span_start); !ok {
			return nil, false, false
		} else if matched {
			return esc, true, true
		}

		// Annex B: `\` [lookahead = `c`] matches literal `\`
		if cp, has := reader_peek(p.r); has && cp == 'c' {
			node := alloc_node(p, Character{
				span  = make_span(p, span_start, p.r.offset),
				value = '\\',
				kind  = .Symbol,
			})
			if node == nil {
				return nil, false, false
			}
			return node, true, true
		}

		parser_error(
			p,
			diag.DIAG_R_INVALID_ESCAPE,
			span_start,
			p.r.offset,
			"invalid_extended_atom_escape",
			"valid escape sequence",
			reader_slice(p.r, span_start, p.r.offset),
			"Use a valid escape sequence or remove the trailing backslash",
		)
		return nil, false, false
	}

	if cc, has_cc, cc_ok := parse_character_class(p); !cc_ok {
		return nil, false, false
	} else if has_cc {
		return cc, true, true
	}

	if cg, has_cg, cg_ok := parse_capturing_group(p); !cg_ok {
		return nil, false, false
	} else if has_cg {
		return cg, true, true
	}

	if ig, has_ig, ig_ok := parse_ignore_group(p); !ig_ok {
		return nil, false, false
	} else if has_ig {
		return ig, true, true
	}

	// Annex B InvalidBracedQuantifier (e.g. `a|+` or lone `{1,2}` at start of term)
	q_start := p.r.offset
	_, _, _, has_q, q_ok := consume_quantifier(p)
	if !q_ok {
		return nil, false, false
	}
	if has_q {
		parser_error(
			p,
			diag.DIAG_R_INVALID_QUANTIFIER,
			q_start,
			p.r.offset,
			"invalid_braced_quantifier",
			"ExtendedAtom before quantifier",
			reader_slice(p.r, q_start, p.r.offset),
			"Quantifiers must follow an atom; escape with '\\' to match literally",
		)
		return nil, false, false
	}

	// ExtendedPatternCharacter
	esc_kind := reader_peek_escape_kind(p.r)
	if cp, has := consume_extended_pattern_character(p); has {
		node := alloc_node(p, Character{
			span  = make_span(p, q_start, p.r.offset),
			value = cp,
			kind  = escape_kind_to_char_kind(esc_kind),
		})
		if node == nil {
			return nil, false, false
		}
		return node, true, true
	}

	return nil, false, true
}

// AtomEscape
@(private = "file", require_results)
parse_atom_escape :: proc(p: ^Pattern_Parser, span_start: u32) -> (Term, bool, bool) {
	cp_save := reader_checkpoint(p.r)

	// DecimalEscape: `\1`, `\2`, ...
	if idx, has_dec := consume_decimal_escape(p); has_dec {
		if p.state.unicode_mode {
			if idx > u64(p.state.num_capturing_groups) {
				parser_error(
					p,
					diag.DIAG_R_INVALID_REFERENCE,
					span_start,
					p.r.offset,
					"invalid_indexed_reference",
					"capturing group index within bounds",
					reader_slice(p.r, span_start, p.r.offset),
					"Backreference index exceeds the number of capturing groups in the pattern",
				)
				return nil, false, false
			}
			node := alloc_node(p, Indexed_Reference{
				span  = make_span(p, span_start, p.r.offset),
				index = u32(idx),
			})
			if node == nil {
				return nil, false, false
			}
			return node, true, true
		}

		if idx <= u64(p.state.num_capturing_groups) {
			node := alloc_node(p, Indexed_Reference{
				span  = make_span(p, span_start, p.r.offset),
				index = u32(idx),
			})
			if node == nil {
				return nil, false, false
			}
			return node, true, true
		}

		reader_rewind(p.r, cp_save)
	}

	// CharacterClassEscape: `\d`, `\D`, `\s`, `\S`, `\w`, `\W`
	if cce, has_cce := parse_character_class_escape(p, span_start); has_cce {
		node := alloc_node(p, cce)
		if node == nil {
			return nil, false, false
		}
		return node, true, true
	}

	// UnicodePropertyEscape: `\p{...}`, `\P{...}`
	if upe, has_upe, upe_ok := parse_unicode_property_escape(p, span_start); !upe_ok {
		return nil, false, false
	} else if has_upe {
		node := alloc_node(p, upe)
		if node == nil {
			return nil, false, false
		}
		return node, true, true
	}

	// CharacterEscape: `\n`, `\cM`, `\0`, `\xHH`, `\uHHHH`, legacy octal, identity escape
	if ch, has_ch, ch_ok := parse_character_escape(p, span_start); !ch_ok {
		return nil, false, false
	} else if has_ch {
		node := alloc_node(p, ch)
		if node == nil {
			return nil, false, false
		}
		return node, true, true
	}

	// Named backreference: `\k<name>`
	if p.state.named_capture_groups && reader_eat(p.r, 'k') {
		name, has_name, name_ok := consume_group_name(p)
		if !name_ok {
			return nil, false, false
		}
		if has_name {
			if !prepass_has_group_name(&p.state, name) {
				parser_error(
					p,
					diag.DIAG_R_INVALID_REFERENCE,
					span_start,
					p.r.offset,
					"invalid_named_reference",
					"declared capture group name",
					name,
					"No named capturing group with this name exists in the pattern",
				)
				return nil, false, false
			}
			node := alloc_node(p, Named_Reference{
				span = make_span(p, span_start, p.r.offset),
				name = name,
			})
			if node == nil {
				return nil, false, false
			}
			return node, true, true
		}

		parser_error(
			p,
			diag.DIAG_R_INVALID_ESCAPE,
			span_start,
			p.r.offset,
			"empty_group_specifier",
			"'<name>' after '\\k'",
			reader_slice(p.r, span_start, p.r.offset),
			"Provide a valid named capturing group reference '\\k<name>'",
		)
		return nil, false, false
	}

	return nil, false, true
}

@(private = "file", require_results)
parse_character_class_escape :: proc(
	p: ^Pattern_Parser,
	span_start: u32,
) -> (
	Character_Class_Escape,
	bool,
) {
	kind: Class_Escape_Kind
	if reader_eat(p.r, 'd') {
		kind = .D
	} else if reader_eat(p.r, 'D') {
		kind = .Negative_D
	} else if reader_eat(p.r, 's') {
		kind = .S
	} else if reader_eat(p.r, 'S') {
		kind = .Negative_S
	} else if reader_eat(p.r, 'w') {
		kind = .W
	} else if reader_eat(p.r, 'W') {
		kind = .Negative_W
	} else {
		return {}, false
	}

	return Character_Class_Escape{
		span = make_span(p, span_start, p.r.offset),
		kind = kind,
	}, true
}

@(private = "file", require_results)
parse_unicode_property_escape :: proc(
	p: ^Pattern_Parser,
	span_start: u32,
) -> (
	Unicode_Property_Escape,
	bool,
	bool,
) {
	if !p.state.unicode_mode {
		return {}, false, true
	}

	negative: bool
	if reader_eat(p.r, 'p') {
		negative = false
	} else if reader_eat(p.r, 'P') {
		negative = true
	} else {
		return {}, false, true
	}

	if reader_eat(p.r, '{') {
		name, value, has_value, strings, has_expr, expr_ok := consume_unicode_property_value_expression(p)
		if !expr_ok {
			return {}, false, false
		}
		if has_expr && reader_eat(p.r, '}') {
			if negative && strings {
				parser_error(
					p,
					diag.DIAG_R_INVALID_PROPERTY,
					span_start,
					p.r.offset,
					"negated_property_of_strings",
					"code-point Unicode property",
					name,
					"Negated '\\P{...}' cannot reference a Unicode property of strings",
				)
				return {}, false, false
			}
			return Unicode_Property_Escape{
				span      = make_span(p, span_start, p.r.offset),
				name      = name,
				value     = value,
				has_value = has_value,
				negative  = negative,
				strings   = strings,
			}, true, true
		}
	}

	parser_error(
		p,
		diag.DIAG_R_INVALID_PROPERTY,
		span_start,
		p.r.offset,
		"unterminated_unicode_property",
		"'}'",
		reader_slice(p.r, span_start, p.r.offset),
		"Close the Unicode property escape with '}'",
	)
	return {}, false, false
}

@(private = "file", require_results)
parse_character_escape :: proc(p: ^Pattern_Parser, span_start: u32) -> (Character, bool, bool) {
	// ControlEscape: \f, \n, \r, \t, \v
	if cp, has := reader_peek(p.r); has {
		if ctrl, is_ctrl := map_control_escape(cp); is_ctrl {
			reader_advance(p.r)
			return Character{
				span  = make_span(p, span_start, p.r.offset),
				value = ctrl,
				kind  = .Single_Escape,
			}, true, true
		}
	}

	cp_save := reader_checkpoint(p.r)

	// ControlLetter: \cA..\cZ, \ca..\cz
	if reader_eat(p.r, 'c') {
		if cp, has := reader_peek(p.r); has {
			if ctrl, is_letter := map_c_ascii_letter(cp); is_letter {
				reader_advance(p.r)
				return Character{
					span  = make_span(p, span_start, p.r.offset),
					value = ctrl,
					kind  = .Control_Letter,
				}, true, true
			}
		}
		reader_rewind(p.r, cp_save)
	}

	// \0 [lookahead not DecimalDigit]
	if cp, has := reader_peek(p.r); has && cp == '0' {
		cp2, has2 := reader_peek2(p.r)
		if !has2 || !is_decimal_digit(cp2) {
			reader_advance(p.r)
			return Character{
				span  = make_span(p, span_start, p.r.offset),
				value = 0,
				kind  = .Null,
			}, true, true
		}
	}

	// HexEscapeSequence: \xHH
	if reader_eat(p.r, 'x') {
		if val, ok := consume_fixed_hex_digits(p, 2); ok {
			return Character{
				span  = make_span(p, span_start, p.r.offset),
				value = val,
				kind  = .Hexadecimal_Escape,
			}, true, true
		}
		reader_rewind(p.r, cp_save)
	}

	// RegExpUnicodeEscapeSequence: \uHHHH, \u{H...}
	if val, has_u, u_ok := consume_regexp_unicode_escape(p, p.state.unicode_mode); !u_ok {
		return {}, false, false
	} else if has_u {
		return Character{
			span  = make_span(p, span_start, p.r.offset),
			value = val,
			kind  = .Unicode_Escape,
		}, true, true
	}

	// LegacyOctalEscapeSequence (~UnicodeMode)
	if !p.state.unicode_mode {
		if val, digits, has_oct := consume_legacy_octal_escape(p); has_oct {
			kind: Character_Kind = .Octal1
			if digits == 3 {
				kind = .Octal3
			} else if digits == 2 {
				kind = .Octal2
			}
			return Character{
				span  = make_span(p, span_start, p.r.offset),
				value = val,
				kind  = kind,
			}, true, true
		}
	}

	// IdentityEscape
	if val, has_id := consume_identity_escape(p); has_id {
		return Character{
			span  = make_span(p, span_start, p.r.offset),
			value = val,
			kind  = .Identifier,
		}, true, true
	}

	return {}, false, true
}

// CharacterClass :: `[` `^`? ClassContents `]`
@(private = "file", require_results)
parse_character_class :: proc(p: ^Pattern_Parser) -> (^Character_Class, bool, bool) {
	span_start := p.r.offset
	if !reader_eat(p.r, '[') {
		return nil, false, true
	}
	if !enter_depth(p, span_start) {
		return nil, false, false
	}
	defer p.depth -= 1

	negative := reader_eat(p.r, '^')
	kind, body, ok := parse_class_contents(p)
	if !ok {
		return nil, false, false
	}

	if !reader_eat(p.r, ']') {
		parser_error(
			p,
			diag.DIAG_R_INVALID_CHAR_CLASS,
			span_start,
			p.r.offset,
			"unterminated_character_class",
			"']'",
			"end of pattern",
			"Add the missing closing ']' for the character class",
		)
		return nil, false, false
	}

	strings := p.state.unicode_sets_mode && may_contain_strings_in_class_contents(kind, body)
	if negative && strings {
		parser_error(
			p,
			diag.DIAG_R_INVALID_CHAR_CLASS,
			span_start,
			p.r.offset,
			"negated_class_with_strings",
			"single-code-point class contents",
			reader_slice(p.r, span_start, p.r.offset),
			"Negated character classes cannot contain multi-character strings or string properties",
		)
		return nil, false, false
	}

	node := alloc_node(p, Character_Class{
		span     = make_span(p, span_start, p.r.offset),
		body     = body,
		kind     = kind,
		negative = negative,
		strings  = strings,
	})
	if node == nil {
		return nil, false, false
	}
	return node, true, true
}

@(private = "file", require_results)
parse_class_contents :: proc(p: ^Pattern_Parser) -> (Class_Contents_Kind, []Class_Content, bool) {
	cp, has := reader_peek(p.r)
	if !has || cp == ']' {
		return .Union, nil, true
	}
	if p.state.unicode_sets_mode {
		return parse_class_set_expression(p)
	}
	return parse_nonempty_class_ranges(p)
}

@(private = "file", require_results)
class_atom_to_content :: proc(p: ^Pattern_Parser, atom: Class_Atom) -> (Class_Content, bool) {
	switch v in atom {
	case Character:
		node := alloc_node(p, v)
		if node == nil {
			return nil, false
		}
		return node, true
	case ^Character_Class_Escape:
		return v, true
	case ^Unicode_Property_Escape:
		return v, true
	}
	return nil, false
}

@(private = "file", require_results)
parse_nonempty_class_ranges :: proc(p: ^Pattern_Parser) -> (Class_Contents_Kind, []Class_Content, bool) {
	buf: Small_Buf(Class_Content)

	for {
		range_span_start := p.r.offset
		atom, has_atom, atom_ok := parse_class_atom(p)
		if !atom_ok {
			return .Union, nil, false
		}
		if !has_atom {
			break
		}

		dash_start := p.r.offset
		if !reader_eat(p.r, '-') {
			content, c_ok := class_atom_to_content(p, atom)
			if !c_ok {
				return .Union, nil, false
			}
			small_buf_push(&buf, content, p)
			continue
		}
		dash_span := make_span(p, dash_start, p.r.offset)

		atom_to, has_to, to_ok := parse_class_atom(p)
		if !to_ok {
			return .Union, nil, false
		}
		if !has_to {
			c1, c1_ok := class_atom_to_content(p, atom)
			if !c1_ok {
				return .Union, nil, false
			}
			small_buf_push(&buf, c1, p)
			dash_node := alloc_node(p, Character{span = dash_span, value = '-', kind = .Symbol})
			if dash_node == nil {
				return .Union, nil, false
			}
			small_buf_push(&buf, Class_Content(dash_node), p)
			continue
		}

		from_ch, from_is_ch := atom.(Character)
		to_ch, to_is_ch := atom_to.(Character)
		if from_is_ch && to_is_ch {
			if to_ch.value < from_ch.value {
				hint := "If you meant set subtraction '--', enable the 'v' flag" if to_ch.value == '-' else "Range start code point must be <= range end code point"
				parser_error(
					p,
					diag.DIAG_R_INVALID_CHAR_CLASS,
					dash_start,
					p.r.offset,
					"class_range_out_of_order",
					"ascending character range",
					reader_slice(p.r, range_span_start, p.r.offset),
					hint,
				)
				return .Union, nil, false
			}
			rng := alloc_node(p, Character_Class_Range{
				span = sp.merge(from_ch.span, to_ch.span),
				min  = from_ch,
				max  = to_ch,
			})
			if rng == nil {
				return .Union, nil, false
			}
			small_buf_push(&buf, Class_Content(rng), p)
			continue
		}

		if p.state.unicode_mode {
			parser_error(
				p,
				diag.DIAG_R_INVALID_CHAR_CLASS,
				range_span_start,
				p.r.offset,
				"class_range_invalid_atom",
				"single character endpoints",
				reader_slice(p.r, range_span_start, p.r.offset),
				"Character class ranges in u-mode cannot use character class escapes like '\\d'",
			)
			return .Union, nil, false
		}

		// Annex B: non-character class atom adjacent to `-` becomes union of atom, `-`, atom_to.
		c1, c1_ok := class_atom_to_content(p, atom)
		if !c1_ok {
			return .Union, nil, false
		}
		small_buf_push(&buf, c1, p)
		dash_node := alloc_node(p, Character{span = dash_span, value = '-', kind = .Symbol})
		if dash_node == nil {
			return .Union, nil, false
		}
		small_buf_push(&buf, Class_Content(dash_node), p)
		c2, c2_ok := class_atom_to_content(p, atom_to)
		if !c2_ok {
			return .Union, nil, false
		}
		small_buf_push(&buf, c2, p)
	}

	return .Union, small_buf_to_slice(&buf, p), true
}

@(private = "file", require_results)
parse_class_atom :: proc(p: ^Pattern_Parser) -> (Class_Atom, bool, bool) {
	span_start := p.r.offset
	if reader_eat(p.r, '-') {
		return Character{
			span  = make_span(p, span_start, p.r.offset),
			value = '-',
			kind  = .Symbol,
		}, true, true
	}
	return parse_class_atom_no_dash(p)
}

@(private = "file", require_results)
parse_class_atom_no_dash :: proc(p: ^Pattern_Parser) -> (Class_Atom, bool, bool) {
	span_start := p.r.offset

	if cp, has := reader_peek(p.r); has && cp != '\\' && cp != ']' && cp != '-' {
		kind := escape_kind_to_char_kind(reader_peek_escape_kind(p.r))
		reader_advance(p.r)
		return Character{
			span  = make_span(p, span_start, p.r.offset),
			value = cp,
			kind  = kind,
		}, true, true
	}

	if reader_eat(p.r, '\\') {
		if atom, matched, ok := parse_class_escape(p, span_start); !ok {
			return nil, false, false
		} else if matched {
			return atom, true, true
		}

		// Annex B: `\` [lookahead = `c`] matches literal `\`
		if !p.state.unicode_mode {
			if cp, has := reader_peek(p.r); has && cp == 'c' {
				return Character{
					span  = make_span(p, span_start, p.r.offset),
					value = '\\',
					kind  = .Symbol,
				}, true, true
			}
		}

		parser_error(
			p,
			diag.DIAG_R_INVALID_CHAR_CLASS,
			span_start,
			p.r.offset,
			"invalid_class_atom",
			"valid character class escape",
			reader_slice(p.r, span_start, p.r.offset),
			"This escape sequence is not valid inside a character class",
		)
		return nil, false, false
	}

	return nil, false, true
}

@(private = "file", require_results)
parse_class_escape :: proc(p: ^Pattern_Parser, span_start: u32) -> (Class_Atom, bool, bool) {
	if reader_eat(p.r, 'b') {
		return Character{
			span  = make_span(p, span_start, p.r.offset),
			value = 0x08,
			kind  = .Single_Escape,
		}, true, true
	}

	if p.state.unicode_mode && reader_eat(p.r, '-') {
		return Character{
			span  = make_span(p, span_start, p.r.offset),
			value = '-',
			kind  = .Single_Escape,
		}, true, true
	}

	// Annex B: `\c0`..`\c9` and `\c_` inside character class.
	if !p.state.unicode_mode {
		cp_save := reader_checkpoint(p.r)
		if reader_eat(p.r, 'c') {
			if cp, has := reader_peek(p.r); has && (is_decimal_digit(cp) || cp == '_') {
				reader_advance(p.r)
				return Character{
					span  = make_span(p, span_start, p.r.offset),
					value = cp % 0x20,
					kind  = .Control_Letter,
				}, true, true
			}
			reader_rewind(p.r, cp_save)
		}
	}

	if cce, has_cce := parse_character_class_escape(p, span_start); has_cce {
		node := alloc_node(p, cce)
		if node == nil {
			return nil, false, false
		}
		return node, true, true
	}

	if upe, has_upe, upe_ok := parse_unicode_property_escape(p, span_start); !upe_ok {
		return nil, false, false
	} else if has_upe {
		node := alloc_node(p, upe)
		if node == nil {
			return nil, false, false
		}
		return node, true, true
	}

	if ch, has_ch, ch_ok := parse_character_escape(p, span_start); !ch_ok {
		return nil, false, false
	} else if has_ch {
		return ch, true, true
	}

	return nil, false, true
}

// --- Unicode Sets (`v`-mode) ClassSetExpression ---

@(private = "file", require_results)
parse_class_set_expression :: proc(p: ^Pattern_Parser) -> (Class_Contents_Kind, []Class_Content, bool) {
	first, has_first, ok := parse_class_set_range_or_operand(p)
	if !ok {
		return .Union, nil, false
	}
	if !has_first {
		pos := p.r.offset
		parser_error(
			p,
			diag.DIAG_R_INVALID_CLASS_SET,
			pos,
			pos,
			"empty_class_set_expression",
			"class set operand or range",
			reader_slice(p.r, pos, min(pos + 1, u32(len(p.r.source_text)))),
			"Expected a character, nested class, or property inside class set expression",
		)
		return .Union, nil, false
	}

	// A range can only start a ClassUnion, never Intersection or Subtraction.
	if _, is_range := first.(^Character_Class_Range); is_range {
		return parse_class_set_union(p, first)
	}

	cp1, has1 := reader_peek(p.r)
	cp2, has2 := reader_peek2(p.r)
	if has1 && has2 && cp1 == '&' && cp2 == '&' {
		return parse_class_set_intersection(p, first)
	}
	if has1 && has2 && cp1 == '-' && cp2 == '-' {
		return parse_class_set_subtraction(p, first)
	}

	return parse_class_set_union(p, first)
}

@(private = "file", require_results)
parse_class_set_union :: proc(
	p: ^Pattern_Parser,
	first: Class_Content,
) -> (
	Class_Contents_Kind,
	[]Class_Content,
	bool,
) {
	buf: Small_Buf(Class_Content)
	small_buf_push(&buf, first, p)

	for {
		elem, has_elem, ok := parse_class_set_range_or_operand(p)
		if !ok {
			return .Union, nil, false
		}
		if !has_elem {
			break
		}
		small_buf_push(&buf, elem, p)
	}

	return .Union, small_buf_to_slice(&buf, p), true
}

@(private = "file", require_results)
parse_class_set_intersection :: proc(
	p: ^Pattern_Parser,
	first: Class_Content,
) -> (
	Class_Contents_Kind,
	[]Class_Content,
	bool,
) {
	buf: Small_Buf(Class_Content)
	small_buf_push(&buf, first, p)

	for {
		if cp, has := reader_peek(p.r); has && cp == ']' {
			break
		}
		if reader_eat2(p.r, '&', '&') {
			amp_start := p.r.offset
			if reader_eat(p.r, '&') {
				parser_error(
					p,
					diag.DIAG_R_INVALID_CLASS_SET,
					amp_start,
					p.r.offset,
					"unexpected_ampersand",
					"class set operand",
					"&",
					"A third '&' is not allowed after '&&'",
				)
				return .Intersection, nil, false
			}
			elem, has_elem, ok := parse_class_set_operand(p)
			if !ok {
				return .Intersection, nil, false
			}
			if has_elem {
				small_buf_push(&buf, elem, p)
				continue
			}
		}

		pos := p.r.offset
		parser_error(
			p,
			diag.DIAG_R_INVALID_CLASS_SET,
			pos,
			pos,
			"invalid_class_intersection",
			"'&&' followed by class set operand",
			reader_slice(p.r, pos, min(pos + 1, u32(len(p.r.source_text)))),
			"Unexpected character inside class intersection",
		)
		return .Intersection, nil, false
	}

	return .Intersection, small_buf_to_slice(&buf, p), true
}

@(private = "file", require_results)
parse_class_set_subtraction :: proc(
	p: ^Pattern_Parser,
	first: Class_Content,
) -> (
	Class_Contents_Kind,
	[]Class_Content,
	bool,
) {
	buf: Small_Buf(Class_Content)
	small_buf_push(&buf, first, p)

	for {
		if cp, has := reader_peek(p.r); has && cp == ']' {
			break
		}
		if reader_eat2(p.r, '-', '-') {
			elem, has_elem, ok := parse_class_set_operand(p)
			if !ok {
				return .Subtraction, nil, false
			}
			if has_elem {
				small_buf_push(&buf, elem, p)
				continue
			}
		}

		pos := p.r.offset
		parser_error(
			p,
			diag.DIAG_R_INVALID_CLASS_SET,
			pos,
			pos,
			"invalid_class_subtraction",
			"'--' followed by class set operand",
			reader_slice(p.r, pos, min(pos + 1, u32(len(p.r.source_text)))),
			"Unexpected character inside class subtraction",
		)
		return .Subtraction, nil, false
	}

	return .Subtraction, small_buf_to_slice(&buf, p), true
}

@(private = "file", require_results)
parse_class_set_range_or_operand :: proc(p: ^Pattern_Parser) -> (Class_Content, bool, bool) {
	cp_save := reader_checkpoint(p.r)

	if ch1, has1, ok1 := parse_class_set_character(p); !ok1 {
		return nil, false, false
	} else if has1 {
		if !reader_eat(p.r, '-') {
			node := alloc_node(p, ch1)
			if node == nil {
				return nil, false, false
			}
			return node, true, true
		}

		if ch2, has2, ok2 := parse_class_set_character(p); !ok2 {
			return nil, false, false
		} else if has2 {
			rng_span := sp.merge(ch1.span, ch2.span)
			if ch2.value < ch1.value {
				parser_error_span(
					p,
					diag.DIAG_R_INVALID_CLASS_SET,
					rng_span,
					"class_set_range_out_of_order",
					"ascending character range",
					"",
					"Range start code point must be <= range end code point",
				)
				return nil, false, false
			}
			rng := alloc_node(p, Character_Class_Range{
				span = rng_span,
				min  = ch1,
				max  = ch2,
			})
			if rng == nil {
				return nil, false, false
			}
			return rng, true, true
		}
	}

	reader_rewind(p.r, cp_save)
	return parse_class_set_operand(p)
}

@(private = "file", require_results)
parse_class_set_operand :: proc(p: ^Pattern_Parser) -> (Class_Content, bool, bool) {
	if nested, has_nested, nested_ok := parse_nested_class(p); !nested_ok {
		return nil, false, false
	} else if has_nested {
		return nested, true, true
	}

	span_start := p.r.offset
	if reader_eat3(p.r, '\\', 'q', '{') {
		body, strings, ok := parse_class_string_disjunction_contents(p)
		if !ok {
			return nil, false, false
		}
		if reader_eat(p.r, '}') {
			node := alloc_node(p, Class_String_Disjunction{
				span    = make_span(p, span_start, p.r.offset),
				body    = body,
				strings = strings,
			})
			if node == nil {
				return nil, false, false
			}
			return node, true, true
		}
		parser_error(
			p,
			diag.DIAG_R_INVALID_CLASS_SET,
			span_start,
			p.r.offset,
			"unterminated_class_string_disjunction",
			"'}'",
			reader_slice(p.r, span_start, p.r.offset),
			"Close the '\\q{...}' class string disjunction with '}'",
		)
		return nil, false, false
	}

	if ch, has_ch, ch_ok := parse_class_set_character(p); !ch_ok {
		return nil, false, false
	} else if has_ch {
		node := alloc_node(p, ch)
		if node == nil {
			return nil, false, false
		}
		return node, true, true
	}

	return nil, false, true
}

@(private = "file", require_results)
parse_nested_class :: proc(p: ^Pattern_Parser) -> (Class_Content, bool, bool) {
	span_start := p.r.offset

	if reader_eat(p.r, '[') {
		if !enter_depth(p, span_start) {
			return nil, false, false
		}
		defer p.depth -= 1

		negative := reader_eat(p.r, '^')
		kind, body, ok := parse_class_contents(p)
		if !ok {
			return nil, false, false
		}
		if !reader_eat(p.r, ']') {
			parser_error(
				p,
				diag.DIAG_R_INVALID_CLASS_SET,
				span_start,
				p.r.offset,
				"unterminated_nested_class",
				"']'",
				"end of pattern",
				"Add the missing closing ']' for the nested character class",
			)
			return nil, false, false
		}

		strings := may_contain_strings_in_class_contents(kind, body)
		if negative && strings {
			parser_error(
				p,
				diag.DIAG_R_INVALID_CLASS_SET,
				span_start,
				p.r.offset,
				"negated_nested_class_with_strings",
				"single-code-point nested class",
				reader_slice(p.r, span_start, p.r.offset),
				"Negated nested character classes cannot contain strings",
			)
			return nil, false, false
		}

		node := alloc_node(p, Character_Class{
			span     = make_span(p, span_start, p.r.offset),
			body     = body,
			kind     = kind,
			negative = negative,
			strings  = strings,
		})
		if node == nil {
			return nil, false, false
		}
		return node, true, true
	}

	esc_start := p.r.offset
	cp_save := reader_checkpoint(p.r)
	if reader_eat(p.r, '\\') {
		if cce, has_cce := parse_character_class_escape(p, esc_start); has_cce {
			node := alloc_node(p, cce)
			if node == nil {
				return nil, false, false
			}
			return node, true, true
		}
		if upe, has_upe, upe_ok := parse_unicode_property_escape(p, esc_start); !upe_ok {
			return nil, false, false
		} else if has_upe {
			node := alloc_node(p, upe)
			if node == nil {
				return nil, false, false
			}
			return node, true, true
		}
		reader_rewind(p.r, cp_save)
	}

	return nil, false, true
}

@(private = "file", require_results)
parse_class_string_disjunction_contents :: proc(p: ^Pattern_Parser) -> ([]Class_String, bool, bool) {
	buf: Small_Buf(Class_String)
	strings := false

	for {
		cs, ok := parse_class_string(p)
		if !ok {
			return nil, false, false
		}
		if cs.strings {
			strings = true
		}
		small_buf_push(&buf, cs, p)
		if !reader_eat(p.r, '|') {
			break
		}
	}

	return small_buf_to_slice(&buf, p), strings, true
}

@(private = "file", require_results)
parse_class_string :: proc(p: ^Pattern_Parser) -> (Class_String, bool) {
	span_start := p.r.offset
	buf: Small_Buf(Character)
	for {
		ch, has, ok := parse_class_set_character(p)
		if !ok {
			return {}, false
		}
		if !has {
			break
		}
		small_buf_push(&buf, ch, p)
	}
	body := small_buf_to_slice(&buf, p)
	// MayContainStrings is true iff empty or >= 2 characters.
	return Class_String{
		span    = make_span(p, span_start, p.r.offset),
		body    = body,
		strings = len(body) != 1,
	}, true
}

@(private = "file", require_results)
parse_class_set_character :: proc(p: ^Pattern_Parser) -> (Character, bool, bool) {
	span_start := p.r.offset

	cp1, has1 := reader_peek(p.r)
	cp2, has2 := reader_peek2(p.r)
	if has1 && (!has2 || !is_class_set_reserved_double_punctuator(cp1, cp2)) &&
	   !is_class_set_syntax_character(cp1) {
		kind := escape_kind_to_char_kind(reader_peek_escape_kind(p.r))
		reader_advance(p.r)
		return Character{
			span  = make_span(p, span_start, p.r.offset),
			value = cp1,
			kind  = kind,
		}, true, true
	}

	cp_save := reader_checkpoint(p.r)
	if reader_eat(p.r, '\\') {
		if ch, has_ch, ch_ok := parse_character_escape(p, span_start); !ch_ok {
			return {}, false, false
		} else if has_ch {
			return ch, true, true
		}

		if cp, has := reader_peek(p.r); has && is_class_set_reserved_punctuator(cp) {
			reader_advance(p.r)
			return Character{
				span  = make_span(p, span_start, p.r.offset),
				value = cp,
				kind  = .Identifier,
			}, true, true
		}

		if reader_eat(p.r, 'b') {
			return Character{
				span  = make_span(p, span_start, p.r.offset),
				value = 0x08,
				kind  = .Single_Escape,
			}, true, true
		}

		reader_rewind(p.r, cp_save)
	}

	return {}, false, true
}

// --- Groups & ES2025 Modifiers ---

@(private = "file", require_results)
parse_capturing_group :: proc(p: ^Pattern_Parser) -> (^Capturing_Group, bool, bool) {
	span_start := p.r.offset
	cp_save := reader_checkpoint(p.r)

	if !reader_eat(p.r, '(') {
		return nil, false, true
	}

	group_name: string
	has_name := false

	if reader_eat(p.r, '?') {
		name, matched, ok := consume_group_name(p)
		if !ok {
			return nil, false, false
		}
		if !matched {
			reader_rewind(p.r, cp_save)
			return nil, false, true
		}
		group_name = name
		has_name = true
	}

	disj, disj_ok := parse_disjunction(p)
	if !disj_ok {
		return nil, false, false
	}

	if !reader_eat(p.r, ')') {
		parser_error(
			p,
			diag.DIAG_R_UNCLOSED_GROUP,
			span_start,
			p.r.offset,
			"unterminated_capturing_group",
			"')'",
			"end of pattern",
			"Add the missing closing ')' for the capturing group",
		)
		return nil, false, false
	}

	node := alloc_node(p, Capturing_Group{
		span     = make_span(p, span_start, p.r.offset),
		name     = group_name,
		body     = disj,
		has_name = has_name,
	})
	if node == nil {
		return nil, false, false
	}
	return node, true, true
}

@(private = "file", require_results)
parse_ignore_group :: proc(p: ^Pattern_Parser) -> (^Ignore_Group, bool, bool) {
	span_start := p.r.offset
	if !reader_eat2(p.r, '(', '?') {
		return nil, false, true
	}

	mods: Modifiers
	has_mods := false
	if cp, has := reader_peek(p.r); !(has && cp == ':') {
		ok: bool
		mods, has_mods, ok = parse_modifiers(p)
		if !ok {
			return nil, false, false
		}
	}

	if !reader_eat(p.r, ':') {
		return nil, false, true
	}

	disj, disj_ok := parse_disjunction(p)
	if !disj_ok {
		return nil, false, false
	}

	if !reader_eat(p.r, ')') {
		parser_error(
			p,
			diag.DIAG_R_UNCLOSED_GROUP,
			span_start,
			p.r.offset,
			"unterminated_ignore_group",
			"')'",
			"end of pattern",
			"Add the missing closing ')' for the non-capturing group",
		)
		return nil, false, false
	}

	node := alloc_node(p, Ignore_Group{
		span          = make_span(p, span_start, p.r.offset),
		body          = disj,
		modifiers     = mods,
		has_modifiers = has_mods,
	})
	if node == nil {
		return nil, false, false
	}
	return node, true, true
}

@(private = "file", require_results)
parse_modifiers :: proc(p: ^Pattern_Parser) -> (Modifiers, bool, bool) {
	span_start := p.r.offset
	enabling: Modifier_Flags
	disabling: Modifier_Flags
	duplicate := false

	// Enabling modifiers before `:` or `-`.
	for {
		cp, has := reader_peek(p.r)
		if has && (cp == ':' || cp == '-') {
			break
		}
		if reader_eat(p.r, 'i') {
			if .Ignore_Case in enabling {
				duplicate = true
			}
			enabling += {.Ignore_Case}
			continue
		}
		if reader_eat(p.r, 'm') {
			if .Multiline in enabling {
				duplicate = true
			}
			enabling += {.Multiline}
			continue
		}
		if reader_eat(p.r, 's') {
			if .Dot_All in enabling {
				duplicate = true
			}
			enabling += {.Dot_All}
			continue
		}

		parser_error(
			p,
			diag.DIAG_R_INVALID_MODIFIER,
			span_start,
			p.r.offset,
			"unknown_modifier",
			"one of i, m, s, -, :",
			reader_slice(p.r, span_start, p.r.offset),
			"Valid inline modifiers are i, m, s",
		)
		return {}, false, false
	}

	// Disabling modifiers after `-`.
	if reader_eat(p.r, '-') {
		for {
			cp, has := reader_peek(p.r)
			if has && cp == ':' {
				break
			}
			if reader_eat(p.r, 'i') {
				if .Ignore_Case in disabling {
					duplicate = true
				}
				disabling += {.Ignore_Case}
				continue
			}
			if reader_eat(p.r, 'm') {
				if .Multiline in disabling {
					duplicate = true
				}
				disabling += {.Multiline}
				continue
			}
			if reader_eat(p.r, 's') {
				if .Dot_All in disabling {
					duplicate = true
				}
				disabling += {.Dot_All}
				continue
			}

			parser_error(
				p,
				diag.DIAG_R_INVALID_MODIFIER,
				span_start,
				p.r.offset,
				"unknown_modifier",
				"one of i, m, s, :",
				reader_slice(p.r, span_start, p.r.offset),
				"Valid inline modifiers are i, m, s",
			)
			return {}, false, false
		}
	}

	if duplicate {
		parser_error(
			p,
			diag.DIAG_R_INVALID_MODIFIER,
			span_start,
			p.r.offset,
			"duplicate_modifier",
			"unique modifiers",
			reader_slice(p.r, span_start, p.r.offset),
			"Each modifier (i, m, s) can appear at most once",
		)
		return {}, false, false
	}
	if enabling == {} && disabling == {} {
		parser_error(
			p,
			diag.DIAG_R_INVALID_MODIFIER,
			span_start,
			p.r.offset,
			"empty_modifiers",
			"at least one modifier",
			reader_slice(p.r, span_start, p.r.offset),
			"Use '(?:...)' for a plain non-capturing group or specify i, m, or s",
		)
		return {}, false, false
	}
	if (enabling & disabling) != {} {
		parser_error(
			p,
			diag.DIAG_R_INVALID_MODIFIER,
			span_start,
			p.r.offset,
			"conflicting_modifiers",
			"disjoint enabling and disabling modifiers",
			reader_slice(p.r, span_start, p.r.offset),
			"A modifier cannot be both enabled and disabled in the same group",
		)
		return {}, false, false
	}

	return Modifiers{
		span      = make_span(p, span_start, p.r.offset),
		enabling  = enabling,
		disabling = disabling,
	}, true, true
}

// --- Quantifier, Escapes, Property & Group Name Scanners ---

@(private = "file", require_results)
consume_quantifier :: proc(p: ^Pattern_Parser) -> (qmin: u64, qmax: u64, greedy: bool, matched: bool, ok: bool) {
	cp, has := reader_peek(p.r)
	if !has {
		return 0, 0, false, false, true
	}

	switch cp {
	case '*':
		reader_advance(p.r)
		return 0, QUANTIFIER_UNBOUNDED, !reader_eat(p.r, '?'), true, true
	case '+':
		reader_advance(p.r)
		return 1, QUANTIFIER_UNBOUNDED, !reader_eat(p.r, '?'), true, true
	case '?':
		reader_advance(p.r)
		return 0, 1, !reader_eat(p.r, '?'), true, true
	case '{':
		span_start := p.r.offset
		cp_save := reader_checkpoint(p.r)
		reader_advance(p.r)
		if min_val, has_min := consume_decimal_digits(p); has_min {
			if reader_eat(p.r, '}') {
				if min_val > MAX_QUANTIFIER {
					parser_error(
						p,
						diag.DIAG_R_INVALID_QUANTIFIER,
						span_start,
						p.r.offset,
						"quantifier_too_large",
						"quantifier <= 2^53 - 1",
						reader_slice(p.r, span_start, p.r.offset),
						"Number in braced quantifier exceeds 2^53 - 1",
					)
					return 0, 0, false, false, false
				}
				return min_val, min_val, !reader_eat(p.r, '?'), true, true
			}

			if reader_eat(p.r, ',') {
				if reader_eat(p.r, '}') {
					if min_val > MAX_QUANTIFIER {
						parser_error(
							p,
							diag.DIAG_R_INVALID_QUANTIFIER,
							span_start,
							p.r.offset,
							"quantifier_too_large",
							"quantifier <= 2^53 - 1",
							reader_slice(p.r, span_start, p.r.offset),
							"Number in braced quantifier exceeds 2^53 - 1",
						)
						return 0, 0, false, false, false
					}
					return min_val, QUANTIFIER_UNBOUNDED, !reader_eat(p.r, '?'), true, true
				}

				if max_val, has_max := consume_decimal_digits(p); has_max && reader_eat(p.r, '}') {
					if max_val < min_val {
						parser_error(
							p,
							diag.DIAG_R_INVALID_QUANTIFIER,
							span_start,
							p.r.offset,
							"quantifier_out_of_order",
							"min <= max",
							reader_slice(p.r, span_start, p.r.offset),
							"In '{n,m}', minimum n must be less than or equal to maximum m",
						)
						return 0, 0, false, false, false
					}
					if max_val > MAX_QUANTIFIER {
						parser_error(
							p,
							diag.DIAG_R_INVALID_QUANTIFIER,
							span_start,
							p.r.offset,
							"quantifier_too_large",
							"quantifier <= 2^53 - 1",
							reader_slice(p.r, span_start, p.r.offset),
							"Number in braced quantifier exceeds 2^53 - 1",
						)
						return 0, 0, false, false, false
					}
					return min_val, max_val, !reader_eat(p.r, '?'), true, true
				}
			}
		}

		// Incomplete braced quantifier rewinds so Annex B can reinterpret `{...` as literal text.
		reader_rewind(p.r, cp_save)
	}

	return 0, 0, false, false, true
}

@(private = "file", require_results)
consume_decimal_escape :: proc(p: ^Pattern_Parser) -> (u64, bool) {
	first, has := reader_peek(p.r)
	if !has || !is_decimal_digit(first) || first == '0' {
		return 0, false
	}

	val: u64 = 0
	for {
		cp, ok := reader_peek(p.r)
		if !ok || !is_decimal_digit(cp) {
			break
		}
		d := u64(cp - '0')
		if val > (max(u64) - d) / 10 {
			val = max(u64)
		} else {
			val = val * 10 + d
		}
		reader_advance(p.r)
	}
	return val, true
}

@(private = "file", require_results)
consume_decimal_digits :: proc(p: ^Pattern_Parser) -> (u64, bool) {
	cp_save := reader_checkpoint(p.r)
	val: u64 = 0
	for {
		cp, ok := reader_peek(p.r)
		if !ok || !is_decimal_digit(cp) {
			break
		}
		d := u64(cp - '0')
		if val > (max(u64) - d) / 10 {
			val = max(u64)
		} else {
			val = val * 10 + d
		}
		reader_advance(p.r)
	}
	if p.r.index == cp_save.index {
		return 0, false
	}
	return val, true
}

@(private = "file", require_results)
consume_unicode_property_value_expression :: proc(
	p: ^Pattern_Parser,
) -> (
	name: string,
	value: string,
	has_value: bool,
	strings: bool,
	matched: bool,
	ok: bool,
) {
	cp_save := reader_checkpoint(p.r)

	for {
		cp, has := reader_peek(p.r)
		if !has || !is_unicode_property_name_char(cp) {
			break
		}
		reader_advance(p.r)
	}
	if _, has := reader_peek(p.r); !has {
		return "", "", false, false, false, true
	}

	// `UnicodePropertyName=UnicodePropertyValue`
	if p.r.index != cp_save.index {
		if eq_cp, has_eq := reader_peek(p.r); has_eq && eq_cp == '=' {
			prop_name := unicode_property_text(p, cp_save)
			reader_advance(p.r)
			val_start := p.r.offset
			val_cp := reader_checkpoint(p.r)

			if prop_val, has_val := consume_unicode_property_value(p, val_cp); has_val {
				if !is_valid_unicode_property(prop_name, prop_val) {
					parser_error(
						p,
						diag.DIAG_R_INVALID_PROPERTY,
						val_start,
						p.r.offset,
						"invalid_unicode_property",
						"valid Unicode property name=value",
						prop_val,
						"Check Unicode property name/value spelling",
					)
					return "", "", false, false, false, false
				}
				return prop_name, prop_val, true, false, true, true
			}
			// Fallback to lone-value parse for malformed `name=value`.
			reader_rewind(p.r, cp_save)
		}
	}

	// `LoneUnicodePropertyNameOrValue`
	span_start := cp_save.offset
	if name_or_val, has_val := consume_unicode_property_value(p, cp_save); has_val {
		if is_valid_unicode_property("General_Category", name_or_val) {
			if len(p.general_category_string) == 0 {
				gc_str, alloc_err := arena.alloc_string(p.a, "General_Category")
				if alloc_err != nil {
					p.has_errors = true
					return "", "", false, false, false, false
				}
				p.general_category_string = gc_str
			}
			return p.general_category_string, name_or_val, true, false, true, true
		}
		if is_valid_lone_unicode_property(name_or_val) {
			return name_or_val, "", false, false, true, true
		}
		if is_valid_lone_unicode_property_of_strings(name_or_val) {
			if !p.state.unicode_sets_mode {
				parser_error(
					p,
					diag.DIAG_R_INVALID_PROPERTY,
					span_start,
					p.r.offset,
					"property_of_strings_requires_v",
					"UnicodeSetsMode (v flag)",
					name_or_val,
					"Unicode properties of strings require the 'v' flag",
				)
				return "", "", false, false, false, false
			}
			return name_or_val, "", false, true, true, true
		}

		parser_error(
			p,
			diag.DIAG_R_INVALID_PROPERTY,
			span_start,
			p.r.offset,
			"invalid_unicode_property",
			"valid Unicode property",
			name_or_val,
			"Check Unicode property name spelling or alias",
		)
		return "", "", false, false, false, false
	}

	return "", "", false, false, false, true
}

@(private = "file", require_results)
consume_unicode_property_value :: proc(p: ^Pattern_Parser, start_cp: Reader_Checkpoint) -> (string, bool) {
	for {
		cp, has := reader_peek(p.r)
		if !has {
			return "", false
		}
		if !is_unicode_property_value_char(cp) {
			break
		}
		reader_advance(p.r)
	}
	if p.r.index == start_cp.index {
		return "", false
	}
	return unicode_property_text(p, start_cp), true
}

@(private = "file", require_results)
unicode_property_text :: proc(p: ^Pattern_Parser, start_cp: Reader_Checkpoint) -> string {
	raw := reader_slice(p.r, start_cp.offset, p.r.offset)
	units := reader_units_since(p.r, start_cp)
	// Property names and values are strictly ASCII; equal lengths mean zero source escapes.
	if len(raw) == len(units) {
		return raw
	}
	buf, err := arena.alloc_slice(p.a, u8, len(units))
	if err != nil {
		p.has_errors = true
		return ""
	}
	for u, i in units {
		buf[i] = u8(u.value)
	}
	return string(buf)
}

@(private = "file", require_results)
consume_group_name :: proc(p: ^Pattern_Parser) -> (string, bool, bool) {
	span_start := p.r.offset
	if !reader_eat(p.r, '<') {
		return "", false, true
	}

	name, has_name, ok := consume_regexp_identifier_name(p)
	if !ok {
		return "", false, false
	}
	if has_name && reader_eat(p.r, '>') {
		return name, true, true
	}

	parser_error(
		p,
		diag.DIAG_R_UNCLOSED_GROUP,
		span_start,
		p.r.offset,
		"unterminated_group_name",
		"valid identifier name followed by '>'",
		reader_slice(p.r, span_start, p.r.offset),
		"Provide a valid capturing group name enclosed in '<...>'",
	)
	return "", false, false
}

@(private = "file", require_results)
consume_regexp_identifier_name :: proc(p: ^Pattern_Parser) -> (string, bool, bool) {
	span_start := p.r.offset
	cp, has_start, ok := consume_regexp_identifier_start(p)
	if !ok {
		return "", false, false
	}
	if !has_start {
		return "", false, true
	}

	has_escape := false
	inline_buf: [dynamic; 64]u8
	heap_buf: [dynamic]u8
	spilled := false
	copied_until := span_start
	part_start := span_start

	for {
		part_end := p.r.offset
		part_raw := reader_slice(p.r, part_start, part_end)
		enc, w := utf8.encode_rune(rune(cp))
		if len(part_raw) != w || (len(part_raw) > 0 && part_raw[0] == '\\') {
			has_escape = true
			if copied_until < part_start {
				prefix := reader_slice(p.r, copied_until, part_start)
				append_ident_bytes(&inline_buf, &heap_buf, &spilled, transmute([]u8)prefix, p.a)
			}
			append_ident_bytes(&inline_buf, &heap_buf, &spilled, enc[:w], p.a)
			copied_until = part_end
		}

		part_start = part_end
		next_cp, has_part, part_ok := consume_regexp_identifier_part(p)
		if !part_ok {
			return "", false, false
		}
		if !has_part {
			break
		}
		cp = next_cp
	}

	if !has_escape {
		return reader_slice(p.r, span_start, p.r.offset), true, true
	}

	if copied_until < p.r.offset {
		tail := reader_slice(p.r, copied_until, p.r.offset)
		append_ident_bytes(&inline_buf, &heap_buf, &spilled, transmute([]u8)tail, p.a)
	}
	src := heap_buf[:] if spilled else inline_buf[:]
	out, err := arena.alloc_string(p.a, string(src))
	if err != nil {
		p.has_errors = true
		return "", false, false
	}
	return out, true, true
}

@(private = "file")
append_ident_bytes :: proc(
	inline_buf: ^[dynamic; 64]u8,
	heap_buf: ^[dynamic]u8,
	spilled: ^bool,
	data: []u8,
	a: ^arena.Arena,
) {
	if !spilled^ {
		if len(inline_buf^) + len(data) <= cap(inline_buf^) {
			append(inline_buf, ..data)
			return
		}
		heap_buf^ = make([dynamic]u8, 0, max(128, len(inline_buf^) + len(data)), arena.allocator(a))
		append(heap_buf, ..inline_buf[:])
		spilled^ = true
	}
	append(heap_buf, ..data)
}

@(private = "file", require_results)
consume_regexp_identifier_start :: proc(p: ^Pattern_Parser) -> (u32, bool, bool) {
	if cp, has := reader_peek(p.r); has && is_regexp_id_start(cp) {
		reader_advance(p.r)
		return cp, true, true
	}

	span_start := p.r.offset
	if reader_eat(p.r, '\\') {
		cp, has_u, u_ok := consume_regexp_unicode_escape(p, true)
		if !u_ok {
			return 0, false, false
		}
		if has_u {
			if !is_regexp_id_start(cp) {
				parser_error(
					p,
					diag.DIAG_R_INVALID_ESCAPE,
					span_start,
					p.r.offset,
					"invalid_group_name_escape",
					"IdentifierStartChar",
					reader_slice(p.r, span_start, p.r.offset),
					"Unicode escape in group name start must decode to a valid IdentifierStartChar",
				)
				return 0, false, false
			}
			return cp, true, true
		}

		parser_error(
			p,
			diag.DIAG_R_INVALID_ESCAPE,
			span_start,
			p.r.offset,
			"invalid_unicode_escape",
			"'\\uXXXX' or '\\u{XXXXX}'",
			reader_slice(p.r, span_start, p.r.offset),
			"Invalid Unicode escape sequence in capturing group name",
		)
		return 0, false, false
	}

	if !p.state.unicode_mode {
		sur_start := p.r.offset
		lead, has1 := reader_peek(p.r)
		trail, has2 := reader_peek2(p.r)
		if has1 && has2 && is_lead_surrogate(lead) && is_trail_surrogate(trail) {
			reader_advance(p.r)
			reader_advance(p.r)
			cp := combine_surrogate_pair(lead, trail)
			if !is_regexp_id_start(cp) {
				parser_error(
					p,
					diag.DIAG_R_INVALID_SURROGATE,
					sur_start,
					p.r.offset,
					"invalid_surrogate_group_name",
					"UnicodeIDStart surrogate pair",
					reader_slice(p.r, sur_start, p.r.offset),
					"Surrogate pair in group name start must be a valid UnicodeIDStart character",
				)
				return 0, false, false
			}
			return cp, true, true
		}
	}

	return 0, false, true
}

@(private = "file", require_results)
consume_regexp_identifier_part :: proc(p: ^Pattern_Parser) -> (u32, bool, bool) {
	if cp, has := reader_peek(p.r); has && is_regexp_id_part(cp) {
		reader_advance(p.r)
		return cp, true, true
	}

	span_start := p.r.offset
	if reader_eat(p.r, '\\') {
		cp, has_u, u_ok := consume_regexp_unicode_escape(p, true)
		if !u_ok {
			return 0, false, false
		}
		if has_u {
			if !is_regexp_id_part(cp) {
				parser_error(
					p,
					diag.DIAG_R_INVALID_ESCAPE,
					span_start,
					p.r.offset,
					"invalid_group_name_escape",
					"IdentifierPartChar",
					reader_slice(p.r, span_start, p.r.offset),
					"Unicode escape in group name must decode to a valid IdentifierPartChar",
				)
				return 0, false, false
			}
			return cp, true, true
		}

		parser_error(
			p,
			diag.DIAG_R_INVALID_ESCAPE,
			span_start,
			p.r.offset,
			"invalid_unicode_escape",
			"'\\uXXXX' or '\\u{XXXXX}'",
			reader_slice(p.r, span_start, p.r.offset),
			"Invalid Unicode escape sequence in capturing group name",
		)
		return 0, false, false
	}

	if !p.state.unicode_mode {
		sur_start := p.r.offset
		lead, has1 := reader_peek(p.r)
		trail, has2 := reader_peek2(p.r)
		if has1 && has2 && is_lead_surrogate(lead) && is_trail_surrogate(trail) {
			reader_advance(p.r)
			reader_advance(p.r)
			cp := combine_surrogate_pair(lead, trail)
			if !is_regexp_id_part(cp) {
				parser_error(
					p,
					diag.DIAG_R_INVALID_SURROGATE,
					sur_start,
					p.r.offset,
					"invalid_surrogate_group_name",
					"UnicodeIDContinue surrogate pair",
					reader_slice(p.r, sur_start, p.r.offset),
					"Surrogate pair in group name must be a valid UnicodeIDContinue character",
				)
				return 0, false, false
			}
			return cp, true, true
		}
	}

	return 0, false, true
}

@(private = "file", require_results)
consume_regexp_unicode_escape :: proc(p: ^Pattern_Parser, unicode_mode: bool) -> (u32, bool, bool) {
	span_start := p.r.offset
	kind, val, length := decode_regexp_unicode_escape(reader_remaining_units(p.r), unicode_mode)
	switch kind {
	case .Value:
		reader_advance_by(p.r, length)
		return val, true, true
	case .Overflow:
		reader_advance_by(p.r, 2) // u{
		digits_start := p.r.offset
		reader_advance_by(p.r, length)
		parser_error(
			p,
			diag.DIAG_R_INVALID_ESCAPE,
			digits_start,
			p.r.offset,
			"unicode_escape_overflow",
			"code point in 0x0..0x10FFFF",
			reader_slice(p.r, digits_start, p.r.offset),
			"Unicode code point escape exceeds 0x10FFFF",
		)
		return 0, false, false
	case .Invalid:
		if p.state.unicode_mode && reader_eat(p.r, 'u') {
			parser_error(
				p,
				diag.DIAG_R_INVALID_ESCAPE,
				span_start,
				p.r.offset,
				"invalid_unicode_escape",
				"'\\uXXXX' or '\\u{XXXXX}'",
				reader_slice(p.r, span_start, p.r.offset),
				"Use '\\uXXXX' or '\\u{XXXXX}' (0x0..0x10FFFF) for Unicode escapes",
			)
			return 0, false, false
		}
		return 0, false, true
	}
	return 0, false, true
}

@(private = "file", require_results)
consume_legacy_octal_escape :: proc(p: ^Pattern_Parser) -> (val: u32, digits: int, ok: bool) {
	first, has1 := consume_octal_digit(p)
	if !has1 {
		return 0, 0, false
	}

	// `0` [lookahead in {'8', '9'}]
	if first == 0 {
		if cp, has := reader_peek(p.r); has && (cp == '8' || cp == '9') {
			return 0, 1, true
		}
	}

	if second, has2 := consume_octal_digit(p); has2 {
		if first <= 3 {
			if third, has3 := consume_octal_digit(p); has3 {
				return first * 64 + second * 8 + third, 3, true
			}
		}
		return first * 8 + second, 2, true
	}

	return first, 1, true
}

@(private = "file", require_results)
consume_octal_digit :: proc(p: ^Pattern_Parser) -> (u32, bool) {
	cp, has := reader_peek(p.r)
	if has && cp >= '0' && cp <= '7' {
		reader_advance(p.r)
		return cp - '0', true
	}
	return 0, false
}

@(private = "file", require_results)
consume_identity_escape :: proc(p: ^Pattern_Parser) -> (u32, bool) {
	cp, has := reader_peek(p.r)
	if !has {
		return 0, false
	}

	if p.state.unicode_mode {
		if is_syntax_character(cp) || cp == '/' {
			reader_advance(p.r)
			return cp, true
		}
		return 0, false
	}

	if p.state.named_capture_groups {
		if cp != 'c' && cp != 'k' {
			reader_advance(p.r)
			return cp, true
		}
		return 0, false
	}

	if cp != 'c' {
		reader_advance(p.r)
		return cp, true
	}
	return 0, false
}

@(private = "file", require_results)
consume_extended_pattern_character :: proc(p: ^Pattern_Parser) -> (u32, bool) {
	cp, has := reader_peek(p.r)
	if !has {
		return 0, false
	}
	switch cp {
	case '^', '$', '\\', '.', '*', '+', '?', '(', ')', '[', '|':
		return 0, false
	}
	reader_advance(p.r)
	return cp, true
}

@(private = "file", require_results)
consume_fixed_hex_digits :: proc(p: ^Pattern_Parser, count: int) -> (u32, bool) {
	cp_save := reader_checkpoint(p.r)
	val: u32 = 0
	for _ in 0 ..< count {
		cp, has := reader_peek(p.r)
		if !has {
			reader_rewind(p.r, cp_save)
			return 0, false
		}
		d, is_hex := map_hex_digit_u32(cp)
		if !is_hex {
			reader_rewind(p.r, cp_save)
			return 0, false
		}
		val = val * 16 + d
		reader_advance(p.r)
	}
	return val, true
}

@(private = "file", require_results)
class_content_may_contain_strings :: proc "contextless" (item: Class_Content) -> bool {
	#partial switch v in item {
	case ^Unicode_Property_Escape:
		return v != nil && v.strings
	case ^Class_String_Disjunction:
		return v != nil && v.strings
	case ^Character_Class:
		return v != nil && v.strings
	}
	return false
}

@(private = "file", require_results)
may_contain_strings_in_class_contents :: proc "contextless" (
	kind: Class_Contents_Kind,
	body: []Class_Content,
) -> bool {
	switch kind {
	case .Union:
		for item in body {
			if class_content_may_contain_strings(item) {
				return true
			}
		}
		return false
	case .Intersection:
		if len(body) == 0 {
			return false
		}
		for item in body {
			if !class_content_may_contain_strings(item) {
				return false
			}
		}
		return true
	case .Subtraction:
		return len(body) > 0 && class_content_may_contain_strings(body[0])
	}
	return false
}

// --- Character classification helpers (contextless) ---

@(private = "file")
@(rodata)
SYNTAX_CHAR_TABLE := [128]bool{
	'$'  = true,
	'('  = true,
	')'  = true,
	'*'  = true,
	'+'  = true,
	'.'  = true,
	'?'  = true,
	'['  = true,
	'\\' = true,
	']'  = true,
	'^'  = true,
	'{'  = true,
	'|'  = true,
	'}'  = true,
}

@(private = "file", require_results)
is_syntax_character :: #force_inline proc "contextless" (cp: u32) -> bool #no_bounds_check {
	return cp < 128 && SYNTAX_CHAR_TABLE[cp]
}

@(private = "file", require_results)
is_class_set_syntax_character :: #force_inline proc "contextless" (cp: u32) -> bool {
	switch cp {
	case '(', ')', '[', ']', '{', '}', '/', '-', '\\', '|':
		return true
	}
	return false
}

// 19 ECMA-262 ClassSetReservedDoublePunctuator pairs.
@(private = "file", require_results)
is_class_set_reserved_double_punctuator :: #force_inline proc "contextless" (cp1, cp2: u32) -> bool {
	if cp1 != cp2 {
		return false
	}
	switch cp1 {
	case '&', '!', '#', '$', '%', '*', '+', ',', '.', ':', ';', '<', '=', '>', '?', '@', '^', '`', '~':
		return true
	}
	return false
}

@(private = "file", require_results)
is_class_set_reserved_punctuator :: #force_inline proc "contextless" (cp: u32) -> bool {
	switch cp {
	case '&', '-', '!', '#', '%', ',', ':', ';', '<', '=', '>', '@', '`', '~':
		return true
	}
	return false
}

@(private = "file", require_results)
is_decimal_digit :: #force_inline proc "contextless" (cp: u32) -> bool {
	return cp >= '0' && cp <= '9'
}

@(private = "file", require_results)
is_unicode_property_name_char :: #force_inline proc "contextless" (cp: u32) -> bool {
	return (cp >= 'a' && cp <= 'z') || (cp >= 'A' && cp <= 'Z') || cp == '_'
}

@(private = "file", require_results)
is_unicode_property_value_char :: #force_inline proc "contextless" (cp: u32) -> bool {
	return is_unicode_property_name_char(cp) || is_decimal_digit(cp)
}

@(private = "file", require_results)
map_control_escape :: #force_inline proc "contextless" (cp: u32) -> (u32, bool) {
	switch cp {
	case 'f':
		return 0x0C, true
	case 'n':
		return 0x0A, true
	case 'r':
		return 0x0D, true
	case 't':
		return 0x09, true
	case 'v':
		return 0x0B, true
	}
	return 0, false
}

@(private = "file", require_results)
map_c_ascii_letter :: #force_inline proc "contextless" (cp: u32) -> (u32, bool) {
	if (cp >= 'a' && cp <= 'z') || (cp >= 'A' && cp <= 'Z') {
		return cp % 0x20, true
	}
	return 0, false
}
