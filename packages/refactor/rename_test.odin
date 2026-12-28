package mimir_refactor

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "mimir:arena"
import sp "mimir:span"
import mimir_fmt "mimir_fmt:."
import config "../config"
import workspace "../workspace"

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

// =============================================================================
// 9. Red-Team B1/B4/M2: Read-Only Cache Refusal, Atomic Rollback, Pre-Existing Syntax Error
// =============================================================================

@(test)
test_rename_readonly_cache_rollback_and_syntax_error_refusal :: proc(t: ^testing.T) {
	// 9a. Read-only `.mimir/cache` (0555 dir + 0444 lock/db) -> refuse stale rename with `.Index_Error` (B1)!
	{
		root := _make_temp_ws(t, "rocache")
		cache_dir, jerr := os.join_path({root, ".mimir/cache"}, context.allocator)
		testing.expect_value(t, jerr, nil)
		map_dir, mjerr := os.join_path({cache_dir, "map"}, context.allocator)
		testing.expect_value(t, mjerr, nil)
		db_p, derr1 := os.join_path({map_dir, "index.v1.sqlite"}, context.allocator)
		testing.expect_value(t, derr1, nil)
		lk_p, lerr1 := os.join_path({map_dir, "index.v1.lock"}, context.allocator)
		testing.expect_value(t, lerr1, nil)
		defer {
			_ = os.change_mode(cache_dir, os.perm_number(0o755))
			_ = os.change_mode(map_dir, os.perm_number(0o755))
			_ = os.change_mode(db_p, os.perm_number(0o644))
			_ = os.change_mode(lk_p, os.perm_number(0o644))
			delete(lk_p, context.allocator)
			delete(db_p, context.allocator)
			delete(map_dir, context.allocator)
			delete(cache_dir, context.allocator)
			_cleanup_temp_ws(root)
		}

		orig := "export function ping() { return 1; }\n"
		_write_ws_file(t, root, "src/a.ts", orig)

		// Initial sync via dry-run populates `.mimir/cache`.
		dres, derr := run_rename(Rename_Options{
			project_root = root,
			cache_dir    = ".mimir/cache",
			target       = "src/a.ts#ping",
			new_name     = "pong",
			dry_run      = true,
		}, context.allocator)
		rename_result_destroy(&dres)
		testing.expect_value(t, derr, Rename_Error.None)

		// Make cache dir and its DB/lock read-only (0555/0444) AND add a new importer file so the cache is stale!
		_write_ws_file(t, root, "src/b.ts", "import { ping } from \"./a\";\nexport const y = ping();\n")
		testing.expect_value(t, os.change_mode(db_p, os.perm_number(0o444)), nil)
		testing.expect_value(t, os.change_mode(lk_p, os.perm_number(0o444)), nil)
		testing.expect_value(t, os.change_mode(cache_dir, os.perm_number(0o555)), nil)

		rres, rerr := run_rename(Rename_Options{
			project_root = root,
			cache_dir    = ".mimir/cache",
			target       = "src/a.ts#ping",
			new_name     = "pong",
		}, context.allocator)
		defer rename_result_destroy(&rres)
		testing.expect_value(t, rerr, Rename_Error.Index_Error)

		got := _read_ws_file(t, root, "src/a.ts")
		defer delete(got, context.allocator)
		testing.expect_value(t, got, orig)
	}

	// 9b. Atomic multi-file rollback when file #2 fails to write (M2)!
	{
		root := _make_temp_ws(t, "rollback")
		sub2, jerr := os.join_path({root, "src/zz_locked"}, context.allocator)
		testing.expect_value(t, jerr, nil)
		defer {
			_ = os.change_mode(sub2, os.perm_number(0o755))
			delete(sub2, context.allocator)
			_cleanup_temp_ws(root)
		}

		orig_a := "export function alpha() { return 1; }\n"
		orig_b := "import { alpha } from \"../a\";\nexport const x = alpha();\n"
		_write_ws_file(t, root, "src/a.ts", orig_a)
		_write_ws_file(t, root, "src/zz_locked/b.ts", orig_b)

		// Lock directory of file #2 (`src/zz_locked`) so creating its atomic temp file fails
		// AFTER file #1 (`src/a.ts`) has already been atomically committed!
		testing.expect_value(t, os.change_mode(sub2, os.perm_number(0o555)), nil)

		res, err := run_rename(Rename_Options{
			project_root = root,
			target       = "src/a.ts#alpha",
			new_name     = "beta",
		}, context.allocator)
		defer rename_result_destroy(&res)
		testing.expect_value(t, err, Rename_Error.Write_Error)
		testing.expect(t, strings.contains(res.error_detail, "rolled back 1 file(s)"), "expected accurate rollback count")

		// Verify file #1 (`src/a.ts`) was rolled back to its EXACT original bytes!
		got_a := _read_ws_file(t, root, "src/a.ts")
		defer delete(got_a, context.allocator)
		testing.expect_value(t, got_a, orig_a)
	}

	// 9c. Pre-existing syntax error refusal (B4): 0 bytes written unless `--no-verify`!
	{
		root := _make_temp_ws(t, "broken")
		defer _cleanup_temp_ws(root)

		orig_broken := "export function okFn() { return 1; }\nconst broken = (;\n"
		_write_ws_file(t, root, "src/broken.ts", orig_broken)

		res, err := run_rename(Rename_Options{
			project_root = root,
			target       = "src/broken.ts#okFn",
			new_name     = "betterFn",
		}, context.allocator)
		defer rename_result_destroy(&res)
		testing.expect_value(t, err, Rename_Error.Verification_Failed)

		still := _read_ws_file(t, root, "src/broken.ts")
		defer delete(still, context.allocator)
		testing.expect_value(t, still, orig_broken)
	}
}

// =============================================================================
// 10. Red-Team B7: Non-Shorthand, Alias No-False-Collision, Indirect Barrels,
//     Default+Named Export, Duplicate Export Collision, Type Imports & TS Merging
// =============================================================================

@(test)
test_rename_non_shorthand_indirect_barrels_default_named_and_ts_merge :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "b7")
	defer _cleanup_temp_ws(root)

	// Non-shorthand `{ foo: foo }`, `const { a: foo } = obj`, `const { foo: localAlias } = obj`
	_write_ws_file(t, root, "src/nonshort.ts", "const foo = 1;\nexport const o = { foo: foo };\nconst bag = { a: 2, foo: 3 };\nconst { a: boundA, foo: localAlias } = bag;\nexport const s = boundA + localAlias;\n")

	// `import { old as alias }` where `newName` ALREADY exists locally -> NO false collision!
	_write_ws_file(t, root, "src/src_mod.ts", "export function oldFn() { return 1; }\n")
	_write_ws_file(t, root, "src/alias_ok.ts", "import { oldFn as keepLocal } from \"./src_mod\";\nconst newFn = 99;\nexport const v = keepLocal() + newFn;\n")

	// Indirect barrel (`import { oldFn as localFoo }; export { localFoo as oldFn };` and `export { localFoo as bar };`)
	_write_ws_file(t, root, "src/ind_barrel.ts", "import { oldFn as localFoo } from \"./src_mod\";\nexport { localFoo as oldFn, localFoo as bar };\n")
	orig_ind_cons := "import { oldFn, bar } from \"./ind_barrel\";\nexport const res = oldFn() + bar();\n"
	_write_ws_file(t, root, "src/ind_cons.ts", orig_ind_cons)

	// `export default function dual() {} export { dual };` (B7b)
	_write_ws_file(t, root, "src/dual.ts", "export default function dual() { return 1; }\nexport { dual };\n")
	_write_ws_file(t, root, "src/dual_use.ts", "import myDef, { dual } from \"./dual\";\nexport const d = myDef() + dual();\n")

	// Duplicate export collision: `export { dupA, other as dupB }` (B7a)
	orig_dupexp := "const dupA = 1;\nconst other = 2;\nexport { dupA, other as dupB };\n"
	_write_ws_file(t, root, "src/dupexp.ts", orig_dupexp)

	// `import type { Foo }` / `export type { Foo }` + TS declaration merging (`interface Merged` + `const Merged`)
	_write_ws_file(t, root, "src/merged.ts", "interface Merged { x: number }\nconst Merged = { x: 1 };\nexport { Merged };\n")
	_write_ws_file(t, root, "src/merged_use.ts", "import type { Merged } from \"./merged\";\nexport type { Merged };\nexport const fn = (m: Merged) => m.x;\n")

	// 10a. `{ foo: foo }` -> `{ foo: bar }` (key preserved, value renamed)
	r1, e1 := run_rename(Rename_Options{project_root = root, target = "src/nonshort.ts#foo", new_name = "bar"}, context.allocator)
	defer rename_result_destroy(&r1)
	testing.expect_value(t, e1, Rename_Error.None)

	// Rename `boundA` (`const { a: boundA }`) and `localAlias` (`const { foo: localAlias }`)
	r1b, e1b := run_rename(Rename_Options{project_root = root, target = "src/nonshort.ts#boundA", new_name = "renamedA"}, context.allocator)
	defer rename_result_destroy(&r1b)
	testing.expect_value(t, e1b, Rename_Error.None)

	r1c, e1c := run_rename(Rename_Options{project_root = root, target = "src/nonshort.ts#localAlias", new_name = "renamedAlias"}, context.allocator)
	defer rename_result_destroy(&r1c)
	testing.expect_value(t, e1c, Rename_Error.None)

	got_ns := _read_ws_file(t, root, "src/nonshort.ts")
	defer delete(got_ns, context.allocator)
	testing.expect_value(t, got_ns, "const bar = 1;\nexport const o = { foo: bar };\nconst bag = { a: 2, foo: 3 };\nconst { a: renamedA, foo: renamedAlias } = bag;\nexport const s = renamedA + renamedAlias;\n")

	// 10b. `oldFn -> newFn`: NO false collision in `alias_ok.ts` AND indirect aliased barrel keeps `ind_cons.ts` intact (B7c)!
	r2, e2 := run_rename(Rename_Options{project_root = root, target = "src/src_mod.ts#oldFn", new_name = "newFn"}, context.allocator)
	defer rename_result_destroy(&r2)
	testing.expect_value(t, e2, Rename_Error.None)

	got_alias_ok := _read_ws_file(t, root, "src/alias_ok.ts")
	defer delete(got_alias_ok, context.allocator)
	testing.expect_value(t, got_alias_ok, "import { newFn as keepLocal } from \"./src_mod\";\nconst newFn = 99;\nexport const v = keepLocal() + newFn;\n")

	got_ind_barrel := _read_ws_file(t, root, "src/ind_barrel.ts")
	defer delete(got_ind_barrel, context.allocator)
	testing.expect_value(t, got_ind_barrel, "import { newFn as localFoo } from \"./src_mod\";\nexport { localFoo as oldFn, localFoo as bar };\n")

	got_ind_cons := _read_ws_file(t, root, "src/ind_cons.ts")
	defer delete(got_ind_cons, context.allocator)
	testing.expect_value(t, got_ind_cons, orig_ind_cons)

	// 10c. `export default function dual() {} export { dual };` -> propagates named `dual` to `dual_use.ts` while preserving `myDef` (B7b)!
	r3, e3 := run_rename(Rename_Options{project_root = root, target = "src/dual.ts#dual", new_name = "twin"}, context.allocator)
	defer rename_result_destroy(&r3)
	testing.expect_value(t, e3, Rename_Error.None)

	got_dual_use := _read_ws_file(t, root, "src/dual_use.ts")
	defer delete(got_dual_use, context.allocator)
	testing.expect_value(t, got_dual_use, "import myDef, { twin } from \"./dual\";\nexport const d = myDef() + twin();\n")

	// 10d. Duplicate export collision `export { dupA, other as dupB }` -> `.Scope_Collision` (B7a)!
	r4, e4 := run_rename(Rename_Options{project_root = root, target = "src/dupexp.ts#dupA", new_name = "dupB"}, context.allocator)
	defer rename_result_destroy(&r4)
	testing.expect_value(t, e4, Rename_Error.Scope_Collision)
	still_dup := _read_ws_file(t, root, "src/dupexp.ts")
	defer delete(still_dup, context.allocator)
	testing.expect_value(t, still_dup, orig_dupexp)

	// 10e. `import type { Merged }` / `export type { Merged }` + TS declaration merging!
	r5, e5 := run_rename(Rename_Options{project_root = root, target = "src/merged.ts#Merged", new_name = "Combined"}, context.allocator)
	defer rename_result_destroy(&r5)
	testing.expect_value(t, e5, Rename_Error.None)

	got_merged := _read_ws_file(t, root, "src/merged.ts")
	defer delete(got_merged, context.allocator)
	testing.expect_value(t, got_merged, "interface Combined { x: number }\nconst Combined = { x: 1 };\nexport { Combined };\n")

	got_merged_use := _read_ws_file(t, root, "src/merged_use.ts")
	defer delete(got_merged_use, context.allocator)
	testing.expect_value(t, got_merged_use, "import type { Combined } from \"./merged\";\nexport type { Combined };\nexport const fn = (m: Combined) => m.x;\n")
}

// =============================================================================
// 11. Red-Team B5/B6: Svelte `<script module>`, `$store`, `export let`, Directives & Shadowing
// =============================================================================

