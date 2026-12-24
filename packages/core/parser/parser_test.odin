package parser

import "base:runtime"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:ecmascript"
import "mimir:lexer"
import "mimir:source"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"

// =============================================================================
// Shared Test Helpers (Zero Implicit Allocator Guard + AST Invariant Checks)
// =============================================================================

@(private = "file")
_Test_Env :: struct {
	a:   arena.Arena,
	bag: diag.Diag_Bag,
}

@(private = "file")
_env_init :: proc(t: ^testing.T, env: ^_Test_Env) {
	err := arena.init(&env.a)
	testing.expect_value(t, err, runtime.Allocator_Error.None)
	bag_err := diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
	testing.expect_value(t, bag_err, runtime.Allocator_Error.None)
}

@(private = "file")
_env_destroy :: proc(env: ^_Test_Env) {
	arena.destroy(&env.a)
}

@(private = "file")
_parse_with_panic_alloc :: proc(
	t: ^testing.T,
	env: ^_Test_Env,
	src: string,
	desc: source.Source_Descriptor,
	opts: Parse_Options = {},
) -> (
	Parse_Result,
	source.Source_File,
) {
	arena.reset(&env.a)
	_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "test.js", src, desc)
	testing.expect(t, sf_err == nil, "from_string should succeed")

	prev := context.allocator
	context.allocator = runtime.panic_allocator()
	res := parse(&env.a, &sf, &env.bag, opts)
	context.allocator = prev
	return res, sf
}

@(private = "file")
_expect_ok :: proc(
	t: ^testing.T,
	env: ^_Test_Env,
	src: string,
	desc: source.Source_Descriptor = {},
	opts: Parse_Options = {},
) -> Parse_Result {
	res, sf := _parse_with_panic_alloc(t, env, src, desc, opts)
	if res.has_errors || res.has_fatal_error || len(env.bag.items) > 0 {
		first_code := env.bag.items[0].code if len(env.bag.items) > 0 else diag.DIAG_NONE
		first_tag := env.bag.items[0].tag if len(env.bag.items) > 0 else ""
		testing.expectf(
			t,
			false,
			"expected valid JS for %q, got errors=%v fatal=%v diags=%d first=(%v %q)",
			src,
			res.has_errors,
			res.has_fatal_error,
			len(env.bag.items),
			first_code,
			first_tag,
		)
	} else {
		verify_ast_invariants(t, res.program, &sf, src, context.allocator)
	}
	return res
}

@(private = "file")
_expect_err :: proc(
	t: ^testing.T,
	env: ^_Test_Env,
	src: string,
	desc: source.Source_Descriptor = {},
	expected_code: diag.Diag_Code = diag.DIAG_NONE,
	opts: Parse_Options = {},
) -> Parse_Result {
	res, sf := _parse_with_panic_alloc(t, env, src, desc, opts)
	testing.expectf(
		t,
		res.has_errors || res.has_fatal_error,
		"expected error for %q, but parsed cleanly",
		src,
	)
	verify_partial_ast_safety(t, res.program, &sf, src, context.allocator)
	if expected_code != diag.DIAG_NONE {
		found := false
		for d in env.bag.items {
			if d.code == expected_code {
				found = true
				break
			}
		}
		actual := env.bag.items[0].code if len(env.bag.items) > 0 else diag.DIAG_NONE
		testing.expectf(
			t,
			found,
			"expected diag code %v for %q, got %d diags (first=%v)",
			expected_code,
			src,
			len(env.bag.items),
			actual,
		)
	}
	return res
}

@(private = "file")
_first_expr :: proc(t: ^testing.T, res: Parse_Result, src: string) -> ast.Expr {
	testing.expectf(t, res.program != nil && len(res.program.body) >= 1, "expected >=1 stmt for %q", src)
	if res.program == nil || len(res.program.body) == 0 {
		return nil
	}
	es, ok := res.program.body[0].(^ast.Expr_Stmt)
	testing.expectf(t, ok && es != nil, "expected Expr_Stmt for %q", src)
	if !ok || es == nil {
		return nil
	}
	return es.expression
}

// =============================================================================
// 1. Expressions & Precedence
// =============================================================================

@(test)
test_expressions_precedence_and_operators :: proc(t: ^testing.T) {
	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	// Right-associative exponentiation: `2 ** 3 ** 4` -> `2 ** (3 ** 4)`.
	{
		res := _expect_ok(t, &env, "2 ** 3 ** 4;")
		e := _first_expr(t, res, "2 ** 3 ** 4;")
		bin, ok := e.(^ast.Binary_Expr)
		testing.expect(t, ok, "top-level must be Binary_Expr")
		if ok {
			testing.expect_value(t, bin.op, syntax.Binary_Op.Exponential)
			left_num, l_ok := bin.left.(^ast.Numeric_Literal)
			testing.expect(t, l_ok && left_num.value == 2, "left operand must be 2")
			right_bin, r_ok := bin.right.(^ast.Binary_Expr)
			testing.expect(t, r_ok && right_bin.op == .Exponential, "right operand must be 3 ** 4")
			if r_ok {
				n3, ok3 := right_bin.left.(^ast.Numeric_Literal)
				n4, ok4 := right_bin.right.(^ast.Numeric_Literal)
				testing.expect(t, ok3 && n3.value == 3, "inner left must be 3")
				testing.expect(t, ok4 && n4.value == 4, "inner right must be 4")
			}
		}
	}

	// Unary / await before `**` rejected; parenthesized `(-x) ** 2` allowed.
	_ = _expect_err(t, &env, "-x ** 2;", source.descriptor_js(.Script), diag.DIAG_P_UNARY_EXPONENTIATION)
	_ = _expect_err(t, &env, "typeof x ** 2;", source.descriptor_js(.Script), diag.DIAG_P_UNARY_EXPONENTIATION)
	_ = _expect_err(
		t,
		&env,
		"async function f() { return await x ** 2; }",
		source.descriptor_js(.Script),
		diag.DIAG_P_UNARY_EXPONENTIATION,
	)
	_ = _expect_ok(t, &env, "(-x) ** 2;")
	_ = _expect_ok(t, &env, "(-x) ** 2;", source.descriptor_js(.Script), Parse_Options{omit_parens = true})

	// Coalesce `??` mixed with `||` / `&&` rejected BOTH with omit_parens=false and omit_parens=true.
	bad_coalesce := [?]string{
		"a ?? b || c;",
		"a || b ?? c;",
		"a ?? b && c;",
		"a && b ?? c;",
		"(a) || b ?? c;",
		"a ?? (b) && c;",
	}
	for src in bad_coalesce {
		_ = _expect_err(t, &env, src, source.descriptor_js(.Script), diag.DIAG_P_MIXED_COALESCE, Parse_Options{omit_parens = false})
		_ = _expect_err(t, &env, src, source.descriptor_js(.Script), diag.DIAG_P_MIXED_COALESCE, Parse_Options{omit_parens = true})
	}
	// Parenthesized mixing allowed in both modes.
	good_coalesce := [?]string{"(a || b) ?? c;", "a ?? (b && c);", "(a && b) ?? (c || d);"}
	for src in good_coalesce {
		_ = _expect_ok(t, &env, src, source.descriptor_js(.Script), Parse_Options{omit_parens = false})
		_ = _expect_ok(t, &env, src, source.descriptor_js(.Script), Parse_Options{omit_parens = true})
	}

	// Conditional, assignment, sequence precedence.
	{
		res := _expect_ok(t, &env, "a = b ? c : d, e += 1;")
		e := _first_expr(t, res, "a = b ? c : d, e += 1;")
		seq, ok := e.(^ast.Sequence_Expr)
		testing.expect(t, ok && len(seq.expressions) == 2, "must parse 2-element Sequence_Expr")
		if ok && len(seq.expressions) == 2 {
			asgn1, ok1 := seq.expressions[0].(^ast.Assignment_Expr)
			testing.expect(t, ok1 && asgn1.op == .Assign, "first seq elem must be =")
			if ok1 {
				_, is_cond := asgn1.right.(^ast.Conditional_Expr)
				testing.expect(t, is_cond, "rhs of first assignment must be Conditional_Expr")
			}
			asgn2, ok2 := seq.expressions[1].(^ast.Assignment_Expr)
			testing.expect(t, ok2 && asgn2.op == .Addition, "second seq elem must be +=")
		}
	}

	// Private `#priv in obj` + precedence rejection `1 + #a in b`.
	{
		res := _expect_ok(t, &env, "class C { #priv; m(obj) { return #priv in obj; } }")
		cls := res.program.body[0].(^ast.Class_Node)
		meth := cls.body.body[1].(^ast.Method_Definition)
		ret := meth.value.body.statements[0].(^ast.Return_Stmt)
		pin, ok := ret.argument.(^ast.Private_In_Expr)
		testing.expect(t, ok && pin.left.name == "priv", "must parse Private_In_Expr #priv in obj")
	}
	_ = _expect_err(t, &env, "class C { #a; m(b) { return 1 + #a in b; } }")
}

@(test)
test_meta_properties_dynamic_import_super_and_optional_chaining :: proc(t: ^testing.T) {
	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	// `new.target`: allowed in function, CommonJS, class field/static block; rejected at Script top level.
	_ = _expect_ok(t, &env, "function f() { return new.target; }")
	_ = _expect_ok(t, &env, "new.target;", source.descriptor_js(.CommonJS))
	_ = _expect_ok(t, &env, "class C { x = new.target; static { new.target; } }")
	_ = _expect_err(t, &env, "new.target;", source.descriptor_js(.Script), diag.DIAG_P_INVALID_NEW_TARGET)

	// `import.meta`: allowed in Module; rejected in Script and CommonJS.
	{
		res := _expect_ok(t, &env, "import.meta;", source.descriptor_js(.Module))
		e := _first_expr(t, res, "import.meta;")
		_, ok := e.(^ast.Import_Meta)
		testing.expect(t, ok, "must parse Import_Meta")
		testing.expect_value(t, len(res.module_record.import_metas), 1)
	}
	_ = _expect_err(t, &env, "import.meta;", source.descriptor_js(.Script), diag.DIAG_P_INVALID_IMPORT_META)
	_ = _expect_err(t, &env, "import.meta;", source.descriptor_js(.CommonJS), diag.DIAG_P_INVALID_IMPORT_META)

	// Dynamic `import()`, `import.source()`, `import.defer()`: 1-2 args valid; 0, >2, spread, `new import()` rejected.
	{
		res := _expect_ok(t, &env, `import('./a.js'); import('./b.js', { with: { type: 'json' } }); import.source('./c.wasm'); import.defer('./d.js');`)
		e0 := res.program.body[0].(^ast.Expr_Stmt).expression.(^ast.Import_Expr)
		e1 := res.program.body[1].(^ast.Expr_Stmt).expression.(^ast.Import_Expr)
		e2 := res.program.body[2].(^ast.Expr_Stmt).expression.(^ast.Import_Expr)
		e3 := res.program.body[3].(^ast.Expr_Stmt).expression.(^ast.Import_Expr)
		testing.expect_value(t, e0.phase, ast.Import_Phase.None)
		testing.expect(t, e0.options == nil, "1-arg import has nil options")
		testing.expect(t, e1.options != nil, "2-arg import has non-nil options")
		testing.expect_value(t, e2.phase, ast.Import_Phase.Source)
		testing.expect_value(t, e3.phase, ast.Import_Phase.Defer)
		testing.expect(t, .Has_Dynamic_Import in res.program.flags, "Has_Dynamic_Import flag set")
		testing.expect_value(t, len(res.module_record.dynamic_imports), 4)
	}
	_ = _expect_err(t, &env, `import();`, source.descriptor_js(.Script), diag.DIAG_P_INVALID_DYNAMIC_IMPORT)
	_ = _expect_err(t, &env, `import('a', {}, 3);`, source.descriptor_js(.Script), diag.DIAG_P_INVALID_DYNAMIC_IMPORT)
	_ = _expect_err(t, &env, `import(...args);`, source.descriptor_js(.Script), diag.DIAG_P_INVALID_DYNAMIC_IMPORT)
	_ = _expect_err(t, &env, `new import('a');`)

	// `super`: `.`, `[`, `(` valid; bare `super`, `super.#priv`, `new super` rejected.
	_ = _expect_ok(t, &env, "class A extends B { constructor() { super(); super.x; super[0]; } }")
	_ = _expect_err(t, &env, "class A extends B { m() { super; } }", source.descriptor_js(.Script), diag.DIAG_P_INVALID_SUPER)
	_ = _expect_err(t, &env, "class A extends B { #p; m() { super.#p; } }", source.descriptor_js(.Script), diag.DIAG_P_INVALID_SUPER)
	_ = _expect_err(t, &env, "class A extends B { constructor() { new super(); } }", source.descriptor_js(.Script), diag.DIAG_P_INVALID_SUPER)

	// Optional chaining: `?.`, `?.()`, `?.[x]`, `?.#p` valid; `new a?.b`, `a?.b\`\``, `a?.b = 1` rejected.
	{
		res := _expect_ok(t, &env, "class C { #p; m(a, x) { return a?.b?.[x]?.()?.#p; } }")
		cls := res.program.body[0].(^ast.Class_Node)
		meth := cls.body.body[1].(^ast.Method_Definition)
		ret := meth.value.body.statements[0].(^ast.Return_Stmt)
		chain, ok := ret.argument.(^ast.Chain_Expr)
		testing.expect(t, ok, "optional chain must be wrapped in Chain_Expr")
		if ok {
			pf, is_pf := chain.expression.(^ast.Private_Field_Expr)
			testing.expect(t, is_pf && pf.optional && pf.field.name == "p", "outermost chain elem must be optional Private_Field_Expr")
		}
	}
	_ = _expect_err(t, &env, "new a?.b();", source.descriptor_js(.Script), diag.DIAG_P_INVALID_OPTIONAL_CHAIN)
	_ = _expect_err(t, &env, "a?.b`hello`;", source.descriptor_js(.Script), diag.DIAG_P_INVALID_OPTIONAL_CHAIN)
	_ = _expect_err(t, &env, "a?.b = 1;", source.descriptor_js(.Script), diag.DIAG_P_INVALID_ASSIGN_TARGET)
}

