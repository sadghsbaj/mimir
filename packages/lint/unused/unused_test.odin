#+vet explicit-allocators
package lint_unused

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import lint_core "mimir_lint:core"

// =============================================================================
// Test Fixture Helpers (Zero Leaks, OS-Portable Temp Project Dirs)
// =============================================================================

@(private = "file")
_make_temp_project :: proc(t: ^testing.T, name: string) -> string {
	tmp_base, tmp_err := os.temp_dir(context.allocator)
	testing.expect(t, tmp_err == nil, "failed to get temp_dir")
	defer delete(tmp_base, context.allocator)

	dir := fmt.aprintf("%s/mimir_unused_test_%d_%s", tmp_base, os.get_pid(), name, allocator = context.allocator)
	_ = os.remove_all(dir)
	err := os.make_directory_all(dir)
	testing.expect(t, err == nil, "failed to create temp project directory")
	return dir
}

@(private = "file")
_cleanup_temp_project :: proc(dir: string) {
	_ = os.remove_all(dir)
	delete(dir, context.allocator)
}

@(private = "file")
_write_project_file :: proc(t: ^testing.T, root: string, rel_path: string, content: string) {
	full := fmt.aprintf("%s/%s", root, rel_path, allocator = context.allocator)
	defer delete(full, context.allocator)

	last_slash := -1
	for i := len(full) - 1; i >= 0; i -= 1 {
		if full[i] == '/' {
			last_slash = i
			break
		}
	}
	if last_slash > 0 {
		parent := full[:last_slash]
		if !os.exists(parent) {
			dir_err := os.make_directory_all(parent)
			testing.expect(t, dir_err == nil || dir_err == os.General_Error.Exist, "failed to create parent directory")
		}
	}

	werr := os.write_entire_file(full, transmute([]u8)content)
	testing.expect(t, werr == nil, "failed to write fixture file")
}

@(private = "file")
_has_diag :: proc(res: ^Unused_Result, code: diag.Diag_Code, found: string, path_suffix: string = "") -> bool {
	for d in res.diagnostics {
		if d.diag.code != code {
			continue
		}
		if len(found) > 0 && d.diag.found != found {
			continue
		}
		if len(path_suffix) > 0 && !strings.has_suffix(d.file_path, path_suffix) {
			continue
		}
		return true
	}
	return false
}

@(private = "file")
_count_diag_code :: proc(res: ^Unused_Result, code: diag.Diag_Code) -> int {
	n := 0
	for d in res.diagnostics {
		if d.diag.code == code {
			n += 1
		}
	}
	return n
}

// =============================================================================
// 1. All 8 Diagnostic Classes (X17001..=X17008) Positive & Negative Tests
// =============================================================================

@(test)
test_all_eight_diagnostic_classes :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "all_eight")
	defer _cleanup_temp_project(dir)

	_write_project_file(t, dir, "package.json", `{
		"name": "demo-app",
		"main": "./src/index.ts",
		"dependencies": {
			"used-pkg": "^1.0.0",
			"unused-pkg": "^2.0.0"
		},
		"devDependencies": {
			"vitest": "^2.0.0",
			"unused-dev": "^1.0.0"
		},
		"peerDependencies": {
			"peer-only": "^1.0.0"
		},
		"scripts": {
			"test": "vitest run",
			"lint": "mystery-cli --fix"
		}
	}`)

	_write_project_file(t, dir, "src/index.ts", `
		import "used-pkg";
		import { usedVal, type UsedType } from "./lib";
		import "./polyfill";
		import { something } from "unlisted-pkg";
		import { missing } from "./does-not-exist";

		export const publicEntryExport = 42;
		export type PublicEntryType = UsedType;

		console.log(usedVal, something, missing);
	`)

	_write_project_file(t, dir, "src/lib.ts", `
		export const usedVal = 1;
		export const unusedVal = 2;
		export const internallyUsedOnly = 3;
		const localSum = internallyUsedOnly + 1;
		console.log(localSum);

		export type UsedType = { a: number };
		export type UnusedType = { b: string };
		export interface UnusedInterface { c: boolean }
		export enum UnusedEnum { A, B }

		export const dupSym = 10;
		export default dupSym;
	`)

	// Side-effect-only imported file: must be REACHABLE (NOT X17001), but its unused export IS flagged!
	_write_project_file(t, dir, "src/polyfill.ts", `
		globalThis.patched = true;
		export const sideEffectUnused = 99;
	`)

	// Unreachable dead file: must emit X17001 ONLY, and NEVER cascade X17002/X17003 for its exports!
	_write_project_file(t, dir, "src/orphan.ts", `
		export const deadExport = 123;
		export type DeadType = string;
	`)

	res := analyze_unused(Unused_Options{root_dir = dir})
	defer unused_result_destroy(&res)

	// X17001: unused/files -> orphan.ts only (NOT index.ts, lib.ts, polyfill.ts).
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "src/orphan.ts", "src/orphan.ts"), "expected X17001 on orphan.ts")
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 1)

	// X17002: unused/exports -> unusedVal, internallyUsedOnly, dupSym, default (in lib.ts) + sideEffectUnused (in polyfill.ts).
	// NEVER publicEntryExport (entry file) and NEVER deadExport (unreachable orphan.ts)!
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "unusedVal", "src/lib.ts"), "expected X17002 for unusedVal")
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "internallyUsedOnly", "src/lib.ts"), "expected X17002 for internallyUsedOnly")
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "sideEffectUnused", "src/polyfill.ts"), "expected X17002 for sideEffectUnused")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "usedVal"), "usedVal must NOT be flagged")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "publicEntryExport"), "entry exports must NOT be flagged")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "deadExport"), "exports in unreachable files must NOT cascade")

	// X17003: unused/types -> UnusedType, UnusedInterface, UnusedEnum (NOT UsedType, PublicEntryType, DeadType).
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_TYPES, "UnusedType", "src/lib.ts"), "expected X17003 for UnusedType")
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_TYPES, "UnusedInterface", "src/lib.ts"), "expected X17003 for UnusedInterface")
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_TYPES, "UnusedEnum", "src/lib.ts"), "expected X17003 for UnusedEnum")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_TYPES, "UsedType"), "UsedType must NOT be flagged")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_TYPES, "PublicEntryType"), "entry types must NOT be flagged")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_TYPES, "DeadType"), "types in unreachable files must NOT cascade")

	// X17004: unused/dependencies -> unused-pkg, unused-dev (NOT used-pkg, vitest, peer-only).
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "unused-pkg", "package.json"), "expected X17004 for unused-pkg")
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "unused-dev", "package.json"), "expected X17004 for unused-dev")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "used-pkg"), "used-pkg must NOT be flagged")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "vitest"), "vitest (used in script) must NOT be flagged")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "peer-only"), "peerDependencies must NOT be flagged")

	// X17005: unused/unlisted-dependencies -> unlisted-pkg (NOT ./does-not-exist).
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_UNLISTED_DEPENDENCIES, "unlisted-pkg", "src/index.ts"), "expected X17005 for unlisted-pkg")
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNLISTED_DEPENDENCIES), 1)

	// X17006: unused/binaries -> mystery-cli (NOT vitest).
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_BINARIES, "mystery-cli", "package.json"), "expected X17006 for mystery-cli")
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_BINARIES), 1)

	// X17007: unused/duplicate-exports -> dupSym exported as both named & default.
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DUPLICATE_EXPORTS, "default", "src/lib.ts"), "expected X17007 for duplicate default export")

	// X17008: unused/unresolved-imports -> ./does-not-exist (NOT unlisted-pkg).
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS, "./does-not-exist", "src/index.ts"), "expected X17008 for ./does-not-exist")
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS), 1)
}

// =============================================================================
// 2. Demand-Driven Barrel Re-Exports & Cyclic `export *` Termination
// =============================================================================

@(test)
test_barrel_reexports_and_cycles :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "barrels")
	defer _cleanup_temp_project(dir)

	_write_project_file(t, dir, "src/index.ts", `
		import { alpha, renamedBeta } from "./barrel";
		console.log(alpha, renamedBeta);
	`)
	_write_project_file(t, dir, "src/barrel.ts", `
		export * from "./sub_a";
		export { beta as renamedBeta } from "./sub_b";
	`)
	// Cyclic `export *` between sub_a and sub_b must terminate cleanly without infinite recursion!
	_write_project_file(t, dir, "src/sub_a.ts", `
		export * from "./sub_b";
		export const alpha = 1;
		export const unusedSiblingA = 2;
	`)
	_write_project_file(t, dir, "src/sub_b.ts", `
		export * from "./sub_a";
		export const beta = 3;
		export const unusedSiblingB = 4;
	`)

	res := analyze_unused(Unused_Options{root_dir = dir})
	defer unused_result_destroy(&res)

	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 0)
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "alpha"), "alpha consumed via export * must NOT be flagged")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "beta"), "beta consumed via aliased re-export must NOT be flagged")
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "unusedSiblingA", "src/sub_a.ts"), "unusedSiblingA must be flagged")
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "unusedSiblingB", "src/sub_b.ts"), "unusedSiblingB must be flagged")
}

// =============================================================================
// 3. Namespace Imports: Selective Member Access vs Escaping Namespace
// =============================================================================

@(test)
test_namespace_import_selective_and_escaping :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "namespace")
	defer _cleanup_temp_project(dir)

	_write_project_file(t, dir, "src/index.ts", `
		import * as selective from "./selective";
		import * as escaped from "./escaped";
		import * as dynamicKey from "./dynamic_key";

		const v = selective.usedFn();
		console.log(v);
		console.log(escaped);
		const k = "a";
		console.log(dynamicKey[k]);
	`)

	_write_project_file(t, dir, "src/selective.ts", `
		export function usedFn() { return 1; }
		export function unusedFn() { return 2; }
	`)

	_write_project_file(t, dir, "src/escaped.ts", `
		export const a = 1;
		export const b = 2;
	`)

	_write_project_file(t, dir, "src/dynamic_key.ts", `
		export const x = 10;
		export const y = 20;
	`)

	res := analyze_unused(Unused_Options{root_dir = dir})
	defer unused_result_destroy(&res)

	// Selective namespace: only `usedFn` used -> `unusedFn` flagged!
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "usedFn"), "selective.usedFn must NOT be flagged")
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "unusedFn", "src/selective.ts"), "selective.unusedFn must be flagged")

	// Escaping namespace (`console.log(escaped)` & `dynamicKey[k]`): ALL exports marked used!
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "a"), "escaped.a must NOT be flagged")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "b"), "escaped.b must NOT be flagged")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "x"), "dynamicKey.x must NOT be flagged")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "y"), "dynamicKey.y must NOT be flagged")
}

// =============================================================================
// 4. `/** @public */` JSDoc Export Opt-Out + TS Declaration Merging Zero-FP
// =============================================================================

