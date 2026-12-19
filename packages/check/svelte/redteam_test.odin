#+vet explicit-allocators
package svelte_check

import "core:fmt"
import "core:strings"
import "core:testing"
import "mimir:diag"
import sp "mimir:span"
import svelte "../../svelte"
import program "mimir_check:program"

@(private = "file")
_rt_has_diag_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code) -> bool {
	for d in bag.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_rt_has_ts_error :: proc(bag: ^diag.Diag_Bag) -> bool {
	for d in bag.items {
		if d.severity == .Error && !svelte.is_svelte_diag_code(d.code) {
			return true
		}
	}
	return false
}

@(private = "file")
_rt_diag_slice :: proc(raw: string, s: sp.Span) -> string {
	if !sp.is_valid(s) || int(s.end) > len(raw) || s.start > s.end {
		return ""
	}
	return raw[s.start:s.end]
}

@(private = "file")
_rt_has_ts_error_matching :: proc(res: ^Svelte_Check_Result, target_path: string, needles: []string) -> bool {
	for d in res.diags.items {
		if d.severity != .Error || svelte.is_svelte_diag_code(d.code) {
			continue
		}
		path, orig, ok := svelte_original_source(res.prog, d.source_id)
		if !ok || path != target_path {
			continue
		}
		snip := _rt_diag_slice(orig, d.span)
		for needle in needles {
			if strings.contains(snip, needle) {
				return true
			}
		}
	}
	return false
}

@(private = "file")
_rt_dump_diags :: proc(t: ^testing.T, label: string, res: ^Svelte_Check_Result) {
	for d in res.diags.items {
		path, orig, ok := svelte_original_source(res.prog, d.source_id)
		snip := _rt_diag_slice(orig, d.span) if ok else ""
		testing.expect(
			t,
			false,
			fmt.tprintf(
				"[%s] diag path=%s code=%v sev=%v tag=%s span=%v..%v snip=%q expected=%q found=%q",
				label,
				path,
				d.code,
				d.severity,
				d.tag,
				d.span.start,
				d.span.end,
				snip,
				d.expected,
				d.found,
			),
		)
	}
}

// =============================================================================
// 1. Named + Default Import from `.svelte` (`<script module>` exports)
// =============================================================================

@(test)
test_redteam_01_module_script_named_and_default_imports :: proc(t: ^testing.T) {
	comp_svelte := `<script module lang="ts">
	export const VERSION: number = 5;
	export interface Meta {
		id: number;
		tag: string;
	}
</script>

<script lang="ts">
	interface Props {
		meta: Meta;
	}
	let { meta }: Props = $props();
</script>

<p>{meta.id}: {meta.tag} (v{VERSION})</p>
`

	// Valid consumption from a `.ts` file.
	ts_ok := `import Comp, { VERSION, type Meta } from "./Comp.svelte";

const v: number = VERSION;
const m: Meta = { id: v, tag: "ok" };
void Comp;
void m;
`

	// Invalid consumption from a `.ts` file (`VERSION` is `number`, not `string`).
	ts_bad := `import Comp, { VERSION, type Meta } from "./Comp.svelte";

const bad: string = VERSION;
const m: Meta = { id: 1, tag: "ok" };
void Comp;
void bad;
void m;
`

	// Valid consumption from another `.svelte` file.
	svelte_ok := `<script lang="ts">
	import Comp, { VERSION, type Meta } from "./Comp.svelte";

	const v: number = VERSION;
	const meta: Meta = { id: v, tag: "from-svelte" };
</script>

<Comp {meta} />
`

	// Invalid consumption from another `.svelte` file (`const bad: string = VERSION`).
	svelte_bad := `<script lang="ts">
	import Comp, { VERSION, type Meta } from "./Comp.svelte";

	const bad: string = VERSION;
	const meta: Meta = { id: 1, tag: bad };
</script>

<Comp {meta} />
`

	{
		files := [?]program.Memory_File{
			{path = "/rt1/Comp.svelte", content = comp_svelte},
			{path = "/rt1/ok.ts", content = ts_ok},
		}
		roots := [1]string{"/rt1/ok.ts"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			_rt_dump_diags(t, "rt1_ts_ok", &res)
		}
		testing.expect(t, res.ok && !res.has_errors, "valid default + named import from .svelte in .ts must pass")
	}

	{
		files := [?]program.Memory_File{
			{path = "/rt1/Comp.svelte", content = comp_svelte},
			{path = "/rt1/bad.ts", content = ts_bad},
		}
		roots := [1]string{"/rt1/bad.ts"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "assigning number VERSION to string in .ts must fail")
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt1/bad.ts", []string{"bad", "VERSION"}),
			"error in .ts must point to bad/VERSION",
		)
	}

	{
		files := [?]program.Memory_File{
			{path = "/rt1/Comp.svelte", content = comp_svelte},
			{path = "/rt1/UseOk.svelte", content = svelte_ok},
		}
		roots := [1]string{"/rt1/UseOk.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			_rt_dump_diags(t, "rt1_svelte_ok", &res)
		}
		testing.expect(t, res.ok && !res.has_errors, "valid default + named import from .svelte in .svelte must pass")
	}

	{
		files := [?]program.Memory_File{
			{path = "/rt1/Comp.svelte", content = comp_svelte},
			{path = "/rt1/UseBad.svelte", content = svelte_bad},
		}
		roots := [1]string{"/rt1/UseBad.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "assigning number VERSION to string in .svelte must fail")
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt1/UseBad.svelte", []string{"bad", "VERSION"}),
			"error in .svelte must remap to bad/VERSION",
		)
	}
}

