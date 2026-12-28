#+vet explicit-allocators
package mimir_map

import "core:slice"
import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:complexity"
import "mimir:diag"
import "mimir:parser"
import "mimir:semantic"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"
import workspace "../workspace"

// =============================================================================
// Composable JS/TS/JSX/TSX Extractor State (Shared by Standalone JS & Svelte/Astro)
// =============================================================================

@(private = "package")
_Import_Binding_Info :: struct {
	edge_idx:      u32,
	imported_name: string, // target export name ("default", "*", or named export)
	is_namespace:  bool,
	is_type_only:  bool,
}

@(private = "package")
_JS_Extract_State :: struct {
	out_arena:       ^arena.Arena,
	scratch:         ^arena.Arena,
	sf:              ^source.Source_File,
	include_locals:  bool,
	symbols:         [dynamic]Extracted_Symbol,
	edges:           [dynamic]Extracted_Edge,
	refs:            [dynamic]Extracted_Ref,
	key_counts:      map[string]u32,
	// Name-based fallback registries shared across host regions (e.g. Svelte module -> instance -> template).
	imports_by_name: map[string]_Import_Binding_Info,
	syms_by_name:    map[string]u32,
	parse_errors:    u32,
	has_dynamic:     bool,
}

@(private = "package")
_JS_Prog_Ctx :: struct {
	st:                    ^_JS_Extract_State,
	prog:                  ^ast.Program,
	sem:                   ^semantic.Semantic,
	region:                string,
	is_svelte_instance:    bool,
	is_astro_frontmatter:  bool,
	module_sym_idx:        u32,
	// Per-program semantic Symbol_Id -> our extracted symbol index or import binding.
	sem_sym_to_idx:        map[syntax.Symbol_Id]u32,
	sem_sym_to_import:     map[syntax.Symbol_Id]_Import_Binding_Info,
	// Local symbol indices bound inside current program by name (for export { x } linking).
	local_val_sym_by_name: map[string]u32,
	local_typ_sym_by_name: map[string]u32,
	// Active parent symbol chain & enclosing callable stack during AST traversal.
	enclosing_stack:       [dynamic]u32,
	parent_name_stack:     [dynamic]string,
	func_depth:            int,
	// Node pointers whose refs were already emitted as part of a specialized parent (e.g. `ns.foo`, `new Foo`, `Call_Expr`).
	handled_idents:        map[rawptr]struct{},
	// AST node pointer -> extracted symbol index (for anonymous default exports & classes).
	node_to_sym_idx:       map[rawptr]u32,
	// Per-class member lookup (`class_sym_idx -> (member_name -> member_sym_idx)`) for exact `this.<member>` / `this.#private` refs.
	class_member_map:      map[u32]map[string]u32,
	// Enclosing class stack for `this` binding during Pass 3 (`INDEX_NONE` = non-arrow function barrier).
	this_class_stack:      [dynamic]u32,
}

// =============================================================================
// Public Language Indexer Entrypoint for JS / TS / JSX / TSX / D_TS
// =============================================================================

@(require_results)
extract_js_file :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	abs_path: string,
	rel_path: string,
	text: string,
	kind: workspace.File_Kind,
	include_locals: bool,
) -> Extracted_File {
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)

	scratch_alloc := arena.allocator(scratch)

	desc := _source_descriptor_for_kind(kind)
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, abs_path, text, desc)
	if sf_err != nil {
		return _make_empty_extracted_file(out_arena, abs_path, rel_path, text, kind, 1)
	}
	_ = source.line_index_ensure(&sf, scratch_alloc)

	st := _js_state_init(out_arena, scratch, &sf, include_locals)

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, diag.Bag_Options{}, scratch_alloc)

	pres := parser.parse(scratch, &sf, &bag, parser.Parse_Options{
		recovery_mode      = .Sync_Statements,
		attach_comments    = true,
		skip_module_record = true,
	})
	if pres.has_errors {
		err_cnt := u32(0)
		for d in bag.items {
			if d.severity == .Error {
				err_cnt += 1
			}
		}
		st.parse_errors += max(err_cnt, 1)
	}

	if pres.program != nil {
		_js_extract_program_into(&st, &sf, pres.program, "js", false, false, INDEX_NONE)
	}

	return _finalize_extracted_file(&st, abs_path, rel_path, text, kind)
}

@(private = "package", require_results)
_js_state_init :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	sf: ^source.Source_File,
	include_locals: bool,
) -> _JS_Extract_State {
	alloc := arena.allocator(scratch)
	return _JS_Extract_State{
		out_arena       = out_arena,
		scratch         = scratch,
		sf              = sf,
		include_locals  = include_locals,
		symbols         = make([dynamic]Extracted_Symbol, 0, 32, alloc),
		edges           = make([dynamic]Extracted_Edge, 0, 16, alloc),
		refs            = make([dynamic]Extracted_Ref, 0, 64, alloc),
		key_counts      = make(map[string]u32, 32, alloc),
		imports_by_name = make(map[string]_Import_Binding_Info, 16, alloc),
		syms_by_name    = make(map[string]u32, 32, alloc),
	}
}

@(private = "package", require_results)
_make_empty_extracted_file :: proc(
	out_arena: ^arena.Arena,
	abs_path: string,
	rel_path: string,
	text: string,
	kind: workspace.File_Kind,
	parse_errors: u32,
) -> Extracted_File {
	return Extracted_File{
		rel_path     = _clone_arena_str(out_arena, rel_path),
		abs_path     = _clone_arena_str(out_arena, abs_path),
		dir_path     = _clone_arena_str(out_arena, _rel_dir_of(rel_path)),
		language     = workspace.file_kind_name(kind),
		file_kind    = kind,
		line_count   = _count_lines(text),
		parse_errors = parse_errors,
	}
}

@(private = "package", require_results)
_finalize_extracted_file :: proc(
	st: ^_JS_Extract_State,
	abs_path: string,
	rel_path: string,
	text: string,
	kind: workspace.File_Kind,
) -> Extracted_File {
	ef := Extracted_File{
		rel_path           = _clone_arena_str(st.out_arena, rel_path),
		abs_path           = _clone_arena_str(st.out_arena, abs_path),
		dir_path           = _clone_arena_str(st.out_arena, _rel_dir_of(rel_path)),
		language           = workspace.file_kind_name(kind),
		file_kind          = kind,
		line_count         = _count_lines(text),
		parse_errors       = st.parse_errors,
		has_dynamic_import = st.has_dynamic,
	}

	if len(st.symbols) > 0 {
		if syms, err := arena.alloc_slice(st.out_arena, Extracted_Symbol, len(st.symbols)); err == nil {
			for s, i in st.symbols {
				c := s
				c.symbol_key = _clone_arena_str(st.out_arena, s.symbol_key)
				c.name = _clone_arena_str(st.out_arena, s.name)
				c.qualname = _clone_arena_str(st.out_arena, s.qualname)
				c.export_name = _clone_arena_str(st.out_arena, s.export_name)
				c.signature = _clone_arena_str(st.out_arena, s.signature)
				c.doc = _clone_arena_str(st.out_arena, s.doc)
				c.reexport_target_name = _clone_arena_str(st.out_arena, s.reexport_target_name)
				syms[i] = c
			}
			ef.symbols = syms
		}
	}

	if len(st.edges) > 0 {
		if edges, err := arena.alloc_slice(st.out_arena, Extracted_Edge, len(st.edges)); err == nil {
			for e, i in st.edges {
				c := e
				c.specifier = _clone_arena_str(st.out_arena, e.specifier)
				c.imported_name = _clone_arena_str(st.out_arena, e.imported_name)
				c.exported_name = _clone_arena_str(st.out_arena, e.exported_name)
				if len(e.glob_positives) > 0 {
					if ps, perr := arena.alloc_slice(st.out_arena, string, len(e.glob_positives)); perr == nil {
						for p, pi in e.glob_positives {
							ps[pi] = _clone_arena_str(st.out_arena, p)
						}
						c.glob_positives = ps
					}
				}
				if len(e.glob_negatives) > 0 {
					if ns, nerr := arena.alloc_slice(st.out_arena, string, len(e.glob_negatives)); nerr == nil {
						for n, ni in e.glob_negatives {
							ns[ni] = _clone_arena_str(st.out_arena, n)
						}
						c.glob_negatives = ns
					}
				}
				edges[i] = c
			}
			ef.edges = edges
		}
	}

	if len(st.refs) > 0 {
		if refs, err := arena.alloc_slice(st.out_arena, Extracted_Ref, len(st.refs)); err == nil {
			for r, i in st.refs {
				c := r
				c.target_name = _clone_arena_str(st.out_arena, r.target_name)
				refs[i] = c
			}
			ef.refs = refs
		}
	}

	ef.export_hash = _compute_export_hash(st.scratch, ef.symbols, ef.edges)
	return ef
}

// =============================================================================
// Composable Program Extractor (Called for Standalone JS/TS & Embedded Scripts)
// =============================================================================

@(private = "package")
_js_extract_program_into :: proc(
	st: ^_JS_Extract_State,
	sf: ^source.Source_File,
	prog: ^ast.Program,
	region: string,
	is_svelte_instance: bool,
	is_astro_frontmatter: bool,
	default_owner_sym_idx: u32,
) {
	if prog == nil {
		return
	}
	scratch_alloc := arena.allocator(st.scratch)

	sem_res := semantic.analyze(st.scratch, prog, nil, semantic.Semantic_Options{
		skip_syntax_checks = true,
		build_nodes        = true,
	})

	owner_idx := default_owner_sym_idx
	if owner_idx == INDEX_NONE {
		// Emit synthetic `<module>` symbol for top-level refs (Red-Team B4).
		sl, sc, el, ec := _span_to_1based(sf, prog.span)
		owner_idx = _emit_symbol(st, region, "module", "", "<module>", "<module>", Extracted_Symbol{
			name       = "<module>",
			qualname   = "<module>",
			kind       = .Module,
			visibility = .Internal,
			ns         = .Value,
			parent_idx = INDEX_NONE,
			start_line = sl,
			start_col  = sc,
			end_line   = el,
			end_col    = ec,
			byte_start = prog.span.start,
			byte_end   = prog.span.end,
		})
	}

	pctx := _JS_Prog_Ctx{
		st                    = st,
		prog                  = prog,
		sem                   = &sem_res.semantic,
		region                = region,
		is_svelte_instance    = is_svelte_instance,
		is_astro_frontmatter  = is_astro_frontmatter,
		module_sym_idx        = owner_idx,
		sem_sym_to_idx        = make(map[syntax.Symbol_Id]u32, 32, scratch_alloc),
		sem_sym_to_import     = make(map[syntax.Symbol_Id]_Import_Binding_Info, 16, scratch_alloc),
		local_val_sym_by_name = make(map[string]u32, 32, scratch_alloc),
		local_typ_sym_by_name = make(map[string]u32, 16, scratch_alloc),
		enclosing_stack       = make([dynamic]u32, 0, 16, scratch_alloc),
		parent_name_stack     = make([dynamic]string, 0, 16, scratch_alloc),
		handled_idents        = make(map[rawptr]struct{}, 64, scratch_alloc),
		node_to_sym_idx       = make(map[rawptr]u32, 16, scratch_alloc),
		class_member_map      = make(map[u32]map[string]u32, 8, scratch_alloc),
		this_class_stack      = make([dynamic]u32, 0, 8, scratch_alloc),
	}
	_, _ = append(&pctx.enclosing_stack, owner_idx)

	// Pass 1: Extract imports, re-export edges, and all symbols (top-level + nested callables/classes).
	for stmt in prog.body {
		_extract_stmt_symbols(&pctx, stmt, false, false, false, nil)
	}

	// Pass 2: Handle `export { a, b as c }` and `export default ident` after all local symbols are registered.
	for stmt in prog.body {
		#partial switch s in stmt {
		case ^ast.Export_Named_Declaration:
			if s != nil {
				_extract_export_named_symbols(&pctx, s)
			}
		case ^ast.Export_Default_Declaration:
			if s != nil {
				_extract_export_default_ident(&pctx, s)
			}
		}
	}

	// Pass 3: Walk AST to extract dynamic imports, `require`, `import.meta.glob`,
	// namespace destructurings (`const { foo } = ns`), and all semantic + heuristic refs.
	for stmt in prog.body {
		_walk_stmt_refs(&pctx, stmt)
	}
}

// =============================================================================
// Pass 1: Symbol & Static Edge Extraction
// =============================================================================

@(private = "file")
_extract_stmt_symbols :: proc(
	ctx: ^_JS_Prog_Ctx,
	stmt: ast.Stmt,
	is_exported: bool,
	is_default: bool,
	export_is_type: bool,
	outer_doc_node: rawptr,
) {
	if stmt == nil {
		return
	}

	#partial switch s in stmt {
	case ^ast.Import_Declaration:
		_extract_import_edges(ctx, s)

	case ^ast.Ts_Import_Equals_Declaration:
		_extract_ts_import_equals_edge(ctx, s)

	case ^ast.Export_From_Declaration:
		_extract_export_from_edges(ctx, s)

	case ^ast.Export_All_Declaration:
		_extract_export_all_edge(ctx, s)

	case ^ast.Export_Declaration:
		if s != nil {
			exp_type := s.export_kind == .Type
			// In Svelte instance `<script>`, `export let prop` is a component prop, NOT an ES export.
			treat_as_export := !ctx.is_svelte_instance
			_extract_decl_symbols(ctx, s.declaration, treat_as_export, false, exp_type, rawptr(s), ctx.is_svelte_instance)
		}

	case ^ast.Export_Default_Declaration:
		if s != nil {
			_extract_export_default_symbol(ctx, s)
		}

	case ^ast.Function_Node:
		_extract_function_symbol(ctx, s, is_exported, is_default, export_is_type, outer_doc_node)

	case ^ast.Class_Node:
		_extract_class_symbol(ctx, s, is_exported, is_default, export_is_type, outer_doc_node)

	case ^ast.Variable_Declaration:
		_extract_var_decl_symbols(ctx, s, is_exported, export_is_type, outer_doc_node, false)

	case ^ast.Ts_Interface_Declaration:
		_extract_interface_symbol(ctx, s, is_exported, is_default, outer_doc_node)

	case ^ast.Ts_Type_Alias_Declaration:
		_extract_type_alias_symbol(ctx, s, is_exported, outer_doc_node)

	case ^ast.Ts_Enum_Declaration:
		_extract_enum_symbol(ctx, s, is_exported, outer_doc_node)

	case ^ast.Ts_Module_Declaration:
		_extract_namespace_symbol(ctx, s, is_exported, outer_doc_node)

	case ^ast.Block_Stmt:
		if s != nil {
			for child in s.body {
				_extract_stmt_symbols(ctx, child, false, false, false, nil)
			}
		}

	case ^ast.If_Stmt:
		if s != nil {
			_extract_stmt_symbols(ctx, s.consequent, false, false, false, nil)
			_extract_stmt_symbols(ctx, s.alternate, false, false, false, nil)
		}

	case ^ast.For_Stmt:
		if s != nil {
			if vd, ok := s.init.(^ast.Variable_Declaration); ok {
				_extract_var_decl_symbols(ctx, vd, false, false, nil, false)
			}
			_extract_stmt_symbols(ctx, s.body, false, false, false, nil)
		}

	case ^ast.For_In_Stmt:
		if s != nil {
			if vd, ok := s.left.(^ast.Variable_Declaration); ok {
				_extract_var_decl_symbols(ctx, vd, false, false, nil, false)
			}
			_extract_stmt_symbols(ctx, s.body, false, false, false, nil)
		}

	case ^ast.For_Of_Stmt:
		if s != nil {
			if vd, ok := s.left.(^ast.Variable_Declaration); ok {
				_extract_var_decl_symbols(ctx, vd, false, false, nil, false)
			}
			_extract_stmt_symbols(ctx, s.body, false, false, false, nil)
		}

	case ^ast.While_Stmt:
		if s != nil {
			_extract_stmt_symbols(ctx, s.body, false, false, false, nil)
		}

	case ^ast.Do_While_Stmt:
		if s != nil {
			_extract_stmt_symbols(ctx, s.body, false, false, false, nil)
		}

	case ^ast.Try_Stmt:
		if s != nil {
			if s.block != nil {
				for child in s.block.body {
					_extract_stmt_symbols(ctx, child, false, false, false, nil)
				}
			}
			if s.handler != nil && s.handler.body != nil {
				for child in s.handler.body.body {
					_extract_stmt_symbols(ctx, child, false, false, false, nil)
				}
			}
			if s.finalizer != nil {
				for child in s.finalizer.body {
					_extract_stmt_symbols(ctx, child, false, false, false, nil)
				}
			}
		}

	case ^ast.Switch_Stmt:
		if s != nil {
			for c in s.cases {
				if c != nil {
					for child in c.consequent {
						_extract_stmt_symbols(ctx, child, false, false, false, nil)
					}
				}
			}
		}

	case ^ast.Labeled_Stmt:
		if s != nil {
			_extract_stmt_symbols(ctx, s.body, false, false, false, nil)
		}
	}
}

@(private = "file")
_extract_decl_symbols :: proc(
	ctx: ^_JS_Prog_Ctx,
	decl: ast.Decl,
	is_exported: bool,
	is_default: bool,
	export_is_type: bool,
	outer_doc_node: rawptr,
	svelte_export_let: bool,
) {
	switch d in decl {
	case ^ast.Variable_Declaration:
		_extract_var_decl_symbols(ctx, d, is_exported, export_is_type, outer_doc_node, svelte_export_let)
	case ^ast.Function_Node:
		_extract_function_symbol(ctx, d, is_exported, is_default, export_is_type, outer_doc_node)
	case ^ast.Class_Node:
		_extract_class_symbol(ctx, d, is_exported, is_default, export_is_type, outer_doc_node)
	case ^ast.Ts_Enum_Declaration:
		_extract_enum_symbol(ctx, d, is_exported, outer_doc_node)
	case ^ast.Ts_Type_Alias_Declaration:
		_extract_type_alias_symbol(ctx, d, is_exported, outer_doc_node)
	case ^ast.Ts_Interface_Declaration:
		_extract_interface_symbol(ctx, d, is_exported, is_default, outer_doc_node)
	case ^ast.Ts_Module_Declaration:
		_extract_namespace_symbol(ctx, d, is_exported, outer_doc_node)
	case ^ast.Ts_Import_Equals_Declaration:
		_extract_ts_import_equals_edge(ctx, d)
	}
}