@(test)
test_public_jsdoc_and_duplicate_exports :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "public_jsdoc")
	defer _cleanup_temp_project(dir)

	_write_project_file(t, dir, "src/index.ts", `
		import { helper } from "./api";
		console.log(helper);
	`)

	_write_project_file(t, dir, "src/api.ts", `
		export const helper = 1;

		/** @public */
		export const publicConst = 2;

		/**
		 * Public API type.
		 * @public
		 */
		export interface PublicConfig {
			enabled: boolean;
		}

		// Valid TypeScript overloads (NOT a duplicate export!).
		export function parse(x: string): number;
		export function parse(x: number): number;
		export function parse(x: string | number): number { return Number(x); }

		// Explicit duplicate alias export (IS X17007!).
		const dup = 5;
		export { dup, dup as dupAlias };
	`)

	res := analyze_unused(Unused_Options{root_dir = dir})
	defer unused_result_destroy(&res)

	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "publicConst"), "@public const must NOT be flagged")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_TYPES, "PublicConfig"), "@public interface must NOT be flagged")
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DUPLICATE_EXPORTS, "dupAlias", "src/api.ts"), "expected X17007 for dupAlias")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DUPLICATE_EXPORTS, "parse"), "TS overloads must NOT be flagged as duplicate exports")
}

// =============================================================================
// 5. Monorepo Workspaces (`package.json` `workspaces` + `pnpm-workspace.yaml`)
// =============================================================================

@(test)
test_monorepo_workspaces :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "monorepo")
	defer _cleanup_temp_project(dir)

	_write_project_file(t, dir, "package.json", `{
		"name": "monorepo-root",
		"private": true,
		"workspaces": ["packages/*"],
		"devDependencies": {
			"typescript": "^5.7.0",
			"root-shared-dep": "^1.0.0",
			"root-unused-dep": "^1.0.0"
		}
	}`)
	_write_project_file(t, dir, "pnpm-workspace.yaml", "packages:\n  - 'apps/*'\n")

	_write_project_file(t, dir, "packages/shared/package.json", `{
		"name": "@repo/shared",
		"exports": {
			".": "./src/index.ts"
		}
	}`)
	_write_project_file(t, dir, "packages/shared/src/index.ts", `
		export { formatName } from "./format";
	`)
	_write_project_file(t, dir, "packages/shared/src/format.ts", `
		export function formatName(s: string) { return s.trim(); }
		export function unusedFormatHelper() { return ""; }
	`)

	_write_project_file(t, dir, "apps/web/package.json", `{
		"name": "@repo/web",
		"main": "./src/main.ts",
		"dependencies": {
			"@repo/shared": "workspace:*"
		}
	}`)
	_write_project_file(t, dir, "apps/web/src/main.ts", `
		import { formatName } from "@repo/shared";
		import "root-shared-dep";
		console.log(formatName("mimir"));
	`)

	res := analyze_unused(Unused_Options{root_dir = dir})
	defer unused_result_destroy(&res)

	testing.expect_value(t, res.workspaces_found, u32(3))
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 0)
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNLISTED_DEPENDENCIES), 0)
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "root-shared-dep"), "root dep used by child workspace must NOT be flagged")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "@repo/shared"), "workspace dep must NOT be flagged")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "typescript"), "implicit typescript dep must NOT be flagged")
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "root-unused-dep", "package.json"), "root-unused-dep must be flagged")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "formatName"), "formatName re-exported by package entry must NOT be flagged")
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "unusedFormatHelper", "format.ts"), "unusedFormatHelper must be flagged")
}

// =============================================================================
// 6. SvelteKit Auto-Entries & `$lib/*` Alias (Zero False Positives)
// =============================================================================

@(test)
test_sveltekit_auto_entries_zero_fp :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "sveltekit")
	defer _cleanup_temp_project(dir)

	_write_project_file(t, dir, "package.json", `{
		"name": "sk-app",
		"dependencies": {
			"svelte": "^5.0.0",
			"@sveltejs/kit": "^2.0.0"
		},
		"scripts": {
			"sync": "svelte-kit sync"
		}
	}`)

	_write_project_file(t, dir, "src/routes/+page.svelte", `
		<script lang="ts">
			import { page } from "$app/state";
			import Button from "$lib/Button.svelte";
		</script>
		<Button label={page.url.pathname} />
	`)

	_write_project_file(t, dir, "src/routes/+page.ts", `
		export const load = () => ({ title: "Home" });
	`)

	_write_project_file(t, dir, "src/lib/Button.svelte", `
		<script lang="ts">
			let { label } = $props();
		</script>
		<button>{label}</button>
	`)

	res := analyze_unused(Unused_Options{root_dir = dir})
	defer unused_result_destroy(&res)

	testing.expect_value(t, len(res.diagnostics), 0)
}

// =============================================================================
// 7. Astro Auto-Entries, Frontmatter, `<Card />` & `<script src>`
// =============================================================================

@(test)
test_astro_auto_entries_and_script_src :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "astro")
	defer _cleanup_temp_project(dir)

	_write_project_file(t, dir, "package.json", `{
		"name": "astro-site",
		"dependencies": {
			"astro": "^5.0.0"
		},
		"scripts": {
			"build": "astro build"
		}
	}`)

	_write_project_file(t, dir, "src/pages/index.astro", `---
import { getCollection } from "astro:content";
import Card from "../components/Card.astro";
const items = await getCollection("blog");
---
<html>
	<body>
		<Card title={items.length} />
		<script src="../scripts/client.ts"></script>
	</body>
</html>
`)

	_write_project_file(t, dir, "src/components/Card.astro", `---
export interface Props {
	title: number;
}
const { title } = Astro.props;
---
<div>{title}</div>
`)

	_write_project_file(t, dir, "src/scripts/client.ts", `
		console.log("hydrated");
	`)

	_write_project_file(t, dir, "src/components/UnusedWidget.astro", `---
---
<span>unused</span>
`)

	res := analyze_unused(Unused_Options{root_dir = dir})
	defer unused_result_destroy(&res)

	// Card.astro & client.ts are reachable, astro:content is virtual, Props is Astro convention -> ONLY UnusedWidget.astro is flagged!
	testing.expect_value(t, len(res.diagnostics), 1)
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "src/components/UnusedWidget.astro", "UnusedWidget.astro"), "expected X17001 on UnusedWidget.astro")
}

// =============================================================================
// 8. CSS `@import` Reachability
// =============================================================================

@(test)
test_css_at_import_reachability :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "css_import")
	defer _cleanup_temp_project(dir)

	_write_project_file(t, dir, "src/index.ts", `
		import "./styles/main.css";
	`)
	_write_project_file(t, dir, "src/styles/main.css", `
		@import "./tokens.css";
		@import url("./theme.css");
		body { color: var(--fg); }
	`)
	_write_project_file(t, dir, "src/styles/tokens.css", `
		:root { --fg: #111; }
	`)
	_write_project_file(t, dir, "src/styles/theme.css", `
		:root { --bg: #fff; }
	`)
	_write_project_file(t, dir, "src/styles/dead.css", `
		.unused { display: none; }
	`)

	res := analyze_unused(Unused_Options{root_dir = dir})
	defer unused_result_destroy(&res)

	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 1)
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "src/styles/dead.css", "dead.css"), "expected X17001 on dead.css only")
}

// =============================================================================
// 9. `package.json` `scripts`, `@types/*` Pairing, Node Builtins & `tsconfig` Paths
// =============================================================================

@(test)
test_scripts_types_pairing_builtins_and_tsconfig_paths :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "scripts_and_types")
	defer _cleanup_temp_project(dir)

	_write_project_file(t, dir, "package.json", `{
		"name": "tooling-app",
		"dependencies": {
			"lodash": "^4.17.21"
		},
		"devDependencies": {
			"typescript": "^5.7.0",
			"vitest": "^2.1.0",
			"@types/lodash": "^4.17.0",
			"@types/node": "^22.0.0"
		},
		"scripts": {
			"typecheck": "tsc --noEmit",
			"test": "NODE_ENV=test vitest run && echo done",
			"gen": "node scripts/gen.mjs",
			"bad": "not-installed-bin --check"
		}
	}`)

	_write_project_file(t, dir, "tsconfig.json", `{
		"compilerOptions": {
			"baseUrl": ".",
			"paths": {
				"@/*": ["src/*"]
			}
		}
	}`)

	_write_project_file(t, dir, "src/index.ts", `
		import fs from "node:fs";
		import path from "path";
		import { chunk } from "lodash";
		import { greet } from "@/utils/greet";
		import { nope } from "@/utils/missing_alias";
		console.log(fs, path, chunk, greet("hi"), nope);
	`)

	_write_project_file(t, dir, "src/utils/greet.ts", `
		export function greet(s: string) { return s; }
	`)

	_write_project_file(t, dir, "scripts/gen.mjs", `
		import fs from "node:fs";
		console.log(Boolean(fs));
	`)

	res := analyze_unused(Unused_Options{root_dir = dir})
	defer unused_result_destroy(&res)

	// scripts/gen.mjs is an entry point via `"gen": "node scripts/gen.mjs"`, `@/utils/greet` resolves via tsconfig paths.
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 0)
	// Node builtins (`node:fs`, `path`) are NEVER unlisted deps; `@types/lodash` & `@types/node` pair cleanly!
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNLISTED_DEPENDENCIES), 0)
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES), 0)
	// `not-installed-bin` is flagged as X17006 (`echo` is POSIX builtin, `tsc`/`vitest` are declared).
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_BINARIES), 1)
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_BINARIES, "not-installed-bin", "package.json"), "expected X17006 for not-installed-bin")
	// `@/utils/missing_alias` matches tsconfig path alias and fails to resolve -> X17008 (NOT X17005!).
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS), 1)
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS, "@/utils/missing_alias", "src/index.ts"), "expected X17008 for missing tsconfig alias")
}

// =============================================================================
// 10. P11 Reusable `scratch_arena`, Rule `.Off` Filtering & Determinism
// =============================================================================

