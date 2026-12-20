package mimir_md

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"

// =============================================================================
// Test Helpers
// =============================================================================

@(private = "file")
make_test_arena :: proc(t: ^testing.T) -> arena.Arena {
	a: arena.Arena
	err := arena.init(&a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	})
	testing.expect_value(t, err, nil)
	return a
}

@(private = "file")
make_test_bag :: proc(t: ^testing.T, a: ^arena.Arena) -> diag.Diag_Bag {
	bag: diag.Diag_Bag
	err := diag.bag_init(&bag, {}, arena.allocator(a))
	testing.expect_value(t, err, mem.Allocator_Error.None)
	return bag
}

// =============================================================================
// 1. AST Headers, Unions, Diag Code Bucket & Table Invariants
// =============================================================================

@(test)
test_ast_headers_and_diag_codes :: proc(t: ^testing.T) {
	// Verify diagnostic code bucket boundaries.
	testing.expect_value(t, is_md_diag_code(diag.Diag_Code(7499)), false)
	testing.expect_value(t, is_md_diag_code(MD_DIAG_CODE_MIN), true)
	testing.expect_value(t, is_md_diag_code(DIAG_M_MD_DEPTH_LIMIT), true)
	testing.expect_value(t, is_md_diag_code(MD_DIAG_CODE_MAX), true)
	testing.expect_value(t, is_md_diag_code(diag.Diag_Code(7650)), false)
	testing.expect_value(t, is_md_diag_code(diag.Diag_Code(7700)), false)

	// Nil & typed-nil safety on O(1) Raw_Ptr_Union accessors.
	var_b: Block_Node = nil
	testing.expect_value(t, block_header(var_b), (^Node_Header)(nil))
	testing.expect_value(t, block_span(var_b), sp.SPAN_NONE)
	testing.expect_value(t, block_id(var_b), NODE_ID_NONE)
	testing.expect_value(t, block_kind(var_b), Node_Kind.Invalid)

	typed_nil_p: ^Paragraph = nil
	var_b = typed_nil_p
	testing.expect_value(t, block_header(var_b), (^Node_Header)(nil))
	testing.expect_value(t, block_kind(var_b), Node_Kind.Invalid)
	testing.expect_value(t, _block_header_safe(var_b), (^Node_Header)(nil))

	var_i: Inline_Node = nil
	testing.expect_value(t, inline_header(var_i), (^Node_Header)(nil))
	testing.expect_value(t, inline_span(var_i), sp.SPAN_NONE)
	testing.expect_value(t, inline_id(var_i), NODE_ID_NONE)
	testing.expect_value(t, inline_kind(var_i), Node_Kind.Invalid)

	typed_nil_t: ^Text = nil
	var_i = typed_nil_t
	testing.expect_value(t, inline_header(var_i), (^Node_Header)(nil))
	testing.expect_value(t, inline_kind(var_i), Node_Kind.Invalid)
	testing.expect_value(t, _inline_header_safe(var_i), (^Node_Header)(nil))

	// Differential check against safe switch on live parsed nodes.
	a := make_test_arena(t)
	defer arena.destroy(&a)
	res := parse_string(&a, "# Hello *world* `code` [link](https://example.com)\n\n> quote\n\n- item\n\n---\n")
	testing.expect_value(t, res.oom_hit, false)
	testing.expect(t, res.doc != nil)
	testing.expect(t, len(res.doc.blocks) >= 4)

	for bn in res.doc.blocks {
		testing.expect_value(t, block_header(bn), _block_header_safe(bn))
		testing.expect(t, block_kind(bn) != .Invalid)
		testing.expect(t, sp.is_valid(block_span(bn)))
		if h, ok := bn.(^Heading); ok {
			for inl in h.inlines {
				testing.expect_value(t, inline_header(inl), _inline_header_safe(inl))
				testing.expect(t, inline_kind(inl) != .Invalid)
			}
		}
	}
}

