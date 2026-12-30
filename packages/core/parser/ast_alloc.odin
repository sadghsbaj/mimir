#+vet explicit-allocators
#+private
package parser

import "base:intrinsics"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"

// Stack-backed list buffer for common short AST lists (<= N items: zero arena growth and zero
// stack zeroing of unused inline slots via `= ---` + `small_buf_init`; > N items spills directly
// into `arena.alloc_slice(a, T, new_cap)` with zero `mem.Allocator` indirection).
Small_Buf :: struct($T: typeid, $N: int = 4) {
	len:          int,
	overflow_ptr: [^]T,
	overflow_cap: int,
	inline_buf:   [N]T,
}

small_buf_init :: #force_inline proc "contextless" (b: ^Small_Buf($T, $N)) {
	b.len = 0
	b.overflow_ptr = nil
	b.overflow_cap = 0
}

// Reserve and return a pointer to the next uninitialized slot in `b` so large value items
// (e.g. Jsx_Child, Jsx_Attribute_Item) can be constructed in place without stack-copy
// store-to-load forwarding stalls. Calls handle_oom(p) and returns nil on arena OOM.
@(require_results)
small_buf_push_slot :: #force_inline proc "contextless" (b: ^Small_Buf($T, $N), p: ^Parser) -> ^T #no_bounds_check {
	n := b.len
	if intrinsics.likely(b.overflow_ptr == nil) {
		if intrinsics.likely(n < N) {
			b.len = n + 1
			return &b.inline_buf[n]
		}
		return _small_buf_spill_slot(b, p)
	}
	if intrinsics.likely(n < b.overflow_cap) {
		b.len = n + 1
		return &b.overflow_ptr[n]
	}
	return _small_buf_grow_slot(b, p)
}

@(private = "file", cold, require_results)
_small_buf_spill_slot :: #force_no_inline proc "contextless" (b: ^Small_Buf($T, $N), p: ^Parser) -> ^T #no_bounds_check {
	new_cap := max(N * 2, 8)
	buf, err := arena.alloc_slice(p.a, T, new_cap)
	if err != nil {
		handle_oom(p)
		return nil
	}
	copy(buf[:b.len], b.inline_buf[:b.len])
	idx := b.len
	b.overflow_ptr = raw_data(buf)
	b.overflow_cap = new_cap
	b.len = idx + 1
	return &buf[idx]
}

@(private = "file", cold, require_results)
_small_buf_grow_slot :: #force_no_inline proc "contextless" (b: ^Small_Buf($T, $N), p: ^Parser) -> ^T #no_bounds_check {
	new_cap := max(b.overflow_cap * 2, 16)
	buf, err := arena.alloc_slice(p.a, T, new_cap)
	if err != nil {
		handle_oom(p)
		return nil
	}
	copy(buf[:b.len], b.overflow_ptr[:b.len])
	idx := b.len
	b.overflow_ptr = raw_data(buf)
	b.overflow_cap = new_cap
	b.len = idx + 1
	return &buf[idx]
}

small_buf_push :: #force_inline proc "contextless" (b: ^Small_Buf($T, $N), item: T, p: ^Parser) #no_bounds_check {
	n := b.len
	if intrinsics.likely(b.overflow_ptr == nil) {
		if intrinsics.likely(n < N) {
			b.inline_buf[n] = item
			b.len = n + 1
			return
		}
		_small_buf_spill(b, item, p)
		return
	}
	if intrinsics.likely(n < b.overflow_cap) {
		b.overflow_ptr[n] = item
		b.len = n + 1
		return
	}
	_small_buf_grow(b, item, p)
}

@(private = "file", cold)
_small_buf_spill :: #force_no_inline proc "contextless" (b: ^Small_Buf($T, $N), item: T, p: ^Parser) #no_bounds_check {
	new_cap := max(N * 2, 8)
	buf, err := arena.alloc_slice(p.a, T, new_cap)
	if err != nil {
		handle_oom(p)
		return
	}
	copy(buf[:b.len], b.inline_buf[:b.len])
	buf[b.len] = item
	b.overflow_ptr = raw_data(buf)
	b.overflow_cap = new_cap
	b.len += 1
}

@(private = "file", cold)
_small_buf_grow :: #force_no_inline proc "contextless" (b: ^Small_Buf($T, $N), item: T, p: ^Parser) #no_bounds_check {
	new_cap := max(b.overflow_cap * 2, 16)
	buf, err := arena.alloc_slice(p.a, T, new_cap)
	if err != nil {
		handle_oom(p)
		return
	}
	copy(buf[:b.len], b.overflow_ptr[:b.len])
	buf[b.len] = item
	b.overflow_ptr = raw_data(buf)
	b.overflow_cap = new_cap
	b.len += 1
}

