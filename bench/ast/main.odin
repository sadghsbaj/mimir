package main

import "core:fmt"
import "core:mem"
import "core:time"
import "mimir:arena"
import "mimir:ast"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"

Ast_Builder :: struct {
	ar:            ^arena.Arena,
	next_id:       u32,
	cursor:        u32,
	present_kinds: ast.Ast_Kind_Set,
	leaf_offsets:  [dynamic]u32,
}

builder_alloc :: proc(b: ^Ast_Builder, $T: typeid, kind: ast.Ast_Kind) -> ^T {
	p, err := arena.alloc(b.ar, T)
	assert(err == nil)
	p.id = syntax.Node_Id(b.next_id)
	b.next_id += 1
	b.present_kinds += {kind}
	return p
}

builder_ident_ref :: proc(b: ^Ast_Builder, name: string, record_leaf := false) -> ^ast.Ident_Ref {
	start := b.cursor
	end := start + u32(len(name))
	b.cursor = end + 1
	n := builder_alloc(b, ast.Ident_Ref, .Ident_Ref)
	n.span = sp.from_bounds(start, end)
	n.reference_id = syntax.REFERENCE_ID_NONE
	n.name = name
	if record_leaf {
		append(&b.leaf_offsets, start + u32(len(name)) / 2)
	}
	return n
}

builder_ident_name :: proc(b: ^Ast_Builder, name: string, record_leaf := false) -> ^ast.Ident_Name {
	start := b.cursor
	end := start + u32(len(name))
	b.cursor = end + 1
	n := builder_alloc(b, ast.Ident_Name, .Ident_Name)
	n.span = sp.from_bounds(start, end)
	n.name = name
	if record_leaf {
		append(&b.leaf_offsets, start + u32(len(name)) / 2)
	}
	return n
}

builder_binding_ident :: proc(
	b: ^Ast_Builder,
	name: string,
	record_leaf := false,
) -> ^ast.Binding_Ident {
	start := b.cursor
	end := start + u32(len(name))
	b.cursor = end + 1
	n := builder_alloc(b, ast.Binding_Ident, .Binding_Ident)
	n.span = sp.from_bounds(start, end)
	n.symbol_id = syntax.SYMBOL_ID_NONE
	n.name = name
	if record_leaf {
		append(&b.leaf_offsets, start + u32(len(name)) / 2)
	}
	return n
}

builder_num_lit :: proc(
	b: ^Ast_Builder,
	val: f64,
	raw: string,
	record_leaf := false,
) -> ^ast.Numeric_Literal {
	start := b.cursor
	end := start + u32(len(raw))
	b.cursor = end + 1
	n := builder_alloc(b, ast.Numeric_Literal, .Numeric_Literal)
	n.span = sp.from_bounds(start, end)
	n.base = .Decimal
	n.value = val
	n.raw = raw
	if record_leaf {
		append(&b.leaf_offsets, start)
	}
	return n
}