@(test)
test_tables_entities_punct_refmap :: proc(t: ^testing.T) {
	// HTML5 entities.
	v, ok := lookup_html_entity("amp")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, v, "&")

	v, ok = lookup_html_entity("copy")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, v, "\u00A9")

	v, ok = lookup_html_entity("NotEqualTilde")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, v, "\u2242\u0338")

	_, ok = lookup_html_entity("NotARealEntityName")
	testing.expect_value(t, ok, false)

	// Unicode punctuation (P & S).
	testing.expect_value(t, is_unicode_punctuation('!'), true)
	testing.expect_value(t, is_unicode_punctuation('~'), true)
	testing.expect_value(t, is_unicode_punctuation('$'), true)
	testing.expect_value(t, is_unicode_punctuation('a'), false)
	testing.expect_value(t, is_unicode_punctuation('\u00A1'), true)
	testing.expect_value(t, is_unicode_punctuation('\u2014'), true) // em dash

	// Link label normalization with Unicode full case fold (ß & ẞ -> ss).
	a := make_test_arena(t)
	defer arena.destroy(&a)

	n1, ok1, oom1 := normalize_link_label(&a, "  Foo\t\n  Bar  ")
	testing.expect_value(t, oom1, false)
	testing.expect_value(t, ok1, true)
	testing.expect_value(t, n1, "foo bar")

	n2, ok2, oom2 := normalize_link_label(&a, "ẞ")
	testing.expect_value(t, oom2, false)
	testing.expect_value(t, ok2, true)
	testing.expect_value(t, n2, "ss")

	n3, ok3, oom3 := normalize_link_label(&a, "ß")
	testing.expect_value(t, oom3, false)
	testing.expect_value(t, ok3, true)
	testing.expect_value(t, n3, "ss")
}

// =============================================================================
// 2. parse_section Host-Coordinate Offsets, BOM & NUL Handling
// =============================================================================

@(test)
test_parse_section_host_offsets :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	bag := make_test_bag(t, &a)

	prefix := "<!-- host header padding 0123456789 -->\n"
	section := "# Title\n\n```ts meta=1\nconst x = 1;\n```\n"
	suffix := "\n<!-- footer -->\n"
	host_src, _ := strings.concatenate({prefix, section, suffix}, arena.allocator(&a))

	host_sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "doc.svelte", host_src, {})
	testing.expect_value(t, sf_err, nil)

	sec_start := u32(len(prefix))
	sec_end := sec_start + u32(len(section))
	res := parse_section(&a, &host_sf, sp.from_bounds(sec_start, sec_end), &bag)
	testing.expect_value(t, res.oom_hit, false)
	testing.expect_value(t, res.has_errors, false)
	testing.expect(t, res.doc != nil)
	testing.expect_value(t, res.doc.span, sp.from_bounds(sec_start, sec_end))
	testing.expect_value(t, len(res.doc.blocks), 2)

	// Heading span in host coordinates.
	h, h_ok := res.doc.blocks[0].(^Heading)
	testing.expect_value(t, h_ok, true)
	testing.expect_value(t, h.level, u8(1))
	h_slice, h_sl_ok := source.slice(&host_sf, h.content_span)
	testing.expect_value(t, h_sl_ok, true)
	testing.expect_value(t, h_slice, "Title")

	// Code_Block lossless spans & body_contiguous in host coordinates.
	cb, cb_ok := res.doc.blocks[1].(^Code_Block)
	testing.expect_value(t, cb_ok, true)
	testing.expect_value(t, cb.fenced, true)
	testing.expect_value(t, cb.lang, "ts")
	testing.expect_value(t, cb.body, "const x = 1;\n")
	testing.expect_value(t, cb.body_contiguous, true)

	info_sl, info_ok := source.slice(&host_sf, cb.info_span)
	testing.expect_value(t, info_ok, true)
	testing.expect_value(t, info_sl, "ts meta=1")

	meta_sl, meta_ok := source.slice(&host_sf, cb.meta_span)
	testing.expect_value(t, meta_ok, true)
	testing.expect_value(t, meta_sl, "meta=1")

	body_sl, body_ok := source.slice(&host_sf, cb.body_span)
	testing.expect_value(t, body_ok, true)
	testing.expect_value(t, body_sl, "const x = 1;\n")
}

