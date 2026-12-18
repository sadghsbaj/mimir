# Modern CSS Features Reference (2023–2026)

> **Scope:** CSS syntax, `@`-rules, selectors, pseudo-classes/elements, functions, values, units, color syntax, and properties shipped in **at least one major engine** (Chromium/Blink, Safari/WebKit, Firefox/Gecko) across **2023–2026**, plus a short watchlist of flagged/draft grammars.
> **Audience:** Lexer, parser, AST, and semantic engineers building `mimir`'s CSS engine.
> **Reference Cross-Check:** Audited against `references/biome-css/xtask/codegen/css.ungram` and `references/lightningcss/src/`.

**Column Legend**
- **Category:** `grammar` | `@rule` | `selector` | `pseudo` | `function` | `value` | `unit` | `property`
- **Parser Impact:**
  - `None` — parses via existing generic declaration/value/selector grammar
  - `Lexer` — new token/character/unit/delimiter handling
  - `Selector` — selector combinator, nesting, pseudo-class/element argument grammar
  - `AtRule` — new `@`-rule prelude, condition, or block-body grammar
  - `Value` — specialized value/function syntax breaking standard comma-separated expression assumptions
  - `Declaration` — declaration list / block / nesting interleaving / CSS-wide keyword behavior
  - `Semantic` — new known property/unit/function/at-rule/pseudo symbol tables, type checking, or specificity rules

---

## 1. Parser & Lexer Impact Checklist (Design-From-Day-One)

Every item below breaks naive CSS2/CSS3 parsers or tripped up existing Rust parsers (Biome / LightningCSS). Design the core lexer, recursive-descent parser, and AST for these invariants from day one.

### 1.1 Lexer & Token-Level Requirements
- [ ] **Dashed identifiers (`<dashed-ident>`) as first-class tokens/nodes:** Used everywhere beyond custom properties — `@property --x`, `@position-try --x`, `@function --x(...)`, `--x(...)` call sites, `anchor-name: --a`, `timeline-trigger-name: --t`, `random(--id, ...)`, `param(--k, v)`. Preserve case sensitivity.
- [ ] **Comparison & range tokens in preludes/conditions:** `<`, `<=`, `>`, `>=`, `=` inside `@media`, `@container` (size AND `style()`), and `if(style(...))` / `if(media(...))`.
- [ ] **`@`-token inside function parens:** `@supports at-rule(@starting-style)` passes an `<at-keyword-token>` directly inside function arguments.
- [ ] **`<` and `>` angle-bracket syntax types:** `type(<length> | <percentage>)`, `@function --f(--x <color>: red) returns <length>#` contain `<`, `>`, `|`, `#`, `+`, `*` inside parameter lists and `type()`. Note: `<ident>` is NOT a comparison operator here; context disambiguates.
- [ ] **Known unit table:** Must include font-root & viewport & container units (`lh`, `rlh`, `cap`, `rcap`, `ch`, `rch`, `ex`, `rex`, `ic`, `ric`, `sv*`, `lv*`, `dv*`, `cqw`, `cqh`, `cqi`, `cqb`, `cqmin`, `cqmax`, `x`).
- [ ] **Typed arithmetic operators inside `calc()`:** `calc(100px / 10px)` and `calc(10em / 1px * 1deg)` require arbitrary unit division/multiplication without rejecting `<dimension> / <dimension>`.

### 1.2 Grammar-Breaking Constructs (High Priority)
1. **`if()` contains `;` and `:` inside function parens:**
   - Grammar: `if( [ <if-branch> ; ]* <if-branch> ;? )`, `<if-branch> = [ <boolean-expr[<if-test>]> | else ] : <declaration-value>?`
   - **Trap:** Semicolon `;` inside `if(...)` MUST NOT terminate the enclosing CSS declaration! Colon `:` separates condition from branch value (which itself may contain commas, spaces, functions, or nested `if()`).
   - `<if-test>` includes `style(<style-query>)`, `media(<media-query>)`, `supports(<supports-condition> | <declaration>)`.
2. **`@function` prelude + typed params + mixed block body:**
   - Grammar: `@function <dashed-ident>( [ <dashed-ident> <css-type>? [ : <default-value> ]? ]#? ) [ returns <css-type> ]? { <declaration-rule-list> }`
   - **Trap:** Function name is a `<function-token>` starting with `--` (no space before `(`). Parameters have optional `<css-type>` (`<length>` or `type(<length> | <percentage>)`) AND optional `: <default-value>`. Body allows local `--var` declarations, `result: ...;`, AND nested conditional at-rules (`@media`, `@supports`, `@container`)!
   - **Call sites:** Any `--ident(...)` in a property value is a valid custom function call.
