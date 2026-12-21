#+vet explicit-allocators
package fmt_css

import "core:mem"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_parser "mimir_css:parser"
import css_syntax "mimir_css:syntax"
import ir "mimir_fmt:ir"
import fmt_order "mimir_fmt:order"

// Default CSS dialects enabled by `format_css` so modern CSS, CSS Modules, Tailwind v4,
// and embedded `<style>` blocks (Svelte/Vue/Astro) format cleanly without false errors.
DEFAULT_CSS_DIALECTS :: css_syntax.Css_Dialect_Flags{
	.Css_Modules,
	.Vue_Scoped,
	.Svelte_Compat,
	.Tailwind_V4,
	.Custom_Media,
}

// Extended CSS formatter configuration bundling shared Doc-IR options, CSS dialects,
// and optional cascade-safe property ordering (`css_order == nil` disables sorting with zero overhead).
Css_Format_Options :: struct {
	base:      ir.Format_Options,
	dialects:  css_syntax.Css_Dialect_Flags,
	css_order: ^fmt_order.Css_Order_Config,
}

DEFAULT_CSS_FORMAT_OPTIONS :: Css_Format_Options{
	base      = ir.DEFAULT_FORMAT_OPTIONS,
	dialects  = DEFAULT_CSS_DIALECTS,
	css_order = nil,
}

// Formats CSS source using `mimir_css:parser` and the shared Wadler-Lindig Doc-IR (`mimir_fmt:ir`).
//
// Allocation contract:
// - If `out_arena != nil`, `res.output` is allocated in `out_arena`.
// - If `out_arena == nil`, `res.output` is allocated on `alloc` (caller owns it).
// - On CSS syntax errors, diagnostics are cloned into `diags` (if non-nil) and the call returns
//   `ir.Format_Result{ok = false, skipped_syntax_error = true}`.
@(require_results)
format_css :: proc(
	src: string,
	opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	out_arena: ^arena.Arena = nil,
	diags: ^diag.Diag_Bag = nil,
	source_id: sp.Source_Id = sp.SOURCE_ID_NONE,
	alloc: mem.Allocator = context.allocator,
	scratch_arena: ^arena.Arena = nil,
	css_order: ^fmt_order.Css_Order_Config = nil,
) -> ir.Format_Result {
	return format_css_with_dialects(src, opts, DEFAULT_CSS_DIALECTS, out_arena, diags, source_id, alloc, scratch_arena, css_order)
}

// Formats CSS source using a `Css_Format_Options` struct (zero `dialects` defaults to `DEFAULT_CSS_DIALECTS`).
@(require_results)
format_css_with_options :: proc(
	src: string,
	opts: Css_Format_Options = DEFAULT_CSS_FORMAT_OPTIONS,
	out_arena: ^arena.Arena = nil,
	diags: ^diag.Diag_Bag = nil,
	source_id: sp.Source_Id = sp.SOURCE_ID_NONE,
	alloc: mem.Allocator = context.allocator,
	scratch_arena: ^arena.Arena = nil,
) -> ir.Format_Result {
	dialects := opts.dialects if opts.dialects != {} else DEFAULT_CSS_DIALECTS
	return format_css_with_dialects(src, opts.base, dialects, out_arena, diags, source_id, alloc, scratch_arena, opts.css_order)
}

// Formats CSS source with explicit `dialects` (e.g., adding `.Allow_Line_Comments` for `.pcss`).
@(require_results)
format_css_with_dialects :: proc(
	src: string,
	opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	dialects: css_syntax.Css_Dialect_Flags = DEFAULT_CSS_DIALECTS,
	out_arena: ^arena.Arena = nil,
	diags: ^diag.Diag_Bag = nil,
	source_id: sp.Source_Id = sp.SOURCE_ID_NONE,
	alloc: mem.Allocator = context.allocator,
	scratch_arena: ^arena.Arena = nil,
	css_order: ^fmt_order.Css_Order_Config = nil,
) -> ir.Format_Result {
	if out_arena == nil && alloc.procedure == nil {
		_emit_fmt_error(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_OOM,
			"fmt.css.no_allocator",
			"either out_arena or alloc must be non-nil",
		)
		return ir.Format_Result{ok = false}
	}

	norm_opts := ir.normalize_format_options(opts)

	local_scratch: arena.Arena
	active_scratch: ^arena.Arena
	tmp: arena.Temp
	use_ext_scratch := scratch_arena != nil &&
		scratch_arena != out_arena &&
		(diags == nil || diags.allocator.data != rawptr(scratch_arena)) &&
		(out_arena != nil || alloc.data != rawptr(scratch_arena))
	if use_ext_scratch {
		active_scratch = scratch_arena
		tmp = arena.temp_begin(active_scratch)
	} else {
		if init_err := arena.init(&local_scratch, arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = 2 * mem.Megabyte,
			commit_size  = 64 * mem.Kilobyte,
		}); init_err != nil {
			_emit_fmt_error(
				diags,
				source_id,
				sp.SPAN_EMPTY,
				ir.DIAG_F_OOM,
				"fmt.css.oom",
				"failed to initialize formatter scratch arena",
			)
			return ir.Format_Result{ok = false}
		}
		active_scratch = &local_scratch
	}
	defer if use_ext_scratch {
		arena.temp_end(tmp)
	} else {
		arena.destroy(&local_scratch)
	}

	sf, sf_err := source.from_string(source_id, "<css>", src, {})
	if sf_err != nil {
		_emit_fmt_error(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_PARSE_ERROR,
			"fmt.css.source_too_large",
			"input exceeds maximum supported source length",
		)
		return ir.Format_Result{
			ok                   = false,
			skipped_syntax_error = true,
		}
	}

	parse_bag: diag.Diag_Bag
	parse_bag_ptr: ^diag.Diag_Bag = nil
	if diags != nil {
		if bag_err := diag.bag_init(&parse_bag, {}, arena.allocator(active_scratch)); bag_err != .None {
			_emit_fmt_error(
				diags,
				source_id,
				sp.SPAN_EMPTY,
				ir.DIAG_F_OOM,
				"fmt.css.oom",
				"failed to initialize diagnostic buffer",
			)
			return ir.Format_Result{ok = false}
		}
		parse_bag_ptr = &parse_bag
	}

	parse_opts := css_parser.Css_Parse_Options{
		source_opts     = css_syntax.Css_Source_Options{
			embedding = .Stylesheet,
			dialects  = dialects,
		},
		attach_comments = true,
	}

	parse_res := css_parser.parse(active_scratch, &sf, parse_bag_ptr, parse_opts)
	if parse_res.oom_hit {
		if diags != nil && parse_bag_ptr != nil && diags.allocator.procedure != nil {
			_ = diag.bag_merge_cloned(diags, parse_bag_ptr)
		}
		_emit_fmt_error(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_OOM,
			"fmt.css.oom",
			"arena exhausted while parsing CSS",
		)
		return ir.Format_Result{ok = false}
	}

	if parse_res.has_errors || parse_res.sheet == nil || css_ast.has_bogus_nodes(parse_res.sheet) {
		if diags != nil && parse_bag_ptr != nil && diags.allocator.procedure != nil {
			_ = diag.bag_merge_cloned(diags, parse_bag_ptr)
		}
		return ir.Format_Result{
			ok                   = false,
			skipped_syntax_error = true,
		}
	}

	sheet := parse_res.sheet
	comments_in := u32(len(sheet.comments))

	f := Formatter{
		src       = src,
		opts      = norm_opts,
		comments  = sheet.comments,
		css_order = css_order,
		a         = active_scratch,
	}

	est_cap := max(ir.DOC_DEFAULT_CAP, u32(min(len(src) / 2 + 64, 65536)))
	if !ir.doc_builder_init(&f.b, active_scratch, est_cap) {
		_emit_fmt_error(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_OOM,
			"fmt.css.oom",
			"failed to initialize Doc-IR builder",
		)
		return ir.Format_Result{
			comments_in = comments_in,
			ok          = false,
		}
	}

	_emit_stylesheet(&f, sheet)

	if f.b.oom_hit {
		_emit_fmt_error(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_OOM,
			"fmt.css.oom",
			"arena exhausted while building Doc-IR",
		)
		return ir.Format_Result{
			comments_in  = comments_in,
			comments_out = f.b.comment_count,
			ok           = false,
		}
	}

	comments_out := f.b.comment_count
	if comments_in != comments_out || f.comment_idx != len(f.comments) {
		_emit_fmt_error(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_COMMENT_LOSS,
			"fmt.css.comment_loss",
			"comment count mismatch between input and formatted output",
		)
		return ir.Format_Result{
			comments_in  = comments_in,
			comments_out = comments_out,
			ok           = false,
		}
	}

	output, print_ok := ir.doc_print(&f.b, norm_opts, out_arena, alloc, active_scratch)
	if !print_ok {
		_emit_fmt_error(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_OOM,
			"fmt.css.oom",
			"failed to print formatted CSS output",
		)
		return ir.Format_Result{
			comments_in  = comments_in,
			comments_out = comments_out,
			ok           = false,
		}
	}

	return ir.Format_Result{
		output       = output,
		comments_in  = comments_in,
		comments_out = comments_out,
		changed      = output != src,
		ok           = true,
	}
}