@(test)
test_yield_await_and_templates :: proc(t: ^testing.T) {
	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	// `yield` / `yield*` in generator vs outside.
	{
		res := _expect_ok(t, &env, "function* g() { yield; yield 1; yield* other(); }")
		fn := res.program.body[0].(^ast.Function_Node)
		testing.expect(t, .Generator in fn.flags, "must have Generator flag")
		y0 := fn.body.statements[0].(^ast.Expr_Stmt).expression.(^ast.Yield_Expr)
		y1 := fn.body.statements[1].(^ast.Expr_Stmt).expression.(^ast.Yield_Expr)
		y2 := fn.body.statements[2].(^ast.Expr_Stmt).expression.(^ast.Yield_Expr)
		testing.expect(t, !y0.delegate && y0.argument == nil, "bare yield")
		testing.expect(t, !y1.delegate && y1.argument != nil, "yield with arg")
		testing.expect(t, y2.delegate && y2.argument != nil, "yield* delegate")
	}
	_ = _expect_err(t, &env, "function f() { yield 1; }", source.descriptor_js(.Script), diag.DIAG_P_INVALID_YIELD)

	// `await` in async function / module vs script.
	_ = _expect_ok(t, &env, "await foo();", source.descriptor_js(.Module))
	_ = _expect_err(t, &env, "await foo();", source.descriptor_js(.Script), diag.DIAG_P_INVALID_AWAIT)
	_ = _expect_err(t, &env, "function f() { await foo(); }", source.descriptor_js(.Script), diag.DIAG_P_INVALID_AWAIT)

	// Template literals & tagged templates: CRLF normalization (`\r\n` -> `\n`), invalid escapes untagged vs tagged.
	{
		res := _expect_ok(t, &env, "`a\r\nb${x}c\rd`")
		e := _first_expr(t, res, "template")
		tl, ok := e.(^ast.Template_Literal)
		testing.expect(t, ok && len(tl.quasis) == 2 && len(tl.expressions) == 1, "Template_Literal with 2 quasis and 1 expr")
		if ok && len(tl.quasis) == 2 {
			testing.expect_value(t, tl.quasis[0].raw, "a\nb")
			cooked0, ok0 := str.js_str_as_utf8(tl.quasis[0].cooked)
			testing.expect(t, ok0 && cooked0 == "a\nb", "cooked0 CRLF normalized to LF")
			testing.expect(t, !(.Tail in tl.quasis[0].flags), "first quasi not tail")
			testing.expect_value(t, tl.quasis[1].raw, "c\nd")
			testing.expect(t, .Tail in tl.quasis[1].flags, "second quasi is tail")
		}
	}
	// Invalid escape rejected untagged, allowed in tagged template with Cooked_Invalid flag.
	_ = _expect_err(t, &env, "`\\u{zz}`", source.descriptor_js(.Script), diag.DIAG_P_INVALID_TEMPLATE_ESCAPE)
	_ = _expect_err(t, &env, "`\\1`", source.descriptor_js(.Script), diag.DIAG_P_INVALID_TEMPLATE_ESCAPE)
	{
		res := _expect_ok(t, &env, "tag`\\u{zz}${1}\\1`")
		e := _first_expr(t, res, "tagged template")
		tt, ok := e.(^ast.Tagged_Template_Expr)
		testing.expect(t, ok && len(tt.quasi.quasis) == 2, "Tagged_Template_Expr with invalid escapes allowed")
		if ok && len(tt.quasi.quasis) == 2 {
			testing.expect(t, .Cooked_Invalid in tt.quasi.quasis[0].flags, "quasi 0 cooked invalid")
			testing.expect(t, .Cooked_Invalid in tt.quasi.quasis[1].flags, "quasi 1 cooked invalid")
			testing.expect_value(t, tt.quasi.quasis[0].raw, "\\u{zz}")
			testing.expect_value(t, tt.quasi.quasis[1].raw, "\\1")
		}
	}
}

// =============================================================================
// 2. `regex_div` Edge Cases
// =============================================================================

@(test)
test_regex_vs_division_disambiguation :: proc(t: ^testing.T) {
	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	// 1. `return /a/g;` -> RegExp
	{
		res := _expect_ok(t, &env, "function f() { return /a/g; }")
		ret := res.program.body[0].(^ast.Function_Node).body.statements[0].(^ast.Return_Stmt)
		re, ok := ret.argument.(^ast.RegExp_Literal)
		testing.expect(t, ok && re.pattern == "a" && .Global in re.flags, "return /a/g must be RegExp")
	}

	// 2. `if (x) /a/;` -> RegExp
	{
		res := _expect_ok(t, &env, "if (x) /a/;")
		ifs := res.program.body[0].(^ast.If_Stmt)
		es := ifs.consequent.(^ast.Expr_Stmt)
		re, ok := es.expression.(^ast.RegExp_Literal)
		testing.expect(t, ok && re.pattern == "a", "if (x) /a/ must be RegExp")
	}

	// 3. `x / y / z` -> Division
	{
		res := _expect_ok(t, &env, "x / y / z;")
		bin, ok := _first_expr(t, res, "x / y / z;").(^ast.Binary_Expr)
		testing.expect(t, ok && bin.op == .Division, "outer must be Division")
		if ok {
			inner, ok2 := bin.left.(^ast.Binary_Expr)
			testing.expect(t, ok2 && inner.op == .Division, "inner must be Division")
		}
	}

	// 4. `{}/a/g` -> Block + RegExp
	{
		res := _expect_ok(t, &env, "{}/a/g")
		testing.expect_value(t, len(res.program.body), 2)
		_, is_block := res.program.body[0].(^ast.Block_Stmt)
		testing.expect(t, is_block, "first stmt must be Block_Stmt")
		re, is_re := res.program.body[1].(^ast.Expr_Stmt).expression.(^ast.RegExp_Literal)
		testing.expect(t, is_re && re.pattern == "a" && .Global in re.flags, "second stmt must be RegExp /a/g")
	}

	// 5. `function f(){}/a/g` -> FunctionDecl + RegExp
	{
		res := _expect_ok(t, &env, "function f(){}/a/g")
		testing.expect_value(t, len(res.program.body), 2)
		_, is_fn := res.program.body[0].(^ast.Function_Node)
		testing.expect(t, is_fn, "first stmt must be Function_Node")
		re, is_re := res.program.body[1].(^ast.Expr_Stmt).expression.(^ast.RegExp_Literal)
		testing.expect(t, is_re && re.pattern == "a" && .Global in re.flags, "second stmt must be RegExp /a/g")
	}

	// 6. `(a)/b/g`, `a++/b/g`, `++a/b/g` -> Division
	div_cases := [?]string{"(a)/b/g;", "a++/b/g;", "++a/b/g;"}
	for src in div_cases {
		res := _expect_ok(t, &env, src)
		bin, ok := _first_expr(t, res, src).(^ast.Binary_Expr)
		testing.expectf(t, ok && bin.op == .Division, "%q must parse as division", src)
		if ok {
			inner, ok2 := bin.left.(^ast.Binary_Expr)
			testing.expectf(t, ok2 && inner.op == .Division, "%q inner must parse as division", src)
		}
	}

	// 7. `void /a/`, `typeof /a/`, `throw /a/` -> RegExp
	{
		res := _expect_ok(t, &env, "void /a/; typeof /a/;")
		u0 := res.program.body[0].(^ast.Expr_Stmt).expression.(^ast.Unary_Expr)
		u1 := res.program.body[1].(^ast.Expr_Stmt).expression.(^ast.Unary_Expr)
		_, ok0 := u0.argument.(^ast.RegExp_Literal)
		_, ok1 := u1.argument.(^ast.RegExp_Literal)
		testing.expect(t, ok0 && u0.op == .Void, "void /a/ must be RegExp")
		testing.expect(t, ok1 && u1.op == .Typeof, "typeof /a/ must be RegExp")
	}
	{
		res := _expect_ok(t, &env, "throw /a/;")
		thr := res.program.body[0].(^ast.Throw_Stmt)
		_, ok := thr.argument.(^ast.RegExp_Literal)
		testing.expect(t, ok, "throw /a/ must be RegExp")
	}

	// 8. `1 + /a/.source.length`, `[ /a/ ]`, `({ a: /b/ })`, `x ? /a/ : /b/` -> RegExp
	{
		res := _expect_ok(t, &env, "1 + /a/.source.length;")
		add := _first_expr(t, res, "1 + /a/.source.length;").(^ast.Binary_Expr)
		len_mem := add.right.(^ast.Static_Member_Expr)
		src_mem := len_mem.object.(^ast.Static_Member_Expr)
		_, is_re := src_mem.object.(^ast.RegExp_Literal)
		testing.expect(t, is_re && src_mem.property.name == "source" && len_mem.property.name == "length", "1 + /a/.source.length")
	}
	{
		res := _expect_ok(t, &env, "[ /a/ ];")
		arr := _first_expr(t, res, "[ /a/ ];").(^ast.Array_Expr)
		elem_expr, is_e := ast.array_elem_as_expr(arr.elements[0])
		_, is_re := elem_expr.(^ast.RegExp_Literal)
		testing.expect(t, is_e && is_re, "[ /a/ ] must contain RegExp")
	}
	{
		res := _expect_ok(t, &env, "({ a: /b/ });")
		paren := _first_expr(t, res, "({ a: /b/ });").(^ast.Paren_Expr)
		obj := paren.expression.(^ast.Object_Expr)
		prop := obj.properties[0].(^ast.Object_Property)
		_, is_re := prop.value.(^ast.RegExp_Literal)
		testing.expect(t, is_re, "({ a: /b/ }) must contain RegExp")
	}
	{
		res := _expect_ok(t, &env, "x ? /a/ : /b/;")
		cond := _first_expr(t, res, "x ? /a/ : /b/;").(^ast.Conditional_Expr)
		re_c, ok_c := cond.consequent.(^ast.RegExp_Literal)
		re_a, ok_a := cond.alternate.(^ast.RegExp_Literal)
		testing.expect(t, ok_c && re_c.pattern == "a" && ok_a && re_a.pattern == "b", "x ? /a/ : /b/ must have two RegExps")
	}
}

