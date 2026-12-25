package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

// =============================================================================
// Local Test Helpers
// =============================================================================

@(private = "file")
_eco_s2_strict_cfg :: proc() -> program.Load_Config {
	cfg := program.DEFAULT_LOAD_CONFIG
	opts := tsconfig.default_compiler_options()
	opts.strict = true
	opts.strict_null_checks = true
	opts.no_implicit_any = true
	opts.strict_function_types = true
	cfg.options = opts
	return cfg
}

@(private = "file")
_eco_s2_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], _eco_s2_strict_cfg())
}

@(private = "file")
_eco_s2_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_eco_s2_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("[%s] unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_eco_s2_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string) {
	if !_eco_s2_has_code(res, code) {
		log.errorf("[%s] expected diag code %v, got %d diagnostics:", label, code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found)
		}
	}
	testing.expect(t, _eco_s2_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. Recursive Generic Deferred Tuple / Array Alias Instantiation (Superjson)
// =============================================================================

@(test)
test_eco_s2_recursive_generic_deferred_tuple_alias :: proc(t: ^testing.T) {
	// Positive: mutually recursive generic tuple aliases (`Tree<T>` -> `InnerNode<T>`) must
	// never leak formal type parameters (`T`) or leave unpopulated `[]` tuple shells.
	{
		res := _eco_s2_check(`
			type Annotation = "Date" | "Error" | ["custom", string];
			type Tree<T> = InnerNode<T> | Leaf<T>;
			type Leaf<T> = [T];
			type InnerNode<T> = [T, Record<string, Tree<T>>];
			type MinimisedTree<T> = Tree<T> | Record<string, Tree<T>> | undefined;

			declare function isArray(v: unknown): v is any[];
			declare function useAnnotation(a: Annotation): void;

			function walk(tree: MinimisedTree<Annotation>): void {
				if (!tree) return;
				const children = isArray(tree) ? tree[1] : tree;
				if (children) {
					for (const k of Object.keys(children)) {
						walk(children[k]);
					}
				}
				if (!isArray(tree)) return;
				useAnnotation(tree[0]);
			}

			// Direct recursive generic array alias (Branch<B> = TreeArr<B>[]).
			type TreeArr<A> = Branch<A> | A;
			type Branch<B> = TreeArr<B>[];
			const nested: TreeArr<number> = [1, [2, [3]]];
			void walk; void nested;
		`)
		defer check_memory_result_destroy(&res)
		_eco_s2_expect_ok(t, &res, "recursive_generic_deferred_tuple_positive")
	}

	// Negative (soundness): mismatched element type on instantiated recursive tuple must fail.
	{
		res := _eco_s2_check(`
			type Tree<T> = InnerNode<T> | Leaf<T>;
			type Leaf<T> = [T];
			type InnerNode<T> = [T, Record<string, Tree<T>>];
			type MinimisedTree<T> = Tree<T> | Record<string, Tree<T>> | undefined;

			declare function isArray(v: unknown): v is any[];
			function bad(tree: MinimisedTree<string>): number {
				if (!tree || !isArray(tree)) return 0;
				return tree[0];
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_eco_s2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "recursive_generic_deferred_tuple_negative")
	}
}

// =============================================================================
// 2. Live-Resolving `keyof` & Merged Ambient Module Resolution Order (Astro)
// =============================================================================

@(test)
test_eco_s2_live_resolving_keyof_resolution_order :: proc(t: ^testing.T) {
	// Positive: resolving a value function with `<C extends keyof DataEntryMap>` BEFORE
	// `CollectionEntry<"guides">` in merged ambient modules must NOT poison `InferEntrySchema` to `unknown`.
	{
		files := [3]program.Memory_File{
			{
				path = "/app/.astro/content.d.ts",
				content = `
					declare module "virtual:content" {
						type Flatten<T> = T extends { [K: string]: infer U } ? U : never;
						type ReturnTypeOrOriginal<T> = T extends (...args: any[]) => infer R ? R : T;
						type InferOut<T> = T extends { _out: infer O } ? O : unknown;
						type InferEntrySchema<C extends keyof DataEntryMap> = InferOut<
							ReturnTypeOrOriginal<Required<ContentConfig["collections"][C]>["schema"]>
						>;
						type DataEntryMap = {
							guides: Record<string, {
								id: string;
								collection: "guides";
								data: InferEntrySchema<"guides">;
							}>;
						};
						export type CollectionKey = keyof DataEntryMap;
						export type CollectionEntry<C extends CollectionKey> = Flatten<DataEntryMap[C]>;
						export function getCollection<C extends keyof DataEntryMap>(collection: C): Promise<CollectionEntry<C>[]>;
						export type ContentConfig = {
							collections: {
								guides: {
									schema: { _out: { title: string; readingMinutes: number } };
								};
							};
						};
					}
				`,
			},
			{
				path = "/app/node_modules/astro/types/content.d.ts",
				content = `
					declare module "virtual:content" {
						export const getCollection: (...args: any[]) => any;
						export type CollectionEntry<C> = any;
						export type ContentConfig = any;
					}
				`,
			},
			{
				path = "/app/main.ts",
				content = `
					import { getCollection, type CollectionEntry } from "virtual:content";
					async function load(): Promise<number> {
						const guides = await getCollection("guides");
						const mins: number = guides.reduce((sum, entry) => sum + entry.data.readingMinutes, 0);
						const first: CollectionEntry<"guides"> = guides[0];
						const title: string = first.data.title;
						void title;
						return mins;
					}
					void load;
				`,
			},
		}
		cfg := _eco_s2_strict_cfg()
		cfg.options.skip_lib_check = true
		roots := [3]string{"/app/.astro/content.d.ts", "/app/node_modules/astro/types/content.d.ts", "/app/main.ts"}
		res := check_memory_files(files[:], roots[:], cfg)
		defer check_memory_result_destroy(&res)
		_eco_s2_expect_ok(t, &res, "astro_merged_module_getCollection_first")
	}

	// Positive: self-referential `keyof` on both type literal and interface triggered via function first.
	{
		res := _eco_s2_check(`
			type Cfg = { a: { v: number }; b: { v: string } };
			type DataMap = {
				a: { val: Helper<"a"> };
				b: { val: Helper<"b"> };
			};
			type Helper<K extends keyof DataMap> = Cfg[K]["v"];
			interface DataIface {
				a: { val: IfaceHelper<"a"> };
				b: { val: IfaceHelper<"b"> };
			}
			type IfaceHelper<K extends keyof DataIface> = Cfg[K]["v"];
			declare function useKey<K extends keyof DataMap>(k: K): DataMap[K];
			declare function useIfaceKey<K extends keyof DataIface>(k: K): DataIface[K];
			const fn = useKey;
			const fn2 = useIfaceKey;
			const n: number = fn("a").val;
			const s: string = fn2("b").val;
			void n; void s;
		`)
		defer check_memory_result_destroy(&res)
		_eco_s2_expect_ok(t, &res, "direct_self_ref_keyof_positive")
	}

	// Negative (soundness): accessing an unknown property on resolved `entry.data` must fail.
	{
		res := _eco_s2_check(`
			type Cfg = { guides: { _out: { title: string } } };
			type InferOut<T> = T extends { _out: infer O } ? O : unknown;
			type DataMap = { guides: { data: InferSchema<"guides"> } };
			type InferSchema<C extends keyof DataMap> = InferOut<Cfg[C]>;
			declare function getCol<C extends keyof DataMap>(c: C): DataMap[C];
			const g = getCol("guides");
			const bad = g.data.doesNotExist;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_eco_s2_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST, "live_keyof_negative")
	}
}

// =============================================================================
// 3. Primitive Weak-Type Detection & `readFile(url, 'utf8')` Overload Selection
// =============================================================================

@(test)
test_eco_s2_primitive_weak_type_and_readfile_overloads :: proc(t: ^testing.T) {
	// Positive: `readFile(url, 'utf8')` rejects weak `{ encoding?: null }` overload and selects `string`.
	{
		res := _eco_s2_check(`
			type BufferEncoding = "utf8" | "ascii" | "hex";
			interface Abortable { signal?: { aborted: boolean } | undefined; }
			interface ReadFileOptions extends Abortable {
				encoding?: BufferEncoding | null | undefined;
				flag?: string | undefined;
			}
			interface ReadFileOptionsWithBufferEncoding extends ReadFileOptions {
				encoding?: null | undefined;
			}
			interface ReadFileOptionsWithStringEncoding extends ReadFileOptions {
				encoding: BufferEncoding;
			}
			interface MyBuffer { byteLength: number; }
			declare function readFile(
				path: string,
				options?: ReadFileOptionsWithBufferEncoding | null,
			): Promise<MyBuffer>;
			declare function readFile(
				path: string,
				options: ReadFileOptionsWithStringEncoding | BufferEncoding,
			): Promise<string>;

			async function run(): Promise<void> {
				const text: string = await readFile("README.md", "utf8");
				const text2: string = await readFile("README.md", { encoding: "utf8" });
				const buf: MyBuffer = await readFile("README.md");
				const buf2: MyBuffer = await readFile("README.md", { encoding: null });
				const hasLen: { length?: number } = "utf8";
				void text; void text2; void buf; void buf2; void hasLen;
			}
			void run;
		`)
		defer check_memory_result_destroy(&res)
		_eco_s2_expect_ok(t, &res, "readfile_utf8_overload_positive")
	}

	// Negative: primitive against standalone weak object type -> TS2559 (`DIAG_T_WEAK_TYPE`).
	{
		res := _eco_s2_check(`
			interface WeakOpts { encoding?: null | undefined; flag?: string | undefined; }
			const bad: WeakOpts = "utf8";
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_eco_s2_expect_code(t, &res, diag.DIAG_T_WEAK_TYPE, "primitive_standalone_weak_negative")
	}

	// Negative: primitive against weak intersection -> TS2559 (`DIAG_T_WEAK_TYPE`).
	{
		res := _eco_s2_check(`
			const bad: { encoding?: null } & { flag?: string } = "utf8";
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_eco_s2_expect_code(t, &res, diag.DIAG_T_WEAK_TYPE, "primitive_weak_intersection_negative")
	}
}


