#+vet explicit-allocators
package binder

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"

// =============================================================================
// Flat Open-Addressed Module Edge Map: (File_Id, specifier str.Atom) -> File_Id
// =============================================================================

@(private = "file")
MODULE_EDGE_EMPTY_KEY :: max(u64)

@(private = "file")
FIB_HASH_64 :: u64(11400714819323198485)

@(private = "package")
Module_Edge_Slot :: struct {
	key: u64, // (u64(from_file) << 32) | u64(spec_atom); MODULE_EDGE_EMPTY_KEY = empty
	val: File_Id,
	_pad: u32,
}
#assert(size_of(Module_Edge_Slot) == 16 && align_of(Module_Edge_Slot) == 8)

Module_Edge_Map :: struct {
	slots:     []Module_Edge_Slot,
	count:     u32,
	mask:      u32,
	shift:     u8,
	allocator: mem.Allocator,
}

@(private = "file", require_results)
_edge_key :: #force_inline proc "contextless" (from_file: File_Id, spec: str.Atom) -> u64 {
	return (u64(from_file) << 32) | u64(spec)
}

@(private = "file", require_results)
_edge_slot :: #force_inline proc "contextless" (key: u64, shift: u8, mask: u32) -> u32 {
	return u32((key * FIB_HASH_64) >> shift) & mask
}

@(private = "file")
_edge_map_init :: proc(m: ^Module_Edge_Map, allocator: mem.Allocator) {
	m^ = Module_Edge_Map{allocator = allocator}
}

@(private = "file", require_results)
_edge_map_grow :: proc(m: ^Module_Edge_Map, new_cap: u32) -> mem.Allocator_Error {
	new_slots, err := make([]Module_Edge_Slot, int(new_cap), m.allocator)
	if err != nil {
		return err
	}
	for i in 0 ..< int(new_cap) {
		new_slots[i].key = MODULE_EDGE_EMPTY_KEY
		new_slots[i].val = FILE_ID_NONE
	}
	log2_cap := u8(intrinsics.count_trailing_zeros(new_cap))
	new_shift := u8(64) - log2_cap
	new_mask := new_cap - 1

	for s in m.slots {
		if s.key == MODULE_EDGE_EMPTY_KEY {
			continue
		}
		idx := _edge_slot(s.key, new_shift, new_mask)
		for new_slots[idx].key != MODULE_EDGE_EMPTY_KEY {
			idx = (idx + 1) & new_mask
		}
		new_slots[idx] = s
	}

	if m.slots != nil {
		delete(m.slots, m.allocator)
	}
	m.slots = new_slots
	m.mask = new_mask
	m.shift = new_shift
	return nil
}

@(private = "file", require_results)
_edge_map_set :: proc(m: ^Module_Edge_Map, from_file: File_Id, spec: str.Atom, to_file: File_Id) -> mem.Allocator_Error {
	if len(m.slots) == 0 {
		if err := _edge_map_grow(m, 32); err != nil {
			return err
		}
	} else if (u64(m.count) + 1) * 10 > u64(len(m.slots)) * 7 {
		new_cap := u32(len(m.slots)) << 1
		if new_cap == 0 {
			return .Out_Of_Memory
		}
		if err := _edge_map_grow(m, new_cap); err != nil {
			return err
		}
	}

	k := _edge_key(from_file, spec)
	idx := _edge_slot(k, m.shift, m.mask)
	for {
		if m.slots[idx].key == MODULE_EDGE_EMPTY_KEY {
			m.slots[idx].key = k
			m.slots[idx].val = to_file
			m.count += 1
			return nil
		}
		if m.slots[idx].key == k {
			m.slots[idx].val = to_file
			return nil
		}
		idx = (idx + 1) & m.mask
	}
}

@(private = "file", require_results)
_edge_map_get :: proc "contextless" (m: ^Module_Edge_Map, from_file: File_Id, spec: str.Atom) -> (File_Id, bool) {
	if len(m.slots) == 0 {
		return FILE_ID_NONE, false
	}
	k := _edge_key(from_file, spec)
	idx := _edge_slot(k, m.shift, m.mask)
	for {
		sk := m.slots[idx].key
		if sk == MODULE_EDGE_EMPTY_KEY {
			return FILE_ID_NONE, false
		}
		if sk == k {
			return m.slots[idx].val, true
		}
		idx = (idx + 1) & m.mask
	}
}

// =============================================================================
// Program_Binder: Multi-File Symbol Store, Cross-File Merging & Alias Linker
// =============================================================================

Program_Binder_Options :: struct {
	reserve_size:            uint,
	commit_size:             uint,
	advise_huge_pages:       bool,
	always_strict:           bool,
	allow_synthetic_default: bool,
	es_module_interop:       bool,
}

Program_Binder :: struct {
	arena:                   arena.Arena,
	heap_alloc:              mem.Allocator,
	interner:                str.Interner,
	tables:                  Symbol_Table_Pool,
	symbols:                 [dynamic]Check_Symbol,    // index 0 = SYMBOL_ID_NONE sentinel
	extra_decls:             [dynamic]Extra_Decl_Node, // index 0 = empty/end sentinel (heap_alloc)
	alias_infos:             [dynamic]Alias_Info,      // index 0 = not-an-alias sentinel (heap_alloc)
	files:                   [dynamic]File_Bind_Result,
	globals:                 Symbol_Table_Id,
	umd_globals:             Symbol_Table_Id, // lazily allocated for `export as namespace Foo`
	ambient_modules:         Symbol_Table_Id, // interned specifier str.Atom -> Symbol_Id
	module_edges:            Module_Edge_Map,
	scratch_fb:              Flow_Builder,
	scratch_scopes:          [dynamic]Lexical_Scope,
	has_scratch_fb:          bool,
	always_strict:           bool,
	allow_synthetic_default: bool,
	es_module_interop:       bool,
	diags:                   ^diag.Diag_Bag,
	linked:                  bool,
	frozen:                  bool,
	has_type_only_aliases:   bool,
}

@(require_results)
program_binder_init :: proc(
	pb: ^Program_Binder,
	diags: ^diag.Diag_Bag = nil,
	allocator: mem.Allocator = context.allocator,
	opts: Program_Binder_Options = {},
) -> mem.Allocator_Error {
	pb^ = {}
	pb.heap_alloc = allocator
	pb.diags = diags
	pb.always_strict = opts.always_strict
	pb.allow_synthetic_default = opts.allow_synthetic_default
	pb.es_module_interop = opts.es_module_interop

	reserve_size := opts.reserve_size if opts.reserve_size > 0 else 1 * mem.Megabyte
	if a_err := arena.init(&pb.arena, arena.Arena_Options{
		mode              = .Growing_VM,
		reserve_size      = reserve_size,
		commit_size       = opts.commit_size,
		advise_huge_pages = opts.advise_huge_pages,
	}); a_err != nil {
		return .Out_Of_Memory
	}

	a_alloc := arena.allocator(&pb.arena)
	intern_cap: u32 = 4096 if reserve_size >= 8 * mem.Megabyte else (1024 if reserve_size >= 256 * mem.Kilobyte else 64)
	if i_err := str.interner_init(&pb.interner, str.Interner_Options{initial_cap = intern_cap}, allocator); i_err != nil {
		arena.destroy(&pb.arena)
		pb^ = {}
		return i_err
	}

	if t_err := symbol_table_pool_init(&pb.tables, a_alloc, 128); t_err != nil {
		str.interner_destroy(&pb.interner)
		arena.destroy(&pb.arena)
		pb^ = {}
		return t_err
	}
	pb.tables.arena_ptr = &pb.arena

	syms, s_err := make([dynamic]Check_Symbol, 1, 256, allocator)
	if s_err != nil {
		str.interner_destroy(&pb.interner)
		arena.destroy(&pb.arena)
		pb^ = {}
		return s_err
	}
	syms[0] = Check_Symbol{
		id                = SYMBOL_ID_NONE,
		name              = str.ATOM_EMPTY,
		value_declaration = NODE_REF_NONE,
		first_decl        = NODE_REF_NONE,
	}
	pb.symbols = syms

	extra_decls, ed_err := make([dynamic]Extra_Decl_Node, 1, 32, allocator)
	if ed_err != nil {
		delete(pb.symbols)
		str.interner_destroy(&pb.interner)
		arena.destroy(&pb.arena)
		pb^ = {}
		return ed_err
	}
	pb.extra_decls = extra_decls

	alias_infos, ai_err := make([dynamic]Alias_Info, 1, 32, allocator)
	if ai_err != nil {
		delete(pb.symbols)
		delete(pb.extra_decls)
		str.interner_destroy(&pb.interner)
		arena.destroy(&pb.arena)
		pb^ = {}
		return ai_err
	}
	alias_infos[0] = Alias_Info{
		file        = FILE_ID_NONE,
		export_name = str.ATOM_NONE,
	}
	pb.alias_infos = alias_infos

	files, f_err := make([dynamic]File_Bind_Result, 0, 16, allocator)
	if f_err != nil {
		delete(pb.symbols)
		delete(pb.extra_decls)
		delete(pb.alias_infos)
		str.interner_destroy(&pb.interner)
		arena.destroy(&pb.arena)
		pb^ = {}
		return f_err
	}
	pb.files = files

	g_tbl, g_err := symbol_table_pool_alloc(&pb.tables)
	if g_err != nil {
		delete(pb.symbols)
		delete(pb.files)
		delete(pb.extra_decls)
		delete(pb.alias_infos)
		str.interner_destroy(&pb.interner)
		arena.destroy(&pb.arena)
		pb^ = {}
		return g_err
	}
	pb.globals = g_tbl

	am_tbl, am_err := symbol_table_pool_alloc(&pb.tables)
	if am_err != nil {
		delete(pb.symbols)
		delete(pb.files)
		delete(pb.extra_decls)
		delete(pb.alias_infos)
		str.interner_destroy(&pb.interner)
		arena.destroy(&pb.arena)
		pb^ = {}
		return am_err
	}
	pb.ambient_modules = am_tbl

	_edge_map_init(&pb.module_edges, a_alloc)
	return nil
}

program_binder_destroy :: proc(pb: ^Program_Binder) {
	if pb == nil {
		return
	}
	if pb.has_scratch_fb {
		flow_builder_destroy(&pb.scratch_fb)
	}
	if pb.scratch_scopes.allocator.procedure != nil {
		delete(pb.scratch_scopes)
	}
	if pb.extra_decls.allocator.procedure != nil {
		delete(pb.extra_decls)
	}
	if pb.alias_infos.allocator.procedure != nil {
		delete(pb.alias_infos)
	}
	if pb.symbols.allocator.procedure != nil {
		delete(pb.symbols)
	}
	if pb.files.allocator.procedure != nil {
		delete(pb.files)
	}
	// Destroy interner before pb.arena since arena-copied string slices live in pb.arena.
	str.interner_destroy(&pb.interner)
	arena.destroy(&pb.arena)
	pb^ = {}
}

// Intern `s`, copying bytes into `pb.arena` ONLY on a miss and registering via `interner_intern_slice`.
// Avoids per-string heap malloc/free and `interner_intern_copy`'s exact-capacity `owned_copies` realloc churn.
@(private = "package", require_results)
_pb_intern_copy :: proc(pb: ^Program_Binder, s: string) -> (str.Atom, mem.Allocator_Error) {
	if len(s) == 0 {
		return str.ATOM_EMPTY, nil
	}
	if atom, ok := str.interner_lookup(&pb.interner, s); ok {
		return atom, nil
	}
	cloned, a_err := arena.alloc_string(&pb.arena, s)
	if a_err != nil {
		return str.ATOM_EMPTY, a_err
	}
	return str.interner_intern_slice(&pb.interner, cloned)
}

// Pre-reserve binder backing pools using bounded heuristics derived from expected program size.
@(require_results)
program_binder_reserve :: proc(
	pb: ^Program_Binder,
	expected_files: int,
	expected_nodes: int,
	expected_edges: int = 0,
) -> mem.Allocator_Error {
	if pb == nil {
		return nil
	}
	if expected_files > 0 {
		target_files := min(expected_files, 1_000_000)
		if target_files > cap(pb.files) {
			if err := non_zero_reserve(&pb.files, target_files); err != nil {
				return err
			}
		}
		if expected_files >= 16 {
			if g_tbl := symbol_table_pool_table(&pb.tables, pb.globals); g_tbl != nil {
				est_globals := 512 if expected_files < 64 else 1024
				if err := symbol_table_reserve(g_tbl, est_globals, arena.allocator(&pb.arena)); err != nil {
					return err
				}
			}
		}
	}
	if expected_nodes > 0 {
		est_syms := clamp(expected_nodes / 4, 256, 2_000_000)
		if est_syms > cap(pb.symbols) {
			if err := non_zero_reserve(&pb.symbols, est_syms); err != nil {
				return err
			}
		}
		est_tables := clamp(expected_nodes / 16, 128, 1_000_000)
		if err := symbol_table_pool_reserve(&pb.tables, est_tables); err != nil {
			return err
		}
	}
	if expected_edges > 0 && len(pb.module_edges.slots) == 0 {
		capped_edges := min(expected_edges, 524_288)
		needed := u32(capped_edges * 2)
		edge_cap := u32(32)
		for edge_cap < needed && edge_cap < 1_048_576 {
			edge_cap <<= 1
		}
		if err := _edge_map_grow(&pb.module_edges, edge_cap); err != nil {
			return err
		}
	}
	return nil
}

// Allocate a new Check_Symbol in pb.symbols (1-based).
@(private = "package", require_results)
_pb_alloc_symbol :: proc(
	pb: ^Program_Binder,
	name: str.Atom,
	flags: Check_Symbol_Flags,
	parent: Symbol_Id,
	decl: Node_Ref,
	is_value_decl: bool = true,
) -> (Symbol_Id, mem.Allocator_Error) {
	val_decl := decl if is_value_decl else NODE_REF_NONE
	n := len(pb.symbols)
	id := Symbol_Id(n)
	sym_val := Check_Symbol{
		id                = id,
		name              = name,
		flags             = flags,
		parent            = parent,
		value_declaration = val_decl,
		first_decl        = decl,
	}
	if intrinsics.likely(n < cap(pb.symbols)) {
		(^runtime.Raw_Dynamic_Array)(&pb.symbols).len = n + 1
		raw_data(pb.symbols)[n] = sym_val
		return id, nil
	}

	_, err := append(&pb.symbols, sym_val)
	if err != nil {
		return SYMBOL_ID_NONE, err
	}
	return id, nil
}

// Append a declaration Node_Ref to `sym_id` in O(1) preserving declaration order.
@(private = "package", require_results)
_pb_symbol_add_decl :: proc(pb: ^Program_Binder, sym_id: Symbol_Id, ref: Node_Ref) -> mem.Allocator_Error {
	if pb == nil || sym_id == SYMBOL_ID_NONE || int(sym_id) >= len(pb.symbols) || ref == NODE_REF_NONE {
		return nil
	}
	sym := &pb.symbols[sym_id]
	if sym.first_decl == NODE_REF_NONE {
		sym.first_decl = ref
		return nil
	}
	idx := u32(len(pb.extra_decls))
	_, err := append(&pb.extra_decls, Extra_Decl_Node{ref = ref, next = 0})
	if err != nil {
		return err
	}
	if sym.extra_decl_head == 0 {
		sym.extra_decl_head = idx
		sym.extra_decl_tail = idx
	} else {
		pb.extra_decls[sym.extra_decl_tail].next = idx
		sym.extra_decl_tail = idx
	}
	return nil
}

