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

	// SolidJS in .tsx -> .JSX active for JSX nodes, .Hooks blocked by solid-js import!
	testing.expect_value(
		t,
		_parse_and_classify(t, `import { createSignal } from "solid-js"; export function App() { const [c] = createSignal(0); return <div>{c()}</div>; }`, true),
		React_Run_Mode{.JSX},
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
