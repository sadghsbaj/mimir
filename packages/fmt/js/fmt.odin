#+vet explicit-allocators
package fmt_js

import "core:mem"
import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import ir "mimir_fmt:ir"

// JS/TS/JSX/TSX formatter options extending the shared Doc-IR `ir.Format_Options`
// with optional explicit import-order sorting (`import_order == nil` disables sorting with zero overhead).
Js_Format_Options :: struct {
	using format: ir.Format_Options,
	import_order: ^Import_Order_Config,
}

DEFAULT_JS_FORMAT_OPTIONS :: Js_Format_Options{
	format       = ir.DEFAULT_FORMAT_OPTIONS,
	import_order = nil,
}

// Formats JavaScript, TypeScript, JSX, or TSX source using `Js_Format_Options`.
@(require_results)
format_js_with_options :: proc(
	src: string,
	desc: source.Source_Descriptor,
	opts: Js_Format_Options = DEFAULT_JS_FORMAT_OPTIONS,
	out_arena: ^arena.Arena = nil,
	diags: ^diag.Diag_Bag = nil,
	source_id: sp.Source_Id = sp.SOURCE_ID_NONE,
	alloc: mem.Allocator = context.allocator,
	scratch_arena: ^arena.Arena = nil,
) -> ir.Format_Result {
	return format_js(src, desc, opts.format, out_arena, diags, source_id, alloc, scratch_arena, opts.import_order)
}