// Arena-only push for post-parse passes (e.g. comment attachment) without a Parser handle.
small_buf_push_arena :: #force_inline proc "contextless" (b: ^Small_Buf($T, $N), item: T, a: ^arena.Arena) #no_bounds_check {
	n := b.len
	if intrinsics.likely(b.overflow_ptr == nil) {
		if intrinsics.likely(n < N) {
			b.inline_buf[n] = item
			b.len = n + 1
			return
		}
		_small_buf_spill_arena(b, item, a)
		return
	}
	if intrinsics.likely(n < b.overflow_cap) {
		b.overflow_ptr[n] = item
		b.len = n + 1
		return
	}
	_small_buf_grow_arena(b, item, a)
}

@(private = "file", cold)
_small_buf_spill_arena :: #force_no_inline proc "contextless" (b: ^Small_Buf($T, $N), item: T, a: ^arena.Arena) #no_bounds_check {
	new_cap := max(N * 2, 8)
	buf, err := arena.alloc_slice(a, T, new_cap)
	if err != nil {
		return
	}
	copy(buf[:b.len], b.inline_buf[:b.len])
	buf[b.len] = item
	b.overflow_ptr = raw_data(buf)
	b.overflow_cap = new_cap
	b.len += 1
}

@(private = "file", cold)
_small_buf_grow_arena :: #force_no_inline proc "contextless" (b: ^Small_Buf($T, $N), item: T, a: ^arena.Arena) #no_bounds_check {
	new_cap := max(b.overflow_cap * 2, 16)
	buf, err := arena.alloc_slice(a, T, new_cap)
	if err != nil {
		return
	}
	copy(buf[:b.len], b.overflow_ptr[:b.len])
	buf[b.len] = item
	b.overflow_ptr = raw_data(buf)
	b.overflow_cap = new_cap
	b.len += 1
}

@(require_results)
small_buf_len :: #force_inline proc "contextless" (b: ^Small_Buf($T, $N)) -> int {
	return b.len
}

small_buf_truncate :: #force_inline proc "contextless" (b: ^Small_Buf($T, $N), new_len: int) {
	if b.len > new_len {
		b.len = new_len
	}
}

small_buf_append_slice :: proc "contextless" (b: ^Small_Buf($T, $N), items: []T, p: ^Parser) {
	for item in items {
		small_buf_push(b, item, p)
	}
}

@(require_results)
small_buf_slice :: #force_inline proc "contextless" (b: ^Small_Buf($T, $N)) -> []T #no_bounds_check {
	if intrinsics.unlikely(b.overflow_ptr != nil) {
		return b.overflow_ptr[:b.len]
	}
	return b.inline_buf[:b.len]
}

@(require_results)
small_buf_finish :: #force_inline proc "contextless" (p: ^Parser, b: ^Small_Buf($T, $N)) -> []T #no_bounds_check {
	n := b.len
	if n == 0 {
		return nil
	}
	if intrinsics.unlikely(b.overflow_ptr != nil) {
		return b.overflow_ptr[:n]
	}
	if n == 1 {
		out, err := arena.alloc_slice_1(p.a, b.inline_buf[0])
		if intrinsics.unlikely(err != nil) {
			handle_oom(p)
			return nil
		}
		return out
	}
	out, err := arena.alloc_slice_clone_fast(p.a, b.inline_buf[:n])
	if intrinsics.unlikely(err != nil) {
		handle_oom(p)
		return nil
	}
	return out
}

// Allocate the next dense parser Node_Id (Program is 0; all subsequent nodes are 1..node_count-1).
// When `p.next_node_id == u32(NODE_ID_NONE)` (used by `parse_lazy_ts_signatures`), returns
// `NODE_ID_NONE` for every node so on-demand lazy bodies never collide with bound file `Node_Id`s.
@(require_results)
next_id :: #force_inline proc "contextless" (p: ^Parser) -> syntax.Node_Id {
	if intrinsics.unlikely(p.next_node_id == u32(syntax.NODE_ID_NONE)) {
		return syntax.NODE_ID_NONE
	}
	id := syntax.Node_Id(p.next_node_id)
	p.next_node_id += 1
	return id
}

// Writable per-thread 256-byte unwind sink returned by `_alloc_ast_slow` ONLY after `p.oom_hit`
// is set so in-flight recursive frames can safely unwind without nil checks; never escapes parse.
@(private = "file", thread_local)
_oom_unwind_sink: [32]u64

// Record arena exhaustion (idempotent): marks p.oom_hit and emits fatal DIAG_X_ENGINE_OOM.
@(cold)
handle_oom :: #force_no_inline proc "contextless" (p: ^Parser) {
	if !p.oom_hit {
		p.oom_hit = true
		set_fatal_error(p, diag.Diagnostic{
			span     = lexer.token_span(p.cur_tok),
			code     = diag.DIAG_X_ENGINE_OOM,
			severity = .Error,
			flags    = {.Fatal},
			tag      = "engine_oom",
		})
	}
}

@(private = "file", cold, require_results)
_alloc_ast_slow :: #force_no_inline proc "contextless" (p: ^Parser, size: uint, align: uint) -> rawptr {
	buf, err := arena.alloc_bytes_raw(p.a, size, align)
	if err == nil && buf != nil {
		return buf
	}
	handle_oom(p)
	return &_oom_unwind_sink[0]
}

