#+vet explicit-allocators
package mimir_svelte

import js_ast "mimir:ast"
import "mimir:diag"
import js_parser "mimir:parser"
import sp "mimir:span"
import css_parser "mimir_css:parser"
import html "../html"

// =============================================================================
// Svelte Diagnostic Code Partition (H5000..=H5299)
// =============================================================================

SVELTE_DIAG_CODE_MIN :: diag.Diag_Code(5000)
SVELTE_DIAG_CODE_MAX :: diag.Diag_Code(5299)

// Lexer, tag, attribute & directive diagnostics (H5000..=H5049).
DIAG_H_SVELTE_FILE_TOO_LARGE           :: diag.Diag_Code(5000)
DIAG_H_SVELTE_UNEXPECTED_EOF           :: diag.Diag_Code(5001)
DIAG_H_SVELTE_UNCLOSED_COMMENT         :: diag.Diag_Code(5002)
DIAG_H_SVELTE_UNCLOSED_TAG             :: diag.Diag_Code(5003)
DIAG_H_SVELTE_UNTERMINATED_ATTR        :: diag.Diag_Code(5004)
DIAG_H_SVELTE_INVALID_TAG_NAME         :: diag.Diag_Code(5005)
DIAG_H_SVELTE_INVALID_ATTR_NAME        :: diag.Diag_Code(5006)
DIAG_H_SVELTE_MISSING_ATTR_VALUE       :: diag.Diag_Code(5007)
DIAG_H_SVELTE_DUPLICATE_ATTR           :: diag.Diag_Code(5008)
DIAG_H_SVELTE_UNCLOSED_EXPRESSION      :: diag.Diag_Code(5009)
DIAG_H_SVELTE_EMPTY_EXPRESSION         :: diag.Diag_Code(5010)
DIAG_H_SVELTE_INVALID_DIRECTIVE        :: diag.Diag_Code(5011)
DIAG_H_SVELTE_MISSING_DIRECTIVE_NAME   :: diag.Diag_Code(5012)
DIAG_H_SVELTE_INVALID_DIRECTIVE_MOD    :: diag.Diag_Code(5013)
DIAG_H_SVELTE_INVALID_DIRECTIVE_VALUE  :: diag.Diag_Code(5014)
DIAG_H_SVELTE_INVALID_SPREAD           :: diag.Diag_Code(5015)
DIAG_H_SVELTE_INVALID_ATTACH           :: diag.Diag_Code(5016)
DIAG_H_SVELTE_INVALID_SHORTHAND        :: diag.Diag_Code(5017)
DIAG_H_SVELTE_UNTERMINATED_TAG_COMMENT :: diag.Diag_Code(5018)
DIAG_H_SVELTE_HTML_COMMENT_IN_TAG      :: diag.Diag_Code(5019)
DIAG_H_SVELTE_INVALID_META_TAG         :: diag.Diag_Code(5020)
DIAG_H_SVELTE_DUPLICATE_SCRIPT         :: diag.Diag_Code(5021)
DIAG_H_SVELTE_DUPLICATE_STYLE          :: diag.Diag_Code(5022)
DIAG_H_SVELTE_RESERVED_SCRIPT_ATTR     :: diag.Diag_Code(5023)
DIAG_H_SVELTE_INVALID_SCRIPT_ATTR      :: diag.Diag_Code(5024)
DIAG_H_SVELTE_INVALID_OPTIONS_ATTR     :: diag.Diag_Code(5025)

