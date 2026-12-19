package parser

import "base:runtime"
import "core:log"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"

// =============================================================================
// Shared AST Invariant & Partial-AST Safety Verifiers
// =============================================================================

@(private = "file")
_Invariant_State :: struct {
	t:                    ^testing.T,
	label:                string,
	min_off:              u32,
	max_off:              u32,
	node_count:           u32,
	present_kinds:        ast.Ast_Kind_Set,
	check_monotonicity:   bool,
	check_present_kinds:  bool,
	visited_count:        u32,
	violation_count:      u32,
}

@(private = "file")
_is_invalid_ast_kind :: #force_inline proc "contextless" (k: ast.Ast_Kind) -> bool {
	return k == .Invalid_Expr || k == .Invalid_Stmt || k == .Invalid_Binding || k == .Invalid_Ts_Type
}

@(private = "file")
_invariant_enter_node :: proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
	st := (^_Invariant_State)(ctx.user_data)
	st.visited_count += 1

	kind := ast.node_kind(node)
	id := ast.node_id(node)
	s := ast.node_span(node)

	if kind == .Invalid {
		st.violation_count += 1
		if st.violation_count <= 5 {
			testing.expectf(st.t, false, "[%s] encountered Ast_Kind.Invalid node (id=%d)", st.label, id)
		}
		return .Continue
	}

	if u32(id) >= st.node_count {
		st.violation_count += 1
		if st.violation_count <= 5 {
			testing.expectf(
				st.t,
				false,
				"[%s] node %v has id=%d >= program.node_count=%d",
				st.label,
				kind,
				id,
				st.node_count,
			)
		}
	}

	if st.check_present_kinds && !(kind in st.present_kinds) {
		st.violation_count += 1
		if st.violation_count <= 5 {
			testing.expectf(
				st.t,
				false,
				"[%s] node %v (id=%d) missing from program.present_kinds",
				st.label,
				kind,
				id,
			)
		}
	}

	if !sp.is_valid(s) || s.start < st.min_off || s.end > st.max_off {
		st.violation_count += 1
		if st.violation_count <= 5 {
			testing.expectf(
				st.t,
				false,
				"[%s] node %v (id=%d) span [%d, %d) out of bounds [%d, %d]",
				st.label,
				kind,
				id,
				s.start,
				s.end,
				st.min_off,
				st.max_off,
			)
		}
	}

	if st.check_monotonicity && !_is_invalid_ast_kind(kind) {
		if parent, has_parent := ast.walk_ctx_parent(ctx); has_parent {
			pkind := ast.node_kind(parent)
			if !_is_invalid_ast_kind(pkind) {
				ps := ast.node_span(parent)
				if sp.is_valid(ps) && sp.is_valid(s) {
					if ps.start > s.start || s.end > ps.end {
						st.violation_count += 1
						if st.violation_count <= 5 {
							testing.expectf(
								st.t,
								false,
								"[%s] span monotonicity violation: parent %v [%d, %d) does not enclose child %v [%d, %d)",
								st.label,
								pkind,
								ps.start,
								ps.end,
								kind,
								s.start,
								s.end,
							)
						}
					}
				}
			}
		}
	}

	return .Continue
}

// Verify full AST structural invariants on a valid parse:
//   1. prog != nil and prog.id == NODE_ID_ROOT
//   2. Every visited node has id < prog.node_count, kind in prog.present_kinds,
//      span in [base_offset, base_offset + len(sf.text)], and parent encloses child span.
//   3. ast.node_at_offset at start/mid/end offsets completes cleanly.
@(private)
verify_ast_invariants :: proc(
	t: ^testing.T,
	prog: ^ast.Program,
	sf: ^source.Source_File,
	label: string,
	scratch_alloc: runtime.Allocator,
) {
	testing.expectf(t, prog != nil, "[%s] program must not be nil", label)
	if prog == nil {
		return
	}
	testing.expectf(
		t,
		prog.id == syntax.NODE_ID_ROOT,
		"[%s] program.id=%d, want NODE_ID_ROOT (%d)",
		label,
		prog.id,
		syntax.NODE_ID_ROOT,
	)

	min_off := sf.desc.base_offset
	max_off := min_off + u32(len(sf.text))

	state := _Invariant_State{
		t                   = t,
		label               = label,
		min_off             = min_off,
		max_off             = max_off,
		node_count          = prog.node_count,
		present_kinds       = prog.present_kinds,
		check_monotonicity  = true,
		check_present_kinds = true,
	}

	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, scratch_alloc, &state)
	defer ast.walk_ctx_destroy(&wctx)

	visitor := ast.Visitor{
		enter_node = _invariant_enter_node,
	}
	ast.walk_program(prog, &visitor, &wctx)
	testing.expectf(t, state.visited_count >= 1, "[%s] walk_program must visit at least Program", label)

	_exercise_node_at_offset(prog, min_off, max_off, scratch_alloc)
}