@(private = "file")
_extract_import_edges :: proc(ctx: ^_JS_Prog_Ctx, decl: ^ast.Import_Declaration) {
	if decl == nil || decl.source == nil {
		return
	}
	spec_str := string(decl.source.value)
	sl, sc, _, _ := _span_to_1based(ctx.st.sf, decl.source.span)
	decl_type := decl.import_kind == .Type

	if len(decl.specifiers) == 0 {
		_, _ = append(&ctx.st.edges, Extracted_Edge{
			kind         = .Side_Effect,
			specifier    = spec_str,
			line         = sl,
			col          = sc,
			is_type_only = decl_type,
		})
		return
	}

	for spec in decl.specifiers {
		switch s in spec {
		case ^ast.Import_Specifier:
			if s == nil || s.local == nil {
				continue
			}
			imp_name := _module_export_name(s.imported)
			is_t := decl_type || s.import_kind == .Type
			edge_idx := u32(len(ctx.st.edges))
			_, _ = append(&ctx.st.edges, Extracted_Edge{
				kind          = .Import_Type if is_t else .Import,
				specifier     = spec_str,
				imported_name = imp_name,
				line          = sl,
				col           = sc,
				is_type_only  = is_t,
			})
			info := _Import_Binding_Info{
				edge_idx      = edge_idx,
				imported_name = imp_name,
				is_namespace  = false,
				is_type_only  = is_t,
			}
			_register_import_binding(ctx, s.local, info)

		case ^ast.Import_Default_Specifier:
			if s == nil || s.local == nil {
				continue
			}
			edge_idx := u32(len(ctx.st.edges))
			_, _ = append(&ctx.st.edges, Extracted_Edge{
				kind          = .Import_Type if decl_type else .Import,
				specifier     = spec_str,
				imported_name = "default",
				line          = sl,
				col           = sc,
				is_type_only  = decl_type,
			})
			info := _Import_Binding_Info{
				edge_idx      = edge_idx,
				imported_name = "default",
				is_namespace  = false,
				is_type_only  = decl_type,
			}
			_register_import_binding(ctx, s.local, info)

		case ^ast.Import_Namespace_Specifier:
			if s == nil || s.local == nil {
				continue
			}
			edge_idx := u32(len(ctx.st.edges))
			_, _ = append(&ctx.st.edges, Extracted_Edge{
				kind          = .Import_Type if decl_type else .Import,
				specifier     = spec_str,
				imported_name = "*",
				line          = sl,
				col           = sc,
				is_type_only  = decl_type,
			})
			info := _Import_Binding_Info{
				edge_idx      = edge_idx,
				imported_name = "*",
				is_namespace  = true,
				is_type_only  = decl_type,
			}
			_register_import_binding(ctx, s.local, info)
		}
	}
}

@(private = "file")
_extract_ts_import_equals_edge :: proc(ctx: ^_JS_Prog_Ctx, decl: ^ast.Ts_Import_Equals_Declaration) {
	if decl == nil {
		return
	}
	ext, ok := decl.module_reference.(^ast.Ts_External_Module_Reference)
	if !ok || ext == nil || ext.expression == nil {
		return
	}
	sl, sc, _, _ := _span_to_1based(ctx.st.sf, ext.expression.span)
	is_t := decl.import_kind == .Type
	edge_idx := u32(len(ctx.st.edges))
	_, _ = append(&ctx.st.edges, Extracted_Edge{
		kind          = .Import_Type if is_t else .Import,
		specifier     = string(ext.expression.value),
		imported_name = "*",
		line          = sl,
		col           = sc,
		is_type_only  = is_t,
	})
	if decl.name != nil {
		_register_import_binding(ctx, decl.name, _Import_Binding_Info{
			edge_idx      = edge_idx,
			imported_name = "*",
			is_namespace  = true,
			is_type_only  = is_t,
		})
	}
}

@(private = "file")
_register_import_binding :: proc(ctx: ^_JS_Prog_Ctx, bi: ^ast.Binding_Ident, info: _Import_Binding_Info) {
	if bi == nil {
		return
	}
	if !syntax.symbol_id_is_none(bi.symbol_id) {
		ctx.sem_sym_to_import[bi.symbol_id] = info
	}
	if len(bi.name) > 0 {
		ctx.st.imports_by_name[bi.name] = info
	}
}

@(private = "file")
_extract_export_from_edges :: proc(ctx: ^_JS_Prog_Ctx, decl: ^ast.Export_From_Declaration) {
	if decl == nil || decl.source == nil {
		return
	}
	spec_str := string(decl.source.value)
	sl, sc, el, ec := _span_to_1based(ctx.st.sf, decl.span)
	decl_type := decl.export_kind == .Type

	if len(decl.specifiers) == 0 {
		_, _ = append(&ctx.st.edges, Extracted_Edge{
			kind         = .Side_Effect,
			specifier    = spec_str,
			line         = sl,
			col          = sc,
			is_type_only = decl_type,
		})
		return
	}

	for spec in decl.specifiers {
		if spec == nil {
			continue
		}
		orig_name := _module_export_name(spec.local)
		exp_name := _module_export_name(spec.exported)
		if len(exp_name) == 0 {
			exp_name = orig_name
		}
		is_t := decl_type || spec.export_kind == .Type
		ssl, ssc, sel, sec := _span_to_1based(ctx.st.sf, spec.span)
		edge_idx := u32(len(ctx.st.edges))
		_, _ = append(&ctx.st.edges, Extracted_Edge{
			kind          = .Reexport_Named,
			specifier     = spec_str,
			imported_name = orig_name,
			exported_name = exp_name,
			line          = ssl,
			col           = ssc,
			is_type_only  = is_t,
		})

		if !ctx.is_svelte_instance {
			sig := _extract_signature(ctx.st.scratch, ctx.st.sf, decl.span, false)
			_ = _emit_symbol(ctx.st, ctx.region, "reexport", "", exp_name, exp_name, Extracted_Symbol{
				name                 = exp_name,
				qualname             = exp_name,
				kind                 = .Reexport,
				visibility           = .Reexport,
				ns                   = .Type if is_t else .Any,
				export_name          = exp_name,
				has_export           = true,
				is_default           = exp_name == "default",
				parent_idx           = INDEX_NONE,
				reexport_edge_idx    = edge_idx,
				reexport_target_name = orig_name,
				start_line           = ssl,
				start_col            = ssc,
				end_line             = sel,
				end_col              = sec,
				byte_start           = spec.span.start,
				byte_end             = spec.span.end,
				signature            = sig,
			})
		}
	}
	_ = el
	_ = ec
}

@(private = "file")
_extract_export_all_edge :: proc(ctx: ^_JS_Prog_Ctx, decl: ^ast.Export_All_Declaration) {
	if decl == nil || decl.source == nil {
		return
	}
	spec_str := string(decl.source.value)
	sl, sc, el, ec := _span_to_1based(ctx.st.sf, decl.span)
	is_t := decl.export_kind == .Type

	if decl.exported != nil {
		exp_name := _module_export_name(decl.exported)
		edge_idx := u32(len(ctx.st.edges))
		_, _ = append(&ctx.st.edges, Extracted_Edge{
			kind          = .Reexport_Ns,
			specifier     = spec_str,
			imported_name = "*",
			exported_name = exp_name,
			line          = sl,
			col           = sc,
			is_type_only  = is_t,
		})
		if !ctx.is_svelte_instance && len(exp_name) > 0 {
			sig := _extract_signature(ctx.st.scratch, ctx.st.sf, decl.span, false)
			_ = _emit_symbol(ctx.st, ctx.region, "reexport", "", exp_name, exp_name, Extracted_Symbol{
				name                 = exp_name,
				qualname             = exp_name,
				kind                 = .Reexport,
				visibility           = .Reexport,
				ns                   = .Type if is_t else .Value,
				export_name          = exp_name,
				has_export           = true,
				parent_idx           = INDEX_NONE,
				reexport_edge_idx    = edge_idx,
				reexport_target_name = "*",
				start_line           = sl,
				start_col            = sc,
				end_line             = el,
				end_col              = ec,
				byte_start           = decl.span.start,
				byte_end             = decl.span.end,
				signature            = sig,
			})
		}
	} else {
		_, _ = append(&ctx.st.edges, Extracted_Edge{
			kind          = .Reexport_All,
			specifier     = spec_str,
			imported_name = "*",
			line          = sl,
			col           = sc,
			is_type_only  = is_t,
		})
	}
}

@(private = "package", require_results)
_svelte_rune_callable_arg :: proc "contextless" (expr: ast.Expr) -> (ast.Expr, bool) {
	if expr == nil {
		return nil, false
	}
	u := complexity.unwrap_expr(expr)
	call, is_call := u.(^ast.Call_Expr)
	if !is_call || call == nil || len(call.arguments) == 0 {
		return nil, false
	}
	callee := complexity.unwrap_expr(call.callee)
	is_rune_cb := false
	#partial switch c in callee {
	case ^ast.Static_Member_Expr:
		if c != nil {
			if obj, is_id := complexity.unwrap_expr(c.object).(^ast.Ident_Ref); is_id && obj != nil {
				if (obj.name == "$derived" && c.property.name == "by") ||
				   (obj.name == "$effect" && c.property.name == "root") {
					is_rune_cb = true
				}
			}
		}
	}
	if !is_rune_cb {
		return nil, false
	}
	arg0, ok := ast.argument_as_expr(call.arguments[0])
	if !ok || !_expr_is_callable(arg0) {
		return nil, false
	}
	return arg0, true
}

@(private = "package", require_results)
_callable_expr_metrics :: proc "contextless" (
	e: ast.Expr,
	self_name: string,
	is_method: bool = false,
) -> complexity.Function_Metrics {
	u := complexity.unwrap_expr(e)
	#partial switch n in u {
	case ^ast.Arrow_Function_Expr:
		return complexity.compute_arrow_metrics(n, self_name, is_method)
	case ^ast.Function_Node:
		return complexity.compute_function_metrics(n, self_name, is_method)
	}
	if cb, ok := _svelte_rune_callable_arg(u); ok {
		return _callable_expr_metrics(cb, self_name, is_method)
	}
	return {}
}

@(private = "file")
_extract_export_default_symbol :: proc(ctx: ^_JS_Prog_Ctx, decl: ^ast.Export_Default_Declaration) {
	if decl == nil || ctx.is_svelte_instance {
		return
	}
	switch d in decl.declaration {
	case ^ast.Function_Node:
		_extract_function_symbol(ctx, d, true, true, false, rawptr(decl))
	case ^ast.Class_Node:
		_extract_class_symbol(ctx, d, true, true, false, rawptr(decl))
	case ^ast.Ts_Interface_Declaration:
		_extract_interface_symbol(ctx, d, true, true, rawptr(decl))
	case ast.Expr:
		// `export default ident;` is deferred to Pass 2 so it links to imported bindings or local symbols
		// (including hoisted functions) without creating a disconnected duplicate symbol!
		if id, is_id := d.(^ast.Ident_Ref); is_id && id != nil && len(id.name) > 0 {
			return
		}
		sl, sc, el, ec := _span_to_1based(ctx.st.sf, decl.span)
		doc := _extract_leading_doc(ctx, rawptr(decl), decl.span.start)
		sig := _extract_signature(ctx.st.scratch, ctx.st.sf, decl.span, false)
		name := "default"
		is_call := _expr_is_callable(d)
		cm := _callable_expr_metrics(d, "", false) if is_call else complexity.Function_Metrics{}
		sym_idx := _emit_default_symbol(ctx.st, ctx.region, Extracted_Symbol{
			name                  = name,
			qualname              = name,
			kind                  = .Function if is_call else .Const,
			visibility            = .Default_Export,
			ns                    = .Value,
			export_name           = "default",
			has_export            = true,
			is_default            = true,
			parent_idx            = INDEX_NONE,
			start_line            = sl,
			start_col             = sc,
			end_line              = el,
			end_col               = ec,
			byte_start            = decl.span.start,
			byte_end              = decl.span.end,
			cognitive_complexity  = cm.cognitive,
			cyclomatic_complexity = cm.cyclomatic,
			max_nesting           = cm.max_nesting,
			param_count           = cm.param_count,
			signature             = sig,
			doc                   = doc,
		})
		ctx.node_to_sym_idx[rawptr(decl)] = sym_idx
		// If `export default () => { ... }` or `export default function() {}`, descend into body for nested callables.
		_extract_callable_init_body(ctx, sym_idx, name, d)
	}
}

@(private = "file")
_extract_function_symbol :: proc(
	ctx: ^_JS_Prog_Ctx,
	fn: ^ast.Function_Node,
	is_exported: bool,
	is_default: bool,
	export_is_type: bool,
	outer_doc_node: rawptr,
) {
	if fn == nil {
		return
	}
	name := fn.name.name if fn.name != nil else ("default" if is_default else "<anonymous>")
	qual := _make_qualname(ctx, name)
	parent_chain := _current_parent_chain(ctx)
	parent_idx := _current_parent_sym_idx(ctx)

	sl, sc, el, ec := _span_to_1based(ctx.st.sf, fn.span)
	doc := _extract_leading_doc(ctx, outer_doc_node if outer_doc_node != nil else rawptr(fn), fn.span.start)
	sig := _extract_func_signature(ctx.st.scratch, ctx.st.sf, fn)

	vis := Visibility.Local if ctx.func_depth > 0 else Visibility.Internal
	exp_name := ""
	has_exp := false
	if is_default {
		vis = .Default_Export
		exp_name = "default"
		has_exp = true
	} else if is_exported {
		vis = .Exported
		exp_name = name
		has_exp = true
	}

	fn_self := fn.name.name if fn.name != nil else ""
	cm := complexity.compute_function_metrics(fn, fn_self, false)

	sym := Extracted_Symbol{
		name                  = name,
		qualname              = qual,
		kind                  = .Function,
		visibility            = vis,
		ns                    = .Type if (export_is_type || fn.kind == .TS_Declare_Function) else .Value,
		export_name           = exp_name,
		has_export            = has_exp,
		is_async              = .Async in fn.flags,
		is_default            = is_default,
		parent_idx            = parent_idx,
		start_line            = sl,
		start_col             = sc,
		end_line              = el,
		end_col               = ec,
		byte_start            = fn.span.start,
		byte_end              = fn.span.end,
		cognitive_complexity  = cm.cognitive,
		cyclomatic_complexity = cm.cyclomatic,
		max_nesting           = cm.max_nesting,
		param_count           = cm.param_count,
		signature             = sig,
		doc                   = doc,
	}

	idx: u32
	if is_default {
		idx = _emit_default_symbol(ctx.st, ctx.region, sym)
	} else {
		idx = _emit_symbol(ctx.st, ctx.region, "fn", parent_chain, name, qual, sym)
	}
	ctx.node_to_sym_idx[rawptr(fn)] = idx

	if fn.name != nil {
		_register_local_sym(ctx, fn.name, idx, false)
	}

	if fn.body != nil {
		_push_enclosing(ctx, idx, name)
		ctx.func_depth += 1
		for child in fn.body.statements {
			_extract_stmt_symbols(ctx, child, false, false, false, nil)
		}
		ctx.func_depth -= 1
		_pop_enclosing(ctx)
	}
}

@(private = "file")
_extract_class_symbol :: proc(
	ctx: ^_JS_Prog_Ctx,
	cls: ^ast.Class_Node,
	is_exported: bool,
	is_default: bool,
	export_is_type: bool,
	outer_doc_node: rawptr,
) {
	if cls == nil {
		return
	}
	name := cls.name.name if cls.name != nil else ("default" if is_default else "<class>")
	qual := _make_qualname(ctx, name)
	parent_chain := _current_parent_chain(ctx)
	parent_idx := _current_parent_sym_idx(ctx)

	sl, sc, el, ec := _span_to_1based(ctx.st.sf, cls.span)
	doc := _extract_leading_doc(ctx, outer_doc_node if outer_doc_node != nil else rawptr(cls), cls.span.start)
	sig := _extract_header_before_brace(ctx.st.scratch, ctx.st.sf, cls.span)

	vis := Visibility.Local if ctx.func_depth > 0 else Visibility.Internal
	exp_name := ""
	has_exp := false
	if is_default {
		vis = .Default_Export
		exp_name = "default"
		has_exp = true
	} else if is_exported {
		vis = .Exported
		exp_name = name
		has_exp = true
	}

	sym := Extracted_Symbol{
		name        = name,
		qualname    = qual,
		kind        = .Class,
		visibility  = vis,
		ns          = .Type if export_is_type else .Any, // Classes inhabit both value & type namespaces in TS!
		export_name = exp_name,
		has_export  = has_exp,
		is_default  = is_default,
		parent_idx  = parent_idx,
		start_line  = sl,
		start_col   = sc,
		end_line    = el,
		end_col     = ec,
		byte_start  = cls.span.start,
		byte_end    = cls.span.end,
		signature   = sig,
		doc         = doc,
	}

	cls_idx: u32
	if is_default {
		cls_idx = _emit_default_symbol(ctx.st, ctx.region, sym)
	} else {
		cls_idx = _emit_symbol(ctx.st, ctx.region, "class", parent_chain, name, qual, sym)
	}
	ctx.node_to_sym_idx[rawptr(cls)] = cls_idx

	if cls.name != nil {
		_register_local_sym(ctx, cls.name, cls_idx, false)
		_register_local_sym(ctx, cls.name, cls_idx, true)
	}

	if cls.body == nil {
		return
	}

	_push_enclosing(ctx, cls_idx, name)
	cls_chain := _current_parent_chain(ctx)

	for elem in cls.body.body {
		#partial switch m in elem {
		case ^ast.Method_Definition:
			if m == nil {
				continue
			}
			raw_mname := _property_key_name(ctx.st.scratch, m.key)
			mname := raw_mname
			if len(mname) == 0 {
				mname = "constructor" if m.kind == .Constructor else "<computed>"
			}
			mkind := Symbol_Kind.Method
			ns_tag := "method"
			switch m.kind {
			case .Constructor:
				mkind = .Constructor
				ns_tag = "ctor"
			case .Get:
				mkind = .Getter
				ns_tag = "get"
			case .Set:
				mkind = .Setter
				ns_tag = "set"
			case .Method:
				mkind = .Method
				ns_tag = "method"
			}
			mqual := _make_qualname(ctx, mname)
			msl, msc, mel, mec := _span_to_1based(ctx.st.sf, m.span)
			mdoc := _extract_leading_doc(ctx, rawptr(m), m.span.start)
			msig := _extract_method_signature(ctx.st.scratch, ctx.st.sf, m)
			m_async := m.value != nil && (.Async in m.value.flags)
			mcm := complexity.compute_function_metrics(m.value, raw_mname if len(raw_mname) > 0 else mname, true)

			m_idx := _emit_symbol(ctx.st, ctx.region, ns_tag, cls_chain, mname, mqual, Extracted_Symbol{
				name                  = mname,
				qualname              = mqual,
				kind                  = mkind,
				visibility            = .Internal,
				ns                    = .Value,
				parent_idx            = cls_idx,
				is_async              = m_async,
				start_line            = msl,
				start_col             = msc,
				end_line              = mel,
				end_col               = mec,
				byte_start            = m.span.start,
				byte_end              = m.span.end,
				cognitive_complexity  = mcm.cognitive,
				cyclomatic_complexity = mcm.cyclomatic,
				max_nesting           = mcm.max_nesting,
				param_count           = mcm.param_count,
				signature             = msig,
				doc                   = mdoc,
			})
			if len(raw_mname) > 0 {
				_register_class_member(ctx, cls_idx, raw_mname, m_idx)
			}

			// Extract TS constructor parameter properties (`constructor(public id: number, readonly name = "")`)
			// as class `prop` symbols so `Class.id` and `this.id` resolve cleanly in map & refactor.
			if m.kind == .Constructor && m.value != nil && m.value.params != nil {
				for &param in m.value.params.items {
					is_param_prop := param.accessibility != .None || (.Readonly in param.flags) || (.Override in param.flags)
					if !is_param_prop {
						continue
					}
					pbi: ^ast.Binding_Ident
					#partial switch pat in param.pattern {
					case ^ast.Binding_Ident:
						pbi = pat
					case ^ast.Assignment_Pattern:
						if pat != nil {
							if lbi, ok := pat.left.(^ast.Binding_Ident); ok {
								pbi = lbi
							}
						}
					}
					if pbi == nil || len(pbi.name) == 0 {
						continue
					}
					pname := pbi.name
					pqual := _make_qualname(ctx, pname)
					psl, psc, pel, pec := _span_to_1based(ctx.st.sf, param.span)
					psig := _extract_signature(ctx.st.scratch, ctx.st.sf, param.span, false)
					p_idx := _emit_symbol(ctx.st, ctx.region, "prop", cls_chain, pname, pqual, Extracted_Symbol{
						name       = pname,
						qualname   = pqual,
						kind       = .Property,
						visibility = .Internal,
						ns         = .Value,
						parent_idx = cls_idx,
						start_line = psl,
						start_col  = psc,
						end_line   = pel,
						end_col    = pec,
						byte_start = param.span.start,
						byte_end   = param.span.end,
						signature  = psig,
					})
					_register_class_member(ctx, cls_idx, pname, p_idx)
				}
			}

			if m.value != nil && m.value.body != nil {
				_push_enclosing(ctx, m_idx, mname)
				ctx.func_depth += 1
				for child in m.value.body.statements {
					_extract_stmt_symbols(ctx, child, false, false, false, nil)
				}
				ctx.func_depth -= 1
				_pop_enclosing(ctx)
			}

		case ^ast.Property_Definition:
			if m == nil {
				continue
			}
			pname := _property_key_name(ctx.st.scratch, m.key)
			if len(pname) == 0 {
				continue
			}
			pqual := _make_qualname(ctx, pname)
			psl, psc, pel, pec := _span_to_1based(ctx.st.sf, m.span)
			pdoc := _extract_leading_doc(ctx, rawptr(m), m.span.start)
			psig := _extract_signature(ctx.st.scratch, ctx.st.sf, m.span, false)
			p_is_fn := _expr_is_callable(m.value)
			pcm := _callable_expr_metrics(m.value, pname, true) if m.value != nil else complexity.Function_Metrics{}
			p_idx := _emit_symbol(ctx.st, ctx.region, "method" if p_is_fn else "prop", cls_chain, pname, pqual, Extracted_Symbol{
				name                  = pname,
				qualname              = pqual,
				kind                  = .Method if p_is_fn else .Property,
				visibility            = .Internal,
				ns                    = .Value,
				parent_idx            = cls_idx,
				start_line            = psl,
				start_col             = psc,
				end_line              = pel,
				end_col               = pec,
				byte_start            = m.span.start,
				byte_end              = m.span.end,
				cognitive_complexity  = pcm.cognitive,
				cyclomatic_complexity = pcm.cyclomatic,
				max_nesting           = pcm.max_nesting,
				param_count           = pcm.param_count,
				signature             = psig,
				doc                   = pdoc,
			})
			_register_class_member(ctx, cls_idx, pname, p_idx)
			_extract_callable_init_body(ctx, p_idx, pname, m.value)

		case ^ast.Accessor_Property:
			if m == nil {
				continue
			}
			pname := _property_key_name(ctx.st.scratch, m.key)
			if len(pname) == 0 {
				continue
			}
			pqual := _make_qualname(ctx, pname)
			psl, psc, pel, pec := _span_to_1based(ctx.st.sf, m.span)
			psig := _extract_signature(ctx.st.scratch, ctx.st.sf, m.span, false)
			a_idx := _emit_symbol(ctx.st, ctx.region, "prop", cls_chain, pname, pqual, Extracted_Symbol{
				name       = pname,
				qualname   = pqual,
				kind       = .Property,
				visibility = .Internal,
				ns         = .Value,
				parent_idx = cls_idx,
				start_line = psl,
				start_col  = psc,
				end_line   = pel,
				end_col    = pec,
				byte_start = m.span.start,
				byte_end   = m.span.end,
				signature  = psig,
			})
			_register_class_member(ctx, cls_idx, pname, a_idx)

		case ^ast.Static_Block:
			if m == nil {
				continue
			}
			sbm := complexity.compute_static_block_metrics(m)
			if sbm.cognitive > 0 || sbm.cyclomatic > 1 || sbm.max_nesting > 0 {
				cls_sym := &ctx.st.symbols[cls_idx]
				if cls_sym.cyclomatic_complexity == 0 {
					cls_sym.cognitive_complexity = sbm.cognitive
					cls_sym.cyclomatic_complexity = sbm.cyclomatic
					cls_sym.max_nesting = sbm.max_nesting
				} else {
					cls_sym.cognitive_complexity += sbm.cognitive
					if sbm.cyclomatic > 1 {
						cls_sym.cyclomatic_complexity += sbm.cyclomatic - 1
					}
					if sbm.max_nesting > cls_sym.max_nesting {
						cls_sym.max_nesting = sbm.max_nesting
					}
				}
			}
		}
	}

	_pop_enclosing(ctx)
}

