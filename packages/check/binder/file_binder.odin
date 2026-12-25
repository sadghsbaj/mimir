#+vet explicit-allocators
package binder

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:strconv"
import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"

// Ambient module declaration or module augmentation (`declare module "spec" { ... }`).
Ambient_Module_Entry :: struct {
	specifier:       string,
	symbol_id:       Symbol_Id,
	node_id:         syntax.Node_Id,
	is_augmentation: bool,
}

// Re-export star entry (`export * from "spec"`).
// `owner_sym` is `SYMBOL_ID_NONE` for top-level file `export *`, or the enclosing ambient
// module symbol when inside `declare module "spec" { export * from "..."; }`.
Star_Export_Entry :: struct {
	specifier:    string,
	span:         sp.Span,
	node_id:      syntax.Node_Id,
	owner_sym:    Symbol_Id,
	is_type_only: bool,
}

// UMD global namespace export (`export as namespace Foo;`).
Umd_Global_Export :: struct {
	name:    str.Atom,
	node_id: syntax.Node_Id,
}

// Active labeled statement entry for jump-target validation (zero-alloc inline stack).
@(private = "package")
Binder_Label_Entry :: struct {
	name:         str.Atom,
	span:         sp.Span,
	is_iteration: bool,
}

// Complete single-file binder output indexed directly by parser-assigned syntax.Node_Id.
File_Bind_Result :: struct {
	file_id:              File_Id,
	sf:                   ^source.Source_File,
	program:              ^ast.Program,
	is_external_module:         bool,
	is_declaration_file:        bool,
	has_untyped_sync_generator: bool,
	has_using_decl:             bool,
	has_await_using_decl:       bool,

	// Flat Node_Id-indexed arrays (length = program.node_count + 1, O(1) lookup).
	nodes:                []ast.Ast_Node,
	parents:              []syntax.Node_Id,
	node_symbol:          []Symbol_Id,
	node_flow:            []Flow_Id,
	node_locals:          []Symbol_Table_Id,
	node_scope:           []u32,
	scopes:               []Lexical_Scope,

	// Immutable finalized Control Flow Graph.
	flow_nodes:           []Flow_Node,
	flow_edges:           []Flow_Id,
	reduce_labels:        []Flow_Reduce_Data,

	// Module / Ambient / Global metadata.
	module_symbol:        Symbol_Id,
	ambient_modules:      []Ambient_Module_Entry,
	global_augmentations: []Symbol_Id,
	star_exports:         []Star_Export_Entry,
	umd_exports:          []Umd_Global_Export,
	export_assignment:    Symbol_Id,
}

@(private = "package")
File_Binder :: struct {
	pb:                 ^Program_Binder,
	alloc:              mem.Allocator, // pb.arena allocator
	file_id:            File_Id,
	sf:                 ^source.Source_File,
	program:            ^ast.Program,
	is_external_module:         bool,
	is_declaration_file:        bool,
	is_ts:                      bool,
	in_strict:                  bool,
	has_untyped_sync_generator: bool,
	has_using_decl:             bool,
	has_await_using_decl:       bool,

	// Flat node tables (length = node_count + 1).
	nodes:              []ast.Ast_Node,
	parents:            []syntax.Node_Id,
	node_symbol:        []Symbol_Id,
	node_flow:          []Flow_Id,
	node_locals:        []Symbol_Table_Id,
	node_scope:         []u32,
	current_scope:      u32,
	scopes:             [dynamic]Lexical_Scope,

	// Active scope & container state.
	var_container:      syntax.Node_Id,
	block_container:    syntax.Node_Id,
	fn_param_container: syntax.Node_Id,
	fn_body_container:  syntax.Node_Id,
	container_sym:      Symbol_Id,
	class_sym:          Symbol_Id,
	cur_class_body_id:  syntax.Node_Id,
	in_constructor:     bool,
	in_ambient:         bool,
	in_export_context:  bool,
	in_type_query:      bool,
	in_for_in_or_of:    bool,
	in_assign_pattern:  bool,
	export_next_decl:   bool,
	export_next_type:   bool,
	conditional_node:   syntax.Node_Id,

	// Zero-alloc jump target & label validation stack.
	label_stack:        [dynamic; 16]Binder_Label_Entry,
	jump_boundary:      int,
	iter_depth:         u16,
	switch_depth:       u16,

	// Collected file-level module metadata.
	module_symbol:        Symbol_Id,
	ambient_modules:      [dynamic]Ambient_Module_Entry,
	global_augmentations: [dynamic]Symbol_Id,
	star_exports:         [dynamic]Star_Export_Entry,
	umd_exports:          [dynamic]Umd_Global_Export,
	export_assignment:    Symbol_Id,

	// Embedded Control Flow Graph builder.
	fb:                 Flow_Builder,
	oom:                bool,
}

// Single-pass bind of a parsed ast.Program within pb, producing File_Bind_Result.
@(private = "package", require_results)
bind_file :: proc(
	pb: ^Program_Binder,
	file_id: File_Id,
	sf: ^source.Source_File,
	program: ^ast.Program,
) -> (File_Bind_Result, mem.Allocator_Error) {
	if program == nil {
		return File_Bind_Result{
			file_id = file_id,
			sf      = sf,
			program = nil,
		}, nil
	}

	out_alloc := arena.allocator(&pb.arena)
	scratch_alloc := pb.heap_alloc

	table_len := int(program.node_count) + 1
	if table_len < 1 {
		table_len = 1
	}

	desc := sf.desc if sf != nil else program.source_desc
	is_dts := source.descriptor_is_dts(desc)
	is_ts := source.descriptor_is_ts(desc)
	is_ext := _detect_external_module(program, desc)
	in_strict := is_ext || pb.always_strict || _directives_have_use_strict(program.directives)

	nodes, n_err := arena.alloc_slice(&pb.arena, ast.Ast_Node, table_len)
	if n_err != nil {
		return {}, n_err
	}
	parents, p_err := arena.alloc_slice(&pb.arena, syntax.Node_Id, table_len)
	if p_err != nil {
		return {}, p_err
	}
	#assert(u32(syntax.NODE_ID_NONE) == 0xFFFF_FFFF)
	mem.set(raw_data(parents), 0xFF, table_len * size_of(syntax.Node_Id))
	node_symbol, ns_err := arena.alloc_slice(&pb.arena, Symbol_Id, table_len)
	if ns_err != nil {
		return {}, ns_err
	}
	// Ambient `.d.ts` files never undergo CFA narrowing; leave `node_flow` nil.
	node_flow: []Flow_Id
	if !is_dts {
		nf_err: mem.Allocator_Error
		node_flow, nf_err = arena.alloc_slice(&pb.arena, Flow_Id, table_len)
		if nf_err != nil {
			return {}, nf_err
		}
	}
	node_locals, nl_err := arena.alloc_slice(&pb.arena, Symbol_Table_Id, table_len)
	if nl_err != nil {
		return {}, nl_err
	}
	node_scope, nsc_err := arena.alloc_slice(&pb.arena, u32, table_len)
	if nsc_err != nil {
		return {}, nsc_err
	}

	if pb.scratch_scopes.allocator.procedure == nil {
		sc_init, sc_err := make([dynamic]Lexical_Scope, 1, 32, scratch_alloc)
		if sc_err != nil {
			return {}, sc_err
		}
		sc_init[0] = {}
		pb.scratch_scopes = sc_init
	} else {
		(^runtime.Raw_Dynamic_Array)(&pb.scratch_scopes).len = 1
		pb.scratch_scopes[0] = {}
	}

	b := File_Binder{
		pb                  = pb,
		alloc               = out_alloc,
		file_id             = file_id,
		sf                  = sf,
		program             = program,
		is_external_module  = is_ext,
		is_declaration_file = is_dts,
		is_ts               = is_ts,
		in_strict           = in_strict,
		nodes               = nodes,
		parents             = parents,
		node_symbol         = node_symbol,
		node_flow           = node_flow,
		node_locals         = node_locals,
		node_scope          = node_scope,
		scopes              = pb.scratch_scopes,
		var_container       = program.id,
		block_container     = program.id,
		fn_param_container  = syntax.NODE_ID_NONE,
		fn_body_container   = syntax.NODE_ID_NONE,
		cur_class_body_id   = syntax.NODE_ID_NONE,
		in_ambient          = is_dts,
		conditional_node    = syntax.NODE_ID_NONE,
	}
	defer pb.scratch_scopes = b.scopes

	if !is_dts {
		if !pb.has_scratch_fb {
			init_nodes := clamp(int(program.node_count) / 4, 64, 4096)
			if fb_err := flow_builder_init(&pb.scratch_fb, scratch_alloc, init_nodes); fb_err != nil {
				return {}, fb_err
			}
			pb.has_scratch_fb = true
		} else {
			flow_builder_reset(&pb.scratch_fb)
		}
		b.fb = pb.scratch_fb
	}
	defer if !is_dts {
		pb.scratch_fb = b.fb
	}

	// Register Program root node & root lexical scope.
	_ = _push_scope(&b, program.id, true)
	_record_node(&b, program.id, program, syntax.NODE_ID_NONE)
	_ensure_locals(&b, program.id)

	if is_ext {
		mod_name_str := sf.path if (sf != nil && len(sf.path) > 0) else ""
		mod_atom := _intern_copy(&b, mod_name_str)
		mod_flags := Check_Symbol_Flags{.Value_Module}
		if is_dts {
			mod_flags += {.Ambient}
		}
		mod_sym := _new_symbol(&b, mod_atom, mod_flags, SYMBOL_ID_NONE, Node_Ref{file = file_id, node = program.id})
		_ = _ensure_exports(&b, mod_sym)
		b.module_symbol = mod_sym
		b.container_sym = mod_sym
		_set_node_symbol(&b, program.id, mod_sym)
		b.in_export_context = is_dts && !_stmts_have_export_decls(program.body)
	}

	// Start top-level program CFG (skipped for `.d.ts` declaration files).
	if !is_dts {
		b.fb.current_flow = flow_create_start(&b.fb, program.id)
	}

	if program.hashbang != nil {
		_record_node(&b, program.hashbang.id, program.hashbang, program.id)
	}
	for d in program.directives {
		_bind_directive(&b, d, program.id)
	}

	_bind_stmt_list(&b, program.body, program.id)
	if is_ext && b.module_symbol != SYMBOL_ID_NONE {
		_check_container_merged_export_spaces(&b, program.id, b.module_symbol)
	}

	flow_nodes: []Flow_Node
	flow_edges: []Flow_Id
	reduce_labels: []Flow_Reduce_Data
	if !is_dts {
		fin_err: mem.Allocator_Error
		flow_nodes, flow_edges, reduce_labels, fin_err = _flow_builder_finish_arena(&b.fb, &pb.arena)
		if fin_err != nil {
			return {}, fin_err
		}
	}
	scopes_out, sc_fin_err := _finalize_scopes(&b)
	if sc_fin_err != nil {
		return {}, sc_fin_err
	}
	if b.oom {
		return {}, .Out_Of_Memory
	}

	return File_Bind_Result{
		file_id              = file_id,
		sf                   = sf,
		program              = program,
		is_external_module         = is_ext,
		is_declaration_file        = is_dts,
		has_untyped_sync_generator = b.has_untyped_sync_generator,
		has_using_decl             = b.has_using_decl,
		has_await_using_decl       = b.has_await_using_decl,
		nodes                = b.nodes,
		parents              = b.parents,
		node_symbol          = b.node_symbol,
		node_flow            = b.node_flow,
		node_locals          = b.node_locals,
		node_scope           = b.node_scope,
		scopes               = scopes_out,
		flow_nodes           = flow_nodes,
		flow_edges           = flow_edges,
		reduce_labels        = reduce_labels,
		module_symbol        = b.module_symbol,
		ambient_modules      = b.ambient_modules[:],
		global_augmentations = b.global_augmentations[:],
		star_exports         = b.star_exports[:],
		umd_exports          = b.umd_exports[:],
		export_assignment    = b.export_assignment,
	}, nil
}

