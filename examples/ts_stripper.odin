#+vet explicit-allocators
package examples

import "core:mem"
import "core:slice"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"

// Result of zero-codegen erasable TypeScript stripping.
Strip_Result :: struct {
	js_source:           string,
	edits_applied:       int,
	has_parse_errors:    bool,
	has_non_erasable_ts: bool,
	edit_err:            source.Edit_Error,
}

// Strip erasable TypeScript syntax directly via AST spans + source.apply_edits (zero codegen).
// Rejects non-erasable constructs (e.g. `enum`, parameter properties, instantiated namespaces)
// in O(1) via `syntax.Program_Flag.Has_Non_Erasable_Ts`.
@(require_results)
strip_typescript :: proc(
	a: ^arena.Arena,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
) -> Strip_Result {
	alloc := arena.allocator(a)
	parse_res := parser.parse(a, sf, bag)
	prog := parse_res.program
	if prog == nil || parse_res.has_errors || parse_res.has_fatal_error {
		return Strip_Result{has_parse_errors = true}
	}

	if syntax.Program_Flag.Has_Non_Erasable_Ts in prog.flags {
		diag.bag_push(
			bag,
			diag.Diagnostic{
				span      = prog.span,
				source_id = sf.id,
				code      = diag.DIAG_T_NON_ERASABLE_SYNTAX,
				severity  = .Error,
				tag       = "non_erasable_ts",
				hint      = "rewrite_enum_or_param_property",
			},
		)
		return Strip_Result{has_non_erasable_ts = true}
	}

	raw_edits := make([dynamic]source.Text_Edit, 0, 32, alloc)
	collector := _Ts_Strip_Collector{
		src         = sf.text,
		base_offset = sf.desc.base_offset,
		edits       = &raw_edits,
	}

	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &collector)
	visitor := ast.Visitor{enter_node = _ts_strip_enter}
	ast.walk_program(prog, &visitor, &wctx)

	edits := _coalesce_deletions(raw_edits[:], alloc)
	js_out, edit_err := source.apply_edits(sf.text, edits, alloc, sf.desc.base_offset)
	return Strip_Result{
		js_source     = js_out,
		edits_applied = len(edits),
		edit_err      = edit_err,
	}
}

// --- Erasable-TS Span Collector ---

@(private = "file")
_Ts_Strip_Collector :: struct {
	src:         string,
	base_offset: u32,
	edits:       ^[dynamic]source.Text_Edit,
}

@(private = "file")
_push_del :: proc(c: ^_Ts_Strip_Collector, host_start, host_end: u32) {
	if host_end <= host_start {
		return
	}
	_, _ = append(c.edits, source.Text_Edit{replacement = "", span = sp.from_bounds(host_start, host_end)})
}

@(private = "file")
_local_of :: #force_inline proc "contextless" (c: ^_Ts_Strip_Collector, host_off: u32) -> int {
	if host_off < c.base_offset {
		return 0
	}
	return min(int(host_off - c.base_offset), len(c.src))
}

@(private = "file")
_skip_ws_fwd :: proc "contextless" (c: ^_Ts_Strip_Collector, host_off: u32) -> u32 {
	i := _local_of(c, host_off)
	for i < len(c.src) && (c.src[i] == ' ' || c.src[i] == '\t' || c.src[i] == '\r' || c.src[i] == '\n') {
		i += 1
	}
	return c.base_offset + u32(i)
}

@(private = "file")
_skip_ws_bwd :: proc "contextless" (c: ^_Ts_Strip_Collector, host_off: u32) -> u32 {
	i := _local_of(c, host_off)
	for i > 0 && (c.src[i - 1] == ' ' || c.src[i - 1] == '\t' || c.src[i - 1] == '\r' || c.src[i - 1] == '\n') {
		i -= 1
	}
	return c.base_offset + u32(i)
}

@(private = "file")
_byte_at :: #force_inline proc "contextless" (c: ^_Ts_Strip_Collector, host_off: u32) -> (u8, bool) {
	if host_off < c.base_offset {
		return 0, false
	}
	idx := int(host_off - c.base_offset)
	if idx >= len(c.src) {
		return 0, false
	}
	return c.src[idx], true
}

@(private = "file")
_delete_with_adjacent_comma :: proc(c: ^_Ts_Strip_Collector, start, end: u32) {
	del_start := start
	del_end := end
	before := _skip_ws_bwd(c, del_start)
	if before > c.base_offset {
		if b, ok := _byte_at(c, before - 1); ok && b == ',' {
			del_start = before - 1
			_push_del(c, del_start, del_end)
			return
		}
	}
	after := _skip_ws_fwd(c, del_end)
	if b, ok := _byte_at(c, after); ok && b == ',' {
		del_end = after + 1
	}
	_push_del(c, del_start, del_end)
}

