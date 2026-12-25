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
@(private = "file")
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

@(private = "file")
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
		_check_merged_export_declaration_spaces(&b)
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

@(private = "file")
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
@(private = "file", require_results)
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

@(private = "file")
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

@(private = "file")
_set_node_symbol :: #force_inline proc "contextless" (b: ^File_Binder, id: syntax.Node_Id, sym: Symbol_Id) {
	if id == syntax.NODE_ID_NONE || int(id) >= len(b.node_symbol) {
		return
	}
	b.node_symbol[id] = sym
}

@(private = "file")
_set_node_flow :: #force_inline proc "contextless" (b: ^File_Binder, id: syntax.Node_Id, flow: Flow_Id) {
	if id == syntax.NODE_ID_NONE || int(id) >= len(b.node_flow) {
		return
	}
	b.node_flow[id] = flow
}

@(private = "file")
_intern_copy :: proc(b: ^File_Binder, s: string) -> str.Atom {
	atom, err := _pb_intern_copy(b.pb, s)
	if err != nil {
		b.oom = true
		return str.ATOM_EMPTY
	}
	return atom
}

@(private = "file")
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

@(private = "file")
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

@(private = "file")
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

@(private = "file")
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

@(private = "file", require_results)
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
@(private = "file")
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
@(private = "file")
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
	if .Has_Top_Level_Await in prog.flags {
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

@(private = "file")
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

@(private = "file")
_should_export_current :: #force_inline proc "contextless" (b: ^File_Binder) -> bool {
	return b.export_next_decl || (b.in_export_context && b.block_container == b.var_container)
}

// =============================================================================
// Directives & Statements
// =============================================================================

@(private = "file")
_bind_directive :: proc "contextless" (b: ^File_Binder, d: ^ast.Directive, parent_id: syntax.Node_Id) {
	if d == nil {
		return
	}
	_record_node(b, d.id, d, parent_id)
	if d.expression != nil {
		_record_node(b, d.expression.id, d.expression, d.id)
	}
}

@(private = "file")
_bind_stmt_list :: proc(b: ^File_Binder, stmts: []ast.Stmt, parent_id: syntax.Node_Id) {
	if len(stmts) == 0 {
		return
	}
	check_overloads := !b.is_declaration_file && !b.in_ambient
	has_bodyless_fn := false
	has_export_assign := false
	for stmt in stmts {
		#partial switch s in stmt {
		case ^ast.Function_Node:
			if check_overloads && s != nil && s.body == nil && (.Declare not_in s.flags) {
				has_bodyless_fn = true
			}
		case ^ast.Export_Declaration:
			if check_overloads && s != nil {
				if f, ok := s.declaration.(^ast.Function_Node); ok && f != nil && f.body == nil && (.Declare not_in f.flags) {
					has_bodyless_fn = true
				}
			}
		case ^ast.Export_Default_Declaration:
			if check_overloads && s != nil {
				if f, ok := s.declaration.(^ast.Function_Node); ok && f != nil && f.body == nil && (.Declare not_in f.flags) {
					has_bodyless_fn = true
				}
			}
		case ^ast.Ts_Export_Assignment:
			if s != nil {
				has_export_assign = true
			}
		}
		_bind_stmt(b, stmt, parent_id)
	}
	if intrinsics.unlikely(has_bodyless_fn) {
		_check_stmt_list_overloads(b, stmts)
	}
	if intrinsics.unlikely(has_export_assign) {
		if parent_id == b.program.id || (int(parent_id) < len(b.nodes) && _is_ts_module_block_node(b.nodes[parent_id])) {
			_check_export_assignment_conflict(b, stmts)
		}
	}
}

@(private = "file")
_bind_stmt :: proc(b: ^File_Binder, stmt: ast.Stmt, parent_id: syntax.Node_Id) {
	if stmt == nil {
		return
	}
	switch s in stmt {
	case ^ast.Invalid_Stmt:
		if s != nil {
			_record_node(b, s.id, s, parent_id)
		}
	case ^ast.Block_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_block_stmt(b, s, parent_id, true)
	case ^ast.Empty_Stmt:
		if s != nil {
			_record_node(b, s.id, s, parent_id)
			if b.in_ambient && !b.is_declaration_file {
				_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
			}
		}
	case ^ast.Expr_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_expr_stmt(b, s, parent_id)
	case ^ast.If_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_if_stmt(b, s, parent_id)
	case ^ast.Do_While_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_do_while_stmt(b, s, parent_id)
	case ^ast.While_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_while_stmt(b, s, parent_id)
	case ^ast.For_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_for_stmt(b, s, parent_id)
	case ^ast.For_In_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_for_in_stmt(b, s, parent_id)
	case ^ast.For_Of_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_for_of_stmt(b, s, parent_id)
	case ^ast.Continue_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_continue_stmt(b, s, parent_id)
	case ^ast.Break_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_break_stmt(b, s, parent_id)
	case ^ast.Return_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_return_stmt(b, s, parent_id)
	case ^ast.With_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_with_stmt(b, s, parent_id)
	case ^ast.Switch_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_switch_stmt(b, s, parent_id)
	case ^ast.Labeled_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_labeled_stmt(b, s, parent_id)
	case ^ast.Throw_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_throw_stmt(b, s, parent_id)
	case ^ast.Try_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_try_stmt(b, s, parent_id)
	case ^ast.Debugger_Stmt:
		if s != nil {
			_record_node(b, s.id, s, parent_id)
			if b.in_ambient && !b.is_declaration_file {
				_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
			}
		}
	case ^ast.Variable_Declaration:
		_bind_var_decl(b, s, parent_id)
	case ^ast.Function_Node:
		_bind_function_decl(b, s, parent_id)
	case ^ast.Class_Node:
		_bind_class(b, s, parent_id, true)
	case ^ast.Ts_Enum_Declaration:
		_bind_enum_decl(b, s, parent_id)
	case ^ast.Ts_Type_Alias_Declaration:
		_bind_type_alias_decl(b, s, parent_id)
	case ^ast.Ts_Interface_Declaration:
		_bind_interface_decl(b, s, parent_id)
	case ^ast.Ts_Module_Declaration:
		_bind_module_decl(b, s, parent_id)
	case ^ast.Ts_Import_Equals_Declaration:
		_bind_import_equals_decl(b, s, parent_id)
	case ^ast.Import_Declaration:
		_bind_import_decl(b, s, parent_id)
	case ^ast.Export_Declaration:
		_bind_export_decl(b, s, parent_id)
	case ^ast.Export_Named_Declaration:
		_bind_export_named_decl(b, s, parent_id)
	case ^ast.Export_From_Declaration:
		_bind_export_from_decl(b, s, parent_id)
	case ^ast.Export_Default_Declaration:
		_bind_export_default_decl(b, s, parent_id)
	case ^ast.Export_All_Declaration:
		_bind_export_all_decl(b, s, parent_id)
	case ^ast.Ts_Export_Assignment:
		_bind_export_assignment(b, s, parent_id)
	case ^ast.Ts_Namespace_Export_Declaration:
		_bind_namespace_export_decl(b, s, parent_id)
	}
}

@(private = "file")
_bind_block_stmt :: proc(b: ^File_Binder, s: ^ast.Block_Stmt, parent_id: syntax.Node_Id, new_scope: bool) {
	if s == nil {
		return
	}
	if !new_scope {
		_record_node(b, s.id, s, parent_id)
		_bind_stmt_list(b, s.body, s.id)
		return
	}
	save_scope := _push_scope(b, s.id)
	_record_node(b, s.id, s, parent_id)
	save_block := b.block_container
	save_exp_ctx := b.in_export_context
	b.block_container = s.id
	b.in_export_context = false
	_bind_stmt_list(b, s.body, s.id)
	b.block_container = save_block
	b.in_export_context = save_exp_ctx
	b.current_scope = save_scope
}

@(private = "file")
_bind_expr_stmt :: proc(b: ^File_Binder, s: ^ast.Expr_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	_bind_expr(b, s.expression, s.id)
	_maybe_bind_call_flow(b, s.expression)
}

@(private = "file")
_maybe_bind_call_flow :: #force_inline proc "contextless" (b: ^File_Binder, expr: ast.Expr) {
	if b.is_declaration_file {
		return
	}
	if call, ok := expr.(^ast.Call_Expr); ok && call != nil {
		if _, is_super := call.callee.(^ast.Super_Expr); !is_super && is_dotted_callee(call.callee) {
			b.fb.current_flow = flow_create_call(&b.fb, b.fb.current_flow, call.id)
		}
	}
}

@(private = "file")
_bind_if_stmt :: proc(b: ^File_Binder, s: ^ast.If_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	if b.is_declaration_file || flow_is_unreachable(&b.fb, b.fb.current_flow) {
		_bind_expr(b, s.test, s.id)
		_bind_stmt(b, s.consequent, s.id)
		_bind_stmt(b, s.alternate, s.id)
		return
	}
	then_label := flow_create_branch_label(&b.fb)
	else_label := flow_create_branch_label(&b.fb)
	post_if_label := flow_create_branch_label(&b.fb)

	_bind_condition(b, s.test, s.id, then_label, else_label)

	b.fb.current_flow = flow_finish_label(&b.fb, then_label)
	_bind_stmt(b, s.consequent, s.id)
	flow_add_antecedent(&b.fb, post_if_label, b.fb.current_flow)

	b.fb.current_flow = flow_finish_label(&b.fb, else_label)
	_bind_stmt(b, s.alternate, s.id)
	flow_add_antecedent(&b.fb, post_if_label, b.fb.current_flow)

	b.fb.current_flow = flow_finish_label(&b.fb, post_if_label)
}

@(private = "file")
_bind_while_stmt :: #force_no_inline proc(b: ^File_Binder, s: ^ast.While_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	if b.is_declaration_file || flow_is_unreachable(&b.fb, b.fb.current_flow) {
		_bind_expr(b, s.test, s.id)
		b.iter_depth += 1
		_bind_stmt(b, s.body, s.id)
		b.iter_depth -= 1
		return
	}
	pre_while := flow_create_loop_label(&b.fb)
	flow_set_labeled_continue_target(&b.fb, s.id, b.parents, b.nodes, pre_while)
	pre_body := flow_create_branch_label(&b.fb)
	post_while := flow_create_branch_label(&b.fb)

	flow_add_antecedent(&b.fb, pre_while, b.fb.current_flow)
	b.fb.current_flow = pre_while
	_bind_condition(b, s.test, s.id, pre_body, post_while)

	b.fb.current_flow = flow_finish_label(&b.fb, pre_body)
	save_break := b.fb.break_target
	save_cont := b.fb.continue_target
	b.fb.break_target = post_while
	b.fb.continue_target = pre_while
	b.iter_depth += 1
	_bind_stmt(b, s.body, s.id)
	b.iter_depth -= 1
	b.fb.break_target = save_break
	b.fb.continue_target = save_cont

	flow_add_antecedent(&b.fb, pre_while, b.fb.current_flow)
	b.fb.current_flow = flow_finish_label(&b.fb, post_while)
}

@(private = "file")
_bind_do_while_stmt :: #force_no_inline proc(b: ^File_Binder, s: ^ast.Do_While_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	if b.is_declaration_file || flow_is_unreachable(&b.fb, b.fb.current_flow) {
		b.iter_depth += 1
		_bind_stmt(b, s.body, s.id)
		b.iter_depth -= 1
		_bind_expr(b, s.test, s.id)
		return
	}
	pre_do := flow_create_loop_label(&b.fb)
	pre_cond := flow_create_branch_label(&b.fb)
	flow_set_labeled_continue_target(&b.fb, s.id, b.parents, b.nodes, pre_cond)
	post_do := flow_create_branch_label(&b.fb)

	flow_add_antecedent(&b.fb, pre_do, b.fb.current_flow)
	b.fb.current_flow = pre_do

	save_break := b.fb.break_target
	save_cont := b.fb.continue_target
	b.fb.break_target = post_do
	b.fb.continue_target = pre_cond
	b.iter_depth += 1
	_bind_stmt(b, s.body, s.id)
	b.iter_depth -= 1
	b.fb.break_target = save_break
	b.fb.continue_target = save_cont

	flow_add_antecedent(&b.fb, pre_cond, b.fb.current_flow)
	b.fb.current_flow = flow_finish_label(&b.fb, pre_cond)
	_bind_condition(b, s.test, s.id, pre_do, post_do)
	b.fb.current_flow = flow_finish_label(&b.fb, post_do)
}

@(private = "file")
_bind_for_stmt :: #force_no_inline proc(b: ^File_Binder, s: ^ast.For_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	save_scope := _push_scope(b, s.id)
	_record_node(b, s.id, s, parent_id)
	save_block := b.block_container
	save_exp_ctx := b.in_export_context
	b.block_container = s.id
	b.in_export_context = false
	defer {
		b.block_container = save_block
		b.in_export_context = save_exp_ctx
		b.current_scope = save_scope
	}

	switch init in s.init {
	case ^ast.Variable_Declaration:
		_bind_var_decl(b, init, s.id)
	case ast.Expr:
		_bind_expr(b, init, s.id)
	}

	if b.is_declaration_file || flow_is_unreachable(&b.fb, b.fb.current_flow) {
		_bind_expr(b, s.test, s.id)
		b.iter_depth += 1
		_bind_stmt(b, s.body, s.id)
		b.iter_depth -= 1
		_bind_expr(b, s.update, s.id)
		return
	}

	pre_loop := flow_create_loop_label(&b.fb)
	flow_set_labeled_continue_target(&b.fb, s.id, b.parents, b.nodes, pre_loop)
	pre_body := flow_create_branch_label(&b.fb)
	pre_update := flow_create_branch_label(&b.fb)
	post_loop := flow_create_branch_label(&b.fb)

	flow_add_antecedent(&b.fb, pre_loop, b.fb.current_flow)
	b.fb.current_flow = pre_loop
	_bind_condition(b, s.test, s.id, pre_body, post_loop)

	b.fb.current_flow = flow_finish_label(&b.fb, pre_body)
	save_break := b.fb.break_target
	save_cont := b.fb.continue_target
	b.fb.break_target = post_loop
	b.fb.continue_target = pre_update
	b.iter_depth += 1
	_bind_stmt(b, s.body, s.id)
	b.iter_depth -= 1
	b.fb.break_target = save_break
	b.fb.continue_target = save_cont

	flow_add_antecedent(&b.fb, pre_update, b.fb.current_flow)
	b.fb.current_flow = flow_finish_label(&b.fb, pre_update)
	_bind_expr(b, s.update, s.id)
	flow_add_antecedent(&b.fb, pre_loop, b.fb.current_flow)
	b.fb.current_flow = flow_finish_label(&b.fb, post_loop)
}

@(private = "file")
_bind_for_in_stmt :: #force_no_inline proc(b: ^File_Binder, s: ^ast.For_In_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	save_scope := _push_scope(b, s.id)
	_record_node(b, s.id, s, parent_id)
	_bind_for_in_or_of_common(b, s.id, s.left, s.right, s.body)
	b.current_scope = save_scope
}

@(private = "file")
_bind_for_of_stmt :: #force_no_inline proc(b: ^File_Binder, s: ^ast.For_Of_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	save_scope := _push_scope(b, s.id)
	_record_node(b, s.id, s, parent_id)
	_bind_for_in_or_of_common(b, s.id, s.left, s.right, s.body)
	b.current_scope = save_scope
}

@(private = "file")
_bind_for_in_or_of_common :: #force_no_inline proc(
	b: ^File_Binder,
	stmt_id: syntax.Node_Id,
	left: ast.For_Left,
	right: ast.Expr,
	body: ast.Stmt,
) {
	save_block := b.block_container
	save_exp_ctx := b.in_export_context
	b.block_container = stmt_id
	b.in_export_context = false
	defer {
		b.block_container = save_block
		b.in_export_context = save_exp_ctx
	}

	_bind_expr(b, right, stmt_id)

	if b.is_declaration_file || flow_is_unreachable(&b.fb, b.fb.current_flow) {
		switch l in left {
		case ^ast.Variable_Declaration:
			save_for := b.in_for_in_or_of
			b.in_for_in_or_of = true
			_bind_var_decl(b, l, stmt_id)
			b.in_for_in_or_of = save_for
		case ast.Assign_Target:
			_check_assign_target_strict_eval(b, l)
			_bind_assign_target(b, l, stmt_id)
		}
		b.iter_depth += 1
		_bind_stmt(b, body, stmt_id)
		b.iter_depth -= 1
		return
	}

	pre_loop := flow_create_loop_label(&b.fb)
	flow_set_labeled_continue_target(&b.fb, stmt_id, b.parents, b.nodes, pre_loop)
	post_loop := flow_create_branch_label(&b.fb)

	flow_add_antecedent(&b.fb, pre_loop, b.fb.current_flow)
	b.fb.current_flow = pre_loop
	flow_add_antecedent(&b.fb, post_loop, b.fb.current_flow)

	switch l in left {
	case ^ast.Variable_Declaration:
		save_for := b.in_for_in_or_of
		b.in_for_in_or_of = true
		_bind_var_decl(b, l, stmt_id)
		b.in_for_in_or_of = save_for
	case ast.Assign_Target:
		_check_assign_target_strict_eval(b, l)
		_bind_assign_target(b, l, stmt_id)
		_bind_assign_target_flow(b, l)
	}

	save_break := b.fb.break_target
	save_cont := b.fb.continue_target
	b.fb.break_target = post_loop
	b.fb.continue_target = pre_loop
	b.iter_depth += 1
	_bind_stmt(b, body, stmt_id)
	b.iter_depth -= 1
	b.fb.break_target = save_break
	b.fb.continue_target = save_cont

	flow_add_antecedent(&b.fb, pre_loop, b.fb.current_flow)
	b.fb.current_flow = flow_finish_label(&b.fb, post_loop)
}

@(private = "file")
_bind_return_stmt :: proc(b: ^File_Binder, s: ^ast.Return_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	_bind_expr(b, s.argument, s.id)
	if b.is_declaration_file {
		return
	}
	_set_node_flow(b, s.id, b.fb.current_flow)
	if b.fb.return_target != FLOW_ID_NONE {
		flow_add_antecedent(&b.fb, b.fb.return_target, b.fb.current_flow)
	}
	b.fb.current_flow = b.fb.unreachable_flow
	b.fb.has_flow_effects = true
}

@(private = "file")
_bind_throw_stmt :: proc(b: ^File_Binder, s: ^ast.Throw_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	_bind_expr(b, s.argument, s.id)
	if b.is_declaration_file {
		return
	}
	_set_node_flow(b, s.id, b.fb.current_flow)
	b.fb.current_flow = b.fb.unreachable_flow
	b.fb.has_flow_effects = true
}

@(private = "file")
_bind_break_stmt :: proc(b: ^File_Binder, s: ^ast.Break_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	if b.is_declaration_file {
		if s.label != nil {
			_record_node(b, s.label.id, s.label, s.id)
		}
		return
	}
	_set_node_flow(b, s.id, b.fb.current_flow)
	target := b.fb.break_target
	if s.label != nil {
		_record_node(b, s.label.id, s.label, s.id)
		_check_strict_reserved_word(b, s.label.name, s.label.span)
		if !b.in_ambient {
			_check_labeled_jump_target(b, s.label.name, s.label.span, false)
		}
		if active := flow_find_active_label(&b.fb, s.label.name); active != nil {
			active.referenced = true
			target = active.break_target
		} else {
			target = FLOW_ID_NONE
		}
	} else if !b.in_ambient && b.iter_depth == 0 && b.switch_depth == 0 {
		_emit_binder_error(b, diag.DIAG_S_INVALID_BREAK_CONTINUE, s.span, "invalid_break", "break")
	}
	if target != FLOW_ID_NONE {
		flow_add_antecedent(&b.fb, target, b.fb.current_flow)
		b.fb.current_flow = b.fb.unreachable_flow
		b.fb.has_flow_effects = true
	}
}