@(test)
test_scratch_arena_reuse_and_rule_config :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "scratch_reuse")
	defer _cleanup_temp_project(dir)

	_write_project_file(t, dir, "src/index.ts", `
		import { a } from "./mod";
		console.log(a);
	`)
	_write_project_file(t, dir, "src/mod.ts", `
		export const a = 1;
		export const b = 2;
	`)
	_write_project_file(t, dir, "src/dead.ts", `
		export const c = 3;
	`)

	scratch: arena.Arena
	s_err := arena.init(&scratch, {
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
	})
	testing.expect(t, s_err == nil, "scratch arena init failed")
	defer arena.destroy(&scratch)

	// Run 3 iterations reusing the same `scratch_arena` and verify deterministic identical output.
	res1 := analyze_unused(Unused_Options{root_dir = dir}, &scratch)
	defer unused_result_destroy(&res1)
	res2 := analyze_unused(Unused_Options{root_dir = dir}, &scratch)
	defer unused_result_destroy(&res2)

	testing.expect_value(t, len(res1.diagnostics), 2)
	testing.expect_value(t, len(res2.diagnostics), len(res1.diagnostics))
	for i in 0 ..< len(res1.diagnostics) {
		testing.expect_value(t, res2.diagnostics[i].file_path, res1.diagnostics[i].file_path)
		testing.expect_value(t, res2.diagnostics[i].diag.code, res1.diagnostics[i].diag.code)
		testing.expect_value(t, res2.diagnostics[i].diag.found, res1.diagnostics[i].diag.found)
	}

	// Verify `.Off` rule filtering skips disabled rules cleanly.
	cfg := lint_core.default_rule_config()
	cfg.severities[.Unused_Files] = .Off
	cfg.severities[.Unused_Exports] = .Error

	res3 := analyze_unused(Unused_Options{root_dir = dir, rules = &cfg}, &scratch)
	defer unused_result_destroy(&res3)

	testing.expect_value(t, _count_diag_code(&res3, lint_core.DIAG_X_LINT_UNUSED_FILES), 0)
	testing.expect_value(t, _count_diag_code(&res3, lint_core.DIAG_X_LINT_UNUSED_EXPORTS), 1)
	testing.expect_value(t, res3.error_count, u32(1))
	testing.expect_value(t, res3.warning_count, u32(0))
}

// =============================================================================
// 11. Installed `node_modules` `bin`, `#imports` Subpath, `tsconfig` `extends`/`types`
// =============================================================================

@(test)
test_installed_node_modules_bin_and_subpath_imports :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "node_modules_bin")
	defer _cleanup_temp_project(dir)

	_write_project_file(t, dir, "package.json", `{
		"name": "subpath-app",
		"imports": {
			"#internal/*": "./src/internal/*.ts"
		},
		"devDependencies": {
			"custom-tool": "^1.0.0",
			"vitest": "^2.0.0",
			"@acme/tsconfig": "^1.0.0"
		},
		"scripts": {
			"run-tool": "my-custom-cli --all"
		}
	}`)

	_write_project_file(t, dir, "node_modules/custom-tool/package.json", `{
		"name": "custom-tool",
		"bin": {
			"my-custom-cli": "./bin/cli.js"
		}
	}`)

	_write_project_file(t, dir, "tsconfig.json", `{
		"extends": "@acme/tsconfig/base.json",
		"compilerOptions": {
			"types": ["vitest/globals"]
		}
	}`)

	_write_project_file(t, dir, "src/index.ts", `
		import { secret } from "#internal/secret";
		console.log(secret);
	`)

	_write_project_file(t, dir, "src/internal/secret.ts", `
		export const secret = 42;
	`)

	res := analyze_unused(Unused_Options{root_dir = dir})
	defer unused_result_destroy(&res)

	testing.expect_value(t, len(res.diagnostics), 0)
}

// =============================================================================
// 12. Dynamic `import()`, `require()`, `import.meta.glob()` & `import("./t").Type`
// =============================================================================

@(test)
test_dynamic_import_require_and_meta_glob :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "dynamic_and_glob")
	defer _cleanup_temp_project(dir)

	_write_project_file(t, dir, "src/index.ts", `
		export type AppCfg = import("./types").UsedImportType;
		async function boot() {
			const lazy = await import("./lazy");
			const cjs = require("./cjs_helper");
			const mods = import.meta.glob("./plugins/*.ts");
			console.log(lazy, cjs, mods);
		}
		boot();
	`)

	_write_project_file(t, dir, "src/types.ts", `
		export type UsedImportType = { ok: boolean };
		export type UnusedImportType = { nope: boolean };
	`)

	_write_project_file(t, dir, "src/lazy.ts", `
		export const lazyValue = 1;
	`)

	_write_project_file(t, dir, "src/cjs_helper.js", `
		export const helperVal = 2;
	`)

	_write_project_file(t, dir, "src/plugins/alpha.ts", `
		export const name = "alpha";
	`)

	res := analyze_unused(Unused_Options{root_dir = dir})
	defer unused_result_destroy(&res)

	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 0)
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_TYPES, "UsedImportType"), "UsedImportType via import().T must NOT be flagged")
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_TYPES, "UnusedImportType", "src/types.ts"), "UnusedImportType must be flagged")
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS), 0)
}

// =============================================================================
// 13. Custom `entry_points` Globs & Svelte `<script module>` vs Instance Props
// =============================================================================

@(test)
test_user_entry_points_and_svelte_module_exports :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "svelte_module_exports")
	defer _cleanup_temp_project(dir)

	_write_project_file(t, dir, "src/custom_entry.ts", `
		import Widget, { usedModuleHelper } from "./Widget.svelte";
		console.log(Widget, usedModuleHelper());
	`)

	_write_project_file(t, dir, "src/Widget.svelte", `
		<script module lang="ts">
			export function usedModuleHelper() { return 1; }
			export function unusedModuleHelper() { return 2; }
		</script>
		<script lang="ts">
			export let propFromSvelte4 = "ok";
		</script>
		<div>{propFromSvelte4}</div>
	`)

	// With explicit user `entry_points`, default `src/index.ts` is NOT automatically an entry!
	_write_project_file(t, dir, "src/index.ts", `
		export const orphanedDefaultIndex = 1;
	`)

	entries := [1]string{"src/custom_entry.ts"}
	res := analyze_unused(Unused_Options{
		root_dir     = dir,
		entry_points = entries[:],
	})
	defer unused_result_destroy(&res)

	// src/index.ts is unused because user explicitly overrode entry_points!
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "src/index.ts", "src/index.ts"), "expected X17001 on src/index.ts")
	// Svelte <script module> unused export IS flagged, used export & instance `export let` prop are NOT flagged!
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "unusedModuleHelper", "Widget.svelte"), "expected X17002 for unusedModuleHelper")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "usedModuleHelper"), "usedModuleHelper must NOT be flagged")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "propFromSvelte4"), "Svelte instance prop must NOT be flagged")
}

// =============================================================================
// 14. Red-Team: Conditional/Wildcard `exports`, ESM `.js`->`.ts`, `baseUrl` & `tsconfig` `extends`
// =============================================================================

@(test)
test_redteam_exports_map_wildcards_esm_js_and_baseurl :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "redteam_exports_baseurl")
	defer _cleanup_temp_project(dir)

	_write_project_file(t, dir, "package.json", `{
		"name": "modern-esm-pkg",
		"exports": {
			".": {
				"import": {
					"types": "./src/entry.d.ts",
					"default": "./src/entry.js"
				}
			},
			"./public/*": "./src/public/*.ts",
			"./lib/*": "./src/lib/*.js"
		}
	}`)

	_write_project_file(t, dir, "tsconfig.base.json", `{
		"compilerOptions": {
			"baseUrl": "./src",
			"paths": {
				"@alias/*": ["./aliased/*"]
			}
		}
	}`)

	_write_project_file(t, dir, "tsconfig.json", `{
		"extends": "./tsconfig.base"
	}`)

	_write_project_file(t, dir, "src/entry.ts", `
		import { esmVal } from "./esm_mod.js";
		import { mtsVal } from "./esm_mts.mjs";
		import { ctsVal } from "./esm_cts.cjs";
		import { aliasVal } from "@alias/helper";
		import { baseVal } from "base_mod/util";
		import "assets/logo.svg";

		export const api = [esmVal, mtsVal, ctsVal, aliasVal, baseVal];
	`)

	_write_project_file(t, dir, "src/esm_mod.ts", `export const esmVal = 1;`)
	_write_project_file(t, dir, "src/esm_mts.mts", `export const mtsVal = 2;`)
	_write_project_file(t, dir, "src/esm_cts.cts", `export const ctsVal = 3;`)
	_write_project_file(t, dir, "src/aliased/helper.ts", `export const aliasVal = 4;`)
	_write_project_file(t, dir, "src/base_mod/util.ts", `export const baseVal = 5;`)
	_write_project_file(t, dir, "src/assets/logo.svg", `<svg></svg>`)

	// Files matched by wildcard `package.json` `exports` patterns MUST be entry points (NOT X17001 / X17002).
	_write_project_file(t, dir, "src/public/alpha.ts", `export const publicAlpha = 10;`)
	_write_project_file(t, dir, "src/lib/beta.ts", `export const libBeta = 20;`)

	// Genuine dead file outside all export patterns MUST still be flagged as X17001.
	_write_project_file(t, dir, "src/internal/dead.ts", `export const dead = 99;`)

	res := analyze_unused(Unused_Options{root_dir = dir})
	defer unused_result_destroy(&res)

	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS), 0)
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNLISTED_DEPENDENCIES), 0)
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS), 0)
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 1)
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "src/internal/dead.ts", "dead.ts"), "expected only src/internal/dead.ts to be unused")
}

// =============================================================================
// 15. Red-Team: Monorepo Exports, Svelte 5 / Astro Real-World & Duplicate-Export FP Guards
// =============================================================================