// Formats JavaScript, TypeScript, JSX, or TSX source according to `desc` and `opts`.
//
// Allocation contract:
// - If `out_arena != nil`, `res.output` is allocated in `out_arena`.
// - If `out_arena == nil`, `res.output` is allocated on `alloc` (caller owns it).
// - On syntax errors, diagnostics are deep-cloned into `diags` (if non-nil) and
//   `Format_Result{ok = false, skipped_syntax_error = true}` is returned.
@(require_results)
format_js :: proc(
	src: string,
	desc: source.Source_Descriptor,
	opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	out_arena: ^arena.Arena = nil,
	diags: ^diag.Diag_Bag = nil,
	source_id: sp.Source_Id = sp.SOURCE_ID_NONE,
	alloc: mem.Allocator = context.allocator,
	scratch_arena: ^arena.Arena = nil,
	import_order: ^Import_Order_Config = nil,
) -> ir.Format_Result {
	if out_arena == nil && alloc.procedure == nil {
		_emit_fmt_error(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_OOM,
			"fmt.js.no_allocator",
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
			reserve_size = 8 * mem.Megabyte,
			commit_size  = 64 * mem.Kilobyte,
		}); init_err != nil {
			_emit_fmt_error(
				diags,
				source_id,
				sp.SPAN_EMPTY,
				ir.DIAG_F_OOM,
				"fmt.js.oom",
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

	sf, sf_err := source.from_string(source_id, _virtual_path_for_desc(desc), src, desc)
	if sf_err != nil {
		_emit_fmt_error(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_PARSE_ERROR,
			"fmt.js.source_too_large",
			"input exceeds maximum supported source length",
		)
		return ir.Format_Result{
			ok                   = false,
			skipped_syntax_error = true,
		}
	}

	parse_bag: diag.Diag_Bag
	if bag_err := diag.bag_init(&parse_bag, {}, arena.allocator(active_scratch)); bag_err != .None {
		_emit_fmt_error(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_OOM,
			"fmt.js.oom",
			"failed to initialize diagnostic buffer",
		)
		return ir.Format_Result{ok = false}
	}

	parse_opts := parser.Parse_Options{
		omit_parens        = false,
		attach_comments    = true,
		skip_module_record = true,
	}

	parse_res := parser.parse(active_scratch, &sf, &parse_bag, parse_opts)
	if parse_res.has_errors ||
		parse_res.has_fatal_error ||
		parse_res.program == nil ||
		parse_bag.error_count > 0 {
		if diags != nil && diags.allocator.procedure != nil {
			_ = diag.bag_merge_cloned(diags, &parse_bag)
		}
		return ir.Format_Result{
			ok                   = false,
			skipped_syntax_error = true,
		}
	}

	prog := parse_res.program
	comments_in := u32(len(prog.comments))

	emitted_comments: []bool
	if comments_in > 0 {
		ec, ec_err := arena.alloc_slice(active_scratch, bool, int(comments_in))
		if ec_err != nil {
			_emit_fmt_error(
				diags,
				source_id,
				sp.SPAN_EMPTY,
				ir.DIAG_F_OOM,
				"fmt.js.oom",
				"failed to allocate comment tracking bitmap",
			)
			return ir.Format_Result{comments_in = comments_in, ok = false}
		}
		emitted_comments = ec
	}

	f := Formatter{
		src                = src,
		base_offset        = sf.desc.base_offset,
		opts               = norm_opts,
		import_order       = import_order,
		prog               = prog,
		comments           = prog.comments,
		comment_table      = &prog.comment_table,
		emitted_comments   = emitted_comments,
		scratch            = active_scratch,
		is_ts              = source.descriptor_is_ts(desc),
		is_jsx             = source.descriptor_is_jsx(desc),
		comment_emit_limit = max(u32),
	}

	est_cap := max(ir.DOC_DEFAULT_CAP, u32(min(len(src) + 64, 131072)))
	if !ir.doc_builder_init(&f.b, active_scratch, est_cap) {
		_emit_fmt_error(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_OOM,
			"fmt.js.oom",
			"failed to initialize Doc-IR builder",
		)
		return ir.Format_Result{comments_in = comments_in, ok = false}
	}

	_emit_program(&f, prog)

	if f.saw_invalid_node {
		return ir.Format_Result{
			ok                   = false,
			skipped_syntax_error = true,
		}
	}

	if f.b.oom_hit {
		_emit_fmt_error(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_OOM,
			"fmt.js.oom",
			"arena exhausted while building Doc-IR",
		)
		return ir.Format_Result{
			comments_in  = comments_in,
			comments_out = f.b.comment_count,
			ok           = false,
		}
	}

	comments_out := f.b.comment_count
	all_emitted := true
	for flag in f.emitted_comments {
		if !flag {
			all_emitted = false
			break
		}
	}
	if comments_in != comments_out || !all_emitted {
		_emit_fmt_error(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_COMMENT_LOSS,
			"fmt.js.comment_loss",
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
			"fmt.js.oom",
			"failed to print formatted JS/TS output",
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

// Formats a standalone JS/TS/JSX/TSX expression (e.g. embedded `{expr}` in Svelte/Astro).
// Trims any trailing newline so the result can be spliced inline into host markup.
@(require_results)
format_js_expr :: proc(
	src: string,
	desc: source.Source_Descriptor,
	opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	out_arena: ^arena.Arena = nil,
	alloc: mem.Allocator = context.allocator,
	scratch_arena: ^arena.Arena = nil,
) -> (
	formatted: string,
	ok: bool,
) {
	if out_arena == nil && alloc.procedure == nil {
		return "", false
	}

	trimmed_in := strings.trim_space(src)
	if len(trimmed_in) == 0 {
		return "", true
	}

	norm_opts := ir.normalize_format_options(opts)

	local_scratch: arena.Arena
	active_scratch: ^arena.Arena
	tmp: arena.Temp
	use_ext_scratch := scratch_arena != nil &&
		scratch_arena != out_arena &&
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
			return "", false
		}
		active_scratch = &local_scratch
	}
	defer if use_ext_scratch {
		arena.temp_end(tmp)
	} else {
		arena.destroy(&local_scratch)
	}

	parse_bag: diag.Diag_Bag
	if bag_err := diag.bag_init(&parse_bag, {}, arena.allocator(active_scratch)); bag_err != .None {
		return "", false
	}

	f: Formatter
	f.opts = norm_opts
	f.scratch = active_scratch
	f.is_ts = source.descriptor_is_ts(desc)
	f.is_jsx = source.descriptor_is_jsx(desc)
	f.comment_emit_limit = max(u32)

	est_cap := max(ir.DOC_DEFAULT_CAP, u32(min(len(src) + 64, 32768)))
	if !ir.doc_builder_init(&f.b, active_scratch, est_cap) {
		return "", false
	}

	has_comment_marker := _contains_comment_start(src)
	comments_in: u32 = 0

	if has_comment_marker {
		// Wrap in `(\n<src>\n)` so full program comment attachment runs cleanly.
		wrapped_len := len(src) + 4
		buf, b_err := arena.alloc_slice(active_scratch, u8, wrapped_len)
		if b_err != nil {
			return "", false
		}
		buf[0] = '('
		buf[1] = '\n'
		copy(buf[2:2 + len(src)], src)
		buf[2 + len(src)] = '\n'
		buf[3 + len(src)] = ')'
		wrapped := string(buf)

		sf, sf_err := source.from_string(sp.SOURCE_ID_NONE, _virtual_path_for_desc(desc), wrapped, desc)
		if sf_err != nil {
			return "", false
		}
		parse_res := parser.parse(active_scratch, &sf, &parse_bag, parser.Parse_Options{
			omit_parens        = false,
			attach_comments    = true,
			skip_module_record = true,
		})
		if parse_res.has_errors ||
			parse_res.has_fatal_error ||
			parse_res.program == nil ||
			parse_bag.error_count > 0 ||
			len(parse_res.program.body) != 1 {
			return "", false
		}
		expr_stmt, is_es := parse_res.program.body[0].(^ast.Expr_Stmt)
		if !is_es || expr_stmt == nil {
			return "", false
		}
		paren, is_paren := expr_stmt.expression.(^ast.Paren_Expr)
		if !is_paren || paren == nil {
			return "", false
		}

		prog := parse_res.program
		comments_in = u32(len(prog.comments))
		if comments_in > 0 {
			ec, ec_err := arena.alloc_slice(active_scratch, bool, int(comments_in))
			if ec_err != nil {
				return "", false
			}
			f.emitted_comments = ec
		}
		f.src = wrapped
		f.base_offset = sf.desc.base_offset
		f.prog = prog
		f.comments = prog.comments
		f.comment_table = &prog.comment_table

		inner_span := ast.expr_span(paren.expression)
		_emit_comments_in_range(&f, paren.span.start + 1, inner_span.start, .Leading)
		_emit_expr(&f, paren.expression)
		_emit_comments_in_range(&f, inner_span.end, paren.span.end - 1, .Trailing)
		_emit_remaining_comments(&f, paren.span.end)
	} else {
		sf, sf_err := source.from_string(sp.SOURCE_ID_NONE, _virtual_path_for_desc(desc), src, desc)
		if sf_err != nil {
			return "", false
		}
		expr_res := parser.parse_expression(active_scratch, &sf, &parse_bag, parser.Parse_Options{
			omit_parens        = false,
			skip_module_record = true,
		})
		if expr_res.has_errors || expr_res.has_fatal_error || expr_res.expr == nil {
			return "", false
		}
		if _, is_inv := expr_res.expr.(^ast.Invalid_Expr); is_inv {
			return "", false
		}
		f.src = src
		f.base_offset = sf.desc.base_offset
		_emit_expr(&f, expr_res.expr)
	}

	if f.saw_invalid_node || f.b.oom_hit || comments_in != f.b.comment_count {
		return "", false
	}

	raw_out, print_ok := ir.doc_print(&f.b, norm_opts, out_arena, alloc, active_scratch)
	if !print_ok {
		return "", false
	}

	trimmed_out := raw_out
	if len(trimmed_out) > 0 && trimmed_out[len(trimmed_out) - 1] == '\n' {
		trimmed_out = trimmed_out[:len(trimmed_out) - 1]
	}

	if out_arena == nil && len(trimmed_out) != len(raw_out) {
		cloned, c_err := strings.clone(trimmed_out, alloc)
		delete(raw_out, alloc)
		if c_err != .None {
			return "", false
		}
		return cloned, true
	}

	return trimmed_out, true
}

// =============================================================================
// Formatter State
// =============================================================================

@(private = "package")
Formatter :: struct {
	src:                string,
	base_offset:        u32,
	opts:               ir.Format_Options,
	import_order:       ^Import_Order_Config,
	prog:               ^ast.Program,
	comments:           []ast.Comment,
	comment_table:      ^ast.Comment_Table,
	emitted_comments:   []bool,
	scratch:            ^arena.Arena,
	b:                  ir.Doc_Builder,
	comment_emit_limit:     u32,
	is_ts:                  bool,
	is_jsx:                 bool,
	in_for_init:            bool,
	saw_invalid_node:       bool,
	suppress_binary_indent: bool,
}

@(private = "package")
Range_Comment_Style :: enum u8 {
	Leading  = 0,
	Trailing = 1,
	Inline   = 2,
}

// =============================================================================
// Semicolon, Trailing Comma & Quote Normalization Helpers
// =============================================================================

@(private = "package")
_emit_semi :: #force_inline proc "contextless" (f: ^Formatter) {
	if f.opts.semicolons == .Always {
		ir.doc_text(&f.b, ";")
	}
}

@(private = "package")
_emit_trailing_comma :: #force_inline proc "contextless" (f: ^Formatter, group_id: u32 = 0) {
	if f.opts.trailing_commas == .All {
		ir.doc_if_break_text(&f.b, ",", "", group_id)
	}
}

// Normalizes a JS/TS string literal (`"..."` or `'...'`) to `f.opts.quotes` when safe.
// Preserves original quote if interior contains an unescaped target quote (Prettier/Biome smart-quote rule).
@(private = "package")
_emit_string_literal :: proc "contextless" (f: ^Formatter, lit: ^ast.String_Literal, is_directive: bool = false) {
	if lit == nil {
		return
	}
	raw := lit.raw
	if len(raw) == 0 {
		raw = _slice(f, lit.span)
	}
	if len(raw) < 2 {
		ir.doc_text(&f.b, raw)
		return
	}
	open_q := raw[0]
	close_q := raw[len(raw) - 1]
	if (open_q != '"' && open_q != '\'') || open_q != close_q {
		ir.doc_text(&f.b, raw)
		return
	}
	target_q := u8('"') if f.opts.quotes == .Double else u8('\'')
	if open_q == target_q {
		ir.doc_text(&f.b, raw)
		return
	}
	// Preserve directives that carry escapes or legacy octals untouched.
	if is_directive && (.Has_Escapes in lit.flags || .Has_Legacy_Octal in lit.flags) {
		ir.doc_text(&f.b, raw)
		return
	}

	inner := raw[1:len(raw) - 1]
	bytes := transmute([]u8)inner
	n := len(bytes)

	// Pass 1: check if interior contains any unescaped target_q or line continuation/newline.
	unescape_count := 0
	for i := 0; i < n; {
		c := bytes[i]
		if c == '\\' {
			if i + 1 < n {
				next := bytes[i + 1]
				if next == open_q {
					unescape_count += 1
				} else if next == '\n' || next == '\r' {
					// Line continuation inside string literal: preserve verbatim.
					ir.doc_text(&f.b, raw)
					return
				}
				i += 2
				continue
			}
			ir.doc_text(&f.b, raw)
			return
		}
		if c == target_q {
			// Contains unescaped target quote -> keep original quote to avoid adding escapes.
			ir.doc_text(&f.b, raw)
			return
		}
		i += 1
	}

	// Pass 2: build normalized string in scratch arena.
	out_len := len(raw) - unescape_count
	buf, err := arena.alloc_slice(f.scratch, u8, out_len)
	if err != nil {
		f.b.oom_hit = true
		return
	}
	buf[0] = target_q
	w := 1
	for i := 0; i < n; {
		c := bytes[i]
		if c == '\\' && i + 1 < n {
			next := bytes[i + 1]
			if next == open_q {
				buf[w] = open_q
				w += 1
				i += 2
				continue
			}
			buf[w] = '\\'
			buf[w + 1] = next
			w += 2
			i += 2
			continue
		}
		buf[w] = c
		w += 1
		i += 1
	}
	buf[w] = target_q
	ir.doc_text(&f.b, string(buf))
}

// Normalizes a JSX string attribute value (JSX attributes do NOT support backslash escapes).
@(private = "package")
_emit_jsx_string_attr :: proc "contextless" (f: ^Formatter, span: sp.Span) {
	raw := _slice(f, span)
	if len(raw) < 2 {
		ir.doc_text(&f.b, raw)
		return
	}
	open_q := raw[0]
	close_q := raw[len(raw) - 1]
	if (open_q != '"' && open_q != '\'') || open_q != close_q {
		ir.doc_verbatim(&f.b, raw)
		return
	}
	target_q := u8('"') if f.opts.quotes == .Double else u8('\'')
	inner := raw[1:len(raw) - 1]
	has_nl := _has_newline_or_cr(inner)
	if open_q == target_q || _contains_byte(inner, target_q) {
		if has_nl {
			_emit_verbatim_normalized_lf(f, raw)
		} else {
			ir.doc_text(&f.b, raw)
		}
		return
	}
	buf, err := arena.alloc_slice(f.scratch, u8, len(raw))
	if err != nil {
		f.b.oom_hit = true
		return
	}
	buf[0] = target_q
	copy(buf[1:len(raw) - 1], inner)
	buf[len(raw) - 1] = target_q
	if has_nl {
		_emit_verbatim_normalized_lf(f, string(buf))
	} else {
		ir.doc_text(&f.b, string(buf))
	}
}

// =============================================================================
// Comment Emission & `mimir-fmt-ignore` Engine
// =============================================================================

// Emits a single comment by index (idempotent via `emitted_comments` guard).
// Returns true iff the comment was newly emitted.
@(private = "package")
_emit_comment_idx :: proc "contextless" (f: ^Formatter, idx: u32) -> bool {
	if int(idx) >= len(f.comments) || int(idx) >= len(f.emitted_comments) {
		return false
	}
	if f.emitted_comments[idx] {
		return false
	}
	f.emitted_comments[idx] = true
	c := f.comments[idx]
	raw := _slice(f, c.span)
	if c.kind == .Line {
		ir.doc_text(&f.b, ir.trim_trailing_ws_line(raw))
		ir.doc_comment_marker(&f.b)
		return true
	}
	_emit_block_comment_text(f, raw)
	ir.doc_comment_marker(&f.b)
	return true
}

// Emits a block comment, neatly aligning `*`-prefixed JSDoc/multi-line block comments
// to the active indentation level while preserving non-star block comments verbatim.
@(private = "package")
_emit_block_comment_text :: proc "contextless" (f: ^Formatter, raw: string) {
	if !_has_newline_or_cr(raw) {
		ir.doc_text(&f.b, raw)
		return
	}
	if _is_star_aligned_block_comment(raw) {
		bytes := transmute([]u8)raw
		n := len(bytes)
		line_start := 0
		first := true
		for i := 0; i <= n; i += 1 {
			is_end := i == n
			is_nl := !is_end && (bytes[i] == '\n' || bytes[i] == '\r')
			if !is_end && !is_nl {
				continue
			}
			line := raw[line_start:i]
			if first {
				ir.doc_text(&f.b, ir.trim_trailing_ws_line(line))
				first = false
			} else {
				ir.doc_hardline(&f.b)
				trimmed := _trim_horizontal_ws(line)
				ir.doc_space(&f.b)
				ir.doc_text(&f.b, trimmed)
			}
			if !is_end && bytes[i] == '\r' && i + 1 < n && bytes[i + 1] == '\n' {
				i += 1
			}
			line_start = i + 1
		}
		return
	}
	_emit_verbatim_normalized_lf(f, raw)
}

@(private = "package", require_results)
_is_star_aligned_block_comment :: proc "contextless" (raw: string) -> bool #no_bounds_check {
	bytes := transmute([]u8)raw
	n := len(bytes)
	i := 0
	for i < n && bytes[i] != '\n' && bytes[i] != '\r' {
		i += 1
	}
	if i >= n {
		return false
	}
	for i < n {
		if bytes[i] == '\r' && i + 1 < n && bytes[i + 1] == '\n' {
			i += 2
		} else {
			i += 1
		}
		if i >= n {
			break
		}
		// Skip horizontal whitespace on continuation line.
		for i < n && (bytes[i] == ' ' || bytes[i] == '\t') {
			i += 1
		}
		if i >= n || bytes[i] != '*' {
			return false
		}
		for i < n && bytes[i] != '\n' && bytes[i] != '\r' {
			i += 1
		}
	}
	return true
}

