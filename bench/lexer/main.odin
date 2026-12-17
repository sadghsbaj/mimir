package main

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:time"
import "mimir:arena"
import "mimir:diag"
import "mimir:lexer"
import "mimir:source"
import "mimir:span"

TARGET_CORPUS_BYTES :: 512 * 1024

Corpus_Spec :: struct {
	name:      string,
	text:      string,
	desc:      source.Source_Descriptor,
	opts:      lexer.Lexer_Options,
	rounds:    int,
	templates: bool,
}

build_repeated_corpus :: proc(chunks: []string, target_bytes: int, allocator: mem.Allocator) -> string {
	sb := strings.builder_make(0, target_bytes + 4096, allocator)
	idx := 0
	for strings.builder_len(sb) < target_bytes {
		strings.write_string(&sb, chunks[idx % len(chunks)])
		idx += 1
	}
	return strings.to_string(sb)
}

make_realistic_ts_corpus :: proc(allocator: mem.Allocator) -> string {
	chunks := [?]string{
		`import type { Span, SourceId } from "./span";
import { createArena, resetArena } from "./arena";

/**
 * Pipeline configuration for incremental module execution.
 * @param maxRetries Maximum retry attempts on transient IO failures.
 * @returns Configured executor descriptor.
 */
export interface PipelineConfig<TContext extends Record<string, unknown>> {
	readonly id: string;
	readonly timeoutMs: number;
	readonly cachePolicy: "strict" | "stale-while-revalidate" | "bypass";
	readonly context: TContext;
	onMetric?: (name: string, value: number, tags?: readonly string[]) => void;
}

export type ExecutionStatus = "pending" | "running" | "completed" | "failed";

export class PipelineExecutor<TInput, TOutput> {
	#cache = new Map<string, TOutput>();
	private readonly config: PipelineConfig<Record<string, unknown>>;
	private activeCount: number = 0;

	constructor(config: PipelineConfig<Record<string, unknown>>) {
		this.config = config;
	}

	async execute(key: string, input: TInput, transform: (value: TInput) => Promise<TOutput>): Promise<TOutput> {
		const cached = this.#cache.get(key);
		if (cached !== undefined && this.config.cachePolicy !== "bypass") {
			this.config.onMetric?.("cache.hit", 1, ["pipeline", this.config.id]);
			return cached;
		}
		this.activeCount += 1;
		try {
			const startedAt = Date.now();
			const result = await transform(input);
			const elapsed = Date.now() - startedAt;
			if (elapsed > this.config.timeoutMs) {
				this.config.onMetric?.("pipeline.slow", elapsed);
			}
			this.#cache.set(key, result);
			return result;
		} catch (err: unknown) {
			const msg = err instanceof Error ? err.message : String(err);
			throw new Error(` + "`" + `Pipeline ${this.config.id} failed for ${key}: ${msg}` + "`" + `);
		} finally {
			this.activeCount -= 1;
		}
	}
}

export const computeScore = (items: readonly number[], weight: number = 1.5): number => {
	let total = 0;
	for (let i = 0; i < items.length; i += 1) {
		const current = items[i] ?? 0;
		// Accumulate weighted score with clamping.
		total += current > 0 ? current * weight : 0;
	}
	return total >= 1000 ? 1000 : total;
};

`,
		`export interface GraphEdge<TNode> {
	readonly from: TNode;
	readonly to: TNode;
	readonly weight: number;
	readonly metadata?: ReadonlyMap<string, string | number | boolean>;
}

export function topologicalSort<TNode extends string>(
	nodes: readonly TNode[],
	edges: readonly GraphEdge<TNode>[],
): TNode[] {
	const indegree = new Map<TNode, number>();
	const adjacency = new Map<TNode, TNode[]>();

	for (const node of nodes) {
		indegree.set(node, 0);
		adjacency.set(node, []);
	}

	for (const edge of edges) {
		const neighbors = adjacency.get(edge.from);
		if (neighbors !== undefined) {
			neighbors.push(edge.to);
		}
		indegree.set(edge.to, (indegree.get(edge.to) ?? 0) + 1);
	}

	const queue: TNode[] = [];
	for (const [node, deg] of indegree.entries()) {
		if (deg === 0) {
			queue.push(node);
		}
	}

	const ordered: TNode[] = [];
	let head = 0;
	while (head < queue.length) {
		const next = queue[head]!;
		head += 1;
		ordered.push(next);
		const targets = adjacency.get(next) ?? [];
		for (const target of targets) {
			const rem = (indegree.get(target) ?? 1) - 1;
			indegree.set(target, rem);
			if (rem === 0) {
				queue.push(target);
			}
		}
	}

	/* Guard against cycles in the dependency graph. */
	if (ordered.length !== nodes.length) {
		throw new RangeError(` + "`" + `Cycle detected: resolved ${ordered.length} of ${nodes.length} nodes` + "`" + `);
	}
	return ordered;
}

`,
	}
	return build_repeated_corpus(chunks[:], TARGET_CORPUS_BYTES, allocator)
}

