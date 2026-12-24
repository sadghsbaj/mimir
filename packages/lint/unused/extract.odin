#+vet explicit-allocators
package lint_unused

import "mimir:arena"
import "mimir:ast"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_parser "mimir_css:parser"
import astro "../../astro"
import svelte "../../svelte"
import workspace "../../workspace"

// Per-file extraction accumulator backed by `scratch`, finalized into `out_arena`.
@(private = "file")
_Extract_Ctx :: struct {
	out_arena:        ^arena.Arena,
	scratch:          ^arena.Arena,
	text:             string,
	imports:          [dynamic]Import_Ref,
	glob_calls:       [dynamic]Glob_Import_Call,
	exports:          [dynamic]Export_Decl,
	dups:             [dynamic]Duplicate_Export_Info,
	// Local binding -> first export info (for X17007 duplicate-export detection).
	seen_local_exps:  map[string]_First_Export,
	// Local type-only declaration names (`type Foo`, `interface Foo`, `enum Foo`) in current program.
	local_type_decls:  map[string]struct{},
	// Local runtime value declaration names (`const`/`let`/`var`/`function`/`class`/value imports).
	local_value_decls: map[string]struct{},
	// Namespace import local name -> index into `imports`.
	ns_import_map:    map[string]int,
	// Per-namespace accessed member sets (parallel to `imports` via index map).
	ns_members_map:   map[int][dynamic]string,
	has_module_syntax:  bool,
	is_astro_file:      bool,
	is_svelte_instance: bool,
	astro_depth:        u32,
}

@(private = "file")
_First_Export :: struct {
	export_name: string,
	span:        sp.Span,
	from_spec:   bool, // true if exported via explicit `export { x }` specifier
	is_type:     bool,
}

// Extract imports, re-exports, exports, duplicate exports, and namespace usages from a single file.
// Uses `scratch` via `temp_begin`/`temp_end` and clones only compact results into `out_arena`.
@(private = "package")
extract_file_module_info :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	info: ^File_Module_Info,
	preparsed: ^Preparsed_File,
) {
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)

	scratch_alloc := arena.allocator(scratch)

	// Acquire source text (from caller's preparsed cache or disk).
	text := ""
	if preparsed != nil && len(preparsed.text) > 0 {
		text = preparsed.text
	} else {
		raw_bytes, read_err := source.read_file_bounded(info.abs_path, source.DEFAULT_MAX_SOURCE_FILE_BYTES, scratch_alloc)
		if read_err != .None || len(raw_bytes) == 0 {
			return
		}
		text = string(raw_bytes)
	}

	ctx := _Extract_Ctx{
		out_arena        = out_arena,
		scratch          = scratch,
		text             = text,
		imports          = make([dynamic]Import_Ref, 0, 8, scratch_alloc),
		glob_calls       = make([dynamic]Glob_Import_Call, 0, 2, scratch_alloc),
		exports          = make([dynamic]Export_Decl, 0, 8, scratch_alloc),
		dups             = make([dynamic]Duplicate_Export_Info, 0, 2, scratch_alloc),
		seen_local_exps   = make(map[string]_First_Export, 8, scratch_alloc),
		local_type_decls  = make(map[string]struct{}, 8, scratch_alloc),
		local_value_decls = make(map[string]struct{}, 8, scratch_alloc),
		ns_import_map     = make(map[string]int, 4, scratch_alloc),
		ns_members_map   = make(map[int][dynamic]string, 4, scratch_alloc),
		is_astro_file    = info.kind == .Astro,
	}

	#partial switch info.kind {
	case .JS, .MJS, .CJS, .JSX, .TS, .MTS, .CTS, .TSX, .D_TS:
		prog: ^ast.Program
		if preparsed != nil && preparsed.program != nil {
			prog = preparsed.program
		} else {
			desc := _source_descriptor_for_kind(info.kind)
			sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, info.abs_path, text, desc)
			if sf_err == nil {
				pres := parser.parse(scratch, &sf, nil, parser.Parse_Options{
					skip_module_record = true,
					recovery_mode      = .Sync_Statements,
				})
				prog = pres.program
			}
		}
		if prog != nil {
			_extract_from_js_program(&ctx, prog)
		}

	case .Svelte:
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, info.abs_path, text, {})
		if sf_err == nil {
			sres := svelte.parse(scratch, &sf, nil, svelte.SVELTE_OPTIONS_LOOSE)
			if sres.doc != nil {
				_extract_from_svelte_doc(&ctx, sres.doc)
			}
		}

	case .Astro:
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, info.abs_path, text, {})
		if sf_err == nil {
			ares := astro.parse(scratch, &sf, nil, astro.ASTRO_OPTIONS_LOOSE)
			if ares.doc != nil {
				_extract_from_astro_doc(&ctx, ares.doc)
			}
		}

	case .CSS:
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, info.abs_path, text, {})
		if sf_err == nil {
			cres := css_parser.parse(scratch, &sf, nil, {})
			if cres.sheet != nil {
				_extract_from_css_sheet(&ctx, cres.sheet)
			}
		}
	}

	// Finalize into `out_arena` before `scratch` rewinds!
	info.has_module_syntax = ctx.has_module_syntax
	if len(ctx.imports) > 0 {
		out_imps, ierr := arena.alloc_slice(out_arena, Import_Ref, len(ctx.imports))
		if ierr == nil {
			for imp, idx in ctx.imports {
				cloned := imp
				cloned.specifier = _clone_str(out_arena, imp.specifier)
				cloned.imported_name = _clone_str(out_arena, imp.imported_name)
				cloned.local_name = _clone_str(out_arena, imp.local_name)
				cloned.target_file = -1
				if members, has_m := ctx.ns_members_map[idx]; has_m && len(members) > 0 {
					out_m, merr := arena.alloc_slice(out_arena, string, len(members))
					if merr == nil {
						for m, mi in members {
							out_m[mi] = _clone_str(out_arena, m)
						}
						cloned.ns_members = out_m
					}
				}
				out_imps[idx] = cloned
			}
			info.imports = out_imps
		}
	}

	if len(ctx.glob_calls) > 0 {
		out_globs, gerr := arena.alloc_slice(out_arena, Glob_Import_Call, len(ctx.glob_calls))
		if gerr == nil {
			for gc, idx in ctx.glob_calls {
				cloned := Glob_Import_Call{span = gc.span}
				if len(gc.positives) > 0 {
					if ps, perr := arena.alloc_slice(out_arena, string, len(gc.positives)); perr == nil {
						for p, pi in gc.positives {
							ps[pi] = _clone_str(out_arena, p)
						}
						cloned.positives = ps
					}
				}
				if len(gc.negatives) > 0 {
					if ns, nerr := arena.alloc_slice(out_arena, string, len(gc.negatives)); nerr == nil {
						for n, ni in gc.negatives {
							ns[ni] = _clone_str(out_arena, n)
						}
						cloned.negatives = ns
					}
				}
				out_globs[idx] = cloned
			}
			info.glob_calls = out_globs
		}
	}

	if len(ctx.exports) > 0 {
		out_exps, eerr := arena.alloc_slice(out_arena, Export_Decl, len(ctx.exports))
		if eerr == nil {
			for exp, idx in ctx.exports {
				cloned := exp
				cloned.export_name = _clone_str(out_arena, exp.export_name)
				cloned.local_name = _clone_str(out_arena, exp.local_name)
				out_exps[idx] = cloned
			}
			info.exports = out_exps
			used_flags, uerr := arena.alloc_slice(out_arena, bool, len(ctx.exports))
			if uerr == nil {
				info.export_used = used_flags
			}
		}
	}

	if len(ctx.dups) > 0 {
		out_dups, derr := arena.alloc_slice(out_arena, Duplicate_Export_Info, len(ctx.dups))
		if derr == nil {
			for d, idx in ctx.dups {
				cloned := d
				cloned.local_name = _clone_str(out_arena, d.local_name)
				cloned.first_export_name = _clone_str(out_arena, d.first_export_name)
				cloned.dup_export_name = _clone_str(out_arena, d.dup_export_name)
				out_dups[idx] = cloned
			}
			info.duplicate_exports = out_dups
		}
	}
}

