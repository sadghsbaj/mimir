#+vet explicit-allocators
package lint

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import lint_core "mimir_lint:core"
import config "../config"

// =============================================================================
// Test Helpers
// =============================================================================

@(private = "file")
_count_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code) -> int {
	n := 0
	for &d in bag.items {
		if d.code == code {
			n += 1
		}
	}
	return n
}

@(private = "file")
_write_file :: proc(t: ^testing.T, root: string, parts: []string, content: string, alloc: mem.Allocator) -> string {
	full_parts, _ := make([]string, len(parts) + 1, alloc)
	defer delete(full_parts, alloc)
	full_parts[0] = root
	for p, i in parts {
		full_parts[i + 1] = p
	}
	path, j_err := os.join_path(full_parts, alloc)
	testing.expect_value(t, j_err, nil)
	dir := os.dir(path)
	if len(dir) > 0 && !os.exists(dir) {
		testing.expect_value(t, os.make_directory_all(dir), nil)
	}
	testing.expect_value(t, os.write_entire_file(path, content), nil)
	return path
}

@(private = "file")
_render_workspace_diags :: proc(res: ^Workspace_Lint_Result, alloc: mem.Allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, alloc)
	w := strings.to_writer(&sb)

	for &f in res.files {
		if len(f.diags.items) == 0 {
			continue
		}
		sf, _ := source.from_string(f.source_id, f.rel_path, f.source_text, {})
		_ = diag.format_bag_compact(w, &f.diags, &sf)
	}
	for &ef in res.extra_files {
		if len(ef.diags.items) == 0 {
			continue
		}
		sf, _ := source.from_string(ef.source_id, ef.rel_path, ef.source_text, {})
		_ = diag.format_bag_compact(w, &ef.diags, &sf)
	}
	return strings.to_string(sb)
}

// =============================================================================
// 1. Dialect Detection Tests
// =============================================================================

@(test)
test_detect_dialect_matrix :: proc(t: ^testing.T) {
	testing.expect_value(t, detect_dialect("app.js"), File_Dialect.JS)
	testing.expect_value(t, detect_dialect("mod.mjs"), File_Dialect.JS)
	testing.expect_value(t, detect_dialect("lib.cjs"), File_Dialect.JS)
	testing.expect_value(t, detect_dialect("main.ts"), File_Dialect.TS)
	testing.expect_value(t, detect_dialect("main.mts"), File_Dialect.TS)
	testing.expect_value(t, detect_dialect("main.cts"), File_Dialect.TS)
	testing.expect_value(t, detect_dialect("types.d.ts"), File_Dialect.D_TS)
	testing.expect_value(t, detect_dialect("types.d.mts"), File_Dialect.D_TS)
	testing.expect_value(t, detect_dialect("types.d.cts"), File_Dialect.D_TS)
	testing.expect_value(t, detect_dialect("Button.jsx"), File_Dialect.JSX)
	testing.expect_value(t, detect_dialect("App.tsx"), File_Dialect.TSX)
	testing.expect_value(t, detect_dialect("index.html"), File_Dialect.HTML)
	testing.expect_value(t, detect_dialect("index.htm"), File_Dialect.HTML)
	testing.expect_value(t, detect_dialect("styles.css"), File_Dialect.CSS)
	testing.expect_value(t, detect_dialect("Counter.svelte"), File_Dialect.Svelte)
	testing.expect_value(t, detect_dialect("Page.astro"), File_Dialect.Astro)
	testing.expect_value(t, detect_dialect("package.json"), File_Dialect.JSON)
	testing.expect_value(t, detect_dialect("tsconfig.jsonc"), File_Dialect.JSONC)
	testing.expect_value(t, detect_dialect("mimir.toml"), File_Dialect.TOML)
	testing.expect_value(t, detect_dialect("ci.yaml"), File_Dialect.YAML)
	testing.expect_value(t, detect_dialect("ci.yml"), File_Dialect.YAML)
	testing.expect_value(t, detect_dialect("feed.xml"), File_Dialect.XML)
	testing.expect_value(t, detect_dialect("logo.svg"), File_Dialect.XML)
	testing.expect_value(t, detect_dialect("README.md"), File_Dialect.Markdown)
	testing.expect_value(t, detect_dialect("GUIDE.markdown"), File_Dialect.Markdown)
	testing.expect_value(t, detect_dialect(".svg"), File_Dialect.Unknown)
	testing.expect_value(t, detect_dialect("README.txt"), File_Dialect.Unknown)
}

// =============================================================================
// 2. Multi-Dialect Single-File Lint Tests (All 13+ Dialects, P11 Scratch Reuse)
// =============================================================================

@(test)
test_single_file_all_dialects :: proc(t: ^testing.T) {
	alloc := context.allocator
	opts := default_file_lint_options()
	// Single-file test: exclude Type_Aware and Unused so suppressions don't interact unexpectedly.
	opts.parts = {.Rules, .Typos, .Plugins}

	scratch: arena.Arena
	testing.expect_value(t, arena.init(&scratch, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}), nil)
	defer arena.destroy(&scratch)

	// JS: debugger + typo in comment
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "// calulate lenght\ndebugger;\n"
		se := lint_file_source(src, "a.js", .JS, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_DEBUGGER), 1)
		testing.expect(t, _count_code(&bag, lint_core.DIAG_X_LINT_TYPOS_NO_MISSPELLING) >= 1)
	}

	// TS: explicit any + eval
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "export function run(x: any) { return eval(x); }\n"
		se := lint_file_source(src, "a.ts", .TS, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_EXPLICIT_ANY), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_EVAL), 1)
	}

	// JSX & TSX: target="_blank" without rel
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := `export function Link() { return <a href="https://example.com" target="_blank">hi</a>; }` + "\n"
		se := lint_file_source(src, "Link.jsx", .JSX, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_TARGET_BLANK), 1)
	}
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := `export function Link(x: any) { return <a href={x} target="_blank">hi</a>; }` + "\n"
		se := lint_file_source(src, "Link.tsx", .TSX, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_EXPLICIT_ANY), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_TARGET_BLANK), 1)
	}

	// .d.ts: skips JS rules (no false no-explicit-any), still catches typos in comments
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "// recieve payload\nexport declare function foo(x: any): void;\n"
		se := lint_file_source(src, "types.d.ts", .D_TS, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_EXPLICIT_ANY), 0)
		testing.expect(t, _count_code(&bag, lint_core.DIAG_X_LINT_TYPOS_NO_MISSPELLING) >= 1)
	}

	// Svelte 5: runes ($state/$derived) do NOT trigger no-undef; embedded <script> debugger has exact host span;
	// template {@debug} + {#each} without key + <style> empty block all fire in a single parse!
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "<script lang=\"ts\">\n  let count = $state(0);\n  let doubled = $derived(count * 2);\n  debugger;\n</script>\n{@debug count}\n{#each [1, 2] as n}<p>{n}</p>{/each}\n<style>\n  .empty {}\n</style>\n"
		se := lint_file_source(src, "Counter.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_DEBUGGER), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_DEBUG_TAG), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_REQUIRE_EACH_KEY), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_CSS_NO_EMPTY_BLOCK), 1)

		// Verify exact host-file span of embedded `debugger;` (no double-shifting!).
		expected_dbg_off := u32(strings.index(src, "debugger;"))
		for &d in bag.items {
			if d.code == lint_core.DIAG_X_LINT_NO_DEBUGGER {
				testing.expect_value(t, d.span.start, expected_dbg_off)
			}
		}
	}

	// Astro: Astro global in frontmatter + define:vars in <script> do NOT trigger no-undef;
	// embedded frontmatter debugger + <style> empty block + <img without alt> all fire!
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "---\nconst url = Astro.url;\nconst title = \"Hello\";\ndebugger;\n---\n<img src=\"/a.png\" />\n<script define:vars={{ title }}>\n  console.log(title);\n</script>\n<style>\n  .unused {}\n</style>\n"
		se := lint_file_source(src, "Page.astro", .Astro, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_DEBUGGER), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_HTML_REQUIRE_IMG_ALT), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_CSS_NO_EMPTY_BLOCK), 1)

		expected_dbg_off := u32(strings.index(src, "debugger;"))
		for &d in bag.items {
			if d.code == lint_core.DIAG_X_LINT_NO_DEBUGGER {
				testing.expect_value(t, d.span.start, expected_dbg_off)
			}
		}
	}

	// HTML: duplicate id + missing img alt
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := `<div id="dup"></div><span id="dup"></span><img src="/logo.png">` + "\n"
		se := lint_file_source(src, "index.html", .HTML, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_HTML_NO_DUPLICATE_ID), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_HTML_REQUIRE_IMG_ALT), 1)
	}

	// CSS: duplicate declaration + empty block + unknown property
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := ".a { color: red; color: blue; colr: green; }\n.b {}\n"
		se := lint_file_source(src, "app.css", .CSS, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_CSS_NO_DUPLICATE_DECLARATIONS), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_CSS_NO_EMPTY_BLOCK), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_CSS_NO_UNKNOWN_PROPERTY), 1)
	}

	// JSON: duplicate key error + hardcoded secret
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "{\"a\": 1, \"a\": 2, \"api_key\": \"q9X7mK2pL8vR4wN6bT3yJ5cH1zF0dG\"}\n"
		se := lint_file_source(src, "config.json", .JSON, opts, nil, &bag, &scratch, alloc)
		testing.expect(t, se >= 1, "duplicate JSON key must report parse error")
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_HARDCODED_SECRET), 1)
	}

	// TOML: hardcoded secret + typo in comment
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "# recieve config\nclient_secret = \"xox" + "b-123456789012-abcdefghij\"\n"
		se := lint_file_source(src, "app.toml", .TOML, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_HARDCODED_SECRET), 1)
		testing.expect(t, _count_code(&bag, lint_core.DIAG_X_LINT_TYPOS_NO_MISSPELLING) >= 1)
	}

	// YAML: hardcoded secret + typo in comment
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "# seperate keys\nauth_token: q9X7mK2pL8vR4wN6bT3yJ5cH1zF0dG\n"
		se := lint_file_source(src, "ci.yaml", .YAML, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_HARDCODED_SECRET), 1)
		testing.expect(t, _count_code(&bag, lint_core.DIAG_X_LINT_TYPOS_NO_MISSPELLING) >= 1)
	}

	// XML: syntax error + typo in text
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "<root><item>seperate</item></wrong>\n"
		se := lint_file_source(src, "feed.xml", .XML, opts, nil, &bag, &scratch, alloc)
		testing.expect(t, se >= 1, "mismatched XML tag must report parse error")
		testing.expect(t, _count_code(&bag, lint_core.DIAG_X_LINT_TYPOS_NO_MISSPELLING) >= 1)
	}

	// Markdown: hardcoded secret + typo in prose
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "# Documentation\n\nPlease recieve the token: api_key = \"q9X7mK2pL8vR4wN6bT3yJ5cH1zF0dG\"\n"
		se := lint_file_source(src, "README.md", .Markdown, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_HARDCODED_SECRET), 1)
		testing.expect(t, _count_code(&bag, lint_core.DIAG_X_LINT_TYPOS_NO_MISSPELLING) >= 1)
	}
}

// =============================================================================
// 3. Cross-Domain Suppression Test (ts/no-floating-promises without false X12999!)
// =============================================================================

@(test)
test_cross_domain_type_aware_suppression_no_false_x12999 :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-lint-xdomain-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	ts_src :=
		"async function work(): Promise<void> {}\n" +
		"export function main(): void {\n" +
		"  // mimir-lint-disable-next-line ts/no-floating-promises\n" +
		"  work();\n" +
		"}\n"

	ts_abs := _write_file(t, tmp_root, {"src", "index.ts"}, ts_src, alloc)
	defer delete(ts_abs, alloc)

	file_opts := default_file_lint_options()
	file_opts.parts = {.Rules, .Type_Aware, .Typos}

	targets := [1]Workspace_Target{
		{
			abs_path = ts_abs,
			rel_path = "src/index.ts",
			dialect  = .TS,
			opts     = file_opts,
		},
	}

	res := lint_workspace(
		Workspace_Lint_Options{
			targets      = targets[:],
			project_root = tmp_root,
			base_rules   = file_opts.rules,
			parts        = file_opts.parts,
			threads      = 1,
		},
		alloc,
	)
	defer workspace_lint_result_destroy(&res)

	testing.expect_value(t, res.io_errors, 0)
	testing.expect_value(t, len(res.files), 1)
	// X15001 (ts/no-floating-promises) MUST be suppressed, AND X12999 (unused suppression) MUST NOT fire!
	testing.expect_value(t, _count_code(&res.files[0].diags, lint_core.DIAG_X_LINT_TS_NO_FLOATING_PROMISES), 0)
	testing.expect_value(t, _count_code(&res.files[0].diags, lint_core.DIAG_X_LINT_UNUSED_SUPPRESSION), 0)
	testing.expect_value(t, res.total_errors, 0)
	testing.expect_value(t, res.total_warnings, 0)

	// Sanity check: without the suppression comment, X15001 MUST fire!
	unsuppressed_src :=
		"async function work(): Promise<void> {}\n" +
		"export function main() {\n" +
		"  work();\n" +
		"}\n"
	testing.expect_value(t, os.write_entire_file(ts_abs, unsuppressed_src), nil)

	res2 := lint_workspace(
		Workspace_Lint_Options{
			targets      = targets[:],
			project_root = tmp_root,
			base_rules   = file_opts.rules,
			parts        = file_opts.parts,
			threads      = 1,
		},
		alloc,
	)
	defer workspace_lint_result_destroy(&res2)

	testing.expect_value(t, _count_code(&res2.files[0].diags, lint_core.DIAG_X_LINT_TS_NO_FLOATING_PROMISES), 1)
}

// =============================================================================
// 4. Multi-Pass Auto-Fix Tests (--fix Safe_Only vs --fix-unsafe Include_Suggestions)
// =============================================================================

@(test)
test_multipass_autofix_safe_and_unsafe :: proc(t: ^testing.T) {
	alloc := context.allocator
	opts := default_file_lint_options()
	opts.parts = {.Rules, .Typos}

	scratch: arena.Arena
	testing.expect_value(t, arena.init(&scratch, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}), nil)
	defer arena.destroy(&scratch)

	// Contains:
	// - Safe fix: `debugger;` (no-debugger)
	// - Safe fix: unused suppression comment `// mimir-lint-disable-next-line no-eval`
	// - Suggestion fix: `var` -> `let` (no-var) and `==` -> `===` (eqeqeq)
	src :=
		"// mimir-lint-disable-next-line security/no-eval\n" +
		"var x = 1;\n" +
		"if (x == 1) {\n" +
		"  debugger;\n" +
		"}\n"

	// 1. Safe_Only (--fix): removes unused suppression and `debugger;`, leaves `var` and `==`.
	safe_res := lint_and_fix_file(src, "fix.js", .JS, opts, .Safe_Only, nil, &scratch, alloc)
	defer if safe_res.changed && len(safe_res.output) > 0 {
		delete(safe_res.output, alloc)
	}
	testing.expect(t, safe_res.changed)
	testing.expect(t, !strings.contains(safe_res.output, "debugger"))
	testing.expect(t, !strings.contains(safe_res.output, "mimir-lint-disable-next-line"))
	testing.expect(t, strings.contains(safe_res.output, "var x = 1;"))
	testing.expect(t, strings.contains(safe_res.output, "x == 1"))

	// 2. Include_Suggestions (--fix-unsafe): also fixes `var` -> `let` and `==` -> `===`!
	unsafe_res := lint_and_fix_file(src, "fix.js", .JS, opts, .Include_Suggestions, nil, &scratch, alloc)
	defer if unsafe_res.changed && len(unsafe_res.output) > 0 {
		delete(unsafe_res.output, alloc)
	}
	testing.expect(t, unsafe_res.changed)
	testing.expect(t, !strings.contains(unsafe_res.output, "debugger"))
	testing.expect(t, !strings.contains(unsafe_res.output, "mimir-lint-disable-next-line"))
	testing.expect(t, !strings.contains(unsafe_res.output, "var x"))
	testing.expect(t, strings.contains(unsafe_res.output, "==="))

	// 3. Svelte embedded fix: verifies exact host-file byte edit for `debugger;` and `{@debug}`!
	svelte_src := "<script lang=\"ts\">\n  let count = $state(0);\n  debugger;\n</script>\n{@debug count}\n<p>{count}</p>\n"
	sv_res := lint_and_fix_file(svelte_src, "App.svelte", .Svelte, opts, .Safe_Only, nil, &scratch, alloc)
	defer if sv_res.changed && len(sv_res.output) > 0 {
		delete(sv_res.output, alloc)
	}
	testing.expect(t, sv_res.changed)
	testing.expect(t, !strings.contains(sv_res.output, "debugger"))
	testing.expect(t, !strings.contains(sv_res.output, "{@debug"))
	testing.expect(t, strings.contains(sv_res.output, "<p>{count}</p>"))
}

// =============================================================================
// 5. 1-Thread vs 4-Thread Workspace Byte-for-Byte Determinism Test
// =============================================================================

