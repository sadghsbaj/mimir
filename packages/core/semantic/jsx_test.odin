package semantic

import "base:runtime"
import "core:log"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"

// =============================================================================
// Helpers
// =============================================================================

@(private = "file")
_jsx_resolve_oxc_dir :: proc(rel: string) -> (string, bool) {
	if env_root, has_env := os.lookup_env("MIMIR_OXC_ROOT", context.allocator); has_env {
		defer delete(env_root, context.allocator)
		p := strings.concatenate({env_root, "/", rel}, context.allocator)
		if os.is_directory(p) {
			return p, true
		}
		delete(p, context.allocator)
	}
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
_collect_jsx_fixtures_recursive :: proc(t: ^testing.T, dir: string, out: ^[dynamic]string) {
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
			_collect_jsx_fixtures_recursive(t, fi.fullpath, out)
		} else if fi.type == .Regular && (strings.has_suffix(fi.name, ".jsx") || strings.has_suffix(fi.name, ".tsx")) {
			_, _ = append(out, strings.clone(fi.fullpath, context.allocator))
		}
	}
}

@(private = "file")
_find_root_symbol_refs :: proc(
	sem: ^Semantic,
	name: string,
) -> (
	found: bool,
	ref_count: int,
	has_read: bool,
	has_type: bool,
) {
	sc := &sem.scoping
	sym_id, ok := find_binding_str(sc, syntax.SCOPE_ID_ROOT, name)
	if !ok {
		return false, 0, false, false
	}
	refs := scoping_symbol_resolved_references(sc, sym_id)
	for r_id in refs {
		flags := scoping_reference_flags(sc, r_id)
		if .Read in flags {
			has_read = true
		}
		if .Type in flags {
			has_type = true
		}
	}
	return true, len(refs), has_read, has_type
}

@(private = "file")
_analyze_jsx_src :: proc(
	t: ^testing.T,
	a: ^arena.Arena,
	bag: ^diag.Diag_Bag,
	src: string,
	desc: source.Source_Descriptor,
	loc := #caller_location,
) -> (
	sem_res: Semantic_Result,
	parse_res: parser.Parse_Result,
) {
	arena.reset(a)
	_ = diag.bag_init(bag, {}, arena.allocator(a))
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "test.tsx", src, desc)
	testing.expectf(t, sf_err == nil, "from_string failed: %v", sf_err, loc = loc)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	parse_res = parser.parse(a, &sf, bag)
	sem_res = analyze(a, parse_res.program, bag, Semantic_Options{
		build_nodes = true,
		build_cfg   = true,
		eval_enums  = true,
	})
	context.allocator = prev_alloc
	return sem_res, parse_res
}

// =============================================================================
// 1. ALL 21 Oxc Semantic JSX/TSX Fixtures (oxc/jsx + typescript-eslint/jsx)
// =============================================================================

@(test)
test_oxc_semantic_jsx_fixtures_all_21 :: proc(t: ^testing.T) {
	fixtures_dir, found := _jsx_resolve_oxc_dir("crates/oxc_semantic/tests/fixtures")
	if !found {
		log.info("Skipping test_oxc_semantic_jsx_fixtures_all_21: references/oxc/crates/oxc_semantic/tests/fixtures not present")
		return
	}
	defer delete(fixtures_dir, context.allocator)

	oxc_jsx := strings.concatenate({fixtures_dir, "/oxc/jsx"}, context.allocator)
	ts_jsx := strings.concatenate({fixtures_dir, "/typescript-eslint/jsx"}, context.allocator)
	defer {
		delete(oxc_jsx, context.allocator)
		delete(ts_jsx, context.allocator)
	}

	files := make([dynamic]string, 0, 32, context.allocator)
	defer {
		for s in files {
			delete(s, context.allocator)
		}
		delete(files)
	}
	if os.is_directory(oxc_jsx) {
		_collect_jsx_fixtures_recursive(t, oxc_jsx, &files)
	}
	if os.is_directory(ts_jsx) {
		_collect_jsx_fixtures_recursive(t, ts_jsx, &files)
	}

	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	for fullpath in files {
		data, read_err := os.read_entire_file(fullpath, context.allocator)
		testing.expectf(t, read_err == nil, "failed to read %s: %v", fullpath, read_err)
		if read_err != nil {
			continue
		}
		defer delete(data, context.allocator)

		desc, desc_ok := source.descriptor_from_path(fullpath)
		testing.expectf(t, desc_ok && source.descriptor_is_jsx(desc), "[%s] must resolve as JSX/TSX", fullpath)
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, fullpath, string(data), desc)
		testing.expectf(t, sf_err == nil, "[%s] from_string failed: %v", fullpath, sf_err)
		if sf_err != nil {
			continue
		}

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

		testing.expectf(
			t,
			!parse_res.has_errors && !sem_res.has_errors && len(bag.items) == 0,
			"[%s] unexpected diagnostics: parse_err=%v sem_err=%v count=%d (first=%v)",
			fullpath,
			parse_res.has_errors,
			sem_res.has_errors,
			len(bag.items),
			bag.items[0] if len(bag.items) > 0 else diag.Diagnostic{},
		)
		verify_semantic_invariants(t, parse_res.program, &sem_res.semantic, fullpath, context.allocator)
	}

	testing.expect_value(t, len(files), 21)
}

