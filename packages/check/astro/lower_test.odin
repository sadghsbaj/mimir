#+vet explicit-allocators
package astro_check

import "core:log"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import js_parser "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import astro "../../astro"

// =============================================================================
// Test Helpers
// =============================================================================

@(private = "file")
_verify_ts_parses_clean :: proc(
	t: ^testing.T,
	a: ^arena.Arena,
	ts_text: string,
	path: string,
	is_dts := false,
) -> bool {
	desc := source.descriptor_ts(.Module)
	if is_dts {
		dts_desc, dts_ok := source.descriptor_from_path(path)
		testing.expect(t, dts_ok, "expected valid .d.ts descriptor")
		desc = dts_desc
	}
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, path, ts_text, desc)
	testing.expect_value(t, sf_err, nil)

	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, allocator = arena.allocator(a))
	testing.expect_value(t, bag_err, nil)
	res := js_parser.parse(a, &sf, &bag)

	if res.has_errors || res.has_fatal_error || len(bag.items) > 0 {
		log.errorf("TS parse failed for %s (%d diagnostics):\n--- TS ---\n%s\n--- END ---", path, len(bag.items), ts_text)
		for d in bag.items {
			log.errorf("  [%d..%d] %s: %s (expected=%q, found=%q)", d.span.start, d.span.end, d.tag, d.hint, d.expected, d.found)
		}
		return false
	}
	testing.expect(t, !res.has_errors, "generated TS must parse with 0 errors")
	testing.expect(t, !res.has_fatal_error, "generated TS must have no fatal parse error")
	testing.expect_value(t, len(bag.items), 0)
	testing.expect(t, res.program != nil, "parsed program must be non-nil")
	return true
}

@(private = "file")
_verify_span_map_invariants :: proc(t: ^testing.T, sm: ^Span_Map, ts_len: u32, orig_len: u32) {
	prev_end := u32(0)
	for entry in sm.entries {
		testing.expect(t, entry.gen_start < entry.gen_end, "Span_Map_Entry must be non-empty")
		testing.expect(t, entry.gen_start >= prev_end, "Span_Map_Entry list must be sorted & non-overlapping")
		testing.expect(t, entry.gen_end <= ts_len, "Span_Map_Entry gen_end within ts_text")
		testing.expect(t, entry.orig_start <= entry.orig_end, "Span_Map_Entry orig_start <= orig_end")
		testing.expect(t, entry.orig_end <= orig_len, "Span_Map_Entry orig_end within raw_text")
		prev_end = entry.gen_end
	}

	prev_ig_end := u32(0)
	for ig in sm.ignore_ranges {
		testing.expect(t, ig.gen_start < ig.gen_end, "Ignore_Range must be non-empty")
		testing.expect(t, ig.gen_start >= prev_ig_end, "Ignore_Range list must be sorted & non-overlapping")
		testing.expect(t, ig.gen_end <= ts_len, "Ignore_Range gen_end within ts_text")
		prev_ig_end = ig.gen_end
	}
}

@(private = "file")
_lower_and_verify :: proc(
	t: ^testing.T,
	a: ^arena.Arena,
	astro_src: string,
	name: string,
) -> Lower_Result {
	sf := source.Source_File{
		text = astro_src,
		path = name,
		desc = source.Source_Descriptor{
			language    = .TypeScript,
			module_kind = .Module,
			host        = .Astro,
			extension   = .Astro,
			features    = {.TypeScript, .Embedded_Script},
		},
		id   = sp.SOURCE_ID_FIRST,
	}

	abag: diag.Diag_Bag
	abag_err := diag.bag_init(&abag, allocator = arena.allocator(a))
	testing.expect_value(t, abag_err, nil)
	pres := astro.parse(a, &sf, &abag)
	if pres.has_errors || len(abag.items) > 0 {
		log.errorf("Astro parse failed for %s (%d diags)", name, len(abag.items))
		for d in abag.items {
			log.errorf("  [%d..%d] %s: %s", d.span.start, d.span.end, d.tag, d.hint)
		}
	}
	testing.expect(t, !pres.has_errors, "Astro input must parse cleanly")
	testing.expect(t, pres.doc != nil, "parsed Astro doc must be non-nil")

	low := lower_astro_to_ts(a, pres.doc, astro_src, name, context.allocator)
	testing.expect(t, !low.oom_hit, "lowering must not OOM")
	_verify_span_map_invariants(t, &low.span_map, u32(len(low.ts_text)), u32(len(astro_src)))
	_ = _verify_ts_parses_clean(t, a, low.ts_text, name)
	return low
}