@(test)
test_workspace_1t_vs_4t_determinism :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-lint-det-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	File_Spec :: struct {
		rel:     string,
		dialect: File_Dialect,
		content: string,
	}

	specs := [?]File_Spec{
		{"src/a.ts", .TS, "export function a(x: any) { debugger; return eval(x); }\n"},
		{"src/b.ts", .TS, "async function p(): Promise<void> {}\nexport function b() { p(); }\n"},
		{"src/c.js", .JS, "// recieve data\nvar n = 1;\nif (n == 1) { debugger; }\n"},
		{"src/d.css", .CSS, ".box { color: red; color: blue; }\n.empty {}\n"},
		{"src/e.html", .HTML, `<img src="/a.png"><div id="x"></div><div id="x"></div>` + "\n"},
		{"src/f.svelte", .Svelte, "<script lang=\"ts\">\n  let x = $state(0);\n  debugger;\n</script>\n{@debug x}\n"},
		{"src/g.astro", .Astro, "---\nconst u = Astro.url;\ndebugger;\n---\n<img src=\"/hero.jpg\" />\n"},
		{"src/h.json", .JSON, "{\"api_key\": \"q9X7mK2pL8vR4wN6bT3yJ5cH1zF0dG\"}\n"},
	}

	opts := default_file_lint_options()
	opts.parts = {.Rules, .Type_Aware, .Typos}

	targets, _ := make([]Workspace_Target, len(specs), alloc)
	defer {
		for tgt in targets {
			delete(tgt.abs_path, alloc)
		}
		delete(targets, alloc)
	}

	for sp_item, i in specs {
		parts := strings.split(sp_item.rel, "/", alloc)
		abs := _write_file(t, tmp_root, parts, sp_item.content, alloc)
		delete(parts, alloc)
		targets[i] = Workspace_Target{
			abs_path = abs,
			rel_path = sp_item.rel,
			dialect  = sp_item.dialect,
			opts     = opts,
		}
	}

	res_1t := lint_workspace(
		Workspace_Lint_Options{
			targets      = targets,
			project_root = tmp_root,
			base_rules   = opts.rules,
			parts        = opts.parts,
			threads      = 1,
		},
		alloc,
	)
	defer workspace_lint_result_destroy(&res_1t)

	res_4t := lint_workspace(
		Workspace_Lint_Options{
			targets      = targets,
			project_root = tmp_root,
			base_rules   = opts.rules,
			parts        = opts.parts,
			threads      = 4,
		},
		alloc,
	)
	defer workspace_lint_result_destroy(&res_4t)

	out_1t := _render_workspace_diags(&res_1t, alloc)
	defer delete(out_1t, alloc)
	out_4t := _render_workspace_diags(&res_4t, alloc)
	defer delete(out_4t, alloc)

	testing.expect(t, len(out_1t) > 0, "expected diagnostics across multi-dialect workspace")
	testing.expect_value(t, res_4t.total_errors, res_1t.total_errors)
	testing.expect_value(t, res_4t.total_warnings, res_1t.total_warnings)
	testing.expect_value(t, out_4t, out_1t)
}

// =============================================================================
// 6. Red-Team: CRLF Auto-Fix + Cross-Domain Suppressions, Empty/Bad-UTF8 & Filtered Unused
// =============================================================================

@(test)
test_redteam_crlf_autofix_empty_invalid_utf8_and_filtered_unused :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-lint-rt-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. CRLF file with cross-domain `ts/no-floating-promises` suppression + safe & unsafe fixes:
	//    `--fix-unsafe` MUST NOT delete the cross-domain suppression comment, MUST preserve CRLF!
	crlf_src :=
		"async function task(): Promise<void> {}\r\n" +
		"export function run() {\r\n" +
		"  // mimir-lint-disable-next-line ts/no-floating-promises\r\n" +
		"  task();\r\n" +
		"  var n = 1;\r\n" +
		"  if (n == 1) {\r\n" +
		"    debugger;\r\n" +
		"  }\r\n" +
		"}\r\n"
	crlf_abs := _write_file(t, tmp_root, {"src", "crlf.ts"}, crlf_src, alloc)
	defer delete(crlf_abs, alloc)

	// 2. Empty 0-byte TS file + invalid UTF-8 file (must report IO error & remain untouched on disk!).
	empty_abs := _write_file(t, tmp_root, {"src", "empty.ts"}, "", alloc)
	defer delete(empty_abs, alloc)

	bad_bytes := "const x = \"\xff\xfe\x00\";\n"
	bad_abs := _write_file(t, tmp_root, {"src", "bad_utf8.ts"}, bad_bytes, alloc)
	defer delete(bad_abs, alloc)

	// 3. Unrelated dead file + unused package.json dep outside `targets` when `filter_unused_to_targets = true`.
	pkg_abs := _write_file(t, tmp_root, {"package.json"}, `{"name":"rt","main":"src/crlf.ts","dependencies":{"unused-dep":"^1.0.0"}}` + "\n", alloc)
	defer delete(pkg_abs, alloc)
	orphan_abs := _write_file(t, tmp_root, {"src", "orphan.ts"}, "export const dead = 1;\n", alloc)
	defer delete(orphan_abs, alloc)

	opts := default_file_lint_options()
	opts.parts = lint_core.LINT_PARTS_ALL

	targets := [3]Workspace_Target{
		{abs_path = crlf_abs, rel_path = "src/crlf.ts", dialect = .TS, opts = opts},
		{abs_path = empty_abs, rel_path = "src/empty.ts", dialect = .TS, opts = opts},
		{abs_path = bad_abs, rel_path = "src/bad_utf8.ts", dialect = .TS, opts = opts},
	}

	res := lint_workspace(
		Workspace_Lint_Options{
			targets                  = targets[:],
			project_root             = tmp_root,
			base_rules               = opts.rules,
			parts                    = opts.parts,
			fix_mode                 = .Include_Suggestions,
			threads                  = 2,
			write_fixes              = true,
			filter_unused_to_targets = true,
		},
		alloc,
	)
	defer workspace_lint_result_destroy(&res)

	// `bad_utf8.ts` failed read safely and was NEVER overwritten on disk.
	testing.expect_value(t, res.io_errors, 1)
	testing.expect(t, res.files[2].has_io_error)
	raw_bad, b_err := os.read_entire_file(bad_abs, alloc)
	testing.expect_value(t, b_err, nil)
	defer delete(raw_bad, alloc)
	testing.expect_value(t, string(raw_bad), bad_bytes)

	// `crlf.ts` fixed `debugger;`, `var`, `==`, preserved CRLF & cross-domain suppression, zero false X12999/X15001!
	testing.expect(t, res.files[0].fixed)
	testing.expect(t, strings.contains(res.files[0].source_text, "mimir-lint-disable-next-line ts/no-floating-promises"))
	testing.expect(t, strings.contains(res.files[0].source_text, "\r\n"))
	testing.expect(t, !strings.contains(res.files[0].source_text, "debugger"))
	testing.expect(t, !strings.contains(res.files[0].source_text, "var n"))
	testing.expect(t, strings.contains(res.files[0].source_text, "==="))
	testing.expect_value(t, _count_code(&res.files[0].diags, lint_core.DIAG_X_LINT_TS_NO_FLOATING_PROMISES), 0)
	testing.expect_value(t, _count_code(&res.files[0].diags, lint_core.DIAG_X_LINT_UNUSED_SUPPRESSION), 0)

	// `filter_unused_to_targets = true` must NOT leak `package.json` or `src/orphan.ts` into `extra_files`!
	testing.expect_value(t, len(res.extra_files), 0)
}

@(test)
test_resolve_file_options_plugin_rule_overrides :: proc(t: ^testing.T) {
	alloc := context.allocator
	toml_src := `[workspace]
include = ["src/**"]
ignore = []
respect_gitignore = true
threads = 1

[lint]
type_aware = false
typos = false
unused = false
entry_points = []
ignore_words = []
plugins = []
warnings_as_errors = false

[lint.rules]
"plugin/no-todo" = "error"

[[overrides]]
files = ["src/legacy/**"]
[overrides.lint.rules]
"plugin/no-todo" = "off"
`
	cfg, status := config.parse_and_validate_bytes("mimir.toml", transmute([]u8)toml_src, alloc)
	defer config.config_destroy(&cfg)
	testing.expect_value(t, status, config.Load_Status.Ok)

	base := base_rule_config_from_config(&cfg)
	app_opts := resolve_file_options(&cfg, &base, "src/app.ts", lint_core.LINT_PARTS_ALL)
	testing.expect_value(t, int(app_opts.plugin_rules.count), 1)
	testing.expect_value(t, app_opts.plugin_rules.items[0].pattern, "plugin/no-todo")
	testing.expect_value(t, app_opts.plugin_rules.items[0].severity, lint_core.Rule_Severity.Error)

	legacy_opts := resolve_file_options(&cfg, &base, "src/legacy/old.ts", lint_core.LINT_PARTS_ALL)
	testing.expect_value(t, int(legacy_opts.plugin_rules.count), 2)
	testing.expect_value(t, legacy_opts.plugin_rules.items[1].pattern, "plugin/no-todo")
	testing.expect_value(t, legacy_opts.plugin_rules.items[1].severity, lint_core.Rule_Severity.Off)
}

// =============================================================================
// 7. E2E Type-Aware Auto-Fix (`--fix` & `--fix-unsafe`) + Suppression Guard + Solution Tsconfig
// =============================================================================

@(test)
test_workspace_type_aware_autofix_safe_unsafe_and_suppressed :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-lint-ta-fix-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// Solution-style create-vite tsconfig.json with references.
	ts_root := _write_file(t, tmp_root, {"tsconfig.json"}, `{
		"files": [],
		"references": [
			{ "path": "./tsconfig.app.json" }
		]
	}`, alloc)
	defer delete(ts_root, alloc)
	ts_app := _write_file(t, tmp_root, {"tsconfig.app.json"}, `{
		// strict app options
		"compilerOptions": {
			"strict": true,
		}
	}`, alloc)
	defer delete(ts_app, alloc)

	initial_src :=
		"async function fetchVal(): Promise<number> { return 1; }\n" +
		"export async function demo(s: string): Promise<number> {\n" +
		"  const a = s!;\n" +
		"  // mimir-lint-disable-next-line ts/no-unnecessary-type-assertion\n" +
		"  const keptAssert = s as string;\n" +
		"  // mimir-lint-disable-next-line ts/no-floating-promises\n" +
		"  fetchVal();\n" +
		"  fetchVal();\n" +
		"  const lit = await 42;\n" +
		"  try {\n" +
		"    if (lit > 100) {\n" +
		"      return fetchVal();\n" +
		"    }\n" +
		"  } catch {\n" +
		"    return 0;\n" +
		"  }\n" +
		"  void a;\n" +
		"  void keptAssert;\n" +
		"  return await fetchVal();\n" +
		"}\n"

	ts_abs := _write_file(t, tmp_root, {"src", "demo.ts"}, initial_src, alloc)
	defer delete(ts_abs, alloc)

	file_opts := default_file_lint_options()
	file_opts.parts = {.Rules, .Type_Aware}

	targets := [1]Workspace_Target{
		{
			abs_path = ts_abs,
			rel_path = "src/demo.ts",
			dialect  = .TS,
			opts     = file_opts,
		},
	}

	// 1. `--fix` (.Safe_Only): applies `ts/no-unnecessary-type-assertion` (`s!` -> `s`) AND
	//    redundant `ts/return-await` (`return await fetchVal();` -> `return fetchVal();`),
	//    leaves suggestion fixes (`ts/no-floating-promises`, `ts/await-thenable`, try `return fetchVal()`)
	//    and suppressed `keptAssert = s as string` untouched!
	res_safe := lint_workspace(
		Workspace_Lint_Options{
			targets      = targets[:],
			project_root = tmp_root,
			base_rules   = file_opts.rules,
			parts        = file_opts.parts,
			fix_mode     = .Safe_Only,
			write_fixes  = true,
			threads      = 1,
		},
		alloc,
	)
	defer workspace_lint_result_destroy(&res_safe)

	testing.expect_value(t, res_safe.io_errors, 0)
	testing.expect_value(t, res_safe.files_fixed, 1)
	testing.expect(t, res_safe.edits_applied >= 2, "expected at least 2 safe ts/* edits applied")

	disk_after_safe, r1_err := os.read_entire_file(ts_abs, alloc)
	testing.expect_value(t, r1_err, nil)
	defer delete(disk_after_safe, alloc)
	safe_text := string(disk_after_safe)

	testing.expect(t, strings.contains(safe_text, "const a = s;"), "expected s! fixed to s")
	testing.expect(t, strings.contains(safe_text, "const keptAssert = s as string;"), "suppressed assertion must NOT be auto-fixed")
	testing.expect(t, strings.contains(safe_text, "const lit = await 42;"), "suggestion ts/await-thenable must NOT apply under --fix")
	testing.expect(t, !strings.contains(safe_text, "return await fetchVal();"), "redundant return await outside try must be fixed under --fix")
	testing.expect_value(t, _count_code(&res_safe.files[0].diags, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 0)
	testing.expect_value(t, _count_code(&res_safe.files[0].diags, lint_core.DIAG_X_LINT_UNUSED_SUPPRESSION), 0)
	// Suggestion-only ts/* diagnostics must still be reported after --fix!
	testing.expect_value(t, _count_code(&res_safe.files[0].diags, lint_core.DIAG_X_LINT_TS_NO_FLOATING_PROMISES), 1)
	testing.expect_value(t, _count_code(&res_safe.files[0].diags, lint_core.DIAG_X_LINT_TS_AWAIT_THENABLE), 1)
	testing.expect_value(t, _count_code(&res_safe.files[0].diags, lint_core.DIAG_X_LINT_TS_RETURN_AWAIT), 1)

	// 2. `--fix-unsafe` (.Include_Suggestions): resets file and applies ALL safe + suggestion ts/* fixes
	//    while STILL respecting both inline suppressions with zero false X12999!
	testing.expect_value(t, os.write_entire_file(ts_abs, initial_src), nil)

	res_unsafe := lint_workspace(
		Workspace_Lint_Options{
			targets      = targets[:],
			project_root = tmp_root,
			base_rules   = file_opts.rules,
			parts        = file_opts.parts,
			fix_mode     = .Include_Suggestions,
			write_fixes  = true,
			threads      = 1,
		},
		alloc,
	)
	defer workspace_lint_result_destroy(&res_unsafe)

	testing.expect_value(t, res_unsafe.io_errors, 0)
	testing.expect_value(t, res_unsafe.files_fixed, 1)
	testing.expect(t, res_unsafe.edits_applied >= 5, "expected all 5 unsuppressed ts/* edits applied")

	disk_after_unsafe, r2_err := os.read_entire_file(ts_abs, alloc)
	testing.expect_value(t, r2_err, nil)
	defer delete(disk_after_unsafe, alloc)
	unsafe_text := string(disk_after_unsafe)

	testing.expect(t, strings.contains(unsafe_text, "const a = s;"), "ts/no-unnecessary-type-assertion must be fixed")
	testing.expect(t, strings.contains(unsafe_text, "const keptAssert = s as string;"), "suppressed assertion must stay untouched")
	testing.expect(t, strings.contains(unsafe_text, "  // mimir-lint-disable-next-line ts/no-floating-promises\n  fetchVal();\n"), "suppressed floating promise must stay untouched")
	testing.expect(t, strings.contains(unsafe_text, "  await fetchVal();\n"), "unsuppressed floating promise must be fixed to await fetchVal()")
	testing.expect(t, strings.contains(unsafe_text, "const lit = 42;"), "ts/await-thenable must be fixed")
	testing.expect(t, strings.contains(unsafe_text, "      return await fetchVal();\n"), "ts/return-await inside try must add await")
	testing.expect(t, strings.contains(unsafe_text, "  void keptAssert;\n  return fetchVal();\n"), "ts/return-await outside try must remove await")

	// Zero remaining ts/* or X12999 diagnostics after --fix-unsafe!
	testing.expect_value(t, _count_code(&res_unsafe.files[0].diags, lint_core.DIAG_X_LINT_TS_NO_FLOATING_PROMISES), 0)
	testing.expect_value(t, _count_code(&res_unsafe.files[0].diags, lint_core.DIAG_X_LINT_TS_AWAIT_THENABLE), 0)
	testing.expect_value(t, _count_code(&res_unsafe.files[0].diags, lint_core.DIAG_X_LINT_TS_RETURN_AWAIT), 0)
	testing.expect_value(t, _count_code(&res_unsafe.files[0].diags, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 0)
	testing.expect_value(t, _count_code(&res_unsafe.files[0].diags, lint_core.DIAG_X_LINT_UNUSED_SUPPRESSION), 0)
	testing.expect_value(t, res_unsafe.total_errors, 0)
	testing.expect_value(t, res_unsafe.total_warnings, 0)
}

@(test)
test_workspace_constant_condition_dedup :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-lint-cond-dedup-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	src :=
		"export function check(obj: { a: number }) {\n" +
		"  if (true) { void obj; }\n" +
		"  if (false) { void obj; }\n" +
		"  if (obj) { void obj; }\n" +
		"}\n"
	ts_abs := _write_file(t, tmp_root, {"src", "cond.ts"}, src, alloc)
	defer delete(ts_abs, alloc)

	// 1. Default config (both `no-constant-condition` and `ts/no-unnecessary-condition` enabled):
	//    `if (true)` & `if (false)` -> X10003 ONLY (2), `if (obj)` -> X15004 ONLY (1).
	opts_both := default_file_lint_options()
	opts_both.parts = {.Rules, .Type_Aware}
	targets_both := [1]Workspace_Target{{abs_path = ts_abs, rel_path = "src/cond.ts", dialect = .TS, opts = opts_both}}

	res_both := lint_workspace(
		Workspace_Lint_Options{
			targets      = targets_both[:],
			project_root = tmp_root,
			base_rules   = opts_both.rules,
			parts        = opts_both.parts,
			threads      = 1,
		},
		alloc,
	)
	defer workspace_lint_result_destroy(&res_both)

	testing.expect_value(t, _count_code(&res_both.files[0].diags, lint_core.DIAG_X_LINT_NO_CONSTANT_CONDITION), 2)
	testing.expect_value(t, _count_code(&res_both.files[0].diags, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 1)

	// 2. With `no-constant-condition` disabled: X15004 fires on all 3 conditions!
	opts_off := opts_both
	opts_off.rules.severities[.No_Constant_Condition] = .Off
	targets_off := [1]Workspace_Target{{abs_path = ts_abs, rel_path = "src/cond.ts", dialect = .TS, opts = opts_off}}

	res_off := lint_workspace(
		Workspace_Lint_Options{
			targets      = targets_off[:],
			project_root = tmp_root,
			base_rules   = opts_off.rules,
			parts        = opts_off.parts,
			threads      = 1,
		},
		alloc,
	)
	defer workspace_lint_result_destroy(&res_off)

	testing.expect_value(t, _count_code(&res_off.files[0].diags, lint_core.DIAG_X_LINT_NO_CONSTANT_CONDITION), 0)
	testing.expect_value(t, _count_code(&res_off.files[0].diags, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 3)
}

@(test)
test_svelte5_full_pipeline_rules_and_fp_guards :: proc(t: ^testing.T) {
	alloc := context.allocator
	scratch: arena.Arena
	testing.expect_value(t, arena.init(&scratch, {mode = .Growing_VM}), nil)
	defer arena.destroy(&scratch)

	opts := default_file_lint_options()
	opts.parts = {.Rules}

	// 1. FP GUARD: `document.getElementById("app")` in `src/main.ts` MUST NOT trigger svelte/no-document-query!
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		main_src := "import { mount } from \"svelte\";\nimport App from \"./App.svelte\";\nmount(App, { target: document.getElementById(\"app\") as HTMLElement });\n"
		se := lint_file_source(main_src, "src/main.ts", .TS, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_DOCUMENT_QUERY), 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_LEGACY_CONTEXT), 0)
	}

	// 2. `.svelte.ts` module: svelte/no-legacy-context fires on getContext/setContext/hasContext, NOT on createContext;
	//    and svelte/no-document-query does NOT fire in standalone `.svelte.ts`!
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		mod_src := "import { getContext, setContext, hasContext, createContext } from \"svelte\";\nexport const ctx = createContext<number>();\nexport const root = document.getElementById(\"root\");\nvoid getContext; void setContext; void hasContext;\n"
		se := lint_file_source(mod_src, "src/ctx.svelte.ts", .TS, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_LEGACY_CONTEXT), 3)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_DOCUMENT_QUERY), 0)
	}

	// 3. Full `.svelte` component exercising ALL 14 new Svelte 5 rules with ZERO duplicate diagnostics
	//    between lint_web and lint_js!
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		sv_src :=
			"<script lang=\"ts\" context=\"module\">\n" +
			"  export const TAG = \"v1\";\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  import { getContext } from \"svelte\";\n" +
			"  const ctx = getContext(\"k\");\n" +
			"  const el = document.querySelector(\".box\");\n" +
			"  const hasSlot = Boolean($$slots.default);\n" +
			"  let n = $state(1);\n" +
			"  void ctx; void el; void hasSlot;\n" +
			"</script>\n" +
			"<svelte:options runes={false} />\n" +
			"<div class:on={n > 0} use:act on:click={() => document.getElementById(\"x\")}>\n" +
			"  <Card let:row><span slot=\"hdr\">{row}</span></Card>\n" +
			"  <slot />\n" +
			"  <svelte:component this={Comp} />\n" +
			"  <svelte:self />\n" +
			"  {#if n > 0}\n" +
			"    {@const a = 1}\n" +
			"    {const b = $derived(n * 2)}\n" +
			"    {let c = 1}\n" +
			"    <p>{a}{b}{c}</p>\n" +
			"  {/if}\n" +
			"</div>\n"

		se := lint_file_source(sv_src, "src/Legacy.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_CLASS_DIRECTIVE), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_USE_ACTION), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_LEGACY_CONTEXT), 1)
		// 1 in <script> + 1 in template onclick = 2 (zero duplication!).
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_DOCUMENT_QUERY), 2)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_CONST_TAG), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_REACTIVE_TEMPLATE_CONST), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_REQUIRE_RUNE_IN_TEMPLATE_LET), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_EVENT_DIRECTIVE), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_LET_DIRECTIVE), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_SCRIPT_CONTEXT_MODULE), 1)
		// $$slots in <script> (1) + slot="hdr" (1) + <slot /> (1) = 3 (zero duplication!).
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_LEGACY_SLOTS), 3)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_SVELTE_COMPONENT), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_SVELTE_SELF), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_LEGACY_OPTIONS), 1)
	}

	// 4. End-to-end .Safe auto-fix for `<script lang="ts" context="module">` -> `<script lang="ts" module>`.
	{
		src := "<script lang=\"ts\" context=\"module\">\n  export const X = 1;\n</script>\n<p>ok</p>\n"
		fix_res := lint_and_fix_file(src, "src/Mod.svelte", .Svelte, opts, .Safe_Only, nil, &scratch, alloc)
		defer if fix_res.changed { delete(fix_res.output, alloc) }
		testing.expect(t, fix_res.changed)
		testing.expect_value(t, fix_res.output, "<script lang=\"ts\" module>\n  export const X = 1;\n</script>\n<p>ok</p>\n")
	}

	// 5. Modern Svelte 5.56+ component produces ZERO Svelte lint diagnostics.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		modern_src :=
			"<script lang=\"ts\" module>\n" +
			"  export const X = 1;\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  import { createContext } from \"svelte\";\n" +
			"  const [getVal, setVal] = createContext<number>();\n" +
			"  let count = $state(0);\n" +
			"  void getVal; void setVal;\n" +
			"</script>\n" +
			"<svelte:options runes={true} />\n" +
			"<div class={{ active: count > 0 }} onclick={() => { count += 1; }}>\n" +
			"  {#if count >= 0}\n" +
			"    {const base = 1}\n" +
			"    {let doubled = $derived(count * 2)}\n" +
			"    <p>{base}{doubled}</p>\n" +
			"  {/if}\n" +
			"</div>\n"
		se := lint_file_source(modern_src, "src/Modern.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, len(bag.items), 0)
	}
}