@(private = "file")
_bind_continue_stmt :: proc(b: ^File_Binder, s: ^ast.Continue_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	if b.is_declaration_file {
		if s.label != nil {
			_record_node(b, s.label.id, s.label, s.id)
		}
		return
	}
	_set_node_flow(b, s.id, b.fb.current_flow)
	target := b.fb.continue_target
	if s.label != nil {
		_record_node(b, s.label.id, s.label, s.id)
		_check_strict_reserved_word(b, s.label.name, s.label.span)
		if !b.in_ambient {
			_check_labeled_jump_target(b, s.label.name, s.label.span, true)
		}
		if active := flow_find_active_label(&b.fb, s.label.name); active != nil {
			active.referenced = true
			target = active.continue_target
		} else {
			target = FLOW_ID_NONE
		}
	} else if !b.in_ambient && b.iter_depth == 0 {
		_emit_binder_error(b, diag.DIAG_S_INVALID_BREAK_CONTINUE, s.span, "invalid_continue", "continue")
	}
	if target != FLOW_ID_NONE {
		flow_add_antecedent(&b.fb, target, b.fb.current_flow)
		b.fb.current_flow = b.fb.unreachable_flow
		b.fb.has_flow_effects = true
	}
}

@(private = "file")
_bind_with_stmt :: #force_no_inline proc(b: ^File_Binder, s: ^ast.With_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	save_scope := _push_scope(b, s.id)
	_record_node(b, s.id, s, parent_id)
	_bind_expr(b, s.object, s.id)
	save_block := b.block_container
	b.block_container = s.id
	_bind_stmt(b, s.body, s.id)
	b.block_container = save_block
	b.current_scope = save_scope
}

@(private = "file")
_bind_labeled_stmt :: #force_no_inline proc(b: ^File_Binder, s: ^ast.Labeled_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	if b.is_declaration_file {
		if s.label != nil {
			_record_node(b, s.label.id, s.label, s.id)
		}
		_bind_stmt(b, s.body, s.id)
		return
	}
	post_label := flow_create_branch_label(&b.fb)
	label_name := ""
	label_atom := str.ATOM_EMPTY
	label_span := s.span
	if s.label != nil {
		_record_node(b, s.label.id, s.label, s.id)
		label_name = s.label.name
		label_span = s.label.span
		_check_strict_reserved_word(b, label_name, label_span)
		if !b.in_ambient {
			label_atom = _intern_copy(b, label_name)
			// TS1114: duplicate label in same jump boundary.
			for i := len(b.label_stack) - 1; i >= b.jump_boundary; i -= 1 {
				if b.label_stack[i].name == label_atom {
					_emit_binder_error(b, diag.DIAG_S_INVALID_LABEL, label_span, "duplicate_label", label_name)
					break
				}
			}
			// TS1344: a label is not allowed on declaration/variable statements.
			if _stmt_forbids_label(s.body, b.in_strict) {
				_emit_binder_error(b, diag.DIAG_S_INVALID_LABEL, label_span, "label_not_allowed", label_name)
			}
		}
	}
	pushed_label := false
	if !b.in_ambient && label_atom != str.ATOM_EMPTY && len(b.label_stack) < cap(b.label_stack) {
		append(&b.label_stack, Binder_Label_Entry{
			name         = label_atom,
			span         = label_span,
			is_iteration = _stmt_is_labeled_iteration(s.body),
		})
		pushed_label = true
	}
	flow_push_active_label(&b.fb, label_name, post_label)
	_bind_stmt(b, s.body, s.id)
	flow_pop_active_label(&b.fb)
	if pushed_label {
		_ = pop(&b.label_stack)
	}
	flow_add_antecedent(&b.fb, post_label, b.fb.current_flow)
	b.fb.current_flow = flow_finish_label(&b.fb, post_label)
}

@(private = "file")
_bind_switch_stmt :: #force_no_inline proc(b: ^File_Binder, s: ^ast.Switch_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	save_scope := _push_scope(b, s.id)
	_record_node(b, s.id, s, parent_id)
	save_block := b.block_container
	save_exp_ctx := b.in_export_context
	b.block_container = s.id
	b.in_export_context = false
	defer {
		b.block_container = save_block
		b.in_export_context = save_exp_ctx
		b.current_scope = save_scope
	}

	if b.is_declaration_file {
		_bind_expr(b, s.discriminant, s.id)
		for c in s.cases {
			if c == nil {
				continue
			}
			_record_node(b, c.id, c, s.id)
			if c.test != nil {
				_bind_expr(b, c.test, c.id)
			}
			_bind_stmt_list(b, c.consequent, c.id)
		}
		return
	}

	post_switch := flow_create_branch_label(&b.fb)
	_bind_expr(b, s.discriminant, s.id)

	save_break := b.fb.break_target
	save_pre_switch := b.fb.pre_switch_case_flow
	b.fb.break_target = post_switch
	b.fb.pre_switch_case_flow = b.fb.current_flow
	b.switch_depth += 1
	defer b.switch_depth -= 1

	is_narrowing_switch := false
	if bl, is_b := ast.expr_without_parens(s.discriminant).(^ast.Boolean_Literal); is_b && bl != nil && bl.value {
		is_narrowing_switch = true
	} else if is_narrowing_expression(s.discriminant) {
		is_narrowing_switch = true
	}

	fallthrough_flow := b.fb.unreachable_flow
	has_default := false
	cases := s.cases
	for i := 0; i < len(cases); i += 1 {
		clause_start := i
		for i + 1 < len(cases) && cases[i] != nil && len(cases[i].consequent) == 0 {
			c := cases[i]
			if c.test == nil {
				has_default = true
			}
			_record_node(b, c.id, c, s.id)
			if c.test != nil {
				save_cur := b.fb.current_flow
				b.fb.current_flow = b.fb.pre_switch_case_flow
				_bind_expr(b, c.test, c.id)
				b.fb.current_flow = save_cur
			}
			i += 1
		}

		c := cases[i]
		if c == nil {
			continue
		}
		if c.test == nil {
			has_default = true
		}

		pre_case_label := flow_create_branch_label(&b.fb)
		pre_case_flow := b.fb.pre_switch_case_flow
		if is_narrowing_switch {
			pre_case_flow = flow_create_switch_clause(&b.fb, b.fb.pre_switch_case_flow, s.id, clause_start, i + 1)
		}
		flow_add_antecedent(&b.fb, pre_case_label, pre_case_flow)
		flow_add_antecedent(&b.fb, pre_case_label, fallthrough_flow)
		b.fb.current_flow = flow_finish_label(&b.fb, pre_case_label)

		_record_node(b, c.id, c, s.id)
		if c.test != nil {
			save_cur := b.fb.current_flow
			b.fb.current_flow = b.fb.pre_switch_case_flow
			_bind_expr(b, c.test, c.id)
			b.fb.current_flow = save_cur
		}
		_bind_stmt_list(b, c.consequent, c.id)
		fallthrough_flow = b.fb.current_flow
	}

	flow_add_antecedent(&b.fb, post_switch, b.fb.current_flow)
	if !has_default {
		empty_clause := flow_create_switch_clause(&b.fb, b.fb.pre_switch_case_flow, s.id, 0, 0)
		flow_add_antecedent(&b.fb, post_switch, empty_clause)
	}

	b.fb.break_target = save_break
	b.fb.pre_switch_case_flow = save_pre_switch
	b.fb.current_flow = flow_finish_label(&b.fb, post_switch)
}

@(private = "file")
_bind_try_stmt :: #force_no_inline proc(b: ^File_Binder, s: ^ast.Try_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	if b.is_declaration_file {
		_bind_block_stmt(b, s.block, s.id, true)
		if s.handler != nil {
			_bind_catch_clause(b, s.handler, s.id)
		}
		if s.finalizer != nil {
			_bind_block_stmt(b, s.finalizer, s.id, true)
		}
		return
	}

	save_ret := b.fb.return_target
	save_exc := b.fb.exception_target
	normal_exit := flow_create_branch_label(&b.fb)
	return_label := flow_create_branch_label(&b.fb)
	exception_label := flow_create_branch_label(&b.fb)

	if s.finalizer != nil {
		b.fb.return_target = return_label
	}
	flow_add_antecedent(&b.fb, exception_label, b.fb.current_flow)
	b.fb.exception_target = exception_label

	_bind_block_stmt(b, s.block, s.id, true)
	flow_add_antecedent(&b.fb, normal_exit, b.fb.current_flow)

	if s.handler != nil {
		b.fb.current_flow = flow_finish_label(&b.fb, exception_label)
		exception_label = flow_create_branch_label(&b.fb)
		flow_add_antecedent(&b.fb, exception_label, b.fb.current_flow)
		b.fb.exception_target = exception_label
		_bind_catch_clause(b, s.handler, s.id)
		flow_add_antecedent(&b.fb, normal_exit, b.fb.current_flow)
	}

	b.fb.return_target = save_ret
	b.fb.exception_target = save_exc

	if s.finalizer != nil {
		finally_label := flow_create_branch_label(&b.fb)
		flow_copy_antecedents(&b.fb, finally_label, normal_exit)
		flow_copy_antecedents(&b.fb, finally_label, exception_label)
		flow_copy_antecedents(&b.fb, finally_label, return_label)
		b.fb.current_flow = finally_label

		_bind_block_stmt(b, s.finalizer, s.id, true)

		if flow_is_unreachable(&b.fb, b.fb.current_flow) {
			b.fb.current_flow = b.fb.unreachable_flow
		} else {
			if b.fb.return_target != FLOW_ID_NONE && b.fb.nodes[return_label].edge_count > 0 {
				red := flow_create_reduce_label(&b.fb, finally_label, return_label, b.fb.current_flow)
				flow_add_antecedent(&b.fb, b.fb.return_target, red)
			}
			if b.fb.exception_target != FLOW_ID_NONE && b.fb.nodes[exception_label].edge_count > 0 {
				red := flow_create_reduce_label(&b.fb, finally_label, exception_label, b.fb.current_flow)
				flow_add_antecedent(&b.fb, b.fb.exception_target, red)
			}
			if b.fb.nodes[normal_exit].edge_count > 0 {
				b.fb.current_flow = flow_create_reduce_label(&b.fb, finally_label, normal_exit, b.fb.current_flow)
			} else {
				b.fb.current_flow = b.fb.unreachable_flow
			}
		}
	} else {
		b.fb.current_flow = flow_finish_label(&b.fb, normal_exit)
	}
}

@(private = "file")
_bind_catch_clause :: #force_no_inline proc(b: ^File_Binder, c: ^ast.Catch_Clause, parent_id: syntax.Node_Id) {
	if c == nil {
		return
	}
	save_scope := _push_scope(b, c.id)
	_record_node(b, c.id, c, parent_id)
	save_block := b.block_container
	save_exp_ctx := b.in_export_context
	b.block_container = c.id
	b.in_export_context = false
	defer {
		b.block_container = save_block
		b.in_export_context = save_exp_ctx
		b.current_scope = save_scope
	}

	if c.param != nil {
		_record_node(b, c.param.id, c.param, c.id)
		_bind_binding_pattern(
			b,
			c.param.pattern,
			c.param.id,
			c.id,
			{.Block_Scoped_Variable},
			SYMBOL_EXCLUDES_BLOCK_SCOPED_VAR,
			false,
			false,
			!b.in_ambient,
		)
		if !b.is_declaration_file && c.param.type_annotation != nil {
			#partial switch _ in c.param.type_annotation {
			case ^ast.Ts_Any_Keyword, ^ast.Ts_Unknown_Keyword:
			case:
				_emit_binder_error(b, diag.DIAG_T_INVALID_TYPE_ANNOTATION, ast.ts_type_span(c.param.type_annotation), "catch_var_type_annotation")
			}
		}
		_bind_type_annotation(b, c.param.type_annotation, c.param.id)
	}
	_bind_block_stmt(b, c.body, c.id, true)
}

// =============================================================================
// Declarations & Bindings
// =============================================================================

@(private = "file")
_bind_var_decl :: proc(b: ^File_Binder, d: ^ast.Variable_Declaration, parent_id: syntax.Node_Id) {
	if d == nil {
		return
	}
	_record_node(b, d.id, d, parent_id)
	is_exported := _should_export_current(b)
	b.export_next_decl = false
	b.export_next_type = false

	is_var := d.kind == .Var
	flags: Check_Symbol_Flags
	excludes: Check_Symbol_Flags
	container := b.block_container
	if is_var {
		flags = {.Function_Scoped_Variable}
		// TS2323: `export var` cannot be redeclared at top-level of a non-ambient external module.
		if is_exported && b.is_external_module && b.container_sym == b.module_symbol && !b.is_declaration_file && !b.in_ambient && !d.declare {
			excludes = SYMBOL_VALUE_MASK
		} else {
			excludes = SYMBOL_EXCLUDES_FUNCTION_SCOPED_VAR
		}
		container = b.var_container
	} else {
		flags = {.Block_Scoped_Variable}
		if d.kind == .Const || d.kind == .Using || d.kind == .Await_Using {
			flags += {.Const_Variable}
		}
		if !b.is_declaration_file && !b.in_ambient {
			if d.kind == .Using {
				b.has_using_decl = true
			} else if d.kind == .Await_Using {
				b.has_await_using_decl = true
			}
		}
		excludes = SYMBOL_EXCLUDES_BLOCK_SCOPED_VAR
	}
	if d.declare || b.in_ambient {
		flags += {.Ambient}
	}

	check_strict_decl := !(d.declare || b.in_ambient)
	check_var_hoist := is_var && !b.is_declaration_file && !b.in_ambient && !d.declare && b.block_container != b.var_container
	for &decl in d.declarations {
		_record_node(b, decl.id, &decl, d.id)
		_set_node_flow(b, decl.id, b.fb.current_flow)

		if bi, is_ident := decl.binding.(^ast.Binding_Ident); is_ident && bi != nil {
			_record_node(b, bi.id, bi, decl.id)
			if check_strict_decl {
				_check_strict_binding_name(b, bi.name, bi.span)
			}
			atom := _intern_copy(b, bi.name)
			if intrinsics.unlikely(check_var_hoist) {
				_check_var_hoist_block_conflict(b, atom, bi.name, bi.span)
			}
			sym_id := _declare_in_scope(b, container, atom, flags, excludes, decl.id, is_exported)
			_set_node_symbol(b, decl.id, sym_id)
			_set_node_symbol(b, bi.id, sym_id)
		} else {
			_bind_binding_pattern(b, decl.binding, decl.id, container, flags, excludes, is_exported, false, check_strict_decl)
		}

		_bind_type_annotation(b, decl.type_annotation, decl.id)
		if decl.init != nil {
			_bind_expr(b, decl.init, decl.id)
		}

		// Record assignment flow for initialized variables or for-in / for-of targets.
		if decl.init != nil || b.in_for_in_or_of {
			_bind_initialized_var_flow(b, &decl)
		}
	}
}

@(private = "file")
_bind_initialized_var_flow :: proc "contextless" (b: ^File_Binder, decl: ^ast.Variable_Declarator) {
	if b.is_declaration_file {
		return
	}
	if _, is_ident := decl.binding.(^ast.Binding_Ident); is_ident {
		b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, decl.id)
		return
	}
	_bind_pattern_assignment_flow(b, decl.binding)
}

@(private = "file")
_bind_pattern_assignment_flow :: proc "contextless" (b: ^File_Binder, pat: ast.Binding_Pattern) {
	if pat == nil {
		return
	}
	switch p in pat {
	case ^ast.Invalid_Binding:
	case ^ast.Binding_Ident:
		if p != nil {
			b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, p.id)
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			_bind_pattern_assignment_flow(b, p.left)
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				_bind_pattern_assignment_flow(b, prop.value)
			}
			if p.rest != nil {
				_bind_pattern_assignment_flow(b, p.rest.argument)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				switch e in elem {
				case ^ast.Elision:
				case ast.Binding_Pattern:
					_bind_pattern_assignment_flow(b, e)
				}
			}
			if p.rest != nil {
				_bind_pattern_assignment_flow(b, p.rest.argument)
			}
		}
	}
}

@(private = "file")
_bind_binding_pattern :: proc(
	b: ^File_Binder,
	pat: ast.Binding_Pattern,
	parent_id: syntax.Node_Id,
	scope_container: syntax.Node_Id,
	flags: Check_Symbol_Flags,
	excludes: Check_Symbol_Flags,
	is_exported: bool,
	is_param: bool,
	check_strict: bool = false,
) {
	if pat == nil {
		return
	}
	switch p in pat {
	case ^ast.Invalid_Binding:
		if p != nil {
			_record_node(b, p.id, p, parent_id)
		}
	case ^ast.Binding_Ident:
		if p != nil {
			_record_node(b, p.id, p, parent_id)
			if check_strict {
				_check_strict_binding_name(b, p.name, p.span)
			}
			atom := _intern_copy(b, p.name)
			sym_id: Symbol_Id
			if is_param {
				tbl := _ensure_locals(b, scope_container)
				sym_id = _declare_in_table(b, tbl, SYMBOL_ID_NONE, atom, flags, excludes, p.id)
			} else {
				if intrinsics.unlikely((.Function_Scoped_Variable in flags) && !b.is_declaration_file && !b.in_ambient && b.block_container != b.var_container) {
					_check_var_hoist_block_conflict(b, atom, p.name, p.span)
				}
				sym_id = _declare_in_scope(b, scope_container, atom, flags, excludes, p.id, is_exported)
			}
			_set_node_symbol(b, p.id, sym_id)
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			_record_node(b, p.id, p, parent_id)
			_bind_binding_pattern(b, p.left, p.id, scope_container, flags, excludes, is_exported, is_param, check_strict)
			_bind_expr(b, p.right, p.id)
		}
	case ^ast.Object_Pattern:
		if p != nil {
			_record_node(b, p.id, p, parent_id)
			for &prop in p.properties {
				_record_node(b, prop.id, &prop, p.id)
				_bind_property_key(b, ast.binding_property_key(&prop), prop.id, prop.computed)
				_bind_binding_pattern(b, prop.value, prop.id, scope_container, flags, excludes, is_exported, is_param, check_strict)
			}
			if p.rest != nil {
				_record_node(b, p.rest.id, p.rest, p.id)
				_bind_binding_pattern(b, p.rest.argument, p.rest.id, scope_container, flags, excludes, is_exported, is_param, check_strict)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			_record_node(b, p.id, p, parent_id)
			for elem in p.elements {
				switch e in elem {
				case ^ast.Elision:
					if e != nil {
						_record_node(b, e.id, e, p.id)
					}
				case ast.Binding_Pattern:
					_bind_binding_pattern(b, e, p.id, scope_container, flags, excludes, is_exported, is_param, check_strict)
				}
			}
			if p.rest != nil {
				_record_node(b, p.rest.id, p.rest, p.id)
				_bind_binding_pattern(b, p.rest.argument, p.rest.id, scope_container, flags, excludes, is_exported, is_param, check_strict)
			}
		}
	}
}

@(private = "file")
_bind_function_decl :: proc(b: ^File_Binder, fn: ^ast.Function_Node, parent_id: syntax.Node_Id) {
	if fn == nil {
		return
	}
	save_scope := _push_scope(b, fn.id)
	_record_node(b, fn.id, fn, parent_id)
	is_exported := _should_export_current(b)
	b.export_next_decl = false
	b.export_next_type = false

	flags := Check_Symbol_Flags{.Function}
	is_ambient_fn := .Declare in fn.flags || b.in_ambient
	if is_ambient_fn {
		flags += {.Ambient}
	}
	has_impl := fn.body != nil
	if .Async in fn.flags && is_ambient_fn {
		_emit_binder_error(b, diag.DIAG_T_INVALID_MODIFIER, fn.span, "async_in_ambient", "async")
	}
	if .Generator in fn.flags {
		if is_ambient_fn {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, fn.span, "generator_in_ambient", "*")
		} else if !has_impl {
			_emit_binder_error(b, diag.DIAG_T_UNEXPECTED_TS_SYNTAX, fn.span, "generator_overload", "*")
		} else if (.Async not_in fn.flags) && fn.return_type == nil && !b.is_declaration_file {
			b.has_untyped_sync_generator = true
		}
	}

	if fn.name != nil {
		_record_node(b, fn.name.id, fn.name, fn.id)
		if !(.Declare in fn.flags || b.in_ambient) {
			_check_strict_binding_name(b, fn.name.name, fn.name.span)
		}
		atom := _intern_copy(b, fn.name.name)
		sym_id := _declare_in_scope(
			b,
			b.block_container,
			atom,
			flags,
			SYMBOL_EXCLUDES_FUNCTION,
			fn.id,
			is_exported,
			true,
			has_impl,
		)
		_set_node_symbol(b, fn.id, sym_id)
		_set_node_symbol(b, fn.name.id, sym_id)
		if has_impl && !b.is_declaration_file && !b.in_ambient && (.Declare not_in fn.flags) && sym_id != SYMBOL_ID_NONE {
			_check_dup_function_impl(b, sym_id, fn.id, fn.name.span, fn.name.name)
		}
	}

	_bind_function_inner(b, fn, false)
	b.current_scope = save_scope
}

