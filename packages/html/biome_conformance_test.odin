package mimir_html

import "core:log"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"

@(private = "file")
Biome_Fixture :: struct {
	fullpath: string,
	relpath:  string,
}

@(private = "file")
find_biome_html_dir :: proc(suffix: string, allocator: mem.Allocator) -> (string, bool) {
	prefixes := [4]string{
		"references/biome-html/crates/biome_html_parser/tests/html_specs/",
		"../../references/biome-html/crates/biome_html_parser/tests/html_specs/",
		"../../../references/biome-html/crates/biome_html_parser/tests/html_specs/",
		"../../../../references/biome-html/crates/biome_html_parser/tests/html_specs/",
	}
	for prefix in prefixes {
		cand := strings.concatenate({prefix, suffix}, allocator)
		if os.exists(cand) && os.is_directory(cand) {
			return cand, true
		}
		delete(cand, allocator)
	}
	return "", false
}

@(private = "file")
is_framework_subdir :: proc(name: string) -> bool {
	switch name {
	case "angular", "astro", "svelte", "vue", "template-langs", "with-text-expressions":
		return true
	}
	return false
}

@(private = "file")
collect_html_fixtures :: proc(
	cur_dir: string,
	rel_prefix: string,
	out: ^[dynamic]Biome_Fixture,
	allocator: mem.Allocator,
) {
	entries, err := os.read_all_directory_by_path(cur_dir, allocator)
	if err != nil {
		return
	}
	defer os.file_info_slice_delete(entries, allocator)

	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})

	for fi in entries {
		if fi.type == .Directory {
			if is_framework_subdir(fi.name) {
				continue
			}
			child_rel := strings.clone(fi.name, allocator) if len(rel_prefix) == 0 else strings.concatenate({rel_prefix, "/", fi.name}, allocator)
			defer delete(child_rel, allocator)
			collect_html_fixtures(fi.fullpath, child_rel, out, allocator)
			continue
		}
		if fi.type != .Regular {
			continue
		}
		if !strings.has_suffix(fi.name, ".html") && !strings.has_suffix(fi.name, ".svg") {
			continue
		}
		rel := strings.clone(fi.name, allocator) if len(rel_prefix) == 0 else strings.concatenate({rel_prefix, "/", fi.name}, allocator)
		append(out, Biome_Fixture{
			fullpath = strings.clone(fi.fullpath, allocator),
			relpath  = rel,
		})
	}
}

@(private = "file")
Ast_Verify_Ctx :: struct {
	t:          ^testing.T,
	label:      string,
	max_off:    u32,
	node_count: u32,
	visited:    u32,
	violations: u32,
}

@(private = "file")
verify_html_ast_invariants :: proc(t: ^testing.T, doc: ^Document, src_len: int, label: string) -> bool {
	if doc == nil {
		testing.expectf(t, false, "[%s] doc is nil", label)
		return false
	}

	ctx := Ast_Verify_Ctx{
		t          = t,
		label      = label,
		max_off    = u32(src_len),
		node_count = doc.node_count,
	}

	v := Visitor{
		user_data = &ctx,
		enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
			_ = depth
			c := (^Ast_Verify_Ctx)(v.user_data)
			c.visited += 1

			fast_hdr := node_header(node)
			safe_hdr := _node_header_safe(node)
			if fast_hdr != safe_hdr || fast_hdr == nil {
				c.violations += 1
				if c.violations <= 5 {
					testing.expectf(c.t, false, "[%s] node_header != _node_header_safe", c.label)
				}
				return .Continue
			}

			if fast_hdr.kind == .Invalid {
				c.violations += 1
				if c.violations <= 5 {
					testing.expectf(c.t, false, "[%s] Node_Kind.Invalid encountered", c.label)
				}
			}
			if u32(fast_hdr.id) >= c.node_count {
				c.violations += 1
				if c.violations <= 5 {
					testing.expectf(c.t, false, "[%s] id=%d >= node_count=%d", c.label, fast_hdr.id, c.node_count)
				}
			}
			s := fast_hdr.span
			if !sp.is_valid(s) || s.start > s.end || s.end > c.max_off {
				c.violations += 1
				if c.violations <= 5 {
					testing.expectf(c.t, false, "[%s] invalid span [%d, %d) > %d", c.label, s.start, s.end, c.max_off)
				}
			}

			if elem, ok := node.(^Element); ok && elem != nil {
				if elem.body_span != sp.SPAN_NONE {
					if !sp.is_valid(elem.body_span) || elem.body_span.start > elem.body_span.end || elem.body_span.end > c.max_off {
						c.violations += 1
						if c.violations <= 5 {
							testing.expectf(c.t, false, "[%s] invalid element body_span [%d, %d)", c.label, elem.body_span.start, elem.body_span.end)
						}
					}
				}
				for attr in elem.attrs {
					if !sp.is_valid(attr.span) || attr.span.end > c.max_off {
						c.violations += 1
						if c.violations <= 5 {
							testing.expectf(c.t, false, "[%s] invalid attr span [%d, %d)", c.label, attr.span.start, attr.span.end)
						}
					}
				}
			}

			return .Continue
		},
	}

	walk_document(doc, &v)
	testing.expectf(t, ctx.visited >= 1, "[%s] walk_document visited 0 nodes", label)
	return ctx.violations == 0
}

