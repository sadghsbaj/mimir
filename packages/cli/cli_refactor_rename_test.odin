package mimir_cli

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "mimir:arena"
import "mimir:source"
import sp "mimir:span"
import json "../json"

// =============================================================================
// End-to-End CLI Test Helpers for `_cmd_refactor_rename`
// =============================================================================

@(private = "file")
_rename_cli_make_ws :: proc(t: ^testing.T, tag: string) -> string {
	ns := time.to_unix_nanoseconds(time.now())
	pid := os.get_pid()
	dir := fmt.aprintf("/tmp/mimir-cli-rename-%s-%d-%d", tag, pid, ns, allocator = context.allocator)
	err := os.make_directory_all(dir)
	testing.expect_value(t, err, nil)

	// Minimal valid mimir.toml in workspace root so `config.load_config_discover` finds it.
	cfg_path, jerr := os.join_path({dir, "mimir.toml"}, context.allocator)
	testing.expect_value(t, jerr, nil)
	defer delete(cfg_path, context.allocator)
	werr := os.write_entire_file(
		cfg_path,
		"[workspace]\ninclude = [\"**/*\"]\nignore = [\".mimir/**\"]\nrespect_gitignore = true\nthreads = 0\n",
	)
	testing.expect_value(t, werr, nil)
	return dir
}

@(private = "file")
_rename_cli_cleanup_ws :: proc(dir: string) {
	if len(dir) == 0 {
		return
	}
	_ = os.remove_all(dir)
	delete(dir, context.allocator)
}

@(private = "file")
_rename_cli_write_file :: proc(t: ^testing.T, root, rel, content: string) {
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
_rename_cli_read_file :: proc(t: ^testing.T, root, rel: string) -> string {
	full, jerr := os.join_path({root, rel}, context.allocator)
	testing.expect_value(t, jerr, nil)
	defer delete(full, context.allocator)
	data, rerr := os.read_entire_file(full, context.allocator)
	testing.expect_value(t, rerr, nil)
	return string(data)
}

@(private = "file")
_run_rename_cli :: proc(
	cwd: string,
	args: []string,
) -> (
	code: Exit_Code,
	stdout_str: string,
	stderr_str: string,
) {
	out_sb: strings.Builder
	strings.builder_init(&out_sb, context.allocator)
	err_sb: strings.Builder
	strings.builder_init(&err_sb, context.allocator)

	io_ctx := Run_IO{
		stdout = strings.to_writer(&out_sb),
		stderr = strings.to_writer(&err_sb),
		cwd    = cwd,
	}
	code = _cmd_refactor_rename(args, io_ctx, context.allocator)
	stdout_str = strings.clone(strings.to_string(out_sb), context.allocator)
	stderr_str = strings.clone(strings.to_string(err_sb), context.allocator)
	strings.builder_destroy(&out_sb)
	strings.builder_destroy(&err_sb)
	return code, stdout_str, stderr_str
}

// Validate every non-empty line of `jsonl` strictly with Mimir's RFC 8259 JSON parser!
@(private = "file")
_expect_strict_rfc8259_jsonl :: proc(t: ^testing.T, jsonl: string) -> int {
	a: arena.Arena
	aerr := arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * 1024})
	testing.expect_value(t, aerr, nil)
	defer arena.destroy(&a)

	lines := 0
	rem := jsonl
	for len(rem) > 0 {
		line := rem
		if nl := strings.index_byte(rem, '\n'); nl >= 0 {
			line = rem[:nl]
			rem = rem[nl + 1:]
		} else {
			rem = ""
		}
		if len(line) == 0 {
			continue
		}
		arena.reset(&a)
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "line.jsonl", line, {})
		testing.expect_value(t, sf_err, nil)
		pres := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
		testing.expect(t, !pres.has_errors, "every JSONL line must be strict RFC 8259 valid JSON")
		testing.expect(t, pres.doc != nil, "parsed JSONL doc must not be nil")
		lines += 1
	}
	return lines
}

// =============================================================================
// CLI End-to-End Tests for `_cmd_refactor_rename`
// =============================================================================

@(test)
test_cli_refactor_rename_help_and_usage_errors :: proc(t: ^testing.T) {
	root := _rename_cli_make_ws(t, "help")
	defer _rename_cli_cleanup_ws(root)

	code, out, err_s := _run_rename_cli(root, {"--help"})
	defer delete(out, context.allocator)
	defer delete(err_s, context.allocator)
	testing.expect_value(t, code, Exit_Code.Ok)
	testing.expect(t, strings.contains(out, "usage: mimir refactor rename"), "help text expected")

	// Missing <newName> -> exit 2
	code2, out2, err2 := _run_rename_cli(root, {"onlyTarget"})
	defer delete(out2, context.allocator)
	defer delete(err2, context.allocator)
	testing.expect_value(t, code2, Exit_Code.Usage_Or_Config)
	testing.expect(t, len(err2) > 0, "stderr usage message expected")
}

