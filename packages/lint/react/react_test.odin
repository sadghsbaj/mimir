#+vet explicit-allocators
package lint_react

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import lint_core "mimir_lint:core"

@(private = "file")
_make_tsx_desc :: proc() -> source.Source_Descriptor {
	d := source.descriptor_ts(.Module)
	d.host = .JSX
	d.features += {.JSX}
	return d
}

@(private = "file")
_lint_tsx :: proc(
	t: ^testing.T,
	src: string,
	cfg: ^lint_core.Rule_Config = nil,
	scratch: ^arena.Arena = nil,
) -> diag.Diag_Bag {
	bag: diag.Diag_Bag
	err := diag.bag_init(&bag, {unlimited = true}, context.allocator)
	testing.expect_value(t, err, mem.Allocator_Error.None)
	desc := _make_tsx_desc()
	sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "Test.tsx", src, desc)
	lint_source(src, desc, &sf, React_Lint_Options{rules = cfg, is_ts = true, is_jsx = true}, &bag, scratch, context.allocator)
	return bag
}

@(private = "file")
_lint_ts :: proc(
	t: ^testing.T,
	src: string,
	cfg: ^lint_core.Rule_Config = nil,
	scratch: ^arena.Arena = nil,
) -> diag.Diag_Bag {
	bag: diag.Diag_Bag
	err := diag.bag_init(&bag, {unlimited = true}, context.allocator)
	testing.expect_value(t, err, mem.Allocator_Error.None)
	desc := source.descriptor_ts(.Module)
	sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "test.ts", src, desc)
	lint_source(src, desc, &sf, React_Lint_Options{rules = cfg, is_ts = true, is_jsx = false}, &bag, scratch, context.allocator)
	return bag
}

@(private = "file")
_only_rule_cfg :: proc(id: lint_core.Rule_Id) -> lint_core.Rule_Config {
	cfg: lint_core.Rule_Config
	for r in lint_core.Rule_Id {
		cfg.severities[r] = .Off
	}
	cfg.severities[id] = lint_core.ALL_RULES[id].default_severity
	return cfg
}

@(private = "file")
_count_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code) -> int {
	n := 0
	for &d in bag.items {
		if d.code == code {
			n += 1
		}
	}
	return n
}

@(private = "file")
_parse_and_classify :: proc(
	t: ^testing.T,
	src: string,
	is_jsx: bool,
	cfg: ^lint_core.Rule_Config = nil,
) -> React_Run_Mode {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {mode = .Growing_VM}), nil)
	defer arena.destroy(&a)

	desc := _make_tsx_desc() if is_jsx else source.descriptor_ts(.Module)
	sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "file.tsx" if is_jsx else "file.ts", src, desc)
	res := parser.parse(&a, &sf, nil, {skip_module_record = true})
	testing.expect(t, res.program != nil)

	// Prove zero heap allocation inside classify_program via panic_allocator.
	prev := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev

	return classify_program(res.program, is_jsx, cfg)
}

// ============================================================================
// 1. Zero-Overhead Gating (`classify_program`)
// ============================================================================

@(test)
test_classify_program_gating_zero_alloc :: proc(t: ^testing.T) {
	// Plain TS utility with app.use() -> ZERO React modes.
	testing.expect_value(t, _parse_and_classify(t, "export function setup(app: any) { app.use(mw); }", false), React_Run_Mode{})

	// Plain TS with no Call_Expr -> ZERO React modes.
	testing.expect_value(t, _parse_and_classify(t, "export const x = 42;", false), React_Run_Mode{})

	// VueUse composable in .ts -> blocked by @vueuse/* other-framework import!
	testing.expect_value(
		t,
		_parse_and_classify(t, `import { useStorage } from "@vueuse/core"; export function useMyStore() { return useStorage("k", 1); }`, false),
		React_Run_Mode{},
	)

	// SolidJS in .tsx -> BOTH .JSX and .Hooks blocked by solid-js import!
	testing.expect_value(
		t,
		_parse_and_classify(t, `import { createSignal } from "solid-js"; export function App() { const [c] = createSignal(0); return <div>{c()}</div>; }`, true),
		React_Run_Mode{},
	)

	// Vue JSX in .tsx -> BOTH .JSX and .Hooks blocked by vue import!
	testing.expect_value(
		t,
		_parse_and_classify(t, `import { defineComponent } from "vue"; export const App = defineComponent(() => () => <div />);`, true),
		React_Run_Mode{},
	)

	// Plain .ts importing a non-React use* helper -> ZERO React modes!
	testing.expect_value(
		t,
		_parse_and_classify(t, `import { useLogger } from "./logger"; export function boot() { return useLogger(); }`, false),
		React_Run_Mode{},
	)

	// Vue Router / Pinia / Nuxt / #imports composables in .ts -> blocked by other-framework modules!
	testing.expect_value(
		t,
		_parse_and_classify(t, `import { useRoute } from "vue-router"; export function useMyRoute() { return useRoute(); }`, false),
		React_Run_Mode{},
	)
	testing.expect_value(
		t,
		_parse_and_classify(t, `import { defineStore } from "pinia"; export const useUserStore = defineStore("u", () => ({}));`, false),
		React_Run_Mode{},
	)
	testing.expect_value(
		t,
		_parse_and_classify(t, `import { useAsyncData } from "nuxt/app"; export function useItems() { return useAsyncData("k", () => 1); }`, false),
		React_Run_Mode{},
	)
	testing.expect_value(
		t,
		_parse_and_classify(t, `import { useRuntimeConfig } from "#imports"; export function useCfg() { return useRuntimeConfig(); }`, false),
		React_Run_Mode{},
	)

	// React custom hook in .ts (via react import) -> .Hooks ONLY.
	testing.expect_value(
		t,
		_parse_and_classify(t, `import { useState } from "react"; export function useCounter() { return useState(0); }`, false),
		React_Run_Mode{.Hooks},
	)

	// Custom hook in .ts (no react import, top-level use[A-Z]* signal) -> .Hooks ONLY.
	testing.expect_value(
		t,
		_parse_and_classify(t, `export function useCustom() { return useOther(); }`, false),
		React_Run_Mode{.Hooks},
	)

	// TSX component with JSX & hook call -> BOTH .JSX and .Hooks.
	testing.expect_value(
		t,
		_parse_and_classify(t, `export function App() { const [x] = useState(0); return <div>{x}</div>; }`, true),
		React_Run_Mode{.JSX, .Hooks},
	)

	// TSX component with JSX and NO Call_Expr -> .JSX ONLY (still runs X14804/X14813/JSX rules!).
	testing.expect_value(
		t,
		_parse_and_classify(t, `export function Card({ items = [] }) { return <div>{items.length}</div>; }`, true),
		React_Run_Mode{.JSX},
	)
}

// ============================================================================
// 2. X14801: react/rules-of-hooks (incl. React 19 `use()`)
// ============================================================================