// =============================================================================
// 2. Missing Required Prop & Excess/Unknown Prop on `<Child />`
// =============================================================================

@(test)
test_redteam_02_missing_required_and_excess_props :: proc(t: ^testing.T) {
	child_svelte := `<script lang="ts">
	interface Props {
		label: string;
		count: number;
	}
	let { label, count }: Props = $props();
</script>
<p>{label}: {count}</p>
`

	// Case 2a: missing required `count: number` with partial props.
	missing_partial := `<script lang="ts">
	import Child from "./Child.svelte";
</script>
<Child label="ok" />
`
	{
		files := [?]program.Memory_File{
			{path = "/rt2/Child.svelte", content = child_svelte},
			{path = "/rt2/MissingPartial.svelte", content = missing_partial},
		}
		roots := [1]string{"/rt2/MissingPartial.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "missing required prop `count` must fail")
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt2/MissingPartial.svelte", []string{"label", "Child"}),
			"missing required prop error must map into MissingPartial.svelte",
		)
	}

	// Case 2b: missing ALL required props (`<Child />` with empty `{}` props object).
	missing_all := `<script lang="ts">
	import Child from "./Child.svelte";
</script>
<Child />
`
	{
		files := [?]program.Memory_File{
			{path = "/rt2/Child.svelte", content = child_svelte},
			{path = "/rt2/MissingAll.svelte", content = missing_all},
		}
		roots := [1]string{"/rt2/MissingAll.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "<Child /> with zero props when required props exist must fail")
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt2/MissingAll.svelte", []string{"Child"}),
			"<Child /> missing props error must map onto Child tag",
		)
	}

	// Case 2b2: missing ALL required props with implicit children body (`<Child><p>hi</p></Child>`).
	missing_with_children := `<script lang="ts">
	import Child from "./Child.svelte";
</script>
<Child><p>hi</p></Child>
`
	{
		files := [?]program.Memory_File{
			{path = "/rt2/Child.svelte", content = child_svelte},
			{path = "/rt2/MissingChildren.svelte", content = missing_with_children},
		}
		roots := [1]string{"/rt2/MissingChildren.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "<Child><p>hi</p></Child> missing required props must fail")
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt2/MissingChildren.svelte", []string{"Child"}),
			"<Child><p>hi</p></Child> missing props error must map onto Child tag",
		)
	}

	// Case 2c: excess/unknown prop `bogusProp={true}`.
	excess_prop := `<script lang="ts">
	import Child from "./Child.svelte";
</script>
<Child label="ok" count={1} bogusProp={true} />
`
	{
		files := [?]program.Memory_File{
			{path = "/rt2/Child.svelte", content = child_svelte},
			{path = "/rt2/Excess.svelte", content = excess_prop},
		}
		roots := [1]string{"/rt2/Excess.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "excess prop `bogusProp` must fail")
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt2/Excess.svelte", []string{"bogusProp", "Child"}),
			"excess prop error must map onto bogusProp in Excess.svelte",
		)
	}
}

// =============================================================================
// 3. Event Handler Callback Parameter Type Mismatch
// =============================================================================