@(test)
test_biome_html_ok_conformance :: proc(t: ^testing.T) {
	scratch_arena: arena.Arena
	testing.expect_value(t, arena.init(&scratch_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 8 * mem.Megabyte,
		commit_size  = 512 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&scratch_arena)
	sa := arena.allocator(&scratch_arena)

	ok_dir, found := find_biome_html_dir("ok", sa)
	if !found {
		log.info("references/biome-html ok/ not present; skipping Biome ok conformance")
		return
	}

	fixtures := make([dynamic]Biome_Fixture, 0, 128, sa)
	collect_html_fixtures(ok_dir, "", &fixtures, sa)
	testing.expectf(t, len(fixtures) > 0, "expected pure HTML/SVG fixtures in %s", ok_dir)

	parse_arena: arena.Arena
	testing.expect_value(t, arena.init(&parse_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&parse_arena)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, sa), mem.Allocator_Error.None)

	opts := Parse_Options{
		dialects    = {.Allow_Xml_Self_Closing, .Preserve_PI},
		decode_text = true,
	}

	passed := 0
	failed := 0

	for fx in fixtures {
		arena.reset(&parse_arena)
		diag.bag_reset(&bag)

		raw, rerr := os.read_entire_file(fx.fullpath, arena.allocator(&parse_arena))
		if rerr != nil {
			failed += 1
			log.errorf("[biome/ok] failed to read %s: %v", fx.relpath, rerr)
			continue
		}

		res := parse_string(&parse_arena, string(raw), &bag, opts)
		inv_ok := verify_html_ast_invariants(t, res.doc, len(raw), fx.relpath)

		if res.doc != nil && !res.oom_hit && !res.has_errors && len(bag.items) == 0 && inv_ok {
			passed += 1
		} else {
			failed += 1
			log.errorf(
				"[biome/ok] FAIL %s: has_errors=%v oom=%v diags=%d first_tag=%s",
				fx.relpath,
				res.has_errors,
				res.oom_hit,
				len(bag.items),
				bag.items[0].tag if len(bag.items) > 0 else "",
			)
		}
	}

	log.infof("[biome/ok] Pure HTML/SVG conformance: %d / %d passed (%d failed)", passed, len(fixtures), failed)
	testing.expect_value(t, failed, 0)
}

@(test)
test_biome_html_error_conformance :: proc(t: ^testing.T) {
	scratch_arena: arena.Arena
	testing.expect_value(t, arena.init(&scratch_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 8 * mem.Megabyte,
		commit_size  = 512 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&scratch_arena)
	sa := arena.allocator(&scratch_arena)

	err_dir, found := find_biome_html_dir("error", sa)
	if !found {
		log.info("references/biome-html error/ not present; skipping Biome error conformance")
		return
	}

	fixtures := make([dynamic]Biome_Fixture, 0, 64, sa)
	collect_html_fixtures(err_dir, "", &fixtures, sa)
	testing.expectf(t, len(fixtures) > 0, "expected pure HTML/SVG fixtures in %s", err_dir)

	parse_arena: arena.Arena
	testing.expect_value(t, arena.init(&parse_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&parse_arena)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, sa), mem.Allocator_Error.None)

	opts := Parse_Options{
		dialects    = {.Allow_Xml_Self_Closing, .Preserve_PI, .Strict_Diagnostics},
		decode_text = true,
	}

	recovered_ok := 0
	with_diags := 0
	failed := 0

	for fx in fixtures {
		arena.reset(&parse_arena)
		diag.bag_reset(&bag)

		raw, rerr := os.read_entire_file(fx.fullpath, arena.allocator(&parse_arena))
		if rerr != nil {
			failed += 1
			log.errorf("[biome/error] failed to read %s: %v", fx.relpath, rerr)
			continue
		}

		res := parse_string(&parse_arena, string(raw), &bag, opts)
		inv_ok := verify_html_ast_invariants(t, res.doc, len(raw), fx.relpath)

		// All error fixtures must recover cleanly with valid AST, valid spans, and no OOM.
		if res.doc != nil && !res.oom_hit && inv_ok {
			recovered_ok += 1
			if res.has_errors && len(bag.items) > 0 {
				with_diags += 1
			}
		} else {
			failed += 1
			log.errorf("[biome/error] FAIL recovery %s: doc=%v oom=%v inv=%v", fx.relpath, res.doc != nil, res.oom_hit, inv_ok)
		}

		// Verify all pure HTML5 error fixtures (excluding Astro frontmatter / Svelte attr interpolation) emit diagnostics.
		is_framework_only := fx.relpath == "frontmatter.html" ||
			fx.relpath == "frontmatter_bogus.html" ||
			fx.relpath == "interpolation-attributes.html"
		if !is_framework_only {
			if !res.has_errors || len(bag.items) == 0 {
				failed += 1
				log.errorf("[biome/error] expected diagnostics for %s, got 0", fx.relpath)
			}
		}
	}

	log.infof(
		"[biome/error] Pure HTML/SVG error recovery: %d / %d clean ASTs (%d emitted diagnostics, %d failed)",
		recovered_ok,
		len(fixtures),
		with_diags,
		failed,
	)
	testing.expect_value(t, failed, 0)
}
