#+vet explicit-allocators
package lint_web

import "core:mem"
import "core:strings"
import "mimir:diag"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"
import lint_core "mimir_lint:core"

// =============================================================================
// CSS Rules:
// - css/no-duplicate-declarations (X14201) — progressive-enhancement fallback FP guards
// - css/no-empty-block            (X14202) — comment FP guard + .Safe auto-fix
// - css/no-unknown-property       (X14203) — custom prop, vendor prefix & descriptor FP guards
// =============================================================================

@(private = "file")
MAX_CSS_WALK_DEPTH :: 256

@(private = "file")
CSS_Rule_Context :: enum u8 {
	Normal_Style,      // Style rules, @media, @supports, @layer, @keyframes, etc.
	Descriptor_At_Rule, // @font-face, @property, @counter-style, @page, @view-transition, etc.
	Open_Feature_Block, // @font-feature-values nested feature blocks (user-defined names)
}

@(private = "package")
_lint_css_stylesheet :: proc(ctx: ^Web_Ctx, sheet: ^css_ast.Stylesheet) {
	if sheet == nil || ctx.stopped {
		return
	}
	_lint_css_block_items(ctx, sheet.items, .Normal_Style, 0)
}

@(private = "file")
_lint_css_block_items :: proc(
	ctx: ^Web_Ctx,
	items: []css_ast.Block_Item,
	rule_ctx: CSS_Rule_Context,
	depth: int,
) {
	if ctx.stopped || depth > MAX_CSS_WALK_DEPTH {
		return
	}

	check_dupes := lint_core.rule_enabled(ctx.rules, .Css_No_Duplicate_Declarations)
	check_unknown := lint_core.rule_enabled(ctx.rules, .Css_No_Unknown_Property)

	// Track direct declarations in this block using a small inline buffer with cold overflow pointer.
	seen_inline: [32]^css_ast.Declaration = ---
	seen_inline_len := 0
	seen_overflow: ^[dynamic]^css_ast.Declaration = nil
	defer if seen_overflow != nil && !ctx.use_scratch {
		_free_seen_overflow(seen_overflow, ctx.tmp_alloc)
	}

	for item in items {
		if ctx.stopped {
			return
		}
		switch n in item {
		case ^css_ast.Declaration:
			if n == nil {
				continue
			}
			if check_unknown {
				_check_unknown_property(ctx, n, rule_ctx)
			}
			if check_dupes {
				_check_dup_decl(
					ctx,
					n,
					rule_ctx,
					seen_inline[:],
					&seen_inline_len,
					&seen_overflow,
				)
			}

		case ^css_ast.Nested_Declarations:
			if n != nil {
				_lint_css_decl_slice(ctx, n.declarations, rule_ctx)
			}

		case ^css_ast.Style_Rule:
			if n == nil {
				continue
			}
			if _is_block_items_empty(n.items) {
				_check_empty_block(ctx, n.span, n.block_span, "style rule")
			} else {
				_lint_css_block_items(ctx, n.items, .Normal_Style, depth + 1)
			}

		case ^css_ast.Media_Rule:
			if n == nil {
				continue
			}
			if .Has_Block in n.flags && _is_block_items_empty(n.items) {
				_check_empty_block(ctx, n.span, n.block_span, "@media")
			} else {
				_lint_css_block_items(ctx, n.items, .Normal_Style, depth + 1)
			}

		case ^css_ast.Supports_Rule:
			if n == nil {
				continue
			}
			if .Has_Block in n.flags && _is_block_items_empty(n.items) {
				_check_empty_block(ctx, n.span, n.block_span, "@supports")
			} else {
				_lint_css_block_items(ctx, n.items, .Normal_Style, depth + 1)
			}

		case ^css_ast.Container_Rule:
			if n == nil {
				continue
			}
			if .Has_Block in n.flags && _is_block_items_empty(n.items) {
				_check_empty_block(ctx, n.span, n.block_span, "@container")
			} else {
				_lint_css_block_items(ctx, n.items, .Normal_Style, depth + 1)
			}

		case ^css_ast.Scope_Rule:
			if n == nil {
				continue
			}
			if .Has_Block in n.flags && _is_block_items_empty(n.items) {
				_check_empty_block(ctx, n.span, n.block_span, "@scope")
			} else {
				_lint_css_block_items(ctx, n.items, .Normal_Style, depth + 1)
			}

		case ^css_ast.Starting_Style_Rule:
			if n == nil {
				continue
			}
			if .Has_Block in n.flags && _is_block_items_empty(n.items) {
				_check_empty_block(ctx, n.span, n.block_span, "@starting-style")
			} else {
				_lint_css_block_items(ctx, n.items, .Normal_Style, depth + 1)
			}

		case ^css_ast.Layer_Block_Rule:
			if n == nil {
				continue
			}
			// FP GUARD: Empty `@layer foo {}` declarations establish CSS cascade layer order and MUST NOT be flagged or removed.
			if !_is_block_items_empty(n.items) {
				_lint_css_block_items(ctx, n.items, .Normal_Style, depth + 1)
			}

		case ^css_ast.Document_Rule:
			if n == nil {
				continue
			}
			if .Has_Block in n.flags && _is_block_items_empty(n.items) {
				_check_empty_block(ctx, n.span, n.block_span, "@document")
			} else {
				_lint_css_block_items(ctx, n.items, .Normal_Style, depth + 1)
			}

		case ^css_ast.Keyframes_Rule:
			if n == nil {
				continue
			}
			if .Has_Block in n.flags && len(n.blocks) == 0 {
				_check_empty_block(ctx, n.span, n.block_span, "@keyframes")
			} else {
				for &kb in n.blocks {
					// FP GUARD: Empty keyframe stops (`0%, 50% {}`) hold animation state and MUST NOT be flagged or deleted.
					if len(kb.declarations) > 0 {
						_lint_css_decl_slice(ctx, kb.declarations, .Normal_Style)
					}
				}
			}

		case ^css_ast.Property_Rule:
			if n != nil {
				if .Has_Block in n.flags && len(n.declarations) == 0 {
					_check_empty_block(ctx, n.span, n.block_span, "@property")
				} else {
					_lint_css_decl_slice(ctx, n.declarations, .Descriptor_At_Rule)
				}
			}

		case ^css_ast.Position_Try_Rule:
			if n != nil {
				if .Has_Block in n.flags && len(n.declarations) == 0 {
					_check_empty_block(ctx, n.span, n.block_span, "@position-try")
				} else {
					_lint_css_decl_slice(ctx, n.declarations, .Normal_Style)
				}
			}

		case ^css_ast.View_Transition_Rule:
			if n != nil {
				if .Has_Block in n.flags && len(n.declarations) == 0 {
					_check_empty_block(ctx, n.span, n.block_span, "@view-transition")
				} else {
					_lint_css_decl_slice(ctx, n.declarations, .Descriptor_At_Rule)
				}
			}

		case ^css_ast.Font_Face_Rule:
			if n != nil {
				if .Has_Block in n.flags && len(n.declarations) == 0 {
					_check_empty_block(ctx, n.span, n.block_span, "@font-face")
				} else {
					_lint_css_decl_slice(ctx, n.declarations, .Descriptor_At_Rule)
				}
			}

		case ^css_ast.Counter_Style_Rule:
			if n != nil {
				if .Has_Block in n.flags && len(n.declarations) == 0 {
					_check_empty_block(ctx, n.span, n.block_span, "@counter-style")
				} else {
					_lint_css_decl_slice(ctx, n.declarations, .Descriptor_At_Rule)
				}
			}

		case ^css_ast.Color_Profile_Rule:
			if n != nil {
				if .Has_Block in n.flags && len(n.declarations) == 0 {
					_check_empty_block(ctx, n.span, n.block_span, "@color-profile")
				} else {
					_lint_css_decl_slice(ctx, n.declarations, .Descriptor_At_Rule)
				}
			}

		case ^css_ast.Font_Palette_Values_Rule:
			if n != nil {
				if .Has_Block in n.flags && len(n.declarations) == 0 {
					_check_empty_block(ctx, n.span, n.block_span, "@font-palette-values")
				} else {
					_lint_css_decl_slice(ctx, n.declarations, .Descriptor_At_Rule)
				}
			}

		case ^css_ast.Font_Feature_Values_Rule:
			if n != nil {
				if .Has_Block in n.flags && _is_block_items_empty(n.items) {
					_check_empty_block(ctx, n.span, n.block_span, "@font-feature-values")
				} else {
					_lint_css_block_items(ctx, n.items, .Open_Feature_Block, depth + 1)
				}
			}

		case ^css_ast.Font_Feature_Block_Rule:
			if n != nil {
				if .Has_Block in n.flags && len(n.declarations) == 0 {
					_check_empty_block(ctx, n.span, n.block_span, "@font-feature-values block")
				} else {
					_lint_css_decl_slice(ctx, n.declarations, .Open_Feature_Block)
				}
			}

		case ^css_ast.Page_Rule:
			if n != nil {
				if .Has_Block in n.flags && _is_block_items_empty(n.items) {
					_check_empty_block(ctx, n.span, n.block_span, "@page")
				} else {
					_lint_css_block_items(ctx, n.items, .Descriptor_At_Rule, depth + 1)
				}
			}

		case ^css_ast.Page_Margin_Rule:
			if n != nil {
				if .Has_Block in n.flags && _is_block_items_empty(n.items) {
					_check_empty_block(ctx, n.span, n.block_span, "@page margin")
				} else {
					_lint_css_block_items(ctx, n.items, .Descriptor_At_Rule, depth + 1)
				}
			}

		case ^css_ast.Viewport_Rule:
			if n != nil {
				if .Has_Block in n.flags && len(n.declarations) == 0 {
					_check_empty_block(ctx, n.span, n.block_span, "@viewport")
				} else {
					_lint_css_decl_slice(ctx, n.declarations, .Descriptor_At_Rule)
				}
			}

		case ^css_ast.Function_Rule:
			if n != nil {
				_lint_css_block_items(ctx, n.items, .Descriptor_At_Rule, depth + 1)
			}

		case ^css_ast.Tailwind_At_Rule:
			if n != nil && n.has_block && len(n.items) > 0 {
				// Tailwind v4 `@plugin "..." { option: value; }` holds arbitrary plugin config options, not CSS properties.
				sub_ctx := CSS_Rule_Context.Open_Feature_Block if ascii_ieq(n.name, "plugin") else CSS_Rule_Context.Normal_Style
				_lint_css_block_items(ctx, n.items, sub_ctx, depth + 1)
			}

		case ^css_ast.Unknown_At_Rule:
			if n != nil && n.has_block && len(n.items) > 0 {
				// Direct declarations inside unknown/custom at-rules may be custom descriptors;
				// nested style rules inside them still switch back to .Normal_Style.
				_lint_css_block_items(ctx, n.items, .Open_Feature_Block, depth + 1)
			}

		case ^css_ast.Layer_Statement_Rule,
		     ^css_ast.Import_Rule,
		     ^css_ast.Namespace_Rule,
		     ^css_ast.Charset_Rule,
		     ^css_ast.Custom_Media_Rule,
		     ^css_ast.Css_Module_Value_Rule,
		     ^css_ast.Empty_Stmt,
		     ^css_ast.Bogus_Rule,
		     ^css_ast.Bogus_Decl,
		     ^css_ast.Bogus_At_Rule:
			// Statements without blocks or error-recovery nodes: nothing to lint.
		}
	}
}

