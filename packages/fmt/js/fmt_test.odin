#+vet explicit-allocators
package fmt_js

import "core:log"
import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import "mimir:str"
import ir "mimir_fmt:ir"

// =============================================================================
// Automated Invariant Harness: Idempotency + Re-Parse + AST Equivalence + Comments
// =============================================================================

@(private = "file")
_OPTION_MATRIX := [5]ir.Format_Options{
	ir.DEFAULT_FORMAT_OPTIONS,
	{
		line_width      = 40,
		indent_width    = 2,
		indent_style    = .Tab,
		quotes          = .Single,
		semicolons      = .As_Needed,
		trailing_commas = .None,
	},
	{
		line_width      = 80,
		indent_width    = 2,
		indent_style    = .Space,
		quotes          = .Single,
		semicolons      = .As_Needed,
		trailing_commas = .All,
	},
	{
		line_width      = 80,
		indent_width    = 4,
		indent_style    = .Tab,
		quotes          = .Double,
		semicolons      = .Always,
		trailing_commas = .None,
	},
	{
		line_width      = 40,
		indent_width    = 2,
		indent_style    = .Space,
		quotes          = .Double,
		semicolons      = .As_Needed,
		trailing_commas = .All,
	},
}

@(private = "file")
_assert_invariants :: proc(
	t: ^testing.T,
	src: string,
	desc: source.Source_Descriptor,
	opts: ir.Format_Options,
	label: string = "",
) -> string {
	alloc := context.allocator
	diags: diag.Diag_Bag
	_ = diag.bag_init(&diags, {}, alloc)
	defer diag.bag_destroy(&diags)

	res1 := format_js(src, desc, opts, nil, &diags, sp.SOURCE_ID_NONE, alloc)
	if !res1.ok || res1.skipped_syntax_error {
		for d in diags.items {
			log.errorf("[%s] diag: code=%v tag=%s hint=%s span=%d..%d", label, d.code, d.tag, d.hint, d.span.start, d.span.end)
		}
		log.errorf("[%s] format_js failed (ok=%v skipped=%v c_in=%d c_out=%d diags=%d)\nSRC:\n%s",
			label, res1.ok, res1.skipped_syntax_error, res1.comments_in, res1.comments_out, len(diags.items), src)
		testing.expect(t, false)
		return ""
	}
	if res1.comments_in != res1.comments_out {
		log.errorf("[%s] comment mismatch: in=%d out=%d\nOUT:\n%s", label, res1.comments_in, res1.comments_out, res1.output)
		testing.expect(t, false)
	}

	// 1. Strict idempotency: fmt(fmt(x)) == fmt(x).
	res2 := format_js(res1.output, desc, opts, nil, &diags, sp.SOURCE_ID_NONE, alloc)
	defer if len(res2.output) > 0 {
		delete(res2.output, alloc)
	}
	if !res2.ok {
		log.errorf("[%s] 2nd pass failed (skipped=%v c_in=%d c_out=%d)\nPASS1:\n%s",
			label, res2.skipped_syntax_error, res2.comments_in, res2.comments_out, res1.output)
		testing.expect(t, false)
	} else if res2.output != res1.output {
		log.errorf("[%s] NOT IDEMPOTENT!\n--- PASS 1 ---\n%s\n--- PASS 2 ---\n%s", label, res1.output, res2.output)
		testing.expect(t, false)
	} else {
		testing.expect(t, !res2.changed)
		testing.expect_value(t, res2.comments_in, res1.comments_in)
		testing.expect_value(t, res2.comments_out, res1.comments_in)
	}

	// 2. Re-parse + Structural AST equivalence (normalizing away redundant Parens and bare Empty_Stmts).
	_assert_ast_equivalent(t, src, res1.output, desc, label)
	return res1.output
}

@(private = "file")
_assert_matrix :: proc(t: ^testing.T, src: string, desc: source.Source_Descriptor, label: string) {
	alloc := context.allocator
	for opts in _OPTION_MATRIX {
		out := _assert_invariants(t, src, desc, opts, label)
		if len(out) > 0 {
			delete(out, alloc)
		}
	}
}

@(private = "file")
_assert_ast_equivalent :: proc(
	t: ^testing.T,
	src_a: string,
	src_b: string,
	desc: source.Source_Descriptor,
	label: string,
) {
	alloc := context.allocator
	a1, a2: arena.Arena
	_ = arena.init(&a1, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * mem.Megabyte, commit_size = 64 * mem.Kilobyte})
	defer arena.destroy(&a1)
	_ = arena.init(&a2, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * mem.Megabyte, commit_size = 64 * mem.Kilobyte})
	defer arena.destroy(&a2)

	sf1, _ := source.from_string(sp.SOURCE_ID_NONE, "a", src_a, desc)
	sf2, _ := source.from_string(sp.SOURCE_ID_NONE, "b", src_b, desc)

	bag1, bag2: diag.Diag_Bag
	_ = diag.bag_init(&bag1, {}, arena.allocator(&a1))
	_ = diag.bag_init(&bag2, {}, arena.allocator(&a2))

	p_opts := parser.Parse_Options{omit_parens = true, skip_module_record = true}
	r1 := parser.parse(&a1, &sf1, &bag1, p_opts)
	r2 := parser.parse(&a2, &sf2, &bag2, p_opts)

	if r1.has_errors || r1.program == nil {
		log.errorf("[%s] original input failed to parse!\nSRC:\n%s", label, src_a)
		testing.expect(t, false)
		return
	}
	if r2.has_errors || r2.program == nil {
		log.errorf("[%s] formatted output failed to re-parse (errs=%d)!\nOUT:\n%s", label, len(bag2.items), src_b)
		testing.expect(t, false)
		return
	}

	b1, b2: strings.Builder
	strings.builder_init(&b1, alloc)
	defer strings.builder_destroy(&b1)
	strings.builder_init(&b2, alloc)
	defer strings.builder_destroy(&b2)

	_fp_program(&b1, r1.program)
	_fp_program(&b2, r2.program)

	s1 := strings.to_string(b1)
	s2 := strings.to_string(b2)
	if s1 != s2 {
		log.errorf("[%s] AST MISMATCH!\n--- ORIGINAL ---\n%s\n--- FORMATTED ---\n%s\n--- FP ORIG ---\n%s\n--- FP FMT ---\n%s",
			label, src_a, src_b, s1, s2)
		testing.expect(t, false)
	}
}

// =============================================================================
// Structural AST Fingerprint Builder (for Semantic Equivalence Verification)
// =============================================================================

@(private = "file")
_fp_program :: proc(b: ^strings.Builder, prog: ^ast.Program) {
	strings.write_string(b, "Prog(")
	if prog.hashbang != nil {
		strings.write_string(b, "#!")
		strings.write_string(b, ir.trim_trailing_ws_line(prog.hashbang.value))
		strings.write_byte(b, ';')
	}
	for d in prog.directives {
		strings.write_string(b, "Dir:")
		strings.write_string(b, d.directive)
		strings.write_byte(b, ';')
	}
	_fp_stmt_list(b, prog.body)
	strings.write_byte(b, ')')
}

@(private = "file")
_fp_stmt_list :: proc(b: ^strings.Builder, stmts: []ast.Stmt) {
	strings.write_byte(b, '[')
	for s in stmts {
		if _, is_empty := s.(^ast.Empty_Stmt); is_empty {
			continue
		}
		_fp_stmt(b, s)
		strings.write_byte(b, ';')
	}
	strings.write_byte(b, ']')
}

