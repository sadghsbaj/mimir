package mimir_refactor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// =============================================================================
// Test Fixture Helpers (Zero Leaks under ODIN_TEST_FAIL_ON_BAD_MEMORY=true)
// =============================================================================

@(private = "file")
_make_temp_ws :: proc(t: ^testing.T, tag: string) -> string {
	ns := time.to_unix_nanoseconds(time.now())
	pid := os.get_pid()
	dir := fmt.aprintf("/tmp/mimir-rename-test-%s-%d-%d", tag, pid, ns, allocator = context.allocator)
	err := os.make_directory_all(dir)
	testing.expect_value(t, err, nil)
	return dir
}

@(private = "file")
_cleanup_temp_ws :: proc(dir: string) {
	if len(dir) == 0 {
		return
	}
	_ = os.remove_all(dir)
	delete(dir, context.allocator)
}

@(private = "file")
_write_ws_file :: proc(t: ^testing.T, root: string, rel: string, content: string) {
	full, jerr := os.join_path({root, rel}, context.allocator)
	testing.expect_value(t, jerr, nil)
	defer delete(full, context.allocator)

	parent, _ := os.split_path(full)
	if len(parent) > 0 {
		_ = os.make_directory_all(parent)
	}
	werr := os.write_entire_file(full, content)
	testing.expect_value(t, werr, nil)
}

@(private = "file")
_read_ws_file :: proc(t: ^testing.T, root: string, rel: string) -> string {
	full, jerr := os.join_path({root, rel}, context.allocator)
	testing.expect_value(t, jerr, nil)
	defer delete(full, context.allocator)

	data, rerr := os.read_entire_file(full, context.allocator)
	testing.expect_value(t, rerr, nil)
	return string(data)
}

// =============================================================================
// 1. Multi-File TS + Barrel + Alias + Star + NS + Svelte + Astro + Round-Trip
// =============================================================================

