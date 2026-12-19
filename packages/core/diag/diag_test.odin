package diag

import "base:runtime"
import "core:encoding/json"
import "core:io"
import "core:strings"
import "core:testing"
import "mimir:source"
import "mimir:span"

@(private = "file")
make_test_source :: proc(
	t: ^testing.T,
	id: span.Source_Id,
	path, text: string,
	desc: source.Source_Descriptor,
	build_index := true,
) -> source.Source_File {
	sf, err := source.from_string(id, path, text, desc)
	testing.expect(t, err == nil, "from_string should succeed")
	if build_index {
		idx_err := source.line_index_ensure(&sf, context.allocator)
		testing.expect_value(t, idx_err, runtime.Allocator_Error.None)
	}
	return sf
}

@(private = "file")
format_code_str :: proc(code: Diag_Code) -> string {
	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	_ = code_write(strings.to_writer(&b), code)
	return strings.to_string(b)
}

@(test)
test_struct_layouts :: proc(t: ^testing.T) {
	testing.expect_value(t, size_of(Diag_Code), 2)
	testing.expect_value(t, align_of(Diag_Code), 2)
	testing.expect_value(t, size_of(Diag_Flags), 1)
	testing.expect_value(t, size_of(Diag_Label), 32)
	testing.expect_value(t, align_of(Diag_Label), 8)
	testing.expect_value(t, size_of(Fix_Edit), 24)
	testing.expect_value(t, align_of(Fix_Edit), 8)
	testing.expect_value(t, size_of(Fix_Payload), 24)
	testing.expect_value(t, align_of(Fix_Payload), 8)
	testing.expect_value(t, size_of(Diagnostic), 120)
	testing.expect_value(t, align_of(Diagnostic), 8)
}

@(test)
test_diag_code_prefixes_and_formatting :: proc(t: ^testing.T) {
	Case :: struct {
		code:   Diag_Code,
		prefix: u8,
		text:   string,
	}

	cases := [?]Case{
		{DIAG_NONE, 0, ""},
		{DIAG_L_UNEXPECTED_CHAR, 'L', "L0001"},
		{DIAG_L_UNTERMINATED_STRING, 'L', "L0104"},
		{DIAG_L_INVALID_NUMERIC_SEP, 'L', "L0201"},
		{DIAG_P_UNEXPECTED_TOKEN, 'P', "P1001"},
		{DIAG_P_EXPECTED_TOKEN, 'P', "P1002"},
		{DIAG_P_MERGE_CONFLICT, 'P', "P1801"},
		{DIAG_S_REDECLARATION, 'S', "S2001"},
		{DIAG_T_ABSTRACT_IN_CONCRETE, 'T', "T3602"},
		{DIAG_R_INVALID_FLAGS, 'R', "R4001"},
		{Diag_Code(5001), 'H', "H5001"},
		{Diag_Code(6002), 'F', "F6002"},
		{Diag_Code(7003), 'M', "M7003"},
		{Diag_Code(8004), 'C', "C8004"},
		{DIAG_CUSTOM, 'X', "X9000"},
		{DIAG_X_ENGINE_OOM, 'X', "X9001"},
		{Diag_Code(9012), 'X', "X9012"},
		{Diag_Code(65535), 'X', "X65535"},
	}

	for tc in cases {
		testing.expect_value(t, code_prefix(tc.code), tc.prefix)
		got := format_code_str(tc.code)
		defer delete(got)
		testing.expect_value(t, got, tc.text)
	}
}

@(test)
test_hybrid_fix_payload_and_zero_alloc_inline :: proc(t: ^testing.T) {
	// Prove inline/multi fix helpers never touch context.allocator.
	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	d := Diagnostic{
		span = span.from_bounds(10, 15),
		code = DIAG_P_EXPECTED_TOKEN,
	}

	testing.expect_value(t, diag_fix_count(&d), 0)
	testing.expect(t, diag_fix_edits(&d) == nil, "no edits initially")
	_, has_fix := diag_fix_safety(&d)
	testing.expect(t, !has_fix, "no fix safety initially")

	// Single inline fix.
	e1 := Fix_Edit{replacement = ";", span = span.empty_at(10)}
	diag_set_fix(&d, e1, .Safe)
	testing.expect(t, .Fix_Inline in d.flags, "Fix_Inline must be set")
	testing.expect(t, .Fix_Multi not_in d.flags, "Fix_Multi must be clear")
	testing.expect_value(t, diag_fix_count(&d), 1)
	edits := diag_fix_edits(&d)
	testing.expect_value(t, len(edits), 1)
	testing.expect_value(t, edits[0], e1)
	safety, ok := diag_fix_safety(&d)
	testing.expect(t, ok, "safety should be present")
	testing.expect_value(t, safety, Fix_Safety.Safe)

	// Multi-edit slice (>= 2) sets .Fix_Multi and clears .Fix_Inline.
	multi_buf := [2]Fix_Edit{
		{replacement = "(", span = span.empty_at(20)},
		{replacement = ")", span = span.empty_at(26)},
	}
	diag_set_fixes(&d, multi_buf[:], .Suggestion)
	testing.expect(t, .Fix_Multi in d.flags, "Fix_Multi must be set")
	testing.expect(t, .Fix_Inline not_in d.flags, "Fix_Inline must be clear")
	testing.expect_value(t, diag_fix_count(&d), 2)
	edits = diag_fix_edits(&d)
	testing.expect_value(t, len(edits), 2)
	testing.expect_value(t, edits[0], multi_buf[0])
	testing.expect_value(t, edits[1], multi_buf[1])
	safety, ok = diag_fix_safety(&d)
	testing.expect(t, ok, "safety should be present")
	testing.expect_value(t, safety, Fix_Safety.Suggestion)

	// 1-edit slice auto-promotes to .Fix_Inline (0 alloc, clears .Fix_Multi).
	single_slice := [1]Fix_Edit{{replacement = "let", span = span.from_bounds(0, 3)}}
	diag_set_fixes(&d, single_slice[:], .Dangerous)
	testing.expect(t, .Fix_Inline in d.flags, "1-edit must promote to Fix_Inline")
	testing.expect(t, .Fix_Multi not_in d.flags, "Fix_Multi must be cleared on promotion")
	testing.expect_value(t, diag_fix_count(&d), 1)
	edits = diag_fix_edits(&d)
	testing.expect_value(t, len(edits), 1)
	testing.expect_value(t, edits[0], single_slice[0])
	safety, ok = diag_fix_safety(&d)
	testing.expect(t, ok, "safety should be present")
	testing.expect_value(t, safety, Fix_Safety.Dangerous)

	// 0-edit slice clears fix completely.
	diag_set_fixes(&d, nil, .Safe)
	testing.expect_value(t, diag_fix_count(&d), 0)
	testing.expect(t, diag_fix_edits(&d) == nil, "cleared edits must be nil")
	_, ok = diag_fix_safety(&d)
	testing.expect(t, !ok, "cleared fix has no safety")

	// Explicit diag_clear_fix after inline fix.
	diag_set_fix(&d, e1, .Safe)
	diag_clear_fix(&d)
	testing.expect_value(t, diag_fix_count(&d), 0)
	testing.expect(t, (d.flags & {.Fix_Inline, .Fix_Multi, .Fix_Safe, .Fix_Suggestion, .Fix_Dangerous}) == {}, "all fix flags must be cleared")
}