// =============================================================================
// 3. Cover Grammar & Arrows
// =============================================================================

@(test)
test_cover_grammar_and_arrows :: proc(t: ^testing.T) {
	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	// Simple arrow `x => x` & `async x => await x`.
	{
		res := _expect_ok(t, &env, "x => x;")
		arr := _first_expr(t, res, "x => x;").(^ast.Arrow_Function_Expr)
		testing.expect(t, .Expression in arr.flags && !(.Async in arr.flags), "sync expression arrow")
		testing.expect(t, ecmascript.is_simple_parameter_list(arr.params), "x => x has simple parameter list")
	}
	{
		res := _expect_ok(t, &env, "async x => await x;")
		arr := _first_expr(t, res, "async x => await x;").(^ast.Arrow_Function_Expr)
		testing.expect(t, .Expression in arr.flags && .Async in arr.flags, "async expression arrow")
		body_expr, is_e := arr.body.(ast.Expr)
		_, is_await := body_expr.(^ast.Await_Expr)
		testing.expect(t, is_e && is_await, "body must be Await_Expr")
	}

	// Destructuring + default parameter arrow: `({a = 1, b: [c = 2], ...r} = d) => a`
	{
		res := _expect_ok(t, &env, "({a = 1, b: [c = 2], ...r} = d) => a;")
		arr := _first_expr(t, res, "destructuring arrow").(^ast.Arrow_Function_Expr)
		testing.expect_value(t, len(arr.params.items), 1)
		p0 := arr.params.items[0]
		_, is_obj := p0.pattern.(^ast.Object_Pattern)
		testing.expect(t, is_obj, "param pattern must be Object_Pattern (not Assignment_Pattern)")
		init_ref, is_ref := p0.initializer.(^ast.Ident_Ref)
		testing.expect(t, is_ref && init_ref.name == "d", "top-level default populates Formal_Parameter.initializer")
		testing.expect(t, !ecmascript.is_simple_parameter_list(arr.params), "default destructuring is non-simple")
	}

	// Top-level parameter default in arrow AND function populates Formal_Parameter.initializer
	// and matches ecmascript.is_simple_parameter_list!
	{
		res := _expect_ok(t, &env, "const f = (a = 1) => a; function g(x = 2, y) { return x + y; } function h(x, y) {}")
		arr := res.program.body[0].(^ast.Variable_Declaration).declarations[0].init.(^ast.Arrow_Function_Expr)
		_, p0_is_ident := arr.params.items[0].pattern.(^ast.Binding_Ident)
		testing.expect(t, p0_is_ident && arr.params.items[0].initializer != nil, "arrow param default in initializer")
		testing.expect(t, !ecmascript.is_simple_parameter_list(arr.params), "arrow with default is not simple")

		fn_g := res.program.body[1].(^ast.Function_Node)
		_, g0_is_ident := fn_g.params.items[0].pattern.(^ast.Binding_Ident)
		testing.expect(t, g0_is_ident && fn_g.params.items[0].initializer != nil, "fn param default in initializer")
		testing.expect(t, !ecmascript.is_simple_parameter_list(fn_g.params), "fn with default is not simple")

		fn_h := res.program.body[2].(^ast.Function_Node)
		testing.expect(t, ecmascript.is_simple_parameter_list(fn_h.params), "fn(x, y) is simple")
	}

	// `async (a = await x) => a` rejected (ECMA-262: AwaitExpression forbidden in AsyncArrowHead),
	// while `async (a = 1) => await a` is valid.
	_ = _expect_err(t, &env, "async (a = await x) => a;")
	_ = _expect_err(t, &env, "async function outer() { return async (a = await x) => a; }")
	_ = _expect_ok(t, &env, "async (a = 1) => await a;")

	// `async(a, b)` call vs `async(a, b) => a` arrow.
	{
		res := _expect_ok(t, &env, "async(a, b); async(a, b) => a;")
		call, is_call := res.program.body[0].(^ast.Expr_Stmt).expression.(^ast.Call_Expr)
		arr, is_arr := res.program.body[1].(^ast.Expr_Stmt).expression.(^ast.Arrow_Function_Expr)
		testing.expect(t, is_call && len(call.arguments) == 2, "async(a, b) must parse as Call_Expr")
		testing.expect(t, is_arr && .Async in arr.flags && len(arr.params.items) == 2, "async(a, b) => a must parse as Arrow_Function_Expr")
	}

	// `for (x => a in b;;)` fails (`in` not allowed in expression body inside for-init) vs `for (x => { a in b };;)` passes!
	_ = _expect_err(t, &env, "for (x => a in b;;);")
	_ = _expect_ok(t, &env, "for (x => { a in b };;);")

	// Parenthesized destructuring assignment targets rejected BOTH with omit_parens=false and omit_parens=true.
	bad_paren_targets := [?]string{"({}) = x;", "([]) = x;", "([a]) = x;"}
	for src in bad_paren_targets {
		_ = _expect_err(t, &env, src, source.descriptor_js(.Script), diag.DIAG_P_INVALID_ASSIGN_TARGET, Parse_Options{omit_parens = false})
		_ = _expect_err(t, &env, src, source.descriptor_js(.Script), diag.DIAG_P_INVALID_ASSIGN_TARGET, Parse_Options{omit_parens = true})
	}

	// Unconsumed cover initialized name `{ a = 1 }` rejected with DIAG_P_COVER_INITIALIZED_NAME.
	_ = _expect_err(t, &env, "({ a = 1 });", source.descriptor_js(.Script), diag.DIAG_P_COVER_INITIALIZED_NAME)

	// Rest trailing comma rejected with DIAG_P_REST_TRAILING_COMMA.
	_ = _expect_err(t, &env, "(...a,) => {};", source.descriptor_js(.Script), diag.DIAG_P_REST_TRAILING_COMMA)
	_ = _expect_err(t, &env, "function f(...a,) {}", source.descriptor_js(.Script), diag.DIAG_P_REST_TRAILING_COMMA)
}

// =============================================================================
// 4. Statements, Declarations, `let`, `for`, `using`
// =============================================================================

@(test)
test_statements_directives_let_for_and_using :: proc(t: ^testing.T) {
	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	// Directives: `"use strict"` is a directive; `("use strict")` and `"use strict" + "x"` are NOT.
	{
		res := _expect_ok(t, &env, `"use strict"; ("use strict"); "use strict" + "x";`)
		testing.expect_value(t, len(res.program.directives), 1)
		testing.expect_value(t, res.program.directives[0].directive, "use strict")
		testing.expect_value(t, len(res.program.body), 2)
	}
	{
		res := _expect_ok(t, &env, `("use strict");`)
		testing.expect_value(t, len(res.program.directives), 0)
		testing.expect_value(t, len(res.program.body), 1)
	}
	{
		res := _expect_ok(t, &env, `"use strict" + "x";`)
		testing.expect_value(t, len(res.program.directives), 0)
		testing.expect_value(t, len(res.program.body), 1)
	}

	// Zero-lookahead labeled statements + labeled function.
	{
		res := _expect_ok(t, &env, "outer: while (x) { break outer; } lbl: function f() {}")
		l0, ok0 := res.program.body[0].(^ast.Labeled_Stmt)
		l1, ok1 := res.program.body[1].(^ast.Labeled_Stmt)
		testing.expect(t, ok0 && l0.label.name == "outer", "labeled while")
		testing.expect(t, ok1 && l1.label.name == "lbl", "labeled function")
		if ok1 {
			_, is_fn := l1.body.(^ast.Function_Node)
			testing.expect(t, is_fn, "labeled body is Function_Node")
		}
	}

	// `let` disambiguation.
	{
		res := _expect_ok(t, &env, "let x = 1; let [y] = z;")
		d0 := res.program.body[0].(^ast.Variable_Declaration)
		d1 := res.program.body[1].(^ast.Variable_Declaration)
		testing.expect_value(t, d0.kind, ast.Variable_Decl_Kind.Let)
		testing.expect_value(t, d1.kind, ast.Variable_Decl_Kind.Let)
	}
	// `let[0]` at statement start is forbidden by `[lookahead != let []`, while `(let[0])`, `let = 1`, `let;` pass in script!
	_ = _expect_err(t, &env, "let[0];")
	_ = _expect_ok(t, &env, "(let[0]); let = 1; let;")
	_ = _expect_err(t, &env, "if (x) let [a] = b;", source.descriptor_js(.Script), diag.DIAG_P_INVALID_DECL_CONTEXT)
	_ = _expect_ok(t, &env, "for (let in obj) {}")
	_ = _expect_ok(t, &env, "for (let of of xs) {}")
	_ = _expect_err(t, &env, "for (let of xs) {}")
	_ = _expect_err(t, &env, "for (let.x of xs) {}", {}, diag.DIAG_P_INVALID_FOR_HEAD)

	// `for (async of xs)` fails vs `for await (async of xs)` passes inside async fn.
	_ = _expect_err(t, &env, "for (async of xs) {}", source.descriptor_js(.Script), diag.DIAG_P_INVALID_FOR_HEAD)
	{
		res := _expect_ok(t, &env, "async function f() { for await (async of xs) {} }")
		fn := res.program.body[0].(^ast.Function_Node)
		fo, ok := fn.body.statements[0].(^ast.For_Of_Stmt)
		testing.expect(t, ok && fo.await, "for await (async of xs) must parse as For_Of_Stmt with await=true")
	}

	// `using` / `await using` / `for (using of xs)` vs `for (using of = 1;;)` / `export using` / `using` in `for-in`.
	{
		res := _expect_ok(t, &env, "{ using x = y; } async function f() { await using z = w; }")
		blk := res.program.body[0].(^ast.Block_Stmt)
		ud := blk.body[0].(^ast.Variable_Declaration)
		testing.expect_value(t, ud.kind, ast.Variable_Decl_Kind.Using)
		aud := res.program.body[1].(^ast.Function_Node).body.statements[0].(^ast.Variable_Declaration)
		testing.expect_value(t, aud.kind, ast.Variable_Decl_Kind.Await_Using)
	}
	{
		// `for (using of xs)` -> For_Of_Stmt with Assign_Target `using` (NOT a Using declaration!).
		res := _expect_ok(t, &env, "for (using of xs) {}")
		fo, ok := res.program.body[0].(^ast.For_Of_Stmt)
		testing.expect(t, ok, "for (using of xs) must be For_Of_Stmt")
		if ok {
			_, is_target := fo.left.(ast.Assign_Target)
			testing.expect(t, is_target, "for (using of xs) left must be Assign_Target")
		}
	}
	{
		// `for (using of = 1;;)` -> C-style For_Stmt with Using Variable_Declaration named `of`!
		res := _expect_ok(t, &env, "for (using of = 1;;) {}")
		fs, ok := res.program.body[0].(^ast.For_Stmt)
		testing.expect(t, ok, "for (using of = 1;;) must be For_Stmt")
		if ok {
			vd, is_vd := fs.init.(^ast.Variable_Declaration)
			testing.expect(t, is_vd && vd.kind == .Using, "for (using of = 1;;) init must be Using decl")
		}
	}
	_ = _expect_err(t, &env, "export using x = y;", source.descriptor_js(.Module), diag.DIAG_P_INVALID_USING_DECL)
	_ = _expect_err(t, &env, "for (using x in obj) {}", source.descriptor_js(.Script), diag.DIAG_P_INVALID_FOR_HEAD)
	_ = _expect_err(t, &env, "for (using of of []) {}", source.descriptor_ts(.Module), diag.DIAG_P_INVALID_FOR_HEAD)
	_ = _expect_ok(t, &env, "async function f() { for (await using of of []) {} }", source.descriptor_ts(.Module))
	_ = _expect_err(t, &env, "using x = y;", source.descriptor_js(.Script), diag.DIAG_P_INVALID_USING_DECL)

	// `switch` duplicate `default:` fails; `try` without `catch`/`finally` fails.
	_ = _expect_err(t, &env, "switch (x) { default: break; default: break; }", source.descriptor_js(.Script), diag.DIAG_P_DUPLICATE_DEFAULT_CLAUSE)
	_ = _expect_err(t, &env, "try {}", source.descriptor_js(.Script), diag.DIAG_P_INVALID_TRY_STMT)

	// ES2015+ `do {} while (x)` same-line ASI (no semicolon required before following statement).
	{
		res := _expect_ok(t, &env, "do {} while (x) foo()")
		testing.expect_value(t, len(res.program.body), 2)
		_, is_dw := res.program.body[0].(^ast.Do_While_Stmt)
		_, is_es := res.program.body[1].(^ast.Expr_Stmt)
		testing.expect(t, is_dw && is_es, "do {} while (x) foo() must parse as 2 statements")
	}
}