// Build one realistic 57-node function containing variable declarations, a for-loop,
// if-branch, member/computed-member/call/binary/update expressions, and a nested helper function.
build_realistic_function :: proc(b: ^Ast_Builder, fn_idx: int) -> ^ast.Function_Node {
	fn_start := b.cursor
	b.cursor += 9 // "function "

	fn := builder_alloc(b, ast.Function_Node, .Function_Node)
	fn.scope_id = syntax.SCOPE_ID_NONE
	fn.kind = .Declaration
	fn.name = builder_binding_ident(b, "processBatch", record_leaf = (fn_idx % 2 == 0))

	// Parameters: (items, threshold)
	params_start := b.cursor
	params := builder_alloc(b, ast.Formal_Parameters, .Formal_Parameters)
	params.kind = .Formal
	param_items, err_p := arena.alloc_slice(b.ar, ^ast.Formal_Parameter, 2)
	assert(err_p == nil)

	p0_start := b.cursor
	p0_bi := builder_binding_ident(b, "items")
	p0 := builder_alloc(b, ast.Formal_Parameter, .Formal_Parameter)
	p0.pattern = p0_bi
	p0.span = sp.from_bounds(p0_start, b.cursor)
	param_items[0] = p0

	p1_start := b.cursor
	p1_bi := builder_binding_ident(b, "threshold")
	p1 := builder_alloc(b, ast.Formal_Parameter, .Formal_Parameter)
	p1.pattern = p1_bi
	p1.span = sp.from_bounds(p1_start, b.cursor)
	param_items[1] = p1

	params.items = param_items
	params.span = sp.from_bounds(params_start, b.cursor)
	fn.params = params

	// Function body: 3 statements (var decl, for loop, return)
	body_start := b.cursor
	body := builder_alloc(b, ast.Function_Body, .Function_Body)
	body_stmts, err_bs := arena.alloc_slice(b.ar, ast.Stmt, 3)
	assert(err_bs == nil)

	// Stmt 0: const acc = threshold + 1;
	vdecl_start := b.cursor
	b.cursor += 6
	vdecl := builder_alloc(b, ast.Variable_Declaration, .Variable_Declaration)
	vdecl.kind = .Const
	vdecl_list, err_vd := arena.alloc_slice(b.ar, ^ast.Variable_Declarator, 1)
	assert(err_vd == nil)

	d0_start := b.cursor
	d0_bind := builder_binding_ident(b, "acc")
	d0_bin_start := b.cursor
	d0_lhs := builder_ident_ref(b, "threshold")
	d0_rhs := builder_num_lit(b, 1, "1")
	d0_bin := builder_alloc(b, ast.Binary_Expr, .Binary_Expr)
	d0_bin.op = .Addition
	d0_bin.left = d0_lhs
	d0_bin.right = d0_rhs
	d0_bin.span = sp.from_bounds(d0_bin_start, b.cursor)

	d0 := builder_alloc(b, ast.Variable_Declarator, .Variable_Declarator)
	d0.kind = .Const
	d0.binding = d0_bind
	d0.init = d0_bin
	d0.span = sp.from_bounds(d0_start, b.cursor)
	vdecl_list[0] = d0
	vdecl.declarations = vdecl_list
	vdecl.span = sp.from_bounds(vdecl_start, b.cursor)
	body_stmts[0] = vdecl

	// Stmt 1: for (let i = 0; i < items.length; i++) { ... }
	for_start := b.cursor
	b.cursor += 5
	for_stmt := builder_alloc(b, ast.For_Stmt, .For_Stmt)
	for_stmt.scope_id = syntax.SCOPE_ID_NONE

	// for init: let i = 0
	init_start := b.cursor
	init_decl := builder_alloc(b, ast.Variable_Declaration, .Variable_Declaration)
	init_decl.kind = .Let
	init_list, err_il := arena.alloc_slice(b.ar, ^ast.Variable_Declarator, 1)
	assert(err_il == nil)
	id_start := b.cursor
	id_bind := builder_binding_ident(b, "i")
	id_num := builder_num_lit(b, 0, "0")
	id_tor := builder_alloc(b, ast.Variable_Declarator, .Variable_Declarator)
	id_tor.kind = .Let
	id_tor.binding = id_bind
	id_tor.init = id_num
	id_tor.span = sp.from_bounds(id_start, b.cursor)
	init_list[0] = id_tor
	init_decl.declarations = init_list
	init_decl.span = sp.from_bounds(init_start, b.cursor)
	for_stmt.init = init_decl

	// for test: i < items.length
	test_start := b.cursor
	test_lhs := builder_ident_ref(b, "i")
	mem_start := b.cursor
	mem_obj := builder_ident_ref(b, "items")
	mem_prop := builder_ident_name(b, "length", record_leaf = true)
	mem_expr := builder_alloc(b, ast.Static_Member_Expr, .Static_Member_Expr)
	mem_expr.object = mem_obj
	mem_expr.property = mem_prop
	mem_expr.span = sp.from_bounds(mem_start, b.cursor)
	test_bin := builder_alloc(b, ast.Binary_Expr, .Binary_Expr)
	test_bin.op = .Less_Than
	test_bin.left = test_lhs
	test_bin.right = mem_expr
	test_bin.span = sp.from_bounds(test_start, b.cursor)
	for_stmt.test = test_bin

	// for update: i++
	upd_start := b.cursor
	upd_arg := builder_ident_ref(b, "i")
	upd := builder_alloc(b, ast.Update_Expr, .Update_Expr)
	upd.op = .Increment
	upd.argument = upd_arg
	upd.span = sp.from_bounds(upd_start, b.cursor)
	for_stmt.update = upd

	// for body: { if (items[i] > threshold) { sink.push(acc + 2, helper(i)); function helper(x) { return x * 3; } } }
	for_body_start := b.cursor
	for_body := builder_alloc(b, ast.Block_Stmt, .Block_Stmt)
	for_body.scope_id = syntax.SCOPE_ID_NONE
	for_body_stmts, err_fb := arena.alloc_slice(b.ar, ast.Stmt, 1)
	assert(err_fb == nil)

	if_start := b.cursor
	b.cursor += 3
	if_stmt := builder_alloc(b, ast.If_Stmt, .If_Stmt)

	cmp_start := b.cursor
	cmem_start := b.cursor
	cmem_obj := builder_ident_ref(b, "items")
	cmem_idx := builder_ident_ref(b, "i")
	cmem := builder_alloc(b, ast.Computed_Member_Expr, .Computed_Member_Expr)
	cmem.object = cmem_obj
	cmem.expression = cmem_idx
	cmem.span = sp.from_bounds(cmem_start, b.cursor)
	cmp_rhs := builder_ident_ref(b, "threshold")
	cmp_bin := builder_alloc(b, ast.Binary_Expr, .Binary_Expr)
	cmp_bin.op = .Greater_Than
	cmp_bin.left = cmem
	cmp_bin.right = cmp_rhs
	cmp_bin.span = sp.from_bounds(cmp_start, b.cursor)
	if_stmt.test = cmp_bin

	cons_start := b.cursor
	cons_block := builder_alloc(b, ast.Block_Stmt, .Block_Stmt)
	cons_block.scope_id = syntax.SCOPE_ID_NONE
	cons_stmts, err_cs := arena.alloc_slice(b.ar, ast.Stmt, 2)
	assert(err_cs == nil)

	// Expr_Stmt: sink.push(acc + 2, helper(i))
	es_start := b.cursor
	call_start := b.cursor
	callee_start := b.cursor
	callee_obj := builder_ident_ref(b, "sink")
	callee_prop := builder_ident_name(b, "push", record_leaf = true)
	callee_mem := builder_alloc(b, ast.Static_Member_Expr, .Static_Member_Expr)
	callee_mem.object = callee_obj
	callee_mem.property = callee_prop
	callee_mem.span = sp.from_bounds(callee_start, b.cursor)

	call_args, err_ca := arena.alloc_slice(b.ar, ast.Argument, 2)
	assert(err_ca == nil)

	a0_start := b.cursor
	a0_lhs := builder_ident_ref(b, "acc")
	a0_rhs := builder_num_lit(b, 2, "2", record_leaf = true)
	a0_bin := builder_alloc(b, ast.Binary_Expr, .Binary_Expr)
	a0_bin.op = .Addition
	a0_bin.left = a0_lhs
	a0_bin.right = a0_rhs
	a0_bin.span = sp.from_bounds(a0_start, b.cursor)
	call_args[0] = ast.Expr(a0_bin)

	a1_start := b.cursor
	a1_callee := builder_ident_ref(b, "helper")
	a1_args, err_a1 := arena.alloc_slice(b.ar, ast.Argument, 1)
	assert(err_a1 == nil)
	a1_args[0] = ast.Expr(builder_ident_ref(b, "i", record_leaf = true))
	a1_call := builder_alloc(b, ast.Call_Expr, .Call_Expr)
	a1_call.callee = a1_callee
	a1_call.arguments = a1_args
	a1_call.span = sp.from_bounds(a1_start, b.cursor)
	call_args[1] = ast.Expr(a1_call)

	outer_call := builder_alloc(b, ast.Call_Expr, .Call_Expr)
	outer_call.callee = callee_mem
	outer_call.arguments = call_args
	outer_call.span = sp.from_bounds(call_start, b.cursor)

	expr_stmt := builder_alloc(b, ast.Expr_Stmt, .Expr_Stmt)
	expr_stmt.expression = outer_call
	expr_stmt.span = sp.from_bounds(es_start, b.cursor)
	cons_stmts[0] = expr_stmt

	// Nested helper function: function helper(x) { return x * 3; }
	in_fn_start := b.cursor
	b.cursor += 9
	in_fn := builder_alloc(b, ast.Function_Node, .Function_Node)
	in_fn.scope_id = syntax.SCOPE_ID_NONE
	in_fn.kind = .Declaration
	in_fn.name = builder_binding_ident(b, "helper")

	in_params_start := b.cursor
	in_params := builder_alloc(b, ast.Formal_Parameters, .Formal_Parameters)
	in_params.kind = .Formal
	in_param_items, err_ip := arena.alloc_slice(b.ar, ^ast.Formal_Parameter, 1)
	assert(err_ip == nil)
	ip0_start := b.cursor
	ip0_bi := builder_binding_ident(b, "x")
	ip0 := builder_alloc(b, ast.Formal_Parameter, .Formal_Parameter)
	ip0.pattern = ip0_bi
	ip0.span = sp.from_bounds(ip0_start, b.cursor)
	in_param_items[0] = ip0
	in_params.items = in_param_items
	in_params.span = sp.from_bounds(in_params_start, b.cursor)
	in_fn.params = in_params

	in_body_start := b.cursor
	in_body := builder_alloc(b, ast.Function_Body, .Function_Body)
	in_stmts, err_is := arena.alloc_slice(b.ar, ast.Stmt, 1)
	assert(err_is == nil)
	in_ret_start := b.cursor
	b.cursor += 7
	in_mul_start := b.cursor
	in_mul_l := builder_ident_ref(b, "x")
	in_mul_r := builder_num_lit(b, 3, "3", record_leaf = true)
	in_mul := builder_alloc(b, ast.Binary_Expr, .Binary_Expr)
	in_mul.op = .Multiplication
	in_mul.left = in_mul_l
	in_mul.right = in_mul_r
	in_mul.span = sp.from_bounds(in_mul_start, b.cursor)
	in_ret := builder_alloc(b, ast.Return_Stmt, .Return_Stmt)
	in_ret.argument = in_mul
	in_ret.span = sp.from_bounds(in_ret_start, b.cursor)
	in_stmts[0] = in_ret
	in_body.statements = in_stmts
	in_body.span = sp.from_bounds(in_body_start, b.cursor)
	in_fn.body = in_body
	in_fn.span = sp.from_bounds(in_fn_start, b.cursor)
	cons_stmts[1] = in_fn

	cons_block.body = cons_stmts
	cons_block.span = sp.from_bounds(cons_start, b.cursor)
	if_stmt.consequent = cons_block
	if_stmt.span = sp.from_bounds(if_start, b.cursor)
	for_body_stmts[0] = if_stmt

	for_body.body = for_body_stmts
	for_body.span = sp.from_bounds(for_body_start, b.cursor)
	for_stmt.body = for_body
	for_stmt.span = sp.from_bounds(for_start, b.cursor)
	body_stmts[1] = for_stmt

	// Stmt 2: return acc;
	ret_start := b.cursor
	b.cursor += 7
	ret_arg := builder_ident_ref(b, "acc", record_leaf = (fn_idx % 2 == 1))
	ret_stmt := builder_alloc(b, ast.Return_Stmt, .Return_Stmt)
	ret_stmt.argument = ret_arg
	ret_stmt.span = sp.from_bounds(ret_start, b.cursor)
	body_stmts[2] = ret_stmt

	body.statements = body_stmts
	body.span = sp.from_bounds(body_start, b.cursor)
	fn.body = body
	fn.span = sp.from_bounds(fn_start, b.cursor)
	b.cursor += 1
	return fn
}