// Template block & structural diagnostics (H5050..=H5149).
DIAG_H_SVELTE_DEPTH_LIMIT              :: diag.Diag_Code(5050)
DIAG_H_SVELTE_RECOVERY_LIMIT           :: diag.Diag_Code(5051)
DIAG_H_SVELTE_UNCLOSED_ELEMENT         :: diag.Diag_Code(5052)
DIAG_H_SVELTE_MISMATCHED_END_TAG       :: diag.Diag_Code(5053)
DIAG_H_SVELTE_STRAY_END_TAG            :: diag.Diag_Code(5054)
DIAG_H_SVELTE_VOID_ELEMENT_END_TAG     :: diag.Diag_Code(5055)
DIAG_H_SVELTE_UNCLOSED_BLOCK           :: diag.Diag_Code(5056)
DIAG_H_SVELTE_MISMATCHED_BLOCK_CLOSE   :: diag.Diag_Code(5057)
DIAG_H_SVELTE_STRAY_BLOCK_CLOSE        :: diag.Diag_Code(5058)
DIAG_H_SVELTE_UNEXPECTED_BLOCK_CLAUSE  :: diag.Diag_Code(5059)
DIAG_H_SVELTE_INVALID_BLOCK_NAME       :: diag.Diag_Code(5060)
DIAG_H_SVELTE_INVALID_SPECIAL_TAG      :: diag.Diag_Code(5061)
DIAG_H_SVELTE_INVALID_ELSEIF           :: diag.Diag_Code(5062)
DIAG_H_SVELTE_DUPLICATE_ELSE           :: diag.Diag_Code(5063)
DIAG_H_SVELTE_INVALID_EACH_CLAUSE      :: diag.Diag_Code(5064)
DIAG_H_SVELTE_INVALID_AWAIT_CLAUSE     :: diag.Diag_Code(5065)
DIAG_H_SVELTE_DUPLICATE_AWAIT_CLAUSE   :: diag.Diag_Code(5066)
DIAG_H_SVELTE_AWAIT_CLAUSE_ORDER       :: diag.Diag_Code(5067)
DIAG_H_SVELTE_INVALID_SNIPPET_HEADER   :: diag.Diag_Code(5068)
DIAG_H_SVELTE_INVALID_DEBUG_TAG        :: diag.Diag_Code(5069)
DIAG_H_SVELTE_INVALID_CONST_TAG        :: diag.Diag_Code(5070)
DIAG_H_SVELTE_INVALID_DECL_TAG         :: diag.Diag_Code(5071)
DIAG_H_SVELTE_INVALID_RENDER_TAG       :: diag.Diag_Code(5072)
DIAG_H_SVELTE_INVALID_HTML_TAG         :: diag.Diag_Code(5073)
DIAG_H_SVELTE_INVALID_KEY_BLOCK        :: diag.Diag_Code(5074)
DIAG_H_SVELTE_BLOCK_IN_RAWTEXT         :: diag.Diag_Code(5075)
DIAG_H_SVELTE_MISSING_CLOSING_BRACE    :: diag.Diag_Code(5076)
DIAG_H_SVELTE_INVALID_IF_BLOCK         :: diag.Diag_Code(5077)

// Semantic & runes diagnostics partition (H5150..=H5249).
DIAG_H_SVELTE_RUNE_INVALID_USAGE       :: diag.Diag_Code(5150)
DIAG_H_SVELTE_CONST_INVALID_PLACEMENT  :: diag.Diag_Code(5151)
DIAG_H_SVELTE_AWAIT_REQUIRES_ASYNC     :: diag.Diag_Code(5152)

// Scoped CSS matcher diagnostics partition (H5250..=H5299).
DIAG_H_SVELTE_CSS_UNUSED_SELECTOR      :: diag.Diag_Code(5250)
DIAG_H_SVELTE_CSS_INVALID_GLOBAL       :: diag.Diag_Code(5251)

// Return true iff code lies within the Svelte diagnostic code bucket (H5000..=H5299).
@(require_results)
is_svelte_diag_code :: #force_inline proc "contextless" (code: diag.Diag_Code) -> bool {
	return code >= SVELTE_DIAG_CODE_MIN && code <= SVELTE_DIAG_CODE_MAX
}

// =============================================================================
// Parse Options & Result
// =============================================================================

DEFAULT_MAX_DEPTH      :: u32(256)
MAX_HARD_DEPTH         :: u32(1024)
DEFAULT_MAX_RECOVERIES :: u32(64)

// Configuration for Svelte SFC & template parsing.
Parse_Options :: struct {
	allow_async:         bool, // Allow `await` in template expressions & declarations (Svelte 5.36+)
	loose:               bool, // IDE error-tolerant recovery mode (Svelte 5.13+)
	parse_scripts:       bool, // Parse top-level `<script>` bodies via mimir:parser
	parse_styles:        bool, // Parse top-level `<style>` bodies (CSS) via mimir_css:parser
	parse_inline_styles: bool, // Parse static inline `style="..."` via mimir_css:parser
	max_depth:           u32,  // 0 defaults to 256; hard ceiling 1024
	max_recoveries:      u32,  // 0 defaults to 64
}