@(test)
test_rules_of_hooks_and_react19_use :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.React_Rules_Of_Hooks)

	// Valid patterns: top-level in component, custom hook, memo, forwardRef, renderHook,
	// React 19 `use()` in if/loops/early-returns, non-React obj.useFoo() / app.use() / local use().
	valid_src := `
import React, { use, useState, memo, forwardRef } from "react";

function useCustom(p: Promise<string>, cond: boolean) {
	const [val] = useState(0);
	if (cond) {
		const res = use(p);
		return res;
	}
	const after = React.use(p);
	return val + after;
}

export function App({ p, items, loading }: any) {
	const [count] = useState(0);
	if (loading) return null;
	const data = use(p);
	for (const x of items) {
		use(x);
	}
	return <div>{count}{data}</div>;
}

export const MemoComp = memo(() => {
	const [a] = useState(1);
	return <span>{a}</span>;
});

export const FwdComp = forwardRef((_props: any, _ref: any) => {
	const [a] = useState(1);
	return <span>{a}</span>;
});

function helper(app: any, obj: any) {
	app.use(() => {});
	obj.useCustom();
	const use = (x: number) => x;
	return use(42);
}

renderHook(() => {
	const [x] = useState(0);
	return x;
});
`
	bag_ok := _lint_tsx(t, valid_src, &cfg)
	defer diag.bag_destroy(&bag_ok)
	testing.expect_value(t, _count_code(&bag_ok, lint_core.DIAG_X_LINT_REACT_RULES_OF_HOOKS), 0)

	// Invalid patterns:
	// 1. Hook at module top-level
	// 2. Hook in regular lowercase helper
	// 3. Hook inside `if`
	// 4. Hook inside loop
	// 5. Hook after early return
	// 6. Hook inside event handler
	// 7. React 19 `use()` inside `try/catch`
	// 8. React 19 `use()` inside lowercase helper
	// 9. Hook inside `&&` short-circuit
	bad_src := `
import React, { use, useState } from "react";

useState(0);

function helper(p: any) {
	useState(1);
	use(p);
}

export function BadComp({ cond, items, p }: any) {
	if (cond) {
		useState(2);
	}
	for (const _x of items) {
		useState(3);
	}
	try {
		use(p);
	} catch {}
	cond && useState(4);
	const onClick = () => {
		useState(5);
	};
	if (!cond) return null;
	useState(6);
	return <button onClick={onClick} />;
}
`
	bag_bad := _lint_tsx(t, bad_src, &cfg)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_REACT_RULES_OF_HOOKS), 9)
}

// ============================================================================
// 3. X14802: react/jsx-key
// ============================================================================

@(test)
test_jsx_key :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.React_Jsx_Key)

	valid_src := `
import React from "react";
export function List({ items, cond }: any) {
	const arr = [<span key="a" />, <span key="b" />];
	return (
		<div>
			{items.map((x: any) => <li key={x.id}>{x.name}</li>)}
			{items.flatMap((x: any) => (x.ok ? <li key={x.id} /> : null))}
			{Array.from(items, (x: any) => x.show && <React.Fragment key={x.id}><span /></React.Fragment>)}
			{cond ? <p key="same" /> : <p key="same" />}
			{arr}
		</div>
	);
}
`
	bag_ok := _lint_tsx(t, valid_src, &cfg)
	defer diag.bag_destroy(&bag_ok)
	testing.expect_value(t, _count_code(&bag_ok, lint_core.DIAG_X_LINT_REACT_JSX_KEY), 0)

	// Invalid:
	// 1. .map missing key
	// 2. .map spread does NOT satisfy key
	// 3. .map shorthand fragment <>
	// 4. .flatMap ternary branch missing key (null branch ignored)
	// 5. Array.from missing key in &&
	// 6. Array literal missing key
	// 7. Duplicate static literal sibling key in parent element
	// 8. Duplicate static literal key in array literal
	bad_src := `
export function BadList({ items, props }: any) {
	const arr = [<span />, <span key="dup" />, <span key="dup" />];
	return (
		<div>
			<p key="x" />
			<p key="x" />
			{items.map((x: any) => <li>{x}</li>)}
			{items.map((x: any) => <li {...props}>{x}</li>)}
			{items.map((x: any) => <>{x}</>)}
			{items.flatMap((x: any) => (x.ok ? <li /> : null))}
			{Array.from(items, (x: any) => x.ok && <div />)}
			{arr}
		</div>
	);
}
`
	bag_bad := _lint_tsx(t, bad_src, &cfg)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_REACT_JSX_KEY), 8)
}

// ============================================================================
// 4. X14803: react/jsx-no-duplicate-props
// ============================================================================

@(test)
test_jsx_no_duplicate_props :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.React_Jsx_No_Duplicate_Props)

	src := `
export function Comp(p1: any, p2: any) {
	return (
		<div>
			<input {...p1} {...p2} className="a" classname="b" />
			<button id="1" id="2" />
		</div>
	);
}
`
	bag := _lint_tsx(t, src, &cfg)
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_JSX_NO_DUPLICATE_PROPS), 1)
}

// ============================================================================
// 5. X14804: react/no-nested-component-definitions
// ============================================================================

@(test)
test_no_nested_component_definitions :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.React_No_Nested_Component_Definitions)

	// Valid: module-level HOC, lowercase render helper, anonymous render prop, non-JSX PascalCase helper class/fn.
	valid_src := `
export function withAuth(Wrapped: any) {
	return function WithAuth(props: any) {
		return <Wrapped {...props} />;
	};
}

export function Parent({ items }: any) {
	const renderItem = (item: any) => <li key={item.id}>{item.name}</li>;
	class DataNode { val = 1; }
	function MakePair(a: number, b: number) { return [a, b]; }
	return (
		<div>
			<List renderRow={(row: any) => <Row item={row} />} />
			{items.map(renderItem)}
			{new DataNode().val}
			{MakePair(1, 2).length}
		</div>
	);
}
`
	bag_ok := _lint_tsx(t, valid_src, &cfg)
	defer diag.bag_destroy(&bag_ok)
	testing.expect_value(t, _count_code(&bag_ok, lint_core.DIAG_X_LINT_REACT_NO_NESTED_COMPONENT_DEFINITIONS), 0)

	// Invalid: nested function, nested arrow, nested memo(forwardRef), nested React class component, nested inside hook.
	bad_src := `
import React, { memo, forwardRef } from "react";

export function Parent() {
	function InnerFn() { return <div />; }
	const InnerArrow = () => <span />;
	const InnerMemo = memo(forwardRef((_p: any, _r: any) => <p />));
	class InnerClass extends React.Component { render() { return <b />; } }
	return <div><InnerFn /><InnerArrow /><InnerMemo /><InnerClass /></div>;
}

export function useDialog() {
	const Dialog = () => <div />;
	return Dialog;
}
`
	bag_bad := _lint_tsx(t, bad_src, &cfg)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_REACT_NO_NESTED_COMPONENT_DEFINITIONS), 5)
}

// ============================================================================
// 6. X14805 & X14806: danger-with-children & void-dom-elements-no-children
// ============================================================================

@(test)
test_danger_and_void_dom_children :: proc(t: ^testing.T) {
	// X14805
	{
		cfg := _only_rule_cfg(.React_No_Danger_With_Children)
		src := `
export function App({ html }: any) {
	return (
		<div>
			<div dangerouslySetInnerHTML={{ __html: html }}>
				{/* comment only is fine */}
			</div>
			<div dangerouslySetInnerHTML={{ __html: html }}>text</div>
			<div dangerouslySetInnerHTML={{ __html: html }} children="oops" />
		</div>
	);
}
`
		bag := _lint_tsx(t, src, &cfg)
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_NO_DANGER_WITH_CHILDREN), 2)
	}

	// X14806
	{
		cfg := _only_rule_cfg(.React_Void_Dom_Elements_No_Children)
		src := `
export function App() {
	return (
		<div>
			<img src="ok.png" />
			<Img>custom PascalCase component is allowed</Img>
			<br>
				{/* comment only */}
			</br>
			<img src="bad.png">child</img>
			<input children="bad" />
			<hr dangerouslySetInnerHTML={{ __html: "x" }} />
		</div>
	);
}
`
		bag := _lint_tsx(t, src, &cfg)
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_VOID_DOM_ELEMENTS_NO_CHILDREN), 3)
	}
}