@(test)
test_rename_multifile_ts_barrel_svelte_astro_and_roundtrip :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "multifile")
	defer _cleanup_temp_ws(root)

	orig_math := "export function calcTax(amount: number): number {\n\treturn amount * 0.2;\n}\n"
	orig_barrel := "export { calcTax } from \"./math\";\n"
	orig_alias_barrel := "export { calcTax as computeDuty } from \"./math\";\n"
	orig_star_barrel := "export * from \"./math\";\n"
	orig_direct := "import { calcTax } from \"./barrel\";\nexport const total = calcTax(100);\n"
	orig_imp_alias := "import { calcTax as myTax } from \"./star_barrel\";\nexport const v = myTax(50);\n"
	orig_ns := "import * as M from \"./math\";\nexport const n = M.calcTax(10);\n"
	orig_keep_alias := "import { computeDuty } from \"./alias_barrel\";\nexport const d = computeDuty(20);\n"
	orig_svelte := "<script lang=\"ts\">\nimport { calcTax } from \"./barrel\";\nconst price = calcTax(42);\n</script>\n<p>{calcTax(10)} {price}</p>\n"
	orig_astro := "---\nimport { calcTax } from \"./math\";\nconst val = calcTax(7);\n---\n<span>{calcTax(3)} {val}</span>\n"

	_write_ws_file(t, root, "src/math.ts", orig_math)
	_write_ws_file(t, root, "src/barrel.ts", orig_barrel)
	_write_ws_file(t, root, "src/alias_barrel.ts", orig_alias_barrel)
	_write_ws_file(t, root, "src/star_barrel.ts", orig_star_barrel)
	_write_ws_file(t, root, "src/consumer_direct.ts", orig_direct)
	_write_ws_file(t, root, "src/consumer_alias.ts", orig_imp_alias)
	_write_ws_file(t, root, "src/consumer_ns.ts", orig_ns)
	_write_ws_file(t, root, "src/consumer_keep_alias.ts", orig_keep_alias)
	_write_ws_file(t, root, "src/Widget.svelte", orig_svelte)
	_write_ws_file(t, root, "src/Page.astro", orig_astro)

	// Step 1: Forward rename `calcTax` -> `computeTax`.
	res, err := run_rename(Rename_Options{
		project_root = root,
		target       = "src/math.ts#calcTax",
		new_name     = "computeTax",
	}, context.allocator)
	defer rename_result_destroy(&res)

	testing.expect_value(t, err, Rename_Error.None)
	testing.expect_value(t, res.verified, true)
	testing.expect_value(t, res.old_name, "calcTax")
	testing.expect_value(t, res.new_name, "computeTax")

	got_math := _read_ws_file(t, root, "src/math.ts")
	defer delete(got_math, context.allocator)
	testing.expect_value(t, got_math, "export function computeTax(amount: number): number {\n\treturn amount * 0.2;\n}\n")

	got_barrel := _read_ws_file(t, root, "src/barrel.ts")
	defer delete(got_barrel, context.allocator)
	testing.expect_value(t, got_barrel, "export { computeTax } from \"./math\";\n")

	got_alias_barrel := _read_ws_file(t, root, "src/alias_barrel.ts")
	defer delete(got_alias_barrel, context.allocator)
	testing.expect_value(t, got_alias_barrel, "export { computeTax as computeDuty } from \"./math\";\n")

	got_star := _read_ws_file(t, root, "src/star_barrel.ts")
	defer delete(got_star, context.allocator)
	testing.expect_value(t, got_star, orig_star_barrel)

	got_direct := _read_ws_file(t, root, "src/consumer_direct.ts")
	defer delete(got_direct, context.allocator)
	testing.expect_value(t, got_direct, "import { computeTax } from \"./barrel\";\nexport const total = computeTax(100);\n")

	got_imp_alias := _read_ws_file(t, root, "src/consumer_alias.ts")
	defer delete(got_imp_alias, context.allocator)
	testing.expect_value(t, got_imp_alias, "import { computeTax as myTax } from \"./star_barrel\";\nexport const v = myTax(50);\n")

	got_ns := _read_ws_file(t, root, "src/consumer_ns.ts")
	defer delete(got_ns, context.allocator)
	testing.expect_value(t, got_ns, "import * as M from \"./math\";\nexport const n = M.computeTax(10);\n")

	got_keep_alias := _read_ws_file(t, root, "src/consumer_keep_alias.ts")
	defer delete(got_keep_alias, context.allocator)
	testing.expect_value(t, got_keep_alias, orig_keep_alias)

	got_svelte := _read_ws_file(t, root, "src/Widget.svelte")
	defer delete(got_svelte, context.allocator)
	testing.expect_value(t, got_svelte, "<script lang=\"ts\">\nimport { computeTax } from \"./barrel\";\nconst price = computeTax(42);\n</script>\n<p>{computeTax(10)} {price}</p>\n")

	got_astro := _read_ws_file(t, root, "src/Page.astro")
	defer delete(got_astro, context.allocator)
	testing.expect_value(t, got_astro, "---\nimport { computeTax } from \"./math\";\nconst val = computeTax(7);\n---\n<span>{computeTax(3)} {val}</span>\n")

	// Step 2: Round-trip rename via barrel target `src/barrel.ts#computeTax` -> `calcTax`!
	// Tests `canonical_symbol_id` following AND byte-exact round-trip invariant!
	rt_res, rt_err := run_rename(Rename_Options{
		project_root = root,
		target       = "src/barrel.ts#computeTax",
		new_name     = "calcTax",
	}, context.allocator)
	defer rename_result_destroy(&rt_res)

	testing.expect_value(t, rt_err, Rename_Error.None)
	testing.expect_value(t, rt_res.target_path, "src/math.ts")
	testing.expect_value(t, rt_res.verified, true)

	rt_math := _read_ws_file(t, root, "src/math.ts")
	defer delete(rt_math, context.allocator)
	testing.expect_value(t, rt_math, orig_math)

	rt_barrel := _read_ws_file(t, root, "src/barrel.ts")
	defer delete(rt_barrel, context.allocator)
	testing.expect_value(t, rt_barrel, orig_barrel)

	rt_alias_barrel := _read_ws_file(t, root, "src/alias_barrel.ts")
	defer delete(rt_alias_barrel, context.allocator)
	testing.expect_value(t, rt_alias_barrel, orig_alias_barrel)

	rt_direct := _read_ws_file(t, root, "src/consumer_direct.ts")
	defer delete(rt_direct, context.allocator)
	testing.expect_value(t, rt_direct, orig_direct)

	rt_imp_alias := _read_ws_file(t, root, "src/consumer_alias.ts")
	defer delete(rt_imp_alias, context.allocator)
	testing.expect_value(t, rt_imp_alias, orig_imp_alias)

	rt_ns := _read_ws_file(t, root, "src/consumer_ns.ts")
	defer delete(rt_ns, context.allocator)
	testing.expect_value(t, rt_ns, orig_ns)

	rt_svelte := _read_ws_file(t, root, "src/Widget.svelte")
	defer delete(rt_svelte, context.allocator)
	testing.expect_value(t, rt_svelte, orig_svelte)

	rt_astro := _read_ws_file(t, root, "src/Page.astro")
	defer delete(rt_astro, context.allocator)
	testing.expect_value(t, rt_astro, orig_astro)
}

