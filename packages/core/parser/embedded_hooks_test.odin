#+vet explicit-allocators
package parser

import "base:runtime"
import "core:testing"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import "mimir:source"
import sp "mimir:span"

@(private = "file")
_init_hook_env :: proc(t: ^testing.T, a: ^arena.Arena, bag: ^diag.Diag_Bag) {
	testing.expect_value(t, arena.init(a), runtime.Allocator_Error.None)
	testing.expect_value(t, diag.bag_init(bag, {}, arena.allocator(a)), runtime.Allocator_Error.None)
}

@(test)
test_parse_expression_prefix_each_await_debug :: proc(t: ^testing.T) {
	a: arena.Arena
	bag: diag.Diag_Bag
	_init_hook_env(t, &a, &bag)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	// 1. `{#each items as item}` in JS and TS modes (disallow_ts_as prevents TS `as` from swallowing `as item`).
	each_src := "<div>{#each items as item, i}</div>"
	each_sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "List.svelte", each_src, source.descriptor_ts(.Module))
	testing.expect_value(t, sf_err, nil)

	// "items" starts at byte 12 ("<div>{#each ").
	js_res := parse_expression_prefix(
		&a,
		&each_sf,
		12,
		{.R_Curly},
		source.descriptor_js(.Module),
		&bag,
		allow_sequence = false,
	)
	testing.expect(t, !js_res.has_errors && !js_res.has_fatal_error, "JS #each prefix clean")
	js_id, js_is_id := js_res.expr.(^ast.Ident_Ref)
	testing.expect(t, js_is_id && js_id.name == "items", "JS #each expr is items")
	testing.expect_value(t, js_id.span, sp.from_bounds(12, 17))
	testing.expect_value(t, js_res.end_offset, u32(17))
	testing.expect_value(t, js_res.next_tok.kind, lexer.Token_Kind.As)
	testing.expect_value(t, lexer.token_span(js_res.next_tok), sp.from_bounds(18, 20))

	ts_res := parse_expression_prefix(
		&a,
		&each_sf,
		12,
		{.R_Curly},
		source.descriptor_ts(.Module),
		&bag,
		allow_sequence = false,
		disallow_ts_as = true,
	)
	testing.expect(t, !ts_res.has_errors && !ts_res.has_fatal_error, "TS #each prefix clean with disallow_ts_as")
	ts_id, ts_is_id := ts_res.expr.(^ast.Ident_Ref)
	testing.expect(t, ts_is_id && ts_id.name == "items", "TS #each expr is items")
	testing.expect_value(t, ts_res.end_offset, u32(17))
	testing.expect_value(t, ts_res.next_tok.kind, lexer.Token_Kind.As)

	// 2. Parenthesized TS `as` inside `{#each (items as Item[]) as item}` still parses inner cast and stops at outer `as`.
	cast_src := "{#each (items as Item[]) as item}"
	cast_sf, cast_err := source.from_string(sp.SOURCE_ID_FIRST, "Cast.svelte", cast_src, source.descriptor_ts(.Module))
	testing.expect_value(t, cast_err, nil)

	cast_res := parse_expression_prefix(
		&a,
		&cast_sf,
		7,
		{.R_Curly},
		source.descriptor_ts(.Module),
		&bag,
		allow_sequence = false,
		disallow_ts_as = true,
	)
	testing.expect(t, !cast_res.has_errors && !cast_res.has_fatal_error, "parenthesized TS cast clean")
	paren, is_paren := cast_res.expr.(^ast.Paren_Expr)
	testing.expect(t, is_paren, "outer is Paren_Expr")
	_, inner_is_as := paren.expression.(^ast.Ts_As_Expr)
	testing.expect(t, inner_is_as, "inner is Ts_As_Expr")
	testing.expect_value(t, cast_res.end_offset, u32(24))
	testing.expect_value(t, cast_res.next_tok.kind, lexer.Token_Kind.As)

	// 3. `{#each items, i}` with allow_sequence = false stops at `,`.
	comma_src := "{#each items, i}"
	comma_sf, comma_err := source.from_string(sp.SOURCE_ID_FIRST, "Comma.svelte", comma_src, source.descriptor_js(.Module))
	testing.expect_value(t, comma_err, nil)

	comma_res := parse_expression_prefix(&a, &comma_sf, 7, {.R_Curly}, source.descriptor_js(.Module), &bag, allow_sequence = false)
	testing.expect(t, !comma_res.has_errors, "comma stop clean")
	testing.expect_value(t, comma_res.end_offset, u32(12))
	testing.expect_value(t, comma_res.next_tok.kind, lexer.Token_Kind.Comma)
	testing.expect_value(t, comma_res.next_tok.start, u32(12))

	// 4. `{#await fetchUser() then user}` stops cleanly at `then`.
	await_src := "{#await fetchUser() then user}"
	await_sf, await_err := source.from_string(sp.SOURCE_ID_FIRST, "Await.svelte", await_src, source.descriptor_js(.Module))
	testing.expect_value(t, await_err, nil)

	await_res := parse_expression_prefix(&a, &await_sf, 8, {.R_Curly}, source.descriptor_js(.Module), &bag, allow_sequence = false)
	testing.expect(t, !await_res.has_errors, "#await expr prefix clean")
	_, is_call := await_res.expr.(^ast.Call_Expr)
	testing.expect(t, is_call, "#await expr is Call_Expr")
	testing.expect_value(t, await_res.end_offset, u32(19))
	testing.expect_value(t, await_res.next_tok.kind, lexer.Token_Kind.Ident)
	testing.expect_value(t, await_src[await_res.next_tok.start:await_res.next_tok.end], "then")

	// 5. `bind:value={get, set}` with allow_sequence = true parses Sequence_Expr and stops at Host_Stop.
	bind_src := "<input bind:value={get, set} />"
	bind_sf, bind_err := source.from_string(sp.SOURCE_ID_FIRST, "Bind.svelte", bind_src, source.descriptor_js(.Module))
	testing.expect_value(t, bind_err, nil)

	bind_res := parse_expression_prefix(&a, &bind_sf, 19, {.R_Curly}, source.descriptor_js(.Module), &bag, allow_sequence = true)
	testing.expect(t, !bind_res.has_errors, "bind sequence clean")
	seq, is_seq := bind_res.expr.(^ast.Sequence_Expr)
	testing.expect(t, is_seq && len(seq.expressions) == 2, "bind sequence has 2 expressions")
	testing.expect_value(t, bind_res.next_tok.kind, lexer.Token_Kind.Host_Stop)
	testing.expect_value(t, bind_res.end_offset, u32(27))

	// 6. Async Svelte template expression `{await getData()}` with allow_await = true under Script goal.
	async_src := "<p>{await getData()}</p>"
	async_sf, async_err := source.from_string(sp.SOURCE_ID_FIRST, "Async.svelte", async_src, source.descriptor_js(.Script))
	testing.expect_value(t, async_err, nil)

	async_res := parse_expression_prefix(
		&a,
		&async_sf,
		4,
		{.R_Curly},
		source.descriptor_js(.Script),
		&bag,
		allow_sequence = true,
		allow_await = true,
	)
	testing.expect(t, !async_res.has_errors && !async_res.has_fatal_error, "allow_await parses Await_Expr cleanly")
	aw, is_aw := async_res.expr.(^ast.Await_Expr)
	testing.expect(t, is_aw, "expr is Await_Expr")
	testing.expect_value(t, aw.span, sp.from_bounds(4, 19))
	testing.expect_value(t, async_res.next_tok.kind, lexer.Token_Kind.Host_Stop)
	testing.expect_value(t, async_res.end_offset, u32(19))

	// Without allow_await in Script mode, `await + 1` treats `await` as an identifier.
	no_await_src := "{await + 1}"
	no_await_sf, na_err := source.from_string(sp.SOURCE_ID_FIRST, "NoAsync.svelte", no_await_src, source.descriptor_js(.Script))
	testing.expect_value(t, na_err, nil)

	no_await_res := parse_expression_prefix(
		&a,
		&no_await_sf,
		1,
		{.R_Curly},
		source.descriptor_js(.Script),
		&bag,
		allow_await = false,
	)
	testing.expect(t, !no_await_res.has_errors, "await as ident in Script mode without allow_await")
	_, is_bin := no_await_res.expr.(^ast.Binary_Expr)
	testing.expect(t, is_bin, "await + 1 parses as Binary_Expr")
}

