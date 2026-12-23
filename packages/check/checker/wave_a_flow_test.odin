package checker

import "core:log"
import "core:strings"
import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file")
_wa_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:])
}

@(private = "file")
_wa_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_wa_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_wa_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	if !_wa_has_code(res, code) {
		log.errorf("expected diag code %v, got %d diagnostics:", code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _wa_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. Loop Narrowing Soundness & `flow_memo` Read-Only / Untainted Invariants
// =============================================================================

@(test)
test_wave_a_loop_narrowing_and_flow_memo_soundness :: proc(t: ^testing.T) {
	// Positive: pre-loop diamond warms `flow_memo`, subsequent eval_depth > 0 read hits memo,
	// and loop state machine + evolving array converge cleanly without stale memo pollution.
	{
		res := _wa_check(`
			declare const c1: boolean;
			declare const c2: boolean;
			declare const c3: boolean;
			declare function transform(s: string): "a" | "b";

			function loopAndMemoSoundness(y: string | number): void {
				if (c1) {
					y = "first";
				} else {
					y = "second";
				}
				// Warm cross-walk flow_memo on shared diamond checkpoint for y.
				const a1: string = y;
				const a2: string = y.toUpperCase();

				// Assignment RHS evaluates y at eval_depth > 0 (safe read-only memo hit).
				let state: "a" | "b" | "c" = transform(y);
				while (c2) {
					if (state === "a") {
						state = "b";
					} else if (state === "b") {
						state = "c";
					}
				}
				const converged: "a" | "b" | "c" = state;

				// Evolving array inside loop with conditional push.
				const items = [];
				while (c3) {
					items.push(1);
					if (c2) {
						items.push("two");
					}
				}
				const typedItems: (number | string)[] = items;
				void a1;
				void a2;
				void converged;
				void typedItems;
			}
		`)
		defer check_memory_result_destroy(&res)
		_wa_expect_ok(t, &res)
		testing.expect(t, res.checker != nil)
		testing.expect(t, res.checker.flow_memo.stores > 0, "expected untainted flow_memo stores")
		testing.expect(t, res.checker.flow_memo.hits > 0, "expected flow_memo hits including eval_depth > 0 reads")
	}

	// Negative: `"a" -> "b" -> "c"` state machine inside loop MUST NOT freeze at `"a" | "b"`.
	{
		res := _wa_check(`
			declare const cond: boolean;
			function stateMachineMustNotReturnStaleLoopType(): void {
				let state: "a" | "b" | "c" = "a";
				// Warm read before loop.
				const pre: "a" = state;
				void pre;
				while (cond) {
					if (state === "a") {
						state = "b";
					} else if (state === "b") {
						state = "c";
					}
				}
				const staleOnlyAB: "a" | "b" = state;
				void staleOnlyAB;
			}
		`)
		defer check_memory_result_destroy(&res)
		_wa_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Negative: evolving array mutated across loop iterations MUST NOT stay `number[]`.
	{
		res := _wa_check(`
			declare const cond: boolean;
			declare const flag: boolean;
			function evolvingArrayInLoopMustIncludeAllPushes(): void {
				const arr = [];
				arr.push(1);
				const preNums: number[] = arr;
				void preNums;
				while (cond) {
					if (flag) {
						arr.push("str");
					}
				}
				const badNums: number[] = arr;
				void badNums;
			}
		`)
		defer check_memory_result_destroy(&res)
		_wa_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 2. `_extract_flow_target` Cache Keyed by `(file_id, expr_node_id)` & `#private`
// =============================================================================

@(test)
test_wave_a_extract_flow_target_cache_and_private_fields :: proc(t: ^testing.T) {
	// Positive: multiple sub-expressions sharing one Flow_Node (`a === b`, `foo(a, b)`,
	// optional chains, and `#private` fields including >256-byte private identifier).
	long_priv := strings.repeat("p", 270, context.allocator)
	defer delete(long_priv, context.allocator)

	src, alloc_err := strings.concatenate({
		`
		declare function isStr(v: string | number): v is string;
		declare function isNum(v: string | number): v is number;
		declare function takePair(s: string, n: number): void;

		interface Node {
			next?: {
				tag: "ok" | "err";
				val: string | number;
			};
		}

		function multiSubExprs(
			a: "x" | "y" | number,
			b: "x" | "z",
			p: string | number,
			q: string | number,
			n1: Node,
			n2: Node,
		): void {
			if (a === b) {
				const narrowedA: "x" = a;
				const narrowedB: "x" = b;
				void narrowedA;
				void narrowedB;
			}
			if (isStr(p) && isNum(q)) {
				takePair(p, q);
			}
			if (n1.next?.tag === "ok" && n2.next?.tag === "err") {
				const t1: "ok" = n1.next.tag;
				const t2: "err" = n2.next.tag;
				void t1;
				void t2;
			}
		}

		class Vault {
			#secret: string | null = null;
			#`, long_priv, `: string | number = 1;

			read(other: Vault | { label: string }): string {
				let out = "";
				if (this.#secret !== null) {
					out = this.#secret.toUpperCase();
				}
				if (typeof this.#`, long_priv, ` === "string") {
					out = this.#`, long_priv, `.trim();
				}
				if (#secret in other) {
					if (other.#secret !== null) {
						out = other.#secret.toLowerCase();
					}
				}
				return out;
			}
		}
		`,
	}, context.allocator)
	testing.expect_value(t, alloc_err, nil)
	defer delete(src, context.allocator)

	{
		res := _wa_check(src)
		defer check_memory_result_destroy(&res)
		_wa_expect_ok(t, &res)
		testing.expect(t, res.checker != nil)
		testing.expect_value(t, len(res.checker.flow_state.target_cache), FLOW_TARGET_CACHE_SLOTS)
	}

	// Negative: `a === b` must NOT conflate `a` and `b` in the target cache when narrowing fails.
	{
		res := _wa_check(`
			function mustNotConflateTargets(a: "x" | "y", b: "x" | "z"): void {
				if (a === b) {
					const wrongA: "y" = a;
					void wrongA;
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_wa_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Negative: `#private` field access without narrowing must still catch nullish error.
	{
		res := _wa_check(`
			class Box {
				#val: string | null = null;
				bad(): number {
					return this.#val.length;
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_wa_expect_code(t, &res, diag.DIAG_T_POSSIBLY_NULLISH)
	}
}

// =============================================================================
// 3. Large Branch-Merge CFA (`shared_flows` > 32 entries) & Index Unit Invariants
// =============================================================================

@(test)
test_wave_a_large_shared_flows_index :: proc(t: ^testing.T) {
	// Unit test `_flow_shared_push` / `_flow_shared_lookup` / `_flow_shared_truncate` directly
	// across linear <= 16, indexed > 16, table growth (> 64), nested `shared_start`, and rollback.
	{
		fs: Flow_State
		_flow_state_init(&fs, context.allocator)
		defer _flow_state_destroy(&fs)

		// Push 100 distinct shared flow entries in outer window [0..100).
		for i in 1 ..= 100 {
			_flow_shared_push(&fs, 0, Flow_Shared_Entry{
				flow_id    = binder.Flow_Id(i * 3),
				type_id    = ct.Type_Id(1000 + i),
				incomplete = false,
			})
		}
		for i in 1 ..= 100 {
			got, ok := _flow_shared_lookup(&fs, 0, binder.Flow_Id(i * 3))
			testing.expect(t, ok, "expected indexed shared_flows hit")
			testing.expect_value(t, got.type_id, ct.Type_Id(1000 + i))
		}
		_, miss := _flow_shared_lookup(&fs, 0, binder.Flow_Id(99999))
		testing.expect(t, !miss, "expected miss for absent flow_id")

		// Nested inner window starting at 100 with small entries (<= 16) must NOT corrupt outer index.
		inner_start := len(fs.shared_flows)
		for j in 1 ..= 5 {
			_flow_shared_push(&fs, inner_start, Flow_Shared_Entry{
				flow_id = binder.Flow_Id(j * 3), // collides with outer flow_ids!
				type_id = ct.Type_Id(2000 + j),
			})
		}
		inner_got, inner_ok := _flow_shared_lookup(&fs, inner_start, binder.Flow_Id(3))
		testing.expect(t, inner_ok, "expected inner window hit")
		testing.expect_value(t, inner_got.type_id, ct.Type_Id(2001))

		// Inner window must NOT see outer entries below inner_start.
		_, outer_invisible := _flow_shared_lookup(&fs, inner_start, binder.Flow_Id(60))
		testing.expect(t, !outer_invisible, "inner window must not see entries before shared_start")

		// Truncate inner window back to 100; outer window must still see original 1001.
		_flow_shared_truncate(&fs, inner_start)
		outer_after, outer_ok := _flow_shared_lookup(&fs, 0, binder.Flow_Id(3))
		testing.expect(t, outer_ok, "outer entry must survive inner truncate")
		testing.expect_value(t, outer_after.type_id, ct.Type_Id(1001))

		// Truncate half of outer window; entries >= 50 must disappear, < 50 must remain.
		_flow_shared_truncate(&fs, 50)
		_, gone := _flow_shared_lookup(&fs, 0, binder.Flow_Id(51 * 3))
		testing.expect(t, !gone, "truncated entry must not be found")
		kept, kept_ok := _flow_shared_lookup(&fs, 0, binder.Flow_Id(50 * 3))
		testing.expect(t, kept_ok, "retained entry must be found after rebuild")
		testing.expect_value(t, kept.type_id, ct.Type_Id(1050))
	}

	// End-to-end 48-diamond branch-merge chain in TS (triggers > 32 `.Shared` nodes in CFA).
	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)

	strings.write_string(&b, `
		declare const flag: boolean;
		function bigBranchChain(x: string | number | boolean): number {
			if (flag) {
				x = "s0";
			} else {
				x = "s1";
			}
	`)
	for i in 0 ..< 48 {
		strings.write_string(&b, "\tif (flag) { if (typeof x === \"string\") { x = \"a\"; } else { x = \"b\"; } } else { x = \"c\"; }\n")
		_ = i
	}
	strings.write_string(&b, `
			const finalStr: string = x;
			return finalStr.length;
		}
	`)

	{
		res := _wa_check(strings.to_string(b))
		defer check_memory_result_destroy(&res)
		_wa_expect_ok(t, &res)
	}

	// Negative: after the same 48-diamond chain, `x` is narrowed to `string`, NOT `number`.
	strings.write_string(&b, `
		function bigBranchChainNegative(x: string | number): number {
			x = "init";
	`)
	for i in 0 ..< 40 {
		strings.write_string(&b, "\tif (flag) { x = \"left\"; } else { x = \"right\"; }\n")
		_ = i
	}
	strings.write_string(&b, `
			const wrongNum: number = x;
			return wrongNum;
		}
	`)

	{
		res := _wa_check(strings.to_string(b))
		defer check_memory_result_destroy(&res)
		_wa_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 4. `.d.ts` Binding with `len(node_flow) == 0` Checks Cleanly Without Panic/OOB
// =============================================================================

@(test)
test_wave_a_dts_skips_node_flow_and_checks_cleanly :: proc(t: ^testing.T) {
	files := [?]program.Memory_File{
		{
			path    = "/app/types.d.ts",
			content = `
				export interface Config {
					host: string;
					port: number;
				}
				export declare class Client {
					readonly url: string;
					constructor(cfg: Config);
					send(payload: string): Promise<number>;
				}
				export declare function createClient(cfg: Config): Client;
				export declare const DEFAULT_PORT: 8080;
				export declare const enum Mode {
					Fast = 1,
					Full = 1 | 2,
				}
				export type PortType = typeof DEFAULT_PORT;
			`,
		},
		{
			path    = "/app/main.ts",
			content = `
				import { Config, Client, createClient, DEFAULT_PORT, Mode, PortType } from "./types";

				const cfg: Config = { host: "localhost", port: DEFAULT_PORT };
				const cli: Client = createClient(cfg);
				const p: Promise<number> = cli.send("ping");
				const m: Mode = Mode.Full;
				const pt: PortType = 8080;
				void p;
				void m;
				void pt;
			`,
		},
	}
	roots := [?]string{"/app/main.ts", "/app/types.d.ts"}
	res := check_memory_files(files[:], roots[:])
	defer check_memory_result_destroy(&res)
	_wa_expect_ok(t, &res)

	// Verify `.d.ts` file skipped `node_flow` & flow graph allocations while `.ts` kept them.
	found_dts := false
	found_ts := false
	testing.expect(t, res.checker != nil && res.checker.pb != nil)
	for &f in res.checker.pb.files {
		if f.sf == nil {
			continue
		}
		if f.sf.path == "/app/types.d.ts" {
			found_dts = true
			testing.expect(t, f.is_declaration_file, "types.d.ts must be marked is_declaration_file")
			testing.expect_value(t, len(f.node_flow), 0)
			testing.expect_value(t, len(f.flow_nodes), 0)
			testing.expect_value(t, len(f.flow_edges), 0)
			testing.expect_value(t, len(f.reduce_labels), 0)
		} else if f.sf.path == "/app/main.ts" {
			found_ts = true
			testing.expect(t, !f.is_declaration_file, "main.ts must not be marked is_declaration_file")
			testing.expect(t, len(f.node_flow) > 0, "main.ts must allocate node_flow")
			testing.expect(t, len(f.flow_nodes) > 0, "main.ts must build flow_nodes")
		}
	}
	testing.expect(t, found_dts, "expected /app/types.d.ts in program binder")
	testing.expect(t, found_ts, "expected /app/main.ts in program binder")

	// Negative / Resilience: malformed `.d.ts` containing control-flow statements & expressions
	// must bind and check cleanly without panicking or OOB indexing `node_flow` / `flow_nodes`.
	{
		malformed := [?]program.Memory_File{
			{
				path    = "/app/weird.d.ts",
				content = `
					declare const flag: boolean;
					export declare function foo(x: string | number): void;
					if (flag) {
						const y = flag && (flag ? 1 : 2);
						while (flag) { break; }
						for (let i = 0; i < 1; i++) { continue; }
						switch (y) { case 1: break; default: break; }
						try { throw new Error("x"); } catch (e) {} finally {}
					}
				`,
			},
			{
				path    = "/app/use_weird.ts",
				content = `
					import { foo } from "./weird";
					foo("ok");
					foo(123);
				`,
			},
		}
		m_roots := [?]string{"/app/use_weird.ts", "/app/weird.d.ts"}
		m_res := check_memory_files(malformed[:], m_roots[:])
		defer check_memory_result_destroy(&m_res)
		testing.expect(t, m_res.checker != nil && m_res.checker.pb != nil)
		for &f in m_res.checker.pb.files {
			if f.sf != nil && f.sf.path == "/app/weird.d.ts" {
				testing.expect_value(t, len(f.node_flow), 0)
				testing.expect_value(t, len(f.flow_nodes), 0)
			}
		}
	}
}