@(private = "file")
_expect_roundtrip :: proc(
	t: ^testing.T,
	low: ^Lower_Result,
	orig_src: string,
	gen_needle: string,
	expected_orig: string,
) {
	idx := strings.index(low.ts_text, gen_needle)
	testing.expect(t, idx >= 0, "expected generated substring to exist in ts_text")
	if idx < 0 {
		log.errorf("needle %q not found in:\n%s", gen_needle, low.ts_text)
		return
	}
	gen_span := sp.from_bounds(u32(idx), u32(idx + len(gen_needle)))
	orig_span, ok := span_map_to_original(&low.span_map, gen_span)
	testing.expect(t, ok, "expected span_map_to_original to resolve")
	if !ok {
		return
	}
	got, slice_ok := sp.slice(orig_span, orig_src)
	testing.expect(t, slice_ok, "mapped original span must be in bounds")
	testing.expect_value(t, got, expected_orig)
}

// =============================================================================
// 1. Embedded Astro Prelude Parse Gate
// =============================================================================

@(test)
test_astro_prelude_parses_with_zero_errors :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	testing.expect(t, _verify_ts_parses_clean(t, &a, ASTRO_PRELUDE_DTS, ASTRO_PRELUDE_PATH, is_dts = true))
	testing.expect(t, strings.contains(ASTRO_PRELUDE_DTS, "declare namespace astroHTML"))
	testing.expect(t, strings.contains(ASTRO_PRELUDE_DTS, "declare module \"astro\""))
	testing.expect(t, strings.contains(ASTRO_PRELUDE_DTS, "declare module \"astro/types\""))
	testing.expect(t, strings.contains(ASTRO_PRELUDE_DTS, "declare module \"astro:content\""))
	testing.expect(t, strings.contains(ASTRO_PRELUDE_DTS, "declare module \"astro:actions\""))
	testing.expect(t, strings.contains(ASTRO_PRELUDE_DTS, "declare module \"astro:transitions\""))
	testing.expect(t, strings.contains(ASTRO_PRELUDE_DTS, "declare module \"astro:assets\""))
	testing.expect(t, strings.contains(ASTRO_PRELUDE_DTS, "declare const Astro: Readonly<import(\"astro\").AstroGlobal>;"))
}

// =============================================================================
// 2. Span_Map & Ignore_Range O(log N) Lookup Unit Tests
// =============================================================================

@(test)
test_span_map_binary_search_and_ignore_ranges :: proc(t: ^testing.T) {
	entries := [3]Span_Map_Entry{
		{gen_start = 10, gen_end = 25, orig_start = 100, orig_end = 115},
		{gen_start = 30, gen_end = 35, orig_start = 200, orig_end = 220},
		{gen_start = 50, gen_end = 60, orig_start = 300, orig_end = 310},
	}
	ignores := [2]Ignore_Range{
		{gen_start = 36, gen_end = 48},
		{gen_start = 70, gen_end = 90},
	}
	sm := Span_Map{
		entries       = entries[:],
		ignore_ranges = ignores[:],
	}

	orig, ok := span_map_to_original(&sm, sp.from_bounds(12, 18))
	testing.expect(t, ok)
	testing.expect_value(t, orig, sp.from_bounds(102, 108))

	orig, ok = span_map_to_original(&sm, sp.from_bounds(20, 29))
	testing.expect(t, ok)
	testing.expect_value(t, orig, sp.from_bounds(110, 115))

	orig, ok = span_map_to_original(&sm, sp.from_bounds(31, 34))
	testing.expect(t, ok)
	testing.expect_value(t, orig, sp.from_bounds(200, 220))

	orig, ok = span_map_to_original(&sm, sp.from_bounds(28, 33))
	testing.expect(t, ok)
	testing.expect_value(t, orig, sp.from_bounds(200, 220))

	orig, ok = span_map_to_original(&sm, sp.from_bounds(0, 5))
	testing.expect(t, !ok)
	testing.expect_value(t, orig, sp.SPAN_EMPTY)

	testing.expect(t, !span_map_is_ignored(&sm, sp.from_bounds(35, 36)))
	testing.expect(t, span_map_is_ignored(&sm, sp.from_bounds(36, 48)))
	testing.expect(t, span_map_is_ignored(&sm, sp.from_bounds(40, 40)))
	testing.expect(t, !span_map_is_ignored(&sm, sp.from_bounds(48, 48)))
}

