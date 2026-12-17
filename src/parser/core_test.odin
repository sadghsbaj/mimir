package parser

import "base:runtime"
import "core:testing"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import "mimir:source"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"

@(test)
test_parse_empty_and_hashbang_and_comments :: proc(t: ^testing.T) {
	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, arena.allocator(&a))
	testing.expect_value(t, bag_err, runtime.Allocator_Error.None)

	// Prove zero implicit context.allocator usage across full parse pipeline.
	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	src := "#!/usr/bin/env node\n/// <reference path=\"a.d.ts\" />\n/** jsdoc */\n// line\n"
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "index.mjs", src, source.descriptor_js(.Module))
	testing.expect(t, sf_err == nil, "from_string should succeed")

	res := parse(&a, &sf, &bag, Parse_Options{retain_tokens = true})
	testing.expect(t, res.program != nil, "program must be non-nil")
	testing.expect(t, !res.has_errors, "no errors expected")
	testing.expect(t, !res.has_fatal_error, "no fatal error expected")
	testing.expect_value(t, res.program.id, syntax.NODE_ID_ROOT)
	testing.expect_value(t, res.program.scope_id, syntax.SCOPE_ID_NONE)
	testing.expect_value(t, res.program.span, sp.from_bounds(0, u32(len(src))))
	testing.expect(t, res.program.hashbang != nil, "hashbang must be parsed")
	testing.expect_value(t, res.program.hashbang.value, "/usr/bin/env node")
	testing.expect(t, .Has_Hashbang in res.program.flags, "Has_Hashbang flag")
	testing.expect(t, .Is_Module in res.program.flags, "Is_Module flag")
	testing.expect(t, .Has_Triple_Slash in res.program.flags, "Has_Triple_Slash flag")
	testing.expect(t, .Has_Jsdoc in res.program.flags, "Has_Jsdoc flag")
	testing.expect_value(t, len(res.program.comments), 3)
	testing.expect(t, res.has_module_record, "module record built by default")
	testing.expect(t, len(res.tokens) >= 1, "retained tokens should include EOF")
	testing.expect_value(t, res.program.node_count, u32(2))
	testing.expect(t, .Program in res.program.present_kinds, "Program in present_kinds")
	testing.expect(t, .Hashbang in res.program.present_kinds, "Hashbang in present_kinds")
}

@(test)
test_parse_section_and_expression_until_host_offsets :: proc(t: ^testing.T) {
	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, arena.allocator(&a))
	testing.expect_value(t, bag_err, runtime.Allocator_Error.None)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	host_src := "<script>/* hi */</script>{}"
	host_sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "App.svelte", host_src, source.descriptor_js(.Module))
	testing.expect(t, sf_err == nil, "from_string should succeed")

	// Section covering "/* hi */" at bytes [8, 16).
	sec_res := parse_section(&a, &host_sf, sp.from_bounds(8, 16), source.descriptor_js(.Module), &bag)
	testing.expect(t, sec_res.program != nil, "section program non-nil")
	testing.expect_value(t, sec_res.program.span, sp.from_bounds(8, 16))
	testing.expect_value(t, len(sec_res.program.comments), 1)
	testing.expect_value(t, sec_res.program.comments[0].span, sp.from_bounds(8, 16))

	// Expression starting right inside "{}" at offset 26 -> stops immediately at '}' (Host_Stop).
	expr_res := parse_expression_until(
		&a,
		&host_sf,
		26,
		{.R_Curly},
		source.descriptor_js(.Module),
		&bag,
	)
	testing.expect_value(t, expr_res.stop_token, lexer.Token_Kind.Host_Stop)
	testing.expect_value(t, expr_res.end_offset, u32(26))
}