// Attach or update sparse Alias_Info on `sym_id` and sync the hot `.Type_Only_Alias` flag bit.
@(private = "package", require_results)
_pb_symbol_set_alias :: proc(pb: ^Program_Binder, sym_id: Symbol_Id, info: Alias_Info) -> mem.Allocator_Error {
	if pb == nil || sym_id == SYMBOL_ID_NONE || int(sym_id) >= len(pb.symbols) {
		return nil
	}
	sym := &pb.symbols[sym_id]
	if sym.alias_idx == 0 {
		idx := u32(len(pb.alias_infos))
		_, err := append(&pb.alias_infos, info)
		if err != nil {
			return err
		}
		sym.alias_idx = idx
	} else {
		pb.alias_infos[sym.alias_idx] = info
	}
	if info.is_type_only {
		sym.flags += {.Type_Only_Alias}
		pb.has_type_only_aliases = true
	} else {
		sym.flags -= {.Type_Only_Alias}
	}
	return nil
}

// Mark an existing alias symbol as type-only (syncs both Check_Symbol.flags and Alias_Info).
@(private = "package")
_pb_symbol_mark_type_only_alias :: proc "contextless" (pb: ^Program_Binder, sym_id: Symbol_Id) {
	if pb == nil || sym_id == SYMBOL_ID_NONE || int(sym_id) >= len(pb.symbols) {
		return
	}
	sym := &pb.symbols[sym_id]
	sym.flags += {.Type_Only_Alias}
	if sym.alias_idx != 0 && int(sym.alias_idx) < len(pb.alias_infos) {
		pb.alias_infos[sym.alias_idx].is_type_only = true
	}
}

// =============================================================================
// Public Symbol Declaration & Alias Query Helpers
// =============================================================================

@(require_results)
symbol_has_decls :: #force_inline proc "contextless" (sym: ^Check_Symbol) -> bool {
	return sym != nil && sym.first_decl != NODE_REF_NONE
}

@(require_results)
symbol_has_multiple_decls :: #force_inline proc "contextless" (sym: ^Check_Symbol) -> bool {
	return sym != nil && sym.first_decl != NODE_REF_NONE && sym.extra_decl_head != 0
}

@(require_results)
symbol_first_decl :: #force_inline proc "contextless" (sym: ^Check_Symbol) -> Node_Ref {
	if sym == nil {
		return NODE_REF_NONE
	}
	return sym.first_decl
}

@(require_results)
symbol_decl_count :: proc "contextless" (pb: ^Program_Binder, sym: ^Check_Symbol) -> int {
	if sym == nil || sym.first_decl == NODE_REF_NONE {
		return 0
	}
	count := 1
	if pb != nil {
		idx := sym.extra_decl_head
		for idx != 0 && int(idx) < len(pb.extra_decls) {
			count += 1
			idx = pb.extra_decls[idx].next
		}
	}
	return count
}

Symbol_Decl_Iter :: struct {
	pb:       ^Program_Binder,
	sym:      ^Check_Symbol,
	next_idx: u32,
	started:  bool,
}

@(require_results)
symbol_decl_iter :: #force_inline proc "contextless" (pb: ^Program_Binder, sym: ^Check_Symbol) -> Symbol_Decl_Iter {
	return Symbol_Decl_Iter{pb = pb, sym = sym}
}

@(require_results)
symbol_decl_next :: #force_inline proc "contextless" (it: ^Symbol_Decl_Iter) -> (Node_Ref, bool) {
	if it == nil || it.sym == nil {
		return NODE_REF_NONE, false
	}
	if !it.started {
		it.started = true
		if it.sym.first_decl == NODE_REF_NONE {
			return NODE_REF_NONE, false
		}
		it.next_idx = it.sym.extra_decl_head
		return it.sym.first_decl, true
	}
	if it.next_idx == 0 || it.pb == nil || int(it.next_idx) >= len(it.pb.extra_decls) {
		return NODE_REF_NONE, false
	}
	node := it.pb.extra_decls[it.next_idx]
	it.next_idx = node.next
	return node.ref, true
}

// Collect all declarations of `sym` in declaration order into `stack_buf` (spilling to `heap_alloc`
// only if count > len(stack_buf)). Enables zero-allocation reverse iteration on common symbols.
@(require_results)
symbol_collect_decls :: proc(
	pb: ^Program_Binder,
	sym: ^Check_Symbol,
	stack_buf: []Node_Ref,
	heap_alloc: mem.Allocator,
) -> (decls: []Node_Ref, on_heap: bool) {
	n := symbol_decl_count(pb, sym)
	if n == 0 {
		return nil, false
	}
	dst := stack_buf[:n] if n <= len(stack_buf) else nil
	if dst == nil {
		buf, err := make([]Node_Ref, n, heap_alloc)
		if err != nil {
			return nil, false
		}
		dst = buf
		on_heap = true
	}
	w := 0
	it := symbol_decl_iter(pb, sym)
	for ref in symbol_decl_next(&it) {
		dst[w] = ref
		w += 1
	}
	return dst[:w], on_heap
}

@(require_results)
symbol_alias_info :: #force_inline proc "contextless" (pb: ^Program_Binder, sym: ^Check_Symbol) -> ^Alias_Info {
	if pb == nil || sym == nil || sym.alias_idx == 0 || int(sym.alias_idx) >= len(pb.alias_infos) {
		return nil
	}
	return &pb.alias_infos[sym.alias_idx]
}

@(require_results)
symbol_alias_kind :: #force_inline proc "contextless" (pb: ^Program_Binder, sym: ^Check_Symbol) -> Alias_Kind {
	info := symbol_alias_info(pb, sym)
	return info.kind if info != nil else .None
}

@(require_results)
symbol_is_type_only_alias :: #force_inline proc "contextless" (sym: ^Check_Symbol) -> bool {
	return sym != nil && (.Type_Only_Alias in sym.flags)
}

// Parse output binding: runs single-pass file binder and registers File_Bind_Result in pb.
@(require_results)
program_binder_add_file :: proc(
	pb: ^Program_Binder,
	sf: ^source.Source_File,
	program: ^ast.Program,
) -> (File_Id, mem.Allocator_Error) {
	file_id := File_Id(len(pb.files))
	res, err := bind_file(pb, file_id, sf, program)
	if err != nil {
		return FILE_ID_NONE, err
	}
	_, app_err := append(&pb.files, res)
	if app_err != nil {
		return FILE_ID_NONE, app_err
	}
	pb.linked = false
	return file_id, nil
}

// Record a resolved module specifier edge (from_file, specifier) -> to_file.
@(require_results)
program_binder_set_module_edge :: proc(
	pb: ^Program_Binder,
	from_file: File_Id,
	specifier: string,
	to_file: File_Id,
) -> mem.Allocator_Error {
	spec_atom, i_err := _pb_intern_copy(pb, specifier)
	if i_err != nil {
		return i_err
	}
	return _edge_map_set(&pb.module_edges, from_file, spec_atom, to_file)
}

// Look up a previously recorded module specifier edge.
// Direct resolved import edge between two files in the program graph.
Module_Edge :: struct {
	from: File_Id,
	to:   File_Id,
}

// Collect all resolved inter-file module edges into a flat slice (deterministic slot order).
@(require_results)
program_binder_collect_module_edges :: proc(
	pb: ^Program_Binder,
	allocator: mem.Allocator = context.allocator,
) -> (
	[]Module_Edge,
	mem.Allocator_Error,
) {
	if pb == nil || pb.module_edges.count == 0 {
		return nil, .None
	}
	out, err := make([]Module_Edge, int(pb.module_edges.count), allocator)
	if err != nil {
		return nil, err
	}
	w := 0
	for slot in pb.module_edges.slots {
		if slot.key == MODULE_EDGE_EMPTY_KEY {
			continue
		}
		out[w] = Module_Edge{
			from = File_Id(slot.key >> 32),
			to   = slot.val,
		}
		w += 1
	}
	return out[:w], .None
}

@(require_results)
program_binder_get_module_edge :: proc(
	pb: ^Program_Binder,
	from_file: File_Id,
	specifier: string,
) -> (File_Id, bool) {
	spec_atom, ok := str.interner_lookup(&pb.interner, specifier)
	if !ok {
		return FILE_ID_NONE, false
	}
	return _edge_map_get(&pb.module_edges, from_file, spec_atom)
}

// Link all added files:
// 1. Merge global script files (incl. lib.*.d.ts) into pb.globals.
// 2. Merge all `declare global { ... }` augmentations into pb.globals.
// 3. Register ambient `declare module "spec" { ... }` declarations.
// 4. Merge module augmentations into target physical/ambient module exports.
@(require_results)
program_binder_link :: proc(pb: ^Program_Binder) -> mem.Allocator_Error {
	// Pass 1: Script files -> globals.
	for i in 0 ..< len(pb.files) {
		f := &pb.files[i]
		if f.is_external_module || f.program == nil {
			continue
		}
		prog_locals := f.node_locals[f.program.id] if int(f.program.id) < len(f.node_locals) else SYMBOL_TABLE_ID_NONE
		if prog_locals != SYMBOL_TABLE_ID_NONE {
			if err := _merge_symbol_tables(pb, pb.globals, prog_locals, SYMBOL_ID_NONE); err != nil {
				return err
			}
		}
	}

	// Pass 2: `declare global { ... }` blocks -> globals.
	for i in 0 ..< len(pb.files) {
		f := &pb.files[i]
		for ga_sym_id in f.global_augmentations {
			ga_sym := get_symbol(pb, ga_sym_id)
			if ga_sym == nil || ga_sym.exports == SYMBOL_TABLE_ID_NONE {
				continue
			}
			if err := _merge_symbol_tables(pb, pb.globals, ga_sym.exports, SYMBOL_ID_NONE); err != nil {
				return err
			}
		}
	}

	// Pass 2b: UMD `export as namespace Foo;` declarations -> pb.umd_globals (lazy).
	for i in 0 ..< len(pb.files) {
		f := &pb.files[i]
		if len(f.umd_exports) == 0 {
			continue
		}
		target_sym := f.export_assignment if f.export_assignment != SYMBOL_ID_NONE else f.module_symbol
		if target_sym == SYMBOL_ID_NONE {
			continue
		}
		if pb.umd_globals == SYMBOL_TABLE_ID_NONE {
			utbl, u_err := symbol_table_pool_alloc(&pb.tables)
			if u_err != nil {
				return u_err
			}
			pb.umd_globals = utbl
		}
		for umd in f.umd_exports {
			if umd.name == str.ATOM_EMPTY {
				continue
			}
			if _, exists := symbol_table_pool_get(&pb.tables, pb.umd_globals, umd.name); !exists {
				if err := symbol_table_pool_set(&pb.tables, pb.umd_globals, umd.name, target_sym); err != nil {
					return err
				}
			}
		}
	}

	// Pass 3a: Non-augmentation ambient module declarations from real project / node_modules files.
	for i in 0 ..< len(pb.files) {
		f := &pb.files[i]
		if _is_builtin_virtual_prelude_file(f) {
			continue
		}
		for entry in f.ambient_modules {
			if entry.is_augmentation {
				continue
			}
			if err := _register_ambient_module(pb, entry.specifier, entry.symbol_id); err != nil {
				return err
			}
		}
	}

	// Pass 3b: Built-in virtual fallback preludes (`<mimir-*>`, e.g. Svelte/Astro preludes)
	// only register ambient modules not already provided by an installed real package.
	for i in 0 ..< len(pb.files) {
		f := &pb.files[i]
		if !_is_builtin_virtual_prelude_file(f) {
			continue
		}
		for entry in f.ambient_modules {
			if entry.is_augmentation {
				continue
			}
			if existing := get_ambient_module(pb, entry.specifier); existing != SYMBOL_ID_NONE {
				continue
			}
			if err := _register_ambient_module(pb, entry.specifier, entry.symbol_id); err != nil {
				return err
			}
		}
	}

	// Pass 4a: Materialize `export = <Namespace>` / `export = <Fn/Class & Namespace>` members
	// BEFORE star-export expansion so `export * from "events"` / `export * from "path"` sees
	// the exported namespace/static members immediately (O(1) no-op if no `export =` exists).
	if err := _expand_export_assignment_exports(pb); err != nil {
		return err
	}

	// Pass 4b: Materialize `export * from "..."` inside ambient `declare module "..."` blocks
	// before module augmentations so augmentations targeting re-exported ambient symbols merge
	// into the original declaration symbol.
	if err := _expand_ambient_star_exports(pb); err != nil {
		return err
	}

	// Pass 4c: Module augmentations (`declare module "spec" {}` inside external modules).
	// Follows direct exports, `export *` / `export type *` chains, `export = <Namespace>`, and
	// re-export aliases (`export { a4 as Assertion } from './chunk'`) to merge into the original
	// declaration symbol (e.g. vitest `Assertion`, Astro `AstroGlobalExtensions`, React `CSSProperties`).
	has_augmentations := false
	for i in 0 ..< len(pb.files) {
		f := &pb.files[i]
		for entry in f.ambient_modules {
			if !entry.is_augmentation {
				continue
			}
			has_augmentations = true
			// Prefer resolved physical target file module symbol.
			if target_file_id, has_edge := program_binder_get_module_edge(pb, f.file_id, entry.specifier); has_edge {
				target_file := get_file(pb, target_file_id)
				if target_file != nil && target_file.module_symbol != SYMBOL_ID_NONE {
					if err := _merge_module_augmentation(pb, target_file_id, target_file.module_symbol, entry.symbol_id); err != nil {
						return err
					}
					continue
				}
			}
			// Fallback: merge into existing ambient module (following re-export aliases).
			// In non-declaration external modules (`.ts`), an unresolved `declare module "spec"`
			// is an invalid augmentation (TS2664) and must NOT register a new ambient module.
			// In `.d.ts` files (e.g. `env.d.ts` with `export {}; declare module "virtual:*"`),
			// allow registering new ambient/wildcard modules for real-world bundler compatibility.
			if existing_amb := get_ambient_module(pb, entry.specifier); existing_amb != SYMBOL_ID_NONE {
				if err := _merge_module_augmentation(pb, FILE_ID_NONE, existing_amb, entry.symbol_id); err != nil {
					return err
				}
				continue
			}
			if f.is_declaration_file {
				if err := _register_ambient_module(pb, entry.specifier, entry.symbol_id); err != nil {
					return err
				}
			}
		}
	}

	// Pass 5a: Re-run export-assignment and ambient star expansion only if augmentations may have added new exports.
	if has_augmentations {
		if err := _expand_export_assignment_exports(pb); err != nil {
			return err
		}
		if err := _expand_ambient_star_exports(pb); err != nil {
			return err
		}
	}

	// Pass 5b: Materialize unambiguous physical `export *` / `export type *` into each owner module's exports table.
	if err := _expand_physical_star_exports(pb); err != nil {
		return err
	}

	// Pass 5c: Re-run `export =` expansion after Pass 5b so `import m = require("./star-mod"); export = m;`
	// picks up any star exports materialized in Pass 5b.
	if err := _expand_export_assignment_exports(pb); err != nil {
		return err
	}

	// Pass 6: Propagate transitive type-only alias status (`export type { X }` / `export type *`)
	// onto downstream import/re-export aliases (O(1) skip when no type-only aliases exist).
	if pb.has_type_only_aliases {
		_propagate_type_only_aliases(pb)
	}

	// Pass 7: Materialize `Local_Export` aliases that merged onto an existing local namespace/type
	// export (e.g. `export namespace X { interface I {} } function Y(); export { Y as X };`) so
	// `X.I` retains the namespace's exports while `X` also carries `Y`'s value/type meaning.
	if err := _materialize_merged_local_export_aliases(pb); err != nil {
		return err
	}

	// Pass 8: Ensure built-in `globalThis` exists in `pb.globals` with `.Namespace_Module` so
	// `import mod = globalThis;` resolves cleanly even under pre-ES2020 lib targets.
	if err := _ensure_builtin_globalthis_symbol(pb); err != nil {
		return err
	}

	pb.linked = true
	return nil
}

