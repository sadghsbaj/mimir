package mimir_md

import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"

// Deterministic xorshift64* PRNG for reproducible fuzzing.
@(private = "file")
Fuzz_Rng :: struct {
	state: u64,
}

@(private = "file", require_results)
rng_next :: proc "contextless" (r: ^Fuzz_Rng) -> u64 {
	x := r.state
	x ~= x >> 12
	x ~= x << 25
	x ~= x >> 27
	r.state = x
	return x * 0x2545F4914F6CDD1D
}

@(private = "file", require_results)
rng_intn :: proc "contextless" (r: ^Fuzz_Rng, n: int) -> int {
	if n <= 1 {
		return 0
	}
	return int(rng_next(r) % u64(n))
}

@(private = "file")
FUZZ_TOKENS := [?]string{
	"---",
	"+++",
	"...",
	"title: \"hello\"\n",
	"key: 'val''s' # cmt\n",
	"bad_line_no_colon\n",
	"a = 1\n",
	"# ",
	"## ",
	"> ",
	"> [!NOTE]\n",
	"> [!WARNING] \t\n",
	"> [!caution]\n",
	"- ",
	"- [ ] ",
	"- [x] ",
	"- [X] ",
	"1. ",
	"| ",
	" | ",
	"\\|",
	"| --- | :---: | ---: |\n",
	":-:|---:",
	"```ts\n",
	"~~~\n",
	"`",
	"``",
	"*",
	"**",
	"_",
	"__",
	"~",
	"~~",
	"~~~",
	"[",
	"]",
	"![",
	"(",
	")",
	"[^a]",
	"[^a]: ",
	"[^b]:\n    ",
	"[^]: ",
	"<",
	">",
	"<!--",
	"-->",
	"<div a=\"1\">",
	"</div>",
	"&amp;",
	"&hl;",
	"&#42;",
	"\\",
	"www.example.com/a(b))!",
	"https://mimir.dev/x?q=1&hl;.",
	"user+1@sub.example.com.",
	"foo@bar.baz-",
	"www.a_b.c",
	"word",
	"    ",
	"\t",
	"\n",
	"\r\n",
	"\r",
	"\n\n",
	"\x00",
	"ß",
	"✓",
	"日本語",
}

@(private = "file", require_results)
generate_fuzz_input :: proc(r: ^Fuzz_Rng, case_idx: int, alloc: mem.Allocator) -> string {
	sb, _ := strings.builder_make_len_cap(0, 512, alloc)

	// Occasional UTF-8 BOM at offset 0.
	if rng_intn(r, 12) == 0 {
		strings.write_string(&sb, "\xEF\xBB\xBF")
	}

	mode := case_idx % 4
	switch mode {
	case 0:
		// Structured Markdown + GFM + Frontmatter token soup.
		if rng_intn(r, 3) == 0 {
			if rng_intn(r, 2) == 0 {
				strings.write_string(&sb, "---\ntitle: test\n---\n")
			} else {
				strings.write_string(&sb, "+++\ntitle = \"test\"\n+++\n")
			}
		}
		tok_count := 8 + rng_intn(r, 48)
		for _ in 0 ..< tok_count {
			strings.write_string(&sb, FUZZ_TOKENS[rng_intn(r, len(FUZZ_TOKENS))])
		}

	case 1:
		// Adversarial ASCII punctuation & whitespace noise.
		alphabet := " \t\n\r#*_-+~`|[]()<>!&:\\./@=?'\"abc01\x00"
		byte_count := 16 + rng_intn(r, 180)
		for _ in 0 ..< byte_count {
			strings.write_byte(&sb, alphabet[rng_intn(r, len(alphabet))])
		}

	case 2:
		// Table / footnote / alert / link interaction mix.
		lines := 4 + rng_intn(r, 18)
		for _ in 0 ..< lines {
			segs := 1 + rng_intn(r, 6)
			for _ in 0 ..< segs {
				strings.write_string(&sb, FUZZ_TOKENS[rng_intn(r, len(FUZZ_TOKENS))])
			}
			strings.write_byte(&sb, '\n')
		}

	case 3:
		// Deep nesting & repeated delimiters (stress depth & O(N) guards).
		prefix_depth := 2 + rng_intn(r, 40)
		prefix := "> " if rng_intn(r, 2) == 0 else "- "
		for _ in 0 ..< prefix_depth {
			strings.write_string(&sb, prefix)
		}
		tok_count := 6 + rng_intn(r, 24)
		for _ in 0 ..< tok_count {
			strings.write_string(&sb, FUZZ_TOKENS[rng_intn(r, len(FUZZ_TOKENS))])
		}
	}

	return strings.to_string(sb)
}

@(private = "file")
Span_Check_Ctx :: struct {
	t:       ^testing.T,
	max_off: u32,
	nodes:   int,
}

