#+vet explicit-allocators
package css_ast

import sp "mimir:span"
import css_syntax "mimir_css:syntax"

// Selector combinator linking adjacent Compound_Selector items in a flat Complex_Selector chain.
Combinator :: enum u8 {
	None               = 0,
	Descendant         = 1, // whitespace
	Child              = 2, // >
	Next_Sibling       = 3, // +
	Subsequent_Sibling = 4, // ~
	Column             = 5, // ||
	Deep_Vue           = 6, // >>> / /deep/
}

// Compact metadata flags shared by selector AST nodes.
Selector_Flag :: enum u8 {
	Is_Relative = 0, // Leading combinator (e.g., `> .b`, `+ .c`)
	Has_Nesting = 1, // Contains `&`
	Has_Bogus   = 2, // Contains bogus error-recovery selector
	Escaped     = 3, // Name/identifier contains CSS backslash escapes
	Universal   = 4, // `*` in Type_Selector
	Has_Ns      = 5, // Namespace prefix present (`ns|name`, `|name`, `*|name`)
	Ns_Any      = 6, // Wildcard namespace `*|name`
}

Selector_Flags :: bit_set[Selector_Flag; u8]

// Flat, non-recursive combinator chain of compound selectors (Selectors L4/L5 + CSS Nesting).
// Relative selectors (`> .b`, `+ .c`) encode their leading combinator in `compounds[0].combinator_before`.
Complex_Selector :: struct {
	span:      sp.Span,
	id:        css_syntax.Node_Id,
	flags:     Selector_Flags,
	_pad:      [3]u8,
	compounds: []Compound_Selector,
}

// Single compound selector (optional Type_Selector followed by zero or more Sub_Selectors).
// Naturally represents chained pseudo-elements and state-on-pseudo-element
// (e.g., `::column::scroll-marker:target-current`, `::before::marker`, `::search-text:current`).
Compound_Selector :: struct {
	span:              sp.Span,
	id:                css_syntax.Node_Id,
	combinator_before: Combinator,
	flags:             Selector_Flags,
	_pad:              u16,
	type_sel:          ^Type_Selector,
	sub_selectors:     []Sub_Selector,
}

// Element or universal type selector with optional namespace prefix (`div`, `*`, `svg|a`, `*|*`, `|p`).
Type_Selector :: struct {
	span:      sp.Span,
	id:        css_syntax.Node_Id,
	flags:     Selector_Flags,
	_pad:      [3]u8,
	ns_span:   sp.Span,
	name_span: sp.Span,
	ns:        string,
	name:      string,
}

// ID selector `#ident`.
Id_Selector :: struct {
	span:      sp.Span,
	id:        css_syntax.Node_Id,
	flags:     Selector_Flags,
	_pad:      [3]u8,
	name_span: sp.Span,
	name:      string,
}

// Class selector `.ident`.
Class_Selector :: struct {
	span:      sp.Span,
	id:        css_syntax.Node_Id,
	flags:     Selector_Flags,
	_pad:      [3]u8,
	name_span: sp.Span,
	name:      string,
}

// CSS Nesting parent selector `&`.
Nesting_Selector :: struct {
	span: sp.Span,
	id:   css_syntax.Node_Id,
	_pad: u32,
}

// Attribute selector matcher operator.
Attr_Matcher :: enum u8 {
	None       = 0, // [attr]
	Exact      = 1, // =
	Includes   = 2, // ~=
	Dash_Match = 3, // |=
	Prefix     = 4, // ^=
	Suffix     = 5, // $=
	Substring  = 6, // *=
}

// Attribute selector case-sensitivity modifier.
Attr_Modifier :: enum u8 {
	None = 0,
	I    = 1, // case-insensitive (`i`)
	S    = 2, // case-sensitive (`s`)
}

// Attribute selector `[ns|name matcher value modifier]`.
Attr_Selector :: struct {
	span:       sp.Span,
	id:         css_syntax.Node_Id,
	matcher:    Attr_Matcher,
	modifier:   Attr_Modifier,
	flags:      Selector_Flags,
	_pad:       u8,
	ns_span:    sp.Span,
	name_span:  sp.Span,
	value_span: sp.Span,
	ns:         string,
	name:       string,
	value:      string,
}

// Flags for An+B microsyntax in Nth_Selector.
Nth_Flag :: enum u8 {
	Is_Odd  = 0,
	Is_Even = 1,
	Has_Of  = 2, // `:nth-child(2n+1 of .item)`
}

Nth_Flags :: bit_set[Nth_Flag; u8]

// Parsed An+B argument with optional Selectors L4 `of <selector-list>` clause.
Nth_Selector :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	flags:        Nth_Flags,
	_pad:         [3]u8,
	a:            i32,
	b:            i32,
	of_selectors: []Complex_Selector,
}

// AST storage form for functional pseudo-class and pseudo-element arguments.
Pseudo_Arg_Form :: enum u8 {
	None          = 0,
	Selector_List = 1, // :is(), :where(), :not(), :has(), :host(), ::slotted(), ::cue()
	Nth           = 2, // :nth-child(2n+1 of .item), :nth-of-type(), :nth-col()
	Values        = 3, // ::scroll-button(*), ::view-transition-group(*.card), ::picker(select), :heading(1, 2), :lang(), :dir(), :state(), :active-view-transition-type(), :global()/:local()
}

// Untagged payload union for Pseudo_Arg (zero heap containers).
Pseudo_Arg_Payload :: struct #raw_union {
	selectors: []Complex_Selector,
	nth:       ^Nth_Selector,
	values:    []Component_Value,
}

// Generalized argument record for functional pseudo-classes and pseudo-elements.
Pseudo_Arg :: struct {
	span:    sp.Span,
	form:    Pseudo_Arg_Form,
	grammar: css_syntax.Pseudo_Arg_Kind,
	_pad:    [6]u8,
	data:    Pseudo_Arg_Payload,
}

// Flags on Pseudo_Class_Selector and Pseudo_Element_Selector.
Pseudo_Flag :: enum u8 {
	Functional    = 0, // Has `(...)` argument list
	Escaped       = 1, // Name contains CSS escapes
	Legacy_Single = 2, // Single-colon legacy pseudo-element (:before, :after, :first-line, :first-letter)
}

Pseudo_Flags :: bit_set[Pseudo_Flag; u8]

// Pseudo-class selector `:name` or `:name(...)`.
Pseudo_Class_Selector :: struct {
	span:      sp.Span,
	id:        css_syntax.Node_Id,
	flags:     Pseudo_Flags,
	_pad:      [3]u8,
	name_span: sp.Span,
	name:      string,
	arg:       Pseudo_Arg,
}

// Pseudo-element selector `::name` or `::name(...)` (and single-colon legacy forms when `.Legacy_Single` is set).
Pseudo_Element_Selector :: struct {
	span:      sp.Span,
	id:        css_syntax.Node_Id,
	flags:     Pseudo_Flags,
	_pad:      [3]u8,
	name_span: sp.Span,
	name:      string,
	arg:       Pseudo_Arg,
}