@(test)
test_redteam_03_event_handler_callback_param_mismatch :: proc(t: ^testing.T) {
	// Case 3a: DOM `<button onclick={(e: number) => void e}>Bad</button>`
	dom_bad := `<button onclick={(e: number) => void e}>Bad</button>
`
	{
		files := [?]program.Memory_File{
			{path = "/rt3/DomBad.svelte", content = dom_bad},
		}
		roots := [1]string{"/rt3/DomBad.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "DOM onclick with (e: number) must fail typecheck")
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt3/DomBad.svelte", []string{"onclick", "e: number", "button"}),
			"DOM onclick error must map into DomBad.svelte",
		)
	}

	// Case 3b: Component callback prop mismatch `<Child onSelect={(x: boolean) => void x} />`
	child_svelte := `<script lang="ts">
	interface Props {
		onSelect: (x: number) => void;
	}
	let { onSelect }: Props = $props();
</script>
<button onclick={() => onSelect(42)}>Pick</button>
`
	comp_bad := `<script lang="ts">
	import Child from "./Child.svelte";
</script>
<Child onSelect={(x: boolean) => void x} />
`
	{
		files := [?]program.Memory_File{
			{path = "/rt3/Child.svelte", content = child_svelte},
			{path = "/rt3/CompBad.svelte", content = comp_bad},
		}
		roots := [1]string{"/rt3/CompBad.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "component callback prop with (x: boolean) instead of (x: number) must fail")
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt3/CompBad.svelte", []string{"onSelect", "x: boolean", "Child"}),
			"component callback mismatch must map into CompBad.svelte",
		)
	}
}

// =============================================================================
// 4. `{@render}` Snippet Argument Type & Arity Checking
// =============================================================================

@(test)
test_redteam_04_render_snippet_arg_types_and_arity :: proc(t: ^testing.T) {
	// Valid call.
	ok_src := `{#snippet badge(label: string, count: number)}
	<span>{label}: {count}</span>
{/snippet}
{@render badge("ok", 1)}
`
	{
		files := [?]program.Memory_File{{path = "/rt4/Ok.svelte", content = ok_src}}
		roots := [1]string{"/rt4/Ok.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			_rt_dump_diags(t, "rt4_ok", &res)
		}
		testing.expect(t, res.ok && !res.has_errors, "valid {@render badge(\"ok\", 1)} must pass")
	}

	// Wrong arg types.
	bad_types := `{#snippet badge(label: string, count: number)}
	<span>{label}: {count}</span>
{/snippet}
{@render badge(123, "bad")}
`
	{
		files := [?]program.Memory_File{{path = "/rt4/BadTypes.svelte", content = bad_types}}
		roots := [1]string{"/rt4/BadTypes.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "{@render badge(123, \"bad\")} must fail")
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt4/BadTypes.svelte", []string{"123", "\"bad\"", "badge"}),
			"snippet wrong arg types must map onto {@render badge(...)}",
		)
	}

	// Wrong arity.
	bad_arity := `{#snippet badge(label: string, count: number)}
	<span>{label}: {count}</span>
{/snippet}
{@render badge("only-one")}
`
	{
		files := [?]program.Memory_File{{path = "/rt4/BadArity.svelte", content = bad_arity}}
		roots := [1]string{"/rt4/BadArity.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "{@render badge(\"only-one\")} must fail wrong arity")
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt4/BadArity.svelte", []string{"badge", "only-one"}),
			"snippet wrong arity error must map onto {@render badge(...)}",
		)
	}
}

// =============================================================================
// 5. `$store` Invalid Non-Store & Valid `Readable<T>` / `Writable<T>`
// =============================================================================

@(test)
test_redteam_05_store_auto_subscription_type_checks :: proc(t: ^testing.T) {
	// Case 5a: non-store value subscribed with `$notStore`.
	non_store := `<script lang="ts">
	const notStore = 42;
</script>
<p>{$notStore}</p>
`
	{
		files := [?]program.Memory_File{{path = "/rt5/NonStore.svelte", content = non_store}}
		roots := [1]string{"/rt5/NonStore.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "$notStore on number must fail TS check")
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt5/NonStore.svelte", []string{"$notStore", "notStore"}),
			"$notStore error must map back to $notStore in NonStore.svelte",
		)
	}

	// Case 5b: valid `writable(0)` / `readable("hi")` used in BOTH `<script>` and template.
	store_ok := `<script lang="ts">
	import { writable, readable } from "svelte/store";
	const countStore = writable(0);
	const msgStore = readable("hello");
	const okNum: number = $countStore;
	const okStr: string = $msgStore;
	void okNum;
	void okStr;
</script>
<p>{$countStore + 1} {$msgStore.toUpperCase()}</p>
`
	{
		files := [?]program.Memory_File{{path = "/rt5/StoreOk.svelte", content = store_ok}}
		roots := [1]string{"/rt5/StoreOk.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			_rt_dump_diags(t, "rt5_store_ok", &res)
		}
		testing.expect(t, res.ok && !res.has_errors, "valid Readable/Writable $store usage in script and template must pass")
	}

	// Case 5c: `writable(0)` assigned to `string` in `<script>`.
	store_bad := `<script lang="ts">
	import { writable } from "svelte/store";
	const countStore = writable(0);
	const bad: string = $countStore;
	void bad;
</script>
<p>{$countStore}</p>
`
	{
		files := [?]program.Memory_File{{path = "/rt5/StoreBad.svelte", content = store_bad}}
		roots := [1]string{"/rt5/StoreBad.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "const bad: string = $countStore must fail (number -> string)")
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt5/StoreBad.svelte", []string{"bad", "$countStore"}),
			"store assignment mismatch must map onto bad/$countStore",
		)
	}
}