// =============================================================================
// Core Node / Scope / Symbol Helpers
// =============================================================================

@(private = "package")
_lazy_append :: proc(b: ^File_Binder, list: ^[dynamic]$T, elem: T) {
	if list.allocator.procedure == nil {
		created, err := make([dynamic]T, 0, 2, b.alloc)
		if err != nil {
			b.oom = true
			return
		}
		list^ = created
	}
	if _, err := append(list, elem); err != nil {
		b.oom = true
	}
}

@(private = "file", cold)
_push_scope_grow :: #force_no_inline proc "contextless" (b: ^File_Binder, sc: Lexical_Scope) -> u32 {
	context = runtime.default_context()
	idx := u32(len(b.scopes))
	if _, err := append(&b.scopes, sc); err != nil {
		b.oom = true
		return b.current_scope
	}
	return idx
}

// Push a scope-capable AST node onto the per-file lexical scope chain and return the previous scope id.
// `is_module` marks Program / Ts_Module_Declaration nodes whose symbol exports must be checked in `resolve_name`.
@(private = "package", require_results)
_push_scope :: #force_inline proc "contextless" (
	b: ^File_Binder,
	node_id: syntax.Node_Id,
	is_module: bool = false,
) -> u32 {
	prev := b.current_scope
	sc := Lexical_Scope{
		parent      = prev,
		exports_sym = Symbol_Id(1) if is_module else SYMBOL_ID_NONE,
		node_id     = node_id,
	}
	n := len(b.scopes)
	idx: u32
	if intrinsics.likely(n < cap(b.scopes)) {
		(^runtime.Raw_Dynamic_Array)(&b.scopes).len = n + 1
		raw_data(b.scopes)[n] = sc
		idx = u32(n)
	} else {
		idx = _push_scope_grow(b, sc)
	}
	b.current_scope = idx
	return prev
}

// Populate finalized locals/exports_sym on b.scopes, compress empty scopes in O(K) DFS pre-order,
// and copy the compact scope table into pb.arena.
@(private = "file", require_results)
_finalize_scopes :: proc(b: ^File_Binder) -> ([]Lexical_Scope, mem.Allocator_Error) {
	n := len(b.scopes)
	if n <= 1 {
		return nil, nil
	}

	eff_stack: [256]u32 = ---
	eff: []u32
	if n <= len(eff_stack) {
		eff = eff_stack[:n]
	} else {
		eff_alloc, err := arena.alloc_slice(&b.pb.arena, u32, n)
		if err != nil {
			return nil, err
		}
		eff = eff_alloc
	}
	eff[0] = 0

	scopes := raw_data(b.scopes)
	node_locals := b.node_locals
	node_symbol := b.node_symbol
	tables := &b.pb.tables

	for i in 1 ..< n {
		sc := scopes[i]
		nid := sc.node_id
		locals := SYMBOL_TABLE_ID_NONE
		exp_sym := SYMBOL_ID_NONE
		if nid != syntax.NODE_ID_NONE && int(nid) < len(node_locals) {
			locals = node_locals[nid]
			if locals != SYMBOL_TABLE_ID_NONE {
				if tbl := symbol_table_pool_table(tables, locals); tbl == nil || len(tbl.entries) == 0 {
					locals = SYMBOL_TABLE_ID_NONE
				}
			}
			if sc.exports_sym != SYMBOL_ID_NONE {
				exp_sym = node_symbol[nid]
			}
		}

		par_eff := eff[sc.parent]
		if locals != SYMBOL_TABLE_ID_NONE || exp_sym != SYMBOL_ID_NONE {
			scopes[i] = Lexical_Scope{
				parent      = par_eff,
				locals      = locals,
				exports_sym = exp_sym,
				node_id     = nid,
			}
			eff[i] = u32(i)
		} else {
			eff[i] = par_eff
			scopes[i] = scopes[par_eff]
		}
	}

	return arena.alloc_slice_clone_fast(&b.pb.arena, b.scopes[:n])
}

@(private = "package")
_record_node :: #force_inline proc "contextless" (
	b: ^File_Binder,
	id: syntax.Node_Id,
	node: ast.Ast_Node,
	parent_id: syntax.Node_Id,
) {
	if id == syntax.NODE_ID_NONE || int(id) >= len(b.nodes) {
		return
	}
	b.nodes[id] = node
	b.parents[id] = parent_id
	b.node_scope[id] = b.current_scope
}

@(private = "package")
_set_node_symbol :: #force_inline proc "contextless" (b: ^File_Binder, id: syntax.Node_Id, sym: Symbol_Id) {
	if id == syntax.NODE_ID_NONE || int(id) >= len(b.node_symbol) {
		return
	}
	b.node_symbol[id] = sym
}

@(private = "package")
_set_node_flow :: #force_inline proc "contextless" (b: ^File_Binder, id: syntax.Node_Id, flow: Flow_Id) {
	if id == syntax.NODE_ID_NONE || int(id) >= len(b.node_flow) {
		return
	}
	b.node_flow[id] = flow
}

@(private = "package")
_intern_copy :: proc(b: ^File_Binder, s: string) -> str.Atom {
	atom, err := _pb_intern_copy(b.pb, s)
	if err != nil {
		b.oom = true
		return str.ATOM_EMPTY
	}
	return atom
}

@(private = "package")
_intern_private :: proc(b: ^File_Binder, name: string) -> str.Atom {
	buf: [256]u8 = ---
	if len(name) + 1 <= len(buf) {
		buf[0] = '#'
		copy(buf[1:], name)
		return _intern_copy(b, string(buf[:len(name) + 1]))
	}
	joined, err := strings.concatenate({"#", name}, b.alloc)
	if err != nil {
		b.oom = true
		return str.ATOM_EMPTY
	}
	return _intern_copy(b, joined)
}

@(private = "package")
_ensure_locals :: proc(b: ^File_Binder, node_id: syntax.Node_Id) -> Symbol_Table_Id {
	if node_id == syntax.NODE_ID_NONE || int(node_id) >= len(b.node_locals) {
		return SYMBOL_TABLE_ID_NONE
	}
	if b.node_locals[node_id] != SYMBOL_TABLE_ID_NONE {
		return b.node_locals[node_id]
	}
	tid, err := symbol_table_pool_alloc(&b.pb.tables)
	if err != nil {
		b.oom = true
		return SYMBOL_TABLE_ID_NONE
	}
	b.node_locals[node_id] = tid
	return tid
}

@(private = "package")
_ensure_members :: proc(b: ^File_Binder, sym_id: Symbol_Id) -> Symbol_Table_Id {
	sym := get_symbol(b.pb, sym_id)
	if sym == nil {
		return SYMBOL_TABLE_ID_NONE
	}
	if sym.members != SYMBOL_TABLE_ID_NONE {
		return sym.members
	}
	tid, err := symbol_table_pool_alloc(&b.pb.tables)
	if err != nil {
		b.oom = true
		return SYMBOL_TABLE_ID_NONE
	}
	sym.members = tid
	return tid
}

@(private = "package")
_ensure_exports :: proc(b: ^File_Binder, sym_id: Symbol_Id) -> Symbol_Table_Id {
	sym := get_symbol(b.pb, sym_id)
	if sym == nil {
		return SYMBOL_TABLE_ID_NONE
	}
	if sym.exports != SYMBOL_TABLE_ID_NONE {
		return sym.exports
	}
	tid, err := symbol_table_pool_alloc(&b.pb.tables)
	if err != nil {
		b.oom = true
		return SYMBOL_TABLE_ID_NONE
	}
	sym.exports = tid
	return tid
}

@(private = "package", require_results)
_new_symbol :: proc(
	b: ^File_Binder,
	name: str.Atom,
	flags: Check_Symbol_Flags,
	parent: Symbol_Id,
	decl: Node_Ref,
	is_value_decl: bool = true,
) -> Symbol_Id {
	sym_id, err := _pb_alloc_symbol(b.pb, name, flags, parent, decl, is_value_decl)
	if err != nil {
		b.oom = true
		return SYMBOL_ID_NONE
	}
	return sym_id
}

@(private = "file")
_Member_Dup_Check :: enum u8 {
	None       = 0,
	Class_Body = 1,
	Type_Body  = 2,
}

// Declare or merge a symbol into `table_id` using TypeScript's includes/excludes rules.
// Emits DIAG_T_DUPLICATE_IDENTIFIER on incompatible redeclarations.
@(private = "package")
_declare_in_table :: proc(
	b: ^File_Binder,
	table_id: Symbol_Table_Id,
	parent: Symbol_Id,
	name: str.Atom,
	flags: Check_Symbol_Flags,
	excludes: Check_Symbol_Flags,
	decl_node_id: syntax.Node_Id,
	is_value_decl: bool = true,
	prefer_overwrite_value_decl: bool = false,
	dup_mode: _Member_Dup_Check = .None,
	dup_body_id: syntax.Node_Id = syntax.NODE_ID_NONE,
) -> Symbol_Id {
	if table_id == SYMBOL_TABLE_ID_NONE || name == str.ATOM_EMPTY {
		return SYMBOL_ID_NONE
	}
	decl_ref := Node_Ref{file = b.file_id, node = decl_node_id}

	existing_id, found := symbol_table_pool_get(&b.pb.tables, table_id, name)
	if intrinsics.likely(!found) {
		sym_id := _new_symbol(b, name, flags, parent, decl_ref, is_value_decl)
		if sym_id != SYMBOL_ID_NONE {
			if set_err := _symbol_table_pool_insert_new(&b.pb.tables, table_id, name, sym_id); set_err != nil {
				b.oom = true
			}
		}
		return sym_id
	}

	existing := get_symbol(b.pb, existing_id)
	if existing == nil {
		return existing_id
	}

	// Same-body member duplicate & merged-member modifier conflict checks run ONLY on collision.
	if dup_mode != .None && !b.is_declaration_file {
		if dup_mode == .Class_Body {
			_check_same_class_member_dup_existing(b, existing, name, flags, decl_node_id, prefer_overwrite_value_decl)
		} else {
			_check_same_type_body_member_dup_existing(b, existing, name, flags, dup_body_id, decl_node_id)
		}
	}

	// Check mutual compatibility.
	existing_excludes := check_symbol_flags_excludes(existing.flags)
	if (existing.flags & excludes) != {} || (flags & existing_excludes) != {} {
		_emit_duplicate_ident(b, name, decl_node_id, existing)
		return existing_id
	}

	// Legal declaration merge!
	// TS2813 / TS2814: Functions can only merge with ambient classes (`declare class`), never non-ambient classes.
	if !b.is_declaration_file && !b.in_ambient {
		if (.Class in flags) && (.Function in existing.flags) && (.Ambient not_in flags) {
			_emit_duplicate_ident(b, name, decl_node_id, existing)
			return existing_id
		}
		if (.Function in flags) && (.Class in existing.flags) && (.Ambient not_in existing.flags) {
			_emit_duplicate_ident(b, name, decl_node_id, existing)
			return existing_id
		}
	}
	if (.Class in flags || .Function in flags) && (.Ambient not_in flags) && (.Value_Module in existing.flags) {
		_check_namespace_before_class_or_fn(b, existing)
	}
	existing.flags |= flags
	if decl_node_id != syntax.NODE_ID_NONE {
		if app_err := _pb_symbol_add_decl(b.pb, existing_id, decl_ref); app_err != nil {
			b.oom = true
		}
		if is_value_decl && (existing.value_declaration == NODE_REF_NONE || prefer_overwrite_value_decl) {
			existing.value_declaration = decl_ref
		}
	}
	return existing_id
}