@(test)
test_rename_svelte_module_store_export_let_directives_and_shadowing :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "sveltert")
	defer _cleanup_temp_ws(root)

	// 11a. Svelte `<script module>` export used in `<script>`, template, and external `.ts`!
	_write_ws_file(t, root, "src/Shared.svelte", "<script module lang=\"ts\">\nexport function fmtNum(n: number) { return String(n); }\n</script>\n<script lang=\"ts\">\nconst label = fmtNum(1);\n</script>\n<p>{fmtNum(2)} {label}</p>\n")
	_write_ws_file(t, root, "src/ext_use.ts", "import { fmtNum } from \"./Shared.svelte\";\nexport const s = fmtNum(3);\n")

	// 11b. Svelte `$store` (`$count` -> `$total`)
	_write_ws_file(t, root, "src/Counter.svelte", "<script lang=\"ts\">\nconst count = { subscribe: (fn: (v: number) => void) => { fn(1); return () => {}; } };\nconst doubled = $count * 2;\n</script>\n<span>{$count} {doubled}</span>\n")

	// 11c. Svelte 4 `export let legacyProp` -> refused with `.Unsupported_Kind` (B5)!
	orig_legacy := "<script lang=\"ts\">\nexport let legacyProp = 1;\n</script>\n<p>{legacyProp}</p>\n"
	_write_ws_file(t, root, "src/Legacy.svelte", orig_legacy)

	// 11d. Directives (`use:action={arg}`, `transition:fadeFn={opts}`, `style:color|important`) + shadowed template blocks!
	_write_ws_file(t, root, "src/Dirs.svelte", "<script lang=\"ts\">\nfunction action(el: HTMLElement, arg: number) { return { destroy() {} }; }\nfunction fadeFn(el: HTMLElement, opts: { duration: number }) { return {}; }\nconst color = \"red\";\nconst active = true;\nconst items = [true, false];\n</script>\n<div use:action={1} transition:fadeFn={{ duration: 100 }} style:color|important class:active>\n{#each items as active}<span class:active />{/each}\n{#if true}{@const active = false}<i class:active />{/if}\n</div>\n")

	// 11a test
	r1, e1 := run_rename(Rename_Options{project_root = root, target = "src/Shared.svelte#fmtNum", new_name = "formatNumber"}, context.allocator)
	defer rename_result_destroy(&r1)
	testing.expect_value(t, e1, Rename_Error.None)

	got_shared := _read_ws_file(t, root, "src/Shared.svelte")
	defer delete(got_shared, context.allocator)
	testing.expect_value(t, got_shared, "<script module lang=\"ts\">\nexport function formatNumber(n: number) { return String(n); }\n</script>\n<script lang=\"ts\">\nconst label = formatNumber(1);\n</script>\n<p>{formatNumber(2)} {label}</p>\n")

	got_ext := _read_ws_file(t, root, "src/ext_use.ts")
	defer delete(got_ext, context.allocator)
	testing.expect_value(t, got_ext, "import { formatNumber } from \"./Shared.svelte\";\nexport const s = formatNumber(3);\n")

	// 11b test: `$count` -> `$total`
	r2, e2 := run_rename(Rename_Options{project_root = root, target = "src/Counter.svelte#count", new_name = "total"}, context.allocator)
	defer rename_result_destroy(&r2)
	testing.expect_value(t, e2, Rename_Error.None)

	got_cnt := _read_ws_file(t, root, "src/Counter.svelte")
	defer delete(got_cnt, context.allocator)
	testing.expect_value(t, got_cnt, "<script lang=\"ts\">\nconst total = { subscribe: (fn: (v: number) => void) => { fn(1); return () => {}; } };\nconst doubled = $total * 2;\n</script>\n<span>{$total} {doubled}</span>\n")

	// 11c test: Svelte 4 `export let` refused cleanly (0 bytes modified)!
	r3, e3 := run_rename(Rename_Options{project_root = root, target = "src/Legacy.svelte#legacyProp", new_name = "newProp"}, context.allocator)
	defer rename_result_destroy(&r3)
	testing.expect_value(t, e3, Rename_Error.Unsupported_Kind)
	still_leg := _read_ws_file(t, root, "src/Legacy.svelte")
	defer delete(still_leg, context.allocator)
	testing.expect_value(t, still_leg, orig_legacy)

	// 11d tests: `use:action={1}`, `transition:fadeFn={...}`, `style:color|important`, shadowed `class:active`!
	r4a, e4a := run_rename(Rename_Options{project_root = root, target = "src/Dirs.svelte#action", new_name = "enhance"}, context.allocator)
	defer rename_result_destroy(&r4a)
	testing.expect_value(t, e4a, Rename_Error.None)

	r4b, e4b := run_rename(Rename_Options{project_root = root, target = "src/Dirs.svelte#fadeFn", new_name = "dissolve"}, context.allocator)
	defer rename_result_destroy(&r4b)
	testing.expect_value(t, e4b, Rename_Error.None)

	r4c, e4c := run_rename(Rename_Options{project_root = root, target = "src/Dirs.svelte#color", new_name = "tint"}, context.allocator)
	defer rename_result_destroy(&r4c)
	testing.expect_value(t, e4c, Rename_Error.None)

	r4d, e4d := run_rename(Rename_Options{project_root = root, target = "src/Dirs.svelte#active", new_name = "isOn"}, context.allocator)
	defer rename_result_destroy(&r4d)
	testing.expect_value(t, e4d, Rename_Error.None)

	got_dirs := _read_ws_file(t, root, "src/Dirs.svelte")
	defer delete(got_dirs, context.allocator)
	testing.expect_value(
		t,
		got_dirs,
		"<script lang=\"ts\">\nfunction enhance(el: HTMLElement, arg: number) { return { destroy() {} }; }\nfunction dissolve(el: HTMLElement, opts: { duration: number }) { return {}; }\nconst tint = \"red\";\nconst isOn = true;\nconst items = [true, false];\n</script>\n<div use:enhance={1} transition:dissolve={{ duration: 100 }} style:color|important={tint} class:active={isOn}>\n{#each items as active}<span class:active />{/each}\n{#if true}{@const active = false}<i class:active />{/if}\n</div>\n",
	)
}

// =============================================================================
// 12. Red-Team B8a/M3: Astro Frontmatter vs Client `<script>` Isolation & `<UI.OldBtn />`
// =============================================================================

@(test)
test_rename_astro_script_isolation_and_member_component_tag :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "astrort")
	defer _cleanup_temp_ws(root)

	_write_ws_file(t, root, "src/ui.ts", "export function OldBtn() { return null; }\n")
	_write_ws_file(t, root, "src/Home.astro", "---\nimport * as UI from \"./ui\";\nconst title = \"server\";\n---\n<h1>{title}</h1>\n<UI.OldBtn>Click</UI.OldBtn>\n<script>\nconst title = \"client\";\nconsole.log(title);\n</script>\n")

	// 12a. Renaming frontmatter `title` MUST NOT touch unrelated client `<script>const title = "client"` (B8a)!
	r1, e1 := run_rename(Rename_Options{project_root = root, target = "src/Home.astro:3:7", new_name = "heading"}, context.allocator)
	defer rename_result_destroy(&r1)
	testing.expect_value(t, e1, Rename_Error.None)

	// 12b. Renaming `ui.ts#OldBtn` -> `NewBtn` updates Astro `<UI.OldBtn>Click</UI.OldBtn>` (M3)!
	r2, e2 := run_rename(Rename_Options{project_root = root, target = "src/ui.ts#OldBtn", new_name = "NewBtn"}, context.allocator)
	defer rename_result_destroy(&r2)
	testing.expect_value(t, e2, Rename_Error.None)

	got_home := _read_ws_file(t, root, "src/Home.astro")
	defer delete(got_home, context.allocator)
	testing.expect_value(
		t,
		got_home,
		"---\nimport * as UI from \"./ui\";\nconst heading = \"server\";\n---\n<h1>{heading}</h1>\n<UI.NewBtn>Click</UI.NewBtn>\n<script>\nconst title = \"client\";\nconsole.log(title);\n</script>\n",
	)
}

// =============================================================================
// 13. Red-Team B8b/B9/M4: Catch, Var-Hoist, Intra-Enum, Static Class, Namespace,
//     File#Name Ambiguity, and CSS External `var(--accent)` Collision
// =============================================================================

@(test)
test_rename_catch_var_hoist_enum_static_ns_file_ambig_and_css_var_coll :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "b9rt")
	defer _cleanup_temp_ws(root)

	// Catch param collision (`try {} catch (bar) { const foo = () => 1; }`)
	_write_ws_file(t, root, "src/catch_col.ts", "export function run() {\n\ttry {} catch (bar) {\n\t\tconst foo = () => 1;\n\t\treturn foo();\n\t}\n}\n")

	// Hoisted `var` collision (`function f() { { let bar = 2; var foo = () => 1; } }`)
	_write_ws_file(t, root, "src/var_hoist.ts", "export function f() {\n\t{\n\t\tlet bar = 2;\n\t\tvar foo = () => 1;\n\t\treturn foo() + bar;\n\t}\n}\n")

	// Intra-enum `Default = Active`
	_write_ws_file(t, root, "src/status.ts", "export enum Status {\n\tActive = 1,\n\tDefault = Active,\n}\nexport const s = Status.Active;\n")

	// Static vs instance class member separation
	_write_ws_file(t, root, "src/counter.ts", "export class Counter {\n\tstatic count = 1;\n\tcount = 2;\n\tstatic inc() { return this.count; }\n\tget() { return this.count; }\n}\n")

	// TS namespace exported member (`Outer.helper()` across files)
	_write_ws_file(t, root, "src/ns.ts", "export namespace Outer {\n\texport function helper() { return 1; }\n\texport const v = helper();\n}\nexport const r = Outer.helper();\n")
	_write_ws_file(t, root, "src/ns_use.ts", "import { Outer } from \"./ns\";\nexport const x = Outer.helper();\n")

	// `file.ts#foo` ambiguity across two classes in one file
	_write_ws_file(t, root, "src/ambig_file.ts", "export class A {\n\tfoo() { return 1; }\n}\nexport class B {\n\tfoo() { return 2; }\n}\n")

	// CSS external `var(--accent)` collision (M4)
	orig_css := ":root { --brand: red; }\n.x { color: var(--brand); border-color: var(--accent); }\n"
	_write_ws_file(t, root, "src/ext_var.css", orig_css)

	// 13a. Catch param collision
	r1, e1 := run_rename(Rename_Options{project_root = root, target = "src/catch_col.ts#run.foo", new_name = "bar"}, context.allocator)
	defer rename_result_destroy(&r1)
	testing.expect_value(t, e1, Rename_Error.Scope_Collision)

	// 13b. Hoisted `var` collision
	r2, e2 := run_rename(Rename_Options{project_root = root, target = "src/var_hoist.ts#f.foo", new_name = "bar"}, context.allocator)
	defer rename_result_destroy(&r2)
	testing.expect_value(t, e2, Rename_Error.Scope_Collision)

	// 13c. Intra-enum `Default = Active`
	r3, e3 := run_rename(Rename_Options{project_root = root, target = "src/status.ts#Status.Active", new_name = "Enabled"}, context.allocator)
	defer rename_result_destroy(&r3)
	testing.expect_value(t, e3, Rename_Error.None)
	got_st := _read_ws_file(t, root, "src/status.ts")
	defer delete(got_st, context.allocator)
	testing.expect_value(t, got_st, "export enum Status {\n\tEnabled = 1,\n\tDefault = Enabled,\n}\nexport const s = Status.Enabled;\n")

	// 13d. Static vs instance class member separation (rename `static count` on line 2 -> `total`, instance `count` untouched!)
	r4, e4 := run_rename(Rename_Options{project_root = root, target = "src/counter.ts:2:9", new_name = "total"}, context.allocator)
	defer rename_result_destroy(&r4)
	testing.expect_value(t, e4, Rename_Error.None)
	got_ctr := _read_ws_file(t, root, "src/counter.ts")
	defer delete(got_ctr, context.allocator)
	testing.expect_value(t, got_ctr, "export class Counter {\n\tstatic total = 1;\n\tcount = 2;\n\tstatic inc() { return this.total; }\n\tget() { return this.count; }\n}\n")

	// 13e. TS namespace member (`Outer.helper()` across both files!)
	r5, e5 := run_rename(Rename_Options{project_root = root, target = "src/ns.ts#Outer.helper", new_name = "assist"}, context.allocator)
	defer rename_result_destroy(&r5)
	testing.expect_value(t, e5, Rename_Error.None)
	got_ns := _read_ws_file(t, root, "src/ns.ts")
	defer delete(got_ns, context.allocator)
	testing.expect_value(t, got_ns, "export namespace Outer {\n\texport function assist() { return 1; }\n\texport const v = assist();\n}\nexport const r = Outer.assist();\n")
	got_ns_use := _read_ws_file(t, root, "src/ns_use.ts")
	defer delete(got_ns_use, context.allocator)
	testing.expect_value(t, got_ns_use, "import { Outer } from \"./ns\";\nexport const x = Outer.assist();\n")

	// 13f. `file#foo` ambiguity across two classes -> `.Ambiguous_Target` with 2 candidates (B8b)!
	r6, e6 := run_rename(Rename_Options{project_root = root, target = "src/ambig_file.ts#foo", new_name = "bar"}, context.allocator)
	defer rename_result_destroy(&r6)
	testing.expect_value(t, e6, Rename_Error.Ambiguous_Target)
	testing.expect_value(t, len(r6.candidates), 2)

	// 13g. CSS external `var(--accent)` collision (M4)!
	r7, e7 := run_rename(Rename_Options{project_root = root, target = "src/ext_var.css#--brand", new_name = "--accent"}, context.allocator)
	defer rename_result_destroy(&r7)
	testing.expect_value(t, e7, Rename_Error.Scope_Collision)
	still_css := _read_ws_file(t, root, "src/ext_var.css")
	defer delete(still_css, context.allocator)
	testing.expect_value(t, still_css, orig_css)
}

// =============================================================================
// 14. QA Regression Suite: Local `file:line:col` (`include_locals = false`),
//     Cross-File CSS `@import` Var Rename, Zero Noisy Heuristics, `0555` Cache
// =============================================================================