@(test)
test_bag_cap_unlimited_rewind_and_flags :: proc(t: ^testing.T) {
	// Default cap is DEFAULT_MAX_DIAGNOSTICS.
	default_bag: Diag_Bag
	err := bag_init(&default_bag, {}, context.allocator)
	testing.expect_value(t, err, runtime.Allocator_Error.None)
	defer bag_destroy(&default_bag)
	testing.expect_value(t, default_bag.max_diagnostics, DEFAULT_MAX_DIAGNOSTICS)
	testing.expect(t, !default_bag.unlimited, "default bag should not be unlimited")

	// Bounded cap = 3.
	b: Diag_Bag
	err = bag_init(&b, {max_diagnostics = 3, initial_cap = 4}, context.allocator)
	testing.expect_value(t, err, runtime.Allocator_Error.None)
	defer bag_destroy(&b)

	// Safe nil push.
	bag_push(nil, Diagnostic{severity = .Error, code = DIAG_P_UNEXPECTED_TOKEN})

	bag_push(&b, Diagnostic{span = span.from_bounds(0, 1), code = DIAG_P_UNEXPECTED_TOKEN, severity = .Error, tag = "e1"})
	bag_push(&b, Diagnostic{span = span.from_bounds(2, 3), code = DIAG_CUSTOM, severity = .Warning, tag = "w1"})
	cp := len(b.items)
	testing.expect_value(t, cp, 2)
	testing.expect_value(t, b.error_count, u32(1))
	testing.expect_value(t, b.warning_count, u32(1))
	testing.expect(t, bag_has_errors(&b), "should report errors")
	testing.expect(t, !bag_has_fatal(&b), "no fatal yet")

	// Speculative parse pushes fatal error and hits cap.
	bag_push(&b, Diagnostic{span = span.from_bounds(4, 5), code = DIAG_P_DEPTH_LIMIT, severity = .Error, flags = {.Fatal}, tag = "fatal"})
	bag_push(&b, Diagnostic{span = span.from_bounds(6, 7), code = DIAG_P_UNEXPECTED_TOKEN, severity = .Error, tag = "dropped"})
	testing.expect_value(t, len(b.items), 3)
	testing.expect_value(t, b.error_count, u32(2))
	testing.expect(t, b.truncated, "4th item must set truncated")
	testing.expect(t, bag_has_fatal(&b), "fatal must be detected")

	// Rewind to checkpoint restores exact counts, removes fatal, clears truncated.
	bag_rewind(&b, cp)
	testing.expect_value(t, len(b.items), 2)
	testing.expect_value(t, b.error_count, u32(1))
	testing.expect_value(t, b.warning_count, u32(1))
	testing.expect(t, !b.truncated, "rewinding below cap must clear truncated")
	testing.expect(t, !bag_has_fatal(&b), "rewound fatal must be gone")

	// Unlimited bag never truncates past default cap.
	unlim: Diag_Bag
	err = bag_init(&unlim, {unlimited = true, initial_cap = 8}, context.allocator)
	testing.expect_value(t, err, runtime.Allocator_Error.None)
	defer bag_destroy(&unlim)
	for i in 0 ..< 1100 {
		bag_push(&unlim, Diagnostic{span = span.from_bounds(u32(i), u32(i + 1)), code = DIAG_CUSTOM, severity = .Hint, tag = "h"})
	}
	testing.expect_value(t, len(unlim.items), 1100)
	testing.expect(t, !unlim.truncated, "unlimited bag must not truncate")
	testing.expect(t, !bag_has_errors(&unlim), "hints are not errors")
}

@(test)
test_bag_sort_dedup_and_merge_cloned_zero_leaks :: proc(t: ^testing.T) {
	global_bag: Diag_Bag
	err := bag_init(&global_bag, {}, context.allocator)
	testing.expect_value(t, err, runtime.Allocator_Error.None)
	defer bag_destroy(&global_bag)

	// Build a transient local bag whose strings/labels/fixes live on transient heap allocations
	// that will be freed BEFORE global_bag is inspected.
	{
		local_bag: Diag_Bag
		lerr := bag_init(&local_bag, {}, context.allocator)
		testing.expect_value(t, lerr, runtime.Allocator_Error.None)
		defer bag_destroy(&local_bag)

		tag_redecl := strings.clone("redeclaration", context.allocator)
		defer delete(tag_redecl)
		got_count := strings.clone("count", context.allocator)
		defer delete(got_count)
		lbl_text := strings.clone("prev_decl", context.allocator)
		defer delete(lbl_text)
		repl_open := strings.clone("(", context.allocator)
		defer delete(repl_open)
		repl_close := strings.clone(")", context.allocator)
		defer delete(repl_close)

		labels := make([]Diag_Label, 1, context.allocator)
		defer delete(labels)
		labels[0] = Diag_Label{
			text      = lbl_text,
			span      = span.from_bounds(10, 15),
			source_id = span.Source_Id(0),
			kind      = .Prev_Decl,
		}

		edits := make([]Fix_Edit, 2, context.allocator)
		defer delete(edits)
		edits[0] = Fix_Edit{replacement = repl_open, span = span.empty_at(50)}
		edits[1] = Fix_Edit{replacement = repl_close, span = span.empty_at(56)}

		d1 := Diagnostic{
			span      = span.from_bounds(40, 45),
			source_id = span.Source_Id(1),
			code      = DIAG_S_REDECLARATION,
			severity  = .Error,
			tag       = tag_redecl,
			found     = got_count,
			labels    = labels,
		}
		// Duplicate of d1 with Warning severity (should sort after Error and be deduped).
		d1_dup := Diagnostic{
			span      = span.from_bounds(40, 45),
			source_id = span.Source_Id(1),
			code      = DIAG_S_REDECLARATION,
			severity  = .Warning,
			tag       = tag_redecl,
			found     = got_count,
		}
		// Earlier diagnostic with multi-edit fix.
		d0 := Diagnostic{
			span      = span.from_bounds(50, 61),
			source_id = span.Source_Id(0),
			code      = Diag_Code(9012),
			severity  = .Warning,
			tag       = tag_redecl,
		}
		diag_set_fixes(&d0, edits, .Safe)

		// Inline fix diagnostic.
		repl_semi := strings.clone(";", context.allocator)
		defer delete(repl_semi)
		d_inline := Diagnostic{
			span      = span.from_bounds(5, 10),
			source_id = span.Source_Id(0),
			code      = DIAG_P_EXPECTED_TOKEN,
			severity  = .Error,
			tag       = tag_redecl,
		}
		diag_set_fix(&d_inline, Fix_Edit{replacement = repl_semi, span = span.empty_at(5)}, .Safe)

		bag_push(&local_bag, d1_dup)
		bag_push(&local_bag, d1)
		bag_push(&local_bag, d0)
		bag_push(&local_bag, d_inline)

		merr := bag_merge_cloned(&global_bag, &local_bag)
		testing.expect_value(t, merr, runtime.Allocator_Error.None)
	}

	// All local allocations above are now destroyed; global_bag owns deep clones.
	testing.expect(t, global_bag.owns_cloned_strings, "merged bag must own cloned strings")
	testing.expect_value(t, len(global_bag.items), 4)
	testing.expect_value(t, global_bag.error_count, u32(2))
	testing.expect_value(t, global_bag.warning_count, u32(2))

	bag_sort_and_dedup(&global_bag)
	testing.expect_value(t, len(global_bag.items), 3)
	testing.expect_value(t, global_bag.error_count, u32(2))
	testing.expect_value(t, global_bag.warning_count, u32(1))

	// Deterministic order: (src 0, 5..10), (src 0, 50..61), (src 1, 40..45 Error kept over Warning).
	testing.expect_value(t, global_bag.items[0].source_id, span.Source_Id(0))
	testing.expect_value(t, global_bag.items[0].span, span.from_bounds(5, 10))
	testing.expect_value(t, diag_fix_edits(&global_bag.items[0])[0].replacement, ";")

	testing.expect_value(t, global_bag.items[1].source_id, span.Source_Id(0))
	testing.expect_value(t, global_bag.items[1].span, span.from_bounds(50, 61))
	testing.expect_value(t, diag_fix_count(&global_bag.items[1]), 2)
	testing.expect_value(t, diag_fix_edits(&global_bag.items[1])[0].replacement, "(")
	testing.expect_value(t, diag_fix_edits(&global_bag.items[1])[1].replacement, ")")

	testing.expect_value(t, global_bag.items[2].source_id, span.Source_Id(1))
	testing.expect_value(t, global_bag.items[2].severity, Severity.Error)
	testing.expect_value(t, global_bag.items[2].tag, "redeclaration")
	testing.expect_value(t, global_bag.items[2].found, "count")
	testing.expect_value(t, len(global_bag.items[2].labels), 1)
	testing.expect_value(t, global_bag.items[2].labels[0].text, "prev_decl")

	// Reset must free cloned payloads cleanly while preserving capacity.
	prev_cap := cap(global_bag.items)
	bag_reset(&global_bag)
	testing.expect_value(t, len(global_bag.items), 0)
	testing.expect_value(t, cap(global_bag.items), prev_cap)
	testing.expect_value(t, global_bag.error_count, u32(0))
	testing.expect_value(t, global_bag.warning_count, u32(0))
}