// Verify partial-AST safety on malformed/recovered parses:
//   1. prog != nil and prog.id == NODE_ID_ROOT
//   2. walk_program visits all nodes without panic; all ids < node_count and spans in bounds.
//   3. ast.node_at_offset at start/mid/end offsets completes without panic.
@(private)
verify_partial_ast_safety :: proc(
	t: ^testing.T,
	prog: ^ast.Program,
	sf: ^source.Source_File,
	label: string,
	scratch_alloc: runtime.Allocator,
) {
	testing.expectf(t, prog != nil, "[%s] partial program must not be nil", label)
	if prog == nil {
		return
	}
	testing.expectf(
		t,
		prog.id == syntax.NODE_ID_ROOT,
		"[%s] partial program.id=%d, want NODE_ID_ROOT",
		label,
		prog.id,
	)

	min_off := sf.desc.base_offset
	max_off := min_off + u32(len(sf.text))

	state := _Invariant_State{
		t                   = t,
		label               = label,
		min_off             = min_off,
		max_off             = max_off,
		node_count          = prog.node_count,
		present_kinds       = prog.present_kinds,
		check_monotonicity  = false,
		check_present_kinds = false,
	}

	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, scratch_alloc, &state)
	defer ast.walk_ctx_destroy(&wctx)

	visitor := ast.Visitor{
		enter_node = _invariant_enter_node,
	}
	ast.walk_program(prog, &visitor, &wctx)
	testing.expectf(t, state.visited_count >= 1, "[%s] partial walk_program must visit Program", label)

	_exercise_node_at_offset(prog, min_off, max_off, scratch_alloc)
}

@(private = "file")
_exercise_node_at_offset :: proc(
	prog: ^ast.Program,
	min_off: u32,
	max_off: u32,
	scratch_alloc: runtime.Allocator,
) {
	mid_off := min_off + (max_off - min_off) / 2
	offsets := [3]u32{min_off, mid_off, max_off}
	ancestors := make([dynamic]ast.Ast_Node, 0, 16, scratch_alloc)
	defer delete(ancestors)

	for off in offsets {
		_, _ = ast.node_at_offset(prog, off, .Inclusive_End)
		_, _ = ast.node_at_offset(prog, off, .Exclusive_End)
	}
	_, _ = ast.node_at_offset(prog, mid_off, .Inclusive_End, &ancestors)
}

// =============================================================================
// Fixture Path Resolution Helpers
// =============================================================================

@(private = "file")
_resolve_oxc_misc_dir :: proc(subdir: string) -> (string, bool) {
	if env_root, has_env := os.lookup_env("MIMIR_OXC_ROOT", context.allocator); has_env {
		defer delete(env_root, context.allocator)
		p := strings.concatenate({env_root, "/tasks/coverage/misc/", subdir}, context.allocator)
		if os.is_directory(p) {
			return p, true
		}
		delete(p, context.allocator)
	}
	candidates := [2]string{
		strings.concatenate({"references/oxc/tasks/coverage/misc/", subdir}, context.allocator),
		strings.concatenate({"../../references/oxc/tasks/coverage/misc/", subdir}, context.allocator),
	}
	defer {
		delete(candidates[0], context.allocator)
		delete(candidates[1], context.allocator)
	}
	for c in candidates {
		if os.is_directory(c) {
			return strings.clone(c, context.allocator), true
		}
	}
	return "", false
}

@(private = "file")
_is_pure_js_filename :: proc(name: string) -> bool {
	return strings.has_suffix(name, ".js") || strings.has_suffix(name, ".mjs") || strings.has_suffix(name, ".cjs")
}

// =============================================================================
// 1. Oxc `misc/pass` Pure JS Conformance Test
// =============================================================================

