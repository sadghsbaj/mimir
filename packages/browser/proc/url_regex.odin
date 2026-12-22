#+vet explicit-allocators
package browser_proc

import "core:mem"
import "core:unicode/utf8"
import "mimir:arena"
import mregex "mimir:regex"

@(private = "file")
MAX_URL_REGEX_INSTS :: 4096

@(private = "file")
MAX_URL_REGEX_QUANT_EXPAND :: u64(256)

@(private = "file")
MAX_URL_REGEX_COMPILE_STEPS :: 16384

@(private = "file")
URL_Regex_Op :: enum u8 {
	Match = 0,
	Any_Rune,        // Matches any UTF-8 rune (used for unanchored search prefix)
	Rune,            // Exact Unicode scalar `r`
	Dot,             // Any rune except '\n' and '\r' (or any rune if `dot_all`)
	Class_Escape,    // \d, \D, \s, \S, \w, \W
	Char_Class,      // Compiled character class at `classes[x]`
	Assert_Start,    // ^ or \A
	Assert_End,      // $ or \z
	Assert_Word,     // \b
	Assert_Not_Word, // \B
	Save,            // Record byte offset into capture slot `slot` (0..3)
	Jump,            // Unconditional jump to `x`
	Split,           // Priority branch: try `x` before `y`
}

@(private = "file")
URL_Regex_Inst :: struct {
	op:          URL_Regex_Op,
	slot:        u8,
	esc:         mregex.Class_Escape_Kind,
	ignore_case: bool,
	dot_all:     bool,
	r:           rune,
	x:           int,
	y:           int,
}

@(private = "file")
URL_Regex_Range :: struct {
	lo: rune,
	hi: rune,
}

@(private = "file")
URL_Regex_Class :: struct {
	ranges:      []URL_Regex_Range,
	escapes:     []mregex.Class_Escape_Kind,
	negative:    bool,
	ignore_case: bool,
}

// Compiled ReDoS-safe PikeVM program built from a `mimir:regex` AST.
// Tracks capture group 0 (full match) and capture group 1 (first capturing group).
@(private)
URL_Regex :: struct {
	insts:     []URL_Regex_Inst,
	classes:   []URL_Regex_Class,
	allocator: mem.Allocator,
}

@(private = "file")
URL_Regex_Compiler :: struct {
	insts:         [dynamic]URL_Regex_Inst,
	classes:       [dynamic]URL_Regex_Class,
	allocator:     mem.Allocator,
	next_group:    int,
	compile_steps: int,
	ignore_case:   bool,
	dot_all:       bool,
	failed:        bool,
}

@(private = "file")
emit_inst :: proc(c: ^URL_Regex_Compiler, inst: URL_Regex_Inst) -> int {
	if c.failed || len(c.insts) >= MAX_URL_REGEX_INSTS {
		c.failed = true
		return -1
	}
	idx := len(c.insts)
	if _, err := append(&c.insts, inst); err != .None {
		c.failed = true
		return -1
	}
	return idx
}

@(private = "file")
compile_char_class :: proc(c: ^URL_Regex_Compiler, cc: ^mregex.Character_Class) {
	if c.failed || cc == nil || cc.kind != .Union {
		c.failed = true
		return
	}
	ranges, rerr := make([dynamic]URL_Regex_Range, 0, len(cc.body), c.allocator)
	if rerr != .None {
		c.failed = true
		return
	}
	escapes, eerr := make([dynamic]mregex.Class_Escape_Kind, 0, 4, c.allocator)
	if eerr != .None {
		delete(ranges)
		c.failed = true
		return
	}

	for item in cc.body {
		switch v in item {
		case ^mregex.Character:
			if v == nil {
				c.failed = true
				break
			}
			ch := rune(v.value)
			if _, aerr := append(&ranges, URL_Regex_Range{lo = ch, hi = ch}); aerr != .None {
				c.failed = true
			}
		case ^mregex.Character_Class_Range:
			if v == nil {
				c.failed = true
				break
			}
			if _, aerr := append(&ranges, URL_Regex_Range{lo = rune(v.min.value), hi = rune(v.max.value)}); aerr != .None {
				c.failed = true
			}
		case ^mregex.Character_Class_Escape:
			if v == nil {
				c.failed = true
				break
			}
			if _, aerr := append(&escapes, v.kind); aerr != .None {
				c.failed = true
			}
		case ^mregex.Unicode_Property_Escape, ^mregex.Character_Class, ^mregex.Class_String_Disjunction:
			c.failed = true
		}
		if c.failed {
			delete(ranges)
			delete(escapes)
			return
		}
	}

	cls_idx := len(c.classes)
	cls := URL_Regex_Class{
		ranges      = ranges[:],
		escapes     = escapes[:],
		negative    = cc.negative,
		ignore_case = c.ignore_case,
	}
	if _, aerr := append(&c.classes, cls); aerr != .None {
		delete(ranges)
		delete(escapes)
		c.failed = true
		return
	}
	_ = emit_inst(c, URL_Regex_Inst{op = .Char_Class, x = cls_idx})
}

