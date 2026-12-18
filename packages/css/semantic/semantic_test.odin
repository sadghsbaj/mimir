package css_semantic

import "base:runtime"
import "core:log"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_parser "mimir_css:parser"
import css_syntax "mimir_css:syntax"
import css_values "mimir_css:values"

// =============================================================================
// Test Helpers
// =============================================================================

@(private = "file")
_Test_Run :: struct {
	a:         arena.Arena,
	sf:        source.Source_File,
	bag:       diag.Diag_Bag,
	parse_res: css_parser.Parse_Result,
	sem_res:   Semantic_Result,
}

@(private = "file")
_run_css :: proc(
	t: ^testing.T,
	r: ^_Test_Run,
	src: string,
	parse_opts: css_parser.Css_Parse_Options = {},
	sem_opts: Css_Semantic_Options = {},
	base_offset: u32 = 0,
) {
	r^ = {}
	a_err := arena.init(&r.a, arena.Arena_Options{mode = .Growing_VM})
	testing.expect_value(t, a_err, runtime.Allocator_Error.None)

	desc := source.Source_Descriptor{base_offset = base_offset}
	sf_err: source.Source_Error
	r.sf, sf_err = source.from_string(sp.SOURCE_ID_FIRST, "test.css", src, desc)
	testing.expect(t, sf_err == nil, "source.from_string must succeed")

	_ = diag.bag_init(&r.bag, {}, arena.allocator(&r.a))

	// Enforce zero implicit context.allocator usage across both parser and semantic analysis.
	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	r.parse_res = css_parser.parse(&r.a, &r.sf, &r.bag, parse_opts)
	r.sem_res = analyze(&r.a, r.parse_res.sheet, &r.sf, &r.bag, sem_opts)
	context.allocator = prev_alloc

	testing.expect(t, !r.parse_res.oom_hit, "parser hit unexpected OOM")
	testing.expect(t, !r.sem_res.oom_hit, "semantic analyzer hit unexpected OOM")
	testing.expect(t, r.sem_res.sem != nil, "semantic model must not be nil")
}

@(private = "file")
_destroy_run :: proc(r: ^_Test_Run) {
	arena.destroy(&r.a)
}

@(private = "file")
_selector_spec :: proc(
	t: ^testing.T,
	sel_src: string,
	dialects: css_syntax.Css_Dialect_Flags = {},
) -> Specificity {
	src := strings.concatenate({sel_src, " { color: red; }"}, context.allocator)
	defer delete(src, context.allocator)

	parse_opts := css_parser.Css_Parse_Options{
		source_opts = {dialects = dialects},
	}
	r: _Test_Run
	_run_css(t, &r, src, parse_opts)
	defer _destroy_run(&r)

	testing.expectf(t, rule_count(r.sem_res.sem) == 1, "selector '%s' expected 1 rule, got %d", sel_src, rule_count(r.sem_res.sem))
	sels := rule_selectors(r.sem_res.sem, css_syntax.Rule_Id(0))
	testing.expectf(t, len(sels) == 1, "selector '%s' expected 1 resolved selector, got %d", sel_src, len(sels))
	if len(sels) == 0 {
		return SPECIFICITY_ZERO
	}
	return sels[0].specificity
}

// =============================================================================
// 1. Selectors L4/L5 Specificity Matrix
// =============================================================================

@(test)
test_specificity_ops :: proc(t: ^testing.T) {
	a := Specificity{1, 2, 3, 0}
	b := Specificity{1, 2, 4, 0}
	c := Specificity{2, 0, 0, 0}

	testing.expect_value(t, specificity_pack(SPECIFICITY_ZERO), u64(0))
	testing.expect_value(t, specificity_cmp(a, a), 0)
	testing.expect_value(t, specificity_cmp(a, b), -1)
	testing.expect_value(t, specificity_cmp(b, a), 1)
	testing.expect_value(t, specificity_cmp(b, c), -1)
	testing.expect_value(t, specificity_max(a, b), b)
	testing.expect_value(t, specificity_max(c, b), c)
	testing.expect_value(t, specificity_add(a, b), Specificity{2, 4, 7, 0})

	// Saturating overflow guard
	hi := Specificity{max(u16), max(u16) - 1, 10, 0}
	sat := specificity_add(hi, Specificity{5, 10, 5, 0})
	testing.expect_value(t, sat, Specificity{max(u16), max(u16), 15, 0})
}

@(test)
test_specificity_selectors_l4_matrix :: proc(t: ^testing.T) {
	Case :: struct {
		sel:      string,
		want:     Specificity,
		dialects: css_syntax.Css_Dialect_Flags,
	}

	cases := [?]Case{
		{"*", {0, 0, 0, 0}, {}},
		{"div", {0, 0, 1, 0}, {}},
		{"div > *", {0, 0, 1, 0}, {}},
		{"svg|a", {0, 0, 1, 0}, {}},
		{"*|*", {0, 0, 0, 0}, {}},
		{".cls", {0, 1, 0, 0}, {}},
		{"[type=text]", {0, 1, 0, 0}, {}},
		{":hover", {0, 1, 0, 0}, {}},
		{"#id", {1, 0, 0, 0}, {}},
		{"::before", {0, 0, 1, 0}, {}},
		{":before", {0, 0, 1, 0}, {}},
		{":after", {0, 0, 1, 0}, {}},
		{":first-line", {0, 0, 1, 0}, {}},
		{":first-letter", {0, 0, 1, 0}, {}},
		{"div#main.card:hover::before", {1, 2, 2, 0}, {}},

		// :where() always 0
		{":where(#a, .b, div)", {0, 0, 0, 0}, {}},
		{"div:where(#a.b.c)", {0, 0, 1, 0}, {}},

		// :is(), :not(), :has(), :matches() -> max of args
		{":is(#a, .b, div)", {1, 0, 0, 0}, {}},
		{":not(div, .cls)", {0, 1, 0, 0}, {}},
		{":has(> .item, #hero)", {1, 0, 0, 0}, {}},
		{":matches(.a.b, span)", {0, 2, 0, 0}, {}},
		{"ul > li:is(.a, #b.c):not(.disabled)", {1, 2, 2, 0}, {}},

		// :nth-child(An+B of S) / :nth-last-child(An+B of S) -> (0, 1, 0) + max(S)
		{":nth-child(2n+1)", {0, 1, 0, 0}, {}},
		{":nth-child(2n+1 of #a, .b)", {1, 1, 0, 0}, {}},
		{":nth-last-child(odd of .x.y, span)", {0, 3, 0, 0}, {}},
		{"li:nth-child(3n of :where(#a), .b)", {0, 2, 1, 0}, {}},

		// Shadow DOM :host(), :host-context(), ::slotted()
		{":host", {0, 1, 0, 0}, {}},
		{":host(.x)", {0, 2, 0, 0}, {}},
		{":host-context(#app)", {1, 1, 0, 0}, {}},
		{"::slotted(span)", {0, 0, 2, 0}, {}},
		{"::slotted(.item)", {0, 1, 1, 0}, {}},
		{"::slotted(#hero)", {1, 0, 1, 0}, {}},

		// CSS Modules :local(S) / :global(S) & Vue :deep(S) unwrap inner specificity
		{":local(.btn)", {0, 1, 0, 0}, {.Css_Modules}},
		{":global(#app .link)", {1, 1, 0, 0}, {.Css_Modules}},
		{".wrap :deep(.inner)", {0, 2, 0, 0}, {.Vue_Scoped}},
		{":deep(#modal > span)", {1, 0, 1, 0}, {.Vue_Scoped}},
	}

	for tc in cases {
		got := _selector_spec(t, tc.sel, tc.dialects)
		testing.expectf(
			t,
			got == tc.want,
			"specificity('%s') = (%d,%d,%d), want (%d,%d,%d)",
			tc.sel,
			got.id, got.class, got.type,
			tc.want.id, tc.want.class, tc.want.type,
		)
	}
}