// =============================================================================
// 2. ALL Shorthand Expansions & Export Default Preservation
// =============================================================================

@(test)
test_rename_shorthand_expansions_and_export_default :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "shorthand")
	defer _cleanup_temp_ws(root)

	// Object literal shorthand `{ foo }` -> `{ foo: bar }`
	_write_ws_file(t, root, "src/obj.ts", "const foo = 123;\nexport const payload = { foo, doubled: foo * 2 };\n")

	// Destructuring shorthand `const { alpha } = src` -> `const { alpha: beta } = src`
	_write_ws_file(t, root, "src/destr.ts", "const src = { alpha: 1 };\nconst { alpha } = src;\nexport const out = alpha + 1;\n")

	// Svelte `$props()` destructuring + `<Child {title} />` shorthand attribute expansion!
	_write_ws_file(t, root, "src/Child.svelte", "<script lang=\"ts\">\nlet { title } = $props();\n</script>\n<h1>{title}</h1>\n")
	_write_ws_file(t, root, "src/Panel.svelte", "<script lang=\"ts\">\nimport Child from \"./Child.svelte\";\nlet { title } = $props();\n</script>\n<Child {title} />\n<span>{title}</span>\n")

	// Default export local ident vs arbitrary consumer default import name
	orig_def_user := "import customName from \"./def\";\nexport const res = customName();\n"
	_write_ws_file(t, root, "src/def.ts", "function oldFn() {\n\treturn 42;\n}\nexport default oldFn;\n")
	_write_ws_file(t, root, "src/def_user.ts", orig_def_user)

	// 2a. Object literal shorthand
	r1, e1 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/obj.ts#foo",
		new_name     = "bar",
	}, context.allocator)
	defer rename_result_destroy(&r1)
	testing.expect_value(t, e1, Rename_Error.None)

	got_obj := _read_ws_file(t, root, "src/obj.ts")
	defer delete(got_obj, context.allocator)
	testing.expect_value(t, got_obj, "const bar = 123;\nexport const payload = { foo: bar, doubled: bar * 2 };\n")

	// 2b. Destructuring shorthand
	r2, e2 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/destr.ts#alpha",
		new_name     = "beta",
	}, context.allocator)
	defer rename_result_destroy(&r2)
	testing.expect_value(t, e2, Rename_Error.None)

	got_destr := _read_ws_file(t, root, "src/destr.ts")
	defer delete(got_destr, context.allocator)
	testing.expect_value(t, got_destr, "const src = { alpha: 1 };\nconst { alpha: beta } = src;\nexport const out = beta + 1;\n")

	// 2c. Svelte `$props()` destructuring + `<Child {title} />` -> `<Child title={heading} />`
	r3, e3 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/Panel.svelte#title",
		new_name     = "heading",
	}, context.allocator)
	defer rename_result_destroy(&r3)
	testing.expect_value(t, e3, Rename_Error.None)

	got_panel := _read_ws_file(t, root, "src/Panel.svelte")
	defer delete(got_panel, context.allocator)
	testing.expect_value(t, got_panel, "<script lang=\"ts\">\nimport Child from \"./Child.svelte\";\nlet { title: heading } = $props();\n</script>\n<Child title={heading} />\n<span>{heading}</span>\n")

	// 2d. `export default oldFn` renames local + export default, leaves `import customName` untouched!
	r4, e4 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/def.ts#oldFn",
		new_name     = "newFn",
	}, context.allocator)
	defer rename_result_destroy(&r4)
	testing.expect_value(t, e4, Rename_Error.None)

	got_def := _read_ws_file(t, root, "src/def.ts")
	defer delete(got_def, context.allocator)
	testing.expect_value(t, got_def, "function newFn() {\n\treturn 42;\n}\nexport default newFn;\n")

	got_def_user := _read_ws_file(t, root, "src/def_user.ts")
	defer delete(got_def_user, context.allocator)
	testing.expect_value(t, got_def_user, orig_def_user)
}