@(private = "file")
advance_groups_in_disjunction :: proc(c: ^URL_Regex_Compiler, d: mregex.Disjunction) {
	if c.failed {
		return
	}
	for alt in d.body {
		for term in alt.body {
			advance_groups_in_term(c, term)
			if c.failed {
				return
			}
		}
	}
}

@(private = "file")
advance_groups_in_term :: proc(c: ^URL_Regex_Compiler, term: mregex.Term) {
	if c.failed {
		return
	}
	c.compile_steps += 1
	if c.compile_steps > MAX_URL_REGEX_COMPILE_STEPS {
		c.failed = true
		return
	}
	switch v in term {
	case ^mregex.Capturing_Group:
		if v == nil {
			c.failed = true
			return
		}
		c.next_group += 1
		advance_groups_in_disjunction(c, v.body)
	case ^mregex.Ignore_Group:
		if v == nil {
			c.failed = true
			return
		}
		advance_groups_in_disjunction(c, v.body)
	case ^mregex.Quantifier:
		if v == nil {
			c.failed = true
			return
		}
		advance_groups_in_term(c, v.body)
	case ^mregex.Character, ^mregex.Dot, ^mregex.Character_Class_Escape, ^mregex.Character_Class, ^mregex.Boundary_Assertion:
		// No capturing groups.
	case ^mregex.Look_Around_Assertion, ^mregex.Unicode_Property_Escape, ^mregex.Indexed_Reference, ^mregex.Named_Reference:
		c.failed = true
	}
}