@(test)
test_rename_qa_local_file_line_col_css_import_heuristics_and_ro_cache :: proc(t: ^testing.T) {
	// 14a. Default `include_locals = false`: `file:line:col` on local bindings NEVER hijacks enclosing function!
	{
		root := _make_temp_ws(t, "qalocal")
		defer _cleanup_temp_ws(root)

		_write_ws_file(
			t,
			root,
			"src/fmt.ts",
			"export function defaultFormat(meta: { owner?: string }) {\n\tconst { owner = \"anon\" } = meta;\n\treturn `${owner}`;\n}\n",
		)
		_write_ws_file(
			t,
			root,
			"src/other.ts",
			"export const readOwner = (item: { owner: string }) => item.owner;\n",
		)
		orig_calc := "export function calc() {\n\tconst target = 1;\n\tconst existing = 2;\n\ttry {\n\t\treturn target + existing;\n\t} catch (err) {\n\t\tconst localVal = 3;\n\t\treturn localVal;\n\t}\n}\n"
		_write_ws_file(t, root, "src/calc.ts", orig_calc)

		// 14a-1: Rename destructured local `owner` (line 2, col 10 -> `\tconst { owner = ...`) -> `assignee`:
		// MUST expand shorthand, leave `defaultFormat` 100% untouched, AND emit 0 noisy `skipped_heuristic`!
		r1, e1 := run_rename(Rename_Options{
			project_root = root,
			target       = "src/fmt.ts:2:10",
			new_name     = "assignee",
		}, context.allocator)
		defer rename_result_destroy(&r1)
		testing.expect_value(t, e1, Rename_Error.None)
		testing.expect_value(t, r1.old_name, "owner")
		testing.expect_value(t, len(r1.skipped_heuristic), 0)

		got_fmt := _read_ws_file(t, root, "src/fmt.ts")
		defer delete(got_fmt, context.allocator)
		testing.expect_value(
			t,
			got_fmt,
			"export function defaultFormat(meta: { owner?: string }) {\n\tconst { owner: assignee = \"anon\" } = meta;\n\treturn `${assignee}`;\n}\n",
		)

		// 14a-2: Colliding local `const target = 1;` -> `existing` refuses with `.Scope_Collision` (NEVER renames `calc`!).
		r2, e2 := run_rename(Rename_Options{
			project_root = root,
			target       = "src/calc.ts:2:8",
			new_name     = "existing",
		}, context.allocator)
		defer rename_result_destroy(&r2)
		testing.expect_value(t, e2, Rename_Error.Scope_Collision)

		// 14a-3: Local `const localVal = 3;` inside `catch (err)` -> `err` refuses with `.Scope_Collision` (NEVER renames `calc`!).
		r3, e3 := run_rename(Rename_Options{
			project_root = root,
			target       = "src/calc.ts:7:9",
			new_name     = "err",
		}, context.allocator)
		defer rename_result_destroy(&r3)
		testing.expect_value(t, e3, Rename_Error.Scope_Collision)

		// 14a-4: Whitespace / `return` statement inside `function calc()` returns `.Not_Found` (NEVER renames `calc`!).
		r4a, e4a := run_rename(Rename_Options{
			project_root = root,
			target       = "src/calc.ts:5:3", // `return` keyword
			new_name     = "renamed",
		}, context.allocator)
		defer rename_result_destroy(&r4a)
		testing.expect_value(t, e4a, Rename_Error.Not_Found)

		r4b, e4b := run_rename(Rename_Options{
			project_root = root,
			target       = "src/calc.ts:5:1", // leading tab whitespace
			new_name     = "renamed",
		}, context.allocator)
		defer rename_result_destroy(&r4b)
		testing.expect_value(t, e4b, Rename_Error.Not_Found)

		still_calc := _read_ws_file(t, root, "src/calc.ts")
		defer delete(still_calc, context.allocator)
		testing.expect_value(t, still_calc, orig_calc)
	}

	// 14b. Cross-file CSS `--brand` -> `--accent` across explicit `@import` edges (`.css` + `.svelte` `<style>`)
	// while skipping local redeclarer + reporting non-`@import`-ing stylesheet in `skipped_heuristic`!
	{
		root := _make_temp_ws(t, "qacssimp")
		defer _cleanup_temp_ws(root)

		_write_ws_file(t, root, "src/theme/tokens.css", ":root {\n\t--brand: #0055ff;\n}\n.tok { color: var(--brand); }\n")
		_write_ws_file(t, root, "src/styles/app.css", "@import \"../theme/tokens.css\";\n.btn { background: var(--brand); }\n")
		_write_ws_file(t, root, "src/components/Badge.svelte", "<span class=\"badge\">Hi</span>\n<style>\n@import \"../theme/tokens.css\";\n.badge { border-color: var(--brand); }\n</style>\n")
		orig_override := "@import \"../theme/tokens.css\";\n.ov { --brand: #00ff00; color: var(--brand); }\n"
		_write_ws_file(t, root, "src/styles/override.css", orig_override)
		orig_other := ".other { color: var(--brand); }\n"
		_write_ws_file(t, root, "src/styles/other.css", orig_other)

		res, err := run_rename(Rename_Options{
			project_root = root,
			target       = "src/theme/tokens.css#--brand",
			new_name     = "--accent",
		}, context.allocator)
		defer rename_result_destroy(&res)
		testing.expect_value(t, err, Rename_Error.None)

		got_tok := _read_ws_file(t, root, "src/theme/tokens.css")
		defer delete(got_tok, context.allocator)
		testing.expect_value(t, got_tok, ":root {\n\t--accent: #0055ff;\n}\n.tok { color: var(--accent); }\n")

		got_app := _read_ws_file(t, root, "src/styles/app.css")
		defer delete(got_app, context.allocator)
		testing.expect_value(t, got_app, "@import \"../theme/tokens.css\";\n.btn { background: var(--accent); }\n")

		got_badge := _read_ws_file(t, root, "src/components/Badge.svelte")
		defer delete(got_badge, context.allocator)
		testing.expect_value(t, got_badge, "<span class=\"badge\">Hi</span>\n<style>\n@import \"../theme/tokens.css\";\n.badge { border-color: var(--accent); }\n</style>\n")

		got_override := _read_ws_file(t, root, "src/styles/override.css")
		defer delete(got_override, context.allocator)
		testing.expect_value(t, got_override, orig_override)

		got_other := _read_ws_file(t, root, "src/styles/other.css")
		defer delete(got_other, context.allocator)
		testing.expect_value(t, got_other, orig_other)

		// `app.css` and `Badge.svelte` were exact-rewritten so they MUST NOT appear in `skipped_heuristic`;
		// `other.css` (unrelated, no `@import`) MUST appear in `skipped_heuristic`!
		has_other := false
		for h in res.skipped_heuristic {
			testing.expect(t, h.rel_path != "src/styles/app.css", "rewritten app.css must be removed from skipped_heuristic")
			testing.expect(t, h.rel_path != "src/components/Badge.svelte", "rewritten Badge.svelte must be removed from skipped_heuristic")
			if h.rel_path == "src/styles/other.css" {
				has_other = true
			}
		}
		testing.expect(t, has_other, "unrelated non-importing other.css must remain in skipped_heuristic")

		// Collision check across `@import`: importing stylesheet referencing `var(--primary)` blocks rename `--accent` -> `--primary`!
		_write_ws_file(t, root, "src/styles/conflict.css", "@import \"../theme/tokens.css\";\n.c { color: var(--accent); background: var(--primary); }\n")
		rc, ec := run_rename(Rename_Options{
			project_root = root,
			target       = "src/theme/tokens.css#--accent",
			new_name     = "--primary",
		}, context.allocator)
		defer rename_result_destroy(&rc)
		testing.expect_value(t, ec, Rename_Error.Scope_Collision)
	}

	// 14c. Non-exported local `const title` in Astro frontmatter emits ZERO noisy `skipped_heuristic` for unrelated `item.title`!
	{
		root := _make_temp_ws(t, "qanoisy")
		defer _cleanup_temp_ws(root)

		_write_ws_file(t, root, "src/Page.astro", "---\nconst title = \"Hello\";\n---\n<h1>{title}</h1>\n")
		_write_ws_file(t, root, "src/items.ts", "export const getTitle = (item: { title: string }) => item.title;\n")

		res, err := run_rename(Rename_Options{
			project_root = root,
			target       = "src/Page.astro:2:7",
			new_name     = "heading",
		}, context.allocator)
		defer rename_result_destroy(&res)
		testing.expect_value(t, err, Rename_Error.None)
		testing.expect_value(t, len(res.skipped_heuristic), 0)

		got_page := _read_ws_file(t, root, "src/Page.astro")
		defer delete(got_page, context.allocator)
		testing.expect_value(t, got_page, "---\nconst heading = \"Hello\";\n---\n<h1>{heading}</h1>\n")
	}

	// 14d. `chmod 0555 .mimir/cache` ONLY (keeping pre-existing `0644` DB/lock files inside it) refuses rename cleanly!
	{
		root := _make_temp_ws(t, "qa0555")
		cache_dir, jerr := os.join_path({root, ".mimir/cache"}, context.allocator)
		testing.expect_value(t, jerr, nil)
		defer {
			_ = os.change_mode(cache_dir, os.perm_number(0o755))
			delete(cache_dir, context.allocator)
			_cleanup_temp_ws(root)
		}

		orig := "export function ping() { return 1; }\n"
		_write_ws_file(t, root, "src/a.ts", orig)

		// Populate `.mimir/cache` with standard 0644 DB/lock files via dry-run.
		dres, derr := run_rename(Rename_Options{
			project_root = root,
			cache_dir    = ".mimir/cache",
			target       = "src/a.ts#ping",
			new_name     = "pong",
			dry_run      = true,
		}, context.allocator)
		rename_result_destroy(&dres)
		testing.expect_value(t, derr, Rename_Error.None)

		// Lock ONLY the directory to 0555 (DB and lock files remain 0644!).
		testing.expect_value(t, os.change_mode(cache_dir, os.perm_number(0o555)), nil)

		rres, rerr := run_rename(Rename_Options{
			project_root = root,
			cache_dir    = ".mimir/cache",
			target       = "src/a.ts#ping",
			new_name     = "pong",
		}, context.allocator)
		defer rename_result_destroy(&rres)
		testing.expect_value(t, rerr, Rename_Error.Index_Error)

		still := _read_ws_file(t, root, "src/a.ts")
		defer delete(still, context.allocator)
		testing.expect_value(t, still, orig)
	}
}

// =============================================================================
// 15. Astro `define:vars` Rename, Pre-Write Verification, Auto-Format & Synthetic Component Guard
// =============================================================================

@(test)
test_rename_astro_define_vars_and_prewrite_verify :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "astro-define-vars")
	defer _cleanup_temp_ws(root)

	_write_ws_file(t, root, "src/theme.ts", "export const importedColor = \"#10b981\";\n")
	_write_ws_file(
		t,
		root,
		"src/Card.astro",
		"---\n" +
		"import { importedColor } from \"./theme\";\n" +
		"const accentColor = \"#2563eb\";\n" +
		"const scriptToken = \"abc\";\n" +
		"---\n" +
		"<div class=\"box\">hi</div>\n" +
		"<script define:vars={{ scriptToken }}>\n" +
		"  console.warn(scriptToken);\n" +
		"</script>\n" +
		"<style define:vars={{ accentColor, importedColor }}>\n" +
		"  .box { color: var(--accentColor); border-color: var(--importedColor); }\n" +
		"</style>\n",
	)

	// 1. Rename frontmatter const used in `<style define:vars={{ accentColor }}>`.
	{
		res, err := run_rename(Rename_Options{
			project_root = root,
			target       = "src/Card.astro#accentColor",
			new_name     = "brandColor",
		}, context.allocator)
		defer rename_result_destroy(&res)
		testing.expect_value(t, err, Rename_Error.None)
		testing.expect(t, res.verified, "rename must pass pre-write verification")

		got := _read_ws_file(t, root, "src/Card.astro")
		defer delete(got, context.allocator)
		testing.expect(t, strings.contains(got, "const brandColor = \"#2563eb\";"), "frontmatter binding must be renamed")
		testing.expect(t, strings.contains(got, "<style define:vars={{ accentColor: brandColor, importedColor }}>"), "shorthand define:vars must expand to preserve CSS var name")
		testing.expect(t, strings.contains(got, "var(--accentColor)"), "CSS var(--accentColor) must remain intact")
	}

	// 2. Rename frontmatter const used in `<script define:vars={{ scriptToken }}>`.
	{
		res, err := run_rename(Rename_Options{
			project_root = root,
			target       = "src/Card.astro#scriptToken",
			new_name     = "clientToken",
		}, context.allocator)
		defer rename_result_destroy(&res)
		testing.expect_value(t, err, Rename_Error.None)

		got := _read_ws_file(t, root, "src/Card.astro")
		defer delete(got, context.allocator)
		testing.expect(t, strings.contains(got, "const clientToken = \"abc\";"), "frontmatter scriptToken must be renamed")
		testing.expect(t, strings.contains(got, "<script define:vars={{ scriptToken: clientToken }}>"), "shorthand script define:vars must expand to preserve injected global")
		testing.expect(t, strings.contains(got, "console.warn(scriptToken);"), "script body global reference must remain intact")
	}

	// 3. Cross-file rename of imported symbol referenced ONLY inside `<style define:vars={{ importedColor }}>`.
	{
		res, err := run_rename(Rename_Options{
			project_root = root,
			target       = "src/theme.ts#importedColor",
			new_name     = "surfaceColor",
		}, context.allocator)
		defer rename_result_destroy(&res)
		testing.expect_value(t, err, Rename_Error.None)

		got := _read_ws_file(t, root, "src/Card.astro")
		defer delete(got, context.allocator)
		testing.expect(t, strings.contains(got, "import { surfaceColor } from \"./theme\";"), "Astro frontmatter import must be updated")
		testing.expect(t, strings.contains(got, "importedColor: surfaceColor"), "Astro define:vars imported shorthand must expand cleanly")
	}

	// 4. Pre-write verification MUST catch broken/unresolved `define:vars` references!
	{
		scratch: arena.Arena
		testing.expect_value(t, arena.init(&scratch, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}), nil)
		defer arena.destroy(&scratch)

		old_astro := "---\nconst accentColor = \"#2563eb\";\n---\n<style define:vars={{ accentColor, pi: Math.PI }}>.box { color: var(--accentColor); }</style>\n"
		broken_astro := "---\nconst brandColor = \"#2563eb\";\n---\n<style define:vars={{ accentColor, pi: Math.PI }}>.box { color: var(--accentColor); }</style>\n"
		fixed_astro := "---\nconst brandColor = \"#2563eb\";\n---\n<style define:vars={{ accentColor: brandColor, pi: Math.PI }}>.box { color: var(--accentColor); }</style>\n"

		broken_errs := _rename_verify_modified_buffer(&scratch, "/tmp/Card.astro", broken_astro, workspace.File_Kind.Astro, old_astro)
		testing.expect(t, broken_errs > 0, "pre-write verification must catch newly broken define:vars reference")

		arena.reset(&scratch)
		fixed_errs := _rename_verify_modified_buffer(&scratch, "/tmp/Card.astro", fixed_astro, workspace.File_Kind.Astro, old_astro)
		testing.expect_value(t, fixed_errs, u32(0))
	}
}

