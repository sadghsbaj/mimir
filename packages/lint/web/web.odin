#+vet explicit-allocators
package lint_web

import "core:mem"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_parser "mimir_css:parser"
import lint_core "mimir_lint:core"
import astro "../../astro"
import html "../../html"
import svelte "../../svelte"

// Configuration for web (HTML5, CSS, Svelte 5, Astro) linting passes.
Web_Lint_Options :: struct {
	rules:       ^lint_core.Rule_Config,
	base_offset: u32,
}

// =============================================================================
// Public Entry Points
// =============================================================================

// Lint a parsed HTML5 document.
lint_html :: proc(
	doc: ^html.Document,
	src: string,
	sf: ^source.Source_File,
	opts: Web_Lint_Options = {},
	bag: ^diag.Diag_Bag = nil,
	scratch_arena: ^arena.Arena = nil,
	alloc := context.allocator,
) {
	if doc == nil || bag == nil {
		return
	}
	if !bag_can_accept(bag) {
		return
	}

	ctx, ok := web_ctx_begin(doc.span, src, sf, opts, bag, scratch_arena, alloc)
	if !ok {
		return
	}
	defer web_ctx_end(&ctx)

	_lint_html_doc(&ctx, doc)
}

// Parse and lint raw HTML5 source text.
lint_html_source :: proc(
	src: string,
	sf: ^source.Source_File,
	opts: Web_Lint_Options = {},
	bag: ^diag.Diag_Bag = nil,
	scratch_arena: ^arena.Arena = nil,
	alloc := context.allocator,
) {
	if bag == nil || len(src) == 0 {
		return
	}
	if !bag_can_accept(bag) {
		return
	}

	local_arena: arena.Arena
	parse_arena, tmp, used_scratch, ok := acquire_parse_arena(&local_arena, bag, scratch_arena, alloc)
	if !ok {
		return
	}
	defer release_parse_arena(&local_arena, tmp, used_scratch)

	parse_sf := make_parse_source_file(src, sf, opts.base_offset)
	res := html.parse(parse_arena, &parse_sf, nil, html.HTML_OPTIONS_DEFAULT)
	if res.doc == nil {
		return
	}

	// Spans on res.doc already reflect parse_sf.desc.base_offset.
	inner_opts := Web_Lint_Options{
		rules       = opts.rules,
		base_offset = 0,
	}
	lint_html(res.doc, src, &parse_sf, inner_opts, bag, parse_arena if used_scratch else nil, alloc)
}

// Lint a parsed CSS stylesheet.
lint_css :: proc(
	sheet: ^css_ast.Stylesheet,
	src: string,
	sf: ^source.Source_File,
	opts: Web_Lint_Options = {},
	bag: ^diag.Diag_Bag = nil,
	scratch_arena: ^arena.Arena = nil,
	alloc := context.allocator,
) {
	if sheet == nil || bag == nil {
		return
	}
	if !bag_can_accept(bag) {
		return
	}
	if !any_css_rule_enabled(opts.rules) {
		return
	}

	ctx, ok := web_ctx_begin(sheet.span, src, sf, opts, bag, scratch_arena, alloc)
	if !ok {
		return
	}
	defer web_ctx_end(&ctx)

	_lint_css_stylesheet(&ctx, sheet)
}

// Parse and lint raw CSS source text.
lint_css_source :: proc(
	src: string,
	sf: ^source.Source_File,
	opts: Web_Lint_Options = {},
	bag: ^diag.Diag_Bag = nil,
	scratch_arena: ^arena.Arena = nil,
	alloc := context.allocator,
) {
	if bag == nil || len(src) == 0 {
		return
	}
	if !bag_can_accept(bag) {
		return
	}
	if !any_css_rule_enabled(opts.rules) {
		return
	}

	local_arena: arena.Arena
	parse_arena, tmp, used_scratch, ok := acquire_parse_arena(&local_arena, bag, scratch_arena, alloc)
	if !ok {
		return
	}
	defer release_parse_arena(&local_arena, tmp, used_scratch)

	parse_sf := make_parse_source_file(src, sf, opts.base_offset)
	res := css_parser.parse(parse_arena, &parse_sf, nil)
	if res.sheet == nil {
		return
	}

	inner_opts := Web_Lint_Options{
		rules       = opts.rules,
		base_offset = 0,
	}
	lint_css(res.sheet, src, &parse_sf, inner_opts, bag, parse_arena if used_scratch else nil, alloc)
}