@(private = "file")
verify_ast_invariants :: proc(t: ^testing.T, doc: ^Document, input_len: int) {
	ctx := Span_Check_Ctx{
		t       = t,
		max_off = u32(input_len),
	}
	v := Visitor{
		user_data = &ctx,
		enter_block = proc(v: ^Visitor, node: Block_Node) -> Walk_Action {
			c := (^Span_Check_Ctx)(v.user_data)
			c.nodes += 1
			hdr := block_header(node)
			testing.expect_value(c.t, hdr, _block_header_safe(node))
			testing.expect(c.t, hdr != nil)
			if hdr != nil {
				testing.expect(c.t, sp.is_valid(hdr.span))
				testing.expect(c.t, hdr.span.start <= hdr.span.end)
				testing.expectf(
					c.t,
					hdr.span.end <= c.max_off,
					"block %v span end %d exceeds input len %d",
					hdr.kind,
					hdr.span.end,
					c.max_off,
				)
			}
			return .Continue
		},
		enter_inline = proc(v: ^Visitor, node: Inline_Node) -> Walk_Action {
			c := (^Span_Check_Ctx)(v.user_data)
			c.nodes += 1
			hdr := inline_header(node)
			testing.expect_value(c.t, hdr, _inline_header_safe(node))
			testing.expect(c.t, hdr != nil)
			if hdr != nil {
				testing.expect(c.t, sp.is_valid(hdr.span))
				testing.expect(c.t, hdr.span.start <= hdr.span.end)
				testing.expectf(
					c.t,
					hdr.span.end <= c.max_off,
					"inline %v span end %d exceeds input len %d",
					hdr.kind,
					hdr.span.end,
					c.max_off,
				)
			}
			return .Continue
		},
	}
	walk_document(doc, &v)
	testing.expect(t, ctx.nodes >= 1)
}

@(test)
test_fuzz_600_cases_commonmark_and_docs :: proc(t: ^testing.T) {
	input_arena: arena.Arena
	testing.expect_value(t, arena.init(&input_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&input_arena)

	parse_arena: arena.Arena
	testing.expect_value(t, arena.init(&parse_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 128 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&parse_arena)

	rng := Fuzz_Rng{state = 0x5EED_4D44_F002_CAFE}

	opts_list := [2]Parse_Options{
		MD_OPTIONS_COMMONMARK,
		MD_OPTIONS_DOCS,
	}

	FUZZ_CASES :: 600
	for i in 0 ..< FUZZ_CASES {
		arena.reset(&input_arena)
		src := generate_fuzz_input(&rng, i, arena.allocator(&input_arena))

		for opts in opts_list {
			arena.reset(&parse_arena)
			bag: diag.Diag_Bag
			testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&parse_arena)), mem.Allocator_Error.None)

			res := parse_string(&parse_arena, src, &bag, opts)
			testing.expectf(t, !res.oom_hit && res.doc != nil, "fuzz case %d failed/OOM (dialects=%v)", i, opts.dialects)
			if res.doc == nil {
				continue
			}

			verify_ast_invariants(t, res.doc, len(src))

			html, herr := render_html(res.doc, arena.allocator(&parse_arena))
			testing.expect_value(t, herr, mem.Allocator_Error.None)
			_ = html

			plain, perr := extract_plain_text(res.doc, arena.allocator(&parse_arena))
			testing.expect_value(t, perr, mem.Allocator_Error.None)
			_ = plain
		}
	}
}

@(test)
test_oom_stress_gfm_and_frontmatter :: proc(t: ^testing.T) {
	corpus_arena: arena.Arena
	testing.expect_value(t, arena.init(&corpus_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&corpus_arena)

	diag_arena: arena.Arena
	testing.expect_value(t, arena.init(&diag_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&diag_arena)

	// Build a rich GFM + Frontmatter document exercising every Phase 2 allocation path.
	sb, _ := strings.builder_make_len_cap(0, 16384, arena.allocator(&corpus_arena))
	strings.write_string(&sb, "---\ntitle: \"Stress Test \\\"OOM\\\"\"\nauthor: 'Mimir'\nversion: 2 # ok\n---\n\n")
	for i in 0 ..< 40 {
		strings.write_string(&sb, "## Section Heading with ~~strike~~ and www.example.com/path(1)) and a@b.com\n\n")
		strings.write_string(&sb, "> [!WARNING]\n> Alert body with [^fn1] and [link](https://mimir.dev).\n\n")
		strings.write_string(&sb, "| Col A | Col B | Col C |\n| :--- | :---: | ---: |\n| `a|b` | **bold** | c\\|d |\n| short |\n\n")
		strings.write_string(&sb, "- [ ] Todo item\n- [x] Done item\n\n")
		if i == 0 {
			strings.write_string(&sb, "[^fn1]: Footnote paragraph one.\n\n    Footnote paragraph two.\n\n")
		}
	}
	corpus := strings.to_string(sb)

	// Sweep fixed static arenas from tiny (4 KiB, guaranteed OOM) up to generous (2 MiB, guaranteed success).
	sizes := [?]uint{
		4 * mem.Kilobyte,
		8 * mem.Kilobyte,
		16 * mem.Kilobyte,
		32 * mem.Kilobyte,
		64 * mem.Kilobyte,
		2 * mem.Megabyte,
	}

	saw_oom := false
	saw_success := false

	for sz in sizes {
		fixed: arena.Arena
		init_err := arena.init(&fixed, arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = sz,
			commit_size  = sz,
		})
		testing.expect_value(t, init_err, nil)

		arena.reset(&diag_arena)
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&diag_arena)), mem.Allocator_Error.None)

		res := parse_string(&fixed, corpus, &bag, MD_OPTIONS_DOCS)
		if res.oom_hit {
			saw_oom = true
			testing.expect_value(t, res.has_errors, true)
			has_oom_code := false
			for d in bag.items {
				if d.code == diag.DIAG_X_ENGINE_OOM {
					has_oom_code = true
					break
				}
			}
			testing.expect_value(t, has_oom_code, true)
		} else {
			saw_success = true
			testing.expect(t, res.doc != nil)
			testing.expect(t, document_frontmatter(res.doc) != nil)
		}

		arena.destroy(&fixed)
	}

	testing.expect_value(t, saw_oom, true)
	testing.expect_value(t, saw_success, true)
}