@(test)
test_compact_golden_five_scenarios_and_snippet :: proc(t: ^testing.T) {
	// Scenario 1: Lexer diagnostic with inline fix + snippet.
	{
		src := "const n = 1_0__0;\n"
		sf := make_test_source(t, 0, "math.js", src, source.descriptor_js())
		defer source.destroy(&sf)

		d := Diagnostic{
			span     = span.from_bounds(10, 16),
			code     = DIAG_L_INVALID_NUMERIC_SEP,
			severity = .Error,
			tag      = "invalid_numeric_sep",
			found    = "1_0__0",
			hint     = "remove_adjacent_underscores",
		}
		diag_set_fix(&d, Fix_Edit{replacement = "1_000", span = span.from_bounds(10, 16)}, .Safe)

		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)

		ferr := format_compact(strings.to_writer(&b), &d, &sf)
		testing.expect_value(t, ferr, io.Error.None)
		testing.expect_value(
			t,
			strings.to_string(b),
			"math.js:1:11-1:17 E[L0201] invalid_numeric_sep got=\"1_0__0\" at=10..16 hint=\"remove_adjacent_underscores\" fix=10..16:\"1_000\"\n",
		)

		// Verify include_snippet = true (1 trimmed source line + ^~~~ caret line, zero boxes/ANSI).
		bs: strings.Builder
		strings.builder_init(&bs, context.allocator)
		defer strings.builder_destroy(&bs)

		src_indented := "    const n = 1_0__0;   \n"
		sf_ind := make_test_source(t, 0, "math.js", src_indented, source.descriptor_js())
		defer source.destroy(&sf_ind)
		d_ind := d
		d_ind.span = span.from_bounds(14, 20)
		diag_set_fix(&d_ind, Fix_Edit{replacement = "1_000", span = span.from_bounds(14, 20)}, .Safe)

		ferr = format_compact(strings.to_writer(&bs), &d_ind, &sf_ind, {include_snippet = true})
		testing.expect_value(t, ferr, io.Error.None)
		testing.expect_value(
			t,
			strings.to_string(bs),
			"math.js:1:15-1:21 E[L0201] invalid_numeric_sep got=\"1_0__0\" at=14..20 hint=\"remove_adjacent_underscores\" fix=14..20:\"1_000\"\n" +
			"  const n = 1_0__0;\n" +
			"            ^~~~~~\n",
		)
	}

	// Scenario 2: Parser fatal E![P1002] matching docs/ARCHITECTURE.md §7.3.
	{
		// Build 13 lines of 15 bytes + newline (13*16 = 208 bytes), then line 14: "let a = const\n".
		// Offset 214 is col 7? We want col 9 -> 8 bytes before "const": 208 + 6? Let's craft exact offsets!
		// 13 lines * 15 chars + '\n' = 13 * 16 = 208 bytes? Let's make 13 lines totaling 206 bytes:
		// 12 lines of "0123456789abcde\n" (16B * 12 = 192B) + 1 line of "0123456789abc\n" (14B) = 206B.
		// Line 14 starts at byte 206; 8 bytes "let a = " -> byte 214 is col 9, "const" is 214..219 (col 9..14).
		sb: strings.Builder
		strings.builder_init(&sb, context.allocator)
		defer strings.builder_destroy(&sb)
		for _ in 0 ..< 12 {
			strings.write_string(&sb, "0123456789abcde\n")
		}
		strings.write_string(&sb, "0123456789abc\n")
		strings.write_string(&sb, "let a = const\n")

		sf := make_test_source(t, 0, "app.ts", strings.to_string(sb), source.descriptor_ts())
		defer source.destroy(&sf)

		d := Diagnostic{
			span     = span.from_bounds(214, 219),
			code     = DIAG_P_EXPECTED_TOKEN,
			severity = .Error,
			flags    = {.Fatal},
			tag      = "expected_token",
			expected = ";",
			found    = "const",
		}
		diag_set_fix(&d, Fix_Edit{replacement = ";", span = span.empty_at(214)}, .Safe)

		out: strings.Builder
		strings.builder_init(&out, context.allocator)
		defer strings.builder_destroy(&out)
		ferr := format_compact(strings.to_writer(&out), &d, &sf)
		testing.expect_value(t, ferr, io.Error.None)
		testing.expect_value(
			t,
			strings.to_string(out),
			"app.ts:14:9-14:14 E![P1002] expected_token exp=\";\" got=\"const\" at=214..219 fix=214..214:\";\"\n",
		)
	}

	// Scenario 3: Semantic E[S2001] with rel=prev_decl@5:7-5:12(88..93) matching docs/ARCHITECTURE.md §7.3.
	{
		// Line 1..4: 4 * 20B + 2B? Let's craft exact byte offsets:
		// Line 1..4 = 82 bytes: 4 lines of 20 bytes ("0123456789012345678\n") + wait: 4*20=80, make line 4 22B -> 82B.
		// Line 5 starts at 82: "const count = 1;    \n" -> "count" at 82+6=88..93 (5:7-5:12). Line 5 len = 21B -> line 6 starts at 103.
		// Lines 6..18 = 13 lines totaling 303 bytes -> 12 * 23B + 1 * 27B = 276 + 27 = 303B -> line 19 starts at 406.
		// Line 19: "const count = 2;\n" -> "count" at 406+6=412..417 (19:7-19:12).
		sb: strings.Builder
		strings.builder_init(&sb, context.allocator)
		defer strings.builder_destroy(&sb)
		for _ in 0 ..< 3 {
			strings.write_string(&sb, "0123456789012345678\n") // 20B * 3 = 60B
		}
		strings.write_string(&sb, "012345678901234567890\n") // 22B -> 82B
		strings.write_string(&sb, "const count = 1;    \n") // 21B -> 103B (count at 88..93)
		for _ in 0 ..< 12 {
			strings.write_string(&sb, "0123456789012345678901\n") // 23B * 12 = 276B -> 379B
		}
		strings.write_string(&sb, "01234567890123456789012345\n") // 27B -> 406B
		strings.write_string(&sb, "const count = 2;\n") // count at 412..417

		sf := make_test_source(t, 0, "src/store.ts", strings.to_string(sb), source.descriptor_ts())
		defer source.destroy(&sf)

		labels := [1]Diag_Label{
			{
				span      = span.from_bounds(88, 93),
				source_id = 0,
				kind      = .Prev_Decl, // empty text resolves via label_kind_name -> "prev_decl"
			},
		}
		d := Diagnostic{
			span      = span.from_bounds(412, 417),
			source_id = 0,
			code      = DIAG_S_REDECLARATION,
			severity  = .Error,
			tag       = "redeclaration",
			found     = "count",
			labels    = labels[:],
		}

		out: strings.Builder
		strings.builder_init(&out, context.allocator)
		defer strings.builder_destroy(&out)
		ferr := format_compact(strings.to_writer(&out), &d, &sf)
		testing.expect_value(t, ferr, io.Error.None)
		testing.expect_value(
			t,
			strings.to_string(out),
			"src/store.ts:19:7-19:12 E[S2001] redeclaration got=\"count\" at=412..417 rel=prev_decl@5:7-5:12(88..93)\n",
		)
	}

	// Scenario 4: Embedded Svelte script section with base_offset = 148.
	{
		desc, ok := source.descriptor_from_path("Counter.svelte")
		testing.expect(t, ok, "descriptor_from_path(.svelte) should succeed")
		desc.base_offset = 148

		section_text := "let count = $state(0);\ncount = ;\n"
		sf := make_test_source(t, 0, "Counter.svelte", section_text, desc)
		defer source.destroy(&sf)

		// Local offset of ';' on line 2 is 23 + 8 = 31 -> host offset = 148 + 31 = 179.
		d := Diagnostic{
			span     = span.from_bounds(179, 180),
			code     = DIAG_P_UNEXPECTED_TOKEN,
			severity = .Error,
			flags    = {.Host_Span_Adjusted},
			tag      = "unexpected_token",
			expected = "expression",
			found    = ";",
		}

		out: strings.Builder
		strings.builder_init(&out, context.allocator)
		defer strings.builder_destroy(&out)
		ferr := format_compact(strings.to_writer(&out), &d, &sf, {include_snippet = true})
		testing.expect_value(t, ferr, io.Error.None)
		testing.expect_value(
			t,
			strings.to_string(out),
			"Counter.svelte:2:9-2:10 E[P1001] unexpected_token exp=\"expression\" got=\";\" at=179..180\n" +
			"  count = ;\n" +
			"          ^\n",
		)
	}

	// Scenario 5: Custom X9012 with 2-edit autofix matching docs/ARCHITECTURE.md §7.3.
	{
		// 27 lines totaling 599 bytes: 26 * 22B = 572B + 1 * 27B = 599B.
		// Line 28 starts at 599: "const x = (a || b ?? c);\n" -> col 12 is byte 599+11=610.
		sb: strings.Builder
		strings.builder_init(&sb, context.allocator)
		defer strings.builder_destroy(&sb)
		for _ in 0 ..< 26 {
			strings.write_string(&sb, "012345678901234567890\n") // 22B * 26 = 572B
		}
		strings.write_string(&sb, "01234567890123456789012345\n") // 27B -> 599B
		strings.write_string(&sb, "const x = (a || b ?? c);\n") // byte 610 = 'a' (28:12), byte 621 = 'c' end (28:23)

		sf := make_test_source(t, 0, "src/api.ts", strings.to_string(sb), source.descriptor_ts())
		defer source.destroy(&sf)

		edits := [2]Fix_Edit{
			{replacement = "(", span = span.empty_at(610)},
			{replacement = ")", span = span.empty_at(616)},
		}
		d := Diagnostic{
			span     = span.from_bounds(610, 621),
			code     = Diag_Code(9012),
			severity = .Warning,
			tag      = "prefer_grouped_nullish",
			found    = "??_with_||",
			hint     = "parenthesize_lhs",
		}
		diag_set_fixes(&d, edits[:], .Safe)

		out: strings.Builder
		strings.builder_init(&out, context.allocator)
		defer strings.builder_destroy(&out)
		ferr := format_compact(strings.to_writer(&out), &d, &sf)
		testing.expect_value(t, ferr, io.Error.None)
		testing.expect_value(
			t,
			strings.to_string(out),
			"src/api.ts:28:12-28:23 W[X9012] prefer_grouped_nullish got=\"??_with_||\" at=610..621 hint=\"parenthesize_lhs\" fix=610..610:\"(\",616..616:\")\"\n",
		)
	}
}