@(test)
test_parse_binding_pattern_prefix :: proc(t: ^testing.T) {
	a: arena.Arena
	bag: diag.Diag_Bag
	_init_hook_env(t, &a, &bag)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	// 1. Destructured object pattern with default + TS type annotation inside `{#each ...}`.
	src := "{#each items as { a, b = 1 }: Foo, idx (a)}"
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "Each.svelte", src, source.descriptor_ts(.Module))
	testing.expect_value(t, sf_err, nil)

	// `{ a, b = 1 }: Foo` starts at byte 16.
	res := parse_binding_pattern_prefix(&a, &sf, 16, {.R_Curly}, source.descriptor_ts(.Module), &bag)
	testing.expect(t, !res.has_errors && !res.has_fatal_error, "TS object binding pattern clean")
	obj, is_obj := res.pattern.(^ast.Object_Pattern)
	testing.expect(t, is_obj && len(obj.properties) == 2, "object pattern has 2 properties")
	testing.expect_value(t, obj.span, sp.from_bounds(16, 28))
	_, prop1_has_def := obj.properties[1].value.(^ast.Assignment_Pattern)
	testing.expect(t, prop1_has_def, "second property has default initializer")
	testing.expect(t, res.type_ann != nil, "TS type annotation parsed")
	testing.expect_value(t, ast.ts_type_span(res.type_ann), sp.from_bounds(30, 33))
	testing.expect_value(t, res.end_offset, u32(33))
	testing.expect_value(t, res.next_tok.kind, lexer.Token_Kind.Comma)
	testing.expect_value(t, res.next_tok.start, u32(33))

	// 2. Array pattern with rest + TS tuple type annotation stopping at `(`.
	arr_src := "{#each pairs as [x, ...rest]: [number, ...string[]] (x)}"
	arr_sf, arr_err := source.from_string(sp.SOURCE_ID_FIRST, "Arr.svelte", arr_src, source.descriptor_ts(.Module))
	testing.expect_value(t, arr_err, nil)

	arr_res := parse_binding_pattern_prefix(&a, &arr_sf, 16, {.R_Curly}, source.descriptor_ts(.Module), &bag)
	testing.expect(t, !arr_res.has_errors && !arr_res.has_fatal_error, "TS array binding pattern clean")
	arr_pat, is_arr := arr_res.pattern.(^ast.Array_Pattern)
	testing.expect(t, is_arr && len(arr_pat.elements) == 1 && arr_pat.rest != nil, "array pattern with rest")
	testing.expect(t, arr_res.type_ann != nil, "tuple type annotation present")
	testing.expect_value(t, arr_res.next_tok.kind, lexer.Token_Kind.L_Paren)

	// 3. JS mode does not consume `: Foo`.
	js_res := parse_binding_pattern_prefix(&a, &sf, 16, {.R_Curly}, source.descriptor_js(.Module), &bag)
	testing.expect(t, !js_res.has_errors, "JS pattern stops before colon")
	testing.expect(t, js_res.type_ann == nil, "no type_ann in JS mode")
	testing.expect_value(t, js_res.next_tok.kind, lexer.Token_Kind.Colon)
	testing.expect_value(t, js_res.end_offset, u32(28))

	// 4. Malformed binding pattern emits Host_Span_Adjusted diagnostic.
	bad_src := "{#each items as 123}"
	bad_sf, bad_err := source.from_string(sp.SOURCE_ID_FIRST, "Bad.svelte", bad_src, source.descriptor_js(.Module))
	testing.expect_value(t, bad_err, nil)
	before_diags := len(bag.items)
	bad_res := parse_binding_pattern_prefix(&a, &bad_sf, 16, {.R_Curly}, source.descriptor_js(.Module), &bag)
	testing.expect(t, bad_res.has_errors && bad_res.has_fatal_error, "invalid pattern errors")
	_, is_inv := bad_res.pattern.(^ast.Invalid_Binding)
	testing.expect(t, is_inv, "returns Invalid_Binding on Fail_Fast")
	testing.expect(t, len(bag.items) > before_diags, "diagnostic pushed")
	testing.expect(t, .Host_Span_Adjusted in bag.items[len(bag.items) - 1].flags, "Host_Span_Adjusted set")
	testing.expect_value(t, bag.items[len(bag.items) - 1].span, sp.from_bounds(16, 19))
}