@(test)
test_oxc_misc_pass_pure_js :: proc(t: ^testing.T) {
	pass_dir, found := _resolve_oxc_misc_dir("pass")
	if !found {
		log.info("Skipping test_oxc_misc_pass_pure_js: references/oxc/tasks/coverage/misc/pass not present")
		return
	}
	defer delete(pass_dir, context.allocator)

	entries, dir_err := os.read_all_directory_by_path(pass_dir, context.allocator)
	testing.expectf(t, dir_err == nil, "read_all_directory_by_path(%s) failed: %v", pass_dir, dir_err)
	if dir_err != nil {
		return
	}
	defer os.file_info_slice_delete(entries, context.allocator)

	// Sort deterministically by filename.
	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})

	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	tested_count := 0
	failed_count := 0

	for fi in entries {
		if fi.type != .Regular || !_is_pure_js_filename(fi.name) {
			continue
		}

		data, read_err := os.read_entire_file(fi.fullpath, context.allocator)
		testing.expectf(t, read_err == nil, "failed to read %s: %v", fi.name, read_err)
		if read_err != nil {
			continue
		}
		defer delete(data, context.allocator)

		desc, desc_ok := source.descriptor_from_path(fi.name)
		testing.expectf(t, desc_ok, "descriptor_from_path failed for %s", fi.name)

		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, fi.name, string(data), desc)
		testing.expectf(t, sf_err == nil, "from_bytes failed for %s: %v", fi.name, sf_err)
		if sf_err != nil {
			continue
		}

		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		res := parse(&a, &sf, &bag)
		context.allocator = prev_alloc

		tested_count += 1
		if res.has_errors || res.has_fatal_error || len(bag.items) > 0 {
			failed_count += 1
			first_code := bag.items[0].code if len(bag.items) > 0 else diag.DIAG_NONE
			first_tag := bag.items[0].tag if len(bag.items) > 0 else ""
			first_span := bag.items[0].span if len(bag.items) > 0 else sp.SPAN_EMPTY
			testing.expectf(
				t,
				false,
				"Oxc pass fixture %s failed: errors=%v fatal=%v diags=%d first=(code=%v tag=%q span=[%d,%d))",
				fi.name,
				res.has_errors,
				res.has_fatal_error,
				len(bag.items),
				first_code,
				first_tag,
				first_span.start,
				first_span.end,
			)
		} else {
			verify_ast_invariants(t, res.program, &sf, fi.name, context.allocator)

			// Also verify omit_parens=true parses cleanly and preserves all AST invariants.
			arena.reset(&a)
			_ = diag.bag_init(&bag, {}, arena.allocator(&a))
			context.allocator = runtime.panic_allocator()
			res_omit := parse(&a, &sf, &bag, Parse_Options{omit_parens = true})
			context.allocator = prev_alloc
			if res_omit.has_errors || res_omit.has_fatal_error || len(bag.items) > 0 {
				failed_count += 1
				testing.expectf(
					t,
					false,
					"Oxc pass fixture %s (omit_parens=true) failed: errors=%v fatal=%v diags=%d",
					fi.name,
					res_omit.has_errors,
					res_omit.has_fatal_error,
					len(bag.items),
				)
			} else {
				verify_ast_invariants(t, res_omit.program, &sf, fi.name, context.allocator)
			}

			// Also verify retain_tokens=true + attach_comments=true together (critical after TLA reparse).
			arena.reset(&a)
			_ = diag.bag_init(&bag, {}, arena.allocator(&a))
			context.allocator = runtime.panic_allocator()
			res_full := parse(&a, &sf, &bag, Parse_Options{retain_tokens = true, attach_comments = true})
			context.allocator = prev_alloc
			if res_full.has_errors || res_full.has_fatal_error || len(bag.items) > 0 {
				failed_count += 1
				testing.expectf(
					t,
					false,
					"Oxc pass fixture %s (retain_tokens+attach_comments) failed: errors=%v fatal=%v diags=%d",
					fi.name,
					res_full.has_errors,
					res_full.has_fatal_error,
					len(bag.items),
				)
			} else {
				_verify_tokens_monotonic(t, res_full.tokens, &sf, fi.name)
				testing.expect_value(t, len(res_full.program.comment_table.indices), len(res_full.program.comments))
			}
		}
	}

	testing.expectf(
		t,
		tested_count == 110,
		"expected all 110 Oxc misc/pass pure JS fixtures tested, got %d (failed=%d)",
		tested_count,
		failed_count,
	)
}

// =============================================================================
// 2. Oxc `misc/fail` Pure JS Parser-Error Conformance Test
// =============================================================================