@(private = "file")
compile_quantifier :: proc(c: ^URL_Regex_Compiler, q: ^mregex.Quantifier) {
	if c.failed || q == nil {
		c.failed = true
		return
	}
	c.compile_steps += 1
	if c.compile_steps > MAX_URL_REGEX_COMPILE_STEPS {
		c.failed = true
		return
	}
	unbounded := q.max == mregex.QUANTIFIER_UNBOUNDED
	if q.min > MAX_URL_REGEX_QUANT_EXPAND || (!unbounded && q.max > MAX_URL_REGEX_QUANT_EXPAND) {
		c.failed = true
		return
	}
	if !unbounded && q.max < q.min {
		c.failed = true
		return
	}

	// `{0}` / `{0,0}` emits no instructions, but still numbers any capturing groups inside `q.body`.
	if !unbounded && q.max == 0 {
		advance_groups_in_term(c, q.body)
		return
	}

	saved_group := c.next_group
	end_group := saved_group

	if unbounded {
		if q.min == 0 {
			// e* or e*?
			split_pc := emit_inst(c, URL_Regex_Inst{op = .Split})
			if c.failed {
				return
			}
			body_pc := len(c.insts)
			c.next_group = saved_group
			compile_term(c, q.body)
			end_group = c.next_group
			if c.failed {
				return
			}
			if len(c.insts) == body_pc {
				// Zero-instruction body: roll back the useless Split loop.
				resize(&c.insts, split_pc)
				c.next_group = end_group
				return
			}
			_ = emit_inst(c, URL_Regex_Inst{op = .Jump, x = split_pc})
			if c.failed {
				return
			}
			after_pc := len(c.insts)
			if q.greedy {
				c.insts[split_pc].x = body_pc
				c.insts[split_pc].y = after_pc
			} else {
				c.insts[split_pc].x = after_pc
				c.insts[split_pc].y = body_pc
			}
			c.next_group = end_group
			return
		}

		// e{min,} with min >= 1: emit (min - 1) mandatory copies, then 1+ loop.
		for _ in u64(0) ..< q.min - 1 {
			c.compile_steps += 1
			if c.compile_steps > MAX_URL_REGEX_COMPILE_STEPS {
				c.failed = true
				return
			}
			before := len(c.insts)
			c.next_group = saved_group
			compile_term(c, q.body)
			end_group = c.next_group
			if c.failed {
				return
			}
			if len(c.insts) == before {
				c.next_group = end_group
				return
			}
		}
		loop_pc := len(c.insts)
		c.next_group = saved_group
		compile_term(c, q.body)
		end_group = c.next_group
		if c.failed {
			return
		}
		if len(c.insts) == loop_pc {
			c.next_group = end_group
			return
		}
		split_pc := emit_inst(c, URL_Regex_Inst{op = .Split})
		if c.failed {
			return
		}
		after_pc := len(c.insts)
		if q.greedy {
			c.insts[split_pc].x = loop_pc
			c.insts[split_pc].y = after_pc
		} else {
			c.insts[split_pc].x = after_pc
			c.insts[split_pc].y = loop_pc
		}
		c.next_group = end_group
		return
	}

	// Finite repetition e{min, max}.
	for _ in u64(0) ..< q.min {
		c.compile_steps += 1
		if c.compile_steps > MAX_URL_REGEX_COMPILE_STEPS {
			c.failed = true
			return
		}
		before := len(c.insts)
		c.next_group = saved_group
		compile_term(c, q.body)
		end_group = c.next_group
		if c.failed {
			return
		}
		if len(c.insts) == before {
			c.next_group = end_group
			return
		}
	}
	for _ in q.min ..< q.max {
		c.compile_steps += 1
		if c.compile_steps > MAX_URL_REGEX_COMPILE_STEPS {
			c.failed = true
			return
		}
		split_pc := emit_inst(c, URL_Regex_Inst{op = .Split})
		if c.failed {
			return
		}
		body_pc := len(c.insts)
		c.next_group = saved_group
		compile_term(c, q.body)
		end_group = c.next_group
		if c.failed {
			return
		}
		if len(c.insts) == body_pc {
			resize(&c.insts, split_pc)
			c.next_group = end_group
			return
		}
		after_pc := len(c.insts)
		if q.greedy {
			c.insts[split_pc].x = body_pc
			c.insts[split_pc].y = after_pc
		} else {
			c.insts[split_pc].x = after_pc
			c.insts[split_pc].y = body_pc
		}
	}
	c.next_group = end_group
}

@(private = "file")
compile_term :: proc(c: ^URL_Regex_Compiler, term: mregex.Term) {
	if c.failed {
		return
	}
	c.compile_steps += 1
	if c.compile_steps > MAX_URL_REGEX_COMPILE_STEPS {
		c.failed = true
		return
	}
	switch v in term {
	case ^mregex.Character:
		if v == nil {
			c.failed = true
			return
		}
		_ = emit_inst(c, URL_Regex_Inst{
			op          = .Rune,
			r           = rune(v.value),
			ignore_case = c.ignore_case,
		})
	case ^mregex.Dot:
		_ = emit_inst(c, URL_Regex_Inst{
			op      = .Dot,
			dot_all = c.dot_all,
		})
	case ^mregex.Character_Class_Escape:
		if v == nil {
			c.failed = true
			return
		}
		_ = emit_inst(c, URL_Regex_Inst{
			op  = .Class_Escape,
			esc = v.kind,
		})
	case ^mregex.Character_Class:
		compile_char_class(c, v)
	case ^mregex.Boundary_Assertion:
		if v == nil {
			c.failed = true
			return
		}
		switch v.kind {
		case .Start, .Start_Buffer:
			_ = emit_inst(c, URL_Regex_Inst{op = .Assert_Start})
		case .End, .End_Buffer, .End_Buffer_Optional_Newline:
			_ = emit_inst(c, URL_Regex_Inst{op = .Assert_End})
		case .Boundary:
			_ = emit_inst(c, URL_Regex_Inst{op = .Assert_Word})
		case .Negative_Boundary:
			_ = emit_inst(c, URL_Regex_Inst{op = .Assert_Not_Word})
		}
	case ^mregex.Quantifier:
		compile_quantifier(c, v)
	case ^mregex.Capturing_Group:
		if v == nil {
			c.failed = true
			return
		}
		group_num := c.next_group
		c.next_group += 1
		if group_num == 1 {
			_ = emit_inst(c, URL_Regex_Inst{op = .Save, slot = 2})
			compile_disjunction(c, v.body)
			_ = emit_inst(c, URL_Regex_Inst{op = .Save, slot = 3})
		} else {
			compile_disjunction(c, v.body)
		}
	case ^mregex.Ignore_Group:
		if v == nil {
			c.failed = true
			return
		}
		prev_ic := c.ignore_case
		prev_da := c.dot_all
		if v.has_modifiers {
			if .Ignore_Case in v.modifiers.enabling {
				c.ignore_case = true
			} else if .Ignore_Case in v.modifiers.disabling {
				c.ignore_case = false
			}
			if .Dot_All in v.modifiers.enabling {
				c.dot_all = true
			} else if .Dot_All in v.modifiers.disabling {
				c.dot_all = false
			}
		}
		compile_disjunction(c, v.body)
		c.ignore_case = prev_ic
		c.dot_all = prev_da
	case ^mregex.Look_Around_Assertion, ^mregex.Unicode_Property_Escape, ^mregex.Indexed_Reference, ^mregex.Named_Reference:
		c.failed = true
	}
}

