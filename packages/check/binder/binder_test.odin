package binder

import "core:log"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"

// =============================================================================
// Test Helpers
// =============================================================================

@(private = "file")
Test_File :: struct {
	sf:   ^source.Source_File,
	prog: ^ast.Program,
	id:   File_Id,
}

@(private = "file")
parse_and_add :: proc(
	t: ^testing.T,
	pb: ^Program_Binder,
	parse_arena: ^arena.Arena,
	src_id: sp.Source_Id,
	path: string,
	code: string,
	desc: source.Source_Descriptor,
) -> Test_File {
	sf_val, s_err := source.from_string(src_id, path, code, desc)
	testing.expect(t, s_err == nil, "source.from_string failed")
	sf, a_err := arena.alloc_clone(parse_arena, sf_val)
	testing.expect(t, a_err == nil && sf != nil, "alloc_clone Source_File failed")

	pbag: diag.Diag_Bag
	b_err := diag.bag_init(&pbag, {}, context.allocator)
	testing.expect(t, b_err == nil, "bag_init failed")
	defer diag.bag_destroy(&pbag)

	pr := parser.parse(parse_arena, sf, &pbag)
	testing.expect(t, pr.program != nil, "parser returned nil program")
	testing.expect(t, !pr.has_fatal_error, "parser hit fatal error")

	fid, f_err := program_binder_add_file(pb, sf, pr.program)
	testing.expect(t, f_err == nil, "program_binder_add_file failed")
	return Test_File{sf = sf, prog = pr.program, id = fid}
}

@(private = "file")
find_ident_ref_nodes :: proc(f: ^File_Bind_Result, name: string, out: ^[dynamic]syntax.Node_Id) {
	for n, idx in f.nodes {
		if ir, ok := n.(^ast.Ident_Ref); ok && ir != nil && ir.name == name {
			append(out, syntax.Node_Id(idx))
		}
	}
}

@(private = "file")
has_diag_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code) -> bool {
	for d in bag.items {
		if d.code == code {
			return true
		}
	}
	return false
}

// =============================================================================
// 1. Data Layout & Symbol Table Tests
// =============================================================================

@(test)
test_layout_and_sentinels :: proc(t: ^testing.T) {
	testing.expect_value(t, size_of(Flow_Node), 16)
	testing.expect_value(t, size_of(Node_Ref), 8)
	testing.expect_value(t, size_of(Check_Symbol_Flags), 4)
	testing.expect_value(t, size_of(Flow_Flags), 2)
	testing.expect_value(t, u32(SYMBOL_ID_NONE), u32(0))
	testing.expect_value(t, u32(FLOW_ID_NONE), u32(0))
	testing.expect_value(t, u32(SCOPE_ID_NONE), u32(0))
	testing.expect_value(t, u32(SYMBOL_TABLE_ID_NONE), u32(0))
	testing.expect_value(t, u32(FILE_ID_NONE), max(u32))

	packed := flow_pack_switch_clause_range(2, 5)
	fn := Flow_Node{flags = {.Switch_Clause}, edge_count = packed}
	s, e := flow_switch_clause_range(fn)
	testing.expect_value(t, s, u16(2))
	testing.expect_value(t, e, u16(5))
}

@(test)
test_symbol_table_small_and_hashed :: proc(t: ^testing.T) {
	pool: Symbol_Table_Pool
	err := symbol_table_pool_init(&pool, context.allocator, 4)
	testing.expect(t, err == nil, "pool init")
	defer symbol_table_pool_destroy(&pool)

	tid, a_err := symbol_table_pool_alloc(&pool)
	testing.expect(t, a_err == nil && tid != SYMBOL_TABLE_ID_NONE, "alloc table")

	// Insert 200 entries to exercise small-table linear mode -> Fibonacci hash promotion -> rehash.
	for i in 1 ..= 200 {
		set_err := symbol_table_pool_set(&pool, tid, str.Atom(i), Symbol_Id(i * 10))
		testing.expect(t, set_err == nil, "set entry")
	}

	// Overwrite a few keys and verify deterministic insertion order is preserved.
	testing.expect(t, symbol_table_pool_set(&pool, tid, str.Atom(5), Symbol_Id(999)) == nil, "overwrite 5")
	testing.expect(t, symbol_table_pool_set(&pool, tid, str.Atom(150), Symbol_Id(888)) == nil, "overwrite 150")

	sym5, ok5 := symbol_table_pool_get(&pool, tid, str.Atom(5))
	testing.expect(t, ok5, "found 5")
	testing.expect_value(t, sym5, Symbol_Id(999))

	sym150, ok150 := symbol_table_pool_get(&pool, tid, str.Atom(150))
	testing.expect(t, ok150, "found 150")
	testing.expect_value(t, sym150, Symbol_Id(888))

	_, ok_miss := symbol_table_pool_get(&pool, tid, str.Atom(9999))
	testing.expect(t, !ok_miss, "miss returns false")

	entries := symbol_table_pool_entries(&pool, tid)
	testing.expect_value(t, len(entries), 200)
	for i in 0 ..< 200 {
		testing.expect_value(t, entries[i].key, str.Atom(i + 1))
	}
}

// =============================================================================
// 2. Parent Links, Node Tables, Destructuring, Param Props & `as const`
// =============================================================================

@(test)
test_parents_destructuring_param_props_and_as_const :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect(t, arena.init(&pa) == nil, "parse arena")
	defer arena.destroy(&pa)

	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == nil, "bag init")
	defer diag.bag_destroy(&bag)

	pb: Program_Binder
	testing.expect(t, program_binder_init(&pb, &bag, context.allocator) == nil, "pb init")
	defer program_binder_destroy(&pb)

	code := `
		interface Base { id: number; }
		interface Derived extends Base { tag: string; }
		class Impl implements Derived {
			static count: number = 0;
			#secret: string = "hidden";
			secret: number = 42;
			constructor(public id: number, private readonly tag: string) {}
			get label(): string { return this.tag; }
			set label(v: string) {}
		}
		const obj = { a: 1, b: [2, 3, 4] } as const;
		const lit = <const>[1, 2];
		const { a, b: [c = 10, ...d] } = obj;
	`

	tf := parse_and_add(t, &pb, &pa, sp.Source_Id(1), "sample.ts", code, source.descriptor_ts(.Script))
	testing.expect(t, program_binder_link(&pb) == nil, "link")
	testing.expect_value(t, bag.error_count, u32(0))

	f := get_file(&pb, tf.id)
	testing.expect(t, f != nil, "file present")
	testing.expect_value(t, f.parents[tf.prog.id], syntax.NODE_ID_NONE)

	// Verify parent chain integrity for every populated node.
	bound_count := 0
	for n, idx in f.nodes {
		if n == nil {
			continue
		}
		bound_count += 1
		if syntax.Node_Id(idx) == tf.prog.id {
			continue
		}
		cur := syntax.Node_Id(idx)
		steps := 0
		for cur != tf.prog.id && steps < 128 {
			cur = f.parents[cur]
			testing.expect(t, cur != syntax.NODE_ID_NONE, "non-root node must reach Program")
			steps += 1
		}
		testing.expect_value(t, cur, tf.prog.id)
	}
	testing.expect(t, bound_count > 30, "expected substantial AST nodes bound")

	// Verify destructured bindings point to their exact Binding_Ident nodes.
	for name in ([?]string{"a", "c", "d"}) {
		atom, ok := str.interner_lookup(&pb.interner, name)
		testing.expect(t, ok, "destructured name interned")
		sym_id := resolve_name(&pb, tf.id, tf.prog.id, atom, SYMBOL_VALUE_MASK)
		testing.expect(t, sym_id != SYMBOL_ID_NONE, "destructured symbol resolved")
		sym := get_symbol(&pb, sym_id)
		testing.expect(t, sym != nil && sym.value_declaration.node != syntax.NODE_ID_NONE, "value_declaration set")
		_, is_bi := f.nodes[sym.value_declaration.node].(^ast.Binding_Ident)
		testing.expect(t, is_bi, "destructuring binding must point to exact Binding_Ident node")
	}

	// Verify class Impl members vs static exports vs private field #secret.
	impl_atom, _ := str.interner_lookup(&pb.interner, "Impl")
	impl_id := resolve_name(&pb, tf.id, tf.prog.id, impl_atom, SYMBOL_VALUE_MASK)
	impl_sym := get_symbol(&pb, impl_id)
	testing.expect(t, impl_sym != nil && .Class in impl_sym.flags, "Impl class symbol")

	// Parameter properties `id` (public) and `tag` (private readonly) on instance members.
	id_atom, _ := str.interner_lookup(&pb.interner, "id")
	id_mem, ok_id := symbol_table_pool_get(&pb.tables, impl_sym.members, id_atom)
	testing.expect(t, ok_id, "constructor public param property id")
	testing.expect(t, {.Property, .Public} <= get_symbol(&pb, id_mem).flags, "id flags")

	tag_atom, _ := str.interner_lookup(&pb.interner, "tag")
	tag_mem, ok_tag := symbol_table_pool_get(&pb.tables, impl_sym.members, tag_atom)
	testing.expect(t, ok_tag, "constructor private readonly param property tag")
	testing.expect(t, {.Property, .Private, .Readonly} <= get_symbol(&pb, tag_mem).flags, "tag flags")

	// Getter + setter merged on `label`.
	lbl_atom, _ := str.interner_lookup(&pb.interner, "label")
	lbl_mem, ok_lbl := symbol_table_pool_get(&pb.tables, impl_sym.members, lbl_atom)
	testing.expect(t, ok_lbl, "label accessor present")
	testing.expect(t, {.Get_Accessor, .Set_Accessor} <= get_symbol(&pb, lbl_mem).flags, "get+set merged")

	// Private `#secret` and public `secret` do not collide.
	priv_atom, _ := str.interner_lookup(&pb.interner, "#secret")
	pub_atom, _ := str.interner_lookup(&pb.interner, "secret")
	priv_id, ok_priv := symbol_table_pool_get(&pb.tables, impl_sym.members, priv_atom)
	pub_id, ok_pub := symbol_table_pool_get(&pb.tables, impl_sym.members, pub_atom)
	testing.expect(t, ok_priv && ok_pub && priv_id != pub_id, "#secret and secret are distinct members")

	// Static `count` lives in `exports`, not `members`.
	cnt_atom, _ := str.interner_lookup(&pb.interner, "count")
	_, in_exp := symbol_table_pool_get(&pb.tables, impl_sym.exports, cnt_atom)
	_, in_mem := symbol_table_pool_get(&pb.tables, impl_sym.members, cnt_atom)
	testing.expect(t, in_exp && !in_mem, "static member is in exports only")
}

// =============================================================================
// 3. Control Flow Graph Topology Tests
// =============================================================================

@(test)
test_flow_if_else_unreachable_and_narrowing :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect(t, arena.init(&pa) == nil, "parse arena")
	defer arena.destroy(&pa)

	pb: Program_Binder
	testing.expect(t, program_binder_init(&pb, nil, context.allocator) == nil, "pb init")
	defer program_binder_destroy(&pb)

	code := `
		function bothReturn(x: string | number) {
			if (typeof x === "string") {
				return x;
			} else {
				return x;
			}
			const dead = x;
		}
		function oneReturns(y: string | null) {
			if (!y) {
				throw new Error("bad");
			}
			return y;
		}
	`
	tf := parse_and_add(t, &pb, &pa, sp.Source_Id(1), "flow_if.ts", code, source.descriptor_ts(.Script))
	f := get_file(&pb, tf.id)

	x_refs := make([dynamic]syntax.Node_Id, 0, 4, context.allocator)
	defer delete(x_refs)
	find_ident_ref_nodes(f, "x", &x_refs)
	// x appears in: typeof x, return x (then), return x (else), const dead = x.
	testing.expect_value(t, len(x_refs), 4)

	then_flow := f.flow_nodes[f.node_flow[x_refs[1]]]
	else_flow := f.flow_nodes[f.node_flow[x_refs[2]]]
	dead_flow := f.flow_nodes[f.node_flow[x_refs[3]]]
	testing.expect(t, .True_Condition in then_flow.flags, "then branch has True_Condition")
	testing.expect(t, .False_Condition in else_flow.flags, "else branch has False_Condition")
	testing.expect(t, .Unreachable in dead_flow.flags, "post if/else where both return is Unreachable")

	y_refs := make([dynamic]syntax.Node_Id, 0, 4, context.allocator)
	defer delete(y_refs)
	find_ident_ref_nodes(f, "y", &y_refs)
	// y appears in: !y, return y.
	testing.expect_value(t, len(y_refs), 2)
	// `!y` swaps polarity: throwing branch is False_Condition(y), surviving branch is True_Condition(y)!
	after_guard := f.flow_nodes[f.node_flow[y_refs[1]]]
	testing.expect(t, .True_Condition in after_guard.flags, "after `if (!y) throw`, y has True_Condition")
}

@(test)
test_flow_switch_loops_logical_conditional_try_assignments_calls :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect(t, arena.init(&pa) == nil, "parse arena")
	defer arena.destroy(&pa)

	pb: Program_Binder
	testing.expect(t, program_binder_init(&pb, nil, context.allocator) == nil, "pb init")
	defer program_binder_destroy(&pb)

	code := `
		function testSwitch(k: "a" | "b" | "c") {
			switch (k) {
				case "a":
				case "b":
					use(k);
					break;
				default:
					use(k);
			}
			use(k);
		}
		function testLoops(n: number) {
			while (n > 0) {
				n--;
			}
			for (let i = 0; i < n; i++) {
				if (i === 2) continue;
				if (i === 5) break;
			}
		}
		function testLogical(a: string | null, b: string | null, c: string | null) {
			const r1 = a && b;
			const r2 = a || b;
			const r3 = a ?? c;
			const r4 = a ? b : c;
		}
		function testTry(v: number) {
			try {
				v = 1;
			} catch (e) {
				use(v);
			} finally {
				use(v);
			}
			use(v);
		}
		function testSeqAssignAndCall(x: string | number, arr: number[]) {
			x = 1;
			f(x);
			x = "a";
			g(x);
			assertFn(x);
			h(x);
			arr.push(1);
			arr[0] = 2;
			use(arr);
		}
	`
	tf := parse_and_add(t, &pb, &pa, sp.Source_Id(1), "flow_all.ts", code, source.descriptor_ts(.Script))
	f := get_file(&pb, tf.id)

	// 1. Switch clauses: case "a": case "b": grouped range [0, 2)
	found_grouped_switch := false
	for fn in f.flow_nodes {
		if .Switch_Clause in fn.flags {
			cs, ce := flow_switch_clause_range(fn)
			if cs == 0 && ce == 2 {
				found_grouped_switch = true
			}
		}
	}
	testing.expect(t, found_grouped_switch, "empty fallthrough cases 'a'+'b' grouped into [0, 2) Switch_Clause")

	// 2. Loops: verify Loop_Label nodes exist with >= 2 edges (entry + backedge) in CSR flow_edges.
	loop_labels_with_backedge := 0
	for fn in f.flow_nodes {
		if .Loop_Label in fn.flags {
			edges := flow_node_edges(fn, f.flow_edges)
			if len(edges) >= 2 {
				loop_labels_with_backedge += 1
			}
		}
	}
	testing.expect(t, loop_labels_with_backedge >= 2, "while and for Loop_Labels have entry + backedge")

	// 3. Logical && / || / ?? and Conditional ? : short-circuit polarity.
	b_refs := make([dynamic]syntax.Node_Id, 0, 8, context.allocator)
	defer delete(b_refs)
	find_ident_ref_nodes(f, "b", &b_refs)
	// b appears in: `a && b`, `a || b`, `a ? b : c`
	testing.expect_value(t, len(b_refs), 3)
	testing.expect(t, .True_Condition in f.flow_nodes[f.node_flow[b_refs[0]]].flags, "RHS of && has True_Condition")
	testing.expect(t, .False_Condition in f.flow_nodes[f.node_flow[b_refs[1]]].flags, "RHS of || has False_Condition")
	testing.expect(t, .True_Condition in f.flow_nodes[f.node_flow[b_refs[2]]].flags, "consequent of ?: has True_Condition")

	c_refs := make([dynamic]syntax.Node_Id, 0, 8, context.allocator)
	defer delete(c_refs)
	find_ident_ref_nodes(f, "c", &c_refs)
	// c appears in: `a ?? c`, `a ? b : c`
	testing.expect_value(t, len(c_refs), 2)
	testing.expect(t, .False_Condition in f.flow_nodes[f.node_flow[c_refs[0]]].flags, "RHS of ?? has False_Condition")
	testing.expect(t, .False_Condition in f.flow_nodes[f.node_flow[c_refs[1]]].flags, "alternate of ?: has False_Condition")

	// 4. Try / catch / finally: post-finally flow is Reduce_Label.
	v_refs := make([dynamic]syntax.Node_Id, 0, 8, context.allocator)
	defer delete(v_refs)
	find_ident_ref_nodes(f, "v", &v_refs)
	// v appears in: `v = 1`, `catch { use(v) }`, `finally { use(v) }`, post-try `use(v)`.
	testing.expect_value(t, len(v_refs), 4)
	testing.expect(t, .Branch_Label in f.flow_nodes[f.node_flow[v_refs[1]]].flags, "catch joins pre-try + mutation")
	testing.expect(t, .Reduce_Label in f.flow_nodes[f.node_flow[v_refs[3]]].flags, "post-finally uses Reduce_Label")

	// 5. Sequential assignments & assertion Call flow node.
	x_refs := make([dynamic]syntax.Node_Id, 0, 8, context.allocator)
	defer delete(x_refs)
	find_ident_ref_nodes(f, "x", &x_refs)
	// x appears in: `x = 1`, `f(x)`, `x = "a"`, `g(x)`, `assertFn(x)`, `h(x)`
	testing.expect_value(t, len(x_refs), 6)
	fx_flow := f.node_flow[x_refs[1]]
	gx_flow := f.node_flow[x_refs[3]]
	hx_flow := f.node_flow[x_refs[5]]
	testing.expect(t, fx_flow != gx_flow, "f(x) and g(x) have distinct Flow_Ids after reassignment")
	testing.expect(t, .Assignment in f.flow_nodes[fx_flow].flags, "f(x) follows Assignment")
	testing.expect(t, .Assignment in f.flow_nodes[gx_flow].flags, "g(x) follows Assignment")
	testing.expect(t, .Call in f.flow_nodes[hx_flow].flags, "h(x) follows Call flow node from assertFn(x)")

	// 6. Array_Mutation flow nodes for arr.push(1) and arr[0] = 2.
	arr_mut_count := 0
	for fn in f.flow_nodes {
		if .Array_Mutation in fn.flags {
			arr_mut_count += 1
		}
	}
	testing.expect_value(t, arr_mut_count, 2)
}