3. **Unified `<css-type>` & typed `attr()`:**
   - Grammar: `attr( <attr-name> [ type(<syntax>) | raw-string | number | <attr-unit> ]? [ , <declaration-value> ]? )`
   - `<attr-name>` supports namespace prefix `ns|attr`. `<syntax>` supports `*`, `<type-name>`, `#`/`+` multipliers, `|` alternation, and `<ident>` keywords.
   - **Trap:** Space-separated `<attr-name> <type>` BEFORE optional comma fallback; `<attr-unit>` can be `%` (`<delim-token>` / percent) or unit ident (`px`, `rem`).
4. **Expanded `@container` grammar (4 query types + optional query + range style):**
   - Optional query (name-only): `@container sidebar { ... }` (Chrome 148 / FF 149).
   - `scroll-state(<scroll-state-query>)`: `stuck`, `snapped`, `scrollable`, `scrolled` with `not`/`and`/`or`.
   - `anchored(<anchored-query>)`: e.g., `@container anchored(fallback: flip-block) { ... }` (Chrome 143).
   - `style(<style-query>)` **with range operators**: `@container style(--pad > 1em)`, `@container style(10px <= --gap <= 20px)` (Chrome 142).
5. **CSS Nesting + `CSSNestedDeclarations` interleaving:**
   - Relaxed nesting: nested qualified rules do NOT require `&` (e.g., `.a { div { ... } }`, `.a { > .b { ... } }`).
   - Interleaved declarations after nested rules: `.a { color: red; .b {} color: blue; }` — parser MUST preserve source order (declarations after nested rules become implicit `CSSNestedDeclarations`, NOT hoisted before `.b`).
   - Conditional rules (`@media`, `@supports`, `@container`, `@scope`, `@layer`, `@starting-style`) directly inside style rules accept `<block-contents>` (mixed declarations + nested rules). Direct declarations inside `@scope { color: red; }` are valid.
6. **Extended functional pseudo-elements & pseudo-classes + chained pseudos:**
   - **Wildcard/selector arguments in functional pseudo-elements:** `::scroll-button(*)`, `::view-transition-group(*.card)`, `::view-transition-group(.hero)`, `::view-transition-group-children(cards)`, `::picker(select)`.
   - **Chained pseudo-elements & state-on-pseudo-element:** `::column::scroll-marker:target-current`, `::before::marker`, `::search-text:current`, `::scroll-button(inline-end):disabled`.
   - **Integer/An+B/list pseudo-classes:** `:heading(1, 2)`, `:nth-child(2n+1 of .item)`, `:active-view-transition-type(slide, fade)`, `:state(checked)`.
7. **`@supports` new test functions & `@import` conditions:**
   - `@supports at-rule(@starting-style)` (takes `@`-keyword), `@supports named-feature(anchor-position-follows-transforms)`, `@supports font-tech(color-COLRv1)`, `@supports font-format(woff2)`, `@supports selector(...)`.
   - `@import "a.css" layer(base) supports(display: grid) (width > 40rem);`
8. **New value/function micro-grammars:**
   - `calc-size(<calc-size-basis>, <calc-sum>)`: introduces contextual keyword `size` inside math expressions (`calc-size(auto, size + 10px)`).
   - `shape(from <pos>, line to <pos>, curve to <pos> with <pos> / <pos>, arc to <pos> of <len> cw large, close)`: rich English-like command grammar inside parens.
   - `random([<caching-opts>,] <min>, <max> [, by <step>])`: optional `<dashed-ident>` / `element-shared` / `per-element` / `fixed <num>` + `by <step>`.
   - Relative color syntax + `alpha()`: `oklch(from var(--c) calc(l + .1) c h / 50%)`, `alpha(from var(--c) / 25%)`, multi-color `color-mix(in oklch, red 20%, blue 30%, green)`.
   - `@keyframes` named timeline ranges: `entry 0%`, `exit 100%`, `cover 50%`, `contain 20%`, `entry-crossing 0%`, `exit-crossing 100%`, **`scroll 50%`** (Chrome 147).
   - Gap decorations `repeat()` in rule lists: `column-rule-color: repeat(auto, red, blue);`, comma-separated `column-rule: 2px solid red, 1px dashed blue;`.

### 1.3 Reference Parser Gap Matrix (Biome vs. LightningCSS)

