#+vet explicit-allocators
#+private
package parser

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:ecmascript"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"

// Accumulates ES module requests, import/export entries, dynamic imports, and import.meta
// during parsing, then resolves local vs. indirect exports per ECMA-262 ParseModule step 10.
Module_Record_Builder :: struct {
	record:                    syntax.Module_Record,
	export_entries:            [dynamic]syntax.Export_Entry,
	skipped_exported_bindings: [dynamic]syntax.Name_Span,
	skipped_default_exports:   [dynamic]sp.Span,
	alloc:                     mem.Allocator,
	has_module_req_export:     bool,
}

// Initialize b lazily on alloc with zero eager allocations.
module_builder_init :: proc "contextless" (b: ^Module_Record_Builder, alloc: mem.Allocator) {
	b^ = {}
	b.alloc = alloc

	b.record.allocator = alloc
	b.record.requested_modules.allocator = alloc
	b.record.import_entries.allocator = alloc
	b.record.local_export_entries.allocator = alloc
	b.record.indirect_export_entries.allocator = alloc
	b.record.star_export_entries.allocator = alloc
	b.record.exported_bindings.allocator = alloc
	b.record.dynamic_imports.allocator = alloc
	b.record.ts_import_equals.allocator = alloc
	b.record.import_metas.allocator = alloc

	b.export_entries.allocator = alloc
	b.skipped_exported_bindings.allocator = alloc
	b.skipped_default_exports.allocator = alloc
}

// Record an Import_Declaration in b.
visit_import_declaration :: #force_no_inline proc "contextless" (
	b: ^Module_Record_Builder,
	p: ^Parser,
	decl: ^ast.Import_Declaration,
) {
	b.record.has_module_syntax = true
	p.state.has_module_syntax = true
	if p.opts.skip_module_record || decl == nil || decl.source == nil {
		return
	}
	context = runtime.default_context()
	if str.js_str_has_lone_surrogate(decl.source.value) {
		return
	}

	mod_req := syntax.Name_Span{
		name = decl.source.value,
		span = decl.source.span,
	}

	for spec in decl.specifiers {
		switch s in spec {
		case ^ast.Import_Specifier:
			if s == nil || s.local == nil {
				continue
			}
			_, _ = append(&b.record.import_entries, syntax.Import_Entry{
				statement_span = decl.span,
				module_request = mod_req,
				import_name    = syntax.Import_Name{
					kind = .Name,
					name = _module_export_name_span(s.imported),
				},
				local_name     = syntax.Name_Span{
					name = str.JS_String(s.local.name),
					span = s.local.span,
				},
				is_type        = decl.import_kind == .Type || s.import_kind == .Type,
			})
		case ^ast.Import_Namespace_Specifier:
			if s == nil || s.local == nil {
				continue
			}
			_, _ = append(&b.record.import_entries, syntax.Import_Entry{
				statement_span = decl.span,
				module_request = mod_req,
				import_name    = syntax.Import_Name{
					kind = .Namespace_Object,
				},
				local_name     = syntax.Name_Span{
					name = str.JS_String(s.local.name),
					span = s.local.span,
				},
				is_type        = decl.import_kind == .Type,
			})
		case ^ast.Import_Default_Specifier:
			if s == nil || s.local == nil {
				continue
			}
			kind := syntax.Import_Name_Kind.Source if decl.phase == .Source else .Default
			_, _ = append(&b.record.import_entries, syntax.Import_Entry{
				statement_span = decl.span,
				module_request = mod_req,
				import_name    = syntax.Import_Name{
					kind = kind,
					name = syntax.Name_Span{
						name = str.JS_String("default"),
						span = s.span,
					},
				},
				local_name     = syntax.Name_Span{
					name = str.JS_String(s.local.name),
					span = s.local.span,
				},
				is_type        = decl.import_kind == .Type,
			})
		}
	}

	attrs := _convert_with_clause(p, decl.with_clause)
	_ = syntax.module_record_add_requested_module(&b.record, decl.source.value, syntax.Requested_Module{
		statement_span = decl.span,
		span           = decl.source.span,
		attributes     = attrs,
		is_type        = decl.import_kind == .Type,
		is_import      = true,
	})
}