// =============================================================================
// 4. Value vs Type vs Namespace Meaning & Declaration Merging
// =============================================================================

@(test)
test_meaning_resolution_and_merging :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect(t, arena.init(&pa) == nil, "parse arena")
	defer arena.destroy(&pa)

	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == nil, "bag init")
	defer diag.bag_destroy(&bag)

	pb: Program_Binder
	testing.expect(t, program_binder_init(&pb, &bag, context.allocator) == nil, "pb init")
	defer program_binder_destroy(&pb)

	code := `
		const T = 1;
		type T = string;
		function shadowTest() {
			type T = number;
			const v = T;
			let ty: T;
		}

		interface MergedIface { a: number; }
		interface MergedIface { b: string; }

		class ClsWithIface { x: number; }
		interface ClsWithIface { y: string; }

		function fnWithNs() {}
		namespace fnWithNs { export const tag = "ok"; }

		namespace NsMerge { export const a = 1; }
		namespace NsMerge { export const b = 2; }

		enum Color { Red = 0 }
		enum Color { Blue = 1 }

		function overloaded(x: number): number;
		function overloaded(x: string): string;
		function overloaded(x: any): any { return x; }

		type Unwrap<U> = U extends Array<infer Item> ? Item : U;
		type Mapped<Obj> = { [K in keyof Obj]: Obj[K] };
	`

	tf := parse_and_add(t, &pb, &pa, sp.Source_Id(1), "merge.ts", code, source.descriptor_ts(.Script))
	testing.expect(t, program_binder_link(&pb) == nil, "link")
	testing.expect_value(t, bag.error_count, u32(0))

	f := get_file(&pb, tf.id)

	// Same-scope const T + type T merged into one symbol with both Value and Type flags.
	t_atom, _ := str.interner_lookup(&pb.interner, "T")
	top_t := resolve_name(&pb, tf.id, tf.prog.id, t_atom, SYMBOL_ALL_MASK)
	testing.expect(t, top_t != SYMBOL_ID_NONE, "top T found")
	testing.expect(t, {.Block_Scoped_Variable, .Type_Alias} <= get_symbol(&pb, top_t).flags, "top T has value + type")

	// Inside shadowTest(), inner `type T = number` shadows type meaning ONLY; value meaning still sees outer `const T = 1`!
	t_refs := make([dynamic]syntax.Node_Id, 0, 4, context.allocator)
	defer delete(t_refs)
	find_ident_ref_nodes(f, "T", &t_refs)
	testing.expect_value(t, len(t_refs), 2)
	val_sym := resolve_name(&pb, tf.id, t_refs[0], t_atom, SYMBOL_VALUE_MASK)
	typ_sym := resolve_name(&pb, tf.id, t_refs[1], t_atom, SYMBOL_TYPE_MASK)
	testing.expect_value(t, val_sym, top_t)
	testing.expect(t, typ_sym != SYMBOL_ID_NONE && typ_sym != top_t, "type position resolves to inner type T")

	// Merged interface has both members `a` and `b` and 2 declarations.
	mi_atom, _ := str.interner_lookup(&pb.interner, "MergedIface")
	mi_sym := get_symbol(&pb, resolve_name(&pb, tf.id, tf.prog.id, mi_atom, SYMBOL_TYPE_MASK))
	testing.expect(t, mi_sym != nil, "MergedIface")
	testing.expect_value(t, symbol_decl_count(&pb, mi_sym), 2)
	testing.expect_value(t, len(symbol_table_pool_entries(&pb.tables, mi_sym.members)), 2)

	// Class + Interface merged.
	ci_atom, _ := str.interner_lookup(&pb.interner, "ClsWithIface")
	ci_sym := get_symbol(&pb, resolve_name(&pb, tf.id, tf.prog.id, ci_atom, SYMBOL_ALL_MASK))
	testing.expect(t, ci_sym != nil && {.Class, .Interface} <= ci_sym.flags, "class + interface")
	testing.expect_value(t, len(symbol_table_pool_entries(&pb.tables, ci_sym.members)), 2)

	// Function + Namespace merged.
	fn_atom, _ := str.interner_lookup(&pb.interner, "fnWithNs")
	fn_sym := get_symbol(&pb, resolve_name(&pb, tf.id, tf.prog.id, fn_atom, SYMBOL_ALL_MASK))
	testing.expect(t, fn_sym != nil && {.Function, .Value_Module} <= fn_sym.flags, "function + namespace")

	// Namespace + Namespace exports merged.
	ns_atom, _ := str.interner_lookup(&pb.interner, "NsMerge")
	ns_sym := get_symbol(&pb, resolve_name(&pb, tf.id, tf.prog.id, ns_atom, SYMBOL_NAMESPACE_MASK))
	testing.expect(t, ns_sym != nil, "NsMerge")
	testing.expect_value(t, len(symbol_table_pool_entries(&pb.tables, ns_sym.exports)), 2)

	// Enum + Enum exports merged.
	en_atom, _ := str.interner_lookup(&pb.interner, "Color")
	en_sym := get_symbol(&pb, resolve_name(&pb, tf.id, tf.prog.id, en_atom, SYMBOL_VALUE_MASK))
	testing.expect(t, en_sym != nil, "Color enum")
	testing.expect_value(t, len(symbol_table_pool_entries(&pb.tables, en_sym.exports)), 2)

	// Function overloads merged (3 declarations, value_declaration points to implementation).
	ov_atom, _ := str.interner_lookup(&pb.interner, "overloaded")
	ov_sym := get_symbol(&pb, resolve_name(&pb, tf.id, tf.prog.id, ov_atom, SYMBOL_VALUE_MASK))
	testing.expect(t, ov_sym != nil, "overloaded")
	testing.expect_value(t, symbol_decl_count(&pb, ov_sym), 3)
	impl_fn, is_fn := f.nodes[ov_sym.value_declaration.node].(^ast.Function_Node)
	testing.expect(t, is_fn && impl_fn != nil && impl_fn.body != nil, "value_declaration prefers implementation")

	// `infer Item` resolves inside conditional type true branch; `K` resolves inside mapped type.
	item_refs := make([dynamic]syntax.Node_Id, 0, 2, context.allocator)
	defer delete(item_refs)
	find_ident_ref_nodes(f, "Item", &item_refs)
	testing.expect_value(t, len(item_refs), 1)
	item_atom, _ := str.interner_lookup(&pb.interner, "Item")
	testing.expect(t, resolve_name(&pb, tf.id, item_refs[0], item_atom, SYMBOL_TYPE_MASK) != SYMBOL_ID_NONE, "infer Item resolved")

	k_refs := make([dynamic]syntax.Node_Id, 0, 2, context.allocator)
	defer delete(k_refs)
	find_ident_ref_nodes(f, "K", &k_refs)
	testing.expect_value(t, len(k_refs), 1)
	k_atom, _ := str.interner_lookup(&pb.interner, "K")
	testing.expect(t, resolve_name(&pb, tf.id, k_refs[0], k_atom, SYMBOL_TYPE_MASK) != SYMBOL_ID_NONE, "mapped K resolved")
}

@(test)
test_duplicate_identifier_diagnostics :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect(t, arena.init(&pa) == nil, "parse arena")
	defer arena.destroy(&pa)

	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == nil, "bag init")
	defer diag.bag_destroy(&bag)

	pb: Program_Binder
	testing.expect(t, program_binder_init(&pb, &bag, context.allocator) == nil, "pb init")
	defer program_binder_destroy(&pb)

	code := `
		let x = 1;
		let x = 2;
		type A = 1;
		type A = 2;
		const Foo = 1;
		class Foo {}
	`
	_ = parse_and_add(t, &pb, &pa, sp.Source_Id(1), "dups.ts", code, source.descriptor_ts(.Script))
	testing.expect(t, program_binder_link(&pb) == nil, "link")

	testing.expect_value(t, bag.error_count, u32(3))
	for d in bag.items {
		testing.expect_value(t, d.code, diag.DIAG_T_DUPLICATE_IDENTIFIER)
		testing.expect(t, len(d.labels) == 1 && d.labels[0].kind == .Prev_Decl, "duplicate diag has Prev_Decl label")
	}
}

// =============================================================================
// 5. Cross-File Merging, Import/Export Linking, Augmentations & Cycles
// =============================================================================

@(test)
test_multi_file_linking_aliases_augmentations_and_cycles :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect(t, arena.init(&pa) == nil, "parse arena")
	defer arena.destroy(&pa)

	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == nil, "bag init")
	defer diag.bag_destroy(&bag)

	pb: Program_Binder
	testing.expect(t, program_binder_init(&pb, &bag, context.allocator) == nil, "pb init")
	defer program_binder_destroy(&pb)

	// Cross-file script merging (`Box` across 2 scripts).
	f_g1 := parse_and_add(t, &pb, &pa, sp.Source_Id(1), "g1.d.ts", `interface Box { a: number; }`, source.descriptor_dts(.Script))
	f_g2 := parse_and_add(t, &pb, &pa, sp.Source_Id(2), "g2.d.ts", `interface Box { b: string; }`, source.descriptor_dts(.Script))
	_ = f_g1
	_ = f_g2

	// Physical modules: base -> mid -> consumer, plus augmentation, global augmentation, CJS export=, and ambient module.
	f_base := parse_and_add(t, &pb, &pa, sp.Source_Id(3), "base.ts", `
		export const alpha = 1;
		const hidden = 2;
		export { hidden as beta };
		export default function mainFn() {}
		export interface TargetMod { x: number; }
	`, source.descriptor_ts(.Module))

	f_mid := parse_and_add(t, &pb, &pa, sp.Source_Id(4), "mid.ts", `
		export * from "./base";
		export * as baseNs from "./base";
	`, source.descriptor_ts(.Module))

	f_cjs := parse_and_add(t, &pb, &pa, sp.Source_Id(5), "cjs.ts", `
		function cjsTool() {}
		export = cjsTool;
	`, source.descriptor_ts(.Module))

	f_aug := parse_and_add(t, &pb, &pa, sp.Source_Id(6), "aug.ts", `
		import "./base";
		declare module "./base" {
			export function augmented(): void;
		}
		declare global {
			interface Box { c: boolean; }
		}
	`, source.descriptor_ts(.Module))

	f_amb := parse_and_add(t, &pb, &pa, sp.Source_Id(7), "ambient.d.ts", `
		declare module "virtual-pkg" {
			export const version: string;
		}
	`, source.descriptor_dts(.Script))
	_ = f_amb

	f_consumer := parse_and_add(t, &pb, &pa, sp.Source_Id(8), "consumer.ts", `
		import defFn, { alpha as a1, beta, augmented } from "./mid";
		import { baseNs } from "./mid";
		import * as wholeBase from "./base";
		import cjs = require("./cjs");
		import { version } from "virtual-pkg";
		namespace Outer { export namespace Inner { export const val = 42; } }
		import ValAlias = Outer.Inner.val;
	`, source.descriptor_ts(.Module))

	// Circular re-export cycle safety.
	f_cyc1 := parse_and_add(t, &pb, &pa, sp.Source_Id(9), "cyc1.ts", `export { loop } from "./cyc2";`, source.descriptor_ts(.Module))
	f_cyc2 := parse_and_add(t, &pb, &pa, sp.Source_Id(10), "cyc2.ts", `export { loop } from "./cyc1";`, source.descriptor_ts(.Module))

	// Ambiguous export * vs diamond export *.
	f_amb_a := parse_and_add(t, &pb, &pa, sp.Source_Id(11), "amb_a.ts", `export const dup = 1; export * from "./base";`, source.descriptor_ts(.Module))
	f_amb_b := parse_and_add(t, &pb, &pa, sp.Source_Id(12), "amb_b.ts", `export const dup = 2; export * from "./base";`, source.descriptor_ts(.Module))
	f_amb_c := parse_and_add(t, &pb, &pa, sp.Source_Id(13), "amb_c.ts", `export * from "./amb_a"; export * from "./amb_b";`, source.descriptor_ts(.Module))

	testing.expect(t, program_binder_set_module_edge(&pb, f_mid.id, "./base", f_base.id) == nil, "edge mid->base")
	testing.expect(t, program_binder_set_module_edge(&pb, f_aug.id, "./base", f_base.id) == nil, "edge aug->base")
	testing.expect(t, program_binder_set_module_edge(&pb, f_consumer.id, "./mid", f_mid.id) == nil, "edge consumer->mid")
	testing.expect(t, program_binder_set_module_edge(&pb, f_consumer.id, "./base", f_base.id) == nil, "edge consumer->base")
	testing.expect(t, program_binder_set_module_edge(&pb, f_consumer.id, "./cjs", f_cjs.id) == nil, "edge consumer->cjs")
	testing.expect(t, program_binder_set_module_edge(&pb, f_cyc1.id, "./cyc2", f_cyc2.id) == nil, "edge cyc1->cyc2")
	testing.expect(t, program_binder_set_module_edge(&pb, f_cyc2.id, "./cyc1", f_cyc1.id) == nil, "edge cyc2->cyc1")
	testing.expect(t, program_binder_set_module_edge(&pb, f_amb_a.id, "./base", f_base.id) == nil, "edge amb_a->base")
	testing.expect(t, program_binder_set_module_edge(&pb, f_amb_b.id, "./base", f_base.id) == nil, "edge amb_b->base")
	testing.expect(t, program_binder_set_module_edge(&pb, f_amb_c.id, "./amb_a", f_amb_a.id) == nil, "edge amb_c->amb_a")
	testing.expect(t, program_binder_set_module_edge(&pb, f_amb_c.id, "./amb_b", f_amb_b.id) == nil, "edge amb_c->amb_b")

	testing.expect(t, program_binder_link(&pb) == nil, "link")
	testing.expect_value(t, bag.error_count, u32(0))

	// 1. Cross-file `Box` merged across g1.d.ts + g2.d.ts + `declare global` in aug.ts -> 3 members (a, b, c)!
	box_atom, _ := str.interner_lookup(&pb.interner, "Box")
	box_id := resolve_name(&pb, f_consumer.id, f_consumer.prog.id, box_atom, SYMBOL_TYPE_MASK)
	box_sym := get_symbol(&pb, box_id)
	testing.expect(t, box_sym != nil, "Box global merged")
	testing.expect_value(t, symbol_decl_count(&pb, box_sym), 3)
	testing.expect_value(t, len(symbol_table_pool_entries(&pb.tables, box_sym.members)), 3)

	// 2. Named import through `export *` chain (`a1` -> `base.alpha`).
	a1_atom, _ := str.interner_lookup(&pb.interner, "a1")
	a1_alias := resolve_name(&pb, f_consumer.id, f_consumer.prog.id, a1_atom, SYMBOL_VALUE_MASK)
	a1_target, a1_ok := resolve_alias(&pb, a1_alias)
	testing.expect(t, a1_ok && a1_target != SYMBOL_ID_NONE, "a1 resolved")
	testing.expect_value(t, str.interner_str(&pb.interner, get_symbol(&pb, a1_target).name), "alpha")

	// 3. Local re-export (`beta` -> `base.hidden`).
	beta_atom, _ := str.interner_lookup(&pb.interner, "beta")
	beta_alias := resolve_name(&pb, f_consumer.id, f_consumer.prog.id, beta_atom, SYMBOL_VALUE_MASK)
	beta_target, beta_ok := resolve_alias(&pb, beta_alias)
	testing.expect(t, beta_ok && beta_target != SYMBOL_ID_NONE, "beta resolved")
	testing.expect_value(t, str.interner_str(&pb.interner, get_symbol(&pb, beta_target).name), "hidden")

	// 4. Default import does NOT flow through `export *` (per ES spec), so `defFn` from `./mid` fails cleanly.
	def_atom, _ := str.interner_lookup(&pb.interner, "defFn")
	def_alias := resolve_name(&pb, f_consumer.id, f_consumer.prog.id, def_atom, SYMBOL_VALUE_MASK)
	_, def_ok := resolve_alias(&pb, def_alias)
	testing.expect(t, !def_ok, "export * must not re-export default")

	// 5. Augmented export `augmented` merged into `./base` and visible through `./mid`'s `export *`!
	aug_atom, _ := str.interner_lookup(&pb.interner, "augmented")
	aug_alias := resolve_name(&pb, f_consumer.id, f_consumer.prog.id, aug_atom, SYMBOL_VALUE_MASK)
	aug_target, aug_ok := resolve_alias(&pb, aug_alias)
	testing.expect(t, aug_ok && aug_target != SYMBOL_ID_NONE, "module augmentation resolved")
	testing.expect(t, .Function in get_symbol(&pb, aug_target).flags, "augmented is Function")

	// 6. Namespace import & `export * as baseNs` resolve to `base.module_symbol`.
	wb_atom, _ := str.interner_lookup(&pb.interner, "wholeBase")
	wb_target, wb_ok := resolve_alias(&pb, resolve_name(&pb, f_consumer.id, f_consumer.prog.id, wb_atom, SYMBOL_ALL_MASK))
	testing.expect(t, wb_ok && wb_target == get_file(&pb, f_base.id).module_symbol, "import * as wholeBase")

	bns_atom, _ := str.interner_lookup(&pb.interner, "baseNs")
	bns_target, bns_ok := resolve_alias(&pb, resolve_name(&pb, f_consumer.id, f_consumer.prog.id, bns_atom, SYMBOL_ALL_MASK))
	testing.expect(t, bns_ok && bns_target == get_file(&pb, f_base.id).module_symbol, "export * as baseNs")

	// 7. `import cjs = require("./cjs")` resolves through `export = cjsTool` to `cjsTool`!
	cjs_atom, _ := str.interner_lookup(&pb.interner, "cjs")
	cjs_target, cjs_ok := resolve_alias(&pb, resolve_name(&pb, f_consumer.id, f_consumer.prog.id, cjs_atom, SYMBOL_ALL_MASK))
	testing.expect(t, cjs_ok && cjs_target != SYMBOL_ID_NONE, "require + export= resolved")
	testing.expect_value(t, str.interner_str(&pb.interner, get_symbol(&pb, cjs_target).name), "cjsTool")

	// 8. Ambient module `import { version } from "virtual-pkg"`.
	ver_atom, _ := str.interner_lookup(&pb.interner, "version")
	ver_target, ver_ok := resolve_alias(&pb, resolve_name(&pb, f_consumer.id, f_consumer.prog.id, ver_atom, SYMBOL_VALUE_MASK))
	testing.expect(t, ver_ok && ver_target != SYMBOL_ID_NONE, "ambient module export resolved")
	testing.expect_value(t, str.interner_str(&pb.interner, get_symbol(&pb, ver_target).name), "version")

	// 9. Entity import-equals `import ValAlias = Outer.Inner.val`.
	va_atom, _ := str.interner_lookup(&pb.interner, "ValAlias")
	va_target, va_ok := resolve_alias(&pb, resolve_name(&pb, f_consumer.id, f_consumer.prog.id, va_atom, SYMBOL_VALUE_MASK))
	testing.expect(t, va_ok && va_target != SYMBOL_ID_NONE, "entity import equals resolved")
	testing.expect_value(t, str.interner_str(&pb.interner, get_symbol(&pb, va_target).name), "val")

	// 10. Circular re-export terminates safely without crashing.
	loop_atom, _ := str.interner_lookup(&pb.interner, "loop")
	cyc_sym, cyc_amb := resolve_module_export(&pb, f_cyc1.id, loop_atom)
	testing.expect(t, !cyc_amb && cyc_sym != SYMBOL_ID_NONE, "cyc1 has direct alias 'loop'")
	_, cyc_ok := resolve_alias(&pb, cyc_sym)
	testing.expect(t, !cyc_ok, "circular re-export returns false cleanly")

	// 11. Diamond `export *` (`alpha` from base via both amb_a and amb_b) is NOT ambiguous.
	alpha_atom, _ := str.interner_lookup(&pb.interner, "alpha")
	diam_sym, diam_amb := resolve_module_export(&pb, f_amb_c.id, alpha_atom)
	testing.expect(t, !diam_amb && diam_sym != SYMBOL_ID_NONE, "diamond export * is unambiguous")

	// 12. Conflicting `export *` (`dup` from amb_a vs amb_b) IS ambiguous and emits DIAG_T_AMBIGUOUS_EXPORT_STAR!
	dup_atom, _ := str.interner_lookup(&pb.interner, "dup")
	dup_sym, dup_amb := resolve_module_export(&pb, f_amb_c.id, dup_atom)
	testing.expect(t, dup_amb && dup_sym == SYMBOL_ID_NONE, "conflicting export * is ambiguous")
	testing.expect(t, has_diag_code(&bag, diag.DIAG_T_AMBIGUOUS_EXPORT_STAR), "emitted DIAG_T_AMBIGUOUS_EXPORT_STAR")
}