@(test)
test_compact_edge_cases_collapsing_safety_escaping_and_encodings :: proc(t: ^testing.T) {
	// Emoji U+1F600 is 4 UTF-8 bytes, 2 UTF-16 code units, 1 UTF-32 codepoint.
	src := "const 😀 = 1;\n"
	sf := make_test_source(t, 0, "u.ts", src, source.descriptor_ts())
	defer source.destroy(&sf)

	// Zero-width span at '=' (byte 11 = 6 ("const ") + 4 (emoji) + 1 (' ')).
	d := Diagnostic{
		span     = span.empty_at(11),
		code     = DIAG_P_UNEXPECTED_TOKEN,
		severity = .Hint,
		tag      = "esc_test",
		expected = "\"a\\b\nc\rd\te\x00\x1B\"",
	}
	diag_set_fix(&d, Fix_Edit{replacement = "x", span = span.empty_at(11)}, .Suggestion)

	// UTF-16 default: col = 6 + 2 + 1 = 9 -> 1-based 10; collapsed 1:10 (not 1:10-1:10).
	b16: strings.Builder
	strings.builder_init(&b16, context.allocator)
	defer strings.builder_destroy(&b16)
	_ = format_compact(strings.to_writer(&b16), &d, &sf, {col_encoding = .Utf16})
	testing.expect_value(
		t,
		strings.to_string(b16),
		"u.ts:1:10 H[P1001] esc_test exp=\"\\\"a\\\\b\\nc\\rd\\te\\x00\\x1B\\\"\" at=11..11 fix?=11..11:\"x\"\n",
	)

	// UTF-8: col = 11 -> 1-based 12.
	b8: strings.Builder
	strings.builder_init(&b8, context.allocator)
	defer strings.builder_destroy(&b8)
	diag_set_fix(&d, Fix_Edit{replacement = "x", span = span.empty_at(11)}, .Dangerous)
	_ = format_compact(strings.to_writer(&b8), &d, &sf, {col_encoding = .Utf8})
	testing.expect_value(
		t,
		strings.to_string(b8),
		"u.ts:1:12 H[P1001] esc_test exp=\"\\\"a\\\\b\\nc\\rd\\te\\x00\\x1B\\\"\" at=11..11 fix!=11..11:\"x\"\n",
	)

	// UTF-32: col = 6 + 1 + 1 = 8 -> 1-based 9.
	b32: strings.Builder
	strings.builder_init(&b32, context.allocator)
	defer strings.builder_destroy(&b32)
	_ = format_compact(strings.to_writer(&b32), &d, &sf, {col_encoding = .Utf32})
	testing.expect_value(
		t,
		strings.to_string(b32),
		"u.ts:1:9 H[P1001] esc_test exp=\"\\\"a\\\\b\\nc\\rd\\te\\x00\\x1B\\\"\" at=11..11 fix!=11..11:\"x\"\n",
	)
}

