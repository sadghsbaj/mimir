#+vet explicit-allocators
#+private
package parser

import "base:intrinsics"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import sp "mimir:span"

// TypeScript / ECMAScript declaration & class-member modifier kinds (15 variants).
Modifier_Kind :: enum u8 {
	Declare   = 0,
	Private   = 1,
	Protected = 2,
	Public    = 3,
	Static    = 4,
	Readonly  = 5,
	Abstract  = 6,
	Override  = 7,
	Async     = 8,
	Const     = 9,
	In        = 10,
	Out       = 11,
	Default   = 12,
	Accessor  = 13,
	Export    = 14,
}

Modifier_Kinds :: bit_set[Modifier_Kind; u16]

#assert(size_of(Modifier_Kinds) == 2)

// Single parsed modifier token (start offset + kind; span length is fixed per kind).
Modifier :: struct {
	start: u32,
	kind:  Modifier_Kind,
}

// Zero-allocation modifier set with fixed per-kind start offsets.
Modifiers :: struct {
	kinds:   Modifier_Kinds,
	offsets: [15]u32,
}

@(rodata)
MODIFIER_LENGTHS := [15]u32{
	Modifier_Kind.Declare   = 7,
	Modifier_Kind.Private   = 7,
	Modifier_Kind.Protected = 9,
	Modifier_Kind.Public    = 6,
	Modifier_Kind.Static    = 6,
	Modifier_Kind.Readonly  = 8,
	Modifier_Kind.Abstract  = 8,
	Modifier_Kind.Override  = 8,
	Modifier_Kind.Async     = 5,
	Modifier_Kind.Const     = 5,
	Modifier_Kind.In        = 2,
	Modifier_Kind.Out       = 3,
	Modifier_Kind.Default   = 7,
	Modifier_Kind.Accessor  = 8,
	Modifier_Kind.Export    = 6,
}

@(rodata)
MODIFIER_NAMES := [15]string{
	Modifier_Kind.Declare   = "declare",
	Modifier_Kind.Private   = "private",
	Modifier_Kind.Protected = "protected",
	Modifier_Kind.Public    = "public",
	Modifier_Kind.Static    = "static",
	Modifier_Kind.Readonly  = "readonly",
	Modifier_Kind.Abstract  = "abstract",
	Modifier_Kind.Override  = "override",
	Modifier_Kind.Async     = "async",
	Modifier_Kind.Const     = "const",
	Modifier_Kind.In        = "in",
	Modifier_Kind.Out       = "out",
	Modifier_Kind.Default   = "default",
	Modifier_Kind.Accessor  = "accessor",
	Modifier_Kind.Export    = "export",
}

MODIFIER_ACCESSIBILITY_KINDS :: Modifier_Kinds{.Public, .Private, .Protected}

// Compile-time table of modifiers that are illegal preceding each Modifier_Kind (Oxc/tsc parity).
@(rodata)
ILLEGAL_PRECEDING_MODIFIERS := [15]Modifier_Kinds{
	Modifier_Kind.Declare = {
		.Declare,
		.Override,
		.Abstract,
	},
	Modifier_Kind.Private = {
		.Public,
		.Private,
		.Protected,
		.Override,
		.Static,
		.Accessor,
		.Readonly,
		.Async,
		.Abstract,
	},
	Modifier_Kind.Protected = {
		.Public,
		.Private,
		.Protected,
		.Override,
		.Static,
		.Accessor,
		.Readonly,
		.Async,
		.Abstract,
	},
	Modifier_Kind.Public = {
		.Public,
		.Private,
		.Protected,
		.Override,
		.Static,
		.Accessor,
		.Readonly,
		.Async,
		.Abstract,
	},
	Modifier_Kind.Static = {
		.Static,
		.Readonly,
		.Async,
		.Accessor,
		.Override,
		.Abstract,
	},
	Modifier_Kind.Readonly = {
		.Readonly,
	},
	Modifier_Kind.Abstract = {
		.Abstract,
		.Override,
		.Accessor,
		.Static,
		.Private,
		.Async,
	},
	Modifier_Kind.Override = {
		.Override,
		.Readonly,
		.Accessor,
		.Async,
		.Declare,
	},
	Modifier_Kind.Async = {
		.Async,
		.Abstract,
	},
	Modifier_Kind.Const = {
		.Const,
	},
	Modifier_Kind.In = {
		.In,
		.Out,
	},
	Modifier_Kind.Out = {
		.Out,
	},
	Modifier_Kind.Default = {
		.Default,
	},
	Modifier_Kind.Accessor = {
		.Accessor,
	},
	Modifier_Kind.Export = {
		.Export,
		.Declare,
		.Abstract,
		.Async,
	},
}

