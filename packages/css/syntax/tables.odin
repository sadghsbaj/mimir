#+vet explicit-allocators
package css_syntax

// --- Zero-allocation ASCII case-insensitive helpers ---

// Lowercase an ASCII uppercase byte ('A'..'Z'); leave all other bytes unchanged.
@(require_results)
ascii_to_lower :: #force_inline proc "contextless" (b: u8) -> u8 {
	if b >= 'A' && b <= 'Z' {
		return b + ('a' - 'A')
	}
	return b
}

// Zero-allocation ASCII case-insensitive string equality.
@(require_results)
ascii_ieq :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if ascii_to_lower(a[i]) != ascii_to_lower(b[i]) {
			return false
		}
	}
	return true
}

// Compare input (folded to ASCII lowercase) against a pre-lowercased table key: -1, 0, or 1.
@(private = "file", require_results)
ascii_icmp_lower_key :: proc "contextless" (input, lower_key: string) -> int {
	n := min(len(input), len(lower_key))
	for i in 0 ..< n {
		a := ascii_to_lower(input[i])
		b := lower_key[i]
		if a != b {
			return -1 if a < b else 1
		}
	}
	if len(input) != len(lower_key) {
		return -1 if len(input) < len(lower_key) else 1
	}
	return 0
}

// --- At-rule classification ---

// Recognized CSS at-rules covering CSS3, 2023-2026 specs, @page margin boxes, CSS Modules, and Tailwind v4.
At_Rule_Kind :: enum u8 {
	Unknown = 0,

	// Core & modern standard at-rules
	Charset,
	Import,
	Namespace,
	Media,
	Supports,
	Document,
	Moz_Document,
	Page,
	Font_Face,
	Keyframes,
	Webkit_Keyframes,
	Moz_Keyframes,
	Ms_Keyframes,
	O_Keyframes,
	Counter_Style,
	Font_Feature_Values,
	Font_Palette_Values,
	Color_Profile,
	Viewport,
	Ms_Viewport,
	Property,
	Layer,
	Container,
	Scope,
	Starting_Style,
	Position_Try,
	View_Transition,
	Function,
	Custom_Media,
	Nest,
	Value,
	Mixin,
	When,
	Else,

	// @page margin box at-rules (contiguous: Top_Left_Corner..=Right_Bottom)
	Top_Left_Corner,
	Top_Left,
	Top_Center,
	Top_Right,
	Top_Right_Corner,
	Bottom_Left_Corner,
	Bottom_Left,
	Bottom_Center,
	Bottom_Right,
	Bottom_Right_Corner,
	Left_Top,
	Left_Middle,
	Left_Bottom,
	Right_Top,
	Right_Middle,
	Right_Bottom,

	// @font-feature-values nested feature block at-rules
	Stylistic,
	Historical_Forms,
	Styleset,
	Character_Variant,
	Swash,
	Ornaments,
	Annotation,

	// Tailwind v4 at-rules (contiguous: Theme..=Slot)
	Theme,
	Utility,
	Variant,
	Custom_Variant,
	Apply,
	Source,
	Reference,
	Config,
	Plugin,
	Slot,
}

#assert(size_of(At_Rule_Kind) == 1)
#assert(int(At_Rule_Kind.Right_Bottom) - int(At_Rule_Kind.Top_Left_Corner) + 1 == 16)
#assert(int(At_Rule_Kind.Slot) - int(At_Rule_Kind.Theme) + 1 == 10)

@(private = "file")
At_Rule_Entry :: struct {
	name: string,
	kind: At_Rule_Kind,
}