// =============================================================================
// 6. Real-World TypeScript Lib & Compiler Stress Test
// =============================================================================

@(private = "file")
find_ts_ref_root :: proc() -> (dir: string, owned: bool, ok: bool) {
	candidates := [?]string{
		"references/typescript/src",
		"../../../references/typescript/src",
	}
	for c in candidates {
		if os.exists(c) {
			return c, false, true
		}
	}
	if env_refs, has_env := os.lookup_env("MIMIR_REFERENCES_DIR", context.allocator); has_env {
		defer delete(env_refs, context.allocator)
		if len(env_refs) > 0 {
			joined, _ := strings.concatenate({env_refs, "/typescript/src"}, context.allocator)
			if os.exists(joined) {
				return joined, true, true
			}
			delete(joined, context.allocator)
		}
	}
	return "", false, false
}

@(test)
test_real_world_typescript_libs_and_types :: proc(t: ^testing.T) {
	ref_root, ref_root_owned, found := find_ts_ref_root()
	defer if ref_root_owned {
		delete(ref_root, context.allocator)
	}
	if !found {
		log.info("references/typescript/src not found on disk; skipping real-world stress test")
		return
	}

	pa: arena.Arena
	testing.expect(t, arena.init(&pa, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}) == nil, "parse arena")
	defer arena.destroy(&pa)

	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == nil, "bag init")
	defer diag.bag_destroy(&bag)

	pb: Program_Binder
	testing.expect(t, program_binder_init(&pb, &bag, context.allocator) == nil, "pb init")
	defer program_binder_destroy(&pb)

	rel_files := [?]string{
		"lib/es5.d.ts",
		"lib/es2015.core.d.ts",
		"lib/es2015.promise.d.ts",
		"lib/es2015.iterable.d.ts",
		"lib/es2016.array.include.d.ts",
		"compiler/types.ts",
	}

	loaded_sfs := make([dynamic]source.Source_File, 0, len(rel_files), context.allocator)
	defer {
		for &sf in loaded_sfs {
			source.destroy(&sf)
		}
		delete(loaded_sfs)
	}

	pbag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&pbag, {}, context.allocator) == nil, "pbag")
	defer diag.bag_destroy(&pbag)

	for rel, idx in rel_files {
		full_path := _join_path(ref_root, rel, context.allocator)
		defer delete(full_path, context.allocator)
		if !os.exists(full_path) {
			continue
		}
		sf, load_err := source.load_file(sp.Source_Id(idx + 1), full_path, context.allocator)
		testing.expect(t, load_err == nil, "load real TS file")
		append(&loaded_sfs, sf)
	}

	for &sf in loaded_sfs {
		diag.bag_reset(&pbag)
		pr := parser.parse(&pa, &sf, &pbag)
		testing.expect(t, pr.program != nil && !pr.has_fatal_error, "parse real TS file")
		_, add_err := program_binder_add_file(&pb, &sf, pr.program)
		testing.expect(t, add_err == nil, "bind real TS file")
	}

	testing.expect(t, program_binder_link(&pb) == nil, "link real TS libs")
	if bag.error_count > 0 {
		for d in bag.items {
			log.errorf("unexpected real-world diag: code=%v tag=%s found=%s", d.code, d.tag, d.found)
		}
	}
	testing.expect_value(t, bag.error_count, u32(0))

	// Verify core global symbols merged cleanly across lib.*.d.ts files!
	for name in ([?]string{"Array", "Object", "Promise", "String", "Number", "Iterable"}) {
		atom, ok := str.interner_lookup(&pb.interner, name)
		testing.expect(t, ok, "core global interned")
		sym_id, g_ok := symbol_table_pool_get(&pb.tables, pb.globals, atom)
		testing.expect(t, g_ok && sym_id != SYMBOL_ID_NONE, "core global present in pb.globals")
		canon := get_canonical_symbol(&pb, sym_id)
		sym := get_symbol(&pb, canon)
		testing.expect(t, sym != nil && .Interface in sym.flags, "core global has Interface flag")
	}

	// Verify `Array` merged declarations from es5.d.ts + es2015.core.d.ts + es2015.iterable.d.ts + es2016.array.include.d.ts!
	arr_atom, _ := str.interner_lookup(&pb.interner, "Array")
	arr_id, _ := symbol_table_pool_get(&pb.tables, pb.globals, arr_atom)
	arr_sym := get_symbol(&pb, get_canonical_symbol(&pb, arr_id))
	testing.expect(t, symbol_decl_count(&pb, arr_sym) >= 4, "Array merged across >= 4 lib files")

	// Check members from distinct lib files live in the same merged Array.members table:
	// `push` (es5), `find` (es2015.core), `includes` (es2016.array.include).
	for member_name in ([?]string{"push", "find", "includes"}) {
		m_atom, m_ok := str.interner_lookup(&pb.interner, member_name)
		testing.expect(t, m_ok, "Array member interned")
		_, has_m := symbol_table_pool_get(&pb.tables, arr_sym.members, m_atom)
		testing.expect(t, has_m, "Array merged member present")
	}
}

@(test)
test_edge_cases_hoisting_labels_type_only_and_shorthand_ambient :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect(t, arena.init(&pa) == nil, "parse arena")
	defer arena.destroy(&pa)

	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == nil, "bag init")
	defer diag.bag_destroy(&bag)

	pb: Program_Binder
	testing.expect(t, program_binder_init(&pb, &bag, context.allocator) == nil, "pb init")
	defer program_binder_destroy(&pb)

	f_mod := parse_and_add(t, &pb, &pa, sp.Source_Id(1), "mod.ts", `
		export interface MyType { k: number; }
		const defVal = 123;
		export default defVal;
	`, source.descriptor_ts(.Module))

	f_shorthand := parse_and_add(t, &pb, &pa, sp.Source_Id(2), "assets.d.ts", `
		declare module "*.svg";
	`, source.descriptor_dts(.Script))
	_ = f_shorthand

	f_main := parse_and_add(t, &pb, &pa, sp.Source_Id(3), "main.ts", `
		import type { MyType } from "./mod";
		import defImport from "./mod";
		import svg from "logo.svg";

		function hoistAndLoops(items: string[], cond: boolean) {
			if (cond) {
				var hoisted = 1;
			}
			const r = hoisted;

			outer: for (const it of items) {
				do {
					if (it === "skip") continue outer;
					if (it === "stop") break outer;
				} while (cond);
			}

			let m: string | null = null;
			m ??= "fallback";
			const afterNullish = m;

			try {
				return r;
			} finally {
				use(afterNullish);
			}
			const deadAfterTry = r;
		}

		type InlineObj = { readonly a: number; b?: string; (x: number): boolean };
	`, source.descriptor_ts(.Module))

	testing.expect(t, program_binder_set_module_edge(&pb, f_main.id, "./mod", f_mod.id) == nil, "edge main->mod")
	testing.expect(t, program_binder_link(&pb) == nil, "link")
	testing.expect_value(t, bag.error_count, u32(0))

	fm := get_file(&pb, f_main.id)

	// 1. `import type { MyType }` matches SYMBOL_TYPE_MASK and NOT SYMBOL_VALUE_MASK.
	mt_atom, _ := str.interner_lookup(&pb.interner, "MyType")
	mt_type := resolve_name(&pb, f_main.id, f_main.prog.id, mt_atom, SYMBOL_TYPE_MASK)
	mt_val := resolve_name(&pb, f_main.id, f_main.prog.id, mt_atom, SYMBOL_VALUE_MASK)
	testing.expect(t, mt_type != SYMBOL_ID_NONE, "type-only import resolves in type meaning")
	testing.expect_value(t, mt_val, SYMBOL_ID_NONE)
	testing.expect(t, symbol_is_type_only_alias(get_symbol(&pb, mt_type)), "is_type_only_alias set")
	mt_target, mt_ok := resolve_alias(&pb, mt_type)
	testing.expect(t, mt_ok && .Interface in get_symbol(&pb, mt_target).flags, "type-only import resolves to interface")

	// 2. `export default defVal` (ident expr) resolves to `defVal`.
	di_atom, _ := str.interner_lookup(&pb.interner, "defImport")
	di_target, di_ok := resolve_alias(&pb, resolve_name(&pb, f_main.id, f_main.prog.id, di_atom, SYMBOL_VALUE_MASK))
	testing.expect(t, di_ok && di_target != SYMBOL_ID_NONE, "default ident export resolved")
	testing.expect_value(t, str.interner_str(&pb.interner, get_symbol(&pb, di_target).name), "defVal")

	// 3. Shorthand ambient module `declare module "*.svg";` registered cleanly.
	testing.expect(t, get_ambient_module(&pb, "*.svg") != SYMBOL_ID_NONE, "shorthand ambient module registered")

	// 4. `var hoisted` hoisted out of `if` block into enclosing function scope.
	h_refs := make([dynamic]syntax.Node_Id, 0, 2, context.allocator)
	defer delete(h_refs)
	find_ident_ref_nodes(fm, "hoisted", &h_refs)
	testing.expect_value(t, len(h_refs), 1)
	h_atom, _ := str.interner_lookup(&pb.interner, "hoisted")
	h_sym := resolve_name(&pb, f_main.id, h_refs[0], h_atom, SYMBOL_VALUE_MASK)
	testing.expect(t, h_sym != SYMBOL_ID_NONE && .Function_Scoped_Variable in get_symbol(&pb, h_sym).flags, "var hoisted to function scope")

	// 5. Code after `try { return r; } finally { ... }` is Unreachable.
	r_refs := make([dynamic]syntax.Node_Id, 0, 4, context.allocator)
	defer delete(r_refs)
	find_ident_ref_nodes(fm, "r", &r_refs)
	testing.expect_value(t, len(r_refs), 2)
	testing.expect(t, .Unreachable in fm.flow_nodes[fm.node_flow[r_refs[1]]].flags, "post try-return-finally is Unreachable")

	// 6. `Ts_Type_Literal` members bound (`a` readonly, `b` optional).
	found_type_lit := false
	for n, idx in fm.nodes {
		if tl, ok := n.(^ast.Ts_Type_Literal); ok && tl != nil {
			tl_sym := get_symbol(&pb, fm.node_symbol[idx])
			testing.expect(t, tl_sym != nil && .Type_Literal in tl_sym.flags, "Ts_Type_Literal symbol")
			a_atom, _ := str.interner_lookup(&pb.interner, "a")
			b_atom, _ := str.interner_lookup(&pb.interner, "b")
			a_id, ok_a := symbol_table_pool_get(&pb.tables, tl_sym.members, a_atom)
			b_id, ok_b := symbol_table_pool_get(&pb.tables, tl_sym.members, b_atom)
			testing.expect(t, ok_a && .Readonly in get_symbol(&pb, a_id).flags, "type literal readonly prop a")
			testing.expect(t, ok_b && .Optional in get_symbol(&pb, b_id).flags, "type literal optional prop b")
			found_type_lit = true
		}
	}
	testing.expect(t, found_type_lit, "found Ts_Type_Literal")
}

// =============================================================================
// 7. Pre-Reservation, Scratch Flow_Builder Reuse & Arena Options
// =============================================================================

