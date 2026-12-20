#+vet explicit-allocators
#+private
package parser

import "base:intrinsics"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import sp "mimir:span"
import "mimir:str"

// Parse an ES module `import` declaration (side-effect, default, namespace, named, phase imports,
// `import type`, `import [type] X = ...`, and `with`/`assert` clause).
@(require_results)
parse_import_declaration :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Stmt {
	start := cur_start(p)
	kw_span := lexer.token_span(p.cur_tok)
	reject_escaped_keyword(p, p.cur_tok)
	bump_any(p) // `.Import`
	ts := is_ts(p)
	if !ts && p.sf != nil && (p.sf.desc.module_kind == .Script || p.sf.desc.module_kind == .CommonJS) {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_IMPORT_EXPORT,
			kw_span,
			"import_not_allowed_in_script",
			hint = "use_module_goal",
		)
	}

	phase := ast.Import_Phase.None
	import_kind := ast.Import_Or_Export_Kind.Value
	specs: Small_Buf(ast.Import_Decl_Spec, 4) = ---
	small_buf_init(&specs)

	// Side-effect import: `import "mod" [with_clause];`
	if at(p, .Str) {
		mark_top_level_module_syntax(p)
		src := parse_string_literal(p)
		wc := parse_with_clause(p)
		_ = asi(p)
		span := enclose_span(end_span(p, start), src.span)
		if wc != nil {
			span = enclose_span(span, wc.span)
		}
		decl := alloc_node(p, ast.Import_Declaration{
			span        = span,
			import_kind = .Value,
			phase       = .None,
			source      = src,
			with_clause = wc,
		}, .Import_Declaration)
		visit_import_declaration(&p.module_builder, p, decl)
		return decl
	}

	// TypeScript `import type ...` disambiguation.
	if ts && at(p, .Type) && !lexer.token_is_escaped(p.cur_tok) {
		handled := false
		if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b {
			if b == '{' || (b >= 'A' && b <= 'Z') || b == '_' || b == '$' {
				import_kind = .Type
				bump_any(p)
				handled = true
			} else if b == ',' || b == '=' {
				handled = true
			}
		}
		if !handled {
			lex_cp := lex_checkpoint(p)
			next := lex_next_token(p)
			if next.kind == .L_Curly || next.kind == .Star {
				import_kind = .Type
				advance_to(p, next)
			} else if next.kind != .From && next.kind != .Comma && next.kind != .Eq && is_binding_identifier(p, next.kind) {
				import_kind = .Type
				advance_to(p, next)
			} else if next.kind == .From {
				// `import type from from "mod"` -> type-only default import named `from`;
				// `import type from "mod"` -> value default import named `type`.
				lex_cp2 := lex_checkpoint(p)
				is_type_from := lex_next_token(p).kind == .From
				if is_type_from {
					lex_rewind(p, lex_cp2)
					import_kind = .Type
					advance_to(p, next)
				} else {
					lex_rewind(p, lex_cp)
				}
			} else {
				lex_rewind(p, lex_cp)
			}
		}
	}

	// Phase imports: `import defer * as ns from "mod"` / `import source x from "mod"`.
	// Carefully distinguish default imports literally named `defer` or `source` (`import defer from "mod"`).
	if import_kind == .Value && at(p, .Defer) && !lexer.token_is_escaped(p.cur_tok) && eat_if_next(p, .Star) {
		phase = .Defer
		ns := _parse_import_namespace_specifier(p)
		small_buf_push(&specs, ast.Import_Decl_Spec(ns), p.a)
	} else if import_kind == .Value && _is_source_phase_import(p) {
		phase = .Source
		bump_any(p) // `.Source`
		local := _parse_module_binding_ident(p)
		def := alloc_node(p, ast.Import_Default_Specifier{
			span  = local.span,
			local = local,
		}, .Import_Default_Specifier)
		small_buf_push(&specs, ast.Import_Decl_Spec(def), p.a)
	} else {
		// Standard import clause:
		//   DefaultBinding [, (* as ns | { ... })]
		//   DefaultBinding = require("...") | A.B   (TypeScript import-equals!)
		//   * as ns
		//   { ... }
		if at(p, .Star) {
			ns := _parse_import_namespace_specifier(p)
			small_buf_push(&specs, ast.Import_Decl_Spec(ns), p.a)
		} else if at(p, .L_Curly) {
			_parse_named_import_specifiers(p, &specs, import_kind)
		} else {
			local := _parse_module_binding_ident(p)
			if ts && at(p, .Eq) {
				return parse_ts_import_equals_declaration(p, import_kind, local, start)
			}
			def := alloc_node(p, ast.Import_Default_Specifier{
				span  = local.span,
				local = local,
			}, .Import_Default_Specifier)
			small_buf_push(&specs, ast.Import_Decl_Spec(def), p.a)

			if eat(p, .Comma) {
				if import_kind == .Type {
					_ = error_at(
						p,
						diag.DIAG_T_INVALID_IMPORT_EXPORT,
						lexer.token_span(p.cur_tok),
						"type_only_import_default_and_named",
					)
				}
				if at(p, .Star) {
					ns := _parse_import_namespace_specifier(p)
					small_buf_push(&specs, ast.Import_Decl_Spec(ns), p.a)
				} else if at(p, .L_Curly) {
					_parse_named_import_specifiers(p, &specs, import_kind)
				} else {
					_ = error_at(
						p,
						diag.DIAG_P_INVALID_IMPORT_EXPORT,
						lexer.token_span(p.cur_tok),
						"expected_named_or_namespace_import",
						expected = "* or {",
						found = token_display_name(p, p.cur_tok),
					)
				}
			}
		}
	}

	mark_top_level_module_syntax(p)
	_expect_contextual(p, .From)
	src := _parse_module_specifier_string(p)
	wc := parse_with_clause(p)
	_ = asi(p)

	spec_slice := small_buf_finish(p, &specs)
	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		span = enclose_span(span, src.span)
		if wc != nil {
			span = enclose_span(span, wc.span)
		}
		for s in spec_slice {
			span = enclose_span(span, _import_spec_span(s))
		}
	}
	decl := alloc_node(p, ast.Import_Declaration{
		span        = span,
		import_kind = import_kind,
		phase       = phase,
		specifiers  = spec_slice,
		source      = src,
		with_clause = wc,
	}, .Import_Declaration)
	visit_import_declaration(&p.module_builder, p, decl)
	return decl
}

