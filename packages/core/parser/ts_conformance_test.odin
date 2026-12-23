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
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"

// =============================================================================
// Helpers
// =============================================================================

@(private = "file")
_ts_resolve_oxc_misc_dir :: proc(subdir: string) -> (string, bool) {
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
_is_pure_ts_filename :: proc(name: string) -> bool {
	return strings.has_suffix(name, ".ts") || strings.has_suffix(name, ".mts") || strings.has_suffix(name, ".cts")
}

@(private = "file")
_verify_ts_descriptor :: proc(t: ^testing.T, name: string, desc: source.Source_Descriptor, loc := #caller_location) {
	testing.expectf(t, source.descriptor_is_ts(desc), "[%s] descriptor_is_ts must be true", name, loc = loc)
	testing.expectf(t, !source.descriptor_is_jsx(desc), "[%s] pure TS must not enable JSX", name, loc = loc)

	is_dts := strings.has_suffix(name, ".d.ts") || strings.has_suffix(name, ".d.mts") || strings.has_suffix(name, ".d.cts")
	if is_dts {
		testing.expectf(
			t,
			desc.language == .TypeScript_Definition && source.descriptor_is_dts(desc),
			"[%s] declaration file must have TypeScript_Definition language",
			name,
			loc = loc,
		)
	} else {
		testing.expectf(
			t,
			desc.language == .TypeScript && !source.descriptor_is_dts(desc),
			"[%s] non-declaration file must have TypeScript language",
			name,
			loc = loc,
		)
	}

	if strings.has_suffix(name, ".cts") {
		testing.expectf(t, desc.module_kind == .CommonJS, "[%s] .cts must have CommonJS module_kind", name, loc = loc)
	} else if strings.has_suffix(name, ".mts") {
		testing.expectf(t, desc.module_kind == .Module, "[%s] .mts must have Module module_kind", name, loc = loc)
	} else {
		testing.expectf(t, desc.module_kind == .Unambiguous, "[%s] .ts must have Unambiguous module_kind", name, loc = loc)
	}
}

@(private = "file")
_ts_verify_tokens_and_comments :: proc(
	t: ^testing.T,
	res: Parse_Result,
	sf: ^source.Source_File,
	label: string,
	loc := #caller_location,
) {
	tokens := res.tokens
	testing.expectf(t, len(tokens) >= 1, "[%s] retain_tokens must yield at least EOF token", label, loc = loc)
	if len(tokens) > 0 {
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

	if res.program != nil {
		testing.expect_value(t, len(res.program.comment_table.indices), len(res.program.comments))
		prev_start: u32 = 0
		for c, i in res.program.comments {
			if i > 0 {
				testing.expectf(
					t,
					c.span.start > prev_start,
					"[%s] comments[%d] span.start=%d not strictly ascending after %d",
					label,
					i,
					c.span.start,
					prev_start,
					loc = loc,
				)
			}
			prev_start = c.span.start
		}
		prev_key: uintptr = 0
		for entry, i in res.program.comment_table.entries {
			key := uintptr(entry.node_ptr)
			if i > 0 {
				testing.expectf(
					t,
					key > prev_key,
					"[%s] comment_table.entries[%d].node_ptr=%x not strictly ascending after %x",
					label,
					i,
					key,
					prev_key,
					loc = loc,
				)
			}
			prev_key = key
		}
	}
}

// =============================================================================
// 1. Oxc `misc/pass` Pure TS Conformance Test (All 87 Fixtures × 3 Option Sets)
// =============================================================================

@(test)
test_oxc_misc_pass_pure_ts :: proc(t: ^testing.T) {
	pass_dir, found := _ts_resolve_oxc_misc_dir("pass")
	if !found {
		log.info("Skipping test_oxc_misc_pass_pure_ts: references/oxc/tasks/coverage/misc/pass not present")
		return
	}
	defer delete(pass_dir, context.allocator)

	entries, dir_err := os.read_all_directory_by_path(pass_dir, context.allocator)
	testing.expectf(t, dir_err == nil, "read_all_directory_by_path(%s) failed: %v", pass_dir, dir_err)
	if dir_err != nil {
		return
	}
	defer os.file_info_slice_delete(entries, context.allocator)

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
		if fi.type != .Regular || !_is_pure_ts_filename(fi.name) {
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
		_verify_ts_descriptor(t, fi.name, desc)

		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, fi.name, string(data), desc)
		testing.expectf(t, sf_err == nil, "from_string failed for %s: %v", fi.name, sf_err)
		if sf_err != nil {
			continue
		}

		tested_count += 1

		// 1. Default options (omit_parens = false)
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		res := parse(&a, &sf, &bag)
		context.allocator = prev_alloc

		if res.has_errors || res.has_fatal_error || len(bag.items) > 0 {
			failed_count += 1
			first_code := bag.items[0].code if len(bag.items) > 0 else diag.DIAG_NONE
			first_tag := bag.items[0].tag if len(bag.items) > 0 else ""
			first_span := bag.items[0].span if len(bag.items) > 0 else sp.SPAN_EMPTY
			testing.expectf(
				t,
				false,
				"Oxc TS pass fixture %s failed: errors=%v fatal=%v diags=%d first=(code=%v tag=%q span=[%d,%d))",
				fi.name,
				res.has_errors,
				res.has_fatal_error,
				len(bag.items),
				first_code,
				first_tag,
				first_span.start,
				first_span.end,
			)
			continue
		}
		verify_ast_invariants(t, res.program, &sf, fi.name, context.allocator)

		// 2. omit_parens = true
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
				"Oxc TS pass fixture %s (omit_parens=true) failed: errors=%v fatal=%v diags=%d",
				fi.name,
				res_omit.has_errors,
				res_omit.has_fatal_error,
				len(bag.items),
			)
		} else {
			verify_ast_invariants(t, res_omit.program, &sf, fi.name, context.allocator)
		}

		// 3. retain_tokens = true, attach_comments = true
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
				"Oxc TS pass fixture %s (retain_tokens+attach_comments) failed: errors=%v fatal=%v diags=%d",
				fi.name,
				res_full.has_errors,
				res_full.has_fatal_error,
				len(bag.items),
			)
		} else {
			verify_ast_invariants(t, res_full.program, &sf, fi.name, context.allocator)
			_ts_verify_tokens_and_comments(t, res_full, &sf, fi.name)
		}
	}

	testing.expectf(
		t,
		tested_count >= 85 && tested_count == 87,
		"expected all 87 Oxc misc/pass pure TS fixtures tested, got %d (failed=%d)",
		tested_count,
		failed_count,
	)
}

