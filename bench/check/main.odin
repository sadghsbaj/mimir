#+vet explicit-allocators
package bench_check

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import "mimir:diag"
import checker "mimir_check:checker"
import libs "mimir_check:libs"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

Generated_App :: struct {
	files:       []program.Memory_File,
	roots:       []string,
	owned_strs:  [dynamic]string,
	total_bytes: int,
	total_lines: int,
}

@(private = "file")
_destroy_app :: proc(app: ^Generated_App, alloc: mem.Allocator) {
	for s in app.owned_strs {
		delete(s, alloc)
	}
	delete(app.owned_strs)
	delete(app.files, alloc)
	delete(app.roots, alloc)
	app^ = {}
}

// Generate a realistic multi-file strict TypeScript application with `module_count`
// interconnected modules: shared domain models, discriminated-union state machine,
// generic repositories, mapped/conditional utilities, CFA narrowing, classes, and async pipelines.
@(private = "file", require_results)
_generate_strict_ts_app :: proc(module_count: int, alloc: mem.Allocator) -> Generated_App {
	app: Generated_App
	app.files, _ = make([]program.Memory_File, module_count, alloc)
	app.roots, _ = make([]string, module_count, alloc)
	app.owned_strs, _ = make([dynamic]string, 0, module_count * 2, alloc)

	// File 0: Shared domain primitives, utility types, discriminated unions, and generic base classes.
	shared_path := strings.clone("/bench/shared.ts", alloc)
	shared_src := strings.clone(
		`export type Id<Brand extends string> = string & { readonly __brand?: Brand };
export type Nullable<T> = T | null | undefined;
export type DeepReadonly<T> = { readonly [K in keyof T]: T[K] };
export type EventName<K extends string> = ` + "`on${Capitalize<K>}`" + `;

export interface Entity {
	readonly id: string;
	readonly createdAt: number;
	version: number;
}

export interface User extends Entity {
	name: string;
	email: string;
	role: "admin" | "member" | "guest";
	active: boolean;
}

export type AppAction =
	| { kind: "login"; user: User; at: number }
	| { kind: "logout"; reason: string }
	| { kind: "rename"; id: string; nextName: string }
	| { kind: "bump"; delta: number };

export interface ResultOk<T> { ok: true; value: T; }
export interface ResultErr<E> { ok: false; error: E; }
export type Result<T, E = string> = ResultOk<T> | ResultErr<E>;

export function ok<T>(value: T): Result<T, never> {
	return { ok: true, value };
}

export function err<E>(error: E): Result<never, E> {
	return { ok: false, error };
}

export function mapResult<T, U, E>(r: Result<T, E>, fn: (v: T) => U): Result<U, E> {
	if (r.ok) {
		return ok(fn(r.value));
	}
	return r;
}

export function isString(v: unknown): v is string {
	return typeof v === "string";
}

export function describeAction(a: AppAction): string {
	switch (a.kind) {
		case "login":
			return a.user.name + ":" + a.at.toFixed();
		case "logout":
			return "bye:" + a.reason;
		case "rename":
			return a.id + "->" + a.nextName;
		case "bump":
			return a.delta.toFixed();
		default: {
			const _exhaustive: never = a;
			return _exhaustive;
		}
	}
}

export class Repository<T extends Entity> {
	protected items: T[] = [];
	public add(item: T): this {
		this.items.push(item);
		return this;
	}
	public count(): number {
		return this.items.length;
	}
	public mapItems<U>(fn: (item: T) => U): U[] {
		return this.items.map(fn);
	}
}
`,
		alloc,
	)
	append(&app.owned_strs, shared_path, shared_src)
	app.files[0] = program.Memory_File{path = shared_path, content = shared_src}
	app.roots[0] = shared_path
	app.total_bytes += len(shared_src)
	app.total_lines += strings.count(shared_src, "\n")

	// Remaining modules organized in 4 cohesive domain clusters (great FENNEL locality!).
	for i in 1 ..< module_count {
		cluster := (i - 1) % 4
		path := fmt.aprintf("/bench/c%d/mod_%03d.ts", cluster, i, allocator = alloc)

		sb: strings.Builder
		strings.builder_init(&sb, alloc)

		strings.write_string(
			&sb,
			`import {
	Repository,
	ok,
	err,
	mapResult,
	isString,
	describeAction,
	type Entity,
	type User,
	type AppAction,
	type Result,
	type DeepReadonly,
	type EventName,
} from "../shared";
`,
		)
		// Import previous module in the same cluster to form realistic import chains.
		if i > 4 {
			prev := i - 4
			fmt.sbprintf(&sb, "import {{ Service%03d, createRecord%03d, type Record%03d }} from \"./mod_%03d\";\n", prev, prev, prev, prev)
		}

		fmt.sbprintf(&sb, "\nexport interface Record%03d extends Entity {{\n", i)
		strings.write_string(&sb, "\tlabel: string;\n\tscore: number;\n\ttags: string[];\n\tmeta?: { owner: string; priority: 1 | 2 | 3 };\n}\n\n")
		fmt.sbprintf(&sb, "export type Patch%03d = Partial<Pick<Record%03d, \"label\" | \"score\" | \"tags\">>;\n", i, i)
		fmt.sbprintf(&sb, "export type Frozen%03d = DeepReadonly<Record%03d>;\n", i, i)
		fmt.sbprintf(&sb, "export type Ev%03d = EventName<\"change\" | \"save\">;\n\n", i)
		fmt.sbprintf(&sb, "export function createRecord%03d(id: string, label: string, score: number): Record%03d {{\n", i, i)
		strings.write_string(&sb, "\treturn {\n\t\tid,\n\t\tcreatedAt: score * 10,\n\t\tversion: 1,\n\t\tlabel,\n\t\tscore,\n\t\ttags: [label],\n\t\tmeta: { owner: id, priority: 2 },\n\t};\n}\n\n")
		fmt.sbprintf(&sb, "export function normalizeInput%03d(v: string | number | null | undefined): string {{\n", i)
		strings.write_string(&sb, "\tif (isString(v)) {\n\t\treturn v.toUpperCase();\n\t}\n\tif (v == null) {\n\t\treturn \"empty\";\n\t}\n\treturn v.toFixed();\n}\n\n")
		fmt.sbprintf(&sb, "export function scoreSummary%03d(r: Record%03d, fallback: number): number {{\n", i, i)
		strings.write_string(&sb, "\tconst owner = r.meta ? r.meta.owner.length : 0;\n\tlet total: number = r.score + owner + fallback;\n\tif (r.tags.length > 0) {\n\t\ttotal = total + r.tags.length;\n\t}\n\treturn total;\n}\n\n")
		fmt.sbprintf(&sb, "export class Service%03d extends Repository<Record%03d> {{\n", i, i)
		fmt.sbprintf(&sb, "\tpublic readonly namespace: string = \"c%d_m%03d\";\n\n", cluster, i)
		fmt.sbprintf(&sb, "\tpublic ingest(id: string, label: string, raw: string | number): Result<Record%03d, string> {{\n", i)
		strings.write_string(&sb, "\t\tconst score = typeof raw === \"number\" ? raw : raw.length;\n\t\tif (score < 0) {\n\t\t\treturn err(\"negative_score\");\n\t\t}\n")
		fmt.sbprintf(&sb, "\t\tconst rec = createRecord%03d(id, label, score);\n", i)
		strings.write_string(&sb, "\t\tthis.add(rec);\n\t\treturn ok(rec);\n\t}\n\n")
		strings.write_string(&sb, "\tpublic dispatch(action: AppAction): string {\n\t\tconst summary = describeAction(action);\n\t\tif (action.kind === \"login\") {\n\t\t\treturn summary + \":\" + action.user.email;\n\t\t}\n\t\tif (action.kind === \"bump\") {\n\t\t\treturn summary + \":\" + (action.delta + this.count()).toFixed();\n\t\t}\n\t\treturn summary;\n\t}\n\n")
		strings.write_string(&sb, "\tpublic labels(): string[] {\n\t\treturn this.mapItems((item) => item.label);\n\t}\n}\n\n")
		fmt.sbprintf(&sb, "export async function runPipeline%03d(user: User, input: string | number | null): Promise<Result<number, string>> {{\n", i)
		fmt.sbprintf(&sb, "\tconst svc = new Service%03d();\n", i)
		fmt.sbprintf(&sb, "\tconst norm = normalizeInput%03d(input);\n", i)
		fmt.sbprintf(&sb, "\tconst res = svc.ingest(user.id, norm, user.version + %d);\n", i)
		fmt.sbprintf(&sb, "\tconst mapped = mapResult(res, (rec) => scoreSummary%03d(rec, %d));\n", i, i)
		fmt.sbprintf(&sb, "\tconst ev: Ev%03d = \"onSave\";\n", i)
		fmt.sbprintf(&sb, "\tconst _d = svc.dispatch({{ kind: \"login\", user, at: %d }});\n", i)
		strings.write_string(&sb, "\tif (ev === \"onSave\" && _d.length > 0) {\n\t\treturn mapped;\n\t}\n\treturn err(\"unreachable\");\n}\n")

		if i > 4 {
			prev := i - 4
			fmt.sbprintf(&sb, "\nexport function bridgePrev%03d(p: Record%03d): string {{\n", i, prev)
			fmt.sbprintf(&sb, "\tconst ps = new Service%03d();\n", prev)
			fmt.sbprintf(&sb, "\tconst fresh = createRecord%03d(p.id, p.label, p.score + 1);\n", prev)
			strings.write_string(&sb, "\tps.add(fresh);\n\treturn ps.labels().join(\",\");\n}\n")
		}

		src := strings.to_string(sb)
		append(&app.owned_strs, path, src)
		app.files[i] = program.Memory_File{path = path, content = src}
		app.roots[i] = path
		app.total_bytes += len(src)
		app.total_lines += strings.count(src, "\n")
	}

	return app
}