@(private = "file")
_bind_function_expr :: #force_no_inline proc(b: ^File_Binder, fn: ^ast.Function_Node, parent_id: syntax.Node_Id) {
	if fn == nil {
		return
	}
	save_scope := b.current_scope
	if fn.name != nil {
		// ECMA-262 §15.2.5: bind the function expression's own name in a dedicated
		// intermediate lexical scope wrapping the parameter/body scope so parameters
		// and body `let`/`const`/`var` cleanly shadow it without duplicate errors.
		_ = _push_scope(b, fn.name.id)
		_record_node(b, fn.name.id, fn.name, fn.id)
		if !b.in_ambient {
			_check_strict_binding_name(b, fn.name.name, fn.name.span)
		}
		name_tbl := _ensure_locals(b, fn.name.id)
		atom := _intern_copy(b, fn.name.name)
		sym_id := _declare_in_table(b, name_tbl, SYMBOL_ID_NONE, atom, {.Function}, SYMBOL_EXCLUDES_FUNCTION, fn.id)
		_set_node_symbol(b, fn.id, sym_id)
		_set_node_symbol(b, fn.name.id, sym_id)
	}
	_ = _push_scope(b, fn.id)
	_record_node(b, fn.id, fn, parent_id)
	if (.Generator in fn.flags) && (.Async not_in fn.flags) && fn.body != nil && fn.return_type == nil && !b.is_declaration_file && !b.in_ambient {
		b.has_untyped_sync_generator = true
	}
	_bind_function_inner(b, fn, true)
	b.current_scope = save_scope
}

@(private = "file")
_bind_function_inner :: proc(b: ^File_Binder, fn: ^ast.Function_Node, is_closure: bool) {
	save_var := b.var_container
	save_block := b.block_container
	save_cont_sym := b.container_sym
	save_exp_ctx := b.in_export_context
	save_ambient := b.in_ambient
	save_strict := b.in_strict
	save_jump_boundary := b.jump_boundary
	save_iter_depth := b.iter_depth
	save_switch_depth := b.switch_depth
	save_flow := b.fb.current_flow
	save_break := b.fb.break_target
	save_cont := b.fb.continue_target
	save_ret := b.fb.return_target
	save_exc := b.fb.exception_target
	save_labels_len := len(b.fb.active_labels)

	b.var_container = fn.id
	b.block_container = fn.id
	b.container_sym = SYMBOL_ID_NONE
	b.in_export_context = false
	if .Declare in fn.flags {
		b.in_ambient = true
	}
	has_fn_use_strict := fn.body != nil && _directives_have_use_strict(fn.body.directives)
	if has_fn_use_strict {
		b.in_strict = true
		if !b.is_declaration_file && !b.in_ambient {
			_check_use_strict_simple_params(b, fn.params)
		}
	}
	b.jump_boundary = len(b.label_stack)
	b.iter_depth = 0
	b.switch_depth = 0

	enclosing := save_flow if is_closure else FLOW_ID_NONE
	if !b.is_declaration_file {
		b.fb.current_flow = flow_create_start(&b.fb, fn.id, enclosing)
		b.fb.break_target = FLOW_ID_NONE
		b.fb.continue_target = FLOW_ID_NONE
		b.fb.return_target = FLOW_ID_NONE
		b.fb.exception_target = FLOW_ID_NONE
	}

	_bind_type_param_decl(b, fn.type_parameters, fn.id, fn.id)
	_bind_this_param(b, fn.this_param, fn.id)
	allow_pp := b.in_constructor && fn.body != nil && !b.in_ambient
	_bind_formal_params(b, fn.params, fn.id, fn.id, allow_pp, !b.in_ambient, fn.body != nil)
	_bind_type_annotation(b, fn.return_type, fn.id)

	if fn.body != nil {
		_record_node(b, fn.body.id, fn.body, fn.id)
		for d in fn.body.directives {
			_bind_directive(b, d, fn.body.id)
		}
		_bind_stmt_list(b, fn.body.statements, fn.body.id)
	}

	if !b.is_declaration_file {
		if len(b.fb.active_labels) != save_labels_len {
			(^runtime.Raw_Dynamic_Array)(&b.fb.active_labels).len = save_labels_len
		}
		b.fb.current_flow = save_flow
		b.fb.break_target = save_break
		b.fb.continue_target = save_cont
		b.fb.return_target = save_ret
		b.fb.exception_target = save_exc
	}
	b.var_container = save_var
	b.block_container = save_block
	b.container_sym = save_cont_sym
	b.in_export_context = save_exp_ctx
	b.in_ambient = save_ambient
	b.in_strict = save_strict
	b.jump_boundary = save_jump_boundary
	b.iter_depth = save_iter_depth
	b.switch_depth = save_switch_depth
}

@(private = "file")
_bind_arrow_function :: #force_no_inline proc(b: ^File_Binder, fn: ^ast.Arrow_Function_Expr, parent_id: syntax.Node_Id) {
	if fn == nil {
		return
	}
	save_scope := _push_scope(b, fn.id)
	_record_node(b, fn.id, fn, parent_id)

	save_var := b.var_container
	save_block := b.block_container
	save_cont_sym := b.container_sym
	save_exp_ctx := b.in_export_context
	save_strict := b.in_strict
	save_jump_boundary := b.jump_boundary
	save_iter_depth := b.iter_depth
	save_switch_depth := b.switch_depth
	save_flow := b.fb.current_flow
	save_break := b.fb.break_target
	save_cont := b.fb.continue_target
	save_ret := b.fb.return_target
	save_exc := b.fb.exception_target
	save_labels_len := len(b.fb.active_labels)

	b.var_container = fn.id
	b.block_container = fn.id
	b.container_sym = SYMBOL_ID_NONE
	b.in_export_context = false
	if body_blk, is_blk := fn.body.(^ast.Function_Body); is_blk && body_blk != nil && _directives_have_use_strict(body_blk.directives) {
		b.in_strict = true
		if !b.is_declaration_file && !b.in_ambient {
			_check_use_strict_simple_params(b, fn.params)
		}
	}
	b.jump_boundary = len(b.label_stack)
	b.iter_depth = 0
	b.switch_depth = 0

	if !b.is_declaration_file {
		b.fb.current_flow = flow_create_start(&b.fb, fn.id, save_flow)
		b.fb.break_target = FLOW_ID_NONE
		b.fb.continue_target = FLOW_ID_NONE
		b.fb.return_target = FLOW_ID_NONE
		b.fb.exception_target = FLOW_ID_NONE
	}

	_bind_type_param_decl(b, fn.type_parameters, fn.id, fn.id)
	_bind_formal_params(b, fn.params, fn.id, fn.id, false, !b.in_ambient)
	_bind_type_annotation(b, fn.return_type, fn.id)

	switch body in fn.body {
	case ^ast.Function_Body:
		if body != nil {
			_record_node(b, body.id, body, fn.id)
			for d in body.directives {
				_bind_directive(b, d, body.id)
			}
			_bind_stmt_list(b, body.statements, body.id)
		}
	case ast.Expr:
		_bind_expr(b, body, fn.id)
	}

	if !b.is_declaration_file {
		if len(b.fb.active_labels) != save_labels_len {
			(^runtime.Raw_Dynamic_Array)(&b.fb.active_labels).len = save_labels_len
		}
		b.fb.current_flow = save_flow
		b.fb.break_target = save_break
		b.fb.continue_target = save_cont
		b.fb.return_target = save_ret
		b.fb.exception_target = save_exc
	}
	b.var_container = save_var
	b.block_container = save_block
	b.container_sym = save_cont_sym
	b.in_export_context = save_exp_ctx
	b.in_strict = save_strict
	b.jump_boundary = save_jump_boundary
	b.iter_depth = save_iter_depth
	b.switch_depth = save_switch_depth
	b.current_scope = save_scope
}

@(private = "file")
_bind_this_param :: proc(b: ^File_Binder, tp: ^ast.Ts_This_Parameter, parent_id: syntax.Node_Id) {
	if tp == nil {
		return
	}
	_record_node(b, tp.id, tp, parent_id)
	_bind_type_annotation(b, tp.type_annotation, tp.id)
}

@(private = "file")
_bind_formal_params :: proc(
	b: ^File_Binder,
	params: ^ast.Formal_Parameters,
	parent_id: syntax.Node_Id,
	scope_container: syntax.Node_Id,
	allow_param_props: bool,
	check_strict_params: bool = false,
	allow_initializers: bool = true,
) {
	if params == nil {
		return
	}
	_record_node(b, params.id, params, parent_id)
	for &p in params.items {
		_record_node(b, p.id, &p, params.id)
		for dec in p.decorators {
			if !b.is_declaration_file && dec != nil {
				_emit_binder_error(b, diag.DIAG_T_INVALID_DECORATOR_TARGET, dec.span, "decorator_not_valid_here")
			}
			_bind_decorator(b, dec, p.id)
		}
		has_param_prop_mod := p.accessibility != .None || .Readonly in p.flags || .Override in p.flags
		if has_param_prop_mod && !allow_param_props && !b.is_declaration_file {
			_emit_binder_error(b, diag.DIAG_T_PARAM_PROP_NO_IMPL, p.span, "parameter_property_not_allowed")
		}
		param_flags := Check_Symbol_Flags{.Function_Scoped_Variable}
		if .Optional in p.flags {
			param_flags += {.Optional}
		}
		if bi, is_ident := p.pattern.(^ast.Binding_Ident); is_ident && bi != nil {
			_record_node(b, bi.id, bi, p.id)
			if check_strict_params {
				_check_strict_binding_name(b, bi.name, bi.span)
			}
			atom := _intern_copy(b, bi.name)
			tbl := _ensure_locals(b, scope_container)
			sym_id := _declare_in_table(b, tbl, SYMBOL_ID_NONE, atom, param_flags, SYMBOL_EXCLUDES_PARAMETER, p.id)
			_set_node_symbol(b, p.id, sym_id)
			_set_node_symbol(b, bi.id, sym_id)

			// Constructor parameter property: `constructor(public x: number)`
			is_param_prop := allow_param_props && has_param_prop_mod
			if is_param_prop && b.class_sym != SYMBOL_ID_NONE {
				prop_flags := Check_Symbol_Flags{.Property}
				prop_flags |= _accessibility_to_flag(p.accessibility)
				if .Readonly in p.flags {
					prop_flags += {.Readonly}
				}
				if .Optional in p.flags {
					prop_flags += {.Optional}
				}
				mem_tbl := _ensure_members(b, b.class_sym)
				_ = _declare_in_table(b, mem_tbl, b.class_sym, atom, prop_flags, SYMBOL_EXCLUDES_PROPERTY, p.id, true, false, .Class_Body)
			}
		} else {
			if has_param_prop_mod && allow_param_props && !b.is_declaration_file {
				_emit_binder_error(b, diag.DIAG_T_PARAM_PROP_NO_IMPL, p.span, "parameter_property_destructuring")
			}
			_bind_binding_pattern(b, p.pattern, p.id, scope_container, param_flags, SYMBOL_EXCLUDES_PARAMETER, false, true, check_strict_params)
		}
		_bind_type_annotation(b, p.type_annotation, p.id)
		if p.initializer != nil {
			if !allow_initializers && !b.is_declaration_file {
				_emit_binder_error(b, diag.DIAG_T_UNEXPECTED_TS_SYNTAX, p.span, "param_initializer_in_signature")
			}
			_bind_expr(b, p.initializer, p.id)
		}
	}
	if params.rest != nil {
		r := params.rest
		_record_node(b, r.id, r, params.id)
		for dec in r.decorators {
			if !b.is_declaration_file && dec != nil {
				_emit_binder_error(b, diag.DIAG_T_INVALID_DECORATOR_TARGET, dec.span, "decorator_not_valid_here")
			}
			_bind_decorator(b, dec, r.id)
		}
		if r.rest != nil {
			_record_node(b, r.rest.id, r.rest, r.id)
			_bind_binding_pattern(
				b,
				r.rest.argument,
				r.rest.id,
				scope_container,
				{.Function_Scoped_Variable},
				SYMBOL_EXCLUDES_PARAMETER,
				false,
				true,
				check_strict_params,
			)
		}
		_bind_type_annotation(b, r.type_annotation, r.id)
	}
}

@(private = "file")
_bind_class :: #force_no_inline proc(b: ^File_Binder, cls: ^ast.Class_Node, parent_id: syntax.Node_Id, is_decl: bool) {
	if cls == nil {
		return
	}
	save_scope := _push_scope(b, cls.id)
	defer b.current_scope = save_scope
	_record_node(b, cls.id, cls, parent_id)
	is_exported := is_decl && _should_export_current(b)
	if is_decl {
		b.export_next_decl = false
		b.export_next_type = false
	}

	for dec in cls.decorators {
		if !b.is_declaration_file && (.Declare in cls.flags || b.in_ambient) && dec != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_DECORATOR_TARGET, dec.span, "decorator_not_valid_here")
		}
		_bind_decorator(b, dec, cls.id)
	}

	flags := Check_Symbol_Flags{.Class}
	if .Abstract in cls.flags {
		flags += {.Abstract}
	}
	if .Declare in cls.flags || b.in_ambient {
		flags += {.Ambient}
	}

	cls_sym: Symbol_Id
	if cls.name != nil {
		_record_node(b, cls.name.id, cls.name, cls.id)
		if !b.is_declaration_file {
			_check_predefined_type_name(b, cls.name.name, cls.name.span)
		}
		if !(.Declare in cls.flags || b.in_ambient) {
			_check_strict_binding_name(b, cls.name.name, cls.name.span)
		}
		atom := _intern_copy(b, cls.name.name)
		if is_decl {
			cls_sym = _declare_in_scope(b, b.block_container, atom, flags, SYMBOL_EXCLUDES_CLASS, cls.id, is_exported)
		} else {
			tbl := _ensure_locals(b, cls.id)
			cls_sym = _declare_in_table(b, tbl, SYMBOL_ID_NONE, atom, flags, SYMBOL_EXCLUDES_CLASS, cls.id)
		}
		_set_node_symbol(b, cls.id, cls_sym)
		_set_node_symbol(b, cls.name.id, cls_sym)
	} else {
		cls_sym = _new_symbol(b, str.ATOM_EMPTY, flags, SYMBOL_ID_NONE, Node_Ref{file = b.file_id, node = cls.id})
		_set_node_symbol(b, cls.id, cls_sym)
	}

	save_class := b.class_sym
	save_class_body := b.cur_class_body_id
	save_ambient := b.in_ambient
	save_exp_ctx := b.in_export_context
	save_strict := b.in_strict
	b.class_sym = cls_sym
	b.cur_class_body_id = cls.body.id if cls.body != nil else syntax.NODE_ID_NONE
	if .Declare in cls.flags {
		b.in_ambient = true
	}
	b.in_export_context = false
	b.in_strict = true

	_bind_type_param_decl(b, cls.type_parameters, cls.id, cls.id)
	if cls.super_class != nil {
		_bind_expr(b, cls.super_class, cls.id)
	}
	_bind_type_arg_instantiation(b, cls.super_type_arguments, cls.id)
	for impl in cls.implements {
		if impl == nil {
			continue
		}
		_record_node(b, impl.id, impl, cls.id)
		_bind_ts_type_name(b, impl.expression, impl.id)
		_bind_type_arg_instantiation(b, impl.type_arguments, impl.id)
	}

	if cls.body != nil {
		_record_node(b, cls.body.id, cls.body, cls.id)
		computed_count := 0
		has_bodyless_or_multi_ctor := false
		seen_ctor := false
		check_body := !b.is_declaration_file
		for elem in cls.body.body {
			if check_body {
				#partial switch el in elem {
				case ^ast.Method_Definition:
					if el != nil {
						if .Computed in el.flags {
							computed_count += 1
						}
						if el.kind == .Constructor {
							if seen_ctor || el.value == nil || el.value.body == nil {
								has_bodyless_or_multi_ctor = true
							}
							seen_ctor = true
						} else if el.value == nil || el.value.body == nil {
							has_bodyless_or_multi_ctor = true
						}
					}
				case ^ast.Property_Definition:
					if el != nil && (.Computed in el.flags) {
						computed_count += 1
					}
				case ^ast.Accessor_Property:
					if el != nil && (.Computed in el.flags) {
						computed_count += 1
					}
				}
			}
			_bind_class_element(b, elem, cls.body.id, cls_sym)
		}
		if check_body {
			if intrinsics.unlikely(has_bodyless_or_multi_ctor) && !b.in_ambient {
				_check_class_body_overloads(b, cls)
			}
			if intrinsics.unlikely(computed_count >= 2) {
				_check_class_computed_symbol_dups(b, cls.body.body)
			}
		}
	}

	b.class_sym = save_class
	b.cur_class_body_id = save_class_body
	b.in_ambient = save_ambient
	b.in_export_context = save_exp_ctx
	b.in_strict = save_strict
}