build_10k_program :: proc(
	ar: ^arena.Arena,
	offset_alloc: mem.Allocator,
) -> (
	prog: ^ast.Program,
	leaf_offsets: [dynamic]u32,
	arena_bytes: uint,
) {
	FUNC_COUNT :: 176 // 1 + 176 * 57 = 10,033 AST nodes

	b := Ast_Builder{
		ar           = ar,
		leaf_offsets = make([dynamic]u32, 0, FUNC_COUNT * 6, offset_alloc),
	}

	prog = builder_alloc(&b, ast.Program, .Program)
	prog.scope_id = syntax.SCOPE_ID_ROOT
	prog.source_desc = source.descriptor_ts()
	prog.source_id = sp.SOURCE_ID_FIRST

	stmts, err := arena.alloc_slice(ar, ast.Stmt, FUNC_COUNT)
	assert(err == nil)
	for i in 0 ..< FUNC_COUNT {
		stmts[i] = build_realistic_function(&b, i)
	}

	prog.body = stmts
	prog.span = sp.from_bounds(0, b.cursor)
	prog.node_count = b.next_id
	prog.present_kinds = b.present_kinds
	return prog, b.leaf_offsets, arena.total_used(ar)
}

bench_ast_walk :: proc(prog: ^ast.Program, arena_bytes: uint) {
	Walk_State :: struct {
		prog:  ^ast.Program,
		count: u64,
	}
	st := Walk_State{prog = prog}

	opts := time.Benchmark_Options{
		rounds    = 500,
		bytes     = int(arena_bytes),
		user_data = &st,
		bench     = proc(o: ^time.Benchmark_Options, alloc: mem.Allocator) -> time.Benchmark_Error {
			s := (^Walk_State)(o.user_data)
			ctx: ast.Walk_Ctx
			ast.walk_ctx_init(&ctx, alloc, s)
			defer ast.walk_ctx_destroy(&ctx)

			v := ast.Visitor{
				enter_node = proc(c: ^ast.Walk_Ctx, _: ast.Ast_Node) -> ast.Walk_Control {
					ws := (^Walk_State)(c.user_data)
					ws.count += 1
					return .Continue
				},
			}

			s.count = 0
			for _ in 0 ..< o.rounds {
				ast.walk_program(s.prog, &v, &ctx)
			}
			o.processed = o.rounds * o.bytes
			return nil
		},
	}
	assert(time.benchmark(&opts) == nil)
	assert(st.count == u64(opts.rounds) * u64(prog.node_count))

	secs := time.duration_seconds(opts.duration)
	nodes_per_sec := f64(st.count) / secs
	ns_per_node := f64(time.duration_nanoseconds(opts.duration)) / f64(st.count)
	fmt.printf(
		"ast_walk_10k_nodes       : %7.2f M nodes/s | %8.1f MB/s | %5.2f ns/node  (%d nodes, %v / %d rounds)\n",
		nodes_per_sec / 1e6,
		opts.megabytes_per_second,
		ns_per_node,
		prog.node_count,
		opts.duration,
		opts.rounds,
	)
}