// =============================================================================
// 6. `bind:this` Calling Invalid Method / Assigning Incompatible Component Exports
// =============================================================================

@(test)
test_redteam_06_bind_this_component_exports :: proc(t: ^testing.T) {
	child_svelte := `<script lang="ts">
	export function focus(): void {}
</script>
<div>child</div>
`

	// Valid: `let ref: any` and `let typedRef: { focus(): void } | undefined`.
	parent_ok := `<script lang="ts">
	import Child from "./Child.svelte";
	let anyRef: any = $state(undefined);
	let typedRef: { focus(): void } | undefined = $state(undefined);
	function run() {
		typedRef?.focus();
		void anyRef;
	}
</script>
<Child bind:this={anyRef} />
<Child bind:this={typedRef} />
<button onclick={run}>Go</button>
`
	{
		files := [?]program.Memory_File{
			{path = "/rt6/Child.svelte", content = child_svelte},
			{path = "/rt6/ParentOk.svelte", content = parent_ok},
		}
		roots := [1]string{"/rt6/ParentOk.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			_rt_dump_diags(t, "rt6_ok", &res)
		}
		testing.expect(t, res.ok && !res.has_errors, "valid bind:this to any and { focus(): void } | undefined must pass")
	}

	// Invalid: `let badRef: { missing(): void } | undefined; <Child bind:this={badRef} />`
	parent_bad := `<script lang="ts">
	import Child from "./Child.svelte";
	let badRef: { missing(): void } | undefined = $state(undefined);
	function run() {
		badRef?.missing();
	}
</script>
<Child bind:this={badRef} />
<button onclick={run}>Go</button>
`
	{
		files := [?]program.Memory_File{
			{path = "/rt6/Child.svelte", content = child_svelte},
			{path = "/rt6/ParentBad.svelte", content = parent_bad},
		}
		roots := [1]string{"/rt6/ParentBad.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "incompatible bind:this target { missing(): void } must fail")
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt6/ParentBad.svelte", []string{"badRef"}),
			"bind:this error must map onto badRef",
		)
	}

	// Invalid method call on typed `ComponentExports<typeof Child>` ref.
	parent_bad_call := `<script lang="ts">
	import type { ComponentExports } from "svelte";
	import Child from "./Child.svelte";
	let ref: ComponentExports<typeof Child> | undefined = $state(undefined);
	function run() {
		ref?.focus();
		ref?.doesNotExist();
	}
</script>
<Child bind:this={ref} />
<button onclick={run}>Go</button>
`
	{
		files := [?]program.Memory_File{
			{path = "/rt6/Child.svelte", content = child_svelte},
			{path = "/rt6/ParentBadCall.svelte", content = parent_bad_call},
		}
		roots := [1]string{"/rt6/ParentBadCall.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "calling missing method on ComponentExports<typeof Child> must fail")
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt6/ParentBadCall.svelte", []string{"doesNotExist"}),
			"missing method error must map onto doesNotExist",
		)
	}
}

// =============================================================================
// 7. Unresolved `.svelte` Import (`import Ghost from "./Ghost.svelte"`)
// =============================================================================

@(test)
test_redteam_07_unresolved_svelte_import :: proc(t: ^testing.T) {
	src := `<script lang="ts">
	import Ghost from "./Ghost.svelte";
</script>
<Ghost />
`
	files := [?]program.Memory_File{{path = "/rt7/App.svelte", content = src}}
	roots := [1]string{"/rt7/App.svelte"}
	res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
	defer svelte_check_result_destroy(&res)

	testing.expect(t, !res.ok && res.has_errors, "unresolved ./Ghost.svelte import must fail")
	testing.expect(
		t,
		_rt_has_diag_code(&res.diags, diag.DIAG_T_CANNOT_FIND_MODULE),
		"must report DIAG_T_CANNOT_FIND_MODULE for missing ./Ghost.svelte",
	)

	mapped_to_specifier := false
	for d in res.diags.items {
		if d.code != diag.DIAG_T_CANNOT_FIND_MODULE {
			continue
		}
		path, orig, ok := svelte_original_source(res.prog, d.source_id)
		if ok && path == "/rt7/App.svelte" {
			snip := _rt_diag_slice(orig, d.span)
			if strings.contains(snip, "./Ghost.svelte") {
				mapped_to_specifier = true
			}
		}
	}
	testing.expect(t, mapped_to_specifier, "DIAG_T_CANNOT_FIND_MODULE must map to \"./Ghost.svelte\" inside App.svelte")
}