@(private = "file", require_results)
_materialize_merged_local_export_aliases :: proc(pb: ^Program_Binder) -> mem.Allocator_Error {
	n := len(pb.symbols)
	for i in 1 ..< n {
		sym := &pb.symbols[i]
		if sym.merged_into != SYMBOL_ID_NONE || (.Alias not_in sym.flags) {
			continue
		}
		if (sym.flags & (SYMBOL_NAMESPACE_MASK | SYMBOL_TYPE_MASK)) == {} {
			continue
		}
		info := symbol_alias_info(pb, sym)
		if info == nil || info.kind != .Local_Export || info.is_type_only {
			continue
		}
		state: _Resolve_State
		target_id := _resolve_alias_step(pb, sym, &state)
		if target_id == SYMBOL_ID_NONE || target_id == sym.id {
			continue
		}
		target_canon := get_canonical_symbol(pb, target_id)
		if target_canon == sym.id {
			continue
		}
		target := get_symbol(pb, target_canon)
		if target == nil || (.Alias in target.flags) {
			continue
		}
		// Copy target's value/type flags & declarations onto `sym` and clear `.Alias`
		// without mutating `target`, preserving both `sym.exports` and `target`'s meaning.
		sym.flags -= {.Alias, .Type_Only_Alias}
		sym.alias_idx = 0
		sym.flags |= target.flags & (SYMBOL_VALUE_MASK | SYMBOL_TYPE_MASK | {.Ambient})
		if sym.value_declaration == NODE_REF_NONE && target.value_declaration != NODE_REF_NONE {
			sym.value_declaration = target.value_declaration
		}
		it := symbol_decl_iter(pb, target)
		for ref in symbol_decl_next(&it) {
			if err := _pb_symbol_add_decl(pb, sym.id, ref); err != nil {
				return err
			}
		}
	}
	return nil
}

@(private = "file", require_results)
_ensure_builtin_globalthis_symbol :: proc(pb: ^Program_Binder) -> mem.Allocator_Error {
	if pb.globals == SYMBOL_TABLE_ID_NONE {
		return nil
	}
	gt_atom, err := str.interner_intern_slice(&pb.interner, "globalThis")
	if err != nil {
		return err
	}
	if existing_id, exists := symbol_table_pool_get(&pb.tables, pb.globals, gt_atom); exists {
		if existing := get_symbol(pb, get_canonical_symbol(pb, existing_id)); existing != nil && (.Ambient in existing.flags) {
			existing.flags += {.Namespace_Module}
			if existing.exports == SYMBOL_TABLE_ID_NONE {
				existing.exports = pb.globals
			}
		}
		return nil
	}
	sym_id, s_err := _pb_alloc_symbol(
		pb,
		gt_atom,
		{.Namespace_Module, .Value_Module, .Ambient, .Transient},
		SYMBOL_ID_NONE,
		NODE_REF_NONE,
		false,
	)
	if s_err != nil {
		return s_err
	}
	pb.symbols[sym_id].exports = pb.globals
	return symbol_table_pool_set(&pb.tables, pb.globals, gt_atom, sym_id)
}

@(private = "file")
_EXPORT_EQ_NAMESPACE_FLAGS :: Check_Symbol_Flags{
	.Value_Module,
	.Namespace_Module,
	.Regular_Enum,
	.Const_Enum,
}

@(private = "file", require_results)
_resolve_export_assignment_target :: proc(
	pb: ^Program_Binder,
	eq_sym_id: Symbol_Id,
	state: ^_Resolve_State,
) -> Symbol_Id {
	if eq_sym_id == SYMBOL_ID_NONE {
		return SYMBOL_ID_NONE
	}
	resolved_id, ok := _resolve_alias_rec(pb, eq_sym_id, state)
	if !ok || resolved_id == SYMBOL_ID_NONE {
		return SYMBOL_ID_NONE
	}
	canon := get_canonical_symbol(pb, resolved_id)
	target := get_symbol(pb, canon)
	if target == nil || target.exports == SYMBOL_TABLE_ID_NONE || (target.flags & _EXPORT_EQ_NAMESPACE_FLAGS) == {} {
		return SYMBOL_ID_NONE
	}
	return canon
}

@(private = "file", require_results)
_merge_module_augmentation :: proc(
	pb: ^Program_Binder,
	target_file_id: File_Id,
	target_mod_id_in: Symbol_Id,
	aug_sym_id_in: Symbol_Id,
) -> mem.Allocator_Error {
	target_mod_id := get_canonical_symbol(pb, target_mod_id_in)
	aug_sym_id := get_canonical_symbol(pb, aug_sym_id_in)
	if target_mod_id == SYMBOL_ID_NONE || aug_sym_id == SYMBOL_ID_NONE || target_mod_id == aug_sym_id {
		return nil
	}

	target_mod := get_symbol(pb, target_mod_id)
	aug_sym := get_symbol(pb, aug_sym_id)
	if target_mod == nil || aug_sym == nil {
		return nil
	}

	aug_exports := aug_sym.exports
	if aug_exports != SYMBOL_TABLE_ID_NONE {
		if target_mod.exports == SYMBOL_TABLE_ID_NONE {
			tbl, t_err := symbol_table_pool_alloc(&pb.tables)
			if t_err != nil {
				return t_err
			}
			pb.symbols[target_mod_id].exports = tbl
		}

		eq_atom, has_eq := str.interner_lookup(&pb.interner, "export=")
		// Resolve `export = <Namespace>` target once so new augmented members merge directly
		// into the exported namespace/function+namespace/class+namespace (`augmentExportEquals3/4.ts`).
		eq_target_id := SYMBOL_ID_NONE
		if target_file_id != FILE_ID_NONE {
			if tf := get_file(pb, target_file_id); tf != nil && tf.export_assignment != SYMBOL_ID_NONE {
				rstate: _Resolve_State
				eq_target_id = _resolve_export_assignment_target(pb, tf.export_assignment, &rstate)
			}
		} else if has_eq {
			target_exports := pb.symbols[target_mod_id].exports
			if target_exports != SYMBOL_TABLE_ID_NONE {
				if eq_sym, has_eq_sym := symbol_table_pool_get(&pb.tables, target_exports, eq_atom); has_eq_sym {
					rstate: _Resolve_State
					eq_target_id = _resolve_export_assignment_target(pb, eq_sym, &rstate)
				}
			}
		}

		aug_count := len(symbol_table_pool_entries(&pb.tables, aug_exports))
		for idx in 0 ..< aug_count {
			// Re-fetch entry on each iteration in case `pb.tables` grows during merge.
			entry := symbol_table_pool_entries(&pb.tables, aug_exports)[idx]
			src_sym_id := get_canonical_symbol(pb, entry.sym)
			if src_sym_id == SYMBOL_ID_NONE {
				continue
			}

			existing_id := SYMBOL_ID_NONE
			if target_file_id != FILE_ID_NONE {
				rstate: _Resolve_State
				exp_sym, amb := _resolve_module_export_rec(pb, target_file_id, entry.key, &rstate, false)
				if !amb {
					existing_id = exp_sym
				}
			} else {
				target_exports := pb.symbols[target_mod_id].exports
				if target_exports != SYMBOL_TABLE_ID_NONE {
					if direct, ok := symbol_table_pool_get(&pb.tables, target_exports, entry.key); ok {
						existing_id = get_canonical_symbol(pb, direct)
					} else if eq_target_id != SYMBOL_ID_NONE && entry.key != str.ATOM_DEFAULT && (!has_eq || entry.key != eq_atom) {
						if eq_target := get_symbol(pb, eq_target_id); eq_target != nil && eq_target.exports != SYMBOL_TABLE_ID_NONE {
							if exp_id, found := symbol_table_pool_get(&pb.tables, eq_target.exports, entry.key); found {
								existing_id = get_canonical_symbol(pb, exp_id)
							}
						}
					}
				}
			}

			if existing_id != SYMBOL_ID_NONE {
				raw_existing := get_symbol(pb, existing_id)
				was_type_only_alias := raw_existing != nil && symbol_is_type_only_alias(raw_existing)
				src_has_value := false
				if src_sym := get_symbol(pb, src_sym_id); src_sym != nil && (src_sym.flags & SYMBOL_VALUE_MASK) != {} {
					src_has_value = true
				}
				// Follow re-export / local-export alias chains (e.g. `export { a4 as Assertion } from './chunk'`)
				// so the augmentation merges directly into the canonical original declaration symbol.
				astate: _Resolve_State
				if resolved, ok := _resolve_alias_rec(pb, existing_id, &astate); ok && resolved != SYMBOL_ID_NONE {
					existing_id = get_canonical_symbol(pb, resolved)
				}
				// If a value augmentation targets a `export type { X }` re-export slot (`mergeSymbolRexportFunction.ts`)
				// whose original symbol carries incompatible value flags (e.g. `export declare function Row()`
				// vs augmented `const Row: () => void`), bind the value augmentation directly onto the
				// augmented module's export slot instead of emitting a false cross-module duplicate error.
				if was_type_only_alias {
					ex_sym := get_symbol(pb, existing_id)
					src_sym := get_symbol(pb, src_sym_id)
					src_is_type_alias := src_sym != nil && (.Type_Alias in src_sym.flags)
					if (src_has_value || src_is_type_alias) && ex_sym != nil && src_sym != nil && !check_symbol_flags_can_merge(ex_sym.flags, src_sym.flags) {
						target_exports := pb.symbols[target_mod_id].exports
						if target_exports != SYMBOL_TABLE_ID_NONE {
							if err := symbol_table_pool_set(&pb.tables, target_exports, entry.key, src_sym_id); err != nil {
								return err
							}
						}
						continue
					}
				}
				if err := _merge_symbols(pb, existing_id, src_sym_id); err != nil {
					return err
				}
				if was_type_only_alias && src_has_value {
					target_exports := pb.symbols[target_mod_id].exports
					if target_exports != SYMBOL_TABLE_ID_NONE {
						_ = symbol_table_pool_set(&pb.tables, target_exports, entry.key, existing_id)
					}
				}
			} else {
				// If the target module uses `export = <Namespace>`, add new augmented exports onto
				// the `export =` target namespace (Pass 5c will also expose them on `target_mod`).
				dst_owner := target_mod_id
				if eq_target_id != SYMBOL_ID_NONE && entry.key != str.ATOM_DEFAULT && (!has_eq || entry.key != eq_atom) {
					dst_owner = eq_target_id
				}
				if pb.symbols[dst_owner].exports == SYMBOL_TABLE_ID_NONE {
					tbl, t_err := symbol_table_pool_alloc(&pb.tables)
					if t_err != nil {
						return t_err
					}
					pb.symbols[dst_owner].exports = tbl
				}
				dst_exports := pb.symbols[dst_owner].exports
				if err := symbol_table_pool_set(&pb.tables, dst_exports, entry.key, src_sym_id); err != nil {
					return err
				}
				if sym := get_symbol(pb, src_sym_id); sym != nil && sym.parent == SYMBOL_ID_NONE {
					sym.parent = dst_owner
				}
			}
		}
	}

	pb.symbols[aug_sym_id].merged_into = target_mod_id
	return nil
}

@(private = "file", require_results)
_copy_export_assignment_members :: proc(
	pb: ^Program_Binder,
	mod_sym_id: Symbol_Id,
	target_sym_id: Symbol_Id,
	eq_atom: str.Atom,
	has_eq: bool,
) -> mem.Allocator_Error {
	mod_sym := get_symbol(pb, mod_sym_id)
	target_sym := get_symbol(pb, target_sym_id)
	if mod_sym == nil || target_sym == nil || target_sym.exports == SYMBOL_TABLE_ID_NONE {
		return nil
	}
	if mod_sym.exports == SYMBOL_TABLE_ID_NONE {
		tbl, t_err := symbol_table_pool_alloc(&pb.tables)
		if t_err != nil {
			return t_err
		}
		pb.symbols[mod_sym_id].exports = tbl
	}
	dst_table := pb.symbols[mod_sym_id].exports
	src_table := target_sym.exports
	if dst_table == src_table {
		return nil
	}

	src_len := len(symbol_table_pool_entries(&pb.tables, src_table))
	for idx in 0 ..< src_len {
		// Re-fetch entry on each iteration in case `pb.tables` grows during insertion.
		entry := symbol_table_pool_entries(&pb.tables, src_table)[idx]
		if entry.key == str.ATOM_DEFAULT {
			continue
		}
		if has_eq && entry.key == eq_atom {
			continue
		}
		if _, exists := symbol_table_pool_get(&pb.tables, dst_table, entry.key); exists {
			continue
		}
		src_sym_id := get_canonical_symbol(pb, entry.sym)
		if src_sym_id == SYMBOL_ID_NONE {
			continue
		}
		if err := symbol_table_pool_set(&pb.tables, dst_table, entry.key, src_sym_id); err != nil {
			return err
		}
	}
	return nil
}

@(private = "file", require_results)
_expand_export_assignment_exports :: proc(pb: ^Program_Binder) -> mem.Allocator_Error {
	eq_atom, has_eq := str.interner_lookup(&pb.interner, "export=")
	if !has_eq {
		return nil
	}

	// 1. Physical external modules with top-level `export = <Namespace>`.
	for i in 0 ..< len(pb.files) {
		f := &pb.files[i]
		if f.export_assignment == SYMBOL_ID_NONE || f.module_symbol == SYMBOL_ID_NONE {
			continue
		}
		state: _Resolve_State
		target_id := _resolve_export_assignment_target(pb, f.export_assignment, &state)
		if target_id == SYMBOL_ID_NONE {
			continue
		}
		mod_id := get_canonical_symbol(pb, f.module_symbol)
		if err := _copy_export_assignment_members(pb, mod_id, target_id, eq_atom, has_eq); err != nil {
			return err
		}
	}

	// 2. Ambient modules (`declare module "node:assert" { ... export = assert; }`).
	if pb.ambient_modules != SYMBOL_TABLE_ID_NONE {
		amb_count := len(symbol_table_pool_entries(&pb.tables, pb.ambient_modules))
		for idx in 0 ..< amb_count {
			entry := symbol_table_pool_entries(&pb.tables, pb.ambient_modules)[idx]
			amb_id := get_canonical_symbol(pb, entry.sym)
			amb_sym := get_symbol(pb, amb_id)
			if amb_sym == nil || amb_sym.exports == SYMBOL_TABLE_ID_NONE {
				continue
			}
			eq_sym, found_eq := symbol_table_pool_get(&pb.tables, amb_sym.exports, eq_atom)
			if !found_eq {
				continue
			}
			state: _Resolve_State
			target_id := _resolve_export_assignment_target(pb, eq_sym, &state)
			if target_id == SYMBOL_ID_NONE {
				continue
			}
			if err := _copy_export_assignment_members(pb, amb_id, target_id, eq_atom, has_eq); err != nil {
				return err
			}
		}
	}

	return nil
}

