#+vet explicit-allocators
package astro_check

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import js_parser "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import astro "../../astro"
import checker "mimir_check:checker"
import program "mimir_check:program"
import svelte_check "mimir_check:svelte"

@(private = "file")
_rt_diag_slice :: proc "contextless" (raw: string, s: sp.Span) -> string {
	if !sp.is_valid(s) || int(s.end) > len(raw) || s.start > s.end {
		return ""
	}
	return raw[s.start:s.end]
}

// =============================================================================
// 1. P0-8: NUL + Digit String Literal Escaping (`\u0000` vs Strict Octal `\01`)
// =============================================================================

@(test)
test_redteam_01_nul_plus_digit_string_escaping :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	// NUL byte immediately followed by ASCII digits `0`, `1`, `7` in HTML attr (`title`) & component prop.
	// Emitting `\01` is a strict-mode octal escape syntax error in ES modules; `\u00001` is valid.
	src := "---\ninterface Props { label?: string; }\nconst { label = \"ok\" } = Astro.props;\nvoid label;\n---\n" +
		"<div title=\"a\x001b\x000c\x007\">ok</div>\n"

	sf := source.Source_File{
		id   = sp.SOURCE_ID_FIRST,
		path = "NulAttr.astro",
		text = src,
		desc = source.Source_Descriptor{
			language    = .TypeScript,
			module_kind = .Module,
			host        = .Astro,
			extension   = .Astro,
			features    = {.TypeScript, .Embedded_Script},
		},
	}
	abag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&abag, {}, arena.allocator(&a)), nil)
	pres := astro.parse(&a, &sf, &abag, astro.ASTRO_OPTIONS_DEFAULT)
	testing.expect(t, pres.doc != nil && !pres.oom_hit && !pres.has_errors)

	low := lower_astro_to_ts(&a, pres.doc, src, "NulAttr.astro", context.allocator)
	testing.expect(t, !low.oom_hit)
	ts_sf, ts_err := source.from_string(sp.SOURCE_ID_FIRST, "NulAttr.astro.ts", low.ts_text, source.descriptor_ts(.Module))
	testing.expect_value(t, ts_err, nil)
	ts_bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&ts_bag, {}, arena.allocator(&a)), nil)
	ts_res := js_parser.parse(&a, &ts_sf, &ts_bag)
	testing.expect(t, !ts_res.has_errors && !ts_res.has_fatal_error && len(ts_bag.items) == 0, "lowered TS with NUL+digit must parse cleanly")
	testing.expect(t, strings.contains(low.ts_text, "\\u00001"), "expected \\u0000 escape before digit 1")
	testing.expect(t, strings.contains(low.ts_text, "\\u00000"), "expected \\u0000 escape before digit 0")
	testing.expect(t, strings.contains(low.ts_text, "\\u00007"), "expected \\u0000 escape before digit 7")
	testing.expect(t, !strings.contains(low.ts_text, "\\01"), "must not emit invalid strict-mode octal \\01")
	testing.expect(t, !strings.contains(low.ts_text, "\\00"), "must not emit invalid strict-mode octal \\00")

	// End-to-end check must succeed with zero TS parse or type errors.
	files := [1]program.Memory_File{
		{path = "/app/NulAttr.astro", content = src},
	}
	roots := [1]string{"/app/NulAttr.astro"}
	res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
	defer astro_check_result_destroy(&res)
	testing.expect(t, res.ok && !res.has_errors, "NUL+digit attribute must typecheck with 0 errors")
	testing.expect_value(t, len(res.diags.items), 0)
}

// =============================================================================
// 2. Check/Astro P0-3: Fatal Frontmatter Compaction in Cloned-String Diag_Bag
// =============================================================================