// Record an Export_All_Declaration (`export * from "..."` or `export * as ns from "..."`).
visit_export_all_declaration :: #force_no_inline proc "contextless" (
	b: ^Module_Record_Builder,
	p: ^Parser,
	decl: ^ast.Export_All_Declaration,
) {
	b.record.has_module_syntax = true
	p.state.has_module_syntax = true
	if p.opts.skip_module_record || decl == nil || decl.source == nil {
		return
	}
	context = runtime.default_context()

	has_exported := decl.exported != nil
	exp_ns: syntax.Name_Span
	if has_exported {
		exp_ns = _module_export_name_span(decl.exported)
	}

	if str.js_str_has_lone_surrogate(decl.source.value) {
		if has_exported {
			_, _ = append(&b.skipped_exported_bindings, exp_ns)
			if string(exp_ns.name) == "default" {
				_, _ = append(&b.skipped_default_exports, exp_ns.span)
			}
		}
		return
	}

	mod_req := syntax.Name_Span{
		name = decl.source.value,
		span = decl.source.span,
	}

	_ensure_export_entries_cap(b, p)
	b.has_module_req_export = true
	_, _ = append(&b.export_entries, syntax.Export_Entry{
		statement_span = decl.span,
		span           = decl.span,
		module_request = mod_req,
		import_kind    = .All if has_exported else .All_But_Default,
		export_kind    = .Name if has_exported else .Null,
		export_name    = exp_ns,
		local_kind     = .Null,
		has_module_req = true,
		is_type        = decl.export_kind == .Type,
	})

	attrs := _convert_with_clause(p, decl.with_clause)
	_ = syntax.module_record_add_requested_module(&b.record, decl.source.value, syntax.Requested_Module{
		statement_span = decl.span,
		span           = decl.source.span,
		attributes     = attrs,
		is_type        = decl.export_kind == .Type,
		is_import      = false,
	})
}

// Record an Export_Default_Declaration (`export default ...`).
visit_export_default_declaration :: #force_no_inline proc "contextless" (
	b: ^Module_Record_Builder,
	p: ^Parser,
	decl: ^ast.Export_Default_Declaration,
	default_keyword_span: sp.Span,
) {
	b.record.has_module_syntax = true
	p.state.has_module_syntax = true
	if p.opts.skip_module_record || decl == nil {
		return
	}
	context = runtime.default_context()

	local_kind := syntax.Export_Local_Name_Kind.Null
	local_name: syntax.Name_Span
	is_type := false

	switch d in decl.declaration {
	case ^ast.Function_Node:
		if d != nil && d.name != nil {
			local_kind = .Name
			local_name = syntax.Name_Span{
				name = str.JS_String(d.name.name),
				span = d.name.span,
			}
		}
	case ^ast.Class_Node:
		if d != nil {
			if d.name != nil {
				local_kind = .Name
				local_name = syntax.Name_Span{
					name = str.JS_String(d.name.name),
					span = d.name.span,
				}
			}
			is_type = .Declare in d.flags
		}
	case ^ast.Ts_Interface_Declaration:
		if d != nil && d.name != nil {
			local_kind = .Name
			local_name = syntax.Name_Span{
				name = str.JS_String(d.name.name),
				span = d.name.span,
			}
		}
		is_type = true
	case ast.Expr:
		if ident, ok := d.(^ast.Ident_Ref); ok && ident != nil {
			local_kind = .Default
			local_name = syntax.Name_Span{
				name = str.JS_String(ident.name),
				span = ident.span,
			}
		}
	}

	_ensure_export_entries_cap(b, p)
	_, _ = append(&b.export_entries, syntax.Export_Entry{
		statement_span = decl.span,
		span           = ast.export_default_decl_kind_span(decl.declaration),
		import_kind    = .Null,
		export_kind    = .Default,
		export_name    = syntax.Name_Span{
			name = str.JS_String("default"),
			span = default_keyword_span,
		},
		local_kind     = local_kind,
		local_name     = local_name,
		has_module_req = false,
		is_type        = is_type,
	})
}