@(test)
test_redteam_monorepo_exports_svelte5_astro_and_duplicate_fp_guards :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "redteam_mono_fw_dups")
	defer _cleanup_temp_project(dir)

	_write_project_file(t, dir, "package.json", `{
		"name": "mono-root",
		"private": true,
		"workspaces": ["packages/*", "apps/*"]
	}`)

	// Workspace 1: `@repo/ui` with conditional & wildcard exports.
	_write_project_file(t, dir, "packages/ui/package.json", `{
		"name": "@repo/ui",
		"exports": {
			".": { "import": "./src/index.ts" },
			"./components/*": "./src/ui/*.ts"
		}
	}`)
	_write_project_file(t, dir, "packages/ui/src/index.ts", `
		export { RootBtn } from "./root_btn";
	`)
	_write_project_file(t, dir, "packages/ui/src/root_btn.ts", `
		export const RootBtn = "btn";
		export const UnusedRootBtn = "unused";
	`)
	_write_project_file(t, dir, "packages/ui/src/ui/badge.ts", `
		export const Badge = "badge";
	`)

	// Workspace 2: `apps/web` importing `@repo/ui` and `@repo/ui/components/badge`, plus Svelte 5, Astro, and TS merging.
	_write_project_file(t, dir, "apps/web/package.json", `{
		"name": "@repo/web",
		"main": "./src/index.ts",
		"dependencies": {
			"@repo/ui": "workspace:*",
			"svelte": "^5.0.0",
			"astro": "^5.0.0"
		}
	}`)
	_write_project_file(t, dir, "apps/web/src/index.ts", `
		import { RootBtn } from "@repo/ui";
		import { Badge } from "@repo/ui/components/badge";
		import App from "./App.svelte";
		import { MergedDecl, MergedSpec, aliasedVal, realDup } from "./merges";
		console.log(RootBtn, Badge, App, MergedDecl, MergedSpec, aliasedVal, realDup);
	`)
	_write_project_file(t, dir, "apps/web/src/App.svelte", `
		<script lang="ts">
			import Card from "./Card.svelte";
			const loadLazy = () => import(` + "`./Lazy.svelte`" + `);
			console.log(loadLazy);
		</script>
		<Card />
	`)
	_write_project_file(t, dir, "apps/web/src/Card.svelte", `<div>card</div>`)
	_write_project_file(t, dir, "apps/web/src/Lazy.svelte", `<div>lazy</div>`)

	// Astro pages: `src/pages/index.astro` is an auto-entry; `src/pages/_helper.ts` is NOT an Astro route!
	_write_project_file(t, dir, "apps/web/src/pages/index.astro", `---
import AstroCard from "../components/AstroCard.astro";
---
<AstroCard />
`)
	_write_project_file(t, dir, "apps/web/src/components/AstroCard.astro", `---
export interface Props { title?: string }
---
<section><slot /></section>
`)
	_write_project_file(t, dir, "apps/web/src/pages/_helper.ts", `export const notARoute = 1;`)

	// TypeScript value+type declaration merging & @alias MUST NOT trigger false X17007!
	_write_project_file(t, dir, "apps/web/src/merges.ts", `
		export type MergedDecl = { id: number };
		export const MergedDecl = { id: 1 };

		type MergedSpec = { ok: boolean };
		const MergedSpec = { ok: true };
		export type { MergedSpec };
		export { MergedSpec };

		export const aliasedVal = 42;
		/** @alias */
		export default aliasedVal;

		export const realDup = 7;
		export { realDup as realDupAlias };
	`)

	res := analyze_unused(Unused_Options{root_dir = dir})
	defer unused_result_destroy(&res)

	// `@repo/ui` dependency MUST be marked used; zero unlisted deps or unresolved imports.
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "@repo/ui"), "@repo/ui must be marked used")
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNLISTED_DEPENDENCIES), 0)
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS), 0)

	// Svelte 5 template dynamic template-literal import & Astro component MUST be reachable.
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "Card.svelte"), "Card.svelte must be reachable")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "Lazy.svelte"), "Lazy.svelte via template import() must be reachable")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "AstroCard.astro"), "AstroCard.astro must be reachable")
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "pages/_helper.ts"), "Astro src/pages/_helper.ts must NOT be auto-entry")

	// Value+type merges & @alias MUST NOT emit X17007; realDupAlias MUST emit X17007!
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DUPLICATE_EXPORTS, "MergedDecl"), "value+type declaration merge is NOT duplicate")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DUPLICATE_EXPORTS, "MergedSpec"), "value+type specifier merge is NOT duplicate")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DUPLICATE_EXPORTS, "default"), "@alias default export is NOT duplicate")
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DUPLICATE_EXPORTS, "realDupAlias", "merges.ts"), "genuine duplicate export must still be caught")
}

// =============================================================================
// 16. Red-Team: Direct Validation Against Real Knip Reference Fixtures (When Present)
// =============================================================================

@(test)
test_redteam_real_knip_fixtures :: proc(t: ^testing.T) {
	candidate_dirs := [2]string{
		"references/knip/packages/knip/fixtures",
		"../../../references/knip/packages/knip/fixtures",
	}
	knip_fixtures := ""
	knip_fixtures_owned := false
	defer if knip_fixtures_owned {
		delete(knip_fixtures, context.allocator)
	}
	for d in candidate_dirs {
		if os.is_directory(d) {
			knip_fixtures = d
			break
		}
	}
	if len(knip_fixtures) == 0 {
		if env_refs, has_env := os.lookup_env("MIMIR_REFERENCES_DIR", context.allocator); has_env {
			defer delete(env_refs, context.allocator)
			if len(env_refs) > 0 {
				env_path, _ := strings.concatenate({env_refs, "/knip/packages/knip/fixtures"}, context.allocator)
				if os.is_directory(env_path) {
					knip_fixtures = env_path
					knip_fixtures_owned = true
				} else {
					delete(env_path, context.allocator)
				}
			}
		}
	}
	if len(knip_fixtures) == 0 {
		return
	}

	scratch: arena.Arena
	testing.expect_value(t, arena.init(&scratch, {mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}), nil)
	defer arena.destroy(&scratch)

	// 1. `exports/basic`: `.js` -> `.ts` ESM imports resolve with zero X17008; catches unused exports & types.
	{
		dir := fmt.aprintf("%s/exports/basic", knip_fixtures, allocator = context.allocator)
		defer delete(dir, context.allocator)
		res := analyze_unused(Unused_Options{root_dir = dir}, &scratch)
		defer unused_result_destroy(&res)
		testing.expect(t, !res.oom_hit)
		testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS), 0)
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "unusedInMix", "my-mix.ts"))
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_TYPES, "MyEnum", "types.ts"))
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "exportedResult"))
	}

	// 2. `re-exports/aliased-ns`: zero unused files, zero unresolved imports.
	{
		dir := fmt.aprintf("%s/re-exports/aliased-ns", knip_fixtures, allocator = context.allocator)
		defer delete(dir, context.allocator)
		res := analyze_unused(Unused_Options{root_dir = dir}, &scratch)
		defer unused_result_destroy(&res)
		testing.expect(t, !res.oom_hit)
		testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 0)
		testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS), 0)
	}

	// 3. `resolution/module-resolution-baseurl-implicit-relative`: baseUrl="src" resolves cleanly with zero FPs!
	{
		dir := fmt.aprintf("%s/resolution/module-resolution-baseurl-implicit-relative", knip_fixtures, allocator = context.allocator)
		defer delete(dir, context.allocator)
		res := analyze_unused(Unused_Options{root_dir = dir}, &scratch)
		defer unused_result_destroy(&res)
		testing.expect(t, !res.oom_hit)
		testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 0)
		testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNLISTED_DEPENDENCIES), 0)
		testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS), 0)
	}

	// 4. `resolution/subpath-patterns`: `#internals/*` and `#conditional/*` resolve, `unused.ts` caught!
	{
		dir := fmt.aprintf("%s/resolution/subpath-patterns", knip_fixtures, allocator = context.allocator)
		defer delete(dir, context.allocator)
		entries := [1]string{"src/entry.ts"}
		res := analyze_unused(Unused_Options{root_dir = dir, entry_points = entries[:]}, &scratch)
		defer unused_result_destroy(&res)
		testing.expect(t, !res.oom_hit)
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "/unused.ts"))
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "/used.ts"))
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "/conditional.ts"))
	}

	// 5. `resolution/tsconfig-paths-extends`: inherited paths from `./tsconfig.base` resolve cleanly!
	{
		dir := fmt.aprintf("%s/resolution/tsconfig-paths-extends", knip_fixtures, allocator = context.allocator)
		defer delete(dir, context.allocator)
		entries := [1]string{"src/cli.ts"}
		res := analyze_unused(Unused_Options{root_dir = dir, entry_points = entries[:]}, &scratch)
		defer unused_result_destroy(&res)
		testing.expect(t, !res.oom_hit)
		testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 0)
		testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS), 0)
	}

	// 6. `plugins/svelte-template-import`: template dynamic imports resolve, `Removed.svelte` caught!
	{
		dir := fmt.aprintf("%s/plugins/svelte-template-import", knip_fixtures, allocator = context.allocator)
		defer delete(dir, context.allocator)
		res := analyze_unused(Unused_Options{root_dir = dir}, &scratch)
		defer unused_result_destroy(&res)
		testing.expect(t, !res.oom_hit)
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "Removed.svelte"))
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "Widget.svelte"))
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "AwaitTemplate.svelte"))
	}

	// 7. `plugins/astro`: catches `src/pages/_top-level-file-unused.ts`, zero crashes/leaks!
	{
		dir := fmt.aprintf("%s/plugins/astro", knip_fixtures, allocator = context.allocator)
		defer delete(dir, context.allocator)
		res := analyze_unused(Unused_Options{root_dir = dir}, &scratch)
		defer unused_result_destroy(&res)
		testing.expect(t, !res.oom_hit)
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "_top-level-file-unused.ts"))
	}

	// 8. `workspaces/basic`: discovers multiple workspaces cleanly without crashing or leaking!
	{
		dir := fmt.aprintf("%s/workspaces/basic", knip_fixtures, allocator = context.allocator)
		defer delete(dir, context.allocator)
		res := analyze_unused(Unused_Options{root_dir = dir}, &scratch)
		defer unused_result_destroy(&res)
		testing.expect(t, !res.oom_hit)
		testing.expect(t, res.workspaces_found >= 4)
	}
}

// =============================================================================
// 17. Solution `tsconfig.json` Project References (create-vite svelte-ts + JSONC + Array Extends)
// =============================================================================

@(test)
test_tsconfig_references_create_vite_and_array_extends :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "tsconfig_refs_vite")
	defer _cleanup_temp_project(dir)

	_write_project_file(t, dir, "package.json", `{
		"name": "vite-svelte-ts-app",
		"private": true,
		"scripts": {
			"dev": "vite",
			"build": "vite build"
		},
		"dependencies": {
			"svelte": "^5.0.0"
		},
		"devDependencies": {
			"@tsconfig/svelte": "^5.0.4",
			"@acme/extra-tsconfig": "^1.0.0",
			"@types/node": "^22.0.0",
			"typescript": "^5.7.0",
			"vite": "^6.0.0",
			"vitest": "^2.1.0",
			"genuinely-unused-dep": "^1.0.0"
		}
	}`)

	// Solution-style root tsconfig.json (exact create-vite pattern + directory reference).
	_write_project_file(t, dir, "tsconfig.json", `{
		"files": [],
		"references": [
			{ "path": "./tsconfig.app.json" },
			{ "path": "./tsconfig.node.json" },
			{ "path": "./sub" }
		]
	}`)

	// JSONC with comments, trailing commas, TS 5.0 array extends, vite/client types, and paths alias.
	_write_project_file(t, dir, "tsconfig.app.json", `{
		// Svelte + local base config
		"extends": [
			"@tsconfig/svelte/tsconfig.json",
			"./tsconfig.local.json",
		],
		"compilerOptions": {
			/* Vite client ambient types */
			"types": ["vite/client",],
			"paths": {
				"$app-alias/*": ["./src/*"],
			},
		},
	}`)

	// Local extended tsconfig extending another npm config package.
	_write_project_file(t, dir, "tsconfig.local.json", `{
		"extends": "@acme/extra-tsconfig/base.json",
	}`)

	// JSONC node config referencing `node` types -> marks `@types/node` as used.
	_write_project_file(t, dir, "tsconfig.node.json", `{
		// Node build tooling types
		"compilerOptions": {
			"types": ["node"],
		},
	}`)

	// Directory reference `sub/tsconfig.json` with a cycle back to root `../tsconfig.json` (must terminate!).
	_write_project_file(t, dir, "sub/tsconfig.json", `{
		"compilerOptions": {
			"types": ["vitest/globals"],
		},
		"references": [
			{ "path": "../tsconfig.json" },
		],
	}`)

	_write_project_file(t, dir, "src/main.ts", `
		import App from "./App.svelte";
		import { greet } from "$app-alias/helper";
		console.log(App, greet("vite"));
	`)

	_write_project_file(t, dir, "src/App.svelte", `<script lang="ts">
	let name = $state("world");
</script>
<h1>Hello {name}</h1>
`)

	_write_project_file(t, dir, "src/helper.ts", `
		export function greet(name: string): string {
			return name;
		}
	`)

	res := analyze_unused(Unused_Options{root_dir = dir})
	defer unused_result_destroy(&res)

	testing.expect(t, !res.oom_hit)
	// Referenced tsconfig deps MUST NOT be flagged as unused/dependencies (X17004).
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "@tsconfig/svelte"), "@tsconfig/svelte from tsconfig.app.json must NOT be flagged")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "@acme/extra-tsconfig"), "@acme/extra-tsconfig from local extends must NOT be flagged")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "@types/node"), "@types/node from tsconfig.node.json types must NOT be flagged")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "vite"), "vite must NOT be flagged")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "vitest"), "vitest from sub/tsconfig.json directory ref must NOT be flagged")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "typescript"), "typescript must NOT be flagged")

	// Genuinely unused dependency MUST still be caught!
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "genuinely-unused-dep", "package.json"), "genuinely-unused-dep must be flagged")
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES), 1)

	// Path alias `$app-alias/helper` from referenced `tsconfig.app.json` MUST resolve cleanly!
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS), 0)
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 0)
}