// =============================================================================
// 3. Scope Collision & Shadowing Hard Refusal (0 Bytes Touched on Disk!)
// =============================================================================

@(test)
test_rename_scope_collision_and_shadowing_refusal :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "collision")
	defer _cleanup_temp_ws(root)

	orig_same := "export const foo = 1;\nexport const bar = 2;\n"
	orig_inner := "export function alpha() { return 1; }\nexport function use() {\n\tconst beta = 2;\n\treturn alpha() + beta;\n}\n"
	orig_outer := "const gamma = () => 10;\nexport function run() {\n\tconst delta = () => 1;\n\treturn delta() + gamma();\n}\n"
	orig_xa := "export function shared() { return 1; }\n"
	orig_xb := "import { shared } from \"./xa\";\nconst taken = 9;\nexport const z = shared() + taken;\n"

	_write_ws_file(t, root, "src/same.ts", orig_same)
	_write_ws_file(t, root, "src/inner.ts", orig_inner)
	_write_ws_file(t, root, "src/outer.ts", orig_outer)
	_write_ws_file(t, root, "src/xa.ts", orig_xa)
	_write_ws_file(t, root, "src/xb.ts", orig_xb)

	// 3a. Same-scope collision: `foo` -> `bar`
	r1, e1 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/same.ts#foo",
		new_name     = "bar",
	}, context.allocator)
	defer rename_result_destroy(&r1)
	testing.expect_value(t, e1, Rename_Error.Scope_Collision)
	testing.expect(t, len(r1.collisions) > 0, "expected collision record")
	got_same := _read_ws_file(t, root, "src/same.ts")
	defer delete(got_same, context.allocator)
	testing.expect_value(t, got_same, orig_same)

	// 3b. Inner-scope capture: `alpha` -> `beta` (shadowed by `const beta = 2` where `alpha()` is called)
	r2, e2 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/inner.ts#alpha",
		new_name     = "beta",
	}, context.allocator)
	defer rename_result_destroy(&r2)
	testing.expect_value(t, e2, Rename_Error.Scope_Collision)
	testing.expect(t, len(r2.collisions) > 0, "expected inner-capture collision")
	testing.expect_value(t, r2.collisions[0].line, u32(3))
	got_inner := _read_ws_file(t, root, "src/inner.ts")
	defer delete(got_inner, context.allocator)
	testing.expect_value(t, got_inner, orig_inner)

	// 3c. Outer-reference capture: `delta` -> `gamma` (would shadow outer `const gamma = () => 10`)
	r3, e3 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/outer.ts#run.delta",
		new_name     = "gamma",
	}, context.allocator)
	defer rename_result_destroy(&r3)
	testing.expect_value(t, e3, Rename_Error.Scope_Collision)
	testing.expect(t, len(r3.collisions) > 0, "expected outer-reference capture collision")
	got_outer := _read_ws_file(t, root, "src/outer.ts")
	defer delete(got_outer, context.allocator)
	testing.expect_value(t, got_outer, orig_outer)

	// 3d. Cross-file importer collision: `xa.ts#shared` -> `taken` collides in `xb.ts` -> 0 bytes written to EITHER file!
	r4, e4 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/xa.ts#shared",
		new_name     = "taken",
	}, context.allocator)
	defer rename_result_destroy(&r4)
	testing.expect_value(t, e4, Rename_Error.Scope_Collision)
	testing.expect(t, len(r4.collisions) > 0, "expected cross-file collision")
	testing.expect_value(t, r4.collisions[0].rel_path, "src/xb.ts")

	got_xa := _read_ws_file(t, root, "src/xa.ts")
	defer delete(got_xa, context.allocator)
	testing.expect_value(t, got_xa, orig_xa)

	got_xb := _read_ws_file(t, root, "src/xb.ts")
	defer delete(got_xb, context.allocator)
	testing.expect_value(t, got_xb, orig_xb)
}