@(private = "file")
_bind_class_element :: proc(b: ^File_Binder, elem: ast.Class_Element, parent_id: syntax.Node_Id, cls_sym: Symbol_Id) {
	if elem == nil {
		return
	}
	switch el in elem {
	case ^ast.Static_Block:
		if el == nil {
			return
		}
		save_scope := _push_scope(b, el.id)
		_record_node(b, el.id, el, parent_id)
		save_var := b.var_container
		save_block := b.block_container
		save_cont_sym := b.container_sym
		save_jump_boundary := b.jump_boundary
		save_iter_depth := b.iter_depth
		save_switch_depth := b.switch_depth
		save_flow := b.fb.current_flow
		save_break := b.fb.break_target
		save_cont := b.fb.continue_target
		save_ret := b.fb.return_target
		save_exc := b.fb.exception_target

		b.var_container = el.id
		b.block_container = el.id
		b.container_sym = SYMBOL_ID_NONE
		b.jump_boundary = len(b.label_stack)
		b.iter_depth = 0
		b.switch_depth = 0
		if !b.is_declaration_file {
			b.fb.current_flow = flow_create_start(&b.fb, el.id)
			b.fb.break_target = FLOW_ID_NONE
			b.fb.continue_target = FLOW_ID_NONE
			b.fb.return_target = FLOW_ID_NONE
			b.fb.exception_target = FLOW_ID_NONE
		}

		_bind_stmt_list(b, el.body, el.id)

		if !b.is_declaration_file {
			b.fb.current_flow = save_flow
			b.fb.break_target = save_break
			b.fb.continue_target = save_cont
			b.fb.return_target = save_ret
			b.fb.exception_target = save_exc
		}
		b.var_container = save_var
		b.block_container = save_block
		b.container_sym = save_cont_sym
		b.jump_boundary = save_jump_boundary
		b.iter_depth = save_iter_depth
		b.switch_depth = save_switch_depth
		b.current_scope = save_scope

	case ^ast.Method_Definition:
		if el == nil {
			return
		}
		_record_node(b, el.id, el, parent_id)
		has_body := el.value != nil && el.value.body != nil
		if el.value != nil {
			is_amb_method := b.in_ambient || (.Declare in el.flags)
			if .Async in el.value.flags && is_amb_method {
				_emit_binder_error(b, diag.DIAG_T_INVALID_MODIFIER, el.span, "async_in_ambient", "async")
			}
			if .Generator in el.value.flags {
				if is_amb_method {
					_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, el.span, "generator_in_ambient", "*")
				} else if !has_body && (.Abstract not_in el.flags) {
					_emit_binder_error(b, diag.DIAG_T_UNEXPECTED_TS_SYNTAX, el.span, "generator_overload", "*")
				} else if has_body && (.Async not_in el.value.flags) && el.value.return_type == nil && !b.is_declaration_file {
					b.has_untyped_sync_generator = true
				}
			}
		}
		for dec in el.decorators {
			if !b.is_declaration_file && dec != nil {
				if !has_body || .Abstract in el.flags || .Declare in el.flags || b.in_ambient {
					tag := "decorator_not_valid_here" if (.Abstract in el.flags && (el.kind == .Get || el.kind == .Set)) else "decorator_requires_implementation"
					_emit_binder_error(b, diag.DIAG_T_INVALID_DECORATOR_TARGET, dec.span, tag)
				}
			}
			_bind_decorator(b, dec, el.id)
		}
		if !b.is_declaration_file && b.is_ts && (.Static in el.flags) {
			is_static_ctor := el.kind == .Constructor
			if !is_static_ctor && el.kind == .Method && (.Computed not_in el.flags) {
				if id, ok := el.key.(^ast.Ident_Name); ok && id != nil && id.name == "constructor" {
					is_static_ctor = true
				}
			}
			if is_static_ctor {
				_emit_binder_error(b, diag.DIAG_T_INVALID_MODIFIER, el.span, "static_constructor", "static")
			}
		}
		if !b.is_declaration_file && el.kind == .Set && el.value != nil && el.value.params != nil && len(el.value.params.items) > 0 {
			p0 := &el.value.params.items[0]
			if .Optional in p0.flags {
				_emit_binder_error(b, diag.DIAG_P_INVALID_GETTER_SETTER, p0.span, "setter_optional_param")
			}
			if p0.initializer != nil {
				_emit_binder_error(b, diag.DIAG_P_INVALID_GETTER_SETTER, p0.span, "setter_param_initializer")
			}
		}
		_bind_property_key(b, el.key, el.id, .Computed in el.flags)

		if el.kind != .Constructor && cls_sym != SYMBOL_ID_NONE {
			if name_atom, has_name := _property_key_atom(b, el.key, .Computed in el.flags); has_name {
				m_flags: Check_Symbol_Flags
				m_excludes: Check_Symbol_Flags
				#partial switch el.kind {
				case .Get:
					m_flags = {.Get_Accessor}
					m_excludes = SYMBOL_EXCLUDES_GET_ACCESSOR
				case .Set:
					m_flags = {.Set_Accessor}
					m_excludes = SYMBOL_EXCLUDES_SET_ACCESSOR
				case:
					m_flags = {.Method}
					m_excludes = SYMBOL_EXCLUDES_METHOD
				}
				m_flags |= _class_member_flags(el.flags, el.accessibility)
				if b.in_ambient {
					m_flags += {.Ambient}
				}
				is_static := .Static in el.flags
				tbl := _ensure_exports(b, cls_sym) if is_static else _ensure_members(b, cls_sym)
				if !b.is_declaration_file {
					if _, is_priv := el.key.(^ast.Private_Ident); is_priv {
						other_tbl := _ensure_members(b, cls_sym) if is_static else _ensure_exports(b, cls_sym)
						_check_same_class_private_cross_side(b, other_tbl, name_atom, el.id)
					}
				}
				sym_id := _declare_in_table(b, tbl, cls_sym, name_atom, m_flags, m_excludes, el.id, true, has_body, .Class_Body)
				_set_node_symbol(b, el.id, sym_id)
			}
		}

		if el.value != nil {
			save_val_scope := _push_scope(b, el.value.id)
			_record_node(b, el.value.id, el.value, el.id)
			save_ctor := b.in_constructor
			b.in_constructor = el.kind == .Constructor
			_bind_function_inner(b, el.value, false)
			b.in_constructor = save_ctor
			b.current_scope = save_val_scope
		}

	case ^ast.Property_Definition:
		if el == nil {
			return
		}
		_record_node(b, el.id, el, parent_id)
		for dec in el.decorators {
			if !b.is_declaration_file && dec != nil && (.Abstract in el.flags || .Declare in el.flags || b.in_ambient) {
				_emit_binder_error(b, diag.DIAG_T_INVALID_DECORATOR_TARGET, dec.span, "decorator_not_valid_here")
			}
			_bind_decorator(b, dec, el.id)
		}
		_bind_property_key(b, el.key, el.id, .Computed in el.flags)
		if cls_sym != SYMBOL_ID_NONE {
			if name_atom, has_name := _property_key_atom(b, el.key, .Computed in el.flags); has_name {
				p_flags := Check_Symbol_Flags{.Property} | _class_member_flags(el.flags, el.accessibility)
				if b.in_ambient {
					p_flags += {.Ambient}
				}
				is_static := .Static in el.flags
				tbl := _ensure_exports(b, cls_sym) if is_static else _ensure_members(b, cls_sym)
				if !b.is_declaration_file {
					if _, is_priv := el.key.(^ast.Private_Ident); is_priv {
						other_tbl := _ensure_members(b, cls_sym) if is_static else _ensure_exports(b, cls_sym)
						_check_same_class_private_cross_side(b, other_tbl, name_atom, el.id)
					}
				}
				sym_id := _declare_in_table(b, tbl, cls_sym, name_atom, p_flags, SYMBOL_EXCLUDES_PROPERTY, el.id, true, false, .Class_Body)
				_set_node_symbol(b, el.id, sym_id)
			}
		}
		_bind_type_annotation(b, el.type_annotation, el.id)
		if el.value != nil {
			_bind_expr(b, el.value, el.id)
		}

	case ^ast.Accessor_Property:
		if el == nil {
			return
		}
		_record_node(b, el.id, el, parent_id)
		for dec in el.decorators {
			if !b.is_declaration_file && dec != nil && (.Abstract in el.flags || .Declare in el.flags || b.in_ambient) {
				_emit_binder_error(b, diag.DIAG_T_INVALID_DECORATOR_TARGET, dec.span, "decorator_not_valid_here")
			}
			_bind_decorator(b, dec, el.id)
		}
		_bind_property_key(b, el.key, el.id, .Computed in el.flags)
		if cls_sym != SYMBOL_ID_NONE {
			if name_atom, has_name := _property_key_atom(b, el.key, .Computed in el.flags); has_name {
				p_flags := Check_Symbol_Flags{.Property, .Get_Accessor, .Set_Accessor} |
					_class_member_flags(el.flags, el.accessibility)
				if b.in_ambient {
					p_flags += {.Ambient}
				}
				is_static := .Static in el.flags
				tbl := _ensure_exports(b, cls_sym) if is_static else _ensure_members(b, cls_sym)
				if !b.is_declaration_file {
					if _, is_priv := el.key.(^ast.Private_Ident); is_priv {
						other_tbl := _ensure_members(b, cls_sym) if is_static else _ensure_exports(b, cls_sym)
						_check_same_class_private_cross_side(b, other_tbl, name_atom, el.id)
					}
				}
				sym_id := _declare_in_table(b, tbl, cls_sym, name_atom, p_flags, SYMBOL_EXCLUDES_PROPERTY, el.id, true, false, .Class_Body)
				_set_node_symbol(b, el.id, sym_id)
			}
		}
		_bind_type_annotation(b, el.type_annotation, el.id)
		if el.value != nil {
			_bind_expr(b, el.value, el.id)
		}

	case ^ast.Ts_Index_Signature:
		_bind_ts_index_signature(b, el, parent_id)
	}
}

@(private = "file")
_bind_decorator :: proc(b: ^File_Binder, dec: ^ast.Decorator, parent_id: syntax.Node_Id) {
	if dec == nil {
		return
	}
	_record_node(b, dec.id, dec, parent_id)
	_bind_expr(b, dec.expression, dec.id)
}

@(private = "file")
_bind_enum_decl :: #force_no_inline proc(b: ^File_Binder, decl: ^ast.Ts_Enum_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	_record_node(b, decl.id, decl, parent_id)
	is_exported := _should_export_current(b)
	b.export_next_decl = false
	b.export_next_type = false

	flags := Check_Symbol_Flags{.Const_Enum} if decl.is_const else Check_Symbol_Flags{.Regular_Enum}
	excludes := SYMBOL_EXCLUDES_CONST_ENUM if decl.is_const else SYMBOL_EXCLUDES_REGULAR_ENUM
	if decl.declare || b.in_ambient {
		flags += {.Ambient}
	}

	enum_sym: Symbol_Id
	if decl.name != nil {
		_record_node(b, decl.name.id, decl.name, decl.id)
		if !b.is_declaration_file {
			_check_predefined_type_name(b, decl.name.name, decl.name.span)
		}
		if !(decl.declare || b.in_ambient) {
			_check_strict_binding_name(b, decl.name.name, decl.name.span)
		}
		atom := _intern_copy(b, decl.name.name)
		enum_sym = _declare_in_scope(b, b.block_container, atom, flags, excludes, decl.id, is_exported)
		_set_node_symbol(b, decl.id, enum_sym)
		_set_node_symbol(b, decl.name.id, enum_sym)
	}

	if decl.body != nil {
		_record_node(b, decl.body.id, decl.body, decl.id)
		exp_tbl := _ensure_exports(b, enum_sym) if enum_sym != SYMBOL_ID_NONE else SYMBOL_TABLE_ID_NONE
		for m in decl.body.members {
			if m == nil {
				continue
			}
			_record_node(b, m.id, m, decl.body.id)
			name_atom, has_name := _bind_enum_member_name(b, m.name, m.id)
			if has_name && exp_tbl != SYMBOL_TABLE_ID_NONE {
				sym_id := _declare_in_table(b, exp_tbl, enum_sym, name_atom, {.Enum_Member}, SYMBOL_EXCLUDES_ENUM_MEMBER, m.id)
				_set_node_symbol(b, m.id, sym_id)
			}
			if m.initializer != nil {
				_bind_expr(b, m.initializer, m.id)
			}
		}
	}
}

@(private = "file")
_bind_enum_member_name :: proc(b: ^File_Binder, name: ast.Ts_Enum_Member_Name, parent_id: syntax.Node_Id) -> (str.Atom, bool) {
	switch n in name {
	case ^ast.Ident_Name:
		if n != nil {
			_record_node(b, n.id, n, parent_id)
			return _intern_copy(b, n.name), true
		}
	case ^ast.String_Literal:
		if n != nil {
			_record_node(b, n.id, n, parent_id)
			return _intern_copy(b, string(n.value)), true
		}
	case ^ast.Template_Literal:
		if n != nil {
			_bind_template_literal(b, n, parent_id)
			if len(n.expressions) == 0 && len(n.quasis) == 1 {
				return _intern_copy(b, string(n.quasis[0].cooked)), true
			}
		}
	}
	return str.ATOM_EMPTY, false
}

@(private = "file")
_bind_type_alias_decl :: proc(b: ^File_Binder, decl: ^ast.Ts_Type_Alias_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	save_scope := _push_scope(b, decl.id)
	defer b.current_scope = save_scope
	_record_node(b, decl.id, decl, parent_id)
	is_exported := _should_export_current(b)
	b.export_next_decl = false
	b.export_next_type = false

	flags := Check_Symbol_Flags{.Type_Alias}
	if decl.declare || b.in_ambient {
		flags += {.Ambient}
	}
	if decl.name != nil {
		_record_node(b, decl.name.id, decl.name, decl.id)
		if !b.is_declaration_file {
			_check_predefined_type_name(b, decl.name.name, decl.name.span)
		}
		atom := _intern_copy(b, decl.name.name)
		sym_id := _declare_in_scope(b, b.block_container, atom, flags, SYMBOL_EXCLUDES_TYPE_ALIAS, decl.id, is_exported, false)
		_set_node_symbol(b, decl.id, sym_id)
		_set_node_symbol(b, decl.name.id, sym_id)
	}
	_bind_type_param_decl(b, decl.type_parameters, decl.id, decl.id)
	_bind_ts_type(b, decl.type_annotation, decl.id)
}

@(private = "file")
_bind_interface_decl :: proc(b: ^File_Binder, decl: ^ast.Ts_Interface_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	save_scope := _push_scope(b, decl.id)
	defer b.current_scope = save_scope
	_record_node(b, decl.id, decl, parent_id)
	is_exported := _should_export_current(b)
	b.export_next_decl = false
	b.export_next_type = false

	flags := Check_Symbol_Flags{.Interface}
	if decl.declare || b.in_ambient {
		flags += {.Ambient}
	}

	iface_sym: Symbol_Id
	if decl.name != nil {
		_record_node(b, decl.name.id, decl.name, decl.id)
		if !b.is_declaration_file {
			_check_predefined_type_name(b, decl.name.name, decl.name.span)
		}
		atom := _intern_copy(b, decl.name.name)
		iface_sym = _declare_in_scope(b, b.block_container, atom, flags, SYMBOL_EXCLUDES_INTERFACE, decl.id, is_exported, false)
		_set_node_symbol(b, decl.id, iface_sym)
		_set_node_symbol(b, decl.name.id, iface_sym)
	}

	_bind_type_param_decl(b, decl.type_parameters, decl.id, decl.id)
	for ext in decl.extends {
		if ext == nil {
			continue
		}
		_record_node(b, ext.id, ext, decl.id)
		_bind_expr(b, ext.expression, ext.id)
		_bind_type_arg_instantiation(b, ext.type_arguments, ext.id)
	}

	if decl.body != nil {
		_record_node(b, decl.body.id, decl.body, decl.id)
		computed_count := 0
		check_computed := !b.is_declaration_file
		for sig in decl.body.body {
			if check_computed {
				#partial switch s in sig {
				case ^ast.Ts_Property_Signature:
					if s != nil && s.computed {
						computed_count += 1
					}
				case ^ast.Ts_Method_Signature:
					if s != nil && s.computed {
						computed_count += 1
					}
				}
			}
			_bind_ts_signature(b, sig, decl.body.id, iface_sym)
		}
		if intrinsics.unlikely(computed_count >= 2) {
			_check_sig_list_computed_symbol_dups(b, decl.body.body)
		}
	}
}

@(private = "file")
_bind_module_decl :: #force_no_inline proc(b: ^File_Binder, decl: ^ast.Ts_Module_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	save_scope := _push_scope(b, decl.id, true)
	defer b.current_scope = save_scope
	_record_node(b, decl.id, decl, parent_id)
	explicitly_exported := b.export_next_decl
	is_exported := _should_export_current(b)
	b.export_next_decl = false
	b.export_next_type = false

	// 1. `declare global { ... }`
	if decl.kind == .Global {
		if explicitly_exported && !b.is_declaration_file {
			_emit_binder_error(b, diag.DIAG_T_INVALID_NAMESPACE_CONTEXT, decl.span, "export_ambient_module")
		}
		if n, ok := decl.name.(^ast.Ident_Name); ok && n != nil {
			_record_node(b, n.id, n, decl.id)
		}
		global_sym := _new_symbol(
			b,
			_intern_copy(b, "global"),
			{.Namespace_Module, .Ambient},
			SYMBOL_ID_NONE,
			Node_Ref{file = b.file_id, node = decl.id},
		)
		exp_tbl := _ensure_exports(b, global_sym)
		_set_node_symbol(b, decl.id, global_sym)
		if int(decl.id) < len(b.node_locals) {
			b.node_locals[decl.id] = exp_tbl
		}
		_lazy_append(b, &b.global_augmentations, global_sym)

		save_var := b.var_container
		save_block := b.block_container
		save_cont := b.container_sym
		save_amb := b.in_ambient
		save_exp_ctx := b.in_export_context
		b.var_container = decl.id
		b.block_container = decl.id
		b.container_sym = global_sym
		b.in_ambient = true
		b.in_export_context = true

		_bind_module_decl_body(b, decl.body, decl.id)

		b.var_container = save_var
		b.block_container = save_block
		b.container_sym = save_cont
		b.in_ambient = save_amb
		b.in_export_context = save_exp_ctx
		return
	}

	// 2. Ambient external module / module augmentation: `declare module "spec" { ... }`
	if lit, is_str := decl.name.(^ast.String_Literal); is_str && lit != nil {
		if !b.is_declaration_file {
			if explicitly_exported {
				_emit_binder_error(b, diag.DIAG_T_INVALID_NAMESPACE_CONTEXT, decl.span, "export_ambient_module")
			}
			_check_ambient_external_module_nesting(b, decl, parent_id)
		}
		_record_node(b, lit.id, lit, decl.id)
		if decl.attributes != nil {
			_bind_with_clause(b, decl.attributes, decl.id)
		}
		spec := string(lit.value)
		spec_atom := _intern_copy(b, spec)
		mod_flags := Check_Symbol_Flags{.Value_Module, .Ambient}
		if decl.body == nil {
			mod_flags += {.Shorthand_Ambient_Module}
		}
		mod_sym := _new_symbol(
			b,
			spec_atom,
			mod_flags,
			SYMBOL_ID_NONE,
			Node_Ref{file = b.file_id, node = decl.id},
		)
		if decl.body != nil {
			_ = _ensure_exports(b, mod_sym)
		}
		_set_node_symbol(b, decl.id, mod_sym)
		_lazy_append(b, &b.ambient_modules, Ambient_Module_Entry{
			specifier       = spec,
			symbol_id       = mod_sym,
			node_id         = decl.id,
			is_augmentation = b.is_external_module,
		})

		if decl.body != nil {
			save_var := b.var_container
			save_block := b.block_container
			save_cont := b.container_sym
			save_amb := b.in_ambient
			save_exp_ctx := b.in_export_context
			b.var_container = decl.id
			b.block_container = decl.id
			b.container_sym = mod_sym
			b.in_ambient = true
			has_exp_decl := false
			if mb, is_mb := decl.body.(^ast.Ts_Module_Block); is_mb && mb != nil {
				has_exp_decl = _stmts_have_export_decls(mb.body)
			}
			b.in_export_context = !has_exp_decl

			_bind_module_decl_body(b, decl.body, decl.id)

			b.var_container = save_var
			b.block_container = save_block
			b.container_sym = save_cont
			b.in_ambient = save_amb
			b.in_export_context = save_exp_ctx
		}
		return
	}

	// 3. Internal namespace: `namespace A { ... }` / `namespace A.B { ... }`
	instantiated := _is_namespace_instantiated(decl, b.nodes[:], b.parents[:])
	flags := Check_Symbol_Flags{.Value_Module} if instantiated else Check_Symbol_Flags{.Namespace_Module}
	excludes := SYMBOL_EXCLUDES_VALUE_MODULE if instantiated else SYMBOL_EXCLUDES_NAMESPACE_MODULE
	if decl.declare || b.in_ambient {
		flags += {.Ambient}
	}

	ns_sym: Symbol_Id
	switch nm in decl.name {
	case ^ast.Binding_Ident:
		if nm != nil {
			_record_node(b, nm.id, nm, decl.id)
			if !(decl.declare || b.in_ambient) {
				_check_strict_binding_name(b, nm.name, nm.span)
			}
			atom := _intern_copy(b, nm.name)
			ns_sym = _declare_in_scope(b, b.block_container, atom, flags, excludes, decl.id, is_exported, instantiated)
			_set_node_symbol(b, decl.id, ns_sym)
			_set_node_symbol(b, nm.id, ns_sym)
		}
	case ^ast.Ident_Name:
		if nm != nil {
			_record_node(b, nm.id, nm, decl.id)
			if !(decl.declare || b.in_ambient) {
				_check_strict_binding_name(b, nm.name, nm.span)
			}
			atom := _intern_copy(b, nm.name)
			ns_sym = _declare_in_scope(b, b.block_container, atom, flags, excludes, decl.id, is_exported, instantiated)
			_set_node_symbol(b, decl.id, ns_sym)
			_set_node_symbol(b, nm.id, ns_sym)
		}
	case ^ast.String_Literal:
	}

	if ns_sym != SYMBOL_ID_NONE {
		_ = _ensure_exports(b, ns_sym)
	}

	save_var := b.var_container
	save_block := b.block_container
	save_cont := b.container_sym
	save_amb := b.in_ambient
	save_exp_ctx := b.in_export_context

	b.var_container = decl.id
	b.block_container = decl.id
	b.container_sym = ns_sym
	if decl.declare {
		b.in_ambient = true
	}

	if nested, is_nested := decl.body.(^ast.Ts_Module_Declaration); is_nested && nested != nil {
		// In `namespace A.B {}`, `B` is implicitly exported from `A`.
		b.in_export_context = true
		_bind_module_decl(b, nested, decl.id)
	} else {
		has_exp_decl := false
		if mb, is_mb := decl.body.(^ast.Ts_Module_Block); is_mb && mb != nil {
			has_exp_decl = _stmts_have_export_decls(mb.body)
		}
		b.in_export_context = b.in_ambient && !has_exp_decl
		_bind_module_decl_body(b, decl.body, decl.id)
	}

	b.var_container = save_var
	b.block_container = save_block
	b.container_sym = save_cont
	b.in_ambient = save_amb
	b.in_export_context = save_exp_ctx
}

