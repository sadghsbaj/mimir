package mimir_svelte

import "base:runtime"
import "core:log"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "mimir:arena"
import js_ast "mimir:ast"
import "mimir:diag"
import sp "mimir:span"

// =============================================================================
// Path Discovery & AST Invariant Verifier
// =============================================================================

@(private = "file")
Fixture_Entry :: struct {
	fullpath: string,
	relpath:  string,
}

@(private = "file")
find_reference_dir :: proc(suffix: string, allocator: mem.Allocator) -> (string, bool) {
	prefixes := [4]string{
		"references/",
		"../../references/",
		"../../../references/",
		"../../../../references/",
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
collect_svelte_fixtures :: proc(
	cur_dir: string,
	rel_prefix: string,
	out: ^[dynamic]Fixture_Entry,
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
			child_rel := strings.clone(fi.name, allocator) if len(rel_prefix) == 0 else strings.concatenate({rel_prefix, "/", fi.name}, allocator)
			defer delete(child_rel, allocator)
			collect_svelte_fixtures(fi.fullpath, child_rel, out, allocator)
			continue
		}
		if fi.type != .Regular || !strings.has_suffix(fi.name, ".svelte") {
			continue
		}
		rel := strings.clone(fi.name, allocator) if len(rel_prefix) == 0 else strings.concatenate({rel_prefix, "/", fi.name}, allocator)
		append(out, Fixture_Entry{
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
verify_svelte_ast_invariants :: proc(t: ^testing.T, doc: ^Document, src_len: int, label: string) -> bool {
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
					testing.expectf(c.t, false, "[%s] invalid span [%d, %d) > %d (kind=%v)", c.label, s.start, s.end, c.max_off, fast_hdr.kind)
				}
			}

			// Validate Attr_Item spans on tag-bearing nodes.
			attrs: []Attr_Item
			#partial switch n in node {
			case ^Element:
				if n != nil { attrs = n.attrs }
			case ^Component:
				if n != nil { attrs = n.attrs }
			case ^Svelte_Element:
				if n != nil { attrs = n.attrs }
			case ^Slot_Element:
				if n != nil { attrs = n.attrs }
			}
			for item in attrs {
				as := attr_item_span(item)
				if !sp.is_valid(as) || as.start > as.end || as.end > c.max_off {
					c.violations += 1
					if c.violations <= 5 {
						testing.expectf(c.t, false, "[%s] invalid attr span [%d, %d) > %d", c.label, as.start, as.end, c.max_off)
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

// =============================================================================
// 1. Diag Partition & 16-Byte Raw_Ptr_Union / MIMIR_SAFE_AST_HEADER Parity
// =============================================================================

@(test)
test_diag_partition_and_ast_header_parity :: proc(t: ^testing.T) {
	testing.expect(t, !is_svelte_diag_code(diag.Diag_Code(4999)))
	testing.expect(t, is_svelte_diag_code(SVELTE_DIAG_CODE_MIN))
	testing.expect(t, is_svelte_diag_code(DIAG_H_SVELTE_INVALID_DECL_TAG))
	testing.expect(t, is_svelte_diag_code(DIAG_H_SVELTE_RUNE_INVALID_USAGE))
	testing.expect(t, is_svelte_diag_code(DIAG_H_SVELTE_CSS_UNUSED_SELECTOR))
	testing.expect(t, is_svelte_diag_code(SVELTE_DIAG_CODE_MAX))
	testing.expect(t, !is_svelte_diag_code(diag.Diag_Code(5300)))

	doc := Document{header = Node_Header{span = sp.from_bounds(0, 100), id = 0, kind = .Document}}
	sc  := Script_Block{header = Node_Header{span = sp.from_bounds(0, 20), id = 1, kind = .Script_Block}}
	st  := Style_Block{header = Node_Header{span = sp.from_bounds(20, 40), id = 2, kind = .Style_Block}}
	el  := Element{header = Node_Header{span = sp.from_bounds(40, 50), id = 3, kind = .Element}}
	cp  := Component{header = Node_Header{span = sp.from_bounds(50, 60), id = 4, kind = .Component}}
	se  := Svelte_Element{header = Node_Header{span = sp.from_bounds(60, 70), id = 5, kind = .Svelte_Element}}
	sl  := Slot_Element{header = Node_Header{span = sp.from_bounds(70, 75), id = 6, kind = .Slot_Element}}
	tx  := Text{header = Node_Header{span = sp.from_bounds(75, 76), id = 7, kind = .Text}}
	cm  := Comment{header = Node_Header{span = sp.from_bounds(76, 77), id = 8, kind = .Comment}}
	et  := Expression_Tag{header = Node_Header{span = sp.from_bounds(77, 78), id = 9, kind = .Expression_Tag}}
	ht  := Html_Tag{header = Node_Header{span = sp.from_bounds(78, 79), id = 10, kind = .Html_Tag}}
	ct  := Const_Tag{header = Node_Header{span = sp.from_bounds(79, 80), id = 11, kind = .Const_Tag}}
	lt  := Let_Tag{header = Node_Header{span = sp.from_bounds(80, 81), id = 12, kind = .Let_Tag}}
	rt  := Render_Tag{header = Node_Header{span = sp.from_bounds(81, 82), id = 13, kind = .Render_Tag}}
	dt  := Debug_Tag{header = Node_Header{span = sp.from_bounds(82, 83), id = 14, kind = .Debug_Tag}}
	at  := Attach_Tag{header = Node_Header{span = sp.from_bounds(83, 84), id = 15, kind = .Attach_Tag}}
	ib  := If_Block{header = Node_Header{span = sp.from_bounds(84, 85), id = 16, kind = .If_Block}}
	eb  := Each_Block{header = Node_Header{span = sp.from_bounds(85, 86), id = 17, kind = .Each_Block}}
	ab  := Await_Block{header = Node_Header{span = sp.from_bounds(86, 87), id = 18, kind = .Await_Block}}
	kb  := Key_Block{header = Node_Header{span = sp.from_bounds(87, 88), id = 19, kind = .Key_Block}}
	sb  := Snippet_Block{header = Node_Header{span = sp.from_bounds(88, 89), id = 20, kind = .Snippet_Block}}
	bg  := Bogus{header = Node_Header{span = sp.from_bounds(89, 90), id = 21, kind = .Bogus}}

	all_nodes := [?]Node{
		nil,
		(^Element)(nil),
		&doc, &sc, &st, &el, &cp, &se, &sl, &tx, &cm,
		&et, &ht, &ct, &lt, &rt, &dt, &at,
		&ib, &eb, &ab, &kb, &sb, &bg,
	}

	for n in all_nodes {
		testing.expect_value(t, node_header(n), _node_header_safe(n))
	}
	testing.expect_value(t, node_kind(nil), Node_Kind.Invalid)
	testing.expect_value(t, node_id(nil), NODE_ID_NONE)
	testing.expect_value(t, node_span(nil), sp.SPAN_NONE)
	testing.expect_value(t, node_kind((^Element)(nil)), Node_Kind.Invalid)
	testing.expect_value(t, node_kind(&sb), Node_Kind.Snippet_Block)
	testing.expect_value(t, node_id(&bg), Node_Id(21))
}

// =============================================================================
// 2. Svelte 5.61.1 Modern Features Unit Suite (2025–2026)
// =============================================================================

@(test)
test_svelte_5_61_modern_features :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&ar)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&ar)), mem.Allocator_Error.None)

	// 2.1 Inline `{const ...}` & `{let ...}` (5.56) vs legacy `{@const ...}` vs `{const_ident}` / `{let_ident}`
	{
		src := `{const a = 1, b = a + 2}{let count = $state(0)}{const_ident}{let_ident}{#each items as x}{@const y = x * 2}{y}{/each}`
		res := parse_string(&ar, src, &bag)
		testing.expect(t, res.doc != nil && !res.has_errors && len(bag.items) == 0)
		testing.expect(t, verify_svelte_ast_invariants(t, res.doc, len(src), "decl_tags"))

		testing.expect_value(t, len(res.doc.children), 5)
		c_tag, ok_c := res.doc.children[0].(^Const_Tag)
		testing.expect(t, ok_c && c_tag != nil && !c_tag.is_legacy_at_const && c_tag.decl != nil)
		l_tag, ok_l := res.doc.children[1].(^Let_Tag)
		testing.expect(t, ok_l && l_tag != nil && l_tag.decl != nil)
		_, ok_e1 := res.doc.children[2].(^Expression_Tag)
		_, ok_e2 := res.doc.children[3].(^Expression_Tag)
		testing.expect(t, ok_e1 && ok_e2)

		each_b, ok_each := res.doc.children[4].(^Each_Block)
		testing.expect(t, ok_each && each_b != nil && len(each_b.body) >= 1)
		legacy_c, ok_lc := each_b.body[0].(^Const_Tag)
		testing.expect(t, ok_lc && legacy_c != nil && legacy_c.is_legacy_at_const && legacy_c.decl != nil)
	}

	// 2.2 `{@attach ...}` (5.29), clsx `class={{...}}` / `class={[...]}` (5.16), function bindings `bind:value={get, set}` (5.9)
	{
		arena.reset(&ar)
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&ar)), mem.Allocator_Error.None)

		src := `<div {@attach tooltip(text)} class={{ active, disabled: false }} style="color: red; padding: 4px"></div>` +
			`<span class={[base, active && 'on']}></span>` +
			`<input bind:value={() => val, (v) => val = v} />`
		res := parse_string(&ar, src, &bag)
		testing.expect(t, res.doc != nil && !res.has_errors && len(bag.items) == 0)
		testing.expect(t, verify_svelte_ast_invariants(t, res.doc, len(src), "attach_clsx_bind"))

		div_el := res.doc.children[0].(^Element)
		_, is_att := div_el.attrs[0].(^Attach_Tag)
		testing.expect(t, is_att)
		cls_obj := div_el.attrs[1].(^Attribute)
		testing.expect(t, cls_obj.needs_clsx)
		style_attr := div_el.attrs[2].(^Attribute)
		testing.expect(t, style_attr.has_inline_css && !style_attr.inline_style.has_errors && style_attr.inline_style.sheet != nil)

		span_el := res.doc.children[1].(^Element)
		cls_arr := span_el.attrs[0].(^Attribute)
		testing.expect(t, cls_arr.needs_clsx)

		inp_el := res.doc.children[2].(^Element)
		bind_d := inp_el.attrs[0].(^Directive)
		testing.expect_value(t, bind_d.kind, Directive_Kind.Bind)
		_, is_seq := bind_d.expr.(^js_ast.Sequence_Expr)
		testing.expect(t, is_seq)
	}

	// 2.3 Async Svelte (5.36+): `await` in script, expression tag, attribute, and `{const ...}`
	{
		arena.reset(&ar)
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&ar)), mem.Allocator_Error.None)

		src := `<script lang="ts">
			const user = await fetchUser();
			const total = $derived(await computeTotal(user.id));
		</script>
		{const profile = await loadProfile(user.id)}
		<img src={await getAvatar(profile)} alt={await getLabel()} />
		<p>{await formatName(profile)}</p>`
		res := parse_string(&ar, src, &bag)
		testing.expect(t, res.doc != nil && !res.has_errors && len(bag.items) == 0)
		testing.expect(t, res.doc.is_ts && res.doc.instance_script != nil && res.doc.instance_script.parsed)
		testing.expect(t, verify_svelte_ast_invariants(t, res.doc, len(src), "async_svelte"))
	}

	// 2.4 Generic snippets + late `<script lang="ts">` (after template!) + `generics="..."`
	{
		arena.reset(&ar)
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&ar)), mem.Allocator_Error.None)

		src := `{#snippet list<T extends { id: string }>(items: T[])}
			{#each items as item: T (item.id)}
				<li>{item.id}</li>
			{/each}
		{/snippet}
		{@render list(rows)}
		<script lang="ts" generics="T extends Record<string, unknown>, U = string">
			let { rows }: { rows: { id: string }[] } = $props();
		</script>`
		res := parse_string(&ar, src, &bag)
		testing.expect(t, res.doc != nil && !res.has_errors && len(bag.items) == 0)
		testing.expect(t, res.doc.is_ts)
		testing.expect(t, res.doc.instance_script != nil && res.doc.instance_script.generics != nil)
		testing.expect_value(t, len(res.doc.instance_script.generics.params), 2)

		snips, serr := find_snippets(res.doc, arena.allocator(&ar))
		testing.expect_value(t, serr, mem.Allocator_Error.None)
		testing.expect_value(t, len(snips), 1)
		testing.expect_value(t, snips[0].name, "list")
		testing.expect(t, snips[0].type_params != nil && len(snips[0].type_params.params) == 1)
		testing.expect(t, verify_svelte_ast_invariants(t, res.doc, len(src), "late_ts_generic_snippet"))
	}

	// 2.5 DSD `<template shadowrootmode="open"><slot>` vs legacy `<slot>`, `<svelte:boundary>`, `<svelte:options customRenderer=...>`
	{
		arena.reset(&ar)
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&ar)), mem.Allocator_Error.None)

		src := `<svelte:options customRenderer="./my-renderer.js" runes={true} />` +
			`<svelte:boundary onerror={handleErr}>{#snippet pending()}<p>Loading</p>{/snippet}<p>Body</p></svelte:boundary>` +
			`<template shadowrootmode="open"><p><slot name="a"></slot></p></template>` +
			`<slot name="legacy"></slot>`
		res := parse_string(&ar, src, &bag)
		testing.expect(t, res.doc != nil && !res.has_errors && len(bag.items) == 0)
		testing.expect(t, verify_svelte_ast_invariants(t, res.doc, len(src), "dsd_boundary_options"))

		opt_el := res.doc.children[0].(^Svelte_Element)
		testing.expect_value(t, opt_el.element_kind, Svelte_Element_Kind.Options)
		bnd_el := res.doc.children[1].(^Svelte_Element)
		testing.expect_value(t, bnd_el.element_kind, Svelte_Element_Kind.Boundary)

		// DSD `<slot>` must be `^Element` with `.Dsd_Slot` flag!
		tpl_el := res.doc.children[2].(^Element)
		dsd_slot, is_elem := tpl_el.children[0].(^Element).children[0].(^Element)
		testing.expect(t, is_elem && dsd_slot != nil && dsd_slot.lower_tag_name == "slot" && .Dsd_Slot in dsd_slot.flags)

		// Outside DSD, `<slot>` must be `^Slot_Element`!
		leg_slot, is_slot := res.doc.children[3].(^Slot_Element)
		testing.expect(t, is_slot && leg_slot != nil)
	}

	// 2.6 Opening-tag JS comments, UTF-8 BOM, query helpers (zero leaks with context.allocator)
	{
		arena.reset(&ar)
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&ar)), mem.Allocator_Error.None)

		src := "\xEF\xBB\xBF<Widget.Header // line comment\n /* block */ on:click|preventDefault={go} /><p>Hi</p>"
		res := parse_string(&ar, src, &bag)
		testing.expect(t, res.doc != nil && !res.has_errors && len(bag.items) == 0)
		testing.expect(t, verify_svelte_ast_invariants(t, res.doc, len(src), "bom_comments_queries"))

		comps, cerr := find_components(res.doc, context.allocator)
		defer delete(comps, context.allocator)
		testing.expect_value(t, cerr, mem.Allocator_Error.None)
		testing.expect_value(t, len(comps), 1)
		testing.expect_value(t, comps[0].name, "Widget.Header")
		testing.expect(t, comps[0].is_member_expr && len(comps[0].name_parts) == 2)

		dirs, derr := find_directives(res.doc, context.allocator, Directive_Kind.On)
		defer delete(dirs, context.allocator)
		testing.expect_value(t, derr, mem.Allocator_Error.None)
		testing.expect_value(t, len(dirs), 1)
		testing.expect_value(t, dirs[0].directive.name, "click")
		testing.expect_value(t, len(dirs[0].directive.modifiers), 1)

		elems, eerr := find_elements(res.doc, context.allocator, "p")
		defer delete(elems, context.allocator)
		testing.expect_value(t, eerr, mem.Allocator_Error.None)
		testing.expect_value(t, len(elems), 1)

		// Zero-match queries must return nil with zero allocations leaked.
		no_snips, nserr := find_snippets(res.doc, context.allocator, "missing")
		testing.expect_value(t, nserr, mem.Allocator_Error.None)
		testing.expect(t, no_snips == nil)
	}

	// 2.7 All 4 `{#await}` forms, `{#key}`, `{#each}` TS `as` + index-only + fallback, all 10 directives & `<svelte:*>`
	{
		arena.reset(&ar)
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&ar)), mem.Allocator_Error.None)

		src := `<script lang="ts">
			type Row = { id: number };
		</script>
		<svelte:head><title>{pageTitle}</title></svelte:head>
		<svelte:window onkeydown={onKey} />
		<svelte:document onvisibilitychange={onVis} />
		<svelte:body use:track />
		<svelte:element this={tagName} bind:this={elRef} class:active style:color|important="red" transition:fade|global={{ duration: 150 }} in:fly out:slide animate:flip let:item>
			{#await p1}loading{:then { id }: Row}{id}{:catch err: Error}{err.message}{/await}
			{#await p2 then val}{val}{/await}
			{#await p3 catch err}{err}{/await}
			{#await p4}pending{/await}
			{#key k}
				{#each items as Row[] as row, idx (row.id)}{row.id}:{idx}{:else}empty{/each}
				{#each { length: 3 }, i}<span>{i}</span>{/each}
			{/key}
		</svelte:element>
		<svelte:component this={DynComp} --accent="teal" />
		<svelte:fragment></svelte:fragment>
		<svelte:self />
		<textarea>Hello {name} &amp; &NotEqualTilde;</textarea>
		<div a=/></div>`
		res := parse_string(&ar, src, &bag)
		testing.expect(t, res.doc != nil && !res.has_errors && len(bag.items) == 0)
		testing.expect(t, verify_svelte_ast_invariants(t, res.doc, len(src), "full_grammar_matrix"))

		// Verify `<svelte:element>` extracted `this={tagName}`.
		found_svelte_el := false
		for ch in res.doc.children {
			if se, ok := ch.(^Svelte_Element); ok && se != nil && se.element_kind == .Element {
				found_svelte_el = true
				testing.expect(t, se.tag_expr != nil && sp.is_valid(se.tag_expr_span))
			}
		}
		testing.expect(t, found_svelte_el)

		// Verify all directives found on `<svelte:element>` + `<svelte:body>`.
		all_dirs, derr := find_directives(res.doc, arena.allocator(&ar))
		testing.expect_value(t, derr, mem.Allocator_Error.None)
		testing.expect_value(t, len(all_dirs), 9)

		// Verify 2-codepoint WHATWG HTML entity `&NotEqualTilde;` decoded inside `<textarea>`.
		tas, taerr := find_elements(res.doc, arena.allocator(&ar), "textarea")
		testing.expect_value(t, taerr, mem.Allocator_Error.None)
		testing.expect_value(t, len(tas), 1)
		last_txt := tas[0].children[len(tas[0].children) - 1].(^Text)
		testing.expect(t, .Has_Entities in last_txt.flags)
		testing.expect(t, strings.contains(last_txt.value, "\u2242\u0338"))

		// Verify `<div a=/>` parsed `a` with text value `"/"` (not self-closing).
		divs, diverr := find_elements(res.doc, arena.allocator(&ar), "div")
		testing.expect_value(t, diverr, mem.Allocator_Error.None)
		testing.expect_value(t, len(divs), 1)
		a_attr, has_a := attr_get(divs[0].attrs, "a")
		testing.expect(t, has_a && a_attr != nil && len(a_attr.parts) == 1)
		testing.expect_value(t, a_attr.parts[0].(^Text).value, "/")
	}

	// 2.8 Error diagnostics: duplicate script/style, reserved script attr, unknown `<svelte:foo>`, `{#if}` in `<textarea>`
	{
		arena.reset(&ar)
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&ar)), mem.Allocator_Error.None)

		src := `<script server></script><script></script><style></style><style></style><svelte:bogus /><textarea>{#if x}{/if}</textarea>`
		res := parse_string(&ar, src, &bag)
		testing.expect(t, res.doc != nil && res.has_errors && !res.oom_hit)
		testing.expect_value(t, len(res.doc.extra_scripts), 1)
		testing.expect_value(t, len(res.doc.extra_styles), 1)
		testing.expect(t, len(bag.items) >= 5)
		testing.expect(t, verify_svelte_ast_invariants(t, res.doc, len(src), "svelte_error_cases"))
	}
}