// =============================================================================
// 18. Svelte 5 ({@const}/{const}/{let}/<slot>/Snippet Defaults), Astro Host_Expr,
//     & Vite Root-Relative `import.meta.glob('/src/...')`
// =============================================================================

@(test)
test_svelte5_const_let_slot_and_snippet_default_refs :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "svelte5_template_tags")
	defer _cleanup_temp_project(dir)

	_write_project_file(t, dir, "package.json", `{
		"name": "svelte5-tags-app",
		"private": true,
		"dependencies": { "svelte": "^5.56.0" }
	}`)

	_write_project_file(t, dir, "src/main.ts", `
		import App from "./App.svelte";
		console.log(App);
	`)

	_write_project_file(t, dir, "src/helpers.ts", `
		export function fromAtConst(n: number): number { return n + 1; }
		export function fromSvelte5Const(): string { return "const"; }
		export function fromSvelte5Let(): string { return "let"; }
		export function fromSlotAttr(): string { return "slot"; }
		export function fromSnippetDefault(): string { return "default"; }
		export function genuinelyUnused(): void {}
	`)

	_write_project_file(t, dir, "src/App.svelte", `<script lang="ts">
	import * as helpers from "./helpers";
	const items = [1, 2];
</script>

{#each items as item}
	{@const doubled = helpers.fromAtConst(item)}
	<p>{doubled}</p>
{/each}

{const cVal = helpers.fromSvelte5Const()}
{let lVal = helpers.fromSvelte5Let()}
<p>{cVal} {lVal}</p>

<slot value={helpers.fromSlotAttr()} />

{#snippet badge(label = helpers.fromSnippetDefault())}
	<span>{label}</span>
{/snippet}

{@render badge()}
`)

	res := analyze_unused(Unused_Options{root_dir = dir})
	defer unused_result_destroy(&res)

	testing.expect(t, !res.oom_hit)
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 0)
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS), 0)

	// Every namespace member referenced in {@const}, {const}, {let}, <slot>, and snippet defaults MUST be marked used!
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "fromAtConst"), "fromAtConst must be used")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "fromSvelte5Const"), "fromSvelte5Const must be used")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "fromSvelte5Let"), "fromSvelte5Let must be used")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "fromSlotAttr"), "fromSlotAttr must be used")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "fromSnippetDefault"), "fromSnippetDefault must be used")

	// Genuinely unused export MUST still be caught (proving namespace did NOT falsely escape)!
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "genuinelyUnused", "helpers.ts"), "genuinelyUnused must be flagged")
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS), 1)
}

@(test)
test_astro_host_expr_conditional_and_map_refs :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "astro_host_expr_refs")
	defer _cleanup_temp_project(dir)

	_write_project_file(t, dir, "package.json", `{
		"name": "astro-host-expr-app",
		"private": true,
		"dependencies": { "astro": "^5.0.0" }
	}`)

	_write_project_file(t, dir, "src/icons.ts", `
		export const Star = "star";
		export const UnusedIcon = "unused";
	`)

	_write_project_file(t, dir, "src/utils.ts", `
		export function fmt(x: string): string { return x.toUpperCase(); }
		export function unusedFmt(x: string): string { return x; }
	`)

	_write_project_file(t, dir, "src/lazy.ts", `
		export const loaded = true;
	`)

	_write_project_file(t, dir, "src/components/Card.astro", `---
export interface Props {
	data: unknown;
}
const { data } = Astro.props;
---
<article>{String(data)}</article>
`)

	_write_project_file(t, dir, "src/pages/index.astro", `---
import * as Icons from "../icons";
import * as utils from "../utils";
import Card from "../components/Card.astro";
const show = true;
const items = ["alpha", "beta"];
---
<main>
	{show && <Icons.Star />}
	{items.map((x) => <Card data={utils.fmt(x)} />)}
	{show && <Card data={import("../lazy")} />}
</main>
`)

	res := analyze_unused(Unused_Options{root_dir = dir})
	defer unused_result_destroy(&res)

	testing.expect(t, !res.oom_hit)
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 0)
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS), 0)

	// Namespace members inside Astro Host_Expr (`{show && <Icons.Star />}` and `{items.map(x => <Card data={utils.fmt(x)} />)}`) MUST be used!
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "Star"), "Icons.Star must be marked used")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "fmt"), "utils.fmt must be marked used")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "lazy.ts"), "lazy.ts dynamically imported inside Host_Expr must be reachable")

	// Unused exports in the same namespaces MUST still be flagged (proving targeted member tracking)!
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "UnusedIcon", "icons.ts"), "UnusedIcon must be flagged")
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "unusedFmt", "utils.ts"), "unusedFmt must be flagged")
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS), 2)
}

@(test)
test_vite_root_relative_import_meta_glob :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "vite_root_rel_glob")
	defer _cleanup_temp_project(dir)

	_write_project_file(t, dir, "package.json", `{
		"name": "vite-glob-app",
		"private": true,
		"devDependencies": { "vite": "^6.0.0" }
	}`)

	_write_project_file(t, dir, "src/main.ts", `
		import { loadWidgets } from "./deep/loader";
		const modules = import.meta.glob('/src/modules/*.ts');
		console.log(modules, loadWidgets());
	`)

	// Nested caller using root-relative glob: MUST resolve against pkg_dir, NOT dirname(containing_file)!
	_write_project_file(t, dir, "src/deep/loader.ts", `
		export function loadWidgets() {
			return import.meta.glob('/src/widgets/*.ts');
		}
	`)

	_write_project_file(t, dir, "src/modules/alpha.ts", `export const alpha = 1;`)
	_write_project_file(t, dir, "src/modules/beta.ts", `export const beta = 2;`)
	_write_project_file(t, dir, "src/widgets/gauge.ts", `export const gauge = 3;`)
	_write_project_file(t, dir, "src/other/orphan.ts", `export const orphan = 4;`)

	res := analyze_unused(Unused_Options{root_dir = dir})
	defer unused_result_destroy(&res)

	testing.expect(t, !res.oom_hit)
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS), 0)
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS), 0)

	// Matched root-relative glob files MUST be reachable and NOT flagged!
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "alpha.ts"), "alpha.ts must be matched by /src/modules/*.ts")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "beta.ts"), "beta.ts must be matched by /src/modules/*.ts")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "gauge.ts"), "gauge.ts must be matched by /src/widgets/*.ts from nested caller")

	// Unmatched file MUST still be caught as unused/files!
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "orphan.ts"), "orphan.ts must be flagged as unused")
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 1)
}