// =============================================================================
// 2. Differential Oxc `.snap` Parity Checks on JSX Symbol Resolution
// =============================================================================

@(test)
test_jsx_semantic_reference_parity :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)
	bag: diag.Diag_Bag

	// 1. Opening + closing component tag -> 2 Read references (matches oxc/jsx/element-name.snap).
	{
		sem_res, parse_res := _analyze_jsx_src(t, &a, &bag, "let Component = () => <div></div>;\n<Component></Component>;", source.descriptor_jsx(.Module))
		testing.expect(t, !parse_res.has_errors && !sem_res.has_errors)
		ok, n, has_read, _ := _find_root_symbol_refs(&sem_res.semantic, "Component")
		testing.expect(t, ok && n == 2 && has_read, "Component must have 2 Read references (open + close)")
	}

	// 2. Member expression tag -> root referenced twice (matches oxc/jsx/member-expression.snap).
	{
		sem_res, parse_res := _analyze_jsx_src(t, &a, &bag, "let A = {};\n<A.B.C></A.B.C>;", source.descriptor_jsx(.Module))
		testing.expect(t, !parse_res.has_errors && !sem_res.has_errors)
		ok, n, has_read, _ := _find_root_symbol_refs(&sem_res.semantic, "A")
		testing.expect(t, ok && n == 2 && has_read, "A must have 2 Read references")
	}

	// 3. Intrinsic tag `<div />` creates ZERO references (matches component-intrinsic-name.snap).
	{
		sem_res, _ := _analyze_jsx_src(t, &a, &bag, "function div() {}\n<div />;", source.descriptor_tsx(.Module))
		ok, n, _, _ := _find_root_symbol_refs(&sem_res.semantic, "div")
		testing.expect(t, ok && n == 0, "intrinsic <div> must NOT reference function div()")
	}

	// 4. Lowercase member root `<x.Foo />` STILL creates a Read ref to `x` and 0 refs to `Foo` (matches component-namespaced2.snap).
	{
		sem_res, _ := _analyze_jsx_src(t, &a, &bag, "const x = { Foo() {} };\nconst Foo = 1;\n<x.Foo />;", source.descriptor_tsx(.Module))
		ok_x, n_x, has_read_x, _ := _find_root_symbol_refs(&sem_res.semantic, "x")
		ok_f, n_f, _, _ := _find_root_symbol_refs(&sem_res.semantic, "Foo")
		testing.expect(t, ok_x && n_x == 1 && has_read_x, "lowercase member root x must be Read-referenced")
		testing.expect(t, ok_f && n_f == 0, "member property Foo must NOT reference const Foo")
	}

	// 5. Attributes, spreads, children, fragments, text, and generic type args.
	{
		src := `
			type T = number;
			const Comp = (p: any) => p;
			const attr = 1;
			const val = 2;
			const spread = {};
			const child = 3;
			const TextIdent = 4;
			<Comp<T> attr={val} {...spread}>{child}<>{TextIdent}TextIdent</></Comp>;
		`
		sem_res, parse_res := _analyze_jsx_src(t, &a, &bag, src, source.descriptor_tsx(.Module))
		testing.expect(t, !parse_res.has_errors && !sem_res.has_errors)

		_, n_t, has_read_t, has_type_t := _find_root_symbol_refs(&sem_res.semantic, "T")
		testing.expect(t, n_t == 1 && !has_read_t && has_type_t, "type arg T must have 1 Type reference")

		_, n_comp, has_read_c, _ := _find_root_symbol_refs(&sem_res.semantic, "Comp")
		testing.expect(t, n_comp == 2 && has_read_c, "Comp must have 2 Read references")

		_, n_attr, _, _ := _find_root_symbol_refs(&sem_res.semantic, "attr")
		testing.expect_value(t, n_attr, 0)

		_, n_val, has_read_v, _ := _find_root_symbol_refs(&sem_res.semantic, "val")
		testing.expect(t, n_val == 1 && has_read_v, "val must have 1 Read reference")

		_, n_sp, has_read_sp, _ := _find_root_symbol_refs(&sem_res.semantic, "spread")
		testing.expect(t, n_sp == 1 && has_read_sp, "spread must have 1 Read reference")

		_, n_ch, has_read_ch, _ := _find_root_symbol_refs(&sem_res.semantic, "child")
		testing.expect(t, n_ch == 1 && has_read_ch, "child must have 1 Read reference")

		// `{TextIdent}` references TextIdent once; raw JSX text `TextIdent` does NOT.
		_, n_ti, has_read_ti, _ := _find_root_symbol_refs(&sem_res.semantic, "TextIdent")
		testing.expect(t, n_ti == 1 && has_read_ti, "only expression container {TextIdent} creates a reference")
	}

	// 6. Nested arrow scope inside JSX attribute expression resolves to arrow parameter, NOT root unresolved.
	{
		src := "const List = (p: any) => p;\n<List render={(item: string) => <span>{item}</span>} />;"
		sem_res, parse_res := _analyze_jsx_src(t, &a, &bag, src, source.descriptor_tsx(.Module))
		testing.expect(t, !parse_res.has_errors && !sem_res.has_errors)
		sc := &sem_res.semantic.scoping
		item_unresolved := scoping_root_unresolved_str(sc, "item")
		testing.expect_value(t, len(item_unresolved), 0)
		// Verify arrow scope has `item` with 1 resolved Read reference.
		found_item := false
		for sym_idx in 0 ..< int(scoping_symbol_count(sc)) {
			sid := syntax.Symbol_Id(sym_idx)
			if scoping_symbol_name(sc, sid) == "item" {
				refs := scoping_symbol_resolved_references(sc, sid)
				testing.expect_value(t, len(refs), 1)
				found_item = true
			}
		}
		testing.expect(t, found_item, "expected symbol `item` in arrow scope")
	}
}