SVELTE_OPTIONS_DEFAULT :: Parse_Options{
	allow_async         = true,
	loose               = false,
	parse_scripts       = true,
	parse_styles        = true,
	parse_inline_styles = true,
}

SVELTE_OPTIONS_LOOSE :: Parse_Options{
	allow_async         = true,
	loose               = true,
	parse_scripts       = true,
	parse_styles        = true,
	parse_inline_styles = true,
}

@(require_results)
default_options :: #force_inline proc "contextless" (loose := false) -> Parse_Options {
	opts := SVELTE_OPTIONS_DEFAULT
	opts.loose = loose
	return opts
}

// Complete output of parsing a Svelte SFC document.
Parse_Result :: struct {
	doc:        ^Document,
	has_errors: bool,
	oom_hit:    bool,
}

// =============================================================================
// Compact 16-Byte Node Header & Discriminants
// =============================================================================

// Dense 0-based AST node identifier within a parsed Document; max(u32) is NODE_ID_NONE.
Node_Id :: distinct u32

#assert(size_of(Node_Id) == 4 && align_of(Node_Id) == 4)

NODE_ID_NONE :: Node_Id(max(u32))

Node_Kind :: enum u8 {
	Invalid        = 0,
	Document       = 1,
	Script_Block   = 2,
	Style_Block    = 3,
	Element        = 4,
	Component      = 5,
	Svelte_Element = 6,
	Slot_Element   = 7,
	Text           = 8,
	Comment        = 9,
	Expression_Tag = 10,
	Html_Tag       = 11,
	Const_Tag      = 12,
	Let_Tag        = 13,
	Render_Tag     = 14,
	Debug_Tag      = 15,
	Attach_Tag     = 16,
	If_Block       = 17,
	Each_Block     = 18,
	Await_Block    = 19,
	Key_Block      = 20,
	Snippet_Block  = 21,
	Bogus          = 22,
}

Node_Flag :: enum u8 {
	Synthetic      = 0,
	Unclosed       = 1,
	Self_Closing   = 2,
	Implicit_Close = 3,
	Has_Entities   = 4,
	Raw_Text       = 5,
	Foreign        = 6,
	Dsd_Slot       = 7,
}

Node_Flags :: bit_set[Node_Flag; u8]

#assert(size_of(Node_Flags) == 1 && align_of(Node_Flags) == 1)

// Common 16-byte prefix embedded at byte offset 0 of every concrete Svelte AST node.
Node_Header :: struct {
	span:  sp.Span,
	id:    Node_Id,
	kind:  Node_Kind,
	flags: Node_Flags,
	meta:  u16,
}

#assert(size_of(Node_Header) == 16 && align_of(Node_Header) == 8)
#assert(offset_of(Node_Header, span) == 0 && offset_of(Node_Header, id) == 8)
#assert(offset_of(Node_Header, kind) == 12 && offset_of(Node_Header, flags) == 13 && offset_of(Node_Header, meta) == 14)

// =============================================================================
// 16-Byte All-Pointer AST Unions (Zero Heap Containers)
// =============================================================================

Node :: union {
	^Document,
	^Script_Block,
	^Style_Block,
	^Element,
	^Component,
	^Svelte_Element,
	^Slot_Element,
	^Text,
	^Comment,
	^Expression_Tag,
	^Html_Tag,
	^Const_Tag,
	^Let_Tag,
	^Render_Tag,
	^Debug_Tag,
	^Attach_Tag,
	^If_Block,
	^Each_Block,
	^Await_Block,
	^Key_Block,
	^Snippet_Block,
	^Bogus,
}

#assert(size_of(Node) == 16 && align_of(Node) == 8)

Attr_Item :: union {
	^Attribute,
	^Directive,
	^Spread_Attr,
	^Attach_Tag,
}

#assert(size_of(Attr_Item) == 16 && align_of(Attr_Item) == 8)

Attribute_Part :: union {
	^Text,
	^Expression_Tag,
}

#assert(size_of(Attribute_Part) == 16 && align_of(Attribute_Part) == 8)

// =============================================================================
// Supporting Enums
// =============================================================================

Script_Context :: enum u8 {
	Instance = 0,
	Module   = 1,
}