bench_ast_kind_filter_skip :: proc(prog: ^ast.Program) {
	SKIPS_PER_ROUND :: 1_000_000

	Skip_State :: struct {
		prog:    ^ast.Program,
		filters: [8]ast.Ast_Kind_Set,
		hits:    u64,
	}
	st := Skip_State{
		prog = prog,
		filters = {
			{.Ts_Mapped_Type},
			{.Ts_Conditional_Type},
			{.Class_Node, .Static_Block},
			{.Import_Declaration, .Export_All_Declaration},
			{.Switch_Stmt, .Try_Stmt},
			{.Template_Literal, .RegExp_Literal},
			{.Yield_Expr, .Await_Expr},
			{.Ts_Enum_Declaration, .Ts_Interface_Declaration},
		},
	}
	for f in st.filters {
		assert((prog.present_kinds & f) == {})
	}

	opts := time.Benchmark_Options{
		rounds    = 20,
		bytes     = SKIPS_PER_ROUND,
		user_data = &st,
		bench     = proc(o: ^time.Benchmark_Options, alloc: mem.Allocator) -> time.Benchmark_Error {
			s := (^Skip_State)(o.user_data)
			ctx: ast.Walk_Ctx
			ast.walk_ctx_init(&ctx, alloc, s)
			defer ast.walk_ctx_destroy(&ctx)

			visitors: [8]ast.Visitor
			for i in 0 ..< len(visitors) {
				visitors[i] = ast.Visitor{
					kind_filter = s.filters[i],
					enter_node  = proc(c: ^ast.Walk_Ctx, _: ast.Ast_Node) -> ast.Walk_Control {
						ss := (^Skip_State)(c.user_data)
						ss.hits += 1
						return .Continue
					},
				}
			}

			s.hits = 0
			for _ in 0 ..< o.rounds {
				for i in 0 ..< SKIPS_PER_ROUND {
					ast.walk_program(s.prog, &visitors[i & 7], &ctx)
				}
			}
			o.processed = o.rounds * SKIPS_PER_ROUND
			return nil
		},
	}
	assert(time.benchmark(&opts) == nil)
	assert(st.hits == 0)

	total_skips := f64(opts.rounds) * f64(SKIPS_PER_ROUND)
	secs := time.duration_seconds(opts.duration)
	skips_per_sec := total_skips / secs
	ns_per_skip := f64(time.duration_nanoseconds(opts.duration)) / total_skips
	fmt.printf(
		"ast_kind_filter_skip_1M  : %7.2f M skips/s | %5.2f ns/skip  (%v / %d x 1M skips)\n",
		skips_per_sec / 1e6,
		ns_per_skip,
		opts.duration,
		opts.rounds,
	)
}