// Sorted strictly ascending by lowercase ASCII name for binary search.
@(rodata)
AT_RULE_TABLE := [?]At_Rule_Entry{
	{"-moz-document", .Moz_Document},
	{"-moz-keyframes", .Moz_Keyframes},
	{"-ms-keyframes", .Ms_Keyframes},
	{"-ms-viewport", .Ms_Viewport},
	{"-o-keyframes", .O_Keyframes},
	{"-webkit-keyframes", .Webkit_Keyframes},
	{"annotation", .Annotation},
	{"apply", .Apply},
	{"bottom-center", .Bottom_Center},
	{"bottom-left", .Bottom_Left},
	{"bottom-left-corner", .Bottom_Left_Corner},
	{"bottom-right", .Bottom_Right},
	{"bottom-right-corner", .Bottom_Right_Corner},
	{"character-variant", .Character_Variant},
	{"charset", .Charset},
	{"color-profile", .Color_Profile},
	{"config", .Config},
	{"container", .Container},
	{"counter-style", .Counter_Style},
	{"custom-media", .Custom_Media},
	{"custom-variant", .Custom_Variant},
	{"document", .Document},
	{"else", .Else},
	{"font-face", .Font_Face},
	{"font-feature-values", .Font_Feature_Values},
	{"font-palette-values", .Font_Palette_Values},
	{"function", .Function},
	{"historical-forms", .Historical_Forms},
	{"import", .Import},
	{"keyframes", .Keyframes},
	{"layer", .Layer},
	{"left-bottom", .Left_Bottom},
	{"left-middle", .Left_Middle},
	{"left-top", .Left_Top},
	{"media", .Media},
	{"mixin", .Mixin},
	{"namespace", .Namespace},
	{"nest", .Nest},
	{"ornaments", .Ornaments},
	{"page", .Page},
	{"plugin", .Plugin},
	{"position-try", .Position_Try},
	{"property", .Property},
	{"reference", .Reference},
	{"right-bottom", .Right_Bottom},
	{"right-middle", .Right_Middle},
	{"right-top", .Right_Top},
	{"scope", .Scope},
	{"slot", .Slot},
	{"source", .Source},
	{"starting-style", .Starting_Style},
	{"styleset", .Styleset},
	{"stylistic", .Stylistic},
	{"supports", .Supports},
	{"swash", .Swash},
	{"theme", .Theme},
	{"top-center", .Top_Center},
	{"top-left", .Top_Left},
	{"top-left-corner", .Top_Left_Corner},
	{"top-right", .Top_Right},
	{"top-right-corner", .Top_Right_Corner},
	{"utility", .Utility},
	{"value", .Value},
	{"variant", .Variant},
	{"view-transition", .View_Transition},
	{"viewport", .Viewport},
	{"when", .When},
}

// Look up a CSS at-rule kind by name (without leading '@'), ASCII case-insensitive.
@(require_results)
lookup_at_rule :: proc "contextless" (name: string) -> At_Rule_Kind {
	if len(name) == 0 {
		return .Unknown
	}
	lo := 0
	hi := len(AT_RULE_TABLE)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		cmp := ascii_icmp_lower_key(name, AT_RULE_TABLE[mid].name)
		if cmp == 0 {
			return AT_RULE_TABLE[mid].kind
		}
		if cmp < 0 {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return .Unknown
}

// Return true iff k is a conditional group at-rule (@media, @supports, @container, @starting-style, @document, @when/@else).
@(require_results)
at_rule_is_conditional :: #force_inline proc "contextless" (k: At_Rule_Kind) -> bool {
	#partial switch k {
	case .Media,
	     .Supports,
	     .Container,
	     .Document,
	     .Moz_Document,
	     .Starting_Style,
	     .When,
	     .Else:
		return true
	}
	return false
}

// Return true iff k is a Tailwind v4 dialect at-rule.
@(require_results)
at_rule_is_tailwind :: #force_inline proc "contextless" (k: At_Rule_Kind) -> bool {
	return k >= .Theme && k <= .Slot
}

// Return true iff k is `@keyframes` or a vendor-prefixed keyframes at-rule.
@(require_results)
at_rule_is_keyframes :: #force_inline proc "contextless" (k: At_Rule_Kind) -> bool {
	return k >= .Keyframes && k <= .O_Keyframes
}

// Return true iff k is one of the 16 `@page` margin box at-rules.
@(require_results)
at_rule_is_page_margin :: #force_inline proc "contextless" (k: At_Rule_Kind) -> bool {
	return k >= .Top_Left_Corner && k <= .Right_Bottom
}

// Return true iff k is valid directly nested inside a CSS style rule (CSS Nesting + Tailwind/Mixin extensions).
@(require_results)
at_rule_allowed_in_style_rule :: #force_inline proc "contextless" (k: At_Rule_Kind) -> bool {
	if at_rule_is_conditional(k) {
		return true
	}
	#partial switch k {
	case .Scope, .Layer, .Nest, .Apply, .Variant, .Slot:
		return true
	}
	return false
}

// --- Dimension unit classification (CSS Values & Units Level 4) ---