@(private = "file")
_lint_css_decl_slice :: proc(
	ctx: ^Web_Ctx,
	decls: []^css_ast.Declaration,
	rule_ctx: CSS_Rule_Context,
) {
	if len(decls) == 0 || ctx.stopped {
		return
	}

	check_dupes := lint_core.rule_enabled(ctx.rules, .Css_No_Duplicate_Declarations)
	check_unknown := lint_core.rule_enabled(ctx.rules, .Css_No_Unknown_Property)

	seen_inline: [32]^css_ast.Declaration = ---
	seen_inline_len := 0
	seen_overflow: ^[dynamic]^css_ast.Declaration = nil
	defer if seen_overflow != nil && !ctx.use_scratch {
		_free_seen_overflow(seen_overflow, ctx.tmp_alloc)
	}

	for d in decls {
		if ctx.stopped {
			return
		}
		if d == nil {
			continue
		}
		if check_unknown {
			_check_unknown_property(ctx, d, rule_ctx)
		}
		if check_dupes {
			_check_dup_decl(
				ctx,
				d,
				rule_ctx,
				seen_inline[:],
				&seen_inline_len,
				&seen_overflow,
			)
		}
	}
}

// =============================================================================
// Rule: css/no-empty-block (X14202)
// =============================================================================

@(private = "file", require_results)
_is_block_items_empty :: proc "contextless" (items: []css_ast.Block_Item) -> bool {
	for item in items {
		if _, is_empty := item.(^css_ast.Empty_Stmt); is_empty {
			continue
		}
		return false
	}
	return true
}