@(test)
test_code_block_contiguous_vs_noncontiguous :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	// Contiguous: top-level, 0-indent fence, LF endings, no NUL.
	src1 := "```odin\nmain :: proc() {}\n```\n"
	res1 := parse_string(&a, src1)
	cb1 := res1.doc.blocks[0].(^Code_Block)
	testing.expect_value(t, cb1.body_contiguous, true)
	testing.expect_value(t, cb1.body, "main :: proc() {}\n")
	testing.expect_value(t, src1[cb1.body_span.start:cb1.body_span.end], "main :: proc() {}\n")

	// Non-contiguous: inside blockquote (every line has '> ' prefix stripped).
	src2 := "> ```odin\n> a := 1\n> b := 2\n> ```\n"
	res2 := parse_string(&a, src2)
	bq := res2.doc.blocks[0].(^Block_Quote)
	cb2 := bq.blocks[0].(^Code_Block)
	testing.expect_value(t, cb2.body_contiguous, false)
	testing.expect_value(t, cb2.body, "a := 1\nb := 2\n")

	// Non-contiguous: indented fence strips leading spaces.
	src3 := "  ```js\n  let x = 1;\n  ```\n"
	res3 := parse_string(&a, src3)
	cb3 := res3.doc.blocks[0].(^Code_Block)
	testing.expect_value(t, cb3.body_contiguous, false)
	testing.expect_value(t, cb3.body, "let x = 1;\n")
}

@(test)
test_bom_and_nul_replacement :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	// UTF-8 BOM at offset 0 is skipped cleanly while preserving host offsets.
	src_bom := "\xEF\xBB\xBF# Heading\n"
	res := parse_string(&a, src_bom)
	testing.expect_value(t, len(res.doc.blocks), 1)
	h := res.doc.blocks[0].(^Heading)
	testing.expect_value(t, h.span.start, u32(3))
	html, err := render_html(res.doc, arena.allocator(&a))
	testing.expect_value(t, err, mem.Allocator_Error.None)
	testing.expect_value(t, html, "<h1>Heading</h1>\n")

	// NUL byte replaced with U+FFFD per CommonMark §2.3.
	res_nul := parse_string(&a, "a\x00b\n")
	html_nul, err2 := render_html(res_nul.doc, arena.allocator(&a))
	testing.expect_value(t, err2, mem.Allocator_Error.None)
	testing.expect_value(t, html_nul, "<p>a\uFFFDb</p>\n")
}

// =============================================================================
// 3. Zero Implicit Allocations (runtime.panic_allocator) & Tiny Arena OOM Guard
// =============================================================================

@(test)
test_zero_implicit_allocations :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	bag := make_test_bag(t, &a)

	// Scope context.allocator to panic_allocator() to prove zero implicit heap usage!
	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	sample :=
		"# Heading *em* **strong** `code`\n\n" +
		"> Quote with [ref][r1] and ![img](a.png \"t\")\n\n" +
		"1. First\n2. Second\n\n" +
		"```js\nconsole.log(1 < 2 && 3 > 2);\n```\n\n" +
		"[r1]: https://example.com \"Title\"\n"

	res := parse_string(&a, sample, &bag)
	testing.expect_value(t, res.oom_hit, false)
	testing.expect_value(t, res.has_errors, false)
	testing.expect(t, res.doc != nil)

	html, err := render_html(res.doc, arena.allocator(&a))
	testing.expect_value(t, err, mem.Allocator_Error.None)
	testing.expect(t, len(html) > 0)
}

@(test)
test_oom_guard_tiny_fixed_arena :: proc(t: ^testing.T) {
	// Allocate a tiny 1-page static arena that will exhaust mid-parse.
	small: arena.Arena
	init_err := arena.init(&small, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 4096,
		commit_size  = 4096,
	})
	testing.expect_value(t, init_err, nil)
	defer arena.destroy(&small)

	// Separate arena for diagnostic bag so the OOM diagnostic itself can be recorded.
	diag_a := make_test_arena(t)
	defer arena.destroy(&diag_a)
	bag := make_test_bag(t, &diag_a)

	// Build a document larger than 4 KiB of AST nodes.
	sb, _ := strings.builder_make_len_cap(0, 8192, arena.allocator(&diag_a))
	for _ in 0 ..< 250 {
		strings.write_string(&sb, "- *item* **bold** `code` [link](https://example.com)\n")
	}

	res := parse_string(&small, strings.to_string(sb), &bag)
	testing.expect_value(t, res.oom_hit, true)
	testing.expect_value(t, res.has_errors, true)
	testing.expect(t, len(bag.items) > 0)
	testing.expect_value(t, bag.items[0].code, diag.DIAG_X_ENGINE_OOM)
}