@(test)
test_jsonl_golden_rfc8259_and_invalid_utf8 :: proc(t: ^testing.T) {
	src := "const a = 1;\n"
	sf := make_test_source(t, 0, "app.ts", src, source.descriptor_ts())
	defer source.destroy(&sf)

	// Minimal diagnostic: verify optional keys are completely omitted (never null/""/[]/false).
	d_min := Diagnostic{
		span     = span.from_bounds(6, 7),
		code     = DIAG_P_UNEXPECTED_TOKEN,
		severity = .Error,
		tag      = "unexpected_token",
	}
	b_min: strings.Builder
	strings.builder_init(&b_min, context.allocator)
	defer strings.builder_destroy(&b_min)
	_ = format_jsonl(strings.to_writer(&b_min), &d_min, &sf)
	testing.expect_value(
		t,
		strings.to_string(b_min),
		"{\"f\":\"app.ts\",\"s\":\"E\",\"c\":\"P1001\",\"t\":\"unexpected_token\",\"at\":[6,7],\"loc\":[1,7,1,8]}\n",
	)

	// Full diagnostic with ALL control bytes 0x00..=0x1F, quotes, backslashes, valid UTF-8,
	// invalid UTF-8 (0xFF 0xFE), and WTF-8 lone surrogate (0xED 0xA0 0x80).
	raw_buf: [64]u8
	raw_n := 0
	raw_buf[raw_n] = '"'
	raw_n += 1
	raw_buf[raw_n] = '\\'
	raw_n += 1
	for c in u8(0) ..< u8(0x20) {
		raw_buf[raw_n] = c
		raw_n += 1
	}
	suffix := [?]u8{
		0xFF, 0xFE, // invalid UTF-8 -> \uFFFD\uFFFD
		0xED, 0xA0, 0x80, // WTF-8 lone high surrogate U+D800 -> \uFFFD\uFFFD\uFFFD
		0xCE, 0xB1, // valid UTF-8 'α' (U+03B1)
	}
	for b in suffix {
		raw_buf[raw_n] = b
		raw_n += 1
	}
	bad_str := string(raw_buf[:raw_n])

	edits := [2]Fix_Edit{
		{replacement = "(", span = span.empty_at(6)},
		{replacement = bad_str, span = span.empty_at(7)},
	}
	d_full := Diagnostic{
		span     = span.from_bounds(6, 7),
		code     = Diag_Code(9012),
		severity = .Warning,
		flags    = {.Fatal},
		tag      = "special_chars",
		expected = "\"\\\n\t",
		found    = bad_str,
		hint     = "fix_it",
	}
	diag_set_fixes(&d_full, edits[:], .Dangerous)

	b_full: strings.Builder
	strings.builder_init(&b_full, context.allocator)
	defer strings.builder_destroy(&b_full)
	_ = format_jsonl(strings.to_writer(&b_full), &d_full, &sf)
	jsonl_line := strings.to_string(b_full)

	// Must end with single '\n' and contain \uFFFD\uFFFD for 0xFF 0xFE.
	testing.expect(t, strings.has_suffix(jsonl_line, "\n"), "JSONL must be newline terminated")
	testing.expect(t, strings.contains(jsonl_line, `\uFFFD\uFFFD`), "invalid UTF-8 must be escaped as \\uFFFD")
	testing.expect(t, strings.contains(jsonl_line, `"fatal":true`), "fatal flag must emit true")
	testing.expect(t, strings.contains(jsonl_line, `"fix":{"k":"danger"`), "fix safety must emit danger")

	// Parse back under strict RFC 8259 (.JSON) specification.
	trimmed := strings.trim_right(jsonl_line, "\n")
	val, parse_err := json.parse_string(trimmed, spec = .JSON, parse_integers = true, allocator = context.allocator)
	testing.expect_value(t, parse_err, json.Error.None)
	defer json.destroy_value(val, context.allocator)

	obj, is_obj := val.(json.Object)
	testing.expect(t, is_obj, "JSONL line must parse as JSON object")
	testing.expect_value(t, obj["f"].(json.String), "app.ts")
	testing.expect_value(t, obj["s"].(json.String), "W")
	testing.expect_value(t, obj["c"].(json.String), "X9012")
	testing.expect_value(t, obj["t"].(json.String), "special_chars")
	testing.expect_value(t, obj["fatal"].(json.Boolean), true)

	// Verify decoded string has U+FFFD replacement runes in place of 0xFF 0xFE, followed by 'α'.
	decoded_got := obj["got"].(json.String)
	testing.expect(t, strings.contains(decoded_got, "\uFFFD\uFFFDα"), "decoded JSON string must contain U+FFFD replacements + valid UTF-8")
}

@(test)
test_multifile_compact_and_jsonl_with_cross_file_labels :: proc(t: ^testing.T) {
	sf0 := make_test_source(t, 0, "main.ts", "import { foo } from './other';\nconst foo = 1;\n", source.descriptor_ts())
	defer source.destroy(&sf0)
	sf1 := make_test_source(t, 1, "other.ts", "export const foo = 42;\n", source.descriptor_ts())
	defer source.destroy(&sf1)

	sources := [2]source.Source_File{sf0, sf1}

	labels := [2]Diag_Label{
		{
			text      = "imported_here",
			span      = span.from_bounds(9, 12), // same file main.ts:1:10-1:13
			source_id = 0,
			kind      = .Prev_Decl,
		},
		{
			text      = "exported_from",
			span      = span.from_bounds(13, 16), // cross file other.ts:1:14-1:17
			source_id = 1,
			kind      = .Related,
		},
	}

	bag: Diag_Bag
	err := bag_init(&bag, {}, context.allocator)
	testing.expect_value(t, err, runtime.Allocator_Error.None)
	defer bag_destroy(&bag)

	// Diagnostic 1: main.ts with both same-file and cross-file labels.
	bag_push(&bag, Diagnostic{
		span      = span.from_bounds(37, 40),
		source_id = 0,
		code      = DIAG_S_REDECLARATION,
		severity  = .Error,
		tag       = "redeclaration",
		found     = "foo",
		labels    = labels[:],
	})

	// Diagnostic 2: unknown source_id -> anonymous "" path.
	bag_push(&bag, Diagnostic{
		span      = span.from_bounds(0, 4),
		source_id = 99,
		code      = DIAG_X_ENGINE_OOM,
		severity  = .Error,
		tag       = "oom",
	})

	// Compact multi-file output.
	bc: strings.Builder
	strings.builder_init(&bc, context.allocator)
	defer strings.builder_destroy(&bc)
	ferr := format_bag_compact_multi(strings.to_writer(&bc), &bag, sources[:])
	testing.expect_value(t, ferr, io.Error.None)
	testing.expect_value(
		t,
		strings.to_string(bc),
		"main.ts:2:7-2:10 E[S2001] redeclaration got=\"foo\" at=37..40 rel=imported_here@1:10-1:13(9..12),exported_from@other.ts:1:14-1:17(13..16)\n" +
		"0:0 E[X9001] oom at=0..4\n",
	)

	// JSONL multi-file output.
	bj: strings.Builder
	strings.builder_init(&bj, context.allocator)
	defer strings.builder_destroy(&bj)
	ferr = format_bag_jsonl_multi(strings.to_writer(&bj), &bag, sources[:])
	testing.expect_value(t, ferr, io.Error.None)

	lines := strings.split_lines(strings.trim_right(strings.to_string(bj), "\n"), context.allocator)
	defer delete(lines)
	testing.expect_value(t, len(lines), 2)

	testing.expect_value(
		t,
		lines[0],
		`{"f":"main.ts","s":"E","c":"S2001","t":"redeclaration","at":[37,40],"loc":[2,7,2,10],"got":"foo","rel":[{"t":"imported_here","at":[9,12],"loc":[1,10,1,13]},{"t":"exported_from","at":[13,16],"loc":[1,14,1,17],"f":"other.ts"}]}`,
	)
	testing.expect_value(
		t,
		lines[1],
		`{"f":"","s":"E","c":"X9001","t":"oom","at":[0,4],"loc":[0,0,0,0]}`,
	)

	// Verify both lines parse as strict RFC 8259 JSON.
	for line in lines {
		val, perr := json.parse_string(line, spec = .JSON, parse_integers = true, allocator = context.allocator)
		testing.expect_value(t, perr, json.Error.None)
		json.destroy_value(val, context.allocator)
	}
}

