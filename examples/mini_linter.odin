#+vet explicit-allocators
package examples

import "core:io"
import "core:mem"
import "core:slice"
import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:parser"
import "mimir:semantic"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"

// Custom downstream lint diagnostic codes (X9000..X65535 domain).
RULE_NO_DEBUGGER    :: diag.Diag_Code(9001)
RULE_NO_VAR         :: diag.Diag_Code(9002)
RULE_NO_UNUSED_VARS :: diag.Diag_Code(9003)

// Tier-1 compile-time rule descriptor with 256-bit Ast_Kind_Set interest bitmask.
Rule_Descriptor :: struct {
	code:        diag.Diag_Code,
	tag:         string,
	kind_filter: ast.Ast_Kind_Set,
	check_node:  proc(ctx: ^Lint_Ctx, node: ast.Ast_Node),
}

// Per-file lint context threaded through the single-pass AST visitor.
Lint_Ctx :: struct {
	sf:  ^source.Source_File,
	bag: ^diag.Diag_Bag,
}

// Execution options for lint_source; zero value {} applies safe and suggestion fixes.
Lint_Options :: struct {
	safe_fixes_only: bool,
}

// Diagnostic & fast-path telemetry returned alongside fixed source.
Lint_Stats :: struct {
	ast_walk_skipped: bool,
	edits_applied:    int,
	rule_hits:        int,
}

@(rodata)
MINI_LINTER_AST_RULES := [2]Rule_Descriptor{
	{
		code        = RULE_NO_DEBUGGER,
		tag         = "no_debugger",
		kind_filter = {.Debugger_Stmt},
		check_node  = _check_no_debugger,
	},
	{
		code        = RULE_NO_VAR,
		tag         = "no_var",
		kind_filter = {.Variable_Declaration},
		check_node  = _check_no_var,
	},
}

// Combined Ast_Kind_Set for O(1) whole-file skipping via `(prog.present_kinds & mask) == {}`.
MINI_LINTER_KIND_MASK :: ast.Ast_Kind_Set{.Debugger_Stmt, .Variable_Declaration}

// Parse, run Tier-1 AST rules (with O(1) present_kinds whole-file skip) + semantic unused-var check,
// emit diagnostics with inline autofixes into out_bag, and apply non-overlapping fixes via source.apply_edits.
@(require_results)
lint_source :: proc(
	a: ^arena.Arena,
	sf: ^source.Source_File,
	out_bag: ^diag.Diag_Bag,
	opts: Lint_Options = {},
	out_stats: ^Lint_Stats = nil,
) -> (
	fixed_source: string,
	err: source.Edit_Error,
) {
	alloc := arena.allocator(a)
	stats := Lint_Stats{}

	parse_res := parser.parse(a, sf, out_bag)
	prog := parse_res.program
	if prog == nil || parse_res.has_fatal_error {
		if out_stats != nil {
			out_stats^ = stats
		}
		return source.apply_edits(sf.text, nil, alloc, sf.desc.base_offset)
	}

	before_rules := len(out_bag.items)

	// 1. Whole-file O(1) skip: if no AST rule's kind appears anywhere in prog, skip walking entirely!
	if (prog.present_kinds & MINI_LINTER_KIND_MASK) == {} {
		stats.ast_walk_skipped = true
	} else {
		lctx := Lint_Ctx{sf = sf, bag = out_bag}
		wctx: ast.Walk_Ctx
		ast.walk_ctx_init(&wctx, alloc, &lctx)
		visitor := ast.Visitor{
			kind_filter = MINI_LINTER_KIND_MASK,
			enter_node  = _lint_enter_node,
		}
		ast.walk_program(prog, &visitor, &wctx)
	}

	// 2. Semantic rule: X9003 (no_unused_vars) via CSR scoping_symbol_resolved_references.
	sem_res := semantic.analyze(a, prog, out_bag)
	_check_no_unused_vars(sf, &sem_res.semantic.scoping, out_bag)

	stats.rule_hits = len(out_bag.items) - before_rules
	diag.bag_sort(out_bag)

	// 3. Collect applicable inline/multi autofixes from diagnostics, sort, and apply in one pass.
	edits := make([dynamic]source.Text_Edit, 0, len(out_bag.items), alloc)
	for &d in out_bag.items {
		safety, has_fix := diag.diag_fix_safety(&d)
		if !has_fix {
			continue
		}
		if opts.safe_fixes_only && safety != .Safe {
			continue
		}
		if safety == .Dangerous {
			continue
		}
		for ed in diag.diag_fix_edits(&d) {
			_, _ = append(&edits, ed)
		}
	}

	slice.sort_by(edits[:], _edit_less)
	non_overlapping := _filter_non_overlapping(edits[:], alloc)
	stats.edits_applied = len(non_overlapping)

	if out_stats != nil {
		out_stats^ = stats
	}
	return source.apply_edits(sf.text, non_overlapping, alloc, sf.desc.base_offset)
}