@(private = "file")
_fp_stmt :: proc(b: ^strings.Builder, stmt: ast.Stmt) {
	if stmt == nil {
		strings.write_string(b, "nil")
		return
	}
	switch s in stmt {
	case ^ast.Invalid_Stmt:
		strings.write_string(b, "Invalid")
	case ^ast.Block_Stmt:
		strings.write_string(b, "Blk")
		_fp_stmt_list(b, s.body)
	case ^ast.Empty_Stmt:
		strings.write_string(b, "Empty")
	case ^ast.Expr_Stmt:
		strings.write_string(b, "ExprStmt(")
		_fp_expr(b, s.expression)
		strings.write_byte(b, ')')
	case ^ast.Variable_Declaration:
		strings.write_string(b, "Var(")
		strings.write_int(b, int(s.kind))
		strings.write_byte(b, ',')
		for &d in s.declarations {
			_fp_pat(b, d.binding)
			if d.type_annotation != nil {
				strings.write_byte(b, ':')
				_fp_ts_type(b, d.type_annotation)
			}
			if d.init != nil {
				strings.write_byte(b, '=')
				_fp_expr(b, d.init)
			}
			strings.write_byte(b, ',')
		}
		strings.write_byte(b, ')')
	case ^ast.If_Stmt:
		strings.write_string(b, "If(")
		_fp_expr(b, s.test)
		strings.write_byte(b, ',')
		_fp_stmt(b, s.consequent)
		strings.write_byte(b, ',')
		_fp_stmt(b, s.alternate)
		strings.write_byte(b, ')')
	case ^ast.While_Stmt:
		strings.write_string(b, "While(")
		_fp_expr(b, s.test)
		strings.write_byte(b, ',')
		_fp_stmt(b, s.body)
		strings.write_byte(b, ')')
	case ^ast.Do_While_Stmt:
		strings.write_string(b, "DoWhile(")
		_fp_stmt(b, s.body)
		strings.write_byte(b, ',')
		_fp_expr(b, s.test)
		strings.write_byte(b, ')')
	case ^ast.For_Stmt:
		strings.write_string(b, "For(")
		if s.init != nil {
			switch i in s.init {
			case ^ast.Variable_Declaration:
				_fp_stmt(b, i)
			case ast.Expr:
				_fp_expr(b, i)
			}
		}
		strings.write_byte(b, ';')
		_fp_expr(b, s.test)
		strings.write_byte(b, ';')
		_fp_expr(b, s.update)
		strings.write_byte(b, ';')
		_fp_stmt(b, s.body)
		strings.write_byte(b, ')')
	case ^ast.For_In_Stmt:
		strings.write_string(b, "ForIn(")
		switch l in s.left {
		case ^ast.Variable_Declaration:
			_fp_stmt(b, l)
		case ast.Assign_Target:
			_fp_assign_target(b, l)
		}
		strings.write_byte(b, ',')
		_fp_expr(b, s.right)
		strings.write_byte(b, ',')
		_fp_stmt(b, s.body)
		strings.write_byte(b, ')')
	case ^ast.For_Of_Stmt:
		strings.write_string(b, "ForOf(")
		if s.await {
			strings.write_string(b, "await,")
		}
		switch l in s.left {
		case ^ast.Variable_Declaration:
			_fp_stmt(b, l)
		case ast.Assign_Target:
			_fp_assign_target(b, l)
		}
		strings.write_byte(b, ',')
		_fp_expr(b, s.right)
		strings.write_byte(b, ',')
		_fp_stmt(b, s.body)
		strings.write_byte(b, ')')
	case ^ast.Continue_Stmt:
		strings.write_string(b, "Cont(")
		if s.label != nil {
			strings.write_string(b, s.label.name)
		}
		strings.write_byte(b, ')')
	case ^ast.Break_Stmt:
		strings.write_string(b, "Break(")
		if s.label != nil {
			strings.write_string(b, s.label.name)
		}
		strings.write_byte(b, ')')
	case ^ast.Return_Stmt:
		strings.write_string(b, "Ret(")
		_fp_expr(b, s.argument)
		strings.write_byte(b, ')')
	case ^ast.Throw_Stmt:
		strings.write_string(b, "Throw(")
		_fp_expr(b, s.argument)
		strings.write_byte(b, ')')
	case ^ast.With_Stmt:
		strings.write_string(b, "With(")
		_fp_expr(b, s.object)
		strings.write_byte(b, ',')
		_fp_stmt(b, s.body)
		strings.write_byte(b, ')')
	case ^ast.Switch_Stmt:
		strings.write_string(b, "Switch(")
		_fp_expr(b, s.discriminant)
		for c in s.cases {
			strings.write_string(b, "|Case(")
			_fp_expr(b, c.test)
			_fp_stmt_list(b, c.consequent)
			strings.write_byte(b, ')')
		}
		strings.write_byte(b, ')')
	case ^ast.Labeled_Stmt:
		strings.write_string(b, "Label(")
		if s.label != nil {
			strings.write_string(b, s.label.name)
		}
		strings.write_byte(b, ':')
		_fp_stmt(b, s.body)
		strings.write_byte(b, ')')
	case ^ast.Try_Stmt:
		strings.write_string(b, "Try(")
		_fp_stmt(b, s.block)
		if s.handler != nil {
			strings.write_string(b, ",Catch(")
			if s.handler.param != nil {
				_fp_pat(b, s.handler.param.pattern)
			}
			_fp_stmt(b, s.handler.body)
			strings.write_byte(b, ')')
		}
		if s.finalizer != nil {
			strings.write_string(b, ",Fin(")
			_fp_stmt(b, s.finalizer)
			strings.write_byte(b, ')')
		}
		strings.write_byte(b, ')')
	case ^ast.Debugger_Stmt:
		strings.write_string(b, "Debugger")
	case ^ast.Function_Node:
		_fp_func(b, s)
	case ^ast.Class_Node:
		_fp_class(b, s)
	case ^ast.Import_Declaration:
		strings.write_string(b, "Import(")
		strings.write_int(b, int(s.import_kind))
		strings.write_byte(b, ',')
		strings.write_int(b, int(s.phase))
		strings.write_byte(b, ',')
		strings.write_int(b, len(s.specifiers))
		strings.write_byte(b, ',')
		_fp_js_str(b, s.source.value)
		strings.write_byte(b, ')')
	case ^ast.Export_Declaration:
		strings.write_string(b, "ExportDecl(")
		_fp_stmt(b, ast.decl_to_stmt(s.declaration))
		strings.write_byte(b, ')')
	case ^ast.Export_Named_Declaration:
		strings.write_string(b, "ExportNamed(")
		strings.write_int(b, len(s.specifiers))
		strings.write_byte(b, ')')
	case ^ast.Export_From_Declaration:
		strings.write_string(b, "ExportFrom(")
		strings.write_int(b, len(s.specifiers))
		strings.write_byte(b, ',')
		_fp_js_str(b, s.source.value)
		strings.write_byte(b, ')')
	case ^ast.Export_Default_Declaration:
		strings.write_string(b, "ExportDefault(")
		switch d in s.declaration {
		case ^ast.Function_Node:
			_fp_func(b, d)
		case ^ast.Class_Node:
			_fp_class(b, d)
		case ^ast.Ts_Interface_Declaration:
			_fp_stmt(b, d)
		case ast.Expr:
			_fp_expr(b, d)
		}
		strings.write_byte(b, ')')
	case ^ast.Export_All_Declaration:
		strings.write_string(b, "ExportAll(")
		_fp_js_str(b, s.source.value)
		strings.write_byte(b, ')')
	case ^ast.Ts_Enum_Declaration:
		strings.write_string(b, "Enum(")
		if s.name != nil {
			strings.write_string(b, s.name.name)
		}
		strings.write_byte(b, ',')
		if s.body != nil {
			strings.write_int(b, len(s.body.members))
		}
		strings.write_byte(b, ')')
	case ^ast.Ts_Type_Alias_Declaration:
		strings.write_string(b, "TypeAlias(")
		if s.name != nil {
			strings.write_string(b, s.name.name)
		}
		strings.write_byte(b, '=')
		_fp_ts_type(b, s.type_annotation)
		strings.write_byte(b, ')')
	case ^ast.Ts_Interface_Declaration:
		strings.write_string(b, "Interface(")
		if s.name != nil {
			strings.write_string(b, s.name.name)
		}
		strings.write_byte(b, ',')
		if s.body != nil {
			strings.write_int(b, len(s.body.body))
		}
		strings.write_byte(b, ')')
	case ^ast.Ts_Module_Declaration:
		strings.write_string(b, "TsMod(")
		strings.write_int(b, int(s.kind))
		strings.write_byte(b, ')')
	case ^ast.Ts_Import_Equals_Declaration:
		strings.write_string(b, "TsImpEq(")
		if s.name != nil {
			strings.write_string(b, s.name.name)
		}
		strings.write_byte(b, ')')
	case ^ast.Ts_Export_Assignment:
		strings.write_string(b, "TsExpAssign(")
		_fp_expr(b, s.expression)
		strings.write_byte(b, ')')
	case ^ast.Ts_Namespace_Export_Declaration:
		strings.write_string(b, "TsNsExp(")
		if s.name != nil {
			strings.write_string(b, s.name.name)
		}
		strings.write_byte(b, ')')
	}
}

@(private = "file")
_fp_func :: proc(b: ^strings.Builder, fn: ^ast.Function_Node) {
	strings.write_string(b, "Fn(")
	if fn.name != nil {
		strings.write_string(b, fn.name.name)
	}
	strings.write_byte(b, ',')
	if fn.params != nil {
		strings.write_int(b, len(fn.params.items))
		if fn.params.rest != nil {
			strings.write_string(b, "+rest")
		}
	}
	if fn.body != nil {
		_fp_stmt_list(b, fn.body.statements)
	}
	strings.write_byte(b, ')')
}

@(private = "file")
_fp_class :: proc(b: ^strings.Builder, cls: ^ast.Class_Node) {
	strings.write_string(b, "Class(")
	if cls.name != nil {
		strings.write_string(b, cls.name.name)
	}
	strings.write_byte(b, ',')
	strings.write_int(b, len(cls.decorators))
	strings.write_byte(b, ',')
	if cls.super_class != nil {
		_fp_expr(b, cls.super_class)
	}
	strings.write_byte(b, ',')
	if cls.body != nil {
		strings.write_int(b, len(cls.body.body))
	}
	strings.write_byte(b, ')')
}