Svelte_Element_Kind :: enum u8 {
	Unknown   = 0,
	Head      = 1,
	Window    = 2,
	Document  = 3,
	Body      = 4,
	Element   = 5,
	Boundary  = 6,
	Options   = 7,
	Component = 8,
	Fragment  = 9,
	Self      = 10,
}

Directive_Kind :: enum u8 {
	On         = 0,
	Bind       = 1,
	Class      = 2,
	Style      = 3,
	Use        = 4,
	Transition = 5,
	In         = 6,
	Out        = 7,
	Animate    = 8,
	Let        = 9,
}

Await_Form :: enum u8 {
	Full       = 0, // {#await expr}...[{:then}][{:catch}]{/await}
	Short_Then = 1, // {#await expr then [pat]}...[{:catch}]{/await}
	Short_Catch = 2, // {#await expr catch [pat]}...{/await}
	Pending_Only = 3, // {#await expr}...{/await}
}

Quote_Kind :: html.Quote_Kind
Namespace  :: html.Namespace
Tag_Kind   :: html.Tag_Kind

// =============================================================================
// Attribute & Directive Arena Structs
// =============================================================================

Attribute :: struct {
	span:           sp.Span,
	name_span:      sp.Span,
	value_span:     sp.Span,
	name:           string,
	lower_name:     string,
	parts:          []Attribute_Part,
	inline_style:   css_parser.Parse_Result,
	quote:          Quote_Kind,
	has_value:      bool,
	is_shorthand:   bool,
	needs_clsx:     bool,
	has_inline_css: bool,
	has_entities:   bool,
	is_duplicate:   bool,
}

Directive_Modifier :: struct {
	span: sp.Span,
	name: string,
}

Directive :: struct {
	span:         sp.Span,
	name_span:    sp.Span,
	expr_span:    sp.Span,
	kind:         Directive_Kind,
	name:         string,
	modifiers:    []Directive_Modifier,
	expr:         js_ast.Expr,
	parts:        []Attribute_Part, // Used for `style:prop="a {b}"` / `style:prop="red"`
	has_value:    bool,
	is_shorthand: bool,
}

Spread_Attr :: struct {
	span:      sp.Span,
	expr_span: sp.Span,
	expr:      js_ast.Expr,
}

// =============================================================================
// Concrete Arena-Only AST Nodes (Zero Heap Containers)
// =============================================================================

Document :: struct {
	using header:    Node_Header,
	module_script:   ^Script_Block,
	instance_script: ^Script_Block,
	style:           ^Style_Block,
	extra_scripts:   []^Script_Block,
	extra_styles:    []^Style_Block,
	children:        []Node,
	source_id:       sp.Source_Id,
	node_count:      u32,
	is_ts:           bool,
	has_errors:      bool,
	oom_hit:         bool,
}

Script_Block :: struct {
	using header:  Node_Header,
	open_span:     sp.Span,
	close_span:    sp.Span,
	attrs:          []Attr_Item,
	script_context: Script_Context,
	is_ts:          bool,
	lang:          string,
	generics_span: sp.Span,
	generics:      ^js_ast.Ts_Type_Parameter_Declaration,
	body_span:     sp.Span,
	parse:         js_parser.Parse_Result,
	parsed:        bool,
}

Style_Block :: struct {
	using header: Node_Header,
	open_span:    sp.Span,
	close_span:   sp.Span,
	attrs:        []Attr_Item,
	lang:         string,
	body_span:    sp.Span,
	parse:        css_parser.Parse_Result,
	parsed:       bool,
}

Element :: struct {
	using header:    Node_Header,
	tag_name:        string,
	lower_tag_name:  string,
	open_span:       sp.Span,
	open_name_span:  sp.Span,
	close_span:      sp.Span,
	close_name_span: sp.Span,
	body_span:       sp.Span,
	attrs:           []Attr_Item,
	children:        []Node,
	namespace:       Namespace,
	tag_kind:        Tag_Kind,
}

Component :: struct {
	using header:    Node_Header,
	name:            string,
	name_parts:      []string,
	open_span:       sp.Span,
	open_name_span:  sp.Span,
	close_span:      sp.Span,
	close_name_span: sp.Span,
	attrs:           []Attr_Item,
	children:        []Node,
	tag_kind:        Tag_Kind,
	is_member_expr:  bool,
	is_store:        bool,
}