// Single-branch AST bump allocator: eliminates the redundant `node != nil` branch and cold OOM
// block from all 300+ inlined AST allocation sites. On arena exhaustion, `_alloc_ast_slow` sets
// `p.oom_hit` and returns `&_oom_unwind_sink[0]` (a thread-local writable unwind sink that never escapes).
@(private = "file", require_results)
_alloc_ast_uninit :: #force_inline proc "contextless" (p: ^Parser, $T: typeid) -> ^T {
	#assert(size_of(T) <= size_of(_oom_unwind_sink))
	#assert(align_of(T) <= align_of(type_of(_oom_unwind_sink)))
	when arena.ASAN_ENABLED {
		node, _ := arena.alloc_uninit(p.a, T)
		if intrinsics.likely(node != nil) {
			return node
		}
		handle_oom(p)
		return (^T)(&_oom_unwind_sink[0])
	} else {
		BUMP_SIZE :: (size_of(T) + 7) &~ uint(7)
		a := p.a
		cur := a.cur
		when align_of(T) > 8 {
			cur = (cur + uintptr(align_of(T) - 1)) &~ uintptr(align_of(T) - 1)
		}
		next := cur + uintptr(BUMP_SIZE)
		if intrinsics.likely(next <= a.end) {
			a.cur = next
			return (^T)(cur)
		}
		return (^T)(_alloc_ast_slow(p, size_of(T), align_of(T)))
	}
}

// Allocate a 1-element uninitialized slice in `p.a` on the single-branch bump fast-path.
@(require_results)
alloc_uninit_slice_1 :: #force_inline proc "contextless" (p: ^Parser, $T: typeid) -> []T #no_bounds_check {
	ptr := _alloc_ast_uninit(p, T)
	return ([^]T)(ptr)[:1]
}

// --- Direct in-place initializers for value-inlined AST slice elements ---
// INVARIANT: Every field MUST be assigned explicitly so `arena.reset()` dirty memory or
// uninitialized `Small_Buf` stack slots can never leak stale state.

init_variable_declarator_slot :: #force_inline proc "contextless" (
	p: ^Parser,
	slot: ^ast.Variable_Declarator,
	span: sp.Span,
	kind: ast.Variable_Decl_Kind,
	definite: bool,
	binding: ast.Binding_Pattern,
	type_annotation: ast.Ts_Type,
	init: ast.Expr,
) {
	slot.span = span
	slot.id = next_id(p)
	slot.kind = kind
	slot.definite = definite
	slot.binding = binding
	slot.type_annotation = type_annotation
	slot.init = init
	p.present_kinds += {.Variable_Declarator}
}

init_formal_parameter_slot :: #force_inline proc "contextless" (
	p: ^Parser,
	slot: ^ast.Formal_Parameter,
	span: sp.Span,
	accessibility: ast.Ts_Accessibility,
	flags: ast.Param_Flags,
	decorators: []^ast.Decorator,
	pattern: ast.Binding_Pattern,
	type_annotation: ast.Ts_Type,
	initializer: ast.Expr,
) {
	slot.span = span
	slot.id = next_id(p)
	slot.accessibility = accessibility
	slot.flags = flags
	slot.decorators = decorators
	slot.pattern = pattern
	slot.type_annotation = type_annotation
	slot.initializer = initializer
	p.present_kinds += {.Formal_Parameter}
}

init_template_element_slot :: #force_inline proc "contextless" (
	p: ^Parser,
	slot: ^ast.Template_Element,
	span: sp.Span,
	flags: ast.Template_Element_Flags,
	raw: string,
	cooked: str.JS_String,
) {
	slot.span = span
	slot.id = next_id(p)
	slot.flags = flags
	slot.raw = raw
	slot.cooked = cooked
	p.present_kinds += {.Template_Element}
}

init_ts_type_parameter_slot :: #force_inline proc "contextless" (
	p: ^Parser,
	slot: ^ast.Ts_Type_Parameter,
	span: sp.Span,
	flags: ast.Ts_Type_Param_Flags,
	name: ^ast.Binding_Ident,
	constraint: ast.Ts_Type,
	default_type: ast.Ts_Type,
) {
	slot.span = span
	slot.id = next_id(p)
	slot.flags = flags
	slot.name = name
	slot.constraint = constraint
	slot.default_type = default_type
	p.present_kinds += {.Ts_Type_Parameter}
}

init_binding_property_ident_slot :: #force_inline proc "contextless" (
	p: ^Parser,
	slot: ^ast.Binding_Property,
	span: sp.Span,
	shorthand: bool,
	key_span: sp.Span,
	key_flags: ast.Ident_Flags,
	key_name: string,
	value: ast.Binding_Pattern,
) {
	slot.span = span
	slot.id = next_id(p)
	slot.shorthand = shorthand
	slot.computed = false
	slot.ident_key.span = key_span
	slot.ident_key.id = next_id(p)
	slot.ident_key.flags = key_flags
	slot.ident_key.name = key_name
	slot.key = nil
	slot.value = value
	p.present_kinds += {.Binding_Property, .Ident_Name}
}

