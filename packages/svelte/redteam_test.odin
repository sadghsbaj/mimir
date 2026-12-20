package mimir_svelte

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "mimir:arena"
import js_ast "mimir:ast"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_semantic "mimir_css:semantic"

@(private = "file")
_rt_parse_and_analyze :: proc(
	t: ^testing.T,
	ar: ^arena.Arena,
	src: string,
) -> (
	pres: Parse_Result,
	sres: Semantic_Result,
	pbag: diag.Diag_Bag,
	sbag: diag.Diag_Bag,
) {
	desc := source.Source_Descriptor{
		language    = .JavaScript,
		module_kind = .Module,
		host        = .Svelte,
		extension   = .Svelte,
		features    = {.Embedded_Script, .Svelte_Runes},
	}
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "Redteam.svelte", src, desc)
	testing.expect(t, sf_err == nil, "source.from_string failed")
	defer source.destroy(&sf)

	_ = diag.bag_init(&pbag, diag.Bag_Options{unlimited = true})
	_ = diag.bag_init(&sbag, diag.Bag_Options{unlimited = true})

	pres = parse(ar, &sf, &pbag, SVELTE_OPTIONS_DEFAULT)
	sres = analyze(ar, pres.doc, &sf, &sbag, SVELTE_SEMANTIC_OPTIONS_DEFAULT)
	return
}

@(test)
test_svelte_redteam_style_comment_and_string_close_tag :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect(t, arena.init(&ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}) == nil)
	defer arena.destroy(&ar)

	// CSS block comment and string literal containing `</style>` must NOT prematurely close `<style>`.
	src := `<div class="a"></div><script lang="ts">let n: number = 1;</script><style>/* </style> inside comment */ .a::after { content: "</style>"; color: red; }</style>`
	pres, sres, pbag, sbag := _rt_parse_and_analyze(t, &ar, src)
	defer diag.bag_destroy(&pbag)
	defer diag.bag_destroy(&sbag)

	testing.expectf(t, !pres.has_errors, "expected 0 parse errors, got %d", len(pbag.items))
	testing.expectf(t, !sres.has_errors, "expected 0 semantic errors, got %d", len(sbag.items))
	testing.expect(t, pres.doc != nil && pres.doc.is_ts, "prescan_has_typescript must detect <script lang='ts'> after style comments")
	testing.expect(t, pres.doc.style != nil && pres.doc.style.parsed, "<style> must parse cleanly")
	testing.expect_value(t, len(sres.model.unused_css), 0)
}

@(test)
test_svelte_redteam_type_alias_decl_tag_vs_expression :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect(t, arena.init(&ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}) == nil)
	defer arena.destroy(&ar)

	// `{type Foo = number}` is rejected as an unsupported template declaration tag (matching Svelte 5.61).
	{
		arena.reset(&ar)
		pres, _, pbag, sbag := _rt_parse_and_analyze(t, &ar, `<script lang="ts"></script>{type Foo = number}`)
		defer diag.bag_destroy(&pbag)
		defer diag.bag_destroy(&sbag)

		testing.expect(t, pres.has_errors, "{type Foo = number} must fail parsing")
		has_decl_code := false
		for d in pbag.items {
			if d.code == DIAG_H_SVELTE_INVALID_DECL_TAG {
				has_decl_code = true
				break
			}
		}
		testing.expect(t, has_decl_code, "expected DIAG_H_SVELTE_INVALID_DECL_TAG for {type Foo = number}")
	}

	// Valid expressions starting with identifier `type` must still parse cleanly!
	{
		arena.reset(&ar)
		pres, sres, pbag, sbag := _rt_parse_and_analyze(t, &ar, `<script lang="ts">const type = { name: "x" }; const obj = { x: 1 };</script><p>{type.name} {type in obj}</p>`)
		defer diag.bag_destroy(&pbag)
		defer diag.bag_destroy(&sbag)

		testing.expectf(t, !pres.has_errors, "expected 0 parse errors for valid `type` expressions, got %d", len(pbag.items))
		testing.expectf(t, !sres.has_errors, "expected 0 semantic errors, got %d", len(sbag.items))
	}
}