// =============================================================================
// 4. Pathological DoS Inputs (Linear Time Verification)
// =============================================================================

@(test)
test_pathological_dos_inputs :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	run_case :: proc(t: ^testing.T, a: ^arena.Arena, label: string, input: string, opts: Parse_Options = {}) {
		arena.reset(a)
		bag := make_test_bag(t, a)
		start := time.tick_now()
		res := parse_string(a, input, &bag, opts)
		elapsed := time.tick_since(start)
		testing.expectf(t, res.doc != nil && !res.oom_hit, "[%s] parse failed or OOM", label)
		testing.expectf(t, elapsed < 250 * time.Millisecond, "[%s] too slow: %v", label, elapsed)
	}

	// Build pathological inputs in a separate buffer arena.
	buf_a := make_test_arena(t)
	defer arena.destroy(&buf_a)
	ba := arena.allocator(&buf_a)

	// 1. 10,000 unmatched '*' delimiters (`*a *a *a ...`).
	{
		sb, _ := strings.builder_make_len_cap(0, 32000, ba)
		for _ in 0 ..< 10000 {
			strings.write_string(&sb, "*a ")
		}
		run_case(t, &a, "unmatched_stars", strings.to_string(sb))
	}

	// 2. 10,000 unmatched '_' delimiters (`_a _a _a ...`).
	{
		sb, _ := strings.builder_make_len_cap(0, 32000, ba)
		for _ in 0 ..< 10000 {
			strings.write_string(&sb, "_a ")
		}
		run_case(t, &a, "unmatched_underscores", strings.to_string(sb))
	}

	// 3. 10,000 unmatched '[' brackets.
	{
		sb, _ := strings.builder_make_len_cap(0, 22000, ba)
		for _ in 0 ..< 10000 {
			strings.write_string(&sb, "[a")
		}
		run_case(t, &a, "unmatched_brackets", strings.to_string(sb))
	}

	// 4. 10,000 unmatched backticks (`a ``a ```a ...).
	{
		sb, _ := strings.builder_make_len_cap(0, 40000, ba)
		for i in 0 ..< 5000 {
			for _ in 0 ..< (i % 5) + 1 {
				strings.write_byte(&sb, '`')
			}
			strings.write_string(&sb, "a ")
		}
		run_case(t, &a, "unmatched_backticks", strings.to_string(sb))
	}

	// 5. 10,000 unclosed HTML comments & open tags (`<!--`, `<a `).
	{
		sb, _ := strings.builder_make_len_cap(0, 60000, ba)
		for _ in 0 ..< 10000 {
			strings.write_string(&sb, "<!-- ")
		}
		run_case(t, &a, "unclosed_html_comments", strings.to_string(sb))

		sb2, _ := strings.builder_make_len_cap(0, 40000, ba)
		for _ in 0 ..< 10000 {
			strings.write_string(&sb2, "<a ")
		}
		run_case(t, &a, "unclosed_html_tags", strings.to_string(sb2))
	}

	// 6. 500-deep nested blockquotes (triggers depth guard, zero stack overflow).
	{
		sb, _ := strings.builder_make_len_cap(0, 1200, ba)
		for _ in 0 ..< 500 {
			strings.write_string(&sb, "> ")
		}
		strings.write_string(&sb, "deep\n")
		arena.reset(&a)
		bag := make_test_bag(t, &a)
		res := parse_string(&a, strings.to_string(sb), &bag)
		testing.expect(t, res.doc != nil && !res.oom_hit)
		has_depth_diag := false
		for d in bag.items {
			if d.code == DIAG_M_MD_DEPTH_LIMIT {
				has_depth_diag = true
				break
			}
		}
		testing.expect_value(t, has_depth_diag, true)
	}

	// 7. Quadratic reference expansion guard.
	{
		sb, _ := strings.builder_make_len_cap(0, 16000, ba)
		strings.write_string(&sb, "[x]: ")
		for _ in 0 ..< 1000 {
			strings.write_byte(&sb, 'a')
		}
		strings.write_string(&sb, "\n\n")
		for _ in 0 ..< 100 {
			strings.write_string(&sb, "[x]")
		}
		arena.reset(&a)
		bag := make_test_bag(t, &a)
		res := parse_string(&a, strings.to_string(sb), &bag, Parse_Options{
			max_ref_expansion_bytes = 4096,
		})
		testing.expect(t, res.doc != nil && !res.oom_hit)
		has_ref_diag := false
		for d in bag.items {
			if d.code == DIAG_M_MD_REF_EXPANSION_LIMIT {
				has_ref_diag = true
				break
			}
		}
		testing.expect_value(t, has_ref_diag, true)
	}

	// 8. Nested parentheses in link destination capped at max_link_paren_depth = 32.
	{
		sb, _ := strings.builder_make_len_cap(0, 256, ba)
		strings.write_string(&sb, "[a](")
		for _ in 0 ..< 50 {
			strings.write_byte(&sb, '(')
		}
		strings.write_byte(&sb, 'x')
		for _ in 0 ..< 50 {
			strings.write_byte(&sb, ')')
		}
		strings.write_byte(&sb, ')')
		run_case(t, &a, "deep_link_parens", strings.to_string(sb))
	}
}

