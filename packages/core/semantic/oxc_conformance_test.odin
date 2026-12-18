package semantic

import "base:runtime"
import "core:log"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:ast"
import "mimir:cfg"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"

// =============================================================================
// Fixture Path Resolution & Pure JS/TS Discovery Helpers
// =============================================================================

@(private = "file")
_resolve_oxc_dir :: proc(rel: string) -> (string, bool) {
	candidates := [2]string{
		strings.concatenate({"references/oxc/", rel}, context.allocator),
		strings.concatenate({"../../references/oxc/", rel}, context.allocator),
	}
	defer {
		delete(candidates[0], context.allocator)
		delete(candidates[1], context.allocator)
	}
	for c in candidates {
		if os.is_directory(c) {
			return strings.clone(c, context.allocator), true
		}
	}
	return "", false
}

@(private = "file")
_is_pure_js_or_ts_filename :: proc(name: string) -> bool {
	return strings.has_suffix(name, ".js") ||
		strings.has_suffix(name, ".mjs") ||
		strings.has_suffix(name, ".cjs") ||
		strings.has_suffix(name, ".ts") ||
		strings.has_suffix(name, ".mts") ||
		strings.has_suffix(name, ".cts")
}

@(private = "file")
_collect_pure_fixtures_recursive :: proc(
	t: ^testing.T,
	dir: string,
	out: ^[dynamic]string,
) {
	entries, err := os.read_all_directory_by_path(dir, context.allocator)
	testing.expectf(t, err == nil, "read_all_directory_by_path(%s) failed: %v", dir, err)
	if err != nil {
		return
	}
	defer os.file_info_slice_delete(entries, context.allocator)

	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})

	for fi in entries {
		if fi.type == .Directory {
			_collect_pure_fixtures_recursive(t, fi.fullpath, out)
		} else if fi.type == .Regular && _is_pure_js_or_ts_filename(fi.name) {
			_, _ = append(out, strings.clone(fi.fullpath, context.allocator))
		}
	}
}

@(private = "file")
_destroy_string_list :: proc(list: ^[dynamic]string) {
	for s in list {
		delete(s, context.allocator)
	}
	delete(list^)
}

// =============================================================================
// Strict Reflexivity & Bijection Semantic Invariant Verifier
// =============================================================================

@(private = "file")
_Sem_Walk_State :: struct {
	t:               ^testing.T,
	label:           string,
	sc:              ^Scoping,
	sym_count:       u32,
	ref_count:       u32,
	violation_count: u32,
}

@(private = "file")
_sem_walk_enter :: proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
	st := (^_Sem_Walk_State)(ctx.user_data)

	#partial switch n in node {
	case ^ast.Ident_Ref:
		if n != nil && !syntax.reference_id_is_none(n.reference_id) {
			ref_id := n.reference_id
			if u32(ref_id) >= st.ref_count {
				st.violation_count += 1
				if st.violation_count <= 5 {
					testing.expectf(
						st.t,
						false,
						"[%s] Ident_Ref(%q) ref_id=%d >= reference_count=%d",
						st.label,
						n.name,
						ref_id,
						st.ref_count,
					)
				}
			} else {
				rec_node := scoping_reference_node_id(st.sc, ref_id)
				if rec_node != n.id {
					st.violation_count += 1
					if st.violation_count <= 5 {
						testing.expectf(
							st.t,
							false,
							"[%s] Ident_Ref(%q, node=%d) ref_id=%d has scoping_reference_node_id=%d",
							st.label,
							n.name,
							n.id,
							ref_id,
							rec_node,
						)
					}
				}
			}
		}
	case ^ast.Binding_Ident:
		if n != nil && !syntax.symbol_id_is_none(n.symbol_id) {
			if u32(n.symbol_id) >= st.sym_count {
				st.violation_count += 1
				if st.violation_count <= 5 {
					testing.expectf(
						st.t,
						false,
						"[%s] Binding_Ident(%q) symbol_id=%d >= symbol_count=%d",
						st.label,
						n.name,
						n.symbol_id,
						st.sym_count,
					)
				}
			}
		}
	}
	return .Continue
}