// Declare a binding in the active scope container (and export table if exported).
@(private = "package")
_declare_in_scope :: proc(
	b: ^File_Binder,
	container_node_id: syntax.Node_Id,
	name: str.Atom,
	flags: Check_Symbol_Flags,
	excludes: Check_Symbol_Flags,
	decl_node_id: syntax.Node_Id,
	is_exported: bool,
	is_value_decl: bool = true,
	prefer_overwrite_value_decl: bool = false,
) -> Symbol_Id {
	if is_exported && b.container_sym != SYMBOL_ID_NONE {
		// Check for conflict with non-exported local of same name in same container.
		// Check for collision/merge with enclosing function parameter scope when binding inside a Function_Body.
	if b.fn_param_container != syntax.NODE_ID_NONE && container_node_id == b.fn_body_container {
		if int(b.fn_param_container) < len(b.node_locals) {
			if param_tbl := b.node_locals[b.fn_param_container]; param_tbl != SYMBOL_TABLE_ID_NONE {
				if param_id, has_param := symbol_table_pool_get(&b.pb.tables, param_tbl, name); has_param {
					if param_sym := get_symbol(b.pb, param_id); param_sym != nil {
						param_excludes := check_symbol_flags_excludes(param_sym.flags)
						if (param_sym.flags & excludes) != {} || (flags & param_excludes) != {} {
							_emit_duplicate_ident(b, name, decl_node_id, param_sym)
							return param_id
						}
						if .Function_Scoped_Variable in flags && .Function_Scoped_Variable in param_sym.flags {
							if decl_node_id != syntax.NODE_ID_NONE {
								decl_ref := Node_Ref{file = b.file_id, node = decl_node_id}
								if app_err := _pb_symbol_add_decl(b.pb, param_id, decl_ref); app_err != nil {
									b.oom = true
								}
								if is_value_decl && (param_sym.value_declaration == NODE_REF_NONE || prefer_overwrite_value_decl) {
									param_sym.value_declaration = decl_ref
								}
							}
							return param_id
						}
					}
				}
			}
		}
	}

	local_tbl := _ensure_locals(b, container_node_id)
		if local_id, has_local := symbol_table_pool_get(&b.pb.tables, local_tbl, name); has_local {
			if local_sym := get_symbol(b.pb, local_id); local_sym != nil {
				if (local_sym.flags & excludes) != {} || (flags & check_symbol_flags_excludes(local_sym.flags)) != {} {
					_emit_duplicate_ident(b, name, decl_node_id, local_sym)
				}
			}
		}
		exp_tbl := _ensure_exports(b, b.container_sym)
		return _declare_in_table(
			b,
			exp_tbl,
			b.container_sym,
			name,
			flags,
			excludes,
			decl_node_id,
			is_value_decl,
			prefer_overwrite_value_decl,
		)
	}

	// Non-exported local: check conflict with exported symbol in same module/namespace container.
	if b.container_sym != SYMBOL_ID_NONE && container_node_id == b.var_container {
		if cont := get_symbol(b.pb, b.container_sym); cont != nil && cont.exports != SYMBOL_TABLE_ID_NONE {
			if exp_id, has_exp := symbol_table_pool_get(&b.pb.tables, cont.exports, name); has_exp {
				if exp_sym := get_symbol(b.pb, exp_id); exp_sym != nil {
					if ((exp_sym.flags & excludes) != {} || (flags & check_symbol_flags_excludes(exp_sym.flags)) != {}) &&
						_symbol_has_decl_in_container(b, exp_sym, container_node_id) {
						_emit_duplicate_ident(b, name, decl_node_id, exp_sym)
					}
				}
			}
		}
	}

	// Check for collision/merge with enclosing function parameter scope when binding inside a Function_Body.
	if b.fn_param_container != syntax.NODE_ID_NONE && container_node_id == b.fn_body_container {
		if int(b.fn_param_container) < len(b.node_locals) {
			if param_tbl := b.node_locals[b.fn_param_container]; param_tbl != SYMBOL_TABLE_ID_NONE {
				if param_id, has_param := symbol_table_pool_get(&b.pb.tables, param_tbl, name); has_param {
					if param_sym := get_symbol(b.pb, param_id); param_sym != nil {
						param_excludes := check_symbol_flags_excludes(param_sym.flags)
						if (param_sym.flags & excludes) != {} || (flags & param_excludes) != {} {
							_emit_duplicate_ident(b, name, decl_node_id, param_sym)
							return param_id
						}
						if .Function_Scoped_Variable in flags && .Function_Scoped_Variable in param_sym.flags {
							if decl_node_id != syntax.NODE_ID_NONE {
								decl_ref := Node_Ref{file = b.file_id, node = decl_node_id}
								if app_err := _pb_symbol_add_decl(b.pb, param_id, decl_ref); app_err != nil {
									b.oom = true
								}
								if is_value_decl && (param_sym.value_declaration == NODE_REF_NONE || prefer_overwrite_value_decl) {
									param_sym.value_declaration = decl_ref
								}
							}
							return param_id
						}
					}
				}
			}
		}
	}

	local_tbl := _ensure_locals(b, container_node_id)
	return _declare_in_table(
		b,
		local_tbl,
		SYMBOL_ID_NONE,
		name,
		flags,
		excludes,
		decl_node_id,
		is_value_decl,
		prefer_overwrite_value_decl,
	)
}

@(private = "file", cold)
_emit_duplicate_ident :: #force_no_inline proc(
	b: ^File_Binder,
	name: str.Atom,
	decl_node_id: syntax.Node_Id,
	existing: ^Check_Symbol,
) {
	if b.pb.diags == nil {
		return
	}
	err_span := sp.SPAN_NONE
	if decl_node_id != syntax.NODE_ID_NONE && int(decl_node_id) < len(b.nodes) {
		err_span = ast.node_span(b.nodes[decl_node_id])
	}
	src_id := b.sf.id if b.sf != nil else sp.SOURCE_ID_NONE

	labels: []diag.Diag_Label
	if symbol_has_decls(existing) {
		prev_ref := existing.first_decl
		prev_span := sp.SPAN_NONE
		prev_src := src_id
		if prev_ref.file == b.file_id && prev_ref.node != syntax.NODE_ID_NONE && int(prev_ref.node) < len(b.nodes) {
			prev_span = ast.node_span(b.nodes[prev_ref.node])
		} else if int(prev_ref.file) < len(b.pb.files) {
			pf := &b.pb.files[prev_ref.file]
			if pf.sf != nil {
				prev_src = pf.sf.id
			}
			if prev_ref.node != syntax.NODE_ID_NONE && int(prev_ref.node) < len(pf.nodes) {
				prev_span = ast.node_span(pf.nodes[prev_ref.node])
			}
		}
		if prev_span != sp.SPAN_NONE {
			lbls, l_err := make([]diag.Diag_Label, 1, b.alloc)
			if l_err == nil {
				lbls[0] = diag.Diag_Label{
					span      = prev_span,
					source_id = prev_src,
					kind      = .Prev_Decl,
				}
				labels = lbls
			}
		}
	}

	diag.bag_push(b.pb.diags, diag.Diagnostic{
		span      = err_span,
		source_id = src_id,
		code      = diag.DIAG_T_DUPLICATE_IDENTIFIER,
		severity  = .Error,
		tag       = "duplicate_identifier",
		found     = str.interner_str(&b.pb.interner, name),
		labels    = labels,
	})
}

// TS2434: A non-ambient instantiated namespace declaration cannot precede the
// first non-ambient class or function declaration with which it is merged.
@(private = "file", cold)
_check_namespace_before_class_or_fn :: #force_no_inline proc(b: ^File_Binder, existing: ^Check_Symbol) {
	if b.pb.diags == nil || b.is_declaration_file || b.in_ambient {
		return
	}
	// If a non-ambient class or function already appeared earlier (e.g. an earlier
	// function overload signature), the namespace came AFTER the first class/function.
	it1 := symbol_decl_iter(b.pb, existing)
	for prev_ref in symbol_decl_next(&it1) {
		if prev_ref.file != b.file_id || prev_ref.node == syntax.NODE_ID_NONE || int(prev_ref.node) >= len(b.nodes) {
			continue
		}
		#partial switch prev in b.nodes[prev_ref.node] {
		case ^ast.Class_Node:
			if prev != nil && (.Declare not_in prev.flags) {
				return
			}
		case ^ast.Function_Node:
			if prev != nil && (.Declare not_in prev.flags) {
				return
			}
		}
	}

	src_id := b.sf.id if b.sf != nil else sp.SOURCE_ID_NONE
	sym_name := str.interner_str(&b.pb.interner, existing.name)
	it2 := symbol_decl_iter(b.pb, existing)
	for prev_ref in symbol_decl_next(&it2) {
		if prev_ref.file != b.file_id || prev_ref.node == syntax.NODE_ID_NONE || int(prev_ref.node) >= len(b.nodes) {
			continue
		}
		if md, is_md := b.nodes[prev_ref.node].(^ast.Ts_Module_Declaration); is_md && md != nil {
			if !md.declare && _is_namespace_instantiated(md, b.nodes[:], b.parents[:]) {
				diag.bag_push(b.pb.diags, diag.Diagnostic{
					span      = md.span,
					source_id = src_id,
					code      = diag.DIAG_T_INVALID_NAMESPACE,
					severity  = .Error,
					tag       = "namespace_before_merged_decl",
					found     = sym_name,
				})
			}
		}
	}
}

