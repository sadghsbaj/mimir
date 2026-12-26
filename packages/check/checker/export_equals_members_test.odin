package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"

@(private = "file")
_eeq_cfg :: proc() -> program.Load_Config {
	cfg := program.DEFAULT_LOAD_CONFIG
	cfg.options.strict = true
	cfg.options.es_module_interop = true
	cfg.options.allow_synthetic_default_imports = true
	return cfg
}

@(private = "file")
_eeq_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_eeq_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("[%s] unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, label)
}

@(private = "file")
_eeq_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string) {
	if !_eeq_has_code(res, code) {
		log.errorf("[%s] expected diag code=%v, got %d diagnostics:", label, code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _eeq_has_code(res, code), label)
}

// =============================================================================
// Report #5: `export = Class` resolves static members, NEVER instance methods
// =============================================================================

@(test)
test_report5_export_equals_class_static_vs_instance_once :: proc(t: ^testing.T) {
	events_dts :: `
declare module "events" {
	interface StaticEventEmitterOptions {
		signal?: unknown;
	}
	interface EventEmitter extends NodeJS.EventEmitter {}
	class EventEmitter {
		constructor(options?: { captureRejections?: boolean });
		static once(
			emitter: NodeJS.EventEmitter,
			eventName: string | symbol,
			options?: StaticEventEmitterOptions,
		): Promise<any[]>;
		static once(
			emitter: { addEventListener(type: string, cb: () => void): void },
			eventName: string,
			options?: StaticEventEmitterOptions,
		): Promise<any[]>;
		static defaultMaxListeners: number;
	}
	import internal = require("node:events");
	namespace EventEmitter {
		export { internal as EventEmitter };
		export interface Abortable {
			signal?: unknown;
		}
	}
	global {
		namespace NodeJS {
			interface EventEmitter {
				once(eventName: string | symbol, listener: (...args: any[]) => void): this;
				emit(eventName: string | symbol, ...args: any[]): boolean;
			}
		}
	}
	export = EventEmitter;
}
declare module "node:events" {
	import events = require("events");
	export = events;
}
declare module "node:events-star" {
	export * from "events";
}
declare module "only-class" {
	class Base {
		static baseHelper(x: number): string;
		baseInstanceOnly(): void;
	}
	class Sub extends Base {
		static once(x: number): Promise<string>;
		once(x: string): boolean;
		instanceOnly(): void;
	}
	export = Sub;
}
declare module "only-class-star" {
	export * from "only-class";
}
`

	// Positive 1: exact Report #5 repro (`node:events`, `events`, and `export * from "events"`).
	{
		files := [2]program.Memory_File{
			{path = "/app/events.d.ts", content = events_dts},
			{
				path = "/app/main.ts",
				content = `
import { once, EventEmitter, defaultMaxListeners, type Abortable } from "node:events";
import { once as onceStar, EventEmitter as EEStar, type Abortable as AbortStar } from "node:events-star";
import { once as subOnce, baseHelper } from "only-class";
import { once as subOnceStar, baseHelper as baseHelperStar } from "only-class-star";

const bus = new EventEmitter();
void once(bus, "close").then((args) => {
	const arr: any[] = args;
	void arr;
});
const dml: number = defaultMaxListeners;
const ab: Abortable = {};

const bus2 = new EEStar();
void onceStar(bus2, "close").then(() => {});
const ab2: AbortStar = ab;

const p1: Promise<string> = subOnce(42);
const s1: string = baseHelper(1);
const p2: Promise<string> = subOnceStar(7);
const s2: string = baseHelperStar(2);
void dml;
void ab2;
void p1;
void s1;
void p2;
void s2;
`,
			},
		}
		roots := [2]string{"/app/events.d.ts", "/app/main.ts"}
		res := check_memory_files(files[:], roots[:], _eeq_cfg())
		defer check_memory_result_destroy(&res)
		_eeq_expect_ok(t, &res, "report5_static_once_positive")
	}

	// Negative 1: calling imported `once` with the INSTANCE signature must fail with T3132.
	{
		files := [2]program.Memory_File{
			{path = "/app/events.d.ts", content = events_dts},
			{
				path = "/app/main.ts",
				content = `
import { once } from "node:events";
void once("close", () => {});
`,
			},
		}
		roots := [2]string{"/app/events.d.ts", "/app/main.ts"}
		res := check_memory_files(files[:], roots[:], _eeq_cfg())
		defer check_memory_result_destroy(&res)
		_eeq_expect_code(t, &res, diag.DIAG_T_NO_OVERLOAD_MATCHES, "report5_instance_sig_must_fail")
	}

	// Negative 2: importing an instance-only method (`emit`) from `node:events` must emit T3117.
	{
		files := [2]program.Memory_File{
			{path = "/app/events.d.ts", content = events_dts},
			{
				path = "/app/main.ts",
				content = `
import { emit } from "node:events";
void emit;
`,
			},
		}
		roots := [2]string{"/app/events.d.ts", "/app/main.ts"}
		res := check_memory_files(files[:], roots[:], _eeq_cfg())
		defer check_memory_result_destroy(&res)
		_eeq_expect_code(t, &res, diag.DIAG_T_MODULE_NO_EXPORT, "report5_instance_only_emit_must_fail")
	}

	// Negative 3: importing an instance-only method from `only-class` or nonexistent name must emit T3117.
	{
		files := [2]program.Memory_File{
			{path = "/app/events.d.ts", content = events_dts},
			{
				path = "/app/main.ts",
				content = `
import { instanceOnly } from "only-class";
void instanceOnly;
`,
			},
		}
		roots := [2]string{"/app/events.d.ts", "/app/main.ts"}
		res := check_memory_files(files[:], roots[:], _eeq_cfg())
		defer check_memory_result_destroy(&res)
		_eeq_expect_code(t, &res, diag.DIAG_T_MODULE_NO_EXPORT, "report5_only_class_instance_must_fail")
	}
}

// =============================================================================
// Report #6: `export = value` named exports (interface-typed value + merged namespace + `export *`)
// =============================================================================

@(test)
test_report6_export_equals_value_typed_module_exports :: proc(t: ^testing.T) {
	path_dts :: `
declare module "path" {
	namespace path {
		interface ParsedPath {
			root: string;
			dir: string;
			base: string;
			ext: string;
			name: string;
		}
		interface PlatformPath {
			join(...paths: string[]): string;
			extname(path: string): string;
			readonly sep: "\\" | "/";
			parse(path: string): ParsedPath;
			readonly posix: PlatformPath;
		}
	}
	const path: path.PlatformPath;
	export = path;
}
declare module "node:path" {
	import path = require("path");
	export = path;
}
declare module "node:path-star" {
	export * from "path";
}
`

	// Positive 1: direct named value + type imports from `node:path`, `path`, `node:path-star`,
	// chained re-exports, local re-exports, physical `export =`, namespace & default imports,
	// `typeof import("node:path").join`, and `verbatimModuleSyntax: true`.
	{
		files := [6]program.Memory_File{
			{path = "/app/path.d.ts", content = path_dts},
			{
				path = "/app/phys_path.d.ts",
				content = `
declare namespace physPath {
	interface Api {
		join(...paths: string[]): string;
		extname(p: string): string;
	}
}
declare const physPath: physPath.Api;
export = physPath;
`,
			},
			{
				path = "/app/reexport_named.ts",
				content = `
export { join, extname as ext } from "node:path";
`,
			},
			{
				path = "/app/reexport_local.ts",
				content = `
import { join } from "node:path";
export { join as localJoin };
`,
			},
			{
				path = "/app/reexport_star.ts",
				content = `
export * from "node:path-star";
`,
			},
			{
				path = "/app/main.ts",
				content = `
import pathDefault, { extname, join, sep, type PlatformPath, type ParsedPath } from "node:path";
import * as pathNs from "node:path";
import { join as rawJoin, type PlatformPath as RawPlatformPath } from "path";
import { extname as starExt, join as starJoin, type PlatformPath as StarPlatformPath } from "node:path-star";
import { join as physJoin, type Api as PhysApi } from "./phys_path";
import { join as reJoin, ext as reExt } from "./reexport_named";
import * as reNamedNs from "./reexport_named";
import { localJoin } from "./reexport_local";
import { join as fileStarJoin, extname as fileStarExt, type ParsedPath as FileStarParsed } from "./reexport_star";
import * as fileStarNs from "./reexport_star";

export const suffix: string = extname(join("web", "index.html"));
export const s1: "\\" | "/" = sep;
export const s2: string = pathDefault.join("a", "b");
export const s3: string = pathNs.extname("index.html");
export const s4: string = rawJoin("a", "b");
export const s5: string = starExt(starJoin("a", "b.ts"));
export const s6: string = physJoin("a", "b");
export const s7: string = reExt(reJoin("a", "b.ts"));
export const s8: string = reNamedNs.join("a", "b");
export const s9: string = localJoin("a", "b");
export const s10: string = fileStarExt(fileStarJoin("a", "b.ts"));
export const s11: string = fileStarNs.join("a", "b");

export type P1 = PlatformPath;
export type P2 = RawPlatformPath;
export type P3 = StarPlatformPath;
export type P4 = ParsedPath;
export type P5 = FileStarParsed;
export type P6 = PhysApi;
export type J1 = typeof import("node:path").join;
export type J2 = typeof import("node:path").posix.join;
export type P7 = import("node:path").PlatformPath;
export const fnCheck: J1 = join;
export const fnCheck2: J2 = join;
`,
			},
		}
		roots := [2]string{"/app/path.d.ts", "/app/main.ts"}
		cfg := _eeq_cfg()
		cfg.options.verbatim_module_syntax = true
		res := check_memory_files(files[:], roots[:], cfg)
		defer check_memory_result_destroy(&res)
		_eeq_expect_ok(t, &res, "report6_node_path_full_positive")
	}

	// Negative 1: importing a genuinely nonexistent name from `node:path` must STILL emit T3117.
	{
		files := [2]program.Memory_File{
			{path = "/app/path.d.ts", content = path_dts},
			{
				path = "/app/main.ts",
				content = `
import { definitelyDoesNotExist } from "node:path";
void definitelyDoesNotExist;
`,
			},
		}
		roots := [2]string{"/app/path.d.ts", "/app/main.ts"}
		res := check_memory_files(files[:], roots[:], _eeq_cfg())
		defer check_memory_result_destroy(&res)
		_eeq_expect_code(t, &res, diag.DIAG_T_MODULE_NO_EXPORT, "report6_nonexistent_node_path_must_fail")
	}

	// Negative 2: importing a genuinely nonexistent name from `node:path-star` must STILL emit T3117.
	{
		files := [2]program.Memory_File{
			{path = "/app/path.d.ts", content = path_dts},
			{
				path = "/app/main.ts",
				content = `
import { nope } from "node:path-star";
void nope;
`,
			},
		}
		roots := [2]string{"/app/path.d.ts", "/app/main.ts"}
		res := check_memory_files(files[:], roots[:], _eeq_cfg())
		defer check_memory_result_destroy(&res)
		_eeq_expect_code(t, &res, diag.DIAG_T_MODULE_NO_EXPORT, "report6_nonexistent_node_path_star_must_fail")
	}

	// Negative 3: imported `join` has real type `(...paths: string[]) => string`, NOT `any`.
	{
		files := [2]program.Memory_File{
			{path = "/app/path.d.ts", content = path_dts},
			{
				path = "/app/main.ts",
				content = `
import { join } from "node:path";
const bad: number = join("a", "b");
void bad;
`,
			},
		}
		roots := [2]string{"/app/path.d.ts", "/app/main.ts"}
		res := check_memory_files(files[:], roots[:], _eeq_cfg())
		defer check_memory_result_destroy(&res)
		_eeq_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "report6_join_return_type_mismatch")
	}

	// Negative 4: using value-only `export =` property `join` in type position must emit value_used_as_type.
	{
		files := [2]program.Memory_File{
			{path = "/app/path.d.ts", content = path_dts},
			{
				path = "/app/main.ts",
				content = `
import { join } from "node:path";
type Bad = join;
export type { Bad };
`,
			},
		}
		roots := [2]string{"/app/path.d.ts", "/app/main.ts"}
		res := check_memory_files(files[:], roots[:], _eeq_cfg())
		defer check_memory_result_destroy(&res)
		_eeq_expect_code(t, &res, diag.DIAG_T_VALUE_ONLY_TYPE, "report6_join_value_used_as_type")
	}
}