// =============================================================================
// 5. Classes & Decorators
// =============================================================================

@(test)
test_classes_and_stage3_decorators :: proc(t: ^testing.T) {
	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	// Full modern JS class with static block, accessor, private field, getter, setter, async generator, constructor.
	{
		src := `class A extends B {
			static { const k = 1; }
			accessor x = 1;
			#p = 2;
			get a() { return this.#p; }
			set a(v) { this.#p = v; }
			async *m() { yield await 1; }
			constructor() { super(); }
		}`
		res := _expect_ok(t, &env, src)
		cls := res.program.body[0].(^ast.Class_Node)
		testing.expect(t, cls.name != nil && cls.name.name == "A", "class name A")
		testing.expect(t, cls.super_class != nil, "super_class B")
		testing.expect_value(t, len(cls.body.body), 7)

		_, is_sb := cls.body.body[0].(^ast.Static_Block)
		acc, is_acc := cls.body.body[1].(^ast.Accessor_Property)
		pf, is_pf := cls.body.body[2].(^ast.Property_Definition)
		get_m, is_get := cls.body.body[3].(^ast.Method_Definition)
		set_m, is_set := cls.body.body[4].(^ast.Method_Definition)
		ag_m, is_ag := cls.body.body[5].(^ast.Method_Definition)
		ctor, is_ctor := cls.body.body[6].(^ast.Method_Definition)

		testing.expect(t, is_sb, "elem 0 Static_Block")
		testing.expect(t, is_acc && acc.value != nil, "elem 1 Accessor_Property")
		testing.expect(t, is_pf && pf.value != nil, "elem 2 Property_Definition #p")
		testing.expect(t, is_get && get_m.kind == .Get, "elem 3 getter")
		testing.expect(t, is_set && set_m.kind == .Set, "elem 4 setter")
		testing.expect(t, is_ag && .Async in ag_m.value.flags && .Generator in ag_m.value.flags, "elem 5 async* method")
		testing.expect(t, is_ctor && ctor.kind == .Constructor, "elem 6 constructor")
	}

	// Stage 3 decorators: `@dec @a.b() @(x) class C {}` + computed member `@dec [k]() {}`.
	{
		res := _expect_ok(t, &env, "@dec @a.b() @(x) class C { @d [k]() {} }")
		cls := res.program.body[0].(^ast.Class_Node)
		testing.expect_value(t, len(cls.decorators), 3)
		m := cls.body.body[0].(^ast.Method_Definition)
		testing.expect_value(t, len(m.decorators), 1)
		testing.expect(t, .Computed in m.flags, "computed method after decorator")
	}

	// Invalid decorators rejected.
	_ = _expect_err(t, &env, "@a[b] class C {}")
	_ = _expect_err(t, &env, "@a?.b class C {}", source.descriptor_js(.Script), diag.DIAG_P_INVALID_DECORATOR)
	_ = _expect_err(t, &env, "@(a)() class C {}", source.descriptor_js(.Script), diag.DIAG_P_INVALID_DECORATOR)
	_ = _expect_err(t, &env, "@d export @d class C {}", source.descriptor_js(.Module), diag.DIAG_P_INVALID_DECORATOR)

	// Forbidden class element rules.
	_ = _expect_err(t, &env, "class C { static prototype() {} }", source.descriptor_js(.Script), diag.DIAG_P_INVALID_CLASS_ELEMENT)
	_ = _expect_err(t, &env, "class C { static prototype = 1; }", source.descriptor_js(.Script), diag.DIAG_P_INVALID_CLASS_ELEMENT)
	_ = _expect_err(t, &env, "class C { #constructor() {} }", source.descriptor_js(.Script), diag.DIAG_P_INVALID_CLASS_ELEMENT)
	_ = _expect_err(t, &env, "class C { async constructor() {} }", source.descriptor_js(.Script), diag.DIAG_P_INVALID_CLASS_ELEMENT)
	_ = _expect_err(t, &env, "class C { *constructor() {} }", source.descriptor_js(.Script), diag.DIAG_P_INVALID_CLASS_ELEMENT)
	_ = _expect_err(t, &env, "class C { get constructor() {} }", source.descriptor_js(.Script), diag.DIAG_P_INVALID_CLASS_ELEMENT)
	_ = _expect_err(t, &env, "class C { set constructor(v) {} }", source.descriptor_js(.Script), diag.DIAG_P_INVALID_CLASS_ELEMENT)
	_ = _expect_err(t, &env, "class C { @d constructor() {} }", source.descriptor_js(.Script), diag.DIAG_P_INVALID_DECORATOR)
	_ = _expect_err(t, &env, "class C { get x(a) {} }", source.descriptor_js(.Script), diag.DIAG_P_INVALID_GETTER_SETTER)
	_ = _expect_err(t, &env, "class C { set x() {} }", source.descriptor_js(.Script), diag.DIAG_P_INVALID_GETTER_SETTER)
	_ = _expect_err(t, &env, "class C { set x(a, b) {} }", source.descriptor_js(.Script), diag.DIAG_P_INVALID_GETTER_SETTER)
}

// =============================================================================
// 6. ES Modules & `Module_Record`
// =============================================================================

@(test)
test_es_modules_and_module_record :: proc(t: ^testing.T) {
	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	// Comprehensive ECMA-262 Table 55 & Table 57 import/export forms + phase imports + attributes + local->indirect resolution.
	{
		src := `
			import "side-effect";
			import def from "m1";
			import * as ns from "m2";
			import { a, b as c, "s-name" as d } from "m3" with { type: "json" };
			import def2, * as ns2 from "m4" assert { type: "json" };
			import defer * as lazyNs from "m5";
			import source wasmMod from "m6";
			import type from "./t.js";

			export const localConst = 1;
			export function localFn() {}
			export class LocalCls {}
			export { a, localConst as "local-const" };
			export { x as y } from "re1";
			export * from "re2";
			export * as reNs from "re3";
			export default 42;
		`
		res := _expect_ok(t, &env, src, source.descriptor_js(.Module))
		testing.expect(t, res.has_module_record, "module record must be built")
		testing.expect(t, res.module_record.has_module_syntax, "has_module_syntax true")
		testing.expect(t, .Is_Module in res.program.flags, "Is_Module flag set")

		// Verify phase imports and `import type from './t.js'` (default binding named `type`).
		imp_defer := res.program.body[5].(^ast.Import_Declaration)
		imp_source := res.program.body[6].(^ast.Import_Declaration)
		imp_type := res.program.body[7].(^ast.Import_Declaration)
		testing.expect_value(t, imp_defer.phase, ast.Import_Phase.Defer)
		testing.expect_value(t, imp_source.phase, ast.Import_Phase.Source)
		testing.expect_value(t, imp_type.phase, ast.Import_Phase.None)
		imp_type_def := imp_type.specifiers[0].(^ast.Import_Default_Specifier)
		testing.expect_value(t, imp_type_def.local.name, "type")

		// Verify `a` (imported from "m3" then re-exported via `export { a }`) was promoted to indirect_export_entries!
		found_promoted_a := false
		for ie in res.module_record.indirect_export_entries {
			if string(ie.export_name.name) == "a" && string(ie.module_request.name) == "m3" {
				found_promoted_a = true
				break
			}
		}
		testing.expect(t, found_promoted_a, "local export of imported binding `a` must promote to indirect export")

		// Verify star export and `export * as reNs from "re3"`.
		testing.expect(t, len(res.module_record.star_export_entries) >= 1, "star export entry recorded")
		found_re_ns := false
		for ie in res.module_record.indirect_export_entries {
			if string(ie.export_name.name) == "reNs" && string(ie.module_request.name) == "re3" {
				found_re_ns = true
				break
			}
		}
		testing.expect(t, found_re_ns, "export * as reNs from 're3' recorded")
	}

	// `assert` after newline is NOT an import attribute clause (it's a separate statement).
	{
		res := _expect_ok(t, &env, "import 'a'\nassert(1);", source.descriptor_js(.Module))
		testing.expect_value(t, len(res.program.body), 2)
		imp := res.program.body[0].(^ast.Import_Declaration)
		testing.expect(t, imp.with_clause == nil, "newline before assert must not attach with_clause")
	}

	// Duplicate import attribute keys rejected.
	_ = _expect_err(
		t,
		&env,
		`import x from "m" with { type: "json", type: "css" };`,
		source.descriptor_js(.Module),
		diag.DIAG_P_INVALID_IMPORT_EXPORT,
	)

	// Lone surrogate in string export/import name rejected.
	_ = _expect_err(
		t,
		&env,
		`export { a as "\uD800" } from "m";`,
		source.descriptor_js(.Module),
		diag.DIAG_P_INVALID_IMPORT_EXPORT,
	)
	_ = _expect_err(
		t,
		&env,
		`import { "\uD800" as a } from "m";`,
		source.descriptor_js(.Module),
		diag.DIAG_P_INVALID_IMPORT_EXPORT,
	)

	// Duplicate export & duplicate `export default` emit DIAG_P_DUPLICATE_EXPORT with Prev_Decl label.
	{
		_ = _expect_err(
			t,
			&env,
			"export const a = 1; export const a = 2;",
			source.descriptor_js(.Module),
			diag.DIAG_P_DUPLICATE_EXPORT,
		)
		testing.expect(t, len(env.bag.items) >= 1 && len(env.bag.items[0].labels) == 1, "Prev_Decl label attached")
		if len(env.bag.items) >= 1 && len(env.bag.items[0].labels) == 1 {
			testing.expect_value(t, env.bag.items[0].labels[0].kind, diag.Label_Kind.Prev_Decl)
		}
	}
	_ = _expect_err(
		t,
		&env,
		"export default 1; export default 2;",
		source.descriptor_js(.Module),
		diag.DIAG_P_DUPLICATE_EXPORT,
	)
}