// =============================================================================
// JS / TS / JSX / TSX Extraction
// =============================================================================

@(private = "file")
_extract_from_js_program :: proc(ctx: ^_Extract_Ctx, prog: ^ast.Program) {
	if prog == nil {
		return
	}

	// Pass 1: record local type and value declarations so `export { MyType }` is classified
	// accurately (including TS value+type declaration merging like `type Foo = ...; const Foo = ...;`).
	for stmt in prog.body {
		#partial switch s in stmt {
		case ^ast.Ts_Type_Alias_Declaration:
			if s != nil && s.name != nil {
				ctx.local_type_decls[s.name.name] = {}
			}
		case ^ast.Ts_Interface_Declaration:
			if s != nil && s.name != nil {
				ctx.local_type_decls[s.name.name] = {}
			}
		case ^ast.Ts_Enum_Declaration:
			if s != nil && s.name != nil {
				ctx.local_type_decls[s.name.name] = {}
			}
		case ^ast.Variable_Declaration:
			if s != nil && !s.declare {
				for &vd in s.declarations {
					_record_local_value_pattern(ctx, vd.binding)
				}
			}
		case ^ast.Function_Node:
			if s != nil && s.name != nil && (.Declare not_in s.flags) && s.kind != .TS_Declare_Function {
				ctx.local_value_decls[s.name.name] = {}
			}
		case ^ast.Class_Node:
			if s != nil && s.name != nil && (.Declare not_in s.flags) {
				ctx.local_value_decls[s.name.name] = {}
			}
		case ^ast.Import_Declaration:
			if s != nil && s.import_kind != .Type {
				for spec in s.specifiers {
					switch sp_item in spec {
					case ^ast.Import_Specifier:
						if sp_item != nil && sp_item.local != nil && sp_item.import_kind != .Type {
							ctx.local_value_decls[sp_item.local.name] = {}
						}
					case ^ast.Import_Default_Specifier:
						if sp_item != nil && sp_item.local != nil {
							ctx.local_value_decls[sp_item.local.name] = {}
						}
					case ^ast.Import_Namespace_Specifier:
						if sp_item != nil && sp_item.local != nil {
							ctx.local_value_decls[sp_item.local.name] = {}
						}
					}
				}
			}
		}
	}

	// Pass 2: extract top-level imports, exports, re-exports, and duplicate exports.
	for stmt in prog.body {
		#partial switch s in stmt {
		case ^ast.Import_Declaration:
			_extract_import_decl(ctx, s)
		case ^ast.Export_Declaration:
			_extract_export_decl(ctx, s)
		case ^ast.Export_Named_Declaration:
			_extract_export_named_decl(ctx, s)
		case ^ast.Export_From_Declaration:
			_extract_export_from_decl(ctx, s)
		case ^ast.Export_Default_Declaration:
			_extract_export_default_decl(ctx, s)
		case ^ast.Export_All_Declaration:
			_extract_export_all_decl(ctx, s)
		case ^ast.Ts_Import_Equals_Declaration:
			_extract_ts_import_equals(ctx, s)
		}
	}

	// Pass 3: walk AST for `import()`, `require()`, `import.meta.glob()`, `import("./x").T`,
	// and namespace member access / escape analysis.
	_walk_js_program_refs(ctx, prog)
}

@(private = "file")
_extract_import_decl :: proc(ctx: ^_Extract_Ctx, decl: ^ast.Import_Declaration) {
	if decl == nil || decl.source == nil {
		return
	}
	ctx.has_module_syntax = true
	spec_str := string(decl.source.value)
	spec_span := decl.source.span
	decl_is_type := decl.import_kind == .Type

	if len(decl.specifiers) == 0 {
		// Side-effect-only import: `import "./polyfill"`
		_, _ = append(&ctx.imports, Import_Ref{
			specifier = spec_str,
			span      = spec_span,
			kind      = .Side_Effect,
			is_type   = decl_is_type,
		})
		return
	}

	for spec in decl.specifiers {
		switch s in spec {
		case ^ast.Import_Specifier:
			if s == nil || s.local == nil {
				continue
			}
			imp_name, _ := _module_export_name_str(s.imported)
			_, _ = append(&ctx.imports, Import_Ref{
				specifier     = spec_str,
				imported_name = imp_name,
				local_name    = s.local.name,
				span          = spec_span,
				kind          = .Named,
				is_type       = decl_is_type || s.import_kind == .Type,
			})
		case ^ast.Import_Default_Specifier:
			if s == nil || s.local == nil {
				continue
			}
			_, _ = append(&ctx.imports, Import_Ref{
				specifier     = spec_str,
				imported_name = "default",
				local_name    = s.local.name,
				span          = spec_span,
				kind          = .Default,
				is_type       = decl_is_type,
			})
		case ^ast.Import_Namespace_Specifier:
			if s == nil || s.local == nil {
				continue
			}
			idx := len(ctx.imports)
			_, _ = append(&ctx.imports, Import_Ref{
				specifier     = spec_str,
				imported_name = "*",
				local_name    = s.local.name,
				span          = spec_span,
				kind          = .Namespace,
				is_type       = decl_is_type,
			})
			ctx.ns_import_map[s.local.name] = idx
		}
	}
}