@(private = "file")
_fp_expr :: proc(b: ^strings.Builder, expr: ast.Expr) {
	if expr == nil {
		strings.write_string(b, "nil")
		return
	}
	switch e in expr {
	case ^ast.Paren_Expr:
		_fp_expr(b, e.expression)
	case ^ast.Invalid_Expr:
		strings.write_string(b, "InvE")
	case ^ast.Host_Expr:
		strings.write_string(b, "HostE")
	case ^ast.Boolean_Literal:
		strings.write_string(b, "T" if e.value else "F")
	case ^ast.Null_Literal:
		strings.write_string(b, "null")
	case ^ast.Numeric_Literal:
		strings.write_string(b, "Num:")
		strings.write_string(b, e.raw)
	case ^ast.BigInt_Literal:
		strings.write_string(b, "Big:")
		strings.write_string(b, e.value)
	case ^ast.String_Literal:
		strings.write_string(b, "Str:")
		_fp_js_str(b, e.value)
	case ^ast.RegExp_Literal:
		strings.write_string(b, "Re:")
		strings.write_string(b, e.pattern)
		strings.write_byte(b, '/')
		strings.write_int(b, int(transmute(u8)e.flags))
	case ^ast.Ident_Ref:
		strings.write_string(b, "Id:")
		strings.write_string(b, e.name)
	case ^ast.This_Expr:
		strings.write_string(b, "this")
	case ^ast.Super_Expr:
		strings.write_string(b, "super")
	case ^ast.Import_Meta:
		strings.write_string(b, "import.meta")
	case ^ast.New_Target:
		strings.write_string(b, "new.target")
	case ^ast.Array_Expr:
		strings.write_string(b, "Arr[")
		for el in e.elements {
			if _, is_el := el.(^ast.Elision); is_el {
				strings.write_string(b, "EL,")
			} else if sp_el, is_sp := el.(^ast.Spread_Element); is_sp {
				strings.write_string(b, "...")
				_fp_expr(b, sp_el.argument)
				strings.write_byte(b, ',')
			} else if ex, ok := ast.array_elem_as_expr(el); ok {
				_fp_expr(b, ex)
				strings.write_byte(b, ',')
			}
		}
		strings.write_byte(b, ']')
	case ^ast.Object_Expr:
		strings.write_string(b, "Obj{")
		for p in e.properties {
			switch prop in p {
			case ^ast.Object_Property:
				strings.write_string(b, "P(")
				_fp_expr(b, prop.value)
				strings.write_byte(b, ')')
			case ^ast.Object_Method_Property:
				strings.write_string(b, "M(")
				_fp_func(b, prop.value)
				strings.write_byte(b, ')')
			case ^ast.Spread_Element:
				strings.write_string(b, "...")
				_fp_expr(b, prop.argument)
			}
			strings.write_byte(b, ',')
		}
		strings.write_byte(b, '}')
	case ^ast.Function_Node:
		_fp_func(b, e)
	case ^ast.Arrow_Function_Expr:
		strings.write_string(b, "Arrow(")
		if e.params != nil {
			strings.write_int(b, len(e.params.items))
		}
		strings.write_string(b, "=>")
		switch body in e.body {
		case ^ast.Function_Body:
			_fp_stmt_list(b, body.statements)
		case ast.Expr:
			_fp_expr(b, body)
		}
		strings.write_byte(b, ')')
	case ^ast.Class_Node:
		_fp_class(b, e)
	case ^ast.Template_Literal:
		strings.write_string(b, "Tpl(")
		for q in e.quasis {
			strings.write_string(b, q.raw)
			strings.write_byte(b, '|')
		}
		for ex in e.expressions {
			_fp_expr(b, ex)
			strings.write_byte(b, ',')
		}
		strings.write_byte(b, ')')
	case ^ast.Tagged_Template_Expr:
		strings.write_string(b, "TagTpl(")
		_fp_expr(b, e.tag)
		strings.write_byte(b, ',')
		_fp_expr(b, e.quasi)
		strings.write_byte(b, ')')
	case ^ast.Static_Member_Expr:
		strings.write_string(b, "Mem(")
		_fp_expr(b, e.object)
		strings.write_string(b, "?." if e.optional else ".")
		strings.write_string(b, e.property.name)
		strings.write_byte(b, ')')
	case ^ast.Computed_Member_Expr:
		strings.write_string(b, "CMem(")
		_fp_expr(b, e.object)
		strings.write_byte(b, '[')
		_fp_expr(b, e.expression)
		strings.write_string(b, "])")
	case ^ast.Private_Field_Expr:
		strings.write_string(b, "PMem(")
		_fp_expr(b, e.object)
		strings.write_string(b, ".#")
		strings.write_string(b, e.field.name)
		strings.write_byte(b, ')')
	case ^ast.Call_Expr:
		strings.write_string(b, "Call(")
		_fp_expr(b, e.callee)
		strings.write_byte(b, '(')
		for a in e.arguments {
			if sp_el, is_sp := a.(^ast.Spread_Element); is_sp {
				strings.write_string(b, "...")
				_fp_expr(b, sp_el.argument)
			} else if ex, ok := ast.argument_as_expr(a); ok {
				_fp_expr(b, ex)
			}
			strings.write_byte(b, ',')
		}
		strings.write_string(b, "))")
	case ^ast.New_Expr:
		strings.write_string(b, "New(")
		_fp_expr(b, e.callee)
		strings.write_byte(b, ',')
		strings.write_int(b, len(e.arguments))
		strings.write_byte(b, ')')
	case ^ast.Update_Expr:
		strings.write_string(b, "Upd(")
		strings.write_string(b, "pre:" if e.prefix else "post:")
		strings.write_int(b, int(e.op))
		strings.write_byte(b, ')')
	case ^ast.Unary_Expr:
		strings.write_string(b, "Un(")
		strings.write_int(b, int(e.op))
		strings.write_byte(b, ',')
		_fp_expr(b, e.argument)
		strings.write_byte(b, ')')
	case ^ast.Binary_Expr:
		strings.write_string(b, "Bin(")
		strings.write_int(b, int(e.op))
		strings.write_byte(b, ',')
		_fp_expr(b, e.left)
		strings.write_byte(b, ',')
		_fp_expr(b, e.right)
		strings.write_byte(b, ')')
	case ^ast.Private_In_Expr:
		strings.write_string(b, "PIn(#")
		strings.write_string(b, e.left.name)
		strings.write_byte(b, ',')
		_fp_expr(b, e.right)
		strings.write_byte(b, ')')
	case ^ast.Logical_Expr:
		strings.write_string(b, "Log(")
		strings.write_int(b, int(e.op))
		strings.write_byte(b, ',')
		_fp_expr(b, e.left)
		strings.write_byte(b, ',')
		_fp_expr(b, e.right)
		strings.write_byte(b, ')')
	case ^ast.Conditional_Expr:
		strings.write_string(b, "Cond(")
		_fp_expr(b, e.test)
		strings.write_byte(b, '?')
		_fp_expr(b, e.consequent)
		strings.write_byte(b, ':')
		_fp_expr(b, e.alternate)
		strings.write_byte(b, ')')
	case ^ast.Assignment_Expr:
		strings.write_string(b, "Assign(")
		strings.write_int(b, int(e.op))
		strings.write_byte(b, ',')
		_fp_assign_target(b, e.left)
		strings.write_byte(b, ',')
		_fp_expr(b, e.right)
		strings.write_byte(b, ')')
	case ^ast.Sequence_Expr:
		strings.write_string(b, "Seq(")
		for ex in e.expressions {
			_fp_expr(b, ex)
			strings.write_byte(b, ',')
		}
		strings.write_byte(b, ')')
	case ^ast.Await_Expr:
		strings.write_string(b, "Await(")
		_fp_expr(b, e.argument)
		strings.write_byte(b, ')')
	case ^ast.Chain_Expr:
		strings.write_string(b, "Chain(")
		switch ce in e.expression {
		case ^ast.Call_Expr:
			_fp_expr(b, ce)
		case ^ast.Ts_Non_Null_Expr:
			_fp_expr(b, ce)
		case ^ast.Computed_Member_Expr:
			_fp_expr(b, ce)
		case ^ast.Static_Member_Expr:
			_fp_expr(b, ce)
		case ^ast.Private_Field_Expr:
			_fp_expr(b, ce)
		}
		strings.write_byte(b, ')')
	case ^ast.Yield_Expr:
		strings.write_string(b, "Yield(")
		if e.delegate {
			strings.write_byte(b, '*')
		}
		_fp_expr(b, e.argument)
		strings.write_byte(b, ')')
	case ^ast.Import_Expr:
		strings.write_string(b, "DynImp(")
		_fp_expr(b, e.source)
		strings.write_byte(b, ')')
	case ^ast.V8_Intrinsic_Expr:
		strings.write_string(b, "V8")
	case ^ast.Ts_As_Expr:
		strings.write_string(b, "As(")
		_fp_expr(b, e.expression)
		strings.write_byte(b, ',')
		_fp_ts_type(b, e.type_annotation)
		strings.write_byte(b, ')')
	case ^ast.Ts_Satisfies_Expr:
		strings.write_string(b, "Sat(")
		_fp_expr(b, e.expression)
		strings.write_byte(b, ',')
		_fp_ts_type(b, e.type_annotation)
		strings.write_byte(b, ')')
	case ^ast.Ts_Type_Assertion:
		strings.write_string(b, "TAssert(")
		_fp_ts_type(b, e.type_annotation)
		strings.write_byte(b, ',')
		_fp_expr(b, e.expression)
		strings.write_byte(b, ')')
	case ^ast.Ts_Non_Null_Expr:
		strings.write_string(b, "NonNull(")
		_fp_expr(b, e.expression)
		strings.write_byte(b, ')')
	case ^ast.Ts_Instantiation_Expr:
		strings.write_string(b, "Inst(")
		_fp_expr(b, e.expression)
		strings.write_byte(b, ')')
	case ^ast.Jsx_Element:
		strings.write_string(b, "JsxEl(")
		strings.write_int(b, len(e.opening_element.attributes))
		strings.write_byte(b, ',')
		for ch in e.children {
			if ch.kind == .Text && ch.only_trivia {
				continue
			}
			_fp_jsx_child(b, ch)
		}
		strings.write_byte(b, ')')
	case ^ast.Jsx_Fragment:
		strings.write_string(b, "JsxFrag(")
		for ch in e.children {
			if ch.kind == .Text && ch.only_trivia {
				continue
			}
			_fp_jsx_child(b, ch)
		}
		strings.write_byte(b, ')')
	}
}

