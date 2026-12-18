package css_syntax

import "base:runtime"
import "core:io"
import "core:strings"
import "core:testing"
import "mimir:diag"
import "mimir:span"

@(private = "file")
format_diag_code :: proc(code: diag.Diag_Code) -> string {
	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	_ = diag.code_write(strings.to_writer(&b), code)
	return strings.to_string(b)
}

@(test)
test_layouts_and_id_sentinels :: proc(t: ^testing.T) {
	// Guard with panic_allocator to prove L0 metadata and lookup helpers never allocate.
	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	// Struct and bitset layouts.
	testing.expect_value(t, size_of(Token), 12)
	testing.expect_value(t, align_of(Token), 4)
	testing.expect_value(t, size_of(Token_Flags), 1)
	testing.expect_value(t, size_of(Token_Kind), 1)
	testing.expect_value(t, size_of(Css_Embedding_Kind), 1)
	testing.expect_value(t, size_of(Css_Dialect_Flags), 2)
	testing.expect_value(t, size_of(Css_Source_Options), 4)
	testing.expect_value(t, align_of(Css_Source_Options), 2)

	// Dense ID sentinels (0 is valid index, max(u32) is *_NONE).
	testing.expect_value(t, u32(NODE_ID_ROOT), u32(0))
	testing.expect_value(t, u32(NODE_ID_NONE), max(u32))
	testing.expect(t, NODE_ID_ROOT != NODE_ID_NONE)
	testing.expect(t, node_id_is_none(NODE_ID_NONE))
	testing.expect(t, !node_id_is_none(NODE_ID_ROOT))
	testing.expect(t, rule_id_is_none(RULE_ID_NONE))
	testing.expect(t, !rule_id_is_none(Rule_Id(0)))
	testing.expect(t, layer_id_is_none(LAYER_ID_NONE))
	testing.expect(t, !layer_id_is_none(Layer_Id(0)))
	testing.expect(t, at_property_id_is_none(AT_PROPERTY_ID_NONE))
	testing.expect(t, !at_property_id_is_none(At_Property_Id(0)))
	testing.expect(t, custom_prop_id_is_none(CUSTOM_PROP_ID_NONE))
	testing.expect(t, !custom_prop_id_is_none(Custom_Prop_Id(0)))
	testing.expect(t, var_ref_id_is_none(VAR_REF_ID_NONE))
	testing.expect(t, !var_ref_id_is_none(Var_Ref_Id(0)))
	testing.expect(t, keyframe_id_is_none(KEYFRAME_ID_NONE))
	testing.expect(t, !keyframe_id_is_none(Keyframe_Id(0)))
	testing.expect(t, container_id_is_none(CONTAINER_ID_NONE))
	testing.expect(t, !container_id_is_none(Container_Id(0)))
}

@(test)
test_token_helpers_and_predicates :: proc(t: ^testing.T) {
	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	// Every Token_Kind maps to a non-empty display name.
	for k in Token_Kind {
		testing.expectf(t, len(token_kind_name(k)) > 0, "empty token_kind_name for %v", k)
	}

	tok := Token{
		start = 10,
		end   = 16,
		kind  = .Dimension,
		flags = {.Preceding_Whitespace, .Number_Is_Float, .Number_Has_Sign},
		aux   = 4,
	}
	testing.expect_value(t, token_span(tok), span.from_bounds(10, 16))
	testing.expect_value(t, token_len(tok), u32(6))
	testing.expect(t, token_has_preceding_whitespace(tok))
	testing.expect(t, !token_has_preceding_newline(tok))
	testing.expect(t, token_is_float(tok))
	testing.expect(t, token_has_sign(tok))
	testing.expect(t, !token_is_escaped(tok))
	testing.expect(t, !token_is_hash_id(tok))
	testing.expect(t, !token_follows_comment(tok))
	testing.expect(t, !token_has_non_ascii(tok))

	// Inverted/zero-length span safety.
	empty_tok := Token{start = 5, end = 5, kind = .Eof}
	testing.expect_value(t, token_len(empty_tok), u32(0))
	inv_tok := Token{start = 8, end = 3, kind = .Invalid}
	testing.expect_value(t, token_len(inv_tok), u32(0))

	// Delim check.
	delim := Token{start = 0, end = 1, kind = .Delim, aux = u16('#')}
	testing.expect(t, token_is_delim(delim, '#'))
	testing.expect(t, !token_is_delim(delim, '@'))
	testing.expect(t, !token_is_delim(tok, '#'))

	// Kind predicates.
	testing.expect(t, kind_is_ident(.Ident))
	testing.expect(t, kind_is_ident(.Dashed_Ident))
	testing.expect(t, !kind_is_ident(.Function))

	testing.expect(t, kind_is_numeric(.Number))
	testing.expect(t, kind_is_numeric(.Percentage))
	testing.expect(t, kind_is_numeric(.Dimension))
	testing.expect(t, !kind_is_numeric(.Ident))

	for k in ([?]Token_Kind{.Eq, .Tilde_Eq, .Pipe_Eq, .Caret_Eq, .Dollar_Eq, .Star_Eq}) {
		testing.expect(t, kind_is_attr_matcher(k))
	}
	testing.expect(t, !kind_is_attr_matcher(.Lt_Eq))

	for k in ([?]Token_Kind{.Eq, .L_Angle, .Lt_Eq, .R_Angle, .Gt_Eq}) {
		testing.expect(t, kind_is_comparison_op(k))
	}
	testing.expect(t, !kind_is_comparison_op(.Tilde_Eq))
}