@(test)
test_vite_negated_glob_nested_astro_host_expr_and_svelte_directive_parts :: proc(t: ^testing.T) {
	// 1. Vite negated `import.meta.glob`: root-relative `['/src/modules/**/*.ts', '!/src/modules/**/*.fixture.ts']`
	//    AND relative `['./items/**/*.ts', '!./items/**/*.mock.ts']` + per-call scoping verification.
	{
		dir := _make_temp_project(t, "vite_negated_glob")
		defer _cleanup_temp_project(dir)

		_write_project_file(t, dir, "package.json", `{
			"name": "vite-negated-glob-app",
			"private": true,
			"devDependencies": { "vite": "^6.0.0" }
		}`)

		_write_project_file(t, dir, "src/main.ts", `
			import { loadItems } from "./sub/loader";
			const mods = import.meta.glob(['/src/modules/**/*.ts', '!/src/modules/**/*.fixture.ts']);
			const explicitFixture = import.meta.glob('///src/modules/included.fixture.ts');
			console.log(mods, explicitFixture, loadItems());
		`)

		_write_project_file(t, dir, "src/sub/loader.ts", `
			export function loadItems() {
				return import.meta.glob(['./items/**/*.ts', '!./items/**/*.mock.ts']);
			}
		`)

		_write_project_file(t, dir, "src/modules/keep.ts", `export const keep = 1;`)
		_write_project_file(t, dir, "src/modules/nested/excluded.fixture.ts", `export const skipRoot = 2;`)
		_write_project_file(t, dir, "src/modules/included.fixture.ts", `export const keepExplicit = 5;`)
		_write_project_file(t, dir, "src/sub/items/item.ts", `export const item = 3;`)
		_write_project_file(t, dir, "src/sub/items/deep/excluded.mock.ts", `export const skipRel = 4;`)

		res := analyze_unused(Unused_Options{root_dir = dir})
		defer unused_result_destroy(&res)

		testing.expect(t, !res.oom_hit)
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "keep.ts"), "keep.ts must be matched")
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "item.ts"), "item.ts must be matched")
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "included.fixture.ts"), "second independent glob call must still match included.fixture.ts")
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "excluded.fixture.ts"), "negated root-relative excluded.fixture.ts must be excluded and flagged unused")
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "", "excluded.mock.ts"), "negated relative excluded.mock.ts must be excluded and flagged unused")
		testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 2)
	}

	// 2. Multi-level nested Astro `Host_Expr`: `<A prop={<div>{<B x={utils.f()} />}</div>} />`
	{
		dir := _make_temp_project(t, "astro_nested_host_expr")
		defer _cleanup_temp_project(dir)

		_write_project_file(t, dir, "package.json", `{
			"name": "astro-nested-host-app",
			"private": true,
			"dependencies": { "astro": "^5.0.0" }
		}`)

		_write_project_file(t, dir, "src/utils.ts", `
			export function f(): string { return "nested"; }
			export function unusedF(): string { return "dead"; }
		`)

		_write_project_file(t, dir, "src/components/A.astro", `---
export interface Props { prop: unknown; }
const { prop } = Astro.props;
---
<section>{prop}</section>
`)

		_write_project_file(t, dir, "src/components/B.astro", `---
export interface Props { x: string; }
const { x } = Astro.props;
---
<span>{x}</span>
`)

		_write_project_file(t, dir, "src/pages/index.astro", `---
import A from "../components/A.astro";
import B from "../components/B.astro";
import * as utils from "../utils";
---
<A prop={<div>{<B x={utils.f()} />}</div>} />
`)

		res := analyze_unused(Unused_Options{root_dir = dir})
		defer unused_result_destroy(&res)

		testing.expect(t, !res.oom_hit)
		testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 0)
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "f"), "utils.f inside nested Host_Expr must be marked used")
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "unusedF", "utils.ts"), "utils.unusedF must still be flagged")
		testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS), 1)
	}

	// 3. Svelte `{let x = $derived(helpers.fn())}` + `style:color="rgb({helpers.getRgb()})"` (`Directive.parts`)
	{
		dir := _make_temp_project(t, "svelte_derived_and_directive_parts")
		defer _cleanup_temp_project(dir)

		_write_project_file(t, dir, "package.json", `{
			"name": "svelte-directive-parts-app",
			"private": true,
			"dependencies": { "svelte": "^5.56.0" }
		}`)

		_write_project_file(t, dir, "src/main.ts", `
			import App from "./App.svelte";
			console.log(App);
		`)

		_write_project_file(t, dir, "src/helpers.ts", `
			export function fn(): number { return 42; }
			export function getRgb(): string { return "255, 0, 0"; }
			export function deadExport(): void {}
		`)

		_write_project_file(t, dir, "src/App.svelte", `<script lang="ts">
	import * as helpers from "./helpers";
</script>

{let x = $derived(helpers.fn())}
<div style:color="rgb({helpers.getRgb()})">{x}</div>
`)

		res := analyze_unused(Unused_Options{root_dir = dir})
		defer unused_result_destroy(&res)

		testing.expect(t, !res.oom_hit)
		testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 0)
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "fn"), "helpers.fn inside {let x = $derived(...)} must be used")
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "getRgb"), "helpers.getRgb inside style:color Directive.parts must be used")
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "deadExport", "helpers.ts"), "deadExport must still be flagged")
		testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS), 1)
	}
}

@(test)
test_unused_honors_include_and_skips_nested_mimir_subprojects :: proc(t: ^testing.T) {
	// 1. `include = ["src/**"]` with sibling `astro/` directory WITHOUT `astro/mimir.toml`:
	//    `unused/files` MUST report 0 warnings on `astro/**`, while catching `src/dead.ts`.
	{
		dir := _make_temp_project(t, "unused_include_sibling_astro_no_mimir")
		defer _cleanup_temp_project(dir)

		_write_project_file(t, dir, "package.json", `{
			"name": "root-app",
			"private": true,
			"main": "src/main.ts"
		}`)
		_write_project_file(t, dir, "src/main.ts", `import { ok } from "./used"; console.log(ok);`)
		_write_project_file(t, dir, "src/used.ts", `export const ok = 1;`)
		_write_project_file(t, dir, "src/dead.ts", `export const dead = 2;`)
		_write_project_file(t, dir, "astro/astro.config.mjs", `export default {};`)
		_write_project_file(t, dir, "astro/src/pages/index.astro", `---\nconst title = "Hi";\n---\n<h1>{title}</h1>\n`)
		_write_project_file(t, dir, "astro/src/orphan.ts", `export const x = 1;`)

		inc := [1]string{"src/**"}
		res := analyze_unused(Unused_Options{
			root_dir = dir,
			include  = inc[:],
		})
		defer unused_result_destroy(&res)

		testing.expect(t, !res.oom_hit)
		testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 1)
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "src/dead.ts"))
		for d in res.diagnostics {
			testing.expectf(t, !strings.contains(d.file_path, "/astro/"), "unexpected diagnostic in astro/: %s (%s)", d.file_path, d.diag.found)
		}
	}

	// 2. Empty `include` with sibling `astro/` sub-project containing `astro/mimir.toml`:
	//    Nested sub-project MUST be skipped automatically, while `src/dead.ts` is caught.
	{
		dir := _make_temp_project(t, "unused_nested_mimir_subproject")
		defer _cleanup_temp_project(dir)

		_write_project_file(t, dir, "mimir.toml", `[workspace]
[lint]
`)
		_write_project_file(t, dir, "package.json", `{
			"name": "root-app",
			"private": true,
			"main": "src/main.ts"
		}`)
		_write_project_file(t, dir, "src/main.ts", `import { ok } from "./used"; console.log(ok);`)
		_write_project_file(t, dir, "src/used.ts", `export const ok = 1;`)
		_write_project_file(t, dir, "src/dead.ts", `export const dead = 2;`)
		_write_project_file(t, dir, "astro/mimir.toml", `[workspace]
include = ["src/**"]
[lint]
`)
		_write_project_file(t, dir, "astro/astro.config.mjs", `export default {};`)
		_write_project_file(t, dir, "astro/src/pages/index.astro", `---\nconst title = "Hi";\n---\n<h1>{title}</h1>\n`)
		_write_project_file(t, dir, "astro/src/orphan.ts", `export const x = 1;`)

		res := analyze_unused(Unused_Options{root_dir = dir})
		defer unused_result_destroy(&res)

		testing.expect(t, !res.oom_hit)
		testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 1)
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "src/dead.ts"))
		for d in res.diagnostics {
			testing.expectf(t, !strings.contains(d.file_path, "/astro/"), "unexpected diagnostic in nested astro/: %s (%s)", d.file_path, d.diag.found)
		}
	}

	// 3. `include = ["src/**"]` + nested sub-project inside `src/sub/mimir.toml` (forwarded via INCLUDE_GLOB_PREFIX):
	//    Both `astro/**` and `src/sub/**` MUST be skipped, while `src/dead.ts` is caught.
	{
		dir := _make_temp_project(t, "unused_include_prefix_and_nested_sub")
		defer _cleanup_temp_project(dir)

		_write_project_file(t, dir, "package.json", `{
			"name": "root-app",
			"private": true,
			"main": "src/main.ts"
		}`)
		_write_project_file(t, dir, "src/main.ts", `console.log("ok");`)
		_write_project_file(t, dir, "src/dead.ts", `export const dead = 2;`)
		_write_project_file(t, dir, "src/sub/mimir.toml", `[workspace]
`)
		_write_project_file(t, dir, "src/sub/nested_dead.ts", `export const n = 1;`)
		_write_project_file(t, dir, "astro/astro.config.mjs", `export default {};`)

		ign := [1]string{INCLUDE_GLOB_PREFIX + "src/**"}
		res := analyze_unused(Unused_Options{
			root_dir = dir,
			ignore   = ign[:],
		})
		defer unused_result_destroy(&res)

		testing.expect(t, !res.oom_hit)
		testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 1)
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "src/dead.ts"))
	}
}

@(test)
test_unused_include_scans_root_config_dependency_consumers :: proc(t: ^testing.T) {
	// 1. `[workspace].include = ["src/**"]` + root `vite.config.ts` / `postcss.config.cjs` / `.eslintrc.cjs`
	//    importing devDependencies and local helpers + sibling `astro/` sub-project:
	//    - 0 `unused/dependencies` FPs on deps imported by root config files (`@sveltejs/vite-plugin-svelte`, `vite`, `@tailwindcss/vite`, `autoprefixer`, `eslint-plugin-svelte`),
	//    - 0 `unused/files` FPs on root config files, imported `src/vite-helper.ts`, or `astro/**`,
	//    - 0 `unused/unresolved-imports` FPs when root config imports `./scripts/config-util`,
	//    - Nested `astro/astro.config.mjs` is NOT scanned (depth-1 only!), so `astro-only-plugin` is NOT marked used in root `package.json`,
	//    - Truly unused `unused-dev-dep` (X17004) and `src/orphan.ts` (X17001) ARE still caught!
	{
		dir := _make_temp_project(t, "unused_include_root_config_consumers")
		defer _cleanup_temp_project(dir)

		_write_project_file(t, dir, "package.json", `{
			"name": "svelte-vite-app",
			"private": true,
			"main": "src/index.ts",
			"devDependencies": {
				"vite": "^6.0.0",
				"@sveltejs/vite-plugin-svelte": "^5.0.0",
				"@tailwindcss/vite": "^4.0.0",
				"autoprefixer": "^10.4.0",
				"eslint-plugin-svelte": "^3.0.0",
				"astro-only-plugin": "^1.0.0",
				"unused-dev-dep": "^1.0.0"
			}
		}`)
		_write_project_file(t, dir, "vite.config.ts", `
import { defineConfig } from "vite";
import { svelte } from "@sveltejs/vite-plugin-svelte";
import tailwindcss from "@tailwindcss/vite";
import { getBuildTitle } from "./src/vite-helper";
import { extraFlag } from "./scripts/config-util";

export default defineConfig({
	define: { __TITLE__: JSON.stringify(getBuildTitle()), __FLAG__: extraFlag },
	plugins: [svelte(), tailwindcss()],
});
`)
		_write_project_file(t, dir, "postcss.config.cjs", `
const autoprefixer = require("autoprefixer");
module.exports = { plugins: [autoprefixer()] };
`)
		_write_project_file(t, dir, ".eslintrc.cjs", `
const sveltePlugin = require("eslint-plugin-svelte");
module.exports = { plugins: [sveltePlugin] };
`)
		_write_project_file(t, dir, "scripts/config-util.ts", `export const extraFlag = true;`)
		_write_project_file(t, dir, "src/index.ts", `import { ok } from "./used"; console.log(ok);`)
		_write_project_file(t, dir, "src/used.ts", `export const ok = 1;`)
		_write_project_file(t, dir, "src/vite-helper.ts", `export function getBuildTitle() { return "demo"; }`)
		_write_project_file(t, dir, "src/orphan.ts", `export const dead = 99;`)

		// Nested sibling `astro/` directory (must NEVER be scanned or reported by root).
		_write_project_file(t, dir, "astro/astro.config.mjs", `
import astroPlugin from "astro-only-plugin";
export default { integrations: [astroPlugin()] };
`)
		_write_project_file(t, dir, "astro/src/index.ts", `export const astroDead = 1;`)

		// Test via both `opts.include` AND `INCLUDE_GLOB_PREFIX` forwarding (CLI path).
		for mode in 0 ..< 2 {
			inc := [1]string{"src/**"}
			ign := [1]string{INCLUDE_GLOB_PREFIX + "src/**"}
			opts := Unused_Options{root_dir = dir}
			if mode == 0 {
				opts.include = inc[:]
			} else {
				opts.ignore = ign[:]
			}

			res := analyze_unused(opts)
			defer unused_result_destroy(&res)

			testing.expect(t, !res.oom_hit)
			// Root config files + imported src/vite-helper.ts + astro/** must NOT trigger unused/files.
			testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 1)
			testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "src/orphan.ts"))
			// Imports in root config files mark devDependencies as USED.
			testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "@sveltejs/vite-plugin-svelte"))
			testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "vite"))
			testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "@tailwindcss/vite"))
			testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "autoprefixer"))
			testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "eslint-plugin-svelte"))
			// Truly unused dep AND dep only referenced inside nested astro/astro.config.mjs ARE caught.
			testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "unused-dev-dep", "package.json"))
			testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "astro-only-plugin", "package.json"))
			testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES), 2)
			// Zero unused/exports on vite.config.ts or src/vite-helper.ts, zero unresolved-imports on ./scripts/config-util.
			testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS), 0)
			testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS), 0)
			for d in res.diagnostics {
				testing.expectf(t, !strings.contains(d.file_path, "/astro/"), "unexpected diagnostic in astro/: %s (%s)", d.file_path, d.diag.found)
			}
		}
	}

	// 2. Explicit `opts.entry_points` + `[workspace].include = ["src/**"]` still treats root `vite.config.ts`
	//    as an entry point and dependency consumer; explicit `opts.ignore = ["vite.config.ts"]` skips it.
	{
		dir := _make_temp_project(t, "unused_include_root_config_ignore_and_entries")
		defer _cleanup_temp_project(dir)

		_write_project_file(t, dir, "package.json", `{
			"name": "root-config-ignore-test",
			"private": true,
			"devDependencies": {
				"@sveltejs/vite-plugin-svelte": "^5.0.0"
			}
		}`)
		_write_project_file(t, dir, "vite.config.ts", `
import { svelte } from "@sveltejs/vite-plugin-svelte";
export default { plugins: [svelte()] };
`)
		_write_project_file(t, dir, "src/app.ts", `console.log("app");`)

		inc := [1]string{"src/**"}
		entries := [1]string{"src/app.ts"}
		res1 := analyze_unused(Unused_Options{
			root_dir     = dir,
			include      = inc[:],
			entry_points = entries[:],
		})
		defer unused_result_destroy(&res1)
		testing.expect(t, !res1.oom_hit)
		testing.expect_value(t, _count_diag_code(&res1, lint_core.DIAG_X_LINT_UNUSED_FILES), 0)
		testing.expect_value(t, _count_diag_code(&res1, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES), 0)

		ign := [1]string{"vite.config.ts"}
		res2 := analyze_unused(Unused_Options{
			root_dir     = dir,
			include      = inc[:],
			ignore       = ign[:],
			entry_points = entries[:],
		})
		defer unused_result_destroy(&res2)
		testing.expect(t, !res2.oom_hit)
		testing.expect(t, _has_diag(&res2, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "@sveltejs/vite-plugin-svelte"))
	}
}