// =============================================================================
// 3. Props Detection, Generic Props<T>, and Negative Cases
// =============================================================================

@(test)
test_lower_frontmatter_props_variants_and_rejections :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	// 1. Exported interface Props
	{
		arena.reset(&a)
		src := "---\nexport interface Props { title: string; count?: number; }\nconst { title } = Astro.props;\n---\n<h1>{title}</h1>\n"
		low := _lower_and_verify(t, &a, src, "src/components/Card.astro")
		testing.expect(t, low.has_props && !low.has_generic_props)
		testing.expect(t, strings.contains(low.ts_text, "export default function Card(_props: Props): any {}"))
		testing.expect(t, strings.contains(low.ts_text, "declare const Astro: Readonly<import(\"astro\").AstroGlobal<Props, typeof Card>>;"))
		_expect_roundtrip(t, &low, src, "const { title } = Astro.props;", "const { title } = Astro.props;")
	}

	// 2. Generic interface Props<T extends ..., U = ...>
	{
		arena.reset(&a)
		src := "---\ninterface Props<T extends { id: number }, U = string> {\n\titems: T[];\n\tlabel?: U;\n}\nconst { items } = Astro.props;\n---\n<ul>{items.map((x) => <li>{x.id}</li>)}</ul>\n"
		low := _lower_and_verify(t, &a, src, "src/components/List.astro")
		testing.expect(t, low.has_props && low.has_generic_props)
		testing.expect(t, strings.contains(low.ts_text, "export default function List<T extends { id: number }, U = string>(_props: Props<T, U>): any {}"))
		testing.expect(t, strings.contains(low.ts_text, "AstroGlobal<Props<{ id: number }, string>, typeof List>"))
	}

	// 3. Named import / aliased import / default type-only import of Props
	valid_imports := [3]string{
		"---\nimport { Props } from \"./types\";\n---\n<p>{Astro.props}</p>\n",
		"---\nimport { CardProps as Props } from \"./types\";\n---\n<p>{Astro.props}</p>\n",
		"---\nimport type Props from \"./types\";\n---\n<p>{Astro.props}</p>\n",
	}
	for src in valid_imports {
		arena.reset(&a)
		low := _lower_and_verify(t, &a, src, "Comp.astro")
		testing.expect(t, low.has_props, "valid Props import must be detected")
	}

	// 4. Rejected non-Props forms: default value import, namespace import, re-export from
	rejected_imports := [3]string{
		"---\nimport Props from \"./Comp.astro\";\n---\n<Props />\n",
		"---\nimport * as Props from \"./ns\";\n---\n<p>{Props}</p>\n",
		"---\nexport { Props } from \"./types\";\n---\n<p>hi</p>\n",
	}
	for src in rejected_imports {
		arena.reset(&a)
		low := _lower_and_verify(t, &a, src, "Other.astro")
		testing.expect(t, !low.has_props, "value default import / namespace import / re-export must NOT be detected as Props")
	}
}

// =============================================================================
// 4. Top-Level `return` Rewriting & Nested Function Preservation
// =============================================================================