@(test)
test_redteam_02_fatal_frontmatter_in_cloned_bag :: proc(t: ^testing.T) {
	// Directly invoke `astro_preprocess_hook` with a cloned-string Diag_Bag backed by
	// `context.allocator` (tracked by ODIN_TEST_FAIL_ON_BAD_MEMORY=true). Any dropped
	// diagnostic whose cloned strings/labels are NOT freed via `diag_destroy_cloned`
	// will immediately fail the test with a memory leak!
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, context.allocator), nil)
	bag.owns_cloned_strings = true
	defer diag.bag_destroy(&bag)

	// Push a pre-existing warning so `diag_before > 0` compaction preserves earlier entries & counts.
	diag.bag_push(&bag, diag.Diagnostic{
		span      = sp.from_bounds(0, 1),
		source_id = sp.SOURCE_ID_FIRST,
		code      = diag.DIAG_NONE,
		severity  = .Warning,
		tag       = "preexisting.warning",
		hint      = "must survive fatal compaction",
		expected  = "preserved",
		found     = "preexisting",
	})
	testing.expect_value(t, len(bag.items), 1)
	testing.expect_value(t, bag.warning_count, u32(1))
	testing.expect_value(t, bag.error_count, u32(0))

	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar), nil)
	defer arena.destroy(&ar)

	ctx := Astro_Preprocess_Context{
		check_astro_directives = true,
		check_unused_css       = true,
		scratch_alloc          = context.allocator,
	}
	hook := astro_preprocess_hook(&ctx)

	// Unclosed frontmatter containing broken JS + markup -> emits BOTH fatal Astro diag
	// (`DIAG_H_ASTRO_UNCLOSED_FRONTMATTER`) AND secondary embedded JS parse errors!
	bad_src := "---\nconst a: = ;\nconst b = { ;\n<div>unclosed frontmatter</div>\n"
	pres := hook.proc_(hook.user_data, "/app/Broken.astro", bad_src, sp.Source_Id(2), &ar, &bag)
	testing.expect(t, pres.handled && !pres.failed && pres.virtual_text == "" && pres.user_data != nil, "fatal frontmatter error must register empty virtual TS with Astro_File_Data so filename/line:col are preserved")

	// Verify: pre-existing warning survived, Astro fatal diag survived, secondary JS errors were dropped.
	saw_preexisting := false
	saw_astro_fatal := false
	actual_errs: u32 = 0
	actual_warns: u32 = 0
	for d in bag.items {
		if d.tag == "preexisting.warning" {
			saw_preexisting = true
		} else {
			testing.expectf(
				t,
				astro.is_astro_diag_code(d.code) || d.code == diag.DIAG_X_ENGINE_OOM,
				"non-Astro secondary diag leaked past fatal compaction: code=%v tag=%s",
				d.code,
				d.tag,
			)
			if d.code == astro.DIAG_H_ASTRO_UNCLOSED_FRONTMATTER {
				saw_astro_fatal = true
			}
		}
		#partial switch d.severity {
		case .Error:
			actual_errs += 1
		case .Warning:
			actual_warns += 1
		}
	}
	testing.expect(t, saw_preexisting, "pre-existing diagnostic before diag_before must be preserved")
	testing.expect(t, saw_astro_fatal, "fatal Astro diagnostic must be retained")
	testing.expect_value(t, bag.error_count, actual_errs)
	testing.expect_value(t, bag.warning_count, actual_warns)
}

// =============================================================================
// 3. Runtime Proof of Zero Implicit `context.allocator` Usage
// =============================================================================

@(test)
test_redteam_03_zero_implicit_context_allocator :: proc(t: ^testing.T) {
	explicit_alloc := context.allocator

	src := `---
export interface Props {
	title: string;
	items: { id: number; name: string }[];
}
const { title, items } = Astro.props;
const bad: number = "wrong";
void bad;
---
<main class="card">
	<h1>{title}</h1>
	<ul>{items.map((it) => <li class="row">{it.name}</li>)}</ul>
</main>
<style>
	.card { padding: 4px; }
	.row { color: blue; }
	.unused { display: none; }
</style>
`
	files := [1]program.Memory_File{
		{path = "/app/StrictAlloc.astro", content = src},
	}
	roots := [1]string{"/app/StrictAlloc.astro"}
	opts := default_astro_check_options()
	opts.pool.worker_count = 1

	// Poison `context.allocator` with `panic_allocator()` across the ENTIRE check + destroy!
	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	res := check_astro_memory(files[:], roots[:], opts, explicit_alloc)
	ok_flag := res.ok
	has_errs := res.has_errors
	diag_count := len(res.diags.items)
	astro_check_result_destroy(&res)
	context.allocator = prev_alloc

	testing.expect(t, !ok_flag && has_errs, "component with type error must report errors")
	testing.expect(t, diag_count >= 2, "expected TS type error + unused CSS diagnostic")
}