@(test)
test_program_binder_reserve_bounds_and_behavior :: proc(t: ^testing.T) {
	// Nil binder is a safe no-op.
	testing.expect(t, program_binder_reserve(nil, 100, 10_000, 50) == nil, "nil pb reserve")

	pa: arena.Arena
	testing.expect(t, arena.init(&pa) == nil, "parse arena")
	defer arena.destroy(&pa)

	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == nil, "bag init")
	defer diag.bag_destroy(&bag)

	// 1. Zero / negative reserve is a no-op, followed by normal reserve.
	pb: Program_Binder
	testing.expect(t, program_binder_init(&pb, &bag, context.allocator) == nil, "pb init")
	defer program_binder_destroy(&pb)

	testing.expect(t, program_binder_reserve(&pb, 0, 0, 0) == nil, "zero reserve")
	testing.expect(t, program_binder_reserve(&pb, -5, -100, -10) == nil, "negative reserve")
	testing.expect_value(t, len(pb.module_edges.slots), 0)

	testing.expect(t, program_binder_reserve(&pb, 32, 16_000, 40) == nil, "normal reserve")
	testing.expect(t, cap(pb.files) >= 32, "files reserved")
	testing.expect(t, cap(pb.symbols) >= 2000, "symbols reserved")
	testing.expect(t, cap(pb.tables.tables) >= 666, "tables reserved")
	testing.expect(t, len(pb.module_edges.slots) >= 128, "module_edges reserved to power of 2 >= 80")
	g_tbl := symbol_table_pool_table(&pb.tables, pb.globals)
	testing.expect(t, g_tbl != nil && cap(g_tbl.entries) >= 512 && len(g_tbl.buckets) >= 512, "globals pre-reserved")

	// Verify binding, edges, and linking work identically after pre-reservation.
	f1 := parse_and_add(t, &pb, &pa, sp.Source_Id(1), "a.ts", `export const aVal = 42;`, source.descriptor_ts(.Module))
	f2 := parse_and_add(t, &pb, &pa, sp.Source_Id(2), "b.ts", `import { aVal } from "./a"; export const bVal = aVal;`, source.descriptor_ts(.Module))
	_ = parse_and_add(t, &pb, &pa, sp.Source_Id(3), "g.d.ts", `declare const GlobalFlag: boolean;`, source.descriptor_dts(.Script))
	testing.expect(t, program_binder_set_module_edge(&pb, f2.id, "./a", f1.id) == nil, "set edge")
	testing.expect(t, program_binder_link(&pb) == nil, "link after reserve")
	testing.expect_value(t, bag.error_count, u32(0))

	gf_atom, ok_gf := str.interner_lookup(&pb.interner, "GlobalFlag")
	testing.expect(t, ok_gf, "GlobalFlag interned")
	gf_sym, has_gf := symbol_table_pool_get(&pb.tables, pb.globals, gf_atom)
	testing.expect(t, has_gf && gf_sym != SYMBOL_ID_NONE, "GlobalFlag present in pre-reserved globals")

	av_atom, _ := str.interner_lookup(&pb.interner, "aVal")
	av_alias := resolve_name(&pb, f2.id, f2.prog.id, av_atom, SYMBOL_VALUE_MASK)
	av_target, av_ok := resolve_alias(&pb, av_alias)
	testing.expect(t, av_ok && av_target != SYMBOL_ID_NONE, "imported alias resolved with pre-reserved edge map")

	// 2. Huge inputs must be strictly capped so they do not OOM or over-allocate.
	pb_huge: Program_Binder
	testing.expect(t, program_binder_init(&pb_huge, nil, context.allocator) == nil, "pb_huge init")
	defer program_binder_destroy(&pb_huge)

	testing.expect(t, program_binder_reserve(&pb_huge, 50_000_000, 1_000_000_000, 10_000_000) == nil, "huge reserve capped")
	testing.expect(t, cap(pb_huge.files) >= 1_000_000 && cap(pb_huge.files) <= 2_000_000, "files cap bounded")
	testing.expect(t, cap(pb_huge.symbols) >= 2_000_000 && cap(pb_huge.symbols) <= 4_000_000, "symbols cap bounded")
	testing.expect(t, cap(pb_huge.tables.tables) >= 1_000_000 && cap(pb_huge.tables.tables) <= 2_000_000, "tables cap bounded")
	testing.expect_value(t, len(pb_huge.module_edges.slots), 1_048_576)
}

@(test)
test_reusable_scratch_flow_builder_no_cross_file_leakage :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect(t, arena.init(&pa) == nil, "parse arena")
	defer arena.destroy(&pa)

	pb: Program_Binder
	testing.expect(t, program_binder_init(&pb, nil, context.allocator) == nil, "pb init")
	defer program_binder_destroy(&pb)

	testing.expect(t, !pb.has_scratch_fb, "scratch_fb lazily initialized")

	// File 1: Rich CFG with branches, loops, labeled break/continue, switch, try/catch/finally (Reduce_Label), unreachable.
	f1 := parse_and_add(t, &pb, &pa, sp.Source_Id(1), "complex.ts", `
		function complexCfg(x: string | number | null, items: number[]) {
			outer: for (let i = 0; i < items.length; i++) {
				if (typeof x === "string") {
					continue outer;
				}
				switch (i) {
					case 0:
					case 1:
						break outer;
					default:
						x = i;
				}
			}
			try {
				x = "assigned";
			} catch (e) {
				use(x);
			} finally {
				use(x);
			}
			return x;
			const dead = x;
		}
	`, source.descriptor_ts(.Script))

	testing.expect(t, pb.has_scratch_fb, "scratch_fb initialized after first file")
	cap_nodes_after_f1 := cap(pb.scratch_fb.nodes)
	cap_links_after_f1 := cap(pb.scratch_fb.edge_links)

	res1 := get_file(&pb, f1.id)
	f1_nodes_len := len(res1.flow_nodes)
	f1_edges_len := len(res1.flow_edges)
	f1_reduces_len := len(res1.reduce_labels)
	testing.expect(t, f1_nodes_len > 10, "complex file built rich flow_nodes")
	testing.expect(t, f1_edges_len > 0, "complex file built flow_edges")
	testing.expect(t, f1_reduces_len > 0, "complex file built reduce_labels")

	// File 2: Simple file with no branches, loops, labels, or try/finally.
	f2 := parse_and_add(t, &pb, &pa, sp.Source_Id(2), "simple.ts", `
		const answer = 42;
		const copy = answer;
	`, source.descriptor_ts(.Script))

	res2 := get_file(&pb, f2.id)
	testing.expect_value(t, len(res2.flow_edges), 0)
	testing.expect_value(t, len(res2.reduce_labels), 0)
	testing.expect(t, len(res2.flow_nodes) < f1_nodes_len, "simple file did not inherit complex flow nodes")
	testing.expect_value(t, res2.flow_nodes[1].flags, Flow_Flags{.Unreachable})

	// Verify scratch capacity was retained and no active_labels leaked.
	testing.expect(t, cap(pb.scratch_fb.nodes) >= cap_nodes_after_f1, "scratch nodes cap retained")
	testing.expect(t, cap(pb.scratch_fb.edge_links) >= cap_links_after_f1, "scratch links cap retained")
	testing.expect_value(t, len(pb.scratch_fb.active_labels), 0)

	// File 3: Another labeled loop + try/finally using the exact same label name `outer`.
	f3 := parse_and_add(t, &pb, &pa, sp.Source_Id(3), "reuse_labels.ts", `
		function secondLabeled(cond: boolean, v: number) {
			outer: while (cond) {
				if (v > 0) break outer;
			}
			try {
				v = 2;
			} finally {
				use(v);
			}
			return v;
		}
	`, source.descriptor_ts(.Script))

	res3 := get_file(&pb, f3.id)
	testing.expect(t, len(res3.flow_nodes) > 4, "file 3 built its own flow nodes")
	testing.expect(t, len(res3.flow_edges) > 0, "file 3 built its own flow edges")
	testing.expect(t, len(res3.reduce_labels) > 0, "file 3 built its own reduce_labels")

	// File 1 finalized slices must remain completely intact after Files 2 and 3.
	res1_after := get_file(&pb, f1.id)
	testing.expect_value(t, len(res1_after.flow_nodes), f1_nodes_len)
	testing.expect_value(t, len(res1_after.flow_edges), f1_edges_len)
	testing.expect_value(t, len(res1_after.reduce_labels), f1_reduces_len)
}

@(test)
test_program_binder_options_huge_pages_and_commit_size :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect(t, arena.init(&pa) == nil, "parse arena")
	defer arena.destroy(&pa)

	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == nil, "bag init")
	defer diag.bag_destroy(&bag)

	pb: Program_Binder
	opts := Program_Binder_Options{
		reserve_size      = 4 * mem.Megabyte,
		commit_size       = 2 * mem.Megabyte,
		advise_huge_pages = true,
	}
	testing.expect(t, program_binder_init(&pb, &bag, context.allocator, opts) == nil, "pb init with opts")
	defer program_binder_destroy(&pb)

	testing.expect(t, pb.arena.advise_huge_pages, "advise_huge_pages plumbed to arena")
	testing.expect_value(t, pb.arena.default_commit_size, uint(2 * mem.Megabyte))

	f := parse_and_add(t, &pb, &pa, sp.Source_Id(1), "opts.ts", `
		export interface Config { enabled: boolean; }
		export function makeConfig(): Config { return { enabled: true }; }
	`, source.descriptor_ts(.Module))
	testing.expect(t, program_binder_link(&pb) == nil, "link with opts")
	testing.expect_value(t, bag.error_count, u32(0))

	cfg_atom, ok := str.interner_lookup(&pb.interner, "Config")
	testing.expect(t, ok, "Config interned")
	cfg_sym, amb := resolve_module_export(&pb, f.id, cfg_atom)
	testing.expect(t, !amb && cfg_sym != SYMBOL_ID_NONE, "Config exported cleanly")
}

@(private = "file")
_reference_resolve_name_parents :: proc(
	pb: ^Program_Binder,
	file_id: File_Id,
	node_id: syntax.Node_Id,
	name: str.Atom,
	meaning: Check_Symbol_Flags,
) -> Symbol_Id {
	if pb == nil || name == str.ATOM_EMPTY || name == str.ATOM_NONE {
		return SYMBOL_ID_NONE
	}
	f := get_file(pb, file_id)
	if f != nil && node_id != syntax.NODE_ID_NONE && int(node_id) < len(f.parents) {
		cur := node_id
		prev_child := syntax.NODE_ID_NONE
		for cur != syntax.NODE_ID_NONE && int(cur) < len(f.parents) {
			allow_locals := true
			if cond_node, is_cond := f.nodes[cur].(^ast.Ts_Conditional_Type); is_cond && cond_node != nil {
				// TS spec: `infer` locals on a conditional type are in scope ONLY in `extends_type` and `true_type`.
				allow_locals = prev_child != syntax.NODE_ID_NONE && int(prev_child) < len(f.nodes) && (
					f.nodes[prev_child] == ast.ts_type_to_node(cond_node.extends_type) ||
					f.nodes[prev_child] == ast.ts_type_to_node(cond_node.true_type)
				)
			}
			if allow_locals {
				if locals_id := f.node_locals[cur]; locals_id != SYMBOL_TABLE_ID_NONE {
					if sym_id, ok := symbol_table_pool_get(&pb.tables, locals_id, name); ok {
						canon := get_canonical_symbol(pb, sym_id)
						if sym := get_symbol(pb, canon); sym != nil && _ref_matches_meaning(sym, meaning) {
							return canon
						}
					}
				}
			}
			// Named function expressions bind their own name in an intermediate lexical wrapper
			// scope on `fn.name.id` between `fn.id` and `f.parents[fn.id]` (ECMA-262 §15.2.5).
			if fn_node, is_fn := f.nodes[cur].(^ast.Function_Node); is_fn && fn_node != nil && fn_node.name != nil {
				if int(fn_node.name.id) < len(f.node_locals) {
					if name_locals := f.node_locals[fn_node.name.id]; name_locals != SYMBOL_TABLE_ID_NONE {
						if sym_id, ok := symbol_table_pool_get(&pb.tables, name_locals, name); ok {
							canon := get_canonical_symbol(pb, sym_id)
							if sym := get_symbol(pb, canon); sym != nil && _ref_matches_meaning(sym, meaning) {
								return canon
							}
						}
					}
				}
			}
			if cur_sym_id := f.node_symbol[cur]; cur_sym_id != SYMBOL_ID_NONE {
				#partial switch _ in f.nodes[cur] {
				case ^ast.Program, ^ast.Ts_Module_Declaration:
					canon_cont := get_canonical_symbol(pb, cur_sym_id)
					if cont := get_symbol(pb, canon_cont); cont != nil && cont.exports != SYMBOL_TABLE_ID_NONE {
						if sym_id, ok := symbol_table_pool_get(&pb.tables, cont.exports, name); ok {
							canon := get_canonical_symbol(pb, sym_id)
							if sym := get_symbol(pb, canon); sym != nil && _ref_matches_meaning(sym, meaning) {
								return canon
							}
						}
					}
				}
			}
			next_parent := f.parents[cur]
			if next_parent != syntax.NODE_ID_NONE && int(next_parent) < len(f.nodes) {
				if pfn, is_pfn := f.nodes[next_parent].(^ast.Function_Node); is_pfn && pfn != nil && pfn.name != nil && pfn.name.id == cur && f.node_locals[cur] != SYMBOL_TABLE_ID_NONE {
					next_parent = f.parents[next_parent]
				}
			}
			prev_child = cur
			cur = next_parent
		}
	}
	if sym_id, ok := symbol_table_pool_get(&pb.tables, pb.globals, name); ok {
		canon := get_canonical_symbol(pb, sym_id)
		if sym := get_symbol(pb, canon); sym != nil && _ref_matches_meaning(sym, meaning) {
			return canon
		}
	}
	return SYMBOL_ID_NONE
}

@(private = "file")
_ref_matches_meaning :: proc(sym: ^Check_Symbol, meaning: Check_Symbol_Flags) -> bool {
	if (sym.flags & meaning) != {} {
		return true
	}
	if .Alias in sym.flags {
		if symbol_is_type_only_alias(sym) {
			return (meaning & Check_Symbol_Flags{.Interface, .Type_Alias, .Type_Parameter, .Type_Literal, .Namespace_Module, .Alias}) != {}
		}
		return (meaning & (SYMBOL_VALUE_MASK | SYMBOL_TYPE_MASK | SYMBOL_NAMESPACE_MASK | {.Alias})) != {}
	}
	return false
}

@(test)
test_resolve_name_compressed_scope_equivalence :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect(t, arena.init(&pa) == nil, "parse arena")
	defer arena.destroy(&pa)

	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == nil, "bag init")
	defer diag.bag_destroy(&bag)

	pb: Program_Binder
	testing.expect(t, program_binder_init(&pb, &bag, context.allocator) == nil, "pb init")
	defer program_binder_destroy(&pb)

	_ = parse_and_add(t, &pb, &pa, sp.Source_Id(1), "globals.d.ts", `
		declare const globalVal: number;
		interface GlobalType { g: string; }
	`, source.descriptor_dts(.Script))

	src := `
		export const topExp = 1;
		const topLocal = 2;
		type Alias<T> = T extends Array<infer U> ? { [K in keyof U]: U[K] } : never;
		interface Iface<A> {
			method<B>(p: A): B;
			<C>(c: C): A;
			new <D>(d: D): A;
		}
		type FnTy = <E>(x: E) => E;
		type CtorTy = new <F>(x: F) => F;
		class Box<T> {
			static { const sb = 1; }
			value: T;
			run<M>(arg: M): T {
				{
					// empty intermediate block
					{
						const inner = arg;
						if (inner) {
							for (let i = 0; i < 1; i++) {
								for (const k of [1, 2]) {
									switch (k) {
										case 1: {
											try {
												const tr = k;
												const fn = (a: number) => a + tr + i + topLocal + topExp + globalVal;
												fn(1);
											} catch (err) {
												const ce = err;
												void ce;
											}
										}
									}
								}
							}
						}
					}
				}
				return this.value;
			}
		}
		namespace NS.Sub {
			export const nsVal = 42;
			export interface NsType { x: number; }
			const nsPriv = nsVal;
			void nsPriv;
		}
		export default function (anonParam: number) {
			const fexpr = function namedExpr(p: number) { return p + anonParam; };
			return fexpr(1);
		}
	`
	tf := parse_and_add(t, &pb, &pa, sp.Source_Id(2), "complex.ts", src, source.descriptor_ts(.Module))
	testing.expect(t, program_binder_link(&pb) == nil, "link")

	f := get_file(&pb, tf.id)
	testing.expect(t, f != nil, "file")
	names := []string{
		"globalVal", "GlobalType", "topExp", "topLocal", "Alias", "T", "U", "K",
		"Iface", "A", "B", "C", "D", "E", "F", "Box", "M", "sb", "inner", "i",
		"k", "tr", "fn", "err", "ce", "NS", "Sub", "nsVal", "NsType", "nsPriv",
		"anonParam", "fexpr", "namedExpr", "p", "missing",
	}
	meanings := []Check_Symbol_Flags{
		SYMBOL_ALL_MASK,
		SYMBOL_VALUE_MASK | {.Alias},
		SYMBOL_TYPE_MASK | {.Alias},
		SYMBOL_NAMESPACE_MASK | {.Alias},
	}

	for nid in 0 ..< len(f.nodes) {
		if f.nodes[nid] == nil {
			continue
		}
		node_id := syntax.Node_Id(nid)
		for nm in names {
			atom, ok := str.interner_lookup(&pb.interner, nm)
			if !ok {
				continue
			}
			for m in meanings {
				got := resolve_name(&pb, tf.id, node_id, atom, m)
				want := _reference_resolve_name_parents(&pb, tf.id, node_id, atom, m)
				if got != want {
					log.errorf("resolve_name mismatch at node %d name=%s meaning=%v: got=%d want=%d", nid, nm, m, got, want)
					testing.fail_now(t)
				}
			}
		}
	}
}