@(test)
test_diag_codes_prefix_and_bucket :: proc(t: ^testing.T) {
	Code_Case :: struct {
		code: diag.Diag_Code,
		text: string,
	}

	cases := [?]Code_Case{
		// Lexer (8001..8199)
		{DIAG_C_UNTERMINATED_STRING, "C8001"},
		{DIAG_C_UNTERMINATED_COMMENT, "C8002"},
		{DIAG_C_BAD_URL, "C8003"},
		{DIAG_C_INVALID_ESCAPE, "C8004"},
		{DIAG_C_INVALID_UNICODE_RANGE, "C8005"},
		{DIAG_C_INVALID_NUMBER, "C8006"},
		{DIAG_C_UNEXPECTED_CHAR, "C8007"},
		// Parser (8200..8599)
		{DIAG_C_UNEXPECTED_TOKEN, "C8200"},
		{DIAG_C_EXPECTED_TOKEN, "C8201"},
		{DIAG_C_UNCLOSED_BLOCK, "C8202"},
		{DIAG_C_INVALID_SELECTOR, "C8203"},
		{DIAG_C_INVALID_AT_RULE, "C8204"},
		{DIAG_C_INVALID_DECLARATION, "C8205"},
		{DIAG_C_DIALECT_DISABLED, "C8206"},
		{DIAG_C_DEPTH_LIMIT, "C8207"},
		{DIAG_C_RECOVERY_LIMIT, "C8208"},
		{DIAG_C_INVALID_IF_FUNCTION, "C8209"},
		{DIAG_C_INVALID_FUNCTION_RULE, "C8210"},
		// Values (8600..8799)
		{DIAG_C_INVALID_COLOR, "C8600"},
		{DIAG_C_INVALID_CALC, "C8601"},
		{DIAG_C_INVALID_MEDIA_QUERY, "C8602"},
		{DIAG_C_INVALID_CONTAINER_QUERY, "C8603"},
		{DIAG_C_INVALID_SUPPORTS_CONDITION, "C8604"},
		{DIAG_C_INVALID_PROPERTY_SYNTAX, "C8605"},
		{DIAG_C_INVALID_AN_PLUS_B, "C8606"},
		{DIAG_C_INVALID_DIMENSION, "C8607"},
		// Semantic (8800..8999)
		{DIAG_C_INVALID_AT_PROPERTY, "C8800"},
		{DIAG_C_UNDEFINED_CUSTOM_PROP, "C8801"},
		{DIAG_C_INVALID_NESTING, "C8802"},
		{DIAG_C_DUPLICATE_LAYER, "C8803"},
		{DIAG_C_UNKNOWN_KEYFRAMES, "C8804"},
		{DIAG_C_DESCENDING_SPECIFICITY, "C8805"},
		{DIAG_C_DUPLICATE_SELECTOR, "C8806"},
	}

	for tc in cases {
		testing.expect(t, is_css_diag_code(tc.code))
		testing.expect_value(t, diag.code_prefix(tc.code), u8('C'))
		got := format_diag_code(tc.code)
		defer delete(got)
		testing.expect_value(t, got, tc.text)
	}

	// Verify integration with diag.format_compact.
	d := diag.Diagnostic{
		span     = span.from_bounds(0, 5),
		code     = DIAG_C_UNTERMINATED_STRING,
		severity = .Error,
		tag      = "unterminated_string",
	}
	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)
	err := diag.format_compact(strings.to_writer(&b), &d)
	testing.expect_value(t, err, io.Error.None)
	testing.expect(t, strings.contains(strings.to_string(b), "E[C8001]"), "compact format should contain E[C8001]")

	// Non-CSS codes fail is_css_diag_code.
	testing.expect(t, !is_css_diag_code(diag.DIAG_NONE))
	testing.expect(t, !is_css_diag_code(diag.DIAG_P_UNEXPECTED_TOKEN))
	testing.expect(t, !is_css_diag_code(diag.DIAG_CUSTOM))
}