@(private = "file")
_detect_external_module :: proc "contextless" (prog: ^ast.Program, desc: source.Source_Descriptor) -> bool {
	if desc.module_kind == .Module {
		return true
	}
	if desc.module_kind == .Script {
		return false
	}
	if .Has_Top_Level_Await in prog.flags || .Import_Meta in prog.present_kinds {
		return true
	}
	for stmt in prog.body {
		#partial switch s in stmt {
		case ^ast.Import_Declaration,
		     ^ast.Export_Declaration,
		     ^ast.Export_Named_Declaration,
		     ^ast.Export_From_Declaration,
		     ^ast.Export_Default_Declaration,
		     ^ast.Export_All_Declaration,
		     ^ast.Ts_Export_Assignment:
			if s != nil {
				return true
			}
		case ^ast.Ts_Import_Equals_Declaration:
			if s != nil {
				if _, is_ext := s.module_reference.(^ast.Ts_External_Module_Reference); is_ext {
					return true
				}
			}
		}
	}
	return false
}

@(private = "package")
_stmts_have_export_decls :: proc "contextless" (stmts: []ast.Stmt) -> bool {
	for stmt in stmts {
		#partial switch s in stmt {
		case ^ast.Export_Named_Declaration,
		     ^ast.Export_From_Declaration,
		     ^ast.Export_Default_Declaration,
		     ^ast.Export_All_Declaration,
		     ^ast.Ts_Export_Assignment:
			if s != nil {
				return true
			}
		}
	}
	return false
}

@(private = "package")
_should_export_current :: #force_inline proc "contextless" (b: ^File_Binder) -> bool {
	return b.export_next_decl || (b.in_export_context && b.block_container == b.var_container)
}

// =============================================================================
// Early-Error, Strict-Mode, Jump-Target, Overload & Duplicate Helpers
// =============================================================================

@(private = "package", cold)
_emit_binder_error :: #force_no_inline proc(
	b: ^File_Binder,
	code: diag.Diag_Code,
	span: sp.Span,
	tag: string,
	found: string = "",
) {
	if b.pb.diags == nil {
		return
	}
	src_id := b.sf.id if b.sf != nil else sp.SOURCE_ID_NONE
	diag.bag_push(b.pb.diags, diag.Diagnostic{
		span      = span,
		source_id = src_id,
		code      = code,
		severity  = .Error,
		tag       = tag,
		found     = found,
	})
}

@(private = "package", require_results)
_directives_have_use_strict :: proc "contextless" (directives: []^ast.Directive) -> bool {
	for d in directives {
		if d != nil && d.directive == "use strict" {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_is_ts_module_block_node :: proc "contextless" (node: ast.Ast_Node) -> bool {
	_, ok := node.(^ast.Ts_Module_Block)
	return ok
}

// Return true iff `node_id` in `b.file_id` has `container_node_id` as its direct enclosing
// `Program` / `Ts_Module_Declaration` container.
@(private = "file", require_results)
_decl_in_container_node :: proc "contextless" (
	b: ^File_Binder,
	node_id: syntax.Node_Id,
	container_node_id: syntax.Node_Id,
) -> bool {
	if node_id == syntax.NODE_ID_NONE || container_node_id == syntax.NODE_ID_NONE || int(node_id) >= len(b.parents) {
		return false
	}
	cur := b.parents[node_id]
	walk: for steps := 0; steps < 64 && cur != syntax.NODE_ID_NONE && int(cur) < len(b.nodes); steps += 1 {
		if cur == container_node_id {
			return true
		}
		#partial switch _ in b.nodes[cur] {
		case ^ast.Ts_Module_Declaration, ^ast.Program, ^ast.Class_Node, ^ast.Function_Node, ^ast.Arrow_Function_Expr:
			break walk
		}
		if int(cur) >= len(b.parents) {
			break
		}
		cur = b.parents[cur]
	}
	return false
}

// Return true iff `sym` has at least one declaration in `b.file_id` whose enclosing
// `Program` / `Ts_Module_Declaration` container equals `container_node_id`.
@(private = "file", require_results)
_symbol_has_decl_in_container :: proc "contextless" (
	b: ^File_Binder,
	sym: ^Check_Symbol,
	container_node_id: syntax.Node_Id,
) -> bool {
	if sym == nil || container_node_id == syntax.NODE_ID_NONE {
		return false
	}
	it := symbol_decl_iter(b.pb, sym)
	for ref in symbol_decl_next(&it) {
		if ref.file == b.file_id && _decl_in_container_node(b, ref.node, container_node_id) {
			return true
		}
	}
	return false
}

@(private = "package")
_check_strict_binding_name :: #force_inline proc(b: ^File_Binder, name: string, span: sp.Span) {
	if !b.in_strict || b.is_declaration_file || b.in_ambient || len(name) < 3 {
		return
	}
	switch name[0] {
	case 'a', 'e', 'i', 'l', 'p', 's', 'y':
		_check_strict_binding_name_slow(b, name, span)
	}
}

@(private = "file", cold)
_check_strict_binding_name_slow :: #force_no_inline proc(b: ^File_Binder, name: string, span: sp.Span) {
	switch name {
	case "eval", "arguments":
		_emit_binder_error(b, diag.DIAG_S_STRICT_MODE_ASSIGN, span, "strict_mode_binding", name)
	case "implements", "interface", "let", "package", "private", "protected", "public", "static", "yield":
		_emit_binder_error(b, diag.DIAG_S_RESERVED_KEYWORD, span, "strict_reserved_keyword", name)
	}
}

@(private = "package")
_check_strict_reserved_word :: #force_inline proc(b: ^File_Binder, name: string, span: sp.Span) {
	if !b.in_strict || b.is_declaration_file || b.in_ambient || len(name) < 3 {
		return
	}
	switch name[0] {
	case 'i', 'l', 'p', 's', 'y':
		_check_strict_reserved_word_slow(b, name, span)
	}
}

@(private = "file", cold)
_check_strict_reserved_word_slow :: #force_no_inline proc(b: ^File_Binder, name: string, span: sp.Span) {
	switch name {
	case "implements", "interface", "let", "package", "private", "protected", "public", "static", "yield":
		_emit_binder_error(b, diag.DIAG_S_RESERVED_KEYWORD, span, "strict_reserved_keyword", name)
	}
}

@(private = "file")
_check_eval_or_arguments_assign :: #force_inline proc(b: ^File_Binder, ident: ^ast.Ident_Ref) {
	if ident == nil || !b.in_strict || b.is_declaration_file || b.in_ambient {
		return
	}
	if ident.name == "eval" || ident.name == "arguments" {
		_emit_binder_error(b, diag.DIAG_S_STRICT_MODE_ASSIGN, ident.span, "strict_mode_assign", ident.name)
	}
}

@(private = "package")
_check_simple_assign_target_strict_eval :: proc(b: ^File_Binder, target: ast.Simple_Assign_Target) {
	if !b.in_strict || b.is_declaration_file || b.in_ambient || target == nil {
		return
	}
	#partial switch t in target {
	case ^ast.Ident_Ref:
		_check_eval_or_arguments_assign(b, t)
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			if ir, ok := ast.expr_without_parens(t.expression).(^ast.Ident_Ref); ok {
				_check_eval_or_arguments_assign(b, ir)
			}
		}
	case ^ast.Ts_As_Expr:
		if t != nil {
			if ir, ok := ast.expr_without_parens(t.expression).(^ast.Ident_Ref); ok {
				_check_eval_or_arguments_assign(b, ir)
			}
		}
	case ^ast.Ts_Satisfies_Expr:
		if t != nil {
			if ir, ok := ast.expr_without_parens(t.expression).(^ast.Ident_Ref); ok {
				_check_eval_or_arguments_assign(b, ir)
			}
		}
	case ^ast.Ts_Type_Assertion:
		if t != nil {
			if ir, ok := ast.expr_without_parens(t.expression).(^ast.Ident_Ref); ok {
				_check_eval_or_arguments_assign(b, ir)
			}
		}
	}
}

@(private = "package")
_check_assign_target_strict_eval :: proc(b: ^File_Binder, target: ast.Assign_Target) {
	if !b.in_strict || b.is_declaration_file || b.in_ambient || target == nil {
		return
	}
	switch t in target {
	case ^ast.Invalid_Expr, ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr, ^ast.Private_Field_Expr:
	case ^ast.Ident_Ref:
		_check_eval_or_arguments_assign(b, t)
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			if ir, ok := ast.expr_without_parens(t.expression).(^ast.Ident_Ref); ok {
				_check_eval_or_arguments_assign(b, ir)
			}
		}
	case ^ast.Ts_As_Expr:
		if t != nil {
			if ir, ok := ast.expr_without_parens(t.expression).(^ast.Ident_Ref); ok {
				_check_eval_or_arguments_assign(b, ir)
			}
		}
	case ^ast.Ts_Satisfies_Expr:
		if t != nil {
			if ir, ok := ast.expr_without_parens(t.expression).(^ast.Ident_Ref); ok {
				_check_eval_or_arguments_assign(b, ir)
			}
		}
	case ^ast.Ts_Type_Assertion:
		if t != nil {
			if ir, ok := ast.expr_without_parens(t.expression).(^ast.Ident_Ref); ok {
				_check_eval_or_arguments_assign(b, ir)
			}
		}
	case ^ast.Array_Assign_Target:
		if t != nil {
			for elem in t.elements {
				switch el in elem {
				case ^ast.Elision:
				case ^ast.Assign_Target_With_Default:
					if el != nil {
						_check_assign_target_strict_eval(b, el.binding)
					}
				case ast.Assign_Target:
					_check_assign_target_strict_eval(b, el)
				}
			}
			if t.rest != nil {
				_check_assign_target_strict_eval(b, t.rest.target)
			}
		}
	case ^ast.Object_Assign_Target:
		if t != nil {
			for prop in t.properties {
				switch pr in prop {
				case ^ast.Assign_Target_Property_Ident:
					if pr != nil {
						_check_eval_or_arguments_assign(b, pr.binding)
					}
				case ^ast.Assign_Target_Property_Property:
					if pr != nil {
						switch mb in pr.binding {
						case ^ast.Assign_Target_With_Default:
							if mb != nil {
								_check_assign_target_strict_eval(b, mb.binding)
							}
						case ast.Assign_Target:
							_check_assign_target_strict_eval(b, mb)
						}
					}
				}
			}
			if t.rest != nil {
				_check_assign_target_strict_eval(b, t.rest.target)
			}
		}
	}
}

@(private = "package")
_check_predefined_type_name :: #force_inline proc(b: ^File_Binder, name: string, span: sp.Span) {
	if len(name) < 3 || len(name) > 9 {
		return
	}
	switch name[0] {
	case 'a', 'b', 'n', 'o', 's', 'u', 'v':
		_check_predefined_type_name_slow(b, name, span)
	}
}