@(test)
test_oxc_misc_fail_pure_js_parser_errors :: proc(t: ^testing.T) {
	fail_dir, found := _resolve_oxc_misc_dir("fail")
	if !found {
		log.info("Skipping test_oxc_misc_fail_pure_js_parser_errors: references/oxc/tasks/coverage/misc/fail not present")
		return
	}
	defer delete(fail_dir, context.allocator)

	// Curated parser-level pure JS error fixtures (including regex pattern and unambiguous-TLA fixtures).
	curated_fail_files := [?]string{
		// Cover grammar, arrows & In context
		"arrow-block-body-in-context.js",
		"arrow-expression-body-in.js",
		"minus-yield-100.js",
		"parenthesized-arrow-parameter-default.js",
		"rest-assignment-target.js",
		"rest-binding-element.js",
		"rest-parameter-default-await-yield.js",
		"oxc-11487.cjs",
		"oxc-11487.mjs",
		"oxc-232.js",
		"oxc-29896.js",
		// Coalesce ?? mixing with || / &&
		"coalesce-partial-parens-final-left-and.js",
		"coalesce-partial-parens-final-left-or.js",
		"coalesce-partial-parens-final-right-and.js",
		"coalesce-partial-parens-final-right-or.js",
		"coalesce-partial-parens-left-and.js",
		"coalesce-partial-parens-left-or.js",
		"coalesce-partial-parens-right-and.js",
		"coalesce-partial-parens-right-or.js",
		// Classes, accessors & decorators
		"async-field.js",
		"auto-accessor-get-or-set-same-line.js",
		"auto-accessor-initializer-await.js",
		"auto-accessor-initializer-yield.js",
		"auto-accessor-static-reserved-names.js",
		"auto-accessor-static-same-line.js",
		"class-element-default-modifier.js",
		"class-field-comma-expression.js",
		"decorated-constructor.js",
		"decorated-export-all.mjs",
		"decorated-export-in-block.mjs",
		"decorated-export-named.mjs",
		"decorated-export-without-class.mjs",
		"decorator-expression-invalid.js",
		"decorator-nested-body-context.js",
		"js-decorated-class-ts-modifiers.js",
		"js-export-default-abstract-class.js",
		"js-export-default-interface.js",
		"oxc-11453.js",
		"oxc-11472.js",
		"oxc-11485.js",
		"oxc-2144.js",
		"oxc-22515.js",
		"oxc-27290-declare.js",
		"oxc-27290-escaped.js",
		"oxc-27290-private.js",
		"oxc-27290-protected.js",
		"oxc-27290-readonly.js",
		"oxc-27290-repeated.js",
		"type-arguments-in-js.js",
		// CommonJS / Module / Import / Export / Lone surrogates
		"commonjs-export-statement.cjs",
		"commonjs-import-meta.cjs",
		"commonjs-import-statement.cjs",
		"commonjs-top-level-await.cjs",
		"escaped-import-phase.js",
		"export-default-duplicate-surrogate-source.js",
		"export-duplicate-surrogate-source.js",
		"export-duplicate-surrogate-source-reversed.js",
		"export-from-missing-source-eof.js",
		"export-from-missing-source-newline.js",
		"export-from-missing-source-semicolon.js",
		"export-from-prior-lexer-error.js",
		"export-from-unterminated-comment.js",
		"export-from-unterminated-source.js",
		"export-name-lone-surrogate-from.js",
		"export-name-lone-surrogate.js",
		"export-name-lone-surrogate-star.js",
		"export-namespace-default-duplicate-surrogate-source.js",
		"export-namespace-duplicate-surrogate-source.js",
		"import-defer-without-from.js",
		"import-from-str.js",
		"import-name-lone-surrogate.js",
		"import-source-from-named.js",
		"import-source-from-namespace.js",
		"import-source-non-from.js",
		"import-source-without-from.js",
		"import-sync-expression.js",
		"import-without-from.js",
		"oxc-11532.js",
		"oxc-23458.js",
		// Imbalanced delimiters, escapes, numbers, optional chain, for/let/using/switch/diff markers
		"await-expr-in-block-in-class-static-block.mjs",
		"await-using-context.js",
		"diff-markers.js",
		"escape-00.js",
		"escaped-in-after-newline.js",
		"escaped-instanceof-after-newline.js",
		"for-await-using-in-initializer.js",
		"for-escaped-let-declaration.cjs",
		"for-in-escaped-let-declaration.cjs",
		"for-of-escaped-let-declaration.cjs",
		"for-using-in-initializer.js",
		"function-type-parameters-missing-name.js",
		"html-comment-in-module.mjs",
		"html-comment-with-esm.js",
		"imbalanced-array-expr.js",
		"imbalanced-call-expr.js",
		"imbalanced-export-expr.js",
		"imbalanced-import-decl-attr.js",
		"imbalanced-import-decl.js",
		"imbalanced-new-expr.js",
		"imbalanced-object-expr.js",
		"imbalanced-parenthesized-expr.js",
		"irregular-whitespace-nel.js",
		"irregular-whitespace-zwsp.js",
		"jsx-in-js.js",
		"jsx-like-in-js.js",
		"missing-conditional-alternative.js",
		"numeric-exponent-legacy-follow.cjs",
		"numeric-exponent-zero-follow.js",
		"oxc-10638.js",
		"oxc-10639.js",
		"oxc-11538.js",
		"oxc-169.js",
		"oxc-23681.js",
		"oxc-25149-const-initializer.js",
		"oxc-25149-let-initializer.js",
		"oxc-25149-var-array-pattern-initializer.js",
		"oxc-25149-var-object-pattern-initializer.js",
		"oxc-4111-1.js",
		"oxc-9497.js",
		"oxc-9525-1.js",
		"oxc-9525-2.js",
		"oxc-9525-3.js",
		"regex-non-ascii-flag.js",
		"script-top-level-using.js",
		"semantic-for-await-in-block-in-static-block.mjs",
		"switch-invalid-clause.js",
		"yield-of-outside-generator.cjs",
		// RegExp pattern validation (mimir:regex)
		"regexp-duplicate-name-in-own-disjunction.js",
		"regexp-duplicate-names-nested-class-strings.js",
		"regexp-duplicate-names-separate-disjunctions.js",
		"regexp-modifier-group-capture-count.js",
		"regexp-unicode-class-control-digit.js",
		"regexp-unicode-leading-zero-reference.js",
		// Unambiguous top-level-await reparsing & retry
		"await-arrow-parameter-before-export.js",
		"unambiguous-await-fatal-module.js",
		"unambiguous-await-fatal-script.js",
		"unambiguous-await-reparse-binding.js",
		"unambiguous-await-reparse-break-label.js",
		"unambiguous-await-reparse-fatal.js",
		"unambiguous-await-reparse-import-default.js",
		"unambiguous-await-reparse-import-namespace.js",
		"unambiguous-await-reparse-kept-errors.js",
		"unambiguous-await-reparse-regex-export.js",
		"unambiguous-await-retry-cover-initialized-name.js",
		"unambiguous-await-retry-html-comment-before.js",
		"unambiguous-await-retry-html-comment.js",
		"unambiguous-await-retry-lexer-error.js",
		"unambiguous-await-retry-pure.js",
	}

	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	tested_count := 0
	for name in curated_fail_files {
		fullpath := strings.concatenate({fail_dir, "/", name}, context.allocator)
		defer delete(fullpath, context.allocator)

		data, read_err := os.read_entire_file(fullpath, context.allocator)
		testing.expectf(t, read_err == nil, "failed to read curated fail fixture %s: %v", name, read_err)
		if read_err != nil {
			continue
		}
		defer delete(data, context.allocator)

		desc, desc_ok := source.descriptor_from_path(name)
		testing.expectf(t, desc_ok, "descriptor_from_path failed for %s", name)

		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, name, string(data), desc)
		testing.expectf(t, sf_err == nil, "from_bytes failed for %s: %v", name, sf_err)
		if sf_err != nil {
			continue
		}

		tested_count += 1

		modes := [2]Recovery_Mode{.Fail_Fast, .Sync_Statements}
		for mode in modes {
			arena.reset(&a)
			bag: diag.Diag_Bag
			_ = diag.bag_init(&bag, {}, arena.allocator(&a))

			prev_alloc := context.allocator
			context.allocator = runtime.panic_allocator()
			res := parse(&a, &sf, &bag, Parse_Options{recovery_mode = mode})
			context.allocator = prev_alloc

			testing.expectf(
				t,
				res.has_errors || res.has_fatal_error,
				"Oxc fail fixture %s (mode=%v) unexpectedly parsed with 0 errors",
				name,
				mode,
			)
			verify_partial_ast_safety(t, res.program, &sf, name, context.allocator)
		}
	}

	testing.expectf(t, tested_count >= 145, "expected >= 145 curated Oxc fail fixtures tested, got %d", tested_count)
}