@(test)
test_source_options_and_path_detection :: proc(t: ^testing.T) {
	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	// Zero value is standard .css Stylesheet.
	zero: Css_Source_Options
	testing.expect_value(t, zero.embedding, Css_Embedding_Kind.Stylesheet)
	testing.expect_value(t, zero.dialects, Css_Dialect_Flags{})
	testing.expect(t, !css_options_is_embedded(zero))

	// Standard .css paths (case-insensitive, Unix and Windows separators).
	for p in ([?]string{"app.css", "src/styles/main.CSS", `C:\proj\theme.css`, ".module.css", "module.css"}) {
		opts := css_options_from_path(p)
		testing.expect_value(t, opts.embedding, Css_Embedding_Kind.Stylesheet)
		testing.expect_value(t, opts.dialects, Css_Dialect_Flags{})
	}

	// CSS Modules (.module.css).
	for p in ([?]string{"button.module.css", "src/Card.MODULE.CSS", `ui\nav.module.css`}) {
		opts := css_options_from_path(p)
		testing.expect_value(t, opts.embedding, Css_Embedding_Kind.Stylesheet)
		testing.expect(t, css_options_has_dialect(opts, .Css_Modules))
		testing.expect(t, !css_options_has_dialect(opts, .Custom_Media))
	}

	// PostCSS (.pcss and .module.pcss).
	pcss := css_options_from_path("src/tokens.pcss")
	testing.expect_value(t, pcss.embedding, Css_Embedding_Kind.Stylesheet)
	testing.expect(t, css_options_has_dialect(pcss, .Custom_Media))
	testing.expect(t, css_options_has_dialect(pcss, .Allow_Line_Comments))
	testing.expect(t, !css_options_has_dialect(pcss, .Css_Modules))

	mpcss := css_options_from_path("src/card.module.pcss")
	testing.expect(t, css_options_has_dialect(mpcss, .Css_Modules))
	testing.expect(t, css_options_has_dialect(mpcss, .Custom_Media))
	testing.expect(t, css_options_has_dialect(mpcss, .Allow_Line_Comments))

	// Unknown / empty paths fall back cleanly to zero value.
	for p in ([?]string{"", "Makefile", ".css", "styles.scss", "dir/foo."}) {
		opts := css_options_from_path(p)
		testing.expect_value(t, opts, Css_Source_Options{})
	}

	// Embedded mode detection.
	embedded := Css_Source_Options{
		embedding = .Embedded_Style,
		dialects  = {.Vue_Scoped, .Html_Quote_Entities},
	}
	testing.expect(t, css_options_is_embedded(embedded))
	testing.expect(t, css_options_has_dialect(embedded, .Vue_Scoped))
	testing.expect(t, css_options_has_dialect(embedded, .Html_Quote_Entities))
}