// =============================================================================
// 11. Svelte `<script module>` + `<script>` Shared Semantic Analysis Tests
// =============================================================================

@(test)
test_svelte_module_to_instance_scope_sharing :: proc(t: ^testing.T) {
	alloc := context.allocator
	opts := default_file_lint_options()
	opts.parts = {.Rules}

	scratch: arena.Arena
	testing.expect_value(t, arena.init(&scratch, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}), nil)
	defer arena.destroy(&scratch)

	// 1. Exact user repro: `<script>` referencing `export const SHOWCASE_META` from `<script module>`.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src :=
			"<script module lang=\"ts\">\n" +
			"  export const SHOWCASE_META = { version: 5 };\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  import { setShowcaseContext } from \"./ctx\";\n" +
			"  setShowcaseContext(SHOWCASE_META);\n" +
			"</script>\n"
		se := lint_file_source(src, "Showcase.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 0)
		testing.expect_value(t, len(bag.items), 0)
	}

	// 2. All module declaration kinds visible in `<script>`:
	//    export/non-export const/let/var, function, class, imports (default/named/aliased/namespace),
	//    enum, instantiated namespace, object/array destructuring, and `declare global`.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src :=
			"<script module lang=\"ts\">\n" +
			"  import DefImp, { namedImp, origImp as aliasedImp } from \"./mod-a\";\n" +
			"  import * as NsImp from \"./mod-b\";\n" +
			"  export const EXP_C = 1;\n" +
			"  export let expL = 2;\n" +
			"  export var expV = 3;\n" +
			"  const privC = 4;\n" +
			"  let privL = 5;\n" +
			"  var privV = 6;\n" +
			"  export function expFn(): number { return 1; }\n" +
			"  function privFn(): number { return 2; }\n" +
			"  export class ExpCls {}\n" +
			"  class PrivCls {}\n" +
			"  export enum Status { Active = 1 }\n" +
			"  export namespace Helpers { export const tag = \"ok\"; }\n" +
			"  const { objA, objB: objAlias, ...objRest } = { objA: 1, objB: 2, objC: 3 };\n" +
			"  const [arrFirst, , arrThird, ...arrRest] = [1, 2, 3, 4];\n" +
			"  declare global {\n" +
			"    var __MOD_GLOBAL_VAR__: string;\n" +
			"    function __modGlobalFn__(): void;\n" +
			"    class __ModGlobalCls__ {}\n" +
			"    enum __ModGlobalEnum__ { A }\n" +
			"    namespace __ModGlobalNs__ { const k: number; }\n" +
			"  }\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  void DefImp; void namedImp; void aliasedImp; void NsImp;\n" +
			"  void EXP_C; void expL; void expV;\n" +
			"  void privC; privL += 1; void privV;\n" +
			"  void expFn(); void privFn();\n" +
			"  void new ExpCls(); void new PrivCls();\n" +
			"  void Status.Active; void Helpers.tag;\n" +
			"  void objA; void objAlias; void objRest;\n" +
			"  void arrFirst; void arrThird; void arrRest;\n" +
			"  void __MOD_GLOBAL_VAR__; __modGlobalFn__(); void new __ModGlobalCls__();\n" +
			"  void __ModGlobalEnum__.A; void __ModGlobalNs__.k;\n" +
			"</script>\n"
		se := lint_file_source(src, "AllDecls.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 0)
	}

	// 3. Legacy `<script context="module">`, reversed tag order (`<script>` before `<script module>`),
	//    mixed JS `<script module>` + TS `<script lang="ts">`, and `<script lang="ts" generics="T">`.
	{
		// Legacy `context="module"`
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src :=
			"<script lang=\"ts\" context=\"module\">\n" +
			"  export const LEGACY_META = 1;\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  void LEGACY_META;\n" +
			"</script>\n"
		se := lint_file_source(src, "LegacyCtx.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_SCRIPT_CONTEXT_MODULE), 1)
	}
	{
		// Reversed tag order: `<script>` appears BEFORE `<script module>`.
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src :=
			"<script lang=\"ts\">\n" +
			"  void DECLARED_BELOW;\n" +
			"</script>\n" +
			"<script module lang=\"ts\">\n" +
			"  export const DECLARED_BELOW = 42;\n" +
			"</script>\n"
		se := lint_file_source(src, "Reversed.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 0)
	}
	{
		// Mixed JS `<script module>` + TS `<script lang="ts">`:
		// TS declarations/types in `<script>` must resolve cleanly without corrupting JS module descriptor.
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src :=
			"<script module>\n" +
			"  export const SHARED_NUM = 7;\n" +
			"  export function jsHelper(x) { return x + 1; }\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  import type { ExternalType } from \"./types\";\n" +
			"  interface LocalShape { count: number; ext?: ExternalType }\n" +
			"  enum LocalEnum { One = 1 }\n" +
			"  const item: LocalShape = { count: jsHelper(SHARED_NUM) + LocalEnum.One };\n" +
			"  void item;\n" +
			"</script>\n"
		se := lint_file_source(src, "MixedJsTs.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 0)
		// JS `<script module>` function `jsHelper` must NOT be hit by TS-only `explicit-function-return-type`.
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_EXPLICIT_FUNCTION_RETURN_TYPE), 0)
	}
	{
		// `<script lang="ts" generics="T">` referencing module type and value bindings.
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src :=
			"<script module lang=\"ts\">\n" +
			"  export interface Box<V> { value: V }\n" +
			"  export const DEFAULT_LABEL = \"box\";\n" +
			"</script>\n" +
			"<script lang=\"ts\" generics=\"T extends Box<number>\">\n" +
			"  const { item }: { item: T } = $props();\n" +
			"  const label = DEFAULT_LABEL;\n" +
			"  void item; void label;\n" +
			"</script>\n"
		se := lint_file_source(src, "Generic.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 0)
	}
}

@(test)
test_svelte_module_instance_negative_and_precision :: proc(t: ^testing.T) {
	alloc := context.allocator
	opts := default_file_lint_options()
	opts.parts = {.Rules}

	scratch: arena.Arena
	testing.expect_value(t, arena.init(&scratch, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}), nil)
	defer arena.destroy(&scratch)

	// 1. `<script module>` referencing `<script>`-only bindings (const, let, function, top-level var,
	//    and block-nested hoisted var!) MUST emit `no-undef` for all 5 (no reverse leakage!).
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src :=
			"<script module lang=\"ts\">\n" +
			"  export const BAD = [instConst, instLet, instFn, instTopVar, instBlockVar];\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  const instConst = 1;\n" +
			"  let instLet = 2;\n" +
			"  function instFn(): number { return 3; }\n" +
			"  var instTopVar = 4;\n" +
			"  if (instConst > 0) {\n" +
			"    var instBlockVar = 5;\n" +
			"  }\n" +
			"  instLet += 1;\n" +
			"  void instFn; void instTopVar; void instBlockVar;\n" +
			"</script>\n"
		se := lint_file_source(src, "NoReverseLeak.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 5)
	}

	// 2. Non-local module exports MUST emit `no-undef` when referenced in `<script>`:
	//    - `export { orig as renamed }` -> `renamed` is NOT a local binding (`orig` is)
	//    - `export { reexp } from "./other"` -> `reexp` is NOT a local binding
	//    - `export * as reexpNs from "./other"` -> `reexpNs` is NOT a local binding
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src :=
			"<script module lang=\"ts\">\n" +
			"  const orig = 1;\n" +
			"  export { orig as renamed };\n" +
			"  export { reexp } from \"./other\";\n" +
			"  export * as reexpNs from \"./other\";\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  void orig;\n" +
			"  void renamed;\n" +
			"  void reexp;\n" +
			"  void reexpNs;\n" +
			"</script>\n"
		se := lint_file_source(src, "Reexports.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 3)
	}

	// 3. `import type { MyType }` in `<script module>`:
	//    - Type annotation `const x: MyType` in `<script>` -> 0 diagnostics
	//    - Runtime value usage `void MyType` in `<script>` -> MUST emit `no-undef`!
	{
		bag_ok: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag_ok, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag_ok)
		src_ok :=
			"<script module lang=\"ts\">\n" +
			"  import type { MyType } from \"./types\";\n" +
			"  export const READY = true;\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  const x: MyType | null = null;\n" +
			"  void x; void READY;\n" +
			"</script>\n"
		se_ok := lint_file_source(src_ok, "TypeOnlyOk.svelte", .Svelte, opts, nil, &bag_ok, &scratch, alloc)
		testing.expect_value(t, se_ok, 0)
		testing.expect_value(t, _count_code(&bag_ok, lint_core.DIAG_X_LINT_NO_UNDEF), 0)

		bag_bad: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag_bad, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag_bad)
		src_bad :=
			"<script module lang=\"ts\">\n" +
			"  import type { MyType } from \"./types\";\n" +
			"  export const READY = true;\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  void MyType;\n" +
			"  void READY;\n" +
			"</script>\n"
		se_bad := lint_file_source(src_bad, "TypeOnlyBad.svelte", .Svelte, opts, nil, &bag_bad, &scratch, alloc)
		testing.expect_value(t, se_bad, 0)
		testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_NO_UNDEF), 1)
	}
}

