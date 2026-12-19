#+vet explicit-allocators
package examples

import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import "mimir:syntax"

// Formatter options; zero value {} uses 2-space indentation and normalizes unescaped strings to double quotes.
Format_Config :: struct {
	indent_spaces: int,
}

// Parse with `omit_parens = false` and `attach_comments = true`, then emit normalized JS preserving
// leading/trailing/dangling comments, blank lines (via `source.has_blank_line_between`),
// parenthesized expressions, and lossless literal metadata (`String_Lit_Flags`, `Numeric_Base`).
@(require_results)
format_source :: proc(
	a: ^arena.Arena,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	cfg: Format_Config = {},
) -> (
	output: string,
	ok: bool,
) {
	parse_res := parser.parse(
		a,
		sf,
		bag,
		parser.Parse_Options{
			omit_parens     = false,
			attach_comments = true,
		},
	)
	if parse_res.program == nil || parse_res.has_errors || parse_res.has_fatal_error {
		return "", false
	}

	alloc := arena.allocator(a)
	sb: strings.Builder
	strings.builder_init(&sb, alloc)

	indent_width := cfg.indent_spaces if cfg.indent_spaces > 0 else 2
	f := _Formatter{
		sf           = sf,
		prog         = parse_res.program,
		sb           = &sb,
		indent_width = indent_width,
	}

	_emit_stmt_list(&f, parse_res.program.body, rawptr(parse_res.program), 0)
	return strings.to_string(sb), true
}

// --- Minimal Normalized AST + Comment Printer ---

@(private = "file")
_Formatter :: struct {
	sf:           ^source.Source_File,
	prog:         ^ast.Program,
	sb:           ^strings.Builder,
	indent_width: int,
}

@(private = "file")
_write_indent :: proc(f: ^_Formatter, level: int) {
	for _ in 0 ..< level * f.indent_width {
		strings.write_byte(f.sb, ' ')
	}
}

@(private = "file")
_comment_text :: proc(f: ^_Formatter, idx: u32) -> string {
	c := f.prog.comments[idx]
	txt, _ := source.slice(f.sf, c.span)
	return txt
}

@(private = "file")
_emit_stmt_list :: proc(f: ^_Formatter, stmts: []ast.Stmt, container_ptr: rawptr, level: int) {
	tbl := &f.prog.comment_table

	if len(stmts) == 0 {
		// Emit dangling comments attached to an empty block/program.
		dangling := ast.node_comments(tbl, container_ptr, .Dangling)
		for idx in dangling {
			_write_indent(f, level)
			strings.write_string(f.sb, _comment_text(f, idx))
			strings.write_byte(f.sb, '\n')
		}
		return
	}

	prev_end: u32 = 0
	for stmt, i in stmts {
		ptr := ast.stmt_rawptr(stmt)
		sp_stmt := ast.stmt_span(stmt)
		leading := ast.node_comments(tbl, ptr, .Leading)
		trailing := ast.node_comments(tbl, ptr, .Trailing)

		// Preserve at most one blank line between statements using mimir:source SIMD blank-line check.
		cur_start := sp_stmt.start
		if len(leading) > 0 {
			cur_start = f.prog.comments[leading[0]].span.start
		}
		if i > 0 && source.has_blank_line_between(f.sf, prev_end, cur_start) {
			strings.write_byte(f.sb, '\n')
		}

		// Leading comments attached to this statement.
		for idx, ci in leading {
			if ci > 0 {
				prev_c := f.prog.comments[leading[ci - 1]]
				cur_c := f.prog.comments[idx]
				if source.has_blank_line_between(f.sf, prev_c.span.end, cur_c.span.start) {
					strings.write_byte(f.sb, '\n')
				}
			}
			_write_indent(f, level)
			strings.write_string(f.sb, _comment_text(f, idx))
			strings.write_byte(f.sb, '\n')
		}

		_write_indent(f, level)
		_emit_stmt(f, stmt, level)

		// Trailing comments: inline if on same line (`!Preceded_By_Newline`), else on next line.
		last_end := sp_stmt.end
		for idx in trailing {
			c := f.prog.comments[idx]
			if .Preceded_By_Newline in c.flags {
				strings.write_byte(f.sb, '\n')
				_write_indent(f, level)
				strings.write_string(f.sb, _comment_text(f, idx))
			} else {
				strings.write_byte(f.sb, ' ')
				strings.write_string(f.sb, _comment_text(f, idx))
			}
			last_end = max(last_end, c.span.end)
		}

		strings.write_byte(f.sb, '\n')
		prev_end = last_end
	}
}