// =============================================================================
// 3. Explicit Allocator (`runtime.panic_allocator()`) & 4 KiB `.Static_VM` OOM Guard
// =============================================================================

@(test)
test_explicit_allocator_and_4k_static_vm_oom :: proc(t: ^testing.T) {
	// 3.1 Prove zero implicit context.allocator usage during parsing & walking.
	{
		ar: arena.Arena
		testing.expect_value(t, arena.init(&ar, arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = 2 * mem.Megabyte,
			commit_size  = 128 * mem.Kilobyte,
		}), nil)
		defer arena.destroy(&ar)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&ar)), mem.Allocator_Error.None)

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		defer { context.allocator = prev_alloc }

		src := `<script lang="ts">let count: number = $state(0);</script><button onclick={() => count += 1}>{count}</button><style>button { color: blue; }</style>`
		res := parse_string(&ar, src, &bag)
		testing.expect(t, res.doc != nil && !res.has_errors && !res.oom_hit)

		count_nodes := 0
		v := Visitor{
			user_data = &count_nodes,
			enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
				_ = node
				_ = depth
				(^int)(v.user_data)^ += 1
				return .Continue
			},
		}
		walk_document(res.doc, &v)
		testing.expect(t, count_nodes >= 5)
	}

	// 3.2 4 KiB `.Static_VM` OOM test: must set `oom_hit`, emit `DIAG_X_ENGINE_OOM`, never crash or leak.
	{
		small_ar: arena.Arena
		testing.expect_value(t, arena.init(&small_ar, arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = 4 * mem.Kilobyte,
			commit_size  = 4 * mem.Kilobyte,
		}), nil)
		defer arena.destroy(&small_ar)

		diag_ar: arena.Arena
		testing.expect_value(t, arena.init(&diag_ar, arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = 256 * mem.Kilobyte,
			commit_size  = 64 * mem.Kilobyte,
		}), nil)
		defer arena.destroy(&diag_ar)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&diag_ar)), mem.Allocator_Error.None)

		// Build a large Svelte template that exceeds a 4 KiB Static_VM arena.
		sb, sb_err := strings.builder_make_len_cap(0, 8192, arena.allocator(&diag_ar))
		testing.expect_value(t, sb_err, mem.Allocator_Error.None)
		for _ in 0 ..< 250 {
			strings.write_string(&sb, `<div class="item" data-x="1"><span>{value}</span></div>`)
		}
		big_src := strings.to_string(sb)

		res := parse_string(&small_ar, big_src, &bag)
		testing.expect(t, res.oom_hit)
		testing.expect(t, res.has_errors)

		found_oom_diag := false
		for d in bag.items {
			if d.code == diag.DIAG_X_ENGINE_OOM {
				found_oom_diag = true
				break
			}
		}
		testing.expect(t, found_oom_diag)
	}
}