@(test)
test_svelte_module_instance_cross_rules :: proc(t: ^testing.T) {
	alloc := context.allocator
	opts := default_file_lint_options()
	opts.parts = {.Rules}

	scratch: arena.Arena
	testing.expect_value(t, arena.init(&scratch, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}), nil)
	defer arena.destroy(&scratch)

	// 1. `prefer-const` (X12011):
	//    - `<script module>` `let` mutated in `<script>` -> 0 diagnostics!
	//    - `<script module>` `let` NOT mutated -> exactly 1 diagnostic (not 2!).
	//    - Shadowed `let` in `<script>` mutated does NOT suppress `prefer-const` on module `let`!
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src :=
			"<script module lang=\"ts\">\n" +
			"  let mutatedInInstance = 0;\n" +
			"  let neverMutated = 1;\n" +
			"  let shadowed = 10;\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  mutatedInInstance += 1;\n" +
			"  void neverMutated;\n" +
			"  let shadowed = 20;\n" +
			"  shadowed += 1;\n" +
			"  void mutatedInInstance; void shadowed;\n" +
			"</script>\n"
		se := lint_file_source(src, "PreferConst.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 0)
		// Exactly 2: `neverMutated` and module `shadowed` (NOT `mutatedInInstance`, NOT instance `shadowed`, NO duplicates).
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_PREFER_CONST), 2)
		mod_end := u32(strings.index(src, "</script>"))
		for &d in bag.items {
			if d.code == lint_core.DIAG_X_LINT_PREFER_CONST {
				testing.expect(t, d.span.start < mod_end, "both prefer-const diagnostics must point into <script module>")
			}
		}
	}

	// 2. `no-unused-vars` (X12001):
	//    - Unused locals inside functions AND genuinely unused top-level bindings in BOTH scripts reported once (4 total).
	//    - Template-used top-level bindings in BOTH scripts produce 0 false positives.
	//    - TS overload signatures and object rest siblings inside functions in BOTH scripts produce 0 false positives.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src :=
			"<script module lang=\"ts\">\n" +
			"  const topModuleUnused = 1;\n" +
			"  const topModuleUsed = \"mod\";\n" +
			"  export function modFn(v: string): string;\n" +
			"  export function modFn(v: number): number;\n" +
			"  export function modFn(v: string | number): string | number {\n" +
			"    const unusedInModFn = 1;\n" +
			"    const { dropMe, ...keptMod } = { dropMe: 1, ok: 2 };\n" +
			"    void keptMod;\n" +
			"    return v;\n" +
			"  }\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  const topInstUnused = 2;\n" +
			"  const topInstUsed = \"inst\";\n" +
			"  function instFn(x: string): string;\n" +
			"  function instFn(x: number): number;\n" +
			"  function instFn(x: string | number): string | number {\n" +
			"    const unusedInInstFn = 2;\n" +
			"    const { skipMe, ...keptInst } = { skipMe: 1, ok: 2 };\n" +
			"    void keptInst;\n" +
			"    return modFn(x as string);\n" +
			"  }\n" +
			"  void instFn;\n" +
			"</script>\n" +
			"<div>{topModuleUsed} {topInstUsed}</div>\n"
		se := lint_file_source(src, "UnusedVars.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 4)
		found_mod := false
		found_inst := false
		found_top_mod := false
		found_top_inst := false
		for &d in bag.items {
			if d.code == lint_core.DIAG_X_LINT_NO_UNUSED_VARS {
				switch d.found {
				case "unusedInModFn":
					found_mod = true
				case "unusedInInstFn":
					found_inst = true
				case "topModuleUnused":
					found_top_mod = true
				case "topInstUnused":
					found_top_inst = true
				}
			}
		}
		testing.expect(t, found_mod, "expected unusedInModFn diagnostic")
		testing.expect(t, found_inst, "expected unusedInInstFn diagnostic")
		testing.expect(t, found_top_mod, "expected topModuleUnused diagnostic")
		testing.expect(t, found_top_inst, "expected topInstUnused diagnostic")
	}

	// 3. Module shadowing of `console` / `Error` / `document` suppresses respective rules in `<script>`,
	//    while `$$slots` in `<script>` STILL triggers `svelte/no-legacy-slots`.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src :=
			"<script module lang=\"ts\">\n" +
			"  const console = { log: (_m: string): void => {} };\n" +
			"  const Error = (m: string): string => m;\n" +
			"  const document = { querySelector: (_s: string): null => null };\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  console.log(\"shadowed\");\n" +
			"  void document.querySelector(\".shadowed\");\n" +
			"  const hasSlots = Boolean($$slots.default);\n" +
			"  void hasSlots;\n" +
			"  export function fail(): never {\n" +
			"    throw Error(\"shadowed\");\n" +
			"  }\n" +
			"</script>\n"
		se := lint_file_source(src, "ShadowGlobals.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_CONSOLE), 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_THROW_NEW_ERROR), 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_DOCUMENT_QUERY), 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_LEGACY_SLOTS), 1)
	}
}

// =============================================================================
// 12. Astro Client `<script>` `no-unused-vars` Tests
// =============================================================================

@(test)
test_astro_client_script_no_unused_vars :: proc(t: ^testing.T) {
	alloc := context.allocator
	opts := default_file_lint_options()
	opts.parts = {.Rules}

	scratch: arena.Arena
	testing.expect_value(t, arena.init(&scratch, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}), nil)
	defer arena.destroy(&scratch)

	// 1. Standard bundled Astro `<script>` (`Processed_Module`): top-level unused var MUST be flagged!
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "<script>\n  const unusedClientVar = 42;\n</script>\n"
		se := lint_file_source(src, "Page.astro", .Astro, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 1)
		for &d in bag.items {
			if d.code == lint_core.DIAG_X_LINT_NO_UNUSED_VARS {
				testing.expect_value(t, d.found, "unusedClientVar")
			}
		}
	}

	// 2. Standard bundled Astro `<script>` where binding is used: 0 `no-unused-vars`.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "<script>\n  const used = 1;\n  console.warn(used);\n</script>\n"
		se := lint_file_source(src, "Page.astro", .Astro, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 0)
	}

	// 3. `<script define:vars={{ msg }}>` (IIFE-wrapped): flags local `unused`, NOT `msg`!
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "---\nconst msg = \"hi\";\n---\n<script define:vars={{ msg }}>\n  const unused = 1;\n  console.warn(msg);\n</script>\n"
		se := lint_file_source(src, "DefineVars.astro", .Astro, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 1)
		for &d in bag.items {
			if d.code == lint_core.DIAG_X_LINT_NO_UNUSED_VARS {
				testing.expect_value(t, d.found, "unused")
			}
		}
	}

	// 4. Classic `<script is:inline>` without `define:vars`: 0 `no-unused-vars` (global handler FP guard).
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "<script is:inline>\n  function onBtnClick() {}\n</script>\n<button onclick=\"onBtnClick()\">Click</button>\n"
		se := lint_file_source(src, "Inline.astro", .Astro, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 0)
	}

	// 5. Astro frontmatter `---`: still `is_embedded = true` -> 0 `no-unused-vars` for template-used bindings.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "---\nconst title = \"Hi\";\n---\n<h1>{title}</h1>\n"
		se := lint_file_source(src, "Frontmatter.astro", .Astro, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 0)
	}

	// 6. Full Astro `Script_Kind` matrix:
	//    - `<script type="module">` (`Module_JS`): isolated -> flags unused top-level var
	//    - `<script is:inline type="module">` (`Module_JS`): isolated -> flags unused top-level var
	//    - `<script type="text/javascript">` (`Inline_JS`, no define:vars): classic global -> 0 `no-unused-vars`
	//    - `<script is:inline define:vars={{ msg }}>` (`Inline_JS` + define:vars): IIFE-wrapped -> flags unused local, not `msg`
	//    - `<script is:inline type="module" define:vars={{ msg }}>` (`Module_JS` + define:vars): parsed as JS (not TS!), flags unused local
	//    - `<script type="application/ld+json">` (`Json`) & `<script is:raw>` (`Raw`): skipped -> 0 `no-unused-vars`
	//    - `<script>export const exported = 1;</script>`: exported binding MUST NOT emit `no-unused-vars`
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "<script type=\"module\">\n  const unusedMod = 1;\n</script>\n"
		se := lint_file_source(src, "ModJs.astro", .Astro, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 1)
	}
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "<script is:inline type=\"module\">\n  const unusedInlineMod = 1;\n</script>\n"
		se := lint_file_source(src, "InlineModJs.astro", .Astro, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 1)
	}
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "<script type=\"text/javascript\">\n  function classicGlobal() {}\n</script>\n"
		se := lint_file_source(src, "ClassicJs.astro", .Astro, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 0)
	}
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "---\nconst msg = \"ok\";\n---\n<script is:inline define:vars={{ msg }}>\n  const unusedDv = 1;\n  console.warn(msg);\n</script>\n"
		se := lint_file_source(src, "InlineDefineVars.astro", .Astro, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 1)
	}
	{
		// `<script is:inline type="module" define:vars={{ msg }}>` is parsed as JS (`.Module_JS`) by astro.parse,
		// so TS-only `explicit-function-return-type` must NOT fire on `jsFn`, while `unusedModDv` IS flagged.
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "---\nconst msg = \"ok\";\n---\n<script is:inline type=\"module\" define:vars={{ msg }}>\n  const unusedModDv = 1;\n  function jsFn(x) { return x; }\n  console.warn(jsFn(msg));\n</script>\n"
		se := lint_file_source(src, "InlineModDefineVars.astro", .Astro, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_EXPLICIT_FUNCTION_RETURN_TYPE), 0)
	}
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "<script type=\"application/ld+json\">{\"@type\":\"WebPage\"}</script>\n<script is:raw>const untouched = 1;</script>\n"
		se := lint_file_source(src, "JsonAndRaw.astro", .Astro, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 0)
	}
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src := "<script>\n  export const exported = 1;\n</script>\n"
		se := lint_file_source(src, "Exported.astro", .Astro, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 0)
	}
}

@(test)
test_svelte_module_instance_edge_cases_and_resilience :: proc(t: ^testing.T) {
	alloc := context.allocator
	opts := default_file_lint_options()
	opts.parts = {.Rules}

	scratch: arena.Arena
	testing.expect_value(t, arena.init(&scratch, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}), nil)
	defer arena.destroy(&scratch)

	// 1. Malformed / syntax-error resilience: syntax errors in `<script module>`, `<script>`, and `generics="T extends"`
	//    must run panic-free with zero leaks.
	{
		cases := [3]string{
			"<script module lang=\"ts\">\n  export const x = ;\n</script>\n<script lang=\"ts\">\n  void x;\n</script>\n",
			"<script module lang=\"ts\">\n  export const ok = 1;\n</script>\n<script lang=\"ts\">\n  const broken = (;\n  void ok;\n</script>\n",
			"<script module lang=\"ts\">\n  export const ok = 1;\n</script>\n<script lang=\"ts\" generics=\"T extends\">\n  void ok;\n</script>\n",
		}
		for src in cases {
			bag: diag.Diag_Bag
			testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
			_ = lint_file_source(src, "Malformed.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
			diag.bag_destroy(&bag)
		}
	}

	// 2. Svelte `extra_scripts`: duplicate `<script>` alongside `<script module>` + `<script>`
	//    must be panic-free and not duplicate diagnostics across module/instance blocks.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src :=
			"<script module lang=\"ts\">\n" +
			"  export const SHARED = 1;\n" +
			"  let modNeverChanged = 2;\n" +
			"  void modNeverChanged;\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  void SHARED;\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  debugger;\n" +
			"</script>\n"
		_ = lint_file_source(src, "ExtraScript.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_PREFER_CONST), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_DEBUGGER), 1)
	}

	// 3. Negative `declare module` / `declare namespace` non-leakage:
	//    bindings inside `declare module "pkg"` and `declare namespace Ns` in `<script module>`
	//    MUST NOT leak into `<script>` as globals (while `Ns` itself resolves).
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src :=
			"<script module lang=\"ts\">\n" +
			"  declare module \"pkg\" {\n" +
			"    var leaked: number;\n" +
			"  }\n" +
			"  declare namespace Ns {\n" +
			"    var inner: number;\n" +
			"  }\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  void Ns;\n" +
			"  void leaked;\n" +
			"  void inner;\n" +
			"</script>\n"
		se := lint_file_source(src, "AmbientNonLeak.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 2)
		found_leaked := false
		found_inner := false
		for &d in bag.items {
			if d.code == lint_core.DIAG_X_LINT_NO_UNDEF {
				if d.found == "leaked" {
					found_leaked = true
				} else if d.found == "inner" {
					found_inner = true
				}
			}
		}
		testing.expect(t, found_leaked, "declare module inner binding must trigger no-undef")
		testing.expect(t, found_inner, "declare namespace inner binding must trigger no-undef")
	}

	// 4. Cross-script destructured `prefer-const` and inline `import { type Foo, bar }`:
	//    - Destructured `let { a, b } = obj` in `<script module>` where `a` is mutated in `<script>` -> 0 `prefer-const`.
	//    - `import { type Foo, bar } from "./mod"` in `<script module>`:
	//      `const x: Foo = bar` -> 0 `no-undef`; `void Foo; void bar;` -> 1 `no-undef` (for `Foo`).
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		src :=
			"<script module lang=\"ts\">\n" +
			"  let { a, b } = { a: 1, b: 2 };\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  a = 3;\n" +
			"  void a; void b;\n" +
			"</script>\n"
		se := lint_file_source(src, "DestructuredPreferConst.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_PREFER_CONST), 0)
	}
	{
		bag_ok: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag_ok, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag_ok)
		src_ok :=
			"<script module lang=\"ts\">\n" +
			"  import { type Foo, bar } from \"./mod\";\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  const x: Foo = bar;\n" +
			"  void x;\n" +
			"</script>\n"
		se_ok := lint_file_source(src_ok, "InlineTypeImportOk.svelte", .Svelte, opts, nil, &bag_ok, &scratch, alloc)
		testing.expect_value(t, se_ok, 0)
		testing.expect_value(t, _count_code(&bag_ok, lint_core.DIAG_X_LINT_NO_UNDEF), 0)

		bag_bad: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag_bad, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag_bad)
		src_bad :=
			"<script module lang=\"ts\">\n" +
			"  import { type Foo, bar } from \"./mod\";\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  void Foo;\n" +
			"  void bar;\n" +
			"</script>\n"
		se_bad := lint_file_source(src_bad, "InlineTypeImportBad.svelte", .Svelte, opts, nil, &bag_bad, &scratch, alloc)
		testing.expect_value(t, se_bad, 0)
		testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_NO_UNDEF), 1)
	}
}

@(test)
test_astro_6_new_rules_and_autofix_e2e :: proc(t: ^testing.T) {
	alloc := context.allocator
	scratch: arena.Arena
	testing.expect_value(t, arena.init(&scratch, {mode = .Growing_VM}), nil)
	defer arena.destroy(&scratch)

	opts := default_file_lint_options()
	opts.parts = {.Rules}

	// 1. E2E .astro file hitting all 6 new rules + frontmatter X14602 with ZERO duplicates!
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)

		astro_src :=
			"---\n" +
			"import { ViewTransitions } from \"astro:transitions\";\n" +
			"import { defineCollection, z } from \"astro:content\";\n" +
			"import Island from \"./Island.tsx\";\n" +
			"function onSave() {}\n" +
			"const legacyPosts = await Astro.glob(\"./posts/*.md\");\n" +
			"const { Content } = await legacyPosts[0].render();\n" +
			"const raw = \"<b>hi</b>\";\n" +
			"void defineCollection; void z; void Content;\n" +
			"---\n" +
			"<head><ViewTransitions /></head>\n" +
			"<Island client:load onSave={onSave} />\n" +
			"<div set:html={raw}>child</div>\n"

		se := lint_file_source(astro_src, "src/pages/index.astro", .Astro, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)

		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_NON_SERIALIZABLE_CLIENT_PROP), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_ASTRO_GLOB), 1)
		// Exact count 1 (MUST NOT duplicate between lint_web and lint_js!).
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_ZOD_IMPORT), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_ENTRY_RENDER), 1)
		// Exact count 1 under astro/no-set-html-directive and 0 under security/no-inner-html!
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_SET_HTML_DIRECTIVE), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_INNER_HTML), 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_CONFLICT_SET_DIRECTIVES), 1)
	}

	// 2. E2E .Safe auto-fix convergence on .astro (ViewTransitions Fix_Multi + mixed zod Fix_Multi together!).
	{
		src :=
			"---\n" +
			"import { ViewTransitions } from \"astro:transitions\";\n" +
			"import { defineCollection, z } from \"astro:content\";\n" +
			"const schema = z.object({ title: z.string() });\n" +
			"void defineCollection; void schema;\n" +
			"---\n" +
			"<html>\n" +
			"  <head>\n" +
			"    <ViewTransitions />\n" +
			"    <ViewTransitions></ViewTransitions>\n" +
			"  </head>\n" +
			"</html>\n"

		fix_res := lint_and_fix_file(src, "src/layouts/Base.astro", .Astro, opts, .Safe_Only, nil, &scratch, alloc)
		defer if fix_res.changed { delete(fix_res.output, alloc) }

		testing.expect(t, fix_res.changed)
		testing.expect(t, !fix_res.stopped_on_cycle)
		testing.expect(t, !fix_res.stopped_on_syntax_regression)

		expected :=
			"---\n" +
			"import { ClientRouter } from \"astro:transitions\";\n" +
			"import { defineCollection } from \"astro:content\";\n" +
			"import { z } from \"astro/zod\";\n" +
			"const schema = z.object({ title: z.string() });\n" +
			"void defineCollection; void schema;\n" +
			"---\n" +
			"<html>\n" +
			"  <head>\n" +
			"    <ClientRouter />\n" +
			"    <ClientRouter></ClientRouter>\n" +
			"  </head>\n" +
			"</html>\n"
		testing.expect_value(t, fix_res.output, expected)

		// Re-lint fixed .astro: 0 syntax errors and 0 remaining ViewTransitions / zod diagnostics!
		bag_after: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag_after, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag_after)
		se := lint_file_source(fix_res.output, "src/layouts/Base.astro", .Astro, opts, nil, &bag_after, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag_after, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS), 0)
		testing.expect_value(t, _count_code(&bag_after, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_ZOD_IMPORT), 0)
	}

	// 3. E2E .Safe auto-fix on standalone src/content.config.ts (mixed zod import).
	{
		ts_src :=
			"import { defineCollection, z } from \"astro:content\";\n" +
			"export const blog = defineCollection({ schema: z.object({ title: z.string() }) });\n"
		fix_res := lint_and_fix_file(ts_src, "src/content.config.ts", .TS, opts, .Safe_Only, nil, &scratch, alloc)
		defer if fix_res.changed { delete(fix_res.output, alloc) }

		testing.expect(t, fix_res.changed)
		testing.expect(t, !fix_res.stopped_on_syntax_regression)
		testing.expect_value(
			t,
			fix_res.output,
			"import { defineCollection } from \"astro:content\";\n" +
			"import { z } from \"astro/zod\";\n" +
			"export const blog = defineCollection({ schema: z.object({ title: z.string() }) });\n",
		)
	}

	// 4. Clean modern Astro 5 component produces ZERO diagnostics!
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)

		modern :=
			"---\n" +
			"import { ClientRouter } from \"astro:transitions\";\n" +
			"import { getCollection, render } from \"astro:content\";\n" +
			"import { z } from \"astro/zod\";\n" +
			"import Island from \"./Island.tsx\";\n" +
			"const posts = await getCollection(\"blog\");\n" +
			"const { Content } = await render(posts[0]);\n" +
			"const label = z.string().parse(\"hello\");\n" +
			"---\n" +
			"<html>\n" +
			"  <head><ClientRouter /></head>\n" +
			"  <body>\n" +
			"    <Island client:load label={label} />\n" +
			"    <Content />\n" +
			"    <div set:text={label} />\n" +
			"  </body>\n" +
			"</html>\n"
		se := lint_file_source(modern, "src/pages/clean.astro", .Astro, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, len(bag.items), 0)
	}
}