// Verify all scoping, reflexivity, bidirectional bijection, node, and CFG invariants on sem.
@(private)
verify_semantic_invariants :: proc(
	t: ^testing.T,
	prog: ^ast.Program,
	sem: ^Semantic,
	label: string,
	scratch_alloc: runtime.Allocator,
) {
	testing.expectf(t, prog != nil, "[%s] program must not be nil", label)
	if prog == nil {
		return
	}

	sc := &sem.scoping
	scope_count := scoping_scope_count(sc)
	sym_count := scoping_symbol_count(sc)
	ref_count := scoping_reference_count(sc)

	// 1. Root scope invariant.
	testing.expectf(
		t,
		prog.scope_id == syntax.SCOPE_ID_ROOT,
		"[%s] prog.scope_id=%d, expected SCOPE_ID_ROOT (0)",
		label,
		prog.scope_id,
	)
	testing.expectf(t, scope_count >= 1, "[%s] scope_count must be >= 1, got %d", label, scope_count)
	if scope_count == 0 {
		return
	}

	// 2. Acyclic scope tree rooted at 0; every parent_id < scope_count (except root = SCOPE_ID_NONE).
	root_parent := scoping_scope_parent(sc, syntax.SCOPE_ID_ROOT)
	testing.expectf(
		t,
		syntax.scope_id_is_none(root_parent),
		"[%s] root scope parent must be SCOPE_ID_NONE, got %d",
		label,
		root_parent,
	)

	for i in 1 ..< int(scope_count) {
		sid := syntax.Scope_Id(i)
		pid := scoping_scope_parent(sc, sid)
		testing.expectf(
			t,
			!syntax.scope_id_is_none(pid) && u32(pid) < scope_count,
			"[%s] scope %d has invalid parent_id=%d (scope_count=%d)",
			label,
			i,
			pid,
			scope_count,
		)
		// Walk up to root with cycle guard.
		cur := sid
		steps: u32 = 0
		for !syntax.scope_id_is_none(cur) && steps <= scope_count {
			if cur == syntax.SCOPE_ID_ROOT {
				break
			}
			next := scoping_scope_parent(sc, cur)
			if syntax.scope_id_is_none(next) || u32(next) >= scope_count {
				break
			}
			cur = next
			steps += 1
		}
		testing.expectf(
			t,
			cur == syntax.SCOPE_ID_ROOT && steps <= scope_count,
			"[%s] scope %d does not reach root scope 0 acyclically (steps=%d, ended=%d)",
			label,
			i,
			steps,
			cur,
		)
	}

	// 3. Symbol invariants: valid scope_id and declaration_node_id < prog.node_count.
	for i in 0 ..< int(sym_count) {
		sym_id := syntax.Symbol_Id(i)
		sid := scoping_symbol_scope(sc, sym_id)
		testing.expectf(
			t,
			!syntax.scope_id_is_none(sid) && u32(sid) < scope_count,
			"[%s] symbol %d (%q) has invalid scope_id=%d (scope_count=%d)",
			label,
			i,
			scoping_symbol_name(sc, sym_id),
			sid,
			scope_count,
		)
		decl_id := scoping_symbol_declaration(sc, sym_id)
		testing.expectf(
			t,
			!syntax.node_id_is_none(decl_id) && u32(decl_id) < prog.node_count,
			"[%s] symbol %d (%q) has invalid declaration_node_id=%d (node_count=%d)",
			label,
			i,
			scoping_symbol_name(sc, sym_id),
			decl_id,
			prog.node_count,
		)
	}

	// 4. Walk entire AST to verify Ident_Ref <-> Reference_Id and Binding_Ident <-> Symbol_Id reflexivity.
	walk_state := _Sem_Walk_State{
		t         = t,
		label     = label,
		sc        = sc,
		sym_count = sym_count,
		ref_count = ref_count,
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, scratch_alloc, &walk_state)
	defer ast.walk_ctx_destroy(&wctx)
	visitor := ast.Visitor{
		enter_node = _sem_walk_enter,
	}
	ast.walk_program(prog, &visitor, &wctx)

	// 5. Exact bidirectional bijection between references.symbol_id and symbol_resolved_references(sym_id).
	resolved_via_refs: u32 = 0
	for r_idx in 0 ..< int(ref_count) {
		ref_id := syntax.Reference_Id(r_idx)
		r_scope := scoping_reference_scope(sc, ref_id)
		testing.expectf(
			t,
			!syntax.scope_id_is_none(r_scope) && u32(r_scope) < scope_count,
			"[%s] ref %d has invalid scope_id=%d (scope_count=%d)",
			label,
			r_idx,
			r_scope,
			scope_count,
		)
		r_node := scoping_reference_node_id(sc, ref_id)
		testing.expectf(
			t,
			!syntax.node_id_is_none(r_node) && u32(r_node) < prog.node_count,
			"[%s] ref %d has invalid node_id=%d (node_count=%d)",
			label,
			r_idx,
			r_node,
			prog.node_count,
		)

		sym_id := scoping_reference_symbol(sc, ref_id)
		if !syntax.symbol_id_is_none(sym_id) {
			resolved_via_refs += 1
			testing.expectf(
				t,
				u32(sym_id) < sym_count,
				"[%s] ref %d points to out-of-bounds sym_id=%d (sym_count=%d)",
				label,
				r_idx,
				sym_id,
				sym_count,
			)
			if u32(sym_id) < sym_count {
				sym_refs := scoping_symbol_resolved_references(sc, sym_id)
				found_in_csr := false
				for cand in sym_refs {
					if cand == ref_id {
						found_in_csr = true
						break
					}
				}
				testing.expectf(
					t,
					found_in_csr,
					"[%s] ref %d resolves to sym %d, but is missing from symbol_resolved_references",
					label,
					r_idx,
					sym_id,
				)
			}
		}
	}

	resolved_via_syms: u32 = 0
	for s_idx in 0 ..< int(sym_count) {
		sym_id := syntax.Symbol_Id(s_idx)
		sym_refs := scoping_symbol_resolved_references(sc, sym_id)
		resolved_via_syms += u32(len(sym_refs))
		for ref_id in sym_refs {
			testing.expectf(
				t,
				u32(ref_id) < ref_count,
				"[%s] sym %d CSR contains out-of-bounds ref_id=%d (ref_count=%d)",
				label,
				s_idx,
				ref_id,
				ref_count,
			)
			if u32(ref_id) < ref_count {
				back := scoping_reference_symbol(sc, ref_id)
				testing.expectf(
					t,
					back == sym_id,
					"[%s] sym %d CSR contains ref %d whose symbol_id is %d",
					label,
					s_idx,
					ref_id,
					back,
				)
			}
		}
	}

	testing.expectf(
		t,
		resolved_via_refs == resolved_via_syms,
		"[%s] bijection mismatch: resolved_via_refs=%d != resolved_via_syms=%d",
		label,
		resolved_via_refs,
		resolved_via_syms,
	)

	// 6. Unresolved root references must be valid and unresolved.
	for _, refs in sc.root_unresolved_refs {
		for ref_id in refs {
			testing.expectf(
				t,
				u32(ref_id) < ref_count,
				"[%s] root_unresolved_refs contains out-of-bounds ref_id=%d",
				label,
				ref_id,
			)
			if u32(ref_id) < ref_count {
				testing.expectf(
					t,
					syntax.symbol_id_is_none(scoping_reference_symbol(sc, ref_id)),
					"[%s] root_unresolved_refs contains already-resolved ref_id=%d",
					label,
					ref_id,
				)
			}
		}
	}

	// 7. CFG + Ast_Nodes cross-checks when enabled.
	if sem.has_cfg {
		n_blocks := cfg.block_count(&sem.cfg_graph)
		testing.expectf(t, n_blocks > 0, "[%s] CFG enabled but block_count == 0", label)
		testing.expectf(
			t,
			!cfg.block_id_is_none(sem.cfg_graph.entry_block) && u32(sem.cfg_graph.entry_block) < n_blocks,
			"[%s] invalid CFG entry_block=%d (block_count=%d)",
			label,
			sem.cfg_graph.entry_block,
			n_blocks,
		)
		if sem.has_nodes {
			for idx in 0 ..< int(ast_nodes_len(&sem.nodes)) {
				bb := sem.nodes.entries.cfg_block_id[idx]
				if !cfg.block_id_is_none(bb) {
					testing.expectf(
						t,
						u32(bb) < n_blocks,
						"[%s] Ast_Nodes[%d].cfg_block_id=%d >= block_count=%d",
						label,
						idx,
						bb,
						n_blocks,
					)
				}
			}
		}
	}
}

// =============================================================================
// 1. ALL 302 Pure JS/TS Semantic Fixtures (tests/fixtures/{oxc,typescript-eslint}/)
// =============================================================================