// High-level dimension category for a CSS unit.
Unit_Category :: enum u8 {
	Unknown    = 0,
	Length     = 1,
	Angle      = 2,
	Time       = 3,
	Frequency  = 4,
	Resolution = 5,
	Flex       = 6,
}

#assert(size_of(Unit_Category) == 1)

// Recognized CSS Values & Units Level 4 dimension units.
Unit_Kind :: enum u8 {
	Unknown = 0,

	// Font-relative lengths
	Em,
	Rem,
	Ex,
	Rex,
	Cap,
	Rcap,
	Ch,
	Rch,
	Ic,
	Ric,
	Lh,
	Rlh,

	// Viewport-percentage lengths (default, small, large, dynamic)
	Vw,
	Vh,
	Vi,
	Vb,
	Vmin,
	Vmax,
	Svw,
	Svh,
	Svi,
	Svb,
	Svmin,
	Svmax,
	Lvw,
	Lvh,
	Lvi,
	Lvb,
	Lvmin,
	Lvmax,
	Dvw,
	Dvh,
	Dvi,
	Dvb,
	Dvmin,
	Dvmax,

	// Container query lengths
	Cqw,
	Cqh,
	Cqi,
	Cqb,
	Cqmin,
	Cqmax,

	// Absolute lengths
	Px,
	Cm,
	Mm,
	Q,
	In,
	Pc,
	Pt,

	// Angles
	Deg,
	Grad,
	Rad,
	Turn,

	// Times
	S,
	Ms,

	// Frequencies
	Hz,
	Khz,

	// Resolutions
	Dpi,
	Dpcm,
	Dppx,
	X,

	// Flexible grid length
	Fr,
}

#assert(size_of(Unit_Kind) == 1)

@(rodata)
UNIT_CATEGORY_MAP := [Unit_Kind]Unit_Category{
	.Unknown = .Unknown,
	.Em      = .Length,
	.Rem     = .Length,
	.Ex      = .Length,
	.Rex     = .Length,
	.Cap     = .Length,
	.Rcap    = .Length,
	.Ch      = .Length,
	.Rch     = .Length,
	.Ic      = .Length,
	.Ric     = .Length,
	.Lh      = .Length,
	.Rlh     = .Length,
	.Vw      = .Length,
	.Vh      = .Length,
	.Vi      = .Length,
	.Vb      = .Length,
	.Vmin    = .Length,
	.Vmax    = .Length,
	.Svw     = .Length,
	.Svh     = .Length,
	.Svi     = .Length,
	.Svb     = .Length,
	.Svmin   = .Length,
	.Svmax   = .Length,
	.Lvw     = .Length,
	.Lvh     = .Length,
	.Lvi     = .Length,
	.Lvb     = .Length,
	.Lvmin   = .Length,
	.Lvmax   = .Length,
	.Dvw     = .Length,
	.Dvh     = .Length,
	.Dvi     = .Length,
	.Dvb     = .Length,
	.Dvmin   = .Length,
	.Dvmax   = .Length,
	.Cqw     = .Length,
	.Cqh     = .Length,
	.Cqi     = .Length,
	.Cqb     = .Length,
	.Cqmin   = .Length,
	.Cqmax   = .Length,
	.Px      = .Length,
	.Cm      = .Length,
	.Mm      = .Length,
	.Q       = .Length,
	.In      = .Length,
	.Pc      = .Length,
	.Pt      = .Length,
	.Deg     = .Angle,
	.Grad    = .Angle,
	.Rad     = .Angle,
	.Turn    = .Angle,
	.S       = .Time,
	.Ms      = .Time,
	.Hz      = .Frequency,
	.Khz     = .Frequency,
	.Dpi     = .Resolution,
	.Dpcm    = .Resolution,
	.Dppx    = .Resolution,
	.X       = .Resolution,
	.Fr      = .Flex,
}

@(private = "file")
Unit_Entry :: struct {
	name: string,
	kind: Unit_Kind,
}