// Emits attached `.Leading` comments for `node_ptr`.
// Returns true iff any emitted comment carries a `mimir-fmt-ignore` directive.
@(private = "package")
_emit_leading_comments :: proc "contextless" (
	f: ^Formatter,
	node_ptr: rawptr,
	node_start: u32,
	inline_only: bool = false,
) -> (
	has_ignore: bool,
) {
	if node_ptr == nil || f.comment_table == nil || len(f.comments) == 0 {
		return false
	}
	indices := ast.node_comments(f.comment_table, node_ptr, .Leading)
	if len(indices) == 0 {
		return false
	}
	for ci, k in indices {
		if int(ci) >= len(f.emitted_comments) || f.emitted_comments[ci] {
			continue
		}
		c := f.comments[ci]
		raw := _slice(f, c.span)
		if ir.has_ignore_directive(raw) {
			has_ignore = true
		}
		if !_emit_comment_idx(f, ci) {
			continue
		}

		next_start := node_start
		for nk := k + 1; nk < len(indices); nk += 1 {
			nci := indices[nk]
			if int(nci) < len(f.emitted_comments) && !f.emitted_comments[nci] {
				next_start = f.comments[nci].span.start
				break
			}
		}

		is_line := c.kind == .Line
		is_multi := c.kind == .Block && _has_newline_or_cr(raw)
		followed_nl := (.Followed_By_Newline in c.flags) || _has_newline_between(f.src, f.base_offset, c.span.end, next_start)

		if is_line || (!inline_only && (is_multi || followed_nl)) {
			if !inline_only && _has_blank_line_between(f.src, f.base_offset, c.span.end, next_start) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
		} else {
			ir.doc_space(&f.b)
		}
	}
	return has_ignore
}