// --- Accessors ---

@(require_results)
modifier_span :: #force_inline proc "contextless" (m: Modifier) -> sp.Span {
	return sp.from_bounds(m.start, m.start + MODIFIER_LENGTHS[m.kind])
}

@(require_results)
modifiers_empty :: #force_inline proc "contextless" () -> Modifiers {
	m: Modifiers = ---
	m.kinds = {}
	return m
}

@(require_results)
modifiers_single :: #force_inline proc "contextless" (kind: Modifier_Kind, start: u32) -> Modifiers {
	m: Modifiers = ---
	m.kinds = {kind}
	m.offsets[kind] = start
	return m
}

modifiers_add :: #force_inline proc "contextless" (m: ^Modifiers, kind: Modifier_Kind, start: u32) {
	m.kinds += {kind}
	m.offsets[kind] = start
}

@(require_results)
modifiers_contains :: #force_inline proc "contextless" (m: ^Modifiers, kind: Modifier_Kind) -> bool {
	return kind in m.kinds
}

@(require_results)
modifiers_get :: #force_inline proc "contextless" (m: ^Modifiers, kind: Modifier_Kind) -> (Modifier, bool) {
	if kind in m.kinds {
		return Modifier{start = m.offsets[kind], kind = kind}, true
	}
	return {}, false
}

// Return the accessibility modifier with deterministic priority Public > Protected > Private > None.
@(require_results)
modifiers_accessibility :: #force_inline proc "contextless" (m: ^Modifiers) -> ast.Ts_Accessibility {
	if .Public in m.kinds {
		return .Public
	}
	if .Protected in m.kinds {
		return .Protected
	}
	if .Private in m.kinds {
		return .Private
	}
	return .None
}

// Return the earliest source start offset among present modifiers, or fallback if empty.
@(require_results)
modifiers_first_start :: proc "contextless" (m: ^Modifiers, fallback: u32) -> u32 {
	if m.kinds == {} {
		return fallback
	}
	best := fallback
	for k in Modifier_Kind {
		if k in m.kinds && m.offsets[k] < best {
			best = m.offsets[k]
		}
	}
	return best
}

@(require_results)
token_kind_to_modifier_kind :: #force_inline proc "contextless" (
	k: lexer.Token_Kind,
) -> (
	Modifier_Kind,
	bool,
) {
	#partial switch k {
	case .Declare:   return .Declare, true
	case .Private:   return .Private, true
	case .Protected: return .Protected, true
	case .Public:    return .Public, true
	case .Static:    return .Static, true
	case .Readonly:  return .Readonly, true
	case .Abstract:  return .Abstract, true
	case .Override:  return .Override, true
	case .Async:     return .Async, true
	case .Const:     return .Const, true
	case .In:        return .In, true
	case .Out:       return .Out, true
	case .Default:   return .Default, true
	case .Accessor:  return .Accessor, true
	case .Export:    return .Export, true
	}
	return .Declare, false
}

@(require_results)
is_modifier_token_kind :: #force_inline proc "contextless" (k: lexer.Token_Kind) -> bool {
	_, ok := token_kind_to_modifier_kind(k)
	return ok
}

// --- Parsing ---

// Parse modifiers preceding a declaration statement (`declare`, `abstract`, `async`, etc.; never consumes `const`).
@(require_results)
eat_modifiers_before_declaration :: #force_inline proc(p: ^Parser) -> Modifiers {
	k := cur_kind(p)
	if !is_modifier_token_kind(k) || k == .Const {
		return modifiers_empty()
	}
	return _eat_modifiers_before_declaration_slow(p)
}