@(test)
test_tables_sorted_invariant :: proc(t: ^testing.T) {
	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	// Every binary-searched @rodata table must be strictly ascending lowercase ASCII.
	for i := 1; i < len(AT_RULE_TABLE); i += 1 {
		testing.expectf(
			t,
			AT_RULE_TABLE[i - 1].name < AT_RULE_TABLE[i].name,
			"AT_RULE_TABLE out of order: %q >= %q",
			AT_RULE_TABLE[i - 1].name,
			AT_RULE_TABLE[i].name,
		)
	}
	for i := 1; i < len(UNIT_TABLE); i += 1 {
		testing.expectf(
			t,
			UNIT_TABLE[i - 1].name < UNIT_TABLE[i].name,
			"UNIT_TABLE out of order: %q >= %q",
			UNIT_TABLE[i - 1].name,
			UNIT_TABLE[i].name,
		)
	}
	for i := 1; i < len(CSS_WIDE_KEYWORD_TABLE); i += 1 {
		testing.expectf(
			t,
			CSS_WIDE_KEYWORD_TABLE[i - 1].name < CSS_WIDE_KEYWORD_TABLE[i].name,
			"CSS_WIDE_KEYWORD_TABLE out of order: %q >= %q",
			CSS_WIDE_KEYWORD_TABLE[i - 1].name,
			CSS_WIDE_KEYWORD_TABLE[i].name,
		)
	}
	for i := 1; i < len(PSEUDO_CLASS_TABLE); i += 1 {
		testing.expectf(
			t,
			PSEUDO_CLASS_TABLE[i - 1].name < PSEUDO_CLASS_TABLE[i].name,
			"PSEUDO_CLASS_TABLE out of order: %q >= %q",
			PSEUDO_CLASS_TABLE[i - 1].name,
			PSEUDO_CLASS_TABLE[i].name,
		)
	}
	for i := 1; i < len(PSEUDO_ELEMENT_TABLE); i += 1 {
		testing.expectf(
			t,
			PSEUDO_ELEMENT_TABLE[i - 1].name < PSEUDO_ELEMENT_TABLE[i].name,
			"PSEUDO_ELEMENT_TABLE out of order: %q >= %q",
			PSEUDO_ELEMENT_TABLE[i - 1].name,
			PSEUDO_ELEMENT_TABLE[i].name,
		)
	}
}

@(test)
test_at_rule_lookups_and_predicates :: proc(t: ^testing.T) {
	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	// Every entry in AT_RULE_TABLE round-trips via lookup_at_rule.
	for entry in AT_RULE_TABLE {
		testing.expect_value(t, lookup_at_rule(entry.name), entry.kind)
	}

	// Case-insensitive spot checks across standard, 2023-2026 modern CSS, vendor, and Tailwind v4.
	testing.expect_value(t, lookup_at_rule("MEDIA"), At_Rule_Kind.Media)
	testing.expect_value(t, lookup_at_rule("Starting-Style"), At_Rule_Kind.Starting_Style)
	testing.expect_value(t, lookup_at_rule("SCOPE"), At_Rule_Kind.Scope)
	testing.expect_value(t, lookup_at_rule("LaYeR"), At_Rule_Kind.Layer)
	testing.expect_value(t, lookup_at_rule("CONTAINER"), At_Rule_Kind.Container)
	testing.expect_value(t, lookup_at_rule("PROPERTY"), At_Rule_Kind.Property)
	testing.expect_value(t, lookup_at_rule("Position-Try"), At_Rule_Kind.Position_Try)
	testing.expect_value(t, lookup_at_rule("View-Transition"), At_Rule_Kind.View_Transition)
	testing.expect_value(t, lookup_at_rule("FUNCTION"), At_Rule_Kind.Function)
	testing.expect_value(t, lookup_at_rule("Custom-Media"), At_Rule_Kind.Custom_Media)
	testing.expect_value(t, lookup_at_rule("-WebKit-Keyframes"), At_Rule_Kind.Webkit_Keyframes)
	testing.expect_value(t, lookup_at_rule("-MOZ-DOCUMENT"), At_Rule_Kind.Moz_Document)
	testing.expect_value(t, lookup_at_rule("Custom-Variant"), At_Rule_Kind.Custom_Variant)
	testing.expect_value(t, lookup_at_rule("THEME"), At_Rule_Kind.Theme)
	testing.expect_value(t, lookup_at_rule("UTILITY"), At_Rule_Kind.Utility)
	testing.expect_value(t, lookup_at_rule("SLOT"), At_Rule_Kind.Slot)
	testing.expect_value(t, lookup_at_rule("Bottom-Center"), At_Rule_Kind.Bottom_Center)

	// Unknown / empty.
	testing.expect_value(t, lookup_at_rule(""), At_Rule_Kind.Unknown)
	testing.expect_value(t, lookup_at_rule("@media"), At_Rule_Kind.Unknown)
	testing.expect_value(t, lookup_at_rule("nonexistent-rule"), At_Rule_Kind.Unknown)

	// Classification predicates.
	testing.expect(t, at_rule_is_conditional(.Media))
	testing.expect(t, at_rule_is_conditional(.Supports))
	testing.expect(t, at_rule_is_conditional(.Container))
	testing.expect(t, at_rule_is_conditional(.Starting_Style))
	testing.expect(t, at_rule_is_conditional(.Moz_Document))
	testing.expect(t, !at_rule_is_conditional(.Layer))
	testing.expect(t, !at_rule_is_conditional(.Keyframes))

	for tw in ([?]At_Rule_Kind{.Theme, .Utility, .Variant, .Custom_Variant, .Apply, .Source, .Reference, .Config, .Plugin, .Slot}) {
		testing.expect(t, at_rule_is_tailwind(tw))
	}
	testing.expect(t, !at_rule_is_tailwind(.Media))
	testing.expect(t, !at_rule_is_tailwind(.Layer))

	testing.expect(t, at_rule_is_keyframes(.Keyframes))
	testing.expect(t, at_rule_is_keyframes(.Webkit_Keyframes))
	testing.expect(t, at_rule_is_keyframes(.Moz_Keyframes))
	testing.expect(t, at_rule_is_keyframes(.Ms_Keyframes))
	testing.expect(t, at_rule_is_keyframes(.O_Keyframes))
	testing.expect_value(t, lookup_at_rule("-ms-keyframes"), At_Rule_Kind.Ms_Keyframes)
	testing.expect(t, !at_rule_is_keyframes(.Media))

	testing.expect(t, at_rule_is_page_margin(.Top_Left_Corner))
	testing.expect(t, at_rule_is_page_margin(.Bottom_Center))
	testing.expect(t, at_rule_is_page_margin(.Right_Bottom))
	testing.expect(t, !at_rule_is_page_margin(.Page))

	testing.expect(t, at_rule_allowed_in_style_rule(.Media))
	testing.expect(t, at_rule_allowed_in_style_rule(.Supports))
	testing.expect(t, at_rule_allowed_in_style_rule(.Container))
	testing.expect(t, at_rule_allowed_in_style_rule(.Scope))
	testing.expect(t, at_rule_allowed_in_style_rule(.Layer))
	testing.expect(t, at_rule_allowed_in_style_rule(.Starting_Style))
	testing.expect(t, at_rule_allowed_in_style_rule(.Nest))
	testing.expect(t, at_rule_allowed_in_style_rule(.Apply))
	testing.expect(t, !at_rule_allowed_in_style_rule(.Charset))
	testing.expect(t, !at_rule_allowed_in_style_rule(.Import))
	testing.expect(t, !at_rule_allowed_in_style_rule(.Keyframes))
}