@(private = "file")
_extract_var_decl_symbols :: proc(
	ctx: ^_JS_Prog_Ctx,
	vd: ^ast.Variable_Declaration,
	is_exported: bool,
	export_is_type: bool,
	outer_doc_node: rawptr,
	svelte_export_let: bool,
) {
	if vd == nil {
		return
	}
	is_const := vd.kind == .Const || vd.kind == .Using || vd.kind == .Await_Using
	doc := _extract_leading_doc(ctx, outer_doc_node if outer_doc_node != nil else rawptr(vd), vd.span.start)

	for &d in vd.declarations {
		// Detect Svelte 5 `$props()` rune destructuring/binding in instance script -> emit as `.Prop` (NOT ES export!).
		is_svelte_prop := svelte_export_let || (ctx.is_svelte_instance && _is_svelte_props_init(d.init))

		// Track namespace destructuring (`const { foo, bar: baz } = ns;`) for B7 exact refs!
		if d.init != nil {
			_try_register_ns_destructuring(ctx, d.binding, d.init)
		}

		is_callable := _expr_is_callable(d.init)
		_, has_rune_cb := _svelte_rune_callable_arg(d.init)
		// Red-Team B4: ALWAYS index top-level decls, exported decls, Svelte props, and callable
		// arrow/fn-expr (or `$derived.by`/`$effect.root`) variables inside function bodies!
		// Only non-callable block-locals are gated.
		should_emit := ctx.func_depth == 0 || is_exported || is_callable || has_rune_cb || is_svelte_prop || ctx.st.include_locals
		if !should_emit {
			continue
		}

		// Simple single Binding_Ident vs destructured pattern (emits one symbol per bound ident!).
		if bi, ok := d.binding.(^ast.Binding_Ident); ok && bi != nil {
			sym_idx := _emit_var_binding_symbol(ctx, bi, vd.span, d.span, d.init, is_const, is_callable, is_exported, export_is_type, is_svelte_prop, doc)
			_extract_callable_init_body(ctx, sym_idx, bi.name, d.init)
			if ctx.func_depth == 0 && !is_svelte_prop && d.init != nil {
				_extract_compound_object_members(ctx, sym_idx, bi.name, d.init)
			}
		} else {
			_emit_pattern_binding_symbols(ctx, d.binding, vd.span, d.span, is_const, is_exported, export_is_type, is_svelte_prop, doc)
		}
	}
}

@(private = "file")
_emit_var_binding_symbol :: proc(
	ctx: ^_JS_Prog_Ctx,
	bi: ^ast.Binding_Ident,
	decl_span: sp.Span,
	d_span: sp.Span,
	init: ast.Expr,
	is_const: bool,
	is_callable: bool,
	is_exported: bool,
	export_is_type: bool,
	is_svelte_prop: bool,
	doc: string,
) -> u32 {
	name := bi.name
	qual := _make_qualname(ctx, name)
	parent_chain := _current_parent_chain(ctx)
	parent_idx := _current_parent_sym_idx(ctx)

	use_span := d_span if sp.is_valid(d_span) else decl_span
	sl, sc, el, ec := _span_to_1based(ctx.st.sf, use_span)
	sig := _extract_var_signature(ctx.st.scratch, ctx.st.sf, use_span, init, is_callable)

	kind := Symbol_Kind.Variable
	ns_tag := "var"
	is_async := false
	if is_svelte_prop {
		kind = .Prop
		ns_tag = "prop"
	} else if is_callable {
		kind = .Function
		ns_tag = "fn"
		is_async = _expr_is_async_callable(init)
	} else if is_const {
		kind = .Const
		ns_tag = "var"
	}

	vis := Visibility.Local if ctx.func_depth > 0 else Visibility.Internal
	exp_name := ""
	has_exp := false
	if is_exported && !is_svelte_prop {
		vis = .Exported
		exp_name = name
		has_exp = true
	}

	vcm := _callable_expr_metrics(init, name, false) if (!is_svelte_prop && init != nil) else complexity.Function_Metrics{}

	idx := _emit_symbol(ctx.st, ctx.region, ns_tag, parent_chain, name, qual, Extracted_Symbol{
		name                  = name,
		qualname              = qual,
		kind                  = kind,
		visibility            = vis,
		ns                    = .Type if export_is_type else .Value,
		export_name           = exp_name,
		has_export            = has_exp,
		is_async              = is_async,
		parent_idx            = parent_idx,
		start_line            = sl,
		start_col             = sc,
		end_line              = el,
		end_col               = ec,
		byte_start            = use_span.start,
		byte_end              = use_span.end,
		cognitive_complexity  = vcm.cognitive,
		cyclomatic_complexity = vcm.cyclomatic,
		max_nesting           = vcm.max_nesting,
		param_count           = vcm.param_count,
		signature             = sig,
		doc                   = doc,
	})
	_register_local_sym(ctx, bi, idx, false)
	return idx
}

@(private = "file")
_emit_pattern_binding_symbols :: proc(
	ctx: ^_JS_Prog_Ctx,
	pat: ast.Binding_Pattern,
	decl_span: sp.Span,
	d_span: sp.Span,
	is_const: bool,
	is_exported: bool,
	export_is_type: bool,
	is_svelte_prop: bool,
	doc: string,
) {
	#partial switch p in pat {
	case ^ast.Binding_Ident:
		if p != nil {
			_ = _emit_var_binding_symbol(ctx, p, decl_span, p.span, nil, is_const, false, is_exported, export_is_type, is_svelte_prop, doc)
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				_emit_pattern_binding_symbols(ctx, prop.value, decl_span, d_span, is_const, is_exported, export_is_type, is_svelte_prop, doc)
			}
			if p.rest != nil {
				_emit_pattern_binding_symbols(ctx, p.rest.argument, decl_span, d_span, is_const, is_exported, export_is_type, is_svelte_prop, doc)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(ast.Binding_Pattern); ok {
					_emit_pattern_binding_symbols(ctx, bp, decl_span, d_span, is_const, is_exported, export_is_type, is_svelte_prop, doc)
				}
			}
			if p.rest != nil {
				_emit_pattern_binding_symbols(ctx, p.rest.argument, decl_span, d_span, is_const, is_exported, export_is_type, is_svelte_prop, doc)
			}
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			_emit_pattern_binding_symbols(ctx, p.left, decl_span, d_span, is_const, is_exported, export_is_type, is_svelte_prop, doc)
		}
	}
}

@(private = "file")
_extract_callable_init_body :: proc(ctx: ^_JS_Prog_Ctx, sym_idx: u32, name: string, init: ast.Expr) {
	if init == nil {
		return
	}
	unwrapped := _unwrap_ts_expr(init)
	if cb, is_rune := _svelte_rune_callable_arg(unwrapped); is_rune {
		unwrapped = _unwrap_ts_expr(cb)
	}
	#partial switch e in unwrapped {
	case ^ast.Arrow_Function_Expr:
		if e != nil {
			_push_enclosing(ctx, sym_idx, name)
			ctx.func_depth += 1
			if fb, ok := e.body.(^ast.Function_Body); ok && fb != nil {
				for child in fb.statements {
					_extract_stmt_symbols(ctx, child, false, false, false, nil)
				}
			}
			ctx.func_depth -= 1
			_pop_enclosing(ctx)
		}
	case ^ast.Function_Node:
		if e != nil && e.body != nil {
			_push_enclosing(ctx, sym_idx, name)
			ctx.func_depth += 1
			for child in e.body.statements {
				_extract_stmt_symbols(ctx, child, false, false, false, nil)
			}
			ctx.func_depth -= 1
			_pop_enclosing(ctx)
		}
	}
}

@(private = "file", require_results)
_is_pascal_case_ident :: proc "contextless" (name: string) -> bool {
	if len(name) < 2 || name[0] < 'A' || name[0] > 'Z' {
		return false
	}
	for i in 1 ..< len(name) {
		if name[i] >= 'a' && name[i] <= 'z' {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_object_assign_call :: proc "contextless" (expr: ast.Expr) -> (^ast.Call_Expr, bool) {
	u := _unwrap_ts_expr(expr)
	call, is_call := u.(^ast.Call_Expr)
	if !is_call || call == nil || len(call.arguments) < 2 {
		return nil, false
	}
	callee := _unwrap_ts_expr(call.callee)
	mem, is_mem := callee.(^ast.Static_Member_Expr)
	if !is_mem || mem == nil || mem.property.name != "assign" {
		return nil, false
	}
	obj_id, is_id := _unwrap_ts_expr(mem.object).(^ast.Ident_Ref)
	if !is_id || obj_id == nil || obj_id.name != "Object" {
		return nil, false
	}
	return call, true
}

@(private = "file", require_results)
_expr_is_compound_member_value :: proc "contextless" (expr: ast.Expr, depth: int = 0) -> bool {
	if expr == nil || depth > 4 {
		return false
	}
	u := _unwrap_ts_expr(expr)
	#partial switch e in u {
	case ^ast.Ident_Ref,
	     ^ast.Arrow_Function_Expr,
	     ^ast.Function_Node,
	     ^ast.Class_Node,
	     ^ast.Call_Expr,
	     ^ast.Static_Member_Expr:
		return true
	case ^ast.Object_Expr:
		if e != nil {
			for item in e.properties {
				#partial switch p in item {
				case ^ast.Object_Method_Property:
					if p != nil && !(.Computed in p.flags) {
						return true
					}
				case ^ast.Object_Property:
					if p != nil && !(.Computed in p.flags) && _expr_is_compound_member_value(p.value, depth + 1) {
						return true
					}
				}
			}
		}
	}
	return false
}

@(private = "file")
_emit_compound_object_props :: proc(
	ctx: ^_JS_Prog_Ctx,
	parent_idx: u32,
	parent_chain: string,
	obj: ^ast.Object_Expr,
) {
	if obj == nil || len(obj.properties) == 0 {
		return
	}
	for item in obj.properties {
		#partial switch prop in item {
		case ^ast.Object_Property:
			if prop == nil || (.Computed in prop.flags) {
				continue
			}
			key_id, is_id := ast.object_property_key(prop).(^ast.Ident_Name)
			if !is_id || key_id == nil || len(key_id.name) == 0 {
				continue
			}
			pname := key_id.name
			pqual := _make_qualname(ctx, pname)
			psl, psc, pel, pec := _span_to_1based(ctx.st.sf, prop.span)
			psig := _extract_signature(ctx.st.scratch, ctx.st.sf, prop.span, false)
			pdoc := _extract_leading_doc(ctx, rawptr(prop), prop.span.start)
			_ = _emit_symbol(ctx.st, ctx.region, "prop", parent_chain, pname, pqual, Extracted_Symbol{
				name       = pname,
				qualname   = pqual,
				kind       = .Property,
				visibility = .Internal,
				ns         = .Value,
				parent_idx = parent_idx,
				start_line = psl,
				start_col  = psc,
				end_line   = pel,
				end_col    = pec,
				byte_start = prop.span.start,
				byte_end   = prop.span.end,
				signature  = psig,
				doc        = pdoc,
			})
		case ^ast.Object_Method_Property:
			if prop == nil || (.Computed in prop.flags) {
				continue
			}
			key_id, is_id := prop.key.(^ast.Ident_Name)
			if !is_id || key_id == nil || len(key_id.name) == 0 {
				continue
			}
			mname := key_id.name
			mkind := Symbol_Kind.Method
			ns_tag := "method"
			#partial switch prop.kind {
			case .Get:
				mkind = .Getter
				ns_tag = "get"
			case .Set:
				mkind = .Setter
				ns_tag = "set"
			}
			mqual := _make_qualname(ctx, mname)
			msl, msc, mel, mec := _span_to_1based(ctx.st.sf, prop.span)
			msig := _extract_signature(ctx.st.scratch, ctx.st.sf, prop.span, true)
			mdoc := _extract_leading_doc(ctx, rawptr(prop), prop.span.start)
			m_async := prop.value != nil && (.Async in prop.value.flags)
			_ = _emit_symbol(ctx.st, ctx.region, ns_tag, parent_chain, mname, mqual, Extracted_Symbol{
				name       = mname,
				qualname   = mqual,
				kind       = mkind,
				visibility = .Internal,
				ns         = .Value,
				parent_idx = parent_idx,
				is_async   = m_async,
				start_line = msl,
				start_col  = msc,
				end_line   = mel,
				end_col    = mec,
				byte_start = prop.span.start,
				byte_end   = prop.span.end,
				signature  = msig,
				doc        = mdoc,
			})
		}
	}
}

@(private = "file", require_results)
_obj_has_compound_member_value :: proc "contextless" (obj: ^ast.Object_Expr) -> bool {
	if obj == nil || len(obj.properties) == 0 {
		return false
	}
	for item in obj.properties {
		#partial switch p in item {
		case ^ast.Object_Method_Property:
			if p != nil && !(.Computed in p.flags) {
				return true
			}
		case ^ast.Object_Property:
			if p != nil && !(.Computed in p.flags) && _expr_is_compound_member_value(p.value) {
				return true
			}
		}
	}
	return false
}

// Extract sub-members for compound React components and PascalCase namespace objects:
// - `export const Tabs = Object.assign(TabsRoot, { Trigger: TabsTrigger })` -> `Tabs.Trigger`
// - `export const Card = { Root: CardRoot, Header: CardHeader }` -> `Card.Root`, `Card.Header`
@(private = "file")
_extract_compound_object_members :: proc(
	ctx: ^_JS_Prog_Ctx,
	sym_idx: u32,
	name: string,
	init: ast.Expr,
) {
	if init == nil {
		return
	}
	if call, is_assign := _is_object_assign_call(init); is_assign {
		if !_is_pascal_case_ident(name) {
			return
		}
		has_compound_val := false
		for arg in call.arguments[1:] {
			if arg_expr, ok := ast.argument_as_expr(arg); ok {
				if obj, is_obj := _unwrap_ts_expr(arg_expr).(^ast.Object_Expr); is_obj && _obj_has_compound_member_value(obj) {
					has_compound_val = true
					break
				}
			}
		}
		if !has_compound_val {
			return
		}
		_push_enclosing(ctx, sym_idx, name)
		parent_chain := _current_parent_chain(ctx)
		for arg in call.arguments[1:] {
			if arg_expr, ok := ast.argument_as_expr(arg); ok {
				if obj, is_obj := _unwrap_ts_expr(arg_expr).(^ast.Object_Expr); is_obj && obj != nil {
					_emit_compound_object_props(ctx, sym_idx, parent_chain, obj)
				}
			}
		}
		_pop_enclosing(ctx)
		return
	}

	if obj, is_obj := _unwrap_ts_expr(init).(^ast.Object_Expr); is_obj && obj != nil && len(obj.properties) > 0 {
		if !_is_pascal_case_ident(name) {
			return
		}
		if !_obj_has_compound_member_value(obj) {
			return
		}
		_push_enclosing(ctx, sym_idx, name)
		parent_chain := _current_parent_chain(ctx)
		_emit_compound_object_props(ctx, sym_idx, parent_chain, obj)
		_pop_enclosing(ctx)
	}
}