init_binding_property_key_slot :: #force_inline proc "contextless" (
	p: ^Parser,
	slot: ^ast.Binding_Property,
	span: sp.Span,
	shorthand: bool,
	computed: bool,
	key: ast.Property_Key,
	value: ast.Binding_Pattern,
) {
	slot.span = span
	slot.id = next_id(p)
	slot.shorthand = shorthand
	slot.computed = computed
	slot.ident_key = {}
	slot.key = key
	slot.value = value
	p.present_kinds += {.Binding_Property}
}

init_binding_property_from_obj_prop_slot :: #force_inline proc "contextless" (
	p: ^Parser,
	slot: ^ast.Binding_Property,
	span: sp.Span,
	shorthand: bool,
	computed: bool,
	src: ^ast.Object_Property,
	value: ast.Binding_Pattern,
) {
	slot.span = span
	slot.id = next_id(p)
	slot.shorthand = shorthand
	slot.computed = computed
	slot.ident_key = src.ident_key
	slot.key = src.key
	slot.value = value
	p.present_kinds += {.Binding_Property}
}

// Allocate an AST node in p.a, assign a dense Node_Id, record kind in present_kinds,
// and initialize all semantic ID fields (scope_id/symbol_id/reference_id/label_id/class_id) to *_ID_NONE.
// On arena exhaustion, triggers handle_oom(p) and writes into p.oom_sink (never escapes parse).
@(require_results)
alloc_node :: #force_inline proc "contextless" (p: ^Parser, val: $T, $KIND: ast.Ast_Kind) -> ^T {
	node := _alloc_ast_uninit(p, T)
	node^ = val
	node.id = next_id(p)
	p.present_kinds += {KIND}
	when T == ast.Program {
		node.scope_id = syntax.SCOPE_ID_NONE
	} else when T == ast.Ident_Ref {
		node.reference_id = syntax.REFERENCE_ID_NONE
	} else when T == ast.Binding_Ident {
		node.symbol_id = syntax.SYMBOL_ID_NONE
	} else when T == ast.Label_Ident {
		node.label_id = syntax.LABEL_ID_NONE
	} else when T == ast.Arrow_Function_Expr ||
		T == ast.Block_Stmt ||
		T == ast.For_Stmt ||
		T == ast.For_In_Stmt ||
		T == ast.For_Of_Stmt ||
		T == ast.With_Stmt ||
		T == ast.Switch_Stmt ||
		T == ast.Catch_Clause ||
		T == ast.Function_Node ||
		T == ast.Static_Block ||
		T == ast.Ts_Enum_Declaration ||
		T == ast.Ts_Enum_Body ||
		T == ast.Ts_Type_Alias_Declaration ||
		T == ast.Ts_Interface_Declaration ||
		T == ast.Ts_Module_Declaration ||
		T == ast.Ts_Call_Signature_Declaration ||
		T == ast.Ts_Method_Signature ||
		T == ast.Ts_Construct_Signature_Declaration ||
		T == ast.Ts_Conditional_Type ||
		T == ast.Ts_Constructor_Type ||
		T == ast.Ts_Function_Type ||
		T == ast.Ts_Mapped_Type {
		node.scope_id = syntax.SCOPE_ID_NONE
	} else when T == ast.Class_Node {
		node.scope_id = syntax.SCOPE_ID_NONE
		node.class_id = syntax.CLASS_ID_NONE
	}
	return node
}

// --- Direct in-place `alloc_uninit` constructors for top hot AST nodes ---
// INVARIANT: Every single field (including padding) MUST be assigned explicitly so `arena.reset()`
// dirty memory can never leak stale state across parses.

@(require_results)
alloc_ident_ref :: #force_inline proc "contextless" (p: ^Parser, span: sp.Span, name: string) -> ^ast.Ident_Ref {
	node := _alloc_ast_uninit(p, ast.Ident_Ref)
	node.span = span
	node.id = next_id(p)
	node.reference_id = syntax.REFERENCE_ID_NONE
	node.name = name
	p.present_kinds += {.Ident_Ref}
	return node
}

@(require_results)
alloc_binding_ident :: #force_inline proc "contextless" (p: ^Parser, span: sp.Span, name: string) -> ^ast.Binding_Ident {
	node := _alloc_ast_uninit(p, ast.Binding_Ident)
	node.span = span
	node.id = next_id(p)
	node.symbol_id = syntax.SYMBOL_ID_NONE
	node.name = name
	p.present_kinds += {.Binding_Ident}
	return node
}

@(require_results)
alloc_ident_name :: #force_inline proc "contextless" (
	p: ^Parser,
	span: sp.Span,
	flags: ast.Ident_Flags,
	name: string,
) -> ^ast.Ident_Name {
	node := _alloc_ast_uninit(p, ast.Ident_Name)
	node.span = span
	node.id = next_id(p)
	node.flags = flags
	node.name = name
	p.present_kinds += {.Ident_Name}
	return node
}