@(private = "file")
_extract_export_decl :: proc(ctx: ^_Extract_Ctx, decl: ^ast.Export_Declaration) {
	if decl == nil {
		return
	}
	ctx.has_module_syntax = true
	// Svelte 4/5 instance `<script>` `export let prop` declarations are component props, NOT module exports.
	if ctx.is_svelte_instance {
		return
	}
	is_pub := _has_jsdoc_tag(ctx.text, decl.span.start, "@public")
	is_alias := _has_jsdoc_tag(ctx.text, decl.span.start, "@alias")
	decl_is_type := decl.export_kind == .Type

	#partial switch d in decl.declaration {
	case ^ast.Variable_Declaration:
		if d == nil {
			return
		}
		is_t := decl_is_type || d.declare
		for &vd in d.declarations {
			_collect_exported_binding_pattern(ctx, vd.binding, is_t, is_pub, is_alias)
		}
	case ^ast.Function_Node:
		if d != nil && d.name != nil {
			is_t := decl_is_type || .Declare in d.flags || d.kind == .TS_Declare_Function
			_record_local_export(ctx, d.name.name, d.name.name, d.name.span, is_t, is_pub, is_alias, false)
		}
	case ^ast.Class_Node:
		if d != nil && d.name != nil {
			is_t := decl_is_type || .Declare in d.flags
			_record_local_export(ctx, d.name.name, d.name.name, d.name.span, is_t, is_pub, is_alias, false)
		}
	case ^ast.Ts_Type_Alias_Declaration:
		if d != nil && d.name != nil {
			if ctx.is_astro_file && d.name.name == "Props" {
				return
			}
			_record_local_export(ctx, d.name.name, d.name.name, d.name.span, true, is_pub, is_alias, false)
		}
	case ^ast.Ts_Interface_Declaration:
		if d != nil && d.name != nil {
			if ctx.is_astro_file && d.name.name == "Props" {
				return
			}
			_record_local_export(ctx, d.name.name, d.name.name, d.name.span, true, is_pub, is_alias, false)
		}
	case ^ast.Ts_Enum_Declaration:
		if d != nil && d.name != nil {
			// Knip classifies `export enum` under `unused/types` (X17003).
			_record_local_export(ctx, d.name.name, d.name.name, d.name.span, true, is_pub, is_alias, false)
		}
	case ^ast.Ts_Module_Declaration:
		if d != nil {
			if bi, ok := d.name.(^ast.Binding_Ident); ok && bi != nil {
				_record_local_export(ctx, bi.name, bi.name, bi.span, decl_is_type || d.declare, is_pub, is_alias, false)
			}
		}
	}
}

@(private = "file")
_record_local_value_pattern :: proc(ctx: ^_Extract_Ctx, pat: ast.Binding_Pattern) {
	#partial switch p in pat {
	case ^ast.Binding_Ident:
		if p != nil {
			ctx.local_value_decls[p.name] = {}
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				_record_local_value_pattern(ctx, prop.value)
			}
			if p.rest != nil {
				_record_local_value_pattern(ctx, p.rest.argument)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(ast.Binding_Pattern); ok {
					_record_local_value_pattern(ctx, bp)
				}
			}
			if p.rest != nil {
				_record_local_value_pattern(ctx, p.rest.argument)
			}
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			_record_local_value_pattern(ctx, p.left)
		}
	}
}

@(private = "file")
_collect_exported_binding_pattern :: proc(
	ctx: ^_Extract_Ctx,
	pat: ast.Binding_Pattern,
	is_type: bool,
	is_public: bool,
	is_alias: bool,
) {
	#partial switch p in pat {
	case ^ast.Binding_Ident:
		if p != nil {
			_record_local_export(ctx, p.name, p.name, p.span, is_type, is_public, is_alias, false)
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				_collect_exported_binding_pattern(ctx, prop.value, is_type, is_public, is_alias)
			}
			if p.rest != nil {
				_collect_exported_binding_pattern(ctx, p.rest.argument, is_type, is_public, is_alias)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(ast.Binding_Pattern); ok {
					_collect_exported_binding_pattern(ctx, bp, is_type, is_public, is_alias)
				}
			}
			if p.rest != nil {
				_collect_exported_binding_pattern(ctx, p.rest.argument, is_type, is_public, is_alias)
			}
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			_collect_exported_binding_pattern(ctx, p.left, is_type, is_public, is_alias)
		}
	}
}

@(private = "file")
_extract_export_named_decl :: proc(ctx: ^_Extract_Ctx, decl: ^ast.Export_Named_Declaration) {
	if decl == nil {
		return
	}
	ctx.has_module_syntax = true
	if ctx.is_svelte_instance {
		return
	}
	is_pub := _has_jsdoc_tag(ctx.text, decl.span.start, "@public")
	is_alias := _has_jsdoc_tag(ctx.text, decl.span.start, "@alias")
	for spec in decl.specifiers {
		if spec == nil {
			continue
		}
		loc_name, _ := _module_export_name_str(spec.local)
		exp_name, exp_span := _module_export_name_str(spec.exported)
		if exp_span == sp.SPAN_NONE {
			exp_span = spec.span
		}
		is_t := decl.export_kind == .Type ||
			spec.export_kind == .Type ||
			((loc_name in ctx.local_type_decls) && !(loc_name in ctx.local_value_decls))
		if ctx.is_astro_file && exp_name == "Props" && is_t {
			continue
		}
		// If `export { ns }` re-exports a namespace import, mark the namespace as escaped.
		if ns_idx, is_ns := ctx.ns_import_map[loc_name]; is_ns {
			ctx.imports[ns_idx].ns_escaped = true
		}
		_record_local_export(ctx, exp_name, loc_name, exp_span, is_t, is_pub, is_alias, true)
	}
}

