package css_parser

import "base:runtime"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

// =============================================================================
// 1. Deterministic Seeded PRNG Fuzzer (1,200 Mutated CSS Inputs)
// =============================================================================

@(private = "file")
_fuzz_xorshift64 :: proc "contextless" (state: ^u64) -> u64 {
	x := state^
	x ~= x << 13
	x ~= x >> 7
	x ~= x << 17
	state^ = x
	return x
}

@(private = "file")
_Fuzz_Span_State :: struct {
	t:           ^testing.T,
	iter:        int,
	min_off:     u32,
	max_off:     u32,
	node_count:  u32,
	violations:  u32,
}

@(private = "file")
_fuzz_enter_node :: proc(ctx: ^css_ast.Walk_Ctx, node: css_ast.Css_Node) -> css_ast.Walk_Control {
	st := (^_Fuzz_Span_State)(ctx.user_data)
	kind := css_ast.node_kind(node)
	id := css_ast.node_id(node)
	s := css_ast.node_span(node)

	if kind == .Invalid || u32(id) >= st.node_count || !sp.is_valid(s) || s.start < st.min_off || s.end > st.max_off {
		st.violations += 1
		if st.violations <= 3 {
			testing.expectf(
				st.t,
				false,
				"[fuzz#%d] invalid node %v (id=%d/%d) span=[%d,%d) bounds=[%d,%d]",
				st.iter,
				kind,
				id,
				st.node_count,
				s.start,
				s.end,
				st.min_off,
				st.max_off,
			)
		}
	}
	return .Continue
}

@(private = "file")
_fuzz_visit_value :: proc(ctx: ^css_ast.Walk_Ctx, cv: ^css_ast.Component_Value) -> css_ast.Walk_Control {
	st := (^_Fuzz_Span_State)(ctx.user_data)
	s := cv.span
	if !sp.is_valid(s) || s.start < st.min_off || s.end > st.max_off {
		st.violations += 1
		if st.violations <= 3 {
			testing.expectf(
				st.t,
				false,
				"[fuzz#%d] invalid Component_Value (%v) span=[%d,%d) bounds=[%d,%d]",
				st.iter,
				cv.kind,
				s.start,
				s.end,
				st.min_off,
				st.max_off,
			)
		}
	}
	return .Continue
}

