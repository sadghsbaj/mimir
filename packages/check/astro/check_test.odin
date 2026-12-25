package astro_check

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:diag"
import "mimir:source"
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
---
<main>
	<h1>{label}</h1>
	<Counter product={item} initial={1} client:load />
</main>
`

	files := [?]program.Memory_File{
		{path = "/mix/shared.ts", content = shared_ts},
		{path = "/mix/Counter.svelte", content = counter_svelte},
		{path = "/mix/ProductPage.astro", content = page_astro},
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

// =============================================================================
// 12. Multi-Host Svelte 5 Islands in `.astro` (Valid, Invalid, Missing, Excess, Zero-Prop, Generic, External, Mixed TSX)
// =============================================================================

@(private = "file")
_check_astro_with_svelte_memory :: proc(
	files: []program.Memory_File,
	root_paths: []string,
	jsx_mode := false,
) -> Astro_Check_Result {
	svelte_ctx := svelte_check.Svelte_Preprocess_Context{
		check_svelte_runes = true,
		check_unused_css   = true,
		scratch_alloc      = context.allocator,
	}
	hooks := [1]program.Preprocess_Hook{svelte_check.svelte_preprocess_hook(&svelte_ctx)}
	exts := [2]string{".astro", ".svelte"}
	amb := [1]program.Memory_File{
		{path = svelte_check.SVELTE5_PRELUDE_PATH, content = svelte_check.SVELTE5_PRELUDE_DTS},
	}

	opts := default_astro_check_options()
	opts.load.extra_source_extensions = exts[:]
	opts.load.extra_ambient_sources = amb[:]
	opts.load.preprocessors = hooks[:]
	if jsx_mode {
		opts.load.options.jsx = .Preserve
		opts.load.options.present += {.Jsx}
	}

	return check_astro_memory(files, root_paths, opts, context.allocator)
}

@(test)
test_e2e_svelte5_islands_in_astro_props_validation :: proc(t: ^testing.T) {
	counter_svelte := `<script lang="ts">
	interface Props {
		initialCount: number;
		label?: string;
	}
	let { initialCount, label = "Count" }: Props = $props();
	let count = $state(initialCount);
</script>
<button onclick={() => { count += 1; }}>{label}: {count}</button>
`
	badge_svelte := `<script lang="ts">
	const tag = $state("Live");
</script>
<span>{tag}</span>
`
	slot_panel_svelte := `<script lang="ts">
	import type { Snippet } from "svelte";
	interface Props {
		title: string;
		children: Snippet;
		subtitle?: Snippet;
	}
	let { title, children, subtitle }: Props = $props();