@(private = "file")
_propagate_type_only_aliases :: proc(pb: ^Program_Binder) {
	for i in 0 ..< len(pb.files) {
		f := &pb.files[i]
		if !f.is_external_module || f.program == nil {
			continue
		}
		if int(f.program.id) < len(f.node_locals) {
			if locals := f.node_locals[f.program.id]; locals != SYMBOL_TABLE_ID_NONE {
				_propagate_type_only_in_table(pb, locals)
			}
		}
		if f.module_symbol != SYMBOL_ID_NONE {
			if mod_sym := get_symbol(pb, get_canonical_symbol(pb, f.module_symbol)); mod_sym != nil && mod_sym.exports != SYMBOL_TABLE_ID_NONE {
				_propagate_type_only_in_table(pb, mod_sym.exports)
			}
		}
	}
	if pb.ambient_modules != SYMBOL_TABLE_ID_NONE {
		amb_entries := symbol_table_pool_entries(&pb.tables, pb.ambient_modules)
		for entry in amb_entries {
			if amb_sym := get_symbol(pb, get_canonical_symbol(pb, entry.sym)); amb_sym != nil && amb_sym.exports != SYMBOL_TABLE_ID_NONE {
				_propagate_type_only_in_table(pb, amb_sym.exports)
			}
		}
	}
}

@(private = "file")
_propagate_type_only_in_table :: proc(pb: ^Program_Binder, tbl_id: Symbol_Table_Id) {
	entries := symbol_table_pool_entries(&pb.tables, tbl_id)
	for entry in entries {
		canon := get_canonical_symbol(pb, entry.sym)
		sym := get_symbol(pb, canon)
		if sym == nil || (.Alias not_in sym.flags) || symbol_alias_kind(pb, sym) == .None || symbol_is_type_only_alias(sym) {
			continue
		}
		if _is_alias_chain_type_only(pb, canon) {
			_pb_symbol_mark_type_only_alias(pb, canon)
		}
	}
}

@(private = "file", require_results)
_is_alias_chain_type_only :: proc(pb: ^Program_Binder, sym_id: Symbol_Id) -> bool {
	state: _Resolve_State
	_, _ = _resolve_alias_rec(pb, sym_id, &state)
	return state.crossed_type_only
}

@(private = "file")
_Ambient_Star_Ref :: struct {
	file_id:   File_Id,
	owner_sym: Symbol_Id,
	specifier: string,
}

@(private = "file")
_Star_Expand_State :: struct {
	visited_files: [dynamic; 64]File_Id,
	visited_syms:  [dynamic; 64]Symbol_Id,
	depth:         int,
	steps:         int,
	export_eq:     str.Atom,
	has_export_eq: bool,
}

@(private = "file", require_results)
_expand_ambient_star_exports :: proc(pb: ^Program_Binder) -> mem.Allocator_Error {
	// Fast path: zero work & zero allocations when no ambient `export *` exists.
	count := 0
	for i in 0 ..< len(pb.files) {
		for se in pb.files[i].star_exports {
			if se.owner_sym != SYMBOL_ID_NONE && len(se.specifier) > 0 {
				count += 1
			}
		}
	}
	if count == 0 {
		return nil
	}

	refs, r_err := make([dynamic]_Ambient_Star_Ref, 0, count, pb.heap_alloc)
	if r_err != nil {
		return r_err
	}
	defer delete(refs)

	for i in 0 ..< len(pb.files) {
		f := &pb.files[i]
		for se in f.star_exports {
			if se.owner_sym != SYMBOL_ID_NONE && len(se.specifier) > 0 {
				canon_owner := get_canonical_symbol(pb, se.owner_sym)
				if canon_owner != SYMBOL_ID_NONE {
					_, _ = append(&refs, _Ambient_Star_Ref{
						file_id   = f.file_id,
						owner_sym = canon_owner,
						specifier = se.specifier,
					})
				}
			}
		}
	}

	eq_atom, has_eq := str.interner_lookup(&pb.interner, "export=")

	for ref in refs {
		owner_sym := get_symbol(pb, ref.owner_sym)
		if owner_sym == nil {
			continue
		}
		if owner_sym.exports == SYMBOL_TABLE_ID_NONE {
			tbl, t_err := symbol_table_pool_alloc(&pb.tables)
			if t_err != nil {
				return t_err
			}
			pb.symbols[ref.owner_sym].exports = tbl
		}
		owner_exports := pb.symbols[ref.owner_sym].exports

		state := _Star_Expand_State{
			export_eq     = eq_atom,
			has_export_eq = has_eq,
		}
		append(&state.visited_syms, ref.owner_sym)
		if err := _materialize_ambient_star_target(pb, owner_exports, ref.file_id, ref.specifier, refs[:], &state); err != nil {
			return err
		}
	}

	return nil
}

@(private = "file", require_results)
_copy_star_exports_table :: proc(
	pb: ^Program_Binder,
	dst_table: Symbol_Table_Id,
	src_table: Symbol_Table_Id,
	state: ^_Star_Expand_State,
) -> mem.Allocator_Error {
	if dst_table == SYMBOL_TABLE_ID_NONE || src_table == SYMBOL_TABLE_ID_NONE || dst_table == src_table {
		return nil
	}
	src_len := len(symbol_table_pool_entries(&pb.tables, src_table))
	for idx in 0 ..< src_len {
		// Re-fetch entry on each iteration in case `pb.tables` grows during insertion.
		entry := symbol_table_pool_entries(&pb.tables, src_table)[idx]
		// ES modules spec: `export *` never re-exports `default` or CJS `export=`.
		if entry.key == str.ATOM_DEFAULT {
			continue
		}
		if state.has_export_eq && entry.key == state.export_eq {
			continue
		}
		// Never overwrite explicit exports (or earlier materialized exports) on the owner module.
		if _, exists := symbol_table_pool_get(&pb.tables, dst_table, entry.key); exists {
			continue
		}
		src_sym_id := get_canonical_symbol(pb, entry.sym)
		if src_sym_id == SYMBOL_ID_NONE {
			continue
		}
		if err := symbol_table_pool_set(&pb.tables, dst_table, entry.key, src_sym_id); err != nil {
			return err
		}
	}
	return nil
}

@(private = "file", require_results)
_materialize_ambient_star_target :: proc(
	pb: ^Program_Binder,
	dst_table: Symbol_Table_Id,
	from_file: File_Id,
	specifier: string,
	all_ambient_refs: []_Ambient_Star_Ref,
	state: ^_Star_Expand_State,
) -> mem.Allocator_Error {
	if state.depth >= MAX_LINK_RESOLVE_DEPTH || state.steps >= MAX_LINK_RESOLVE_STEPS {
		return nil
	}
	state.depth += 1
	defer state.depth -= 1
	state.steps += 1

	// 1. Prefer resolved physical target file when it is an external module.
	if target_file_id, has_edge := program_binder_get_module_edge(pb, from_file, specifier); has_edge {
		tf := get_file(pb, target_file_id)
		if tf != nil && tf.module_symbol != SYMBOL_ID_NONE {
			for v in state.visited_files {
				if v == target_file_id {
					return nil
				}
			}
			if len(state.visited_files) >= cap(state.visited_files) {
				return nil
			}
			append(&state.visited_files, target_file_id)
			defer _ = pop(&state.visited_files)

			mod_sym := get_symbol(pb, get_canonical_symbol(pb, tf.module_symbol))
			if mod_sym != nil && mod_sym.exports != SYMBOL_TABLE_ID_NONE {
				if err := _copy_star_exports_table(pb, dst_table, mod_sym.exports, state); err != nil {
					return err
				}
			}

			// Recursively materialize any file-level `export *` on the target physical module.
			for sub_se in tf.star_exports {
				if sub_se.owner_sym != SYMBOL_ID_NONE || len(sub_se.specifier) == 0 {
					continue
				}
				if err := _materialize_ambient_star_target(pb, dst_table, target_file_id, sub_se.specifier, all_ambient_refs, state); err != nil {
					return err
				}
			}
			return nil
		}
	}

	// 2. Fallback to ambient module target (`declare module "specifier" { ... }`).
	amb_id := get_ambient_module(pb, specifier)
	if amb_id == SYMBOL_ID_NONE {
		return nil
	}
	for v in state.visited_syms {
		if v == amb_id {
			return nil
		}
	}
	if len(state.visited_syms) >= cap(state.visited_syms) {
		return nil
	}
	append(&state.visited_syms, amb_id)
	defer _ = pop(&state.visited_syms)

	amb_sym := get_symbol(pb, amb_id)
	if amb_sym != nil && amb_sym.exports != SYMBOL_TABLE_ID_NONE {
		if err := _copy_star_exports_table(pb, dst_table, amb_sym.exports, state); err != nil {
			return err
		}
	}

	// Recursively follow any transitive `export *` declared inside the target ambient module.
	for sub_ref in all_ambient_refs {
		if sub_ref.owner_sym != amb_id {
			continue
		}
		if err := _materialize_ambient_star_target(pb, dst_table, sub_ref.file_id, sub_ref.specifier, all_ambient_refs, state); err != nil {
			return err
		}
	}
	return nil
}

@(private = "file")
MAX_PHYS_STAR_STEPS :: 2048

@(private = "file")
_Phys_Star_Cand :: struct {
	raw_sym:       Symbol_Id,
	resolved_sym:  Symbol_Id,
	from_file:     File_Id,
	specifier:     string,
	conflict_span: sp.Span,
	is_type_only:  bool,
	ambiguous:     bool,
}

@(private = "file")
_Phys_Star_Write :: struct {
	owner_mod:    Symbol_Id,
	key:          str.Atom,
	raw_sym:      Symbol_Id,
	from_file:    File_Id,
	specifier:    string,
	is_type_only: bool,
}

@(private = "file")
_Phys_Star_Collect_Ctx :: struct {
	owner_exports: Symbol_Table_Id,
	root_file:     File_Id,
	root_spec:     string,
	root_span:     sp.Span,
	candidates:    ^map[str.Atom]_Phys_Star_Cand,
	file_state:    []u8, // bit 0: done(value), bit 1: done(type-only), bit 2: on recursion stack
	shadow_tbls:   [dynamic; 64]Symbol_Table_Id,
	export_eq:     str.Atom,
	has_export_eq: bool,
	steps:         int,
	depth:         int,
}

@(private = "file", require_results)
_expand_physical_star_exports :: proc(pb: ^Program_Binder) -> mem.Allocator_Error {
	// Fast path: zero work & zero allocations when no physical file-level `export *` exists.
	file_star_count := 0
	for i in 0 ..< len(pb.files) {
		f := &pb.files[i]
		if f.module_symbol == SYMBOL_ID_NONE || len(f.star_exports) == 0 {
			continue
		}
		for se in f.star_exports {
			if se.owner_sym == SYMBOL_ID_NONE && len(se.specifier) > 0 {
				file_star_count += 1
				break
			}
		}
	}
	if file_star_count == 0 {
		return nil
	}

	candidates, c_err := make(map[str.Atom]_Phys_Star_Cand, 32, pb.heap_alloc)
	if c_err != nil {
		return c_err
	}
	defer delete(candidates)

	file_state, fs_err := make([]u8, len(pb.files), pb.heap_alloc)
	if fs_err != nil {
		return fs_err
	}
	defer delete(file_state, pb.heap_alloc)

	to_write, w_err := make([dynamic]_Phys_Star_Write, 0, file_star_count * 8, pb.heap_alloc)
	if w_err != nil {
		return w_err
	}
	defer delete(to_write)

	eq_atom, has_eq := str.interner_lookup(&pb.interner, "export=")

	// Phase 1 (Read-Only): Every physical module's `exports` table currently holds ONLY its direct
	// exports (plus Pass 4 augmentations), guaranteeing order-independent collection, exact ES
	// shadowing semantics, and accurate ambiguity detection.
	for i in 0 ..< len(pb.files) {
		f := &pb.files[i]
		if f.module_symbol == SYMBOL_ID_NONE || len(f.star_exports) == 0 {
			continue
		}
		has_file_star := false
		for se in f.star_exports {
			if se.owner_sym == SYMBOL_ID_NONE && len(se.specifier) > 0 {
				has_file_star = true
				break
			}
		}
		if !has_file_star {
			continue
		}

		owner_mod_id := get_canonical_symbol(pb, f.module_symbol)
		owner_sym := get_symbol(pb, owner_mod_id)
		if owner_sym == nil {
			continue
		}

		clear(&candidates)
		mem.zero_slice(file_state)
		file_state[f.file_id] = 4 // mark root file on recursion stack to guard cycles

		ctx := _Phys_Star_Collect_Ctx{
			owner_exports = owner_sym.exports,
			root_file     = f.file_id,
			candidates    = &candidates,
			file_state    = file_state,
			export_eq     = eq_atom,
			has_export_eq = has_eq,
		}

		for se in f.star_exports {
			if se.owner_sym != SYMBOL_ID_NONE || len(se.specifier) == 0 {
				continue
			}
			ctx.root_spec = se.specifier
			ctx.root_span = se.span
			_collect_physical_star_target(pb, f.file_id, se.specifier, se.is_type_only, &ctx)
		}

		for key, cand in candidates {
			if cand.ambiguous || cand.raw_sym == SYMBOL_ID_NONE {
				continue
			}
			if _, a_err := append(&to_write, _Phys_Star_Write{
				owner_mod    = owner_mod_id,
				key          = key,
				raw_sym      = cand.raw_sym,
				from_file    = cand.from_file,
				specifier    = cand.specifier,
				is_type_only = cand.is_type_only,
			}); a_err != nil {
				return a_err
			}
		}
	}

	// Phase 2 (Write): Materialize all unambiguous star-exported symbols into each owner module's
	// exports table, synthesizing a type-only `.Re_Export` alias whenever `export type *` was crossed.
	for item in to_write {
		owner_sym := get_symbol(pb, item.owner_mod)
		if owner_sym == nil {
			continue
		}
		if owner_sym.exports == SYMBOL_TABLE_ID_NONE {
			tbl, t_err := symbol_table_pool_alloc(&pb.tables)
			if t_err != nil {
				return t_err
			}
			pb.symbols[item.owner_mod].exports = tbl
		}
		owner_exports := pb.symbols[item.owner_mod].exports
		if _, exists := symbol_table_pool_get(&pb.tables, owner_exports, item.key); exists {
			continue
		}

		sym_to_store := item.raw_sym
		if item.is_type_only {
			raw_sym := get_symbol(pb, item.raw_sym)
			if raw_sym == nil || !symbol_is_type_only_alias(raw_sym) {
				alias_id, s_err := _pb_alloc_symbol(pb, item.key, {.Alias}, SYMBOL_ID_NONE, NODE_REF_NONE, false)
				if s_err != nil {
					return s_err
				}
				if a_err := _pb_symbol_set_alias(pb, alias_id, Alias_Info{
					kind         = .Re_Export,
					file         = item.from_file,
					specifier    = item.specifier,
					export_name  = item.key,
					is_type_only = true,
				}); a_err != nil {
					return a_err
				}
				sym_to_store = alias_id
			}
		}
		if err := symbol_table_pool_set(&pb.tables, owner_exports, item.key, sym_to_store); err != nil {
			return err
		}
	}

	return nil
}