// =============================================================================
// 4. Invalid Identifier / Keyword / Unsupported Kind / No-Op Guards
// =============================================================================

@(test)
test_rename_invalid_identifiers_and_unsupported_kinds :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "invalid")
	defer _cleanup_temp_ws(root)

	orig_ts := "export function helper() { return 1; }\n"
	_write_ws_file(t, root, "src/helper.ts", orig_ts)
	_write_ws_file(t, root, "README.md", "# Project Title\n")

	bad_names := [?]string{"return", "class", "default", "await", "123bad", "foo-bar", "#priv", "--css"}
	for bad in bad_names {
		res, err := run_rename(Rename_Options{
			project_root = root,
			target       = "src/helper.ts#helper",
			new_name     = bad,
		}, context.allocator)
		testing.expect_value(t, err, Rename_Error.Invalid_New_Name)
		rename_result_destroy(&res)
	}

	// Verify 0 bytes touched!
	got_ts := _read_ws_file(t, root, "src/helper.ts")
	defer delete(got_ts, context.allocator)
	testing.expect_value(t, got_ts, orig_ts)

	// No-op when `newName == oldName`
	noop_res, noop_err := run_rename(Rename_Options{
		project_root = root,
		target       = "src/helper.ts#helper",
		new_name     = "helper",
	}, context.allocator)
	defer rename_result_destroy(&noop_res)
	testing.expect_value(t, noop_err, Rename_Error.None)
	testing.expect_value(t, noop_res.no_op, true)

	// Unsupported symbol kind (Markdown `.Heading`)
	hd_res, hd_err := run_rename(Rename_Options{
		project_root = root,
		target       = "README.md#Project Title",
		new_name     = "newTitle",
	}, context.allocator)
	defer rename_result_destroy(&hd_res)
	testing.expect_value(t, hd_err, Rename_Error.Unsupported_Kind)
	testing.expect(t, strings.contains(hd_res.error_detail, "not supported"), "expected actionable unsupported-kind message")
}

// =============================================================================
// 5. Class Member (`this.persist()` & `this.#secret()`) + Heuristic Reporting
// =============================================================================