@(test)
test_cyclic_import_equals_and_export_star_no_stack_overflow :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect(t, arena.init(&pa) == nil, "parse arena")
	defer arena.destroy(&pa)

	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == nil, "bag init")
	defer diag.bag_destroy(&bag)

	pb: Program_Binder
	testing.expect(t, program_binder_init(&pb, &bag, context.allocator) == nil, "pb init")
	defer program_binder_destroy(&pb)

	// 1. Self-referential and mutually-referential `import A = A.B;` (P0-1 trigger A).
	f_ie := parse_and_add(t, &pb, &pa, sp.Source_Id(1), "cyclic_ie.ts", `
		import A = A.B;
		import C = D.X;
		import D = C.Y;
	`, source.descriptor_ts(.Script))

	// 2. Circular `export * from "./b"` + `export { x } from "./a"` (P0-1 trigger B).
	f_a := parse_and_add(t, &pb, &pa, sp.Source_Id(2), "a.ts", `
		export * from "./b";
	`, source.descriptor_ts(.Module))
	f_b := parse_and_add(t, &pb, &pa, sp.Source_Id(3), "b.ts", `
		export { x } from "./a";
	`, source.descriptor_ts(.Module))
	f_c := parse_and_add(t, &pb, &pa, sp.Source_Id(4), "c.ts", `
		import { x } from "./a";
		export const y = x;
	`, source.descriptor_ts(.Module))

	// 3. Diamond `export *` via two distinct re-export aliases to the same leaf must NOT be ambiguous.
	f_leaf := parse_and_add(t, &pb, &pa, sp.Source_Id(5), "leaf.ts", `
		export const sharedVal = 42;
	`, source.descriptor_ts(.Module))
	f_left := parse_and_add(t, &pb, &pa, sp.Source_Id(6), "left.ts", `
		export { sharedVal } from "./leaf";
	`, source.descriptor_ts(.Module))
	f_right := parse_and_add(t, &pb, &pa, sp.Source_Id(7), "right.ts", `
		export { sharedVal } from "./leaf";
	`, source.descriptor_ts(.Module))
	f_diam := parse_and_add(t, &pb, &pa, sp.Source_Id(8), "diam.ts", `
		export * from "./left";
		export * from "./right";
	`, source.descriptor_ts(.Module))

	testing.expect(t, program_binder_set_module_edge(&pb, f_a.id, "./b", f_b.id) == nil, "edge a->b")
	testing.expect(t, program_binder_set_module_edge(&pb, f_b.id, "./a", f_a.id) == nil, "edge b->a")
	testing.expect(t, program_binder_set_module_edge(&pb, f_c.id, "./a", f_a.id) == nil, "edge c->a")
	testing.expect(t, program_binder_set_module_edge(&pb, f_left.id, "./leaf", f_leaf.id) == nil, "edge left->leaf")
	testing.expect(t, program_binder_set_module_edge(&pb, f_right.id, "./leaf", f_leaf.id) == nil, "edge right->leaf")
	testing.expect(t, program_binder_set_module_edge(&pb, f_diam.id, "./left", f_left.id) == nil, "edge diam->left")
	testing.expect(t, program_binder_set_module_edge(&pb, f_diam.id, "./right", f_right.id) == nil, "edge diam->right")
	testing.expect(t, program_binder_link(&pb) == nil, "link")

	// Trigger A: `import A = A.B;`, `import C = D.X; import D = C.Y;` terminate cleanly as unresolved aliases.
	for name in ([?]string{"A", "C", "D"}) {
		atom, ok := str.interner_lookup(&pb.interner, name)
		testing.expect(t, ok, "interned cyclic import-equals name")
		sym := resolve_name(&pb, f_ie.id, f_ie.prog.id, atom, SYMBOL_ALL_MASK)
		testing.expect(t, sym != SYMBOL_ID_NONE, "cyclic import-equals symbol exists")
		target, resolved := resolve_alias(&pb, sym)
		testing.expect(t, !resolved, "cyclic import-equals must not resolve")
		testing.expect_value(t, target, SYMBOL_ID_NONE)
	}

	// Trigger B: circular `export * from "./b"` + `export { x } from "./a"` terminates cleanly.
	x_atom, x_ok := str.interner_lookup(&pb.interner, "x")
	testing.expect(t, x_ok, "interned x")
	exp_a, amb_a := resolve_module_export(&pb, f_a.id, x_atom)
	testing.expect(t, !amb_a, "circular export* is not ambiguous")
	// Even if `exp_a` points to `b`'s re-export alias, resolving that alias must terminate cleanly.
	if exp_a != SYMBOL_ID_NONE {
		target, res_ok := resolve_alias(&pb, exp_a)
		testing.expect(t, !res_ok, "circular re-export alias must not resolve")
		testing.expect_value(t, target, SYMBOL_ID_NONE)
	}
	imp_c := resolve_name(&pb, f_c.id, f_c.prog.id, x_atom, SYMBOL_ALL_MASK)
	testing.expect(t, imp_c != SYMBOL_ID_NONE, "import x symbol exists in c.ts")
	c_target, c_ok := resolve_alias(&pb, imp_c)
	testing.expect(t, !c_ok, "import of circular export*+re-export must terminate cleanly")
	testing.expect_value(t, c_target, SYMBOL_ID_NONE)

	// Diamond `export *` across two re-export aliases to the same leaf resolves without ambiguity.
	sv_atom, sv_ok := str.interner_lookup(&pb.interner, "sharedVal")
	testing.expect(t, sv_ok, "interned sharedVal")
	diam_sym, diam_amb := resolve_module_export(&pb, f_diam.id, sv_atom)
	testing.expect(t, !diam_amb, "diamond export* to same leaf is not ambiguous")
	testing.expect(t, diam_sym != SYMBOL_ID_NONE, "diamond export* finds symbol")
	diam_target, diam_res := resolve_alias(&pb, diam_sym)
	testing.expect(t, diam_res && diam_target != SYMBOL_ID_NONE, "diamond target resolves to leaf")
	leaf_sym, leaf_amb := resolve_module_export(&pb, f_leaf.id, sv_atom)
	testing.expect(t, !leaf_amb && diam_target == leaf_sym, "diamond resolves to exact leaf symbol")
}

@(test)
test_ambient_declare_module_export_star_materialization :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect(t, arena.init(&pa) == nil, "parse arena")
	defer arena.destroy(&pa)

	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == nil, "bag init")
	defer diag.bag_destroy(&bag)

	pb: Program_Binder
	testing.expect(t, program_binder_init(&pb, &bag, context.allocator) == nil, "pb init")
	defer program_binder_destroy(&pb)

	// Physical target modules (including nested file-level `export *` and `export default`).
	f_leaf := parse_and_add(t, &pb, &pa, sp.Source_Id(1), "leaf.d.ts", `
		export function sequence(...handlers: unknown[]): unknown;
		export default function hiddenLeafDefault(): void;
	`, source.descriptor_dts(.Module))
	f_virtual := parse_and_add(t, &pb, &pa, sp.Source_Id(2), "virtual.d.ts", `
		export function defineMiddleware(fn: unknown): unknown;
		export interface MiddlewareContext { url: string; }
		export * from "./leaf";
		export default function hiddenVirtualDefault(): void;
	`, source.descriptor_dts(.Module))
	f_impl := parse_and_add(t, &pb, &pa, sp.Source_Id(3), "impl.d.ts", `
		export const implValue: number;
		export const overridden: string;
	`, source.descriptor_dts(.Module))

	// Ambient script declaring ambient->ambient (including reverse declaration order transitive chain),
	// ambient->physical (`facade-pkg` -> `./impl`, `astro:middleware` -> `./virtual`), explicit override
	// precedence, and mutual/self cycle guards.
	f_amb := parse_and_add(t, &pb, &pa, sp.Source_Id(4), "ambient.d.ts", `
		declare module "chain-top" {
			export * from "chain-mid";
		}
		declare module "chain-mid" {
			export * from "core-pkg";
		}
		declare module "core-pkg" {
			export interface CoreWidget { id: string; }
			export function makeWidget(id: string): CoreWidget;
			export default function coreDefault(): void;
		}
		declare module "facade-pkg" {
			export const overridden: boolean;
			export * from "./impl";
		}
		declare module "astro:middleware" {
			export * from "./virtual";
		}
		declare module "cyc-a" {
			export const fromA: number;
			export * from "cyc-b";
			export * from "cyc-a";
		}
		declare module "cyc-b" {
			export const fromB: string;
			export * from "cyc-a";
		}
	`, source.descriptor_dts(.Script))

	// External module `.d.ts` containing a `declare module` star-export: ambient star-exports MUST NOT
	// leak into the containing file's own module exports.
	f_ext := parse_and_add(t, &pb, &pa, sp.Source_Id(5), "ext_holder.d.ts", `
		export const ownExport: number;
		declare module "ext-facade" {
			export * from "core-pkg";
		}
	`, source.descriptor_dts(.Module))

	testing.expect(t, program_binder_set_module_edge(&pb, f_virtual.id, "./leaf", f_leaf.id) == nil, "edge virtual->leaf")
	testing.expect(t, program_binder_set_module_edge(&pb, f_amb.id, "./virtual", f_virtual.id) == nil, "edge amb->virtual")
	testing.expect(t, program_binder_set_module_edge(&pb, f_amb.id, "./impl", f_impl.id) == nil, "edge amb->impl")
	testing.expect(t, program_binder_link(&pb) == nil, "link")
	testing.expect_value(t, bag.error_count, u32(0))

	// 1. Transitive ambient->ambient (`chain-top` -> `chain-mid` -> `core-pkg`), excluding `default`.
	chain_top := get_ambient_module(&pb, "chain-top")
	testing.expect(t, chain_top != SYMBOL_ID_NONE, "chain-top ambient module registered")
	ct_sym := get_symbol(&pb, chain_top)
	testing.expect(t, ct_sym != nil && ct_sym.exports != SYMBOL_TABLE_ID_NONE)
	mw_atom, has_mw := str.interner_lookup(&pb.interner, "makeWidget")
	cw_atom, has_cw := str.interner_lookup(&pb.interner, "CoreWidget")
	testing.expect(t, has_mw && has_cw)
	_, got_mw := symbol_table_pool_get(&pb.tables, ct_sym.exports, mw_atom)
	_, got_cw := symbol_table_pool_get(&pb.tables, ct_sym.exports, cw_atom)
	_, got_def := symbol_table_pool_get(&pb.tables, ct_sym.exports, str.ATOM_DEFAULT)
	testing.expect(t, got_mw, "chain-top materializes makeWidget")
	testing.expect(t, got_cw, "chain-top materializes CoreWidget")
	testing.expect(t, !got_def, "export * must not materialize default export")

	// 2. Ambient->physical (`facade-pkg` -> `./impl`) with explicit export precedence.
	facade_id := get_ambient_module(&pb, "facade-pkg")
	facade_sym := get_symbol(&pb, facade_id)
	testing.expect(t, facade_sym != nil && facade_sym.exports != SYMBOL_TABLE_ID_NONE)
	iv_atom, _ := str.interner_lookup(&pb.interner, "implValue")
	ov_atom, _ := str.interner_lookup(&pb.interner, "overridden")
	_, has_iv := symbol_table_pool_get(&pb.tables, facade_sym.exports, iv_atom)
	ov_sym_id, has_ov := symbol_table_pool_get(&pb.tables, facade_sym.exports, ov_atom)
	testing.expect(t, has_iv, "facade-pkg materializes implValue from ./impl")
	testing.expect(t, has_ov, "facade-pkg keeps explicit overridden")
	ov_sym := get_symbol(&pb, get_canonical_symbol(&pb, ov_sym_id))
	testing.expect(t, ov_sym != nil && symbol_has_decls(ov_sym) && ov_sym.first_decl.file == f_amb.id, "explicit export in facade-pkg must not be overwritten by export *")

	// 3. Ambient->physical->physical (`astro:middleware` -> `./virtual` -> `./leaf`), excluding `default`.
	astro_mw := get_ambient_module(&pb, "astro:middleware")
	amw_sym := get_symbol(&pb, astro_mw)
	testing.expect(t, amw_sym != nil && amw_sym.exports != SYMBOL_TABLE_ID_NONE)
	dm_atom, _ := str.interner_lookup(&pb.interner, "defineMiddleware")
	mc_atom, _ := str.interner_lookup(&pb.interner, "MiddlewareContext")
	seq_atom, _ := str.interner_lookup(&pb.interner, "sequence")
	_, got_dm := symbol_table_pool_get(&pb.tables, amw_sym.exports, dm_atom)
	_, got_mc := symbol_table_pool_get(&pb.tables, amw_sym.exports, mc_atom)
	_, got_seq := symbol_table_pool_get(&pb.tables, amw_sym.exports, seq_atom)
	_, got_amw_def := symbol_table_pool_get(&pb.tables, amw_sym.exports, str.ATOM_DEFAULT)
	testing.expect(t, got_dm, "astro:middleware materializes defineMiddleware")
	testing.expect(t, got_mc, "astro:middleware materializes MiddlewareContext")
	testing.expect(t, got_seq, "astro:middleware materializes transitive sequence from ./leaf")
	testing.expect(t, !got_amw_def, "astro:middleware must not materialize default")

	// 4. Cyclic ambient star-exports terminate cleanly and expose each other's exports.
	cyc_a := get_symbol(&pb, get_ambient_module(&pb, "cyc-a"))
	cyc_b := get_symbol(&pb, get_ambient_module(&pb, "cyc-b"))
	testing.expect(t, cyc_a != nil && cyc_b != nil)
	fa_atom, _ := str.interner_lookup(&pb.interner, "fromA")
	fb_atom, _ := str.interner_lookup(&pb.interner, "fromB")
	_, a_has_b := symbol_table_pool_get(&pb.tables, cyc_a.exports, fb_atom)
	_, b_has_a := symbol_table_pool_get(&pb.tables, cyc_b.exports, fa_atom)
	testing.expect(t, a_has_b && b_has_a, "cyclic ambient modules materialize safely without infinite loop")

	// 5. Ambient star-export inside external module does not leak into containing file's exports.
	leaked, leaked_amb := resolve_module_export(&pb, f_ext.id, mw_atom)
	testing.expect(t, !leaked_amb && leaked == SYMBOL_ID_NONE, "ambient declare module export* must not leak onto file module")
}

@(test)
test_namespace_merge_order_ts2434 :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect(t, arena.init(&pa) == nil, "parse arena")
	defer arena.destroy(&pa)

	// 1. Valid orderings, type-only namespaces before class/function, and ambient namespaces emit 0 errors.
	{
		bag: diag.Diag_Bag
		testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == nil, "bag init")
		defer diag.bag_destroy(&bag)

		pb: Program_Binder
		testing.expect(t, program_binder_init(&pb, &bag, context.allocator) == nil, "pb init")
		defer program_binder_destroy(&pb)

		_ = parse_and_add(t, &pb, &pa, sp.Source_Id(1), "valid.ts", `
			export function okFn(x: string): string { return x; }
			export namespace okFn { export const prefix = "["; }

			export class OkCls { name = ""; }
			export namespace OkCls { export const tag = "v1"; }

			export namespace TypeOnlyFirst { export interface Label { title: string; } }
			export class TypeOnlyFirst { label?: TypeOnlyFirst.Label; }

			export declare namespace AmbientFirst { export const tag: string; }
			export class AmbientFirst {}

			export function overloaded(x: number): number;
			export function overloaded(x: number): number { return x; }
			export namespace overloaded { export const version = 1; }
		`, source.descriptor_ts(.Module))
		testing.expect(t, program_binder_link(&pb) == nil, "link valid")
		testing.expect_value(t, bag.error_count, u32(0))
	}

	// 2. Instantiated namespace before merged function or class emits DIAG_T_INVALID_NAMESPACE.
	{
		bag: diag.Diag_Bag
		testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == nil, "bag init")
		defer diag.bag_destroy(&bag)

		pb: Program_Binder
		testing.expect(t, program_binder_init(&pb, &bag, context.allocator) == nil, "pb init")
		defer program_binder_destroy(&pb)

		_ = parse_and_add(t, &pb, &pa, sp.Source_Id(2), "invalid_order.ts", `
			export namespace greet { export const prefix = "Hi "; }
			export function greet(name: string): string { return greet.prefix + name; }

			export namespace Album { export const tag = "a"; }
			export class Album { name = ""; }
		`, source.descriptor_ts(.Module))
		testing.expect(t, program_binder_link(&pb) == nil, "link invalid")
		invalid_ns_count := 0
		for d in bag.items {
			if d.code == diag.DIAG_T_INVALID_NAMESPACE {
				invalid_ns_count += 1
			}
		}
		testing.expect_value(t, invalid_ns_count, 2)
	}

	// 3. Cross-file script merge of non-ambient instantiated namespace and class emits DIAG_T_INVALID_NAMESPACE.
	{
		bag: diag.Diag_Bag
		testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == nil, "bag init")
		defer diag.bag_destroy(&bag)

		pb: Program_Binder
		testing.expect(t, program_binder_init(&pb, &bag, context.allocator) == nil, "pb init")
		defer program_binder_destroy(&pb)

		_ = parse_and_add(t, &pb, &pa, sp.Source_Id(3), "a.ts", `
			class CrossFile { x = 1; }
		`, source.descriptor_ts(.Script))
		_ = parse_and_add(t, &pb, &pa, sp.Source_Id(4), "b.ts", `
			namespace CrossFile { export const y = 2; }
		`, source.descriptor_ts(.Script))
		testing.expect(t, program_binder_link(&pb) == nil, "link cross-file")
		invalid_ns_count := 0
		for d in bag.items {
			if d.code == diag.DIAG_T_INVALID_NAMESPACE {
				invalid_ns_count += 1
			}
		}
		testing.expect_value(t, invalid_ns_count, 1)
	}
}

