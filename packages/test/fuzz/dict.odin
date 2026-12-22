#+vet explicit-allocators
package fuzz

import "core:math"
import "core:mem"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import "mimir:arena"
import "mimir:ast"
import "mimir:regex"
import "mimir:source"
import sp "mimir:span"
import mjson "../../json"

MAX_DICT_STRING_LEN :: 128
MAX_DICT_STRINGS    :: 512
MAX_DICT_NUMBERS    :: 256
MAX_DICT_PUMPS      :: 64
MAX_DICT_JSON_BYTES :: 1 * mem.Megabyte

// Dictionary of AST-extracted literals, regex tokens, and synthesized ReDoS pumps.
Fuzz_Dict :: struct {
	strings:   [dynamic]string,
	numbers:   [dynamic]f64,
	pumps:     [dynamic]string,
	seen_strs: map[string]struct{},
	seen_pumps: map[string]struct{},
	allocator: mem.Allocator,
}

fuzz_dict_init :: proc(d: ^Fuzz_Dict, allocator: mem.Allocator) -> mem.Allocator_Error {
	d^ = Fuzz_Dict{allocator = allocator}
	s, serr := make([dynamic]string, 0, 32, allocator)
	if serr != .None {
		return serr
	}
	n, nerr := make([dynamic]f64, 0, 16, allocator)
	if nerr != .None {
		delete(s)
		return nerr
	}
	p, perr := make([dynamic]string, 0, 8, allocator)
	if perr != .None {
		delete(s)
		delete(n)
		return perr
	}
	sm, smerr := make(map[string]struct{}, 64, allocator)
	if smerr != .None {
		delete(s)
		delete(n)
		delete(p)
		return smerr
	}
	pm, pmerr := make(map[string]struct{}, 16, allocator)
	if pmerr != .None {
		delete(s)
		delete(n)
		delete(p)
		delete(sm)
		return pmerr
	}
	d.strings = s
	d.numbers = n
	d.pumps = p
	d.seen_strs = sm
	d.seen_pumps = pm
	return .None
}

fuzz_dict_destroy :: proc(d: ^Fuzz_Dict) {
	if d == nil {
		return
	}
	alloc := d.allocator
	if alloc.procedure != nil {
		for s in d.strings {
			delete(s, alloc)
		}
		for p in d.pumps {
			delete(p, alloc)
		}
	}
	delete(d.strings)
	delete(d.numbers)
	delete(d.pumps)
	delete(d.seen_strs)
	delete(d.seen_pumps)
	d^ = {}
}

fuzz_dict_add_string :: proc(d: ^Fuzz_Dict, s: string) {
	if d == nil || len(s) == 0 || len(s) > MAX_DICT_STRING_LEN || len(d.strings) >= MAX_DICT_STRINGS {
		return
	}
	if _, exists := d.seen_strs[s]; exists {
		return
	}
	cloned, err := strings.clone(s, d.allocator)
	if err != .None {
		return
	}
	if _, aerr := append(&d.strings, cloned); aerr != .None {
		delete(cloned, d.allocator)
		return
	}
	d.seen_strs[cloned] = {}
}

fuzz_dict_add_pump :: proc(d: ^Fuzz_Dict, s: string) {
	if d == nil || len(s) == 0 || len(s) > 256 || len(d.pumps) >= MAX_DICT_PUMPS {
		return
	}
	if _, exists := d.seen_pumps[s]; exists {
		return
	}
	cloned, err := strings.clone(s, d.allocator)
	if err != .None {
		return
	}
	if _, aerr := append(&d.pumps, cloned); aerr != .None {
		delete(cloned, d.allocator)
		return
	}
	d.seen_pumps[cloned] = {}
	fuzz_dict_add_string(d, cloned)
}

fuzz_dict_add_number :: proc(d: ^Fuzz_Dict, v: f64) {
	if d == nil || math.is_nan(v) || math.is_inf(v, 0) || len(d.numbers) >= MAX_DICT_NUMBERS {
		return
	}
	for existing in d.numbers {
		if existing == v {
			return
		}
	}
	_, _ = append(&d.numbers, v)
}