@(test)
test_fuzz_css_parser_1200_cases :: proc(t: ^testing.T) {
	valid_seeds := [?]string{
		`.card { color: if(style(--x > 1em): 1rem; media(width < 40rem): 0.5rem; else: 0); > .b:has(+ .c) { margin: 4px; } padding: 8px; }`,
		`svg|a#main.hero[data-x="y" i]:nth-child(2n+1 of .item)::column::scroll-marker:target-current { width: attr(ns|data-w type(<length> | <percentage>), 10px); }`,
		`@function --neg(--v <length>: 1px) returns <length> { @media (width > 40rem) { result: calc(var(--v) * -2); } result: calc(var(--v) * -1); }`,
		`@container sidebar scroll-state(stuck: top) and anchored(fallback: flip-block) { .bar { top: anchor(bottom); } }`,
		`@supports at-rule(@starting-style) and named-feature(foo) and selector(::scroll-button(*)) { @scope (.a) to (.b) { color: alpha(from var(--c) / 25%); } }`,
		`@keyframes k { entry 0% { opacity: 0; } scroll 50% { opacity: .5; } exit 100% { opacity: 1; } }`,
		`color: red; font-family: &quot;Inter&quot;; background: oklch(from var(--bg) calc(l + .1) c h / 50%); margin: calc-size(auto, size + 10px) !important`,
		`.car::scroll-button(*), ::view-transition-group(*.card), :heading(1, 2), ::picker(select) { clip-path: shape(from 0% 0%, line to 100% 100%, close); }`,
	}

	fragments := [?]string{
		"{", "}", "(", ")", "[", "]", ":", "::", ";", ",", "!", "@", "#", ".", "*", "&", "|", "||",
		">", ">>>", "+", "~", "=", "<", "<=", ">=", "/", "\\", "/*", "*/", "//", "<!--", "-->",
		`"`, "'", `&quot;`, `&#34;`, `&apos;`, `</style>`,
		"if(", "attr(", "calc(", "var(", "url(", "url(http://a", "type(", "style(", "media(", "supports(",
		"scroll-state(", "anchored(", "at-rule(", "named-feature(", "selector(", "shape(", "random(",
		"alpha(", "oklch(", "calc-size(", "--custom", "--fn(", "returns", "else:", "!important",
		":has(", ":is(", ":where(", ":not(", ":nth-child(", ":heading(", ":global(", ":deep(",
		"::scroll-button(*)", "::view-transition-group(*.c)", "::column::scroll-marker:target-current",
		"@media", "@container", "@supports", "@scope", "@function", "@keyframes", "@layer", "@property",
		"@import", "@charset", "@namespace", "@page", "@starting-style", "@tailwind", "@apply", "@theme",
		"2n+1 of .x", "10px", "-0.5e+2rem", "100%", "#fff", "#12345678",
		`c\6f lor`, `"\n"`, `"\ffffff"`, `\` + "\n", "\x00", "\xff\xfe", "\xc3\x28", "\r\n", "\t",
	}

	a: arena.Arena
	a_err := arena.init(&a, arena.Arena_Options{mode = .Growing_VM})
	testing.expect_value(t, a_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	buf := make([dynamic]u8, 0, 2048, context.allocator)
	defer delete(buf)

	wctx: css_ast.Walk_Ctx
	css_ast.walk_ctx_init(&wctx, context.allocator)
	defer css_ast.walk_ctx_destroy(&wctx)

	ancestors := make([dynamic]css_ast.Css_Node, 0, 32, context.allocator)
	defer delete(ancestors)

	rng: u64 = 0xC55F_0221_2026_BEEF
	TOTAL_CASES :: 1200

	for iter in 0 ..< TOTAL_CASES {
		clear(&buf)
		strategy := _fuzz_xorshift64(&rng) % 8
		switch strategy {
		case 0:
			// Token soup (8..32 random CSS fragments).
			n := int(8 + (_fuzz_xorshift64(&rng) % 25))
			for _ in 0 ..< n {
				frag := fragments[_fuzz_xorshift64(&rng) % u64(len(fragments))]
				_, _ = append(&buf, ..transmute([]u8)frag)
				if (_fuzz_xorshift64(&rng) & 1) == 0 {
					_, _ = append(&buf, ' ')
				}
			}
		case 1:
			// Deeply nested `{`, `(`, `[` blocks/rules.
			depth := int(24 + (_fuzz_xorshift64(&rng) % 96))
			mode := _fuzz_xorshift64(&rng) % 4
			switch mode {
			case 0:
				for _ in 0 ..< depth {
					_, _ = append(&buf, ..transmute([]u8)string(".a{"))
				}
				_, _ = append(&buf, ..transmute([]u8)string("color:red;"))
				close_n := int(_fuzz_xorshift64(&rng) % u64(depth + 1))
				for _ in 0 ..< close_n {
					_, _ = append(&buf, '}')
				}
			case 1:
				_, _ = append(&buf, ..transmute([]u8)string(".a{x:"))
				for _ in 0 ..< depth {
					_, _ = append(&buf, '(')
				}
				_, _ = append(&buf, '1')
				close_n := int(_fuzz_xorshift64(&rng) % u64(depth + 1))
				for _ in 0 ..< close_n {
					_, _ = append(&buf, ')')
				}
				_, _ = append(&buf, '}')
			case 2:
				_, _ = append(&buf, ..transmute([]u8)string(".a{x:"))
				for _ in 0 ..< depth {
					_, _ = append(&buf, '[')
				}
				_, _ = append(&buf, 'a')
				close_n := int(_fuzz_xorshift64(&rng) % u64(depth + 1))
				for _ in 0 ..< close_n {
					_, _ = append(&buf, ']')
				}
				_, _ = append(&buf, '}')
			case 3:
				for _ in 0 ..< depth {
					_, _ = append(&buf, '{')
				}
				close_n := int(_fuzz_xorshift64(&rng) % u64(depth + 1))
				for _ in 0 ..< close_n {
					_, _ = append(&buf, '}')
				}
			}
		case 2:
			// Nested `if(if(...))` & tight `a:if(...)` / `a:hover{}` disambiguation stress.
			depth := int(4 + (_fuzz_xorshift64(&rng) % 24))
			_, _ = append(&buf, ..transmute([]u8)string(".x{color:"))
			for _ in 0 ..< depth {
				_, _ = append(&buf, ..transmute([]u8)string("if(style(--a:1):"))
			}
			_, _ = append(&buf, ..transmute([]u8)string("red"))
			close_n := int(_fuzz_xorshift64(&rng) % u64(depth + 1))
			for _ in 0 ..< close_n {
				if (_fuzz_xorshift64(&rng) & 1) == 0 {
					_, _ = append(&buf, ..transmute([]u8)string(";else:blue)"))
				} else {
					_, _ = append(&buf, ')')
				}
			}
			if (_fuzz_xorshift64(&rng) & 1) == 0 {
				_, _ = append(&buf, ..transmute([]u8)string(";}"))
			}
		case 3:
			// Malformed selectors & chained pseudos.
			n := int(4 + (_fuzz_xorshift64(&rng) % 16))
			sel_parts := [?]string{
				"a", ".b", "#c", "*", "&", "::", ":", ">>>", "||", ">", "+", "~", ",", "[", "]",
				":has(", ":is(", ":where(", ":nth-child(2n+-1 of ", "::scroll-button(*", "123", "@x", "|",
			}
			for _ in 0 ..< n {
				p := sel_parts[_fuzz_xorshift64(&rng) % u64(len(sel_parts))]
				_, _ = append(&buf, ..transmute([]u8)p)
			}
			if (_fuzz_xorshift64(&rng) & 1) == 0 {
				_, _ = append(&buf, ..transmute([]u8)string("{color:red}"))
			}
		case 4:
			// Broken escapes, strings, urls, comments, and HTML quote entities.
			broken := [?]string{
				`.a { content: "unclosed`,
				`.a { content: "bad\`,
				`.a { content: 'bad\110000`,
				`.a { background: url(http://x "broken`,
				`.a { background: url(\`,
				`.a { /* unclosed comment`,
				`// line comment without newline`,
				`c\`,
				`--x: &quot;unclosed`,
				`font-family: &#x110000;`,
				`a { x: url(  unquoted bad space ); }`,
				`a { x: \0\d800\ffffff; }`,
			}
			s := broken[_fuzz_xorshift64(&rng) % u64(len(broken))]
			_, _ = append(&buf, ..transmute([]u8)s)
			if (_fuzz_xorshift64(&rng) & 1) == 0 {
				frag := fragments[_fuzz_xorshift64(&rng) % u64(len(fragments))]
				_, _ = append(&buf, ..transmute([]u8)frag)
			}
		case 5:
			// Random truncation of valid modern 2023-2026 CSS seed.
			s := valid_seeds[_fuzz_xorshift64(&rng) % u64(len(valid_seeds))]
			cut := int(_fuzz_xorshift64(&rng) % u64(len(s) + 1))
			_, _ = append(&buf, ..transmute([]u8)s[:cut])
		case 6:
			// Splice or corrupt bytes inside two combined valid seeds.
			s1 := valid_seeds[_fuzz_xorshift64(&rng) % u64(len(valid_seeds))]
			s2 := valid_seeds[_fuzz_xorshift64(&rng) % u64(len(valid_seeds))]
			_, _ = append(&buf, ..transmute([]u8)s1)
			_, _ = append(&buf, '\n')
			_, _ = append(&buf, ..transmute([]u8)s2)
			muts := int(1 + (_fuzz_xorshift64(&rng) % 10))
			for _ in 0 ..< muts {
				if len(buf) > 0 {
					idx := int(_fuzz_xorshift64(&rng) % u64(len(buf)))
					buf[idx] = u8(_fuzz_xorshift64(&rng) & 0xFF)
				}
			}
		case 7:
			// Mixed inline `style="..."` and `.Styled_Snippet` mutations.
			s := valid_seeds[_fuzz_xorshift64(&rng) % u64(len(valid_seeds))]
			p1 := int(_fuzz_xorshift64(&rng) % u64(len(s) + 1))
			p2 := int(_fuzz_xorshift64(&rng) % u64(len(s) + 1))
			if p1 > p2 {
				p1, p2 = p2, p1
			}
			frag := fragments[_fuzz_xorshift64(&rng) % u64(len(fragments))]
			_, _ = append(&buf, ..transmute([]u8)s[:p1])
			_, _ = append(&buf, ..transmute([]u8)frag)
			_, _ = append(&buf, ..transmute([]u8)s[p2:])
		}

		src := string(buf[:])
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "fuzz.css", src, {})
		if sf_err != nil {
			continue
		}

		// Rotate across all 4 embedding modes, dialect combinations, retain_tokens, and attach_comments.
		emb := css_syntax.Css_Embedding_Kind(iter % 4)
		dialects: css_syntax.Css_Dialect_Flags
		if (iter & 1) != 0 {
			dialects += {.Css_Modules, .Allow_Line_Comments}
		}
		if (iter & 2) != 0 {
			dialects += {.Vue_Scoped, .Svelte_Compat, .Tailwind_V4}
		}
		if emb == .Inline_Declarations {
			dialects += {.Html_Quote_Entities}
		}

		opts := Css_Parse_Options{
			source_opts = {
				embedding = emb,
				dialects  = dialects,
			},
			retain_tokens       = (iter % 5) == 0,
			attach_comments     = (iter % 7) == 0,
			host_stop_tag       = "</style>" if emb == .Embedded_Style else "",
			max_recursion_depth = 64,
			max_recoveries      = 24,
		}

		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		res := parse(&a, &sf, &bag, opts)
		context.allocator = prev_alloc

		testing.expectf(t, !res.oom_hit, "[fuzz#%d] unexpected OOM on Growing_VM arena", iter)
		testing.expectf(t, a.temp_count == 0, "[fuzz#%d] leaked arena temp scope: %d", iter, a.temp_count)
		testing.expectf(t, res.sheet != nil, "[fuzz#%d] sheet must not be nil", iter)
		if res.sheet == nil {
			continue
		}

		max_off := u32(len(src))
		st := _Fuzz_Span_State{
			t          = t,
			iter       = iter,
			min_off    = 0,
			max_off    = max_off,
			node_count = res.sheet.node_count,
		}
		wctx.user_data = &st
		visitor := css_ast.Visitor{
			enter_node            = _fuzz_enter_node,
			visit_component_value = _fuzz_visit_value,
		}
		css_ast.walk_stylesheet(res.sheet, &visitor, &wctx)

		// Verify node_at_offset never crashes at 0, len/2, len-1, len.
		mid := max_off / 2
		last := max_off - 1 if max_off > 0 else 0
		for off in ([4]u32{0, mid, last, max_off}) {
			_, _ = css_ast.node_at_offset(res.sheet, off, .Inclusive_End)
			_, _ = css_ast.node_at_offset(res.sheet, off, .Exclusive_End)
		}
		_, _ = css_ast.node_at_offset(res.sheet, mid, .Inclusive_End, &ancestors)

		// Also fuzz convenience string helpers on every 10th input.
		if (iter % 10) == 0 {
			arena.reset(&a)
			_ = diag.bag_init(&bag, {}, arena.allocator(&a))
			context.allocator = runtime.panic_allocator()
			_ = parse_selector_list_string(&a, src, &bag, opts)
			context.allocator = prev_alloc
			testing.expectf(t, a.temp_count == 0, "[fuzz#%d] selector helper leaked temp", iter)

			arena.reset(&a)
			_ = diag.bag_init(&bag, {}, arena.allocator(&a))
			context.allocator = runtime.panic_allocator()
			_ = parse_declaration_list_string(&a, src, &bag, opts)
			context.allocator = prev_alloc
			testing.expectf(t, a.temp_count == 0, "[fuzz#%d] decl helper leaked temp", iter)
		}
	}
}

// =============================================================================
// 2. Tight Static_VM Arena OOM Fuzz (4 KiB, 8 KiB, 16 KiB, 32 KiB)
// =============================================================================

@(test)
test_fuzz_oom_tight_arenas :: proc(t: ^testing.T) {
	// Build a large realistic stylesheet (~60 KiB) covering nesting, at-rules, if(), attr(), comments.
	sb: strings.Builder
	strings.builder_init(&sb, 0, 65536, context.allocator)
	defer strings.builder_destroy(&sb)

	for i in 0 ..< 220 {
		strings.write_string(&sb, "/* block ")
		strings.write_int(&sb, i)
		strings.write_string(&sb, " */\n@media (width >= 40rem) {\n  .card-")
		strings.write_int(&sb, i)
		strings.write_string(&sb, ":has(> img) {\n    color: if(style(--dark: 1): #fff; else: #111);\n")
		strings.write_string(&sb, "    width: attr(data-w type(<length> | <percentage>), 10px);\n")
		strings.write_string(&sb, "    > .title { font-weight: 700; margin: calc(1rem + 4px); }\n")
		strings.write_string(&sb, "    padding: 8px 16px;\n  }\n}\n")
	}
	large_css := strings.to_string(sb)
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "large-oom.css", large_css, {})
	testing.expect(t, sf_err == nil)

	arena_sizes := [4]uint{
		4 * 1024,
		8 * 1024,
		16 * 1024,
		32 * 1024,
	}

	opt_variants := [2]Css_Parse_Options{
		{},
		{retain_tokens = true, attach_comments = true},
	}

	wctx: css_ast.Walk_Ctx
	css_ast.walk_ctx_init(&wctx, context.allocator)
	defer css_ast.walk_ctx_destroy(&wctx)

	for sz in arena_sizes {
		for opts, v_idx in opt_variants {
			a: arena.Arena
			a_err := arena.init(&a, arena.Arena_Options{
				mode         = .Static_VM,
				reserve_size = sz,
				commit_size  = sz,
			})
			testing.expectf(t, a_err == nil, "Static_VM(%d) init failed: %v", sz, a_err)
			if a_err != nil {
				continue
			}
			defer arena.destroy(&a)

			bag: diag.Diag_Bag
			_ = diag.bag_init(&bag, {}, context.allocator)
			defer diag.bag_destroy(&bag)

			prev_alloc := context.allocator
			context.allocator = runtime.panic_allocator()
			res := parse(&a, &sf, &bag, opts)
			context.allocator = prev_alloc

			testing.expectf(t, res.oom_hit, "Static_VM(%d, variant=%d) must hit OOM", sz, v_idx)
			testing.expectf(t, res.has_errors, "Static_VM(%d, variant=%d) must set has_errors", sz, v_idx)
			testing.expectf(t, res.has_fatal_error, "Static_VM(%d, variant=%d) must set has_fatal_error", sz, v_idx)

			oom_diag_count := 0
			for d in bag.items {
				if d.code == diag.DIAG_X_ENGINE_OOM {
					oom_diag_count += 1
					testing.expectf(t, .Fatal in d.flags, "Static_VM(%d) OOM diag must have .Fatal flag", sz)
				}
			}
			testing.expectf(t, oom_diag_count == 1, "Static_VM(%d, variant=%d) expected 1 DIAG_X_ENGINE_OOM, got %d", sz, v_idx, oom_diag_count)

			// Walking the OOM-returned sheet (if non-nil) and calling node_at_offset must remain completely safe.
			if res.sheet != nil {
				noop_v := css_ast.Visitor{}
				css_ast.walk_stylesheet(res.sheet, &noop_v, &wctx)
				_, _ = css_ast.node_at_offset(res.sheet, 0)
				_, _ = css_ast.node_at_offset(res.sheet, u32(len(large_css)) / 2)
			}
		}
	}
}