@(private = "file")
_extract_export_from_decl :: proc(ctx: ^_Extract_Ctx, decl: ^ast.Export_From_Declaration) {
	if decl == nil || decl.source == nil {
		return
	}
	ctx.has_module_syntax = true
	spec_str := string(decl.source.value)
	spec_span := decl.source.span
	decl_is_type := decl.export_kind == .Type

	if len(decl.specifiers) == 0 {
		// `export {} from "./mod"` acts as a side-effect edge.
		_, _ = append(&ctx.imports, Import_Ref{
			specifier = spec_str,
			span      = spec_span,
			kind      = .Side_Effect,
			is_type   = decl_is_type,
		})
		return
	}

	for spec in decl.specifiers {
		if spec == nil {
			continue
		}
		imp_name, _ := _module_export_name_str(spec.local)
		exp_name, _ := _module_export_name_str(spec.exported)
		_, _ = append(&ctx.imports, Import_Ref{
			specifier     = spec_str,
			imported_name = imp_name,
			local_name    = exp_name,
			span          = spec_span,
			kind          = .Re_Export_Named,
			is_type       = decl_is_type || spec.export_kind == .Type,
		})
	}
}

@(private = "file")
_extract_export_default_decl :: proc(ctx: ^_Extract_Ctx, decl: ^ast.Export_Default_Declaration) {
	if decl == nil {
		return
	}
	ctx.has_module_syntax = true
	if ctx.is_svelte_instance {
		return
	}
	is_pub := _has_jsdoc_tag(ctx.text, decl.span.start, "@public")
	is_alias := _has_jsdoc_tag(ctx.text, decl.span.start, "@alias")
	local_name := ""
	exp_span := decl.span
	is_t := false

	switch d in decl.declaration {
	case ^ast.Function_Node:
		if d != nil && d.name != nil {
			local_name = d.name.name
			exp_span = d.name.span
		}
	case ^ast.Class_Node:
		if d != nil {
			if d.name != nil {
				local_name = d.name.name
				exp_span = d.name.span
			}
			is_t = .Declare in d.flags
		}
	case ^ast.Ts_Interface_Declaration:
		if d != nil && d.name != nil {
			local_name = d.name.name
			exp_span = d.name.span
		}
		is_t = true
	case ast.Expr:
		if ident, ok := d.(^ast.Ident_Ref); ok && ident != nil {
			local_name = ident.name
			exp_span = ident.span
			if ns_idx, is_ns := ctx.ns_import_map[local_name]; is_ns {
				ctx.imports[ns_idx].ns_escaped = true
			}
			if (local_name in ctx.local_type_decls) && !(local_name in ctx.local_value_decls) {
				is_t = true
			}
		}
	}

	_record_local_export(ctx, "default", local_name, exp_span, is_t, is_pub, is_alias, true)
}

@(private = "file")
_extract_export_all_decl :: proc(ctx: ^_Extract_Ctx, decl: ^ast.Export_All_Declaration) {
	if decl == nil || decl.source == nil {
		return
	}
	ctx.has_module_syntax = true
	spec_str := string(decl.source.value)
	spec_span := decl.source.span
	decl_is_type := decl.export_kind == .Type

	if decl.exported != nil {
		exp_name, _ := _module_export_name_str(decl.exported)
		_, _ = append(&ctx.imports, Import_Ref{
			specifier     = spec_str,
			imported_name = "*",
			local_name    = exp_name,
			span          = spec_span,
			kind          = .Re_Export_Namespace,
			is_type       = decl_is_type,
		})
	} else {
		_, _ = append(&ctx.imports, Import_Ref{
			specifier     = spec_str,
			imported_name = "*",
			span          = spec_span,
			kind          = .Re_Export_Star,
			is_type       = decl_is_type,
		})
	}
}

@(private = "file")
_extract_ts_import_equals :: proc(ctx: ^_Extract_Ctx, decl: ^ast.Ts_Import_Equals_Declaration) {
	if decl == nil {
		return
	}
	ext, ok := decl.module_reference.(^ast.Ts_External_Module_Reference)
	if !ok || ext == nil || ext.expression == nil {
		return
	}
	ctx.has_module_syntax = true
	loc := decl.name.name if decl.name != nil else ""
	_, _ = append(&ctx.imports, Import_Ref{
		specifier     = string(ext.expression.value),
		imported_name = "*",
		local_name    = loc,
		span          = ext.expression.span,
		kind          = .Ts_Import_Equals,
		is_type       = decl.import_kind == .Type,
	})
}

@(private = "file")
_record_local_export :: proc(
	ctx: ^_Extract_Ctx,
	export_name: string,
	local_name: string,
	span: sp.Span,
	is_type: bool,
	is_public: bool,
	is_alias: bool,
	from_spec: bool,
) {
	// Duplicate export detection (X17007):
	// Same local identifier exported multiple times from the same module (e.g.
	// `export const foo = 1; export default foo;` or `export { foo, foo as bar };`),
	// while permitting:
	// - TypeScript value+type declaration merging (`export type Foo = ...; export const Foo = ...;`
	//   and `export type { Foo }; export { Foo };`),
	// - TypeScript function overloads / interface / namespace merging,
	// - Explicit `/** @alias */` JSDoc annotation.
	if len(local_name) > 0 {
		if prev, exists := ctx.seen_local_exps[local_name]; exists {
			is_value_type_merge := prev.export_name == export_name && prev.is_type != is_type
			if is_value_type_merge {
				// Value + type declaration merge -> keep single non-type export entry.
				for &e in ctx.exports {
					if e.export_name == export_name {
						e.is_type = false
						if is_public {
							e.is_public = true
						}
						return
					}
				}
				return
			}
			is_dup := prev.export_name != export_name || (from_spec && prev.from_spec)
			if is_dup {
				if !is_alias {
					_, _ = append(&ctx.dups, Duplicate_Export_Info{
						local_name        = local_name,
						first_export_name = prev.export_name,
						dup_export_name   = export_name,
						first_span        = prev.span,
						dup_span          = span,
					})
				}
			} else {
				// Same-name overload / interface merge: don't append duplicate export entry.
				if is_public {
					for &e in ctx.exports {
						if e.export_name == export_name {
							e.is_public = true
							break
						}
					}
				}
				return
			}
		} else {
			ctx.seen_local_exps[local_name] = _First_Export{
				export_name = export_name,
				span        = span,
				from_spec   = from_spec,
				is_type     = is_type,
			}
		}
	}

	_, _ = append(&ctx.exports, Export_Decl{
		export_name = export_name,
		local_name  = local_name,
		span        = span,
		is_type     = is_type,
		is_public   = is_public,
	})
}

// =============================================================================
// AST Walk: Dynamic Imports, require(), import.meta.glob(), Ts_Import_Type & Namespace Usage
// =============================================================================

