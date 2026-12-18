package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:time"
import "mimir:arena"
import "mimir:batch"
import "mimir:diag"
import "mimir:parser"
import "mimir:semantic"
import "mimir:source"
import sp "mimir:span"

WARMUP_ROUNDS :: 2

write_template_with_id :: proc(sb: ^strings.Builder, tmpl: string, id_str: string) {
	rem := tmpl
	for {
		pos := strings.index(rem, "__ID__")
		if pos < 0 {
			strings.write_string(sb, rem)
			return
		}
		strings.write_string(sb, rem[:pos])
		strings.write_string(sb, id_str)
		rem = rem[pos + 6:]
	}
}

make_realistic_js_corpus :: proc(target_bytes: int, seed: int, allocator: mem.Allocator) -> string {
	chunk_class := `/**
 * Pipeline executor #__ID__ for incremental module processing.
 * Handles caching, retry backoff, regex routing, and structured metrics.
 */
export class PipelineExecutor___ID__ {
	#cache = new Map();
	#activeCount = 0;
	static defaultTimeout = 5000;
	static #registry = new Set();

	static {
		this.#registry.add("executor___ID__");
	}

	constructor(config, logger = null) {
		const { id = "default", timeoutMs = PipelineExecutor___ID__.defaultTimeout, tags = [] } = config ?? {};
		this.id = id;
		this.timeoutMs = timeoutMs;
		this.tags = [...tags, "v2"];
		this.logger = logger;
	}

	get active() {
		return this.#activeCount;
	}

	set active(value) {
		this.#activeCount = value >= 0 ? value : 0;
	}

	async execute(key, input, transform = (v) => v) {
		const cached = this.#cache.get(key);
		if (cached !== undefined && !/^bypass:[a-z0-9_-]+$/i.test(key)) {
			metrics?.record?.("cache.hit", 1, this.tags);
			return cached;
		}
		this.#activeCount += 1;
		try {
			const startedAt = Date.now();
			const result = await transform(input);
			const elapsed = Date.now() - startedAt;
			if (elapsed > this.timeoutMs) {
				this.logger?.warn?.(` + "`" + `Slow pipeline ${this.id} for ${key}: ${elapsed}ms` + "`" + `);
			}
			this.#cache.set(key, result);
			return result;
		} catch (err) {
			const msg = err instanceof Error ? err.message : String(err);
			throw new Error(` + "`" + `Pipeline ${this.id} failed for ${key}: ${msg}` + "`" + `);
		} finally {
			this.#activeCount -= 1;
		}
	}

	*entries(filterPattern = /^[a-z_]+$/u) {
		for (const [k, v] of this.#cache.entries()) {
			if (filterPattern.test(k)) {
				yield { key: k, value: v, owner: this.id };
			}
		}
	}
}

export const computeScore___ID__ = (items, weight = 1.5) => {
	let total = 0;
	for (let i = 0; i < items.length; i += 1) {
		const current = items[i] ?? 0;
		total += current > 0 ? current * weight : 0;
	}
	return total >= 1000 ? 1000 : total;
};

`

	chunk_graph := `/* Batch graph scheduler #__ID__ with switch dispatch and async iteration. */
export async function processGraphBatch___ID__(nodes, edges, options = {}) {
	const { maxSteps = 256, strict = true, onStep } = options;
	const indegree = /*#__PURE__*/ new Map();
	const adjacency = /*#__PURE__*/ new Map();

	for (const node of nodes) {
		indegree.set(node, 0);
		adjacency.set(node, []);
	}

	for (const { from, to, weight = 1 } of edges) {
		const list = adjacency.get(from);
		if (list !== undefined) {
			list.push({ to, weight });
		}
		indegree.set(to, (indegree.get(to) ?? 0) + 1);
	}

	const queue = [];
	for (const [node, deg] of indegree.entries()) {
		if (deg === 0) {
			queue.push(node);
		}
	}

	const ordered = [];
	let head = 0;
	while (head < queue.length && ordered.length < maxSteps) {
		const next = queue[head++];
		ordered.push(next);
		const kind = typeof next === "string" ? (next.startsWith("@") ? "scoped" : "plain") : "other";
		switch (kind) {
			case "scoped":
				onStep?.("scoped", next);
				break;
			case "plain":
				onStep?.("plain", next);
				break;
			default:
				if (strict) {
					throw new TypeError(` + "`" + `Unexpected node kind: ${String(next)}` + "`" + `);
				}
		}
		const targets = adjacency.get(next) ?? [];
		for (const { to } of targets) {
			const rem = (indegree.get(to) ?? 1) - 1;
			indegree.set(to, rem);
			if (rem === 0) {
				queue.push(to);
			}
		}
	}

	if (configData?.audit && ordered.length !== nodes.length) {
		const ar = createArena();
		resetArena(ar);
		throw new RangeError(` + "`" + `Cycle detected: ${ordered.length}/${nodes.length}` + "`" + `);
	}
	return { ordered, remaining: nodes.length - ordered.length };
}

`

	sb := strings.builder_make(0, target_bytes + 4096, allocator)
	strings.write_string(&sb, "// Realistic modern ES2024 module benchmark corpus\n")
	strings.write_string(&sb, "import { createArena, resetArena } from \"./arena.js\";\n")
	strings.write_string(&sb, "import * as metrics from \"./metrics.js\";\n")
	strings.write_string(&sb, "import configData from \"./config.json\" with { type: \"json\" };\n\n")

	id_buf: [32]u8
	idx := 0
	for strings.builder_len(sb) < target_bytes {
		id_str := fmt.bprintf(id_buf[:], "%d_%d", seed, idx)
		if idx % 2 == 0 {
			write_template_with_id(&sb, chunk_class, id_str)
		} else {
			write_template_with_id(&sb, chunk_graph, id_str)
		}
		idx += 1
	}

	strings.write_string(&sb, "export default { configData };\n")
	return strings.to_string(sb)
}