| Construct | `biome-css` (`css.ungram`) | `lightningcss` (`src/`) | `mimir` Target |
| :--- | :--- | :--- | :--- |
| `if()` (`;` branches, `style`/`media`/`supports`) | Dedicated `CssIfFunction` | Missing (raw tokens) | Dedicated AST node |
| `@function --f(...) returns <t>` | Dedicated `CssFunctionAtRule` | Missing (`Unknown`) | Dedicated AST node |
| Typed `attr(x type(<t>), fb)` | Dedicated `CssAttrFunction` + `AnyCssSyntax` | Missing (raw tokens) | Dedicated AST node |
| `@container` name-only (optional query) | **GAP:** `query` required | Supported (`Option`) | Optional `query` |
| `@container scroll-state(...)` | Dedicated `CssContainerScrollStateQueryInParens` | Dedicated `ScrollStateQuery` | Dedicated AST node |
| `@container anchored(...)` | **GAP:** falls back to `AnyCssValue` | **GAP:** `Unknown` | Dedicated AST node |
| `@container style(--x > 1em)` range | **GAP:** only `CssDeclaration` | **GAP:** only `Declaration`/`Property` | Range + decl + boolean |
| `@supports at-rule(@x)` / `named-feature()` | **GAP:** falls back to `AnyCssValue` | **GAP:** `Unknown` | Dedicated AST nodes |
| `::scroll-button(*)` / `::view-transition-group(*.c)` | **GAP:** `CssPseudoElementFunction` only accepts `CssIdentifier*` | `ViewTransitionPartSelector` exists; `scroll-button` **GAP** | Generalized pseudo-elem args |
| `@keyframes scroll 50%` range | **GAP:** only 6 view ranges (`cover`..`exit-crossing`) | Partial | Include `scroll` range |
| `::scroll-marker` / `::column` / `:heading()` / `:has-slotted` | Generic pseudo nodes | **GAP:** warns unsupported | First-class semantic table |
| `CSSNestedDeclarations` order preservation | Preserved in `CssDeclarationOrRuleList` | Supported | Preserved in mixed block |

---

## 2. Features Shipped in 2023