@(test)
test_specificity_nesting_amp :: proc(t: ^testing.T) {
	css := `
.card, #hero {
	color: black;
	& > .title { font-weight: bold; }
	&& { border: 1px solid red; }
	.sub {
		&:hover { opacity: 0.8; }
	}
	:where(&) .low { margin: 0; }
	:is(&, .fallback) .high { padding: 4px; }
}
`
	r: _Test_Run
	_run_css(t, &r, css)
	defer _destroy_run(&r)
	sem := r.sem_res.sem

	testing.expect_value(t, rule_count(sem), u32(7))

	// Rule 0: `.card, #hero` -> max = (1, 0, 0)
	testing.expect_value(t, sem.rules.max_specificity[0], Specificity{1, 0, 0, 0})

	// Rule 1: `& > .title` -> parent_max(1,0,0) + .title(0,1,0) = (1, 1, 0)
	sels1 := rule_selectors(sem, css_syntax.Rule_Id(1))
	testing.expect_value(t, len(sels1), 2)
	testing.expect_value(t, sels1[0].specificity, Specificity{1, 1, 0, 0})
	testing.expect_value(t, sels1[0].canonical, ".card > .title")
	testing.expect_value(t, sels1[1].canonical, "#hero > .title")

	// Rule 2: `&&` -> 2 * parent_max(1,0,0) = (2, 0, 0)
	sels2 := rule_selectors(sem, css_syntax.Rule_Id(2))
	testing.expect_value(t, len(sels2), 2)
	testing.expect_value(t, sels2[0].specificity, Specificity{2, 0, 0, 0})
	testing.expect_value(t, sels2[0].canonical, ".card.card")
	testing.expect_value(t, sels2[1].canonical, "#hero#hero")

	// Rule 3: `.sub` (implicit nesting) -> parent_max(1,0,0) + (0,1,0) = (1, 1, 0)
	sels3 := rule_selectors(sem, css_syntax.Rule_Id(3))
	testing.expect_value(t, len(sels3), 2)
	testing.expect_value(t, sels3[0].specificity, Specificity{1, 1, 0, 0})
	testing.expect_value(t, sels3[0].canonical, ".card .sub")

	// Rule 4: `&:hover` inside `.sub` (2 levels of &) -> (1, 1, 0) + (0, 1, 0) = (1, 2, 0)
	sels4 := rule_selectors(sem, css_syntax.Rule_Id(4))
	testing.expect_value(t, len(sels4), 2)
	testing.expect_value(t, sels4[0].specificity, Specificity{1, 2, 0, 0})
	testing.expect_value(t, sels4[0].canonical, ".card .sub:hover")
	testing.expect_value(t, sels4[1].canonical, "#hero .sub:hover")

	// Rule 5: `:where(&) .low` -> & inside :where() expands to comma-joined parent list as 1 selector, spec = (0, 1, 0)
	sels5 := rule_selectors(sem, css_syntax.Rule_Id(5))
	testing.expect_value(t, len(sels5), 1)
	testing.expect_value(t, sels5[0].specificity, Specificity{0, 1, 0, 0})
	testing.expect_value(t, sels5[0].canonical, ":where(.card, #hero) .low")

	// Rule 6: `:is(&, .fallback) .high` -> max((1,0,0), (0,1,0)) + (0,1,0) = (1, 1, 0)
	sels6 := rule_selectors(sem, css_syntax.Rule_Id(6))
	testing.expect_value(t, len(sels6), 1)
	testing.expect_value(t, sels6[0].specificity, Specificity{1, 1, 0, 0})
	testing.expect_value(t, sels6[0].canonical, ":is(.card, #hero, .fallback) .high")
}

// =============================================================================
// 2. CSS Nesting Resolution, Transparent At-Rules, Nested_Declarations & DoS Cap
// =============================================================================

@(test)
test_nesting_resolution_and_transparent_at_rules :: proc(t: ^testing.T) {
	css := `
.btn {
	color: blue;
	&:hover { color: navy; }
	> .icon { width: 16px; }
	+ .label { margin-left: 4px; }
	.badge { font-size: 12px; }
	&__text { display: inline; }
	@media (min-width: 600px) {
		@supports (display: grid) {
			@container main (min-width: 300px) {
				@layer components {
					&.large { padding: 12px; }
				}
			}
		}
	}
	background: white;
}
`
	r: _Test_Run
	_run_css(t, &r, css)
	defer _destroy_run(&r)
	sem := r.sem_res.sem

	// Rule 0 (`.btn`) must hold BOTH `color: blue` AND interleaved `background: white` (Nested_Declarations) contiguously.
	btn_decls := rule_declarations(sem, css_syntax.Rule_Id(0))
	testing.expect_value(t, len(btn_decls), 2)
	if len(btn_decls) == 2 {
		testing.expect_value(t, btn_decls[0].name, "color")
		testing.expect_value(t, btn_decls[1].name, "background")
	}

	// Verify nested selector canonical strings.
	testing.expect_value(t, rule_selectors(sem, css_syntax.Rule_Id(1))[0].canonical, ".btn:hover")
	testing.expect_value(t, rule_selectors(sem, css_syntax.Rule_Id(2))[0].canonical, ".btn > .icon")
	testing.expect_value(t, rule_selectors(sem, css_syntax.Rule_Id(3))[0].canonical, ".btn + .label")
	testing.expect_value(t, rule_selectors(sem, css_syntax.Rule_Id(4))[0].canonical, ".btn .badge")
	testing.expect_value(t, rule_selectors(sem, css_syntax.Rule_Id(5))[0].canonical, ".btn__text")

	// Find `&.large` nested through @media -> @supports -> @container -> @layer.
	found_large := false
	for i in 0 ..< len(sem.rules) {
		rid := css_syntax.Rule_Id(i)
		if sem.rules.kind[i] != .Style {
			continue
		}
		for s in rule_selectors(sem, rid) {
			if s.canonical == ".btn.large" {
				found_large = true
				testing.expect_value(t, s.specificity, Specificity{0, 2, 0, 0})
				testing.expect_value(t, sem.rules.conditional_depth[i], u16(3)) // @media + @supports + @container
				testing.expect(t, !css_syntax.layer_id_is_none(sem.rules.layer_id[i]), "expected layer_id inside @layer components")
			}
		}
	}
	testing.expect(t, found_large, "expected .btn.large resolved through transparent conditional/layer wrappers")
}

@(test)
test_resolved_selectors_equal_trivia_normalized :: proc(t: ^testing.T) {
	css := `
DIV   /* comment */  >   .Title  +  SPAN:HOVER { color: red; }
div>.Title+span:hover { color: blue; }
.card {
	> .title { font-size: 1rem; }
}
.card > .title { font-size: 2rem; }
`
	r: _Test_Run
	_run_css(t, &r, css)
	defer _destroy_run(&r)
	sem := r.sem_res.sem

	s0 := rule_selectors(sem, css_syntax.Rule_Id(0))[0]
	s1 := rule_selectors(sem, css_syntax.Rule_Id(1))[0]
	testing.expect(t, resolved_selectors_equal(s0, s1), "trivia and HTML tag/pseudo case must normalize identically")
	testing.expect_value(t, s0.canonical, "div > .Title + span:hover")

	s_nested := rule_selectors(sem, css_syntax.Rule_Id(3))[0]
	s_flat := rule_selectors(sem, css_syntax.Rule_Id(4))[0]
	testing.expect(t, resolved_selectors_equal(s_nested, s_flat), "nested .card { > .title } must equal flat .card > .title")
	testing.expect_value(t, s_nested.canonical, ".card > .title")
}

