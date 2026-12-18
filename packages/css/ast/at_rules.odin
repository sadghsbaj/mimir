#+vet explicit-allocators
package css_ast

import sp "mimir:span"
import css_syntax "mimir_css:syntax"

// Shared metadata flags across at-rule AST nodes.
At_Rule_Flag :: enum u8 {
	Has_Block       = 0,
	Has_Semicolon   = 1,
	Name_Escaped    = 2,
	Vendor_Prefixed = 3,
	Has_Supports    = 4, // `@import ... supports(...)`
	Has_Media       = 5, // `@import ... <media-query>`
	Has_To_Limit    = 6, // `@scope (...) to (...)`
	Anonymous_Layer = 7, // `@layer { ... }` or `@import ... layer;`
}

At_Rule_Flags :: bit_set[At_Rule_Flag; u8]

// Logical combinator for structured `@supports` and `@container` condition trees.
Logical_Op :: enum u8 {
	And = 0,
	Or  = 1,
}

// Test function classification inside `@supports` conditions (including 2026 `at-rule()` and `named-feature()`).
Supports_Test_Kind :: enum u8 {
	General_Enclosed = 0,
	Selector         = 1, // `selector(...)`
	Font_Tech        = 2, // `font-tech(...)`
	Font_Format      = 3, // `font-format(...)`
	At_Rule          = 4, // `at-rule(@starting-style)`
	Named_Feature    = 5, // `named-feature(anchor-position-follows-transforms)`
}

// Query form inside `@container style(...)`.
Style_Query_Kind :: enum u8 {
	Decl    = 0, // `style(--theme: dark)`
	Range   = 1, // `style(--pad > 1em)`, `style(10px <= --gap <= 20px)`
	Boolean = 2, // `style(--active)`
}

// Dotted cascade layer name (e.g., `framework.theme.base`).
Layer_Name :: struct {
	span:  sp.Span,
	parts: []string,
}

// Named scroll/view timeline range keyword in `@keyframes` (including Chrome 147 `scroll`).
Keyframe_Range_Name :: enum u8 {
	None           = 0,
	Entry          = 1,
	Exit           = 2,
	Cover          = 3,
	Contain        = 4,
	Entry_Crossing = 5,
	Exit_Crossing  = 6,
	Scroll         = 7,
}

// Discriminant for a single `@keyframes` stop selector.
Keyframe_Selector_Kind :: enum u8 {
	Percentage  = 0,
	From        = 1,
	To          = 2,
	Named_Range = 3, // e.g., `entry 0%`, `scroll 50%`
	Bogus       = 4,
}

// Flat 24-byte `@keyframes` stop selector (`from`, `to`, `50%`, `entry 0%`, `scroll 50%`).
Keyframe_Selector :: struct {
	span:       sp.Span,
	kind:       Keyframe_Selector_Kind,
	range_name: Keyframe_Range_Name,
	_pad:       [6]u8,
	percentage: f64,
}

// Typed parameter with optional default value in CSS `@function --f(--x <length>: 1px)`.
Function_Param :: struct {
	span:          sp.Span,
	name_span:     sp.Span,
	name:          string,
	type_values:   []Component_Value,
	default_value: []Component_Value,
}

// =============================================================================
// Conditional / Grouping At-Rules (allow mixed nested rules + direct declarations)
// =============================================================================

Media_Rule :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	flags:        At_Rule_Flags,
	_pad:         [3]u8,
	prelude_span: sp.Span,
	block_span:   sp.Span,
	prelude:      []Component_Value,
	items:        []Block_Item,
}

Supports_Rule :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	flags:        At_Rule_Flags,
	_pad:         [3]u8,
	prelude_span: sp.Span,
	block_span:   sp.Span,
	prelude:      []Component_Value,
	condition:    Supports_Condition,
	items:        []Block_Item,
}

