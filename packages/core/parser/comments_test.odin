package parser

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"

// Expected attachment for a single comment (matched by source text, placement, owner kind, and owner text).
@(private = "file")
_Expected_Attachment :: struct {
	comment_text: string,
	placement:    ast.Comment_Placement,
	owner_kind:   ast.Ast_Kind,
	owner_text:   string,
}

@(private = "file")
_Node_Info :: struct {
	kind: ast.Ast_Kind,
	span: sp.Span,
}

@(private = "file")
_Collect_Ctx :: struct {
	nodes: ^map[rawptr]_Node_Info,
}

@(private = "file")
_collect_enter :: proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
	c := (^_Collect_Ctx)(ctx.user_data)
	ptr := ast.node_rawptr(node)
	if ptr != nil {
		c.nodes[ptr] = _Node_Info{
			kind = ast.node_kind(node),
			span = ast.node_span(node),
		}
	}
	return .Continue
}

// Parse src, run attach_program_comments under panic_allocator, verify EVERY Comment_Table invariant,
// and assert every comment's exact (placement, owner_kind, owner_text).
@(private = "file")
_check_comment_attachments :: proc(
	t: ^testing.T,
	src: string,
	expected: []_Expected_Attachment,
	module_kind := source.Module_Kind.Module,
	opts := Parse_Options{},
	allow_errors := false,
	loc := #caller_location,
) {
	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None, loc = loc)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, arena.allocator(&a))
	testing.expect_value(t, bag_err, runtime.Allocator_Error.None, loc = loc)

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "test.mjs", src, source.descriptor_js(module_kind))
	testing.expect(t, sf_err == nil, "from_string should succeed", loc = loc)

	// Prove zero implicit context.allocator use in parse + attach_program_comments.
	res: Parse_Result
	{
		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev_alloc

		res = parse(&a, &sf, &bag, opts)
		attach_program_comments(&a, &sf, res.program)
	}

	if !allow_errors {
		testing.expect(t, !res.has_errors, "unexpected parse error", loc = loc)
	}
	testing.expect(t, res.program != nil, "program must be non-nil", loc = loc)

	_verify_table_invariants(t, &a, &sf, res.program, expected, loc)
}

@(private = "file")
_verify_table_invariants :: proc(
	t: ^testing.T,
	a: ^arena.Arena,
	sf: ^source.Source_File,
	prog: ^ast.Program,
	expected: []_Expected_Attachment,
	loc := #caller_location,
) {
	alloc := arena.allocator(a)

	// Collect every AST node reachable from prog via ast.walk_program.
	nodes := make(map[rawptr]_Node_Info, 64, alloc)
	collect_data := _Collect_Ctx{nodes = &nodes}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &collect_data)
	visitor := ast.Visitor{enter_node = _collect_enter}
	ast.walk_program(prog, &visitor, &wctx)

	tbl := &prog.comment_table
	n_comments := len(prog.comments)

	// Track per-comment attachment owner & placement to verify exact-once coverage.
	Owner_Rec :: struct {
		seen:      int,
		node_ptr:  rawptr,
		placement: ast.Comment_Placement,
	}
	owners, _ := make([]Owner_Rec, n_comments, alloc)

	// 1. Entries sorted strictly ascending by uintptr(node_ptr), all non-nil, no Hashbang.
	for entry, i in tbl.entries {
		testing.expect(t, entry.node_ptr != nil, "entry.node_ptr must be non-nil", loc = loc)
		if i > 0 {
			testing.expect(
				t,
				uintptr(tbl.entries[i - 1].node_ptr) < uintptr(entry.node_ptr),
				"Comment_Table.entries must be strictly ascending by uintptr(node_ptr)",
				loc = loc,
			)
		}
		info, exists := nodes[entry.node_ptr]
		testing.expect(t, exists, "entry.node_ptr must exist in AST", loc = loc)
		testing.expect(t, info.kind != .Hashbang, "Hashbang must never appear in Comment_Table", loc = loc)

		placements := [3]ast.Comment_Placement{.Leading, .Trailing, .Dangling}
		for pl in placements {
			got := ast.node_comments(tbl, entry.node_ptr, pl)
			for idx_val, k in got {
				testing.expect(t, int(idx_val) < n_comments, "comment index in bounds", loc = loc)
				if k > 0 {
					testing.expect(
						t,
						got[k - 1] < idx_val,
						"comment indices per placement must be strictly ascending (source order)",
						loc = loc,
					)
				}
				owners[idx_val].seen += 1
				owners[idx_val].node_ptr = entry.node_ptr
				owners[idx_val].placement = pl
			}
		}
	}

	// 2. Every comment attached exactly once.
	for owner, idx in owners {
		testing.expect_value(t, owner.seen, 1, loc = loc)
		_ = idx
	}

	// 3. Total indices matches comment count.
	testing.expect_value(t, len(tbl.indices), n_comments, loc = loc)

	// 4. Match expected attachments when provided.
	if expected != nil {
		testing.expect_value(t, n_comments, len(expected), loc = loc)
		if n_comments == len(expected) {
			for exp, idx in expected {
				c := prog.comments[idx]
				c_text, _ := source.slice(sf, c.span)
				testing.expect_value(t, c_text, exp.comment_text, loc = loc)
				testing.expect_value(t, owners[idx].placement, exp.placement, loc = loc)
				info := nodes[owners[idx].node_ptr]
				testing.expect_value(t, info.kind, exp.owner_kind, loc = loc)
				o_text, _ := source.slice(sf, info.span)
				testing.expect_value(t, o_text, exp.owner_text, loc = loc)
			}
		}
	}
}