@(private = "file")
_strip_leading_ts_modifiers :: proc(c: ^_Ts_Strip_Collector, start, limit: u32) {
	// Scan tokens in [start, limit) and delete TS-only modifier words (`public`, `private`,
	// `protected`, `readonly`, `override`, `abstract`, `declare`), keeping JS keywords like `static`/`async`.
	pos := _local_of(c, start)
	end := _local_of(c, limit)
	for pos < end {
		for pos < end && (c.src[pos] == ' ' || c.src[pos] == '\t' || c.src[pos] == '\r' || c.src[pos] == '\n') {
			pos += 1
		}
		if pos >= end {
			break
		}
		word_start := pos
		for pos < end && ((c.src[pos] >= 'a' && c.src[pos] <= 'z') || (c.src[pos] >= 'A' && c.src[pos] <= 'Z')) {
			pos += 1
		}
		if pos == word_start {
			pos += 1
			continue
		}
		word := c.src[word_start:pos]
		switch word {
		case "public", "private", "protected", "readonly", "override", "abstract", "declare":
			del_end := pos
			for del_end < end && (c.src[del_end] == ' ' || c.src[del_end] == '\t') {
				del_end += 1
			}
			_push_del(c, c.base_offset + u32(word_start), c.base_offset + u32(del_end))
		}
	}
}

@(private = "file")
_ts_strip_enter :: proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
	c := (^_Ts_Strip_Collector)(ctx.user_data)

	#partial switch n in node {
	case ^ast.Ts_Interface_Declaration, ^ast.Ts_Type_Alias_Declaration, ^ast.Ts_Module_Declaration, ^ast.Ts_Index_Signature:
		s := ast.node_span(node)
		_push_del(c, s.start, s.end)
		return .Skip_Children

	case ^ast.Ts_Type_Parameter_Declaration, ^ast.Ts_Type_Parameter_Instantiation:
		s := ast.node_span(node)
		_push_del(c, s.start, s.end)
		return .Skip_Children

	case ^ast.Ts_As_Expr:
		_push_del(c, ast.expr_span(n.expression).end, n.span.end)

	case ^ast.Ts_Satisfies_Expr:
		_push_del(c, ast.expr_span(n.expression).end, n.span.end)

	case ^ast.Ts_Non_Null_Expr:
		_push_del(c, ast.expr_span(n.expression).end, n.span.end)

	case ^ast.Ts_This_Parameter:
		del_end := n.span.end
		after := _skip_ws_fwd(c, del_end)
		if b, ok := _byte_at(c, after); ok && b == ',' {
			del_end = after + 1
		}
		_push_del(c, n.span.start, del_end)
		return .Skip_Children

	case ^ast.Import_Declaration:
		if n.import_kind == .Type {
			_push_del(c, n.span.start, n.span.end)
			return .Skip_Children
		}

	case ^ast.Import_Specifier:
		if n.import_kind == .Type {
			_delete_with_adjacent_comma(c, n.span.start, n.span.end)
			return .Skip_Children
		}

	case ^ast.Export_Named_Declaration:
		if n.export_kind == .Type {
			_push_del(c, n.span.start, n.span.end)
			return .Skip_Children
		}

	case ^ast.Export_From_Declaration:
		if n.export_kind == .Type {
			_push_del(c, n.span.start, n.span.end)
			return .Skip_Children
		}

	case ^ast.Export_All_Declaration:
		if n.export_kind == .Type {
			_push_del(c, n.span.start, n.span.end)
			return .Skip_Children
		}

	case ^ast.Export_Specifier:
		if n.export_kind == .Type {
			_delete_with_adjacent_comma(c, n.span.start, n.span.end)
			return .Skip_Children
		}

	case ^ast.Export_Declaration:
		if n.export_kind == .Type {
			_push_del(c, n.span.start, n.span.end)
			return .Skip_Children
		}
		#partial switch d in n.declaration {
		case ^ast.Ts_Interface_Declaration, ^ast.Ts_Type_Alias_Declaration, ^ast.Ts_Module_Declaration:
			_push_del(c, n.span.start, n.span.end)
			return .Skip_Children
		case ^ast.Variable_Declaration:
			if d != nil && d.declare {
				_push_del(c, n.span.start, n.span.end)
				return .Skip_Children
			}
		case ^ast.Function_Node:
			if d != nil && (.Declare in d.flags || d.body == nil) {
				_push_del(c, n.span.start, n.span.end)
				return .Skip_Children
			}
		case ^ast.Class_Node:
			if d != nil && .Declare in d.flags {
				_push_del(c, n.span.start, n.span.end)
				return .Skip_Children
			}
		}

	case ^ast.Export_Default_Declaration:
		if _, is_iface := n.declaration.(^ast.Ts_Interface_Declaration); is_iface {
			_push_del(c, n.span.start, n.span.end)
			return .Skip_Children
		}

	case ^ast.Variable_Declaration:
		if n.declare {
			_push_del(c, n.span.start, n.span.end)
			return .Skip_Children
		}

	case ^ast.Variable_Declarator:
		if n.definite {
			mark := _skip_ws_fwd(c, ast.pattern_span(n.binding).end)
			if b, ok := _byte_at(c, mark); ok && b == '!' {
				_push_del(c, mark, mark + 1)
			}
		}
		if n.type_annotation != nil {
			_push_del_type_ann(c, n.type_annotation)
		}

	case ^ast.Catch_Param:
		if n.type_annotation != nil {
			_push_del_type_ann(c, n.type_annotation)
		}

	case ^ast.Function_Node:
		if .Declare in n.flags || n.body == nil {
			_push_del(c, n.span.start, n.span.end)
			return .Skip_Children
		}
		if n.return_type != nil {
			_push_del_type_ann(c, n.return_type)
		}

	case ^ast.Arrow_Function_Expr:
		if n.return_type != nil {
			_push_del_type_ann(c, n.return_type)
		}

	case ^ast.Formal_Parameter_Rest:
		if n.type_annotation != nil {
			_push_del_type_ann(c, n.type_annotation)
		}

	case ^ast.Accessor_Property:
		if n.type_annotation != nil {
			_push_del_type_ann(c, n.type_annotation)
		}

	case ^ast.Class_Node:
		if .Declare in n.flags {
			_push_del(c, n.span.start, n.span.end)
			return .Skip_Children
		}
		if .Abstract in n.flags {
			_strip_leading_ts_modifiers(c, n.span.start, n.body.span.start)
		}
		if len(n.implements) > 0 {
			first_impl := n.implements[0]
			last_impl := n.implements[len(n.implements) - 1]
			if first_impl != nil && last_impl != nil {
				kw_end := _skip_ws_bwd(c, first_impl.span.start)
				kw_len := u32(len("implements"))
				if kw_end >= c.base_offset + kw_len {
					local_start := int(kw_end - kw_len - c.base_offset)
					local_end := int(kw_end - c.base_offset)
					if c.src[local_start:local_end] == "implements" {
						_push_del(c, kw_end - kw_len, last_impl.span.end)
					}
				}
			}
		}

	case ^ast.Property_Definition:
		if .Declare in n.flags || .Abstract in n.flags {
			_push_del(c, n.span.start, n.span.end)
			return .Skip_Children
		}
		key_sp := ast.property_key_span(n.key)
		if n.accessibility != .None || (n.flags & {.Readonly, .Override}) != {} {
			_strip_leading_ts_modifiers(c, n.span.start, key_sp.start)
		}
		if .Definite in n.flags || .Optional in n.flags {
			mark := _skip_ws_fwd(c, key_sp.end)
			if b, ok := _byte_at(c, mark); ok && (b == '!' || b == '?') {
				_push_del(c, mark, mark + 1)
			}
		}
		if n.type_annotation != nil {
			_push_del_type_ann(c, n.type_annotation)
		}

	case ^ast.Method_Definition:
		if .Abstract in n.flags || n.value == nil || n.value.body == nil {
			_push_del(c, n.span.start, n.span.end)
			return .Skip_Children
		}
		key_sp := ast.property_key_span(n.key)
		if n.accessibility != .None || .Override in n.flags {
			_strip_leading_ts_modifiers(c, n.span.start, key_sp.start)
		}
		if .Optional in n.flags {
			mark := _skip_ws_fwd(c, key_sp.end)
			if b, ok := _byte_at(c, mark); ok && b == '?' {
				_push_del(c, mark, mark + 1)
			}
		}

	case ^ast.Formal_Parameter:
		if .Optional in n.flags {
			mark := _skip_ws_fwd(c, ast.pattern_span(n.pattern).end)
			if b, ok := _byte_at(c, mark); ok && b == '?' {
				_push_del(c, mark, mark + 1)
			}
		}
		if n.type_annotation != nil {
			_push_del_type_ann(c, n.type_annotation)
		}
	}

	return .Continue
}