// =============================================================================
// 4. Official `svelte@5.61.1` `parser-modern/samples/` Conformance (32 Samples)
// =============================================================================

@(test)
test_svelte_5_61_parser_modern_conformance :: proc(t: ^testing.T) {
	scratch_ar: arena.Arena
	testing.expect_value(t, arena.init(&scratch_ar, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 8 * mem.Megabyte,
		commit_size  = 512 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&scratch_ar)
	sa := arena.allocator(&scratch_ar)

	samples_dir, found := find_reference_dir("svelte/packages/svelte/tests/parser-modern/samples", sa)
	if !found {
		log.info("references/svelte parser-modern/samples not present; skipping Svelte 5.61.1 conformance")
		return
	}

	entries, derr := os.read_all_directory_by_path(samples_dir, sa)
	testing.expect_value(t, derr, nil)
	if derr != nil {
		return
	}
	defer os.file_info_slice_delete(entries, sa)

	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})

	parse_ar: arena.Arena
	testing.expect_value(t, arena.init(&parse_ar, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&parse_ar)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, sa), mem.Allocator_Error.None)

	total := 0
	passed := 0
	failed := 0

	for fi in entries {
		if fi.type != .Directory {
			continue
		}
		input_path := strings.concatenate({fi.fullpath, "/input.svelte"}, sa)
		if !os.exists(input_path) {
			continue
		}
		total += 1
		arena.reset(&parse_ar)
		diag.bag_reset(&bag)

		raw, rerr := os.read_entire_file(input_path, arena.allocator(&parse_ar))
		if rerr != nil {
			failed += 1
			log.errorf("[svelte-5.61] failed reading %s: %v", fi.name, rerr)
			continue
		}

		is_loose := strings.has_prefix(fi.name, "loose-")
		opts := default_options(loose = is_loose)
		res := parse_string(&parse_ar, string(raw), &bag, opts)
		inv_ok := verify_svelte_ast_invariants(t, res.doc, len(raw), fi.name)

		if res.doc != nil && !res.oom_hit && !res.has_errors && len(bag.items) == 0 && inv_ok {
			passed += 1
		} else if fi.name == "css-nth-syntax" && res.doc != nil && !res.oom_hit && inv_ok &&
			len(bag.items) == 1 && bag.items[0].tag == "invalid_an_plus_b" &&
			res.doc.style != nil && res.doc.style.parsed && res.doc.style.parse.sheet != nil {
			// `css-nth-syntax` includes `h1:nth-child(p)` which is invalid per W3C CSS Selectors Level 4;
			// Svelte template has 0 errors and mimir_css:parser accurately reports `invalid_an_plus_b` while recovering all rules.
			passed += 1
		} else {
			failed += 1
			log.errorf(
				"[svelte-5.61] FAIL %s (loose=%v): has_errors=%v oom=%v diags=%d first=%s (%s)",
				fi.name,
				is_loose,
				res.has_errors,
				res.oom_hit,
				len(bag.items),
				bag.items[0].tag if len(bag.items) > 0 else "",
				bag.items[0].hint if len(bag.items) > 0 else "",
			)
		}
	}

	log.infof("[svelte-5.61] parser-modern/samples conformance: %d / %d passed (%d failed)", passed, total, failed)
	testing.expect_value(t, total, 32)
	testing.expect_value(t, failed, 0)
}

