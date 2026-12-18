#+vet explicit-allocators
#+private
package parser

import "base:intrinsics"
import "core:mem"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import sp "mimir:span"
import "mimir:syntax"

// Stack-backed list buffer for common short AST lists (<= N items: zero intermediate arena growth
// and zero stack zeroing of unused inline slots via `= ---` + `small_buf_init`; > N items spills
// seamlessly into an arena-backed `[dynamic]T`).
Small_Buf :: struct($T: typeid, $N: int = 4) {
	len:      int,
	spilled:  bool,
	overflow: [dynamic]T,
	inline:   [N]T,
}

small_buf_init :: #force_inline proc "contextless" (b: ^Small_Buf($T, $N)) {
	b.len = 0
	b.spilled = false
}

small_buf_push :: #force_inline proc(b: ^Small_Buf($T, $N), item: T, alloc: mem.Allocator) {
	if intrinsics.likely(!b.spilled) {
		if intrinsics.likely(b.len < N) {
			b.inline[b.len] = item
			b.len += 1
			return
		}
		_small_buf_spill(b, item, alloc)
		return
	}
	_, _ = append(&b.overflow, item)
}

@(private = "file", cold)
_small_buf_spill :: proc(b: ^Small_Buf($T, $N), item: T, alloc: mem.Allocator) {
	b.overflow, _ = make([dynamic]T, 0, max(N * 2, 8), alloc)
	_, _ = append(&b.overflow, ..b.inline[:b.len])
	_, _ = append(&b.overflow, item)
	b.spilled = true
}

@(require_results)
small_buf_len :: #force_inline proc "contextless" (b: ^Small_Buf($T, $N)) -> int {
	if intrinsics.unlikely(b.spilled) {
		return len(b.overflow)
	}
	return b.len
}

small_buf_truncate :: proc(b: ^Small_Buf($T, $N), new_len: int) {
	if b.spilled {
		if len(b.overflow) > new_len {
			resize(&b.overflow, new_len)
		}
		return
	}
	if b.len > new_len {
		b.len = new_len
	}
}

small_buf_append_slice :: proc(b: ^Small_Buf($T, $N), items: []T, alloc: mem.Allocator) {
	for item in items {
		small_buf_push(b, item, alloc)
	}
}

@(require_results)
small_buf_slice :: #force_inline proc "contextless" (b: ^Small_Buf($T, $N)) -> []T {
	if intrinsics.unlikely(b.spilled) {
		return b.overflow[:]
	}
	return b.inline[:b.len]
}

@(require_results)
small_buf_finish :: #force_inline proc(p: ^Parser, b: ^Small_Buf($T, $N)) -> []T {
	if intrinsics.unlikely(b.spilled) {
		if len(b.overflow) == 0 {
			return nil
		}
		return b.overflow[:]
	}
	if b.len == 0 {
		return nil
	}
	return alloc_slice_from_buf(p, b.inline[:b.len])
}

// Allocate the next dense parser Node_Id (Program is 0; all subsequent nodes are 1..node_count-1).
@(require_results)
next_id :: #force_inline proc "contextless" (p: ^Parser) -> syntax.Node_Id {
	id := syntax.Node_Id(p.next_node_id)
	p.next_node_id += 1
	return id
}

// Immutable 256-byte zeroed sink returned by alloc_node ONLY after p.oom_hit is set so in-flight
// recursive frames can safely unwind without nil dereferences; never written to and never escapes parse.
@(private = "file", rodata)
_OOM_ZERO_SINK := [32]u64{}

// Record arena exhaustion (idempotent): marks p.oom_hit and emits fatal DIAG_X_ENGINE_OOM.
@(cold)
handle_oom :: #force_no_inline proc(p: ^Parser) {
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

// Allocate an AST node in p.a, assign a dense Node_Id, record kind in present_kinds,
// and initialize all semantic ID fields (scope_id/symbol_id/reference_id/label_id/class_id) to *_ID_NONE.
// On arena exhaustion, triggers handle_oom(p) and returns the read-only zeroed unwind sink (which never escapes parse).
@(require_results)
alloc_node :: #force_inline proc(p: ^Parser, val: $T, $KIND: ast.Ast_Kind) -> ^T {
	#assert(size_of(T) <= size_of(_OOM_ZERO_SINK))
	#assert(align_of(T) <= align_of(type_of(_OOM_ZERO_SINK)))
	node, _ := arena.alloc_uninit(p.a, T)
	if intrinsics.likely(node != nil) {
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
	handle_oom(p)
	return (^T)(&_OOM_ZERO_SINK[0])
}

// Clone a temporary slice/buffer into a single exact-sized slice in p.a (returns nil if empty or OOM).
@(require_results)
alloc_slice_from_buf :: #force_inline proc(p: ^Parser, items: []$T) -> []T {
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
to_ast_comments :: proc(p: ^Parser) -> []ast.Comment {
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
	if intrinsics.unlikely(p.lex.trivia.annotation_comments.ends[0] != 0) {
		return p.lex.trivia.annotation_comments.starts[0], p.lex.trivia.annotation_comments.ends[0], true
	}
	return 0, 0, false
}

// Peek any leading /*@__NO_SIDE_EFFECTS__*/ comments attached to the current token without marking applied.
@(require_results)
peek_no_side_effects_comment :: #force_inline proc "contextless" (p: ^Parser) -> (start, end: u32, ok: bool) {
	if intrinsics.unlikely(p.lex.trivia.annotation_comments.ends[1] != 0) {
		return p.lex.trivia.annotation_comments.starts[1], p.lex.trivia.annotation_comments.ends[1], true
	}
	return 0, 0, false
}

// Consume and mark any leading /*@__PURE__*/ comments attached to the current call/new expression.
@(require_results)
take_pure_comment :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	if intrinsics.unlikely(p.lex.trivia.annotation_comments.ends[0] != 0) {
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
	if intrinsics.unlikely(p.lex.trivia.annotation_comments.ends[1] != 0) {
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