@(require_results)
alloc_numeric_literal :: #force_inline proc "contextless" (
	p: ^Parser,
	span: sp.Span,
	base: ast.Numeric_Base,
	flags: ast.Numeric_Lit_Flags,
	value: f64,
	raw: string,
) -> ^ast.Numeric_Literal {
	node := _alloc_ast_uninit(p, ast.Numeric_Literal)
	node.span = span
	node.id = next_id(p)
	node.base = base
	node.flags = flags
	node._pad = 0
	node.value = value
	node.raw = raw
	p.present_kinds += {.Numeric_Literal}
	return node
}

@(require_results)
alloc_string_literal :: #force_inline proc "contextless" (
	p: ^Parser,
	span: sp.Span,
	flags: ast.String_Lit_Flags,
	value: str.JS_String,
	raw: string,
) -> ^ast.String_Literal {
	node := _alloc_ast_uninit(p, ast.String_Literal)
	node.span = span
	node.id = next_id(p)
	node.flags = flags
	node._pad = {}
	node.value = value
	node.raw = raw
	p.present_kinds += {.String_Literal}
	return node
}

@(require_results)
alloc_binary_expr :: #force_inline proc "contextless" (
	p: ^Parser,
	span: sp.Span,
	op: syntax.Binary_Op,
	left, right: ast.Expr,
) -> ^ast.Binary_Expr {
	node := _alloc_ast_uninit(p, ast.Binary_Expr)
	node.span = span
	node.id = next_id(p)
	node.op = op
	node._pad = {}
	node.left = left
	node.right = right
	p.present_kinds += {.Binary_Expr}
	return node
}

@(require_results)
alloc_static_member_expr :: #force_inline proc "contextless" (
	p: ^Parser,
	span: sp.Span,
	optional: bool,
	object: ast.Expr,
	prop_span: sp.Span,
	prop_flags: ast.Ident_Flags,
	prop_name: string,
) -> ^ast.Static_Member_Expr {
	node := _alloc_ast_uninit(p, ast.Static_Member_Expr)
	node.span = span
	node.id = next_id(p)
	node.optional = optional
	node._pad = {}
	node.object = object
	node.property.span = prop_span
	node.property.id = next_id(p)
	node.property.flags = prop_flags
	node.property.name = prop_name
	p.present_kinds += {.Static_Member_Expr, .Ident_Name}
	return node
}

@(require_results)
alloc_call_expr :: #force_inline proc "contextless" (
	p: ^Parser,
	span: sp.Span,
	optional: bool,
	pure: bool,
	callee: ast.Expr,
	type_arguments: ^ast.Ts_Type_Parameter_Instantiation,
	arguments: []ast.Argument,
) -> ^ast.Call_Expr {
	node := _alloc_ast_uninit(p, ast.Call_Expr)
	node.span = span
	node.id = next_id(p)
	node.optional = optional
	node.pure = pure
	node._pad = 0
	node.callee = callee
	node.type_arguments = type_arguments
	node.arguments = arguments
	p.present_kinds += {.Call_Expr}
	return node
}

@(require_results)
alloc_expr_stmt :: #force_inline proc "contextless" (p: ^Parser, span: sp.Span, expression: ast.Expr) -> ^ast.Expr_Stmt {
	node := _alloc_ast_uninit(p, ast.Expr_Stmt)
	node.span = span
	node.id = next_id(p)
	node._pad = 0
	node.expression = expression
	p.present_kinds += {.Expr_Stmt}
	return node
}

// Allocate an uninitialized Jsx_Element directly in the arena so opening/closing/children
// can be written in place with zero 72B/40B/144B stack-to-arena copies.
@(require_results)
alloc_jsx_element_slot :: #force_inline proc "contextless" (p: ^Parser) -> ^ast.Jsx_Element {
	raw := _alloc_ast_uninit(p, ast.Jsx_Element)
	raw.id = next_id(p)
	raw._pad = {}
	p.present_kinds += {.Jsx_Element}
	return raw
}

@(require_results)
alloc_jsx_element :: #force_inline proc "contextless" (
	p: ^Parser,
	span: sp.Span,
	has_closing: bool,
	opening_element: ast.Jsx_Opening_Element,
	closing_element: ast.Jsx_Closing_Element,
	children: []ast.Jsx_Child,
) -> ^ast.Jsx_Element {
	node := _alloc_ast_uninit(p, ast.Jsx_Element)
	node.span = span
	node.id = next_id(p)
	node.has_closing = has_closing
	node._pad = {}
	node.opening_element = opening_element
	node.closing_element = closing_element
	node.children = children
	p.present_kinds += {.Jsx_Element}
	return node
}

@(require_results)
alloc_ts_type_reference_ident :: #force_inline proc "contextless" (
	p: ^Parser,
	span: sp.Span,
	ident_span: sp.Span,
	name: string,
	type_arguments: ^ast.Ts_Type_Parameter_Instantiation,
) -> ^ast.Ts_Type_Reference {
	node := _alloc_ast_uninit(p, ast.Ts_Type_Reference)
	node.span = span
	node.id = next_id(p)
	node._pad = 0
	node.ident.span = ident_span
	node.ident.id = next_id(p)
	node.ident.reference_id = syntax.REFERENCE_ID_NONE
	node.ident.name = name
	node.qualified = nil
	node.type_arguments = type_arguments
	p.present_kinds += {.Ts_Type_Reference, .Ident_Ref}
	return node
}