@(private = "file", cold)
_check_predefined_type_name_slow :: #force_no_inline proc(b: ^File_Binder, name: string, span: sp.Span) {
	switch name {
	case "any", "unknown", "never", "number", "bigint", "boolean", "string", "symbol", "void", "object", "undefined":
		_emit_binder_error(b, diag.DIAG_S_RESERVED_KEYWORD, span, "predefined_type_name", name)
	}
}

@(private = "package")
_check_numeric_literal_strict :: proc(b: ^File_Binder, lit: ^ast.Numeric_Literal) {
	if lit.base == .Legacy_Octal {
		_emit_binder_error(b, diag.DIAG_S_STRICT_LITERAL, lit.span, "legacy_octal_literal", lit.raw)
		return
	}
	if .Has_Leading_Zero in lit.flags {
		_emit_binder_error(b, diag.DIAG_S_STRICT_LITERAL, lit.span, "leading_zero_decimal", lit.raw)
		return
	}
	if len(lit.raw) >= 2 && lit.raw[0] == '0' && lit.raw[1] >= '0' && lit.raw[1] <= '9' {
		all_octal := true
		for i in 1 ..< len(lit.raw) {
			if lit.raw[i] < '0' || lit.raw[i] > '7' {
				all_octal = false
				break
			}
		}
		tag := "legacy_octal_literal" if all_octal else "leading_zero_decimal"
		_emit_binder_error(b, diag.DIAG_S_STRICT_LITERAL, lit.span, tag, lit.raw)
	}
}

@(private = "package", require_results)
_stmt_forbids_label :: proc "contextless" (stmt: ast.Stmt, in_strict: bool) -> bool {
	if stmt == nil {
		return false
	}
	#partial switch s in stmt {
	case ^ast.Variable_Declaration:
		if s == nil {
			return false
		}
		return in_strict || s.kind != .Var
	case ^ast.Function_Node:
		return in_strict
	case ^ast.Class_Node,
	     ^ast.Ts_Interface_Declaration,
	     ^ast.Ts_Type_Alias_Declaration,
	     ^ast.Ts_Enum_Declaration,
	     ^ast.Ts_Module_Declaration,
	     ^ast.Ts_Import_Equals_Declaration,
	     ^ast.Import_Declaration,
	     ^ast.Export_Declaration,
	     ^ast.Export_Named_Declaration,
	     ^ast.Export_From_Declaration,
	     ^ast.Export_Default_Declaration,
	     ^ast.Export_All_Declaration,
	     ^ast.Ts_Export_Assignment,
	     ^ast.Ts_Namespace_Export_Declaration:
		return true
	}
	return false
}

@(private = "package", require_results)
_stmt_is_labeled_iteration :: proc "contextless" (stmt: ast.Stmt) -> bool {
	cur := stmt
	for steps := 0; steps < 32 && cur != nil; steps += 1 {
		#partial switch s in cur {
		case ^ast.Labeled_Stmt:
			if s == nil {
				return false
			}
			cur = s.body
		case ^ast.For_Stmt, ^ast.For_In_Stmt, ^ast.For_Of_Stmt, ^ast.While_Stmt, ^ast.Do_While_Stmt:
			return true
		case:
			return false
		}
	}
	return false
}

@(private = "package")
_check_labeled_jump_target :: proc(b: ^File_Binder, label_name: string, label_span: sp.Span, is_continue: bool) {
	atom, found_atom := str.interner_lookup(&b.pb.interner, label_name)
	if !found_atom {
		_emit_binder_error(b, diag.DIAG_S_INVALID_LABEL, label_span, "undefined_label", label_name)
		return
	}
	for i := len(b.label_stack) - 1; i >= b.jump_boundary; i -= 1 {
		if b.label_stack[i].name == atom {
			if is_continue && !b.label_stack[i].is_iteration {
				_emit_binder_error(b, diag.DIAG_S_INVALID_LABEL, label_span, "continue_non_iteration_label", label_name)
			}
			return
		}
	}
	for i := b.jump_boundary - 1; i >= 0; i -= 1 {
		if b.label_stack[i].name == atom {
			_emit_binder_error(b, diag.DIAG_S_INVALID_LABEL, label_span, "label_crosses_boundary", label_name)
			return
		}
	}
	_emit_binder_error(b, diag.DIAG_S_INVALID_LABEL, label_span, "undefined_label", label_name)
}

@(private = "file", require_results)
_unwrap_stmt_function_decl :: proc "contextless" (stmt: ast.Stmt) -> (fn: ^ast.Function_Node, is_default: bool) {
	if stmt == nil {
		return nil, false
	}
	#partial switch s in stmt {
	case ^ast.Function_Node:
		return s, false
	case ^ast.Export_Declaration:
		if s != nil {
			if f, ok := s.declaration.(^ast.Function_Node); ok {
				return f, false
			}
		}
	case ^ast.Export_Default_Declaration:
		if s != nil {
			if f, ok := s.declaration.(^ast.Function_Node); ok {
				return f, true
			}
		}
	}
	return nil, false
}

// Validate non-ambient function overload adjacency & missing implementation (TS2391 / TS2389).
@(private = "package", cold)
_check_stmt_list_overloads :: #force_no_inline proc(b: ^File_Binder, stmts: []ast.Stmt) {
	for i in 0 ..< len(stmts) {
		fn, is_def := _unwrap_stmt_function_decl(stmts[i])
		if fn == nil || fn.body != nil || (.Declare in fn.flags) {
			continue
		}
		if i + 1 < len(stmts) {
			next_fn, next_def := _unwrap_stmt_function_decl(stmts[i + 1])
			if next_fn != nil && (.Declare not_in next_fn.flags) {
				same_name := false
				if fn.name != nil && next_fn.name != nil {
					same_name = fn.name.name == next_fn.name.name
				} else if fn.name == nil && next_fn.name == nil && is_def && next_def {
					same_name = true
				}
				if same_name {
					continue
				}
				if next_fn.body != nil && fn.name != nil {
					_emit_binder_error(b, diag.DIAG_T_MISSING_IMPLEMENTATION, fn.name.span, "function_impl_name_mismatch", fn.name.name)
					continue
				}
			}
		}
		err_span := fn.name.span if fn.name != nil else fn.span
		err_name := fn.name.name if fn.name != nil else "default"
		_emit_binder_error(b, diag.DIAG_T_MISSING_IMPLEMENTATION, err_span, "function_impl_missing", err_name)
	}
}

// Check TS2393: duplicate concrete function implementation on the same symbol.
@(private = "package")
_check_dup_function_impl :: proc(
	b: ^File_Binder,
	sym_id: Symbol_Id,
	cur_fn_id: syntax.Node_Id,
	span: sp.Span,
	name: string,
) {
	sym := get_symbol(b.pb, sym_id)
	if sym == nil || !symbol_has_multiple_decls(sym) {
		return
	}
	it := symbol_decl_iter(b.pb, sym)
	for ref in symbol_decl_next(&it) {
		if ref.file != b.file_id || ref.node == cur_fn_id || ref.node == syntax.NODE_ID_NONE || int(ref.node) >= len(b.nodes) {
			continue
		}
		if prev_fn, ok := b.nodes[ref.node].(^ast.Function_Node); ok && prev_fn != nil {
			if prev_fn.body != nil && (.Declare not_in prev_fn.flags) {
				_emit_binder_error(b, diag.DIAG_T_DUPLICATE_IDENTIFIER, span, "duplicate_function_implementation", name)
				return
			}
		}
	}
}

// Check TS2309: `export =` cannot coexist with other exported elements.
@(private = "package", cold)
_check_export_assignment_conflict :: #force_no_inline proc(b: ^File_Binder, stmts: []ast.Stmt) {
	if b.is_declaration_file || len(stmts) < 2 {
		return
	}
	has_ea := false
	has_other := false
	for stmt in stmts {
		#partial switch s in stmt {
		case ^ast.Ts_Export_Assignment:
			if s != nil {
				has_ea = true
			}
		case ^ast.Export_Named_Declaration:
			if s != nil && s.export_kind != .Type && len(s.specifiers) > 0 {
				has_other = true
			}
		case ^ast.Export_From_Declaration:
			if s != nil && s.export_kind != .Type && len(s.specifiers) > 0 {
				has_other = true
			}
		case ^ast.Export_Declaration:
			if s != nil {
				#partial switch d in s.declaration {
				case ^ast.Ts_Interface_Declaration, ^ast.Ts_Type_Alias_Declaration:
					// Type-only exports do not conflict with `export =`.
				case ^ast.Ts_Module_Declaration:
					if d != nil && _is_namespace_instantiated(d, b.nodes, b.parents) {
						has_other = true
					}
				case ^ast.Ts_Import_Equals_Declaration:
					if d != nil && d.import_kind != .Type && !b.in_ambient {
						has_other = true
					}
				case:
					has_other = true
				}
			}
		case ^ast.Export_Default_Declaration, ^ast.Export_All_Declaration:
			has_other = true
		}
	}
	if has_ea && has_other {
		for stmt in stmts {
			if ea, ok := stmt.(^ast.Ts_Export_Assignment); ok && ea != nil {
				_emit_binder_error(b, diag.DIAG_T_EXPORT_ASSIGNMENT_CONFLICT, ea.span, "export_assignment_conflict", "export =")
			}
		}
	}
}

@(private = "file", require_results)
_simple_expr_same :: proc "contextless" (a, c: ast.Expr) -> bool {
	ua := ast.expr_without_parens(a)
	uc := ast.expr_without_parens(c)
	#partial switch ea in ua {
	case ^ast.Ident_Ref:
		ec, ok := uc.(^ast.Ident_Ref)
		return ok && ea != nil && ec != nil && ea.name == ec.name
	case ^ast.Static_Member_Expr:
		ec, ok := uc.(^ast.Static_Member_Expr)
		return ok && ea != nil && ec != nil && ea.property.name == ec.property.name && _simple_expr_same(ea.object, ec.object)
	}
	return false
}

@(private = "file", require_results)
_method_keys_compatible :: proc(b: ^File_Binder, a, c: ^ast.Method_Definition) -> bool {
	a_atom, a_ok := _property_key_atom(b, a.key, .Computed in a.flags)
	c_atom, c_ok := _property_key_atom(b, c.key, .Computed in c.flags)
	if a_ok && c_ok {
		return a_atom == c_atom
	}
	if a_ok != c_ok {
		return false
	}
	ae, ae_ok := ast.property_key_as_expr(a.key)
	ce, ce_ok := ast.property_key_as_expr(c.key)
	if ae_ok && ce_ok {
		return _simple_expr_same(ae, ce)
	}
	return true
}

@(private = "file", require_results)
_effective_overload_accessibility :: #force_inline proc "contextless" (acc: ast.Ts_Accessibility) -> ast.Ts_Accessibility {
	if acc == .Private || acc == .Protected {
		return acc
	}
	return .Public
}