@(test)
test_oxc_semantic_fixtures_all_302 :: proc(t: ^testing.T) {
	fixtures_dir, found := _resolve_oxc_dir("crates/oxc_semantic/tests/fixtures")
	if !found {
		log.info("Skipping test_oxc_semantic_fixtures_all_302: references/oxc/crates/oxc_semantic/tests/fixtures not present")
		return
	}
	defer delete(fixtures_dir, context.allocator)

	files := make([dynamic]string, 0, 320, context.allocator)
	defer _destroy_string_list(&files)
	_collect_pure_fixtures_recursive(t, fixtures_dir, &files)

	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	tested_count := 0
	for fullpath in files {
		data, read_err := os.read_entire_file(fullpath, context.allocator)
		testing.expectf(t, read_err == nil, "failed to read %s: %v", fullpath, read_err)
		if read_err != nil {
			continue
		}
		defer delete(data, context.allocator)

		desc, desc_ok := source.descriptor_from_path(fullpath)
		testing.expectf(t, desc_ok, "descriptor_from_path failed for %s", fullpath)
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, fullpath, string(data), desc)
		testing.expectf(t, sf_err == nil, "from_string failed for %s: %v", fullpath, sf_err)
		if sf_err != nil {
			continue
		}

		tested_count += 1

		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		parse_res := parser.parse(&a, &sf, &bag)
		sem_res := analyze(&a, parse_res.program, &bag, Semantic_Options{
			build_nodes = true,
			build_cfg   = true,
			eval_enums  = true,
		})
		context.allocator = prev_alloc

		verify_semantic_invariants(t, parse_res.program, &sem_res.semantic, fullpath, context.allocator)
	}

	testing.expectf(
		t,
		tested_count >= 300,
		"expected >= 300 pure JS/TS Oxc semantic fixtures tested, got %d",
		tested_count,
	)
}

// =============================================================================
// 2. Differential Spot-Checks Against Oxc `.snap` Ground Truth
// =============================================================================

@(private = "file")
_analyze_oxc_fixture :: proc(
	t: ^testing.T,
	a: ^arena.Arena,
	bag: ^diag.Diag_Bag,
	fixtures_dir: string,
	rel_path: string,
) -> (
	res: Semantic_Result,
	prog: ^ast.Program,
	ok: bool,
) {
	fullpath := strings.concatenate({fixtures_dir, "/", rel_path}, context.allocator)
	defer delete(fullpath, context.allocator)

	data, read_err := os.read_entire_file(fullpath, context.allocator)
	testing.expectf(t, read_err == nil, "failed to read %s: %v", rel_path, read_err)
	if read_err != nil {
		return {}, nil, false
	}
	defer delete(data, context.allocator)

	desc, desc_ok := source.descriptor_from_path(fullpath)
	testing.expectf(t, desc_ok, "descriptor_from_path failed for %s", rel_path)

	arena.reset(a)
	src_clone := strings.clone(string(data), arena.allocator(a))
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, rel_path, src_clone, desc)
	testing.expectf(t, sf_err == nil, "from_string failed for %s: %v", rel_path, sf_err)
	if sf_err != nil {
		return {}, nil, false
	}

	_ = diag.bag_init(bag, {}, arena.allocator(a))

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	parse_res := parser.parse(a, &sf, bag)
	sem_res := analyze(a, parse_res.program, bag, Semantic_Options{
		build_nodes = true,
		build_cfg   = true,
		eval_enums  = true,
	})
	context.allocator = prev_alloc

	testing.expectf(t, !parse_res.has_errors, "[%s] unexpected parse error", rel_path)
	return sem_res, parse_res.program, true
}

@(private = "file")
_find_symbol_by_name_in_any_scope :: proc(
	sc: ^Scoping,
	name: string,
	require_flags: syntax.Symbol_Flags = {},
) -> (
	syntax.Symbol_Id,
	bool,
) {
	for i in 0 ..< int(scoping_symbol_count(sc)) {
		sid := syntax.Symbol_Id(i)
		if scoping_symbol_name(sc, sid) == name && (require_flags <= scoping_symbol_flags(sc, sid)) {
			return sid, true
		}
	}
	return syntax.SYMBOL_ID_NONE, false
}