// Checks whether any unemitted leading comment attached to `node_ptr` (or in `[prev_end, node_start]`)
// carries a `mimir-fmt-ignore` directive.
@(private = "package", require_results)
_has_leading_ignore_for_node :: proc "contextless" (
	f: ^Formatter,
	node_ptr: rawptr,
	prev_end: u32,
	node_start: u32,
) -> bool {
	if len(f.comments) == 0 {
		return false
	}
	if node_ptr != nil && f.comment_table != nil {
		indices := ast.node_comments(f.comment_table, node_ptr, .Leading)
		for ci in indices {
			if int(ci) < len(f.emitted_comments) && !f.emitted_comments[ci] {
				if ir.has_ignore_directive(_slice(f, f.comments[ci].span)) {
					return true
				}
			}
		}
	}
	if prev_end < node_start {
		start_idx := _lower_bound_comment(f.comments, prev_end)
		for i := start_idx; i < len(f.comments); i += 1 {
			c := f.comments[i]
			if c.span.start >= node_start {
				break
			}
			if c.span.end <= node_start && !f.emitted_comments[i] {
				if ir.has_ignore_directive(_slice(f, c.span)) {
					return true
				}
			}
		}
	}
	return false
}

// Checks whether an expression node has any unemitted leading comment that requires a line break.
@(private = "package", require_results)
_node_has_multiline_leading_comment :: proc "contextless" (f: ^Formatter, node_ptr: rawptr, node_start: u32) -> bool {
	if node_ptr == nil || f.comment_table == nil || len(f.comments) == 0 {
		return false
	}
	indices := ast.node_comments(f.comment_table, node_ptr, .Leading)
	for ci in indices {
		if int(ci) < len(f.emitted_comments) && !f.emitted_comments[ci] {
			c := f.comments[ci]
			if c.kind == .Line || (.Followed_By_Newline in c.flags) {
				return true
			}
			if _has_newline_or_cr(_slice(f, c.span)) {
				return true
			}
			if _has_newline_between(f.src, f.base_offset, c.span.end, node_start) {
				return true
			}
		}
	}
	return false
}