@(test)
test_rename_class_members_and_private_fields :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "classmem")
	defer _cleanup_temp_ws(root)

	orig_store := "export class Store {\n\t#secret() { return 42; }\n\tpersist() { return this.#secret(); }\n\tsave() { return this.persist(); }\n}\nexport function external(x: any) { return x.persist(); }\n"
	_write_ws_file(t, root, "src/store.ts", orig_store)

	// 5a. Rename `Store.persist` -> `flush`:
	//     - `persist()` and `this.persist()` renamed
	//     - `x.persist()` NOT touched and reported in `skipped_heuristic`!
	r1, e1 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/store.ts#Store.persist",
		new_name     = "flush",
	}, context.allocator)
	defer rename_result_destroy(&r1)
	testing.expect_value(t, e1, Rename_Error.None)
	testing.expect(t, len(r1.skipped_heuristic) >= 1, "expected external x.persist() in skipped_heuristic")

	got1 := _read_ws_file(t, root, "src/store.ts")
	defer delete(got1, context.allocator)
	testing.expect_value(
		t,
		got1,
		"export class Store {\n\t#secret() { return 42; }\n\tflush() { return this.#secret(); }\n\tsave() { return this.flush(); }\n}\nexport function external(x: any) { return x.persist(); }\n",
	)

	// 5b. Rename `Store.#secret` -> `#token` (must start with `#`!)
	bad_priv_res, bad_priv_err := run_rename(Rename_Options{
		project_root = root,
		target       = "src/store.ts#Store.#secret",
		new_name     = "token",
	}, context.allocator)
	testing.expect_value(t, bad_priv_err, Rename_Error.Invalid_New_Name)
	rename_result_destroy(&bad_priv_res)

	r2, e2 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/store.ts#Store.#secret",
		new_name     = "#token",
	}, context.allocator)
	defer rename_result_destroy(&r2)
	testing.expect_value(t, e2, Rename_Error.None)

	got2 := _read_ws_file(t, root, "src/store.ts")
	defer delete(got2, context.allocator)
	testing.expect_value(
		t,
		got2,
		"export class Store {\n\t#token() { return 42; }\n\tflush() { return this.#token(); }\n\tsave() { return this.flush(); }\n}\nexport function external(x: any) { return x.persist(); }\n",
	)

	// 5c. Class member collision: `Store.flush` -> `save` refused!
	r3, e3 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/store.ts#Store.flush",
		new_name     = "save",
	}, context.allocator)
	defer rename_result_destroy(&r3)
	testing.expect_value(t, e3, Rename_Error.Scope_Collision)
}

// =============================================================================
// 6. CSS `--brand` -> `--accent` + Cross-File Heuristic Reporting
// =============================================================================

@(test)
test_rename_css_custom_property :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "cssvar")
	defer _cleanup_temp_ws(root)

	orig_tokens := ":root {\n\t--brand: #ff0066;\n}\n.btn {\n\tcolor: var(--brand);\n}\n"
	orig_other := ".card {\n\tborder-color: var(--brand);\n}\n"
	_write_ws_file(t, root, "src/tokens.css", orig_tokens)
	_write_ws_file(t, root, "src/other.css", orig_other)

	// Invalid CSS var name rejected cleanly
	bad_res, bad_err := run_rename(Rename_Options{
		project_root = root,
		target       = "src/tokens.css#--brand",
		new_name     = "accent",
	}, context.allocator)
	testing.expect_value(t, bad_err, Rename_Error.Invalid_New_Name)
	rename_result_destroy(&bad_res)

	// Valid CSS var rename: declaration + same-file `var(--brand)` updated; cross-file reported in `skipped_heuristic`!
	res, err := run_rename(Rename_Options{
		project_root = root,
		target       = "src/tokens.css#--brand",
		new_name     = "--accent",
	}, context.allocator)
	defer rename_result_destroy(&res)

	testing.expect_value(t, err, Rename_Error.None)
	testing.expect(t, len(res.skipped_heuristic) >= 1, "expected cross-file var(--brand) in skipped_heuristic")
	testing.expect_value(t, res.skipped_heuristic[0].rel_path, "src/other.css")

	got_tokens := _read_ws_file(t, root, "src/tokens.css")
	defer delete(got_tokens, context.allocator)
	testing.expect_value(t, got_tokens, ":root {\n\t--accent: #ff0066;\n}\n.btn {\n\tcolor: var(--accent);\n}\n")

	got_other := _read_ws_file(t, root, "src/other.css")
	defer delete(got_other, context.allocator)
	testing.expect_value(t, got_other, orig_other)
}