@(test)
test_comments_empty_and_nil_guards :: proc(t: ^testing.T) {
	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, arena.allocator(&a))
	testing.expect_value(t, bag_err, runtime.Allocator_Error.None)

	// Nil program must be a no-op.
	attach_program_comments(&a, nil, nil)

	// Zero-comment program produces empty table in O(1).
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "empty.js", "const x = 1;", source.descriptor_js(.Module))
	testing.expect(t, sf_err == nil, "from_string ok")

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	res := parse(&a, &sf, &bag)
	attach_program_comments(&a, &sf, res.program)
	testing.expect_value(t, len(res.program.comment_table.entries), 0)
	testing.expect_value(t, len(res.program.comment_table.indices), 0)
	testing.expect(t, ast.node_comments(&res.program.comment_table, rawptr(res.program), .Dangling) == nil, "no comments")
}

@(test)
test_comments_statements_and_directives :: proc(t: ^testing.T) {
	// Empty program -> Dangling on Program.
	_check_comment_attachments(
		t,
		"/* only */",
		[]_Expected_Attachment{
			{"/* only */", .Dangling, .Program, "/* only */"},
		},
	)

	// Leading, trailing, inline leading, and end-of-file trailing.
	_check_comment_attachments(
		t,
		"// a\nfoo(); // b\n/* c */ bar();\n// d",
		[]_Expected_Attachment{
			{"// a", .Leading, .Expr_Stmt, "foo();"},
			{"// b", .Trailing, .Expr_Stmt, "foo();"},
			{"/* c */", .Leading, .Expr_Stmt, "bar();"},
			{"// d", .Trailing, .Expr_Stmt, "bar();"},
		},
	)

	// Directive with trailing comment inside before semicolon + next statement leading comment.
	_check_comment_attachments(
		t,
		"'use strict' /* d */;\n// next\nfoo",
		[]_Expected_Attachment{
			{"/* d */", .Trailing, .String_Literal, "'use strict'"},
			{"// next", .Leading, .Expr_Stmt, "foo"},
		},
	)

	// Function directive trailing comment.
	_check_comment_attachments(
		t,
		"function f() { 'use strict'; // c\n}",
		[]_Expected_Attachment{
			{"// c", .Trailing, .Directive, "'use strict';"},
		},
	)

	// JSDoc leading comment on function declaration.
	_check_comment_attachments(
		t,
		"/** Computes sum */\nfunction add(a, b) { return a + b; }",
		[]_Expected_Attachment{
			{"/** Computes sum */", .Leading, .Function_Node, "function add(a, b) { return a + b; }"},
		},
	)
}