@(private = "file")
_check_empty_block :: proc(
	ctx: ^Web_Ctx,
	rule_span: sp.Span,
	block_span: sp.Span,
	kind_name: string,
) {
	if !lint_core.rule_enabled(ctx.rules, .Css_No_Empty_Block) || ctx.stopped {
		return
	}
	if !sp.is_valid(block_span) {
		return
	}
	block_src, has_src := slice_span(ctx, block_span)
	if !has_src || len(block_src) < 2 {
		return
	}
	// Require closed braces `{...}` so incomplete syntax-error blocks are not flagged.
	if block_src[0] != '{' || block_src[len(block_src) - 1] != '}' {
		return
	}
	// FP GUARD: allow empty blocks that contain a CSS comment `/* ... */`.
	if strings.contains(block_src, "/*") {
		return
	}

	emit_rule(
		ctx,
		.Css_No_Empty_Block,
		block_span,
		found      = kind_name,
		hint       = "remove empty CSS block or add a comment explaining why it is intentionally empty",
		fix_edit   = diag.Fix_Edit{span = rule_span, replacement = ""},
		has_fix    = sp.is_valid(rule_span),
		fix_safety = .Safe,
	)
}

// =============================================================================
// Rule: css/no-unknown-property (X14203)
// =============================================================================