@(test)
test_oxc_semantic_snap_differential_spot_checks :: proc(t: ^testing.T) {
	fixtures_dir, found := _resolve_oxc_dir("crates/oxc_semantic/tests/fixtures")
	if !found {
		log.info("Skipping test_oxc_semantic_snap_differential_spot_checks: fixtures not present")
		return
	}
	defer delete(fixtures_dir, context.allocator)

	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)
	bag: diag.Diag_Bag

	// A. `oxc/arguments/enclosing-bindings.js`:
	//    - `classMembers(arguments)` param `arguments` has 0 resolved references (class methods have own `arguments`)
	//    - `catchParameter` catch var `arguments` has 1 read ref (inside catch block, NOT inside `inner()`)
	//    - `sloppyVar`: `var arguments` has 2 read refs (direct + arrow function `() => arguments`)
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/arguments/enclosing-bindings.js"); ok {
		sc := &sem_res.semantic.scoping
		catch_arg, ok_catch := _find_symbol_by_name_in_any_scope(sc, "arguments", {.Catch_Variable})
		testing.expect(t, ok_catch, "enclosing-bindings: catch(arguments) symbol must exist")
		if ok_catch {
			refs := scoping_symbol_resolved_references(sc, catch_arg)
			testing.expectf(
				t,
				len(refs) == 1,
				"enclosing-bindings: catch(arguments) must have 1 ref (not inner function's arguments), got %d",
				len(refs),
			)
		}

		// Count all `arguments` symbols and check classMembers's param has 0 refs.
		arg_sym_count := 0
		zero_ref_arg_syms := 0
		two_ref_arg_syms := 0
		for i in 0 ..< int(scoping_symbol_count(sc)) {
			sid := syntax.Symbol_Id(i)
			if scoping_symbol_name(sc, sid) == "arguments" {
				arg_sym_count += 1
				n := len(scoping_symbol_resolved_references(sc, sid))
				if n == 0 {
					zero_ref_arg_syms += 1
				} else if n == 2 {
					two_ref_arg_syms += 1
				}
			}
		}
		// classMembers param (0), writes param (0), catch param (1), defaultFunction let (1), sloppyVar var (2) -> 5 symbols.
		testing.expectf(t, arg_sym_count == 5, "enclosing-bindings: expected 5 `arguments` symbols, got %d", arg_sym_count)
		testing.expectf(t, zero_ref_arg_syms == 2, "enclosing-bindings: expected 2 zero-ref `arguments` params, got %d", zero_ref_arg_syms)
		testing.expectf(t, two_ref_arg_syms == 1, "enclosing-bindings: expected 1 two-ref `arguments` var (sloppyVar), got %d", two_ref_arg_syms)
	}

	// B. `oxc/js/try-catch/with-same-name-var.js`:
	//    `var a = 1; try { throw 2 } catch (a) { var a = 3; } console.log(a);`
	//    - Root `a` has 1 read reference (`console.log(a)`), catch `a` is linked to root `a` via `catch_var_bindings`.
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/js/try-catch/with-same-name-var.js"); ok {
		sc := &sem_res.semantic.scoping
		root_a, ok_root := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "a")
		testing.expect(t, ok_root, "with-same-name-var: root `a` must exist")
		catch_a, ok_catch := _find_symbol_by_name_in_any_scope(sc, "a", {.Catch_Variable})
		testing.expect(t, ok_catch, "with-same-name-var: catch `a` must exist")
		if ok_root {
			refs := scoping_symbol_resolved_references(sc, root_a)
			testing.expectf(t, len(refs) == 1, "with-same-name-var: root `a` must have 1 read ref, got %d", len(refs))
		}
		if ok_root && ok_catch {
			linked, has_link := sc.catch_var_bindings[catch_a]
			testing.expectf(
				t,
				has_link && linked == root_a,
				"with-same-name-var: catch `a` must map to root `a` in catch_var_bindings (has=%v linked=%d want=%d)",
				has_link,
				linked,
				root_a,
			)
		}
	}

	// C. `oxc/js/functions/parameter-initializers.js`:
	//    `let g = 0; function f(a, b = a, c = g) { var g = 1; return [a, b, c]; }`
	//    - Root `g` must have 1 read ref (`c = g`)!
	//    - Local `var g` inside `f` must have 0 refs!
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/js/functions/parameter-initializers.js"); ok {
		sc := &sem_res.semantic.scoping
		root_g, ok_rg := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "g")
		testing.expect(t, ok_rg, "parameter-initializers: root `g` must exist")
		if ok_rg {
			refs := scoping_symbol_resolved_references(sc, root_g)
			testing.expectf(
				t,
				len(refs) == 1,
				"parameter-initializers: root `g` must receive `c = g` ref (expected 1, got %d)",
				len(refs),
			)
		}
		local_g, ok_lg := _find_symbol_by_name_in_any_scope(sc, "g", {.Function_Scoped_Variable})
		testing.expect(t, ok_lg, "parameter-initializers: local `var g` must exist")
		if ok_lg {
			refs := scoping_symbol_resolved_references(sc, local_g)
			testing.expectf(
				t,
				len(refs) == 0,
				"parameter-initializers: local `var g` must have 0 refs, got %d",
				len(refs),
			)
		}
	}

	// D. `oxc/ts/decorators/parameter-decorator-shadow.ts`:
	//    `const foo = { KEY: "token" }; ... constructor(@Inject(foo.KEY) private readonly foo: number) {}`
	//    - Outer `const foo` must receive BOTH `@Inject(foo.KEY)` references (2 read refs)!
	//    - Neither constructor parameter `foo` should receive those references (0 refs each)!
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/ts/decorators/parameter-decorator-shadow.ts"); ok {
		sc := &sem_res.semantic.scoping
		root_foo, ok_rf := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "foo")
		testing.expect(t, ok_rf, "parameter-decorator-shadow: root `foo` must exist")
		if ok_rf {
			refs := scoping_symbol_resolved_references(sc, root_foo)
			testing.expectf(
				t,
				len(refs) == 2,
				"parameter-decorator-shadow: root `foo` must have 2 read refs from parameter decorators, got %d",
				len(refs),
			)
		}
		for i in 0 ..< int(scoping_symbol_count(sc)) {
			sid := syntax.Symbol_Id(i)
			if sid != root_foo && scoping_symbol_name(sc, sid) == "foo" {
				refs := scoping_symbol_resolved_references(sc, sid)
				testing.expectf(
					t,
					len(refs) == 0,
					"parameter-decorator-shadow: constructor param `foo` (sym %d) must have 0 refs, got %d",
					i,
					len(refs),
				)
			}
		}
	}

	// E. `oxc/ts/declare-class-heritage.ts`:
	//    - `TypeOnlyNamespace` ref in `declare class Declared extends TypeOnlyNamespace.Base` has `.Type` (not `.Read`)
	//    - `RuntimeNamespace` has 2 refs: 1 `.Type` (in `declare class`), 1 `.Read` (in runtime `class Runtime`)
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/ts/declare-class-heritage.ts"); ok {
		sc := &sem_res.semantic.scoping
		if ton, ok_ton := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "TypeOnlyNamespace"); ok_ton {
			refs := scoping_symbol_resolved_references(sc, ton)
			testing.expectf(t, len(refs) == 1, "declare-class-heritage: TypeOnlyNamespace expected 1 ref, got %d", len(refs))
			if len(refs) == 1 {
				f := scoping_reference_flags(sc, refs[0])
				testing.expectf(t, .Type in f && !(.Read in f), "declare-class-heritage: TypeOnlyNamespace ref flags=%v, want Type only", f)
			}
		}
		if rn, ok_rn := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "RuntimeNamespace"); ok_rn {
			refs := scoping_symbol_resolved_references(sc, rn)
			testing.expectf(t, len(refs) == 2, "declare-class-heritage: RuntimeNamespace expected 2 refs, got %d", len(refs))
			if len(refs) == 2 {
				type_cnt := 0
				read_cnt := 0
				for r in refs {
					f := scoping_reference_flags(sc, r)
					if .Type in f {
						type_cnt += 1
					}
					if .Read in f {
						read_cnt += 1
					}
				}
				testing.expectf(
					t,
					type_cnt == 1 && read_cnt == 1,
					"declare-class-heritage: RuntimeNamespace expected 1 Type + 1 Read ref, got type=%d read=%d",
					type_cnt,
					read_cnt,
				)
			}
		}
	}

	// F. `oxc/ts/declare-computed-class-fields.ts`:
	//    - `declaredKey`, `ambientKey`, `abstractKey` refs are `.Type` (not `.Read`); `runtimeKey` ref is `.Read`!
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/ts/declare-computed-class-fields.ts"); ok {
		sc := &sem_res.semantic.scoping
		for name in ([3]string{"declaredKey", "ambientKey", "abstractKey"}) {
			sym, ok_sym := find_binding_str(sc, syntax.SCOPE_ID_ROOT, name)
			testing.expectf(t, ok_sym, "declare-computed-class-fields: %s must exist", name)
			if ok_sym {
				refs := scoping_symbol_resolved_references(sc, sym)
				testing.expectf(t, len(refs) == 1, "declare-computed-class-fields: %s expected 1 ref, got %d", name, len(refs))
				if len(refs) == 1 {
					f := scoping_reference_flags(sc, refs[0])
					testing.expectf(t, .Type in f && !(.Read in f), "declare-computed-class-fields: %s flags=%v, want Type only", name, f)
				}
			}
		}
		if rk, ok_rk := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "runtimeKey"); ok_rk {
			refs := scoping_symbol_resolved_references(sc, rk)
			testing.expectf(t, len(refs) == 1, "declare-computed-class-fields: runtimeKey expected 1 ref, got %d", len(refs))
			if len(refs) == 1 {
				f := scoping_reference_flags(sc, refs[0])
				testing.expectf(t, .Read in f && !(.Type in f), "declare-computed-class-fields: runtimeKey flags=%v, want Read only", f)
			}
		}
	}

	// G. `oxc/ts/exports/named/type-and-non-type.ts`:
	//    `export { type ToastProps, ToastViewport }` -> `ToastProps` ref is `.Type`, `ToastViewport` ref is `.Read`.
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/ts/exports/named/type-and-non-type.ts"); ok {
		sc := &sem_res.semantic.scoping
		if tp, ok_tp := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "ToastProps"); ok_tp {
			refs := scoping_symbol_resolved_references(sc, tp)
			testing.expectf(t, len(refs) == 1, "type-and-non-type: ToastProps expected 1 ref, got %d", len(refs))
			if len(refs) == 1 {
				f := scoping_reference_flags(sc, refs[0])
				testing.expectf(t, .Type in f && !(.Read in f), "type-and-non-type: ToastProps flags=%v, want Type", f)
			}
		}
		if tv, ok_tv := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "ToastViewport"); ok_tv {
			refs := scoping_symbol_resolved_references(sc, tv)
			testing.expectf(t, len(refs) == 1, "type-and-non-type: ToastViewport expected 1 ref, got %d", len(refs))
			if len(refs) == 1 {
				f := scoping_reference_flags(sc, refs[0])
				testing.expectf(t, .Read in f && !(.Type in f), "type-and-non-type: ToastViewport flags=%v, want Read", f)
			}
		}
	}

	// H. `oxc/ts/namespaces/value-module.ts`:
	//    `namespace N1 { export const A = 1; export type B = 2; } type T1 = N1.B; const T2 = N1.A;`
	//    `N1` has `.Value_Module` and 2 refs (1 `.Type`, 1 `.Read`).
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/ts/namespaces/value-module.ts"); ok {
		sc := &sem_res.semantic.scoping
		n1, ok_n1 := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "N1")
		testing.expect(t, ok_n1, "value-module: N1 must exist")
		if ok_n1 {
			testing.expect(t, .Value_Module in scoping_symbol_flags(sc, n1), "value-module: N1 must have Value_Module flag")
			refs := scoping_symbol_resolved_references(sc, n1)
			testing.expectf(t, len(refs) == 2, "value-module: N1 expected 2 refs, got %d", len(refs))
			if len(refs) == 2 {
				type_cnt := 0
				read_cnt := 0
				for r in refs {
					f := scoping_reference_flags(sc, r)
					if .Type in f {
						type_cnt += 1
					}
					if .Read in f {
						read_cnt += 1
					}
				}
				testing.expectf(
					t,
					type_cnt == 1 && read_cnt == 1,
					"value-module: N1 expected 1 Type + 1 Read ref, got type=%d read=%d",
					type_cnt,
					read_cnt,
				)
			}
		}
	}

	// I. `oxc/arguments/function-expression-name.js`:
	//    - Root `const arguments = []` has 0 refs.
	//    - `function arguments() { arguments; }` fn-expr name symbol has 0 refs (implicit `arguments` wins).
	//    - `function arguments(arguments) { arguments; return () => arguments; }` param has 2 read refs.
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/arguments/function-expression-name.js"); ok {
		sc := &sem_res.semantic.scoping
		if root_arg, ok_ra := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "arguments"); ok_ra {
			testing.expectf(
				t,
				len(scoping_symbol_resolved_references(sc, root_arg)) == 0,
				"function-expression-name: root `arguments` must have 0 refs, got %d",
				len(scoping_symbol_resolved_references(sc, root_arg)),
			)
		}
		fn_expr_refs := 0
		param_or_var_two_refs := 0
		for i in 0 ..< int(scoping_symbol_count(sc)) {
			sid := syntax.Symbol_Id(i)
			if scoping_symbol_name(sc, sid) != "arguments" {
				continue
			}
			f := scoping_symbol_flags(sc, sid)
			n := len(scoping_symbol_resolved_references(sc, sid))
			if .Function_Expression in f {
				fn_expr_refs += n
			} else if .Function_Scoped_Variable in f && n == 2 {
				param_or_var_two_refs += 1
			}
		}
		testing.expectf(
			t,
			fn_expr_refs == 0,
			"function-expression-name: `function arguments()` expr names must have 0 refs, got %d",
			fn_expr_refs,
		)
		testing.expectf(
			t,
			param_or_var_two_refs == 2,
			"function-expression-name: expected 2 `arguments` param/var symbols with 2 refs each, got %d",
			param_or_var_two_refs,
		)
	}

	// J. `oxc/arguments/types.ts`:
	//    Root `const arguments = []` receives 2 `.Type` refs (from TSFunctionType & TSMethodSignature),
	//    NOT from `declare function`, overload, or `inner()`.
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/arguments/types.ts"); ok {
		sc := &sem_res.semantic.scoping
		if root_arg, ok_ra := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "arguments"); ok_ra {
			refs := scoping_symbol_resolved_references(sc, root_arg)
			testing.expectf(t, len(refs) == 2, "arguments/types.ts: root `arguments` expected 2 Type refs, got %d", len(refs))
			for r in refs {
				f := scoping_reference_flags(sc, r)
				testing.expectf(t, .Type in f, "arguments/types.ts: ref %d flags=%v, expected Type", r, f)
			}
		}
	}

	// K. `oxc/ts/exports/default/type-alias.ts`:
	//    `type A = string; export default A;` -> `A` has 1 `.Type` ref.
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/ts/exports/default/type-alias.ts"); ok {
		sc := &sem_res.semantic.scoping
		if sym_a, ok_a := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "A"); ok_a {
			refs := scoping_symbol_resolved_references(sc, sym_a)
			testing.expectf(t, len(refs) == 1, "exports/default/type-alias.ts: `A` expected 1 ref, got %d", len(refs))
			if len(refs) == 1 {
				f := scoping_reference_flags(sc, refs[0])
				testing.expectf(t, .Type in f, "exports/default/type-alias.ts: `A` ref flags=%v, expected Type", f)
			}
		}
	}

	// L. `oxc/ts/functions/type-parameter-constraint.ts`:
	//    `export type T = number; function Foo<U extends T>() { type T = string; ... }`
	//    Outer `T` receives BOTH `U extends T` refs; inner `type T = string` has 0 refs.
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/ts/functions/type-parameter-constraint.ts"); ok {
		sc := &sem_res.semantic.scoping
		root_t, ok_rt := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "T")
		testing.expect(t, ok_rt, "type-parameter-constraint: root `T` must exist")
		if ok_rt {
			refs := scoping_symbol_resolved_references(sc, root_t)
			testing.expectf(t, len(refs) == 2, "type-parameter-constraint: root `T` expected 2 refs, got %d", len(refs))
		}
		for i in 0 ..< int(scoping_symbol_count(sc)) {
			sid := syntax.Symbol_Id(i)
			if sid != root_t && scoping_symbol_name(sc, sid) == "T" {
				testing.expectf(
					t,
					len(scoping_symbol_resolved_references(sc, sid)) == 0,
					"type-parameter-constraint: inner `type T` (sym %d) must have 0 refs, got %d",
					i,
					len(scoping_symbol_resolved_references(sc, sid)),
				)
			}
		}
	}

	// M. `oxc/ts/interfaces/computed-method-key-scope.ts`:
	//    Outer `declare const x: unique symbol` receives all 4 `[x]` computed-key refs (all `.Type`).
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/ts/interfaces/computed-method-key-scope.ts"); ok {
		sc := &sem_res.semantic.scoping
		root_x, ok_rx := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "x")
		testing.expect(t, ok_rx, "computed-method-key-scope: root `x` must exist")
		if ok_rx {
			refs := scoping_symbol_resolved_references(sc, root_x)
			testing.expectf(t, len(refs) == 4, "computed-method-key-scope: root `x` expected 4 Type refs, got %d", len(refs))
			for r in refs {
				f := scoping_reference_flags(sc, r)
				testing.expectf(t, .Type in f, "computed-method-key-scope: ref %d flags=%v, expected Type", r, f)
			}
		}
	}

	// N. `oxc/ts/interfaces/hoisted-var-then-interface.ts`:
	//    Root `var I` has 0 refs; switch-scoped `interface I` has 1 `.Type` ref (`const value: I`).
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/ts/interfaces/hoisted-var-then-interface.ts"); ok {
		sc := &sem_res.semantic.scoping
		if root_i, ok_ri := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "I"); ok_ri {
			testing.expectf(
				t,
				len(scoping_symbol_resolved_references(sc, root_i)) == 0,
				"hoisted-var-then-interface: root `var I` must have 0 refs, got %d",
				len(scoping_symbol_resolved_references(sc, root_i)),
			)
		}
		if iface_i, ok_ii := _find_symbol_by_name_in_any_scope(sc, "I", {.Interface}); ok_ii {
			refs := scoping_symbol_resolved_references(sc, iface_i)
			testing.expectf(t, len(refs) == 1, "hoisted-var-then-interface: `interface I` expected 1 Type ref, got %d", len(refs))
		}
	}

	// O. `oxc/js/assignments/member-write-target.js`:
	//    `a`, `b`, `d`, `e`, `f` have `.Member_Write_Target`; `c` and `key` do NOT.
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/js/assignments/member-write-target.js"); ok {
		sc := &sem_res.semantic.scoping
		for name in ([5]string{"a", "b", "d", "e", "f"}) {
			if sym, ok_s := find_binding_str(sc, syntax.SCOPE_ID_ROOT, name); ok_s {
				refs := scoping_symbol_resolved_references(sc, sym)
				testing.expectf(t, len(refs) > 0, "member-write-target: `%s` must have refs", name)
				for r in refs {
					f := scoping_reference_flags(sc, r)
					testing.expectf(
						t,
						.Member_Write_Target in f,
						"member-write-target: `%s` ref %d flags=%v must include Member_Write_Target",
						name,
						r,
						f,
					)
				}
			}
		}
		for name in ([2]string{"c", "key"}) {
			if sym, ok_s := find_binding_str(sc, syntax.SCOPE_ID_ROOT, name); ok_s {
				refs := scoping_symbol_resolved_references(sc, sym)
				testing.expectf(t, len(refs) > 0, "member-write-target: `%s` must have refs", name)
				for r in refs {
					f := scoping_reference_flags(sc, r)
					testing.expectf(
						t,
						!(.Member_Write_Target in f),
						"member-write-target: `%s` ref %d flags=%v must NOT include Member_Write_Target",
						name,
						r,
						f,
					)
				}
			}
		}
	}

	// P. `oxc/arguments/implicit.ts`:
	//    Root `arguments` (ConstVariable | TypeAlias) gets 3 refs: 2 Read + 1 Type (`type T = arguments`).
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/arguments/implicit.ts"); ok {
		sc := &sem_res.semantic.scoping
		if root_arg, ok_ra := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "arguments"); ok_ra {
			refs := scoping_symbol_resolved_references(sc, root_arg)
			testing.expectf(t, len(refs) == 3, "arguments/implicit.ts: root `arguments` expected 3 refs, got %d", len(refs))
			read_cnt := 0
			type_cnt := 0
			for r in refs {
				f := scoping_reference_flags(sc, r)
				if .Read in f {
					read_cnt += 1
				}
				if .Type in f {
					type_cnt += 1
				}
			}
			testing.expectf(t, read_cnt == 2 && type_cnt == 1, "arguments/implicit.ts: expected 2 Read + 1 Type, got read=%d type=%d", read_cnt, type_cnt)
		}
	}

	// Q. `oxc/ts/assignments/left-hand.ts`:
	//    `Foo! += 1; (<any>Foo) = 1; (Foo as any) = 1; (Foo satisfies any) = 1;`
	//    `Foo.bar! += 1; (<any>Foo.bar) = 1; (Foo.bar as any) = 1; (Foo.bar satisfies any) = 1;`
	//    -> 8 refs total: 1 Read|Write, 3 Write, 4 Read|Member_Write_Target.
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/ts/assignments/left-hand.ts"); ok {
		sc := &sem_res.semantic.scoping
		if sym_foo, ok_f := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "Foo"); ok_f {
			refs := scoping_symbol_resolved_references(sc, sym_foo)
			testing.expectf(t, len(refs) == 8, "ts/assignments/left-hand.ts: `Foo` expected 8 refs, got %d", len(refs))
			if len(refs) == 8 {
				testing.expect_value(t, scoping_reference_flags(sc, refs[0]), syntax.Reference_Flags{.Read, .Write})
				testing.expect_value(t, scoping_reference_flags(sc, refs[1]), syntax.Reference_Flags{.Write})
				testing.expect_value(t, scoping_reference_flags(sc, refs[2]), syntax.Reference_Flags{.Write})
				testing.expect_value(t, scoping_reference_flags(sc, refs[3]), syntax.Reference_Flags{.Write})
				for k in 4 ..< 8 {
					testing.expect_value(t, scoping_reference_flags(sc, refs[k]), syntax.Reference_Flags{.Read, .Member_Write_Target})
				}
			}
		}
	}

	// R. `oxc/ts/functions/return-type.ts` & `this-parameter.ts`:
	//    Outer `T` receives return-type and `this: T` refs, NOT inner `type T = string`.
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/ts/functions/return-type.ts"); ok {
		sc := &sem_res.semantic.scoping
		if root_t, ok_rt := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "T"); ok_rt {
			testing.expectf(
				t,
				len(scoping_symbol_resolved_references(sc, root_t)) == 2,
				"ts/functions/return-type.ts: root `T` expected 2 Type refs, got %d",
				len(scoping_symbol_resolved_references(sc, root_t)),
			)
		}
	}
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/ts/functions/this-parameter.ts"); ok {
		sc := &sem_res.semantic.scoping
		if root_t, ok_rt := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "T"); ok_rt {
			testing.expectf(
				t,
				len(scoping_symbol_resolved_references(sc, root_t)) == 1,
				"ts/functions/this-parameter.ts: root `T` expected 1 Type ref, got %d",
				len(scoping_symbol_resolved_references(sc, root_t)),
			)
		}
	}

	// S. `oxc/js/try-catch/parameters.js`:
	//    `let a = 0, A = 0; try {} catch ({ a = A, b = a }) { let A = 0; }`
	//    - Root `A` gets 1 Read ref (from `a = A`), root `a` gets 0 refs, catch `a` gets 1 Read ref (from `b = a`).
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/js/try-catch/parameters.js"); ok {
		sc := &sem_res.semantic.scoping
		if root_cap_a, ok_a := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "A"); ok_a {
			testing.expectf(
				t,
				len(scoping_symbol_resolved_references(sc, root_cap_a)) == 1,
				"try-catch/parameters.js: root `A` expected 1 Read ref, got %d",
				len(scoping_symbol_resolved_references(sc, root_cap_a)),
			)
		}
		if root_low_a, ok_a := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "a"); ok_a {
			testing.expectf(
				t,
				len(scoping_symbol_resolved_references(sc, root_low_a)) == 0,
				"try-catch/parameters.js: root `a` expected 0 refs, got %d",
				len(scoping_symbol_resolved_references(sc, root_low_a)),
			)
		}
		if catch_a, ok_ca := _find_symbol_by_name_in_any_scope(sc, "a", {.Catch_Variable}); ok_ca {
			testing.expectf(
				t,
				len(scoping_symbol_resolved_references(sc, catch_a)) == 1,
				"try-catch/parameters.js: catch `a` expected 1 Read ref, got %d",
				len(scoping_symbol_resolved_references(sc, catch_a)),
			)
		}
	}

	// T. `oxc/ts/declare-computed-class-methods.ts`:
	//    Ambient/abstract computed method keys get `.Type` (not `.Read`); `runtimeMethodKey` gets `.Read`.
	if sem_res, _, ok := _analyze_oxc_fixture(t, &a, &bag, fixtures_dir, "oxc/ts/declare-computed-class-methods.ts"); ok {
		sc := &sem_res.semantic.scoping
		for name in ([4]string{"declaredMethodKey", "declaredGetterKey", "abstractMethodKey", "abstractSetterKey"}) {
			if sym, ok_s := find_binding_str(sc, syntax.SCOPE_ID_ROOT, name); ok_s {
				refs := scoping_symbol_resolved_references(sc, sym)
				testing.expectf(t, len(refs) == 1, "declare-computed-class-methods: `%s` expected 1 ref, got %d", name, len(refs))
				if len(refs) == 1 {
					f := scoping_reference_flags(sc, refs[0])
					testing.expectf(t, .Type in f && !(.Read in f), "declare-computed-class-methods: `%s` flags=%v, want Type only", name, f)
				}
			}
		}
		if sym, ok_s := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "runtimeMethodKey"); ok_s {
			refs := scoping_symbol_resolved_references(sc, sym)
			testing.expectf(t, len(refs) == 1, "declare-computed-class-methods: runtimeMethodKey expected 1 ref, got %d", len(refs))
			if len(refs) == 1 {
				f := scoping_reference_flags(sc, refs[0])
				testing.expectf(t, .Read in f && !(.Type in f), "declare-computed-class-methods: runtimeMethodKey flags=%v, want Read only", f)
			}
		}
	}
}