// Record an Export_Declaration (`export const/let/var/function/class ...`) with single-ident fast path.
visit_export_declaration :: #force_no_inline proc "contextless" (
	b: ^Module_Record_Builder,
	p: ^Parser,
	decl: ^ast.Export_Declaration,
) {
	b.record.has_module_syntax = true
	p.state.has_module_syntax = true
	if p.opts.skip_module_record || decl == nil {
		return
	}

	#partial switch d in decl.declaration {
	case ^ast.Variable_Declaration:
		if d != nil && len(d.declarations) == 1 {
			if bi, ok := d.declarations[0].binding.(^ast.Binding_Ident); ok && bi != nil {
				_push_local_export_entry_fast(b, p, decl.span, d.span, bi, decl.export_kind == .Type || d.declare)
				return
			}
		}
	case ^ast.Function_Node:
		if d != nil {
			if d.name != nil {
				is_t := decl.export_kind == .Type || .Declare in d.flags || d.kind == .TS_Declare_Function
				_push_local_export_entry_fast(b, p, decl.span, d.span, d.name, is_t)
			}
			return
		}
	case ^ast.Class_Node:
		if d != nil {
			if d.name != nil {
				is_t := decl.export_kind == .Type || .Declare in d.flags
				_push_local_export_entry_fast(b, p, decl.span, d.span, d.name, is_t)
			}
			return
		}
	case ^ast.Ts_Type_Alias_Declaration:
		if d != nil {
			if d.name != nil {
				_push_local_export_entry_fast(b, p, decl.span, d.span, d.name, true)
			}
			return
		}
	case ^ast.Ts_Interface_Declaration:
		if d != nil {
			if d.name != nil {
				_push_local_export_entry_fast(b, p, decl.span, d.span, d.name, true)
			}
			return
		}
	case ^ast.Ts_Enum_Declaration:
		if d != nil {
			if d.name != nil {
				_push_local_export_entry_fast(b, p, decl.span, d.span, d.name, decl.export_kind == .Type || d.declare)
			}
			return
		}
	case ^ast.Ts_Module_Declaration:
		if d != nil {
			if bi, ok := d.name.(^ast.Binding_Ident); ok && bi != nil {
				_push_local_export_entry_fast(b, p, decl.span, d.span, bi, decl.export_kind == .Type || d.declare)
				return
			}
		}
	}

	_visit_export_declaration_complex(b, p, decl)
}

@(private = "file", cold)
_visit_export_declaration_complex :: #force_no_inline proc "contextless" (
	b: ^Module_Record_Builder,
	p: ^Parser,
	decl: ^ast.Export_Declaration,
) {
	context = runtime.default_context()
	_ensure_export_entries_cap(b, p)
	cb_ctx := _Export_Decl_Cb_Ctx{
		builder        = b,
		statement_span = decl.span,
		decl_span      = ast.decl_span(decl.declaration),
		is_type        = decl.export_kind == .Type || _decl_is_type_only(decl.declaration),
	}
	ecmascript.bound_names_of_decl(decl.declaration, _export_decl_bound_name_cb, &cb_ctx)
}

// Record a local Export_Named_Declaration (`export { a, b as c }`).
visit_export_named_declaration :: #force_no_inline proc "contextless" (
	b: ^Module_Record_Builder,
	p: ^Parser,
	decl: ^ast.Export_Named_Declaration,
) {
	b.record.has_module_syntax = true
	p.state.has_module_syntax = true
	if p.opts.skip_module_record || decl == nil {
		return
	}
	context = runtime.default_context()

	if len(decl.specifiers) > 0 {
		_ensure_export_entries_cap(b, p)
	}
	for spec in decl.specifiers {
		if spec == nil {
			continue
		}
		exp_ns := _module_export_name_span(spec.exported)
		loc_ns := _module_export_name_span(spec.local)
		_, _ = append(&b.export_entries, syntax.Export_Entry{
			statement_span = decl.span,
			span           = spec.span,
			import_kind    = .Null,
			export_kind    = .Name,
			export_name    = exp_ns,
			local_kind     = .Name,
			local_name     = loc_ns,
			has_module_req = false,
			is_type        = decl.export_kind == .Type || spec.export_kind == .Type,
		})
	}
}