// =============================================================================
// 7. Platform Hooks, Options & Error Recovery
// =============================================================================

@(test)
test_platform_hooks_options_and_recovery :: proc(t: ^testing.T) {
	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	// `omit_parens=false` vs `omit_parens=true`.
	{
		r_keep := _expect_ok(t, &env, "(1 + 2);", source.descriptor_js(.Script), Parse_Options{omit_parens = false})
		_, is_paren := _first_expr(t, r_keep, "(1 + 2);").(^ast.Paren_Expr)
		testing.expect(t, is_paren, "omit_parens=false preserves Paren_Expr")

		r_omit := _expect_ok(t, &env, "(1 + 2);", source.descriptor_js(.Script), Parse_Options{omit_parens = true})
		_, is_bin := _first_expr(t, r_omit, "(1 + 2);").(^ast.Binary_Expr)
		testing.expect(t, is_bin, "omit_parens=true unwraps Paren_Expr")
	}

	// `retain_tokens=true` & `skip_module_record=true`.
	{
		res := _expect_ok(
			t,
			&env,
			"import x from 'y'; const a = 1;",
			source.descriptor_js(.Module),
			Parse_Options{retain_tokens = true, skip_module_record = true},
		)
		testing.expect(t, !res.has_module_record, "skip_module_record=true disables Module_Record")
		testing.expect(t, len(res.tokens) >= 8, "retain_tokens=true populates tokens slice")
	}

	// `parse_section` with host `base_offset` & `parse_expression_until` for Svelte `{expr}` + nested template `` `hi ${x}` ``.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))

		host_src := "<script>const x = 1;</script><p>{`hi ${x + 1}`}</p>"
		host_sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "App.svelte", host_src, source.descriptor_js(.Module))
		testing.expect(t, sf_err == nil, "host from_string ok")

		prev := context.allocator
		context.allocator = runtime.panic_allocator()

		// Script section [8, 20): `const x = 1;`
		sec_res := parse_section(&env.a, &host_sf, sp.from_bounds(8, 20), source.descriptor_js(.Module), &env.bag)
		// Svelte expression starting at byte 33 (right after `{`): `` `hi ${x + 1}` `` until outer `}` at byte 47.
		expr_res := parse_expression_until(
			&env.a,
			&host_sf,
			33,
			{.R_Curly},
			source.descriptor_js(.Module),
			&env.bag,
		)

		context.allocator = prev

		testing.expect(t, !sec_res.has_errors && len(sec_res.program.body) == 1, "parse_section parsed 1 decl")
		decl := sec_res.program.body[0].(^ast.Variable_Declaration)
		testing.expect_value(t, decl.span, sp.from_bounds(8, 20))

		testing.expect(t, !expr_res.has_errors && !expr_res.has_fatal_error, "parse_expression_until clean")
		testing.expect_value(t, expr_res.stop_token, lexer.Token_Kind.Host_Stop)
		testing.expect_value(t, expr_res.end_offset, u32(46))
		tl, is_tl := expr_res.expr.(^ast.Template_Literal)
		testing.expect(t, is_tl && len(tl.expressions) == 1 && tl.span == sp.from_bounds(33, 46), "nested template span matches host offsets")
	}

	// `parse_section` diagnostic gets Host_Span_Adjusted flag & host-file byte offsets.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
		host_src := "<script>const = 1;</script>"
		host_sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "Bad.svelte", host_src, source.descriptor_js(.Module))
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		res := parse_section(&env.a, &host_sf, sp.from_bounds(8, 18), source.descriptor_js(.Module), &env.bag)
		context.allocator = prev
		testing.expect(t, res.has_errors && len(env.bag.items) >= 1, "bad section produces diagnostic")
		if len(env.bag.items) >= 1 {
			testing.expect(t, .Host_Span_Adjusted in env.bag.items[0].flags, "Host_Span_Adjusted set")
			testing.expect(t, env.bag.items[0].span.start >= 8 && env.bag.items[0].span.end <= 18, "diag span in host range")
		}
	}

	// `.Sync_Statements` multi-error recovery produces `Invalid_*` nodes and keeps parsing subsequent statements.
	{
		src := "const a = ; const b = 2; function ( { } const c = 3;"
		res := _expect_err(
			t,
			&env,
			src,
			source.descriptor_js(.Script),
			diag.DIAG_NONE,
			Parse_Options{recovery_mode = .Sync_Statements},
		)
		testing.expect(t, len(env.bag.items) >= 2, "Sync_Statements should report multiple errors")
		testing.expect(t, len(res.program.body) >= 3, "Sync_Statements should retain recovered & subsequent statements")
		has_invalid := (.Invalid_Expr in res.program.present_kinds) || (.Invalid_Stmt in res.program.present_kinds)
		testing.expect(t, has_invalid, "Sync_Statements should produce Invalid_* recovery nodes")
	}

	// `max_recursion_depth` guard emits DIAG_P_DEPTH_LIMIT cleanly.
	{
		deep := "((((((((((((((((1))))))))))))))))"
		res := _expect_err(
			t,
			&env,
			deep,
			source.descriptor_js(.Script),
			diag.DIAG_P_DEPTH_LIMIT,
			Parse_Options{max_recursion_depth = 8},
		)
		testing.expect(t, res.has_fatal_error, "depth limit sets fatal error")
	}

	// Git merge conflict markers emit DIAG_P_MERGE_CONFLICT.
	{
		conflict := "const a = 1;\n<<<<<<< HEAD\nconst b = 2;\n=======\nconst b = 3;\n>>>>>>> feature\n"
		res := _expect_err(t, &env, conflict, source.descriptor_js(.Script), diag.DIAG_P_MERGE_CONFLICT)
		testing.expect(t, res.has_fatal_error, "merge conflict sets fatal error")
	}

	// Standalone `parse_expression` with `runtime.panic_allocator()`.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
		sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "expr.js", "a?.b ?? (c + d)", source.descriptor_js(.Script))
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		eres := parse_expression(&env.a, &sf, &env.bag)
		context.allocator = prev
		testing.expect(t, !eres.has_errors && !eres.has_fatal_error, "parse_expression clean")
		log_expr, ok := eres.expr.(^ast.Logical_Expr)
		testing.expect(t, ok && log_expr.op == .Coalesce, "parse_expression returns Logical_Expr ??")
	}
}

@(test)
test_audit_regressions :: proc(t: ^testing.T) {
	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	// 1. Escaped reserved/statement keywords MUST emit DIAG_P_ESCAPED_KEYWORD.
	escaped_kw_script_cases := [?]string{
		`i\u0066 (x) {}`,
		`\u0076ar x = 1;`,
		`\u0063onst x = 1;`,
		`function f() { \u0072eturn 1; }`,
		`if (x) a; \u0065lse b;`,
		`do {} \u0077hile (x);`,
		`\u0077hile (x) {}`,
		`for (let x \u0069n o) {}`,
		`for (let x \u006ff arr) {}`,
		`switch (x) { \u0063ase 1: break; }`,
		`switch (x) { \u0064efault: break; }`,
		`try {} \u0063atch (e) {}`,
		`try {} catch (e) {} \u0066inally {}`,
		`class A \u0065xtends B {}`,
	}
	for src in escaped_kw_script_cases {
		_ = _expect_err(t, &env, src, source.descriptor_js(.Script), diag.DIAG_P_ESCAPED_KEYWORD)
	}

	escaped_kw_module_cases := [?]string{
		`\u0065xport \u0064efault 1;`,
		`export \u0064efault 1;`,
		`\u0069mport "a";`,
	}
	for src in escaped_kw_module_cases {
		_ = _expect_err(t, &env, src, source.descriptor_js(.Module), diag.DIAG_P_ESCAPED_KEYWORD)
	}

	// Single diagnostic on escaped function/class expressions (no duplicate).
	for src in ([?]string{`(\u0066unction() {})`, `(\u0063lass {})`}) {
		_ = _expect_err(t, &env, src, source.descriptor_js(.Script), diag.DIAG_P_ESCAPED_KEYWORD)
		testing.expect_value(t, len(env.bag.items), 1)
	}

	// Escaped contextual keywords in identifier/property positions remain 100% VALID.
	valid_escaped_cases := [?]string{
		`var f\u0072om = 1;`,
		`for (l\u0065t of []) {}`,
		`obj.i\u0066;`,
		`const o = { i\u0066: 1, g\u0065t() {} };`,
		`class C { st\u0061tic() {} }`,
	}
	for src in valid_escaped_cases {
		_ = _expect_ok(t, &env, src, source.descriptor_js(.Script))
	}

	// 2. `new.foo` recovery in `.Sync_Statements` mode (non-fatal, parses subsequent statement).
	{
		res := _expect_err(
			t,
			&env,
			"new.foo; const x = 1;",
			source.descriptor_js(.Script),
			diag.DIAG_P_INVALID_NEW_TARGET,
			Parse_Options{recovery_mode = .Sync_Statements},
		)
		testing.expect(t, !res.has_fatal_error, "new.foo in Sync_Statements must not be fatal")
		testing.expect_value(t, len(res.program.body), 2)
		_, second_is_decl := res.program.body[1].(^ast.Variable_Declaration)
		testing.expect(t, second_is_decl, "subsequent declaration recovered after new.foo")
	}

	// 3. Single clear diagnostic (no duplicates) for `class if`, `function if`, `import if`, `super?.foo`.
	{
		_ = _expect_err(t, &env, "class if {}", source.descriptor_js(.Script), diag.DIAG_P_UNEXPECTED_IDENTIFIER)
		testing.expect_value(t, len(env.bag.items), 1)

		_ = _expect_err(t, &env, "function if() {}", source.descriptor_js(.Script), diag.DIAG_P_UNEXPECTED_IDENTIFIER)
		testing.expect_value(t, len(env.bag.items), 1)

		_ = _expect_err(t, &env, `import if from "a";`, source.descriptor_js(.Module), diag.DIAG_P_UNEXPECTED_IDENTIFIER)
		testing.expect_value(t, len(env.bag.items), 1)

		_ = _expect_err(
			t,
			&env,
			"class C extends B { m() { super?.foo; } }",
			source.descriptor_js(.Script),
			diag.DIAG_P_INVALID_SUPER,
		)
		testing.expect_value(t, len(env.bag.items), 1)
	}

	// 4. 3+ duplicate exports keep the FIRST declaration span in `exported_bindings` and `Prev_Decl`.
	{
		src := "export const a = 1; export const a = 2; export const a = 3;"
		res := _expect_err(t, &env, src, source.descriptor_js(.Module), diag.DIAG_P_DUPLICATE_EXPORT)
		testing.expect_value(t, len(env.bag.items), 2)
		first_span := res.module_record.exported_bindings["a"]
		testing.expect_value(t, first_span, sp.from_bounds(13, 14))
		if len(env.bag.items) == 2 {
			d0 := env.bag.items[0]
			d1 := env.bag.items[1]
			testing.expect_value(t, d0.span, sp.from_bounds(33, 34))
			testing.expect_value(t, d1.span, sp.from_bounds(53, 54))
			testing.expect(t, len(d0.labels) == 1 && d0.labels[0].span == first_span && d0.labels[0].kind == .Prev_Decl, "2nd dup points to 1st")
			testing.expect(t, len(d1.labels) == 1 && d1.labels[0].span == first_span && d1.labels[0].kind == .Prev_Decl, "3rd dup points to 1st")
		}
	}

	// 5. Contextual-keyword & ident single-param arrows preserve `/*#__NO_SIDE_EFFECTS__*/`.
	{
		for src in ([?]string{"/*#__NO_SIDE_EFFECTS__*/ get => 1;", "/*#__NO_SIDE_EFFECTS__*/ x => 1;"}) {
			res := _expect_ok(t, &env, src, source.descriptor_js(.Script))
			arr, ok := _first_expr(t, res, src).(^ast.Arrow_Function_Expr)
			testing.expect(t, ok && .Pure in arr.flags, "single-param arrow should preserve Pure flag")
		}
		// Non-arrow identifier expression must NOT falsely mark comment applied.
		res := _expect_ok(t, &env, "/*#__NO_SIDE_EFFECTS__*/ x + 1;", source.descriptor_js(.Script))
		testing.expect(t, len(res.program.comments) == 1 && res.program.comments[0].annotation == .None, "non-arrow must not apply NO_SIDE_EFFECTS")
	}

	// 6. `parse_expression` Fail_Fast unwind updates `shared_invalid_expr.diag_index` after `bag_rewind`.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
		sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "bad.js", "a + )", source.descriptor_js(.Script))
		eres := parse_expression(&env.a, &sf, &env.bag)
		testing.expect(t, eres.has_fatal_error && len(env.bag.items) >= 1, "bad expr is fatal")
		inv, is_inv := eres.expr.(^ast.Invalid_Expr)
		testing.expect(t, is_inv && int(inv.diag_index) < len(env.bag.items), "Invalid_Expr diag_index in bounds")
		if is_inv && int(inv.diag_index) < len(env.bag.items) {
			testing.expect(t, .Fatal in env.bag.items[inv.diag_index].flags, "diag_index points to fatal diag")
		}
	}

	// 7. Module_Record_Builder map-indexed re-export resolution (>8 imports).
	{
		src := `
			import { a0, a1, a2, a3, a4, a5, a6, a7, a8, a9 } from "./m.js";
			const localOnly = 1;
			export { a0, a9, localOnly };
		`
		res := _expect_ok(t, &env, src, source.descriptor_js(.Module))
		testing.expect_value(t, len(res.module_record.import_entries), 10)
		testing.expect_value(t, len(res.module_record.indirect_export_entries), 2)
		testing.expect_value(t, len(res.module_record.local_export_entries), 1)
	}
}