@(test)
test_parse_var_decl_until :: proc(t: ^testing.T) {
	a: arena.Arena
	bag: diag.Diag_Bag
	_init_hook_env(t, &a, &bag)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	// 1. `{@const area = width * height}` starting at `const` (byte 2).
	const_src := "{@const area = width * height}"
	const_sf, c_err := source.from_string(sp.SOURCE_ID_FIRST, "Const.svelte", const_src, source.descriptor_ts(.Module))
	testing.expect_value(t, c_err, nil)

	c_res := parse_var_decl_until(&a, &const_sf, 2, {.R_Curly}, source.descriptor_ts(.Module), &bag)
	testing.expect(t, !c_res.has_errors && !c_res.has_fatal_error, "@const clean")
	testing.expect(t, c_res.decl != nil && c_res.decl.kind == .Const, "const decl kind")
	testing.expect_value(t, len(c_res.decl.declarations), 1)
	testing.expect_value(t, c_res.decl.span, sp.from_bounds(2, 29))
	testing.expect_value(t, c_res.next_tok.kind, lexer.Token_Kind.Host_Stop)
	testing.expect_value(t, c_res.end_offset, u32(29))

	// 2. Starting right after `@const ` with has_keyword = false, kind = .Const + TS annotation + optional `;`.
	post_src := "{@const total: number = a + b;}"
	post_sf, p_err := source.from_string(sp.SOURCE_ID_FIRST, "Post.svelte", post_src, source.descriptor_ts(.Module))
	testing.expect_value(t, p_err, nil)

	p_res := parse_var_decl_until(
		&a,
		&post_sf,
		8,
		{.R_Curly},
		source.descriptor_ts(.Module),
		&bag,
		has_keyword = false,
		kind = .Const,
	)
	testing.expect(t, !p_res.has_errors && !p_res.has_fatal_error, "post-keyword @const clean")
	testing.expect(t, p_res.decl != nil && p_res.decl.kind == .Const, "explicit kind Const")
	testing.expect_value(t, len(p_res.decl.declarations), 1)
	testing.expect(t, p_res.decl.declarations[0].type_annotation != nil, "TS annotation preserved")
	testing.expect_value(t, p_res.decl.span, sp.from_bounds(8, 30))
	testing.expect_value(t, p_res.next_tok.kind, lexer.Token_Kind.Host_Stop)
	testing.expect_value(t, p_res.end_offset, u32(30))

	// 3. Multi-declarator `{const a = 1, b = { x: 2 }}` and `{let x = $state(0)}`.
	multi_src := "{const a = 1, b = { x: 2 }}"
	multi_sf, m_err := source.from_string(sp.SOURCE_ID_FIRST, "Multi.svelte", multi_src, source.descriptor_js(.Module))
	testing.expect_value(t, m_err, nil)

	m_res := parse_var_decl_until(&a, &multi_sf, 1, {.R_Curly}, source.descriptor_js(.Module), &bag)
	testing.expect(t, !m_res.has_errors, "multi declarator with nested object clean")
	testing.expect_value(t, len(m_res.decl.declarations), 2)
	testing.expect_value(t, m_res.next_tok.kind, lexer.Token_Kind.Host_Stop)
	testing.expect_value(t, m_res.end_offset, u32(26))

	let_src := "{let x = $state(0)}"
	let_sf, l_err := source.from_string(sp.SOURCE_ID_FIRST, "Let.svelte", let_src, source.descriptor_js(.Module))
	testing.expect_value(t, l_err, nil)

	l_res := parse_var_decl_until(&a, &let_sf, 1, {.R_Curly}, source.descriptor_js(.Module), &bag)
	testing.expect(t, !l_res.has_errors, "let decl clean")
	testing.expect(t, l_res.decl != nil && l_res.decl.kind == .Let, "let decl kind")
	testing.expect_value(t, l_res.next_tok.kind, lexer.Token_Kind.Host_Stop)

	// 4. Async Svelte `{@const user = await fetchUser()}` with allow_await = true in Script mode.
	aw_src := "{@const user = await fetchUser()}"
	aw_sf, aw_err := source.from_string(sp.SOURCE_ID_FIRST, "AsyncConst.svelte", aw_src, source.descriptor_js(.Script))
	testing.expect_value(t, aw_err, nil)

	aw_res := parse_var_decl_until(&a, &aw_sf, 2, {.R_Curly}, source.descriptor_js(.Script), &bag, allow_await = true)
	testing.expect(t, !aw_res.has_errors && !aw_res.has_fatal_error, "async @const clean")
	_, init_is_await := aw_res.decl.declarations[0].init.(^ast.Await_Expr)
	testing.expect(t, init_is_await, "initializer is Await_Expr")

	// 5. Errors: missing initializer on const and trailing tokens.
	missing_src := "{@const a}"
	missing_sf, ms_err := source.from_string(sp.SOURCE_ID_FIRST, "Missing.svelte", missing_src, source.descriptor_js(.Module))
	testing.expect_value(t, ms_err, nil)
	ms_res := parse_var_decl_until(&a, &missing_sf, 2, {.R_Curly}, source.descriptor_js(.Module), &bag)
	testing.expect(t, ms_res.has_errors, "const without initializer reports error")

	trail_src := "{@const a = 1 extra}"
	trail_sf, tr_err := source.from_string(sp.SOURCE_ID_FIRST, "Trail.svelte", trail_src, source.descriptor_js(.Module))
	testing.expect_value(t, tr_err, nil)
	tr_res := parse_var_decl_until(&a, &trail_sf, 2, {.R_Curly}, source.descriptor_js(.Module), &bag)
	testing.expect(t, tr_res.has_errors && tr_res.has_fatal_error, "trailing tokens rejected")
}