@(test)
test_transitive_type_only_export_alias_propagation :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect(t, arena.init(&pa) == nil, "parse arena")
	defer arena.destroy(&pa)

	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == nil, "bag init")
	defer diag.bag_destroy(&bag)

	pb: Program_Binder
	testing.expect(t, program_binder_init(&pb, &bag, context.allocator) == nil, "pb init")
	defer program_binder_destroy(&pb)

	f_model := parse_and_add(t, &pb, &pa, sp.Source_Id(1), "model.ts", `
		export class User { name = ""; }
		export class Admin { role = "root"; }
	`, source.descriptor_ts(.Module))
	f_reexp := parse_and_add(t, &pb, &pa, sp.Source_Id(2), "reexp.ts", `
		export type { User } from "./model";
		export { Admin } from "./model";
	`, source.descriptor_ts(.Module))
	f_mid := parse_and_add(t, &pb, &pa, sp.Source_Id(3), "mid.ts", `
		export { User, Admin } from "./reexp";
	`, source.descriptor_ts(.Module))
	f_star := parse_and_add(t, &pb, &pa, sp.Source_Id(4), "star.ts", `
		export type * from "./model";
	`, source.descriptor_ts(.Module))
	f_idx := parse_and_add(t, &pb, &pa, sp.Source_Id(5), "index.ts", `
		import { User, Admin } from "./mid";
		import { Admin as StarAdmin } from "./star";
		export type Check = [User, Admin, StarAdmin];
	`, source.descriptor_ts(.Module))

	testing.expect(t, program_binder_set_module_edge(&pb, f_reexp.id, "./model", f_model.id) == nil, "reexp->model")
	testing.expect(t, program_binder_set_module_edge(&pb, f_mid.id, "./reexp", f_reexp.id) == nil, "mid->reexp")
	testing.expect(t, program_binder_set_module_edge(&pb, f_star.id, "./model", f_model.id) == nil, "star->model")
	testing.expect(t, program_binder_set_module_edge(&pb, f_idx.id, "./mid", f_mid.id) == nil, "idx->mid")
	testing.expect(t, program_binder_set_module_edge(&pb, f_idx.id, "./star", f_star.id) == nil, "idx->star")
	testing.expect(t, program_binder_link(&pb) == nil, "link")
	testing.expect_value(t, bag.error_count, u32(0))

	user_atom, _ := str.interner_lookup(&pb.interner, "User")
	admin_atom, _ := str.interner_lookup(&pb.interner, "Admin")
	star_admin_atom, _ := str.interner_lookup(&pb.interner, "StarAdmin")

	idx_user := resolve_name(&pb, f_idx.id, f_idx.prog.id, user_atom, SYMBOL_ALL_MASK)
	idx_admin := resolve_name(&pb, f_idx.id, f_idx.prog.id, admin_atom, SYMBOL_ALL_MASK)
	idx_star_admin := resolve_name(&pb, f_idx.id, f_idx.prog.id, star_admin_atom, SYMBOL_ALL_MASK)
	testing.expect(t, idx_user != SYMBOL_ID_NONE && idx_admin != SYMBOL_ID_NONE && idx_star_admin != SYMBOL_ID_NONE)

	testing.expect(t, symbol_is_type_only_alias(get_symbol(&pb, idx_user)), "transitive export type { User } propagates is_type_only_alias")
	testing.expect(t, !symbol_is_type_only_alias(get_symbol(&pb, idx_admin)), "value re-export Admin remains non-type-only")
	testing.expect(t, symbol_is_type_only_alias(get_symbol(&pb, idx_star_admin)), "export type * propagates is_type_only_alias")

	// Type-side alias resolution must still reach model.ts User class symbol.
	model_user, amb := resolve_module_export(&pb, f_model.id, user_atom)
	testing.expect(t, !amb && model_user != SYMBOL_ID_NONE)
	resolved_user, res_ok := resolve_alias(&pb, idx_user)
	testing.expect(t, res_ok && resolved_user == model_user, "type-only alias still resolves to target symbol for type positions")
}

@(test)
test_physical_star_export_materialization_and_isolation :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect(t, arena.init(&pa) == nil, "parse arena")
	defer arena.destroy(&pa)

	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == nil, "bag init")
	defer diag.bag_destroy(&bag)

	pb: Program_Binder
	testing.expect(t, program_binder_init(&pb, &bag, context.allocator) == nil, "pb init")
	defer program_binder_destroy(&pb)

	// Multi-hop `export *` chain (leaf -> mid -> core), diamond, ambiguity, shadowing, `export type *`, and cycle.
	f_leaf := parse_and_add(t, &pb, &pa, sp.Source_Id(1), "schemas.ts", `
		export interface $ZodStringInternals<T = unknown> { out: T; }
		export function _coercedString(): string { return ""; }
		export const shared = 1;
		export const shadowed = "leaf";
		export default function hiddenDefault(): void {}
	`, source.descriptor_ts(.Module))

	f_other := parse_and_add(t, &pb, &pa, sp.Source_Id(2), "other.ts", `
		export const conflict = "other";
		export const onlyOther = true;
	`, source.descriptor_ts(.Module))

	f_other2 := parse_and_add(t, &pb, &pa, sp.Source_Id(3), "other2.ts", `
		export const conflict = "other2";
	`, source.descriptor_ts(.Module))

	f_mid := parse_and_add(t, &pb, &pa, sp.Source_Id(4), "mid.ts", `
		export * from "./schemas";
		export const shadowed = "mid";
	`, source.descriptor_ts(.Module))

	f_core := parse_and_add(t, &pb, &pa, sp.Source_Id(5), "core.ts", `
		export * from "./mid";
		export * from "./schemas"; // diamond on shared & $ZodStringInternals
		export * from "./other";
		export * from "./other2"; // conflict on 'conflict'
	`, source.descriptor_ts(.Module))

	f_type_star := parse_and_add(t, &pb, &pa, sp.Source_Id(6), "type_star.ts", `
		export type * from "./schemas";
	`, source.descriptor_ts(.Module))

	f_cyc_a := parse_and_add(t, &pb, &pa, sp.Source_Id(7), "cyc_a.ts", `
		export * from "./cyc_b";
		export const fromA = 1;
	`, source.descriptor_ts(.Module))

	f_cyc_b := parse_and_add(t, &pb, &pa, sp.Source_Id(8), "cyc_b.ts", `
		export * from "./cyc_a";
		export const fromB = 2;
	`, source.descriptor_ts(.Module))

	testing.expect(t, program_binder_set_module_edge(&pb, f_mid.id, "./schemas", f_leaf.id) == nil, "mid->leaf")
	testing.expect(t, program_binder_set_module_edge(&pb, f_core.id, "./mid", f_mid.id) == nil, "core->mid")
	testing.expect(t, program_binder_set_module_edge(&pb, f_core.id, "./schemas", f_leaf.id) == nil, "core->leaf")
	testing.expect(t, program_binder_set_module_edge(&pb, f_core.id, "./other", f_other.id) == nil, "core->other")
	testing.expect(t, program_binder_set_module_edge(&pb, f_core.id, "./other2", f_other2.id) == nil, "core->other2")
	testing.expect(t, program_binder_set_module_edge(&pb, f_type_star.id, "./schemas", f_leaf.id) == nil, "type_star->leaf")
	testing.expect(t, program_binder_set_module_edge(&pb, f_cyc_a.id, "./cyc_b", f_cyc_b.id) == nil, "cyc_a->cyc_b")
	testing.expect(t, program_binder_set_module_edge(&pb, f_cyc_b.id, "./cyc_a", f_cyc_a.id) == nil, "cyc_b->cyc_a")
	testing.expect(t, program_binder_link(&pb) == nil, "link")

	core_mod := get_symbol(&pb, get_canonical_symbol(&pb, get_file(&pb, f_core.id).module_symbol))
	testing.expect(t, core_mod != nil && core_mod.exports != SYMBOL_TABLE_ID_NONE, "core exports table")

	// 1. Multi-hop & diamond star exports are materialized directly on core.exports (both types and values).
	zsi_atom, _ := str.interner_lookup(&pb.interner, "$ZodStringInternals")
	cs_atom, _ := str.interner_lookup(&pb.interner, "_coercedString")
	shared_atom, _ := str.interner_lookup(&pb.interner, "shared")
	other_atom, _ := str.interner_lookup(&pb.interner, "onlyOther")
	_, has_zsi := symbol_table_pool_get(&pb.tables, core_mod.exports, zsi_atom)
	_, has_cs := symbol_table_pool_get(&pb.tables, core_mod.exports, cs_atom)
	_, has_shared := symbol_table_pool_get(&pb.tables, core_mod.exports, shared_atom)
	_, has_other := symbol_table_pool_get(&pb.tables, core_mod.exports, other_atom)
	testing.expect(t, has_zsi, "core.exports materializes multi-hop type $ZodStringInternals")
	testing.expect(t, has_cs, "core.exports materializes multi-hop value _coercedString")
	testing.expect(t, has_shared, "core.exports materializes diamond export shared")
	testing.expect(t, has_other, "core.exports materializes onlyOther")

	// 2. Default export is never materialized via `export *`.
	_, has_def := symbol_table_pool_get(&pb.tables, core_mod.exports, str.ATOM_DEFAULT)
	testing.expect(t, !has_def, "export * must not materialize default")

	// 3. Conflicting star export (`conflict`) is NOT materialized and still reports ambiguity via resolve_module_export.
	conf_atom, _ := str.interner_lookup(&pb.interner, "conflict")
	_, has_conf := symbol_table_pool_get(&pb.tables, core_mod.exports, conf_atom)
	testing.expect(t, !has_conf, "ambiguous star export must not be materialized")
	conf_sym, conf_amb := resolve_module_export(&pb, f_core.id, conf_atom)
	testing.expect(t, conf_amb && conf_sym == SYMBOL_ID_NONE, "conflicting export * remains ambiguous")

	// 4. `mid` shadows `shadowed` from `./schemas`; core sees mid.shadowed vs schemas.shadowed -> ambiguous on core,
	//    while `mid` itself keeps its own `shadowed`.
	shad_atom, _ := str.interner_lookup(&pb.interner, "shadowed")
	mid_mod := get_symbol(&pb, get_canonical_symbol(&pb, get_file(&pb, f_mid.id).module_symbol))
	mid_shad, mid_has_shad := symbol_table_pool_get(&pb.tables, mid_mod.exports, shad_atom)
	testing.expect(t, mid_has_shad && get_symbol(&pb, mid_shad).first_decl.file == f_mid.id, "mid keeps its own shadowed export")

	// 5. Star-exported symbols MUST NOT leak into the re-exporting file's own lexical scope!
	leaked_local := resolve_name(&pb, f_mid.id, f_mid.prog.id, cs_atom, SYMBOL_ALL_MASK)
	testing.expect_value(t, leaked_local, SYMBOL_ID_NONE)

	// 6. `export type *` materializes as a type-only alias symbol so values cannot leak through namespace value access.
	ts_mod := get_symbol(&pb, get_canonical_symbol(&pb, get_file(&pb, f_type_star.id).module_symbol))
	ts_cs, has_ts_cs := symbol_table_pool_get(&pb.tables, ts_mod.exports, cs_atom)
	testing.expect(t, has_ts_cs && symbol_is_type_only_alias(get_symbol(&pb, ts_cs)), "export type * synthesizes type-only alias")

	// 7. Cyclic physical `export *` terminates cleanly and exposes both files' exports.
	cyc_a_mod := get_symbol(&pb, get_canonical_symbol(&pb, get_file(&pb, f_cyc_a.id).module_symbol))
	cyc_b_mod := get_symbol(&pb, get_canonical_symbol(&pb, get_file(&pb, f_cyc_b.id).module_symbol))
	fa_atom, _ := str.interner_lookup(&pb.interner, "fromA")
	fb_atom, _ := str.interner_lookup(&pb.interner, "fromB")
	_, a_has_b := symbol_table_pool_get(&pb.tables, cyc_a_mod.exports, fb_atom)
	_, b_has_a := symbol_table_pool_get(&pb.tables, cyc_b_mod.exports, fa_atom)
	testing.expect(t, a_has_b && b_has_a, "cyclic physical export * materializes cleanly")
}

@(private = "file")
_join_path :: proc(a, b: string, allocator: mem.Allocator) -> string {
	buf, _ := make([]u8, len(a) + 1 + len(b), allocator)
	copy(buf, a)
	buf[len(a)] = '/'
	copy(buf[len(a) + 1:], b)
	return string(buf)
}

@(test)
test_flow_builder_super_and_assignment_narrowing :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect(t, arena.init(&pa, {mode = .Growing_VM}) == nil, "arena init")
	defer arena.destroy(&pa)

	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == .None, "bag init")
	defer diag.bag_destroy(&bag)

	pb: Program_Binder
	testing.expect(t, program_binder_init(&pb, &bag, context.allocator) == nil, "pb init")
	defer program_binder_destroy(&pb)

	code := `
		class Base {
			protected m?(): void;
			protected assertOk?(v: unknown): asserts v is string;
		}
		class Derived extends Base {
			run(a?: { b?: { c?: number } }) {
				super.m && super.m();
				if ((a?.b).c) {
					const ok = a;
				}
				super.assertOk?.("hi");
			}
		}
		declare function fn(): { done: true; value: 1 } | { done: false; value: 2 };
		let o: { done: true; value: 1 } | { done: false; value: 2 };
		if ((o = fn()).done) {
			const y = o.value;
		}
		let x: number | string = 1;
		if ((x = "s").length) {
			const z = x;
		}
	`
	tf := parse_and_add(t, &pb, &pa, sp.Source_Id(1), "flow_super_assign.ts", code, source.descriptor_ts(.Module))
	f := get_file(&pb, tf.id)
	testing.expect(t, f != nil, "bound file")

	// 1. Verify predicate behavior directly on parsed AST expressions.
	found_super_member := false
	found_assign_member := false
	found_paren_chain_member := false
	found_super_call_callee := false
	for node in f.nodes {
		#partial switch n in node {
		case ^ast.Static_Member_Expr:
			if n == nil {
				continue
			}
			if _, is_sup := n.object.(^ast.Super_Expr); is_sup {
				testing.expect(t, contains_narrowable_reference(n), "super.prop must contain narrowable reference")
				testing.expect(t, is_narrowing_expression(n), "super.prop must be a narrowing expression")
				if n.property.name == "m" {
					found_super_member = true
				}
				if n.property.name == "assertOk" {
					testing.expect(t, is_dotted_callee(n), "super.assertOk must be a dotted callee")
					found_super_call_callee = true
				}
			}
			if par, is_par := n.object.(^ast.Paren_Expr); is_par && par != nil {
				if _, is_assign := par.expression.(^ast.Assignment_Expr); is_assign {
					testing.expect(t, contains_narrowable_reference(n), "(o = fn()).done must contain narrowable reference")
					testing.expect(t, is_narrowing_expression(n), "(o = fn()).done must be a narrowing expression")
					found_assign_member = true
				}
				if _, is_chain := par.expression.(^ast.Chain_Expr); is_chain {
					testing.expect(t, contains_narrowable_reference(n), "(a?.b).c must contain narrowable reference")
					testing.expect(t, is_narrowing_expression(n), "(a?.b).c must be a narrowing expression")
					found_paren_chain_member = true
				}
			}
		}
	}
	testing.expect(t, found_super_member, "found super.m")
	testing.expect(t, found_assign_member, "found (o = fn()).done")
	testing.expect(t, found_paren_chain_member, "found (a?.b).c")
	testing.expect(t, found_super_call_callee, "found super.assertOk")

	// 2. Verify CFG actually emitted True_Condition flow nodes on RHS of `super.m && super.m()` and `if ((o = fn()).done)`.
	super_true_cond := false
	assign_true_cond := false
	for fn in f.flow_nodes {
		if .True_Condition not_in fn.flags || fn.node == syntax.NODE_ID_NONE || int(fn.node) >= len(f.nodes) {
			continue
		}
		if sm, ok := f.nodes[fn.node].(^ast.Static_Member_Expr); ok && sm != nil {
			if _, is_sup := sm.object.(^ast.Super_Expr); is_sup && sm.property.name == "m" {
				super_true_cond = true
			}
			if par, is_par := sm.object.(^ast.Paren_Expr); is_par && par != nil {
				if _, is_assign := par.expression.(^ast.Assignment_Expr); is_assign && sm.property.name == "done" {
					assign_true_cond = true
				}
			}
		}
	}
	testing.expect(t, super_true_cond, "super.m && super.m() must emit True_Condition flow node")
	testing.expect(t, assign_true_cond, "if ((o = fn()).done) must emit True_Condition flow node")

	// 3. Compound arithmetic assignment `(x += 1)` is NOT a narrowable reference.
	sf_neg, _ := source.from_string(sp.Source_Id(2), "neg.ts", "let x = 1; (x += 1);", source.descriptor_ts(.Script))
	pr_neg := parser.parse(&pa, &sf_neg, &bag)
	found_compound := false
	if pr_neg.program != nil && len(pr_neg.program.body) >= 2 {
		if es, ok := pr_neg.program.body[1].(^ast.Expr_Stmt); ok && es != nil {
			if par, ok2 := es.expression.(^ast.Paren_Expr); ok2 && par != nil {
				if ae, ok3 := par.expression.(^ast.Assignment_Expr); ok3 && ae != nil {
					found_compound = true
					testing.expect(t, !contains_narrowable_reference(ae), "compound += assignment must not be narrowable")
				}
			}
		}
	}
	testing.expect(t, found_compound, "parsed compound assignment expr")
}