@(private = "file")
_check_unknown_property :: proc(
	ctx: ^Web_Ctx,
	d: ^css_ast.Declaration,
	rule_ctx: CSS_Rule_Context,
) {
	if d == nil || len(d.name) == 0 || ctx.stopped {
		return
	}

	// FP GUARD 1: Custom properties (`--*`) are always allowed.
	if (.Is_Custom_Property in d.flags) || strings.has_prefix(d.name, "--") {
		return
	}

	// FP GUARD 2: Vendor-prefixed properties are always allowed.
	if is_vendor_prefixed_css_name(d.name) {
		return
	}

	// FP GUARD 3: CSS Modules `composes` and `@function` `result` descriptors.
	if (.Is_Composes in d.flags) || (.Is_Result_Descriptor in d.flags) {
		return
	}

	// FP GUARD 4: `@font-feature-values` nested feature blocks use user-defined names.
	if rule_ctx == .Open_Feature_Block {
		return
	}

	// FP GUARD 5: At-rule descriptors inside `@font-face`, `@property`, `@counter-style`, `@page`, etc.
	if rule_ctx == .Descriptor_At_Rule && is_known_css_descriptor(d.name) {
		return
	}

	if is_known_css_property(d.name) {
		return
	}

	target_span := d.name_span if sp.is_valid(d.name_span) else d.span
	emit_rule(
		ctx,
		.Css_No_Unknown_Property,
		target_span,
		found = d.name,
		hint  = "unknown CSS property; check spelling or prefix with -- for a custom property",
	)
}

// =============================================================================
// Rule: css/no-duplicate-declarations (X14201) + Progressive-Enhancement Guards
// =============================================================================

@(private = "file", cold)
_free_seen_overflow :: #force_no_inline proc(ov: ^[dynamic]^css_ast.Declaration, alloc: mem.Allocator) {
	delete(ov^)
	free(ov, alloc)
}

@(private = "file", cold)
_push_seen_overflow :: #force_no_inline proc(
	ctx: ^Web_Ctx,
	seen_overflow: ^^[dynamic]^css_ast.Declaration,
	cur: ^css_ast.Declaration,
) {
	if seen_overflow^ == nil {
		ov, err := new([dynamic]^css_ast.Declaration, ctx.tmp_alloc)
		if err != .None {
			return
		}
		buf, berr := make([dynamic]^css_ast.Declaration, 0, 16, ctx.tmp_alloc)
		if berr != .None {
			if !ctx.use_scratch {
				free(ov, ctx.tmp_alloc)
			}
			return
		}
		ov^ = buf
		seen_overflow^ = ov
	}
	_, _ = append(seen_overflow^, cur)
}