// =============================================================================
// Formatter State (Package-Private)
// =============================================================================

@(private = "package")
Formatter :: struct {
	src:         string,
	opts:        ir.Format_Options,
	comments:    []css_ast.Comment,
	comment_idx: int,
	css_order:   ^fmt_order.Css_Order_Config,
	a:           ^arena.Arena,
	b:           ir.Doc_Builder,
}

// =============================================================================
// Stylesheet & Block Emission
// =============================================================================

@(private = "file")
_emit_stylesheet :: proc(f: ^Formatter, sheet: ^css_ast.Stylesheet) {
	has_emitted := false
	prev_end: u32 = 0
	prev_compact := false

	for item in sheet.items {
		if f.b.oom_hit {
			return
		}
		if _, is_empty := item.(^css_ast.Empty_Stmt); is_empty {
			// Skip stray top-level semicolons unless preceded by a `mimir-fmt-ignore` comment.
			if !_has_pending_ignore_before(f, css_ast.block_item_span(item).start) {
				continue
			}
		}

		item_span := css_ast.block_item_span(item)
		cur_compact := _is_compact_statement_item(item)

		if !has_emitted {
			ignore_item := _emit_leading_comments(f, item_span.start, is_first = true)
			if ignore_item {
				_emit_ignored_span(f, item_span)
			} else {
				_emit_block_item(f, item)
			}
			prev_end = _emit_same_line_trailing_comments(f, item_span.end, u32(len(f.src)))
			has_emitted = true
			prev_compact = cur_compact
			continue
		}

		next_target := _next_target_start(f, item_span.start)
		want_blank := !(prev_compact && cur_compact) || ir.has_blank_line_between(f.src, prev_end, next_target)
		if want_blank {
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}

		ignore_item := _emit_leading_comments(f, item_span.start, is_first = false)
		if ignore_item {
			_emit_ignored_span(f, item_span)
		} else {
			_emit_block_item(f, item)
		}
		prev_end = _emit_same_line_trailing_comments(f, item_span.end, u32(len(f.src)))
		prev_compact = cur_compact
	}

	if !has_emitted {
		// Comment-only or empty stylesheet.
		_emit_comment_only_list(f, u32(len(f.src)))
		return
	}

	if f.comment_idx < len(f.comments) {
		_emit_eof_comments(f, prev_end)
	}
}

@(private = "file", require_results)
_is_compact_statement_item :: proc "contextless" (item: css_ast.Block_Item) -> bool {
	#partial switch v in item {
	case ^css_ast.Import_Rule,
	     ^css_ast.Charset_Rule,
	     ^css_ast.Namespace_Rule,
	     ^css_ast.Layer_Statement_Rule,
	     ^css_ast.Custom_Media_Rule,
	     ^css_ast.Css_Module_Value_Rule:
		return true
	case ^css_ast.Tailwind_At_Rule:
		return v != nil && !v.has_block
	case ^css_ast.Unknown_At_Rule:
		return v != nil && !v.has_block
	}
	return false
}

// Emits a block `{ ... }` containing `Block_Item`s (flattening `Nested_Declarations`).
@(private = "package")
emit_item_block :: proc(
	f: ^Formatter,
	block_span: sp.Span,
	items: []css_ast.Block_Item,
	sort_decls: bool = false,
) {
	if !sp.is_valid(block_span) {
		ir.doc_text(&f.b, " {}")
		return
	}

	// Flush any comments strictly before `{`.
	_, ended_nl := emit_inline_comments_before(f, block_span.start, space_before = true, space_after = false)

	// Check whether any real item exists inside the block.
	has_real := false
	for item in items {
		switch v in item {
		case ^css_ast.Empty_Stmt:
			if v != nil && _has_pending_ignore_before(f, v.span.start) {
				has_real = true
			}
		case ^css_ast.Nested_Declarations:
			if v != nil && len(v.declarations) > 0 {
				has_real = true
			}
		case ^css_ast.Declaration,
		     ^css_ast.Style_Rule,
		     ^css_ast.Media_Rule,
		     ^css_ast.Supports_Rule,
		     ^css_ast.Container_Rule,
		     ^css_ast.Scope_Rule,
		     ^css_ast.Starting_Style_Rule,
		     ^css_ast.Layer_Block_Rule,
		     ^css_ast.Document_Rule,
		     ^css_ast.Layer_Statement_Rule,
		     ^css_ast.Import_Rule,
		     ^css_ast.Namespace_Rule,
		     ^css_ast.Charset_Rule,
		     ^css_ast.Custom_Media_Rule,
		     ^css_ast.Keyframes_Rule,
		     ^css_ast.Property_Rule,
		     ^css_ast.Position_Try_Rule,
		     ^css_ast.View_Transition_Rule,
		     ^css_ast.Font_Face_Rule,
		     ^css_ast.Counter_Style_Rule,
		     ^css_ast.Color_Profile_Rule,
		     ^css_ast.Font_Palette_Values_Rule,
		     ^css_ast.Font_Feature_Values_Rule,
		     ^css_ast.Font_Feature_Block_Rule,
		     ^css_ast.Page_Rule,
		     ^css_ast.Page_Margin_Rule,
		     ^css_ast.Viewport_Rule,
		     ^css_ast.Function_Rule,
		     ^css_ast.Css_Module_Value_Rule,
		     ^css_ast.Tailwind_At_Rule,
		     ^css_ast.Unknown_At_Rule,
		     ^css_ast.Bogus_Rule,
		     ^css_ast.Bogus_Decl,
		     ^css_ast.Bogus_At_Rule:
			has_real = true
		}
		if has_real {
			break
		}
	}

	if !has_real {
		_emit_empty_block(f, block_span, ended_nl)
		return
	}

	close_pos := block_span.end - 1 if block_span.end > block_span.start else block_span.end
	first_start := _first_item_start(items, close_pos)

	ir.doc_text(&f.b, "{" if ended_nl else " {")
	had_open_comment, open_end := _emit_open_brace_trailing_comments(f, block_span.start + 1, first_start)

	ind := ir.doc_indent_begin(&f.b)
	if had_open_comment {
		next_target := _next_target_start(f, first_start)
		if ir.has_blank_line_between(f.src, open_end, next_target) {
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}
	} else {
		ir.doc_hardline(&f.b)
	}

	has_emitted := false
	prev_end := block_span.start + 1

	if f.css_order == nil || !sort_decls {
		for item in items {
			if f.b.oom_hit {
				break
			}
			if nd, is_nd := item.(^css_ast.Nested_Declarations); is_nd {
				if nd == nil {
					continue
				}
				for decl in nd.declarations {
					if decl == nil {
						continue
					}
					_emit_block_entry(f, decl, decl.span, close_pos, &has_emitted, &prev_end)
				}
				continue
			}
			if es, is_empty := item.(^css_ast.Empty_Stmt); is_empty {
				if es == nil || !_has_pending_ignore_before(f, es.span.start) {
					continue
				}
			}
			_emit_block_entry(f, item, css_ast.block_item_span(item), close_pos, &has_emitted, &prev_end)
		}
	} else {
		_emit_sorted_block_items(f, items, close_pos, &has_emitted, &prev_end)
	}

	_emit_block_trailing_comments(f, prev_end, close_pos)
	ir.doc_indent_end(&f.b, ind)
	ir.doc_hardline(&f.b)
	ir.doc_text(&f.b, "}")
}

// Emits a declaration-only block `{ decl; ... }` (used by `@property`, `@font-face`, `@keyframes` stops, etc.).
@(private = "package")
emit_decl_block :: proc(
	f: ^Formatter,
	block_span: sp.Span,
	decls: []^css_ast.Declaration,
	sort_decls: bool = false,
) {
	if !sp.is_valid(block_span) {
		ir.doc_text(&f.b, " {}")
		return
	}

	_, ended_nl := emit_inline_comments_before(f, block_span.start, space_before = true, space_after = false)

	if len(decls) == 0 {
		_emit_empty_block(f, block_span, ended_nl)
		return
	}

	close_pos := block_span.end - 1 if block_span.end > block_span.start else block_span.end
	first_start := decls[0].span.start if decls[0] != nil else close_pos

	ir.doc_text(&f.b, "{" if ended_nl else " {")
	had_open_comment, open_end := _emit_open_brace_trailing_comments(f, block_span.start + 1, first_start)

	ind := ir.doc_indent_begin(&f.b)
	if had_open_comment {
		next_target := _next_target_start(f, first_start)
		if ir.has_blank_line_between(f.src, open_end, next_target) {
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}
	} else {
		ir.doc_hardline(&f.b)
	}

	has_emitted := false
	prev_end := block_span.start + 1

	if f.css_order == nil || !sort_decls {
		for decl in decls {
			if f.b.oom_hit {
				break
			}
			if decl == nil {
				continue
			}
			_emit_block_entry(f, decl, decl.span, close_pos, &has_emitted, &prev_end)
		}
	} else {
		// Filter out nil pointers (fast zero-alloc path when all declarations are non-nil).
		has_nil := false
		for d in decls {
			if d == nil {
				has_nil = true
				break
			}
		}
		if !has_nil {
			emit_sorted_decl_run(f, decls, close_pos, close_pos, &has_emitted, &prev_end)
		} else {
			compact, err := arena.alloc_slice(f.a, ^css_ast.Declaration, len(decls))
			if err != nil {
				f.b.oom_hit = true
			} else {
				w := 0
				for d in decls {
					if d != nil {
						compact[w] = d
						w += 1
					}
				}
				emit_sorted_decl_run(f, compact[:w], close_pos, close_pos, &has_emitted, &prev_end)
			}
		}
	}

	_emit_block_trailing_comments(f, prev_end, close_pos)
	ir.doc_indent_end(&f.b, ind)
	ir.doc_hardline(&f.b)
	ir.doc_text(&f.b, "}")
}