@(test)
test_svelte_redteam_fast_path_member_chain_and_literals :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect(t, arena.init(&ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}) == nil)
	defer arena.destroy(&ar)

	src := `<script lang="ts">const user = { profile: { name: "Ada" } };</script><p>{user.profile.name}</p><p>{true}</p><p>{false}</p><p>{null}</p>`
	pres, sres, pbag, sbag := _rt_parse_and_analyze(t, &ar, src)
	defer diag.bag_destroy(&pbag)
	defer diag.bag_destroy(&sbag)

	testing.expectf(t, !pres.has_errors, "expected 0 parse errors, got %d", len(pbag.items))
	testing.expectf(t, !sres.has_errors, "expected 0 semantic errors, got %d", len(sbag.items))

	// Verify AST shape of `{user.profile.name}` produced by the fast path.
	found_chain := false
	found_bool := 0
	found_null := false
	for child in pres.doc.children {
		el, ok := child.(^Element)
		if !ok || el == nil || len(el.children) != 1 {
			continue
		}
		et, is_et := el.children[0].(^Expression_Tag)
		if !is_et || et == nil {
			continue
		}
		#partial switch e in et.expr {
		case ^js_ast.Static_Member_Expr:
			if e.property.name == "name" {
				if inner, ok2 := e.object.(^js_ast.Static_Member_Expr); ok2 && inner.property.name == "profile" {
					if root, ok3 := inner.object.(^js_ast.Ident_Ref); ok3 && root.name == "user" {
						found_chain = true
					}
				}
			}
		case ^js_ast.Boolean_Literal:
			found_bool += 1
		case ^js_ast.Null_Literal:
			found_null = true
		}
	}
	testing.expect(t, found_chain, "expected Static_Member_Expr chain user.profile.name")
	testing.expect_value(t, found_bool, 2)
	testing.expect(t, found_null, "expected Null_Literal for {null}")
}

@(test)
test_svelte_redteam_large_template_unused_css_no_false_negative :: proc(t: ^testing.T) {
	// Regression: templates with >16,384 elements previously exhausted MAX_SELECTOR_MATCH_STEPS
	// and falsely marked `.never-used` as matched.
	sb, _ := strings.builder_make_len_cap(0, 260 * 1024)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "<div>")
	for _ in 0 ..< 17000 {
		strings.write_string(&sb, "<span>x</span>")
	}
	strings.write_string(&sb, "</div><style>span { color: red; } .never-used { color: blue; }</style>")

	ar: arena.Arena
	testing.expect(t, arena.init(&ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 32 * mem.Megabyte}) == nil)
	defer arena.destroy(&ar)

	pres, sres, pbag, sbag := _rt_parse_and_analyze(t, &ar, strings.to_string(sb))
	defer diag.bag_destroy(&pbag)
	defer diag.bag_destroy(&sbag)

	testing.expect(t, !pres.has_errors, "large template must parse cleanly")
	testing.expect(t, sres.model != nil, "semantic model must be non-nil")
	testing.expect_value(t, len(sres.model.unused_css), 1)
}