@(test)
test_comments_comma_lists_and_runs :: proc(t: ^testing.T) {
	// Call arguments: comma-trailing vs comma-leading vs next-line leading.
	_check_comment_attachments(
		t,
		"f(\n  a, // c\n  b,\n);",
		[]_Expected_Attachment{
			{"// c", .Trailing, .Ident_Ref, "a"},
		},
	)
	_check_comment_attachments(
		t,
		"f(a, /* c */ b);",
		[]_Expected_Attachment{
			{"/* c */", .Leading, .Ident_Ref, "b"},
		},
	)
	_check_comment_attachments(
		t,
		"f(\n  a,\n  // c\n  b,\n);",
		[]_Expected_Attachment{
			{"// c", .Leading, .Ident_Ref, "b"},
		},
	)
	_check_comment_attachments(
		t,
		"f(\n  a, /* x */ // c\n  b,\n);",
		[]_Expected_Attachment{
			{"/* x */", .Trailing, .Ident_Ref, "a"},
			{"// c", .Trailing, .Ident_Ref, "a"},
		},
	)
	_check_comment_attachments(
		t,
		"f(\n  a,\n  /* x */ // c\n  b,\n);",
		[]_Expected_Attachment{
			{"/* x */", .Leading, .Ident_Ref, "b"},
			{"// c", .Leading, .Ident_Ref, "b"},
		},
	)

	// Array, Object, Formal_Parameters, Variable_Declaration, Array_Assign_Target comma-trailing.
	_check_comment_attachments(
		t,
		"x = [\n  a, // c\n  b,\n];",
		[]_Expected_Attachment{
			{"// c", .Trailing, .Ident_Ref, "a"},
		},
	)
	_check_comment_attachments(
		t,
		"x = {\n  a: 1, // c\n  b: 2,\n};",
		[]_Expected_Attachment{
			{"// c", .Trailing, .Object_Property, "a: 1"},
		},
	)
	_check_comment_attachments(
		t,
		"function f(\n  a, // c\n  b,\n) {}",
		[]_Expected_Attachment{
			{"// c", .Trailing, .Formal_Parameter, "a"},
		},
	)
	_check_comment_attachments(
		t,
		"let a = 1, // c\n  b = 2;",
		[]_Expected_Attachment{
			{"// c", .Trailing, .Variable_Declarator, "a = 1"},
		},
	)
	_check_comment_attachments(
		t,
		"[\n  a, // c\n  b,\n] = x;",
		[]_Expected_Attachment{
			{"// c", .Trailing, .Ident_Ref, "a"},
		},
	)

	// Multi-comment runs split between trailing and leading!
	_check_comment_attachments(
		t,
		"foo(); /* t1 */ // t2\n/* l1 */ bar();",
		[]_Expected_Attachment{
			{"/* t1 */", .Trailing, .Expr_Stmt, "foo();"},
			{"// t2", .Trailing, .Expr_Stmt, "foo();"},
			{"/* l1 */", .Leading, .Expr_Stmt, "bar();"},
		},
	)
	_check_comment_attachments(
		t,
		"foo(); /* x */ bar();",
		[]_Expected_Attachment{
			{"/* x */", .Leading, .Expr_Stmt, "bar();"},
		},
	)
	_check_comment_attachments(
		t,
		"foo();\n/* x */ // c\nbar();",
		[]_Expected_Attachment{
			{"/* x */", .Leading, .Expr_Stmt, "bar();"},
			{"// c", .Leading, .Expr_Stmt, "bar();"},
		},
	)
	_check_comment_attachments(
		t,
		"x = a /* x */ + // c\n  b;",
		[]_Expected_Attachment{
			{"/* x */", .Trailing, .Ident_Ref, "a"},
			{"// c", .Leading, .Ident_Ref, "b"},
		},
	)
	_check_comment_attachments(
		t,
		"function f() {\n  foo(); // a \n  // b\n}",
		[]_Expected_Attachment{
			{"// a ", .Trailing, .Expr_Stmt, "foo();"},
			{"// b", .Trailing, .Expr_Stmt, "foo();"},
		},
	)
}

@(test)
test_comments_dangling_empty_containers :: proc(t: ^testing.T) {
	// Empty Formal_Parameters & Function_Body.
	_check_comment_attachments(
		t,
		"function f(/* params */) { /* body */ }",
		[]_Expected_Attachment{
			{"/* params */", .Dangling, .Formal_Parameters, "(/* params */)"},
			{"/* body */", .Dangling, .Function_Body, "{ /* body */ }"},
		},
	)

	// Empty Block_Stmt.
	_check_comment_attachments(
		t,
		"{ /* empty block */ }",
		[]_Expected_Attachment{
			{"/* empty block */", .Dangling, .Block_Stmt, "{ /* empty block */ }"},
		},
	)

	// Empty Array_Expr & Object_Expr.
	_check_comment_attachments(
		t,
		"const x = [/* empty */]; const y = {/* empty */};",
		[]_Expected_Attachment{
			{"/* empty */", .Dangling, .Array_Expr, "[/* empty */]"},
			{"/* empty */", .Dangling, .Object_Expr, "{/* empty */}"},
		},
	)

	// Empty Class_Body.
	_check_comment_attachments(
		t,
		"class C {\n  // only\n}",
		[]_Expected_Attachment{
			{"// only", .Dangling, .Class_Body, "{\n  // only\n}"},
		},
	)

	// Empty Switch_Stmt.
	_check_comment_attachments(
		t,
		"switch (x) {\n  // only\n}",
		[]_Expected_Attachment{
			{"// only", .Dangling, .Switch_Stmt, "switch (x) {\n  // only\n}"},
		},
	)

	// Empty Static_Block (both before '{' and inside '{ }').
	_check_comment_attachments(
		t,
		"class A { static /* s */ { /* in */ } }",
		[]_Expected_Attachment{
			{"/* s */", .Dangling, .Static_Block, "static /* s */ { /* in */ }"},
			{"/* in */", .Dangling, .Static_Block, "static /* s */ { /* in */ }"},
		},
	)

	// Empty class element between semicolons -> Dangling on Class_Body.
	_check_comment_attachments(
		t,
		"class C {\n  a() {}\n  ; /* x */ ;\n  b() {}\n}",
		[]_Expected_Attachment{
			{"/* x */", .Dangling, .Class_Body, "{\n  a() {}\n  ; /* x */ ;\n  b() {}\n}"},
		},
	)
}