// `@container [ <container-name>? <container-query>? ] { ... }`.
// Supports 2026 name-only `@container sidebar {}`, `scroll-state(...)`, `anchored(...)`, and range `style(--x > 1em)`.
Container_Rule :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	flags:        At_Rule_Flags,
	_pad:         [3]u8,
	name_span:    sp.Span,
	prelude_span: sp.Span,
	block_span:   sp.Span,
	name:         string,
	query:        []Component_Value,
	condition:    Container_Condition,
	items:        []Block_Item,
}

// `@scope [(<scope-start>)]? [to (<scope-end>)]? { <block-contents> }`.
// Supports direct declarations inside `@scope { color: red; }`.
Scope_Rule :: struct {
	span:           sp.Span,
	id:             css_syntax.Node_Id,
	flags:          At_Rule_Flags,
	_pad:           [3]u8,
	prelude_span:   sp.Span,
	block_span:     sp.Span,
	from_selectors: []Complex_Selector,
	to_selectors:   []Complex_Selector,
	items:          []Block_Item,
}

Starting_Style_Rule :: struct {
	span:       sp.Span,
	id:         css_syntax.Node_Id,
	flags:      At_Rule_Flags,
	_pad:       [3]u8,
	block_span: sp.Span,
	items:      []Block_Item,
}

Layer_Block_Rule :: struct {
	span:       sp.Span,
	id:         css_syntax.Node_Id,
	flags:      At_Rule_Flags,
	_pad:       [3]u8,
	block_span: sp.Span,
	name:       Layer_Name,
	items:      []Block_Item,
}

Document_Rule :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	at_kind:      css_syntax.At_Rule_Kind, // .Document or .Moz_Document
	flags:        At_Rule_Flags,
	_pad:         u16,
	prelude_span: sp.Span,
	block_span:   sp.Span,
	prelude:      []Component_Value,
	items:        []Block_Item,
}

// =============================================================================
// Statement, Descriptor & Modern At-Rules
// =============================================================================

Layer_Statement_Rule :: struct {
	span:  sp.Span,
	id:    css_syntax.Node_Id,
	flags: At_Rule_Flags,
	_pad:  [3]u8,
	names: []Layer_Name,
}

Import_Rule :: struct {
	span:               sp.Span,
	id:                 css_syntax.Node_Id,
	flags:              At_Rule_Flags,
	has_layer:          bool,
	_pad:               u16,
	url_span:           sp.Span,
	layer_span:         sp.Span,
	url:                string,
	layer_name:         string,
	supports_condition: Supports_Condition,
	supports_values:    []Component_Value,
	media_values:       []Component_Value,
}

Namespace_Rule :: struct {
	span:        sp.Span,
	id:          css_syntax.Node_Id,
	flags:       At_Rule_Flags,
	_pad:        [3]u8,
	prefix_span: sp.Span,
	uri_span:    sp.Span,
	prefix:      string,
	uri:         string,
}

Charset_Rule :: struct {
	span:          sp.Span,
	id:            css_syntax.Node_Id,
	flags:         At_Rule_Flags,
	_pad:          [3]u8,
	encoding_span: sp.Span,
	encoding:      string,
}

Custom_Media_Rule :: struct {
	span:          sp.Span,
	id:            css_syntax.Node_Id,
	flags:         At_Rule_Flags,
	is_bool_value: bool,
	bool_value:    bool,
	_pad:          u8,
	name_span:     sp.Span,
	name:          string,
	query:         []Component_Value,
}

Keyframes_Rule :: struct {
	span:       sp.Span,
	id:         css_syntax.Node_Id,
	at_kind:    css_syntax.At_Rule_Kind, // .Keyframes, .Webkit_Keyframes, .Moz_Keyframes, .O_Keyframes
	flags:      At_Rule_Flags,
	_pad:       u16,
	name_span:  sp.Span,
	block_span: sp.Span,
	name:       string,
	blocks:     []Keyframe_Block,
}

Keyframe_Block :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	flags:        At_Rule_Flags,
	_pad:         [3]u8,
	block_span:   sp.Span,
	selectors:    []Keyframe_Selector,
	declarations: []^Declaration,
}