// Format all diagnostics in bag into both compact 1-line text and strict RFC 8259 JSONL in arena a.
@(require_results)
format_compact_and_jsonl :: proc(
	a: ^arena.Arena,
	bag: ^diag.Diag_Bag,
	sf: ^source.Source_File,
	opts: diag.Format_Options = {},
) -> (
	compact: string,
	jsonl: string,
	err: io.Error,
) {
	alloc := arena.allocator(a)
	if sf != nil {
		_ = source.line_index_ensure(sf, alloc)
	}

	cb: strings.Builder
	strings.builder_init(&cb, alloc)
	if cerr := diag.format_bag_compact(strings.to_writer(&cb), bag, sf, opts); cerr != .None {
		return "", "", cerr
	}

	jb: strings.Builder
	strings.builder_init(&jb, alloc)
	if jerr := diag.format_bag_jsonl(strings.to_writer(&jb), bag, sf, opts); jerr != .None {
		return "", "", jerr
	}

	return strings.to_string(cb), strings.to_string(jb), .None
}

// --- Rule Implementations ---

@(private = "file")
_lint_enter_node :: proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
	lctx := (^Lint_Ctx)(ctx.user_data)
	kind := ast.node_kind(node)
	for rule in MINI_LINTER_AST_RULES {
		if kind in rule.kind_filter && rule.check_node != nil {
			rule.check_node(lctx, node)
		}
	}
	return .Continue
}

// X9001 (no_debugger): flag Debugger_Stmt and attach a 0-alloc safe inline deletion fix.
@(private = "file")
_check_no_debugger :: proc(ctx: ^Lint_Ctx, node: ast.Ast_Node) {
	stmt, ok := node.(^ast.Debugger_Stmt)
	if !ok || stmt == nil {
		return
	}
	d := diag.Diagnostic{
		span      = stmt.span,
		source_id = ctx.sf.id,
		code      = RULE_NO_DEBUGGER,
		severity  = .Error,
		tag       = "no_debugger",
		found     = "debugger",
		hint      = "remove_debugger_stmt",
	}
	diag.diag_set_fix(&d, diag.Fix_Edit{replacement = "", span = stmt.span}, .Safe)
	diag.bag_push(ctx.bag, d)
}

// X9002 (no_var): flag `var` Variable_Declaration and attach a suggestion inline fix replacing `"var"` -> `"let"`.
@(private = "file")
_check_no_var :: proc(ctx: ^Lint_Ctx, node: ast.Ast_Node) {
	vd, ok := node.(^ast.Variable_Declaration)
	if !ok || vd == nil || vd.kind != .Var || vd.declare {
		return
	}
	kw_span := sp.from_bounds(vd.span.start, min(vd.span.start + 3, vd.span.end))
	d := diag.Diagnostic{
		span      = kw_span,
		source_id = ctx.sf.id,
		code      = RULE_NO_VAR,
		severity  = .Warning,
		tag       = "no_var",
		expected  = "let_or_const",
		found     = "var",
		hint      = "use_block_scoped_binding",
	}
	if raw, slice_ok := source.slice(ctx.sf, kw_span); slice_ok && raw == "var" {
		diag.diag_set_fix(&d, diag.Fix_Edit{replacement = "let", span = kw_span}, .Suggestion)
	}
	diag.bag_push(ctx.bag, d)
}

// X9003 (no_unused_vars): flag local let/const/var symbols with 0 resolved CSR references (ignoring `_`-prefixed names).
@(private = "file")
_check_no_unused_vars :: proc(sf: ^source.Source_File, sc: ^semantic.Scoping, bag: ^diag.Diag_Bag) {
	sym_count := semantic.scoping_symbol_count(sc)
	for i in 0 ..< sym_count {
		sym_id := syntax.Symbol_Id(i)
		flags := semantic.scoping_symbol_flags(sc, sym_id)
		if !syntax.symbol_flags_is_variable(flags) {
			continue
		}
		if .Ambient in flags || .Host_Global in flags || .Catch_Variable in flags {
			continue
		}

		name := semantic.scoping_symbol_name(sc, sym_id)
		if len(name) == 0 || name[0] == '_' {
			continue
		}

		refs := semantic.scoping_symbol_resolved_references(sc, sym_id)
		if len(refs) == 0 {
			diag.bag_push(
				bag,
				diag.Diagnostic{
					span      = semantic.scoping_symbol_span(sc, sym_id),
					source_id = sf.id,
					code      = RULE_NO_UNUSED_VARS,
					severity  = .Warning,
					tag       = "no_unused_vars",
					found     = name,
					hint      = "remove_or_prefix_underscore",
				},
			)
		}
	}
}

@(private = "file")
_edit_less :: proc(a, b: source.Text_Edit) -> bool {
	if a.span.start != b.span.start {
		return a.span.start < b.span.start
	}
	return a.span.end < b.span.end
}

@(private = "file")
_filter_non_overlapping :: proc(
	sorted: []source.Text_Edit,
	alloc: mem.Allocator,
) -> []source.Text_Edit {
	if len(sorted) == 0 {
		return nil
	}
	out := make([dynamic]source.Text_Edit, 0, len(sorted), alloc)
	for ed in sorted {
		if len(out) > 0 && ed.span.start < out[len(out) - 1].span.end {
			continue
		}
		_, _ = append(&out, ed)
	}
	return out[:]
}