@(test)
test_fix_apply_edits_and_bag_single_file_formatters :: proc(t: ^testing.T) {
	// Verify Fix_Edit aliases source.Text_Edit seamlessly with source.apply_edits.
	src := "const x = a || b ?? c;\n"
	sf := make_test_source(t, 0, "expr.ts", src, source.descriptor_ts(), build_index = false)
	defer source.destroy(&sf)

	edits := [2]Fix_Edit{
		{replacement = "(", span = span.empty_at(10)},
		{replacement = ")", span = span.empty_at(16)},
	}
	d_multi := Diagnostic{
		span     = span.from_bounds(10, 21),
		code     = Diag_Code(9012),
		severity = .Warning,
		tag      = "prefer_grouped_nullish",
	}
	diag_set_fixes(&d_multi, edits[:], .Safe)

	fixed, apply_err := source.apply_edits(sf.text, diag_fix_edits(&d_multi), context.allocator)
	testing.expect(t, apply_err == nil, "apply_edits should succeed on multi-edit fix")
	defer delete(fixed)
	testing.expect_value(t, fixed, "const x = (a || b) ?? c;\n")

	// Inline 0-alloc fix also applies cleanly via diag_fix_edits.
	d_inline := Diagnostic{
		span     = span.from_bounds(0, 5),
		code     = DIAG_CUSTOM,
		severity = .Hint,
		tag      = "use_let",
	}
	diag_set_fix(&d_inline, Fix_Edit{replacement = "let", span = span.from_bounds(0, 5)}, .Suggestion)

	fixed2, apply_err2 := source.apply_edits(sf.text, diag_fix_edits(&d_inline), context.allocator)
	testing.expect(t, apply_err2 == nil, "apply_edits should succeed on inline fix")
	defer delete(fixed2)
	testing.expect_value(t, fixed2, "let x = a || b ?? c;\n")

	// Test format_bag_compact, format_bag_jsonl, and bag_rewind on a cloned bag (0 leaks).
	src_bag: Diag_Bag
	err := bag_init(&src_bag, {}, context.allocator)
	testing.expect_value(t, err, runtime.Allocator_Error.None)
	defer bag_destroy(&src_bag)
	bag_push(&src_bag, d_inline)
	bag_push(&src_bag, d_multi)

	cloned_bag: Diag_Bag
	err = bag_init(&cloned_bag, {}, context.allocator)
	testing.expect_value(t, err, runtime.Allocator_Error.None)
	defer bag_destroy(&cloned_bag)
	err = bag_merge_cloned(&cloned_bag, &src_bag)
	testing.expect_value(t, err, runtime.Allocator_Error.None)
	testing.expect_value(t, len(cloned_bag.items), 2)

	// Rewind cloned_bag to 1 item; dropped item's cloned strings & multi-edit slice must be freed cleanly.
	bag_rewind(&cloned_bag, 1)
	testing.expect_value(t, len(cloned_bag.items), 1)
	testing.expect_value(t, cloned_bag.warning_count, u32(0))

	bc: strings.Builder
	strings.builder_init(&bc, context.allocator)
	defer strings.builder_destroy(&bc)
	ferr := format_bag_compact(strings.to_writer(&bc), &cloned_bag, &sf)
	testing.expect_value(t, ferr, io.Error.None)
	testing.expect_value(t, strings.to_string(bc), "expr.ts:1:1-1:6 H[X9000] use_let at=0..5 fix?=0..5:\"let\"\n")

	bj: strings.Builder
	strings.builder_init(&bj, context.allocator)
	defer strings.builder_destroy(&bj)
	ferr = format_bag_jsonl(strings.to_writer(&bj), &cloned_bag, &sf)
	testing.expect_value(t, ferr, io.Error.None)
	testing.expect_value(
		t,
		strings.to_string(bj),
		"{\"f\":\"expr.ts\",\"s\":\"H\",\"c\":\"X9000\",\"t\":\"use_let\",\"at\":[0,5],\"loc\":[1,1,1,6],\"fix\":{\"k\":\"sug\",\"e\":[[0,5,\"let\"]]}}\n",
	)

	// Direct single-item multi-source formatters.
	sources := [1]source.Source_File{sf}
	bm: strings.Builder
	strings.builder_init(&bm, context.allocator)
	defer strings.builder_destroy(&bm)
	ferr = format_compact_multi(strings.to_writer(&bm), &cloned_bag.items[0], sources[:])
	testing.expect_value(t, ferr, io.Error.None)
	testing.expect_value(t, strings.to_string(bm), strings.to_string(bc))

	bjm: strings.Builder
	strings.builder_init(&bjm, context.allocator)
	defer strings.builder_destroy(&bjm)
	ferr = format_jsonl_multi(strings.to_writer(&bjm), &cloned_bag.items[0], sources[:])
	testing.expect_value(t, ferr, io.Error.None)
	testing.expect_value(t, strings.to_string(bjm), strings.to_string(bj))
}