bench_ast_node_at_offset :: proc(prog: ^ast.Program, offsets: []u32) {
	Lookup_State :: struct {
		prog:     ^ast.Program,
		offsets:  []u32,
		found:    u64,
		checksum: u64,
	}
	st := Lookup_State{
		prog    = prog,
		offsets = offsets,
	}

	opts := time.Benchmark_Options{
		rounds    = 200,
		bytes     = len(offsets),
		user_data = &st,
		bench     = proc(o: ^time.Benchmark_Options, _: mem.Allocator) -> time.Benchmark_Error {
			s := (^Lookup_State)(o.user_data)
			found: u64
			checksum: u64
			for _ in 0 ..< o.rounds {
				for off in s.offsets {
					node, ok := ast.node_at_offset(s.prog, off)
					if ok {
						found += 1
						checksum ~= u64(ast.node_id(node))
					}
				}
			}
			s.found = found
			s.checksum = checksum
			o.processed = o.rounds * len(s.offsets)
			return nil
		},
	}
	assert(time.benchmark(&opts) == nil)
	assert(st.found == u64(opts.rounds) * u64(len(offsets)))
	if st.checksum == max(u64) {
		fmt.println(st.checksum)
	}

	total_lookups := f64(opts.rounds) * f64(len(offsets))
	secs := time.duration_seconds(opts.duration)
	lookups_per_sec := total_lookups / secs
	ns_per_lookup := f64(time.duration_nanoseconds(opts.duration)) / total_lookups
	fmt.printf(
		"ast_node_at_offset_10k   : %7.2f M lookups/s | %7.1f ns/lookup  (%d offsets, %v / %d rounds)\n",
		lookups_per_sec / 1e6,
		ns_per_lookup,
		len(offsets),
		opts.duration,
		opts.rounds,
	)
}