// Record a re-exporting Export_From_Declaration (`export { a as b } from "mod"`).
visit_export_from_declaration :: #force_no_inline proc "contextless" (
	b: ^Module_Record_Builder,
	p: ^Parser,
	decl: ^ast.Export_From_Declaration,
) {
	b.record.has_module_syntax = true
	p.state.has_module_syntax = true
	if p.opts.skip_module_record || decl == nil {
		return
	}
	context = runtime.default_context()

	if decl.source == nil || str.js_str_has_lone_surrogate(decl.source.value) {
		for spec in decl.specifiers {
			if spec == nil {
				continue
			}
			exp_ns := _module_export_name_span(spec.exported)
			_, _ = append(&b.skipped_exported_bindings, exp_ns)
			if string(exp_ns.name) == "default" {
				_, _ = append(&b.skipped_default_exports, exp_ns.span)
			}
		}
		return
	}

	mod_req := syntax.Name_Span{
		name = decl.source.value,
		span = decl.source.span,
	}

	attrs := _convert_with_clause(p, decl.with_clause)
	_ = syntax.module_record_add_requested_module(&b.record, decl.source.value, syntax.Requested_Module{
		statement_span = decl.span,
		span           = decl.source.span,
		attributes     = attrs,
		is_type        = decl.export_kind == .Type,
		is_import      = false,
	})

	if len(decl.specifiers) > 0 {
		_ensure_export_entries_cap(b, p)
		b.has_module_req_export = true
	}
	for spec in decl.specifiers {
		if spec == nil {
			continue
		}
		exp_ns := _module_export_name_span(spec.exported)
		loc_ns := _module_export_name_span(spec.local)
		_, _ = append(&b.export_entries, syntax.Export_Entry{
			statement_span = decl.span,
			span           = spec.span,
			module_request = mod_req,
			import_kind    = .Name,
			import_name    = loc_ns,
			export_kind    = .Name,
			export_name    = exp_ns,
			local_kind     = .Null,
			has_module_req = true,
			is_type        = decl.export_kind == .Type || spec.export_kind == .Type,
		})
	}
}

// Record a dynamic `import(expr)` call site.
visit_import_expression :: #force_no_inline proc "contextless" (
	b: ^Module_Record_Builder,
	p: ^Parser,
	e: ^ast.Import_Expr,
) {
	p.program_flags += {.Has_Dynamic_Import}
	if p.opts.skip_module_record || e == nil {
		return
	}
	context = runtime.default_context()
	spec: str.JS_String
	is_static := false
	if lit, ok := e.source.(^ast.String_Literal); ok && lit != nil {
		spec = lit.value
		is_static = true
	}
	_, _ = append(&b.record.dynamic_imports, syntax.Dynamic_Import_Entry{
		span                = e.span,
		expr_span           = ast.expr_span(e.source),
		specifier           = spec,
		is_static_specifier = is_static,
	})
}

// Record an `import.meta` meta-property occurrence (marks file as having module syntax).
visit_import_meta :: #force_no_inline proc "contextless" (b: ^Module_Record_Builder, p: ^Parser, span: sp.Span) {
	b.record.has_module_syntax = true
	p.state.has_module_syntax = true
	if p.opts.skip_module_record {
		return
	}
	context = runtime.default_context()
	_, _ = append(&b.record.import_metas, span)
}

// Record a TypeScript `import [type] X = require("...")` or `import X = A.B` declaration.
visit_ts_import_equals_declaration :: #force_no_inline proc "contextless" (
	b: ^Module_Record_Builder,
	p: ^Parser,
	decl: ^ast.Ts_Import_Equals_Declaration,
) {
	if decl == nil {
		return
	}
	is_external := false
	mod_req := str.JS_String("")
	mod_req_span := sp.SPAN_NONE
	if ext, ok := decl.module_reference.(^ast.Ts_External_Module_Reference); ok && ext != nil {
		is_external = true
		if ctx_has_top_level(p.ctx) {
			b.record.has_module_syntax = true
			p.state.has_module_syntax = true
		}
		if ext.expression != nil {
			mod_req = ext.expression.value
			mod_req_span = ext.expression.span
		}
	}
	if p.opts.skip_module_record {
		return
	}
	context = runtime.default_context()
	local_ns := syntax.Name_Span{}
	if decl.name != nil {
		local_ns = syntax.Name_Span{
			name = str.JS_String(decl.name.name),
			span = decl.name.span,
		}
	}
	_, _ = append(&b.record.ts_import_equals, syntax.Ts_Import_Equals_Entry{
		statement_span      = decl.span,
		module_request_span = mod_req_span,
		local_name          = local_ns,
		module_request      = mod_req,
		is_type             = decl.import_kind == .Type,
		is_external_module  = is_external,
	})
	if is_external && len(mod_req) > 0 && !str.js_str_has_lone_surrogate(mod_req) {
		_ = syntax.module_record_add_requested_module(&b.record, mod_req, syntax.Requested_Module{
			statement_span = decl.span,
			span           = mod_req_span,
			is_type        = decl.import_kind == .Type,
			is_import      = true,
		})
	}
}