@(test)
test_nesting_combinatorial_explosion_cap :: proc(t: ^testing.T) {
	// 10-deep binary comma nesting would yield 2^10 = 1024 selectors without a cap.
	css := `
.a, .b {
  .a, .b {
    .a, .b {
      .a, .b {
        .a, .b {
          .a, .b {
            .a, .b {
              .a, .b {
                .a, .b {
                  .a, .b { color: red; }
                }
              }
            }
          }
        }
      }
    }
  }
}
`
	// Default cap (64)
	r_def: _Test_Run
	_run_css(t, &r_def, css)
	defer _destroy_run(&r_def)
	last_id := css_syntax.Rule_Id(rule_count(r_def.sem_res.sem) - 1)
	testing.expect_value(t, len(rule_selectors(r_def.sem_res.sem, last_id)), int(DEFAULT_MAX_EXPANDED_SELECTORS_PER_RULE))

	// Custom cap (8)
	r_cap: _Test_Run
	_run_css(t, &r_cap, css, sem_opts = {max_expanded_selectors_per_rule = 8})
	defer _destroy_run(&r_cap)
	last_id_cap := css_syntax.Rule_Id(rule_count(r_cap.sem_res.sem) - 1)
	testing.expect_value(t, len(rule_selectors(r_cap.sem_res.sem, last_id_cap)), 8)
}

// =============================================================================
// 3. Custom Properties, `@property`, `var()`, Synthetic Props & Diagnostics
// =============================================================================

@(test)
test_custom_properties_scoping_and_var_resolution :: proc(t: ^testing.T) {
	css := `
:root {
	--accent: blue;
	--spacing: 8px;
	--escaped\2d token: green;
}
html {
	--html-var: 1px;
}
:host {
	--host-var: 2px;
}
.card {
	--accent: purple;
	--local-pad: 12px;
	color: var(--accent);
	padding: calc(var(--local-pad) + var(--spacing));
	background: color-mix(in oklch, var(--accent), var(--missing-nested, var(--html-var)));
	border-color: var(--escaped-token);
	margin: var(--host-var);
	.inner {
		--accent: orange;
		color: var(--accent);
		gap: var(--local-pad);
		outline-color: var(--late-root);
	}
}
:root {
	--late-root: teal;
}
`
	r: _Test_Run
	_run_css(t, &r, css)
	defer _destroy_run(&r)
	sem := r.sem_res.sem

	// Rule 0: :root, Rule 1: html, Rule 2: :host, Rule 3: .card, Rule 4: .inner, Rule 5: :root
	root_id, root_ok := resolve_custom_property(sem, css_syntax.Rule_Id(0), "--accent")
	card_id, card_ok := resolve_custom_property(sem, css_syntax.Rule_Id(3), "--accent")
	inner_id, inner_ok := resolve_custom_property(sem, css_syntax.Rule_Id(4), "--accent")
	testing.expect(t, root_ok && card_ok && inner_ok, "expected --accent resolved in :root, .card, and .inner")
	testing.expect(t, root_id != card_id && card_id != inner_id, "local rules must shadow parent/global --accent")
	testing.expect_value(t, sem.custom_props.rule_id[root_id], css_syntax.Rule_Id(0))
	testing.expect_value(t, sem.custom_props.rule_id[card_id], css_syntax.Rule_Id(3))
	testing.expect_value(t, sem.custom_props.rule_id[inner_id], css_syntax.Rule_Id(4))
	testing.expect(t, sem.custom_props.is_global[root_id], ":root custom prop must be global")
	testing.expect(t, !sem.custom_props.is_global[card_id], ".card custom prop must not be global")

	// Verify `prev_same_atom` chain links inner -> card -> root.
	testing.expect_value(t, sem.custom_props.prev_same_atom[inner_id], u32(card_id))
	testing.expect_value(t, sem.custom_props.prev_same_atom[card_id], u32(root_id))
	testing.expect_value(t, sem.custom_props.prev_same_atom[root_id], u32(css_syntax.CUSTOM_PROP_ID_NONE))

	// Ancestor inheritance: `.inner` resolves `--local-pad` declared in `.card`.
	pad_id, pad_ok := resolve_custom_property(sem, css_syntax.Rule_Id(4), "--local-pad")
	testing.expect(t, pad_ok, ".inner must inherit --local-pad from .card")
	testing.expect_value(t, sem.custom_props.rule_id[pad_id], css_syntax.Rule_Id(3))

	// Only `--missing-nested` should be unresolved!
	unresolved := make([dynamic]css_syntax.Var_Ref_Id, 0, 8, context.allocator)
	defer delete(unresolved)
	unres_slice := unresolved_var_refs(sem, &unresolved)
	testing.expect_value(t, len(unres_slice), 1)
	if len(unres_slice) == 1 {
		ref_id := unres_slice[0]
		testing.expect_value(t, atom_str(sem, sem.var_refs.atom[ref_id]), "--missing-nested")
		testing.expect(t, sem.var_refs.has_fallback[ref_id], "--missing-nested must record has_fallback=true")
	}

	// Verify total var() refs captured (including nested inside calc, color-mix, fallback).
	testing.expect_value(t, var_ref_count(sem), u32(11))
}

@(test)
test_var_refs_inside_if_and_attr_functions :: proc(t: ^testing.T) {
	css := `
:root {
	--theme-bg: white;
	--fallback-bg: gray;
}
.box {
	background: if(style(--mode: dark): var(--theme-bg); else: var(--unknown-in-if));
	content: attr(data-label type(<string>), var(--fallback-bg));
}
`
	r: _Test_Run
	_run_css(t, &r, css)
	defer _destroy_run(&r)
	sem := r.sem_res.sem

	testing.expect_value(t, var_ref_count(sem), u32(3))
	unresolved := make([dynamic]css_syntax.Var_Ref_Id, 0, 4, context.allocator)
	defer delete(unresolved)
	unres := unresolved_var_refs(sem, &unresolved)
	testing.expect_value(t, len(unres), 1)
	if len(unres) == 1 {
		testing.expect_value(t, atom_str(sem, sem.var_refs.atom[unres[0]]), "--unknown-in-if")
	}
}