| Feature / Syntax | Category | Minimal Syntax Example | Browser Support | Parser Impact |
| :--- | :--- | :--- | :--- | :--- |
| CSS Nesting (`&` + relaxed nesting) | `grammar` | `.card { color: red; > .title { font-weight: 700; } &:hover {} }` | Baseline Dec 2023 (Chr 112/120, Saf 16.5/17.2, FF 117) | `Selector`, `Declaration` |
| `:has()` relational pseudo-class | `pseudo` | `.card:has(> img, + .note) {}` | Baseline Dec 2023 (Chr 105, Saf 15.4, FF 121) | `Selector` (relative selector list) |
| `:nth-child(An+B of S)` / `:nth-last-child()` | `pseudo` | `li:nth-child(2n+1 of .visible) {}` | Baseline 2023 (Chr 111, Saf 9, FF 113) | `Selector` (`of <selector-list>`) |
| `:user-valid` / `:user-invalid` | `pseudo` | `input:user-invalid { border-color: red; }` | Baseline Nov 2023 (Chr 119, Saf 16.5, FF 88) | `Semantic` |
| `:popover-open` | `pseudo` | `[popover]:popover-open { opacity: 1; }` | Chr 114+, Saf 17+, FF 125+ (Baseline 2024) | `Semantic` |
| `@scope` (start / `to` end / implicit) | `@rule` | `@scope (.card) to (.slot) { :scope { padding: 1rem; } }` | Chr 118+, Saf 17.4+, FF 146+ (Baseline 2025) | `AtRule`, `Selector` (`:scope`) |
| `@starting-style` | `@rule` | `@starting-style { .dialog { opacity: 0; } }` | Chr 117+, Saf 17.5+, FF 129+ (Baseline 2024) | `AtRule` (conditional block) |
| `@container` size queries & `cq*` units | `@rule`, `unit` | `@container card (inline-size >= 30cqi) {}` | Baseline Feb 2023 (Chr 105, Saf 16, FF 110) | `AtRule`, `Lexer` (`cqw`/`cqh`/`cqi`/`cqb`/`cqmin`/`cqmax`) |
| `@container style(--var: val)` | `@rule` | `@container style(--theme: dark) { .btn {} }` | Chr 111+, Saf 18+, FF 151+ (Baseline 2026) | `AtRule` |
| `@media` range syntax | `grammar` | `@media (400px <= width < 900px) {}` | Baseline 2023 (Chr 104, Saf 16.4, FF 63) | `AtRule`, `Lexer` (`<=`/`>=`/`<`/`>`/`=`) |
| New `@media` features (`scripting`, `update`, `prefers-reduced-transparency`, `overflow-block`/`inline`, `inverted-colors`, `video-dynamic-range`) | `value` | `@media (scripting: enabled) and (update: fast) {}` | Chr 118–120+, Saf 16+, FF 113+ (varies) | `Semantic` |
| `@supports font-tech()` / `font-format()` | `@rule` | `@supports font-tech(color-COLRv1) and font-format(woff2) {}` | Baseline 2023 (Chr 111, Saf 17, FF 111) | `AtRule` |
| `@import` `layer()` & `supports()` | `@rule` | `@import "ui.css" layer(ui.base) supports(display: grid);` | Baseline 2023 (Chr 122 `supports()`, Saf 17.5, FF 115) | `AtRule` |
| `@font-palette-values` & `font-palette` | `@rule`, `property` | `@font-palette-values --dark { font-family: Rocher; override-colors: 0 #fff; }` | Baseline 2023 (Chr 101, Saf 15.4, FF 107) | `AtRule` (dashed ident) |
| `@counter-style` | `@rule` | `@counter-style thumbs { system: cyclic; symbols: "👍"; }` | Baseline 2023 (Chr 91, Saf 17, FF 33) | `AtRule` |
| Color Level 4 spaces (`oklch`, `oklab`, `lab`, `lch`, `hwb`, `color()`) | `function` | `color: oklch(65% 0.15 240 / 80%); color: color(display-p3 1 0.5 0);` | Baseline 2023 (Chr 111, Saf 15/15.4, FF 113) | `Value`, `Semantic` |
| `color-mix()` & hue interpolation | `function` | `color: color-mix(in oklch longer hue, red 30%, blue);` | Baseline 2023 (Chr 111, Saf 16.2, FF 113) | `Value` (`in <space> [<hue-method>]`) |
| Relative Color Syntax (`from`) | `function` | `color: oklch(from var(--bg) calc(l - 0.1) c h / 50%);` | Chr 119+, Saf 16.4+, FF 128+ (Baseline 2024) | `Value` (`from <color>` + channel keywords) |
| `linear()` easing function | `function` | `transition-timing-function: linear(0, 0.25 75%, 1);` | Baseline Dec 2023 (Chr 113, Saf 17.2, FF 112) | `Value` |
| Trig & exp math (`sin`, `cos`, `tan`, `asin`, `acos`, `atan`, `atan2`, `pow`, `sqrt`, `hypot`, `log`, `exp`) | `function` | `width: calc(sin(45deg) * pow(2, 3) * 10px);` | Baseline Dec 2023 (Chr 111/120, Saf 15.4, FF 108/118) | `Semantic` |
| Stepped math (`round`, `mod`, `rem`) | `function` | `width: round(nearest, 107px, 16px);` | FF 118+, Saf 17.2+, Chr 125+ (Baseline 2024) | `Value` (optional strategy keyword) |
| Scroll-driven animations (`scroll()`, `view()`, `animation-timeline`, `scroll-timeline`, `view-timeline`, `animation-range`, `timeline-scope`) | `function`, `property` | `animation-timeline: view(block 10% 20%); animation-range: entry 0% cover 50%;` | Chr 115+, Saf 26+, FF 150+ (partial) | `Value`, `AtRule` (`@keyframes entry 0%`) |
| Same-document View Transitions (`::view-transition*`, `view-transition-name`) | `pseudo`, `property` | `::view-transition-old(root), ::view-transition-new(hero) {}` | Chr 111+, Saf 18+, FF 144+ (Baseline 2025) | `Selector` (functional pseudo-element) |
| Custom Highlight API (`::highlight()`) | `pseudo` | `::highlight(search-hit) { background: yellow; }` | Chr 105+, Saf 17.2+, FF 140+ (Baseline 2025) | `Selector` (`<custom-ident>` arg) |
| `::target-text`, `::spelling-error`, `::grammar-error` | `pseudo` | `::target-text { background: mark; }` | Chr 89/121+, Saf 18.2+, FF 131+ | `Semantic` |
| Root font & dynamic viewport units (`lh`, `rlh`, `cap`, `rcap`, `ic`, `ric`, `rex`, `rch`, `sv*`, `lv*`, `dv*`) | `unit` | `margin-block: 1.5rlh; min-height: 100dvh;` | Baseline 2023–2026 (varies per unit) | `Lexer`, `Semantic` |
| `text-wrap: balance \| pretty \| stable` | `property` | `h1 { text-wrap: balance; } p { text-wrap: pretty; }` | Chr 114/117+, Saf 17.5+, FF 121+ (`balance`) | `Semantic` |
| `transition-behavior: allow-discrete` & `overlay` | `property` | `transition: display 0.3s allow-discrete, overlay 0.3s allow-discrete;` | Baseline Aug 2024 (Chr 117, Saf 17.4, FF 129) | `Semantic` |
| `grid-template-*: subgrid` | `value` | `grid-template-columns: subgrid;` | Baseline Sep 2023 (Chr 117, Saf 16, FF 71) | `Semantic` |
| `initial-letter`, `margin-trim`, `content-visibility` | `property` | `p::first-letter { initial-letter: 3 2; } section { margin-trim: block; }` | Saf 16.4 (`margin-trim`), Chr 110 (`initial-letter`), Baseline 2024 (`content-visibility`) | `Semantic` |
| `xywh()` & `rect()` basic shapes | `function` | `clip-path: xywh(10px 20px 80% 50% round 8px);` | Baseline 2024 (Chr 123, Saf 17.2, FF 122) | `Value` (`round <border-radius>`) |

---

## 3. Features Shipped in 2024