@(private = "file")
_bind_module_decl_body :: proc(b: ^File_Binder, body: ast.Ts_Module_Decl_Body, parent_id: syntax.Node_Id) {
	switch bd in body {
	case ^ast.Ts_Module_Declaration:
		_bind_module_decl(b, bd, parent_id)
	case ^ast.Ts_Module_Block:
		if bd != nil {
			_record_node(b, bd.id, bd, parent_id)
			save_strict := b.in_strict
			save_jump_boundary := b.jump_boundary
			save_iter_depth := b.iter_depth
			save_switch_depth := b.switch_depth
			if _directives_have_use_strict(bd.directives) {
				b.in_strict = true
			}
			b.jump_boundary = len(b.label_stack)
			b.iter_depth = 0
			b.switch_depth = 0
			for d in bd.directives {
				_bind_directive(b, d, bd.id)
			}
			_bind_stmt_list(b, bd.body, bd.id)
			b.in_strict = save_strict
			b.jump_boundary = save_jump_boundary
			b.iter_depth = save_iter_depth
			b.switch_depth = save_switch_depth
		}
	}
}

@(private = "package", require_results)
_is_namespace_instantiated :: proc "contextless" (
	decl: ^ast.Ts_Module_Declaration,
	nodes: []ast.Ast_Node = nil,
	parents: []syntax.Node_Id = nil,
	depth: int = 0,
) -> bool {
	if decl == nil || decl.body == nil || depth >= 16 {
		return false
	}
	switch bd in decl.body {
	case ^ast.Ts_Module_Declaration:
		return _is_namespace_instantiated(bd, nodes, parents, depth + 1)
	case ^ast.Ts_Module_Block:
		if bd == nil {
			return false
		}
		for stmt in bd.body {
			if _stmt_instantiates_namespace(stmt, bd.body, decl.id, nodes, parents, depth + 1) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_stmt_declares_name :: proc "contextless" (stmt: ast.Stmt, target_name: string) -> (matched_stmt: ast.Stmt, ok: bool) {
	if stmt == nil || len(target_name) == 0 {
		return nil, false
	}
	#partial switch s in stmt {
	case ^ast.Export_Declaration:
		if s != nil && s.declaration != nil {
			return _stmt_declares_name(ast.decl_to_stmt(s.declaration), target_name)
		}
	case ^ast.Ts_Interface_Declaration:
		if s != nil && s.name != nil && s.name.name == target_name {
			return stmt, true
		}
	case ^ast.Ts_Type_Alias_Declaration:
		if s != nil && s.name != nil && s.name.name == target_name {
			return stmt, true
		}
	case ^ast.Ts_Enum_Declaration:
		if s != nil && s.name != nil && s.name.name == target_name {
			return stmt, true
		}
	case ^ast.Ts_Module_Declaration:
		if s != nil {
			switch nm in s.name {
			case ^ast.Binding_Ident:
				if nm != nil && nm.name == target_name {
					return stmt, true
				}
			case ^ast.Ident_Name:
				if nm != nil && nm.name == target_name {
					return stmt, true
				}
			case ^ast.String_Literal:
			}
		}
	case ^ast.Class_Node:
		if s != nil && s.name != nil && s.name.name == target_name {
			return stmt, true
		}
	case ^ast.Function_Node:
		if s != nil && s.name != nil && s.name.name == target_name {
			return stmt, true
		}
	case ^ast.Variable_Declaration:
		if s != nil {
			for &d in s.declarations {
				if bi, is_bi := d.binding.(^ast.Binding_Ident); is_bi && bi != nil && bi.name == target_name {
					return stmt, true
				}
			}
		}
	case ^ast.Ts_Import_Equals_Declaration:
		if s != nil && s.name != nil && s.name.name == target_name {
			return stmt, true
		}
	case ^ast.Import_Declaration:
		if s != nil {
			for sp_node in s.specifiers {
				switch sp_n in sp_node {
				case ^ast.Import_Specifier:
					if sp_n != nil && sp_n.local != nil && sp_n.local.name == target_name {
						return stmt, true
					}
				case ^ast.Import_Default_Specifier:
					if sp_n != nil && sp_n.local != nil && sp_n.local.name == target_name {
						return stmt, true
					}
				case ^ast.Import_Namespace_Specifier:
					if sp_n != nil && sp_n.local != nil && sp_n.local.name == target_name {
						return stmt, true
					}
				}
			}
		}
	}
	return nil, false
}

// Match TypeScript's `getModuleInstanceStateForAliasTarget`: an `export { X }` inside a
// namespace instantiates the namespace ONLY if `X` targets an instantiated declaration in
// the current block or an enclosing block/module/program (pure type-only exports like
// `namespace process { export { ProcessEventMap }; }` leave the namespace uninstantiated).
@(private = "file", require_results)
_export_specifier_instantiates_namespace :: proc "contextless" (
	local_name: string,
	block_stmts: []ast.Stmt,
	scope_node_id: syntax.Node_Id,
	nodes: []ast.Ast_Node,
	parents: []syntax.Node_Id,
	depth: int,
) -> bool {
	if len(local_name) == 0 || depth >= 16 {
		return true
	}
	found_in_block := false
	for st in block_stmts {
		if matched, ok := _stmt_declares_name(st, local_name); ok {
			found_in_block = true
			if _, is_ie := matched.(^ast.Ts_Import_Equals_Declaration); is_ie {
				return true
			}
			if _, is_imp := matched.(^ast.Import_Declaration); is_imp {
				return true
			}
			if _stmt_instantiates_namespace(matched, block_stmts, scope_node_id, nodes, parents, depth + 1) {
				return true
			}
		}
	}
	if found_in_block {
		return false
	}

	if len(nodes) == 0 || len(parents) == 0 || scope_node_id == syntax.NODE_ID_NONE {
		return true
	}
	cur := scope_node_id
	for steps := 0; cur != syntax.NODE_ID_NONE && int(cur) < len(parents) && steps < 64; steps += 1 {
		parent_id := parents[cur]
		if parent_id == syntax.NODE_ID_NONE || parent_id == cur || int(parent_id) >= len(nodes) {
			break
		}
		cur = parent_id
		container_stmts: []ast.Stmt
		#partial switch cn in nodes[cur] {
		case ^ast.Ts_Module_Block:
			if cn != nil {
				container_stmts = cn.body
			}
		case ^ast.Block_Stmt:
			if cn != nil {
				container_stmts = cn.body
			}
		case ^ast.Program:
			if cn != nil {
				container_stmts = cn.body
			}
		}
		if len(container_stmts) == 0 {
			continue
		}
		found_here := false
		for st in container_stmts {
			if matched, ok := _stmt_declares_name(st, local_name); ok {
				found_here = true
				if _, is_ie := matched.(^ast.Ts_Import_Equals_Declaration); is_ie {
					return true
				}
				if _, is_imp := matched.(^ast.Import_Declaration); is_imp {
					return true
				}
				if _stmt_instantiates_namespace(matched, container_stmts, cur, nodes, parents, depth + 1) {
					return true
				}
			}
		}
		if found_here {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_stmt_instantiates_namespace :: proc "contextless" (
	stmt: ast.Stmt,
	block_stmts: []ast.Stmt,
	scope_node_id: syntax.Node_Id,
	nodes: []ast.Ast_Node,
	parents: []syntax.Node_Id,
	depth: int,
) -> bool {
	if stmt == nil || depth >= 16 {
		return false
	}
	#partial switch s in stmt {
	case ^ast.Ts_Interface_Declaration, ^ast.Ts_Type_Alias_Declaration, ^ast.Empty_Stmt, ^ast.Import_Declaration:
		return false
	case ^ast.Ts_Enum_Declaration:
		return s != nil && !s.is_const
	case ^ast.Ts_Module_Declaration:
		return _is_namespace_instantiated(s, nodes, parents, depth + 1)
	case ^ast.Export_Declaration:
		if s == nil || s.export_kind == .Type {
			return false
		}
		if ie, is_ie := s.declaration.(^ast.Ts_Import_Equals_Declaration); is_ie {
			return ie != nil && ie.import_kind != .Type
		}
		return _stmt_instantiates_namespace(ast.decl_to_stmt(s.declaration), block_stmts, scope_node_id, nodes, parents, depth + 1)
	case ^ast.Export_Named_Declaration:
		if s == nil || s.export_kind == .Type {
			return false
		}
		for sp_node in s.specifiers {
			if sp_node == nil || sp_node.export_kind == .Type {
				continue
			}
			local_name := ""
			switch ln in sp_node.local {
			case ^ast.Ident_Name:
				if ln != nil {
					local_name = ln.name
				}
			case ^ast.Ident_Ref:
				if ln != nil {
					local_name = ln.name
				}
			case ^ast.String_Literal:
				return true
			}
			if _export_specifier_instantiates_namespace(local_name, block_stmts, scope_node_id, nodes, parents, depth + 1) {
				return true
			}
		}
		return false
	case ^ast.Ts_Import_Equals_Declaration:
		// Non-exported `import x = A.B;` does not instantiate a namespace (TS `getModuleInstanceStateWorker`).
		return false
	}
	return true
}

// =============================================================================
// ES Modules & TypeScript Import / Export Declarations
// =============================================================================

@(private = "file")
_bind_import_decl :: proc(b: ^File_Binder, decl: ^ast.Import_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	_record_node(b, decl.id, decl, parent_id)
	spec := ""
	if decl.source != nil {
		_record_node(b, decl.source.id, decl.source, decl.id)
		spec = string(decl.source.value)
	}
	if decl.with_clause != nil {
		_bind_with_clause(b, decl.with_clause, decl.id)
	}

	decl_type_only := decl.import_kind == .Type
	tbl := _ensure_locals(b, b.var_container)

	for sp_item in decl.specifiers {
		switch s in sp_item {
		case ^ast.Import_Specifier:
			if s == nil {
				continue
			}
			_record_node(b, s.id, s, decl.id)
			imp_atom := _bind_module_export_name(b, s.imported, s.id)
			if s.local != nil {
				_record_node(b, s.local.id, s.local, s.id)
				_check_strict_binding_name(b, s.local.name, s.local.span)
				local_atom := _intern_copy(b, s.local.name)
				sym_id := _declare_in_table(b, tbl, SYMBOL_ID_NONE, local_atom, {.Alias}, SYMBOL_EXCLUDES_ALIAS, s.id)
				if err := _pb_symbol_set_alias(b.pb, sym_id, Alias_Info{
					file         = b.file_id,
					specifier    = spec,
					export_name  = imp_atom,
					kind         = .Named_Import,
					is_type_only = decl_type_only || s.import_kind == .Type,
				}); err != nil {
					b.oom = true
				}
				_set_node_symbol(b, s.id, sym_id)
				_set_node_symbol(b, s.local.id, sym_id)
			}

		case ^ast.Import_Default_Specifier:
			if s == nil {
				continue
			}
			_record_node(b, s.id, s, decl.id)
			if s.local != nil {
				_record_node(b, s.local.id, s.local, s.id)
				_check_strict_binding_name(b, s.local.name, s.local.span)
				local_atom := _intern_copy(b, s.local.name)
				sym_id := _declare_in_table(b, tbl, SYMBOL_ID_NONE, local_atom, {.Alias}, SYMBOL_EXCLUDES_ALIAS, s.id)
				if err := _pb_symbol_set_alias(b.pb, sym_id, Alias_Info{
					file         = b.file_id,
					specifier    = spec,
					export_name  = str.ATOM_DEFAULT,
					kind         = .Default_Import,
					is_type_only = decl_type_only,
				}); err != nil {
					b.oom = true
				}
				_set_node_symbol(b, s.id, sym_id)
				_set_node_symbol(b, s.local.id, sym_id)
			}

		case ^ast.Import_Namespace_Specifier:
			if s == nil {
				continue
			}
			_record_node(b, s.id, s, decl.id)
			if s.local != nil {
				_record_node(b, s.local.id, s.local, s.id)
				_check_strict_binding_name(b, s.local.name, s.local.span)
				local_atom := _intern_copy(b, s.local.name)
				sym_id := _declare_in_table(b, tbl, SYMBOL_ID_NONE, local_atom, {.Alias}, SYMBOL_EXCLUDES_ALIAS, s.id)
				if err := _pb_symbol_set_alias(b.pb, sym_id, Alias_Info{
					file         = b.file_id,
					specifier    = spec,
					export_name  = str.ATOM_NONE,
					kind         = .Namespace_Import,
					is_type_only = decl_type_only,
				}); err != nil {
					b.oom = true
				}
				_set_node_symbol(b, s.id, sym_id)
				_set_node_symbol(b, s.local.id, sym_id)
			}
		}
	}
}

@(private = "file")
_bind_import_equals_decl :: #force_no_inline proc(b: ^File_Binder, decl: ^ast.Ts_Import_Equals_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	_record_node(b, decl.id, decl, parent_id)
	is_exported := _should_export_current(b)
	b.export_next_decl = false
	b.export_next_type = false

	alias_kind := Alias_Kind.Entity_Import_Equals
	spec := ""
	switch mr in decl.module_reference {
	case ^ast.Ident_Ref:
		if mr != nil {
			_record_node(b, mr.id, mr, decl.id)
		}
	case ^ast.Ts_Qualified_Name:
		_bind_ts_qualified_name(b, mr, decl.id)
	case ^ast.Ts_External_Module_Reference:
		if mr != nil {
			_record_node(b, mr.id, mr, decl.id)
			alias_kind = .Require_Import
			if mr.expression != nil {
				_record_node(b, mr.expression.id, mr.expression, mr.id)
				spec = string(mr.expression.value)
			}
		}
	}

	if decl.name != nil {
		_record_node(b, decl.name.id, decl.name, decl.id)
		_check_strict_binding_name(b, decl.name.name, decl.name.span)
		atom := _intern_copy(b, decl.name.name)
		sym_id := _declare_in_scope(b, b.var_container, atom, {.Alias}, SYMBOL_EXCLUDES_ALIAS, decl.id, is_exported)
		if err := _pb_symbol_set_alias(b.pb, sym_id, Alias_Info{
			file         = b.file_id,
			specifier    = spec,
			export_name  = str.ATOM_NONE,
			kind         = alias_kind,
			is_type_only = decl.import_kind == .Type,
		}); err != nil {
			b.oom = true
		}
		_set_node_symbol(b, decl.id, sym_id)
		_set_node_symbol(b, decl.name.id, sym_id)
	}
}

@(private = "file")
_bind_export_decl :: proc(b: ^File_Binder, decl: ^ast.Export_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	_record_node(b, decl.id, decl, parent_id)
	b.export_next_decl = true
	b.export_next_type = decl.export_kind == .Type
	_bind_stmt(b, ast.decl_to_stmt(decl.declaration), decl.id)
	b.export_next_decl = false
	b.export_next_type = false
}

@(private = "file")
_bind_export_named_decl :: #force_no_inline proc(b: ^File_Binder, decl: ^ast.Export_Named_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	_record_node(b, decl.id, decl, parent_id)
	decl_type_only := decl.export_kind == .Type
	exp_tbl := _ensure_exports(b, b.container_sym) if b.container_sym != SYMBOL_ID_NONE else SYMBOL_TABLE_ID_NONE

	for sp_item in decl.specifiers {
		if sp_item == nil {
			continue
		}
		_record_node(b, sp_item.id, sp_item, decl.id)
		local_atom := _bind_module_export_name(b, sp_item.local, sp_item.id)
		exp_atom := _bind_module_export_name(b, sp_item.exported, sp_item.id)
		if exp_atom == str.ATOM_EMPTY {
			exp_atom = local_atom
		}
		if exp_tbl != SYMBOL_TABLE_ID_NONE && exp_atom != str.ATOM_EMPTY {
			sym_id := _declare_in_table(b, exp_tbl, b.container_sym, exp_atom, {.Alias}, SYMBOL_EXCLUDES_ALIAS, sp_item.id)
			if err := _pb_symbol_set_alias(b.pb, sym_id, Alias_Info{
				file         = b.file_id,
				specifier    = "",
				export_name  = local_atom,
				kind         = .Local_Export,
				is_type_only = decl_type_only || sp_item.export_kind == .Type,
			}); err != nil {
				b.oom = true
			}
			_set_node_symbol(b, sp_item.id, sym_id)
		}
	}
}

@(private = "file")
_bind_export_from_decl :: #force_no_inline proc(b: ^File_Binder, decl: ^ast.Export_From_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	_record_node(b, decl.id, decl, parent_id)
	spec := ""
	if decl.source != nil {
		_record_node(b, decl.source.id, decl.source, decl.id)
		spec = string(decl.source.value)
	}
	if decl.with_clause != nil {
		_bind_with_clause(b, decl.with_clause, decl.id)
	}
	decl_type_only := decl.export_kind == .Type
	exp_tbl := _ensure_exports(b, b.container_sym) if b.container_sym != SYMBOL_ID_NONE else SYMBOL_TABLE_ID_NONE

	for sp_item in decl.specifiers {
		if sp_item == nil {
			continue
		}
		_record_node(b, sp_item.id, sp_item, decl.id)
		imp_atom := _bind_module_export_name(b, sp_item.local, sp_item.id)
		exp_atom := _bind_module_export_name(b, sp_item.exported, sp_item.id)
		if exp_atom == str.ATOM_EMPTY {
			exp_atom = imp_atom
		}
		if exp_tbl != SYMBOL_TABLE_ID_NONE && exp_atom != str.ATOM_EMPTY {
			sym_id := _declare_in_table(b, exp_tbl, b.container_sym, exp_atom, {.Alias}, SYMBOL_EXCLUDES_ALIAS, sp_item.id)
			if err := _pb_symbol_set_alias(b.pb, sym_id, Alias_Info{
				file         = b.file_id,
				specifier    = spec,
				export_name  = imp_atom,
				kind         = .Re_Export,
				is_type_only = decl_type_only || sp_item.export_kind == .Type,
			}); err != nil {
				b.oom = true
			}
			_set_node_symbol(b, sp_item.id, sym_id)
		}
	}
}

@(private = "file")
_bind_export_default_decl :: #force_no_inline proc(b: ^File_Binder, decl: ^ast.Export_Default_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	_record_node(b, decl.id, decl, parent_id)
	exp_tbl := _ensure_exports(b, b.container_sym) if b.container_sym != SYMBOL_ID_NONE else SYMBOL_TABLE_ID_NONE

	switch d in decl.declaration {
	case ^ast.Function_Node:
		if d == nil {
			return
		}
		if d.name != nil {
			b.export_next_decl = false
			_bind_function_decl(b, d, decl.id)
			local_sym := b.node_symbol[d.id] if int(d.id) < len(b.node_symbol) else SYMBOL_ID_NONE
			if exp_tbl != SYMBOL_TABLE_ID_NONE && local_sym != SYMBOL_ID_NONE {
				_register_default_export_sym(b, exp_tbl, local_sym, decl.span, d.body != nil)
			}
		} else {
			save_fn_scope := _push_scope(b, d.id)
			_record_node(b, d.id, d, decl.id)
			if exp_tbl != SYMBOL_TABLE_ID_NONE {
				sym_id := _declare_in_table(b, exp_tbl, b.container_sym, str.ATOM_DEFAULT, {.Function}, SYMBOL_EXCLUDES_FUNCTION, d.id)
				_set_node_symbol(b, d.id, sym_id)
				_set_node_symbol(b, decl.id, sym_id)
				if d.body != nil && !b.is_declaration_file && !b.in_ambient && (.Declare not_in d.flags) && sym_id != SYMBOL_ID_NONE {
					_check_dup_function_impl(b, sym_id, d.id, d.span, "default")
				}
			}
			_bind_function_inner(b, d, false)
			b.current_scope = save_fn_scope
		}

	case ^ast.Class_Node:
		if d == nil {
			return
		}
		if d.name != nil {
			b.export_next_decl = false
			_bind_class(b, d, decl.id, true)
			local_sym := b.node_symbol[d.id] if int(d.id) < len(b.node_symbol) else SYMBOL_ID_NONE
			if exp_tbl != SYMBOL_TABLE_ID_NONE && local_sym != SYMBOL_ID_NONE {
				_register_default_export_sym(b, exp_tbl, local_sym, decl.span, true)
			}
		} else {
			_bind_class(b, d, decl.id, false)
			cls_sym := b.node_symbol[d.id] if int(d.id) < len(b.node_symbol) else SYMBOL_ID_NONE
			if exp_tbl != SYMBOL_TABLE_ID_NONE && cls_sym != SYMBOL_ID_NONE {
				_register_default_export_sym(b, exp_tbl, cls_sym, decl.span, true)
			}
		}

	case ^ast.Ts_Interface_Declaration:
		if d == nil {
			return
		}
		b.export_next_decl = false
		_bind_interface_decl(b, d, decl.id)
		local_sym := b.node_symbol[d.id] if int(d.id) < len(b.node_symbol) else SYMBOL_ID_NONE
		if exp_tbl != SYMBOL_TABLE_ID_NONE && local_sym != SYMBOL_ID_NONE {
			_register_default_export_sym(b, exp_tbl, local_sym, decl.span, false)
		}

	case ast.Expr:
		_bind_expr(b, d, decl.id)
		if exp_tbl != SYMBOL_TABLE_ID_NONE {
			if _, has_prev := symbol_table_pool_get(&b.pb.tables, exp_tbl, str.ATOM_DEFAULT); has_prev && !b.is_declaration_file {
				_emit_binder_error(b, diag.DIAG_S_DUPLICATE_EXPORT, decl.span, "multiple_default_exports", "default")
			}
			unwrapped := ast.expr_without_parens(d)
			if ir, is_ident := unwrapped.(^ast.Ident_Ref); is_ident && ir != nil {
				sym_id := _declare_in_table(b, exp_tbl, b.container_sym, str.ATOM_DEFAULT, {.Alias}, SYMBOL_EXCLUDES_ALIAS, decl.id)
				if err := _pb_symbol_set_alias(b.pb, sym_id, Alias_Info{
					file        = b.file_id,
					specifier   = "",
					export_name = _intern_copy(b, ir.name),
					kind        = .Default_Export_Ident,
				}); err != nil {
					b.oom = true
				}
				_set_node_symbol(b, decl.id, sym_id)
			} else {
				sym_id := _declare_in_table(b, exp_tbl, b.container_sym, str.ATOM_DEFAULT, {.Export_Value}, {.Export_Value}, decl.id)
				_set_node_symbol(b, decl.id, sym_id)
			}
		}
	}
}