@(test)
test_parser_oom_guard_tiny_static_arena :: proc(t: ^testing.T) {
	// Build a ~200 KiB realistic JS payload that easily exhausts a 16 KiB Static_VM arena.
	sb := strings.builder_make(0, 210 * 1024, context.allocator)
	defer strings.builder_destroy(&sb)
	chunk := `export class Worker { #n = 0; constructor(a, b = 1) { this.x = a + b; } run(items) { let s = 0; for (const it of items) { s += it?.val ?? 0; } return s; } }
export const calc = (x, y) => ({ sum: x + y, prod: x * y, list: [x, y, x - y] });
`
	for strings.builder_len(sb) < 200 * 1024 {
		strings.write_string(&sb, chunk)
	}
	js_src := strings.to_string(sb)

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "oom_200k.js", js_src, source.descriptor_js(.Module))
	testing.expect(t, sf_err == nil, "from_string must succeed")
	defer source.destroy(&sf)

	// 1. Default Fail_Fast mode: graceful OOM exit with DIAG_X_ENGINE_OOM.
	{
		a: arena.Arena
		init_err := arena.init(&a, arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = 16 * 1024,
			commit_size  = 16 * 1024,
		})
		testing.expect_value(t, init_err, runtime.Allocator_Error.None)
		defer arena.destroy(&a)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), runtime.Allocator_Error.None)
		defer diag.bag_destroy(&bag)

		res := parse(&a, &sf, &bag, {})
		testing.expect(t, res.has_errors, "OOM parse must set has_errors")
		testing.expect(t, res.has_fatal_error, "OOM parse must set has_fatal_error")

		found_oom := false
		for d in bag.items {
			if d.code == diag.DIAG_X_ENGINE_OOM && .Fatal in d.flags && d.tag == "engine_oom" {
				found_oom = true
				break
			}
		}
		testing.expect(t, found_oom, "OOM parse must emit fatal DIAG_X_ENGINE_OOM diagnostic")
	}

	// 2. Sync_Statements recovery mode: must also unwind immediately on OOM without spinning or crashing.
	{
		a: arena.Arena
		init_err := arena.init(&a, arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = 16 * 1024,
			commit_size  = 16 * 1024,
		})
		testing.expect_value(t, init_err, runtime.Allocator_Error.None)
		defer arena.destroy(&a)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), runtime.Allocator_Error.None)
		defer diag.bag_destroy(&bag)

		res := parse(&a, &sf, &bag, Parse_Options{recovery_mode = .Sync_Statements})
		testing.expect(t, res.has_errors, "Sync_Statements OOM parse must set has_errors")
		testing.expect(t, res.has_fatal_error, "Sync_Statements OOM parse must set has_fatal_error")

		found_oom := false
		for d in bag.items {
			if d.code == diag.DIAG_X_ENGINE_OOM && .Fatal in d.flags {
				found_oom = true
				break
			}
		}
		testing.expect(t, found_oom, "Sync_Statements OOM parse must emit fatal DIAG_X_ENGINE_OOM")
	}

	// 3. TypeScript 200 KiB payload in 16 KiB Static_VM arena (exercises TS types & generics under OOM).
	{
		ts_sb := strings.builder_make(0, 210 * 1024, context.allocator)
		defer strings.builder_destroy(&ts_sb)
		ts_chunk := `export interface Box<T extends Record<string, unknown>> { readonly value: T; map<U>(fn: (x: T) => U): Box<Record<string, U>>; }
export type Pair<A, B> = readonly [A, B] & { tag: string };
export function wrap<T>(v: T): { value: T } { return { value: v } as { value: T }; }
`
		for strings.builder_len(ts_sb) < 200 * 1024 {
			strings.write_string(&ts_sb, ts_chunk)
		}
		ts_sf, ts_err := source.from_string(
			sp.SOURCE_ID_FIRST,
			"oom_200k.ts",
			strings.to_string(ts_sb),
			source.descriptor_ts(.Module),
		)
		testing.expect(t, ts_err == nil, "from_string ts must succeed")
		defer source.destroy(&ts_sf)

		a: arena.Arena
		testing.expect_value(
			t,
			arena.init(&a, arena.Arena_Options{mode = .Static_VM, reserve_size = 16 * 1024, commit_size = 16 * 1024}),
			runtime.Allocator_Error.None,
		)
		defer arena.destroy(&a)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), runtime.Allocator_Error.None)
		defer diag.bag_destroy(&bag)

		res := parse(&a, &ts_sf, &bag, {})
		testing.expect(t, res.has_errors && res.has_fatal_error, "TS OOM parse must report fatal error")
		found_oom := false
		for d in bag.items {
			if d.code == diag.DIAG_X_ENGINE_OOM {
				found_oom = true
				break
			}
		}
		testing.expect(t, found_oom, "TS OOM parse must emit DIAG_X_ENGINE_OOM")
	}

	// 4. Standalone parse_expression OOM guard.
	{
		expr_sb := strings.builder_make(0, 64 * 1024, context.allocator)
		defer strings.builder_destroy(&expr_sb)
		strings.write_string(&expr_sb, "[")
		for i in 0 ..< 4000 {
			if i > 0 {
				strings.write_string(&expr_sb, ",")
			}
			strings.write_string(&expr_sb, "{a:1,b:2}")
		}
		strings.write_string(&expr_sb, "]")
		esf, eerr := source.from_string(
			sp.SOURCE_ID_FIRST,
			"oom_expr.js",
			strings.to_string(expr_sb),
			source.descriptor_js(.Script),
		)
		testing.expect(t, eerr == nil, "from_string expr must succeed")
		defer source.destroy(&esf)

		a: arena.Arena
		testing.expect_value(
			t,
			arena.init(&a, arena.Arena_Options{mode = .Static_VM, reserve_size = 16 * 1024, commit_size = 16 * 1024}),
			runtime.Allocator_Error.None,
		)
		defer arena.destroy(&a)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), runtime.Allocator_Error.None)
		defer diag.bag_destroy(&bag)

		eres := parse_expression(&a, &esf, &bag, {})
		testing.expect(t, eres.has_errors && eres.has_fatal_error, "parse_expression OOM must report fatal error")
		found_oom := false
		for d in bag.items {
			if d.code == diag.DIAG_X_ENGINE_OOM {
				found_oom = true
				break
			}
		}
		testing.expect(t, found_oom, "parse_expression OOM must emit DIAG_X_ENGINE_OOM")
	}
}