| Feature / Syntax | Category | Minimal Syntax Example | Browser Support | Parser Impact |
| :--- | :--- | :--- | :--- | :--- |
| `CSSNestedDeclarations` (interleaved nesting order) | `grammar` | `.a { color: red; .b {} color: blue; }` | Baseline 2024 (Chr 130, Saf 18, FF 132) | `Declaration` (preserve interleaving) |
| `@property` registered custom properties | `@rule` | `@property --hue { syntax: "<angle>"; inherits: false; initial-value: 0deg; }` | Baseline Jul 2024 (Chr 85, Saf 15.4, FF 128) | `AtRule` (dashed ident + descriptor block) |
| `@view-transition` (cross-document MPA) | `@rule` | `@view-transition { navigation: auto; }` | Chr 126+, Saf 18.2+ | `AtRule` (descriptor block) |
| View Transition classes & types (`view-transition-class`, `:active-view-transition`, `:active-view-transition-type()`, `::view-transition-group(*.cls)`) | `pseudo`, `property` | `:active-view-transition-type(slide) {} ::view-transition-group(*.card) {}` | Chr 125+, Saf 18.2+, FF 144/147+ | `Selector` (`*` / `.class` inside pseudo-elem!) |
| CSS Anchor Positioning (`@position-try`, `anchor()`, `anchor-size()`, `anchor-name`, `anchor-scope`, `position-anchor`, `position-area`, `position-try*`, `position-visibility`) | `@rule`, `function`, `property` | `@position-try --flip { top: anchor(bottom); } .tip { position-area: top center; position-try-fallbacks: flip-block, --flip; }` | Chr 125–129+, Saf 26+, FF 147–148+ (Baseline 2026) | `AtRule` (`@position-try --id`), `Value` (`anchor()`/`anchor-size()`), `Semantic` |
| `light-dark(<color>, <color>)` | `function` | `color: light-dark(#111, #eee);` | Baseline May 2024 (Chr 123, Saf 17.5, FF 120) | `Semantic` |
| `interpolate-size` & `calc-size()` | `property`, `function` | `:root { interpolate-size: allow-keywords; } .box { height: calc-size(auto, size + 20px); }` | Chr 129+ | `Value` (contextual `size` keyword in math) |
| `field-sizing` | `property` | `textarea { field-sizing: content; }` | Chr 123+, Saf 26.2+, FF 152+ (Baseline 2026) | `Semantic` |
| `::details-content` | `pseudo` | `details::details-content { block-size: 0; transition: block-size 0.3s; }` | Chr 131+, Saf 18.4+, FF 143+ (Baseline 2025) | `Semantic` |
| `text-box`, `text-box-trim`, `text-box-edge` | `property` | `h1 { text-box: trim-both cap alphabetic; }` | Saf 18.2+, Chr 133+, FF 154+ (Baseline 2026) | `Semantic` |
| `background-clip: border-area` | `value` | `.ring { background-clip: border-area; border: 4px solid transparent; }` | Saf 18.2+, Chr 150+ | `Semantic` |
| `@page` margin box at-rules (`@top-left`, `@bottom-center`, etc.) | `@rule` | `@page :first { @bottom-center { content: counter(page); } }` | Chr 131+, FF, Saf | `AtRule` (16 nested margin at-rules in `@page`) |
| `:state(<ident>)` custom element state | `pseudo` | `my-toggle:state(checked) { background: green; }` | Baseline 2024 (Chr 125, Saf 17.4, FF 126) | `Selector` (`<ident>` arg) |
| `align-content` on block containers | `property` | `div { display: block; align-content: center; }` | Baseline 2024 (Chr 123, Saf 17.4, FF 125) | `None` |
| `scrollbar-width` & `scrollbar-color` | `property` | `.pane { scrollbar-width: thin; scrollbar-color: #888 transparent; }` | Chr 121+, FF 64+, Saf 26.2+ (Baseline 2026) | `Semantic` |
| `content` alt text (`/` syntax) | `value` | `.icon::before { content: url(star.svg) / "Favorite"; }` | Baseline 2024 (Chr 78, Saf 17.4, FF 128) | `Value` (`/` alt text separator) |
| `ruby-align`, `paint-order` (HTML text), `font-size-adjust` 2-val | `property` | `h1 { paint-order: stroke fill; font-size-adjust: ch-width 0.5; }` | Baseline 2024 (Chr 127–128, Saf 17, FF) | `Semantic` |
| Relative color `currentColor` & system colors | `value` | `border-color: rgb(from currentColor r g b / 0.4);` | Saf 18+, Chr 127+, FF 128+ | `Semantic` |

---

## 4. Features Shipped in 2025