// Emits attached `.Trailing` comments for `node_ptr`.
// Returns true iff a `//` line comment was emitted.
@(private = "package")
_emit_trailing_comments :: proc "contextless" (
	f: ^Formatter,
	node_ptr: rawptr,
	allow_line_suffix: bool = true,
) -> (
	had_line_comment: bool,
) {
	if node_ptr == nil || f.comment_table == nil || len(f.comments) == 0 {
		return false
	}
	indices := ast.node_comments(f.comment_table, node_ptr, .Trailing)
	if len(indices) == 0 {
		return false
	}
	for ci in indices {
		if int(ci) >= len(f.emitted_comments) || f.emitted_comments[ci] {
			continue
		}
		c := f.comments[ci]
		if c.span.start >= f.comment_emit_limit {
			continue
		}
		if c.kind == .Line {
			if allow_line_suffix {
				ls := ir.doc_line_suffix_begin(&f.b)
				if had_line_comment || (.Preceded_By_Newline in c.flags) {
					ir.doc_hardline(&f.b)
				} else {
					ir.doc_space(&f.b)
				}
				_ = _emit_comment_idx(f, ci)
				ir.doc_line_suffix_end(&f.b, ls)
				ir.doc_expand_parent(&f.b)
			} else {
				if had_line_comment || (.Preceded_By_Newline in c.flags) {
					ir.doc_hardline(&f.b)
				} else {
					ir.doc_space(&f.b)
				}
				_ = _emit_comment_idx(f, ci)
				ir.doc_hardline(&f.b)
			}
			had_line_comment = true
		} else {
			if .Preceded_By_Newline in c.flags {
				ir.doc_hardline(&f.b)
				_ = _emit_comment_idx(f, ci)
			} else {
				ir.doc_space(&f.b)
				_ = _emit_comment_idx(f, ci)
			}
		}
	}
	return had_line_comment
}

// Emits attached `.Trailing` comments for a statement/declaration.
// Line comments use `doc_line_suffix` (or standalone lines if preceded by newline).
// Returns the end offset of the last emitted trailing comment (or `node_end` if none).
@(private = "package")
_emit_stmt_trailing_comments :: proc "contextless" (f: ^Formatter, node_ptr: rawptr, node_end: u32) -> u32 {
	if node_ptr == nil || f.comment_table == nil || len(f.comments) == 0 {
		return node_end
	}
	indices := ast.node_comments(f.comment_table, node_ptr, .Trailing)
	if len(indices) == 0 {
		return node_end
	}
	prev_end := node_end
	for ci in indices {
		if int(ci) >= len(f.emitted_comments) || f.emitted_comments[ci] {
			continue
		}
		c := f.comments[ci]
		if c.span.start >= f.comment_emit_limit {
			continue
		}
		preceded_nl := (.Preceded_By_Newline in c.flags) || _has_newline_between(f.src, f.base_offset, prev_end, c.span.start)
		if preceded_nl {
			if _has_blank_line_between(f.src, f.base_offset, prev_end, c.span.start) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
			_ = _emit_comment_idx(f, ci)
		} else if c.kind == .Line {
			ls := ir.doc_line_suffix_begin(&f.b)
			ir.doc_space(&f.b)
			_ = _emit_comment_idx(f, ci)
			ir.doc_line_suffix_end(&f.b, ls)
			ir.doc_expand_parent(&f.b)
		} else {
			ir.doc_space(&f.b)
			_ = _emit_comment_idx(f, ci)
		}
		prev_end = c.span.end
	}
	return prev_end
}