@(test)
test_fc1_named_fn_expr_wrapper_scope :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect_value(t, arena.init(&pa), nil)
	defer arena.destroy(&pa)

	// 1. Body `let`, `var`, and parameter cleanly shadow named function expression's own name (RC-16).
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
		defer diag.bag_destroy(&bag)

		pb: Program_Binder
		testing.expect_value(t, program_binder_init(&pb, &bag, context.allocator), nil)
		defer program_binder_destroy(&pb)

		src := `
			const f = async function etag() {
				let etag = 'abc';
				return etag;
			};
			const g = function selfRef(): unknown {
				return selfRef;
			};
			const h = function shadowed(shadowed: string) {
				return shadowed;
			};
		`
		tf := parse_and_add(t, &pb, &pa, sp.Source_Id(1), "fn_expr.ts", src, source.descriptor_ts(.Module))
		testing.expect_value(t, program_binder_link(&pb), nil)
		testing.expect_value(t, len(bag.items), 0)

		f := get_file(&pb, tf.id)
		testing.expect(t, f != nil)

		etag_atom, ok_e := str.interner_lookup(&pb.interner, "etag")
		testing.expect(t, ok_e)
		etag_refs := make([dynamic]syntax.Node_Id, context.allocator)
		defer delete(etag_refs)
		find_ident_ref_nodes(f, "etag", &etag_refs)
		testing.expect_value(t, len(etag_refs), 1)
		etag_sym := get_symbol(&pb, resolve_name(&pb, tf.id, etag_refs[0], etag_atom, SYMBOL_VALUE_MASK))
		testing.expect(t, etag_sym != nil && (.Block_Scoped_Variable in etag_sym.flags), "etag in body must resolve to shadowing let, not fn-expr")

		rec_atom, ok_r := str.interner_lookup(&pb.interner, "selfRef")
		testing.expect(t, ok_r)
		rec_refs := make([dynamic]syntax.Node_Id, context.allocator)
		defer delete(rec_refs)
		find_ident_ref_nodes(f, "selfRef", &rec_refs)
		testing.expect_value(t, len(rec_refs), 1)
		rec_sym := get_symbol(&pb, resolve_name(&pb, tf.id, rec_refs[0], rec_atom, SYMBOL_VALUE_MASK))
		testing.expect(t, rec_sym != nil && (.Function in rec_sym.flags), "unshadowed fn-expr name must resolve recursively")

		sh_atom, ok_s := str.interner_lookup(&pb.interner, "shadowed")
		testing.expect(t, ok_s)
		sh_refs := make([dynamic]syntax.Node_Id, context.allocator)
		defer delete(sh_refs)
		find_ident_ref_nodes(f, "shadowed", &sh_refs)
		testing.expect_value(t, len(sh_refs), 1)
		sh_sym := get_symbol(&pb, resolve_name(&pb, tf.id, sh_refs[0], sh_atom, SYMBOL_VALUE_MASK))
		testing.expect(t, sh_sym != nil && (.Function_Scoped_Variable in sh_sym.flags), "param must shadow fn-expr name")
	}

	// 2. Duplicate `let` inside named function expression still errors.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
		defer diag.bag_destroy(&bag)

		pb: Program_Binder
		testing.expect_value(t, program_binder_init(&pb, &bag, context.allocator), nil)
		defer program_binder_destroy(&pb)

		_ = parse_and_add(t, &pb, &pa, sp.Source_Id(2), "dup.ts", `const f = function etag() { let etag = 1; let etag = 2; };`, source.descriptor_ts(.Module))
		testing.expect(t, len(bag.items) > 0, "duplicate let inside named fn-expr must still error")
	}
}

@(test)
test_fc1_assign_pattern_default_eval_order :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect_value(t, arena.init(&pa), nil)
	defer arena.destroy(&pa)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)

	pb: Program_Binder
	testing.expect_value(t, program_binder_init(&pb, &bag, context.allocator), nil)
	defer program_binder_destroy(&pb)

	src := `
		let a: 0 | 1 = 0;
		let b: 0 | 1 | 9;
		[{ [(a = 1)]: b } = [9, a] as const] = [];
	`
	tf := parse_and_add(t, &pb, &pa, sp.Source_Id(1), "order.ts", src, source.descriptor_ts(.Script))
	f := get_file(&pb, tf.id)
	testing.expect(t, f != nil)

	a_refs := make([dynamic]syntax.Node_Id, context.allocator)
	defer delete(a_refs)
	find_ident_ref_nodes(f, "a", &a_refs)
	testing.expect_value(t, len(a_refs), 2)
	// a_refs[0] is `(a = 1)` in computed property key; a_refs[1] is `a` inside default `[9, a]`.
	// Because default initializer is evaluated BEFORE destructuring into `{ [(a = 1)]: b }`,
	// the flow node recorded for `a` in `[9, a]` MUST precede the flow node of `(a = 1)`.
	flow_key := f.node_flow[a_refs[0]]
	flow_def := f.node_flow[a_refs[1]]
	testing.expect(t, flow_def != FLOW_ID_NONE && flow_key != FLOW_ID_NONE, "both refs must have flow nodes")
	testing.expect(t, flow_def <= flow_key, "default initializer `a` must be bound before computed key `(a = 1)`")
}

@(test)
test_fc1_default_export_merged_declaration_spaces :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect_value(t, arena.init(&pa), nil)
	defer arena.destroy(&pa)

	// 1. defaultExportsCannotMerge04: `export default function Foo` + instantiated `namespace Foo` -> TS2652.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
		defer diag.bag_destroy(&bag)
		pb: Program_Binder
		testing.expect_value(t, program_binder_init(&pb, &bag, context.allocator), nil)
		defer program_binder_destroy(&pb)

		_ = parse_and_add(t, &pb, &pa, sp.Source_Id(1), "m1.ts", `
			export default function Foo() {}
			namespace Foo { export var x; }
			interface Foo {}
			export interface Foo {}
		`, source.descriptor_ts(.Module))
		found := false
		for d in bag.items {
			if d.tag == "default_export_cannot_merge" {
				found = true
			}
		}
		testing.expect(t, found, "expected default_export_cannot_merge (TS2652)")
	}

	// 2. Local + exported interface with same name -> TS2395.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
		defer diag.bag_destroy(&bag)
		pb: Program_Binder
		testing.expect_value(t, program_binder_init(&pb, &bag, context.allocator), nil)
		defer program_binder_destroy(&pb)

		_ = parse_and_add(t, &pb, &pa, sp.Source_Id(2), "m2.ts", `
			interface Bar { a: number; }
			export interface Bar { b: string; }
		`, source.descriptor_ts(.Module))
		found := false
		for d in bag.items {
			if d.tag == "merged_decl_all_exported_or_local" {
				found = true
			}
		}
		testing.expect(t, found, "expected merged_decl_all_exported_or_local (TS2395)")
	}

	// 3. Valid disjoint declaration spaces must NOT error.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
		defer diag.bag_destroy(&bag)
		pb: Program_Binder
		testing.expect_value(t, program_binder_init(&pb, &bag, context.allocator), nil)
		defer program_binder_destroy(&pb)

		_ = parse_and_add(t, &pb, &pa, sp.Source_Id(3), "ok.ts", `
			export default function Ok() {}
			interface Ok { x: number; }
			namespace Ok { export interface Nested {} }
			export type Baz = number;
			const Baz = 1;
			export { Baz };
		`, source.descriptor_ts(.Module))
		testing.expect_value(t, len(bag.items), 0)
	}
}

@(test)
test_export_equals_namespace_named_imports_and_reexports :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect_value(t, arena.init(&pa), nil)
	defer arena.destroy(&pa)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)

	pb: Program_Binder
	testing.expect_value(t, program_binder_init(&pb, &bag, context.allocator), nil)
	defer program_binder_destroy(&pb)

	// 1. Physical `@types/react` pattern: `export = React` appears BEFORE `declare namespace React`,
	//    plus `jsx-runtime.d.ts` re-exporting `export { Fragment, JSX } from "./"`.
	f_react := parse_and_add(t, &pb, &pa, sp.Source_Id(1), "node_modules/@types/react/index.d.ts", `
		export = React;
		declare namespace React {
			function useState<T>(init: T): [T, (v: T) => void];
			interface ReactElement { type: string; }
			const Fragment: unique symbol;
			namespace JSX {
				interface IntrinsicElements {
					div: { id?: string };
				}
			}
		}
		declare const topCheck: typeof useState;
	`, source.descriptor_dts(.Module))

	f_jsx := parse_and_add(t, &pb, &pa, sp.Source_Id(2), "node_modules/@types/react/jsx-runtime.d.ts", `
		import * as React from "./";
		export { Fragment, JSX } from "./";
		export function jsx(type: string): React.ReactElement;
	`, source.descriptor_dts(.Module))

	f_app := parse_and_add(t, &pb, &pa, sp.Source_Id(3), "src/App.tsx", `
		import { useState, type ReactElement } from "react";
		export const s = useState(0);
		export type El = ReactElement;
	`, source.descriptor_ts(.Module))

	// 2. Ambient `@types/node` pattern: `function + namespace + export =`, plus re-exporting ambient module.
	_ = parse_and_add(t, &pb, &pa, sp.Source_Id(4), "node_modules/@types/node/assert.d.ts", `
		declare module "node:assert" {
			function assert(val: unknown): void;
			namespace assert {
				function strictEqual(a: unknown, b: unknown): void;
				interface AssertionError { message: string; }
			}
			export = assert;
		}
		declare module "assert" {
			import assert = require("node:assert");
			export = assert;
		}
		declare module "node:test" {
			function test(name: string): void;
			namespace test {
				export { test };
				export { suite as describe };
			}
			namespace test {
				function suite(name: string): void;
			}
			export = test;
		}
	`, source.descriptor_dts(.Script))

	f_node_user := parse_and_add(t, &pb, &pa, sp.Source_Id(5), "test/suite.ts", `
		import { strictEqual, type AssertionError } from "node:assert";
		import { strictEqual as eq } from "assert";
		import { describe, test } from "node:test";
		export { strictEqual, eq, describe, test };
		export type AE = AssertionError;
	`, source.descriptor_ts(.Module))

	testing.expect_value(t, program_binder_set_module_edge(&pb, f_jsx.id, "./", f_react.id), nil)
	testing.expect_value(t, program_binder_set_module_edge(&pb, f_app.id, "react", f_react.id), nil)
	testing.expect_value(t, program_binder_link(&pb), nil)
	testing.expect_value(t, len(bag.items), 0)

	// Verify `react/index.d.ts` exports synthesize `useState`, `ReactElement`, `Fragment`, `JSX`, NOT `default`.
	use_state_atom, _ := str.interner_lookup(&pb.interner, "useState")
	react_el_atom, _ := str.interner_lookup(&pb.interner, "ReactElement")
	frag_atom, _ := str.interner_lookup(&pb.interner, "Fragment")
	jsx_atom, _ := str.interner_lookup(&pb.interner, "JSX")
	ie_atom, _ := str.interner_lookup(&pb.interner, "IntrinsicElements")

	us_exp, us_amb := resolve_module_export(&pb, f_react.id, use_state_atom)
	testing.expect(t, !us_amb && us_exp != SYMBOL_ID_NONE, "useState must resolve via export = React")
	testing.expect(t, .Function in get_symbol(&pb, us_exp).flags)

	el_exp, el_amb := resolve_module_export(&pb, f_react.id, react_el_atom)
	testing.expect(t, !el_amb && el_exp != SYMBOL_ID_NONE, "ReactElement must resolve via export = React")
	testing.expect(t, .Interface in get_symbol(&pb, el_exp).flags)

	def_exp, def_amb := resolve_module_export(&pb, f_react.id, str.ATOM_DEFAULT)
	testing.expect(t, !def_amb && def_exp == SYMBOL_ID_NONE, "default must NOT be synthesized from export = React")

	// Verify `jsx-runtime.d.ts` `export { Fragment, JSX } from "./"` resolves through to `React.JSX.IntrinsicElements`.
	jsx_reexp, jsx_amb := resolve_module_export(&pb, f_jsx.id, jsx_atom)
	testing.expect(t, !jsx_amb && jsx_reexp != SYMBOL_ID_NONE, "JSX re-export from react/jsx-runtime must resolve")
	jsx_target, jsx_ok := resolve_alias(&pb, jsx_reexp)
	testing.expect(t, jsx_ok && jsx_target != SYMBOL_ID_NONE)
	jsx_sym := get_symbol(&pb, jsx_target)
	testing.expect(t, jsx_sym != nil && jsx_sym.exports != SYMBOL_TABLE_ID_NONE)
	ie_sym, has_ie := symbol_table_pool_get(&pb.tables, jsx_sym.exports, ie_atom)
	testing.expect(t, has_ie && ie_sym != SYMBOL_ID_NONE, "JSX.IntrinsicElements must exist on resolved JSX namespace")

	frag_reexp, frag_amb := resolve_module_export(&pb, f_jsx.id, frag_atom)
	testing.expect(t, !frag_amb && frag_reexp != SYMBOL_ID_NONE)
	frag_target, frag_ok := resolve_alias(&pb, frag_reexp)
	testing.expect(t, frag_ok && frag_target != SYMBOL_ID_NONE)

	// Verify `app.tsx` named imports resolve via `resolve_alias`.
	app_file := get_file(&pb, f_app.id)
	app_locals := app_file.node_locals[app_file.program.id]
	app_us_alias, has_app_us := symbol_table_pool_get(&pb.tables, app_locals, use_state_atom)
	testing.expect(t, has_app_us)
	app_us_res, app_us_ok := resolve_alias(&pb, app_us_alias)
	testing.expect(t, app_us_ok && app_us_res == us_exp)

	// Verify zero lexical leakage: `useState` inside `react/index.d.ts` outside `namespace React` must NOT resolve.
	react_file := get_file(&pb, f_react.id)
	us_refs := make([dynamic]syntax.Node_Id, context.allocator)
	defer delete(us_refs)
	find_ident_ref_nodes(react_file, "useState", &us_refs)
	testing.expect_value(t, len(us_refs), 1)
	testing.expect_value(t, resolve_name(&pb, f_react.id, us_refs[0], use_state_atom, SYMBOL_ALL_MASK), SYMBOL_ID_NONE)

	// Verify ambient `node:assert`, `assert`, and `node:test` named imports all materialize & resolve.
	se_atom, _ := str.interner_lookup(&pb.interner, "strictEqual")
	eq_atom, _ := str.interner_lookup(&pb.interner, "eq")
	desc_atom, _ := str.interner_lookup(&pb.interner, "describe")
	test_atom, _ := str.interner_lookup(&pb.interner, "test")

	node_assert_sym := get_symbol(&pb, get_ambient_module(&pb, "node:assert"))
	assert_sym := get_symbol(&pb, get_ambient_module(&pb, "assert"))
	node_test_sym := get_symbol(&pb, get_ambient_module(&pb, "node:test"))
	testing.expect(t, node_assert_sym != nil && assert_sym != nil && node_test_sym != nil)

	_, has_na_se := symbol_table_pool_get(&pb.tables, node_assert_sym.exports, se_atom)
	_, has_a_se := symbol_table_pool_get(&pb.tables, assert_sym.exports, se_atom)
	_, has_nt_desc := symbol_table_pool_get(&pb.tables, node_test_sym.exports, desc_atom)
	_, has_nt_test := symbol_table_pool_get(&pb.tables, node_test_sym.exports, test_atom)
	testing.expect(t, has_na_se, "node:assert must expose strictEqual from export = assert")
	testing.expect(t, has_a_se, "assert must expose strictEqual through require(node:assert) + export = assert")
	testing.expect(t, has_nt_desc, "node:test must expose describe from export = test")
	testing.expect(t, has_nt_test, "node:test must expose test from export = test")

	nu_file := get_file(&pb, f_node_user.id)
	nu_locals := nu_file.node_locals[nu_file.program.id]
	eq_alias, has_eq_alias := symbol_table_pool_get(&pb.tables, nu_locals, eq_atom)
	testing.expect(t, has_eq_alias)
	eq_res, eq_ok := resolve_alias(&pb, eq_alias)
	testing.expect(t, eq_ok && eq_res != SYMBOL_ID_NONE && (.Function in get_symbol(&pb, eq_res).flags))

	desc_alias, has_desc_alias := symbol_table_pool_get(&pb.tables, nu_locals, desc_atom)
	testing.expect(t, has_desc_alias)
	desc_res, desc_ok := resolve_alias(&pb, desc_alias)
	testing.expect(t, desc_ok && desc_res != SYMBOL_ID_NONE && (.Function in get_symbol(&pb, desc_res).flags))
}