@(test)
test_comments_expressions_operators_and_templates :: proc(t: ^testing.T) {
	// Call args & binary ops.
	_check_comment_attachments(
		t,
		"foo(a, /* b */ b /* after b */, c)",
		[]_Expected_Attachment{
			{"/* b */", .Leading, .Ident_Ref, "b"},
			{"/* after b */", .Trailing, .Ident_Ref, "b"},
		},
	)
	_check_comment_attachments(
		t,
		"let x = /* before */ 1 + /* mid */ 2;",
		[]_Expected_Attachment{
			{"/* before */", .Leading, .Binary_Expr, "1 + /* mid */ 2"},
			{"/* mid */", .Leading, .Numeric_Literal, "2"},
		},
	)

	// Template literal interleaved quasis & expressions!
	_check_comment_attachments(
		t,
		"`a${/* in */ b}c`",
		[]_Expected_Attachment{
			{"/* in */", .Leading, .Ident_Ref, "b"},
		},
	)
	_check_comment_attachments(
		t,
		"`a${b /* after */}c${/* d */ d}e`",
		[]_Expected_Attachment{
			{"/* after */", .Trailing, .Ident_Ref, "b"},
			{"/* d */", .Leading, .Ident_Ref, "d"},
		},
	)

	// Before tokens (if/while/switch/binary/conditional/parens).
	_check_comment_attachments(
		t,
		"if (/* a */ x /* b */) {} while (y /* c */\n) {}",
		[]_Expected_Attachment{
			{"/* a */", .Leading, .Ident_Ref, "x"},
			{"/* b */", .Trailing, .Ident_Ref, "x"},
			{"/* c */", .Trailing, .Ident_Ref, "y"},
		},
	)
	_check_comment_attachments(
		t,
		"a /* a */ + b * c /* c */ - d;",
		[]_Expected_Attachment{
			{"/* a */", .Trailing, .Ident_Ref, "a"},
			{"/* c */", .Trailing, .Binary_Expr, "a /* a */ + b * c"},
		},
	)
	_check_comment_attachments(
		t,
		"a /* a */ ? b /* b */ : c;",
		[]_Expected_Attachment{
			{"/* a */", .Trailing, .Ident_Ref, "a"},
			{"/* b */", .Trailing, .Ident_Ref, "b"},
		},
	)
	_check_comment_attachments(
		t,
		"x = (/* a */ y /* b */); z = (/* c */ y, w /* d */);",
		[]_Expected_Attachment{
			{"/* a */", .Leading, .Ident_Ref, "y"},
			{"/* b */", .Trailing, .Ident_Ref, "y"},
			{"/* c */", .Leading, .Sequence_Expr, "y, w"},
			{"/* d */", .Trailing, .Sequence_Expr, "y, w"},
		},
	)

	// Unicode NBSP whitespace between comment and identifier!
	_check_comment_attachments(
		t,
		"x = [/* a */\u00A0a];",
		[]_Expected_Attachment{
			{"/* a */", .Leading, .Ident_Ref, "a"},
		},
	)

	// Object property boundaries.
	_check_comment_attachments(
		t,
		"x = { a: /* v */ 1 // c\n};",
		[]_Expected_Attachment{
			{"/* v */", .Leading, .Numeric_Literal, "1"},
			{"// c", .Trailing, .Object_Property, "a: /* v */ 1"},
		},
	)
	_check_comment_attachments(
		t,
		"x = { a: 1, // c\n};",
		[]_Expected_Attachment{
			{"// c", .Trailing, .Object_Property, "a: 1"},
		},
	)
}

@(test)
test_comments_bindings_shorthand_and_elisions :: proc(t: ^testing.T) {
	// Shorthand Binding_Property with default initializer must skip duplicate key span!
	_check_comment_attachments(
		t,
		"const { a /* c */ = b } = x;",
		[]_Expected_Attachment{
			{"/* c */", .Trailing, .Binding_Ident, "a"},
		},
	)
	_check_comment_attachments(
		t,
		"const { a = b /* c */ + d } = x;",
		[]_Expected_Attachment{
			{"/* c */", .Trailing, .Ident_Ref, "b"},
		},
	)
	_check_comment_attachments(
		t,
		"const {\n  a, // c\n  b,\n} = x;",
		[]_Expected_Attachment{
			{"// c", .Trailing, .Binding_Property, "a"},
		},
	)

	// Elisions in array patterns & array expressions.
	_check_comment_attachments(
		t,
		"const [/* a */ , /* b */ , // c\n d] = x;",
		[]_Expected_Attachment{
			{"/* a */", .Leading, .Elision, ""},
			{"/* b */", .Leading, .Elision, ""},
			{"// c", .Trailing, .Elision, ""},
		},
	)
	_check_comment_attachments(
		t,
		"const [a, , // c\n b] = x;",
		[]_Expected_Attachment{
			{"// c", .Trailing, .Elision, ""},
		},
	)

	// Destructuring assignment shorthand & cover grammar.
	_check_comment_attachments(
		t,
		"({ a /* a */ = 1, b: /* b */ c } = d);",
		[]_Expected_Attachment{
			{"/* a */", .Trailing, .Ident_Ref, "a"},
			{"/* b */", .Leading, .Ident_Ref, "c"},
		},
	)

	// Shorthand Object_Property (CoverInitializedName, not destructuring) -> Dangling Object_Property.
	_check_comment_attachments(
		t,
		"({ a = /* d */ 1 });",
		[]_Expected_Attachment{
			{"/* d */", .Dangling, .Object_Property, "a = /* d */ 1"},
		},
		allow_errors = true,
	)
}