@(private = "file")
_Dict_Walk_State :: struct {
	dict:      ^Fuzz_Dict,
	tmp_arena: ^arena.Arena,
}

// Extract string literals, template quasis, numeric literals, regex tokens, and ReDoS pumps from an AST Program.
fuzz_dict_extract_program :: proc(d: ^Fuzz_Dict, prog: ^ast.Program) {
	if d == nil || prog == nil {
		return
	}

	tmp_arena: arena.Arena
	if arena.init(&tmp_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
	}) != nil {
		return
	}
	defer arena.destroy(&tmp_arena)

	state := _Dict_Walk_State{
		dict      = d,
		tmp_arena = &tmp_arena,
	}

	ctx: ast.Walk_Ctx
	ast.walk_ctx_init(&ctx, d.allocator, &state)
	defer ast.walk_ctx_destroy(&ctx)

	visitor := ast.Visitor{
		enter_node = _dict_enter_node,
	}
	ast.walk_program(prog, &visitor, &ctx)
}

@(private = "file")
_dict_enter_node :: proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
	state := (^_Dict_Walk_State)(ctx.user_data)
	if state == nil || state.dict == nil {
		return .Stop
	}

	#partial switch n in node {
	case ^ast.String_Literal:
		if n != nil {
			s := string(n.value)
			if len(s) >= 1 && len(s) <= MAX_DICT_STRING_LEN {
				fuzz_dict_add_string(state.dict, s)
			}
		}
	case ^ast.Template_Literal:
		if n != nil {
			for q in n.quasis {
				s := string(q.cooked)
				if len(s) >= 1 && len(s) <= MAX_DICT_STRING_LEN {
					fuzz_dict_add_string(state.dict, s)
				}
			}
		}
	case ^ast.Numeric_Literal:
		if n != nil {
			fuzz_dict_add_number(state.dict, n.value)
			// Also add adjacent boundary values (n - 1, n + 1) to quickly cross `>`, `<`, `>=`, `<=`.
			if math.abs(n.value) < 1e15 {
				fuzz_dict_add_number(state.dict, n.value - 1)
				fuzz_dict_add_number(state.dict, n.value + 1)
			}
		}
	case ^ast.RegExp_Literal:
		if n != nil && len(n.pattern) > 0 {
			flags := transmute(regex.Flags)n.flags
			fuzz_dict_analyze_regex(state.dict, state.tmp_arena, n.pattern, flags)
		}
	case ^ast.New_Expr:
		if n != nil && len(n.arguments) >= 1 {
			if id, ok := n.callee.(^ast.Ident_Ref); ok && id != nil && id.name == "RegExp" {
				if sl, is_str := n.arguments[0].(^ast.String_Literal); is_str && sl != nil {
					fuzz_dict_analyze_regex(state.dict, state.tmp_arena, string(sl.value), {})
				}
			}
		}
	}
	return .Continue
}

// Parse a regular expression pattern with mimir:regex, extract literal tokens/samples,
// and synthesize escalating ReDoS pump strings for nested quantifiers / ambiguous alternations.
fuzz_dict_analyze_regex :: proc(
	d: ^Fuzz_Dict,
	tmp_arena: ^arena.Arena,
	pattern: string,
	flags: regex.Flags,
) {
	if d == nil || tmp_arena == nil || len(pattern) == 0 {
		return
	}
	arena.reset(tmp_arena)
	res := regex.parse_pattern(tmp_arena, pattern, flags)
	if res.has_errors || res.pattern == nil {
		return
	}

	prefix_buf: [64]u8
	prefix_len := 0
	_extract_regex_disjunction(d, &res.pattern.body, 0, 0, prefix_buf[:], &prefix_len)
}

@(private = "file")
_MAX_REGEX_WALK_DEPTH :: 32