@(test)
test_svelte_stray_closing_tag_dos_and_max_recoveries :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect(t, arena.init(&ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 8 * mem.Megabyte}) == nil)
	defer arena.destroy(&ar)

	has_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code) -> int {
		count := 0
		for d in bag.items {
			if d.code == code {
				count += 1
			}
		}
		return count
	}

	// 1. max_recoveries enforced on stray closing tags (emits DIAG_H_SVELTE_RECOVERY_LIMIT once and stops cleanly).
	{
		arena.reset(&ar)
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&ar)), mem.Allocator_Error.None)
		opts := SVELTE_OPTIONS_DEFAULT
		opts.max_recoveries = 3
		res := parse_string(&ar, "</a></b></c></d></e></f></g>", &bag, opts)
		testing.expect_value(t, res.has_errors, true)
		testing.expect_value(t, res.oom_hit, false)
		testing.expect_value(t, has_code(&bag, DIAG_H_SVELTE_RECOVERY_LIMIT), 1)
		testing.expect_value(t, has_code(&bag, DIAG_H_SVELTE_STRAY_END_TAG), 3)
	}

	// 2. max_recoveries enforced on stray block closes and malformed embedded expressions.
	{
		arena.reset(&ar)
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&ar)), mem.Allocator_Error.None)
		opts := SVELTE_OPTIONS_DEFAULT
		opts.max_recoveries = 2
		res := parse_string(&ar, "{/if}{:else}{/each}{/await}", &bag, opts)
		testing.expect_value(t, res.has_errors, true)
		testing.expect_value(t, has_code(&bag, DIAG_H_SVELTE_RECOVERY_LIMIT), 1)
	}

	// 3. O(N*D) stray-closing-tag DoS regression: 500 nested <div> + 20,000 stray </span> tags.
	// With max_recoveries raised above 20,000 so every stray tag is checked, O(1) bucket filter keeps it linear.
	{
		sb, _ := strings.builder_make_len_cap(0, 160 * 1024, context.allocator)
		defer strings.builder_destroy(&sb)
		for _ in 0 ..< 500 {
			strings.write_string(&sb, "<div>")
		}
		for _ in 0 ..< 20000 {
			strings.write_string(&sb, "</span>")
		}
		for _ in 0 ..< 500 {
			strings.write_string(&sb, "</div>")
		}
		src := strings.to_string(sb)

		arena.reset(&ar)
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, diag.Bag_Options{max_diagnostics = 128}, arena.allocator(&ar)), mem.Allocator_Error.None)
		opts := SVELTE_OPTIONS_DEFAULT
		opts.max_depth = 600
		opts.max_recoveries = 25000

		t0 := time.now()
		res := parse_string(&ar, src, &bag, opts)
		elapsed_ms := time.duration_milliseconds(time.since(t0))

		testing.expect_value(t, res.has_errors, true)
		testing.expect_value(t, res.oom_hit, false)
		testing.expectf(t, elapsed_ms < 250.0, "500 nested divs + 20k stray </span> took %.2f ms (expected O(N) linear time)", elapsed_ms)

		// Also verify default max_recoveries (64) stops immediately and emits RECOVERY_LIMIT.
		arena.reset(&ar)
		bag2: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag2, {}, arena.allocator(&ar)), mem.Allocator_Error.None)
		opts_def := SVELTE_OPTIONS_DEFAULT
		opts_def.max_depth = 600
		res2 := parse_string(&ar, src, &bag2, opts_def)
		testing.expect_value(t, res2.has_errors, true)
		testing.expect_value(t, has_code(&bag2, DIAG_H_SVELTE_RECOVERY_LIMIT), 1)
	}

	// 4. Seen_Attrs overflow (>16 attributes) detects duplicates cleanly across inline -> map transition.
	{
		arena.reset(&ar)
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&ar)), mem.Allocator_Error.None)
		src := `<div a0="0" a1="1" a2="2" a3="3" a4="4" a5="5" a6="6" a7="7" a8="8" a9="9" a10="10" a11="11" a12="12" a13="13" a14="14" a15="15" a16="16" a17="17" a3="dup"></div>`
		res := parse_string(&ar, src, &bag, SVELTE_OPTIONS_DEFAULT)
		testing.expect_value(t, res.has_errors, true)
		testing.expect_value(t, res.oom_hit, false)
		testing.expect_value(t, has_code(&bag, DIAG_H_SVELTE_DUPLICATE_ATTR), 1)
	}
}