@(test)
test_parser_host_primary_expr_hook :: proc(t: ^testing.T) {
	Hook_State :: struct {
		host_src:    string,
		call_count:  int,
		last_offset: u32,
		sentinel:    int,
	}

	mock_host_hook :: proc(user_data: rawptr, host_offset: u32) -> (u32, rawptr, bool) {
		st := (^Hook_State)(user_data)
		st.call_count += 1
		st.last_offset = host_offset

		// Scan a minimal self-closing tag `<.../>` in host coordinates.
		idx := int(host_offset)
		if idx >= len(st.host_src) || st.host_src[idx] != '<' {
			return 0, nil, false
		}
		for i := idx + 1; i + 1 < len(st.host_src); i += 1 {
			if st.host_src[i] == '/' && st.host_src[i + 1] == '>' {
				return u32(i + 2), &st.sentinel, true
			}
		}
		return 0, nil, false
	}

	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	astro_desc, astro_ok := source.descriptor_from_path("src/pages/index.astro")
	testing.expect(t, astro_ok, "expected .astro descriptor")

	// 1. `cond && <div />` embedded inside `{...}` at base_offset > 0.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))

		host_src := "---\nconst cond = true;\n---\n<main>{cond && <div />}</main>"
		// Byte offset right after `{`
		expr_start := u32(strings.index(host_src, "cond &&"))
		tag_start := u32(strings.index(host_src, "<div />"))
		tag_end := tag_start + u32(len("<div />"))
		close_brace := u32(strings.index(host_src, "}</main>"))
		testing.expect(t, expr_start > 0, "base_offset must be > 0")

		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "src/pages/index.astro", host_src, astro_desc)
		testing.expect_value(t, sf_err, nil)
		defer source.destroy(&sf)

		st := Hook_State{host_src = host_src, sentinel = 42}
		opts := Parse_Options{
			host_primary_expr_hook      = mock_host_hook,
			host_primary_expr_user_data = &st,
		}
		res := parse_expression_until(&env.a, &sf, expr_start, {.R_Curly}, astro_desc, &env.bag, opts)
		testing.expect_value(t, res.has_errors, false)
		testing.expect_value(t, res.stop_token, lexer.Token_Kind.Host_Stop)
		testing.expect_value(t, res.end_offset, close_brace)
		testing.expect_value(t, st.call_count, 1)
		testing.expect_value(t, st.last_offset, tag_start)

		log_expr, is_log := res.expr.(^ast.Logical_Expr)
		testing.expect(t, is_log && log_expr != nil, "expected Logical_Expr")
		if is_log && log_expr != nil {
			host_expr, is_host := log_expr.right.(^ast.Host_Expr)
			testing.expect(t, is_host && host_expr != nil, "expected Host_Expr on RHS")
			if is_host && host_expr != nil {
				testing.expect_value(t, host_expr.span, sp.from_bounds(tag_start, tag_end))
				testing.expect_value(t, host_expr.payload, rawptr(&st.sentinel))
				testing.expect_value(t, ast.node_kind(host_expr), ast.Ast_Kind.Host_Expr)
			}
		}
	}

	// 2. `items.map(x => <li/>)` at base_offset > 0.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))

		host_src := "<ul>{items.map(x => <li/>)}</ul>"
		expr_start := u32(strings.index(host_src, "items.map"))
		tag_start := u32(strings.index(host_src, "<li/>"))
		tag_end := tag_start + u32(len("<li/>"))
		close_brace := u32(strings.index(host_src, "}</ul>"))
		testing.expect(t, expr_start > 0, "base_offset must be > 0")

		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "src/pages/list.astro", host_src, astro_desc)
		testing.expect_value(t, sf_err, nil)
		defer source.destroy(&sf)

		st := Hook_State{host_src = host_src, sentinel = 99}
		opts := Parse_Options{
			host_primary_expr_hook      = mock_host_hook,
			host_primary_expr_user_data = &st,
		}
		res := parse_expression_until(&env.a, &sf, expr_start, {.R_Curly}, astro_desc, &env.bag, opts)
		testing.expect_value(t, res.has_errors, false)
		testing.expect_value(t, res.stop_token, lexer.Token_Kind.Host_Stop)
		testing.expect_value(t, res.end_offset, close_brace)
		testing.expect_value(t, st.call_count, 1)

		call_expr, is_call := res.expr.(^ast.Call_Expr)
		testing.expect(t, is_call && call_expr != nil && len(call_expr.arguments) == 1, "expected Call_Expr")
		if is_call && call_expr != nil && len(call_expr.arguments) == 1 {
			arg_expr, is_arg_expr := ast.argument_as_expr(call_expr.arguments[0])
			testing.expect(t, is_arg_expr, "expected Expr argument")
			if is_arg_expr {
				arrow, is_arrow := arg_expr.(^ast.Arrow_Function_Expr)
				testing.expect(t, is_arrow && arrow != nil, "expected Arrow_Function_Expr")
				if is_arrow && arrow != nil {
					body_expr, is_body_expr := arrow.body.(ast.Expr)
					testing.expect(t, is_body_expr, "expected expression arrow body")
					if is_body_expr {
						host_expr, is_host := body_expr.(^ast.Host_Expr)
						testing.expect(t, is_host && host_expr != nil, "expected Host_Expr arrow body")
						if is_host && host_expr != nil {
							testing.expect_value(t, host_expr.span, sp.from_bounds(tag_start, tag_end))
							testing.expect_value(t, host_expr.payload, rawptr(&st.sentinel))
						}
					}
				}
			}
		}
	}

	// 3. `a < b` must parse as Binary_Expr and NOT invoke the host hook.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))

		host_src := "<div>{a < b}</div>"
		expr_start := u32(strings.index(host_src, "a < b"))
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "src/pages/cmp.astro", host_src, astro_desc)
		testing.expect_value(t, sf_err, nil)
		defer source.destroy(&sf)

		st := Hook_State{host_src = host_src}
		opts := Parse_Options{
			host_primary_expr_hook      = mock_host_hook,
			host_primary_expr_user_data = &st,
		}
		res := parse_expression_until(&env.a, &sf, expr_start, {.R_Curly}, astro_desc, &env.bag, opts)
		testing.expect_value(t, res.has_errors, false)
		testing.expect_value(t, res.stop_token, lexer.Token_Kind.Host_Stop)
		testing.expect_value(t, st.call_count, 0)
		bin, is_bin := res.expr.(^ast.Binary_Expr)
		testing.expect(t, is_bin && bin != nil && bin.op == .Less_Than, "expected Binary_Expr <")
	}

	// 4. `fn<string>(x)` must parse as generic Call_Expr and NOT invoke the host hook.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))

		host_src := "<div>{fn<string>(x)}</div>"
		expr_start := u32(strings.index(host_src, "fn<string>"))
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "src/pages/gen.astro", host_src, astro_desc)
		testing.expect_value(t, sf_err, nil)
		defer source.destroy(&sf)

		st := Hook_State{host_src = host_src}
		opts := Parse_Options{
			host_primary_expr_hook      = mock_host_hook,
			host_primary_expr_user_data = &st,
		}
		res := parse_expression_until(&env.a, &sf, expr_start, {.R_Curly}, astro_desc, &env.bag, opts)
		testing.expect_value(t, res.has_errors, false)
		testing.expect_value(t, res.stop_token, lexer.Token_Kind.Host_Stop)
		testing.expect_value(t, st.call_count, 0)
		call_expr, is_call := res.expr.(^ast.Call_Expr)
		testing.expect(
			t,
			is_call && call_expr != nil && call_expr.type_arguments != nil && len(call_expr.arguments) == 1,
			"expected generic Call_Expr with type_arguments",
		)
	}
}

@(test)
test_multi_iteration_arena_reset_dirty_memory_reuse :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	// Exercises all alloc_uninit hot AST nodes, Small_Buf inline + spill, Cover_Scratch,
	// zero-checkpoint TSX/cover paths, leaf expression/type fast-exits, and pure annotations.
	src := `
const x: string = "hello";
const n: number = 42;
const ref: MyType = x;
const sum = (n) + (n + 1);
const mem = obj.default;
const call0 = fn(1, 2, 3, 4, 5, 6, 7, 8, 9, 10);
const pureCall = /*@__PURE__*/ fn(x);
const arr0 = x => x;
const arr1 = (a) => a;
const arr2 = (a: string) => a;
const arr3 = (a?: number) => a;
const arr4 = (a, b: boolean) => a;
const arr5 = <T,>(v: T): T => v;
const el0 = <div />;
const el1 = <div className="a" type="button" disabled data-id="1" role="main" tabIndex={0}><span>hi</span><div></div></div>;
const el2 = <div extends />;
const el3 = <this>ok</this>;
obj.default;
interface Props { title: string; readonly count?: number; "aria-label": string; [k]: boolean; }
const objLit = { a: 1, b, "c": 2, [k]: 3 };
const { to } = target;
const { single, } = target;
const { p1, p2: renamed, p3 = 1, [k]: comp, ...restObj } = target;
const arrowPat = ({ a, b = 2, [k]: c }) => a;
`
	desc, desc_ok := source.descriptor_from_path("reuse.tsx")
	testing.expect(t, desc_ok, "expected valid tsx descriptor")
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "reuse.tsx", src, desc)
	testing.expect_value(t, sf_err, nil)
	defer source.destroy(&sf)

	for iter in 0 ..< 8 {
		// Deliberately poison the arena backing pages with 0xAA before resetting so every
		// subsequent `arena.alloc_uninit` receives non-zero dirty memory.
		if dirty, err := arena.alloc_slice(&a, u8, 64 * 1024); err == nil {
			for i in 0 ..< len(dirty) {
				dirty[i] = 0xAA
			}
		}
		arena.reset(&a)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), nil)

		res := parse(&a, &sf, &bag)
		testing.expectf(t, !res.has_errors && !res.has_fatal_error && res.program != nil, "iter %d failed with %d errors", iter, len(bag.items))
		if res.program == nil {
			continue
		}
		testing.expect_value(t, len(res.program.body), 24)

		// Verify Binding_Ident, String_Literal, Ts_Type_Annotation on `const x: string = "hello";`
		vd0 := res.program.body[0].(^ast.Variable_Declaration)
		bi0 := vd0.declarations[0].binding.(^ast.Binding_Ident)
		testing.expect_value(t, bi0.symbol_id, syntax.SYMBOL_ID_NONE)
		testing.expect_value(t, bi0.name, "x")
		sl0 := vd0.declarations[0].init.(^ast.String_Literal)
		testing.expect_value(t, sl0.flags, ast.String_Lit_Flags{})
		testing.expect_value(t, string(sl0.value), "hello")

		// Verify Numeric_Literal on `const n: number = 42;`
		vd1 := res.program.body[1].(^ast.Variable_Declaration)
		nl1 := vd1.declarations[0].init.(^ast.Numeric_Literal)
		testing.expect_value(t, nl1.base, ast.Numeric_Base.Decimal)
		testing.expect_value(t, nl1.flags, ast.Numeric_Lit_Flags{})
		testing.expect_value(t, nl1.value, f64(42))

		// Verify Ts_Type_Reference + inline Ident_Ref on `const ref: MyType = x;`
		vd2 := res.program.body[2].(^ast.Variable_Declaration)
		tref := vd2.declarations[0].type_annotation.(^ast.Ts_Type_Reference)
		testing.expect(t, tref.type_arguments == nil, "type_arguments must be nil (not dirty)")
		testing.expect(t, tref.qualified == nil, "qualified must be nil (not dirty)")
		tref_id := &tref.ident
		testing.expect_value(t, tref_id.reference_id, syntax.REFERENCE_ID_NONE)
		testing.expect_value(t, tref_id.name, "MyType")
		init_id := vd2.declarations[0].init.(^ast.Ident_Ref)
		testing.expect_value(t, init_id.reference_id, syntax.REFERENCE_ID_NONE)
		testing.expect_value(t, init_id.name, "x")

		// Verify Binary_Expr on `const sum = (n) + (n + 1);`
		vd3 := res.program.body[3].(^ast.Variable_Declaration)
		bin := vd3.declarations[0].init.(^ast.Binary_Expr)
		testing.expect_value(t, bin.op, syntax.Binary_Op.Addition)

		// Verify Static_Member_Expr + Ident_Name on `const mem = obj.default;`
		vd4 := res.program.body[4].(^ast.Variable_Declaration)
		sme := vd4.declarations[0].init.(^ast.Static_Member_Expr)
		testing.expect_value(t, sme.optional, false)
		testing.expect_value(t, sme.property.flags, ast.Ident_Flags{})
		testing.expect_value(t, sme.property.name, "default")

		// Verify Call_Expr + Small_Buf spill (10 args) on `const call0 = fn(1..10);`
		vd5 := res.program.body[5].(^ast.Variable_Declaration)
		call0 := vd5.declarations[0].init.(^ast.Call_Expr)
		testing.expect_value(t, call0.optional, false)
		testing.expect_value(t, call0.pure, false)
		testing.expect(t, call0.type_arguments == nil, "call0.type_arguments must be nil")
		testing.expect_value(t, len(call0.arguments), 10)

		// Verify /*@__PURE__*/ annotation on `const pureCall = /*@__PURE__*/ fn(x);`
		vd6 := res.program.body[6].(^ast.Variable_Declaration)
		pure_call := vd6.declarations[0].init.(^ast.Call_Expr)
		testing.expect_value(t, pure_call.pure, true)

		// Verify Jsx_Element (self-closing, 0 attrs) on `const el0 = <div />;`
		vd13 := res.program.body[13].(^ast.Variable_Declaration)
		el0 := vd13.declarations[0].init.(^ast.Jsx_Element)
		testing.expect_value(t, el0.opening_element.self_closing, true)
		testing.expect(t, el0.opening_element.type_arguments == nil, "el0 type_arguments must be nil")
		testing.expect_value(t, len(el0.opening_element.attributes), 0)
		testing.expect(t, !el0.has_closing, "el0 has_closing must be false")
		testing.expect_value(t, len(el0.children), 0)

		// Verify Jsx_Element (6 attrs -> Small_Buf spill, flat Jsx_Attribute_Item with/without value, flat Jsx_Child text & empty child element)
		vd14 := res.program.body[14].(^ast.Variable_Declaration)
		el1 := vd14.declarations[0].init.(^ast.Jsx_Element)
		testing.expect_value(t, el1.opening_element.self_closing, false)
		testing.expect_value(t, len(el1.opening_element.attributes), 6)
		testing.expect(t, el1.has_closing, "el1 has_closing must be true")
		disabled_attr := el1.opening_element.attributes[2]
		testing.expect_value(t, disabled_attr.kind, ast.Jsx_Attr_Kind.Boolean)
		testing.expect_value(t, disabled_attr.is_namespaced, false)
		testing.expect_value(t, disabled_attr.name.ident, "disabled")
		testing.expect_value(t, el1.children[0].kind, ast.Jsx_Child_Kind.Element)
		span_el := el1.children[0].payload.element
		testing.expect_value(t, span_el.children[0].kind, ast.Jsx_Child_Kind.Text)
		testing.expect_value(t, span_el.children[0].only_trivia, false)
		testing.expect_value(t, span_el.children[0].payload.text, "hi")
		testing.expect_value(t, el1.children[1].kind, ast.Jsx_Child_Kind.Element)
		empty_div := el1.children[1].payload.element
		testing.expect_value(t, len(empty_div.children), 0)

		// Verify `<this>ok</this>` matches This_Expr on both opening and closing tags
		vd16 := res.program.body[16].(^ast.Variable_Declaration)
		el3 := vd16.declarations[0].init.(^ast.Jsx_Element)
		_, open_is_this := el3.opening_element.name.(^ast.This_Expr)
		_, close_is_this := el3.closing_element.name.(^ast.This_Expr)
		testing.expect(t, open_is_this && el3.has_closing && close_is_this, "expected This_Expr on both <this> and </this>")

		// Verify Expr_Stmt at body[17]
		es := res.program.body[17].(^ast.Expr_Stmt)
		testing.expect(t, es != nil && es.expression != nil, "expected Expr_Stmt")

		// Verify Ts_Property_Signature inline ident_key vs explicit key at body[18]
		iface := res.program.body[18].(^ast.Ts_Interface_Declaration)
		testing.expect_value(t, len(iface.body.body), 4)
		sig0 := iface.body.body[0].(^ast.Ts_Property_Signature)
		testing.expect(t, sig0.key == nil && !sig0.computed && !sig0.optional && !sig0.readonly, "sig0 inline flags clean")
		testing.expect_value(t, sig0.ident_key.name, "title")
		testing.expect_value(t, sig0.ident_key.flags, ast.Ident_Flags{})
		sig1 := iface.body.body[1].(^ast.Ts_Property_Signature)
		testing.expect(t, sig1.key == nil && !sig1.computed && sig1.optional && sig1.readonly, "sig1 inline flags clean")
		testing.expect_value(t, sig1.ident_key.name, "count")
		sig2 := iface.body.body[2].(^ast.Ts_Property_Signature)
		_, sig2_is_str := ast.ts_property_signature_key(sig2).(^ast.String_Literal)
		testing.expect(t, sig2.key != nil && sig2_is_str && sig2.ident_key.name == "", "sig2 explicit key clean")
		sig3 := iface.body.body[3].(^ast.Ts_Property_Signature)
		testing.expect(t, sig3.key != nil && sig3.computed && sig3.ident_key.name == "", "sig3 computed key clean")

		// Verify Object_Property inline ident_key vs explicit key at body[19]
		vd_obj := res.program.body[19].(^ast.Variable_Declaration)
		obj_lit := vd_obj.declarations[0].init.(^ast.Object_Expr)
		testing.expect_value(t, len(obj_lit.properties), 4)
		op0 := obj_lit.properties[0].(^ast.Object_Property)
		testing.expect(t, op0.key == nil && op0.flags == {}, "op0 inline key clean")
		testing.expect_value(t, op0.ident_key.name, "a")
		op1 := obj_lit.properties[1].(^ast.Object_Property)
		testing.expect(t, op1.key == nil && op1.flags == {.Shorthand}, "op1 shorthand inline key clean")
		testing.expect_value(t, op1.ident_key.name, "b")
		op2 := obj_lit.properties[2].(^ast.Object_Property)
		_, op2_is_str := ast.object_property_key(op2).(^ast.String_Literal)
		testing.expect(t, op2.key != nil && op2_is_str && op2.ident_key.name == "", "op2 explicit key clean")
		op3 := obj_lit.properties[3].(^ast.Object_Property)
		testing.expect(t, op3.key != nil && (.Computed in op3.flags) && op3.ident_key.name == "", "op3 computed key clean")

		// Verify 1-prop direct Object_Pattern fast paths (`{ to }` and `{ single, }`) at body[20..21]
		vd_pat1 := res.program.body[20].(^ast.Variable_Declaration)
		pat1 := vd_pat1.declarations[0].binding.(^ast.Object_Pattern)
		testing.expect(t, len(pat1.properties) == 1 && pat1.rest == nil, "pat1 single prop")
		testing.expect(t, pat1.properties[0].key == nil && pat1.properties[0].shorthand && !pat1.properties[0].computed, "pat1[0] inline flags clean")
		testing.expect_value(t, pat1.properties[0].ident_key.name, "to")

		vd_pat2 := res.program.body[21].(^ast.Variable_Declaration)
		pat2 := vd_pat2.declarations[0].binding.(^ast.Object_Pattern)
		testing.expect(t, len(pat2.properties) == 1 && pat2.rest == nil, "pat2 single trailing-comma prop")
		testing.expect(t, pat2.properties[0].key == nil && pat2.properties[0].shorthand && !pat2.properties[0].computed, "pat2[0] inline flags clean")
		testing.expect_value(t, pat2.properties[0].ident_key.name, "single")

		// Verify multi-prop Object_Pattern (inline + computed + rest) at body[22]
		vd_pat3 := res.program.body[22].(^ast.Variable_Declaration)
		pat3 := vd_pat3.declarations[0].binding.(^ast.Object_Pattern)
		testing.expect(t, len(pat3.properties) == 4 && pat3.rest != nil, "pat3 4 props + rest")
		testing.expect(t, pat3.properties[0].key == nil && pat3.properties[0].shorthand && pat3.properties[0].ident_key.name == "p1", "pat3[0] p1")
		testing.expect(t, pat3.properties[1].key == nil && !pat3.properties[1].shorthand && pat3.properties[1].ident_key.name == "p2", "pat3[1] p2")
		testing.expect(t, pat3.properties[2].key == nil && pat3.properties[2].shorthand && pat3.properties[2].ident_key.name == "p3", "pat3[2] p3")
		testing.expect(t, pat3.properties[3].key != nil && pat3.properties[3].computed && pat3.properties[3].ident_key.name == "", "pat3[3] computed")

		// Verify arrow cover-grammar Object_Pattern conversion at body[23]
		vd_arr := res.program.body[23].(^ast.Variable_Declaration)
		arr_fn := vd_arr.declarations[0].init.(^ast.Arrow_Function_Expr)
		arr_pat := arr_fn.params.items[0].pattern.(^ast.Object_Pattern)
		testing.expect_value(t, len(arr_pat.properties), 3)
		testing.expect(t, arr_pat.properties[0].key == nil && arr_pat.properties[0].shorthand && arr_pat.properties[0].ident_key.name == "a", "arr_pat[0] a")
		testing.expect(t, arr_pat.properties[1].key == nil && arr_pat.properties[1].shorthand && arr_pat.properties[1].ident_key.name == "b", "arr_pat[1] b")
		testing.expect(t, arr_pat.properties[2].key != nil && arr_pat.properties[2].computed && arr_pat.properties[2].ident_key.name == "", "arr_pat[2] computed")
	}
}

