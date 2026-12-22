package complexity

import "base:runtime"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"

@(private = "file")
_parse_program :: proc(
	t: ^testing.T,
	a: ^arena.Arena,
	src: string,
	path: string = "test.tsx",
) -> ^ast.Program {
	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, arena.allocator(a))
	testing.expect_value(t, bag_err, runtime.Allocator_Error.None)

	desc, _ := source.descriptor_from_path(path)
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, path, src, desc)
	testing.expect(t, sf_err == nil)
	res := parser.parse(a, &sf, &bag)
	testing.expect(t, res.program != nil)
	return res.program
}

@(private = "file")
_first_function :: proc(t: ^testing.T, prog: ^ast.Program) -> ^ast.Function_Node {
	for s in prog.body {
		if fn, ok := s.(^ast.Function_Node); ok && fn != nil {
			return fn
		}
		if ex, ok := s.(^ast.Export_Declaration); ok && ex != nil {
			if fn, ok2 := ex.declaration.(^ast.Function_Node); ok2 && fn != nil {
				return fn
			}
		}
	}
	testing.expect(t, false, "expected a Function_Node in program body")
	return nil
}

@(private = "file")
_first_arrow :: proc(t: ^testing.T, prog: ^ast.Program) -> (^ast.Arrow_Function_Expr, string) {
	for s in prog.body {
		if vd, ok := s.(^ast.Variable_Declaration); ok && vd != nil {
			for &d in vd.declarations {
				u := unwrap_expr(d.init)
				if arr, ok2 := u.(^ast.Arrow_Function_Expr); ok2 && arr != nil {
					name := ""
					if bi, is_bi := d.binding.(^ast.Binding_Ident); is_bi && bi != nil {
						name = bi.name
					}
					return arr, name
				}
			}
		}
	}
	testing.expect(t, false, "expected an Arrow_Function_Expr in variable declaration")
	return nil, ""
}

@(test)
test_zero_alloc_and_empty_function :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prog := _parse_program(t, &a, "function empty(a: number, b?: string, ...rest: boolean[]) { return a; }")
	fn := _first_function(t, prog)

	saved := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = saved

	m := compute_function_metrics(fn)
	testing.expect_value(t, m.cognitive, u32(0))
	testing.expect_value(t, m.cyclomatic, u32(1))
	testing.expect_value(t, m.max_nesting, u32(0))
	testing.expect_value(t, m.param_count, u32(3))
}

@(test)
test_overload_declare_and_this_param :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prog := _parse_program(t, &a, `
		declare function amb(this: Window, a: number, b: string): void;
		function impl(this: Window, a: number, b: string) { return a; }
	`)
	testing.expect(t, len(prog.body) == 2)

	amb := prog.body[0].(^ast.Function_Node)
	m_amb := compute_function_metrics(amb)
	testing.expect_value(t, m_amb.cognitive, u32(0))
	testing.expect_value(t, m_amb.cyclomatic, u32(0))
	testing.expect_value(t, m_amb.max_nesting, u32(0))
	testing.expect_value(t, m_amb.param_count, u32(2))

	impl := prog.body[1].(^ast.Function_Node)
	m_impl := compute_function_metrics(impl)
	testing.expect_value(t, m_impl.cognitive, u32(0))
	testing.expect_value(t, m_impl.cyclomatic, u32(1))
	testing.expect_value(t, m_impl.param_count, u32(2))
}

@(test)
test_if_else_if_else_flat_nesting :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prog := _parse_program(t, &a, `
		function classify(x: number) {
			if (x < 0) {
				return -1;
			} else if (x === 0) {
				return 0;
			} else if (x < 10) {
				return 1;
			} else {
				return 2;
			}
		}
	`)
	m := compute_function_metrics(_first_function(t, prog))
	// if (+1) + else if (+1) + else if (+1) + else (+1) = 4
	testing.expect_value(t, m.cognitive, u32(4))
	// base 1 + 3 if/else-if = 4 (plain else adds 0)
	testing.expect_value(t, m.cyclomatic, u32(4))
	// All branches stay at depth 1!
	testing.expect_value(t, m.max_nesting, u32(1))
}

