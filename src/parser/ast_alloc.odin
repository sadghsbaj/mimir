#+vet explicit-allocators
#+private
package parser

import "mimir:arena"
import "mimir:ast"
import "mimir:lexer"
import "mimir:syntax"

// Allocate the next dense parser Node_Id (Program is 0; all subsequent nodes are 1..node_count-1).
@(require_results)
next_id :: #force_inline proc "contextless" (p: ^Parser) -> syntax.Node_Id {
	id := syntax.Node_Id(p.next_node_id)
	p.next_node_id += 1
	return id
}

// Allocate an AST node in p.a, assign a dense Node_Id, record kind in present_kinds,
// and initialize all semantic ID fields (scope_id/symbol_id/reference_id/label_id/class_id) to *_ID_NONE.
@(require_results)
alloc_node :: proc(p: ^Parser, val: $T, kind: ast.Ast_Kind) -> ^T {
	node, _ := arena.alloc_clone(p.a, val)
	node.id = next_id(p)
	p.present_kinds += {kind}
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
		T == ast.Static_Block {
		node.scope_id = syntax.SCOPE_ID_NONE
	} else when T == ast.Class_Node {
		node.scope_id = syntax.SCOPE_ID_NONE
		node.class_id = syntax.CLASS_ID_NONE
	}
	return node
}

// Clone a temporary slice/buffer into a single exact-sized slice in p.a (returns nil if empty).
@(require_results)
alloc_slice_from_buf :: proc(p: ^Parser, items: []$T) -> []T {
	if len(items) == 0 {
		return nil
	}
	out, _ := arena.alloc_slice_clone(p.a, items)
	return out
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

// Consume and mark any leading /*@__PURE__*/ comments attached to the current call/new expression.
@(require_results)
take_pure_comment :: proc "contextless" (p: ^Parser) -> bool {
	if start, end, ok := lexer.trivia_previous_token_pure_comments(&p.lex.trivia); ok {
		lexer.trivia_mark_pure_comments_applied(&p.lex.trivia, start, end)
		return true
	}
	return false
}

// Consume and mark any leading /*@__NO_SIDE_EFFECTS__*/ comments attached to a function/arrow declaration.
@(require_results)
take_no_side_effects_comment :: proc "contextless" (p: ^Parser) -> bool {
	if start, end, ok := lexer.trivia_previous_token_no_side_effects_comments(&p.lex.trivia); ok {
		lexer.trivia_mark_no_side_effects_comments_applied(&p.lex.trivia, start, end)
		return true
	}
	return false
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