// =============================================================================
// 5. Biome `.svelte ok/` Conformance (131 Fixtures)
// =============================================================================

@(test)
test_biome_svelte_ok_conformance :: proc(t: ^testing.T) {
	scratch_ar: arena.Arena
	testing.expect_value(t, arena.init(&scratch_ar, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 8 * mem.Megabyte,
		commit_size  = 512 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&scratch_ar)
	sa := arena.allocator(&scratch_ar)

	ok_dir, found := find_reference_dir("biome-html/crates/biome_html_parser/tests/html_specs/ok/svelte", sa)
	if !found {
		log.info("references/biome-html ok/svelte not present; skipping Biome ok/svelte conformance")
		return
	}

	fixtures := make([dynamic]Fixture_Entry, 0, 140, sa)
	collect_svelte_fixtures(ok_dir, "", &fixtures, sa)
	testing.expect_value(t, len(fixtures), 131)

	parse_ar: arena.Arena
	testing.expect_value(t, arena.init(&parse_ar, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&parse_ar)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, sa), mem.Allocator_Error.None)

	passed := 0
	known_strict_rejects := 0
	failed := 0

	for fx in fixtures {
		arena.reset(&parse_ar)
		diag.bag_reset(&bag)

		raw, rerr := os.read_entire_file(fx.fullpath, arena.allocator(&parse_ar))
		if rerr != nil {
			failed += 1
			log.errorf("[biome/ok/svelte] read failed %s: %v", fx.relpath, rerr)
			continue
		}

		res := parse_string(&parse_ar, string(raw), &bag, SVELTE_OPTIONS_DEFAULT)
		inv_ok := verify_svelte_ast_invariants(t, res.doc, len(raw), fx.relpath)

		// Fixtures that Biome's syntax-only HTML parser accepts as raw text but Svelte 5 + JS grammar intentionally rejects:
		// - `declaration_tags.svelte` contains `{var invalid = 1}` (Svelte 5.56 forbids `var` in declaration tags)
		// - `each_as_in_identifier.svelte` contains `{#each classes as class}` (`class` is a JS reserved word)
		is_svelte_strict_invalid := fx.relpath == "declaration_tags.svelte" ||
			fx.relpath == "each_as_in_identifier.svelte"

		if res.doc != nil && !res.oom_hit && inv_ok && !res.has_errors && len(bag.items) == 0 {
			passed += 1
		} else if is_svelte_strict_invalid && res.doc != nil && !res.oom_hit && inv_ok && res.has_errors {
			known_strict_rejects += 1
		} else {
			failed += 1
			log.errorf(
				"[biome/ok/svelte] FAIL %s: has_errors=%v oom=%v diags=%d first=%s (%s)",
				fx.relpath,
				res.has_errors,
				res.oom_hit,
				len(bag.items),
				bag.items[0].tag if len(bag.items) > 0 else "",
				bag.items[0].hint if len(bag.items) > 0 else "",
			)
		}
	}

	log.infof(
		"[biome/ok/svelte] conformance: %d / %d clean zero-error + %d strict Svelte-5-invalid rejected (%d unexpected failures)",
		passed,
		len(fixtures),
		known_strict_rejects,
		failed,
	)
	testing.expect_value(t, failed, 0)
}