@(test)
test_nested_if_and_else_if_inside_if :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prog := _parse_program(t, &a, `
		function nested(a: boolean, b: boolean, c: boolean) {
			if (a) {
				if (b) {
					return 1;
				} else if (c) {
					return 2;
				} else {
					return 3;
				}
			}
			return 0;
		}
	`)
	m := compute_function_metrics(_first_function(t, prog))
	// outer if (+1+0=1), inner if (+1+1=2), inner else if (+1, no nesting), inner else (+1, no nesting) = 5
	testing.expect_value(t, m.cognitive, u32(5))
	testing.expect_value(t, m.cyclomatic, u32(4))
	testing.expect_value(t, m.max_nesting, u32(2))
}

@(test)
test_logical_operator_sequences_in_order :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	// a || b && c || d = +3 (in-order!)
	prog1 := _parse_program(t, &a, "function f(a, b, c, d) { return a || b && c || d; }")
	m1 := compute_function_metrics(_first_function(t, prog1))
	testing.expect_value(t, m1.cognitive, u32(3))
	testing.expect_value(t, m1.cyclomatic, u32(4))

	// a && b && c = +1; parens unwrapped
	arena.reset(&a)
	prog2 := _parse_program(t, &a, "function f(a, b, c) { return a && (b && c); }")
	m2 := compute_function_metrics(_first_function(t, prog2))
	testing.expect_value(t, m2.cognitive, u32(1))
	testing.expect_value(t, m2.cyclomatic, u32(3))

	// Unary `!` resets inner chain: a && !(b && c) = +2
	arena.reset(&a)
	prog3 := _parse_program(t, &a, "function f(a, b, c) { return a && !(b && c); }")
	m3 := compute_function_metrics(_first_function(t, prog3))
	testing.expect_value(t, m3.cognitive, u32(2))
	testing.expect_value(t, m3.cyclomatic, u32(3))

	// Logical assignments: &&=, ||=, ??=
	arena.reset(&a)
	prog4 := _parse_program(t, &a, "function f(a, b, c) { a &&= 1; b ||= 2; c ??= 3; return a; }")
	m4 := compute_function_metrics(_first_function(t, prog4))
	testing.expect_value(t, m4.cognitive, u32(3))
	testing.expect_value(t, m4.cyclomatic, u32(4))
}

@(test)
test_switch_flat_vs_nested :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prog1 := _parse_program(t, &a, `
		function flatSwitch(x: number) {
			switch (x) {
				case 1: { return "a"; }
				case 2: return "b";
				case 3: return "c";
				default: return "d";
			}
		}
	`)
	m1 := compute_function_metrics(_first_function(t, prog1))
	// Whole switch = +1; flat cases = +0; default = 0 cyclomatic; 3 cases -> cyc = 1 + 3 = 4
	testing.expect_value(t, m1.cognitive, u32(1))
	testing.expect_value(t, m1.cyclomatic, u32(4))
	testing.expect_value(t, m1.max_nesting, u32(1))

	arena.reset(&a)
	prog2 := _parse_program(t, &a, `
		function nestedSwitch(x: number, y: boolean) {
			switch (x) {
				case 1:
					if (y) { return 1; }
					break;
			}
		}
	`)
	m2 := compute_function_metrics(_first_function(t, prog2))
	// switch (+1+0=1) + if inside case (+1+1=2) = 3
	testing.expect_value(t, m2.cognitive, u32(3))
	testing.expect_value(t, m2.cyclomatic, u32(3))
	testing.expect_value(t, m2.max_nesting, u32(2))
}

@(test)
test_loops_labeled_jumps_and_try_catch_finally :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prog1 := _parse_program(t, &a, `
		function loops(xs: number[], obj: Record<string, number>) {
			outer: for (let i = 0; i < xs.length; i++) {
				for (const x of xs) {
					if (x === 0) break outer;
					if (x < 0) continue outer;
				}
			}
			for (const k in obj) {}
			while (xs.length > 0) { xs.pop(); }
			do { break; } while (false);
		}
	`)
	m1 := compute_function_metrics(_first_function(t, prog1))
	// outer for (+1+0=1, n=1)
	//   for-of (+1+1=2, n=2)
	//     if (+1+2=3, n=3) + break outer (+1)
	//     if (+1+2=3, n=3) + continue outer (+1)
	// for-in (+1+0=1, n=1)
	// while (+1+0=1, n=1)
	// do-while (+1+0=1, n=1), unlabeled break (+0)
	// Total cog = 1 + 2 + 3 + 1 + 3 + 1 + 1 + 1 + 1 = 14
	testing.expect_value(t, m1.cognitive, u32(14))
	// base 1 + 5 loops + 2 ifs = 8
	testing.expect_value(t, m1.cyclomatic, u32(8))
	testing.expect_value(t, m1.max_nesting, u32(3))

	arena.reset(&a)
	prog2 := _parse_program(t, &a, `
		function tryCatchFinally(a: boolean, b: boolean, c: boolean) {
			try {
				if (a) { return 1; }
			} catch (err) {
				if (b) { return 2; }
			} finally {
				if (c) { console.log(c); }
			}
		}
	`)
	m2 := compute_function_metrics(_first_function(t, prog2))
	// try (+0, nest 0) -> if(a) (+1+0=1, max_nest 1)
	// catch (+1+0=1, nest 1) -> if(b) (+1+1=2, max_nest 2)
	// finally (+0, nest 0) -> if(c) (+1+0=1, max_nest 1)
	// Total cog = 1 + 1 + 2 + 1 = 5
	testing.expect_value(t, m2.cognitive, u32(5))
	// base 1 + 3 ifs + 1 catch = 5
	testing.expect_value(t, m2.cyclomatic, u32(5))
	testing.expect_value(t, m2.max_nesting, u32(2))
}

