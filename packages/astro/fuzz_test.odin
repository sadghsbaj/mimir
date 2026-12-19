#+vet explicit-allocators
package mimir_astro

import "core:log"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"

// =============================================================================
// Deterministic Xorshift64 PRNG & Invariant Checker
// =============================================================================

@(private = "file")
_Rng :: struct {
	state: u64,
}

@(private = "file", require_results)
_rng_next :: #force_inline proc "contextless" (r: ^_Rng) -> u64 {
	x := r.state
	x ~= x << 13
	x ~= x >> 7
	x ~= x << 17
	r.state = x
	return x
}

@(private = "file", require_results)
_rng_int :: #force_inline proc "contextless" (r: ^_Rng, n: int) -> int {
	return int(_rng_next(r) % u64(n))
}

@(private = "file")
_assert_doc_invariants :: proc(
	t: ^testing.T,
	src: string,
	doc: ^Document,
	bag: ^diag.Diag_Bag,
	label: string,
) {
	max_off := u32(len(src))
	if bag != nil {
		for d in bag.items {
			testing.expectf(
				t,
				d.span.start <= d.span.end && d.span.end <= max_off,
				"[%s] diag span out of bounds: %v vs len=%d (code=%v)",
				label,
				d.span,
				max_off,
				d.code,
			)
		}
	}
	if doc == nil {
		return
	}

	Walk_Check :: struct {
		t:       ^testing.T,
		max_off: u32,
		label:   string,
		visited: u32,
	}
	wc := Walk_Check{t = t, max_off = max_off, label = label}
	v := Visitor{
		user_data = &wc,
		enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
			_ = depth
			c := (^Walk_Check)(v.user_data)
			c.visited += 1
			hdr := node_header(node)
			safe := _node_header_safe(node)
			testing.expectf(c.t, hdr == safe && hdr != nil, "[%s] node_header mismatch", c.label)
			if hdr != nil {
				testing.expectf(
					c.t,
					hdr.span.start <= hdr.span.end && hdr.span.end <= c.max_off,
					"[%s] node span out of bounds: %v vs len=%d (kind=%v)",
					c.label,
					hdr.span,
					c.max_off,
					hdr.kind,
				)
			}
			return .Continue
		},
	}
	walk_document(doc, &v)
}

// =============================================================================
// 1. Deterministic Grammar + Adversarial Mutation Fuzzing
// =============================================================================

@(private = "file")
_FUZZ_TOKENS := [?]string{
	"---",
	"----",
	"--- ",
	"\n---\n",
	"const x = '---';\n",
	"const re = /---/g;\n",
	"const t = `--- ${1}`;\n",
	"/* --- */\n",
	"// ---\n",
	"return Astro.redirect('/');\n",
	"<div>",
	"</div>",
	"<div />",
	"<Card>",
	"</Card>",
	"<ns.Comp>",
	"</ns.Comp>",
	"<>",
	"</>",
	"<Fragment>",
	"</Fragment>",
	"<slot />",
	"<slot name=\"fallback\">",
	"</slot>",
	"<script>",
	"</script>",
	"<script is:inline>",
	"<script define:vars={{ x }}>",
	"const s = `</script>`;",
	"<style>",
	"</style>",
	"<style is:global>",
	"<style lang=\"scss\">",
	".a { content: \"</style>\"; }",
	"<title>",
	"</title>",
	"<textarea>",
	"</textarea>",
	"<math>",
	"</math>",
	"<iframe>",
	"</iframe>",
	"<div is:raw>",
	"<img src=foo.png/>",
	"<a href=https://example.com/>",
	"<selectedcontent>",
	"</selectedcontent>",
	"{",
	"}",
	"{}",
	"{   }",
	"{x}",
	"{...props}",
	"{/* c */}",
	"{// c\n}",
	"{<!-- h -->}",
	"{items.map(i => <li class=\"r\">{i}</li>)}",
	"{cond && <span />}",
	"{flag ? <A/> : <B/>}",
	"class:list={['a', { b: true }]}",
	"client:load",
	"client:only=\"svelte\"",
	"server:defer",
	"set:html={h}",
	"set:text=\"t\"",
	"transition:name=\"hero\"",
	"attr=`a ${b}`",
	"attr={}",
	"<!-- comment -->",
	"<!-- unclosed",
	"<!DOCTYPE html>",
	"<div {/* tag comment */} id=123>",
	"<T,>(x: T) => <div/>",
	"5 < 10",
	"\x00",
	"\xff\xfe",
	"\n",
	" ",
}