@(private = "file")
_fp_jsx_child :: proc(b: ^strings.Builder, ch: ast.Jsx_Child) {
	switch ch.kind {
	case .Text:
		strings.write_string(b, "Txt")
	case .Element:
		_fp_expr(b, ch.payload.element)
	case .Fragment:
		_fp_expr(b, ch.payload.fragment)
	case .Expression_Container:
		strings.write_string(b, "JExpr(")
		_fp_expr(b, ch.payload.expr)
		strings.write_byte(b, ')')
	case .Spread_Child:
		strings.write_string(b, "JSp(")
		_fp_expr(b, ch.payload.spread.expression)
		strings.write_byte(b, ')')
	}
	strings.write_byte(b, ';')
}

@(private = "file")
_fp_pat :: proc(b: ^strings.Builder, pat: ast.Binding_Pattern) {
	if pat == nil {
		return
	}
	switch p in pat {
	case ^ast.Invalid_Binding:
		strings.write_string(b, "InvB")
	case ^ast.Binding_Ident:
		strings.write_string(b, p.name)
	case ^ast.Assignment_Pattern:
		_fp_pat(b, p.left)
		strings.write_byte(b, '=')
		_fp_expr(b, p.right)
	case ^ast.Object_Pattern:
		strings.write_string(b, "ObjP(")
		strings.write_int(b, len(p.properties))
		strings.write_byte(b, ')')
	case ^ast.Array_Pattern:
		strings.write_string(b, "ArrP(")
		strings.write_int(b, len(p.elements))
		strings.write_byte(b, ')')
	}
}

@(private = "file")
_fp_assign_target :: proc(b: ^strings.Builder, t: ast.Assign_Target) {
	switch x in t {
	case ^ast.Invalid_Expr:
		strings.write_string(b, "Inv")
	case ^ast.Ident_Ref:
		strings.write_string(b, x.name)
	case ^ast.Computed_Member_Expr:
		_fp_expr(b, x)
	case ^ast.Static_Member_Expr:
		_fp_expr(b, x)
	case ^ast.Private_Field_Expr:
		_fp_expr(b, x)
	case ^ast.Ts_As_Expr:
		_fp_expr(b, x)
	case ^ast.Ts_Satisfies_Expr:
		_fp_expr(b, x)
	case ^ast.Ts_Non_Null_Expr:
		_fp_expr(b, x)
	case ^ast.Ts_Type_Assertion:
		_fp_expr(b, x)
	case ^ast.Array_Assign_Target:
		strings.write_string(b, "ArrAT(")
		strings.write_int(b, len(x.elements))
		strings.write_byte(b, ')')
	case ^ast.Object_Assign_Target:
		strings.write_string(b, "ObjAT(")
		strings.write_int(b, len(x.properties))
		strings.write_byte(b, ')')
	}
}

@(private = "file")
_fp_ts_type :: proc(b: ^strings.Builder, ty: ast.Ts_Type) {
	if ty == nil {
		return
	}
	switch t in ty {
	case ^ast.Ts_Parenthesized_Type:
		_fp_ts_type(b, t.type_annotation)
	case ^ast.Invalid_Ts_Type:
		strings.write_string(b, "InvT")
	case ^ast.Ts_Any_Keyword:
		strings.write_string(b, "any")
	case ^ast.Ts_BigInt_Keyword:
		strings.write_string(b, "bigint")
	case ^ast.Ts_Boolean_Keyword:
		strings.write_string(b, "bool")
	case ^ast.Ts_Intrinsic_Keyword:
		strings.write_string(b, "intr")
	case ^ast.Ts_Never_Keyword:
		strings.write_string(b, "never")
	case ^ast.Ts_Null_Keyword:
		strings.write_string(b, "null")
	case ^ast.Ts_Number_Keyword:
		strings.write_string(b, "num")
	case ^ast.Ts_Object_Keyword:
		strings.write_string(b, "obj")
	case ^ast.Ts_String_Keyword:
		strings.write_string(b, "str")
	case ^ast.Ts_Symbol_Keyword:
		strings.write_string(b, "sym")
	case ^ast.Ts_This_Type:
		strings.write_string(b, "this")
	case ^ast.Ts_Undefined_Keyword:
		strings.write_string(b, "undef")
	case ^ast.Ts_Unknown_Keyword:
		strings.write_string(b, "unk")
	case ^ast.Ts_Void_Keyword:
		strings.write_string(b, "void")
	case ^ast.Ts_Array_Type:
		strings.write_string(b, "ArrT(")
		_fp_ts_type(b, t.element_type)
		strings.write_byte(b, ')')
	case ^ast.Ts_Conditional_Type:
		strings.write_string(b, "CondT(")
		_fp_ts_type(b, t.check_type)
		strings.write_byte(b, ',')
		_fp_ts_type(b, t.extends_type)
		strings.write_byte(b, ',')
		_fp_ts_type(b, t.true_type)
		strings.write_byte(b, ',')
		_fp_ts_type(b, t.false_type)
		strings.write_byte(b, ')')
	case ^ast.Ts_Constructor_Type:
		strings.write_string(b, "CtorT(")
		_fp_ts_type(b, t.return_type)
		strings.write_byte(b, ')')
	case ^ast.Ts_Function_Type:
		strings.write_string(b, "FnT(")
		_fp_ts_type(b, t.return_type)
		strings.write_byte(b, ')')
	case ^ast.Ts_Import_Type:
		strings.write_string(b, "ImpT")
	case ^ast.Ts_Indexed_Access_Type:
		strings.write_string(b, "IdxT(")
		_fp_ts_type(b, t.object_type)
		strings.write_byte(b, '[')
		_fp_ts_type(b, t.index_type)
		strings.write_string(b, "])")
	case ^ast.Ts_Infer_Type:
		strings.write_string(b, "InferT")
	case ^ast.Ts_Intersection_Type:
		strings.write_string(b, "AndT(")
		for sub in t.types {
			_fp_ts_type(b, sub)
			strings.write_byte(b, '&')
		}
		strings.write_byte(b, ')')
	case ^ast.Ts_Union_Type:
		strings.write_string(b, "OrT(")
		for sub in t.types {
			_fp_ts_type(b, sub)
			strings.write_byte(b, '|')
		}
		strings.write_byte(b, ')')
	case ^ast.Ts_Literal_Type:
		strings.write_string(b, "LitT")
	case ^ast.Ts_Mapped_Type:
		strings.write_string(b, "MapT(")
		_fp_ts_type(b, t.type_annotation)
		strings.write_byte(b, ')')
	case ^ast.Ts_Named_Tuple_Member:
		strings.write_string(b, "NTup")
	case ^ast.Ts_Template_Literal_Type:
		strings.write_string(b, "TplT")
	case ^ast.Ts_Tuple_Type:
		strings.write_string(b, "TupT(")
		strings.write_int(b, len(t.element_types))
		strings.write_byte(b, ')')
	case ^ast.Ts_Type_Literal:
		strings.write_string(b, "ObjT(")
		strings.write_int(b, len(t.members))
		strings.write_byte(b, ')')
	case ^ast.Ts_Type_Operator:
		strings.write_string(b, "OpT(")
		strings.write_int(b, int(t.op))
		strings.write_byte(b, ',')
		_fp_ts_type(b, t.type_annotation)
		strings.write_byte(b, ')')
	case ^ast.Ts_Type_Predicate:
		strings.write_string(b, "PredT")
	case ^ast.Ts_Type_Query:
		strings.write_string(b, "TypeofT")
	case ^ast.Ts_Type_Reference:
		strings.write_string(b, "RefT(")
		if t.qualified == nil {
			strings.write_string(b, t.ident.name)
		} else {
			strings.write_string(b, "Q")
		}
		strings.write_byte(b, ')')
	case ^ast.Jsdoc_Nullable_Type:
		strings.write_string(b, "JNull")
	case ^ast.Jsdoc_Non_Nullable_Type:
		strings.write_string(b, "JNonNull")
	case ^ast.Jsdoc_Unknown_Type:
		strings.write_string(b, "JUnk")
	}
}