// Validate non-ambient class constructor & method overloads, overload accessibility (TS2385),
// and duplicate constructors (TS2390 / TS2391 / TS2389 / TS2393).
@(private = "package", cold)
_check_class_body_overloads :: #force_no_inline proc(b: ^File_Binder, cls: ^ast.Class_Node) {
	if cls == nil || cls.body == nil {
		return
	}
	elems := cls.body.body
	seen_ctor_impl := false
	ctor_count := 0
	ctor_canonical_acc := ast.Ts_Accessibility.Public
	has_ctor_impl := false
	for i in 0 ..< len(elems) {
		m, is_m := elems[i].(^ast.Method_Definition)
		if !is_m || m == nil {
			continue
		}
		if m.kind == .Constructor {
			if ctor_count == 0 {
				ctor_canonical_acc = _effective_overload_accessibility(m.accessibility)
			}
			ctor_count += 1
			if m.value != nil && m.value.body != nil {
				if seen_ctor_impl {
					_emit_binder_error(b, diag.DIAG_S_INVALID_CLASS, ast.property_key_span(m.key), "duplicate_constructor", "constructor")
				}
				seen_ctor_impl = true
				if !has_ctor_impl {
					has_ctor_impl = true
					ctor_canonical_acc = _effective_overload_accessibility(m.accessibility)
				}
				continue
			}
		}
		if m.value == nil || m.value.body != nil || (.Abstract in m.flags) || (.Optional in m.flags) || (.Declare in m.flags) {
			continue
		}
		if m.kind == .Get || m.kind == .Set {
			_emit_binder_error(b, diag.DIAG_T_MISSING_IMPLEMENTATION, ast.property_key_span(m.key), "accessor_without_body")
			continue
		}
		if i + 1 < len(elems) {
			if next_m, ok := elems[i + 1].(^ast.Method_Definition); ok && next_m != nil {
				if next_m.kind == m.kind &&
					(.Static in next_m.flags) == (.Static in m.flags) &&
					(.Abstract not_in next_m.flags) &&
					(.Declare not_in next_m.flags) {
					if m.kind == .Constructor || _method_keys_compatible(b, m, next_m) {
						if m.kind != .Constructor &&
							_effective_overload_accessibility(m.accessibility) != _effective_overload_accessibility(next_m.accessibility) {
							_emit_binder_error(b, diag.DIAG_T_INVALID_MODIFIER, ast.property_key_span(m.key), "overload_accessibility_mismatch")
						}
						continue
					}
					if next_m.value != nil && next_m.value.body != nil {
						_emit_binder_error(b, diag.DIAG_T_MISSING_IMPLEMENTATION, ast.property_key_span(m.key), "method_impl_name_mismatch")
						continue
					}
				}
			}
		}
		tag := "constructor_impl_missing" if m.kind == .Constructor else "method_impl_missing"
		_emit_binder_error(b, diag.DIAG_T_MISSING_IMPLEMENTATION, ast.property_key_span(m.key), tag)
	}
	// TS2385: Constructor overload signatures must all have the same effective accessibility.
	if ctor_count >= 2 {
		for elem in elems {
			m, is_m := elem.(^ast.Method_Definition)
			if !is_m || m == nil || m.kind != .Constructor {
				continue
			}
			if _effective_overload_accessibility(m.accessibility) != ctor_canonical_acc {
				_emit_binder_error(b, diag.DIAG_T_INVALID_MODIFIER, ast.property_key_span(m.key), "overload_accessibility_mismatch", "constructor")
			}
		}
	}
}

// Return true iff `ref` is a member declaration directly owned by `class_body_id`
// (either a direct class element whose parent is `class_body_id`, or a constructor parameter property).
@(private = "file", require_results)
_decl_belongs_to_class_body :: proc "contextless" (
	b: ^File_Binder,
	ref: Node_Ref,
	class_body_id: syntax.Node_Id,
) -> bool {
	if ref.file != b.file_id || class_body_id == syntax.NODE_ID_NONE || ref.node == syntax.NODE_ID_NONE || int(ref.node) >= len(b.parents) {
		return false
	}
	par := b.parents[ref.node]
	if par == class_body_id {
		return true
	}
	// Constructor parameter property: Formal_Parameter -> Formal_Parameters -> Function_Node -> Method_Definition -> Class_Body.
	cur := par
	for steps := 0; steps < 5 && cur != syntax.NODE_ID_NONE && int(cur) < len(b.parents); steps += 1 {
		cur = b.parents[cur]
		if cur == class_body_id {
			return true
		}
	}
	return false
}

@(private = "file")
_PROP_IDENTICAL_MOD_MASK :: Check_Symbol_Flags{.Optional, .Private, .Protected, .Readonly, .Abstract, .Static}

@(private = "file", require_results)
_prop_node_modifier_flags :: proc "contextless" (node: ast.Ast_Node) -> (mods: Check_Symbol_Flags, is_prop_like: bool) {
	#partial switch n in node {
	case ^ast.Property_Definition:
		if n != nil {
			return _class_member_flags(n.flags, n.accessibility) & _PROP_IDENTICAL_MOD_MASK, true
		}
	case ^ast.Accessor_Property:
		if n != nil {
			return _class_member_flags(n.flags, n.accessibility) & _PROP_IDENTICAL_MOD_MASK, true
		}
	case ^ast.Formal_Parameter:
		if n != nil {
			f := _accessibility_to_flag(n.accessibility)
			if .Readonly in n.flags {
				f += {.Readonly}
			}
			if .Optional in n.flags {
				f += {.Optional}
			}
			return f & _PROP_IDENTICAL_MOD_MASK, true
		}
	case ^ast.Ts_Property_Signature:
		if n != nil {
			f: Check_Symbol_Flags
			if n.optional {
				f += {.Optional}
			}
			if n.readonly {
				f += {.Readonly}
			}
			return f, true
		}
	}
	return {}, false
}

// Check duplicate fields / property+accessor / duplicate getters or setters / duplicate concrete
// method bodies within the SAME Class_Body, and conflicting modifiers (TS2687) across merged
// class/interface declarations. Invoked ONLY on symbol-table collision (zero fast-path lookup).
@(private = "file", cold)
_check_same_class_member_dup_existing :: #force_no_inline proc(
	b: ^File_Binder,
	existing: ^Check_Symbol,
	name: str.Atom,
	incoming_flags: Check_Symbol_Flags,
	decl_node_id: syntax.Node_Id,
	incoming_has_body: bool,
) {
	if b.cur_class_body_id == syntax.NODE_ID_NONE || existing == nil {
		return
	}
	incoming_mods := incoming_flags & _PROP_IDENTICAL_MOD_MASK
	check_prop_mods := .Property in incoming_flags
	reported_mod_conflict := false

	it := symbol_decl_iter(b.pb, existing)
	for ref in symbol_decl_next(&it) {
		if ref.file != b.file_id || ref.node == syntax.NODE_ID_NONE || int(ref.node) >= len(b.nodes) {
			continue
		}
		prev_node := b.nodes[ref.node]
		if !_decl_belongs_to_class_body(b, ref, b.cur_class_body_id) {
			if check_prop_mods && !reported_mod_conflict {
				if prev_mods, ok := _prop_node_modifier_flags(prev_node); ok && prev_mods != incoming_mods {
					err_span := ast.node_span(b.nodes[decl_node_id]) if int(decl_node_id) < len(b.nodes) else sp.SPAN_NONE
					_emit_binder_error(b, diag.DIAG_T_INVALID_MODIFIER, err_span, "conflicting_member_modifiers", str.interner_str(&b.pb.interner, name))
					reported_mod_conflict = true
				}
			}
			continue
		}
		if .Property in incoming_flags {
			// Property / Accessor_Property / param prop conflicts with any prior property or accessor in same class.
			// (Property vs Method is already reported by `_declare_in_table`.)
			#partial switch pn in prev_node {
			case ^ast.Property_Definition, ^ast.Accessor_Property, ^ast.Formal_Parameter:
				_emit_duplicate_ident(b, name, decl_node_id, existing)
				return
			case ^ast.Method_Definition:
				if pn != nil && (pn.kind == .Get || pn.kind == .Set) {
					_emit_duplicate_ident(b, name, decl_node_id, existing)
					return
				}
			}
		} else if .Get_Accessor in incoming_flags {
			#partial switch pn in prev_node {
			case ^ast.Property_Definition, ^ast.Accessor_Property, ^ast.Formal_Parameter:
				_emit_duplicate_ident(b, name, decl_node_id, existing)
				return
			case ^ast.Method_Definition:
				if pn != nil && pn.kind == .Get {
					_emit_duplicate_ident(b, name, decl_node_id, existing)
					return
				}
			}
		} else if .Set_Accessor in incoming_flags {
			#partial switch pn in prev_node {
			case ^ast.Property_Definition, ^ast.Accessor_Property, ^ast.Formal_Parameter:
				_emit_duplicate_ident(b, name, decl_node_id, existing)
				return
			case ^ast.Method_Definition:
				if pn != nil && pn.kind == .Set {
					_emit_duplicate_ident(b, name, decl_node_id, existing)
					return
				}
			}
		} else if .Method in incoming_flags && incoming_has_body {
			if pm, is_pm := prev_node.(^ast.Method_Definition); is_pm && pm != nil && pm.kind == .Method {
				if pm.value != nil && pm.value.body != nil && (.Declare not_in pm.flags) {
					err_span := ast.node_span(b.nodes[decl_node_id]) if int(decl_node_id) < len(b.nodes) else sp.SPAN_NONE
					_emit_binder_error(b, diag.DIAG_T_DUPLICATE_IDENTIFIER, err_span, "duplicate_function_implementation", str.interner_str(&b.pb.interner, name))
					return
				}
			}
		}
	}
}

// Private identifiers share a single namespace across static and instance members of a class.
@(private = "package")
_check_same_class_private_cross_side :: proc(
	b: ^File_Binder,
	other_tbl: Symbol_Table_Id,
	name: str.Atom,
	decl_node_id: syntax.Node_Id,
) {
	if other_tbl == SYMBOL_TABLE_ID_NONE || b.cur_class_body_id == syntax.NODE_ID_NONE {
		return
	}
	existing_id, found := symbol_table_pool_get(&b.pb.tables, other_tbl, name)
	if !found {
		return
	}
	existing := get_symbol(b.pb, existing_id)
	if existing == nil {
		return
	}
	it := symbol_decl_iter(b.pb, existing)
	for ref in symbol_decl_next(&it) {
		if _decl_belongs_to_class_body(b, ref, b.cur_class_body_id) {
			_emit_duplicate_ident(b, name, decl_node_id, existing)
			return
		}
	}
}