@(private = "file")
_write_fixture_to_disk :: proc(out_dir: string, size_name: string, alloc: mem.Allocator) {
	count := 24
	if size_name == "medium" {
		count = 24
	} else if size_name == "large" {
		count = 100
	} else if size_name == "xlarge" {
		count = 500
	} else if parsed, ok := strconv.parse_int(size_name); ok && parsed >= 1 {
		count = parsed
	}
	app := _generate_strict_ts_app(count, alloc)
	defer _destroy_app(&app, alloc)

	_ = os.make_directory_all(out_dir)

	// Write tsconfig.json matching strict modern settings.
	tsconfig_src := `{
  "compilerOptions": {
    "target": "ES2022",
    "module": "ESNext",
    "moduleResolution": "Bundler",
    "strict": true,
    "noEmit": true,
    "skipLibCheck": true,
    "lib": ["ES2022"]
  },
  "include": ["**/*.ts"]
}
`
	tc_path, _ := filepath.join({out_dir, "tsconfig.json"}, alloc)
	defer delete(tc_path, alloc)
	_ = os.write_entire_file(tc_path, transmute([]u8)tsconfig_src)

	for mf in app.files {
		rel := strings.trim_prefix(mf.path, "/bench/")
		full, _ := filepath.join({out_dir, rel}, alloc)
		defer delete(full, alloc)
		dir := filepath.dir(full)
		_ = os.make_directory_all(dir)
		_ = os.write_entire_file(full, transmute([]u8)mf.content)
	}
	fmt.printf("Wrote %s fixture (%d files, %d LOC, %.1f KB) to %s\n", size_name, count, app.total_lines, f64(app.total_bytes) / 1024.0, out_dir)
}