@(test)
test_top_level_await_skip_module_record_unambiguous :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	// Exercises all 3 Unambiguous top-level `await` paths (A: module syntax discovered later,
	// B: script error -> retry as module -> commit or restore, C: pure script) with
	// `skip_module_record = true` where `p.module_builder` is intentionally uninitialized.
	Case :: struct {
		code:      string,
		is_module: bool,
		want_err:  bool,
	}
	cases := [?]Case{
		// Path A: `await` identifier followed by module syntax -> rewind + reparse as Module.
		{"await / 1; export const x = 1;", true, true},
		{"const x = await; export { x };", true, true},
		{"await; export {};", true, true},
		// Path B (commit): `await 1;` fails as Script, succeeds when retried as Module.
		{"await 1;", true, false},
		{"const x = await fetch('u');", true, false},
		// Path B (restore first parse): fails as Script AND fails as Module -> snapshots & restores.
		{"await 1; const = ;", false, true},
		// Path C (pure Script): valid Script with `await` as identifier, no module syntax.
		{"var await = 1; await + 2;", false, false},
	}

	for tc, idx in cases {
		arena.reset(&a)
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), .None)
		sf, sf_err := source.from_string(sp.Source_Id(idx + 1), "tla.js", tc.code, source.descriptor_js(.Unambiguous))
		testing.expect_value(t, sf_err, nil)

		res := parse(&a, &sf, &bag, Parse_Options{skip_module_record = true})
		testing.expectf(t, !res.has_module_record, "case %d: skip_module_record must leave has_module_record=false", idx)
		testing.expectf(t, res.has_errors == tc.want_err, "case %d (%q): has_errors got %v, want %v", idx, tc.code, res.has_errors, tc.want_err)
		if !tc.want_err && res.program != nil {
			got_mod := .Is_Module in res.program.flags
			testing.expectf(t, got_mod == tc.is_module, "case %d (%q): Is_Module got %v, want %v", idx, tc.code, got_mod, tc.is_module)
		}
	}
}

@(test)
test_oom_unwind_sink_cover_and_small_buf_truncation :: proc(t: ^testing.T) {
	// Sweep tight Static_VM sizes over cover-grammar destructuring arrows, destructuring assignments,
	// and Small_Buf-spilling statement/array/parameter lists so OOM hits mid-conversion and mid-spill:
	// must NEVER crash on aliased _oom_unwind_sink pointers and must NEVER silently truncate without error.
	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)

	for i in 0 ..< 80 {
		strings.write_string(&sb, "const f")
		strings.write_int(&sb, i)
		strings.write_string(&sb, " = ([a = 1, [b, c = 2], ...r1], {x, y: [z = 3], w = 4, ...r2}) => ([a, b, ...r1] = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]);\n")
	}
	src := strings.to_string(sb)

	sizes := [?]uint{4096, 8192, 16384, 32768}
	for sz in sizes {
		tight: arena.Arena
		testing.expect_value(
			t,
			arena.init(&tight, arena.Arena_Options{mode = .Static_VM, reserve_size = sz, commit_size = 4096}),
			nil,
		)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)

		sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "oom_cover.js", src, source.descriptor_js(.Module))
		res := parse(&tight, &sf, &bag)
		testing.expectf(
			t,
			res.has_errors && res.has_fatal_error,
			"tight arena (%dB) must report fatal OOM instead of silently truncating",
			sz,
		)

		diag.bag_destroy(&bag)
		arena.destroy(&tight)
	}
}

@(test)
test_ts_namespace_export_rejects_modifiers :: proc(t: ^testing.T) {
	// `export as namespace X` cannot be preceded by modifiers (`static`, `declare`, `public`, `const`).
	cases := [?]struct {
		code:     string,
		want_err: bool,
	}{
		{"export var p;\nexport as namespace Good;\n", false},
		{"export var p;\ndeclare export as namespace BadDeclare;\n", true},
		{"export var p;\nstatic export as namespace BadStatic;\n", true},
		{"export var p;\npublic export as namespace BadPublic;\n", true},
		{"export var p;\nconst export as namespace BadConst;\n", true},
	}

	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {}), nil)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), nil)
	defer diag.bag_destroy(&bag)

	desc, _ := source.descriptor_from_path("umd.d.ts")
	for tc, idx in cases {
		arena.reset(&a)
		diag.bag_reset(&bag)

		sf, sf_err := source.from_string(sp.Source_Id(idx + 1), "umd.d.ts", tc.code, desc)
		testing.expect_value(t, sf_err, nil)

		res := parse(&a, &sf, &bag)
		testing.expectf(t, res.has_errors == tc.want_err, "case %d (%q): has_errors got %v, want %v", idx, tc.code, res.has_errors, tc.want_err)
	}
}