@(private = "file")
_emit_sorted_block_items :: proc(
	f: ^Formatter,
	items: []css_ast.Block_Item,
	close_pos: u32,
	has_emitted: ^bool,
	prev_end: ^u32,
) {
	run_stack: [64]^css_ast.Declaration = ---
	run_data: [^]^css_ast.Declaration = &run_stack[0]
	run_len := 0
	run_cap := len(run_stack)

	push_decl :: proc(
		f: ^Formatter,
		run_data: ^[^]^css_ast.Declaration,
		run_len: ^int,
		run_cap: ^int,
		d: ^css_ast.Declaration,
	) -> bool {
		if run_len^ >= run_cap^ {
			new_cap := max(run_cap^ * 2, 128)
			grown, err := arena.alloc_slice(f.a, ^css_ast.Declaration, new_cap)
			if err != nil {
				f.b.oom_hit = true
				return false
			}
			copy(grown[:run_len^], run_data^[:run_len^])
			run_data^ = raw_data(grown)
			run_cap^ = new_cap
		}
		run_data^[run_len^] = d
		run_len^ += 1
		return true
	}

	for item in items {
		if f.b.oom_hit {
			break
		}
		if d, is_decl := item.(^css_ast.Declaration); is_decl {
			if d != nil {
				if !push_decl(f, &run_data, &run_len, &run_cap, d) {
					return
				}
			}
			continue
		}
		if nd, is_nd := item.(^css_ast.Nested_Declarations); is_nd {
			if nd != nil {
				for d in nd.declarations {
					if d != nil {
						if !push_decl(f, &run_data, &run_len, &run_cap, d) {
							return
						}
					}
				}
			}
			continue
		}
		if es, is_empty := item.(^css_ast.Empty_Stmt); is_empty {
			if es == nil {
				continue
			}
			after_pos := run_data[run_len - 1].span.end if run_len > 0 else prev_end^
			if !_has_ignore_in_range(f, after_pos, es.span.start) {
				continue
			}
		}

		// Non-declaration barrier (nested rule, @media, @apply, ignored `;`, etc.): flush pending run.
		item_span := css_ast.block_item_span(item)
		if run_len > 0 {
			emit_sorted_decl_run(f, run_data[:run_len], close_pos, item_span.start, has_emitted, prev_end)
			run_len = 0
		}
		_emit_block_entry(f, item, item_span, close_pos, has_emitted, prev_end)
	}

	if run_len > 0 && !f.b.oom_hit {
		emit_sorted_decl_run(f, run_data[:run_len], close_pos, close_pos, has_emitted, prev_end)
	}
}

@(private = "file", require_results)
_has_ignore_in_range :: proc "contextless" (f: ^Formatter, after_pos: u32, limit: u32) -> bool {
	for i := f.comment_idx; i < len(f.comments); i += 1 {
		c := f.comments[i]
		if c.span.end > limit {
			break
		}
		if c.span.start < after_pos {
			continue
		}
		if ir.has_ignore_directive(slice_span(f.src, c.span)) {
			return true
		}
	}
	return false
}

@(private = "file")
_emit_block_entry :: proc(
	f: ^Formatter,
	item: css_ast.Block_Item,
	item_span: sp.Span,
	close_pos: u32,
	has_emitted: ^bool,
	prev_end: ^u32,
) {
	if has_emitted^ {
		next_target := _next_target_start(f, item_span.start)
		if ir.has_blank_line_between(f.src, prev_end^, next_target) {
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}
	}

	ignore_item := _emit_leading_comments(f, item_span.start, is_first = !has_emitted^)
	if ignore_item {
		_emit_ignored_span(f, item_span)
	} else {
		_emit_block_item(f, item)
	}

	prev_end^ = _emit_same_line_trailing_comments(f, item_span.end, close_pos)
	has_emitted^ = true
}