@(test)
test_svelte_template_mutations_and_store_autosubscriptions :: proc(t: ^testing.T) {
	alloc := context.allocator
	opts := default_file_lint_options()
	opts.parts = {.Rules}

	scratch: arena.Arena
	testing.expect_value(t, arena.init(&scratch, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}), nil)
	defer arena.destroy(&scratch)

	// 1. `prefer-const` MUST skip Svelte bindings mutated via `bind:this={el}`, `bind:value={v}`,
	//    `bind:open` shorthand, `onclick={() => count++}`, `oninput={() => (x = 1)}`, and
	//    `<script module>` `let` mutated in template — while STILL flagging never-mutated `let`!
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)

		src :=
			"<script module lang=\"ts\">\n" +
			"  let modCounter = 0;\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  let el: HTMLDivElement | null = null;\n" +
			"  let val = \"\";\n" +
			"  let open = false;\n" +
			"  let count = 0;\n" +
			"  let x = 0;\n" +
			"  let neverMutated = 42;\n" +
			"</script>\n" +
			"<div bind:this={el}>\n" +
			"  <input bind:value={val} oninput={() => (x = 1)} />\n" +
			"  <details bind:open><summary>Toggle</summary></details>\n" +
			"  <button onclick={() => { count++; modCounter += 1; }}>Inc</button>\n" +
			"  <p>{neverMutated} {count} {x} {modCounter}</p>\n" +
			"</div>\n"

		se := lint_file_source(src, "Form.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		// ONLY `neverMutated` should trigger `prefer-const`!
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_PREFER_CONST), 1)
	}

	// 2. `no-undef` MUST allow Svelte `$store` auto-subscriptions for imported, local, and
	//    `<script module>` stores, while STILL flagging undefined `$nonExistent`!
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)

		src :=
			"<script module lang=\"ts\">\n" +
			"  import { writable } from \"svelte/store\";\n" +
			"  const sharedStore = writable(0);\n" +
			"</script>\n" +
			"<script lang=\"ts\">\n" +
			"  import { page } from \"$app/stores\";\n" +
			"  const count = writable(0);\n" +
			"  const a = $page;\n" +
			"  const b = $count;\n" +
			"  const c = $sharedStore;\n" +
			"  const bad = $nonExistent;\n" +
			"  void a; void b; void c; void bad;\n" +
			"</script>\n"

		se := lint_file_source(src, "Stores.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 1)
		if len(bag.items) > 0 {
			found_nonexistent := false
			for d in bag.items {
				if d.code == lint_core.DIAG_X_LINT_NO_UNDEF && d.found == "$nonExistent" {
					found_nonexistent = true
				}
			}
			testing.expect(t, found_nonexistent, "expected no-undef on $nonExistent")
		}
	}

	// 3. Svelte `prefer-const` precision:
	//    - `bind:this={obj.el}` & `bind:value={state.name}` MUST STILL flag `obj` & `state` (member mutation != rebinding!)
	//    - Svelte 5 function binding `bind:value={() => fnVal, (v) => (fnVal = v)}`, destructuring
	//      `onclick={() => ({ da, db } = next())}`, and TS-wrapped `(tsCount as number)++` MUST skip `prefer-const`!
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)

		src :=
			"<script lang=\"ts\">\n" +
			"  let obj: { el: HTMLDivElement | null } = { el: null };\n" +
			"  let state = { name: \"\" };\n" +
			"  let fnVal = \"\";\n" +
			"  let da = 0;\n" +
			"  let db = 0;\n" +
			"  let tsCount: unknown = 0;\n" +
			"  function next(): { da: number; db: number } { return { da: 1, db: 2 }; }\n" +
			"</script>\n" +
			"<div bind:this={obj.el}>\n" +
			"  <input bind:value={state.name} />\n" +
			"  <input bind:value={() => fnVal, (v) => (fnVal = v)} />\n" +
			"  <button onclick={() => { ({ da, db } = next()); (tsCount as number)++; }}>Go</button>\n" +
			"  <p>{da} {db} {tsCount}</p>\n" +
			"</div>\n"

		se := lint_file_source(src, "Precision.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		// Exactly 2 `prefer-const` diagnostics: `obj` and `state` ONLY!
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_PREFER_CONST), 2)
	}

	// 4. Svelte `$store` negative tests: type alias, interface, and inner-function `const localStore`
	//    MUST STILL trigger `no-undef` on `$foo`, `$bar`, `$localStore`!
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)

		src :=
			"<script lang=\"ts\">\n" +
			"  import { writable } from \"svelte/store\";\n" +
			"  type foo = number;\n" +
			"  interface bar { x: number }\n" +
			"  function inner(): void {\n" +
			"    const localStore = writable(0);\n" +
			"    void localStore;\n" +
			"    void $localStore;\n" +
			"  }\n" +
			"  const a: foo = 1;\n" +
			"  const b: bar = { x: a };\n" +
			"  void b; void inner;\n" +
			"  void $foo; void $bar;\n" +
			"</script>\n"

		se := lint_file_source(src, "StoreNegatives.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 3)
	}
}

@(test)
test_e2e_suppression_fixes_and_scratch_arena_reuse :: proc(t: ^testing.T) {
	alloc := context.allocator
	opts := default_file_lint_options()
	opts.parts = {.Rules}

	scratch: arena.Arena
	testing.expect_value(t, arena.init(&scratch, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}), nil)
	defer arena.destroy(&scratch)

	// 1. TSX `{/* mimir-lint-disable-next-line ... */}` `--fix` removes container cleanly (0 syntax errors!).
	{
		tsx_src :=
			"export function Card(): unknown {\n" +
			"  return (\n" +
			"    <div>\n" +
			"      {/* mimir-lint-disable-next-line no-debugger */}\n" +
			"      <span>ok</span>\n" +
			"    </div>\n" +
			"  );\n" +
			"}\n"
		fix_res := lint_and_fix_file(tsx_src, "Card.tsx", .TSX, opts, .Safe_Only, nil, &scratch, alloc)
		defer if fix_res.changed { delete(fix_res.output, alloc) }

		testing.expect(t, fix_res.changed)
		testing.expect(t, !fix_res.stopped_on_syntax_regression)
		testing.expect_value(
			t,
			fix_res.output,
			"export function Card(): unknown {\n" +
			"  return (\n" +
			"    <div>\n" +
			"      <span>ok</span>\n" +
			"    </div>\n" +
			"  );\n" +
			"}\n",
		)
		// Prove `lint_and_fix_file` actually borrowed `scratch` (committed pages > 0, zero aliasing fallback)
		// and cleanly rewound via temp_end (live total_used == 0)!
		testing.expect(t, scratch.curr_block != nil && scratch.curr_block.committed > 0, "lint_and_fix_file must reuse caller scratch_arena")
		testing.expect_value(t, arena.total_used(&scratch), uint(0))
	}

	// 2. Astro `{/* mimir-lint-disable-next-line ... */}` `--fix` removes container cleanly (0 syntax errors!).
	{
		astro_src :=
			"---\n" +
			"const title = \"ok\";\n" +
			"---\n" +
			"<main>\n" +
			"  {/* mimir-lint-disable-next-line html/require-img-alt */}\n" +
			"  <h1>{title}</h1>\n" +
			"</main>\n"
		fix_res := lint_and_fix_file(astro_src, "Page.astro", .Astro, opts, .Safe_Only, nil, &scratch, alloc)
		defer if fix_res.changed { delete(fix_res.output, alloc) }

		testing.expect(t, fix_res.changed)
		testing.expect(t, !fix_res.stopped_on_syntax_regression)
		testing.expect_value(
			t,
			fix_res.output,
			"---\n" +
			"const title = \"ok\";\n" +
			"---\n" +
			"<main>\n" +
			"  <h1>{title}</h1>\n" +
			"</main>\n",
		)
	}

	// 3. HTML prose apostrophe on same line as `<!-- mimir-lint-disable-line ... -->` suppresses cleanly E2E.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)

		html_src := "<p>Don't touch <!-- mimir-lint-disable-line html/require-img-alt --><img src=\"a.png\"></p>\n"
		se := lint_file_source(html_src, "page.html", .HTML, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, len(bag.items), 0)
	}
}

@(test)
test_workspace_arch_cycles_boundaries_suppressions_and_unused_off :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-lint-arch-ws-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// Build a project with:
	// - Runtime cycle: src/a.ts <-> src/b.ts
	// - Boundary violation: src/ui/Card.svelte -> src/db/client.ts
	// - Type-only import across boundary (allowed when ignore_type_only = true)
	// - Suppressed cycle edge in src/sup_a.ts <-> src/sup_b.ts
	a_abs := _write_file(t, tmp_root, {"src", "a.ts"}, "import { b } from \"./b\";\nexport const a: number = b + 1;\n", alloc)
	defer delete(a_abs, alloc)
	b_abs := _write_file(t, tmp_root, {"src", "b.ts"}, "import { a } from \"./a\";\nexport const b: number = a + 1;\n", alloc)
	defer delete(b_abs, alloc)
	ui_abs := _write_file(t, tmp_root, {"src", "ui", "Card.svelte"}, "<script lang=\"ts\">\n  import { dbQuery } from \"../db/client\";\n  const res = dbQuery();\n</script>\n<p>{res}</p>\n", alloc)
	defer delete(ui_abs, alloc)
	db_abs := _write_file(t, tmp_root, {"src", "db", "client.ts"}, "export function dbQuery(): number { return 1; }\n", alloc)
	defer delete(db_abs, alloc)
	sa_abs := _write_file(t, tmp_root, {"src", "sup_a.ts"}, "// mimir-lint-disable-next-line arch/no-cycles\nimport { sb } from \"./sup_b\";\nexport const sa: number = sb;\n", alloc)
	defer delete(sa_abs, alloc)
	sb_abs := _write_file(t, tmp_root, {"src", "sup_b.ts"}, "import { sa } from \"./sup_a\";\nexport const sb: number = sa;\n", alloc)
	defer delete(sb_abs, alloc)

	from_ui := [1]string{"src/ui/**"}
	deny_db := [1]string{"src/db/**"}
	boundaries := [1]config.Boundary_Rule{
		{name = "ui-no-db", from = from_ui[:], deny = deny_db[:], ignore_type_only = true},
	}

	// 1. Run with `unused` DISABLED (`.Arch` ONLY) -> proves arch runs even when `lint.unused = false`!
	//    Also verifies inline `// mimir-lint-disable-next-line arch/no-cycles` suppresses src/sup_a.ts
	//    with ZERO false X12999 unused-suppression warnings!
	{
		rules := lint_core.default_rule_config()
		fopts := File_Lint_Options{
			rules = rules,
			parts = {.Arch},
		}
		targets := [6]Workspace_Target{
			{abs_path = a_abs, rel_path = "src/a.ts", dialect = .TS, opts = fopts},
			{abs_path = b_abs, rel_path = "src/b.ts", dialect = .TS, opts = fopts},
			{abs_path = ui_abs, rel_path = "src/ui/Card.svelte", dialect = .Svelte, opts = fopts},
			{abs_path = db_abs, rel_path = "src/db/client.ts", dialect = .TS, opts = fopts},
			{abs_path = sa_abs, rel_path = "src/sup_a.ts", dialect = .TS, opts = fopts},
			{abs_path = sb_abs, rel_path = "src/sup_b.ts", dialect = .TS, opts = fopts},
		}

		ws_res := lint_workspace(Workspace_Lint_Options{
			targets      = targets[:],
			project_root = tmp_root,
			boundaries   = boundaries[:],
			base_rules   = rules,
			parts        = {.Arch},
			threads      = 1,
		}, alloc)
		defer workspace_lint_result_destroy(&ws_res)

		// src/a.ts: 1 cycle error (`src/a.ts -> src/b.ts -> src/a.ts`).
		testing.expect_value(t, len(ws_res.files[0].diags.items), 1)
		testing.expect_value(t, ws_res.files[0].diags.items[0].code, lint_core.DIAG_X_LINT_ARCH_NO_CYCLES)
		testing.expect_value(t, ws_res.files[0].diags.items[0].found, "src/a.ts -> src/b.ts -> src/a.ts")

		// src/ui/Card.svelte: 1 boundary error (`src/ui/Card.svelte -> src/db/client.ts`).
		testing.expect_value(t, len(ws_res.files[2].diags.items), 1)
		testing.expect_value(t, ws_res.files[2].diags.items[0].code, lint_core.DIAG_X_LINT_ARCH_NO_BOUNDARY_VIOLATION)
		testing.expect_value(t, ws_res.files[2].diags.items[0].found, "src/ui/Card.svelte -> src/db/client.ts")

		// src/sup_a.ts: suppressed via inline comment -> 0 diagnostics (no cycle AND no X12999!).
		testing.expect_value(t, len(ws_res.files[4].diags.items), 0)
		testing.expect_value(t, ws_res.total_errors, 2)
		testing.expect_value(t, ws_res.total_warnings, 0)
	}

	// 2. `[lint.rules]` `"arch/no-cycles" = "off"` + `"arch/no-boundary-violation" = "warn"` via config overrides.
	{
		rules := lint_core.default_rule_config()
		rules.severities[.Arch_No_Cycles] = .Off
		rules.severities[.Arch_No_Boundary_Violation] = .Warning
		fopts := File_Lint_Options{
			rules = rules,
			parts = {.Arch},
		}
		targets := [2]Workspace_Target{
			{abs_path = a_abs, rel_path = "src/a.ts", dialect = .TS, opts = fopts},
			{abs_path = ui_abs, rel_path = "src/ui/Card.svelte", dialect = .Svelte, opts = fopts},
		}
		ws_res := lint_workspace(Workspace_Lint_Options{
			targets                  = targets[:],
			project_root             = tmp_root,
			boundaries               = boundaries[:],
			base_rules               = rules,
			parts                    = {.Arch},
			filter_unused_to_targets = true,
			threads                  = 1,
		}, alloc)
		defer workspace_lint_result_destroy(&ws_res)

		testing.expect_value(t, ws_res.total_errors, 0)
		testing.expect_value(t, ws_res.total_warnings, 1)
		testing.expect_value(t, len(ws_res.files[0].diags.items), 0)
		testing.expect_value(t, len(ws_res.files[1].diags.items), 1)
		testing.expect_value(t, ws_res.files[1].diags.items[0].severity, diag.Severity.Warning)
	}

	// 3. `lint_and_fix_file` (`--fix`) MUST NOT strip valid `// mimir-lint-disable-next-line arch/no-cycles`!
	{
		src := "// mimir-lint-disable-next-line arch/no-cycles\nimport { sb } from \"./sup_b\";\nexport const sa: number = sb;\n"
		fopts := default_file_lint_options()
		fix_res := lint_and_fix_file(src, "src/sup_a.ts", .TS, fopts, .Safe_Only, nil, nil, alloc)
		defer if fix_res.changed { delete(fix_res.output, alloc) }
		testing.expect(t, !fix_res.changed, "autofix must preserve arch/* suppression comments")
	}

	// 4. Per-file `[overrides.lint.rules]` (`"arch/no-cycles" = "warn"` on `src/a.ts`),
	//    inline `// mimir-lint-disable-next-line arch/no-boundary-violation` in BOTH `.ts` AND `.svelte` `<script>`,
	//    combined `.Unused + .Arch` shared graph run, `package.json` + `tsconfig.json` (B1),
	//    AND `extra_files` non-arch inline suppression must NOT emit false X12999 (M1)!
	{
		pkg_abs := _write_file(t, tmp_root, {"package.json"}, `{"name":"ws-arch","main":"src/a.ts"}` + "\n", alloc)
		defer delete(pkg_abs, alloc)
		tsc_abs := _write_file(t, tmp_root, {"tsconfig.json"}, `{"compilerOptions":{"baseUrl":".","paths":{"@/*":["./src/*"]}}}` + "\n", alloc)
		defer delete(tsc_abs, alloc)

		// Suppressed boundary violations in `.ts` and `.svelte`.
		sup_ts_abs := _write_file(t, tmp_root, {"src", "ui", "Sup.ts"},
			"// mimir-lint-disable-next-line arch/no-boundary-violation\nimport { dbQuery } from \"@/db/client\";\nexport const supTs: number = dbQuery();\n",
			alloc,
		)
		defer delete(sup_ts_abs, alloc)
		sup_sv_abs := _write_file(t, tmp_root, {"src", "ui", "Sup.svelte"},
			"<script lang=\"ts\">\n  // mimir-lint-disable-next-line arch/no-boundary-violation\n  import { dbQuery } from \"@/db/client\";\n  const x = dbQuery();\n</script>\n<p>{x}</p>\n",
			alloc,
		)
		defer delete(sup_sv_abs, alloc)

		// Extra file outside `targets` with a `no-console` suppression comment + boundary violation:
		// Step D MUST pass `opts.parts & {.Unused, .Arch}` so `no-console` suppression does NOT emit false X12999 (M1)!
		extra_ui_abs := _write_file(t, tmp_root, {"src", "ui", "Extra.ts"},
			"// mimir-lint-disable-next-line no-console\nconsole.log(\"ok\");\nimport { dbQuery } from \"@/db/client\";\nexport const ex: number = dbQuery();\n",
			alloc,
		)
		defer delete(extra_ui_abs, alloc)

		base_rules := lint_core.default_rule_config()
		a_override_rules := base_rules
		a_override_rules.severities[.Arch_No_Cycles] = .Warning

		fopts_default := File_Lint_Options{rules = base_rules, parts = {.Rules, .Unused, .Arch}}
		fopts_a_warn := File_Lint_Options{rules = a_override_rules, parts = {.Rules, .Unused, .Arch}}

		targets := [6]Workspace_Target{
			{abs_path = a_abs, rel_path = "src/a.ts", dialect = .TS, opts = fopts_a_warn},
			{abs_path = b_abs, rel_path = "src/b.ts", dialect = .TS, opts = fopts_default},
			{abs_path = ui_abs, rel_path = "src/ui/Card.svelte", dialect = .Svelte, opts = fopts_default},
			{abs_path = db_abs, rel_path = "src/db/client.ts", dialect = .TS, opts = fopts_default},
			{abs_path = sup_ts_abs, rel_path = "src/ui/Sup.ts", dialect = .TS, opts = fopts_default},
			{abs_path = sup_sv_abs, rel_path = "src/ui/Sup.svelte", dialect = .Svelte, opts = fopts_default},
		}

		ws_res := lint_workspace(Workspace_Lint_Options{
			targets      = targets[:],
			project_root = tmp_root,
			boundaries   = boundaries[:],
			base_rules   = base_rules,
			parts        = {.Rules, .Unused, .Arch},
			threads      = 1,
		}, alloc)
		defer workspace_lint_result_destroy(&ws_res)

		// src/a.ts cycle downgraded to Warning by per-file override!
		saw_a_warn_cycle := false
		for d in ws_res.files[0].diags.items {
			if d.code == lint_core.DIAG_X_LINT_ARCH_NO_CYCLES {
				testing.expect_value(t, d.severity, diag.Severity.Warning)
				saw_a_warn_cycle = true
			}
		}
		testing.expect(t, saw_a_warn_cycle, "per-file override must downgrade arch/no-cycles to warning")

		// Sup.ts and Sup.svelte: boundary violation suppressed with ZERO X17502 and ZERO X12999!
		for d in ws_res.files[4].diags.items {
			testing.expect(t, d.code != lint_core.DIAG_X_LINT_ARCH_NO_BOUNDARY_VIOLATION)
			testing.expect(t, d.code != lint_core.DIAG_X_LINT_UNUSED_SUPPRESSION)
		}
		for d in ws_res.files[5].diags.items {
			testing.expect(t, d.code != lint_core.DIAG_X_LINT_ARCH_NO_BOUNDARY_VIOLATION)
			testing.expect(t, d.code != lint_core.DIAG_X_LINT_UNUSED_SUPPRESSION)
		}

		// Extra.ts (in extra_files): boundary violation reported, and NO false X12999 on `no-console` suppression (M1)!
		saw_extra_boundary := false
		for &ef in ws_res.extra_files {
			if ef.rel_path == "src/ui/Extra.ts" {
				for d in ef.diags.items {
					if d.code == lint_core.DIAG_X_LINT_ARCH_NO_BOUNDARY_VIOLATION {
						saw_extra_boundary = true
					}
					testing.expect(t, d.code != lint_core.DIAG_X_LINT_UNUSED_SUPPRESSION, "extra_files must not emit false X12999 for non-graph rules (M1)")
				}
			}
		}
		testing.expect(t, saw_extra_boundary, "expected boundary violation in extra_files")
	}

	// 5. Zero-work skip when both `.Unused` and `.Arch` are disabled (even with invalid/unreferenced root).
	{
		rules := lint_core.default_rule_config()
		fopts := File_Lint_Options{rules = rules, parts = {.Rules}}
		targets := [1]Workspace_Target{
			{abs_path = db_abs, rel_path = "src/db/client.ts", dialect = .TS, opts = fopts},
		}
		ws_res := lint_workspace(Workspace_Lint_Options{
			targets      = targets[:],
			project_root = tmp_root,
			boundaries   = boundaries[:],
			base_rules   = rules,
			parts        = {.Rules},
			threads      = 1,
		}, alloc)
		defer workspace_lint_result_destroy(&ws_res)
		testing.expect_value(t, len(ws_res.extra_files), 0)
		testing.expect_value(t, ws_res.total_errors, 0)
	}
}