@(test)
test_at_property_validation_and_diagnostics :: proc(t: ^testing.T) {
	css := `
@property --valid-color {
	syntax: "<color>";
	inherits: true;
	initial-value: #ff0000;
}
@property --valid-universal {
	syntax: "*";
	inherits: false;
}
@property --valid-union {
	syntax: "<length>+ | auto";
	inherits: false;
	initial-value: 10px;
}
@property --missing-syntax {
	inherits: true;
	initial-value: 0px;
}
@property --bad-syntax {
	syntax: "<not-a-type>";
	inherits: true;
	initial-value: 0px;
}
@property --bad-inherits {
	syntax: "<length>";
	inherits: maybe;
	initial-value: 0px;
}
@property --missing-initial {
	syntax: "<length>";
	inherits: true;
}
@property --var-in-initial {
	syntax: "<color>";
	inherits: true;
	initial-value: var(--valid-color);
}
.use {
	color: var(--valid-color);
	width: var(--valid-universal);
	margin: var(--missing-syntax);
}
`
	r: _Test_Run
	_run_css(t, &r, css, sem_opts = {check_diagnostics = true})
	defer _destroy_run(&r)
	sem := r.sem_res.sem

	testing.expect_value(t, len(sem.at_properties), 8)

	// Valid @property registrations
	_, ok_c := lookup_at_property(sem, "--valid-color")
	_, ok_u := lookup_at_property(sem, "--valid-universal")
	_, ok_un := lookup_at_property(sem, "--valid-union")
	testing.expect(t, ok_c, "--valid-color must be registered as valid")
	testing.expect(t, ok_u, "--valid-universal (syntax: *) must be valid without initial-value")
	testing.expect(t, ok_un, "--valid-union must be valid")

	// Invalid @property registrations must NOT be in last_valid_at_property
	_, ok_ms := lookup_at_property(sem, "--missing-syntax")
	_, ok_bs := lookup_at_property(sem, "--bad-syntax")
	_, ok_bi := lookup_at_property(sem, "--bad-inherits")
	_, ok_mi := lookup_at_property(sem, "--missing-initial")
	_, ok_vi := lookup_at_property(sem, "--var-in-initial")
	testing.expect(t, !ok_ms && !ok_bs && !ok_bi && !ok_mi && !ok_vi, "invalid @property rules must not register")

	// Count diagnostics: 5 DIAG_C_INVALID_AT_PROPERTY (C8800) + 2 DIAG_C_UNDEFINED_CUSTOM_PROP (C8801)
	// for --missing-syntax AND --valid-universal (universal `*` without `initial-value` is guaranteed-invalid).
	at_prop_errs := 0
	undef_prop_errs := 0
	for d in r.bag.items {
		if d.code == css_syntax.DIAG_C_INVALID_AT_PROPERTY {
			at_prop_errs += 1
		} else if d.code == css_syntax.DIAG_C_UNDEFINED_CUSTOM_PROP {
			undef_prop_errs += 1
		}
	}
	testing.expect_value(t, at_prop_errs, 5)
	testing.expect_value(t, undef_prop_errs, 2)
}

@(test)
test_at_property_custom_validator_hook :: proc(t: ^testing.T) {
	css := `
@property --custom-hooked {
	syntax: "<length>";
	inherits: true;
	initial-value: red;
}
`
	hook_called := false
	validator :: proc(
		syntax_raw: string,
		initial_values: []css_ast.Component_Value,
		sf: ^source.Source_File,
		user_data: rawptr,
	) -> (
		bool,
		bool,
	) {
		flag := (^bool)(user_data)
		flag^ = true
		_ = sf
		// Simulate values package rejecting `red` for `<length>`
		return syntax_raw == "<length>", len(initial_values) == 0
	}

	r: _Test_Run
	_run_css(
		t,
		&r,
		css,
		sem_opts = {
			check_diagnostics         = true,
			property_syntax_validator = validator,
			property_syntax_user_data = &hook_called,
		},
	)
	defer _destroy_run(&r)

	testing.expect(t, hook_called, "Property_Syntax_Validator hook must be invoked")
	_, ok := lookup_at_property(r.sem_res.sem, "--custom-hooked")
	testing.expect(t, !ok, "custom validator rejecting initial-value must mark @property invalid")
	testing.expect_value(t, len(r.bag.items), 1)
	if len(r.bag.items) == 1 {
		testing.expect_value(t, r.bag.items[0].code, css_syntax.DIAG_C_INVALID_AT_PROPERTY)
	}

	// Also verify custom validator can override default mimir_css:values rejection (accepting custom syntax/value).
	override_accept :: proc(
		syntax_raw: string,
		initial_values: []css_ast.Component_Value,
		sf: ^source.Source_File,
		user_data: rawptr,
	) -> (
		bool,
		bool,
	) {
		_ = syntax_raw
		_ = initial_values
		_ = sf
		_ = user_data
		return true, true
	}

	r_ok: _Test_Run
	_run_css(
		t,
		&r_ok,
		css,
		sem_opts = {
			check_diagnostics         = true,
			property_syntax_validator = override_accept,
		},
	)
	defer _destroy_run(&r_ok)

	at_id, ok_acc := lookup_at_property(r_ok.sem_res.sem, "--custom-hooked")
	testing.expect(t, ok_acc, "custom validator override accepting @property must register it")
	_, has_ps := at_property_syntax(r_ok.sem_res.sem, at_id)
	testing.expect(t, !has_ps, "custom validator override does not populate mimir_css:values parsed_syntax")
	testing.expect_value(t, len(r_ok.bag.items), 0)
}

@(test)
test_at_property_values_integration :: proc(t: ^testing.T) {
	css := `
@property --c {
	syntax: "<color>";
	inherits: false;
	initial-value: oklch(65% 0.15 240);
}
@property --bad-c {
	syntax: "<color>";
	inherits: false;
	initial-value: 12px;
}
@property --bad-var {
	syntax: "<length>";
	inherits: true;
	initial-value: var(--other);
}
@property --list {
	syntax: "<length-percentage>+";
	inherits: false;
	initial-value: 10px 50%;
}
@property --bad-syntax {
	syntax: "* | <color>";
	inherits: false;
}
@property --univ-var {
	syntax: "*";
	inherits: false;
	initial-value: var(--other);
}
@property --univ-ok {
	syntax: "*";
	inherits: true;
}
`
	r: _Test_Run
	_run_css(t, &r, css, sem_opts = {check_diagnostics = true})
	defer _destroy_run(&r)
	sem := r.sem_res.sem

	testing.expect_value(t, len(sem.at_properties), 7)

	// Valid: --c (oklch color)
	c_id, ok_c := lookup_at_property(sem, "--c")
	testing.expect(t, ok_c, "--c with oklch(65% 0.15 240) must be valid")
	if ok_c {
		ps, ps_ok := at_property_syntax(sem, c_id)
		testing.expect(t, ps_ok && !ps.is_universal, "--c must store parsed non-universal syntax")
		testing.expect_value(t, len(ps.components), 1)
		if len(ps.components) == 1 {
			testing.expect_value(t, ps.components[0].kind, css_values.Syntax_Component_Kind.Color)
			testing.expect_value(t, ps.components[0].multiplier, css_values.Syntax_Multiplier.Single)
		}
	}

	// Valid: --list (<length-percentage>+ with `10px 50%`)
	list_id, ok_list := lookup_at_property(sem, "--list")
	testing.expect(t, ok_list, "--list with <length-percentage>+ and '10px 50%' must be valid")
	if ok_list {
		ps, ps_ok := at_property_syntax(sem, list_id)
		testing.expect(t, ps_ok && !ps.is_universal, "--list must store parsed non-universal syntax")
		testing.expect_value(t, len(ps.components), 1)
		if len(ps.components) == 1 {
			testing.expect_value(t, ps.components[0].kind, css_values.Syntax_Component_Kind.Length_Percentage)
			testing.expect_value(t, ps.components[0].multiplier, css_values.Syntax_Multiplier.Space_List)
		}
	}

	// Valid: --univ-ok ("*" without initial-value)
	univ_id, ok_univ := lookup_at_property(sem, "--univ-ok")
	testing.expect(t, ok_univ, "--univ-ok with syntax '*' must be valid")
	if ok_univ {
		ps, ps_ok := at_property_syntax(sem, univ_id)
		testing.expect(t, ps_ok && ps.is_universal, "--univ-ok must store universal parsed syntax")
	}

	// Invalid entries must NOT register in last_valid_at_property
	_, ok_bad_c := lookup_at_property(sem, "--bad-c")
	_, ok_bad_var := lookup_at_property(sem, "--bad-var")
	_, ok_bad_syn := lookup_at_property(sem, "--bad-syntax")
	_, ok_univ_var := lookup_at_property(sem, "--univ-var")
	testing.expect(t, !ok_bad_c, "--bad-c (12px for <color>) must be invalid")
	testing.expect(t, !ok_bad_var, "--bad-var (var() in initial-value) must be invalid")
	testing.expect(t, !ok_bad_syn, "--bad-syntax ('* | <color>') must be invalid")
	testing.expect(t, !ok_univ_var, "--univ-var (var() in universal initial-value) must be invalid")

	// Exactly 4 DIAG_C_INVALID_AT_PROPERTY diagnostics emitted
	invalid_count := 0
	for d in r.bag.items {
		if d.code == css_syntax.DIAG_C_INVALID_AT_PROPERTY {
			invalid_count += 1
		}
	}
	testing.expect_value(t, invalid_count, 4)
	testing.expect_value(t, len(r.bag.items), 4)
}