// Lint a parsed Svelte 5 component document (template, runes, HTML/security rules, and embedded <style>).
lint_svelte :: proc(
	doc: ^svelte.Document,
	src: string,
	sf: ^source.Source_File,
	opts: Web_Lint_Options = {},
	bag: ^diag.Diag_Bag = nil,
	scratch_arena: ^arena.Arena = nil,
	alloc := context.allocator,
) {
	if doc == nil || bag == nil {
		return
	}
	if !bag_can_accept(bag) {
		return
	}

	ctx, ok := web_ctx_begin(doc.span, src, sf, opts, bag, scratch_arena, alloc)
	if !ok {
		return
	}
	emit_shift := ctx.emit_shift
	_lint_svelte_doc(&ctx, doc)
	web_ctx_end(&ctx)

	// Embedded <style> blocks via lint_css (host spans are preserved by svelte.parse).
	if any_css_rule_enabled(opts.rules) && bag_can_accept(bag) {
		css_opts := Web_Lint_Options{
			rules       = opts.rules,
			base_offset = emit_shift,
		}
		if doc.style != nil && doc.style.parsed && doc.style.parse.sheet != nil {
			lint_css(doc.style.parse.sheet, src, sf, css_opts, bag, scratch_arena, alloc)
		}
		for extra_style in doc.extra_styles {
			if extra_style != nil && extra_style.parsed && extra_style.parse.sheet != nil {
				lint_css(extra_style.parse.sheet, src, sf, css_opts, bag, scratch_arena, alloc)
			}
		}
	}
}

// Parse and lint raw Svelte 5 SFC source text.
lint_svelte_source :: proc(
	src: string,
	sf: ^source.Source_File,
	opts: Web_Lint_Options = {},
	bag: ^diag.Diag_Bag = nil,
	scratch_arena: ^arena.Arena = nil,
	alloc := context.allocator,
) {
	if bag == nil || len(src) == 0 {
		return
	}
	if !bag_can_accept(bag) {
		return
	}

	local_arena: arena.Arena
	parse_arena, tmp, used_scratch, ok := acquire_parse_arena(&local_arena, bag, scratch_arena, alloc)
	if !ok {
		return
	}
	defer release_parse_arena(&local_arena, tmp, used_scratch)

	parse_sf := make_parse_source_file(src, sf, opts.base_offset)
	res := svelte.parse(parse_arena, &parse_sf, nil, svelte.SVELTE_OPTIONS_DEFAULT)
	if res.doc == nil {
		return
	}

	inner_opts := Web_Lint_Options{
		rules       = opts.rules,
		base_offset = 0,
	}
	lint_svelte(res.doc, src, &parse_sf, inner_opts, bag, parse_arena if used_scratch else nil, alloc)
}

// Lint a parsed Astro component document (frontmatter/directives, HTML/security rules, and embedded <style>).
lint_astro :: proc(
	doc: ^astro.Document,
	src: string,
	sf: ^source.Source_File,
	opts: Web_Lint_Options = {},
	bag: ^diag.Diag_Bag = nil,
	scratch_arena: ^arena.Arena = nil,
	alloc := context.allocator,
) {
	if doc == nil || bag == nil {
		return
	}
	if !bag_can_accept(bag) {
		return
	}

	ctx, ok := web_ctx_begin(doc.span, src, sf, opts, bag, scratch_arena, alloc)
	if !ok {
		return
	}
	emit_shift := ctx.emit_shift
	_lint_astro_doc(&ctx, doc)
	web_ctx_end(&ctx)

	// Embedded <style> blocks via lint_css (host spans are preserved by astro.parse).
	if any_css_rule_enabled(opts.rules) && bag_can_accept(bag) {
		css_opts := Web_Lint_Options{
			rules       = opts.rules,
			base_offset = emit_shift,
		}
		for st in doc.styles {
			if st != nil && st.stylesheet != nil {
				lint_css(st.stylesheet, src, sf, css_opts, bag, scratch_arena, alloc)
			}
		}
	}
}

// Parse and lint raw Astro component source text.
lint_astro_source :: proc(
	src: string,
	sf: ^source.Source_File,
	opts: Web_Lint_Options = {},
	bag: ^diag.Diag_Bag = nil,
	scratch_arena: ^arena.Arena = nil,
	alloc := context.allocator,
) {
	if bag == nil || len(src) == 0 {
		return
	}
	if !bag_can_accept(bag) {
		return
	}

	local_arena: arena.Arena
	parse_arena, tmp, used_scratch, ok := acquire_parse_arena(&local_arena, bag, scratch_arena, alloc)
	if !ok {
		return
	}
	defer release_parse_arena(&local_arena, tmp, used_scratch)

	parse_sf := make_parse_source_file(src, sf, opts.base_offset)
	res := astro.parse(parse_arena, &parse_sf, nil, astro.ASTRO_OPTIONS_DEFAULT)
	if res.doc == nil {
		return
	}

	inner_opts := Web_Lint_Options{
		rules       = opts.rules,
		base_offset = 0,
	}
	lint_astro(res.doc, src, &parse_sf, inner_opts, bag, parse_arena if used_scratch else nil, alloc)
}