// Emits an ignored node's raw source verbatim and accounts for all comments inside `node_span`.
@(private = "package")
_emit_ignored_node :: proc "contextless" (f: ^Formatter, node_span: sp.Span) {
	raw := _slice(f, node_span)
	_emit_verbatim_normalized_lf(f, raw)
	if len(f.comments) == 0 {
		return
	}
	start_idx := _lower_bound_comment(f.comments, node_span.start)
	for i := start_idx; i < len(f.comments); i += 1 {
		c := f.comments[i]
		if c.span.start >= node_span.end {
			break
		}
		if c.span.start >= node_span.start && c.span.end <= node_span.end && !f.emitted_comments[i] {
			f.emitted_comments[i] = true
			ir.doc_comment_marker(&f.b)
		}
	}
}

// Emits all unemitted comments whose span falls within `[start_off, end_off]`.
// Returns `(has_ignore, emitted_any, last_comment_end)`.
@(private = "package")
_emit_comments_in_range :: proc "contextless" (
	f: ^Formatter,
	start_off: u32,
	end_off: u32,
	style: Range_Comment_Style,
) -> (
	has_ignore: bool,
	emitted_any: bool,
	last_end: u32,
) {
	if len(f.comments) == 0 || start_off >= end_off {
		return false, false, start_off
	}
	idx := _lower_bound_comment(f.comments, start_off)
	prev_end := start_off
	first := true

	for idx < len(f.comments) {
		c := f.comments[idx]
		if c.span.start >= end_off {
			break
		}
		if c.span.end <= end_off && !f.emitted_comments[idx] {
			raw := _slice(f, c.span)
			if ir.has_ignore_directive(raw) {
				has_ignore = true
			}

			switch style {
			case .Leading:
				if !first {
					if _has_blank_line_between(f.src, f.base_offset, prev_end, c.span.start) {
						ir.doc_empty_line(&f.b)
					} else if _has_newline_between(f.src, f.base_offset, prev_end, c.span.start) ||
						f.comments[idx - 1].kind == .Line {
						ir.doc_hardline(&f.b)
					} else {
						ir.doc_space(&f.b)
					}
				}
				_ = _emit_comment_idx(f, u32(idx))
				// Peek next unemitted comment in range or end_off.
				next_target := end_off
				for ni := idx + 1; ni < len(f.comments); ni += 1 {
					nc := f.comments[ni]
					if nc.span.start >= end_off {
						break
					}
					if nc.span.end <= end_off && !f.emitted_comments[ni] {
						next_target = nc.span.start
						break
					}
				}
				if next_target == end_off {
					if c.kind == .Line ||
						_has_newline_or_cr(raw) ||
						_has_newline_between(f.src, f.base_offset, c.span.end, end_off) {
						if _has_blank_line_between(f.src, f.base_offset, c.span.end, end_off) {
							ir.doc_empty_line(&f.b)
						} else {
							ir.doc_hardline(&f.b)
						}
					} else {
						ir.doc_space(&f.b)
					}
				}

			case .Trailing:
				preceded_nl := _has_newline_between(f.src, f.base_offset, prev_end, c.span.start)
				if first {
					if preceded_nl {
						if _has_blank_line_between(f.src, f.base_offset, prev_end, c.span.start) {
							ir.doc_empty_line(&f.b)
						} else {
							ir.doc_hardline(&f.b)
						}
					} else {
						ir.doc_space(&f.b)
					}
				} else {
					if _has_blank_line_between(f.src, f.base_offset, prev_end, c.span.start) {
						ir.doc_empty_line(&f.b)
					} else {
						ir.doc_hardline(&f.b)
					}
				}
				_ = _emit_comment_idx(f, u32(idx))

			case .Inline:
				if !first {
					if _has_newline_between(f.src, f.base_offset, prev_end, c.span.start) {
						ir.doc_hardline(&f.b)
					} else {
						ir.doc_space(&f.b)
					}
				}
				_ = _emit_comment_idx(f, u32(idx))
				if c.kind == .Line {
					ir.doc_hardline(&f.b)
				} else {
					ir.doc_space(&f.b)
				}
			}

			emitted_any = true
			first = false
			prev_end = c.span.end
			last_end = c.span.end
		}
		idx += 1
	}
	return has_ignore, emitted_any, last_end
}