@(test)
test_lower_top_level_return_rewriting :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	src := `---
const user: { name: string } | null = null;
function helper(x: number) {
	return x + 1;
}
const arrow = (y: number) => {
	return y * 2;
};
if (!user) return Astro.redirect("/login");
if (helper(1) < 0) return;
const greeting = user.name + String(arrow(2));
---
<p>{greeting}</p>
`
	low := _lower_and_verify(t, &a, src, "src/pages/dashboard.astro")
	testing.expect(t, strings.contains(low.ts_text, "return x + 1;"), "nested function return must remain untouched")
	testing.expect(t, strings.contains(low.ts_text, "return y * 2;"), "nested arrow return must remain untouched")
	testing.expect(t, strings.contains(low.ts_text, "if (!user) throw  Astro.redirect(\"/login\");"), "top-level return expr rewritten to throw")
	testing.expect(t, strings.contains(low.ts_text, "if (helper(1) < 0) throw undefined;"), "bare top-level return rewritten to throw undefined")
	_expect_roundtrip(t, &low, src, "const greeting = user.name + String(arrow(2));", "const greeting = user.name + String(arrow(2));")
}

// =============================================================================
// 5. `getStaticPaths` & Collision-Safe Component Export Naming
// =============================================================================

@(test)
test_lower_get_static_paths_and_collision_safe_names :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	// Dynamic route `[slug].astro` with `getStaticPaths`
	{
		arena.reset(&a)
		src := `---
export async function getStaticPaths() {
	return [{ params: { slug: "hello" }, props: { title: "Hello" } }];
}
const { slug } = Astro.params;
const { title } = Astro.props;
---
<h1>{slug}: {title}</h1>
`
		low := _lower_and_verify(t, &a, src, "src/pages/blog/[slug].astro")
		testing.expect(t, low.has_get_static_paths && !low.has_props)
		testing.expect(t, strings.contains(low.ts_text, "ASTRO__InferredGetStaticPath"))
		testing.expect(t, strings.contains(low.ts_text, "export default function _slug_("))
	}

	// Numeric filename `404.astro`
	{
		arena.reset(&a)
		src := "<h1>Not Found</h1>\n"
		low := _lower_and_verify(t, &a, src, "src/pages/404.astro")
		testing.expect(t, strings.contains(low.ts_text, "export default function _404("))
	}

	// Local name collision: `const Card = ...` in `Card.astro`
	{
		arena.reset(&a)
		src := "---\nconst Card = 42;\n---\n<p>{Card}</p>\n"
		low := _lower_and_verify(t, &a, src, "src/components/Card.astro")
		testing.expect(t, strings.contains(low.ts_text, "export default function Card_1("))
	}
}

// =============================================================================
// 6. Components, Directives, HTML Attrs, Duplicate Attrs, Nested Host_Expr
// =============================================================================

@(test)
test_lower_template_constructs_and_nested_host_expr :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	src := `---
import Card from "./Card.astro";
const items = [{ id: 1, name: "Ada" }];
const title = "Hello";
const extra = { id: "x" };
const accent = "#059669";
---
<div class="box" data-testid="hero" tabindex={0} {...extra}>
	{/* @ts-expect-error intentional test comment */}
	<Card {title} count={3} empty={} tpl=` + "`hi ${title}`" + ` client:visible={{ rootMargin: "100px" }} slot="header" />
	<ul>
		{items.map((m) => (
			<li class="item">{m.name}</li>
		))}
	</ul>
	<slot name="footer"><span>Fallback</span></slot>
	<div is:raw>{not_an_expr}</div>
	<math><mi>{also_raw}</mi></math>
</div>
<style define:vars={{ accent }}>
	.box { color: var(--accent); }
</style>
`
	low := _lower_and_verify(t, &a, src, "Page.astro")
	testing.expect(t, strings.contains(low.ts_text, "__mimir_astro_directive_client_visible({ rootMargin: \"100px\" });"))
	testing.expect(t, strings.contains(low.ts_text, "__mimir_astro_slot_attr(\"header\");"))
	testing.expect(t, strings.contains(low.ts_text, "__mimir_astro_comp(Card, {title, count: 3, empty: (void 0), tpl: `hi ${title}`});"))
	testing.expect(t, strings.contains(low.ts_text, "@ts-expect-error"))
	testing.expect(t, strings.contains(low.ts_text, "__mimir_astro_directive_define_vars({ accent });"))
	testing.expect(t, !strings.contains(low.ts_text, "not_an_expr"), "is:raw children must not be lowered as JS")
	testing.expect(t, !strings.contains(low.ts_text, "also_raw"), "<math> children must not be lowered as JS")
	_expect_roundtrip(t, &low, src, "m.name", "m.name")
}