// Sorted strictly ascending by lowercase ASCII name for binary search.
@(rodata)
UNIT_TABLE := [?]Unit_Entry{
	{"cap", .Cap},
	{"ch", .Ch},
	{"cm", .Cm},
	{"cqb", .Cqb},
	{"cqh", .Cqh},
	{"cqi", .Cqi},
	{"cqmax", .Cqmax},
	{"cqmin", .Cqmin},
	{"cqw", .Cqw},
	{"deg", .Deg},
	{"dpcm", .Dpcm},
	{"dpi", .Dpi},
	{"dppx", .Dppx},
	{"dvb", .Dvb},
	{"dvh", .Dvh},
	{"dvi", .Dvi},
	{"dvmax", .Dvmax},
	{"dvmin", .Dvmin},
	{"dvw", .Dvw},
	{"em", .Em},
	{"ex", .Ex},
	{"fr", .Fr},
	{"grad", .Grad},
	{"hz", .Hz},
	{"ic", .Ic},
	{"in", .In},
	{"khz", .Khz},
	{"lh", .Lh},
	{"lvb", .Lvb},
	{"lvh", .Lvh},
	{"lvi", .Lvi},
	{"lvmax", .Lvmax},
	{"lvmin", .Lvmin},
	{"lvw", .Lvw},
	{"mm", .Mm},
	{"ms", .Ms},
	{"pc", .Pc},
	{"pt", .Pt},
	{"px", .Px},
	{"q", .Q},
	{"rad", .Rad},
	{"rcap", .Rcap},
	{"rch", .Rch},
	{"rem", .Rem},
	{"rex", .Rex},
	{"ric", .Ric},
	{"rlh", .Rlh},
	{"s", .S},
	{"svb", .Svb},
	{"svh", .Svh},
	{"svi", .Svi},
	{"svmax", .Svmax},
	{"svmin", .Svmin},
	{"svw", .Svw},
	{"turn", .Turn},
	{"vb", .Vb},
	{"vh", .Vh},
	{"vi", .Vi},
	{"vmax", .Vmax},
	{"vmin", .Vmin},
	{"vw", .Vw},
	{"x", .X},
}

// Look up a CSS dimension unit by name (ASCII case-insensitive).
@(require_results)
lookup_unit :: proc "contextless" (name: string) -> Unit_Kind {
	if len(name) == 0 || len(name) > 5 {
		return .Unknown
	}
	lo := 0
	hi := len(UNIT_TABLE)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		cmp := ascii_icmp_lower_key(name, UNIT_TABLE[mid].name)
		if cmp == 0 {
			return UNIT_TABLE[mid].kind
		}
		if cmp < 0 {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return .Unknown
}

// Return the Unit_Category for a Unit_Kind.
@(require_results)
unit_category :: #force_inline proc "contextless" (kind: Unit_Kind) -> Unit_Category {
	return UNIT_CATEGORY_MAP[kind]
}

// --- CSS-wide property value keywords (including CSS Cascade 5 `revert-rule`) ---

Css_Wide_Keyword :: enum u8 {
	None         = 0,
	Initial      = 1,
	Inherit      = 2,
	Unset        = 3,
	Revert       = 4,
	Revert_Layer = 5,
	Revert_Rule  = 6,
}

#assert(size_of(Css_Wide_Keyword) == 1)

@(private = "file")
Css_Wide_Entry :: struct {
	name: string,
	kind: Css_Wide_Keyword,
}

// Sorted strictly ascending by lowercase ASCII name for binary search.
@(rodata)
CSS_WIDE_KEYWORD_TABLE := [?]Css_Wide_Entry{
	{"inherit", .Inherit},
	{"initial", .Initial},
	{"revert", .Revert},
	{"revert-layer", .Revert_Layer},
	{"revert-rule", .Revert_Rule},
	{"unset", .Unset},
}