@(test)
test_bug3_bug5_bug8_bug10a_monorepo_runtime_siblings_jsx_runtime_and_fuzz :: proc(t: ^testing.T) {
	// 1. Bug 3 + Bug 5: Monorepo child packages importing `@mono/core` via root `tsconfig.json` `paths`
	//    and `package.json` `"workspaces"` (without duplicating `@mono/core` in child `dependencies`),
	//    plus sibling `.d.mts`/`.d.cts` alongside `.mjs`/`.cjs` runtime files!
	{
		dir := _make_temp_project(t, "bug3-bug5-mono")
		defer _cleanup_temp_project(dir)

		_write_project_file(t, dir, "package.json", `{
			"name": "mono-root",
			"private": true,
			"workspaces": ["packages/*"]
		}`)
		_write_project_file(t, dir, "tsconfig.json", `{
			"compilerOptions": {
				"paths": { "@mono/*": ["./packages/*/src/index.ts"] }
			}
		}`)
		_write_project_file(t, dir, "packages/core/package.json", `{
			"name": "@mono/core",
			"main": "./src/index.ts"
		}`)
		_write_project_file(t, dir, "packages/core/src/env.mjs", `export function readEnv() { return "ok"; }`)
		_write_project_file(t, dir, "packages/core/src/env.d.mts", `export declare function readEnv(): string;`)
		_write_project_file(t, dir, "packages/core/src/hash.cjs", `module.exports = { hash: (s) => s };`)
		_write_project_file(t, dir, "packages/core/src/hash.d.cts", `export declare function hash(s: string): string;`)
		_write_project_file(t, dir, "packages/core/src/index.ts", `
			import { readEnv } from "./env.mjs";
			import { hash } from "./hash.cjs";
			export function getVal() { return hash(readEnv()); }
		`)
		_write_project_file(t, dir, "packages/api/package.json", `{
			"name": "@mono/api",
			"main": "./src/index.ts"
		}`)
		_write_project_file(t, dir, "packages/api/src/index.ts", `
			import { getVal } from "@mono/core";
			import { missing } from "truly-unlisted-pkg";
			export function run() { return getVal() + String(missing); }
		`)

		res := analyze_unused(Unused_Options{root_dir = dir})
		defer unused_result_destroy(&res)

		testing.expect(t, !res.oom_hit)
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_UNLISTED_DEPENDENCIES, "@mono/core"), "workspace/paths package must NOT trigger X17005")
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_UNLISTED_DEPENDENCIES, "truly-unlisted-pkg"), "truly unlisted external package MUST still trigger X17005")
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "packages/core/src/env.mjs"), "env.mjs with sibling env.d.mts must NOT trigger X17001")
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "packages/core/src/hash.cjs"), "hash.cjs with sibling hash.d.cts must NOT trigger X17001")
	}

	// 2. Bug 8: Custom `jsxImportSource` runtime (`jsx`, `jsxs`, `jsxDEV`, `Fragment`) must NOT trigger X17002,
	//    while genuinely unused exports in the same file MUST still be flagged.
	{
		dir := _make_temp_project(t, "bug8-jsx-runtime")
		defer _cleanup_temp_project(dir)

		_write_project_file(t, dir, "package.json", `{"name":"jsx-app","main":"./src/main.tsx"}`)
		_write_project_file(t, dir, "tsconfig.json", `{
			"compilerOptions": {
				"jsx": "react-jsx",
				"jsxImportSource": "@jsx",
				"paths": { "@jsx/*": ["./src/*"] }
			}
		}`)
		_write_project_file(t, dir, "src/jsx-runtime.ts", `
			export function Fragment() { return null; }
			export function jsx() { return null; }
			export const jsxs = jsx;
			export const jsxDEV = jsx;
			export function deadRuntimeHelper() { return 0; }
		`)
		_write_project_file(t, dir, "src/main.tsx", `export function App() { return <div />; }`)

		res := analyze_unused(Unused_Options{root_dir = dir})
		defer unused_result_destroy(&res)

		testing.expect(t, !res.oom_hit)
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "src/jsx-runtime.ts"))
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "jsx"))
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "jsxs"))
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "jsxDEV"))
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "Fragment"))
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_EXPORTS, "deadRuntimeHelper"))
	}

	// 3. Bug 10a: `unused/files` auto-includes default `*.prop.*` / `*.fuzz.*` AND `[test.fuzz].patterns` from `mimir.toml`.
	{
		dir := _make_temp_project(t, "bug10a-fuzz-entries")
		defer _cleanup_temp_project(dir)

		_write_project_file(t, dir, "mimir.toml", `[test.fuzz]
patterns = ["fuzz/**/*.ts", "**/*.prop.*", "**/*.fuzz.*"]
`)
		_write_project_file(t, dir, "src/index.ts", `export const main = 1;`)
		_write_project_file(t, dir, "tests/core.prop.ts", `export function propRoundtrip(x: number) { return x; }`)
		_write_project_file(t, dir, "src/parser.fuzz.ts", `export function fuzzParse(s: string) { return s.length; }`)
		_write_project_file(t, dir, "fuzz/custom_target.ts", `export function fuzzCustom(s: string) { return s; }`)
		_write_project_file(t, dir, "src/dead.ts", `export const unused = 42;`)

		res := analyze_unused(Unused_Options{root_dir = dir})
		defer unused_result_destroy(&res)

		testing.expect(t, !res.oom_hit)
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "tests/core.prop.ts"))
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "src/parser.fuzz.ts"))
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "fuzz/custom_target.ts"))
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "src/dead.ts"))
	}
}

// =============================================================================
// Polyglot Root Discovery, Child Config Probing & Cross-Package Isolation (P0-4, P1-8)
// =============================================================================