@(private = "file")
compile_alternative :: proc(c: ^URL_Regex_Compiler, alt: mregex.Alternative) {
	for term in alt.body {
		compile_term(c, term)
		if c.failed {
			return
		}
	}
}

@(private = "file")
compile_disjunction :: proc(c: ^URL_Regex_Compiler, d: mregex.Disjunction) {
	if c.failed || len(d.body) == 0 {
		return
	}
	if len(d.body) == 1 {
		compile_alternative(c, d.body[0])
		return
	}

	end_jmps, jerr := make([dynamic]int, 0, len(d.body) - 1, c.allocator)
	if jerr != .None {
		c.failed = true
		return
	}
	defer delete(end_jmps)

	for i in 0 ..< len(d.body) - 1 {
		split_pc := emit_inst(c, URL_Regex_Inst{op = .Split})
		if c.failed {
			return
		}
		c.insts[split_pc].x = len(c.insts)
		compile_alternative(c, d.body[i])
		jmp_pc := emit_inst(c, URL_Regex_Inst{op = .Jump})
		if c.failed {
			return
		}
		if _, aerr := append(&end_jmps, jmp_pc); aerr != .None {
			c.failed = true
			return
		}
		c.insts[split_pc].y = len(c.insts)
	}

	compile_alternative(c, d.body[len(d.body) - 1])
	if c.failed {
		return
	}
	end_pc := len(c.insts)
	for jmp_pc in end_jmps {
		c.insts[jmp_pc].x = end_pc
	}
}

@(private, require_results)
url_regex_compile :: proc(pattern: string, allocator: mem.Allocator) -> (URL_Regex, bool) {
	if len(pattern) == 0 {
		return {}, false
	}

	ast_arena: arena.Arena
	if aerr := arena.init(&ast_arena, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 256 * mem.Kilobyte,
		commit_size  = 64 * mem.Kilobyte,
	}); aerr != nil {
		return {}, false
	}
	defer arena.destroy(&ast_arena)

	parsed := mregex.parse_pattern(&ast_arena, pattern, {.Unicode})
	if parsed.has_errors || parsed.pattern == nil {
		return {}, false
	}

	insts, ierr := make([dynamic]URL_Regex_Inst, 0, 64, allocator)
	if ierr != .None {
		return {}, false
	}
	classes, cerr := make([dynamic]URL_Regex_Class, 0, 8, allocator)
	if cerr != .None {
		delete(insts)
		return {}, false
	}

	comp := URL_Regex_Compiler{
		insts      = insts,
		classes    = classes,
		allocator  = allocator,
		next_group = 1,
	}

	// Non-greedy unanchored search prefix `.*?` (pc 0..2), then Save(0), pattern, Save(1), Match.
	_ = emit_inst(&comp, URL_Regex_Inst{op = .Split, x = 3, y = 1})
	_ = emit_inst(&comp, URL_Regex_Inst{op = .Any_Rune})
	_ = emit_inst(&comp, URL_Regex_Inst{op = .Jump, x = 0})
	_ = emit_inst(&comp, URL_Regex_Inst{op = .Save, slot = 0})
	compile_disjunction(&comp, parsed.pattern.body)
	_ = emit_inst(&comp, URL_Regex_Inst{op = .Save, slot = 1})
	_ = emit_inst(&comp, URL_Regex_Inst{op = .Match})

	if comp.failed {
		for cls in comp.classes {
			delete(cls.ranges, allocator)
			delete(cls.escapes, allocator)
		}
		delete(comp.classes)
		delete(comp.insts)
		return {}, false
	}

	return URL_Regex{
		insts     = comp.insts[:],
		classes   = comp.classes[:],
		allocator = allocator,
	}, true
}