// Parse an optional `with { ... }` or same-line `assert { ... }` import attributes clause.
@(require_results)
parse_with_clause :: proc "contextless" (p: ^Parser) -> ^ast.With_Clause {
	keyword: ast.With_Clause_Keyword
	if at(p, .With) && !lexer.token_is_escaped(p.cur_tok) {
		keyword = .With
	} else if at(p, .Assert) && !lexer.token_is_escaped(p.cur_tok) && !lexer.token_is_on_new_line(p.cur_tok) {
		keyword = .Assert
	} else {
		return nil
	}

	start := cur_start(p)
	bump_any(p) // `.With` or `.Assert`

	if keyword == .Assert && lexer.token_is_on_new_line(p.cur_tok) {
		_ = error_at(
			p,
			diag.DIAG_P_ILLEGAL_NEWLINE,
			lexer.token_span(p.cur_tok),
			"illegal_newline_after_assert",
			hint = "remove_newline_before_brace",
		)
	}

	open_span := lexer.token_span(p.cur_tok)
	if !expect(p, .L_Curly) {
		return alloc_node(p, ast.With_Clause{
			span    = end_span(p, start),
			keyword = keyword,
		}, .With_Clause)
	}

	entries: Small_Buf(^ast.Import_Attribute, 4) = ---
	small_buf_init(&entries)
	for !at(p, .R_Curly) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		entry_start := cur_start(p)

		key: ast.Import_Attribute_Key
		key_str: string
		key_span: sp.Span
		if at(p, .Str) {
			sl := parse_string_literal(p)
			key = sl
			key_str = string(sl.value)
			key_span = sl.span
		} else if lexer.kind_is_identifier_name(cur_kind(p)) {
			id := parse_identifier_name(p)
			key = id
			key_str = id.name
			key_span = id.span
		} else {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_IMPORT_EXPORT,
				lexer.token_span(p.cur_tok),
				"invalid_import_attribute_key",
				expected = "identifier or string",
				found = token_display_name(p, p.cur_tok),
			)
			break
		}

		// Reject duplicate import attribute keys.
		for prev in small_buf_slice(&entries) {
			if prev != nil && _import_attr_key_str(prev.key) == key_str {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_IMPORT_EXPORT,
					key_span,
					"duplicate_import_attribute",
					found = key_str,
				)
				break
			}
		}

		_ = expect(p, .Colon)

		val: ^ast.String_Literal
		if at(p, .Str) {
			val = parse_string_literal(p)
		} else {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_IMPORT_EXPORT,
				lexer.token_span(p.cur_tok),
				"invalid_import_attribute_value",
				expected = "string",
				found = token_display_name(p, p.cur_tok),
			)
			val = alloc_node(p, ast.String_Literal{
				span = sp.empty_at(p.prev_token_end),
			}, .String_Literal)
		}

		entry_span := enclose_span(enclose_span(end_span(p, entry_start), key_span), val.span)
		entry := alloc_node(p, ast.Import_Attribute{
			span  = entry_span,
			key   = key,
			value = val,
		}, .Import_Attribute)
		small_buf_push(&entries, entry, p.a)

		if !eat(p, .Comma) {
			break
		}
	}

	_ = expect_closing(p, .R_Curly, open_span)
	entry_slice := small_buf_finish(p, &entries)
	span := end_span(p, start)
	for e in entry_slice {
		if e != nil {
			span = enclose_span(span, e.span)
		}
	}
	return alloc_node(p, ast.With_Clause{
		span         = span,
		keyword      = keyword,
		with_entries = entry_slice,
	}, .With_Clause)
}

