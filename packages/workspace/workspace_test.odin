#+vet explicit-allocators
package mimir_workspace

import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// =============================================================================
// Dialect Classification Tests
// =============================================================================

@(test)
test_classify_path_all_dialects :: proc(t: ^testing.T) {
	Case :: struct {
		path: string,
		kind: File_Kind,
	}

	cases := []Case{
		{"index.js", .JS},
		{"src/app.mjs", .MJS},
		{"src/app.cjs", .CJS},
		{"src/App.jsx", .JSX},
		{"src/app.ts", .TS},
		{"src/app.mts", .MTS},
		{"src/app.cts", .CTS},
		{"src/App.tsx", .TSX},
		{"types/global.d.ts", .D_TS},
		{"types/mod.d.mts", .D_TS},
		{"types/cjs.d.cts", .D_TS},
		{"src/state.svelte.ts", .TS},
		{"src/state.svelte.js", .JS},
		{"src/routes/+page.svelte", .Svelte},
		{"src/pages/index.astro", .Astro},
		{"styles/main.css", .CSS},
		{"public/index.html", .HTML},
		{"public/legacy.htm", .HTML},
		{"package.json", .JSON},
		{"tsconfig.jsonc", .JSONC},
		{"ci.yaml", .YAML},
		{"ci.yml", .YAML},
		{"feed.xml", .XML},
		{"README.md", .MD},
		{"docs/guide.markdown", .MD},
		{"Cargo.toml", .TOML},
		// Case-insensitive ASCII matching.
		{"SRC/INDEX.JS", .JS},
		{"SRC/APP.TSX", .TSX},
		{"TYPES/API.D.TS", .D_TS},
		{"TYPES/API.D.MTS", .D_TS},
		{"TYPES/API.D.CTS", .D_TS},
		{"App.SvElTe", .Svelte},
		{"Page.AsTrO", .Astro},
		{"CONFIG.JSONC", .JSONC},
		{"DATA.YaMl", .YAML},
		{"DOC.MARKDOWN", .MD},
		// Windows backslash separator.
		{"src\\components\\Button.TSX", .TSX},
		// Dotfiles and edge cases.
		{"", .Unknown},
		{"Makefile", .Unknown},
		{"dir.ts/README", .Unknown},
		{"foo.", .Unknown},
		{".gitignore", .Unknown},
		{".ts", .Unknown},
		{".js", .Unknown},
		{".d.ts", .Unknown},
		{".eslintrc.json", .JSON},
		{".hidden.d.ts", .D_TS},
		{"archive.tar.gz", .Unknown},
	}

	for c in cases {
		testing.expect_value(t, classify_path(c.path), c.kind)
	}
}

@(test)
test_file_kind_name_and_check_source :: proc(t: ^testing.T) {
	testing.expect_value(t, file_kind_name(.Unknown), "unknown")
	testing.expect_value(t, file_kind_name(.JS), "js")
	testing.expect_value(t, file_kind_name(.MJS), "mjs")
	testing.expect_value(t, file_kind_name(.CJS), "cjs")
	testing.expect_value(t, file_kind_name(.JSX), "jsx")
	testing.expect_value(t, file_kind_name(.TS), "ts")
	testing.expect_value(t, file_kind_name(.MTS), "mts")
	testing.expect_value(t, file_kind_name(.CTS), "cts")
	testing.expect_value(t, file_kind_name(.TSX), "tsx")
	testing.expect_value(t, file_kind_name(.D_TS), "d.ts")
	testing.expect_value(t, file_kind_name(.Svelte), "svelte")
	testing.expect_value(t, file_kind_name(.Astro), "astro")
	testing.expect_value(t, file_kind_name(.CSS), "css")
	testing.expect_value(t, file_kind_name(.HTML), "html")
	testing.expect_value(t, file_kind_name(.JSON), "json")
	testing.expect_value(t, file_kind_name(.JSONC), "jsonc")
	testing.expect_value(t, file_kind_name(.YAML), "yaml")
	testing.expect_value(t, file_kind_name(.XML), "xml")
	testing.expect_value(t, file_kind_name(.MD), "md")
	testing.expect_value(t, file_kind_name(.TOML), "toml")

	// Check sources: JS/MJS/CJS/JSX/TS/MTS/CTS/TSX/D_TS/Svelte/Astro.
	check_true := []File_Kind{.JS, .MJS, .CJS, .JSX, .TS, .MTS, .CTS, .TSX, .D_TS, .Svelte, .Astro}
	for k in check_true {
		testing.expect(t, file_kind_is_check_source(k), "expected check source")
	}

	check_false := []File_Kind{.Unknown, .CSS, .HTML, .JSON, .JSONC, .YAML, .XML, .MD, .TOML}
	for k in check_false {
		testing.expect(t, !file_kind_is_check_source(k), "expected non-check source")
	}
}

// =============================================================================
// Glob Validation, Matching, ReDoS & Glob_Set Tests
// =============================================================================

@(test)
test_validate_glob :: proc(t: ^testing.T) {
	valid_patterns := []string{
		"src/**",
		"**/*.test.ts",
		"*.svelte",
		"dist/**",
		"src/*.{ts,tsx,js,jsx}",
		"src/{a,b/{c,d}}/*.{ts,tsx}",
		"foo{,.test}.ts",
		"[a-z0-9_-].ts",
		"[!0-9]*.js",
		"[^a-f]?.ts",
		"[-a].ts",
		"[a-].ts",
		"a,b.ts",
		"src/\\[id\\]/+page.svelte",
		"{a,{b,{c,{d,e}}}}", // depth == 4 (at limit)
		"{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}", // 2^6 == 64 (at limit)
	}
	for pat in valid_patterns {
		ok, reason := validate_glob(pat)
		testing.expectf(t, ok, "expected valid glob '%s', got reason: %s", pat, reason)
	}

	invalid_patterns := []string{
		"",
		"src/\x00.ts",
		"[a\x00z]",
		"src/[abc.ts",
		"[",
		"[!",
		"[]",
		"[!]",
		"[^]",
		"[z-a]",
		"[9-0]",
		"{ts,tsx",
		"src/{a,{b,c}",
		"ts,tsx}",
		"{a,b}}",
		"{a,{b,{c,{d,{e,f}}}}}", // depth 5 > 4
		"{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}", // 128 > 64
		"trailing\\",
	}
	for pat in invalid_patterns {
		ok, reason := validate_glob(pat)
		testing.expectf(t, !ok, "expected invalid glob '%s' to be rejected", pat)
		testing.expect(t, len(reason) > 0, "expected non-empty rejection reason")
	}
}

@(test)
test_glob_match_features :: proc(t: ^testing.T) {
	// Single-segment `*` and `?`.
	testing.expect(t, glob_match("*.svelte", "App.svelte"))
	testing.expect(t, !glob_match("*.svelte", "src/App.svelte"))
	testing.expect(t, glob_match("a?c.ts", "abc.ts"))
	testing.expect(t, !glob_match("a?c.ts", "ac.ts"))
	testing.expect(t, !glob_match("a?c.ts", "abbc.ts"))

	// `**` across 0, 1, and many segments (anchored vs unanchored).
	testing.expect(t, glob_match("src/**", "src/a.ts"))
	testing.expect(t, glob_match("src/**", "src/a/b/c.ts"))
	testing.expect(t, !glob_match("src/**", "other/src/a.ts"))

	testing.expect(t, glob_match("**/*.test.ts", "app.test.ts"))
	testing.expect(t, glob_match("**/*.test.ts", "src/app.test.ts"))
	testing.expect(t, glob_match("**/*.test.ts", "a/b/c/app.test.ts"))
	testing.expect(t, !glob_match("**/*.test.ts", "src/app.ts"))

	testing.expect(t, glob_match("**/node_modules/**", "node_modules/pkg/index.js"))
	testing.expect(t, glob_match("**/node_modules/**", "packages/web/node_modules/pkg/index.js"))
	testing.expect(t, !glob_match("**/node_modules/**", "packages/web/src/index.js"))

	// Character classes `[abc]`, `[a-z]`, `[!a-z]`, `[^0-9]`, literal hyphens.
	testing.expect(t, glob_match("file[0-9].ts", "file7.ts"))
	testing.expect(t, !glob_match("file[0-9].ts", "filea.ts"))
	testing.expect(t, glob_match("file[!a-z].ts", "file9.ts"))
	testing.expect(t, !glob_match("file[!a-z].ts", "filem.ts"))
	testing.expect(t, glob_match("file[^0-9].ts", "filex.ts"))
	testing.expect(t, !glob_match("file[^0-9].ts", "file0.ts"))
	testing.expect(t, glob_match("[a-z0-9_-].ts", "-.ts"))
	testing.expect(t, glob_match("[-a].ts", "-.ts"))

	// Escaped literal brackets (SvelteKit routes).
	testing.expect(t, glob_match("src/routes/\\[id\\]/+page.svelte", "src/routes/[id]/+page.svelte"))
	testing.expect(t, !glob_match("src/routes/\\[id\\]/+page.svelte", "src/routes/i/+page.svelte"))

	// Brace alternation `{a,b}`, empty alt, nested braces.
	testing.expect(t, glob_match("src/*.{ts,tsx}", "src/app.ts"))
	testing.expect(t, glob_match("src/*.{ts,tsx}", "src/App.tsx"))
	testing.expect(t, !glob_match("src/*.{ts,tsx}", "src/app.js"))

	testing.expect(t, glob_match("foo{,.test}.ts", "foo.ts"))
	testing.expect(t, glob_match("foo{,.test}.ts", "foo.test.ts"))
	testing.expect(t, !glob_match("foo{,.test}.ts", "foo.spec.ts"))

	testing.expect(t, glob_match("src/{a,b/{c,d}}/*.{ts,tsx}", "src/a/x.ts"))
	testing.expect(t, glob_match("src/{a,b/{c,d}}/*.{ts,tsx}", "src/b/c/y.tsx"))
	testing.expect(t, glob_match("src/{a,b/{c,d}}/*.{ts,tsx}", "src/b/d/z.ts"))
	testing.expect(t, !glob_match("src/{a,b/{c,d}}/*.{ts,tsx}", "src/b/e/z.ts"))

	// Invalid patterns fail closed.
	testing.expect(t, !glob_match("[unclosed", "a"))
	testing.expect(t, !glob_match("", "a"))
}

