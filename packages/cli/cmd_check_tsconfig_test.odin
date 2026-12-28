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

@(private = "file")
REACT_JSX_RUNTIME_STUB_DTS :: `export namespace JSX {
	export interface Element {
		__reactElement: true;
	}
	export interface IntrinsicElements {
		div: { title?: string; children?: any };
		span: { label: string };
	}
}
`

// Polyglot repo (NO root `package.json`, NO root `tsconfig.json`) with a nested React TSX
// frontend under `apps/desktop/frontend/` using `jsx: "react-jsx"` and `@/*` path aliases.
// Both `mimir check` (workspace-walk) and `mimir check apps/desktop/frontend/src/App.tsx`
// MUST auto-discover `apps/desktop/frontend/tsconfig.json` when `[check].tsconfig = ""`.
@(test)
test_cli_check_polyglot_react_tsx_frontend :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-poly-tsx-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	_ts_write_file(t, tmp_root, {"mimir.toml"}, `[workspace]
include = ["apps/desktop/frontend/**"]
ignore = [".git/**", "node_modules/**", "dist/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = ""
svelte = false
astro = false
jsx = true
skip_lib_check = true
warnings_as_errors = false
`, alloc)

	_ts_write_file(t, tmp_root, {"apps", "desktop", "frontend", "tsconfig.json"}, `{
  "compilerOptions": {
    "target": "ES2022",
    "module": "ESNext",
    "moduleResolution": "Bundler",
    "jsx": "react-jsx",
    "strict": true,
    "noEmit": true,
    "baseUrl": ".",
    "paths": {
      "@/*": ["./src/*"]
    }
  },
  "include": ["src"]
}
`, alloc)

	_ts_write_file(t, tmp_root, {"apps", "desktop", "frontend", "node_modules", "react", "jsx-runtime.d.ts"}, REACT_JSX_RUNTIME_STUB_DTS, alloc)

	_ts_write_file(t, tmp_root, {"apps", "desktop", "frontend", "src", "utils", "greet.ts"}, `export function formatGreeting(name: string): string {
  return "Hello " + name;
}
`, alloc)

	_ts_write_file(t, tmp_root, {"apps", "desktop", "frontend", "src", "App.tsx"}, `import { formatGreeting } from "@/utils/greet";

export function App() {
  return (
    <div title={formatGreeting("Mimir")}>
      <span label="ready" />
    </div>
  );
}
`, alloc)

	// 1. Workspace-wide check passes cleanly with `jsx: "react-jsx"` and `@/*` path mapping.
	{
		c := _ts_run_capture({"check"}, tmp_root, alloc)
		defer _ts_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "polyglot workspace check must pass, got stdout=%q stderr=%q", c.stdout, c.stderr)
	}

	// 2. Scoped positional check passes cleanly.
	{
		c := _ts_run_capture({"check", "apps/desktop/frontend/src/App.tsx"}, tmp_root, alloc)
		defer _ts_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "polyglot scoped check must pass, got stdout=%q stderr=%q", c.stdout, c.stderr)
	}

	// 3. Negative check proving `react-jsx` JSX intrinsic prop type checking is genuinely active.
	_ts_write_file(t, tmp_root, {"apps", "desktop", "frontend", "src", "Bad.tsx"}, `export function Bad() {
  return <span label={123} />;
}
`, alloc)
	{
		c := _ts_run_capture({"check", "apps/desktop/frontend/src/Bad.tsx"}, tmp_root, alloc)
		defer _ts_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expectf(t, strings.contains(c.stdout, "Bad.tsx:2:") && strings.contains(c.stdout, "T3131"), "expected JSX prop type mismatch T3131, got:\n%s", c.stdout)
	}
}