// ============================================================================
// 7. X14807: react/no-set-state-in-render
// ============================================================================

@(test)
test_no_set_state_in_render :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.React_No_Set_State_In_Render)

	src := `
import { useState, useReducer } from "react";

export function Guarded({ prop }: { prop: number }) {
	const [prev, setPrev] = useState(prop);
	if (prev !== prop) {
		setPrev(prop);
	}
	const onClick = () => setPrev(0);
	return <button onClick={onClick}>{prev}</button>;
}

export function BadRender() {
	const [count, setCount] = useState(0);
	const [state, dispatch] = useReducer((s: number) => s + 1, 0);
	setCount(count + 1);
	dispatch();
	return <div>{state}</div>;
}
`
	bag := _lint_tsx(t, src, &cfg)
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_NO_SET_STATE_IN_RENDER), 2)
}

// ============================================================================
// 8. X14808: react/exhaustive-deps
// ============================================================================

@(test)
test_exhaustive_deps :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.React_Exhaustive_Deps)

	// Valid: omitted deps, stable setters/refs/dispatch/startTransition/actionState/useEffectEvent,
	// module-scope/imported/global bindings, inner locals/params, TS type-only positions, `obj` covering `obj.prop`.
	valid_src := `
import { useState, useReducer, useRef, useEffect, useMemo, useCallback, useTransition, useActionState, useEffectEvent, useImperativeHandle } from "react";
import { externalFn } from "./ext";

const MODULE_CONST = 10;
type LocalAlias = { a: number };

export function Good({ user, refHandle }: { user: { id: string; name: string }; refHandle: any }) {
	const [count, setCount] = useState(0);
	const [s, dispatch] = useReducer((x: number) => x + 1, 0);
	const boxRef = useRef<number>(0);
	const [, startTransition] = useTransition();
	const [, submitAction] = useActionState(async (x: number) => x, 0);
	const onTick = useEffectEvent(() => {
		console.log(count);
	});

	// Omitted deps -> skipped.
	useEffect(() => {
		console.log(count, s);
	});

	// All stable/global/module/inner/type-only/obj-covered.
	useEffect(() => {
		const inner: LocalAlias = { a: MODULE_CONST };
		const typed = user.id as string;
		boxRef.current = inner.a;
		setCount((c) => c + 1);
		dispatch();
		startTransition(() => {});
		submitAction();
		onTick();
		externalFn(typed, window.location.href);
	}, [user]);

	const memoVal = useMemo(() => user.name.toUpperCase(), [user.name]);
	const cb = useCallback((x: number) => x + count, [count]);
	useImperativeHandle(refHandle, () => ({ get: () => memoVal }), [memoVal]);

	return <button onClick={() => cb(1)}>{memoVal}</button>;
}
`
	bag_ok := _lint_tsx(t, valid_src, &cfg)
	defer diag.bag_destroy(&bag_ok)
	testing.expect_value(t, _count_code(&bag_ok, lint_core.DIAG_X_LINT_REACT_EXHAUSTIVE_DEPS), 0)

	// Invalid:
	// 1. Missing reactive dep in useEffect
	// 2. ref.current in deps
	// 3. useEffectEvent callback in deps
	// 4. Spread in deps
	// 5. Non-array deps
	// 6. Missing dep in useImperativeHandle (3rd arg)
	bad_src := `
import { useState, useRef, useEffect, useEffectEvent, useImperativeHandle } from "react";

export function Bad({ id, handle, deps }: any) {
	const [count] = useState(0);
	const ref = useRef(0);
	const onEvent = useEffectEvent(() => {});

	useEffect(() => {
		console.log(count);
	}, []);

	useEffect(() => {
		console.log(ref.current);
	}, [ref.current]);

	useEffect(() => {
		onEvent();
	}, [onEvent]);

	useEffect(() => {
		console.log(id);
	}, [...deps]);

	useEffect(() => {
		console.log(id);
	}, deps);

	useImperativeHandle(handle, () => ({ id }), []);

	return <div />;
}
`
	bag_bad := _lint_tsx(t, bad_src, &cfg)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_REACT_EXHAUSTIVE_DEPS), 6)
}

// ============================================================================
// 9. X14809: react/no-set-state-in-effect
// ============================================================================

@(test)
test_no_set_state_in_effect :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.React_No_Set_State_In_Effect)

	// Valid: useLayoutEffect, .then/.catch/.finally, timers, listeners, observers, cleanup, async IIFE after await.
	valid_src := `
import { useState, useEffect, useLayoutEffect } from "react";

export function Good() {
	const [v, setV] = useState(0);

	useLayoutEffect(() => {
		setV(1);
	}, []);

	useEffect(() => {
		fetch("/api").then(() => setV(2)).catch(() => setV(3)).finally(() => setV(4));
		const t = setTimeout(() => setV(5), 10);
		window.addEventListener("resize", () => setV(6));
		const obs = new ResizeObserver(() => setV(7));
		(async () => {
			const data = await fetch("/x");
			setV(data.status);
		})();
		return () => {
			clearTimeout(t);
			obs.disconnect();
			setV(0);
		};
	}, []);

	return <div>{v}</div>;
}
`
	bag_ok := _lint_tsx(t, valid_src, &cfg)
	defer diag.bag_destroy(&bag_ok)
	testing.expect_value(t, _count_code(&bag_ok, lint_core.DIAG_X_LINT_REACT_NO_SET_STATE_IN_EFFECT), 0)

	// Invalid: direct synchronous setState & reducer dispatch in useEffect.
	bad_src := `
import { useState, useReducer, useEffect } from "react";

export function Bad({ open }: { open: boolean }) {
	const [v, setV] = useState(0);
	const [, dispatch] = useReducer((x: number) => x + 1, 0);

	useEffect(() => {
		setV(1);
		if (open) {
			dispatch();
		}
	}, [open]);

	return <div>{v}</div>;
}
`
	bag_bad := _lint_tsx(t, bad_src, &cfg)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_REACT_NO_SET_STATE_IN_EFFECT), 2)
}

// ============================================================================
// 10. X14810: react/no-refs-during-render
// ============================================================================

@(test)
test_no_refs_during_render :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.React_No_Refs_During_Render)

	// Valid: lazy-init idioms, event handler/effect/useCallback access, non-useRef `*Ref` objects!
	valid_src := `
import { useRef, useEffect, useCallback } from "react";

export function Good({ inputRef }: { inputRef: { current: number } }) {
	const playerRef = useRef<object | null>(null);
	const cacheRef = useRef<object | null>(null);
	const fakeRef = { current: 42 };

	if (playerRef.current === null) {
		playerRef.current = { playing: false };
	}
	if (!cacheRef.current) {
		cacheRef.current = {};
	}

	useEffect(() => {
		playerRef.current = null;
	}, []);

	const onClick = useCallback(() => {
		playerRef.current = {};
	}, []);

	return <button onClick={onClick}>{inputRef.current}{fakeRef.current}</button>;
}
`
	bag_ok := _lint_tsx(t, valid_src, &cfg)
	defer diag.bag_destroy(&bag_ok)
	testing.expect_value(t, _count_code(&bag_ok, lint_core.DIAG_X_LINT_REACT_NO_REFS_DURING_RENDER), 0)

	// Invalid: explicit useRef & createRef read/write synchronously during render.
	bad_src := `
import React, { useRef, createRef } from "react";

export function Bad() {
	const countRef = useRef(0);
	const elRef = createRef<HTMLDivElement>();
	countRef.current = countRef.current + 1;
	return <div>{elRef.current}</div>;
}
`
	bag_bad := _lint_tsx(t, bad_src, &cfg)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_REACT_NO_REFS_DURING_RENDER), 3)
}