// =============================================================================
// 8. Empty / Style-Only / JS-Only / Legacy Svelte 4 `export let` Components
// =============================================================================

@(test)
test_redteam_08_empty_style_only_js_only_and_legacy_export_let :: proc(t: ^testing.T) {
	// 8a: Empty `.svelte`
	{
		files := [?]program.Memory_File{{path = "/rt8/Empty.svelte", content = ""}}
		roots := [1]string{"/rt8/Empty.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			_rt_dump_diags(t, "rt8_empty", &res)
		}
		testing.expect(t, res.ok && !res.has_errors, "empty .svelte component must pass cleanly")
	}

	// 8b: Style-only `.svelte` (unused CSS H5250, no crash)
	{
		files := [?]program.Memory_File{{path = "/rt8/StyleOnly.svelte", content = "<style>.a { color: red; }</style>"}}
		roots := [1]string{"/rt8/StyleOnly.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(
			t,
			_rt_has_diag_code(&res.diags, svelte.DIAG_H_SVELTE_CSS_UNUSED_SELECTOR),
			"style-only .svelte must report H5250 unused CSS",
		)
		testing.expect(t, !_rt_has_ts_error(&res.diags), "style-only .svelte must not produce TS errors")
	}

	// 8c: JS-only (no `lang="ts"`)
	{
		files := [?]program.Memory_File{{path = "/rt8/JsOnly.svelte", content = "<script>let x = 1;</script><p>{x}</p>"}}
		roots := [1]string{"/rt8/JsOnly.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			_rt_dump_diags(t, "rt8_js_only", &res)
		}
		testing.expect(t, res.ok && !res.has_errors, "JS-only .svelte must pass with 0 errors")
	}

	// 8d: Legacy Svelte 4 `export let` consumed by parent
	legacy_svelte := `<script lang="ts">
	export let name: string;
	export let count = 1;
</script>
<p>{name} {count}</p>
`
	parent_ok := `<script lang="ts">
	import Legacy from "./Legacy.svelte";
</script>
<Legacy name="hi" />
<Legacy name="hi" count={2} />
`
	parent_bad_name := `<script lang="ts">
	import Legacy from "./Legacy.svelte";
</script>
<Legacy name={123} />
`
	parent_bad_count := `<script lang="ts">
	import Legacy from "./Legacy.svelte";
</script>
<Legacy name="hi" count="not-a-number" />
`

	{
		files := [?]program.Memory_File{
			{path = "/rt8/Legacy.svelte", content = legacy_svelte},
			{path = "/rt8/ParentOk.svelte", content = parent_ok},
		}
		roots := [1]string{"/rt8/ParentOk.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			_rt_dump_diags(t, "rt8_legacy_ok", &res)
		}
		testing.expect(t, res.ok && !res.has_errors, "valid <Legacy name=\"hi\" /> must pass cleanly")
	}

	{
		files := [?]program.Memory_File{
			{path = "/rt8/Legacy.svelte", content = legacy_svelte},
			{path = "/rt8/ParentBadName.svelte", content = parent_bad_name},
		}
		roots := [1]string{"/rt8/ParentBadName.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "<Legacy name={123} /> must fail TS check")
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt8/ParentBadName.svelte", []string{"name", "123", "Legacy"}),
			"<Legacy name={123} /> error must map into ParentBadName.svelte",
		)
	}

	{
		files := [?]program.Memory_File{
			{path = "/rt8/Legacy.svelte", content = legacy_svelte},
			{path = "/rt8/ParentBadCount.svelte", content = parent_bad_count},
		}
		roots := [1]string{"/rt8/ParentBadCount.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "<Legacy name=\"hi\" count=\"not-a-number\" /> must fail TS check")
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt8/ParentBadCount.svelte", []string{"count", "not-a-number", "Legacy"}),
			"<Legacy name=\"hi\" count=\"not-a-number\" /> error must map into ParentBadCount.svelte",
		)
	}
}

// =============================================================================
// 9. Malformed / Pathological Svelte Recovery (ASan & Leak Torture Test)
// =============================================================================