@(test)
test_complexity_end_to_end_overrides_suppression_svelte_and_astro :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Config `[lint.complexity]` + `[overrides.lint.complexity]` + `warnings_as_errors` resolution.
	{
		raw_cfg := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 1

[lint]
type_aware = false
typos = false
unused = false
entry_points = []
ignore_words = []
plugins = []
warnings_as_errors = false

[lint.complexity]
cognitive_warn = 3
cognitive_error = 10
nesting_warn = 2
nesting_error = 5

[[overrides]]
files = ["src/strict.ts"]
[overrides.lint]
warnings_as_errors = true
[overrides.lint.complexity]
cognitive_warn = 2
`
		cfg, st := config.parse_and_validate_bytes("mimir.toml", transmute([]u8)raw_cfg, alloc)
		defer config.config_destroy(&cfg)
		testing.expect_value(t, st, config.Load_Status.Ok)

		base_rules := base_rule_config_from_config(&cfg)
		opts_normal := resolve_file_options(&cfg, &base_rules, "src/normal.ts", {.Rules})
		opts_strict := resolve_file_options(&cfg, &base_rules, "src/strict.ts", {.Rules})
		testing.expect_value(t, opts_normal.complexity.cognitive_warn, 3)
		testing.expect_value(t, opts_strict.complexity.cognitive_warn, 2)
		testing.expect_value(t, opts_strict.complexity.cognitive_error, 10)

		src := "export function f(a: boolean, b: boolean): number {\n  if (a) {\n    if (b) { return 1; }\n  }\n  return 0;\n}\n"

		// Normal file: Warning (cog=3 >= 3 < 10, nest=2 >= 2 < 5).
		bag_n: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag_n, {}, alloc), mem.Allocator_Error.None)
		defer diag.bag_destroy(&bag_n)
		_ = lint_file_source(src, "src/normal.ts", .TS, opts_normal, nil, &bag_n, nil, alloc)
		testing.expect_value(t, bag_n.error_count, u32(0))
		testing.expect_value(t, bag_n.warning_count, u32(2))

		// Strict override file via lint_workspace: warnings_as_errors promotes both warnings to Error!
		tmp_dir, derr := os.make_directory_temp("", "mimir-lint-cx-wae-*", alloc)
		testing.expect_value(t, derr, nil)
		defer {
			_ = os.remove_all(tmp_dir)
			delete(tmp_dir, alloc)
		}
		src_dir, _ := os.join_path({tmp_dir, "src"}, alloc)
		defer delete(src_dir, alloc)
		testing.expect_value(t, os.make_directory_all(src_dir), nil)
		strict_abs, _ := os.join_path({src_dir, "strict.ts"}, alloc)
		defer delete(strict_abs, alloc)
		testing.expect_value(t, os.write_entire_file(strict_abs, src), nil)

		targets := [1]Workspace_Target{
			{abs_path = strict_abs, rel_path = "src/strict.ts", dialect = .TS, opts = opts_strict},
		}
		ws_res := lint_workspace(Workspace_Lint_Options{
			targets      = targets[:],
			project_root = tmp_dir,
			base_rules   = base_rules,
			parts        = {.Rules},
			threads      = 1,
		}, alloc)
		defer workspace_lint_result_destroy(&ws_res)
		testing.expect_value(t, ws_res.total_errors, 2)
		testing.expect_value(t, ws_res.total_warnings, 0)
	}

	// 2. Inline `// mimir-lint-disable-next-line complexity/... -- reason` directly above multiline typed arrow!
	{
		opts := default_file_lint_options()
		opts.parts = {.Rules}
		opts.complexity = {cognitive_warn = 3, cognitive_error = 10, nesting_warn = 2, nesting_error = 5}

		src :=
			"// mimir-lint-disable-next-line complexity/max-cognitive, complexity/max-nesting -- state machine\n" +
			"export const handler: (\n" +
			"  a: boolean,\n" +
			"  b: boolean,\n" +
			") => number = (a, b) => {\n" +
			"  if (a) {\n" +
			"    if (b) { return 1; }\n" +
			"  }\n" +
			"  return 0;\n" +
			"};\n"
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, alloc), mem.Allocator_Error.None)
		defer diag.bag_destroy(&bag)
		_ = lint_file_source(src, "src/sup.ts", .TS, opts, nil, &bag, nil, alloc)
		for d in bag.items {
			testing.expect(t, d.code != lint_core.DIAG_X_LINT_COMPLEXITY_MAX_COGNITIVE, "suppression must silence X13501")
			testing.expect(t, d.code != lint_core.DIAG_X_LINT_COMPLEXITY_MAX_NESTING, "suppression must silence X13502")
			testing.expect(t, d.code != lint_core.DIAG_X_LINT_UNUSED_SUPPRESSION, "suppression must NOT be marked unused")
		}
	}

	// 3. Svelte <script lang="ts"> and Astro frontmatter forward complexity thresholds and emit diagnostics!
	{
		opts := default_file_lint_options()
		opts.parts = {.Rules}
		opts.complexity = {cognitive_warn = 3, cognitive_error = 10, nesting_warn = 2, nesting_error = 5}

		svelte_src :=
			"<script lang=\"ts\">\n" +
			"  function calc(a: boolean, b: boolean): number {\n" +
			"    if (a) { if (b) { return 1; } }\n" +
			"    return 0;\n" +
			"  }\n" +
			"  const v = calc(true, false);\n" +
			"</script>\n" +
			"<p>{v}</p>\n"
		bag_sv: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag_sv, {}, alloc), mem.Allocator_Error.None)
		defer diag.bag_destroy(&bag_sv)
		_ = lint_file_source(svelte_src, "src/Comp.svelte", .Svelte, opts, nil, &bag_sv, nil, alloc)
		saw_sv_cog := false
		saw_sv_nst := false
		for d in bag_sv.items {
			if d.code == lint_core.DIAG_X_LINT_COMPLEXITY_MAX_COGNITIVE {
				saw_sv_cog = true
			}
			if d.code == lint_core.DIAG_X_LINT_COMPLEXITY_MAX_NESTING {
				saw_sv_nst = true
			}
		}
		testing.expect(t, saw_sv_cog && saw_sv_nst, "Svelte <script> must emit complexity diagnostics")

		astro_src :=
			"---\n" +
			"const ok = true;\n" +
			"let label = 'a';\n" +
			"if (ok) { if (label.length > 0) { label = 'b'; } }\n" +
			"---\n" +
			"<div>{label}</div>\n"
		bag_as: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag_as, {}, alloc), mem.Allocator_Error.None)
		defer diag.bag_destroy(&bag_as)
		_ = lint_file_source(astro_src, "src/Page.astro", .Astro, opts, nil, &bag_as, nil, alloc)
		saw_as_cog := false
		saw_as_nst := false
		for d in bag_as.items {
			if d.code == lint_core.DIAG_X_LINT_COMPLEXITY_MAX_COGNITIVE {
				saw_as_cog = true
			}
			if d.code == lint_core.DIAG_X_LINT_COMPLEXITY_MAX_NESTING {
				saw_as_nst = true
			}
		}
		testing.expect(t, saw_as_cog && saw_as_nst, "Astro frontmatter top-level statements must emit complexity diagnostics")
	}
}

@(test)
test_complexity_hardening_suppressions_and_bdd_production :: proc(t: ^testing.T) {
	alloc := context.allocator

	opts := default_file_lint_options()
	opts.parts = {.Rules}
	opts.complexity = {cognitive_warn = 3, cognitive_error = 10, nesting_warn = 2, nesting_error = 5}

	// 1. P1-6: `// mimir-lint-disable-next-line` above decorated method must suppress cleanly without X12999!
	{
		src :=
			"declare function memoize(): MethodDecorator;\n" +
			"export class Service {\n" +
			"  // mimir-lint-disable-next-line complexity/max-cognitive, complexity/max-nesting -- memoized handler\n" +
			"  @memoize()\n" +
			"  handle(a: boolean, b: boolean): number {\n" +
			"    if (a) {\n" +
			"      if (b) { return 1; }\n" +
			"    }\n" +
			"    return 0;\n" +
			"  }\n" +
			"}\n"
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, alloc), mem.Allocator_Error.None)
		defer diag.bag_destroy(&bag)
		_ = lint_file_source(src, "src/decorated.ts", .TS, opts, nil, &bag, nil, alloc)
		for d in bag.items {
			testing.expect(t, d.code != lint_core.DIAG_X_LINT_COMPLEXITY_MAX_COGNITIVE, "decorated method X13501 must be suppressed")
			testing.expect(t, d.code != lint_core.DIAG_X_LINT_COMPLEXITY_MAX_NESTING, "decorated method X13502 must be suppressed")
			testing.expect(t, d.code != lint_core.DIAG_X_LINT_UNUSED_SUPPRESSION, "decorated method suppression must not emit X12999")
		}
	}

	// 2. P1-6: `// mimir-lint-disable-next-line` above multiline `export async function\n  foo()` must suppress without X12999!
	{
		src :=
			"// mimir-lint-disable-next-line complexity/max-cognitive, complexity/max-nesting -- async pipeline\n" +
			"export async function\n" +
			"  foo(a: boolean, b: boolean): Promise<number> {\n" +
			"  if (a) {\n" +
			"    if (b) { return 1; }\n" +
			"  }\n" +
			"  return 0;\n" +
			"}\n"
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, alloc), mem.Allocator_Error.None)
		defer diag.bag_destroy(&bag)
		_ = lint_file_source(src, "src/multiline.ts", .TS, opts, nil, &bag, nil, alloc)
		for d in bag.items {
			testing.expect(t, d.code != lint_core.DIAG_X_LINT_COMPLEXITY_MAX_COGNITIVE, "multiline header X13501 must be suppressed")
			testing.expect(t, d.code != lint_core.DIAG_X_LINT_COMPLEXITY_MAX_NESTING, "multiline header X13502 must be suppressed")
			testing.expect(t, d.code != lint_core.DIAG_X_LINT_UNUSED_SUPPRESSION, "multiline header suppression must not emit X12999")
		}
	}

	// 3. P1-6: Expression-only top-level complexity after `import` statements anchors on the complex statement, NOT `import`!
	{
		src_unsup :=
			"import { a, b, c } from './flags';\n" +
			"type Mode = number;\n" +
			"export const mode: Mode = a ? (b ? (c ? 1 : 2) : 3) : 4;\n"
		bag_u: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag_u, {}, alloc), mem.Allocator_Error.None)
		defer diag.bag_destroy(&bag_u)
		_ = lint_file_source(src_unsup, "src/expr_top.ts", .TS, opts, nil, &bag_u, nil, alloc)
		saw_cog := false
		for d in bag_u.items {
			if d.code == lint_core.DIAG_X_LINT_COMPLEXITY_MAX_COGNITIVE {
				saw_cog = true
			}
		}
		testing.expect(t, saw_cog, "expression-only top-level ternary chain must trigger X13501")

		src_sup :=
			"import { a, b, c } from './flags';\n" +
			"type Mode = number;\n" +
			"// mimir-lint-disable-next-line complexity/max-cognitive -- dispatch expression\n" +
			"export const mode: Mode = a ? (b ? (c ? 1 : 2) : 3) : 4;\n"
		bag_s: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag_s, {}, alloc), mem.Allocator_Error.None)
		defer diag.bag_destroy(&bag_s)
		_ = lint_file_source(src_sup, "src/expr_top.ts", .TS, opts, nil, &bag_s, nil, alloc)
		for d in bag_s.items {
			testing.expect(t, d.code != lint_core.DIAG_X_LINT_COMPLEXITY_MAX_COGNITIVE, "top-level expr X13501 must be suppressed")
			testing.expect(t, d.code != lint_core.DIAG_X_LINT_UNUSED_SUPPRESSION, "top-level expr suppression must not emit X12999")
		}
	}

	// 4. P1-2: End-to-end BDD `describe.skipIf(...)` in test file (0 FP) vs `context(...)` in `src/server.ts` (caught!).
	{
		bdd_opts := opts
		bdd_opts.complexity = {cognitive_warn = 5, cognitive_error = 10, nesting_warn = 3, nesting_error = 5}

		test_src :=
			"declare const describe: any;\n" +
			"declare const it: any;\n" +
			"declare const isCI: boolean;\n" +
			"describe.skipIf(isCI)('suite', () => {\n" +
			"  it('a', () => { const x = 1; if (x > 0) { if (x < 2) { return 1; } } return 0; });\n" +
			"  it('b', () => { const y = 1; if (y > 0) { if (y < 2) { return 2; } } return 0; });\n" +
			"});\n"
		bag_t: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag_t, {}, alloc), mem.Allocator_Error.None)
		defer diag.bag_destroy(&bag_t)
		_ = lint_file_source(test_src, "src/server.test.ts", .TS, bdd_opts, nil, &bag_t, nil, alloc)
		for d in bag_t.items {
			testing.expect(t, d.code != lint_core.DIAG_X_LINT_COMPLEXITY_MAX_COGNITIVE, "describe.skipIf in test file must not emit X13501")
			testing.expect(t, d.code != lint_core.DIAG_X_LINT_COMPLEXITY_MAX_NESTING, "describe.skipIf in test file must not emit X13502")
		}

		prod_src :=
			"declare function context(name: string, fn: (a: boolean, b: boolean, c: boolean) => number): void;\n" +
			"context('req', (a, b, c) => {\n" +
			"  if (a) { if (b) { if (c) { return 1; } } }\n" +
			"  return 0;\n" +
			"});\n"
		bag_p: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag_p, {}, alloc), mem.Allocator_Error.None)
		defer diag.bag_destroy(&bag_p)
		_ = lint_file_source(prod_src, "src/server.ts", .TS, bdd_opts, nil, &bag_p, nil, alloc)
		saw_p_cog := false
		saw_p_nst := false
		for d in bag_p.items {
			if d.code == lint_core.DIAG_X_LINT_COMPLEXITY_MAX_COGNITIVE {
				saw_p_cog = true
			}
			if d.code == lint_core.DIAG_X_LINT_COMPLEXITY_MAX_NESTING {
				saw_p_nst = true
			}
		}
		testing.expect(t, saw_p_cog && saw_p_nst, "non-test src/server.ts context() callback must emit X13501 and X13502")
	}
}