// ============================================================================
// 11. X14812: react/no-array-index-key
// ============================================================================

@(test)
test_no_array_index_key :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.React_No_Array_Index_Key)

	// Valid: static skeletons & composite keys with another non-literal expression.
	valid_src :=
		"export function Good({ items }: any) {\n" +
		"\treturn (\n" +
		"\t\t<div>\n" +
		"\t\t\t{Array.from({ length: 5 }, (_, i) => <div key={i} />)}\n" +
		"\t\t\t{Array(3).fill(0).map((_, idx) => <div key={idx} />)}\n" +
		"\t\t\t{items.map((item: any, i: number) => <li key={`${item.id}-${i}`}>{item.name}</li>)}\n" +
		"\t\t</div>\n" +
		"\t);\n" +
		"}\n"
	bag_ok := _lint_tsx(t, valid_src, &cfg)
	defer diag.bag_destroy(&bag_ok)
	testing.expect_value(t, _count_code(&bag_ok, lint_core.DIAG_X_LINT_REACT_NO_ARRAY_INDEX_KEY), 0)

	// Invalid: bare i, String(i), template with static prefix only, string concat with static prefix.
	bad_src :=
		"export function Bad({ items }: any) {\n" +
		"\treturn (\n" +
		"\t\t<div>\n" +
		"\t\t\t{items.map((item: any, i: number) => <li key={i}>{item}</li>)}\n" +
		"\t\t\t{items.map((item: any, i: number) => <li key={String(i)}>{item}</li>)}\n" +
		"\t\t\t{items.flatMap((item: any, i: number) => <li key={`row-${i}`}>{item}</li>)}\n" +
		"\t\t\t{Array.from(items, (item: any, idx: number) => <li key={\"item-\" + idx}>{item}</li>)}\n" +
		"\t\t</div>\n" +
		"\t);\n" +
		"}\n"
	bag_bad := _lint_tsx(t, bad_src, &cfg)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_REACT_NO_ARRAY_INDEX_KEY), 4)
}

// ============================================================================
// 12. X14813: react/no-unstable-default-props
// ============================================================================

@(test)
test_no_unstable_default_props :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.React_No_Unstable_Default_Props)

	// Valid: primitives, identifiers, member expressions, lowercase non-component functions, outer props = {}.
	valid_src := `
const EMPTY: string[] = [];
const Defaults = { handler: () => {} };

export function fetchHelper({ headers = {}, retries = 3 } = {}) {
	return { headers, retries };
}

export function GoodCard({
	title = "hi",
	count = 0,
	active = false,
	items = EMPTY,
	onClick = Defaults.handler,
}: any = {}) {
	return <button onClick={onClick}>{title}{count}{active}{items.length}</button>;
}
`
	bag_ok := _lint_tsx(t, valid_src, &cfg)
	defer diag.bag_destroy(&bag_ok)
	testing.expect_value(t, _count_code(&bag_ok, lint_core.DIAG_X_LINT_REACT_NO_UNSTABLE_DEFAULT_PROPS), 0)

	// Invalid: {}, [], () => {}, function(){}, new Map(), new Set(), new Date(), new RegExp(), /x/, body props destructuring.
	bad_src := `
export function BadCard({
	a = {},
	b = [],
	c = () => {},
	d = function() {},
	e = new Map(),
	f = new Set(),
	g = new Date(),
	h = new RegExp("a"),
	r = /abc/,
}: any) {
	return <div>{a}{b}{c}{d}{e}{f}{g}{h}{r}</div>;
}

export const BodyDestructure = (props: any) => {
	const { list = [] } = props;
	return <div>{list.length}</div>;
};
`
	bag_bad := _lint_tsx(t, bad_src, &cfg)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_REACT_NO_UNSTABLE_DEFAULT_PROPS), 10)
}

// ============================================================================
// 13. X14814: react/no-children-prop
// ============================================================================

@(test)
test_no_children_prop :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.React_No_Children_Prop)

	// Valid: render-prop function/arrow on custom PascalCase or member component without JSX children.
	valid_src := `
export function Form({ form }: any) {
	return (
		<div>
			<form.Field name="email" children={(field: any) => <input value={field.value} />} />
			<Provider children={function(ctx: any) { return <span>{ctx}</span>; }} />
		</div>
	);
}
`
	bag_ok := _lint_tsx(t, valid_src, &cfg)
	defer diag.bag_destroy(&bag_ok)
	testing.expect_value(t, _count_code(&bag_ok, lint_core.DIAG_X_LINT_REACT_NO_CHILDREN_PROP), 0)

	// Invalid: lowercase DOM tag (even with fn), custom component with non-fn children, custom component with BOTH prop & JSX children.
	bad_src := `
export function Bad() {
	return (
		<div>
			<div children="hello" />
			<div children={() => null} />
			<Card children={<p>hi</p>} />
			<Provider children={(x: any) => <span>{x}</span>}>extra child</Provider>
		</div>
	);
}
`
	bag_bad := _lint_tsx(t, bad_src, &cfg)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_REACT_NO_CHILDREN_PROP), 4)
}

// ============================================================================
// 14. P11 Scratch Arena Reuse & TS Custom Hook Support
// ============================================================================

@(test)
test_p11_scratch_arena_reuse_and_ts_hooks :: proc(t: ^testing.T) {
	scratch: arena.Arena
	testing.expect_value(t, arena.init(&scratch, {mode = .Growing_VM}), nil)
	defer arena.destroy(&scratch)

	// Run multiple iterations over both .tsx and .ts custom hook files verifying arena unwinds to 0 bytes.
	ts_hook_src := `
import { useState, useEffect } from "react";
export function useCounter(step: number) {
	const [n, setN] = useState(0);
	useEffect(() => {
		setN(n + step);
	}, []);
	return n;
}
`
	for _ in 0 ..< 4 {
		bag := _lint_ts(t, ts_hook_src, nil, &scratch)
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_EXHAUSTIVE_DEPS), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_NO_SET_STATE_IN_EFFECT), 1)
		// Verify expected string survived arena temp_end (deep-cloned!).
		saw_step := false
		for &d in bag.items {
			if d.code == lint_core.DIAG_X_LINT_REACT_EXHAUSTIVE_DEPS && strings.contains(d.expected, "step") {
				saw_step = true
			}
		}
		testing.expect(t, saw_step)
		testing.expect_value(t, arena.total_used(&scratch), uint(0))
	}
}

// ============================================================================
// 15. Red-Team Regression Suite (P1-1..P3-12)
// ============================================================================

@(test)
test_rt_p1_1_use_optimistic_stable_dispatch :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.React_Exhaustive_Deps)

	// addOptimistic (2nd tuple elem of useOptimistic) is stable -> 0 X14808!
	// optItems (1st tuple elem) is reactive -> 1 X14808 when missing from deps!
	src := `
import { useOptimistic, useCallback, useEffect } from "react";

export function Thread({ messages }: { messages: string[] }) {
	const [optMessages, addOptimistic] = useOptimistic(messages, (state: string[], next: string) => [...state, next]);

	const send = useCallback((msg: string) => {
		addOptimistic(msg);
	}, []);

	useEffect(() => {
		console.log(optMessages.length);
	}, []);

	return <button onClick={() => send("hi")}>{optMessages.length}</button>;
}
`
	bag := _lint_tsx(t, src, &cfg)
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_EXHAUSTIVE_DEPS), 1)
	if len(bag.items) == 1 {
		testing.expect(t, strings.contains(bag.items[0].expected, "optMessages"))
		testing.expect(t, !strings.contains(bag.items[0].expected, "addOptimistic"))
	}
}