// =============================================================================
// 3. Semantic JS Checks: JSX Attribute Legacy Escapes & Duplicate Attributes
// =============================================================================

@(test)
test_jsx_semantic_checks_octal_and_duplicate_attrs :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)
	bag: diag.Diag_Bag

	// 1. Legacy octal-like escape inside JSX string attribute is VALID in strict mode / ES module!
	{
		src := "export {};\n<Component mask=\"+4\\9 99\" other=\"\\07\" />;"
		sem_res, parse_res := _analyze_jsx_src(t, &a, &bag, src, source.descriptor_tsx(.Module))
		testing.expectf(t, !parse_res.has_errors && !sem_res.has_errors && len(bag.items) == 0, "JSX attr legacy escapes must be allowed, got %v", bag.items)
	}

	// 2. Legacy octal escape inside JS string literal inside `{...}` attribute expression IS still an error in strict mode!
	{
		src := "\"use strict\";\n<Component mask={\"+4\\9 99\"} />;"
		sem_res, _ := _analyze_jsx_src(t, &a, &bag, src, source.descriptor_tsx(.Script))
		testing.expect(t, sem_res.has_errors && len(bag.items) > 0 && bag.items[0].code == diag.DIAG_S_STRICT_LITERAL)
	}

	// 3. Duplicate attribute names on same opening element -> DIAG_S_JSX_DUPLICATE_ATTR.
	{
		sem_res, _ := _analyze_jsx_src(t, &a, &bag, "<div id=\"a\" id=\"b\" />;", source.descriptor_tsx(.Module))
		testing.expect(t, sem_res.has_errors && len(bag.items) == 1 && bag.items[0].code == diag.DIAG_S_JSX_DUPLICATE_ATTR)
	}

	// 4. Duplicate namespaced attributes -> DIAG_S_JSX_DUPLICATE_ATTR; distinct namespaces -> OK.
	{
		sem_res, _ := _analyze_jsx_src(t, &a, &bag, "<svg xlink:href=\"a\" xlink:href=\"b\" />;", source.descriptor_tsx(.Module))
		testing.expect(t, sem_res.has_errors && len(bag.items) == 1 && bag.items[0].code == diag.DIAG_S_JSX_DUPLICATE_ATTR)

		sem_ok, _ := _analyze_jsx_src(t, &a, &bag, "<svg href=\"a\" xlink:href=\"b\" xml:href=\"c\" />;", source.descriptor_tsx(.Module))
		testing.expect(t, !sem_ok.has_errors && len(bag.items) == 0)
	}

	// 5. Large opening element (>16 attributes) duplicate check overflow path.
	{
		src := "<div a1 a2 a3 a4 a5 a6 a7 a8 a9 a10 a11 a12 a13 a14 a15 a16 a17 a3 />;"
		sem_res, _ := _analyze_jsx_src(t, &a, &bag, src, source.descriptor_tsx(.Module))
		testing.expect(t, sem_res.has_errors && len(bag.items) == 1 && bag.items[0].code == diag.DIAG_S_JSX_DUPLICATE_ATTR)
	}
}