@(test)
test_rename_refuses_synthetic_astro_and_svelte_default_components :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "synthetic-comp-guard")
	defer _cleanup_temp_ws(root)

	_write_ws_file(t, root, "src/components/Callout.astro", "---\nconst ok = true;\n---\n<div>{ok}</div>\n")
	_write_ws_file(t, root, "src/components/Badge.svelte", "<script lang=\"ts\">\nconst label = \"hi\";\n</script>\n<span>{label}</span>\n")

	{
		res, err := run_rename(Rename_Options{
			project_root = root,
			target       = "src/components/Callout.astro#Callout",
			new_name     = "AlertBox",
		}, context.allocator)
		defer rename_result_destroy(&res)
		testing.expect_value(t, err, Rename_Error.Unsupported_Kind)
		testing.expectf(
			t,
			strings.contains(res.error_detail, "component name is derived from filename; use 'mimir refactor move' instead"),
			"expected actionable move hint for Astro component, got: %s",
			res.error_detail,
		)
	}

	{
		res, err := run_rename(Rename_Options{
			project_root = root,
			target       = "src/components/Badge.svelte#Badge",
			new_name     = "Pill",
		}, context.allocator)
		defer rename_result_destroy(&res)
		testing.expect_value(t, err, Rename_Error.Unsupported_Kind)
		testing.expectf(
			t,
			strings.contains(res.error_detail, "component name is derived from filename; use 'mimir refactor move' instead"),
			"expected actionable move hint for Svelte component, got: %s",
			res.error_detail,
		)
	}
}

@(test)
test_rename_auto_formats_with_workspace_fmt_config :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "rename-autofmt")
	defer _cleanup_temp_ws(root)

	_write_ws_file(
		t,
		root,
		"mimir.toml",
		"[workspace]\n" +
		"include = [\"src/**/*\"]\n" +
		"ignore = [\"node_modules/**\", \".mimir/**\"]\n" +
		"respect_gitignore = true\n" +
		"threads = 1\n" +
		"[fmt]\n" +
		"line_width = 60\n" +
		"indent_width = 2\n" +
		"indent_style = \"space\"\n" +
		"quotes = \"double\"\n" +
		"semicolons = \"always\"\n" +
		"trailing_commas = \"all\"\n" +
		"html_whitespace = \"css\"\n" +
		"import_order = \"\"\n" +
		"css_order = \"\"\n",
	)
	_write_ws_file(t, root, "src/lib.ts", "export function alpha() { return 1; }\nexport function beta() { return 2; }\n")
	_write_ws_file(
		t,
		root,
		"src/consumer.ts",
		"import { alpha, beta } from \"./lib\";\n\nexport const sum = alpha() + beta();\n",
	)

	cfg, st := config.load_config_discover(root, "", context.allocator)
	testing.expect_value(t, st, config.Load_Status.Ok)
	defer config.config_destroy(&cfg)

	// Renaming `alpha` -> a long identifier pushes the single-line import over `line_width = 60`!
	res, err := run_rename(Rename_Options{
		project_root = root,
		cfg          = &cfg,
		target       = "src/lib.ts#alpha",
		new_name     = "veryLongRenamedAlphaHelperFunctionName",
		threads      = 1,
	}, context.allocator)
	defer rename_result_destroy(&res)
	testing.expect_value(t, err, Rename_Error.None)

	got := _read_ws_file(t, root, "src/consumer.ts")
	defer delete(got, context.allocator)

	// Re-formatting with the exact workspace fmt options must produce ZERO diff!
	fmt_opts := mimir_fmt.options_from_config(cfg.fmt)
	fres := mimir_fmt.format_source(got, workspace.File_Kind.TS, fmt_opts, nil, nil, sp.SOURCE_ID_FIRST, context.allocator)
	defer if len(fres.output) > 0 {
		delete(fres.output, context.allocator)
	}
	testing.expect(t, fres.ok, "formatter must succeed on renamed output")
	testing.expect_value(t, got, fres.output)
}

// =============================================================================
// BUG-4A-1: Class Member Rename (Static, Subclass override/super/this, Typed Instances)
// =============================================================================

@(test)
test_rename_class_member_static_subclass_and_typed_instances :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "cls-member-full")
	defer _cleanup_temp_ws(root)

	// Part 1: Static member across same-file, direct import, aliased import, and subclass.
	_write_ws_file(
		t,
		root,
		"src/math_util.ts",
		"export class MathUtil {\n" +
		"\tstatic square(n: number) { return n * n; }\n" +
		"\tstatic quad(n: number) { return this.square(MathUtil.square(n)); }\n" +
		"}\n" +
		"export const sameFileStatic = MathUtil.square(4);\n",
	)
	_write_ws_file(
		t,
		root,
		"src/math_consumer.ts",
		"import { MathUtil, MathUtil as M } from \"./math_util\";\n" +
		"export class SubUtil extends MathUtil {\n" +
		"\tstatic override square(n: number) { return super.square(n); }\n" +
		"}\n" +
		"export const a = MathUtil.square(2) + M.square(3) + SubUtil.square(5);\n",
	)

	res1, err1 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/math_util.ts#MathUtil.square",
		new_name     = "pow2",
	}, context.allocator)
	defer rename_result_destroy(&res1)
	testing.expect_value(t, err1, Rename_Error.None)
	testing.expect_value(t, len(res1.skipped_heuristic), 0)

	got_mu := _read_ws_file(t, root, "src/math_util.ts")
	defer delete(got_mu, context.allocator)
	testing.expect(t, strings.contains(got_mu, "static pow2(n: number)"))
	testing.expect(t, strings.contains(got_mu, "this.pow2(MathUtil.pow2(n))"))
	testing.expect(t, strings.contains(got_mu, "MathUtil.pow2(4)"))

	got_mc := _read_ws_file(t, root, "src/math_consumer.ts")
	defer delete(got_mc, context.allocator)
	testing.expect(t, strings.contains(got_mc, "static override pow2(n: number) { return super.pow2(n); }"))
	testing.expect(t, strings.contains(got_mc, "MathUtil.pow2(2) + M.pow2(3) + SubUtil.pow2(5)"))

	// Part 2: Instance member with subclass override + super.m() + this.m() + typed instances + untyped heuristic kept!
	_write_ws_file(
		t,
		root,
		"src/base_calc.ts",
		"export class BaseCalc {\n" +
		"\tcompute(x: number): number { return x + 1; }\n" +
		"\trun(x: number): number { return this.compute(x); }\n" +
		"}\n",
	)
	_write_ws_file(
		t,
		root,
		"src/derived_calc.ts",
		"import { BaseCalc } from \"./base_calc\";\n" +
		"export class DerivedCalc extends BaseCalc {\n" +
		"\toverride compute(x: number): number { return super.compute(x) * 2; }\n" +
		"\tdoubleRun(x: number): number { return this.compute(x); }\n" +
		"}\n",
	)
	_write_ws_file(
		t,
		root,
		"src/calc_app.ts",
		"import { BaseCalc } from \"./base_calc\";\n" +
		"import { DerivedCalc } from \"./derived_calc\";\n" +
		"const b = new BaseCalc();\n" +
		"const d = new DerivedCalc();\n" +
		"export function useTyped(c: BaseCalc, untyped: any) {\n" +
		"\treturn b.compute(1) + d.compute(2) + c.compute(3) + untyped.compute(4);\n" +
		"}\n",
	)

	res2, err2 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/base_calc.ts#BaseCalc.compute",
		new_name     = "calculate",
	}, context.allocator)
	defer rename_result_destroy(&res2)
	testing.expect_value(t, err2, Rename_Error.None)

	got_base := _read_ws_file(t, root, "src/base_calc.ts")
	defer delete(got_base, context.allocator)
	testing.expect(t, strings.contains(got_base, "calculate(x: number): number"))
	testing.expect(t, strings.contains(got_base, "this.calculate(x)"))

	got_der := _read_ws_file(t, root, "src/derived_calc.ts")
	defer delete(got_der, context.allocator)
	testing.expect(t, strings.contains(got_der, "override calculate(x: number): number { return super.calculate(x) * 2; }"))
	testing.expect(t, strings.contains(got_der, "this.calculate(x)"))

	got_app := _read_ws_file(t, root, "src/calc_app.ts")
	defer delete(got_app, context.allocator)
	testing.expect(t, strings.contains(got_app, "b.calculate(1) + d.calculate(2) + c.calculate(3) + untyped.compute(4)"))

	// BUG-4A-5: Already-rewritten `b.compute`/`d.compute`/`c.compute` on line 6 MUST be filtered out,
	// while the separate untyped `untyped.compute` on the EXACT SAME LINE 6 MUST remain in `skipped_heuristic`!
	testing.expect_value(t, len(res2.skipped_heuristic), 1)
	if len(res2.skipped_heuristic) == 1 {
		testing.expect_value(t, res2.skipped_heuristic[0].rel_path, "src/calc_app.ts")
		testing.expect_value(t, res2.skipped_heuristic[0].line, i64(6))
	}
}

// =============================================================================
// BUG-4A-2: TS Constructor Parameter Property (`constructor(public id: number)`)
// =============================================================================

@(test)
test_rename_ts_constructor_parameter_property :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "ctor-param-prop")
	defer _cleanup_temp_ws(root)

	_write_ws_file(
		t,
		root,
		"src/user.ts",
		"export class User {\n" +
		"\tconstructor(public id: number, private readonly label: string) {\n" +
		"\t\tconsole.log(id, this.id, this.label);\n" +
		"\t}\n" +
		"\tgetId() { return this.id; }\n" +
		"\tgetLabel() { return this.label; }\n" +
		"}\n",
	)
	_write_ws_file(
		t,
		root,
		"src/use_user.ts",
		"import { User } from \"./user\";\n" +
		"const u = new User(1, \"admin\");\n" +
		"export const uid = u.id;\n",
	)

	// 1. Rename `public id` via `file:line:col` pointing at `id` on line 2 col 21!
	res1, err1 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/user.ts:2:21",
		new_name     = "userId",
	}, context.allocator)
	defer rename_result_destroy(&res1)
	testing.expect_value(t, err1, Rename_Error.None)

	got_u := _read_ws_file(t, root, "src/user.ts")
	defer delete(got_u, context.allocator)
	testing.expect(t, strings.contains(got_u, "constructor(public userId: number, private readonly label: string)"))
	testing.expect(t, strings.contains(got_u, "console.log(userId, this.userId, this.label)"))
	testing.expect(t, strings.contains(got_u, "return this.userId;"))

	got_use := _read_ws_file(t, root, "src/use_user.ts")
	defer delete(got_use, context.allocator)
	testing.expect(t, strings.contains(got_use, "export const uid = u.userId;"))

	// 2. Rename `private readonly label` via `#User.label` qualname!
	res2, err2 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/user.ts#User.label",
		new_name     = "displayName",
	}, context.allocator)
	defer rename_result_destroy(&res2)
	testing.expect_value(t, err2, Rename_Error.None)

	got_u2 := _read_ws_file(t, root, "src/user.ts")
	defer delete(got_u2, context.allocator)
	testing.expect(t, strings.contains(got_u2, "private readonly displayName: string"))
	testing.expect(t, strings.contains(got_u2, "this.displayName"))
}

// =============================================================================
// BUG-4A-3 & BUG-4A-4: `TSImportType` + Dynamic `await import(...)`
// =============================================================================

@(test)
test_rename_ts_import_type_and_dynamic_await_import :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "imptype-dynimp")
	defer _cleanup_temp_ws(root)

	_write_ws_file(t, root, "src/types.ts", "export interface MyType { val: number; }\n")
	_write_ws_file(
		t,
		root,
		"src/use_type.ts",
		"export type Alias = import(\"./types\").MyType;\n",
	)

	res1, err1 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/types.ts#MyType",
		new_name     = "RenamedType",
	}, context.allocator)
	defer rename_result_destroy(&res1)
	testing.expect_value(t, err1, Rename_Error.None)

	got_ut := _read_ws_file(t, root, "src/use_type.ts")
	defer delete(got_ut, context.allocator)
	testing.expect_value(t, got_ut, "export type Alias = import(\"./types\").RenamedType;\n")

	// Dynamic `await import("./math")` + `(await import("./math")).add` + destructured + `.then(...)`!
	_write_ws_file(t, root, "src/math.ts", "export function add(a: number, b: number) { return a + b; }\n")
	_write_ws_file(
		t,
		root,
		"src/loader.ts",
		"export async function load() {\n" +
		"\tconst mod = await import(\"./math\");\n" +
		"\tconst { add } = await import(\"./math\");\n" +
		"\tconst x = mod.add(1, 2) + add(3, 4) + (await import(\"./math\")).add(5, 6);\n" +
		"\tconst y = await import(\"./math\").then((m) => m.add(7, 8));\n" +
		"\treturn x + y;\n" +
		"}\n",
	)

	res2, err2 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/math.ts#add",
		new_name     = "sumNumbers",
	}, context.allocator)
	defer rename_result_destroy(&res2)
	testing.expect_value(t, err2, Rename_Error.None)

	got_ld := _read_ws_file(t, root, "src/loader.ts")
	defer delete(got_ld, context.allocator)
	testing.expect(t, strings.contains(got_ld, "mod.sumNumbers(1, 2)"))
	testing.expect(t, strings.contains(got_ld, "const { sumNumbers: add } = await import(\"./math\");"))
	testing.expect(t, strings.contains(got_ld, "(await import(\"./math\")).sumNumbers(5, 6)"))
	testing.expect(t, strings.contains(got_ld, "m.sumNumbers(7, 8)"))
	testing.expect_value(t, len(res2.skipped_heuristic), 0)
}