@(test)
test_operator_precedence_and_conversion_tables :: proc(t: ^testing.T) {
	testing.expect_value(t, token_precedence(.Question2), syntax.Precedence.Nullish_Coalescing)
	testing.expect_value(t, token_precedence(.Pipe2), syntax.Precedence.Logical_Or)
	testing.expect_value(t, token_precedence(.Amp2), syntax.Precedence.Logical_And)
	testing.expect_value(t, token_precedence(.Plus), syntax.Precedence.Add)
	testing.expect_value(t, token_precedence(.Star), syntax.Precedence.Multiply)
	testing.expect_value(t, token_precedence(.Star2), syntax.Precedence.Exponentiation)
	testing.expect_value(t, token_precedence(.In), syntax.Precedence.Compare)
	testing.expect_value(t, token_precedence(.Instanceof), syntax.Precedence.Compare)
	testing.expect_value(t, token_precedence(.Ident), syntax.Precedence.Lowest)

	bin_op, bin_ok := token_to_binary_op(.Shift_Right3)
	testing.expect(t, bin_ok, ">>> is binary op")
	testing.expect_value(t, bin_op, syntax.Binary_Op.Shift_Right_Zero_Fill)

	log_op, log_ok := token_to_logical_op(.Question2)
	testing.expect(t, log_ok, "?? is logical op")
	testing.expect_value(t, log_op, syntax.Logical_Op.Coalesce)

	un_op, un_ok := token_to_unary_op(.Typeof)
	testing.expect(t, un_ok, "typeof is unary op")
	testing.expect_value(t, un_op, syntax.Unary_Op.Typeof)

	upd_op, upd_ok := token_to_update_op(.Minus2)
	testing.expect(t, upd_ok, "-- is update op")
	testing.expect_value(t, upd_op, syntax.Update_Op.Decrement)

	asgn_op, asgn_ok := token_to_assignment_op(.Question2_Eq)
	testing.expect(t, asgn_ok, "??= is assignment op")
	testing.expect_value(t, asgn_op, syntax.Assignment_Op.Logical_Nullish)
}

@(test)
test_cursor_checkpoint_rewind_and_helpers :: proc(t: ^testing.T) {
	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, arena.allocator(&a))
	testing.expect_value(t, bag_err, runtime.Allocator_Error.None)

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "test.js", "a + b", source.descriptor_js(.Script))
	testing.expect(t, sf_err == nil, "from_string should succeed")

	p: Parser
	_parser_init(&p, &a, &sf, &bag, Parse_Options{max_recursion_depth = 2}, {})
	p.cur_tok = lexer.first_token(&p.lex)

	testing.expect_value(t, cur_kind(&p), lexer.Token_Kind.Ident)
	testing.expect_value(t, cur_ident_str(&p), "a")
	testing.expect_value(t, peek_token(&p).kind, lexer.Token_Kind.Plus)

	cp := checkpoint(&p)
	p.state.cover_initialized_name[cur_start(&p)] = Cover_Initialized_Name{
		span = lexer.token_span(p.cur_tok),
	}
	bump_any(&p)
	testing.expect_value(t, cur_kind(&p), lexer.Token_Kind.Plus)
	_ = error_at(&p, diag.DIAG_P_UNEXPECTED_TOKEN, lexer.token_span(p.cur_tok), "speculative")
	testing.expect_value(t, len(bag.items), 1)

	rewind(&p, cp)
	testing.expect_value(t, cur_kind(&p), lexer.Token_Kind.Ident)
	testing.expect_value(t, len(bag.items), 0)
	testing.expect_value(t, len(p.state.cover_initialized_name), 0)

	// Depth guard triggers DIAG_P_DEPTH_LIMIT on third entry when max_recursion_depth == 2.
	testing.expect(t, enter_depth(&p), "depth 1 ok")
	testing.expect(t, enter_depth(&p), "depth 2 ok")
	testing.expect(t, !enter_depth(&p), "depth 3 must fail")
	testing.expect(t, has_fatal_error(&p), "fatal error set on depth limit")
	testing.expect_value(t, p.fatal_diag.code, diag.DIAG_P_DEPTH_LIMIT)
	testing.expect_value(t, cur_kind(&p), lexer.Token_Kind.Eof)
	exit_depth(&p)
	exit_depth(&p)

	// Legacy octal escape detection.
	testing.expect(t, !cur_string_has_legacy_octal_escape(`"hello\0world"`), "\\0 alone is valid")
	testing.expect(t, !cur_string_has_legacy_octal_escape(`"\\1"`), "escaped backslash before 1 is valid")
	testing.expect(t, cur_string_has_legacy_octal_escape(`"\1"`), "\\1 is legacy octal")
	testing.expect(t, cur_string_has_legacy_octal_escape(`"\07"`), "\\07 is legacy octal")
	testing.expect(t, cur_string_has_legacy_octal_escape(`"\8"`), "\\8 is non-octal decimal escape")
	testing.expect(t, cur_string_has_legacy_octal_escape(`"\09"`), "\\09 is legacy octal/decimal")

	// Classification helpers.
	testing.expect(t, is_after_let(.Ident), "let x")
	testing.expect(t, is_after_let(.L_Curly), "let {}")
	testing.expect(t, !is_after_let(.In), "let in x is not decl")
	testing.expect(t, !is_after_let(.Instanceof), "let instanceof x is not decl")
	testing.expect(t, is_after_await_or_yield(.Ident), "await x")
	testing.expect(t, !is_after_await_or_yield(.Plus), "await + 1")
	testing.expect(t, !is_after_await_or_yield(.In), "await in obj")
}