@(private = "file")
_extract_regex_disjunction :: proc(
	d: ^Fuzz_Dict,
	disj: ^regex.Disjunction,
	quant_depth: int,
	depth: int,
	prefix_buf: []u8,
	prefix_len: ^int,
) {
	if disj == nil || depth > _MAX_REGEX_WALK_DEPTH {
		return
	}
	for &alt in disj.body {
		lit_run: [64]u8
		lit_n := 0
		alt_prefix_len := prefix_len^
		for term in alt.body {
			#partial switch t in term {
			case ^regex.Character:
				if t != nil && t.value >= 0x20 && t.value < 0x7F {
					if lit_n < len(lit_run) {
						lit_run[lit_n] = u8(t.value)
						lit_n += 1
					}
					if quant_depth == 0 && alt_prefix_len < len(prefix_buf) {
						prefix_buf[alt_prefix_len] = u8(t.value)
						alt_prefix_len += 1
					}
				}
			case:
				if lit_n >= 2 {
					fuzz_dict_add_string(d, string(lit_run[:lit_n]))
				}
				lit_n = 0
				_extract_regex_term(d, term, quant_depth, depth + 1, prefix_buf[:alt_prefix_len])
			}
		}
		if lit_n >= 2 {
			fuzz_dict_add_string(d, string(lit_run[:lit_n]))
		}
	}
}

@(private = "file")
_extract_regex_term :: proc(
	d: ^Fuzz_Dict,
	term: regex.Term,
	quant_depth: int,
	depth: int,
	prefix: []u8,
) {
	if depth > _MAX_REGEX_WALK_DEPTH {
		return
	}
	#partial switch t in term {
	case ^regex.Quantifier:
		if t == nil {
			return
		}
		is_star_plus := t.max == regex.QUANTIFIER_UNBOUNDED || t.max >= 4
		if is_star_plus {
			// Case 1: Already inside an outer quantifier -> nested quantifier!
			if quant_depth > 0 {
				if ch, ok := _regex_sample_char(t.body, 0); ok {
					_emit_redos_pumps(d, prefix, ch)
				}
			}
			// Case 2: Outer quantifier directly wraps an inner quantifier or overlapping alternation.
			if _regex_has_inner_backtracking(t.body, 0) {
				if ch, ok := _regex_sample_char(t.body, 0); ok {
					_emit_redos_pumps(d, prefix, ch)
				}
			}
			next_depth := quant_depth + 1
			_extract_regex_term(d, t.body, next_depth, depth + 1, prefix)
		} else {
			_extract_regex_term(d, t.body, quant_depth, depth + 1, prefix)
		}
	case ^regex.Capturing_Group:
		if t != nil {
			pbuf: [64]u8
			plen := min(len(prefix), len(pbuf))
			copy(pbuf[:plen], prefix[:plen])
			_extract_regex_disjunction(d, &t.body, quant_depth, depth + 1, pbuf[:], &plen)
		}
	case ^regex.Ignore_Group:
		if t != nil {
			pbuf: [64]u8
			plen := min(len(prefix), len(pbuf))
			copy(pbuf[:plen], prefix[:plen])
			_extract_regex_disjunction(d, &t.body, quant_depth, depth + 1, pbuf[:], &plen)
		}
	case ^regex.Look_Around_Assertion:
		if t != nil {
			pbuf: [64]u8
			plen := min(len(prefix), len(pbuf))
			copy(pbuf[:plen], prefix[:plen])
			_extract_regex_disjunction(d, &t.body, quant_depth, depth + 1, pbuf[:], &plen)
		}
	case ^regex.Character_Class:
		if t != nil {
			if ch, ok := _char_class_sample_char(t); ok {
				s: [4]u8
				s[0], s[1], s[2], s[3] = ch, ch, ch, ch
				fuzz_dict_add_string(d, string(s[:]))
			}
		}
	}
}

@(private = "file", require_results)
_regex_has_inner_backtracking :: proc(term: regex.Term, depth: int) -> bool {
	if depth > _MAX_REGEX_WALK_DEPTH {
		return false
	}
	#partial switch t in term {
	case ^regex.Quantifier:
		if t != nil && (t.max == regex.QUANTIFIER_UNBOUNDED || t.max >= 2) {
			return true
		}
	case ^regex.Capturing_Group:
		if t != nil {
			return _disjunction_has_backtracking(&t.body, depth + 1)
		}
	case ^regex.Ignore_Group:
		if t != nil {
			return _disjunction_has_backtracking(&t.body, depth + 1)
		}
	}
	return false
}