@(test)
test_declare_module_augmentation_reexport_and_star_chains :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect_value(t, arena.init(&pa), nil)
	defer arena.destroy(&pa)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)

	pb: Program_Binder
	testing.expect_value(t, program_binder_init(&pb, &bag, context.allocator), nil)
	defer program_binder_destroy(&pb)

	// Pattern A (Zustand): relative `declare module '../vanilla'` merging into `src/vanilla.ts`.
	f_vanilla := parse_and_add(t, &pb, &pa, sp.Source_Id(1), "src/vanilla.ts", `
		export interface StoreMutators<S, A> {}
	`, source.descriptor_ts(.Module))
	f_immer := parse_and_add(t, &pb, &pa, sp.Source_Id(2), "src/middleware/immer.ts", `
		import type {} from '../vanilla.ts';
		declare module '../vanilla' {
			interface StoreMutators<S, A> {
				['zustand/immer']: S;
			}
		}
	`, source.descriptor_ts(.Module))

	// Pattern B (Astro): `export type * from '@astrojs/runtime/types'` re-exporting `AstroGlobalExtensions`.
	f_astro_rt := parse_and_add(t, &pb, &pa, sp.Source_Id(3), "node_modules/@astrojs/runtime/dist/types.d.ts", `
		export interface AstroGlobalExtensions<P> {}
		export interface AstroGlobal<P> extends AstroGlobalExtensions<P> { props: P; }
	`, source.descriptor_dts(.Module))
	f_astro_vite := parse_and_add(t, &pb, &pa, sp.Source_Id(4), "node_modules/@astrojs/vite-plugin-astro/dist/index.d.ts", `
		export type * from '@astrojs/runtime/types';
	`, source.descriptor_dts(.Module))
	f_astro_ctx := parse_and_add(t, &pb, &pa, sp.Source_Id(5), "node_modules/astro/dist/types/public/context.d.ts", `
		export type { AstroGlobal } from '@astrojs/vite-plugin-astro';
		declare module '@astrojs/vite-plugin-astro' {
			interface AstroGlobalExtensions<P> {
				url: string;
				site: string | undefined;
			}
		}
	`, source.descriptor_dts(.Module))

	// Pattern C (Vitest + jest-dom): named re-export alias `export { a4 as Assertion } from './chunks/config'`.
	f_vitest_cfg := parse_and_add(t, &pb, &pa, sp.Source_Id(6), "node_modules/vitest/dist/chunks/config.d.ts", `
		interface Assertion<R, T> { toBe(x: T): R; }
		export type { Assertion as a4 };
	`, source.descriptor_dts(.Module))
	f_vitest_idx := parse_and_add(t, &pb, &pa, sp.Source_Id(7), "node_modules/vitest/dist/index.d.ts", `
		export { a4 as Assertion } from './chunks/config.js';
	`, source.descriptor_dts(.Module))
	f_jest_dom := parse_and_add(t, &pb, &pa, sp.Source_Id(8), "node_modules/@testing-library/jest-dom/types/vitest.d.ts", `
		import 'vitest';
		declare module 'vitest' {
			interface Assertion<R, T> {
				toBeInTheDocument(): R;
			}
		}
	`, source.descriptor_dts(.Module))

	// Pattern D: cyclic `export *` + augmentation must terminate cleanly without infinite recursion.
	f_cyc_a := parse_and_add(t, &pb, &pa, sp.Source_Id(9), "src/cyc_a.ts", `
		export * from './cyc_b';
	`, source.descriptor_ts(.Module))
	f_cyc_b := parse_and_add(t, &pb, &pa, sp.Source_Id(10), "src/cyc_b.ts", `
		export * from './cyc_a';
	`, source.descriptor_ts(.Module))
	f_cyc_aug := parse_and_add(t, &pb, &pa, sp.Source_Id(11), "src/cyc_aug.ts", `
		import './cyc_a';
		declare module './cyc_a' {
			interface AddedOnCycle { ok: boolean; }
		}
	`, source.descriptor_ts(.Module))

	testing.expect_value(t, program_binder_set_module_edge(&pb, f_immer.id, "../vanilla.ts", f_vanilla.id), nil)
	testing.expect_value(t, program_binder_set_module_edge(&pb, f_immer.id, "../vanilla", f_vanilla.id), nil)
	testing.expect_value(t, program_binder_set_module_edge(&pb, f_astro_vite.id, "@astrojs/runtime/types", f_astro_rt.id), nil)
	testing.expect_value(t, program_binder_set_module_edge(&pb, f_astro_ctx.id, "@astrojs/vite-plugin-astro", f_astro_vite.id), nil)
	testing.expect_value(t, program_binder_set_module_edge(&pb, f_vitest_idx.id, "./chunks/config.js", f_vitest_cfg.id), nil)
	testing.expect_value(t, program_binder_set_module_edge(&pb, f_jest_dom.id, "vitest", f_vitest_idx.id), nil)
	testing.expect_value(t, program_binder_set_module_edge(&pb, f_cyc_a.id, "./cyc_b", f_cyc_b.id), nil)
	testing.expect_value(t, program_binder_set_module_edge(&pb, f_cyc_b.id, "./cyc_a", f_cyc_a.id), nil)
	testing.expect_value(t, program_binder_set_module_edge(&pb, f_cyc_aug.id, "./cyc_a", f_cyc_a.id), nil)

	testing.expect_value(t, program_binder_link(&pb), nil)
	testing.expect_value(t, len(bag.items), 0)

	// Verify A: `StoreMutators` in `vanilla.ts` merged both declarations.
	sm_atom, _ := str.interner_lookup(&pb.interner, "StoreMutators")
	sm_sym_id, sm_amb := resolve_module_export(&pb, f_vanilla.id, sm_atom)
	testing.expect(t, !sm_amb && sm_sym_id != SYMBOL_ID_NONE)
	testing.expect_value(t, symbol_decl_count(&pb, get_symbol(&pb, sm_sym_id)), 2)

	// Verify B: `AstroGlobalExtensions` in `@astrojs/runtime` merged the augmentation from `astro/context.d.ts`!
	age_atom, _ := str.interner_lookup(&pb.interner, "AstroGlobalExtensions")
	age_rt_id, age_amb := resolve_module_export(&pb, f_astro_rt.id, age_atom)
	testing.expect(t, !age_amb && age_rt_id != SYMBOL_ID_NONE)
	testing.expect_value(t, symbol_decl_count(&pb, get_symbol(&pb, age_rt_id)), 2)

	// Verify C: `Assertion` in `vitest/dist/chunks/config.d.ts` merged `toBeInTheDocument` from `jest-dom`!
	assert_atom, _ := str.interner_lookup(&pb.interner, "Assertion")
	cfg_file := get_file(&pb, f_vitest_cfg.id)
	cfg_locals := cfg_file.node_locals[cfg_file.program.id]
	orig_assert_id, has_orig_assert := symbol_table_pool_get(&pb.tables, cfg_locals, assert_atom)
	testing.expect(t, has_orig_assert)
	orig_assert_sym := get_symbol(&pb, get_canonical_symbol(&pb, orig_assert_id))
	testing.expect_value(t, symbol_decl_count(&pb, orig_assert_sym), 2)

	// Verify D: `AddedOnCycle` was cleanly attached to `cyc_a`.
	added_atom, _ := str.interner_lookup(&pb.interner, "AddedOnCycle")
	added_id, added_amb := resolve_module_export(&pb, f_cyc_a.id, added_atom)
	testing.expect(t, !added_amb && added_id != SYMBOL_ID_NONE)
}

@(test)
test_conditional_infer_scope_no_check_or_false_leak :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect_value(t, arena.init(&pa), nil)
	defer arena.destroy(&pa)

	pb: Program_Binder
	testing.expect_value(t, program_binder_init(&pb), nil)
	defer program_binder_destroy(&pb)

	f := parse_and_add(t, &pb, &pa, sp.Source_Id(1), "cond_infer_scope.ts", `
		type MyParams<T> = T extends (...args: infer P) => any ? P : never;
		type DataLast<F> = MyParams<F> extends [infer Data, ...infer MyParams] ? [Data, MyParams] : never;
		interface TCodec<A, B> { a: A; b: B; }
		type StaticType<Type> = Type extends TCodec<infer Type, infer D> ? [Type, D] : Type;
	`, source.descriptor_ts(.Module))
	testing.expect_value(t, program_binder_link(&pb), nil)

	bf := get_file(&pb, f.id)
	testing.expect(t, bf != nil)

	// Locate `DataLast`'s outer `MyParams` alias symbol and verify `check_type` resolves to it
	// while `true_type` resolves to `infer MyParams` (a Type_Parameter).
	my_params_atom, has_mp := str.interner_lookup(&pb.interner, "MyParams")
	testing.expect(t, has_mp)
	type_atom, has_ty := str.interner_lookup(&pb.interner, "Type")
	testing.expect(t, has_ty)

	checked_data_last := false
	checked_static_type := false
	for stmt in bf.program.body {
		ta, is_ta := stmt.(^ast.Ts_Type_Alias_Declaration)
		if !is_ta || ta == nil || ta.name == nil {
			continue
		}
		cond, is_cond := ta.type_annotation.(^ast.Ts_Conditional_Type)
		if !is_cond || cond == nil {
			continue
		}
		if ta.name.name == "DataLast" {
			check_ref, ok_c := cond.check_type.(^ast.Ts_Type_Reference)
			testing.expect(t, ok_c && check_ref != nil)
			check_sym := resolve_name(&pb, f.id, check_ref.id, my_params_atom, SYMBOL_TYPE_MASK)
			testing.expect(t, check_sym != SYMBOL_ID_NONE)
			testing.expect(t, .Type_Alias in get_symbol(&pb, check_sym).flags, "check_type MyParams must resolve to outer Type_Alias, not infer param")

			true_tup, ok_t := cond.true_type.(^ast.Ts_Tuple_Type)
			testing.expect(t, ok_t && true_tup != nil && len(true_tup.element_types) == 2)
			true_ref_ty, ok_tr := ast.ts_tuple_elem_as_type(true_tup.element_types[1])
			testing.expect(t, ok_tr)
			true_ref, ok_tr2 := true_ref_ty.(^ast.Ts_Type_Reference)
			testing.expect(t, ok_tr2 && true_ref != nil)
			true_sym := resolve_name(&pb, f.id, true_ref.id, my_params_atom, SYMBOL_TYPE_MASK)
			testing.expect(t, true_sym != SYMBOL_ID_NONE)
			testing.expect(t, .Type_Parameter in get_symbol(&pb, true_sym).flags, "true_type MyParams must resolve to infer Type_Parameter")
			testing.expect(t, true_sym != check_sym)
			checked_data_last = true
		} else if ta.name.name == "StaticType" {
			outer_tp_sym := bf.node_symbol[ta.type_parameters.params[0].id]
			testing.expect(t, outer_tp_sym != SYMBOL_ID_NONE)

			check_ref, ok_c := cond.check_type.(^ast.Ts_Type_Reference)
			testing.expect(t, ok_c && check_ref != nil)
			check_sym := resolve_name(&pb, f.id, check_ref.id, type_atom, SYMBOL_TYPE_MASK)
			testing.expect_value(t, check_sym, outer_tp_sym)

			true_tup, ok_t := cond.true_type.(^ast.Ts_Tuple_Type)
			testing.expect(t, ok_t && true_tup != nil && len(true_tup.element_types) == 2)
			true_ref_ty, ok_tr := ast.ts_tuple_elem_as_type(true_tup.element_types[0])
			testing.expect(t, ok_tr)
			true_ref, ok_tr2 := true_ref_ty.(^ast.Ts_Type_Reference)
			testing.expect(t, ok_tr2 && true_ref != nil)
			true_sym := resolve_name(&pb, f.id, true_ref.id, type_atom, SYMBOL_TYPE_MASK)
			testing.expect(t, true_sym != SYMBOL_ID_NONE && true_sym != outer_tp_sym, "true_type Type must resolve to infer Type")

			false_ref, ok_f := cond.false_type.(^ast.Ts_Type_Reference)
			testing.expect(t, ok_f && false_ref != nil)
			false_sym := resolve_name(&pb, f.id, false_ref.id, type_atom, SYMBOL_TYPE_MASK)
			testing.expect_value(t, false_sym, outer_tp_sym)
			checked_static_type = true
		}
	}
	testing.expect(t, checked_data_last)
	testing.expect(t, checked_static_type)
}

@(test)
test_dts_bodyless_sig_skips_param_locals_unless_type_query :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect_value(t, arena.init(&pa), nil)
	defer arena.destroy(&pa)

	pb: Program_Binder
	testing.expect_value(t, program_binder_init(&pb), nil)
	defer program_binder_destroy(&pb)

	f_plain := parse_and_add(t, &pb, &pa, sp.Source_Id(1), "plain.d.ts", `
		declare function plainFn(alpha: number, beta: string, ...rest: boolean[]): void;
		interface PlainIface {
			method(gamma: number): string;
		}
	`, source.descriptor_dts(.Script))

	f_query := parse_and_add(t, &pb, &pa, sp.Source_Id(2), "query.d.ts", `
		declare function queryFn(alpha: number, copy: typeof alpha): typeof alpha;
		declare function siblingFn(delta: number): string;
	`, source.descriptor_dts(.Script))

	testing.expect_value(t, program_binder_link(&pb), nil)

	// 1. Plain `.d.ts` without `typeof`: zero locals Symbol_Table allocated on `plainFn` and `method`,
	//    while AST nodes for parameters & type annotations are still recorded.
	bf_plain := get_file(&pb, f_plain.id)
	fn_plain := bf_plain.program.body[0].(^ast.Function_Node)
	testing.expect_value(t, bf_plain.node_locals[fn_plain.id], SYMBOL_TABLE_ID_NONE)
	testing.expect_value(t, bf_plain.node_symbol[fn_plain.params.items[0].id], SYMBOL_ID_NONE)
	testing.expect(t, bf_plain.nodes[fn_plain.params.items[0].id] != nil)
	testing.expect(t, bf_plain.nodes[fn_plain.params.rest.id] != nil)

	iface_plain := bf_plain.program.body[1].(^ast.Ts_Interface_Declaration)
	ms_plain := iface_plain.body.body[0].(^ast.Ts_Method_Signature)
	testing.expect_value(t, bf_plain.node_locals[ms_plain.id], SYMBOL_TABLE_ID_NONE)
	testing.expect_value(t, bf_plain.node_symbol[ms_plain.params.items[0].id], SYMBOL_ID_NONE)

	// 2. `.d.ts` WITH `typeof`: `queryFn` keeps its param symbols so `typeof alpha` resolves cleanly,
	//    while `siblingFn` in the same file (no `typeof` in its signature) still skips param locals!
	bf_query := get_file(&pb, f_query.id)
	fn_query := bf_query.program.body[0].(^ast.Function_Node)
	fn_sibling := bf_query.program.body[1].(^ast.Function_Node)
	testing.expect(t, bf_query.node_locals[fn_query.id] != SYMBOL_TABLE_ID_NONE, "signature with typeof param must keep param locals")
	testing.expect(t, bf_query.node_symbol[fn_query.params.items[0].id] != SYMBOL_ID_NONE)
	testing.expect_value(t, bf_query.node_locals[fn_sibling.id], SYMBOL_TABLE_ID_NONE)

	alpha_atom, has_alpha := str.interner_lookup(&pb.interner, "alpha")
	testing.expect(t, has_alpha)
	ret_tq, ok_tq := fn_query.return_type.(^ast.Ts_Type_Query)
	testing.expect(t, ok_tq && ret_tq != nil)
	resolved := resolve_name(&pb, f_query.id, ret_tq.id, alpha_atom, SYMBOL_VALUE_MASK)
	testing.expect_value(t, resolved, bf_query.node_symbol[fn_query.params.items[0].id])
}