@(test)
test_parse_snippet_header_until :: proc(t: ^testing.T) {
	a: arena.Arena
	bag: diag.Diag_Bag
	_init_hook_env(t, &a, &bag)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	// 1. Generic TS snippet header with typed, optional, destructured, default, and rest params.
	ts_src := "{#snippet row<T extends Record<string, unknown>, U = string>(item: T, { label = 'x' }: U, ...rest: T[])}"
	ts_sf, ts_err := source.from_string(sp.SOURCE_ID_FIRST, "Table.svelte", ts_src, source.descriptor_ts(.Module))
	testing.expect_value(t, ts_err, nil)

	// "row" starts at byte 10 ("{#snippet ").
	ts_res := parse_snippet_header_until(&a, &ts_sf, 10, {.R_Curly}, source.descriptor_ts(.Module), &bag)
	testing.expect(t, !ts_res.has_errors && !ts_res.has_fatal_error, "TS generic snippet header clean")
	testing.expect_value(t, ts_res.name, "row")
	testing.expect_value(t, ts_res.name_span, sp.from_bounds(10, 13))
	testing.expect(t, ts_res.type_params != nil && len(ts_res.type_params.params) == 2, "2 type params")
	testing.expect_value(t, ts_res.type_params.params[0].name.name, "T")
	testing.expect(t, ts_res.type_params.params[0].constraint != nil, "T has constraint")
	testing.expect_value(t, ts_res.type_params.params[1].name.name, "U")
	testing.expect(t, ts_res.type_params.params[1].default_type != nil, "U has default")
	testing.expect(t, ts_res.params != nil && len(ts_res.params.items) == 2 && ts_res.params.rest != nil, "2 params + rest")
	testing.expect_value(t, ts_res.next_tok.kind, lexer.Token_Kind.Host_Stop)
	testing.expect_value(t, ts_res.end_offset, u32(len(ts_src) - 1))

	// 2. Simple JS snippet with empty parens.
	js_src := "  {#snippet empty()}"
	js_sf, js_err := source.from_string(sp.SOURCE_ID_FIRST, "Simple.svelte", js_src, source.descriptor_js(.Module))
	testing.expect_value(t, js_err, nil)

	js_res := parse_snippet_header_until(&a, &js_sf, 12, {.R_Curly}, source.descriptor_js(.Module), &bag)
	testing.expect(t, !js_res.has_errors, "JS empty snippet clean")
	testing.expect_value(t, js_res.name, "empty")
	testing.expect_value(t, js_res.name_span, sp.from_bounds(12, 17))
	testing.expect(t, js_res.type_params == nil, "no type params in JS")
	testing.expect(t, js_res.params != nil && len(js_res.params.items) == 0, "0 params")
	testing.expect_value(t, js_res.next_tok.kind, lexer.Token_Kind.Host_Stop)
	testing.expect_value(t, js_res.end_offset, u32(19))

	// 3. Error cases: missing `()`, trailing garbage, invalid name.
	no_paren_src := "{#snippet broken}"
	no_paren_sf, np_err := source.from_string(sp.SOURCE_ID_FIRST, "Broken.svelte", no_paren_src, source.descriptor_js(.Module))
	testing.expect_value(t, np_err, nil)
	np_res := parse_snippet_header_until(&a, &no_paren_sf, 10, {.R_Curly}, source.descriptor_js(.Module), &bag)
	testing.expect(t, np_res.has_errors && np_res.has_fatal_error, "missing parens fails")

	trail_src := "{#snippet ok() extra}"
	trail_sf, tr_err := source.from_string(sp.SOURCE_ID_FIRST, "Trail.svelte", trail_src, source.descriptor_js(.Module))
	testing.expect_value(t, tr_err, nil)
	tr_res := parse_snippet_header_until(&a, &trail_sf, 10, {.R_Curly}, source.descriptor_js(.Module), &bag)
	testing.expect(t, tr_res.has_errors && tr_res.has_fatal_error, "trailing tokens fail")
}