@(private = "file")
_extract_interface_symbol :: proc(
	ctx: ^_JS_Prog_Ctx,
	iface: ^ast.Ts_Interface_Declaration,
	is_exported: bool,
	is_default: bool,
	outer_doc_node: rawptr,
) {
	if iface == nil || iface.name == nil {
		return
	}
	name := iface.name.name
	qual := _make_qualname(ctx, name)
	parent_chain := _current_parent_chain(ctx)
	parent_idx := _current_parent_sym_idx(ctx)

	sl, sc, el, ec := _span_to_1based(ctx.st.sf, iface.span)
	doc := _extract_leading_doc(ctx, outer_doc_node if outer_doc_node != nil else rawptr(iface), iface.span.start)
	sig := _extract_header_before_brace(ctx.st.scratch, ctx.st.sf, iface.span)

	vis := Visibility.Local if ctx.func_depth > 0 else Visibility.Internal
	exp_name := ""
	has_exp := false
	if is_default {
		vis = .Default_Export
		exp_name = "default"
		has_exp = true
	} else if is_exported {
		vis = .Exported
		exp_name = name
		has_exp = true
	}

	sym := Extracted_Symbol{
		name        = name,
		qualname    = qual,
		kind        = .Interface,
		visibility  = vis,
		ns          = .Type,
		export_name = exp_name,
		has_export  = has_exp,
		is_default  = is_default,
		parent_idx  = parent_idx,
		start_line  = sl,
		start_col   = sc,
		end_line    = el,
		end_col     = ec,
		byte_start  = iface.span.start,
		byte_end    = iface.span.end,
		signature   = sig,
		doc         = doc,
	}

	idx: u32
	if is_default {
		idx = _emit_default_symbol(ctx.st, ctx.region, sym)
	} else {
		idx = _emit_symbol(ctx.st, ctx.region, "iface", parent_chain, name, qual, sym)
	}
	_register_local_sym(ctx, iface.name, idx, true)
	ctx.node_to_sym_idx[rawptr(iface)] = idx

	// Extract non-computed interface property and method signatures as child symbols (`Iface.prop`).
	if iface.body != nil && len(iface.body.body) > 0 {
		_push_enclosing(ctx, idx, name)
		iface_chain := _current_parent_chain(ctx)
		for mem in iface.body.body {
			#partial switch m in mem {
			case ^ast.Ts_Property_Signature:
				if m == nil || m.computed {
					continue
				}
				pkey := ast.ts_property_signature_key(m)
				pname := _property_key_name(ctx.st.scratch, pkey)
				if len(pname) == 0 {
					continue
				}
				pqual := _make_qualname(ctx, pname)
				psl, psc, pel, pec := _span_to_1based(ctx.st.sf, m.span)
				psig := _extract_signature(ctx.st.scratch, ctx.st.sf, m.span, false)
				_ = _emit_symbol(ctx.st, ctx.region, "prop", iface_chain, pname, pqual, Extracted_Symbol{
					name       = pname,
					qualname   = pqual,
					kind       = .Property,
					visibility = .Internal,
					ns         = .Type,
					parent_idx = idx,
					start_line = psl,
					start_col  = psc,
					end_line   = pel,
					end_col    = pec,
					byte_start = m.span.start,
					byte_end   = m.span.end,
					signature  = psig,
				})
			case ^ast.Ts_Method_Signature:
				if m == nil || m.computed {
					continue
				}
				mname := _property_key_name(ctx.st.scratch, m.key)
				if len(mname) == 0 {
					continue
				}
				mkind := Symbol_Kind.Method
				ns_tag := "method"
				switch m.kind {
				case .Get:
					mkind = .Getter
					ns_tag = "get"
				case .Set:
					mkind = .Setter
					ns_tag = "set"
				case .Method:
					mkind = .Method
					ns_tag = "method"
				}
				mqual := _make_qualname(ctx, mname)
				msl, msc, mel, mec := _span_to_1based(ctx.st.sf, m.span)
				msig := _extract_signature(ctx.st.scratch, ctx.st.sf, m.span, false)
				_ = _emit_symbol(ctx.st, ctx.region, ns_tag, iface_chain, mname, mqual, Extracted_Symbol{
					name       = mname,
					qualname   = mqual,
					kind       = mkind,
					visibility = .Internal,
					ns         = .Type,
					parent_idx = idx,
					start_line = msl,
					start_col  = msc,
					end_line   = mel,
					end_col    = mec,
					byte_start = m.span.start,
					byte_end   = m.span.end,
					signature  = msig,
				})
			}
		}
		_pop_enclosing(ctx)
	}
}

@(private = "file")
_extract_type_alias_symbol :: proc(
	ctx: ^_JS_Prog_Ctx,
	ta: ^ast.Ts_Type_Alias_Declaration,
	is_exported: bool,
	outer_doc_node: rawptr,
) {
	if ta == nil || ta.name == nil {
		return
	}
	name := ta.name.name
	qual := _make_qualname(ctx, name)
	parent_chain := _current_parent_chain(ctx)
	parent_idx := _current_parent_sym_idx(ctx)

	sl, sc, el, ec := _span_to_1based(ctx.st.sf, ta.span)
	doc := _extract_leading_doc(ctx, outer_doc_node if outer_doc_node != nil else rawptr(ta), ta.span.start)
	sig := _extract_signature(ctx.st.scratch, ctx.st.sf, ta.span, false)

	vis := Visibility.Exported if is_exported else (Visibility.Local if ctx.func_depth > 0 else Visibility.Internal)
	idx := _emit_symbol(ctx.st, ctx.region, "type", parent_chain, name, qual, Extracted_Symbol{
		name        = name,
		qualname    = qual,
		kind        = .Type,
		visibility  = vis,
		ns          = .Type,
		export_name = name if is_exported else "",
		has_export  = is_exported,
		parent_idx  = parent_idx,
		start_line  = sl,
		start_col   = sc,
		end_line    = el,
		end_col     = ec,
		byte_start  = ta.span.start,
		byte_end    = ta.span.end,
		signature   = sig,
		doc         = doc,
	})
	_register_local_sym(ctx, ta.name, idx, true)
}

@(private = "file")
_extract_enum_symbol :: proc(
	ctx: ^_JS_Prog_Ctx,
	en: ^ast.Ts_Enum_Declaration,
	is_exported: bool,
	outer_doc_node: rawptr,
) {
	if en == nil || en.name == nil {
		return
	}
	name := en.name.name
	qual := _make_qualname(ctx, name)
	parent_chain := _current_parent_chain(ctx)
	parent_idx := _current_parent_sym_idx(ctx)

	sl, sc, el, ec := _span_to_1based(ctx.st.sf, en.span)
	doc := _extract_leading_doc(ctx, outer_doc_node if outer_doc_node != nil else rawptr(en), en.span.start)
	sig := _extract_header_before_brace(ctx.st.scratch, ctx.st.sf, en.span)

	vis := Visibility.Exported if is_exported else (Visibility.Local if ctx.func_depth > 0 else Visibility.Internal)
	en_idx := _emit_symbol(ctx.st, ctx.region, "enum", parent_chain, name, qual, Extracted_Symbol{
		name        = name,
		qualname    = qual,
		kind        = .Enum,
		visibility  = vis,
		ns          = .Any, // Enums inhabit both value & type namespaces in TS!
		export_name = name if is_exported else "",
		has_export  = is_exported,
		parent_idx  = parent_idx,
		start_line  = sl,
		start_col   = sc,
		end_line    = el,
		end_col     = ec,
		byte_start  = en.span.start,
		byte_end    = en.span.end,
		signature   = sig,
		doc         = doc,
	})
	_register_local_sym(ctx, en.name, en_idx, false)
	_register_local_sym(ctx, en.name, en_idx, true)

	if en.body != nil {
		_push_enclosing(ctx, en_idx, name)
		en_chain := _current_parent_chain(ctx)
		for m in en.body.members {
			if m == nil {
				continue
			}
			mname := ""
			switch mn in m.name {
			case ^ast.Ident_Name:
				if mn != nil {
					mname = mn.name
				}
			case ^ast.String_Literal:
				if mn != nil {
					mname = string(mn.value)
				}
			case ^ast.Template_Literal:
				if mn != nil && len(mn.quasis) == 1 && len(mn.expressions) == 0 {
					mname = string(mn.quasis[0].cooked)
				}
			}
			if len(mname) == 0 {
				continue
			}
			mqual := _make_qualname(ctx, mname)
			msl, msc, mel, mec := _span_to_1based(ctx.st.sf, m.span)
			_ = _emit_symbol(ctx.st, ctx.region, "enummem", en_chain, mname, mqual, Extracted_Symbol{
				name       = mname,
				qualname   = mqual,
				kind       = .Enum_Member,
				visibility = .Internal,
				ns         = .Value,
				parent_idx = en_idx,
				start_line = msl,
				start_col  = msc,
				end_line   = mel,
				end_col    = mec,
				byte_start = m.span.start,
				byte_end   = m.span.end,
			})
		}
		_pop_enclosing(ctx)
	}
}

@(private = "file")
_extract_namespace_symbol :: proc(
	ctx: ^_JS_Prog_Ctx,
	ns: ^ast.Ts_Module_Declaration,
	is_exported: bool,
	outer_doc_node: rawptr,
) {
	if ns == nil {
		return
	}
	name := ""
	bi_ptr: ^ast.Binding_Ident
	switch nn in ns.name {
	case ^ast.Binding_Ident:
		if nn != nil {
			name = nn.name
			bi_ptr = nn
		}
	case ^ast.Ident_Name:
		if nn != nil {
			name = nn.name
		}
	case ^ast.String_Literal:
		if nn != nil {
			name = string(nn.value)
		}
	}
	if len(name) == 0 {
		return
	}
	qual := _make_qualname(ctx, name)
	parent_chain := _current_parent_chain(ctx)
	parent_idx := _current_parent_sym_idx(ctx)

	sl, sc, el, ec := _span_to_1based(ctx.st.sf, ns.span)
	doc := _extract_leading_doc(ctx, outer_doc_node if outer_doc_node != nil else rawptr(ns), ns.span.start)
	sig := _extract_header_before_brace(ctx.st.scratch, ctx.st.sf, ns.span)

	vis := Visibility.Exported if is_exported else .Internal
	ns_idx := _emit_symbol(ctx.st, ctx.region, "ns", parent_chain, name, qual, Extracted_Symbol{
		name        = name,
		qualname    = qual,
		kind        = .Namespace,
		visibility  = vis,
		ns          = .Any,
		export_name = name if is_exported else "",
		has_export  = is_exported,
		parent_idx  = parent_idx,
		start_line  = sl,
		start_col   = sc,
		end_line    = el,
		end_col     = ec,
		byte_start  = ns.span.start,
		byte_end    = ns.span.end,
		signature   = sig,
		doc         = doc,
	})
	if bi_ptr != nil {
		_register_local_sym(ctx, bi_ptr, ns_idx, false)
		_register_local_sym(ctx, bi_ptr, ns_idx, true)
	}

	_push_enclosing(ctx, ns_idx, name)
	switch body in ns.body {
	case ^ast.Ts_Module_Block:
		if body != nil {
			for child in body.body {
				_extract_stmt_symbols(ctx, child, false, false, false, nil)
			}
		}
	case ^ast.Ts_Module_Declaration:
		_extract_namespace_symbol(ctx, body, false, nil)
	}
	_pop_enclosing(ctx)
}

@(private = "file")
_extract_export_named_symbols :: proc(ctx: ^_JS_Prog_Ctx, decl: ^ast.Export_Named_Declaration) {
	if decl == nil || ctx.is_svelte_instance {
		return
	}
	for spec in decl.specifiers {
		if spec == nil {
			continue
		}
		loc_name := _module_export_name(spec.local)
		exp_name := _module_export_name(spec.exported)
		if len(exp_name) == 0 {
			exp_name = loc_name
		}
		is_t := decl.export_kind == .Type || spec.export_kind == .Type
		sl, sc, el, ec := _span_to_1based(ctx.st.sf, spec.span)

		// If exporting a local declaration directly without alias, mark it exported;
		// if aliased or re-exporting an imported binding, emit a `.Reexport` edge+symbol or `.Export_Alias`.
		if imp_info, is_imp := ctx.st.imports_by_name[loc_name]; is_imp && int(imp_info.edge_idx) < len(ctx.st.edges) {
			src_edge := ctx.st.edges[imp_info.edge_idx]
			reexp_type := is_t || imp_info.is_type_only
			new_edge_idx := u32(len(ctx.st.edges))
			_, _ = append(&ctx.st.edges, Extracted_Edge{
				kind          = .Reexport_Ns if imp_info.is_namespace else .Reexport_Named,
				specifier     = src_edge.specifier,
				imported_name = imp_info.imported_name,
				exported_name = exp_name,
				line          = sl,
				col           = sc,
				is_type_only  = reexp_type,
			})
			_ = _emit_symbol(ctx.st, ctx.region, "reexport", "", exp_name, exp_name, Extracted_Symbol{
				name                 = exp_name,
				qualname             = exp_name,
				kind                 = .Reexport,
				visibility           = .Reexport,
				ns                   = .Type if reexp_type else .Any,
				export_name          = exp_name,
				has_export           = true,
				is_default           = exp_name == "default",
				parent_idx           = INDEX_NONE,
				reexport_edge_idx    = new_edge_idx,
				reexport_target_name = imp_info.imported_name,
				start_line           = sl,
				start_col            = sc,
				end_line             = el,
				end_col              = ec,
				byte_start           = spec.span.start,
				byte_end             = spec.span.end,
			})
			continue
		}

		// Check local value & type declarations (supports TS declaration merging `interface User` + `const User`!).
		val_idx, has_val := ctx.local_val_sym_by_name[loc_name]
		typ_idx, has_typ := ctx.local_typ_sym_by_name[loc_name]

		if has_val && !is_t {
			_apply_named_export_to_local(ctx, val_idx, exp_name, sl, sc, el, ec, spec.span)
		}
		if has_typ && (is_t || !has_val || typ_idx != val_idx) {
			_apply_named_export_to_local(ctx, typ_idx, exp_name, sl, sc, el, ec, spec.span)
		}
	}
}

@(private = "file")
_extract_export_default_ident :: proc(ctx: ^_JS_Prog_Ctx, decl: ^ast.Export_Default_Declaration) {
	if decl == nil || ctx.is_svelte_instance {
		return
	}
	expr, is_expr := decl.declaration.(ast.Expr)
	if !is_expr {
		return
	}
	id, is_id := expr.(^ast.Ident_Ref)
	if !is_id || id == nil || len(id.name) == 0 {
		return
	}
	sl, sc, el, ec := _span_to_1based(ctx.st.sf, decl.span)

	// 1. Re-exporting an imported binding: `import X from "./x"; export default X;`
	if imp_info, is_imp := _resolve_ident_to_import(ctx, id); is_imp && int(imp_info.edge_idx) < len(ctx.st.edges) {
		src_edge := ctx.st.edges[imp_info.edge_idx]
		new_edge_idx := u32(len(ctx.st.edges))
		_, _ = append(&ctx.st.edges, Extracted_Edge{
			kind          = .Reexport_Ns if imp_info.is_namespace else .Reexport_Named,
			specifier     = src_edge.specifier,
			imported_name = imp_info.imported_name,
			exported_name = "default",
			line          = sl,
			col           = sc,
			is_type_only  = imp_info.is_type_only,
		})
		_ = _emit_symbol(ctx.st, ctx.region, "reexport", "", "default", "default", Extracted_Symbol{
			name                 = "default",
			qualname             = "default",
			kind                 = .Reexport,
			visibility           = .Reexport,
			ns                   = .Type if imp_info.is_type_only else .Any,
			export_name          = "default",
			has_export           = true,
			is_default           = true,
			parent_idx           = INDEX_NONE,
			reexport_edge_idx    = new_edge_idx,
			reexport_target_name = imp_info.imported_name,
			start_line           = sl,
			start_col            = sc,
			end_line             = el,
			end_col              = ec,
			byte_start           = decl.span.start,
			byte_end             = decl.span.end,
		})
		// Emit explicit Export_Ref to the imported target and avoid duplicate Read in Pass 3.
		if !imp_info.is_namespace {
			ctx.handled_idents[rawptr(id)] = {}
			_, _ = append(&ctx.st.refs, Extracted_Ref{
				src_sym_idx       = ctx.module_sym_idx,
				local_dst_sym_idx = INDEX_NONE,
				import_edge_idx   = imp_info.edge_idx,
				target_name       = imp_info.imported_name,
				target_ns         = .Type if imp_info.is_type_only else .Any,
				kind              = .Export_Ref,
				confidence        = .Exact,
				line              = sl,
				col               = sc,
			})
		}
		return
	}

	// 2. Default-exporting a local declared symbol: `function foo() {} export default foo;`
	val_idx, has_val := ctx.local_val_sym_by_name[id.name]
	typ_idx, has_typ := ctx.local_typ_sym_by_name[id.name]
	if has_val || has_typ {
		ctx.handled_idents[rawptr(id)] = {}
		if has_val {
			_apply_named_export_to_local(ctx, val_idx, "default", sl, sc, el, ec, decl.span)
		}
		if has_typ && (!has_val || typ_idx != val_idx) {
			_apply_named_export_to_local(ctx, typ_idx, "default", sl, sc, el, ec, decl.span)
		}
		return
	}

	// 3. Fallback: exporting an undeclared/global identifier (`export default globalThis`).
	doc := _extract_leading_doc(ctx, rawptr(decl), decl.span.start)
	sig := _extract_signature(ctx.st.scratch, ctx.st.sf, decl.span, false)
	sym_idx := _emit_default_symbol(ctx.st, ctx.region, Extracted_Symbol{
		name        = "default",
		qualname    = "default",
		kind        = .Const,
		visibility  = .Default_Export,
		ns          = .Value,
		export_name = "default",
		has_export  = true,
		is_default  = true,
		parent_idx  = INDEX_NONE,
		start_line  = sl,
		start_col   = sc,
		end_line    = el,
		end_col     = ec,
		byte_start  = decl.span.start,
		byte_end    = decl.span.end,
		signature   = sig,
		doc         = doc,
	})
	ctx.node_to_sym_idx[rawptr(decl)] = sym_idx
}

@(private = "file")
_apply_named_export_to_local :: proc(
	ctx: ^_JS_Prog_Ctx,
	sym_idx: u32,
	exp_name: string,
	sl, sc, el, ec: u32,
	span: sp.Span,
) {
	if int(sym_idx) >= len(ctx.st.symbols) {
		return
	}
	sym_name := ctx.st.symbols[sym_idx].name
	sym_ns := ctx.st.symbols[sym_idx].ns
	if !ctx.st.symbols[sym_idx].has_export {
		ctx.st.symbols[sym_idx].has_export = true
		ctx.st.symbols[sym_idx].export_name = exp_name
		ctx.st.symbols[sym_idx].visibility = .Default_Export if exp_name == "default" else .Exported
		ctx.st.symbols[sym_idx].is_default = exp_name == "default"
	} else if ctx.st.symbols[sym_idx].export_name != exp_name {
		// Symbol already has an export name: emit a linked `.Export_Alias` symbol so BOTH
		// export names resolve to `canonical_symbol_id = sym_idx` without losing either name!
		_ = _emit_symbol(ctx.st, ctx.region, "export_alias", "", exp_name, exp_name, Extracted_Symbol{
			name                = exp_name,
			qualname            = exp_name,
			kind                = .Export_Alias,
			visibility          = .Default_Export if exp_name == "default" else .Exported,
			ns                  = sym_ns,
			export_name         = exp_name,
			has_export          = true,
			has_local_canonical = true,
			local_canonical_idx = sym_idx,
			is_default          = exp_name == "default",
			parent_idx          = INDEX_NONE,
			start_line          = sl,
			start_col           = sc,
			end_line            = el,
			end_col             = ec,
			byte_start          = span.start,
			byte_end            = span.end,
		})
	}
	_, _ = append(&ctx.st.refs, Extracted_Ref{
		src_sym_idx       = ctx.module_sym_idx,
		local_dst_sym_idx = sym_idx,
		import_edge_idx   = INDEX_NONE,
		target_name       = sym_name,
		target_ns         = sym_ns,
		kind              = .Export_Ref,
		confidence        = .Exact,
		line              = sl,
		col               = sc,
	})
}