// Record a TypeScript `export = expr;` assignment (marks file as module syntax).
visit_ts_export_assignment :: proc "contextless" (
	b: ^Module_Record_Builder,
	p: ^Parser,
	decl: ^ast.Ts_Export_Assignment,
) {
	if decl == nil {
		return
	}
	if ctx_has_top_level(p.ctx) {
		b.record.has_module_syntax = true
		p.state.has_module_syntax = true
	}
	b.record.has_ts_export_assignment = true
}

// Record a TypeScript `export as namespace Id;` UMD global export declaration.
visit_ts_namespace_export_declaration :: proc "contextless" (
	b: ^Module_Record_Builder,
	p: ^Parser,
	decl: ^ast.Ts_Namespace_Export_Declaration,
) {
	if decl == nil {
		return
	}
	if ctx_has_top_level(p.ctx) {
		b.record.has_module_syntax = true
		p.state.has_module_syntax = true
	}
}

// Finalize Module_Record per ECMA-262 ParseModule step 10 and emit duplicate export diagnostics.
@(require_results)
module_builder_build :: proc(
	b: ^Module_Record_Builder,
	p: ^Parser,
) -> syntax.Module_Record {
	_populate_exported_bindings(b, p)
	_resolve_export_entries(b)
	_emit_default_export_errors(b, p)
	return b.record
}

// --- Internal helpers ---

@(private = "file")
_ensure_export_entries_cap :: #force_inline proc(b: ^Module_Record_Builder, p: ^Parser) {
	if intrinsics.unlikely(cap(b.export_entries) == 0) {
		init_cap := clamp(len(p.lex.bytes) / 256, 8, 2048) if is_ts(p) else clamp(len(p.lex.bytes) / 512, 8, 512)
		_ = non_zero_reserve(&b.export_entries, init_cap)
	}
}

@(private = "file", cold)
_grow_export_entries :: #force_no_inline proc "contextless" (b: ^Module_Record_Builder, p: ^Parser) -> bool {
	context = runtime.default_context()
	new_cap: int
	if cap(b.export_entries) == 0 {
		new_cap = clamp(len(p.lex.bytes) / 256, 8, 2048) if is_ts(p) else clamp(len(p.lex.bytes) / 512, 8, 512)
	} else {
		new_cap = max(cap(b.export_entries) * 2, 16)
	}
	return non_zero_reserve(&b.export_entries, new_cap) == nil
}

@(private = "file")
_push_local_export_entry_fast :: #force_inline proc "contextless" (
	b: ^Module_Record_Builder,
	p: ^Parser,
	statement_span: sp.Span,
	decl_span: sp.Span,
	ident: ^ast.Binding_Ident,
	is_type: bool,
) {
	raw := (^runtime.Raw_Dynamic_Array)(&b.export_entries)
	n := raw.len
	if intrinsics.unlikely(n >= raw.cap) {
		if !_grow_export_entries(b, p) {
			return
		}
	}
	ns := syntax.Name_Span{
		name = str.JS_String(ident.name),
		span = ident.span,
	}
	#no_bounds_check (([^]syntax.Export_Entry)(raw.data))[n] = syntax.Export_Entry{
		statement_span = statement_span,
		span           = decl_span,
		import_kind    = .Null,
		export_kind    = .Name,
		export_name    = ns,
		local_kind     = .Name,
		local_name     = ns,
		has_module_req = false,
		is_type        = is_type,
	}
	raw.len = n + 1
}