@(test)
test_parse_ts_type_params_section :: proc(t: ^testing.T) {
	a: arena.Arena
	bag: diag.Diag_Bag
	_init_hook_env(t, &a, &bag)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	// 1. `<script lang="ts" generics="T extends Record<string, unknown>, U = string">`
	host_src := `<script lang="ts" generics="T extends Record<string, unknown>, U = string">`
	host_sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "Generic.svelte", host_src, source.descriptor_ts(.Module))
	testing.expect_value(t, sf_err, nil)

	// Attribute value spans bytes [28, 73).
	val_start := u32(28)
	val_end := u32(len(host_src) - 2)
	testing.expect_value(t, host_src[val_start:val_end], "T extends Record<string, unknown>, U = string")

	res := parse_ts_type_params_section(&a, &host_sf, sp.from_bounds(val_start, val_end), &bag)
	testing.expect(t, !res.has_errors && !res.has_fatal_error, "generics section clean")
	testing.expect(t, res.type_params != nil, "type_params non-nil")
	testing.expect_value(t, res.type_params.span, sp.from_bounds(val_start, val_end))
	testing.expect_value(t, len(res.type_params.params), 2)
	testing.expect_value(t, res.type_params.params[0].name.name, "T")
	testing.expect_value(t, res.type_params.params[0].name.span, sp.from_bounds(28, 29))
	testing.expect(t, res.type_params.params[0].constraint != nil, "T has Record constraint")
	testing.expect_value(t, res.type_params.params[1].name.name, "U")
	testing.expect_value(t, res.type_params.params[1].name.span, sp.from_bounds(63, 64))
	testing.expect(t, res.type_params.params[1].default_type != nil, "U has string default")

	// 2. Nested `>>`, `const` modifier, and trailing comma.
	nested_src := `<script lang="ts" generics="const T extends Array<Array<number>>, U = T,">`
	nested_sf, n_err := source.from_string(sp.SOURCE_ID_FIRST, "Nested.svelte", nested_src, source.descriptor_js(.Module))
	testing.expect_value(t, n_err, nil)

	n_start := u32(28)
	n_end := u32(len(nested_src) - 2)
	n_res := parse_ts_type_params_section(&a, &nested_sf, sp.from_bounds(n_start, n_end), &bag)
	testing.expect(t, !n_res.has_errors && !n_res.has_fatal_error, "nested >> and const type param clean")
	testing.expect_value(t, len(n_res.type_params.params), 2)
	testing.expect(t, .Const in n_res.type_params.params[0].flags, "const flag set on T")

	// 3. Error cases: empty range and trailing garbage.
	empty_res := parse_ts_type_params_section(&a, &host_sf, sp.from_bounds(28, 28), &bag)
	testing.expect(t, empty_res.has_errors, "empty generics emits error")

	bad_src := `<script lang="ts" generics="T Foo">`
	bad_sf, b_err := source.from_string(sp.SOURCE_ID_FIRST, "BadGen.svelte", bad_src, source.descriptor_ts(.Module))
	testing.expect_value(t, b_err, nil)
	before_diags := len(bag.items)
	bad_res := parse_ts_type_params_section(&a, &bad_sf, sp.from_bounds(28, 33), &bag)
	testing.expect(t, bad_res.has_errors && bad_res.has_fatal_error, "trailing garbage rejected")
	testing.expect(t, len(bag.items) > before_diags, "diagnostic emitted")
	testing.expect(t, .Host_Span_Adjusted in bag.items[len(bag.items) - 1].flags, "Host_Span_Adjusted set")
}