// =============================================================================
// 2. Oxc `misc/fail` Pure TS Parser-Error Conformance Test (All 185 Parser Errors)
// =============================================================================

@(test)
test_oxc_misc_fail_pure_ts_parser_errors :: proc(t: ^testing.T) {
	fail_dir, found := _ts_resolve_oxc_misc_dir("fail")
	if !found {
		log.info("Skipping test_oxc_misc_fail_pure_ts_parser_errors: references/oxc/tasks/coverage/misc/fail not present")
		return
	}
	defer delete(fail_dir, context.allocator)

	// All 185 pure TS parser-error fixtures from Oxc `misc/fail/`.
	// Excludes only the 7 pure Phase 6 `mimir:semantic` checks:
	//   arguments-eval-ambient.ts, arguments-eval.ts, arguments-in-static-block.ts,
	//   class-method-overload-lone-surrogate-name.ts, enum-member-after-string.ts,
	//   export-equal-with-normal-export.ts, oxc-13284.ts.
	curated_ts_fail_files := [?]string{
		// Classes, modifiers, accessors, decorators, parameter properties & overloads
		"abstract-declare-property-order.ts",
		"accessor-modifier-abstract-method.ts",
		"accessor-modifier-async-method.ts",
		"accessor-modifier-static-getter.ts",
		"accessor-modifier-static-method.ts",
		"accessor-modifier-static-setter.ts",
		"async-field.ts",
		"auto-accessor-named-get-or-set.ts",
		"auto-accessor-named-static.ts",
		"auto-accessor-static-prototype-ambient.ts",
		"class-computed-key-async-arrow.ts",
		"class-element-default-modifier.ts",
		"constructor-overload-return-type.ts",
		"decorated-constructor-overloads.ts",
		"getter-rest-parameter.ts",
		"implements-expression.ts",
		"implements-reserved.ts",
		"index-signature-reserved.ts",
		"oxc-11484.ts",
		"oxc-11485.ts",
		"oxc-16077.ts",
		"oxc-23170.ts",
		"oxc-5177.ts",
		"oxc-ts-2398.ts",
		"readonly-constructor-ambient.ts",
		"readonly-constructor-overload.ts",
		"readonly-constructor-quoted.ts",
		"readonly-constructor.ts",
		"ts-optional-definite-property-trivia.ts",
		// `import type` / `import =` / `export =` / `export as namespace` / ambient modules
		"ambient-module-import-attributes-readonly.ts",
		"ambient-module-import-attributes-template.ts",
		"escaped-as-after-type-as.ts",
		"escaped-as-after-type-export.ts",
		"escaped-as-after-type-import.ts",
		"escaped-as-before-as.ts",
		"escaped-type-import.ts",
		"escaped-type-specifier.ts",
		"export-default-interface-newline-missing-name.ts",
		"import-equals-modifier-abstract.ts",
		"import-equals-modifier-abstract-type-require.ts",
		"import-equals-modifier-declare-abstract.ts",
		"import-equals-modifier-declare-require.ts",
		"import-equals-modifier-export-abstract.ts",
		"import-equals-modifier-export-declare.ts",
		"import-equals-modifier-export-declare-type-require.ts",
		"import-equals-reserved-word.ts",
		"import-equals-this.ts",
		"import-type-mixed-empty.ts",
		"import-type-mixed-star.ts",
		"import-type-source-not-string.ts",
		"import-type-without-from.ts",
		"namespace-export-reserved.d.ts",
		"ts-decorated-export-as-namespace.d.ts",
		"ts-decorated-export-assignment.ts",
		"ts-decorated-export-import-equals.ts",
		"ts-decorated-export-type.ts",
		// TS types, interfaces, tuples, predicates, signatures, conditionals & escapes
		"contextual-binding-lookahead-function-reserved.ts",
		"contextual-binding-lookahead-index-context.ts",
		"contextual-binding-lookahead-index-modifier.ts",
		"contextual-binding-lookahead-index-reserved.ts",
		"escaped-keyword-type.ts",
		"imbalanced-enum-expr.ts",
		"imbalanced-index-signature-decl.ts",
		"imbalanced-tuple-type.ts",
		"infer-reserved-type-name.ts",
		"irregular-whitespace-zwsp-nel.ts",
		"missing-conditional-alternative-type.ts",
		"ts-abstract-constructor-type-colon-separator.ts",
		"ts-abstract-constructor-type-missing-separator.ts",
		"ts-abstract-constructor-type-plus-separator.ts",
		"ts-constructor-type-colon-separator.ts",
		"ts-constructor-type-missing-separator.ts",
		"ts-constructor-type-plus-separator.ts",
		"ts-declare-function-missing-name.ts",
		"ts-declare-function-reserved-name.ts",
		"ts-function-declaration-type-parameters-missing-name.ts",
		"ts-function-type-colon-separator.ts",
		"ts-function-type-plus-separator.ts",
		"ts-heritage-type-arguments-await.cts",
		"ts-interface-invalid-heritage.ts",
		"ts-type-arguments-await.cts",
		"ts-type-arguments-private-identifier.ts",
		"ts-type-arguments-yield.cts",
		"ts-type-literal-computed-await.ts",
		"ts-type-member-call-missing-separator.ts",
		"ts-type-member-construct-missing-separator.ts",
		"ts-type-member-getter-missing-separator.ts",
		"ts-type-member-method-missing-separator.ts",
		"ts-type-member-setter-missing-separator.ts",
		"type-argument-trailing-comma.ts",
		"type-predicate-asserts-return.ts",
		"type-predicate-class.ts",
		"type-predicate-null.ts",
		"type-predicate-return.ts",
		"type-predicate-true.ts",
		// `as` / `satisfies` / exponentiation / enums / `this` params
		"asserted-unary-exponentiation-right-operand.ts",
		"enum-numeric-string.ts",
		"exponentiation-left-operands.ts",
		"satisfies-assignment-target.ts",
		"this-parameter-missing-comma-class.ts",
		"this-parameter-missing-comma-class-untyped.ts",
		"this-parameter-missing-comma-function.ts",
		"this-parameter-missing-comma-function-type.ts",
		"this-parameter-missing-comma-interface.ts",
		"ts-enum-member-top-level-await.ts",
		"ts-unerasable-as-chained.ts",
		"ts-unerasable-as.ts",
		"ts-unerasable-satisfies.ts",
		// Ambient `.d.ts` / `.d.mts` & unambiguous TLA-in-TS
		"ts-ambient-using-declarations.d.mts",
		"unambiguous-await-ambient-fatal.d.ts",
		"unambiguous-await-ambient-fatal-statement.d.ts",
		"unambiguous-await-reparse-ambient.d.ts",
		"unambiguous-await-reparse-ambient-order.d.ts",
		"unambiguous-await-reparse-import-equals.ts",
		"unambiguous-await-retry-ambient.d.ts",
		// Oxc regression suite (modifiers, declarations, types, classes, ambient)
		"oxc-10977.ts",
		"oxc-11592-1.ts",
		"oxc-11592-2.ts",
		"oxc-11592-3.ts",
		"oxc-11713-1.ts",
		"oxc-11713-2.ts",
		"oxc-11713-3.ts",
		"oxc-11713-4.ts",
		"oxc-11713-5.ts",
		"oxc-11713-6.ts",
		"oxc-11713-7.ts",
		"oxc-11713-8.ts",
		"oxc-11713-9.ts",
		"oxc-11713-10.ts",
		"oxc-11713-11.ts",
		"oxc-11713-12.ts",
		"oxc-11713-13.ts",
		"oxc-11713-14.ts",
		"oxc-11713-15.ts",
		"oxc-11713-16.ts",
		"oxc-11713-17.ts",
		"oxc-11713-18.ts",
		"oxc-11713-19.ts",
		"oxc-11713-20.ts",
		"oxc-11713-21.ts",
		"oxc-11713-22.ts",
		"oxc-11713-23.ts",
		"oxc-11713-24.ts",
		"oxc-11713-25.ts",
		"oxc-11713-26.ts",
		"oxc-11713-27.ts",
		"oxc-11789-1.ts",
		"oxc-11789-2.ts",
		"oxc-12546-1.ts",
		"oxc-12546-2.ts",
		"oxc-12612-1.ts",
		"oxc-12612-2.ts",
		"oxc-12612-3.ts",
		"oxc-12612-4.ts",
		"oxc-12816.ts",
		"oxc-13617-1.ts",
		"oxc-13617-2.ts",
		"oxc-13617-3.ts",
		"oxc-13617-4.ts",
		"oxc-14013.ts",
		"oxc-14014.ts",
		"oxc-14944.ts",
		"oxc-1942-1.ts",
		"oxc-1942-2.ts",
		"oxc-2253.ts",
		"oxc-23458.ts",
		"oxc-23670.ts",
		"oxc-2394.ts",
		"oxc-24503.ts",
		"oxc-25692.ts",
		"oxc-29314-1.ts",
		"oxc-29314-2.ts",
		"oxc-29314-3.ts",
		"oxc-30966.ts",
		"oxc-3948.ts",
		"oxc-4212-1.ts",
		"oxc-4449-1.ts",
		"oxc-4449-2.ts",
		"oxc-4449-3.ts",
		"oxc-4449-4.ts",
		"oxc-4449-5.ts",
		"oxc-4449-6.ts",
		"oxc-5955-1.ts",
		"oxc-5955-2.ts",
		"oxc-5955-3.ts",
	}

	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	tested_count := 0
	for name in curated_ts_fail_files {
		fullpath := strings.concatenate({fail_dir, "/", name}, context.allocator)
		defer delete(fullpath, context.allocator)

		data, read_err := os.read_entire_file(fullpath, context.allocator)
		testing.expectf(t, read_err == nil, "failed to read curated TS fail fixture %s: %v", name, read_err)
		if read_err != nil {
			continue
		}
		defer delete(data, context.allocator)

		desc, desc_ok := source.descriptor_from_path(name)
		testing.expectf(t, desc_ok, "descriptor_from_path failed for %s", name)
		_verify_ts_descriptor(t, name, desc)

		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, name, string(data), desc)
		testing.expectf(t, sf_err == nil, "from_string failed for %s: %v", name, sf_err)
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
				"Oxc TS fail fixture %s (mode=%v) unexpectedly parsed with 0 errors",
				name,
				mode,
			)
			verify_partial_ast_safety(t, res.program, &sf, name, context.allocator)
		}
	}

	testing.expectf(
		t,
		tested_count >= 120 && tested_count == 185,
		"expected all 185 curated Oxc TS fail fixtures tested, got %d",
		tested_count,
	)
}