make_realistic_ts_corpus :: proc(target_bytes: int, seed: int, allocator: mem.Allocator) -> string {
	chunk_service := `/**
 * Typed pipeline service #__ID__ with generics, decorators, and type-level transforms.
 * @template TPayload Incoming payload record shape.
 */
export interface PipelineConfig___ID__<TPayload extends Record<string, unknown> = Record<string, unknown>> {
	readonly id: string;
	readonly timeoutMs?: number;
	readonly retries: 0 | 1 | 2 | 3;
	readonly tags: readonly [string, number, ...boolean[]];
	readonly transform: (input: TPayload) => Promise<TPayload>;
	[metaKey: string]: unknown;
}

export type UnwrapPromise___ID__<T> = T extends Promise<infer U> ? U : T;
export type DeepReadonly___ID__<T> = { readonly [K in keyof T]: T[K] extends object ? DeepReadonly___ID__<T[K]> : T[K] };
export type EventName___ID__<K extends string> = ` + "`" + `pipeline:${K}` + "`" + `;
export type ResultEnvelope___ID__<T> = ({ ok: true; value: T } | { ok: false; error: string }) & { readonly traceId: string };

export enum PipelineState___ID__ {
	Idle = 0,
	Running = 1,
	Draining = 2,
	Stopped = 3,
}

export namespace PipelineHelpers___ID__ {
	export type KeyTuple = [group: string, key: string];
	export const DEFAULT_LIMIT: number = 128;

	export function formatKey(tuple: KeyTuple): string {
		return ` + "`" + `${tuple[0]}:${tuple[1]}` + "`" + `;
	}
}

@sealed
export class TypedExecutor___ID__<TPayload extends Record<string, unknown>> {
	#cache: Map<string, TPayload> = new Map<string, TPayload>();
	private state: PipelineState___ID__ = PipelineState___ID__.Idle;
	public readonly label: EventName___ID__<"exec">;

	public constructor(
		private readonly config: PipelineConfig___ID__<TPayload>,
		protected logger: LoggerLike | null = null,
	) {
		this.label = "pipeline:exec" as EventName___ID__<"exec">;
	}

	@trace("execute")
	public async execute<TKey extends string>(
		key: TKey,
		payload: TPayload,
	): Promise<ResultEnvelope___ID__<UnwrapPromise___ID__<Promise<TPayload>>>> {
		const existing = this.#cache.get(key);
		if (existing !== undefined && !/^skip:[a-z0-9_-]+$/i.test(key)) {
			return { ok: true, value: existing, traceId: this.config.id };
		}
		this.state = PipelineState___ID__.Running;
		try {
			const result = await this.config.transform(payload);
			this.#cache.set(key, result);
			const snapshot = {
				id: this.config.id,
				state: this.state,
				tags: this.config.tags,
			} satisfies { id: string; state: PipelineState___ID__; tags: readonly [string, number, ...boolean[]] };
			this.logger?.info?.(PipelineHelpers___ID__.formatKey([snapshot.id, key]));
			return { ok: true, value: this.#cache.get(key)!, traceId: snapshot.id };
		} catch (err: unknown) {
			const msg = err instanceof Error ? err.message : String(err);
			return { ok: false, error: msg, traceId: this.config.id };
		} finally {
			this.state = PipelineState___ID__.Idle;
		}
	}
}

export const mergeMetrics___ID__ = <T extends Record<string, number>, K extends keyof T>(
	records: readonly DeepReadonly___ID__<T>[],
	key: K,
): number => {
	let acc = 0;
	for (let i = 0; i < records.length; i += 1) {
		const raw = records[i]![key] as number;
		acc += raw > 0 ? raw : 0;
	}
	return acc;
};

`

	sb := strings.builder_make(0, target_bytes + 4096, allocator)
	strings.write_string(&sb, "// Realistic modern TypeScript module benchmark corpus\n")
	strings.write_string(&sb, "import type { LoggerLike, MetricPoint } from \"./types.ts\";\n")
	strings.write_string(&sb, "import { sealed, trace } from \"./decorators.ts\";\n\n")

	id_buf: [32]u8
	idx := 0
	for strings.builder_len(sb) < target_bytes {
		id_str := fmt.bprintf(id_buf[:], "%d_%d", seed, idx)
		write_template_with_id(&sb, chunk_service, id_str)
		idx += 1
	}

	strings.write_string(&sb, "export type CorpusSummary = { readonly points: readonly MetricPoint[] };\n")
	return strings.to_string(sb)
}