make_minified_js_corpus :: proc(allocator: mem.Allocator) -> string {
	chunks := [?]string{
		`function e(t,n,r){var o=t.length,i=0,s=n?n:0,u=r&&r<o?r:o;for(;s<u;s++)i+=t[s]*2+(s&1?3:1);return i>>>0}`,
		`var a=function(e,t){return null==e?void 0:t.reduce(function(e,t){return null!=e?e[t]:void 0},e)};`,
		`const c=(e,t,n)=>{let r=0,o=e.length-1;while(r<=o){const i=r+o>>1,s=t(e[i],n);if(0===s)return i;s<0?r=i+1:o=i-1}return~r};`,
		`function d(e,t){if(e===t)return!0;if(!e||!t||"object"!=typeof e||"object"!=typeof t)return!1;const n=Object.keys(e),r=Object.keys(t);if(n.length!==r.length)return!1;for(let o=0;o<n.length;o++){const i=n[o];if(!Object.prototype.hasOwnProperty.call(t,i)||e[i]!==t[i])return!1}return!0}`,
		`const f=(e,t,n)=>e.map((r,o)=>({id:o,val:r,ok:r>=t&&r<=n})).filter(e=>e.ok).reduce((e,t)=>e+t.val,0);`,
		`function g(e,t,n,r){let o=e,i=t,s=0;while(o<n&&i<r){s+=(o^i)+(o&255);o+=1;i+=2}return s|0}`,
		`export const h=(e,t=16)=>{const n=new Array(t);for(let r=0;r<t;r++)n[r]=(e[r%e.length]^r*2654435761)>>>0;return n};`,
	}
	return build_repeated_corpus(chunks[:], TARGET_CORPUS_BYTES, allocator)
}

make_comments_jsdoc_corpus :: proc(allocator: mem.Allocator) -> string {
	chunks := [?]string{
		`/// <reference types="node" />
/*!
 * @license MIT
 * Copyright (c) 2026 Mimir Contributors. All rights reserved.
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files to deal in the Software.
 */

/**
 * Computes a deterministic cache key for a compiler module graph entry.
 *
 * This helper normalizes relative specifiers, resolves workspace aliases, and
 * attaches stable content hashes for incremental rebuild invalidation.
 *
 * @param specifier - Raw module specifier string from an import declaration.
 * @param importer - Canonical path of the importing file on disk.
 * @param options - Resolution flags including conditions and export maps.
 * @returns Normalized cache key suitable for O(1) lookup tables.
 */
/*#__NO_SIDE_EFFECTS__*/
export function resolveCacheKey(specifier: string, importer: string): string {
	// Fast path for already-normalized absolute specifiers.
	const normalized = /*#__PURE__*/ normalizePath(specifier, importer); // trailing line comment
	/* inline block comment between tokens */
	return normalized;
}

/* @__PURE__ */ const defaultRegistry = createRegistry("default");
/* v8 ignore next 3 */
// Single line explanation of fallback behavior when registry is absent.
// Second line explaining invariants for downstream static analyzers.
// Third line noting zero-allocation guarantees on the hot path.
export const fallbackValue = /* webpackChunkName: "lazy-core" */ defaultRegistry;

`,
		`/**
 * Validates token stream invariants across incremental lexer checkpoints.
 * @preserve Keep this banner in production bundles for diagnostic tracing.
 * @param startOffset - Inclusive host-file byte offset.
 * @param endOffset - Exclusive host-file byte offset.
 */
export const verifySpan = /*@__PURE__*/ (startOffset: number, endOffset: number): boolean => {
	// Ensure monotonic non-negative span bounds before AST construction.
	/* Multi-line block comment
	 * describing edge cases:
	 *  - empty spans at EOF
	 *  - embedded script host offsets
	 *  - CRLF line ending normalization
	 */
	return endOffset >= startOffset; // invariant must always hold
};

`,
	}
	return build_repeated_corpus(chunks[:], TARGET_CORPUS_BYTES, allocator)
}