@(test)
test_rt_p1_2_and_p1_3_other_frameworks_and_non_react_ts :: proc(t: ^testing.T) {
	// P1-2: SolidJS & Vue JSX .tsx files must produce 0 react/* diagnostics.
	solid_src := `
import { createSignal } from "solid-js";
export function Counter({ items = [] }: any) {
	const [count] = createSignal(0);
	return <div>{items.map((x: any, i: number) => <span key={i}>{x}</span>)}{count()}</div>;
}
`
	bag_solid := _lint_tsx(t, solid_src)
	defer diag.bag_destroy(&bag_solid)
	testing.expect_value(t, len(bag_solid.items), 0)

	vue_jsx_src := `
import { defineComponent } from "vue";
export const Panel = defineComponent(() => {
	return () => <div>{[1, 2].map((n) => <span>{n}</span>)}</div>;
});
`
	bag_vue := _lint_tsx(t, vue_jsx_src)
	defer diag.bag_destroy(&bag_vue)
	testing.expect_value(t, len(bag_vue.items), 0)

	// P1-3: Plain .ts importing non-React useLogger/useConnection must produce 0 X14801.
	plain_ts_src := `
import { useLogger } from "./logger";
import { useConnection } from "./db";
export function handleRequest(ok: boolean) {
	if (ok) {
		const log = useLogger();
		const conn = useConnection();
		log.info(conn);
	}
}
`
	bag_ts := _lint_ts(t, plain_ts_src)
	defer diag.bag_destroy(&bag_ts)
	testing.expect_value(t, len(bag_ts.items), 0)
}

@(test)
test_rt_p2_4_pascalcase_helpers_hocs_and_expr_components :: proc(t: ^testing.T) {
	// 1. Non-component PascalCase formatter & arrow -> 0 X14813!
	//    PascalCase HOC returning an inner component -> 0 X14804!
	clean_src := `
export function FormatUser({ tags = [] }: { tags?: string[] }): string {
	return tags.join(",");
}

export const FormatBadge = ({ items = [] }: { items?: string[] }): string => items.join("|");

export function WithLogger(Comp: any) {
	const Logged = (p: any) => <Comp {...p} />;
	return Logged;
}

export function RealComp() {
	const helpers = {
		Format: (x: number) => String(x),
		renderItem: (x: string) => <span>{x}</span>,
	};
	return <div>{helpers.Format(1)}{helpers.renderItem("a")}</div>;
}
`
	bag_clean := _lint_tsx(t, clean_src)
	defer diag.bag_destroy(&bag_clean)
	testing.expect_value(t, _count_code(&bag_clean, lint_core.DIAG_X_LINT_REACT_NO_UNSTABLE_DEFAULT_PROPS), 0)
	testing.expect_value(t, _count_code(&bag_clean, lint_core.DIAG_X_LINT_REACT_NO_NESTED_COMPONENT_DEFINITIONS), 0)

	// 2. X14804 MUST catch named Function_Node expressions & PascalCase Object_Expr properties/methods inside components.
	cfg_nested := _only_rule_cfg(.React_No_Nested_Component_Definitions)
	bad_src := `
export function Parent({ Slot }: any) {
	const map = {
		ChildArrow: () => <div />,
		ChildFn: function() { return <span />; },
		ChildMethod() { return <p />; },
		NotComp: (n: number) => n + 1,
	};
	return (
		<div>
			<Slot Comp={function PropNamedComp() { return <span />; }} />
			<map.ChildArrow />
		</div>
	);
}
`
	bag_bad := _lint_tsx(t, bad_src, &cfg_nested)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_REACT_NO_NESTED_COMPONENT_DEFINITIONS), 4)
}

@(test)
test_rt_p2_5_chained_array_from_skeleton_key :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.React_No_Array_Index_Key)

	// Chained 1-arg Array.from({ length: N }).map(...) & Array.from(Array(N)).map(...) are static skeletons -> 0 X14812.
	// Real data Array.from(items).map((_, i) => ...) still flags X14812 -> 1 diagnostic.
	src := `
export function Skeletons({ items }: { items: string[] }) {
	return (
		<div>
			{Array.from({ length: 5 }).map((_, i) => <div key={i} />)}
			{Array.from(Array(3)).map((_, idx) => <div key={idx} />)}
			{Array.from(items).map((_, i) => <div key={i} />)}
		</div>
	);
}
`
	bag := _lint_tsx(t, src, &cfg)
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_NO_ARRAY_INDEX_KEY), 1)
}

@(test)
test_rt_p2_6_nullish_assign_lazy_ref_init :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.React_No_Refs_During_Render)

	src := `
import { useRef } from "react";

export function LazyRef() {
	const mapRef = useRef<Map<string, number> | null>(null);
	const arrRef = useRef<number[] | null>(null);
	const otherRef = useRef(0);

	mapRef.current ??= new Map();
	arrRef["current"] ??= [];
	// RHS ref read MUST still be flagged!
	mapRef.current ??= (otherRef.current as any);

	return <div />;
}
`
	bag := _lint_tsx(t, src, &cfg)
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_NO_REFS_DURING_RENDER), 1)
}

@(test)
test_rt_p2_8_hook_after_early_return_in_block_stmt :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.React_Rules_Of_Hooks)

	src := `
import { useState } from "react";

export function InsideBlock({ cond }: { cond: boolean }) {
	{
		if (cond) return null;
		useState(0);
	}
	return <div />;
}

export function AfterBlock({ cond }: { cond: boolean }) {
	{
		if (cond) return null;
	}
	useState(0);
	return <div />;
}

export function NestedBlock({ cond }: { cond: boolean }) {
	{
		{
			if (cond) return null;
		}
		useState(0);
	}
	return <div />;
}

export function BlockWithoutExit({ cond }: { cond: boolean }) {
	{
		if (cond) {
			const x = 1;
			void x;
		}
		useState(0);
	}
	return <div />;
}
`
	bag := _lint_tsx(t, src, &cfg)
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_RULES_OF_HOOKS), 3)
}

@(test)
test_rt_p3_10_set_state_in_effect_compound_exprs :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.React_No_Set_State_In_Effect)

	src :=
		"import { useState, useEffect } from \"react\";\n" +
		"declare function tag(s: TemplateStringsArray, ...v: any[]): string;\n" +
		"declare function makeBox<T>(x: T): any;\n" +
		"export function Compound({ obj, arr }: any) {\n" +
		"\tconst [v, setV] = useState(0);\n" +
		"\tuseEffect(() => {\n" +
		"\t\tconst a = [setV(1)];\n" +
		"\t\tconst b = { val: setV(2) };\n" +
		"\t\tconst c = `${setV(3)}`;\n" +
		"\t\tconst d = tag`${setV(4)}`;\n" +
		"\t\tconst e = (makeBox(setV(5)))<string>;\n" +
		"\t\tarr[setV(6)] = 1;\n" +
		"\t\t// Nested functions inside compound expressions remain exempt:\n" +
		"\t\tconst okObj = { onClick: () => setV(99) };\n" +
		"\t\tconst okArr = [() => setV(100)];\n" +
		"\t\tvoid [a, b, c, d, e, okObj, okArr, obj];\n" +
		"\t}, [arr, obj]);\n" +
		"\treturn <div>{v}</div>;\n" +
		"}\n"

	bag := _lint_tsx(t, src, &cfg)
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_NO_SET_STATE_IN_EFFECT), 6)
}