@(private = "file")
_push_del_type_ann :: proc(c: ^_Ts_Strip_Collector, ty: ast.Ts_Type) {
	ts := ast.ts_type_span(ty)
	if !sp.is_valid(ts) {
		return
	}
	del_start := ts.start
	before := _skip_ws_bwd(c, del_start)
	if before > c.base_offset {
		if b, ok := _byte_at(c, before - 1); ok && b == ':' {
			del_start = before - 1
		}
	}
	_push_del(c, del_start, ts.end)
}

@(private = "file")
_coalesce_deletions :: proc(edits: []source.Text_Edit, alloc: mem.Allocator) -> []source.Text_Edit {
	if len(edits) == 0 {
		return nil
	}
	sorted := make([]source.Text_Edit, len(edits), alloc)
	copy(sorted, edits)
	slice.sort_by(sorted, proc(a, b: source.Text_Edit) -> bool {
		if a.span.start != b.span.start {
			return a.span.start < b.span.start
		}
		return a.span.end > b.span.end
	})

	out := make([dynamic]source.Text_Edit, 0, len(sorted), alloc)
	for ed in sorted {
		if len(out) == 0 {
			_, _ = append(&out, ed)
			continue
		}
		last := &out[len(out) - 1]
		if ed.span.start <= last.span.end {
			if ed.span.end > last.span.end {
				last.span.end = ed.span.end
			}
		} else {
			_, _ = append(&out, ed)
		}
	}
	return out[:]
}