</script>
<section>
	<h2>{title}</h2>
	{@render children()}
	{#if subtitle}{@render subtitle()}{/if}
</section>
`
	generic_list_svelte := `<script lang="ts" generics="T extends { id: number }">
	interface Props {
		items: T[];
		format: (item: T) => string;
	}
	let { items, format }: Props = $props();
</script>
<ul>
	{#each items as it (it.id)}
		<li>{format(it)}</li>
	{/each}
</ul>
`

	// 1. Valid Svelte 5 islands: typed props, optional defaults, zero-prop, snippets/children,
	//    generic Svelte 5 component, directives (`client:*`, `transition:*`, `slot`), AND expr-mode island.
	valid_astro := `---
import CounterIsland from "./CounterIsland.svelte";
import Badge from "./Badge.svelte";
import SlotPanel from "./SlotPanel.svelte";
import GenericList from "./GenericList.svelte";

interface User { id: number; name: string; }
const users: User[] = [{ id: 1, name: "Ada" }];
const show = true;
---
<main>
	<CounterIsland client:load initialCount={3} label="Clicks" transition:name="counter" slot="primary" />
	<CounterIsland client:idle initialCount={0} />
	<Badge client:visible />
	<SlotPanel client:media="(max-width: 768px)" title="Box">
		<p>Projected slot content</p>
	</SlotPanel>
	<GenericList client:load items={users} format={(u) => u.name.toUpperCase()} />
	{show && <CounterIsland client:load initialCount={5} label="Conditional" />}
</main>
`
	{
		files := [?]program.Memory_File{
			{path = "/isl/CounterIsland.svelte", content = counter_svelte},
			{path = "/isl/Badge.svelte", content = badge_svelte},
			{path = "/isl/SlotPanel.svelte", content = slot_panel_svelte},
			{path = "/isl/GenericList.svelte", content = generic_list_svelte},
			{path = "/isl/islands.astro", content = valid_astro},
		}
		roots := [1]string{"/isl/islands.astro"}
		res := _check_astro_with_svelte_memory(files[:], roots[:])
		defer astro_check_result_destroy(&res)

		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in valid Svelte 5 island test: code=%v tag=%s span=%v..%v expected=%q found=%q hint=%q", d.code, d.tag, d.span.start, d.span.end, d.expected, d.found, d.hint))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "valid Svelte 5 islands in .astro must produce 0 diagnostics")
		testing.expect_value(t, len(res.diags.items), 0)
	}

	// 2. Invalid prop type (`initialCount="three"`): must emit T3132 mapped to `initialCount`, NEVER T3133!
	invalid_prop_astro := `---
import CounterIsland from "./CounterIsland.svelte";
const show = true;
---
<CounterIsland client:load initialCount="three" label="Clicks" />
{show && <CounterIsland client:load initialCount="bad_expr" />}
`
	{
		files := [?]program.Memory_File{
			{path = "/isl/CounterIsland.svelte", content = counter_svelte},
			{path = "/isl/bad_prop.astro", content = invalid_prop_astro},
		}
		roots := [1]string{"/isl/bad_prop.astro"}
		res := _check_astro_with_svelte_memory(files[:], roots[:])
		defer astro_check_result_destroy(&res)

		testing.expect(t, !res.ok && res.has_errors, "invalid Svelte island prop type must fail")
		testing.expect(t, !_has_diag_code(&res.diags, diag.DIAG_T_ARG_COUNT_MISMATCH), "must NEVER emit T3133 arg_count_mismatch on Svelte 5 island")
		testing.expect(t, _has_diag_code(&res.diags, diag.DIAG_T_ARG_NOT_ASSIGNABLE), "must emit T3132 arg_not_assignable on invalid prop type")

		count_on_initial := 0
		for d in res.diags.items {
			if d.code == diag.DIAG_T_ARG_NOT_ASSIGNABLE {
				_, orig, ok := astro_original_source(res.prog, d.source_id)
				if ok && _diag_slice(orig, d.span) == "initialCount" {
					count_on_initial += 1
				}
			}
		}
		testing.expect_value(t, count_on_initial, 2)
	}

	// 3. Missing required prop (`initialCount` missing, plus self-closing `<SlotPanel title="Hi" />` missing `children`):
	//    must emit T3132 with missing property hint, NEVER T3133!
	missing_prop_astro := `---
import CounterIsland from "./CounterIsland.svelte";
import SlotPanel from "./SlotPanel.svelte";
---
<CounterIsland client:load label="Clicks" />
<SlotPanel client:load title="No Children" />
`
	{
		files := [?]program.Memory_File{
			{path = "/isl/CounterIsland.svelte", content = counter_svelte},
			{path = "/isl/SlotPanel.svelte", content = slot_panel_svelte},
			{path = "/isl/missing_prop.astro", content = missing_prop_astro},
		}
		roots := [1]string{"/isl/missing_prop.astro"}
		res := _check_astro_with_svelte_memory(files[:], roots[:])
		defer astro_check_result_destroy(&res)

		testing.expect(t, !res.ok && res.has_errors, "missing required Svelte island prop must fail")
		testing.expect(t, !_has_diag_code(&res.diags, diag.DIAG_T_ARG_COUNT_MISMATCH), "must NEVER emit T3133 on missing prop")

		saw_missing_initial := false
		saw_missing_children := false
		for d in res.diags.items {
			if d.code == diag.DIAG_T_ARG_NOT_ASSIGNABLE {
				_, orig, ok := astro_original_source(res.prog, d.source_id)
				snip := _diag_slice(orig, d.span) if ok else ""
				if snip == "CounterIsland" && strings.contains(d.hint, "initialCount") {
					saw_missing_initial = true
				}
				if snip == "SlotPanel" && strings.contains(d.hint, "children") {
					saw_missing_children = true
				}
			}
		}
		if !saw_missing_initial || !saw_missing_children {
			for d in res.diags.items {
				_, orig, ok := astro_original_source(res.prog, d.source_id)
				snip := _diag_slice(orig, d.span) if ok else ""
				testing.expect(t, false, fmt.tprintf("missing_prop diag: code=%v tag=%s snip=%q expected=%q found=%q hint=%q", d.code, d.tag, snip, d.expected, d.found, d.hint))
			}
		}
		testing.expect(t, saw_missing_initial, "missing initialCount must report on CounterIsland with missing-property hint")
		testing.expect(t, saw_missing_children, "self-closing SlotPanel without children must report missing children")
	}

	// 4. Excess / unknown prop on Svelte 5 island AND zero-prop Svelte 5 island + generic constraint violation.
	excess_and_generic_astro := `---
import CounterIsland from "./CounterIsland.svelte";
import Badge from "./Badge.svelte";
import GenericList from "./GenericList.svelte";
const badItems = [{ id: "wrong" }];
---
<CounterIsland client:load initialCount={3} unknownProp={1} />
<Badge client:visible extraProp={true} />
<GenericList client:load items={badItems} format={(u) => String(u.id)} />
`
	{
		files := [?]program.Memory_File{
			{path = "/isl/CounterIsland.svelte", content = counter_svelte},
			{path = "/isl/Badge.svelte", content = badge_svelte},
			{path = "/isl/GenericList.svelte", content = generic_list_svelte},
			{path = "/isl/excess.astro", content = excess_and_generic_astro},
		}
		roots := [1]string{"/isl/excess.astro"}
		res := _check_astro_with_svelte_memory(files[:], roots[:])
		defer astro_check_result_destroy(&res)

		testing.expect(t, !res.ok && res.has_errors)
		testing.expect(t, !_has_diag_code(&res.diags, diag.DIAG_T_ARG_COUNT_MISMATCH), "must NEVER emit T3133")

		saw_unknown := false
		saw_badge_extra := false
		saw_generic_bad := false
		for d in res.diags.items {
			if d.severity != .Error {
				continue
			}
			_, orig, ok := astro_original_source(res.prog, d.source_id)
			if !ok {
				continue
			}
			snip := _diag_slice(orig, d.span)
			if d.code == diag.DIAG_T_EXCESS_PROPERTY && snip == "unknownProp" {
				saw_unknown = true
			}
			if snip == "extraProp" {
				saw_badge_extra = true
			}
			if d.code == diag.DIAG_T_ARG_NOT_ASSIGNABLE && snip == "items" {
				saw_generic_bad = true
			}
		}
		testing.expect(t, saw_unknown, "unknownProp on CounterIsland must report DIAG_T_EXCESS_PROPERTY on unknownProp")
		testing.expect(t, saw_badge_extra, "extraProp on zero-prop Badge must report error on extraProp")
		testing.expect(t, saw_generic_bad, "GenericList constraint violation must report T3132 on items")
	}
}

@(test)
test_e2e_external_svelte562_component_type_in_astro :: proc(t: ^testing.T) {
	// Real Svelte 5.62 `Component<Props, Exports, Bindings>` signature (`(this: void, internals: ComponentInternals, props: Props): Exports`).
	svelte562_dts := `declare module "svelte-562-types" {
	export interface ComponentInternals {
		[key: string]: any;
	}
	export interface Component<
		Props extends Record<string, any> = {},
		Exports extends Record<string, any> = {},
		Bindings extends keyof Props | "" = string,
	> {
		(this: void, internals: ComponentInternals, props: Props): Exports;
		element?: typeof HTMLElement;
		z_$$bindings?: Bindings;
	}
}
`
	ext_lib_ts := `import type { Component } from "svelte-562-types";

export interface MeterProps {
	value: number;
	max?: number;
}

export declare const ExternalMeter: Component<MeterProps>;
export declare const ExternalStaticBadge: Component<{}>;
export declare const RawTwoParamSvelte: ($$anchor: unknown, $$props: { count: number }) => void;
`
	ok_astro := `---
import { ExternalMeter, ExternalStaticBadge, RawTwoParamSvelte } from "./ext_lib";
---
<ExternalMeter client:load value={42} max={100} />
<ExternalMeter client:idle value={10} />
<ExternalStaticBadge client:visible />
<RawTwoParamSvelte client:load count={7} />
`
	{
		files := [?]program.Memory_File{
			{path = "/ext/svelte562.d.ts", content = svelte562_dts},
			{path = "/ext/ext_lib.ts", content = ext_lib_ts},
			{path = "/ext/ok.astro", content = ok_astro},
		}
		roots := [2]string{"/ext/svelte562.d.ts", "/ext/ok.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)

		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in external Svelte 5.62 ok test: code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "external Svelte 5.62 Component<Props> islands must pass cleanly")
	}

	bad_astro := `---
import { ExternalMeter, ExternalStaticBadge, RawTwoParamSvelte } from "./ext_lib";
---
<ExternalMeter client:load value="not-a-number" />
<ExternalMeter client:load max={100} />
<ExternalMeter client:load value={10} bogus={true} />
<ExternalStaticBadge client:visible nope={1} />
<RawTwoParamSvelte client:load count="bad" />
`
	{
		files := [?]program.Memory_File{
			{path = "/ext/svelte562.d.ts", content = svelte562_dts},
			{path = "/ext/ext_lib.ts", content = ext_lib_ts},
			{path = "/ext/bad.astro", content = bad_astro},
		}
		roots := [2]string{"/ext/svelte562.d.ts", "/ext/bad.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)

		testing.expect(t, !res.ok && res.has_errors)
		testing.expect(t, !_has_diag_code(&res.diags, diag.DIAG_T_ARG_COUNT_MISMATCH), "external Svelte 5.62 Component must NEVER emit T3133")

		saw_bad_value := false
		saw_missing_value := false
		saw_bogus := false
		saw_static_nope := false
		saw_raw_count := false
		for d in res.diags.items {
			if d.severity != .Error {
				continue
			}
			_, orig, ok := astro_original_source(res.prog, d.source_id)
			if !ok {
				continue
			}
			snip := _diag_slice(orig, d.span)
			if d.code == diag.DIAG_T_ARG_NOT_ASSIGNABLE && snip == "value" {
				saw_bad_value = true
			}
			if d.code == diag.DIAG_T_ARG_NOT_ASSIGNABLE && snip == "ExternalMeter" && strings.contains(d.hint, "value") {
				saw_missing_value = true
			}
			if d.code == diag.DIAG_T_EXCESS_PROPERTY && snip == "bogus" {
				saw_bogus = true
			}
			if d.code == diag.DIAG_T_EXCESS_PROPERTY && snip == "nope" {
				saw_static_nope = true
			}
			if d.code == diag.DIAG_T_ARG_NOT_ASSIGNABLE && snip == "count" {
				saw_raw_count = true
			}
		}
		if !saw_bad_value || !saw_missing_value || !saw_bogus || !saw_static_nope || !saw_raw_count {
			for d in res.diags.items {
				_, orig, ok := astro_original_source(res.prog, d.source_id)
				snip := _diag_slice(orig, d.span) if ok else ""
				testing.expect(t, false, fmt.tprintf("ext562 bad diag: code=%v tag=%s snip=%q expected=%q found=%q hint=%q", d.code, d.tag, snip, d.expected, d.found, d.hint))
			}
		}
		testing.expect(t, saw_bad_value, "ExternalMeter value=\"not-a-number\" must report T3132 on value")
		testing.expect(t, saw_missing_value, "ExternalMeter missing value must report T3132 on ExternalMeter")
		testing.expect(t, saw_bogus, "ExternalMeter bogus={true} must report T3138 on bogus")
		testing.expect(t, saw_static_nope, "ExternalStaticBadge nope={1} must report T3138 on nope")
		testing.expect(t, saw_raw_count, "RawTwoParamSvelte count=\"bad\" must report T3132 on count")
	}
}

@(test)
test_e2e_mixed_astro_tsx_and_svelte_islands_page :: proc(t: ^testing.T) {
	jsx_dts := `declare namespace JSX {
	interface Element {}
	interface IntrinsicElements {
		[elemName: string]: any;
	}
}
`
	react_island_tsx := `export interface ReactCounterProps {
	initial: number;
	title?: string;
}

export function ReactCounter(props: ReactCounterProps): JSX.Element {
	return <button>{props.title ?? "Count"}: {props.initial}</button>;
}

export function ZeroArgTag(): JSX.Element {
	return <span>Static</span>;
}

export const LegacyCtxButton: (props: { label: string }, context?: any) => JSX.Element =
	(props) => <button>{props.label}</button>;

export class ClassWidget {
	props: { size: number };
	constructor(props: { size: number }) {
		this.props = props;
	}
}
`
	svelte_island := `<script lang="ts">
	interface Props {
		initialCount: number;
		label?: string;
	}
	let { initialCount, label = "Clicks" }: Props = $props();
</script>
<button>{label}: {initialCount}</button>
`
	card_astro := `---
export interface Props {
	heading: string;
}
const { heading } = Astro.props;
---
<section><h2>{heading}</h2><slot /></section>
`
	mixed_ok := `---
import Card from "./Card.astro";
import SvelteCounter from "./SvelteCounter.svelte";
import { ReactCounter, ZeroArgTag, LegacyCtxButton, ClassWidget } from "./ReactIslands";
---
<Card heading="Islands">
	<ReactCounter client:load initial={1} title="React" slot="react" transition:name="rc" />
	<ZeroArgTag client:visible />
	<LegacyCtxButton client:idle label="Click" />
	<ClassWidget client:only="react" size={16} />
	<SvelteCounter client:load initialCount={3} label="Svelte" transition:persist />
</Card>
`
	{
		files := [?]program.Memory_File{
			{path = "/mixed/jsx.d.ts", content = jsx_dts},
			{path = "/mixed/Card.astro", content = card_astro},
			{path = "/mixed/SvelteCounter.svelte", content = svelte_island},
			{path = "/mixed/ReactIslands.tsx", content = react_island_tsx},
			{path = "/mixed/page.astro", content = mixed_ok},
		}
		roots := [2]string{"/mixed/jsx.d.ts", "/mixed/page.astro"}
		res := _check_astro_with_svelte_memory(files[:], roots[:], jsx_mode = true)
		defer astro_check_result_destroy(&res)

		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in mixed TSX+Svelte+Astro ok test: code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "mixed .astro + .tsx (1-arg, 0-arg, FC, class) + .svelte page must pass with 0 errors")
	}

	mixed_bad := `---
import Card from "./Card.astro";
import SvelteCounter from "./SvelteCounter.svelte";
import { ReactCounter, ZeroArgTag, LegacyCtxButton, ClassWidget } from "./ReactIslands";
---
<Card heading={123} />
<ReactCounter client:load initial="one" />
<ZeroArgTag client:visible strayProp={1} />
<LegacyCtxButton client:idle label={99} />
<ClassWidget client:load size="large" />
<SvelteCounter client:load initialCount="three" label="Svelte" />
`
	{
		files := [?]program.Memory_File{
			{path = "/mixed/jsx.d.ts", content = jsx_dts},
			{path = "/mixed/Card.astro", content = card_astro},
			{path = "/mixed/SvelteCounter.svelte", content = svelte_island},
			{path = "/mixed/ReactIslands.tsx", content = react_island_tsx},
			{path = "/mixed/bad_page.astro", content = mixed_bad},
		}
		roots := [2]string{"/mixed/jsx.d.ts", "/mixed/bad_page.astro"}
		res := _check_astro_with_svelte_memory(files[:], roots[:], jsx_mode = true)
		defer astro_check_result_destroy(&res)

		testing.expect(t, !res.ok && res.has_errors)
		testing.expect(t, !_has_diag_code(&res.diags, diag.DIAG_T_ARG_COUNT_MISMATCH), "mixed page must NEVER emit T3133")

		saw_heading := false
		saw_react_initial := false
		saw_zero_stray := false
		saw_legacy_label := false
		saw_class_size := false
		saw_svelte_initial := false
		for d in res.diags.items {
			if d.severity != .Error {
				continue
			}
			_, orig, ok := astro_original_source(res.prog, d.source_id)
			if !ok {
				continue
			}
			snip := _diag_slice(orig, d.span)
			switch snip {
			case "heading":
				saw_heading = d.code == diag.DIAG_T_ARG_NOT_ASSIGNABLE
			case "initial":
				saw_react_initial = d.code == diag.DIAG_T_ARG_NOT_ASSIGNABLE
			case "strayProp":
				saw_zero_stray = d.code == diag.DIAG_T_EXCESS_PROPERTY
			case "label":
				saw_legacy_label = d.code == diag.DIAG_T_ARG_NOT_ASSIGNABLE
			case "size":
				saw_class_size = d.code == diag.DIAG_T_ARG_NOT_ASSIGNABLE
			case "initialCount":
				saw_svelte_initial = d.code == diag.DIAG_T_ARG_NOT_ASSIGNABLE
			}
		}
		testing.expect(t, saw_heading, "Astro Card heading={123} must fail with T3132 on heading")
		testing.expect(t, saw_react_initial, "ReactCounter initial=\"one\" must fail with T3132 on initial")
		testing.expect(t, saw_zero_stray, "ZeroArgTag strayProp={1} must fail with T3138 on strayProp")
		testing.expect(t, saw_legacy_label, "LegacyCtxButton label={99} must fail with T3132 on label")
		testing.expect(t, saw_class_size, "ClassWidget size=\"large\" must fail with T3132 on size")
		testing.expect(t, saw_svelte_initial, "SvelteCounter initialCount=\"three\" must fail with T3132 on initialCount")
	}
}

// =============================================================================
// 13. Red-Team Hardening Suite: Arity, Nullish, Dynamic Tags, Spreads, Generic TSX, Slots, Unions & Shadowing
// =============================================================================

@(test)
test_e2e_redteam_non_component_multi_arg_and_special_types :: proc(t: ^testing.T) {
	// 1. Non-component 2-arg functions and 2-arg class constructors MUST all be rejected (never silently drop params).
	multi_arg_bad := `---
function NotAComp(a: string, b: number) { return a + String(b); }
function TwoArgs(a: { x: number }, b: number) { return a.x + b; }
function Pair(internals: number, props: { x: number }) { return internals + props.x; }
function Merge(target: string, props: { x: number }) { return target + String(props.x); }
class NeedsTwo {
	constructor(a: { x: number }, b: string) { void a; void b; }
}
---
<NotAComp />
<TwoArgs x={1} />
<Pair x={1} />
<Merge x={1} />
<NeedsTwo x={1} />
`
	{
		files := [1]program.Memory_File{{path = "/rt/multi_arg.astro", content = multi_arg_bad}}
		roots := [1]string{"/rt/multi_arg.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)

		testing.expect(t, !res.ok && res.has_errors, "non-Svelte-5 multi-arg functions/constructors must fail")

		saw := [5]bool{}
		names := [5]string{"NotAComp", "TwoArgs", "Pair", "Merge", "NeedsTwo"}
		for d in res.diags.items {
			if d.code != diag.DIAG_T_ARG_COUNT_MISMATCH {
				continue
			}
			_, orig, ok := astro_original_source(res.prog, d.source_id)
			if !ok {
				continue
			}
			snip := _diag_slice(orig, d.span)
			for name, i in names {
				if snip == name {
					saw[i] = true
				}
			}
		}
		for name, i in names {
			testing.expectf(t, saw[i], "expected DIAG_T_ARG_COUNT_MISMATCH on %s", name)
		}
	}

	// 2. Non-callable & special types: number, unknown, any, never, null (single diag!), undefined (single diag!), Comp | undefined.
	special_astro := `---
declare const BadNum: number;
declare const UnkComp: unknown;
declare const AnyComp: any;
declare const NeverComp: never;
declare const NullComp: null;
declare const UndefComp: undefined;
declare const OptComp: ((props: { x: number }) => any) | undefined;
---
<BadNum />
<UnkComp />
<AnyComp anything={123} />
<NeverComp />
<NullComp />
<UndefComp />
<OptComp x={1} />
`
	{
		files := [1]program.Memory_File{{path = "/rt/special.astro", content = special_astro}}
		roots := [1]string{"/rt/special.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)

		testing.expect(t, !res.ok && res.has_errors)
		bad_num_errs := 0
		unk_errs := 0
		any_errs := 0
		never_errs := 0
		null_errs := 0
		undef_errs := 0
		opt_errs := 0
		for d in res.diags.items {
			if d.severity != .Error {
				continue
			}
			_, orig, ok := astro_original_source(res.prog, d.source_id)
			if !ok {
				continue
			}
			switch _diag_slice(orig, d.span) {
			case "BadNum":
				bad_num_errs += 1
			case "UnkComp":
				unk_errs += 1
			case "AnyComp":
				any_errs += 1
			case "NeverComp":
				never_errs += 1
			case "NullComp":
				null_errs += 1
			case "UndefComp":
				undef_errs += 1
			case "OptComp":
				opt_errs += 1
			}
		}
		testing.expect_value(t, bad_num_errs, 1)
		testing.expect_value(t, unk_errs, 1)
		testing.expect_value(t, any_errs, 0)
		testing.expect_value(t, never_errs, 1)
		testing.expect_value(t, null_errs, 1)
		testing.expect_value(t, undef_errs, 1)
		testing.expect_value(t, opt_errs, 1)
	}
}

@(test)
test_e2e_redteam_dynamic_tags_and_union_components :: proc(t: ^testing.T) {
	svelte_comp := `<script lang="ts">
	interface Props { count: number; }
	let { count }: Props = $props();
</script>
<span>{count}</span>
`
	// 1. Dynamic HTML tags (ternary, string literal union, string, template literal `h${1 | 2}`) + `"a" | typeof MyComp`.
	dyn_ok := `---
import MySvelte from "./MySvelte.svelte";
const cond = true;
const TernaryTag = cond ? "a" : "div";
const HeadingUnion: "h1" | "h2" = "h1";
const StrTag: string = "section";
type HeadingLevel = ` + "`h${1 | 2}`" + `;
const TplTag: HeadingLevel = "h2";
declare const DynOrSvelte: "a" | typeof MySvelte;
declare const LegacyOrSvelte: ((props: { title: string }, ctx?: any) => any) | typeof MySvelte;
---
<TernaryTag href="/" />
<HeadingUnion>Hi</HeadingUnion>
<StrTag id="x" />
<TplTag>Title</TplTag>
<DynOrSvelte count={42} />
<LegacyOrSvelte title="ok" count={7} />
`
	{
		files := [?]program.Memory_File{
			{path = "/dyn/MySvelte.svelte", content = svelte_comp},
			{path = "/dyn/ok.astro", content = dyn_ok},
		}
		roots := [1]string{"/dyn/ok.astro"}
		res := _check_astro_with_svelte_memory(files[:], roots[:])
		defer astro_check_result_destroy(&res)

		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in dynamic tag / union ok test: code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "dynamic HTML tags & valid component unions must pass cleanly")
	}

	// 2. `"a" | typeof MySvelte` MUST still enforce `MySvelte` props, and `LegacyFC | SvelteComp` MUST enforce both!
	dyn_bad := `---
import MySvelte from "./MySvelte.svelte";
declare const DynOrSvelte: "a" | typeof MySvelte;
declare const LegacyOrSvelte: ((props: { title: string }, ctx?: any) => any) | typeof MySvelte;
---
<DynOrSvelte count="wrong" />
<DynOrSvelte />
<LegacyOrSvelte title="only_title" />
<LegacyOrSvelte title="ok" count="wrong_count" />
`
	{
		files := [?]program.Memory_File{
			{path = "/dyn/MySvelte.svelte", content = svelte_comp},
			{path = "/dyn/bad.astro", content = dyn_bad},
		}
		roots := [1]string{"/dyn/bad.astro"}
		res := _check_astro_with_svelte_memory(files[:], roots[:])
		defer astro_check_result_destroy(&res)

		testing.expect(t, !res.ok && res.has_errors)
		testing.expect(t, !_has_diag_code(&res.diags, diag.DIAG_T_ARG_COUNT_MISMATCH))

		saw_dyn_bad_count := false
		saw_dyn_missing := false
		saw_union_missing := false
		saw_union_bad_count := false
		for d in res.diags.items {
			if d.code != diag.DIAG_T_ARG_NOT_ASSIGNABLE {
				continue
			}
			_, orig, ok := astro_original_source(res.prog, d.source_id)
			if !ok {
				continue
			}
			snip := _diag_slice(orig, d.span)
			if snip == "count" && d.found == "string" {
				saw_dyn_bad_count = true
			}
			if snip == "DynOrSvelte" && strings.contains(d.hint, "count") {
				saw_dyn_missing = true
			}
			if snip == "LegacyOrSvelte" && strings.contains(d.hint, "count") {
				saw_union_missing = true
			}
			if snip == "count" && strings.contains(d.hint, "count") {
				saw_union_bad_count = true
			}
		}
		testing.expect(t, saw_dyn_bad_count, "\"a\" | typeof MySvelte must still check wrong count prop type")
		testing.expect(t, saw_dyn_missing, "\"a\" | typeof MySvelte must still check missing count prop")
		testing.expect(t, saw_union_missing, "LegacyFC | SvelteComp must require count from SvelteComp")
		testing.expect(t, saw_union_bad_count || saw_dyn_bad_count, "LegacyFC | SvelteComp must reject wrong count type")
	}
}

@(test)
test_e2e_redteam_spreads_generic_tsx_and_directives :: proc(t: ^testing.T) {
	jsx_dts := `declare namespace JSX {
	interface Element {}
	interface IntrinsicElements {
		[elemName: string]: any;
	}
}
`
	generic_tsx := `export function GenericTsx<T>(props: {
	items: T[];
	renderItem: (item: T) => string;
}): JSX.Element {
	return <div>{props.items.map(props.renderItem)}</div>;
}
`
	svelte_counter := `<script lang="ts">
	interface Props {
		initialCount: number;
		label?: string;
		disabled?: boolean;
	}
	let { initialCount, label = "Count", disabled = false }: Props = $props();
</script>
<button {disabled}>{label}: {initialCount}</button>
`
	// 1. Valid spreads, generic TSX callback inference, boolean shorthand, hyphenated attrs, directives, member callee.
	ok_astro := `---
import Counter from "./Counter.svelte";
import { GenericTsx } from "./GenericTsx";
const fullProps = { initialCount: 3, label: "All" };
const partial = { initialCount: 5 };
const UI = { Counter };
---
<Counter client:load {...fullProps} />
<Counter client:load {...partial} label="Completed" />
<Counter client:only="svelte" initialCount={1} disabled data-testid="btn" aria-label="Toggle" class:list={["a", "b"]} set:html={"<b>ok</b>"} />
<UI.Counter client:load initialCount={9} />
<GenericTsx client:load items={[1, 2, 3]} renderItem={(x) => x.toFixed()} />
`
	{
		files := [?]program.Memory_File{
			{path = "/sp/jsx.d.ts", content = jsx_dts},
			{path = "/sp/GenericTsx.tsx", content = generic_tsx},
			{path = "/sp/Counter.svelte", content = svelte_counter},
			{path = "/sp/ok.astro", content = ok_astro},
		}
		roots := [2]string{"/sp/jsx.d.ts", "/sp/ok.astro"}
		res := _check_astro_with_svelte_memory(files[:], roots[:], jsx_mode = true)
		defer astro_check_result_destroy(&res)

		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in spreads/generic-tsx ok test: code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint))
			}
		}
		testing.expect(t, res.ok && !res.has_errors)
	}

	// 2. Bad spreads (including override blame!), bad member callee, and generic TSX callback body error.
	bad_astro := `---
import Counter from "./Counter.svelte";
import { GenericTsx } from "./GenericTsx";
const badSpread = { initialCount: "oops" };
const missingSpread = { label: "only" };
const partial = { initialCount: 5 };
const UI = { Counter };
---
<Counter client:load {...badSpread} />
<Counter client:load {...missingSpread} />
<Counter client:load initialCount={1} {...badSpread} />
<Counter client:load {...partial} label={999} />
<UI.Counter client:load initialCount="bad_member" />
<GenericTsx client:load items={[1, 2]} renderItem={(x) => x.nonExistent()} />
`
	{
		files := [?]program.Memory_File{
			{path = "/sp/jsx.d.ts", content = jsx_dts},
			{path = "/sp/GenericTsx.tsx", content = generic_tsx},
			{path = "/sp/Counter.svelte", content = svelte_counter},
			{path = "/sp/bad.astro", content = bad_astro},
		}
		roots := [2]string{"/sp/jsx.d.ts", "/sp/bad.astro"}
		res := _check_astro_with_svelte_memory(files[:], roots[:], jsx_mode = true)
		defer astro_check_result_destroy(&res)

		testing.expect(t, !res.ok && res.has_errors)
		testing.expect(t, !_has_diag_code(&res.diags, diag.DIAG_T_ARG_COUNT_MISMATCH))

		bad_spread_blames := 0
		misblamed_valid_initial := false
		saw_missing_spread := false
		saw_label_after_spread := false
		saw_member_bad := false
		saw_generic_cb_err := false
		for d in res.diags.items {
			if d.severity != .Error {
				continue
			}
			_, orig, ok := astro_original_source(res.prog, d.source_id)
			if !ok {
				continue
			}
			snip := _diag_slice(orig, d.span)
			if strings.contains(snip, "badSpread") {
				bad_spread_blames += 1
			}
			if snip == "initialCount" && d.tag != "spread_overwrites_property" {
				// Only `UI.Counter`'s `initialCount="bad_member"` should be blamed for type mismatch,
				// NOT `initialCount={1}` before `{...badSpread}` (TS2783 `spread_overwrites_property` is expected there).
				line_ctx := orig[d.span.start:min(int(d.span.end) + 15, len(orig))]
				if strings.contains(line_ctx, "bad_member") {
					saw_member_bad = true
				} else if strings.contains(line_ctx, "{1}") {
					misblamed_valid_initial = true
				}
			}
			if snip == "Counter" && strings.contains(d.hint, "initialCount") {
				saw_missing_spread = true
			}
			if snip == "label" && d.code == diag.DIAG_T_ARG_NOT_ASSIGNABLE {
				saw_label_after_spread = true
			}
			if snip == "nonExistent" && d.code == diag.DIAG_T_PROPERTY_NOT_EXIST {
				saw_generic_cb_err = true
			}
		}
		testing.expect(t, bad_spread_blames >= 2, "both {...badSpread} lines must blame badSpread")
		testing.expect(t, !misblamed_valid_initial, "initialCount={1} before {...badSpread} must NOT be misblamed")
		testing.expect(t, saw_missing_spread, "{...missingSpread} must report missing initialCount on Counter")
		testing.expect(t, saw_label_after_spread, "label={999} after {...partial} must blame label")
		testing.expect(t, saw_member_bad, "UI.Counter initialCount=\"bad_member\" must blame initialCount")
		testing.expect(t, saw_generic_cb_err, "GenericTsx callback x.nonExistent() must report property_not_exist")
	}
}

@(test)
test_e2e_redteam_children_slots_and_shadowing :: proc(t: ^testing.T) {
	opt_slot_svelte := `<script lang="ts">
	import type { Snippet } from "svelte";
	interface Props { title: string; children?: Snippet; }
	let { title, children }: Props = $props();
</script>
<div>{title}{#if children}{@render children()}{/if}</div>
`
	req_slot_svelte := `<script lang="ts">
	import type { Snippet } from "svelte";
	interface Props { title: string; children: Snippet; }
	let { title, children }: Props = $props();
</script>
<div>{title}{@render children()}</div>
`
	param_slot_svelte := `<script lang="ts">
	import type { Snippet } from "svelte";
	interface Props { children: Snippet<[user: { name: string }]>; }
	let { children }: Props = $props();
</script>
<div>{@render children({ name: "Ada" })}</div>
`
	union_slot_ts := `import type { Snippet } from "svelte";
export type UnionSlotProps =
	| { kind: "slot"; children: Snippet }
	| { kind: "empty" };
export declare const UnionSlot: (internals: unknown, props: UnionSlotProps) => {};
export declare const NumChildComp: (props: { children: number }) => any;
export declare const FnChildComp: (props: { children: (x: number) => string }) => any;
`

	// 1. Valid optional `children?: Snippet` (with and without children) + valid union props.
	slots_ok := `---
import OptSlot from "./OptSlot.svelte";
import { UnionSlot } from "./union_slot";
---
<OptSlot client:load title="No body" />
<OptSlot client:load title="With body"><p>Hello</p></OptSlot>
<UnionSlot client:load kind="slot"><p>Slot body</p></UnionSlot>
<UnionSlot client:load kind="empty" />
`
	{
		files := [?]program.Memory_File{
			{path = "/sl/OptSlot.svelte", content = opt_slot_svelte},
			{path = "/sl/union_slot.ts", content = union_slot_ts},
			{path = "/sl/ok.astro", content = slots_ok},
		}
		roots := [1]string{"/sl/ok.astro"}
		res := _check_astro_with_svelte_memory(files[:], roots[:])
		defer astro_check_result_destroy(&res)

		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in valid slots test: code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint))
			}
		}
		testing.expect(t, res.ok && !res.has_errors)
	}

	// 2. Incompatible children types (number, (x: number) => string, Snippet<[User]>) + non-default-slot bodies
	//    (comment-only, whitespace-only, comment-only <Fragment>, named slot only) + union missing slot MUST ALL FAIL!
	slots_bad := `---
import ReqSlot from "./ReqSlot.svelte";
import ParamSlot from "./ParamSlot.svelte";
import { UnionSlot, NumChildComp, FnChildComp } from "./union_slot";
---
<NumChildComp><p>Hi</p></NumChildComp>
<FnChildComp><p>Hi</p></FnChildComp>
<ParamSlot client:load><p>Cannot pass param</p></ParamSlot>
<UnionSlot client:load kind="slot" />
<ReqSlot client:load title="Whitespace">   </ReqSlot>
<ReqSlot client:load title="Comment"><!-- only comment --></ReqSlot>
<ReqSlot client:load title="FragComment"><Fragment><!-- only comment --></Fragment></ReqSlot>
<ReqSlot client:load title="NamedOnly"><span slot="subtitle">Sub</span></ReqSlot>
`
	{
		files := [?]program.Memory_File{
			{path = "/sl/ReqSlot.svelte", content = req_slot_svelte},
			{path = "/sl/ParamSlot.svelte", content = param_slot_svelte},
			{path = "/sl/union_slot.ts", content = union_slot_ts},
			{path = "/sl/bad.astro", content = slots_bad},
		}
		roots := [1]string{"/sl/bad.astro"}
		res := _check_astro_with_svelte_memory(files[:], roots[:])
		defer astro_check_result_destroy(&res)

		testing.expect(t, !res.ok && res.has_errors)

		saw_num := false
		saw_fn := false
		saw_param := false
		saw_union := false
		req_slot_missing_count := 0
		for d in res.diags.items {
			if d.severity != .Error {
				continue
			}
			_, orig, ok := astro_original_source(res.prog, d.source_id)
			if !ok {
				continue
			}
			switch _diag_slice(orig, d.span) {
			case "NumChildComp":
				saw_num = true
			case "FnChildComp":
				saw_fn = true
			case "ParamSlot":
				saw_param = true
			case "UnionSlot":
				saw_union = true
			case "ReqSlot":
				if strings.contains(d.hint, "children") {
					req_slot_missing_count += 1
				}
			}
		}
		testing.expect(t, saw_num, "NumChildComp (children: number) must reject Astro slot children")
		testing.expect(t, saw_fn, "FnChildComp (children: (x: number) => string) must reject Astro slot children")
		testing.expect(t, saw_param, "ParamSlot (children: Snippet<[User]>) must reject 0-arg Astro slot children")
		testing.expect(t, saw_union, "UnionSlot kind=\"slot\" without children must fail")
		testing.expect_value(t, req_slot_missing_count, 4)
	}

	// 3. Non-Astro `.ts` file AND `.astro` frontmatter defining their own `__mimir_astro_comp(a: number, b: string): number`
	//    must NOT be hijacked by the Astro component intrinsic!
	plain_ts := `export function __mimir_astro_comp(a: number, b: string): number {
	return a + b.length;
}
export const okNum: number = __mimir_astro_comp(1, "hello");
`
	shadow_astro := `---
function __mimir_astro_comp(a: number, b: string): number {
	return a + b.length;
}
const n: number = __mimir_astro_comp(2, "ok");
const badShadow: number = __mimir_astro_comp(2, 999);
void n;
void badShadow;
---
<p>{n}</p>
`
	{
		files := [?]program.Memory_File{
			{path = "/sh/plain.ts", content = plain_ts},
			{path = "/sh/shadow.astro", content = shadow_astro},
		}
		roots := [2]string{"/sh/plain.ts", "/sh/shadow.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)

		plain_errs := 0
		shadow_bad_arg := false
		for d in res.diags.items {
			if d.severity != .Error {
				continue
			}
			p, orig, ok := astro_original_source(res.prog, d.source_id)
			if !ok {
				continue
			}
			if p == "/sh/plain.ts" {
				plain_errs += 1
			} else if p == "/sh/shadow.astro" && _diag_slice(orig, d.span) == "999" {
				shadow_bad_arg = d.code == diag.DIAG_T_ARG_NOT_ASSIGNABLE
			}
		}
		testing.expect_value(t, plain_errs, 0)
		testing.expect(t, shadow_bad_arg, "shadowed __mimir_astro_comp(2, 999) in frontmatter must check normally as user function")
	}
}

@(test)
test_e2e_frontmatter_syntax_error_preserves_diags_filename_and_locs :: proc(t: ^testing.T) {
	// 1. Exact repro: frontmatter syntax error + unclosed template tags -> BOTH P1001 and H5652
	//    must be preserved with the exact original `.astro` filename and non-zero line/col!
	src := "---\nconst x = (\n---\n<div><span>{x}"
	files := [1]program.Memory_File{
		{path = "/app/Broken.astro", content = src},
	}
	roots := [1]string{"/app/Broken.astro"}
	res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
	defer astro_check_result_destroy(&res)

	testing.expect(t, !res.ok && res.has_errors, "broken frontmatter + template must report errors")
	testing.expect(t, _has_diag_code(&res.diags, diag.DIAG_P_UNEXPECTED_TOKEN), "frontmatter P1001 syntax error must NOT be dropped")
	testing.expect(t, _has_diag_code(&res.diags, astro.DIAG_H_ASTRO_UNCLOSED_ELEMENT), "template H5652 unclosed element error must be preserved")

	// Build borrowed Source_File table exactly like CLI `cmd_check` and verify formatted compact + JSONL outputs.
	sources := make([dynamic]source.Source_File, 0, 2, context.allocator)
	defer delete(sources)
	seen_sids := make(map[sp.Source_Id]struct{}, 4, context.allocator)
	defer delete(seen_sids)

	for d in res.diags.items {
		orig_path, orig_text, ok := astro_original_source(res.prog, d.source_id)
		testing.expectf(t, ok, "astro_original_source must resolve source_id=%v for code=%v", d.source_id, d.code)
		testing.expect_value(t, orig_path, "/app/Broken.astro")
		if _, exists := seen_sids[d.source_id]; !exists {
			seen_sids[d.source_id] = {}
			sf_view, sf_err := source.from_string(d.source_id, orig_path, orig_text, source.descriptor_ts(.Module))
			testing.expect_value(t, sf_err, nil)
			append(&sources, sf_view)
		}
	}

	compact_sb: strings.Builder
	strings.builder_init(&compact_sb, context.allocator)
	defer strings.builder_destroy(&compact_sb)
	testing.expect_value(t, diag.format_bag_compact_multi(strings.to_writer(&compact_sb), &res.diags, sources[:]), nil)
	compact_out := strings.to_string(compact_sb)
	testing.expect(t, strings.contains(compact_out, "/app/Broken.astro:"), "compact output must include original .astro path")
	testing.expect(t, strings.contains(compact_out, "P1001"), "compact output must include P1001")
	testing.expect(t, strings.contains(compact_out, "H5652"), "compact output must include H5652")
	testing.expect(t, !strings.contains(compact_out, ":0:0"), "compact output must not emit 0:0 location")

	jsonl_sb: strings.Builder
	strings.builder_init(&jsonl_sb, context.allocator)
	defer strings.builder_destroy(&jsonl_sb)
	testing.expect_value(t, diag.format_bag_jsonl_multi(strings.to_writer(&jsonl_sb), &res.diags, sources[:]), nil)
	jsonl_out := strings.to_string(jsonl_sb)
	testing.expect(t, strings.contains(jsonl_out, "\"f\":\"/app/Broken.astro\""), "jsonl must contain original filename")
	testing.expect(t, !strings.contains(jsonl_out, "\"f\":\"\""), "jsonl must not contain empty filename")
	testing.expect(t, !strings.contains(jsonl_out, "[0,0,0,0]"), "jsonl must not contain [0,0,0,0] loc")

	// 2. Mid-frontmatter syntax error must be reported cleanly without duplicate P1001s.
	mid_src := "---\nconst x = (1 + );\n---\n<p>ok</p>\n"
	{
		mfiles := [1]program.Memory_File{{path = "/app/MidErr.astro", content = mid_src}}
		mroots := [1]string{"/app/MidErr.astro"}
		mres := check_astro_memory(mfiles[:], mroots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&mres)

		testing.expect(t, !mres.ok)
		p1001_count := 0
		for d in mres.diags.items {
			if d.code == diag.DIAG_P_UNEXPECTED_TOKEN {
				p1001_count += 1
				p, _, ok := astro_original_source(mres.prog, d.source_id)
				testing.expect(t, ok && p == "/app/MidErr.astro")
			}
		}
		testing.expect_value(t, p1001_count, 1)
	}
}

@(test)
test_e2e_prelude_astro_zod_and_astro_loaders :: proc(t: ^testing.T) {
	// Modern Astro 5 `src/content.config.ts` using `astro:content`, `astro/loaders`, and `astro/zod`
	// must typecheck with 0 errors without `node_modules`.
	content_cfg := `import { defineCollection } from "astro:content";
import { glob, file, type Loader } from "astro/loaders";
import { z, string, object, type ZodType } from "astro/zod";

const blogSchema = z.object({
	title: z.string(),
	pubDate: z.coerce.date(),
	tags: z.array(z.string()).optional(),
});

type BlogData = z.infer<typeof blogSchema>;
const helperSchema: ZodType<string> = string();
const inlineObj = object({ a: helperSchema });
void inlineObj;

const blogLoader: Loader = glob({ pattern: "**/*.md", base: "./src/data/blog" });
const blog = defineCollection({
	loader: blogLoader,
	schema: blogSchema,
});

const authors = defineCollection({
	loader: file("src/data/authors.json"),
	schema: z.object({ name: z.string() }),
});

export const collections = { blog, authors };
export type { BlogData };
`
	{
		files := [1]program.Memory_File{{path = "/c5/src/content.config.ts", content = content_cfg}}
		roots := [1]string{"/c5/src/content.config.ts"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in astro 5 content.config.ts: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "Astro 5 content.config.ts with astro/zod and astro/loaders must pass")
	}

	// Negative case: invalid `glob(...)` argument missing required `pattern` must fail.
	bad_cfg := `import { glob } from "astro/loaders";
export const bad = glob({ base: "./src/data" });
`
	{
		files := [1]program.Memory_File{{path = "/c5/src/bad.config.ts", content = bad_cfg}}
		roots := [1]string{"/c5/src/bad.config.ts"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "glob() missing required pattern must fail")
	}
}

@(test)
test_e2e_dependent_generic_props_browser_globals_and_aliased_script_types :: proc(t: ^testing.T) {
	// 1. Dependent generic `Props<T extends Record<string, unknown>, K extends keyof T = keyof T>`
	//    must check cleanly inside the component AND enforce `key: K` at call sites.
	dep_comp := `---
interface Props<T extends Record<string, unknown>, K extends keyof T = keyof T> {
	data: T;
	key: K;
}
const { data, key } = Astro.props;
---
<span>{String(data[key])}</span>
`
	caller_ok := `---
import DepTable from "./DepTable.astro";
---
<DepTable data={{ id: 1, title: "Hello" }} key="title" />
`
	caller_bad := `---
import DepTable from "./DepTable.astro";
---
<DepTable data={{ id: 1, title: "Hello" }} key="nonexistent" />
`
	{
		files := [?]program.Memory_File{
			{path = "/dg/DepTable.astro", content = dep_comp},
			{path = "/dg/Ok.astro", content = caller_ok},
		}
		roots := [1]string{"/dg/Ok.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in dependent generic Props: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "dependent generic Props<T, K extends keyof T = keyof T> must pass with 0 errors")
	}
	{
		files := [?]program.Memory_File{
			{path = "/dg/DepTable.astro", content = dep_comp},
			{path = "/dg/Bad.astro", content = caller_bad},
		}
		roots := [1]string{"/dg/Bad.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "invalid key for dependent generic Props must fail")
	}

	// 2. Frontmatter `const document = await getEntry(...)` does NOT shadow browser `document` in client `<script>`,
	//    while non-global `secret` IS still shadowed.
	glob_ok := `---
import { getEntry } from "astro:content";
const document = await getEntry("docs", "intro");
const history = ["v1", "v2"];
const location = "/docs/intro";
const secret = "server-only";
void secret;
---
<article>{document?.id} {history.length} {location}</article>
<script>
	const el = document.querySelector("article");
	window.history.back();
	history.forward();
	console.log(location.href, el);
</script>
`
	{
		files := [1]program.Memory_File{{path = "/bg/Page.astro", content = glob_ok}}
		roots := [1]string{"/bg/Page.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in browser global script test: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "frontmatter `const document` must not break browser `document.querySelector` in client <script>")
	}

	glob_secret_leak := `---
const document = { id: "1" };
const secret = "server-only";
---
<p>{document.id}</p>
<script>
	console.log(document.title, secret);
</script>
`
	{
		files := [1]program.Memory_File{{path = "/bg/Leak.astro", content = glob_secret_leak}}
		roots := [1]string{"/bg/Leak.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "non-global frontmatter `secret` must still fail in client <script>")
		saw_secret := false
		saw_document := false
		for d in res.diags.items {
			_, orig, ok := astro_original_source(res.prog, d.source_id)
			if !ok {
				continue
			}
			snip := _diag_slice(orig, d.span)
			if snip == "secret" {
				saw_secret = true
			}
			if snip == "document" {
				saw_document = true
			}
		}
		testing.expect(t, saw_secret, "secret must be flagged in client <script>")
		testing.expect(t, !saw_document, "browser global document must NOT be flagged")
	}

	// 3. Aliased hoisted `<script>` import preserves BOTH value and type-side bindings for classes,
	//    enums, value-syntax interfaces, and pure values colliding with frontmatter!
	chart_ts := `export class Chart {
	draw(): number {
		return 42;
	}
}
export enum Theme {
	Light = "light",
	Dark = "dark",
}
export interface ChartOpts {
	width: number;
}
export function makeLabel(n: number): string {
	return String(n);
}
`
	chart_ok := `---
const Chart = "frontmatter-chart";
const Theme = "frontmatter-theme";
const ChartOpts = "frontmatter-opts";
const makeLabel = "frontmatter-fn";
---
<div>{Chart} {Theme} {ChartOpts} {makeLabel}</div>
<script>
	import { Chart, Theme, ChartOpts, makeLabel } from "./chart";
	const c: Chart = new Chart();
	const n: number = c.draw();
	const th: Theme = Theme.Light;
	const o: ChartOpts = { width: n };
	const lbl: string = makeLabel(o.width);
	console.log(th, lbl);
</script>
`
	{
		files := [?]program.Memory_File{
			{path = "/al/chart.ts", content = chart_ts},
			{path = "/al/Ok.astro", content = chart_ok},
		}
		roots := [1]string{"/al/Ok.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in aliased script class/enum import: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "aliased hoisted <script> class/enum/interface/fn imports colliding with frontmatter must pass")
	}

	// Negative case: `const bad: Chart = "not a chart";` MUST fail (proving `type Chart` is real class type, not `any`).
	chart_bad := `---
const Chart = "frontmatter-chart";
---
<div>{Chart}</div>
<script>
	import { Chart } from "./chart";
	const bad: Chart = "not a chart";
	void bad;
</script>
`
	{
		files := [?]program.Memory_File{
			{path = "/al/chart.ts", content = chart_ts},
			{path = "/al/Bad.astro", content = chart_bad},
		}
		roots := [1]string{"/al/Bad.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "assigning string to aliased imported class type Chart must fail")
	}
}

@(test)
test_e2e_redteam_unclosed_fm_filename_aliased_generic_ns_value_only_and_double_document :: proc(t: ^testing.T) {
	// 1. Unclosed frontmatter (`---\nconst x = 1\n`) MUST preserve exact original filename & non-zero line:col!
	{
		src := "---\nconst x = 1\n"
		files := [1]program.Memory_File{{path = "/rt/Unclosed.astro", content = src}}
		roots := [1]string{"/rt/Unclosed.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)

		testing.expect(t, !res.ok && res.has_errors)
		testing.expect(t, _has_diag_code(&res.diags, astro.DIAG_H_ASTRO_UNCLOSED_FRONTMATTER), "must report H5602")
		testing.expect(t, !_has_any_ts_error(&res.diags), "must not emit cascading TS errors on unclosed frontmatter")

		sources := make([dynamic]source.Source_File, 0, 1, context.allocator)
		defer delete(sources)
		for d in res.diags.items {
			p, txt, ok := astro_original_source(res.prog, d.source_id)
			testing.expect(t, ok, "astro_original_source must resolve unclosed frontmatter source_id")
			testing.expect_value(t, p, "/rt/Unclosed.astro")
			sf_view, sf_err := source.from_string(d.source_id, p, txt, source.descriptor_ts(.Module))
			testing.expect_value(t, sf_err, nil)
			append(&sources, sf_view)
		}
		jsb: strings.Builder
		strings.builder_init(&jsb, context.allocator)
		defer strings.builder_destroy(&jsb)
		testing.expect_value(t, diag.format_bag_jsonl_multi(strings.to_writer(&jsb), &res.diags, sources[:]), nil)
		jout := strings.to_string(jsb)
		testing.expect(t, strings.contains(jout, "\"f\":\"/rt/Unclosed.astro\""), "unclosed frontmatter jsonl must contain filename")
		testing.expect(t, !strings.contains(jout, "\"f\":\"\""), "unclosed frontmatter jsonl must not contain empty filename")
		testing.expect(t, !strings.contains(jout, "[0,0,0,0]"), "unclosed frontmatter jsonl must not emit [0,0,0,0]")
	}

	// 2. ONLY frontmatter syntax error, ONLY template error, and empty `.astro` file.
	{
		fm_only := "---\nconst x = (\n---\n<p>ok</p>\n"
		files := [1]program.Memory_File{{path = "/rt/FmOnly.astro", content = fm_only}}
		roots := [1]string{"/rt/FmOnly.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_diag_code(&res.diags, diag.DIAG_P_UNEXPECTED_TOKEN))
		for d in res.diags.items {
			p, _, ok := astro_original_source(res.prog, d.source_id)
			testing.expect(t, ok && p == "/rt/FmOnly.astro")
		}
	}
	{
		tpl_only := "<div><span>ok"
		files := [1]program.Memory_File{{path = "/rt/TplOnly.astro", content = tpl_only}}
		roots := [1]string{"/rt/TplOnly.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_diag_code(&res.diags, astro.DIAG_H_ASTRO_UNCLOSED_ELEMENT))
		for d in res.diags.items {
			p, _, ok := astro_original_source(res.prog, d.source_id)
			testing.expect(t, ok && p == "/rt/TplOnly.astro")
		}
	}
	{
		files := [1]program.Memory_File{{path = "/rt/Empty.astro", content = ""}}
		roots := [1]string{"/rt/Empty.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "empty .astro file must pass with 0 diags")
	}

	// 3. BLOCKER 2 matrix: colliding generic class `Box<T>`, colliding namespace import `import * as ns`,
	//    and colliding value-only import misused as type (must emit TS2749 `value_only_type`)!
	box_ts := `export class Box<T> {
	value: T;
	constructor(v: T) {
		this.value = v;
	}
}
export interface Foo {
	count: number;
}
export function make(): Foo {
	return { count: 1 };
}
export function makeLabel(n: number): string {
	return String(n);
}
`
	// 3a: Valid colliding generic class + namespace import -> 0 errors.
	gen_ns_ok := `---
const Box = "fm-box";
const ns = "fm-ns";
---
<div>{Box} {ns}</div>
<script>
	import { Box } from "./box";
	import * as ns from "./box";
	const b: Box<number> = new Box(1);
	const n: number = b.value;
	const x: ns.Foo = ns.make();
	console.log(n, x.count);
</script>
`
	{
		files := [?]program.Memory_File{
			{path = "/rt2/box.ts", content = box_ts},
			{path = "/rt2/Ok.astro", content = gen_ns_ok},
		}
		roots := [1]string{"/rt2/Ok.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in colliding generic Box<T> + ns.Foo: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "colliding generic Box<number> and namespace ns.Foo must pass with 0 errors")
	}

	// 3b: Invalid generic class argument `const bad: Box<number> = new Box("str");` -> MUST fail!
	gen_bad := `---
const Box = "fm-box";
---
<div>{Box}</div>
<script>
	import { Box } from "./box";
	const bad: Box<number> = new Box("str");
	void bad;
</script>
`
	{
		files := [?]program.Memory_File{
			{path = "/rt2/box.ts", content = box_ts},
			{path = "/rt2/BadGen.astro", content = gen_bad},
		}
		roots := [1]string{"/rt2/BadGen.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "Box<number> = new Box(\"str\") must fail")
	}

	// 3c: Colliding namespace type mismatch + colliding value-only function call typecheck + TS2749 in type position.
	ns_and_fn_bad := `---
const ns = "fm-ns";
const makeLabel = "fm-fn";
---
<div>{ns} {makeLabel}</div>
<script>
	import * as ns from "./box";
	import { makeLabel } from "./box";
	const badNs: ns.Foo = { count: "wrong" };
	const badCall: string = makeLabel("wrong");
	const badType: makeLabel = 123;
	void badNs;
	void badCall;
	void badType;
</script>
`
	{
		files := [?]program.Memory_File{
			{path = "/rt2/box.ts", content = box_ts},
			{path = "/rt2/NsFnBad.astro", content = ns_and_fn_bad},
		}
		roots := [1]string{"/rt2/NsFnBad.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "mismatched ns.Foo, makeLabel(\"wrong\"), and TS2749 must fail")
		saw_ns_err := false
		saw_fn_err := false
		saw_ts2749 := false
		for d in res.diags.items {
			if d.code == diag.DIAG_T_VALUE_ONLY_TYPE {
				saw_ts2749 = true
				continue
			}
			_, orig, ok := astro_original_source(res.prog, d.source_id)
			if !ok {
				continue
			}
			snip := _diag_slice(orig, d.span)
			if strings.contains(snip, "count") || strings.contains(snip, "badNs") || strings.contains(snip, "wrong") {
				if d.code == diag.DIAG_T_ARG_NOT_ASSIGNABLE {
					saw_fn_err = true
				} else {
					saw_ns_err = true
				}
			}
		}
		testing.expect(t, saw_ns_err && saw_fn_err && saw_ts2749, "ns.Foo mismatch, makeLabel(\"wrong\"), and TS2749 must all be reported")
	}

	// 4. `const document = ...` in BOTH frontmatter AND client `<script>` -> 0 TS2451 redeclaration errors!
	both_doc := `---
const document = { slug: "intro" };
---
<p>{document.slug}</p>
<script>
	const document = { local: true };
	console.log(document.local);
</script>
`
	{
		files := [1]program.Memory_File{{path = "/rt2/BothDoc.astro", content = both_doc}}
		roots := [1]string{"/rt2/BothDoc.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag when const document in both fm and script: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "const document in both frontmatter and <script> must produce 0 TS2451 errors")
	}
}

@(test)
test_astro_prelude_import_meta_glob_eager_and_lazy :: proc(t: ^testing.T) {
	good_src := `---
interface Mod { default: string; }
declare const meta: ImportMeta;
declare const dynamicFlag: boolean;

const eagerMods: Record<string, Mod> = meta.glob<Mod>("./*.md", { eager: true });
const lazyModsDefault: Record<string, () => Promise<Mod>> = meta.glob<Mod>("./*.md");
const lazyModsExplicit: Record<string, () => Promise<Mod>> = meta.glob<Mod>("./*.md", { eager: false });
const mixedMods: Record<string, Mod | (() => Promise<Mod>)> = meta.glob<Mod>("./*.md", { eager: dynamicFlag });
const firstEager: string = eagerMods["./a.md"].default;
const firstLazy: Promise<Mod> = lazyModsDefault["./a.md"]();
const firstLazy2: Promise<Mod> = lazyModsExplicit["./a.md"]();
const urlVal: string = meta.url;
const resolvedUrl: string = meta.resolve("./a.md");
---
<p>{firstEager}{urlVal}{resolvedUrl}</p>
<p>{mixedMods["./a.md"] ? "ok" : "no"}{firstLazy ? "1" : "0"}{firstLazy2 ? "1" : "0"}</p>
`
	{
		files := [1]program.Memory_File{{path = "/glob/Good.astro", content = good_src}}
		roots := [1]string{"/glob/Good.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected glob overload diag: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "eager, lazy, and boolean ImportMeta.glob overloads must all typecheck cleanly")
	}

	// Treating an eager glob result as a lazy loader function must fail.
	bad_eager := `---
interface Mod { default: string; }
declare const meta: ImportMeta;
const bad: Record<string, () => Promise<Mod>> = meta.glob<Mod>("./*.md", { eager: true });
---
<p>{bad["a"] ? "1" : "0"}</p>
`
	{
		files := [1]program.Memory_File{{path = "/glob/BadEager.astro", content = bad_eager}}
		roots := [1]string{"/glob/BadEager.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "eager glob result must not be assignable to lazy loader record")
	}

	// Treating a lazy glob result as an eager Mod must fail.
	bad_lazy := `---
interface Mod { default: string; }
declare const meta: ImportMeta;
const bad: Record<string, Mod> = meta.glob<Mod>("./*.md");
---
<p>{bad["a"].default}</p>
`
	{
		files := [1]program.Memory_File{{path = "/glob/BadLazy.astro", content = bad_lazy}}
		roots := [1]string{"/glob/BadLazy.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "lazy glob result must not be assignable to eager Mod record")
	}
}

@(test)
test_workspace_uses_astro_heuristic :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-astro-detect-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. Direct `.astro` target path returns true even with empty/non-Astro root.
	direct_targets := [1]string{"foo.astro"}
	testing.expect(t, workspace_uses_astro(tmp_root, direct_targets[:], alloc), "direct .astro target must return true")
	testing.expect(t, workspace_uses_astro("", direct_targets[:], alloc), "direct .astro target with empty root must return true")

	// 2. Pure Vite/TS workspace with non-dep "astro" mentions and sibling `astro/` dir outside `src/` -> false!
	vite_dir := fmt.tprintf("%s/vite_app", tmp_root)
	testing.expect_value(t, os.make_directory_all(fmt.tprintf("%s/src", vite_dir)), nil)
	testing.expect_value(t, os.make_directory_all(fmt.tprintf("%s/astro/src", vite_dir)), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/package.json", vite_dir), `{
  "name": "astro-inspired-vite-app",
  "description": "Not using astro",
  "keywords": ["astro"],
  "dependencies": { "vite": "^6.0.0" },
  "devDependencies": { "typescript": "^5.8.0" }
}`), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/src/main.ts", vite_dir), "export const x = 1;\n"), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/astro/astro.config.mjs", vite_dir), "export default {};\n"), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/astro/src/Page.astro", vite_dir), "---\n---\n<p>hi</p>\n"), nil)
	testing.expect(t, !workspace_uses_astro(vite_dir, nil, alloc), "non-Astro Vite repo must return false")

	// 3. Workspace with `astro.config.mjs` -> true!
	cfg_dir := fmt.tprintf("%s/astro_cfg", tmp_root)
	testing.expect_value(t, os.make_directory_all(cfg_dir), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/astro.config.mjs", cfg_dir), "export default {};\n"), nil)
	testing.expect(t, workspace_uses_astro(cfg_dir, nil, alloc), "astro.config.mjs must return true")

	// 4. Workspace with `"astro"` in package.json dependencies -> true!
	pkg_dir := fmt.tprintf("%s/astro_pkg", tmp_root)
	testing.expect_value(t, os.make_directory_all(pkg_dir), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/package.json", pkg_dir), `{
  "name": "site",
  "dependencies": { "astro": "^5.0.0" }
}`), nil)
	testing.expect(t, workspace_uses_astro(pkg_dir, nil, alloc), "package.json dependency on astro must return true")

	// 5. Minimal Astro workspace with `src/Page.astro` (no config, no package.json) -> true!
	src_only_dir := fmt.tprintf("%s/astro_src_only", tmp_root)
	testing.expect_value(t, os.make_directory_all(fmt.tprintf("%s/src/pages", src_only_dir)), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/src/pages/index.astro", src_only_dir), "---\n---\n<h1>Hi</h1>\n"), nil)
	testing.expect(t, workspace_uses_astro(src_only_dir, nil, alloc), "src/**/*.astro must return true")
}

// =============================================================================
// W2 Fix 4: Client `<script>` Isolation Emits Clean T3116 (Never `T3147`/`never`)
// =============================================================================

@(test)
test_e2e_client_script_isolation_emits_cannot_find_name_no_never_leak :: proc(t: ^testing.T) {
	// 1. Exact Lab 3 Bug 3 repro: `serverSecret` in client `<script>` emits E[T3116] cannot_find_name
	//    (ZERO E[T3147] used_before_assigned / `exp="never"` leaks), while `define:vars` keeps exact type.
	repro := `---
const serverSecret = "top-secret";
const countFromServer = 42;
---
<p>Scope isolation test</p>
<script>
	console.warn(serverSecret);
</script>
<script define:vars={{ countFromServer }}>
	const wrongType: string = countFromServer;
	console.warn(wrongType);
</script>
`
	{
		files := [1]program.Memory_File{{path = "/iso/Bug3.astro", content = repro}}
		roots := [1]string{"/iso/Bug3.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)

		testing.expect(t, !res.ok && res.has_errors)
		saw_cannot_find := false
		saw_count_err := false
		for d in res.diags.items {
			testing.expect(t, d.code != diag.DIAG_T_DEFINITE_ASSIGNMENT, fmt.tprintf("must not emit T3147 used_before_assigned: tag=%s exp=%q found=%q", d.tag, d.expected, d.found))
			testing.expect(t, d.expected != "never", fmt.tprintf("must not leak exp=\"never\": code=%v tag=%s found=%q", d.code, d.tag, d.found))
			if d.code == diag.DIAG_T_CANNOT_FIND_NAME && d.found == "serverSecret" {
				saw_cannot_find = true
				_, orig, ok := astro_original_source(res.prog, d.source_id)
				testing.expect(t, ok && _diag_slice(orig, d.span) == "serverSecret", "span must point exactly to serverSecret in <script>")
			}
			if d.code == diag.DIAG_T_TYPE_NOT_ASSIGNABLE {
				saw_count_err = true
			}
		}
		testing.expect(t, saw_cannot_find, "must emit E[T3116] cannot_find_name for serverSecret")
		testing.expect(t, saw_count_err, "define:vars countFromServer type mismatch must still emit E[T3131]")
	}

	// 2. Write to frontmatter var, property access on frontmatter var, and `Astro` access in `<script>`
	//    all emit clean E[T3116] without cascading `never` or `cannot_assign_to_const` errors.
	multi_leak := `---
const serverSecret = "top-secret";
---
<p>{serverSecret}</p>
<script>
	serverSecret = "mutated";
	console.log(serverSecret.length, Astro.url);
</script>
`
	{
		files := [1]program.Memory_File{{path = "/iso/Multi.astro", content = multi_leak}}
		roots := [1]string{"/iso/Multi.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)

		testing.expect(t, !res.ok && res.has_errors)
		t3116_secret := 0
		t3116_astro := 0
		for d in res.diags.items {
			testing.expect(t, d.code != diag.DIAG_T_DEFINITE_ASSIGNMENT, "must not emit T3147")
			testing.expect(t, d.expected != "never", "must not leak never")
			if d.code == diag.DIAG_T_CANNOT_FIND_NAME && d.found == "serverSecret" {
				t3116_secret += 1
			}
			if d.code == diag.DIAG_T_CANNOT_FIND_NAME && d.found == "Astro" {
				t3116_astro += 1
			}
		}
		testing.expect_value(t, t3116_secret, 2)
		testing.expect_value(t, t3116_astro, 1)
	}

	// 3. Zero false positives when frontmatter name is shadowed locally in `<script>` (param, block const,
	//    hoisted var, object property name, member access, or runtime `typeof`).
	no_fp := `---
const item = "server";
---
<p>{item}</p>
<script>
	function log(item: string) {
		console.log(item);
	}
	{
		const item = 123;
		console.log(item);
	}
	const obj = { item: "ok" };
	console.log(obj.item, typeof item);
	log("hi");
</script>
<script>
	if (Math.random() > 0.5) {
		var item = "hoisted";
	}
	console.log(item);
</script>
`
	{
		files := [1]program.Memory_File{{path = "/iso/NoFp.astro", content = no_fp}}
		roots := [1]string{"/iso/NoFp.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in no-fp script test: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "locally shadowed/property/typeof references must produce 0 errors")
	}
}

// =============================================================================
// Eco-W4: Real-Ecosystem Astro 7 Fixes (3-Param AstroComponentFactory & <script is:inline>)
// =============================================================================

@(test)
test_e2e_astro7_3param_component_factory_and_script_is_inline :: proc(t: ^testing.T) {
	// 1. Real Astro 7 3-parameter `AstroComponentFactory` (`(result, props, slots) => ...` + `isAstroComponentFactory`)
	//    must render `<Content />` cleanly, typed 3-param factory must check props, and arbitrary 3-arg functions must fail!
	factory_dts := `export interface AstroComponentFactory {
	(result: any, props: any, slots: any): any;
	isAstroComponentFactory?: boolean;
	moduleId?: string | undefined;
}
export interface TypedAstroFactory {
	(result: any, props: { heading: string }, slots: any): any;
	isAstroComponentFactory?: boolean;
}
export declare function renderEntry(): Promise<{ Content: AstroComponentFactory; Typed: TypedAstroFactory }>;
export declare function NotAComponent(a: string, b: number, c: boolean): void;
`
	ok_page := `---
import { renderEntry } from "./factory";
const { Content, Typed } = await renderEntry();
---
<article>
	<Content />
	<Content components={{ h1: Content }} />
	<Typed heading="Guide" />
</article>
`
	bad_page := `---
import { renderEntry, NotAComponent } from "./factory";
const { Typed } = await renderEntry();
---
<Typed heading={123} />
<NotAComponent />
`
	{
		files := [?]program.Memory_File{
			{path = "/a7/factory.d.ts", content = factory_dts},
			{path = "/a7/Ok.astro", content = ok_page},
		}
		roots := [1]string{"/a7/Ok.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in AstroComponentFactory ok test: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "3-param AstroComponentFactory (<Content />) must pass cleanly")
	}

	{
		files := [?]program.Memory_File{
			{path = "/a7b/factory.d.ts", content = factory_dts},
			{path = "/a7b/Bad.astro", content = bad_page},
		}
		roots := [1]string{"/a7b/Bad.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		testing.expect(t, !res.ok && res.has_errors, "wrong prop type on typed factory and arbitrary 3-arg function must fail")
		saw_prop_err := false
		saw_arg_count := false
		for d in res.diags.items {
			if d.code == diag.DIAG_T_ARG_COUNT_MISMATCH {
				saw_arg_count = true
			}
			if d.code == diag.DIAG_T_TYPE_NOT_ASSIGNABLE || d.code == diag.DIAG_T_ARG_NOT_ASSIGNABLE {
				saw_prop_err = true
			}
		}
		testing.expect(t, saw_prop_err, "typed 3-param AstroComponentFactory must still type-check props[1]")
		testing.expect(t, saw_arg_count, "arbitrary 3-param non-component function must still fail with arg_count_mismatch")
	}

	// 2. `<script is:inline>` bodies are NOT strict-TS-checked when `!checkJs`, while `define:vars` IS checked;
	//    when `checkJs: true`, `<script is:inline>` bodies ARE checked!
	inline_ok := `---
const siteOrigin = "https://example.com";
---
<script is:inline define:vars={{ siteOrigin }}>
	window.__ASTRO_ORIGIN__ = siteOrigin;
</script>
`
	inline_bad_dv := `---
const siteOrigin = "https://example.com";
---
<p>{siteOrigin}</p>
<script is:inline define:vars={{ missingFrontmatterVar }}>
	window.__ASTRO_ORIGIN__ = missingFrontmatterVar;
</script>
`
	// 2a. Default (`checkJs = false`): `<script is:inline>` body passes!
	{
		files := [1]program.Memory_File{{path = "/inl/Layout.astro", content = inline_ok}}
		roots := [1]string{"/inl/Layout.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in <script is:inline> (!checkJs): code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "<script is:inline> body must not be strict-TS-checked when !checkJs")
	}

	// 2b. Default (`checkJs = false`): `define:vars={{ missingFrontmatterVar }}` MUST STILL fail!
	{
		files := [1]program.Memory_File{{path = "/inl/BadDv.astro", content = inline_bad_dv}}
		roots := [1]string{"/inl/BadDv.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		testing.expect(t, !res.ok && res.has_errors, "define:vars expression on <script is:inline> must still be checked against frontmatter")
		saw_missing := false
		for d in res.diags.items {
			if d.code == diag.DIAG_T_CANNOT_FIND_NAME && d.found == "missingFrontmatterVar" {
				saw_missing = true
			}
		}
		testing.expect(t, saw_missing, "missing define:vars identifier must emit cannot_find_name")
	}

	// 2c. Explicit `checkJs = true`: `<script is:inline>` body IS type-checked and flags `window.__ASTRO_ORIGIN__`!
	{
		files := [1]program.Memory_File{{path = "/inl/CheckJs.astro", content = inline_ok}}
		roots := [1]string{"/inl/CheckJs.astro"}
		opts := default_astro_check_options()
		opts.load.options.check_js = true
		res := check_astro_memory(files[:], roots[:], opts, context.allocator)
		defer astro_check_result_destroy(&res)
		testing.expect(t, !res.ok && res.has_errors, "<script is:inline> body must be checked when checkJs: true")
		saw_prop_err := false
		for d in res.diags.items {
			if d.code == diag.DIAG_T_PROPERTY_NOT_EXIST && d.found == "__ASTRO_ORIGIN__" {
				saw_prop_err = true
			}
		}
		testing.expect(t, saw_prop_err, "checkJs: true must report property_not_exist on window.__ASTRO_ORIGIN__")
	}
}

@(test)
test_astro_svg_filters_mathml_and_invoker_button_attrs :: proc(t: ^testing.T) {
	ok_src := `---
const label = "Open Dialog";
---
<button type="button" command="show-modal" commandfor="dlg">{label}</button>
<svg viewBox="0 0 100 100">
	<defs>
		<filter id="glow">
			<feGaussianBlur stdDeviation="4" result="blur" />
			<feDropShadow dx="0" dy="2" stdDeviation="2" />
			<feMerge>
				<feMergeNode in="blur" />
				<feMergeNode in="SourceGraphic" />
			</feMerge>
		</filter>
	</defs>
	<text><textPath href="#curve">Astro SVG</textPath></text>
	<circle cx="50" cy="50" r="10">
		<animateTransform attributeName="transform" type="rotate" from="0" to="360" dur="2s" />
	</circle>
</svg>
<math display="block">
	<mfrac>
		<mi>a</mi>
		<mn>2</mn>
	</mfrac>
</math>
`
	{
		files := [1]program.Memory_File{{path = "/svgmath/Ok.astro", content = ok_src}}
		roots := [1]string{"/svgmath/Ok.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in astro svg/mathml test: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "Astro SVG filter primitives, textPath, MathML, and button command/commandfor must pass")
	}

	// Negative: invalid `button` `type` literal must still fail!
	bad_src := `<button type="invalid" command="show-modal">Bad</button>`
	{
		files := [1]program.Memory_File{{path = "/svgmath/Bad.astro", content = bad_src}}
		roots := [1]string{"/svgmath/Bad.astro"}
		res := check_astro_memory(files[:], roots[:], default_astro_check_options(), context.allocator)
		defer astro_check_result_destroy(&res)
		testing.expect(t, !res.ok && res.has_errors, "invalid button type attribute must still fail")
	}
}
