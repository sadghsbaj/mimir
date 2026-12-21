#+vet explicit-allocators
package mimir_astro

import "core:log"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"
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
	candidate_roots := [2]string{
		"references/astro-compiler-rs",
		"../../references/astro-compiler-rs",
	}
	corpus_root := ""
	corpus_root_owned := false
	defer if corpus_root_owned {
		delete(corpus_root, context.allocator)
	}
	for r in candidate_roots {
		if os.exists(r) {
			corpus_root = r
			break
		}
	}
	if len(corpus_root) == 0 {
		if env_refs, has_env := os.lookup_env("MIMIR_REFERENCES_DIR", context.allocator); has_env {
			defer delete(env_refs, context.allocator)
			if len(env_refs) > 0 {
				env_path, _ := strings.concatenate({env_refs, "/astro-compiler-rs"}, context.allocator)
				if os.exists(env_path) {
					corpus_root = env_path
					corpus_root_owned = true
				} else {
					delete(env_path, context.allocator)
				}
			}
		}
	}
	if len(corpus_root) == 0 {
		return
	}

	sub_dirs := [2]string{
		"crates/astro_codegen/benches/fixtures",
		"crates/astro_codegen/tests/fixtures",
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

	for sub in sub_dirs {
		arena.reset(&io_ar)
		io_alloc := arena.allocator(&io_ar)
		dir, derr := filepath.join({corpus_root, sub}, io_alloc)
		if derr != nil || !os.exists(dir) {
			continue
		}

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

// =============================================================================
// 3. P0 Regressions: Exponential Backtracking DoS, Bag Rewind, Semantic Depth
// =============================================================================

@(test)
test_astro_p0_exponential_backtracking_dos_and_sem_depth :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 16 * mem.Megabyte}), nil)
	defer arena.destroy(&ar)

	scratch_ar: arena.Arena
	testing.expect_value(t, arena.init(&scratch_ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}), nil)
	defer arena.destroy(&scratch_ar)
	salloc := arena.allocator(&scratch_ar)
	desc, _ := source.descriptor_from_path("dos.astro")

	// 3a. 40-level `{<div>{<div>...</div> + 1}</div> + 1}` (previously O(2^40) hang!).
	// Also test `&& <span/>` and `? a : b` trailing JS operators at depth 40.
	suffixes := [3]string{" + 1", " && <span/>", " ? a : b"}
	for sfx in suffixes {
		arena.reset(&ar)
		arena.reset(&scratch_ar)
		sb, _ := strings.builder_make_len_cap(0, 4096, salloc)
		DEPTH :: 40
		for _ in 0 ..< DEPTH {
			strings.write_string(&sb, "{<div>")
		}
		strings.write_string(&sb, "leaf")
		for _ in 0 ..< DEPTH {
			strings.write_string(&sb, "</div>")
			strings.write_string(&sb, sfx)
			strings.write_byte(&sb, '}')
		}
		src := strings.to_string(sb)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&ar)), nil)
		sf := source.Source_File{id = sp.Source_Id(0), path = "dos.astro", text = src, desc = desc}

		t0 := time.tick_now()
		pres := parse(&ar, &sf, &bag, ASTRO_OPTIONS_DEFAULT)
		elapsed := time.tick_since(t0)
		elapsed_ms := time.duration_milliseconds(elapsed)
		log.infof("Astro depth-40 backtracking regression (%q): %.3f ms", sfx, elapsed_ms)

		testing.expectf(t, elapsed < 250 * time.Millisecond, "depth-40 %q took %.2f ms (exponential backtracking regression?)", sfx, elapsed_ms)
		testing.expect(t, pres.doc != nil && !pres.oom_hit && !pres.has_errors, "depth-40 expr must parse cleanly")
		testing.expect_value(t, len(bag.items), 0)
		_assert_doc_invariants(t, src, pres.doc, &bag, "dos_depth40")

		divs, _ := find_elements(pres.doc, arena.allocator(&ar), "div")
		testing.expect_value(t, len(divs), DEPTH)

		sres := analyze(&ar, pres.doc, &sf, &bag, ASTRO_SEMANTIC_OPTIONS_DEFAULT)
		testing.expect(t, sres.model != nil && !sres.oom_hit, "depth-40 semantic analysis must succeed")
	}

	// 3b. P0-2: Speculative HTML comment rewind inside `{...}` with `owns_cloned_strings = true`
	// must use `diag.bag_rewind` so error/warning counters stay exact and zero cloned strings leak.
	{
		arena.reset(&ar)
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, context.allocator), nil)
		bag.owns_cloned_strings = true
		defer diag.bag_destroy(&bag)

		cases := [3]string{
			"{<!-- comment --> + 1}",
			"{<!-- unclosed + 1}",
			"{<!-- c1 --> <div>ok</div>}",
		}
		for src in cases {
			arena.reset(&ar)
			diag.bag_reset(&bag)
			sf := source.Source_File{id = sp.Source_Id(0), path = "rewind.astro", text = src, desc = desc}
			pres := parse(&ar, &sf, &bag, ASTRO_OPTIONS_DEFAULT)
			testing.expect(t, pres.doc != nil && !pres.oom_hit)
			actual_errs: u32 = 0
			actual_warns: u32 = 0
			for d in bag.items {
				#partial switch d.severity {
				case .Error:
					actual_errs += 1
				case .Warning:
					actual_warns += 1
				}
			}
			testing.expect_value(t, bag.error_count, actual_errs)
			testing.expect_value(t, bag.warning_count, actual_warns)
		}
	}

	// 3c. P0-3: Semantic analysis cumulative template/host-expr mutual recursion depth cap.
	// Alternating `<div>{<div>{...` must never reset depth to 0 in `_astro_on_host_expr`.
	{
		arena.reset(&ar)
		arena.reset(&scratch_ar)
		sb, _ := strings.builder_make_len_cap(0, 16 * 1024, salloc)
		ALT_DEPTH :: 320
		for _ in 0 ..< ALT_DEPTH {
			strings.write_string(&sb, "<div>{")
		}
		strings.write_string(&sb, "x")
		for _ in 0 ..< ALT_DEPTH {
			strings.write_string(&sb, "}</div>")
		}
		src := strings.to_string(sb)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&ar)), nil)
		sf := source.Source_File{id = sp.Source_Id(0), path = "alt_depth.astro", text = src, desc = desc}
		opts := ASTRO_OPTIONS_DEFAULT
		opts.max_depth = MAX_HARD_DEPTH
		pres := parse(&ar, &sf, &bag, opts)
		testing.expect(t, pres.doc != nil && !pres.oom_hit)
		sres := analyze(&ar, pres.doc, &sf, &bag, ASTRO_SEMANTIC_OPTIONS_DEFAULT)
		testing.expect(t, !sres.oom_hit, "cumulative depth cap in semantic analysis must prevent overflow without OOM")
	}
}