@(private = "file")
_bind_export_all_decl :: #force_no_inline proc(b: ^File_Binder, decl: ^ast.Export_All_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	_record_node(b, decl.id, decl, parent_id)
	spec := ""
	if decl.source != nil {
		_record_node(b, decl.source.id, decl.source, decl.id)
		spec = string(decl.source.value)
	}
	if decl.with_clause != nil {
		_bind_with_clause(b, decl.with_clause, decl.id)
	}

	if decl.exported != nil {
		// `export * as ns from "spec"` — exports `ns` externally WITHOUT introducing `ns` into local scope.
		exp_atom := _bind_module_export_name(b, decl.exported, decl.id)
		exp_tbl := _ensure_exports(b, b.container_sym) if b.container_sym != SYMBOL_ID_NONE else SYMBOL_TABLE_ID_NONE
		if exp_tbl != SYMBOL_TABLE_ID_NONE && exp_atom != str.ATOM_EMPTY {
			// Pass `SYMBOL_ID_NONE` as parent and ensure `len(b.star_exports) > 0` so `resolve_name`
			// filters this namespace re-export out of the file's own lexical scope while keeping it
			// exported in `module_symbol.exports` for external importers.
			sym_id := _declare_in_table(b, exp_tbl, SYMBOL_ID_NONE, exp_atom, {.Alias}, SYMBOL_EXCLUDES_ALIAS, decl.id)
			if err := _pb_symbol_set_alias(b.pb, sym_id, Alias_Info{
				file         = b.file_id,
				specifier    = spec,
				export_name  = str.ATOM_NONE,
				kind         = .Namespace_Export,
				is_type_only = decl.export_kind == .Type,
			}); err != nil {
				b.oom = true
			}
			if len(b.star_exports) == 0 && b.container_sym == b.module_symbol {
				_lazy_append(b, &b.star_exports, Star_Export_Entry{
					specifier    = "",
					is_type_only = true,
				})
			}
			_set_node_symbol(b, decl.id, sym_id)
		}
	} else {
		// `export * from "spec"`
		owner := SYMBOL_ID_NONE
		if b.container_sym != SYMBOL_ID_NONE && b.container_sym != b.module_symbol {
			owner = b.container_sym
		}
		is_type_only_star := decl.export_kind == .Type
		if is_type_only_star {
			b.pb.has_type_only_aliases = true
		}
		_lazy_append(b, &b.star_exports, Star_Export_Entry{
			specifier    = spec,
			span         = decl.span,
			node_id      = decl.id,
			owner_sym    = owner,
			is_type_only = is_type_only_star,
		})
	}
}

@(private = "file")
_bind_export_assignment :: #force_no_inline proc(b: ^File_Binder, decl: ^ast.Ts_Export_Assignment, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	_record_node(b, decl.id, decl, parent_id)
	_bind_expr(b, decl.expression, decl.id)

	exp_eq_atom := _intern_copy(b, "export=")
	exp_tbl := _ensure_exports(b, b.container_sym) if b.container_sym != SYMBOL_ID_NONE else SYMBOL_TABLE_ID_NONE
	unwrapped := ast.expr_without_parens(decl.expression)
	sym_id: Symbol_Id
	if ir, is_ident := unwrapped.(^ast.Ident_Ref); is_ident && ir != nil {
		if exp_tbl != SYMBOL_TABLE_ID_NONE {
			sym_id = _declare_in_table(b, exp_tbl, b.container_sym, exp_eq_atom, {.Alias}, SYMBOL_EXCLUDES_ALIAS, decl.id)
		} else {
			sym_id = _new_symbol(b, exp_eq_atom, {.Alias}, b.container_sym, Node_Ref{file = b.file_id, node = decl.id})
		}
		if err := _pb_symbol_set_alias(b.pb, sym_id, Alias_Info{
			file        = b.file_id,
			specifier   = "",
			export_name = _intern_copy(b, ir.name),
			kind        = .Export_Assignment,
		}); err != nil {
			b.oom = true
		}
	} else {
		if exp_tbl != SYMBOL_TABLE_ID_NONE {
			sym_id = _declare_in_table(b, exp_tbl, b.container_sym, exp_eq_atom, {.Export_Value}, {.Export_Value}, decl.id)
		} else {
			sym_id = _new_symbol(b, exp_eq_atom, {.Export_Value}, b.container_sym, Node_Ref{file = b.file_id, node = decl.id})
		}
	}
	// Only record top-level file `export =` on `b.export_assignment` (NOT `export =` inside
	// ambient `declare module "..." { export = foo; }` blocks, which live in the module's exports table).
	if b.container_sym == SYMBOL_ID_NONE || b.container_sym == b.module_symbol {
		b.export_assignment = sym_id
	}
	_set_node_symbol(b, decl.id, sym_id)
}

@(private = "file")
_bind_namespace_export_decl :: #force_no_inline proc(b: ^File_Binder, decl: ^ast.Ts_Namespace_Export_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	_record_node(b, decl.id, decl, parent_id)
	if decl.name != nil {
		_record_node(b, decl.name.id, decl.name, decl.id)
		name_atom := _intern_copy(b, decl.name.name)
		_lazy_append(b, &b.umd_exports, Umd_Global_Export{
			name    = name_atom,
			node_id = decl.id,
		})
	}
}

@(private = "file")
_bind_with_clause :: proc "contextless" (b: ^File_Binder, wc: ^ast.With_Clause, parent_id: syntax.Node_Id) {
	if wc == nil {
		return
	}
	_record_node(b, wc.id, wc, parent_id)
	for entry in wc.with_entries {
		if entry == nil {
			continue
		}
		_record_node(b, entry.id, entry, wc.id)
		switch k in entry.key {
		case ^ast.Ident_Name:
			if k != nil {
				_record_node(b, k.id, k, entry.id)
			}
		case ^ast.String_Literal:
			if k != nil {
				_record_node(b, k.id, k, entry.id)
			}
		}
		if entry.value != nil {
			_record_node(b, entry.value.id, entry.value, entry.id)
		}
	}
}

@(private = "file")
_bind_module_export_name :: proc(b: ^File_Binder, name: ast.Module_Export_Name, parent_id: syntax.Node_Id) -> str.Atom {
	switch n in name {
	case ^ast.Ident_Name:
		if n != nil {
			_record_node(b, n.id, n, parent_id)
			return _intern_copy(b, n.name)
		}
	case ^ast.Ident_Ref:
		if n != nil {
			_record_node(b, n.id, n, parent_id)
			return _intern_copy(b, n.name)
		}
	case ^ast.String_Literal:
		if n != nil {
			_record_node(b, n.id, n, parent_id)
			return _intern_copy(b, string(n.value))
		}
	}
	return str.ATOM_EMPTY
}

// =============================================================================
// Expressions & Conditional Control Flow
// =============================================================================

@(private = "file")
_bind_condition :: proc(
	b: ^File_Binder,
	expr: ast.Expr,
	parent_id: syntax.Node_Id,
	true_target: Flow_Id,
	false_target: Flow_Id,
	in_nullish_lhs: bool = false,
) {
	if b.is_declaration_file {
		_bind_expr(b, expr, parent_id)
		return
	}
	if expr == nil {
		flow_add_antecedent(&b.fb, true_target, flow_create_condition(&b.fb, {.True_Condition}, b.fb.current_flow, nil))
		flow_add_antecedent(&b.fb, false_target, flow_create_condition(&b.fb, {.False_Condition}, b.fb.current_flow, nil))
		return
	}

	// Handle logical / `!` / parenthesized conditions directly for exact short-circuit polarity.
	#partial switch e in expr {
	case ^ast.Paren_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_condition(b, e.expression, e.id, true_target, false_target, in_nullish_lhs)
			return
		}
	case ^ast.Unary_Expr:
		if e != nil && e.op == .Logical_Not {
			_record_node(b, e.id, e, parent_id)
			_bind_condition(b, e.argument, e.id, false_target, true_target, false)
			return
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_logical_expr_branches(b, e, true_target, false_target)
			return
		}
	case ^ast.Assignment_Expr:
		if e != nil && syntax.assignment_op_is_logical(e.op) {
			_record_node(b, e.id, e, parent_id)
			_bind_logical_assign_branches(b, e, true_target, false_target)
			return
		}
	}

	save_true := b.fb.true_target
	save_false := b.fb.false_target
	b.fb.true_target = true_target
	b.fb.false_target = false_target
	_bind_expr(b, expr, parent_id)
	b.fb.true_target = save_true
	b.fb.false_target = save_false

	flow_add_antecedent(&b.fb, true_target, flow_create_condition(&b.fb, {.True_Condition}, b.fb.current_flow, expr, in_nullish_lhs))
	flow_add_antecedent(&b.fb, false_target, flow_create_condition(&b.fb, {.False_Condition}, b.fb.current_flow, expr, in_nullish_lhs))
}

@(private = "file")
_bind_logical_expr_branches :: proc(
	b: ^File_Binder,
	e: ^ast.Logical_Expr,
	true_target: Flow_Id,
	false_target: Flow_Id,
) {
	pre_right := flow_create_branch_label(&b.fb)
	switch e.op {
	case .And:
		_bind_condition(b, e.left, e.id, pre_right, false_target)
	case .Or:
		_bind_condition(b, e.left, e.id, true_target, pre_right)
	case .Coalesce:
		_bind_condition(b, e.left, e.id, true_target, pre_right, true)
	}
	b.fb.current_flow = flow_finish_label(&b.fb, pre_right)
	_bind_condition(b, e.right, e.id, true_target, false_target)
}

@(private = "file")
_bind_logical_assign_branches :: #force_no_inline proc(
	b: ^File_Binder,
	e: ^ast.Assignment_Expr,
	true_target: Flow_Id,
	false_target: Flow_Id,
) {
	_set_node_flow(b, e.id, b.fb.current_flow)
	pre_right := flow_create_branch_label(&b.fb)
	left_expr := _assign_target_as_expr(e.left)
	if e.op == .Logical_And {
		_bind_assign_target(b, e.left, e.id)
		flow_add_antecedent(&b.fb, pre_right, flow_create_condition(&b.fb, {.True_Condition}, b.fb.current_flow, left_expr))
		flow_add_antecedent(&b.fb, false_target, flow_create_condition(&b.fb, {.False_Condition}, b.fb.current_flow, left_expr))
	} else {
		is_nullish := e.op == .Logical_Nullish
		_bind_assign_target(b, e.left, e.id)
		flow_add_antecedent(&b.fb, true_target, flow_create_condition(&b.fb, {.True_Condition}, b.fb.current_flow, left_expr, is_nullish))
		flow_add_antecedent(&b.fb, pre_right, flow_create_condition(&b.fb, {.False_Condition}, b.fb.current_flow, left_expr, is_nullish))
	}
	b.fb.current_flow = flow_finish_label(&b.fb, pre_right)
	_bind_expr(b, e.right, e.id)
	_bind_assign_target_flow(b, e.left)
	flow_add_antecedent(&b.fb, true_target, flow_create_condition(&b.fb, {.True_Condition}, b.fb.current_flow, e))
	flow_add_antecedent(&b.fb, false_target, flow_create_condition(&b.fb, {.False_Condition}, b.fb.current_flow, e))
}

// =============================================================================
// JSX / TSX Binding (Records all 6 concrete JSX nodes + flows into expressions & children)
// =============================================================================

@(private = "file")
_bind_jsx_element :: #force_no_inline proc(b: ^File_Binder, e: ^ast.Jsx_Element, parent_id: syntax.Node_Id) {
	if e == nil {
		return
	}
	_record_node(b, e.id, e, parent_id)
	_set_node_flow(b, e.id, b.fb.current_flow)
	open := &e.opening_element
	_bind_jsx_element_name(b, open.name, e.id)
	_bind_type_arg_instantiation(b, open.type_arguments, e.id)
	for attr_item in open.attributes {
		if attr_item.kind == .Spread {
			sp_attr := attr_item.value.spread
			if sp_attr == nil {
				continue
			}
			_record_node(b, sp_attr.id, sp_attr, e.id)
			_bind_expr(b, sp_attr.argument, sp_attr.id)
			continue
		}
		if attr_item.is_namespaced && attr_item.name.namespaced != nil {
			_bind_jsx_namespaced_name(b, attr_item.name.namespaced, e.id)
		}
		switch attr_item.kind {
		case .Boolean, .String, .Spread:
		case .Expr:
			if attr_item.value.expr != nil {
				_bind_expr(b, attr_item.value.expr, e.id)
			}
		case .Element:
			_bind_jsx_element(b, attr_item.value.element, e.id)
		case .Fragment:
			_bind_jsx_fragment(b, attr_item.value.fragment, e.id)
		}
	}
	for ch in e.children {
		_bind_jsx_child(b, ch, e.id)
	}
	if e.has_closing {
		_bind_jsx_element_name(b, e.closing_element.name, e.id)
	}
}

@(private = "file")
_bind_jsx_fragment :: #force_no_inline proc(b: ^File_Binder, f: ^ast.Jsx_Fragment, parent_id: syntax.Node_Id) {
	if f == nil {
		return
	}
	_record_node(b, f.id, f, parent_id)
	_set_node_flow(b, f.id, b.fb.current_flow)
	for ch in f.children {
		_bind_jsx_child(b, ch, f.id)
	}
}

@(private = "file")
_bind_jsx_element_name :: proc "contextless" (b: ^File_Binder, name: ast.Jsx_Element_Name, parent_id: syntax.Node_Id) {
	switch n in name {
	case ast.Jsx_Identifier:
	case ^ast.Ident_Ref:
		if n != nil {
			_record_node(b, n.id, n, parent_id)
			_set_node_flow(b, n.id, b.fb.current_flow)
		}
	case ^ast.Jsx_Namespaced_Name:
		_bind_jsx_namespaced_name(b, n, parent_id)
	case ^ast.Jsx_Member_Expression:
		_bind_jsx_member_expression(b, n, parent_id)
	case ^ast.This_Expr:
		if n != nil {
			_record_node(b, n.id, n, parent_id)
			_set_node_flow(b, n.id, b.fb.current_flow)
		}
	}
}

@(private = "file")
_bind_jsx_namespaced_name :: proc "contextless" (b: ^File_Binder, ns: ^ast.Jsx_Namespaced_Name, parent_id: syntax.Node_Id) {
	if ns == nil {
		return
	}
	_record_node(b, ns.id, ns, parent_id)
}

@(private = "file")
_bind_jsx_member_expression :: proc "contextless" (b: ^File_Binder, mem: ^ast.Jsx_Member_Expression, parent_id: syntax.Node_Id) {
	if mem == nil {
		return
	}
	_record_node(b, mem.id, mem, parent_id)
	switch obj in mem.object {
	case ^ast.Ident_Ref:
		if obj != nil {
			_record_node(b, obj.id, obj, mem.id)
			_set_node_flow(b, obj.id, b.fb.current_flow)
		}
	case ^ast.Jsx_Member_Expression:
		_bind_jsx_member_expression(b, obj, mem.id)
	case ^ast.This_Expr:
		if obj != nil {
			_record_node(b, obj.id, obj, mem.id)
			_set_node_flow(b, obj.id, b.fb.current_flow)
		}
	}
	_set_node_flow(b, mem.id, b.fb.current_flow)
}

@(private = "file")
_bind_jsx_child :: proc(b: ^File_Binder, child: ast.Jsx_Child, parent_id: syntax.Node_Id) {
	switch child.kind {
	case .Text:
	case .Element:
		_bind_jsx_element(b, child.payload.element, parent_id)
	case .Fragment:
		_bind_jsx_fragment(b, child.payload.fragment, parent_id)
	case .Expression_Container:
		if child.payload.expr != nil {
			_bind_expr(b, child.payload.expr, parent_id)
		}
	case .Spread_Child:
		sc := child.payload.spread
		if sc != nil {
			_record_node(b, sc.id, sc, parent_id)
			_bind_expr(b, sc.expression, sc.id)
		}
	}
}