// Emits comments inside an empty delimited container (`{}`, `[]`, `()`, etc.).
@(private = "package")
_emit_empty_delimited :: proc "contextless" (
	f: ^Formatter,
	open_tok: string,
	close_tok: string,
	container_span: sp.Span,
) {
	inner_start := container_span.start + u32(len(open_tok))
	inner_end := container_span.end - u32(len(close_tok)) if container_span.end >= container_span.start + u32(len(close_tok)) else container_span.end

	has_any := _has_unemitted_comment_in_range(f, inner_start, inner_end)
	if !has_any {
		ir.doc_text(&f.b, open_tok)
		ir.doc_text(&f.b, close_tok)
		return
	}

	// Check if all interior comments are single-line block comments without newlines in container.
	has_line_or_nl := false
	idx := _lower_bound_comment(f.comments, inner_start)
	for i := idx; i < len(f.comments); i += 1 {
		c := f.comments[i]
		if c.span.start >= inner_end {
			break
		}
		if c.span.end <= inner_end && !f.emitted_comments[i] {
			if c.kind == .Line || _has_newline_or_cr(_slice(f, c.span)) {
				has_line_or_nl = true
				break
			}
		}
	}
	if !has_line_or_nl && _has_newline_between(f.src, f.base_offset, inner_start, inner_end) {
		has_line_or_nl = true
	}

	if has_line_or_nl {
		ir.doc_text(&f.b, open_tok)
		ind := ir.doc_indent_begin(&f.b)
		ir.doc_hardline(&f.b)
		_emit_dangling_comment_lines(f, inner_start, inner_end)
		ir.doc_indent_end(&f.b, ind)
		ir.doc_hardline(&f.b)
		ir.doc_text(&f.b, close_tok)
	} else {
		ir.doc_text(&f.b, open_tok)
		ir.doc_space(&f.b)
		first := true
		for i := idx; i < len(f.comments); i += 1 {
			c := f.comments[i]
			if c.span.start >= inner_end {
				break
			}
			if c.span.end <= inner_end && !f.emitted_comments[i] {
				if !first {
					ir.doc_space(&f.b)
				}
				_ = _emit_comment_idx(f, u32(i))
				first = false
			}
		}
		ir.doc_space(&f.b)
		ir.doc_text(&f.b, close_tok)
	}
}

@(private = "package")
_emit_dangling_comment_lines :: proc "contextless" (f: ^Formatter, inner_start: u32, inner_end: u32) {
	idx := _lower_bound_comment(f.comments, inner_start)
	first := true
	prev_end := inner_start
	for i := idx; i < len(f.comments); i += 1 {
		c := f.comments[i]
		if c.span.start >= inner_end {
			break
		}
		if c.span.end <= inner_end && !f.emitted_comments[i] {
			if !first {
				if _has_blank_line_between(f.src, f.base_offset, prev_end, c.span.start) {
					ir.doc_empty_line(&f.b)
				} else {
					ir.doc_hardline(&f.b)
				}
			}
			_ = _emit_comment_idx(f, u32(i))
			prev_end = c.span.end
			first = false
		}
	}
}

// Emits any remaining unemitted comments at EOF (or after the last statement/node).
@(private = "package")
_emit_remaining_comments :: proc "contextless" (f: ^Formatter, prev_end_in: u32, had_prev_content: bool = true) {
	if len(f.comments) == 0 {
		return
	}
	prev_end := prev_end_in
	has_content := had_prev_content
	for i in 0 ..< len(f.comments) {
		if f.emitted_comments[i] {
			continue
		}
		c := f.comments[i]
		if has_content {
			if _has_blank_line_between(f.src, f.base_offset, prev_end, c.span.start) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
		}
		_ = _emit_comment_idx(f, u32(i))
		prev_end = c.span.end
		has_content = true
	}
}