// =============================================================================
// 3. Erasable-TS Strip-to-Valid-JS End-to-End Test
// =============================================================================

@(private = "file")
_Strip_Collector :: struct {
	src:   string,
	edits: ^[dynamic]source.Text_Edit,
}

@(private = "file")
_push_delete :: proc(c: ^_Strip_Collector, start, end: u32) {
	if end > start {
		_, _ = append(c.edits, source.Text_Edit{
			span        = sp.from_bounds(start, end),
			replacement = "",
		})
	}
}

@(private = "file")
_skip_ws_forward :: proc(src: string, off: u32) -> u32 {
	i := int(off)
	for i < len(src) && (src[i] == ' ' || src[i] == '\t' || src[i] == '\r' || src[i] == '\n') {
		i += 1
	}
	return u32(i)
}

@(private = "file")
_skip_ws_backward :: proc(src: string, off: u32) -> u32 {
	i := int(off)
	for i > 0 && (src[i - 1] == ' ' || src[i - 1] == '\t' || src[i - 1] == '\r' || src[i - 1] == '\n') {
		i -= 1
	}
	return u32(i)
}

@(private = "file")
_strip_enter_node :: proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
	c := (^_Strip_Collector)(ctx.user_data)
	#partial switch n in node {
	case ^ast.Import_Declaration:
		if n.import_kind == .Type {
			_push_delete(c, n.span.start, n.span.end)
			return .Skip_Children
		}
	case ^ast.Import_Specifier:
		if n.import_kind == .Type {
			// Consume preceding comma (e.g., `, type InlineType`) or trailing comma (`type InlineType, `).
			del_start := n.span.start
			del_end := n.span.end
			before := _skip_ws_backward(c.src, del_start)
			if before > 0 && c.src[before - 1] == ',' {
				del_start = before - 1
			} else {
				after := _skip_ws_forward(c.src, del_end)
				if int(after) < len(c.src) && c.src[after] == ',' {
					del_end = after + 1
				}
			}
			_push_delete(c, del_start, del_end)
			return .Skip_Children
		}
	case ^ast.Export_Named_Declaration:
		if n.export_kind == .Type {
			_push_delete(c, n.span.start, n.span.end)
			return .Skip_Children
		}
	case ^ast.Export_Declaration:
		#partial switch _ in n.declaration {
		case ^ast.Ts_Interface_Declaration, ^ast.Ts_Type_Alias_Declaration:
			_push_delete(c, n.span.start, n.span.end)
			return .Skip_Children
		}
	case ^ast.Ts_Interface_Declaration, ^ast.Ts_Type_Alias_Declaration:
		s := ast.node_span(node)
		_push_delete(c, s.start, s.end)
		return .Skip_Children
	case ^ast.Variable_Declaration:
		if n.declare {
			_push_delete(c, n.span.start, n.span.end)
			return .Skip_Children
		}
	case ^ast.Variable_Declarator:
		if n.type_annotation != nil {
			_push_delete_type_ann(c, n.type_annotation)
		}
	case ^ast.Catch_Param:
		if n.type_annotation != nil {
			_push_delete_type_ann(c, n.type_annotation)
		}
	case ^ast.Function_Node:
		if n.return_type != nil {
			_push_delete_type_ann(c, n.return_type)
		}
	case ^ast.Arrow_Function_Expr:
		if n.return_type != nil {
			_push_delete_type_ann(c, n.return_type)
		}
	case ^ast.Formal_Parameter_Rest:
		if n.type_annotation != nil {
			_push_delete_type_ann(c, n.type_annotation)
		}
	case ^ast.Accessor_Property:
		if n.type_annotation != nil {
			_push_delete_type_ann(c, n.type_annotation)
		}
	case ^ast.Ts_Type_Parameter_Declaration:
		_push_delete(c, n.span.start, n.span.end)
		return .Skip_Children
	case ^ast.Ts_Type_Parameter_Instantiation:
		_push_delete(c, n.span.start, n.span.end)
		return .Skip_Children
	case ^ast.Ts_As_Expr:
		_push_delete(c, ast.expr_span(n.expression).end, n.span.end)
	case ^ast.Ts_Satisfies_Expr:
		_push_delete(c, ast.expr_span(n.expression).end, n.span.end)
	case ^ast.Ts_Non_Null_Expr:
		_push_delete(c, ast.expr_span(n.expression).end, n.span.end)
	case ^ast.Ts_This_Parameter:
		del_end := n.span.end
		after := _skip_ws_forward(c.src, del_end)
		if int(after) < len(c.src) && c.src[after] == ',' {
			del_end = after + 1
		}
		_push_delete(c, n.span.start, del_end)
		return .Skip_Children
	case ^ast.Class_Node:
		if len(n.implements) > 0 {
			first_impl := n.implements[0]
			last_impl := n.implements[len(n.implements) - 1]
			if first_impl != nil && last_impl != nil {
				kw_end := _skip_ws_backward(c.src, first_impl.span.start)
				kw_len := u32(len("implements"))
				if kw_end >= kw_len && c.src[kw_end - kw_len:kw_end] == "implements" {
					_push_delete(c, kw_end - kw_len, last_impl.span.end)
				}
			}
		}
	case ^ast.Property_Definition:
		key_sp := ast.property_key_span(n.key)
		if .Readonly in n.flags && key_sp.start > n.span.start {
			_push_delete(c, n.span.start, key_sp.start)
		}
		if .Definite in n.flags || .Optional in n.flags {
			mark := _skip_ws_forward(c.src, key_sp.end)
			if int(mark) < len(c.src) && (c.src[mark] == '!' || c.src[mark] == '?') {
				_push_delete(c, mark, mark + 1)
			}
		}
		if n.type_annotation != nil {
			_push_delete_type_ann(c, n.type_annotation)
		}
	case ^ast.Formal_Parameter:
		if .Optional in n.flags {
			pat_sp := ast.pattern_span(n.pattern)
			mark := _skip_ws_forward(c.src, pat_sp.end)
			if int(mark) < len(c.src) && c.src[mark] == '?' {
				_push_delete(c, mark, mark + 1)
			}
		}
		if n.type_annotation != nil {
			_push_delete_type_ann(c, n.type_annotation)
		}
	}
	return .Continue
}