// =============================================================================
// 7. Dry-Run Non-Mutation, Ambiguous Bare Target, Svelte Snippet & TS Types
// =============================================================================

@(test)
test_rename_dry_run_ambiguous_snippet_and_ts_types :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "misc")
	defer _cleanup_temp_ws(root)

	orig_a := "export function dup() { return 1; }\n"
	orig_b := "export function dup() { return 2; }\n"
	orig_snip := "<script lang=\"ts\">\n</script>\n{#snippet badge(label: string)}\n<span>{label}</span>\n{/snippet}\n{@render badge(\"ok\")}\n"
	orig_types := "export interface UserRecord { id: number; }\nexport const make = (u: UserRecord): UserRecord => u;\n"

	_write_ws_file(t, root, "src/a.ts", orig_a)
	_write_ws_file(t, root, "src/b.ts", orig_b)
	_write_ws_file(t, root, "src/Badge.svelte", orig_snip)
	_write_ws_file(t, root, "src/types.ts", orig_types)

	// 7a. Ambiguous bare target `dup` -> `.Ambiguous_Target` with 2 candidates!
	amb_res, amb_err := run_rename(Rename_Options{
		project_root = root,
		target       = "dup",
		new_name     = "uniqueFn",
	}, context.allocator)
	defer rename_result_destroy(&amb_res)
	testing.expect_value(t, amb_err, Rename_Error.Ambiguous_Target)
	testing.expect_value(t, len(amb_res.candidates), 2)

	// 7b. `--dry-run` plans edits cleanly with 0 bytes written to disk!
	dry_res, dry_err := run_rename(Rename_Options{
		project_root = root,
		target       = "src/types.ts#UserRecord",
		new_name     = "AccountRecord",
		dry_run      = true,
	}, context.allocator)
	defer rename_result_destroy(&dry_res)
	testing.expect_value(t, dry_err, Rename_Error.None)
	testing.expect_value(t, dry_res.dry_run, true)
	testing.expect_value(t, len(dry_res.files), 1)
	testing.expect_value(t, len(dry_res.files[0].edits), 3)

	still_orig_types := _read_ws_file(t, root, "src/types.ts")
	defer delete(still_orig_types, context.allocator)
	testing.expect_value(t, still_orig_types, orig_types)

	// 7c. Svelte `{#snippet badge}` + `{@render badge("ok")}` rename
	sn_res, sn_err := run_rename(Rename_Options{
		project_root = root,
		target       = "src/Badge.svelte#badge",
		new_name     = "pill",
	}, context.allocator)
	defer rename_result_destroy(&sn_res)
	testing.expect_value(t, sn_err, Rename_Error.None)

	got_snip := _read_ws_file(t, root, "src/Badge.svelte")
	defer delete(got_snip, context.allocator)
	testing.expect_value(t, got_snip, "<script lang=\"ts\">\n</script>\n{#snippet pill(label: string)}\n<span>{label}</span>\n{/snippet}\n{@render pill(\"ok\")}\n")
}

// =============================================================================
// 8. JSX Opening+Closing Tags, Astro Shorthand, Local Export Clause, File:Line:Col
// =============================================================================