// Parse an ES module `export` declaration (`default`, `* [as] from`, `{ ... } [from]`,
// TS `export =`, `export as namespace`, `export type`, or `<declaration>`).
@(require_results)
parse_export_declaration :: #force_no_inline proc "contextless" (p: ^Parser, decorators: []^ast.Decorator) -> ast.Stmt {
	start := cur_start(p)
	if intrinsics.unlikely(len(decorators) > 0) {
		return _parse_decorated_export_declaration(p, start, decorators)
	}
	kw_tok := p.cur_tok
	reject_escaped_keyword(p, kw_tok)
	bump_any(p) // `.Export`
	ts := is_ts(p)
	if intrinsics.unlikely(!ts && p.sf != nil && (p.sf.desc.module_kind == .Script || p.sf.desc.module_kind == .CommonJS)) {
		_export_in_script_error(p, lexer.token_span(kw_tok))
	}
	if intrinsics.unlikely((!p.state.has_module_syntax || !ctx_has_await(p.ctx)) && ctx_has_top_level(p.ctx)) {
		mark_top_level_module_syntax(p)
	}

	decl: ast.Decl
	empty_mods: Modifiers = ---
	k := cur_kind(p)
	#partial switch k {
	case .Const, .Let, .Var:
		decl_start := cur_start(p)
		var_tok := p.cur_tok
		reject_escaped_keyword(p, var_tok)
		bump_any(p) // consume `const` / `let` / `var`
		if k == .Const && intrinsics.unlikely(ts && !lexer.token_is_escaped(var_tok) && at(p, .Enum) && !lexer.token_is_escaped(p.cur_tok)) {
			empty_mods.kinds = {}
			decl = parse_ts_enum_declaration(p, decl_start, &empty_mods, true)
		} else {
			var_kind := ast.Variable_Decl_Kind.Const if k == .Const else (ast.Variable_Decl_Kind.Let if k == .Let else ast.Variable_Decl_Kind.Var)
			vd := parse_variable_declaration_after_keyword(p, var_kind, false, false, decl_start)
			_ = asi(p)
			if intrinsics.likely(!p.oom_hit) {
				vd.span = end_span(p, decl_start) if intrinsics.likely(!has_any_error(p)) else enclose_span(end_span(p, decl_start), vd.span)
			}
			decl = vd
		}

	case .Function:
		empty_mods.kinds = {}
		decl = parse_function_with_modifiers(p, cur_start(p), .Declaration, false, &empty_mods)

	case .Class:
		decl = parse_class_declaration(p, cur_start(p), nil)

	case .Interface:
		if ts {
			empty_mods.kinds = {}
			decl = parse_ts_interface_declaration(p, cur_start(p), &empty_mods)
		} else {
			decl = parse_declaration(p, nil)
		}

	case .Type:
		if !ts {
			decl = parse_declaration(p, nil)
		} else if intrinsics.unlikely(lexer.token_is_escaped(p.cur_tok)) {
			empty_mods.kinds = {}
			decl = parse_ts_type_alias_declaration(p, cur_start(p), &empty_mods)
		} else if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b {
			if b == '{' {
				bump_any(p)
				return _parse_export_named_or_from_declaration(p, start, nil, .Type)
			}
			if b != '*' && b != '/' && b != '\n' && b != '\r' && b != '\v' && b != '\f' && b != '<' && b != '-' {
				empty_mods.kinds = {}
				decl = parse_ts_type_alias_declaration(p, cur_start(p), &empty_mods)
			} else {
				return _parse_export_type_slow(p, start)
			}
		} else {
			return _parse_export_type_slow(p, start)
		}

	case .Enum:
		if ts {
			empty_mods.kinds = {}
			decl = parse_ts_enum_declaration(p, cur_start(p), &empty_mods, false)
		} else {
			decl = parse_declaration(p, nil)
		}

	case .Namespace, .Module, .Global:
		if ts {
			empty_mods.kinds = {}
			decl = parse_ts_module_declaration(p, cur_start(p), &empty_mods)
		} else {
			decl = parse_declaration(p, nil)
		}

	case .Async:
		if !lexer.token_is_escaped(p.cur_tok) {
			next := peek_token(p)
			if next.kind == .Function && !lexer.token_is_on_new_line(next) {
				empty_mods.kinds = {.Async}
				if ts {
					prev_ctx := p.ctx
					p.ctx += {.Await}
					decl = parse_function_with_modifiers(p, cur_start(p), .Declaration, false, &empty_mods)
					p.ctx = prev_ctx
				} else {
					decl = parse_function_with_modifiers(p, cur_start(p), .Declaration, false, &empty_mods)
				}
				break
			}
		}
		decl = parse_declaration(p, nil)

	case .Default:
		return _parse_export_default_declaration(p, start, nil)

	case .Star:
		return _parse_export_all_declaration(p, start, nil, .Value)

	case .L_Curly:
		return _parse_export_named_or_from_declaration(p, start, nil, .Value)

	case .Eq:
		if ts {
			return parse_ts_export_assignment(p, start)
		}
		decl = parse_declaration(p, nil)

	case .As:
		if ts && !lexer.token_is_escaped(p.cur_tok) && peek_token(p).kind == .Namespace {
			return parse_ts_namespace_export_declaration(p, start)
		}
		decl = parse_declaration(p, nil)

	case:
		decl = parse_declaration(p, nil)
	}

	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		span = enclose_span(span, ast.decl_span(decl))
	}
	node := alloc_node(p, ast.Export_Declaration{
		span        = span,
		declaration = decl,
	}, .Export_Declaration)
	visit_export_declaration(&p.module_builder, p, node)
	return node
}

@(private = "file", cold)
_export_in_script_error :: #force_no_inline proc "contextless" (p: ^Parser, kw_span: sp.Span) {
	_ = error_at(
		p,
		diag.DIAG_P_INVALID_IMPORT_EXPORT,
		kw_span,
		"export_not_allowed_in_script",
		hint = "use_module_goal",
	)
}