Svelte_Element :: struct {
	using header:    Node_Header,
	element_kind:    Svelte_Element_Kind,
	tag_name:        string,
	open_span:       sp.Span,
	open_name_span:  sp.Span,
	close_span:      sp.Span,
	close_name_span: sp.Span,
	attrs:           []Attr_Item,
	children:        []Node,
	tag_expr:        js_ast.Expr, // `this={expr}` for `<svelte:element>` / `<svelte:component>`
	tag_expr_span:   sp.Span,
	tag_kind:        Tag_Kind,
}

Slot_Element :: struct {
	using header:    Node_Header,
	open_span:       sp.Span,
	open_name_span:  sp.Span,
	close_span:      sp.Span,
	close_name_span: sp.Span,
	attrs:           []Attr_Item,
	children:        []Node,
	tag_kind:        Tag_Kind,
}

Text :: struct {
	using header: Node_Header,
	raw:          string,
	value:        string,
}

#assert(size_of(Text) == 48 && align_of(Text) == 8)

Comment :: struct {
	using header: Node_Header,
	data_span:    sp.Span,
	data:         string,
}

Expression_Tag :: struct {
	using header: Node_Header,
	expr_span:    sp.Span,
	expr:         js_ast.Expr,
}

Html_Tag :: struct {
	using header: Node_Header,
	expr_span:    sp.Span,
	expr:         js_ast.Expr,
}

Const_Tag :: struct {
	using header:       Node_Header,
	decl_span:          sp.Span,
	decl:               ^js_ast.Variable_Declaration,
	is_legacy_at_const: bool, // true for `{@const ...}`, false for Svelte 5.56 `{const ...}`
}

Let_Tag :: struct {
	using header: Node_Header,
	decl_span:    sp.Span,
	decl:         ^js_ast.Variable_Declaration,
}

Render_Tag :: struct {
	using header: Node_Header,
	expr_span:    sp.Span,
	expr:         js_ast.Expr,
}

Debug_Ident :: struct {
	span: sp.Span,
	name: string,
}

Debug_Tag :: struct {
	using header: Node_Header,
	identifiers:  []Debug_Ident,
}

Attach_Tag :: struct {
	using header: Node_Header,
	expr_span:    sp.Span,
	expr:         js_ast.Expr,
}

If_Block :: struct {
	using header:   Node_Header,
	test_span:      sp.Span,
	test:           js_ast.Expr,
	consequent:     []Node,
	alternate:      []Node,
	close_span:     sp.Span,
	is_else_if:     bool,
	has_else:       bool,
}

Each_Block :: struct {
	using header:   Node_Header,
	expr_span:      sp.Span,
	expr:           js_ast.Expr,
	binding:        js_ast.Binding_Pattern,
	binding_type:   ^js_ast.Ts_Type_Annotation,
	binding_span:   sp.Span,
	index_name:     string,
	index_span:     sp.Span,
	key_expr:       js_ast.Expr,
	key_span:       sp.Span,
	body:           []Node,
	fallback:       []Node,
	close_span:     sp.Span,
	has_binding:    bool,
	has_index:      bool,
	has_key:        bool,
	has_fallback:   bool,
}

Await_Block :: struct {
	using header:  Node_Header,
	form:          Await_Form,
	expr_span:     sp.Span,
	expr:          js_ast.Expr,
	value_pattern: js_ast.Binding_Pattern,
	value_type:    ^js_ast.Ts_Type_Annotation,
	value_span:    sp.Span,
	error_pattern: js_ast.Binding_Pattern,
	error_type:    ^js_ast.Ts_Type_Annotation,
	error_span:    sp.Span,
	pending:       []Node,
	then_body:     []Node,
	catch_body:    []Node,
	close_span:    sp.Span,
	has_pending:   bool,
	has_then:      bool,
	has_catch:     bool,
}

Key_Block :: struct {
	using header: Node_Header,
	expr_span:    sp.Span,
	expr:         js_ast.Expr,
	body:         []Node,
	close_span:   sp.Span,
}

Snippet_Block :: struct {
	using header: Node_Header,
	name:         string,
	name_span:    sp.Span,
	type_params:  ^js_ast.Ts_Type_Parameter_Declaration,
	params:       ^js_ast.Formal_Parameters,
	body:         []Node,
	close_span:   sp.Span,
}

Bogus :: struct {
	using header: Node_Header,
	raw:          string,
	diag_code:    diag.Diag_Code,
}