@(test)
test_cli_refactor_rename_dry_run_and_strict_jsonl :: proc(t: ^testing.T) {
	root := _rename_cli_make_ws(t, "dryjson")
	defer _rename_cli_cleanup_ws(root)

	orig_lib := "export function calcTax(v: number) { return v * 0.2; }\n"
	orig_use := "import { calcTax } from \"./lib\";\nexport const x = calcTax(10);\nexport function dyn(o: any) { return o.calcTax(); }\n"
	_rename_cli_write_file(t, root, "src/lib.ts", orig_lib)
	_rename_cli_write_file(t, root, "src/use.ts", orig_use)

	// 1. `--dry-run` compact mode prints unified diff and writes 0 bytes to disk!
	c1, o1, e1 := _run_rename_cli(root, {"src/lib.ts#calcTax", "computeTax", "--dry-run"})
	defer delete(o1, context.allocator)
	defer delete(e1, context.allocator)
	testing.expect_value(t, c1, Exit_Code.Ok)
	testing.expect(t, strings.contains(o1, "[dry-run]"), "expected [dry-run] marker")
	testing.expect(t, strings.contains(o1, "skipped_heuristic:"), "expected skipped_heuristic section")
	testing.expect(t, strings.contains(o1, "--- a/src/lib.ts"), "expected unified diff header")
	testing.expect(t, strings.contains(o1, "+export function computeTax"), "expected unified diff hunk")

	still_lib := _rename_cli_read_file(t, root, "src/lib.ts")
	defer delete(still_lib, context.allocator)
	testing.expect_value(t, still_lib, orig_lib)

	// 2. Real `--json` execution emits strict RFC 8259 JSONL with rename/edit/skipped_heuristic/refactor_summary!
	c2, o2, e2 := _run_rename_cli(root, {"src/lib.ts#calcTax", "computeTax", "--json"})
	defer delete(o2, context.allocator)
	defer delete(e2, context.allocator)
	testing.expect_value(t, c2, Exit_Code.Ok)
	testing.expect_value(t, e2, "")

	n_lines := _expect_strict_rfc8259_jsonl(t, o2)
	testing.expect(t, n_lines >= 5, "expected rename + edits + skipped_heuristic + refactor_summary JSONL lines")
	testing.expect(t, strings.contains(o2, `"type":"rename"`), "expected rename header")
	testing.expect(t, strings.contains(o2, `"type":"edit"`), "expected edit records")
	testing.expect(t, strings.contains(o2, `"type":"skipped_heuristic"`), "expected skipped_heuristic record")
	testing.expect(t, strings.contains(o2, `"type":"refactor_summary"`), "expected refactor_summary record")

	got_lib := _rename_cli_read_file(t, root, "src/lib.ts")
	defer delete(got_lib, context.allocator)
	testing.expect_value(t, got_lib, "export function computeTax(v: number) { return v * 0.2; }\n")

	got_use := _rename_cli_read_file(t, root, "src/use.ts")
	defer delete(got_use, context.allocator)
	testing.expect_value(t, got_use, "import { computeTax } from \"./lib\";\nexport const x = computeTax(10);\nexport function dyn(o: any) { return o.calcTax(); }\n")
}