@(private = "file")
_bind_expr :: proc(b: ^File_Binder, expr: ast.Expr, parent_id: syntax.Node_Id) {
	if expr == nil {
		return
	}
	switch e in expr {
	case ^ast.Invalid_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
		}
	case ^ast.Host_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
		}
	case ^ast.Jsx_Element:
		_bind_jsx_element(b, e, parent_id)
	case ^ast.Jsx_Fragment:
		_bind_jsx_fragment(b, e, parent_id)
	case ^ast.Boolean_Literal:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
		}
	case ^ast.Null_Literal:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
		}
	case ^ast.Numeric_Literal:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			if (b.is_ts || b.in_strict) && !b.is_declaration_file {
				_check_numeric_literal_strict(b, e)
			}
		}
	case ^ast.BigInt_Literal:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
		}
	case ^ast.String_Literal:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
		}
	case ^ast.RegExp_Literal:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
		}
	case ^ast.Ident_Ref:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_set_node_flow(b, e.id, b.fb.current_flow)
			_check_strict_reserved_word(b, e.name, e.span)
		}
	case ^ast.This_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_set_node_flow(b, e.id, b.fb.current_flow)
		}
	case ^ast.Super_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_set_node_flow(b, e.id, b.fb.current_flow)
		}
	case ^ast.Import_Meta:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_set_node_flow(b, e.id, b.fb.current_flow)
		}
	case ^ast.New_Target:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_set_node_flow(b, e.id, b.fb.current_flow)
		}
	case ^ast.Array_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			for elem in e.elements {
				if el, is_spread := elem.(^ast.Spread_Element); is_spread {
					if el != nil {
						_record_node(b, el.id, el, e.id)
						_bind_expr(b, el.argument, el.id)
					}
				} else if el, is_el := elem.(^ast.Elision); is_el {
					if el != nil {
						_record_node(b, el.id, el, e.id)
					}
				} else if el, is_expr := ast.array_elem_as_expr(elem); is_expr {
					_bind_expr(b, el, e.id)
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			for prop in e.properties {
				switch pr in prop {
				case ^ast.Object_Property:
					if pr != nil {
						_record_node(b, pr.id, pr, e.id)
						_bind_property_key(b, ast.object_property_key(pr), pr.id, .Computed in pr.flags)
						_bind_expr(b, pr.value, pr.id)
					}
				case ^ast.Object_Method_Property:
					if pr != nil {
						_record_node(b, pr.id, pr, e.id)
						if !b.is_declaration_file && pr.kind == .Set && pr.value != nil && pr.value.params != nil && len(pr.value.params.items) > 0 {
							p0 := &pr.value.params.items[0]
							if .Optional in p0.flags {
								_emit_binder_error(b, diag.DIAG_P_INVALID_GETTER_SETTER, p0.span, "setter_optional_param")
							}
							if p0.initializer != nil {
								_emit_binder_error(b, diag.DIAG_P_INVALID_GETTER_SETTER, p0.span, "setter_param_initializer")
							}
						}
						_bind_property_key(b, pr.key, pr.id, .Computed in pr.flags)
						_bind_function_expr(b, pr.value, pr.id)
					}
				case ^ast.Spread_Element:
					if pr != nil {
						_record_node(b, pr.id, pr, e.id)
						_bind_expr(b, pr.argument, pr.id)
					}
				}
			}
		}
	case ^ast.Function_Node:
		_bind_function_expr(b, e, parent_id)
	case ^ast.Arrow_Function_Expr:
		_bind_arrow_function(b, e, parent_id)
	case ^ast.Class_Node:
		_bind_class(b, e, parent_id, false)
	case ^ast.Template_Literal:
		_bind_template_literal(b, e, parent_id)
	case ^ast.Tagged_Template_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.tag, e.id)
			_bind_type_arg_instantiation(b, e.type_arguments, e.id)
			_bind_template_literal(b, e.quasi, e.id)
		}
	case ^ast.Computed_Member_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.object, e.id)
			_bind_expr(b, e.expression, e.id)
			_set_node_flow(b, e.id, b.fb.current_flow)
		}
	case ^ast.Static_Member_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.object, e.id)
			_record_node(b, e.property.id, &e.property, e.id)
			_set_node_flow(b, e.id, b.fb.current_flow)
		}
	case ^ast.Private_Field_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.object, e.id)
			if e.field != nil {
				_record_node(b, e.field.id, e.field, e.id)
				if b.class_sym == SYMBOL_ID_NONE && !b.is_declaration_file {
					_emit_binder_error(b, diag.DIAG_S_PRIVATE_NOT_IN_CLASS, e.field.span, "private_not_in_class", e.field.name)
				}
			}
			_set_node_flow(b, e.id, b.fb.current_flow)
		}
	case ^ast.Call_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.callee, e.id)
			_bind_type_arg_instantiation(b, e.type_arguments, e.id)
			_bind_arguments(b, e.arguments, e.id)
			_set_node_flow(b, e.id, b.fb.current_flow)
			if !b.is_declaration_file && is_array_mutation_call(e) {
				b.fb.current_flow = flow_create_mutation(&b.fb, {.Array_Mutation}, b.fb.current_flow, e.id)
			}
		}
	case ^ast.New_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.callee, e.id)
			_bind_type_arg_instantiation(b, e.type_arguments, e.id)
			_bind_arguments(b, e.arguments, e.id)
			_set_node_flow(b, e.id, b.fb.current_flow)
		}
	case ^ast.Update_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_check_simple_assign_target_strict_eval(b, e.argument)
			_bind_simple_assign_target(b, e.argument, e.id)
			_set_node_flow(b, e.id, b.fb.current_flow)
			if !b.is_declaration_file && is_narrowable_simple_target(e.argument) {
				b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, e.id)
			}
		}
	case ^ast.Unary_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.argument, e.id)
			if !b.is_declaration_file && e.op == .Delete {
				if sm, is_sm := e.argument.(^ast.Static_Member_Expr); is_sm && sm != nil && is_narrowable_reference(sm) {
					b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, sm.id)
				} else if cm, is_cm := e.argument.(^ast.Computed_Member_Expr); is_cm && cm != nil && is_narrowable_reference(cm) {
					b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, cm.id)
				}
			}
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.left, e.id)
			_bind_expr(b, e.right, e.id)
		}
	case ^ast.Private_In_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			if e.left != nil {
				_record_node(b, e.left.id, e.left, e.id)
				if b.class_sym == SYMBOL_ID_NONE && !b.is_declaration_file {
					_emit_binder_error(b, diag.DIAG_S_PRIVATE_NOT_IN_CLASS, e.left.span, "private_not_in_class", e.left.name)
				}
			}
			_bind_expr(b, e.right, e.id)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			if b.is_declaration_file {
				_bind_expr(b, e.left, e.id)
				_bind_expr(b, e.right, e.id)
			} else {
				post_label := flow_create_branch_label(&b.fb)
				save_flow := b.fb.current_flow
				save_effects := b.fb.has_flow_effects
				b.fb.has_flow_effects = false
				_bind_logical_expr_branches(b, e, post_label, post_label)
				if b.fb.has_flow_effects {
					b.fb.current_flow = flow_finish_label(&b.fb, post_label)
				} else {
					b.fb.current_flow = save_flow
				}
				b.fb.has_flow_effects = b.fb.has_flow_effects || save_effects
			}
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			if b.is_declaration_file {
				_bind_expr(b, e.test, e.id)
				_bind_expr(b, e.consequent, e.id)
				_bind_expr(b, e.alternate, e.id)
			} else {
				true_label := flow_create_branch_label(&b.fb)
				false_label := flow_create_branch_label(&b.fb)
				post_label := flow_create_branch_label(&b.fb)
				save_flow := b.fb.current_flow
				save_effects := b.fb.has_flow_effects
				b.fb.has_flow_effects = false

				_bind_condition(b, e.test, e.id, true_label, false_label)
				b.fb.current_flow = flow_finish_label(&b.fb, true_label)
				_bind_expr(b, e.consequent, e.id)
				flow_add_antecedent(&b.fb, post_label, b.fb.current_flow)

				b.fb.current_flow = flow_finish_label(&b.fb, false_label)
				_bind_expr(b, e.alternate, e.id)
				flow_add_antecedent(&b.fb, post_label, b.fb.current_flow)

				if b.fb.has_flow_effects {
					b.fb.current_flow = flow_finish_label(&b.fb, post_label)
				} else {
					b.fb.current_flow = save_flow
				}
				b.fb.has_flow_effects = b.fb.has_flow_effects || save_effects
			}
		}
	case ^ast.Assignment_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_check_assign_target_strict_eval(b, e.left)
			if b.is_declaration_file {
				_bind_assign_target(b, e.left, e.id)
				_bind_expr(b, e.right, e.id)
			} else if syntax.assignment_op_is_logical(e.op) {
				post_label := flow_create_branch_label(&b.fb)
				save_flow := b.fb.current_flow
				save_effects := b.fb.has_flow_effects
				b.fb.has_flow_effects = false
				_bind_logical_assign_branches(b, e, post_label, post_label)
				if b.fb.has_flow_effects {
					b.fb.current_flow = flow_finish_label(&b.fb, post_label)
				} else {
					b.fb.current_flow = save_flow
				}
				b.fb.has_flow_effects = b.fb.has_flow_effects || save_effects
			} else {
				_set_node_flow(b, e.id, b.fb.current_flow)
				_bind_assign_target(b, e.left, e.id)
				_bind_expr(b, e.right, e.id)
				_bind_assign_target_flow(b, e.left)
				if is_array_mutation_assign(e) {
					b.fb.current_flow = flow_create_mutation(&b.fb, {.Array_Mutation}, b.fb.current_flow, e.id)
				}
			}
		}
	case ^ast.Sequence_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			for sub in e.expressions {
				_bind_expr(b, sub, e.id)
				_maybe_bind_call_flow(b, sub)
			}
		}
	case ^ast.Await_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.argument, e.id)
			_set_node_flow(b, e.id, b.fb.current_flow)
		}
	case ^ast.Chain_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_chain_elem(b, e.expression, e.id)
		}
	case ^ast.Paren_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.expression, e.id)
		}
	case ^ast.Yield_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.argument, e.id)
			_set_node_flow(b, e.id, b.fb.current_flow)
		}
	case ^ast.Import_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.source, e.id)
			_bind_expr(b, e.options, e.id)
		}
	case ^ast.V8_Intrinsic_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			if e.name != nil {
				_record_node(b, e.name.id, e.name, e.id)
			}
			_bind_arguments(b, e.arguments, e.id)
		}
	case ^ast.Ts_As_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.expression, e.id)
			// Handles `expr as const` cleanly without emitting bogus errors.
			_bind_ts_type(b, e.type_annotation, e.id)
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.expression, e.id)
			_bind_ts_type(b, e.type_annotation, e.id)
		}
	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			// Handles `<const>expr` cleanly without emitting bogus errors.
			_bind_ts_type(b, e.type_annotation, e.id)
			_bind_expr(b, e.expression, e.id)
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.expression, e.id)
		}
	case ^ast.Ts_Instantiation_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.expression, e.id)
			_bind_type_arg_instantiation(b, e.type_arguments, e.id)
		}
	}
}

@(private = "file")
_bind_template_literal :: proc(b: ^File_Binder, tl: ^ast.Template_Literal, parent_id: syntax.Node_Id) {
	if tl == nil {
		return
	}
	_record_node(b, tl.id, tl, parent_id)
	for &q in tl.quasis {
		_record_node(b, q.id, &q, tl.id)
	}
	for ex in tl.expressions {
		_bind_expr(b, ex, tl.id)
	}
}

@(private = "file")
_bind_arguments :: proc(b: ^File_Binder, args: []ast.Argument, parent_id: syntax.Node_Id) {
	for arg in args {
		if a, is_spread := arg.(^ast.Spread_Element); is_spread {
			if a != nil {
				_record_node(b, a.id, a, parent_id)
				_bind_expr(b, a.argument, a.id)
			}
		} else if a, is_expr := ast.argument_as_expr(arg); is_expr {
			_bind_expr(b, a, parent_id)
		}
	}
}

@(private = "file")
_bind_chain_elem :: proc(b: ^File_Binder, elem: ast.Chain_Elem, parent_id: syntax.Node_Id) {
	switch c in elem {
	case ^ast.Call_Expr:
		_bind_expr(b, c, parent_id)
	case ^ast.Ts_Non_Null_Expr:
		_bind_expr(b, c, parent_id)
	case ^ast.Computed_Member_Expr:
		_bind_expr(b, c, parent_id)
	case ^ast.Static_Member_Expr:
		_bind_expr(b, c, parent_id)
	case ^ast.Private_Field_Expr:
		_bind_expr(b, c, parent_id)
	}
}

@(private = "file")
_bind_assign_target :: proc(b: ^File_Binder, target: ast.Assign_Target, parent_id: syntax.Node_Id) {
	if target == nil {
		return
	}
	switch t in target {
	case ^ast.Invalid_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Ident_Ref:
		_bind_expr(b, t, parent_id)
	case ^ast.Computed_Member_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Static_Member_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Private_Field_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Ts_As_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Ts_Satisfies_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Ts_Non_Null_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Ts_Type_Assertion:
		_bind_expr(b, t, parent_id)
	case ^ast.Array_Assign_Target:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			for elem in t.elements {
				switch el in elem {
				case ^ast.Elision:
					if el != nil {
						_record_node(b, el.id, el, t.id)
					}
				case ^ast.Assign_Target_With_Default:
					if el != nil {
						_record_node(b, el.id, el, t.id)
						// JS/TS evaluation order: default initializer runs before destructuring into target.
						_bind_expr(b, el.init, el.id)
						_bind_assign_target(b, el.binding, el.id)
					}
				case ast.Assign_Target:
					_bind_assign_target(b, el, t.id)
				}
			}
			if t.rest != nil {
				_record_node(b, t.rest.id, t.rest, t.id)
				_bind_assign_target(b, t.rest.target, t.rest.id)
			}
		}
	case ^ast.Object_Assign_Target:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			for prop in t.properties {
				switch pr in prop {
				case ^ast.Assign_Target_Property_Ident:
					if pr != nil {
						_record_node(b, pr.id, pr, t.id)
						_bind_expr(b, pr.init, pr.id)
						_bind_expr(b, pr.binding, pr.id)
					}
				case ^ast.Assign_Target_Property_Property:
					if pr != nil {
						_record_node(b, pr.id, pr, t.id)
						_bind_property_key(b, pr.name, pr.id, pr.computed)
						switch mb in pr.binding {
						case ^ast.Assign_Target_With_Default:
							if mb != nil {
								_record_node(b, mb.id, mb, pr.id)
								_bind_expr(b, mb.init, mb.id)
								_bind_assign_target(b, mb.binding, mb.id)
							}
						case ast.Assign_Target:
							_bind_assign_target(b, mb, pr.id)
						}
					}
				}
			}
			if t.rest != nil {
				_record_node(b, t.rest.id, t.rest, t.id)
				_bind_assign_target(b, t.rest.target, t.rest.id)
			}
		}
	}
}

@(private = "file")
_bind_simple_assign_target :: proc(b: ^File_Binder, target: ast.Simple_Assign_Target, parent_id: syntax.Node_Id) {
	if target == nil {
		return
	}
	switch t in target {
	case ^ast.Invalid_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Ident_Ref:
		_bind_expr(b, t, parent_id)
	case ^ast.Computed_Member_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Static_Member_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Private_Field_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Ts_As_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Ts_Satisfies_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Ts_Non_Null_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Ts_Type_Assertion:
		_bind_expr(b, t, parent_id)
	}
}

@(private = "file")
_bind_assign_target_flow :: proc "contextless" (b: ^File_Binder, target: ast.Assign_Target) {
	if b.is_declaration_file || target == nil {
		return
	}
	switch t in target {
	case ^ast.Invalid_Expr, ^ast.Ts_As_Expr, ^ast.Ts_Satisfies_Expr, ^ast.Ts_Type_Assertion:
	case ^ast.Ident_Ref:
		if t != nil {
			b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, t.id)
		}
	case ^ast.Static_Member_Expr:
		if t != nil && is_narrowable_reference(t) {
			b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, t.id)
		}
	case ^ast.Computed_Member_Expr:
		if t != nil && is_narrowable_reference(t) {
			b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, t.id)
		}
	case ^ast.Private_Field_Expr:
		if t != nil && is_narrowable_reference(t) {
			b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, t.id)
		}
	case ^ast.Ts_Non_Null_Expr:
		if t != nil && is_narrowable_reference(t) {
			b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, t.id)
		}
	case ^ast.Array_Assign_Target:
		if t != nil {
			for elem in t.elements {
				switch el in elem {
				case ^ast.Elision:
				case ^ast.Assign_Target_With_Default:
					if el != nil {
						_bind_assign_target_flow(b, el.binding)
					}
				case ast.Assign_Target:
					_bind_assign_target_flow(b, el)
				}
			}
			if t.rest != nil {
				_bind_assign_target_flow(b, t.rest.target)
			}
		}
	case ^ast.Object_Assign_Target:
		if t != nil {
			for prop in t.properties {
				switch pr in prop {
				case ^ast.Assign_Target_Property_Ident:
					if pr != nil && pr.binding != nil {
						b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, pr.binding.id)
					}
				case ^ast.Assign_Target_Property_Property:
					if pr != nil {
						switch mb in pr.binding {
						case ^ast.Assign_Target_With_Default:
							if mb != nil {
								_bind_assign_target_flow(b, mb.binding)
							}
						case ast.Assign_Target:
							_bind_assign_target_flow(b, mb)
						}
					}
				}
			}
			if t.rest != nil {
				_bind_assign_target_flow(b, t.rest.target)
			}
		}
	}
}

@(private = "file", require_results)
_assign_target_as_expr :: proc "contextless" (target: ast.Assign_Target) -> ast.Expr {
	#partial switch t in target {
	case ^ast.Ident_Ref:
		return t
	case ^ast.Computed_Member_Expr:
		return t
	case ^ast.Static_Member_Expr:
		return t
	case ^ast.Private_Field_Expr:
		return t
	case ^ast.Ts_As_Expr:
		return t
	case ^ast.Ts_Satisfies_Expr:
		return t
	case ^ast.Ts_Non_Null_Expr:
		return t
	case ^ast.Ts_Type_Assertion:
		return t
	}
	return nil
}

// =============================================================================
// TypeScript Types & Signatures
// =============================================================================

@(private = "file")
_bind_type_annotation :: #force_inline proc(b: ^File_Binder, ta: ast.Ts_Type, parent_id: syntax.Node_Id) {
	if ta == nil {
		return
	}
	_bind_ts_type(b, ta, parent_id)
}

@(private = "file")
_bind_type_param_decl :: proc(
	b: ^File_Binder,
	tpd: ^ast.Ts_Type_Parameter_Declaration,
	parent_id: syntax.Node_Id,
	scope_container: syntax.Node_Id,
) {
	if tpd == nil {
		return
	}
	_record_node(b, tpd.id, tpd, parent_id)
	tbl := _ensure_locals(b, scope_container)
	for &tp, i in tpd.params {
		_record_node(b, tp.id, &tp, tpd.id)
		if tp.name != nil {
			_record_node(b, tp.name.id, tp.name, tp.id)
			if !b.is_declaration_file {
				for j in 0 ..< i {
					prev_tp := &tpd.params[j]
					if prev_tp.name != nil && prev_tp.name.name == tp.name.name {
						_emit_binder_error(b, diag.DIAG_T_DUPLICATE_IDENTIFIER, tp.name.span, "duplicate_identifier", tp.name.name)
						break
					}
				}
			}
			atom := _intern_copy(b, tp.name.name)
			sym_id := _declare_in_table(b, tbl, SYMBOL_ID_NONE, atom, {.Type_Parameter}, SYMBOL_EXCLUDES_TYPE_PARAMETER, tp.id, false)
			_set_node_symbol(b, tp.id, sym_id)
			_set_node_symbol(b, tp.name.id, sym_id)
		}
		_bind_ts_type(b, tp.constraint, tp.id)
		_bind_ts_type(b, tp.default_type, tp.id)
	}
}

@(private = "file")
_bind_type_arg_instantiation :: proc(b: ^File_Binder, inst: ^ast.Ts_Type_Parameter_Instantiation, parent_id: syntax.Node_Id) {
	if inst == nil {
		return
	}
	_record_node(b, inst.id, inst, parent_id)
	for t in inst.params {
		_bind_ts_type(b, t, inst.id)
	}
}

