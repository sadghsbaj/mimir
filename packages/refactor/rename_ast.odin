#+vet explicit-allocators
package mimir_refactor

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
import "mimir:str"
import "mimir:syntax"
import css_ast "mimir_css:ast"
import css_parser "mimir_css:parser"
import css_semantic "mimir_css:semantic"
import astro "../astro"
import svelte "../svelte"
import workspace "../workspace"

// =============================================================================
// Internal Planning Data Structures (Package-Private, `_Rename_*` Prefixed)
// =============================================================================

@(private = "package")
_Rename_Canonical_Sym :: struct {
	id:                 i64,
	file_id:            i64,
	rel_path:           string,
	name:               string,
	qualname:           string,
	kind:               string,
	export_name:        string,
	parent_id:          i64,
	parent_name:        string,
	parent_kind:        string,
	parent_export_name: string,
	parent_is_default:  bool,
	start_line:         i64,
	start_col:          i64,
	end_line:           i64,
	end_col:            i64,
	byte_start:         u32,
	byte_end:           u32,
	is_default:         bool,
	is_local_only:      bool,
	is_static:          bool,
}

@(private = "package")
_Rename_Loc_Hit :: struct {
	name:            string,
	kind:            string,
	span:            sp.Span,
	outer_decl_span: sp.Span,
	start_line:      i64,
	start_col:       i64,
	end_line:        i64,
	end_col:         i64,
	is_member:       bool,
}

@(private = "package")
_Rename_Import_Site :: struct {
	specifier:          string,
	imported_name:      string,
	line:               u32,
	is_namespace:       bool,
	is_container_ns:    bool,   // true when importing parent enum/namespace/class/interface/object whose member is being renamed
	is_react_component: bool,   // true when importing a React component whose props interface member is being renamed
	is_dynamic:         bool,   // true for `dynamic_import` (`import("./spec")`) edges
	is_typed_fn:        bool,   // true when importing a function with a parameter typed as target interface (or array)
	fn_param_idx:       int,    // parameter index for `is_typed_fn`
	fn_param_is_array:  bool,   // whether parameter `fn_param_idx` is an array of target interface
	is_container_prop:  bool,   // true when importing a container interface/type-alias with a prop typed as target interface (or array)
	container_prop:     string, // property name on imported container type
	container_is_array: bool,   // whether `container_prop` is an array of target interface
	compound_member:    string, // non-empty when `is_react_component` refers to `<ImportedObj.Member ... />`
}

@(private = "package")
_Rename_Exported_React_Comp :: struct {
	export_name:     string,
	compound_member: string, // "" for direct component; "Trigger" for compound sub-component
}

@(private = "package")
_Rename_Exported_Typed_Fn :: struct {
	export_name: string,
	param_idx:   int,
	is_array:    bool,
}

@(private = "package")
_Rename_Exported_Container_Prop :: struct {
	export_name: string,
	prop_name:   string,
	is_array:    bool,
}

@(private = "package")
_Rename_Iface_Exports :: struct {
	react_comps:     []_Rename_Exported_React_Comp,
	typed_fns:       []_Rename_Exported_Typed_Fn,
	container_props: []_Rename_Exported_Container_Prop,
}

@(private = "package")
_Rename_Reexport_Site :: struct {
	specifier:     string,
	imported_name: string,
	exported_name: string,
	line:          u32,
}

@(private = "package")
_Rename_File_Task :: struct {
	file_id:         i64,
	rel_path:        string,
	abs_path:        string,
	file_kind:       workspace.File_Kind,
	is_def_file:     bool,
	is_css_importer: bool,
	import_sites:    [dynamic]_Rename_Import_Site,
	reexport_sites:  [dynamic]_Rename_Reexport_Site,
}

@(private = "package")
_Rename_Raw_Edit :: struct {
	byte_start: u32,
	byte_end:   u32,
	new_text:   string,
}

@(private = "package")
_Rename_File_Plan_Outcome :: struct {
	edits:              []_Rename_Raw_Edit,
	collisions:         []Rename_Collision,
	unsupported_reason: string,
	old_parse_errs:     u32,
}

@(private = "file")
_Rename_NS_Target :: struct {
	sym_id:      syntax.Symbol_Id,
	member_name: string,
}

@(private = "file")
_Rename_Compound_NS_Target :: struct {
	ns_sym_id:   syntax.Symbol_Id,
	export_name: string,
	member_name: string,
}

@(private = "file")
_Rename_JS_Walk_Ctx :: struct {
	out_arena:    ^arena.Arena,
	scratch:      ^arena.Arena,
	sf:           ^source.Source_File,
	sem:          ^semantic.Semantic,
	old_name:     string,
	export_name:  string,
	new_name:     string,
	target_syms:  map[syntax.Symbol_Id]struct{},
	ns_targets:   []_Rename_NS_Target,
	import_sites: []_Rename_Import_Site,
	edits:        ^[dynamic]_Rename_Raw_Edit,
}

// =============================================================================
// Source Descriptor Mapping & Verification Parsing
// =============================================================================

@(private = "package", require_results)
_rename_source_descriptor_for_kind :: proc "contextless" (kind: workspace.File_Kind) -> source.Source_Descriptor {
	#partial switch kind {
	case .JS:
		return source.descriptor_js(.Module)
	case .MJS:
		desc := source.descriptor_js(.Module)
		desc.extension = .MJS
		return desc
	case .CJS:
		desc := source.descriptor_js(.Script)
		desc.extension = .CJS
		return desc
	case .JSX:
		return source.descriptor_jsx(.Module)
	case .TS:
		return source.descriptor_ts(.Module)
	case .MTS:
		desc := source.descriptor_ts(.Module)
		desc.extension = .MTS
		return desc
	case .CTS:
		desc := source.descriptor_ts(.Module)
		desc.extension = .CTS
		return desc
	case .TSX:
		return source.descriptor_tsx(.Module)
	case .D_TS:
		return source.descriptor_dts()
	}
	return source.descriptor_ts(.Module)
}

@(private = "package", require_results)
_rename_is_js_ts_kind :: proc "contextless" (kind: workspace.File_Kind) -> bool {
	#partial switch kind {
	case .JS, .MJS, .CJS, .JSX, .TS, .MTS, .CTS, .TSX, .D_TS:
		return true
	}
	return false
}

// Count Svelte parse errors consistently across pre-edit and post-edit verification (M5).
@(private = "file", require_results)
_rename_svelte_doc_parse_errors :: proc "contextless" (bag: ^diag.Diag_Bag, sres: svelte.Parse_Result) -> u32 {
	cnt := _count_bag_errors(bag, sres.has_errors)
	if sres.doc != nil {
		if sres.doc.module_script != nil && sres.doc.module_script.parse.has_errors {
			cnt = max(cnt, 1)
		}
		if sres.doc.instance_script != nil && sres.doc.instance_script.parse.has_errors {
			cnt = max(cnt, 1)
		}
		for es in sres.doc.extra_scripts {
			if es != nil && es.parse.has_errors {
				cnt = max(cnt, 1)
			}
		}
		if sres.doc.style != nil && sres.doc.style.parse.has_errors {
			cnt = max(cnt, 1)
		}
		for st in sres.doc.extra_styles {
			if st != nil && st.parse.has_errors {
				cnt = max(cnt, 1)
			}
		}
	}
	return cnt
}

// Verify modified file buffer with Mimir's real parser + semantic early-syntax checks (B4).
// Uses `skip_module_record = false` and `semantic.analyze(..., {skip_syntax_checks = false})`
// to catch duplicate exports, catch redeclarations, hoisted var collisions, and syntax errors!
@(private = "package", require_results)
_rename_verify_modified_buffer :: proc(
	scratch: ^arena.Arena,
	abs_path: string,
	text: string,
	kind: workspace.File_Kind,
	old_text: string = "",
) -> u32 {
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)
	salloc := arena.allocator(scratch)

	if _rename_is_js_ts_kind(kind) {
		desc := _rename_source_descriptor_for_kind(kind)
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, abs_path, text, desc)
		if sf_err != nil {
			return 1
		}
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, diag.Bag_Options{}, salloc)
		pres := parser.parse(scratch, &sf, &bag, parser.Parse_Options{
			recovery_mode      = .Sync_Statements,
			skip_module_record = false,
		})
		parse_errs := _count_bag_errors(&bag, pres.has_errors)
		if parse_errs > 0 || pres.program == nil {
			return max(parse_errs, 1)
		}
		sem_res := semantic.analyze(scratch, pres.program, &bag, semantic.Semantic_Options{
			skip_syntax_checks = false,
		})
		return _count_bag_errors(&bag, sem_res.has_errors)
	}

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, abs_path, text, {})
	if sf_err != nil {
		return 1
	}

	#partial switch kind {
	case .Svelte:
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, diag.Bag_Options{}, salloc)
		sres := svelte.parse(scratch, &sf, &bag, svelte.SVELTE_OPTIONS_DEFAULT)
		parse_errs := _rename_svelte_doc_parse_errors(&bag, sres)
		if parse_errs > 0 || sres.doc == nil {
			return max(parse_errs, 1)
		}
		sem_res := svelte.analyze(scratch, sres.doc, &sf, &bag, svelte.Semantic_Options{
			check_runes      = false,
			check_unused_css = false,
		})
		return _count_bag_errors(&bag, sem_res.has_errors)

	case .Astro:
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, diag.Bag_Options{}, salloc)
		ares := astro.parse(scratch, &sf, &bag, astro.ASTRO_OPTIONS_DEFAULT)
		parse_errs := _count_bag_errors(&bag, ares.has_errors)
		if parse_errs > 0 || ares.doc == nil {
			return max(parse_errs, 1)
		}
		sem_res := astro.analyze(scratch, ares.doc, &sf, &bag, astro.Semantic_Options{
			check_directives = false,
			check_unused_css = false,
		})
		sem_errs := _count_bag_errors(&bag, sem_res.has_errors)
		if sem_errs > 0 {
			return sem_errs
		}
		fm_sem: ^semantic.Semantic = nil
		if sem_res.model != nil && sem_res.model.frontmatter_has_sem {
			fm_sem = sem_res.model.frontmatter_sem
		}
		return _astro_define_vars_broken_ref_count(scratch, abs_path, ares.doc, fm_sem, old_text)

	case .CSS:
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, diag.Bag_Options{}, salloc)
		cres := css_parser.parse(scratch, &sf, &bag, {})
		return _count_bag_errors(&bag, cres.has_errors)
	}

	return 0
}

@(private = "file")
_collect_astro_define_vars_unresolved :: proc(
	scratch: ^arena.Arena,
	doc: ^astro.Document,
	fm_sem: ^semantic.Semantic,
	out: ^[dynamic]string,
) {
	if doc == nil {
		return
	}
	Walk_State :: struct {
		scratch: ^arena.Arena,
		fm_sem:  ^semantic.Semantic,
		out:     ^[dynamic]string,
	}
	wst := Walk_State{
		scratch = scratch,
		fm_sem  = fm_sem,
		out     = out,
	}

	collect_expr_unresolved :: proc(st: ^Walk_State, expr: ast.Expr) {
		if expr == nil {
			return
		}
		wctx: ast.Walk_Ctx
		ast.walk_ctx_init(&wctx, arena.allocator(st.scratch), st)
		defer ast.walk_ctx_destroy(&wctx)
		v := ast.Visitor{
			kind_filter = {.Ident_Ref},
			enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
				s := (^Walk_State)(ctx.user_data)
				id, ok := node.(^ast.Ident_Ref)
				if !ok || id == nil || len(id.name) == 0 {
					return .Continue
				}
				resolved := false
				if s.fm_sem != nil && !syntax.reference_id_is_none(id.reference_id) && int(id.reference_id) < len(s.fm_sem.scoping.references) {
					sym_id := s.fm_sem.scoping.references.symbol_id[id.reference_id]
					if !syntax.symbol_id_is_none(sym_id) {
						resolved = true
					}
				}
				if !resolved {
					_, _ = append(s.out, id.name)
				}
				return .Continue
			},
		}
		ast.walk_expr(expr, &v, &wctx)
	}

	check_attrs :: proc(st: ^Walk_State, attrs: []astro.Attr_Item) {
		for item in attrs {
			d, ok := item.(^astro.Directive)
			if !ok || d == nil || d.prefix != .Define_Vars || d.expr == nil {
				continue
			}
			collect_expr_unresolved(st, d.expr)
		}
	}

	av := astro.Visitor{
		user_data = &wst,
		enter = proc(v: ^astro.Visitor, node: astro.Node, depth: u32) -> astro.Walk_Action {
			_ = depth
			st := (^Walk_State)(v.user_data)
			#partial switch n in node {
			case ^astro.Script_Block:
				if n != nil {
					check_attrs(st, n.attrs)
				}
			case ^astro.Style_Block:
				if n != nil {
					check_attrs(st, n.attrs)
				}
			}
			return .Continue
		},
	}
	astro.walk_document(doc, &av)
}

@(private = "file", require_results)
_is_astro_define_vars_known_global :: proc "contextless" (name: string) -> bool {
	switch name {
	case "Astro", "Math", "Date", "JSON", "Object", "Array", "Number", "String", "Boolean",
	     "Symbol", "BigInt", "Map", "Set", "RegExp", "Error", "Promise", "URL", "URLSearchParams",
	     "console", "globalThis", "process", "undefined", "NaN", "Infinity":
		return true
	}
	return false
}

// Verifies that no Astro `define:vars={...}` expression on `<script>` or `<style>` has
// broken/newly-unresolved identifier references after an edit.
@(private = "file", require_results)
_astro_define_vars_broken_ref_count :: proc(
	scratch: ^arena.Arena,
	abs_path: string,
	new_doc: ^astro.Document,
	new_fm_sem: ^semantic.Semantic,
	old_text: string,
) -> u32 {
	salloc := arena.allocator(scratch)
	new_unres := make([dynamic]string, 0, 4, salloc)
	_collect_astro_define_vars_unresolved(scratch, new_doc, new_fm_sem, &new_unres)
	if len(new_unres) == 0 {
		return 0
	}

	if len(old_text) == 0 {
		broken := u32(0)
		for name in new_unres {
			if !_is_astro_define_vars_known_global(name) {
				broken += 1
			}
		}
		return broken
	}

	old_sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, abs_path, old_text, {})
	if sf_err != nil {
		return u32(len(new_unres))
	}
	old_ares := astro.parse(scratch, &old_sf, nil, astro.ASTRO_OPTIONS_LOOSE)
	if old_ares.doc == nil {
		return u32(len(new_unres))
	}
	old_sem_res := astro.analyze(scratch, old_ares.doc, &old_sf, nil, astro.Semantic_Options{
		check_directives = false,
		check_unused_css = false,
	})
	old_fm_sem: ^semantic.Semantic = nil
	if old_sem_res.model != nil && old_sem_res.model.frontmatter_has_sem {
		old_fm_sem = old_sem_res.model.frontmatter_sem
	}
	old_unres_list := make([dynamic]string, 0, 4, salloc)
	_collect_astro_define_vars_unresolved(scratch, old_ares.doc, old_fm_sem, &old_unres_list)

	old_set := make(map[string]struct{}, max(len(old_unres_list), 4), salloc)
	for name in old_unres_list {
		old_set[name] = {}
	}

	broken := u32(0)
	for name in new_unres {
		if name not_in old_set {
			broken += 1
		}
	}
	return broken
}

// Inspect a barrel file's AST to determine whether renaming `imported_name` from `specifier`
// actually renames the barrel's own exported symbol `exported_name` (B7c).
// - Direct unaliased `export { foo } from "./a"` -> true (becomes `export { newName } from "./a"`)
// - Indirect unaliased `import { foo } from "./a"; export { foo };` -> true (becomes `export { newName }`)
// - Indirect aliased `import { foo as localFoo } from "./a"; export { localFoo as foo };` -> false!
@(private = "package", require_results)
_rename_reexport_propagates_export_name :: proc(
	scratch: ^arena.Arena,
	abs_path: string,
	file_kind: workspace.File_Kind,
	src_text: string,
	specifier: string,
	imported_name: string,
	exported_name: string,
) -> bool {
	if imported_name != exported_name {
		return false
	}
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)
	salloc := arena.allocator(scratch)

	dummy_task := _Rename_File_Task{
		abs_path  = abs_path,
		file_kind = file_kind,
	}
	progs := make([dynamic]^ast.Program, 0, 2, salloc)
	sf: source.Source_File
	_ = _parse_js_programs_for_file(scratch, &dummy_task, src_text, &sf, &progs)

	for prog in progs {
		unaliased_import_local := false
		for stmt in prog.body {
			#partial switch s in stmt {
			case ^ast.Export_From_Declaration:
				if s == nil || s.source == nil {
					continue
				}
				src_s, ok := str.js_str_as_utf8(s.source.value)
				if !ok || src_s != specifier {
					continue
				}
				for spc in s.specifiers {
					if spc == nil {
						continue
					}
					if _module_export_name_str(spc.local) == imported_name &&
					   _module_export_name_span(spc.local) == _module_export_name_span(spc.exported) {
						return true
					}
				}
			case ^ast.Import_Declaration:
				if s == nil || s.source == nil {
					continue
				}
				src_s, ok := str.js_str_as_utf8(s.source.value)
				if !ok || src_s != specifier {
					continue
				}
				for item in s.specifiers {
					if spc, is_sp := item.(^ast.Import_Specifier); is_sp && spc != nil && spc.local != nil {
						if _module_export_name_str(spc.imported) == imported_name &&
						   _module_export_name_span(spc.imported) == spc.local.span {
							unaliased_import_local = true
						}
					}
				}
			}
		}
		if unaliased_import_local {
			for stmt in prog.body {
				if en, is_en := stmt.(^ast.Export_Named_Declaration); is_en && en != nil {
					for spc in en.specifiers {
						if spc == nil {
							continue
						}
						if _module_export_name_str(spc.local) == imported_name &&
						   _module_export_name_span(spc.local) == _module_export_name_span(spc.exported) {
							return true
						}
					}
				}
			}
		}
	}
	return false
}

// =============================================================================
// Top-Level Per-File AST Edit Planner
// =============================================================================

@(private = "package", require_results)
_rename_plan_file_edits :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	task: ^_Rename_File_Task,
	canonical: ^_Rename_Canonical_Sym,
	new_name: string,
	src_text: string,
) -> _Rename_File_Plan_Outcome {
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)

	out_alloc := arena.allocator(out_arena)
	salloc := arena.allocator(scratch)

	edits := make([dynamic]_Rename_Raw_Edit, 0, 16, out_alloc)
	collisions := make([dynamic]Rename_Collision, 0, 4, out_alloc)
	unsupported_reason := ""
	old_errs := u32(0)

	// Mode 1: CSS custom property (`--var`).
	if canonical.kind == "cssvar" {
		if task.is_def_file || task.is_css_importer {
			old_errs = _rename_plan_css_var_file(out_arena, scratch, task, canonical, new_name, src_text, &edits, &collisions)
		}
		return _Rename_File_Plan_Outcome{
			edits          = edits[:],
			collisions     = collisions[:],
			old_parse_errs = old_errs,
		}
	}

	// Mode 2: Class member (`method`, `get`, `set`, `prop` whose parent is a `class`).
	is_class_member := (canonical.kind == "method" || canonical.kind == "get" || canonical.kind == "set" || canonical.kind == "prop") &&
		canonical.parent_kind == "class"
	if is_class_member {
		is_priv := len(canonical.name) > 0 && canonical.name[0] == '#'
		if task.is_def_file || !is_priv {
			old_errs = _rename_plan_class_member_file(out_arena, scratch, task, canonical, new_name, src_text, &edits, &collisions)
		}
		return _Rename_File_Plan_Outcome{
			edits          = edits[:],
			collisions     = collisions[:],
			old_parse_errs = old_errs,
		}
	}

	// Mode 2b: Interface member (`prop`, `method`, `get`, `set` whose parent is an `iface`).
	is_iface_member := (canonical.kind == "method" || canonical.kind == "get" || canonical.kind == "set" || canonical.kind == "prop") &&
		canonical.parent_kind == "iface"
	if is_iface_member {
		old_errs = _rename_plan_interface_member_file(out_arena, scratch, task, canonical, new_name, src_text, &edits, &collisions)
		return _Rename_File_Plan_Outcome{
			edits          = edits[:],
			collisions     = collisions[:],
			old_parse_errs = old_errs,
		}
	}

	// Mode 2c: Compound object / React compound component member (`Tabs.Trigger`, `Card.Header`).
	is_object_member := (canonical.kind == "method" || canonical.kind == "get" || canonical.kind == "set" || canonical.kind == "prop") &&
		(canonical.parent_kind == "const" || canonical.parent_kind == "var") &&
		len(canonical.parent_name) > 0
	if is_object_member {
		old_errs = _rename_plan_object_member_file(out_arena, scratch, task, canonical, new_name, src_text, &edits, &collisions)
		return _Rename_File_Plan_Outcome{
			edits          = edits[:],
			collisions     = collisions[:],
			old_parse_errs = old_errs,
		}
	}

	// Mode 3: TypeScript Enum member (`enummem`).
	if canonical.kind == "enummem" {
		old_errs = _rename_plan_enum_member_file(out_arena, scratch, task, canonical, new_name, src_text, &edits, &collisions)
		return _Rename_File_Plan_Outcome{
			edits          = edits[:],
			collisions     = collisions[:],
			old_parse_errs = old_errs,
		}
	}

	// Mode 4: Standard lexical / exported / Svelte snippet / Svelte prop / component / namespace member symbols.
	if _rename_is_js_ts_kind(task.file_kind) {
		old_errs = _rename_plan_js_ts_file(out_arena, scratch, task, canonical, new_name, src_text, &edits, &collisions)
	} else if task.file_kind == .Svelte {
		old_errs = _rename_plan_svelte_file(out_arena, scratch, task, canonical, new_name, src_text, &edits, &collisions, &unsupported_reason)
	} else if task.file_kind == .Astro {
		old_errs = _rename_plan_astro_file(out_arena, scratch, task, canonical, new_name, src_text, &edits, &collisions)
	}
	_ = salloc

	return _Rename_File_Plan_Outcome{
		edits              = edits[:],
		collisions         = collisions[:],
		unsupported_reason = unsupported_reason,
		old_parse_errs     = old_errs,
	}
}

// =============================================================================
// Mode 1: CSS Custom Property (`--old` -> `--new`)
// =============================================================================

@(private = "file", require_results)
_rename_plan_css_var_file :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	task: ^_Rename_File_Task,
	canonical: ^_Rename_Canonical_Sym,
	new_name: string,
	src_text: string,
	edits: ^[dynamic]_Rename_Raw_Edit,
	collisions: ^[dynamic]Rename_Collision,
) -> u32 {
	salloc := arena.allocator(scratch)
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, task.abs_path, src_text, {})
	if sf_err != nil {
		return 1
	}
	_ = source.line_index_ensure(&sf, salloc)

	sheets := make([dynamic]^css_ast.Stylesheet, 0, 4, salloc)
	old_errs := u32(0)

	#partial switch task.file_kind {
	case .CSS:
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, diag.Bag_Options{}, salloc)
		cres := css_parser.parse(scratch, &sf, &bag, {})
		old_errs = _count_bag_errors(&bag, cres.has_errors)
		if cres.sheet != nil {
			_, _ = append(&sheets, cres.sheet)
		}

	case .Svelte:
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, diag.Bag_Options{}, salloc)
		sres := svelte.parse(scratch, &sf, &bag, svelte.SVELTE_OPTIONS_DEFAULT)
		old_errs = _rename_svelte_doc_parse_errors(&bag, sres)
		if sres.doc != nil {
			if sres.doc.style != nil && sres.doc.style.parse.sheet != nil {
				_, _ = append(&sheets, sres.doc.style.parse.sheet)
			}
			for st in sres.doc.extra_styles {
				if st != nil && st.parse.sheet != nil {
					_, _ = append(&sheets, st.parse.sheet)
				}
			}
		}

	case .Astro:
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, diag.Bag_Options{}, salloc)
		ares := astro.parse(scratch, &sf, &bag, astro.ASTRO_OPTIONS_DEFAULT)
		old_errs = _count_bag_errors(&bag, ares.has_errors)
		if ares.doc != nil {
			for st in ares.doc.styles {
				if st != nil && st.stylesheet != nil {
					_, _ = append(&sheets, st.stylesheet)
				}
			}
		}
	}

	if len(sheets) == 0 {
		return old_errs
	}

	// Analyze all stylesheets once so importing files can check local redeclaration across all <style> blocks.
	sems := make([dynamic]^css_semantic.Semantic_Model, 0, len(sheets), salloc)
	for sheet in sheets {
		sres := css_semantic.analyze(scratch, sheet, &sf, nil, {})
		_, _ = append(&sems, sres.sem)
	}

	if !task.is_def_file {
		// Importing file (`@import` consumer): skip rewriting entirely if ANY stylesheet in this file
		// locally redeclares `canonical.name` (custom prop declaration or `@property`).
		for sem in sems {
			if sem != nil && _css_sem_declares_prop(sem, canonical.name) {
				return old_errs
			}
		}
	}

	for sheet, idx in sheets {
		sem := sems[idx]
		if sem == nil {
			continue
		}
		_rename_plan_css_var_in_sheet(
			out_arena,
			&sf,
			task.rel_path,
			sheet,
			sem,
			task.is_def_file,
			canonical.name,
			new_name,
			edits,
			collisions,
		)
		if len(collisions) > 0 {
			return old_errs
		}
	}
	return old_errs
}

@(private = "file", require_results)
_css_sem_declares_prop :: proc(sem: ^css_semantic.Semantic_Model, prop_name: string) -> bool {
	for i in 0 ..< len(sem.custom_props) {
		if css_semantic.atom_str(sem, sem.custom_props.atom[i]) == prop_name {
			return true
		}
	}
	for &ap in sem.at_properties {
		if ap.name == prop_name {
			return true
		}
	}
	return false
}

@(private = "file")
_rename_plan_css_var_in_sheet :: proc(
	out_arena: ^arena.Arena,
	sf: ^source.Source_File,
	rel_path: string,
	sheet: ^css_ast.Stylesheet,
	sem: ^css_semantic.Semantic_Model,
	is_def_file: bool,
	old_name: string,
	new_name: string,
	edits: ^[dynamic]_Rename_Raw_Edit,
	collisions: ^[dynamic]Rename_Collision,
) {
	if !is_def_file {
		// Consumer stylesheet: only check collisions and emit edits if `var(--old)` is actually referenced.
		has_old_ref := false
		for i in 0 ..< len(sem.var_refs) {
			if css_semantic.atom_str(sem, sem.var_refs.atom[i]) == old_name {
				has_old_ref = true
				break
			}
		}
		if !has_old_ref {
			return
		}
	}

	// Collision check: refuse if `new_name` is already declared in this stylesheet.
	for i in 0 ..< len(sem.custom_props) {
		name := css_semantic.atom_str(sem, sem.custom_props.atom[i])
		if name == new_name {
			cspan := sp.Span{
				start = sem.custom_props.span.start[i],
				end   = sem.custom_props.span.end[i],
			}
			ln, col := _span_start_line_col(sf, cspan)
			_, _ = append(collisions, Rename_Collision{
				rel_path = rel_path,
				line     = ln,
				col      = col,
				reason   = "CSS custom property already declared in stylesheet",
			})
			return
		}
	}
	for &ap in sem.at_properties {
		if ap.name == new_name {
			ln, col := _span_start_line_col(sf, ap.span)
			_, _ = append(collisions, Rename_Collision{
				rel_path = rel_path,
				line     = ln,
				col      = col,
				reason   = "CSS @property already registered in stylesheet",
			})
			return
		}
	}
	// M4: Refuse if the stylesheet already references an external `var(--newName)` that would be captured!
	for i in 0 ..< len(sem.var_refs) {
		name := css_semantic.atom_str(sem, sem.var_refs.atom[i])
		if name == new_name {
			vspan := sp.Span{
				start = sem.var_refs.span.start[i],
				end   = sem.var_refs.span.end[i],
			}
			ln, col := _span_start_line_col(sf, vspan)
			_, _ = append(collisions, Rename_Collision{
				rel_path = rel_path,
				line     = ln,
				col      = col,
				reason   = "renaming would capture an existing var() reference to the new custom property",
			})
			return
		}
	}

	if is_def_file {
		// 1. All custom property declarations `--old: ...`
		for i in 0 ..< len(sem.custom_props) {
			name := css_semantic.atom_str(sem, sem.custom_props.atom[i])
			if name != old_name {
				continue
			}
			pspan := sp.Span{
				start = sem.custom_props.span.start[i],
				end   = sem.custom_props.span.end[i],
			}
			_emit_span_edit(edits, sf, pspan, new_name)
		}

		// 2. All `@property --old { ... }` registrations
		_walk_css_at_properties_for_rename(sf, sheet.items, old_name, new_name, edits, 0)
	}

	// 3. All `var(--old)` references in this stylesheet
	for i in 0 ..< len(sem.var_refs) {
		name := css_semantic.atom_str(sem, sem.var_refs.atom[i])
		if name != old_name {
			continue
		}
		vspan := sp.Span{
			start = sem.var_refs.span.start[i],
			end   = sem.var_refs.span.end[i],
		}
		_emit_span_edit(edits, sf, vspan, new_name)
	}
	_ = out_arena
}

@(private = "file")
_walk_css_at_properties_for_rename :: proc(
	sf: ^source.Source_File,
	items: []css_ast.Block_Item,
	old_name: string,
	new_name: string,
	edits: ^[dynamic]_Rename_Raw_Edit,
	depth: int,
) {
	if depth > 64 {
		return
	}
	for item in items {
		#partial switch n in item {
		case ^css_ast.Property_Rule:
			if n != nil && n.name == old_name {
				_emit_span_edit(edits, sf, n.name_span, new_name)
			}
		case ^css_ast.Layer_Block_Rule:
			if n != nil {
				_walk_css_at_properties_for_rename(sf, n.items, old_name, new_name, edits, depth + 1)
			}
		case ^css_ast.Media_Rule:
			if n != nil {
				_walk_css_at_properties_for_rename(sf, n.items, old_name, new_name, edits, depth + 1)
			}
		case ^css_ast.Supports_Rule:
			if n != nil {
				_walk_css_at_properties_for_rename(sf, n.items, old_name, new_name, edits, depth + 1)
			}
		case ^css_ast.Container_Rule:
			if n != nil {
				_walk_css_at_properties_for_rename(sf, n.items, old_name, new_name, edits, depth + 1)
			}
		case ^css_ast.Scope_Rule:
			if n != nil {
				_walk_css_at_properties_for_rename(sf, n.items, old_name, new_name, edits, depth + 1)
			}
		}
	}
}

// =============================================================================
// Mode 2: Class Member (`this.m`, `super.m`, `Cls.m`, `override m`, `inst.m`, `constructor(public id)`)
// =============================================================================

@(private = "package", require_results)
_rename_detect_class_member_static :: proc(
	scratch: ^arena.Arena,
	task: ^_Rename_File_Task,
	canonical: ^_Rename_Canonical_Sym,
	src_text: string,
) -> bool {
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)
	salloc := arena.allocator(scratch)

	progs := make([dynamic]^ast.Program, 0, 2, salloc)
	sf: source.Source_File
	_ = _parse_js_programs_for_file(scratch, task, src_text, &sf, &progs)
	if len(progs) == 0 {
		return false
	}

	target_cls: ^ast.Class_Node
	best_size := max(u32)
	for prog in progs {
		_find_enclosing_class(prog, canonical.byte_start, canonical.byte_end, &target_cls, &best_size, salloc)
	}
	if target_cls == nil || target_cls.body == nil {
		return false
	}

	old_name := canonical.name
	is_private := len(old_name) > 0 && old_name[0] == '#'
	bare_old := old_name[1:] if is_private else old_name

	for elem in target_cls.body.body {
		k_name, _, is_priv_key, is_stat, elem_span, ok := _class_member_key_info(elem)
		if !ok {
			continue
		}
		name_ok := (is_private && is_priv_key && k_name == bare_old) || (!is_private && !is_priv_key && k_name == old_name)
		if name_ok && elem_span.start <= canonical.byte_start && canonical.byte_end <= elem_span.end {
			return is_stat
		}
	}
	return false
}

@(private = "file", require_results)
_param_binding_ident :: proc "contextless" (pat: ast.Binding_Pattern) -> ^ast.Binding_Ident {
	#partial switch p in pat {
	case ^ast.Binding_Ident:
		return p
	case ^ast.Assignment_Pattern:
		if p != nil {
			if lbi, ok := p.left.(^ast.Binding_Ident); ok {
				return lbi
			}
		}
	}
	return nil
}

@(private = "file", require_results)
_is_ts_param_property :: proc "contextless" (param: ^ast.Formal_Parameter) -> bool {
	if param == nil {
		return false
	}
	return param.accessibility != .None || (.Readonly in param.flags) || (.Override in param.flags)
}

@(private = "file", require_results)
_check_class_body_member_collision :: proc(
	cls: ^ast.Class_Node,
	sf: ^source.Source_File,
	rel_path: string,
	new_name: string,
	bare_new: string,
	is_private: bool,
	target_is_static: bool,
	collisions: ^[dynamic]Rename_Collision,
) -> bool {
	if cls == nil || cls.body == nil {
		return true
	}
	for elem in cls.body.body {
		k_name, k_span, is_priv_key, is_stat, _, ok := _class_member_key_info(elem)
		if ok {
			if is_private {
				if is_priv_key && k_name == bare_new {
					ln, col := _span_start_line_col(sf, k_span)
					_, _ = append(collisions, Rename_Collision{
						rel_path = rel_path,
						line     = ln,
						col      = col,
						reason   = "private class member already declared in class",
					})
					return false
				}
			} else {
				if !is_priv_key && is_stat == target_is_static && k_name == new_name {
					ln, col := _span_start_line_col(sf, k_span)
					_, _ = append(collisions, Rename_Collision{
						rel_path = rel_path,
						line     = ln,
						col      = col,
						reason   = "class member already declared in class",
					})
					return false
				}
			}
		}
		// Check constructor parameter properties when renaming non-private instance members.
		if !is_private && !target_is_static {
			if m, is_m := elem.(^ast.Method_Definition); is_m && m != nil && m.kind == .Constructor && m.value != nil && m.value.params != nil {
				for &param in m.value.params.items {
					if !_is_ts_param_property(&param) {
						continue
					}
					if pbi := _param_binding_ident(param.pattern); pbi != nil && pbi.name == new_name {
						ln, col := _span_start_line_col(sf, pbi.span)
						_, _ = append(collisions, Rename_Collision{
							rel_path = rel_path,
							line     = ln,
							col      = col,
							reason   = "class member already declared as constructor parameter property",
						})
						return false
					}
				}
			}
		}
	}
	return true
}

@(private = "file", require_results)
_rename_class_body_decls_and_uses :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	cls: ^ast.Class_Node,
	sf: ^source.Source_File,
	sem: ^semantic.Semantic,
	rel_path: string,
	old_name, new_name, bare_old, bare_new: string,
	is_private: bool,
	target_is_static: bool,
	allow_super: bool,
	edits: ^[dynamic]_Rename_Raw_Edit,
	collisions: ^[dynamic]Rename_Collision,
) -> bool {
	if cls == nil || cls.body == nil {
		return true
	}
	salloc := arena.allocator(scratch)

	// 1. Rename matching member declarations in `cls.body.body` (plus constructor parameter properties).
	for elem in cls.body.body {
		k_name, k_span, is_priv_key, is_stat, _, ok := _class_member_key_info(elem)
		if ok {
			if is_private {
				if is_priv_key && k_name == bare_old {
					_emit_private_span_edit(edits, sf, k_span, new_name, bare_new)
				}
			} else {
				if !is_priv_key && is_stat == target_is_static && k_name == old_name {
					_emit_span_edit(edits, sf, k_span, new_name)
				}
			}
		}
		// BUG-4A-2: Constructor parameter properties (`constructor(public id: number)`).
		if !is_private && !target_is_static {
			if m, is_m := elem.(^ast.Method_Definition); is_m && m != nil && m.kind == .Constructor && m.value != nil && m.value.params != nil {
				for &param in m.value.params.items {
					if !_is_ts_param_property(&param) {
						continue
					}
					pbi := _param_binding_ident(param.pattern)
					if pbi == nil || pbi.name != old_name {
						continue
					}
					// If semantic analysis bound the parameter symbol, verify constructor-scope collisions
					// and rename BOTH the parameter declaration AND direct `id` references inside the constructor!
					if sem != nil && !syntax.symbol_id_is_none(pbi.symbol_id) {
						ctor_targets := make(map[syntax.Symbol_Id]struct{}, 2, salloc)
						ctor_targets[pbi.symbol_id] = {}
						if !_check_scope_collisions(sem, sf, rel_path, &ctor_targets, new_name, collisions) {
							return false
						}
						jctx := _Rename_JS_Walk_Ctx{
							out_arena   = out_arena,
							scratch     = scratch,
							sf          = sf,
							sem         = sem,
							old_name    = old_name,
							new_name    = new_name,
							target_syms = ctor_targets,
							edits       = edits,
						}
						_rename_walk_js_node(&jctx, m.value)
					} else {
						_emit_span_edit(edits, sf, pbi.span, new_name)
					}
				}
			}
		}
	}

	// 2. Walk `cls.body` for exact `this.member` / `super.member` / `#private` references.
	for elem in cls.body.body {
		switch m in elem {
		case ^ast.Method_Definition:
			if m != nil && m.value != nil {
				this_ok := is_private || ((.Static in m.flags) == target_is_static)
				if m.value.params != nil {
					_walk_class_member_uses_node(m.value.params, sf, old_name, new_name, bare_old, bare_new, is_private, this_ok, allow_super, edits, salloc)
				}
				if m.value.body != nil {
					_walk_class_member_uses_node(m.value.body, sf, old_name, new_name, bare_old, bare_new, is_private, this_ok, allow_super, edits, salloc)
				}
			}
		case ^ast.Property_Definition:
			if m != nil && m.value != nil {
				this_ok := is_private || ((.Static in m.flags) == target_is_static)
				_walk_class_member_uses_expr(m.value, sf, old_name, new_name, bare_old, bare_new, is_private, this_ok, allow_super, edits, salloc)
			}
		case ^ast.Accessor_Property:
			if m != nil && m.value != nil {
				this_ok := is_private || ((.Static in m.flags) == target_is_static)
				_walk_class_member_uses_expr(m.value, sf, old_name, new_name, bare_old, bare_new, is_private, this_ok, allow_super, edits, salloc)
			}
		case ^ast.Static_Block:
			if m != nil {
				this_ok := is_private || target_is_static
				for st in m.body {
					_walk_class_member_uses_stmt(st, sf, old_name, new_name, bare_old, bare_new, is_private, this_ok, allow_super, edits, salloc)
				}
			}
		case ^ast.Ts_Index_Signature:
		}
	}
	return true
}

@(private = "file", require_results)
_rename_plan_class_member_file :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	task: ^_Rename_File_Task,
	canonical: ^_Rename_Canonical_Sym,
	new_name: string,
	src_text: string,
	edits: ^[dynamic]_Rename_Raw_Edit,
	collisions: ^[dynamic]Rename_Collision,
) -> u32 {
	salloc := arena.allocator(scratch)
	progs := make([dynamic]^ast.Program, 0, 2, salloc)
	sf: source.Source_File
	old_errs := _parse_js_programs_for_file(scratch, task, src_text, &sf, &progs)
	if len(progs) == 0 {
		return old_errs
	}

	old_name := canonical.name
	is_private := len(old_name) > 0 && old_name[0] == '#'
	bare_old := old_name[1:] if is_private else old_name
	bare_new := new_name[1:] if (is_private && len(new_name) > 0 && new_name[0] == '#') else new_name
	target_is_static := canonical.is_static

	for prog in progs {
		sem_res := semantic.analyze(scratch, prog, nil, semantic.Semantic_Options{skip_syntax_checks = true})
		sem := &sem_res.semantic

		class_syms := make(map[syntax.Symbol_Id]struct{}, 8, salloc)
		processed_classes := make(map[rawptr]struct{}, 8, salloc)

		// 1. In def file, locate and process `target_cls`.
		if task.is_def_file {
			target_cls: ^ast.Class_Node
			best_size := max(u32)
			_find_enclosing_class(prog, canonical.byte_start, canonical.byte_end, &target_cls, &best_size, salloc)
			if target_cls != nil && target_cls.body != nil {
				processed_classes[rawptr(target_cls)] = {}
				if !_check_class_body_member_collision(target_cls, &sf, task.rel_path, new_name, bare_new, is_private, target_is_static, collisions) {
					return old_errs
				}
				if is_private {
					if coll_span, has_priv_coll := _check_nested_class_private_collision(target_cls.body, bare_old, bare_new, salloc); has_priv_coll {
						ln, col := _span_start_line_col(&sf, coll_span)
						_, _ = append(collisions, Rename_Collision{
							rel_path = task.rel_path,
							line     = ln,
							col      = col,
							reason   = "renamed private member reference would be shadowed by nested class private member",
						})
						return old_errs
					}
				}
				if !_rename_class_body_decls_and_uses(
					out_arena, scratch, target_cls, &sf, sem, task.rel_path,
					old_name, new_name, bare_old, bare_new,
					is_private, target_is_static, false, edits, collisions,
				) {
					return old_errs
				}
				if !is_private && target_cls.name != nil && !syntax.symbol_id_is_none(target_cls.name.symbol_id) {
					class_syms[target_cls.name.symbol_id] = {}
				}
			}
		}

		if is_private {
			continue
		}

		// 2. Collect local imported bindings of the target class (and any re-exported subclasses).
		_collect_imported_container_syms(prog, task.import_sites[:], &class_syms)

		// 3. Fixed-point subclass discovery (`extends BaseCalc`, multi-level, same-file & cross-file).
		all_classes := make([dynamic]^ast.Class_Node, 0, 8, salloc)
		_collect_all_classes_in_program(prog, &all_classes, salloc)

		changed := true
		for changed {
			changed = false
			for cls in all_classes {
				if cls == nil || cls.body == nil {
					continue
				}
				if _, done := processed_classes[rawptr(cls)]; done {
					continue
				}
				if !_expr_resolves_to_sym_set(cls.super_class, sem, &class_syms) {
					continue
				}
				processed_classes[rawptr(cls)] = {}
				changed = true
				if cls.name != nil && !syntax.symbol_id_is_none(cls.name.symbol_id) {
					class_syms[cls.name.symbol_id] = {}
				}
				if !_check_class_body_member_collision(cls, &sf, task.rel_path, new_name, bare_new, false, target_is_static, collisions) {
					return old_errs
				}
				if !_rename_class_body_decls_and_uses(
					out_arena, scratch, cls, &sf, sem, task.rel_path,
					old_name, new_name, bare_old, bare_new,
					false, target_is_static, true, edits, collisions,
				) {
					return old_errs
				}
			}
		}

		if len(class_syms) == 0 {
			continue
		}

		// 4. Rewrite static calls (`Cls.m()`, `Alias.m()`, `SubCls.m()`) OR typed instance calls (`inst.m()`).
		if target_is_static {
			_rename_static_member_accesses_on_sym_set(prog, &sf, sem, &class_syms, old_name, new_name, edits, salloc)
		} else {
			instance_syms := make(map[syntax.Symbol_Id]struct{}, 16, salloc)
			array_syms := make(map[syntax.Symbol_Id]struct{}, 8, salloc)
			container_props := make([dynamic]_Typed_Prop_Entry, 0, 8, salloc)
			binding_container_type := make(map[syntax.Symbol_Id]ast.Ts_Type, 8, salloc)
			tctx := _Typed_Binding_Ctx{
				sem                    = sem,
				type_syms              = &class_syms,
				class_syms             = &class_syms,
				typed_syms             = &instance_syms,
				array_typed_syms       = &array_syms,
				binding_container_type = &binding_container_type,
			}
			_collect_container_type_props(prog, sem, &class_syms, nil, &container_props, nil, salloc)
			tctx.container_props = container_props[:]
			_collect_typed_bindings_for_types(prog, &tctx, salloc)
			_rename_typed_instance_uses(out_arena, prog, &sf, &tctx, old_name, new_name, false, edits, salloc)
		}
	}

	return old_errs
}

// =============================================================================
// Mode 2b: Interface Member (`Iface.prop` / `Iface.method`)
// =============================================================================

@(private = "file", require_results)
_iface_member_key_info :: proc "contextless" (sig: ast.Ts_Signature) -> (name: string, span: sp.Span, ok: bool) {
	#partial switch m in sig {
	case ^ast.Ts_Property_Signature:
		if m == nil || m.computed {
			return "", sp.SPAN_NONE, false
		}
		if id, is_id := ast.ts_property_signature_key(m).(^ast.Ident_Name); is_id && id != nil && len(id.name) > 0 {
			return id.name, id.span, true
		}
	case ^ast.Ts_Method_Signature:
		if m == nil || m.computed {
			return "", sp.SPAN_NONE, false
		}
		if id, is_id := m.key.(^ast.Ident_Name); is_id && id != nil && len(id.name) > 0 {
			return id.name, id.span, true
		}
	}
	return "", sp.SPAN_NONE, false
}

@(private = "file", require_results)
_rename_plan_interface_member_file :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	task: ^_Rename_File_Task,
	canonical: ^_Rename_Canonical_Sym,
	new_name: string,
	src_text: string,
	edits: ^[dynamic]_Rename_Raw_Edit,
	collisions: ^[dynamic]Rename_Collision,
) -> u32 {
	salloc := arena.allocator(scratch)
	progs := make([dynamic]^ast.Program, 0, 2, salloc)
	sf: source.Source_File
	old_errs := _parse_js_programs_for_file(scratch, task, src_text, &sf, &progs)
	if len(progs) == 0 {
		return old_errs
	}

	old_name := canonical.name

	for prog in progs {
		sem_res := semantic.analyze(scratch, prog, nil, semantic.Semantic_Options{skip_syntax_checks = true})
		sem := &sem_res.semantic

		iface_syms := make(map[syntax.Symbol_Id]struct{}, 8, salloc)
		class_syms := make(map[syntax.Symbol_Id]struct{}, 8, salloc)
		container_ns_targets := make([dynamic]_Rename_NS_Target, 0, 4, salloc)
		processed_ifaces := make(map[rawptr]struct{}, 8, salloc)
		processed_classes := make(map[rawptr]struct{}, 8, salloc)

		all_ifaces := make([dynamic]^ast.Ts_Interface_Declaration, 0, 8, salloc)
		all_classes := make([dynamic]^ast.Class_Node, 0, 8, salloc)
		_collect_all_ifaces_and_classes_in_program(prog, &all_ifaces, &all_classes, salloc)

		// 1. In def file, locate enclosing interface (and any declaration-merged sibling interfaces).
		if task.is_def_file {
			target_iface: ^ast.Ts_Interface_Declaration
			best_sz := max(u32)
			for iface in all_ifaces {
				if iface != nil && iface.span.start <= canonical.byte_start && canonical.byte_end <= iface.span.end {
					sz := iface.span.end - iface.span.start
					if sz < best_sz {
						best_sz = sz
						target_iface = iface
					}
				}
			}
			if target_iface != nil && target_iface.name != nil && !syntax.symbol_id_is_none(target_iface.name.symbol_id) {
				iface_syms[target_iface.name.symbol_id] = {}
			}
			if target_iface != nil && target_iface.body != nil {
				processed_ifaces[rawptr(target_iface)] = {}
				if !_check_and_rename_iface_body(target_iface, &sf, task.rel_path, old_name, new_name, edits, collisions) {
					return old_errs
				}
			}
		}

		// 2. Collect local imported bindings of the target interface / sub-interfaces / implementing classes.
		_collect_imported_container_syms(prog, task.import_sites[:], &iface_syms, &container_ns_targets)
		for sid in iface_syms {
			class_syms[sid] = {}
		}

		// 3. Fixed-point over merged interfaces, sub-interfaces (`extends`), and implementing/subclasses (`implements` / `extends`).
		changed := true
		for changed {
			changed = false
			for iface in all_ifaces {
				if iface == nil || iface.body == nil {
					continue
				}
				if _, done := processed_ifaces[rawptr(iface)]; done {
					continue
				}
				is_merged := iface.name != nil && !syntax.symbol_id_is_none(iface.name.symbol_id) && (iface.name.symbol_id in iface_syms)
				extends_target := false
				if !is_merged {
					for h in iface.extends {
						if h != nil && _expr_resolves_to_sym_set(h.expression, sem, &iface_syms, container_ns_targets[:]) {
							extends_target = true
							break
						}
					}
				}
				if !is_merged && !extends_target {
					continue
				}
				processed_ifaces[rawptr(iface)] = {}
				changed = true
				if iface.name != nil && !syntax.symbol_id_is_none(iface.name.symbol_id) {
					iface_syms[iface.name.symbol_id] = {}
				}
				if !_check_and_rename_iface_body(iface, &sf, task.rel_path, old_name, new_name, edits, collisions) {
					return old_errs
				}
			}
			for cls in all_classes {
				if cls == nil || cls.body == nil {
					continue
				}
				if _, done := processed_classes[rawptr(cls)]; done {
					continue
				}
				matches := false
				for imp in cls.implements {
					if imp != nil && _ts_type_name_resolves_to_sym_set(imp.expression, sem, &iface_syms, container_ns_targets[:]) {
						matches = true
						break
					}
				}
				if !matches && _expr_resolves_to_sym_set(cls.super_class, sem, &class_syms) {
					matches = true
				}
				if !matches {
					continue
				}
				processed_classes[rawptr(cls)] = {}
				changed = true
				if cls.name != nil && !syntax.symbol_id_is_none(cls.name.symbol_id) {
					class_syms[cls.name.symbol_id] = {}
					iface_syms[cls.name.symbol_id] = {}
				}
				if !_check_class_body_member_collision(cls, &sf, task.rel_path, new_name, new_name, false, false, collisions) {
					return old_errs
				}
				if !_rename_class_body_decls_and_uses(
					out_arena, scratch, cls, &sf, sem, task.rel_path,
					old_name, new_name, old_name, new_name,
					false, false, true, edits, collisions,
				) {
					return old_errs
				}
			}
		}

		// 3b. Collect React components (and compound sub-components) whose props type is this interface
		//     (locally declared OR imported), and rewrite matching JSX attribute names
		//     (`<Comp oldProp=... />`, `<Comp<T> oldProp />`, `<UI.Comp oldProp=... />`, `<Tabs.Trigger oldProp=... />`, `<UI.Tabs.Trigger oldProp=... />`).
		comp_syms := make(map[syntax.Symbol_Id]struct{}, 8, salloc)
		comp_ns_targets := make([dynamic]_Rename_NS_Target, 0, 4, salloc)
		comp_deep_ns_targets := make([dynamic]_Rename_Compound_NS_Target, 0, 4, salloc)
		fc_callbacks := make([dynamic]ast.Ast_Node, 0, 4, salloc)
		class_comps := make([dynamic]^ast.Class_Node, 0, 4, salloc)
		props_type_syms := make(map[syntax.Symbol_Id]struct{}, len(iface_syms) + 4, salloc)
		for sid in iface_syms {
			props_type_syms[sid] = {}
		}
		_collect_imported_react_component_syms(prog, task.import_sites[:], &comp_syms, &comp_ns_targets, &comp_deep_ns_targets)
		_collect_react_props_components_in_program(
			prog, sem, &props_type_syms, container_ns_targets[:],
			&comp_syms, &comp_ns_targets, comp_deep_ns_targets[:], &fc_callbacks, &class_comps, salloc,
		)
		if len(comp_syms) > 0 || len(comp_ns_targets) > 0 || len(comp_deep_ns_targets) > 0 {
			_rename_jsx_component_props_in_program(
				prog, &sf, sem, &comp_syms, comp_ns_targets[:], comp_deep_ns_targets[:],
				old_name, new_name, edits, salloc,
			)
		}

		// 4. Track locally typed bindings, imported/local container interface/type-alias props,
		//    imported/local typed functions, FC/forwardRef/memo callbacks, and class component `this.props`!
		typed_syms := make(map[syntax.Symbol_Id]struct{}, 16, salloc)
		array_syms := make(map[syntax.Symbol_Id]struct{}, 8, salloc)
		container_props := make([dynamic]_Typed_Prop_Entry, 0, 8, salloc)
		container_ns_props := make([dynamic]_Typed_NS_Prop_Entry, 0, 4, salloc)
		fn_params := make([dynamic]_Typed_Fn_Param, 0, 8, salloc)
		fn_ns_params := make([dynamic]_Typed_Fn_NS_Param, 0, 4, salloc)
		binding_container_type := make(map[syntax.Symbol_Id]ast.Ts_Type, 8, salloc)

		_collect_imported_container_props(prog, task.import_sites[:], &container_props, &container_ns_props)
		_collect_imported_typed_fns(prog, task.import_sites[:], &fn_params, &fn_ns_params)

		if len(props_type_syms) == 0 && len(container_ns_targets) == 0 &&
		   len(container_props) == 0 && len(container_ns_props) == 0 &&
		   len(fn_params) == 0 && len(fn_ns_params) == 0 &&
		   len(fc_callbacks) == 0 && len(class_comps) == 0 {
			continue
		}

		// Implicitly typed props param 0 on `React.FC<Props>`, `forwardRef<Ref, Props>`, `memo<Props>` callbacks.
		for cb_node in fc_callbacks {
			params: ^ast.Formal_Parameters
			#partial switch cb in cb_node {
			case ^ast.Arrow_Function_Expr:
				if cb != nil {
					params = cb.params
				}
			case ^ast.Function_Node:
				if cb != nil {
					params = cb.params
				}
			}
			if params != nil && len(params.items) >= 1 {
				p0 := &params.items[0]
				if bi := _param_binding_ident(p0.pattern); bi != nil && !syntax.symbol_id_is_none(bi.symbol_id) {
					typed_syms[bi.symbol_id] = {}
				} else if !_ts_type_matches_sym_set(p0.type_annotation, sem, &props_type_syms, container_ns_targets[:]) {
					_rename_object_pattern_prop(out_arena, &sf, p0.pattern, old_name, new_name, edits)
				}
			}
		}

		// Implicitly typed `this.props` inside `class Comp extends React.Component<Props>` bodies.
		for cls in class_comps {
			_rename_class_component_props_uses(out_arena, cls, &sf, sem, old_name, new_name, &typed_syms, edits, salloc)
		}

		if len(props_type_syms) > 0 || len(container_ns_targets) > 0 {
			_collect_container_type_props(prog, sem, &props_type_syms, container_ns_targets[:], &container_props, &fn_params, salloc)
		}
		if len(container_props) > 0 || len(container_ns_props) > 0 {
			_propagate_local_container_type_props(prog, sem, &container_props, container_ns_props[:], salloc)
		}

		tctx := _Typed_Binding_Ctx{
			sem                    = sem,
			type_syms              = &props_type_syms,
			class_syms             = &class_syms,
			ns_targets             = container_ns_targets[:],
			typed_syms             = &typed_syms,
			array_typed_syms       = &array_syms,
			container_props        = container_props[:],
			container_ns_props     = container_ns_props[:],
			fn_params              = fn_params[:],
			fn_ns_params           = fn_ns_params[:],
			binding_container_type = &binding_container_type,
		}
		_collect_typed_bindings_for_types(prog, &tctx, salloc)
		_rename_typed_instance_uses(out_arena, prog, &sf, &tctx, old_name, new_name, true, edits, salloc)
	}

	return old_errs
}

// =============================================================================
// Mode 2c: Compound Object / React Compound Component Member (`Tabs.Trigger`, `Card.Header`)
// =============================================================================

@(private = "file", require_results)
_rename_plan_object_member_file :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	task: ^_Rename_File_Task,
	canonical: ^_Rename_Canonical_Sym,
	new_name: string,
	src_text: string,
	edits: ^[dynamic]_Rename_Raw_Edit,
	collisions: ^[dynamic]Rename_Collision,
) -> u32 {
	salloc := arena.allocator(scratch)
	progs := make([dynamic]^ast.Program, 0, 2, salloc)
	sf: source.Source_File
	old_errs := _parse_js_programs_for_file(scratch, task, src_text, &sf, &progs)
	if len(progs) == 0 {
		return old_errs
	}

	old_name := canonical.name

	for prog in progs {
		sem_res := semantic.analyze(scratch, prog, nil, semantic.Semantic_Options{skip_syntax_checks = true})
		sem := &sem_res.semantic

		container_syms := make(map[syntax.Symbol_Id]struct{}, 8, salloc)
		module_ns_targets := make([dynamic]_Rename_NS_Target, 0, 4, salloc)

		// 1. In definition file, locate the enclosing declarator & object literal, check collision, and rename property key!
		if task.is_def_file {
			target_vd := _find_enclosing_var_declarator(prog, canonical.byte_start, canonical.byte_end, salloc)
			if target_vd != nil {
				if bi, ok := target_vd.binding.(^ast.Binding_Ident); ok && bi != nil && !syntax.symbol_id_is_none(bi.symbol_id) {
					container_syms[bi.symbol_id] = {}
				}
				objs_buf: [4]^ast.Object_Expr
				objs := _collect_declarator_compound_objects(target_vd.init, objs_buf[:], salloc)
				// Collision check across all compound source objects of this declarator.
				for obj in objs {
					for item in obj.properties {
						if kname, kspan, _, ok := _object_item_key_info(item); ok && kname == new_name {
							ln, col := _span_start_line_col(&sf, kspan)
							_, _ = append(collisions, Rename_Collision{
								rel_path = task.rel_path,
								line     = ln,
								col      = col,
								reason   = "object property already declared on compound component",
							})
							return old_errs
						}
					}
				}
				// Rename the target property key (expanding shorthand `{ TabsTrigger }` -> `{ TabButton: TabsTrigger }`!).
				for obj in objs {
					for item in obj.properties {
						if kname, kspan, is_shorthand, ok := _object_item_key_info(item); ok && kname == old_name {
							if is_shorthand {
								if expanded, err := _alloc_colon_shorthand_expand(out_arena, new_name, old_name); err == nil {
									_emit_span_edit(edits, &sf, kspan, expanded)
								}
							} else {
								_emit_span_edit(edits, &sf, kspan, new_name)
							}
						}
					}
				}
			}
		}

		// 2. Collect imported bindings of the parent container (named, aliased, default, and `import * as UI`).
		_collect_imported_container_syms(prog, task.import_sites[:], &container_syms, &module_ns_targets)

		if len(container_syms) == 0 && len(module_ns_targets) == 0 {
			continue
		}

		// 3. Propagate local aliases (`const T = Tabs;` or `const T = UI.Tabs;`).
		Alias_Ctx :: struct {
			sem:               ^semantic.Semantic,
			container_syms:    ^map[syntax.Symbol_Id]struct{},
			module_ns_targets: []_Rename_NS_Target,
			changed:           bool,
		}
		actx := Alias_Ctx{
			sem               = sem,
			container_syms    = &container_syms,
			module_ns_targets = module_ns_targets[:],
		}
		awctx: ast.Walk_Ctx
		ast.walk_ctx_init(&awctx, salloc, &actx)
		av := ast.Visitor{
			kind_filter = {.Variable_Declarator},
			enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
				s := (^Alias_Ctx)(ctx.user_data)
				vd, ok := node.(^ast.Variable_Declarator)
				if !ok || vd == nil || vd.init == nil {
					return .Continue
				}
				bi, is_bi := vd.binding.(^ast.Binding_Ident)
				if !is_bi || bi == nil || syntax.symbol_id_is_none(bi.symbol_id) {
					return .Continue
				}
				if _, exists := s.container_syms[bi.symbol_id]; exists {
					return .Continue
				}
				if _expr_resolves_to_sym_set(vd.init, s.sem, s.container_syms, s.module_ns_targets) {
					s.container_syms[bi.symbol_id] = {}
					s.changed = true
				}
				return .Continue
			},
		}
		for _ in 0 ..< 3 {
			actx.changed = false
			ast.walk_program(prog, &av, &awctx)
			if !actx.changed {
				break
			}
		}
		ast.walk_ctx_destroy(&awctx)

		// 4. Rewrite member accesses (`Tabs.Trigger`, `T.Trigger`, `UI.Tabs.Trigger`),
		//    destructuring (`const { Trigger } = Tabs`), and JSX member tags (BOTH opening AND closing!).
		Use_Ctx :: struct {
			out_arena:         ^arena.Arena,
			sf:                ^source.Source_File,
			sem:               ^semantic.Semantic,
			container_syms:    ^map[syntax.Symbol_Id]struct{},
			module_ns_targets: []_Rename_NS_Target,
			old_name:          string,
			new_name:          string,
			edits:             ^[dynamic]_Rename_Raw_Edit,
		}
		uctx := Use_Ctx{
			out_arena         = out_arena,
			sf                = &sf,
			sem               = sem,
			container_syms    = &container_syms,
			module_ns_targets = module_ns_targets[:],
			old_name          = old_name,
			new_name          = new_name,
			edits             = edits,
		}
		uwctx: ast.Walk_Ctx
		ast.walk_ctx_init(&uwctx, salloc, &uctx)
		uv := ast.Visitor{
			kind_filter = {.Static_Member_Expr, .Variable_Declarator, .Jsx_Member_Expression},
			enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
				s := (^Use_Ctx)(ctx.user_data)
				#partial switch n in node {
				case ^ast.Static_Member_Expr:
					if n != nil && n.property.name == s.old_name {
						if _expr_resolves_to_sym_set(n.object, s.sem, s.container_syms, s.module_ns_targets) {
							_emit_span_edit(s.edits, s.sf, n.property.span, s.new_name)
						}
					}
				case ^ast.Variable_Declarator:
					if n != nil && n.init != nil {
						if _expr_resolves_to_sym_set(n.init, s.sem, s.container_syms, s.module_ns_targets) {
							_rename_object_pattern_prop(s.out_arena, s.sf, n.binding, s.old_name, s.new_name, s.edits)
						}
					}
				case ^ast.Jsx_Member_Expression:
					// `ast.walk_program` visits BOTH opening AND closing `Jsx_Member_Expression` nodes
					// with semantic `reference_id` resolved on both!
					if n != nil && n.property.name == s.old_name {
						matched := false
						#partial switch obj in n.object {
						case ^ast.Ident_Ref:
							matched = _ident_ref_resolves_to_sym_set(obj, s.sem, s.container_syms)
						case ^ast.Jsx_Member_Expression:
							if obj != nil {
								if ns_id, ok := obj.object.(^ast.Ident_Ref); ok && ns_id != nil {
									matched = _ident_matches_ns_list(ns_id, obj.property.name, s.sem, s.module_ns_targets)
								}
							}
						}
						if matched {
							_emit_span_edit(s.edits, s.sf, n.property.span, s.new_name)
						}
					}
				}
				return .Continue
			},
		}
		ast.walk_program(prog, &uv, &uwctx)
		ast.walk_ctx_destroy(&uwctx)
	}

	return old_errs
}

@(private = "file", require_results)
_object_item_key_info :: proc "contextless" (
	item: ast.Object_Property_Kind,
) -> (
	name: string,
	span: sp.Span,
	is_shorthand: bool,
	ok: bool,
) {
	#partial switch prop in item {
	case ^ast.Object_Property:
		if prop == nil || (.Computed in prop.flags) {
			return "", sp.SPAN_NONE, false, false
		}
		if id, is_id := ast.object_property_key(prop).(^ast.Ident_Name); is_id && id != nil && len(id.name) > 0 {
			return id.name, id.span, .Shorthand in prop.flags, true
		}
	case ^ast.Object_Method_Property:
		if prop == nil || (.Computed in prop.flags) {
			return "", sp.SPAN_NONE, false, false
		}
		if id, is_id := prop.key.(^ast.Ident_Name); is_id && id != nil && len(id.name) > 0 {
			return id.name, id.span, false, true
		}
	}
	return "", sp.SPAN_NONE, false, false
}

@(private = "file", require_results)
_find_enclosing_var_declarator :: proc(
	prog: ^ast.Program,
	target_start: u32,
	target_end: u32,
	alloc: mem.Allocator,
) -> ^ast.Variable_Declarator {
	Ctx :: struct {
		target_start: u32,
		target_end:   u32,
		best:         ^ast.Variable_Declarator,
		best_sz:      u32,
	}
	c := Ctx{target_start = target_start, target_end = target_end, best_sz = max(u32)}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &c)
	defer ast.walk_ctx_destroy(&wctx)
	v := ast.Visitor{
		kind_filter = {.Variable_Declarator},
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			s := (^Ctx)(ctx.user_data)
			if vd, ok := node.(^ast.Variable_Declarator); ok && vd != nil {
				if vd.span.start <= s.target_start && s.target_end <= vd.span.end {
					sz := vd.span.end - vd.span.start
					if sz < s.best_sz {
						s.best_sz = sz
						s.best = vd
					}
				}
			}
			return .Continue
		},
	}
	ast.walk_program(prog, &v, &wctx)
	return c.best
}

@(private = "file", require_results)
_collect_declarator_compound_objects :: proc(
	init: ast.Expr,
	stack_buf: []^ast.Object_Expr,
	overflow_alloc: mem.Allocator,
) -> []^ast.Object_Expr {
	u := _unwrap_expr_with_ts_casts(init)
	#partial switch e in u {
	case ^ast.Object_Expr:
		if e != nil {
			if len(stack_buf) >= 1 {
				stack_buf[0] = e
				return stack_buf[:1]
			}
			out := make([]^ast.Object_Expr, 1, overflow_alloc)
			out[0] = e
			return out
		}
	case ^ast.Call_Expr:
		if e != nil && len(e.arguments) >= 2 && _is_object_assign_callee(e.callee) {
			n := 0
			overflow: [dynamic]^ast.Object_Expr
			for arg in e.arguments[1:] {
				if arg_expr, ok := ast.argument_as_expr(arg); ok {
					if obj, is_obj := _unwrap_expr_with_ts_casts(arg_expr).(^ast.Object_Expr); is_obj && obj != nil {
						if overflow.allocator.procedure == nil {
							if n < len(stack_buf) {
								stack_buf[n] = obj
								n += 1
							} else {
								overflow = make([dynamic]^ast.Object_Expr, 0, max(len(stack_buf) * 2, 4), overflow_alloc)
								for prev in stack_buf[:n] {
									_, _ = append(&overflow, prev)
								}
								_, _ = append(&overflow, obj)
							}
						} else {
							_, _ = append(&overflow, obj)
						}
					}
				}
			}
			if overflow.allocator.procedure != nil {
				return overflow[:]
			}
			return stack_buf[:n]
		}
	}
	return nil
}

@(private = "file", require_results)
_unwrap_expr_with_ts_casts :: proc "contextless" (expr: ast.Expr) -> ast.Expr {
	cur := expr
	for _ in 0 ..< 16 {
		#partial switch e in cur {
		case ^ast.Paren_Expr:
			if e == nil {
				return nil
			}
			cur = e.expression
		case ^ast.Ts_Non_Null_Expr:
			if e == nil {
				return nil
			}
			cur = e.expression
		case ^ast.Ts_As_Expr:
			if e == nil {
				return nil
			}
			cur = e.expression
		case ^ast.Ts_Satisfies_Expr:
			if e == nil {
				return nil
			}
			cur = e.expression
		case ^ast.Ts_Type_Assertion:
			if e == nil {
				return nil
			}
			cur = e.expression
		case ^ast.Ts_Instantiation_Expr:
			if e == nil {
				return nil
			}
			cur = e.expression
		case:
			return cur
		}
	}
	return cur
}

@(private = "file", require_results)
_is_object_assign_callee :: proc "contextless" (callee: ast.Expr) -> bool {
	u := _unwrap_expr_with_ts_casts(callee)
	mem, ok := u.(^ast.Static_Member_Expr)
	if !ok || mem == nil || mem.property.name != "assign" {
		return false
	}
	id, is_id := _unwrap_expr_with_ts_casts(mem.object).(^ast.Ident_Ref)
	return is_id && id != nil && id.name == "Object"
}

@(private = "file", require_results)
_check_and_rename_iface_body :: proc(
	iface: ^ast.Ts_Interface_Declaration,
	sf: ^source.Source_File,
	rel_path: string,
	old_name: string,
	new_name: string,
	edits: ^[dynamic]_Rename_Raw_Edit,
	collisions: ^[dynamic]Rename_Collision,
) -> bool {
	if iface == nil || iface.body == nil {
		return true
	}
	for sig in iface.body.body {
		mname, mspan, ok := _iface_member_key_info(sig)
		if !ok {
			continue
		}
		if mname == new_name {
			ln, col := _span_start_line_col(sf, mspan)
			_, _ = append(collisions, Rename_Collision{
				rel_path = rel_path,
				line     = ln,
				col      = col,
				reason   = "interface member already declared in interface",
			})
			return false
		}
	}
	for sig in iface.body.body {
		mname, mspan, ok := _iface_member_key_info(sig)
		if ok && mname == old_name {
			_emit_span_edit(edits, sf, mspan, new_name)
		}
	}
	return true
}

@(private = "file")
_collect_imported_container_syms :: proc(
	prog: ^ast.Program,
	import_sites: []_Rename_Import_Site,
	out_syms: ^map[syntax.Symbol_Id]struct{},
	out_ns: ^[dynamic]_Rename_NS_Target = nil,
) {
	if prog == nil || len(import_sites) == 0 {
		return
	}
	for stmt in prog.body {
		imp, is_imp := stmt.(^ast.Import_Declaration)
		if !is_imp || imp == nil || imp.source == nil {
			continue
		}
		src_spec, s_ok := str.js_str_as_utf8(imp.source.value)
		if !s_ok {
			continue
		}
		for site in import_sites {
			if !site.is_container_ns || site.specifier != src_spec {
				continue
			}
			for spec_item in imp.specifiers {
				#partial switch spc in spec_item {
				case ^ast.Import_Specifier:
					if !site.is_namespace && spc != nil && spc.local != nil && !syntax.symbol_id_is_none(spc.local.symbol_id) {
						if _module_export_name_str(spc.imported) == site.imported_name {
							out_syms[spc.local.symbol_id] = {}
						}
					}
				case ^ast.Import_Default_Specifier:
					if !site.is_namespace && spc != nil && spc.local != nil && !syntax.symbol_id_is_none(spc.local.symbol_id) {
						if site.imported_name == "default" {
							out_syms[spc.local.symbol_id] = {}
						}
					}
				case ^ast.Import_Namespace_Specifier:
					if site.is_namespace && out_ns != nil && spc != nil && spc.local != nil && !syntax.symbol_id_is_none(spc.local.symbol_id) {
						_, _ = append(out_ns, _Rename_NS_Target{
							sym_id      = spc.local.symbol_id,
							member_name = site.imported_name,
						})
					}
				}
			}
		}
	}
}

@(private = "file")
_append_unique_ns_target :: proc(list: ^[dynamic]_Rename_NS_Target, entry: _Rename_NS_Target) -> bool {
	if list == nil || syntax.symbol_id_is_none(entry.sym_id) || len(entry.member_name) == 0 {
		return false
	}
	for ex in list {
		if ex.sym_id == entry.sym_id && ex.member_name == entry.member_name {
			return false
		}
	}
	_, _ = append(list, entry)
	return true
}

@(private = "file")
_append_unique_deep_ns_target :: proc(list: ^[dynamic]_Rename_Compound_NS_Target, entry: _Rename_Compound_NS_Target) {
	if list == nil || syntax.symbol_id_is_none(entry.ns_sym_id) || len(entry.export_name) == 0 || len(entry.member_name) == 0 {
		return
	}
	for ex in list {
		if ex.ns_sym_id == entry.ns_sym_id && ex.export_name == entry.export_name && ex.member_name == entry.member_name {
			return
		}
	}
	_, _ = append(list, entry)
}

@(private = "file")
_collect_imported_react_component_syms :: proc(
	prog: ^ast.Program,
	import_sites: []_Rename_Import_Site,
	out_syms: ^map[syntax.Symbol_Id]struct{},
	out_ns: ^[dynamic]_Rename_NS_Target,
	out_deep_ns: ^[dynamic]_Rename_Compound_NS_Target = nil,
) {
	if prog == nil || len(import_sites) == 0 {
		return
	}
	for stmt in prog.body {
		imp, is_imp := stmt.(^ast.Import_Declaration)
		if !is_imp || imp == nil || imp.source == nil {
			continue
		}
		src_spec, s_ok := str.js_str_as_utf8(imp.source.value)
		if !s_ok {
			continue
		}
		for site in import_sites {
			if !site.is_react_component || site.specifier != src_spec {
				continue
			}
			is_compound := len(site.compound_member) > 0
			for spec_item in imp.specifiers {
				#partial switch spc in spec_item {
				case ^ast.Import_Specifier:
					if !site.is_namespace && spc != nil && spc.local != nil && !syntax.symbol_id_is_none(spc.local.symbol_id) {
						if _module_export_name_str(spc.imported) == site.imported_name {
							if is_compound {
								_ = _append_unique_ns_target(out_ns, _Rename_NS_Target{
									sym_id      = spc.local.symbol_id,
									member_name = site.compound_member,
								})
							} else {
								out_syms[spc.local.symbol_id] = {}
							}
						}
					}
				case ^ast.Import_Default_Specifier:
					if !site.is_namespace && spc != nil && spc.local != nil && !syntax.symbol_id_is_none(spc.local.symbol_id) {
						if site.imported_name == "default" {
							if is_compound {
								_ = _append_unique_ns_target(out_ns, _Rename_NS_Target{
									sym_id      = spc.local.symbol_id,
									member_name = site.compound_member,
								})
							} else {
								out_syms[spc.local.symbol_id] = {}
							}
						}
					}
				case ^ast.Import_Namespace_Specifier:
					if site.is_namespace && spc != nil && spc.local != nil && !syntax.symbol_id_is_none(spc.local.symbol_id) {
						if is_compound {
							_append_unique_deep_ns_target(out_deep_ns, _Rename_Compound_NS_Target{
								ns_sym_id   = spc.local.symbol_id,
								export_name = site.imported_name,
								member_name = site.compound_member,
							})
						} else {
							_ = _append_unique_ns_target(out_ns, _Rename_NS_Target{
								sym_id      = spc.local.symbol_id,
								member_name = site.imported_name,
							})
						}
					}
				}
			}
		}
	}
}

@(private = "file")
_collect_imported_typed_fns :: proc(
	prog: ^ast.Program,
	import_sites: []_Rename_Import_Site,
	out_fn_params: ^[dynamic]_Typed_Fn_Param,
	out_fn_ns_params: ^[dynamic]_Typed_Fn_NS_Param,
) {
	if prog == nil || len(import_sites) == 0 {
		return
	}
	append_unique_fn :: proc(list: ^[dynamic]_Typed_Fn_Param, item: _Typed_Fn_Param) {
		for ex in list {
			if ex.fn_sym == item.fn_sym && ex.param_idx == item.param_idx && ex.is_array == item.is_array {
				return
			}
		}
		_, _ = append(list, item)
	}
	append_unique_fn_ns :: proc(list: ^[dynamic]_Typed_Fn_NS_Param, item: _Typed_Fn_NS_Param) {
		for ex in list {
			if ex.ns_sym == item.ns_sym && ex.member_name == item.member_name && ex.param_idx == item.param_idx && ex.is_array == item.is_array {
				return
			}
		}
		_, _ = append(list, item)
	}

	for stmt in prog.body {
		imp, is_imp := stmt.(^ast.Import_Declaration)
		if !is_imp || imp == nil || imp.source == nil {
			continue
		}
		src_spec, s_ok := str.js_str_as_utf8(imp.source.value)
		if !s_ok {
			continue
		}
		for site in import_sites {
			if !site.is_typed_fn || site.specifier != src_spec {
				continue
			}
			for spec_item in imp.specifiers {
				#partial switch spc in spec_item {
				case ^ast.Import_Specifier:
					if !site.is_namespace && spc != nil && spc.local != nil && !syntax.symbol_id_is_none(spc.local.symbol_id) {
						if _module_export_name_str(spc.imported) == site.imported_name {
							append_unique_fn(out_fn_params, _Typed_Fn_Param{
								fn_sym    = spc.local.symbol_id,
								param_idx = site.fn_param_idx,
								is_array  = site.fn_param_is_array,
							})
						}
					}
				case ^ast.Import_Default_Specifier:
					if !site.is_namespace && spc != nil && spc.local != nil && !syntax.symbol_id_is_none(spc.local.symbol_id) {
						if site.imported_name == "default" {
							append_unique_fn(out_fn_params, _Typed_Fn_Param{
								fn_sym    = spc.local.symbol_id,
								param_idx = site.fn_param_idx,
								is_array  = site.fn_param_is_array,
							})
						}
					}
				case ^ast.Import_Namespace_Specifier:
					if site.is_namespace && out_fn_ns_params != nil && spc != nil && spc.local != nil && !syntax.symbol_id_is_none(spc.local.symbol_id) {
						append_unique_fn_ns(out_fn_ns_params, _Typed_Fn_NS_Param{
							ns_sym      = spc.local.symbol_id,
							member_name = site.imported_name,
							param_idx   = site.fn_param_idx,
							is_array    = site.fn_param_is_array,
						})
					}
				}
			}
		}
	}
}

@(private = "file")
_collect_imported_container_props :: proc(
	prog: ^ast.Program,
	import_sites: []_Rename_Import_Site,
	out_props: ^[dynamic]_Typed_Prop_Entry,
	out_ns_props: ^[dynamic]_Typed_NS_Prop_Entry,
) {
	if prog == nil || len(import_sites) == 0 {
		return
	}
	append_unique_prop :: proc(list: ^[dynamic]_Typed_Prop_Entry, item: _Typed_Prop_Entry) {
		for ex in list {
			if ex.container_sym == item.container_sym && ex.prop_name == item.prop_name && ex.is_array == item.is_array {
				return
			}
		}
		_, _ = append(list, item)
	}
	append_unique_ns_prop :: proc(list: ^[dynamic]_Typed_NS_Prop_Entry, item: _Typed_NS_Prop_Entry) {
		for ex in list {
			if ex.ns_sym == item.ns_sym && ex.type_name == item.type_name && ex.prop_name == item.prop_name && ex.is_array == item.is_array {
				return
			}
		}
		_, _ = append(list, item)
	}

	for stmt in prog.body {
		imp, is_imp := stmt.(^ast.Import_Declaration)
		if !is_imp || imp == nil || imp.source == nil {
			continue
		}
		src_spec, s_ok := str.js_str_as_utf8(imp.source.value)
		if !s_ok {
			continue
		}
		for site in import_sites {
			if !site.is_container_prop || site.specifier != src_spec || len(site.container_prop) == 0 {
				continue
			}
			for spec_item in imp.specifiers {
				#partial switch spc in spec_item {
				case ^ast.Import_Specifier:
					if !site.is_namespace && spc != nil && spc.local != nil && !syntax.symbol_id_is_none(spc.local.symbol_id) {
						if _module_export_name_str(spc.imported) == site.imported_name {
							append_unique_prop(out_props, _Typed_Prop_Entry{
								container_sym = spc.local.symbol_id,
								prop_name     = site.container_prop,
								is_array      = site.container_is_array,
							})
						}
					}
				case ^ast.Import_Default_Specifier:
					if !site.is_namespace && spc != nil && spc.local != nil && !syntax.symbol_id_is_none(spc.local.symbol_id) {
						if site.imported_name == "default" {
							append_unique_prop(out_props, _Typed_Prop_Entry{
								container_sym = spc.local.symbol_id,
								prop_name     = site.container_prop,
								is_array      = site.container_is_array,
							})
						}
					}
				case ^ast.Import_Namespace_Specifier:
					if site.is_namespace && out_ns_props != nil && spc != nil && spc.local != nil && !syntax.symbol_id_is_none(spc.local.symbol_id) {
						append_unique_ns_prop(out_ns_props, _Typed_NS_Prop_Entry{
							ns_sym    = spc.local.symbol_id,
							type_name = site.imported_name,
							prop_name = site.container_prop,
							is_array  = site.container_is_array,
						})
					}
				}
			}
		}
	}
}

// Discover exported React components (direct + compound sub-components), exported typed functions,
// and exported container interfaces/type-aliases in `task` referencing the target interface.
// Called from `rename.odin` during BFS discovery.
@(private = "package", require_results)
_rename_discover_iface_exports :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	task: ^_Rename_File_Task,
	canonical: ^_Rename_Canonical_Sym,
	src_text: string,
) -> _Rename_Iface_Exports {
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)
	salloc := arena.allocator(scratch)
	out_alloc := arena.allocator(out_arena)

	progs := make([dynamic]^ast.Program, 0, 2, salloc)
	sf: source.Source_File
	_ = _parse_js_programs_for_file(scratch, task, src_text, &sf, &progs)
	if len(progs) == 0 {
		return {}
	}

	react_comps := make([dynamic]_Rename_Exported_React_Comp, 0, 4, out_alloc)
	typed_fns := make([dynamic]_Rename_Exported_Typed_Fn, 0, 4, out_alloc)
	container_out := make([dynamic]_Rename_Exported_Container_Prop, 0, 4, out_alloc)

	for prog in progs {
		sem_res := semantic.analyze(scratch, prog, nil, semantic.Semantic_Options{skip_syntax_checks = true})
		sem := &sem_res.semantic

		iface_syms := make(map[syntax.Symbol_Id]struct{}, 8, salloc)
		container_ns_targets := make([dynamic]_Rename_NS_Target, 0, 4, salloc)
		all_ifaces := make([dynamic]^ast.Ts_Interface_Declaration, 0, 8, salloc)
		all_classes := make([dynamic]^ast.Class_Node, 0, 8, salloc)
		_collect_all_ifaces_and_classes_in_program(prog, &all_ifaces, &all_classes, salloc)

		if task.is_def_file {
			target_iface: ^ast.Ts_Interface_Declaration
			best_sz := max(u32)
			for iface in all_ifaces {
				if iface != nil && iface.span.start <= canonical.byte_start && canonical.byte_end <= iface.span.end {
					sz := iface.span.end - iface.span.start
					if sz < best_sz {
						best_sz = sz
						target_iface = iface
					}
				}
			}
			if target_iface != nil && target_iface.name != nil && !syntax.symbol_id_is_none(target_iface.name.symbol_id) {
				iface_syms[target_iface.name.symbol_id] = {}
			}
		}

		_collect_imported_container_syms(prog, task.import_sites[:], &iface_syms, &container_ns_targets)

		// Expand merged & sub-interfaces (`extends`).
		changed := true
		for changed {
			changed = false
			for iface in all_ifaces {
				if iface == nil || iface.name == nil || syntax.symbol_id_is_none(iface.name.symbol_id) {
					continue
				}
				if _, exists := iface_syms[iface.name.symbol_id]; exists {
					continue
				}
				for h in iface.extends {
					if h != nil && _expr_resolves_to_sym_set(h.expression, sem, &iface_syms, container_ns_targets[:]) {
						iface_syms[iface.name.symbol_id] = {}
						changed = true
						break
					}
				}
			}
		}

		if len(iface_syms) == 0 && len(container_ns_targets) == 0 {
			continue
		}

		comp_syms := make(map[syntax.Symbol_Id]struct{}, 8, salloc)
		comp_ns_targets := make([dynamic]_Rename_NS_Target, 0, 4, salloc)
		_collect_react_props_components_in_program(
			prog, sem, &iface_syms, container_ns_targets[:],
			&comp_syms, &comp_ns_targets, nil, nil, nil, salloc,
		)
		_collect_exported_react_comps(
			out_arena, prog, sem, &iface_syms, container_ns_targets[:],
			&comp_syms, comp_ns_targets[:], nil, &react_comps, salloc,
		)

		// Collect local container interface/type-alias props and typed functions, then extract exported ones.
		cprops := make([dynamic]_Typed_Prop_Entry, 0, 8, salloc)
		fn_params := make([dynamic]_Typed_Fn_Param, 0, 8, salloc)
		_collect_container_type_props(prog, sem, &iface_syms, container_ns_targets[:], &cprops, &fn_params, salloc)
		if len(cprops) > 0 {
			_propagate_local_container_type_props(prog, sem, &cprops, nil, salloc)
		}
		_collect_exported_typed_fns(out_arena, prog, sem, &iface_syms, container_ns_targets[:], fn_params[:], &typed_fns)
		_collect_exported_container_props(out_arena, prog, sem, cprops[:], &container_out)
	}

	return _Rename_Iface_Exports{
		react_comps     = react_comps[:],
		typed_fns       = typed_fns[:],
		container_props = container_out[:],
	}
}

// Discover components (direct + compound sub-components) re-exported
// (e.g. `export const MemoTable = memo(DataTable)`, `export const Tabs = Object.assign(Root, { Trigger })`,
// or `export default DataTable`) from a consumer file that imports an already-discovered React component.
@(private = "package", require_results)
_rename_discover_reexported_react_components :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	task: ^_Rename_File_Task,
	import_sites: []_Rename_Import_Site,
	src_text: string,
) -> []_Rename_Exported_React_Comp {
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)
	salloc := arena.allocator(scratch)
	out_alloc := arena.allocator(out_arena)

	progs := make([dynamic]^ast.Program, 0, 2, salloc)
	sf: source.Source_File
	_ = _parse_js_programs_for_file(scratch, task, src_text, &sf, &progs)
	if len(progs) == 0 {
		return nil
	}

	result := make([dynamic]_Rename_Exported_React_Comp, 0, 4, out_alloc)
	for prog in progs {
		sem_res := semantic.analyze(scratch, prog, nil, semantic.Semantic_Options{skip_syntax_checks = true})
		sem := &sem_res.semantic

		comp_syms := make(map[syntax.Symbol_Id]struct{}, 8, salloc)
		comp_ns_targets := make([dynamic]_Rename_NS_Target, 0, 4, salloc)
		comp_deep_ns_targets := make([dynamic]_Rename_Compound_NS_Target, 0, 4, salloc)
		_collect_imported_react_component_syms(prog, import_sites, &comp_syms, &comp_ns_targets, &comp_deep_ns_targets)
		if len(comp_syms) == 0 && len(comp_ns_targets) == 0 && len(comp_deep_ns_targets) == 0 {
			continue
		}

		empty_props := make(map[syntax.Symbol_Id]struct{}, 2, salloc)
		_collect_react_props_components_in_program(
			prog, sem, &empty_props, nil,
			&comp_syms, &comp_ns_targets, comp_deep_ns_targets[:], nil, nil, salloc,
		)
		_collect_exported_react_comps(
			out_arena, prog, sem, &empty_props, nil,
			&comp_syms, comp_ns_targets[:], comp_deep_ns_targets[:], &result, salloc,
		)
	}
	return result[:]
}

// Discover sub-interfaces / type aliases re-exported from a consumer file that imports a container type.
@(private = "package", require_results)
_rename_discover_reexported_container_props :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	task: ^_Rename_File_Task,
	import_sites: []_Rename_Import_Site,
	src_text: string,
) -> []_Rename_Exported_Container_Prop {
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)
	salloc := arena.allocator(scratch)
	out_alloc := arena.allocator(out_arena)

	progs := make([dynamic]^ast.Program, 0, 2, salloc)
	sf: source.Source_File
	_ = _parse_js_programs_for_file(scratch, task, src_text, &sf, &progs)
	if len(progs) == 0 {
		return nil
	}

	result := make([dynamic]_Rename_Exported_Container_Prop, 0, 4, out_alloc)
	for prog in progs {
		sem_res := semantic.analyze(scratch, prog, nil, semantic.Semantic_Options{skip_syntax_checks = true})
		sem := &sem_res.semantic

		cprops := make([dynamic]_Typed_Prop_Entry, 0, 8, salloc)
		cns_props := make([dynamic]_Typed_NS_Prop_Entry, 0, 4, salloc)
		_collect_imported_container_props(prog, import_sites, &cprops, &cns_props)
		if len(cprops) == 0 && len(cns_props) == 0 {
			continue
		}
		_propagate_local_container_type_props(prog, sem, &cprops, cns_props[:], salloc)
		_collect_exported_container_props(out_arena, prog, sem, cprops[:], &result)
	}
	return result[:]
}

@(private = "file")
_collect_react_props_components_in_program :: proc(
	prog: ^ast.Program,
	sem: ^semantic.Semantic,
	props_type_syms: ^map[syntax.Symbol_Id]struct{},
	props_ns_targets: []_Rename_NS_Target,
	out_comp_syms: ^map[syntax.Symbol_Id]struct{},
	comp_ns_targets: ^[dynamic]_Rename_NS_Target,
	comp_deep_ns_targets: []_Rename_Compound_NS_Target,
	out_fc_callbacks: ^[dynamic]ast.Ast_Node,
	out_class_comps: ^[dynamic]^ast.Class_Node,
	alloc: mem.Allocator,
) {
	if prog == nil || sem == nil {
		return
	}

	// Step 1: Expand `props_type_syms` with local `type Alias = DataTableProps & ...` aliases.
	if len(props_type_syms) > 0 || len(props_ns_targets) > 0 {
		Alias_Ctx :: struct {
			sem:              ^semantic.Semantic,
			props_type_syms:  ^map[syntax.Symbol_Id]struct{},
			props_ns_targets: []_Rename_NS_Target,
			changed:          bool,
		}
		actx := Alias_Ctx{
			sem              = sem,
			props_type_syms  = props_type_syms,
			props_ns_targets = props_ns_targets,
		}
		awctx: ast.Walk_Ctx
		ast.walk_ctx_init(&awctx, alloc, &actx)
		av := ast.Visitor{
			kind_filter = {.Ts_Type_Alias_Declaration},
			enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
				s := (^Alias_Ctx)(ctx.user_data)
				ta, ok := node.(^ast.Ts_Type_Alias_Declaration)
				if !ok || ta == nil || ta.name == nil || syntax.symbol_id_is_none(ta.name.symbol_id) {
					return .Continue
				}
				if _, exists := s.props_type_syms[ta.name.symbol_id]; exists {
					return .Continue
				}
				if _ts_type_matches_sym_set(ta.type_annotation, s.sem, s.props_type_syms, s.props_ns_targets) {
					s.props_type_syms[ta.name.symbol_id] = {}
					s.changed = true
				}
				return .Continue
			},
		}
		for _ in 0 ..< 4 {
			actx.changed = false
			ast.walk_program(prog, &av, &awctx)
			if !actx.changed {
				break
			}
		}
		ast.walk_ctx_destroy(&awctx)
	}

	// Step 2: Fixed-point discovery of function, arrow, React.FC, forwardRef, memo, Object.assign,
	// compound sub-components (`Tabs.Trigger`), aliases, default exports, and class components!
	Comp_Ctx :: struct {
		sem:                  ^semantic.Semantic,
		props_type_syms:      ^map[syntax.Symbol_Id]struct{},
		props_ns_targets:     []_Rename_NS_Target,
		comp_syms:            ^map[syntax.Symbol_Id]struct{},
		comp_ns_targets:      ^[dynamic]_Rename_NS_Target,
		comp_deep_ns_targets: []_Rename_Compound_NS_Target,
		fc_callbacks:         ^[dynamic]ast.Ast_Node,
		class_comps:          ^[dynamic]^ast.Class_Node,
		seen_fc:              map[rawptr]struct{},
		seen_cls:             map[rawptr]struct{},
		alloc:                mem.Allocator,
		changed:              bool,
	}
	cctx := Comp_Ctx{
		sem                  = sem,
		props_type_syms      = props_type_syms,
		props_ns_targets     = props_ns_targets,
		comp_syms            = out_comp_syms,
		comp_ns_targets      = comp_ns_targets,
		comp_deep_ns_targets = comp_deep_ns_targets,
		fc_callbacks         = out_fc_callbacks,
		class_comps          = out_class_comps,
		seen_fc              = make(map[rawptr]struct{}, 8, alloc),
		seen_cls             = make(map[rawptr]struct{}, 4, alloc),
		alloc                = alloc,
	}
	cwctx: ast.Walk_Ctx
	ast.walk_ctx_init(&cwctx, alloc, &cctx)
	defer ast.walk_ctx_destroy(&cwctx)

	cv := ast.Visitor{
		kind_filter = {.Function_Node, .Class_Node, .Variable_Declarator, .Export_Default_Declaration},
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			s := (^Comp_Ctx)(ctx.user_data)
			ns_slice := s.comp_ns_targets[:] if s.comp_ns_targets != nil else nil
			#partial switch n in node {
			case ^ast.Function_Node:
				if n == nil || n.name == nil || syntax.symbol_id_is_none(n.name.symbol_id) {
					return .Continue
				}
				if _, exists := s.comp_syms[n.name.symbol_id]; exists {
					return .Continue
				}
				if _fn_params_match_props(n.params, s.sem, s.props_type_syms, s.props_ns_targets) {
					s.comp_syms[n.name.symbol_id] = {}
					s.changed = true
				}
			case ^ast.Class_Node:
				if n == nil || n.super_class == nil || n.super_type_arguments == nil || len(n.super_type_arguments.params) == 0 {
					return .Continue
				}
				if !_is_react_component_super(n.super_class) {
					return .Continue
				}
				if !_ts_type_matches_sym_set(n.super_type_arguments.params[0], s.sem, s.props_type_syms, s.props_ns_targets) {
					return .Continue
				}
				if s.class_comps != nil {
					if _, seen := s.seen_cls[rawptr(n)]; !seen {
						s.seen_cls[rawptr(n)] = {}
						_, _ = append(s.class_comps, n)
					}
				}
				if n.name != nil && !syntax.symbol_id_is_none(n.name.symbol_id) {
					if _, exists := s.comp_syms[n.name.symbol_id]; !exists {
						s.comp_syms[n.name.symbol_id] = {}
						s.changed = true
					}
				}
			case ^ast.Export_Default_Declaration:
				if n == nil {
					return .Continue
				}
				if expr, ok := n.declaration.(ast.Expr); ok {
					_ = _expr_is_react_comp_for_props(
						expr, s.sem, s.props_type_syms, s.props_ns_targets,
						s.comp_syms, ns_slice, s.comp_deep_ns_targets, s.fc_callbacks, &s.seen_fc,
					)
					// Also inspect compound sub-components in `export default Object.assign(Root, { Trigger: forwardRef<..., Props>(...) })`.
					objs_buf: [4]^ast.Object_Expr
					objs := _collect_declarator_compound_objects(expr, objs_buf[:], s.alloc)
					for obj in objs {
						for item in obj.properties {
							if _, val_expr, m_ok := _compound_obj_item_member_expr(item); m_ok {
								_ = _expr_is_react_comp_for_props(
									val_expr, s.sem, s.props_type_syms, s.props_ns_targets,
									s.comp_syms, ns_slice, s.comp_deep_ns_targets, s.fc_callbacks, &s.seen_fc,
								)
							}
						}
					}
				}
			case ^ast.Variable_Declarator:
				if n == nil {
					return .Continue
				}
				#partial switch b in n.binding {
				case ^ast.Binding_Ident:
					if b == nil || syntax.symbol_id_is_none(b.symbol_id) {
						return .Continue
					}
					if _, exists := s.comp_syms[b.symbol_id]; !exists {
						if _ts_fc_type_matches_props(n.type_annotation, s.sem, s.props_type_syms, s.props_ns_targets) {
							s.comp_syms[b.symbol_id] = {}
							s.changed = true
							_record_fc_callback_expr(n.init, s.fc_callbacks, &s.seen_fc)
						} else if _expr_is_react_comp_for_props(
							n.init, s.sem, s.props_type_syms, s.props_ns_targets,
							s.comp_syms, ns_slice, s.comp_deep_ns_targets, s.fc_callbacks, &s.seen_fc,
						) {
							s.comp_syms[b.symbol_id] = {}
							s.changed = true
						}
					}

					// Compound sub-component discovery & local compound aliases (`const Tabs = Object.assign(..., { Trigger })`,
					// `const Tabs = { Trigger: TabsTrigger }`, `const T = Tabs`, `const T = UI.Tabs`).
					if s.comp_ns_targets != nil && n.init != nil {
						objs_buf: [4]^ast.Object_Expr
						objs := _collect_declarator_compound_objects(n.init, objs_buf[:], s.alloc)
						for obj in objs {
							for item in obj.properties {
								kname, val_expr, m_ok := _compound_obj_item_member_expr(item)
								if !m_ok {
									continue
								}
								if _expr_is_react_comp_for_props(
									val_expr, s.sem, s.props_type_syms, s.props_ns_targets,
									s.comp_syms, s.comp_ns_targets[:], s.comp_deep_ns_targets, s.fc_callbacks, &s.seen_fc,
								) {
									if _append_unique_ns_target(s.comp_ns_targets, _Rename_NS_Target{
										sym_id      = b.symbol_id,
										member_name = kname,
									}) {
										s.changed = true
									}
								}
							}
						}

						u_init := _unwrap_simple_expr(n.init)
						#partial switch e in u_init {
						case ^ast.Ident_Ref:
							if e != nil && !syntax.reference_id_is_none(e.reference_id) {
								init_sid := semantic.scoping_reference_symbol(&s.sem.scoping, e.reference_id)
								if !syntax.symbol_id_is_none(init_sid) {
									n_before := len(s.comp_ns_targets)
									for i in 0 ..< n_before {
										entry := s.comp_ns_targets[i]
										if entry.sym_id == init_sid {
											if _append_unique_ns_target(s.comp_ns_targets, _Rename_NS_Target{
												sym_id      = b.symbol_id,
												member_name = entry.member_name,
											}) {
												s.changed = true
											}
										}
									}
								}
							}
						case ^ast.Static_Member_Expr:
							if e != nil && len(s.comp_deep_ns_targets) > 0 {
								if obj_id, is_id := _unwrap_simple_expr(e.object).(^ast.Ident_Ref); is_id && obj_id != nil && !syntax.reference_id_is_none(obj_id.reference_id) {
									ns_sid := semantic.scoping_reference_symbol(&s.sem.scoping, obj_id.reference_id)
									if !syntax.symbol_id_is_none(ns_sid) {
										for dns in s.comp_deep_ns_targets {
											if dns.ns_sym_id == ns_sid && dns.export_name == e.property.name {
												if _append_unique_ns_target(s.comp_ns_targets, _Rename_NS_Target{
													sym_id      = b.symbol_id,
													member_name = dns.member_name,
												}) {
													s.changed = true
												}
											}
										}
									}
								}
							}
						}
					}

				case ^ast.Object_Pattern:
					// Destructuring a compound component: `const { Trigger } = Tabs` or `const { Trigger: Btn } = UI.Tabs`.
					if b == nil || n.init == nil {
						return .Continue
					}
					u_init := _unwrap_simple_expr(n.init)
					for &prop in b.properties {
						if prop.computed {
							continue
						}
						key_id, is_id := ast.binding_property_key(&prop).(^ast.Ident_Name)
						if !is_id || key_id == nil || len(key_id.name) == 0 {
							continue
						}
						pbi := _param_binding_ident(prop.value)
						if pbi == nil || syntax.symbol_id_is_none(pbi.symbol_id) {
							continue
						}
						if _, exists := s.comp_syms[pbi.symbol_id]; exists {
							continue
						}
						matched := false
						#partial switch e in u_init {
						case ^ast.Ident_Ref:
							if e != nil && len(ns_slice) > 0 {
								matched = _ident_matches_ns_list(e, key_id.name, s.sem, ns_slice)
							}
						case ^ast.Static_Member_Expr:
							if e != nil && len(s.comp_deep_ns_targets) > 0 {
								if obj_id, ok_id := _unwrap_simple_expr(e.object).(^ast.Ident_Ref); ok_id && obj_id != nil {
									matched = _ident_matches_deep_ns_list(obj_id, e.property.name, key_id.name, s.sem, s.comp_deep_ns_targets)
								}
							}
						}
						if matched {
							s.comp_syms[pbi.symbol_id] = {}
							s.changed = true
						}
					}
				}
			}
			return .Continue
		},
	}

	for _ in 0 ..< 4 {
		cctx.changed = false
		ast.walk_program(prog, &cv, &cwctx)
		if !cctx.changed {
			break
		}
	}
}

@(private = "file", require_results)
_compound_obj_item_member_expr :: proc "contextless" (
	item: ast.Object_Property_Kind,
) -> (
	key_name: string,
	val_expr: ast.Expr,
	ok: bool,
) {
	#partial switch prop in item {
	case ^ast.Object_Property:
		if prop == nil || (.Computed in prop.flags) || prop.value == nil {
			return "", nil, false
		}
		if id, is_id := ast.object_property_key(prop).(^ast.Ident_Name); is_id && id != nil && len(id.name) > 0 {
			return id.name, prop.value, true
		}
	case ^ast.Object_Method_Property:
		if prop == nil || (.Computed in prop.flags) || prop.value == nil {
			return "", nil, false
		}
		if id, is_id := prop.key.(^ast.Ident_Name); is_id && id != nil && len(id.name) > 0 {
			return id.name, prop.value, true
		}
	}
	return "", nil, false
}

@(private = "file", require_results)
_ident_matches_deep_ns_list :: proc "contextless" (
	id: ^ast.Ident_Ref,
	export_name: string,
	member_name: string,
	sem: ^semantic.Semantic,
	deep_targets: []_Rename_Compound_NS_Target,
) -> bool {
	if id == nil || sem == nil || len(deep_targets) == 0 || syntax.reference_id_is_none(id.reference_id) {
		return false
	}
	sid := semantic.scoping_reference_symbol(&sem.scoping, id.reference_id)
	if syntax.symbol_id_is_none(sid) {
		return false
	}
	for dt in deep_targets {
		if dt.ns_sym_id == sid && dt.export_name == export_name && dt.member_name == member_name {
			return true
		}
	}
	return false
}

@(private = "file")
_record_fc_callback_expr :: proc(
	expr: ast.Expr,
	fc_callbacks: ^[dynamic]ast.Ast_Node,
	seen: ^map[rawptr]struct{},
) {
	if fc_callbacks == nil || expr == nil {
		return
	}
	u := _unwrap_expr_with_ts_casts(expr)
	#partial switch e in u {
	case ^ast.Arrow_Function_Expr:
		if e != nil {
			if _, ok := seen[rawptr(e)]; !ok {
				seen[rawptr(e)] = {}
				_, _ = append(fc_callbacks, e)
			}
		}
	case ^ast.Function_Node:
		if e != nil {
			if _, ok := seen[rawptr(e)]; !ok {
				seen[rawptr(e)] = {}
				_, _ = append(fc_callbacks, e)
			}
		}
	}
}

@(private = "file", require_results)
_fn_params_match_props :: proc "contextless" (
	params: ^ast.Formal_Parameters,
	sem: ^semantic.Semantic,
	props_type_syms: ^map[syntax.Symbol_Id]struct{},
	props_ns_targets: []_Rename_NS_Target,
) -> bool {
	if params == nil || len(params.items) == 0 {
		return false
	}
	return _ts_type_matches_sym_set(params.items[0].type_annotation, sem, props_type_syms, props_ns_targets)
}

@(private = "file", require_results)
_is_react_component_super :: proc "contextless" (expr: ast.Expr) -> bool {
	u := _unwrap_expr_with_ts_casts(expr)
	#partial switch e in u {
	case ^ast.Ident_Ref:
		return e != nil && (e.name == "Component" || e.name == "PureComponent")
	case ^ast.Static_Member_Expr:
		return e != nil && (e.property.name == "Component" || e.property.name == "PureComponent")
	}
	return false
}

@(private = "file", require_results)
_ts_type_ref_wrapper_name :: proc "contextless" (tt: ^ast.Ts_Type_Reference) -> string {
	if tt == nil {
		return ""
	}
	if tt.qualified != nil {
		if tt.qualified.right != nil {
			return tt.qualified.right.name
		}
		return ""
	}
	return tt.ident.name
}

@(private = "file", require_results)
_ts_fc_type_matches_props :: proc "contextless" (
	t: ast.Ts_Type,
	sem: ^semantic.Semantic,
	props_type_syms: ^map[syntax.Symbol_Id]struct{},
	props_ns_targets: []_Rename_NS_Target,
	depth: int = 0,
) -> bool {
	if t == nil || depth > 6 {
		return false
	}
	#partial switch tt in t {
	case ^ast.Ts_Parenthesized_Type:
		return tt != nil && _ts_fc_type_matches_props(tt.type_annotation, sem, props_type_syms, props_ns_targets, depth + 1)
	case ^ast.Ts_Type_Reference:
		if tt == nil || tt.type_arguments == nil || len(tt.type_arguments.params) == 0 {
			return false
		}
		wname := _ts_type_ref_wrapper_name(tt)
		switch wname {
		case "FC", "FunctionComponent", "VFC", "VoidFunctionComponent", "ComponentType",
		     "ExoticComponent", "NamedExoticComponent", "ForwardRefExoticComponent":
			return _ts_type_matches_sym_set(tt.type_arguments.params[0], sem, props_type_syms, props_ns_targets)
		case "MemoExoticComponent":
			return _ts_fc_type_matches_props(tt.type_arguments.params[0], sem, props_type_syms, props_ns_targets, depth + 1)
		}
	}
	return false
}

@(private = "file", require_results)
_react_hoc_callee_name :: proc "contextless" (callee: ast.Expr) -> string {
	u := _unwrap_expr_with_ts_casts(callee)
	#partial switch e in u {
	case ^ast.Ident_Ref:
		return e.name if e != nil else ""
	case ^ast.Static_Member_Expr:
		if e != nil {
			return e.property.name
		}
	}
	return ""
}

@(private = "file", require_results)
_expr_is_react_comp_for_props :: proc(
	expr: ast.Expr,
	sem: ^semantic.Semantic,
	props_type_syms: ^map[syntax.Symbol_Id]struct{},
	props_ns_targets: []_Rename_NS_Target,
	comp_syms: ^map[syntax.Symbol_Id]struct{},
	comp_ns_targets: []_Rename_NS_Target,
	comp_deep_ns_targets: []_Rename_Compound_NS_Target,
	fc_callbacks: ^[dynamic]ast.Ast_Node,
	seen_fc: ^map[rawptr]struct{},
	depth: int = 0,
) -> bool {
	if expr == nil || depth > 8 {
		return false
	}
	u := _unwrap_simple_expr(expr)
	#partial switch e in u {
	case ^ast.Ts_As_Expr:
		if e == nil {
			return false
		}
		if _ts_fc_type_matches_props(e.type_annotation, sem, props_type_syms, props_ns_targets) {
			_record_fc_callback_expr(e.expression, fc_callbacks, seen_fc)
			return true
		}
		return _expr_is_react_comp_for_props(e.expression, sem, props_type_syms, props_ns_targets, comp_syms, comp_ns_targets, comp_deep_ns_targets, fc_callbacks, seen_fc, depth + 1)
	case ^ast.Ts_Satisfies_Expr:
		if e == nil {
			return false
		}
		if _ts_fc_type_matches_props(e.type_annotation, sem, props_type_syms, props_ns_targets) {
			_record_fc_callback_expr(e.expression, fc_callbacks, seen_fc)
			return true
		}
		return _expr_is_react_comp_for_props(e.expression, sem, props_type_syms, props_ns_targets, comp_syms, comp_ns_targets, comp_deep_ns_targets, fc_callbacks, seen_fc, depth + 1)
	case ^ast.Ts_Type_Assertion:
		if e == nil {
			return false
		}
		if _ts_fc_type_matches_props(e.type_annotation, sem, props_type_syms, props_ns_targets) {
			_record_fc_callback_expr(e.expression, fc_callbacks, seen_fc)
			return true
		}
		return _expr_is_react_comp_for_props(e.expression, sem, props_type_syms, props_ns_targets, comp_syms, comp_ns_targets, comp_deep_ns_targets, fc_callbacks, seen_fc, depth + 1)
	case ^ast.Ident_Ref:
		return _ident_ref_resolves_to_sym_set(e, sem, comp_syms)
	case ^ast.Static_Member_Expr:
		if e != nil {
			u_obj := _unwrap_simple_expr(e.object)
			#partial switch obj in u_obj {
			case ^ast.Ident_Ref:
				if obj != nil && len(comp_ns_targets) > 0 {
					return _ident_matches_ns_list(obj, e.property.name, sem, comp_ns_targets)
				}
			case ^ast.Static_Member_Expr:
				if obj != nil && len(comp_deep_ns_targets) > 0 {
					if ns_id, ok := _unwrap_simple_expr(obj.object).(^ast.Ident_Ref); ok && ns_id != nil {
						return _ident_matches_deep_ns_list(ns_id, obj.property.name, e.property.name, sem, comp_deep_ns_targets)
					}
				}
			}
		}
	case ^ast.Function_Node:
		return e != nil && _fn_params_match_props(e.params, sem, props_type_syms, props_ns_targets)
	case ^ast.Arrow_Function_Expr:
		return e != nil && _fn_params_match_props(e.params, sem, props_type_syms, props_ns_targets)
	case ^ast.Call_Expr:
		if e == nil || len(e.arguments) == 0 {
			return false
		}
		if _is_object_assign_callee(e.callee) {
			if arg0, ok := ast.argument_as_expr(e.arguments[0]); ok {
				return _expr_is_react_comp_for_props(arg0, sem, props_type_syms, props_ns_targets, comp_syms, comp_ns_targets, comp_deep_ns_targets, fc_callbacks, seen_fc, depth + 1)
			}
			return false
		}
		hoc := _react_hoc_callee_name(e.callee)
		switch hoc {
		case "memo":
			if e.type_arguments != nil && len(e.type_arguments.params) >= 1 &&
			   _ts_type_matches_sym_set(e.type_arguments.params[0], sem, props_type_syms, props_ns_targets) {
				if arg0, ok := ast.argument_as_expr(e.arguments[0]); ok {
					_record_fc_callback_expr(arg0, fc_callbacks, seen_fc)
				}
				return true
			}
			if arg0, ok := ast.argument_as_expr(e.arguments[0]); ok {
				return _expr_is_react_comp_for_props(arg0, sem, props_type_syms, props_ns_targets, comp_syms, comp_ns_targets, comp_deep_ns_targets, fc_callbacks, seen_fc, depth + 1)
			}
		case "forwardRef":
			if e.type_arguments != nil && len(e.type_arguments.params) >= 2 &&
			   _ts_type_matches_sym_set(e.type_arguments.params[1], sem, props_type_syms, props_ns_targets) {
				if arg0, ok := ast.argument_as_expr(e.arguments[0]); ok {
					_record_fc_callback_expr(arg0, fc_callbacks, seen_fc)
				}
				return true
			}
			if arg0, ok := ast.argument_as_expr(e.arguments[0]); ok {
				return _expr_is_react_comp_for_props(arg0, sem, props_type_syms, props_ns_targets, comp_syms, comp_ns_targets, comp_deep_ns_targets, fc_callbacks, seen_fc, depth + 1)
			}
		}
	}
	return false
}

@(private = "file")
_append_unique_export_comp :: proc(
	out_arena: ^arena.Arena,
	list: ^[dynamic]_Rename_Exported_React_Comp,
	export_name: string,
	compound_member: string,
) {
	if len(export_name) == 0 {
		return
	}
	for ex in list {
		if ex.export_name == export_name && ex.compound_member == compound_member {
			return
		}
	}
	en, err1 := arena.alloc_string(out_arena, export_name)
	if err1 != nil {
		return
	}
	cm := ""
	if len(compound_member) > 0 {
		if c, err2 := arena.alloc_string(out_arena, compound_member); err2 == nil {
			cm = c
		}
	}
	_, _ = append(list, _Rename_Exported_React_Comp{
		export_name     = en,
		compound_member = cm,
	})
}

@(private = "file")
_collect_exported_react_comps :: proc(
	out_arena: ^arena.Arena,
	prog: ^ast.Program,
	sem: ^semantic.Semantic,
	props_type_syms: ^map[syntax.Symbol_Id]struct{},
	props_ns_targets: []_Rename_NS_Target,
	comp_syms: ^map[syntax.Symbol_Id]struct{},
	comp_ns_targets: []_Rename_NS_Target,
	comp_deep_ns_targets: []_Rename_Compound_NS_Target,
	out_comps: ^[dynamic]_Rename_Exported_React_Comp,
	salloc: mem.Allocator,
) {
	if prog == nil {
		return
	}
	emit_for_sym :: proc(
		out_arena: ^arena.Arena,
		sid: syntax.Symbol_Id,
		exp_name: string,
		comp_syms: ^map[syntax.Symbol_Id]struct{},
		comp_ns_targets: []_Rename_NS_Target,
		out_comps: ^[dynamic]_Rename_Exported_React_Comp,
	) {
		if syntax.symbol_id_is_none(sid) || len(exp_name) == 0 {
			return
		}
		if _, ok := comp_syms[sid]; ok {
			_append_unique_export_comp(out_arena, out_comps, exp_name, "")
		}
		for ns in comp_ns_targets {
			if ns.sym_id == sid {
				_append_unique_export_comp(out_arena, out_comps, exp_name, ns.member_name)
			}
		}
	}

	for stmt in prog.body {
		#partial switch s in stmt {
		case ^ast.Export_Declaration:
			if s == nil {
				continue
			}
			#partial switch d in s.declaration {
			case ^ast.Function_Node:
				if d != nil && d.name != nil {
					emit_for_sym(out_arena, d.name.symbol_id, d.name.name, comp_syms, comp_ns_targets, out_comps)
				}
			case ^ast.Class_Node:
				if d != nil && d.name != nil {
					emit_for_sym(out_arena, d.name.symbol_id, d.name.name, comp_syms, comp_ns_targets, out_comps)
				}
			case ^ast.Variable_Declaration:
				if d != nil {
					for &vd in d.declarations {
						if bi, ok := vd.binding.(^ast.Binding_Ident); ok && bi != nil {
							emit_for_sym(out_arena, bi.symbol_id, bi.name, comp_syms, comp_ns_targets, out_comps)
						}
					}
				}
			}
		case ^ast.Export_Default_Declaration:
			if s == nil {
				continue
			}
			is_def_comp := false
			#partial switch d in s.declaration {
			case ^ast.Function_Node:
				if d != nil {
					if d.name != nil && !syntax.symbol_id_is_none(d.name.symbol_id) {
						_, is_def_comp = comp_syms[d.name.symbol_id]
					}
					if !is_def_comp {
						is_def_comp = _fn_params_match_props(d.params, sem, props_type_syms, props_ns_targets)
					}
				}
			case ^ast.Class_Node:
				if d != nil {
					if d.name != nil && !syntax.symbol_id_is_none(d.name.symbol_id) {
						_, is_def_comp = comp_syms[d.name.symbol_id]
					}
					if !is_def_comp && d.super_class != nil && d.super_type_arguments != nil && len(d.super_type_arguments.params) > 0 {
						is_def_comp = _is_react_component_super(d.super_class) &&
							_ts_type_matches_sym_set(d.super_type_arguments.params[0], sem, props_type_syms, props_ns_targets)
					}
				}
			case ast.Expr:
				is_def_comp = _expr_is_react_comp_for_props(
					d, sem, props_type_syms, props_ns_targets,
					comp_syms, comp_ns_targets, comp_deep_ns_targets, nil, nil,
				)
				u := _unwrap_simple_expr(d)
				#partial switch e in u {
				case ^ast.Ident_Ref:
					if e != nil && !syntax.reference_id_is_none(e.reference_id) {
						sid := semantic.scoping_reference_symbol(&sem.scoping, e.reference_id)
						for ns in comp_ns_targets {
							if ns.sym_id == sid {
								_append_unique_export_comp(out_arena, out_comps, "default", ns.member_name)
							}
						}
					}
				case ^ast.Static_Member_Expr:
					if e != nil && len(comp_deep_ns_targets) > 0 {
						if obj_id, ok_id := _unwrap_simple_expr(e.object).(^ast.Ident_Ref); ok_id && obj_id != nil && !syntax.reference_id_is_none(obj_id.reference_id) {
							ns_sid := semantic.scoping_reference_symbol(&sem.scoping, obj_id.reference_id)
							for dns in comp_deep_ns_targets {
								if dns.ns_sym_id == ns_sid && dns.export_name == e.property.name {
									_append_unique_export_comp(out_arena, out_comps, "default", dns.member_name)
								}
							}
						}
					}
				}
				objs_buf: [4]^ast.Object_Expr
				objs := _collect_declarator_compound_objects(d, objs_buf[:], salloc)
				for obj in objs {
					for item in obj.properties {
						kname, val_expr, m_ok := _compound_obj_item_member_expr(item)
						if m_ok && _expr_is_react_comp_for_props(
							val_expr, sem, props_type_syms, props_ns_targets,
							comp_syms, comp_ns_targets, comp_deep_ns_targets, nil, nil,
						) {
							_append_unique_export_comp(out_arena, out_comps, "default", kname)
						}
					}
				}
			}
			if is_def_comp {
				_append_unique_export_comp(out_arena, out_comps, "default", "")
			}
		case ^ast.Export_Named_Declaration:
			if s == nil {
				continue
			}
			for spc in s.specifiers {
				if spc == nil {
					continue
				}
				if id, ok := spc.local.(^ast.Ident_Ref); ok && id != nil && !syntax.reference_id_is_none(id.reference_id) {
					sid := semantic.scoping_reference_symbol(&sem.scoping, id.reference_id)
					emit_for_sym(out_arena, sid, _module_export_name_str(spc.exported), comp_syms, comp_ns_targets, out_comps)
				}
			}
		}
	}
}

@(private = "file")
_collect_exported_typed_fns :: proc(
	out_arena: ^arena.Arena,
	prog: ^ast.Program,
	sem: ^semantic.Semantic,
	props_type_syms: ^map[syntax.Symbol_Id]struct{},
	props_ns_targets: []_Rename_NS_Target,
	fn_params: []_Typed_Fn_Param,
	out_fns: ^[dynamic]_Rename_Exported_Typed_Fn,
) {
	if prog == nil {
		return
	}
	append_unique_fn :: proc(
		out_arena: ^arena.Arena,
		list: ^[dynamic]_Rename_Exported_Typed_Fn,
		export_name: string,
		param_idx: int,
		is_array: bool,
	) {
		if len(export_name) == 0 {
			return
		}
		for ex in list {
			if ex.export_name == export_name && ex.param_idx == param_idx && ex.is_array == is_array {
				return
			}
		}
		if en, err := arena.alloc_string(out_arena, export_name); err == nil {
			_, _ = append(list, _Rename_Exported_Typed_Fn{
				export_name = en,
				param_idx   = param_idx,
				is_array    = is_array,
			})
		}
	}
	emit_for_sym :: proc(
		out_arena: ^arena.Arena,
		sid: syntax.Symbol_Id,
		exp_name: string,
		fn_params: []_Typed_Fn_Param,
		out_fns: ^[dynamic]_Rename_Exported_Typed_Fn,
	) {
		if syntax.symbol_id_is_none(sid) || len(exp_name) == 0 {
			return
		}
		for fp in fn_params {
			if fp.fn_sym == sid {
				append_unique_fn(out_arena, out_fns, exp_name, fp.param_idx, fp.is_array)
			}
		}
	}
	emit_from_params :: proc(
		out_arena: ^arena.Arena,
		exp_name: string,
		params: ^ast.Formal_Parameters,
		sem: ^semantic.Semantic,
		props_type_syms: ^map[syntax.Symbol_Id]struct{},
		props_ns_targets: []_Rename_NS_Target,
		out_fns: ^[dynamic]_Rename_Exported_Typed_Fn,
	) {
		if params == nil {
			return
		}
		for &p, idx in params.items {
			if p.type_annotation == nil {
				continue
			}
			if _ts_type_matches_sym_set(p.type_annotation, sem, props_type_syms, props_ns_targets) {
				append_unique_fn(out_arena, out_fns, exp_name, idx, false)
			} else if _ts_array_type_matches_sym_set(p.type_annotation, sem, props_type_syms, props_ns_targets) {
				append_unique_fn(out_arena, out_fns, exp_name, idx, true)
			}
		}
	}

	for stmt in prog.body {
		#partial switch s in stmt {
		case ^ast.Export_Declaration:
			if s == nil {
				continue
			}
			#partial switch d in s.declaration {
			case ^ast.Function_Node:
				if d != nil && d.name != nil {
					emit_for_sym(out_arena, d.name.symbol_id, d.name.name, fn_params, out_fns)
				}
			case ^ast.Variable_Declaration:
				if d != nil {
					for &vd in d.declarations {
						if bi, ok := vd.binding.(^ast.Binding_Ident); ok && bi != nil {
							emit_for_sym(out_arena, bi.symbol_id, bi.name, fn_params, out_fns)
						}
					}
				}
			}
		case ^ast.Export_Default_Declaration:
			if s == nil {
				continue
			}
			#partial switch d in s.declaration {
			case ^ast.Function_Node:
				if d != nil {
					if d.name != nil && !syntax.symbol_id_is_none(d.name.symbol_id) {
						emit_for_sym(out_arena, d.name.symbol_id, "default", fn_params, out_fns)
					} else {
						emit_from_params(out_arena, "default", d.params, sem, props_type_syms, props_ns_targets, out_fns)
					}
				}
			case ast.Expr:
				u := _unwrap_expr_with_ts_casts(d)
				#partial switch e in u {
				case ^ast.Ident_Ref:
					if e != nil && !syntax.reference_id_is_none(e.reference_id) {
						sid := semantic.scoping_reference_symbol(&sem.scoping, e.reference_id)
						emit_for_sym(out_arena, sid, "default", fn_params, out_fns)
					}
				case ^ast.Arrow_Function_Expr:
					if e != nil {
						emit_from_params(out_arena, "default", e.params, sem, props_type_syms, props_ns_targets, out_fns)
					}
				case ^ast.Function_Node:
					if e != nil {
						emit_from_params(out_arena, "default", e.params, sem, props_type_syms, props_ns_targets, out_fns)
					}
				}
			}
		case ^ast.Export_Named_Declaration:
			if s == nil {
				continue
			}
			for spc in s.specifiers {
				if spc == nil {
					continue
				}
				if id, ok := spc.local.(^ast.Ident_Ref); ok && id != nil && !syntax.reference_id_is_none(id.reference_id) {
					sid := semantic.scoping_reference_symbol(&sem.scoping, id.reference_id)
					emit_for_sym(out_arena, sid, _module_export_name_str(spc.exported), fn_params, out_fns)
				}
			}
		}
	}
}

@(private = "file")
_collect_exported_container_props :: proc(
	out_arena: ^arena.Arena,
	prog: ^ast.Program,
	sem: ^semantic.Semantic,
	cprops: []_Typed_Prop_Entry,
	out_props: ^[dynamic]_Rename_Exported_Container_Prop,
) {
	if prog == nil || len(cprops) == 0 {
		return
	}
	append_unique_cp :: proc(
		out_arena: ^arena.Arena,
		list: ^[dynamic]_Rename_Exported_Container_Prop,
		export_name: string,
		prop_name: string,
		is_array: bool,
	) {
		if len(export_name) == 0 || len(prop_name) == 0 {
			return
		}
		for ex in list {
			if ex.export_name == export_name && ex.prop_name == prop_name && ex.is_array == is_array {
				return
			}
		}
		en, err1 := arena.alloc_string(out_arena, export_name)
		if err1 != nil {
			return
		}
		pn, err2 := arena.alloc_string(out_arena, prop_name)
		if err2 != nil {
			return
		}
		_, _ = append(list, _Rename_Exported_Container_Prop{
			export_name = en,
			prop_name   = pn,
			is_array    = is_array,
		})
	}
	emit_for_sym :: proc(
		out_arena: ^arena.Arena,
		sid: syntax.Symbol_Id,
		exp_name: string,
		cprops: []_Typed_Prop_Entry,
		out_props: ^[dynamic]_Rename_Exported_Container_Prop,
	) {
		if syntax.symbol_id_is_none(sid) || len(exp_name) == 0 {
			return
		}
		for cp in cprops {
			if cp.container_sym == sid {
				append_unique_cp(out_arena, out_props, exp_name, cp.prop_name, cp.is_array)
			}
		}
	}

	for stmt in prog.body {
		#partial switch s in stmt {
		case ^ast.Export_Declaration:
			if s == nil {
				continue
			}
			#partial switch d in s.declaration {
			case ^ast.Ts_Interface_Declaration:
				if d != nil && d.name != nil {
					emit_for_sym(out_arena, d.name.symbol_id, d.name.name, cprops, out_props)
				}
			case ^ast.Ts_Type_Alias_Declaration:
				if d != nil && d.name != nil {
					emit_for_sym(out_arena, d.name.symbol_id, d.name.name, cprops, out_props)
				}
			}
		case ^ast.Export_Default_Declaration:
			if s == nil {
				continue
			}
			if d, ok := s.declaration.(^ast.Ts_Interface_Declaration); ok && d != nil && d.name != nil {
				emit_for_sym(out_arena, d.name.symbol_id, "default", cprops, out_props)
			}
		case ^ast.Export_Named_Declaration:
			if s == nil {
				continue
			}
			for spc in s.specifiers {
				if spc == nil {
					continue
				}
				if id, ok := spc.local.(^ast.Ident_Ref); ok && id != nil {
					exp_name := _module_export_name_str(spc.exported)
					sid := syntax.SYMBOL_ID_NONE
					if !syntax.reference_id_is_none(id.reference_id) {
						sid = semantic.scoping_reference_symbol(&sem.scoping, id.reference_id)
					}
					if !syntax.symbol_id_is_none(sid) {
						emit_for_sym(out_arena, sid, exp_name, cprops, out_props)
					} else if len(id.name) > 0 {
						// Fallback for type-only `export { TableConfig }` / `export type { TableConfig }` when reference_id is unbound.
						for top_st in prog.body {
							#partial switch td in top_st {
							case ^ast.Ts_Interface_Declaration:
								if td != nil && td.name != nil && td.name.name == id.name {
									emit_for_sym(out_arena, td.name.symbol_id, exp_name, cprops, out_props)
								}
							case ^ast.Ts_Type_Alias_Declaration:
								if td != nil && td.name != nil && td.name.name == id.name {
									emit_for_sym(out_arena, td.name.symbol_id, exp_name, cprops, out_props)
								}
							}
						}
					}
				}
			}
		}
	}
}

@(private = "file")
_rename_jsx_component_props_in_program :: proc(
	prog: ^ast.Program,
	sf: ^source.Source_File,
	sem: ^semantic.Semantic,
	comp_syms: ^map[syntax.Symbol_Id]struct{},
	comp_ns_targets: []_Rename_NS_Target,
	comp_deep_ns_targets: []_Rename_Compound_NS_Target,
	old_name: string,
	new_name: string,
	edits: ^[dynamic]_Rename_Raw_Edit,
	alloc: mem.Allocator,
) {
	Ctx :: struct {
		sf:                   ^source.Source_File,
		sem:                  ^semantic.Semantic,
		comp_syms:            ^map[syntax.Symbol_Id]struct{},
		comp_ns_targets:      []_Rename_NS_Target,
		comp_deep_ns_targets: []_Rename_Compound_NS_Target,
		old_name:             string,
		new_name:             string,
		edits:                ^[dynamic]_Rename_Raw_Edit,
	}
	c := Ctx{
		sf                   = sf,
		sem                  = sem,
		comp_syms            = comp_syms,
		comp_ns_targets      = comp_ns_targets,
		comp_deep_ns_targets = comp_deep_ns_targets,
		old_name             = old_name,
		new_name             = new_name,
		edits                = edits,
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &c)
	defer ast.walk_ctx_destroy(&wctx)
	v := ast.Visitor{
		kind_filter = {.Jsx_Element},
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			s := (^Ctx)(ctx.user_data)
			el, ok := node.(^ast.Jsx_Element)
			if !ok || el == nil || len(el.opening_element.attributes) == 0 {
				return .Continue
			}
			matched := false
			#partial switch tag in el.opening_element.name {
			case ^ast.Ident_Ref:
				matched = _ident_ref_resolves_to_sym_set(tag, s.sem, s.comp_syms)
			case ^ast.Jsx_Member_Expression:
				if tag != nil {
					#partial switch obj in tag.object {
					case ^ast.Ident_Ref:
						if obj != nil && len(s.comp_ns_targets) > 0 {
							matched = _ident_matches_ns_list(obj, tag.property.name, s.sem, s.comp_ns_targets)
						}
					case ^ast.Jsx_Member_Expression:
						if obj != nil && len(s.comp_deep_ns_targets) > 0 {
							if ns_id, is_id := obj.object.(^ast.Ident_Ref); is_id && ns_id != nil {
								matched = _ident_matches_deep_ns_list(ns_id, obj.property.name, tag.property.name, s.sem, s.comp_deep_ns_targets)
							}
						}
					}
				}
			}
			if !matched {
				return .Continue
			}
			for &attr in el.opening_element.attributes {
				if attr.kind == .Spread || attr.is_namespaced {
					continue
				}
				if attr.name.ident == s.old_name {
					_emit_span_edit(s.edits, s.sf, ast.jsx_attribute_name_span(attr), s.new_name)
				}
			}
			return .Continue
		},
	}
	ast.walk_program(prog, &v, &wctx)
}

@(private = "file")
_rename_class_component_props_uses :: proc(
	out_arena: ^arena.Arena,
	cls: ^ast.Class_Node,
	sf: ^source.Source_File,
	sem: ^semantic.Semantic,
	old_name: string,
	new_name: string,
	typed_syms: ^map[syntax.Symbol_Id]struct{},
	edits: ^[dynamic]_Rename_Raw_Edit,
	alloc: mem.Allocator,
) {
	if cls == nil || cls.body == nil {
		return
	}
	is_this_props :: proc "contextless" (expr: ast.Expr) -> bool {
		u := _unwrap_simple_expr(expr)
		if mem, ok := u.(^ast.Static_Member_Expr); ok && mem != nil && mem.property.name == "props" {
			return _expr_is_this(mem.object)
		}
		return false
	}
	Ctx :: struct {
		out_arena:  ^arena.Arena,
		sf:         ^source.Source_File,
		sem:        ^semantic.Semantic,
		old_name:   string,
		new_name:   string,
		typed_syms: ^map[syntax.Symbol_Id]struct{},
		edits:      ^[dynamic]_Rename_Raw_Edit,
	}
	c := Ctx{
		out_arena  = out_arena,
		sf         = sf,
		sem        = sem,
		old_name   = old_name,
		new_name   = new_name,
		typed_syms = typed_syms,
		edits      = edits,
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &c)
	defer ast.walk_ctx_destroy(&wctx)
	v := ast.Visitor{
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			s := (^Ctx)(ctx.user_data)
			#partial switch n in node {
			case ^ast.Class_Node:
				return .Skip_Children
			case ^ast.Static_Member_Expr:
				if n != nil && n.property.name == s.old_name && is_this_props(n.object) {
					_emit_span_edit(s.edits, s.sf, n.property.span, s.new_name)
				}
			case ^ast.Variable_Declarator:
				if n != nil && is_this_props(n.init) {
					if bi := _param_binding_ident(n.binding); bi != nil && !syntax.symbol_id_is_none(bi.symbol_id) {
						s.typed_syms[bi.symbol_id] = {}
					} else {
						_rename_object_pattern_prop(s.out_arena, s.sf, n.binding, s.old_name, s.new_name, s.edits)
					}
				}
			}
			return .Continue
		},
	}
	ast.walk_node(cls.body, &v, &wctx)
}

@(private = "file")
_collect_all_classes_in_program :: proc(
	prog: ^ast.Program,
	out: ^[dynamic]^ast.Class_Node,
	alloc: mem.Allocator,
) {
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, out)
	defer ast.walk_ctx_destroy(&wctx)
	v := ast.Visitor{
		kind_filter = {.Class_Node},
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			list := (^[dynamic]^ast.Class_Node)(ctx.user_data)
			if cls, ok := node.(^ast.Class_Node); ok && cls != nil {
				_, _ = append(list, cls)
			}
			return .Continue
		},
	}
	ast.walk_program(prog, &v, &wctx)
}

@(private = "file")
_collect_all_ifaces_and_classes_in_program :: proc(
	prog: ^ast.Program,
	out_ifaces: ^[dynamic]^ast.Ts_Interface_Declaration,
	out_classes: ^[dynamic]^ast.Class_Node,
	alloc: mem.Allocator,
) {
	Pair :: struct {
		ifaces:  ^[dynamic]^ast.Ts_Interface_Declaration,
		classes: ^[dynamic]^ast.Class_Node,
	}
	p := Pair{ifaces = out_ifaces, classes = out_classes}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &p)
	defer ast.walk_ctx_destroy(&wctx)
	v := ast.Visitor{
		kind_filter = {.Ts_Interface_Declaration, .Class_Node},
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			pr := (^Pair)(ctx.user_data)
			#partial switch n in node {
			case ^ast.Ts_Interface_Declaration:
				if n != nil {
					_, _ = append(pr.ifaces, n)
				}
			case ^ast.Class_Node:
				if n != nil {
					_, _ = append(pr.classes, n)
				}
			}
			return .Continue
		},
	}
	ast.walk_program(prog, &v, &wctx)
}

@(private = "file", require_results)
_unwrap_simple_expr :: proc "contextless" (expr: ast.Expr) -> ast.Expr {
	cur := expr
	for _ in 0 ..< 16 {
		#partial switch e in cur {
		case ^ast.Paren_Expr:
			if e == nil {
				return nil
			}
			cur = e.expression
		case ^ast.Ts_Non_Null_Expr:
			if e == nil {
				return nil
			}
			cur = e.expression
		case ^ast.Chain_Expr:
			if e == nil {
				return nil
			}
			switch ce in e.expression {
			case ^ast.Call_Expr:
				cur = ce
			case ^ast.Ts_Non_Null_Expr:
				cur = ce
			case ^ast.Computed_Member_Expr:
				cur = ce
			case ^ast.Static_Member_Expr:
				cur = ce
			case ^ast.Private_Field_Expr:
				cur = ce
			case:
				return cur
			}
		case:
			return cur
		}
	}
	return cur
}

@(private = "file", require_results)
_ident_matches_ns_list :: proc "contextless" (
	id: ^ast.Ident_Ref,
	member_name: string,
	sem: ^semantic.Semantic,
	ns_targets: []_Rename_NS_Target,
) -> bool {
	if id == nil || sem == nil || len(ns_targets) == 0 || syntax.reference_id_is_none(id.reference_id) {
		return false
	}
	sid := semantic.scoping_reference_symbol(&sem.scoping, id.reference_id)
	if syntax.symbol_id_is_none(sid) {
		return false
	}
	for ns in ns_targets {
		if ns.sym_id == sid && ns.member_name == member_name {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_ident_ref_resolves_to_sym_set :: proc "contextless" (
	id: ^ast.Ident_Ref,
	sem: ^semantic.Semantic,
	syms: ^map[syntax.Symbol_Id]struct{},
) -> bool {
	if id == nil || sem == nil || syms == nil || len(syms) == 0 || syntax.reference_id_is_none(id.reference_id) {
		return false
	}
	sid := semantic.scoping_reference_symbol(&sem.scoping, id.reference_id)
	if syntax.symbol_id_is_none(sid) {
		return false
	}
	_, ok := syms[sid]
	return ok
}

@(private = "file", require_results)
_expr_resolves_to_sym_set :: proc "contextless" (
	expr: ast.Expr,
	sem: ^semantic.Semantic,
	syms: ^map[syntax.Symbol_Id]struct{},
	ns_targets: []_Rename_NS_Target = nil,
) -> bool {
	u := _unwrap_simple_expr(expr)
	#partial switch e in u {
	case ^ast.Ident_Ref:
		return _ident_ref_resolves_to_sym_set(e, sem, syms)
	case ^ast.Static_Member_Expr:
		if e != nil && len(ns_targets) > 0 {
			if obj_id, ok := _unwrap_simple_expr(e.object).(^ast.Ident_Ref); ok && obj_id != nil {
				return _ident_matches_ns_list(obj_id, e.property.name, sem, ns_targets)
			}
		}
	}
	return false
}

@(private = "file", require_results)
_ts_type_name_resolves_to_sym_set :: proc "contextless" (
	tn: ast.Ts_Type_Name,
	sem: ^semantic.Semantic,
	syms: ^map[syntax.Symbol_Id]struct{},
	ns_targets: []_Rename_NS_Target = nil,
) -> bool {
	#partial switch n in tn {
	case ^ast.Ident_Ref:
		return _ident_ref_resolves_to_sym_set(n, sem, syms)
	case ^ast.Ts_Qualified_Name:
		if n != nil && n.right != nil && len(ns_targets) > 0 {
			if left_id, ok := n.left.(^ast.Ident_Ref); ok && left_id != nil {
				return _ident_matches_ns_list(left_id, n.right.name, sem, ns_targets)
			}
		}
	}
	return false
}

@(private = "file", require_results)
_ts_type_matches_sym_set :: proc "contextless" (
	t: ast.Ts_Type,
	sem: ^semantic.Semantic,
	syms: ^map[syntax.Symbol_Id]struct{},
	ns_targets: []_Rename_NS_Target = nil,
	depth: int = 0,
) -> bool {
	if t == nil || sem == nil || ((syms == nil || len(syms) == 0) && len(ns_targets) == 0) || depth > 8 {
		return false
	}
	#partial switch tt in t {
	case ^ast.Ts_Type_Reference:
		if tt != nil {
			if _ts_type_name_resolves_to_sym_set(ast.ts_type_ref_name(tt), sem, syms, ns_targets) {
				return true
			}
			// Transparent props/object utility wrappers (`Readonly<T>`, `Partial<T>`, `Required<T>`, `PropsWithChildren<T>`, `PropsWithoutRef<T>`).
			if tt.type_arguments != nil && len(tt.type_arguments.params) >= 1 {
				switch _ts_type_ref_wrapper_name(tt) {
				case "Readonly", "Partial", "Required", "PropsWithChildren", "PropsWithoutRef":
					return _ts_type_matches_sym_set(tt.type_arguments.params[0], sem, syms, ns_targets, depth + 1)
				}
			}
		}
	case ^ast.Ts_Parenthesized_Type:
		if tt != nil {
			return _ts_type_matches_sym_set(tt.type_annotation, sem, syms, ns_targets, depth + 1)
		}
	case ^ast.Ts_Intersection_Type:
		if tt != nil {
			for sub in tt.types {
				if _ts_type_matches_sym_set(sub, sem, syms, ns_targets, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Union_Type:
		// Accept nullable unions like `BaseCalc | null | undefined` (ONLY if every non-nullish branch matches!).
		if tt != nil && len(tt.types) > 0 {
			has_target := false
			for sub in tt.types {
				#partial switch st in sub {
				case ^ast.Ts_Null_Keyword, ^ast.Ts_Undefined_Keyword:
					continue
				case:
					if _ts_type_matches_sym_set(sub, sem, syms, ns_targets, depth + 1) {
						has_target = true
					} else {
						return false
					}
				}
			}
			return has_target
		}
	}
	return false
}

@(private = "file", require_results)
_ts_array_type_matches_sym_set :: proc "contextless" (
	t: ast.Ts_Type,
	sem: ^semantic.Semantic,
	syms: ^map[syntax.Symbol_Id]struct{},
	ns_targets: []_Rename_NS_Target = nil,
	depth: int = 0,
) -> bool {
	if t == nil || sem == nil || ((syms == nil || len(syms) == 0) && len(ns_targets) == 0) || depth > 8 {
		return false
	}
	#partial switch tt in t {
	case ^ast.Ts_Array_Type:
		return tt != nil && _ts_type_matches_sym_set(tt.element_type, sem, syms, ns_targets, depth + 1)
	case ^ast.Ts_Type_Operator:
		if tt != nil && tt.op == .Readonly {
			return _ts_array_type_matches_sym_set(tt.type_annotation, sem, syms, ns_targets, depth + 1)
		}
	case ^ast.Ts_Type_Reference:
		if tt != nil && tt.qualified == nil && (tt.ident.name == "Array" || tt.ident.name == "ReadonlyArray") &&
		   tt.type_arguments != nil && len(tt.type_arguments.params) == 1 {
			return _ts_type_matches_sym_set(tt.type_arguments.params[0], sem, syms, ns_targets, depth + 1)
		}
	case ^ast.Ts_Parenthesized_Type:
		return tt != nil && _ts_array_type_matches_sym_set(tt.type_annotation, sem, syms, ns_targets, depth + 1)
	case ^ast.Ts_Union_Type:
		if tt != nil && len(tt.types) > 0 {
			has_target := false
			for sub in tt.types {
				#partial switch st in sub {
				case ^ast.Ts_Null_Keyword, ^ast.Ts_Undefined_Keyword:
					continue
				case:
					if _ts_array_type_matches_sym_set(sub, sem, syms, ns_targets, depth + 1) {
						has_target = true
					} else {
						return false
					}
				}
			}
			return has_target
		}
	}
	return false
}

@(private = "file")
_Typed_Prop_Entry :: struct {
	container_sym: syntax.Symbol_Id,
	prop_name:     string,
	is_array:      bool,
}

@(private = "file")
_Typed_NS_Prop_Entry :: struct {
	ns_sym:    syntax.Symbol_Id,
	type_name: string,
	prop_name: string,
	is_array:  bool,
}

@(private = "file")
_Typed_Fn_Param :: struct {
	fn_sym:    syntax.Symbol_Id,
	param_idx: int,
	is_array:  bool,
}

@(private = "file")
_Typed_Fn_NS_Param :: struct {
	ns_sym:      syntax.Symbol_Id,
	member_name: string,
	param_idx:   int,
	is_array:    bool,
}

@(private = "file")
_Typed_Binding_Ctx :: struct {
	sem:                    ^semantic.Semantic,
	type_syms:              ^map[syntax.Symbol_Id]struct{},
	class_syms:             ^map[syntax.Symbol_Id]struct{},
	ns_targets:             []_Rename_NS_Target,
	typed_syms:             ^map[syntax.Symbol_Id]struct{},
	array_typed_syms:       ^map[syntax.Symbol_Id]struct{},
	container_props:        []_Typed_Prop_Entry,
	container_ns_props:     []_Typed_NS_Prop_Entry,
	fn_params:              []_Typed_Fn_Param,
	fn_ns_params:           []_Typed_Fn_NS_Param,
	binding_container_type: ^map[syntax.Symbol_Id]ast.Ts_Type,
}

@(private = "file")
_collect_type_literal_props_for_container :: proc(
	container_sym: syntax.Symbol_Id,
	t: ast.Ts_Type,
	sem: ^semantic.Semantic,
	type_syms: ^map[syntax.Symbol_Id]struct{},
	ns_targets: []_Rename_NS_Target,
	out: ^[dynamic]_Typed_Prop_Entry,
	depth: int = 0,
) {
	if t == nil || depth > 6 {
		return
	}
	#partial switch tt in t {
	case ^ast.Ts_Type_Literal:
		if tt == nil {
			return
		}
		for sig in tt.members {
			if ps, ok := sig.(^ast.Ts_Property_Signature); ok && ps != nil && !ps.computed {
				if id, is_id := ast.ts_property_signature_key(ps).(^ast.Ident_Name); is_id && id != nil && len(id.name) > 0 {
					if _ts_type_matches_sym_set(ps.type_annotation, sem, type_syms, ns_targets) {
						_, _ = append(out, _Typed_Prop_Entry{container_sym = container_sym, prop_name = id.name, is_array = false})
					} else if _ts_array_type_matches_sym_set(ps.type_annotation, sem, type_syms, ns_targets) {
						_, _ = append(out, _Typed_Prop_Entry{container_sym = container_sym, prop_name = id.name, is_array = true})
					}
				}
			}
		}
	case ^ast.Ts_Parenthesized_Type:
		if tt != nil {
			_collect_type_literal_props_for_container(container_sym, tt.type_annotation, sem, type_syms, ns_targets, out, depth + 1)
		}
	case ^ast.Ts_Intersection_Type:
		if tt != nil {
			for sub in tt.types {
				_collect_type_literal_props_for_container(container_sym, sub, sem, type_syms, ns_targets, out, depth + 1)
			}
		}
	case ^ast.Ts_Type_Reference:
		if tt != nil && tt.type_arguments != nil && len(tt.type_arguments.params) >= 1 {
			switch _ts_type_ref_wrapper_name(tt) {
			case "Readonly", "Partial", "Required", "PropsWithChildren", "PropsWithoutRef":
				_collect_type_literal_props_for_container(container_sym, tt.type_arguments.params[0], sem, type_syms, ns_targets, out, depth + 1)
			}
		}
	}
}

@(private = "file")
_collect_container_type_props :: proc(
	prog: ^ast.Program,
	sem: ^semantic.Semantic,
	type_syms: ^map[syntax.Symbol_Id]struct{},
	ns_targets: []_Rename_NS_Target,
	out: ^[dynamic]_Typed_Prop_Entry,
	out_fn_params: ^[dynamic]_Typed_Fn_Param,
	alloc: mem.Allocator,
) {
	record_fn_params :: proc(
		fn_sym: syntax.Symbol_Id,
		params: ^ast.Formal_Parameters,
		sem: ^semantic.Semantic,
		type_syms: ^map[syntax.Symbol_Id]struct{},
		ns_targets: []_Rename_NS_Target,
		out_fn: ^[dynamic]_Typed_Fn_Param,
	) {
		if out_fn == nil || params == nil || syntax.symbol_id_is_none(fn_sym) {
			return
		}
		for &p, idx in params.items {
			if p.type_annotation == nil {
				continue
			}
			if _ts_type_matches_sym_set(p.type_annotation, sem, type_syms, ns_targets) {
				_, _ = append(out_fn, _Typed_Fn_Param{fn_sym = fn_sym, param_idx = idx, is_array = false})
			} else if _ts_array_type_matches_sym_set(p.type_annotation, sem, type_syms, ns_targets) {
				_, _ = append(out_fn, _Typed_Fn_Param{fn_sym = fn_sym, param_idx = idx, is_array = true})
			}
		}
	}

	Ctx :: struct {
		sem:        ^semantic.Semantic,
		type_syms:  ^map[syntax.Symbol_Id]struct{},
		ns_targets: []_Rename_NS_Target,
		out:        ^[dynamic]_Typed_Prop_Entry,
		out_fn:     ^[dynamic]_Typed_Fn_Param,
	}
	c := Ctx{sem = sem, type_syms = type_syms, ns_targets = ns_targets, out = out, out_fn = out_fn_params}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &c)
	defer ast.walk_ctx_destroy(&wctx)
	v := ast.Visitor{
		kind_filter = {.Ts_Interface_Declaration, .Ts_Type_Alias_Declaration, .Function_Node, .Variable_Declarator},
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			s := (^Ctx)(ctx.user_data)
			#partial switch n in node {
			case ^ast.Ts_Interface_Declaration:
				if n == nil || n.name == nil || syntax.symbol_id_is_none(n.name.symbol_id) || n.body == nil {
					return .Continue
				}
				for sig in n.body.body {
					if ps, ok := sig.(^ast.Ts_Property_Signature); ok && ps != nil && !ps.computed {
						if id, is_id := ast.ts_property_signature_key(ps).(^ast.Ident_Name); is_id && id != nil && len(id.name) > 0 {
							if _ts_type_matches_sym_set(ps.type_annotation, s.sem, s.type_syms, s.ns_targets) {
								_, _ = append(s.out, _Typed_Prop_Entry{container_sym = n.name.symbol_id, prop_name = id.name, is_array = false})
							} else if _ts_array_type_matches_sym_set(ps.type_annotation, s.sem, s.type_syms, s.ns_targets) {
								_, _ = append(s.out, _Typed_Prop_Entry{container_sym = n.name.symbol_id, prop_name = id.name, is_array = true})
							}
						}
					}
				}
			case ^ast.Ts_Type_Alias_Declaration:
				if n == nil || n.name == nil || syntax.symbol_id_is_none(n.name.symbol_id) {
					return .Continue
				}
				_collect_type_literal_props_for_container(n.name.symbol_id, n.type_annotation, s.sem, s.type_syms, s.ns_targets, s.out)
			case ^ast.Function_Node:
				if n != nil && n.name != nil && s.out_fn != nil {
					record_fn_params(n.name.symbol_id, n.params, s.sem, s.type_syms, s.ns_targets, s.out_fn)
				}
			case ^ast.Variable_Declarator:
				if n != nil && n.init != nil && s.out_fn != nil {
					if bi, ok := n.binding.(^ast.Binding_Ident); ok && bi != nil && !syntax.symbol_id_is_none(bi.symbol_id) {
						#partial switch fn in _unwrap_expr_with_ts_casts(n.init) {
						case ^ast.Arrow_Function_Expr:
							if fn != nil {
								record_fn_params(bi.symbol_id, fn.params, s.sem, s.type_syms, s.ns_targets, s.out_fn)
							}
						case ^ast.Function_Node:
							if fn != nil {
								record_fn_params(bi.symbol_id, fn.params, s.sem, s.type_syms, s.ns_targets, s.out_fn)
							}
						}
					}
				}
			}
			return .Continue
		},
	}
	ast.walk_program(prog, &v, &wctx)
}

@(private = "file")
_propagate_local_container_type_props :: proc(
	prog: ^ast.Program,
	sem: ^semantic.Semantic,
	props: ^[dynamic]_Typed_Prop_Entry,
	ns_props: []_Typed_NS_Prop_Entry,
	alloc: mem.Allocator,
) {
	if prog == nil || sem == nil || props == nil || (len(props) == 0 && len(ns_props) == 0) {
		return
	}
	append_unique :: proc(list: ^[dynamic]_Typed_Prop_Entry, item: _Typed_Prop_Entry) -> bool {
		for ex in list {
			if ex.container_sym == item.container_sym && ex.prop_name == item.prop_name && ex.is_array == item.is_array {
				return false
			}
		}
		_, _ = append(list, item)
		return true
	}
	copy_from_type :: proc(
		target_sym: syntax.Symbol_Id,
		t: ast.Ts_Type,
		sem: ^semantic.Semantic,
		props: ^[dynamic]_Typed_Prop_Entry,
		ns_props: []_Typed_NS_Prop_Entry,
		changed: ^bool,
		depth: int = 0,
	) {
		if t == nil || depth > 6 {
			return
		}
		#partial switch tt in t {
		case ^ast.Ts_Parenthesized_Type:
			if tt != nil {
				copy_from_type(target_sym, tt.type_annotation, sem, props, ns_props, changed, depth + 1)
			}
		case ^ast.Ts_Intersection_Type:
			if tt != nil {
				for sub in tt.types {
					copy_from_type(target_sym, sub, sem, props, ns_props, changed, depth + 1)
				}
			}
		case ^ast.Ts_Type_Reference:
			if tt == nil {
				return
			}
			if tt.type_arguments != nil && len(tt.type_arguments.params) >= 1 {
				switch _ts_type_ref_wrapper_name(tt) {
				case "Readonly", "Partial", "Required", "PropsWithChildren", "PropsWithoutRef":
					copy_from_type(target_sym, tt.type_arguments.params[0], sem, props, ns_props, changed, depth + 1)
					return
				}
			}
			if tt.qualified == nil && !syntax.reference_id_is_none(tt.ident.reference_id) {
				sid := semantic.scoping_reference_symbol(&sem.scoping, tt.ident.reference_id)
				if !syntax.symbol_id_is_none(sid) {
					n_before := len(props)
					for i in 0 ..< n_before {
						e := props[i]
						if e.container_sym == sid {
							if append_unique(props, _Typed_Prop_Entry{
								container_sym = target_sym,
								prop_name     = e.prop_name,
								is_array      = e.is_array,
							}) {
								changed^ = true
							}
						}
					}
				}
			} else if tt.qualified != nil && tt.qualified.right != nil && len(ns_props) > 0 {
				if left_id, ok := tt.qualified.left.(^ast.Ident_Ref); ok && left_id != nil && !syntax.reference_id_is_none(left_id.reference_id) {
					ns_sid := semantic.scoping_reference_symbol(&sem.scoping, left_id.reference_id)
					if !syntax.symbol_id_is_none(ns_sid) {
						for np in ns_props {
							if np.ns_sym == ns_sid && np.type_name == tt.qualified.right.name {
								if append_unique(props, _Typed_Prop_Entry{
									container_sym = target_sym,
									prop_name     = np.prop_name,
									is_array      = np.is_array,
								}) {
									changed^ = true
								}
							}
						}
					}
				}
			}
		}
	}

	Ctx :: struct {
		sem:      ^semantic.Semantic,
		props:    ^[dynamic]_Typed_Prop_Entry,
		ns_props: []_Typed_NS_Prop_Entry,
		changed:  bool,
	}
	c := Ctx{sem = sem, props = props, ns_props = ns_props}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &c)
	defer ast.walk_ctx_destroy(&wctx)
	v := ast.Visitor{
		kind_filter = {.Ts_Interface_Declaration, .Ts_Type_Alias_Declaration},
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			s := (^Ctx)(ctx.user_data)
			#partial switch n in node {
			case ^ast.Ts_Interface_Declaration:
				if n == nil || n.name == nil || syntax.symbol_id_is_none(n.name.symbol_id) {
					return .Continue
				}
				for h in n.extends {
					if h == nil {
						continue
					}
					u := _unwrap_simple_expr(h.expression)
					#partial switch e in u {
					case ^ast.Ident_Ref:
						if e != nil && !syntax.reference_id_is_none(e.reference_id) {
							sid := semantic.scoping_reference_symbol(&s.sem.scoping, e.reference_id)
							if !syntax.symbol_id_is_none(sid) {
								n_before := len(s.props)
								for i in 0 ..< n_before {
									ep := s.props[i]
									if ep.container_sym == sid {
										if append_unique(s.props, _Typed_Prop_Entry{
											container_sym = n.name.symbol_id,
											prop_name     = ep.prop_name,
											is_array      = ep.is_array,
										}) {
											s.changed = true
										}
									}
								}
							}
						}
					case ^ast.Static_Member_Expr:
						if e != nil && len(s.ns_props) > 0 {
							if obj_id, ok := _unwrap_simple_expr(e.object).(^ast.Ident_Ref); ok && obj_id != nil && !syntax.reference_id_is_none(obj_id.reference_id) {
								ns_sid := semantic.scoping_reference_symbol(&s.sem.scoping, obj_id.reference_id)
								if !syntax.symbol_id_is_none(ns_sid) {
									for np in s.ns_props {
										if np.ns_sym == ns_sid && np.type_name == e.property.name {
											if append_unique(s.props, _Typed_Prop_Entry{
												container_sym = n.name.symbol_id,
												prop_name     = np.prop_name,
												is_array      = np.is_array,
											}) {
												s.changed = true
											}
										}
									}
								}
							}
						}
					}
				}
			case ^ast.Ts_Type_Alias_Declaration:
				if n != nil && n.name != nil && !syntax.symbol_id_is_none(n.name.symbol_id) {
					copy_from_type(n.name.symbol_id, n.type_annotation, s.sem, s.props, s.ns_props, &s.changed)
				}
			}
			return .Continue
		},
	}
	for _ in 0 ..< 4 {
		c.changed = false
		ast.walk_program(prog, &v, &wctx)
		if !c.changed {
			break
		}
	}
}

@(private = "file", require_results)
_ts_object_type_prop_kind :: proc "contextless" (
	t: ast.Ts_Type,
	prop_name: string,
	tctx: ^_Typed_Binding_Ctx,
	depth: int = 0,
) -> (
	matched: bool,
	is_array: bool,
) {
	if t == nil || len(prop_name) == 0 || depth > 6 {
		return false, false
	}
	#partial switch tt in t {
	case ^ast.Ts_Type_Literal:
		if tt == nil {
			return false, false
		}
		for sig in tt.members {
			if ps, ok := sig.(^ast.Ts_Property_Signature); ok && ps != nil && !ps.computed {
				if id, is_id := ast.ts_property_signature_key(ps).(^ast.Ident_Name); is_id && id != nil && id.name == prop_name {
					if _ts_type_matches_sym_set(ps.type_annotation, tctx.sem, tctx.type_syms, tctx.ns_targets) {
						return true, false
					}
					if _ts_array_type_matches_sym_set(ps.type_annotation, tctx.sem, tctx.type_syms, tctx.ns_targets) {
						return true, true
					}
				}
			}
		}
	case ^ast.Ts_Type_Reference:
		if tt == nil {
			return false, false
		}
		if tt.type_arguments != nil && len(tt.type_arguments.params) >= 1 {
			switch _ts_type_ref_wrapper_name(tt) {
			case "Readonly", "Partial", "Required", "PropsWithChildren", "PropsWithoutRef":
				return _ts_object_type_prop_kind(tt.type_arguments.params[0], prop_name, tctx, depth + 1)
			}
		}
		if tt.qualified == nil && !syntax.reference_id_is_none(tt.ident.reference_id) {
			sid := semantic.scoping_reference_symbol(&tctx.sem.scoping, tt.ident.reference_id)
			if !syntax.symbol_id_is_none(sid) {
				for entry in tctx.container_props {
					if entry.container_sym == sid && entry.prop_name == prop_name {
						return true, entry.is_array
					}
				}
			}
		} else if tt.qualified != nil && tt.qualified.right != nil && len(tctx.container_ns_props) > 0 {
			if left_id, ok := tt.qualified.left.(^ast.Ident_Ref); ok && left_id != nil && !syntax.reference_id_is_none(left_id.reference_id) {
				ns_sid := semantic.scoping_reference_symbol(&tctx.sem.scoping, left_id.reference_id)
				if !syntax.symbol_id_is_none(ns_sid) {
					for entry in tctx.container_ns_props {
						if entry.ns_sym == ns_sid && entry.type_name == tt.qualified.right.name && entry.prop_name == prop_name {
							return true, entry.is_array
						}
					}
				}
			}
		}
	case ^ast.Ts_Parenthesized_Type:
		if tt != nil {
			return _ts_object_type_prop_kind(tt.type_annotation, prop_name, tctx, depth + 1)
		}
	case ^ast.Ts_Intersection_Type:
		if tt != nil {
			for sub in tt.types {
				if m, arr := _ts_object_type_prop_kind(sub, prop_name, tctx, depth + 1); m {
					return true, arr
				}
			}
		}
	case ^ast.Ts_Union_Type:
		if tt != nil && len(tt.types) > 0 {
			has_target := false
			target_arr := false
			for sub in tt.types {
				#partial switch st in sub {
				case ^ast.Ts_Null_Keyword, ^ast.Ts_Undefined_Keyword:
					continue
				case:
					m, arr := _ts_object_type_prop_kind(sub, prop_name, tctx, depth + 1)
					if !m {
						return false, false
					}
					if has_target && arr != target_arr {
						return false, false
					}
					has_target = true
					target_arr = arr
				}
			}
			return has_target, target_arr
		}
	}
	return false, false
}

@(private = "file", require_results)
_expr_is_new_of_sym_set :: proc "contextless" (
	expr: ast.Expr,
	sem: ^semantic.Semantic,
	class_syms: ^map[syntax.Symbol_Id]struct{},
) -> bool {
	u := _unwrap_simple_expr(expr)
	if ne, ok := u.(^ast.New_Expr); ok && ne != nil {
		return _expr_resolves_to_sym_set(ne.callee, sem, class_syms)
	}
	return false
}

@(private = "file", require_results)
_expr_is_typed_as_sym_set :: proc "contextless" (
	expr: ast.Expr,
	sem: ^semantic.Semantic,
	type_syms: ^map[syntax.Symbol_Id]struct{},
	ns_targets: []_Rename_NS_Target = nil,
) -> bool {
	u := _unwrap_simple_expr(expr)
	#partial switch e in u {
	case ^ast.Ts_As_Expr:
		return e != nil && _ts_type_matches_sym_set(e.type_annotation, sem, type_syms, ns_targets)
	case ^ast.Ts_Satisfies_Expr:
		return e != nil && _ts_type_matches_sym_set(e.type_annotation, sem, type_syms, ns_targets)
	case ^ast.Ts_Type_Assertion:
		return e != nil && _ts_type_matches_sym_set(e.type_annotation, sem, type_syms, ns_targets)
	}
	return false
}

@(private = "file", require_results)
_expr_is_array_of_target :: proc "contextless" (
	expr: ast.Expr,
	tctx: ^_Typed_Binding_Ctx,
	depth: int = 0,
) -> bool {
	if expr == nil || tctx == nil || depth > 6 {
		return false
	}
	u := _unwrap_simple_expr(expr)
	#partial switch e in u {
	case ^ast.Ident_Ref:
		return _ident_ref_resolves_to_sym_set(e, tctx.sem, tctx.array_typed_syms)
	case ^ast.Ts_As_Expr:
		return e != nil && _ts_array_type_matches_sym_set(e.type_annotation, tctx.sem, tctx.type_syms, tctx.ns_targets)
	case ^ast.Ts_Satisfies_Expr:
		return e != nil && _ts_array_type_matches_sym_set(e.type_annotation, tctx.sem, tctx.type_syms, tctx.ns_targets)
	case ^ast.Ts_Type_Assertion:
		return e != nil && _ts_array_type_matches_sym_set(e.type_annotation, tctx.sem, tctx.type_syms, tctx.ns_targets)
	case ^ast.Static_Member_Expr:
		if e != nil && tctx.binding_container_type != nil {
			if obj_id, ok := _unwrap_simple_expr(e.object).(^ast.Ident_Ref); ok && obj_id != nil && !syntax.reference_id_is_none(obj_id.reference_id) {
				sid := semantic.scoping_reference_symbol(&tctx.sem.scoping, obj_id.reference_id)
				if !syntax.symbol_id_is_none(sid) {
					if ct, has_ct := tctx.binding_container_type[sid]; has_ct {
						matched, is_arr := _ts_object_type_prop_kind(ct, e.property.name, tctx)
						return matched && is_arr
					}
				}
			}
		}
	case ^ast.Call_Expr:
		if e != nil {
			if mem, ok := _unwrap_simple_expr(e.callee).(^ast.Static_Member_Expr); ok && mem != nil {
				switch mem.property.name {
				case "filter", "slice", "concat", "toSorted", "toReversed", "reverse", "sort":
					return _expr_is_array_of_target(mem.object, tctx, depth + 1)
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_expr_is_single_target :: proc "contextless" (
	expr: ast.Expr,
	tctx: ^_Typed_Binding_Ctx,
	depth: int = 0,
) -> bool {
	if expr == nil || tctx == nil || depth > 6 {
		return false
	}
	u := _unwrap_simple_expr(expr)
	#partial switch e in u {
	case ^ast.Ident_Ref:
		return _ident_ref_resolves_to_sym_set(e, tctx.sem, tctx.typed_syms)
	case ^ast.New_Expr:
		return _expr_is_new_of_sym_set(e, tctx.sem, tctx.class_syms)
	case ^ast.Ts_As_Expr, ^ast.Ts_Satisfies_Expr, ^ast.Ts_Type_Assertion:
		return _expr_is_typed_as_sym_set(e, tctx.sem, tctx.type_syms, tctx.ns_targets)
	case ^ast.Computed_Member_Expr:
		return e != nil && _expr_is_array_of_target(e.object, tctx, depth + 1)
	case ^ast.Static_Member_Expr:
		if e != nil && tctx.binding_container_type != nil {
			if obj_id, ok := _unwrap_simple_expr(e.object).(^ast.Ident_Ref); ok && obj_id != nil && !syntax.reference_id_is_none(obj_id.reference_id) {
				sid := semantic.scoping_reference_symbol(&tctx.sem.scoping, obj_id.reference_id)
				if !syntax.symbol_id_is_none(sid) {
					if ct, has_ct := tctx.binding_container_type[sid]; has_ct {
						matched, is_arr := _ts_object_type_prop_kind(ct, e.property.name, tctx)
						return matched && !is_arr
					}
				}
			}
		}
	case ^ast.Call_Expr:
		if e != nil {
			if mem, ok := _unwrap_simple_expr(e.callee).(^ast.Static_Member_Expr); ok && mem != nil {
				switch mem.property.name {
				case "find", "findLast", "at", "pop", "shift":
					return _expr_is_array_of_target(mem.object, tctx, depth + 1)
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_array_callback_elem_param :: proc "contextless" (
	call: ^ast.Call_Expr,
	tctx: ^_Typed_Binding_Ctx,
) -> (
	param: ^ast.Formal_Parameter,
	ok: bool,
) {
	if call == nil || len(call.arguments) == 0 {
		return nil, false
	}
	mem, is_mem := _unwrap_simple_expr(call.callee).(^ast.Static_Member_Expr)
	if !is_mem || mem == nil {
		return nil, false
	}
	param_idx := -1
	switch mem.property.name {
	case "map", "filter", "forEach", "find", "findIndex", "findLast", "findLastIndex", "some", "every", "flatMap":
		param_idx = 0
	case "reduce", "reduceRight":
		param_idx = 1
	case:
		return nil, false
	}
	if !_expr_is_array_of_target(mem.object, tctx) {
		return nil, false
	}
	arg0, a_ok := ast.argument_as_expr(call.arguments[0])
	if !a_ok {
		return nil, false
	}
	cb := _unwrap_expr_with_ts_casts(arg0)
	params: ^ast.Formal_Parameters
	#partial switch fn in cb {
	case ^ast.Arrow_Function_Expr:
		if fn != nil {
			params = fn.params
		}
	case ^ast.Function_Node:
		if fn != nil {
			params = fn.params
		}
	}
	if params == nil || param_idx >= len(params.items) {
		return nil, false
	}
	return &params.items[param_idx], true
}

@(private = "file")
_rename_static_member_accesses_on_sym_set :: proc(
	prog: ^ast.Program,
	sf: ^source.Source_File,
	sem: ^semantic.Semantic,
	class_syms: ^map[syntax.Symbol_Id]struct{},
	old_name: string,
	new_name: string,
	edits: ^[dynamic]_Rename_Raw_Edit,
	alloc: mem.Allocator,
) {
	Ctx :: struct {
		sf:         ^source.Source_File,
		sem:        ^semantic.Semantic,
		class_syms: ^map[syntax.Symbol_Id]struct{},
		old_name:   string,
		new_name:   string,
		edits:      ^[dynamic]_Rename_Raw_Edit,
	}
	c := Ctx{sf = sf, sem = sem, class_syms = class_syms, old_name = old_name, new_name = new_name, edits = edits}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &c)
	defer ast.walk_ctx_destroy(&wctx)
	v := ast.Visitor{
		kind_filter = {.Static_Member_Expr},
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			s := (^Ctx)(ctx.user_data)
			if n, ok := node.(^ast.Static_Member_Expr); ok && n != nil && n.property.name == s.old_name {
				if _expr_resolves_to_sym_set(n.object, s.sem, s.class_syms) {
					_emit_span_edit(s.edits, s.sf, n.property.span, s.new_name)
				}
			}
			return .Continue
		},
	}
	ast.walk_program(prog, &v, &wctx)
}

@(private = "file")
_bind_object_pattern_container_props :: proc(
	pat: ast.Binding_Pattern,
	container_type: ast.Ts_Type,
	tctx: ^_Typed_Binding_Ctx,
	changed: ^bool,
) {
	if container_type == nil {
		return
	}
	cur := pat
	if ap, is_ap := cur.(^ast.Assignment_Pattern); is_ap && ap != nil {
		cur = ap.left
	}
	obj_pat, is_obj := cur.(^ast.Object_Pattern)
	if !is_obj || obj_pat == nil {
		return
	}
	for &prop in obj_pat.properties {
		if prop.computed {
			continue
		}
		key_id, is_id := ast.binding_property_key(&prop).(^ast.Ident_Name)
		if !is_id || key_id == nil || len(key_id.name) == 0 {
			continue
		}
		pbi := _param_binding_ident(prop.value)
		if pbi == nil || syntax.symbol_id_is_none(pbi.symbol_id) {
			continue
		}
		matched, is_arr := _ts_object_type_prop_kind(container_type, key_id.name, tctx)
		if !matched {
			continue
		}
		if is_arr {
			if _, exists := tctx.array_typed_syms[pbi.symbol_id]; !exists {
				tctx.array_typed_syms[pbi.symbol_id] = {}
				changed^ = true
			}
		} else {
			if _, exists := tctx.typed_syms[pbi.symbol_id]; !exists {
				tctx.typed_syms[pbi.symbol_id] = {}
				changed^ = true
			}
		}
	}
}

@(private = "file")
_collect_typed_bindings_for_types :: proc(
	prog: ^ast.Program,
	tctx: ^_Typed_Binding_Ctx,
	alloc: mem.Allocator,
) {
	Ctx :: struct {
		tctx:    ^_Typed_Binding_Ctx,
		changed: bool,
	}
	c := Ctx{tctx = tctx}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &c)
	defer ast.walk_ctx_destroy(&wctx)

	v := ast.Visitor{
		kind_filter = {.Variable_Declarator, .Formal_Parameter, .Call_Expr, .For_Of_Stmt},
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			s := (^Ctx)(ctx.user_data)
			tc := s.tctx
			#partial switch n in node {
			case ^ast.Variable_Declarator:
				if n == nil {
					return .Continue
				}
				#partial switch b in n.binding {
				case ^ast.Binding_Ident:
					if b == nil || syntax.symbol_id_is_none(b.symbol_id) {
						return .Continue
					}
					if n.type_annotation != nil && tc.binding_container_type != nil {
						if _, has := tc.binding_container_type[b.symbol_id]; !has {
							tc.binding_container_type[b.symbol_id] = n.type_annotation
							s.changed = true
						}
					} else if n.init != nil && tc.binding_container_type != nil {
						if _, has := tc.binding_container_type[b.symbol_id]; !has {
							if init_id, ok := _unwrap_simple_expr(n.init).(^ast.Ident_Ref); ok && init_id != nil && !syntax.reference_id_is_none(init_id.reference_id) {
								init_sid := semantic.scoping_reference_symbol(&tc.sem.scoping, init_id.reference_id)
								if !syntax.symbol_id_is_none(init_sid) {
									if ct, has_ct := tc.binding_container_type[init_sid]; has_ct {
										tc.binding_container_type[b.symbol_id] = ct
										s.changed = true
									}
								}
							}
						}
					}
					if _, already := tc.typed_syms[b.symbol_id]; !already {
						if _ts_type_matches_sym_set(n.type_annotation, tc.sem, tc.type_syms, tc.ns_targets) ||
						   _expr_is_single_target(n.init, tc) {
							tc.typed_syms[b.symbol_id] = {}
							s.changed = true
						}
					}
					if _, already := tc.array_typed_syms[b.symbol_id]; !already {
						if _ts_array_type_matches_sym_set(n.type_annotation, tc.sem, tc.type_syms, tc.ns_targets) ||
						   _expr_is_array_of_target(n.init, tc) {
							tc.array_typed_syms[b.symbol_id] = {}
							s.changed = true
						}
					}
				case ^ast.Object_Pattern:
					obj_t := n.type_annotation
					if obj_t == nil && n.init != nil && tc.binding_container_type != nil {
						if init_id, ok := _unwrap_simple_expr(n.init).(^ast.Ident_Ref); ok && init_id != nil && !syntax.reference_id_is_none(init_id.reference_id) {
							sid := semantic.scoping_reference_symbol(&tc.sem.scoping, init_id.reference_id)
							if !syntax.symbol_id_is_none(sid) {
								if ct, has := tc.binding_container_type[sid]; has {
									obj_t = ct
								}
							}
						}
					}
					_bind_object_pattern_container_props(b, obj_t, tc, &s.changed)
				case ^ast.Array_Pattern:
					if b != nil && (_ts_array_type_matches_sym_set(n.type_annotation, tc.sem, tc.type_syms, tc.ns_targets) || _expr_is_array_of_target(n.init, tc)) {
						for elem in b.elements {
							if bp, ok := elem.(ast.Binding_Pattern); ok {
								if ebi := _param_binding_ident(bp); ebi != nil && !syntax.symbol_id_is_none(ebi.symbol_id) {
									if _, exists := tc.typed_syms[ebi.symbol_id]; !exists {
										tc.typed_syms[ebi.symbol_id] = {}
										s.changed = true
									}
								}
							}
						}
					}
				}

			case ^ast.Formal_Parameter:
				if n == nil {
					return .Continue
				}
				if bi := _param_binding_ident(n.pattern); bi != nil && !syntax.symbol_id_is_none(bi.symbol_id) {
					if n.type_annotation != nil && tc.binding_container_type != nil {
						if _, has := tc.binding_container_type[bi.symbol_id]; !has {
							tc.binding_container_type[bi.symbol_id] = n.type_annotation
							s.changed = true
						}
					}
					if _, already := tc.typed_syms[bi.symbol_id]; !already {
						if _ts_type_matches_sym_set(n.type_annotation, tc.sem, tc.type_syms, tc.ns_targets) ||
						   _expr_is_single_target(n.initializer, tc) {
							tc.typed_syms[bi.symbol_id] = {}
							s.changed = true
						}
					}
					if _, already := tc.array_typed_syms[bi.symbol_id]; !already {
						if _ts_array_type_matches_sym_set(n.type_annotation, tc.sem, tc.type_syms, tc.ns_targets) ||
						   _expr_is_array_of_target(n.initializer, tc) {
							tc.array_typed_syms[bi.symbol_id] = {}
							s.changed = true
						}
					}
				} else if n.type_annotation != nil {
					_bind_object_pattern_container_props(n.pattern, n.type_annotation, tc, &s.changed)
				}

			case ^ast.Call_Expr:
				if param, ok := _array_callback_elem_param(n, tc); ok {
					if bi := _param_binding_ident(param.pattern); bi != nil && !syntax.symbol_id_is_none(bi.symbol_id) {
						if _, already := tc.typed_syms[bi.symbol_id]; !already {
							tc.typed_syms[bi.symbol_id] = {}
							s.changed = true
						}
					}
				}

			case ^ast.For_Of_Stmt:
				if n != nil && _expr_is_array_of_target(n.right, tc) {
					switch left in n.left {
					case ^ast.Variable_Declaration:
						if left != nil {
							for &d in left.declarations {
								if bi := _param_binding_ident(d.binding); bi != nil && !syntax.symbol_id_is_none(bi.symbol_id) {
									if _, already := tc.typed_syms[bi.symbol_id]; !already {
										tc.typed_syms[bi.symbol_id] = {}
										s.changed = true
									}
								}
							}
						}
					case ast.Assign_Target:
						if id, ok := left.(^ast.Ident_Ref); ok && id != nil && !syntax.reference_id_is_none(id.reference_id) {
							sid := semantic.scoping_reference_symbol(&tc.sem.scoping, id.reference_id)
							if !syntax.symbol_id_is_none(sid) {
								if _, already := tc.typed_syms[sid]; !already {
									tc.typed_syms[sid] = {}
									s.changed = true
								}
							}
						}
					}
				}
			}
			return .Continue
		},
	}

	// Iterate to fixed point (handles chained aliases, `arr.filter(...).map(...)`, `for..of`, indexed reads).
	for _ in 0 ..< 6 {
		c.changed = false
		ast.walk_program(prog, &v, &wctx)
		if !c.changed {
			break
		}
	}
}

@(private = "file")
_rename_object_expr_prop :: proc(
	out_arena: ^arena.Arena,
	sf: ^source.Source_File,
	expr: ast.Expr,
	old_name: string,
	new_name: string,
	edits: ^[dynamic]_Rename_Raw_Edit,
	depth: int = 0,
) {
	if expr == nil || depth > 4 {
		return
	}
	u := _unwrap_simple_expr(expr)
	if cond, is_cond := u.(^ast.Conditional_Expr); is_cond && cond != nil {
		_rename_object_expr_prop(out_arena, sf, cond.consequent, old_name, new_name, edits, depth + 1)
		_rename_object_expr_prop(out_arena, sf, cond.alternate, old_name, new_name, edits, depth + 1)
		return
	}
	if log_e, is_log := u.(^ast.Logical_Expr); is_log && log_e != nil {
		switch log_e.op {
		case .Coalesce, .Or:
			_rename_object_expr_prop(out_arena, sf, log_e.left, old_name, new_name, edits, depth + 1)
			_rename_object_expr_prop(out_arena, sf, log_e.right, old_name, new_name, edits, depth + 1)
		case .And:
			_rename_object_expr_prop(out_arena, sf, log_e.right, old_name, new_name, edits, depth + 1)
		}
		return
	}
	obj, is_obj := u.(^ast.Object_Expr)
	if !is_obj || obj == nil {
		return
	}
	for item in obj.properties {
		#partial switch prop in item {
		case ^ast.Object_Property:
			if prop == nil || (.Computed in prop.flags) {
				continue
			}
			k := ast.object_property_key(prop)
			id, is_id := k.(^ast.Ident_Name)
			if !is_id || id == nil || id.name != old_name {
				continue
			}
			if .Shorthand in prop.flags {
				// `{ email }` -> `{ newName: email }` so local binding `email` stays intact!
				if expanded, err := _alloc_colon_shorthand_expand(out_arena, new_name, old_name); err == nil {
					_emit_span_edit(edits, sf, id.span, expanded)
				}
			} else {
				_emit_span_edit(edits, sf, id.span, new_name)
			}
		case ^ast.Object_Method_Property:
			if prop == nil || (.Computed in prop.flags) {
				continue
			}
			if id, is_id := prop.key.(^ast.Ident_Name); is_id && id != nil && id.name == old_name {
				_emit_span_edit(edits, sf, id.span, new_name)
			}
		}
	}
}

@(private = "file")
_rename_array_expr_elem_props :: proc(
	out_arena: ^arena.Arena,
	sf: ^source.Source_File,
	expr: ast.Expr,
	old_name: string,
	new_name: string,
	edits: ^[dynamic]_Rename_Raw_Edit,
	depth: int = 0,
) {
	if expr == nil || depth > 4 {
		return
	}
	u := _unwrap_expr_with_ts_casts(expr)
	if cond, is_cond := u.(^ast.Conditional_Expr); is_cond && cond != nil {
		_rename_array_expr_elem_props(out_arena, sf, cond.consequent, old_name, new_name, edits, depth + 1)
		_rename_array_expr_elem_props(out_arena, sf, cond.alternate, old_name, new_name, edits, depth + 1)
		return
	}
	if log_e, is_log := u.(^ast.Logical_Expr); is_log && log_e != nil {
		switch log_e.op {
		case .Coalesce, .Or:
			_rename_array_expr_elem_props(out_arena, sf, log_e.left, old_name, new_name, edits, depth + 1)
			_rename_array_expr_elem_props(out_arena, sf, log_e.right, old_name, new_name, edits, depth + 1)
		case .And:
			_rename_array_expr_elem_props(out_arena, sf, log_e.right, old_name, new_name, edits, depth + 1)
		}
		return
	}
	arr, is_arr := u.(^ast.Array_Expr)
	if !is_arr || arr == nil {
		return
	}
	for elem in arr.elements {
		if elem_expr, ok := ast.array_elem_as_expr(elem); ok {
			_rename_object_expr_prop(out_arena, sf, elem_expr, old_name, new_name, edits)
		}
	}
}

@(private = "file")
_rename_container_object_expr_props :: proc(
	out_arena: ^arena.Arena,
	sf: ^source.Source_File,
	expr: ast.Expr,
	container_type: ast.Ts_Type,
	tctx: ^_Typed_Binding_Ctx,
	old_name: string,
	new_name: string,
	edits: ^[dynamic]_Rename_Raw_Edit,
	depth: int = 0,
) {
	if expr == nil || container_type == nil || tctx == nil || depth > 4 {
		return
	}
	u := _unwrap_simple_expr(expr)
	if cond, is_cond := u.(^ast.Conditional_Expr); is_cond && cond != nil {
		_rename_container_object_expr_props(out_arena, sf, cond.consequent, container_type, tctx, old_name, new_name, edits, depth + 1)
		_rename_container_object_expr_props(out_arena, sf, cond.alternate, container_type, tctx, old_name, new_name, edits, depth + 1)
		return
	}
	if log_e, is_log := u.(^ast.Logical_Expr); is_log && log_e != nil {
		switch log_e.op {
		case .Coalesce, .Or:
			_rename_container_object_expr_props(out_arena, sf, log_e.left, container_type, tctx, old_name, new_name, edits, depth + 1)
			_rename_container_object_expr_props(out_arena, sf, log_e.right, container_type, tctx, old_name, new_name, edits, depth + 1)
		case .And:
			_rename_container_object_expr_props(out_arena, sf, log_e.right, container_type, tctx, old_name, new_name, edits, depth + 1)
		}
		return
	}
	obj, is_obj := u.(^ast.Object_Expr)
	if !is_obj || obj == nil {
		return
	}
	for item in obj.properties {
		if prop, ok := item.(^ast.Object_Property); ok && prop != nil && !(.Computed in prop.flags) && prop.value != nil {
			if id, is_id := ast.object_property_key(prop).(^ast.Ident_Name); is_id && id != nil && len(id.name) > 0 {
				matched, is_arr := _ts_object_type_prop_kind(container_type, id.name, tctx)
				if !matched {
					continue
				}
				if is_arr {
					_rename_array_expr_elem_props(out_arena, sf, prop.value, old_name, new_name, edits)
				} else {
					_rename_object_expr_prop(out_arena, sf, prop.value, old_name, new_name, edits)
				}
			}
		}
	}
}

@(private = "file")
_rename_return_stmts_in_stmt_list :: proc(
	out_arena: ^arena.Arena,
	sf: ^source.Source_File,
	stmts: []ast.Stmt,
	is_ret_single: bool,
	is_ret_array: bool,
	ret_type: ast.Ts_Type,
	tctx: ^_Typed_Binding_Ctx,
	old_name: string,
	new_name: string,
	edits: ^[dynamic]_Rename_Raw_Edit,
) {
	for st in stmts {
		_rename_return_stmts_in_stmt(out_arena, sf, st, is_ret_single, is_ret_array, ret_type, tctx, old_name, new_name, edits)
	}
}

@(private = "file")
_rename_return_stmts_in_stmt :: proc(
	out_arena: ^arena.Arena,
	sf: ^source.Source_File,
	stmt: ast.Stmt,
	is_ret_single: bool,
	is_ret_array: bool,
	ret_type: ast.Ts_Type,
	tctx: ^_Typed_Binding_Ctx,
	old_name: string,
	new_name: string,
	edits: ^[dynamic]_Rename_Raw_Edit,
) {
	if stmt == nil {
		return
	}
	// Walk nested control-flow statements while intentionally stopping at inner function/arrow/class boundaries!
	#partial switch s in stmt {
	case ^ast.Return_Stmt:
		if s != nil && s.argument != nil {
			if is_ret_single {
				_rename_object_expr_prop(out_arena, sf, s.argument, old_name, new_name, edits)
			}
			if is_ret_array {
				_rename_array_expr_elem_props(out_arena, sf, s.argument, old_name, new_name, edits)
			}
			if !is_ret_single && !is_ret_array && ret_type != nil {
				_rename_container_object_expr_props(out_arena, sf, s.argument, ret_type, tctx, old_name, new_name, edits)
			}
		}
	case ^ast.Block_Stmt:
		if s != nil {
			_rename_return_stmts_in_stmt_list(out_arena, sf, s.body, is_ret_single, is_ret_array, ret_type, tctx, old_name, new_name, edits)
		}
	case ^ast.If_Stmt:
		if s != nil {
			_rename_return_stmts_in_stmt(out_arena, sf, s.consequent, is_ret_single, is_ret_array, ret_type, tctx, old_name, new_name, edits)
			_rename_return_stmts_in_stmt(out_arena, sf, s.alternate, is_ret_single, is_ret_array, ret_type, tctx, old_name, new_name, edits)
		}
	case ^ast.Switch_Stmt:
		if s != nil {
			for c in s.cases {
				if c != nil {
					_rename_return_stmts_in_stmt_list(out_arena, sf, c.consequent, is_ret_single, is_ret_array, ret_type, tctx, old_name, new_name, edits)
				}
			}
		}
	case ^ast.Try_Stmt:
		if s != nil {
			if s.block != nil {
				_rename_return_stmts_in_stmt_list(out_arena, sf, s.block.body, is_ret_single, is_ret_array, ret_type, tctx, old_name, new_name, edits)
			}
			if s.handler != nil && s.handler.body != nil {
				_rename_return_stmts_in_stmt_list(out_arena, sf, s.handler.body.body, is_ret_single, is_ret_array, ret_type, tctx, old_name, new_name, edits)
			}
			if s.finalizer != nil {
				_rename_return_stmts_in_stmt_list(out_arena, sf, s.finalizer.body, is_ret_single, is_ret_array, ret_type, tctx, old_name, new_name, edits)
			}
		}
	case ^ast.For_Stmt:
		if s != nil {
			_rename_return_stmts_in_stmt(out_arena, sf, s.body, is_ret_single, is_ret_array, ret_type, tctx, old_name, new_name, edits)
		}
	case ^ast.For_In_Stmt:
		if s != nil {
			_rename_return_stmts_in_stmt(out_arena, sf, s.body, is_ret_single, is_ret_array, ret_type, tctx, old_name, new_name, edits)
		}
	case ^ast.For_Of_Stmt:
		if s != nil {
			_rename_return_stmts_in_stmt(out_arena, sf, s.body, is_ret_single, is_ret_array, ret_type, tctx, old_name, new_name, edits)
		}
	case ^ast.While_Stmt:
		if s != nil {
			_rename_return_stmts_in_stmt(out_arena, sf, s.body, is_ret_single, is_ret_array, ret_type, tctx, old_name, new_name, edits)
		}
	case ^ast.Do_While_Stmt:
		if s != nil {
			_rename_return_stmts_in_stmt(out_arena, sf, s.body, is_ret_single, is_ret_array, ret_type, tctx, old_name, new_name, edits)
		}
	case ^ast.Labeled_Stmt:
		if s != nil {
			_rename_return_stmts_in_stmt(out_arena, sf, s.body, is_ret_single, is_ret_array, ret_type, tctx, old_name, new_name, edits)
		}
	case ^ast.With_Stmt:
		if s != nil {
			_rename_return_stmts_in_stmt(out_arena, sf, s.body, is_ret_single, is_ret_array, ret_type, tctx, old_name, new_name, edits)
		}
	}
}

@(private = "file")
_rename_object_pattern_prop :: proc(
	out_arena: ^arena.Arena,
	sf: ^source.Source_File,
	pat: ast.Binding_Pattern,
	old_name: string,
	new_name: string,
	edits: ^[dynamic]_Rename_Raw_Edit,
) {
	cur := pat
	if ap, is_ap := cur.(^ast.Assignment_Pattern); is_ap && ap != nil {
		cur = ap.left
	}
	obj_pat, is_obj := cur.(^ast.Object_Pattern)
	if !is_obj || obj_pat == nil {
		return
	}
	for &prop in obj_pat.properties {
		if prop.computed {
			continue
		}
		k := ast.binding_property_key(&prop)
		id, is_id := k.(^ast.Ident_Name)
		if !is_id || id == nil || id.name != old_name {
			continue
		}
		if prop.shorthand {
			// `const { email } = u` -> `const { newName: email } = u` (zero local collision risk!).
			if expanded, err := _alloc_colon_shorthand_expand(out_arena, new_name, old_name); err == nil {
				_emit_span_edit(edits, sf, id.span, expanded)
			}
		} else {
			_emit_span_edit(edits, sf, id.span, new_name)
		}
	}
}

@(private = "file")
_rename_typed_instance_uses :: proc(
	out_arena: ^arena.Arena,
	prog: ^ast.Program,
	sf: ^source.Source_File,
	tctx: ^_Typed_Binding_Ctx,
	old_name: string,
	new_name: string,
	rewrite_obj_literals: bool,
	edits: ^[dynamic]_Rename_Raw_Edit,
	alloc: mem.Allocator,
) {
	Ctx :: struct {
		out_arena:            ^arena.Arena,
		sf:                   ^source.Source_File,
		tctx:                 ^_Typed_Binding_Ctx,
		old_name:             string,
		new_name:             string,
		rewrite_obj_literals: bool,
		edits:                ^[dynamic]_Rename_Raw_Edit,
	}
	c := Ctx{
		out_arena            = out_arena,
		sf                   = sf,
		tctx                 = tctx,
		old_name             = old_name,
		new_name             = new_name,
		rewrite_obj_literals = rewrite_obj_literals,
		edits                = edits,
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &c)
	defer ast.walk_ctx_destroy(&wctx)

	v := ast.Visitor{
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			s := (^Ctx)(ctx.user_data)
			tc := s.tctx
			#partial switch n in node {
			case ^ast.Static_Member_Expr:
				if n != nil && n.property.name == s.old_name {
					if _expr_is_single_target(n.object, tc) {
						_emit_span_edit(s.edits, s.sf, n.property.span, s.new_name)
					}
				}

			case ^ast.Variable_Declarator:
				if n != nil {
					is_typed_decl := _ts_type_matches_sym_set(n.type_annotation, tc.sem, tc.type_syms, tc.ns_targets)
					is_array_decl := _ts_array_type_matches_sym_set(n.type_annotation, tc.sem, tc.type_syms, tc.ns_targets)
					if s.rewrite_obj_literals && n.init != nil {
						if is_typed_decl {
							_rename_object_expr_prop(s.out_arena, s.sf, n.init, s.old_name, s.new_name, s.edits)
						} else if is_array_decl {
							_rename_array_expr_elem_props(s.out_arena, s.sf, n.init, s.old_name, s.new_name, s.edits)
						} else if n.type_annotation != nil {
							_rename_container_object_expr_props(s.out_arena, s.sf, n.init, n.type_annotation, tc, s.old_name, s.new_name, s.edits)
						}
					}
					if is_typed_decl || _expr_is_single_target(n.init, tc) {
						_rename_object_pattern_prop(s.out_arena, s.sf, n.binding, s.old_name, s.new_name, s.edits)
					}
					if is_array_decl || _expr_is_array_of_target(n.init, tc) {
						if arr_pat, ok := n.binding.(^ast.Array_Pattern); ok && arr_pat != nil {
							for elem in arr_pat.elements {
								if bp, is_bp := elem.(ast.Binding_Pattern); is_bp {
									_rename_object_pattern_prop(s.out_arena, s.sf, bp, s.old_name, s.new_name, s.edits)
								}
							}
						}
					}
				}

			case ^ast.Formal_Parameter:
				if n != nil {
					if _ts_type_matches_sym_set(n.type_annotation, tc.sem, tc.type_syms, tc.ns_targets) {
						_rename_object_pattern_prop(s.out_arena, s.sf, n.pattern, s.old_name, s.new_name, s.edits)
						if s.rewrite_obj_literals && n.initializer != nil {
							_rename_object_expr_prop(s.out_arena, s.sf, n.initializer, s.old_name, s.new_name, s.edits)
						}
					} else if s.rewrite_obj_literals && n.initializer != nil &&
					          _ts_array_type_matches_sym_set(n.type_annotation, tc.sem, tc.type_syms, tc.ns_targets) {
						_rename_array_expr_elem_props(s.out_arena, s.sf, n.initializer, s.old_name, s.new_name, s.edits)
					}
				}

			case ^ast.Assignment_Expr:
				if s.rewrite_obj_literals && n != nil && n.op == .Assign {
					if id, ok := n.left.(^ast.Ident_Ref); ok && id != nil {
						if _ident_ref_resolves_to_sym_set(id, tc.sem, tc.typed_syms) {
							_rename_object_expr_prop(s.out_arena, s.sf, n.right, s.old_name, s.new_name, s.edits)
						} else if _ident_ref_resolves_to_sym_set(id, tc.sem, tc.array_typed_syms) {
							_rename_array_expr_elem_props(s.out_arena, s.sf, n.right, s.old_name, s.new_name, s.edits)
						}
					}
				}

			case ^ast.Ts_As_Expr:
				if s.rewrite_obj_literals && n != nil {
					if _ts_type_matches_sym_set(n.type_annotation, tc.sem, tc.type_syms, tc.ns_targets) {
						_rename_object_expr_prop(s.out_arena, s.sf, n.expression, s.old_name, s.new_name, s.edits)
					} else if _ts_array_type_matches_sym_set(n.type_annotation, tc.sem, tc.type_syms, tc.ns_targets) {
						_rename_array_expr_elem_props(s.out_arena, s.sf, n.expression, s.old_name, s.new_name, s.edits)
					} else if n.type_annotation != nil {
						_rename_container_object_expr_props(s.out_arena, s.sf, n.expression, n.type_annotation, tc, s.old_name, s.new_name, s.edits)
					}
				}

			case ^ast.Ts_Satisfies_Expr:
				if s.rewrite_obj_literals && n != nil {
					if _ts_type_matches_sym_set(n.type_annotation, tc.sem, tc.type_syms, tc.ns_targets) {
						_rename_object_expr_prop(s.out_arena, s.sf, n.expression, s.old_name, s.new_name, s.edits)
					} else if _ts_array_type_matches_sym_set(n.type_annotation, tc.sem, tc.type_syms, tc.ns_targets) {
						_rename_array_expr_elem_props(s.out_arena, s.sf, n.expression, s.old_name, s.new_name, s.edits)
					} else if n.type_annotation != nil {
						_rename_container_object_expr_props(s.out_arena, s.sf, n.expression, n.type_annotation, tc, s.old_name, s.new_name, s.edits)
					}
				}

			case ^ast.Ts_Type_Assertion:
				if s.rewrite_obj_literals && n != nil {
					if _ts_type_matches_sym_set(n.type_annotation, tc.sem, tc.type_syms, tc.ns_targets) {
						_rename_object_expr_prop(s.out_arena, s.sf, n.expression, s.old_name, s.new_name, s.edits)
					} else if _ts_array_type_matches_sym_set(n.type_annotation, tc.sem, tc.type_syms, tc.ns_targets) {
						_rename_array_expr_elem_props(s.out_arena, s.sf, n.expression, s.old_name, s.new_name, s.edits)
					} else if n.type_annotation != nil {
						_rename_container_object_expr_props(s.out_arena, s.sf, n.expression, n.type_annotation, tc, s.old_name, s.new_name, s.edits)
					}
				}

			case ^ast.Function_Node:
				if s.rewrite_obj_literals && n != nil && n.body != nil && n.return_type != nil {
					is_ret_single := _ts_type_matches_sym_set(n.return_type, tc.sem, tc.type_syms, tc.ns_targets)
					is_ret_array := _ts_array_type_matches_sym_set(n.return_type, tc.sem, tc.type_syms, tc.ns_targets)
					_rename_return_stmts_in_stmt_list(
						s.out_arena, s.sf, n.body.statements,
						is_ret_single, is_ret_array, n.return_type, tc,
						s.old_name, s.new_name, s.edits,
					)
				}

			case ^ast.Arrow_Function_Expr:
				if s.rewrite_obj_literals && n != nil && n.return_type != nil {
					is_ret_single := _ts_type_matches_sym_set(n.return_type, tc.sem, tc.type_syms, tc.ns_targets)
					is_ret_array := _ts_array_type_matches_sym_set(n.return_type, tc.sem, tc.type_syms, tc.ns_targets)
					switch b in n.body {
					case ast.Expr:
						if is_ret_single {
							_rename_object_expr_prop(s.out_arena, s.sf, b, s.old_name, s.new_name, s.edits)
						} else if is_ret_array {
							_rename_array_expr_elem_props(s.out_arena, s.sf, b, s.old_name, s.new_name, s.edits)
						} else {
							_rename_container_object_expr_props(s.out_arena, s.sf, b, n.return_type, tc, s.old_name, s.new_name, s.edits)
						}
					case ^ast.Function_Body:
						if b != nil {
							_rename_return_stmts_in_stmt_list(
								s.out_arena, s.sf, b.statements,
								is_ret_single, is_ret_array, n.return_type, tc,
								s.old_name, s.new_name, s.edits,
							)
						}
					}
				}

			case ^ast.Call_Expr:
				// Destructured element parameter in array iteration callback: `cols.map(({ header }) => header)`
				if param, ok := _array_callback_elem_param(n, tc); ok {
					_rename_object_pattern_prop(s.out_arena, s.sf, param.pattern, s.old_name, s.new_name, s.edits)
				}
				// Typed call-argument object/array literals (`renderColumns([{ key: "a", header: "A" }])` or `Cols.renderColumns(...)`)
				if s.rewrite_obj_literals && n != nil && (len(tc.fn_params) > 0 || len(tc.fn_ns_params) > 0) {
					u_callee := _unwrap_simple_expr(n.callee)
					#partial switch ce in u_callee {
					case ^ast.Ident_Ref:
						if ce != nil && len(tc.fn_params) > 0 && !syntax.reference_id_is_none(ce.reference_id) {
							callee_sid := semantic.scoping_reference_symbol(&tc.sem.scoping, ce.reference_id)
							if !syntax.symbol_id_is_none(callee_sid) {
								for fp in tc.fn_params {
									if fp.fn_sym == callee_sid && fp.param_idx < len(n.arguments) {
										if arg_expr, a_ok := ast.argument_as_expr(n.arguments[fp.param_idx]); a_ok {
											if fp.is_array {
												_rename_array_expr_elem_props(s.out_arena, s.sf, arg_expr, s.old_name, s.new_name, s.edits)
											} else {
												_rename_object_expr_prop(s.out_arena, s.sf, arg_expr, s.old_name, s.new_name, s.edits)
											}
										}
									}
								}
							}
						}
					case ^ast.Static_Member_Expr:
						if ce != nil && len(tc.fn_ns_params) > 0 {
							if obj_id, ok_id := _unwrap_simple_expr(ce.object).(^ast.Ident_Ref); ok_id && obj_id != nil && !syntax.reference_id_is_none(obj_id.reference_id) {
								ns_sid := semantic.scoping_reference_symbol(&tc.sem.scoping, obj_id.reference_id)
								if !syntax.symbol_id_is_none(ns_sid) {
									for fp in tc.fn_ns_params {
										if fp.ns_sym == ns_sid && fp.member_name == ce.property.name && fp.param_idx < len(n.arguments) {
											if arg_expr, a_ok := ast.argument_as_expr(n.arguments[fp.param_idx]); a_ok {
												if fp.is_array {
													_rename_array_expr_elem_props(s.out_arena, s.sf, arg_expr, s.old_name, s.new_name, s.edits)
												} else {
													_rename_object_expr_prop(s.out_arena, s.sf, arg_expr, s.old_name, s.new_name, s.edits)
												}
											}
										}
									}
								}
							}
						}
					}
				}

			case ^ast.For_Of_Stmt:
				// Destructured element in `for (const { header } of cols)`
				if n != nil && _expr_is_array_of_target(n.right, tc) {
					if vd, ok := n.left.(^ast.Variable_Declaration); ok && vd != nil {
						for &d in vd.declarations {
							_rename_object_pattern_prop(s.out_arena, s.sf, d.binding, s.old_name, s.new_name, s.edits)
						}
					}
				}
			}
			return .Continue
		},
	}
	ast.walk_program(prog, &v, &wctx)
}

@(private = "file")
_find_enclosing_class :: proc(
	prog: ^ast.Program,
	target_start: u32,
	target_end: u32,
	best_cls: ^^ast.Class_Node,
	best_size: ^u32,
	alloc: mem.Allocator,
) {
	Find_Ctx :: struct {
		target_start: u32,
		target_end:   u32,
		best_cls:     ^^ast.Class_Node,
		best_size:    ^u32,
	}
	fctx := Find_Ctx{
		target_start = target_start,
		target_end   = target_end,
		best_cls     = best_cls,
		best_size    = best_size,
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &fctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := ast.Visitor{
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			fc := (^Find_Ctx)(ctx.user_data)
			if cls, ok := node.(^ast.Class_Node); ok && cls != nil {
				if cls.span.start <= fc.target_start && fc.target_end <= cls.span.end {
					sz := cls.span.end - cls.span.start
					if sz < fc.best_size^ {
						fc.best_size^ = sz
						fc.best_cls^ = cls
					}
				}
			}
			return .Continue
		},
	}
	ast.walk_program(prog, &v, &wctx)
}

@(private = "file", require_results)
_class_member_key_info :: proc "contextless" (
	elem: ast.Class_Element,
) -> (
	name: string,
	span: sp.Span,
	is_private: bool,
	is_static: bool,
	elem_span: sp.Span,
	ok: bool,
) {
	key: ast.Property_Key
	computed := false
	switch m in elem {
	case ^ast.Method_Definition:
		if m == nil || m.kind == .Constructor {
			return "", sp.SPAN_NONE, false, false, sp.SPAN_NONE, false
		}
		computed = .Computed in m.flags
		is_static = .Static in m.flags
		elem_span = m.span
		key = m.key
	case ^ast.Property_Definition:
		if m == nil {
			return "", sp.SPAN_NONE, false, false, sp.SPAN_NONE, false
		}
		computed = .Computed in m.flags
		is_static = .Static in m.flags
		elem_span = m.span
		key = m.key
	case ^ast.Accessor_Property:
		if m == nil {
			return "", sp.SPAN_NONE, false, false, sp.SPAN_NONE, false
		}
		computed = .Computed in m.flags
		is_static = .Static in m.flags
		elem_span = m.span
		key = m.key
	case ^ast.Static_Block, ^ast.Ts_Index_Signature:
		return "", sp.SPAN_NONE, false, false, sp.SPAN_NONE, false
	}
	if computed {
		return "", sp.SPAN_NONE, false, false, sp.SPAN_NONE, false
	}
	#partial switch k in key {
	case ^ast.Ident_Name:
		if k != nil {
			return k.name, k.span, false, is_static, elem_span, true
		}
	case ^ast.Private_Ident:
		if k != nil {
			return k.name, k.span, true, is_static, elem_span, true
		}
	}
	return "", sp.SPAN_NONE, false, false, sp.SPAN_NONE, false
}

@(private = "file", require_results)
_check_nested_class_private_collision :: proc(
	body: ^ast.Class_Body,
	bare_old: string,
	bare_new: string,
	alloc: mem.Allocator,
) -> (sp.Span, bool) {
	Priv_Coll_Ctx :: struct {
		bare_old:       string,
		bare_new:       string,
		old_shadow:     int,
		new_shadow_sp:  [dynamic]sp.Span,
		collision_span: sp.Span,
		found:          bool,
	}
	pctx := Priv_Coll_Ctx{
		bare_old      = bare_old,
		bare_new      = bare_new,
		new_shadow_sp = make([dynamic]sp.Span, 0, 4, alloc),
	}
	defer delete(pctx.new_shadow_sp)

	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &pctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := ast.Visitor{
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			pc := (^Priv_Coll_Ctx)(ctx.user_data)
			if pc.found {
				return .Stop
			}
			#partial switch n in node {
			case ^ast.Class_Node:
				if _class_declares_private(n, pc.bare_old) {
					pc.old_shadow += 1
				}
				if spn, has_new := _class_private_decl_span(n, pc.bare_new); has_new {
					_, _ = append(&pc.new_shadow_sp, spn)
				}
			case ^ast.Private_Field_Expr:
				if pc.old_shadow == 0 && len(pc.new_shadow_sp) > 0 && n != nil && n.field != nil && n.field.name == pc.bare_old {
					pc.collision_span = pc.new_shadow_sp[len(pc.new_shadow_sp) - 1]
					pc.found = true
					return .Stop
				}
			case ^ast.Private_In_Expr:
				if pc.old_shadow == 0 && len(pc.new_shadow_sp) > 0 && n != nil && n.left != nil && n.left.name == pc.bare_old {
					pc.collision_span = pc.new_shadow_sp[len(pc.new_shadow_sp) - 1]
					pc.found = true
					return .Stop
				}
			}
			return .Continue
		},
		leave_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) {
			pc := (^Priv_Coll_Ctx)(ctx.user_data)
			if n, ok := node.(^ast.Class_Node); ok && n != nil {
				if _class_declares_private(n, pc.bare_old) && pc.old_shadow > 0 {
					pc.old_shadow -= 1
				}
				if _, has_new := _class_private_decl_span(n, pc.bare_new); has_new && len(pc.new_shadow_sp) > 0 {
					_ = pop(&pc.new_shadow_sp)
				}
			}
		},
	}
	ast.walk_node(body, &v, &wctx)
	return pctx.collision_span, pctx.found
}

@(private = "file", require_results)
_class_private_decl_span :: proc "contextless" (cls: ^ast.Class_Node, bare_name: string) -> (sp.Span, bool) {
	if cls == nil || cls.body == nil {
		return sp.SPAN_NONE, false
	}
	for elem in cls.body.body {
		k_name, k_span, is_priv, _, _, ok := _class_member_key_info(elem)
		if ok && is_priv && k_name == bare_name {
			return k_span, true
		}
	}
	return sp.SPAN_NONE, false
}

@(private = "file")
_Class_Use_Ctx :: struct {
	sf:             ^source.Source_File,
	old_name:       string,
	new_name:       string,
	bare_old:       string,
	bare_new:       string,
	is_private:     bool,
	this_valid:     bool,
	allow_super:    bool,
	rebound_depth:  int, // > 0 when inside nested non-arrow Function_Node or nested Class_Node
	priv_shadow:    int, // > 0 when inside nested Class_Node that redeclares `#bare_old`
	edits:          ^[dynamic]_Rename_Raw_Edit,
}

@(private = "file")
_class_declares_private :: proc "contextless" (cls: ^ast.Class_Node, bare_name: string) -> bool {
	if cls == nil || cls.body == nil {
		return false
	}
	for elem in cls.body.body {
		k_name, _, is_priv, _, _, ok := _class_member_key_info(elem)
		if ok && is_priv && k_name == bare_name {
			return true
		}
	}
	return false
}

@(private = "file")
_walk_class_member_uses_node :: proc(
	root: ast.Ast_Node,
	sf: ^source.Source_File,
	old_name, new_name, bare_old, bare_new: string,
	is_private: bool,
	this_valid: bool,
	allow_super: bool,
	edits: ^[dynamic]_Rename_Raw_Edit,
	alloc: mem.Allocator,
) {
	uctx := _Class_Use_Ctx{
		sf          = sf,
		old_name    = old_name,
		new_name    = new_name,
		bare_old    = bare_old,
		bare_new    = bare_new,
		is_private  = is_private,
		this_valid  = this_valid,
		allow_super = allow_super,
		edits       = edits,
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &uctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := _make_class_use_visitor()
	ast.walk_node(root, &v, &wctx)
}

@(private = "file")
_walk_class_member_uses_expr :: proc(
	expr: ast.Expr,
	sf: ^source.Source_File,
	old_name, new_name, bare_old, bare_new: string,
	is_private: bool,
	this_valid: bool,
	allow_super: bool,
	edits: ^[dynamic]_Rename_Raw_Edit,
	alloc: mem.Allocator,
) {
	uctx := _Class_Use_Ctx{
		sf          = sf,
		old_name    = old_name,
		new_name    = new_name,
		bare_old    = bare_old,
		bare_new    = bare_new,
		is_private  = is_private,
		this_valid  = this_valid,
		allow_super = allow_super,
		edits       = edits,
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &uctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := _make_class_use_visitor()
	ast.walk_expr(expr, &v, &wctx)
}

@(private = "file")
_walk_class_member_uses_stmt :: proc(
	stmt: ast.Stmt,
	sf: ^source.Source_File,
	old_name, new_name, bare_old, bare_new: string,
	is_private: bool,
	this_valid: bool,
	allow_super: bool,
	edits: ^[dynamic]_Rename_Raw_Edit,
	alloc: mem.Allocator,
) {
	uctx := _Class_Use_Ctx{
		sf          = sf,
		old_name    = old_name,
		new_name    = new_name,
		bare_old    = bare_old,
		bare_new    = bare_new,
		is_private  = is_private,
		this_valid  = this_valid,
		allow_super = allow_super,
		edits       = edits,
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &uctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := _make_class_use_visitor()
	ast.walk_stmt(stmt, &v, &wctx)
}

@(private = "file", require_results)
_make_class_use_visitor :: proc "contextless" () -> ast.Visitor {
	return ast.Visitor{
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			uc := (^_Class_Use_Ctx)(ctx.user_data)
			#partial switch n in node {
			case ^ast.Function_Node:
				// Nested non-arrow function rebinds `this` (arrow functions preserve `this`!).
				uc.rebound_depth += 1
			case ^ast.Class_Node:
				uc.rebound_depth += 1
				if uc.is_private && _class_declares_private(n, uc.bare_old) {
					uc.priv_shadow += 1
				}
			case ^ast.Static_Member_Expr:
				if !uc.is_private && uc.this_valid && uc.rebound_depth == 0 && n != nil && n.property.name == uc.old_name {
					if _expr_is_this(n.object) || (uc.allow_super && _expr_is_super(n.object)) {
						_emit_span_edit(uc.edits, uc.sf, n.property.span, uc.new_name)
					}
				}
			case ^ast.Private_Field_Expr:
				if uc.is_private && uc.priv_shadow == 0 && n != nil && n.field != nil {
					if n.field.name == uc.bare_old {
						_emit_private_span_edit(uc.edits, uc.sf, n.field.span, uc.new_name, uc.bare_new)
					}
				}
			case ^ast.Private_In_Expr:
				if uc.is_private && uc.priv_shadow == 0 && n != nil && n.left != nil {
					if n.left.name == uc.bare_old {
						_emit_private_span_edit(uc.edits, uc.sf, n.left.span, uc.new_name, uc.bare_new)
					}
				}
			}
			return .Continue
		},
		leave_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) {
			uc := (^_Class_Use_Ctx)(ctx.user_data)
			#partial switch n in node {
			case ^ast.Function_Node:
				if uc.rebound_depth > 0 {
					uc.rebound_depth -= 1
				}
			case ^ast.Class_Node:
				if uc.rebound_depth > 0 {
					uc.rebound_depth -= 1
				}
				if uc.is_private && _class_declares_private(n, uc.bare_old) && uc.priv_shadow > 0 {
					uc.priv_shadow -= 1
				}
			}
		},
	}
}

@(private = "file", require_results)
_expr_is_this :: proc "contextless" (expr: ast.Expr) -> bool {
	cur := expr
	for _ in 0 ..< 16 {
		#partial switch e in cur {
		case ^ast.This_Expr:
			return e != nil
		case ^ast.Paren_Expr:
			if e == nil {
				return false
			}
			cur = e.expression
		case ^ast.Ts_Non_Null_Expr:
			if e == nil {
				return false
			}
			cur = e.expression
		case ^ast.Ts_As_Expr:
			if e == nil {
				return false
			}
			cur = e.expression
		case ^ast.Ts_Satisfies_Expr:
			if e == nil {
				return false
			}
			cur = e.expression
		case:
			return false
		}
	}
	return false
}

@(private = "file", require_results)
_expr_is_super :: proc "contextless" (expr: ast.Expr) -> bool {
	cur := expr
	for _ in 0 ..< 16 {
		#partial switch e in cur {
		case ^ast.Super_Expr:
			return e != nil
		case ^ast.Paren_Expr:
			if e == nil {
				return false
			}
			cur = e.expression
		case:
			return false
		}
	}
	return false
}

// =============================================================================
// Mode 3: TypeScript Enum Member (`EnumName.OldMember` -> `EnumName.NewMember`)
// =============================================================================

@(private = "file", require_results)
_rename_plan_enum_member_file :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	task: ^_Rename_File_Task,
	canonical: ^_Rename_Canonical_Sym,
	new_name: string,
	src_text: string,
	edits: ^[dynamic]_Rename_Raw_Edit,
	collisions: ^[dynamic]Rename_Collision,
) -> u32 {
	salloc := arena.allocator(scratch)
	progs := make([dynamic]^ast.Program, 0, 2, salloc)
	sf: source.Source_File
	old_errs := _parse_js_programs_for_file(scratch, task, src_text, &sf, &progs)
	if len(progs) == 0 {
		return old_errs
	}

	for prog in progs {
		sem_res := semantic.analyze(scratch, prog, nil, semantic.Semantic_Options{skip_syntax_checks = true})
		sem := &sem_res.semantic

		enum_syms := make(map[syntax.Symbol_Id]struct{}, 4, salloc)

		if task.is_def_file {
			target_enum: ^ast.Ts_Enum_Declaration
			_find_enclosing_enum(prog, canonical.byte_start, canonical.byte_end, &target_enum, salloc)
			if target_enum != nil && target_enum.body != nil {
				// Collision check among enum members.
				for m in target_enum.body.members {
					if m == nil {
						continue
					}
					if id, ok := m.name.(^ast.Ident_Name); ok && id != nil && id.name == new_name {
						ln, col := _span_start_line_col(&sf, id.span)
						_, _ = append(collisions, Rename_Collision{
							rel_path = task.rel_path,
							line     = ln,
							col      = col,
							reason   = "enum member already declared in enum",
						})
						return old_errs
					}
				}
				for m in target_enum.body.members {
					if m == nil {
						continue
					}
					if id, ok := m.name.(^ast.Ident_Name); ok && id != nil && id.name == canonical.name {
						_emit_span_edit(edits, &sf, id.span, new_name)
					}
					// B9b: Rename intra-enum member references (`enum Status { Active = 1, Default = Active }`).
					if m.initializer != nil {
						_rename_walk_enum_init_refs(m.initializer, &sf, sem, target_enum.body.scope_id, canonical.name, new_name, edits, salloc)
					}
				}
				if target_enum.name != nil && !syntax.symbol_id_is_none(target_enum.name.symbol_id) {
					enum_syms[target_enum.name.symbol_id] = {}
				}
			}
		} else {
			// In importer files, locate local bindings importing the parent enum.
			for stmt in prog.body {
				imp, is_imp := stmt.(^ast.Import_Declaration)
				if !is_imp || imp == nil || imp.source == nil {
					continue
				}
				for site in task.import_sites {
					src_spec, s_ok := str.js_str_as_utf8(imp.source.value)
					if !s_ok || site.specifier != src_spec {
						continue
					}
					for spec_item in imp.specifiers {
						if spc, ok := spec_item.(^ast.Import_Specifier); ok && spc != nil && spc.local != nil {
							if _module_export_name_str(spc.imported) == canonical.parent_name && !syntax.symbol_id_is_none(spc.local.symbol_id) {
								enum_syms[spc.local.symbol_id] = {}
							}
						}
					}
				}
			}
		}

		if len(enum_syms) > 0 || len(task.import_sites) > 0 {
			ns_list := make([dynamic]_Rename_NS_Target, 0, len(enum_syms), salloc)
			for sid in enum_syms {
				_, _ = append(&ns_list, _Rename_NS_Target{sym_id = sid, member_name = canonical.name})
			}
			jctx := _Rename_JS_Walk_Ctx{
				out_arena    = out_arena,
				scratch      = scratch,
				sf           = &sf,
				sem          = sem,
				old_name     = canonical.name,
				export_name  = canonical.export_name if len(canonical.export_name) > 0 else canonical.name,
				new_name     = new_name,
				ns_targets   = ns_list[:],
				import_sites = task.import_sites[:],
				edits        = edits,
			}
			_rename_walk_js_program(&jctx, prog)
		}
	}

	return old_errs
}

@(private = "file")
_rename_walk_enum_init_refs :: proc(
	init_expr: ast.Expr,
	sf: ^source.Source_File,
	sem: ^semantic.Semantic,
	enum_scope: syntax.Scope_Id,
	old_name: string,
	new_name: string,
	edits: ^[dynamic]_Rename_Raw_Edit,
	alloc: mem.Allocator,
) {
	Enum_Init_Ctx :: struct {
		sf:         ^source.Source_File,
		sem:        ^semantic.Semantic,
		enum_scope: syntax.Scope_Id,
		old_name:   string,
		new_name:   string,
		edits:      ^[dynamic]_Rename_Raw_Edit,
	}
	ectx := Enum_Init_Ctx{
		sf         = sf,
		sem        = sem,
		enum_scope = enum_scope,
		old_name   = old_name,
		new_name   = new_name,
		edits      = edits,
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &ectx)
	defer ast.walk_ctx_destroy(&wctx)

	v := ast.Visitor{
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			c := (^Enum_Init_Ctx)(ctx.user_data)
			if id, ok := node.(^ast.Ident_Ref); ok && id != nil && id.name == c.old_name {
				// Avoid renaming if inside a nested function/scope that shadows `old_name`,
				// or if it resolved to an outer non-enum symbol outside `enum_scope`.
				if c.sem != nil && !syntax.reference_id_is_none(id.reference_id) {
					sym_id := semantic.scoping_reference_symbol(&c.sem.scoping, id.reference_id)
					if syntax.symbol_id_is_none(sym_id) {
						_emit_span_edit(c.edits, c.sf, id.span, c.new_name)
					} else {
						sym_scope := semantic.scoping_symbol_scope(&c.sem.scoping, sym_id)
						if sym_scope == c.enum_scope {
							_emit_span_edit(c.edits, c.sf, id.span, c.new_name)
						}
					}
				} else {
					_emit_span_edit(c.edits, c.sf, id.span, c.new_name)
				}
			}
			return .Continue
		},
	}
	ast.walk_expr(init_expr, &v, &wctx)
}

@(private = "file")
_find_enclosing_enum :: proc(
	prog: ^ast.Program,
	target_start: u32,
	target_end: u32,
	out_enum: ^^ast.Ts_Enum_Declaration,
	alloc: mem.Allocator,
) {
	ECtx :: struct {
		target_start: u32,
		target_end:   u32,
		out_enum:     ^^ast.Ts_Enum_Declaration,
	}
	ec := ECtx{target_start = target_start, target_end = target_end, out_enum = out_enum}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &ec)
	defer ast.walk_ctx_destroy(&wctx)

	v := ast.Visitor{
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			c := (^ECtx)(ctx.user_data)
			if en, ok := node.(^ast.Ts_Enum_Declaration); ok && en != nil {
				if en.span.start <= c.target_start && c.target_end <= en.span.end {
					c.out_enum^ = en
				}
			}
			return .Continue
		},
	}
	ast.walk_program(prog, &v, &wctx)
}

// =============================================================================
// Mode 4A: Standalone JS/TS/JSX/TSX File Planning
// =============================================================================

@(private = "file", require_results)
_rename_plan_js_ts_file :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	task: ^_Rename_File_Task,
	canonical: ^_Rename_Canonical_Sym,
	new_name: string,
	src_text: string,
	edits: ^[dynamic]_Rename_Raw_Edit,
	collisions: ^[dynamic]Rename_Collision,
) -> u32 {
	salloc := arena.allocator(scratch)
	desc := _rename_source_descriptor_for_kind(task.file_kind)
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, task.abs_path, src_text, desc)
	if sf_err != nil {
		return 1
	}
	_ = source.line_index_ensure(&sf, salloc)

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, diag.Bag_Options{}, salloc)
	pres := parser.parse(scratch, &sf, &bag, parser.Parse_Options{
		recovery_mode      = .Sync_Statements,
		skip_module_record = true,
	})
	old_errs := _count_bag_errors(&bag, pres.has_errors)
	if pres.program == nil {
		return old_errs
	}

	sem_res := semantic.analyze(scratch, pres.program, nil, semantic.Semantic_Options{
		skip_syntax_checks = true,
	})
	sem := &sem_res.semantic

	target_syms := make(map[syntax.Symbol_Id]struct{}, 8, salloc)
	ns_targets := make([dynamic]_Rename_NS_Target, 0, 4, salloc)

	// 1. Definition site symbol lookup (span-confined to `pres.program.span`!).
	if task.is_def_file {
		if sid, ok := _find_canonical_semantic_symbol(sem, pres.program.span, canonical); ok {
			target_syms[sid] = {}
		}
		// B9d: For exported TS `namespace` members (`parent_kind == "ns"`), also register the
		// enclosing namespace symbol in `ns_targets` so `Outer.helper()` / `Outer.HelperType` rename!
		if canonical.parent_kind == "ns" && len(canonical.parent_name) > 0 {
			_add_enclosing_namespace_target(pres.program, canonical, &ns_targets, salloc)
		}
	}

	// 2. Import & barrel re-export specifier processing.
	if !_process_module_imports_and_reexports(
		&sf,
		task,
		pres.program,
		canonical,
		new_name,
		&target_syms,
		&ns_targets,
		edits,
		collisions,
	) {
		return old_errs
	}
	_collect_dynamic_import_targets(out_arena, &sf, task, pres.program, canonical, new_name, &ns_targets, edits, salloc)

	// 2b. B7a: Check duplicate export collisions on unaliased `export { foo }` statements!
	if !_check_named_export_collisions(sem, &sf, task.rel_path, pres.program, &target_syms, new_name, collisions) {
		return old_errs
	}

	// 3. Full scope collision & shadowing check!
	if !_check_scope_collisions(sem, &sf, task.rel_path, &target_syms, new_name, collisions) {
		return old_errs
	}

	// 4. AST-exact edit walk (shorthand expansion, declarations, refs, JSX, exports, ns.member, TSImportType).
	if len(target_syms) > 0 || len(ns_targets) > 0 || len(task.import_sites) > 0 {
		jctx := _Rename_JS_Walk_Ctx{
			out_arena    = out_arena,
			scratch      = scratch,
			sf           = &sf,
			sem          = sem,
			old_name     = canonical.name,
			export_name  = canonical.export_name if len(canonical.export_name) > 0 else canonical.name,
			new_name     = new_name,
			target_syms  = target_syms,
			ns_targets   = ns_targets[:],
			import_sites = task.import_sites[:],
			edits        = edits,
		}
		_rename_walk_js_program(&jctx, pres.program)
	}

	return old_errs
}

// =============================================================================
// Mode 4B: Svelte 5 File Planning (`<script module>`, `<script>`, Template)
// =============================================================================

@(private = "file", require_results)
_rename_plan_svelte_file :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	task: ^_Rename_File_Task,
	canonical: ^_Rename_Canonical_Sym,
	new_name: string,
	src_text: string,
	edits: ^[dynamic]_Rename_Raw_Edit,
	collisions: ^[dynamic]Rename_Collision,
	unsupported_reason: ^string,
) -> u32 {
	salloc := arena.allocator(scratch)
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, task.abs_path, src_text, {})
	if sf_err != nil {
		return 1
	}
	_ = source.line_index_ensure(&sf, salloc)

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, diag.Bag_Options{}, salloc)
	sres := svelte.parse(scratch, &sf, &bag, svelte.SVELTE_OPTIONS_DEFAULT)
	old_errs := _rename_svelte_doc_parse_errors(&bag, sres)
	if sres.doc == nil {
		return old_errs
	}
	doc := sres.doc

	sem_res := svelte.analyze(scratch, doc, &sf, nil, svelte.Semantic_Options{
		check_runes      = false,
		check_unused_css = false,
	})
	if sem_res.model == nil || sem_res.model.js == nil {
		return old_errs
	}
	sem := sem_res.model.js

	target_syms := make(map[syntax.Symbol_Id]struct{}, 8, salloc)
	ns_targets := make([dynamic]_Rename_NS_Target, 0, 4, salloc)

	// 1. Definition site symbol lookup (handles `<script module>`, `<script>`, `$props()`, `{#snippet}`).
	if task.is_def_file {
		if sid, ok := _find_canonical_semantic_symbol(sem, doc.span, canonical); ok {
			target_syms[sid] = {}
		} else if canonical.kind == "snippet" {
			// Snippet binding is declared in template/instance scope by `svelte.analyze`.
			if s_sid, s_ok := _find_symbol_by_name_in_scopes(sem, canonical.name, {sem_res.model.template_scope, sem_res.model.instance_scope, sem_res.model.module_scope}); s_ok {
				target_syms[s_sid] = {}
			}
		}

		// B5: Refuse renaming Svelte 4 `export let` props because renaming the identifier
		// changes the public component prop name and silently breaks parent callers!
		if doc.instance_script != nil && doc.instance_script.parse.program != nil {
			if _svelte_is_export_let_target(doc.instance_script.parse.program, &target_syms) {
				unsupported_reason^ = "renaming Svelte 4 'export let' prop changes the public component prop name and would silently break parent callers; use Svelte 5 $props() destructuring or rename callers manually"
				return old_errs
			}
		}
	}

	// 2. Process imports & re-exports across `<script module>` and `<script>`.
	if doc.module_script != nil && doc.module_script.parse.program != nil {
		if !_process_module_imports_and_reexports(&sf, task, doc.module_script.parse.program, canonical, new_name, &target_syms, &ns_targets, edits, collisions) {
			return old_errs
		}
		_collect_dynamic_import_targets(out_arena, &sf, task, doc.module_script.parse.program, canonical, new_name, &ns_targets, edits, salloc)
		if !_check_named_export_collisions(sem, &sf, task.rel_path, doc.module_script.parse.program, &target_syms, new_name, collisions) {
			return old_errs
		}
	}
	if doc.instance_script != nil && doc.instance_script.parse.program != nil {
		if !_process_module_imports_and_reexports(&sf, task, doc.instance_script.parse.program, canonical, new_name, &target_syms, &ns_targets, edits, collisions) {
			return old_errs
		}
		_collect_dynamic_import_targets(out_arena, &sf, task, doc.instance_script.parse.program, canonical, new_name, &ns_targets, edits, salloc)
	}

	// 3. Full scope collision check across unified Svelte scoping tree!
	if !_check_scope_collisions(sem, &sf, task.rel_path, &target_syms, new_name, collisions) {
		return old_errs
	}

	if len(target_syms) == 0 && len(ns_targets) == 0 && len(task.import_sites) == 0 {
		return old_errs
	}

	// B6a: Svelte `$store` auto-subscriptions (`$count` -> `$newCount`) + `$newCount` collision check!
	if len(sem_res.model.store_subscriptions) > 0 && len(target_syms) > 0 {
		has_matching_store := false
		for sub in sem_res.model.store_subscriptions {
			sub_sid := sub.symbol_id
			if syntax.symbol_id_is_none(sub_sid) && !syntax.reference_id_is_none(sub.ref_id) {
				sub_sid = semantic.scoping_reference_symbol(&sem.scoping, sub.ref_id)
			}
			if _, ok := target_syms[sub_sid]; ok {
				has_matching_store = true
				break
			}
		}
		if has_matching_store {
			dollar_new, derr := _alloc_dollar_prefixed(out_arena, new_name)
			if derr == nil {
				// Refuse if `$newName` is already declared in any scope!
				sc := &sem.scoping
				sym_cnt := semantic.scoping_symbol_count(sc)
				for idx in u32(0) ..< sym_cnt {
					sid := syntax.Symbol_Id(idx)
					if semantic.scoping_symbol_name(sc, sid) == dollar_new {
						cspan := semantic.scoping_symbol_span(sc, sid)
						ln, col := _span_start_line_col(&sf, cspan)
						_, _ = append(collisions, Rename_Collision{
							rel_path = task.rel_path,
							line     = ln,
							col      = col,
							reason   = "Svelte store auto-subscription collides with existing declaration",
						})
						return old_errs
					}
				}
				for sub in sem_res.model.store_subscriptions {
					sub_sid := sub.symbol_id
					if syntax.symbol_id_is_none(sub_sid) && !syntax.reference_id_is_none(sub.ref_id) {
						sub_sid = semantic.scoping_reference_symbol(&sem.scoping, sub.ref_id)
					}
					if _, ok := target_syms[sub_sid]; ok {
						_emit_span_edit(edits, &sf, sub.span, dollar_new)
					}
				}
			}
		}
	}

	jctx := _Rename_JS_Walk_Ctx{
		out_arena    = out_arena,
		scratch      = scratch,
		sf           = &sf,
		sem          = sem,
		old_name     = canonical.name,
		export_name  = canonical.export_name if len(canonical.export_name) > 0 else canonical.name,
		new_name     = new_name,
		target_syms  = target_syms,
		ns_targets   = ns_targets[:],
		import_sites = task.import_sites[:],
		edits        = edits,
	}

	// 4. Walk script ASTs.
	if doc.module_script != nil && doc.module_script.parse.program != nil {
		_rename_walk_js_program(&jctx, doc.module_script.parse.program)
	}
	if doc.instance_script != nil && doc.instance_script.parse.program != nil {
		_rename_walk_js_program(&jctx, doc.instance_script.parse.program)
	}
	for es in doc.extra_scripts {
		if es != nil && es.parse.program != nil {
			_rename_walk_js_program(&jctx, es.parse.program)
		}
	}

	// 5. Walk Svelte template AST with active block-scope shadow tracking (B6b, B6c, B6d)!
	sws := _Svelte_Walk_State{
		jctx           = &jctx,
		canonical      = canonical,
		template_scope = sem_res.model.template_scope,
		shadow_names   = make([dynamic]string, 0, 16, salloc),
		frame_marks    = make([dynamic]int, 0, 16, salloc),
	}

	sv := svelte.Visitor{
		user_data = &sws,
		enter = proc(v: ^svelte.Visitor, node: svelte.Node, depth: u32) -> svelte.Walk_Action {
			_ = depth
			st := (^_Svelte_Walk_State)(v.user_data)
			jctx := st.jctx

			#partial switch n in node {
			case ^svelte.Document:
				_, _ = append(&st.frame_marks, len(st.shadow_names))
				if n != nil {
					_svelte_hoist_fragment_snippets(st, n.children)
				}

			case ^svelte.Snippet_Block:
				_, _ = append(&st.frame_marks, len(st.shadow_names))
				if n != nil {
					if n.name == jctx.old_name && _span_overlaps_target_sym(jctx, n.name_span, st.canonical) {
						_emit_span_edit(jctx.edits, jctx.sf, n.name_span, jctx.new_name)
					}
					if n.type_params != nil {
						_rename_walk_js_node(jctx, n.type_params)
					}
					if n.params != nil {
						_rename_walk_js_node(jctx, n.params)
						_svelte_push_params_shadows(st, n.params)
					}
					_svelte_hoist_fragment_snippets(st, n.body)
				}

			case ^svelte.Component:
				_, _ = append(&st.frame_marks, len(st.shadow_names))
				if n != nil {
					if !n.is_member_expr && n.name == jctx.old_name && !_svelte_is_shadowed(st, n.name) {
						if _name_resolves_to_target_in_scope(jctx, st.template_scope, n.name) {
							_emit_span_edit(jctx.edits, jctx.sf, n.open_name_span, jctx.new_name)
							if sp.is_valid(n.close_name_span) {
								_emit_span_edit(jctx.edits, jctx.sf, n.close_name_span, jctx.new_name)
							}
						}
					} else if n.is_member_expr && len(n.name_parts) >= 2 && !_svelte_is_shadowed(st, n.name_parts[0]) {
						_try_rename_member_tag(jctx, st.template_scope, n.name_parts[0], n.name_parts[1], n.open_name_span, n.close_name_span)
					}
					_rename_walk_svelte_attrs(st, n.attrs)
					_svelte_push_let_directive_shadows(st, n.attrs)
					_svelte_hoist_fragment_snippets(st, n.children)
				}

			case ^svelte.Element:
				_, _ = append(&st.frame_marks, len(st.shadow_names))
				if n != nil {
					_rename_walk_svelte_attrs(st, n.attrs)
					_svelte_push_let_directive_shadows(st, n.attrs)
					_svelte_hoist_fragment_snippets(st, n.children)
				}

			case ^svelte.Svelte_Element:
				_, _ = append(&st.frame_marks, len(st.shadow_names))
				if n != nil {
					_rename_walk_svelte_attrs(st, n.attrs)
					if n.tag_expr != nil {
						_rename_walk_js_expr(jctx, n.tag_expr)
					}
					_svelte_push_let_directive_shadows(st, n.attrs)
					_svelte_hoist_fragment_snippets(st, n.children)
				}

			case ^svelte.Slot_Element:
				_, _ = append(&st.frame_marks, len(st.shadow_names))
				if n != nil {
					_rename_walk_svelte_attrs(st, n.attrs)
					_svelte_push_let_directive_shadows(st, n.attrs)
					_svelte_hoist_fragment_snippets(st, n.children)
				}

			case ^svelte.Expression_Tag:
				if n != nil && n.expr != nil {
					_rename_walk_js_expr(jctx, n.expr)
				}

			case ^svelte.Html_Tag:
				if n != nil && n.expr != nil {
					_rename_walk_js_expr(jctx, n.expr)
				}

			case ^svelte.Render_Tag:
				if n != nil && n.expr != nil {
					_rename_walk_js_expr(jctx, n.expr)
				}

			case ^svelte.Attach_Tag:
				if n != nil && n.expr != nil {
					_rename_walk_js_expr(jctx, n.expr)
				}

			case ^svelte.Const_Tag:
				if n != nil && n.decl != nil {
					_rename_walk_js_stmt(jctx, n.decl)
					_svelte_push_var_decl_shadows(st, n.decl)
				}

			case ^svelte.Let_Tag:
				if n != nil && n.decl != nil {
					_rename_walk_js_stmt(jctx, n.decl)
					_svelte_push_var_decl_shadows(st, n.decl)
				}

			case ^svelte.If_Block:
				_, _ = append(&st.frame_marks, len(st.shadow_names))
				if n != nil {
					if n.test != nil {
						_rename_walk_js_expr(jctx, n.test)
					}
					_svelte_hoist_fragment_snippets(st, n.consequent)
				}

			case ^svelte.Each_Block:
				_, _ = append(&st.frame_marks, len(st.shadow_names))
				if n != nil {
					if n.expr != nil {
						_rename_walk_js_expr(jctx, n.expr)
					}
					if n.binding != nil {
						_rename_walk_js_binding(jctx, n.binding)
						_svelte_push_pattern_shadows(st, n.binding)
					}
					if n.has_index && len(n.index_name) > 0 {
						_, _ = append(&st.shadow_names, n.index_name)
					}
					if n.binding_type != nil {
						_rename_walk_js_ts_type(jctx, n.binding_type)
					}
					if n.key_expr != nil {
						_rename_walk_js_expr(jctx, n.key_expr)
					}
					_svelte_hoist_fragment_snippets(st, n.body)
				}

			case ^svelte.Await_Block:
				_, _ = append(&st.frame_marks, len(st.shadow_names))
				if n != nil {
					if n.expr != nil {
						_rename_walk_js_expr(jctx, n.expr)
					}
					if n.value_pattern != nil {
						_rename_walk_js_binding(jctx, n.value_pattern)
						_svelte_push_pattern_shadows(st, n.value_pattern)
					}
					if n.value_type != nil {
						_rename_walk_js_ts_type(jctx, n.value_type)
					}
					if n.error_pattern != nil {
						_rename_walk_js_binding(jctx, n.error_pattern)
						_svelte_push_pattern_shadows(st, n.error_pattern)
					}
					if n.error_type != nil {
						_rename_walk_js_ts_type(jctx, n.error_type)
					}
				}

			case ^svelte.Key_Block:
				_, _ = append(&st.frame_marks, len(st.shadow_names))
				if n != nil {
					if n.expr != nil {
						_rename_walk_js_expr(jctx, n.expr)
					}
					_svelte_hoist_fragment_snippets(st, n.body)
				}

			case ^svelte.Debug_Tag:
				if n != nil {
					for id in n.identifiers {
						if id.name == jctx.old_name && !_svelte_is_shadowed(st, id.name) && _name_resolves_to_target_in_scope(jctx, st.template_scope, id.name) {
							_emit_span_edit(jctx.edits, jctx.sf, id.span, jctx.new_name)
						}
					}
				}
			}
			return .Continue
		},
		leave = proc(v: ^svelte.Visitor, node: svelte.Node, depth: u32) {
			_ = depth
			st := (^_Svelte_Walk_State)(v.user_data)
			#partial switch _ in node {
			case ^svelte.Document,
			     ^svelte.Snippet_Block,
			     ^svelte.Component,
			     ^svelte.Element,
			     ^svelte.Svelte_Element,
			     ^svelte.Slot_Element,
			     ^svelte.If_Block,
			     ^svelte.Each_Block,
			     ^svelte.Await_Block,
			     ^svelte.Key_Block:
				if len(st.frame_marks) > 0 {
					mark := pop(&st.frame_marks)
					if mark <= len(st.shadow_names) {
						resize(&st.shadow_names, mark)
					}
				}
			}
		},
	}
	svelte.walk_document(doc, &sv)

	return old_errs
}

@(private = "file")
_Svelte_Walk_State :: struct {
	jctx:           ^_Rename_JS_Walk_Ctx,
	canonical:      ^_Rename_Canonical_Sym,
	template_scope: syntax.Scope_Id,
	shadow_names:   [dynamic]string,
	frame_marks:    [dynamic]int,
}

@(private = "file", require_results)
_svelte_is_shadowed :: proc "contextless" (st: ^_Svelte_Walk_State, name: string) -> bool {
	for s in st.shadow_names {
		if s == name {
			return true
		}
	}
	return false
}

@(private = "file")
_svelte_hoist_fragment_snippets :: proc(st: ^_Svelte_Walk_State, nodes: []svelte.Node) {
	for node in nodes {
		if sn, ok := node.(^svelte.Snippet_Block); ok && sn != nil && len(sn.name) > 0 {
			// Only shadow if this snippet is NOT itself the target symbol we are renaming!
			if !_span_overlaps_target_sym(st.jctx, sn.name_span, st.canonical) {
				_, _ = append(&st.shadow_names, sn.name)
			}
		}
	}
}

@(private = "file")
_svelte_push_pattern_shadows :: proc(st: ^_Svelte_Walk_State, pat: ast.Binding_Pattern) {
	if pat == nil {
		return
	}
	#partial switch p in pat {
	case ^ast.Binding_Ident:
		if p != nil && len(p.name) > 0 {
			_, _ = append(&st.shadow_names, p.name)
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			_svelte_push_pattern_shadows(st, p.left)
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				_svelte_push_pattern_shadows(st, prop.value)
			}
			if p.rest != nil {
				_svelte_push_pattern_shadows(st, p.rest.argument)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(ast.Binding_Pattern); ok {
					_svelte_push_pattern_shadows(st, bp)
				}
			}
			if p.rest != nil {
				_svelte_push_pattern_shadows(st, p.rest.argument)
			}
		}
	}
}

@(private = "file")
_svelte_push_var_decl_shadows :: proc(st: ^_Svelte_Walk_State, vd: ^ast.Variable_Declaration) {
	if vd == nil {
		return
	}
	for &d in vd.declarations {
		_svelte_push_pattern_shadows(st, d.binding)
	}
}

@(private = "file")
_svelte_push_params_shadows :: proc(st: ^_Svelte_Walk_State, params: ^ast.Formal_Parameters) {
	if params == nil {
		return
	}
	for &item in params.items {
		_svelte_push_pattern_shadows(st, item.pattern)
	}
	if params.rest != nil && params.rest.rest != nil {
		_svelte_push_pattern_shadows(st, params.rest.rest.argument)
	}
}

@(private = "file")
_svelte_push_let_directive_shadows :: proc(st: ^_Svelte_Walk_State, attrs: []svelte.Attr_Item) {
	for item in attrs {
		if d, ok := item.(^svelte.Directive); ok && d != nil && d.kind == .Let {
			if d.is_shorthand && len(d.name) > 0 {
				_, _ = append(&st.shadow_names, d.name)
			} else if d.expr != nil {
				if id, is_id := d.expr.(^ast.Ident_Ref); is_id && id != nil {
					_, _ = append(&st.shadow_names, id.name)
				}
			}
		}
	}
}

@(private = "file", require_results)
_svelte_is_export_let_target :: proc(prog: ^ast.Program, target_syms: ^map[syntax.Symbol_Id]struct{}) -> bool {
	if prog == nil || len(target_syms) == 0 {
		return false
	}
	for stmt in prog.body {
		ed, is_ed := stmt.(^ast.Export_Declaration)
		if !is_ed || ed == nil {
			continue
		}
		vd, is_vd := ed.declaration.(^ast.Variable_Declaration)
		if !is_vd || vd == nil {
			continue
		}
		for &d in vd.declarations {
			if _pattern_contains_target_sym(d.binding, target_syms) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_pattern_contains_target_sym :: proc(pat: ast.Binding_Pattern, target_syms: ^map[syntax.Symbol_Id]struct{}) -> bool {
	if pat == nil {
		return false
	}
	#partial switch p in pat {
	case ^ast.Binding_Ident:
		if p != nil && !syntax.symbol_id_is_none(p.symbol_id) {
			_, ok := target_syms[p.symbol_id]
			return ok
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			return _pattern_contains_target_sym(p.left, target_syms)
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				if _pattern_contains_target_sym(prop.value, target_syms) {
					return true
				}
			}
			if p.rest != nil {
				return _pattern_contains_target_sym(p.rest.argument, target_syms)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(ast.Binding_Pattern); ok && _pattern_contains_target_sym(bp, target_syms) {
					return true
				}
			}
			if p.rest != nil {
				return _pattern_contains_target_sym(p.rest.argument, target_syms)
			}
		}
	}
	return false
}

@(private = "file")
_rename_walk_svelte_attrs :: proc(
	st: ^_Svelte_Walk_State,
	attrs: []svelte.Attr_Item,
) {
	jctx := st.jctx
	tpl_scope := st.template_scope
	for item in attrs {
		switch a in item {
		case ^svelte.Attribute:
			if a == nil {
				continue
			}
			if a.is_shorthand {
				// `<Child {foo} />` -> `<Child foo={newName} />`
				matched := false
				if len(a.parts) == 1 {
					if et, ok := a.parts[0].(^svelte.Expression_Tag); ok && et != nil {
						if id, is_id := et.expr.(^ast.Ident_Ref); is_id && id != nil && _ident_ref_matches_target(jctx, id) {
							matched = true
						}
					}
				} else if a.name == jctx.old_name && !_svelte_is_shadowed(st, a.name) && _name_resolves_to_target_in_scope(jctx, tpl_scope, a.name) {
					matched = true
				}
				if matched {
					expanded, err := _alloc_attr_shorthand_expand(jctx.out_arena, a.name, jctx.new_name)
					if err == nil {
						_emit_span_edit(jctx.edits, jctx.sf, a.span, expanded)
					}
					continue
				}
			}
			for part in a.parts {
				if et, ok := part.(^svelte.Expression_Tag); ok && et != nil && et.expr != nil {
					_rename_walk_js_expr(jctx, et.expr)
				}
			}

		case ^svelte.Directive:
			if a == nil {
				continue
			}
			// B6b: For `.Use, .Transition, .In, .Out, .Animate`, ALWAYS rename `a.name_span`
			// (whether shorthand `use:fn` OR with value `use:fn={arg}`, including dotted `ns.fn`!),
			// in addition to walking `a.expr`!
			#partial switch a.kind {
			case .Use, .Transition, .In, .Out, .Animate:
				if dot := strings.index_byte(a.name, '.'); dot > 0 && dot + 1 < len(a.name) {
					root_name := a.name[:dot]
					member_name := a.name[dot + 1:]
					if !_svelte_is_shadowed(st, root_name) {
						if root_name == jctx.old_name && _name_resolves_to_target_in_scope(jctx, tpl_scope, root_name) {
							root_span := sp.from_bounds(a.name_span.start, a.name_span.start + u32(dot))
							_emit_span_edit(jctx.edits, jctx.sf, root_span, jctx.new_name)
						} else {
							_try_rename_member_tag(jctx, tpl_scope, root_name, member_name, a.name_span, sp.SPAN_NONE)
						}
					}
				} else if a.name == jctx.old_name && !_svelte_is_shadowed(st, a.name) && _name_resolves_to_target_in_scope(jctx, tpl_scope, a.name) {
					_emit_span_edit(jctx.edits, jctx.sf, a.name_span, jctx.new_name)
				}
				if a.expr != nil {
					_rename_walk_js_expr(jctx, a.expr)
				}
				for part in a.parts {
					if et, ok := part.(^svelte.Expression_Tag); ok && et != nil && et.expr != nil {
						_rename_walk_js_expr(jctx, et.expr)
					}
				}

			case .Bind, .Class, .Style:
				if a.is_shorthand {
					// B6c: Insert `={newName}` at `a.span.end` (AFTER any modifiers like `style:color|important`!)
					if a.name == jctx.old_name && !_svelte_is_shadowed(st, a.name) && _name_resolves_to_target_in_scope(jctx, tpl_scope, a.name) {
						suffix, err := _alloc_eq_brace_suffix(jctx.out_arena, jctx.new_name)
						if err == nil {
							ins_span := sp.from_bounds(a.span.end, a.span.end)
							_emit_span_edit(jctx.edits, jctx.sf, ins_span, suffix)
						}
					}
				} else {
					if a.expr != nil {
						_rename_walk_js_expr(jctx, a.expr)
					}
					for part in a.parts {
						if et, ok := part.(^svelte.Expression_Tag); ok && et != nil && et.expr != nil {
							_rename_walk_js_expr(jctx, et.expr)
						}
					}
				}

			case:
				if a.expr != nil {
					_rename_walk_js_expr(jctx, a.expr)
				}
				for part in a.parts {
					if et, ok := part.(^svelte.Expression_Tag); ok && et != nil && et.expr != nil {
						_rename_walk_js_expr(jctx, et.expr)
					}
				}
			}

		case ^svelte.Spread_Attr:
			if a != nil && a.expr != nil {
				_rename_walk_js_expr(jctx, a.expr)
			}

		case ^svelte.Attach_Tag:
			if a != nil && a.expr != nil {
				_rename_walk_js_expr(jctx, a.expr)
			}
		}
	}
}

// =============================================================================
// Mode 4C: Astro File Planning (Frontmatter + Template + `<script>`)
// =============================================================================

@(private = "file", require_results)
_rename_plan_astro_file :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	task: ^_Rename_File_Task,
	canonical: ^_Rename_Canonical_Sym,
	new_name: string,
	src_text: string,
	edits: ^[dynamic]_Rename_Raw_Edit,
	collisions: ^[dynamic]Rename_Collision,
) -> u32 {
	salloc := arena.allocator(scratch)
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, task.abs_path, src_text, {})
	if sf_err != nil {
		return 1
	}
	_ = source.line_index_ensure(&sf, salloc)

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, diag.Bag_Options{}, salloc)
	ares := astro.parse(scratch, &sf, &bag, astro.ASTRO_OPTIONS_DEFAULT)
	old_errs := _count_bag_errors(&bag, ares.has_errors)
	if ares.doc == nil {
		return old_errs
	}
	doc := ares.doc

	sem_res := astro.analyze(scratch, doc, &sf, nil, astro.Semantic_Options{
		check_directives = false,
		check_unused_css = false,
	})
	if sem_res.model == nil {
		return old_errs
	}

	// Process frontmatter + template expressions via `frontmatter_sem`.
	if sem_res.model.frontmatter_has_sem && sem_res.model.frontmatter_sem != nil {
		sem := sem_res.model.frontmatter_sem
		target_syms := make(map[syntax.Symbol_Id]struct{}, 8, salloc)
		ns_targets := make([dynamic]_Rename_NS_Target, 0, 4, salloc)

		if task.is_def_file && doc.frontmatter != nil && doc.frontmatter.program != nil {
			if sid, ok := _find_canonical_semantic_symbol(sem, doc.frontmatter.program.span, canonical); ok {
				target_syms[sid] = {}
			}
		}
		if doc.frontmatter != nil && doc.frontmatter.program != nil {
			if !_process_module_imports_and_reexports(&sf, task, doc.frontmatter.program, canonical, new_name, &target_syms, &ns_targets, edits, collisions) {
				return old_errs
			}
			_collect_dynamic_import_targets(out_arena, &sf, task, doc.frontmatter.program, canonical, new_name, &ns_targets, edits, salloc)
			if !_check_named_export_collisions(sem, &sf, task.rel_path, doc.frontmatter.program, &target_syms, new_name, collisions) {
				return old_errs
			}
		}
		if !_check_scope_collisions(sem, &sf, task.rel_path, &target_syms, new_name, collisions) {
			return old_errs
		}

		if len(target_syms) > 0 || len(ns_targets) > 0 || len(task.import_sites) > 0 {
			jctx := _Rename_JS_Walk_Ctx{
				out_arena    = out_arena,
				scratch      = scratch,
				sf           = &sf,
				sem          = sem,
				old_name     = canonical.name,
				export_name  = canonical.export_name if len(canonical.export_name) > 0 else canonical.name,
				new_name     = new_name,
				target_syms  = target_syms,
				ns_targets   = ns_targets[:],
				import_sites = task.import_sites[:],
				edits        = edits,
			}

			if doc.frontmatter != nil && doc.frontmatter.program != nil {
				_rename_walk_js_program(&jctx, doc.frontmatter.program)
			}

			Astro_Walk_State :: struct {
				jctx:           ^_Rename_JS_Walk_Ctx,
				template_scope: syntax.Scope_Id,
			}
			aws := Astro_Walk_State{
				jctx           = &jctx,
				template_scope = sem_res.model.template_scope,
			}

			av := astro.Visitor{
				user_data = &aws,
				enter = proc(v: ^astro.Visitor, node: astro.Node, depth: u32) -> astro.Walk_Action {
					_ = depth
					st := (^Astro_Walk_State)(v.user_data)
					jctx := st.jctx

					#partial switch n in node {
					case ^astro.Component:
						if n != nil {
							if !n.is_member_expr && n.name == jctx.old_name {
								if _name_resolves_to_target_in_scope(jctx, st.template_scope, n.name) {
									_emit_span_edit(jctx.edits, jctx.sf, n.name_span, jctx.new_name)
									if !n.is_self_closing && sp.is_valid(n.close_span) {
										if cspan, ok := _astro_close_tag_name_span(jctx.sf, n.close_span, n.name); ok {
											_emit_span_edit(jctx.edits, jctx.sf, cspan, jctx.new_name)
										}
									}
								}
							} else if n.is_member_expr {
								// M3: Handle Astro `<UI.OldBtn />` / `</UI.OldBtn>` member component tags!
								if dot := strings.index_byte(n.name, '.'); dot > 0 && dot + 1 < len(n.name) {
									ns_part := n.name[:dot]
									mem_part := n.name[dot + 1:]
									close_tag_span := sp.SPAN_NONE
									if !n.is_self_closing && sp.is_valid(n.close_span) {
										if cspan, ok := _astro_close_tag_name_span(jctx.sf, n.close_span, n.name); ok {
											close_tag_span = cspan
										}
									}
									_try_rename_member_tag(jctx, st.template_scope, ns_part, mem_part, n.name_span, close_tag_span)
								}
							}
							_rename_walk_astro_attrs(jctx, st.template_scope, n.attrs)
						}

					case ^astro.Element:
						if n != nil {
							_rename_walk_astro_attrs(jctx, st.template_scope, n.attrs)
						}

					case ^astro.Slot:
						if n != nil {
							_rename_walk_astro_attrs(jctx, st.template_scope, n.attrs)
						}

					case ^astro.Script_Block:
						if n != nil {
							_rename_walk_astro_attrs(jctx, st.template_scope, n.attrs)
						}

					case ^astro.Style_Block:
						if n != nil {
							_rename_walk_astro_attrs(jctx, st.template_scope, n.attrs)
						}

					case ^astro.Expression:
						if n != nil && n.expr != nil {
							_rename_walk_js_expr(jctx, n.expr)
						}
					}
					return .Continue
				},
			}
			astro.walk_document(doc, &av)
		}
	}

	// Also handle embedded client `<script>` blocks if they import or define the target!
	for sb, idx in doc.scripts {
		if sb == nil || sb.program == nil {
			continue
		}
		var_sem: ^semantic.Semantic
		if idx < len(sem_res.model.script_sems) && sem_res.model.script_sems[idx] != nil {
			var_sem = sem_res.model.script_sems[idx]
		} else {
			sr := semantic.analyze(scratch, sb.program, nil, semantic.Semantic_Options{skip_syntax_checks = true})
			sp_ptr, perr := arena.alloc_clone(scratch, sr.semantic)
			if perr != nil {
				continue
			}
			var_sem = sp_ptr
		}

		target_syms := make(map[syntax.Symbol_Id]struct{}, 4, salloc)
		ns_targets := make([dynamic]_Rename_NS_Target, 0, 2, salloc)
		// B8a: Only match canonical symbol if `sb.program.span` actually encloses `canonical.byte_start..byte_end`!
		if task.is_def_file {
			if sid, ok := _find_canonical_semantic_symbol(var_sem, sb.program.span, canonical); ok {
				target_syms[sid] = {}
			}
		}
		if !_process_module_imports_and_reexports(&sf, task, sb.program, canonical, new_name, &target_syms, &ns_targets, edits, collisions) {
			return old_errs
		}
		_collect_dynamic_import_targets(out_arena, &sf, task, sb.program, canonical, new_name, &ns_targets, edits, salloc)
		if !_check_scope_collisions(var_sem, &sf, task.rel_path, &target_syms, new_name, collisions) {
			return old_errs
		}
		if len(target_syms) > 0 || len(ns_targets) > 0 || len(task.import_sites) > 0 {
			jctx := _Rename_JS_Walk_Ctx{
				out_arena    = out_arena,
				scratch      = scratch,
				sf           = &sf,
				sem          = var_sem,
				old_name     = canonical.name,
				export_name  = canonical.export_name if len(canonical.export_name) > 0 else canonical.name,
				new_name     = new_name,
				target_syms  = target_syms,
				ns_targets   = ns_targets[:],
				import_sites = task.import_sites[:],
				edits        = edits,
			}
			_rename_walk_js_program(&jctx, sb.program)
		}
	}

	return old_errs
}

@(private = "file")
_rename_walk_astro_attrs :: proc(
	jctx: ^_Rename_JS_Walk_Ctx,
	tpl_scope: syntax.Scope_Id,
	attrs: []astro.Attr_Item,
) {
	for item in attrs {
		switch a in item {
		case ^astro.Attribute:
			if a != nil && a.expr != nil {
				_rename_walk_js_expr(jctx, a.expr)
			}
		case ^astro.Directive:
			if a != nil && a.expr != nil {
				_rename_walk_js_expr(jctx, a.expr)
			}
		case ^astro.Spread_Attribute:
			if a != nil && a.expr != nil {
				_rename_walk_js_expr(jctx, a.expr)
			}
		case ^astro.Shorthand_Attribute:
			if a == nil {
				continue
			}
			matched := false
			if a.expr != nil {
				if id, is_id := a.expr.(^ast.Ident_Ref); is_id && id != nil && _ident_ref_matches_target(jctx, id) {
					matched = true
				}
			} else if a.name == jctx.old_name && _name_resolves_to_target_in_scope(jctx, tpl_scope, a.name) {
				matched = true
			}
			if matched {
				expanded, err := _alloc_attr_shorthand_expand(jctx.out_arena, a.name, jctx.new_name)
				if err == nil {
					_emit_span_edit(jctx.edits, jctx.sf, a.span, expanded)
				}
			}
		case ^astro.Tag_Comment:
		}
	}
}

@(private = "file", require_results)
_astro_close_tag_name_span :: proc "contextless" (
	sf: ^source.Source_File,
	close_span: sp.Span,
	name: string,
) -> (sp.Span, bool) {
	if sf == nil || !sp.is_valid(close_span) || len(name) == 0 {
		return sp.SPAN_NONE, false
	}
	raw, ok := sp.slice(close_span, sf.text)
	if !ok {
		return sp.SPAN_NONE, false
	}
	idx := strings.index(raw, name)
	if idx < 0 {
		return sp.SPAN_NONE, false
	}
	start := close_span.start + u32(idx)
	end := start + u32(len(name))
	return sp.from_bounds(start, end), true
}

// =============================================================================
// Core JS/TS AST Walker & Shorthand Expansion Engine
// =============================================================================

@(private = "file")
_rename_walk_js_program :: proc(jctx: ^_Rename_JS_Walk_Ctx, prog: ^ast.Program) {
	if prog == nil {
		return
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, arena.allocator(jctx.scratch), jctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := _make_js_rename_visitor()
	ast.walk_program(prog, &v, &wctx)
}

@(private = "file")
_rename_walk_js_expr :: proc(jctx: ^_Rename_JS_Walk_Ctx, expr: ast.Expr) {
	if expr == nil {
		return
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, arena.allocator(jctx.scratch), jctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := _make_js_rename_visitor()
	ast.walk_expr(expr, &v, &wctx)
}

@(private = "file")
_rename_walk_js_stmt :: proc(jctx: ^_Rename_JS_Walk_Ctx, stmt: ast.Stmt) {
	if stmt == nil {
		return
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, arena.allocator(jctx.scratch), jctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := _make_js_rename_visitor()
	ast.walk_stmt(stmt, &v, &wctx)
}

@(private = "file")
_rename_walk_js_node :: proc(jctx: ^_Rename_JS_Walk_Ctx, node: ast.Ast_Node) {
	if ast.node_rawptr(node) == nil {
		return
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, arena.allocator(jctx.scratch), jctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := _make_js_rename_visitor()
	ast.walk_node(node, &v, &wctx)
}

@(private = "file")
_rename_walk_js_binding :: proc(jctx: ^_Rename_JS_Walk_Ctx, pat: ast.Binding_Pattern) {
	if pat == nil {
		return
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, arena.allocator(jctx.scratch), jctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := _make_js_rename_visitor()
	ast.walk_binding_pattern(pat, &v, &wctx)
}

@(private = "file")
_rename_walk_js_ts_type :: proc(jctx: ^_Rename_JS_Walk_Ctx, t: ast.Ts_Type) {
	if t == nil {
		return
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, arena.allocator(jctx.scratch), jctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := _make_js_rename_visitor()
	ast.walk_ts_type(t, &v, &wctx)
}

@(private = "file", require_results)
_make_js_rename_visitor :: proc "contextless" () -> ast.Visitor {
	return ast.Visitor{
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			jctx := (^_Rename_JS_Walk_Ctx)(ctx.user_data)

			#partial switch n in node {
			// Imports & `export ... from` are handled explicitly by `_process_module_imports_and_reexports`.
			case ^ast.Import_Declaration, ^ast.Export_From_Declaration:
				return .Skip_Children

			// Local named export: `export { foo }` -> `export { newName }`
			// or `export { foo as ext }` -> `export { newName as ext }`.
			case ^ast.Export_Named_Declaration:
				if n != nil {
					for spec in n.specifiers {
						if spec == nil {
							continue
						}
						if id, ok := spec.local.(^ast.Ident_Ref); ok && id != nil && _ident_ref_matches_target(jctx, id) {
							_emit_span_edit(jctx.edits, jctx.sf, id.span, jctx.new_name)
						}
					}
				}
				return .Skip_Children

			// Object literal shorthand: `{ foo }` -> `{ foo: newName }`!
			case ^ast.Object_Property:
				if n != nil && (.Shorthand in n.flags) {
					if id, ok := n.value.(^ast.Ident_Ref); ok && id != nil && _ident_ref_matches_target(jctx, id) {
						expanded, err := _alloc_colon_shorthand_expand(jctx.out_arena, id.name, jctx.new_name)
						if err == nil {
							_emit_span_edit(jctx.edits, jctx.sf, id.span, expanded)
						}
						return .Skip_Children
					}
				}

			// Destructuring pattern shorthand:
			// `const { foo } = obj` -> `const { foo: newName } = obj`
			// `const { foo = 1 } = obj` -> `const { foo: newName = 1 } = obj`
			// `let { foo } = $props()` -> `let { foo: newName } = $props()`
			case ^ast.Binding_Property:
				if n != nil && n.shorthand {
					if bi, ok := n.value.(^ast.Binding_Ident); ok && bi != nil && _sym_in_targets(jctx, bi.symbol_id) {
						expanded, err := _alloc_colon_shorthand_expand(jctx.out_arena, bi.name, jctx.new_name)
						if err == nil {
							_emit_span_edit(jctx.edits, jctx.sf, bi.span, expanded)
						}
						return .Skip_Children
					}
					if ap, ok := n.value.(^ast.Assignment_Pattern); ok && ap != nil {
						if bi, is_bi := ap.left.(^ast.Binding_Ident); is_bi && bi != nil && _sym_in_targets(jctx, bi.symbol_id) {
							expanded, err := _alloc_colon_shorthand_expand(jctx.out_arena, bi.name, jctx.new_name)
							if err == nil {
								_emit_span_edit(jctx.edits, jctx.sf, bi.span, expanded)
							}
							if ap.right != nil {
								_rename_walk_js_expr(jctx, ap.right)
							}
							return .Skip_Children
						}
					}
				}

			// Destructuring assignment shorthand: `({ foo } = obj)` -> `({ foo: newName } = obj)`.
			case ^ast.Assign_Target_Property_Ident:
				if n != nil && n.binding != nil && _ident_ref_matches_target(jctx, n.binding) {
					expanded, err := _alloc_colon_shorthand_expand(jctx.out_arena, n.binding.name, jctx.new_name)
					if err == nil {
						_emit_span_edit(jctx.edits, jctx.sf, n.binding.span, expanded)
					}
					if n.init != nil {
						_rename_walk_js_expr(jctx, n.init)
					}
					return .Skip_Children
				}

			// Namespace member access: `ns.oldName` -> `ns.newName`, and direct `(await import("./mod")).oldName`.
			case ^ast.Static_Member_Expr:
				if n != nil {
					if len(jctx.ns_targets) > 0 {
						if obj_id, ok := n.object.(^ast.Ident_Ref); ok && obj_id != nil {
							if _matches_ns_target(jctx, obj_id, n.property.name) {
								_emit_span_edit(jctx.edits, jctx.sf, n.property.span, jctx.new_name)
							}
						}
					}
					if len(jctx.import_sites) > 0 {
						eff_exp := jctx.export_name if len(jctx.export_name) > 0 else jctx.old_name
						if n.property.name == eff_exp {
							if spec, is_dyn := _await_import_static_spec(n.object); is_dyn && _has_matching_dynamic_site(jctx.import_sites, spec) {
								_emit_span_edit(jctx.edits, jctx.sf, n.property.span, jctx.new_name)
							}
						}
					}
				}

			// BUG-4A-3: TypeScript `import("./types").MyType` / `import("./types").Ns.MyType`!
			case ^ast.Ts_Import_Type:
				if n != nil && n.source != nil && n.qualifier != nil && len(jctx.import_sites) > 0 {
					if src_spec, ok := str.js_str_as_utf8(n.source.value); ok {
						for site in jctx.import_sites {
							if site.specifier != src_spec || site.is_namespace {
								continue
							}
							if !site.is_container_ns {
								if root_id := _ts_import_type_root_ident(n.qualifier); root_id != nil && root_id.name == site.imported_name {
									_emit_span_edit(jctx.edits, jctx.sf, root_id.span, jctx.new_name)
								}
							} else {
								if qn, is_qn := n.qualifier.(^ast.Ts_Import_Type_Qualified_Name); is_qn && qn != nil && qn.right != nil {
									if root_id := _ts_import_type_root_ident(qn.left); root_id != nil && root_id.name == site.imported_name && qn.right.name == jctx.old_name {
										_emit_span_edit(jctx.edits, jctx.sf, qn.right.span, jctx.new_name)
									}
								}
							}
						}
					}
				}

			// TypeScript namespace qualified type: `ns.OldType` -> `ns.NewType`.
			case ^ast.Ts_Qualified_Name:
				if n != nil && len(jctx.ns_targets) > 0 {
					if left_id, ok := n.left.(^ast.Ident_Ref); ok && left_id != nil {
						if _matches_ns_target(jctx, left_id, n.right.name) {
							_emit_span_edit(jctx.edits, jctx.sf, n.right.span, jctx.new_name)
						}
					}
				}

			// JSX element: handle matching closing tag `</OldComp>` alongside opening `<OldComp>`.
			case ^ast.Jsx_Element:
				if n != nil && n.has_closing {
					#partial switch open_name in n.opening_element.name {
					case ^ast.Ident_Ref:
						if open_name != nil && _ident_ref_matches_target(jctx, open_name) {
							if close_span, ok := _jsx_element_name_span(n.closing_element.name); ok {
								_emit_span_edit(jctx.edits, jctx.sf, close_span, jctx.new_name)
							}
						}
					case ^ast.Jsx_Member_Expression:
						if open_name != nil && len(jctx.ns_targets) > 0 {
							if obj_id, ok := open_name.object.(^ast.Ident_Ref); ok && obj_id != nil {
								if _matches_ns_target(jctx, obj_id, open_name.property.name) {
									_emit_span_edit(jctx.edits, jctx.sf, open_name.property.span, jctx.new_name)
									if cm, is_cm := n.closing_element.name.(^ast.Jsx_Member_Expression); is_cm && cm != nil {
										_emit_span_edit(jctx.edits, jctx.sf, cm.property.span, jctx.new_name)
									}
								}
							}
						}
					}
				} else if n != nil && len(jctx.ns_targets) > 0 {
					if open_m, ok := n.opening_element.name.(^ast.Jsx_Member_Expression); ok && open_m != nil {
						if obj_id, is_id := open_m.object.(^ast.Ident_Ref); is_id && obj_id != nil {
							if _matches_ns_target(jctx, obj_id, open_m.property.name) {
								_emit_span_edit(jctx.edits, jctx.sf, open_m.property.span, jctx.new_name)
							}
						}
					}
				}

			// Standard declaration binding site (`function foo`, `class foo`, `const foo`, `type foo`, `interface foo`, `enum foo`, `namespace foo`, etc.).
			case ^ast.Binding_Ident:
				if n != nil && _sym_in_targets(jctx, n.symbol_id) {
					_emit_span_edit(jctx.edits, jctx.sf, n.span, jctx.new_name)
				}

			// Standard resolved identifier reference (call, read, write, `new`, `extends`, `implements`, `export default foo`, `Ts_Type_Reference`, JSX opening tag, etc.).
			case ^ast.Ident_Ref:
				if n != nil && _ident_ref_matches_target(jctx, n) {
					_emit_span_edit(jctx.edits, jctx.sf, n.span, jctx.new_name)
				}
			}

			return .Continue
		},
	}
}

// =============================================================================
// Module Imports & Barrel Re-Exports Processor
// =============================================================================

@(private = "file", require_results)
_process_module_imports_and_reexports :: proc(
	sf: ^source.Source_File,
	task: ^_Rename_File_Task,
	prog: ^ast.Program,
	canonical: ^_Rename_Canonical_Sym,
	new_name: string,
	target_syms: ^map[syntax.Symbol_Id]struct{},
	ns_targets: ^[dynamic]_Rename_NS_Target,
	edits: ^[dynamic]_Rename_Raw_Edit,
	collisions: ^[dynamic]Rename_Collision,
) -> bool {
	if prog == nil {
		return true
	}

	// Collect existing exported names in this file for barrel collision checks.
	for stmt in prog.body {
		#partial switch s in stmt {
		case ^ast.Import_Declaration:
			if s == nil || s.source == nil {
				continue
			}
			imp_src_str, imp_src_ok := str.js_str_as_utf8(s.source.value)
			if !imp_src_ok {
				continue
			}
			for site in task.import_sites {
				if site.specifier != imp_src_str {
					continue
				}
				for spec_item in s.specifiers {
					switch spc in spec_item {
					case ^ast.Import_Specifier:
						if spc == nil || spc.local == nil || site.is_namespace {
							continue
						}
						imp_name := _module_export_name_str(spc.imported)
						if imp_name != site.imported_name {
							continue
						}
						if site.is_container_ns {
							// Importing parent namespace/enum whose member is being renamed:
							// do NOT rename the container import; register it in `ns_targets`!
							if !syntax.symbol_id_is_none(spc.local.symbol_id) {
								_, _ = append(ns_targets, _Rename_NS_Target{
									sym_id      = spc.local.symbol_id,
									member_name = canonical.name,
								})
							}
							continue
						}
						imp_span := _module_export_name_span(spc.imported)
						loc_span := spc.local.span
						if imp_span == loc_span {
							// Shorthand `import { oldName } from "./mod"` -> rename specifier AND local binding!
							_emit_span_edit(edits, sf, loc_span, new_name)
							if !syntax.symbol_id_is_none(spc.local.symbol_id) {
								target_syms[spc.local.symbol_id] = {}
							}
						} else {
							// Aliased `import { oldName as localAlias } from "./mod"` -> rename ONLY imported name!
							_emit_module_export_name_edit(edits, sf, spc.imported, new_name)
						}

					case ^ast.Import_Namespace_Specifier:
						if spc == nil || spc.local == nil || !site.is_namespace {
							continue
						}
						if !syntax.symbol_id_is_none(spc.local.symbol_id) {
							_, _ = append(ns_targets, _Rename_NS_Target{
								sym_id      = spc.local.symbol_id,
								member_name = canonical.export_name if len(canonical.export_name) > 0 else canonical.name,
							})
						}

					case ^ast.Import_Default_Specifier:
						// Default import (`import myFn from "./mod"`): NEVER rename arbitrary local name!
					}
				}
			}

		case ^ast.Export_From_Declaration:
			if s == nil || s.source == nil {
				continue
			}
			exp_src_str, exp_src_ok := str.js_str_as_utf8(s.source.value)
			if !exp_src_ok {
				continue
			}
			for site in task.reexport_sites {
				if site.specifier != exp_src_str {
					continue
				}
				for spec in s.specifiers {
					if spec == nil {
						continue
					}
					loc_name := _module_export_name_str(spec.local)
					if loc_name != site.imported_name {
						continue
					}
					loc_span := _module_export_name_span(spec.local)
					exp_span := _module_export_name_span(spec.exported)

					// If unaliased (`export { oldName } from "./a"`), the barrel's exported name changes to `new_name` —
					// verify no duplicate export named `new_name` already exists in this barrel!
					if loc_span == exp_span {
						if dup_span, has_dup := _find_existing_export_name_in_program(prog, new_name, spec); has_dup {
							ln, col := _span_start_line_col(sf, dup_span)
							_, _ = append(collisions, Rename_Collision{
								rel_path = task.rel_path,
								line     = ln,
								col      = col,
								reason   = "exported symbol already exists in module",
							})
							return false
						}
					}

					// Replace `spec.local`:
					// - `export { foo } from "./a"` -> `export { newName } from "./a"`
					// - `export { foo as alias } from "./a"` -> `export { newName as alias } from "./a"`
					_emit_module_export_name_edit(edits, sf, spec.local, new_name)
				}
			}
		}
	}

	return true
}

@(private = "file", require_results)
_ts_import_type_root_ident :: proc "contextless" (q: ast.Ts_Import_Type_Qualifier) -> ^ast.Ident_Name {
	cur := q
	for _ in 0 ..< 16 {
		switch n in cur {
		case ^ast.Ident_Name:
			return n
		case ^ast.Ts_Import_Type_Qualified_Name:
			if n == nil {
				return nil
			}
			cur = n.left
		case:
			return nil
		}
	}
	return nil
}

@(private = "file", require_results)
_import_expr_static_spec :: proc "contextless" (expr: ast.Expr) -> (string, bool) {
	u := _unwrap_simple_expr(expr)
	ie, is_ie := u.(^ast.Import_Expr)
	if !is_ie || ie == nil {
		return "", false
	}
	src := _unwrap_simple_expr(ie.source)
	#partial switch s in src {
	case ^ast.String_Literal:
		if s != nil {
			return str.js_str_as_utf8(s.value)
		}
	case ^ast.Template_Literal:
		if s != nil && len(s.expressions) == 0 && len(s.quasis) == 1 && !(.Cooked_Invalid in s.quasis[0].flags) {
			return str.js_str_as_utf8(s.quasis[0].cooked)
		}
	}
	return "", false
}

@(private = "file", require_results)
_await_import_static_spec :: proc "contextless" (expr: ast.Expr) -> (string, bool) {
	u := _unwrap_simple_expr(expr)
	aw, is_aw := u.(^ast.Await_Expr)
	if !is_aw || aw == nil {
		return "", false
	}
	return _import_expr_static_spec(aw.argument)
}

@(private = "file", require_results)
_has_matching_dynamic_site :: proc "contextless" (sites: []_Rename_Import_Site, spec: string) -> bool {
	for site in sites {
		if site.specifier == spec && (site.is_dynamic || site.is_namespace) && !site.is_container_ns {
			return true
		}
	}
	return false
}

// BUG-4A-4: Recognize `const mod = await import("./math")`, `const { add } = await import("./math")`,
// and `import("./math").then(mod => mod.add(...))` as dynamic namespace bindings!
@(private = "file")
_collect_dynamic_import_targets :: proc(
	out_arena: ^arena.Arena,
	sf: ^source.Source_File,
	task: ^_Rename_File_Task,
	prog: ^ast.Program,
	canonical: ^_Rename_Canonical_Sym,
	new_name: string,
	ns_targets: ^[dynamic]_Rename_NS_Target,
	edits: ^[dynamic]_Rename_Raw_Edit,
	alloc: mem.Allocator,
) {
	if prog == nil || len(task.import_sites) == 0 {
		return
	}
	has_dyn := false
	for site in task.import_sites {
		if (site.is_dynamic || site.is_namespace) && !site.is_container_ns {
			has_dyn = true
			break
		}
	}
	if !has_dyn {
		return
	}

	eff_member := canonical.export_name if len(canonical.export_name) > 0 else canonical.name

	Ctx :: struct {
		out_arena:    ^arena.Arena,
		sf:           ^source.Source_File,
		import_sites: []_Rename_Import_Site,
		member_name:  string,
		new_name:     string,
		ns_targets:   ^[dynamic]_Rename_NS_Target,
		edits:        ^[dynamic]_Rename_Raw_Edit,
	}
	c := Ctx{
		out_arena    = out_arena,
		sf           = sf,
		import_sites = task.import_sites[:],
		member_name  = eff_member,
		new_name     = new_name,
		ns_targets   = ns_targets,
		edits        = edits,
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &c)
	defer ast.walk_ctx_destroy(&wctx)

	v := ast.Visitor{
		kind_filter = {.Variable_Declarator, .Call_Expr},
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			s := (^Ctx)(ctx.user_data)
			#partial switch n in node {
			case ^ast.Variable_Declarator:
				if n == nil || n.init == nil {
					return .Continue
				}
				spec, is_await_imp := _await_import_static_spec(n.init)
				if !is_await_imp || !_has_matching_dynamic_site(s.import_sites, spec) {
					return .Continue
				}
				#partial switch b in n.binding {
				case ^ast.Binding_Ident:
					if b != nil && !syntax.symbol_id_is_none(b.symbol_id) {
						_, _ = append(s.ns_targets, _Rename_NS_Target{
							sym_id      = b.symbol_id,
							member_name = s.member_name,
						})
					}
				case ^ast.Object_Pattern:
					_rename_object_pattern_prop(s.out_arena, s.sf, b, s.member_name, s.new_name, s.edits)
				}

			case ^ast.Call_Expr:
				if n == nil || len(n.arguments) == 0 {
					return .Continue
				}
				mem, is_mem := _unwrap_simple_expr(n.callee).(^ast.Static_Member_Expr)
				if !is_mem || mem == nil || mem.property.name != "then" {
					return .Continue
				}
				spec, is_imp := _import_expr_static_spec(mem.object)
				if !is_imp || !_has_matching_dynamic_site(s.import_sites, spec) {
					return .Continue
				}
				arg0, ok0 := ast.argument_as_expr(n.arguments[0])
				if !ok0 {
					return .Continue
				}
				params: ^ast.Formal_Parameters
				#partial switch cb in _unwrap_simple_expr(arg0) {
				case ^ast.Arrow_Function_Expr:
					if cb != nil {
						params = cb.params
					}
				case ^ast.Function_Node:
					if cb != nil {
						params = cb.params
					}
				}
				if params != nil && len(params.items) > 0 {
					if bi := _param_binding_ident(params.items[0].pattern); bi != nil && !syntax.symbol_id_is_none(bi.symbol_id) {
						_, _ = append(s.ns_targets, _Rename_NS_Target{
							sym_id      = bi.symbol_id,
							member_name = s.member_name,
						})
					} else {
						_rename_object_pattern_prop(s.out_arena, s.sf, params.items[0].pattern, s.member_name, s.new_name, s.edits)
					}
				}
			}
			return .Continue
		},
	}
	ast.walk_program(prog, &v, &wctx)
}

// B7a: Refuse unaliased `export { foo }` if renaming `foo -> new_name` creates a duplicate export!
@(private = "file", require_results)
_check_named_export_collisions :: proc(
	sem: ^semantic.Semantic,
	sf: ^source.Source_File,
	rel_path: string,
	prog: ^ast.Program,
	target_syms: ^map[syntax.Symbol_Id]struct{},
	new_name: string,
	collisions: ^[dynamic]Rename_Collision,
) -> bool {
	if sem == nil || prog == nil || len(target_syms) == 0 {
		return true
	}
	for stmt in prog.body {
		#partial switch s in stmt {
		case ^ast.Export_Named_Declaration:
			if s == nil {
				continue
			}
			for spc in s.specifiers {
				if spc == nil {
					continue
				}
				id, is_id := spc.local.(^ast.Ident_Ref)
				if !is_id || id == nil || syntax.reference_id_is_none(id.reference_id) {
					continue
				}
				sid := semantic.scoping_reference_symbol(&sem.scoping, id.reference_id)
				if _, ok := target_syms[sid]; !ok {
					continue
				}
				if _module_export_name_span(spc.local) == _module_export_name_span(spc.exported) {
					if dup_span, has_dup := _find_existing_export_name_in_program(prog, new_name, spc); has_dup {
						ln, col := _span_start_line_col(sf, dup_span)
						_, _ = append(collisions, Rename_Collision{
							rel_path = rel_path,
							line     = ln,
							col      = col,
							reason   = "exported symbol already exists in module",
						})
						return false
					}
				}
			}
		case ^ast.Export_Declaration:
			// Also check direct `export function foo` when `export { other as bar }` already exports `bar`!
			if s == nil {
				continue
			}
			decl_sid := syntax.SYMBOL_ID_NONE
			#partial switch d in s.declaration {
			case ^ast.Function_Node:
				if d != nil && d.name != nil {
					decl_sid = d.name.symbol_id
				}
			case ^ast.Class_Node:
				if d != nil && d.name != nil {
					decl_sid = d.name.symbol_id
				}
			case ^ast.Ts_Interface_Declaration:
				if d != nil && d.name != nil {
					decl_sid = d.name.symbol_id
				}
			case ^ast.Ts_Type_Alias_Declaration:
				if d != nil && d.name != nil {
					decl_sid = d.name.symbol_id
				}
			case ^ast.Ts_Enum_Declaration:
				if d != nil && d.name != nil {
					decl_sid = d.name.symbol_id
				}
			case ^ast.Variable_Declaration:
				if d != nil {
					for &vd in d.declarations {
						if bi, ok := vd.binding.(^ast.Binding_Ident); ok && bi != nil {
							if _, in_t := target_syms[bi.symbol_id]; in_t {
								decl_sid = bi.symbol_id
								break
							}
						}
					}
				}
			}
			if !syntax.symbol_id_is_none(decl_sid) {
				if _, in_t := target_syms[decl_sid]; in_t {
					if dup_span, has_dup := _find_existing_export_name_in_program(prog, new_name, nil); has_dup {
						ln, col := _span_start_line_col(sf, dup_span)
						_, _ = append(collisions, Rename_Collision{
							rel_path = rel_path,
							line     = ln,
							col      = col,
							reason   = "exported symbol already exists in module",
						})
						return false
					}
				}
			}
		}
	}
	return true
}

// B9d: Find enclosing `namespace Outer { ... }` for a member symbol and register `Outer` in `ns_targets`.
@(private = "file")
_add_enclosing_namespace_target :: proc(
	prog: ^ast.Program,
	canonical: ^_Rename_Canonical_Sym,
	ns_targets: ^[dynamic]_Rename_NS_Target,
	alloc: mem.Allocator,
) {
	NS_Find_Ctx :: struct {
		target_start: u32,
		target_end:   u32,
		parent_name:  string,
		best_sid:     syntax.Symbol_Id,
		best_size:    u32,
	}
	nctx := NS_Find_Ctx{
		target_start = canonical.byte_start,
		target_end   = canonical.byte_end,
		parent_name  = canonical.parent_name,
		best_sid     = syntax.SYMBOL_ID_NONE,
		best_size    = max(u32),
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &nctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := ast.Visitor{
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			c := (^NS_Find_Ctx)(ctx.user_data)
			if mod, ok := node.(^ast.Ts_Module_Declaration); ok && mod != nil {
				if mod.span.start <= c.target_start && c.target_end <= mod.span.end {
					if id, is_id := mod.name.(^ast.Binding_Ident); is_id && id != nil && id.name == c.parent_name {
						sz := mod.span.end - mod.span.start
						if sz < c.best_size && !syntax.symbol_id_is_none(id.symbol_id) {
							c.best_size = sz
							c.best_sid = id.symbol_id
						}
					}
				}
			}
			return .Continue
		},
	}
	ast.walk_program(prog, &v, &wctx)

	if !syntax.symbol_id_is_none(nctx.best_sid) {
		_, _ = append(ns_targets, _Rename_NS_Target{
			sym_id      = nctx.best_sid,
			member_name = canonical.name,
		})
	}
}

@(private = "file", require_results)
_find_existing_export_name_in_program :: proc "contextless" (
	prog: ^ast.Program,
	target_export_name: string,
	skip_spec: ^ast.Export_Specifier,
) -> (sp.Span, bool) {
	if prog == nil {
		return sp.SPAN_NONE, false
	}
	for stmt in prog.body {
		#partial switch s in stmt {
		case ^ast.Export_Named_Declaration:
			if s == nil {
				continue
			}
			for spc in s.specifiers {
				if spc == nil || spc == skip_spec {
					continue
				}
				if _module_export_name_str(spc.exported) == target_export_name {
					return _module_export_name_span(spc.exported), true
				}
			}
		case ^ast.Export_From_Declaration:
			if s == nil {
				continue
			}
			for spc in s.specifiers {
				if spc == nil || spc == skip_spec {
					continue
				}
				if _module_export_name_str(spc.exported) == target_export_name {
					return _module_export_name_span(spc.exported), true
				}
			}
		case ^ast.Export_Declaration:
			if s == nil {
				continue
			}
			#partial switch d in s.declaration {
			case ^ast.Function_Node:
				if d != nil && d.name != nil && d.name.name == target_export_name {
					return d.name.span, true
				}
			case ^ast.Class_Node:
				if d != nil && d.name != nil && d.name.name == target_export_name {
					return d.name.span, true
				}
			case ^ast.Ts_Interface_Declaration:
				if d != nil && d.name != nil && d.name.name == target_export_name {
					return d.name.span, true
				}
			case ^ast.Ts_Type_Alias_Declaration:
				if d != nil && d.name != nil && d.name.name == target_export_name {
					return d.name.span, true
				}
			case ^ast.Ts_Enum_Declaration:
				if d != nil && d.name != nil && d.name.name == target_export_name {
					return d.name.span, true
				}
			case ^ast.Variable_Declaration:
				if d != nil {
					for &decl in d.declarations {
						if bi, ok := decl.binding.(^ast.Binding_Ident); ok && bi != nil && bi.name == target_export_name {
							return bi.span, true
						}
					}
				}
			}
		}
	}
	return sp.SPAN_NONE, false
}

// =============================================================================
// 3-Part Lexical Scope Collision & Shadowing Detector (Capture-Avoiding Rename)
// =============================================================================

@(private = "file", require_results)
_check_scope_collisions :: proc(
	sem: ^semantic.Semantic,
	sf: ^source.Source_File,
	rel_path: string,
	target_syms: ^map[syntax.Symbol_Id]struct{},
	new_name: string,
	collisions: ^[dynamic]Rename_Collision,
) -> bool {
	if sem == nil || len(target_syms) == 0 {
		return true
	}
	sc := &sem.scoping

	for sym_id in target_syms {
		if syntax.symbol_id_is_none(sym_id) {
			continue
		}
		decl_scope := semantic.scoping_symbol_scope(sc, sym_id)
		if syntax.scope_id_is_none(decl_scope) {
			continue
		}

		// Check 1: Same-scope redeclaration — `new_name` is already bound in `decl_scope`.
		if existing, found := semantic.find_binding_str(sc, decl_scope, new_name); found && existing != sym_id {
			espan := semantic.scoping_symbol_span(sc, existing)
			ln, col := _span_start_line_col(sf, espan)
			_, _ = append(collisions, Rename_Collision{
				rel_path = rel_path,
				line     = ln,
				col      = col,
				reason   = "identifier already declared in the same scope",
			})
			return false
		}

		// Check 1b (B9a): Catch clause parameter collision (`try {} catch (bar) { const foo = 1; }`).
		// In ECMAScript, a lexical declaration in the catch block body cannot share a name with the catch parameter!
		parent_scope := semantic.scoping_scope_parent(sc, decl_scope)
		if !syntax.scope_id_is_none(parent_scope) && (.Catch_Clause in semantic.scoping_scope_flags(sc, parent_scope)) {
			if existing, found := semantic.find_binding_str(sc, parent_scope, new_name); found && existing != sym_id {
				espan := semantic.scoping_symbol_span(sc, existing)
				ln, col := _span_start_line_col(sf, espan)
				_, _ = append(collisions, Rename_Collision{
					rel_path = rel_path,
					line     = ln,
					col      = col,
					reason   = "identifier collides with enclosing catch parameter",
				})
				return false
			}
		}

		// Check 1c (B9a): Hoisted `var` collision with block-scoped descendant (`function f() { { let bar = 2; var foo = 1; } }`).
		// A `var` declaration hoists to `decl_scope` and is a SyntaxError if a block-scoped `let`/`const`
		// with the same name exists in any block scope enclosing the `var` (or inside the same function scope).
		sym_flags := semantic.scoping_symbol_flags(sc, sym_id)
		if .Function_Scoped_Variable in sym_flags {
			sym_count_h := semantic.scoping_symbol_count(sc)
			for other_idx in u32(0) ..< sym_count_h {
				other_id := syntax.Symbol_Id(other_idx)
				if other_id == sym_id || semantic.scoping_symbol_name(sc, other_id) != new_name {
					continue
				}
				oflags := semantic.scoping_symbol_flags(sc, other_id)
				if !(.Block_Scoped_Variable in oflags || .Const_Variable in oflags || .Class in oflags) {
					continue
				}
				other_scope := semantic.scoping_symbol_scope(sc, other_id)
				if _scope_is_same_var_hoist_descendant(sc, decl_scope, other_scope) {
					ospan := semantic.scoping_symbol_span(sc, other_id)
					ln, col := _span_start_line_col(sf, ospan)
					_, _ = append(collisions, Rename_Collision{
						rel_path = rel_path,
						line     = ln,
						col      = col,
						reason   = "hoisted var declaration collides with block-scoped declaration in same function scope",
					})
					return false
				}
			}
		}

		// Check 2: Inner-scope capture — a reference to `sym_id` sits in a descendant scope
		// that has an intervening binding named `new_name`, which would capture the renamed reference.
		refs := semantic.scoping_symbol_resolved_references(sc, sym_id)
		for ref_id in refs {
			ref_scope := semantic.scoping_reference_scope(sc, ref_id)
			cur := ref_scope
			for !syntax.scope_id_is_none(cur) && cur != decl_scope {
				if blocker, found := semantic.find_binding_str(sc, cur, new_name); found && blocker != sym_id {
					bspan := semantic.scoping_symbol_span(sc, blocker)
					ln, col := _span_start_line_col(sf, bspan)
					_, _ = append(collisions, Rename_Collision{
						rel_path = rel_path,
						line     = ln,
						col      = col,
						reason   = "renamed reference would be shadowed by an existing inner declaration",
					})
					return false
				}
				cur = semantic.scoping_scope_parent(sc, cur)
			}
		}

		// Check 3: Outer-reference capture — renaming `sym_id` in `decl_scope` to `new_name`
		// would capture an existing reference inside `decl_scope` (or a child scope) that currently
		// resolves to an OUTER symbol (or global/unresolved) named `new_name`!
		// 3a. Check all existing resolved symbols named `new_name` declared in an ancestor scope of `decl_scope`.
		sym_count := semantic.scoping_symbol_count(sc)
		for other_idx in u32(0) ..< sym_count {
			other_id := syntax.Symbol_Id(other_idx)
			if other_id == sym_id {
				continue
			}
			if semantic.scoping_symbol_name(sc, other_id) != new_name {
				continue
			}
			other_scope := semantic.scoping_symbol_scope(sc, other_id)
			if !_scope_is_strict_ancestor(sc, other_scope, decl_scope) {
				continue
			}
			other_refs := semantic.scoping_symbol_resolved_references(sc, other_id)
			for oref_id in other_refs {
				oref_scope := semantic.scoping_reference_scope(sc, oref_id)
				if _scope_hits_target_before_stop(sc, oref_scope, decl_scope, other_scope, new_name) {
					ospan := semantic.scoping_symbol_span(sc, other_id)
					ln, col := _span_start_line_col(sf, ospan)
					_, _ = append(collisions, Rename_Collision{
						rel_path = rel_path,
						line     = ln,
						col      = col,
						reason   = "renaming would shadow an outer declaration referenced in this scope",
					})
					return false
				}
			}
		}

		// 3b. Check unresolved (global) references to `new_name` (e.g. `console`, `Error`, `fetch`).
		unres_refs := semantic.scoping_root_unresolved_str(sc, new_name)
		for uref_id in unres_refs {
			uref_scope := semantic.scoping_reference_scope(sc, uref_id)
			if _scope_hits_target_before_stop(sc, uref_scope, decl_scope, syntax.SCOPE_ID_NONE, new_name) {
				dspan := semantic.scoping_symbol_span(sc, sym_id)
				ln, col := _span_start_line_col(sf, dspan)
				_, _ = append(collisions, Rename_Collision{
					rel_path = rel_path,
					line     = ln,
					col      = col,
					reason   = "renaming would shadow a global/outer reference to the new name in this scope",
				})
				return false
			}
		}
	}

	return true
}

@(private = "file", require_results)
_scope_is_same_var_hoist_descendant :: proc "contextless" (
	sc: ^semantic.Scoping,
	hoist_scope: syntax.Scope_Id,
	candidate_desc: syntax.Scope_Id,
) -> bool {
	if syntax.scope_id_is_none(hoist_scope) || syntax.scope_id_is_none(candidate_desc) || candidate_desc == hoist_scope {
		return false
	}
	cur := candidate_desc
	for !syntax.scope_id_is_none(cur) {
		if cur == hoist_scope {
			return true
		}
		flags := semantic.scoping_scope_flags(sc, cur)
		// Stop if we cross a function / static-block var hoist boundary!
		if .Function in flags || .Class_Static_Block in flags {
			return false
		}
		cur = semantic.scoping_scope_parent(sc, cur)
	}
	return false
}

@(private = "file", require_results)
_scope_is_strict_ancestor :: proc "contextless" (
	sc: ^semantic.Scoping,
	candidate_ancestor: syntax.Scope_Id,
	descendant: syntax.Scope_Id,
) -> bool {
	if syntax.scope_id_is_none(candidate_ancestor) || syntax.scope_id_is_none(descendant) {
		return false
	}
	cur := semantic.scoping_scope_parent(sc, descendant)
	for !syntax.scope_id_is_none(cur) {
		if cur == candidate_ancestor {
			return true
		}
		cur = semantic.scoping_scope_parent(sc, cur)
	}
	return false
}

// Return true iff walking up from `start_scope` reaches `target_scope` before hitting `stop_scope`
// (and without encountering an intervening binding for `name`).
@(private = "file", require_results)
_scope_hits_target_before_stop :: proc(
	sc: ^semantic.Scoping,
	start_scope: syntax.Scope_Id,
	target_scope: syntax.Scope_Id,
	stop_scope: syntax.Scope_Id,
	name: string,
) -> bool {
	cur := start_scope
	for !syntax.scope_id_is_none(cur) && cur != stop_scope {
		if cur == target_scope {
			return true
		}
		if _, has_inner := semantic.find_binding_str(sc, cur, name); has_inner {
			return false
		}
		cur = semantic.scoping_scope_parent(sc, cur)
	}
	return false
}

// =============================================================================
// Semantic Lookup & Utility Helpers
// =============================================================================

@(private = "file", require_results)
_find_canonical_semantic_symbol :: proc(
	sem: ^semantic.Semantic,
	prog_span: sp.Span,
	canonical: ^_Rename_Canonical_Sym,
) -> (syntax.Symbol_Id, bool) {
	if sem == nil {
		return syntax.SYMBOL_ID_NONE, false
	}
	// B8a: Never match a symbol in an unrelated program region (e.g. Astro client `<script>` vs frontmatter!).
	if sp.is_valid(prog_span) && (canonical.byte_end < prog_span.start || canonical.byte_start > prog_span.end) {
		return syntax.SYMBOL_ID_NONE, false
	}
	sc := &sem.scoping
	count := semantic.scoping_symbol_count(sc)
	best_id := syntax.SYMBOL_ID_NONE
	best_dist := max(u64)

	for i in u32(0) ..< count {
		sid := syntax.Symbol_Id(i)
		if semantic.scoping_symbol_name(sc, sid) != canonical.name {
			continue
		}
		sspan := semantic.scoping_symbol_span(sc, sid)
		if _span_within_range(sspan, canonical.byte_start, canonical.byte_end) {
			dist := u64(sspan.start - canonical.byte_start)
			if dist < best_dist {
				best_dist = dist
				best_id = sid
			}
			continue
		}
		// Check redeclarations chain (merged TS declarations / overloads).
		rid := semantic.scoping_symbol_redecl_head(sc, sid)
		for !syntax.redeclaration_id_is_none(rid) {
			redecl, ok := semantic.scoping_redeclaration(sc, rid)
			if !ok {
				break
			}
			if _span_within_range(redecl.span, canonical.byte_start, canonical.byte_end) {
				dist := u64(redecl.span.start - canonical.byte_start)
				if dist < best_dist {
					best_dist = dist
					best_id = sid
				}
				break
			}
			rid = redecl.next
		}
	}

	if !syntax.symbol_id_is_none(best_id) {
		return best_id, true
	}

	// Fallback ONLY when `prog_span` strictly encloses the canonical byte range!
	if count > 0 && sp.is_valid(prog_span) && prog_span.start <= canonical.byte_start && canonical.byte_end <= prog_span.end {
		root_scope := syntax.Scope_Id(0)
		if sid, ok := semantic.find_binding_str(sc, root_scope, canonical.name); ok {
			return sid, true
		}
	}

	return syntax.SYMBOL_ID_NONE, false
}

@(private = "file", require_results)
_find_symbol_by_name_in_scopes :: proc(
	sem: ^semantic.Semantic,
	name: string,
	scopes: []syntax.Scope_Id,
) -> (syntax.Symbol_Id, bool) {
	if sem == nil {
		return syntax.SYMBOL_ID_NONE, false
	}
	for sc_id in scopes {
		if syntax.scope_id_is_none(sc_id) {
			continue
		}
		if sid, ok := semantic.find_binding_str(&sem.scoping, sc_id, name); ok {
			return sid, true
		}
	}
	return syntax.SYMBOL_ID_NONE, false
}

@(private = "file", require_results)
_span_within_range :: proc "contextless" (s: sp.Span, start: u32, end: u32) -> bool {
	return sp.is_valid(s) && s.start >= start && s.end <= end
}

@(private = "file", require_results)
_sym_in_targets :: proc(jctx: ^_Rename_JS_Walk_Ctx, sid: syntax.Symbol_Id) -> bool {
	if syntax.symbol_id_is_none(sid) {
		return false
	}
	_, ok := jctx.target_syms[sid]
	return ok
}

@(private = "file", require_results)
_ident_ref_matches_target :: proc(jctx: ^_Rename_JS_Walk_Ctx, id: ^ast.Ident_Ref) -> bool {
	if id == nil || jctx.sem == nil || syntax.reference_id_is_none(id.reference_id) {
		return false
	}
	sid := semantic.scoping_reference_symbol(&jctx.sem.scoping, id.reference_id)
	return _sym_in_targets(jctx, sid)
}

@(private = "file", require_results)
_matches_ns_target :: proc(jctx: ^_Rename_JS_Walk_Ctx, obj_id: ^ast.Ident_Ref, member_name: string) -> bool {
	if obj_id == nil || jctx.sem == nil || syntax.reference_id_is_none(obj_id.reference_id) {
		return false
	}
	sid := semantic.scoping_reference_symbol(&jctx.sem.scoping, obj_id.reference_id)
	if syntax.symbol_id_is_none(sid) {
		return false
	}
	for nt in jctx.ns_targets {
		if nt.sym_id == sid && nt.member_name == member_name {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_name_resolves_to_target_in_scope :: proc(
	jctx: ^_Rename_JS_Walk_Ctx,
	start_scope: syntax.Scope_Id,
	name: string,
) -> bool {
	if jctx.sem == nil || len(name) == 0 {
		return false
	}
	sc := &jctx.sem.scoping
	cur := start_scope
	if syntax.scope_id_is_none(cur) && semantic.scoping_scope_count(sc) > 0 {
		cur = syntax.Scope_Id(0)
	}
	for !syntax.scope_id_is_none(cur) {
		if sid, found := semantic.find_binding_str(sc, cur, name); found {
			return _sym_in_targets(jctx, sid)
		}
		cur = semantic.scoping_scope_parent(sc, cur)
	}
	return false
}

@(private = "file", require_results)
_span_overlaps_target_sym :: proc(
	jctx: ^_Rename_JS_Walk_Ctx,
	span: sp.Span,
	canonical: ^_Rename_Canonical_Sym,
) -> bool {
	if !sp.is_valid(span) {
		return false
	}
	if canonical != nil && span.start >= canonical.byte_start && span.end <= canonical.byte_end {
		return true
	}
	if jctx.sem != nil {
		for sid in jctx.target_syms {
			ss := semantic.scoping_symbol_span(&jctx.sem.scoping, sid)
			if ss == span {
				return true
			}
		}
	}
	return false
}

@(private = "file")
_try_rename_member_tag :: proc(
	jctx: ^_Rename_JS_Walk_Ctx,
	tpl_scope: syntax.Scope_Id,
	ns_name: string,
	member_name: string,
	open_span: sp.Span,
	close_span: sp.Span,
) {
	if jctx.sem == nil || len(jctx.ns_targets) == 0 {
		return
	}
	sc := &jctx.sem.scoping
	cur := tpl_scope
	ns_sid := syntax.SYMBOL_ID_NONE
	for !syntax.scope_id_is_none(cur) {
		if sid, found := semantic.find_binding_str(sc, cur, ns_name); found {
			ns_sid = sid
			break
		}
		cur = semantic.scoping_scope_parent(sc, cur)
	}
	if syntax.symbol_id_is_none(ns_sid) {
		return
	}
	matched := false
	for nt in jctx.ns_targets {
		if nt.sym_id == ns_sid && nt.member_name == member_name {
			matched = true
			break
		}
	}
	if !matched {
		return
	}
	if mspan, ok := _member_tail_span(jctx.sf, open_span, member_name); ok {
		_emit_span_edit(jctx.edits, jctx.sf, mspan, jctx.new_name)
	}
	if sp.is_valid(close_span) {
		if mspan, ok := _member_tail_span(jctx.sf, close_span, member_name); ok {
			_emit_span_edit(jctx.edits, jctx.sf, mspan, jctx.new_name)
		}
	}
}

@(private = "file", require_results)
_member_tail_span :: proc "contextless" (sf: ^source.Source_File, full_span: sp.Span, member: string) -> (sp.Span, bool) {
	raw, ok := sp.slice(full_span, sf.text)
	if !ok {
		return sp.SPAN_NONE, false
	}
	dot := strings.index_byte(raw, '.')
	if dot < 0 || dot + 1 + len(member) > len(raw) {
		return sp.SPAN_NONE, false
	}
	sub := raw[dot + 1:]
	if len(sub) < len(member) || sub[:len(member)] != member {
		return sp.SPAN_NONE, false
	}
	start := full_span.start + u32(dot + 1)
	return sp.from_bounds(start, start + u32(len(member))), true
}

@(private = "file", require_results)
_jsx_element_name_span :: proc "contextless" (name: ast.Jsx_Element_Name) -> (sp.Span, bool) {
	#partial switch n in name {
	case ast.Jsx_Identifier:
		return n.span, sp.is_valid(n.span)
	case ^ast.Ident_Ref:
		if n != nil {
			return n.span, sp.is_valid(n.span)
		}
	}
	return sp.SPAN_NONE, false
}

@(private = "file", require_results)
_module_export_name_str :: proc "contextless" (m: ast.Module_Export_Name) -> string {
	switch n in m {
	case ^ast.Ident_Name:
		return n.name if n != nil else ""
	case ^ast.Ident_Ref:
		return n.name if n != nil else ""
	case ^ast.String_Literal:
		if n != nil {
			if s, ok := str.js_str_as_utf8(n.value); ok {
				return s
			}
		}
		return ""
	}
	return ""
}

@(private = "file", require_results)
_module_export_name_span :: proc "contextless" (m: ast.Module_Export_Name) -> sp.Span {
	switch n in m {
	case ^ast.Ident_Name:
		return n.span if n != nil else sp.SPAN_NONE
	case ^ast.Ident_Ref:
		return n.span if n != nil else sp.SPAN_NONE
	case ^ast.String_Literal:
		return n.span if n != nil else sp.SPAN_NONE
	}
	return sp.SPAN_NONE
}

@(private = "file")
_emit_module_export_name_edit :: proc(
	edits: ^[dynamic]_Rename_Raw_Edit,
	sf: ^source.Source_File,
	m: ast.Module_Export_Name,
	new_name: string,
) {
	switch n in m {
	case ^ast.Ident_Name:
		if n != nil {
			_emit_span_edit(edits, sf, n.span, new_name)
		}
	case ^ast.Ident_Ref:
		if n != nil {
			_emit_span_edit(edits, sf, n.span, new_name)
		}
	case ^ast.String_Literal:
		if n != nil && sp.is_valid(n.span) && n.span.end >= n.span.start + 2 {
			// Preserve surrounding quotes in string module export names (`"old"` -> `"new"`).
			inner := sp.from_bounds(n.span.start + 1, n.span.end - 1)
			_emit_span_edit(edits, sf, inner, new_name)
		}
	}
}

@(private = "file")
_emit_span_edit :: proc(
	edits: ^[dynamic]_Rename_Raw_Edit,
	sf: ^source.Source_File,
	span: sp.Span,
	new_text: string,
) {
	if sf == nil || !sp.is_valid(span) {
		return
	}
	if int(span.end) > len(sf.text) {
		return
	}
	_, _ = append(edits, _Rename_Raw_Edit{
		byte_start = span.start,
		byte_end   = span.end,
		new_text   = new_text,
	})
}

@(private = "file")
_emit_private_span_edit :: proc(
	edits: ^[dynamic]_Rename_Raw_Edit,
	sf: ^source.Source_File,
	span: sp.Span,
	full_new_name: string,
	bare_new_name: string,
) {
	if sf == nil || !sp.is_valid(span) || int(span.end) > len(sf.text) {
		return
	}
	if span.start < span.end && sf.text[span.start] == '#' {
		_emit_span_edit(edits, sf, span, full_new_name)
	} else {
		_emit_span_edit(edits, sf, span, bare_new_name)
	}
}

@(private = "file", require_results)
_alloc_colon_shorthand_expand :: proc(
	a: ^arena.Arena,
	prop_key: string,
	new_ident: string,
) -> (string, mem.Allocator_Error) {
	total := len(prop_key) + 2 + len(new_ident)
	buf, err := make([]u8, total, arena.allocator(a))
	if err != nil {
		return "", err
	}
	copy(buf[:len(prop_key)], prop_key)
	buf[len(prop_key)] = ':'
	buf[len(prop_key) + 1] = ' '
	copy(buf[len(prop_key) + 2:], new_ident)
	return string(buf), nil
}

@(private = "file", require_results)
_alloc_dollar_prefixed :: proc(
	a: ^arena.Arena,
	ident: string,
) -> (string, mem.Allocator_Error) {
	buf, err := make([]u8, 1 + len(ident), arena.allocator(a))
	if err != nil {
		return "", err
	}
	buf[0] = '$'
	copy(buf[1:], ident)
	return string(buf), nil
}

@(private = "file", require_results)
_alloc_eq_brace_suffix :: proc(
	a: ^arena.Arena,
	new_ident: string,
) -> (string, mem.Allocator_Error) {
	buf, err := make([]u8, 2 + len(new_ident) + 1, arena.allocator(a))
	if err != nil {
		return "", err
	}
	buf[0] = '='
	buf[1] = '{'
	copy(buf[2:2 + len(new_ident)], new_ident)
	buf[2 + len(new_ident)] = '}'
	return string(buf), nil
}

@(private = "file", require_results)
_alloc_attr_shorthand_expand :: proc(
	a: ^arena.Arena,
	attr_name: string,
	new_ident: string,
) -> (string, mem.Allocator_Error) {
	total := len(attr_name) + 2 + len(new_ident) + 1
	buf, err := make([]u8, total, arena.allocator(a))
	if err != nil {
		return "", err
	}
	off := 0
	copy(buf[off:off + len(attr_name)], attr_name)
	off += len(attr_name)
	buf[off] = '='
	buf[off + 1] = '{'
	off += 2
	copy(buf[off:off + len(new_ident)], new_ident)
	off += len(new_ident)
	buf[off] = '}'
	return string(buf), nil
}

@(private = "file", require_results)
_parse_js_programs_for_file :: proc(
	scratch: ^arena.Arena,
	task: ^_Rename_File_Task,
	src_text: string,
	sf_out: ^source.Source_File,
	progs: ^[dynamic]^ast.Program,
) -> u32 {
	salloc := arena.allocator(scratch)
	if _rename_is_js_ts_kind(task.file_kind) {
		desc := _rename_source_descriptor_for_kind(task.file_kind)
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, task.abs_path, src_text, desc)
		if sf_err != nil {
			return 1
		}
		_ = source.line_index_ensure(&sf, salloc)
		sf_out^ = sf
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, diag.Bag_Options{}, salloc)
		pres := parser.parse(scratch, sf_out, &bag, parser.Parse_Options{
			recovery_mode      = .Sync_Statements,
			skip_module_record = true,
		})
		if pres.program != nil {
			_, _ = append(progs, pres.program)
		}
		return _count_bag_errors(&bag, pres.has_errors)
	}

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, task.abs_path, src_text, {})
	if sf_err != nil {
		return 1
	}
	_ = source.line_index_ensure(&sf, salloc)
	sf_out^ = sf

	if task.file_kind == .Svelte {
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, diag.Bag_Options{}, salloc)
		sres := svelte.parse(scratch, sf_out, &bag, svelte.SVELTE_OPTIONS_DEFAULT)
		if sres.doc != nil {
			if sres.doc.module_script != nil && sres.doc.module_script.parse.program != nil {
				_, _ = append(progs, sres.doc.module_script.parse.program)
			}
			if sres.doc.instance_script != nil && sres.doc.instance_script.parse.program != nil {
				_, _ = append(progs, sres.doc.instance_script.parse.program)
			}
		}
		return _rename_svelte_doc_parse_errors(&bag, sres)
	}

	if task.file_kind == .Astro {
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, diag.Bag_Options{}, salloc)
		ares := astro.parse(scratch, sf_out, &bag, astro.ASTRO_OPTIONS_DEFAULT)
		if ares.doc != nil {
			if ares.doc.frontmatter != nil && ares.doc.frontmatter.program != nil {
				_, _ = append(progs, ares.doc.frontmatter.program)
			}
			for sb in ares.doc.scripts {
				if sb != nil && sb.program != nil {
					_, _ = append(progs, sb.program)
				}
			}
		}
		return _count_bag_errors(&bag, ares.has_errors)
	}

	return 0
}

@(private = "file", require_results)
_count_bag_errors :: proc "contextless" (bag: ^diag.Diag_Bag, has_errors: bool) -> u32 {
	if !has_errors {
		return 0
	}
	cnt := u32(0)
	if bag != nil {
		for d in bag.items {
			if d.severity == .Error {
				cnt += 1
			}
		}
	}
	return max(cnt, 1)
}

@(private = "package", require_results)
_span_start_line_col :: proc(sf: ^source.Source_File, span: sp.Span) -> (line: u32, col: u32) {
	if sf == nil || !sp.is_valid(span) {
		return 1, 1
	}
	loc := source.offset_to_line_col(sf, span.start)
	return loc.line + 1, loc.col_utf8 + 1
}

// =============================================================================
// In-Memory Non-Overlapping Edit Application (Single O(N) Pass)
// =============================================================================

// Deduplicate, sort, validate non-overlap & bounds, compute 1-based line/col, and apply edits in memory.
@(private = "package", require_results)
_rename_apply_edits_in_memory :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	abs_path: string,
	old_source: string,
	raw_edits: []_Rename_Raw_Edit,
) -> (
	new_source: string,
	final_edits: []Rename_Edit,
	ok: bool,
) {
	if len(raw_edits) == 0 {
		return old_source, nil, true
	}

	salloc := arena.allocator(scratch)
	out_alloc := arena.allocator(out_arena)

	sorted, serr := make([]_Rename_Raw_Edit, len(raw_edits), salloc)
	if serr != .None {
		return "", nil, false
	}
	copy(sorted, raw_edits)
	slice.sort_by(sorted, proc(a, b: _Rename_Raw_Edit) -> bool {
		if a.byte_start != b.byte_start {
			return a.byte_start < b.byte_start
		}
		if a.byte_end != b.byte_end {
			return a.byte_end < b.byte_end
		}
		return a.new_text < b.new_text
	})

	// Deduplicate identical edits & reject any overlapping or out-of-bounds spans!
	dedup := make([dynamic]_Rename_Raw_Edit, 0, len(sorted), salloc)
	src_len := u32(len(old_source))
	for e in sorted {
		if e.byte_start > e.byte_end || e.byte_end > src_len {
			return "", nil, false
		}
		if len(dedup) > 0 {
			prev := dedup[len(dedup) - 1]
			if prev.byte_start == e.byte_start && prev.byte_end == e.byte_end && prev.new_text == e.new_text {
				continue
			}
			if e.byte_start < prev.byte_end {
				return "", nil, false
			}
		}
		// Skip no-op edits where old slice already equals new_text.
		if old_source[e.byte_start:e.byte_end] == e.new_text {
			continue
		}
		_, _ = append(&dedup, e)
	}

	if len(dedup) == 0 {
		return old_source, nil, true
	}

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, abs_path, old_source, {})
	if sf_err == nil {
		_ = source.line_index_ensure(&sf, salloc)
	}

	// Calculate exact output byte length and build `Rename_Edit` metadata.
	total_len := len(old_source)
	fe_slice, ferr := make([]Rename_Edit, len(dedup), out_alloc)
	if ferr != .None {
		return "", nil, false
	}
	for e, idx in dedup {
		old_len := int(e.byte_end - e.byte_start)
		total_len = total_len - old_len + len(e.new_text)
		ln, col := _span_start_line_col(&sf, sp.from_bounds(e.byte_start, e.byte_end))
		fe_slice[idx] = Rename_Edit{
			byte_start = e.byte_start,
			byte_end   = e.byte_end,
			line       = ln,
			col        = col,
			old_text   = old_source[e.byte_start:e.byte_end],
			new_text   = e.new_text,
		}
	}

	buf, berr := make([]u8, total_len, out_alloc)
	if berr != .None {
		return "", nil, false
	}

	// Apply edits in one O(N) forward pass (equivalent to descending byte order on non-overlapping spans).
	w := 0
	cursor := u32(0)
	for e in dedup {
		if e.byte_start > cursor {
			chunk := old_source[cursor:e.byte_start]
			copy(buf[w:w + len(chunk)], chunk)
			w += len(chunk)
		}
		if len(e.new_text) > 0 {
			copy(buf[w:w + len(e.new_text)], e.new_text)
			w += len(e.new_text)
		}
		cursor = e.byte_end
	}
	if cursor < src_len {
		tail := old_source[cursor:]
		copy(buf[w:w + len(tail)], tail)
		w += len(tail)
	}

	return string(buf[:w]), fe_slice, true
}

// =============================================================================
// Compiler-Grade AST + Semantic Location Target Resolver (`file:line[:col]`)
// =============================================================================

// Parse the target file directly with Mimir's real parser + semantic analyzer and locate
// every renameable declaration/binding identifier at `(line_1based, col_1based)`.
// - When `col_1based > 0`: matches ONLY an exact identifier span covering `(line, col)`!
// - When `col_1based == 0`: matches declaration/binding identifiers starting on `line_1based`.
// - Never matches whitespace, comments, keywords, or non-declaration `Ident_Ref` expressions.
@(private = "package", require_results)
_rename_find_loc_targets :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	abs_path: string,
	file_kind: workspace.File_Kind,
	src_text: string,
	line_1based: i64,
	col_1based: i64,
) -> []_Rename_Loc_Hit {
	if line_1based <= 0 || len(src_text) == 0 {
		return nil
	}

	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)
	salloc := arena.allocator(scratch)
	out_alloc := arena.allocator(out_arena)

	has_col := col_1based > 0
	target_line := u32(line_1based)
	hits := make([dynamic]_Rename_Loc_Hit, 0, 4, out_alloc)

	if _rename_is_js_ts_kind(file_kind) {
		desc := _rename_source_descriptor_for_kind(file_kind)
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, abs_path, src_text, desc)
		if sf_err != nil {
			return nil
		}
		_ = source.line_index_ensure(&sf, salloc)

		target_off := u32(0)
		if has_col {
			off, ok := source.line_col_to_offset(&sf, u32(line_1based - 1), u32(col_1based - 1), .Utf8)
			if !ok {
				return nil
			}
			target_off = off
		}

		pres := parser.parse(scratch, &sf, nil, parser.Parse_Options{
			recovery_mode      = .Sync_Statements,
			skip_module_record = true,
		})
		if pres.program == nil {
			return nil
		}
		sem_res := semantic.analyze(scratch, pres.program, nil, semantic.Semantic_Options{
			skip_syntax_checks = true,
		})
		_loc_collect_js_node(out_arena, scratch, &sf, pres.program, &sem_res.semantic, has_col, target_off, target_line, &hits)
		return hits[:]
	}

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, abs_path, src_text, {})
	if sf_err != nil {
		return nil
	}
	_ = source.line_index_ensure(&sf, salloc)

	target_off := u32(0)
	if has_col {
		off, ok := source.line_col_to_offset(&sf, u32(line_1based - 1), u32(col_1based - 1), .Utf8)
		if !ok {
			return nil
		}
		target_off = off
	}

	#partial switch file_kind {
	case .Svelte:
		sres := svelte.parse(scratch, &sf, nil, svelte.SVELTE_OPTIONS_DEFAULT)
		if sres.doc == nil {
			return nil
		}
		doc := sres.doc
		sem_res := svelte.analyze(scratch, doc, &sf, nil, svelte.Semantic_Options{
			check_runes      = false,
			check_unused_css = false,
		})
		js_sem: ^semantic.Semantic
		if sem_res.model != nil {
			js_sem = sem_res.model.js
		}
		if js_sem != nil {
			if doc.module_script != nil && doc.module_script.parse.program != nil {
				_loc_collect_js_node(out_arena, scratch, &sf, doc.module_script.parse.program, js_sem, has_col, target_off, target_line, &hits)
			}
			if doc.instance_script != nil && doc.instance_script.parse.program != nil {
				_loc_collect_js_node(out_arena, scratch, &sf, doc.instance_script.parse.program, js_sem, has_col, target_off, target_line, &hits)
			}
			for es in doc.extra_scripts {
				if es != nil && es.parse.program != nil {
					_loc_collect_js_node(out_arena, scratch, &sf, es.parse.program, js_sem, has_col, target_off, target_line, &hits)
				}
			}
		}

		// Inspect Svelte template declarations (`{#snippet}`, `{@const}`, `{#each}`, `{#await}`).
		Svelte_Loc_Ctx :: struct {
			out_arena:   ^arena.Arena,
			scratch:     ^arena.Arena,
			sf:          ^source.Source_File,
			js_sem:      ^semantic.Semantic,
			has_col:     bool,
			target_off:  u32,
			target_line: u32,
			hits:        ^[dynamic]_Rename_Loc_Hit,
		}
		slctx := Svelte_Loc_Ctx{
			out_arena   = out_arena,
			scratch     = scratch,
			sf          = &sf,
			js_sem      = js_sem,
			has_col     = has_col,
			target_off  = target_off,
			target_line = target_line,
			hits        = &hits,
		}
		sv := svelte.Visitor{
			user_data = &slctx,
			enter = proc(v: ^svelte.Visitor, node: svelte.Node, depth: u32) -> svelte.Walk_Action {
				_ = depth
				c := (^Svelte_Loc_Ctx)(v.user_data)
				#partial switch n in node {
				case ^svelte.Snippet_Block:
					if n != nil {
						if len(n.name) > 0 && _loc_span_matches(c.sf, n.name_span, c.has_col, c.target_off, c.target_line) {
							_loc_emit_hit(c.out_arena, c.sf, c.hits, n.name, "snippet", n.name_span, n.span, false)
						}
						if c.js_sem != nil && n.params != nil {
							_loc_collect_js_node(c.out_arena, c.scratch, c.sf, n.params, c.js_sem, c.has_col, c.target_off, c.target_line, c.hits)
						}
					}
				case ^svelte.Const_Tag:
					if n != nil && c.js_sem != nil && n.decl != nil {
						_loc_collect_js_node(c.out_arena, c.scratch, c.sf, n.decl, c.js_sem, c.has_col, c.target_off, c.target_line, c.hits)
					}
				case ^svelte.Let_Tag:
					if n != nil && c.js_sem != nil && n.decl != nil {
						_loc_collect_js_node(c.out_arena, c.scratch, c.sf, n.decl, c.js_sem, c.has_col, c.target_off, c.target_line, c.hits)
					}
				case ^svelte.Each_Block:
					if n != nil && c.js_sem != nil && n.binding != nil {
						_loc_collect_js_binding(c.out_arena, c.scratch, c.sf, n.binding, c.js_sem, c.has_col, c.target_off, c.target_line, c.hits)
					}
				case ^svelte.Await_Block:
					if n != nil && c.js_sem != nil {
						if n.value_pattern != nil {
							_loc_collect_js_binding(c.out_arena, c.scratch, c.sf, n.value_pattern, c.js_sem, c.has_col, c.target_off, c.target_line, c.hits)
						}
						if n.error_pattern != nil {
							_loc_collect_js_binding(c.out_arena, c.scratch, c.sf, n.error_pattern, c.js_sem, c.has_col, c.target_off, c.target_line, c.hits)
						}
					}
				}
				return .Continue
			},
		}
		svelte.walk_document(doc, &sv)

		if doc.style != nil && doc.style.parse.sheet != nil {
			_loc_collect_css_sheet(out_arena, scratch, &sf, doc.style.parse.sheet, has_col, target_off, target_line, &hits)
		}
		for st in doc.extra_styles {
			if st != nil && st.parse.sheet != nil {
				_loc_collect_css_sheet(out_arena, scratch, &sf, st.parse.sheet, has_col, target_off, target_line, &hits)
			}
		}

	case .Astro:
		ares := astro.parse(scratch, &sf, nil, astro.ASTRO_OPTIONS_DEFAULT)
		if ares.doc == nil {
			return nil
		}
		doc := ares.doc
		sem_res := astro.analyze(scratch, doc, &sf, nil, astro.Semantic_Options{
			check_directives = false,
			check_unused_css = false,
		})
		if doc.frontmatter != nil && doc.frontmatter.program != nil && sem_res.model != nil && sem_res.model.frontmatter_has_sem && sem_res.model.frontmatter_sem != nil {
			fm_sem := sem_res.model.frontmatter_sem
			_loc_collect_js_node(out_arena, scratch, &sf, doc.frontmatter.program, fm_sem, has_col, target_off, target_line, &hits)
			for sb in doc.scripts {
				if sb != nil {
					_loc_collect_astro_attrs(out_arena, scratch, &sf, sb.attrs, fm_sem, has_col, target_off, target_line, &hits)
				}
			}
			for st in doc.styles {
				if st != nil {
					_loc_collect_astro_attrs(out_arena, scratch, &sf, st.attrs, fm_sem, has_col, target_off, target_line, &hits)
				}
			}
		}
		for sb, idx in doc.scripts {
			if sb == nil || sb.program == nil {
				continue
			}
			var_sem: ^semantic.Semantic
			if sem_res.model != nil && idx < len(sem_res.model.script_sems) && sem_res.model.script_sems[idx] != nil {
				var_sem = sem_res.model.script_sems[idx]
			} else {
				sr := semantic.analyze(scratch, sb.program, nil, semantic.Semantic_Options{skip_syntax_checks = true})
				if sp_ptr, perr := arena.alloc_clone(scratch, sr.semantic); perr == nil {
					var_sem = sp_ptr
				}
			}
			if var_sem != nil {
				_loc_collect_js_node(out_arena, scratch, &sf, sb.program, var_sem, has_col, target_off, target_line, &hits)
			}
		}
		for st in doc.styles {
			if st != nil && st.stylesheet != nil {
				_loc_collect_css_sheet(out_arena, scratch, &sf, st.stylesheet, has_col, target_off, target_line, &hits)
			}
		}

	case .CSS:
		cres := css_parser.parse(scratch, &sf, nil, {})
		if cres.sheet != nil {
			_loc_collect_css_sheet(out_arena, scratch, &sf, cres.sheet, has_col, target_off, target_line, &hits)
		}
	}

	return hits[:]
}

@(private = "file")
_Loc_JS_Walk_Ctx :: struct {
	out_arena:      ^arena.Arena,
	sf:             ^source.Source_File,
	sem:            ^semantic.Semantic,
	has_col:        bool,
	target_off:     u32,
	target_line:    u32,
	export_stack:   [dynamic]sp.Span,
	var_decl_stack: [dynamic]sp.Span,
	hits:           ^[dynamic]_Rename_Loc_Hit,
}

@(private = "file")
_loc_collect_astro_attrs :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	sf: ^source.Source_File,
	attrs: []astro.Attr_Item,
	sem: ^semantic.Semantic,
	has_col: bool,
	target_off: u32,
	target_line: u32,
	hits: ^[dynamic]_Rename_Loc_Hit,
) {
	for item in attrs {
		switch a in item {
		case ^astro.Attribute:
			if a != nil && a.expr != nil {
				_loc_collect_js_node(out_arena, scratch, sf, ast.expr_to_node(a.expr), sem, has_col, target_off, target_line, hits)
			}
		case ^astro.Directive:
			if a != nil && a.expr != nil {
				_loc_collect_js_node(out_arena, scratch, sf, ast.expr_to_node(a.expr), sem, has_col, target_off, target_line, hits)
			}
		case ^astro.Spread_Attribute:
			if a != nil && a.expr != nil {
				_loc_collect_js_node(out_arena, scratch, sf, ast.expr_to_node(a.expr), sem, has_col, target_off, target_line, hits)
			}
		case ^astro.Shorthand_Attribute:
			if a != nil && a.expr != nil {
				_loc_collect_js_node(out_arena, scratch, sf, ast.expr_to_node(a.expr), sem, has_col, target_off, target_line, hits)
			}
		case ^astro.Tag_Comment:
		}
	}
}

@(private = "file")
_loc_collect_js_node :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	sf: ^source.Source_File,
	root: ast.Ast_Node,
	sem: ^semantic.Semantic,
	has_col: bool,
	target_off: u32,
	target_line: u32,
	hits: ^[dynamic]_Rename_Loc_Hit,
) {
	if ast.node_rawptr(root) == nil || sem == nil {
		return
	}
	salloc := arena.allocator(scratch)
	lctx := _Loc_JS_Walk_Ctx{
		out_arena      = out_arena,
		sf             = sf,
		sem            = sem,
		has_col        = has_col,
		target_off     = target_off,
		target_line    = target_line,
		export_stack   = make([dynamic]sp.Span, 0, 8, salloc),
		var_decl_stack = make([dynamic]sp.Span, 0, 8, salloc),
		hits           = hits,
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, salloc, &lctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := _make_loc_js_visitor()
	ast.walk_node(root, &v, &wctx)
}

@(private = "file")
_loc_collect_js_binding :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	sf: ^source.Source_File,
	pat: ast.Binding_Pattern,
	sem: ^semantic.Semantic,
	has_col: bool,
	target_off: u32,
	target_line: u32,
	hits: ^[dynamic]_Rename_Loc_Hit,
) {
	if pat == nil || sem == nil {
		return
	}
	salloc := arena.allocator(scratch)
	lctx := _Loc_JS_Walk_Ctx{
		out_arena      = out_arena,
		sf             = sf,
		sem            = sem,
		has_col        = has_col,
		target_off     = target_off,
		target_line    = target_line,
		export_stack   = make([dynamic]sp.Span, 0, 4, salloc),
		var_decl_stack = make([dynamic]sp.Span, 0, 4, salloc),
		hits           = hits,
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, salloc, &lctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := _make_loc_js_visitor()
	ast.walk_binding_pattern(pat, &v, &wctx)
}

@(private = "file", require_results)
_loc_top_valid_enclosing :: proc "contextless" (stack: []sp.Span, inner: sp.Span) -> sp.Span {
	if len(stack) == 0 {
		return sp.SPAN_NONE
	}
	top := stack[len(stack) - 1]
	if sp.is_valid(top) && top.start <= inner.start && inner.end <= top.end {
		return top
	}
	return sp.SPAN_NONE
}

@(private = "file", require_results)
_loc_span_matches :: proc(sf: ^source.Source_File, span: sp.Span, has_col: bool, target_off: u32, target_line: u32) -> bool {
	if !sp.is_valid(span) {
		return false
	}
	if has_col {
		return span.start <= target_off && target_off < span.end
	}
	ln, _ := _span_start_line_col(sf, span)
	return ln == target_line
}

@(private = "file")
_loc_emit_hit :: proc(
	out_arena: ^arena.Arena,
	sf: ^source.Source_File,
	hits: ^[dynamic]_Rename_Loc_Hit,
	name: string,
	kind: string,
	span: sp.Span,
	outer_decl_span: sp.Span,
	is_member: bool,
) {
	if len(name) == 0 || !sp.is_valid(span) {
		return
	}
	for ex in hits {
		if ex.span == span {
			return
		}
	}
	sl, sc := _span_start_line_col(sf, span)
	el_loc := source.offset_to_line_col(sf, span.end)
	el := el_loc.line + 1
	ec := el_loc.col_utf8 + 1

	eff_outer := outer_decl_span if (sp.is_valid(outer_decl_span) && outer_decl_span.start <= span.start && span.end <= outer_decl_span.end) else span
	cloned_name, err := arena.alloc_string(out_arena, name)
	if err != nil {
		return
	}
	_, _ = append(hits, _Rename_Loc_Hit{
		name            = cloned_name,
		kind            = kind,
		span            = span,
		outer_decl_span = eff_outer,
		start_line      = i64(sl),
		start_col       = i64(sc),
		end_line        = i64(el),
		end_col         = i64(ec),
		is_member       = is_member,
	})
}

@(private = "file", require_results)
_loc_kind_from_symbol_flags :: proc "contextless" (flags: syntax.Symbol_Flags) -> string {
	if .Function in flags {
		return "fn"
	}
	if .Class in flags {
		return "class"
	}
	if .Interface in flags {
		return "iface"
	}
	if .Type_Alias in flags {
		return "type"
	}
	if .Regular_Enum in flags || .Const_Enum in flags {
		return "enum"
	}
	if .Value_Module in flags || .Namespace_Module in flags {
		return "ns"
	}
	if .Const_Variable in flags {
		return "const"
	}
	return "var"
}

@(private = "file", require_results)
_loc_private_member_span :: proc "contextless" (sf: ^source.Source_File, k_span: sp.Span) -> sp.Span {
	if sf != nil && sp.is_valid(k_span) && k_span.start > 0 && k_span.start <= u32(len(sf.text)) {
		if k_span.start < k_span.end && sf.text[k_span.start] != '#' && sf.text[k_span.start - 1] == '#' {
			return sp.from_bounds(k_span.start - 1, k_span.end)
		}
	}
	return k_span
}

@(private = "file", require_results)
_make_loc_js_visitor :: proc "contextless" () -> ast.Visitor {
	return ast.Visitor{
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			lc := (^_Loc_JS_Walk_Ctx)(ctx.user_data)

			#partial switch n in node {
			// Skip import/re-export clauses so import specifiers are never turned into broken local-only renames.
			case ^ast.Import_Declaration, ^ast.Export_From_Declaration:
				return .Skip_Children

			case ^ast.Export_Declaration:
				exp_sp := n.span if n != nil else sp.SPAN_NONE
				_, _ = append(&lc.export_stack, exp_sp)

			case ^ast.Export_Default_Declaration:
				exp_sp := n.span if n != nil else sp.SPAN_NONE
				_, _ = append(&lc.export_stack, exp_sp)

			case ^ast.Variable_Declaration:
				vd_sp := n.span if n != nil else sp.SPAN_NONE
				if exp_sp := _loc_top_valid_enclosing(lc.export_stack[:], vd_sp); sp.is_valid(exp_sp) {
					vd_sp = exp_sp
				}
				_, _ = append(&lc.var_decl_stack, vd_sp)

			case ^ast.Function_Node:
				if n != nil && n.name != nil && !syntax.symbol_id_is_none(n.name.symbol_id) {
					if _loc_span_matches(lc.sf, n.name.span, lc.has_col, lc.target_off, lc.target_line) {
						outer := _loc_top_valid_enclosing(lc.export_stack[:], n.span)
						if !sp.is_valid(outer) {
							outer = n.span
						}
						_loc_emit_hit(lc.out_arena, lc.sf, lc.hits, n.name.name, "fn", n.name.span, outer, false)
					}
				}
				_, _ = append(&lc.export_stack, sp.SPAN_NONE)
				_, _ = append(&lc.var_decl_stack, sp.SPAN_NONE)

			case ^ast.Class_Node:
				if n != nil && n.name != nil && !syntax.symbol_id_is_none(n.name.symbol_id) {
					if _loc_span_matches(lc.sf, n.name.span, lc.has_col, lc.target_off, lc.target_line) {
						outer := _loc_top_valid_enclosing(lc.export_stack[:], n.span)
						if !sp.is_valid(outer) {
							outer = n.span
						}
						_loc_emit_hit(lc.out_arena, lc.sf, lc.hits, n.name.name, "class", n.name.span, outer, false)
					}
				}
				_, _ = append(&lc.export_stack, sp.SPAN_NONE)
				_, _ = append(&lc.var_decl_stack, sp.SPAN_NONE)

			case ^ast.Ts_Interface_Declaration:
				if n != nil && n.name != nil && !syntax.symbol_id_is_none(n.name.symbol_id) {
					if _loc_span_matches(lc.sf, n.name.span, lc.has_col, lc.target_off, lc.target_line) {
						outer := _loc_top_valid_enclosing(lc.export_stack[:], n.span)
						if !sp.is_valid(outer) {
							outer = n.span
						}
						_loc_emit_hit(lc.out_arena, lc.sf, lc.hits, n.name.name, "iface", n.name.span, outer, false)
					}
				}
				_, _ = append(&lc.export_stack, sp.SPAN_NONE)
				_, _ = append(&lc.var_decl_stack, sp.SPAN_NONE)

			case ^ast.Ts_Type_Alias_Declaration:
				if n != nil && n.name != nil && !syntax.symbol_id_is_none(n.name.symbol_id) {
					if _loc_span_matches(lc.sf, n.name.span, lc.has_col, lc.target_off, lc.target_line) {
						outer := _loc_top_valid_enclosing(lc.export_stack[:], n.span)
						if !sp.is_valid(outer) {
							outer = n.span
						}
						_loc_emit_hit(lc.out_arena, lc.sf, lc.hits, n.name.name, "type", n.name.span, outer, false)
					}
				}
				_, _ = append(&lc.export_stack, sp.SPAN_NONE)
				_, _ = append(&lc.var_decl_stack, sp.SPAN_NONE)

			case ^ast.Ts_Enum_Declaration:
				if n != nil && n.name != nil && !syntax.symbol_id_is_none(n.name.symbol_id) {
					if _loc_span_matches(lc.sf, n.name.span, lc.has_col, lc.target_off, lc.target_line) {
						outer := _loc_top_valid_enclosing(lc.export_stack[:], n.span)
						if !sp.is_valid(outer) {
							outer = n.span
						}
						_loc_emit_hit(lc.out_arena, lc.sf, lc.hits, n.name.name, "enum", n.name.span, outer, false)
					}
				}
				_, _ = append(&lc.export_stack, sp.SPAN_NONE)
				_, _ = append(&lc.var_decl_stack, sp.SPAN_NONE)

			case ^ast.Ts_Module_Declaration:
				if n != nil {
					if bi, ok := n.name.(^ast.Binding_Ident); ok && bi != nil && !syntax.symbol_id_is_none(bi.symbol_id) {
						if _loc_span_matches(lc.sf, bi.span, lc.has_col, lc.target_off, lc.target_line) {
							outer := _loc_top_valid_enclosing(lc.export_stack[:], n.span)
							if !sp.is_valid(outer) {
								outer = n.span
							}
							_loc_emit_hit(lc.out_arena, lc.sf, lc.hits, bi.name, "ns", bi.span, outer, false)
						}
					}
				}
				_, _ = append(&lc.export_stack, sp.SPAN_NONE)
				_, _ = append(&lc.var_decl_stack, sp.SPAN_NONE)

			case ^ast.Arrow_Function_Expr, ^ast.Static_Block:
				_, _ = append(&lc.export_stack, sp.SPAN_NONE)
				_, _ = append(&lc.var_decl_stack, sp.SPAN_NONE)

			case ^ast.Method_Definition:
				if n != nil {
					if n.kind == .Constructor && n.value != nil && n.value.params != nil {
						// BUG-4A-2: Recognize TS constructor parameter properties (`constructor(public id: number)`)
						// as class `prop` members (`is_member = true`) BEFORE walking child `Binding_Ident`!
						for &param in n.value.params.items {
							if !_is_ts_param_property(&param) {
								continue
							}
							if pbi := _param_binding_ident(param.pattern); pbi != nil && len(pbi.name) > 0 {
								if _loc_span_matches(lc.sf, pbi.span, lc.has_col, lc.target_off, lc.target_line) {
									_loc_emit_hit(lc.out_arena, lc.sf, lc.hits, pbi.name, "prop", pbi.span, param.span, true)
								}
							}
						}
					} else {
						k_name, k_span, is_priv, _, elem_span, ok := _class_member_key_info(n)
						if ok {
							eff_span := _loc_private_member_span(lc.sf, k_span) if is_priv else k_span
							if _loc_span_matches(lc.sf, eff_span, lc.has_col, lc.target_off, lc.target_line) {
								mkind := "method"
								if n.kind == .Get {
									mkind = "get"
								} else if n.kind == .Set {
									mkind = "set"
								}
								eff_name := k_name
								if is_priv {
									if prefixed, perr := arena.alloc_concat(lc.out_arena, "#", k_name); perr == nil {
										eff_name = prefixed
									}
								}
								_loc_emit_hit(lc.out_arena, lc.sf, lc.hits, eff_name, mkind, eff_span, elem_span, true)
							}
						}
					}
				}
				_, _ = append(&lc.export_stack, sp.SPAN_NONE)
				_, _ = append(&lc.var_decl_stack, sp.SPAN_NONE)

			case ^ast.Ts_Property_Signature:
				if n != nil && !n.computed {
					if id, ok := ast.ts_property_signature_key(n).(^ast.Ident_Name); ok && id != nil && len(id.name) > 0 {
						if _loc_span_matches(lc.sf, id.span, lc.has_col, lc.target_off, lc.target_line) {
							_loc_emit_hit(lc.out_arena, lc.sf, lc.hits, id.name, "prop", id.span, n.span, true)
						}
					}
				}

			case ^ast.Ts_Method_Signature:
				if n != nil && !n.computed {
					if id, ok := n.key.(^ast.Ident_Name); ok && id != nil && len(id.name) > 0 {
						if _loc_span_matches(lc.sf, id.span, lc.has_col, lc.target_off, lc.target_line) {
							mkind := "method"
							if n.kind == .Get {
								mkind = "get"
							} else if n.kind == .Set {
								mkind = "set"
							}
							_loc_emit_hit(lc.out_arena, lc.sf, lc.hits, id.name, mkind, id.span, n.span, true)
						}
					}
				}

			case ^ast.Property_Definition:
				if n != nil {
					k_name, k_span, is_priv, _, elem_span, ok := _class_member_key_info(n)
					if ok {
						eff_span := _loc_private_member_span(lc.sf, k_span) if is_priv else k_span
						if _loc_span_matches(lc.sf, eff_span, lc.has_col, lc.target_off, lc.target_line) {
							eff_name := k_name
							if is_priv {
								if prefixed, perr := arena.alloc_concat(lc.out_arena, "#", k_name); perr == nil {
									eff_name = prefixed
								}
							}
							_loc_emit_hit(lc.out_arena, lc.sf, lc.hits, eff_name, "prop", eff_span, elem_span, true)
						}
					}
				}
				_, _ = append(&lc.export_stack, sp.SPAN_NONE)
				_, _ = append(&lc.var_decl_stack, sp.SPAN_NONE)

			case ^ast.Accessor_Property:
				if n != nil {
					k_name, k_span, is_priv, _, elem_span, ok := _class_member_key_info(n)
					if ok {
						eff_span := _loc_private_member_span(lc.sf, k_span) if is_priv else k_span
						if _loc_span_matches(lc.sf, eff_span, lc.has_col, lc.target_off, lc.target_line) {
							eff_name := k_name
							if is_priv {
								if prefixed, perr := arena.alloc_concat(lc.out_arena, "#", k_name); perr == nil {
									eff_name = prefixed
								}
							}
							_loc_emit_hit(lc.out_arena, lc.sf, lc.hits, eff_name, "prop", eff_span, elem_span, true)
						}
					}
				}
				_, _ = append(&lc.export_stack, sp.SPAN_NONE)
				_, _ = append(&lc.var_decl_stack, sp.SPAN_NONE)

			case ^ast.Ts_Enum_Member:
				if n != nil {
					if id, ok := n.name.(^ast.Ident_Name); ok && id != nil && len(id.name) > 0 {
						if _loc_span_matches(lc.sf, id.span, lc.has_col, lc.target_off, lc.target_line) {
							_loc_emit_hit(lc.out_arena, lc.sf, lc.hits, id.name, "enummem", id.span, n.span, true)
						}
					}
				}

			case ^ast.Object_Property:
				if n != nil && !(.Computed in n.flags) {
					if id, ok := ast.object_property_key(n).(^ast.Ident_Name); ok && id != nil && len(id.name) > 0 {
						if _loc_span_matches(lc.sf, id.span, lc.has_col, lc.target_off, lc.target_line) {
							_loc_emit_hit(lc.out_arena, lc.sf, lc.hits, id.name, "prop", id.span, n.span, true)
						}
					}
				}

			case ^ast.Object_Method_Property:
				if n != nil && !(.Computed in n.flags) {
					if id, ok := n.key.(^ast.Ident_Name); ok && id != nil && len(id.name) > 0 {
						if _loc_span_matches(lc.sf, id.span, lc.has_col, lc.target_off, lc.target_line) {
							mkind := "method"
							if n.kind == .Get {
								mkind = "get"
							} else if n.kind == .Set {
								mkind = "set"
							}
							_loc_emit_hit(lc.out_arena, lc.sf, lc.hits, id.name, mkind, id.span, n.span, true)
						}
					}
				}

			case ^ast.Binding_Ident:
				if n != nil && len(n.name) > 0 && !syntax.symbol_id_is_none(n.symbol_id) {
					if _loc_span_matches(lc.sf, n.span, lc.has_col, lc.target_off, lc.target_line) {
						outer := _loc_top_valid_enclosing(lc.var_decl_stack[:], n.span)
						if !sp.is_valid(outer) {
							outer = n.span
						}
						flags := semantic.scoping_symbol_flags(&lc.sem.scoping, n.symbol_id)
						kind := _loc_kind_from_symbol_flags(flags)
						_loc_emit_hit(lc.out_arena, lc.sf, lc.hits, n.name, kind, n.span, outer, false)
					}
				}
			}
			return .Continue
		},
		leave_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) {
			lc := (^_Loc_JS_Walk_Ctx)(ctx.user_data)
			#partial switch _ in node {
			case ^ast.Export_Declaration, ^ast.Export_Default_Declaration:
				if len(lc.export_stack) > 0 {
					_ = pop(&lc.export_stack)
				}
			case ^ast.Variable_Declaration:
				if len(lc.var_decl_stack) > 0 {
					_ = pop(&lc.var_decl_stack)
				}
			case ^ast.Function_Node,
			     ^ast.Class_Node,
			     ^ast.Ts_Interface_Declaration,
			     ^ast.Ts_Type_Alias_Declaration,
			     ^ast.Ts_Enum_Declaration,
			     ^ast.Ts_Module_Declaration,
			     ^ast.Arrow_Function_Expr,
			     ^ast.Static_Block,
			     ^ast.Method_Definition,
			     ^ast.Property_Definition,
			     ^ast.Accessor_Property:
				if len(lc.export_stack) > 0 {
					_ = pop(&lc.export_stack)
				}
				if len(lc.var_decl_stack) > 0 {
					_ = pop(&lc.var_decl_stack)
				}
			}
		},
	}
}

@(private = "file")
_loc_collect_css_sheet :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	sf: ^source.Source_File,
	sheet: ^css_ast.Stylesheet,
	has_col: bool,
	target_off: u32,
	target_line: u32,
	hits: ^[dynamic]_Rename_Loc_Hit,
) {
	if sheet == nil {
		return
	}
	sres := css_semantic.analyze(scratch, sheet, sf, nil, {})
	if sres.sem != nil {
		sem := sres.sem
		for i in 0 ..< len(sem.custom_props) {
			name := css_semantic.atom_str(sem, sem.custom_props.atom[i])
			pspan := sp.Span{
				start = sem.custom_props.span.start[i],
				end   = sem.custom_props.span.end[i],
			}
			if _loc_span_matches(sf, pspan, has_col, target_off, target_line) {
				_loc_emit_hit(out_arena, sf, hits, name, "cssvar", pspan, pspan, false)
			}
		}
	}
	_loc_walk_css_at_properties(out_arena, sf, sheet.items, has_col, target_off, target_line, hits, 0)
}

@(private = "file")
_loc_walk_css_at_properties :: proc(
	out_arena: ^arena.Arena,
	sf: ^source.Source_File,
	items: []css_ast.Block_Item,
	has_col: bool,
	target_off: u32,
	target_line: u32,
	hits: ^[dynamic]_Rename_Loc_Hit,
	depth: int,
) {
	if depth > 64 {
		return
	}
	for item in items {
		#partial switch n in item {
		case ^css_ast.Property_Rule:
			if n != nil && len(n.name) > 0 && _loc_span_matches(sf, n.name_span, has_col, target_off, target_line) {
				_loc_emit_hit(out_arena, sf, hits, n.name, "cssvar", n.name_span, n.span, false)
			}
		case ^css_ast.Layer_Block_Rule:
			if n != nil {
				_loc_walk_css_at_properties(out_arena, sf, n.items, has_col, target_off, target_line, hits, depth + 1)
			}
		case ^css_ast.Media_Rule:
			if n != nil {
				_loc_walk_css_at_properties(out_arena, sf, n.items, has_col, target_off, target_line, hits, depth + 1)
			}
		case ^css_ast.Supports_Rule:
			if n != nil {
				_loc_walk_css_at_properties(out_arena, sf, n.items, has_col, target_off, target_line, hits, depth + 1)
			}
		case ^css_ast.Container_Rule:
			if n != nil {
				_loc_walk_css_at_properties(out_arena, sf, n.items, has_col, target_off, target_line, hits, depth + 1)
			}
		case ^css_ast.Scope_Rule:
			if n != nil {
				_loc_walk_css_at_properties(out_arena, sf, n.items, has_col, target_off, target_line, hits, depth + 1)
			}
		}
	}
}