@(test)
test_strict_diagnostics :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	bag := make_test_bag(t, &a)

	src :=
		"[a]: /first\n" +
		"[A]: /second\n\n" +
		"```odin\n" +
		"unclosed := true\n"

	res := parse_string(&a, src, &bag, Parse_Options{strict_diagnostics = true})
	testing.expect(t, res.doc != nil)
	testing.expect_value(t, res.oom_hit, false)

	has_dup := false
	has_unclosed := false
	for d in bag.items {
		if d.code == DIAG_M_MD_DUPLICATE_LINK_REF {
			has_dup = true
		}
		if d.code == DIAG_M_MD_UNCLOSED_FENCE {
			has_unclosed = true
		}
	}
	testing.expect_value(t, has_dup, true)
	testing.expect_value(t, has_unclosed, true)

	// Verify first definition wins.
	html, err := render_html(res.doc, arena.allocator(&a))
	testing.expect_value(t, err, mem.Allocator_Error.None)
	testing.expect(t, strings.contains(html, "unclosed := true"))
}

// =============================================================================
// 5. Red-Team Audit Hardening Regression Tests
// =============================================================================

@(test)
test_redteam_dangling_openers_bottom_dos :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	buf_a := make_test_arena(t)
	defer arena.destroy(&buf_a)
	ba := arena.allocator(&buf_a)

	// M unmatched `*a ` followed by M `*a b_ a* `:
	// Previously triggered O(M^2) DoS when `openers_bottom` held a raw pointer to an unlinked entry.
	M :: 1000
	sb, _ := strings.builder_make_len_cap(0, M * 16, ba)
	for _ in 0 ..< M {
		strings.write_string(&sb, "*a ")
	}
	for _ in 0 ..< M {
		strings.write_string(&sb, "*a b_ a* ")
	}
	input := strings.to_string(sb)

	start := time.tick_now()
	res := parse_string(&a, input)
	elapsed := time.tick_since(start)

	testing.expect(t, res.doc != nil && !res.oom_hit)
	limit := 50 * time.Millisecond when (.Address in ODIN_SANITIZER_FLAGS) else 5 * time.Millisecond
	testing.expectf(t, elapsed < limit, "dangling openers_bottom regression: took %v (limit %v)", elapsed, limit)

	// Verify all M matched emphasis spans actually parsed as Emphasis nodes.
	em_count := 0
	pnode, p_ok := res.doc.blocks[0].(^Paragraph)
	testing.expect_value(t, p_ok, true)
	for inl in pnode.inlines {
		if _, is_em := inl.(^Emphasis); is_em {
			em_count += 1
		}
	}
	testing.expect_value(t, em_count, M)
}