@(private = "file")
_emit_stmt :: proc(f: ^_Formatter, stmt: ast.Stmt, level: int) {
	#partial switch s in stmt {
	case ^ast.Variable_Declaration:
		switch s.kind {
		case .Var:
			strings.write_string(f.sb, "var ")
		case .Let:
			strings.write_string(f.sb, "let ")
		case .Const:
			strings.write_string(f.sb, "const ")
		case .Using:
			strings.write_string(f.sb, "using ")
		case .Await_Using:
			strings.write_string(f.sb, "await using ")
		}
		for decl, i in s.declarations {
			if i > 0 {
				strings.write_string(f.sb, ", ")
			}
			_emit_pattern(f, decl.binding)
			if decl.init != nil {
				strings.write_string(f.sb, " = ")
				_emit_expr(f, decl.init)
			}
		}
		strings.write_byte(f.sb, ';')

	case ^ast.Expr_Stmt:
		_emit_expr(f, s.expression)
		strings.write_byte(f.sb, ';')

	case ^ast.Return_Stmt:
		strings.write_string(f.sb, "return")
		if s.argument != nil {
			strings.write_byte(f.sb, ' ')
			_emit_expr(f, s.argument)
		}
		strings.write_byte(f.sb, ';')

	case ^ast.Block_Stmt:
		_emit_block(f, s.body, rawptr(s), level)

	case ^ast.Function_Node:
		if .Async in s.flags {
			strings.write_string(f.sb, "async ")
		}
		strings.write_string(f.sb, "function")
		if .Generator in s.flags {
			strings.write_byte(f.sb, '*')
		}
		if s.name != nil {
			strings.write_byte(f.sb, ' ')
			strings.write_string(f.sb, s.name.name)
		}
		strings.write_byte(f.sb, '(')
		if s.params != nil {
			for p, i in s.params.items {
				if i > 0 {
					strings.write_string(f.sb, ", ")
				}
				_emit_pattern(f, p.pattern)
				if p.initializer != nil {
					strings.write_string(f.sb, " = ")
					_emit_expr(f, p.initializer)
				}
			}
		}
		strings.write_string(f.sb, ") ")
		if s.body != nil {
			_emit_block(f, s.body.statements, rawptr(s.body), level)
		} else {
			strings.write_string(f.sb, "{}")
		}

	case ^ast.If_Stmt:
		strings.write_string(f.sb, "if (")
		_emit_expr(f, s.test)
		strings.write_string(f.sb, ") ")
		_emit_stmt(f, s.consequent, level)
		if s.alternate != nil {
			strings.write_string(f.sb, " else ")
			_emit_stmt(f, s.alternate, level)
		}

	case:
		// Fallback for remaining statements: preserve exact source slice.
		if raw, ok := source.slice(f.sf, ast.stmt_span(stmt)); ok {
			strings.write_string(f.sb, raw)
		}
	}
}

@(private = "file")
_emit_block :: proc(f: ^_Formatter, body: []ast.Stmt, ptr: rawptr, level: int) {
	dangling := ast.node_comments(&f.prog.comment_table, ptr, .Dangling)
	if len(body) == 0 && len(dangling) == 0 {
		strings.write_string(f.sb, "{}")
		return
	}
	strings.write_string(f.sb, "{\n")
	_emit_stmt_list(f, body, ptr, level + 1)
	_write_indent(f, level)
	strings.write_byte(f.sb, '}')
}