@(test)
test_alloc_node_initializes_sentinels :: proc(t: ^testing.T) {
	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, arena.allocator(&a))
	testing.expect_value(t, bag_err, runtime.Allocator_Error.None)

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "s.js", "", source.descriptor_js(.Script))
	testing.expect(t, sf_err == nil, "from_string ok")

	p: Parser
	_parser_init(&p, &a, &sf, &bag, {}, {})

	ref := alloc_node(&p, ast.Ident_Ref{span = sp.SPAN_EMPTY, name = "x"}, .Ident_Ref)
	testing.expect_value(t, ref.id, syntax.Node_Id(1))
	testing.expect_value(t, ref.reference_id, syntax.REFERENCE_ID_NONE)

	bind := alloc_node(&p, ast.Binding_Ident{span = sp.SPAN_EMPTY, name = "x"}, .Binding_Ident)
	testing.expect_value(t, bind.id, syntax.Node_Id(2))
	testing.expect_value(t, bind.symbol_id, syntax.SYMBOL_ID_NONE)

	cls := alloc_node(&p, ast.Class_Node{span = sp.SPAN_EMPTY}, .Class_Node)
	testing.expect_value(t, cls.id, syntax.Node_Id(3))
	testing.expect_value(t, cls.scope_id, syntax.SCOPE_ID_NONE)
	testing.expect_value(t, cls.class_id, syntax.CLASS_ID_NONE)

	lbl := alloc_node(&p, ast.Label_Ident{span = sp.SPAN_EMPTY, name = "L"}, .Label_Ident)
	testing.expect_value(t, lbl.label_id, syntax.LABEL_ID_NONE)
}