make_strings_tpl_corpus :: proc(allocator: mem.Allocator) -> string {
	chunks := [?]string{
		`const s0 = "hello world";
const s1 = 'single quoted plain string with more than thirty-two characters inside it';
const s2 = "double quoted plain string with identifiers, numbers 12345, and symbols !@#%^&*()";
const s3 = "\n";
const s4 = "\"";
const s5 = "\\";
const s6 = "line one\nline two\tindented\r\n\"quoted\" and \\escaped\\ path";
const s7 = 'unicode escapes: \u00e9 \u00DF \u{1F600} \x41\x42\x43 done';
const s8 = "multi-escape payload: \"key\": \"value\\nwith\\ttabs\", \"code\": \"\u003cdiv\u003e\"";
const t0 = ` + "`" + `plain no-substitution template literal with plenty of ASCII bytes for SIMD scanning` + "`" + `;
const t1 = ` + "`" + `escaped template\nwith tabs\tand unicode \u00e9 plus literal $dollar sign` + "`" + `;
const t2 = ` + "`" + `user=${name}, role=${role}, active=${count + 1}, label=${"ok"}` + "`" + `;
const t3 = ` + "`" + `header:\n\tpath=${baseDir}/${fileName}\n\tstatus=${code === 200 ? "OK" : "ERR"}` + "`" + `;
const s9 = "https://example.com/api/v2/projects/mimir/compiler/lexer/benchmarks?format=json&limit=100";
const s10 = 'application/vnd.mimir.compiler.diagnostics+json; charset=utf-8';
`,
	}
	return build_repeated_corpus(chunks[:], TARGET_CORPUS_BYTES, allocator)
}

make_numbers_corpus :: proc(allocator: mem.Allocator) -> string {
	chunks := [?]string{
		`const n = [0, 1, 2, 7, 10, 42, 128, 255, 1024, 65535, 1048576, 9007199254740991];
const f = [0.0, 0.5, 1.25, 3.141592653589793, .25, .0001, 42., 12345.6789];
const e = [1e0, 1e6, 2.5e-8, 6.02214076E+23, 1.7976931348623157e+308, 5e-324, .5e2];
const h = [0x0, 0x1, 0xFF, 0x1000, 0xDEADBEEF, 0xCAFE_BABE, 0X7FFF_FFFF, 0x1234_5678_9ABC];
const b = [0b0, 0b1, 0b1010, 0b1111_0000, 0B1010_0101_1100_0011, 0b1_0000_0000];
const o = [0o0, 0o7, 0o644, 0o755, 0O12_34_56, 0o777_000];
const sep = [1_000, 1_000_000, 1_234_567_890, 3.141_592_653, 1_2e3_4, 0.000_001];
const bi = [0n, 1n, 42n, 1_000_000_000_000n, 0x1234_5678_9abc_def0n, 0b1010_1100_1111n, 0o777_666_555n];
const expr = 0 + 1 * 2 - 3 + 4.5 * 6.75e2 + 0xff + 0b1010 + 0o77 + 1_000_000;
`,
	}
	return build_repeated_corpus(chunks[:], TARGET_CORPUS_BYTES, allocator)
}