@(private = "file", require_results)
_js_ref_kind_filter :: proc "contextless" (ctx: ^_Extract_Ctx) -> ast.Ast_Kind_Set {
	filter := ast.Ast_Kind_Set{.Import_Expr, .Call_Expr, .Ts_Import_Type}
	if len(ctx.ns_import_map) > 0 {
		filter += {.Ident_Ref}
	}
	if ctx.is_astro_file {
		filter += {.Host_Expr}
	}
	return filter
}

@(private = "file")
_walk_js_program_refs :: proc(ctx: ^_Extract_Ctx, prog: ^ast.Program) {
	if prog == nil {
		return
	}

	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, arena.allocator(ctx.scratch), ctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := ast.Visitor{
		kind_filter = _js_ref_kind_filter(ctx),
		enter_node  = _js_ref_enter,
	}
	ast.walk_program(prog, &v, &wctx)
}

@(private = "file")
_walk_js_expr_refs :: proc(ctx: ^_Extract_Ctx, expr: ast.Expr) {
	if expr == nil {
		return
	}

	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, arena.allocator(ctx.scratch), ctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := ast.Visitor{
		kind_filter = _js_ref_kind_filter(ctx),
		enter_node  = _js_ref_enter,
	}
	ast.walk_expr(expr, &v, &wctx)
}

@(private = "file")
_walk_js_node_refs :: proc(ctx: ^_Extract_Ctx, node: ast.Ast_Node) {
	if node == nil {
		return
	}

	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, arena.allocator(ctx.scratch), ctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := ast.Visitor{
		kind_filter = _js_ref_kind_filter(ctx),
		enter_node  = _js_ref_enter,
	}
	ast.walk_node(node, &v, &wctx)
}

@(private = "file")
_js_ref_enter :: proc(wctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
	ctx := (^_Extract_Ctx)(wctx.user_data)

	#partial switch n in node {
	case ^ast.Import_Expr:
		if n != nil {
			if spec_val, spec_span, ok := _static_string_expr(n.source); ok {
				_, _ = append(&ctx.imports, Import_Ref{
					specifier     = spec_val,
					imported_name = "*",
					span          = spec_span,
					kind          = .Dynamic,
				})
			}
		}

	case ^ast.Call_Expr:
		if n != nil {
			_check_special_call(ctx, n)
		}

	case ^ast.Ts_Import_Type:
		if n != nil && n.source != nil {
			imp_name, has_name := _ts_import_type_root_name(n.qualifier)
			if has_name {
				_, _ = append(&ctx.imports, Import_Ref{
					specifier     = string(n.source.value),
					imported_name = imp_name,
					span          = n.source.span,
					kind          = .Named,
					is_type       = true,
				})
			} else {
				_, _ = append(&ctx.imports, Import_Ref{
					specifier     = string(n.source.value),
					imported_name = "*",
					span          = n.source.span,
					kind          = .Dynamic,
					is_type       = true,
				})
			}
		}

	case ^ast.Ident_Ref:
		if n != nil && len(ctx.ns_import_map) > 0 {
			if ns_idx, is_ns := ctx.ns_import_map[n.name]; is_ns {
				_classify_ns_ident_usage(ctx, wctx, n, ns_idx)
			}
		}

	case ^ast.Host_Expr:
		if n != nil && ctx.is_astro_file {
			if child, ok := astro.host_expr_to_node(n); ok {
				_walk_astro_node(ctx, child, ctx.astro_depth + 1)
			}
		}
	}

	return .Continue
}

@(private = "file")
_check_special_call :: proc(ctx: ^_Extract_Ctx, call: ^ast.Call_Expr) {
	if len(call.arguments) == 0 {
		return
	}

	// `require("...")` / ``require(`...`)``
	if id, is_id := call.callee.(^ast.Ident_Ref); is_id && id != nil && id.name == "require" {
		if spec_val, spec_span, ok := _static_string_expr(call.arguments[0]); ok {
			_, _ = append(&ctx.imports, Import_Ref{
				specifier     = spec_val,
				imported_name = "*",
				span          = spec_span,
				kind          = .Dynamic,
			})
		}
		return
	}

	// `require.resolve("...")` or `import.meta.glob("..." | ["..."])`
	if mem, is_mem := call.callee.(^ast.Static_Member_Expr); is_mem && mem != nil {
		if id, is_id := mem.object.(^ast.Ident_Ref); is_id && id != nil && id.name == "require" && mem.property.name == "resolve" {
			if spec_val, spec_span, ok := _static_string_expr(call.arguments[0]); ok {
				_, _ = append(&ctx.imports, Import_Ref{
					specifier     = spec_val,
					imported_name = "*",
					span          = spec_span,
					kind          = .Side_Effect,
				})
			}
			return
		}
		if _, is_meta := mem.object.(^ast.Import_Meta); is_meta && (mem.property.name == "glob" || mem.property.name == "globEager") {
			arg0 := call.arguments[0]
			if spec_val, spec_span, ok := _static_string_expr(arg0); ok {
				if len(spec_val) > 0 && spec_val[0] != '!' {
					if pos_slice, perr := arena.alloc_slice(ctx.scratch, string, 1); perr == nil {
						pos_slice[0] = spec_val
						_, _ = append(&ctx.glob_calls, Glob_Import_Call{
							positives = pos_slice,
							span      = spec_span,
						})
					}
				}
			} else if arr, is_arr := arg0.(^ast.Array_Expr); is_arr && arr != nil {
				scratch_alloc := arena.allocator(ctx.scratch)
				pos := make([dynamic]string, 0, len(arr.elements), scratch_alloc)
				neg := make([dynamic]string, 0, 2, scratch_alloc)
				for elem in arr.elements {
					if spec_val2, _, ok2 := _static_string_expr(elem); ok2 && len(spec_val2) > 0 {
						if spec_val2[0] == '!' {
							if len(spec_val2) > 1 {
								_, _ = append(&neg, spec_val2[1:])
							}
						} else {
							_, _ = append(&pos, spec_val2)
						}
					}
				}
				if len(pos) > 0 {
					_, _ = append(&ctx.glob_calls, Glob_Import_Call{
						positives = pos[:],
						negatives = neg[:],
						span      = arr.span,
					})
				}
			}
		}
	}
}

@(private = "file", require_results)
_static_string_expr :: proc "contextless" (node: $T) -> (string, sp.Span, bool) {
	if lit, is_str := node.(^ast.String_Literal); is_str && lit != nil {
		return string(lit.value), lit.span, true
	}
	if tl, is_tl := node.(^ast.Template_Literal); is_tl && tl != nil {
		if len(tl.expressions) == 0 && len(tl.quasis) == 1 && (.Cooked_Invalid not_in tl.quasis[0].flags) {
			return string(tl.quasis[0].cooked), tl.span, true
		}
	}
	return "", sp.SPAN_NONE, false
}