// =============================================================================
// 4. Multi-Worker (1 vs 4) Bit-for-Bit Determinism
// =============================================================================

@(test)
test_redteam_04_multi_worker_1_vs_4_determinism :: proc(t: ^testing.T) {
	N_COMPS :: 24
	files, ferr := make([dynamic]program.Memory_File, 0, N_COMPS + 1, context.allocator)
	testing.expect_value(t, ferr, nil)
	defer {
		for f in files {
			delete(f.path, context.allocator)
			delete(f.content, context.allocator)
		}
		delete(files)
	}
	roots, rerr := make([dynamic]string, 0, N_COMPS + 1, context.allocator)
	testing.expect_value(t, rerr, nil)
	defer delete(roots)

	shared_path, _ := strings.clone("/det/shared.ts", context.allocator)
	shared_src, _ := strings.clone(`export interface Row { id: number; label: string; }
export function fmtRow(r: Row): string { return r.label; }
`, context.allocator)
	_, _ = append(&files, program.Memory_File{path = shared_path, content = shared_src})
	_, _ = append(&roots, shared_path)

	for i in 0 ..< N_COMPS {
		path := fmt.aprintf("/det/C%02d.astro", i, allocator = context.allocator)
		content: string
		switch i % 4 {
		case 0:
			// Clean component with Host_Expr + scoped style.
			content = fmt.aprintf(`---
import type {{ Row }} from "./shared";
import {{ fmtRow }} from "./shared";
export interface Props {{ rows: Row[]; }}
const {{ rows }} = Astro.props;
---
<ul class="list">{{rows.map((r) => <li class="item">{{fmtRow(r)}}</li>)}}</ul>
<style>.list {{ margin: 0; }} .item {{ color: green; }}</style>
`, allocator = context.allocator)
		case 1:
			// Intentional TS type error in frontmatter & template.
			content = fmt.aprintf(`---
import type {{ Row }} from "./shared";
export interface Props {{ row: Row; }}
const {{ row }} = Astro.props;
const badNum: number = row.label;
void badNum;
---
<p>{{row.id}}</p>
`, allocator = context.allocator)
		case 2:
			// Unused CSS selector warning + client directive error on HTML element.
			content = fmt.aprintf(`---
const x = %d;
---
<div client:load class="used">{{x}}</div>
<style>.used {{ color: black; }} .ghost_%d {{ color: red; }}</style>
`, i, i, allocator = context.allocator)
		case 3:
			// Cross-component prop mismatch against C00.astro (`rows` expects `Row[]`, given `number`).
			content = fmt.aprintf(`---
import C00 from "./C00.astro";
const num = %d;
---
<C00 rows={{num}} />
`, i, allocator = context.allocator)
		}
		_, _ = append(&files, program.Memory_File{path = path, content = content})
		_, _ = append(&roots, path)
	}

	opts_1 := default_astro_check_options()
	opts_1.pool.worker_count = 1
	r1 := check_astro_memory(files[:], roots[:], opts_1, context.allocator)
	defer astro_check_result_destroy(&r1)
	testing.expect(t, !r1.ok && len(r1.diags.items) >= 12, "determinism suite must produce multiple diagnostics")

	opts_4 := default_astro_check_options()
	opts_4.pool.worker_count = 4
	for round in 0 ..< 3 {
		r4 := check_astro_memory(files[:], roots[:], opts_4, context.allocator)
		defer astro_check_result_destroy(&r4)

		testing.expectf(t, len(r4.diags.items) == len(r1.diags.items), "round %d: diag count mismatch %d vs %d", round, len(r4.diags.items), len(r1.diags.items))
		testing.expect_value(t, r4.has_errors, r1.has_errors)

		n := min(len(r1.diags.items), len(r4.diags.items))
		for k in 0 ..< n {
			d1 := r1.diags.items[k]
			d4 := r4.diags.items[k]
			p1, _, _ := astro_original_source(r1.prog, d1.source_id)
			p4, _, _ := astro_original_source(r4.prog, d4.source_id)
			testing.expectf(t, p1 == p4, "round %d diag[%d]: path mismatch %q vs %q", round, k, p1, p4)
			testing.expectf(t, d1.code == d4.code, "round %d diag[%d]: code mismatch %v vs %v", round, k, d1.code, d4.code)
			testing.expectf(t, d1.severity == d4.severity, "round %d diag[%d]: severity mismatch", round, k)
			testing.expectf(t, d1.span == d4.span, "round %d diag[%d]: span mismatch %v vs %v", round, k, d1.span, d4.span)
			testing.expectf(t, d1.tag == d4.tag, "round %d diag[%d]: tag mismatch %q vs %q", round, k, d1.tag, d4.tag)
			testing.expectf(t, d1.expected == d4.expected, "round %d diag[%d]: expected mismatch", round, k)
			testing.expectf(t, d1.found == d4.found, "round %d diag[%d]: found mismatch", round, k)
		}
	}
}