@(test)
test_ternary_cognitive_vs_max_nesting :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prog := _parse_program(t, &a, `
		function tern(a: boolean, b: boolean) {
			return a ? (b ? 1 : 2) : 3;
		}
	`)
	m := compute_function_metrics(_first_function(t, prog))
	// outer ternary (+1+0=1), inner ternary (+1+1=2) = 3; max_nesting stays 0!
	testing.expect_value(t, m.cognitive, u32(3))
	testing.expect_value(t, m.cyclomatic, u32(3))
	testing.expect_value(t, m.max_nesting, u32(0))
}

@(test)
test_direct_recursion_forms :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	// Named function recursion + optional call
	prog1 := _parse_program(t, &a, `
		function fact(n: number): number {
			if (n <= 1) return 1;
			return n * fact(n - 1) + (fact?.(0) ?? 0);
		}
	`)
	m1 := compute_function_metrics(_first_function(t, prog1))
	// if (+1) + fact() (+1) + fact?.() (+1) + ?? (+1) = 4
	testing.expect_value(t, m1.cognitive, u32(4))

	// Class methods: this.m(), this.#m(), this.m?.()
	arena.reset(&a)
	prog2 := _parse_program(t, &a, `
		class Tree {
			walk(n: number): number {
				if (n <= 0) return 0;
				return this.walk(n - 1) + (this.walk?.(0) ?? 0);
			}
			#priv(n: number): number {
				if (n <= 0) return 0;
				return this.#priv(n - 1);
			}
		}
	`)
	cls := prog2.body[0].(^ast.Class_Node)
	m_walk_node := cls.body.body[0].(^ast.Method_Definition)
	m_priv_node := cls.body.body[1].(^ast.Method_Definition)

	m_walk := compute_function_metrics(m_walk_node.value, "walk", true)
	// if (+1) + this.walk (+1) + this.walk?. (+1) + ?? (+1) = 4
	testing.expect_value(t, m_walk.cognitive, u32(4))

	m_priv := compute_function_metrics(m_priv_node.value, "#priv", true)
	// if (+1) + this.#priv (+1) = 2
	testing.expect_value(t, m_priv.cognitive, u32(2))
}