// =============================================================================
// 7. `<script>` Isolation, `define:vars`, Hoisted Imports, Non-JS Script Skipping
// =============================================================================

@(test)
test_lower_script_isolation_and_hoisted_imports :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	src := `---
import { helper } from "./server";
const secret = "server-only";
const count = 5;
---
<p>{helper(count) + secret}</p>
<script>
	import { helper } from "./client";
	import { initWidget } from "./widget";
	initWidget(helper());
</script>
<script define:vars={{ count }}>
	console.log(count + 1);
</script>
<script type="application/ld+json">
	{ "@context": "https://schema.org" }
</script>
<script is:raw>
	this is not even valid JS {{{
</script>
`
	low := _lower_and_verify(t, &a, src, "Widget.astro")
	testing.expect(t, strings.contains(low.ts_text, "import { initWidget } from \"./widget\";"), "non-colliding script import hoisted verbatim")
	testing.expect(t, strings.contains(low.ts_text, "as __mimir_si0_"), "colliding script import hoisted with unique alias")
	testing.expect(t, strings.contains(low.ts_text, "let secret: any = undefined;"), "frontmatter local shadowed in client script")
	testing.expect(t, strings.contains(low.ts_text, "const count = __mimir_dv"), "define:vars key re-bound with frontmatter type")
	testing.expect(t, !strings.contains(low.ts_text, "schema.org"), "JSON script skipped")
	testing.expect(t, !strings.contains(low.ts_text, "not even valid JS"), "is:raw script skipped")
}

// =============================================================================
// 7b. Multi-Host Island Lowering (`__mimir_astro_comp`, Children, Directives)
// =============================================================================

@(test)
test_lower_island_components_stmt_and_expr_mode :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	src := `---
import CounterIsland from "../components/CounterIsland.svelte";
import PanelIsland from "../components/PanelIsland.svelte";
const show = true;
---
<CounterIsland client:load initialCount={3} label="Clicks" transition:name="ctr" slot="main" />
<PanelIsland client:visible title="Box">
	<p>Slot child</p>
</PanelIsland>
{show && <CounterIsland client:idle initialCount={7} />}
`
	low := _lower_and_verify(t, &a, src, "src/pages/islands.astro")
	testing.expect(t, strings.contains(low.ts_text, "__mimir_astro_comp(CounterIsland, {initialCount: 3, label: \"Clicks\"});"))
	testing.expect(t, strings.contains(low.ts_text, "__mimir_astro_comp(PanelIsland, {title: \"Box\"}, true);"))
	testing.expect(t, strings.contains(low.ts_text, "__mimir_astro_comp(CounterIsland, {initialCount: 7})"))
	testing.expect(t, strings.contains(low.ts_text, "__mimir_astro_directive_client_load(true);"))
	testing.expect(t, strings.contains(low.ts_text, "__mimir_astro_directive_transition_name(\"ctr\");"))
	testing.expect(t, strings.contains(low.ts_text, "__mimir_astro_slot_attr(\"main\");"))
	_expect_roundtrip(t, &low, src, "CounterIsland", "CounterIsland")
	_expect_roundtrip(t, &low, src, "initialCount", "initialCount")
}

// =============================================================================
// 8. Official Astro Compiler-RS Corpus Lowering Sweep (408+ valid fixtures)
// =============================================================================