@(test)
test_glob_redos_resistance :: proc(t: ^testing.T) {
	// Classic ReDoS stress: 1000 'a's against "*a*a*a*a*a*a*a*a*a*a*b".
	a_buf: [1000]u8
	for i in 0 ..< len(a_buf) {
		a_buf[i] = 'a'
	}
	thousand_as := string(a_buf[:])

	start := time.tick_now()
	matched := glob_match("*a*a*a*a*a*a*a*a*a*a*b", thousand_as)
	elapsed := time.tick_since(start)

	testing.expect(t, !matched, "adversarial ReDoS string must not match")
	testing.expect(t, elapsed < 50 * time.Millisecond, "glob_match took too long (suspected backtracking)")

	// Segment-level `**` stress: 128 "a" segments against "**/a/**/a/**/a/**/a/**/b".
	seg_b := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&seg_b)
	for i in 0 ..< 128 {
		if i > 0 {
			strings.write_byte(&seg_b, '/')
		}
		strings.write_byte(&seg_b, 'a')
	}
	deep_as := strings.to_string(seg_b)

	start2 := time.tick_now()
	matched2 := glob_match("**/a/**/a/**/a/**/a/**/b", deep_as)
	elapsed2 := time.tick_since(start2)

	testing.expect(t, !matched2, "adversarial segment ReDoS path must not match")
	testing.expect(t, elapsed2 < 50 * time.Millisecond, "segment glob_match took too long")
}

@(test)
test_glob_set_and_pruning :: proc(t: ^testing.T) {
	// Invalid glob rejected with zero leaks.
	bad_gs, bad_ok := glob_set_init([]string{"src/**", "[bad"}, context.allocator)
	testing.expect(t, !bad_ok)
	glob_set_destroy(&bad_gs)

	gs, ok := glob_set_init(
		[]string{
			"node_modules/**",
			"**/dist/**",
			".git/**",
			"coverage/**/*",
			"build/",
			"vendor",
			"out/*",
			"**/*.test.{ts,tsx}",
		},
		context.allocator,
	)
	testing.expect(t, ok)
	defer glob_set_destroy(&gs)

	// Directory pruning checks.
	testing.expect(t, glob_set_can_prune_dir(&gs, "node_modules"))
	testing.expect(t, glob_set_can_prune_dir(&gs, "dist"))
	testing.expect(t, glob_set_can_prune_dir(&gs, "packages/app/dist"))
	testing.expect(t, glob_set_can_prune_dir(&gs, ".git"))
	testing.expect(t, glob_set_can_prune_dir(&gs, "coverage"))
	testing.expect(t, glob_set_can_prune_dir(&gs, "build"))
	testing.expect(t, glob_set_can_prune_dir(&gs, "vendor"))

	// Must NOT prune directories that only match specific files or shallow children.
	testing.expect(t, !glob_set_can_prune_dir(&gs, "src"))
	testing.expect(t, !glob_set_can_prune_dir(&gs, "out"))
	testing.expect(t, !glob_set_can_prune_dir(&gs, "packages/app/src"))

	// `dir_only` semantics (`build/`).
	testing.expect(t, glob_set_matches(&gs, "build", true))
	testing.expect(t, !glob_set_matches(&gs, "build", false))
	testing.expect(t, glob_set_matches(&gs, "build/index.js", false))

	// Brace-expanded file pattern (`**/*.test.{ts,tsx}`) and nested+sequential braces.
	testing.expect(t, glob_set_matches(&gs, "src/app.test.ts", false))
	testing.expect(t, glob_set_matches(&gs, "src/App.test.tsx", false))
	testing.expect(t, !glob_set_matches(&gs, "src/app.ts", false))

	nested_gs, nested_ok := glob_set_init([]string{"src/{a,b/{c,d}}/*.{ts,tsx}"}, context.allocator)
	testing.expect(t, nested_ok)
	defer glob_set_destroy(&nested_gs)
	testing.expect(t, glob_set_matches(&nested_gs, "src/a/x.ts", false))
	testing.expect(t, glob_set_matches(&nested_gs, "src/b/c/y.tsx", false))
	testing.expect(t, glob_set_matches(&nested_gs, "src/b/d/z.ts", false))
	testing.expect(t, !glob_set_matches(&nested_gs, "src/b/e/z.ts", false))
}

// =============================================================================
// Gitignore Tests
// =============================================================================

@(test)
test_gitignore_rules_and_nesting :: proc(t: ^testing.T) {
	m, ok := gitignore_matcher_init(context.allocator)
	testing.expect(t, ok)
	defer gitignore_matcher_destroy(&m)

	root_gi := "\xef\xbb\xbf# Comment line\r\n" +
		"\r\n" +
		"*.log   \r\n" +
		"!important.log\n" +
		"build/\n" +
		"/root.txt\n" +
		"\\#hash.txt\n" +
		"\\!bang.txt\n" +
		"space\\   \n" +
		"*.gen.ts\n"

	testing.expect(t, gitignore_push_level(&m, "", root_gi))

	// Negation.
	testing.expect(t, gitignore_is_ignored(&m, "debug.log", false))
	testing.expect(t, gitignore_is_ignored(&m, "sub/debug.log", false))
	testing.expect(t, !gitignore_is_ignored(&m, "important.log", false))
	testing.expect(t, !gitignore_is_ignored(&m, "sub/important.log", false))

	// Dir-only `build/`.
	testing.expect(t, gitignore_is_ignored(&m, "build", true))
	testing.expect(t, !gitignore_is_ignored(&m, "build", false))
	testing.expect(t, gitignore_is_ignored(&m, "build/out.js", false))
	testing.expect(t, gitignore_is_ignored(&m, "packages/a/build", true))
	testing.expect(t, gitignore_is_ignored(&m, "packages/a/build/out.js", false))

	// Anchored `/root.txt`.
	testing.expect(t, gitignore_is_ignored(&m, "root.txt", false))
	testing.expect(t, !gitignore_is_ignored(&m, "sub/root.txt", false))

	// Escaped `#`, `!`, and trailing space.
	testing.expect(t, gitignore_is_ignored(&m, "#hash.txt", false))
	testing.expect(t, gitignore_is_ignored(&m, "!bang.txt", false))
	testing.expect(t, gitignore_is_ignored(&m, "space ", false))
	testing.expect(t, !gitignore_is_ignored(&m, "space", false))

	// Nested `.gitignore` overriding parent rule inside `src/`.
	testing.expect(t, gitignore_is_ignored(&m, "src/schema.gen.ts", false))
	testing.expect(t, gitignore_push_level(&m, "src", "!schema.gen.ts\nlocal.tmp\n"))
	testing.expect(t, !gitignore_is_ignored(&m, "src/schema.gen.ts", false))
	testing.expect(t, gitignore_is_ignored(&m, "src/other.gen.ts", false))
	testing.expect(t, gitignore_is_ignored(&m, "src/local.tmp", false))
	// Out-of-scope sibling is unaffected by `src/.gitignore`.
	testing.expect(t, !gitignore_is_ignored(&m, "lib/local.tmp", false))
	testing.expect(t, gitignore_is_ignored(&m, "lib/schema.gen.ts", false))

	// Popping `src/.gitignore` restores parent behavior cleanly.
	gitignore_pop_level(&m)
	testing.expect(t, gitignore_is_ignored(&m, "src/schema.gen.ts", false))
	testing.expect(t, !gitignore_is_ignored(&m, "src/local.tmp", false))
}

@(test)
test_gitignore_prune_safety_with_negation :: proc(t: ^testing.T) {
	// Case 1: `dist/**` with NO negations -> safe to prune `dist`.
	m1, ok1 := gitignore_matcher_init(context.allocator)
	testing.expect(t, ok1)
	defer gitignore_matcher_destroy(&m1)
	testing.expect(t, gitignore_push_level(&m1, "", "dist/**\n"))
	testing.expect(t, gitignore_can_prune_dir(&m1, "dist"))

	// Case 2: `dist/**` WITH `!dist/public.d.ts` -> must NOT prune `dist` so child negation works!
	m2, ok2 := gitignore_matcher_init(context.allocator)
	testing.expect(t, ok2)
	defer gitignore_matcher_destroy(&m2)
	testing.expect(t, gitignore_push_level(&m2, "", "dist/**\n!dist/public.d.ts\n"))
	testing.expect(t, !gitignore_can_prune_dir(&m2, "dist"))
	testing.expect(t, gitignore_is_ignored_direct(&m2, "dist/bundle.js", false))
	testing.expect(t, !gitignore_is_ignored_direct(&m2, "dist/public.d.ts", false))
}