@(private = "file", cold, require_results)
_parse_export_type_slow :: #force_no_inline proc "contextless" (p: ^Parser, start: u32) -> ast.Stmt {
	lex_cp := lex_checkpoint(p)
	next := lex_next_token(p)
	if next.kind == .L_Curly {
		advance_to(p, next)
		return _parse_export_named_or_from_declaration(p, start, nil, .Type)
	}
	if next.kind == .Star {
		advance_to(p, next)
		return _parse_export_all_declaration(p, start, nil, .Type)
	}
	lex_rewind(p, lex_cp)
	empty_mods := modifiers_empty()
	decl: ast.Decl = parse_ts_type_alias_declaration(p, cur_start(p), &empty_mods)
	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		span = enclose_span(span, ast.decl_span(decl))
	}
	node := alloc_node(p, ast.Export_Declaration{
		span        = span,
		declaration = decl,
	}, .Export_Declaration)
	visit_export_declaration(&p.module_builder, p, node)
	return node
}

@(private = "file", cold, require_results)
_parse_decorated_export_declaration :: #force_no_inline proc "contextless" (
	p: ^Parser,
	export_start: u32,
	decorators: []^ast.Decorator,
) -> ast.Stmt {
	start := export_start
	if decorators[0] != nil && decorators[0].span.start < start {
		start = decorators[0].span.start
	}
	kw_span := lexer.token_span(p.cur_tok)
	reject_escaped_keyword(p, p.cur_tok)
	bump_any(p) // `.Export`
	ts := is_ts(p)
	if !ts && p.sf != nil && (p.sf.desc.module_kind == .Script || p.sf.desc.module_kind == .CommonJS) {
		_export_in_script_error(p, kw_span)
	}
	if ctx_has_top_level(p.ctx) {
		mark_top_level_module_syntax(p)
	}

	if ts {
		if at(p, .Eq) {
			_ = error_at(p, diag.DIAG_P_INVALID_DECORATOR, decorators[0].span, "decorator_only_on_class", expected = "class")
			return parse_ts_export_assignment(p, start)
		}
		if at(p, .As) && !lexer.token_is_escaped(p.cur_tok) && peek_token(p).kind == .Namespace {
			_ = error_at(p, diag.DIAG_P_INVALID_DECORATOR, decorators[0].span, "decorator_only_on_class", expected = "class")
			return parse_ts_namespace_export_declaration(p, start)
		}
		if at(p, .Type) && !lexer.token_is_escaped(p.cur_tok) {
			lex_cp := lex_checkpoint(p)
			next := lex_next_token(p)
			if next.kind == .L_Curly {
				advance_to(p, next)
				return _parse_export_named_or_from_declaration(p, start, decorators, .Type)
			}
			if next.kind == .Star {
				advance_to(p, next)
				return _parse_export_all_declaration(p, start, decorators, .Type)
			}
			lex_rewind(p, lex_cp)
		}
	}

	if at(p, .Default) {
		return _parse_export_default_declaration(p, start, decorators)
	}
	if at(p, .Star) {
		return _parse_export_all_declaration(p, start, decorators, .Value)
	}
	if at(p, .L_Curly) {
		return _parse_export_named_or_from_declaration(p, start, decorators, .Value)
	}

	decl := parse_declaration(p, decorators)
	span := enclose_span(end_span(p, start), ast.decl_span(decl))
	node := alloc_node(p, ast.Export_Declaration{
		span        = span,
		declaration = decl,
	}, .Export_Declaration)
	visit_export_declaration(&p.module_builder, p, node)
	return node
}

// Parse a ModuleExportName (IdentifierName or, when allow_string is true, StringLiteral without lone surrogates).
@(require_results)
parse_module_export_name :: proc "contextless" (p: ^Parser, allow_string: bool) -> ast.Module_Export_Name {
	if allow_string && at(p, .Str) {
		lit := parse_string_literal(p)
		if str.js_str_has_lone_surrogate(lit.value) {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_IMPORT_EXPORT,
				lit.span,
				"module_export_name_lone_surrogate",
				hint = "remove_lone_surrogate",
			)
		}
		return lit
	}
	if lexer.kind_is_identifier_name(cur_kind(p)) {
		return parse_identifier_name(p)
	}
	_ = error_at(
		p,
		diag.DIAG_P_INVALID_IMPORT_EXPORT,
		lexer.token_span(p.cur_tok),
		"invalid_module_export_name",
		expected = "identifier or string" if allow_string else "identifier",
		found = token_display_name(p, p.cur_tok),
	)
	return alloc_node(p, ast.Ident_Name{
		span = sp.empty_at(p.prev_token_end),
	}, .Ident_Name)
}

// --- Internal Module Helpers ---

@(private = "file", require_results)
_is_async_function_ahead :: proc "contextless" (p: ^Parser) -> bool {
	if !at(p, .Async) || lexer.token_is_escaped(p.cur_tok) {
		return false
	}
	next := peek_token(p)
	return next.kind == .Function && !lexer.token_is_on_new_line(next)
}

@(private = "file", require_results)
_is_source_phase_import :: proc "contextless" (p: ^Parser) -> bool {
	if !at(p, .Source) || lexer.token_is_escaped(p.cur_tok) {
		return false
	}
	lex_cp := lex_checkpoint(p)
	t1 := lex_next_token(p)
	ok := false
	if t1.kind == .From {
		// `import source from from "mod"` -> phase import with binding `from`;
		// `import source from "mod"` -> default import named `source`.
		ok = lex_next_token(p).kind == .From
	} else if t1.kind != .Comma && is_binding_identifier(p, t1.kind) {
		ok = true
	}
	lex_rewind(p, lex_cp)
	return ok
}