@(private = "file")
_bind_ts_signature :: proc(b: ^File_Binder, sig: ast.Ts_Signature, parent_id: syntax.Node_Id, owner_sym: Symbol_Id) {
	if sig == nil {
		return
	}
	switch s in sig {
	case ^ast.Ts_Property_Signature:
		if s == nil {
			return
		}
		_record_node(b, s.id, s, parent_id)
		skey := ast.ts_property_signature_key(s)
		if priv, is_priv := skey.(^ast.Private_Ident); is_priv && priv != nil && !b.is_declaration_file {
			_emit_binder_error(b, diag.DIAG_S_PRIVATE_NOT_IN_CLASS, priv.span, "private_not_in_class", priv.name)
		}
		_bind_property_key(b, skey, s.id, s.computed)
		if owner_sym != SYMBOL_ID_NONE {
			if name_atom, has_name := _property_key_atom(b, skey, s.computed); has_name {
				flags := Check_Symbol_Flags{.Property}
				if s.optional {
					flags += {.Optional}
				}
				if s.readonly {
					flags += {.Readonly}
				}
				mem_tbl := _ensure_members(b, owner_sym)
				sym_id := _declare_in_table(b, mem_tbl, owner_sym, name_atom, flags, SYMBOL_EXCLUDES_PROPERTY, s.id, true, false, .Type_Body, parent_id)
				_set_node_symbol(b, s.id, sym_id)
			}
		}
		_bind_type_annotation(b, s.type_annotation, s.id)

	case ^ast.Ts_Method_Signature:
		if s == nil {
			return
		}
		save_scope := _push_scope(b, s.id)
		_record_node(b, s.id, s, parent_id)
		if priv, is_priv := s.key.(^ast.Private_Ident); is_priv && priv != nil && !b.is_declaration_file {
			_emit_binder_error(b, diag.DIAG_S_PRIVATE_NOT_IN_CLASS, priv.span, "private_not_in_class", priv.name)
		}
		_bind_property_key(b, s.key, s.id, s.computed)
		if owner_sym != SYMBOL_ID_NONE {
			if name_atom, has_name := _property_key_atom(b, s.key, s.computed); has_name {
				flags: Check_Symbol_Flags
				excludes: Check_Symbol_Flags
				switch s.kind {
				case .Method:
					flags = {.Method}
					excludes = SYMBOL_EXCLUDES_METHOD
				case .Get:
					flags = {.Get_Accessor}
					excludes = SYMBOL_EXCLUDES_GET_ACCESSOR
				case .Set:
					flags = {.Set_Accessor}
					excludes = SYMBOL_EXCLUDES_SET_ACCESSOR
				}
				if s.optional {
					flags += {.Optional}
				}
				mem_tbl := _ensure_members(b, owner_sym)
				sym_id := _declare_in_table(b, mem_tbl, owner_sym, name_atom, flags, excludes, s.id, true, false, .Type_Body, parent_id)
				_set_node_symbol(b, s.id, sym_id)
			}
		}
		_bind_type_param_decl(b, s.type_parameters, s.id, s.id)
		_bind_this_param(b, s.this_param, s.id)
		_bind_formal_params(b, s.params, s.id, s.id, false, false, false)
		_bind_type_annotation(b, s.return_type, s.id)
		b.current_scope = save_scope

	case ^ast.Ts_Call_Signature_Declaration:
		if s == nil {
			return
		}
		save_scope := _push_scope(b, s.id)
		_record_node(b, s.id, s, parent_id)
		_bind_type_param_decl(b, s.type_parameters, s.id, s.id)
		_bind_this_param(b, s.this_param, s.id)
		_bind_formal_params(b, s.params, s.id, s.id, false, false, false)
		_bind_type_annotation(b, s.return_type, s.id)
		b.current_scope = save_scope

	case ^ast.Ts_Construct_Signature_Declaration:
		if s == nil {
			return
		}
		save_scope := _push_scope(b, s.id)
		_record_node(b, s.id, s, parent_id)
		_bind_type_param_decl(b, s.type_parameters, s.id, s.id)
		_bind_formal_params(b, s.params, s.id, s.id, false, false, false)
		_bind_type_annotation(b, s.return_type, s.id)
		b.current_scope = save_scope

	case ^ast.Ts_Index_Signature:
		_bind_ts_index_signature(b, s, parent_id)
	}
}

@(private = "file")
_bind_ts_index_signature :: proc(b: ^File_Binder, s: ^ast.Ts_Index_Signature, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	for p in s.parameters {
		if p == nil {
			continue
		}
		_record_node(b, p.id, p, s.id)
		_bind_type_annotation(b, p.type_annotation, p.id)
	}
	_bind_type_annotation(b, s.type_annotation, s.id)
}

@(private = "file")
_bind_ts_type :: proc(b: ^File_Binder, ty: ast.Ts_Type, parent_id: syntax.Node_Id) {
	if ty == nil {
		return
	}
	switch t in ty {
	case ^ast.Invalid_Ts_Type:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Any_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_BigInt_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Boolean_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Intrinsic_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Never_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Null_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Number_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Object_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_String_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Symbol_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_This_Type:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Undefined_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Unknown_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Void_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Jsdoc_Unknown_Type:
		if t != nil { _record_node(b, t.id, t, parent_id) }

	case ^ast.Ts_Array_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			_bind_ts_type(b, t.element_type, t.id)
		}
	case ^ast.Ts_Conditional_Type:
		if t != nil {
			save_scope := _push_scope(b, t.id)
			_record_node(b, t.id, t, parent_id)
			_bind_ts_type(b, t.check_type, t.id)
			save_cond := b.conditional_node
			b.conditional_node = t.id
			_bind_ts_type(b, t.extends_type, t.id)
			b.conditional_node = save_cond
			_bind_ts_type(b, t.true_type, t.id)
			_bind_ts_type(b, t.false_type, t.id)
			b.current_scope = save_scope
		}
	case ^ast.Ts_Constructor_Type:
		if t != nil {
			save_scope := _push_scope(b, t.id)
			_record_node(b, t.id, t, parent_id)
			_bind_type_param_decl(b, t.type_parameters, t.id, t.id)
			_bind_formal_params(b, t.params, t.id, t.id, false, false, false)
			_bind_type_annotation(b, t.return_type, t.id)
			b.current_scope = save_scope
		}
	case ^ast.Ts_Function_Type:
		if t != nil {
			save_scope := _push_scope(b, t.id)
			_record_node(b, t.id, t, parent_id)
			_bind_type_param_decl(b, t.type_parameters, t.id, t.id)
			_bind_this_param(b, t.this_param, t.id)
			_bind_formal_params(b, t.params, t.id, t.id, false, false, false)
			_bind_type_annotation(b, t.return_type, t.id)
			b.current_scope = save_scope
		}
	case ^ast.Ts_Import_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			if t.source != nil {
				_record_node(b, t.source.id, t.source, t.id)
			}
			if t.options != nil {
				_bind_expr(b, t.options, t.id)
			}
			_bind_import_type_qualifier(b, t.qualifier, t.id)
			_bind_type_arg_instantiation(b, t.type_arguments, t.id)
		}
	case ^ast.Ts_Indexed_Access_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			_bind_ts_type(b, t.object_type, t.id)
			_bind_ts_type(b, t.index_type, t.id)
		}
	case ^ast.Ts_Infer_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			if t.type_parameter != nil {
				tp := t.type_parameter
				_record_node(b, tp.id, tp, t.id)
				if tp.name != nil {
					_record_node(b, tp.name.id, tp.name, tp.id)
					if b.conditional_node != syntax.NODE_ID_NONE {
						tbl := _ensure_locals(b, b.conditional_node)
						atom := _intern_copy(b, tp.name.name)
						sym_id := _declare_in_table(b, tbl, SYMBOL_ID_NONE, atom, {.Type_Parameter}, SYMBOL_EXCLUDES_TYPE_PARAMETER, tp.id, false)
						_set_node_symbol(b, tp.id, sym_id)
						_set_node_symbol(b, tp.name.id, sym_id)
					}
				}
				_bind_ts_type(b, tp.constraint, tp.id)
				_bind_ts_type(b, tp.default_type, tp.id)
			}
		}
	case ^ast.Ts_Intersection_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			for sub in t.types {
				_bind_ts_type(b, sub, t.id)
			}
		}
	case ^ast.Ts_Literal_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			switch lit in t.literal {
			case ^ast.Boolean_Literal:
				_bind_expr(b, lit, t.id)
			case ^ast.Numeric_Literal:
				_bind_expr(b, lit, t.id)
			case ^ast.BigInt_Literal:
				_bind_expr(b, lit, t.id)
			case ^ast.String_Literal:
				_bind_expr(b, lit, t.id)
			case ^ast.Template_Literal:
				_bind_template_literal(b, lit, t.id)
			case ^ast.Unary_Expr:
				_bind_expr(b, lit, t.id)
			}
		}
	case ^ast.Ts_Mapped_Type:
		if t != nil {
			save_scope := _push_scope(b, t.id)
			_record_node(b, t.id, t, parent_id)
			if t.type_parameter != nil {
				tp := t.type_parameter
				_record_node(b, tp.id, tp, t.id)
				if tp.name != nil {
					_record_node(b, tp.name.id, tp.name, tp.id)
					tbl := _ensure_locals(b, t.id)
					atom := _intern_copy(b, tp.name.name)
					sym_id := _declare_in_table(b, tbl, SYMBOL_ID_NONE, atom, {.Type_Parameter}, SYMBOL_EXCLUDES_TYPE_PARAMETER, tp.id, false)
					_set_node_symbol(b, tp.id, sym_id)
					_set_node_symbol(b, tp.name.id, sym_id)
				}
				_bind_ts_type(b, tp.constraint, tp.id)
				_bind_ts_type(b, tp.default_type, tp.id)
			}
			_bind_ts_type(b, t.name_type, t.id)
			_bind_ts_type(b, t.type_annotation, t.id)
			b.current_scope = save_scope
		}
	case ^ast.Ts_Named_Tuple_Member:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			if t.label != nil {
				_record_node(b, t.label.id, t.label, t.id)
			}
			_bind_ts_tuple_elem(b, t.element_type, t.id)
		}
	case ^ast.Ts_Parenthesized_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			_bind_ts_type(b, t.type_annotation, t.id)
		}
	case ^ast.Ts_Template_Literal_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			for &q in t.quasis {
				_record_node(b, q.id, &q, t.id)
			}
			for sub in t.types {
				_bind_ts_type(b, sub, t.id)
			}
		}
	case ^ast.Ts_Tuple_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			for elem in t.element_types {
				_bind_ts_tuple_elem(b, elem, t.id)
			}
		}
	case ^ast.Ts_Type_Literal:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			tl_sym := _new_symbol(b, str.ATOM_EMPTY, {.Type_Literal}, SYMBOL_ID_NONE, Node_Ref{file = b.file_id, node = t.id}, false)
			_set_node_symbol(b, t.id, tl_sym)
			computed_count := 0
			check_computed := !b.is_declaration_file
			for m in t.members {
				if check_computed {
					#partial switch ms in m {
					case ^ast.Ts_Property_Signature:
						if ms != nil && ms.computed {
							computed_count += 1
						}
					case ^ast.Ts_Method_Signature:
						if ms != nil && ms.computed {
							computed_count += 1
						}
					}
				}
				_bind_ts_signature(b, m, t.id, tl_sym)
			}
			if intrinsics.unlikely(computed_count >= 2) {
				_check_sig_list_computed_symbol_dups(b, t.members)
			}
		}
	case ^ast.Ts_Type_Operator:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			_bind_ts_type(b, t.type_annotation, t.id)
		}
	case ^ast.Ts_Type_Predicate:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			if !b.is_declaration_file && !_is_valid_type_predicate_position(b, parent_id, t) {
				_emit_binder_error(b, diag.DIAG_T_TYPE_PREDICATE_POSITION, t.span, "type_predicate_position")
			}
			switch pn in t.parameter_name {
			case ^ast.Ident_Name:
				if pn != nil {
					_record_node(b, pn.id, pn, t.id)
				}
			case ^ast.Ts_This_Type:
				if pn != nil {
					_record_node(b, pn.id, pn, t.id)
				}
			}
			_bind_type_annotation(b, t.type_annotation, t.id)
		}
	case ^ast.Ts_Type_Query:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			save_tq := b.in_type_query
			b.in_type_query = true
			switch en in t.expr_name {
			case ^ast.Ident_Ref:
				if en != nil {
					_record_node(b, en.id, en, t.id)
					_set_node_flow(b, en.id, b.fb.current_flow)
				}
			case ^ast.Ts_Qualified_Name:
				_bind_ts_qualified_name(b, en, t.id)
			case ^ast.This_Expr:
				if en != nil {
					_record_node(b, en.id, en, t.id)
					_set_node_flow(b, en.id, b.fb.current_flow)
				}
			case ^ast.Ts_Import_Type:
				_bind_ts_type(b, en, t.id)
			}
			b.in_type_query = save_tq
			_bind_type_arg_instantiation(b, t.type_arguments, t.id)
		}
	case ^ast.Ts_Type_Reference:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			_bind_ts_type_name(b, ast.ts_type_ref_name(t), t.id)
			_bind_type_arg_instantiation(b, t.type_arguments, t.id)
		}
	case ^ast.Ts_Union_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			for sub in t.types {
				_bind_ts_type(b, sub, t.id)
			}
		}
	case ^ast.Jsdoc_Nullable_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			_bind_ts_type(b, t.type_annotation, t.id)
		}
	case ^ast.Jsdoc_Non_Nullable_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			_bind_ts_type(b, t.type_annotation, t.id)
		}
	}
}

@(private = "file")
_bind_ts_tuple_elem :: proc(b: ^File_Binder, elem: ast.Ts_Tuple_Elem, parent_id: syntax.Node_Id) {
	if e, is_opt := elem.(^ast.Ts_Optional_Type); is_opt {
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_ts_type(b, e.type_annotation, e.id)
		}
		return
	}
	if e, is_rest := elem.(^ast.Ts_Rest_Type); is_rest {
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_ts_type(b, e.type_annotation, e.id)
		}
		return
	}
	if ty, ok := ast.ts_tuple_elem_as_type(elem); ok {
		_bind_ts_type(b, ty, parent_id)
	}
}

@(private = "file")
_bind_ts_type_name :: proc "contextless" (b: ^File_Binder, tn: ast.Ts_Type_Name, parent_id: syntax.Node_Id) {
	switch n in tn {
	case ^ast.Ident_Ref:
		if n != nil {
			_record_node(b, n.id, n, parent_id)
			if b.in_type_query {
				_set_node_flow(b, n.id, b.fb.current_flow)
			}
		}
	case ^ast.Ts_Qualified_Name:
		_bind_ts_qualified_name(b, n, parent_id)
	case ^ast.This_Expr:
		if n != nil {
			_record_node(b, n.id, n, parent_id)
			if b.in_type_query {
				_set_node_flow(b, n.id, b.fb.current_flow)
			}
		}
	}
}

@(private = "file")
_bind_ts_qualified_name :: proc "contextless" (b: ^File_Binder, qn: ^ast.Ts_Qualified_Name, parent_id: syntax.Node_Id) {
	if qn == nil {
		return
	}
	_record_node(b, qn.id, qn, parent_id)
	if b.in_type_query {
		_set_node_flow(b, qn.id, b.fb.current_flow)
	}
	_bind_ts_type_name(b, qn.left, qn.id)
	if qn.right != nil {
		_record_node(b, qn.right.id, qn.right, qn.id)
	}
}

@(private = "file")
_bind_import_type_qualifier :: proc "contextless" (b: ^File_Binder, q: ast.Ts_Import_Type_Qualifier, parent_id: syntax.Node_Id) {
	switch v in q {
	case ^ast.Ident_Name:
		if v != nil {
			_record_node(b, v.id, v, parent_id)
		}
	case ^ast.Ts_Import_Type_Qualified_Name:
		if v != nil {
			_record_node(b, v.id, v, parent_id)
			_bind_import_type_qualifier(b, v.left, v.id)
			if v.right != nil {
				_record_node(b, v.right.id, v.right, v.id)
			}
		}
	}
}

// =============================================================================
// Property Keys & Class Modifier Helpers
// =============================================================================

@(private = "file")
_bind_property_key :: proc(b: ^File_Binder, key: ast.Property_Key, parent_id: syntax.Node_Id, computed: bool) {
	_ = computed
	if k, is_id := key.(^ast.Ident_Name); is_id {
		if k != nil {
			_record_node(b, k.id, k, parent_id)
		}
		return
	}
	if k, is_priv := key.(^ast.Private_Ident); is_priv {
		if k != nil {
			_record_node(b, k.id, k, parent_id)
		}
		return
	}
	if expr, ok := ast.property_key_as_expr(key); ok {
		_bind_expr(b, expr, parent_id)
	}
}

@(private = "file", require_results)
_property_key_atom :: proc(b: ^File_Binder, key: ast.Property_Key, computed: bool) -> (str.Atom, bool) {
	if k, is_id := key.(^ast.Ident_Name); is_id {
		if k != nil && !computed {
			return _intern_copy(b, k.name), true
		}
		return str.ATOM_EMPTY, false
	}
	if k, is_priv := key.(^ast.Private_Ident); is_priv {
		if k != nil && !computed {
			return _intern_private(b, k.name), true
		}
		return str.ATOM_EMPTY, false
	}
	if expr, ok := ast.property_key_as_expr(key); ok {
		unwrapped := ast.expr_without_parens(expr)
		#partial switch e in unwrapped {
		case ^ast.String_Literal:
			if e != nil {
				return _intern_copy(b, string(e.value)), true
			}
		case ^ast.Numeric_Literal:
			if e != nil {
				return _intern_numeric_key(b, e), true
			}
		case ^ast.Template_Literal:
			if e != nil && len(e.expressions) == 0 && len(e.quasis) == 1 {
				return _intern_copy(b, string(e.quasis[0].cooked)), true
			}
		}
	}
	return str.ATOM_EMPTY, false
}

@(private = "file", require_results)
_accessibility_to_flag :: proc "contextless" (acc: ast.Ts_Accessibility) -> Check_Symbol_Flags {
	switch acc {
	case .None:
		return {}
	case .Public:
		return {.Public}
	case .Protected:
		return {.Protected}
	case .Private:
		return {.Private}
	}
	return {}
}

@(private = "file", require_results)
_class_member_flags :: proc "contextless" (cmf: ast.Class_Member_Flags, acc: ast.Ts_Accessibility) -> Check_Symbol_Flags {
	f := _accessibility_to_flag(acc)
	if .Static in cmf {
		f += {.Static}
	}
	if .Optional in cmf {
		f += {.Optional}
	}
	if .Readonly in cmf {
		f += {.Readonly}
	}
	if .Abstract in cmf {
		f += {.Abstract}
	}
	if .Declare in cmf {
		f += {.Ambient}
	}
	return f
}

// =============================================================================
// Early-Error, Strict-Mode, Jump-Target, Overload & Duplicate Helpers
// =============================================================================

@(private = "file", cold)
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

@(private = "file", require_results)
_directives_have_use_strict :: proc "contextless" (directives: []^ast.Directive) -> bool {
	for d in directives {
		if d != nil && d.directive == "use strict" {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_ts_module_block_node :: proc "contextless" (node: ast.Ast_Node) -> bool {
	_, ok := node.(^ast.Ts_Module_Block)
	return ok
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
		if ref.file != b.file_id || ref.node == syntax.NODE_ID_NONE || int(ref.node) >= len(b.parents) {
			continue
		}
		cur := b.parents[ref.node]
		for steps := 0; steps < 64 && cur != syntax.NODE_ID_NONE && int(cur) < len(b.nodes); steps += 1 {
			if cur == container_node_id {
				return true
			}
			#partial switch _ in b.nodes[cur] {
			case ^ast.Ts_Module_Declaration, ^ast.Program, ^ast.Class_Node, ^ast.Function_Node, ^ast.Arrow_Function_Expr:
				break
			}
			if int(cur) >= len(b.parents) {
				break
			}
			cur = b.parents[cur]
		}
	}
	return false
}

@(private = "file")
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

@(private = "file")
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

@(private = "file")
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

@(private = "file")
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

@(private = "file")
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

@(private = "file")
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

@(private = "file", require_results)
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

@(private = "file", require_results)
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

@(private = "file")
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
@(private = "file", cold)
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
@(private = "file")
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
@(private = "file", cold)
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
			if s != nil && len(s.specifiers) > 0 {
				has_other = true
			}
		case ^ast.Export_From_Declaration:
			if s != nil && len(s.specifiers) > 0 {
				has_other = true
			}
		case ^ast.Export_Declaration, ^ast.Export_Default_Declaration, ^ast.Export_All_Declaration:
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
@(private = "file", cold)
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
@(private = "file")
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
@(private = "file", cold)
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
@(private = "file", cold)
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
@(private = "file", cold, require_results)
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
@(private = "file")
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
@(private = "file")
_register_default_export_sym :: proc(
	b: ^File_Binder,
	exp_tbl: Symbol_Table_Id,
	local_sym: Symbol_Id,
	span: sp.Span,
	is_value_default: bool,
) {
	_ = is_value_default
	if prev_id, has_prev := symbol_table_pool_get(&b.pb.tables, exp_tbl, str.ATOM_DEFAULT); has_prev {
		if prev_id != local_sym && !b.is_declaration_file {
			_emit_binder_error(b, diag.DIAG_S_DUPLICATE_EXPORT, span, "multiple_default_exports", "default")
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
// for top-level symbols in an external module.
@(private = "file")
_check_merged_export_declaration_spaces :: proc(b: ^File_Binder) {
	if b.program == nil || int(b.program.id) >= len(b.node_locals) {
		return
	}
	locals_tbl := b.node_locals[b.program.id]
	if locals_tbl == SYMBOL_TABLE_ID_NONE {
		return
	}
	mod_sym := get_symbol(b.pb, b.module_symbol)
	exp_tbl := mod_sym.exports if mod_sym != nil else SYMBOL_TABLE_ID_NONE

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
			it_exp := symbol_decl_iter(b.pb, exp_sym)
			for ref in symbol_decl_next(&it_exp) {
				if ref.file != b.file_id || int(ref.node) >= len(b.nodes) {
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
@(private = "file", require_results)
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

@(private = "file", cold)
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

@(private = "file", cold)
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