@(test)
test_redteam_09_malformed_and_pathological_recovery :: proc(t: ^testing.T) {
	// Build a deeply nested `{#if true}<div>...</div>{/if}` (600 levels, beyond `_MAX_LOWER_DEPTH`).
	deep_b := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&deep_b)
	for _ in 0 ..< 600 {
		strings.write_string(&deep_b, "{#if true}<div>")
	}
	strings.write_string(&deep_b, "leaf")
	for _ in 0 ..< 600 {
		strings.write_string(&deep_b, "</div>{/if}")
	}
	deep_src := strings.to_string(deep_b)

	cases := [?]struct {
		path:    string,
		content: string,
	}{
		{path = "/rt9/unclosed_if.svelte", content = "<script lang=\"ts\">let x = true;</script>{#if x}<p>hi"},
		{path = "/rt9/unclosed_script.svelte", content = "<script lang=\"ts\">const a: number = 1;"},
		{path = "/rt9/broken_each.svelte", content = "{#each as , (}<p>{item}</p>{/each}"},
		{path = "/rt9/deep.svelte", content = deep_src},
		{path = "/rt9/empty_expr.svelte", content = "<p>{}</p><p>{   }</p><div a={}></div>"},
		{path = "/rt9/invalid_type_tag.svelte", content = "{type Foo = number}<p>hi</p>"},
		{path = "/rt9/garbage_blocks.svelte", content = "{#await}{:then}{:catch}{/if}{/each}{@render}{@const}{const}{let}"},
		{path = "/rt9/broken_generics.svelte", content = "<script lang=\"ts\" generics=\"T extends {\">let x = $props();</script><p>{x}</p>"},
	}

	for c in cases {
		files := [1]program.Memory_File{{path = c.path, content = c.content}}
		roots := [1]string{c.path}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		// Must complete without crashing, hanging, or leaking memory.
		testing.expect(t, res.prog != nil, fmt.tprintf("program should still load for malformed case %s", c.path))
		svelte_check_result_destroy(&res)
	}
}

// =============================================================================
// 10. Control-Flow Narrowing Outside vs Inside `{#if}` + `{const}`/`{let}`
// =============================================================================

@(test)
test_redteam_10_cfa_narrowing_and_const_let_tags :: proc(t: ^testing.T) {
	// Inside `{#if u !== null}{u.name}{/if}` passes; outside `{u.name}` MUST fail!
	cfa_ok := `<script lang="ts">
	let u: { name: string } | null = null;
</script>
{#if u !== null}
	<p>{u.name}</p>
{/if}
`
	{
		files := [?]program.Memory_File{{path = "/rt10/CfaOk.svelte", content = cfa_ok}}
		roots := [1]string{"/rt10/CfaOk.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			_rt_dump_diags(t, "rt10_cfa_ok", &res)
		}
		testing.expect(t, res.ok && !res.has_errors, "u.name inside {#if u !== null} must pass")
	}

	cfa_bad := `<script lang="ts">
	let u: { name: string } | null = null;
</script>
{#if u !== null}
	<p>{u.name}</p>
{/if}
<p>{u.name}</p>
`
	{
		files := [?]program.Memory_File{{path = "/rt10/CfaBad.svelte", content = cfa_bad}}
		roots := [1]string{"/rt10/CfaBad.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "u.name outside {#if u !== null} must fail")
		// Verify the error maps specifically to the second `{u.name}` (after `{/if}`), not the first one.
		endif_pos := strings.index(cfa_bad, "{/if}")
		testing.expect(t, endif_pos >= 0)
		mapped_outside := false
		for d in res.diags.items {
			if d.severity == .Error && !svelte.is_svelte_diag_code(d.code) && int(d.span.start) > endif_pos {
				mapped_outside = true
			}
		}
		testing.expect(t, mapped_outside, "null-deref error must point specifically to u.name outside {#if}")
	}

	// `{const x: number = "bad"}` and `{let y: string = 123}` -> MUST fail mapped to `.svelte`!
	const_let_bad := `{#if true}
	{const x: number = "bad"}
	{let y: string = 123}
	<p>{x} {y}</p>
{/if}
`
	{
		files := [?]program.Memory_File{{path = "/rt10/ConstLetBad.svelte", content = const_let_bad}}
		roots := [1]string{"/rt10/ConstLetBad.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "{const x: number = \"bad\"} must fail")
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt10/ConstLetBad.svelte", []string{"x", "\"bad\""}),
			"{const} type error must map into ConstLetBad.svelte",
		)
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt10/ConstLetBad.svelte", []string{"y", "123"}),
			"{let} type error must map into ConstLetBad.svelte",
		)
	}
}

// =============================================================================
// 11. `Svelte_Check_Options` Flags (`check_unused_css`, `check_svelte_runes`)
// =============================================================================