@(test)
test_synthetic_custom_properties_and_open_mode :: proc(t: ^testing.T) {
	css := `
.btn {
	color: var(--design-primary);
	background: var(--unknown-token);
}
`
	synthetics := [1]Synthetic_Custom_Property{
		{name = "--design-primary", is_global = true},
	}

	// Closed mode with synthetic prop: --design-primary resolves (is_synthetic=true), --unknown-token emits C8801.
	r_closed: _Test_Run
	_run_css(
		t,
		&r_closed,
		css,
		sem_opts = {
			synthetic_custom_properties = synthetics[:],
			custom_properties_open      = false,
			check_diagnostics           = true,
		},
	)
	defer _destroy_run(&r_closed)
	sem_c := r_closed.sem_res.sem

	testing.expect_value(t, var_ref_count(sem_c), u32(2))
	testing.expect(t, sem_c.var_refs.is_resolved[0] && sem_c.var_refs.is_synthetic[0], "--design-primary must resolve synthetically")
	testing.expect(t, !sem_c.var_refs.is_resolved[1], "--unknown-token must be unresolved")
	testing.expect_value(t, len(r_closed.bag.items), 1)
	if len(r_closed.bag.items) == 1 {
		testing.expect_value(t, r_closed.bag.items[0].code, css_syntax.DIAG_C_UNDEFINED_CUSTOM_PROP)
	}

	// Open mode: zero diagnostics even with unresolved var().
	r_open: _Test_Run
	_run_css(
		t,
		&r_open,
		css,
		sem_opts = {
			synthetic_custom_properties = synthetics[:],
			custom_properties_open      = true,
			check_diagnostics           = true,
		},
	)
	defer _destroy_run(&r_open)
	testing.expect_value(t, len(r_open.bag.items), 0)
	testing.expect(t, !r_open.sem_res.has_errors, "open mode must not emit undefined custom property errors")
}

// =============================================================================
// 4. `@layer`, `@keyframes`, `@container`, and `@function` Registries
// =============================================================================

@(test)
test_layer_cascade_tree_and_ordering :: proc(t: ^testing.T) {
	css := `
@import "reset.css" layer(framework.reset);
@layer base, framework.components, utilities;
@layer base {
	body { margin: 0; }
}
@layer framework {
	@layer theme.dark {
		.dark { color: white; }
	}
}
@layer {
	.anon { opacity: 1; }
}
`
	r: _Test_Run
	_run_css(t, &r, css)
	defer _destroy_run(&r)
	sem := r.sem_res.sem

	id_fw, ok_fw := lookup_layer(sem, "framework")
	id_reset, ok_reset := lookup_layer(sem, "framework.reset")
	id_base, ok_base := lookup_layer(sem, "base")
	id_comp, ok_comp := lookup_layer(sem, "framework.components")
	id_util, ok_util := lookup_layer(sem, "utilities")
	id_theme, ok_theme := lookup_layer(sem, "framework.theme")
	id_dark, ok_dark := lookup_layer(sem, "framework.theme.dark")

	testing.expect(t, ok_fw && ok_reset && ok_base && ok_comp && ok_util && ok_theme && ok_dark, "all dotted and nested layers must register")

	// Verify parent links
	testing.expect_value(t, sem.layers[id_reset].parent_id, id_fw)
	testing.expect_value(t, sem.layers[id_comp].parent_id, id_fw)
	testing.expect_value(t, sem.layers[id_theme].parent_id, id_fw)
	testing.expect_value(t, sem.layers[id_dark].parent_id, id_theme)

	// Verify true CSS Cascade L5 hierarchical post-order DFS `cascade_order` (sub-layers strictly BEFORE parent):
	// framework.reset (0) < framework.components (1) < framework.theme.dark (2) < framework.theme (3) < framework (4) < base (5) < utilities (6) < anon (7)
	testing.expect(t, sem.layers[id_reset].cascade_order < sem.layers[id_comp].cascade_order, "framework.reset before framework.components")
	testing.expect(t, sem.layers[id_comp].cascade_order < sem.layers[id_dark].cascade_order, "framework.components before framework.theme.dark")
	testing.expect(t, sem.layers[id_dark].cascade_order < sem.layers[id_theme].cascade_order, "framework.theme.dark before framework.theme")
	testing.expect(t, sem.layers[id_theme].cascade_order < sem.layers[id_fw].cascade_order, "framework.theme before framework")
	testing.expect(t, sem.layers[id_fw].cascade_order < sem.layers[id_base].cascade_order, "framework before base")
	testing.expect(t, sem.layers[id_base].cascade_order < sem.layers[id_util].cascade_order, "base before utilities")

	// Verify reopened layer increments decl_count without losing original order
	testing.expect_value(t, sem.layers[id_base].decl_count, u32(2))
	testing.expect(t, sem.layers[id_fw].decl_count >= 3, "framework should be touched by reset, components, and block")

	// Verify anonymous layer exists
	anon_count := 0
	for l in sem.layers {
		if l.is_anonymous {
			anon_count += 1
		}
	}
	testing.expect_value(t, anon_count, 1)
}

@(test)
test_keyframes_container_and_function_registries :: proc(t: ^testing.T) {
	css := `
@-webkit-keyframes spin {
	from { transform: rotate(0deg); }
	to { transform: rotate(360deg); }
}
@keyframes spin {
	from { transform: rotate(0deg); }
	to { transform: rotate(360deg); }
}
@keyframes -global-fade {
	from { opacity: 0; }
	to { opacity: 1; }
}
@keyframes unused-anim {
	from { opacity: 0; }
}
@function --fluid(--min <length>, --max <length>: 2rem) returns <length> {
	result: clamp(var(--min), 5vw, var(--max));
}
.sidebar-host {
	container: sidebar / inline-size;
	animation: 300ms ease-in spin;
}
.card-host {
	container-name: card layout;
	animation-name: fade, unknown-anim;
}
@container sidebar (min-width: 400px) {
	.item { font-size: --fluid(1rem, 2rem); }
}
@container card {
	.title { color: red; }
}
@container orphan-container (width > 200px) {
	.x { display: block; }
}
`
	r: _Test_Run
	_run_css(t, &r, css, sem_opts = {check_diagnostics = true})
	defer _destroy_run(&r)
	sem := r.sem_res.sem

	// `@function` params (`--min`, `--max`) must resolve cleanly inside `@function`, so zero undefined custom prop errors!
	testing.expect_value(t, len(r.bag.items), 0)

	// `@keyframes` checks
	spin_id, ok_spin := lookup_keyframes(sem, "spin")
	fade_id, ok_fade := lookup_keyframes(sem, "fade")
	unused_id, ok_unused := lookup_keyframes(sem, "unused-anim")
	testing.expect(t, ok_spin && ok_fade && ok_unused, "expected spin, fade (-global- stripped), and unused-anim registered")
	testing.expect(t, !sem.keyframes[spin_id].is_prefixed, "lookup_keyframes should prefer unprefixed @keyframes spin")
	testing.expect(t, sem.keyframes[spin_id].is_used && sem.keyframes[spin_id].use_count == 1, "spin should be marked used once")
	testing.expect(t, sem.keyframes[fade_id].is_svelte_global && sem.keyframes[fade_id].is_used, "-global-fade should strip prefix and resolve as used")
	testing.expect(t, !sem.keyframes[unused_id].is_used, "unused-anim should remain unused")

	// `@container` checks
	sb_id, ok_sb := lookup_container(sem, "sidebar")
	card_id, ok_card := lookup_container(sem, "card")
	lay_id, ok_lay := lookup_container(sem, "layout")
	orph_id, ok_orph := lookup_container(sem, "orphan-container")
	testing.expect(t, ok_sb && ok_card && ok_lay && ok_orph, "all declared and queried containers must register")
	testing.expect_value(t, sem.containers[sb_id].decl_count, u32(1))
	testing.expect_value(t, sem.containers[sb_id].ref_count, u32(1))
	testing.expect_value(t, sem.containers[card_id].decl_count, u32(1))
	testing.expect_value(t, sem.containers[card_id].ref_count, u32(1))
	testing.expect_value(t, sem.containers[lay_id].decl_count, u32(1))
	testing.expect_value(t, sem.containers[lay_id].ref_count, u32(0))
	testing.expect_value(t, sem.containers[orph_id].decl_count, u32(0))
	testing.expect_value(t, sem.containers[orph_id].ref_count, u32(1))

	// `@function` checks
	fn_idx, ok_fn := lookup_function(sem, "--fluid")
	testing.expect(t, ok_fn, "expected @function --fluid registered")
	testing.expect_value(t, sem.functions[fn_idx].param_count, u16(2))
	testing.expect(t, sem.functions[fn_idx].has_return, "expected @function --fluid has_return=true")
}