// =============================================================================
// Intersection `export =`, global-value `export =`, and cycle safety
// =============================================================================

@(test)
test_export_equals_value_typed_intersection_global_and_cycles :: proc(t: ^testing.T) {
	// Positive: `node:constants`-style intersection `export =` and `node:process`-style global `export =`.
	{
		files := [2]program.Memory_File{
			{
				path = "/app/node_like.d.ts",
				content = `
declare module "my-constants" {
	interface Errno { readonly ENOENT: number; }
	interface Signals { readonly SIGINT: number; }
	const exp: Errno & Signals;
	export = exp;
}
declare module "my-process" {
	global {
		namespace MyNode {
			interface Process {
				readonly argv: string[];
				cwd(): string;
			}
		}
		var myProcess: MyNode.Process;
	}
	export = myProcess;
}
declare module "node:my-process" {
	import p = require("my-process");
	export = p;
}
`,
			},
			{
				path = "/app/main.ts",
				content = `
import { ENOENT, SIGINT } from "my-constants";
import { argv, cwd } from "node:my-process";

const code: number = ENOENT + SIGINT;
const args: string[] = argv;
const dir: string = cwd();
void code;
void args;
void dir;
`,
			},
		}
		roots := [2]string{"/app/node_like.d.ts", "/app/main.ts"}
		res := check_memory_files(files[:], roots[:], _eeq_cfg())
		defer check_memory_result_destroy(&res)
		_eeq_expect_ok(t, &res, "export_equals_intersection_and_global_positive")
	}

	// Cycle safety: mutual `export *` + missing name must terminate cleanly without hanging or leaking.
	{
		files := [3]program.Memory_File{
			{path = "/app/a.ts", content = `export * from "./b";`},
			{path = "/app/b.ts", content = `export * from "./a";`},
			{path = "/app/main.ts", content = `import { missing } from "./a"; void missing;`},
		}
		roots := [1]string{"/app/main.ts"}
		res := check_memory_files(files[:], roots[:], _eeq_cfg())
		defer check_memory_result_destroy(&res)
		_eeq_expect_code(t, &res, diag.DIAG_T_MODULE_NO_EXPORT, "export_equals_star_cycle_safe")
	}
}