@(private = "file")
_fp_js_str :: proc(b: ^strings.Builder, s: str.JS_String) {
	strings.write_byte(b, '"')
	strings.write_string(b, string(s))
	strings.write_byte(b, '"')
}

// =============================================================================
// Unit & Golden Formatting Tests
// =============================================================================

@(test)
test_js_basics_and_golden :: proc(t: ^testing.T) {
	desc := source.descriptor_js(.Module)
	src := `#!/usr/bin/env node
'use strict';

import   foo,   {  b , a as c  }   from   'mod' ;


const  obj={a:1,b:2};
const fn=x=>x+1;
const retObj=x=>({a:x});

if(a){foo(1,2);}else if(b){bar();}else{baz();}
`
	expected := `#!/usr/bin/env node
"use strict";

import foo, { b, a as c } from "mod";

const obj = { a: 1, b: 2 };
const fn = (x) => x + 1;
const retObj = (x) => ({ a: x });

if (a) {
  foo(1, 2);
} else if (b) {
  bar();
} else {
  baz();
}
`
	out := _assert_invariants(t, src, desc, ir.DEFAULT_FORMAT_OPTIONS, "js_basics")
	defer delete(out, context.allocator)
	testing.expect_value(t, out, expected)

	_assert_matrix(t, src, desc, "js_basics_matrix")
}

@(test)
test_js_declarations_control_flow_and_classes :: proc(t: ^testing.T) {
	desc := source.descriptor_js(.Module)
	src := `
using res = getRes();
async function* gen(a, b = 1, ...rest) {
  for (let i = 0; i < 10; i++) {
    if (i === 5) continue;
    if (i === 8) break;
    yield* inner(i);
  }
  for (const k in obj) {}
  for await (const v of stream) {
    try {
      await work(v);
    } catch {
      throw new Error("boom");
    } finally {
      cleanup();
    }
  }
  switch (x) {
    case 1:
      return 1;
    case 2: {
      return 2;
    }
    default:
      debugger;
  }
  do {
    step();
  } while (cond);
  while (flag);
  for (;;);
  outer: for (let j = 0; j < 3; j++) {
    break outer;
  }
}

@sealed
export class Widget extends Base {
  #secret = 42;
  static count = 0;
  accessor title = "hi";
  static {
    Widget.count += 1;
  }
  constructor(name) {
    super(name);
  }
  get secret() {
    return this.#secret;
  }
  set secret(v) {
    this.#secret = v;
  }
  async *items() {
    yield this.#secret;
  }
  [Symbol.iterator]() {
    return this.items();
  }
}
`
	_assert_matrix(t, src, desc, "js_control_classes")
}

@(test)
test_asi_traps_as_needed :: proc(t: ^testing.T) {
	desc := source.descriptor_js(.Module)
	opts := ir.Format_Options{
		line_width      = 80,
		indent_width    = 2,
		indent_style    = .Space,
		quotes          = .Double,
		semicolons      = .As_Needed,
		trailing_commas = .All,
	}

	src := `const a = 1;
[1, 2].forEach(fn);
const b = 2;
(a || b)();
const b2 = 2;
(fn)();
const c = 3;
` + "`tpl`" + `.trim();
const d = 4;
/re/.test(s);
const e = 5;
+x;
const f = 6;
-y;
if (ok) foo();
[3, 4].pop();
class C {
  x = 1;
  [k]() {}
  y = 2;
  *g() {}
}
`
	out := _assert_invariants(t, src, desc, opts, "asi_traps")
	defer delete(out, context.allocator)

	// Verify defensive leading semicolons were emitted!
	testing.expect(t, strings.contains(out, "\n;[1, 2].forEach(fn)"))
	testing.expect(t, strings.contains(out, "\n;(a || b)()"))
	testing.expect(t, strings.contains(out, "\n;`tpl`.trim()"))
	testing.expect(t, strings.contains(out, "\n;/re/.test(s)"))
	testing.expect(t, strings.contains(out, "\n;+x"))
	testing.expect(t, strings.contains(out, "\n;-y"))
	testing.expect(t, strings.contains(out, "\n;[3, 4].pop()"))

	_assert_matrix(t, src, desc, "asi_traps_matrix")
}

@(test)
test_asi_return_comment_and_empty_loops :: proc(t: ^testing.T) {
	desc := source.descriptor_js(.Module)
	src := `function f() {
  return (
    // keep parens to prevent ASI!
    a + b
  );
}
while (cond);
for (;;);
`
	_assert_matrix(t, src, desc, "asi_return_comment")
}

@(test)
test_precedence_and_operator_edge_cases :: proc(t: ^testing.T) {
	desc := source.descriptor_ts(.Module)
	src := `const e1 = a - (b - c);
const e2 = a / (b / c);
const e3 = a / (b * c);
const e4 = (a ** b) ** c;
const e5 = (-a) ** 2;
const e6 = a ** -b;
const e7 = (a ?? b) || c;
const e8 = a ?? (b && c);
const e9 = (a || b) ?? c;
const e10 = () => ({ a: 1 });
const e11 = () => ({ a: 1 }.a);
const e12 = () => (1, 2);
const e13 = a + +b;
const e14 = a - -b;
const e15 = a + ++b;
const e16 = + +x;
const e17 = - -x;
const e18 = new (f())();
const e19 = new (a().b)();
const e20 = new Foo().bar;
const e21 = (a?.b)();
const e22 = (a?.b).c;
const e23 = (a?.b)!;
const e24 = (1).toString();
const e25 = (a ? b : c) + 1;
const e26 = !(a ? b : c);
const e27 = (x as number) + 1;
const e28 = (x || y) as string;
const e29 = { a: 1 } satisfies Record<string, number>;
for ((a in b); ; ) {}
({ a } = obj);
[a, b] = [b, a];
(function () {})();
(class {})();
`
	out := _assert_invariants(t, src, desc, ir.DEFAULT_FORMAT_OPTIONS, "precedence_edges")
	defer delete(out, context.allocator)

	testing.expect(t, strings.contains(out, "a - (b - c)"))
	testing.expect(t, strings.contains(out, "(a ** b) ** c"))
	testing.expect(t, strings.contains(out, "(-a) ** 2"))
	testing.expect(t, strings.contains(out, "(a ?? b) || c"))
	testing.expect(t, strings.contains(out, "a ?? (b && c)"))
	testing.expect(t, strings.contains(out, "() => ({ a: 1 })"))
	testing.expect(t, strings.contains(out, "a + +b"))
	testing.expect(t, strings.contains(out, "a - -b"))
	testing.expect(t, strings.contains(out, "+ +x"))
	testing.expect(t, strings.contains(out, "- -x"))
	testing.expect(t, strings.contains(out, "new (f())()"))
	testing.expect(t, strings.contains(out, "(1).toString()"))

	_assert_matrix(t, src, desc, "precedence_edges_matrix")
}

@(test)
test_typescript_full_syntax :: proc(t: ^testing.T) {
	desc := source.descriptor_ts(.Module)
	src := `import type { Foo, Bar as Baz } from "./types";
import { type Qux, run } from "./mod" with { type: "json" };

export interface Service<in out T extends Record<string, unknown> = Record<string, any>> extends Base<T> {
  readonly id: string;
  name?: string;
  [key: string]: unknown;
  (input: T): Promise<void>;
  new (cfg: T): Service<T>;
  get value(): T;
  set value(v: T);
  exec<U>(this: Service<T>, arg: U): arg is U;
}

export function keepConst<const T>(x: T): T {
  return x;
}

export type Mapped<T> = { -readonly [K in keyof T as ` + "`get_${string & K}`" + `]-?: () => T[K] };
export type Unwrap<T> = T extends Promise<infer U extends object> ? U : T extends (infer V)[] ? V : never;
export type Tuple = [first: string, second?: number, ...rest: boolean[]];
export type Complex = ((a: string) => void)[] | (A & (B | C)) | keyof (A | B) | readonly string[];
export type Asserter = (x: unknown) => asserts x is string;
export type Imported = import("./mod").Ns.Item<number>;
export type Ctor = abstract new <T>(x: T) => T;
export type Query = typeof run<string>;

export const enum Color {
  Red = "red",
  Green = 1,
  Blue = 2,
}

export declare namespace App.Core {
  export function init(x: number): void;
  export function init(x: string): void;
  export abstract class Handler {
    protected readonly name: string;
    public constructor(public readonly id: number, private flag?: boolean);
    abstract handle(req: unknown): void;
  }
}

declare module "virtual:env" {
  export const MODE: string;
}

declare global {
  interface Window {
    __APP__?: boolean;
  }
}

const val = fn<number>(1) as unknown satisfies number;
const nonNull = maybe!.prop;
const inst = identity<string>;
`
	_assert_matrix(t, src, desc, "ts_full")
}