@(test)
test_redteam_11_options_flags_suppress_css_and_runes :: proc(t: ^testing.T) {
	bad_mod := `export function bad() {
	const p = $props();
	return p;
}
`
	comp_src := `<script lang="ts">
	import { bad } from "./bad.svelte";
	void bad;
</script>
<div class="used">hi</div>
<style>
	.used { color: blue; }
	.unused { color: red; }
</style>
`
	files := [?]program.Memory_File{
		{path = "/rt11/bad.svelte.ts", content = bad_mod},
		{path = "/rt11/Comp.svelte", content = comp_src},
	}
	roots := [1]string{"/rt11/Comp.svelte"}

	// Baseline: both H5250 and H5150 reported.
	{
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, _rt_has_diag_code(&res.diags, svelte.DIAG_H_SVELTE_CSS_UNUSED_SELECTOR), "baseline reports H5250")
		testing.expect(t, _rt_has_diag_code(&res.diags, svelte.DIAG_H_SVELTE_RUNE_INVALID_USAGE), "baseline reports H5150")
	}

	// `check_unused_css = false` suppresses H5250 while keeping H5150.
	{
		opts := default_svelte_check_options()
		opts.check_unused_css = false
		res := check_svelte_memory(files[:], roots[:], opts, context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !_rt_has_diag_code(&res.diags, svelte.DIAG_H_SVELTE_CSS_UNUSED_SELECTOR), "check_unused_css=false must suppress H5250")
		testing.expect(t, _rt_has_diag_code(&res.diags, svelte.DIAG_H_SVELTE_RUNE_INVALID_USAGE), "H5150 should still be reported")
	}

	// `check_svelte_runes = false` suppresses H5150 while keeping H5250.
	{
		opts := default_svelte_check_options()
		opts.check_svelte_runes = false
		res := check_svelte_memory(files[:], roots[:], opts, context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, _rt_has_diag_code(&res.diags, svelte.DIAG_H_SVELTE_CSS_UNUSED_SELECTOR), "H5250 should still be reported")
		testing.expect(t, !_rt_has_diag_code(&res.diags, svelte.DIAG_H_SVELTE_RUNE_INVALID_USAGE), "check_svelte_runes=false must suppress H5150")
	}

	// Both disabled -> clean pass (0 diagnostics).
	{
		opts := default_svelte_check_options()
		opts.check_unused_css = false
		opts.check_svelte_runes = false
		res := check_svelte_memory(files[:], roots[:], opts, context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			_rt_dump_diags(t, "rt11_both_off", &res)
		}
		testing.expect(t, res.ok && len(res.diags.items) == 0, "disabling both flags must suppress H5250 and H5150")
	}
}

// =============================================================================
// 12. Component with ZERO `$bindable()` Props Rejects ANY `bind:foo`
// =============================================================================

@(test)
test_redteam_12_zero_bindables_rejects_any_bind :: proc(t: ^testing.T) {
	no_bind := `<script lang="ts">
	let { title }: { title: string } = $props();
</script>
<h1>{title}</h1>
`
	parent_bad := `<script lang="ts">
	import NoBind from "./NoBind.svelte";
	let t = $state("hello");
</script>
<NoBind bind:title={t} />
`
	files := [?]program.Memory_File{
		{path = "/rt12/NoBind.svelte", content = no_bind},
		{path = "/rt12/Parent.svelte", content = parent_bad},
	}
	roots := [1]string{"/rt12/Parent.svelte"}
	res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
	defer svelte_check_result_destroy(&res)

	testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "component with 0 $bindable() props must reject bind:title")
	testing.expect(
		t,
		_rt_has_ts_error_matching(&res, "/rt12/Parent.svelte", []string{"bind:title"}),
		"non-bindable error must map directly to bind:title",
	)
}

// =============================================================================
// 13. Extra Red-Team Probes: DOM aria-/data- + bind:this, Generic 0-Bindable,
//     Invalid HTML Attr Literal, Non-Iterable {#each}, {#await} Mismatch
// =============================================================================