@(private = "file")
_classify_ns_ident_usage :: proc(
	ctx: ^_Extract_Ctx,
	wctx: ^ast.Walk_Ctx,
	ident: ^ast.Ident_Ref,
	ns_idx: int,
) {
	if ctx.imports[ns_idx].ns_escaped {
		return
	}
	parent, has_parent := ast.walk_ctx_parent(wctx)
	if !has_parent {
		ctx.imports[ns_idx].ns_escaped = true
		return
	}

	#partial switch p in parent {
	case ^ast.Static_Member_Expr:
		if p != nil {
			if obj_id, ok := p.object.(^ast.Ident_Ref); ok && obj_id == ident {
				_record_ns_member(ctx, ns_idx, p.property.name)
				return
			}
		}
	case ^ast.Computed_Member_Expr:
		if p != nil {
			if obj_id, ok := p.object.(^ast.Ident_Ref); ok && obj_id == ident {
				if lit, is_str := p.expression.(^ast.String_Literal); is_str && lit != nil {
					_record_ns_member(ctx, ns_idx, string(lit.value))
					return
				}
				// Dynamic key `ns[k]` -> namespace escapes.
				ctx.imports[ns_idx].ns_escaped = true
				return
			}
		}
	case ^ast.Ts_Qualified_Name:
		if p != nil && p.right != nil {
			if left_id, ok := p.left.(^ast.Ident_Ref); ok && left_id == ident {
				_record_ns_member(ctx, ns_idx, p.right.name)
				return
			}
		}
	case ^ast.Jsx_Member_Expression:
		if p != nil {
			if obj_id, ok := p.object.(^ast.Ident_Ref); ok && obj_id == ident {
				_record_ns_member(ctx, ns_idx, p.property.name)
				return
			}
		}
	case ^ast.Variable_Declarator:
		// `const { a, b } = ns;`
		if p != nil {
			if init_id, ok := p.init.(^ast.Ident_Ref); ok && init_id == ident {
				if obj_pat, is_obj := p.binding.(^ast.Object_Pattern); is_obj && obj_pat != nil {
					if obj_pat.rest != nil {
						ctx.imports[ns_idx].ns_escaped = true
						return
					}
					for &prop in obj_pat.properties {
						if prop.computed {
							ctx.imports[ns_idx].ns_escaped = true
							return
						}
						if prop.key == nil {
							_record_ns_member(ctx, ns_idx, prop.ident_key.name)
						} else if lit, is_str := prop.key.(^ast.String_Literal); is_str && lit != nil {
							_record_ns_member(ctx, ns_idx, string(lit.value))
						} else if k_id, is_kid := prop.key.(^ast.Ident_Name); is_kid && k_id != nil {
							_record_ns_member(ctx, ns_idx, k_id.name)
						} else {
							ctx.imports[ns_idx].ns_escaped = true
							return
						}
					}
					return
				}
			}
		}
	case ^ast.Import_Specifier, ^ast.Import_Namespace_Specifier, ^ast.Import_Default_Specifier:
		return
	}

	// Any other use (`console.log(ns)`, `{ ...ns }`, `Object.keys(ns)`, `fn(ns)`, `return ns`) escapes.
	ctx.imports[ns_idx].ns_escaped = true
}

@(private = "file")
_record_ns_member :: proc(ctx: ^_Extract_Ctx, ns_idx: int, member_name: string) {
	if len(member_name) == 0 {
		return
	}
	_, list_ptr, just_inserted, _ := map_entry(&ctx.ns_members_map, ns_idx)
	if list_ptr == nil {
		return
	}
	if just_inserted {
		list_ptr^ = make([dynamic]string, 0, 4, arena.allocator(ctx.scratch))
	}
	for existing in list_ptr^ {
		if existing == member_name {
			return
		}
	}
	_, _ = append(list_ptr, member_name)
}

// =============================================================================
// Svelte 5 Extraction
// =============================================================================

@(private = "file")
_extract_from_svelte_doc :: proc(ctx: ^_Extract_Ctx, doc: ^svelte.Document) {
	if doc == nil {
		return
	}

	// 1. Module script exports ARE external module exports.
	if doc.module_script != nil && doc.module_script.parse.program != nil {
		ctx.is_svelte_instance = false
		_extract_from_js_program(ctx, doc.module_script.parse.program)
	}

	// 2. Instance script exports (`export let prop`) are component props, NOT module exports.
	if doc.instance_script != nil && doc.instance_script.parse.program != nil {
		ctx.is_svelte_instance = true
		_extract_from_js_program(ctx, doc.instance_script.parse.program)
		ctx.is_svelte_instance = false
	}

	for s in doc.extra_scripts {
		if s != nil && s.parse.program != nil {
			ctx.is_svelte_instance = s.script_context == .Instance
			_extract_from_js_program(ctx, s.parse.program)
			ctx.is_svelte_instance = false
		}
	}

	// 3. Embedded `<style>` `@import` statements.
	if doc.style != nil && doc.style.parse.sheet != nil {
		_extract_from_css_sheet(ctx, doc.style.parse.sheet)
	}
	for st in doc.extra_styles {
		if st != nil && st.parse.sheet != nil {
			_extract_from_css_sheet(ctx, st.parse.sheet)
		}
	}

	// 4. Walk Svelte template for `<Comp />` / `<ns.Comp />` and template expression namespace usages.
	v := svelte.Visitor{
		user_data = ctx,
		enter     = _svelte_template_enter,
	}
	svelte.walk_document(doc, &v)
}