@(test)
test_inline_callbacks_vs_separate_callable_units :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	// React component with separate handlers + inline JSX callback
	prog_react := _parse_program(t, &a, `
		function MyForm(props: { items: number[] }) {
			const onSubmit = () => {
				if (props.items.length > 0) {
					if (props.items[0] > 0) { return true; }
				}
				return false;
			};
			function onReset() {
				if (props.items.length === 0) return;
			}
			return <button onClick={() => { if (props.items.length) onSubmit(); }} />;
		}
	`)
	m_react := compute_function_metrics(_first_function(t, prog_react))
	// onSubmit (var decl callable) -> STOP
	// onReset (nested function decl) -> STOP
	// onClick inline block arrow -> nesting 0->1 (+0 cog, max_nesting=1), inner if (+1+1=2, max_nesting=2)
	// cyclomatic of MyForm stays 1 (no descent into inline callbacks for cyclomatic)
	testing.expect_value(t, m_react.cognitive, u32(2))
	testing.expect_value(t, m_react.cyclomatic, u32(1))
	testing.expect_value(t, m_react.max_nesting, u32(2))

	// Factory returning object methods / callable properties + nested class + assignment RHS
	arena.reset(&a)
	prog_factory := _parse_program(t, &a, `
		function createService(exports: any) {
			exports.run = () => {
				if (true) { if (true) { return 1; } }
			};
			class Helper {
				exec() {
					if (true) { if (true) { return 2; } }
				}
			}
			return {
				get() { if (true) return 1; },
				post: () => { if (true) return 2; },
			};
		}
	`)
	m_factory := compute_function_metrics(_first_function(t, prog_factory))
	testing.expect_value(t, m_factory.cognitive, u32(0))
	testing.expect_value(t, m_factory.cyclomatic, u32(1))
	testing.expect_value(t, m_factory.max_nesting, u32(0))

	// Expression-bodied inline arrow does NOT bump max_nesting by itself
	arena.reset(&a)
	prog_expr_arrow := _parse_program(t, &a, `
		function filterIds(a: boolean, groups: { items: { id: number }[] }[]) {
			if (a) {
				for (const g of groups) {
					if (g.items.length > 0) {
						return g.items.map(x => x.id);
					}
				}
			}
			return [];
		}
	`)
	m_expr := compute_function_metrics(_first_function(t, prog_expr_arrow))
	// if (+1+0=1, n=1), for (+1+1=2, n=2), if (+1+2=3, n=3), x => x.id (expr-bodied -> max_nesting stays 3!)
	testing.expect_value(t, m_expr.cognitive, u32(6))
	testing.expect_value(t, m_expr.max_nesting, u32(3))
}

@(test)
test_arrow_static_block_params_and_top_level :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	// Arrow with parameter default initializer containing logical op
	prog_arr := _parse_program(t, &a, `
		const f = (x: number = a || b, y: number = 0) => x > 0 ? x : y;
	`)
	arr, name := _first_arrow(t, prog_arr)
	m_arr := compute_arrow_metrics(arr, name)
	// param default `a || b` (+1) + ternary (+1) = 2
	testing.expect_value(t, m_arr.cognitive, u32(2))
	testing.expect_value(t, m_arr.cyclomatic, u32(3))
	testing.expect_value(t, m_arr.param_count, u32(2))

	// Static block
	arena.reset(&a)
	prog_sb := _parse_program(t, &a, `
		class C {
			static {
				if (true) {
					if (false) {}
				}
			}
		}
	`)
	cls := prog_sb.body[0].(^ast.Class_Node)
	sb := cls.body.body[0].(^ast.Static_Block)
	m_sb := compute_static_block_metrics(sb)
	testing.expect_value(t, m_sb.cognitive, u32(3))
	testing.expect_value(t, m_sb.cyclomatic, u32(3))
	testing.expect_value(t, m_sb.max_nesting, u32(2))

	// Top-level program metrics stop at ALL callables (including inline callbacks!)
	arena.reset(&a)
	prog_top := _parse_program(t, &a, `
		if (globalThis) { console.log(1); }
		function helper() { if (true) { if (true) {} } }
		[1, 2].map(x => { if (x > 0) { if (x > 1) return x; } return 0; });
	`)
	m_top := compute_program_top_level_metrics(prog_top)
	testing.expect_value(t, m_top.cognitive, u32(1))
	testing.expect_value(t, m_top.cyclomatic, u32(2))
	testing.expect_value(t, m_top.max_nesting, u32(1))
}

@(test)
test_deep_nesting_stack_safety :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	// 1. Parsed 80-deep nested if chain.
	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "function deep(x: boolean) {\n")
	for _ in 0 ..< 80 {
		strings.write_string(&sb, "if (x) {\n")
	}
	strings.write_string(&sb, "return 1;\n")
	for _ in 0 ..< 80 {
		strings.write_string(&sb, "}\n")
	}
	strings.write_string(&sb, "}\n")

	prog := _parse_program(t, &a, strings.to_string(sb))
	m := compute_function_metrics(_first_function(t, prog))
	testing.expect_value(t, m.max_nesting, u32(80))
	testing.expect_value(t, m.cyclomatic, u32(81))

	// 2. Synthetic 400-deep nested If_Stmt chain directly exercises MAX_WALK_DEPTH guard.
	nodes := make([]ast.If_Stmt, 400, context.allocator)
	defer delete(nodes, context.allocator)
	for i := 398; i >= 0; i -= 1 {
		nodes[i].consequent = &nodes[i + 1]
	}
	stmts := [1]ast.Stmt{&nodes[0]}
	body := ast.Function_Body{statements = stmts[:]}
	fn := ast.Function_Node{body = &body}

	m_deep := compute_function_metrics(&fn)
	testing.expect(t, m_deep.cognitive > 0)
	testing.expect_value(t, m_deep.max_nesting, u32(MAX_WALK_DEPTH))
}