@(private = "file")
_check_dup_decl :: proc(
	ctx: ^Web_Ctx,
	cur: ^css_ast.Declaration,
	rule_ctx: CSS_Rule_Context,
	seen_inline: []^css_ast.Declaration,
	seen_inline_len: ^int,
	seen_overflow: ^^[dynamic]^css_ast.Declaration,
) {
	cur_name := cur.name
	cur_len := len(cur_name)
	is_custom := (.Is_Custom_Property in cur.flags) || (cur_len >= 2 && cur_name[0] == '-' && cur_name[1] == '-')

	// Find the most recent prior declaration with the same property name.
	prev: ^css_ast.Declaration = nil
	if cur_len > 0 {
		#no_bounds_check c0_lo := ascii_lower(cur_name[0])
		for i := seen_inline_len^ - 1; i >= 0; i -= 1 {
			#no_bounds_check cand := seen_inline[i]
			if len(cand.name) == cur_len {
				#no_bounds_check if ascii_lower(cand.name[0]) == c0_lo && _decl_name_eq(cand.name, cur_name, is_custom) {
					prev = cand
					break
				}
			}
		}
		if seen_overflow^ != nil {
			ov := seen_overflow^^
			for i := len(ov) - 1; i >= 0; i -= 1 {
				#no_bounds_check cand := ov[i]
				if len(cand.name) == cur_len {
					#no_bounds_check if ascii_lower(cand.name[0]) == c0_lo && _decl_name_eq(cand.name, cur_name, is_custom) {
						prev = cand
						break
					}
				}
			}
		}
	}

	// Record cur for subsequent declarations in this block.
	n_inline := seen_inline_len^
	if n_inline < len(seen_inline) {
		#no_bounds_check seen_inline[n_inline] = cur
		seen_inline_len^ = n_inline + 1
	} else {
		_push_seen_overflow(ctx, seen_overflow, cur)
	}

	if prev == nil {
		return
	}

	// Exact duplicate values are NEVER progressive-enhancement fallbacks.
	if !_decl_values_equal(ctx, prev, cur) {
		// FP GUARD: `@font-face` commonly lists multiple distinct `src` descriptors for legacy browser fallback.
		if rule_ctx == .Descriptor_At_Rule && ascii_ieq(cur.name, "src") {
			return
		}
		// Check progressive-enhancement fallback FP guards.
		if _is_progressive_enhancement_fallback(ctx, prev, cur) {
			return
		}
	}

	emit_rule(
		ctx,
		.Css_No_Duplicate_Declarations,
		cur.span,
		found           = cur.name,
		hint            = "duplicate CSS property declaration overrides an earlier declaration in the same block",
		prev_span       = prev.span,
		prev_label_text = "previous declaration here",
	)
}

@(private = "file", require_results)
_decl_name_eq :: #force_inline proc "contextless" (a, b: string, case_sensitive: bool) -> bool {
	if case_sensitive {
		return a == b
	}
	return ascii_ieq(a, b)
}

