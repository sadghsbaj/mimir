# Modern Svelte 5 Syntax & Parser Specification (2025–2026)

> **Baseline:** `svelte@5.61.1` (`sveltejs/svelte` commit `5ae4b5933d31688bcd449c904ceaabd84404e865`, 2026-12-18).
> **Audience:** Lexer, parser, AST, and semantic engineers designing `mimir`'s Svelte frontend & embedded JS/TS/CSS integration.
> **Verified Against:** `references/svelte/packages/svelte/src/compiler/phases/1-parse/`, `types/{template,css,index}.d.ts`, `phases/2-analyze/`, `src/utils.js`, `tests/parser-modern/`, and `documentation/docs/`.

---

## 1. Parser Architecture & Design-From-Day-One Invariants

### 1.1 Document Pipeline & Embedded Languages
A `.svelte` file is a multi-language container parsed into `AST.Root`:
- **Top-level slots:** `module: Script | null` (`<script module>` / `<script context="module">`), `instance: Script | null` (`<script>`), `css: CSS.StyleSheet | null` (`<style>`), `options: SvelteOptions | null` (extracted & spliced from `<svelte:options>`), `fragment: Fragment` (template body), `comments: JSComment[]`, `metadata: { ts: boolean }`.
- **Preprocessing:** Strip leading UTF-8 BOM (`\uFEFF`) before parsing; `Parser` trims trailing whitespace (`template.trimEnd()`) while recording `root.end = original_template.length`.
- **TypeScript mode detection:** Pre-scans source for `<script ... lang="ts">` (skipping HTML comments `<!--...-->`). If `ts === false` and strict parsing hits `js_parse_error` or `expected_token`, the parser speculatively re-parses with `ts = true` to emit a `"did you forget to add lang=\"ts\"?"` hint (rejecting Flow `TSTypeCastExpression`).
- **JS/TS parser contract:** Uses Acorn (`sourceType: 'module'`, `ecmaVersion: 16` / ES2025) + `@sveltejs/acorn-typescript`. Fast-path `read_simple_expression` handles `{ident}` and `{a.b.c}` directly without invoking JS parser when file has LF-only line breaks.
- **TypeScript erasable subset (`remove_typescript_nodes.js`):** Only type-only TS constructs are supported natively (without a preprocessor). Compiler explicitly **rejects**: `TSEnumDeclaration`, `Decorator`, `PropertyDefinition.accessor`, constructor `TSParameterProperty` with `readonly`/accessibility modifiers, and `TSModuleDeclaration` (namespace) containing non-type nodes.
- **Strict vs. Loose Mode (`loose: true`, since 5.13):** Error-tolerant parsing for IDEs/language-tools (`parse(src, { modern: true, loose: true })`): recovers unclosed elements/blocks, malformed `{let }` / `{const x = }` declarations, broken expressions (via balanced bracket scan `find_matching_bracket` -> synthetic `Identifier { name: '' }`), incomplete `{#each foo. as x}` / `{#await foo. then x}`, `<div.` incomplete member component tags, and unclosed opening tags eating subsequent `<` or `{#`/`{/`/`{@`/`{:`.

### 1.2 Lexer & Grammar Traps (High Priority)
1. **JS comments inside opening tags:** `// line\n` and `/* block */` are valid directly between attributes inside `<div /* c */ a="1">` and appended to `root.comments` (`element.js:531`).
2. **Contextual `type` vs. `DeclarationTag`:** `{const ...}` / `{let ...}` start a `DeclarationTag`. `var`/`interface`/`enum` immediately error (`declaration_tag_invalid_type`). Because `type` is a contextual JS identifier, `{type ...}` probes via `parse_statement_at`: if `ExpressionStatement` (e.g. `{type instanceof /* probe */ Object}`), backtrack, `discard_comments(start)`, and re-parse as `ExpressionTag`; if `TSTypeAliasDeclaration`, error (`tag.js:74–149`).
3. **Generic snippet `<TypeParams>` cannot scan for `>`:** `{#snippet f<T extends () => void>(x: T)}` and `{#snippet g<T extends { b: "<" } | Set<"<>">>(x: T)}` require delegating directly to the TS type-parameter parser (`tsParseTypeParameters` with `const` modifier support, e.g., `<const T>`).
4. **`{#each}` TS `as` ambiguity:** In `{#each x as { y = z }}`, TS's `as` type assertion collides with Svelte's `as` clause. `TSParser.parseExprOp` speculatively tries `as` type assertions and rolls back to `left` if invalid; `tag.js:199–233` additionally strips trailing `TSAsExpression` and rolls back `SequenceExpression` for `{#each { length: 8 }, i}`.
5. **Comments before function bindings:** `bind:value={ /* ( */ () => v, (x) => v = x }` parses as a JS `SequenceExpression`; parentheses must be preserved during expression parsing and unwrapped via `remove_parens` while preserving attached leading/trailing comments.
6. **Declarative Shadow DOM `<slot>` (`<template shadowrootmode="...">`):** `<slot>` inside an ancestor with attribute `shadowrootmode` parses as `RegularElement`, NOT Svelte's legacy `SlotElement` (`element.js:177,461`).
7. **Raw-text & auto-closed elements:**
   - `<textarea>` parses a mixed `Text | ExpressionTag` sequence until `</textarea\s*>` (blocks `{#` and special tags `{@` inside are errors).
   - Non-top-level `<script>`/`<style>` (nested inside elements/blocks) consume raw text literally until `</script>`/`</style>`.
   - 16 HTML void elements (`area`, `base`, `br`, `col`, `command`, `embed`, `hr`, `img`, `input`, `keygen`, `link`, `meta`, `param`, `source`, `track`, `wbr`) + `!doctype` (case-insensitive) are implicitly self-closing; closing tag throws `void_element_invalid_content`.
   - HTML optional closing tags (`closing_tag_omitted`, e.g., `<p><p>`, `<li><li>`) auto-close parent `RegularElement` with warning `element_implicitly_closed`.