// =============================================================================
// 5. `rule_at_offset` Binary Search Oracle Verification (Incl. Embedded Offset)
// =============================================================================

@(private = "file")
_oracle_rule_at_offset :: proc(sem: ^Semantic_Model, offset: u32) -> css_syntax.Rule_Id {
	best := css_syntax.RULE_ID_NONE
	best_len := max(u32)
	for i in 0 ..< len(sem.rules) {
		s := sp.Span{
			start = sem.rules.span.start[i],
			end   = sem.rules.span.end[i],
		}
		if !sp.is_valid(s) {
			continue
		}
		matches := (s.start == s.end && offset == s.start) || (s.start <= offset && offset < s.end)
		if !matches {
			continue
		}
		slen := s.end - s.start
		// Deepest (smallest span length; ties broken by higher Rule_Id which is inner child).
		if css_syntax.rule_id_is_none(best) || slen < best_len || (slen == best_len && css_syntax.Rule_Id(i) > best) {
			best = css_syntax.Rule_Id(i)
			best_len = slen
		}
	}
	return best
}

@(test)
test_rule_at_offset_exhaustive_oracle :: proc(t: ^testing.T) {
	css := `
/* leading comment */
@layer base {
  .a { color: red; }
  /* gap between siblings */
  @media (min-width: 600px) {
    .parent {
      color: blue;
      .child { font-size: 14px; }
      margin: 4px;
    }
  }
}
.tail { display: flex; }
`
	// Verify both standard base_offset = 0 and embedded `<style>` base_offset = 1000.
	for base in ([2]u32{0, 1000}) {
		r: _Test_Run
		_run_css(t, &r, css, base_offset = base)
		defer _destroy_run(&r)
		sem := r.sem_res.sem

		end_off := base + u32(len(css)) + 4
		start_off := base - 2 if base >= 2 else 0
		for off := start_off; off <= end_off; off += 1 {
			got := rule_at_offset(sem, off)
			want := _oracle_rule_at_offset(sem, off)
			testing.expectf(
				t,
				got == want,
				"rule_at_offset(base=%d, off=%d) = %d, want %d",
				base,
				off,
				got,
				want,
			)
		}
	}
}

// =============================================================================
// 6. Real-World Biome `biome_css_analyze` Corpus (Zero-Implicit-Alloc + ASan)
// =============================================================================

@(private = "file")
_Corpus_Entry :: struct {
	fullpath: string,
	relpath:  string,
	name:     string,
}

@(private = "file")
_resolve_biome_analyze_dir :: proc(allocator: runtime.Allocator) -> (string, bool) {
	prefixes := [5]string{
		"references/biome-css/crates/biome_css_analyze/tests/specs",
		"../../references/biome-css/crates/biome_css_analyze/tests/specs",
		"../../../references/biome-css/crates/biome_css_analyze/tests/specs",
		"../../../../references/biome-css/crates/biome_css_analyze/tests/specs",
		"../../../../../references/biome-css/crates/biome_css_analyze/tests/specs",
	}
	for p in prefixes {
		if os.exists(p) && os.is_directory(p) {
			return strings.clone(p, allocator), true
		}
	}
	return "", false
}

@(private = "file")
_collect_css_corpus :: proc(
	cur_dir: string,
	rel_prefix: string,
	out: ^[dynamic]_Corpus_Entry,
	allocator: runtime.Allocator,
) {
	entries, err := os.read_all_directory_by_path(cur_dir, allocator)
	if err != nil {
		return
	}
	defer os.file_info_slice_delete(entries, allocator)

	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})

	for fi in entries {
		if fi.type == .Directory {
			if fi.name == "scss" || fi.name == "grit_metavariable" {
				continue
			}
			child_rel := strings.clone(fi.name, allocator) if len(rel_prefix) == 0 else strings.concatenate({rel_prefix, "/", fi.name}, allocator)
			defer delete(child_rel, allocator)
			_collect_css_corpus(fi.fullpath, child_rel, out, allocator)
			continue
		}
		if fi.type != .Regular || !strings.has_suffix(fi.name, ".css") {
			continue
		}
		rel := strings.clone(fi.name, allocator) if len(rel_prefix) == 0 else strings.concatenate({rel_prefix, "/", fi.name}, allocator)
		_, _ = append(out, _Corpus_Entry{
			fullpath = strings.clone(fi.fullpath, allocator),
			relpath  = rel,
			name     = strings.clone(fi.name, allocator),
		})
	}
}