// =============================================================================
// 5. P2-1: Reusable `host_scratch` Re-entrancy Under Growth + 40-Level DoS E2E
// =============================================================================

@(test)
test_redteam_05_nested_host_expr_scratch_reentrancy_and_dos :: proc(t: ^testing.T) {
	// Outer expression has 10 sibling Host_Expr nodes, and the first one contains an inner
	// expression with 16 sibling Host_Expr nodes -> forces `e.host_scratch` to reallocate
	// mid-iteration while outer frame `[base ..< end_idx)` is active! Under ASan, any slice
	// aliasing UAF would immediately crash here.
	src := `---
const flag = true;
const num: number = 1;
const str: string = "bad";
const items = [{ id: 1, sub: [{ v: "ok" }] }];
---
<div>
	{[
		<ul>{items.map((a) => (
			<li>{[
				<span>{a.id}</span>, <span>{a.id}</span>, <span>{a.id}</span>, <span>{a.id}</span>,
				<span>{a.id}</span>, <span>{a.id}</span>, <span>{a.id}</span>, <span>{a.id}</span>,
				<span>{a.id}</span>, <span>{a.id}</span>, <span>{a.id}</span>, <span>{a.id}</span>,
				<span>{a.sub.map((b) => <em>{b.v}</em>)}</span>,
			]}</li>
		))}</ul>,
		<p>{flag ? <b>{num}</b> : <i>{str}</i>}</p>,
		<p>3</p>, <p>4</p>, <p>5</p>, <p>6</p>, <p>7</p>, <p>8</p>, <p>9</p>, <p>10</p>,
	]}
</div>
`
	files := [1]program.Memory_File{
		{path = "/app/Reenter.astro", content = src},
	}
	roots := [1]string{"/app/Reenter.astro"}
	res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
	defer astro_check_result_destroy(&res)
	testing.expect(t, res.ok && !res.has_errors, "deeply nested + wide Host_Expr array must lower and check cleanly")

	// Also verify 40-level `{<div>{<div>...</div> + 1}</div> + 1}` completes fast E2E.
	sb, _ := strings.builder_make_len_cap(0, 2048, context.allocator)
	defer strings.builder_destroy(&sb)
	for _ in 0 ..< 40 {
		strings.write_string(&sb, "{<div>")
	}
	strings.write_string(&sb, "leaf")
	for _ in 0 ..< 40 {
		strings.write_string(&sb, "</div> + 1}")
	}
	dos_files := [1]program.Memory_File{
		{path = "/app/Dos40.astro", content = strings.to_string(sb)},
	}
	dos_roots := [1]string{"/app/Dos40.astro"}
	dos_res := check_astro_memory(dos_files[:], dos_roots[:], default_astro_check_options(), context.allocator)
	defer astro_check_result_destroy(&dos_res)
	testing.expect(t, dos_res.prog != nil, "depth-40 DoS input must finish E2E check cleanly")
}