run_large_file_suite :: proc(name: string, text: string, desc: source.Source_Descriptor, rounds: int) {
	filename := "large.ts" if desc.language != .JavaScript else "large.js"
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, filename, text, desc)
	assert(sf_err == nil)
	defer source.destroy(&sf)

	ar: arena.Arena
	assert(arena.init(&ar, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 128 * mem.Megabyte,
		commit_size  = 8 * mem.Megabyte,
	}) == nil)
	defer arena.destroy(&ar)

	// 1. Parse-only benchmark
	parse_nodes: u32
	parse_arena_bytes: uint
	for w in 0 ..< WARMUP_ROUNDS {
		bag: diag.Diag_Bag
		assert(diag.bag_init(&bag, {}, arena.allocator(&ar)) == .None)
		pres := parser.parse(&ar, &sf, &bag, {})
		if pres.has_errors || pres.has_fatal_error || len(bag.items) != 0 || pres.program == nil {
			fmt.eprintf("ERROR: %s failed parse verification (diags=%d)\n", name, len(bag.items))
			os.exit(1)
		}
		if w == 0 {
			parse_nodes = pres.program.node_count
			parse_arena_bytes = arena.total_used(&ar)
		}
		arena.reset(&ar)
	}

	t0 := time.tick_now()
	checksum: u64
	for _ in 0 ..< rounds {
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
		pres := parser.parse(&ar, &sf, &bag, {})
		checksum ~= u64(pres.program.node_count)
		arena.reset(&ar)
	}
	parse_dur := time.tick_since(t0)
	parse_secs := time.duration_seconds(parse_dur)
	parse_mb_s := (f64(len(text)) * f64(rounds) / 1e6) / parse_secs
	parse_ms := (parse_secs * 1000.0) / f64(rounds)

	// 2. Semantic-only benchmark (pre-parsed AST in dedicated parse arena)
	parse_ar: arena.Arena
	assert(arena.init(&parse_ar, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 64 * mem.Megabyte,
		commit_size  = 8 * mem.Megabyte,
	}) == nil)
	defer arena.destroy(&parse_ar)

	pbag: diag.Diag_Bag
	assert(diag.bag_init(&pbag, {}, arena.allocator(&parse_ar)) == .None)
	base_pres := parser.parse(&parse_ar, &sf, &pbag, {})
	assert(!base_pres.has_errors && base_pres.program != nil)
	prog := base_pres.program

	sem_scopes: u32
	sem_syms: u32
	sem_arena_bytes: uint
	for w in 0 ..< WARMUP_ROUNDS {
		bag: diag.Diag_Bag
		assert(diag.bag_init(&bag, {}, arena.allocator(&ar)) == .None)
		sres := semantic.analyze(&ar, prog, &bag, {})
		if sres.has_errors || len(bag.items) != 0 {
			fmt.eprintf("ERROR: %s failed semantic verification (diags=%d)\n", name, len(bag.items))
			os.exit(1)
		}
		if w == 0 {
			sem_scopes = semantic.scoping_scope_count(&sres.semantic.scoping)
			sem_syms = semantic.scoping_symbol_count(&sres.semantic.scoping)
			sem_arena_bytes = arena.total_used(&ar)
		}
		arena.reset(&ar)
	}

	t1 := time.tick_now()
	for _ in 0 ..< rounds {
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
		sres := semantic.analyze(&ar, prog, &bag, {})
		checksum ~= u64(semantic.scoping_symbol_count(&sres.semantic.scoping))
		arena.reset(&ar)
	}
	sem_dur := time.tick_since(t1)
	sem_secs := time.duration_seconds(sem_dur)
	sem_mb_s := (f64(len(text)) * f64(rounds) / 1e6) / sem_secs
	sem_ms := (sem_secs * 1000.0) / f64(rounds)

	// 3. Combined Parse + Semantic (single shared File_Arena)
	e2e_arena_bytes: uint
	for w in 0 ..< WARMUP_ROUNDS {
		bag: diag.Diag_Bag
		assert(diag.bag_init(&bag, {}, arena.allocator(&ar)) == .None)
		pres := parser.parse(&ar, &sf, &bag, {})
		sres := semantic.analyze(&ar, pres.program, &bag, {})
		assert(!pres.has_errors && !sres.has_errors)
		if w == 0 {
			e2e_arena_bytes = arena.total_used(&ar)
		}
		arena.reset(&ar)
	}

	t2 := time.tick_now()
	for _ in 0 ..< rounds {
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
		pres := parser.parse(&ar, &sf, &bag, {})
		sres := semantic.analyze(&ar, pres.program, &bag, {})
		checksum ~= u64(pres.program.node_count) ~ u64(semantic.scoping_symbol_count(&sres.semantic.scoping))
		arena.reset(&ar)
	}
	e2e_dur := time.tick_since(t2)
	e2e_secs := time.duration_seconds(e2e_dur)
	e2e_mb_s := (f64(len(text)) * f64(rounds) / 1e6) / e2e_secs
	e2e_ms := (e2e_secs * 1000.0) / f64(rounds)

	if checksum == max(u64) {
		fmt.println(checksum)
	}

	mb := f64(len(text)) / 1e6
	fmt.printf(
		"%-28s | %5.2f MB | %7d nodes %5d sc %6d sy | parse: %6.2f MB/s (%6.2f ms, %4.2fx ar) | sem: %6.2f MB/s (%6.2f ms, %4.2fx ar) | e2e: %6.2f MB/s (%6.2f ms, %4.2fx ar)\n",
		name,
		mb,
		parse_nodes,
		sem_scopes,
		sem_syms,
		parse_mb_s,
		parse_ms,
		f64(parse_arena_bytes) / f64(len(text)),
		sem_mb_s,
		sem_ms,
		f64(sem_arena_bytes) / f64(len(text)),
		e2e_mb_s,
		e2e_ms,
		f64(e2e_arena_bytes) / f64(len(text)),
	)
}