@(test)
test_biome_analyze_corpus_semantic_and_asan :: proc(t: ^testing.T) {
	specs_dir, found := _resolve_biome_analyze_dir(context.allocator)
	if !found {
		log.info("Skipping test_biome_analyze_corpus_semantic_and_asan: references/biome-css analyze specs not present")
		return
	}
	defer delete(specs_dir, context.allocator)

	entries := make([dynamic]_Corpus_Entry, 0, 256, context.allocator)
	defer {
		for e in entries {
			delete(e.fullpath, context.allocator)
			delete(e.relpath, context.allocator)
			delete(e.name, context.allocator)
		}
		delete(entries)
	}
	_collect_css_corpus(specs_dir, "", &entries, context.allocator)
	testing.expectf(t, len(entries) >= 180, "expected >= 180 Biome analyze CSS fixtures, found %d", len(entries))

	a: arena.Arena
	a_err := arena.init(&a, arena.Arena_Options{mode = .Growing_VM})
	testing.expect_value(t, a_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	total_rules: u64 = 0
	total_selectors: u64 = 0
	total_var_refs: u64 = 0

	for entry in entries {
		data, read_err := os.read_entire_file(entry.fullpath, context.allocator)
		if read_err != nil {
			continue
		}
		defer delete(data, context.allocator)

		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, entry.relpath, string(data), {})
		if sf_err != nil {
			continue
		}

		parse_opts := css_parser.Css_Parse_Options{
			source_opts = {
				dialects = {.Css_Modules, .Tailwind_V4, .Allow_Line_Comments, .Vue_Scoped, .Svelte_Compat},
			},
		}
		if strings.has_suffix(entry.name, ".style-attribute.css") {
			parse_opts.source_opts.embedding = .Inline_Declarations
		} else if strings.has_suffix(entry.name, ".styled.css") {
			parse_opts.source_opts.embedding = .Styled_Snippet
		}

		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		pres := css_parser.parse(&a, &sf, &bag, parse_opts)
		sres := analyze(&a, pres.sheet, &sf, &bag, {check_diagnostics = true})
		context.allocator = prev_alloc

		testing.expectf(t, !sres.oom_hit, "[%s] unexpected semantic OOM", entry.relpath)
		testing.expectf(t, sres.sem != nil, "[%s] semantic model nil", entry.relpath)
		if sres.sem == nil {
			continue
		}

		sem := sres.sem
		total_rules += u64(rule_count(sem))
		total_selectors += u64(len(sem.selectors))
		total_var_refs += u64(var_ref_count(sem))

		// Verify rule_at_offset at 8 evenly spaced offsets against linear oracle on real-world CSS.
		text_len := u32(len(sf.text))
		for s_idx in u32(0) ..< 8 {
			off := (text_len * s_idx) / 7 if text_len > 0 else 0
			got := rule_at_offset(sem, off)
			want := _oracle_rule_at_offset(sem, off)
			testing.expectf(
				t,
				got == want,
				"[%s] rule_at_offset(%d) = %d, want %d",
				entry.relpath,
				off,
				got,
				want,
			)
		}
	}

	log.infof(
		"Biome analyze CSS semantic corpus: files=%d rules=%d selectors=%d var_refs=%d",
		len(entries),
		total_rules,
		total_selectors,
		total_var_refs,
	)
	testing.expect(t, total_rules >= 500, "expected >= 500 semantic rules across Biome analyze corpus")
}

@(test)
test_embedded_inline_tailwind_theme_and_malformed_recovery :: proc(t: ^testing.T) {
	// 1. Inline_Declarations embedding (e.g. HTML style="...")
	inline_css := "--local-inline: 12px; padding: var(--local-inline);"
	r_inline: _Test_Run
	_run_css(
		t,
		&r_inline,
		inline_css,
		parse_opts = {source_opts = {embedding = .Inline_Declarations}},
		sem_opts = {check_diagnostics = true},
	)
	defer _destroy_run(&r_inline)
	testing.expect_value(t, len(r_inline.sem_res.sem.root_declarations), 2)
	testing.expect_value(t, var_ref_count(r_inline.sem_res.sem), u32(1))
	testing.expect(t, r_inline.sem_res.sem.var_refs.is_resolved[0], "inline root custom property must resolve")
	testing.expect_value(t, len(r_inline.bag.items), 0)

	// 2. Tailwind v4 @theme + CSS Modules :global(:root)
	dialect_css := `
@theme {
	--color-brand: oklch(0.6 0.2 250);
}
:global(:root) {
	--mod-global: 4px;
}
.chip {
	color: var(--color-brand);
	padding: var(--mod-global);
}
`
	r_tw: _Test_Run
	_run_css(
		t,
		&r_tw,
		dialect_css,
		parse_opts = {source_opts = {dialects = {.Tailwind_V4, .Css_Modules}}},
		sem_opts = {check_diagnostics = true},
	)
	defer _destroy_run(&r_tw)
	testing.expect_value(t, var_ref_count(r_tw.sem_res.sem), u32(2))
	testing.expect(t, r_tw.sem_res.sem.var_refs.is_resolved[0], "@theme custom property must resolve globally")
	testing.expect(t, r_tw.sem_res.sem.var_refs.is_resolved[1], ":global(:root) custom property must resolve globally")
	testing.expect_value(t, len(r_tw.bag.items), 0)

	// 3. Malformed CSS & empty stylesheet (totality & zero panics)
	r_empty: _Test_Run
	_run_css(t, &r_empty, "")
	defer _destroy_run(&r_empty)
	testing.expect_value(t, rule_count(r_empty.sem_res.sem), u32(0))
	testing.expect_value(t, rule_at_offset(r_empty.sem_res.sem, 0), css_syntax.RULE_ID_NONE)

	malformed := "??? { : : ; } @property ; @keyframes { } .ok { color: var( ); }"
	r_bad: _Test_Run
	_run_css(t, &r_bad, malformed, sem_opts = {check_diagnostics = true})
	defer _destroy_run(&r_bad)
	testing.expect(t, !r_bad.sem_res.oom_hit, "malformed CSS must not OOM or panic")
}

// =============================================================================
// 8. Red-Team Hardening & Spec-Correctness Regression Suite
// =============================================================================

@(test)
test_redteam_exponential_nesting_selector_budget :: proc(t: ^testing.T) {
	// 30-deep `.a { & & { & & { ... } } }` would explode to 2^30 (~3.2GB) without MAX_CANONICAL_SELECTOR_BYTES.
	sb: strings.Builder
	strings.builder_init_len_cap(&sb, 0, 512, context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, ".a { ")
	for _ in 0 ..< 30 {
		strings.write_string(&sb, "& & { ")
	}
	strings.write_string(&sb, "color: red;")
	for _ in 0 ..< 31 {
		strings.write_string(&sb, " }")
	}

	r: _Test_Run
	_run_css(t, &r, strings.to_string(sb))
	defer _destroy_run(&r)
	sem := r.sem_res.sem

	testing.expect_value(t, rule_count(sem), u32(31))
	for i in 0 ..< len(sem.selectors) {
		testing.expect(t, len(sem.selectors[i].canonical) <= MAX_CANONICAL_SELECTOR_BYTES, "canonical selector must obey byte budget")
	}
	last_sels := rule_selectors(sem, css_syntax.Rule_Id(30))
	testing.expect_value(t, len(last_sels), 1)
	if len(last_sels) == 1 {
		testing.expect_value(t, len(last_sels[0].canonical), MAX_CANONICAL_SELECTOR_BYTES)
	}
}

@(test)
test_redteam_nesting_is_wrap_not_list_and_max_spec_cap :: proc(t: ^testing.T) {
	// 1. `.a > .b { .c& {} }` -> `.c:is(.a > .b)`
	{
		r: _Test_Run
		_run_css(t, &r, ".a > .b { .c& { color: red; } }")
		defer _destroy_run(&r)
		sels := rule_selectors(r.sem_res.sem, css_syntax.Rule_Id(1))
		testing.expect_value(t, len(sels), 1)
		if len(sels) == 1 {
			testing.expect_value(t, sels[0].canonical, ".c:is(.a > .b)")
		}
	}

	// 2. `.a, #b { :not(&) {} }` -> `:not(.a, #b)` (single selector, no Cartesian product)
	{
		r: _Test_Run
		_run_css(t, &r, ".a, #b { :not(&) { color: blue; } }")
		defer _destroy_run(&r)
		sels := rule_selectors(r.sem_res.sem, css_syntax.Rule_Id(1))
		testing.expect_value(t, len(sels), 1)
		if len(sels) == 1 {
			testing.expect_value(t, sels[0].canonical, ":not(.a, #b)")
			testing.expect_value(t, sels[0].specificity, Specificity{1, 0, 0, 0})
		}
	}

	// 3. `rule_max_spec` must still include selectors past `max_expanded_selectors_per_rule`.
	{
		r: _Test_Run
		_run_css(t, &r, ".a, .b, #hero { color: green; }", sem_opts = {max_expanded_selectors_per_rule = 1})
		defer _destroy_run(&r)
		sem := r.sem_res.sem
		testing.expect_value(t, len(rule_selectors(sem, css_syntax.Rule_Id(0))), 1)
		testing.expect_value(t, sem.rules.max_specificity[0], Specificity{1, 0, 0, 0})
	}
}

