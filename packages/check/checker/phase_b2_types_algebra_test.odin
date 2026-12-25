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
_b2_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg)
}

@(private = "file")
_b2_strict_cfg :: proc(exact_optional: bool = false) -> program.Load_Config {
	cfg := program.DEFAULT_LOAD_CONFIG
	opts := tsconfig.default_compiler_options()
	opts.strict = true
	opts.strict_null_checks = true
	opts.no_implicit_any = true
	opts.strict_function_types = true
	opts.exact_optional_property_types = exact_optional
	cfg.options = opts
	return cfg
}

@(private = "file")
_b2_non_strict_cfg :: proc() -> program.Load_Config {
	cfg := program.DEFAULT_LOAD_CONFIG
	opts := tsconfig.default_compiler_options()
	opts.strict = false
	opts.strict_null_checks = false
	opts.no_implicit_any = false
	opts.strict_function_types = false
	cfg.options = opts
	return cfg
}

@(private = "file")
_b2_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_b2_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string = "") {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf(
				"[%s] unexpected diag code=%v tag=%s expected=%q found=%q hint=%q",
				label,
				d.code,
				d.tag,
				d.expected,
				d.found,
				d.hint,
			)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_b2_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string = "") {
	if !_b2_has_code(res, code) {
		log.errorf("[%s] expected diag code %v, got %d diagnostics:", label, code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _b2_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. Indexed Access Validation & Generic Intersection Target Soundness
// =============================================================================

@(test)
test_b2_indexed_access_validation_and_generic_inter :: proc(t: ^testing.T) {
	// Negative: indexing `any` with an invalid index type (`[]`) must still emit TS2538.
	{
		res := _b2_check(`
			type Bad = any[[]];
		`, _b2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_b2_expect_code(t, &res, diag.DIAG_T_INVALID_INDEX, "any_invalid_index")
	}

	// Positive: indexing `any` with a valid PropertyKey index succeeds.
	{
		res := _b2_check(`
			type Ok1 = any[string];
			type Ok2 = any[number];
			type Ok3 = any[symbol];
		`, _b2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_b2_expect_ok(t, &res, "any_valid_index")
	}

	// Negative: writing `{ a: T }` to `Pick<S & State<T>, "a">` must fail because unconstrained
	// `S` can narrow property `"a"` on instantiation.
	{
		res := _b2_check(`
			type MyPick<T, K extends keyof T> = { [P in K]: T[P] };
			class Component<S> {
				setState<K extends keyof S>(_state: MyPick<S, K>) {}
			}
			interface State<T> { a?: T; }
			class Foo {}
			class Comp<T extends Foo, S> extends Component<S & State<T>> {
				bad(a: T) {
					this.setState({ a: a });
				}
			}
		`, _b2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_b2_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE, "generic_inter_ia_write")
	}

	// Positive: reading from `(S & State<T>)["a"]` preserves the concrete upper bound `T | undefined`.
	{
		res := _b2_check(`
			interface State<T> { a?: T; }
			function readA<T, S>(v: (S & State<T>)["a"]): T | undefined {
				return v;
			}
		`, _b2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_b2_expect_ok(t, &res, "generic_inter_ia_read")
	}
}

// =============================================================================
// 2. Mapped Types: Implicit Any, Exact Optional, Mixed Unions & Correlated Access
// =============================================================================

@(test)
test_b2_mapped_types_template_optional_and_generic_index :: proc(t: ^testing.T) {
	// Negative: mapped type without template annotation emits implicit-any error under noImplicitAny.
	{
		res := _b2_check(`
			type BadMapped<T> = { [P in keyof T] };
		`, _b2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_b2_expect_code(t, &res, diag.DIAG_T_IMPLICIT_ANY, "mapped_implicit_any")
	}

	// Positive: under exactOptionalPropertyTypes, `-?` removes optionality without stripping explicit `| undefined`.
	{
		res := _b2_check(`
			type Req<T> = { [P in keyof T]-?: T[P] };
			type Src = { a?: string | undefined; b?: number };
			declare const r: Req<Src>;
			const okA: string | undefined = r.a;
			const okB: number = r.b;
			const assignBack: Req<Src> = { a: undefined, b: 1 };
		`, _b2_strict_cfg(exact_optional = true))
		defer check_memory_result_destroy(&res)
		_b2_expect_ok(t, &res, "mapped_exact_optional_required")
	}

	// Positive: mixed concrete + instantiable union constraint in mapped type exposes concrete keys.
	{
		res := _b2_check(`
			class Widget<P> {
				readonly anchorRef: string = "";
				getMapped(m: { [K in "anchorRef" | keyof P]: number }): number {
					return m.anchorRef;
				}
			}
		`, _b2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_b2_expect_ok(t, &res, "mapped_mixed_concrete_instantiable_union")
	}

	// Positive: generic indexed access on concrete-key mapped types (`correlatedUnions` + `Required<Foo>[T]`).
	{
		res := _b2_check(`
			type TypeMap = { text: string; num: number };
			type Key = keyof TypeMap;
			type Handlers = { [K in Key]: (v: TypeMap[K]) => void };
			function dispatch<K extends Key>(handlers: Handlers, k: K, v: TypeMap[K]) {
				handlers[k](v);
			}

			interface Foo { bar?: string; }
			type Req<T> = { [P in keyof T]-?: T[P] };
			declare function takeStr(s: string): void;
			function useRequired<T extends keyof Foo>(prop: T, f: Req<Foo>) {
				takeStr(f[prop]);
			}
		`, _b2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_b2_expect_ok(t, &res, "mapped_generic_indexed_access_correlated")
	}
}

// =============================================================================
// 3. Conditional Types: `any` Distribution, Substitution Constraints & Depth Cap
// =============================================================================

@(test)
test_b2_conditional_types_any_substitution_and_depth :: proc(t: ^testing.T) {
	// Positive: `any extends any ? T : F` and `any extends unknown ? T : F` evaluate strictly to `T`.
	{
		res := _b2_check(`
			type CheckAny<T> = T extends any ? string : number;
			type CheckUnknown<T> = T extends unknown ? string : number;
			const a: CheckAny<any> = "ok";
			const b: CheckUnknown<any> = "ok";
		`, _b2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_b2_expect_ok(t, &res, "conditional_any_extends_top")
	}

	// Negative: `CheckAny<any>` must NOT include the false branch (`number`).
	{
		res := _b2_check(`
			type CheckAny<T> = T extends any ? string : number;
			const bad: CheckAny<any> = 42;
		`, _b2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_b2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "conditional_any_excludes_false")
	}

	// Positive: discriminated union conditional preserves concrete object base types in Substitution constraints.
	{
		res := _b2_check(`
			type O0 = { name: "0"; children: BigUnion[] };
			type O1 = { name: "1"; children: BigUnion[] };
			type BigUnion = O0 | O1;
			type Discriminate<A, V> = A extends { name: V } ? A : never;
			type WithName<B extends BigUnion["name"]> = Discriminate<BigUnion, B>;
			type AssertExtends<T extends BigUnion> = T;
			type Check<C extends BigUnion["name"]> = AssertExtends<WithName<C>>;
		`, _b2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_b2_expect_ok(t, &res, "conditional_discriminated_substitution_base")
	}

	// Negative: non-terminating tail-recursive conditional type reports excessively deep instantiation.
	{
		res := _b2_check(`
			type Deep<T> = T extends { next: infer U } ? Deep<U> : T;
			interface Loop { next: Loop; }
			type Boom = Deep<Loop>;
		`, _b2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_b2_expect_code(t, &res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT, "conditional_tail_recursion_cap")
	}
}

// =============================================================================
// 4. Circular Type Arguments (TS4109) vs Valid Recursive Aliases
// =============================================================================

@(test)
test_b2_circular_type_args_and_valid_recursion :: proc(t: ^testing.T) {
	// Negative: circular interface type arguments via indexed access (`TS4109`).
	{
		res := _b2_check(`
			interface Mx<T, K> { p1: T; p2: K; }
			type Mxs = Mx<"list", Mxs["p1"]>;
		`, _b2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_b2_expect_code(t, &res, diag.DIAG_T_CIRCULAR_TYPE, "circular_type_args_indexed")
	}

	// Negative: circular interface type arguments via conditional check (`TS4109`).
	{
		res := _b2_check(`
			interface Box<T extends number> { value: T; }
			type X = Box<X extends {} ? number : number>;
		`, _b2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_b2_expect_code(t, &res, diag.DIAG_T_CIRCULAR_TYPE, "circular_type_args_conditional")
	}

	// Positive: valid non-circular recursive generic interface reference and circular mapped constraint.
	{
		res := _b2_check(`
			interface Box<T> { value: T; }
			type Tree = Box<Tree>;
			type CircularMapped<T extends CircularMapped<T>> = { [K in keyof T]: T[K] };
		`, _b2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_b2_expect_ok(t, &res, "valid_recursive_box_and_mapped")
	}
}

// =============================================================================
// 5. Optional Tuple Identity & Overloaded Class Constructors
// =============================================================================

@(test)
test_b2_optional_tuple_identity_and_overloaded_ctors :: proc(t: ^testing.T) {
	// Positive: optional tuple element matches explicit `| undefined` in identity checks under non-exact optional mode.
	{
		res := _b2_check(`
			declare function same<T>(a: T, b: T): T;
			declare const t1: [number, string?];
			declare const t2: [number, (string | undefined)?];
			const ok = same(t1, t2);
		`, _b2_strict_cfg(exact_optional = false))
		defer check_memory_result_destroy(&res)
		_b2_expect_ok(t, &res, "optional_tuple_identity")
	}

	// Positive: overloaded class constructor excludes implementation body from overload resolution.
	{
		res := _b2_check(`
			class Builder<T> {
				constructor(init: T, fn: (x: T) => void);
				constructor(init: any, fn: any) {}
			}
			const b = new Builder(42, (x) => { const n: number = x; return n; });
		`, _b2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_b2_expect_ok(t, &res, "overloaded_ctor_excludes_impl")
	}

	// Negative: overloaded constructor still rejects incompatible callback parameter type.
	{
		res := _b2_check(`
			class Builder<T> {
				constructor(init: T, fn: (x: T) => void);
				constructor(init: any, fn: any) {}
			}
			const b = new Builder(42, (x: string) => x.length);
		`, _b2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_b2_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE, "overloaded_ctor_rejects_bad_cb")
	}
}

// =============================================================================
// 6. Bidirectional Inference: Nested Generic Bounds, Branded Aliases & Fresh Literals
// =============================================================================

@(test)
test_b2_inference_nested_generics_brands_and_literals :: proc(t: ^testing.T) {
	// Positive + Negative: generic method's type-parameter constraint referencing an outer free
	// type variable (`TActors`) is instantiated so valid actor names pass and invalid names fail.
	{
		res := _b2_check(`
			type Values<T> = T[keyof T];
			interface ActorLogic { run: () => void; }
			interface ProvidedActor { src: string; logic: ActorLogic; }
			interface ActionFn<TActor extends ProvidedActor> { (): void; _out?: TActor; }
			interface MachineConfig<TActor extends ProvidedActor> { entry?: ActionFn<TActor>; }
			declare function assign<TActor extends ProvidedActor>(
				fn: (spawn: (actor: TActor["src"]) => void) => {},
			): ActionFn<TActor>;
			type ToProvided<TActors extends { [k: string]: ActorLogic }> = Values<{
				[K in keyof TActors & string]: { src: K; logic: TActors[K] };
			}>;
			declare function setup<TActors extends { [k: string]: ActorLogic }>(impl: {
				actors: { [K in keyof TActors]: TActors[K] };
			}): {
				createMachine: <const TConfig extends MachineConfig<ToProvided<TActors>>>(
					config: TConfig,
				) => void;
			};
			declare const counterLogic: ActorLogic;
			setup({ actors: { counter: counterLogic } }).createMachine({
				entry: assign((spawn) => {
					spawn("counter");
					return {};
				}),
			});
		`, _b2_strict_cfg(exact_optional = true))
		defer check_memory_result_destroy(&res)
		_b2_expect_ok(t, &res, "nested_generic_constraint_inst_ok")
	}

	{
		res := _b2_check(`
			type Values<T> = T[keyof T];
			interface ActorLogic { run: () => void; }
			interface ProvidedActor { src: string; logic: ActorLogic; }
			interface ActionFn<TActor extends ProvidedActor> { (): void; _out?: TActor; }
			interface MachineConfig<TActor extends ProvidedActor> { entry?: ActionFn<TActor>; }
			declare function assign<TActor extends ProvidedActor>(
				fn: (spawn: (actor: TActor["src"]) => void) => {},
			): ActionFn<TActor>;
			type ToProvided<TActors extends { [k: string]: ActorLogic }> = Values<{
				[K in keyof TActors & string]: { src: K; logic: TActors[K] };
			}>;
			declare function setup<TActors extends { [k: string]: ActorLogic }>(impl: {
				actors: { [K in keyof TActors]: TActors[K] };
			}): {
				createMachine: <const TConfig extends MachineConfig<ToProvided<TActors>>>(
					config: TConfig,
				) => void;
			};
			declare const counterLogic: ActorLogic;
			setup({ actors: { counter: counterLogic } }).createMachine({
				entry: assign((spawn) => {
					spawn("alarm");
					return {};
				}),
			});
		`, _b2_strict_cfg(exact_optional = true))
		defer check_memory_result_destroy(&res)
		_b2_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE, "nested_generic_constraint_inst_err")
	}

	// Positive: phantom/branded intersection type alias (`ActionType<P> = string & { _brand?: P & never }`)
	// still infers `P` from matching alias arguments so sibling callbacks are contextually typed.
	{
		res := _b2_check(`
			type ActionType<P> = string & { attachPayloadTypeHack?: P & never };
			type Handler<S, P> = P extends void ? (state: S) => S : (state: S, payload: P) => S;
			interface ActionHandler<S, P> { actionType: ActionType<P>; handler: Handler<S, P>; }
			declare function handler<S, P>(actionType: ActionType<P>, h: Handler<S, P>): ActionHandler<S, P>;
			declare function createReducer<S>(initial: S, ...handlers: ActionHandler<S, any>[]): void;
			interface AppState { count: number; }
			declare const defaultState: AppState;
			declare const NUM_ACT: ActionType<number>;
			declare const VOID_ACT: ActionType<void>;
			createReducer(
				defaultState,
				handler(NUM_ACT, (state, payload) => {
					const n: number = payload;
					void n;
					return state;
				}),
				handler(VOID_ACT, (state) => state),
			);
		`, _b2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_b2_expect_ok(t, &res, "phantom_brand_alias_inference")
	}

	// Negative: non-strict mutually-assignable fresh object literals keep leftmost candidate (`{ x: number[] }`).
	{
		res := _b2_check(`
			function pickFirst<T>(x: T, _y: T): T { return x; }
			pickFirst({ x: [1] }, { x: [null] }).x[0] = "";
		`, _b2_non_strict_cfg())
		defer check_memory_result_destroy(&res)
		_b2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "fresh_literal_leftmost_candidate")
	}

	// Negative: heterogeneous primitive literals do not merge into a union when contextualizing an expression-bodied arrow.
	{
		res := _b2_check(`
			declare function f<T>(a: T, b: T, fn: (x: T) => number): void;
			f("", 1, x => x.toFixed());
		`, _b2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_b2_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST, "heterogeneous_lits_expr_arrow")
	}

	// Positive: higher-order generic function argument instantiation (`map(identity)`).
	{
		res := _b2_check(`
			function identity<T>(x: T): T { return x; }
			declare function mapArr<T, U>(xs: T[], fn: (x: T) => U): U[];
			const out: number[] = mapArr([1, 2, 3], identity);
		`, _b2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_b2_expect_ok(t, &res, "higher_order_generic_fn_inst")
	}
}