Property_Rule :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	flags:        At_Rule_Flags,
	_pad:         [3]u8,
	name_span:    sp.Span,
	block_span:   sp.Span,
	name:         string,
	declarations: []^Declaration,
}

Position_Try_Rule :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	flags:        At_Rule_Flags,
	_pad:         [3]u8,
	name_span:    sp.Span,
	block_span:   sp.Span,
	name:         string,
	declarations: []^Declaration,
}

View_Transition_Rule :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	flags:        At_Rule_Flags,
	_pad:         [3]u8,
	block_span:   sp.Span,
	declarations: []^Declaration,
}

Font_Face_Rule :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	flags:        At_Rule_Flags,
	_pad:         [3]u8,
	block_span:   sp.Span,
	declarations: []^Declaration,
}

Counter_Style_Rule :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	flags:        At_Rule_Flags,
	_pad:         [3]u8,
	name_span:    sp.Span,
	block_span:   sp.Span,
	name:         string,
	declarations: []^Declaration,
}

Color_Profile_Rule :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	flags:        At_Rule_Flags,
	_pad:         [3]u8,
	name_span:    sp.Span,
	block_span:   sp.Span,
	name:         string,
	declarations: []^Declaration,
}

Font_Palette_Values_Rule :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	flags:        At_Rule_Flags,
	_pad:         [3]u8,
	name_span:    sp.Span,
	block_span:   sp.Span,
	name:         string,
	declarations: []^Declaration,
}

Font_Feature_Values_Rule :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	flags:        At_Rule_Flags,
	_pad:         [3]u8,
	prelude_span: sp.Span,
	block_span:   sp.Span,
	families:     []Component_Value,
	items:        []Block_Item,
}

// Nested feature block inside `@font-feature-values` (`@stylistic`, `@styleset`, `@swash`, etc.).
Font_Feature_Block_Rule :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	feature_kind: css_syntax.At_Rule_Kind,
	flags:        At_Rule_Flags,
	_pad:         u16,
	name_span:    sp.Span,
	block_span:   sp.Span,
	name:         string,
	declarations: []^Declaration,
}

// `@page <page-selector-list>? { <declarations + Page_Margin_Rule items> }`.
Page_Rule :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	flags:        At_Rule_Flags,
	_pad:         [3]u8,
	prelude_span: sp.Span,
	block_span:   sp.Span,
	prelude:      []Component_Value,
	items:        []Block_Item,
}

// One of the 16 `@page` margin box at-rules (`@top-left-corner` .. `@right-bottom`).
Page_Margin_Rule :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	margin_kind:  css_syntax.At_Rule_Kind,
	flags:        At_Rule_Flags,
	_pad:         u16,
	name_span:    sp.Span,
	block_span:   sp.Span,
	name:         string,
	declarations: []^Declaration,
}

Viewport_Rule :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	at_kind:      css_syntax.At_Rule_Kind, // .Viewport or .Ms_Viewport
	flags:        At_Rule_Flags,
	_pad:         u16,
	block_span:   sp.Span,
	declarations: []^Declaration,
}

// 2025/2026 CSS Custom Function:
// `@function --name( [--p <css-type>? [: <default>]?]#? ) [returns <css-type>]? { <declaration-rule-list> }`.
Function_Rule :: struct {
	span:        sp.Span,
	id:          css_syntax.Node_Id,
	flags:       At_Rule_Flags,
	_pad:        [3]u8,
	name_span:   sp.Span,
	block_span:  sp.Span,
	name:        string,
	params:      []Function_Param,
	return_type: []Component_Value,
	items:       []Block_Item,
}

// CSS Modules `@value` rule (`.Css_Modules` dialect).
Css_Module_Value_Rule :: struct {
	span:    sp.Span,
	id:      css_syntax.Node_Id,
	flags:   At_Rule_Flags,
	_pad:    [3]u8,
	prelude: []Component_Value,
}