@(test)
test_cli_refactor_rename_ambiguous_collision_invalid_and_css :: proc(t: ^testing.T) {
	root := _rename_cli_make_ws(t, "errors")
	defer _rename_cli_cleanup_ws(root)

	_rename_cli_write_file(t, root, "src/a.ts", "export function dup() { return 1; }\nexport const existing = 2;\n")
	_rename_cli_write_file(t, root, "src/b.ts", "export function dup() { return 2; }\n")
	_rename_cli_write_file(t, root, "src/theme.css", ":root { --brand: #111; }\n.x { color: var(--brand); }\n")

	// 1. Ambiguous bare target under `--json` -> exit 1 + strict RFC 8259 JSONL disambiguation on stderr!
	c1, o1, e1 := _run_rename_cli(root, {"dup", "renamedDup", "--json"})
	defer delete(o1, context.allocator)
	defer delete(e1, context.allocator)
	testing.expect_value(t, c1, Exit_Code.Diag_Error)
	testing.expect_value(t, o1, "")
	n_disamb := _expect_strict_rfc8259_jsonl(t, e1)
	testing.expect_value(t, n_disamb, 2)
	testing.expect(t, strings.contains(e1, `"type":"disambiguate"`), "expected JSONL disambiguate records on stderr")

	// 2. Scope collision -> exit 1 + error on stderr, 0 bytes modified!
	c2, o2, e2 := _run_rename_cli(root, {"src/a.ts#dup", "existing"})
	defer delete(o2, context.allocator)
	defer delete(e2, context.allocator)
	testing.expect_value(t, c2, Exit_Code.Diag_Error)
	testing.expect(t, strings.contains(e2, "src/a.ts:2"), "expected exact file:line collision location on stderr")

	// 3. Invalid keyword -> exit 2
	c3, o3, e3 := _run_rename_cli(root, {"src/a.ts#dup", "return"})
	defer delete(o3, context.allocator)
	defer delete(e3, context.allocator)
	testing.expect_value(t, c3, Exit_Code.Usage_Or_Config)
	testing.expect(t, strings.contains(e3, "invalid new name"), "expected invalid new name error")

	// 4. CSS custom property rename directly via CLI without requiring `--`!
	c4, o4, e4 := _run_rename_cli(root, {"src/theme.css#--brand", "--accent"})
	defer delete(o4, context.allocator)
	defer delete(e4, context.allocator)
	testing.expect_value(t, c4, Exit_Code.Ok)
	testing.expect_value(t, e4, "")

	got_css := _rename_cli_read_file(t, root, "src/theme.css")
	defer delete(got_css, context.allocator)
	testing.expect_value(t, got_css, ":root { --accent: #111; }\n.x { color: var(--accent); }\n")
}

// =============================================================================
// Red-Team B2/B3: Symlink Escape, Path Escape, NUL Byte, Unknown/Typo Flags, Subdir CWD
// =============================================================================