@(test)
test_svelte_analyze_and_match_scoped_css_tight_arena_oom_sweep :: proc(t: ^testing.T) {
	// Build a rich Svelte component with runes, blocks, and many CSS rules so analyze + match_scoped_css
	// allocate non-trivially and cleanly hit OOM across tight Static_VM arena sizes.
	sb, _ := strings.builder_make_len_cap(0, 24 * 1024, context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, `<script lang="ts">
let count = $state(0);
let doubled = $derived(count * 2);
let { title, items }: { title: string; items: number[] } = $props();
</script>
<main class="root" id="app">
<h1>{title} {count} {doubled}</h1>
{#each items as item, idx (item)}
	<section class="card item-{idx}"><p class="label">{item}</p><button onclick={() => count += 1}>+</button></section>
{/each}
`)
	for i in 0 ..< 80 {
		strings.write_string(&sb, `<div class="row"><span class="cell">v</span><a class="lnk" href="/x">go</a></div>`)
		_ = i
	}
	strings.write_string(&sb, `</main><style>`)
	for i in 0 ..< 120 {
		strings.write_string(&sb, `.root .card .label { color: red; } .unused-sel-`)
		strings.write_int(&sb, i)
		strings.write_string(&sb, ` > span.missing { color: blue; } `)
	}
	strings.write_string(&sb, `</style>`)
	src := strings.to_string(sb)

	// Parse document + CSS semantic model once in a generous arena.
	doc_arena: arena.Arena
	testing.expect(t, arena.init(&doc_arena, arena.Arena_Options{mode = .Growing_VM, reserve_size = 8 * mem.Megabyte}) == nil)
	defer arena.destroy(&doc_arena)

	desc := source.Source_Descriptor{
		language    = .JavaScript,
		module_kind = .Module,
		host        = .Svelte,
		extension   = .Svelte,
		features    = {.Embedded_Script, .Svelte_Runes},
	}
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "OomSem.svelte", src, desc)
	testing.expect(t, sf_err == nil)
	defer source.destroy(&sf)

	pbag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&pbag, {}, context.allocator) == .None)
	defer diag.bag_destroy(&pbag)

	pres := parse(&doc_arena, &sf, &pbag, SVELTE_OPTIONS_DEFAULT)
	testing.expect(t, pres.doc != nil && !pres.has_errors && !pres.oom_hit)
	testing.expect(t, pres.doc.style != nil && pres.doc.style.parsed && pres.doc.style.parse.sheet != nil)

	css_sem_res := css_semantic.analyze(&doc_arena, pres.doc.style.parse.sheet, &sf, nil)
	testing.expect(t, css_sem_res.sem != nil)

	arena_sizes := [4]uint{
		4 * mem.Kilobyte,
		8 * mem.Kilobyte,
		16 * mem.Kilobyte,
		32 * mem.Kilobyte,
	}

	for sz in arena_sizes {
		// A. Tight-arena sweep on `analyze`.
		{
			fixed: arena.Arena
			testing.expect(t, arena.init(&fixed, arena.Arena_Options{
				mode         = .Static_VM,
				reserve_size = sz,
				commit_size  = sz,
			}) == nil)
			defer arena.destroy(&fixed)

			sbag: diag.Diag_Bag
			testing.expect(t, diag.bag_init(&sbag, {}, context.allocator) == .None)
			defer diag.bag_destroy(&sbag)

			prev_alloc := context.allocator
			context.allocator = runtime.panic_allocator()
			sres := analyze(&fixed, pres.doc, &sf, &sbag, SVELTE_SEMANTIC_OPTIONS_DEFAULT)
			context.allocator = prev_alloc

			testing.expectf(t, fixed.temp_count == 0, "analyze Static_VM(%d) leaked temp scope", sz)
			testing.expectf(t, sres.oom_hit || sres.model != nil, "analyze Static_VM(%d) must either succeed or flag oom_hit", sz)
		}

		// B. Tight-arena sweep on `match_scoped_css`.
		{
			fixed: arena.Arena
			testing.expect(t, arena.init(&fixed, arena.Arena_Options{
				mode         = .Static_VM,
				reserve_size = sz,
				commit_size  = sz,
			}) == nil)
			defer arena.destroy(&fixed)

			mbag: diag.Diag_Bag
			testing.expect(t, diag.bag_init(&mbag, {}, context.allocator) == .None)
			defer diag.bag_destroy(&mbag)

			prev_alloc := context.allocator
			context.allocator = runtime.panic_allocator()
			mres := match_scoped_css(&fixed, pres.doc, css_sem_res.sem, &mbag, CSS_MATCH_OPTIONS_DEFAULT)
			context.allocator = prev_alloc

			testing.expectf(t, fixed.temp_count == 0, "match_scoped_css Static_VM(%d) leaked temp scope", sz)
			testing.expectf(t, mres.oom_hit || mres.total_checked > 0, "match_scoped_css Static_VM(%d) must either succeed or flag oom_hit", sz)
		}
	}
}