@(private = "file")
_record_physical_star_export_table :: proc(
	pb: ^Program_Binder,
	src_table: Symbol_Table_Id,
	is_type_only: bool,
	ctx: ^_Phys_Star_Collect_Ctx,
) -> (any_shadowed: bool) {
	if src_table == SYMBOL_TABLE_ID_NONE {
		return false
	}
	entries := symbol_table_pool_entries(&pb.tables, src_table)
	for entry in entries {
		// ES modules spec: `export *` never re-exports `default` or CJS `export=`.
		if entry.key == str.ATOM_DEFAULT {
			continue
		}
		if ctx.has_export_eq && entry.key == ctx.export_eq {
			continue
		}
		// Direct exports on the root module always shadow `export *`.
		if ctx.owner_exports != SYMBOL_TABLE_ID_NONE {
			if _, exists := symbol_table_pool_get(&pb.tables, ctx.owner_exports, entry.key); exists {
				continue
			}
		}
		// Direct exports on any intermediate re-exporting module shadow its own `export *`.
		shadowed := false
		for stbl in ctx.shadow_tbls {
			if _, exists := symbol_table_pool_get(&pb.tables, stbl, entry.key); exists {
				shadowed = true
				break
			}
		}
		if shadowed {
			any_shadowed = true
			continue
		}

		raw_sym_id := get_canonical_symbol(pb, entry.sym)
		if raw_sym_id == SYMBOL_ID_NONE {
			continue
		}
		raw_sym := get_symbol(pb, raw_sym_id)
		rstate: _Resolve_State
		resolved_id, res_ok := _resolve_alias_rec(pb, raw_sym_id, &rstate)
		eff_resolved := resolved_id if res_ok else raw_sym_id
		eff_type_only := is_type_only || rstate.crossed_type_only || symbol_is_type_only_alias(raw_sym)

		if prev, exists := ctx.candidates^[entry.key]; exists {
			if prev.ambiguous {
				continue
			}
			if prev.resolved_sym != eff_resolved {
				prev.ambiguous = true
				prev.conflict_span = ctx.root_span
				ctx.candidates^[entry.key] = prev
			} else if prev.is_type_only && !eff_type_only {
				// Diamond where one path is a value export and another is `export type *`:
				// the combined export is NOT type-only.
				prev.is_type_only = false
				prev.raw_sym = raw_sym_id
				ctx.candidates^[entry.key] = prev
			}
		} else {
			ctx.candidates^[entry.key] = _Phys_Star_Cand{
				raw_sym      = raw_sym_id,
				resolved_sym = eff_resolved,
				from_file    = ctx.root_file,
				specifier    = ctx.root_spec,
				is_type_only = eff_type_only,
			}
		}
	}
	return any_shadowed
}

@(private = "file")
_collect_physical_star_target :: proc(
	pb: ^Program_Binder,
	from_file: File_Id,
	specifier: string,
	is_type_only: bool,
	ctx: ^_Phys_Star_Collect_Ctx,
) {
	if ctx.depth >= MAX_LINK_RESOLVE_DEPTH || ctx.steps >= MAX_PHYS_STAR_STEPS {
		return
	}
	ctx.depth += 1
	defer ctx.depth -= 1
	ctx.steps += 1

	// 1. Prefer resolved physical target file when it is an external module.
	if target_file_id, has_edge := program_binder_get_module_edge(pb, from_file, specifier); has_edge {
		tf := get_file(pb, target_file_id)
		if tf != nil && tf.module_symbol != SYMBOL_ID_NONE {
			st := ctx.file_state[target_file_id]
			if (st & 4) != 0 {
				return // cycle guard
			}
			// Skip already-completed diamond subtrees when no intermediate module shadows keys.
			if len(ctx.shadow_tbls) == 0 {
				if is_type_only {
					if (st & 3) != 0 {
						return
					}
				} else if (st & 1) != 0 {
					return
				}
			}

			ctx.file_state[target_file_id] = st | 4
			defer ctx.file_state[target_file_id] &= ~u8(4)

			mod_sym := get_symbol(pb, get_canonical_symbol(pb, tf.module_symbol))
			mod_exports := mod_sym.exports if mod_sym != nil else SYMBOL_TABLE_ID_NONE
			any_shadowed := false
			if mod_exports != SYMBOL_TABLE_ID_NONE {
				any_shadowed = _record_physical_star_export_table(pb, mod_exports, is_type_only, ctx)
			}

			pushed_shadow := false
			if mod_exports != SYMBOL_TABLE_ID_NONE && len(symbol_table_pool_entries(&pb.tables, mod_exports)) > 0 && len(ctx.shadow_tbls) < cap(ctx.shadow_tbls) {
				append(&ctx.shadow_tbls, mod_exports)
				pushed_shadow = true
			}
			defer if pushed_shadow {
				_ = pop(&ctx.shadow_tbls)
			}

			for sub_se in tf.star_exports {
				if sub_se.owner_sym != SYMBOL_ID_NONE || len(sub_se.specifier) == 0 {
					continue
				}
				_collect_physical_star_target(pb, target_file_id, sub_se.specifier, is_type_only || sub_se.is_type_only, ctx)
			}

			if !any_shadowed && len(ctx.shadow_tbls) == (1 if pushed_shadow else 0) {
				done_bit := u8(2) if is_type_only else u8(1)
				ctx.file_state[target_file_id] |= done_bit
			}
			return
		}
	}

	// 2. Fallback to ambient module target (`declare module "specifier" { ... }`).
	amb_id := get_ambient_module(pb, specifier)
	if amb_id == SYMBOL_ID_NONE {
		return
	}
	amb_sym := get_symbol(pb, amb_id)
	if amb_sym != nil && amb_sym.exports != SYMBOL_TABLE_ID_NONE {
		_ = _record_physical_star_export_table(pb, amb_sym.exports, is_type_only, ctx)
	}
}

@(private = "file", require_results)
_is_builtin_virtual_prelude_file :: proc "contextless" (f: ^File_Bind_Result) -> bool {
	if f == nil || f.sf == nil {
		return false
	}
	p := f.sf.path
	return len(p) >= 7 && p[:7] == "<mimir-"
}

@(private = "file", require_results)
_register_ambient_module :: proc(pb: ^Program_Binder, specifier: string, sym_id: Symbol_Id) -> mem.Allocator_Error {
	spec_atom, i_err := _pb_intern_copy(pb, specifier)
	if i_err != nil {
		return i_err
	}
	if existing_id, found := symbol_table_pool_get(&pb.tables, pb.ambient_modules, spec_atom); found {
		return _merge_symbols(pb, existing_id, sym_id)
	}
	return symbol_table_pool_set(&pb.tables, pb.ambient_modules, spec_atom, sym_id)
}

@(private = "file", require_results)
_merge_symbol_tables :: proc(
	pb: ^Program_Binder,
	dst_table: Symbol_Table_Id,
	src_table: Symbol_Table_Id,
	new_parent: Symbol_Id,
) -> mem.Allocator_Error {
	if dst_table == SYMBOL_TABLE_ID_NONE || src_table == SYMBOL_TABLE_ID_NONE || dst_table == src_table {
		return nil
	}
	// Snapshot count first because dst_table is distinct from src_table.
	src_entries := symbol_table_pool_entries(&pb.tables, src_table)
	for idx in 0 ..< len(src_entries) {
		// Re-fetch slice in case pool.tables grew during recursive merge.
		entry := symbol_table_pool_entries(&pb.tables, src_table)[idx]
		src_sym_id := get_canonical_symbol(pb, entry.sym)
		if src_sym_id == SYMBOL_ID_NONE {
			continue
		}
		if dst_existing, found := symbol_table_pool_get(&pb.tables, dst_table, entry.key); found {
			if err := _merge_symbols(pb, dst_existing, src_sym_id); err != nil {
				return err
			}
		} else {
			if err := symbol_table_pool_set(&pb.tables, dst_table, entry.key, src_sym_id); err != nil {
				return err
			}
			if new_parent != SYMBOL_ID_NONE {
				if sym := get_symbol(pb, src_sym_id); sym != nil && sym.parent == SYMBOL_ID_NONE {
					sym.parent = new_parent
				}
			}
		}
	}
	return nil
}

@(private = "file", require_results)
_merge_symbols :: proc(pb: ^Program_Binder, target_id_in, source_id_in: Symbol_Id) -> mem.Allocator_Error {
	target_id := get_canonical_symbol(pb, target_id_in)
	source_id := get_canonical_symbol(pb, source_id_in)
	if target_id == SYMBOL_ID_NONE || source_id == SYMBOL_ID_NONE || target_id == source_id {
		return nil
	}

	target := get_symbol(pb, target_id)
	source := get_symbol(pb, source_id)
	if target == nil || source == nil {
		return nil
	}

	if !check_symbol_flags_can_merge(target.flags, source.flags) {
		_emit_cross_file_duplicate(pb, target, source)
		return nil
	}

	// TS2434 cross-file check: non-ambient instantiated namespace cannot merge with a
	// non-ambient class or function in a different file.
	if pb.diags != nil &&
		((.Value_Module in target.flags && (.Class in source.flags || .Function in source.flags)) ||
			(.Value_Module in source.flags && (.Class in target.flags || .Function in target.flags))) {
		_check_cross_file_namespace_merge(pb, target, source)
	}

	target_was_shorthand := .Shorthand_Ambient_Module in target.flags
	source_was_shorthand := .Shorthand_Ambient_Module in source.flags
	target.flags |= source.flags
	if (target_was_shorthand || source_was_shorthand) && (!target_was_shorthand || !source_was_shorthand) {
		target.flags -= {.Shorthand_Ambient_Module}
	}
	if target.value_declaration == NODE_REF_NONE && source.value_declaration != NODE_REF_NONE {
		target.value_declaration = source.value_declaration
	}
	// O(1) intrusive linked-list splice preserving exact declaration order.
	if source.first_decl != NODE_REF_NONE {
		if target.first_decl == NODE_REF_NONE {
			target.first_decl = source.first_decl
			target.extra_decl_head = source.extra_decl_head
			target.extra_decl_tail = source.extra_decl_tail
		} else {
			node_idx := u32(len(pb.extra_decls))
			if _, err := append(&pb.extra_decls, Extra_Decl_Node{
				ref  = source.first_decl,
				next = source.extra_decl_head,
			}); err != nil {
				return err
			}
			if target.extra_decl_head == 0 {
				target.extra_decl_head = node_idx
			} else {
				pb.extra_decls[target.extra_decl_tail].next = node_idx
			}
			if source.extra_decl_tail != 0 {
				target.extra_decl_tail = source.extra_decl_tail
			} else {
				target.extra_decl_tail = node_idx
			}
		}
		source.extra_decl_head = 0
		source.extra_decl_tail = 0
	}

	src_members := source.members
	tgt_members := target.members
	src_exports := source.exports
	tgt_exports := target.exports

	// Point source to canonical target before merging children to guard against cycles.
	source.merged_into = target_id

	if src_members != SYMBOL_TABLE_ID_NONE {
		if tgt_members == SYMBOL_TABLE_ID_NONE {
			pb.symbols[target_id].members = src_members
		} else if err := _merge_symbol_tables(pb, tgt_members, src_members, target_id); err != nil {
			return err
		}
	}

	if src_exports != SYMBOL_TABLE_ID_NONE {
		if tgt_exports == SYMBOL_TABLE_ID_NONE {
			pb.symbols[target_id].exports = src_exports
		} else if err := _merge_symbol_tables(pb, tgt_exports, src_exports, target_id); err != nil {
			return err
		}
	}

	return nil
}

@(private = "file")
_check_cross_file_namespace_merge :: proc(pb: ^Program_Binder, target, source: ^Check_Symbol) {
	ns_sym := target if .Value_Module in target.flags else source
	cf_sym := source if ns_sym == target else target

	has_non_ambient_cf := false
	cf_file := FILE_ID_NONE
	cf_it := symbol_decl_iter(pb, cf_sym)
	for ref in symbol_decl_next(&cf_it) {
		f := get_file(pb, ref.file)
		if f == nil || f.is_declaration_file || ref.node == syntax.NODE_ID_NONE || int(ref.node) >= len(f.nodes) {
			continue
		}
		#partial switch d in f.nodes[ref.node] {
		case ^ast.Class_Node:
			if d != nil && (.Declare not_in d.flags) {
				has_non_ambient_cf = true
				cf_file = ref.file
			}
		case ^ast.Function_Node:
			if d != nil && (.Declare not_in d.flags) {
				has_non_ambient_cf = true
				cf_file = ref.file
			}
		}
		if has_non_ambient_cf {
			break
		}
	}
	if !has_non_ambient_cf {
		return
	}

	ns_it := symbol_decl_iter(pb, ns_sym)
	for ref in symbol_decl_next(&ns_it) {
		if ref.file == cf_file {
			continue
		}
		f := get_file(pb, ref.file)
		if f == nil || f.is_declaration_file || ref.node == syntax.NODE_ID_NONE || int(ref.node) >= len(f.nodes) {
			continue
		}
		if md, is_md := f.nodes[ref.node].(^ast.Ts_Module_Declaration); is_md && md != nil {
			if !md.declare && _is_namespace_instantiated(md, f.nodes, f.parents) {
				src_id := f.sf.id if f.sf != nil else sp.SOURCE_ID_NONE
				diag.bag_push(pb.diags, diag.Diagnostic{
					span      = md.span,
					source_id = src_id,
					code      = diag.DIAG_T_INVALID_NAMESPACE,
					severity  = .Error,
					tag       = "namespace_cross_file_merge",
					found     = str.interner_str(&pb.interner, ns_sym.name),
				})
			}
		}
	}
}

@(private = "file")
_emit_cross_file_duplicate :: proc(pb: ^Program_Binder, target, source: ^Check_Symbol) {
	if pb.diags == nil {
		return
	}
	err_span := sp.SPAN_NONE
	err_src := sp.SOURCE_ID_NONE
	if symbol_has_decls(source) {
		ref := source.first_decl
		err_span, err_src = _node_ref_span_and_source(pb, ref)
	}

	labels: []diag.Diag_Label
	if symbol_has_decls(target) {
		prev_span, prev_src := _node_ref_span_and_source(pb, target.first_decl)
		if prev_span != sp.SPAN_NONE {
			lbls, l_err := make([]diag.Diag_Label, 1, arena.allocator(&pb.arena))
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

	diag.bag_push(pb.diags, diag.Diagnostic{
		span      = err_span,
		source_id = err_src,
		code      = diag.DIAG_T_DUPLICATE_IDENTIFIER,
		severity  = .Error,
		tag       = "duplicate_identifier",
		found     = str.interner_str(&pb.interner, source.name),
		labels    = labels,
	})
}

@(private = "file", require_results)
_node_ref_span_and_source :: proc(pb: ^Program_Binder, ref: Node_Ref) -> (sp.Span, sp.Source_Id) {
	f := get_file(pb, ref.file)
	if f == nil {
		return sp.SPAN_NONE, sp.SOURCE_ID_NONE
	}
	src_id := f.sf.id if f.sf != nil else sp.SOURCE_ID_NONE
	if ref.node == syntax.NODE_ID_NONE || int(ref.node) >= len(f.nodes) {
		return sp.SPAN_NONE, src_id
	}
	return ast.node_span(f.nodes[ref.node]), src_id
}

// =============================================================================
// Public Query & Resolution APIs
// =============================================================================

@(private = "file", cold, require_results)
_canonicalize_symbol_slow :: #force_no_inline proc "contextless" (
	syms: [^]Check_Symbol,
	syms_len: int,
	start_id: Symbol_Id,
) -> Symbol_Id {
	cur := start_id
	for _ in 0 ..< 64 {
		next := syms[cur].merged_into
		if next == SYMBOL_ID_NONE || next == cur || int(next) >= syms_len {
			return cur
		}
		cur = next
	}
	return cur
}

// Return canonical Symbol_Id after following any cross-file `merged_into` chain.
@(require_results)
get_canonical_symbol :: #force_inline proc "contextless" (pb: ^Program_Binder, sym_id: Symbol_Id) -> Symbol_Id {
	if pb == nil || sym_id == SYMBOL_ID_NONE || int(sym_id) >= len(pb.symbols) {
		return SYMBOL_ID_NONE
	}
	syms := raw_data(pb.symbols)
	next := syms[sym_id].merged_into
	if intrinsics.likely(next == SYMBOL_ID_NONE) {
		return sym_id
	}
	return _canonicalize_symbol_slow(syms, len(pb.symbols), sym_id)
}