Batch_Bench_Metrics :: struct {
	mb_per_sec:    f64,
	files_per_sec: f64,
	ms_per_run:    f64,
	total_bytes:   u64,
	total_nodes:   u64,
	total_symbols: u64,
}

run_batch_bench :: proc(
	inputs: []batch.File_Input,
	num_workers: int,
	run_semantic: bool,
	rounds: int,
) -> Batch_Bench_Metrics {
	opts := batch.Batch_Options{
		num_workers  = num_workers,
		run_semantic = run_semantic,
	}

	// Warmup + strict 0-error check.
	for _ in 0 ..< WARMUP_ROUNDS {
		res := batch.run(inputs, opts)
		if res.has_errors || res.stats.error_files != 0 || res.stats.fatal_files != 0 || res.stats.files_processed != u64(len(inputs)) {
			fmt.eprintf(
				"ERROR: batch verification failed (workers=%d sem=%v processed=%d errors=%d fatal=%d)\n",
				num_workers,
				run_semantic,
				res.stats.files_processed,
				res.stats.error_files,
				res.stats.fatal_files,
			)
			batch.result_destroy(&res)
			os.exit(1)
		}
		batch.result_destroy(&res)
	}

	t0 := time.tick_now()
	last_stats: batch.Batch_Stats
	checksum: u64
	for _ in 0 ..< rounds {
		res := batch.run(inputs, opts)
		assert(!res.has_errors && res.stats.files_processed == u64(len(inputs)))
		last_stats = res.stats
		checksum ~= res.stats.total_nodes ~ res.stats.total_symbols
		batch.result_destroy(&res)
	}
	dur := time.tick_since(t0)
	if checksum == max(u64) {
		fmt.println(checksum)
	}

	secs := time.duration_seconds(dur)
	total_bytes_all := f64(last_stats.bytes_processed) * f64(rounds)
	total_files_all := f64(last_stats.files_processed) * f64(rounds)
	return Batch_Bench_Metrics{
		mb_per_sec    = (total_bytes_all / 1e6) / secs,
		files_per_sec = total_files_all / secs,
		ms_per_run    = (secs * 1000.0) / f64(rounds),
		total_bytes   = last_stats.bytes_processed,
		total_nodes   = last_stats.total_nodes,
		total_symbols = last_stats.total_symbols,
	}
}