// Actionable UX hint when `mimir.toml` has `[check].tsconfig = "tsconfig.json"` at a polyglot
// root where no root `tsconfig.json` exists, but a sub-package `tsconfig.json` does exist.
@(test)
test_cli_check_polyglot_missing_root_tsconfig_actionable_hint :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-poly-hint-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	_ts_write_file(t, tmp_root, {"mimir.toml"}, `[workspace]
include = ["apps/desktop/frontend/**"]
ignore = [".git/**", "node_modules/**", "dist/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = "tsconfig.json"
svelte = false
astro = false
jsx = true
skip_lib_check = true
warnings_as_errors = false
`, alloc)

	_ts_write_file(t, tmp_root, {"apps", "desktop", "frontend", "tsconfig.json"}, `{
  "compilerOptions": { "target": "ES2022", "jsx": "react-jsx", "strict": true },
  "include": ["src"]
}
`, alloc)
	_ts_write_file(t, tmp_root, {"apps", "desktop", "frontend", "src", "App.tsx"}, `export const x = 1;`, alloc)

	expected_hint := `hint: found sub-package tsconfig (e.g. apps/desktop/frontend/tsconfig.json); set [check].tsconfig = "" for automatic per-package tsconfig discovery`

	// 1. Workspace mode (`mimir check`) emits error + actionable sub-package hint.
	{
		c := _ts_run_capture({"check"}, tmp_root, alloc)
		defer _ts_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expectf(t, strings.contains(c.stderr, "error: tsconfig not found:"), "expected tsconfig not found error, got stderr=%q", c.stderr)
		testing.expectf(t, strings.contains(c.stderr, expected_hint), "expected actionable sub-package hint in workspace mode, got stderr=%q", c.stderr)
	}

	// 2. Scoped positional mode (`mimir check apps/desktop/frontend/src/App.tsx`) also emits the hint.
	{
		c := _ts_run_capture({"check", "apps/desktop/frontend/src/App.tsx"}, tmp_root, alloc)
		defer _ts_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expectf(t, strings.contains(c.stderr, "error: tsconfig not found:"), "expected tsconfig not found error, got stderr=%q", c.stderr)
		testing.expectf(t, strings.contains(c.stderr, expected_hint), "expected actionable sub-package hint in scoped mode, got stderr=%q", c.stderr)
	}

	// 3. Negative case: when NO sub-package tsconfig exists, do NOT emit the sub-package hint.
	plain_root, plain_err := os.make_directory_temp("", "mimir-cli-poly-nohint-*", alloc)
	testing.expect_value(t, plain_err, nil)
	defer {
		_ = os.remove_all(plain_root)
		delete(plain_root, alloc)
	}
	_ts_write_file(t, plain_root, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**", "dist/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = "tsconfig.json"
svelte = false
astro = false
jsx = false
skip_lib_check = true
warnings_as_errors = false
`, alloc)
	_ts_write_file(t, plain_root, {"src", "plain.ts"}, `export const a = 1;`, alloc)
	{
		c := _ts_run_capture({"check"}, plain_root, alloc)
		defer _ts_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expectf(t, strings.contains(c.stderr, "error: tsconfig not found:"), "expected tsconfig not found error, got stderr=%q", c.stderr)
		testing.expectf(t, !strings.contains(c.stderr, "found sub-package tsconfig"), "must NOT emit sub-package hint when none exist, got stderr=%q", c.stderr)
	}
}

// Gap A + Gap B regression:
// - Gap A: polyglot Astro frontend (`apps/docs/package.json` depends on `"astro"`, NO root
//   `package.json`) loads the Astro prelude in single-group check paths.
// - Gap B: per-group `node_modules/typescript/lib` under `apps/subpkg/` is probed before
//   root/embedded libs when `[check].lib_dir == ""`.
@(test)
test_cli_check_polyglot_astro_prelude_and_per_group_lib_dir :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Gap A: Polyglot Astro frontend without root package.json (single-group workspace & scoped).
	{
		astro_root, tmp_err := os.make_directory_temp("", "mimir-cli-poly-astro-*", alloc)
		testing.expect_value(t, tmp_err, nil)
		defer {
			_ = os.remove_all(astro_root)
			delete(astro_root, alloc)
		}

		_ts_write_file(t, astro_root, {"mimir.toml"}, `[workspace]
include = ["apps/docs/**"]
ignore = [".git/**", "node_modules/**", "dist/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = ""
svelte = false
astro = true
jsx = false
skip_lib_check = true
warnings_as_errors = false
`, alloc)
		_ts_write_file(t, astro_root, {"apps", "docs", "package.json"}, `{
  "name": "docs",
  "dependencies": { "astro": "^5.0.0" }
}
`, alloc)
		_ts_write_file(t, astro_root, {"apps", "docs", "tsconfig.json"}, `{
  "compilerOptions": { "target": "ES2022", "strict": true, "noEmit": true },
  "include": ["src"]
}
`, alloc)
		_ts_write_file(t, astro_root, {"apps", "docs", "src", "env-helper.ts"}, `export const isSsr: boolean = import.meta.env.SSR;
export const locals: App.Locals = {};
`, alloc)

		c_ws := _ts_run_capture({"check"}, astro_root, alloc)
		defer _ts_capture_destroy(&c_ws)
		testing.expectf(t, c_ws.code == .Ok, "polyglot Astro workspace check must load Astro prelude via load_cfg.base_dir, got stdout=%q stderr=%q", c_ws.stdout, c_ws.stderr)

		c_sc := _ts_run_capture({"check", "apps/docs/src/env-helper.ts"}, astro_root, alloc)
		defer _ts_capture_destroy(&c_sc)
		testing.expectf(t, c_sc.code == .Ok, "polyglot Astro scoped check must load Astro prelude via load_cfg.base_dir, got stdout=%q stderr=%q", c_sc.stdout, c_sc.stderr)
	}

	// Gap B: Per-group `node_modules/typescript/lib` detected under sub-package directory.
	{
		lib_root, tmp_err := os.make_directory_temp("", "mimir-cli-poly-libdir-*", alloc)
		testing.expect_value(t, tmp_err, nil)
		defer {
			_ = os.remove_all(lib_root)
			delete(lib_root, alloc)
		}

		_ts_write_file(t, lib_root, {"mimir.toml"}, `[workspace]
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

		_ts_write_file(t, lib_root, {"apps", "subpkg", "tsconfig.json"}, `{
  "compilerOptions": { "target": "ES5", "lib": ["ES5"], "strict": true, "noEmit": true },
  "include": ["src"]
}
`, alloc)
		_ts_write_file(t, lib_root, {"apps", "subpkg", "node_modules", "typescript", "lib", "lib.es5.d.ts"}, `interface Object {}
interface Function {}
interface String {}
interface Boolean {}
interface Number {}
interface RegExp {}
interface IArguments {}
interface Array<T> { length: number; }
declare const __MIMIR_SUBPKG_LIB_MARKER__: string;
`, alloc)
		_ts_write_file(t, lib_root, {"apps", "subpkg", "src", "index.ts"}, `export const marker: string = __MIMIR_SUBPKG_LIB_MARKER__;
`, alloc)

		// 1. Single-group workspace & scoped check use apps/subpkg/node_modules/typescript/lib.
		c_ws := _ts_run_capture({"check"}, lib_root, alloc)
		defer _ts_capture_destroy(&c_ws)
		testing.expectf(t, c_ws.code == .Ok, "single-group workspace check must probe subpkg node_modules/typescript/lib, got stdout=%q stderr=%q", c_ws.stdout, c_ws.stderr)

		c_sc := _ts_run_capture({"check", "apps/subpkg/src/index.ts"}, lib_root, alloc)
		defer _ts_capture_destroy(&c_sc)
		testing.expectf(t, c_sc.code == .Ok, "single-group scoped check must probe subpkg node_modules/typescript/lib, got stdout=%q stderr=%q", c_sc.stdout, c_sc.stderr)

		// 2. Multi-group check: add a second package with NO node_modules (uses embedded libs!)
		//    and verify BOTH packages pass with isolated Lib_Caches.
		_ts_write_file(t, lib_root, {"apps", "other", "tsconfig.json"}, `{
  "compilerOptions": { "target": "ES2022", "lib": ["ES2022"], "strict": true, "noEmit": true },
  "include": ["src"]
}
`, alloc)
		_ts_write_file(t, lib_root, {"apps", "other", "src", "other.ts"}, `export const m = new Map<string, number>();
`, alloc)

		c_multi := _ts_run_capture({"check"}, lib_root, alloc)
		defer _ts_capture_destroy(&c_multi)
		testing.expectf(t, c_multi.code == .Ok, "multi-group check must isolate subpkg lib_dir and embedded libs, got stdout=%q stderr=%q", c_multi.stdout, c_multi.stderr)
	}
}