@(private = "file", require_results)
_parse_import_namespace_specifier :: proc "contextless" (p: ^Parser) -> ^ast.Import_Namespace_Specifier {
	ns_start := cur_start(p)
	_ = expect(p, .Star)
	_expect_contextual(p, .As)
	local := _parse_module_binding_ident(p)
	return alloc_node(p, ast.Import_Namespace_Specifier{
		span  = enclose_span(end_span(p, ns_start), local.span),
		local = local,
	}, .Import_Namespace_Specifier)
}

@(private = "file")
_parse_named_import_specifiers :: proc "contextless" (
	p: ^Parser,
	specs: ^Small_Buf(ast.Import_Decl_Spec, $N),
	decl_import_kind: ast.Import_Or_Export_Kind,
) {
	open_span := lexer.token_span(p.cur_tok)
	bump_any(p) // `.L_Curly`
	ts := is_ts(p)

	for !at(p, .R_Curly) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		spec_start := cur_start(p)
		spec_import_kind := ast.Import_Or_Export_Kind.Value

		// 4-way TypeScript per-specifier `type` disambiguation:
		//   1. `{ type }`         -> value specifier named `type`
		//   2. `{ type as X }`    -> value specifier `type` aliased as `X`
		//   3. `{ type X }` / `{ type X as Y }` / `{ type "str" as Y }` -> type-only specifier
		//   4. `{ type as as X }` -> type-only specifier `as` aliased as `X`
		if ts && at(p, .Type) && !lexer.token_is_escaped(p.cur_tok) {
			handled := false
			if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b {
				if b == ',' || b == '}' {
					handled = true
				} else if (b >= 'A' && b <= 'Z') || (b >= 'b' && b <= 'z') || b == '_' || b == '$' || b == '"' || b == '\'' {
					if decl_import_kind == .Type {
						_ = error_at(
							p,
							diag.DIAG_T_INVALID_IMPORT_EXPORT,
							lexer.token_span(p.cur_tok),
							"duplicate_type_modifier_in_import",
						)
					}
					spec_import_kind = .Type
					bump_any(p)
					handled = true
				}
			}
			if !handled {
				lex_cp := lex_checkpoint(p)
				next := lex_next_token(p)
				is_type_mod := false
				if next.kind == .As && !lexer.token_is_escaped(next) {
					lex_cp2 := lex_checkpoint(p)
					t2 := lex_next_token(p)
					if t2.kind == .As && !lexer.token_is_escaped(t2) {
						is_type_mod = true
					}
					lex_rewind(p, lex_cp2)
				} else if next.kind == .Str || lexer.kind_is_identifier_name(next.kind) {
					is_type_mod = true
				}
				if is_type_mod {
					if decl_import_kind == .Type {
						_ = error_at(
							p,
							diag.DIAG_T_INVALID_IMPORT_EXPORT,
							lexer.token_span(p.cur_tok),
							"duplicate_type_modifier_in_import",
						)
					}
					spec_import_kind = .Type
					advance_to(p, next)
				} else {
					lex_rewind(p, lex_cp)
				}
			}
		}

		if at(p, .Str) {
			imported := parse_module_export_name(p, true)
			_expect_contextual(p, .As)
			local := _parse_module_binding_ident(p)
			span := enclose_span(
				enclose_span(end_span(p, spec_start), _module_export_name_span_local(imported)),
				local.span,
			)
			spec := alloc_node(p, ast.Import_Specifier{
				span        = span,
				import_kind = spec_import_kind,
				imported    = imported,
				local       = local,
			}, .Import_Specifier)
			small_buf_push(specs, ast.Import_Decl_Spec(spec), p.a)
		} else if lexer.kind_is_identifier_name(cur_kind(p)) {
			tok := cur_token(p)
			name_str := cur_ident_str(p)
			name_span := lexer.token_span(tok)
			ident_flags: ast.Ident_Flags
			if lexer.token_is_escaped(tok) {
				ident_flags += {.Has_Escapes}
			}
			bump_any(p)

			if _eat_contextual(p, .As) {
				imported := alloc_node(p, ast.Ident_Name{
					span  = name_span,
					flags = ident_flags,
					name  = name_str,
				}, .Ident_Name)
				local := _parse_module_binding_ident(p)
				span := enclose_span(enclose_span(end_span(p, spec_start), name_span), local.span)
				spec := alloc_node(p, ast.Import_Specifier{
					span        = span,
					import_kind = spec_import_kind,
					imported    = imported,
					local       = local,
				}, .Import_Specifier)
				small_buf_push(specs, ast.Import_Decl_Spec(spec), p.a)
			} else {
				if !is_binding_identifier(p, tok.kind) {
					_ = error_at(
						p,
						diag.DIAG_P_INVALID_IMPORT_EXPORT,
						name_span,
						"invalid_import_binding",
						expected = "as",
						found = token_display_name(p, tok),
					)
				} else if tok.kind == .Await && !ctx_has_await(p.ctx) {
					p.state.encountered_await_identifier = true
				}
				imported := alloc_node(p, ast.Ident_Name{
					span  = name_span,
					flags = ident_flags,
					name  = name_str,
				}, .Ident_Name)
				local := alloc_node(p, ast.Binding_Ident{
					span = name_span,
					name = name_str,
				}, .Binding_Ident)
				spec := alloc_node(p, ast.Import_Specifier{
					span        = enclose_span(end_span(p, spec_start), name_span),
					import_kind = spec_import_kind,
					imported    = imported,
					local       = local,
				}, .Import_Specifier)
				small_buf_push(specs, ast.Import_Decl_Spec(spec), p.a)
			}
		} else {
			unexpected(p)
			break
		}

		if !eat(p, .Comma) {
			break
		}
	}

	_ = expect_closing(p, .R_Curly, open_span)
}