@(require_results)
alloc_ts_type_reference_qualified :: #force_inline proc "contextless" (
	p: ^Parser,
	span: sp.Span,
	qualified: ^ast.Ts_Qualified_Name,
	type_arguments: ^ast.Ts_Type_Parameter_Instantiation,
) -> ^ast.Ts_Type_Reference {
	node := _alloc_ast_uninit(p, ast.Ts_Type_Reference)
	node.span = span
	node.id = next_id(p)
	node._pad = 0
	node.ident = {reference_id = syntax.REFERENCE_ID_NONE}
	node.qualified = qualified
	node.type_arguments = type_arguments
	p.present_kinds += {.Ts_Type_Reference}
	return node
}

@(require_results)
alloc_object_property_ident :: #force_inline proc "contextless" (
	p: ^Parser,
	span: sp.Span,
	kind: ast.Property_Kind,
	flags: ast.Object_Property_Flags,
	key_span: sp.Span,
	key_flags: ast.Ident_Flags,
	key_name: string,
	value: ast.Expr,
) -> ^ast.Object_Property {
	node := _alloc_ast_uninit(p, ast.Object_Property)
	node.span = span
	node.id = next_id(p)
	node.kind = kind
	node.flags = flags
	node.ident_key.span = key_span
	node.ident_key.id = next_id(p)
	node.ident_key.flags = key_flags
	node.ident_key.name = key_name
	node.key = nil
	node.value = value
	p.present_kinds += {.Object_Property, .Ident_Name}
	return node
}

@(require_results)
alloc_object_property_key :: #force_inline proc "contextless" (
	p: ^Parser,
	span: sp.Span,
	kind: ast.Property_Kind,
	flags: ast.Object_Property_Flags,
	key: ast.Property_Key,
	value: ast.Expr,
) -> ^ast.Object_Property {
	node := _alloc_ast_uninit(p, ast.Object_Property)
	node.span = span
	node.id = next_id(p)
	node.kind = kind
	node.flags = flags
	node.ident_key = {}
	node.key = key
	node.value = value
	p.present_kinds += {.Object_Property}
	return node
}

@(require_results)
alloc_ts_property_signature_ident :: #force_inline proc "contextless" (
	p: ^Parser,
	span: sp.Span,
	optional: bool,
	readonly: bool,
	key_span: sp.Span,
	key_flags: ast.Ident_Flags,
	key_name: string,
	type_annotation: ast.Ts_Type,
) -> ^ast.Ts_Property_Signature {
	node := _alloc_ast_uninit(p, ast.Ts_Property_Signature)
	node.span = span
	node.id = next_id(p)
	node.computed = false
	node.optional = optional
	node.readonly = readonly
	node.ident_key.span = key_span
	node.ident_key.id = next_id(p)
	node.ident_key.flags = key_flags
	node.ident_key.name = key_name
	node.key = nil
	node.type_annotation = type_annotation
	p.present_kinds += {.Ts_Property_Signature, .Ident_Name}
	return node
}

@(require_results)
alloc_ts_property_signature_key :: #force_inline proc "contextless" (
	p: ^Parser,
	span: sp.Span,
	computed: bool,
	optional: bool,
	readonly: bool,
	key: ast.Property_Key,
	type_annotation: ast.Ts_Type,
) -> ^ast.Ts_Property_Signature {
	node := _alloc_ast_uninit(p, ast.Ts_Property_Signature)
	node.span = span
	node.id = next_id(p)
	node.computed = computed
	node.optional = optional
	node.readonly = readonly
	node.ident_key = {}
	node.key = key
	node.type_annotation = type_annotation
	p.present_kinds += {.Ts_Property_Signature}
	return node
}

// Clone a temporary slice/buffer into a single exact-sized slice in p.a (returns nil if empty or OOM).
@(require_results)
alloc_slice_from_buf :: #force_inline proc "contextless" (p: ^Parser, items: []$T) -> []T {
	if len(items) == 0 {
		return nil
	}
	out, err := arena.alloc_slice_clone_fast(p.a, items)
	if intrinsics.unlikely(err != nil) {
		handle_oom(p)
		return nil
	}
	return out
}

// Fast check for whether any parse diagnostic has been recorded (or bag is absent) —
// used to skip O(N) post-parse slice span re-enclosing loops on error-free parses.
@(require_results)
has_any_error :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	return p.fatal_error_set || p.bag == nil || len(p.bag.items) != p.initial_diag_len
}

// Fixed-arity inline span enclosing helpers (zero variadic stack array or loop overhead).
@(require_results)
span_enclosing_1 :: #force_inline proc "contextless" (base, a: sp.Span) -> sp.Span {
	return enclose_span(base, a)
}

