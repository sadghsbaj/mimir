#+vet explicit-allocators
package mimir_cli

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
_TS_Test_Capture :: struct {
	code:   Exit_Code,
	stdout: string,
	stderr: string,
	out_sb: strings.Builder,
	err_sb: strings.Builder,
}

@(private = "file", require_results)
_ts_run_capture :: proc(
	args: []string,
	cwd: string,
	allocator: mem.Allocator,
) -> _TS_Test_Capture {
	cap: _TS_Test_Capture
	strings.builder_init(&cap.out_sb, allocator)
	strings.builder_init(&cap.err_sb, allocator)

	io_ctx := Run_IO{
		stdout = strings.to_writer(&cap.out_sb),
		stderr = strings.to_writer(&cap.err_sb),
		cwd    = cwd,
	}
	cap.code = run(args, io_ctx, allocator)
	cap.stdout = strings.to_string(cap.out_sb)
	cap.stderr = strings.to_string(cap.err_sb)
	return cap
}

@(private = "file")
_ts_capture_destroy :: proc(cap: ^_TS_Test_Capture) {
	strings.builder_destroy(&cap.out_sb)
	strings.builder_destroy(&cap.err_sb)
	cap^ = {}
}

@(private = "file")
_ts_write_file :: proc(t: ^testing.T, dir: string, rel_parts: []string, content: string, alloc: mem.Allocator) {
	parts, p_err := make([]string, len(rel_parts) + 1, alloc)
	testing.expect_value(t, p_err, mem.Allocator_Error.None)
	defer delete(parts, alloc)
	parts[0] = dir
	for i in 0 ..< len(rel_parts) {
		parts[i + 1] = rel_parts[i]
	}
	full, j_err := os.join_path(parts, alloc)
	testing.expect_value(t, j_err, mem.Allocator_Error.None)
	defer delete(full, alloc)

	parent := os.dir(full)
	if len(parent) > 0 {
		_ = os.make_directory_all(parent)
	}
	w_err := os.write_entire_file_from_string(full, content)
	testing.expect_value(t, w_err, nil)
}

@(private = "file")
NODE_TIMERS_STUB_DTS :: `declare module "node:timers" {
	global {
		namespace NodeJS {
			interface Timeout {
				ref(): this;
				unref(): this;
				close(): this;
			}
		}
		function setInterval<TArgs extends any[]>(
			callback: (...args: TArgs) => void,
			delay?: number,
			...args: TArgs
		): NodeJS.Timeout;
		function setInterval(callback: (_: void) => void, delay?: number): NodeJS.Timeout;
		function clearInterval(id: NodeJS.Timeout | undefined): void;
	}
}
`