@(private = "file", require_results)
_read_peak_rss_kb :: proc(alloc: mem.Allocator) -> i64 {
	data, err := os.read_entire_file("/proc/self/status", alloc)
	if err != nil {
		return -1
	}
	defer delete(data, alloc)
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		if strings.has_prefix(line, "VmHWM:") {
			rest := strings.trim_space(line[len("VmHWM:"):])
			fields := strings.fields(rest, alloc)
			defer delete(fields, alloc)
			if len(fields) > 0 {
				if v, ok := strconv.parse_i64(fields[0]); ok {
					return v
				}
			}
		}
	}
	return -1
}

@(private = "file")
_run_workload :: proc(
	name: string,
	app: ^Generated_App,
	cfg: program.Load_Config,
	iters: int,
	alloc: mem.Allocator,
) {
	best_load_ns := max(i64)
	best_check1_ns := max(i64)
	best_check4_ns := max(i64)
	diag_count_1 := 0
	diag_count_4 := 0

	for _ in 0 ..< iters {
		t0 := time.now()
		prog, ok := program.program_load_memory(app.files, app.roots, cfg, alloc)
		load_ns := time.duration_nanoseconds(time.since(t0))
		if prog == nil {
			fmt.printf("[%-16s] FAILED TO LOAD (nil prog)\n", name)
			return
		}
		if !ok {
			fmt.printf("[%-16s] LOAD DIAGS (%d):\n", name, len(prog.diags.items))
			for idx in 0 ..< min(len(prog.diags.items), 5) {
				d := prog.diags.items[idx]
				fmt.printf("  diag[%d]: code=%v tag=%s exp=%q found=%q\n", idx, d.code, d.tag, d.expected, d.found)
			}
		}
		if load_ns < best_load_ns {
			best_load_ns = load_ns
		}

		// 1-core check
		bag1: diag.Diag_Bag
		_ = diag.bag_init(&bag1, diag.Bag_Options{unlimited = true}, alloc)
		t1 := time.now()
		_, _ = checker.check_program_parallel(prog, &bag1, checker.Check_Pool_Options{
			worker_count            = 1,
			memory_budget_bytes     = 0,
			use_fennel_partitioning = false,
		}, alloc)
		c1_ns := time.duration_nanoseconds(time.since(t1))
		diag_count_1 = len(bag1.items)
		diag.bag_destroy(&bag1)
		if c1_ns < best_check1_ns {
			best_check1_ns = c1_ns
		}

		// 4-core FENNEL check
		bag4: diag.Diag_Bag
		_ = diag.bag_init(&bag4, diag.Bag_Options{unlimited = true}, alloc)
		t4 := time.now()
		_, _ = checker.check_program_parallel(prog, &bag4, checker.Check_Pool_Options{
			worker_count            = 4,
			memory_budget_bytes     = 0,
			use_fennel_partitioning = true,
		}, alloc)
		c4_ns := time.duration_nanoseconds(time.since(t4))
		diag_count_4 = len(bag4.items)
		diag.bag_destroy(&bag4)
		if c4_ns < best_check4_ns {
			best_check4_ns = c4_ns
		}

		program.program_destroy(prog)
	}

	load_ms := f64(best_load_ns) / 1e6
	c1_ms := f64(best_check1_ns) / 1e6
	c4_ms := f64(best_check4_ns) / 1e6
	e2e1_ms := load_ms + c1_ms
	e2e4_ms := load_ms + c4_ms
	mb := f64(app.total_bytes) / (1024.0 * 1024.0)
	tp_c4 := mb / (c4_ms / 1000.0)
	loc_s := f64(app.total_lines) / (e2e4_ms / 1000.0)
	speedup := c1_ms / max(c4_ms, 0.001)

	fmt.printf(
		"%-16s | %3d files (%5d LOC, %5.1f KB) | Load+Bind: %6.2f ms | Check 1T: %6.2f ms | Check 4T: %6.2f ms (%.2fx) | E2E 4T: %6.2f ms | Check4T: %5.1f MB/s | E2E: %7.0f LOC/s | diags=%d/%d\n",
		name,
		len(app.files),
		app.total_lines,
		f64(app.total_bytes) / 1024.0,
		load_ms,
		c1_ms,
		c4_ms,
		speedup,
		e2e4_ms,
		tp_c4,
		loc_s,
		diag_count_1,
		diag_count_4,
	)
	_ = e2e1_ms
}