@(test)
test_redteam_bracket_deactivation_dos :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	buf_a := make_test_arena(t)
	defer arena.destroy(&buf_a)
	ba := arena.allocator(&buf_a)

	M :: 2000
	limit := 50 * time.Millisecond when (.Address in ODIN_SANITIZER_FLAGS) else 5 * time.Millisecond

	// Case 1: M unmatched `[` + M `[a](u)` (link deactivation stops at first already-inactive bracket).
	{
		sb, _ := strings.builder_make_len_cap(0, M * 8, ba)
		for _ in 0 ..< M {
			strings.write_byte(&sb, '[')
		}
		for _ in 0 ..< M {
			strings.write_string(&sb, "[a](u)")
		}
		input := strings.to_string(sb)

		arena.reset(&a)
		start := time.tick_now()
		res := parse_string(&a, input)
		elapsed := time.tick_since(start)

		testing.expect(t, res.doc != nil && !res.oom_hit)
		testing.expectf(t, elapsed < limit, "bracket deactivation DoS regression: took %v (limit %v)", elapsed, limit)

		links, lerr := find_links(res.doc, arena.allocator(&a))
		testing.expect_value(t, lerr, mem.Allocator_Error.None)
		testing.expect_value(t, len(links), M)
	}

	// Case 2: M unmatched `![` + M `[a](u)` (zero active link brackets skips scanning image brackets).
	{
		sb, _ := strings.builder_make_len_cap(0, M * 9, ba)
		for _ in 0 ..< M {
			strings.write_string(&sb, "![")
		}
		for _ in 0 ..< M {
			strings.write_string(&sb, "[a](u)")
		}
		input := strings.to_string(sb)

		arena.reset(&a)
		start := time.tick_now()
		res := parse_string(&a, input)
		elapsed := time.tick_since(start)

		testing.expect(t, res.doc != nil && !res.oom_hit)
		testing.expectf(t, elapsed < limit, "image-bracket scan DoS regression: took %v (limit %v)", elapsed, limit)

		links, lerr := find_links(res.doc, arena.allocator(&a))
		testing.expect_value(t, lerr, mem.Allocator_Error.None)
		testing.expect_value(t, len(links), M)
	}
}