// =============================================================================
// 3. Zero False Positives Across ALL 197 Oxc `misc/pass` Pure JS+TS Fixtures
// =============================================================================

@(test)
test_oxc_misc_pass_zero_false_positives_all_197 :: proc(t: ^testing.T) {
	pass_dir, found := _resolve_oxc_dir("tasks/coverage/misc/pass")
	if !found {
		log.info("Skipping test_oxc_misc_pass_zero_false_positives_all_197: references/oxc/tasks/coverage/misc/pass not present")
		return
	}
	defer delete(pass_dir, context.allocator)

	entries, dir_err := os.read_all_directory_by_path(pass_dir, context.allocator)
	testing.expectf(t, dir_err == nil, "read_all_directory_by_path(%s) failed: %v", pass_dir, dir_err)
	if dir_err != nil {
		return
	}
	defer os.file_info_slice_delete(entries, context.allocator)

	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})

	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	tested_count := 0
	js_count := 0
	ts_count := 0

	for fi in entries {
		if fi.type != .Regular || !_is_pure_js_or_ts_filename(fi.name) {
			continue
		}

		data, read_err := os.read_entire_file(fi.fullpath, context.allocator)
		testing.expectf(t, read_err == nil, "failed to read %s: %v", fi.name, read_err)
		if read_err != nil {
			continue
		}
		defer delete(data, context.allocator)

		desc, desc_ok := source.descriptor_from_path(fi.name)
		testing.expectf(t, desc_ok, "descriptor_from_path failed for %s", fi.name)
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, fi.name, string(data), desc)
		testing.expectf(t, sf_err == nil, "from_string failed for %s: %v", fi.name, sf_err)
		if sf_err != nil {
			continue
		}

		tested_count += 1
		if source.descriptor_is_ts(desc) {
			ts_count += 1
		} else {
			js_count += 1
		}

		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		parse_res := parser.parse(&a, &sf, &bag)
		parse_err_count := bag.error_count
		sem_res := analyze(&a, parse_res.program, &bag, Semantic_Options{
			build_cfg   = true,
			build_nodes = true,
			eval_enums  = true,
		})
		context.allocator = prev_alloc

		if parse_res.has_errors || parse_res.has_fatal_error || parse_err_count > 0 || sem_res.has_errors || bag.error_count > 0 {
			first_code := bag.items[0].code if len(bag.items) > 0 else diag.DIAG_NONE
			first_tag := bag.items[0].tag if len(bag.items) > 0 else ""
			first_found := bag.items[0].found if len(bag.items) > 0 else ""
			first_span := bag.items[0].span if len(bag.items) > 0 else sp.SPAN_EMPTY
			testing.expectf(
				t,
				false,
				"FALSE POSITIVE on misc/pass/%s: parse_errs=%d total_errs=%d sem_has_errors=%v first=(code=%v tag=%q found=%q span=[%d,%d))",
				fi.name,
				parse_err_count,
				bag.error_count,
				sem_res.has_errors,
				first_code,
				first_tag,
				first_found,
				first_span.start,
				first_span.end,
			)
		}

		verify_semantic_invariants(t, parse_res.program, &sem_res.semantic, fi.name, context.allocator)
	}

	testing.expectf(
		t,
		tested_count == 197 && js_count == 110 && ts_count == 87,
		"expected 197 misc/pass pure JS+TS fixtures (110 JS + 87 TS), got total=%d (js=%d, ts=%d)",
		tested_count,
		js_count,
		ts_count,
	)
}