@(private = "file", require_results)
_decl_values_equal :: proc "contextless" (
	ctx: ^Web_Ctx,
	a, b: ^css_ast.Declaration,
) -> bool {
	if (.Is_Important in a.flags) != (.Is_Important in b.flags) {
		return false
	}
	if len(a.values) != len(b.values) {
		return false
	}
	for i in 0 ..< len(a.values) {
		if !_component_value_equal(ctx, &a.values[i], &b.values[i]) {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_component_value_equal :: proc "contextless" (
	ctx: ^Web_Ctx,
	a, b: ^css_ast.Component_Value,
) -> bool {
	if a.kind != b.kind {
		return false
	}
	switch a.kind {
	case .Function:
		fa := a.payload.func
		fb := b.payload.func
		if fa == nil || fb == nil {
			return fa == fb
		}
		if !ascii_ieq(fa.name, fb.name) || len(fa.args) != len(fb.args) {
			return false
		}
		for i in 0 ..< len(fa.args) {
			if !_component_value_equal(ctx, &fa.args[i], &fb.args[i]) {
				return false
			}
		}
		return true

	case .Simple_Block:
		ba := a.payload.block
		bb := b.payload.block
		if ba == nil || bb == nil {
			return ba == bb
		}
		if ba.delim != bb.delim || len(ba.values) != len(bb.values) {
			return false
		}
		for i in 0 ..< len(ba.values) {
			if !_component_value_equal(ctx, &ba.values[i], &bb.values[i]) {
				return false
			}
		}
		return true

	case .Delim:
		return a.delim == b.delim

	case .Dimension:
		if a.unit != b.unit {
			return false
		}
		sa, ok_a := slice_span(ctx, a.span)
		sb, ok_b := slice_span(ctx, b.span)
		if ok_a && ok_b {
			return ascii_ieq(sa, sb)
		}
		return a.payload.num == b.payload.num

	case .Number, .Percentage, .Ident, .Dashed_Ident, .String, .Hash, .Url,
	     .Unicode_Range, .At_Keyword, .If_Function, .Attr_Function, .Bogus:
		sa, ok_a := slice_span(ctx, a.span)
		sb, ok_b := slice_span(ctx, b.span)
		if !ok_a || !ok_b {
			return false
		}
		if a.kind == .Dashed_Ident || a.kind == .String {
			return sa == sb
		}
		return ascii_ieq(sa, sb)
	}
	return false
}

// Compact signature summarizing CSS units, functions, and vendor prefixes in a declaration value.
@(private = "file")
_Value_Sig :: struct {
	unit_bits:         u128,   // bit per Unit_Kind + bit 127 for Percentage
	fn_hash:           u64,    // order-sensitive hash of lowercase CSS function names
	vendor_hash:       u64,    // hash of vendor-prefixed identifiers/functions
	has_units:         bool,
	has_functions:     bool,
	has_dynamic_fn:    bool,   // var(), env(), calc(), clamp(), min(), max(), attr(), if(), color-mix(), light-dark()
	has_vendor_prefix: bool,
}

@(private = "file")
_FNV_OFFSET :: u64(14695981039346656037)
@(private = "file")
_FNV_PRIME :: u64(1099511628211)

@(private = "file", require_results)
_hash_lower_str :: proc "contextless" (h: u64, s: string) -> u64 {
	acc := h
	for i in 0 ..< len(s) {
		acc = (acc ~ u64(ascii_lower(s[i]))) * _FNV_PRIME
	}
	acc = (acc ~ u64('|')) * _FNV_PRIME
	return acc
}

@(private = "file", require_results)
_is_dynamic_css_fn :: proc "contextless" (name: string) -> bool {
	if ascii_ieq(name, "var") ||
		ascii_ieq(name, "env") ||
		ascii_ieq(name, "calc") ||
		ascii_ieq(name, "clamp") ||
		ascii_ieq(name, "min") ||
		ascii_ieq(name, "max") ||
		ascii_ieq(name, "attr") ||
		ascii_ieq(name, "if") ||
		ascii_ieq(name, "color-mix") ||
		ascii_ieq(name, "light-dark") {
		return true
	}
	return false
}

@(private = "file")
_collect_value_sig :: proc "contextless" (
	ctx: ^Web_Ctx,
	values: []css_ast.Component_Value,
	sig: ^_Value_Sig,
	depth: int,
) {
	if depth > 16 {
		return
	}
	for i in 0 ..< len(values) {
		cv := &values[i]
		#partial switch cv.kind {
		case .Dimension:
			sig.has_units = true
			if cv.unit != .Unknown && u8(cv.unit) < 126 {
				sig.unit_bits |= u128(1) << u8(cv.unit)
			} else {
				// Unknown/new CSS unit: hash unit slice into bit 126 + fn_hash to distinguish.
				sig.unit_bits |= u128(1) << 126
				if text, ok := slice_span(ctx, cv.span); ok {
					sig.fn_hash = _hash_lower_str(sig.fn_hash, text)
				}
			}

		case .Percentage:
			sig.has_units = true
			sig.unit_bits |= u128(1) << 127

		case .Ident:
			text := ""
			if .Escaped in cv.flags && cv.payload.decoded != nil {
				text = cv.payload.decoded.text
			} else if raw, ok := slice_span(ctx, cv.span); ok {
				text = raw
			}
			if is_vendor_prefixed_css_name(text) {
				sig.has_vendor_prefix = true
				sig.vendor_hash = _hash_lower_str(sig.vendor_hash, text)
			}

		case .Function:
			fn := cv.payload.func
			if fn != nil {
				sig.has_functions = true
				sig.fn_hash = _hash_lower_str(sig.fn_hash, fn.name)
				if _is_dynamic_css_fn(fn.name) {
					sig.has_dynamic_fn = true
				}
				if is_vendor_prefixed_css_name(fn.name) {
					sig.has_vendor_prefix = true
					sig.vendor_hash = _hash_lower_str(sig.vendor_hash, fn.name)
				}
				_collect_value_sig(ctx, fn.args, sig, depth + 1)
			}

		case .Simple_Block:
			blk := cv.payload.block
			if blk != nil {
				_collect_value_sig(ctx, blk.values, sig, depth + 1)
			}

		case .If_Function:
			sig.has_functions = true
			sig.has_dynamic_fn = true
			sig.fn_hash = _hash_lower_str(sig.fn_hash, "if")

		case .Attr_Function:
			sig.has_functions = true
			sig.has_dynamic_fn = true
			sig.fn_hash = _hash_lower_str(sig.fn_hash, "attr")

		case .Url:
			sig.has_functions = true
			sig.fn_hash = _hash_lower_str(sig.fn_hash, "url")
		}
	}
}

@(private = "file", require_results)
_decl_value_sig :: proc "contextless" (ctx: ^Web_Ctx, d: ^css_ast.Declaration) -> _Value_Sig {
	sig := _Value_Sig{
		fn_hash        = _FNV_OFFSET,
		vendor_hash    = _FNV_OFFSET,
		has_dynamic_fn = (.Has_Var_Ref in d.flags) || (.Has_Calc in d.flags) || (.Has_If_Func in d.flags),
	}
	_collect_value_sig(ctx, d.values, &sig, 0)
	return sig
}

// Return true iff (prev, cur) represents an intentional progressive-enhancement CSS fallback.
@(private = "file", require_results)
_is_progressive_enhancement_fallback :: proc "contextless" (
	ctx: ^Web_Ctx,
	prev, cur: ^css_ast.Declaration,
) -> bool {
	sa := _decl_value_sig(ctx, prev)
	sb := _decl_value_sig(ctx, cur)

	// 1. Vendor-prefixed value paired with standard or another vendor prefix
	//    (e.g., `position: -webkit-sticky; position: sticky;`, `display: -webkit-box; display: flex;`,
	//    `width: -moz-fit-content; width: fit-content;`).
	if sa.has_vendor_prefix != sb.has_vendor_prefix {
		return true
	}
	if sa.has_vendor_prefix && sb.has_vendor_prefix && sa.vendor_hash != sb.vendor_hash {
		return true
	}

	// 2. Dynamic CSS function (`var()`, `env()`, `calc()`, `clamp()`, `min()`, `max()`, etc.)
	//    paired with a static fallback.
	if sa.has_dynamic_fn != sb.has_dynamic_fn {
		return true
	}

	// 3. Different CSS function set (e.g., `background: #fff; background: linear-gradient(...)`,
	//    `color: rgb(...); color: oklch(...)`, `url(...)` vs `image-set(...)`).
	if sa.has_functions != sb.has_functions {
		return true
	}
	if sa.has_functions && sb.has_functions && sa.fn_hash != sb.fn_hash {
		return true
	}

	// 4. Different CSS units when both use dimensioned/percentage units
	//    (e.g., `height: 100vh; height: 100dvh;`, `width: 100%; width: 100cqi;`).
	if sa.has_units && sb.has_units && sa.unit_bits != sb.unit_bits {
		return true
	}

	// Ensure unused import warning cannot trigger if css_syntax.Unit_Kind isn't named explicitly.
	_ = css_syntax.Unit_Kind.Unknown
	return false
}