// =============================================================================
// 6. Biome `.svelte error/` Recovery Conformance (60 Fixtures)
// =============================================================================

@(test)
test_biome_svelte_error_conformance :: proc(t: ^testing.T) {
	scratch_ar: arena.Arena
	testing.expect_value(t, arena.init(&scratch_ar, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 8 * mem.Megabyte,
		commit_size  = 512 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&scratch_ar)
	sa := arena.allocator(&scratch_ar)

	err_dir, found := find_reference_dir("biome-html/crates/biome_html_parser/tests/html_specs/error/svelte", sa)
	if !found {
		log.info("references/biome-html error/svelte not present; skipping Biome error/svelte conformance")
		return
	}

	fixtures := make([dynamic]Fixture_Entry, 0, 64, sa)
	collect_svelte_fixtures(err_dir, "", &fixtures, sa)
	testing.expect_value(t, len(fixtures), 60)

	parse_ar: arena.Arena
	testing.expect_value(t, arena.init(&parse_ar, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&parse_ar)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, sa), mem.Allocator_Error.None)

	recovered_ok := 0
	with_errors := 0
	failed := 0

	for fx in fixtures {
		arena.reset(&parse_ar)
		diag.bag_reset(&bag)

		raw, rerr := os.read_entire_file(fx.fullpath, arena.allocator(&parse_ar))
		if rerr != nil {
			failed += 1
			log.errorf("[biome/error/svelte] read failed %s: %v", fx.relpath, rerr)
			continue
		}

		res := parse_string(&parse_ar, string(raw), &bag, SVELTE_OPTIONS_DEFAULT)
		inv_ok := verify_svelte_ast_invariants(t, res.doc, len(raw), fx.relpath)

		if res.doc != nil && !res.oom_hit && inv_ok && res.has_errors && len(bag.items) > 0 {
			recovered_ok += 1
			with_errors += 1
		} else {
			failed += 1
			log.errorf(
				"[biome/error/svelte] FAIL %s: doc=%v oom=%v inv=%v has_errors=%v diags=%d",
				fx.relpath,
				res.doc != nil,
				res.oom_hit,
				inv_ok,
				res.has_errors,
				len(bag.items),
			)
		}
	}

	log.infof(
		"[biome/error/svelte] error recovery: %d / %d clean bounded ASTs with diagnostics (%d failed)",
		recovered_ok,
		len(fixtures),
		failed,
	)
	testing.expect_value(t, failed, 0)
}

