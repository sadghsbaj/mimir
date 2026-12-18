package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:time"
import "mimir:arena"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"

TARGET_CORPUS_BYTES :: 512 * 1024
WARMUP_ROUNDS :: 3
BENCH_ROUNDS :: 30

Corpus_Spec :: struct {
	name:   string,
	text:   string,
	desc:   source.Source_Descriptor,
	opts:   parser.Parse_Options,
	rounds: int,
}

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

make_realistic_js_corpus :: proc(allocator: mem.Allocator) -> string {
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
		// Accumulate weighted positive score with upper clamp.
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

	sb := strings.builder_make(0, TARGET_CORPUS_BYTES + 8192, allocator)
	strings.write_string(&sb, "// Synthetic modern ES2024 module benchmark corpus\n")
	strings.write_string(&sb, "import { createArena, resetArena } from \"./arena.js\";\n")
	strings.write_string(&sb, "import * as metrics from \"./metrics.js\";\n")
	strings.write_string(&sb, "import configData from \"./config.json\" with { type: \"json\" };\n\n")

	id_buf: [32]u8
	idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		id_str := fmt.bprintf(id_buf[:], "%d", idx)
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

make_minified_js_corpus :: proc(allocator: mem.Allocator) -> string {
	chunks := [?]string{
		`function e(t,n,r){var o=t.length,i=0,s=n?n:0,u=r&&r<o?r:o;for(;s<u;s++)i+=t[s]*2+(s&1?3:1);return i>>>0}`,
		`var a=function(e,t){return null==e?void 0:t.reduce(function(e,t){return null!=e?e[t]:void 0},e)};`,
		`const c=(e,t,n)=>{let r=0,o=e.length-1;while(r<=o){const i=r+o>>1,s=t(e[i],n);if(0===s)return i;s<0?r=i+1:o=i-1}return~r};`,
		`function d(e,t){if(e===t)return!0;if(!e||!t||"object"!=typeof e||"object"!=typeof t)return!1;const n=Object.keys(e),r=Object.keys(t);if(n.length!==r.length)return!1;for(let o=0;o<n.length;o++){const i=n[o];if(!Object.prototype.hasOwnProperty.call(t,i)||e[i]!==t[i])return!1}return!0}`,
		`const f=(e,t,n)=>e.map((r,o)=>({id:o,val:r,ok:r>=t&&r<=n})).filter(e=>e.ok).reduce((e,t)=>e+t.val,0);`,
		`function g(e,t,n,r){let o=e,i=t,s=0;while(o<n&&i<r){s+=(o^i)+(o&255);o+=1;i+=2}return s|0}`,
		`const h=(e,t=16)=>{const n=new Array(t);for(let r=0;r<t;r++)n[r]=(e[r%e.length]^r*2654435761)>>>0;return n};`,
		`function k(e,t){const n=[];for(let r=0;r<e.length;r++){const o=e[r],i=t(o,r);i!=null&&n.push(i)}return n.length?n:null}`,
	}
	sb := strings.builder_make(0, TARGET_CORPUS_BYTES + 4096, allocator)
	idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		// Wrap chunks in blocks so repeated `const` bindings remain valid in strict/script mode.
		strings.write_byte(&sb, '{')
		strings.write_string(&sb, chunks[idx % len(chunks)])
		strings.write_byte(&sb, '}')
		idx += 1
	}
	return strings.to_string(sb)
}