@(private)
url_regex_destroy :: proc(re: ^URL_Regex) {
	if re == nil || re.allocator.procedure == nil {
		return
	}
	for cls in re.classes {
		delete(cls.ranges, re.allocator)
		delete(cls.escapes, re.allocator)
	}
	delete(re.classes, re.allocator)
	delete(re.insts, re.allocator)
	re^ = {}
}

@(private = "file", require_results)
ascii_fold_lower :: #force_inline proc "contextless" (r: rune) -> rune {
	if r >= 'A' && r <= 'Z' {
		return r + 32
	}
	return r
}

@(private = "file", require_results)
is_regex_word_rune :: #force_inline proc "contextless" (r: rune) -> bool {
	return (r >= '0' && r <= '9') || (r >= 'A' && r <= 'Z') || (r >= 'a' && r <= 'z') || r == '_'
}

@(private = "file", require_results)
is_regex_space_rune :: #force_inline proc "contextless" (r: rune) -> bool {
	switch r {
	case ' ', '\t', '\n', '\r', '\v', '\f', 0x00A0, 0xFEFF:
		return true
	}
	return false
}

@(private = "file", require_results)
match_class_escape :: proc "contextless" (kind: mregex.Class_Escape_Kind, r: rune) -> bool {
	switch kind {
	case .D:
		return r >= '0' && r <= '9'
	case .Negative_D:
		return !(r >= '0' && r <= '9')
	case .S:
		return is_regex_space_rune(r)
	case .Negative_S:
		return !is_regex_space_rune(r)
	case .W:
		return is_regex_word_rune(r)
	case .Negative_W:
		return !is_regex_word_rune(r)
	}
	return false
}

@(private = "file", require_results)
ascii_toggle_case :: #force_inline proc "contextless" (r: rune) -> (rune, bool) {
	if r >= 'A' && r <= 'Z' {
		return r + 32, true
	}
	if r >= 'a' && r <= 'z' {
		return r - 32, true
	}
	return r, false
}

@(private = "file", require_results)
match_char_class :: proc "contextless" (cls: URL_Regex_Class, r: rune) -> bool {
	matched := false
	alt_r, has_alt := ascii_toggle_case(r)
	for rg in cls.ranges {
		if r >= rg.lo && r <= rg.hi {
			matched = true
			break
		}
		if cls.ignore_case && has_alt && alt_r >= rg.lo && alt_r <= rg.hi {
			matched = true
			break
		}
	}
	if !matched {
		for esc in cls.escapes {
			if match_class_escape(esc, r) {
				matched = true
				break
			}
		}
	}
	return !matched if cls.negative else matched
}

@(private = "file")
Pike_Thread :: struct {
	pc:    int,
	saved: [4]int, // [0..1] = full match (group 0), [2..3] = capture group 1
}