@(test)
test_type_aware_lint_astro_prelude_gating :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-lint-astro-gate-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// Non-Astro TS project with `use_astro = true` (default) and Vite-style eager ImportMeta.glob in env.d.ts:
	// `meta.glob("./*.txt", { eager: true })` returns synchronous `Record<string, string>`, NOT a Promise,
	// so `ts/await-thenable` must flag awaiting an eager result without ASTRO_PRELUDE_DTS shadowing!
	pkg_p := _write_file(t, tmp_root, {"package.json"}, `{"name":"vite-lint-test","devDependencies":{"vite":"^6.0.0"}}` + "\n", alloc)
	defer delete(pkg_p, alloc)
	tc_p := _write_file(t, tmp_root, {"tsconfig.json"}, `{"compilerOptions":{"strict":true},"include":["src"]}` + "\n", alloc)
	defer delete(tc_p, alloc)
	env_p := _write_file(t, tmp_root, {"src", "env.d.ts"}, `interface ViteGlob {
  <T = unknown>(pattern: string, options: { eager: true }): Record<string, T>;
}
interface ImportMeta {
  readonly glob: ViteGlob;
}
`, alloc)
	defer delete(env_p, alloc)
	main_abs := _write_file(t, tmp_root, {"src", "main.ts"}, `/// <reference path="./env.d.ts" />
declare const meta: ImportMeta;
export async function run(): Promise<string> {
  const mods = meta.glob<string>("./*.txt", { eager: true });
  return await mods["./a.txt"];
}
`, alloc)
	defer delete(main_abs, alloc)

	fopts := default_file_lint_options()
	fopts.parts = {.Type_Aware}

	targets := [1]Workspace_Target{
		{
			abs_path = main_abs,
			rel_path = "src/main.ts",
			dialect  = .TS,
			opts     = fopts,
		},
	}

	res := lint_workspace(Workspace_Lint_Options{
		targets      = targets[:],
		project_root = tmp_root,
		parts        = {.Type_Aware},
		threads      = 1,
		use_astro    = true,
	}, alloc)
	defer workspace_lint_result_destroy(&res)

	testing.expect_value(t, len(res.files), 1)
	saw_await_thenable := false
	for d in res.files[0].diags.items {
		if d.code == lint_core.DIAG_X_LINT_TS_AWAIT_THENABLE {
			saw_await_thenable = true
		}
	}
	testing.expect(t, saw_await_thenable, "eager Vite ImportMeta.glob result is string (non-thenable), so ts/await-thenable must fire without ASTRO_PRELUDE_DTS shadowing")
}

