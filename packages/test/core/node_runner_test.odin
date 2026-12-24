#+vet explicit-allocators
package test_core

import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"

@(test)
test_parse_node_version_supports_transform_types :: proc(t: ^testing.T) {
	testing.expect(t, !parse_node_version_supports_transform_types(""))
	testing.expect(t, !parse_node_version_supports_transform_types("invalid"))
	testing.expect(t, !parse_node_version_supports_transform_types("v20.18.0\n"))
	testing.expect(t, !parse_node_version_supports_transform_types("v22.6.9"))
	testing.expect(t, parse_node_version_supports_transform_types("v22.7.0"))
	testing.expect(t, parse_node_version_supports_transform_types("v22.23.4\n"))
	testing.expect(t, parse_node_version_supports_transform_types("v23.0.0"))
	testing.expect(t, parse_node_version_supports_transform_types("24.1.2"))
}

@(test)
test_should_enable_node_transform_types :: proc(t: ^testing.T) {
	ts_targets := [1]string{"tests/machine.test.ts"}
	mts_targets := [1]string{"tests/machine.test.mts"}
	js_targets := [1]string{"src/math.test.mjs"}
	dir_targets := [1]string{"tests"}
	setup := [1]string{"scripts/ts-resolve-hook.mjs"}

	// Auto-discovery (empty targets) enables transform types by default.
	testing.expect(t, should_enable_node_transform_types(nil, nil, ""))
	// Explicit TS/directory targets or setup_files enable transform types.
	testing.expect(t, should_enable_node_transform_types(ts_targets[:], nil, ""))
	testing.expect(t, should_enable_node_transform_types(mts_targets[:], nil, ""))
	testing.expect(t, should_enable_node_transform_types(dir_targets[:], nil, ""))
	testing.expect(t, should_enable_node_transform_types(js_targets[:], setup[:], ""))
	// Pure JS explicit target without setup_files skips transform types.
	testing.expect(t, !should_enable_node_transform_types(js_targets[:], nil, ""))
	// Explicit NODE_OPTIONS opt-out is always respected.
	testing.expect(t, !should_enable_node_transform_types(ts_targets[:], setup[:], "--no-experimental-transform-types"))
}

@(test)
test_normalize_node_import_specifier_and_build_args :: proc(t: ^testing.T) {
	alloc := context.allocator

	s1, ok1 := normalize_node_import_specifier("scripts/ts-resolve-hook.mjs", alloc)
	defer delete(s1, alloc)
	testing.expect(t, ok1)
	testing.expect_value(t, s1, "./scripts/ts-resolve-hook.mjs")

	s2, ok2 := normalize_node_import_specifier("./scripts/ts-resolve-hook.mjs", alloc)
	defer delete(s2, alloc)
	testing.expect(t, ok2)
	testing.expect_value(t, s2, "./scripts/ts-resolve-hook.mjs")

	s3, ok3 := normalize_node_import_specifier("/abs/setup.mjs", alloc)
	defer delete(s3, alloc)
	testing.expect(t, ok3)
	testing.expect_value(t, s3, "/abs/setup.mjs")

	s4, ok4 := normalize_node_import_specifier("file:///repo/setup.mjs", alloc)
	defer delete(s4, alloc)
	testing.expect(t, ok4)
	testing.expect_value(t, s4, "file:///repo/setup.mjs")

	setup_files := [2]string{"scripts/ts-resolve-hook.mjs", "tests/setup.ts"}
	targets := [2]string{"tests/router.test.ts", "-dash.test.ts"}
	argv, aok := build_node_test_args(
		Node_Test_Arg_Options{
			node_bin               = "/usr/bin/node",
			setup_files            = setup_files[:],
			targets                = targets[:],
			filter_pattern         = "router",
			enable_transform_types = true,
		},
		alloc,
	)
	testing.expect(t, aok)
	defer destroy_string_slice(argv, alloc)

	expected := [?]string{
		"/usr/bin/node",
		"--experimental-transform-types",
		"--import",
		"./scripts/ts-resolve-hook.mjs",
		"--import",
		"./tests/setup.ts",
		"--test",
		"--test-reporter=tap",
		"--test-name-pattern",
		"router",
		"tests/router.test.ts",
		"./-dash.test.ts",
	}
	testing.expect_value(t, len(argv), len(expected))
	if len(argv) == len(expected) {
		for exp, i in expected {
			testing.expect_value(t, argv[i], exp)
		}
	}
}