// Iterative epsilon-closure using an explicit bounded work stack (`len(work) == len(re.insts) + 1`),
// preserving leftmost-first Split priority without risking worker-thread stack overflow.
@(private = "file")
pike_add_thread :: proc(
	re: ^URL_Regex,
	list: []Pike_Thread,
	list_len: ^int,
	work: []Pike_Thread,
	visited: []u32,
	gen: u32,
	start_pc: int,
	start_saved: [4]int,
	byte_pos: int,
	text_len: int,
	prev_is_word: bool,
	cur_is_word: bool,
) {
	if len(work) == 0 {
		return
	}
	work_len := 1
	work[0] = Pike_Thread{pc = start_pc, saved = start_saved}

	for work_len > 0 {
		work_len -= 1
		th := work[work_len]
		pc := th.pc
		if pc < 0 || pc >= len(re.insts) {
			continue
		}
		if visited[pc] == gen {
			continue
		}
		visited[pc] = gen

		inst := re.insts[pc]
		#partial switch inst.op {
		case .Jump:
			if work_len < len(work) {
				work[work_len] = Pike_Thread{pc = inst.x, saved = th.saved}
				work_len += 1
			}
		case .Split:
			// Push lower-priority `y` first so higher-priority `x` is popped first.
			if work_len < len(work) {
				work[work_len] = Pike_Thread{pc = inst.y, saved = th.saved}
				work_len += 1
			}
			if work_len < len(work) {
				work[work_len] = Pike_Thread{pc = inst.x, saved = th.saved}
				work_len += 1
			}
		case .Save:
			ns := th.saved
			if int(inst.slot) < len(ns) {
				ns[inst.slot] = byte_pos
			}
			if work_len < len(work) {
				work[work_len] = Pike_Thread{pc = pc + 1, saved = ns}
				work_len += 1
			}
		case .Assert_Start:
			if byte_pos == 0 && work_len < len(work) {
				work[work_len] = Pike_Thread{pc = pc + 1, saved = th.saved}
				work_len += 1
			}
		case .Assert_End:
			if byte_pos == text_len && work_len < len(work) {
				work[work_len] = Pike_Thread{pc = pc + 1, saved = th.saved}
				work_len += 1
			}
		case .Assert_Word:
			if prev_is_word != cur_is_word && work_len < len(work) {
				work[work_len] = Pike_Thread{pc = pc + 1, saved = th.saved}
				work_len += 1
			}
		case .Assert_Not_Word:
			if prev_is_word == cur_is_word && work_len < len(work) {
				work[work_len] = Pike_Thread{pc = pc + 1, saved = th.saved}
				work_len += 1
			}
		case:
			if list_len^ < len(list) {
				list[list_len^] = th
				list_len^ += 1
			}
		}
	}
}

@(private)
Pike_Scratch :: struct {
	curr:      []Pike_Thread,
	next:      []Pike_Thread,
	work:      []Pike_Thread,
	visited:   []u32,
	gen:       u32,
	allocator: mem.Allocator,
}

@(private, require_results)
pike_scratch_init :: proc(re: ^URL_Regex, allocator: mem.Allocator) -> (Pike_Scratch, bool) {
	n := len(re.insts)
	if n == 0 {
		return {}, false
	}
	curr, e1 := make([]Pike_Thread, n, allocator)
	if e1 != .None {
		return {}, false
	}
	next, e2 := make([]Pike_Thread, n, allocator)
	if e2 != .None {
		delete(curr, allocator)
		return {}, false
	}
	work, e3 := make([]Pike_Thread, n + 1, allocator)
	if e3 != .None {
		delete(next, allocator)
		delete(curr, allocator)
		return {}, false
	}
	visited, e4 := make([]u32, n, allocator)
	if e4 != .None {
		delete(work, allocator)
		delete(next, allocator)
		delete(curr, allocator)
		return {}, false
	}
	return Pike_Scratch{
		curr      = curr,
		next      = next,
		work      = work,
		visited   = visited,
		gen       = 0,
		allocator = allocator,
	}, true
}

@(private)
pike_scratch_destroy :: proc(sc: ^Pike_Scratch) {
	if sc == nil || sc.allocator.procedure == nil {
		return
	}
	delete(sc.curr, sc.allocator)
	delete(sc.next, sc.allocator)
	delete(sc.work, sc.allocator)
	delete(sc.visited, sc.allocator)
	sc^ = {}
}

@(private = "file")
pike_next_gen :: proc(sc: ^Pike_Scratch) -> u32 {
	sc.gen += 1
	if sc.gen == 0 {
		mem.zero_slice(sc.visited)
		sc.gen = 1
	}
	return sc.gen
}