@(test)
test_redteam_deep_nesting_and_max_depth_clamp :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	buf_a := make_test_arena(t)
	defer arena.destroy(&buf_a)
	ba := arena.allocator(&buf_a)

	// 1. 2,000 levels of nested emphasis `*a *a ... a* a*` -> parse + render_html + walk cleanly (zero SIGSEGV).
	{
		DEPTH :: 2000
		sb, _ := strings.builder_make_len_cap(0, DEPTH * 8, ba)
		for _ in 0 ..< DEPTH {
			strings.write_string(&sb, "*a ")
		}
		strings.write_byte(&sb, 'x')
		for _ in 0 ..< DEPTH {
			strings.write_string(&sb, " a*")
		}

		arena.reset(&a)
		bag := make_test_bag(t, &a)
		res := parse_string(&a, strings.to_string(sb), &bag, MD_OPTIONS_GFM)
		testing.expect(t, res.doc != nil && !res.oom_hit)

		html, herr := render_html(res.doc, arena.allocator(&a))
		testing.expect_value(t, herr, mem.Allocator_Error.None)
		testing.expect(t, strings.contains(html, "<em>"))

		plain, perr := extract_plain_text(res.doc, arena.allocator(&a))
		testing.expect_value(t, perr, mem.Allocator_Error.None)
		testing.expect(t, len(plain) > 0)
	}

	// 2. 2,000 levels of nested images `![![...](x)](x)` -> parse + render_html (render_alt_text) cleanly.
	{
		DEPTH :: 2000
		sb, _ := strings.builder_make_len_cap(0, DEPTH * 7, ba)
		for _ in 0 ..< DEPTH {
			strings.write_string(&sb, "![")
		}
		strings.write_string(&sb, "alt")
		for _ in 0 ..< DEPTH {
			strings.write_string(&sb, "](x)")
		}

		arena.reset(&a)
		bag := make_test_bag(t, &a)
		res := parse_string(&a, strings.to_string(sb), &bag, MD_OPTIONS_GFM)
		testing.expect(t, res.doc != nil && !res.oom_hit)

		html, herr := render_html(res.doc, arena.allocator(&a))
		testing.expect_value(t, herr, mem.Allocator_Error.None)
		testing.expect(t, strings.contains(html, "<img src=\"x\""))
	}

	// 3. Caller passes opts.max_depth = 100_000 -> clamped safely to MAX_HARD_DEPTH without stack overflow.
	{
		DEPTH :: 2000
		sb, _ := strings.builder_make_len_cap(0, DEPTH * 2 + 8, ba)
		for _ in 0 ..< DEPTH {
			strings.write_string(&sb, "> ")
		}
		strings.write_string(&sb, "deep\n")

		arena.reset(&a)
		bag := make_test_bag(t, &a)
		res := parse_string(&a, strings.to_string(sb), &bag, Parse_Options{max_depth = 100_000})
		testing.expect(t, res.doc != nil && !res.oom_hit)

		has_depth_diag := false
		for d in bag.items {
			if d.code == DIAG_M_MD_DEPTH_LIMIT {
				has_depth_diag = true
				break
			}
		}
		testing.expect_value(t, has_depth_diag, true)

		html, herr := render_html(res.doc, arena.allocator(&a))
		testing.expect_value(t, herr, mem.Allocator_Error.None)
		testing.expect(t, strings.contains(html, "<blockquote>"))

		v := Visitor{max_depth = 100_000}
		walk_document(res.doc, &v)
	}
}

@(test)
test_redteam_html_guard_and_lazy_containers :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	// 1. Unclosed quoted attribute in `<a b="<c>` MUST NOT suppress valid inline HTML `<c>`.
	{
		res := parse_string(&a, "<a b=\"<c>\n")
		testing.expect(t, res.doc != nil && !res.oom_hit)
		html, err := render_html(res.doc, arena.allocator(&a))
		testing.expect_value(t, err, mem.Allocator_Error.None)
		testing.expect_value(t, html, "<p>&lt;a b=&quot;<c></p>\n")
	}

	// Single-quote variant `<a b='<c>` and mixed `<a b="<c d='x'>`.
	{
		res1 := parse_string(&a, "<a b='<c>\n")
		html1, err1 := render_html(res1.doc, arena.allocator(&a))
		testing.expect_value(t, err1, mem.Allocator_Error.None)
		testing.expect_value(t, html1, "<p>&lt;a b='<c></p>\n")

		res2 := parse_string(&a, "<a b=\"<c d='x'>\n")
		html2, err2 := render_html(res2.doc, arena.allocator(&a))
		testing.expect_value(t, err2, mem.Allocator_Error.None)
		testing.expect_value(t, html2, "<p>&lt;a b=&quot;<c d='x'></p>\n")
	}

	// 2. Stale `maybe_lazy` cleared on container opening: `foo\n>     code` -> indented code inside blockquote.
	{
		res := parse_string(&a, "foo\n>     code\n")
		testing.expect(t, res.doc != nil && !res.oom_hit)
		html, err := render_html(res.doc, arena.allocator(&a))
		testing.expect_value(t, err, mem.Allocator_Error.None)
		testing.expect_value(t, html, "<p>foo</p>\n<blockquote>\n<pre><code>code\n</code></pre>\n</blockquote>\n")
	}

	// Type-7 HTML block inside container interrupting paragraph: `foo\n> <span>`.
	{
		res := parse_string(&a, "foo\n> <span>\n")
		testing.expect(t, res.doc != nil && !res.oom_hit)
		html, err := render_html(res.doc, arena.allocator(&a))
		testing.expect_value(t, err, mem.Allocator_Error.None)
		testing.expect_value(t, html, "<p>foo</p>\n<blockquote>\n<span>\n</blockquote>\n")
	}

	// List item container interrupting paragraph: `foo\n-     code` and `foo\n1.     code`.
	{
		res_ul := parse_string(&a, "foo\n-     code\n")
		html_ul, err_ul := render_html(res_ul.doc, arena.allocator(&a))
		testing.expect_value(t, err_ul, mem.Allocator_Error.None)
		testing.expect_value(t, html_ul, "<p>foo</p>\n<ul>\n<li>\n<pre><code>code\n</code></pre>\n</li>\n</ul>\n")

		res_ol := parse_string(&a, "foo\n1.     code\n")
		html_ol, err_ol := render_html(res_ol.doc, arena.allocator(&a))
		testing.expect_value(t, err_ol, mem.Allocator_Error.None)
		testing.expect_value(t, html_ol, "<p>foo</p>\n<ol>\n<li>\n<pre><code>code\n</code></pre>\n</li>\n</ol>\n")
	}
}