@(private = "file", require_results)
_parse_export_default_declaration :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	decorators: []^ast.Decorator,
) -> ^ast.Export_Default_Declaration {
	default_span := lexer.token_span(p.cur_tok)
	reject_escaped_keyword(p, p.cur_tok)
	bump_any(p) // `.Default`

	decl_kind: ast.Export_Default_Decl_Kind
	if _is_async_function_ahead(p) {
		if len(decorators) > 0 {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_DECORATOR,
				decorators[0].span if decorators[0] != nil else default_span,
				"decorator_only_on_class",
				expected = "class",
			)
		}
		decl_kind = parse_function_opt_name(p, cur_start(p), .Declaration, true)
	} else if at(p, .Function) {
		if len(decorators) > 0 {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_DECORATOR,
				decorators[0].span if decorators[0] != nil else default_span,
				"decorator_only_on_class",
				expected = "class",
			)
		}
		decl_kind = parse_function_opt_name(p, cur_start(p), .Declaration, false)
	} else if at(p, .At) || at(p, .Class) || (is_ts(p) && at(p, .Abstract) && !lexer.token_is_escaped(p.cur_tok) && peek_token(p).kind == .Class) {
		after_decs: []^ast.Decorator
		if at(p, .At) {
			after_decs = parse_decorators(p)
			if len(decorators) > 0 {
				err_span := after_decs[0].span if (len(after_decs) > 0 && after_decs[0] != nil) else lexer.token_span(p.cur_tok)
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_DECORATOR,
					err_span,
					"decorators_before_and_after_export",
					hint = "place_decorators_either_before_or_after_export",
				)
			}
		}
		used_decs := decorators if len(decorators) > 0 else after_decs
		mods := modifiers_empty()
		cls_start := cur_start(p)
		if is_ts(p) && at(p, .Abstract) && !lexer.token_is_escaped(p.cur_tok) {
			abs_start := cur_start(p)
			if eat_if_next(p, .Class) {
				modifiers_add(&mods, .Abstract, abs_start)
			}
		}
		if at(p, .Class) {
			if len(used_decs) > 0 && used_decs[0] != nil && used_decs[0].span.start < cls_start {
				cls_start = used_decs[0].span.start
			}
			if is_ts(p) {
				decl_kind = parse_class_declaration_with_modifiers(p, cls_start, &mods, used_decs, true)
			} else {
				decl_kind = parse_class_declaration_opt_name(p, cls_start, used_decs)
			}
		} else {
			diag_idx := error_at(
				p,
				diag.DIAG_P_INVALID_DECORATOR,
				lexer.token_span(p.cur_tok),
				"decorator_only_on_class",
				expected = "class",
				found = token_display_name(p, p.cur_tok),
			)
			decl_kind = make_invalid_expr(p, sp.empty_at(p.prev_token_end), diag_idx)
		}
	} else if is_ts(p) && at(p, .Interface) && !lexer.token_is_escaped(p.cur_tok) {
		if len(decorators) > 0 {
			_ = error_at(p, diag.DIAG_P_INVALID_DECORATOR, decorators[0].span if decorators[0] != nil else default_span, "decorator_only_on_class", expected = "class")
		}
		empty := modifiers_empty()
		decl_kind = parse_ts_interface_declaration(p, cur_start(p), &empty)
	} else {
		if len(decorators) > 0 {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_DECORATOR,
				decorators[0].span if decorators[0] != nil else default_span,
				"decorator_only_on_class",
				expected = "class",
			)
		}
		prev := ctx_with(p, {.In})
		expr := parse_assignment_expression_or_higher(p)
		ctx_restore(p, prev)
		_ = asi(p)
		decl_kind = expr
	}

	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		span = enclose_span(span, ast.export_default_decl_kind_span(decl_kind))
	}
	node := alloc_node(p, ast.Export_Default_Declaration{
		span        = span,
		declaration = decl_kind,
	}, .Export_Default_Declaration)
	visit_export_default_declaration(&p.module_builder, p, node, default_span)
	return node
}

@(private = "file", require_results)
_parse_export_all_declaration :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	decorators: []^ast.Decorator,
	export_kind: ast.Import_Or_Export_Kind,
) -> ^ast.Export_All_Declaration {
	if len(decorators) > 0 {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_DECORATOR,
			decorators[0].span if decorators[0] != nil else lexer.token_span(p.cur_tok),
			"decorator_only_on_class",
			expected = "class",
		)
	}
	bump_any(p) // `.Star`

	exported: ast.Module_Export_Name
	if _eat_contextual(p, .As) {
		exported = parse_module_export_name(p, true)
	}

	_expect_contextual(p, .From)
	src := _parse_module_specifier_string(p)
	wc := parse_with_clause(p)
	_ = asi(p)

	span := enclose_span(end_span(p, start), src.span)
	if exported != nil {
		span = enclose_span(span, _module_export_name_span_local(exported))
	}
	if wc != nil {
		span = enclose_span(span, wc.span)
	}
	node := alloc_node(p, ast.Export_All_Declaration{
		span        = span,
		export_kind = export_kind,
		exported    = exported,
		source      = src,
		with_clause = wc,
	}, .Export_All_Declaration)
	visit_export_all_declaration(&p.module_builder, p, node)
	return node
}