@(test)
test_astro_fuzz_grammar_and_mutations :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 16 * mem.Megabyte}), nil)
	defer arena.destroy(&ar)

	rng := _Rng{state = 0xA572_0001_CAFE_BEEF}
	desc, _ := source.descriptor_from_path("fuzz.astro")

	scratch_ar: arena.Arena
	testing.expect_value(t, arena.init(&scratch_ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}), nil)
	defer arena.destroy(&scratch_ar)

	// 400 grammar-soup documents (parse + analyze + walk + invariant checks).
	for iter in 0 ..< 400 {
		arena.reset(&ar)
		arena.reset(&scratch_ar)
		salloc := arena.allocator(&scratch_ar)

		sb, sb_err := strings.builder_make_len_cap(0, 512, salloc)
		testing.expect_value(t, sb_err, nil)
		tok_count := 4 + _rng_int(&rng, 24)
		for _ in 0 ..< tok_count {
			strings.write_string(&sb, _FUZZ_TOKENS[_rng_int(&rng, len(_FUZZ_TOKENS))])
		}
		src := strings.to_string(sb)

		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
		sf := source.Source_File{id = sp.Source_Id(0), path = "fuzz.astro", text = src, desc = desc}

		pres := parse(&ar, &sf, &bag, ASTRO_OPTIONS_DEFAULT)
		testing.expectf(t, pres.doc != nil && !pres.oom_hit, "fuzz grammar iter %d oom/nil", iter)
		_assert_doc_invariants(t, src, pres.doc, &bag, "fuzz_grammar")

		sres := analyze(&ar, pres.doc, &sf, &bag, ASTRO_SEMANTIC_OPTIONS_DEFAULT)
		testing.expectf(t, sres.model != nil && !sres.oom_hit, "fuzz semantic iter %d oom/nil", iter)
		_assert_doc_invariants(t, src, pres.doc, &bag, "fuzz_semantic")
	}

	// 150 raw random-byte inputs.
	for iter in 0 ..< 150 {
		arena.reset(&ar)
		arena.reset(&scratch_ar)
		salloc := arena.allocator(&scratch_ar)

		n := 1 + _rng_int(&rng, 192)
		buf, berr := make([]u8, n, salloc)
		testing.expect_value(t, berr, nil)
		for i in 0 ..< n {
			buf[i] = u8(_rng_next(&rng) & 0xFF)
		}
		src := string(buf)

		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
		sf := source.Source_File{id = sp.Source_Id(0), path = "rand.astro", text = src, desc = desc}

		pres := parse(&ar, &sf, &bag, ASTRO_OPTIONS_DEFAULT)
		testing.expectf(t, pres.doc != nil && !pres.oom_hit, "fuzz raw iter %d oom/nil", iter)
		_assert_doc_invariants(t, src, pres.doc, &bag, "fuzz_raw")
	}
}