@(test)
test_rt_p3_11_use_memo_sync_refs_and_set_state :: proc(t: ^testing.T) {
	bad_src := `
import { useState, useReducer, useRef, useMemo, useCallback, useEffect } from "react";

export function MemoChecks({ cond }: { cond: boolean }) {
	const [count, setCount] = useState(0);
	const [, dispatch] = useReducer((x: number) => x + 1, 0);
	const countRef = useRef(0);
	const lazyRef = useRef<Map<string, number> | null>(null);

	// Bad: sync ref read/write and unconditional setState/dispatch inside useMemo
	const a = useMemo(() => countRef.current + 1, []);
	const b = useMemo(() => {
		countRef.current = 2;
		setCount(1);
		return 1;
	}, []);
	const c = useMemo(() => dispatch(), []);

	// Exempt: lazy ref init in useMemo, conditional setState in useMemo, returned closure in useMemo, useCallback, useEffect
	const okLazy = useMemo(() => {
		lazyRef.current ??= new Map();
		if (cond) {
			setCount(2);
		}
		return {
			onClick: () => {
				countRef.current = 9;
				setCount(3);
			},
		};
	}, [cond]);

	const okCb = useCallback(() => {
		countRef.current = 5;
		setCount(4);
	}, []);

	useEffect(() => {
		countRef.current = 6;
	}, []);

	return <button onClick={okCb}>{count}{a}{b}{c}{okLazy.onClick ? 1 : 0}</button>;
}
`
	cfg_refs := _only_rule_cfg(.React_No_Refs_During_Render)
	bag_refs := _lint_tsx(t, bad_src, &cfg_refs)
	defer diag.bag_destroy(&bag_refs)
	testing.expect_value(t, _count_code(&bag_refs, lint_core.DIAG_X_LINT_REACT_NO_REFS_DURING_RENDER), 2)

	cfg_set := _only_rule_cfg(.React_No_Set_State_In_Render)
	bag_set := _lint_tsx(t, bad_src, &cfg_set)
	defer diag.bag_destroy(&bag_set)
	testing.expect_value(t, _count_code(&bag_set, lint_core.DIAG_X_LINT_REACT_NO_SET_STATE_IN_RENDER), 2)

	// Calling a hook inside useMemo MUST still trigger X14801 (useMemo is NOT a hook host).
	cfg_hooks := _only_rule_cfg(.React_Rules_Of_Hooks)
	hook_in_memo := `
import { useState, useMemo } from "react";
export function BadHookInMemo() {
	const v = useMemo(() => {
		const [x] = useState(0);
		return x;
	}, []);
	return <div>{v}</div>;
}
`
	bag_hooks := _lint_tsx(t, hook_in_memo, &cfg_hooks)
	defer diag.bag_destroy(&bag_hooks)
	testing.expect_value(t, _count_code(&bag_hooks, lint_core.DIAG_X_LINT_REACT_RULES_OF_HOOKS), 1)
}

@(test)
test_rt_p3_12_exhaustive_deps_computed_class_keys :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.React_Exhaustive_Deps)

	bad_src := `
import { useEffect } from "react";

export function Comp({ reactiveMethodKey, reactivePropKey, reactiveAccKey }: { reactiveMethodKey: string; reactivePropKey: string; reactiveAccKey: string }) {
	useEffect(() => {
		class C {
			[reactiveMethodKey]() {}
			[reactivePropKey] = 1;
			accessor [reactiveAccKey] = 2;
			staticName() {}
		}
		void C;
	}, []);
	return <div />;
}
`
	bag_bad := _lint_tsx(t, bad_src, &cfg)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_REACT_EXHAUSTIVE_DEPS), 1)
	if len(bag_bad.items) == 1 {
		exp := bag_bad.items[0].expected
		testing.expect(t, strings.contains(exp, "reactiveMethodKey"))
		testing.expect(t, strings.contains(exp, "reactivePropKey"))
		testing.expect(t, strings.contains(exp, "reactiveAccKey"))
		testing.expect(t, !strings.contains(exp, "staticName"))
	}

	good_src := `
import { useEffect } from "react";

export function Comp({ reactiveMethodKey, reactivePropKey, reactiveAccKey }: { reactiveMethodKey: string; reactivePropKey: string; reactiveAccKey: string }) {
	useEffect(() => {
		class C {
			[reactiveMethodKey]() {}
			[reactivePropKey] = 1;
			accessor [reactiveAccKey] = 2;
		}
		void C;
	}, [reactiveMethodKey, reactivePropKey, reactiveAccKey]);
	return <div />;
}
`
	bag_good := _lint_tsx(t, good_src, &cfg)
	defer diag.bag_destroy(&bag_good)
	testing.expect_value(t, _count_code(&bag_good, lint_core.DIAG_X_LINT_REACT_EXHAUSTIVE_DEPS), 0)
}

// ============================================================================
// 10. V2 Audit Regression Tests (Fixes 1..8)
// ============================================================================

@(test)
test_v2_fix1_deep_expression_chains_no_stack_overflow :: proc(t: ^testing.T) {
	// 2,000-chained `&&` and 2,000-chained `+` inside JSX, iterator key, and useEffect
	// MUST complete cleanly with zero stack overflow (including under ASan).
	b := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&b)

	strings.write_string(&b, `import { useEffect } from "react";` + "\n")
	strings.write_string(&b, "export function DeepChains({ flag, items }: { flag: boolean; items: string[] }) {\n")
	strings.write_string(&b, "\tconst logic = ")
	for i in 0 ..< 2000 {
		if i > 0 {
			strings.write_string(&b, " && ")
		}
		strings.write_string(&b, "flag")
	}
	strings.write_string(&b, ";\n\tconst sum = ")
	for i in 0 ..< 2000 {
		if i > 0 {
			strings.write_string(&b, " + ")
		}
		strings.write_string(&b, `"a"`)
	}
	strings.write_string(&b, ";\n\tuseEffect(() => {\n\t\tconst x = ")
	for i in 0 ..< 2000 {
		if i > 0 {
			strings.write_string(&b, " && ")
		}
		strings.write_string(&b, "flag")
	}
	strings.write_string(&b, ";\n\t\tvoid x;\n\t}, [flag]);\n")
	strings.write_string(&b, "\treturn <div>{logic}{sum}{items.map((it, idx) => <span key={")
	for i in 0 ..< 2000 {
		if i > 0 {
			strings.write_string(&b, " + ")
		}
		strings.write_string(&b, `"k"`)
	}
	strings.write_string(&b, " + idx}>{it}</span>)}</div>;\n}\n")

	bag := _lint_tsx(t, strings.to_string(b))
	defer diag.bag_destroy(&bag)
	// Primary assertion: completed cleanly without SIGSEGV/stack overflow and zero leaks.
	testing.expect(t, !bag.truncated)
}