@(private = "file", require_results)
_eat_modifiers_before_declaration_slow :: #force_no_inline proc(p: ^Parser) -> Modifiers {
	mods := modifiers_empty()
	for {
		mod, ok := _eat_modifier_before_declaration(p)
		if !ok {
			break
		}
		_check_modifier(p, mods.kinds, mod)
		modifiers_add(&mods, mod.kind, mod.start)
	}
	return mods
}

// Parse modifiers preceding a class member, parameter, or type parameter.
@(require_results)
parse_modifiers :: #force_inline proc(
	p: ^Parser,
	permit_const_as_modifier: bool,
	stop_on_start_of_class_static_block: bool,
) -> Modifiers {
	if !is_modifier_token_kind(cur_kind(p)) {
		return modifiers_empty()
	}
	return _parse_modifiers_slow(p, permit_const_as_modifier, stop_on_start_of_class_static_block)
}

@(private = "file", require_results)
_parse_modifiers_slow :: #force_no_inline proc(
	p: ^Parser,
	permit_const_as_modifier: bool,
	stop_on_start_of_class_static_block: bool,
) -> Modifiers {
	mods := modifiers_empty()
	for {
		mod, ok := _try_parse_modifier(
			p,
			mods.kinds,
			permit_const_as_modifier,
			stop_on_start_of_class_static_block,
		)
		if !ok {
			break
		}
		_check_modifier(p, mods.kinds, mod)
		modifiers_add(&mods, mod.kind, mod.start)
	}
	return mods
}

// Consume a single contextual modifier keyword (e.g. `get`, `set`, `readonly`) if followed by a valid target.
@(require_results)
parse_contextual_modifier :: #force_inline proc(p: ^Parser, kind: lexer.Token_Kind) -> bool {
	if !at(p, kind) || lexer.token_is_escaped(p.cur_tok) {
		return false
	}
	return _eat_if_next_can_follow_modifier(p)
}

// Emit DIAG_T_INVALID_MODIFIER in source order for every modifier in `mods` not permitted by `allowed`.
verify_modifiers :: #force_inline proc(
	p: ^Parser,
	mods: ^Modifiers,
	allowed: Modifier_Kinds,
	tag := "modifier_not_allowed",
) {
	if intrinsics.unlikely((mods.kinds - allowed) != {}) {
		_verify_modifiers_cold(p, mods, allowed, tag)
	}
}

// --- Internal helpers ---

// Zero-checkpoint 1-byte classification for modifier lookahead:
// Returns +1 if next non-hspace byte definitely starts a same-line modifier target (`a..z`, `A..Z`, `_`, `$`, `[`, `#`),
// -1 if it definitely CANNOT follow a modifier (`:`, `(`, `;`, `,`, `)`, `=`, `?`, `>`, `}`, `]`, `\n`, `\r`),
// or 0 to fall back to a full lexer checkpoint (comments `/`, `{`, `*`, `.`, quotes, digits, non-ASCII, host stops).
@(private = "file", rodata)
_MODIFIER_PEEK_LUT := [128]i8{
	'a' ..= 'z' = 1,
	'A' ..= 'Z' = 1,
	'_'         = 1,
	'$'         = 1,
	'['         = 1,
	':'         = -1,
	'('         = -1,
	';'         = -1,
	','         = -1,
	')'         = -1,
	'='         = -1,
	'?'         = -1,
	'>'         = -1,
	'}'         = -1,
	']'         = -1,
	'\n'        = -1,
	'\r'        = -1,
}