// =============================================================================
// Workspace Walker Integration Tests (Real Temp Directories)
// =============================================================================

@(private = "file")
_make_temp_workspace :: proc(t: ^testing.T, prefix: string) -> string {
	dir, err := os.make_directory_temp("", prefix, context.allocator)
	testing.expectf(t, err == nil, "failed to create temp dir: %v", err)
	return dir
}

@(private = "file")
_write_temp_file :: proc(t: ^testing.T, root: string, rel: string, content: string) {
	full, err := strings.concatenate([]string{root, "/", rel}, context.allocator)
	testing.expect(t, err == .None)
	defer delete(full, context.allocator)

	// Ensure parent directory exists.
	last_slash := -1
	for i := len(full) - 1; i >= 0; i -= 1 {
		if full[i] == '/' {
			last_slash = i
			break
		}
	}
	if last_slash > 0 {
		mk_err := os.make_directory_all(full[:last_slash])
		testing.expectf(t, mk_err == nil || mk_err == .Exist, "make_directory_all(%s) failed: %v", full[:last_slash], mk_err)
	}

	w_err := os.write_entire_file(full, transmute([]u8)content)
	testing.expectf(t, w_err == nil, "write_entire_file(%s) failed: %v", full, w_err)
}

@(test)
test_walk_workspace_include_ignore_gitignore_and_order :: proc(t: ^testing.T) {
	tmp := _make_temp_workspace(t, "mimir-ws-basic-")
	defer {
		_ = os.remove_all(tmp)
		delete(tmp, context.allocator)
	}

	_write_temp_file(t, tmp, ".gitignore", "*.log\nignored_dir/\ndist/**\n!dist/keep.d.ts\n")
	_write_temp_file(t, tmp, "src/.gitignore", "!override.log\n*.secret.ts\n")
	_write_temp_file(t, tmp, "src/z.ts", "export const z = 1;\n")
	_write_temp_file(t, tmp, "src/a.svelte", "<script>let x = 1;</script>\n")
	_write_temp_file(t, tmp, "src/override.log", "kept by nested gitignore\n")
	_write_temp_file(t, tmp, "src/app.log", "ignored by root gitignore\n")
	_write_temp_file(t, tmp, "src/key.secret.ts", "ignored by nested gitignore\n")
	_write_temp_file(t, tmp, "pages/index.astro", "---\n---\n<h1>Hi</h1>\n")
	_write_temp_file(t, tmp, "dist/bundle.js", "ignored\n")
	_write_temp_file(t, tmp, "dist/keep.d.ts", "export type Keep = string;\n")
	_write_temp_file(t, tmp, "ignored_dir/hidden.ts", "ignored dir\n")
	_write_temp_file(t, tmp, "node_modules/pkg/index.js", "ignored by opts.ignore\n")
	_write_temp_file(t, tmp, "README.md", "# Hello\n")

	// Place a symlink cycle INSIDE `node_modules/` to prove early dir pruning skips it
	// without ever opening `node_modules/` (even with `follow_symlinks = true`)!
	nm_loop, _ := strings.concatenate([]string{tmp, "/node_modules/loop"}, context.allocator)
	defer delete(nm_loop, context.allocator)
	_ = os.symlink(tmp, nm_loop)

	// 1. Walk with `ignore: ["node_modules/**", ".gitignore", "**/.gitignore"]`, `respect_gitignore = true`.
	res, err := walk_workspace(
		Walk_Options{
			root_dir          = tmp,
			ignore            = []string{"node_modules/**", ".gitignore", "**/.gitignore"},
			respect_gitignore = true,
			follow_symlinks   = true,
		},
		context.allocator,
	)
	testing.expect_value(t, err, Walk_Error.None)
	defer walk_result_destroy(&res)

	// Early pruning prevented visiting `node_modules/loop`, so zero cycles encountered!
	testing.expect_value(t, res.skipped_symlink_cycles, u32(0))
	testing.expect_value(t, res.skipped_depth_limit, u32(0))

	expected_rels := []string{
		"README.md",
		"dist/keep.d.ts",
		"pages/index.astro",
		"src/a.svelte",
		"src/override.log",
		"src/z.ts",
	}
	expected_kinds := []File_Kind{
		.MD,
		.D_TS,
		.Astro,
		.Svelte,
		.Unknown,
		.TS,
	}

	testing.expect_value(t, len(res.entries), len(expected_rels))
	if len(res.entries) == len(expected_rels) {
		for i in 0 ..< len(expected_rels) {
			testing.expect_value(t, res.entries[i].rel_path, expected_rels[i])
			testing.expect_value(t, res.entries[i].kind, expected_kinds[i])
			testing.expect(t, strings.has_suffix(res.entries[i].abs_path, expected_rels[i]))
		}
	}

	// 2. Walk with explicit `include` filter (`**/*.{ts,svelte,astro}`).
	res2, err2 := walk_workspace(
		Walk_Options{
			root_dir          = tmp,
			include           = []string{"**/*.{ts,svelte,astro}"},
			ignore            = []string{"node_modules/**"},
			respect_gitignore = true,
		},
		context.allocator,
	)
	testing.expect_value(t, err2, Walk_Error.None)
	defer walk_result_destroy(&res2)

	expected_inc := []string{
		"dist/keep.d.ts",
		"pages/index.astro",
		"src/a.svelte",
		"src/z.ts",
	}
	testing.expect_value(t, len(res2.entries), len(expected_inc))
	if len(res2.entries) == len(expected_inc) {
		for i in 0 ..< len(expected_inc) {
			testing.expect_value(t, res2.entries[i].rel_path, expected_inc[i])
		}
	}
}

@(test)
test_walk_workspace_symlink_cycles_and_dag :: proc(t: ^testing.T) {
	tmp := _make_temp_workspace(t, "mimir-ws-sym-")
	defer {
		_ = os.remove_all(tmp)
		delete(tmp, context.allocator)
	}

	_write_temp_file(t, tmp, "root.ts", "export const r = 1;\n")
	_write_temp_file(t, tmp, "sub/child.ts", "export const c = 2;\n")
	_write_temp_file(t, tmp, "shared/util.ts", "export const u = 3;\n")

	// Create two cyclic symlinks: `sub/to_root -> <tmp>` and `sub/to_self -> <tmp>/sub`.
	to_root, _ := strings.concatenate([]string{tmp, "/sub/to_root"}, context.allocator)
	defer delete(to_root, context.allocator)
	testing.expect(t, os.symlink(tmp, to_root) == nil)

	sub_dir, _ := strings.concatenate([]string{tmp, "/sub"}, context.allocator)
	defer delete(sub_dir, context.allocator)
	to_self, _ := strings.concatenate([]string{tmp, "/sub/to_self"}, context.allocator)
	defer delete(to_self, context.allocator)
	testing.expect(t, os.symlink(sub_dir, to_self) == nil)

	// Create a non-cyclic DAG symlink: `alias_shared -> <tmp>/shared`.
	shared_dir, _ := strings.concatenate([]string{tmp, "/shared"}, context.allocator)
	defer delete(shared_dir, context.allocator)
	alias_shared, _ := strings.concatenate([]string{tmp, "/alias_shared"}, context.allocator)
	defer delete(alias_shared, context.allocator)
	testing.expect(t, os.symlink(shared_dir, alias_shared) == nil)

	// Create a broken symlink (must be ignored safely under both modes).
	broken_link, _ := strings.concatenate([]string{tmp, "/broken.ts"}, context.allocator)
	defer delete(broken_link, context.allocator)
	testing.expect(t, os.symlink("/tmp/mimir-nonexistent-symlink-target-99999", broken_link) == nil)

	// Create a trailing-slash root path to verify clean path normalization (no `//`).
	tmp_trailing, _ := strings.concatenate([]string{tmp, "/"}, context.allocator)
	defer delete(tmp_trailing, context.allocator)

	// 1. `follow_symlinks = false`: never follows dir symlinks, no cycles triggered.
	res_nofollow, err1 := walk_workspace(
		Walk_Options{
			root_dir        = tmp_trailing,
			follow_symlinks = false,
		},
		context.allocator,
	)
	testing.expect_value(t, err1, Walk_Error.None)
	defer walk_result_destroy(&res_nofollow)

	testing.expect_value(t, res_nofollow.skipped_symlink_cycles, u32(0))
	expected_nofollow := []string{"root.ts", "shared/util.ts", "sub/child.ts"}
	testing.expect_value(t, len(res_nofollow.entries), len(expected_nofollow))
	if len(res_nofollow.entries) == len(expected_nofollow) {
		for i in 0 ..< len(expected_nofollow) {
			testing.expect_value(t, res_nofollow.entries[i].rel_path, expected_nofollow[i])
			testing.expect(t, !strings.contains(res_nofollow.entries[i].abs_path, "//"))
		}
	}

	// 2. `follow_symlinks = true`: follows non-cyclic DAG symlink, catches both ancestor cycles.
	res_follow, err2 := walk_workspace(
		Walk_Options{
			root_dir        = tmp,
			follow_symlinks = true,
		},
		context.allocator,
	)
	testing.expect_value(t, err2, Walk_Error.None)
	defer walk_result_destroy(&res_follow)

	testing.expect_value(t, res_follow.skipped_symlink_cycles, u32(2))
	expected_follow := []string{"alias_shared/util.ts", "root.ts", "shared/util.ts", "sub/child.ts"}
	testing.expect_value(t, len(res_follow.entries), len(expected_follow))
	if len(res_follow.entries) == len(expected_follow) {
		for i in 0 ..< len(expected_follow) {
			testing.expect_value(t, res_follow.entries[i].rel_path, expected_follow[i])
		}
	}
}