// Look up a CSS-wide keyword by name (ASCII case-insensitive).
@(require_results)
lookup_css_wide_keyword :: proc "contextless" (name: string) -> Css_Wide_Keyword {
	if len(name) < 5 || len(name) > 12 {
		return .None
	}
	lo := 0
	hi := len(CSS_WIDE_KEYWORD_TABLE)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		cmp := ascii_icmp_lower_key(name, CSS_WIDE_KEYWORD_TABLE[mid].name)
		if cmp == 0 {
			return CSS_WIDE_KEYWORD_TABLE[mid].kind
		}
		if cmp < 0 {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return .None
}

// --- Pseudo-class & pseudo-element tables (Selectors L4/L5 + 2023-2026 + dialects) ---

// Argument grammar accepted inside functional pseudo-classes and pseudo-elements.
Pseudo_Arg_Kind :: enum u8 {
	None                     = 0,
	Selector_List            = 1,  // :is(), :where(), :not()
	Relative_Selector_List   = 2,  // :has()
	Compound_Selector        = 3,  // :host(), :host-context(), ::slotted()
	Compound_Selector_List   = 4,  // ::cue(), ::cue-region()
	Nth_Of_Selector          = 5,  // :nth-child(An+B [of S]), :nth-of-type(An+B), :nth-col(An+B)
	Ident                    = 6,  // :dir(), :state(), ::highlight(), ::picker()
	Ident_Or_Wildcard        = 7,  // ::scroll-button(* | <ident>)
	View_Transition_Selector = 8,  // ::view-transition-group(*.card), ::view-transition-group-children(cards)
	Int_List                 = 9,  // :heading(1, 2)
	Value_List               = 10, // :lang(), :active-view-transition-type(), ::part()
	Css_Modules_Scope        = 11, // :local(), :global(), :deep(), :slotted(), ::v-deep()
}

#assert(size_of(Pseudo_Arg_Kind) == 1)

// Behavioral flags for a recognized CSS pseudo-class.
Pseudo_Class_Flag :: enum u8 {
	Functional            = 0, // Accepts `(...)` argument form
	Non_Functional        = 1, // Accepts bare `:name` form
	Legacy_Pseudo_Element = 2, // Single-colon legacy alias (:before, :after, :first-line, :first-letter)
	Zero_Specificity      = 3, // Contributes (0, 0, 0) specificity (:where)
	Dialect_Extension     = 4, // CSS Modules / Vue / Svelte scoping pseudo-class
	Allows_Of_Selector    = 5, // Accepts `of <selector-list>` clause (:nth-child, :nth-last-child)
}

Pseudo_Class_Flags :: bit_set[Pseudo_Class_Flag; u8]
#assert(size_of(Pseudo_Class_Flags) == 1 && align_of(Pseudo_Class_Flags) == 1)

// Metadata record for a recognized pseudo-class.
Pseudo_Class_Info :: struct {
	name:     string,
	arg_kind: Pseudo_Arg_Kind,
	flags:    Pseudo_Class_Flags,
}

// Behavioral flags for a recognized CSS pseudo-element.
Pseudo_Element_Flag :: enum u8 {
	Functional        = 0, // Accepts `(...)` argument form
	Non_Functional    = 1, // Accepts bare `::name` form
	Legacy_Single     = 2, // Also valid with single colon (:before, :after, :first-line, :first-letter)
	Tree_Abiding      = 3, // Supports chained pseudo-elements / state pseudo-classes
	Dialect_Extension = 4, // Framework extension (::v-deep, ::v-slotted, ::v-global)
}

Pseudo_Element_Flags :: bit_set[Pseudo_Element_Flag; u8]
#assert(size_of(Pseudo_Element_Flags) == 1 && align_of(Pseudo_Element_Flags) == 1)

// Metadata record for a recognized pseudo-element.
Pseudo_Element_Info :: struct {
	name:     string,
	arg_kind: Pseudo_Arg_Kind,
	flags:    Pseudo_Element_Flags,
}

// Sorted strictly ascending by lowercase ASCII name for binary search.
@(rodata)
PSEUDO_CLASS_TABLE := [?]Pseudo_Class_Info{
	{"-moz-any", .Selector_List, {.Functional}},
	{"-webkit-any", .Selector_List, {.Functional}},
	{"active", .None, {.Non_Functional}},
	{"active-view-transition", .None, {.Non_Functional}},
	{"active-view-transition-type", .Value_List, {.Functional}},
	{"after", .None, {.Non_Functional, .Legacy_Pseudo_Element}},
	{"any-link", .None, {.Non_Functional}},
	{"autofill", .None, {.Non_Functional}},
	{"before", .None, {.Non_Functional, .Legacy_Pseudo_Element}},
	{"blank", .None, {.Non_Functional}},
	{"buffering", .None, {.Non_Functional}},
	{"checked", .None, {.Non_Functional}},
	{"closed", .None, {.Non_Functional}},
	{"current", .Selector_List, {.Functional, .Non_Functional}},
	{"deep", .Css_Modules_Scope, {.Functional, .Dialect_Extension}},
	{"default", .None, {.Non_Functional}},
	{"defined", .None, {.Non_Functional}},
	{"dir", .Ident, {.Functional}},
	{"disabled", .None, {.Non_Functional}},
	{"empty", .None, {.Non_Functional}},
	{"enabled", .None, {.Non_Functional}},
	{"first", .None, {.Non_Functional}},
	{"first-child", .None, {.Non_Functional}},
	{"first-letter", .None, {.Non_Functional, .Legacy_Pseudo_Element}},
	{"first-line", .None, {.Non_Functional, .Legacy_Pseudo_Element}},
	{"first-of-type", .None, {.Non_Functional}},
	{"focus", .None, {.Non_Functional}},
	{"focus-visible", .None, {.Non_Functional}},
	{"focus-within", .None, {.Non_Functional}},
	{"fullscreen", .None, {.Non_Functional}},
	{"future", .None, {.Non_Functional}},
	{"global", .Css_Modules_Scope, {.Functional, .Non_Functional, .Dialect_Extension}},
	{"has", .Relative_Selector_List, {.Functional}},
	{"has-slotted", .None, {.Non_Functional}},
	{"heading", .Int_List, {.Functional, .Non_Functional}},
	{"host", .Compound_Selector, {.Functional, .Non_Functional}},
	{"host-context", .Compound_Selector, {.Functional}},
	{"hover", .None, {.Non_Functional}},
	{"in-range", .None, {.Non_Functional}},
	{"indeterminate", .None, {.Non_Functional}},
	{"interest-source", .None, {.Non_Functional}},
	{"interest-target", .None, {.Non_Functional}},
	{"invalid", .None, {.Non_Functional}},
	{"is", .Selector_List, {.Functional}},
	{"lang", .Value_List, {.Functional}},
	{"last-child", .None, {.Non_Functional}},
	{"last-of-type", .None, {.Non_Functional}},
	{"left", .None, {.Non_Functional}},
	{"link", .None, {.Non_Functional}},
	{"local", .Css_Modules_Scope, {.Functional, .Non_Functional, .Dialect_Extension}},
	{"local-link", .None, {.Non_Functional}},
	{"matches", .Selector_List, {.Functional}},
	{"modal", .None, {.Non_Functional}},
	{"muted", .None, {.Non_Functional}},
	{"navigation-source", .None, {.Non_Functional}},
	{"not", .Selector_List, {.Functional}},
	{"nth-child", .Nth_Of_Selector, {.Functional, .Allows_Of_Selector}},
	{"nth-col", .Nth_Of_Selector, {.Functional}},
	{"nth-last-child", .Nth_Of_Selector, {.Functional, .Allows_Of_Selector}},
	{"nth-last-col", .Nth_Of_Selector, {.Functional}},
	{"nth-last-of-type", .Nth_Of_Selector, {.Functional}},
	{"nth-of-type", .Nth_Of_Selector, {.Functional}},
	{"only-child", .None, {.Non_Functional}},
	{"only-of-type", .None, {.Non_Functional}},
	{"open", .None, {.Non_Functional}},
	{"optional", .None, {.Non_Functional}},
	{"out-of-range", .None, {.Non_Functional}},
	{"past", .None, {.Non_Functional}},
	{"paused", .None, {.Non_Functional}},
	{"picture-in-picture", .None, {.Non_Functional}},
	{"placeholder-shown", .None, {.Non_Functional}},
	{"playing", .None, {.Non_Functional}},
	{"popover-open", .None, {.Non_Functional}},
	{"read-only", .None, {.Non_Functional}},
	{"read-write", .None, {.Non_Functional}},
	{"required", .None, {.Non_Functional}},
	{"right", .None, {.Non_Functional}},
	{"root", .None, {.Non_Functional}},
	{"scope", .None, {.Non_Functional}},
	{"seeking", .None, {.Non_Functional}},
	{"slotted", .Css_Modules_Scope, {.Functional, .Dialect_Extension}},
	{"stalled", .None, {.Non_Functional}},
	{"state", .Ident, {.Functional}},
	{"target", .None, {.Non_Functional}},
	{"target-after", .None, {.Non_Functional}},
	{"target-before", .None, {.Non_Functional}},
	{"target-current", .None, {.Non_Functional}},
	{"target-within", .None, {.Non_Functional}},
	{"user-invalid", .None, {.Non_Functional}},
	{"user-valid", .None, {.Non_Functional}},
	{"valid", .None, {.Non_Functional}},
	{"visited", .None, {.Non_Functional}},
	{"volume-locked", .None, {.Non_Functional}},
	{"where", .Selector_List, {.Functional, .Zero_Specificity}},
}

// Sorted strictly ascending by lowercase ASCII name for binary search.
@(rodata)
PSEUDO_ELEMENT_TABLE := [?]Pseudo_Element_Info{
	{"after", .None, {.Non_Functional, .Legacy_Single, .Tree_Abiding}},
	{"backdrop", .None, {.Non_Functional, .Tree_Abiding}},
	{"before", .None, {.Non_Functional, .Legacy_Single, .Tree_Abiding}},
	{"checkmark", .None, {.Non_Functional, .Tree_Abiding}},
	{"column", .None, {.Non_Functional, .Tree_Abiding}},
	{"cue", .Compound_Selector_List, {.Functional, .Non_Functional}},
	{"cue-region", .Compound_Selector_List, {.Functional, .Non_Functional}},
	{"details-content", .None, {.Non_Functional, .Tree_Abiding}},
	{"file-selector-button", .None, {.Non_Functional, .Tree_Abiding}},
	{"first-letter", .None, {.Non_Functional, .Legacy_Single}},
	{"first-line", .None, {.Non_Functional, .Legacy_Single}},
	{"grammar-error", .None, {.Non_Functional}},
	{"highlight", .Ident, {.Functional}},
	{"marker", .None, {.Non_Functional, .Tree_Abiding}},
	{"part", .Value_List, {.Functional, .Tree_Abiding}},
	{"picker", .Ident, {.Functional, .Tree_Abiding}},
	{"picker-icon", .None, {.Non_Functional, .Tree_Abiding}},
	{"placeholder", .None, {.Non_Functional}},
	{"scroll-button", .Ident_Or_Wildcard, {.Functional, .Tree_Abiding}},
	{"scroll-marker", .None, {.Non_Functional, .Tree_Abiding}},
	{"scroll-marker-group", .None, {.Non_Functional, .Tree_Abiding}},
	{"search-text", .None, {.Non_Functional}},
	{"selection", .None, {.Non_Functional}},
	{"slotted", .Compound_Selector, {.Functional, .Tree_Abiding}},
	{"spelling-error", .None, {.Non_Functional}},
	{"target-text", .None, {.Non_Functional}},
	{"v-deep", .Css_Modules_Scope, {.Functional, .Non_Functional, .Dialect_Extension}},
	{"v-global", .Css_Modules_Scope, {.Functional, .Dialect_Extension}},
	{"v-slotted", .Css_Modules_Scope, {.Functional, .Dialect_Extension}},
	{"view-transition", .None, {.Non_Functional, .Tree_Abiding}},
	{"view-transition-group", .View_Transition_Selector, {.Functional, .Tree_Abiding}},
	{"view-transition-group-children", .View_Transition_Selector, {.Functional, .Tree_Abiding}},
	{"view-transition-image-pair", .View_Transition_Selector, {.Functional, .Tree_Abiding}},
	{"view-transition-new", .View_Transition_Selector, {.Functional, .Tree_Abiding}},
	{"view-transition-old", .View_Transition_Selector, {.Functional, .Tree_Abiding}},
}

// Look up a CSS pseudo-class by name (without leading ':'), ASCII case-insensitive.
@(require_results)
lookup_pseudo_class :: proc "contextless" (name: string) -> (Pseudo_Class_Info, bool) {
	if len(name) == 0 {
		return {}, false
	}
	lo := 0
	hi := len(PSEUDO_CLASS_TABLE)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		cmp := ascii_icmp_lower_key(name, PSEUDO_CLASS_TABLE[mid].name)
		if cmp == 0 {
			return PSEUDO_CLASS_TABLE[mid], true
		}
		if cmp < 0 {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return {}, false
}

// Look up a CSS pseudo-element by name (without leading '::'), ASCII case-insensitive.
@(require_results)
lookup_pseudo_element :: proc "contextless" (name: string) -> (Pseudo_Element_Info, bool) {
	if len(name) == 0 {
		return {}, false
	}
	lo := 0
	hi := len(PSEUDO_ELEMENT_TABLE)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		cmp := ascii_icmp_lower_key(name, PSEUDO_ELEMENT_TABLE[mid].name)
		if cmp == 0 {
			return PSEUDO_ELEMENT_TABLE[mid], true
		}
		if cmp < 0 {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return {}, false
}