// Return pointer to Check_Symbol for sym_id (without canonicalizing), or nil if NONE/OOB.
@(require_results)
get_symbol :: #force_inline proc "contextless" (pb: ^Program_Binder, sym_id: Symbol_Id) -> ^Check_Symbol {
	if pb == nil || sym_id == SYMBOL_ID_NONE || int(sym_id) >= len(pb.symbols) {
		return nil
	}
	return &pb.symbols[sym_id]
}

// Return pointer to File_Bind_Result for file_id, or nil if NONE/OOB.
@(require_results)
get_file :: #force_inline proc "contextless" (pb: ^Program_Binder, file_id: File_Id) -> ^File_Bind_Result {
	if pb == nil || file_id == FILE_ID_NONE || int(file_id) >= len(pb.files) {
		return nil
	}
	return &pb.files[file_id]
}

// Look up an ambient module symbol by specifier string (e.g. "lodash").
@(require_results)
get_ambient_module :: proc(pb: ^Program_Binder, specifier: string) -> Symbol_Id {
	if pb == nil {
		return SYMBOL_ID_NONE
	}
	atom, ok := str.interner_lookup(&pb.interner, specifier)
	if !ok {
		return SYMBOL_ID_NONE
	}
	sym_id, found := symbol_table_pool_get(&pb.tables, pb.ambient_modules, atom)
	if !found {
		return SYMBOL_ID_NONE
	}
	return get_canonical_symbol(pb, sym_id)
}

@(private = "file", require_results)
_resolve_table_get :: #force_inline proc "contextless" (
	tables: [^]Symbol_Table,
	tables_len: int,
	id: Symbol_Table_Id,
	key: str.Atom,
	hash_mul: u32,
) -> (Symbol_Id, bool) {
	if id == SYMBOL_TABLE_ID_NONE || int(id) >= tables_len {
		return SYMBOL_ID_NONE, false
	}
	return _symbol_table_get_hashed(&tables[id], key, hash_mul)
}

@(private = "file", require_results)
_resolve_match_symbol :: #force_inline proc "contextless" (
	syms: [^]Check_Symbol,
	syms_len: int,
	sym_id: Symbol_Id,
	meaning: Check_Symbol_Flags,
) -> Symbol_Id {
	if sym_id == SYMBOL_ID_NONE || int(sym_id) >= syms_len {
		return SYMBOL_ID_NONE
	}
	canon := sym_id
	sym := &syms[canon]
	if intrinsics.unlikely(sym.merged_into != SYMBOL_ID_NONE) {
		canon = _canonicalize_symbol_slow(syms, syms_len, canon)
		sym = &syms[canon]
	}
	if _symbol_matches_meaning(sym, meaning) {
		return canon
	}
	return SYMBOL_ID_NONE
}

@(private = "file", require_results)
_resolve_canonical_ptr :: #force_inline proc "contextless" (
	syms: [^]Check_Symbol,
	syms_len: int,
	sym_id: Symbol_Id,
) -> ^Check_Symbol {
	if sym_id == SYMBOL_ID_NONE || int(sym_id) >= syms_len {
		return nil
	}
	sym := &syms[sym_id]
	if intrinsics.unlikely(sym.merged_into != SYMBOL_ID_NONE) {
		canon := _canonicalize_symbol_slow(syms, syms_len, sym_id)
		return &syms[canon]
	}
	return sym
}

// Lexical name resolution walking pre-compressed `scopes[]` -> `locals` / container `exports` -> `globals`
// filtered by TypeScript Value / Type / Namespace meaning flags.
@(require_results)
resolve_name :: proc "contextless" (
	pb: ^Program_Binder,
	file_id: File_Id,
	node_id: syntax.Node_Id,
	name: str.Atom,
	meaning: Check_Symbol_Flags = SYMBOL_ALL_MASK,
) -> Symbol_Id {
	if pb == nil || name == str.ATOM_EMPTY || name == str.ATOM_NONE {
		return SYMBOL_ID_NONE
	}

	tables_ptr := raw_data(pb.tables.tables)
	tables_len := len(pb.tables.tables)
	syms_ptr := raw_data(pb.symbols)
	syms_len := len(pb.symbols)
	hash_mul := u32(name) * FIB_HASH_32

	f := get_file(pb, file_id)
	// Detect whether `node_id` is a qualified (`C.type`) vs unqualified (`B`) type reference.
	is_qualified_type_ref := false
	is_unqualified_type_ref := false
	if f != nil && node_id != syntax.NODE_ID_NONE && int(node_id) < len(f.nodes) &&
		meaning == (SYMBOL_TYPE_MASK | SYMBOL_NAMESPACE_MASK | {.Alias}) {
		if tref, is_tref := f.nodes[node_id].(^ast.Ts_Type_Reference); is_tref && tref != nil {
			if tref.qualified != nil {
				is_qualified_type_ref = true
			} else {
				is_unqualified_type_ref = true
			}
		}
	}

	if f != nil && node_id != syntax.NODE_ID_NONE && int(node_id) < len(f.node_scope) {
		scopes_ptr := raw_data(f.scopes)
		scopes_len := len(f.scopes)
		sc_idx := raw_data(f.node_scope)[node_id]
		for sc_idx != 0 && int(sc_idx) < scopes_len {
			sc := scopes_ptr[sc_idx]

			// 1. Check lexical locals of this scope.
			local_fallback := SYMBOL_ID_NONE
			if sc.locals != SYMBOL_TABLE_ID_NONE {
				if sym_id, ok := _resolve_table_get(tables_ptr, tables_len, sc.locals, name, hash_mul); ok {
					if matched := _resolve_match_symbol(syms_ptr, syms_len, sym_id, meaning); matched != SYMBOL_ID_NONE {
						msym := &syms_ptr[matched]
						if is_qualified_type_ref && (msym.flags & (SYMBOL_NAMESPACE_MASK | {.Alias})) == {} {
							// Qualified type name `C.type` cannot resolve its left container to a pure
							// class/interface/type-alias/type-parameter (e.g. `class C { prop: C.type }`
							// with outer `namespace C`). Continue walking enclosing scopes!
						} else if is_unqualified_type_ref && sc.exports_sym != SYMBOL_ID_NONE &&
							(msym.flags & (SYMBOL_TYPE_MASK | {.Alias})) == {} {
							// Unqualified type name `B` inside `namespace A { export interface B {} namespace B {} }`:
							// check `cont.exports` in this same scope first for a type symbol before falling back.
							local_fallback = matched
						} else {
							return matched
						}
					}
				}
			}

			// 2. Check container exports on modules & namespaces (including merged namespace exports).
			if sc.exports_sym != SYMBOL_ID_NONE {
				// `default` is an export slot name on external/ambient modules, never a local lexical identifier (TS2304).
				is_default_on_module := name == str.ATOM_DEFAULT &&
					(sc.exports_sym == f.module_symbol || len(f.ambient_modules) > 0)
				if !is_default_on_module {
					if cont := _resolve_canonical_ptr(syms_ptr, syms_len, sc.exports_sym); cont != nil && cont.exports != SYMBOL_TABLE_ID_NONE {
						if sym_id, ok := _resolve_table_get(tables_ptr, tables_len, cont.exports, name, hash_mul); ok {
							// Do not leak star-exported or `export = <Namespace>` materialized symbols
							// into a module's own lexical scope (`export *` / `export =` only export externally).
							// Inside a module augmentation (`sc.exports_sym != cont.id`), allow resolving
							// augmented/re-exported symbols of the target module (`moduleAugmentationDoesInterfaceMergeOfReexport.ts`).
							is_foreign_star_export := false
							if intrinsics.unlikely(
								(sc.exports_sym == f.module_symbol && (len(f.star_exports) > 0 || f.export_assignment != SYMBOL_ID_NONE)) ||
								(len(f.ambient_modules) > 0 && sc.exports_sym != f.module_symbol),
							) {
								if sym_ptr := _resolve_canonical_ptr(syms_ptr, syms_len, sym_id); sym_ptr != nil {
									p := sym_ptr.parent
									if p != SYMBOL_ID_NONE && int(p) < syms_len && syms_ptr[p].merged_into != SYMBOL_ID_NONE {
										p = _canonicalize_symbol_slow(syms_ptr, syms_len, p)
									}
									if sc.exports_sym == f.module_symbol {
										if p != cont.id {
											is_foreign_star_export = true
										}
									} else if sc.exports_sym == cont.id && p != SYMBOL_ID_NONE && p != cont.id {
										is_foreign_star_export = true
									}
								}
							}
							if !is_foreign_star_export {
								// Inside a merged namespace (`class C { static x } namespace C {}` or
								// `enum E { a } namespace E {}`), class static members and enum members
								// are NOT visible as unqualified lexical identifiers (TS2304).
								sym_ptr := _resolve_canonical_ptr(syms_ptr, syms_len, sym_id)
								if sym_ptr != nil {
									eff_flags := sym_ptr.flags
									if (.Static in eff_flags) || (.Enum_Member in eff_flags) {
										eff_flags -= {.Property, .Method, .Get_Accessor, .Set_Accessor, .Enum_Member}
									}
									if (eff_flags & meaning) != {} ||
										((.Alias in eff_flags) && _symbol_matches_meaning(sym_ptr, meaning)) {
										if !(is_qualified_type_ref && (eff_flags & (SYMBOL_NAMESPACE_MASK | {.Alias})) == {}) {
											return sym_ptr.id
										}
									}
								}
							}
						}
					}
				}
			}

			if local_fallback != SYMBOL_ID_NONE {
				return local_fallback
			}

			sc_idx = sc.parent
		}
	}

	// 3. Fallback to merged program globals.
	if sym_id, ok := _resolve_table_get(tables_ptr, tables_len, pb.globals, name, hash_mul); ok {
		return _resolve_match_symbol(syms_ptr, syms_len, sym_id, meaning)
	}
	// 4. Fallback to UMD `export as namespace` globals (all meanings in scripts; type/namespace in modules).
	if intrinsics.unlikely(pb.umd_globals != SYMBOL_TABLE_ID_NONE) {
		is_value_lookup := (meaning & Check_Symbol_Flags{.Function_Scoped_Variable, .Block_Scoped_Variable, .Function, .Export_Value}) != {}
		if f == nil || !f.is_external_module || !is_value_lookup {
			if sym_id, ok := _resolve_table_get(tables_ptr, tables_len, pb.umd_globals, name, hash_mul); ok {
				return _resolve_match_symbol(syms_ptr, syms_len, sym_id, meaning)
			}
		}
	}
	return SYMBOL_ID_NONE
}

@(private = "file")
MAX_LINK_RESOLVE_DEPTH :: 64

@(private = "file")
MAX_LINK_RESOLVE_STEPS :: 512

@(private = "file")
_Resolve_State :: struct {
	visited_files:           [dynamic; 64]File_Id,
	visited_syms:            [dynamic; 64]Symbol_Id,
	depth:                   int,
	steps:                   int,
	allow_synthetic_default: bool,
	crossed_type_only:       bool,
	hit_cycle:               bool,
}

// Return true iff resolving `sym_id` as an alias encounters a direct or indirect alias cycle (TS2303).
@(require_results)
resolve_alias_is_circular :: proc(
	pb: ^Program_Binder,
	sym_id: Symbol_Id,
	allow_synthetic_default: bool = false,
) -> bool {
	if pb == nil || sym_id == SYMBOL_ID_NONE {
		return false
	}
	state := _Resolve_State{
		allow_synthetic_default = allow_synthetic_default,
	}
	_, _ = _resolve_alias_rec(pb, sym_id, &state)
	return state.hit_cycle
}

// Exported helper for program-level isolatedModules checks (excluding const-enum-only namespaces).
@(require_results)
namespace_decl_is_instantiated :: proc "contextless" (
	decl: ^ast.Ts_Module_Declaration,
	nodes: []ast.Ast_Node = nil,
	parents: []syntax.Node_Id = nil,
) -> bool {
	return _is_namespace_instantiated(decl, nodes, parents, 0, false)
}

// Resolve an exported symbol from `module_file_id` by name, including recursive `export *`
// with cycle protection and ambiguity detection (emitting DIAG_T_AMBIGUOUS_EXPORT_STAR unless frozen or emit_diag == false).
@(require_results)
resolve_module_export :: proc(
	pb: ^Program_Binder,
	module_file_id: File_Id,
	export_name: str.Atom,
	emit_diag: bool = true,
) -> (sym_id: Symbol_Id, ambiguous: bool) {
	if pb == nil {
		return SYMBOL_ID_NONE, false
	}
	state: _Resolve_State
	return _resolve_module_export_rec(pb, module_file_id, export_name, &state, emit_diag && !pb.frozen)
}