// Match `re` against a single line `text` starting at byte offset `start_offset`.
// Preserves full-line anchor (`^`) and word-boundary (`\b`) context at `start_offset`.
// Returns capture group 1 slice if group 1 matched, otherwise the full match slice (group 0),
// along with the full match byte range `[match_start, match_end)`.
// Returned slice borrows from `text` (zero allocations).
@(private, require_results)
url_regex_match_line_from :: proc(
	re: ^URL_Regex,
	sc: ^Pike_Scratch,
	text: string,
	start_offset: int,
) -> (matched_slice: string, match_start: int, match_end: int, ok: bool) {
	if re == nil || sc == nil || len(re.insts) == 0 || start_offset < 0 || start_offset > len(text) {
		return "", 0, 0, false
	}

	prev_is_word := false
	if start_offset > 0 {
		prev_r, _ := utf8.decode_last_rune_in_string(text[:start_offset])
		prev_is_word = is_regex_word_rune(prev_r)
	}
	first_is_word := false
	if start_offset < len(text) {
		first_r, _ := utf8.decode_rune_in_string(text[start_offset:])
		first_is_word = is_regex_word_rune(first_r)
	}

	curr_len := 0
	init_saved := [4]int{-1, -1, -1, -1}
	pike_add_thread(
		re,
		sc.curr,
		&curr_len,
		sc.work,
		sc.visited,
		pike_next_gen(sc),
		0,
		init_saved,
		start_offset,
		len(text),
		prev_is_word,
		first_is_word,
	)

	best_saved := [4]int{-1, -1, -1, -1}
	matched := false

	pos := start_offset
	for {
		at_end := pos >= len(text)
		cur_r: rune = 0
		step := 0
		next_pos := pos
		cur_is_word := false
		next_is_word := false
		if !at_end {
			cur_r, step = utf8.decode_rune_in_string(text[pos:])
			if step <= 0 {
				step = 1
			}
			next_pos = pos + step
			cur_is_word = is_regex_word_rune(cur_r)
			if next_pos < len(text) {
				nr, _ := utf8.decode_rune_in_string(text[next_pos:])
				next_is_word = is_regex_word_rune(nr)
			}
		}

		next_len := 0
		next_gen := pike_next_gen(sc)

		for i in 0 ..< curr_len {
			th := sc.curr[i]
			inst := re.insts[th.pc]
			advance := false
			#partial switch inst.op {
			case .Match:
				best_saved = th.saved
				matched = true
				// Stop lower-priority threads; higher-priority threads already in `sc.next` continue.
				break
			case .Any_Rune:
				advance = !at_end
			case .Rune:
				if !at_end {
					if inst.ignore_case {
						advance = ascii_fold_lower(cur_r) == ascii_fold_lower(inst.r)
					} else {
						advance = cur_r == inst.r
					}
				}
			case .Dot:
				if !at_end {
					advance = inst.dot_all || (cur_r != '\n' && cur_r != '\r')
				}
			case .Class_Escape:
				if !at_end {
					advance = match_class_escape(inst.esc, cur_r)
				}
			case .Char_Class:
				if !at_end {
					advance = match_char_class(re.classes[inst.x], cur_r)
				}
			}

			if inst.op == .Match {
				break
			}
			if advance {
				pike_add_thread(
					re,
					sc.next,
					&next_len,
					sc.work,
					sc.visited,
					next_gen,
					th.pc + 1,
					th.saved,
					next_pos,
					len(text),
					cur_is_word,
					next_is_word,
				)
			}
		}

		if at_end || next_len == 0 {
			break
		}
		sc.curr, sc.next = sc.next, sc.curr
		curr_len = next_len
		pos = next_pos
	}

	if !matched {
		return "", 0, 0, false
	}
	full_start := best_saved[0]
	full_end := best_saved[1]
	if full_start < 0 || full_end < full_start || full_end > len(text) {
		return "", 0, 0, false
	}
	// Prefer capture group 1 when captured; otherwise use full match (group 0).
	if best_saved[2] >= 0 && best_saved[3] >= best_saved[2] && best_saved[3] <= len(text) {
		return text[best_saved[2]:best_saved[3]], full_start, full_end, true
	}
	return text[full_start:full_end], full_start, full_end, true
}

// Match `re` against a single line `text`.
// Returns capture group 1 slice if group 1 matched, otherwise the full match slice (group 0).
// Returned slice borrows from `text` (zero allocations).
@(private, require_results)
url_regex_match_line :: proc(
	re: ^URL_Regex,
	sc: ^Pike_Scratch,
	text: string,
) -> (matched_slice: string, ok: bool) {
	slice, _, _, matched := url_regex_match_line_from(re, sc, text, 0)
	return slice, matched
}