// Check duplicate properties / accessors within the SAME `Ts_Interface_Body` or `Ts_Type_Literal`,
// and conflicting modifiers (TS2687) across merged interface/class declarations.
// Invoked ONLY on symbol-table collision (zero fast-path lookup).
@(private = "file", cold)
_check_same_type_body_member_dup_existing :: #force_no_inline proc(
	b: ^File_Binder,
	existing: ^Check_Symbol,
	name: str.Atom,
	incoming_flags: Check_Symbol_Flags,
	body_node_id: syntax.Node_Id,
	decl_node_id: syntax.Node_Id,
) {
	if body_node_id == syntax.NODE_ID_NONE || existing == nil {
		return
	}
	incoming_mods := incoming_flags & _PROP_IDENTICAL_MOD_MASK
	check_prop_mods := .Property in incoming_flags
	reported_mod_conflict := false

	it := symbol_decl_iter(b.pb, existing)
	for ref in symbol_decl_next(&it) {
		if ref.file != b.file_id || ref.node == syntax.NODE_ID_NONE || int(ref.node) >= len(b.parents) || int(ref.node) >= len(b.nodes) {
			continue
		}
		prev_node := b.nodes[ref.node]
		if b.parents[ref.node] != body_node_id {
			if check_prop_mods && !reported_mod_conflict {
				if prev_mods, ok := _prop_node_modifier_flags(prev_node); ok && prev_mods != incoming_mods {
					err_span := ast.node_span(b.nodes[decl_node_id]) if int(decl_node_id) < len(b.nodes) else sp.SPAN_NONE
					_emit_binder_error(b, diag.DIAG_T_INVALID_MODIFIER, err_span, "conflicting_member_modifiers", str.interner_str(&b.pb.interner, name))
					reported_mod_conflict = true
				}
			}
			continue
		}
		if .Property in incoming_flags {
			#partial switch pn in prev_node {
			case ^ast.Ts_Property_Signature:
				_emit_duplicate_ident(b, name, decl_node_id, existing)
				return
			case ^ast.Ts_Method_Signature:
				if pn != nil && (pn.kind == .Get || pn.kind == .Set) {
					_emit_duplicate_ident(b, name, decl_node_id, existing)
					return
				}
			}
		} else if .Get_Accessor in incoming_flags {
			#partial switch pn in prev_node {
			case ^ast.Ts_Property_Signature:
				_emit_duplicate_ident(b, name, decl_node_id, existing)
				return
			case ^ast.Ts_Method_Signature:
				if pn != nil && pn.kind == .Get {
					_emit_duplicate_ident(b, name, decl_node_id, existing)
					return
				}
			}
		} else if .Set_Accessor in incoming_flags {
			#partial switch pn in prev_node {
			case ^ast.Ts_Property_Signature:
				_emit_duplicate_ident(b, name, decl_node_id, existing)
				return
			case ^ast.Ts_Method_Signature:
				if pn != nil && pn.kind == .Set {
					_emit_duplicate_ident(b, name, decl_node_id, existing)
					return
				}
			}
		} else if .Method in incoming_flags {
			// TS2386: Method signature overloads in the same body must all be optional or all required.
			if pn, is_ms := prev_node.(^ast.Ts_Method_Signature); is_ms && pn != nil && pn.kind == .Method {
				if pn.optional != (.Optional in incoming_flags) {
					err_span := ast.node_span(b.nodes[decl_node_id]) if int(decl_node_id) < len(b.nodes) else sp.SPAN_NONE
					_emit_binder_error(b, diag.DIAG_T_INVALID_MODIFIER, err_span, "overload_optionality_mismatch", str.interner_str(&b.pb.interner, name))
					return
				}
			}
		}
	}
}

// TS1346: A function with a `"use strict"` directive in its body cannot have a non-simple parameter list
// (default initializers, destructuring binding patterns, or rest parameters).
@(private = "package", cold)
_check_use_strict_simple_params :: #force_no_inline proc(b: ^File_Binder, params: ^ast.Formal_Parameters) {
	if params == nil {
		return
	}
	for &p in params.items {
		_, is_ident := p.pattern.(^ast.Binding_Ident)
		if p.initializer != nil || !is_ident {
			_emit_binder_error(b, diag.DIAG_S_STRICT_MODE_ASSIGN, p.span, "use_strict_non_simple_params")
		}
	}
	if params.rest != nil {
		_emit_binder_error(b, diag.DIAG_S_STRICT_MODE_ASSIGN, params.rest.span, "use_strict_non_simple_params")
	}
}

// TS2481: `var x` inside a nested block cannot hoist past an intervening block-scoped (`let`/`const`/`using`) `x`.
// Annex B.3.5 allows `try {} catch (e) { var e; }`, so Catch_Clause scopes are skipped.
@(private = "package", cold)
_check_var_hoist_block_conflict :: #force_no_inline proc(
	b: ^File_Binder,
	atom: str.Atom,
	name: string,
	span: sp.Span,
) {
	sc_idx := b.current_scope
	for steps := 0; steps < 64 && sc_idx != 0 && int(sc_idx) < len(b.scopes); steps += 1 {
		sc := b.scopes[sc_idx]
		nid := sc.node_id
		if nid == b.var_container {
			break
		}
		if nid != syntax.NODE_ID_NONE && int(nid) < len(b.node_locals) && int(nid) < len(b.nodes) {
			if _, is_catch := b.nodes[nid].(^ast.Catch_Clause); !is_catch {
				if tbl := b.node_locals[nid]; tbl != SYMBOL_TABLE_ID_NONE {
					if sym_id, found := symbol_table_pool_get(&b.pb.tables, tbl, atom); found {
						if sym := get_symbol(b.pb, sym_id); sym != nil && (.Block_Scoped_Variable in sym.flags) {
							_emit_binder_error(b, diag.DIAG_T_DUPLICATE_IDENTIFIER, span, "var_shadows_block_scoped", name)
							return
						}
					}
				}
			}
		}
		sc_idx = sc.parent
	}
}

// TS1228: A type predicate (`x is T` / `asserts x` / `this is T`) is ONLY allowed in the direct
// return-type position of functions, methods, arrow functions, call signatures, method signatures,
// and function types (NOT getters, setters, constructors, properties, or variables).
@(private = "package", cold, require_results)
_is_valid_type_predicate_position :: #force_no_inline proc "contextless" (
	b: ^File_Binder,
	parent_id: syntax.Node_Id,
	pred: ^ast.Ts_Type_Predicate,
) -> bool {
	if parent_id == syntax.NODE_ID_NONE || int(parent_id) >= len(b.nodes) {
		return false
	}
	#partial switch p in b.nodes[parent_id] {
	case ^ast.Function_Node:
		if p == nil || p.return_type != pred {
			return false
		}
		if int(parent_id) < len(b.parents) {
			gp_id := b.parents[parent_id]
			if gp_id != syntax.NODE_ID_NONE && int(gp_id) < len(b.nodes) {
				if md, is_md := b.nodes[gp_id].(^ast.Method_Definition); is_md && md != nil {
					return md.kind == .Method
				}
			}
		}
		return true
	case ^ast.Arrow_Function_Expr:
		return p != nil && p.return_type == pred
	case ^ast.Ts_Function_Type:
		return p != nil && p.return_type == pred
	case ^ast.Ts_Call_Signature_Declaration:
		return p != nil && p.return_type == pred
	case ^ast.Ts_Method_Signature:
		return p != nil && p.kind == .Method && p.return_type == pred
	}
	return false
}

// Check TS2435: ambient external module (`declare module "spec"`) cannot be nested inside a namespace/block.
@(private = "package")
_check_ambient_external_module_nesting :: proc(b: ^File_Binder, decl: ^ast.Ts_Module_Declaration, parent_id: syntax.Node_Id) {
	// Unwrap Export_Declaration if present.
	eff_parent := parent_id
	if eff_parent != syntax.NODE_ID_NONE && int(eff_parent) < len(b.nodes) {
		if _, is_exp := b.nodes[eff_parent].(^ast.Export_Declaration); is_exp && int(eff_parent) < len(b.parents) {
			eff_parent = b.parents[eff_parent]
		}
	}
	if eff_parent == b.program.id {
		return
	}
	// Valid script ambient module augmentation: `declare module "outer" { declare module "inner" {} }` at top-level of a script.
	if !b.is_external_module && eff_parent != syntax.NODE_ID_NONE && int(eff_parent) < len(b.nodes) {
		if _, is_mb := b.nodes[eff_parent].(^ast.Ts_Module_Block); is_mb && int(eff_parent) < len(b.parents) {
			mod_id := b.parents[eff_parent]
			if mod_id != syntax.NODE_ID_NONE && int(mod_id) < len(b.nodes) {
				if pmod, is_mod := b.nodes[mod_id].(^ast.Ts_Module_Declaration); is_mod && pmod != nil {
					if _, is_str := pmod.name.(^ast.String_Literal); is_str && int(mod_id) < len(b.parents) && b.parents[mod_id] == b.program.id {
						return
					}
				}
			}
		}
	}
	_emit_binder_error(b, diag.DIAG_T_INVALID_NAMESPACE_CONTEXT, decl.span, "nested_ambient_module")
}

// Register a named/anonymous declaration symbol as the module's `default` export,
// emitting TS2528 if a different symbol is already exported as `default`.
@(private = "package")
_register_default_export_sym :: proc(
	b: ^File_Binder,
	exp_tbl: Symbol_Table_Id,
	local_sym: Symbol_Id,
	span: sp.Span,
	is_value_default: bool,
) {
	if prev_id, has_prev := symbol_table_pool_get(&b.pb.tables, exp_tbl, str.ATOM_DEFAULT); has_prev {
		if prev_id != local_sym && !b.is_declaration_file {
			prev_sym := get_symbol(b.pb, prev_id)
			cur_sym := get_symbol(b.pb, local_sym)
			prev_is_value := prev_sym != nil && ((prev_sym.flags & (SYMBOL_VALUE_MASK | {.Export_Value, .Alias})) != {})
			prev_is_type := prev_sym != nil && ((prev_sym.flags & SYMBOL_TYPE_MASK) != {})
			cur_is_type := cur_sym != nil && ((cur_sym.flags & SYMBOL_TYPE_MASK) != {})
			// A pure type default export (`export default interface Foo`) can coexist with a
			// pure value default export (`export default function foo` / `export default expr`).
			if (is_value_default && prev_is_value) || (cur_is_type && prev_is_type) {
				_emit_binder_error(b, diag.DIAG_S_DUPLICATE_EXPORT, span, "multiple_default_exports", "default")
			} else if is_value_default && !prev_is_value {
				_ = symbol_table_pool_set(&b.pb.tables, exp_tbl, str.ATOM_DEFAULT, local_sym)
			}
		}
		return
	}
	_ = symbol_table_pool_set(&b.pb.tables, exp_tbl, str.ATOM_DEFAULT, local_sym)
}

@(private = "file")
_Decl_Space :: enum u8 {
	Value     = 0,
	Type      = 1,
	Namespace = 2,
}

@(private = "file")
_Decl_Spaces :: bit_set[_Decl_Space; u8]