@(private = "file")
_push_local_export_entry :: #force_inline proc(
	b: ^Module_Record_Builder,
	statement_span: sp.Span,
	decl_span: sp.Span,
	ident: ^ast.Binding_Ident,
	is_type: bool,
) {
	ns := syntax.Name_Span{
		name = str.JS_String(ident.name),
		span = ident.span,
	}
	_, _ = append(&b.export_entries, syntax.Export_Entry{
		statement_span = statement_span,
		span           = decl_span,
		import_kind    = .Null,
		export_kind    = .Name,
		export_name    = ns,
		local_kind     = .Name,
		local_name     = ns,
		has_module_req = false,
		is_type        = is_type,
	})
}

@(private = "file")
_Export_Decl_Cb_Ctx :: struct {
	builder:        ^Module_Record_Builder,
	statement_span: sp.Span,
	decl_span:      sp.Span,
	is_type:        bool,
}

@(private = "file")
_export_decl_bound_name_cb :: proc(ident: ^ast.Binding_Ident, user_data: rawptr) {
	ctx := (^_Export_Decl_Cb_Ctx)(user_data)
	_push_local_export_entry(ctx.builder, ctx.statement_span, ctx.decl_span, ident, ctx.is_type)
}

@(private = "file")
_emit_duplicate_named_export :: proc(
	p: ^Parser,
	name_str: string,
	first_span: sp.Span,
	dup_span: sp.Span,
) {
	labels, _ := arena.alloc_slice(p.a, diag.Diag_Label, 1)
	if len(labels) == 1 {
		labels[0] = diag.Diag_Label{
			span      = first_span,
			source_id = p.sf.id if p.sf != nil else sp.SOURCE_ID_NONE,
			kind      = .Prev_Decl,
		}
	}
	_ = error_push(p, diag.Diagnostic{
		span     = dup_span,
		code     = diag.DIAG_P_DUPLICATE_EXPORT,
		severity = .Error,
		tag      = "duplicate_export",
		found    = name_str,
		labels   = labels,
	})
}

// Populate b.record.exported_bindings in one pre-sized pass (zero rehashes) and emit duplicate named export errors in JS.
@(private = "file")
_populate_exported_bindings :: proc(b: ^Module_Record_Builder, p: ^Parser) {
	total := len(b.export_entries) + len(b.skipped_exported_bindings)
	if total == 0 {
		return
	}

	// TypeScript allows declaration merging of exported symbols (validated in semantic pass).
	check_dups := !is_ts(p)
	// Account for Odin's 75% map load factor so insertion never triggers a mid-loop grow + rehash.
	_ = reserve(&b.record.exported_bindings, ((total - 1) * 4) / 3 + 2)

	if !check_dups {
		// Reverse order with direct map assignment preserves first-span-wins (export_entries over
		// skipped_exported_bindings) while using compiler-specialized map set instead of __dynamic_map_entry.
		if intrinsics.unlikely(len(b.skipped_exported_bindings) > 0) {
			for i := len(b.skipped_exported_bindings) - 1; i >= 0; i -= 1 {
				sb := b.skipped_exported_bindings[i]
				b.record.exported_bindings[string(sb.name)] = sb.span
			}
		}
		for i := len(b.export_entries) - 1; i >= 0; i -= 1 {
			ee := &b.export_entries[i]
			if ee.export_kind != .Name {
				continue
			}
			b.record.exported_bindings[string(ee.export_name.name)] = ee.export_name.span
		}
		return
	}

	for &ee in b.export_entries {
		if ee.export_kind != .Name {
			continue
		}
		key := string(ee.export_name.name)
		_, val_ptr, just_inserted, _ := map_entry(&b.record.exported_bindings, key)
		if val_ptr == nil {
			continue
		}
		if just_inserted {
			val_ptr^ = ee.export_name.span
		} else if key != "default" {
			_emit_duplicate_named_export(p, key, val_ptr^, ee.export_name.span)
		}
	}

	if intrinsics.unlikely(len(b.skipped_exported_bindings) > 0) {
		for sb in b.skipped_exported_bindings {
			key := string(sb.name)
			_, val_ptr, just_inserted, _ := map_entry(&b.record.exported_bindings, key)
			if val_ptr == nil {
				continue
			}
			if just_inserted {
				val_ptr^ = sb.span
			} else if key != "default" {
				first_sp := val_ptr^
				dup_sp := sb.span
				if dup_sp.start < first_sp.start {
					val_ptr^ = dup_sp
					first_sp, dup_sp = dup_sp, first_sp
				}
				_emit_duplicate_named_export(p, key, first_sp, dup_sp)
			}
		}
	}
}