lex_pass :: proc(
	sf: ^source.Source_File,
	opts: lexer.Lexer_Options,
	alloc: mem.Allocator,
	$HANDLE_TEMPLATES: bool,
) -> (
	token_count: u64,
	comment_count: int,
	diag_count: int,
	collected_len: int,
	checksum: u64,
	ok: bool,
) {
	bag: diag.Diag_Bag
	if diag.bag_init(&bag, {}, alloc) != .None {
		return 0, 0, 0, 0, 0, false
	}

	l: lexer.Lexer
	if lexer.init(&l, sf, &bag, opts, alloc) != .None {
		return 0, 0, 0, 0, 0, false
	}

	when HANDLE_TEMPLATES {
		tpl_depth := 0
		brace_stack: [16]int
	}

	tok := lexer.first_token(&l)
	for {
		token_count += 1
		checksum += u64(tok.end) ~ u64(tok.kind)
		if tok.kind == .Eof {
			break
		}

		when HANDLE_TEMPLATES {
			if tok.kind == .Template_Head {
				if tpl_depth < len(brace_stack) {
					brace_stack[tpl_depth] = 0
				}
				tpl_depth += 1
			} else if tpl_depth > 0 {
				if tok.kind == .L_Curly {
					brace_stack[tpl_depth - 1] += 1
				} else if tok.kind == .R_Curly {
					if brace_stack[tpl_depth - 1] == 0 {
						tok = lexer.next_template_substitution_tail(&l)
						if tok.kind == .Template_Tail || tok.kind == .Undetermined || tok.kind == .Eof {
							tpl_depth -= 1
						}
						continue
					}
					brace_stack[tpl_depth - 1] -= 1
				}
			}
		}

		tok = lexer.next_token(&l)
	}

	return token_count, len(lexer.lexer_comments(&l)), len(bag.items), len(lexer.lexer_tokens(&l)), checksum, true
}

Bench_State :: struct {
	ar:               ^arena.Arena,
	sf:               ^source.Source_File,
	opts:             lexer.Lexer_Options,
	handle_templates: bool,
	total_tokens:     u64,
	checksum:         u64,
}