@(private = "file")
_push_delete_type_ann :: proc(c: ^_Strip_Collector, ty: ast.Ts_Type) {
	ts := ast.ts_type_span(ty)
	if !sp.is_valid(ts) {
		return
	}
	del_start := ts.start
	before := _skip_ws_backward(c.src, del_start)
	if before > 0 && c.src[before - 1] == ':' {
		del_start = before - 1
	}
	_push_delete(c, del_start, ts.end)
}

@(private = "file")
_coalesce_deletions :: proc(edits: []source.Text_Edit, alloc: runtime.Allocator) -> []source.Text_Edit {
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
	for e in sorted {
		if len(out) == 0 {
			_, _ = append(&out, e)
			continue
		}
		last := &out[len(out) - 1]
		if e.span.start <= last.span.end {
			if e.span.end > last.span.end {
				last.span.end = e.span.end
			}
		} else {
			_, _ = append(&out, e)
		}
	}
	delete(sorted, alloc)
	return out[:]
}

@(test)
test_erasable_ts_strip_to_valid_js :: proc(t: ^testing.T) {
	ts_src := `import type { Foo, Bar } from "./types";
import { realFn, type InlineType } from "./mod";
export type { Bar };
export type UserId = string | number;
export interface Service<T extends object = Record<string, unknown>> {
	readonly id: T;
	run(x?: number): Promise<T>;
}
declare const GLOBAL_VER: string;
export class Impl<T> implements Service<Record<string, T>> {
	readonly id!: Record<string, T>;
	async run(this: Impl<T>, x?: number): Promise<Record<string, T>> {
		const v: number = (x! as number) satisfies number;
		return realFn<T>(v);
	}
}
const arrow = <U,>(a: U): U => a;
`

	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	ts_desc, ts_desc_ok := source.descriptor_from_path("module.ts")
	testing.expect(t, ts_desc_ok, "descriptor_from_path(module.ts) must succeed")
	sf_ts, sf_ts_err := source.from_string(sp.SOURCE_ID_FIRST, "module.ts", ts_src, ts_desc)
	testing.expect(t, sf_ts_err == nil, "from_string(module.ts) must succeed")

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	res_ts := parse(&a, &sf_ts, &bag)
	context.allocator = prev_alloc

	testing.expectf(t, !res_ts.has_errors && !res_ts.has_fatal_error, "TS parse failed with %d diagnostics", len(bag.items))
	testing.expect(
		t,
		!(syntax.Program_Flag.Has_Non_Erasable_Ts in res_ts.program.flags),
		"erasable TS module must NOT set Has_Non_Erasable_Ts",
	)
	verify_ast_invariants(t, res_ts.program, &sf_ts, "erasable_module.ts", context.allocator)

	raw_edits := make([dynamic]source.Text_Edit, 0, 32, context.allocator)
	defer delete(raw_edits)

	collector := _Strip_Collector{
		src   = ts_src,
		edits = &raw_edits,
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, context.allocator, &collector)
	defer ast.walk_ctx_destroy(&wctx)

	visitor := ast.Visitor{
		enter_node = _strip_enter_node,
	}
	ast.walk_program(res_ts.program, &visitor, &wctx)

	edits := _coalesce_deletions(raw_edits[:], context.allocator)
	defer delete(edits, context.allocator)
	testing.expectf(t, len(edits) >= 10, "expected >= 10 erasable TS deletion edits, got %d", len(edits))

	stripped_js, edit_err := source.apply_edits(ts_src, edits, context.allocator)
	testing.expectf(t, edit_err == nil, "source.apply_edits failed: %v", edit_err)
	defer delete(stripped_js, context.allocator)

	// Re-parse stripped output as PURE JavaScript (.mjs)!
	js_desc, js_desc_ok := source.descriptor_from_path("stripped.mjs")
	testing.expect(t, js_desc_ok && !source.descriptor_is_ts(js_desc), "stripped.mjs must be pure JS Module")
	sf_js, sf_js_err := source.from_string(sp.SOURCE_ID_FIRST, "stripped.mjs", stripped_js, js_desc)
	testing.expect(t, sf_js_err == nil, "from_string(stripped.mjs) must succeed")

	arena.reset(&a)
	_ = diag.bag_init(&bag, {}, arena.allocator(&a))
	context.allocator = runtime.panic_allocator()
	res_js := parse(&a, &sf_js, &bag)
	context.allocator = prev_alloc

	if res_js.has_errors || res_js.has_fatal_error || len(bag.items) > 0 {
		first_tag := bag.items[0].tag if len(bag.items) > 0 else ""
		testing.expectf(
			t,
			false,
			"stripped JS failed to parse cleanly (diags=%d first_tag=%q):\n%s",
			len(bag.items),
			first_tag,
			stripped_js,
		)
	}
	verify_ast_invariants(t, res_js.program, &sf_js, "stripped.mjs", context.allocator)
	// Stripped JS must still contain: `import { realFn }`, `export class Impl`, `const arrow = ...`.
	testing.expect_value(t, len(res_js.program.body), 3)
}