@(private = "file", require_results)
_resolve_module_export_rec :: proc(
	pb: ^Program_Binder,
	module_file_id: File_Id,
	export_name: str.Atom,
	state: ^_Resolve_State,
	emit_ambiguity_diag: bool,
) -> (sym_id: Symbol_Id, ambiguous: bool) {
	if state.depth >= MAX_LINK_RESOLVE_DEPTH || state.steps >= MAX_LINK_RESOLVE_STEPS {
		return SYMBOL_ID_NONE, false
	}
	state.depth += 1
	defer state.depth -= 1
	state.steps += 1

	f := get_file(pb, module_file_id)
	if f == nil || f.module_symbol == SYMBOL_ID_NONE {
		return SYMBOL_ID_NONE, false
	}

	for v in state.visited_files {
		if v == module_file_id {
			return SYMBOL_ID_NONE, false
		}
	}
	if len(state.visited_files) >= cap(state.visited_files) {
		return SYMBOL_ID_NONE, false
	}
	append(&state.visited_files, module_file_id)
	defer _ = pop(&state.visited_files)

	// 1. Direct export on this module symbol.
	mod_sym := get_symbol(pb, get_canonical_symbol(pb, f.module_symbol))
	if mod_sym != nil && mod_sym.exports != SYMBOL_TABLE_ID_NONE {
		if direct, ok := symbol_table_pool_get(&pb.tables, mod_sym.exports, export_name); ok {
			return get_canonical_symbol(pb, direct), false
		}
	}

	// 1b. Named export synthesis from `export = <Namespace>` / `export = <Fn & Namespace>`
	// (e.g. `@types/react/index.d.ts`: `export = React; declare namespace React { ... }`).
	if export_name != str.ATOM_DEFAULT && f.export_assignment != SYMBOL_ID_NONE {
		if eq_target_id := _resolve_export_assignment_target(pb, f.export_assignment, state); eq_target_id != SYMBOL_ID_NONE {
			if eq_target := get_symbol(pb, eq_target_id); eq_target != nil && eq_target.exports != SYMBOL_TABLE_ID_NONE {
				if exp_id, ok := symbol_table_pool_get(&pb.tables, eq_target.exports, export_name); ok {
					return get_canonical_symbol(pb, exp_id), false
				}
			}
		}
	}

	// 2. ES modules spec: `export *` never re-exports `default`.
	// Under `allowSyntheticDefaultImports` / `esModuleInterop`, `default` falls back to
	// `export =` (or the module namespace symbol for `.d.ts` files with named exports),
	// EXCEPT for explicit ESM files (`.mts`, `.d.mts`, `.mjs`), which never synthesize `default`.
	if export_name == str.ATOM_DEFAULT {
		if (pb.allow_synthetic_default || state.allow_synthetic_default) && !_is_explicit_esm_file_path(f.sf.path if f.sf != nil else "") {
			if f.export_assignment != SYMBOL_ID_NONE {
				return get_canonical_symbol(pb, f.export_assignment), false
			}
			if f.is_declaration_file && f.module_symbol != SYMBOL_ID_NONE {
				return get_canonical_symbol(pb, f.module_symbol), false
			}
		}
		return SYMBOL_ID_NONE, false
	}

	// 3. Search `export * from "..."` edges.
	found_raw := SYMBOL_ID_NONE
	found_resolved := SYMBOL_ID_NONE
	for se in f.star_exports {
		if se.owner_sym != SYMBOL_ID_NONE {
			continue
		}
		candidate := SYMBOL_ID_NONE
		prev_type_only := state.crossed_type_only
		if target_file_id, has_edge := program_binder_get_module_edge(pb, module_file_id, se.specifier); has_edge {
			sub_sym, sub_amb := _resolve_module_export_rec(pb, target_file_id, export_name, state, false)
			if sub_amb {
				if emit_ambiguity_diag {
					_emit_ambiguous_export_star(pb, f, se.span, export_name)
				}
				return SYMBOL_ID_NONE, true
			}
			candidate = sub_sym
		} else if amb_mod := get_ambient_module(pb, se.specifier); amb_mod != SYMBOL_ID_NONE {
			if amb_sym := get_symbol(pb, amb_mod); amb_sym != nil && amb_sym.exports != SYMBOL_TABLE_ID_NONE {
				if exp_id, ok := symbol_table_pool_get(&pb.tables, amb_sym.exports, export_name); ok {
					candidate = get_canonical_symbol(pb, exp_id)
				}
			}
		}

		if candidate == SYMBOL_ID_NONE {
			state.crossed_type_only = prev_type_only
			continue
		}
		if se.is_type_only {
			state.crossed_type_only = true
		}

		// Compare resolved targets so diamond `export *` pointing to the same original binding is NOT ambiguous.
		resolved_cand, res_ok := _resolve_alias_rec(pb, candidate, state)
		effective_cand := resolved_cand if res_ok else candidate
		if found_raw == SYMBOL_ID_NONE {
			found_raw = candidate
			found_resolved = effective_cand
		} else if effective_cand != found_resolved {
			if emit_ambiguity_diag {
				_emit_ambiguous_export_star(pb, f, se.span, export_name)
			}
			return SYMBOL_ID_NONE, true
		}
	}

	return found_raw, false
}

@(private = "file", require_results)
_is_explicit_esm_file_path :: proc "contextless" (path: string) -> bool {
	n := len(path)
	if n >= 4 {
		s := path[n - 4:]
		if s == ".mts" || s == ".mjs" || s == ".MTS" || s == ".MJS" {
			return true
		}
	}
	return false
}

@(private = "file")
_emit_ambiguous_export_star :: proc(pb: ^Program_Binder, f: ^File_Bind_Result, span: sp.Span, export_name: str.Atom) {
	if pb.diags == nil || pb.frozen {
		return
	}
	src_id := f.sf.id if f.sf != nil else sp.SOURCE_ID_NONE
	diag.bag_push(pb.diags, diag.Diagnostic{
		span      = span,
		source_id = src_id,
		code      = diag.DIAG_T_AMBIGUOUS_EXPORT_STAR,
		severity  = .Error,
		tag       = "ambiguous_export_star",
		found     = str.interner_str(&pb.interner, export_name),
	})
}

// Resolve an import / re-export / `export =` / `import x = ...` alias chain to its
// canonical non-alias target symbol with full cycle detection.
// When `allow_synthetic_default` is true (esModuleInterop / allowSyntheticDefaultImports),
// default imports fall back to `export =` when no explicit `"default"` export exists.
@(require_results)
resolve_alias :: proc(
	pb: ^Program_Binder,
	sym_id: Symbol_Id,
	allow_synthetic_default: bool = false,
) -> (Symbol_Id, bool) {
	if pb == nil || sym_id == SYMBOL_ID_NONE {
		return SYMBOL_ID_NONE, false
	}
	state := _Resolve_State{
		allow_synthetic_default = allow_synthetic_default,
	}
	return _resolve_alias_rec(pb, sym_id, &state)
}

@(private = "file", require_results)
_resolve_alias_rec :: proc(
	pb: ^Program_Binder,
	sym_id: Symbol_Id,
	state: ^_Resolve_State,
) -> (Symbol_Id, bool) {
	if state.depth >= MAX_LINK_RESOLVE_DEPTH || state.steps >= MAX_LINK_RESOLVE_STEPS {
		return SYMBOL_ID_NONE, false
	}
	state.depth += 1
	defer state.depth -= 1

	base_syms := len(state.visited_syms)
	defer for len(state.visited_syms) > base_syms {
		_ = pop(&state.visited_syms)
	}

	cur := get_canonical_symbol(pb, sym_id)

	for _ in 0 ..< MAX_LINK_RESOLVE_DEPTH {
		if state.steps >= MAX_LINK_RESOLVE_STEPS {
			return SYMBOL_ID_NONE, false
		}
		state.steps += 1

		sym := get_symbol(pb, cur)
		if sym == nil {
			return SYMBOL_ID_NONE, false
		}
		if .Alias not_in sym.flags || symbol_alias_kind(pb, sym) == .None {
			return cur, true
		}
		if symbol_is_type_only_alias(sym) {
			state.crossed_type_only = true
		}

		for v in state.visited_syms {
			if v == cur {
				state.hit_cycle = true
				return SYMBOL_ID_NONE, false
			}
		}
		if len(state.visited_syms) >= cap(state.visited_syms) {
			return SYMBOL_ID_NONE, false
		}
		append(&state.visited_syms, cur)

		next := _resolve_alias_step(pb, sym, state)
		if next == SYMBOL_ID_NONE {
			return SYMBOL_ID_NONE, false
		}
		cur = get_canonical_symbol(pb, next)
	}
	return SYMBOL_ID_NONE, false
}

@(private = "file", require_results)
_resolve_alias_step :: proc(pb: ^Program_Binder, sym: ^Check_Symbol, state: ^_Resolve_State) -> Symbol_Id {
	info := symbol_alias_info(pb, sym)
	if info == nil {
		return sym.id
	}
	switch info.kind {
	case .None:
		return sym.id

	case .Named_Import, .Re_Export:
		allow_def := info.export_name == str.ATOM_DEFAULT && (pb.allow_synthetic_default || state.allow_synthetic_default)
		return _lookup_external_export(pb, info.file, info.specifier, info.export_name, state, allow_def)

	case .Default_Import:
		return _lookup_external_export(pb, info.file, info.specifier, info.export_name, state, pb.allow_synthetic_default || state.allow_synthetic_default)

	case .Namespace_Import:
		// Under classic TypeScript (`esModuleInterop: false`), `import * as X from "mod"` targeting
		// a CJS module with `export = Target` aliases `Target` directly (preserving both type & value
		// meanings, e.g. `transformNestedGeneratorsWithTry.ts`). Under `esModuleInterop: true`, it
		// resolves to the module namespace object (which exposes `.default` and copied properties).
		return _lookup_external_module_symbol(pb, info.file, info.specifier, !pb.es_module_interop)

	case .Namespace_Export:
		return _lookup_external_module_symbol(pb, info.file, info.specifier, false)

	case .Require_Import:
		return _lookup_external_module_symbol(pb, info.file, info.specifier, true)

	case .Local_Export:
		f := get_file(pb, info.file)
		if f == nil || f.program == nil {
			return SYMBOL_ID_NONE
		}
		// TS2661: `export { X }` inside an external module or ambient external module (`declare module "m"`)
		// can ONLY reference a declaration local to that module. Inside an internal `declare namespace NS`,
		// however, `export { X }` CAN reference outer-scope declarations (`namespacesWithTypeAliasOnlyExportsMerge.ts`).
		if sym.parent != SYMBOL_ID_NONE && sym.parent != f.module_symbol {
			pmod := get_symbol(pb, get_canonical_symbol(pb, sym.parent))
			is_ambient_external_mod := false
			if pmod != nil && symbol_has_decls(pmod) && pmod.first_decl.file == info.file && int(pmod.first_decl.node) < len(f.nodes) {
				if md, is_md := f.nodes[pmod.first_decl.node].(^ast.Ts_Module_Declaration); is_md && md != nil {
					if _, is_str := md.name.(^ast.String_Literal); is_str {
						is_ambient_external_mod = true
					}
				}
			}
			if pmod != nil {
				if symbol_has_decls(pmod) && pmod.first_decl.file == info.file && int(pmod.first_decl.node) < len(f.node_locals) {
					if locals := f.node_locals[pmod.first_decl.node]; locals != SYMBOL_TABLE_ID_NONE {
						if found, ok := symbol_table_pool_get(&pb.tables, locals, info.export_name); ok {
							canon := get_canonical_symbol(pb, found)
							if canon != sym.id {
								return canon
							}
						}
					}
				}
				if pmod.exports != SYMBOL_TABLE_ID_NONE {
					if found, ok := symbol_table_pool_get(&pb.tables, pmod.exports, info.export_name); ok {
						canon := get_canonical_symbol(pb, found)
						if canon != sym.id {
							return canon
						}
					}
				}
			}
			if is_ambient_external_mod {
				return SYMBOL_ID_NONE
			}
			// Internal `declare namespace`: fall through to enclosing scopes & globals.
			if symbol_has_decls(sym) {
				cur_node := sym.first_decl.node
				for steps := 0; steps < 64 && cur_node != syntax.NODE_ID_NONE && int(cur_node) < len(f.parents); steps += 1 {
					parent_node := f.parents[cur_node]
					if parent_node == syntax.NODE_ID_NONE || int(parent_node) >= len(f.node_locals) {
						break
					}
					if locals := f.node_locals[parent_node]; locals != SYMBOL_TABLE_ID_NONE {
						if found, ok := symbol_table_pool_get(&pb.tables, locals, info.export_name); ok {
							canon := get_canonical_symbol(pb, found)
							if canon != sym.id {
								return canon
							}
						}
					}
					cur_node = parent_node
				}
			}
			if f.module_symbol != SYMBOL_ID_NONE {
				if mod := get_symbol(pb, get_canonical_symbol(pb, f.module_symbol)); mod != nil && mod.exports != SYMBOL_TABLE_ID_NONE {
					if found, ok := symbol_table_pool_get(&pb.tables, mod.exports, info.export_name); ok {
						canon := get_canonical_symbol(pb, found)
						if canon != sym.id {
							return canon
						}
					}
				}
			}
			if found, ok := symbol_table_pool_get(&pb.tables, pb.globals, info.export_name); ok {
				canon := get_canonical_symbol(pb, found)
				if canon != sym.id {
					return canon
				}
			}
			return SYMBOL_ID_NONE
		}
		if locals := f.node_locals[f.program.id]; locals != SYMBOL_TABLE_ID_NONE {
			if found, ok := symbol_table_pool_get(&pb.tables, locals, info.export_name); ok {
				canon := get_canonical_symbol(pb, found)
				if canon != sym.id {
					return canon
				}
			}
		}
		if f.module_symbol != SYMBOL_ID_NONE {
			if mod := get_symbol(pb, get_canonical_symbol(pb, f.module_symbol)); mod != nil && mod.exports != SYMBOL_TABLE_ID_NONE {
				if found, ok := symbol_table_pool_get(&pb.tables, mod.exports, info.export_name); ok {
					canon := get_canonical_symbol(pb, found)
					if canon != sym.id {
						if fs := get_symbol(pb, canon); fs != nil && get_canonical_symbol(pb, fs.parent) == mod.id {
							return canon
						}
					}
				}
			}
		}
		return SYMBOL_ID_NONE

	case .Default_Export_Ident, .Export_Assignment:
		f := get_file(pb, info.file)
		if f == nil || f.program == nil {
			return SYMBOL_ID_NONE
		}
		// Qualified entity-name `export default A.B` / `export = foo.bar.X` (`export_name == ATOM_NONE`).
		if info.export_name == str.ATOM_NONE && symbol_has_decls(sym) {
			decl_ref := sym.first_decl
			if decl_ref.node != syntax.NODE_ID_NONE && int(decl_ref.node) < len(f.nodes) {
				target_expr: ast.Expr
				#partial switch d in f.nodes[decl_ref.node] {
				case ^ast.Export_Default_Declaration:
					if d != nil {
						if ex, ok := d.declaration.(ast.Expr); ok {
							target_expr = ex
						}
					}
				case ^ast.Ts_Export_Assignment:
					if d != nil {
						target_expr = d.expression
					}
				}
				if target_expr != nil {
					res := _resolve_entity_member_expr(pb, decl_ref.file, decl_ref.node, target_expr, state)
					if res != SYMBOL_ID_NONE && res != sym.id {
						return res
					}
				}
			}
			return SYMBOL_ID_NONE
		}
		// Walk enclosing `node_locals` scopes first (covers both ambient modules
		// `declare module "x" { ... export default/export = foo; }` and top-level Program locals),
		// then parent ambient module exports when inside a nested module block.
		local_cand := SYMBOL_ID_NONE
		if symbol_has_decls(sym) {
			cur_node := sym.first_decl.node
			for steps := 0; steps < 64 && cur_node != syntax.NODE_ID_NONE && int(cur_node) < len(f.parents); steps += 1 {
				parent_node := f.parents[cur_node]
				if parent_node == syntax.NODE_ID_NONE || int(parent_node) >= len(f.node_locals) {
					break
				}
				if locals := f.node_locals[parent_node]; locals != SYMBOL_TABLE_ID_NONE {
					if found, ok := symbol_table_pool_get(&pb.tables, locals, info.export_name); ok {
						canon := get_canonical_symbol(pb, found)
						if canon != sym.id {
							local_cand = canon
							break
						}
					}
				}
				cur_node = parent_node
			}
		}
		if local_cand != SYMBOL_ID_NONE {
			// If `local_cand` is type-only (e.g. non-exported `interface MyFunction`) and
			// `module_symbol.exports` ALSO has an own value export `export const MyFunction`,
			// prefer the value export (`importElisionExportNonExportAndDefault.ts`)!
			if lsym := get_symbol(pb, local_cand); lsym != nil && (lsym.flags & SYMBOL_VALUE_MASK) == {} && f.module_symbol != SYMBOL_ID_NONE {
				if mod := get_symbol(pb, get_canonical_symbol(pb, f.module_symbol)); mod != nil && mod.exports != SYMBOL_TABLE_ID_NONE {
					if exp_id, has_exp := symbol_table_pool_get(&pb.tables, mod.exports, info.export_name); has_exp {
						exp_canon := get_canonical_symbol(pb, exp_id)
						if exp_canon != sym.id && exp_canon != local_cand {
							if esym := get_symbol(pb, exp_canon); esym != nil && get_canonical_symbol(pb, esym.parent) == mod.id && (esym.flags & SYMBOL_VALUE_MASK) != {} {
								return exp_canon
							}
						}
					}
				}
			}
			return local_cand
		}
		if sym.parent != SYMBOL_ID_NONE && sym.parent != f.module_symbol {
			if pmod := get_symbol(pb, get_canonical_symbol(pb, sym.parent)); pmod != nil && pmod.exports != SYMBOL_TABLE_ID_NONE {
				if found, ok := symbol_table_pool_get(&pb.tables, pmod.exports, info.export_name); ok {
					canon := get_canonical_symbol(pb, found)
					if canon != sym.id {
						return canon
					}
				}
			}
		}
		// Check top-level file locals first (avoids self-looping on the export alias itself).
		if locals := f.node_locals[f.program.id]; locals != SYMBOL_TABLE_ID_NONE {
			if found, ok := symbol_table_pool_get(&pb.tables, locals, info.export_name); ok {
				canon := get_canonical_symbol(pb, found)
				if canon != sym.id {
					return canon
				}
			}
		}
		// Fallback to module exports (only own exports, excluding materialized star exports) and globals.
		if f.module_symbol != SYMBOL_ID_NONE {
			if mod := get_symbol(pb, get_canonical_symbol(pb, f.module_symbol)); mod != nil && mod.exports != SYMBOL_TABLE_ID_NONE {
				if found, ok := symbol_table_pool_get(&pb.tables, mod.exports, info.export_name); ok {
					canon := get_canonical_symbol(pb, found)
					if canon != sym.id {
						if fs := get_symbol(pb, canon); fs != nil && get_canonical_symbol(pb, fs.parent) == mod.id {
							return canon
						}
					}
				}
			}
		}
		if found, ok := symbol_table_pool_get(&pb.tables, pb.globals, info.export_name); ok {
			canon := get_canonical_symbol(pb, found)
			if canon != sym.id {
				return canon
			}
		}
		return SYMBOL_ID_NONE

	case .Entity_Import_Equals:
		return _resolve_entity_import_equals(pb, sym, state)
	}
	return SYMBOL_ID_NONE
}