@(require_results)
span_enclosing_2 :: #force_inline proc "contextless" (base, a, b: sp.Span) -> sp.Span {
	return enclose_span(enclose_span(base, a), b)
}

@(require_results)
span_enclosing_3 :: #force_inline proc "contextless" (base, a, b, c: sp.Span) -> sp.Span {
	return enclose_span(enclose_span(enclose_span(base, a), b), c)
}

@(require_results)
span_enclosing_4 :: #force_inline proc "contextless" (base, a, b, c, d: sp.Span) -> sp.Span {
	return enclose_span(enclose_span(enclose_span(enclose_span(base, a), b), c), d)
}

span_enclosing :: proc {
	span_enclosing_1,
	span_enclosing_2,
	span_enclosing_3,
	span_enclosing_4,
}

// Convert collected lexer Trivia_Comments into arena-allocated []ast.Comment and update Program_Flags.
@(require_results)
to_ast_comments :: proc "contextless" (p: ^Parser) -> []ast.Comment {
	src_comments := lexer.lexer_comments(&p.lex)
	if len(src_comments) == 0 {
		return nil
	}
	out, err := arena.alloc_slice(p.a, ast.Comment, len(src_comments))
	if err != nil {
		return nil
	}
	for tc, i in src_comments {
		if .Is_Jsdoc in tc.flags {
			p.program_flags += {.Has_Jsdoc}
		}
		if .Is_Triple_Slash in tc.flags {
			p.program_flags += {.Has_Triple_Slash}
		}
		ann := ast.Comment_Annotation.None
		#partial switch tc.annotation {
		case .Pure:
			ann = .Pure
		case .No_Side_Effects:
			ann = .No_Side_Effects
		}
		out[i] = ast.Comment{
			span         = tc.span,
			content_span = lexer.comment_content_span(tc),
			attached_to  = tc.attached_to,
			kind         = .Block if lexer.comment_is_block(tc) else .Line,
			flags        = tc.flags,
			annotation   = ann,
		}
	}
	return out
}

// Peek any leading /*@__PURE__*/ comments attached to the current token without marking applied.
@(require_results)
peek_pure_comment :: #force_inline proc "contextless" (p: ^Parser) -> (start, end: u32, ok: bool) {
	if intrinsics.unlikely(.Has_Annotations in p.lex.fast_flags) && p.lex.trivia.annotation_comments.ends[0] != 0 {
		return p.lex.trivia.annotation_comments.starts[0], p.lex.trivia.annotation_comments.ends[0], true
	}
	return 0, 0, false
}

// Peek any leading /*@__NO_SIDE_EFFECTS__*/ comments attached to the current token without marking applied.
@(require_results)
peek_no_side_effects_comment :: #force_inline proc "contextless" (p: ^Parser) -> (start, end: u32, ok: bool) {
	if intrinsics.unlikely(.Has_Annotations in p.lex.fast_flags) && p.lex.trivia.annotation_comments.ends[1] != 0 {
		return p.lex.trivia.annotation_comments.starts[1], p.lex.trivia.annotation_comments.ends[1], true
	}
	return 0, 0, false
}

// Consume and mark any leading /*@__PURE__*/ comments attached to the current call/new expression.
@(require_results)
take_pure_comment :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	if intrinsics.unlikely(.Has_Annotations in p.lex.fast_flags) && p.lex.trivia.annotation_comments.ends[0] != 0 {
		return _take_pure_comment_cold(p)
	}
	return false
}

@(private = "file", cold)
_take_pure_comment_cold :: proc "contextless" (p: ^Parser) -> bool {
	lexer.trivia_mark_pure_comments_applied(
		&p.lex.trivia,
		p.lex.trivia.annotation_comments.starts[0],
		p.lex.trivia.annotation_comments.ends[0],
	)
	return true
}

// Consume and mark any leading /*@__NO_SIDE_EFFECTS__*/ comments attached to a function/arrow declaration.
@(require_results)
take_no_side_effects_comment :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	if intrinsics.unlikely(.Has_Annotations in p.lex.fast_flags) && p.lex.trivia.annotation_comments.ends[1] != 0 {
		return _take_no_side_effects_comment_cold(p)
	}
	return false
}

@(private = "file", cold)
_take_no_side_effects_comment_cold :: proc "contextless" (p: ^Parser) -> bool {
	lexer.trivia_mark_no_side_effects_comments_applied(
		&p.lex.trivia,
		p.lex.trivia.annotation_comments.starts[1],
		p.lex.trivia.annotation_comments.ends[1],
	)
	return true
}

// --- AST union conversion helpers ---

@(require_results)
simple_assign_target_to_assign_target :: proc "contextless" (
	t: ast.Simple_Assign_Target,
) -> ast.Assign_Target {
	switch v in t {
	case ^ast.Invalid_Expr:
		return v if v != nil else nil
	case ^ast.Ident_Ref:
		return v if v != nil else nil
	case ^ast.Computed_Member_Expr:
		return v if v != nil else nil
	case ^ast.Static_Member_Expr:
		return v if v != nil else nil
	case ^ast.Private_Field_Expr:
		return v if v != nil else nil
	case ^ast.Ts_As_Expr:
		return v if v != nil else nil
	case ^ast.Ts_Satisfies_Expr:
		return v if v != nil else nil
	case ^ast.Ts_Non_Null_Expr:
		return v if v != nil else nil
	case ^ast.Ts_Type_Assertion:
		return v if v != nil else nil
	}
	return nil
}