@(test)
test_redteam_contiguous_code_bounds_and_entities :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	// 1. Fenced code block immediately following a paragraph MUST retain body_contiguous == true.
	{
		src := "paragraph line\n```odin\nx := 1\n```\n"
		res := parse_string(&a, src)
		testing.expect(t, res.doc != nil && !res.oom_hit)
		testing.expect_value(t, len(res.doc.blocks), 2)
		cb, ok := res.doc.blocks[1].(^Code_Block)
		testing.expect_value(t, ok, true)
		testing.expect_value(t, cb.body_contiguous, true)
		testing.expect_value(t, cb.body, "x := 1\n")
		testing.expect_value(t, src[cb.body_span.start:cb.body_span.end], "x := 1\n")
	}

	// 2. Checked u32 span bounds at parse() entry: base_offset + len(src) > max(u32) - 1 rejected cleanly.
	{
		bag := make_test_bag(t, &a)
		bad_sf := source.Source_File{
			text = "hello world",
			path = "overflow.md",
			desc = source.Source_Descriptor{base_offset = max(u32) - 5},
			id   = sp.SOURCE_ID_FIRST,
		}
		res := parse(&a, &bad_sf, &bag)
		testing.expect_value(t, res.doc, (^Document)(nil))
		testing.expect_value(t, res.has_errors, true)
		testing.expect_value(t, res.oom_hit, false)
		testing.expect(t, len(bag.items) > 0)
		testing.expect_value(t, bag.items[0].code, DIAG_M_MD_FILE_TOO_LARGE)
	}

	// 3. Negative rune does not wrap around in is_unicode_whitespace.
	testing.expect_value(t, is_unicode_whitespace(rune(-1)), false)
	testing.expect_value(t, is_unicode_whitespace(rune(-224)), false) // -224 & 0xFF == 0x20 (' ')

	// 4. Expanding HTML5 entities (`&nGt;` 5 -> 6 UTF-8 bytes) in unescape_and_resolve_entities.
	{
		unesc, oom := unescape_and_resolve_entities(&a, "&nGt;&nGt;&nGt;&nGt;")
		testing.expect_value(t, oom, false)
		testing.expect_value(t, unesc, "\u226B\u20D2\u226B\u20D2\u226B\u20D2\u226B\u20D2")
	}

	// 5. decode_entity_at propagates OOM explicitly on exhausted arena instead of silently returning !ok.
	{
		tiny: arena.Arena
		init_err := arena.init(&tiny, arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = 4096,
			commit_size  = 4096,
		})
		testing.expect_value(t, init_err, nil)
		defer arena.destroy(&tiny)

		// Exhaust the static page completely so even a 1-byte allocation fails.
		for {
			_, aerr := arena.alloc_slice(&tiny, u8, 64)
			if aerr != nil {
				break
			}
		}
		for {
			_, aerr := arena.alloc_slice(&tiny, u8, 1)
			if aerr != nil {
				break
			}
		}
		_, _, ok, oom := decode_entity_at(&tiny, "&#65;", 0)
		testing.expect_value(t, ok, false)
		testing.expect_value(t, oom, true)
	}
}
