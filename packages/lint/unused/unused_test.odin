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