// =============================================================================
// 6. Adversarial Mixed Multi-Host Pipeline (`astro_preprocess_hook` + `svelte_preprocess_hook`)
// =============================================================================

@(test)
test_redteam_06_mixed_astro_and_svelte_symmetric_hooks :: proc(t: ^testing.T) {
	astro_src := `---
import Counter from "./Counter.svelte";
const badCount: number = "oops";
void badCount;
---
<Counter count={1} />
`
	svelte_src := `<script lang="ts">
	interface Props { count: number; }
	let { count }: Props = $props();
	const sBad: string = count;
	void sBad;
</script>
<p>{count}</p>
`
	files := [2]program.Memory_File{
		{path = "/mix/Page.astro", content = astro_src},
		{path = "/mix/Counter.svelte", content = svelte_src},
	}
	roots := [2]string{"/mix/Page.astro", "/mix/Counter.svelte"}

	astro_ctx := Astro_Preprocess_Context{
		check_astro_directives = true,
		check_unused_css       = true,
		scratch_alloc          = context.allocator,
	}
	svelte_ctx := svelte_check.Svelte_Preprocess_Context{
		check_svelte_runes = true,
		check_unused_css   = true,
		scratch_alloc      = context.allocator,
	}

	exts := [2]string{".astro", ".svelte"}
	amb := [2]program.Memory_File{
		{path = ASTRO_PRELUDE_PATH, content = ASTRO_PRELUDE_DTS},
		{path = svelte_check.SVELTE5_PRELUDE_PATH, content = svelte_check.SVELTE5_PRELUDE_DTS},
	}
	hooks := [2]program.Preprocess_Hook{
		astro_preprocess_hook(&astro_ctx),
		svelte_check.svelte_preprocess_hook(&svelte_ctx),
	}

	cfg := program.default_load_config()
	cfg.extra_source_extensions = exts[:]
	cfg.extra_ambient_sources = amb[:]
	cfg.preprocessors = hooks[:]

	prog, _ := program.program_load_memory(files[:], roots[:], cfg, context.allocator)
	testing.expect(t, prog != nil, "mixed Astro+Svelte program must load")
	defer program.program_destroy(prog)

	raw_diags: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&raw_diags, diag.Bag_Options{unlimited = true}, context.allocator), nil)
	defer diag.bag_destroy(&raw_diags)

	_, _ = checker.check_program_parallel(prog, &raw_diags, checker.DEFAULT_CHECK_POOL_OPTIONS, context.allocator)

	saw_astro_err := false
	saw_svelte_err := false
	for d in raw_diags.items {
		if path, raw, ok := astro_original_source(prog, d.source_id); ok && path == "/mix/Page.astro" {
			if remapped, keep := astro_remap_diag(prog, d); keep && remapped.severity == .Error {
				snip := _rt_diag_slice(raw, remapped.span)
				if strings.contains(snip, "badCount") || strings.contains(snip, "oops") {
					saw_astro_err = true
				}
			}
		} else if spath, sraw, sok := svelte_check.svelte_original_source(prog, d.source_id); sok && spath == "/mix/Counter.svelte" {
			if remapped, keep := svelte_check.svelte_remap_diag(prog, d); keep && remapped.severity == .Error {
				snip := _rt_diag_slice(sraw, remapped.span)
				if strings.contains(snip, "sBad") || strings.contains(snip, "count") {
					saw_svelte_err = true
				}
			}
		}
	}
	testing.expect(t, saw_astro_err, "astro_remap_diag must remap .astro TS error to original offsets")
	testing.expect(t, saw_svelte_err, "svelte_remap_diag must remap .svelte TS error to original offsets")
}