@(test)
test_walk_workspace_depth_limit :: proc(t: ^testing.T) {
	tmp := _make_temp_workspace(t, "mimir-ws-depth-")
	defer {
		_ = os.remove_all(tmp)
		delete(tmp, context.allocator)
	}

	_write_temp_file(t, tmp, "d0.ts", "0\n")
	_write_temp_file(t, tmp, "a/d1.ts", "1\n")
	_write_temp_file(t, tmp, "a/b/d2.ts", "2\n")
	_write_temp_file(t, tmp, "a/b/c/d3.ts", "3\n")

	res, err := walk_workspace(
		Walk_Options{
			root_dir  = tmp,
			max_depth = 2,
		},
		context.allocator,
	)
	testing.expect_value(t, err, Walk_Error.None)
	defer walk_result_destroy(&res)

	testing.expect_value(t, res.skipped_depth_limit, u32(1))
	expected := []string{"a/b/d2.ts", "a/d1.ts", "d0.ts"}
	testing.expect_value(t, len(res.entries), len(expected))
	if len(res.entries) == len(expected) {
		for i in 0 ..< len(expected) {
			testing.expect_value(t, res.entries[i].rel_path, expected[i])
		}
	}

	// Reject out-of-range `max_depth`.
	r_neg, err_neg := walk_workspace(Walk_Options{root_dir = tmp, max_depth = -1}, context.allocator)
	testing.expect_value(t, err_neg, Walk_Error.Depth_Limit)
	walk_result_destroy(&r_neg)

	r_over, err_over := walk_workspace(Walk_Options{root_dir = tmp, max_depth = MAX_ALLOWED_WALK_DEPTH + 1}, context.allocator)
	testing.expect_value(t, err_over, Walk_Error.Depth_Limit)
	walk_result_destroy(&r_over)
}

@(test)
test_walk_workspace_fail_fast_errors :: proc(t: ^testing.T) {
	// Empty root.
	r1, e1 := walk_workspace(Walk_Options{root_dir = ""}, context.allocator)
	testing.expect_value(t, e1, Walk_Error.Invalid_Root)
	walk_result_destroy(&r1)

	// NUL byte in root.
	r2, e2 := walk_workspace(Walk_Options{root_dir = "/tmp/\x00bad"}, context.allocator)
	testing.expect_value(t, e2, Walk_Error.Invalid_Root)
	walk_result_destroy(&r2)

	// Non-existent root.
	r3, e3 := walk_workspace(Walk_Options{root_dir = "/tmp/mimir-definitely-does-not-exist-999999"}, context.allocator)
	testing.expect_value(t, e3, Walk_Error.Invalid_Root)
	walk_result_destroy(&r3)

	// File passed as root -> `.Not_Directory`.
	tmp := _make_temp_workspace(t, "mimir-ws-err-")
	defer {
		_ = os.remove_all(tmp)
		delete(tmp, context.allocator)
	}
	_write_temp_file(t, tmp, "single.ts", "export const x = 1;\n")
	file_path, _ := strings.concatenate([]string{tmp, "/single.ts"}, context.allocator)
	defer delete(file_path, context.allocator)

	r4, e4 := walk_workspace(Walk_Options{root_dir = file_path}, context.allocator)
	testing.expect_value(t, e4, Walk_Error.Not_Directory)
	walk_result_destroy(&r4)

	// Invalid glob in include -> `.Invalid_Glob`.
	r5, e5 := walk_workspace(Walk_Options{root_dir = tmp, include = []string{"[unclosed"}}, context.allocator)
	testing.expect_value(t, e5, Walk_Error.Invalid_Glob)
	walk_result_destroy(&r5)

	// Invalid glob in ignore -> `.Invalid_Glob`.
	r6, e6 := walk_workspace(Walk_Options{root_dir = tmp, ignore = []string{"{a,b"}}, context.allocator)
	testing.expect_value(t, e6, Walk_Error.Invalid_Glob)
	walk_result_destroy(&r6)

	// NUL byte in project_root -> `.Invalid_Root`.
	r7, e7 := walk_workspace(Walk_Options{root_dir = tmp, project_root = "/tmp/\x00bad"}, context.allocator)
	testing.expect_value(t, e7, Walk_Error.Invalid_Root)
	walk_result_destroy(&r7)
}

@(test)
test_walk_workspace_project_root_subdirectory_equivalence :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp := _make_temp_workspace(t, "mimir-ws-projroot-")
	defer {
		_ = os.remove_all(tmp)
		delete(tmp, alloc)
	}

	// Hierarchical `.gitignore` files across root -> `src/` -> `src/sub/`.
	_write_temp_file(t, tmp, ".gitignore", "*.log\nsrc/gen/\n/src/sub/root_anchored.ts\nsrc/sub/deep/**\n!src/sub/deep/keep.ts\nignored_branch/\n")
	_write_temp_file(t, tmp, "src/.gitignore", "!sub/override.log\nsub/*.secret.ts\n")
	_write_temp_file(t, tmp, "src/sub/.gitignore", "!local.secret.ts\nsub_ignored.ts\n")

	// Files under `src/sub/`.
	_write_temp_file(t, tmp, "src/sub/good.ts", "export const ok = 1;\n")
	_write_temp_file(t, tmp, "src/sub/app.log", "ignored by root gitignore\n")
	_write_temp_file(t, tmp, "src/sub/override.log", "re-included by src/.gitignore\n")
	_write_temp_file(t, tmp, "src/sub/root_anchored.ts", "ignored by root-anchored gitignore\n")
	_write_temp_file(t, tmp, "src/sub/hidden.secret.ts", "ignored by src/.gitignore\n")
	_write_temp_file(t, tmp, "src/sub/local.secret.ts", "re-included by src/sub/.gitignore\n")
	_write_temp_file(t, tmp, "src/sub/sub_ignored.ts", "ignored by src/sub/.gitignore\n")
	_write_temp_file(t, tmp, "src/sub/deep/drop.ts", "ignored by root src/sub/deep/**\n")
	_write_temp_file(t, tmp, "src/sub/deep/keep.ts", "re-included by root !src/sub/deep/keep.ts\n")
	_write_temp_file(t, tmp, "src/sub/cfg_gen/auto.ts", "ignored by root-anchored opts.ignore\n")

	// Files outside `src/sub/`.
	_write_temp_file(t, tmp, "src/top.ts", "export const top = 1;\n")
	_write_temp_file(t, tmp, "src/gen/skip.ts", "ignored dir-only by root .gitignore\n")
	_write_temp_file(t, tmp, "ignored_branch/nested/x.ts", "ignored ancestor dir\n")
	_write_temp_file(t, tmp, "root.ts", "export const r = 1;\n")

	ignore_pats := []string{"src/sub/cfg_gen/**", ".gitignore", "**/.gitignore"}

	// Baseline: full walk from project root.
	full_res, full_err := walk_workspace(Walk_Options{
		root_dir          = tmp,
		ignore            = ignore_pats,
		respect_gitignore = true,
	}, alloc)
	testing.expect_value(t, full_err, Walk_Error.None)
	defer walk_result_destroy(&full_res)

	// 1. Subdirectory walk on `src/sub` with `project_root = tmp` must match full walk filtered to `src/sub/`.
	sub_dir, _ := strings.concatenate([]string{tmp, "/src/sub"}, alloc)
	defer delete(sub_dir, alloc)
	sub_res, sub_err := walk_workspace(Walk_Options{
		root_dir          = sub_dir,
		project_root      = tmp,
		ignore            = ignore_pats,
		respect_gitignore = true,
	}, alloc)
	testing.expect_value(t, sub_err, Walk_Error.None)
	defer walk_result_destroy(&sub_res)

	expected_sub := []string{
		"src/sub/deep/keep.ts",
		"src/sub/good.ts",
		"src/sub/local.secret.ts",
		"src/sub/override.log",
	}
	testing.expect_value(t, len(sub_res.entries), len(expected_sub))
	if len(sub_res.entries) == len(expected_sub) {
		for i in 0 ..< len(expected_sub) {
			testing.expect_value(t, sub_res.entries[i].rel_path, expected_sub[i])
		}
	}

	// Verify exact parity with full walk's `src/sub/` subset.
	full_sub_count := 0
	for e in full_res.entries {
		if strings.has_prefix(e.rel_path, "src/sub/") {
			testing.expect(t, full_sub_count < len(sub_res.entries))
			if full_sub_count < len(sub_res.entries) {
				testing.expect_value(t, sub_res.entries[full_sub_count].rel_path, e.rel_path)
			}
			full_sub_count += 1
		}
	}
	testing.expect_value(t, full_sub_count, len(sub_res.entries))

	// 2. Intermediate walk on `src` with `project_root = tmp` matches full walk's `src/` subset.
	src_dir, _ := strings.concatenate([]string{tmp, "/src"}, alloc)
	defer delete(src_dir, alloc)
	src_res, src_err := walk_workspace(Walk_Options{
		root_dir          = src_dir,
		project_root      = tmp,
		ignore            = ignore_pats,
		respect_gitignore = true,
	}, alloc)
	testing.expect_value(t, src_err, Walk_Error.None)
	defer walk_result_destroy(&src_res)

	full_src_count := 0
	for e in full_res.entries {
		if strings.has_prefix(e.rel_path, "src/") {
			testing.expect(t, full_src_count < len(src_res.entries))
			if full_src_count < len(src_res.entries) {
				testing.expect_value(t, src_res.entries[full_src_count].rel_path, e.rel_path)
			}
			full_src_count += 1
		}
	}
	testing.expect_value(t, full_src_count, len(src_res.entries))

	// 3. Walking directly into an ignored directory (`src/gen`, `ignored_branch/nested`, `src/sub/cfg_gen`) prunes to 0 entries.
	for ignored_rel in ([?]string{"/src/gen", "/ignored_branch/nested", "/src/sub/cfg_gen"}) {
		ign_dir, _ := strings.concatenate([]string{tmp, ignored_rel}, alloc)
		defer delete(ign_dir, alloc)
		ign_res, ign_err := walk_workspace(Walk_Options{
			root_dir          = ign_dir,
			project_root      = tmp,
			ignore            = ignore_pats,
			respect_gitignore = true,
		}, alloc)
		testing.expect_value(t, ign_err, Walk_Error.None)
		testing.expect_value(t, len(ign_res.entries), 0)
		walk_result_destroy(&ign_res)
	}

	// 4. `include` globs also match against `project_root`-relative paths.
	inc_res, inc_err := walk_workspace(Walk_Options{
		root_dir          = sub_dir,
		project_root      = tmp,
		include           = []string{"src/sub/**/*.ts"},
		ignore            = ignore_pats,
		respect_gitignore = true,
	}, alloc)
	testing.expect_value(t, inc_err, Walk_Error.None)
	defer walk_result_destroy(&inc_res)
	expected_inc := []string{
		"src/sub/deep/keep.ts",
		"src/sub/good.ts",
		"src/sub/local.secret.ts",
	}
	testing.expect_value(t, len(inc_res.entries), len(expected_inc))
	if len(inc_res.entries) == len(expected_inc) {
		for i in 0 ..< len(expected_inc) {
			testing.expect_value(t, inc_res.entries[i].rel_path, expected_inc[i])
		}
	}

	// 5. External sibling directory whose path shares string prefix (`<tmp>_sib`) MUST NOT match `project_root`.
	sib_dir, _ := strings.concatenate([]string{tmp, "_sib"}, alloc)
	defer {
		_ = os.remove_all(sib_dir)
		delete(sib_dir, alloc)
	}
	_write_temp_file(t, sib_dir, "file.ts", "export const s = 1;\n")
	sib_res, sib_err := walk_workspace(Walk_Options{
		root_dir          = sib_dir,
		project_root      = tmp,
		ignore            = ignore_pats,
		respect_gitignore = true,
	}, alloc)
	testing.expect_value(t, sib_err, Walk_Error.None)
	defer walk_result_destroy(&sib_res)
	testing.expect_value(t, len(sib_res.entries), 1)
	if len(sib_res.entries) == 1 {
		testing.expect_value(t, sib_res.entries[0].rel_path, "file.ts")
	}
}

