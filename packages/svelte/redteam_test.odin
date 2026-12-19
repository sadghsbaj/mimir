package mimir_svelte

import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import js_ast "mimir:ast"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"

@(private = "file")
_rt_parse_and_analyze :: proc(
	t: ^testing.T,
	ar: ^arena.Arena,
	src: string,
) -> (
	pres: Parse_Result,
	sres: Semantic_Result,
	pbag: diag.Diag_Bag,
	sbag: diag.Diag_Bag,
) {
	desc := source.Source_Descriptor{
		language    = .JavaScript,
		module_kind = .Module,
		host        = .Svelte,
		extension   = .Svelte,
		features    = {.Embedded_Script, .Svelte_Runes},
	}
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "Redteam.svelte", src, desc)
	testing.expect(t, sf_err == nil, "source.from_string failed")
	defer source.destroy(&sf)

	_ = diag.bag_init(&pbag, diag.Bag_Options{unlimited = true})
	_ = diag.bag_init(&sbag, diag.Bag_Options{unlimited = true})

	pres = parse(ar, &sf, &pbag, SVELTE_OPTIONS_DEFAULT)
	sres = analyze(ar, pres.doc, &sf, &sbag, SVELTE_SEMANTIC_OPTIONS_DEFAULT)
	return
}

@(test)
test_svelte_redteam_style_comment_and_string_close_tag :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect(t, arena.init(&ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}) == nil)
	defer arena.destroy(&ar)

	// CSS block comment and string literal containing `</style>` must NOT prematurely close `<style>`.
	src := `<div class="a"></div><script lang="ts">let n: number = 1;</script><style>/* </style> inside comment */ .a::after { content: "</style>"; color: red; }</style>`
	pres, sres, pbag, sbag := _rt_parse_and_analyze(t, &ar, src)
	defer diag.bag_destroy(&pbag)
	defer diag.bag_destroy(&sbag)

	testing.expectf(t, !pres.has_errors, "expected 0 parse errors, got %d", len(pbag.items))
	testing.expectf(t, !sres.has_errors, "expected 0 semantic errors, got %d", len(sbag.items))
	testing.expect(t, pres.doc != nil && pres.doc.is_ts, "prescan_has_typescript must detect <script lang='ts'> after style comments")
	testing.expect(t, pres.doc.style != nil && pres.doc.style.parsed, "<style> must parse cleanly")
	testing.expect_value(t, len(sres.model.unused_css), 0)
}

@(test)
test_svelte_redteam_type_alias_decl_tag_vs_expression :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect(t, arena.init(&ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}) == nil)
	defer arena.destroy(&ar)

	// `{type Foo = number}` is rejected as an unsupported template declaration tag (matching Svelte 5.61).
	{
		arena.reset(&ar)
		pres, _, pbag, sbag := _rt_parse_and_analyze(t, &ar, `<script lang="ts"></script>{type Foo = number}`)
		defer diag.bag_destroy(&pbag)
		defer diag.bag_destroy(&sbag)

		testing.expect(t, pres.has_errors, "{type Foo = number} must fail parsing")
		has_decl_code := false
		for d in pbag.items {
			if d.code == DIAG_H_SVELTE_INVALID_DECL_TAG {
				has_decl_code = true
				break
			}
		}
		testing.expect(t, has_decl_code, "expected DIAG_H_SVELTE_INVALID_DECL_TAG for {type Foo = number}")
	}

	// Valid expressions starting with identifier `type` must still parse cleanly!
	{
		arena.reset(&ar)
		pres, sres, pbag, sbag := _rt_parse_and_analyze(t, &ar, `<script lang="ts">const type = { name: "x" }; const obj = { x: 1 };</script><p>{type.name} {type in obj}</p>`)
		defer diag.bag_destroy(&pbag)
		defer diag.bag_destroy(&sbag)

		testing.expectf(t, !pres.has_errors, "expected 0 parse errors for valid `type` expressions, got %d", len(pbag.items))
		testing.expectf(t, !sres.has_errors, "expected 0 semantic errors, got %d", len(sbag.items))
	}
}

@(test)
test_svelte_redteam_fast_path_member_chain_and_literals :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect(t, arena.init(&ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}) == nil)
	defer arena.destroy(&ar)

	src := `<script lang="ts">const user = { profile: { name: "Ada" } };</script><p>{user.profile.name}</p><p>{true}</p><p>{false}</p><p>{null}</p>`
	pres, sres, pbag, sbag := _rt_parse_and_analyze(t, &ar, src)
	defer diag.bag_destroy(&pbag)
	defer diag.bag_destroy(&sbag)

	testing.expectf(t, !pres.has_errors, "expected 0 parse errors, got %d", len(pbag.items))
	testing.expectf(t, !sres.has_errors, "expected 0 semantic errors, got %d", len(sbag.items))

	// Verify AST shape of `{user.profile.name}` produced by the fast path.
	found_chain := false
	found_bool := 0
	found_null := false
	for child in pres.doc.children {
		el, ok := child.(^Element)
		if !ok || el == nil || len(el.children) != 1 {
			continue
		}
		et, is_et := el.children[0].(^Expression_Tag)
		if !is_et || et == nil {
			continue
		}
		#partial switch e in et.expr {
		case ^js_ast.Static_Member_Expr:
			if e.property != nil && e.property.name == "name" {
				if inner, ok2 := e.object.(^js_ast.Static_Member_Expr); ok2 && inner.property != nil && inner.property.name == "profile" {
					if root, ok3 := inner.object.(^js_ast.Ident_Ref); ok3 && root.name == "user" {
						found_chain = true
					}
				}
			}
		case ^js_ast.Boolean_Literal:
			found_bool += 1
		case ^js_ast.Null_Literal:
			found_null = true
		}
	}
	testing.expect(t, found_chain, "expected Static_Member_Expr chain user.profile.name")
	testing.expect_value(t, found_bool, 2)
	testing.expect(t, found_null, "expected Null_Literal for {null}")
}

@(test)
test_svelte_redteam_large_template_unused_css_no_false_negative :: proc(t: ^testing.T) {
	// Regression: templates with >16,384 elements previously exhausted MAX_SELECTOR_MATCH_STEPS
	// and falsely marked `.never-used` as matched.
	sb, _ := strings.builder_make_len_cap(0, 260 * 1024)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "<div>")
	for _ in 0 ..< 17000 {
		strings.write_string(&sb, "<span>x</span>")
	}
	strings.write_string(&sb, "</div><style>span { color: red; } .never-used { color: blue; }</style>")

	ar: arena.Arena
	testing.expect(t, arena.init(&ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 32 * mem.Megabyte}) == nil)
	defer arena.destroy(&ar)

	pres, sres, pbag, sbag := _rt_parse_and_analyze(t, &ar, strings.to_string(sb))
	defer diag.bag_destroy(&pbag)
	defer diag.bag_destroy(&sbag)

	testing.expect(t, !pres.has_errors, "large template must parse cleanly")
	testing.expect(t, sres.model != nil, "semantic model must be non-nil")
	testing.expect_value(t, len(sres.model.unused_css), 1)
}