@(test)
test_comments_classes_switch_and_decorators :: proc(t: ^testing.T) {
	// Class elements.
	_check_comment_attachments(
		t,
		"class C {\n  // a\n  a() {} // after a\n  /* b */ b = 1;\n  // end\n}",
		[]_Expected_Attachment{
			{"// a", .Leading, .Method_Definition, "a() {}"},
			{"// after a", .Trailing, .Method_Definition, "a() {}"},
			{"/* b */", .Leading, .Property_Definition, "b = 1;"},
			{"// end", .Trailing, .Property_Definition, "b = 1;"},
		},
	)

	// Switch cases.
	_check_comment_attachments(
		t,
		"switch (x) {\n  // a\n  case 1:\n    foo();\n    // falls through\n  case 2: // two\n    bar();\n  // end\n}",
		[]_Expected_Attachment{
			{"// a", .Leading, .Switch_Case, "case 1:\n    foo();"},
			{"// falls through", .Leading, .Switch_Case, "case 2: // two\n    bar();"},
			{"// two", .Leading, .Expr_Stmt, "bar();"},
			{"// end", .Trailing, .Switch_Case, "case 2: // two\n    bar();"},
		},
	)

	// Decorated exported class + JSDoc!
	_check_comment_attachments(
		t,
		"/** doc */\n@dec export class C {}",
		[]_Expected_Attachment{
			{"/** doc */", .Leading, .Export_Declaration, "@dec export class C {}"},
		},
	)
	_check_comment_attachments(
		t,
		"foo(); // after foo\n@dec export class C {}",
		[]_Expected_Attachment{
			{"// after foo", .Trailing, .Expr_Stmt, "foo();"},
		},
	)
	_check_comment_attachments(
		t,
		"foo();\n/** doc */\n@dec export default class C {}",
		[]_Expected_Attachment{
			{"/** doc */", .Leading, .Export_Default_Declaration, "@dec export default class C {}"},
		},
	)
	_check_comment_attachments(
		t,
		"@dec(a /* c */ + b) export class C {}",
		[]_Expected_Attachment{
			{"/* c */", .Trailing, .Ident_Ref, "a"},
		},
	)
}

@(test)
test_comments_annotations_pure_and_no_side_effects :: proc(t: ^testing.T) {
	// Applied @__PURE__ & #__NO_SIDE_EFFECTS__ attach as Leading on the target call/new/function/arrow!
	_check_comment_attachments(
		t,
		"/* @__PURE__ */ foo(); /* #__NO_SIDE_EFFECTS__ */ function g() {}",
		[]_Expected_Attachment{
			{"/* @__PURE__ */", .Leading, .Call_Expr, "foo()"},
			{"/* #__NO_SIDE_EFFECTS__ */", .Leading, .Function_Node, "function g() {}"},
		},
	)
	_check_comment_attachments(
		t,
		"// c\n/* @__PURE__ */ foo();",
		[]_Expected_Attachment{
			{"// c", .Leading, .Expr_Stmt, "foo();"},
			{"/* @__PURE__ */", .Leading, .Call_Expr, "foo()"},
		},
	)
	_check_comment_attachments(
		t,
		"x = /* @__PURE__ */ new Foo();",
		[]_Expected_Attachment{
			{"/* @__PURE__ */", .Leading, .New_Expr, "new Foo()"},
		},
	)
	_check_comment_attachments(
		t,
		"export default /* #__NO_SIDE_EFFECTS__ */ function f() {}",
		[]_Expected_Attachment{
			{"/* #__NO_SIDE_EFFECTS__ */", .Leading, .Function_Node, "function f() {}"},
		},
	)

	// Annotations after comma separators: applied -> Leading on next; unapplied -> Trailing on prev!
	_check_comment_attachments(
		t,
		"f(a, /* @__PURE__ */\n  g());",
		[]_Expected_Attachment{
			{"/* @__PURE__ */", .Leading, .Call_Expr, "g()"},
		},
	)
	_check_comment_attachments(
		t,
		"[a, /* #__NO_SIDE_EFFECTS__ */\n  () => {}];",
		[]_Expected_Attachment{
			{"/* #__NO_SIDE_EFFECTS__ */", .Leading, .Arrow_Function_Expr, "() => {}"},
		},
	)
	_check_comment_attachments(
		t,
		"f(a, /* @__PURE__ */\n  b);",
		[]_Expected_Attachment{
			{"/* @__PURE__ */", .Trailing, .Ident_Ref, "a"},
		},
	)
	_check_comment_attachments(
		t,
		"let a = 1, /* @__PURE__ */\n  b = f();",
		[]_Expected_Attachment{
			{"/* @__PURE__ */", .Trailing, .Variable_Declarator, "a = 1"},
		},
	)
}