@(private = "file", require_results)
_parse_export_named_or_from_declaration :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	decorators: []^ast.Decorator,
	decl_export_kind: ast.Import_Or_Export_Kind,
) -> ast.Stmt {
	if len(decorators) > 0 {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_DECORATOR,
			decorators[0].span if decorators[0] != nil else lexer.token_span(p.cur_tok),
			"decorator_only_on_class",
			expected = "class",
		)
	}

	open_span := lexer.token_span(p.cur_tok)
	bump_any(p) // `.L_Curly`

	specs: Small_Buf(^ast.Export_Specifier, 4) = ---
	small_buf_init(&specs)
	local_tok_kinds: Small_Buf(lexer.Token_Kind, 4) = ---
	small_buf_init(&local_tok_kinds)
	ts := is_ts(p)

	for !at(p, .R_Curly) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		spec_start := cur_start(p)
		spec_export_kind := ast.Import_Or_Export_Kind.Value

		// 4-way TypeScript per-specifier `type` disambiguation in `export { ... }`:
		//   1. `{ type }`         -> value specifier `type`
		//   2. `{ type as X }`    -> value specifier `type` aliased as `X`
		//   3. `{ type X }` / `{ type X as Y }` / `{ type "str" as Y }` -> type-only specifier
		//   4. `{ type as as X }` -> type-only specifier `as` aliased as `X`
		if ts && at(p, .Type) && !lexer.token_is_escaped(p.cur_tok) {
			handled := false
			if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b {
				if b == ',' || b == '}' {
					handled = true
				} else if (b >= 'A' && b <= 'Z') || (b >= 'b' && b <= 'z') || b == '_' || b == '$' || b == '"' || b == '\'' {
					if decl_export_kind == .Type {
						_ = error_at(
							p,
							diag.DIAG_T_INVALID_IMPORT_EXPORT,
							lexer.token_span(p.cur_tok),
							"duplicate_type_modifier_in_export",
						)
					}
					spec_export_kind = .Type
					bump_any(p)
					handled = true
				}
			}
			if !handled {
				lex_cp := lex_checkpoint(p)
				next := lex_next_token(p)
				is_type_mod := false
				if next.kind == .As && !lexer.token_is_escaped(next) {
					lex_cp2 := lex_checkpoint(p)
					t2 := lex_next_token(p)
					if t2.kind == .As && !lexer.token_is_escaped(t2) {
						is_type_mod = true
					}
					lex_rewind(p, lex_cp2)
				} else if next.kind == .Str || lexer.kind_is_identifier_name(next.kind) {
					is_type_mod = true
				}
				if is_type_mod {
					if decl_export_kind == .Type {
						_ = error_at(
							p,
							diag.DIAG_T_INVALID_IMPORT_EXPORT,
							lexer.token_span(p.cur_tok),
							"duplicate_type_modifier_in_export",
						)
					}
					spec_export_kind = .Type
					advance_to(p, next)
				} else {
					lex_rewind(p, lex_cp)
				}
			}
		}

		local_kind := cur_kind(p)
		local := parse_module_export_name(p, true)

		exported: ast.Module_Export_Name
		if _eat_contextual(p, .As) {
			exported = parse_module_export_name(p, true)
		} else {
			exported = _clone_module_export_name(p, local)
		}

		span := end_span(p, spec_start)
		if intrinsics.unlikely(has_any_error(p)) {
			span = enclose_span(
				enclose_span(span, _module_export_name_span_local(local)),
				_module_export_name_span_local(exported),
			)
		}
		spec := alloc_node(p, ast.Export_Specifier{
			span        = span,
			export_kind = spec_export_kind,
			local       = local,
			exported    = exported,
		}, .Export_Specifier)
		small_buf_push(&specs, spec, p.a)
		small_buf_push(&local_tok_kinds, local_kind, p.a)

		if !eat(p, .Comma) {
			break
		}
	}

	_ = expect_closing(p, .R_Curly, open_span)
	spec_slice := small_buf_finish(p, &specs)
	tok_kinds := small_buf_slice(&local_tok_kinds)

	// Re-export: `export [type] { ... } from "mod" [with_clause];`
	if at(p, .From) {
		if lexer.token_is_escaped(p.cur_tok) {
			_ = error_at(p, diag.DIAG_P_ESCAPED_KEYWORD, lexer.token_span(p.cur_tok), "escaped_from_keyword")
		}
		bump_any(p) // `.From`
		src := _parse_module_specifier_string(p)
		wc := parse_with_clause(p)
		_ = asi(p)

		span := end_span(p, start)
		if intrinsics.unlikely(has_any_error(p)) {
			span = enclose_span(span, src.span)
			if wc != nil {
				span = enclose_span(span, wc.span)
			}
			for s in spec_slice {
				if s != nil {
					span = enclose_span(span, s.span)
				}
			}
		}
		node := alloc_node(p, ast.Export_From_Declaration{
			span        = span,
			export_kind = decl_export_kind,
			specifiers  = spec_slice,
			source      = src,
			with_clause = wc,
		}, .Export_From_Declaration)
		visit_export_from_declaration(&p.module_builder, p, node)
		return node
	}

	// Local export: `export [type] { ... };`
	// String local names and reserved keywords are forbidden without `from`;
	// convert valid local Ident_Name nodes into Ident_Ref for downstream semantic resolution.
	for spec, i in spec_slice {
		if spec == nil {
			continue
		}
		switch loc in spec.local {
		case ^ast.String_Literal:
			if loc != nil {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_IMPORT_EXPORT,
					loc.span,
					"string_local_export_requires_from",
					expected = "from",
				)
			}
		case ^ast.Ident_Name:
			if loc != nil {
				if i < len(tok_kinds) && !is_identifier_reference(p, tok_kinds[i]) {
					_ = error_at(
						p,
						diag.DIAG_P_INVALID_IMPORT_EXPORT,
						loc.span,
						"reserved_keyword_local_export",
						found = loc.name,
					)
				}
				if !p.oom_hit {
					spec.local = alloc_node(p, ast.Ident_Ref{
						span = loc.span,
						name = loc.name,
					}, .Ident_Ref)
				}
			}
		case ^ast.Ident_Ref:
		}
	}

	_ = asi(p)
	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		for s in spec_slice {
			if s != nil {
				span = enclose_span(span, s.span)
			}
		}
	}
	node := alloc_node(p, ast.Export_Named_Declaration{
		span        = span,
		export_kind = decl_export_kind,
		specifiers  = spec_slice,
	}, .Export_Named_Declaration)
	visit_export_named_declaration(&p.module_builder, p, node)
	return node
}