@(test)
test_extract_node_stderr_error_ts_syntax_and_stack :: proc(t: ^testing.T) {
	alloc := context.allocator
	a: arena.Arena
	testing.expect(t, arena.init(&a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
	}) == nil)
	defer arena.destroy(&a)

	// 1. Node 22 ERR_UNSUPPORTED_TYPESCRIPT_SYNTAX (all `at` frames are node:internal/*,
	//    real location is in the `file:///...ts:9` header line!).
	ts_err_text := strings.join({
		"(node:31) ExperimentalWarning: Transform Types is an experimental feature",
		"(Use `node --trace-warnings ...` to show where the warning was created)",
		"node:internal/modules/run_main:123",
		"    triggerUncaughtException(",
		"    ^",
		"file:///repo/src/domain/core-events.ts:9",
		"  > export enum EventPriority {",
		"SyntaxError [ERR_UNSUPPORTED_TYPESCRIPT_SYNTAX]: TypeScript enum is not supported in strip-only mode",
		"    at parseTypeScript (node:internal/modules/typescript:63:40)",
		"    at ModuleLoader.loadAndTranslate (node:internal/modules/esm/loader:617:12)",
		"Node.js v22.23.4",
	}, "\n", alloc)
	defer delete(ts_err_text, alloc)

	se := extract_node_stderr_error_from_text(&a, ts_err_text, "/repo", alloc)
	testing.expect(t, se.found)
	testing.expect_value(t, se.kind, Failure_Kind.Transform_Error)
	testing.expect_value(t, se.file, "src/domain/core-events.ts")
	testing.expect_value(t, se.line, u32(9))
	testing.expect(t, strings.contains(se.message, "ERR_UNSUPPORTED_TYPESCRIPT_SYNTAX"))
	testing.expect_value(t, len(se.frames), 1)
	if len(se.frames) == 1 {
		testing.expect_value(t, se.frames[0].file, "src/domain/core-events.ts")
		testing.expect_value(t, se.frames[0].line, u32(9))
	}

	// 2. Module load failure with user stack frame (`ERR_MODULE_NOT_FOUND` / runtime throw).
	mod_err_text := strings.join({
		"Error [ERR_MODULE_NOT_FOUND]: Cannot find package '@mono/core' imported from /repo/tests/router.test.ts",
		"    at Object.getPackageJSONURL (node:internal/modules/package_json_reader:266:9)",
		"    at loadApp (file:///repo/src/app.ts:42:11)",
	}, "\n", alloc)
	defer delete(mod_err_text, alloc)

	se2 := extract_node_stderr_error_from_text(&a, mod_err_text, "/repo", alloc)
	testing.expect(t, se2.found)
	testing.expect_value(t, se2.kind, Failure_Kind.Suite_Error)
	testing.expect(t, strings.contains(se2.message, "ERR_MODULE_NOT_FOUND"))
	testing.expect_value(t, len(se2.frames), 1)
	if len(se2.frames) == 1 {
		testing.expect_value(t, se2.frames[0].file, "src/app.ts")
		testing.expect_value(t, se2.frames[0].line, u32(42))
		testing.expect_value(t, se2.frames[0].col, u32(11))
		testing.expect_value(t, se2.frames[0].func, "loadApp")
	}

	// 3. Warning-only stderr returns found = false.
	warn_only := "(node:12) ExperimentalWarning: Transform Types is an experimental feature\nNode.js v22.23.4\n"
	se3 := extract_node_stderr_error_from_text(&a, warn_only, "/repo", alloc)
	testing.expect(t, !se3.found)
}