@(test)
test_comments_hashbang_excluded :: proc(t: ^testing.T) {
	// Hashbang + only comment -> Dangling on Program, Hashbang never in Comment_Table.
	_check_comment_attachments(
		t,
		"#!/usr/bin/env node\n// only\n",
		[]_Expected_Attachment{
			{"// only", .Dangling, .Program, "#!/usr/bin/env node\n// only\n"},
		},
	)

	// Hashbang + comment + statement -> Leading on Expr_Stmt, Hashbang never in Comment_Table.
	_check_comment_attachments(
		t,
		"#!/usr/bin/env node\n// lead\nfoo();",
		[]_Expected_Attachment{
			{"// lead", .Leading, .Expr_Stmt, "foo();"},
		},
	)
}

@(test)
test_comments_omit_parens_and_embedded_section :: proc(t: ^testing.T) {
	// With omit_parens = true, ')' before ',' still allows same-line trailing comma attachment!
	_check_comment_attachments(
		t,
		"f((a), // c\n  b);",
		[]_Expected_Attachment{
			{"// c", .Trailing, .Ident_Ref, "a"},
		},
		opts = Parse_Options{omit_parens = true},
	)

	// Embedded script section via parse_section (non-zero host base_offset).
	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, arena.allocator(&a))
	testing.expect_value(t, bag_err, runtime.Allocator_Error.None)

	host_src := "<script>\n// lead\nfoo(); // trail\nbar();\n</script>"
	host_sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "App.svelte", host_src, source.descriptor_js(.Module))
	testing.expect(t, sf_err == nil, "from_string ok")

	sec_start := u32(len("<script>\n"))
	sec_end := u32(strings.index(host_src, "</script>"))

	sec_desc := source.descriptor_js(.Module)
	sec_desc.base_offset = sec_start
	sec_sf := source.Source_File{
		text = host_src[sec_start:sec_end],
		path = host_sf.path,
		desc = sec_desc,
		id   = host_sf.id,
	}

	res: Parse_Result
	{
		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev_alloc

		res = parse_section(&a, &host_sf, sp.from_bounds(sec_start, sec_end), source.descriptor_js(.Module), &bag)
		attach_program_comments(&a, &sec_sf, res.program)
	}
	testing.expect(t, !res.has_errors, "section parse ok")
	_verify_table_invariants(
		t,
		&a,
		&sec_sf,
		res.program,
		[]_Expected_Attachment{
			{"// lead", .Leading, .Expr_Stmt, "foo();"},
			{"// trail", .Trailing, .Expr_Stmt, "foo();"},
		},
	)
}

@(test)
test_comments_spill_buffer_and_binary_search :: proc(t: ^testing.T) {
	// Generate > _INLINE_RECORDS (150 comments across statements & nested blocks) to test
	// arena spill allocation, exponential gallop + binary search in _find_span_end, and full invariants.
	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	alloc := arena.allocator(&a)
	sb := strings.builder_make(0, 4096, alloc)
	strings.write_string(&sb, "function big() {\n")
	for i in 0 ..< 75 {
		fmt.sbprintf(&sb, "  // lead_%d\n  f(%d); // trail_%d\n", i, i, i)
	}
	strings.write_string(&sb, "}\n")
	src := strings.to_string(sb)

	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, alloc)
	testing.expect_value(t, bag_err, runtime.Allocator_Error.None)

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "big.mjs", src, source.descriptor_js(.Module))
	testing.expect(t, sf_err == nil, "from_string ok")

	res: Parse_Result
	{
		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev_alloc

		res = parse(&a, &sf, &bag)
		attach_program_comments(&a, &sf, res.program)
	}
	testing.expect(t, !res.has_errors, "big parse ok")
	testing.expect_value(t, len(res.program.comments), 150)

	// Verify all Comment_Table invariants on all 150 comments.
	_verify_table_invariants(t, &a, &sf, res.program, nil)

	// Spot-check first and last statements inside big().
	fn := res.program.body[0].(^ast.Function_Node)
	testing.expect_value(t, len(fn.body.statements), 75)

	first_stmt_ptr := ast.stmt_rawptr(fn.body.statements[0])
	first_lead := ast.node_comments(&res.program.comment_table, first_stmt_ptr, .Leading)
	first_trail := ast.node_comments(&res.program.comment_table, first_stmt_ptr, .Trailing)
	testing.expect_value(t, len(first_lead), 1)
	testing.expect_value(t, len(first_trail), 1)
	testing.expect_value(t, first_lead[0], u32(0))
	testing.expect_value(t, first_trail[0], u32(1))

	last_stmt_ptr := ast.stmt_rawptr(fn.body.statements[74])
	last_lead := ast.node_comments(&res.program.comment_table, last_stmt_ptr, .Leading)
	last_trail := ast.node_comments(&res.program.comment_table, last_stmt_ptr, .Trailing)
	testing.expect_value(t, len(last_lead), 1)
	testing.expect_value(t, len(last_trail), 1)
	testing.expect_value(t, last_lead[0], u32(148))
	testing.expect_value(t, last_trail[0], u32(149))
}