make_expr_arrow_corpus :: proc(allocator: mem.Allocator) -> string {
	chunk := `{
	const fn1 = (a, b = 1, { c, d: [e, f = a + b] = [2, 3], ...rest } = {}, ...tail) => ({
		sum: ((a + b) * (c ?? 1)) + e - f,
		rest,
		tail,
	});
	const fn2 = async (req, { headers: { authorization: auth = "" } = {}, retries = 3 } = {}) =>
		await (req?.send?.(auth)?.then?.((res) => res?.data?.items?.[0]?.value ?? null));
	const fn3 = x => y => z => (x ? (y ?? z) : (z ?? y));
	const fn4 = (a, b, c) => [a, b, ...[c, (a + b, b + c, a * c)]];
	let p = 0, q = 0, r = 0, s = [];
	({ a: p, b: [q, , r = 42, ...s] = [1, 2, 3] } = sourceObj?.nested?.payload ?? { a: 1, b: [2, 3, 4] });
	[p, q, [r, ...s]] = [q, p, [r + 1, ...s, fn1(p, q)?.sum ?? 0]];
	const deep = obj?.a?.b?.[idx]?.(p, q, { x: p + 1, y: q * 2, ...extra })?.c?.[0] ?? (p > q ? fn3(p)(q)(r) : fn4(p, q, r));
	const chained = items
		.map((item, i) => ({ idx: i, score: (item?.weight ?? 1) * (item?.count ?? 0), raw: item }))
		.filter(({ score }) => score > 0 && score < 10000)
		.reduce((acc, { idx: k, score }, n) => ({ ...acc, [k]: (acc[k] ?? 0) + score + n }), {});
	void (fn2, deep, chained);
}
`
	sb := strings.builder_make(0, TARGET_CORPUS_BYTES + 4096, allocator)
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		strings.write_string(&sb, chunk)
	}
	return strings.to_string(sb)
}

make_realistic_ts_corpus :: proc(allocator: mem.Allocator) -> string {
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
			// Fast path: return cached entry with trace envelope.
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
	/* Sum numeric metric entries while clamping negatives to zero. */
	let acc = 0;
	for (let i = 0; i < records.length; i += 1) {
		const raw = records[i]![key] as number;
		acc += raw > 0 ? raw : 0;
	}
	return acc;
};