@(test)
test_format_overflow_buffer_multi_flush_compact_and_jsonl :: proc(t: ^testing.T) {
	// Build a long source line (> 1100 bytes) to exercise multi-flush snippet & caret repeat.
	src_sb: strings.Builder
	strings.builder_init(&src_sb, context.allocator)
	defer strings.builder_destroy(&src_sb)
	strings.write_string(&src_sb, "    const ")
	for _ in 0 ..< 1100 {
		strings.write_byte(&src_sb, 'a')
	}
	strings.write_string(&src_sb, " = ")
	target_start := u32(strings.builder_len(src_sb))
	for _ in 0 ..< 60 {
		strings.write_byte(&src_sb, 'z')
	}
	target_end := u32(strings.builder_len(src_sb))
	strings.write_string(&src_sb, ";\n")

	// Long path (> 300 bytes) that forces buffer flushes early.
	path_sb: strings.Builder
	strings.builder_init(&path_sb, context.allocator)
	defer strings.builder_destroy(&path_sb)
	for _ in 0 ..< 20 {
		strings.write_string(&path_sb, "nested_segment/")
	}
	strings.write_string(&path_sb, "long_file.ts")
	long_path := strings.to_string(path_sb)

	sf := make_test_source(t, 0, long_path, strings.to_string(src_sb), source.descriptor_ts())
	defer source.destroy(&sf)

	// Long hint (> 1200 bytes) containing escapes crossing the 1024-byte stack buffer boundary.
	hint_sb: strings.Builder
	strings.builder_init(&hint_sb, context.allocator)
	defer strings.builder_destroy(&hint_sb)
	for i in 0 ..< 120 {
		if i % 10 == 0 {
			strings.write_string(&hint_sb, "hint\"\\chunk\n")
		} else {
			strings.write_string(&hint_sb, "abcdefghij")
		}
	}
	long_hint := strings.to_string(hint_sb)

	// Long replacement (> 1300 bytes) containing ASCII runs, escapes, valid UTF-8, and invalid UTF-8.
	repl_sb: strings.Builder
	strings.builder_init(&repl_sb, context.allocator)
	defer strings.builder_destroy(&repl_sb)
	for _ in 0 ..< 120 {
		strings.write_string(&repl_sb, "0123456789")
	}
	strings.write_string(&repl_sb, "\"\\\t\n\x01")
	strings.write_string(&repl_sb, "α😀")
	strings.write_byte(&repl_sb, 0xFF)
	strings.write_byte(&repl_sb, 0xED)
	strings.write_byte(&repl_sb, 0xA0)
	strings.write_byte(&repl_sb, 0x80)
	strings.write_string(&repl_sb, "_TAIL_END")
	long_repl := strings.to_string(repl_sb)

	labels: [12]Diag_Label
	for i in 0 ..< len(labels) {
		labels[i] = Diag_Label{
			text      = "related_label_entry",
			span      = span.from_bounds(u32(10 + i * 20), u32(15 + i * 20)),
			source_id = 0,
			kind      = .Related,
		}
	}

	edits := [2]Fix_Edit{
		{replacement = "prefix_edit", span = span.empty_at(target_start)},
		{replacement = long_repl, span = span.from_bounds(target_start, target_end)},
	}

	d := Diagnostic{
		span     = span.from_bounds(target_start, target_end),
		code     = DIAG_P_EXPECTED_TOKEN,
		severity = .Error,
		flags    = {.Fatal},
		tag      = "buffer_overflow_boundary_test",
		expected = "expected_clean_ascii_token",
		found    = "found_token_with_\"quote\"_and_\\slash",
		hint     = long_hint,
		labels   = labels[:],
	}
	diag_set_fixes(&d, edits[:], .Safe)

	// 1. Compact format with snippet (> 4 KiB total -> multiple 1024-byte flushes).
	bc: strings.Builder
	strings.builder_init(&bc, context.allocator)
	defer strings.builder_destroy(&bc)
	ferr := format_compact(strings.to_writer(&bc), &d, &sf, {include_snippet = true})
	testing.expect_value(t, ferr, io.Error.None)
	compact_out := strings.to_string(bc)
	testing.expect(t, len(compact_out) > 4096, "compact output must exceed 4x buffer capacity")

	compact_lines := strings.split_lines(strings.trim_right(compact_out, "\n"), context.allocator)
	defer delete(compact_lines)
	testing.expect_value(t, len(compact_lines), 3)
	testing.expect(t, strings.has_prefix(compact_lines[0], long_path), "compact line must start with full long path")
	testing.expect(t, strings.contains(compact_lines[0], `E![P1002] buffer_overflow_boundary_test`), "header must remain intact")
	testing.expect(t, strings.contains(compact_lines[0], `hint="hint\"\\chunk\n`), "escaped hint must remain intact")
	testing.expect(t, strings.contains(compact_lines[0], `rel=related_label_entry@`), "labels must remain intact")
	testing.expect(t, strings.has_suffix(compact_lines[0], `_TAIL_END"`), "fix tail must not be truncated")
	testing.expect(t, strings.has_prefix(compact_lines[1], "  const aaaa"), "snippet source line must be trimmed and intact")
	testing.expect(t, strings.contains(compact_lines[2], "^~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~"), "snippet caret line must have exact 60-col underline")

	// 2. JSONL format (> 3 KiB single line -> multiple 1024-byte flushes) + strict RFC 8259 round-trip.
	bj: strings.Builder
	strings.builder_init(&bj, context.allocator)
	defer strings.builder_destroy(&bj)
	ferr = format_jsonl(strings.to_writer(&bj), &d, &sf)
	testing.expect_value(t, ferr, io.Error.None)
	jsonl_out := strings.to_string(bj)
	testing.expect(t, len(jsonl_out) > 3072, "JSONL output must exceed 3x buffer capacity")
	testing.expect(t, strings.has_suffix(jsonl_out, "\n"), "JSONL must end with newline")

	trimmed_json := strings.trim_right(jsonl_out, "\n")
	testing.expect(t, !strings.contains_rune(trimmed_json, '\n'), "JSONL record must be a single line")

	val, parse_err := json.parse_string(trimmed_json, spec = .JSON, parse_integers = true, allocator = context.allocator)
	testing.expect_value(t, parse_err, json.Error.None)
	defer json.destroy_value(val, context.allocator)

	obj := val.(json.Object)
	testing.expect_value(t, obj["f"].(json.String), long_path)
	testing.expect_value(t, obj["c"].(json.String), "P1002")
	testing.expect_value(t, obj["t"].(json.String), "buffer_overflow_boundary_test")
	testing.expect_value(t, obj["exp"].(json.String), d.expected)
	testing.expect_value(t, obj["got"].(json.String), d.found)
	testing.expect_value(t, obj["hint"].(json.String), long_hint)
	testing.expect_value(t, len(obj["rel"].(json.Array)), len(labels))

	fix_obj := obj["fix"].(json.Object)
	fix_edits := fix_obj["e"].(json.Array)
	testing.expect_value(t, len(fix_edits), 2)
	second_edit := fix_edits[1].(json.Array)
	decoded_repl := second_edit[2].(json.String)
	testing.expect(t, strings.has_prefix(decoded_repl, "0123456789"), "decoded long replacement prefix must match")
	testing.expect(t, strings.contains(decoded_repl, "\"\\\t\n\x01α😀\uFFFD\uFFFD\uFFFD\uFFFD_TAIL_END"), "decoded long replacement escapes and U+FFFD must match")
}