@(test)
test_walk_workspace_project_root_edge_cases :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp := _make_temp_workspace(t, "mimir-ws-projroot-edge-")
	defer {
		_ = os.remove_all(tmp)
		delete(tmp, alloc)
	}

	// Root `.gitignore` ignores all `*.ts` and `dist/**` except `!dist/keep.ts`.
	// Intermediate `src/.gitignore` re-includes `!keep.ts`.
	_write_temp_file(t, tmp, ".gitignore", "*.ts\ndist/**\n!dist/keep.ts\n")
	_write_temp_file(t, tmp, "src/.gitignore", "!keep.ts\n")

	_write_temp_file(t, tmp, "src/sub/keep.ts", "export const k = 1;\n")
	_write_temp_file(t, tmp, "src/sub/drop.ts", "export const d = 2;\n")
	_write_temp_file(t, tmp, "src/sub/child/keep.ts", "export const ck = 3;\n")
	_write_temp_file(t, tmp, "src/sub/child/grand/keep.ts", "export const gk = 4;\n")
	_write_temp_file(t, tmp, "dist/drop.ts", "export const dd = 5;\n")
	_write_temp_file(t, tmp, "dist/keep.ts", "export const dk = 6;\n")

	ignore_gi := []string{".gitignore", "**/.gitignore"}

	// 1. Trailing slash (`src/sub/`) AND `.` / `./src/sub` normalization + root `*.ts` + `src/.gitignore` `!keep.ts`.
	sub_trailing, _ := strings.concatenate([]string{tmp, "/src/sub/"}, alloc)
	defer delete(sub_trailing, alloc)
	sub_dot, _ := strings.concatenate([]string{tmp, "/./src/./sub"}, alloc)
	defer delete(sub_dot, alloc)

	expected_sub := []string{
		"src/sub/child/grand/keep.ts",
		"src/sub/child/keep.ts",
		"src/sub/keep.ts",
	}
	for variant in ([?]string{sub_trailing, sub_dot}) {
		res, err := walk_workspace(Walk_Options{
			root_dir          = variant,
			project_root      = tmp,
			ignore            = ignore_gi,
			respect_gitignore = true,
		}, alloc)
		testing.expect_value(t, err, Walk_Error.None)
		testing.expect_value(t, len(res.entries), len(expected_sub))
		if len(res.entries) == len(expected_sub) {
			for i in 0 ..< len(expected_sub) {
				testing.expect_value(t, res.entries[i].rel_path, expected_sub[i])
			}
		}
		walk_result_destroy(&res)
	}

	// 2. `root_dir == project_root` behaves identically to unset `project_root`.
	eq_res, eq_err := walk_workspace(Walk_Options{
		root_dir          = tmp,
		project_root      = tmp,
		ignore            = ignore_gi,
		respect_gitignore = true,
	}, alloc)
	testing.expect_value(t, eq_err, Walk_Error.None)
	defer walk_result_destroy(&eq_res)
	expected_eq := []string{
		"dist/keep.ts",
		"src/sub/child/grand/keep.ts",
		"src/sub/child/keep.ts",
		"src/sub/keep.ts",
	}
	testing.expect_value(t, len(eq_res.entries), len(expected_eq))
	if len(eq_res.entries) == len(expected_eq) {
		for i in 0 ..< len(expected_eq) {
			testing.expect_value(t, eq_res.entries[i].rel_path, expected_eq[i])
		}
	}

	// 3. Direct walk on `dist` when root `.gitignore` has `dist/**` + `!dist/keep.ts` MUST NOT prune `dist`!
	dist_dir, _ := strings.concatenate([]string{tmp, "/dist"}, alloc)
	defer delete(dist_dir, alloc)
	dist_res, dist_err := walk_workspace(Walk_Options{
		root_dir          = dist_dir,
		project_root      = tmp,
		ignore            = ignore_gi,
		respect_gitignore = true,
	}, alloc)
	testing.expect_value(t, dist_err, Walk_Error.None)
	defer walk_result_destroy(&dist_res)
	testing.expect_value(t, len(dist_res.entries), 1)
	if len(dist_res.entries) == 1 {
		testing.expect_value(t, dist_res.entries[0].rel_path, "dist/keep.ts")
	}

	// 4. `max_depth` is measured relative to `root_dir` (not `project_root`).
	depth_res, depth_err := walk_workspace(Walk_Options{
		root_dir          = sub_trailing,
		project_root      = tmp,
		ignore            = ignore_gi,
		respect_gitignore = true,
		max_depth         = 1,
	}, alloc)
	testing.expect_value(t, depth_err, Walk_Error.None)
	defer walk_result_destroy(&depth_res)
	testing.expect_value(t, depth_res.skipped_depth_limit, u32(1))
	expected_depth := []string{
		"src/sub/child/keep.ts",
		"src/sub/keep.ts",
	}
	testing.expect_value(t, len(depth_res.entries), len(expected_depth))
	if len(depth_res.entries) == len(expected_depth) {
		for i in 0 ..< len(expected_depth) {
			testing.expect_value(t, depth_res.entries[i].rel_path, expected_depth[i])
		}
	}

	// 5. Non-existent `project_root` gracefully falls back to `root_dir`-relative paths.
	fb_res, fb_err := walk_workspace(Walk_Options{
		root_dir          = dist_dir,
		project_root      = "/tmp/mimir-nonexistent-project-root-999999",
		ignore            = ignore_gi,
		respect_gitignore = true,
	}, alloc)
	testing.expect_value(t, fb_err, Walk_Error.None)
	defer walk_result_destroy(&fb_res)
	testing.expect_value(t, len(fb_res.entries), 2)
	if len(fb_res.entries) == 2 {
		testing.expect_value(t, fb_res.entries[0].rel_path, "drop.ts")
		testing.expect_value(t, fb_res.entries[1].rel_path, "keep.ts")
	}
}