@(private = "file")
_emit_empty_block :: proc(f: ^Formatter, block_span: sp.Span, no_leading_space: bool) {
	close_pos := block_span.end - 1 if block_span.end > block_span.start else block_span.end
	if f.comment_idx >= len(f.comments) || f.comments[f.comment_idx].span.end > close_pos {
		ir.doc_text(&f.b, "{}" if no_leading_space else " {}")
		return
	}

	ir.doc_text(&f.b, "{" if no_leading_space else " {")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_hardline(&f.b)

	first := true
	prev_end := block_span.start + 1
	for f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.end <= close_pos {
		c := f.comments[f.comment_idx]
		f.comment_idx += 1
		if !first {
			if ir.has_blank_line_between(f.src, prev_end, c.span.start) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
		}
		emit_comment(f, c)
		prev_end = c.span.end
		first = false
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_hardline(&f.b)
	ir.doc_text(&f.b, "}")
}

@(private = "file", require_results)
_first_item_start :: proc "contextless" (items: []css_ast.Block_Item, fallback: u32) -> u32 {
	for item in items {
		if nd, is_nd := item.(^css_ast.Nested_Declarations); is_nd {
			if nd != nil && len(nd.declarations) > 0 && nd.declarations[0] != nil {
				return nd.declarations[0].span.start
			}
			continue
		}
		if _, is_empty := item.(^css_ast.Empty_Stmt); is_empty {
			continue
		}
		return css_ast.block_item_span(item).start
	}
	return fallback
}

// =============================================================================
// Block Item & At-Rule Dispatch
// =============================================================================

@(private = "file")
_emit_block_item :: proc(f: ^Formatter, item: css_ast.Block_Item) {
	if f.b.oom_hit {
		return
	}

	switch n in item {
	case ^css_ast.Declaration:
		if n != nil {
			emit_declaration(f, n, with_semicolon = true)
		}

	case ^css_ast.Nested_Declarations:
		if n != nil {
			for decl, i in n.declarations {
				if decl == nil {
					continue
				}
				if i > 0 {
					ir.doc_hardline(&f.b)
				}
				emit_declaration(f, decl, with_semicolon = true)
			}
		}

	case ^css_ast.Style_Rule:
		if n != nil {
			_emit_style_rule(f, n)
		}

	case ^css_ast.Media_Rule:
		if n != nil {
			_emit_media_rule(f, n)
		}

	case ^css_ast.Supports_Rule:
		if n != nil {
			_emit_supports_rule(f, n)
		}

	case ^css_ast.Container_Rule:
		if n != nil {
			_emit_container_rule(f, n)
		}

	case ^css_ast.Scope_Rule:
		if n != nil {
			_emit_scope_rule(f, n)
		}

	case ^css_ast.Starting_Style_Rule:
		if n != nil {
			ir.doc_text(&f.b, "@starting-style")
			emit_item_block(f, n.block_span, n.items, sort_decls = true)
		}

	case ^css_ast.Layer_Block_Rule:
		if n != nil {
			_emit_layer_block_rule(f, n)
		}

	case ^css_ast.Document_Rule:
		if n != nil {
			_emit_document_rule(f, n)
		}

	case ^css_ast.Layer_Statement_Rule:
		if n != nil {
			_emit_layer_statement_rule(f, n)
		}

	case ^css_ast.Import_Rule:
		if n != nil {
			_emit_import_rule(f, n)
		}

	case ^css_ast.Namespace_Rule:
		if n != nil {
			_emit_namespace_rule(f, n)
		}

	case ^css_ast.Charset_Rule:
		if n != nil {
			_emit_charset_rule(f, n)
		}

	case ^css_ast.Custom_Media_Rule:
		if n != nil {
			_emit_custom_media_rule(f, n)
		}

	case ^css_ast.Keyframes_Rule:
		if n != nil {
			_emit_keyframes_rule(f, n)
		}

	case ^css_ast.Property_Rule:
		if n != nil {
			ir.doc_text(&f.b, "@property")
			_, _ = emit_inline_comments_before(f, n.name_span.start, space_before = true, space_after = false)
			ir.doc_space(&f.b)
			ir.doc_text(&f.b, slice_span(f.src, n.name_span))
			emit_decl_block(f, n.block_span, n.declarations)
		}

	case ^css_ast.Position_Try_Rule:
		if n != nil {
			ir.doc_text(&f.b, "@position-try")
			_, _ = emit_inline_comments_before(f, n.name_span.start, space_before = true, space_after = false)
			ir.doc_space(&f.b)
			ir.doc_text(&f.b, slice_span(f.src, n.name_span))
			emit_decl_block(f, n.block_span, n.declarations, sort_decls = true)
		}

	case ^css_ast.View_Transition_Rule:
		if n != nil {
			ir.doc_text(&f.b, "@view-transition")
			emit_decl_block(f, n.block_span, n.declarations)
		}

	case ^css_ast.Font_Face_Rule:
		if n != nil {
			ir.doc_text(&f.b, "@font-face")
			emit_decl_block(f, n.block_span, n.declarations)
		}

	case ^css_ast.Counter_Style_Rule:
		if n != nil {
			ir.doc_text(&f.b, "@counter-style")
			_, _ = emit_inline_comments_before(f, n.name_span.start, space_before = true, space_after = false)
			ir.doc_space(&f.b)
			ir.doc_text(&f.b, slice_span(f.src, n.name_span))
			emit_decl_block(f, n.block_span, n.declarations)
		}

	case ^css_ast.Color_Profile_Rule:
		if n != nil {
			ir.doc_text(&f.b, "@color-profile")
			_, _ = emit_inline_comments_before(f, n.name_span.start, space_before = true, space_after = false)
			ir.doc_space(&f.b)
			ir.doc_text(&f.b, slice_span(f.src, n.name_span))
			emit_decl_block(f, n.block_span, n.declarations)
		}

	case ^css_ast.Font_Palette_Values_Rule:
		if n != nil {
			ir.doc_text(&f.b, "@font-palette-values")
			_, _ = emit_inline_comments_before(f, n.name_span.start, space_before = true, space_after = false)
			ir.doc_space(&f.b)
			ir.doc_text(&f.b, slice_span(f.src, n.name_span))
			emit_decl_block(f, n.block_span, n.declarations)
		}

	case ^css_ast.Font_Feature_Values_Rule:
		if n != nil {
			ir.doc_text(&f.b, "@font-feature-values")
			if len(n.families) > 0 {
				ir.doc_space(&f.b)
				emit_component_values(f, n.families, Value_Emit_Mode.Normal, wrap_commas = false)
			}
			emit_item_block(f, n.block_span, n.items)
		}

	case ^css_ast.Font_Feature_Block_Rule:
		if n != nil {
			ir.doc_text(&f.b, slice_span(f.src, n.name_span))
			emit_decl_block(f, n.block_span, n.declarations)
		}

	case ^css_ast.Page_Rule:
		if n != nil {
			ir.doc_text(&f.b, "@page")
			if len(n.prelude) > 0 {
				ir.doc_space(&f.b)
				emit_component_values(f, n.prelude, Value_Emit_Mode.Normal, wrap_commas = false)
			}
			emit_item_block(f, n.block_span, n.items)
		}

	case ^css_ast.Page_Margin_Rule:
		if n != nil {
			ir.doc_text(&f.b, slice_span(f.src, n.name_span))
			emit_item_block(f, n.block_span, n.items)
		}

	case ^css_ast.Viewport_Rule:
		if n != nil {
			if n.at_kind == .Ms_Viewport {
				ir.doc_text(&f.b, "@-ms-viewport")
			} else {
				ir.doc_text(&f.b, "@viewport")
			}
			emit_decl_block(f, n.block_span, n.declarations)
		}

	case ^css_ast.Function_Rule:
		if n != nil {
			_emit_function_rule(f, n)
		}

	case ^css_ast.Css_Module_Value_Rule:
		if n != nil {
			ir.doc_text(&f.b, "@value")
			if len(n.prelude) > 0 {
				ir.doc_space(&f.b)
				emit_component_values(f, n.prelude, Value_Emit_Mode.Normal, wrap_commas = false)
			}
			_, _ = emit_inline_comments_before(f, n.span.end, space_before = true, space_after = false)
			ir.doc_text(&f.b, ";")
		}

	case ^css_ast.Tailwind_At_Rule:
		if n != nil {
			_emit_tailwind_at_rule(f, n)
		}

	case ^css_ast.Unknown_At_Rule:
		if n != nil {
			_emit_unknown_at_rule(f, n)
		}

	case ^css_ast.Empty_Stmt:
		if n != nil {
			ir.doc_text(&f.b, ";")
		}

	case ^css_ast.Bogus_Rule:
		if n != nil {
			_emit_ignored_span(f, n.span)
		}
	case ^css_ast.Bogus_Decl:
		if n != nil {
			_emit_ignored_span(f, n.span)
		}
	case ^css_ast.Bogus_At_Rule:
		if n != nil {
			_emit_ignored_span(f, n.span)
		}
	}
}

@(private = "file")
_emit_style_rule :: proc(f: ^Formatter, r: ^css_ast.Style_Rule) {
	if len(r.selectors) > 0 {
		last_sel_end := r.selectors[len(r.selectors) - 1].span.end
		emit_selector_list(f, r.selectors, last_sel_end, wrap_in_parens = false)
	} else if sp.is_valid(r.prelude_span) {
		ir.doc_text(&f.b, trim_ascii_ws(slice_span(f.src, r.prelude_span)))
	}
	emit_item_block(f, r.block_span, r.items, sort_decls = true)
}

@(private = "file")
_emit_media_rule :: proc(f: ^Formatter, r: ^css_ast.Media_Rule) {
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "@media")
	if len(r.prelude) > 0 {
		ind := ir.doc_indent_begin(&f.b)
		ir.doc_space(&f.b)
		emit_query_prelude(f, r.prelude)
		ir.doc_indent_end(&f.b, ind)
	}
	ir.doc_group_end(&f.b, g)
	emit_item_block(f, r.block_span, r.items, sort_decls = true)
}

@(private = "file")
_emit_supports_rule :: proc(f: ^Formatter, r: ^css_ast.Supports_Rule) {
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "@supports")
	if css_ast.supports_condition_rawptr(r.condition) != nil {
		ind := ir.doc_indent_begin(&f.b)
		ir.doc_space(&f.b)
		emit_supports_condition(f, r.condition, bare_decl = false)
		ir.doc_indent_end(&f.b, ind)
	} else if len(r.prelude) > 0 {
		ind := ir.doc_indent_begin(&f.b)
		ir.doc_space(&f.b)
		emit_query_prelude(f, r.prelude)
		ir.doc_indent_end(&f.b, ind)
	}
	ir.doc_group_end(&f.b, g)
	emit_item_block(f, r.block_span, r.items, sort_decls = true)
}

@(private = "file")
_emit_container_rule :: proc(f: ^Formatter, r: ^css_ast.Container_Rule) {
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "@container")
	if len(r.name) > 0 && sp.is_valid(r.name_span) {
		_, ended_nl := emit_inline_comments_before(f, r.name_span.start, space_before = true, space_after = false)
		if !ended_nl {
			ir.doc_space(&f.b)
		}
		ir.doc_text(&f.b, slice_span(f.src, r.name_span))
	}
	if css_ast.container_condition_rawptr(r.condition) != nil {
		ind := ir.doc_indent_begin(&f.b)
		ir.doc_space(&f.b)
		emit_container_condition(f, r.condition)
		ir.doc_indent_end(&f.b, ind)
	} else if len(r.query) > 0 {
		ind := ir.doc_indent_begin(&f.b)
		ir.doc_space(&f.b)
		emit_query_prelude(f, r.query)
		ir.doc_indent_end(&f.b, ind)
	}
	ir.doc_group_end(&f.b, g)
	emit_item_block(f, r.block_span, r.items, sort_decls = true)
}

@(private = "file")
_emit_scope_rule :: proc(f: ^Formatter, r: ^css_ast.Scope_Rule) {
	ir.doc_text(&f.b, "@scope")
	search_from := r.span.start + 6
	if len(r.from_selectors) > 0 {
		lparen := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], search_from, r.from_selectors[0].span.start, '(')
		_, l_nl := emit_inline_comments_before(f, lparen, space_before = true, space_after = false)
		ir.doc_text(&f.b, "(" if l_nl else " (")
		after_from := r.from_selectors[len(r.from_selectors) - 1].span.end
		rparen := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], after_from, r.block_span.start, ')')
		emit_selector_list(f, r.from_selectors, rparen, wrap_in_parens = true)
		ir.doc_text(&f.b, ")")
		search_from = rparen + 1 if rparen < r.block_span.start else r.block_span.start
	} else if sp.is_valid(r.prelude_span) {
		raw_pre := trim_ascii_ws(slice_span(f.src, r.prelude_span))
		if len(raw_pre) > 0 && raw_pre[0] == '(' {
			lparen := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], search_from, r.block_span.start, '(')
			_, l_nl := emit_inline_comments_before(f, lparen, space_before = true, space_after = false)
			ir.doc_text(&f.b, "(" if l_nl else " (")
			rparen := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], lparen + 1, r.block_span.start, ')')
			_, _ = emit_inline_comments_before(f, rparen, space_before = false, space_after = false)
			ir.doc_text(&f.b, ")")
			search_from = rparen + 1 if rparen < r.block_span.start else r.block_span.start
		}
	}
	if .Has_To_Limit in r.flags {
		to_limit := r.to_selectors[0].span.start if len(r.to_selectors) > 0 else r.block_span.start
		to_pos := find_keyword_outside_comments(f.src, f.comments[f.comment_idx:], search_from, to_limit, "to")
		_, to_nl := emit_inline_comments_before(f, to_pos, space_before = true, space_after = false)
		ir.doc_text(&f.b, "to" if to_nl else " to")
		after_to_kw := to_pos + 2 if to_pos + 2 <= r.block_span.start else r.block_span.start
		if len(r.to_selectors) > 0 {
			lparen := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], after_to_kw, r.to_selectors[0].span.start, '(')
			_, l_nl := emit_inline_comments_before(f, lparen, space_before = true, space_after = false)
			ir.doc_text(&f.b, "(" if l_nl else " (")
			after_to := r.to_selectors[len(r.to_selectors) - 1].span.end
			rparen := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], after_to, r.block_span.start, ')')
			emit_selector_list(f, r.to_selectors, rparen, wrap_in_parens = true)
			ir.doc_text(&f.b, ")")
		} else {
			lparen := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], after_to_kw, r.block_span.start, '(')
			_, l_nl := emit_inline_comments_before(f, lparen, space_before = true, space_after = false)
			ir.doc_text(&f.b, "(" if l_nl else " (")
			rparen := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], lparen + 1, r.block_span.start, ')')
			_, _ = emit_inline_comments_before(f, rparen, space_before = false, space_after = false)
			ir.doc_text(&f.b, ")")
		}
	}
	emit_item_block(f, r.block_span, r.items, sort_decls = true)
}