@(test)
test_astro_fuzz_pathological_nesting :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 16 * mem.Megabyte}), nil)
	defer arena.destroy(&ar)

	scratch_ar: arena.Arena
	testing.expect_value(t, arena.init(&scratch_ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}), nil)
	defer arena.destroy(&scratch_ar)
	salloc := arena.allocator(&scratch_ar)
	desc, _ := source.descriptor_from_path("deep.astro")

	// Deeply nested elements (1500 `<div>`).
	{
		arena.reset(&ar)
		sb, _ := strings.builder_make_len_cap(0, 16 * 1024, salloc)
		for _ in 0 ..< 1500 {
			strings.write_string(&sb, "<div>")
		}
		src := strings.to_string(sb)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
		sf := source.Source_File{id = sp.Source_Id(0), path = "deep.astro", text = src, desc = desc}
		pres := parse(&ar, &sf, &bag, ASTRO_OPTIONS_DEFAULT)
		testing.expect(t, pres.doc != nil && !pres.oom_hit, "deep div parse")
		testing.expect(t, pres.has_errors, "deep div must report depth/unclosed errors")
		_assert_doc_invariants(t, src, pres.doc, &bag, "deep_div")
	}

	// Deeply nested `{` expressions (1500 `{`).
	{
		arena.reset(&ar)
		arena.reset(&scratch_ar)
		sb, _ := strings.builder_make_len_cap(0, 8 * 1024, salloc)
		for _ in 0 ..< 1500 {
			strings.write_byte(&sb, '{')
		}
		src := strings.to_string(sb)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
		sf := source.Source_File{id = sp.Source_Id(0), path = "deep_expr.astro", text = src, desc = desc}
		pres := parse(&ar, &sf, &bag, ASTRO_OPTIONS_DEFAULT)
		testing.expect(t, pres.doc != nil && !pres.oom_hit, "deep brace parse")
		testing.expect(t, pres.has_errors, "deep brace must report error")
		_assert_doc_invariants(t, src, pres.doc, &bag, "deep_brace")
	}
}

// =============================================================================
// 2. Official Astro Compiler-RS Conformance Corpus Sweep (415+ real fixtures)
// =============================================================================

@(test)
test_astro_official_compiler_rs_corpus_sweep :: proc(t: ^testing.T) {
	dirs := [2]string{
		"references/astro-compiler-rs/crates/astro_codegen/benches/fixtures",
		"references/astro-compiler-rs/crates/astro_codegen/tests/fixtures",
	}

	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 16 * mem.Megabyte}), nil)
	defer arena.destroy(&ar)

	io_ar: arena.Arena
	testing.expect_value(t, arena.init(&io_ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 8 * mem.Megabyte}), nil)
	defer arena.destroy(&io_ar)

	desc, _ := source.descriptor_from_path("fixture.astro")
	total_files := 0
	clean_files := 0
	error_files := 0

	for dir in dirs {
		if !os.exists(dir) {
			continue
		}
		arena.reset(&io_ar)
		io_alloc := arena.allocator(&io_ar)

		entries, rerr := os.read_all_directory_by_path(dir, io_alloc)
		if rerr != nil {
			continue
		}

		for entry in entries {
			if entry.type != .Regular || !strings.has_suffix(entry.name, ".astro") {
				continue
			}
			full_path, jerr := filepath.join({dir, entry.name}, io_alloc)
			if jerr != nil {
				continue
			}
			bytes, ferr := os.read_entire_file(full_path, io_alloc)
			if ferr != nil {
				continue
			}
			src := string(bytes)
			total_files += 1

			arena.reset(&ar)
			bag: diag.Diag_Bag
			_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
			sf := source.Source_File{id = sp.Source_Id(0), path = full_path, text = src, desc = desc}

			pres := parse(&ar, &sf, &bag, ASTRO_OPTIONS_DEFAULT)
			testing.expectf(t, pres.doc != nil && !pres.oom_hit, "[%s] parse oom/nil", entry.name)
			_assert_doc_invariants(t, src, pres.doc, &bag, entry.name)

			if pres.has_errors {
				error_files += 1
				if error_files <= 25 {
					first_code := bag.items[0].code if len(bag.items) > 0 else diag.DIAG_NONE
					first_tag := bag.items[0].tag if len(bag.items) > 0 else ""
					log.infof("corpus-err [%s]: diags=%d first=%v (%s)", entry.name, len(bag.items), first_code, first_tag)
				}
			} else {
				clean_files += 1
			}

			sres := analyze(&ar, pres.doc, &sf, &bag, ASTRO_SEMANTIC_OPTIONS_DEFAULT)
			testing.expectf(t, sres.model != nil && !sres.oom_hit, "[%s] semantic oom/nil", entry.name)
			_assert_doc_invariants(t, src, pres.doc, &bag, entry.name)
		}
	}

	if total_files > 0 {
		log.infof("Astro compiler-rs corpus sweep: total=%d clean=%d with_parse_errors=%d", total_files, clean_files, error_files)
		testing.expectf(t, clean_files * 100 / total_files >= 80, "expected >=80%% clean parse on official corpus, got %d/%d", clean_files, total_files)
	}
}