@(private = "file")
_svelte_template_enter :: proc(v: ^svelte.Visitor, node: svelte.Node, depth: u32) -> svelte.Walk_Action {
	_ = depth
	ctx := (^_Extract_Ctx)(v.user_data)

	#partial switch n in node {
	case ^svelte.Component:
		if n != nil {
			if n.is_member_expr && len(n.name_parts) >= 2 {
				if ns_idx, is_ns := ctx.ns_import_map[n.name_parts[0]]; is_ns {
					_record_ns_member(ctx, ns_idx, n.name_parts[1])
				}
			}
			_scan_svelte_attrs(ctx, n.attrs)
		}
	case ^svelte.Element:
		if n != nil {
			_scan_svelte_attrs(ctx, n.attrs)
		}
	case ^svelte.Svelte_Element:
		if n != nil {
			_scan_svelte_attrs(ctx, n.attrs)
			_walk_js_expr_refs(ctx, n.tag_expr)
		}
	case ^svelte.Expression_Tag:
		if n != nil {
			_walk_js_expr_refs(ctx, n.expr)
		}
	case ^svelte.Html_Tag:
		if n != nil {
			_walk_js_expr_refs(ctx, n.expr)
		}
	case ^svelte.Render_Tag:
		if n != nil {
			_walk_js_expr_refs(ctx, n.expr)
		}
	case ^svelte.Attach_Tag:
		if n != nil {
			_walk_js_expr_refs(ctx, n.expr)
		}
	case ^svelte.If_Block:
		if n != nil {
			_walk_js_expr_refs(ctx, n.test)
		}
	case ^svelte.Each_Block:
		if n != nil {
			_walk_js_expr_refs(ctx, n.expr)
			_walk_js_expr_refs(ctx, n.key_expr)
		}
	case ^svelte.Await_Block:
		if n != nil {
			_walk_js_expr_refs(ctx, n.expr)
		}
	case ^svelte.Key_Block:
		if n != nil {
			_walk_js_expr_refs(ctx, n.expr)
		}
	case ^svelte.Const_Tag:
		if n != nil && n.decl != nil {
			_walk_js_node_refs(ctx, n.decl)
		}
	case ^svelte.Let_Tag:
		if n != nil && n.decl != nil {
			_walk_js_node_refs(ctx, n.decl)
		}
	case ^svelte.Slot_Element:
		if n != nil {
			_scan_svelte_attrs(ctx, n.attrs)
		}
	case ^svelte.Snippet_Block:
		if n != nil && n.params != nil {
			_walk_js_node_refs(ctx, n.params)
		}
	}
	return .Continue
}

@(private = "file")
_scan_svelte_attrs :: proc(ctx: ^_Extract_Ctx, attrs: []svelte.Attr_Item) {
	for item in attrs {
		switch a in item {
		case ^svelte.Attribute:
			if a != nil {
				for part in a.parts {
					if et, ok := part.(^svelte.Expression_Tag); ok && et != nil {
						_walk_js_expr_refs(ctx, et.expr)
					}
				}
			}
		case ^svelte.Directive:
			if a != nil {
				_walk_js_expr_refs(ctx, a.expr)
				for part in a.parts {
					if et, ok := part.(^svelte.Expression_Tag); ok && et != nil {
						_walk_js_expr_refs(ctx, et.expr)
					}
				}
			}
		case ^svelte.Spread_Attr:
			if a != nil {
				_walk_js_expr_refs(ctx, a.expr)
			}
		case ^svelte.Attach_Tag:
			// Visited directly by `svelte.walk_document` via `_svelte_template_enter`.
		}
	}
}

// =============================================================================
// Astro Extraction
// =============================================================================

@(private = "file")
_extract_from_astro_doc :: proc(ctx: ^_Extract_Ctx, doc: ^astro.Document) {
	if doc == nil {
		return
	}

	// 1. Frontmatter TypeScript (`--- ... ---`).
	if doc.frontmatter != nil && doc.frontmatter.program != nil {
		_extract_from_js_program(ctx, doc.frontmatter.program)
	}

	// 2. `<script>` tags (both `<script src="...">` and inline module script bodies).
	for s in doc.scripts {
		if s == nil {
			continue
		}
		if len(s.src_static) > 0 {
			src_span := s.open_span
			if attr, ok := astro.attr_get(s.attrs, "src"); ok && attr != nil && attr.value_span != sp.SPAN_NONE {
				src_span = attr.value_span
			}
			_, _ = append(&ctx.imports, Import_Ref{
				specifier = s.src_static,
				span      = src_span,
				kind      = .Side_Effect,
			})
		}
		if s.program != nil {
			_extract_from_js_program(ctx, s.program)
		}
	}

	// 3. Embedded `<style>` `@import` statements.
	for st in doc.styles {
		if st != nil && st.stylesheet != nil {
			_extract_from_css_sheet(ctx, st.stylesheet)
		}
	}

	// 4. Walk Astro template for `<Comp />`, `<ns.Comp />`, and `{expr}` (including nested `Host_Expr` markup).
	_walk_astro_node(ctx, doc, 0)
}

@(private = "file")
_walk_astro_slice :: proc(ctx: ^_Extract_Ctx, nodes: []astro.Node, depth: u32) {
	for child in nodes {
		_walk_astro_node(ctx, child, depth)
	}
}

@(private = "file")
_walk_astro_node :: proc(ctx: ^_Extract_Ctx, node: astro.Node, depth: u32) {
	if node == nil || depth > astro.MAX_HARD_DEPTH {
		return
	}
	save_depth := ctx.astro_depth
	ctx.astro_depth = depth
	defer ctx.astro_depth = save_depth

	#partial switch n in node {
	case ^astro.Document:
		if n != nil {
			_walk_astro_slice(ctx, n.children, depth + 1)
		}
	case ^astro.Component:
		if n != nil {
			if n.is_member_expr {
				if root, member, ok := _split_first_dot(n.name); ok {
					if ns_idx, is_ns := ctx.ns_import_map[root]; is_ns {
						_record_ns_member(ctx, ns_idx, member)
					}
				}
			}
			_scan_astro_attrs(ctx, n.attrs)
			_walk_astro_slice(ctx, n.children, depth + 1)
		}
	case ^astro.Element:
		if n != nil {
			_scan_astro_attrs(ctx, n.attrs)
			_walk_astro_slice(ctx, n.children, depth + 1)
		}
	case ^astro.Fragment:
		if n != nil {
			_walk_astro_slice(ctx, n.children, depth + 1)
		}
	case ^astro.Slot:
		if n != nil {
			_scan_astro_attrs(ctx, n.attrs)
			_walk_astro_slice(ctx, n.children, depth + 1)
		}
	case ^astro.Script_Block:
		if n != nil {
			_scan_astro_attrs(ctx, n.attrs)
		}
	case ^astro.Style_Block:
		if n != nil {
			_scan_astro_attrs(ctx, n.attrs)
		}
	case ^astro.Expression:
		if n != nil {
			if len(n.implicit_children) > 0 {
				_walk_astro_slice(ctx, n.implicit_children, depth + 1)
			}
			if n.expr != nil {
				_walk_js_expr_refs(ctx, n.expr)
			}
		}
	}
}