@(test)
test_v2_fix2_named_fn_expr_assigned_to_lowercase_var :: proc(t: ^testing.T) {
	cfg_hooks := _only_rule_cfg(.React_Rules_Of_Hooks)
	cfg_nested := _only_rule_cfg(.React_No_Nested_Component_Definitions)

	top_src := `
import { useState } from "react";

const topRef = function TopNamedComp() {
	const [a] = useState(0);
	return <div>{a}</div>;
};

const hookRef = function useNamedHook() {
	const [a] = useState(0);
	return a;
};

export { topRef, hookRef };
`
	bag_top := _lint_tsx(t, top_src, &cfg_hooks)
	defer diag.bag_destroy(&bag_top)
	testing.expect_value(t, _count_code(&bag_top, lint_core.DIAG_X_LINT_REACT_RULES_OF_HOOKS), 0)

	nested_src := `
export function Parent() {
	const y = function InnerComp() {
		return <div />;
	};
	const x = function Helper() {
		return 42;
	};
	void x;
	return <div>{y()}</div>;
}

export function useDialog() {
	const y = function DialogInner() {
		return <span />;
	};
	return y;
}
`
	bag_nested := _lint_tsx(t, nested_src, &cfg_nested)
	defer diag.bag_destroy(&bag_nested)
	testing.expect_value(t, _count_code(&bag_nested, lint_core.DIAG_X_LINT_REACT_NO_NESTED_COMPONENT_DEFINITIONS), 2)
}

@(test)
test_v2_fix3_fn_body_is_component_local_jsx_and_factories :: proc(t: ^testing.T) {
	cfg_hooks := _only_rule_cfg(.React_Rules_Of_Hooks)
	cfg_nested := _only_rule_cfg(.React_No_Nested_Component_Definitions)

	// Components building JSX in locals or returning createPortal/cloneElement/createElement MUST be recognized as components.
	valid_comps := `
import React, { useState, createElement, cloneElement } from "react";
import ReactDOM, { createPortal } from "react-dom";

export function LocalJsxComp() {
	const [a] = useState(0);
	const content = <div>{a}</div>;
	return content;
}

export function DirectPortal({ children }: any) {
	const [ok] = useState(true);
	return createPortal(ok ? children : null, document.body);
}

export function MemberPortal({ children }: any) {
	const [ok] = useState(true);
	return ReactDOM.createPortal(ok ? children : null, document.body);
}

export function DirectClone({ el }: any) {
	const [id] = useState("1");
	return cloneElement(el, { id });
}

export function MemberClone({ el }: any) {
	const [id] = useState("1");
	return React.cloneElement(el, { id });
}

export function DirectCreateEl() {
	const [n] = useState(1);
	return createElement("div", null, n);
}
`
	bag_ok := _lint_tsx(t, valid_comps, &cfg_hooks)
	defer diag.bag_destroy(&bag_ok)
	testing.expect_value(t, _count_code(&bag_ok, lint_core.DIAG_X_LINT_REACT_RULES_OF_HOOKS), 0)

	// HOC returning inner component stays non-component (no FP on inner Logged definition);
	// document.createElement helper stays non-component (no FP even if nested inside a component);
	// nested LocalBuilder / PortalBuilder DO trigger X14804.
	hoc_and_nested := `
import { createPortal } from "react-dom";

export function WithLogger(Comp: any) {
	const Logged = (p: any) => <Comp {...p} />;
	return Logged;
}

export function Outer({ children }: any) {
	function BuildDom() {
		const el = document.createElement("div");
		return el;
	}
	function VoidWithJsx() {
		const x = <span />;
		void x;
		return;
	}
	function NestedLocalJsx() {
		const content = <div>hi</div>;
		return content;
	}
	function NestedPortal() {
		return createPortal(children, document.body);
	}
	void BuildDom;
	void VoidWithJsx;
	return <div><NestedLocalJsx /><NestedPortal /></div>;
}
`
	bag_nested := _lint_tsx(t, hoc_and_nested, &cfg_nested)
	defer diag.bag_destroy(&bag_nested)
	testing.expect_value(t, _count_code(&bag_nested, lint_core.DIAG_X_LINT_REACT_NO_NESTED_COMPONENT_DEFINITIONS), 2)
}

@(test)
test_v2_fix4_try_catch_caught_throw_not_early_exit :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.React_Rules_Of_Hooks)

	// Caught throw inside try-catch must NOT poison seen_early_exit -> 0 FP.
	ok_src := `
import { useState } from "react";

export function CaughtThrow({ a }: { a: boolean }) {
	let msg = "ok";
	try {
		if (a) throw new Error("boom");
	} catch {
		msg = "fallback";
	}
	const [x] = useState(msg);
	return <div>{x}</div>;
}
`
	bag_ok := _lint_tsx(t, ok_src, &cfg)
	defer diag.bag_destroy(&bag_ok)
	testing.expect_value(t, _count_code(&bag_ok, lint_core.DIAG_X_LINT_REACT_RULES_OF_HOOKS), 0)

	// Return in catch, return in try, rethrow in catch, and uncaught throw in try-finally MUST still fire X14801.
	bad_src := `
import { useState } from "react";

export function ReturnInCatch({ foo }: { foo: () => void }) {
	try {
		foo();
	} catch {
		return null;
	}
	const [x] = useState(0);
	return <div>{x}</div>;
}

export function ReturnInTry({ a }: { a: boolean }) {
	try {
		if (a) return null;
	} catch {
		// ignored
	}
	const [x] = useState(0);
	return <div>{x}</div>;
}

export function RethrowInCatch({ foo }: { foo: () => void }) {
	try {
		foo();
	} catch (e) {
		throw e;
	}
	const [x] = useState(0);
	return <div>{x}</div>;
}

export function UncaughtThrowTryFinally({ a }: { a: boolean }) {
	try {
		if (a) throw new Error("uncaught");
	} finally {
		// no catch
	}
	const [x] = useState(0);
	return <div>{x}</div>;
}
`
	bag_bad := _lint_tsx(t, bad_src, &cfg)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_REACT_RULES_OF_HOOKS), 4)
}

@(test)
test_v2_fix5_logical_assignment_branch_depth :: proc(t: ^testing.T) {
	cfg_hooks := _only_rule_cfg(.React_Rules_Of_Hooks)
	cfg_set := _only_rule_cfg(.React_No_Set_State_In_Render)

	hooks_src := `
import { useState, useRef } from "react";

export function BadShortCircuitHooks() {
	let a: any = null;
	let b: any = true;
	let c: any = false;
	const ref = useRef<any>(null);
	a ??= useState(0);
	b &&= useState(1);
	c ||= useState(2);
	ref.current ??= useState(3);
	return <div>{String(a)}{String(b)}{String(c)}</div>;
}
`
	bag_hooks := _lint_tsx(t, hooks_src, &cfg_hooks)
	defer diag.bag_destroy(&bag_hooks)
	testing.expect_value(t, _count_code(&bag_hooks, lint_core.DIAG_X_LINT_REACT_RULES_OF_HOOKS), 4)

	set_src := `
import { useState } from "react";

export function ConditionalAssignSetState({ cond }: { cond: any }) {
	const [x, setX] = useState(0);
	let a: any = cond;
	let b: any = cond;
	let c: any = cond;
	// Short-circuit RHS is conditional -> 0 FP on X14807
	a &&= setX(1);
	b ||= setX(2);
	c ??= setX(3);
	// Unconditional plain assignment -> MUST still fire X14807
	a = setX(4);
	return <div>{x}{String(a)}{String(b)}{String(c)}</div>;
}
`
	bag_set := _lint_tsx(t, set_src, &cfg_set)
	defer diag.bag_destroy(&bag_set)
	testing.expect_value(t, _count_code(&bag_set, lint_core.DIAG_X_LINT_REACT_NO_SET_STATE_IN_RENDER), 1)
}