// =============================================================================
// BUG-4A-6: Interface Properties (`UserProfile.email`) by `#qualname` and `file:line:col`
// =============================================================================

@(test)
test_rename_interface_property_qualname_and_loc :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "iface-prop")
	defer _cleanup_temp_ws(root)

	_write_ws_file(
		t,
		root,
		"src/types.ts",
		"export interface UserProfile {\n" +
		"\temail: string;\n" +
		"\trole: string;\n" +
		"}\n" +
		"export interface AdminProfile extends UserProfile {\n" +
		"\tlevel: number;\n" +
		"}\n",
	)
	_write_ws_file(
		t,
		root,
		"src/profile.ts",
		"import type { UserProfile, AdminProfile } from \"./types\";\n" +
		"export class Account implements UserProfile {\n" +
		"\temail = \"a@b.c\";\n" +
		"\trole = \"user\";\n" +
		"\tgetEmail() { return this.email; }\n" +
		"}\n" +
		"export function makeProfile(email: string): UserProfile {\n" +
		"\treturn { email, role: \"member\" };\n" +
		"}\n" +
		"export function readProfile(u: UserProfile, a: AdminProfile, raw: any) {\n" +
		"\tconst lit: UserProfile = { email: \"x@y.z\", role: \"admin\" };\n" +
		"\tconst { email } = u;\n" +
		"\treturn u.email + a.email + lit.email + email + raw.email;\n" +
		"}\n",
	)

	// 1. Rename `UserProfile.email` -> `contactEmail` via `#qualname`!
	res1, err1 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/types.ts#UserProfile.email",
		new_name     = "contactEmail",
	}, context.allocator)
	defer rename_result_destroy(&res1)
	testing.expect_value(t, err1, Rename_Error.None)

	got_t := _read_ws_file(t, root, "src/types.ts")
	defer delete(got_t, context.allocator)
	testing.expect(t, strings.contains(got_t, "contactEmail: string;"))

	got_p := _read_ws_file(t, root, "src/profile.ts")
	defer delete(got_p, context.allocator)
	testing.expect(t, strings.contains(got_p, "contactEmail = \"a@b.c\";"))
	testing.expect(t, strings.contains(got_p, "return this.contactEmail;"))
	testing.expect(t, strings.contains(got_p, "return { contactEmail: email, role: \"member\" };"))
	testing.expect(t, strings.contains(got_p, "const lit: UserProfile = { contactEmail: \"x@y.z\", role: \"admin\" };"))
	testing.expect(t, strings.contains(got_p, "const { contactEmail: email } = u;"))
	testing.expect(t, strings.contains(got_p, "u.contactEmail + a.contactEmail + lit.contactEmail + email + raw.email"))

	// Only untyped `raw.email` should remain in `skipped_heuristic`!
	testing.expect_value(t, len(res1.skipped_heuristic), 1)

	// 2. Rename `UserProfile.role` -> `userRole` via `file:line:col` (line 3 col 2)!
	res2, err2 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/types.ts:3:2",
		new_name     = "userRole",
	}, context.allocator)
	defer rename_result_destroy(&res2)
	testing.expect_value(t, err2, Rename_Error.None)

	got_t2 := _read_ws_file(t, root, "src/types.ts")
	defer delete(got_t2, context.allocator)
	testing.expect(t, strings.contains(got_t2, "userRole: string;"))

	got_p2 := _read_ws_file(t, root, "src/profile.ts")
	defer delete(got_p2, context.allocator)
	testing.expect(t, strings.contains(got_p2, "userRole = \"user\";"))
	testing.expect(t, strings.contains(got_p2, "userRole: \"member\""))
}

// =============================================================================
// BUG-4A-7: CSS Custom Property Rename via JS/TS/Astro/Svelte ES `import`
// =============================================================================

@(test)
test_rename_css_var_imported_via_es_import_in_astro_and_svelte :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "css-es-import")
	defer _cleanup_temp_ws(root)

	_write_ws_file(t, root, "src/styles/tokens.css", ":root {\n\t--brand-primary: #3b82f6;\n}\n")
	_write_ws_file(
		t,
		root,
		"src/pages/Home.astro",
		"---\nimport \"../styles/tokens.css\";\n---\n<h1 class=\"title\">Hi</h1>\n<style>\n.title { color: var(--brand-primary); }\n</style>\n",
	)
	_write_ws_file(
		t,
		root,
		"src/App.svelte",
		"<script lang=\"ts\">\nimport \"./styles/tokens.css\";\n</script>\n<p class=\"lead\">Hi</p>\n<style>\n.lead { color: var(--brand-primary); }\n</style>\n",
	)
	_write_ws_file(t, root, "src/unrelated.css", ".other { color: var(--brand-primary); }\n")

	res, err := run_rename(Rename_Options{
		project_root = root,
		target       = "src/styles/tokens.css#--brand-primary",
		new_name     = "--accent-main",
	}, context.allocator)
	defer rename_result_destroy(&res)
	testing.expect_value(t, err, Rename_Error.None)

	got_tok := _read_ws_file(t, root, "src/styles/tokens.css")
	defer delete(got_tok, context.allocator)
	testing.expect(t, strings.contains(got_tok, "--accent-main: #3b82f6;"))

	got_astro := _read_ws_file(t, root, "src/pages/Home.astro")
	defer delete(got_astro, context.allocator)
	testing.expect(t, strings.contains(got_astro, "var(--accent-main)"))

	got_sv := _read_ws_file(t, root, "src/App.svelte")
	defer delete(got_sv, context.allocator)
	testing.expect(t, strings.contains(got_sv, "var(--accent-main)"))

	got_unrel := _read_ws_file(t, root, "src/unrelated.css")
	defer delete(got_unrel, context.allocator)
	testing.expect(t, strings.contains(got_unrel, "var(--brand-primary)"))

	// Only `src/unrelated.css` should remain in `skipped_heuristic`!
	testing.expect_value(t, len(res.skipped_heuristic), 1)
	if len(res.skipped_heuristic) == 1 {
		testing.expect_value(t, res.skipped_heuristic[0].rel_path, "src/unrelated.css")
	}
}

// =============================================================================
// Fix-React-R1 Bug 1: React Props Interface Property Rename Across JSX Call Sites
// =============================================================================