@(private = "file")
_emit_pattern :: proc(f: ^_Formatter, p: ast.Binding_Pattern) {
	#partial switch b in p {
	case ^ast.Binding_Ident:
		strings.write_string(f.sb, b.name)
	case:
		if raw, ok := source.slice(f.sf, ast.pattern_span(p)); ok {
			strings.write_string(f.sb, raw)
		}
	}
}

@(private = "file")
_emit_expr :: proc(f: ^_Formatter, expr: ast.Expr) {
	#partial switch e in expr {
	case ^ast.Ident_Ref:
		strings.write_string(f.sb, e.name)

	case ^ast.Boolean_Literal:
		strings.write_string(f.sb, "true" if e.value else "false")

	case ^ast.Null_Literal:
		strings.write_string(f.sb, "null")

	case ^ast.String_Literal:
		// Lossless String_Lit_Flags: normalize simple single-quoted literals to double quotes
		// without re-scanning when no escapes or embedded double quotes are present.
		val := string(e.value)
		can_normalize :=
			(.Single_Quote in e.flags) &&
			!(.Has_Escapes in e.flags) &&
			!(.Has_Lone_Surrogate in e.flags) &&
			strings.index_byte(val, '"') < 0
		if can_normalize {
			strings.write_byte(f.sb, '"')
			strings.write_string(f.sb, val)
			strings.write_byte(f.sb, '"')
		} else {
			strings.write_string(f.sb, e.raw)
		}

	case ^ast.Numeric_Literal:
		// Lossless Numeric_Base & Numeric_Lit_Flags: normalize hex prefix `0X` -> `0x` while
		// preserving separators and non-decimal radix formatting.
		if e.base == .Hex && len(e.raw) >= 2 && e.raw[1] == 'X' {
			strings.write_string(f.sb, "0x")
			strings.write_string(f.sb, e.raw[2:])
		} else if e.base == .Binary && len(e.raw) >= 2 && e.raw[1] == 'B' {
			strings.write_string(f.sb, "0b")
			strings.write_string(f.sb, e.raw[2:])
		} else {
			strings.write_string(f.sb, e.raw)
		}

	case ^ast.Paren_Expr:
		// Preserved automatically because `Parse_Options.omit_parens == false`.
		strings.write_byte(f.sb, '(')
		_emit_expr(f, e.expression)
		strings.write_byte(f.sb, ')')

	case ^ast.Binary_Expr:
		_emit_expr(f, e.left)
		strings.write_byte(f.sb, ' ')
		strings.write_string(f.sb, syntax.BINARY_OP_STR[e.op])
		strings.write_byte(f.sb, ' ')
		_emit_expr(f, e.right)

	case ^ast.Logical_Expr:
		_emit_expr(f, e.left)
		strings.write_byte(f.sb, ' ')
		strings.write_string(f.sb, syntax.LOGICAL_OP_STR[e.op])
		strings.write_byte(f.sb, ' ')
		_emit_expr(f, e.right)

	case ^ast.Call_Expr:
		_emit_expr(f, e.callee)
		strings.write_byte(f.sb, '(')
		for arg, i in e.arguments {
			if i > 0 {
				strings.write_string(f.sb, ", ")
			}
			if a, is_spread := arg.(^ast.Spread_Element); is_spread {
				strings.write_string(f.sb, "...")
				_emit_expr(f, a.argument)
			} else if a, is_expr := ast.argument_as_expr(arg); is_expr {
				_emit_expr(f, a)
			}
		}
		strings.write_byte(f.sb, ')')

	case:
		if raw, ok := source.slice(f.sf, ast.expr_span(expr)); ok {
			strings.write_string(f.sb, raw)
		}
	}
}