// Bug Report #4 regression: monorepo with `check.tsconfig = ""` (NO root `tsconfig.json`),
// per-package `apps/server/tsconfig.json` extending `../../tsconfig.base.json` with
// `lib: ["ES2022"], types: ["node"]`. Both `mimir check apps/server/src` and `mimir check`
// MUST discover `apps/server/tsconfig.json`, omit `lib.dom.d.ts`, type `setInterval` as
// `NodeJS.Timeout`, and enforce inherited `noUncheckedIndexedAccess: true`.
@(test)
test_cli_check_monorepo_node_timers_no_dom_lib :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-r4-node-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	_ts_write_file(t, tmp_root, {"mimir.toml"}, `[workspace]
include = ["apps/**", "packages/**"]
ignore = [".git/**", "node_modules/**", "dist/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = ""
svelte = false
astro = false
jsx = false
skip_lib_check = true
warnings_as_errors = false
`, alloc)

	_ts_write_file(t, tmp_root, {"tsconfig.base.json"}, `{
  "compilerOptions": {
    "target": "ES2022",
    "module": "ESNext",
    "moduleResolution": "Bundler",
    "strict": true,
    "noUncheckedIndexedAccess": true,
    "noEmit": true
  }
}
`, alloc)

	_ts_write_file(t, tmp_root, {"apps", "server", "tsconfig.json"}, `{
  "extends": "../../tsconfig.base.json",
  "compilerOptions": { "lib": ["ES2022"], "types": ["node"] },
  "include": ["src"]
}
`, alloc)

	_ts_write_file(t, tmp_root, {"apps", "server", "node_modules", "@types", "node", "index.d.ts"}, NODE_TIMERS_STUB_DTS, alloc)

	_ts_write_file(t, tmp_root, {"apps", "server", "src", "example.ts"}, `const timer: NodeJS.Timeout = setInterval(() => {}, 1000);
clearInterval(timer);
`, alloc)

	// 1. Scoped positional check (`mimir check apps/server/src`) -> 0 errors.
	{
		c := _ts_run_capture({"check", "apps/server/src"}, tmp_root, alloc)
		defer _ts_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "mimir check apps/server/src must pass, got stdout=%q stderr=%q", c.stdout, c.stderr)
	}

	// 2. Workspace-wide check (`mimir check`) -> 0 errors.
	{
		c := _ts_run_capture({"check"}, tmp_root, alloc)
		defer _ts_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "mimir check must pass, got stdout=%q stderr=%q", c.stdout, c.stderr)
	}

	// 3. Negative checks proving `setInterval` really returns `NodeJS.Timeout` (not `number`/`any`),
	//    DOM is NOT loaded (`window` is undefined), and inherited `noUncheckedIndexedAccess` IS active.
	_ts_write_file(t, tmp_root, {"apps", "server", "src", "negative.ts"}, `const asNum: number = setInterval(() => {}, 1000);
const w = window;
const arr: number[] = [1, 2, 3];
const elem: number = arr[0];
export { asNum, w, elem };
`, alloc)
	{
		c := _ts_run_capture({"check", "apps/server/src/negative.ts"}, tmp_root, alloc)
		defer _ts_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expectf(t, strings.contains(c.stdout, "negative.ts:1:") && strings.contains(c.stdout, "T3131"), "setInterval must NOT be assignable to number, got:\n%s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, "negative.ts:2:") && strings.contains(c.stdout, "T3116"), "window must NOT exist without DOM lib, got:\n%s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, "negative.ts:4:") && strings.contains(c.stdout, "T3131"), "noUncheckedIndexedAccess from tsconfig.base.json must be enforced, got:\n%s", c.stdout)
	}
}

// Multi-package monorepo with `check.tsconfig = ""` (NO root `tsconfig.json`):
// `apps/server` uses ES2022 + @types/node (`setInterval -> NodeJS.Timeout`),
// `apps/web` uses ES2022 + DOM (`setInterval -> number`, `document: Document`),
// and `apps/server/start.mjs` imports `./src/server.ts` without cross-package lib pollution.
@(test)
test_cli_check_monorepo_multi_package_isolated_libs :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-r4-mono-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	_ts_write_file(t, tmp_root, {"mimir.toml"}, `[workspace]
include = ["apps/**"]
ignore = [".git/**", "node_modules/**", "dist/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = ""
svelte = false
astro = false
jsx = false
skip_lib_check = true
warnings_as_errors = false
`, alloc)

	_ts_write_file(t, tmp_root, {"tsconfig.base.json"}, `{
  "compilerOptions": {
    "target": "ES2022",
    "module": "ESNext",
    "moduleResolution": "Bundler",
    "strict": true,
    "noEmit": true
  }
}
`, alloc)

	_ts_write_file(t, tmp_root, {"apps", "server", "tsconfig.json"}, `{
  "extends": "../../tsconfig.base.json",
  "compilerOptions": { "lib": ["ES2022"], "types": ["node"] },
  "include": ["src"]
}
`, alloc)
	_ts_write_file(t, tmp_root, {"apps", "server", "node_modules", "@types", "node", "index.d.ts"}, NODE_TIMERS_STUB_DTS, alloc)
	_ts_write_file(t, tmp_root, {"apps", "server", "src", "server.ts"}, `export function boot(): NodeJS.Timeout {
  const timer: NodeJS.Timeout = setInterval(() => {}, 1000);
  clearInterval(timer);
  return timer;
}
`, alloc)
	_ts_write_file(t, tmp_root, {"apps", "server", "start.mjs"}, `import { boot } from "./src/server.ts";
boot();
`, alloc)

	_ts_write_file(t, tmp_root, {"apps", "web", "tsconfig.json"}, `{
  "extends": "../../tsconfig.base.json",
  "compilerOptions": { "lib": ["ES2022", "DOM"], "types": [] },
  "include": ["src"]
}
`, alloc)
	_ts_write_file(t, tmp_root, {"apps", "web", "src", "web.ts"}, `const id: number = setInterval(() => {}, 1000);
clearInterval(id);
const title: string = document.title;
export { id, title };
`, alloc)

	// 1. Workspace-wide check runs both packages with isolated libs via shared Lib_Cache.
	{
		c := _ts_run_capture({"check"}, tmp_root, alloc)
		defer _ts_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "workspace mimir check must pass across server (node) and web (dom), got stdout=%q stderr=%q", c.stdout, c.stderr)
	}

	// 2. Multi-package positional args (`mimir check apps/server/src apps/web/src`).
	{
		c := _ts_run_capture({"check", "apps/server/src", "apps/web/src"}, tmp_root, alloc)
		defer _ts_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "multi-package positional check must pass, got stdout=%q stderr=%q", c.stdout, c.stderr)
	}

	// 3. Individual package positional args.
	{
		c := _ts_run_capture({"check", "apps/server/src"}, tmp_root, alloc)
		defer _ts_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "server positional check must pass, got stdout=%q stderr=%q", c.stdout, c.stderr)
	}
	{
		c := _ts_run_capture({"check", "apps/web/src"}, tmp_root, alloc)
		defer _ts_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "web positional check must pass, got stdout=%q stderr=%q", c.stdout, c.stderr)
	}
}