@(test)
test_bug4_svelte_and_astro_top_level_no_unused_vars :: proc(t: ^testing.T) {
	alloc := context.allocator
	scratch: arena.Arena
	testing.expect_value(t, arena.init(&scratch, {mode = .Growing_VM}), nil)
	defer arena.destroy(&scratch)

	opts := default_file_lint_options()
	opts.parts = {.Rules}
	for id in lint_core.Rule_Id {
		opts.rules.severities[id] = .Off
	}
	opts.rules.severities[.No_Unused_Vars] = .Warning

	// 1. Svelte `<script>`: flags genuinely unused top-level import/var/const/function,
	//    while respecting template expressions, components, directives, `$store`, `export let`, and `$$Props`.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		svelte_src := `<script lang="ts">
  import { unusedImport } from "svelte";
  import Card from "./Card.svelte";
  import * as Icons from "./icons";
  import { fade } from "svelte/transition";
  import { countStore } from "./stores";

  interface $$Props { id?: string; }
  export let legacyProp = "old";
  let unusedVar = 42;
  const unusedConst = 99;
  let boundVal = "";
  let active = true;
  function tooltip(_node: HTMLElement) {}
  function unusedHelper(unusedParam: number): number {
    const innerUnused = 7;
    return 1;
  }
</script>
<Card>
  <Icons.Check />
  <div use:tooltip transition:fade class:active>{legacyProp} {$countStore}</div>
  <input bind:value={boundVal} />
</Card>
`
		se := lint_file_source(svelte_src, "Bug4.svelte", .Svelte, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		// Exact 6 unused bindings: unusedImport, unusedVar, unusedConst, unusedHelper, unusedParam, innerUnused.
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 6)
	}

	// 2. Astro frontmatter: flags unused top-level imports/consts/functions (even if a client `<script>`
	//    body happens to mention the same identifier!), while respecting template markup, components,
	//    `define:vars`, `interface Props`, and `export const prerender`.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)
		astro_src := `---
import { unusedNav } from "../lib/navigation";
import Card from "../components/Card.astro";

interface Props {
  title: string;
}
export const prerender = true;

const unusedTopConst = 123;
const onlyInClientScript = "not-shared-with-client";
const sharedViaDefineVars = 7;
function helper(): number {
  const unusedInsideFn = 42;
  return 1;
}
const usedConst = helper();
const { title } = Astro.props;
---

<Card {title}><p>{usedConst}</p></Card>
<script define:vars={{ sharedViaDefineVars }}>
  console.log(sharedViaDefineVars);
</script>
<script>
  const onlyInClientScript = "client-local";
  console.log(onlyInClientScript);
</script>
`
		se := lint_file_source(astro_src, "Bug4.astro", .Astro, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		// Exact 4 unused bindings: unusedNav, unusedTopConst, onlyInClientScript, unusedInsideFn.
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 4)
	}
}

// Regression test for P1-0: `_run_type_aware_pass` must discover and include workspace/tsconfig
// ambient `.d.ts` files (`src/env.d.ts`) into `program_load_files` without running lint rules on
// `.d.ts` files themselves, so `declare namespace JSX` and `declare const` work identically to `mimir check`.
@(test)
test_p1_0_ambient_dts_discovered_in_type_aware_lint :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_root, mk_err := os.make_directory_temp("", "mimir-lint-dts-*", alloc)
	testing.expect_value(t, mk_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	src_dir, sd_err := os.join_path({tmp_root, "src"}, alloc)
	testing.expect_value(t, sd_err, nil)
	defer delete(src_dir, alloc)
	testing.expect_value(t, os.make_directory(src_dir), nil)

	tsconfig_abs, ts_err := os.join_path({tmp_root, "tsconfig.json"}, alloc)
	testing.expect_value(t, ts_err, nil)
	defer delete(tsconfig_abs, alloc)

	env_dts_abs, env_err := os.join_path({src_dir, "env.d.ts"}, alloc)
	testing.expect_value(t, env_err, nil)
	defer delete(env_dts_abs, alloc)

	app_tsx_abs, app_err := os.join_path({src_dir, "App.tsx"}, alloc)
	testing.expect_value(t, app_err, nil)
	defer delete(app_tsx_abs, alloc)

	tsconfig_src := `{
  "compilerOptions": {
    "strict": true,
    "jsx": "preserve"
  },
  "include": ["src"]
}
`
	env_dts_src := `declare namespace JSX {
	interface Element {}
	interface IntrinsicElements {
		button: { onClick?: () => void };
	}
}
declare const APP_COUNT: number;
`
	app_tsx_src := `export function App() {
	const count = APP_COUNT ?? 0;
	return <button onClick={async () => { await Promise.resolve(count); }} />;
}
`
	testing.expect_value(t, os.write_entire_file(tsconfig_abs, transmute([]u8)tsconfig_src), nil)
	testing.expect_value(t, os.write_entire_file(env_dts_abs, transmute([]u8)env_dts_src), nil)
	testing.expect_value(t, os.write_entire_file(app_tsx_abs, transmute([]u8)app_tsx_src), nil)

	file_opts := default_file_lint_options()
	file_opts.parts = {.Type_Aware}
	file_opts.rules = lint_core.default_rule_config()

	targets := [2]Workspace_Target{
		{
			abs_path = env_dts_abs,
			rel_path = "src/env.d.ts",
			dialect  = .D_TS,
			opts     = file_opts,
		},
		{
			abs_path = app_tsx_abs,
			rel_path = "src/App.tsx",
			dialect  = .TSX,
			opts     = file_opts,
		},
	}

	// 1. With tsconfig.json: `src/env.d.ts` is discovered via tsconfig; both X15004 (`APP_COUNT ?? 0`)
	//    and X15002 (`<button onClick={async () => ...}>`) fire on `App.tsx`, 0 diags on `env.d.ts`!
	{
		res := lint_workspace(
			Workspace_Lint_Options{
				targets       = targets[:],
				project_root  = tmp_root,
				tsconfig_path = tsconfig_abs,
				base_rules    = file_opts.rules,
				parts         = file_opts.parts,
				threads       = 1,
			},
			alloc,
		)
		defer workspace_lint_result_destroy(&res)

		testing.expect_value(t, res.io_errors, 0)
		testing.expect_value(t, len(res.files[0].diags.items), 0)
		testing.expect_value(t, _count_code(&res.files[1].diags, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 1)
		testing.expect_value(t, _count_code(&res.files[1].diags, lint_core.DIAG_X_LINT_TS_NO_MISUSED_PROMISES), 1)
	}

	// 2. Without tsconfig.json (workspace-walk fallback) AND targeting ONLY `src/App.tsx`:
	//    `src/env.d.ts` is still discovered under `project_root`!
	testing.expect_value(t, os.remove(tsconfig_abs), nil)
	{
		only_app := [1]Workspace_Target{targets[1]}
		res := lint_workspace(
			Workspace_Lint_Options{
				targets      = only_app[:],
				project_root = tmp_root,
				base_rules   = file_opts.rules,
				parts        = file_opts.parts,
				threads      = 1,
			},
			alloc,
		)
		defer workspace_lint_result_destroy(&res)

		testing.expect_value(t, res.io_errors, 0)
		testing.expect_value(t, _count_code(&res.files[0].diags, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 1)
		testing.expect_value(t, _count_code(&res.files[0].diags, lint_core.DIAG_X_LINT_TS_NO_MISUSED_PROMISES), 1)
	}
}

// =============================================================================
// Polyglot Root Regression Tests (P0-4, P0-5, P1-8)
// =============================================================================

@(test)
test_polyglot_single_frontend_type_aware_and_unused :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_root, mk_err := os.make_directory_temp("", "mimir-lint-polyglot-single-*", alloc)
	testing.expect_value(t, mk_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// Polyglot root: NO root package.json and NO root tsconfig.json — only apps/desktop/frontend/.
	pkg_json_p := _write_file(t, tmp_root, {"apps", "desktop", "frontend", "package.json"}, `{
  "name": "desktop-frontend",
  "private": true,
  "dependencies": {
    "react": "^18.3.0",
    "react-dom": "^18.3.0",
    "zod": "^3.23.0",
    "unused-fe-dep": "^1.0.0"
  },
  "devDependencies": {
    "vite": "^6.0.0",
    "@vitejs/plugin-react": "^4.3.0",
    "unused-fe-dev": "^1.0.0"
  }
}
`, alloc)
	defer delete(pkg_json_p, alloc)

	ts_cfg_p := _write_file(t, tmp_root, {"apps", "desktop", "frontend", "tsconfig.json"}, `{
  "compilerOptions": {
    "strict": true,
    "target": "ES2022",
    "jsx": "react-jsx",
    "paths": {
      "@/*": ["./src/*"]
    }
  },
  "include": ["src"]
}
`, alloc)
	defer delete(ts_cfg_p, alloc)

	env_dts_p := _write_file(t, tmp_root, {"apps", "desktop", "frontend", "src", "vite-env.d.ts"}, `declare namespace JSX {
	interface Element {}
	interface IntrinsicElements {
		div: { children?: unknown };
		button: { onClick?: () => void; children?: unknown };
	}
}
declare const FRONTEND_VER: number;
`, alloc)
	defer delete(env_dts_p, alloc)

	vite_cfg_p := _write_file(t, tmp_root, {"apps", "desktop", "frontend", "vite.config.ts"}, `import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";
export default defineConfig({ plugins: [react()] });
`, alloc)
	defer delete(vite_cfg_p, alloc)

	helper_p := _write_file(t, tmp_root, {"apps", "desktop", "frontend", "src", "lib", "schema.ts"}, `import { z } from "zod";
export const UserSchema = z.object({ name: z.string() });
export function formatVer(v: number): string {
	return String(v);
}
`, alloc)
	defer delete(helper_p, alloc)

	clean_tsx_p := _write_file(t, tmp_root, {"apps", "desktop", "frontend", "src", "CleanCard.tsx"}, `import { formatVer } from "@/lib/schema";
export function CleanCard(props: { label: string | undefined }) {
	const text = props.label ?? formatVer(FRONTEND_VER);
	const handleClick = (): void => {
		console.log(text);
	};
	return <button onClick={handleClick}>{text}</button>;
}
`, alloc)
	defer delete(clean_tsx_p, alloc)

	buggy_tsx_p := _write_file(t, tmp_root, {"apps", "desktop", "frontend", "src", "BuggyPanel.tsx"}, `export function BuggyPanel() {
	const redundant = FRONTEND_VER ?? 0;
	return <button onClick={async () => { await Promise.resolve(redundant); }}>go</button>;
}
`, alloc)
	defer delete(buggy_tsx_p, alloc)

	main_tsx_p := _write_file(t, tmp_root, {"apps", "desktop", "frontend", "src", "main.tsx"}, `import { createRoot } from "react-dom/client";
import { UserSchema } from "@/lib/schema";
import { CleanCard } from "@/CleanCard";
import { BuggyPanel } from "@/BuggyPanel";

console.log(UserSchema);
createRoot(document.getElementById("root")!).render(
	<div>
		<CleanCard label="ok" />
		<BuggyPanel />
	</div>,
);
`, alloc)
	defer delete(main_tsx_p, alloc)

	file_opts := default_file_lint_options()
	file_opts.parts = {.Type_Aware, .Unused}
	file_opts.rules = lint_core.default_rule_config()

	all_targets := [5]Workspace_Target{
		{abs_path = vite_cfg_p, rel_path = "apps/desktop/frontend/vite.config.ts", dialect = .TS, opts = file_opts},
		{abs_path = helper_p, rel_path = "apps/desktop/frontend/src/lib/schema.ts", dialect = .TS, opts = file_opts},
		{abs_path = clean_tsx_p, rel_path = "apps/desktop/frontend/src/CleanCard.tsx", dialect = .TSX, opts = file_opts},
		{abs_path = buggy_tsx_p, rel_path = "apps/desktop/frontend/src/BuggyPanel.tsx", dialect = .TSX, opts = file_opts},
		{abs_path = main_tsx_p, rel_path = "apps/desktop/frontend/src/main.tsx", dialect = .TSX, opts = file_opts},
	}

	// Case A: include = ["apps/desktop/frontend/**"]
	{
		inc_ign := [1]string{"\x01include:apps/desktop/frontend/**"}
		res := lint_workspace(
			Workspace_Lint_Options{
				targets      = all_targets[:],
				project_root = tmp_root,
				ignore       = inc_ign[:],
				base_rules   = file_opts.rules,
				parts        = file_opts.parts,
				threads      = 1,
			},
			alloc,
		)
		defer workspace_lint_result_destroy(&res)

		testing.expect_value(t, res.io_errors, 0)
		// CleanCard.tsx: 0 type-aware FPs, 0 unresolved imports, 0 unused file diags.
		testing.expect_value(t, len(res.files[2].diags.items), 0)
		// BuggyPanel.tsx: fires BOTH X15004 (FRONTEND_VER ?? 0) and X15002 (async onClick).
		testing.expect_value(t, _count_code(&res.files[3].diags, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 1)
		testing.expect_value(t, _count_code(&res.files[3].diags, lint_core.DIAG_X_LINT_TS_NO_MISUSED_PROMISES), 1)
		// main.tsx: @/* resolved cleanly (0 X17008), recognized as entry (0 X17001).
		testing.expect_value(t, _count_code(&res.files[4].diags, lint_core.DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS), 0)
		testing.expect_value(t, _count_code(&res.files[4].diags, lint_core.DIAG_X_LINT_UNUSED_FILES), 0)
		// vite.config.ts: recognized as entry (0 X17001).
		testing.expect_value(t, _count_code(&res.files[0].diags, lint_core.DIAG_X_LINT_UNUSED_FILES), 0)

		rendered := _render_workspace_diags(&res, alloc)
		defer delete(rendered, alloc)
		testing.expect(t, strings.contains(rendered, "unused-fe-dep"), "expected unused-fe-dep flagged in apps/desktop/frontend/package.json")
		testing.expect(t, strings.contains(rendered, "unused-fe-dev"), "expected unused-fe-dev flagged in apps/desktop/frontend/package.json")
		testing.expect(t, !strings.contains(rendered, "vite\""), "vite used in vite.config.ts must NOT be flagged")
		testing.expect(t, !strings.contains(rendered, "@vitejs/plugin-react"), "@vitejs/plugin-react used in vite.config.ts must NOT be flagged")
		testing.expect(t, !strings.contains(rendered, "\"zod\""), "zod used in schema.ts must NOT be flagged")
	}

	// Case B: narrowed include = ["apps/desktop/frontend/src/**"] (vite.config.ts NOT in targets!)
	{
		src_targets := all_targets[1:]
		inc_ign := [1]string{"\x01include:apps/desktop/frontend/src/**"}
		res := lint_workspace(
			Workspace_Lint_Options{
				targets      = src_targets,
				project_root = tmp_root,
				ignore       = inc_ign[:],
				base_rules   = file_opts.rules,
				parts        = file_opts.parts,
				threads      = 1,
			},
			alloc,
		)
		defer workspace_lint_result_destroy(&res)

		testing.expect_value(t, res.io_errors, 0)
		// CleanCard.tsx: 0 FPs.
		testing.expect_value(t, len(res.files[1].diags.items), 0)
		// BuggyPanel.tsx: fires real X15004 & X15002 via auto-discovered apps/desktop/frontend/tsconfig.json.
		testing.expect_value(t, _count_code(&res.files[2].diags, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 1)
		testing.expect_value(t, _count_code(&res.files[2].diags, lint_core.DIAG_X_LINT_TS_NO_MISUSED_PROMISES), 1)

		// Verify vite.config.ts was probed as a package config entry: vite & @vitejs/plugin-react credited,
		// while unused-fe-dep & unused-fe-dev are flagged in apps/desktop/frontend/package.json!
		found_unused_fe_dep := false
		found_unused_fe_dev := false
		found_vite := false
		found_plugin_react := false
		for &ef in res.extra_files {
			for &d in ef.diags.items {
				if d.code == lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES {
					switch d.found {
					case "unused-fe-dep":
						found_unused_fe_dep = true
					case "unused-fe-dev":
						found_unused_fe_dev = true
					case "vite":
						found_vite = true
					case "@vitejs/plugin-react":
						found_plugin_react = true
					}
				}
			}
		}
		testing.expect(t, found_unused_fe_dep, "expected X17004 for unused-fe-dep")
		testing.expect(t, found_unused_fe_dev, "expected X17004 for unused-fe-dev")
		testing.expect(t, !found_vite, "vite must be credited by depth-1 apps/desktop/frontend/vite.config.ts")
		testing.expect(t, !found_plugin_react, "@vitejs/plugin-react must be credited by depth-1 apps/desktop/frontend/vite.config.ts")
	}
}

@(test)
test_polyglot_two_frontends_partition_and_fix_convergence :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_root, mk_err := os.make_directory_temp("", "mimir-lint-polyglot-two-*", alloc)
	testing.expect_value(t, mk_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// Package 1: apps/desktop/frontend (React TSX with its own tsconfig + ambient env + zod used)
	p1_pkg := _write_file(t, tmp_root, {"apps", "desktop", "frontend", "package.json"}, `{
  "name": "desktop-fe",
  "dependencies": {
    "react": "^18.3.0",
    "zod": "^3.23.0"
  }
}
`, alloc)
	defer delete(p1_pkg, alloc)

	p1_ts := _write_file(t, tmp_root, {"apps", "desktop", "frontend", "tsconfig.json"}, `{
  "compilerOptions": {
    "strict": true,
    "target": "ES2022",
    "jsx": "react-jsx",
    "paths": { "@/*": ["./src/*"] }
  },
  "include": ["src"]
}
`, alloc)
	defer delete(p1_ts, alloc)

	p1_dts := _write_file(t, tmp_root, {"apps", "desktop", "frontend", "src", "env.d.ts"}, `declare namespace JSX {
	interface Element {}
	interface IntrinsicElements {
		button: { onClick?: () => void };
	}
}
declare const DESKTOP_ID: number;
`, alloc)
	defer delete(p1_dts, alloc)

	p1_main := _write_file(t, tmp_root, {"apps", "desktop", "frontend", "src", "main.tsx"}, `import { z } from "zod";
export const schema = z.string();
export async function renderDesktop() {
	const id = await DESKTOP_ID;
	return <button onClick={async () => { await Promise.resolve(id); }} />;
}
`, alloc)
	defer delete(p1_main, alloc)

	// Package 2: apps/web (pure Node TS with its own tsconfig + ambient env + zod UNUSED)
	p2_pkg := _write_file(t, tmp_root, {"apps", "web", "package.json"}, `{
  "name": "web-api",
  "dependencies": {
    "zod": "^3.23.0",
    "react": "^18.3.0"
  }
}
`, alloc)
	defer delete(p2_pkg, alloc)

	p2_ts := _write_file(t, tmp_root, {"apps", "web", "tsconfig.json"}, `{
  "compilerOptions": {
    "strict": true,
    "target": "ES2022"
  },
  "include": ["src"]
}
`, alloc)
	defer delete(p2_ts, alloc)

	p2_dts := _write_file(t, tmp_root, {"apps", "web", "src", "env.d.ts"}, `declare const WEB_PORT: number;
`, alloc)
	defer delete(p2_dts, alloc)

	p2_index := _write_file(t, tmp_root, {"apps", "web", "src", "index.ts"}, `export async function startWeb(): Promise<number> {
	const port = WEB_PORT ?? 3000;
	return await port;
}
`, alloc)
	defer delete(p2_index, alloc)

	file_opts := default_file_lint_options()
	file_opts.parts = {.Type_Aware, .Unused}
	file_opts.rules = lint_core.default_rule_config()

	targets := [2]Workspace_Target{
		{abs_path = p1_main, rel_path = "apps/desktop/frontend/src/main.tsx", dialect = .TSX, opts = file_opts},
		{abs_path = p2_index, rel_path = "apps/web/src/index.ts", dialect = .TS, opts = file_opts},
	}

	// 1. Check both groups partition cleanly (each sees its own ambient env + compilerOptions)
	//    AND `zod` + `react` in apps/web/package.json are flagged as unused (zero cross-package leakage!).
	{
		res := lint_workspace(
			Workspace_Lint_Options{
				targets      = targets[:],
				project_root = tmp_root,
				base_rules   = file_opts.rules,
				parts        = file_opts.parts,
				threads      = 1,
			},
			alloc,
		)
		defer workspace_lint_result_destroy(&res)

		testing.expect_value(t, res.io_errors, 0)
		// Group 1 (apps/desktop/frontend): X15003 (`await DESKTOP_ID`) + X15002 (`onClick={async ...}`)
		testing.expect_value(t, _count_code(&res.files[0].diags, lint_core.DIAG_X_LINT_TS_AWAIT_THENABLE), 1)
		testing.expect_value(t, _count_code(&res.files[0].diags, lint_core.DIAG_X_LINT_TS_NO_MISUSED_PROMISES), 1)
		// Group 2 (apps/web): X15004 (`WEB_PORT ?? 3000`) + X15003 (`await port`)
		testing.expect_value(t, _count_code(&res.files[1].diags, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 1)
		testing.expect_value(t, _count_code(&res.files[1].diags, lint_core.DIAG_X_LINT_TS_AWAIT_THENABLE), 1)

		web_zod_unused := false
		web_react_unused := false
		fe_zod_unused := false
		for &ef in res.extra_files {
			for &d in ef.diags.items {
				if d.code != lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES {
					continue
				}
				if strings.has_suffix(ef.rel_path, "apps/web/package.json") {
					if d.found == "zod" {
						web_zod_unused = true
					} else if d.found == "react" {
						web_react_unused = true
					}
				} else if strings.has_suffix(ef.rel_path, "apps/desktop/frontend/package.json") {
					if d.found == "zod" {
						fe_zod_unused = true
					}
				}
			}
		}
		testing.expect(t, web_zod_unused, "zod in apps/web/package.json must be flagged unused (no leakage from frontend)")
		testing.expect(t, web_react_unused, "react in apps/web/package.json must be flagged unused (no JSX leakage from frontend)")
		testing.expect(t, !fe_zod_unused, "zod in apps/desktop/frontend/package.json is used and must NOT be flagged")
	}

	// 2. Verify `--fix` converges cleanly across BOTH partitioned tsconfig groups in one run.
	{
		fix_opts := default_file_lint_options()
		fix_opts.parts = {.Type_Aware}
		fix_opts.rules = lint_core.default_rule_config()

		fix_targets := [2]Workspace_Target{
			{abs_path = p1_main, rel_path = "apps/desktop/frontend/src/main.tsx", dialect = .TSX, opts = fix_opts},
			{abs_path = p2_index, rel_path = "apps/web/src/index.ts", dialect = .TS, opts = fix_opts},
		}

		res := lint_workspace(
			Workspace_Lint_Options{
				targets      = fix_targets[:],
				project_root = tmp_root,
				base_rules   = fix_opts.rules,
				parts        = fix_opts.parts,
				fix_mode     = .Include_Suggestions,
				write_fixes  = true,
				threads      = 1,
			},
			alloc,
		)
		defer workspace_lint_result_destroy(&res)

		testing.expect_value(t, res.io_errors, 0)
		testing.expect(t, res.files[0].fixed, "expected ts/await-thenable fix in Group 1 (apps/desktop/frontend)")
		testing.expect(t, res.files[1].fixed, "expected ts/await-thenable fix in Group 2 (apps/web)")
		testing.expect_value(t, _count_code(&res.files[0].diags, lint_core.DIAG_X_LINT_TS_AWAIT_THENABLE), 0)
		testing.expect_value(t, _count_code(&res.files[1].diags, lint_core.DIAG_X_LINT_TS_AWAIT_THENABLE), 0)

		disk_p1, r1_err := os.read_entire_file(p1_main, alloc)
		testing.expect_value(t, r1_err, nil)
		defer delete(disk_p1, alloc)
		testing.expect(t, !strings.contains(string(disk_p1), "await DESKTOP_ID"), "expected fixed Group 1 file flushed to disk")

		disk_p2, r2_err := os.read_entire_file(p2_index, alloc)
		testing.expect_value(t, r2_err, nil)
		defer delete(disk_p2, alloc)
		testing.expect(t, !strings.contains(string(disk_p2), "await port"), "expected fixed Group 2 file flushed to disk")
	}
}

// =============================================================================
// Modern React 19 Lint Rules E2E Integration Tests (X14801..X14814)
// =============================================================================

@(test)
test_react_lint_e2e_tsx_jsx_ts_hooks_suppressions_and_overrides :: proc(t: ^testing.T) {
	alloc := context.allocator
	scratch: arena.Arena
	testing.expect_value(t, arena.init(&scratch, {mode = .Growing_VM}), nil)
	defer arena.destroy(&scratch)

	// 1. TSX component: fires hooks, jsx-key, duplicate-props, danger, void-dom, children-prop, unstable-defaults,
	//    and verifies `{/* mimir-lint-disable-next-line react/... */}` suppresses cleanly without X12999!
	{
		opts := default_file_lint_options()
		opts.parts = {.Rules}
		tsx_src :=
			"import { useState } from \"react\";\n" +
			"export function App({ items = [] }: { items?: string[] }): unknown {\n" +
			"  const [count, setCount] = useState(0);\n" +
			"  if (count > 0) {\n" +
			"    useState(1);\n" +
			"  }\n" +
			"  return (\n" +
			"    <div>\n" +
			"      {/* mimir-lint-disable-next-line react/jsx-no-duplicate-props -- intentional test */}\n" +
			"      <span id=\"a\" id=\"b\" />\n" +
			"      {items.map((x) => <li>{x}</li>)}\n" +
			"      <img src=\"x.png\">bad</img>\n" +
			"      <button onClick={() => setCount(count + 1)}>{count}</button>\n" +
			"    </div>\n" +
			"  );\n" +
			"}\n"

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)

		se := lint_file_source(tsx_src, "src/App.tsx", .TSX, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_RULES_OF_HOOKS), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_JSX_KEY), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_VOID_DOM_ELEMENTS_NO_CHILDREN), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_NO_UNSTABLE_DEFAULT_PROPS), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_JSX_NO_DUPLICATE_PROPS), 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_UNUSED_SUPPRESSION), 0)
	}

	// 2. JSX component (plain JS + JSX): catches react/no-children-prop & react/no-array-index-key.
	{
		opts := default_file_lint_options()
		opts.parts = {.Rules}
		jsx_src :=
			"export function List({ items }) {\n" +
			"  return (\n" +
			"    <div>\n" +
			"      <div children=\"bad\" />\n" +
			"      {items.map((item, i) => <span key={i}>{item}</span>)}\n" +
			"    </div>\n" +
			"  );\n" +
			"}\n"

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)

		se := lint_file_source(jsx_src, "src/List.jsx", .JSX, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_NO_CHILDREN_PROP), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_NO_ARRAY_INDEX_KEY), 1)
	}

	// 3. Pure `.ts` custom hook file runs React hook rules (`exhaustive-deps`, `no-set-state-in-effect`).
	{
		opts := default_file_lint_options()
		opts.parts = {.Rules}
		hook_ts :=
			"import { useState, useEffect } from \"react\";\n" +
			"export function useSyncValue(input: number): number {\n" +
			"  const [val, setVal] = useState(0);\n" +
			"  useEffect(() => {\n" +
			"    setVal(input);\n" +
			"  }, []);\n" +
			"  return val;\n" +
			"}\n"

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)

		se := lint_file_source(hook_ts, "src/useSyncValue.ts", .TS, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_EXHAUSTIVE_DEPS), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_NO_SET_STATE_IN_EFFECT), 1)
	}

	// 4. Non-React `.ts` file (Express `app.use()` + VueUse composable) produces ZERO React diagnostics.
	{
		opts := default_file_lint_options()
		opts.parts = {.Rules}
		non_react_ts :=
			"import { useStorage } from \"@vueuse/core\";\n" +
			"export function setup(app: { use: (fn: () => void) => void }): unknown {\n" +
			"  app.use(() => {});\n" +
			"  return useStorage(\"k\", 1);\n" +
			"}\n"

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
		defer diag.bag_destroy(&bag)

		se := lint_file_source(non_react_ts, "src/server.ts", .TS, opts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, se, 0)
		for &d in bag.items {
			code := u16(d.code)
			testing.expect(t, code < 14801 || code > 14814, "non-React .ts must emit zero React diagnostics")
		}
	}

	// 5. `"react/*"` config override turns off all React rules cleanly.
	{
		raw_cfg := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 1

[lint]
type_aware = false
typos = false
unused = false
entry_points = []
ignore_words = []
plugins = []
warnings_as_errors = false

[lint.rules]
"react/*" = "off"
`
		cfg, st := config.parse_and_validate_bytes("mimir.toml", transmute([]u8)raw_cfg, alloc)
		defer config.config_destroy(&cfg)
		testing.expect_value(t, st, config.Load_Status.Ok)

		val_bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&val_bag, {}, alloc), .None)
		defer diag.bag_destroy(&val_bag)
		testing.expect(t, validate_config_rules(&cfg, &val_bag))
		testing.expect_value(t, len(val_bag.items), 0)

		base_rules := base_rule_config_from_config(&cfg)
		testing.expect_value(t, lint_core.rule_severity(&base_rules, .React_Rules_Of_Hooks), lint_core.Rule_Severity.Off)
		testing.expect_value(t, lint_core.rule_severity(&base_rules, .React_No_Leaked_Conditional_Rendering), lint_core.Rule_Severity.Off)
		testing.expect_value(t, lint_core.rule_severity(&base_rules, .React_No_Children_Prop), lint_core.Rule_Severity.Off)

		fopts := resolve_file_options(&cfg, &base_rules, "src/App.tsx", {.Rules})
		bad_tsx := "export function App({ items }: { items: string[] }): unknown { return <div>{items.map((x) => <li>{x}</li>)}</div>; }\n"
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, alloc), .None)
		defer diag.bag_destroy(&bag)
		_ = lint_file_source(bad_tsx, "src/App.tsx", .TSX, fopts, nil, &bag, &scratch, alloc)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_JSX_KEY), 0)
	}
}