| Feature / Syntax | Category | Minimal Syntax Example | Browser Support | Parser Impact |
| :--- | :--- | :--- | :--- | :--- |
| **`if()` inline conditional function** | `function` | `color: if(style(--dark: 1): #fff; media(width < 40rem): #222; else: #000);` | Chr 137+ (range syntax Chr 142+) | **`Value`** (`;` & `:` inside parens, boolean ops, `style`/`media`/`supports`/`else`) |
| **`@function` custom CSS functions** | `@rule` | `@function --neg(--v <length>: 1px) returns <length> { result: calc(var(--v) * -1); }` | Chr 139+ | **`AtRule`**, **`Value`** (typed params, default `:`, `returns`, `--fn()` calls, nested `@media`) |
| **Typed `attr()` (Values Level 5)** | `function` | `width: attr(data-w type(<length> \| <percentage>), 10px); gap: attr(data-g px, 8px);` | Chr 133+, FF 152+, Saf 18.4+ (partial) | **`Value`** (`type(<syntax>)`, `raw-string`, `number`, `<unit>`, `ns\|attr`, `, <fallback>`) |
| **`@container scroll-state(...)`** & `container-type: scroll-state` | `@rule`, `property` | `@container scroll-state(stuck: top) and scroll-state(scrollable: bottom) {}` | Chr 133+ (`scrolled` Chr 144+) | **`AtRule`** (`scroll-state()` boolean query) |
| **`@container style(...)` range syntax** | `@rule` | `@container style(--gap > 1em) {}` | Chr 142+ | **`AtRule`** (range comparisons inside `style()`) |
| **`@container anchored(fallback)`** | `@rule` | `@container anchored(fallback: flip-block) { .arrow { rotate: 180deg; } }` | Chr 143+ | **`AtRule`** (`anchored()` container query) |
| **`shape()` basic shape function** | `function` | `clip-path: shape(from 0% 0%, line to 100% 0%, curve to 100% 100% with 50% 50%, close);` | Saf 18.4+, Chr 135+, FF 148+ (Baseline 2026) | **`Value`** (path command micro-grammar) |
| **`::scroll-button()` / `::scroll-marker` / `::scroll-marker-group` / `::column`** | `pseudo`, `property` | `.car::scroll-button(*) {} .car::column::scroll-marker:target-current {}` | Chr 135+ | **`Selector`** (`*` arg in `::scroll-button(*)`, chained pseudos) |
| `:target-current`, `:target-before`, `:target-after` & `scroll-target-group` | `pseudo`, `property` | `nav { scroll-target-group: auto; } a:target-current { font-weight: 700; }` | Chr 135 (`:target-current`), Chr 140 (`scroll-target-group`), Chr 142 (`:target-before`/`after`) | `Semantic` |
| Customizable `<select>`: `appearance: base-select`, `::picker(select)`, `::picker-icon`, `::checkmark` | `pseudo`, `value` | `select, ::picker(select) { appearance: base-select; } option::checkmark { content: "✓"; }` | Chr 134+ | `Selector` (`::picker(<ident>)`), `Semantic` |
| `:open` pseudo-class | `pseudo` | `details:open, dialog:open, select:open {}` | Chr 133+, FF 136+, Saf 26.5+ (Baseline 2026) | `Semantic` |
| `:has-slotted` pseudo-class | `pseudo` | `slot:has-slotted { display: block; }` | FF 136+, Chr 135+ | `Semantic` |
| `sibling-index()` & `sibling-count()` | `function` | `transition-delay: calc(sibling-index() * 50ms); width: calc(100% / sibling-count());` | Chr 138+, Saf 26.2+, FF 154+ (Baseline 2026) | `Semantic` |
| `progress()` math function | `function` | `opacity: progress(100vw, 400px, 1200px);` | Chr 138+, FF 155+ | `Value` (3-arg typed math) |
| `abs()` & `sign()` math functions | `function` | `order: sign(var(--delta)); width: abs(-20px);` | Baseline 2025 (Chr 138, Saf 15.4, FF 118) | `Semantic` |
| Typed arithmetic in `calc()` | `value` | `rotate: calc(10em / 1px * 1deg); --ratio: calc(100vw / 16px);` | Chr 140+ | `Value`, `Semantic` (allow `<dim> / <dim>`) |
| `corner-shape` & `superellipse()` | `property`, `function` | `border-radius: 24px; corner-shape: squircle; corner-shape: superellipse(1.5);` | Chr 139+ | `Value`, `Semantic` |
| `contrast-color()` | `function` | `color: contrast-color(var(--brand));` | Saf 26+, FF 146+, Chr 147+ (Baseline 2026) | `Semantic` |
| Nested View Transitions (`view-transition-group`, `::view-transition-group-children()`) | `property`, `pseudo` | `.wrap { view-transition-group: contain; } ::view-transition-group-children(cards) {}` | Chr 140+ | `Selector` (functional pseudo-element) |
| Interest Invokers (`:interest-source`, `:interest-target`, `interest-delay*`) | `pseudo`, `property` | `button:interest-source { interest-delay: 200ms 300ms; }` | Chr 142+ | `Semantic` |
| `reading-flow` & `reading-order` | `property` | `.grid { reading-flow: grid-rows; } .item { reading-order: -1; }` | Chr 137+ | `Semantic` |
| `interactivity: auto \| inert` | `property` | `.bg { interactivity: inert; }` | Chr 135+ | `Semantic` |
| `stretch` sizing keyword | `value` | `width: stretch;` | Chr 138+, FF 146+ (alias) | `Semantic` |
| `dynamic-range-limit` & `dynamic-range-limit-mix()` | `property`, `function` | `img { dynamic-range-limit: dynamic-range-limit-mix(standard 80%, high 20%); }` | Chr 134+, Saf 26+ | `Value`, `Semantic` |
| `display-p3-linear` color space | `value` | `color: color(display-p3-linear 0.5 0.2 0.1);` | FF 146+ | `Semantic` |
| `text-autospace` | `property` | `p { text-autospace: normal; }` | Saf 18.4+, Chr 140+, FF 145+ (Baseline 2025) | `Semantic` |
| `text-decoration-inset` | `property` | `a { text-decoration-inset: 2px; }` | FF 146+, Chr 154+ | `Semantic` |
| `writing-mode: sideways-rl \| sideways-lr` | `value` | `.label { writing-mode: sideways-lr; }` | Baseline 2025 (Chr 132, Saf 18.4, FF 43) | `Semantic` |
| `caret-animation`, `overflow-inline`/`block`, `font-variant-emoji`, `font-language-override` | `property` | `input { caret-animation: manual; } .box { overflow-block: clip; }` | Chr 131–143+, FF 69–141+ | `Semantic` |
| Direct declarations inside `@scope` | `grammar` | `@scope (.card) { padding: 1rem; }` | Saf 26+, Chr 130+, FF 146+ | `AtRule`, `Declaration` (`<block-contents>`) |
| `::before::marker` / `::after::marker` | `selector` | `li::before::marker { content: "• "; }` | FF 143+ | `Selector` (chained pseudo-elements) |
| Side-relative `background-position-x`/`y` | `value` | `background-position-x: right 20px;` | Baseline 2025 (Chr 143, Saf, FF) | `Value` |
| Single-stop gradients & `counter()` in `content` alt text | `value` | `background: linear-gradient(red); content: "★" / counter(step);` | FF 136+ (gradients), Chr 140+ (alt counters) | `Value` |
| `text-decoration-line: spelling-error \| grammar-error` | `value` | `span { text-decoration-line: spelling-error; }` | FF 137+ | `Semantic` |