bench_syntax_is_identifier_name :: proc() {
	corpus := [?]string{
		// Short ASCII identifiers
		"i",
		"x",
		"id",
		"fn",
		"ok",
		"val",
		"ctx",
		"ast",
		// Realistic JS/TS camelCase / PascalCase / snake_case / $ / _
		"value",
		"index",
		"result",
		"config",
		"handleEvent",
		"createElement",
		"parseExpression",
		"TypeScriptCompilerOptions",
		"getBoundingClientRect",
		"MAX_BUFFER_SIZE_BYTES",
		"_internalSymbolTable",
		"$reactiveStoreValue",
		"useEffectCleanupCallback",
		"resolveModuleSpecifier",
		"node_at_offset_lookup_v2",
		"isStrictReservedKeyword",
		"__esModule",
		"componentDidMount",
		"ArrayBufferView",
		"WeakMapRegistryKey",
		// Unicode identifiers & ZWNJ/ZWJ continuations
		"αβγδ",
		"naïveValue",
		"café_handler",
		"foo\u200Cbar",
		// Invalid identifiers (mixed rejection paths)
		"123invalid",
		"kebab-case",
		"a.b",
		"",
	}

	total_bytes := 0
	expected_valid_per_pass: u64
	for s in corpus {
		total_bytes += len(s)
		if syntax.is_identifier_name(s) {
			expected_valid_per_pass += 1
		}
	}
	assert(expected_valid_per_pass == u64(len(corpus) - 4))

	REPS :: 10_000
	Ident_State :: struct {
		items:       []string,
		valid_count: u64,
	}
	st := Ident_State{items = corpus[:]}

	opts := time.Benchmark_Options{
		rounds    = 100,
		bytes     = REPS * total_bytes,
		user_data = &st,
		bench     = proc(o: ^time.Benchmark_Options, _: mem.Allocator) -> time.Benchmark_Error {
			s := (^Ident_State)(o.user_data)
			valid: u64
			for _ in 0 ..< o.rounds {
				for _ in 0 ..< REPS {
					for item in s.items {
						if syntax.is_identifier_name(item) {
							valid += 1
						}
					}
				}
			}
			s.valid_count = valid
			o.processed = o.rounds * o.bytes
			return nil
		},
	}
	assert(time.benchmark(&opts) == nil)
	assert(st.valid_count == u64(opts.rounds) * REPS * expected_valid_per_pass)

	total_calls := f64(opts.rounds) * f64(REPS) * f64(len(corpus))
	ns_per_call := f64(time.duration_nanoseconds(opts.duration)) / total_calls
	fmt.printf(
		"syntax_is_identifier_name: %8.1f MB/s | %5.2f ns/ident  (%d corpus strings, %v / %d rounds)\n",
		opts.megabytes_per_second,
		ns_per_call,
		len(corpus),
		opts.duration,
		opts.rounds,
	)
}

main :: proc() {
	fmt.println("=== mimir Phase 2 (syntax + ast) ARM64 Benchmarks (-o:speed) ===")

	ar: arena.Arena
	assert(arena.init(&ar) == nil)
	defer arena.destroy(&ar)

	prog, leaf_offsets, arena_bytes := build_10k_program(&ar, context.allocator)
	defer delete(leaf_offsets)

	bench_ast_walk(prog, arena_bytes)
	bench_ast_kind_filter_skip(prog)
	bench_ast_node_at_offset(prog, leaf_offsets[:])
	bench_syntax_is_identifier_name()
}