main :: proc() {
	alloc := context.allocator

	// Optional CLI mode: `--write-fixture <dir> [medium|large|xlarge]` for apples-to-apples tsgo/tsc head-to-head!
	if len(os.args) >= 3 && os.args[1] == "--write-fixture" {
		size_name := os.args[3] if len(os.args) >= 4 else "large"
		_write_fixture_to_disk(os.args[2], size_name, alloc)
		return
	}

	// Optional CLI mode: `--check-tsconfig <tsconfig.json> [lib_dir]` for true cold-process CLI duel vs tsgo!
	if len(os.args) >= 3 && os.args[1] == "--check-tsconfig" {
		tc_path := os.args[2]
		lib_dir := os.args[3] if len(os.args) >= 4 else "references/typescript/src/lib"
		cfg := program.Load_Config{
			use_builtin_prelude          = false,
			lib_dir                      = lib_dir,
			emit_unresolved_module_diags = true,
		}
		t0 := time.now()
		prog, ok := program.program_load_from_tsconfig(tc_path, cfg, alloc)
		load_ms := f64(time.duration_nanoseconds(time.since(t0))) / 1e6
		if prog == nil {
			fmt.eprintln("mimir: failed to load tsconfig")
			os.exit(1)
		}

		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, alloc)

		t1 := time.now()
		chk_ok, stats := checker.check_program_parallel(prog, &bag, checker.DEFAULT_CHECK_POOL_OPTIONS, alloc)
		chk_ms := f64(time.duration_nanoseconds(time.since(t1))) / 1e6
		rss_kb := _read_peak_rss_kb(alloc)
		fmt.printf(
			"mimir: files=%d (checked=%d, workers=%d) load+bind=%.2fms check=%.2fms total=%.2fms diags=%d rss=%.1fMiB\n",
			len(prog.files),
			stats.files_checked,
			stats.workers_used,
			load_ms,
			chk_ms,
			load_ms + chk_ms,
			len(bag.items),
			f64(rss_kb) / 1024.0,
		)
		// One-shot CLI fast exit: let the OS reclaim process memory in ~0.1ms instead of
		// spending ~10ms manually walking arenas/maps right before termination (matching tsgo/esbuild/oxc).
		os.exit(0 if (ok && chk_ok) else 1)
	}

	fmt.println("=== MIMIR TYPECHECKER BENCHMARK (ARM64/Linux -o:speed) ===")

	// Workload 1: medium_app (24 modules, built-in prelude)
	med := _generate_strict_ts_app(24, alloc)
	defer _destroy_app(&med, alloc)
	_run_workload("medium_prelude", &med, program.DEFAULT_LOAD_CONFIG, 5, alloc)

	// Workload 2: large_app (100 modules, built-in prelude)
	large := _generate_strict_ts_app(100, alloc)
	defer _destroy_app(&large, alloc)
	_run_workload("large_prelude", &large, program.DEFAULT_LOAD_CONFIG, 3, alloc)

	// Workload 3: real official TypeScript lib.es5 + lib.es2015 + lib.es2022 (if present on disk!)
	lib_dir := os.get_env_alloc("MIMIR_TS_LIB_DIR", alloc)
	defer delete(lib_dir, alloc)
	if len(lib_dir) == 0 {
		if os.exists("references/typescript/src/lib/es5.d.ts") {
			lib_dir = strings.clone("references/typescript/src/lib", alloc)
		}
	}
	if len(lib_dir) > 0 && os.exists(lib_dir) {
		lib_opts := tsconfig.default_compiler_options()
		lib_opts.target = .ES2022
		lib_opts.skip_lib_check = true
		lib_names := [1]string{"es2022"}
		lib_opts.lib = lib_names[:]
		lib_opts.present += {.Lib}

		// Cold (uncached lib load)
		cold_cfg := program.Load_Config{
			options                     = lib_opts,
			use_builtin_prelude         = false,
			lib_dir                     = lib_dir,
			emit_unresolved_module_diags = true,
		}
		_run_workload("large_es2022_cold", &large, cold_cfg, 2, alloc)

		// Warm (reusable Lib_Cache — daemon/watch/LSP scenario)
		lc: libs.Lib_Cache
		if libs.cache_init(&lc, libs.Lib_Cache_Options{lib_dir = lib_dir}, alloc) == nil {
			defer libs.cache_destroy(&lc)
			warm_cfg := cold_cfg
			warm_cfg.lib_cache = &lc
			// Pre-warm lib cache once.
			{
				p_warm, ok := program.program_load_memory(med.files, med.roots, warm_cfg, alloc)
				if ok && p_warm != nil {
					program.program_destroy(p_warm)
				}
			}
			_run_workload("large_es2022_warm", &large, warm_cfg, 3, alloc)
		}
	}

	rss_kb := _read_peak_rss_kb(alloc)
	if rss_kb > 0 {
		fmt.printf("Peak RSS (VmHWM): %.2f MiB\n", f64(rss_kb) / 1024.0)
	}
}