@(test)
test_v2_fix6_exhaustive_deps_param_defaults_and_computed_keys :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.React_Exhaustive_Deps)

	bad_src := `
import { useCallback } from "react";

export function Comp({ fallback, keyName }: { fallback: number; keyName: string }) {
	const cb1 = useCallback((x = fallback) => x + 1, []);
	const cb2 = useCallback(({ [keyName]: val }: Record<string, number>) => val, []);
	const cb3 = useCallback((a: number, b = a + fallback) => b, []);
	const cb4 = useCallback(function(x = fallback, { [keyName]: val }: Record<string, number>) {
		return x + val;
	}, []);
	void [cb1, cb2, cb3, cb4];
	return <div />;
}
`
	bag_bad := _lint_tsx(t, bad_src, &cfg)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_REACT_EXHAUSTIVE_DEPS), 4)
	if len(bag_bad.items) == 4 {
		testing.expect_value(t, bag_bad.items[0].expected, "fallback")
		testing.expect_value(t, bag_bad.items[1].expected, "keyName")
		// cb3: `a` is an earlier formal param in cb_scope -> MUST NOT be reported; only `fallback`!
		testing.expect_value(t, bag_bad.items[2].expected, "fallback")
		testing.expect(t, strings.contains(bag_bad.items[3].expected, "fallback"))
		testing.expect(t, strings.contains(bag_bad.items[3].expected, "keyName"))
	}

	good_src := `
import { useCallback } from "react";

export function Comp({ fallback, keyName }: { fallback: number; keyName: string }) {
	const cb1 = useCallback((x = fallback) => x + 1, [fallback]);
	const cb2 = useCallback(({ [keyName]: val }: Record<string, number>) => val, [keyName]);
	const cb3 = useCallback((a: number, b = a + fallback) => b, [fallback]);
	void [cb1, cb2, cb3];
	return <div />;
}
`
	bag_good := _lint_tsx(t, good_src, &cfg)
	defer diag.bag_destroy(&bag_good)
	testing.expect_value(t, _count_code(&bag_good, lint_core.DIAG_X_LINT_REACT_EXHAUSTIVE_DEPS), 0)
}

@(test)
test_v2_fix7_linear_hotspots_blocks_sibling_keys_deep_member :: proc(t: ^testing.T) {
	// 7a: Nested blocks early-exit tracking stays accurate & linear
	cfg_hooks := _only_rule_cfg(.React_Rules_Of_Hooks)
	blocks_src := `
import { useState } from "react";
export function NestedBlocks({ cond }: { cond: boolean }) {
	{ { { { const a = 1; void a; } } } }
	const [ok] = useState(0);
	{ { { if (cond) return null; } } }
	const [bad] = useState(1);
	return <div>{ok}{bad}</div>;
}
`
	bag_blocks := _lint_tsx(t, blocks_src, &cfg_hooks)
	defer diag.bag_destroy(&bag_blocks)
	testing.expect_value(t, _count_code(&bag_blocks, lint_core.DIAG_X_LINT_REACT_RULES_OF_HOOKS), 1)

	// 7b: > 16 sibling keys spills to arena-backed map and detects duplicates of BOTH inline and spilled keys
	cfg_key := _only_rule_cfg(.React_Jsx_Key)
	b := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "export function ManyKeys() {\n\treturn <ul>\n")
	for i in 0 ..< 24 {
		strings.write_string(&b, "\t\t<li key=\"k")
		strings.write_int(&b, i)
		strings.write_string(&b, "\">x</li>\n")
	}
	// Duplicate of inline key "k2" and duplicate of spilled key "k20"
	strings.write_string(&b, "\t\t<li key=\"k2\">dup1</li>\n\t\t<li key=\"k20\">dup2</li>\n\t</ul>;\n}\n")

	bag_keys := _lint_tsx(t, strings.to_string(b), &cfg_key)
	defer diag.bag_destroy(&bag_keys)
	testing.expect_value(t, _count_code(&bag_keys, lint_core.DIAG_X_LINT_REACT_JSX_KEY), 2)

	// 7c: Deep static member chain (> 16 hops) still records root reactive binding in O(N)
	cfg_deps := _only_rule_cfg(.React_Exhaustive_Deps)
	deep_mem_src := `
import { useEffect } from "react";
export function DeepMember({ rootObj, getObj, argVal }: any) {
	useEffect(() => {
		const v1 = rootObj.a.b.c.d.e.f.g.h.i.j.k.l.m.n.o.p.q.r.s.t;
		const v2 = getObj(argVal).a.b.c.d.e.f.g.h.i.j.k.l.m.n.o.p.q.r.s.t;
		void [v1, v2];
	}, []);
	return <div />;
}
`
	bag_deps := _lint_tsx(t, deep_mem_src, &cfg_deps)
	defer diag.bag_destroy(&bag_deps)
	testing.expect_value(t, _count_code(&bag_deps, lint_core.DIAG_X_LINT_REACT_EXHAUSTIVE_DEPS), 1)
	if len(bag_deps.items) == 1 {
		exp := bag_deps.items[0].expected
		testing.expect(t, strings.contains(exp, "rootObj"))
		testing.expect(t, strings.contains(exp, "getObj"))
		testing.expect(t, strings.contains(exp, "argVal"))
	}
}

@(test)
test_v2_fix8_computed_ref_current_dep_and_non_standalone_nullish_assign :: proc(t: ^testing.T) {
	// 8a: Computed `ref["current"]` / `` ref[`current`] `` / `ref["current"].foo` in deps array flagged by X14808
	cfg_deps := _only_rule_cfg(.React_Exhaustive_Deps)
	dep_src :=
		"import { useEffect, useRef } from \"react\";\n" +
		"export function Comp() {\n" +
		"\tconst ref = useRef<any>(null);\n" +
		"\tuseEffect(() => {}, [ref[\"current\"]]);\n" +
		"\tuseEffect(() => {}, [ref[\"current\"].foo]);\n" +
		"\tuseEffect(() => {}, [ref[`current`]]);\n" +
		"\treturn <div />;\n" +
		"}\n"
	bag_deps := _lint_tsx(t, dep_src, &cfg_deps)
	defer diag.bag_destroy(&bag_deps)
	testing.expect_value(t, _count_code(&bag_deps, lint_core.DIAG_X_LINT_REACT_EXHAUSTIVE_DEPS), 3)

	// 8b: X14810 `ref.current ??=` ONLY exempt when standalone Expr_Stmt; NOT when value is read/returned/assigned
	cfg_refs := _only_rule_cfg(.React_No_Refs_During_Render)
	refs_src := `
import { useRef, useMemo } from "react";

function create() {
	return { id: 1 };
}

export function StandaloneLazyInit() {
	const r1 = useRef<any>(null);
	const r2 = useRef<any>(null);
	r1.current ??= create();
	r2["current"] ??= create();
	return <div />;
}

export function NonStandaloneLazyInit() {
	const r1 = useRef<any>(null);
	const r2 = useRef<any>(null);
	const r3 = useRef<any>(null);
	const v = (r1.current ??= create());
	const m = useMemo(() => (r2.current ??= create()), []);
	void [v, m];
	return (r3.current ??= create());
}
`
	bag_refs := _lint_tsx(t, refs_src, &cfg_refs)
	defer diag.bag_destroy(&bag_refs)
	testing.expect_value(t, _count_code(&bag_refs, lint_core.DIAG_X_LINT_REACT_NO_REFS_DURING_RENDER), 3)
}