@(test)
test_rename_react_props_interface_rewrites_jsx_attributes_and_hoc_patterns :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "react-props-jsx")
	defer _cleanup_temp_ws(root)

	_write_ws_file(
		t,
		root,
		"src/DataTable.tsx",
		"import React, { forwardRef, memo, type FC, type PropsWithChildren } from \"react\";\n" +
		"export interface DataTableProps<T = unknown> {\n" +
		"\temptyMessage?: string;\n" +
		"\tdisabled?: boolean;\n" +
		"\trows?: T[];\n" +
		"}\n" +
		"export function DataTable<T>({ emptyMessage = \"None\", disabled }: DataTableProps<T>) {\n" +
		"\treturn <div data-disabled={disabled}>{emptyMessage}</div>;\n" +
		"}\n" +
		"export const FcTable: FC<DataTableProps> = ({ emptyMessage }) => <p>{emptyMessage}</p>;\n" +
		"export const WithChildrenTable = (props: PropsWithChildren<DataTableProps>) => <div>{props.emptyMessage}</div>;\n" +
		"export const IntersectTable = (props: DataTableProps & { id?: string }) => <div>{props.emptyMessage}</div>;\n" +
		"export const RefTable = forwardRef<HTMLDivElement, DataTableProps>((props, _ref) => <div>{props.emptyMessage}</div>);\n" +
		"export const MemoTable = memo(DataTable);\n" +
		"export class ClassTable extends React.Component<DataTableProps, {}> {\n" +
		"\trender() {\n" +
		"\t\tconst { emptyMessage } = this.props;\n" +
		"\t\treturn <span>{this.props.emptyMessage ?? emptyMessage}</span>;\n" +
		"\t}\n" +
		"}\n" +
		"export function OtherComp({ emptyMessage }: { emptyMessage?: string }) {\n" +
		"\treturn <em>{emptyMessage}</em>;\n" +
		"}\n",
	)
	_write_ws_file(
		t,
		root,
		"src/DefaultTable.tsx",
		"import type { DataTableProps } from \"./DataTable\";\n" +
		"export default function DefaultTable({ emptyMessage }: DataTableProps) {\n" +
		"\treturn <div>{emptyMessage}</div>;\n" +
		"}\n",
	)
	_write_ws_file(
		t,
		root,
		"src/barrel.ts",
		"export * from \"./DataTable\";\n" +
		"export { DataTable as GridTable } from \"./DataTable\";\n",
	)
	_write_ws_file(
		t,
		root,
		"src/App.tsx",
		"import { DataTable, DataTable as DT, FcTable, WithChildrenTable, IntersectTable, RefTable, MemoTable, ClassTable, OtherComp } from \"./DataTable\";\n" +
		"import { GridTable } from \"./barrel\";\n" +
		"import * as UI from \"./DataTable\";\n" +
		"import DefTable from \"./DefaultTable\";\n" +
		"interface User { name: string; }\n" +
		"export function App(spreadProps: Record<string, unknown>) {\n" +
		"\treturn (\n" +
		"\t\t<div>\n" +
		"\t\t\t<DataTable emptyMessage=\"No rows.\" disabled />\n" +
		"\t\t\t<DataTable<User> emptyMessage=\"No users.\" {...spreadProps} />\n" +
		"\t\t\t<DT emptyMessage=\"Aliased\" />\n" +
		"\t\t\t<GridTable emptyMessage=\"Barrel\" />\n" +
		"\t\t\t<UI.DataTable emptyMessage=\"Namespace\" />\n" +
		"\t\t\t<UI.OtherComp emptyMessage=\"KeepNS\" />\n" +
		"\t\t\t<FcTable emptyMessage=\"FC\" />\n" +
		"\t\t\t<WithChildrenTable emptyMessage=\"Children\" />\n" +
		"\t\t\t<IntersectTable emptyMessage=\"Intersect\" />\n" +
		"\t\t\t<RefTable emptyMessage=\"Ref\" />\n" +
		"\t\t\t<MemoTable emptyMessage=\"Memo\" />\n" +
		"\t\t\t<ClassTable emptyMessage=\"Class\" />\n" +
		"\t\t\t<DefTable emptyMessage=\"Default\" />\n" +
		"\t\t\t<OtherComp emptyMessage=\"KeepOther\" />\n" +
		"\t\t\t<section emptyMessage=\"KeepIntrinsic\" />\n" +
		"\t\t</div>\n" +
		"\t);\n" +
		"}\n",
	)

	// 1. Rename `DataTableProps.emptyMessage` -> `emptyText`!
	res1, err1 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/DataTable.tsx#DataTableProps.emptyMessage",
		new_name     = "emptyText",
	}, context.allocator)
	defer rename_result_destroy(&res1)
	testing.expect_value(t, err1, Rename_Error.None)
	testing.expect_value(t, res1.verified, true)

	got_dt := _read_ws_file(t, root, "src/DataTable.tsx")
	defer delete(got_dt, context.allocator)
	testing.expectf(t, strings.contains(got_dt, "emptyText?: string;"), "interface prop not renamed:\n%s", got_dt)
	testing.expectf(t, strings.contains(got_dt, "{ emptyText: emptyMessage = \"None\", disabled }: DataTableProps<T>"), "destructured prop not expanded:\n%s", got_dt)
	testing.expectf(t, strings.contains(got_dt, "FcTable: FC<DataTableProps> = ({ emptyText: emptyMessage }) =>"), "FC destructured prop not expanded:\n%s", got_dt)
	testing.expectf(t, strings.contains(got_dt, "{props.emptyText}"), "PropsWithChildren/Intersect/Ref body prop not renamed:\n%s", got_dt)
	testing.expectf(t, strings.contains(got_dt, "const { emptyText: emptyMessage } = this.props;"), "ClassTable destructuring not renamed:\n%s", got_dt)
	testing.expectf(t, strings.contains(got_dt, "this.props.emptyText ?? emptyMessage"), "ClassTable this.props not renamed:\n%s", got_dt)
	testing.expectf(t, strings.contains(got_dt, "OtherComp({ emptyMessage }: { emptyMessage?: string })"), "unrelated OtherComp must stay untouched:\n%s", got_dt)

	got_app := _read_ws_file(t, root, "src/App.tsx")
	defer delete(got_app, context.allocator)
	testing.expectf(t, strings.contains(got_app, `<DataTable emptyText="No rows." disabled />`), "direct JSX attr missing:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<DataTable<User> emptyText="No users." {...spreadProps} />`), "generic JSX attr / spread preservation failed:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<DT emptyText="Aliased" />`), "aliased component JSX attr missing:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<GridTable emptyText="Barrel" />`), "barrel re-exported component JSX attr missing:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<UI.DataTable emptyText="Namespace" />`), "namespace component JSX attr missing:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<UI.OtherComp emptyMessage="KeepNS" />`), "unrelated namespace component must stay untouched:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<FcTable emptyText="FC" />`), "FC component JSX attr missing:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<WithChildrenTable emptyText="Children" />`), "PropsWithChildren JSX attr missing:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<IntersectTable emptyText="Intersect" />`), "intersection component JSX attr missing:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<RefTable emptyText="Ref" />`), "forwardRef component JSX attr missing:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<MemoTable emptyText="Memo" />`), "memo component JSX attr missing:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<ClassTable emptyText="Class" />`), "class component JSX attr missing:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<DefTable emptyText="Default" />`), "default exported component JSX attr missing:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<OtherComp emptyMessage="KeepOther" />`), "unrelated OtherComp JSX attr must stay untouched:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<section emptyMessage="KeepIntrinsic" />`), "intrinsic element attr must stay untouched:\n%s", got_app)

	// 2. Rename boolean shorthand prop `DataTableProps.disabled` -> `isDisabled`!
	res2, err2 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/DataTable.tsx#DataTableProps.disabled",
		new_name     = "isDisabled",
	}, context.allocator)
	defer rename_result_destroy(&res2)
	testing.expect_value(t, err2, Rename_Error.None)
	testing.expect_value(t, res2.verified, true)

	got_app2 := _read_ws_file(t, root, "src/App.tsx")
	defer delete(got_app2, context.allocator)
	testing.expectf(t, strings.contains(got_app2, `<DataTable emptyText="No rows." isDisabled />`), "boolean shorthand JSX prop not renamed:\n%s", got_app2)
}

// =============================================================================
// Fix-React-R1 Bug 2: Typed Array-of-Interface Literals, Callbacks, `for..of`, Indexed Reads
// =============================================================================

@(test)
test_rename_interface_prop_in_typed_arrays_callbacks_for_of_and_indexed_reads :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "iface-typed-arrays")
	defer _cleanup_temp_ws(root)

	_write_ws_file(
		t,
		root,
		"src/DataTable.tsx",
		"export interface Column<T> {\n" +
		"\tkey: keyof T & string;\n" +
		"\theader: string;\n" +
		"}\n" +
		"export interface TableProps<T> {\n" +
		"\tcolumns: readonly Column<T>[];\n" +
		"}\n" +
		"export function DataTable<T>({ columns }: { columns: readonly Column<T>[] }) {\n" +
		"\tconst first = columns[0];\n" +
		"\tconst firstHdr = first.header + columns[0].header + (columns[0]?.header ?? \"\");\n" +
		"\tconst filtered = columns.filter((c) => c.header.length > 0);\n" +
		"\tconst destructured = columns.map(({ header }) => header);\n" +
		"\tconst joined = columns.reduce((acc, col) => acc + col.header, \"\");\n" +
		"\tlet loopOut = \"\";\n" +
		"\tfor (const col of columns) {\n" +
		"\t\tloopOut += col.header;\n" +
		"\t}\n" +
		"\tfor (const { header } of filtered) {\n" +
		"\t\tloopOut += header;\n" +
		"\t}\n" +
		"\tvoid firstHdr;\n" +
		"\tvoid destructured;\n" +
		"\tvoid joined;\n" +
		"\tvoid loopOut;\n" +
		"\treturn <tr>{columns.map((column) => <th key={column.key}>{column.header}</th>)}</tr>;\n" +
		"}\n" +
		"export function TableByInterface<T>(props: TableProps<T>) {\n" +
		"\treturn <tr>{props.columns.map((c) => <th>{c.header}</th>)}</tr>;\n" +
		"}\n",
	)
	_write_ws_file(
		t,
		root,
		"src/App.tsx",
		"import { DataTable, type Column } from \"./DataTable\";\n" +
		"interface User { name: string; }\n" +
		"const header = \"Full Name\";\n" +
		"const cols: readonly Column<User>[] = [{ key: \"name\", header: \"Name\" }];\n" +
		"const arrCols: Array<Column<User>> = [{ key: \"name\", header }];\n" +
		"const roCols: ReadonlyArray<Column<User>> = [{ key: \"name\", header: \"RO\" }];\n" +
		"function acceptCols(cs: readonly Column<User>[]) { return cs.some((c) => c.header === \"Name\"); }\n" +
		"const callOk = acceptCols([{ key: \"name\", header: \"Inline\" }]);\n" +
		"// Unrelated untyped array MUST NEVER be modified!\n" +
		"const unrelated = [{ header: \"KeepMe\" }];\n" +
		"const keepList = unrelated.map((item) => item.header);\n" +
		"export function App() {\n" +
		"\tvoid arrCols;\n" +
		"\tvoid roCols;\n" +
		"\tvoid callOk;\n" +
		"\tvoid keepList;\n" +
		"\treturn <DataTable columns={cols} />;\n" +
		"}\n",
	)

	res, err := run_rename(Rename_Options{
		project_root = root,
		target       = "src/DataTable.tsx#Column.header",
		new_name     = "title",
	}, context.allocator)
	defer rename_result_destroy(&res)
	testing.expect_value(t, err, Rename_Error.None)
	testing.expect_value(t, res.verified, true)

	got_dt := _read_ws_file(t, root, "src/DataTable.tsx")
	defer delete(got_dt, context.allocator)
	testing.expectf(t, strings.contains(got_dt, "title: string;"), "Column.header not renamed:\n%s", got_dt)
	testing.expectf(t, strings.contains(got_dt, "first.title + columns[0].title + (columns[0]?.title ?? \"\")"), "indexed reads not renamed:\n%s", got_dt)
	testing.expectf(t, strings.contains(got_dt, "columns.filter((c) => c.title.length > 0)"), ".filter callback not renamed:\n%s", got_dt)
	testing.expectf(t, strings.contains(got_dt, "columns.map(({ title: header }) => header)"), "destructured .map callback not expanded:\n%s", got_dt)
	testing.expectf(t, strings.contains(got_dt, "columns.reduce((acc, col) => acc + col.title, \"\")"), ".reduce callback param 1 not renamed:\n%s", got_dt)
	testing.expectf(t, strings.contains(got_dt, "loopOut += col.title;"), "for..of binding member not renamed:\n%s", got_dt)
	testing.expectf(t, strings.contains(got_dt, "for (const { title: header } of filtered)"), "for..of destructuring not expanded:\n%s", got_dt)
	testing.expectf(t, strings.contains(got_dt, "{columns.map((column) => <th key={column.key}>{column.title}</th>)}"), "JSX .map callback not renamed:\n%s", got_dt)
	testing.expectf(t, strings.contains(got_dt, "props.columns.map((c) => <th>{c.title}</th>)"), "interface-typed props.columns.map not renamed:\n%s", got_dt)

	got_app := _read_ws_file(t, root, "src/App.tsx")
	defer delete(got_app, context.allocator)
	testing.expectf(t, strings.contains(got_app, `const cols: readonly Column<User>[] = [{ key: "name", title: "Name" }];`), "readonly array literal not renamed:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `const arrCols: Array<Column<User>> = [{ key: "name", title: header }];`), "Array<T> shorthand literal not expanded:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `const roCols: ReadonlyArray<Column<User>> = [{ key: "name", title: "RO" }];`), "ReadonlyArray<T> literal not renamed:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `cs.some((c) => c.title === "Name")`), ".some callback not renamed:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `acceptCols([{ key: "name", title: "Inline" }])`), "typed call-arg array literal not renamed:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `const unrelated = [{ header: "KeepMe" }];`), "unrelated array literal must stay untouched:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `unrelated.map((item) => item.header)`), "unrelated .map must stay untouched:\n%s", got_app)

	// ONLY the single unedited `item.header` in `App.tsx` should remain in `skipped_heuristic`!
	testing.expect_value(t, len(res.skipped_heuristic), 1)
	if len(res.skipped_heuristic) == 1 {
		testing.expect_value(t, res.skipped_heuristic[0].rel_path, "src/App.tsx")
	}
}

// =============================================================================
// Fix-React-R1 Bug 3: Compound React Component Sub-Members & JSX Member Tags
// =============================================================================

@(test)
test_rename_compound_react_component_members_and_jsx_member_tags :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "compound-react-rename")
	defer _cleanup_temp_ws(root)

	_write_ws_file(
		t,
		root,
		"src/Tabs.tsx",
		"function TabsRoot({ children }: { children?: any }) { return <div>{children}</div>; }\n" +
		"function TabsTrigger({ children }: { children?: any }) { return <button>{children}</button>; }\n" +
		"function TabsContent({ children }: { children?: any }) { return <section>{children}</section>; }\n" +
		"export const Tabs = Object.assign(TabsRoot, { Trigger: TabsTrigger, Content: TabsContent });\n" +
		"function CardRoot({ children }: { children?: any }) { return <article>{children}</article>; }\n" +
		"function CardHeader({ children }: { children?: any }) { return <header>{children}</header>; }\n" +
		"export const Card = { Root: CardRoot, Header: CardHeader };\n" +
		"function PanelRoot({ children }: { children?: any }) { return <div>{children}</div>; }\n" +
		"function PanelHeader({ children }: { children?: any }) { return <h2>{children}</h2>; }\n" +
		"export const Panel = Object.assign(PanelRoot, { PanelHeader });\n",
	)
	_write_ws_file(
		t,
		root,
		"src/barrel.ts",
		"export * from \"./Tabs\";\n",
	)
	_write_ws_file(
		t,
		root,
		"src/App.tsx",
		"import { Tabs, Tabs as T, Card, Panel } from \"./barrel\";\n" +
		"import * as UI from \"./Tabs\";\n" +
		"const Other = { Trigger: () => <span /> };\n" +
		"export function App() {\n" +
		"\tconst DirectRef = Tabs.Trigger;\n" +
		"\tconst { Trigger } = Tabs;\n" +
		"\tvoid DirectRef;\n" +
		"\tvoid Trigger;\n" +
		"\treturn (\n" +
		"\t\t<div>\n" +
		"\t\t\t<Tabs.Trigger>Open</Tabs.Trigger>\n" +
		"\t\t\t<Tabs.Trigger />\n" +
		"\t\t\t<T.Trigger>Aliased</T.Trigger>\n" +
		"\t\t\t<UI.Tabs.Trigger>Namespace</UI.Tabs.Trigger>\n" +
		"\t\t\t<Card.Header>Title</Card.Header>\n" +
		"\t\t\t<UI.Card.Header>NS Title</UI.Card.Header>\n" +
		"\t\t\t<Panel.PanelHeader>Shorthand</Panel.PanelHeader>\n" +
		"\t\t\t<Other.Trigger>Keep</Other.Trigger>\n" +
		"\t\t</div>\n" +
		"\t);\n" +
		"}\n",
	)

	// 1. Rename `Tabs.Trigger` -> `TabButton` via `#qualname`!
	res1, err1 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/Tabs.tsx#Tabs.Trigger",
		new_name     = "TabButton",
	}, context.allocator)
	defer rename_result_destroy(&res1)
	testing.expect_value(t, err1, Rename_Error.None)
	testing.expect_value(t, res1.verified, true)

	got_tabs1 := _read_ws_file(t, root, "src/Tabs.tsx")
	defer delete(got_tabs1, context.allocator)
	testing.expectf(t, strings.contains(got_tabs1, "export const Tabs = Object.assign(TabsRoot, { TabButton: TabsTrigger, Content: TabsContent });"), "Object.assign key not renamed:\n%s", got_tabs1)

	got_app1 := _read_ws_file(t, root, "src/App.tsx")
	defer delete(got_app1, context.allocator)
	testing.expectf(t, strings.contains(got_app1, "const DirectRef = Tabs.TabButton;"), "member access not renamed:\n%s", got_app1)
	testing.expectf(t, strings.contains(got_app1, "const { TabButton: Trigger } = Tabs;"), "destructuring not expanded:\n%s", got_app1)
	testing.expectf(t, strings.contains(got_app1, "<Tabs.TabButton>Open</Tabs.TabButton>"), "JSX member open/close tags not renamed:\n%s", got_app1)
	testing.expectf(t, strings.contains(got_app1, "<Tabs.TabButton />"), "self-closing JSX member tag not renamed:\n%s", got_app1)
	testing.expectf(t, strings.contains(got_app1, "<T.TabButton>Aliased</T.TabButton>"), "aliased JSX member open/close tags not renamed:\n%s", got_app1)
	testing.expectf(t, strings.contains(got_app1, "<UI.Tabs.TabButton>Namespace</UI.Tabs.TabButton>"), "namespace JSX member open/close tags not renamed:\n%s", got_app1)
	testing.expectf(t, strings.contains(got_app1, "<Other.Trigger>Keep</Other.Trigger>"), "unrelated Other.Trigger must stay untouched:\n%s", got_app1)

	// 2. Rename `Card.Header` -> `CardTitle` via `file:line:col` (line 7, col 39 = `Header` in `export const Card = { Root: CardRoot, Header: CardHeader };`)!
	res2, err2 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/Tabs.tsx:7:39",
		new_name     = "CardTitle",
	}, context.allocator)
	defer rename_result_destroy(&res2)
	testing.expect_value(t, err2, Rename_Error.None)
	testing.expect_value(t, res2.verified, true)

	got_tabs2 := _read_ws_file(t, root, "src/Tabs.tsx")
	defer delete(got_tabs2, context.allocator)
	testing.expectf(t, strings.contains(got_tabs2, "export const Card = { Root: CardRoot, CardTitle: CardHeader };"), "Card.Header key not renamed via file:line:col:\n%s", got_tabs2)

	got_app2 := _read_ws_file(t, root, "src/App.tsx")
	defer delete(got_app2, context.allocator)
	testing.expectf(t, strings.contains(got_app2, "<Card.CardTitle>Title</Card.CardTitle>"), "Card.Header JSX tag not renamed:\n%s", got_app2)
	testing.expectf(t, strings.contains(got_app2, "<UI.Card.CardTitle>NS Title</UI.Card.CardTitle>"), "UI.Card.Header JSX tag not renamed:\n%s", got_app2)

	// 3. Rename shorthand compound property `Panel.PanelHeader` -> `Header` (expands `{ PanelHeader }` -> `{ Header: PanelHeader }`)!
	res3, err3 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/Tabs.tsx#Panel.PanelHeader",
		new_name     = "Header",
	}, context.allocator)
	defer rename_result_destroy(&res3)
	testing.expect_value(t, err3, Rename_Error.None)
	testing.expect_value(t, res3.verified, true)

	got_tabs3 := _read_ws_file(t, root, "src/Tabs.tsx")
	defer delete(got_tabs3, context.allocator)
	testing.expectf(t, strings.contains(got_tabs3, "export const Panel = Object.assign(PanelRoot, { Header: PanelHeader });"), "shorthand compound key not expanded:\n%s", got_tabs3)

	got_app3 := _read_ws_file(t, root, "src/App.tsx")
	defer delete(got_app3, context.allocator)
	testing.expectf(t, strings.contains(got_app3, "<Panel.Header>Shorthand</Panel.Header>"), "shorthand compound JSX member tag not renamed:\n%s", got_app3)

	// 4. Collision check: renaming `Tabs.TabButton` to existing `Content` must refuse cleanly!
	res4, err4 := run_rename(Rename_Options{
		project_root = root,
		target       = "src/Tabs.tsx#Tabs.TabButton",
		new_name     = "Content",
	}, context.allocator)
	defer rename_result_destroy(&res4)
	testing.expect_value(t, err4, Rename_Error.Scope_Collision)
}