@(test)
test_format_bag_multi_flush_and_u32_edge_values :: proc(t: ^testing.T) {
	sf := make_test_source(t, 0, "nums.ts", "const x = 1;\n", source.descriptor_ts())
	defer source.destroy(&sf)

	// Cover every decimal digit width (1..10 digits) including 0, 9, 10, 99, 100, and near max(u32).
	edge_spans := [?]span.Span{
		span.from_bounds(0, 0),
		span.from_bounds(0, 9),
		span.from_bounds(9, 10),
		span.from_bounds(10, 99),
		span.from_bounds(99, 100),
		span.from_bounds(100, 999),
		span.from_bounds(999, 1000),
		span.from_bounds(1000, 9999),
		span.from_bounds(10000, 65535),
		span.from_bounds(100000, 999999),
		span.from_bounds(1000000, 12345678),
		span.from_bounds(123456789, 4294967294),
	}

	bag: Diag_Bag
	err := bag_init(&bag, {}, context.allocator)
	testing.expect_value(t, err, runtime.Allocator_Error.None)
	defer bag_destroy(&bag)

	// Push 36 items (~3.5 KiB total) to force multiple flushes of the shared bag _Fmt_Buf.
	for rep in 0 ..< 3 {
		for sp_val, idx in edge_spans {
			d := Diagnostic{
				span     = sp_val,
				code     = Diag_Code(u16(9000 + rep * 100 + idx)) if idx % 2 == 0 else DIAG_P_EXPECTED_TOKEN,
				severity = .Error,
				tag      = "u32_boundary_format_check",
				expected = "token_a",
				found    = "token_b",
			}
			bag_push(&bag, d)
		}
	}

	// Format entire bag in one shared buffer vs individually, and require byte-for-byte identity.
	bag_compact: strings.Builder
	strings.builder_init(&bag_compact, context.allocator)
	defer strings.builder_destroy(&bag_compact)
	testing.expect_value(t, format_bag_compact(strings.to_writer(&bag_compact), &bag, &sf), io.Error.None)
	testing.expect(t, strings.builder_len(bag_compact) > 2500, "bag compact output must span multiple 1 KiB flushes")

	ind_compact: strings.Builder
	strings.builder_init(&ind_compact, context.allocator)
	defer strings.builder_destroy(&ind_compact)
	for &item in bag.items {
		testing.expect_value(t, format_compact(strings.to_writer(&ind_compact), &item, &sf), io.Error.None)
	}
	testing.expect_value(t, strings.to_string(bag_compact), strings.to_string(ind_compact))
	testing.expect(t, strings.contains(strings.to_string(bag_compact), "at=123456789..4294967294"), "10-digit u32 offsets must format accurately")

	bag_jsonl: strings.Builder
	strings.builder_init(&bag_jsonl, context.allocator)
	defer strings.builder_destroy(&bag_jsonl)
	testing.expect_value(t, format_bag_jsonl(strings.to_writer(&bag_jsonl), &bag, &sf), io.Error.None)
	testing.expect(t, strings.builder_len(bag_jsonl) > 3500, "bag JSONL output must span multiple 1 KiB flushes")

	ind_jsonl: strings.Builder
	strings.builder_init(&ind_jsonl, context.allocator)
	defer strings.builder_destroy(&ind_jsonl)
	for &item in bag.items {
		testing.expect_value(t, format_jsonl(strings.to_writer(&ind_jsonl), &item, &sf), io.Error.None)
	}
	testing.expect_value(t, strings.to_string(bag_jsonl), strings.to_string(ind_jsonl))

	// Parse every JSONL line strictly.
	lines := strings.split_lines(strings.trim_right(strings.to_string(bag_jsonl), "\n"), context.allocator)
	defer delete(lines)
	testing.expect_value(t, len(lines), len(bag.items))
	for line in lines {
		val, perr := json.parse_string(line, spec = .JSON, parse_integers = true, allocator = context.allocator)
		testing.expect_value(t, perr, json.Error.None)
		json.destroy_value(val, context.allocator)
	}
}

@(test)
test_format_writer_error_propagation_and_zero_alloc :: proc(t: ^testing.T) {
	Fail_Writer :: struct {
		limit:   int,
		written: int,
		calls:   int,
	}

	fail_stream_proc :: proc(
		stream_data: rawptr,
		mode: io.Stream_Mode,
		p: []byte,
		offset: i64,
		whence: io.Seek_From,
	) -> (n: i64, err: io.Error) {
		_ = offset
		_ = whence
		if mode != .Write {
			return 0, .Empty
		}
		fw := (^Fail_Writer)(stream_data)
		fw.calls += 1
		if fw.written + len(p) > fw.limit {
			return 0, .Short_Write
		}
		fw.written += len(p)
		return i64(len(p)), .None
	}

	sf := make_test_source(t, 0, "err.ts", "const x = 1;\n", source.descriptor_ts())
	defer source.destroy(&sf)

	big_hint_buf: [1500]u8
	for i in 0 ..< len(big_hint_buf) {
		big_hint_buf[i] = 'h'
	}
	d := Diagnostic{
		span     = span.from_bounds(6, 7),
		code     = DIAG_P_UNEXPECTED_TOKEN,
		severity = .Error,
		tag      = "err_test",
		expected = ";",
		found    = "x",
		hint     = string(big_hint_buf[:]),
	}
	diag_set_fix(&d, Fix_Edit{replacement = ";", span = span.empty_at(6)}, .Safe)

	// Fail on first flush during compact & JSONL formatting.
	fw1 := Fail_Writer{limit = 16}
	w1 := io.Writer{data = &fw1, procedure = fail_stream_proc}
	testing.expect_value(t, format_compact(w1, &d, &sf), io.Error.Short_Write)
	testing.expect_value(t, fw1.calls, 1)

	fw2 := Fail_Writer{limit = 16}
	w2 := io.Writer{data = &fw2, procedure = fail_stream_proc}
	testing.expect_value(t, format_jsonl(w2, &d, &sf), io.Error.Short_Write)
	testing.expect_value(t, fw2.calls, 1)

	// Prove zero heap allocations inside format_compact and format_jsonl using panic_allocator.
	Sink :: struct {
		buf: [4096]u8,
		n:   int,
	}
	sink_proc :: proc(
		stream_data: rawptr,
		mode: io.Stream_Mode,
		p: []byte,
		offset: i64,
		whence: io.Seek_From,
	) -> (n: i64, err: io.Error) {
		_ = offset
		_ = whence
		if mode != .Write {
			return 0, .Empty
		}
		s := (^Sink)(stream_data)
		if s.n + len(p) > len(s.buf) {
			return 0, .Short_Write
		}
		copy(s.buf[s.n:], p)
		s.n += len(p)
		return i64(len(p)), .None
	}

	sink: Sink
	sw := io.Writer{data = &sink, procedure = sink_proc}

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	testing.expect_value(t, format_compact(sw, &d, &sf, {include_snippet = true}), io.Error.None)
	testing.expect(t, sink.n > 1500, "compact zero-alloc write must produce full output")

	sink.n = 0
	testing.expect_value(t, format_jsonl(sw, &d, &sf), io.Error.None)
	testing.expect(t, sink.n > 1500, "jsonl zero-alloc write must produce full output")
}

@(test)
test_bag_push_after_merge_cloned_safe_destroy :: proc(t: ^testing.T) {
	// Regression for P0 SIGSEGV: pushing a borrowed/static-literal diagnostic via `bag_push`
	// AFTER `bag_merge_cloned` sets `owns_cloned_strings = true` must clone its strings so
	// `bag_destroy` never frees `.rodata` string literals.
	src_bag: Diag_Bag
	testing.expect_value(t, bag_init(&src_bag, {}, context.allocator), runtime.Allocator_Error.None)
	defer bag_destroy(&src_bag)
	bag_push(&src_bag, Diagnostic{
		code     = DIAG_T_CANNOT_FIND_MODULE,
		severity = .Error,
		tag      = "src.tag",
		expected = "module",
		found    = "./a",
		hint     = "from worker bag",
	})

	dst_bag: Diag_Bag
	testing.expect_value(t, bag_init(&dst_bag, {}, context.allocator), runtime.Allocator_Error.None)
	defer bag_destroy(&dst_bag)

	testing.expect_value(t, bag_merge_cloned(&dst_bag, &src_bag), runtime.Allocator_Error.None)
	testing.expect(t, dst_bag.owns_cloned_strings, "bag_merge_cloned must enable owns_cloned_strings")

	// Now push a fresh static-literal diagnostic directly into dst_bag.
	bag_push(&dst_bag, Diagnostic{
		code     = DIAG_T_CANNOT_FIND_MODULE,
		severity = .Error,
		tag      = "program.file_not_found",
		expected = "readable source file",
		found    = "./missing",
		hint     = "cannot read root source file",
	})
	testing.expect_value(t, len(dst_bag.items), 2)
	testing.expect_value(t, dst_bag.items[1].tag, "program.file_not_found")
	testing.expect_value(t, dst_bag.items[1].hint, "cannot read root source file")
}