@(test)
test_embedded_hooks_nil_arena_safety :: proc(t: ^testing.T) {
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "Nil.svelte", "x", source.descriptor_ts(.Module))
	testing.expect_value(t, sf_err, nil)

	r1 := parse_expression_prefix(nil, &sf, 0, {.R_Curly}, source.descriptor_ts(.Module), nil)
	testing.expect(t, r1.has_errors && r1.has_fatal_error, "nil arena expression prefix")

	r2 := parse_binding_pattern_prefix(nil, &sf, 0, {.R_Curly}, source.descriptor_ts(.Module), nil)
	testing.expect(t, r2.has_errors && r2.has_fatal_error, "nil arena binding pattern prefix")

	r3 := parse_var_decl_until(nil, &sf, 0, {.R_Curly}, source.descriptor_ts(.Module), nil)
	testing.expect(t, r3.has_errors && r3.has_fatal_error, "nil arena var decl")

	r4 := parse_snippet_header_until(nil, &sf, 0, {.R_Curly}, source.descriptor_ts(.Module), nil)
	testing.expect(t, r4.has_errors && r4.has_fatal_error, "nil arena snippet header")

	r5 := parse_ts_type_params_section(nil, &sf, sp.from_bounds(0, 1), nil)
	testing.expect(t, r5.has_errors && r5.has_fatal_error, "nil arena type params section")
}