// =============================================================================
// Shared Internal Context, Arena Lifecycle (P11) & Diagnostic Emission
// =============================================================================

@(private = "package")
Web_Ctx :: struct {
	src:          string,
	rules:        ^lint_core.Rule_Config,
	bag:          ^diag.Diag_Bag,
	local_bag:    diag.Diag_Bag,
	tmp_alloc:    mem.Allocator,
	scratch:      ^arena.Arena,
	tmp:          arena.Temp,
	source_id:    sp.Source_Id,
	src_base:     u32,
	emit_shift:   u32,
	use_scratch:  bool,
	direct_push:  bool,
	local_inited: bool,
	stopped:      bool,
}

@(private = "package", require_results)
bag_can_accept :: #force_inline proc "contextless" (bag: ^diag.Diag_Bag) -> bool {
	if bag == nil {
		return false
	}
	if bag.allocator.procedure == nil && cap(bag.items) == 0 {
		bag.truncated = true
		return false
	}
	return true
}

@(private = "package", require_results)
make_parse_source_file :: proc "contextless" (
	src: string,
	sf: ^source.Source_File,
	base_offset: u32,
) -> source.Source_File {
	if sf != nil {
		out := sf^
		out.text = src
		if out.desc.base_offset == 0 && base_offset > 0 {
			out.desc.base_offset = base_offset
		}
		return out
	}
	return source.Source_File{
		text = src,
		desc = source.Source_Descriptor{base_offset = base_offset},
		id   = sp.SOURCE_ID_NONE,
	}
}

// Acquire a parse arena: reuses scratch_arena via temp_begin/temp_end when non-aliasing (P11),
// otherwise initializes local_arena in place as a Growing_VM arena.
@(private = "package", require_results)
acquire_parse_arena :: proc(
	local_arena: ^arena.Arena,
	bag: ^diag.Diag_Bag,
	scratch_arena: ^arena.Arena,
	alloc: mem.Allocator,
) -> (
	work: ^arena.Arena,
	tmp: arena.Temp,
	used_scratch: bool,
	ok: bool,
) {
	can_reuse :=
		scratch_arena != nil &&
		(bag == nil || bag.allocator.data != rawptr(scratch_arena)) &&
		alloc.data != rawptr(scratch_arena)

	if can_reuse {
		t := arena.temp_begin(scratch_arena)
		return scratch_arena, t, true, true
	}

	if err := arena.init(local_arena, {mode = .Growing_VM}); err != nil {
		return nil, {}, false, false
	}
	return local_arena, {}, false, true
}

@(private = "package")
release_parse_arena :: proc(
	local_arena: ^arena.Arena,
	tmp: arena.Temp,
	used_scratch: bool,
) {
	if used_scratch {
		arena.temp_end(tmp)
	} else {
		arena.destroy(local_arena)
	}
}

@(private = "package", require_results)
web_ctx_begin :: proc(
	doc_span: sp.Span,
	src: string,
	sf: ^source.Source_File,
	opts: Web_Lint_Options,
	bag: ^diag.Diag_Bag,
	scratch_arena: ^arena.Arena,
	alloc: mem.Allocator,
) -> (Web_Ctx, bool) {
	use_scratch :=
		scratch_arena != nil &&
		bag.allocator.data != rawptr(scratch_arena) &&
		alloc.data != rawptr(scratch_arena)

	tmp: arena.Temp
	tmp_alloc := alloc
	if use_scratch {
		tmp = arena.temp_begin(scratch_arena)
		tmp_alloc = arena.allocator(scratch_arena)
	}

	sf_base := sf.desc.base_offset if sf != nil else u32(0)
	src_base := sf_base
	emit_shift := u32(0)

	if opts.base_offset > 0 {
		if sp.is_valid(doc_span) &&
			doc_span.start >= opts.base_offset &&
			doc_span.end <= opts.base_offset + u32(len(src)) {
			// AST spans already incorporate opts.base_offset and src starts at opts.base_offset.
			src_base = opts.base_offset
			emit_shift = 0
		} else if sp.is_valid(doc_span) &&
			doc_span.start >= sf_base &&
			doc_span.end <= sf_base + u32(len(src)) {
			src_base = sf_base
			emit_shift = opts.base_offset if sf_base == 0 else 0
		} else {
			src_base = sf_base
			emit_shift = opts.base_offset
		}
	}

	ctx := Web_Ctx{
		src         = src,
		rules       = opts.rules,
		bag         = bag,
		tmp_alloc   = tmp_alloc,
		scratch     = scratch_arena,
		tmp         = tmp,
		source_id   = sf.id if sf != nil else sp.SOURCE_ID_NONE,
		src_base    = src_base,
		emit_shift  = emit_shift,
		use_scratch = use_scratch,
		direct_push = bag.owns_cloned_strings,
	}
	return ctx, true
}