@(test)
test_redteam_13_dom_aria_data_attrs_and_strict_element_typing :: proc(t: ^testing.T) {
	// 13a: `<input aria-label="..." data-testid="..." bind:this={inputEl} />` must preserve HTMLInputElement!
	aria_ok := `<script lang="ts">
	let inputEl: HTMLInputElement | undefined = $state(undefined);
	function focusIt() {
		void inputEl?.value;
	}
</script>
<input type="text" aria-label="User name" data-testid="user-input" bind:this={inputEl} />
<button onclick={focusIt}>Go</button>
`
	{
		files := [?]program.Memory_File{{path = "/rt13/AriaOk.svelte", content = aria_ok}}
		roots := [1]string{"/rt13/AriaOk.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			_rt_dump_diags(t, "rt13_aria_ok", &res)
		}
		testing.expect(t, res.ok && !res.has_errors, "input with aria-label/data-testid and bind:this={HTMLInputElement} must pass")
	}

	// 13b: `<button type="bogus">` must fail (not silently fall back to Record<string, any> overload!).
	bad_btn_type := `<button type="bogus">Hi</button>
`
	{
		files := [?]program.Memory_File{{path = "/rt13/BadBtn.svelte", content = bad_btn_type}}
		roots := [1]string{"/rt13/BadBtn.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "<button type=\"bogus\"> must fail strict button attribute check")
	}

	// 13c: `<button data-testid="b" onclick={(e: number) => void e}>` must still catch onclick mismatch.
	bad_data_onclick := `<button data-testid="b" onclick={(e: number) => void e}>Bad</button>
`
	{
		files := [?]program.Memory_File{{path = "/rt13/BadDataClick.svelte", content = bad_data_onclick}}
		roots := [1]string{"/rt13/BadDataClick.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "button with data-testid and bad onclick must fail")
	}

	// 13d: `data-*` attribute expression must still be typechecked (`undeclaredVar` fails).
	bad_data_expr := `<div data-id={undeclaredVar}>hi</div>
`
	{
		files := [?]program.Memory_File{{path = "/rt13/BadDataExpr.svelte", content = bad_data_expr}}
		roots := [1]string{"/rt13/BadDataExpr.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "data-id={undeclaredVar} must still report TS error")
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt13/BadDataExpr.svelte", []string{"undeclaredVar"}),
			"data-id error must map onto undeclaredVar",
		)
	}

	// 13e: Custom web component element `<my-widget foo="bar" />` passes via fallback overload.
	custom_el := `<my-widget foo="bar" onclick={(e) => void e.clientX}>ok</my-widget>
`
	{
		files := [?]program.Memory_File{{path = "/rt13/CustomEl.svelte", content = custom_el}}
		roots := [1]string{"/rt13/CustomEl.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			_rt_dump_diags(t, "rt13_custom_el", &res)
		}
		testing.expect(t, res.ok && !res.has_errors, "custom element with arbitrary attrs must pass cleanly")
	}
}

@(test)
test_redteam_14_generic_zero_bindables_and_each_await_errors :: proc(t: ^testing.T) {
	// 14a: Generic component with ZERO `$bindable()` rejects `bind:items`.
	gen_no_bind := `<script lang="ts" generics="T">
	interface Props { items: T[]; }
	let { items }: Props = $props();
</script>
{#each items as item}
	<span>{String(item)}</span>
{/each}
`
	gen_parent := `<script lang="ts">
	import Gen from "./Gen.svelte";
	let list = $state([1, 2, 3]);
</script>
<Gen bind:items={list} />
`
	{
		files := [?]program.Memory_File{
			{path = "/rt14/Gen.svelte", content = gen_no_bind},
			{path = "/rt14/Parent.svelte", content = gen_parent},
		}
		roots := [1]string{"/rt14/Parent.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "generic component with 0 $bindable() must reject bind:items")
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt14/Parent.svelte", []string{"bind:items"}),
			"generic non-bindable error must map to bind:items",
		)
	}

	// 14b: Non-iterable `{#each}` and `{#await}` resolved type mismatch.
	each_await_bad := `<script lang="ts">
	const notIterable = 42;
	const p = Promise.resolve(123);
	function takeStr(s: string) { void s; }
</script>
{#each notIterable as x}
	<p>{x}</p>
{/each}
{#await p then val}
	<p>{takeStr(val)}</p>
{/await}
`
	{
		files := [?]program.Memory_File{{path = "/rt14/EachAwait.svelte", content = each_await_bad}}
		roots := [1]string{"/rt14/EachAwait.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _rt_has_ts_error(&res.diags), "non-iterable #each and #await type mismatch must fail")
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt14/EachAwait.svelte", []string{"notIterable"}),
			"non-iterable #each error must map onto notIterable",
		)
		testing.expect(
			t,
			_rt_has_ts_error_matching(&res, "/rt14/EachAwait.svelte", []string{"val", "takeStr"}),
			"#await resolved type mismatch must map onto val/takeStr",
		)
	}

	// 14c: Valid `{#each}` over `Set<string>`, `Map<string, number>`, and `{ length: 3 }`.
	each_iterables_ok := `<script lang="ts">
	const names = new Set<string>(["a", "b"]);
	const scores = new Map<string, number>([["a", 1]]);
	function takeStr(s: string) { void s; }
	function takeNum(n: number) { void n; }
</script>
{#each names as name}
	<p>{takeStr(name)}</p>
{/each}
{#each scores as [k, v]}
	<p>{takeStr(k)} {takeNum(v)}</p>
{/each}
{#each { length: 3 }}
	<hr />
{/each}
`
	{
		files := [?]program.Memory_File{{path = "/rt14/EachIterOk.svelte", content = each_iterables_ok}}
		roots := [1]string{"/rt14/EachIterOk.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			_rt_dump_diags(t, "rt14_each_iter_ok", &res)
		}
		testing.expect(t, res.ok && !res.has_errors, "{#each} over Set, Map, and { length: N } must typecheck cleanly")
	}
}