@(test)
test_walk_workspace_skip_rel_dirs :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp := _make_temp_workspace(t, "mimir-ws-skipdirs-")
	defer {
		_ = os.remove_all(tmp)
		delete(tmp, alloc)
	}

	// Include a `.gitignore` that explicitly tries to un-ignore `.mimir/cache/**`
	// to verify `skip_rel_dirs` ALWAYS hard-prunes before gitignore/include/ignore.
	_write_temp_file(t, tmp, ".gitignore", "!.mimir/cache/**\n")
	_write_temp_file(t, tmp, ".mimir/cache/index.db", "sqlite-bytes\n")
	_write_temp_file(t, tmp, ".mimir/cache/nested/shard.ts", "export const skipped = 1;\n")
	_write_temp_file(t, tmp, ".mimir/plugins/foo.odin", "package plugin\n")
	_write_temp_file(t, tmp, ".mimir/cache_other/a.ts", "export const keep = 1;\n")
	_write_temp_file(t, tmp, "a/b/cache/data.ts", "export const skipped2 = 2;\n")
	_write_temp_file(t, tmp, "a/b/cache_keep/keep.ts", "export const keep2 = 2;\n")
	_write_temp_file(t, tmp, "a/b/ok.ts", "export const ok = 3;\n")
	_write_temp_file(t, tmp, "src/app.ts", "export const app = 4;\n")

	// Place a symlink cycle inside `.mimir/cache/` to prove hard-pruning skips it
	// without ever descending into `.mimir/cache/` even with `follow_symlinks = true`.
	cache_loop, _ := strings.concatenate([]string{tmp, "/.mimir/cache/loop"}, alloc)
	defer delete(cache_loop, alloc)
	testing.expect(t, os.symlink(tmp, cache_loop) == nil)

	expected := []string{
		".gitignore",
		".mimir/cache_other/a.ts",
		".mimir/plugins/foo.odin",
		"a/b/cache_keep/keep.ts",
		"a/b/ok.ts",
		"src/app.ts",
	}

	// 1. Even with `respect_gitignore = false` AND `include = ["**"]`, both `.mimir/cache`
	//    and `a/b/cache` are hard-skipped, while siblings are preserved.
	res1, err1 := walk_workspace(Walk_Options{
		root_dir          = tmp,
		include           = []string{"**"},
		skip_rel_dirs     = []string{"./.mimir/cache/", "a/b/cache/", "", ".", "./"},
		respect_gitignore = false,
		follow_symlinks   = true,
	}, alloc)
	testing.expect_value(t, err1, Walk_Error.None)
	defer walk_result_destroy(&res1)
	testing.expect_value(t, res1.skipped_symlink_cycles, u32(0))
	testing.expect_value(t, len(res1.entries), len(expected))
	if len(res1.entries) == len(expected) {
		for i in 0 ..< len(expected) {
			testing.expect_value(t, res1.entries[i].rel_path, expected[i])
		}
	}

	// 2. Normalization variants (`././.mimir//cache///`, backslashes) + `respect_gitignore = true`.
	res2, err2 := walk_workspace(Walk_Options{
		root_dir          = tmp,
		include           = []string{"**"},
		skip_rel_dirs     = []string{"././.mimir//cache///", "a\\b\\cache\\"},
		respect_gitignore = true,
		follow_symlinks   = true,
	}, alloc)
	testing.expect_value(t, err2, Walk_Error.None)
	defer walk_result_destroy(&res2)
	testing.expect_value(t, res2.skipped_symlink_cycles, u32(0))
	testing.expect_value(t, len(res2.entries), len(expected))
	if len(res2.entries) == len(expected) {
		for i in 0 ..< len(expected) {
			testing.expect_value(t, res2.entries[i].rel_path, expected[i])
		}
	}

	// 3. Direct subdirectory walk into `.mimir/cache` with `project_root = tmp` prunes to 0 entries.
	cache_dir, _ := strings.concatenate([]string{tmp, "/.mimir/cache"}, alloc)
	defer delete(cache_dir, alloc)
	res3, err3 := walk_workspace(Walk_Options{
		root_dir          = cache_dir,
		project_root      = tmp,
		include           = []string{"**"},
		skip_rel_dirs     = []string{".mimir/cache"},
		respect_gitignore = false,
	}, alloc)
	testing.expect_value(t, err3, Walk_Error.None)
	defer walk_result_destroy(&res3)
	testing.expect_value(t, len(res3.entries), 0)
}

@(test)
test_walk_workspace_collect_stat :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp := _make_temp_workspace(t, "mimir-ws-stat-")
	defer {
		_ = os.remove_all(tmp)
		delete(tmp, alloc)
	}

	initial_content := "export const alpha = 1;\n"
	_write_temp_file(t, tmp, "src/alpha.ts", initial_content)
	_write_temp_file(t, tmp, "src/empty.ts", "")

	alpha_abs, _ := strings.concatenate([]string{tmp, "/src/alpha.ts"}, alloc)
	defer delete(alpha_abs, alloc)
	link_abs, _ := strings.concatenate([]string{tmp, "/src/link.ts"}, alloc)
	defer delete(link_abs, alloc)
	testing.expect(t, os.symlink(alpha_abs, link_abs) == nil)

	// 1. Default (`collect_stat = false`) leaves all stat fields zero and `has_stat == false`.
	res_nostat, err0 := walk_workspace(Walk_Options{
		root_dir        = tmp,
		follow_symlinks = true,
	}, alloc)
	testing.expect_value(t, err0, Walk_Error.None)
	defer walk_result_destroy(&res_nostat)
	testing.expect_value(t, len(res_nostat.entries), 3)
	for e in res_nostat.entries {
		testing.expect(t, !e.has_stat, "expected has_stat == false when collect_stat is false")
		testing.expect_value(t, e.size_bytes, i64(0))
		testing.expect_value(t, e.mtime_ns, i64(0))
		testing.expect_value(t, e.ctime_ns, i64(0))
		testing.expect_value(t, e.dev, u64(0))
		testing.expect_value(t, e.ino, u64(0))
	}

	// 2. `collect_stat = true` populates accurate metadata for regular files and followed symlinks.
	res1, err1 := walk_workspace(Walk_Options{
		root_dir        = tmp,
		follow_symlinks = true,
		collect_stat    = true,
	}, alloc)
	testing.expect_value(t, err1, Walk_Error.None)
	defer walk_result_destroy(&res1)
	testing.expect_value(t, len(res1.entries), 3)
	if len(res1.entries) != 3 {
		return
	}

	// Entries are sorted by rel_path: src/alpha.ts, src/empty.ts, src/link.ts.
	alpha1 := res1.entries[0]
	empty1 := res1.entries[1]
	link1 := res1.entries[2]

	testing.expect_value(t, alpha1.rel_path, "src/alpha.ts")
	testing.expect(t, alpha1.has_stat, "expected alpha.ts has_stat == true")
	testing.expect_value(t, alpha1.size_bytes, i64(len(initial_content)))
	testing.expect(t, alpha1.mtime_ns > 0, "expected non-zero mtime_ns")
	testing.expect(t, alpha1.ctime_ns > 0, "expected non-zero ctime_ns")
	testing.expect(t, alpha1.ino != 0, "expected non-zero ino")
	testing.expect(t, alpha1.dev != 0, "expected non-zero dev")

	testing.expect_value(t, empty1.rel_path, "src/empty.ts")
	testing.expect(t, empty1.has_stat, "expected empty.ts has_stat == true")
	testing.expect_value(t, empty1.size_bytes, i64(0))
	testing.expect(t, empty1.mtime_ns > 0, "expected non-zero mtime_ns on empty file")
	testing.expect(t, empty1.ctime_ns > 0, "expected non-zero ctime_ns on empty file")
	testing.expect(t, empty1.ino != 0 && empty1.ino != alpha1.ino, "expected distinct ino for empty.ts")

	// Followed symlink reuses target statx and reports target metadata.
	testing.expect_value(t, link1.rel_path, "src/link.ts")
	testing.expect(t, link1.has_stat, "expected followed symlink has_stat == true")
	testing.expect_value(t, link1.size_bytes, alpha1.size_bytes)
	testing.expect_value(t, link1.mtime_ns, alpha1.mtime_ns)
	testing.expect_value(t, link1.ctime_ns, alpha1.ctime_ns)
	testing.expect_value(t, link1.dev, alpha1.dev)
	testing.expect_value(t, link1.ino, alpha1.ino)

	// 3. Editing the file updates `size_bytes` and `mtime_ns` (and `ctime_ns`).
	time.sleep(20 * time.Millisecond)
	updated_content := "export const alpha = 1234567890;\nexport const beta = true;\n"
	_write_temp_file(t, tmp, "src/alpha.ts", updated_content)

	res2, err2 := walk_workspace(Walk_Options{
		root_dir     = tmp,
		collect_stat = true,
	}, alloc)
	testing.expect_value(t, err2, Walk_Error.None)
	defer walk_result_destroy(&res2)
	testing.expect_value(t, len(res2.entries), 2)
	if len(res2.entries) != 2 {
		return
	}
	alpha2 := res2.entries[0]
	testing.expect_value(t, alpha2.rel_path, "src/alpha.ts")
	testing.expect(t, alpha2.has_stat)
	testing.expect_value(t, alpha2.size_bytes, i64(len(updated_content)))
	testing.expectf(
		t,
		alpha2.mtime_ns > alpha1.mtime_ns,
		"expected mtime_ns to advance on edit: before=%d after=%d",
		alpha1.mtime_ns,
		alpha2.mtime_ns,
	)
	testing.expectf(
		t,
		alpha2.ctime_ns >= alpha1.ctime_ns,
		"expected ctime_ns >= previous on edit: before=%d after=%d",
		alpha1.ctime_ns,
		alpha2.ctime_ns,
	)

	// 4. `chmod` updates `ctime_ns` without changing `mtime_ns` or `size_bytes`.
	when ODIN_OS != .Windows {
		time.sleep(20 * time.Millisecond)
		chmod_err := os.chmod(alpha_abs, {.Read_User, .Write_User, .Execute_User})
		testing.expectf(t, chmod_err == nil, "os.chmod failed: %v", chmod_err)

		res3, err3 := walk_workspace(Walk_Options{
			root_dir     = tmp,
			collect_stat = true,
		}, alloc)
		testing.expect_value(t, err3, Walk_Error.None)
		defer walk_result_destroy(&res3)
		testing.expect_value(t, len(res3.entries), 2)
		if len(res3.entries) != 2 {
			return
		}
		alpha3 := res3.entries[0]
		testing.expect_value(t, alpha3.rel_path, "src/alpha.ts")
		testing.expect(t, alpha3.has_stat)
		testing.expect_value(t, alpha3.size_bytes, alpha2.size_bytes)
		testing.expect_value(t, alpha3.mtime_ns, alpha2.mtime_ns)
		testing.expectf(
			t,
			alpha3.ctime_ns > alpha2.ctime_ns,
			"expected ctime_ns to advance on chmod: before=%d after=%d",
			alpha2.ctime_ns,
			alpha3.ctime_ns,
		)
	}
}