@(private = "file", require_results)
_decl_node_spaces :: proc "contextless" (node: ast.Ast_Node, nodes: []ast.Ast_Node, parents: []syntax.Node_Id) -> _Decl_Spaces {
	#partial switch n in node {
	case ^ast.Ts_Interface_Declaration, ^ast.Ts_Type_Alias_Declaration:
		return {.Type}
	case ^ast.Ts_Module_Declaration:
		if n == nil || n.kind == .Global {
			return {}
		}
		if _, is_str := n.name.(^ast.String_Literal); is_str {
			return {}
		}
		return {.Namespace, .Value} if _is_namespace_instantiated(n, nodes, parents) else {.Namespace}
	case ^ast.Class_Node, ^ast.Ts_Enum_Declaration:
		return {.Type, .Value}
	case ^ast.Function_Node, ^ast.Variable_Declarator, ^ast.Binding_Ident:
		return {.Value}
	}
	return {}
}

// Check TS2652 (merged declaration cannot include `export default`) and TS2395
// (individual declarations in a merged declaration must be all exported or all local)
// for a module or namespace container.
@(private = "package")
_check_container_merged_export_spaces :: proc(b: ^File_Binder, container_node_id: syntax.Node_Id, container_sym_id: Symbol_Id) {
	if container_node_id == syntax.NODE_ID_NONE || int(container_node_id) >= len(b.node_locals) {
		return
	}
	locals_tbl := b.node_locals[container_node_id]
	if locals_tbl == SYMBOL_TABLE_ID_NONE {
		return
	}
	cont_sym := get_symbol(b.pb, container_sym_id)
	exp_tbl := cont_sym.exports if cont_sym != nil else SYMBOL_TABLE_ID_NONE

	entries := symbol_table_pool_entries(&b.pb.tables, locals_tbl)
	for entry in entries {
		local_sym := get_symbol(b.pb, entry.sym)
		if local_sym == nil {
			continue
		}
		exp_sym: ^Check_Symbol
		if exp_tbl != SYMBOL_TABLE_ID_NONE && entry.key != str.ATOM_DEFAULT {
			if exp_id, has_exp := symbol_table_pool_get(&b.pb.tables, exp_tbl, entry.key); has_exp && exp_id != entry.sym {
				exp_sym = get_symbol(b.pb, exp_id)
			}
		}
		// Fast path: single-declaration local symbol with no same-named export.
		if exp_sym == nil && local_sym.extra_decl_head == 0 {
			continue
		}

		default_spaces: _Decl_Spaces
		local_spaces: _Decl_Spaces
		exported_spaces: _Decl_Spaces
		default_span := sp.SPAN_EMPTY
		local_span := sp.SPAN_EMPTY

		it_loc := symbol_decl_iter(b.pb, local_sym)
		for ref in symbol_decl_next(&it_loc) {
			if ref.file != b.file_id || int(ref.node) >= len(b.nodes) {
				continue
			}
			node := b.nodes[ref.node]
			spaces := _decl_node_spaces(node, b.nodes[:], b.parents[:])
			if spaces == {} {
				continue
			}
			is_default := false
			if int(ref.node) < len(b.parents) {
				p := b.parents[ref.node]
				if p != syntax.NODE_ID_NONE && int(p) < len(b.nodes) {
					_, is_default = b.nodes[p].(^ast.Export_Default_Declaration)
				}
			}
			if is_default {
				default_spaces |= spaces
				if default_span == sp.SPAN_EMPTY {
					default_span = ast.node_span(node)
				}
			} else {
				local_spaces |= spaces
				if local_span == sp.SPAN_EMPTY {
					local_span = ast.node_span(node)
				}
			}
		}

		if exp_sym != nil {
			is_ns_container := b.program != nil && container_node_id != b.program.id
			it_exp := symbol_decl_iter(b.pb, exp_sym)
			for ref in symbol_decl_next(&it_exp) {
				if ref.file != b.file_id || int(ref.node) >= len(b.nodes) {
					continue
				}
				// In TypeScript, a local declaration in a second `namespace M` block may shadow
				// an exported declaration from an earlier `namespace M` block (`moduleVariables.ts`);
				// TS2395 only applies to declarations within the same namespace block.
				if is_ns_container && !_decl_in_container_node(b, ref.node, container_node_id) {
					continue
				}
				spaces := _decl_node_spaces(b.nodes[ref.node], b.nodes[:], b.parents[:])
				if spaces != {} {
					exported_spaces |= spaces
				}
			}
		}

		common_default := default_spaces & (exported_spaces | local_spaces)
		common_exp_local := exported_spaces & local_spaces
		if common_default != {} {
			name_str := str.interner_str(&b.pb.interner, entry.key)
			_emit_binder_error(b, diag.DIAG_S_DUPLICATE_EXPORT, default_span, "default_export_cannot_merge", name_str)
		} else if common_exp_local != {} {
			name_str := str.interner_str(&b.pb.interner, entry.key)
			_emit_binder_error(b, diag.DIAG_S_DUPLICATE_EXPORT, local_span, "merged_decl_all_exported_or_local", name_str)
		}
	}
}

// Canonicalize numeric literal property keys (e.g. `1`, `1.0`, `1.`, `1.00`, `0x1` -> `"1"`)
// per ECMAScript ToString(ToNumber(key)).
@(private = "package", require_results)
_intern_numeric_key :: proc(b: ^File_Binder, lit: ^ast.Numeric_Literal) -> str.Atom {
	raw := lit.raw
	if lit.base == .Decimal && len(raw) > 0 && (len(raw) == 1 || raw[0] != '0') {
		all_digits := true
		for i in 0 ..< len(raw) {
			if raw[i] < '0' || raw[i] > '9' {
				all_digits = false
				break
			}
		}
		if all_digits {
			return _intern_copy(b, raw)
		}
	}
	val := lit.value
	buf: [64]u8 = ---
	if val == f64(i64(val)) && val >= -9007199254740992.0 && val <= 9007199254740992.0 {
		s := strconv.write_int(buf[:], i64(val), 10)
		return _intern_copy(b, s)
	}
	s := strconv.write_float(buf[:], val, 'g', -1, 64)
	return _intern_copy(b, s)
}

@(private = "file", require_results)
_extract_well_known_symbol_prop :: proc "contextless" (key: ast.Property_Key, computed: bool) -> (string, bool) {
	if !computed {
		return "", false
	}
	expr, ok := ast.property_key_as_expr(key)
	if !ok {
		return "", false
	}
	sm, is_sm := ast.expr_without_parens(expr).(^ast.Static_Member_Expr)
	if !is_sm || sm == nil {
		return "", false
	}
	obj, is_ir := ast.expr_without_parens(sm.object).(^ast.Ident_Ref)
	if !is_ir || obj == nil || obj.name != "Symbol" {
		return "", false
	}
	return sm.property.name, true
}

@(private = "file")
_Computed_Sym_Member_Kind :: enum u8 {
	Prop,
	Method_Body,
	Method_Overload,
	Get,
	Set,
}

@(private = "file")
_Computed_Sym_Entry :: struct {
	prop_name: string,
	is_static: bool,
	kind:      _Computed_Sym_Member_Kind,
}

@(private = "package", cold)
_check_class_computed_symbol_dups :: #force_no_inline proc(b: ^File_Binder, elems: []ast.Class_Element) {
	if len(elems) < 2 {
		return
	}
	seen: [dynamic; 16]_Computed_Sym_Entry
	for elem in elems {
		prop_name: string
		ok: bool
		is_static: bool
		kind: _Computed_Sym_Member_Kind
		err_span: sp.Span

		switch el in elem {
		case ^ast.Property_Definition:
			if el == nil { continue }
			prop_name, ok = _extract_well_known_symbol_prop(el.key, .Computed in el.flags)
			is_static = .Static in el.flags
			kind = .Prop
			err_span = ast.property_key_span(el.key)
		case ^ast.Accessor_Property:
			if el == nil { continue }
			prop_name, ok = _extract_well_known_symbol_prop(el.key, .Computed in el.flags)
			is_static = .Static in el.flags
			kind = .Prop
			err_span = ast.property_key_span(el.key)
		case ^ast.Method_Definition:
			if el == nil || el.kind == .Constructor { continue }
			prop_name, ok = _extract_well_known_symbol_prop(el.key, .Computed in el.flags)
			is_static = .Static in el.flags
			err_span = ast.property_key_span(el.key)
			#partial switch el.kind {
			case .Get:
				kind = .Get
			case .Set:
				kind = .Set
			case:
				kind = .Method_Body if (el.value != nil && el.value.body != nil) else .Method_Overload
			}
		case ^ast.Static_Block, ^ast.Ts_Index_Signature:
			continue
		}
		if !ok {
			continue
		}
		for prev in seen {
			if prev.is_static != is_static || prev.prop_name != prop_name {
				continue
			}
			// Allowed pairs: Get + Set, Method_Overload + Method_Overload, Method_Overload + Method_Body.
			if (prev.kind == .Get && kind == .Set) || (prev.kind == .Set && kind == .Get) {
				continue
			}
			if (prev.kind == .Method_Overload && (kind == .Method_Overload || kind == .Method_Body)) ||
				(kind == .Method_Overload && prev.kind == .Method_Body) {
				continue
			}
			tag := "duplicate_function_implementation" if (prev.kind == .Method_Body && kind == .Method_Body) else "duplicate_identifier"
			_emit_binder_error(b, diag.DIAG_T_DUPLICATE_IDENTIFIER, err_span, tag, prop_name)
			break
		}
		if len(seen) < cap(seen) {
			append(&seen, _Computed_Sym_Entry{prop_name = prop_name, is_static = is_static, kind = kind})
		}
	}
}

@(private = "package", cold)
_check_sig_list_computed_symbol_dups :: #force_no_inline proc(b: ^File_Binder, sigs: []ast.Ts_Signature) {
	if len(sigs) < 2 {
		return
	}
	seen: [dynamic; 16]_Computed_Sym_Entry
	for sig in sigs {
		prop_name: string
		ok: bool
		kind: _Computed_Sym_Member_Kind
		err_span: sp.Span

		#partial switch s in sig {
		case ^ast.Ts_Property_Signature:
			if s == nil { continue }
			skey := ast.ts_property_signature_key(s)
			prop_name, ok = _extract_well_known_symbol_prop(skey, s.computed)
			kind = .Prop
			err_span = ast.property_key_span(skey)
		case ^ast.Ts_Method_Signature:
			if s == nil { continue }
			prop_name, ok = _extract_well_known_symbol_prop(s.key, s.computed)
			err_span = ast.property_key_span(s.key)
			switch s.kind {
			case .Get:
				kind = .Get
			case .Set:
				kind = .Set
			case .Method:
				kind = .Method_Overload
			}
		case:
			continue
		}
		if !ok {
			continue
		}
		for prev in seen {
			if prev.prop_name != prop_name {
				continue
			}
			if (prev.kind == .Get && kind == .Set) || (prev.kind == .Set && kind == .Get) {
				continue
			}
			if prev.kind == .Method_Overload && kind == .Method_Overload {
				continue
			}
			_emit_binder_error(b, diag.DIAG_T_DUPLICATE_IDENTIFIER, err_span, "duplicate_identifier", prop_name)
			break
		}
		if len(seen) < cap(seen) {
			append(&seen, _Computed_Sym_Entry{prop_name = prop_name, kind = kind})
		}
	}
}