@(private = "file")
_emit_layer_block_rule :: proc(f: ^Formatter, r: ^css_ast.Layer_Block_Rule) {
	ir.doc_text(&f.b, "@layer")
	if !(.Anonymous_Layer in r.flags) && sp.is_valid(r.name.span) {
		_, ended_nl := emit_inline_comments_before(f, r.name.span.start, space_before = true, space_after = false)
		if !ended_nl {
			ir.doc_space(&f.b)
		}
		ir.doc_text(&f.b, slice_span(f.src, r.name.span))
	}
	emit_item_block(f, r.block_span, r.items, sort_decls = true)
}

@(private = "file")
_emit_layer_statement_rule :: proc(f: ^Formatter, r: ^css_ast.Layer_Statement_Rule) {
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "@layer ")
	ind := ir.doc_indent_begin(&f.b)
	for ln, i in r.names {
		if i > 0 {
			comma_pos := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], r.names[i - 1].span.end, ln.span.start, ',')
			_, _ = emit_inline_comments_before(f, comma_pos, space_before = true, space_after = false)
			ir.doc_text(&f.b, ",")
			had_c, ended_nl := emit_inline_comments_before(f, ln.span.start, space_before = true, space_after = false)
			if !ended_nl {
				if had_c {
					ir.doc_space(&f.b)
				} else {
					ir.doc_line(&f.b)
				}
			}
		} else {
			_, _ = emit_inline_comments_before(f, ln.span.start, space_before = false, space_after = true)
		}
		ir.doc_text(&f.b, slice_span(f.src, ln.span))
	}
	ir.doc_indent_end(&f.b, ind)
	_, _ = emit_inline_comments_before(f, r.span.end, space_before = true, space_after = false)
	ir.doc_text(&f.b, ";")
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_document_rule :: proc(f: ^Formatter, r: ^css_ast.Document_Rule) {
	g := ir.doc_group_begin(&f.b)
	if r.at_kind == .Moz_Document {
		ir.doc_text(&f.b, "@-moz-document")
	} else {
		ir.doc_text(&f.b, "@document")
	}
	if len(r.prelude) > 0 {
		ind := ir.doc_indent_begin(&f.b)
		ir.doc_space(&f.b)
		emit_component_values(f, r.prelude, Value_Emit_Mode.Normal, wrap_commas = true)
		ir.doc_indent_end(&f.b, ind)
	}
	ir.doc_group_end(&f.b, g)
	emit_item_block(f, r.block_span, r.items, sort_decls = true)
}

@(private = "file")
_emit_import_rule :: proc(f: ^Formatter, r: ^css_ast.Import_Rule) {
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "@import")
	_, url_nl := emit_inline_comments_before(f, r.url_span.start, space_before = true, space_after = false)
	if !url_nl {
		ir.doc_space(&f.b)
	}
	_emit_url_or_string_span(f, r.url_span)
	prev_clause_end := r.url_span.end

	ind := ir.doc_indent_begin(&f.b)
	if r.has_layer {
		layer_nl := false
		if sp.is_valid(r.layer_span) {
			_, layer_nl = emit_inline_comments_before(f, r.layer_span.start, space_before = true, space_after = false)
			prev_clause_end = r.layer_span.end
		}
		if !layer_nl {
			ir.doc_space(&f.b)
		}
		if .Anonymous_Layer in r.flags || len(r.layer_name) == 0 {
			ir.doc_text(&f.b, "layer")
		} else {
			ir.doc_text(&f.b, "layer(")
			if sp.is_valid(r.layer_span) {
				lparen := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], r.layer_span.start, r.layer_span.end, '(')
				layer_close := r.layer_span.end - 1 if r.layer_span.end > r.layer_span.start else r.layer_span.end
				name_pos := find_keyword_outside_comments(f.src, f.comments[f.comment_idx:], lparen + 1, layer_close, r.layer_name)
				_, _ = emit_inline_comments_before(f, name_pos, space_before = false, space_after = true)
				ir.doc_text(&f.b, r.layer_name)
				_, _ = emit_inline_comments_before(f, layer_close, space_before = true, space_after = false)
			} else {
				ir.doc_text(&f.b, r.layer_name)
			}
			ir.doc_text(&f.b, ")")
		}
	}

	if .Has_Supports in r.flags {
		sup_span := css_ast.supports_condition_span(r.supports_condition)
		sup_search_end := sup_span.start if sp.is_valid(sup_span) else r.span.end
		sup_kw_pos := find_keyword_outside_comments(f.src, f.comments[f.comment_idx:], prev_clause_end, sup_search_end, "supports")
		_, _ = emit_inline_comments_before(f, sup_kw_pos, space_before = true, space_after = false)
		ir.doc_text(&f.b, " supports(")
		if css_ast.supports_condition_rawptr(r.supports_condition) != nil {
			emit_supports_condition(f, r.supports_condition, bare_decl = true)
		} else if len(r.supports_values) > 0 {
			emit_query_prelude(f, r.supports_values)
		}
		rparen_limit := r.media_values[0].span.start if len(r.media_values) > 0 else r.span.end
		rparen := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], sup_kw_pos, rparen_limit, ')')
		_, _ = emit_inline_comments_before(f, rparen, space_before = true, space_after = false)
		ir.doc_text(&f.b, ")")
	}

	if .Has_Media in r.flags && len(r.media_values) > 0 {
		_, m_nl := emit_inline_comments_before(f, r.media_values[0].span.start, space_before = true, space_after = false)
		if !m_nl {
			ir.doc_space(&f.b)
		}
		emit_query_prelude(f, r.media_values)
	}
	ir.doc_indent_end(&f.b, ind)

	_, _ = emit_inline_comments_before(f, r.span.end, space_before = true, space_after = false)
	ir.doc_text(&f.b, ";")
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_namespace_rule :: proc(f: ^Formatter, r: ^css_ast.Namespace_Rule) {
	ir.doc_text(&f.b, "@namespace")
	if len(r.prefix) > 0 && sp.is_valid(r.prefix_span) {
		_, p_nl := emit_inline_comments_before(f, r.prefix_span.start, space_before = true, space_after = false)
		if !p_nl {
			ir.doc_space(&f.b)
		}
		ir.doc_text(&f.b, slice_span(f.src, r.prefix_span))
	}
	_, u_nl := emit_inline_comments_before(f, r.uri_span.start, space_before = true, space_after = false)
	if !u_nl {
		ir.doc_space(&f.b)
	}
	_emit_url_or_string_span(f, r.uri_span)
	_, _ = emit_inline_comments_before(f, r.span.end, space_before = true, space_after = false)
	ir.doc_text(&f.b, ";")
}

@(private = "file")
_emit_charset_rule :: proc(f: ^Formatter, r: ^css_ast.Charset_Rule) {
	// Per CSS Syntax L3 §3.2, `@charset` MUST preserve double quotes verbatim.
	ir.doc_text(&f.b, "@charset ")
	ir.doc_text(&f.b, slice_span(f.src, r.encoding_span))
	_, _ = emit_inline_comments_before(f, r.span.end, space_before = true, space_after = false)
	ir.doc_text(&f.b, ";")
}