@(test)
test_comments_synthetic_ts_this_param_and_oxc_export_decorators :: proc(t: ^testing.T) {
	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	alloc := arena.allocator(&a)

	// 1. Synthetic TS Function_Node with this_param inside Formal_Parameters span:
	//    `function f(this: P, // t\n a) {}`
	//     01234567890123456789012345678901
	src1 := "function f(this: P, // t\n a) {}"
	sf1, _ := source.from_string(sp.SOURCE_ID_FIRST, "this.ts", src1, source.descriptor_ts(.Module))

	fn_name, _ := ast.alloc_node(ast.Binding_Ident{span = sp.from_bounds(9, 10), name = "f"}, alloc)
	p_ref, _ := ast.alloc_node(ast.Ident_Ref{span = sp.from_bounds(17, 18), name = "P"}, alloc)
	p_tref, _ := ast.alloc_node(ast.Ts_Type_Reference{span = sp.from_bounds(17, 18), type_name = p_ref}, alloc)
	p_ann, _ := ast.alloc_node(ast.Ts_Type_Annotation{span = sp.from_bounds(15, 18), type_annotation = p_tref}, alloc)
	this_p, _ := ast.alloc_node(ast.Ts_This_Parameter{
		span            = sp.from_bounds(11, 18),
		this_span       = sp.from_bounds(11, 15),
		type_annotation = p_ann,
	}, alloc)

	a_bind, _ := ast.alloc_node(ast.Binding_Ident{span = sp.from_bounds(26, 27), name = "a"}, alloc)
	param_a, _ := ast.alloc_node(ast.Formal_Parameter{span = sp.from_bounds(26, 27), pattern = a_bind}, alloc)
	param_items, _ := arena.alloc_slice(&a, ^ast.Formal_Parameter, 1)
	param_items[0] = param_a
	params, _ := ast.alloc_node(ast.Formal_Parameters{
		span  = sp.from_bounds(10, 28),
		items = param_items,
	}, alloc)
	body, _ := ast.alloc_node(ast.Function_Body{span = sp.from_bounds(29, 31)}, alloc)
	fn, _ := ast.alloc_node(ast.Function_Node{
		span       = sp.from_bounds(0, 31),
		name       = fn_name,
		this_param = this_p,
		params     = params,
		body       = body,
	}, alloc)
	stmts1, _ := arena.alloc_slice(&a, ast.Stmt, 1)
	stmts1[0] = fn
	comments1, _ := arena.alloc_slice(&a, ast.Comment, 1)
	comments1[0] = ast.Comment{
		span         = sp.from_bounds(20, 24),
		content_span = sp.from_bounds(22, 24),
		kind         = .Line,
		flags        = {.Followed_By_Newline},
	}
	prog1, _ := ast.alloc_node(ast.Program{
		span     = sp.from_bounds(0, u32(len(src1))),
		body     = stmts1,
		comments = comments1,
	}, alloc)

	{
		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev_alloc
		attach_program_comments(&a, &sf1, prog1)
	}

	this_trail := ast.node_comments(&prog1.comment_table, rawptr(this_p), .Trailing)
	testing.expect_value(t, len(this_trail), 1)
	testing.expect_value(t, this_trail[0], u32(0))

	// 2. Synthetic Oxc-style Export_Declaration where @dec precedes `export` span:
	//    `/** doc */\n@dec export class C {}`
	//     0123456789 0 1234567890123456789012
	src2 := "/** doc */\n@dec export class C {}"
	sf2, _ := source.from_string(sp.SOURCE_ID_FIRST, "dec.ts", src2, source.descriptor_ts(.Module))

	dec_id, _ := ast.alloc_node(ast.Ident_Ref{span = sp.from_bounds(12, 15), name = "dec"}, alloc)
	dec, _ := ast.alloc_node(ast.Decorator{span = sp.from_bounds(11, 15), expression = dec_id}, alloc)
	decs, _ := arena.alloc_slice(&a, ^ast.Decorator, 1)
	decs[0] = dec
	cls_name, _ := ast.alloc_node(ast.Binding_Ident{span = sp.from_bounds(29, 30), name = "C"}, alloc)
	cls_body, _ := ast.alloc_node(ast.Class_Body{span = sp.from_bounds(31, 33)}, alloc)
	cls, _ := ast.alloc_node(ast.Class_Node{
		span       = sp.from_bounds(23, 33),
		decorators = decs,
		name       = cls_name,
		body       = cls_body,
	}, alloc)
	exp_decl, _ := ast.alloc_node(ast.Export_Declaration{
		span        = sp.from_bounds(16, 33), // starts at `export`, AFTER `@dec`!
		declaration = cls,
	}, alloc)
	stmts2, _ := arena.alloc_slice(&a, ast.Stmt, 1)
	stmts2[0] = exp_decl
	comments2, _ := arena.alloc_slice(&a, ast.Comment, 1)
	comments2[0] = ast.Comment{
		span         = sp.from_bounds(0, 10),
		content_span = sp.from_bounds(2, 8),
		kind         = .Block,
		flags        = {.Is_Jsdoc, .Followed_By_Newline},
	}
	prog2, _ := ast.alloc_node(ast.Program{
		span     = sp.from_bounds(0, u32(len(src2))),
		body     = stmts2,
		comments = comments2,
	}, alloc)

	{
		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev_alloc
		attach_program_comments(&a, &sf2, prog2)
	}

	exp_lead := ast.node_comments(&prog2.comment_table, rawptr(exp_decl), .Leading)
	testing.expect_value(t, len(exp_lead), 1)
	testing.expect_value(t, exp_lead[0], u32(0))
}