@(private = "file")
_scan_astro_attrs :: proc(ctx: ^_Extract_Ctx, attrs: []astro.Attr_Item) {
	for item in attrs {
		switch a in item {
		case ^astro.Attribute:
			if a != nil && a.expr != nil {
				_walk_js_expr_refs(ctx, a.expr)
			}
		case ^astro.Directive:
			if a != nil && a.expr != nil {
				_walk_js_expr_refs(ctx, a.expr)
			}
		case ^astro.Spread_Attribute:
			if a != nil && a.expr != nil {
				_walk_js_expr_refs(ctx, a.expr)
			}
		case ^astro.Shorthand_Attribute:
			if a != nil && a.expr != nil {
				_walk_js_expr_refs(ctx, a.expr)
			}
		case ^astro.Tag_Comment:
		}
	}
}

// =============================================================================
// CSS Extraction (`@import "..."` / `@import url(...)`)
// =============================================================================

@(private = "file")
_extract_from_css_sheet :: proc(ctx: ^_Extract_Ctx, sheet: ^css_ast.Stylesheet) {
	if sheet == nil {
		return
	}
	for item in sheet.items {
		if imp, ok := item.(^css_ast.Import_Rule); ok && imp != nil && len(imp.url) > 0 {
			_, _ = append(&ctx.imports, Import_Ref{
				specifier = imp.url,
				span      = imp.url_span if imp.url_span != sp.SPAN_NONE else imp.span,
				kind      = .Side_Effect,
			})
		}
	}
}

// =============================================================================
// Small Utility Helpers
// =============================================================================

// Check whether a `/** ... <tag> ... */` JSDoc comment immediately precedes byte offset `pos`.
@(private = "file", require_results)
_has_jsdoc_tag :: proc "contextless" (text: string, pos: u32, tag: string) -> bool {
	if int(pos) <= 0 || int(pos) > len(text) {
		return false
	}
	cur := int(pos)
	for _ in 0 ..< 8 {
		// Skip whitespace backward.
		for cur > 0 && (text[cur - 1] == ' ' || text[cur - 1] == '\t' || text[cur - 1] == '\r' || text[cur - 1] == '\n') {
			cur -= 1
		}
		if cur < 4 {
			return false
		}
		// Check for closing `*/` of a block comment.
		if text[cur - 2] == '*' && text[cur - 1] == '/' {
			end := cur - 2
			start := end - 2
			found := false
			for start >= 0 {
				if text[start] == '/' && start + 1 < end && text[start + 1] == '*' {
					found = true
					break
				}
				start -= 1
			}
			if !found {
				return false
			}
			body := text[start + 2:end]
			if _contains_jsdoc_tag(body, tag) {
				return true
			}
			cur = start
			continue
		}
		// Skip immediately preceding `// ...` line comment and keep checking above it.
		line_start := cur
		for line_start > 0 && text[line_start - 1] != '\n' {
			line_start -= 1
		}
		trim := line_start
		for trim < cur && (text[trim] == ' ' || text[trim] == '\t') {
			trim += 1
		}
		if trim + 1 < cur && text[trim] == '/' && text[trim + 1] == '/' {
			cur = line_start
			continue
		}
		break
	}
	return false
}

@(private = "file", require_results)
_contains_jsdoc_tag :: proc "contextless" (body: string, tag: string) -> bool {
	if len(body) < len(tag) {
		return false
	}
	limit := len(body) - len(tag)
	for i in 0 ..= limit {
		if body[i:i + len(tag)] != tag {
			continue
		}
		// Ensure word boundary before `@` (whitespace, `*`, or start) and after tag.
		if i > 0 {
			prev := body[i - 1]
			if (prev >= 'a' && prev <= 'z') || (prev >= 'A' && prev <= 'Z') || (prev >= '0' && prev <= '9') || prev == '_' {
				continue
			}
		}
		after := i + len(tag)
		if after < len(body) {
			next := body[after]
			if (next >= 'a' && next <= 'z') || (next >= 'A' && next <= 'Z') || (next >= '0' && next <= '9') || next == '_' || next == '-' {
				continue
			}
		}
		return true
	}
	return false
}

@(private = "file", require_results)
_module_export_name_str :: proc "contextless" (name: ast.Module_Export_Name) -> (string, sp.Span) {
	switch n in name {
	case ^ast.Ident_Name:
		if n != nil {
			return n.name, n.span
		}
	case ^ast.Ident_Ref:
		if n != nil {
			return n.name, n.span
		}
	case ^ast.String_Literal:
		if n != nil {
			return string(n.value), n.span
		}
	}
	return "", sp.SPAN_NONE
}

@(private = "file", require_results)
_ts_import_type_root_name :: proc "contextless" (q: ast.Ts_Import_Type_Qualifier) -> (string, bool) {
	cur := q
	for _ in 0 ..< 64 {
		switch n in cur {
		case ^ast.Ident_Name:
			if n != nil && len(n.name) > 0 {
				return n.name, true
			}
			return "", false
		case ^ast.Ts_Import_Type_Qualified_Name:
			if n == nil {
				return "", false
			}
			cur = n.left
		case nil:
			return "", false
		}
	}
	return "", false
}

@(private = "file", require_results)
_split_first_dot :: proc "contextless" (s: string) -> (string, string, bool) {
	for i in 0 ..< len(s) {
		if s[i] == '.' && i > 0 && i + 1 < len(s) {
			rest := s[i + 1:]
			for j in 0 ..< len(rest) {
				if rest[j] == '.' {
					return s[:i], rest[:j], true
				}
			}
			return s[:i], rest, true
		}
	}
	return "", "", false
}

@(private = "file", require_results)
_source_descriptor_for_kind :: proc "contextless" (kind: workspace.File_Kind) -> source.Source_Descriptor {
	#partial switch kind {
	case .JS, .MJS:
		return source.descriptor_js(.Unambiguous)
	case .CJS:
		return source.descriptor_js(.CommonJS)
	case .JSX:
		return source.descriptor_jsx(.Unambiguous)
	case .TS, .MTS:
		return source.descriptor_ts(.Unambiguous)
	case .CTS:
		return source.descriptor_ts(.CommonJS)
	case .TSX:
		return source.descriptor_tsx(.Unambiguous)
	case .D_TS:
		return source.descriptor_dts(.Module)
	}
	return source.descriptor_ts(.Unambiguous)
}

@(private = "file", require_results)
_clone_str :: proc(a: ^arena.Arena, s: string) -> string {
	if len(s) == 0 {
		return ""
	}
	out, err := arena.alloc_string(a, s)
	if err != nil {
		return ""
	}
	return out
}