@(test)
test_lower_official_astro_compiler_rs_corpus_sweep :: proc(t: ^testing.T) {
	// Support running from repo root, package dir, or MIMIR_REFERENCES_DIR.
	candidate_roots := [2]string{
		"references/astro-compiler-rs",
		"../../../references/astro-compiler-rs",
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
		log.info("Skipping test_lower_official_astro_compiler_rs_corpus_sweep: references/astro-compiler-rs not present")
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
	total_seen := 0
	valid_lowered := 0
	ts_parse_failures := 0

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
			total_seen += 1

			arena.reset(&ar)
			abag: diag.Diag_Bag
			_ = diag.bag_init(&abag, {}, arena.allocator(&ar))
			sf := source.Source_File{id = sp.SOURCE_ID_FIRST, path = full_path, text = src, desc = desc}
			pres := astro.parse(&ar, &sf, &abag, astro.ASTRO_OPTIONS_DEFAULT)
			if pres.oom_hit || pres.doc == nil || pres.has_errors {
				continue
			}

			valid_lowered += 1
			low := lower_astro_to_ts(&ar, pres.doc, src, full_path, context.allocator)
			testing.expectf(t, !low.oom_hit, "[%s] lower OOM", entry.name)
			_verify_span_map_invariants(t, &low.span_map, u32(len(low.ts_text)), u32(len(src)))

			if !_verify_ts_parses_clean(t, &ar, low.ts_text, entry.name) {
				ts_parse_failures += 1
				if ts_parse_failures >= 10 {
					break
				}
			}
		}
	}

	log.infof("Astro corpus lowering sweep: %d total fixtures, %d valid lowered, %d TS parse failures", total_seen, valid_lowered, ts_parse_failures)
	testing.expect(t, valid_lowered >= 350, "expected >= 350 valid official Astro fixtures lowered")
	testing.expect_value(t, ts_parse_failures, 0)
}

@(test)
test_lower_dependent_generics_browser_globals_and_aliased_script_types :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	// 1. Dependent generic `Props<T extends Record<string, unknown>, K extends keyof T = keyof T>`
	//    must emit `any` for `K` in `AstroGlobal<Props<...>>` instead of raw `keyof T`.
	src_dep := `---
interface Props<T extends Record<string, unknown>, K extends keyof T = keyof T> {
	data: T;
	key: K;
}
const { data, key } = Astro.props;
---
<p>{String(data[key])}</p>
`
	low_dep := _lower_and_verify(t, &a, src_dep, "DepGeneric.astro")
	testing.expect(t, strings.contains(low_dep.ts_text, "AstroGlobal<Props<Record<string, unknown>, any>, typeof DepGeneric>"), "dependent K must fall back to any in AstroGlobal")
	testing.expect(t, !strings.contains(low_dep.ts_text, "AstroGlobal<Props<Record<string, unknown>, keyof T>"), "must not emit unbound keyof T at module top level")

	// 2. Frontmatter locals named after standard browser globals (`document`, `history`, `location`)
	//    must NOT be shadowed with `let <name>: never;` inside client `<script>`, while non-global `secret` MUST be.
	src_glob := `---
const document = { id: "doc-1" };
const history = ["a"];
const location = "/docs";
const secret = "server-only";
---
<p>{document.id} {history.length} {location} {secret}</p>
<script>
	const el = document.querySelector(".x");
	history.back();
	console.log(location.href, el);
</script>
`
	low_glob := _lower_and_verify(t, &a, src_glob, "Globals.astro")
	testing.expect(t, !strings.contains(low_glob.ts_text, "let document: any = undefined;"), "must not shadow browser document")
	testing.expect(t, !strings.contains(low_glob.ts_text, "let history: any = undefined;"), "must not shadow browser history")
	testing.expect(t, !strings.contains(low_glob.ts_text, "let location: any = undefined;"), "must not shadow browser location")
	testing.expect(t, strings.contains(low_glob.ts_text, "let secret: any = undefined;"), "server-only frontmatter local must still be shadowed")

	// 3. Colliding hoisted `<script>` value import must emit a deferred `namespace` with TS `import X = __mimir_si...;`.
	src_alias := `---
const Chart = "server-chart";
---
<div>{Chart}</div>
<script>
	import { Chart } from "./chart";
	const c: Chart = new Chart();
	void c;
</script>
`
	low_alias := _lower_and_verify(t, &a, src_alias, "ChartCard.astro")
	testing.expect(t, strings.contains(low_alias.ts_text, "namespace __mimir_sc"), "colliding script deferred to namespace")
	testing.expect(t, strings.contains(low_alias.ts_text, "import Chart = __mimir_si0_"), "entity import alias re-emitted")
}