@(test)
test_polyglot_single_frontend_both_include_modes :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "polyglot-single-fe")
	defer _cleanup_temp_project(dir)

	// Polyglot root: NO root package.json and NO root tsconfig.json.
	_write_project_file(t, dir, "apps/desktop/frontend/package.json", `{
		"name": "desktop-frontend",
		"private": true,
		"dependencies": {
			"react": "^18.3.0",
			"react-dom": "^18.3.0",
			"zod": "^3.23.0",
			"unused-runtime-dep": "^1.0.0"
		},
		"devDependencies": {
			"vite": "^6.0.0",
			"@vitejs/plugin-react": "^4.3.0",
			"vitest": "^2.0.0",
			"unused-dev-dep": "^1.0.0"
		},
		"scripts": {
			"test": "vitest run"
		}
	}`)
	_write_project_file(t, dir, "apps/desktop/frontend/tsconfig.json", `{
		"compilerOptions": {
			"jsx": "react-jsx",
			"paths": {
				"@/*": ["./src/*"]
			}
		}
	}`)
	_write_project_file(t, dir, "apps/desktop/frontend/vite.config.ts", `
		import { defineConfig } from "vite";
		import react from "@vitejs/plugin-react";
		export default defineConfig({ plugins: [react()] });
	`)
	_write_project_file(t, dir, "apps/desktop/frontend/src/lib/model.ts", `
		import { z } from "zod";
		export const Item = z.object({ id: z.string() });
	`)
	_write_project_file(t, dir, "apps/desktop/frontend/src/App.tsx", `
		import { Item } from "@/lib/model";
		export function App() { return <div>{String(Item)}</div>; }
	`)
	_write_project_file(t, dir, "apps/desktop/frontend/src/main.tsx", `
		import { createRoot } from "react-dom/client";
		import { App } from "@/App";
		createRoot(document.getElementById("root")!).render(<App />);
	`)
	_write_project_file(t, dir, "apps/desktop/frontend/src/orphan.ts", `
		export const dead = 1;
	`)

	// 1. Wide include: `apps/desktop/frontend/**`
	{
		inc := [1]string{"apps/desktop/frontend/**"}
		res := analyze_unused(Unused_Options{
			root_dir = dir,
			include  = inc[:],
		})
		defer unused_result_destroy(&res)

		testing.expect(t, !res.oom_hit)
		testing.expect_value(t, res.workspaces_found, u32(2))
		// Zero unresolved @/* aliases (X17008).
		testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS), 0)
		// Only orphan.ts is flagged X17001 (NOT main.tsx, App.tsx, model.ts, vite.config.ts).
		testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 1)
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "apps/desktop/frontend/src/orphan.ts"))
		// Used deps credited (react, react-dom, zod, vite, @vitejs/plugin-react, vitest), unused flagged.
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "unused-runtime-dep", "apps/desktop/frontend/package.json"))
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "unused-dev-dep", "apps/desktop/frontend/package.json"))
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "react"))
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "react-dom"))
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "zod"))
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "vite"))
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "@vitejs/plugin-react"))
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "vitest"))
	}

	// 2. Narrowed src-only include: `apps/desktop/frontend/src/**` (vite.config.ts is OUTSIDE include!)
	{
		inc := [1]string{"apps/desktop/frontend/src/**"}
		res := analyze_unused(Unused_Options{
			root_dir = dir,
			include  = inc[:],
		})
		defer unused_result_destroy(&res)

		testing.expect(t, !res.oom_hit)
		testing.expect_value(t, res.workspaces_found, u32(2))
		testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS), 0)
		testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 1)
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_FILES, "apps/desktop/frontend/src/orphan.ts"))
		// vite.config.ts MUST still be discovered at depth-1 of apps/desktop/frontend and credit its deps!
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "vite"))
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "@vitejs/plugin-react"))
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "unused-runtime-dep", "apps/desktop/frontend/package.json"))
		testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "unused-dev-dep", "apps/desktop/frontend/package.json"))
	}
}

@(test)
test_polyglot_two_frontends_strict_cross_package_isolation :: proc(t: ^testing.T) {
	dir := _make_temp_project(t, "polyglot-two-fe-isolation")
	defer _cleanup_temp_project(dir)

	// NO root package.json; two independent polyglot packages: apps/desktop/frontend and apps/web.
	_write_project_file(t, dir, "apps/desktop/frontend/package.json", `{
		"name": "desktop-fe",
		"dependencies": {
			"react": "^18.3.0",
			"zod": "^3.23.0"
		},
		"devDependencies": {
			"@types/node": "^22.0.0"
		}
	}`)
	_write_project_file(t, dir, "apps/desktop/frontend/tsconfig.json", `{
		"compilerOptions": {
			"jsx": "react-jsx",
			"paths": { "@/*": ["./src/*"] }
		}
	}`)
	_write_project_file(t, dir, "apps/desktop/frontend/src/util.ts", `
		import fs from "node:fs";
		import { z } from "zod";
		export const check = (s: string) => z.string().parse(fs.existsSync(s) ? s : "");
	`)
	_write_project_file(t, dir, "apps/desktop/frontend/src/main.tsx", `
		import { check } from "@/util";
		export function Main() { return <div>{check("a")}</div>; }
	`)

	_write_project_file(t, dir, "apps/web/package.json", `{
		"name": "web-srv",
		"dependencies": {
			"zod": "^3.23.0",
			"react": "^18.3.0",
			"hono": "^4.0.0"
		},
		"devDependencies": {
			"@types/node": "^22.0.0"
		}
	}`)
	_write_project_file(t, dir, "apps/web/tsconfig.json", `{
		"compilerOptions": {
			"paths": { "~/*": ["./src/*"] }
		}
	}`)
	_write_project_file(t, dir, "apps/web/src/routes.ts", `
		import { Hono } from "hono";
		export const app = new Hono();
	`)
	_write_project_file(t, dir, "apps/web/src/index.ts", `
		import { app } from "~/routes";
		console.log(app);
	`)

	res := analyze_unused(Unused_Options{root_dir = dir})
	defer unused_result_destroy(&res)

	testing.expect(t, !res.oom_hit)
	testing.expect_value(t, res.workspaces_found, u32(3))
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS), 0)
	testing.expect_value(t, _count_diag_code(&res, lint_core.DIAG_X_LINT_UNUSED_FILES), 0)

	// Strict P1-8 isolation:
	// - apps/desktop/frontend uses zod, react (via .tsx), and node:fs -> 0 unused deps there!
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "zod", "apps/desktop/frontend/package.json"))
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "react", "apps/desktop/frontend/package.json"))
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "@types/node", "apps/desktop/frontend/package.json"))

	// - apps/web uses ONLY hono -> zod, react, AND @types/node MUST all be flagged in apps/web/package.json!
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "zod", "apps/web/package.json"), "zod from frontend must NOT credit apps/web")
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "react", "apps/web/package.json"), "TSX in frontend must NOT credit react in non-JSX apps/web")
	testing.expect(t, _has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "@types/node", "apps/web/package.json"), "node:fs in frontend must NOT credit @types/node in apps/web")
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "hono", "apps/web/package.json"))
}

@(test)
test_polyglot_nested_mimir_toml_and_classic_root_unchanged :: proc(t: ^testing.T) {
	// 1. Polyglot root skips nested subdirectory containing its own `mimir.toml`, while running
	//    directly inside that subdirectory (classic root package.json) works 100% unchanged.
	{
		dir := _make_temp_project(t, "polyglot-nested-mimir")
		defer _cleanup_temp_project(dir)

		// Active polyglot frontend (no nested mimir.toml)
		_write_project_file(t, dir, "apps/web/package.json", `{
			"name": "web",
			"dependencies": { "used-web": "^1.0.0", "dead-web": "^1.0.0" }
		}`)
		_write_project_file(t, dir, "apps/web/src/index.ts", `
			import "used-web";
			export const ok = 1;
		`)

		// Standalone nested subproject with its OWN mimir.toml
		_write_project_file(t, dir, "apps/desktop/frontend/mimir.toml", `[workspace]
include = ["src/**"]
ignore = []
respect_gitignore = true
threads = 0
`)
		_write_project_file(t, dir, "apps/desktop/frontend/package.json", `{
			"name": "nested-fe",
			"dependencies": { "nested-unused-dep": "^1.0.0" }
		}`)
		_write_project_file(t, dir, "apps/desktop/frontend/vite.config.ts", `
			import "nested-config-dep";
			export default {};
		`)
		_write_project_file(t, dir, "apps/desktop/frontend/src/main.tsx", `export const a = 1;`)
		_write_project_file(t, dir, "apps/desktop/frontend/src/orphan.ts", `export const b = 2;`)

		// A. From polyglot root: ONLY apps/web is discovered; apps/desktop/frontend is skipped!
		root_res := analyze_unused(Unused_Options{root_dir = dir})
		defer unused_result_destroy(&root_res)

		testing.expect(t, !root_res.oom_hit)
		testing.expect_value(t, root_res.workspaces_found, u32(2))
		testing.expect(t, _has_diag(&root_res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "dead-web", "apps/web/package.json"))
		testing.expect(t, !_has_diag(&root_res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "nested-unused-dep"), "nested mimir.toml package must be skipped from parent root")
		testing.expect(t, !_has_diag(&root_res, lint_core.DIAG_X_LINT_UNUSED_FILES, "apps/desktop/frontend/src/orphan.ts"), "nested mimir.toml files must be skipped from parent root")

		// B. Running directly inside apps/desktop/frontend (classic root package.json): unchanged!
		nested_root := fmt.aprintf("%s/apps/desktop/frontend", dir, allocator = context.allocator)
		defer delete(nested_root, context.allocator)

		nested_res := analyze_unused(Unused_Options{root_dir = nested_root})
		defer unused_result_destroy(&nested_res)

		testing.expect(t, !nested_res.oom_hit)
		testing.expect_value(t, nested_res.workspaces_found, u32(1))
		testing.expect(t, _has_diag(&nested_res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "nested-unused-dep", "package.json"))
		testing.expect(t, _has_diag(&nested_res, lint_core.DIAG_X_LINT_UNUSED_FILES, "src/orphan.ts"))
	}

	// 2. Classic root `package.json` repo (no workspaces globs) with an unrelated nested
	//    `examples/demo/package.json` does NOT auto-discover sub-packages (100% unchanged!).
	{
		dir := _make_temp_project(t, "classic-root-pkg")
		defer _cleanup_temp_project(dir)

		_write_project_file(t, dir, "package.json", `{
			"name": "classic-app",
			"dependencies": { "root-used": "^1.0.0" }
		}`)
		_write_project_file(t, dir, "src/index.ts", `
			import "root-used";
			export const ok = 1;
		`)
		_write_project_file(t, dir, "examples/demo/package.json", `{
			"name": "demo",
			"dependencies": { "demo-unused": "^1.0.0" }
		}`)
		_write_project_file(t, dir, "examples/demo/src/index.ts", `export const demo = 1;`)

		res := analyze_unused(Unused_Options{root_dir = dir})
		defer unused_result_destroy(&res)

		testing.expect(t, !res.oom_hit)
		testing.expect_value(t, res.workspaces_found, u32(1))
		testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "demo-unused"))
	}
}

@(test)
test_rust_and_tauri_script_binaries_recognized :: proc(t: ^testing.T) {
	testing.expect(t, is_posix_builtin("cargo"), "cargo must be recognized as an OS/toolchain binary")
	testing.expect(t, is_posix_builtin("rustc"), "rustc must be recognized as an OS/toolchain binary")
	testing.expect(t, is_posix_builtin("rustup"), "rustup must be recognized as an OS/toolchain binary")

	dir := _make_temp_project(t, "tauri-rust-bins")
	defer _cleanup_temp_project(dir)

	_write_project_file(t, dir, "package.json", `{
		"name": "tauri-react-app",
		"devDependencies": {
			"@tauri-apps/cli": "^2.0.0"
		},
		"scripts": {
			"tauri": "tauri",
			"test:rust": "cargo test --manifest-path src-tauri/Cargo.toml",
			"check:rust": "rustc --version && rustup show active-toolchain"
		}
	}`)
	_write_project_file(t, dir, "src/index.ts", `export const app = "ok";`)

	res := analyze_unused(Unused_Options{root_dir = dir})
	defer unused_result_destroy(&res)

	testing.expect(t, !res.oom_hit)
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_BINARIES, "cargo"))
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_BINARIES, "rustc"))
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_BINARIES, "rustup"))
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_BINARIES, "tauri"))
	testing.expect(t, !_has_diag(&res, lint_core.DIAG_X_LINT_UNUSED_DEPENDENCIES, "@tauri-apps/cli"))
}