---

## 5. Features Shipped in 2026

| Feature / Syntax | Category | Minimal Syntax Example | Browser Support | Parser Impact |
| :--- | :--- | :--- | :--- | :--- |
| **`@supports at-rule()` & `named-feature()`** | `@rule` | `@supports at-rule(@starting-style) and named-feature(anchor-position-follows-transforms) {}` | Chr 148+, FF 155+ (`at-rule()`) | **`AtRule`**, **`Lexer`** (`@`-keyword inside parens!) |
| **Name-only `@container`** (optional query) | `@rule` | `@container sidebar { .item { padding: 0; } }` | Chr 148+, FF 149+ | **`AtRule`** (optional `<container-query>`) |
| **`@container scroll-state(scrolled: ...)`** | `@rule` | `@container scroll-state(scrolled: bottom) { .fab { translate: 0 200%; } }` | Chr 144+ | `AtRule` |
| **`display: grid-lanes`** & `flow-tolerance` (CSS Masonry) | `value`, `property` | `.masonry { display: grid-lanes; grid-template-columns: repeat(auto-fill, minmax(220px, 1fr)); flow-tolerance: 1em; }` | Saf 26.4+ (Chr behind flag) | `Semantic` |
| **`random()` function** | `function` | `width: random(--w, 50px, 200px, by 10px); rotate: random(element-shared, 0deg, 1turn);` | Saf 26.2/26.5+, Chr 2026 | **`Value`** (optional caching ident/keyword + `by <step>`) |
| **`alpha()` relative color function** | `function` | `background: alpha(from var(--accent) / 25%);` | Chr 152+, FF 155+ | **`Value`** (`from <color> / <alpha>`) |
| **CSS Gap Decorations** (`row-rule`, `column-rule` on Grid/Flex, `repeat()`, `rule-inset*`, `rule-visibility-items`) | `property`, `function` | `.grid { column-rule: 2px solid red, 1px dashed blue; row-rule-color: repeat(auto, #ccc, #eee); rule-inset-junction: 8px; }` | Chr 149+ | **`Value`** (comma-separated rules + `repeat()` outside Grid tracks), `Semantic` |
| **Scroll-Triggered Animations** (`timeline-trigger*`, `animation-trigger`, `trigger-scope`) | `property` | `.box { timeline-trigger-name: --t; timeline-trigger-source: view(); animation-trigger: --t play-forwards; }` | Chr 146+ | `Semantic` (dashed-ident trigger names) |
| **`border-shape`** | `property` | `.tag { border: 4px solid blue; border-shape: polygon(0 0, 90% 0, 100% 50%, 90% 100%, 0 100%); }` | Chr 147+ | `Value` (1–2 `<basic-shape>` + optional geometry box) |
| **Named timeline range `scroll`** | `value`, `grammar` | `animation-range: scroll 10% scroll 90%; @keyframes x { scroll 50% {} }` | Chr 147+ | **`AtRule`** (add `scroll` to `@keyframes` range selector keywords) |
| **`text-fit`** | `property` | `h1 { text-fit: grow per-line-all; }` | Chr 150+ | `Semantic` |
| **`revert-rule`** CSS-wide keyword | `value` | `.btn { background: revert-rule; }` | Chr 148+, FF 150+ | **`Declaration`**, `Semantic` (new CSS-wide keyword alongside `revert`/`revert-layer`) |
| **Media state pseudo-classes** (`:playing`, `:paused`, `:seeking`, `:buffering`, `:stalled`, `:muted`, `:volume-locked`) | `pseudo` | `video:buffering { opacity: 0.5; } audio:muted {}` | Baseline 2026 (Saf 15.4, FF 150, Chr 152) | `Semantic` |
| **`::search-text` & `:current`** | `pseudo` | `::search-text { background: gold; } ::search-text:current { background: orange; }` | Chr 144+ | `Selector` (chained `:current`), `Semantic` |
| **`:heading` & `:heading()`** | `pseudo` | `:heading { line-height: 1.2; } :heading(1, 2) { font-weight: 800; }` | Saf/WebKit (Selectors L5 rollout) | **`Selector`** (integer/list args in functional pseudo-class) |
| **`:navigation-source`** | `pseudo` | `a:navigation-source img { view-transition-name: hero; }` | Chr 2026 | `Semantic` |
| **`link-parameters` & `param()`** | `property`, `function` | `.icon { link-parameters: param(--stroke, red); }` | FF 153+, Chr experimental | `Value` (dashed-ident arg), `Semantic` |
| **`color-mix()` multi-color (3+)** | `function` | `color: color-mix(in oklch, red 20%, blue 30%, green);` | FF 150+ | `Value` (variadic color stop list) |
| **`light-dark()` for `<image>` values** | `function` | `background-image: light-dark(url(day.png), url(night.png));` | FF 150+, Chr 2026 | `Semantic` |
| **Multicol Level 2 (`column-wrap`, `column-height`)** | `property` | `.cols { column-height: 300px; column-wrap: wrap; }` | Chr 145+ | `Semantic` |
| **`flex-wrap: balance`** | `value` | `.tags { display: flex; flex-wrap: balance; }` | Chr 2026 | `Semantic` |
| **`frame-sizing`** (responsive `<iframe>`) | `property` | `iframe { frame-sizing: content-height; }` | Chr 154+ | `Semantic` |
| **Single-axis `overflow` + `scroll-axis-lock`** | `value`, `property` | `.strip { overflow: auto clip; scroll-axis-lock: x; }` | Chr 153+ | `Semantic` |
| **`scroll-marker-group` modes (`links` / `tabs`)** | `value` | `.car { scroll-marker-group: after tabs; }` | Chr 154+ | `Semantic` |
| **`caret-shape`, `window-drag`, `font-width`, `text-justify`, `text-decoration-skip-ink: all`, `path-length`** | `property`, `value` | `input { caret-shape: block; } header { window-drag: drag; } p { font-width: 85%; }` | Chr 144–152+, FF 155+ (`font-width`) | `Semantic` |
| **`letter-spacing` / `word-spacing` `<percentage>`** | `value` | `h2 { letter-spacing: 5%; }` | Chr 145+ | `Semantic` |
| **`circle()` / `ellipse()` `closest-corner` / `farthest-corner`** | `value` | `clip-path: circle(farthest-corner at 20% 20%);` | FF 153+ | `Semantic` |
| **`shape-outside` with `shape()`/`path()`/`rect()`/`xywh()`** | `value` | `img { shape-outside: shape(from 0 0, line to 100% 100%, close); }` | Chr 149+, FF 149+ (`rect`/`xywh`) | `Semantic` |
| **`vertical-align` as shorthand** | `property` | `span { vertical-align: first middle; }` | FF 149+ | `Semantic` |