8. **Attribute `/>` edge case:** `<div a=/>` parses `a` with text value `"/"` followed by `>` (not self-closing); `<Component test={{a:1} />` intercepts Acorn's regex error at `/>` to report missing `}`.
9. **HTML entities:** Decode full WHATWG named/numeric entities including all 94 two-code-point named references (`&NotEqualTilde;` etc.); preserve `raw` vs decoded `data` on `Text` nodes.
10. **CSS `:nth-*(An+B of S)` without space before selector:** `REGEX_NTH_OF` matches `of` followed by whitespace OR immediately by `.`, `#`, `[`, `*`, `:`, `&` (minified `2n+1 of.foo`).

---

## 2. 2025–2026 Svelte 5 Feature Timeline (5.3 → 5.61.1)

| Version | Feature / Syntax Change | Status in `5.61.1` | Parser / AST Impact |
| :--- | :--- | :--- | :--- |
| **5.3** | `<svelte:boundary>` (`pending`, `failed`, `onerror`) | Stable | `SvelteBoundary` node (non-root-only) |
| **5.5** | Export top-level `{#snippet}` from `<script module>` | Stable | Semantic (cross-script export check) |
| **5.6** | `<input defaultValue>` / `defaultChecked` form reset | Stable | Semantic (non-static DOM property) |
| **5.9** | Function bindings `bind:prop={get, set}` / `{null, set}` | Stable | `BindDirective.expression` allows `SequenceExpression` |
| **5.13** | `parse(src, { loose: true })` error-tolerant mode | Stable | Recovery branches across `1-parse/` |
| **5.14** | `$inspect.trace(label?)` rune | Stable | Rune table (`utils.js:451`) |
| **5.16 / 5.19** | `class` clsx-style objects/arrays + `ClassValue` type | Stable (`class:` deprecated) | `Attribute.metadata.needs_clsx`; CSS pruning understands arrays/objects |
| **5.20** | `$props.id()` unique SSR/client-stable ID rune | Stable | Rune table (`utils.js:442`) |
| **5.25** | Reassignable/overridable `let x = $derived(...)` | Stable | Semantic (`const` remains read-only) |
| **5.29** | `{@attach expr}` attachments + `svelte/attachments` | Stable (`use:` deprecated) | `AttachTag` node inside element `attributes[]` |
| **5.33** | `fragments: 'tree'` compiler option (Trusted Types CSP) | Stable | Compiler option only |
| **5.36** | **Async Svelte** (`experimental.async: true`): `await` in `<script>`, `$derived`, templates; `$effect.pending()`, `$state.eager()`, `settled()` | Experimental (unflagged in v6) | `ExpressionMetadata.has_await`; `AwaitExpression` + `ForOfStatement` (`for await`); `{#await}` deprecated when enabled |
| **5.40** | `createContext<T>()` (`[get, set, has]` tuple) | Stable | Runtime API (`svelte`) |
| **5.42** | `fork(fn)` speculative async preloading | Stable | Runtime API (`svelte`) |
| **5.49** | Context wrapper functions passed to `mount`/`hydrate`/`render` | Stable | Runtime API |
| **5.51** | `transformError` option on `render`/`mount`/`hydrate` for SSR `<svelte:boundary>` | Stable | Runtime / SSR API |
| **5.56** | **Inline Declaration Tags** `{let ...}` & `{const ...}` | Stable (`{@const}` legacy) | **`DeclarationTag`** node; fragment scope (`transparent = false`); supports runes & `await` |
| **5.57** | `<select defaultValue>` form reset support | Stable | Semantic |
| **5.58** | Dev metadata for snippet names & instances | Stable | Transform only |
| **5.59–5.60** | **Custom Renderers** (`experimental.customRenderer`), `<svelte:options customRenderer="..." \| {null} />`, `svelte/renderer`, `bind:this` support | Experimental | `SvelteOptions.customRenderer: string \| null` (`read/options.js:39`) |
| **5.61** | **Legacy mode deprecated** (`legacy_mode_deprecated`, PR #19712) | Deprecated | Compiler warning once per legacy component |
| **5.x** | Generic snippets `{#snippet name<T>(x: T)}` | Stable | `SnippetBlock.typeParams?: string` |
| **5.x** | `<template shadowrootmode>` DSD `<slot>` + `hydratable()` + standalone `parseCss` (`StyleSheetFile`) | Stable | `element.js:461`, `read/style.js:696` |

---

## 3. Template Tags & Inline Declarations

All `{ ... }` constructs in fragment position dispatch in `state/tag.js`:

| Syntax | AST Node | Status | Grammar & Constraints |
| :--- | :--- | :--- | :--- |
| `{expr}` | `ExpressionTag` | Stable | Arbitrary JS/TS expression. Allows `{await expr}` (when `experimental.async`), `{$inspect(...)}`, `{$inspect(...).with(...)}`. Regex literals must be parenthesized `{(/a/).test(x)}`. |
| `{const decl}` / `{let decl}` | `DeclarationTag` | **New (5.56)** | Full JS/TS `VariableDeclaration` (`const` or `let`, multi-declarator, destructuring, TS annotations, optional `$state`/`$derived`/`await`). Valid **anywhere** in template; creates lexical block scope in enclosing fragment (`transparent = false`); runs before sibling expressions; runes mode only (`declaration_tag_no_legacy_mode`). Rejects `var`, `interface`, `enum`, `type` aliases (`TODO using`). |
| `{@const pat = expr}` | `ConstTag` | **Legacy** | Superseded by `{const x = $derived(y)}`. Only valid as immediate child of blocks, components, or `<svelte:boundary>`. Single declarator; unparenthesized `SequenceExpression` rejected (`const_tag_invalid_expression`), parenthesized `{@const a = (b, c)}` allowed. |
| `{@render callExpr}` | `RenderTag` | Stable | `expression` MUST be `CallExpression` or `ChainExpression` wrapping `CallExpression` (`{@render fn(a)}`, `{@render children?.()}`). |
| `{@html expr}` | `HtmlTag` | Stable | Raw unescaped HTML injection; invalid in custom renderers. |
| `{@debug}` / `{@debug a, b}` | `DebugTag` | **Deprecated** | Superseded by `{$inspect(...)}` in templates. Empty or comma-separated `Identifier`s only (no member/call expressions). |
| `{@attach expr}` | `AttachTag` | **New (5.29)** | **Opening-tag-only** (parsed in `state/element.js:541`, NOT `state/tag.js`!). Invalid in fragment body (`expected_tag`). Stored in `element.attributes[]`. Multiple allowed per element/component; falsy values are no-ops; on components passes Symbol-keyed prop (`ATTACHMENT_KEY = '@attach'`). |

---

## 4. Control-Flow & Snippet Blocks

Dispatched on `{#`, `{:`, `{/` in `state/tag.js`:

| Block | Syntax | AST Node & Key Fields | Edge Cases & Rules |
| :--- | :--- | :--- | :--- |
| **If** | `{#if test}...{:else if test2}...{:else}...{/if}` | `IfBlock { elseif: bool, test, consequent, alternate }` | `{:else if}` creates a nested `IfBlock { elseif: true }` inside parent `alternate` fragment; `{:elseif}` is a syntax error (`block_invalid_elseif`). Duplicate `{:else}` errors. |
| **Each** | `{#each expr [as pat] [, idx] [(key)]}...{:else}...{/each}` | `EachBlock { expression, context: Pattern \| null, index?: string, key?: Expression, body, fallback? }` | `as pat` is optional (`{#each { length: 8 }, i}` -> `context: null`). Pattern supports destructuring, defaults, rest, and TS `: Type` annotation (`read/context.js`). `index` is a bare identifier (no pattern). `(key)` is arbitrary expression. |
| **Await** | `{#await expr}...{:then [pat]}...{:catch [pat]}...{/await}`<br>`{#await expr then [pat]}...{:catch [pat]}...{/await}`<br>`{#await expr catch [pat]}...{/await}` | `AwaitBlock { expression, value: Pattern \| null, error: Pattern \| null, pending, then, catch }` | **Deprecated** when `experimental.async: true`. Both `pat` after `then`/`catch` and any clause are optional (`{:then}`, `{:catch}`). Patterns accept destructuring + TS `: Type`. |
| **Key** | `{#key expr}...{/key}` | `KeyBlock { expression, fragment }` | Destroys and recreates contents when `expr` changes. |
| **Snippet** | `{#snippet name[<TypeParams>](p1, p2 = d)}...{/snippet}` | `SnippetBlock { expression: Identifier, typeParams?: string, parameters: Pattern[], body }` | TS generics `<...>` stored as inner slice (without `<`/`>`). Params allow destructuring, defaults, TS types; **disallow** rest params (`...args`), `this` param, and optional bindings inside destructuring (`check_bindings`). Lexically scoped; direct children of `<Component>` or `<svelte:boundary>` become implicit props; top-level snippets may be exported via `<script module>`. |

> **Whitespace invariant:** In runes mode, opening `{` of `{#`, `{:`, `{/`, `{@` must not be followed by whitespace (validated in phase 2; legacy mode permitted `{ #if }`).

---

## 5. Async Svelte Syntax (`experimental.async: true`, Svelte 5.36+)

Requires runes mode (`legacy_await_invalid` otherwise) and `compilerOptions.experimental.async: true` (flag scheduled for removal in Svelte 6).

| Construct | Syntax Example | Notes |
| :--- | :--- | :--- |
| Top-level `<script>` `await` / `for await` | `const data = await fetchData();`<br>`for await (const chunk of stream) { ... }` | Runs sequentially inside instance script; validated in `visitors/AwaitExpression.js` (`function_depth === 1`). |
| Async `$derived` | `const total = $derived(await add(a, b));` | Reactive dependencies read **both before and after** `await` in the expression are tracked. Independent deriveds update concurrently (initial creation warns `await_waterfall` if sequential). |
| Template `await` expressions | `<p>{await getTitle()}</p>`<br>`<img src={await getUrl()} />`<br>`{const x = await load()}` | Independent template `await`s execute concurrently; state updates are synchronized until dependent `await`s settle. |
| Loading / Error Boundary | `<svelte:boundary>{#snippet pending()}...{/snippet}{#snippet failed(err, reset)}...{/snippet}...</svelte:boundary>` | `pending` renders on initial load (and SSR); subsequent updates use `$effect.pending()` count. |
| Eager / Speculative / Hydration APIs | `$state.eager(val)`, `$effect.pending()`, `await settled()`, `const f = fork(fn); f.commit() \| f.discard()`, `await hydratable('key', fn)` | `hydratable` serializes via `devalue` (incl. `Promise`, `Map`, `Set`, `URL`, `BigInt`) into SSR `<head>` with CSP `nonce` or `hash`. |

---

## 6. Elements, Components & Special `<svelte:...>` Tags

### 6.1 Tag Name Classification (`state/element.js:170–179`)
Precedence order on `<name ...>`:
1. **Meta tags (`svelte:*`):** Must be in the 10-entry `meta_tags` map (any other `svelte:*` throws `svelte_meta_invalid_tag`).
2. **Component (`Component`):** Matches `regex_valid_component_name` — either starts with Unicode uppercase `\p{Lu}` (e.g. `<Widget>`, `<SVG.Icon>`) OR has dot-notation member chain starting with `\p{ID_Start}` (e.g. `<my.stuff>`, `<a.b.c>`).
3. **`TitleElement`:** Tag name is `title` and nearest element/component/head ancestor is `SvelteHead`.
4. **`SlotElement` (legacy):** Tag name is `slot` AND no ancestor `RegularElement` has attribute `shadowrootmode`.
5. **`RegularElement`:** Valid HTML/SVG/MathML/custom element (`REGEX_VALID_TAG_NAME`), `<!DOCTYPE>`, or namespaced XML (`prefix:local`).

### 6.2 All 10 `<svelte:...>` Special Elements

| Tag | AST Node | Placement | Status | Specifics / Required Attributes |
| :--- | :--- | :--- | :--- | :--- |
| `<svelte:boundary>` | `SvelteBoundary` | Anywhere | Stable (5.3) | Props/snippets: `pending`, `failed(err, reset)`, `onerror(err, reset)`. |
| `<svelte:element>` | `SvelteElement` | Anywhere | Stable | Requires `this={expr}` (extracted to `node.tag`, removed from `attributes[]`). `bind:this` + `this={expr}` allowed together. |
| `<svelte:window>` | `SvelteWindow` | Root-only, max 1 | Stable | No children; window events/bindings. |
| `<svelte:document>` | `SvelteDocument` | Root-only, max 1 | Stable | No children; document events/bindings. |
| `<svelte:body>` | `SvelteBody` | Root-only, max 1 | Stable | No children; body events/attachments/actions. |
| `<svelte:head>` | `SvelteHead` | Root-only, max 1 | Stable | Children injected into `<head>`; `<title>` becomes `TitleElement`. |
| `<svelte:options>` | `SvelteOptions` | Root-only, max 1 | Stable | No children; extracted into `root.options`. |
| `<svelte:component>` | `SvelteComponent` | Anywhere | **Legacy** | Requires `this={expr}` (extracted to `node.expression`). In Svelte 5, components are dynamic directly (`<MyComp />`, `<obj.Comp />`). |
| `<svelte:self>` | `SvelteSelf` | Anywhere | **Legacy** | Replaced by self-importing the `.svelte` file. |
| `<svelte:fragment>` | `SvelteFragment` | Anywhere | **Legacy** | Replaced by `{#snippet}`. |

### 6.3 `<svelte:options>` Valid Attributes (`read/options.js`)
Only `Attribute` nodes allowed (no spreads/directives):
- `runes={true | false}` — force runes or legacy mode (`runes={false}` emits `legacy_mode_deprecated`).
- `namespace="html" | "svg" | "mathml"` (also accepts W3C SVG/MathML namespace URIs).
- `css="injected"` — inline style injection (disallowed with `customRenderer`).
- `customRenderer="module-path" | {null}` (**New 5.59**, requires `experimental.customRenderer`).
- `customElement="my-tag" | { tag?, shadow?: 'open' | 'none' | ObjectExpression, props?: Record<string, { attribute?, reflect?, type?: 'String'|'Number'|'Boolean'|'Array'|'Object' }>, extend?: fn }` (`null` ignored for v3/4 compat; removed `tag="..."` throws `svelte_options_deprecated_tag`).
- Legacy (deprecated, ignored in runes mode): `immutable={bool}`, `accessors={bool}`, `preserveWhitespace={bool}`.

---

## 7. Attributes, Shorthands, Spreads & Directives

### 7.1 Attribute Forms (`state/element.js:526–730`)

| Syntax | AST Node | `value` Representation | Notes |
| :--- | :--- | :--- | :--- |
| `disabled` | `Attribute` | `true` | Boolean shorthand. |
| `a="foo"` / `a='foo'` / `a=foo` | `Attribute` | `[Text]` | Quoted or unquoted static text; empty `""` -> `[Text { raw: '', data: '' }]`. |
| `a={expr}` | `Attribute` | `ExpressionTag` | Unquoted single expression (non-array!). |
| `a="{expr}"` | `Attribute` | `[ExpressionTag]` | Quoted single expression -> array! (Svelte 6 will coerce to string.) |
| `a="x{y}z"` / `a=x{y}z` | `Attribute` | `Array<Text \| ExpressionTag>` | Concatenated sequence (`read_sequence`). |
| `{name}` | `Attribute` | `ExpressionTag` | Shorthand for `name={name}`; `name` must be valid JS identifier. |
| `{...expr}` | `SpreadAttribute` | `expression: Expression` | Order-significant with sibling attributes; carries Symbol attachments. |
| `{@attach expr}` | `AttachTag` | `expression: Expression` | Element/component attachment (5.29+). |
| `--var="val"` / `--var={x}` | `Attribute` | Same as regular attribute | CSS custom property on components; wraps in `<svelte-css-wrapper style="display: contents; ...">` (or `<g>` in SVG). Cannot be spread. |
| `class={{ a, b: false }}` / `class={[x, y && 'z']}` | `Attribute` | `ExpressionTag` | **New (5.16):** clsx-style object/array flattening; explicit `{ foo: false }` removes earlier `foo`, `undefined` preserves it. |
| `onclick={fn}` / `onclickcapture={fn}` | `Attribute` | `ExpressionTag` | Case-sensitive event attributes (replaces `on:`). `*capture` sets capture phase (except `gotpointercapture`/`lostpointercapture`). 22 events delegated; `touchstart`/`touchmove` passive by default. |

### 7.2 Directives (`prefix:name[|mod1|mod2][={expr}]`)

| Directive | AST Node | Modifiers | Shorthand (`dir:x`) | Value Form | Status |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `bind:prop` | `BindDirective` | None | `expression = Identifier(prop)` | `{lvalue}` or **function binding** `{get, set}` / `{null, set}` (`SequenceExpression`, 5.9+) | Stable |
| `style:prop` | `StyleDirective` | `important` | `value = true` | `true \| ExpressionTag \| Array<Text \| ExpressionTag>` (supports `--custom-prop`) | Stable |
| `transition:` / `in:` / `out:` | `TransitionDirective` | `local`, `global` | `expression = null` | `{params}` or omitted; sets `intro: bool`, `outro: bool` | Stable |
| `animate:fn` | `AnimateDirective` | None | `expression = null` | `{params}` or omitted (keyed `{#each}` immediate child) | Stable |
| `class:name` | `ClassDirective` | None | `expression = Identifier(name)` | `{expr}` or omitted | **Deprecated** (use `class={...}`) |
| `use:action` | `UseDirective` | None | `expression = null` | `{param}` or omitted | **Deprecated** (use `{@attach}`) |
| `on:event` | `OnDirective` | `capture`, `nonpassive`, `once`, `passive`, `preventDefault`, `self`, `stopImmediatePropagation`, `stopPropagation`, `trusted` | `expression = null` (event forwarding) | `{handler}` or omitted | **Legacy** (use `onevent={fn}`) |
| `let:name` | `LetDirective` | None | `expression = null` | `{Identifier \| ArrayExpression \| ObjectExpression}` | **Legacy** (slot props) |

**Duplicate collision rule (`element.js:245–261`):** `Attribute` and `BindDirective` share one namespace (`bind:x` collides with `x`, **except** `this` for `<svelte:element bind:this this={tag}>`). `ClassDirective` and `StyleDirective` each have separate namespaces. Multiple `use:`, `on:`, `{@attach}`, `{...spread}` are allowed.

---

## 8. `<script>` and `<style>` Blocks

### 8.1 Top-Level `<script>` (`read/script.js`)
- Max **one** instance `<script>` (`root.instance`) and **one** module `<script module>` (`root.module`); duplicates throw `script_duplicate`.
- Top-level `<script>` and `<style>` use `read_static_attribute` (no `{expr}` values or directives).
- **Allowed attributes:** `module` (boolean only; `module="x"` throws `script_invalid_attribute_value`), `context="module"` (legacy equivalent), `lang="ts"` (enables TS mode), `generics="T extends Foo, U = Bar"` (component type parameters for tooling/`svelte-check`). Unknown attributes warn (`script_unknown_attribute`).
- **Reserved attributes (hard error `script_reserved_attribute`):** `server`, `client`, `worker`, `test`, `default`.
- Leading HTML comment immediately preceding `<script>` is attached to `content.leadingComments` so `<!-- svelte-ignore ... -->` works on scripts.

### 8.2 Top-Level `<style>` (`read/style.js`)
- Max **one** top-level `<style>` (`root.css`; duplicate throws `style_duplicate`).
- Static attributes (e.g., `lang="scss"` for preprocessors; native parser parses standard CSS + Svelte extensions).
- Leading HTML comment attached to `css.content.comment` for `svelte-ignore`.
- Standalone CSS entrypoint: `Parser.forCss(source)` + `parse_stylesheet(parser)` produces `CSS.StyleSheetFile`.

---

## 9. Complete Svelte 5 Runes & Compiler-Recognized Symbols

Exact 18 entries from `RUNES` in `packages/svelte/src/utils.js:431–453` (detected via `get_rune` when root `$...` identifier has no local lexical binding in scope):

| Rune | Category | Valid Contexts & Notes |
| :--- | :--- | :--- |
| `$state(init?)` | State creation | `let` decl, class field, first `this.x = $state(...)` in constructor, `{let ...}` `DeclarationTag`. Deeply proxies plain objects/arrays. |
| `$state.raw(init?)` | State creation | Same positions; non-proxied (reassign-only). |
| `$state.snapshot(val)` | State utility | Anywhere; strips state proxy via deep clone (`toJSON`-aware). |
| `$state.eager(val)` | Async state (5.36+) | Anywhere; bypasses synchronized async batching / reads latest value inside `$effect` teardown. |
| `$derived(expr)` | State creation | `let`/`const` decl, class field, constructor field, `{let/const ...}` `DeclarationTag`. Overridable if `let` (5.25+). Supports `await` (5.36+). Destructurable reactively. |
| `$derived.by(fn)` | State creation | Same positions; accepts thunk `() => ...`. |
| `$props()` | Component input | Top-level of instance `<script>` only (once per component). Supports destructuring, defaults, rename, `...rest`. |
| `$props.id()` | Component ID (5.20+) | Top-level of instance `<script>` (`const uid = $props.id()`); constant binding (`constant_assignment` if reassigned). |
| `$bindable(fallback?)` | Prop modifier | Only as default initializer in `$props()` destructuring. |
| `$effect(fn)` | Side effect | Anywhere inside an active effect scope; optional teardown return fn (state momentarily reverted during teardown). |
| `$effect.pre(fn)` | Pre-DOM effect | Runs before DOM updates (after block updates when `experimental.async: true`). |
| `$effect.tracking()` | Tracking probe | Returns `boolean` indicating whether currently inside a tracking context. |
| `$effect.root(fn)` | Manual effect scope | Non-tracked root scope returning `destroy()`; usable outside component init. |
| `$effect.pending()` | Async count (5.36+) | Returns count of pending promises in current `<svelte:boundary>` (excludes child boundaries). |
| `$inspect(...vals)` | Dev debug | Script statement or standalone template `{$inspect(x)}` (`is_inspect_tag`). No-op in production. |
| `$inspect(...).with(fn)` | Dev debug | Custom callback `(type: 'init' \| 'update', ...vals) => void`; also valid in template `ExpressionTag`. |
| `$inspect.trace(label?)` | Dev trace (5.14+) | Must be **first statement** of a function body (effect/derived). |
| `$host()` | Custom elements | Returns host `HTMLElement` in `customElement` components (client-side). |

**Identifier & Module Rules:**
- `$`-prefixed variable declarations are forbidden at module/component top level (`$` -> `dollar_binding_invalid`; `$foo` -> `dollar_prefix_invalid`, reserved for store auto-subscriptions & runes; function params & `import type` exempt).
- `.svelte.js` / `.svelte.ts` modules are always compiled in runes mode (`compileModule`); exported `$state` variables cannot be directly reassigned across module boundaries.

---

## 10. CSS Svelte Extensions & Scoping Semantics

Verified against `read/style.js` and `2-analyze/css/{css-analyze,utils}.js`:

### 10.1 Parser Extensions (`read/style.js`)
- Supports CSS Nesting (`&` -> `NestingSelector`, nested `Rule` and `Atrule` inside `Block` via lookahead in `read_block_item`).
- Supports `:global(...)` (`PseudoClassSelector { name: 'global', args: SelectorList }`) and `:global` (`PseudoClassSelector { name: 'global', args: null }`).
- Supports `::pseudo-el(args)` functional pseudo-elements (`PseudoElementSelector.args`), namespace prefixes `ns|tag` / `*|tag`, `<an+b> [of <S>]` (`Nth`), keyframe `Percentage`, HTML `<!--` / `-->` CDO/CDC tokens at stylesheet top level, and empty custom property declarations (`--x:;`).
- Comments captured in `StyleSheet.comments[]` with `position` offset inside declaration values / at-rule preludes.

### 10.2 Scoping & Global Validation Rules (`css-analyze.js` & `css/utils.js`)
- **`:global(...)` constraints:**
  - Cannot place `:global(type)` after another simple selector in a compound (`.a:global(div)` -> `css_global_invalid_selector_list`).
  - Cannot place a `TypeSelector` after `:global(...)` (`:global(.a)div` -> `css_type_selector_invalid_placement`).
  - Multi-selector list `:global(a, b)` only valid when standalone; inside compound/complex selector throws `css_global_invalid_selector`.
  - `:global(...)` cannot appear in the middle of a complex selector (`div :global(span) p` -> `css_global_invalid_placement`), unless all following relative selectors are also global.
- **`:global { ... }` block & combinator form:**
  - `:global { div { ... } }` or `.a :global { .b .c { ... } }` sets `Rule.metadata.is_global_block = true`; everything nested inside (including `@keyframes`) is unscoped.
  - `.a :global .b .c` makes everything after `:global` global-like.
  - Bare `:global` cannot be nested inside another pseudo-class (`:is(:global)` -> `css_global_block_invalid_placement`).
- **Global `@keyframes`:** `@keyframes -global-foo` strips `-global-` prefix and remains unscoped; `@keyframes foo` inside `:global { ... }` is also unscoped; otherwise hashed to component scope.
- **Global-like selectors (`is_global_like`):** `:host`, `:root` (UNLESS compound also has `:has(...)`, e.g. `:root.y:has(.x)` still scopes `.x`), and `::view-transition`, `::view-transition-group`, `::view-transition-old`, `::view-transition-new`, `::view-transition-image-pair`.
- **`:is()` / `:where()` / `:has()` / `:not()` scoping (`is_unscoped_pseudo_class`):**
  - `:is(...)`, `:where(...)`, `:has(...)` are scoped UNLESS every inner selector is global.
  - `:not(...)` is unscoped when every argument is a single `RelativeSelector` (e.g. `:not(.a)`), but scoped when any argument has combinators (e.g. `:not(.a .b)`), unless all inner selectors are global.
- **Specificity preservation:** First scoping class adds `.svelte-<hash>` (+0-1-0); repeated scoping classes within the same selector use `:where(.svelte-<hash>)` (+0-0-0).

---

## 11. Modern AST Catalog (`types/template.d.ts` & `types/css.d.ts`)

- **Container:** `Root`, `Fragment`, `Script`, `SvelteOptions` (parsed from intermediate `SvelteOptionsRaw`), `JSComment`
- **Leaf / Text / Comment:** `Text`, `Comment`
- **Tags (7):** `ExpressionTag`, `DeclarationTag`, `ConstTag`, `HtmlTag`, `RenderTag`, `AttachTag`, `DebugTag`
- **Blocks (5):** `IfBlock`, `EachBlock`, `AwaitBlock`, `KeyBlock`, `SnippetBlock`
- **Elements (14):** `RegularElement`, `Component`, `TitleElement`, `SlotElement`, `SvelteBoundary`, `SvelteElement`, `SvelteWindow`, `SvelteDocument`, `SvelteBody`, `SvelteHead`, `SvelteOptions` (raw), `SvelteComponent`, `SvelteSelf`, `SvelteFragment`
- **Attributes & Directives (11):** `Attribute`, `SpreadAttribute`, `AttachTag`, `BindDirective`, `StyleDirective`, `ClassDirective`, `TransitionDirective`, `AnimateDirective`, `UseDirective`, `OnDirective`, `LetDirective`
- **CSS AST (16):** `StyleSheet`, `StyleSheetFile`, `CSSComment`, `Atrule`, `Rule`, `Block`, `Declaration`, `SelectorList`, `ComplexSelector`, `RelativeSelector`, `Combinator`, `TypeSelector`, `IdSelector`, `ClassSelector`, `AttributeSelector`, `PseudoClassSelector`, `PseudoElementSelector`, `NestingSelector`, `Nth`, `Percentage`

---

## 12. Official Parser Test Corpus (`tests/parser-modern/`)

- **Location:** `references/svelte/packages/svelte/tests/parser-modern/`
- **Total count:** **32 sample directories** (65 files total: `test.ts` + 32 × `{input.svelte, output.json}`). *(Note: `tests/parser-legacy/samples/` holds an additional 84 legacy-AST parser samples in upstream git, intentionally not checked out.)*
- **Harness (`test.ts`):**
  1. For each sample: runs `parse(input, { modern: true, loose })` (where `loose = dir.startsWith('loose-')`) and deep-equals against `output.json`.
  2. For all 26 non-loose samples: round-trips `print(ast)` -> `parse(printed, { modern: true })` and asserts structural AST equality (ignoring spans/comments and normalizing text whitespace).
  3. Inline unit tests: snippet `<T /* comment */>` preservation across `print()`, UTF-8 BOM stripping, and **94 two-code-point WHATWG HTML entities** decoded identically in text, quoted attrs, and unquoted attrs.
- **32 Sample Categories:**
  - **Modern Svelte 5 syntax (11):** `attachments`, `generic-snippets`, `generic-snippet-arrow-function`, `snippets`, `template-shadowroot`, `options`, `typescript-in-event-handler`, `type-annotation-optional-property`, `each-block-object-pattern`, `each-block-object-pattern-special-characters`, `tag-type-identifier-probe-comment`
  - **Comments & parens (6):** `comment-in-tag`, `comment-before-function-binding`, `comment-before-parenthesized-expression`, `comment-before-script`, `const-tag-parenthesized-init`, `const-tag-trailing-comment`
  - **Loose / error recovery (6):** `loose-declaration-tag`, `loose-invalid-block`, `loose-invalid-expression`, `loose-unclosed-open-tag`, `loose-unclosed-tag`, `loose-valid-each-as`
  - **Blocks & markup basics (6):** `if-block`, `if-block-else`, `if-block-elseif`, `parens`, `script-style-no-markup`, `semicolon-inside-quotes`
  - **CSS parser edge cases (3):** `css-nth-of-minified`, `css-nth-syntax`, `css-pseudo-classes`