@(private = "file")
_verify_tokens_monotonic :: proc(
	t: ^testing.T,
	tokens: []lexer.Token,
	sf: ^source.Source_File,
	label: string,
	loc := #caller_location,
) {
	testing.expectf(t, len(tokens) >= 1, "[%s] retain_tokens must yield at least EOF token", label, loc = loc)
	if len(tokens) == 0 {
		return
	}
	min_off := sf.desc.base_offset
	max_off := min_off + u32(len(sf.text))
	prev_end := min_off
	for tok, i in tokens {
		testing.expectf(
			t,
			tok.start >= prev_end && tok.end >= tok.start && tok.end <= max_off,
			"[%s] token[%d] (%v) span [%d,%d) not monotonic after %d (max %d)",
			label,
			i,
			tok.kind,
			tok.start,
			tok.end,
			prev_end,
			max_off,
			loc = loc,
		)
		prev_end = tok.end
	}
	testing.expectf(
		t,
		tokens[len(tokens) - 1].kind == .Eof,
		"[%s] last retained token must be .Eof, got %v",
		label,
		tokens[len(tokens) - 1].kind,
		loc = loc,
	)
}

@(test)
test_phase5_tla_regex_comments_integration :: proc(t: ^testing.T) {
	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	// 1. TLA Path A: `/* @__PURE__ */ await(x);\nexport {};`
	// Reparse under `+.Await` must turn `await(x)` into `Await_Expr`, un-apply `@__PURE__`,
	// keep monotonic retained tokens, and attach comments cleanly.
	{
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))
		src := "/* @__PURE__ */ await(x);\nexport {};"
		sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "tla_pure.js", src, source.descriptor_js(.Unambiguous))

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		res := parse(&a, &sf, &bag, Parse_Options{retain_tokens = true, attach_comments = true})
		context.allocator = prev_alloc

		testing.expect(t, !res.has_errors, "tla_pure should parse without errors")
		testing.expect(t, .Is_Module in res.program.flags, "tla_pure must be a Module")
		testing.expect_value(t, len(res.program.body), 2)
		es, is_es := res.program.body[0].(^ast.Expr_Stmt)
		testing.expect(t, is_es && es != nil, "stmt 0 must be Expr_Stmt")
		if is_es && es != nil {
			_, is_await := es.expression.(^ast.Await_Expr)
			testing.expect(t, is_await, "stmt 0 expr must be Await_Expr after TLA reparse")
		}
		testing.expect_value(t, len(res.program.comments), 1)
		testing.expect_value(t, res.program.comments[0].annotation, ast.Comment_Annotation.None)
		testing.expect_value(t, len(res.program.comment_table.indices), 1)
		_verify_tokens_monotonic(t, res.tokens, &sf, "tla_pure")
	}

	// 2. TLA Path A with regex swallowing export: `await /x; export {}; y/u;`
	// Must remain a Module and report a `mimir:regex` pattern error with Has_Invalid_Pattern.
	{
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))
		src := "await /x; export {}; y/u;"
		sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "tla_rx_exp.js", src, source.descriptor_js(.Unambiguous))

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		res := parse(&a, &sf, &bag, Parse_Options{retain_tokens = true, attach_comments = true})
		context.allocator = prev_alloc

		testing.expect(t, res.has_errors && !res.has_fatal_error, "tla_rx_exp must report non-fatal regex error")
		testing.expect(t, .Is_Module in res.program.flags, "tla_rx_exp must remain Module")
		testing.expect_value(t, len(res.program.body), 1)
		if es, ok := res.program.body[0].(^ast.Expr_Stmt); ok && es != nil {
			if aw, ok2 := es.expression.(^ast.Await_Expr); ok2 && aw != nil {
				rx, is_rx := aw.argument.(^ast.RegExp_Literal)
				testing.expect(t, is_rx && rx != nil, "await operand must be RegExp_Literal")
				if is_rx && rx != nil {
					testing.expect(t, .Has_Invalid_Pattern in rx.lit_flags, "regex must be marked Has_Invalid_Pattern")
				}
			}
		}
		_verify_tokens_monotonic(t, res.tokens, &sf, "tla_rx_exp")
	}

	// 3. TLA Path B (commit as Module): preserves pre-checkpoint dynamic imports, comments, and tokens.
	{
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))
		src := "import('a');\nawait /x/; // c\nimport('b');\nexport {};"
		sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "tla_pathb_mod.js", src, source.descriptor_js(.Unambiguous))

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		res := parse(&a, &sf, &bag, Parse_Options{retain_tokens = true, attach_comments = true})
		context.allocator = prev_alloc

		testing.expect(t, !res.has_errors, "tla_pathb_mod must succeed")
		testing.expect(t, .Is_Module in res.program.flags, "tla_pathb_mod must commit as Module")
		testing.expect_value(t, len(res.program.body), 4)
		testing.expect_value(t, len(res.module_record.dynamic_imports), 2)
		testing.expect_value(t, string(res.module_record.dynamic_imports[0].specifier), "a")
		testing.expect_value(t, string(res.module_record.dynamic_imports[1].specifier), "b")
		testing.expect_value(t, len(res.program.comments), 1)
		trail := ast.node_comments(&res.program.comment_table, ast.node_rawptr(ast.stmt_to_node(res.program.body[1])), .Trailing)
		testing.expect_value(t, len(trail), 1)
		_verify_tokens_monotonic(t, res.tokens, &sf, "tla_pathb_mod")
	}

	// 4. TLA Path B (restore as Script): `/*#__PURE__*/ await(f());\nlet let = 1;`
	// Retry as Module also fails, so exact Script parse (incl. applied @__PURE__ & tokens) must be restored!
	{
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))
		src := "/*#__PURE__*/ await(f());\nlet let = 1;"
		sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "tla_pathb_script.js", src, source.descriptor_js(.Unambiguous))

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		res := parse(&a, &sf, &bag, Parse_Options{retain_tokens = true, attach_comments = true})
		context.allocator = prev_alloc

		testing.expect(t, res.has_errors, "tla_pathb_script must report error on `let let = 1`")
		testing.expect(t, !(.Is_Module in res.program.flags), "tla_pathb_script must restore Script goal")
		testing.expect_value(t, len(res.program.body), 2)
		if es, ok := res.program.body[0].(^ast.Expr_Stmt); ok && es != nil {
			call, is_call := es.expression.(^ast.Call_Expr)
			testing.expect(t, is_call && call != nil, "stmt 0 must be restored as Call_Expr")
			if is_call && call != nil {
				testing.expect(t, call.pure, "restored Call_Expr must retain pure=true")
				lead := ast.node_comments(&res.program.comment_table, rawptr(call), .Leading)
				testing.expect_value(t, len(lead), 1)
			}
		}
		testing.expect_value(t, len(res.program.comments), 1)
		testing.expect_value(t, res.program.comments[0].annotation, ast.Comment_Annotation.Pure)
		_verify_tokens_monotonic(t, res.tokens, &sf, "tla_pathb_script")
	}

	// 5. HTML comments disqualify Path B Module commit (both before and after `await /x/;`).
	for src in ([2]string{"<!-- c\nawait /x/;", "await /x/;\n--> c"}) {
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))
		sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "html_tla.js", src, source.descriptor_js(.Unambiguous))

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		res := parse(&a, &sf, &bag, Parse_Options{recovery_mode = .Sync_Statements})
		context.allocator = prev_alloc

		testing.expect(t, res.has_errors, "HTML comment + invalid script await must error")
		testing.expect(t, !(.Is_Module in res.program.flags), "HTML comment must prevent Module commit")
	}

	// 6. RegExp validation default vs opt-out (`skip_regex_validation`).
	{
		src := "/(?<x>a|(?<x>b))/u;"
		sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "rx_opt.js", src, source.descriptor_js(.Module))

		// Default: validated via mimir:regex -> error + Has_Invalid_Pattern.
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))
		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		res_def := parse(&a, &sf, &bag)
		context.allocator = prev_alloc

		testing.expect(t, res_def.has_errors, "default parse must reject duplicate group name in same disjunction")
		testing.expect(t, len(bag.items) > 0 && bag.items[0].code == diag.DIAG_R_DUPLICATE_GROUP_NAME, "expected DIAG_R_DUPLICATE_GROUP_NAME")
		if es, ok := res_def.program.body[0].(^ast.Expr_Stmt); ok && es != nil {
			if rx, ok2 := es.expression.(^ast.RegExp_Literal); ok2 && rx != nil {
				testing.expect(t, .Has_Invalid_Pattern in rx.lit_flags, "lit_flags must contain Has_Invalid_Pattern")
			}
		}

		// Opt-out: skip_regex_validation = true -> 0 errors, Has_Invalid_Pattern not set.
		arena.reset(&a)
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))
		context.allocator = runtime.panic_allocator()
		res_skip := parse(&a, &sf, &bag, Parse_Options{skip_regex_validation = true})
		context.allocator = prev_alloc

		testing.expect(t, !res_skip.has_errors, "skip_regex_validation=true must bypass mimir:regex")
		if es, ok := res_skip.program.body[0].(^ast.Expr_Stmt); ok && es != nil {
			if rx, ok2 := es.expression.(^ast.RegExp_Literal); ok2 && rx != nil {
				testing.expect(t, !(.Has_Invalid_Pattern in rx.lit_flags), "Has_Invalid_Pattern must not be set when skipped")
			}
		}
	}
}