@(test)
test_walk_workspace_symlink_dag_bomb_max_entries_and_git_skip :: proc(t: ^testing.T) {
	// 1. Defeat an exponential 2^18 symlink DAG bomb when `follow_symlinks = true`!
	when ODIN_OS == .Linux || ODIN_OS == .Darwin {
		dag_root := _make_temp_workspace(t, "mimir-ws-dag-bomb-")
		defer {
			_ = os.remove_all(dag_root)
			delete(dag_root, context.allocator)
		}

		// Build 18-level DAG: level_i has two symlinks `a` and `b` pointing to `level_{i+1}`.
		// Zero cycles, 2^18 = 262,144 logical paths to the empty leaf directory!
		LEVELS :: 18
		level_dirs: [LEVELS + 1]string
		defer {
			for d in level_dirs {
				delete(d, context.allocator)
			}
		}
		for i in 0 ..= LEVELS {
			name_buf: [32]u8
			b := strings.builder_from_bytes(name_buf[:])
			strings.write_string(&b, "l")
			strings.write_int(&b, i)
			sub, jerr := os.join_path({dag_root, strings.to_string(b)}, context.allocator)
			testing.expect_value(t, jerr, nil)
			testing.expect_value(t, os.make_directory_all(sub), nil)
			level_dirs[i] = sub
		}
		for i in 0 ..< LEVELS {
			link_a, e1 := os.join_path({level_dirs[i], "a"}, context.allocator)
			link_b, e2 := os.join_path({level_dirs[i], "b"}, context.allocator)
			testing.expect_value(t, e1, nil)
			testing.expect_value(t, e2, nil)
			testing.expect_value(t, os.symlink(level_dirs[i + 1], link_a), nil)
			testing.expect_value(t, os.symlink(level_dirs[i + 1], link_b), nil)
			delete(link_a, context.allocator)
			delete(link_b, context.allocator)
		}

		t0 := time.tick_now()
		dag_res, dag_err := walk_workspace(Walk_Options{
			root_dir        = level_dirs[0],
			follow_symlinks = true,
			max_depth       = 64,
		}, context.allocator)
		elapsed_ms := time.duration_milliseconds(time.tick_since(t0))
		testing.expect_value(t, dag_err, Walk_Error.None)
		defer walk_result_destroy(&dag_res)
		testing.expect(t, dag_res.skipped_dir_visit_limit > 0, "symlink DAG bomb must trip MAX_FOLLOWED_DIR_VISITS cap")
		testing.expectf(t, elapsed_ms < 5000.0, "symlink DAG bomb must terminate quickly, took %.1fms", elapsed_ms)
	}

	// 2. Enforce `max_entries` cap AND always hard-skip `.git` subdirectories unless targeted as root_dir!
	cap_root := _make_temp_workspace(t, "mimir-ws-caps-git-")
	defer {
		_ = os.remove_all(cap_root)
		delete(cap_root, context.allocator)
	}

	_write_temp_file(t, cap_root, ".git/HEAD", "ref: refs/heads/main\n")
	_write_temp_file(t, cap_root, "nested/.git/config", "[core]\n")
	for i in 0 ..< 12 {
		nb: [32]u8
		b := strings.builder_from_bytes(nb[:])
		strings.write_string(&b, "src/file_")
		if i < 10 {
			strings.write_byte(&b, '0')
		}
		strings.write_int(&b, i)
		strings.write_string(&b, ".ts")
		_write_temp_file(t, cap_root, strings.to_string(b), "export const x = 1;\n")
	}

	// Walk with no ignore globs and respect_gitignore=false: `.git` MUST still be hard-skipped!
	res_all, err_all := walk_workspace(Walk_Options{
		root_dir          = cap_root,
		respect_gitignore = false,
	}, context.allocator)
	testing.expect_value(t, err_all, Walk_Error.None)
	defer walk_result_destroy(&res_all)
	testing.expect_value(t, len(res_all.entries), 12)
	for ent in res_all.entries {
		testing.expectf(t, !strings.contains(ent.rel_path, ".git"), "must hard-skip .git, found %q", ent.rel_path)
	}

	// Explicitly targeting `<cap_root>/.git` as `root_dir` still walks its files.
	git_dir, gerr := os.join_path({cap_root, ".git"}, context.allocator)
	testing.expect_value(t, gerr, nil)
	defer delete(git_dir, context.allocator)
	res_git, err_git := walk_workspace(Walk_Options{
		root_dir          = git_dir,
		respect_gitignore = false,
	}, context.allocator)
	testing.expect_value(t, err_git, Walk_Error.None)
	defer walk_result_destroy(&res_git)
	testing.expect_value(t, len(res_git.entries), 1)
	testing.expect_value(t, res_git.entries[0].rel_path, "HEAD")

	// Walk with `max_entries = 5`: strictly caps returned entries at 5 and reports skipped_entry_limit > 0.
	res_cap, err_cap := walk_workspace(Walk_Options{
		root_dir          = cap_root,
		respect_gitignore = false,
		max_entries       = 5,
	}, context.allocator)
	testing.expect_value(t, err_cap, Walk_Error.None)
	defer walk_result_destroy(&res_cap)
	testing.expect_value(t, len(res_cap.entries), 5)
	testing.expect(t, res_cap.skipped_entry_limit > 0, "expected skipped_entry_limit > 0 when max_entries is exceeded")
}

// =============================================================================
// Sound Include-Glob Directory Pruning Tests
// =============================================================================