@(test)
test_ts_import_equals_and_export_assignment :: proc(t: ^testing.T) {
	desc := source.descriptor_ts(.Script)
	src := `import fs = require("fs");
import Alias = Ns.Sub;
export = fs;
`
	_assert_matrix(t, src, desc, "ts_import_equals")

	desc_dts := source.descriptor_dts(.Module)
	src_dts := `export as namespace MyLib;
declare module "shorthand";
`
	_assert_matrix(t, src_dts, desc_dts, "ts_dts_ns_export")
}

@(test)
test_jsx_and_tsx_formatting :: proc(t: ^testing.T) {
	desc_tsx := source.descriptor_tsx(.Module)
	src := `import React from "react";

const identity = <T,>(x: T): T => x;

export function Card<T>({ title, items, ...rest }: Props<T>) {
  return (
    <UI.Card<T>
      data-id="card-1"
      title="it's great"
      subtitle='say "hi"'
      disabled
      onClick={() => console.log(title)}
      {...rest}
    >
      {/* Header section */}
      <h1>Hello <b>{title}</b>!</h1>
      <p>
        Hello{" "}
        <span>world</span>
      </p>
      <>
        <svg:path xml:lang="en" d="M0 0" />
        <span> </span>
      </>
    </UI.Card>
  );
}
`
	out := _assert_invariants(t, src, desc_tsx, ir.DEFAULT_FORMAT_OPTIONS, "tsx_card")
	defer delete(out, context.allocator)

	// Verify TSX generic arrow trailing comma preserved, JSX inline spaces & `{" "}` & comments preserved!
	testing.expect(t, strings.contains(out, "<T,>(x: T): T => x"))
	testing.expect(t, strings.contains(out, "{/* Header section */}"))
	testing.expect(t, strings.contains(out, "<h1>Hello <b>{title}</b>!</h1>"))
	testing.expect(t, strings.contains(out, `Hello{" "}`))
	testing.expect(t, strings.contains(out, "<span> </span>"))

	_assert_matrix(t, src, desc_tsx, "tsx_card_matrix")
}

@(test)
test_quote_normalization_and_smart_quotes :: proc(t: ^testing.T) {
	desc := source.descriptor_js(.Module)
	src := `const a = 'hello';
const b = "world";
const c = "it's fine";
const d = 'say "hi"';
const e = 'escaped \'quote\'';
const f = "escaped \"quote\"";
`
	out_double := _assert_invariants(t, src, desc, ir.DEFAULT_FORMAT_OPTIONS, "quotes_double")
	defer delete(out_double, context.allocator)
	testing.expect(t, strings.contains(out_double, `const a = "hello";`))
	testing.expect(t, strings.contains(out_double, `const c = "it's fine";`))
	testing.expect(t, strings.contains(out_double, `const d = 'say "hi"';`))
	testing.expect(t, strings.contains(out_double, `const e = "escaped 'quote'";`))

	opts_single := ir.DEFAULT_FORMAT_OPTIONS
	opts_single.quotes = .Single
	out_single := _assert_invariants(t, src, desc, opts_single, "quotes_single")
	defer delete(out_single, context.allocator)
	testing.expect(t, strings.contains(out_single, `const a = 'hello';`))
	testing.expect(t, strings.contains(out_single, `const b = 'world';`))
	testing.expect(t, strings.contains(out_single, `const c = "it's fine";`))
	testing.expect(t, strings.contains(out_single, `const f = 'escaped "quote"';`))
}

@(test)
test_trailing_commas_and_sparse_arrays :: proc(t: ^testing.T) {
	desc := source.descriptor_ts(.Module)
	src := `const sparse = [1, ,];
const longArr = [alphaValueOne, betaValueTwo, gammaValueThree, deltaValueFour];
const fn = (alphaParamOne: string, betaParamTwo: number, ...restArgs: boolean[]) => {
  return longCall(alphaParamOne, betaParamTwo, restArgs);
};
type LongTup = [string, number, boolean, ...string[]];
type LongGen = Map<Record<string, number>, Array<boolean>>;
`
	opts_all := ir.Format_Options{
		line_width      = 40,
		indent_width    = 2,
		indent_style    = .Space,
		quotes          = .Double,
		semicolons      = .Always,
		trailing_commas = .All,
	}
	out_all := _assert_invariants(t, src, desc, opts_all, "trailing_all")
	defer delete(out_all, context.allocator)
	testing.expect(t, strings.contains(out_all, "[1, ,]"))
	testing.expect(t, strings.contains(out_all, "deltaValueFour,"))
	testing.expect(t, !strings.contains(out_all, "...restArgs: boolean[],"))
	testing.expect(t, !strings.contains(out_all, "...string[],"))

	opts_none := opts_all
	opts_none.trailing_commas = .None
	out_none := _assert_invariants(t, src, desc, opts_none, "trailing_none")
	defer delete(out_none, context.allocator)
	testing.expect(t, strings.contains(out_none, "[1, ,]"))
	testing.expect(t, !strings.contains(out_none, "deltaValueFour,"))
}

@(test)
test_comment_stress_and_mimir_fmt_ignore :: proc(t: ^testing.T) {
	desc := source.descriptor_ts(.Module)
	src := `#!/usr/bin/env node
// File header comment

/**
 * JSDoc comment
 * @param x input
 */
export function compute(
  /* param a */ a: number,
  b: number, // trailing param comment
) {
  // Leading statement comment
  const x = a + b; // Trailing statement comment

  // Empty containers with dangling comments:
  const emptyObj = { /* dangling obj */ };
  const emptyArr = [
    // dangling arr
  ];
  if (x > 0) {
    // dangling block
  }

  // mimir-fmt-ignore
  const   matrix = [
    1, 0, 0, // row 1
    0, 1, 0, // row 2
  ];

  const cfg = {
    // mimir-fmt-ignore
    raw:   1+2+3,
    clean: 1 + 2,
  };

  return x;
}

/* EOF block comment */
// EOF line comment
`
	out := _assert_invariants(t, src, desc, ir.DEFAULT_FORMAT_OPTIONS, "comment_stress")
	defer delete(out, context.allocator)

	// Verify mimir-fmt-ignore preserved exact raw formatting!
	testing.expect(t, strings.contains(out, "const   matrix = ["))
	testing.expect(t, strings.contains(out, "raw:   1+2+3"))
	// Verify non-ignored sibling was formatted cleanly!
	testing.expect(t, strings.contains(out, "clean: 1 + 2"))
	// Verify EOF comments preserved!
	testing.expect(t, strings.contains(out, "/* EOF block comment */"))
	testing.expect(t, strings.contains(out, "// EOF line comment"))

	_assert_matrix(t, src, desc, "comment_stress_matrix")
}

@(test)
test_comments_only_file :: proc(t: ^testing.T) {
	desc := source.descriptor_js(.Module)
	src := `// only comment 1

/* only comment 2 */
`
	_assert_matrix(t, src, desc, "comments_only")
}

@(test)
test_format_js_expr :: proc(t: ^testing.T) {
	desc_ts := source.descriptor_ts(.Module)
	desc_tsx := source.descriptor_tsx(.Module)

	// Fast path (no comments), heap allocator.
	out1, ok1 := format_js_expr("  a+b*c  ", desc_ts, ir.DEFAULT_FORMAT_OPTIONS, nil, context.allocator)
	defer if len(out1) > 0 {
		delete(out1, context.allocator)
	}
	testing.expect(t, ok1)
	testing.expect_value(t, out1, "a + b * c")

	// Comment path, arena allocator.
	out_arena: arena.Arena
	_ = arena.init(&out_arena, arena.Arena_Options{mode = .Growing_VM, reserve_size = 1 * mem.Megabyte, commit_size = 64 * mem.Kilobyte})
	defer arena.destroy(&out_arena)

	out2, ok2 := format_js_expr("items.filter(/* active */ x=>x.ok)", desc_ts, ir.DEFAULT_FORMAT_OPTIONS, &out_arena, {})
	testing.expect(t, ok2)
	testing.expect_value(t, out2, "items.filter(/* active */ (x) => x.ok)")

	// TSX expression.
	out3, ok3 := format_js_expr("cond ? <Badge   label='ok'/> : null", desc_tsx, ir.DEFAULT_FORMAT_OPTIONS, &out_arena, {})
	testing.expect(t, ok3)
	testing.expect_value(t, out3, `cond ? <Badge label="ok" /> : null`)

	// Empty expression.
	out4, ok4 := format_js_expr("   \n  ", desc_ts, ir.DEFAULT_FORMAT_OPTIONS, &out_arena, {})
	testing.expect(t, ok4)
	testing.expect_value(t, out4, "")

	// Syntax error returns ("", false).
	out5, ok5 := format_js_expr("a + * )", desc_ts, ir.DEFAULT_FORMAT_OPTIONS, &out_arena, {})
	testing.expect(t, !ok5)
	testing.expect_value(t, out5, "")
}

