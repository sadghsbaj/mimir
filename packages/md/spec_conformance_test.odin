package mimir_md

import "core:log"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:arena"

@(private = "file")
Spec_Example :: struct {
	number:   int,
	line:     int,
	markdown: string,
	html:     string,
}

@(private = "file")
replace_arrow_tabs :: proc(s: string, allocator: mem.Allocator) -> string {
	// CommonMark spec.txt represents literal TABs as U+2192 ('→', UTF-8 E2 86 92).
	res, was_alloc := strings.replace_all(s, "→", "\t", allocator)
	if !was_alloc {
		cloned, _ := strings.clone(res, allocator)
		return cloned
	}
	return res
}

@(private = "file")
find_spec_txt :: proc(allocator: mem.Allocator) -> ([]byte, bool) {
	candidates := [?]string{
		"references/commonmark-spec/spec.txt",
		"../../references/commonmark-spec/spec.txt",
		"../../../references/commonmark-spec/spec.txt",
		"../../../../references/commonmark-spec/spec.txt",
	}
	for path in candidates {
		data, err := os.read_entire_file(path, allocator)
		if err == nil {
			return data, true
		}
	}
	return nil, false
}

@(private = "file")
parse_spec_examples :: proc(spec_text: string, allocator: mem.Allocator) -> []Spec_Example {
	examples := make([dynamic]Spec_Example, 0, 700, allocator)

	FENCE_START :: "```````````````````````````````` example"
	FENCE_END   :: "````````````````````````````````"

	state := 0 // 0 = outside, 1 = markdown, 2 = html
	md_sb, _ := strings.builder_make_len_cap(0, 256, allocator)
	html_sb, _ := strings.builder_make_len_cap(0, 256, allocator)
	ex_num := 0
	ex_line := 0

	line_num := 0
	pos := 0
	n := len(spec_text)
	for pos < n {
		line_num += 1
		end := simd_find_line_end(spec_text, pos)
		line := spec_text[pos:end]
		next_pos := end
		if end < n {
			if spec_text[end] == '\r' && end + 1 < n && spec_text[end + 1] == '\n' {
				next_pos = end + 2
			} else {
				next_pos = end + 1
			}
		}

		switch state {
		case 0:
			if strings.has_prefix(line, FENCE_START) {
				state = 1
				ex_num += 1
				ex_line = line_num
				strings.builder_reset(&md_sb)
				strings.builder_reset(&html_sb)
			}
		case 1:
			if line == "." {
				state = 2
			} else {
				strings.write_string(&md_sb, line)
				strings.write_byte(&md_sb, '\n')
			}
		case 2:
			if line == FENCE_END {
				state = 0
				md_str := replace_arrow_tabs(strings.to_string(md_sb), allocator)
				html_str := replace_arrow_tabs(strings.to_string(html_sb), allocator)
				append(&examples, Spec_Example{
					number   = ex_num,
					line     = ex_line,
					markdown = md_str,
					html     = html_str,
				})
			} else {
				strings.write_string(&html_sb, line)
				strings.write_byte(&html_sb, '\n')
			}
		}

		pos = next_pos
	}

	return examples[:]
}

@(test)
test_commonmark_0_31_2_spec_conformance :: proc(t: ^testing.T) {
	spec_arena: arena.Arena
	spec_err := arena.init(&spec_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 8 * mem.Megabyte,
		commit_size  = 1 * mem.Megabyte,
	})
	testing.expect_value(t, spec_err, nil)
	defer arena.destroy(&spec_arena)

	spec_alloc := arena.allocator(&spec_arena)
	raw, found := find_spec_txt(spec_alloc)
	if !found {
		log.info("references/commonmark-spec/spec.txt not present; skipping spec conformance suite")
		return
	}

	examples := parse_spec_examples(string(raw), spec_alloc)
	testing.expectf(t, len(examples) >= 652, "expected >= 652 CommonMark spec examples, found %d", len(examples))

	parse_arena: arena.Arena
	pa_err := arena.init(&parse_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 128 * mem.Kilobyte,
	})
	testing.expect_value(t, pa_err, nil)
	defer arena.destroy(&parse_arena)

	passed := 0
	failed := 0
	max_logged := 25

	for ex in examples {
		arena.reset(&parse_arena)
		res := parse_string(&parse_arena, ex.markdown)
		if res.oom_hit || res.doc == nil {
			failed += 1
			if failed <= max_logged {
				log.errorf("Example #%d (line %d): OOM or nil doc", ex.number, ex.line)
			}
			continue
		}

		actual, herr := render_html(res.doc, arena.allocator(&parse_arena))
		if herr != .None {
			failed += 1
			if failed <= max_logged {
				log.errorf("Example #%d (line %d): render_html alloc err %v", ex.number, ex.line, herr)
			}
			continue
		}

		if actual == ex.html {
			passed += 1
		} else {
			failed += 1
			if failed <= max_logged {
				log.errorf(
					"Example #%d (line %d) MISMATCH:\n  MD:  %q\n  EXP: %q\n  GOT: %q",
					ex.number,
					ex.line,
					ex.markdown,
					ex.html,
					actual,
				)
			}
		}
	}

	log.infof("CommonMark 0.31.2 spec conformance: %d / %d passed (%d failed)", passed, len(examples), failed)
	testing.expectf(t, failed == 0, "CommonMark spec conformance: %d / %d passed (%d failed)", passed, len(examples), failed)
}