// =============================================================================
// 4. Deterministic TS Partial-AST Safety Fuzz Test (300 Inputs × 2 Modes = 600)
// =============================================================================

@(private = "file")
_ts_xorshift64 :: proc "contextless" (state: ^u64) -> u64 {
	x := state^
	x ~= x << 13
	x ~= x >> 7
	x ~= x << 17
	state^ = x
	return x
}

@(test)
test_deterministic_ts_partial_ast_safety_fuzz :: proc(t: ^testing.T) {
	seeds := [?]string{
		`export interface Service<in T extends object = Record<string, unknown>, out U = T> extends Base<T> { readonly id: T; new <V>(x: V): U; [k: string]: unknown; run(this: this, x?: number): asserts x is number; }`,
		`type Mapped<T> = { -readonly [K in keyof T as ` + "`get_${string & K}`" + `]+?: T[K] extends Array<infer U extends number> ? [first: U, ...rest: readonly U[]] : never };`,
		`abstract class Impl<T> extends Base<T> implements Service<T> { public readonly id!: T; protected override count?: number; accessor value: number = 0; declare ambient: string; constructor(public x: number) { super(); } async run<U>(@dec this: Impl<T>, ...a: U[]): Promise<U> { return ((a[0]! as unknown) satisfies U); } }`,
		`declare namespace MyLib.Core { export const enum Flags { None = 0, Read = 1 << 0 } export type Alias = typeof import("pkg", { with: { type: "json" } }).Sub<string>; export function init<T>(x: T): x is T; }`,
		`import type { Foo, Bar as Baz } from "./types"; import { type Inline, val } from "./m"; import eq = require("./cjs"); export type * as All from "./types"; export = eq;`,
		`const f = async <T extends Record<string, any>, U = T>(a: T, b?: U): Promise<T & U> => ({ ...a, ...b! } as T & U);`,
		`const g = a < b < c ? (x: number): number => x : <T>(y: T) => y satisfies unknown; const inst = Map<string, Array<number>>;`,
		`declare module "virtual:mod" { export default interface Cfg { flag?: boolean } } declare global { interface Window { __APP__: unique symbol } } export as namespace App;`,
	}

	fragments := [?]string{
		"<", ">", "<<", ">>", ">>>", "<=", ">=", "=>", "...", "?.", "??", "!", "?", ":", ";", ",",
		"(", ")", "[", "]", "{", "}", "`", "${", "/*", "*/", "//", "'", `"`, "@", "#", "|", "&", "-", "+",
		"type", "interface", "implements", "extends", "infer", "keyof", "typeof", "readonly", "unique",
		"is", "asserts", "as", "satisfies", "declare", "abstract", "override", "public", "private",
		"protected", "static", "accessor", "namespace", "module", "global", "enum", "const", "let",
		"var", "using", "import", "export", "from", "require", "this", "super", "async", "await",
		"yield", "in", "out", "intrinsic", "any", "unknown", "never", "void", "string", "number",
		"boolean", "symbol", "bigint", "object", "undefined", "null", "constructor", "get", "set",
		"\n", "\r\n", "\x00", "\xff\xfe", "\xc3\x28", "\u2028", "\u2029", "\\u0061s", "\\u{110000}",
	}

	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	buf := make([dynamic]u8, 0, 1024, context.allocator)
	defer delete(buf)

	rng: u64 = 0x75_FA57_C0DE_BEEF
	total_cases :: 300
	total_parses := 0

	for iter in 0 ..< total_cases {
		clear(&buf)
		kind := _ts_xorshift64(&rng) % 7
		switch kind {
		case 0:
			// Truncate a valid TS seed at a random byte boundary.
			s := seeds[_ts_xorshift64(&rng) % u64(len(seeds))]
			cut := int(_ts_xorshift64(&rng) % u64(len(s) + 1))
			_, _ = append(&buf, ..transmute([]u8)s[:cut])
		case 1:
			// Splice a random TS fragment into a random position of a seed.
			s := seeds[_ts_xorshift64(&rng) % u64(len(seeds))]
			pos := int(_ts_xorshift64(&rng) % u64(len(s) + 1))
			frag := fragments[_ts_xorshift64(&rng) % u64(len(fragments))]
			_, _ = append(&buf, ..transmute([]u8)s[:pos])
			_, _ = append(&buf, ..transmute([]u8)frag)
			_, _ = append(&buf, ..transmute([]u8)s[pos:])
		case 2:
			// Random TS token soup (6..26 fragments).
			n := int(6 + (_ts_xorshift64(&rng) % 21))
			for _ in 0 ..< n {
				frag := fragments[_ts_xorshift64(&rng) % u64(len(fragments))]
				_, _ = append(&buf, ..transmute([]u8)frag)
				if (_ts_xorshift64(&rng) & 1) == 0 {
					_, _ = append(&buf, ' ')
				}
			}
		case 3:
			// Deeply nested generic/angle chains (`Foo<Bar<...>>` or `a < b < c < ...`).
			depth := int(20 + (_ts_xorshift64(&rng) % 55))
			if (_ts_xorshift64(&rng) & 1) == 0 {
				_, _ = append(&buf, "type X = ")
				for _ in 0 ..< depth {
					_, _ = append(&buf, "A<")
				}
				_, _ = append(&buf, "number")
				close_count := int(_ts_xorshift64(&rng) % u64(depth + 1))
				for _ in 0 ..< close_count {
					_, _ = append(&buf, '>')
				}
			} else {
				_, _ = append(&buf, "const x = a")
				for _ in 0 ..< depth {
					_, _ = append(&buf, " < b")
				}
				if (_ts_xorshift64(&rng) & 1) == 0 {
					_, _ = append(&buf, "(c)")
				}
			}
		case 4:
			// Combine two TS seeds with random byte corruptions (including invalid UTF-8 bytes).
			s1 := seeds[_ts_xorshift64(&rng) % u64(len(seeds))]
			s2 := seeds[_ts_xorshift64(&rng) % u64(len(seeds))]
			_, _ = append(&buf, ..transmute([]u8)s1)
			_, _ = append(&buf, '\n')
			_, _ = append(&buf, ..transmute([]u8)s2)
			muts := int(1 + (_ts_xorshift64(&rng) % 8))
			for _ in 0 ..< muts {
				if len(buf) > 0 {
					idx := int(_ts_xorshift64(&rng) % u64(len(buf)))
					buf[idx] = u8(_ts_xorshift64(&rng) & 0xFF)
				}
			}
		case 5:
			// Delete a random slice out of a seed.
			s := seeds[_ts_xorshift64(&rng) % u64(len(seeds))]
			p1 := int(_ts_xorshift64(&rng) % u64(len(s) + 1))
			p2 := int(_ts_xorshift64(&rng) % u64(len(s) + 1))
			if p1 > p2 {
				p1, p2 = p2, p1
			}
			_, _ = append(&buf, ..transmute([]u8)s[:p1])
			_, _ = append(&buf, ..transmute([]u8)s[p2:])
		case 6:
			// Adversarial conditional/mapped/tuple/modifier chains.
			depth := int(12 + (_ts_xorshift64(&rng) % 30))
			for _ in 0 ..< depth {
				frag := fragments[_ts_xorshift64(&rng) % 16]
				_, _ = append(&buf, ..transmute([]u8)frag)
			}
			s := seeds[_ts_xorshift64(&rng) % u64(len(seeds))]
			cut := int(_ts_xorshift64(&rng) % u64(len(s) + 1))
			_, _ = append(&buf, ..transmute([]u8)s[cut:])
		}

		desc: source.Source_Descriptor
		switch iter % 4 {
		case 0: desc = source.descriptor_ts(.Unambiguous)
		case 1: desc = source.descriptor_ts(.Module)
		case 2: desc = source.descriptor_ts(.CommonJS)
		case 3: desc = source.descriptor_dts(.Unambiguous)
		}

		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "fuzz.ts", string(buf[:]), desc)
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

			total_parses += 1
			verify_partial_ast_safety(t, res.program, &sf, "ts_fuzz", context.allocator)
		}
	}

	testing.expect_value(t, total_parses, 600)
}