@(private = "file", require_results)
_eat_modifier_before_declaration :: proc(p: ^Parser) -> (Modifier, bool) #no_bounds_check {
	if lexer.token_is_escaped(p.cur_tok) {
		return {}, false
	}
	k := cur_kind(p)
	if k == .Const {
		return {}, false
	}
	mk, ok := token_kind_to_modifier_kind(k)
	if !ok {
		return {}, false
	}
	start := cur_start(p)
	if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b {
		cls := _MODIFIER_PEEK_LUT[b]
		if cls > 0 {
			bump_any(p)
			return Modifier{start = start, kind = mk}, true
		}
		if cls < 0 && (k != .Accessor && k != .Static || (b != '\n' && b != '\r')) {
			return {}, false
		}
	}
	lex_cp := lexer.checkpoint(&p.lex)
	next := lexer.next_token(&p.lex)
	can_follow := _can_follow_modifier(next.kind)
	if k != .Accessor && k != .Static {
		can_follow = can_follow && !lexer.token_is_on_new_line(next)
	}
	if !can_follow {
		lexer.rewind(&p.lex, lex_cp)
		return {}, false
	}
	advance_to(p, next)
	return Modifier{start = start, kind = mk}, true
}

@(private = "file", require_results)
_try_parse_modifier :: proc(
	p: ^Parser,
	seen: Modifier_Kinds,
	permit_const_as_modifier: bool,
	stop_on_start_of_class_static_block: bool,
) -> (
	Modifier,
	bool,
) {
	if lexer.token_is_escaped(p.cur_tok) {
		return {}, false
	}
	mk, ok := token_kind_to_modifier_kind(cur_kind(p))
	if !ok {
		return {}, false
	}
	start := cur_start(p)

	switch mk {
	case .Const:
		if !permit_const_as_modifier {
			return {}, false
		}
		lex_cp := lexer.checkpoint(&p.lex)
		next := lexer.next_token(&p.lex)
		if lexer.token_is_on_new_line(next) || !_can_follow_modifier(next.kind) {
			lexer.rewind(&p.lex, lex_cp)
			return {}, false
		}
		advance_to(p, next)
		return Modifier{start = start, kind = mk}, true

	case .Static:
		if .Static in seen {
			return {}, false
		}
		after_js_accessor := !is_ts(p) && (.Accessor in seen)
		lex_cp := lexer.checkpoint(&p.lex)
		next := lexer.next_token(&p.lex)
		if (stop_on_start_of_class_static_block && next.kind == .L_Curly) ||
			(after_js_accessor && lexer.token_is_on_new_line(next)) ||
			!_can_follow_modifier(next.kind) {
			lexer.rewind(&p.lex, lex_cp)
			return {}, false
		}
		advance_to(p, next)
		return Modifier{start = start, kind = mk}, true

	case .Declare, .Private, .Protected, .Public, .Readonly, .Abstract, .Override, .Async, .In, .Out, .Default, .Accessor, .Export:
		if !_eat_if_next_can_follow_modifier(p) {
			return {}, false
		}
		return Modifier{start = start, kind = mk}, true
	}
	return {}, false
}

@(private = "file", require_results)
_eat_if_next_can_follow_modifier :: proc(p: ^Parser) -> bool #no_bounds_check {
	k := cur_kind(p)
	if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b {
		cls := _MODIFIER_PEEK_LUT[b]
		if cls > 0 {
			bump_any(p)
			return true
		}
		if cls < 0 && (k != .Get && k != .Set || (b != '\n' && b != '\r')) {
			return false
		}
	}
	lex_cp := lexer.checkpoint(&p.lex)
	next := lexer.next_token(&p.lex)
	if k == .Get || k == .Set {
		if !_can_follow_get_or_set_keyword(next.kind) {
			lexer.rewind(&p.lex, lex_cp)
			return false
		}
		advance_to(p, next)
		return true
	}
	if lexer.token_is_on_new_line(next) || !_can_follow_modifier(next.kind) {
		lexer.rewind(&p.lex, lex_cp)
		return false
	}
	advance_to(p, next)
	return true
}

// Match TypeScript's `canFollowModifier` / Oxc's `can_follow_modifier`:
// `[`, `{`, `*`, `...`, PrivateIdentifier, or any LiteralPropertyName (IdentifierName, Str, Number/BigInt).
@(private = "file", require_results)
_can_follow_modifier :: #force_inline proc "contextless" (k: lexer.Token_Kind) -> bool {
	#partial switch k {
	case .Private_Ident, .L_Brack, .L_Curly, .Star, .Dot3, .Str:
		return true
	}
	return lexer.kind_is_identifier_name(k) || lexer.kind_is_number(k)
}