run_lexer_bench :: proc(spec: Corpus_Spec) {
	sf, sf_err := source.from_string(span.SOURCE_ID_FIRST, "bench.ts", spec.text, spec.desc)
	assert(sf_err == nil)
	defer source.destroy(&sf)

	ar: arena.Arena
	assert(arena.init(&ar) == nil)
	defer arena.destroy(&ar)

	// Warmup + correctness check: every corpus must lex cleanly with 0 diagnostics.
	warm_tokens: u64
	warm_comments: int
	warm_diags: int
	warm_collected: int
	warm_ok: bool
	if spec.templates {
		warm_tokens, warm_comments, warm_diags, warm_collected, _, warm_ok = lex_pass(&sf, spec.opts, arena.allocator(&ar), true)
	} else {
		warm_tokens, warm_comments, warm_diags, warm_collected, _, warm_ok = lex_pass(&sf, spec.opts, arena.allocator(&ar), false)
	}
	assert(warm_ok)
	if warm_diags != 0 {
		fmt.eprintf("ERROR: corpus %s produced %d diagnostics!\n", spec.name, warm_diags)
		assert(warm_diags == 0)
	}
	if spec.opts.collect_tokens {
		assert(warm_collected > 0)
	}
	arena.reset(&ar)

	st := Bench_State{
		ar               = &ar,
		sf               = &sf,
		opts             = spec.opts,
		handle_templates = spec.templates,
	}

	opts := time.Benchmark_Options{
		rounds    = spec.rounds,
		bytes     = len(spec.text),
		user_data = &st,
		bench     = proc(o: ^time.Benchmark_Options, _: mem.Allocator) -> time.Benchmark_Error {
			s := (^Bench_State)(o.user_data)
			total_tokens: u64
			checksum: u64

			if s.handle_templates {
				for _ in 0 ..< o.rounds {
					tc, _, _, _, cs, ok := lex_pass(s.sf, s.opts, arena.allocator(s.ar), true)
					if !ok {
						return .Allocation_Error
					}
					total_tokens += tc
					checksum ~= cs
					arena.reset(s.ar)
				}
			} else {
				for _ in 0 ..< o.rounds {
					tc, _, _, _, cs, ok := lex_pass(s.sf, s.opts, arena.allocator(s.ar), false)
					if !ok {
						return .Allocation_Error
					}
					total_tokens += tc
					checksum ~= cs
					arena.reset(s.ar)
				}
			}

			s.total_tokens = total_tokens
			s.checksum = checksum
			o.processed = o.rounds * o.bytes
			return nil
		},
	}

	assert(time.benchmark(&opts) == nil)
	assert(st.total_tokens == u64(opts.rounds) * warm_tokens)
	if st.checksum == max(u64) {
		fmt.println(st.checksum)
	}

	secs := time.duration_seconds(opts.duration)
	m_toks_per_sec := (f64(st.total_tokens) / secs) / 1e6
	ns_per_tok := f64(time.duration_nanoseconds(opts.duration)) / f64(st.total_tokens)
	kb := f64(len(spec.text)) / 1024.0

	fmt.printf(
		"%-34s : %7.1f MB/s | %6.2f M tok/s | %5.2f ns/tok  (%.0f KB, %d tok, %d cmt, %v / %d rounds)\n",
		spec.name,
		opts.megabytes_per_second,
		m_toks_per_sec,
		ns_per_tok,
		kb,
		warm_tokens,
		warm_comments,
		opts.duration,
		opts.rounds,
	)
}

main :: proc() {
	fmt.println("=== mimir Phase 3 (lexer) ARM64 Benchmarks (-o:speed) ===")

	ts_corpus := make_realistic_ts_corpus(context.allocator)
	defer delete(ts_corpus)
	min_corpus := make_minified_js_corpus(context.allocator)
	defer delete(min_corpus)
	cmt_corpus := make_comments_jsdoc_corpus(context.allocator)
	defer delete(cmt_corpus)
	str_corpus := make_strings_tpl_corpus(context.allocator)
	defer delete(str_corpus)
	num_corpus := make_numbers_corpus(context.allocator)
	defer delete(num_corpus)

	specs := [?]Corpus_Spec{
		{
			name      = "lexer_realistic_ts_500k",
			text      = ts_corpus,
			desc      = source.descriptor_ts(),
			opts      = {},
			rounds    = 100,
			templates = true,
		},
		{
			name      = "lexer_realistic_ts_500k_collect",
			text      = ts_corpus,
			desc      = source.descriptor_ts(),
			opts      = {collect_tokens = true},
			rounds    = 100,
			templates = true,
		},
		{
			name      = "lexer_realistic_ts_500k_notrivia",
			text      = ts_corpus,
			desc      = source.descriptor_ts(),
			opts      = {skip_trivia = true},
			rounds    = 100,
			templates = true,
		},
		{
			name      = "lexer_minified_js_500k",
			text      = min_corpus,
			desc      = source.descriptor_js(),
			opts      = {},
			rounds    = 100,
			templates = false,
		},
		{
			name      = "lexer_comments_jsdoc_500k",
			text      = cmt_corpus,
			desc      = source.descriptor_ts(),
			opts      = {},
			rounds    = 100,
			templates = false,
		},
		{
			name      = "lexer_strings_tpl_500k",
			text      = str_corpus,
			desc      = source.descriptor_ts(),
			opts      = {},
			rounds    = 100,
			templates = true,
		},
		{
			name      = "lexer_numbers_500k",
			text      = num_corpus,
			desc      = source.descriptor_ts(),
			opts      = {},
			rounds    = 100,
			templates = false,
		},
	}

	for spec in specs {
		run_lexer_bench(spec)
	}
}