@(test)
test_unit_and_css_wide_keyword_lookups :: proc(t: ^testing.T) {
	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	// Every unit in UNIT_TABLE round-trips and has a non-Unknown category.
	testing.expect_value(t, len(UNIT_TABLE), 62)
	for entry in UNIT_TABLE {
		got := lookup_unit(entry.name)
		testing.expect_value(t, got, entry.kind)
		testing.expect(t, unit_category(got) != .Unknown)
	}

	// Case-insensitive spot checks across all 6 unit categories (incl. CSS Values 4 modern units).
	testing.expect_value(t, lookup_unit("PX"), Unit_Kind.Px)
	testing.expect_value(t, unit_category(.Px), Unit_Category.Length)
	testing.expect_value(t, lookup_unit("RLH"), Unit_Kind.Rlh)
	testing.expect_value(t, unit_category(.Rlh), Unit_Category.Length)
	testing.expect_value(t, lookup_unit("RCap"), Unit_Kind.Rcap)
	testing.expect_value(t, lookup_unit("DVH"), Unit_Kind.Dvh)
	testing.expect_value(t, lookup_unit("SvMin"), Unit_Kind.Svmin)
	testing.expect_value(t, lookup_unit("LVMAX"), Unit_Kind.Lvmax)
	testing.expect_value(t, lookup_unit("CQI"), Unit_Kind.Cqi)
	testing.expect_value(t, lookup_unit("CQMAX"), Unit_Kind.Cqmax)
	testing.expect_value(t, lookup_unit("Q"), Unit_Kind.Q)
	testing.expect_value(t, lookup_unit("IN"), Unit_Kind.In)

	testing.expect_value(t, lookup_unit("DEG"), Unit_Kind.Deg)
	testing.expect_value(t, unit_category(.Deg), Unit_Category.Angle)
	testing.expect_value(t, lookup_unit("Turn"), Unit_Kind.Turn)
	testing.expect_value(t, unit_category(.Turn), Unit_Category.Angle)

	testing.expect_value(t, lookup_unit("MS"), Unit_Kind.Ms)
	testing.expect_value(t, unit_category(.Ms), Unit_Category.Time)
	testing.expect_value(t, lookup_unit("S"), Unit_Kind.S)
	testing.expect_value(t, unit_category(.S), Unit_Category.Time)

	testing.expect_value(t, lookup_unit("kHz"), Unit_Kind.Khz)
	testing.expect_value(t, unit_category(.Khz), Unit_Category.Frequency)

	testing.expect_value(t, lookup_unit("DPPX"), Unit_Kind.Dppx)
	testing.expect_value(t, unit_category(.Dppx), Unit_Category.Resolution)
	testing.expect_value(t, lookup_unit("X"), Unit_Kind.X)
	testing.expect_value(t, unit_category(.X), Unit_Category.Resolution)

	testing.expect_value(t, lookup_unit("FR"), Unit_Kind.Fr)
	testing.expect_value(t, unit_category(.Fr), Unit_Category.Flex)

	testing.expect_value(t, lookup_unit(""), Unit_Kind.Unknown)
	testing.expect_value(t, lookup_unit("pxx"), Unit_Kind.Unknown)
	testing.expect_value(t, unit_category(.Unknown), Unit_Category.Unknown)

	// CSS-wide keywords including 2026 `revert-rule`.
	testing.expect_value(t, lookup_css_wide_keyword("initial"), Css_Wide_Keyword.Initial)
	testing.expect_value(t, lookup_css_wide_keyword("INHERIT"), Css_Wide_Keyword.Inherit)
	testing.expect_value(t, lookup_css_wide_keyword("UnSet"), Css_Wide_Keyword.Unset)
	testing.expect_value(t, lookup_css_wide_keyword("revert"), Css_Wide_Keyword.Revert)
	testing.expect_value(t, lookup_css_wide_keyword("Revert-Layer"), Css_Wide_Keyword.Revert_Layer)
	testing.expect_value(t, lookup_css_wide_keyword("REVERT-RULE"), Css_Wide_Keyword.Revert_Rule)
	testing.expect_value(t, lookup_css_wide_keyword("auto"), Css_Wide_Keyword.None)
	testing.expect_value(t, lookup_css_wide_keyword(""), Css_Wide_Keyword.None)
}