// ECMA-262 ParseModule Step 10: classify export_entries into local, indirect, and star exports.
@(private = "file")
_resolve_export_entries :: proc(b: ^Module_Record_Builder) {
	n := len(b.export_entries)
	if n == 0 {
		return
	}

	// Fast path: no imports and no `export ... from` -> all entries are local exports; steal slice O(1)!
	if len(b.record.import_entries) == 0 && !b.has_module_req_export {
		b.record.local_export_entries = b.export_entries
		b.export_entries = {}
		return
	}

	imports := b.record.import_entries[:]
	import_index: map[string]int
	use_map := len(imports) > 8
	if use_map {
		import_index = make(map[string]int, ((len(imports) - 1) * 4) / 3 + 2, b.alloc)
		for i := len(imports) - 1; i >= 0; i -= 1 {
			import_index[string(imports[i].local_name.name)] = i
		}
	}

	// In-place compaction: local exports remain at b.export_entries[0..w], then stolen into local_export_entries.
	w := 0
	for i in 0 ..< n {
		entry := &b.export_entries[i]
		if !entry.has_module_req {
			if entry.local_kind == .Name && len(imports) > 0 {
				ie: ^syntax.Import_Entry
				if use_map {
					if idx, ok := import_index[string(entry.local_name.name)]; ok {
						ie = &imports[idx]
					}
				} else {
					ie = _find_import_entry(imports, entry.local_name.name)
				}
				if ie != nil {
					indirect := entry^
					indirect.statement_span = ie.statement_span
					indirect.module_request = ie.module_request
					indirect.has_module_req = true
					switch ie.import_name.kind {
					case .Name:
						indirect.import_kind = .Name
						indirect.import_name = ie.import_name.name
					case .Default:
						indirect.import_kind = .Name
						indirect.import_name = syntax.Name_Span{
							name = str.JS_String("default"),
							span = ie.import_name.name.span,
						}
					case .Source:
						indirect.import_kind = .Source
						indirect.import_name = ie.import_name.name
					case .Namespace_Object:
						indirect.import_kind = .All
						indirect.import_name = {}
					}
					indirect.local_kind = .Null
					indirect.local_name = {}
					indirect.is_type = indirect.is_type || ie.is_type
					_, _ = append(&b.record.indirect_export_entries, indirect)
					continue
				}
			}
			if w != i {
				b.export_entries[w] = entry^
			}
			w += 1
			continue
		}

		if entry.import_kind == .All_But_Default {
			_, _ = append(&b.record.star_export_entries, entry^)
		} else {
			_, _ = append(&b.record.indirect_export_entries, entry^)
		}
	}

	resize(&b.export_entries, w)
	if w > 0 {
		b.record.local_export_entries = b.export_entries
		b.export_entries = {}
	}
}

@(private = "file", require_results)
_find_import_entry :: proc "contextless" (
	entries: []syntax.Import_Entry,
	local_name: str.JS_String,
) -> ^syntax.Import_Entry {
	for i in 0 ..< len(entries) {
		if entries[i].local_name.name == local_name {
			return &entries[i]
		}
	}
	return nil
}