// =============================================================================
// 7. Red-Team Parser/Scanner Hardening Regression Suite
// =============================================================================

@(test)
test_svelte_red_team_parser_scanner_regressions :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 32 * mem.Megabyte,
		commit_size  = 1 * mem.Megabyte,
	}), nil)
	defer arena.destroy(&ar)

	src_ar: arena.Arena
	testing.expect_value(t, arena.init(&src_ar, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 8 * mem.Megabyte,
		commit_size  = 512 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&src_ar)
	sa := arena.allocator(&src_ar)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, sa), mem.Allocator_Error.None)

	// 7.1 P0 #1: 5,000 chained `{:else if a}` must parse iteratively with zero stack overflow.
	{
		arena.reset(&ar)
		diag.bag_reset(&bag)

		sb, _ := strings.builder_make_len_cap(0, 128 * 1024, sa)
		strings.write_string(&sb, "{#if a}0")
		for _ in 0 ..< 5000 {
			strings.write_string(&sb, "{:else if a}1")
		}
		strings.write_string(&sb, "{:else}2{/if}")
		src := strings.to_string(sb)

		res := parse_string(&ar, src, &bag)
		testing.expect(t, res.doc != nil && !res.oom_hit && !res.has_errors && len(bag.items) == 0)
		testing.expect_value(t, len(res.doc.children), 1)
		root_if, ok_if := res.doc.children[0].(^If_Block)
		testing.expect(t, ok_if && root_if != nil && !root_if.is_else_if)

		// Walk chain iteratively to verify all 5,001 If_Block nodes and terminal {:else}.
		chain_len := 0
		cur := root_if
		for cur != nil {
			chain_len += 1
			if len(cur.alternate) == 1 {
				if next_if, is_next := cur.alternate[0].(^If_Block); is_next && next_if != nil && next_if.is_else_if {
					cur = next_if
					continue
				}
			}
			testing.expect(t, cur.has_else && len(cur.alternate) == 1)
			break
		}
		testing.expect_value(t, chain_len, 5001)
		testing.expect(t, verify_svelte_ast_invariants(t, res.doc, len(src), "chained_else_if_5000"))
	}

	// 7.2 P0 #2: 5,000 nested `` {`${`${...`` template literals must NOT stack-overflow (strict + loose).
	{
		sb, _ := strings.builder_make_len_cap(0, 32 * 1024, sa)
		strings.write_string(&sb, "{")
		for _ in 0 ..< 5000 {
			strings.write_string(&sb, "`${")
		}
		src := strings.to_string(sb)

		for loose in ([2]bool{false, true}) {
			arena.reset(&ar)
			diag.bag_reset(&bag)
			res := parse_string(&ar, src, &bag, default_options(loose = loose))
			testing.expect(t, res.doc != nil && !res.oom_hit)
			testing.expect(t, verify_svelte_ast_invariants(t, res.doc, len(src), "nested_template_5000"))
		}
	}

	// 7.3 P0 #5: 2,000 malformed `"<div a=\"{@\"\n"` must recover in O(N) time (strict + loose).
	{
		sb, _ := strings.builder_make_len_cap(0, 32 * 1024, sa)
		for _ in 0 ..< 2000 {
			strings.write_string(&sb, "<div a=\"{@\"\n")
		}
		src := strings.to_string(sb)

		for loose in ([2]bool{false, true}) {
			arena.reset(&ar)
			diag.bag_reset(&bag)
			t0 := time.tick_now()
			res := parse_string(&ar, src, &bag, default_options(loose = loose))
			elapsed_ms := time.duration_milliseconds(time.tick_since(t0))
			testing.expect(t, res.doc != nil && !res.oom_hit)
			testing.expectf(t, elapsed_ms < 500.0, "stop_quote recovery (loose=%v) took %.1fms (expected linear O(N))", loose, elapsed_ms)
			testing.expect(t, verify_svelte_ast_invariants(t, res.doc, len(src), "stop_quote_2000"))
		}
	}

	// 7.4 P1 #6: TS `{#each items as Item[] as { id = 1 }}` & multiline `{#each}` header.
	{
		arena.reset(&ar)
		diag.bag_reset(&bag)

		src := `<script lang="ts">type Item = { id?: number }; const items: unknown = [];</script>` +
			`{#each items as Item[] as { id = 1 }}<span>{id}</span>{/each}` +
			"{#each items as\n  Item[]\n  as { id = 2 }, idx (id)\n}<span>{id}:{idx}</span>{/each}" +
			"{#each items\n  as item\n}<span>{item}</span>{/each}"
		res := parse_string(&ar, src, &bag)
		testing.expectf(t, res.doc != nil && !res.has_errors && len(bag.items) == 0,
			"TS each destructuring/multiline failed: has_errors=%v diags=%d", res.has_errors, len(bag.items))
		testing.expect(t, verify_svelte_ast_invariants(t, res.doc, len(src), "ts_each_destructure_multiline"))

		each_count := 0
		as_count := 0
		for ch in res.doc.children {
			if eb, ok := ch.(^Each_Block); ok && eb != nil {
				each_count += 1
				if _, is_as := eb.expr.(^js_ast.Ts_As_Expr); is_as {
					as_count += 1
				}
				testing.expect(t, eb.has_binding && eb.binding != nil)
			}
		}
		testing.expect_value(t, each_count, 3)
		testing.expect_value(t, as_count, 2)
	}

	// 7.5 P1 #8: Block & special tag keyword boundaries (`{#if_x}`, `{#each_xs}`, `{@html_foo}`, `{@render_fn()}`).
	{
		bad_cases := [?]string{
			"{#if_x}a{/if}",
			"{#each_xs}a{/each}",
			"{@html_foo}",
			"{@render_fn()}",
		}
		for src in bad_cases {
			arena.reset(&ar)
			diag.bag_reset(&bag)
			res := parse_string(&ar, src, &bag)
			testing.expectf(t, res.doc != nil && !res.oom_hit && res.has_errors && len(bag.items) >= 1,
				"expected invalid tag/block error for %q", src)
			testing.expect(t, verify_svelte_ast_invariants(t, res.doc, len(src), src))
		}
	}

	// 7.6 P1 #9: Unterminated `/*` block comment in `{/*}` must NOT falsely match trailing `}`.
	{
		arena.reset(&ar)
		diag.bag_reset(&bag)
		src := "{/*}"
		close_pos, found := find_matching_rbrace(src, 1, len(src))
		testing.expect(t, !found)
		testing.expect_value(t, close_pos, len(src))

		stop_pos, found_rec := recover_to_rbrace_or_stop(src, 1, len(src), in_tag = false)
		testing.expect(t, !found_rec)
		testing.expect_value(t, stop_pos, len(src))

		res := parse_string(&ar, src, &bag)
		testing.expect(t, res.doc != nil && !res.oom_hit && res.has_errors)
		testing.expect(t, verify_svelte_ast_invariants(t, res.doc, len(src), "unterminated_block_comment_brace"))
	}

	// 7.7 P1 #10: Unterminated `"<?x"` PI & `"<div <!--ab"` tag HTML comment span invariants.
	{
		arena.reset(&ar)
		diag.bag_reset(&bag)
		src := "<?x"
		res := parse_string(&ar, src, &bag)
		testing.expect(t, res.doc != nil && !res.oom_hit && len(res.doc.children) == 1)
		cm, ok_cm := res.doc.children[0].(^Comment)
		testing.expect(t, ok_cm && cm != nil)
		testing.expect(t, cm.data_span.end <= cm.header.span.end)
		testing.expect_value(t, cm.header.span.end, u32(len(src)))
		testing.expect(t, verify_svelte_ast_invariants(t, res.doc, len(src), "unterminated_pi"))

		arena.reset(&ar)
		diag.bag_reset(&bag)
		src2 := "<div <!--ab"
		res2 := parse_string(&ar, src2, &bag)
		testing.expect(t, res2.doc != nil && !res2.oom_hit && res2.has_errors)
		el2, ok_el2 := res2.doc.children[0].(^Element)
		testing.expect(t, ok_el2 && el2 != nil && len(el2.attrs) == 0)
		testing.expect(t, verify_svelte_ast_invariants(t, res2.doc, len(src2), "unterminated_tag_html_comment"))
	}

	// 7.8 P1 #14: Opening-tag JS comments around `=`, `<script>` TS prescan comments, and `{let /* c */ x = 1}`.
	{
		arena.reset(&ar)
		diag.bag_reset(&bag)
		src := "<script /* > */ lang /* c */ = // c\n \"ts\">let y: number = 1;</script>" +
			"<div class /* c */ = /* c */ \"foo\" on:click /* c */ = /* c */ {() => y++}>{let /* c */ x = 1}{x}</div>"
		res := parse_string(&ar, src, &bag)
		testing.expectf(t, res.doc != nil && !res.oom_hit && !res.has_errors && len(bag.items) == 0,
			"tag comments / let comment failed: has_errors=%v diags=%d", res.has_errors, len(bag.items))
		testing.expect(t, res.doc.is_ts)
		testing.expect(t, verify_svelte_ast_invariants(t, res.doc, len(src), "tag_eq_and_let_comments"))

		div_el, ok_div := res.doc.children[0].(^Element)
		testing.expect(t, ok_div && div_el != nil && len(div_el.attrs) == 2)
		cls_attr, ok_cls := div_el.attrs[0].(^Attribute)
		testing.expect(t, ok_cls && cls_attr != nil && cls_attr.has_value && len(cls_attr.parts) == 1)
		testing.expect_value(t, cls_attr.parts[0].(^Text).value, "foo")
		_, ok_let := div_el.children[0].(^Let_Tag)
		testing.expect(t, ok_let)
	}

	// 7.9 P2 #16 & #18: `<$StoreComp />` as `Component` (`is_store == true`) & `class={{ a: true } as const}` (`needs_clsx == true`).
	{
		arena.reset(&ar)
		diag.bag_reset(&bag)
		src := `<script lang="ts">let a = true;</script><$StoreComp /><div class={{ a: true } as const} /><span class={{ a } satisfies Record<string, boolean>} />`
		res := parse_string(&ar, src, &bag)
		testing.expectf(t, res.doc != nil && !res.oom_hit && !res.has_errors && len(bag.items) == 0,
			"store comp / clsx ts_as failed: has_errors=%v diags=%d", res.has_errors, len(bag.items))
		testing.expect(t, verify_svelte_ast_invariants(t, res.doc, len(src), "store_comp_and_clsx"))

		comp, ok_comp := res.doc.children[0].(^Component)
		testing.expect(t, ok_comp && comp != nil && comp.is_store && !comp.is_member_expr && comp.name == "$StoreComp")

		div_el := res.doc.children[1].(^Element)
		div_cls := div_el.attrs[0].(^Attribute)
		testing.expect(t, div_cls.needs_clsx)

		span_el := res.doc.children[2].(^Element)
		span_cls := span_el.attrs[0].(^Attribute)
		testing.expect(t, span_cls.needs_clsx)
	}

	// 7.10 P1 #11: 5,000-attribute opening tag must check duplicates in O(A) time via hash set promotion.
	{
		arena.reset(&ar)
		diag.bag_reset(&bag)
		sb, _ := strings.builder_make_len_cap(0, 96 * 1024, sa)
		strings.write_string(&sb, "<div")
		for i in 0 ..< 5000 {
			strings.write_string(&sb, " a")
			strings.write_int(&sb, i)
			strings.write_string(&sb, "=\"1\"")
		}
		strings.write_string(&sb, " a42=\"dup\"></div>")
		src := strings.to_string(sb)

		t0 := time.tick_now()
		res := parse_string(&ar, src, &bag)
		elapsed_ms := time.duration_milliseconds(time.tick_since(t0))
		testing.expect(t, res.doc != nil && !res.oom_hit && res.has_errors)
		testing.expectf(t, elapsed_ms < 500.0, "5,000-attr tag took %.1fms (expected O(A))", elapsed_ms)
		el := res.doc.children[0].(^Element)
		testing.expect_value(t, len(el.attrs), 5001)
		testing.expect(t, el.attrs[5000].(^Attribute).is_duplicate)
		testing.expect_value(t, len(bag.items), 1)
		testing.expect_value(t, bag.items[0].code, DIAG_H_SVELTE_DUPLICATE_ATTR)
		testing.expect(t, verify_svelte_ast_invariants(t, res.doc, len(src), "attrs_5000_linear"))
	}
}