@(private = "package")
web_ctx_end :: proc(ctx: ^Web_Ctx) {
	if ctx.local_inited {
		if len(ctx.local_bag.items) > 0 {
			_ = diag.bag_merge_cloned(ctx.bag, &ctx.local_bag)
		}
		if ctx.local_bag.truncated {
			ctx.bag.truncated = true
		}
		diag.bag_destroy(&ctx.local_bag)
		ctx.local_inited = false
	}
	if ctx.use_scratch {
		arena.temp_end(ctx.tmp)
		ctx.use_scratch = false
	}
}

// Resolve a rule's configured diagnostic severity; returns (.Error, false) when .Off.
@(private = "package", require_results)
rule_check :: #force_inline proc "contextless" (
	ctx: ^Web_Ctx,
	id: lint_core.Rule_Id,
) -> (diag.Severity, bool) {
	return lint_core.to_diag_severity(lint_core.rule_severity(ctx.rules, id))
}

// Shift a span into output host-file coordinates when ctx.emit_shift != 0.
@(private = "package", require_results)
emit_span :: #force_inline proc "contextless" (ctx: ^Web_Ctx, s: sp.Span) -> sp.Span {
	if !sp.is_valid(s) || ctx.emit_shift == 0 {
		return s
	}
	shifted, ok := sp.shift(s, ctx.emit_shift)
	return shifted if ok else s
}

// Slice ctx.src using a span in AST coordinate space.
@(private = "package", require_results)
slice_span :: proc "contextless" (ctx: ^Web_Ctx, s: sp.Span) -> (string, bool) {
	if !sp.is_valid(s) || s.start < ctx.src_base {
		return "", false
	}
	lo := s.start - ctx.src_base
	hi := s.end - ctx.src_base
	if lo > hi || hi > u32(len(ctx.src)) {
		return "", false
	}
	return ctx.src[lo:hi], true
}

// Push a fully constructed diagnostic through the aliasing-safe cloning pipeline.
@(private = "package", cold)
emit_diag :: #force_no_inline proc(ctx: ^Web_Ctx, d: diag.Diagnostic) {
	if ctx == nil || ctx.stopped || ctx.bag == nil {
		return
	}

	if ctx.direct_push {
		diag.bag_push(ctx.bag, d)
		if ctx.bag.truncated {
			ctx.stopped = true
		}
		return
	}

	if !ctx.local_inited {
		opts := diag.Bag_Options{
			unlimited = ctx.bag.unlimited,
		}
		if !ctx.bag.unlimited {
			limit := ctx.bag.max_diagnostics if ctx.bag.max_diagnostics > 0 else diag.DEFAULT_MAX_DIAGNOSTICS
			cur := u32(len(ctx.bag.items))
			if cur >= limit {
				ctx.bag.truncated = true
				ctx.stopped = true
				return
			}
			opts.max_diagnostics = limit - cur
		}
		if err := diag.bag_init(&ctx.local_bag, opts, ctx.tmp_alloc); err != .None {
			ctx.bag.truncated = true
			ctx.stopped = true
			return
		}
		ctx.local_bag.owns_cloned_strings = true
		ctx.local_inited = true
	}

	diag.bag_push(&ctx.local_bag, d)
	if ctx.local_bag.truncated {
		ctx.stopped = true
	}
}