// =============================================================================
// Pass 3: Reference & Dynamic-Edge Extraction (Semantic + Heuristic)
// =============================================================================

@(private = "file")
_walk_stmt_refs :: proc(ctx: ^_JS_Prog_Ctx, stmt: ast.Stmt) {
	if stmt == nil {
		return
	}
	#partial switch s in stmt {
	case ^ast.Function_Node:
		_walk_function_refs(ctx, s)
	case ^ast.Class_Node:
		_walk_class_refs(ctx, s)
	case ^ast.Variable_Declaration:
		if s != nil {
			for &d in s.declarations {
				_walk_ts_type_refs(ctx, d.type_annotation)
				if d.init != nil {
					if bi, ok := d.binding.(^ast.Binding_Ident); ok && bi != nil {
						if sym_idx, found := _lookup_binding_sym_idx(ctx, bi); found && _expr_is_callable(d.init) {
							_push_enclosing_only(ctx, sym_idx)
							_walk_callable_expr_body_refs(ctx, d.init)
							_pop_enclosing_only(ctx)
							continue
						}
					}
					_walk_expr_refs(ctx, d.init)
				}
			}
		}
	case ^ast.Export_Declaration:
		if s != nil {
			switch d in s.declaration {
			case ^ast.Variable_Declaration:
				_walk_stmt_refs(ctx, d)
			case ^ast.Function_Node:
				_walk_function_refs(ctx, d)
			case ^ast.Class_Node:
				_walk_class_refs(ctx, d)
			case ^ast.Ts_Enum_Declaration:
				_walk_stmt_refs(ctx, d)
			case ^ast.Ts_Type_Alias_Declaration:
				_walk_stmt_refs(ctx, d)
			case ^ast.Ts_Interface_Declaration:
				_walk_stmt_refs(ctx, d)
			case ^ast.Ts_Module_Declaration:
				_walk_stmt_refs(ctx, d)
			case ^ast.Ts_Import_Equals_Declaration:
			}
		}
	case ^ast.Export_Default_Declaration:
		if s != nil {
			switch d in s.declaration {
			case ^ast.Function_Node:
				_walk_function_refs(ctx, d)
			case ^ast.Class_Node:
				_walk_class_refs(ctx, d)
			case ^ast.Ts_Interface_Declaration:
				_walk_stmt_refs(ctx, d)
			case ast.Expr:
				if def_idx, has_def := ctx.node_to_sym_idx[rawptr(s)]; has_def {
					_push_enclosing_only(ctx, def_idx)
					if _expr_is_callable(d) {
						_walk_callable_expr_body_refs(ctx, d)
					} else {
						_walk_expr_refs(ctx, d)
					}
					_pop_enclosing_only(ctx)
				} else {
					_walk_expr_refs(ctx, d)
				}
			}
		}
	case ^ast.Ts_Interface_Declaration:
		if s != nil {
			iface_idx := INDEX_NONE
			if idx, ok := ctx.node_to_sym_idx[rawptr(s)]; ok {
				iface_idx = idx
			} else if s.name != nil {
				if idx2, ok2 := _lookup_binding_sym_idx(ctx, s.name); ok2 {
					iface_idx = idx2
				}
			}
			if iface_idx != INDEX_NONE {
				_push_enclosing_only(ctx, iface_idx)
			}
			defer if iface_idx != INDEX_NONE {
				_pop_enclosing_only(ctx)
			}
			_walk_ts_type_params_refs(ctx, s.type_parameters)
			for h in s.extends {
				if h != nil {
					_walk_heritage_expr(ctx, h.expression, .Extends, .Type)
					_walk_ts_type_args_refs(ctx, h.type_arguments)
				}
			}
			if s.body != nil {
				for sig in s.body.body {
					_walk_ts_sig_refs(ctx, sig)
				}
			}
		}
	case ^ast.Ts_Type_Alias_Declaration:
		if s != nil {
			_walk_ts_type_params_refs(ctx, s.type_parameters)
			_walk_ts_type_refs(ctx, s.type_annotation)
		}
	case ^ast.Ts_Enum_Declaration:
		if s != nil && s.body != nil {
			for m in s.body.members {
				if m != nil && m.initializer != nil {
					_walk_expr_refs(ctx, m.initializer)
				}
			}
		}
	case ^ast.Ts_Module_Declaration:
		if s != nil {
			switch b in s.body {
			case ^ast.Ts_Module_Block:
				if b != nil {
					for child in b.body {
						_walk_stmt_refs(ctx, child)
					}
				}
			case ^ast.Ts_Module_Declaration:
				_walk_stmt_refs(ctx, b)
			}
		}
	case ^ast.Block_Stmt:
		if s != nil {
			for child in s.body {
				_walk_stmt_refs(ctx, child)
			}
		}
	case ^ast.Expr_Stmt:
		if s != nil {
			_walk_expr_refs(ctx, s.expression)
		}
	case ^ast.Return_Stmt:
		if s != nil {
			_walk_expr_refs(ctx, s.argument)
		}
	case ^ast.Throw_Stmt:
		if s != nil {
			_walk_expr_refs(ctx, s.argument)
		}
	case ^ast.If_Stmt:
		if s != nil {
			_walk_expr_refs(ctx, s.test)
			_walk_stmt_refs(ctx, s.consequent)
			_walk_stmt_refs(ctx, s.alternate)
		}
	case ^ast.While_Stmt:
		if s != nil {
			_walk_expr_refs(ctx, s.test)
			_walk_stmt_refs(ctx, s.body)
		}
	case ^ast.Do_While_Stmt:
		if s != nil {
			_walk_stmt_refs(ctx, s.body)
			_walk_expr_refs(ctx, s.test)
		}
	case ^ast.For_Stmt:
		if s != nil {
			switch init in s.init {
			case ^ast.Variable_Declaration:
				_walk_stmt_refs(ctx, init)
			case ast.Expr:
				_walk_expr_refs(ctx, init)
			}
			_walk_expr_refs(ctx, s.test)
			_walk_expr_refs(ctx, s.update)
			_walk_stmt_refs(ctx, s.body)
		}
	case ^ast.For_In_Stmt:
		if s != nil {
			switch l in s.left {
			case ^ast.Variable_Declaration:
				_walk_stmt_refs(ctx, l)
			case ast.Assign_Target:
				_walk_assign_target_refs(ctx, l)
			}
			_walk_expr_refs(ctx, s.right)
			_walk_stmt_refs(ctx, s.body)
		}
	case ^ast.For_Of_Stmt:
		if s != nil {
			switch l in s.left {
			case ^ast.Variable_Declaration:
				_walk_stmt_refs(ctx, l)
			case ast.Assign_Target:
				_walk_assign_target_refs(ctx, l)
			}
			_walk_expr_refs(ctx, s.right)
			_walk_stmt_refs(ctx, s.body)
		}
	case ^ast.Switch_Stmt:
		if s != nil {
			_walk_expr_refs(ctx, s.discriminant)
			for c in s.cases {
				if c != nil {
					_walk_expr_refs(ctx, c.test)
					for child in c.consequent {
						_walk_stmt_refs(ctx, child)
					}
				}
			}
		}
	case ^ast.Try_Stmt:
		if s != nil {
			if s.block != nil {
				for child in s.block.body {
					_walk_stmt_refs(ctx, child)
				}
			}
			if s.handler != nil && s.handler.body != nil {
				for child in s.handler.body.body {
					_walk_stmt_refs(ctx, child)
				}
			}
			if s.finalizer != nil {
				for child in s.finalizer.body {
					_walk_stmt_refs(ctx, child)
				}
			}
		}
	case ^ast.Labeled_Stmt:
		if s != nil {
			_walk_stmt_refs(ctx, s.body)
		}
	case ^ast.With_Stmt:
		if s != nil {
			_walk_expr_refs(ctx, s.object)
			_walk_stmt_refs(ctx, s.body)
		}
	}
}

@(private = "file")
_walk_function_refs :: proc(ctx: ^_JS_Prog_Ctx, fn: ^ast.Function_Node) {
	if fn == nil {
		return
	}
	pushed := false
	if sym_idx, ok := ctx.node_to_sym_idx[rawptr(fn)]; ok {
		_push_enclosing_only(ctx, sym_idx)
		pushed = true
	} else if fn.name != nil {
		if sym_idx2, ok2 := _lookup_binding_sym_idx(ctx, fn.name); ok2 {
			_push_enclosing_only(ctx, sym_idx2)
			pushed = true
		}
	}
	defer if pushed {
		_pop_enclosing_only(ctx)
	}

	// Non-arrow `function` declarations/expressions and object methods rebind `this`.
	_push_this_class(ctx, INDEX_NONE)
	defer _pop_this_class(ctx)

	_walk_ts_type_params_refs(ctx, fn.type_parameters)
	_walk_formal_params_refs(ctx, fn.params)
	_walk_ts_type_refs(ctx, fn.return_type)
	if fn.body != nil {
		for child in fn.body.statements {
			_walk_stmt_refs(ctx, child)
		}
	}
}

@(private = "file")
_walk_class_refs :: proc(ctx: ^_JS_Prog_Ctx, cls: ^ast.Class_Node) {
	if cls == nil {
		return
	}
	cls_idx := INDEX_NONE
	if idx, ok := ctx.node_to_sym_idx[rawptr(cls)]; ok {
		cls_idx = idx
	} else if cls.name != nil {
		if idx2, ok2 := _lookup_binding_sym_idx(ctx, cls.name); ok2 {
			cls_idx = idx2
		}
	}
	if cls_idx != INDEX_NONE {
		_push_enclosing_only(ctx, cls_idx)
	}
	defer if cls_idx != INDEX_NONE {
		_pop_enclosing_only(ctx)
	}

	_walk_ts_type_params_refs(ctx, cls.type_parameters)
	if cls.super_class != nil {
		_walk_heritage_expr(ctx, cls.super_class, .Extends, .Value)
	}
	_walk_ts_type_args_refs(ctx, cls.super_type_arguments)
	for impl in cls.implements {
		if impl != nil {
			_walk_ts_type_name_refs(ctx, impl.expression, .Implements)
			_walk_ts_type_args_refs(ctx, impl.type_arguments)
		}
	}
	for dec in cls.decorators {
		if dec != nil {
			_walk_expr_refs(ctx, dec.expression)
		}
	}

	if cls.body == nil {
		return
	}
	for elem in cls.body.body {
		#partial switch m in elem {
		case ^ast.Method_Definition:
			if m == nil {
				continue
			}
			if .Computed in m.flags {
				if key_expr, ok := ast.property_key_as_expr(m.key); ok {
					_walk_expr_refs(ctx, key_expr)
				}
			}
			m_idx := _find_child_sym_by_span(ctx.st, cls_idx, m.span)
			if m_idx != INDEX_NONE {
				_push_enclosing_only(ctx, m_idx)
			}
			_push_this_class(ctx, cls_idx)
			if m.value != nil {
				_walk_ts_type_params_refs(ctx, m.value.type_parameters)
				_walk_formal_params_refs(ctx, m.value.params)
				_walk_ts_type_refs(ctx, m.value.return_type)
				if m.value.body != nil {
					for child in m.value.body.statements {
						_walk_stmt_refs(ctx, child)
					}
				}
			}
			_pop_this_class(ctx)
			if m_idx != INDEX_NONE {
				_pop_enclosing_only(ctx)
			}
		case ^ast.Property_Definition:
			if m == nil {
				continue
			}
			if .Computed in m.flags {
				if key_expr, ok := ast.property_key_as_expr(m.key); ok {
					_walk_expr_refs(ctx, key_expr)
				}
			}
			_walk_ts_type_refs(ctx, m.type_annotation)
			if m.value != nil {
				_push_this_class(ctx, cls_idx)
				p_idx := _find_child_sym_by_span(ctx.st, cls_idx, m.span)
				if p_idx != INDEX_NONE && _expr_is_callable(m.value) {
					_push_enclosing_only(ctx, p_idx)
					_walk_callable_expr_body_refs(ctx, m.value)
					_pop_enclosing_only(ctx)
				} else {
					_walk_expr_refs(ctx, m.value)
				}
				_pop_this_class(ctx)
			}
		case ^ast.Accessor_Property:
			if m != nil {
				if .Computed in m.flags {
					if key_expr, ok := ast.property_key_as_expr(m.key); ok {
						_walk_expr_refs(ctx, key_expr)
					}
				}
				_walk_ts_type_refs(ctx, m.type_annotation)
				if m.value != nil {
					_push_this_class(ctx, cls_idx)
					_walk_expr_refs(ctx, m.value)
					_pop_this_class(ctx)
				}
			}
		case ^ast.Static_Block:
			if m != nil {
				_push_this_class(ctx, cls_idx)
				for child in m.body {
					_walk_stmt_refs(ctx, child)
				}
				_pop_this_class(ctx)
			}
		}
	}
}

@(private = "file")
_walk_callable_expr_body_refs :: proc(ctx: ^_JS_Prog_Ctx, expr: ast.Expr) {
	unwrapped := _unwrap_ts_expr(expr)
	#partial switch e in unwrapped {
	case ^ast.Arrow_Function_Expr:
		if e != nil {
			_walk_ts_type_params_refs(ctx, e.type_parameters)
			_walk_formal_params_refs(ctx, e.params)
			_walk_ts_type_refs(ctx, e.return_type)
			switch b in e.body {
			case ^ast.Function_Body:
				if b != nil {
					for child in b.statements {
						_walk_stmt_refs(ctx, child)
					}
				}
			case ast.Expr:
				_walk_expr_refs(ctx, b)
			}
		}
	case ^ast.Function_Node:
		if e != nil {
			// Non-arrow function expression rebinds `this`.
			_push_this_class(ctx, INDEX_NONE)
			defer _pop_this_class(ctx)
			_walk_ts_type_params_refs(ctx, e.type_parameters)
			_walk_formal_params_refs(ctx, e.params)
			_walk_ts_type_refs(ctx, e.return_type)
			if e.body != nil {
				for child in e.body.statements {
					_walk_stmt_refs(ctx, child)
				}
			}
		}
	case:
		_walk_expr_refs(ctx, expr)
	}
}

@(private = "file")
_walk_formal_params_refs :: proc(ctx: ^_JS_Prog_Ctx, params: ^ast.Formal_Parameters) {
	if params == nil {
		return
	}
	for &p in params.items {
		_walk_ts_type_refs(ctx, p.type_annotation)
		_walk_expr_refs(ctx, p.initializer)
	}
	if params.rest != nil {
		_walk_ts_type_refs(ctx, params.rest.type_annotation)
	}
}

@(private = "package")
_walk_expr_refs :: proc(ctx: ^_JS_Prog_Ctx, expr: ast.Expr) {
	if expr == nil {
		return
	}
	#partial switch e in expr {
	case ^ast.Ident_Ref:
		if e != nil {
			if rawptr(e) not_in ctx.handled_idents {
				_emit_ident_ref(ctx, e, .Read, .Value)
			}
		}

	case ^ast.Call_Expr:
		if e == nil {
			return
		}
		_check_special_call_edges(ctx, e)
		_walk_callee_refs(ctx, e.callee, .Call)
		_walk_ts_type_args_refs(ctx, e.type_arguments)
		for arg in e.arguments {
			_walk_arg_refs(ctx, arg)
		}

	case ^ast.New_Expr:
		if e == nil {
			return
		}
		_walk_callee_refs(ctx, e.callee, .New)
		_walk_ts_type_args_refs(ctx, e.type_arguments)
		for arg in e.arguments {
			_walk_arg_refs(ctx, arg)
		}

	case ^ast.Static_Member_Expr:
		if e == nil {
			return
		}
		_walk_member_expr_refs(ctx, e, .Read)

	case ^ast.Computed_Member_Expr:
		if e != nil {
			_walk_expr_refs(ctx, e.object)
			_walk_expr_refs(ctx, e.expression)
		}

	case ^ast.Private_Field_Expr:
		if e != nil {
			_walk_private_field_expr_refs(ctx, e, .Read)
		}

	case ^ast.Import_Expr:
		if e != nil {
			sl, sc, _, _ := _span_to_1based(ctx.st.sf, e.span)
			if spec, ok := _static_string_of_expr(e.source); ok {
				_, _ = append(&ctx.st.edges, Extracted_Edge{
					kind          = .Dynamic_Import,
					specifier     = spec,
					imported_name = "*",
					line          = sl,
					col           = sc,
				})
			} else {
				ctx.st.has_dynamic = true
				_, _ = append(&ctx.st.edges, Extracted_Edge{
					kind       = .Dynamic_Import,
					specifier  = "<dynamic>",
					line       = sl,
					col        = sc,
					is_dynamic = true,
				})
				_walk_expr_refs(ctx, e.source)
			}
			_walk_expr_refs(ctx, e.options)
		}

	case ^ast.Assignment_Expr:
		if e != nil {
			_walk_assign_target_refs(ctx, e.left)
			_walk_expr_refs(ctx, e.right)
		}

	case ^ast.Update_Expr:
		if e != nil {
			if id, is_id := e.argument.(^ast.Ident_Ref); is_id && id != nil {
				_emit_ident_ref(ctx, id, .Write, .Value)
			} else {
				_walk_simple_assign_target_refs(ctx, e.argument)
			}
		}

	case ^ast.Unary_Expr:
		if e != nil {
			_walk_expr_refs(ctx, e.argument)
		}

	case ^ast.Binary_Expr:
		if e != nil {
			_walk_expr_refs(ctx, e.left)
			_walk_expr_refs(ctx, e.right)
		}

	case ^ast.Logical_Expr:
		if e != nil {
			_walk_expr_refs(ctx, e.left)
			_walk_expr_refs(ctx, e.right)
		}

	case ^ast.Conditional_Expr:
		if e != nil {
			_walk_expr_refs(ctx, e.test)
			_walk_expr_refs(ctx, e.consequent)
			_walk_expr_refs(ctx, e.alternate)
		}

	case ^ast.Sequence_Expr:
		if e != nil {
			for sub in e.expressions {
				_walk_expr_refs(ctx, sub)
			}
		}

	case ^ast.Await_Expr:
		if e != nil {
			_walk_expr_refs(ctx, e.argument)
		}

	case ^ast.Yield_Expr:
		if e != nil {
			_walk_expr_refs(ctx, e.argument)
		}

	case ^ast.Paren_Expr:
		if e != nil {
			_walk_expr_refs(ctx, e.expression)
		}

	case ^ast.Chain_Expr:
		if e != nil {
			switch ce in e.expression {
			case ^ast.Call_Expr:
				_walk_expr_refs(ctx, ce)
			case ^ast.Ts_Non_Null_Expr:
				_walk_expr_refs(ctx, ce)
			case ^ast.Computed_Member_Expr:
				_walk_expr_refs(ctx, ce)
			case ^ast.Static_Member_Expr:
				_walk_expr_refs(ctx, ce)
			case ^ast.Private_Field_Expr:
				_walk_expr_refs(ctx, ce)
			}
		}

	case ^ast.Template_Literal:
		if e != nil {
			for sub in e.expressions {
				_walk_expr_refs(ctx, sub)
			}
		}

	case ^ast.Tagged_Template_Expr:
		if e != nil {
			_walk_callee_refs(ctx, e.tag, .Call)
			_walk_ts_type_args_refs(ctx, e.type_arguments)
			if e.quasi != nil {
				for sub in e.quasi.expressions {
					_walk_expr_refs(ctx, sub)
				}
			}
		}

	case ^ast.Array_Expr:
		if e != nil {
			for elem in e.elements {
				#partial switch ae in elem {
				case ^ast.Spread_Element:
					if ae != nil {
						_walk_expr_refs(ctx, ae.argument)
					}
				case ^ast.Elision:
				case:
					if sub_expr, ok := ast.array_elem_as_expr(elem); ok {
						_walk_expr_refs(ctx, sub_expr)
					}
				}
			}
		}

	case ^ast.Object_Expr:
		if e != nil {
			for prop in e.properties {
				switch pk in prop {
				case ^ast.Object_Property:
					if pk != nil {
						if .Computed in pk.flags {
							if key_expr, ok := ast.property_key_as_expr(pk.key); ok {
								_walk_expr_refs(ctx, key_expr)
							}
						}
						_walk_expr_refs(ctx, pk.value)
					}
				case ^ast.Object_Method_Property:
					if pk != nil {
						if .Computed in pk.flags {
							if key_expr, ok := ast.property_key_as_expr(pk.key); ok {
								_walk_expr_refs(ctx, key_expr)
							}
						}
						if pk.value != nil {
							_walk_function_refs(ctx, pk.value)
						}
					}
				case ^ast.Spread_Element:
					if pk != nil {
						_walk_expr_refs(ctx, pk.argument)
					}
				}
			}
		}

	case ^ast.Arrow_Function_Expr:
		if e != nil {
			_walk_ts_type_params_refs(ctx, e.type_parameters)
			_walk_formal_params_refs(ctx, e.params)
			_walk_ts_type_refs(ctx, e.return_type)
			switch b in e.body {
			case ^ast.Function_Body:
				if b != nil {
					for child in b.statements {
						_walk_stmt_refs(ctx, child)
					}
				}
			case ast.Expr:
				_walk_expr_refs(ctx, b)
			}
		}

	case ^ast.Function_Node:
		_walk_function_refs(ctx, e)

	case ^ast.Class_Node:
		_walk_class_refs(ctx, e)

	case ^ast.Ts_As_Expr:
		if e != nil {
			_walk_expr_refs(ctx, e.expression)
			_walk_ts_type_refs(ctx, e.type_annotation)
		}

	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			_walk_expr_refs(ctx, e.expression)
			_walk_ts_type_refs(ctx, e.type_annotation)
		}

	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_walk_ts_type_refs(ctx, e.type_annotation)
			_walk_expr_refs(ctx, e.expression)
		}

	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			_walk_expr_refs(ctx, e.expression)
		}

	case ^ast.Ts_Instantiation_Expr:
		if e != nil {
			_walk_expr_refs(ctx, e.expression)
			_walk_ts_type_args_refs(ctx, e.type_arguments)
		}

	case ^ast.Jsx_Element:
		_walk_jsx_element_refs(ctx, e)

	case ^ast.Jsx_Fragment:
		if e != nil {
			for &c in e.children {
				_walk_jsx_child_refs(ctx, &c)
			}
		}
	}
}

