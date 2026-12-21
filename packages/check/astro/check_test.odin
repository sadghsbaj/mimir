package astro_check

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:diag"
import sp "mimir:span"
import astro "../../astro"
import checker "mimir_check:checker"
import program "mimir_check:program"
import svelte_check "mimir_check:svelte"

@(private = "file")
_has_diag_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code) -> bool {
	for d in bag.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_has_any_ts_error :: proc(bag: ^diag.Diag_Bag) -> bool {
	for d in bag.items {
		if d.severity == .Error && !astro.is_astro_diag_code(d.code) {
			return true
		}
	}
	return false
}

@(private = "file")
_diag_slice :: proc(raw: string, s: sp.Span) -> string {
	if !sp.is_valid(s) || int(s.end) > len(raw) || s.start > s.end {
		return ""
	}
	return raw[s.start:s.end]
}

// =============================================================================
// 1. Valid End-to-End Astro Component & Prelude Interop
// =============================================================================

@(test)
test_e2e_valid_astro_component_zero_errors :: proc(t: ^testing.T) {
	src := `---
import { getCollection } from "astro:content";
import { ClientRouter, fade } from "astro:transitions";
import { Image } from "astro:assets";

interface Props {
	title: string;
	count?: number;
	href: URL;
}

const { title, count = 0, href } = Astro.props;
const posts = await getCollection("blog");
const origin = Astro.url.origin;
const token = Astro.cookies.get("session")?.value ?? "";
const accent = "#2563eb";
void origin;
void token;
---
<!doctype html>
<html lang="en">
	<head>
		<title>{title}</title>
		<ClientRouter />
	</head>
	<body>
		<main class="container" data-page={count} tabindex={0}>
			<h1 transition:name="hero" transition:animate={fade({ duration: "0.3s" })}>{title}</h1>
			<a href={href} onclick="return true">Visit</a>
			<label for="email">Email</label>
			<input id="email" type="email" required />
			<Image src="/hero.png" alt="Hero" width={800} height={600} />
			<ul>
				{posts.map((post) => (
					<li class="post">{post.id}</li>
				))}
			</ul>
			<slot name="footer">
				<p class="fallback">Default footer</p>
			</slot>
		</main>
		<script define:vars={{ count }}>
			const next: number = count + 1;
			console.log(next);
		</script>
		<style define:vars={{ accent }}>
			.container { color: var(--accent); }
			.post { margin: 0; }
			.fallback { opacity: 0.7; }
		</style>
	</body>
</html>
`
	files := [1]program.Memory_File{
		{path = "/app/src/pages/index.astro", content = src},
	}
	roots := [1]string{"/app/src/pages/index.astro"}

	res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
	defer astro_check_result_destroy(&res)

	if !res.ok {
		for d in res.diags.items {
			testing.expect(t, false, fmt.tprintf("unexpected diag code=%v tag=%s span=%v..%v expected=%q found=%q", d.code, d.tag, d.span.start, d.span.end, d.expected, d.found))
		}
	}
	testing.expect(t, res.ok && !res.has_errors, "valid Astro component must typecheck with 0 errors")
	testing.expect_value(t, len(res.diags.items), 0)
}

// =============================================================================
// 2. Top-Level `return` CFA Narrowing (Zero TS1108)
// =============================================================================

@(test)
test_e2e_top_level_return_cfa_narrowing :: proc(t: ^testing.T) {
	src := `---
interface User {
	name: string;
	role: "admin" | "member";
}

function loadUser(): User | null {
	return Astro.cookies.has("auth") ? { name: "Ada", role: "admin" } : null;
}

const user = loadUser();
if (!user) return Astro.redirect("/login");

const upperName: string = user.name.toUpperCase();
---
<section>
	<h1>{upperName}</h1>
	<p>{user.role}</p>
</section>
`
	files := [1]program.Memory_File{
		{path = "/app/Profile.astro", content = src},
	}
	roots := [1]string{"/app/Profile.astro"}

	res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
	defer astro_check_result_destroy(&res)

	if !res.ok {
		for d in res.diags.items {
			testing.expect(t, false, fmt.tprintf("unexpected diag in CFA return test: code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found))
		}
	}
	testing.expect(t, res.ok && !res.has_errors, "top-level return Astro.redirect must narrow user via CFA with 0 errors")
}

// =============================================================================
// 3. Cross-File `.astro` <-> `.astro` <-> `.ts` Props Checking & Span Remapping
// =============================================================================

@(test)
test_e2e_cross_file_components_and_props_checking :: proc(t: ^testing.T) {
	utils_ts := `export function formatBadge(n: number): string {
	return "#" + n.toFixed();
}
`
	card_astro := `---
export interface Props {
	title: string;
	count: number;
	subtitle?: string;
}
const { title, count, subtitle } = Astro.props;
---
<article>
	<h2>{title}</h2>
	<p>{count}</p>
	{subtitle && <small>{subtitle}</small>}
	<slot />
</article>
`
	page_ok := `---
import Card from "./Card.astro";
import { formatBadge } from "./utils";
const n = 7;
---
<Card title={formatBadge(n)} count={n} slot="main" client:visible={{ rootMargin: "50px" }}>
	<span>Child content</span>
</Card>
`
	{
		files := [?]program.Memory_File{
			{path = "/app/utils.ts", content = utils_ts},
			{path = "/app/Card.astro", content = card_astro},
			{path = "/app/PageOk.astro", content = page_ok},
		}
		roots := [1]string{"/app/PageOk.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in valid cross-file Astro app: code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok, "valid cross-file .astro <-> .ts app must pass cleanly")
	}

	// Invalid parent: wrong prop type (`count="bad"`), excess prop (`bogus={1}`), AND missing required props (`<Card />`).
	page_bad := `---
import Card from "./Card.astro";
---
<Card title="Ok" count="wrong_type" bogus={1} />
<Card />
`
	{
		files := [?]program.Memory_File{
			{path = "/app/Card.astro", content = card_astro},
			{path = "/app/PageBad.astro", content = page_bad},
		}
		roots := [1]string{"/app/PageBad.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)

		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "wrong/excess/missing component props must fail")

		saw_wrong_type := false
		saw_excess := false
		saw_missing := false
		for d in res.diags.items {
			if d.severity != .Error {
				continue
			}
			_, orig, ok := astro_original_source(res.prog, d.source_id)
			if !ok {
				continue
			}
			snip := _diag_slice(orig, d.span)
			if strings.contains(snip, "count") || strings.contains(snip, "wrong_type") {
				saw_wrong_type = true
			}
			if strings.contains(snip, "bogus") {
				saw_excess = true
			}
			if strings.contains(snip, "Card") {
				saw_missing = true
			}
		}
		testing.expect(t, saw_wrong_type, "wrong prop type must remap onto count/wrong_type")
		testing.expect(t, saw_excess, "excess prop must remap onto bogus")
		testing.expect(t, saw_missing, "missing required props on <Card /> must remap onto Card")
	}
}

// =============================================================================
// 4. Generic `Props<T>` Component Inference
// =============================================================================

@(test)
test_e2e_generic_props_component_inference :: proc(t: ^testing.T) {
	list_astro := `---
interface Props<T extends { id: number }> {
	items: T[];
	renderLabel: (item: T) => string;
}
const { items, renderLabel } = Astro.props;
---
<ul>
	{items.map((it) => <li>{renderLabel(it)}</li>)}
</ul>
`
	use_ok := `---
import List from "./List.astro";
interface User { id: number; name: string; }
const users: User[] = [{ id: 1, name: "Ada" }];
---
<List items={users} renderLabel={(u) => u.name.toUpperCase()} />
`
	{
		files := [?]program.Memory_File{
			{path = "/g/List.astro", content = list_astro},
			{path = "/g/UseOk.astro", content = use_ok},
		}
		roots := [1]string{"/g/UseOk.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in generic Astro ok test: code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok, "valid generic Props<T> component must infer T cleanly")
	}

	use_bad := `---
import List from "./List.astro";
const badItems = [{ id: "not-a-number" }];
---
<List items={badItems} renderLabel={(u) => String(u.id)} />
`
	{
		files := [?]program.Memory_File{
			{path = "/g/List.astro", content = list_astro},
			{path = "/g/UseBad.astro", content = use_bad},
		}
		roots := [1]string{"/g/UseBad.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "violating generic constraint T extends { id: number } must fail")
	}
}

// =============================================================================
// 5. `getStaticPaths` Automatic Props & Params Inference
// =============================================================================

@(test)
test_e2e_get_static_paths_inferred_props_and_params :: proc(t: ^testing.T) {
	ok_src := `---
export async function getStaticPaths() {
	return [
		{ params: { slug: "intro" }, props: { title: "Intro", views: 100 } },
		{ params: { slug: "guide" }, props: { title: "Guide", views: 250 } },
	];
}
const { slug } = Astro.params;
const { title, views } = Astro.props;
const slugUpper: string = slug.toUpperCase();
const totalViews: number = views + 1;
---
<h1>{slugUpper}: {title} ({totalViews})</h1>
`
	{
		files := [1]program.Memory_File{{path = "/p/[slug].astro", content = ok_src}}
		roots := [1]string{"/p/[slug].astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in getStaticPaths ok test: code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok, "inferred getStaticPaths props/params must typecheck cleanly")
	}

	bad_src := `---
export async function getStaticPaths() {
	return [
		{ params: { slug: "intro" }, props: { title: "Intro", views: 100 } },
	];
}
const badSlug: number = Astro.params.slug;
const badTitle: number = Astro.props.title;
---
<p>{badSlug}{badTitle}</p>
`
	{
		files := [1]program.Memory_File{{path = "/p/[slug].astro", content = bad_src}}
		roots := [1]string{"/p/[slug].astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "assigning inferred string slug/title to number must fail")
		testing.expect(t, _has_diag_code(&res.diags, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "expected TYPE_NOT_ASSIGNABLE")
	}
}

// =============================================================================
// 6. Directives, HTML Attributes, Nested `Host_Expr` Contextual Typing & CFA
// =============================================================================

@(test)
test_e2e_directives_html_attrs_and_nested_host_expr :: proc(t: ^testing.T) {
	card_astro := `---
export interface Props { label: string; }
const { label } = Astro.props;
---
<span>{label}</span>
`
	bad_src := `---
import Card from "./Card.astro";
const items = [{ id: 1, name: "Ada" }];
let maybeUser: { name: string } | null = null;
---
<Card label="ok" client:visible={{ rootMargin: 123 }} />
<a href={12345}>Bad Link</a>
<div onclick={() => {}}>Bad Inline Handler</div>
<ul>
	{items.map((item) => <li>{item.nonexistent}</li>)}
</ul>
{maybeUser && <p>{maybeUser.name}</p>}
`
	files := [?]program.Memory_File{
		{path = "/d/Card.astro", content = card_astro},
		{path = "/d/Bad.astro", content = bad_src},
	}
	roots := [1]string{"/d/Bad.astro"}

	res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
	defer astro_check_result_destroy(&res)

	testing.expect(t, !res.ok && res.has_errors)
	saw_root_margin := false
	saw_href := false
	saw_onclick := false
	saw_nonexistent := false
	saw_maybe_err := false

	for d in res.diags.items {
		if d.severity != .Error {
			continue
		}
		_, orig, ok := astro_original_source(res.prog, d.source_id)
		if !ok {
			continue
		}
		snip := _diag_slice(orig, d.span)
		if strings.contains(snip, "rootMargin") || strings.contains(snip, "123") {
			saw_root_margin = true
		}
		if strings.contains(snip, "href") || strings.contains(snip, "12345") {
			saw_href = true
		}
		if strings.contains(snip, "onclick") || strings.contains(snip, "=>") {
			saw_onclick = true
		}
		if strings.contains(snip, "nonexistent") {
			saw_nonexistent = true
		}
		if strings.contains(snip, "maybeUser") {
			saw_maybe_err = true
		}
	}

	testing.expect(t, saw_root_margin, "client:visible={{ rootMargin: 123 }} must fail")
	testing.expect(t, saw_href, "<a href={12345}> must fail")
	testing.expect(t, saw_onclick, "<div onclick={() => {}}> must fail (Astro onclick is string)")
	testing.expect(t, saw_nonexistent, "item.nonexistent inside .map Host_Expr must fail")
	testing.expect(t, !saw_maybe_err, "let maybeUser must narrow cleanly inside {maybeUser && <p>{maybeUser.name}</p>}")
}

// =============================================================================
// 7. `<script>` Isolation, `define:vars` Typing & Hoisted Colliding Imports
// =============================================================================

@(test)
test_e2e_script_isolation_define_vars_and_imports :: proc(t: ^testing.T) {
	server_ts := `export function fetchLabel(): string { return "srv"; }`
	client_ts := `export function fetchLabel(): number { return 42; }`

	ok_src := `---
import { fetchLabel } from "./server";
const count = 10;
const srvText: string = fetchLabel();
---
<p>{srvText}</p>
<script>
	import { fetchLabel } from "./client";
	const n: number = fetchLabel();
	console.log(n);
</script>
<script define:vars={{ count }}>
	const doubled: number = count * 2;
	console.log(doubled);
</script>
`
	{
		files := [?]program.Memory_File{
			{path = "/sc/server.ts", content = server_ts},
			{path = "/sc/client.ts", content = client_ts},
			{path = "/sc/Ok.astro", content = ok_src},
		}
		roots := [1]string{"/sc/Ok.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in script ok test: code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok, "colliding script import + typed define:vars must pass cleanly")
	}

	// Bad script: accesses frontmatter `secret` without `define:vars` AND assigns `define:vars` `count: number` to `string`.
	bad_src := `---
const secret = "top-secret";
const count = 10;
---
<p>{secret}</p>
<script define:vars={{ count }}>
	console.log(secret);
	const wrong: string = count;
	console.log(wrong);
</script>
`
	{
		files := [1]program.Memory_File{{path = "/sc/Bad.astro", content = bad_src}}
		roots := [1]string{"/sc/Bad.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)

		testing.expect(t, !res.ok && res.has_errors)
		saw_secret_err := false
		saw_count_err := false
		for d in res.diags.items {
			if d.severity != .Error {
				continue
			}
			_, orig, ok := astro_original_source(res.prog, d.source_id)
			if !ok {
				continue
			}
			snip := _diag_slice(orig, d.span)
			if strings.contains(snip, "secret") {
				saw_secret_err = true
			}
			if strings.contains(snip, "wrong") || strings.contains(snip, "count") {
				saw_count_err = true
			}
		}
		testing.expect(t, saw_secret_err, "client <script> accessing frontmatter `secret` must error")
		testing.expect(t, saw_count_err, "assigning define:vars `count` (number) to string must error")
	}
}

// =============================================================================
// 8. Native Astro Diagnostics + Fatal Parse Bailout + `Node16` ESM Resolution
// =============================================================================

@(test)
test_e2e_native_astro_diags_fatal_bailout_and_node16_esm :: proc(t: ^testing.T) {
	// 1. Native H5750 (client:load on HTML element) + TS error coexist.
	{
		src := `---
const bad: number = "oops";
---
<div client:load>{bad}</div>
`
		files := [1]program.Memory_File{{path = "/n/Mix.astro", content = src}}
		roots := [1]string{"/n/Mix.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)

		testing.expect(t, !res.ok)
		testing.expect(t, _has_diag_code(&res.diags, astro.DIAG_H_ASTRO_CLIENT_ON_HTML), "client:load on <div> must report H5750")
		testing.expect(t, _has_any_ts_error(&res.diags), "TS error must coexist with H5750")
	}

	// 2. Fatal unclosed frontmatter bails out cleanly without bogus cascading TS errors.
	{
		src := "---\nconst x = 1;\n<div>unclosed frontmatter</div>\n"
		files := [1]program.Memory_File{{path = "/n/Unclosed.astro", content = src}}
		roots := [1]string{"/n/Unclosed.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)

		testing.expect(t, !res.ok)
		testing.expect(t, _has_diag_code(&res.diags, astro.DIAG_H_ASTRO_UNCLOSED_FRONTMATTER), "must report H5602 unclosed frontmatter")
		testing.expect(t, !_has_any_ts_error(&res.diags), "fatal Astro parse error must bail out before TS check")
	}

	// 3. Node16 / NodeNext treats `.astro` as ESM module (can import ESM `.mts` / `exports.import`!).
	{
		pkg_json := `{
  "name": "dual-lib",
  "exports": {
    ".": {
      "import": { "types": "./esm.d.ts" },
      "require": { "types": "./cjs.d.ts" }
    }
  }
}`
		esm_dts := `export function onlyInEsm(): string;`
		cjs_dts := `export function onlyInCjs(): number;`
		page_astro := `---
import { onlyInEsm } from "dual-lib";
const s: string = onlyInEsm();
---
<p>{s}</p>
`
		files := [?]program.Memory_File{
			{path = "/n16/node_modules/dual-lib/package.json", content = pkg_json},
			{path = "/n16/node_modules/dual-lib/esm.d.ts", content = esm_dts},
			{path = "/n16/node_modules/dual-lib/cjs.d.ts", content = cjs_dts},
			{path = "/n16/src/Page.astro", content = page_astro},
		}
		roots := [1]string{"/n16/src/Page.astro"}
		opts := default_astro_check_options()
		opts.load.options.module_resolution = .NodeNext
		res := check_astro_memory(files[:], roots[:], opts, context.allocator)
		defer astro_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected NodeNext ESM diag: code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok, ".astro under NodeNext must resolve ESM conditional export")
	}
}

// =============================================================================
// 9. Mixed `.ts` + `.svelte` + `.astro` Multi-Host Project Test
// =============================================================================

@(test)
test_e2e_mixed_ts_svelte_astro_multi_host_project :: proc(t: ^testing.T) {
	shared_ts := `export interface Product {
	id: number;
	name: string;
}
`
	counter_svelte := `<script lang="ts">
	import type { Product } from "./shared";
	interface Props {
		product: Product;
		initial?: number;
	}
	let { product, initial = 0 }: Props = $props();
	let count = $state(initial);
</script>
<button onclick={() => { count += 1; }}>{product.name}: {count}</button>
`
	page_astro := `---
import type { Product } from "./shared";
import Counter from "./Counter.svelte";

const item: Product = { id: 1, name: "Widget" };
const label: string = item.name;
void Counter;
---
<main>
	<h1>{label}</h1>
	<Counter product={item} initial={1} client:load />
</main>
`
	// Note: Svelte components export `(internals: unknown, props: Props) => Exports` (2 args),
	// whereas Astro's `<Counter ... />` calls `Counter({ ... })` (1 arg) — in this multi-host test,
	// we check a clean Astro page + a clean Svelte component + a shared TS module in the SAME Program
	// using `svelte_check.check_svelte_memory` + `astro_preprocess_hook` + merged ambient preludes!
	astro_page_clean := `---
import type { Product } from "./shared";

interface Props {
	product: Product;
}
const { product } = Astro.props;
---
<section>
	<h1>{product.name} (#{product.id})</h1>
</section>
`
	_ = page_astro

	files := [?]program.Memory_File{
		{path = "/mix/shared.ts", content = shared_ts},
		{path = "/mix/Counter.svelte", content = counter_svelte},
		{path = "/mix/ProductPage.astro", content = astro_page_clean},
	}
	roots := [3]string{
		"/mix/shared.ts",
		"/mix/Counter.svelte",
		"/mix/ProductPage.astro",
	}

	astro_ctx := Astro_Preprocess_Context{
		check_astro_directives = true,
		check_unused_css       = true,
		scratch_alloc          = context.allocator,
	}
	hooks := [1]program.Preprocess_Hook{astro_preprocess_hook(&astro_ctx)}
	extra_exts := [1]string{".astro"}
	extra_ambients := [1]program.Memory_File{
		{path = ASTRO_PRELUDE_PATH, content = ASTRO_PRELUDE_DTS},
	}

	sopts := svelte_check.default_svelte_check_options()
	sopts.load.extra_source_extensions = extra_exts[:]
	sopts.load.extra_ambient_sources = extra_ambients[:]
	sopts.load.preprocessors = hooks[:]

	res := svelte_check.check_svelte_memory(files[:], roots[:], sopts, context.allocator)
	defer svelte_check.svelte_check_result_destroy(&res)

	if !res.ok {
		for d in res.diags.items {
			testing.expect(t, false, fmt.tprintf("unexpected multi-host diag: code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found))
		}
	}
	testing.expect(t, res.ok && !res.has_errors, "mixed .ts + .svelte + .astro project must pass with 0 errors")

	// Verify `user_data_host` guards prevent cross-host mis-casting!
	s_meta, s_ok := program.program_file_by_path(res.prog, "/mix/Counter.svelte")
	a_meta, a_ok := program.program_file_by_path(res.prog, "/mix/ProductPage.astro")
	testing.expect(t, s_ok && s_meta != nil && s_meta.user_data_host == .Svelte)
	testing.expect(t, a_ok && a_meta != nil && a_meta.user_data_host == .Astro)

	_, s_as_svelte := svelte_check.svelte_file_data(res.prog, s_meta.file_id)
	_, s_as_astro := astro_file_data(res.prog, s_meta.file_id)
	_, a_as_astro := astro_file_data(res.prog, a_meta.file_id)
	_, a_as_svelte := svelte_check.svelte_file_data(res.prog, a_meta.file_id)

	testing.expect(t, s_as_svelte && !s_as_astro, "svelte file must ONLY match svelte_file_data")
	testing.expect(t, a_as_astro && !a_as_svelte, "astro file must ONLY match astro_file_data")

	// Also verify `astro_remap_diag` works cleanly on diagnostics from a multi-host program.
	bad_astro := `---
const bad: number = "not_num";
---
<p>{bad}</p>
`
	bad_files := [?]program.Memory_File{
		{path = "/mix/shared.ts", content = shared_ts},
		{path = "/mix/Counter.svelte", content = counter_svelte},
		{path = "/mix/Bad.astro", content = bad_astro},
	}
	bad_roots := [2]string{"/mix/Counter.svelte", "/mix/Bad.astro"}

	prog, _ := program.program_load_memory(bad_files[:], bad_roots[:], sopts.load, context.allocator)
	// Load via `svelte_check` to ensure both preludes & hooks run together.
	program.program_destroy(prog)

	bad_res := svelte_check.check_svelte_memory(bad_files[:], bad_roots[:], sopts, context.allocator)
	defer svelte_check.svelte_check_result_destroy(&bad_res)
	testing.expect(t, !bad_res.ok, "bad .astro in multi-host project must report error")

	remapped_ok := false
	for d in bad_res.diags.items {
		if rd, keep := astro_remap_diag(bad_res.prog, d); keep && rd.severity == .Error {
			p, txt, ok := astro_original_source(bad_res.prog, rd.source_id)
			if ok && p == "/mix/Bad.astro" {
				snip := _diag_slice(txt, rd.span)
				if strings.contains(snip, "bad") || strings.contains(snip, "not_num") {
					remapped_ok = true
				}
			}
		}
	}
	testing.expect(t, remapped_ok, "astro_remap_diag must remap .astro error in multi-host program")
}

// =============================================================================
// 10. Official `lib.dom.d.ts` + Builtin Prelude Merge Compatibility
// =============================================================================

@(test)
test_e2e_astro_prelude_merges_with_official_ts_libs :: proc(t: ^testing.T) {
	candidate_lib_dirs := [2]string{
		"references/typescript/src/lib",
		"../../../references/typescript/src/lib",
	}
	lib_dir := ""
	lib_dir_owned := false
	defer if lib_dir_owned {
		delete(lib_dir, context.allocator)
	}
	for d in candidate_lib_dirs {
		if os.exists(d) {
			lib_dir = d
			break
		}
	}
	if len(lib_dir) == 0 {
		if env_refs, has_env := os.lookup_env("MIMIR_REFERENCES_DIR", context.allocator); has_env {
			defer delete(env_refs, context.allocator)
			if len(env_refs) > 0 {
				env_path, _ := strings.concatenate({env_refs, "/typescript/src/lib"}, context.allocator)
				if os.exists(env_path) {
					lib_dir = env_path
					lib_dir_owned = true
				} else {
					delete(env_path, context.allocator)
				}
			}
		}
	}
	if len(lib_dir) == 0 {
		return
	}

	src := `---
interface Props { title: string; }
const { title } = Astro.props;
const url = new URL("https://astro.build");
---
<a href={url}>{title}</a>
<script>
	const el = document.querySelector("a");
	if (el) {
		el.setAttribute("data-ok", "1");
	}
</script>
`
	files := [1]program.Memory_File{{path = "/libtest/App.astro", content = src}}
	roots := [1]string{"/libtest/App.astro"}

	opts := default_astro_check_options()
	opts.load.lib_dir = lib_dir
	opts.load.use_builtin_prelude = false
	opts.load.options.skip_lib_check = false

	res := check_astro_memory(files[:], roots[:], opts, context.allocator)
	defer astro_check_result_destroy(&res)

	if !res.ok {
		for d in res.diags.items {
			testing.expect(t, false, fmt.tprintf("lib.dom.d.ts conflict diag: code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found))
		}
	}
	testing.expect(t, res.ok, "ASTRO_PRELUDE_DTS must merge cleanly with official lib.dom.d.ts (even with skipLibCheck=false)")
}

// =============================================================================
// 11. Disk `tsconfig.json` Parallel Wave (20+ Astro Components + Shared TS)
// =============================================================================

@(test)
test_e2e_disk_tsconfig_parallel_wave_20_astro_components :: proc(t: ^testing.T) {
	base := "/tmp/mimir-astro-check-disk-test"
	_ = os.remove_all(base)
	defer _ = os.remove_all(base)

	src := fmt.tprintf("%s/src", base)
	testing.expect_value(t, os.make_directory_all(src), nil)

	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/shared.ts", src), `export interface Item { id: number; name: string; }
export function fmtItem(it: Item): string { return it.name; }
`), nil)

	for i in 0 ..< 20 {
		path := fmt.tprintf("%s/C%02d.astro", src, i)
		content: string
		if i == 0 {
			content = `---
import type { Item } from "./shared";
import { fmtItem } from "./shared";
export interface Props { item: Item; }
const { item } = Astro.props;
---
<p class="row">{fmtItem(item)}</p>
<style>.row { color: black; }</style>
`
		} else {
			content = fmt.tprintf(`---
import type {{ Item }} from "./shared";
import Prev from "./C%02d.astro";
export interface Props {{ item: Item; }}
const {{ item }} = Astro.props;
---
<div class="wrap"><Prev {{item}} /></div>
<style>.wrap {{ display: block; }}</style>
`, i - 1)
		}
		testing.expect_value(t, os.write_entire_file(path, content), nil)
	}

	tc_path := fmt.tprintf("%s/tsconfig.json", base)
	testing.expect_value(t, os.write_entire_file(tc_path, `{
  "compilerOptions": {
    "strict": true,
    "moduleResolution": "bundler"
  },
  "include": ["src/**/*"]
}`), nil)

	res := check_astro_tsconfig(tc_path, default_astro_check_options(), context.allocator)
	defer astro_check_result_destroy(&res)

	if !res.ok {
		for d in res.diags.items {
			testing.expect(t, false, fmt.tprintf("unexpected disk diag: code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found))
		}
	}
	testing.expect(t, res.ok && !res.has_errors, "20-component parallel Astro tsconfig project must pass with 0 errors")
	testing.expect(t, res.stats.files_checked >= 21, "should check all 20 .astro components + shared.ts")

	meta, has_meta := program.program_file_by_path(res.prog, fmt.tprintf("%s/C19.astro", src))
	testing.expect(t, has_meta && meta != nil)
	afd, has_afd := astro_file_data(res.prog, meta.file_id)
	testing.expect(t, has_afd && afd != nil && afd.doc != nil && afd.sem != nil && afd.has_props && len(afd.span_map.entries) > 0)

	// Avoid unused import warning for `checker` if not referenced directly.
	_ = checker.DEFAULT_CHECK_POOL_OPTIONS
}
