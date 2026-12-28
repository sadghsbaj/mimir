package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

// =============================================================================
// Shared JSX Test Prelude & Helpers
// =============================================================================

@(private = "file")
_MINI_JSX_DTS :: `
declare namespace JSX {
	interface Element {
		__jsxBrand: true;
	}
	interface ElementClass {
		render(): JSX.Element | null;
	}
	interface ElementAttributesProperty {
		props: {};
	}
	interface ElementChildrenAttribute {
		children: {};
	}
	interface IntrinsicAttributes {
		key?: string | number;
	}
	interface IntrinsicClassAttributes<T> {
		ref?: (instance: T | null) => void;
	}
	interface IntrinsicElements {
		div: {
			key?: string | number;
			id?: string;
			className?: string;
			onClick?: (e: { target: string; preventDefault(): void }) => void;
			children?: any;
		};
		span: {
			id?: string;
			children?: any;
		};
		input: {
			type?: "text" | "number" | "checkbox";
			disabled?: boolean;
			value?: string;
		};
		empty: {};
	}
}
`

@(private = "file")
_jsx_cfg :: proc(mode: tsconfig.Jsx_Mode = .Preserve) -> program.Load_Config {
	cfg := program.default_load_config()
	cfg.options.jsx = mode
	cfg.options.present += {.Jsx}
	return cfg
}

@(private = "file")
_check_tsx :: proc(
	src: string,
	prelude: string = _MINI_JSX_DTS,
	cfg: program.Load_Config = {},
) -> Check_Memory_Result {
	use_cfg := cfg
	if use_cfg.options.present == {} && !use_cfg.use_builtin_prelude {
		use_cfg = _jsx_cfg(.Preserve)
	}
	if len(prelude) > 0 {
		files := [2]program.Memory_File{
			{path = "/app/jsx.d.ts", content = prelude},
			{path = "/app/main.tsx", content = src},
		}
		roots := [2]string{"/app/jsx.d.ts", "/app/main.tsx"}
		return check_memory_files(files[:], roots[:], use_cfg)
	}
	files := [1]program.Memory_File{{path = "/app/main.tsx", content = src}}
	roots := [1]string{"/app/main.tsx"}
	return check_memory_files(files[:], roots[:], use_cfg)
}

@(private = "file")
_jsx_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_jsx_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, loc := #caller_location) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("unexpected diag: code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors", loc = loc)
}

@(private = "file")
_jsx_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, loc := #caller_location) {
	if !_jsx_has_code(res, code) {
		log.errorf("expected diag code %v, got %d diagnostics:", code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found)
		}
	}
	testing.expect(t, _jsx_has_code(res, code), "expected diagnostic code", loc = loc)
}

// =============================================================================
// 1. Intrinsic Elements, Excess Properties, Hyphenated Exemptions & Type Args
// =============================================================================