@(private = "file", require_results)
_lookup_external_export :: proc(
	pb: ^Program_Binder,
	from_file: File_Id,
	specifier: string,
	export_name: str.Atom,
	state: ^_Resolve_State,
	fallback_export_assignment: bool,
) -> Symbol_Id {
	if target_file_id, has_edge := program_binder_get_module_edge(pb, from_file, specifier); has_edge {
		sym_id, amb := _resolve_module_export_rec(pb, target_file_id, export_name, state, false)
		if amb {
			return SYMBOL_ID_NONE
		}
		if sym_id != SYMBOL_ID_NONE {
			return sym_id
		}
		if tf := get_file(pb, target_file_id); tf != nil {
			if fallback_export_assignment && tf.export_assignment != SYMBOL_ID_NONE {
				return get_canonical_symbol(pb, tf.export_assignment)
			}
			// If the resolved file is an ambient `.d.ts` script (no `module_symbol` or `export =`,
			// e.g. `node_modules/svelte/types/index.d.ts` declaring `declare module 'svelte'`),
			// fall through to `get_ambient_module(pb, specifier)`.
			if tf.module_symbol != SYMBOL_ID_NONE || tf.export_assignment != SYMBOL_ID_NONE {
				return SYMBOL_ID_NONE
			}
		}
	}
	if amb_mod := get_ambient_module(pb, specifier); amb_mod != SYMBOL_ID_NONE {
		if mod := get_symbol(pb, amb_mod); mod != nil && mod.exports != SYMBOL_TABLE_ID_NONE {
			if exp_id, ok := symbol_table_pool_get(&pb.tables, mod.exports, export_name); ok {
				return get_canonical_symbol(pb, exp_id)
			}
			if eq_atom, ok := str.interner_lookup(&pb.interner, "export="); ok {
				if eq_sym, found := symbol_table_pool_get(&pb.tables, mod.exports, eq_atom); found {
					if fallback_export_assignment {
						return get_canonical_symbol(pb, eq_sym)
					}
					if export_name != str.ATOM_DEFAULT && export_name != eq_atom {
						if eq_target_id := _resolve_export_assignment_target(pb, eq_sym, state); eq_target_id != SYMBOL_ID_NONE {
							if eq_target := get_symbol(pb, eq_target_id); eq_target != nil && eq_target.exports != SYMBOL_TABLE_ID_NONE {
								if exp_id, exp_ok := symbol_table_pool_get(&pb.tables, eq_target.exports, export_name); exp_ok {
									return get_canonical_symbol(pb, exp_id)
								}
							}
						}
					}
				}
			}
		}
	}
	return SYMBOL_ID_NONE
}

@(private = "file", require_results)
_lookup_external_module_symbol :: proc(
	pb: ^Program_Binder,
	from_file: File_Id,
	specifier: string,
	prefer_export_assignment: bool,
) -> Symbol_Id {
	if target_file_id, has_edge := program_binder_get_module_edge(pb, from_file, specifier); has_edge {
		tf := get_file(pb, target_file_id)
		if tf != nil {
			if prefer_export_assignment && tf.export_assignment != SYMBOL_ID_NONE {
				return get_canonical_symbol(pb, tf.export_assignment)
			}
			if tf.module_symbol != SYMBOL_ID_NONE {
				return get_canonical_symbol(pb, tf.module_symbol)
			}
		}
		// Ambient `.d.ts` script target: fall through to ambient module declarations.
	}
	if amb_mod := get_ambient_module(pb, specifier); amb_mod != SYMBOL_ID_NONE {
		if prefer_export_assignment {
			if eq_atom, ok := str.interner_lookup(&pb.interner, "export="); ok {
				if mod := get_symbol(pb, amb_mod); mod != nil && mod.exports != SYMBOL_TABLE_ID_NONE {
					if eq_sym, found := symbol_table_pool_get(&pb.tables, mod.exports, eq_atom); found {
						return get_canonical_symbol(pb, eq_sym)
					}
				}
			}
		}
		return amb_mod
	}
	return SYMBOL_ID_NONE
}

@(private = "file", require_results)
_resolve_entity_import_equals :: proc(pb: ^Program_Binder, sym: ^Check_Symbol, state: ^_Resolve_State) -> Symbol_Id {
	if !symbol_has_decls(sym) {
		return SYMBOL_ID_NONE
	}
	decl_ref := sym.first_decl
	f := get_file(pb, decl_ref.file)
	if f == nil || decl_ref.node == syntax.NODE_ID_NONE || int(decl_ref.node) >= len(f.nodes) {
		return SYMBOL_ID_NONE
	}
	ie, ok := f.nodes[decl_ref.node].(^ast.Ts_Import_Equals_Declaration)
	if !ok || ie == nil {
		return SYMBOL_ID_NONE
	}
	switch mr in ie.module_reference {
	case ^ast.Ident_Ref:
		if mr == nil {
			return SYMBOL_ID_NONE
		}
		atom, found := str.interner_lookup(&pb.interner, mr.name)
		if !found {
			return SYMBOL_ID_NONE
		}
		return resolve_name(pb, decl_ref.file, ie.id, atom, SYMBOL_ALL_MASK)
	case ^ast.Ts_Qualified_Name:
		return _resolve_qualified_entity(pb, decl_ref.file, ie.id, mr, state)
	case ^ast.Ts_External_Module_Reference:
		return SYMBOL_ID_NONE
	}
	return SYMBOL_ID_NONE
}

@(private = "file", require_results)
_resolve_qualified_entity :: proc(
	pb: ^Program_Binder,
	file_id: File_Id,
	context_node: syntax.Node_Id,
	qn: ^ast.Ts_Qualified_Name,
	state: ^_Resolve_State,
) -> Symbol_Id {
	if qn == nil || qn.right == nil || state.depth >= MAX_LINK_RESOLVE_DEPTH || state.steps >= MAX_LINK_RESOLVE_STEPS {
		return SYMBOL_ID_NONE
	}
	state.depth += 1
	defer state.depth -= 1
	state.steps += 1

	left_sym := SYMBOL_ID_NONE
	is_global_this_root := false
	switch l in qn.left {
	case ^ast.Ident_Ref:
		if l != nil {
			if atom, ok := str.interner_lookup(&pb.interner, l.name); ok {
				left_sym = resolve_name(pb, file_id, context_node, atom, SYMBOL_NAMESPACE_MASK | SYMBOL_VALUE_MASK | {.Alias})
			}
			if l.name == "globalThis" {
				if left_sym == SYMBOL_ID_NONE {
					is_global_this_root = true
				} else if ls_chk := get_symbol(pb, get_canonical_symbol(pb, left_sym)); ls_chk != nil &&
					ls_chk.parent == SYMBOL_ID_NONE && (.Ambient in ls_chk.flags) && ls_chk.exports == SYMBOL_TABLE_ID_NONE {
					is_global_this_root = true
				}
			}
		}
	case ^ast.Ts_Qualified_Name:
		left_sym = _resolve_qualified_entity(pb, file_id, context_node, l, state)
	case ^ast.This_Expr:
		return SYMBOL_ID_NONE
	}
	if is_global_this_root {
		right_atom, ok := str.interner_lookup(&pb.interner, qn.right.name)
		if !ok {
			return SYMBOL_ID_NONE
		}
		if g_sym, found := symbol_table_pool_get(&pb.tables, pb.globals, right_atom); found {
			return get_canonical_symbol(pb, g_sym)
		}
		return SYMBOL_ID_NONE
	}
	if left_sym == SYMBOL_ID_NONE {
		return SYMBOL_ID_NONE
	}
	if resolved, ok := _resolve_alias_rec(pb, left_sym, state); ok {
		left_sym = resolved
	}
	left_sym = get_canonical_symbol(pb, left_sym)
	ls := get_symbol(pb, left_sym)
	if ls == nil || ls.exports == SYMBOL_TABLE_ID_NONE {
		return SYMBOL_ID_NONE
	}
	right_atom, ok := str.interner_lookup(&pb.interner, qn.right.name)
	if !ok {
		return SYMBOL_ID_NONE
	}
	member_id, found := symbol_table_pool_get(&pb.tables, ls.exports, right_atom)
	if !found {
		return SYMBOL_ID_NONE
	}
	return get_canonical_symbol(pb, member_id)
}

@(private = "file", require_results)
_resolve_entity_member_expr :: proc(
	pb: ^Program_Binder,
	file_id: File_Id,
	context_node: syntax.Node_Id,
	expr: ast.Expr,
	state: ^_Resolve_State,
) -> Symbol_Id {
	if expr == nil || state.depth >= MAX_LINK_RESOLVE_DEPTH || state.steps >= MAX_LINK_RESOLVE_STEPS {
		return SYMBOL_ID_NONE
	}
	state.depth += 1
	defer state.depth -= 1
	state.steps += 1

	inner := ast.expr_without_parens(expr)
	#partial switch e in inner {
	case ^ast.Ident_Ref:
		if e == nil {
			return SYMBOL_ID_NONE
		}
		atom, ok := str.interner_lookup(&pb.interner, e.name)
		if !ok {
			return SYMBOL_ID_NONE
		}
		return resolve_name(pb, file_id, context_node, atom, SYMBOL_NAMESPACE_MASK | SYMBOL_VALUE_MASK | SYMBOL_TYPE_MASK | {.Alias})
	case ^ast.Static_Member_Expr:
		if e == nil || e.optional {
			return SYMBOL_ID_NONE
		}
		obj := ast.expr_without_parens(e.object)
		if ir, is_ir := obj.(^ast.Ident_Ref); is_ir && ir != nil && ir.name == "globalThis" {
			left_chk := SYMBOL_ID_NONE
			if gt_atom, ok := str.interner_lookup(&pb.interner, "globalThis"); ok {
				left_chk = resolve_name(pb, file_id, context_node, gt_atom, SYMBOL_NAMESPACE_MASK | SYMBOL_VALUE_MASK | {.Alias})
			}
			is_gt_global := left_chk == SYMBOL_ID_NONE
			if !is_gt_global {
				if ls := get_symbol(pb, get_canonical_symbol(pb, left_chk)); ls != nil &&
					ls.parent == SYMBOL_ID_NONE && (.Ambient in ls.flags) && ls.exports == SYMBOL_TABLE_ID_NONE {
					is_gt_global = true
				}
			}
			if is_gt_global {
				if right_atom, ok := str.interner_lookup(&pb.interner, e.property.name); ok {
					if g_sym, found := symbol_table_pool_get(&pb.tables, pb.globals, right_atom); found {
						return get_canonical_symbol(pb, g_sym)
					}
				}
				return SYMBOL_ID_NONE
			}
		}
		left_sym := _resolve_entity_member_expr(pb, file_id, context_node, obj, state)
		if left_sym == SYMBOL_ID_NONE {
			return SYMBOL_ID_NONE
		}
		if resolved, ok := _resolve_alias_rec(pb, left_sym, state); ok {
			left_sym = resolved
		}
		left_sym = get_canonical_symbol(pb, left_sym)
		ls := get_symbol(pb, left_sym)
		if ls == nil || ls.exports == SYMBOL_TABLE_ID_NONE {
			return SYMBOL_ID_NONE
		}
		right_atom, ok := str.interner_lookup(&pb.interner, e.property.name)
		if !ok {
			return SYMBOL_ID_NONE
		}
		member_id, found := symbol_table_pool_get(&pb.tables, ls.exports, right_atom)
		if !found {
			return SYMBOL_ID_NONE
		}
		return get_canonical_symbol(pb, member_id)
	}
	return SYMBOL_ID_NONE
}

@(private = "file")
SYMBOL_PURE_TYPE_OR_NS_OR_ALIAS :: Check_Symbol_Flags{
	.Interface,
	.Type_Alias,
	.Type_Parameter,
	.Type_Literal,
	.Namespace_Module,
	.Alias,
}

@(private = "file", require_results)
_symbol_matches_meaning :: #force_inline proc "contextless" (
	sym: ^Check_Symbol,
	meaning: Check_Symbol_Flags,
) -> bool {
	if (sym.flags & meaning) != {} {
		return true
	}
	if .Alias in sym.flags {
		if .Type_Only_Alias in sym.flags {
			return (meaning & SYMBOL_PURE_TYPE_OR_NS_OR_ALIAS) != {}
		}
		return (meaning & (SYMBOL_VALUE_MASK | SYMBOL_TYPE_MASK | SYMBOL_NAMESPACE_MASK | {.Alias})) != {}
	}
	return false
}