@(test)
test_comments_parse_option_attach_comments :: proc(t: ^testing.T) {
	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	src := "// lead\nfoo(); // trail\n/* before bar */ bar();"
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "auto.mjs", src, source.descriptor_js(.Module))
	testing.expect(t, sf_err == nil, "from_string ok")

	// 1. attach_comments = false (default) leaves prog.comment_table empty while preserving prog.comments.
	{
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		res := parse(&a, &sf, &bag, Parse_Options{attach_comments = false})
		context.allocator = prev_alloc

		testing.expect(t, !res.has_errors, "parse without attach_comments should succeed")
		testing.expect_value(t, len(res.program.comments), 3)
		testing.expect_value(t, len(res.program.comment_table.entries), 0)
		testing.expect_value(t, len(res.program.comment_table.indices), 0)
	}

	// 2. attach_comments = true populates prog.comment_table automatically inside parse().
	{
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		res := parse(&a, &sf, &bag, Parse_Options{attach_comments = true})
		context.allocator = prev_alloc

		testing.expect(t, !res.has_errors, "parse with attach_comments should succeed")
		expected := []_Expected_Attachment{
			{"// lead", .Leading, .Expr_Stmt, "foo();"},
			{"// trail", .Trailing, .Expr_Stmt, "foo();"},
			{"/* before bar */", .Leading, .Expr_Stmt, "bar();"},
		}
		_verify_table_invariants(t, &a, &sf, res.program, expected)
	}

	// 3. Fail_Fast fatal error with attach_comments = true attaches collected comments as Dangling on empty Program.
	{
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))

		bad_src := "/* kept */ function ("
		bad_sf, bad_err := source.from_string(sp.SOURCE_ID_FIRST, "bad.mjs", bad_src, source.descriptor_js(.Module))
		testing.expect(t, bad_err == nil, "from_string ok")

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		res := parse(&a, &bad_sf, &bag, Parse_Options{attach_comments = true, recovery_mode = .Fail_Fast})
		context.allocator = prev_alloc

		testing.expect(t, res.has_fatal_error, "expected fatal error")
		testing.expect_value(t, len(res.program.comments), 1)
		dangling := ast.node_comments(&res.program.comment_table, rawptr(res.program), .Dangling)
		testing.expect_value(t, len(dangling), 1)
		testing.expect_value(t, dangling[0], u32(0))
	}
}

@(test)
test_comments_deep_binary_chain_no_stack_overflow :: proc(t: ^testing.T) {
	// 5,000-term left-associative binary chain parsed iteratively by Pratt must never
	// stack-overflow attach_program_comments and must produce a valid Comment_Table.
	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	alloc := arena.allocator(&a)
	sb := strings.builder_make(0, 24 * 1024, alloc)
	strings.write_string(&sb, "a + /* c */ b")
	for _ in 0 ..< 4998 {
		strings.write_string(&sb, " + b")
	}
	strings.write_byte(&sb, ';')
	src := strings.to_string(sb)

	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, alloc)
	testing.expect_value(t, bag_err, runtime.Allocator_Error.None)

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "deep_chain.mjs", src, source.descriptor_js(.Module))
	testing.expect(t, sf_err == nil, "from_string ok")

	res: Parse_Result
	{
		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev_alloc

		res = parse(&a, &sf, &bag, Parse_Options{attach_comments = true})
	}
	testing.expect(t, !res.has_errors, "deep binary chain should parse without errors")
	testing.expect(t, res.program != nil, "program must be non-nil")
	testing.expect_value(t, len(res.program.comments), 1)

	tbl := &res.program.comment_table
	testing.expect_value(t, len(tbl.entries), 1)
	testing.expect_value(t, len(tbl.indices), 1)
	testing.expect_value(t, tbl.indices[0], u32(0))
	testing.expect(t, tbl.entries[0].node_ptr != nil, "attached node_ptr must be non-nil")
	// Left-spine unwinding reaches the bottom `a + /* c */ b` iteratively and attaches
	// `/* c */` accurately as .Leading on the first `b` with O(1) call stack!
	leading := ast.node_comments(tbl, tbl.entries[0].node_ptr, .Leading)
	testing.expect_value(t, len(leading), 1)
	if len(leading) == 1 {
		testing.expect_value(t, leading[0], u32(0))
	}
}