build_batch_inputs :: proc(
	num_files: int,
	target_file_bytes: int,
	allocator: mem.Allocator,
) -> (
	inputs: []batch.File_Input,
	templates: []string,
) {
	NUM_TEMPLATES :: 32
	templates = make([]string, NUM_TEMPLATES, allocator)
	for i in 0 ..< NUM_TEMPLATES {
		if i % 2 == 0 {
			templates[i] = make_realistic_js_corpus(target_file_bytes, i, allocator)
		} else {
			templates[i] = make_realistic_ts_corpus(target_file_bytes, i, allocator)
		}
	}

	inputs = make([]batch.File_Input, num_files, allocator)
	for i in 0 ..< num_files {
		t_idx := i % NUM_TEMPLATES
		is_ts := (t_idx % 2) == 1
		inputs[i] = batch.File_Input{
			path      = "module.ts" if is_ts else "module.js",
			text      = templates[t_idx],
			desc      = source.descriptor_ts(.Module) if is_ts else source.descriptor_js(.Module),
			source_id = sp.Source_Id(i),
		}
	}
	return inputs, templates
}

destroy_batch_inputs :: proc(inputs: []batch.File_Input, templates: []string, allocator: mem.Allocator) {
	for s in templates {
		delete(s, allocator)
	}
	delete(templates, allocator)
	delete(inputs, allocator)
}