@(private = "file", require_results)
_can_follow_get_or_set_keyword :: #force_inline proc "contextless" (k: lexer.Token_Kind) -> bool {
	return(
		k == .L_Brack ||
		k == .Private_Ident ||
		k == .Str ||
		lexer.kind_is_number(k) ||
		lexer.kind_is_identifier_name(k) \
	)
}

@(private = "file")
_check_modifier :: #force_inline proc(p: ^Parser, existing: Modifier_Kinds, mod: Modifier) {
	illegal := ILLEGAL_PRECEDING_MODIFIERS[mod.kind]
	if intrinsics.unlikely((existing & illegal) != {}) {
		_illegal_modifier_error_cold(p, existing, mod)
	}
}

@(private = "file", cold)
_illegal_modifier_error_cold :: proc(p: ^Parser, existing: Modifier_Kinds, mod: Modifier) {
	span := modifier_span(mod)
	if mod.kind in MODIFIER_ACCESSIBILITY_KINDS {
		if (existing & MODIFIER_ACCESSIBILITY_KINDS) != {} {
			_ = error_at(
				p,
				diag.DIAG_T_DUPLICATE_MODIFIER,
				span,
				"accessibility_modifier_already_seen",
				found = MODIFIER_NAMES[mod.kind],
			)
			return
		}
	} else if mod.kind in existing {
		_ = error_at(
			p,
			diag.DIAG_T_DUPLICATE_MODIFIER,
			span,
			"modifier_already_seen",
			found = MODIFIER_NAMES[mod.kind],
		)
		return
	}

	illegal_found := ILLEGAL_PRECEDING_MODIFIERS[mod.kind] & existing
	prev_kind := Modifier_Kind.Declare
	for k in Modifier_Kind {
		if k in illegal_found {
			prev_kind = k
			break
		}
	}

	if (mod.kind == .Static && prev_kind == .Abstract) ||
		(mod.kind == .Abstract && prev_kind == .Static) ||
		(mod.kind == .Private && prev_kind == .Abstract) ||
		(mod.kind == .Abstract && prev_kind == .Private) ||
		(mod.kind == .Async && prev_kind == .Abstract) ||
		(mod.kind == .Abstract && prev_kind == .Async) ||
		(mod.kind == .Override && prev_kind == .Declare) {
		_ = error_at(
			p,
			diag.DIAG_T_INVALID_MODIFIER,
			span,
			"mutually_exclusive_modifiers",
			found = MODIFIER_NAMES[mod.kind],
		)
		return
	}

	if mod.kind == .Declare && prev_kind == .Override {
		_ = error_at(
			p,
			diag.DIAG_T_INVALID_AMBIENT_CONTEXT,
			span,
			"override_in_ambient_context",
			found = "override",
		)
		return
	}

	_ = error_at(
		p,
		diag.DIAG_T_INVALID_MODIFIER_ORDER,
		span,
		"modifier_order",
		expected = MODIFIER_NAMES[mod.kind],
		found = MODIFIER_NAMES[prev_kind],
	)
}

@(private = "file", cold)
_verify_modifiers_cold :: proc(
	p: ^Parser,
	mods: ^Modifiers,
	allowed: Modifier_Kinds,
	tag: string,
) {
	disallowed := mods.kinds - allowed
	list: [15]Modifier
	count := 0
	for k in Modifier_Kind {
		if k in disallowed {
			list[count] = Modifier{start = mods.offsets[k], kind = k}
			count += 1
		}
	}
	// Insertion sort by source start offset (at most 15 elements).
	for i in 1 ..< count {
		key := list[i]
		j := i - 1
		for j >= 0 && list[j].start > key.start {
			list[j + 1] = list[j]
			j -= 1
		}
		list[j + 1] = key
	}
	for i in 0 ..< count {
		m := list[i]
		_ = error_at(
			p,
			diag.DIAG_T_INVALID_MODIFIER,
			modifier_span(m),
			tag,
			found = MODIFIER_NAMES[m.kind],
		)
	}
}