// Tailwind v4 dialect at-rule (`@theme`, `@utility`, `@variant`, `@custom-variant`, `@apply`, `@source`, `@reference`, `@config`, `@plugin`, `@slot`).
Tailwind_At_Rule :: struct {
	span:       sp.Span,
	id:         css_syntax.Node_Id,
	kind:       css_syntax.At_Rule_Kind,
	flags:      At_Rule_Flags,
	has_block:  bool,
	_pad:       u8,
	name_span:  sp.Span,
	block_span: sp.Span,
	name:       string,
	prelude:    []Component_Value,
	items:      []Block_Item,
}

// Generic forward-compatible unknown or draft at-rule preserving prelude, structured items, and raw block tokens.
Unknown_At_Rule :: struct {
	span:       sp.Span,
	id:         css_syntax.Node_Id,
	flags:      At_Rule_Flags,
	has_block:  bool,
	_pad:       u16,
	name_span:  sp.Span,
	block_span: sp.Span,
	name:       string,
	prelude:    []Component_Value,
	items:      []Block_Item,
	raw_block:  []Component_Value,
}

// =============================================================================
// Structured `@supports` & `@container` Condition AST Nodes
// =============================================================================

Supports_Not :: struct {
	span:  sp.Span,
	id:    css_syntax.Node_Id,
	_pad:  u32,
	inner: Supports_Condition,
}

Supports_Binary :: struct {
	span:  sp.Span,
	id:    css_syntax.Node_Id,
	op:    Logical_Op,
	_pad:  [3]u8,
	left:  Supports_Condition,
	right: Supports_Condition,
}

Supports_Decl :: struct {
	span: sp.Span,
	id:   css_syntax.Node_Id,
	_pad: u32,
	decl: ^Declaration,
}

// Dedicated AST node for `@supports` test functions:
// `selector(...)`, `font-tech(...)`, `font-format(...)`, `at-rule(@...)`, `named-feature(...)`, and general-enclosed.
Supports_Feature_Test :: struct {
	span:      sp.Span,
	id:        css_syntax.Node_Id,
	kind:      Supports_Test_Kind,
	_pad:      [3]u8,
	name_span: sp.Span,
	name:      string,
	selector:  ^Complex_Selector, // populated when kind == .Selector
	values:    []Component_Value,
}

Container_Not :: struct {
	span:  sp.Span,
	id:    css_syntax.Node_Id,
	_pad:  u32,
	inner: Container_Condition,
}

Container_Binary :: struct {
	span:  sp.Span,
	id:    css_syntax.Node_Id,
	op:    Logical_Op,
	_pad:  [3]u8,
	left:  Container_Condition,
	right: Container_Condition,
}

// Size container feature query (e.g., `(inline-size >= 30cqi)`, `(width > 400px)`).
Container_Size_Query :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	flags:        At_Rule_Flags,
	_pad:         [3]u8,
	feature_span: sp.Span,
	feature:      string,
	values:       []Component_Value,
}

// Container `style(...)` query supporting declaration (`--theme: dark`), 2025 range (`--pad > 1em`), and boolean (`--active`).
Container_Style_Query :: struct {
	span:   sp.Span,
	id:     css_syntax.Node_Id,
	kind:   Style_Query_Kind,
	_pad:   [3]u8,
	decl:   ^Declaration, // populated when kind == .Decl
	values: []Component_Value,
}

// Dedicated AST node for 2025/2026 `@container scroll-state(...)` (`stuck`, `snapped`, `scrollable`, `scrolled`).
Container_Scroll_State_Query :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	flags:        At_Rule_Flags,
	_pad:         [3]u8,
	feature_span: sp.Span,
	feature:      string,
	values:       []Component_Value,
}

// Dedicated AST node for 2025/2026 `@container anchored(...)` (e.g., `anchored(fallback: flip-block)`).
Container_Anchored_Query :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	flags:        At_Rule_Flags,
	_pad:         [3]u8,
	feature_span: sp.Span,
	feature:      string,
	values:       []Component_Value,
}