@(test)
test_rename_jsx_astro_shorthand_local_exports_and_file_line_col :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "edge")
	defer _cleanup_temp_ws(root)

	// 8a. JSX component opening & closing tags across `.tsx`
	_write_ws_file(t, root, "src/Btn.tsx", "export function OldBtn() { return <button />; }\n")
	_write_ws_file(t, root, "src/App.tsx", "import { OldBtn } from \"./Btn\";\nexport const view = () => (<div><OldBtn /><OldBtn>ok</OldBtn></div>);\n")

	// 8b. Local `export { foo }` + `export { bar as extBar }`
	_write_ws_file(t, root, "src/exp.ts", "function localA() { return 1; }\nexport { localA };\nfunction localB() { return 2; }\nexport { localB as pubB };\n")
	_write_ws_file(t, root, "src/exp_use.ts", "import { localA, pubB } from \"./exp\";\nexport const sum = localA() + pubB();\n")

	// 8c. Astro attribute shorthand `<Card {label} />` -> `<Card label={caption} />`
	_write_ws_file(t, root, "src/View.astro", "---\nconst label = \"hi\";\n---\n<Card {label} />\n<p>{label}</p>\n")

	// 8d. Destructuring with default + assignment destructuring shorthand
	_write_ws_file(t, root, "src/destr_adv.ts", "const bag = { val: 5 };\nlet { val = 1 } = bag;\n({ val } = { val: 9 });\nexport const out = val;\n")

	// Rename JSX component via `file:line:col` target!
	r1, e1 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/Btn.tsx:1:17",
		new_name     = "NewBtn",
	}, context.allocator)
	defer rename_result_destroy(&r1)
	testing.expect_value(t, e1, Rename_Error.None)

	got_app := _read_ws_file(t, root, "src/App.tsx")
	defer delete(got_app, context.allocator)
	testing.expect_value(t, got_app, "import { NewBtn } from \"./Btn\";\nexport const view = () => (<div><NewBtn /><NewBtn>ok</NewBtn></div>);\n")

	// Rename `localA` (unaliased `export { localA }`) -> updates importer!
	r2, e2 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/exp.ts#localA",
		new_name     = "renamedA",
	}, context.allocator)
	defer rename_result_destroy(&r2)
	testing.expect_value(t, e2, Rename_Error.None)

	// Rename `localB` (aliased `export { localB as pubB }`) -> preserves external alias `pubB` in both files!
	r3, e3 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/exp.ts#localB",
		new_name     = "renamedB",
	}, context.allocator)
	defer rename_result_destroy(&r3)
	testing.expect_value(t, e3, Rename_Error.None)

	got_exp := _read_ws_file(t, root, "src/exp.ts")
	defer delete(got_exp, context.allocator)
	testing.expect_value(t, got_exp, "function renamedA() { return 1; }\nexport { renamedA };\nfunction renamedB() { return 2; }\nexport { renamedB as pubB };\n")

	got_exp_use := _read_ws_file(t, root, "src/exp_use.ts")
	defer delete(got_exp_use, context.allocator)
	testing.expect_value(t, got_exp_use, "import { renamedA, pubB } from \"./exp\";\nexport const sum = renamedA() + pubB();\n")

	// Rename Astro frontmatter const used in shorthand `<Card {label} />` -> `<Card label={caption} />`
	r4, e4 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/View.astro#label",
		new_name     = "caption",
	}, context.allocator)
	defer rename_result_destroy(&r4)
	testing.expect_value(t, e4, Rename_Error.None)

	got_astro := _read_ws_file(t, root, "src/View.astro")
	defer delete(got_astro, context.allocator)
	testing.expect_value(t, got_astro, "---\nconst caption = \"hi\";\n---\n<Card label={caption} />\n<p>{caption}</p>\n")

	// Rename destructuring with default + assignment destructuring shorthand!
	r5, e5 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/destr_adv.ts#val",
		new_name     = "amount",
	}, context.allocator)
	defer rename_result_destroy(&r5)
	testing.expect_value(t, e5, Rename_Error.None)

	got_da := _read_ws_file(t, root, "src/destr_adv.ts")
	defer delete(got_da, context.allocator)
	testing.expect_value(t, got_da, "const bag = { val: 5 };\nlet { val: amount = 1 } = bag;\n({ val: amount } = { val: 9 });\nexport const out = amount;\n")
}