@(test)
test_jsx_intrinsic_elements_and_excess_props :: proc(t: ^testing.T) {
	// Valid intrinsic elements, boolean shorthand, string literals, contextual callback, data-*/aria-* exemption, key.
	{
		res := _check_tsx(`
			const a: JSX.Element = <div id="root" className="box" key={1} data-test-id="123" aria-label="main" onClick={(e) => {
				const s: string = e.target;
				e.preventDefault();
			}}>
				<input type="checkbox" disabled />
				<empty data-ok="yes" />
			</div>;
		`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_ok(t, &res)
	}

	// Unknown intrinsic tag -> DIAG_T_JSX_UNKNOWN_INTRINSIC.
	{
		res := _check_tsx(`const x = <foobar />;`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_JSX_UNKNOWN_INTRINSIC)
	}

	// Wrong attribute type on intrinsic tag -> DIAG_T_TYPE_NOT_ASSIGNABLE.
	{
		res := _check_tsx(`const x = <input type="invalid" />;`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Excess property on intrinsic element -> error (including on empty `{}` target `<empty foo="bar" />`!).
	{
		res := _check_tsx(`const x = <empty foo="bar" />;`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_EXCESS_PROPERTY)
	}

	// Type arguments on intrinsic element -> DIAG_T_JSX_NO_TYPE_ARGS_ON_INTRINSIC.
	{
		res := _check_tsx(`const x = <div<string> />;`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_JSX_NO_TYPE_ARGS_ON_INTRINSIC)
	}

	// String-literal tag variable (`const Tag: "input" = "input"`) checks against IntrinsicElements["input"].
	{
		res_ok := _check_tsx(`
			const Tag: "input" = "input";
			const x = <Tag type="text" disabled />;
		`)
		defer check_memory_result_destroy(&res_ok)
		_jsx_expect_ok(t, &res_ok)

		res_bad := _check_tsx(`
			const Tag: "input" = "input";
			const x = <Tag type="nope" />;
		`)
		defer check_memory_result_destroy(&res_bad)
		_jsx_expect_code(t, &res_bad, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 2. Function Components, Props, Contextual Typing & Return Bounds
// =============================================================================

@(test)
test_jsx_function_components :: proc(t: ^testing.T) {
	// Required/optional props, 0-arg component, contextual callback typing, returning JSX.Element | null.
	{
		res := _check_tsx(`
			interface ButtonProps {
				label: string;
				disabled?: boolean;
				onPress?: (count: number) => void;
			}
			function Button(props: ButtonProps): JSX.Element | null {
				return props.disabled ? null : <div>{props.label}</div>;
			}
			function EmptyComp(): JSX.Element {
				return <div />;
			}
			const a = <Button label="Save" key="btn-1" onPress={(n) => {
				const fixed: string = n.toFixed(2);
			}} />;
			const b = <EmptyComp />;
		`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_ok(t, &res)
	}

	// Missing required prop -> error.
	{
		res := _check_tsx(`
			function Card(props: { title: string; count: number }): JSX.Element {
				return <div />;
			}
			const c = <Card title="hi" />;
		`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Excess prop on 0-arg component -> error (target `{}` checks excess on Jsx_Attributes).
	{
		res := _check_tsx(`
			function EmptyComp(): JSX.Element { return <div />; }
			const c = <EmptyComp unknown={1} />;
		`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_EXCESS_PROPERTY)
	}

	// Non-callable/non-constructable component -> DIAG_T_JSX_INVALID_COMPONENT.
	{
		res := _check_tsx(`
			const NotAComp = 42;
			const c = <NotAComp />;
		`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_JSX_INVALID_COMPONENT)
	}

	// Function component returning wrong type (`number` not assignable to `JSX.Element | null`).
	{
		res := _check_tsx(`
			function BadComp(): number { return 123; }
			const c = <BadComp />;
		`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_JSX_RETURN_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 3. Generic JSX Components (Explicit & Inferred Type Arguments)
// =============================================================================

@(test)
test_jsx_generic_components :: proc(t: ^testing.T) {
	// Explicit generic type args + inferred generic type args with contextually typed callback!
	{
		res := _check_tsx(`
			interface User { name: string; age: number }
			function List<T>(props: { items: T[]; renderItem: (item: T) => JSX.Element }): JSX.Element {
				return <div />;
			}
			const users: User[] = [{ name: "Ada", age: 36 }];

			// Explicit <List<User> ... />
			const a = <List<User> items={users} renderItem={(u) => <span>{u.name}</span>} />;

			// Inferred T = number from items={[1, 2]} -> renderItem param x is inferred as number!
			const b = <List items={[1, 2]} renderItem={(x) => <span>{x.toFixed(1)}</span>} />;
		`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_ok(t, &res)
	}

	// Wrong callback usage on inferred generic JSX component -> property does not exist on `number`!
	{
		res := _check_tsx(`
			function List<T>(props: { items: T[]; renderItem: (item: T) => JSX.Element }): JSX.Element {
				return <div />;
			}
			const bad = <List items={[1, 2]} renderItem={(x) => <span>{x.toUpperCase()}</span>} />;
		`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}

	// Explicit type argument mismatch with prop value -> error.
	{
		res := _check_tsx(`
			function Box<T>(props: { value: T }): JSX.Element { return <div />; }
			const bad = <Box<string> value={42} />;
		`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 4. Class Components, IntrinsicClassAttributes, LibraryManagedAttributes, ElementType
// =============================================================================

@(test)
test_jsx_class_components_lma_and_element_type :: proc(t: ^testing.T) {
	// Class component using ElementAttributesProperty (`props`), ElementClass (`render()`), IntrinsicClassAttributes (`ref`).
	{
		res := _check_tsx(`
			class Counter {
				props: { start: number; step?: number };
				constructor(props: { start: number; step?: number }) {
					this.props = props;
				}
				render(): JSX.Element {
					return <div>{this.props.start}</div>;
				}
			}
			const ok = <Counter start={0} key="c1" ref={(inst) => {
				if (inst !== null) {
					const s: number = inst.props.start;
				}
			}} />;
		`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_ok(t, &res)
	}

	// Class component missing `render()` -> not assignable to `JSX.ElementClass`.
	{
		res := _check_tsx(`
			class NotElementClass {
				props: { x: number };
				constructor(props: { x: number }) { this.props = props; }
			}
			const bad = <NotElementClass x={1} />;
		`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_JSX_RETURN_TYPE_NOT_ASSIGNABLE)
	}

	// `JSX.LibraryManagedAttributes` making `defaultProps` optional!
	{
		lma_prelude := `
			declare namespace JSX {
				interface Element { __jsx: true }
				interface IntrinsicElements { div: {} }
				type LibraryManagedAttributes<C, P> =
					C extends { defaultProps: infer D }
						? Omit<P, keyof D> & Partial<D>
						: P;
			}
		`
		res := _check_tsx(`
			interface Props { title: string; count: number }
			declare const Widget: ((props: Props) => JSX.Element) & { defaultProps: { count: number } };
			// count is optional thanks to LibraryManagedAttributes!
			const ok = <Widget title="hello" />;
		`, lma_prelude)
		defer check_memory_result_destroy(&res)
		_jsx_expect_ok(t, &res)

		// And omitting required non-default prop `title` still fails!
		res_bad := _check_tsx(`
			interface Props { title: string; count: number }
			declare const Widget: ((props: Props) => JSX.Element) & { defaultProps: { count: number } };
			const bad = <Widget count={2} />;
		`, lma_prelude)
		defer check_memory_result_destroy(&res_bad)
		_jsx_expect_code(t, &res_bad, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// TS 5.1+ `JSX.ElementType` allowing async server components returning `Promise<JSX.Element>`!
	{
		ts51_prelude := `
			declare namespace JSX {
				interface Element { __jsx: true }
				interface IntrinsicElements { div: {} }
				type ElementType =
					| keyof IntrinsicElements
					| ((props: any) => JSX.Element | Promise<JSX.Element>);
			}
		`
		res_ok := _check_tsx(`
			async function AsyncComp(props: { id: number }): Promise<JSX.Element> {
				return <div />;
			}
			const ok = <AsyncComp id={1} />;
		`, ts51_prelude)
		defer check_memory_result_destroy(&res_ok)
		_jsx_expect_ok(t, &res_ok)

		res_bad := _check_tsx(`
			function BadComp(): number { return 1; }
			const bad = <BadComp />;
		`, ts51_prelude)
		defer check_memory_result_destroy(&res_bad)
		_jsx_expect_code(t, &res_bad, diag.DIAG_T_JSX_RETURN_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 5. Spread Attributes, Duplicate Attributes & Children Checking
// =============================================================================

@(test)
test_jsx_spread_duplicate_attrs_and_children :: proc(t: ^testing.T) {
	// Spread attributes: valid spread + explicit override + non-object spread error.
	{
		res_ok := _check_tsx(`
			function Card(props: { title: string; count: number }): JSX.Element { return <div />; }
			const base = { title: "A", count: 1 };
			const ok1 = <Card {...base} />;
			const ok2 = <Card {...base} count={2} />;
		`)
		defer check_memory_result_destroy(&res_ok)
		_jsx_expect_ok(t, &res_ok)

		res_missing := _check_tsx(`
			function Card(props: { title: string; count: number }): JSX.Element { return <div />; }
			const partial = { title: "A" };
			const bad = <Card {...partial} />;
		`)
		defer check_memory_result_destroy(&res_missing)
		_jsx_expect_code(t, &res_missing, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)

		res_spread_prim := _check_tsx(`
			function Card(props: { title?: string }): JSX.Element { return <div />; }
			const n = 123;
			const bad = <Card {...n} />;
		`)
		defer check_memory_result_destroy(&res_spread_prim)
		_jsx_expect_code(t, &res_spread_prim, diag.DIAG_T_SPREAD_TYPE)
	}

	// Duplicate attribute error -> DIAG_T_JSX_DUPLICATE_ATTR.
	{
		res := _check_tsx(`const x = <div id="a" id="b" />;`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_JSX_DUPLICATE_ATTR)
	}

	// Children: trivia whitespace ignored, single child, multiple children, render-prop contextual typing!
	{
		res := _check_tsx(`
			function OnlyNum(props: { children: number }): JSX.Element { return <div />; }
			function RenderProp(props: { children: (n: number) => JSX.Element }): JSX.Element { return <div />; }
			function Pair(props: { children: [string, number] }): JSX.Element { return <div />; }

			// Newline trivia whitespace around {42} is ignored -> single child of type number!
			const ok1 = <OnlyNum>
				{/* comment */}
				{42}
			</OnlyNum>;

			// Contextual typing of render-prop child function!
			const ok2 = <RenderProp>{(n) => <span>{n.toFixed(2)}</span>}</RenderProp>;

			// Multiple children matching tuple [string, number]!
			const ok3 = <Pair>hello{99}</Pair>;
		`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_ok(t, &res)
	}

	// Single-line space WITHOUT newline is significant text (string), not trivia -> fails OnlyNum!
	{
		res := _check_tsx(`
			function OnlyNum(props: { children: number }): JSX.Element { return <div />; }
			const bad = <OnlyNum> </OnlyNum>;
		`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// `children` specified in both attribute and body -> DIAG_T_JSX_CHILDREN_SPECIFIED_TWICE.
	{
		res := _check_tsx(`const x = <div children="a">b</div>;`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_JSX_CHILDREN_SPECIFIED_TWICE)
	}

	// Spread child must be an array type -> DIAG_T_JSX_SPREAD_CHILD_NOT_ARRAY.
	{
		res := _check_tsx(`
			const notArr = 42;
			const x = <div>{...notArr}</div>;
		`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_JSX_SPREAD_CHILD_NOT_ARRAY)
	}
}

// =============================================================================
// 6. Fragments, CFA Narrowing, Compiler Flag Checks & Automatic `jsx-runtime`
// =============================================================================

@(test)
test_jsx_fragments_cfa_flags_and_import_source :: proc(t: ^testing.T) {
	// Fragments + CFA narrowing inside JSX expressions (`{user && <Profile name={user.name} />}`).
	{
		res := _check_tsx(`
			function Profile(props: { name: string }): JSX.Element { return <div>{props.name}</div>; }
			function View(user: { name: string } | null, count: number | null): JSX.Element {
				return (
					<>
						{user && <Profile name={user.name} />}
						<div id={count !== null ? count.toFixed() : "none"} />
					</>
				);
			}
		`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_ok(t, &res)
	}

	// `--jsx: None` -> DIAG_T_JSX_REQUIRES_FLAG.
	{
		cfg := _jsx_cfg(.None)
		res := _check_tsx(`const x = <div />;`, _MINI_JSX_DTS, cfg)
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_JSX_REQUIRES_FLAG)
	}

	// Missing `JSX.Element` under `noImplicitAny: true` -> DIAG_T_JSX_MISSING_ELEMENT_TYPE.
	{
		res := _check_tsx(`const x = <div />;`, "")
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_JSX_MISSING_ELEMENT_TYPE)
	}

	// Classic `.React` mode with `jsxFactory` but without `jsxFragmentFactory` on fragment -> DIAG_T_JSX_FRAGMENT_NO_FACTORY.
	{
		cfg := _jsx_cfg(.React)
		cfg.options.jsx_factory = "h"
		cfg.options.present += {.Jsx_Factory}
		res := _check_tsx(`const x = <><div /></>;`, _MINI_JSX_DTS, cfg)
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_JSX_FRAGMENT_NO_FACTORY)
	}

	// Automatic `jsx-runtime` resolution via `jsxImportSource` (custom Astro/Hono/Preact-style runtime!).
	{
		cfg := _jsx_cfg(.React_JSX)
		cfg.options.jsx_import_source = "my-ui"
		cfg.options.present += {.Jsx_Import_Source}
		files := [2]program.Memory_File{
			{
				path = "/app/node_modules/my-ui/jsx-runtime.d.ts",
				content = `
					export namespace JSX {
						export interface Element { __myUiNode: true }
						export interface IntrinsicElements {
							panel: { heading: string };
						}
					}
				`,
			},
			{
				path = "/app/main.tsx",
				content = `
					const ok = <panel heading="Welcome" />;
					const bad = <panel heading={123} />;
				`,
			},
		}
		roots := [1]string{"/app/main.tsx"}
		res := check_memory_files(files[:], roots[:], cfg)
		defer check_memory_result_destroy(&res)
		// `ok` succeeds via `my-ui/jsx-runtime`, `bad` fails because `123` is not `string`!
		_jsx_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
		testing.expect(t, !_jsx_has_code(&res, diag.DIAG_T_JSX_UNKNOWN_INTRINSIC), "panel must resolve from my-ui/jsx-runtime")
		testing.expect(t, !_jsx_has_code(&res, diag.DIAG_T_JSX_MISSING_ELEMENT_TYPE), "JSX.Element must resolve from my-ui/jsx-runtime")
	}

	// Per-file `@jsxImportSource` pragma overriding compiler options!
	{
		cfg := _jsx_cfg(.Preserve)
		files := [2]program.Memory_File{
			{
				path = "/app/node_modules/custom-jsx/jsx-runtime.d.ts",
				content = `
					export namespace JSX {
						export interface Element { __custom: true }
						export interface IntrinsicElements {
							widget: { size: number };
						}
					}
				`,
			},
			{
				path = "/app/main.tsx",
				content = `/** @jsxImportSource custom-jsx */
					const ok = <widget size={10} />;
				`,
			},
		}
		roots := [1]string{"/app/main.tsx"}
		res := check_memory_files(files[:], roots[:], cfg)
		defer check_memory_result_destroy(&res)
		_jsx_expect_ok(t, &res)
	}

	// Ambient `declare module "<jsxImportSource>/jsx-runtime"` (no physical node_modules file)
	// resolves `JSX.Element` and `JSX.IntrinsicElements` cleanly under `jsx: "react-jsx"`.
	{
		cfg := _jsx_cfg(.React_JSX)
		cfg.options.jsx_import_source = "mini-jsx"
		cfg.options.present += {.Jsx_Import_Source}
		files_ok := [2]program.Memory_File{
			{
				path = "/app/jsx-runtime.d.ts",
				content = `
					declare module 'mini-jsx/jsx-runtime' {
						export namespace JSX {
							interface Element { kind: 'el'; }
							interface IntrinsicElements {
								button: { disabled?: boolean; children?: unknown };
							}
						}
					}
				`,
			},
			{
				path = "/app/Button.tsx",
				content = `
					interface BtnProps { title: string; disabled?: boolean; }
					function Btn(p: BtnProps) {
						return <button disabled={p.disabled}>{p.title}</button>;
					}
					export const view = <Btn title="Save" disabled={false} />;
				`,
			},
		}
		roots := [2]string{"/app/jsx-runtime.d.ts", "/app/Button.tsx"}
		res_ok := check_memory_files(files_ok[:], roots[:], cfg)
		defer check_memory_result_destroy(&res_ok)
		_jsx_expect_ok(t, &res_ok)

		files_bad := [2]program.Memory_File{
			files_ok[0],
			{
				path = "/app/Button.tsx",
				content = `
					interface BtnProps { title: string; disabled?: boolean; }
					function Btn(p: BtnProps) {
						return <button disabled={p.disabled}>{p.title}</button>;
					}
					export const bad = <Btn title={123} />;
				`,
			},
		}
		res_bad := check_memory_files(files_bad[:], roots[:], cfg)
		defer check_memory_result_destroy(&res_bad)
		_jsx_expect_code(t, &res_bad, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
		testing.expect(t, !_jsx_has_code(&res_bad, diag.DIAG_T_JSX_MISSING_ELEMENT_TYPE), "ambient jsx-runtime must resolve JSX.Element")
	}

	// Physical `jsx-runtime.d.ts` re-exporting `JSX` via `export *` + Astro-style `jsx: "preserve"` + `jsxImportSource`.
	{
		cfg := _jsx_cfg(.Preserve)
		cfg.options.jsx_import_source = "astro-react"
		cfg.options.present += {.Jsx_Import_Source}
		files := [3]program.Memory_File{
			{
				path = "/app/node_modules/astro-react/jsx-impl.d.ts",
				content = `
					export namespace JSX {
						export interface Element { __astroReactEl: true; }
						export interface IntrinsicElements {
							section: { className?: string; children?: unknown };
						}
					}
				`,
			},
			{
				path = "/app/node_modules/astro-react/jsx-runtime.d.ts",
				content = `export * from "./jsx-impl";`,
			},
			{
				path = "/app/StatusWidget.tsx",
				content = `
					export function StatusWidget(props: { status: string }) {
						return <section className="status">{props.status}</section>;
					}
					export const el = <StatusWidget status="ok" />;
				`,
			},
		}
		roots := [1]string{"/app/StatusWidget.tsx"}
		res := check_memory_files(files[:], roots[:], cfg)
		defer check_memory_result_destroy(&res)
		_jsx_expect_ok(t, &res)
	}
}

@(test)
test_jsx_generic_spread_attributes :: proc(t: ^testing.T) {
	// 1. Generic HOC with `ComponentType<P>` (union of FunctionComponent | ComponentClass) and `<Comp {...props} />`.
	{
		res := _check_tsx(`
			type ReactElement = JSX.Element;
			interface ComponentClass<P = {}> {
				new (props: P): { props: P; render(): ReactElement | null };
			}
			interface FunctionComponent<P = {}> {
				(props: P): ReactElement | null;
			}
			type ComponentType<P = {}> = ComponentClass<P> | FunctionComponent<P>;

			export function WithTracing<P extends object>(
				Comp: ComponentType<P>,
			): (props: P) => ReactElement {
				function Traced(props: P): ReactElement {
					return <Comp {...props} />;
				}
				return Traced;
			}

			export function WithKey<P extends object>(
				Comp: FunctionComponent<P>,
			): (props: P) => ReactElement {
				return (props: P) => <Comp {...props} key="traced" />;
			}
		`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_ok(t, &res)
	}

	// 2. Mixed generic spread + explicit attributes (`<Comp {...props} extra={1} />`) and constrained `P extends BaseProps`.
	{
		res := _check_tsx(`
			type ReactElement = JSX.Element;
			type ComponentType<P = {}> = (props: P) => ReactElement;

			interface BaseProps {
				id: string;
				disabled?: boolean;
			}

			export function WithExtra<P extends object>(
				Comp: ComponentType<P & { extra: number }>,
			): (props: P) => ReactElement {
				return (props: P) => <Comp {...props} extra={1} />;
			}

			export function WithBase<P extends BaseProps>(
				Comp: ComponentType<P>,
				BaseComp: ComponentType<BaseProps>,
			): (props: P) => ReactElement {
				return (props: P) => {
					const a = <Comp {...props} />;
					const b = <BaseComp {...props} />;
					const c = <BaseComp {...props} disabled />;
					void a;
					void b;
					return c;
				};
			}

			interface BtnProps {
				title: string;
				disabled?: boolean;
			}
			function Btn(p: BtnProps) {
				return <input disabled={p.disabled} value={p.title} />;
			}
			export function RenderBtn(p: { title: string; disabled: string }) {
				return <Btn {...p} disabled />;
			}
		`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_ok(t, &res)
	}

	// 3. Negative: unrelated generic type parameter `Q` spread into `ComponentType<P>` MUST emit T3131.
	{
		res := _check_tsx(`
			type ComponentType<P = {}> = (props: P) => JSX.Element;

			export function BadForward<P extends object, Q extends object>(
				Comp: ComponentType<P>,
				badProps: Q,
			): JSX.Element {
				return <Comp {...badProps} />;
			}
		`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// 4. Negative: constrained generic `P extends { id: number }` into `ComponentType<{ id: string }>` MUST emit T3131.
	{
		res := _check_tsx(`
			type ComponentType<P = {}> = (props: P) => JSX.Element;

			export function BadConstrained<P extends { id: number }>(
				Comp: ComponentType<{ id: string }>,
				props: P,
			): JSX.Element {
				return <Comp {...props} />;
			}
		`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// 5. Negative: missing extra prop when spreading `P` into `ComponentType<P & { extra: number }>` MUST emit T3131.
	{
		res := _check_tsx(`
			type ComponentType<P = {}> = (props: P) => JSX.Element;

			export function MissingExtra<P extends object>(
				Comp: ComponentType<P & { extra: number }>,
				props: P,
			): JSX.Element {
				return <Comp {...props} />;
			}
		`)
		defer check_memory_result_destroy(&res)
		_jsx_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}