// Solution-style sub-package `tsconfig.json` (`files: []` + `references`) auto-discovered
// when `mimir.toml` has `tsconfig = ""`.
@(test)
test_cli_check_monorepo_solution_tsconfig_auto_discovery :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-r4-sol-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	_ts_write_file(t, tmp_root, {"mimir.toml"}, `[workspace]
include = ["apps/**"]
ignore = [".git/**", "node_modules/**", "dist/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = ""
svelte = false
astro = false
jsx = false
skip_lib_check = true
warnings_as_errors = false
`, alloc)

	_ts_write_file(t, tmp_root, {"apps", "web", "tsconfig.json"}, `{
  "files": [],
  "references": [
    { "path": "./tsconfig.app.json" },
    { "path": "./tsconfig.node.json" }
  ]
}
`, alloc)
	_ts_write_file(t, tmp_root, {"apps", "web", "tsconfig.app.json"}, `{
  "compilerOptions": { "target": "ES2022", "lib": ["ES2022", "DOM"], "types": [], "strict": true, "noEmit": true },
  "include": ["src"]
}
`, alloc)
	_ts_write_file(t, tmp_root, {"apps", "web", "tsconfig.node.json"}, `{
  "compilerOptions": { "target": "ES2022", "lib": ["ES2022"], "types": ["node"], "strict": true, "noEmit": true },
  "include": ["vite.config.ts"]
}
`, alloc)
	_ts_write_file(t, tmp_root, {"apps", "web", "node_modules", "@types", "node", "index.d.ts"}, NODE_TIMERS_STUB_DTS, alloc)
	_ts_write_file(t, tmp_root, {"apps", "web", "src", "app.ts"}, `export const id: number = setInterval(() => {}, 1000);
export const title: string = document.title;
`, alloc)
	_ts_write_file(t, tmp_root, {"apps", "web", "vite.config.ts"}, `export const timer: NodeJS.Timeout = setInterval(() => {}, 1000);
clearInterval(timer);
`, alloc)

	{
		c := _ts_run_capture({"check"}, tmp_root, alloc)
		defer _ts_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "solution-style sub-package check must pass, got stdout=%q stderr=%q", c.stdout, c.stderr)
	}
	{
		c := _ts_run_capture({"check", "apps/web/vite.config.ts"}, tmp_root, alloc)
		defer _ts_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "scoped check of vite.config.ts must match tsconfig.node.json, got stdout=%q stderr=%q", c.stdout, c.stderr)
	}
}