@(private = "file")
_walk_callee_refs :: proc(ctx: ^_JS_Prog_Ctx, callee: ast.Expr, kind: Ref_Kind) {
	if callee == nil {
		return
	}
	unwrapped := _unwrap_ts_expr(callee)
	#partial switch c in unwrapped {
	case ^ast.Ident_Ref:
		if c != nil {
			ctx.handled_idents[rawptr(c)] = {}
			_emit_ident_ref(ctx, c, kind, .Value)
		}
	case ^ast.Static_Member_Expr:
		if c != nil {
			_walk_member_expr_refs(ctx, c, kind)
		}
	case ^ast.Private_Field_Expr:
		if c != nil {
			_walk_private_field_expr_refs(ctx, c, kind)
		}
	case:
		_walk_expr_refs(ctx, callee)
	}
}

@(private = "file")
_walk_member_expr_refs :: proc(ctx: ^_JS_Prog_Ctx, mem: ^ast.Static_Member_Expr, kind: Ref_Kind) {
	if mem == nil {
		return
	}
	// Check if `mem.object` is a namespace import (`import * as ns; ns.foo()`).
	if obj_id, is_id := mem.object.(^ast.Ident_Ref); is_id && obj_id != nil {
		if imp, is_imp := _resolve_ident_to_import(ctx, obj_id); is_imp && imp.is_namespace {
			ctx.handled_idents[rawptr(obj_id)] = {}
			sl, sc, _, _ := _span_to_1based(ctx.st.sf, mem.property.span)
			_, _ = append(&ctx.st.refs, Extracted_Ref{
				src_sym_idx       = _current_enclosing_sym_idx(ctx),
				local_dst_sym_idx = INDEX_NONE,
				import_edge_idx   = imp.edge_idx,
				target_name       = mem.property.name,
				target_ns         = .Value,
				kind              = kind,
				confidence        = .Exact,
				line              = sl,
				col               = sc,
			})
			return
		}
	}

	// Resolve `this.<member>` inside an enclosing class when `<member>` is declared on that class.
	if _, is_this := _unwrap_ts_expr(mem.object).(^ast.This_Expr); is_this && len(mem.property.name) > 0 {
		_walk_expr_refs(ctx, mem.object)
		if member_idx, found := _lookup_this_class_member(ctx, mem.property.name); found {
			sl, sc, _, _ := _span_to_1based(ctx.st.sf, mem.property.span)
			_, _ = append(&ctx.st.refs, Extracted_Ref{
				src_sym_idx       = _current_enclosing_sym_idx(ctx),
				local_dst_sym_idx = member_idx,
				import_edge_idx   = INDEX_NONE,
				target_name       = mem.property.name,
				target_ns         = .Value,
				kind              = kind,
				confidence        = .Exact,
				line              = sl,
				col               = sc,
			})
			return
		}
	} else {
		// Regular object member access: visit object normally before emitting heuristic ref.
		_walk_expr_refs(ctx, mem.object)
	}

	if len(mem.property.name) > 0 {
		sl, sc, _, _ := _span_to_1based(ctx.st.sf, mem.property.span)
		_, _ = append(&ctx.st.refs, Extracted_Ref{
			src_sym_idx       = _current_enclosing_sym_idx(ctx),
			local_dst_sym_idx = INDEX_NONE,
			import_edge_idx   = INDEX_NONE,
			target_name       = mem.property.name,
			target_ns         = .Value,
			kind              = kind,
			confidence        = .Heuristic,
			line              = sl,
			col               = sc,
		})
	}
}

@(private = "file")
_walk_private_field_expr_refs :: proc(ctx: ^_JS_Prog_Ctx, pfe: ^ast.Private_Field_Expr, kind: Ref_Kind) {
	if pfe == nil {
		return
	}
	_walk_expr_refs(ctx, pfe.object)
	if pfe.field == nil || len(pfe.field.name) == 0 {
		return
	}
	priv_name := pfe.field.name
	if s, err := arena.alloc_concat(ctx.st.scratch, "#", pfe.field.name); err == nil {
		priv_name = s
	}
	sl, sc, _, _ := _span_to_1based(ctx.st.sf, pfe.field.span)
	if _, is_this := _unwrap_ts_expr(pfe.object).(^ast.This_Expr); is_this {
		if member_idx, found := _lookup_this_class_member(ctx, priv_name); found {
			_, _ = append(&ctx.st.refs, Extracted_Ref{
				src_sym_idx       = _current_enclosing_sym_idx(ctx),
				local_dst_sym_idx = member_idx,
				import_edge_idx   = INDEX_NONE,
				target_name       = priv_name,
				target_ns         = .Value,
				kind              = kind,
				confidence        = .Exact,
				line              = sl,
				col               = sc,
			})
			return
		}
	}
	_, _ = append(&ctx.st.refs, Extracted_Ref{
		src_sym_idx       = _current_enclosing_sym_idx(ctx),
		local_dst_sym_idx = INDEX_NONE,
		import_edge_idx   = INDEX_NONE,
		target_name       = priv_name,
		target_ns         = .Value,
		kind              = kind,
		confidence        = .Heuristic,
		line              = sl,
		col               = sc,
	})
}

@(private = "file")
_walk_heritage_expr :: proc(ctx: ^_JS_Prog_Ctx, expr: ast.Expr, kind: Ref_Kind, ns: Target_Namespace) {
	if expr == nil {
		return
	}
	if id, is_id := expr.(^ast.Ident_Ref); is_id && id != nil {
		_emit_ident_ref(ctx, id, kind, ns)
		return
	}
	if mem, is_mem := expr.(^ast.Static_Member_Expr); is_mem && mem != nil {
		_walk_member_expr_refs(ctx, mem, kind)
		return
	}
	_walk_expr_refs(ctx, expr)
}

@(private = "file")
_walk_jsx_element_refs :: proc(ctx: ^_JS_Prog_Ctx, elem: ^ast.Jsx_Element) {
	if elem == nil {
		return
	}
	switch tag in elem.opening_element.name {
	case ^ast.Ident_Ref:
		if tag != nil {
			_emit_ident_ref(ctx, tag, .Jsx_Tag, .Value)
		}
	case ^ast.Jsx_Member_Expression:
		_walk_jsx_member_refs(ctx, tag)
	case ast.Jsx_Identifier, ^ast.Jsx_Namespaced_Name, ^ast.This_Expr:
	}

	_walk_ts_type_args_refs(ctx, elem.opening_element.type_arguments)
	for &attr in elem.opening_element.attributes {
		switch attr.kind {
		case .Expr:
			_walk_expr_refs(ctx, attr.value.expr)
		case .Element:
			_walk_jsx_element_refs(ctx, attr.value.element)
		case .Fragment:
			if attr.value.fragment != nil {
				for &c in attr.value.fragment.children {
					_walk_jsx_child_refs(ctx, &c)
				}
			}
		case .Spread:
			if attr.value.spread != nil {
				_walk_expr_refs(ctx, attr.value.spread.argument)
			}
		case .Boolean, .String:
		}
	}
	for &c in elem.children {
		_walk_jsx_child_refs(ctx, &c)
	}
}

@(private = "file")
_walk_jsx_member_refs :: proc(ctx: ^_JS_Prog_Ctx, m: ^ast.Jsx_Member_Expression) {
	if m == nil {
		return
	}
	if obj_id, ok := m.object.(^ast.Ident_Ref); ok && obj_id != nil {
		if imp, is_imp := _resolve_ident_to_import(ctx, obj_id); is_imp && imp.is_namespace {
			sl, sc, _, _ := _span_to_1based(ctx.st.sf, m.property.span)
			_, _ = append(&ctx.st.refs, Extracted_Ref{
				src_sym_idx       = _current_enclosing_sym_idx(ctx),
				local_dst_sym_idx = INDEX_NONE,
				import_edge_idx   = imp.edge_idx,
				target_name       = m.property.name,
				target_ns         = .Value,
				kind              = .Jsx_Tag,
				confidence        = .Exact,
				line              = sl,
				col               = sc,
			})
			return
		}
		_emit_ident_ref(ctx, obj_id, .Read, .Value)
	} else if nested, is_n := m.object.(^ast.Jsx_Member_Expression); is_n {
		_walk_jsx_member_refs(ctx, nested)
	}
}

@(private = "file")
_walk_jsx_child_refs :: proc(ctx: ^_JS_Prog_Ctx, c: ^ast.Jsx_Child) {
	if c == nil {
		return
	}
	switch c.kind {
	case .Element:
		_walk_jsx_element_refs(ctx, c.payload.element)
	case .Fragment:
		if c.payload.fragment != nil {
			for &sub in c.payload.fragment.children {
				_walk_jsx_child_refs(ctx, &sub)
			}
		}
	case .Expression_Container:
		_walk_expr_refs(ctx, c.payload.expr)
	case .Spread_Child:
		if c.payload.spread != nil {
			_walk_expr_refs(ctx, c.payload.spread.expression)
		}
	case .Text:
	}
}

@(private = "file")
_walk_arg_refs :: proc(ctx: ^_JS_Prog_Ctx, arg: ast.Argument) {
	if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp {
		if sp_el != nil {
			_walk_expr_refs(ctx, sp_el.argument)
		}
		return
	}
	if e, ok := ast.argument_as_expr(arg); ok {
		_walk_expr_refs(ctx, e)
	}
}

@(private = "file")
_walk_assign_target_refs :: proc(ctx: ^_JS_Prog_Ctx, t: ast.Assign_Target) {
	#partial switch n in t {
	case ^ast.Ident_Ref:
		if n != nil {
			_emit_ident_ref(ctx, n, .Write, .Value)
		}
	case ^ast.Static_Member_Expr:
		_walk_member_expr_refs(ctx, n, .Write)
	case ^ast.Private_Field_Expr:
		_walk_private_field_expr_refs(ctx, n, .Write)
	case ^ast.Computed_Member_Expr:
		if n != nil {
			_walk_expr_refs(ctx, n.object)
			_walk_expr_refs(ctx, n.expression)
		}
	case ^ast.Array_Assign_Target:
		if n != nil {
			for elem in n.elements {
				if wd, is_wd := elem.(^ast.Assign_Target_With_Default); is_wd && wd != nil {
					_walk_assign_target_refs(ctx, wd.binding)
					_walk_expr_refs(ctx, wd.init)
				} else if at, is_at := elem.(ast.Assign_Target); is_at {
					_walk_assign_target_refs(ctx, at)
				}
			}
			if n.rest != nil {
				_walk_assign_target_refs(ctx, n.rest.target)
			}
		}
	case ^ast.Object_Assign_Target:
		if n != nil {
			for prop in n.properties {
				switch p in prop {
				case ^ast.Assign_Target_Property_Ident:
					if p != nil && p.binding != nil {
						_emit_ident_ref(ctx, p.binding, .Write, .Value)
						_walk_expr_refs(ctx, p.init)
					}
				case ^ast.Assign_Target_Property_Property:
					if p != nil {
						switch b in p.binding {
						case ^ast.Assign_Target_With_Default:
							if b != nil {
								_walk_assign_target_refs(ctx, b.binding)
								_walk_expr_refs(ctx, b.init)
							}
						case ast.Assign_Target:
							_walk_assign_target_refs(ctx, b)
						}
					}
				}
			}
			if n.rest != nil {
				_walk_assign_target_refs(ctx, n.rest.target)
			}
		}
	}
}

@(private = "file")
_walk_simple_assign_target_refs :: proc(ctx: ^_JS_Prog_Ctx, t: ast.Simple_Assign_Target) {
	#partial switch n in t {
	case ^ast.Ident_Ref:
		if n != nil {
			_emit_ident_ref(ctx, n, .Write, .Value)
		}
	case ^ast.Static_Member_Expr:
		_walk_member_expr_refs(ctx, n, .Write)
	case ^ast.Private_Field_Expr:
		_walk_private_field_expr_refs(ctx, n, .Write)
	case ^ast.Computed_Member_Expr:
		if n != nil {
			_walk_expr_refs(ctx, n.object)
			_walk_expr_refs(ctx, n.expression)
		}
	}
}

@(private = "file")
_walk_ts_type_refs :: proc(ctx: ^_JS_Prog_Ctx, t: ast.Ts_Type) {
	if t == nil {
		return
	}
	#partial switch n in t {
	case ^ast.Ts_Type_Reference:
		if n != nil {
			if n.qualified != nil {
				_walk_ts_qualified_name_refs(ctx, n.qualified, .Type)
			} else {
				_emit_ident_ref(ctx, &n.ident, .Type, .Type)
			}
			_walk_ts_type_args_refs(ctx, n.type_arguments)
		}
	case ^ast.Ts_Type_Query:
		if n != nil {
			switch en in n.expr_name {
			case ^ast.Ident_Ref:
				if en != nil {
					_emit_ident_ref(ctx, en, .Value_As_Type, .Value)
				}
			case ^ast.Ts_Qualified_Name:
				_walk_ts_qualified_name_refs(ctx, en, .Value_As_Type)
			case ^ast.Ts_Import_Type:
				_walk_ts_type_refs(ctx, en)
			case ^ast.This_Expr:
			}
		}
	case ^ast.Ts_Import_Type:
		if n != nil && n.source != nil {
			sl, sc, _, _ := _span_to_1based(ctx.st.sf, n.source.span)
			imp_name := _ts_import_type_root(n.qualifier)
			_, _ = append(&ctx.st.edges, Extracted_Edge{
				kind          = .Import_Type,
				specifier     = string(n.source.value),
				imported_name = imp_name if len(imp_name) > 0 else "*",
				line          = sl,
				col           = sc,
				is_type_only  = true,
			})
			_walk_ts_type_args_refs(ctx, n.type_arguments)
		}
	case ^ast.Ts_Array_Type:
		if n != nil {
			_walk_ts_type_refs(ctx, n.element_type)
		}
	case ^ast.Ts_Union_Type:
		if n != nil {
			for sub in n.types {
				_walk_ts_type_refs(ctx, sub)
			}
		}
	case ^ast.Ts_Intersection_Type:
		if n != nil {
			for sub in n.types {
				_walk_ts_type_refs(ctx, sub)
			}
		}
	case ^ast.Ts_Tuple_Type:
		if n != nil {
			for elem in n.element_types {
				if opt, is_o := elem.(^ast.Ts_Optional_Type); is_o && opt != nil {
					_walk_ts_type_refs(ctx, opt.type_annotation)
				} else if rst, is_r := elem.(^ast.Ts_Rest_Type); is_r && rst != nil {
					_walk_ts_type_refs(ctx, rst.type_annotation)
				} else if sub, ok := ast.ts_tuple_elem_as_type(elem); ok {
					_walk_ts_type_refs(ctx, sub)
				}
			}
		}
	case ^ast.Ts_Parenthesized_Type:
		if n != nil {
			_walk_ts_type_refs(ctx, n.type_annotation)
		}
	case ^ast.Ts_Indexed_Access_Type:
		if n != nil {
			_walk_ts_type_refs(ctx, n.object_type)
			_walk_ts_type_refs(ctx, n.index_type)
		}
	case ^ast.Ts_Type_Literal:
		if n != nil {
			for sig in n.members {
				_walk_ts_sig_refs(ctx, sig)
			}
		}
	case ^ast.Ts_Function_Type:
		if n != nil {
			_walk_ts_type_params_refs(ctx, n.type_parameters)
			_walk_formal_params_refs(ctx, n.params)
			_walk_ts_type_refs(ctx, n.return_type)
		}
	case ^ast.Ts_Constructor_Type:
		if n != nil {
			_walk_ts_type_params_refs(ctx, n.type_parameters)
			_walk_formal_params_refs(ctx, n.params)
			_walk_ts_type_refs(ctx, n.return_type)
		}
	case ^ast.Ts_Conditional_Type:
		if n != nil {
			_walk_ts_type_refs(ctx, n.check_type)
			_walk_ts_type_refs(ctx, n.extends_type)
			_walk_ts_type_refs(ctx, n.true_type)
			_walk_ts_type_refs(ctx, n.false_type)
		}
	case ^ast.Ts_Mapped_Type:
		if n != nil {
			if n.type_parameter != nil {
				_walk_ts_type_refs(ctx, n.type_parameter.constraint)
				_walk_ts_type_refs(ctx, n.type_parameter.default_type)
			}
			_walk_ts_type_refs(ctx, n.name_type)
			_walk_ts_type_refs(ctx, n.type_annotation)
		}
	case ^ast.Ts_Type_Operator:
		if n != nil {
			_walk_ts_type_refs(ctx, n.type_annotation)
		}
	case ^ast.Ts_Type_Predicate:
		if n != nil {
			_walk_ts_type_refs(ctx, n.type_annotation)
		}
	}
}