@(private = "file", require_results)
_disjunction_has_backtracking :: proc(disj: ^regex.Disjunction, depth: int) -> bool {
	if disj == nil || depth > _MAX_REGEX_WALK_DEPTH {
		return false
	}
	// Overlapping alternation inside a quantifier, e.g. `(a|aa)+`, `(a|ab)+`, `([a-z]|[a-z0-9])+`.
	if len(disj.body) >= 2 {
		c0, ok0 := _alt_sample_char(&disj.body[0], depth + 1)
		if ok0 {
			for i in 1 ..< len(disj.body) {
				if ci, oki := _alt_sample_char(&disj.body[i], depth + 1); oki && ci == c0 {
					return true
				}
			}
		}
	}
	// Nested quantifier or repeated adjacent ambiguous quantifiers inside a group.
	for &alt in disj.body {
		for term in alt.body {
			if _regex_has_inner_backtracking(term, depth + 1) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_alt_sample_char :: proc(alt: ^regex.Alternative, depth: int) -> (u8, bool) {
	if alt == nil || depth > _MAX_REGEX_WALK_DEPTH {
		return 0, false
	}
	for term in alt.body {
		if ch, ok := _regex_sample_char(term, depth + 1); ok {
			return ch, true
		}
	}
	return 0, false
}

@(private = "file", require_results)
_regex_sample_char :: proc(term: regex.Term, depth: int) -> (u8, bool) {
	if depth > _MAX_REGEX_WALK_DEPTH {
		return 0, false
	}
	#partial switch t in term {
	case ^regex.Character:
		if t != nil && t.value >= 0x20 && t.value < 0x7F {
			return u8(t.value), true
		}
	case ^regex.Dot:
		return 'a', true
	case ^regex.Character_Class_Escape:
		if t != nil {
			switch t.kind {
			case .D:
				return '0', true
			case .Negative_D:
				return 'a', true
			case .S:
				return ' ', true
			case .Negative_S:
				return 'a', true
			case .W:
				return 'a', true
			case .Negative_W:
				return '-', true
			}
		}
	case ^regex.Character_Class:
		return _char_class_sample_char(t)
	case ^regex.Quantifier:
		if t != nil {
			return _regex_sample_char(t.body, depth + 1)
		}
	case ^regex.Capturing_Group:
		if t != nil && len(t.body.body) > 0 {
			return _alt_sample_char(&t.body.body[0], depth + 1)
		}
	case ^regex.Ignore_Group:
		if t != nil && len(t.body.body) > 0 {
			return _alt_sample_char(&t.body.body[0], depth + 1)
		}
	}
	return 0, false
}

@(private = "file", require_results)
_char_class_sample_char :: proc(cc: ^regex.Character_Class) -> (u8, bool) {
	if cc == nil {
		return 0, false
	}
	if cc.negative {
		// Pick a printable ASCII char that avoids common negated sets (like [^a] or [^\n]).
		return 'a', true
	}
	for item in cc.body {
		#partial switch c in item {
		case ^regex.Character:
			if c != nil && c.value >= 0x20 && c.value < 0x7F {
				return u8(c.value), true
			}
		case ^regex.Character_Class_Range:
			if c != nil && c.min.value >= 0x20 && c.min.value < 0x7F {
				return u8(c.min.value), true
			}
		case ^regex.Character_Class_Escape:
			if c != nil {
				switch c.kind {
				case .D:
					return '0', true
				case .S:
					return ' ', true
				case .W, .Negative_D, .Negative_S:
					return 'a', true
				case .Negative_W:
					return '-', true
				}
			}
		}
	}
	return 0, false
}

@(private = "file")
_emit_redos_pumps :: proc(d: ^Fuzz_Dict, prefix: []u8, ch: u8) {
	// Pick a non-matching terminator that forces catastrophic backtracking.
	term := u8('!')
	if ch == '!' {
		term = '@'
	} else if ch == ' ' {
		term = 'X'
	}

	PUMP_LENS :: [4]int{26, 30, 34, 42}

	buf: [128]u8
	for n in PUMP_LENS {
		if n + 1 >= len(buf) {
			continue
		}
		for i in 0 ..< n {
			buf[i] = ch
		}
		buf[n] = term
		fuzz_dict_add_pump(d, string(buf[:n + 1]))

		if len(prefix) > 0 && len(prefix) + n + 1 < len(buf) {
			copy(buf[:len(prefix)], prefix)
			for i in 0 ..< n {
				buf[len(prefix) + i] = ch
			}
			buf[len(prefix) + n] = term
			fuzz_dict_add_pump(d, string(buf[:len(prefix) + n + 1]))
		}
	}

	// Ensure utf8 import is meaningfully used if needed for future unicode pumps; keep clean check.
	_ = utf8.RUNE_SELF
}

// Extract string and numeric constants from a JSON/JSONC source string into `d` using `packages/json`.
// Leaf values are extracted before object keys so data constants take priority in initial seeds.
fuzz_dict_extract_json :: proc(d: ^Fuzz_Dict, json_text: string) {
	if d == nil || len(json_text) == 0 || len(json_text) > MAX_DICT_JSON_BYTES {
		return
	}
	tmp_arena: arena.Arena
	if arena.init(&tmp_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
	}) != nil {
		return
	}
	defer arena.destroy(&tmp_arena)

	sf, sferr := source.from_string(sp.SOURCE_ID_FIRST, "<dict.json>", json_text, {})
	if sferr != nil {
		return
	}
	res := mjson.parse(&tmp_arena, &sf, nil, mjson.JSON_OPTIONS_JSONC)
	if res.doc == nil || !res.doc.has_root {
		return
	}
	_extract_json_dict_value(d, &res.doc.root, 0)
}