`

	sb := strings.builder_make(0, TARGET_CORPUS_BYTES + 8192, allocator)
	strings.write_string(&sb, "// Synthetic modern TypeScript module benchmark corpus\n")
	strings.write_string(&sb, "import type { LoggerLike, MetricPoint } from \"./types.ts\";\n")
	strings.write_string(&sb, "import { sealed, trace } from \"./decorators.ts\";\n\n")

	id_buf: [32]u8
	idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		id_str := fmt.bprintf(id_buf[:], "%d", idx)
		write_template_with_id(&sb, chunk_service, id_str)
		idx += 1
	}

	strings.write_string(&sb, "export type CorpusSummary = { readonly points: readonly MetricPoint[] };\n")
	return strings.to_string(sb)
}

make_linear_angle_chain :: proc(chain_len: int, allocator: mem.Allocator) -> string {
	// Single statement: `a0 < a1 < a2 < ... < aN;` (chain_len `<` tokens in .ts mode).
	sb := strings.builder_make(0, chain_len * 8 + 32, allocator)
	names := [?]string{"a", "b", "c", "d", "e", "f", "g", "h"}
	strings.write_string(&sb, "const r = a")
	for i in 0 ..< chain_len {
		strings.write_string(&sb, " < ")
		strings.write_string(&sb, names[(i + 1) % len(names)])
	}
	strings.write_string(&sb, ";\n")
	return strings.to_string(sb)
}

make_linear_angle_nested_100k :: proc(chain_len: int, target_bytes: int, allocator: mem.Allocator) -> string {
	// Repeats `chain_len`-deep `<` relational chains (triggering depth >= 128 delimiter scanner per statement).
	stmt_sb := strings.builder_make(0, chain_len * 5 + 32, allocator)
	defer strings.builder_destroy(&stmt_sb)
	names := [?]string{"a", "b", "c", "d", "e", "f", "g", "h"}
	strings.write_string(&stmt_sb, "void (a")
	for i in 0 ..< chain_len {
		strings.write_string(&stmt_sb, " < ")
		strings.write_string(&stmt_sb, names[(i + 1) % len(names)])
	}
	strings.write_string(&stmt_sb, ");\n")
	stmt := strings.to_string(stmt_sb)

	sb := strings.builder_make(0, target_bytes + len(stmt) + 64, allocator)
	for strings.builder_len(sb) < target_bytes {
		strings.write_string(&sb, stmt)
	}
	return strings.to_string(sb)
}

parse_pass :: proc(
	ar: ^arena.Arena,
	sf: ^source.Source_File,
	opts: parser.Parse_Options,
) -> (
	res: parser.Parse_Result,
	diag_count: int,
	arena_used: uint,
	ok: bool,
) {
	bag: diag.Diag_Bag
	if diag.bag_init(&bag, {}, arena.allocator(ar)) != .None {
		return {}, 0, 0, false
	}

	res = parser.parse(ar, sf, &bag, opts)
	return res, len(bag.items), arena.total_used(ar), true
}

Bench_State :: struct {
	ar:          ^arena.Arena,
	sf:          ^source.Source_File,
	opts:        parser.Parse_Options,
	total_nodes: u64,
	checksum:    u64,
}

run_parser_bench :: proc(spec: Corpus_Spec) {
	filename := "bench.ts" if spec.desc.language != .JavaScript else "bench.js"
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, filename, spec.text, spec.desc)
	assert(sf_err == nil)
	defer source.destroy(&sf)

	ar: arena.Arena
	assert(arena.init(&ar) == nil)
	defer arena.destroy(&ar)

	// Warmup + strict correctness verification: every corpus MUST parse with 0 errors and 0 fatal errors.
	warm_nodes: u32
	warm_arena_bytes: uint
	for w in 0 ..< WARMUP_ROUNDS {
		bag: diag.Diag_Bag
		assert(diag.bag_init(&bag, {}, arena.allocator(&ar)) == .None)
		res := parser.parse(&ar, &sf, &bag, spec.opts)
		if res.has_errors || res.has_fatal_error || len(bag.items) != 0 || res.program == nil {
			fmt.eprintf(
				"ERROR: corpus %s failed verification (has_errors=%v, has_fatal=%v, diags=%d)!\n",
				spec.name,
				res.has_errors,
				res.has_fatal_error,
				len(bag.items),
			)
			for i in 0 ..< min(len(bag.items), 5) {
				d := bag.items[i]
				fmt.eprintf(
					"  diag[%d]: code=%v span=%d..%d tag=%q expected=%q found=%q ctx=%q\n",
					i,
					d.code,
					d.span.start,
					d.span.end,
					d.tag,
					d.expected,
					d.found,
					spec.text[max(int(d.span.start) - 30, 0):min(int(d.span.end) + 30, len(spec.text))],
				)
			}
			os.exit(1)
		}
		if spec.opts.retain_tokens && len(res.tokens) == 0 {
			fmt.eprintf("ERROR: corpus %s expected retained tokens but got 0!\n", spec.name)
			os.exit(1)
		}
		if spec.opts.attach_comments && len(res.program.comments) == 0 {
			fmt.eprintf("ERROR: corpus %s expected attached comments but got 0!\n", spec.name)
			os.exit(1)
		}
		if !spec.opts.skip_module_record && !res.has_module_record {
			fmt.eprintf("ERROR: corpus %s expected module_record but has_module_record=false!\n", spec.name)
			os.exit(1)
		}
		if w == 0 {
			warm_nodes = res.program.node_count
			warm_arena_bytes = arena.total_used(&ar)
		}
		arena.reset(&ar)
	}
	assert(warm_nodes > 1)

	st := Bench_State{
		ar   = &ar,
		sf   = &sf,
		opts = spec.opts,
	}

	opts := time.Benchmark_Options{
		rounds    = spec.rounds,
		bytes     = len(spec.text),
		user_data = &st,
		bench     = proc(o: ^time.Benchmark_Options, _: mem.Allocator) -> time.Benchmark_Error {
			s := (^Bench_State)(o.user_data)
			total_nodes: u64
			checksum: u64

			for _ in 0 ..< o.rounds {
				res, diag_count, _, ok := parse_pass(s.ar, s.sf, s.opts)
				if !ok || res.has_errors || res.has_fatal_error || diag_count != 0 || res.program == nil {
					return .Allocation_Error
				}
				total_nodes += u64(res.program.node_count)
				checksum ~= u64(res.program.node_count) ~ u64(len(res.program.body)) ~ u64(len(res.tokens))
				arena.reset(s.ar)
			}

			s.total_nodes = total_nodes
			s.checksum = checksum
			o.processed = o.rounds * o.bytes
			return nil
		},
	}

	assert(time.benchmark(&opts) == nil)
	assert(st.total_nodes == u64(opts.rounds) * u64(warm_nodes))
	if st.checksum == max(u64) {
		fmt.println(st.checksum)
	}

	secs := time.duration_seconds(opts.duration)
	ms_per_round := (secs * 1000.0) / f64(opts.rounds)
	total_bytes := f64(opts.processed)
	mb_per_sec := (total_bytes / 1e6) / secs
	mib_per_sec := (total_bytes / (1024.0 * 1024.0)) / secs
	m_nodes_per_sec := (f64(st.total_nodes) / 1e6) / secs
	arena_ratio := f64(warm_arena_bytes) / f64(len(spec.text))

	fmt.printf(
		"%-35s | %7d B | %7d nodes | %6.2f MB/s | %6.2f MiB/s | %5.2f M nodes/s | %6.3f ms/op | %5.2fx arena (%v / %d rounds)\n",
		spec.name,
		len(spec.text),
		warm_nodes,
		mb_per_sec,
		mib_per_sec,
		m_nodes_per_sec,
		ms_per_round,
		arena_ratio,
		opts.duration,
		opts.rounds,
	)
}

main :: proc() {
	fmt.println("=== mimir Phase 5 (JS/TS parser) ARM64 Benchmarks ===")

	realistic_js := make_realistic_js_corpus(context.allocator)
	defer delete(realistic_js)
	minified_js := make_minified_js_corpus(context.allocator)
	defer delete(minified_js)
	expr_arrow_js := make_expr_arrow_corpus(context.allocator)
	defer delete(expr_arrow_js)
	realistic_ts := make_realistic_ts_corpus(context.allocator)
	defer delete(realistic_ts)
	linear_angle_200d_100k := make_linear_angle_nested_100k(200, 100 * 1024, context.allocator)
	defer delete(linear_angle_200d_100k)
	linear_angle_1k := make_linear_angle_chain(1000, context.allocator)
	defer delete(linear_angle_1k)
	linear_angle_10k := make_linear_angle_chain(10000, context.allocator)
	defer delete(linear_angle_10k)

	specs := [?]Corpus_Spec{
		// Core workloads (default Parse_Options)
		{
			name   = "realistic_js_500k",
			text   = realistic_js,
			desc   = source.descriptor_js(.Module),
			opts   = {},
			rounds = BENCH_ROUNDS,
		},
		{
			name   = "minified_js_500k",
			text   = minified_js,
			desc   = source.descriptor_js(.Script),
			opts   = {},
			rounds = BENCH_ROUNDS,
		},
		{
			name   = "expr_arrow_500k",
			text   = expr_arrow_js,
			desc   = source.descriptor_js(.Script),
			opts   = {},
			rounds = BENCH_ROUNDS,
		},
		// Phase 5 TypeScript + Comment Attachment + Anti-Quadratic Angle-Bracket workloads
		{
			name   = "realistic_ts_500k",
			text   = realistic_ts,
			desc   = source.descriptor_ts(.Module),
			opts   = {},
			rounds = BENCH_ROUNDS,
		},
		{
			name   = "realistic_ts_500k_attach_comments",
			text   = realistic_ts,
			desc   = source.descriptor_ts(.Module),
			opts   = {attach_comments = true},
			rounds = BENCH_ROUNDS,
		},
		{
			name   = "linear_angle_200d_100k",
			text   = linear_angle_200d_100k,
			desc   = source.descriptor_ts(.Script),
			opts   = {},
			rounds = BENCH_ROUNDS,
		},
		{
			name   = "linear_angle_1k",
			text   = linear_angle_1k,
			desc   = source.descriptor_ts(.Script),
			opts   = {max_recursion_depth = 16384},
			rounds = BENCH_ROUNDS,
		},
		{
			name   = "linear_angle_10k",
			text   = linear_angle_10k,
			desc   = source.descriptor_ts(.Script),
			opts   = {max_recursion_depth = 16384},
			rounds = BENCH_ROUNDS,
		},
		// Options overhead matrix on realistic_js_500k
		{
			name   = "realistic_js_500k_omit_parens",
			text   = realistic_js,
			desc   = source.descriptor_js(.Module),
			opts   = {omit_parens = true},
			rounds = BENCH_ROUNDS,
		},
		{
			name   = "realistic_js_500k_retain_tokens",
			text   = realistic_js,
			desc   = source.descriptor_js(.Module),
			opts   = {retain_tokens = true},
			rounds = BENCH_ROUNDS,
		},
		{
			name   = "realistic_js_500k_skip_modrec",
			text   = realistic_js,
			desc   = source.descriptor_js(.Module),
			opts   = {skip_module_record = true},
			rounds = BENCH_ROUNDS,
		},
	}

	for spec in specs {
		run_parser_bench(spec)
	}
}