// =============================================================================
// 4. Full Parser + Semantic Rejection on Oxc `misc/fail` Semantic Fixtures
// =============================================================================

@(test)
test_oxc_misc_fail_semantic_early_errors :: proc(t: ^testing.T) {
	fail_dir, found := _resolve_oxc_dir("tasks/coverage/misc/fail")
	if !found {
		log.info("Skipping test_oxc_misc_fail_semantic_early_errors: references/oxc/tasks/coverage/misc/fail not present")
		return
	}
	defer delete(fail_dir, context.allocator)

	// All 7 pure TS semantic-only `misc/fail` fixtures + all 23 remaining pure JS semantic `misc/fail` fixtures = 30.
	// `min_errors` checks that multi-case fail fixtures catch ALL sub-cases (not just one).
	Fail_Case :: struct {
		name:       string,
		min_errors: int,
	}
	semantic_fail_files := [?]Fail_Case{
		// 7 pure TS semantic-only fixtures
		{"arguments-eval-ambient.ts", 2},
		{"arguments-eval.ts", 13},
		{"arguments-in-static-block.ts", 1},
		{"class-method-overload-lone-surrogate-name.ts", 1},
		{"enum-member-after-string.ts", 3},
		{"export-equal-with-normal-export.ts", 2},
		{"oxc-13284.ts", 5},
		// 23 pure JS semantic early-error fixtures
		{"arrow-function-jumps.js", 4},
		{"catch-parameter-class-redeclaration.js", 1},
		{"catch-parameter-destructured-const-redeclaration.js", 1},
		{"catch-parameter-destructured-var-redeclaration.js", 1},
		{"catch-parameter-function-redeclaration-with-outer-var.cjs", 1},
		{"catch-parameter-function-redeclaration.cjs", 1},
		{"catch-parameter-function-redeclaration.js", 1},
		{"catch-parameter-let-redeclaration.js", 1},
		{"continue-label-chain-non-iteration.js", 1},
		{"duplicate-parameter-after-nested-default.cjs", 1},
		{"duplicate-private-declarations.js", 3},
		{"let-member-expression.js", 7},
		{"oxc-10159.js", 1},
		{"oxc-13284-1.js", 184},
		{"oxc-13284-2.js", 98},
		{"oxc-13323.js", 5},
		{"oxc-18231.mjs", 2},
		{"oxc-22684.js", 1},
		{"oxc-25149-strict-var-initializer.cjs", 1},
		{"oxc-5036.js", 1},
		{"oxc-7582.js", 1},
		{"strict-arguments-for-of.js", 1},
		{"strict-eval-for-in.js", 1},
	}

	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	tested_count := 0
	for fc in semantic_fail_files {
		name := fc.name
		fullpath := strings.concatenate({fail_dir, "/", name}, context.allocator)
		defer delete(fullpath, context.allocator)

		data, read_err := os.read_entire_file(fullpath, context.allocator)
		testing.expectf(t, read_err == nil, "failed to read semantic fail fixture %s: %v", name, read_err)
		if read_err != nil {
			continue
		}
		defer delete(data, context.allocator)

		desc, desc_ok := source.descriptor_from_path(name)
		testing.expectf(t, desc_ok, "descriptor_from_path failed for %s", name)
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, name, string(data), desc)
		testing.expectf(t, sf_err == nil, "from_string failed for %s: %v", name, sf_err)
		if sf_err != nil {
			continue
		}

		tested_count += 1

		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		parse_res := parser.parse(&a, &sf, &bag)
		sem_res := analyze(&a, parse_res.program, &bag, Semantic_Options{
			build_cfg   = true,
			build_nodes = true,
			eval_enums  = true,
		})
		context.allocator = prev_alloc

		has_any_err := parse_res.has_errors || parse_res.has_fatal_error || sem_res.has_errors || bag.error_count > 0
		testing.expectf(
			t,
			has_any_err,
			"MISSED ERROR on misc/fail/%s: parse + semantic reported 0 errors!",
			name,
		)
		testing.expectf(
			t,
			int(bag.error_count) >= fc.min_errors,
			"UNDER-REPORTED ERRORS on misc/fail/%s: got %d errors, expected >= %d",
			name,
			bag.error_count,
			fc.min_errors,
		)
		if name == "oxc-22684.js" {
			testing.expectf(
				t,
				bag.error_count == 1,
				"oxc-22684.js: expected exactly 1 error (no spurious duplicate default export), got %d",
				bag.error_count,
			)
		}
		verify_semantic_invariants(t, parse_res.program, &sem_res.semantic, name, context.allocator)
	}

	testing.expect_value(t, tested_count, len(semantic_fail_files))
}