@(private = "file")
_emit_custom_media_rule :: proc(f: ^Formatter, r: ^css_ast.Custom_Media_Rule) {
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "@custom-media")
	_, n_nl := emit_inline_comments_before(f, r.name_span.start, space_before = true, space_after = false)
	if !n_nl {
		ir.doc_space(&f.b)
	}
	ir.doc_text(&f.b, slice_span(f.src, r.name_span))
	ir.doc_space(&f.b)
	if r.is_bool_value {
		ir.doc_text(&f.b, "true" if r.bool_value else "false")
	} else if len(r.query) > 0 {
		ind := ir.doc_indent_begin(&f.b)
		emit_query_prelude(f, r.query)
		ir.doc_indent_end(&f.b, ind)
	}
	_, _ = emit_inline_comments_before(f, r.span.end, space_before = true, space_after = false)
	ir.doc_text(&f.b, ";")
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_keyframes_rule :: proc(f: ^Formatter, r: ^css_ast.Keyframes_Rule) {
	#partial switch r.at_kind {
	case .Webkit_Keyframes:
		ir.doc_text(&f.b, "@-webkit-keyframes")
	case .Moz_Keyframes:
		ir.doc_text(&f.b, "@-moz-keyframes")
	case .Ms_Keyframes:
		ir.doc_text(&f.b, "@-ms-keyframes")
	case .O_Keyframes:
		ir.doc_text(&f.b, "@-o-keyframes")
	case:
		ir.doc_text(&f.b, "@keyframes")
	}

	if sp.is_valid(r.name_span) {
		_, n_nl := emit_inline_comments_before(f, r.name_span.start, space_before = true, space_after = false)
		if !n_nl {
			ir.doc_space(&f.b)
		}
		raw_name := slice_span(f.src, r.name_span)
		if len(raw_name) >= 2 && (raw_name[0] == '"' || raw_name[0] == '\'') {
			emit_css_string(f, raw_name)
		} else {
			ir.doc_text(&f.b, raw_name)
		}
	}

	if !sp.is_valid(r.block_span) {
		ir.doc_text(&f.b, " {}")
		return
	}

	_, ended_nl := emit_inline_comments_before(f, r.block_span.start, space_before = true, space_after = false)

	if len(r.blocks) == 0 {
		_emit_empty_block(f, r.block_span, ended_nl)
		return
	}

	close_pos := r.block_span.end - 1 if r.block_span.end > r.block_span.start else r.block_span.end
	first_start := r.blocks[0].span.start

	ir.doc_text(&f.b, "{" if ended_nl else " {")
	had_open_comment, open_end := _emit_open_brace_trailing_comments(f, r.block_span.start + 1, first_start)

	ind := ir.doc_indent_begin(&f.b)
	if had_open_comment {
		next_target := _next_target_start(f, first_start)
		if ir.has_blank_line_between(f.src, open_end, next_target) {
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}
	} else {
		ir.doc_hardline(&f.b)
	}

	prev_end := r.block_span.start + 1
	for i in 0 ..< len(r.blocks) {
		kb := &r.blocks[i]
		if i > 0 {
			next_target := _next_target_start(f, kb.span.start)
			if ir.has_blank_line_between(f.src, prev_end, next_target) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
		}

		ignore_kb := _emit_leading_comments(f, kb.span.start, is_first = i == 0)
		if ignore_kb {
			_emit_ignored_span(f, kb.span)
		} else {
			emit_keyframe_selector_list(f, kb.selectors, kb.block_span.start)
			emit_decl_block(f, kb.block_span, kb.declarations, sort_decls = true)
		}
		prev_end = _emit_same_line_trailing_comments(f, kb.span.end, close_pos)
	}

	_emit_block_trailing_comments(f, prev_end, close_pos)
	ir.doc_indent_end(&f.b, ind)
	ir.doc_hardline(&f.b)
	ir.doc_text(&f.b, "}")
}

@(private = "file")
_emit_function_rule :: proc(f: ^Formatter, r: ^css_ast.Function_Rule) {
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "@function")
	_, n_nl := emit_inline_comments_before(f, r.name_span.start, space_before = true, space_after = false)
	if !n_nl {
		ir.doc_space(&f.b)
	}
	ir.doc_text(&f.b, slice_span(f.src, r.name_span))
	ir.doc_text(&f.b, "(")
	rparen_limit := r.return_type[0].span.start if len(r.return_type) > 0 else r.block_span.start
	if len(r.params) > 0 {
		ind := ir.doc_indent_begin(&f.b)
		ir.doc_softline(&f.b)
		for param, i in r.params {
			if i > 0 {
				ir.doc_text(&f.b, ",")
				ir.doc_line(&f.b)
			}
			_, _ = emit_inline_comments_before(f, param.name_span.start, space_before = false, space_after = true)
			ir.doc_text(&f.b, slice_span(f.src, param.name_span))
			if len(param.type_values) > 0 {
				ir.doc_space(&f.b)
				emit_component_values(f, param.type_values, Value_Emit_Mode.Normal, wrap_commas = false)
			}
			if len(param.default_value) > 0 {
				ir.doc_text(&f.b, ": ")
				emit_component_values(f, param.default_value, Value_Emit_Mode.Normal, wrap_commas = false)
			}
		}
		rparen := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], r.params[len(r.params) - 1].span.end, rparen_limit, ')')
		_, _ = emit_inline_comments_before(f, rparen, space_before = true, space_after = false)
		ir.doc_indent_end(&f.b, ind)
		ir.doc_softline(&f.b)
	} else {
		rparen := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], r.name_span.end, rparen_limit, ')')
		_, _ = emit_inline_comments_before(f, rparen, space_before = false, space_after = false)
	}
	ir.doc_text(&f.b, ")")
	if len(r.return_type) > 0 {
		_, _ = emit_inline_comments_before(f, r.return_type[0].span.start, space_before = true, space_after = false)
		ir.doc_text(&f.b, " returns ")
		emit_component_values(f, r.return_type, Value_Emit_Mode.Normal, wrap_commas = false)
	}
	ir.doc_group_end(&f.b, g)
	emit_item_block(f, r.block_span, r.items)
}

@(private = "file")
_emit_tailwind_at_rule :: proc(f: ^Formatter, r: ^css_ast.Tailwind_At_Rule) {
	ir.doc_text(&f.b, slice_span(f.src, r.name_span))
	if len(r.prelude) > 0 {
		ir.doc_space(&f.b)
		if r.kind == .Apply {
			// Tailwind `@apply` utility list: space-separated utility tokens.
			for cv, i in r.prelude {
				if i > 0 {
					_, ended_nl := emit_inline_comments_before(f, cv.span.start, space_before = true, space_after = false)
					if !ended_nl {
						ir.doc_space(&f.b)
					}
				} else {
					_, _ = emit_inline_comments_before(f, cv.span.start, space_before = false, space_after = true)
				}
				ir.doc_text(&f.b, slice_span(f.src, cv.span))
			}
		} else {
			// Preserve exact `.Preceding_Whitespace` gluing for `@utility tab-*`, `@custom-variant`, `@theme`, `@plugin`, etc.
			emit_component_values(f, r.prelude, Value_Emit_Mode.Custom_Prop, wrap_commas = false)
		}
	}

	if r.has_block {
		emit_item_block(f, r.block_span, r.items, sort_decls = true)
	} else {
		_, _ = emit_inline_comments_before(f, r.span.end, space_before = true, space_after = false)
		ir.doc_text(&f.b, ";")
	}
}

@(private = "file")
_emit_unknown_at_rule :: proc(f: ^Formatter, r: ^css_ast.Unknown_At_Rule) {
	ir.doc_text(&f.b, slice_span(f.src, r.name_span))
	if len(r.prelude) > 0 {
		ir.doc_space(&f.b)
		emit_component_values(f, r.prelude, Value_Emit_Mode.Custom_Prop, wrap_commas = false)
	}
	if r.has_block {
		if len(r.items) > 0 || len(r.raw_block) == 0 {
			emit_item_block(f, r.block_span, r.items)
		} else {
			_, ended_nl := emit_inline_comments_before(f, r.block_span.start, space_before = true, space_after = false)
			ir.doc_text(&f.b, "{" if ended_nl else " {")
			ind := ir.doc_indent_begin(&f.b)
			ir.doc_hardline(&f.b)
			emit_component_values(f, r.raw_block, Value_Emit_Mode.Custom_Prop, wrap_commas = false)
			close_pos := r.block_span.end - 1 if r.block_span.end > r.block_span.start else r.block_span.end
			_, _ = emit_inline_comments_before(f, close_pos, space_before = true, space_after = false)
			ir.doc_indent_end(&f.b, ind)
			ir.doc_hardline(&f.b)
			ir.doc_text(&f.b, "}")
		}
	} else {
		_, _ = emit_inline_comments_before(f, r.span.end, space_before = true, space_after = false)
		ir.doc_text(&f.b, ";")
	}
}

// =============================================================================
// Declaration Emission
// =============================================================================