@(require_results)
member_to_assign_target :: proc "contextless" (m: ast.Member_Expr) -> ast.Assign_Target {
	switch v in m {
	case ^ast.Computed_Member_Expr:
		return v if v != nil else nil
	case ^ast.Static_Member_Expr:
		return v if v != nil else nil
	case ^ast.Private_Field_Expr:
		return v if v != nil else nil
	}
	return nil
}

@(require_results)
member_to_simple_assign_target :: proc "contextless" (
	m: ast.Member_Expr,
) -> ast.Simple_Assign_Target {
	switch v in m {
	case ^ast.Computed_Member_Expr:
		return v if v != nil else nil
	case ^ast.Static_Member_Expr:
		return v if v != nil else nil
	case ^ast.Private_Field_Expr:
		return v if v != nil else nil
	}
	return nil
}

@(require_results)
member_to_chain_elem :: proc "contextless" (m: ast.Member_Expr) -> ast.Chain_Elem {
	switch v in m {
	case ^ast.Computed_Member_Expr:
		return v if v != nil else nil
	case ^ast.Static_Member_Expr:
		return v if v != nil else nil
	case ^ast.Private_Field_Expr:
		return v if v != nil else nil
	}
	return nil
}

@(require_results)
decl_to_stmt :: #force_inline proc "contextless" (d: ast.Decl) -> ast.Stmt {
	return ast.decl_to_stmt(d)
}

@(require_results)
ts_type_name_span :: proc "contextless" (n: ast.Ts_Type_Name) -> sp.Span {
	switch v in n {
	case ^ast.Ident_Ref:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.Ts_Qualified_Name:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.This_Expr:
		return v.span if v != nil else sp.SPAN_NONE
	}
	return sp.SPAN_NONE
}

@(require_results)
ts_type_query_expr_name_span :: proc "contextless" (n: ast.Ts_Type_Query_Expr_Name) -> sp.Span {
	switch v in n {
	case ^ast.Ident_Ref:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.Ts_Qualified_Name:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.This_Expr:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.Ts_Import_Type:
		return v.span if v != nil else sp.SPAN_NONE
	}
	return sp.SPAN_NONE
}

@(require_results)
ts_import_type_qualifier_span :: proc "contextless" (q: ast.Ts_Import_Type_Qualifier) -> sp.Span {
	switch v in q {
	case ^ast.Ident_Name:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.Ts_Import_Type_Qualified_Name:
		return v.span if v != nil else sp.SPAN_NONE
	}
	return sp.SPAN_NONE
}

@(require_results)
ts_type_predicate_name_span :: proc "contextless" (n: ast.Ts_Type_Predicate_Name) -> sp.Span {
	switch v in n {
	case ^ast.Ident_Name:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.Ts_This_Type:
		return v.span if v != nil else sp.SPAN_NONE
	}
	return sp.SPAN_NONE
}

@(require_results)
ts_literal_span :: proc "contextless" (l: ast.Ts_Literal) -> sp.Span {
	switch v in l {
	case ^ast.Boolean_Literal:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.Numeric_Literal:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.BigInt_Literal:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.String_Literal:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.Template_Literal:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.Unary_Expr:
		return v.span if v != nil else sp.SPAN_NONE
	}
	return sp.SPAN_NONE
}

@(require_results)
ts_enum_member_name_span :: proc "contextless" (n: ast.Ts_Enum_Member_Name) -> sp.Span {
	switch v in n {
	case ^ast.Ident_Name:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.String_Literal:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.Template_Literal:
		return v.span if v != nil else sp.SPAN_NONE
	}
	return sp.SPAN_NONE
}

@(require_results)
ts_module_decl_name_span :: proc "contextless" (n: ast.Ts_Module_Decl_Name) -> sp.Span {
	switch v in n {
	case ^ast.Binding_Ident:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.String_Literal:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.Ident_Name:
		return v.span if v != nil else sp.SPAN_NONE
	}
	return sp.SPAN_NONE
}

@(require_results)
ts_module_decl_body_span :: proc "contextless" (b: ast.Ts_Module_Decl_Body) -> sp.Span {
	switch v in b {
	case ^ast.Ts_Module_Declaration:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.Ts_Module_Block:
		return v.span if v != nil else sp.SPAN_NONE
	}
	return sp.SPAN_NONE
}

@(require_results)
ts_module_ref_span :: proc "contextless" (r: ast.Ts_Module_Ref) -> sp.Span {
	switch v in r {
	case ^ast.Ident_Ref:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.Ts_Qualified_Name:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.Ts_External_Module_Reference:
		return v.span if v != nil else sp.SPAN_NONE
	}
	return sp.SPAN_NONE
}