@(test)
test_recursion_method_and_private_method_fp_fn :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	// 1. Method calling bare free function with same name must NOT count as recursion.
	prog1 := _parse_program(t, &a, `
		class DateWrap {
			format() { return format(this.d); }
		}
	`)
	cls1 := prog1.body[0].(^ast.Class_Node)
	m1 := cls1.body.body[0].(^ast.Method_Definition)
	met1 := compute_function_metrics(m1.value, "format", true)
	testing.expect_value(t, met1.cognitive, u32(0))
	testing.expect_value(t, met1.cyclomatic, u32(1))

	// 2. Public method calling private `#load()` must NOT count as recursion.
	arena.reset(&a)
	prog2 := _parse_program(t, &a, `
		class Repo {
			load() { return this.#load(); }
		}
	`)
	cls2 := prog2.body[0].(^ast.Class_Node)
	m2 := cls2.body.body[0].(^ast.Method_Definition)
	met2 := compute_function_metrics(m2.value, "load", true)
	testing.expect_value(t, met2.cognitive, u32(0))

	// 3. Private `#run()` calling `this.run()`, bare `run()`, and `this.#run()`: ONLY `this.#run()` counts (+1).
	arena.reset(&a)
	prog3 := _parse_program(t, &a, `
		class C {
			#run() { this.run(); run(); this.#run(); }
		}
	`)
	cls3 := prog3.body[0].(^ast.Class_Node)
	m3 := cls3.body.body[0].(^ast.Method_Definition)
	met3 := compute_function_metrics(m3.value, "#run", true)
	testing.expect_value(t, met3.cognitive, u32(1))

	// 4. Class field arrow method calling `this.walk(...)` requires `is_method = true`.
	arena.reset(&a)
	prog4 := _parse_program(t, &a, `
		class Tree {
			walk = (n: number) => n > 0 ? this.walk(n - 1) : 0;
			#privWalk = (n: number) => n > 0 ? this.#privWalk(n - 1) : 0;
		}
	`)
	cls4 := prog4.body[0].(^ast.Class_Node)
	p4a := cls4.body.body[0].(^ast.Property_Definition)
	arr4a := p4a.value.(^ast.Arrow_Function_Expr)
	met4a_method := compute_arrow_metrics(arr4a, "walk", true)
	met4a_non_method := compute_arrow_metrics(arr4a, "walk", false)
	testing.expect_value(t, met4a_method.cognitive, u32(2))     // +1 ternary + 1 this.walk
	testing.expect_value(t, met4a_non_method.cognitive, u32(1)) // +1 ternary only

	p4b := cls4.body.body[1].(^ast.Property_Definition)
	arr4b := p4b.value.(^ast.Arrow_Function_Expr)
	met4b := compute_arrow_metrics(arr4b, "#privWalk", true)
	testing.expect_value(t, met4b.cognitive, u32(2)) // +1 ternary + 1 this.#privWalk
}

@(test)
test_logical_chain_preserves_op_across_ts_assertions :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	// `as`, `!`, `satisfies`, and `<T>` assertions inside logical chains preserve `last_op`.
	prog := _parse_program(t, &a, `
		function f1(a: any, b: any, c: any) { return a && (b && c) as boolean; }
		function f2(a: any, b: any, c: any) { return a && (b && c)!; }
		function f3(a: any, b: any, c: any) { return a && (b && c) satisfies boolean; }
		function f4(a: any, b: any, c: any) { return (<boolean>(a && b)) && c; }
		function f5(a: any, b: any, c: any) { return a && (b || c) as boolean; }
	`, "test.ts")

	testing.expect_value(t, compute_function_metrics(prog.body[0].(^ast.Function_Node)).cognitive, u32(1))
	testing.expect_value(t, compute_function_metrics(prog.body[1].(^ast.Function_Node)).cognitive, u32(1))
	testing.expect_value(t, compute_function_metrics(prog.body[2].(^ast.Function_Node)).cognitive, u32(1))
	testing.expect_value(t, compute_function_metrics(prog.body[3].(^ast.Function_Node)).cognitive, u32(1))
	testing.expect_value(t, compute_function_metrics(prog.body[4].(^ast.Function_Node)).cognitive, u32(2))
}