@(test)
test_syntax_error_safety_and_arena_output :: proc(t: ^testing.T) {
	desc := source.descriptor_ts(.Module)

	diags: diag.Diag_Bag
	_ = diag.bag_init(&diags, {}, context.allocator)
	defer diag.bag_destroy(&diags)

	res := format_js("const x = { a: 1, ;;;", desc, ir.DEFAULT_FORMAT_OPTIONS, nil, &diags, sp.SOURCE_ID_NONE, context.allocator)
	testing.expect(t, !res.ok)
	testing.expect(t, res.skipped_syntax_error)
	testing.expect(t, len(diags.items) > 0)

	// Out-arena allocation path (no caller delete needed).
	out_arena: arena.Arena
	_ = arena.init(&out_arena, arena.Arena_Options{mode = .Growing_VM, reserve_size = 1 * mem.Megabyte, commit_size = 64 * mem.Kilobyte})
	defer arena.destroy(&out_arena)

	res_ok := format_js("const  x=1+2", desc, ir.DEFAULT_FORMAT_OPTIONS, &out_arena, nil, sp.SOURCE_ID_NONE, {})
	testing.expect(t, res_ok.ok)
	testing.expect(t, res_ok.changed)
	testing.expect_value(t, res_ok.output, "const x = 1 + 2;\n")
}

@(test)
test_chains_templates_crlf_and_destructuring :: proc(t: ^testing.T) {
	desc := source.descriptor_ts(.Module)
	src := "const result = items.filter((item) => item.enabled).map((item) => item.value * 2).reduce((acc, v) => acc + v, 0);\r\n" +
		"const tpl = `line 1\r\n  indented ${a + b}\r\nline 3`;\r\n" +
		"const tagged = sql`SELECT * FROM ${table} WHERE id = ${id}`;\r\n" +
		"const { a, b: renamed = 1, [key]: [first, , ...restArr], ...restObj } = source;\r\n" +
		"({ a, b: [first = 2, ...restArr] } = source);\r\n" +
		"const mod = await import(\"./dyn\", { with: { type: \"json\" } });\r\n" +
		"const meta = import.meta.url;\r\n" +
		"import \"side-effect\";\r\n" +
		"import {} from \"empty-named\";\r\n" +
		"export * as allNs from \"./all\";\r\n" +
		"export type { Foo as Bar } from \"./types\";\r\n" +
		"export default (1, 2);\r\n"

	_assert_matrix(t, src, desc, "chains_tpl_crlf_destr")
}

@(test)
test_tricky_comment_positions_and_empty_containers :: proc(t: ^testing.T) {
	desc := source.descriptor_ts(.Module)
	src := `if (cond) /* before block */ {
  /* inside if */
} /* before else */ else /* after else */ {
  /* inside else */
}

try {
  /* try body */
} /* before catch */ catch (e) {
  /* catch body */
} /* before finally */ finally {
  /* finally body */
}

switch (val) {
  /* empty switch */
}

class EmptyClass {
  /* empty class */
}

interface EmptyIface {
  /* empty interface */
}

enum EmptyEnum {
  /* empty enum */
}

function emptyFn(/* empty params */) {
  /* empty body */
}

const expr = (/* lead */ a + /* mid */ b /* trail */) * c;
const binLine = a // line comment on lhs
  + b;

class Decorated {
  // mimir-fmt-ignore
  ugly   =   1+2;
  clean = 3 + 4;
}

enum IgnoredEnum {
  // mimir-fmt-ignore
  RAW = 1+2,
  CLEAN = 3 + 4,
}
`
	_assert_matrix(t, src, desc, "tricky_comments")
}

@(test)
test_jsx_edge_cases_and_multiline_text :: proc(t: ^testing.T) {
	desc_tsx := source.descriptor_tsx(.Module)
	src := `export const View = () => (
  <Section
    alpha="first-long-attribute"
    beta="second-long-attribute"
    gamma={someVeryLongExpressionName + anotherExpression}
    icon=<Icon />
    wrapped={<Icon />}
  >
    <p>
      Line one of text
      line two of text
    </p>
    <div>{/* before */ value /* after */}</div>
    <List>{...children}</List>
    <Empty></Empty>
    <>
      <A />

      <B />
    </>
  </Section>
);
`
	_assert_matrix(t, src, desc_tsx, "jsx_edges")
}

@(test)
test_symmetrical_logical_and_binary_chains :: proc(t: ^testing.T) {
	desc := source.descriptor_ts(.Module)
	alloc := context.allocator

	// Exact storage.ts 6-operand return chain: symmetrical break + return (...) parens,
	// plus short 2-operand flat return without parens.
	{
		src := `function isValidTask(candidate: Record<string, unknown>): boolean {
  return typeof candidate.id === "string" && typeof candidate.title === "string" && typeof candidate.completed === "boolean" && isPriority(candidate.priority) && typeof candidate.createdAt === "number" && Number.isFinite(candidate.createdAt);
}

function isShort(a: boolean, b: boolean): boolean {
  return a && b;
}
`
		expected := `function isValidTask(candidate: Record<string, unknown>): boolean {
  return (
    typeof candidate.id === "string" &&
    typeof candidate.title === "string" &&
    typeof candidate.completed === "boolean" &&
    isPriority(candidate.priority) &&
    typeof candidate.createdAt === "number" &&
    Number.isFinite(candidate.createdAt)
  );
}

function isShort(a: boolean, b: boolean): boolean {
  return a && b;
}
`
		out := _assert_invariants(t, src, desc, ir.DEFAULT_FORMAT_OPTIONS, "storage_ts_return_chain")
		defer delete(out, alloc)
		testing.expect_value(t, out, expected)
		_assert_matrix(t, src, desc, "storage_ts_return_chain_matrix")
	}

	// ||, ??, +, |, & chains and mixed precedence (a || b) && c.
	{
		src := `const fallback = primaryDisplayTitle || secondaryDisplayTitle || tertiaryDisplayTitle || defaultDisplayTitle;
const coalesced = firstOptionalSetting ?? secondOptionalSetting ?? thirdOptionalSetting ?? fallbackSetting;
const sum = firstLongSegmentValue + secondLongSegmentValue + thirdLongSegmentValue + fourthLongSegmentValue;
const flags = FLAG_READ_PERMISSION | FLAG_WRITE_PERMISSION | FLAG_EXECUTE_PERMISSION | FLAG_ADMIN_OVERRIDE;
const mask = MASK_LOWER_BYTE_BITS & MASK_MIDDLE_BYTE_BITS & MASK_UPPER_BYTE_BITS & MASK_RESERVED_BITS;
const mixed = (firstConditionFlag || secondConditionFlag) && thirdConditionFlag && fourthConditionFlag;
const rightNested = firstLongOperand && (secondLongOperand && thirdLongOperand && fourthLongOperand);
if (typeof candidate.id === "string" && typeof candidate.title === "string" && typeof candidate.completed === "boolean") {
  accept(candidate);
}
`
		expected := `const fallback = primaryDisplayTitle ||
  secondaryDisplayTitle ||
  tertiaryDisplayTitle ||
  defaultDisplayTitle;
const coalesced = firstOptionalSetting ??
  secondOptionalSetting ??
  thirdOptionalSetting ??
  fallbackSetting;
const sum = firstLongSegmentValue +
  secondLongSegmentValue +
  thirdLongSegmentValue +
  fourthLongSegmentValue;
const flags = FLAG_READ_PERMISSION |
  FLAG_WRITE_PERMISSION |
  FLAG_EXECUTE_PERMISSION |
  FLAG_ADMIN_OVERRIDE;
const mask = MASK_LOWER_BYTE_BITS &
  MASK_MIDDLE_BYTE_BITS &
  MASK_UPPER_BYTE_BITS &
  MASK_RESERVED_BITS;
const mixed = (firstConditionFlag || secondConditionFlag) &&
  thirdConditionFlag &&
  fourthConditionFlag;
const rightNested = firstLongOperand &&
  (secondLongOperand && thirdLongOperand && fourthLongOperand);
if (
  typeof candidate.id === "string" &&
  typeof candidate.title === "string" &&
  typeof candidate.completed === "boolean"
) {
  accept(candidate);
}
`
		out := _assert_invariants(t, src, desc, ir.DEFAULT_FORMAT_OPTIONS, "symmetrical_chains")
		defer delete(out, alloc)
		testing.expect_value(t, out, expected)
		_assert_matrix(t, src, desc, "symmetrical_chains_matrix")
	}

	// Chains with comments attached to inner operands and around operators.
	{
		src := `const withComments =
  /* lead a */ firstConditionValue &&
  // before b
  secondConditionValue &&
  thirdConditionValue // trailing on third
  && fourthConditionValue;

const parenComment =
  firstAlphaValue &&
  (secondBetaValue || thirdGammaValue // inside paren
  ) &&
  fourthDeltaValue;
`
		out := _assert_invariants(t, src, desc, ir.DEFAULT_FORMAT_OPTIONS, "chains_with_comments")
		defer delete(out, alloc)
		testing.expect(t, strings.contains(out, "/* lead a */"))
		testing.expect(t, strings.contains(out, "// before b"))
		testing.expect(t, strings.contains(out, "// trailing on third"))
		testing.expect(t, strings.contains(out, "// inside paren"))
		_assert_matrix(t, src, desc, "chains_with_comments_matrix")
	}
}