// Emit a standard built-in rule diagnostic with optional secondary label and optional inline fix.
@(private = "package", cold)
emit_rule :: #force_no_inline proc(
	ctx: ^Web_Ctx,
	rule_id: lint_core.Rule_Id,
	s: sp.Span,
	found: string = "",
	expected: string = "",
	hint: string = "",
	prev_span: sp.Span = sp.SPAN_NONE,
	prev_label_text: string = "",
	fix_edit: diag.Fix_Edit = {},
	has_fix: bool = false,
	fix_safety: diag.Fix_Safety = .Safe,
) {
	sev, enabled := rule_check(ctx, rule_id)
	if !enabled || ctx.stopped {
		return
	}

	meta := lint_core.ALL_RULES[rule_id]
	d := diag.Diagnostic{
		span      = emit_span(ctx, s),
		source_id = ctx.source_id,
		code      = diag.Diag_Code(meta.code),
		severity  = sev,
		tag       = meta.name,
		expected  = expected,
		found     = found,
		hint      = hint,
	}

	lbl_storage: [1]diag.Diag_Label = ---
	if sp.is_valid(prev_span) {
		lbl_storage[0] = diag.Diag_Label{
			text      = prev_label_text,
			span      = emit_span(ctx, prev_span),
			source_id = ctx.source_id,
			kind      = .Prev_Decl,
		}
		// Safe: emit_diag always synchronously deep-clones labels into an owns_cloned_strings bag.
		d.labels = ([^]diag.Diag_Label)(rawptr(&lbl_storage[0]))[:1]
	}

	if has_fix {
		shifted_fix := diag.Fix_Edit{
			span        = emit_span(ctx, fix_edit.span),
			replacement = fix_edit.replacement,
		}
		diag.diag_set_fix(&d, shifted_fix, fix_safety)
	}

	emit_diag(ctx, d)
}

// Emit a standard built-in rule diagnostic with a multi-edit fix (shifted into host coordinates).
@(private = "package", cold)
emit_rule_multi_fix :: #force_no_inline proc(
	ctx: ^Web_Ctx,
	rule_id: lint_core.Rule_Id,
	s: sp.Span,
	edits: []diag.Fix_Edit,
	found: string = "",
	expected: string = "",
	hint: string = "",
	fix_safety: diag.Fix_Safety = .Safe,
) {
	sev, enabled := rule_check(ctx, rule_id)
	if !enabled || ctx.stopped {
		return
	}

	meta := lint_core.ALL_RULES[rule_id]
	d := diag.Diagnostic{
		span      = emit_span(ctx, s),
		source_id = ctx.source_id,
		code      = diag.Diag_Code(meta.code),
		severity  = sev,
		tag       = meta.name,
		expected  = expected,
		found     = found,
		hint      = hint,
	}

	shifted: []diag.Fix_Edit
	defer if len(shifted) > 0 {
		delete(shifted, ctx.tmp_alloc)
	}
	if len(edits) > 0 {
		buf, alloc_err := make([]diag.Fix_Edit, len(edits), ctx.tmp_alloc)
		if alloc_err == .None {
			shifted = buf
			for ed, i in edits {
				shifted[i] = diag.Fix_Edit{
					span        = emit_span(ctx, ed.span),
					replacement = ed.replacement,
				}
			}
			diag.diag_set_fixes(&d, shifted, fix_safety)
		}
	}

	emit_diag(ctx, d)
}

// =============================================================================
// Shared ASCII Helpers (Zero Allocation, Contextless)
// =============================================================================

@(private = "package", require_results)
ascii_lower :: #force_inline proc "contextless" (b: u8) -> u8 {
	if b >= 'A' && b <= 'Z' {
		return b + ('a' - 'A')
	}
	return b
}

@(private = "package", require_results)
ascii_ieq :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if ascii_lower(a[i]) != ascii_lower(b[i]) {
			return false
		}
	}
	return true
}

@(private = "package", require_results)
ascii_has_iprefix :: proc "contextless" (s, prefix: string) -> bool {
	if len(s) < len(prefix) {
		return false
	}
	for i in 0 ..< len(prefix) {
		if ascii_lower(s[i]) != ascii_lower(prefix[i]) {
			return false
		}
	}
	return true
}

@(private = "package", require_results)
ascii_trim_space :: proc "contextless" (s: string) -> string {
	lo := 0
	hi := len(s)
	for lo < hi && is_ascii_ws(s[lo]) {
		lo += 1
	}
	for hi > lo && is_ascii_ws(s[hi - 1]) {
		hi -= 1
	}
	return s[lo:hi]
}

@(private = "package", require_results)
is_ascii_ws :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r' || b == '\f'
}

@(private = "package", require_results)
any_css_rule_enabled :: #force_inline proc "contextless" (cfg: ^lint_core.Rule_Config) -> bool {
	return lint_core.rule_enabled(cfg, .Css_No_Duplicate_Declarations) ||
		lint_core.rule_enabled(cfg, .Css_No_Empty_Block) ||
		lint_core.rule_enabled(cfg, .Css_No_Unknown_Property)
}