@(test)
test_ts_angle_bracket_function_type_assertion_rewind :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {reserve_size = 2 * 1024 * 1024, commit_size = 64 * 1024}), nil)
	defer arena.destroy(&a)

	// Angle-bracket assertions whose target is a parenthesized function type must rewind
	// cleanly out of try_parse_generic_arrow_function in BOTH Fail_Fast and Sync_Statements modes.
	assertion_cases := [?]string{
		"var f = <(s: string) => number> null;",
		"for (var a = <(s: string) => number> null; ; ) { break; }",
		"const g = <(a: number, b?: string) => boolean>(x);",
	}
	modes := [2]Recovery_Mode{.Fail_Fast, .Sync_Statements}

	for mode in modes {
		for src in assertion_cases {
			arena.reset(&a)
			bag: diag.Diag_Bag
			testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), nil)

			sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "cast.ts", src, source.descriptor_ts(.Unambiguous))
			testing.expect_value(t, sf_err, nil)

			res := parse(&a, &sf, &bag, Parse_Options{recovery_mode = mode})
			testing.expectf(t, len(bag.items) == 0, "expected 0 diags for `%s` (mode=%v), got %d", src, mode, len(bag.items))
			testing.expect(t, res.program != nil && len(res.program.body) == 1)
			if res.program != nil {
				testing.expect(t, .Ts_Type_Assertion in res.program.present_kinds, "must parse as Ts_Type_Assertion")
			}
		}
	}

	// Genuine generic arrow functions must continue to parse cleanly as Arrow_Function_Expr.
	arrow_cases := [?]string{
		"const id = <T>(x: T): T => x;",
		"const pair = <T, U>(a: T, b: U) => [a, b];",
		"const asyncFn = async <T>(x: T) => x;",
	}
	for mode in modes {
		for src in arrow_cases {
			arena.reset(&a)
			bag: diag.Diag_Bag
			testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), nil)

			sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "arrow.ts", src, source.descriptor_ts(.Unambiguous))
			testing.expect_value(t, sf_err, nil)

			res := parse(&a, &sf, &bag, Parse_Options{recovery_mode = mode})
			testing.expectf(t, len(bag.items) == 0, "expected 0 diags for `%s` (mode=%v), got %d", src, mode, len(bag.items))
			testing.expect(t, res.program != nil && .Arrow_Function_Expr in res.program.present_kinds)
		}
	}
}