@(private = "file", require_results)
_parse_module_binding_ident :: proc "contextless" (p: ^Parser) -> ^ast.Binding_Ident {
	if is_binding_identifier(p, cur_kind(p)) || lexer.kind_is_identifier_name(cur_kind(p)) {
		return parse_binding_identifier(p)
	}
	_ = error_at(
		p,
		diag.DIAG_P_EXPECTED_TOKEN,
		lexer.token_span(p.cur_tok),
		"expected_import_binding",
		expected = "identifier",
		found = token_display_name(p, p.cur_tok),
	)
	return alloc_node(p, ast.Binding_Ident{
		span = sp.empty_at(p.prev_token_end),
	}, .Binding_Ident)
}

@(private = "file", require_results)
_parse_module_specifier_string :: proc "contextless" (p: ^Parser) -> ^ast.String_Literal {
	if at(p, .Str) {
		return parse_string_literal(p)
	}
	_ = error_at(
		p,
		diag.DIAG_P_EXPECTED_TOKEN,
		lexer.token_span(p.cur_tok),
		"expected_module_specifier",
		expected = "string",
		found = token_display_name(p, p.cur_tok),
	)
	return alloc_node(p, ast.String_Literal{
		span = sp.empty_at(p.prev_token_end),
	}, .String_Literal)
}

@(private = "file", require_results)
_eat_contextual :: #force_inline proc "contextless" (p: ^Parser, kind: lexer.Token_Kind) -> bool {
	if at(p, kind) && !lexer.token_is_escaped(p.cur_tok) {
		bump_any(p)
		return true
	}
	return false
}

@(private = "file")
_expect_contextual :: proc "contextless" (p: ^Parser, kind: lexer.Token_Kind) {
	if at(p, kind) {
		if lexer.token_is_escaped(p.cur_tok) {
			_ = error_at(
				p,
				diag.DIAG_P_ESCAPED_KEYWORD,
				lexer.token_span(p.cur_tok),
				"escaped_contextual_keyword",
				expected = token_kind_str(kind),
			)
		}
		bump_any(p)
		return
	}
	_ = expect(p, kind)
}

// Allocate a distinct AST node copy so shorthand `export { a }` never shares a Node_Id between `local` and `exported`.
@(private = "file", require_results)
_clone_module_export_name :: proc "contextless" (p: ^Parser, n: ast.Module_Export_Name) -> ast.Module_Export_Name {
	switch v in n {
	case ^ast.Ident_Name:
		if v != nil {
			return alloc_node(p, ast.Ident_Name{
				span  = v.span,
				flags = v.flags,
				name  = v.name,
			}, .Ident_Name)
		}
	case ^ast.Ident_Ref:
		if v != nil {
			return alloc_node(p, ast.Ident_Name{
				span = v.span,
				name = v.name,
			}, .Ident_Name)
		}
	case ^ast.String_Literal:
		if v != nil {
			return alloc_node(p, ast.String_Literal{
				span  = v.span,
				flags = v.flags,
				value = v.value,
				raw   = v.raw,
			}, .String_Literal)
		}
	}
	return alloc_node(p, ast.Ident_Name{span = sp.empty_at(p.prev_token_end)}, .Ident_Name)
}

@(private = "file", require_results)
_module_export_name_span_local :: proc "contextless" (n: ast.Module_Export_Name) -> sp.Span {
	switch v in n {
	case ^ast.Ident_Name:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.Ident_Ref:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.String_Literal:
		return v.span if v != nil else sp.SPAN_NONE
	}
	return sp.SPAN_NONE
}

@(private = "file", require_results)
_import_spec_span :: proc "contextless" (s: ast.Import_Decl_Spec) -> sp.Span {
	switch v in s {
	case ^ast.Import_Specifier:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.Import_Default_Specifier:
		return v.span if v != nil else sp.SPAN_NONE
	case ^ast.Import_Namespace_Specifier:
		return v.span if v != nil else sp.SPAN_NONE
	}
	return sp.SPAN_NONE
}

@(private = "file", require_results)
_import_attr_key_str :: proc "contextless" (k: ast.Import_Attribute_Key) -> string {
	switch v in k {
	case ^ast.Ident_Name:
		return v.name if v != nil else ""
	case ^ast.String_Literal:
		return string(v.value) if v != nil else ""
	}
	return ""
}