@(private = "file")
_emit_default_export_errors :: proc(b: ^Module_Record_Builder, p: ^Parser) {
	// TypeScript allows declaration merging of exported symbols (validated in semantic pass).
	if is_ts(p) {
		return
	}

	// Duplicate default exports across `export default`, `export { x as default }`, and `export * as default`.
	first_default := sp.SPAN_NONE
	has_first := false
	check_default := proc(
		p: ^Parser,
		span: sp.Span,
		first_default: ^sp.Span,
		has_first: ^bool,
	) {
		if !has_first^ {
			first_default^ = span
			has_first^ = true
			return
		}
		labels, _ := arena.alloc_slice(p.a, diag.Diag_Label, 1)
		if len(labels) == 1 {
			labels[0] = diag.Diag_Label{
				span      = first_default^,
				source_id = p.sf.id if p.sf != nil else sp.SOURCE_ID_NONE,
				kind      = .Prev_Decl,
			}
		}
		_ = error_push(p, diag.Diagnostic{
			span     = span,
			code     = diag.DIAG_P_DUPLICATE_EXPORT,
			severity = .Error,
			tag      = "duplicate_default_export",
			found    = "default",
			labels   = labels,
		})
	}

	for ee in b.record.local_export_entries {
		if ds, ok := _default_export_span(ee); ok {
			check_default(p, ds, &first_default, &has_first)
		}
	}
	for ee in b.record.indirect_export_entries {
		if ds, ok := _default_export_span(ee); ok {
			check_default(p, ds, &first_default, &has_first)
		}
	}
	for ds in b.skipped_default_exports {
		check_default(p, ds, &first_default, &has_first)
	}
}

@(private = "file", require_results)
_default_export_span :: #force_inline proc "contextless" (
	ee: syntax.Export_Entry,
) -> (
	sp.Span,
	bool,
) {
	if ee.export_kind == .Default {
		return ee.export_name.span, true
	}
	if ee.export_kind == .Name && string(ee.export_name.name) == "default" {
		return ee.export_name.span, true
	}
	return sp.SPAN_NONE, false
}

@(private = "file", require_results)
_module_export_name_span :: proc "contextless" (n: ast.Module_Export_Name) -> syntax.Name_Span {
	switch v in n {
	case ^ast.Ident_Name:
		if v != nil {
			return syntax.Name_Span{name = str.JS_String(v.name), span = v.span}
		}
	case ^ast.Ident_Ref:
		if v != nil {
			return syntax.Name_Span{name = str.JS_String(v.name), span = v.span}
		}
	case ^ast.String_Literal:
		if v != nil {
			return syntax.Name_Span{name = v.value, span = v.span}
		}
	}
	return {}
}

@(private = "file", require_results)
_convert_with_clause :: proc(p: ^Parser, wc: ^ast.With_Clause) -> []syntax.Import_Attribute {
	if wc == nil || len(wc.with_entries) == 0 {
		return nil
	}
	attrs, err := arena.alloc_slice(p.a, syntax.Import_Attribute, len(wc.with_entries))
	if err != nil {
		return nil
	}
	for entry, i in wc.with_entries {
		if entry == nil {
			continue
		}
		key_ns: syntax.Name_Span
		switch k in entry.key {
		case ^ast.Ident_Name:
			if k != nil {
				key_ns = syntax.Name_Span{name = str.JS_String(k.name), span = k.span}
			}
		case ^ast.String_Literal:
			if k != nil {
				key_ns = syntax.Name_Span{name = k.value, span = k.span}
			}
		}
		val_ns: syntax.Name_Span
		if entry.value != nil {
			val_ns = syntax.Name_Span{name = entry.value.value, span = entry.value.span}
		}
		attrs[i] = syntax.Import_Attribute{
			key   = key_ns,
			value = val_ns,
		}
	}
	return attrs
}

@(private = "file", require_results)
_decl_is_type_only :: proc "contextless" (d: ast.Decl) -> bool {
	switch v in d {
	case ^ast.Ts_Type_Alias_Declaration, ^ast.Ts_Interface_Declaration:
		return true
	case ^ast.Variable_Declaration:
		return v != nil && v.declare
	case ^ast.Function_Node:
		return v != nil && (.Declare in v.flags || v.kind == .TS_Declare_Function)
	case ^ast.Class_Node:
		return v != nil && (.Declare in v.flags)
	case ^ast.Ts_Enum_Declaration:
		return v != nil && v.declare
	case ^ast.Ts_Module_Declaration:
		return v != nil && v.declare
	case ^ast.Ts_Import_Equals_Declaration:
		return v != nil && v.import_kind == .Type
	}
	return false
}