// =============================================================================
// Red-Team Polish Tests (P1, P2-1, P2-2, P2-3, P3-2)
// =============================================================================

@(test)
test_rename_anonymous_export_default_wrapped_react_components :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "anon-export-default-react")
	defer _cleanup_temp_ws(root)

	_write_ws_file(
		t,
		root,
		"src/types.ts",
		"export interface BtnProps {\n" +
		"\tdisabled?: boolean;\n" +
		"}\n",
	)
	_write_ws_file(
		t,
		root,
		"src/ForwardBtn.tsx",
		"import React from \"react\";\n" +
		"import type { BtnProps } from \"./types\";\n" +
		"export default React.forwardRef<HTMLButtonElement, BtnProps>(({ disabled }, ref) => (\n" +
		"\t<button disabled={disabled} ref={ref}>Click</button>\n" +
		"));\n",
	)
	_write_ws_file(
		t,
		root,
		"src/MemoBtn.tsx",
		"import React from \"react\";\n" +
		"import type { BtnProps } from \"./types\";\n" +
		"export default React.memo<BtnProps>(({ disabled }) => <button disabled={disabled}>Memo</button>);\n",
	)
	_write_ws_file(
		t,
		root,
		"src/CastBtn.tsx",
		"import React from \"react\";\n" +
		"import type { BtnProps } from \"./types\";\n" +
		"export default ((props) => <button disabled={props.disabled}>Cast</button>) as React.FC<BtnProps>;\n",
	)
	_write_ws_file(
		t,
		root,
		"src/UnrelatedBtn.tsx",
		"import React from \"react\";\n" +
		"export default React.memo<{ disabled?: boolean }>(({ disabled }) => <button disabled={disabled}>Other</button>);\n",
	)
	_write_ws_file(
		t,
		root,
		"src/App.tsx",
		"import ForwardBtn from \"./ForwardBtn\";\n" +
		"import MemoBtn from \"./MemoBtn\";\n" +
		"import CastBtn from \"./CastBtn\";\n" +
		"import UnrelatedBtn from \"./UnrelatedBtn\";\n" +
		"export function App() {\n" +
		"\treturn (\n" +
		"\t\t<div>\n" +
		"\t\t\t<ForwardBtn disabled />\n" +
		"\t\t\t<MemoBtn disabled={true} />\n" +
		"\t\t\t<CastBtn disabled />\n" +
		"\t\t\t<UnrelatedBtn disabled />\n" +
		"\t\t</div>\n" +
		"\t);\n" +
		"}\n",
	)

	res, err := run_rename(Rename_Options{
		project_root = root,
		target       = "src/types.ts#BtnProps.disabled",
		new_name     = "isDisabled",
	}, context.allocator)
	defer rename_result_destroy(&res)
	testing.expect_value(t, err, Rename_Error.None)
	testing.expect_value(t, res.verified, true)

	got_fwd := _read_ws_file(t, root, "src/ForwardBtn.tsx")
	defer delete(got_fwd, context.allocator)
	testing.expectf(t, strings.contains(got_fwd, "({ isDisabled: disabled }, ref)"), "forwardRef default export param not rewritten:\n%s", got_fwd)

	got_memo := _read_ws_file(t, root, "src/MemoBtn.tsx")
	defer delete(got_memo, context.allocator)
	testing.expectf(t, strings.contains(got_memo, "({ isDisabled: disabled })"), "memo default export param not rewritten:\n%s", got_memo)

	got_cast := _read_ws_file(t, root, "src/CastBtn.tsx")
	defer delete(got_cast, context.allocator)
	testing.expectf(t, strings.contains(got_cast, "props.isDisabled"), "as React.FC default export props access not rewritten:\n%s", got_cast)

	got_unrel := _read_ws_file(t, root, "src/UnrelatedBtn.tsx")
	defer delete(got_unrel, context.allocator)
	testing.expectf(t, strings.contains(got_unrel, "({ disabled }) => <button disabled={disabled}>"), "unrelated default export must stay untouched:\n%s", got_unrel)

	got_app := _read_ws_file(t, root, "src/App.tsx")
	defer delete(got_app, context.allocator)
	testing.expectf(t, strings.contains(got_app, "<ForwardBtn isDisabled />"), "ForwardBtn JSX prop not rewritten:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, "<MemoBtn isDisabled={true} />"), "MemoBtn JSX prop not rewritten:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, "<CastBtn isDisabled />"), "CastBtn JSX prop not rewritten:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, "<UnrelatedBtn disabled />"), "UnrelatedBtn JSX prop must stay untouched:\n%s", got_app)
}

@(test)
test_rename_cross_file_typed_fn_call_args_and_nested_returns :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "cross-file-typed-fn-and-returns")
	defer _cleanup_temp_ws(root)

	_write_ws_file(
		t,
		root,
		"src/cols.ts",
		"export interface Column<T> {\n" +
		"\tkey: keyof T & string;\n" +
		"\theader: string;\n" +
		"}\n" +
		"export function renderCols<T>(cols: readonly Column<T>[]): number {\n" +
		"\treturn cols.length;\n" +
		"}\n" +
		"export function useCol<T>(col: Column<T>): string {\n" +
		"\treturn col.header;\n" +
		"}\n" +
		"export const buildCols = <T>(mode: string, flag: boolean): Column<T>[] => {\n" +
		"\tconst innerArrow = () => {\n" +
		"\t\treturn [{ header: \"KeepInnerArrow\" }];\n" +
		"\t};\n" +
		"\tfunction innerFn() {\n" +
		"\t\treturn [{ header: \"KeepInnerFn\" }];\n" +
		"\t}\n" +
		"\tvoid innerArrow;\n" +
		"\tvoid innerFn;\n" +
		"\tif (flag) {\n" +
		"\t\treturn [{ key: \"a\" as keyof T & string, header: \"FromIf\" }];\n" +
		"\t}\n" +
		"\tswitch (mode) {\n" +
		"\tcase \"s\":\n" +
		"\t\treturn [{ key: \"b\" as keyof T & string, header: \"FromSwitch\" }];\n" +
		"\t}\n" +
		"\ttry {\n" +
		"\t\treturn [{ key: \"c\" as keyof T & string, header: \"FromTry\" }];\n" +
		"\t} catch {\n" +
		"\t\treturn [{ key: \"d\" as keyof T & string, header: \"FromCatch\" }];\n" +
		"\t}\n" +
		"};\n" +
		"export function buildSingle<T>(items: boolean[]): Column<T> {\n" +
		"\tfor (const item of items) {\n" +
		"\t\tif (item) {\n" +
		"\t\t\treturn { key: \"k\" as keyof T & string, header: \"FromLoop\" };\n" +
		"\t\t}\n" +
		"\t}\n" +
		"\treturn { key: \"k\" as keyof T & string, header: \"Fallback\" };\n" +
		"}\n",
	)
	_write_ws_file(
		t,
		root,
		"src/barrel.ts",
		"export { renderCols as drawCols } from \"./cols\";\n" +
		"export * from \"./cols\";\n",
	)
	// Consumer intentionally does NOT import `Column` directly!
	_write_ws_file(
		t,
		root,
		"src/consumer.ts",
		"import { renderCols, useCol, drawCols } from \"./barrel\";\n" +
		"import * as Cols from \"./cols\";\n" +
		"function unrelated(xs: { header: string }[]) { return xs.length; }\n" +
		"export function run() {\n" +
		"\tconst a = renderCols([{ key: \"name\", header: \"A\" }]);\n" +
		"\tconst b = useCol({ key: \"name\", header: \"B\" });\n" +
		"\tconst c = drawCols([{ key: \"name\", header: \"C\" }]);\n" +
		"\tconst d = Cols.renderCols([{ key: \"name\", header: \"D\" }]);\n" +
		"\tconst e = unrelated([{ header: \"KeepUnrelated\" }]);\n" +
		"\treturn { a, b, c, d, e };\n" +
		"}\n",
	)

	res, err := run_rename(Rename_Options{
		project_root = root,
		target       = "src/cols.ts#Column.header",
		new_name     = "title",
	}, context.allocator)
	defer rename_result_destroy(&res)
	testing.expect_value(t, err, Rename_Error.None)
	testing.expect_value(t, res.verified, true)

	got_cols := _read_ws_file(t, root, "src/cols.ts")
	defer delete(got_cols, context.allocator)
	testing.expectf(t, strings.contains(got_cols, `title: "FromIf"`), "nested if return not renamed:\n%s", got_cols)
	testing.expectf(t, strings.contains(got_cols, `title: "FromSwitch"`), "nested switch return not renamed:\n%s", got_cols)
	testing.expectf(t, strings.contains(got_cols, `title: "FromTry"`), "nested try return not renamed:\n%s", got_cols)
	testing.expectf(t, strings.contains(got_cols, `title: "FromCatch"`), "nested catch return not renamed:\n%s", got_cols)
	testing.expectf(t, strings.contains(got_cols, `title: "FromLoop"`), "nested loop return not renamed:\n%s", got_cols)
	testing.expectf(t, strings.contains(got_cols, `title: "Fallback"`), "top-level return not renamed:\n%s", got_cols)
	testing.expectf(t, strings.contains(got_cols, `header: "KeepInnerArrow"`), "inner arrow return must stay untouched:\n%s", got_cols)
	testing.expectf(t, strings.contains(got_cols, `header: "KeepInnerFn"`), "inner function return must stay untouched:\n%s", got_cols)

	got_cons := _read_ws_file(t, root, "src/consumer.ts")
	defer delete(got_cons, context.allocator)
	testing.expectf(t, strings.contains(got_cons, `renderCols([{ key: "name", title: "A" }])`), "cross-file array call-arg not renamed:\n%s", got_cons)
	testing.expectf(t, strings.contains(got_cons, `useCol({ key: "name", title: "B" })`), "cross-file object call-arg not renamed:\n%s", got_cons)
	testing.expectf(t, strings.contains(got_cons, `drawCols([{ key: "name", title: "C" }])`), "barrel aliased fn call-arg not renamed:\n%s", got_cons)
	testing.expectf(t, strings.contains(got_cons, `Cols.renderCols([{ key: "name", title: "D" }])`), "namespace fn call-arg not renamed:\n%s", got_cons)
	testing.expectf(t, strings.contains(got_cons, `unrelated([{ header: "KeepUnrelated" }])`), "unrelated fn call-arg must stay untouched:\n%s", got_cons)
}

@(test)
test_rename_cross_file_container_interface_and_type_alias_props :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "cross-file-container-props")
	defer _cleanup_temp_ws(root)

	_write_ws_file(
		t,
		root,
		"src/types.ts",
		"export interface Column<T> {\n" +
		"\tkey: keyof T & string;\n" +
		"\theader: string;\n" +
		"}\n" +
		"export interface TableConfig<T> {\n" +
		"\tcolumns: readonly Column<T>[];\n" +
		"\tprimary: Column<T>;\n" +
		"\theader: string;\n" +
		"}\n" +
		"export type TableAlias<T> = {\n" +
		"\titems: Column<T>[];\n" +
		"\tlead: Column<T>;\n" +
		"};\n",
	)
	_write_ws_file(
		t,
		root,
		"src/barrel.ts",
		"export type { TableConfig, TableAlias } from \"./types\";\n",
	)
	// Consumer imports ONLY `TableConfig` & `TableAlias` (NOT `Column`)!
	_write_ws_file(
		t,
		root,
		"src/consumer.ts",
		"import type { TableConfig, TableAlias } from \"./barrel\";\n" +
		"import type * as Types from \"./types\";\n" +
		"interface UnrelatedCfg { primary: { header: string }; columns: { header: string }[]; }\n" +
		"export function useConfig(cfg: TableConfig<unknown>, alias: TableAlias<unknown>, nsCfg: Types.TableConfig<unknown>, unrel: UnrelatedCfg) {\n" +
		"\tconst a = cfg.primary.header;\n" +
		"\tconst b = cfg.columns.map((c) => c.header);\n" +
		"\tconst { columns, primary } = cfg;\n" +
		"\tconst c = primary.header;\n" +
		"\tconst d = columns.map(({ header }) => header);\n" +
		"\tconst e = alias.lead.header + alias.items[0].header;\n" +
		"\tconst f = nsCfg.primary.header;\n" +
		"\tconst keepSelfHeader = cfg.header;\n" +
		"\tconst keepUnrel = unrel.primary.header;\n" +
		"\treturn { a, b, c, d, e, f, keepSelfHeader, keepUnrel };\n" +
		"}\n" +
		"export function useDestructured({ columns, primary }: TableConfig<unknown>) {\n" +
		"\treturn [primary.header, ...columns.map((c) => c.header)];\n" +
		"}\n" +
		"export const literalCfg: TableConfig<unknown> = {\n" +
		"\tprimary: { key: \"id\" as never, header: \"ID\" },\n" +
		"\tcolumns: [{ key: \"name\" as never, header: \"Name\" }],\n" +
		"\theader: \"KeepTableTitle\",\n" +
		"};\n",
	)

	res, err := run_rename(Rename_Options{
		project_root = root,
		target       = "src/types.ts#Column.header",
		new_name     = "title",
	}, context.allocator)
	defer rename_result_destroy(&res)
	testing.expect_value(t, err, Rename_Error.None)
	testing.expect_value(t, res.verified, true)

	got_cons := _read_ws_file(t, root, "src/consumer.ts")
	defer delete(got_cons, context.allocator)
	testing.expectf(t, strings.contains(got_cons, "const a = cfg.primary.title;"), "cfg.primary.header not renamed:\n%s", got_cons)
	testing.expectf(t, strings.contains(got_cons, "cfg.columns.map((c) => c.title)"), "cfg.columns.map not renamed:\n%s", got_cons)
	testing.expectf(t, strings.contains(got_cons, "const c = primary.title;"), "destructured primary.header not renamed:\n%s", got_cons)
	testing.expectf(t, strings.contains(got_cons, "columns.map(({ title: header }) => header)"), "destructured columns.map not renamed:\n%s", got_cons)
	testing.expectf(t, strings.contains(got_cons, "alias.lead.title + alias.items[0].title"), "type alias container props not renamed:\n%s", got_cons)
	testing.expectf(t, strings.contains(got_cons, "const f = nsCfg.primary.title;"), "namespace container type prop not renamed:\n%s", got_cons)
	testing.expectf(t, strings.contains(got_cons, "[primary.title, ...columns.map((c) => c.title)]"), "destructured param container props not renamed:\n%s", got_cons)
	testing.expectf(t, strings.contains(got_cons, `primary: { key: "id" as never, title: "ID" }`), "container object literal primary not renamed:\n%s", got_cons)
	testing.expectf(t, strings.contains(got_cons, `columns: [{ key: "name" as never, title: "Name" }]`), "container object literal columns not renamed:\n%s", got_cons)
	testing.expectf(t, strings.contains(got_cons, "const keepSelfHeader = cfg.header;"), "TableConfig's own header prop must stay untouched:\n%s", got_cons)
	testing.expectf(t, strings.contains(got_cons, `header: "KeepTableTitle"`), "TableConfig literal's own header must stay untouched:\n%s", got_cons)
	testing.expectf(t, strings.contains(got_cons, "const keepUnrel = unrel.primary.header;"), "unrelated container must stay untouched:\n%s", got_cons)
}