@(test)
test_pseudo_class_and_element_lookups :: proc(t: ^testing.T) {
	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	// Every entry in both pseudo tables round-trips cleanly.
	for entry in PSEUDO_CLASS_TABLE {
		info, ok := lookup_pseudo_class(entry.name)
		testing.expectf(t, ok, "lookup_pseudo_class failed for %q", entry.name)
		testing.expect_value(t, info.name, entry.name)
		testing.expect_value(t, info.arg_kind, entry.arg_kind)
		testing.expect_value(t, info.flags, entry.flags)
	}
	for entry in PSEUDO_ELEMENT_TABLE {
		info, ok := lookup_pseudo_element(entry.name)
		testing.expectf(t, ok, "lookup_pseudo_element failed for %q", entry.name)
		testing.expect_value(t, info.name, entry.name)
		testing.expect_value(t, info.arg_kind, entry.arg_kind)
		testing.expect_value(t, info.flags, entry.flags)
	}

	// Selectors L4 + 2023-2026 pseudo-class checks (case-insensitive).
	if info, ok := lookup_pseudo_class("IS"); ok {
		testing.expect_value(t, info.arg_kind, Pseudo_Arg_Kind.Selector_List)
		testing.expect(t, .Functional in info.flags)
	} else {
		testing.expect(t, false, "expected :is")
	}

	if info, ok := lookup_pseudo_class("WHERE"); ok {
		testing.expect_value(t, info.arg_kind, Pseudo_Arg_Kind.Selector_List)
		testing.expect(t, .Zero_Specificity in info.flags)
	} else {
		testing.expect(t, false, "expected :where")
	}

	if info, ok := lookup_pseudo_class("HAS"); ok {
		testing.expect_value(t, info.arg_kind, Pseudo_Arg_Kind.Relative_Selector_List)
	} else {
		testing.expect(t, false, "expected :has")
	}

	if info, ok := lookup_pseudo_class("Nth-Child"); ok {
		testing.expect_value(t, info.arg_kind, Pseudo_Arg_Kind.Nth_Of_Selector)
		testing.expect(t, .Allows_Of_Selector in info.flags)
	} else {
		testing.expect(t, false, "expected :nth-child")
	}

	if info, ok := lookup_pseudo_class("HEADING"); ok {
		testing.expect_value(t, info.arg_kind, Pseudo_Arg_Kind.Int_List)
		testing.expect(t, .Functional in info.flags && .Non_Functional in info.flags)
	} else {
		testing.expect(t, false, "expected :heading")
	}

	if info, ok := lookup_pseudo_class("Has-Slotted"); ok {
		testing.expect_value(t, info.arg_kind, Pseudo_Arg_Kind.None)
		testing.expect(t, .Non_Functional in info.flags)
	} else {
		testing.expect(t, false, "expected :has-slotted")
	}

	if info, ok := lookup_pseudo_class("Target-Current"); ok {
		testing.expect_value(t, info.arg_kind, Pseudo_Arg_Kind.None)
	} else {
		testing.expect(t, false, "expected :target-current")
	}

	if info, ok := lookup_pseudo_class("Active-View-Transition-Type"); ok {
		testing.expect_value(t, info.arg_kind, Pseudo_Arg_Kind.Value_List)
	} else {
		testing.expect(t, false, "expected :active-view-transition-type")
	}

	// Legacy single-colon pseudo-elements in pseudo-class table.
	for legacy in ([?]string{"before", "after", "first-line", "first-letter"}) {
		info, ok := lookup_pseudo_class(legacy)
		testing.expect(t, ok)
		testing.expect(t, .Legacy_Pseudo_Element in info.flags)
	}

	// 2025/2026 pseudo-element checks (case-insensitive).
	if info, ok := lookup_pseudo_element("Scroll-Button"); ok {
		testing.expect_value(t, info.arg_kind, Pseudo_Arg_Kind.Ident_Or_Wildcard)
		testing.expect(t, .Functional in info.flags && .Tree_Abiding in info.flags)
	} else {
		testing.expect(t, false, "expected ::scroll-button")
	}

	if info, ok := lookup_pseudo_element("PICKER"); ok {
		testing.expect_value(t, info.arg_kind, Pseudo_Arg_Kind.Ident)
		testing.expect(t, .Functional in info.flags)
	} else {
		testing.expect(t, false, "expected ::picker")
	}

	if info, ok := lookup_pseudo_element("View-Transition-Group-Children"); ok {
		testing.expect_value(t, info.arg_kind, Pseudo_Arg_Kind.View_Transition_Selector)
		testing.expect(t, .Functional in info.flags)
	} else {
		testing.expect(t, false, "expected ::view-transition-group-children")
	}

	if info, ok := lookup_pseudo_element("Scroll-Marker"); ok {
		testing.expect_value(t, info.arg_kind, Pseudo_Arg_Kind.None)
		testing.expect(t, .Tree_Abiding in info.flags)
	} else {
		testing.expect(t, false, "expected ::scroll-marker")
	}

	if info, ok := lookup_pseudo_element("Search-Text"); ok {
		testing.expect_value(t, info.arg_kind, Pseudo_Arg_Kind.None)
	} else {
		testing.expect(t, false, "expected ::search-text")
	}

	// Unknown / empty lookups.
	_, ok_pc_empty := lookup_pseudo_class("")
	testing.expect(t, !ok_pc_empty)
	_, ok_pc_unknown := lookup_pseudo_class("not-a-real-pseudo")
	testing.expect(t, !ok_pc_unknown)
	_, ok_pe_empty := lookup_pseudo_element("")
	testing.expect(t, !ok_pe_empty)
	_, ok_pe_unknown := lookup_pseudo_element("not-a-real-pseudo-el")
	testing.expect(t, !ok_pe_unknown)

	// ascii_ieq edge cases.
	testing.expect(t, ascii_ieq("", ""))
	testing.expect(t, ascii_ieq("Revert-Rule", "revert-rule"))
	testing.expect(t, !ascii_ieq("abc", "abcd"))
	testing.expect(t, !ascii_ieq("abc", "abd"))
}