// =============================================================================
// 4. P0-4 & Tight Static_VM Arena OOM Sweep (4 / 8 / 16 / 32 KiB)
// =============================================================================

@(test)
test_astro_p0_tight_static_vm_oom_sweep :: proc(t: ^testing.T) {
	desc, _ := source.descriptor_from_path("oom.astro")

	// Build an element with 120 distinct attributes to force `Seen_Attrs` map overflow (>16)
	// and subsequent `map_entry` table growth under tight Static_VM arena pressure (P0-4).
	attr_sb, _ := strings.builder_make_len_cap(0, 2048, context.allocator)
	defer strings.builder_destroy(&attr_sb)
	strings.write_string(&attr_sb, "<div")
	for i in 0 ..< 120 {
		strings.write_string(&attr_sb, " data-attr-")
		strings.write_byte(&attr_sb, u8('a' + (i / 26)))
		strings.write_byte(&attr_sb, u8('a' + (i % 26)))
		strings.write_string(&attr_sb, "=\"v\"")
	}
	strings.write_string(&attr_sb, ">ok</div>")
	many_attrs_src := strings.to_string(attr_sb)

	rich_src := `---
import Card from "./Card.astro";
interface Props { title: string; items: { id: number; name: string }[]; }
const { title, items } = Astro.props;
const accent = "#2563eb";
---
<main class="wrap" data-a="1" data-b="2" data-c="3">
	<h1>{title}</h1>
	<ul>{items.map((it) => <li class="item">{it.id}: {it.name}</li>)}</ul>
	<Card title={title} client:load><p>child</p></Card>
</main>
<script>const el = document.querySelector(".wrap"); console.log(el);</script>
<style define:vars={{ accent }}>.wrap { color: var(--accent); } .item { margin: 0; }</style>
`

	nested_src := "{<div>{<div>{<div>{<div>{<div>{<div>x</div>+1}</div>+1}</div>+1}</div>+1}</div>+1}</div>+1}"

	inputs := [3]string{many_attrs_src, rich_src, nested_src}
	caps := [4]uint{4 * 1024, 8 * 1024, 16 * 1024, 32 * 1024}

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, context.allocator), nil)
	defer diag.bag_destroy(&bag)

	saw_oom := false
	for cap_bytes in caps {
		for src, idx in inputs {
			ar: arena.Arena
			ierr := arena.init(&ar, arena.Arena_Options{
				mode         = .Static_VM,
				reserve_size = cap_bytes,
			})
			testing.expect_value(t, ierr, nil)
			defer arena.destroy(&ar)

			diag.bag_reset(&bag)
			sf := source.Source_File{id = sp.Source_Id(0), path = "oom.astro", text = src, desc = desc}
			pres := parse(&ar, &sf, &bag, ASTRO_OPTIONS_DEFAULT)

			if pres.oom_hit {
				saw_oom = true
				testing.expectf(t, pres.has_errors, "cap=%d input=%d: oom_hit must set has_errors", cap_bytes, idx)
			} else {
				testing.expectf(t, pres.doc != nil, "cap=%d input=%d: non-OOM parse must yield doc", cap_bytes, idx)
				_assert_doc_invariants(t, src, pres.doc, &bag, "tight_oom_parse")
			}
		}
	}
	testing.expect(t, saw_oom, "tight 4-32 KiB Static_VM sweep must exercise at least one graceful OOM path")
}