@(test)
test_rename_compound_subcomponent_props_across_consumers :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "compound-subcomp-props")
	defer _cleanup_temp_ws(root)

	_write_ws_file(
		t,
		root,
		"src/Tabs.tsx",
		"export interface TabsTriggerProps {\n" +
		"\tvalue: string;\n" +
		"}\n" +
		"function TabsRoot({ value, children }: { value?: string; children?: any }) {\n" +
		"\treturn <div data-val={value}>{children}</div>;\n" +
		"}\n" +
		"function TabsTrigger({ value }: TabsTriggerProps) {\n" +
		"\treturn <button>{value}</button>;\n" +
		"}\n" +
		"function TabsContent({ value }: { value: string }) {\n" +
		"\treturn <section>{value}</section>;\n" +
		"}\n" +
		"export const Tabs = Object.assign(TabsRoot, { Trigger: TabsTrigger, Content: TabsContent });\n" +
		"export const PlainTabs = { Root: TabsRoot, Trigger: TabsTrigger, Content: TabsContent };\n",
	)
	_write_ws_file(
		t,
		root,
		"src/barrel.ts",
		"export * from \"./Tabs\";\n",
	)
	_write_ws_file(
		t,
		root,
		"src/App.tsx",
		"import { Tabs, Tabs as T, PlainTabs } from \"./barrel\";\n" +
		"import * as UI from \"./Tabs\";\n" +
		"const LocalTabs = Tabs;\n" +
		"const { Trigger } = Tabs;\n" +
		"export function App() {\n" +
		"\treturn (\n" +
		"\t\t<Tabs value=\"keepRoot\">\n" +
		"\t\t\t<Tabs.Trigger value=\"a\" />\n" +
		"\t\t\t<T.Trigger value=\"b\" />\n" +
		"\t\t\t<UI.Tabs.Trigger value=\"c\" />\n" +
		"\t\t\t<LocalTabs.Trigger value=\"d\" />\n" +
		"\t\t\t<Trigger value=\"e\" />\n" +
		"\t\t\t<PlainTabs.Trigger value=\"f\" />\n" +
		"\t\t\t<UI.PlainTabs.Trigger value=\"g\" />\n" +
		"\t\t\t<Tabs.Content value=\"keepContent\" />\n" +
		"\t\t\t<UI.Tabs.Content value=\"keepNsContent\" />\n" +
		"\t\t</Tabs>\n" +
		"\t);\n" +
		"}\n",
	)

	res, err := run_rename(Rename_Options{
		project_root = root,
		target       = "src/Tabs.tsx#TabsTriggerProps.value",
		new_name     = "tabValue",
	}, context.allocator)
	defer rename_result_destroy(&res)
	testing.expect_value(t, err, Rename_Error.None)
	testing.expect_value(t, res.verified, true)

	got_tabs := _read_ws_file(t, root, "src/Tabs.tsx")
	defer delete(got_tabs, context.allocator)
	testing.expectf(t, strings.contains(got_tabs, "tabValue: string;"), "TabsTriggerProps.value not renamed:\n%s", got_tabs)
	testing.expectf(t, strings.contains(got_tabs, "function TabsTrigger({ tabValue: value }: TabsTriggerProps)"), "TabsTrigger param not renamed:\n%s", got_tabs)
	testing.expectf(t, strings.contains(got_tabs, "function TabsRoot({ value, children }"), "TabsRoot must stay untouched:\n%s", got_tabs)
	testing.expectf(t, strings.contains(got_tabs, "function TabsContent({ value }: { value: string })"), "TabsContent must stay untouched:\n%s", got_tabs)

	got_app := _read_ws_file(t, root, "src/App.tsx")
	defer delete(got_app, context.allocator)
	testing.expectf(t, strings.contains(got_app, `<Tabs.Trigger tabValue="a" />`), "Tabs.Trigger prop not renamed:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<T.Trigger tabValue="b" />`), "T.Trigger prop not renamed:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<UI.Tabs.Trigger tabValue="c" />`), "UI.Tabs.Trigger prop not renamed:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<LocalTabs.Trigger tabValue="d" />`), "LocalTabs.Trigger prop not renamed:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<Trigger tabValue="e" />`), "destructured Trigger prop not renamed:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<PlainTabs.Trigger tabValue="f" />`), "PlainTabs.Trigger prop not renamed:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<UI.PlainTabs.Trigger tabValue="g" />`), "UI.PlainTabs.Trigger prop not renamed:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<Tabs value="keepRoot">`), "Tabs root prop must stay untouched:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<Tabs.Content value="keepContent" />`), "Tabs.Content prop must stay untouched:\n%s", got_app)
	testing.expectf(t, strings.contains(got_app, `<UI.Tabs.Content value="keepNsContent" />`), "UI.Tabs.Content prop must stay untouched:\n%s", got_app)
}

@(test)
test_rename_contextual_logical_expr_object_and_array_literals :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "logical-expr-object-array")
	defer _cleanup_temp_ws(root)

	_write_ws_file(
		t,
		root,
		"src/types.ts",
		"export interface Column<T> {\n" +
		"\tkey: keyof T & string;\n" +
		"\theader: string;\n" +
		"}\n" +
		"export interface TableConfig<T> {\n" +
		"\tprimary: Column<T>;\n" +
		"\tcolumns: Column<T>[];\n" +
		"}\n",
	)
	_write_ws_file(
		t,
		root,
		"src/consumer.ts",
		"import type { Column, TableConfig } from \"./types\";\n" +
		"interface Row { id: string; }\n" +
		"export function build(cols: (Column<Row> | undefined)[], maybeCols: Column<Row>[] | undefined, maybeCfg: TableConfig<Row> | undefined, cond: boolean, maybeFlag: { header: string } | undefined) {\n" +
		"\tconst coal: Column<Row> = cols[0] ?? { key: \"id\", header: \"C\" };\n" +
		"\tconst orOp: Column<Row> = cols[0] || { key: \"id\", header: \"O\" };\n" +
		"\tconst leftCoal: Column<Row> = ({ key: \"id\", header: \"LC\" }) ?? { key: \"id\", header: \"RC\" };\n" +
		"\tconst andOp: Column<Row> | undefined = maybeFlag && { key: \"id\", header: \"A\" };\n" +
		"\tconst andLhsSkip: Column<Row> = ({ header: \"KeepLhs\" }) && { key: \"id\", header: \"AndRhs\" };\n" +
		"\tconst nestedOp: Column<Row> = (cond && { key: \"id\", header: \"NestAnd\" }) || { key: \"id\", header: \"NestOr\" };\n" +
		"\tconst arrCoal: Column<Row>[] = maybeCols ?? [{ key: \"id\", header: \"AC\" }];\n" +
		"\tconst arrOr: Column<Row>[] = maybeCols || [{ key: \"id\", header: \"AO\" }];\n" +
		"\tconst arrAnd: Column<Row>[] | undefined = maybeFlag && [{ key: \"id\", header: \"AA\" }];\n" +
		"\tconst cfgCoal: TableConfig<Row> = maybeCfg ?? {\n" +
		"\t\tprimary: { key: \"id\", header: \"CfgP\" },\n" +
		"\t\tcolumns: [{ key: \"id\", header: \"CfgA\" }],\n" +
		"\t};\n" +
		"\treturn [coal, orOp, leftCoal, andOp, andLhsSkip, nestedOp, arrCoal, arrOr, arrAnd, cfgCoal, maybeFlag];\n" +
		"}\n",
	)

	res, err := run_rename(Rename_Options{
		project_root = root,
		target       = "src/types.ts#Column.header",
		new_name     = "title",
	}, context.allocator)
	defer rename_result_destroy(&res)
	testing.expect_value(t, err, Rename_Error.None)
	testing.expect_value(t, res.verified, true)

	got := _read_ws_file(t, root, "src/consumer.ts")
	defer delete(got, context.allocator)
	testing.expectf(t, strings.contains(got, `const coal: Column<Row> = cols[0] ?? { key: "id", title: "C" };`), "?? fallback object literal not renamed:\n%s", got)
	testing.expectf(t, strings.contains(got, `const orOp: Column<Row> = cols[0] || { key: "id", title: "O" };`), "|| fallback object literal not renamed:\n%s", got)
	testing.expectf(t, strings.contains(got, `({ key: "id", title: "LC" }) ?? { key: "id", title: "RC" }`), "?? both sides not renamed:\n%s", got)
	testing.expectf(t, strings.contains(got, `maybeFlag && { key: "id", title: "A" }`), "&& RHS object literal not renamed:\n%s", got)
	testing.expectf(t, strings.contains(got, `({ header: "KeepLhs" }) && { key: "id", title: "AndRhs" }`), "&& LHS must stay untouched while RHS renames:\n%s", got)
	testing.expectf(t, strings.contains(got, `(cond && { key: "id", title: "NestAnd" }) || { key: "id", title: "NestOr" }`), "nested && / || not renamed:\n%s", got)
	testing.expectf(t, strings.contains(got, `maybeCols ?? [{ key: "id", title: "AC" }]`), "?? array fallback not renamed:\n%s", got)
	testing.expectf(t, strings.contains(got, `maybeCols || [{ key: "id", title: "AO" }]`), "|| array fallback not renamed:\n%s", got)
	testing.expectf(t, strings.contains(got, `maybeFlag && [{ key: "id", title: "AA" }]`), "&& array RHS not renamed:\n%s", got)
	testing.expectf(t, strings.contains(got, `primary: { key: "id", title: "CfgP" }`), "?? container object literal primary not renamed:\n%s", got)
	testing.expectf(t, strings.contains(got, `columns: [{ key: "id", title: "CfgA" }]`), "?? container object literal columns not renamed:\n%s", got)
}

@(test)
test_rename_cyclic_diamond_barrel_bfs_dedup :: proc(t: ^testing.T) {
	root := _make_temp_ws(t, "cyclic-diamond-barrel")
	defer _cleanup_temp_ws(root)

	// Cyclic diamond barrel graph re-exporting an interface + React component + container type.
	_write_ws_file(
		t,
		root,
		"src/types.tsx",
		"export interface CardProps {\n" +
		"\tcaption: string;\n" +
		"}\n" +
		"export interface CardGroup {\n" +
		"\tmain: CardProps;\n" +
		"}\n" +
		"export function Card({ caption }: CardProps) {\n" +
		"\treturn <div>{caption}</div>;\n" +
		"}\n",
	)
	_write_ws_file(
		t,
		root,
		"src/b1.ts",
		"export * from \"./types\";\n" +
		"export * from \"./b2\";\n",
	)
	_write_ws_file(
		t,
		root,
		"src/b2.ts",
		"export * from \"./types\";\n" +
		"export * from \"./b1\";\n",
	)
	_write_ws_file(
		t,
		root,
		"src/mid.tsx",
		"import { Card, type CardGroup } from \"./b1\";\n" +
		"export const WrappedCard = Card;\n" +
		"export interface ExtendedGroup extends CardGroup {\n" +
		"\textra: boolean;\n" +
		"}\n",
	)
	_write_ws_file(
		t,
		root,
		"src/app.tsx",
		"import { WrappedCard, type ExtendedGroup } from \"./mid\";\n" +
		"export function App(g: ExtendedGroup) {\n" +
		"\treturn <WrappedCard caption={g.main.caption} />;\n" +
		"}\n",
	)

	res, err := run_rename(Rename_Options{
		project_root = root,
		target       = "src/types.tsx#CardProps.caption",
		new_name     = "label",
	}, context.allocator)
	defer rename_result_destroy(&res)
	testing.expect_value(t, err, Rename_Error.None)
	testing.expect_value(t, res.verified, true)

	got_app := _read_ws_file(t, root, "src/app.tsx")
	defer delete(got_app, context.allocator)
	testing.expectf(t, strings.contains(got_app, `<WrappedCard label={g.main.label} />`), "cyclic barrel propagation missed rename:\n%s", got_app)
}