// Read and extract dictionary tokens from a workspace `.json` file on disk (bounded to 1 MiB).
fuzz_dict_extract_json_file :: proc(d: ^Fuzz_Dict, file_path: string, allocator: mem.Allocator) {
	if d == nil || len(file_path) == 0 {
		return
	}
	fi, serr := os.stat(file_path, allocator)
	if serr != nil {
		return
	}
	fsize := fi.size
	ftype := fi.type
	os.file_info_delete(fi, allocator)
	if ftype != .Regular || fsize <= 0 || fsize > MAX_DICT_JSON_BYTES {
		return
	}
	raw, rerr := os.read_entire_file(file_path, allocator)
	if rerr != nil {
		return
	}
	defer delete(raw, allocator)
	fuzz_dict_extract_json(d, string(raw))
}

@(private = "file")
_MAX_JSON_DICT_DEPTH :: 32

@(private = "file")
_extract_json_dict_value :: proc(d: ^Fuzz_Dict, v: ^mjson.Value, depth: int) {
	if d == nil || v == nil || depth > _MAX_JSON_DICT_DEPTH {
		return
	}
	#partial switch v.kind {
	case .String:
		if s, ok := mjson.value_string(v); ok && len(s) >= 1 && len(s) <= MAX_DICT_STRING_LEN {
			fuzz_dict_add_string(d, s)
		}
	case .Int, .Float:
		if num, ok := mjson.value_number(v); ok {
			fuzz_dict_add_number(d, num)
			if math.abs(num) < 1e15 {
				fuzz_dict_add_number(d, num - 1)
				fuzz_dict_add_number(d, num + 1)
			}
		}
	case .Array:
		if elems, ok := mjson.value_array(v); ok {
			for &el in elems {
				_extract_json_dict_value(d, &el, depth + 1)
			}
		}
	case .Object:
		if obj, ok := mjson.value_object(v); ok {
			// Pass 1: extract member values first so magic constants enter early initial seeds.
			for &m in obj.members {
				_extract_json_dict_value(d, &m.value, depth + 1)
			}
			// Pass 2: also seed object keys (useful for JSON lookup tables).
			for &m in obj.members {
				if len(m.key) >= 1 && len(m.key) <= MAX_DICT_STRING_LEN {
					fuzz_dict_add_string(d, m.key)
				}
			}
		}
	}
}