main :: proc() {
	cores := os.get_processor_core_count()
	fmt.printf("=== mimir Phase 7 Real-World Scale E2E Benchmarks (ARM64, %d CPU cores, -o:speed) ===\n\n", cores)

	// 1 & 2. Single-file multi-megabyte workloads (checker.ts-scale 2.1 MB TS & three.js/react-dom-scale 1.1 MB JS)
	fmt.println("--- 1. Large Single-File Workloads (Single-Threaded) ---")
	large_ts := make_realistic_ts_corpus(2_100_000, 1, context.allocator)
	defer delete(large_ts)
	run_large_file_suite("large_ts_2mb (checker-scale)", large_ts, source.descriptor_ts(.Module), 10)

	large_js := make_realistic_js_corpus(1_100_000, 2, context.allocator)
	defer delete(large_js)
	run_large_file_suite("large_js_1mb (bundle-scale)", large_js, source.descriptor_js(.Module), 15)

	// 3. Multi-file 1,000 x ~16 KB (~16 MB total): 1 thread vs 4 threads scaling
	fmt.println("\n--- 2. Multi-Core Batch Scaling: 1,000 Realistic 16 KB JS/TS Files (~16 MB) ---")
	inputs_1k, tmpl_1k := build_batch_inputs(1_000, 16 * 1024, context.allocator)
	defer destroy_batch_inputs(inputs_1k, tmpl_1k, context.allocator)

	m1k_parse_1t := run_batch_bench(inputs_1k, 1, false, 5)
	m1k_parse_4t := run_batch_bench(inputs_1k, 4, false, 5)
	fmt.printf(
		"%-28s | %5.2f MB | 1t: %6.2f MB/s (%7.0f files/s, %6.2f ms) | 4t: %6.2f MB/s (%7.0f files/s, %6.2f ms) | speedup: %4.2fx\n",
		"batch_1000_files (parse)",
		f64(m1k_parse_4t.total_bytes) / 1e6,
		m1k_parse_1t.mb_per_sec,
		m1k_parse_1t.files_per_sec,
		m1k_parse_1t.ms_per_run,
		m1k_parse_4t.mb_per_sec,
		m1k_parse_4t.files_per_sec,
		m1k_parse_4t.ms_per_run,
		m1k_parse_4t.mb_per_sec / m1k_parse_1t.mb_per_sec,
	)

	m1k_e2e_1t := run_batch_bench(inputs_1k, 1, true, 5)
	m1k_e2e_4t := run_batch_bench(inputs_1k, 4, true, 5)
	fmt.printf(
		"%-28s | %5.2f MB | 1t: %6.2f MB/s (%7.0f files/s, %6.2f ms) | 4t: %6.2f MB/s (%7.0f files/s, %6.2f ms) | speedup: %4.2fx\n",
		"batch_1000_files (parse+sem)",
		f64(m1k_e2e_4t.total_bytes) / 1e6,
		m1k_e2e_1t.mb_per_sec,
		m1k_e2e_1t.files_per_sec,
		m1k_e2e_1t.ms_per_run,
		m1k_e2e_4t.mb_per_sec,
		m1k_e2e_4t.files_per_sec,
		m1k_e2e_4t.ms_per_run,
		m1k_e2e_4t.mb_per_sec / m1k_e2e_1t.mb_per_sec,
	)

	// 4. 10,000 realistic ~4 KB JS/TS files (~40 MB total) on 4 cores
	fmt.println("\n--- 3. Monorepo-Scale Stress: 10,000 Realistic 4 KB JS/TS Files (~40 MB, 4 Cores) ---")
	inputs_10k, tmpl_10k := build_batch_inputs(10_000, 4 * 1024, context.allocator)
	defer destroy_batch_inputs(inputs_10k, tmpl_10k, context.allocator)

	m10k_parse_4t := run_batch_bench(inputs_10k, 4, false, 3)
	fmt.printf(
		"%-28s | %5.2f MB | 10000 files | %7.2f ms | %6.2f MB/s | %8.0f files/s | %d nodes\n",
		"batch_10k_files_4t (parse)",
		f64(m10k_parse_4t.total_bytes) / 1e6,
		m10k_parse_4t.ms_per_run,
		m10k_parse_4t.mb_per_sec,
		m10k_parse_4t.files_per_sec,
		m10k_parse_4t.total_nodes,
	)

	m10k_e2e_4t := run_batch_bench(inputs_10k, 4, true, 3)
	fmt.printf(
		"%-28s | %5.2f MB | 10000 files | %7.2f ms | %6.2f MB/s | %8.0f files/s | %d nodes, %d syms\n",
		"batch_10k_files_4t (e2e)",
		f64(m10k_e2e_4t.total_bytes) / 1e6,
		m10k_e2e_4t.ms_per_run,
		m10k_e2e_4t.mb_per_sec,
		m10k_e2e_4t.files_per_sec,
		m10k_e2e_4t.total_nodes,
		m10k_e2e_4t.total_symbols,
	)
}