@(private = "file")
_walk_ts_type_params_refs :: proc(ctx: ^_JS_Prog_Ctx, tp: ^ast.Ts_Type_Parameter_Declaration) {
	if tp == nil {
		return
	}
	for &p in tp.params {
		_walk_ts_type_refs(ctx, p.constraint)
		_walk_ts_type_refs(ctx, p.default_type)
	}
}

@(private = "file")
_walk_ts_sig_refs :: proc(ctx: ^_JS_Prog_Ctx, sig: ast.Ts_Signature) {
	switch s in sig {
	case ^ast.Ts_Property_Signature:
		if s != nil {
			_walk_ts_type_refs(ctx, s.type_annotation)
		}
	case ^ast.Ts_Method_Signature:
		if s != nil {
			_walk_ts_type_params_refs(ctx, s.type_parameters)
			_walk_formal_params_refs(ctx, s.params)
			_walk_ts_type_refs(ctx, s.return_type)
		}
	case ^ast.Ts_Call_Signature_Declaration:
		if s != nil {
			_walk_ts_type_params_refs(ctx, s.type_parameters)
			_walk_formal_params_refs(ctx, s.params)
			_walk_ts_type_refs(ctx, s.return_type)
		}
	case ^ast.Ts_Construct_Signature_Declaration:
		if s != nil {
			_walk_ts_type_params_refs(ctx, s.type_parameters)
			_walk_formal_params_refs(ctx, s.params)
			_walk_ts_type_refs(ctx, s.return_type)
		}
	case ^ast.Ts_Index_Signature:
		if s != nil {
			_walk_ts_type_refs(ctx, s.type_annotation)
		}
	}
}

@(private = "file")
_walk_ts_type_args_refs :: proc(ctx: ^_JS_Prog_Ctx, args: ^ast.Ts_Type_Parameter_Instantiation) {
	if args == nil {
		return
	}
	for p in args.params {
		_walk_ts_type_refs(ctx, p)
	}
}

@(private = "file")
_walk_ts_type_name_refs :: proc(ctx: ^_JS_Prog_Ctx, tn: ast.Ts_Type_Name, kind: Ref_Kind) {
	switch n in tn {
	case ^ast.Ident_Ref:
		if n != nil {
			_emit_ident_ref(ctx, n, kind, .Type)
		}
	case ^ast.Ts_Qualified_Name:
		_walk_ts_qualified_name_refs(ctx, n, kind)
	case ^ast.This_Expr:
	}
}

@(private = "file")
_walk_ts_qualified_name_refs :: proc(ctx: ^_JS_Prog_Ctx, qn: ^ast.Ts_Qualified_Name, kind: Ref_Kind) {
	if qn == nil {
		return
	}
	if left_id, ok := qn.left.(^ast.Ident_Ref); ok && left_id != nil && qn.right != nil {
		if imp, is_imp := _resolve_ident_to_import(ctx, left_id); is_imp && imp.is_namespace {
			sl, sc, _, _ := _span_to_1based(ctx.st.sf, qn.right.span)
			_, _ = append(&ctx.st.refs, Extracted_Ref{
				src_sym_idx       = _current_enclosing_sym_idx(ctx),
				local_dst_sym_idx = INDEX_NONE,
				import_edge_idx   = imp.edge_idx,
				target_name       = qn.right.name,
				target_ns         = .Value if kind == .Value_As_Type else .Type,
				kind              = kind,
				confidence        = .Exact,
				line              = sl,
				col               = sc,
			})
			return
		}
		_emit_ident_ref(ctx, left_id, kind, .Value if kind == .Value_As_Type else .Type)
	} else if nested, is_n := qn.left.(^ast.Ts_Qualified_Name); is_n {
		_walk_ts_qualified_name_refs(ctx, nested, kind)
	}
}

// =============================================================================
// Special Calls: `require(...)` and `import.meta.glob(...)`
// =============================================================================

@(private = "file")
_check_special_call_edges :: proc(ctx: ^_JS_Prog_Ctx, call: ^ast.Call_Expr) {
	if call == nil || len(call.arguments) == 0 {
		return
	}
	sl, sc, _, _ := _span_to_1based(ctx.st.sf, call.span)

	// `require("...")` or dynamic `require(expr)`
	if id, is_id := call.callee.(^ast.Ident_Ref); is_id && id != nil && id.name == "require" {
		if arg0, ok := ast.argument_as_expr(call.arguments[0]); ok {
			if spec, is_static := _static_string_of_expr(arg0); is_static {
				_, _ = append(&ctx.st.edges, Extracted_Edge{
					kind          = .Require,
					specifier     = spec,
					imported_name = "*",
					line          = sl,
					col           = sc,
				})
			} else {
				ctx.st.has_dynamic = true
				_, _ = append(&ctx.st.edges, Extracted_Edge{
					kind       = .Require,
					specifier  = "<dynamic>",
					line       = sl,
					col        = sc,
					is_dynamic = true,
				})
			}
		}
		return
	}

	// `import.meta.glob("..." | ["...", "!..."])` (including TS casts like `(import.meta as GlobMeta).glob(...)`)
	if mem, is_mem := _unwrap_meta_casts(call.callee).(^ast.Static_Member_Expr); is_mem && mem != nil {
		if _, is_meta := _unwrap_meta_casts(mem.object).(^ast.Import_Meta); is_meta && (mem.property.name == "glob" || mem.property.name == "globEager") {
			if arg0, ok := ast.argument_as_expr(call.arguments[0]); ok {
				scratch_alloc := arena.allocator(ctx.st.scratch)
				pos := make([dynamic]string, 0, 4, scratch_alloc)
				neg := make([dynamic]string, 0, 2, scratch_alloc)
				if spec, is_static := _static_string_of_expr(arg0); is_static && len(spec) > 0 {
					if spec[0] != '!' {
						_, _ = append(&pos, spec)
					}
				} else if arr, is_arr := arg0.(^ast.Array_Expr); is_arr && arr != nil {
					for elem in arr.elements {
						if el_expr, ok_e := ast.array_elem_as_expr(elem); ok_e {
							if s, ok_s := _static_string_of_expr(el_expr); ok_s && len(s) > 0 {
								if s[0] == '!' {
									if len(s) > 1 {
										_, _ = append(&neg, s[1:])
									}
								} else {
									_, _ = append(&pos, s)
								}
							}
						}
					}
				}
				if len(pos) > 0 {
					_, _ = append(&ctx.st.edges, Extracted_Edge{
						kind           = .Glob_Import,
						specifier      = pos[0],
						imported_name  = "*",
						line           = sl,
						col            = sc,
						glob_positives = pos[:],
						glob_negatives = neg[:],
					})
				}
			}
		}
	}
}

@(private = "file", require_results)
_unwrap_meta_casts :: proc "contextless" (expr: ast.Expr) -> ast.Expr {
	cur := expr
	for _ in 0 ..< 16 {
		#partial switch e in cur {
		case ^ast.Paren_Expr:
			if e == nil {
				return cur
			}
			cur = e.expression
		case ^ast.Ts_As_Expr:
			if e == nil {
				return cur
			}
			cur = e.expression
		case ^ast.Ts_Satisfies_Expr:
			if e == nil {
				return cur
			}
			cur = e.expression
		case ^ast.Ts_Type_Assertion:
			if e == nil {
				return cur
			}
			cur = e.expression
		case ^ast.Ts_Non_Null_Expr:
			if e == nil {
				return cur
			}
			cur = e.expression
		case:
			return cur
		}
	}
	return cur
}

// =============================================================================
// Identifier Reference Resolution & Emission (Red-Team B6 & B7)
// =============================================================================

@(private = "file")
_emit_ident_ref :: proc(
	ctx: ^_JS_Prog_Ctx,
	ident: ^ast.Ident_Ref,
	kind: Ref_Kind,
	ns: Target_Namespace,
) {
	if ident == nil || len(ident.name) == 0 {
		return
	}
	sl, sc, _, _ := _span_to_1based(ctx.st.sf, ident.span)
	src_sym := _current_enclosing_sym_idx(ctx)

	// 1. Check semantic resolution first.
	if ctx.sem != nil && !syntax.reference_id_is_none(ident.reference_id) && int(ident.reference_id) < len(ctx.sem.scoping.references) {
		sym_id := ctx.sem.scoping.references.symbol_id[ident.reference_id]
		if !syntax.symbol_id_is_none(sym_id) {
			// Imported binding (or namespace-destructured binding, B7!).
			if imp, is_imp := ctx.sem_sym_to_import[sym_id]; is_imp {
				if imp.is_namespace {
					return
				}
				// Red-Team B6: ALWAYS store `imp.imported_name` (target export name), NEVER local alias!
				eff_ns := Target_Namespace.Type if (ns == .Type || imp.is_type_only) else ns
				_, _ = append(&ctx.st.refs, Extracted_Ref{
					src_sym_idx       = src_sym,
					local_dst_sym_idx = INDEX_NONE,
					import_edge_idx   = imp.edge_idx,
					target_name       = imp.imported_name,
					target_ns         = eff_ns,
					kind              = kind,
					confidence        = .Exact,
					line              = sl,
					col               = sc,
				})
				return
			}
			// Local extracted symbol.
			if local_idx, is_local := ctx.sem_sym_to_idx[sym_id]; is_local {
				// Avoid self-ref only when referencing same symbol? Actually recursive calls ARE valid refs!
				_, _ = append(&ctx.st.refs, Extracted_Ref{
					src_sym_idx       = src_sym,
					local_dst_sym_idx = local_idx,
					import_edge_idx   = INDEX_NONE,
					target_name       = ctx.st.symbols[local_idx].name,
					target_ns         = ns,
					kind              = kind,
					confidence        = .Exact,
					line              = sl,
					col               = sc,
				})
				return
			}
			// Resolved to a local parameter / non-indexed local variable -> do NOT mis-attribute to outer name!
			return
		}
	}

	// 2. Fallback for cross-script host references (e.g. Svelte `<script>` calling `<script module>` fn or import).
	if imp, is_imp := ctx.st.imports_by_name[ident.name]; is_imp {
		if imp.is_namespace {
			return
		}
		eff_ns := Target_Namespace.Type if (ns == .Type || imp.is_type_only) else ns
		_, _ = append(&ctx.st.refs, Extracted_Ref{
			src_sym_idx       = src_sym,
			local_dst_sym_idx = INDEX_NONE,
			import_edge_idx   = imp.edge_idx,
			target_name       = imp.imported_name,
			target_ns         = eff_ns,
			kind              = kind,
			confidence        = .Exact,
			line              = sl,
			col               = sc,
		})
		return
	}
	if local_idx, is_local := ctx.st.syms_by_name[ident.name]; is_local {
		_, _ = append(&ctx.st.refs, Extracted_Ref{
			src_sym_idx       = src_sym,
			local_dst_sym_idx = local_idx,
			import_edge_idx   = INDEX_NONE,
			target_name       = ctx.st.symbols[local_idx].name,
			target_ns         = ns,
			kind              = kind,
			confidence        = .Exact,
			line              = sl,
			col               = sc,
		})
	}
}

@(private = "file", require_results)
_resolve_ident_to_import :: proc(ctx: ^_JS_Prog_Ctx, ident: ^ast.Ident_Ref) -> (_Import_Binding_Info, bool) {
	if ident == nil {
		return {}, false
	}
	if ctx.sem != nil && !syntax.reference_id_is_none(ident.reference_id) && int(ident.reference_id) < len(ctx.sem.scoping.references) {
		sym_id := ctx.sem.scoping.references.symbol_id[ident.reference_id]
		if !syntax.symbol_id_is_none(sym_id) {
			if imp, ok := ctx.sem_sym_to_import[sym_id]; ok {
				return imp, true
			}
			return {}, false
		}
	}
	if imp, ok := ctx.st.imports_by_name[ident.name]; ok {
		return imp, true
	}
	return {}, false
}

// Red-Team B7: Handles `const { foo, bar: baz } = ns;` where `ns` is a namespace import (`import * as ns from "./m"`),
// binding `foo` -> `(ns.edge_idx, "foo")` and `baz` -> `(ns.edge_idx, "bar")` so `foo()` / `baz()` emit exact refs!
@(private = "file")
_try_register_ns_destructuring :: proc(ctx: ^_JS_Prog_Ctx, pat: ast.Binding_Pattern, init: ast.Expr) {
	obj_pat, is_obj := pat.(^ast.Object_Pattern)
	if !is_obj || obj_pat == nil {
		return
	}
	init_id, is_id := _unwrap_ts_expr(init).(^ast.Ident_Ref)
	if !is_id || init_id == nil {
		return
	}
	imp, is_imp := _resolve_ident_to_import(ctx, init_id)
	if !is_imp || !imp.is_namespace {
		return
	}

	for &prop in obj_pat.properties {
		if prop.computed {
			continue
		}
		orig_name := ""
		if prop.key == nil {
			orig_name = prop.ident_key.name
		} else if lit, is_s := prop.key.(^ast.String_Literal); is_s && lit != nil {
			orig_name = string(lit.value)
		} else if kid, is_k := prop.key.(^ast.Ident_Name); is_k && kid != nil {
			orig_name = kid.name
		}
		if len(orig_name) == 0 {
			continue
		}
		target_pat := prop.value
		if ap, is_ap := target_pat.(^ast.Assignment_Pattern); is_ap && ap != nil {
			target_pat = ap.left
		}
		if bi, is_bi := target_pat.(^ast.Binding_Ident); is_bi && bi != nil {
			_register_import_binding(ctx, bi, _Import_Binding_Info{
				edge_idx      = imp.edge_idx,
				imported_name = orig_name,
				is_namespace  = false,
				is_type_only  = imp.is_type_only,
			})
		}
	}
}

// =============================================================================
// Stable Offset-Free Symbol Key Generation (Red-Team B5) & Helpers
// =============================================================================

@(private = "package", require_results)
_emit_symbol :: proc(
	st: ^_JS_Extract_State,
	region: string,
	ns_kind: string,
	parent_chain: string,
	name: string,
	qualname: string,
	sym_in: Extracted_Symbol,
) -> u32 {
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, len(region) + len(ns_kind) + len(parent_chain) + len(name) + 8, arena.allocator(st.scratch))
	_ = strings.write_string(&b, region)
	_ = strings.write_byte(&b, ':')
	_ = strings.write_string(&b, ns_kind)
	_ = strings.write_byte(&b, ':')
	if len(parent_chain) > 0 {
		_ = strings.write_string(&b, parent_chain)
		_ = strings.write_byte(&b, '.')
	}
	_ = strings.write_string(&b, name)
	base_key := strings.to_string(b)

	final_key := _dedup_symbol_key(st, base_key)
	sym := sym_in
	sym.symbol_key = final_key
	if len(sym.qualname) == 0 {
		sym.qualname = qualname
	}
	idx := u32(len(st.symbols))
	_, _ = append(&st.symbols, sym)
	return idx
}

@(private = "package", require_results)
_emit_default_symbol :: proc(
	st: ^_JS_Extract_State,
	region: string,
	sym_in: Extracted_Symbol,
) -> u32 {
	base_key, _ := arena.alloc_concat(st.scratch, region, ":default")
	final_key := _dedup_symbol_key(st, base_key)
	sym := sym_in
	sym.symbol_key = final_key
	sym.export_name = "default"
	sym.has_export = true
	sym.is_default = true
	idx := u32(len(st.symbols))
	_, _ = append(&st.symbols, sym)
	return idx
}

@(private = "file", require_results)
_dedup_symbol_key :: proc(st: ^_JS_Extract_State, base_key: string) -> string {
	cnt := st.key_counts[base_key]
	cnt += 1
	st.key_counts[base_key] = cnt
	if cnt == 1 {
		return base_key
	}
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, len(base_key) + 8, arena.allocator(st.scratch))
	_ = strings.write_string(&b, base_key)
	_ = strings.write_byte(&b, '#')
	_write_u32(&b, cnt)
	return strings.to_string(b)
}

@(private = "file")
_write_u32 :: proc(b: ^strings.Builder, v: u32) {
	if v == 0 {
		_ = strings.write_byte(b, '0')
		return
	}
	buf: [16]u8 = ---
	i := len(buf)
	n := v
	for n > 0 {
		i -= 1
		buf[i] = u8('0' + (n % 10))
		n /= 10
	}
	_ = strings.write_string(b, string(buf[i:]))
}

@(private = "file")
_register_local_sym :: proc(ctx: ^_JS_Prog_Ctx, bi: ^ast.Binding_Ident, idx: u32, is_type: bool) {
	if bi == nil {
		return
	}
	if !syntax.symbol_id_is_none(bi.symbol_id) {
		if _, exists := ctx.sem_sym_to_idx[bi.symbol_id]; !exists {
			ctx.sem_sym_to_idx[bi.symbol_id] = idx
		}
	}
	if ctx.func_depth == 0 && len(bi.name) > 0 {
		if is_type {
			ctx.local_typ_sym_by_name[bi.name] = idx
		} else {
			ctx.local_val_sym_by_name[bi.name] = idx
		}
		if _, exists := ctx.st.syms_by_name[bi.name]; !exists {
			ctx.st.syms_by_name[bi.name] = idx
		}
	}
}

@(private = "file", require_results)
_lookup_binding_sym_idx :: proc(ctx: ^_JS_Prog_Ctx, bi: ^ast.Binding_Ident) -> (u32, bool) {
	if bi == nil {
		return INDEX_NONE, false
	}
	if !syntax.symbol_id_is_none(bi.symbol_id) {
		if idx, ok := ctx.sem_sym_to_idx[bi.symbol_id]; ok {
			return idx, true
		}
	}
	if idx, ok := ctx.local_val_sym_by_name[bi.name]; ok {
		return idx, true
	}
	return INDEX_NONE, false
}

@(private = "file")
_register_class_member :: proc(ctx: ^_JS_Prog_Ctx, cls_idx: u32, member_name: string, member_sym_idx: u32) {
	if cls_idx == INDEX_NONE || len(member_name) == 0 {
		return
	}
	_, members_ptr, inserted, _ := map_entry(&ctx.class_member_map, cls_idx)
	if members_ptr == nil {
		return
	}
	if inserted {
		members_ptr^ = make(map[string]u32, 8, arena.allocator(ctx.st.scratch))
	}
	if existing_idx, exists := members_ptr^[member_name]; !exists {
		members_ptr^[member_name] = member_sym_idx
	} else if int(existing_idx) < len(ctx.st.symbols) && int(member_sym_idx) < len(ctx.st.symbols) {
		if ctx.st.symbols[existing_idx].kind == .Setter && ctx.st.symbols[member_sym_idx].kind == .Getter {
			members_ptr^[member_name] = member_sym_idx
		}
	}
}

@(private = "file")
_push_this_class :: proc(ctx: ^_JS_Prog_Ctx, cls_idx: u32) {
	_, _ = append(&ctx.this_class_stack, cls_idx)
}

@(private = "file")
_pop_this_class :: proc(ctx: ^_JS_Prog_Ctx) {
	if len(ctx.this_class_stack) > 0 {
		_ = pop(&ctx.this_class_stack)
	}
}

@(private = "file", require_results)
_lookup_this_class_member :: proc(ctx: ^_JS_Prog_Ctx, member_name: string) -> (u32, bool) {
	if len(ctx.this_class_stack) == 0 || len(member_name) == 0 {
		return INDEX_NONE, false
	}
	cls_idx := ctx.this_class_stack[len(ctx.this_class_stack) - 1]
	if cls_idx == INDEX_NONE {
		return INDEX_NONE, false
	}
	if members, has_cls := ctx.class_member_map[cls_idx]; has_cls {
		if sym_idx, found := members[member_name]; found {
			return sym_idx, true
		}
	}
	return INDEX_NONE, false
}