@(test)
test_glob_set_can_enter_dir_soundness :: proc(t: ^testing.T) {
	// Empty Glob_Set always allows entering any directory.
	empty_gs, empty_ok := glob_set_init(nil, context.allocator)
	testing.expect(t, empty_ok)
	defer glob_set_destroy(&empty_gs)
	testing.expect(t, glob_set_can_enter_dir(&empty_gs, "anything"))
	testing.expect(t, glob_set_can_enter_dir(&empty_gs, ""))

	// Single polyglot frontend prefix `apps/desktop/frontend/**` (+ leading `./` normalization).
	{
		gs, ok := glob_set_init({"./apps/desktop/frontend/**"}, context.allocator)
		testing.expect(t, ok)
		defer glob_set_destroy(&gs)

		testing.expect(t, glob_set_can_enter_dir(&gs, ""))
		testing.expect(t, glob_set_can_enter_dir(&gs, "."))
		testing.expect(t, glob_set_can_enter_dir(&gs, "./apps"))
		testing.expect(t, glob_set_can_enter_dir(&gs, "apps"))
		testing.expect(t, glob_set_can_enter_dir(&gs, "apps/desktop"))
		testing.expect(t, glob_set_can_enter_dir(&gs, "apps/desktop/frontend"))
		testing.expect(t, glob_set_can_enter_dir(&gs, "apps/desktop/frontend/src"))
		testing.expect(t, glob_set_can_enter_dir(&gs, "apps/desktop/frontend/src/nested/deep"))

		testing.expect(t, !glob_set_can_enter_dir(&gs, "crates"))
		testing.expect(t, !glob_set_can_enter_dir(&gs, "crates/core"))
		testing.expect(t, !glob_set_can_enter_dir(&gs, "apps/android"))
		testing.expect(t, !glob_set_can_enter_dir(&gs, "apps/desktop/src-tauri"))
		testing.expect(t, !glob_set_can_enter_dir(&gs, "apps/desktop/frontend-other"))
	}

	// Leading `**` matches at any depth.
	{
		gs, ok := glob_set_init({"**/*.ts"}, context.allocator)
		testing.expect(t, ok)
		defer glob_set_destroy(&gs)

		testing.expect(t, glob_set_can_enter_dir(&gs, "crates"))
		testing.expect(t, glob_set_can_enter_dir(&gs, "apps/android/src"))
	}

	// Wildcard intermediate segment `apps/*/src/**`.
	{
		gs, ok := glob_set_init({"apps/*/src/**"}, context.allocator)
		testing.expect(t, ok)
		defer glob_set_destroy(&gs)

		testing.expect(t, glob_set_can_enter_dir(&gs, "apps"))
		testing.expect(t, glob_set_can_enter_dir(&gs, "apps/desktop"))
		testing.expect(t, glob_set_can_enter_dir(&gs, "apps/desktop/src"))
		testing.expect(t, glob_set_can_enter_dir(&gs, "apps/desktop/src/lib"))
		testing.expect(t, !glob_set_can_enter_dir(&gs, "crates"))
		testing.expect(t, !glob_set_can_enter_dir(&gs, "apps/desktop/src-tauri"))
	}

	// Bare root-only pattern `*.ts` only matches root files, never subdirectories.
	{
		gs, ok := glob_set_init({"*.ts"}, context.allocator)
		testing.expect(t, ok)
		defer glob_set_destroy(&gs)

		testing.expect(t, !glob_set_can_enter_dir(&gs, "src"))
		testing.expect(t, !glob_set_can_enter_dir(&gs, "weird.ts"))
	}

	// Trailing-slash directory pattern `apps/desktop/frontend/` matches all descendants.
	{
		gs, ok := glob_set_init({"apps/desktop/frontend/"}, context.allocator)
		testing.expect(t, ok)
		defer glob_set_destroy(&gs)

		testing.expect(t, glob_set_can_enter_dir(&gs, "apps"))
		testing.expect(t, glob_set_can_enter_dir(&gs, "apps/desktop"))
		testing.expect(t, glob_set_can_enter_dir(&gs, "apps/desktop/frontend"))
		testing.expect(t, glob_set_can_enter_dir(&gs, "apps/desktop/frontend/src"))
		testing.expect(t, !glob_set_can_enter_dir(&gs, "crates"))
	}

	// Brace-expanded include patterns.
	{
		gs, ok := glob_set_init({"{apps/web,packages/ui}/src/**"}, context.allocator)
		testing.expect(t, ok)
		defer glob_set_destroy(&gs)

		testing.expect(t, glob_set_can_enter_dir(&gs, "apps"))
		testing.expect(t, glob_set_can_enter_dir(&gs, "apps/web"))
		testing.expect(t, glob_set_can_enter_dir(&gs, "apps/web/src"))
		testing.expect(t, glob_set_can_enter_dir(&gs, "packages/ui/src/btn"))
		testing.expect(t, !glob_set_can_enter_dir(&gs, "apps/mobile"))
		testing.expect(t, !glob_set_can_enter_dir(&gs, "packages/cli"))
	}
}

@(test)
test_walk_workspace_include_pruning_skips_siblings_and_preserves_matches :: proc(t: ^testing.T) {
	root := _make_temp_workspace(t, "mimir-ws-inc-prune-")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_temp_file(t, root, "root.ts", "export const r = 1;\n")
	_write_temp_file(t, root, "src/index.ts", "export const s = 1;\n")
	_write_temp_file(t, root, "apps/desktop/frontend/package.json", `{"name":"fe"}`)
	_write_temp_file(t, root, "apps/desktop/frontend/src/main.ts", "export const m = 1;\n")
	_write_temp_file(t, root, "apps/desktop/frontend/src/nested/util.ts", "export const u = 1;\n")
	_write_temp_file(t, root, "apps/desktop/src-tauri/src/main.rs", "fn main() {}\n")
	_write_temp_file(t, root, "apps/admin/src/app.ts", "export const a = 1;\n")
	_write_temp_file(t, root, "apps/android/MainActivity.kt", "class MainActivity\n")
	_write_temp_file(t, root, "crates/core/src/lib.rs", "pub fn x() {}\n")

	// 1. Place unreadable (chmod 000) + symlink-cycle sentinels inside `crates/` and `apps/android/`.
	//    If `walk_workspace` ever opens/enters either dir with `include = ["apps/desktop/frontend/**"]`,
	//    either permissions or symlink-cycle counters will reveal it.
	when ODIN_OS == .Linux || ODIN_OS == .Darwin {
		crates_dir, c_err := os.join_path({root, "crates"}, context.allocator)
		testing.expect_value(t, c_err, nil)
		defer delete(crates_dir, context.allocator)

		android_dir, a_err := os.join_path({root, "apps", "android"}, context.allocator)
		testing.expect_value(t, a_err, nil)
		defer delete(android_dir, context.allocator)

		tauri_dir, t_err := os.join_path({root, "apps", "desktop", "src-tauri"}, context.allocator)
		testing.expect_value(t, t_err, nil)
		defer delete(tauri_dir, context.allocator)

		crates_loop, cl_err := os.join_path({crates_dir, "cycle"}, context.allocator)
		testing.expect_value(t, cl_err, nil)
		defer delete(crates_loop, context.allocator)
		testing.expect_value(t, os.symlink(crates_dir, crates_loop), nil)

		android_loop, al_err := os.join_path({android_dir, "cycle"}, context.allocator)
		testing.expect_value(t, al_err, nil)
		defer delete(android_loop, context.allocator)
		testing.expect_value(t, os.symlink(android_dir, android_loop), nil)

		testing.expect_value(t, os.change_mode(crates_dir, os.perm(0o000)), nil)
		defer _ = os.change_mode(crates_dir, os.perm(0o755))

		testing.expect_value(t, os.change_mode(android_dir, os.perm(0o000)), nil)
		defer _ = os.change_mode(android_dir, os.perm(0o755))

		testing.expect_value(t, os.change_mode(tauri_dir, os.perm(0o000)), nil)
		defer _ = os.change_mode(tauri_dir, os.perm(0o755))

		res_fe, err_fe := walk_workspace(Walk_Options{
			root_dir          = root,
			include           = {"apps/desktop/frontend/**"},
			respect_gitignore = false,
			follow_symlinks   = true,
		}, context.allocator)
		testing.expect_value(t, err_fe, Walk_Error.None)
		defer walk_result_destroy(&res_fe)
		testing.expect_value(t, res_fe.skipped_symlink_cycles, u32(0))
		testing.expect_value(t, len(res_fe.entries), 3)
		if len(res_fe.entries) == 3 {
			testing.expect_value(t, res_fe.entries[0].rel_path, "apps/desktop/frontend/package.json")
			testing.expect_value(t, res_fe.entries[1].rel_path, "apps/desktop/frontend/src/main.ts")
			testing.expect_value(t, res_fe.entries[2].rel_path, "apps/desktop/frontend/src/nested/util.ts")
		}

		// Restore permissions before testing broad patterns below.
		_ = os.change_mode(crates_dir, os.perm(0o755))
		_ = os.change_mode(android_dir, os.perm(0o755))
		_ = os.change_mode(tauri_dir, os.perm(0o755))
		_ = os.remove(crates_loop)
		_ = os.remove(android_loop)
	}

	// 2. Verify all standard include patterns match identically to unpruned glob_match filtering.
	Pattern_Case :: struct {
		include:  []string,
		expected: []string,
	}
	cases := []Pattern_Case{
		{
			include = {"**/*.ts"},
			expected = {
				"apps/admin/src/app.ts",
				"apps/desktop/frontend/src/main.ts",
				"apps/desktop/frontend/src/nested/util.ts",
				"root.ts",
				"src/index.ts",
			},
		},
		{
			include  = {"src/**"},
			expected = {"src/index.ts"},
		},
		{
			include  = {"apps/*/src/**"},
			expected = {"apps/admin/src/app.ts"},
		},
		{
			include = {"apps/desktop/frontend/src/**"},
			expected = {
				"apps/desktop/frontend/src/main.ts",
				"apps/desktop/frontend/src/nested/util.ts",
			},
		},
		{
			include  = {"*.ts"},
			expected = {"root.ts"},
		},
	}

	for c in cases {
		res, werr := walk_workspace(Walk_Options{
			root_dir          = root,
			include           = c.include,
			respect_gitignore = false,
		}, context.allocator)
		testing.expect_value(t, werr, Walk_Error.None)
		defer walk_result_destroy(&res)

		testing.expect_value(t, len(res.entries), len(c.expected))
		if len(res.entries) == len(c.expected) {
			for exp, i in c.expected {
				testing.expect_value(t, res.entries[i].rel_path, exp)
			}
		}
	}
}