@(test)
test_cli_refactor_rename_security_and_flag_hardening :: proc(t: ^testing.T) {
	root := _rename_cli_make_ws(t, "sec")
	defer _rename_cli_cleanup_ws(root)

	outside := _rename_cli_make_ws(t, "outside")
	defer _rename_cli_cleanup_ws(outside)

	orig_a := "export function foo() { return 1; }\n"
	orig_css := ":root { --brand: #111; }\n.x { color: var(--brand); }\n"
	_rename_cli_write_file(t, root, "src/a.ts", orig_a)
	_rename_cli_write_file(t, root, "src/tokens.css", orig_css)
	_rename_cli_write_file(t, outside, "secret.ts", "export function secret() { return 1; }\n")

	// Create symlink inside `root/src/escape.ts` -> `outside/secret.ts`!
	outside_secret, jerr1 := os.join_path({outside, "secret.ts"}, context.allocator)
	testing.expect_value(t, jerr1, nil)
	defer delete(outside_secret, context.allocator)
	link_path, jerr2 := os.join_path({root, "src/escape.ts"}, context.allocator)
	testing.expect_value(t, jerr2, nil)
	defer delete(link_path, context.allocator)
	testing.expect_value(t, os.symlink(outside_secret, link_path), nil)

	// 1. Symlink escape (`src/escape.ts#secret`) -> exit 2!
	c1, o1, e1 := _run_rename_cli(root, {"src/escape.ts#secret", "leaked"})
	defer delete(o1, context.allocator)
	defer delete(e1, context.allocator)
	testing.expect_value(t, c1, Exit_Code.Usage_Or_Config)
	testing.expect(t, strings.contains(e1, "escapes project root"), "expected symlink escape error")

	// 2. Relative `../outside.ts#foo` escape -> exit 2!
	c2, o2, e2 := _run_rename_cli(root, {"../outside.ts#foo", "bar"})
	defer delete(o2, context.allocator)
	defer delete(e2, context.allocator)
	testing.expect_value(t, c2, Exit_Code.Usage_Or_Config)
	testing.expect(t, strings.contains(e2, "escapes project root"), "expected path escape error")

	// 3. NUL byte in CLI arg -> exit 2!
	c3, o3, e3 := _run_rename_cli(root, {"src/a.ts\x00#foo", "bar"})
	defer delete(o3, context.allocator)
	defer delete(e3, context.allocator)
	testing.expect_value(t, c3, Exit_Code.Usage_Or_Config)
	testing.expect(t, strings.contains(e3, "NUL"), "expected NUL byte rejection")

	// 4. Unknown / typo flags (`--bogus`, `src/tokens.css#--brand --dryrun`) -> exit 2, 0 bytes written (B3)!
	c4, o4, e4 := _run_rename_cli(root, {"--bogus", "foo"})
	defer delete(o4, context.allocator)
	defer delete(e4, context.allocator)
	testing.expect_value(t, c4, Exit_Code.Usage_Or_Config)
	testing.expect(t, strings.contains(e4, "unknown flag"), "expected unknown flag error for --bogus")

	c5, o5, e5 := _run_rename_cli(root, {"src/tokens.css#--brand", "--dryrun"})
	defer delete(o5, context.allocator)
	defer delete(e5, context.allocator)
	testing.expect_value(t, c5, Exit_Code.Usage_Or_Config)
	testing.expect(t, strings.contains(e5, "unknown flag"), "expected unknown flag error for --dryrun typo")

	still_css := _rename_cli_read_file(t, root, "src/tokens.css")
	defer delete(still_css, context.allocator)
	testing.expect_value(t, still_css, orig_css)

	// 5. Explicit `--` separator works for bare CSS custom property target (`-- --brand --accent`)!
	c6, o6, e6 := _run_rename_cli(root, {"--", "--brand", "--accent"})
	defer delete(o6, context.allocator)
	defer delete(e6, context.allocator)
	testing.expect_value(t, c6, Exit_Code.Ok)

	got_css := _rename_cli_read_file(t, root, "src/tokens.css")
	defer delete(got_css, context.allocator)
	testing.expect_value(t, got_css, ":root { --accent: #111; }\n.x { color: var(--accent); }\n")

	// 6. Subdir `cwd` (`root/src`) with project-root-relative target `src/a.ts#foo` -> exit 0!
	sub_cwd, jerr3 := os.join_path({root, "src"}, context.allocator)
	testing.expect_value(t, jerr3, nil)
	defer delete(sub_cwd, context.allocator)
	c7, o7, e7 := _run_rename_cli(sub_cwd, {"src/a.ts#foo", "bar"})
	defer delete(o7, context.allocator)
	defer delete(e7, context.allocator)
	testing.expect_value(t, c7, Exit_Code.Ok)

	got_a := _rename_cli_read_file(t, root, "src/a.ts")
	defer delete(got_a, context.allocator)
	testing.expect_value(t, got_a, "export function bar() { return 1; }\n")

	// 7. BUG-4A-9: `--css-var` as `<newName>` works with `file:line` target WITHOUT requiring `--`!
	c8, o8, e8 := _run_rename_cli(root, {"src/tokens.css:1", "--brand-v2"})
	defer delete(o8, context.allocator)
	defer delete(e8, context.allocator)
	testing.expect_value(t, c8, Exit_Code.Ok)
	testing.expect_value(t, e8, "")
	got_css2 := _rename_cli_read_file(t, root, "src/tokens.css")
	defer delete(got_css2, context.allocator)
	testing.expect_value(t, got_css2, ":root { --brand-v2: #111; }\n.x { color: var(--brand-v2); }\n")

	// 8. BUG-4A-10: `--json` emits strict RFC 8259 JSONL error objects on ALL error paths (never raw `error: ...`)!
	{
		cj1, oj1, ej1 := _run_rename_cli(root, {"src/a.ts#nonexistent", "newSym", "--json"})
		defer delete(oj1, context.allocator)
		defer delete(ej1, context.allocator)
		testing.expect_value(t, cj1, Exit_Code.Diag_Error)
		testing.expect_value(t, oj1, "")
		testing.expect_value(t, _expect_strict_rfc8259_jsonl(t, ej1), 1)
		testing.expect(t, strings.contains(ej1, `"type":"error"`))
		testing.expect(t, strings.contains(ej1, `"code":"not_found"`))

		cj2, oj2, ej2 := _run_rename_cli(root, {"src/a.ts#bar", "return", "--json"})
		defer delete(oj2, context.allocator)
		defer delete(ej2, context.allocator)
		testing.expect_value(t, cj2, Exit_Code.Usage_Or_Config)
		testing.expect_value(t, oj2, "")
		testing.expect_value(t, _expect_strict_rfc8259_jsonl(t, ej2), 1)
		testing.expect(t, strings.contains(ej2, `"code":"invalid_new_name"`))

		cj3, oj3, ej3 := _run_rename_cli(root, {"--bogus", "bar", "--json"})
		defer delete(oj3, context.allocator)
		defer delete(ej3, context.allocator)
		testing.expect_value(t, cj3, Exit_Code.Usage_Or_Config)
		testing.expect_value(t, oj3, "")
		testing.expect_value(t, _expect_strict_rfc8259_jsonl(t, ej3), 1)
		testing.expect(t, strings.contains(ej3, `"code":"usage_error"`))
	}
}