@(private = "file")
_push_enclosing :: proc(ctx: ^_JS_Prog_Ctx, sym_idx: u32, name: string) {
	_, _ = append(&ctx.enclosing_stack, sym_idx)
	_, _ = append(&ctx.parent_name_stack, name)
}

@(private = "file")
_pop_enclosing :: proc(ctx: ^_JS_Prog_Ctx) {
	if len(ctx.enclosing_stack) > 1 {
		_ = pop(&ctx.enclosing_stack)
	}
	if len(ctx.parent_name_stack) > 0 {
		_ = pop(&ctx.parent_name_stack)
	}
}

@(private = "file")
_push_enclosing_only :: proc(ctx: ^_JS_Prog_Ctx, sym_idx: u32) {
	_, _ = append(&ctx.enclosing_stack, sym_idx)
}

@(private = "file")
_pop_enclosing_only :: proc(ctx: ^_JS_Prog_Ctx) {
	if len(ctx.enclosing_stack) > 1 {
		_ = pop(&ctx.enclosing_stack)
	}
}

@(private = "file", require_results)
_current_enclosing_sym_idx :: #force_inline proc "contextless" (ctx: ^_JS_Prog_Ctx) -> u32 {
	if len(ctx.enclosing_stack) == 0 {
		return ctx.module_sym_idx
	}
	return ctx.enclosing_stack[len(ctx.enclosing_stack) - 1]
}

@(private = "file", require_results)
_current_parent_sym_idx :: #force_inline proc "contextless" (ctx: ^_JS_Prog_Ctx) -> u32 {
	if len(ctx.enclosing_stack) <= 1 {
		return INDEX_NONE
	}
	return ctx.enclosing_stack[len(ctx.enclosing_stack) - 1]
}

@(private = "file", require_results)
_current_parent_chain :: proc(ctx: ^_JS_Prog_Ctx) -> string {
	if len(ctx.parent_name_stack) == 0 {
		return ""
	}
	if len(ctx.parent_name_stack) == 1 {
		return ctx.parent_name_stack[0]
	}
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, 64, arena.allocator(ctx.st.scratch))
	for seg, i in ctx.parent_name_stack {
		if i > 0 {
			_ = strings.write_byte(&b, '.')
		}
		_ = strings.write_string(&b, seg)
	}
	return strings.to_string(b)
}

@(private = "file", require_results)
_make_qualname :: proc(ctx: ^_JS_Prog_Ctx, name: string) -> string {
	chain := _current_parent_chain(ctx)
	if len(chain) == 0 {
		return name
	}
	q, err := arena.alloc_concat(ctx.st.scratch, chain, ".", name)
	if err != nil {
		return name
	}
	return q
}

@(private = "file", require_results)
_find_child_sym_by_span :: proc "contextless" (st: ^_JS_Extract_State, parent_idx: u32, s: sp.Span) -> u32 {
	for &sym, i in st.symbols {
		if sym.parent_idx == parent_idx && sym.byte_start == s.start && sym.byte_end == s.end {
			return u32(i)
		}
	}
	return INDEX_NONE
}

// =============================================================================
// AST Introspection, Signature & JSDoc Extraction Helpers
// =============================================================================

@(private = "package", require_results)
_span_to_1based :: proc "contextless" (sf: ^source.Source_File, s: sp.Span) -> (sl, sc, el, ec: u32) {
	if sf == nil || !sp.is_valid(s) {
		return 1, 1, 1, 1
	}
	lc_s := source.offset_to_line_col(sf, s.start)
	lc_e := source.offset_to_line_col(sf, s.end)
	return lc_s.line + 1, lc_s.col_utf8 + 1, lc_e.line + 1, lc_e.col_utf8 + 1
}

@(private = "file", require_results)
_unwrap_ts_expr :: proc "contextless" (expr: ast.Expr) -> ast.Expr {
	cur := expr
	for _ in 0 ..< 8 {
		#partial switch e in cur {
		case ^ast.Ts_As_Expr:
			if e == nil {
				return cur
			}
			cur = e.expression
		case ^ast.Ts_Satisfies_Expr:
			if e == nil {
				return cur
			}
			cur = e.expression
		case ^ast.Ts_Non_Null_Expr:
			if e == nil {
				return cur
			}
			cur = e.expression
		case ^ast.Ts_Type_Assertion:
			if e == nil {
				return cur
			}
			cur = e.expression
		case ^ast.Ts_Instantiation_Expr:
			if e == nil {
				return cur
			}
			cur = e.expression
		case ^ast.Paren_Expr:
			if e == nil {
				return cur
			}
			cur = e.expression
		case:
			return cur
		}
	}
	return cur
}

@(private = "file", require_results)
_expr_is_callable :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	u := _unwrap_ts_expr(expr)
	#partial switch _ in u {
	case ^ast.Arrow_Function_Expr, ^ast.Function_Node:
		return true
	}
	return false
}

@(private = "file", require_results)
_expr_is_async_callable :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	u := _unwrap_ts_expr(expr)
	#partial switch e in u {
	case ^ast.Arrow_Function_Expr:
		return e != nil && (.Async in e.flags)
	case ^ast.Function_Node:
		return e != nil && (.Async in e.flags)
	}
	return false
}

@(private = "file", require_results)
_is_svelte_props_init :: proc "contextless" (init: ast.Expr) -> bool {
	if init == nil {
		return false
	}
	u := _unwrap_ts_expr(init)
	call, ok := u.(^ast.Call_Expr)
	if !ok || call == nil {
		return false
	}
	if id, is_id := call.callee.(^ast.Ident_Ref); is_id && id != nil && id.name == "$props" {
		return true
	}
	return false
}

@(private = "file", require_results)
_static_string_of_expr :: proc "contextless" (expr: ast.Expr) -> (string, bool) {
	if lit, is_s := expr.(^ast.String_Literal); is_s && lit != nil {
		return string(lit.value), true
	}
	if tl, is_tl := expr.(^ast.Template_Literal); is_tl && tl != nil {
		if len(tl.expressions) == 0 && len(tl.quasis) == 1 && (.Cooked_Invalid not_in tl.quasis[0].flags) {
			return string(tl.quasis[0].cooked), true
		}
	}
	return "", false
}

@(private = "file", require_results)
_module_export_name :: proc "contextless" (name: ast.Module_Export_Name) -> string {
	switch n in name {
	case ^ast.Ident_Name:
		if n != nil {
			return n.name
		}
	case ^ast.Ident_Ref:
		if n != nil {
			return n.name
		}
	case ^ast.String_Literal:
		if n != nil {
			return string(n.value)
		}
	}
	return ""
}

@(private = "file", require_results)
_property_key_name :: proc(a: ^arena.Arena, key: ast.Property_Key) -> string {
	#partial switch k in key {
	case ^ast.Ident_Name:
		if k != nil {
			return k.name
		}
	case ^ast.Ident_Ref:
		if k != nil {
			return k.name
		}
	case ^ast.Private_Ident:
		if k != nil && len(k.name) > 0 {
			if s, err := arena.alloc_concat(a, "#", k.name); err == nil {
				return s
			}
			return k.name
		}
	case ^ast.String_Literal:
		if k != nil {
			return string(k.value)
		}
	case ^ast.Numeric_Literal:
		if k != nil {
			return k.raw
		}
	}
	return ""
}

@(private = "file", require_results)
_ts_import_type_root :: proc "contextless" (q: ast.Ts_Import_Type_Qualifier) -> string {
	cur := q
	for _ in 0 ..< 32 {
		switch n in cur {
		case ^ast.Ident_Name:
			if n != nil {
				return n.name
			}
			return ""
		case ^ast.Ts_Import_Type_Qualified_Name:
			if n == nil {
				return ""
			}
			cur = n.left
		case nil:
			return ""
		}
	}
	return ""
}

@(private = "file", require_results)
_extract_func_signature :: proc(a: ^arena.Arena, sf: ^source.Source_File, fn: ^ast.Function_Node) -> string {
	if fn == nil || sf == nil {
		return ""
	}
	end_off := fn.span.end
	if fn.body != nil && sp.is_valid(fn.body.span) && fn.body.span.start > fn.span.start {
		end_off = fn.body.span.start
	}
	return _normalize_compact_text(a, sf, sp.from_bounds(fn.span.start, end_off), MAX_SIGNATURE_BYTES)
}

@(private = "file", require_results)
_extract_method_signature :: proc(a: ^arena.Arena, sf: ^source.Source_File, m: ^ast.Method_Definition) -> string {
	if m == nil || sf == nil {
		return ""
	}
	if m.value != nil && m.value.body != nil && sp.is_valid(m.value.body.span) && m.value.body.span.start > m.span.start {
		return _normalize_compact_text(a, sf, sp.from_bounds(m.span.start, m.value.body.span.start), MAX_SIGNATURE_BYTES)
	}
	return _extract_header_before_brace(a, sf, m.span)
}

// Scans `raw` for the top-level body-opening `{`, skipping `{}` inside balanced
// `()`/`[]`/`<>`/strings/comments so parameter default objects (`= {}`) and inline
// object type annotations (`opts: { a: number } = {}`) never truncate signatures.
@(private = "file", require_results)
_find_top_level_body_brace :: proc "contextless" (raw: string) -> int {
	paren_depth := 0
	bracket_depth := 0
	brace_depth := 0
	angle_depth := 0
	n := len(raw)
	i := 0
	for i < n {
		ch := raw[i]
		// Skip single/double/template string literals.
		if ch == '\'' || ch == '"' || ch == '`' {
			quote := ch
			i += 1
			for i < n {
				c := raw[i]
				if c == '\\' {
					i += 2
					continue
				}
				if c == quote {
					i += 1
					break
				}
				i += 1
			}
			continue
		}
		// Skip line and block comments.
		if ch == '/' && i + 1 < n {
			nxt := raw[i + 1]
			if nxt == '/' {
				i += 2
				for i < n && raw[i] != '\n' {
					i += 1
				}
				continue
			}
			if nxt == '*' {
				i += 2
				for i + 1 < n {
					if raw[i] == '*' && raw[i + 1] == '/' {
						i += 2
						break
					}
					i += 1
				}
				continue
			}
		}
		// Never treat arrow `=>` as closing a generic `<...>`.
		if ch == '=' && i + 1 < n && raw[i + 1] == '>' {
			i += 2
			continue
		}
		switch ch {
		case '(':
			paren_depth += 1
		case ')':
			if paren_depth > 0 {
				paren_depth -= 1
			}
		case '[':
			bracket_depth += 1
		case ']':
			if bracket_depth > 0 {
				bracket_depth -= 1
			}
		case '<':
			if paren_depth == 0 && bracket_depth == 0 && brace_depth == 0 {
				angle_depth += 1
			}
		case '>':
			if paren_depth == 0 && bracket_depth == 0 && brace_depth == 0 && angle_depth > 0 {
				angle_depth -= 1
			}
		case '{':
			if paren_depth == 0 && bracket_depth == 0 && angle_depth == 0 && brace_depth == 0 {
				return i
			}
			brace_depth += 1
		case '}':
			if brace_depth > 0 {
				brace_depth -= 1
			}
		}
		i += 1
	}
	return n
}

@(private = "file", require_results)
_extract_header_before_brace :: proc(a: ^arena.Arena, sf: ^source.Source_File, s: sp.Span) -> string {
	raw, ok := source.slice(sf, s)
	if !ok || len(raw) == 0 {
		return ""
	}
	cut := _find_top_level_body_brace(raw)
	return _normalize_compact_slice(a, raw[:cut], MAX_SIGNATURE_BYTES)
}

@(private = "file", require_results)
_extract_var_signature :: proc(a: ^arena.Arena, sf: ^source.Source_File, s: sp.Span, init: ast.Expr, is_callable: bool) -> string {
	if is_callable && init != nil && sf != nil {
		unwrapped := _unwrap_ts_expr(init)
		#partial switch fn_e in unwrapped {
		case ^ast.Function_Node:
			if fn_e != nil && fn_e.body != nil && sp.is_valid(fn_e.body.span) && fn_e.body.span.start > s.start {
				return _normalize_compact_text(a, sf, sp.from_bounds(s.start, fn_e.body.span.start), MAX_SIGNATURE_BYTES)
			}
		case ^ast.Arrow_Function_Expr:
			if fn_e != nil {
				if fb, is_blk := fn_e.body.(^ast.Function_Body); is_blk && fb != nil && sp.is_valid(fb.span) && fb.span.start > s.start {
					return _normalize_compact_text(a, sf, sp.from_bounds(s.start, fb.span.start), MAX_SIGNATURE_BYTES)
				}
			}
		}
	}
	raw, ok := source.slice(sf, s)
	if !ok || len(raw) == 0 {
		return ""
	}
	cut := len(raw)
	if is_callable {
		// Trim arrow/function body after `=> {` or `) {` for concise signature.
		cut = _find_top_level_body_brace(raw)
	} else {
		for i := 0; i < len(raw); i += 1 {
			if raw[i] == '\n' || raw[i] == '\r' {
				cut = i
				break
			}
		}
	}
	return _normalize_compact_slice(a, raw[:cut], MAX_SIGNATURE_BYTES)
}

@(private = "file", require_results)
_extract_signature :: proc(a: ^arena.Arena, sf: ^source.Source_File, s: sp.Span, stop_at_brace: bool) -> string {
	if stop_at_brace {
		return _extract_header_before_brace(a, sf, s)
	}
	return _normalize_compact_text(a, sf, s, MAX_SIGNATURE_BYTES)
}

@(private = "package", require_results)
_normalize_compact_text :: proc(a: ^arena.Arena, sf: ^source.Source_File, s: sp.Span, max_len: int) -> string {
	raw, ok := source.slice(sf, s)
	if !ok || len(raw) == 0 {
		return ""
	}
	return _normalize_compact_slice(a, raw, max_len)
}

@(private = "package", require_results)
_normalize_compact_slice :: proc(a: ^arena.Arena, raw: string, max_len: int) -> string {
	if len(raw) == 0 {
		return ""
	}
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, min(len(raw), max_len), arena.allocator(a))
	in_ws := true
	for i := 0; i < len(raw); i += 1 {
		ch := raw[i]
		if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' {
			if !in_ws {
				if strings.builder_len(b) >= max_len {
					break
				}
				_ = strings.write_byte(&b, ' ')
				in_ws = true
			}
			continue
		}
		if strings.builder_len(b) >= max_len {
			break
		}
		_ = strings.write_byte(&b, ch)
		in_ws = false
	}
	res := strings.trim_right_space(strings.to_string(b))
	return res
}

@(private = "file", require_results)
_extract_leading_doc :: proc(ctx: ^_JS_Prog_Ctx, node_ptr: rawptr, node_start: u32) -> string {
	if ctx.prog != nil && node_ptr != nil && len(ctx.prog.comment_table.entries) > 0 {
		c_indices := ast.node_comments(&ctx.prog.comment_table, node_ptr, .Leading)
		for i := len(c_indices) - 1; i >= 0; i -= 1 {
			ci := c_indices[i]
			if int(ci) < len(ctx.prog.comments) {
				cm := ctx.prog.comments[ci]
				if cm.kind == .Block && (.Is_Jsdoc in cm.flags) {
					if raw, ok := source.slice(ctx.st.sf, cm.content_span); ok {
						return _first_jsdoc_summary_line(ctx.st.scratch, raw)
					}
				}
			}
		}
	}
	// Fallback: inspect immediately preceding `/** ... */` comment in source text.
	if ctx.st.sf == nil {
		return ""
	}
	base := ctx.st.sf.desc.base_offset
	if node_start <= base {
		return ""
	}
	cur := int(node_start - base)
	text := ctx.st.sf.text
	if cur > len(text) {
		cur = len(text)
	}
	for cur > 0 && (text[cur - 1] == ' ' || text[cur - 1] == '\t' || text[cur - 1] == '\r' || text[cur - 1] == '\n') {
		cur -= 1
	}
	if cur >= 5 && text[cur - 2] == '*' && text[cur - 1] == '/' {
		end := cur - 2
		start := end - 2
		for start >= 0 {
			if text[start] == '/' && start + 1 < end && text[start + 1] == '*' {
				if start + 2 < end && text[start + 2] == '*' {
					return _first_jsdoc_summary_line(ctx.st.scratch, text[start + 3:end])
				}
				break
			}
			start -= 1
		}
	}
	return ""
}

@(private = "file", require_results)
_first_jsdoc_summary_line :: proc(a: ^arena.Arena, raw: string) -> string {
	pos := 0
	for pos < len(raw) {
		line_end := pos
		for line_end < len(raw) && raw[line_end] != '\n' && raw[line_end] != '\r' {
			line_end += 1
		}
		line := strings.trim_space(raw[pos:line_end])
		// Strip leading `*` bullets from JSDoc lines.
		for len(line) > 0 && line[0] == '*' {
			line = strings.trim_space(line[1:])
		}
		if len(line) > 0 && line[0] != '@' {
			return _normalize_compact_slice(a, line, MAX_DOC_BYTES)
		}
		pos = line_end + 1
	}
	return ""
}

@(private = "package", require_results)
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

// Computes deterministic XXH3_64 digest of the file's export surface (exported symbols + re-export star/ns edges).
// Body-only edits keep `export_hash` unchanged so reverse-edge barrel re-linking is skipped!
@(private = "package", require_results)
_compute_export_hash :: proc(
	scratch: ^arena.Arena,
	symbols: []Extracted_Symbol,
	edges: []Extracted_Edge,
) -> u64 {
	alloc := arena.allocator(scratch)
	items := make([dynamic]string, 0, 16, alloc)

	for &sym in symbols {
		if !sym.has_export {
			continue
		}
		b: strings.Builder
		strings.builder_init_len_cap(&b, 0, 64, alloc)
		_ = strings.write_string(&b, "S:")
		_ = strings.write_string(&b, sym.export_name)
		_ = strings.write_byte(&b, ':')
		_ = strings.write_string(&b, target_ns_name(sym.ns))
		_ = strings.write_byte(&b, ':')
		_ = strings.write_string(&b, symbol_kind_name(sym.kind))
		if sym.reexport_edge_idx != INDEX_NONE && int(sym.reexport_edge_idx) < len(edges) {
			_ = strings.write_string(&b, "->")
			_ = strings.write_string(&b, edges[sym.reexport_edge_idx].specifier)
			_ = strings.write_byte(&b, '#')
			_ = strings.write_string(&b, sym.reexport_target_name)
		}
		_, _ = append(&items, strings.to_string(b))
	}

	for &e in edges {
		if e.kind == .Reexport_All || e.kind == .Reexport_Ns || e.kind == .Reexport_Named {
			b: strings.Builder
			strings.builder_init_len_cap(&b, 0, 64, alloc)
			_ = strings.write_string(&b, "E:")
			_ = strings.write_string(&b, edge_kind_name(e.kind))
			_ = strings.write_byte(&b, ':')
			_ = strings.write_string(&b, e.specifier)
			_ = strings.write_byte(&b, ':')
			_ = strings.write_string(&b, e.imported_name)
			_ = strings.write_byte(&b, ':')
			_ = strings.write_string(&b, e.exported_name)
			_, _ = append(&items, strings.to_string(b))
		}
	}

	if len(items) == 0 {
		return 0
	}
	if len(items) > 1 {
		slice.sort(items[:])
	}
	joined: strings.Builder
	strings.builder_init_len_cap(&joined, 0, len(items) * 32, alloc)
	for it in items {
		_ = strings.write_string(&joined, it)
		_ = strings.write_byte(&joined, '\n')
	}
	return _xxh3_64_str(strings.to_string(joined))
}