@(private = "package")
emit_declaration :: proc(f: ^Formatter, decl: ^css_ast.Declaration, with_semicolon: bool) {
	if f.b.oom_hit || decl == nil {
		return
	}

	is_custom := .Is_Custom_Property in decl.flags
	is_important := .Is_Important in decl.flags

	// End of value region (before `!important` or trailing `;`).
	val_end := decl.span.end
	if is_important && sp.is_valid(decl.important_span) {
		val_end = decl.important_span.start
	} else if with_semicolon && (.Has_Semicolon in decl.flags) && decl.span.end > decl.span.start {
		val_end = decl.span.end - 1
	}

	colon_pos := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], decl.name_span.end, val_end, ':')

	// Property name.
	ir.doc_text(&f.b, slice_span(f.src, decl.name_span))
	_, _ = emit_inline_comments_before(f, colon_pos, space_before = true, space_after = false)
	ir.doc_text(&f.b, ":")

	after_colon := colon_pos + 1 if colon_pos < val_end else val_end

	if is_custom {
		// Custom property: NEVER corrupt empty space-toggle values (`--empty: ;`) or whitespace-sensitive streams.
		if len(decl.values) == 0 {
			had_c, _ := emit_inline_comments_before(f, val_end, space_before = true, space_after = false)
			if !had_c && !is_important {
				raw_between := slice_range(f.src, after_colon, val_end)
				if _has_any_whitespace(raw_between) {
					ir.doc_space(&f.b)
				}
			}
		} else {
			_, val_nl := emit_inline_comments_before(f, decl.values[0].span.start, space_before = true, space_after = false)
			if !val_nl {
				ir.doc_space(&f.b)
			}
			emit_component_values(f, decl.values, Value_Emit_Mode.Custom_Prop, wrap_commas = false)
			_, _ = emit_inline_comments_before(f, val_end, space_before = true, space_after = false)
		}

		if is_important {
			if sp.is_valid(decl.important_span) {
				_, _ = emit_inline_comments_before(f, decl.important_span.end, space_before = true, space_after = false)
			}
			ir.doc_text(&f.b, " !important")
		}
		if with_semicolon {
			_, _ = emit_inline_comments_before(f, decl.span.end, space_before = true, space_after = false)
			ir.doc_text(&f.b, ";")
		}
		return
	}

	// Standard CSS property / descriptor declaration.
	if len(decl.values) == 0 {
		_, _ = emit_inline_comments_before(f, val_end, space_before = true, space_after = false)
	} else {
		has_commas := has_top_level_comma(decl.values)
		g := ir.doc_group_begin(&f.b)
		ind := ir.doc_indent_begin(&f.b)

		had_pre_val_c, val_nl := emit_inline_comments_before(f, decl.values[0].span.start, space_before = true, space_after = false)
		if !val_nl {
			if has_commas && !had_pre_val_c {
				ir.doc_line(&f.b)
			} else {
				ir.doc_space(&f.b)
			}
		}

		emit_component_values(f, decl.values, Value_Emit_Mode.Normal, wrap_commas = has_commas)
		_, _ = emit_inline_comments_before(f, val_end, space_before = true, space_after = false)
		ir.doc_indent_end(&f.b, ind)
		ir.doc_group_end(&f.b, g)
	}

	if is_important {
		if sp.is_valid(decl.important_span) {
			_, _ = emit_inline_comments_before(f, decl.important_span.start, space_before = true, space_after = false)
			// Advance past any comments between `!` and `important` inside `important_span`.
			_, _ = emit_inline_comments_before(f, decl.important_span.end, space_before = true, space_after = false)
		}
		ir.doc_text(&f.b, " !important")
	}

	if with_semicolon {
		_, _ = emit_inline_comments_before(f, decl.span.end, space_before = true, space_after = false)
		ir.doc_text(&f.b, ";")
	}
}

// =============================================================================
// Comment & Ignore-Directive Engine (100% Preservation)
// =============================================================================