@(test)
test_return_and_throw_multiline_parens :: proc(t: ^testing.T) {
	desc_tsx := source.descriptor_tsx(.Module)
	alloc := context.allocator

	// Conditional, binary, sequence, JSX returns, explicit double parens unwrapped,
	// and ASI-safe throw.
	{
		src := `function pickLabel(isCompleted: boolean, isHighPriority: boolean): string {
  return isCompleted && isHighPriority ? "Completed high priority task item" : "Standard remaining task item";
}

function shortTernary(flag: boolean): number {
  return flag ? 1 : -1;
}

function doubleWrapped(a: boolean, b: boolean, c: boolean): boolean {
  return ((firstExtremelyLongConditionName && secondExtremelyLongConditionName && thirdExtremelyLongConditionName));
}

function seqReturn() {
  return firstLongSideEffectInvocation(), secondLongSideEffectInvocation(), thirdLongSideEffectInvocation();
}

function shortSeq() {
  return a(), b();
}

function renderShort() {
  return <Badge label="ok" />;
}

function renderLong() {
  return <StatusBadge data-testid="task-status-badge" label="Completed task item" variant="success" size="large" />;
}

function failCond(isFatal: boolean) {
  throw isFatal ? new FatalApplicationError("Unrecoverable state failure") : new RecoverableError("Retry later");
}

function returnTrailingLineComment(a: boolean, b: boolean) {
  return (
    a && b // keep inside parens
  );
}
`
		expected := `function pickLabel(isCompleted: boolean, isHighPriority: boolean): string {
  return (
    isCompleted && isHighPriority
      ? "Completed high priority task item"
      : "Standard remaining task item"
  );
}

function shortTernary(flag: boolean): number {
  return flag ? 1 : -1;
}

function doubleWrapped(a: boolean, b: boolean, c: boolean): boolean {
  return (
    firstExtremelyLongConditionName &&
    secondExtremelyLongConditionName &&
    thirdExtremelyLongConditionName
  );
}

function seqReturn() {
  return (
    firstLongSideEffectInvocation(),
    secondLongSideEffectInvocation(),
    thirdLongSideEffectInvocation()
  );
}

function shortSeq() {
  return a(), b();
}

function renderShort() {
  return <Badge label="ok" />;
}

function renderLong() {
  return (
    <StatusBadge
      data-testid="task-status-badge"
      label="Completed task item"
      variant="success"
      size="large"
    />
  );
}

function failCond(isFatal: boolean) {
  throw (
    isFatal
      ? new FatalApplicationError("Unrecoverable state failure")
      : new RecoverableError("Retry later")
  );
}

function returnTrailingLineComment(a: boolean, b: boolean) {
  return (
    a && b // keep inside parens
  );
}
`
		out := _assert_invariants(t, src, desc_tsx, ir.DEFAULT_FORMAT_OPTIONS, "return_throw_parens")
		defer delete(out, alloc)
		testing.expect_value(t, out, expected)
		_assert_matrix(t, src, desc_tsx, "return_throw_parens_matrix")
	}
}

@(test)
test_call_argument_hugging :: proc(t: ^testing.T) {
	desc := source.descriptor_ts(.Module)
	alloc := context.allocator

	// Exact tasks.ts single-arg block arrow hug, plus function expr, object literal,
	// array literal, and `new Promise(...)` single-arg hugs.
	{
		src := `function sortTasks(tasks: Task[]) {
  return [...tasks].sort(
    (a, b) => {
      if (a.completed !== b.completed) {
        return a.completed ? 1 : -1;
      }
      return a.title.localeCompare(b.title);
    },
  );
}

runTask(function(a: number, b: number) {
  return a + b;
});

doSomething({
  alpha: 1,
  beta: 2,
});

doSomething([
  "alpha-long-item-one",
  "beta-long-item-two",
  "gamma-long-item-three",
  "delta-long-item-four",
]);

const p = new Promise((resolve, reject) => {
  resolve(42);
});
`
		expected := `function sortTasks(tasks: Task[]) {
  return [...tasks].sort((a, b) => {
    if (a.completed !== b.completed) {
      return a.completed ? 1 : -1;
    }
    return a.title.localeCompare(b.title);
  });
}

runTask(function(a: number, b: number) {
  return a + b;
});

doSomething({
  alpha: 1,
  beta: 2,
});

doSomething([
  "alpha-long-item-one",
  "beta-long-item-two",
  "gamma-long-item-three",
  "delta-long-item-four",
]);

const p = new Promise((resolve, reject) => {
  resolve(42);
});
`
		out := _assert_invariants(t, src, desc, ir.DEFAULT_FORMAT_OPTIONS, "single_arg_hug")
		defer delete(out, alloc)
		testing.expect_value(t, out, expected)
		_assert_matrix(t, src, desc, "single_arg_hug_matrix")
	}

	// Case B: 2+ arg trailing callback hug (addEventListener, it, router.post)
	// + fallbacks when comments exist or preceding args are complex/long.
	{
		src := `el.addEventListener("click", (e) => {
  e.preventDefault();
  handleClick(e);
});

it("parses input", () => {
  expect(parse("1")).toBe(1);
});

router.post("/api/tasks", authGuard, (req, res) => {
  res.json({ ok: true });
});

// Fallback: comment attached to single arg -> do NOT hug.
fn(
  // keep separate
  {
    alpha: 1,
    beta: 2,
  },
);

// Fallback: comment between args -> do NOT hug.
el.addEventListener("click", /* handler */ (e) => {
  handleClick(e);
});

// Fallback: non-simple preceding arg (object literal) -> do NOT hug.
register({ event: "click", once: true }, (e) => {
  handleClick(e);
});

// Fallback: preceding arg exceeds prefix width budget -> do NOT hug.
it("handles an extraordinarily long test description that definitely exceeds the inline prefix budget", () => {
  expect(true).toBe(true);
});
`
		expected := `el.addEventListener("click", (e) => {
  e.preventDefault();
  handleClick(e);
});

it("parses input", () => {
  expect(parse("1")).toBe(1);
});

router.post("/api/tasks", authGuard, (req, res) => {
  res.json({ ok: true });
});

// Fallback: comment attached to single arg -> do NOT hug.
fn(
  // keep separate
  {
    alpha: 1,
    beta: 2,
  },
);

// Fallback: comment between args -> do NOT hug.
el.addEventListener(
  "click",
  /* handler */ (e) => {
    handleClick(e);
  },
);

// Fallback: non-simple preceding arg (object literal) -> do NOT hug.
register(
  { event: "click", once: true },
  (e) => {
    handleClick(e);
  },
);

// Fallback: preceding arg exceeds prefix width budget -> do NOT hug.
it(
  "handles an extraordinarily long test description that definitely exceeds the inline prefix budget",
  () => {
    expect(true).toBe(true);
  },
);
`
		out := _assert_invariants(t, src, desc, ir.DEFAULT_FORMAT_OPTIONS, "trailing_callback_hug")
		defer delete(out, alloc)
		testing.expect_value(t, out, expected)
		_assert_matrix(t, src, desc, "trailing_callback_hug_matrix")
	}

	// Single-arg expression-body arrow exceeding line_width (tasks.ts toggle pattern).
	{
		src := `class TaskStore {
  toggle(id: string) {
    this.tasks = this.tasks.map((task) => task.id === id ? { ...task, completed: !task.completed } : task);
  }
}
`
		expected := `class TaskStore {
  toggle(id: string) {
    this.tasks = this.tasks.map(
      (task) => task.id === id ? { ...task, completed: !task.completed } : task,
    );
  }
}
`
		out := _assert_invariants(t, src, desc, ir.DEFAULT_FORMAT_OPTIONS, "expr_arrow_single_arg")
		defer delete(out, alloc)
		testing.expect_value(t, out, expected)
		_assert_matrix(t, src, desc, "expr_arrow_single_arg_matrix")
	}
}