// =============================================================================
// 3. Deterministic Partial-AST Safety Fuzz Test (450+ Cases, 0 Implicit Allocs)
// =============================================================================

@(private = "file")
_xorshift64 :: proc "contextless" (state: ^u64) -> u64 {
	x := state^
	x ~= x << 13
	x ~= x >> 7
	x ~= x << 17
	state^ = x
	return x
}

@(test)
test_deterministic_partial_ast_safety_fuzz :: proc(t: ^testing.T) {
	seeds := [?]string{
		`export default class A extends B { @dec static { using x = y; } accessor #p = 1; async *m({a = 1, ...r} = {}) { return await import('./x.js', { with: { type: 'json' } }); } }`,
		`const f = async (x = (a ?? b), [y, ...z] = arr) => x?.y?.[0]?.() + ` + "`hi ${x + /a\\/b/gi.source}`" + `;`,
		`label: for (let {a: [b = 1]} of xs) { switch (b) { case 1: try { throw /abc/u; } catch ({message}) { break label; } finally {} default: continue; } }`,
		`import defer * as ns from "m" with { type: "json" }; export { a as "b", c } from "d"; export * as all from "e";`,
		`function* g() { yield* (a ? b : c); let[0] = 1; new.target; import.meta; }`,
		`({ get x() { return super.x; }, set x(v) { super[0] = v; }, async *[sym]() {} });`,
		`a / b / c; return /re/g; if (x) /re/; {} /re/g; function f(){} /re/g;`,
		`try { for await (const x of y) { if (x) using z = x; } } catch {}`,
	}

	fragments := [?]string{
		"(", ")", "[", "]", "{", "}", "`", "${", "/*", "*/", "//", "'", `"`, "/", "\\",
		"=>", "...", "?.", "??", "??=", "**", "++", "--", ";", ",", ":", "?", "@", "#",
		"async", "await", "yield", "let", "const", "var", "using", "class", "extends",
		"static", "accessor", "get", "set", "function", "return", "for", "of", "in",
		"import", "export", "from", "with", "assert", "default", "switch", "case", "try",
		"catch", "finally", "super", "new", "target", "meta", "<<<<<<<", "=======", ">>>>>>>",
		"\n", "\r\n", "\x00", "\xff\xfe", "\xc3\x28", "\u2028", "\u2029", "\\u{110000}", "\\uD800",
	}

	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	buf := make([dynamic]u8, 0, 1024, context.allocator)
	defer delete(buf)

	rng: u64 = 0x5EED_CAFE_BABE_1337
	total_cases :: 450

	for iter in 0 ..< total_cases {
		clear(&buf)
		kind := _xorshift64(&rng) % 6
		switch kind {
		case 0:
			// Truncate a valid JS seed at a random byte boundary.
			s := seeds[_xorshift64(&rng) % u64(len(seeds))]
			cut := int(_xorshift64(&rng) % u64(len(s) + 1))
			_, _ = append(&buf, ..transmute([]u8)s[:cut])
		case 1:
			// Splice a random fragment into a random position of a seed.
			s := seeds[_xorshift64(&rng) % u64(len(seeds))]
			pos := int(_xorshift64(&rng) % u64(len(s) + 1))
			frag := fragments[_xorshift64(&rng) % u64(len(fragments))]
			_, _ = append(&buf, ..transmute([]u8)s[:pos])
			_, _ = append(&buf, ..transmute([]u8)frag)
			_, _ = append(&buf, ..transmute([]u8)s[pos:])
		case 2:
			// Random token soup (6..24 fragments separated by spaces or nothing).
			n := int(6 + (_xorshift64(&rng) % 19))
			for _ in 0 ..< n {
				frag := fragments[_xorshift64(&rng) % u64(len(fragments))]
				_, _ = append(&buf, ..transmute([]u8)frag)
				if (_xorshift64(&rng) & 1) == 0 {
					_, _ = append(&buf, ' ')
				}
			}
		case 3:
			// Deeply nested brackets/parens/braces/templates + payload.
			depth := int(20 + (_xorshift64(&rng) % 60))
			open_ch: u8 = '('
			close_ch: u8 = ')'
			switch _xorshift64(&rng) % 4 {
			case 0:
				open_ch, close_ch = '(', ')'
			case 1:
				open_ch, close_ch = '[', ']'
			case 2:
				open_ch, close_ch = '{', '}'
			case 3:
				for _ in 0 ..< depth {
					_, _ = append(&buf, "`${")
				}
				_, _ = append(&buf, 'x')
				for _ in 0 ..< depth / 2 {
					_, _ = append(&buf, "}`")
				}
				open_ch = 0
			}
			if open_ch != 0 {
				for _ in 0 ..< depth {
					_, _ = append(&buf, open_ch)
				}
				_, _ = append(&buf, 'x')
				close_count := int(_xorshift64(&rng) % u64(depth + 1))
				for _ in 0 ..< close_count {
					_, _ = append(&buf, close_ch)
				}
			}
		case 4:
			// Combine two seeds with random byte corruptions (including invalid UTF-8 bytes).
			s1 := seeds[_xorshift64(&rng) % u64(len(seeds))]
			s2 := seeds[_xorshift64(&rng) % u64(len(seeds))]
			_, _ = append(&buf, ..transmute([]u8)s1)
			_, _ = append(&buf, '\n')
			_, _ = append(&buf, ..transmute([]u8)s2)
			muts := int(1 + (_xorshift64(&rng) % 8))
			for _ in 0 ..< muts {
				if len(buf) > 0 {
					idx := int(_xorshift64(&rng) % u64(len(buf)))
					buf[idx] = u8(_xorshift64(&rng) & 0xFF)
				}
			}
		case 5:
			// Delete a random slice out of a seed.
			s := seeds[_xorshift64(&rng) % u64(len(seeds))]
			p1 := int(_xorshift64(&rng) % u64(len(s) + 1))
			p2 := int(_xorshift64(&rng) % u64(len(s) + 1))
			if p1 > p2 {
				p1, p2 = p2, p1
			}
			_, _ = append(&buf, ..transmute([]u8)s[:p1])
			_, _ = append(&buf, ..transmute([]u8)s[p2:])
		}

		mod_kind := source.Module_Kind.Module if (iter & 1) == 0 else source.Module_Kind.Script
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "fuzz.js", string(buf[:]), source.descriptor_js(mod_kind))
		if sf_err != nil {
			continue
		}

		modes := [2]Recovery_Mode{.Fail_Fast, .Sync_Statements}
		for mode in modes {
			arena.reset(&a)
			bag: diag.Diag_Bag
			_ = diag.bag_init(&bag, {}, arena.allocator(&a))

			prev_alloc := context.allocator
			context.allocator = runtime.panic_allocator()
			res := parse(&a, &sf, &bag, Parse_Options{
				recovery_mode       = mode,
				max_recursion_depth = 64,
				max_recoveries      = 16,
			})
			context.allocator = prev_alloc

			verify_partial_ast_safety(t, res.program, &sf, "fuzz", context.allocator)
		}
	}
}