@(private = "file", require_results)
_has_pending_ignore_before :: proc "contextless" (f: ^Formatter, limit: u32) -> bool {
	for i := f.comment_idx; i < len(f.comments); i += 1 {
		c := f.comments[i]
		if c.span.end > limit {
			break
		}
		if ir.has_ignore_directive(slice_span(f.src, c.span)) {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_emit_leading_comments :: proc(f: ^Formatter, item_start: u32, is_first: bool) -> (ignore_item: bool) {
	first := true
	prev_end: u32 = 0
	prev_was_line := false
	prev_was_multiline := false

	for f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.end <= item_start {
		c := f.comments[f.comment_idx]
		f.comment_idx += 1
		if !first {
			if ir.has_blank_line_between(f.src, prev_end, c.span.start) {
				ir.doc_empty_line(&f.b)
			} else if prev_was_line || prev_was_multiline || has_newline_between(f.src, prev_end, c.span.start) {
				ir.doc_hardline(&f.b)
			} else {
				ir.doc_space(&f.b)
			}
		}
		emit_comment(f, c)
		if ir.has_ignore_directive(slice_span(f.src, c.span)) {
			ignore_item = true
		}
		prev_end = c.span.end
		prev_was_line = (c.kind == .Line)
		prev_was_multiline = is_multiline_comment(f.src, c)
		first = false
	}

	if !first {
		if ir.has_blank_line_between(f.src, prev_end, item_start) {
			ir.doc_empty_line(&f.b)
		} else if prev_was_line || prev_was_multiline || has_newline_between(f.src, prev_end, item_start) || is_first || ignore_item {
			ir.doc_hardline(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}
	}
	return ignore_item
}

@(private = "file", require_results)
_emit_open_brace_trailing_comments :: proc(
	f: ^Formatter,
	open_end: u32,
	first_item_start: u32,
) -> (
	had_comment: bool,
	last_end: u32,
) {
	prev_end := open_end
	for f.comment_idx < len(f.comments) {
		c := f.comments[f.comment_idx]
		if c.span.end > first_item_start {
			break
		}
		if has_newline_between(f.src, prev_end, c.span.start) {
			break
		}
		if ir.has_ignore_directive(slice_span(f.src, c.span)) {
			break
		}
		if c.kind != .Line && !has_newline_between(f.src, c.span.end, first_item_start) {
			break
		}
		f.comment_idx += 1
		if c.kind == .Line {
			ls := ir.doc_line_suffix_begin(&f.b)
			ir.doc_space(&f.b)
			emit_comment(f, c)
			ir.doc_line_suffix_end(&f.b, ls)
			return true, c.span.end
		}
		ir.doc_space(&f.b)
		emit_comment(f, c)
		prev_end = c.span.end
		had_comment = true
	}
	return had_comment, prev_end
}

@(private = "package", require_results)
_emit_same_line_trailing_comments :: proc(
	f: ^Formatter,
	item_end: u32,
	limit_end: u32,
) -> u32 {
	prev_end := item_end
	for f.comment_idx < len(f.comments) {
		c := f.comments[f.comment_idx]
		if c.span.end > limit_end {
			break
		}
		if has_newline_between(f.src, prev_end, c.span.start) {
			break
		}
		if ir.has_ignore_directive(slice_span(f.src, c.span)) {
			break
		}
		// Only attach block comment as trailing if followed by newline or closing boundary;
		// otherwise it belongs before the next same-line sibling.
		if c.kind != .Line && c.span.end < limit_end && !has_newline_between(f.src, c.span.end, limit_end) {
			// Check if there are only spaces before newline or `}` or EOF.
			if !_only_horiz_ws_until_eol_or_limit(f.src, c.span.end, limit_end) {
				break
			}
		}
		f.comment_idx += 1
		if c.kind == .Line {
			ls := ir.doc_line_suffix_begin(&f.b)
			ir.doc_space(&f.b)
			emit_comment(f, c)
			ir.doc_line_suffix_end(&f.b, ls)
			return c.span.end
		}
		ir.doc_space(&f.b)
		emit_comment(f, c)
		prev_end = c.span.end
		if is_multiline_comment(f.src, c) {
			break
		}
	}
	return prev_end
}

@(private = "file")
_emit_block_trailing_comments :: proc(f: ^Formatter, prev_end_in: u32, close_pos: u32) {
	prev_end := prev_end_in
	for f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.end <= close_pos {
		c := f.comments[f.comment_idx]
		f.comment_idx += 1
		if ir.has_blank_line_between(f.src, prev_end, c.span.start) {
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}
		emit_comment(f, c)
		prev_end = c.span.end
	}
}

@(private = "file")
_emit_comment_only_list :: proc(f: ^Formatter, limit: u32) {
	first := true
	prev_end: u32 = 0
	for f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.end <= limit {
		c := f.comments[f.comment_idx]
		f.comment_idx += 1
		if !first {
			if ir.has_blank_line_between(f.src, prev_end, c.span.start) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
		}
		emit_comment(f, c)
		prev_end = c.span.end
		first = false
	}
}

@(private = "file")
_emit_eof_comments :: proc(f: ^Formatter, last_end: u32) {
	prev_end := last_end
	for f.comment_idx < len(f.comments) {
		c := f.comments[f.comment_idx]
		f.comment_idx += 1
		if ir.has_blank_line_between(f.src, prev_end, c.span.start) {
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}
		emit_comment(f, c)
		prev_end = c.span.end
	}
}

// Emits all comments with `span.end <= limit` inline inside a selector, prelude, or value.
// Returns `(emitted, ended_with_hardline)` so callers avoid emitting redundant whitespace after a `//` line comment.
@(private = "package", require_results)
emit_inline_comments_before :: proc(
	f: ^Formatter,
	limit: u32,
	space_before: bool,
	space_after: bool,
) -> (
	emitted: bool,
	ended_with_hardline: bool,
) {
	if f.comment_idx >= len(f.comments) || f.comments[f.comment_idx].span.end > limit {
		return false, false
	}

	last_was_line := false
	for f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.end <= limit {
		c := f.comments[f.comment_idx]
		f.comment_idx += 1
		if !emitted {
			if space_before {
				ir.doc_space(&f.b)
			}
		} else if last_was_line {
			ir.doc_hardline(&f.b)
		} else {
			ir.doc_space(&f.b)
		}
		emit_comment(f, c)
		last_was_line = (c.kind == .Line)
		emitted = true
	}

	if emitted {
		if last_was_line {
			ir.doc_hardline(&f.b)
			ended_with_hardline = true
		} else if space_after {
			ir.doc_space(&f.b)
		}
	}
	return emitted, ended_with_hardline
}

@(private = "package")
_emit_ignored_span :: proc(f: ^Formatter, span: sp.Span) {
	emit_verbatim_normalized(f, slice_span(f.src, span))
	for f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.end <= span.end {
		f.comment_idx += 1
		ir.doc_comment_marker(&f.b)
	}
}

@(private = "package")
emit_comment :: proc(f: ^Formatter, c: css_ast.Comment) {
	ir.doc_comment_marker(&f.b)
	raw := slice_span(f.src, c.span)
	if c.kind == .Line {
		ir.doc_text(&f.b, ir.trim_trailing_ws_line(raw))
		return
	}
	if is_multiline_comment(f.src, c) {
		emit_verbatim_normalized(f, raw)
		return
	}
	ir.doc_text(&f.b, raw)
}

@(private = "package")
emit_verbatim_normalized :: proc(f: ^Formatter, s: string) {
	if len(s) == 0 || f.b.oom_hit {
		return
	}
	if !_has_cr(s) {
		ir.doc_verbatim(&f.b, s)
		return
	}

	buf, err := arena.alloc_slice(f.b.a, u8, len(s))
	if err != nil {
		f.b.oom_hit = true
		return
	}
	bytes := transmute([]u8)s
	w := 0
	for i := 0; i < len(bytes); i += 1 {
		b := bytes[i]
		if b == '\r' {
			if i + 1 < len(bytes) && bytes[i + 1] == '\n' {
				continue
			}
			buf[w] = '\n'
			w += 1
		} else {
			buf[w] = b
			w += 1
		}
	}
	ir.doc_verbatim(&f.b, string(buf[:w]))
}

// =============================================================================
// String Quote Normalization & URL Helpers
// =============================================================================

// Emits a CSS quoted string token, normalizing `"` <-> `'` per `f.opts.quotes` ONLY when safe
// (i.e. the string contains no backslash escapes and no unescaped target quote character).
@(private = "package")
emit_css_string :: proc(f: ^Formatter, raw: string) {
	n := len(raw)
	if n < 2 {
		ir.doc_text(&f.b, raw)
		return
	}
	open_q := raw[0]
	close_q := raw[n - 1]
	if (open_q != '"' && open_q != '\'') || open_q != close_q {
		ir.doc_text(&f.b, raw)
		return
	}

	target_q: u8 = '"' if f.opts.quotes == .Double else '\''
	if open_q == target_q {
		ir.doc_text(&f.b, raw)
		return
	}

	inner := transmute([]u8)raw[1:n - 1]
	for b in inner {
		if b == '\\' || b == target_q || b == '\n' || b == '\r' {
			ir.doc_text(&f.b, raw)
			return
		}
	}

	buf, err := arena.alloc_slice(f.b.a, u8, n)
	if err != nil {
		f.b.oom_hit = true
		return
	}
	buf[0] = target_q
	copy(buf[1:n - 1], inner)
	buf[n - 1] = target_q
	ir.doc_text(&f.b, string(buf))
}

@(private = "file")
_emit_url_or_string_span :: proc(f: ^Formatter, span: sp.Span) {
	raw := slice_span(f.src, span)
	if len(raw) >= 2 && (raw[0] == '"' || raw[0] == '\'') {
		emit_css_string(f, raw)
		return
	}
	// Quoted `url("...")` or `url('...')` with no modifiers/comments inside.
	if len(raw) >= 7 &&
		(raw[0] == 'u' || raw[0] == 'U') &&
		(raw[1] == 'r' || raw[1] == 'R') &&
		(raw[2] == 'l' || raw[2] == 'L') &&
		raw[3] == '(' &&
		raw[len(raw) - 1] == ')' {
		inner := trim_ascii_ws(raw[4:len(raw) - 1])
		if len(inner) >= 2 && (inner[0] == '"' || inner[0] == '\'') && inner[0] == inner[len(inner) - 1] {
			// Verify no comments inside `url(...)` span.
			if f.comment_idx >= len(f.comments) || f.comments[f.comment_idx].span.start >= span.end {
				ir.doc_text(&f.b, "url(")
				emit_css_string(f, inner)
				ir.doc_text(&f.b, ")")
				return
			}
		}
	}
	// Advance comment markers if any comment lies inside `url(...)`.
	_emit_ignored_span(f, span)
}

// =============================================================================
// Low-Level Helpers (Package-Private)
// =============================================================================

@(private = "package", require_results)
slice_span :: #force_inline proc "contextless" (src: string, span: sp.Span) -> string #no_bounds_check {
	if !sp.is_valid(span) {
		return ""
	}
	return slice_range(src, span.start, span.end)
}

@(private = "package", require_results)
slice_range :: #force_inline proc "contextless" (src: string, start_off, end_off: u32) -> string #no_bounds_check {
	n := u32(len(src))
	lo := min(start_off, n)
	hi := min(end_off, n)
	if lo >= hi {
		return ""
	}
	return src[lo:hi]
}

@(private = "package", require_results)
trim_ascii_ws :: proc "contextless" (s: string) -> string #no_bounds_check {
	bytes := transmute([]u8)s
	lo := 0
	hi := len(bytes)
	for lo < hi && _is_ascii_ws(bytes[lo]) {
		lo += 1
	}
	for hi > lo && _is_ascii_ws(bytes[hi - 1]) {
		hi -= 1
	}
	return s[lo:hi]
}

@(private = "package", require_results)
has_newline_between :: #force_inline proc "contextless" (src: string, start_off, end_off: u32) -> bool {
	return ir.count_newlines_between(src, start_off, end_off) > 0
}

@(private = "package", require_results)
is_multiline_comment :: #force_inline proc "contextless" (src: string, c: css_ast.Comment) -> bool {
	if c.kind == .Line {
		return false
	}
	return (.Has_Newline in c.flags) || ir.count_newlines_between(src, c.span.start, c.span.end) > 0
}

@(private = "package", require_results)
find_byte_outside_comments :: proc "contextless" (
	src: string,
	comments: []css_ast.Comment,
	start_off: u32,
	end_off: u32,
	target: u8,
) -> u32 #no_bounds_check {
	n := u32(len(src))
	pos := min(start_off, n)
	limit := min(end_off, n)
	bytes := transmute([]u8)src
	ci := 0

	for pos < limit {
		for ci < len(comments) && comments[ci].span.end <= pos {
			ci += 1
		}
		if ci < len(comments) && comments[ci].span.start <= pos {
			pos = min(comments[ci].span.end, limit)
			continue
		}
		if bytes[pos] == target {
			return pos
		}
		pos += 1
	}
	return limit
}

@(private = "file", require_results)
_is_ascii_ws :: #force_inline proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f'
}

@(private = "file", require_results)
_has_any_whitespace :: proc "contextless" (s: string) -> bool #no_bounds_check {
	bytes := transmute([]u8)s
	for i in 0 ..< len(bytes) {
		if _is_ascii_ws(bytes[i]) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_has_cr :: proc "contextless" (s: string) -> bool #no_bounds_check {
	bytes := transmute([]u8)s
	for i in 0 ..< len(bytes) {
		if bytes[i] == '\r' {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_only_horiz_ws_until_eol_or_limit :: proc "contextless" (src: string, start_off, limit_off: u32) -> bool #no_bounds_check {
	n := u32(len(src))
	pos := min(start_off, n)
	limit := min(limit_off, n)
	bytes := transmute([]u8)src
	for pos < limit {
		c := bytes[pos]
		if c == '\n' || c == '\r' {
			return true
		}
		if c != ' ' && c != '\t' {
			return false
		}
		pos += 1
	}
	return true
}

@(private = "package", require_results)
_next_target_start :: #force_inline proc "contextless" (f: ^Formatter, fallback_start: u32) -> u32 {
	if f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.end <= fallback_start {
		return f.comments[f.comment_idx].span.start
	}
	return fallback_start
}

@(private = "file")
_emit_fmt_error :: proc(
	diags: ^diag.Diag_Bag,
	source_id: sp.Source_Id,
	span: sp.Span,
	code: diag.Diag_Code,
	tag: string,
	hint: string,
) {
	if diags == nil {
		return
	}
	diag.bag_push(diags, diag.Diagnostic{
		span      = span,
		source_id = source_id,
		code      = code,
		severity  = .Error,
		tag       = tag,
		hint      = hint,
	})
}