---

## 6. Watched Drafts & Flagged Features (Keep Parser Forward-Compatible)

Not yet shipped by default in any major engine as of Dec 2026, but actively prototyped/flagged — ensure generic/extensible parsing does not reject them:

| Feature / Syntax | Category | Minimal Syntax Example | Status (Dec 2026) | Parser Impact |
| :--- | :--- | :--- | :--- | :--- |
| `@custom-media` | `@rule` | `@custom-media --sm (width <= 40rem); @media (--sm) {}` | FF behind flag (`layout.css.custom-media.enabled`); PostCSS ubiquitous | `AtRule`, `Value` (`(--dashed)` boolean media query) |
| `ident()` | `function` | `view-transition-name: ident("--card-" sibling-index());` | Experimental WebKit/Chromium flags (Values L5) | `Value` (space-separated `<string>`/`<ident>`/`<integer>` parts) |
| `@mixin` / `@apply` | `@rule` | `@mixin --btn(--bg <color>) { background: var(--bg); } .b { @apply --btn(blue); }` | W3C Draft (CSS Mixins L1; no default ship yet) | `AtRule` (shares `<function-parameter>` syntax with `@function`) |
| `@when` / `@else` | `@rule` | `@when media(width >= 40rem) and supports(display: grid) {} @else {}` | Spec draft / early prototypes | `AtRule` (reuses `media()`/`supports()` boolean expr) |