@(test)
test_module_record_builder_parsemodule_step10_and_duplicates :: proc(t: ^testing.T) {
	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, arena.allocator(&a))
	testing.expect_value(t, bag_err, runtime.Allocator_Error.None)

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "mod.mjs", "", source.descriptor_js(.Module))
	testing.expect(t, sf_err == nil, "from_string ok")

	p: Parser
	_parser_init(&p, &a, &sf, &bag, {}, {})

	// Simulate: import { a } from "dep"; export { a, localVar, localVar };
	imp_local := alloc_node(&p, ast.Binding_Ident{span = sp.from_bounds(9, 10), name = "a"}, .Binding_Ident)
	imp_imported := alloc_node(&p, ast.Ident_Name{span = sp.from_bounds(9, 10), name = "a"}, .Ident_Name)
	imp_spec := alloc_node(&p, ast.Import_Specifier{
		span     = sp.from_bounds(9, 10),
		imported = imp_imported,
		local    = imp_local,
	}, .Import_Specifier)
	imp_specs := [1]ast.Import_Decl_Spec{imp_spec}
	imp_src := alloc_node(&p, ast.String_Literal{
		span  = sp.from_bounds(18, 23),
		value = str.JS_String("dep"),
		raw   = `"dep"`,
	}, .String_Literal)
	imp_decl := alloc_node(&p, ast.Import_Declaration{
		span       = sp.from_bounds(0, 24),
		specifiers = imp_specs[:],
		source     = imp_src,
	}, .Import_Declaration)
	visit_import_declaration(&p.module_builder, &p, imp_decl)

	exp_a_loc := alloc_node(&p, ast.Ident_Name{span = sp.from_bounds(34, 35), name = "a"}, .Ident_Name)
	exp_a := alloc_node(&p, ast.Export_Specifier{
		span     = sp.from_bounds(34, 35),
		local    = exp_a_loc,
		exported = exp_a_loc,
	}, .Export_Specifier)
	exp_l1_loc := alloc_node(&p, ast.Ident_Name{span = sp.from_bounds(37, 45), name = "localVar"}, .Ident_Name)
	exp_l1 := alloc_node(&p, ast.Export_Specifier{
		span     = sp.from_bounds(37, 45),
		local    = exp_l1_loc,
		exported = exp_l1_loc,
	}, .Export_Specifier)
	exp_l2_loc := alloc_node(&p, ast.Ident_Name{span = sp.from_bounds(47, 55), name = "localVar"}, .Ident_Name)
	exp_l2 := alloc_node(&p, ast.Export_Specifier{
		span     = sp.from_bounds(47, 55),
		local    = exp_l2_loc,
		exported = exp_l2_loc,
	}, .Export_Specifier)
	exp_specs := [3]^ast.Export_Specifier{exp_a, exp_l1, exp_l2}
	exp_named := alloc_node(&p, ast.Export_Named_Declaration{
		span       = sp.from_bounds(25, 58),
		specifiers = exp_specs[:],
	}, .Export_Named_Declaration)
	visit_export_named_declaration(&p.module_builder, &p, exp_named)

	mr := module_builder_build(&p.module_builder, &p)
	testing.expect(t, mr.has_module_syntax, "has_module_syntax must be true")
	testing.expect_value(t, len(mr.import_entries), 1)
	// `a` must resolve from local export to indirect export per ParseModule step 10!
	testing.expect_value(t, len(mr.indirect_export_entries), 1)
	testing.expect_value(t, string(mr.indirect_export_entries[0].module_request.name), "dep")
	testing.expect_value(t, len(mr.local_export_entries), 2)
	// Duplicate `localVar` export must emit DIAG_P_DUPLICATE_EXPORT with Prev_Decl label.
	testing.expect_value(t, len(bag.items), 1)
	testing.expect_value(t, bag.items[0].code, diag.DIAG_P_DUPLICATE_EXPORT)
	testing.expect_value(t, len(bag.items[0].labels), 1)
	testing.expect_value(t, bag.items[0].labels[0].kind, diag.Label_Kind.Prev_Decl)
}

@(test)
test_merge_conflict_detection :: proc(t: ^testing.T) {
	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, arena.allocator(&a))
	testing.expect_value(t, bag_err, runtime.Allocator_Error.None)

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "c.js", "<<<<<<< HEAD\n", source.descriptor_js(.Script))
	testing.expect(t, sf_err == nil, "from_string ok")

	p: Parser
	_parser_init(&p, &a, &sf, &bag, {}, {})
	p.cur_tok = lexer.first_token(&p.lex)
	unexpected(&p)

	testing.expect(t, has_fatal_error(&p), "merge conflict must set fatal error")
	testing.expect_value(t, p.fatal_diag.code, diag.DIAG_P_MERGE_CONFLICT)
	testing.expect_value(t, p.fatal_diag.found, "<<<<<<<")
}