@(test)
test_redteam_layer_hierarchy_anon_scoping_and_deep_dotted :: proc(t: ^testing.T) {
	// 1. `@layer a, b; @layer a.sub {}` -> order(a.sub) < order(a) < order(b)
	{
		r: _Test_Run
		_run_css(t, &r, "@layer a, b; @layer a.sub { .x { color: red; } }")
		defer _destroy_run(&r)
		sem := r.sem_res.sem

		id_a, ok_a := lookup_layer(sem, "a")
		id_b, ok_b := lookup_layer(sem, "b")
		id_sub, ok_sub := lookup_layer(sem, "a.sub")
		testing.expect(t, ok_a && ok_b && ok_sub, "expected a, b, and a.sub layers")
		testing.expect(t, sem.layers[id_sub].cascade_order < sem.layers[id_a].cascade_order, "a.sub must sort before a")
		testing.expect(t, sem.layers[id_a].cascade_order < sem.layers[id_b].cascade_order, "a must sort before b")
	}

	// 2. `@layer { @layer sub {} } @layer sub {}` -> two distinct Layer_Ids (no collision!)
	{
		r: _Test_Run
		_run_css(t, &r, "@layer { @layer sub { .in-anon { color: red; } } } @layer sub { .top { color: blue; } }")
		defer _destroy_run(&r)
		sem := r.sem_res.sem

		// Layer 0: anon, Layer 1: anon's `sub`, Layer 2: top-level `sub`.
		testing.expect_value(t, len(sem.layers), 3)
		top_sub, ok_top := lookup_layer(sem, "sub")
		testing.expect(t, ok_top, "top-level sub must be found via lookup_layer")
		testing.expect_value(t, top_sub, css_syntax.Layer_Id(2))
		testing.expect(t, sem.layers[1].parent_id == css_syntax.Layer_Id(0), "anon sub's parent must be anon layer 0")
		testing.expect(t, css_syntax.layer_id_is_none(sem.layers[2].parent_id), "top-level sub must have no parent")
		testing.expect(t, sem.layers[1].cascade_order < sem.layers[0].cascade_order, "anon sub must sort before anon parent")
		testing.expect(t, sem.layers[0].cascade_order < sem.layers[2].cascade_order, "anon parent must sort before top-level sub")
	}

	// 3. `@import` with >16 dotted layer segments must not silently drop segments beyond 16.
	{
		r: _Test_Run
		_run_css(t, &r, `@import "x.css" layer(l1.l2.l3.l4.l5.l6.l7.l8.l9.l10.l11.l12.l13.l14.l15.l16.l17.l18.l19.l20);`)
		defer _destroy_run(&r)
		sem := r.sem_res.sem
		testing.expect_value(t, len(sem.layers), 20)
		_, ok_l20 := lookup_layer(sem, "l1.l2.l3.l4.l5.l6.l7.l8.l9.l10.l11.l12.l13.l14.l15.l16.l17.l18.l19.l20")
		testing.expect(t, ok_l20, "20-deep dotted layer name must register completely")
	}
}

@(test)
test_redteam_custom_props_cycles_important_and_dashed_registries :: proc(t: ^testing.T) {
	// 1. `--a: var(--a)` self-cycle -> unresolved & cyclic; universal `@property` without initial-value -> unresolved.
	{
		css := `
@property --univ-no-init {
	syntax: "*";
	inherits: false;
}
:root {
	--a: 10px;
}
.box {
	--a: var(--a);
	width: var(--univ-no-init);
}
`
		r: _Test_Run
		_run_css(t, &r, css, sem_opts = {check_diagnostics = true})
		defer _destroy_run(&r)
		sem := r.sem_res.sem

		testing.expect_value(t, var_ref_count(sem), u32(2))
		testing.expect(t, !sem.var_refs.is_resolved[0], "--a: var(--a) self-cycle must be unresolved")
		testing.expect(t, sem.var_refs.is_cyclic[0], "--a: var(--a) must be marked is_cyclic")
		testing.expect(t, !sem.var_refs.is_resolved[1], "universal @property without initial-value must not resolve var()")
		testing.expect(t, !css_syntax.at_property_id_is_none(sem.var_refs.resolved_at_prop[1]), "at_property metadata should still attach")
	}

	// 2. `@property` descriptors with `!important` must be rejected with DIAG_C_INVALID_AT_PROPERTY (C8800).
	{
		css := `
@property --imp-syn {
	syntax: "<color>" !important;
	inherits: false;
	initial-value: red;
}
@property --imp-inh {
	syntax: "<color>";
	inherits: false !important;
	initial-value: red;
}
@property --imp-init {
	syntax: "<color>";
	inherits: false;
	initial-value: red !important;
}
`
		r: _Test_Run
		_run_css(t, &r, css, sem_opts = {check_diagnostics = true})
		defer _destroy_run(&r)
		sem := r.sem_res.sem

		_, ok1 := lookup_at_property(sem, "--imp-syn")
		_, ok2 := lookup_at_property(sem, "--imp-inh")
		_, ok3 := lookup_at_property(sem, "--imp-init")
		testing.expect(t, !ok1 && !ok2 && !ok3, "@property descriptors with !important must be rejected")

		c8800 := 0
		for d in r.bag.items {
			if d.code == css_syntax.DIAG_C_INVALID_AT_PROPERTY {
				c8800 += 1
			}
		}
		testing.expect_value(t, c8800, 3)
	}

	// 3. Dashed-ident container names (`--my-container`) and animation names (`--my-kf`) must hit registries.
	{
		css := `
@keyframes --my-kf {
	from { opacity: 0; }
	to { opacity: 1; }
}
.host {
	container-name: --my-container;
	animation-name: --my-kf;
}
@container --my-container (width > 100px) {
	.child { animation: 1s --my-kf; }
}
`
		r: _Test_Run
		_run_css(t, &r, css)
		defer _destroy_run(&r)
		sem := r.sem_res.sem

		c_id, ok_c := lookup_container(sem, "--my-container")
		testing.expect(t, ok_c, "--my-container must register in containers")
		if ok_c {
			testing.expect_value(t, sem.containers[c_id].decl_count, u32(1))
			testing.expect_value(t, sem.containers[c_id].ref_count, u32(1))
		}

		kf_id, ok_kf := lookup_keyframes(sem, "--my-kf")
		testing.expect(t, ok_kf, "--my-kf must register in keyframes")
		if ok_kf {
			testing.expect(t, sem.keyframes[kf_id].is_used, "--my-kf must be marked used")
			testing.expect_value(t, sem.keyframes[kf_id].use_count, u32(2))
		}
	}

	// 4. Nested rules inside auxiliary at-rules must attach cleanly to parent's child list (no dummy_tail clobber).
	{
		css := `
.parent {
	.first { color: red; }
	@unknown-block {
		.from-aux { color: green; }
	}
	.last { color: blue; }
}
`
		r: _Test_Run
		_run_css(t, &r, css)
		defer _destroy_run(&r)
		sem := r.sem_res.sem

		// Walk children of rule 0 (`.parent`): must visit `.first`, `.from-aux`, `.last` in order.
		child := sem.rules.first_child[0]
		visited := 0
		for !css_syntax.rule_id_is_none(child) && visited < 10 {
			visited += 1
			child = sem.rules.next_sibling[child]
		}
		testing.expect_value(t, visited, 3)
	}
}