@(private = "package", require_results)
_has_unemitted_comment_in_range :: proc "contextless" (f: ^Formatter, start_off: u32, end_off: u32) -> bool {
	if len(f.comments) == 0 || start_off >= end_off {
		return false
	}
	idx := _lower_bound_comment(f.comments, start_off)
	for i := idx; i < len(f.comments); i += 1 {
		c := f.comments[i]
		if c.span.start >= end_off {
			break
		}
		if c.span.end <= end_off && !f.emitted_comments[i] {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_lower_bound_comment :: proc "contextless" (comments: []ast.Comment, target_start: u32) -> int #no_bounds_check {
	lo := 0
	hi := len(comments)
	for lo < hi {
		mid := lo + ((hi - lo) >> 1)
		if comments[mid].span.start < target_start {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// =============================================================================
// Low-Level Source Slice & Text Utilities
// =============================================================================

// Returns raw source slice when an identifier contains Unicode escape sequences (e.g. `l\u0065t`, `\u0061s`),
// preserving syntactic disambiguation from contextual/reserved keywords; fast-paths to `name` otherwise.
@(private = "package", require_results)
_ident_text :: #force_inline proc "contextless" (f: ^Formatter, span: sp.Span, name: string) -> string {
	raw := _slice(f, span)
	if len(raw) != len(name) && len(raw) > 0 && _contains_byte(raw, '\\') {
		return raw
	}
	return name
}

@(private = "package", require_results)
_has_line_comment_in_range :: proc "contextless" (f: ^Formatter, start_off: u32, end_off: u32) -> bool {
	if len(f.comments) == 0 || start_off >= end_off {
		return false
	}
	idx := _lower_bound_comment(f.comments, start_off)
	for i := idx; i < len(f.comments); i += 1 {
		c := f.comments[i]
		if c.span.start >= end_off {
			break
		}
		if c.span.end <= end_off && c.kind == .Line {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_has_unemitted_line_comment_in_range :: proc "contextless" (f: ^Formatter, start_off: u32, end_off: u32) -> bool {
	if len(f.comments) == 0 || start_off >= end_off {
		return false
	}
	idx := _lower_bound_comment(f.comments, start_off)
	for i := idx; i < len(f.comments); i += 1 {
		c := f.comments[i]
		if c.span.start >= end_off {
			break
		}
		if c.span.end <= end_off && !f.emitted_comments[i] && c.kind == .Line {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_slice :: #force_inline proc "contextless" (f: ^Formatter, span: sp.Span) -> string #no_bounds_check {
	if !sp.is_valid(span) {
		return ""
	}
	return _slice_rel(f.src, f.base_offset, span.start, span.end)
}

@(private = "package", require_results)
_slice_rel :: #force_inline proc "contextless" (src: string, base_offset: u32, start: u32, end: u32) -> string #no_bounds_check {
	if end <= start || start < base_offset {
		return ""
	}
	n := u32(len(src))
	lo := min(start - base_offset, n)
	hi := min(end - base_offset, n)
	if lo >= hi {
		return ""
	}
	return src[lo:hi]
}

@(private = "package", require_results)
_has_newline_between :: #force_inline proc "contextless" (src: string, base_offset: u32, start_off, end_off: u32) -> bool {
	if end_off <= start_off || start_off < base_offset {
		return false
	}
	return ir.count_newlines_between(src, start_off - base_offset, end_off - base_offset) > 0
}

@(private = "package", require_results)
_has_blank_line_between :: #force_inline proc "contextless" (src: string, base_offset: u32, start_off, end_off: u32) -> bool {
	if end_off <= start_off || start_off < base_offset {
		return false
	}
	return ir.has_blank_line_between(src, start_off - base_offset, end_off - base_offset)
}

@(private = "package", require_results)
_has_newline_or_cr :: proc "contextless" (s: string) -> bool #no_bounds_check {
	bytes := transmute([]u8)s
	for i in 0 ..< len(bytes) {
		if bytes[i] == '\n' || bytes[i] == '\r' {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_has_cr :: proc "contextless" (s: string) -> bool #no_bounds_check {
	bytes := transmute([]u8)s
	for i in 0 ..< len(bytes) {
		if bytes[i] == '\r' {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_contains_byte :: proc "contextless" (s: string, b: u8) -> bool #no_bounds_check {
	bytes := transmute([]u8)s
	for i in 0 ..< len(bytes) {
		if bytes[i] == b {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_trim_horizontal_ws :: proc "contextless" (s: string) -> string #no_bounds_check {
	bytes := transmute([]u8)s
	lo := 0
	hi := len(bytes)
	for lo < hi && (bytes[lo] == ' ' || bytes[lo] == '\t') {
		lo += 1
	}
	for hi > lo && (bytes[hi - 1] == ' ' || bytes[hi - 1] == '\t' || bytes[hi - 1] == '\r') {
		hi -= 1
	}
	return s[lo:hi]
}

@(private = "package")
_emit_verbatim_normalized_lf :: proc "contextless" (f: ^Formatter, raw: string) {
	if !_has_cr(raw) {
		ir.doc_verbatim(&f.b, raw)
		return
	}
	bytes := transmute([]u8)raw
	buf, err := arena.alloc_slice(f.scratch, u8, len(bytes))
	if err != nil {
		f.b.oom_hit = true
		return
	}
	w := 0
	for i := 0; i < len(bytes); i += 1 {
		if bytes[i] == '\r' {
			buf[w] = '\n'
			w += 1
			if i + 1 < len(bytes) && bytes[i + 1] == '\n' {
				i += 1
			}
		} else {
			buf[w] = bytes[i]
			w += 1
		}
	}
	ir.doc_verbatim(&f.b, string(buf[:w]))
}

// Emits a template literal quasi using single-line `doc_verbatim` chunks separated by
// `doc_literal_line` so interior indentation is preserved verbatim while preceding `${expr}`
// groups can still fit cleanly on one line.
@(private = "package")
_emit_template_quasi :: proc "contextless" (f: ^Formatter, raw: string) {
	if len(raw) == 0 {
		return
	}
	if !_has_newline_or_cr(raw) {
		ir.doc_verbatim(&f.b, raw)
		return
	}
	bytes := transmute([]u8)raw
	n := len(bytes)
	line_start := 0
	for i := 0; i < n; i += 1 {
		if bytes[i] == '\n' || bytes[i] == '\r' {
			if i > line_start {
				ir.doc_verbatim(&f.b, raw[line_start:i])
			}
			ir.doc_literal_line(&f.b)
			if bytes[i] == '\r' && i + 1 < n && bytes[i + 1] == '\n' {
				i += 1
			}
			line_start = i + 1
		}
	}
	if line_start < n {
		ir.doc_verbatim(&f.b, raw[line_start:n])
	}
}

@(private = "file", require_results)
_contains_comment_start :: proc "contextless" (s: string) -> bool #no_bounds_check {
	bytes := transmute([]u8)s
	n := len(bytes)
	for i := 0; i + 1 < n; i += 1 {
		if bytes[i] == '/' && (bytes[i + 1] == '/' || bytes[i + 1] == '*') {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_virtual_path_for_desc :: proc "contextless" (desc: source.Source_Descriptor) -> string {
	is_ts := source.descriptor_is_ts(desc)
	is_jsx := source.descriptor_is_jsx(desc)
	if is_ts && is_jsx {
		return "<input.tsx>"
	}
	if is_ts {
		if source.descriptor_is_dts(desc) {
			return "<input.d.ts>"
		}
		return "<input.ts>"
	}
	if is_jsx {
		return "<input.jsx>"
	}
	return "<input.js>"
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
