#+vet explicit-allocators
package checker

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:simd"
import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"
import ct "mimir_check:types"

MAX_EVAL_DEPTH                  :: 64
INSTANTIATION_COUNT_BUDGET      :: 400_000
FILE_INSTANTIATION_BUDGET       :: 2_000_000
CROSS_FILE_INSTANTIATION_BUDGET :: 2_000_000
FILE_RELATION_BUDGET            :: 5_000_000
CROSS_FILE_RELATION_BUDGET      :: 5_000_000
STMT_OVERLOAD_PROBE_BUDGET      :: 10_000
FILE_OVERLOAD_PROBE_BUDGET      :: 200_000

Cross_File_Budget_Guard :: struct {
	active:               bool,
	is_outer:             bool,
	saved_inst_count:     int,
	saved_file_inst:      int,
	saved_file_rel_steps: int,
}

Resolution_Kind :: enum u8 {
	Symbol_Value        = 0,
	Symbol_Declared     = 1,
	Type_Alias          = 2,
	Heritage            = 3,
	Type_Param_Constraint = 4,
}

Resolution_Entry :: struct {
	sym:  binder.Symbol_Id,
	kind: Resolution_Kind,
}

Pending_Heritage_Merge :: struct {
	dst:  ct.Type_Id,
	base: ct.Type_Id,
}

Pending_Constraint_Check :: struct {
	file_id:        binder.File_Id,
	span:           sp.Span,
	arg:            ct.Type_Id,
	constraint:     ct.Type_Id,
	raw_constraint: ct.Type_Id,
	mapper:         ct.Mapper_Id,
	code:           diag.Diag_Code,
	tag:            string,
	to_decl_diags:  bool,
}

Cond_Flow_Check_Kind :: enum u8 {
	Type_Parameter = 0,
	Indexed_Access = 1,
	Index          = 2,
	Other          = 3,
}

Cond_Flow_Entry :: struct {
	file_id:      binder.File_Id,
	check_node:   ast.Ts_Type,
	extends_node: ast.Ts_Type,
	check_type:   ct.Type_Id,
	extends_type: ct.Type_Id,
	check_kind:   Cond_Flow_Check_Kind,
	check_done:   bool,
	extends_done: bool,
}

Deferred_Alias_Node_Kind :: enum u8 {
	Type_Literal             = 0,
	Function_Type            = 1,
	Constructor_Type         = 2,
	Array_Type               = 3,
	Tuple_Type               = 4,
	Type_Ref_Args            = 5,
	Generic_Alias_Obj        = 6,
	Object_Type_Param_Bounds = 7,
	Instantiated_Tuple       = 8,
	Instantiated_Ref         = 9,
}

Pending_Deferred_Type :: struct {
	type_id:   ct.Type_Id,
	file_id:   binder.File_Id,
	node:      syntax.Node_Id,
	kind:      Deferred_Alias_Node_Kind,
	readonly:  bool,
	this_type: ct.Type_Id,
	src_type:  ct.Type_Id,
	mapper:    ct.Mapper_Id,
}

Instantiating_Object_Entry :: struct {
	src:    ct.Type_Id,
	mapper: ct.Mapper_Id,
	dst:    ct.Type_Id,
}

Inst_Memo_Entry :: struct {
	type_id:   ct.Type_Id,
	mapper_id: ct.Mapper_Id,
	result:    ct.Type_Id,
}
#assert(size_of(Inst_Memo_Entry) == 12 && align_of(Inst_Memo_Entry) == 4)

Inst_Memo_Cache :: struct {
	entries: []Inst_Memo_Entry,
	count:   u32,
	mask:    u32,
	alloc:   mem.Allocator,
}

// Lazily allocated 12 KiB L1d-resident direct-mapped front-cache (`[1024]` * 12 B)
// keyed by `(type_id, mapper_id)` (100% re-entrant safe across nested instantiations).
INST_FRONT_CACHE_SIZE :: 1024
INST_FRONT_CACHE_MASK :: INST_FRONT_CACHE_SIZE - 1

// Canonical boundary instantiation cache entry `(origin_type, arg_list) -> result`.
Canonical_Inst_Entry :: struct {
	origin: ct.Type_Id,
	args:   ct.Type_List_Id,
	result: ct.Type_Id,
}
#assert(size_of(Canonical_Inst_Entry) == 12 && align_of(Canonical_Inst_Entry) == 4)

Canonical_Inst_Cache :: struct {
	entries: []Canonical_Inst_Entry,
	count:   u32,
	mask:    u32,
	alloc:   mem.Allocator,
}

// Signature instantiation cache entry `(sig_id, tagged_key) -> result`.
// key_tag bits:
//   bit 31 = erase_type_params
//   bit 30 = is_arg_list (0 = Mapper_Id, 1 = Type_List_Id)
//   bit 29 = is_inline_type_list (preserves TYPE_LIST_INLINE_BIT when is_arg_list == 1)
//   bits 0..28 = payload id (< 536M)
Sig_Inst_Entry :: struct {
	sig_id:  ct.Sig_Id, // SIG_ID_NONE == empty
	key_tag: u32,
	result:  ct.Sig_Id,
}
#assert(size_of(Sig_Inst_Entry) == 12 && align_of(Sig_Inst_Entry) == 4)

Sig_Inst_Cache :: struct {
	entries: []Sig_Inst_Entry,
	count:   u32,
	mask:    u32,
	alloc:   mem.Allocator,
}

// Steady-state single-Type_Id memo (`index_type_memo: Type_Id -> keyof Type_Id`).
Steady_Type_Entry :: struct {
	key: ct.Type_Id, // TYPE_NONE == empty
	val: ct.Type_Id,
}
#assert(size_of(Steady_Type_Entry) == 8 && align_of(Steady_Type_Entry) == 4)

Steady_Type_Map :: struct {
	entries: []Steady_Type_Entry,
	count:   u32,
	mask:    u32,
	alloc:   mem.Allocator,
}

// Steady-state pair-keyed memo (`indexed_access_union_memo`, `template_literal_results`, `generic_mapped_memo`).
Steady_Pair_Entry :: struct {
	a:   u32, // 0 == empty
	b:   u32,
	val: ct.Type_Id,
}
#assert(size_of(Steady_Pair_Entry) == 12 && align_of(Steady_Pair_Entry) == 4)

Steady_Pair_Map :: struct {
	entries: []Steady_Pair_Entry,
	count:   u32,
	mask:    u32,
	alloc:   mem.Allocator,
}

// O(1) lazy single-property lookup cache for mapped types (`TypeScript#64526`),
// keyed by `(mapped_id, key_atom)` so accessing `mappedObj.foo` on a 70-property
// `Partial<Big>` / `Pick<Big, K>` / `Omit<Big, K>` / `Record<K, V>` resolves only `.foo`.
Lazy_Mapped_State :: enum u8 {
	Empty   = 0,
	Found   = 1,
	Missing = 2,
}

Lazy_Mapped_Entry :: struct {
	mapped_id: ct.Type_Id, // TYPE_NONE == empty
	key_atom:  str.Atom,
	prop:      ct.Prop_Info,
	state:     Lazy_Mapped_State,
	_pad:      [3]u8,
}
#assert(size_of(Lazy_Mapped_Entry) == 40 && align_of(Lazy_Mapped_Entry) == 4)

Lazy_Mapped_Table :: struct {
	entries: []Lazy_Mapped_Entry,
	count:   u32,
	mask:    u32,
	alloc:   mem.Allocator,
}

Active_Alias_Inst :: struct {
	sym:         binder.Symbol_Id,
	dst:         ct.Type_Id,
	args_inline: [8]ct.Type_Id,
	args_len:    u32,
	args_heap:   []ct.Type_Id,
}

Alias_Inst_Entry :: struct {
	sym:    binder.Symbol_Id,
	hash:   u32,
	result: ct.Type_Id,
	args:   []ct.Type_Id, // arena-owned slice
}

Alias_Inst_Cache :: struct {
	entries: []Alias_Inst_Entry,
	count:   u32,
	mask:    u32,
	alloc:   mem.Allocator,
}

MENTIONS_CACHE_SIZE :: 1024
MENTIONS_CACHE_MASK :: MENTIONS_CACHE_SIZE - 1

PROP_LOOKUP_CACHE_SIZE :: 1024
PROP_LOOKUP_CACHE_MASK :: PROP_LOOKUP_CACHE_SIZE - 1

Prop_Lookup_Entry :: struct {
	type_id:    ct.Type_Id, // TYPE_NONE == empty slot
	prop_name:  str.Atom,
	receiver_t: ct.Type_Id,
	prop:       ct.Prop_Info,
	found:      bool,
	_pad:       [3]u8,
}
#assert(size_of(Prop_Lookup_Entry) == 44 && align_of(Prop_Lookup_Entry) == 4)

Mentions_Param_Entry :: struct {
	type_id:    ct.Type_Id, // TYPE_NONE == empty slot
	params:     [4]ct.Type_Id,
	params_len: u8,         // 1..4
	result:     u8,         // 0 = false, 1 = true
	_pad:       [2]u8,
}
#assert(size_of(Mentions_Param_Entry) == 24 && align_of(Mentions_Param_Entry) == 4)

// Re-entrant nested builder stack for constructing fresh Structured_Members with
// zero per-object heap allocations (safe under nested object literals & recursive resolution).
Member_Builder_Mark :: struct {
	props_base:   int,
	calls_base:   int,
	ctors_base:   int,
	indexes_base: int,
	bases_base:   int,
	frame_idx:    int,
}

Member_Builder_Frame :: struct {
	obj_id:       ct.Type_Id,
	props_base:   u32,
	indexes_base: u32,
}

Member_Builder_Stack :: struct {
	props:          [dynamic]ct.Prop_Info,
	call_sigs:      [dynamic]ct.Sig_Id,
	construct_sigs: [dynamic]ct.Sig_Id,
	index_infos:    [dynamic]ct.Index_Info,
	base_types:     [dynamic]ct.Type_Id,
	frames:         [dynamic]Member_Builder_Frame,
}

// Per-program / per-worker TypeScript type checker owning its private arena,
// canonical Type_Store, relation caches, and flat Node_Id / Symbol_Id type caches.
// Treats `prog` and `pb` as strictly read-only.
Checker :: struct {
	arena:      arena.Arena,
	heap_alloc: mem.Allocator,

	// Checker-local interner seeded identically to `pb.interner` (0..pb_atom_count-1)
	// so every binder Atom matches 1:1 without mutating the shared Program_Binder.
	interner:      str.Interner,
	pb_atom_count: u32,

	store:          ct.Type_Store,
	relations:      ct.Relation_Caches,
	relater:        Relater_State,
	flow_state:     Flow_State,
	flow_memo:      Flow_Memo_Cache,
	infer_memo:                Infer_Memo_Cache,
	inst_memo:                 Inst_Memo_Cache,
	inst_front_cache:          []Inst_Memo_Entry, // lazily allocated [1024] L1d-friendly direct-mapped front-cache (12 KiB, heap_alloc)
	cond_inst_cache:           Canonical_Inst_Cache,
	mapped_inst_cache:         Canonical_Inst_Cache,
	sig_inst_cache:            Sig_Inst_Cache,
	index_type_memo:            Steady_Type_Map,
	base_constraint_memo:        Steady_Type_Map,
	base_constraint_active:      [16]ct.Type_Id,
	base_constraint_active_len:  int,
	base_constraint_cycle_epoch: u32,
	global_object_type:         ct.Type_Id,
	global_function_type:       ct.Type_Id,
	cond_base_constraint_memo:  Steady_Type_Map,   // deferred conditional -> default constraint (`true | false`)
	mapped_homomorphic_src:    Steady_Type_Map,   // lazy non-direct-keyof mapped (`Pick`/`Omit`) -> homomorphic source
	lazy_mapped_props:         Lazy_Mapped_Table, // `(mapped_id, key_atom)` -> lazily resolved Prop_Info
	indexed_access_union_memo: Steady_Pair_Map,
	template_literal_results:  Steady_Pair_Map,
	generic_mapped_memo:       Steady_Pair_Map,
	outer_params_cache:        Steady_Pair_Map, // (file_id+1, node_id) -> Type_List_Id+1 (0=miss, 1=empty)
	alias_inst_cache:          Alias_Inst_Cache,
	variance_cache:            Variance_Cache,
	mentions_tp_memo:          Steady_Pair_Map,      // (type_id, target_tp) -> TYPE_TRUE / TYPE_FALSE
	prop_lookup_cache:         []Prop_Lookup_Entry,  // lazily allocated [1024] L1 direct-mapped prop cache (heap_alloc)
	mentions_cache:   []Mentions_Param_Entry, // lazily allocated direct-mapped cache (heap_alloc)
	template_str_buf: [dynamic]u8,            // reusable re-entrant scratch buffer for template literals (heap_alloc)
	member_builder:   Member_Builder_Stack,   // reusable re-entrant builder stack for Structured_Members (heap_alloc)
	scratch_walk_ctx: ast.Walk_Ctx,           // reusable non-reentrant AST walk scratch (avoids 1 KiB stack memset + heap init)

	prog:           ^program.Program,
	pb:             ^binder.Program_Binder,
	opts:           tsconfig.Compiler_Options,
	diags:          ^diag.Diag_Bag,
	decl_diags:     diag.Diag_Bag, // permanent side-bag for module-level declaration diagnostics (immune to speculative c.diags=nil & bag_rewind)
	has_decl_diags: bool,

	// Flat direct-indexed caches (allocated in c.arena).
	node_types:         [][]ct.Type_Id, // [file_id][node_id] (lazily allocated per file)
	file_nocheck_cache: []u8,           // [file_id]: 0 = unknown, 1 = check, 2 = @ts-nocheck
	symbol_types:        []ct.Type_Id,   // value-side type per Symbol_Id
	global_this_type_id: ct.Type_Id,     // singleton `typeof globalThis` object type id
	declared_types:     []ct.Type_Id,   // type-side declared type per Symbol_Id
	resolving_value:    []bool,
	resolving_declared:        []bool,
	resolution_stack:           [dynamic]Resolution_Entry,
	members_resolving_depth:    int,
	resolving_type_alias_depth: int,
	circular_alias_hits:        u32,
	active_cond_base:           ^_Cond_Base_Active,
	pending_heritage_merges:        [dynamic]Pending_Heritage_Merge,
	pending_ref_rematerializations: [dynamic]ct.Type_Id,
	pending_constraint_checks:      [dynamic]Pending_Constraint_Check,
	pending_deferred_types:     [dynamic]Pending_Deferred_Type,
	draining_deferred_batches:  [8][]Pending_Deferred_Type,
	draining_deferred_depth:    int,
	instantiating_objects:      [dynamic]Instantiating_Object_Entry,
	active_alias_insts:         [dynamic]Active_Alias_Inst,

	// Lazily resolved well-known global symbols (from pb.globals).
	globals_cached:            bool,
	global_array_sym:          binder.Symbol_Id,
	global_readonly_array_sym: binder.Symbol_Id,
	global_promise_sym:        binder.Symbol_Id,
	global_promise_like_sym:   binder.Symbol_Id,
	global_iterable_sym:       binder.Symbol_Id,
	global_async_iterable_sym: binder.Symbol_Id,
	global_object_sym:         binder.Symbol_Id,
	global_function_sym:       binder.Symbol_Id,
	global_string_sym:         binder.Symbol_Id,
	global_number_sym:         binder.Symbol_Id,
	global_boolean_sym:        binder.Symbol_Id,
	global_regexp_sym:         binder.Symbol_Id,
	global_symbol_sym:         binder.Symbol_Id,
	global_bigint_sym:         binder.Symbol_Id,
	global_this_type_sym:      binder.Symbol_Id,
	global_import_meta_sym:    binder.Symbol_Id,

	// Synthetic fallback array/readonly-array target types used when `noLib` is enabled.
	fallback_array_target:          ct.Type_Id,
	fallback_readonly_array_target: ct.Type_Id,

	// Pre-interned well-known atoms on `c.interner`.
	atom_length:         str.Atom,
	atom_then:           str.Atom,
	atom_const:          str.Atom,
	atom_globalthis:     str.Atom,
	atom_nan:            str.Atom,
	atom_infinity:       str.Atom,
	atom_array:          str.Atom,
	atom_readonly_array: str.Atom,
	atom_promise:        str.Atom,
	atom_promise_like:   str.Atom,
	atom_iterable:       str.Atom,
	atom_async_iterable: str.Atom,
	atom_object:         str.Atom,
	atom_function:       str.Atom,
	atom_string:         str.Atom,
	atom_number:         str.Atom,
	atom_boolean:        str.Atom,
	atom_regexp:         str.Atom,
	atom_symbol:         str.Atom,
	atom_bigint:         str.Atom,
	atom_uppercase:      str.Atom,
	atom_lowercase:      str.Atom,
	atom_capitalize:     str.Atom,
	atom_uncapitalize:            str.Atom,
	atom_noinfer:                 str.Atom,
	atom_builtin_iterator_return: str.Atom,
	atom_default_export: str.Atom,
	atom_this:           str.Atom,
	atom_this_type:      str.Atom,

	// Pre-interned well-known JSX atoms.
	atom_jsx:                          str.Atom,
	atom_react:                        str.Atom,
	atom_fragment:                     str.Atom,
	atom_intrinsic_elements:           str.Atom,
	atom_jsx_element:                  str.Atom,
	atom_jsx_element_type:             str.Atom,
	atom_jsx_element_class:            str.Atom,
	atom_element_attributes_property:  str.Atom,
	atom_element_children_attribute:   str.Atom,
	atom_intrinsic_attributes:         str.Atom,
	atom_intrinsic_class_attributes:   str.Atom,
	atom_library_managed_attributes:   str.Atom,
	atom_children:                     str.Atom,
	atom_props:                        str.Atom,

	// Active checking context.
	cur_file:                binder.File_Id,
	cur_return_type:         ct.Type_Id,
	cur_inferred_returns:    ^[dynamic]ct.Type_Id,
	cur_inferred_yields:     ^[dynamic]ct.Type_Id,
	cur_class_sym:           binder.Symbol_Id,
	in_constructor_of_class: binder.Symbol_Id,
	cur_this_type:           ct.Type_Id,
	in_non_arrow_fn:         bool,
	in_class_field_init:     bool,
	in_async:             bool,
	in_generator:         bool,
	in_const_context:     bool,
	contextual_type:          ct.Type_Id,
	instantiation_depth:      int,
	structural_inst_depth:    int,
	flatten_mapper_depth:     int,
	active_check_site_file:   binder.File_Id,
	active_check_site_span:   sp.Span,
	instantiation_count:            int,
	file_instantiation_count:       int,
	file_relation_steps:            int,
	cross_file_instantiation_count: int,
	cross_file_relation_steps:      int,
	cross_file_budget_depth:        int,
	stmt_overload_probes:     int,
	file_overload_probes:     int,
	overload_probe_depth:     int,
	instantiation_limit_hits: u32,
	unpopulated_inst_shells:  int,
	eval_depth:               int,
	lazy_mapped_depth:        int,
	mapped_eval_depth:        int,
	mapped_eval_decls:        [16]binder.Node_Ref,
	reverse_infer_depth:      int,
	reverse_infer_steps:      int,
	in_array_literal_depth:   int,
	has_diag_bag:             bool,
	complexity_limit_emitted: bool,
	file_aborted:              bool,
	file_abort_diag_emitted:   bool,
	file_had_complexity_error: bool,
	oom:                      bool,

	// Cached template literal placeholder constraint (`string | number | bigint | boolean | null | undefined`)
	// and lightweight conditional-branch flow narrowing stack.
	template_constraint_type: ct.Type_Id,
	cond_flow_substs:         [dynamic]Cond_Flow_Entry,
	cond_flow_active_len:     int,
	cond_flow_contravariant:  bool,

	// Worker-private on-demand materialization state for lazy `.Lib` `.d.ts` bodies.
	lazy_lib:                 Lazy_Lib_State,
}

// Result returned by `check_memory_files`. Caller MUST call `check_memory_result_destroy`.
Check_Memory_Result :: struct {
	prog:       ^program.Program,
	checker:    ^Checker,
	diags:      diag.Diag_Bag,
	allocator:  mem.Allocator,
	has_errors: bool,
	ok:         bool,
}

// =============================================================================
// Public Lifecycle & Entry Points
// =============================================================================

@(require_results)
checker_init :: proc(
	c: ^Checker,
	prog: ^program.Program,
	diags: ^diag.Diag_Bag,
	allocator: mem.Allocator = context.allocator,
) -> mem.Allocator_Error {
	if c == nil || prog == nil {
		return .Invalid_Argument
	}
	c^ = {}
	c.heap_alloc = allocator
	c.prog = prog
	c.pb = &prog.pb
	c.opts = prog.options
	c.diags = diags
	c.has_diag_bag = diags != nil
	if diags != nil {
		if diag.bag_init(&c.decl_diags, diag.Bag_Options{unlimited = true}, allocator) == .None {
			c.has_decl_diags = true
		}
	}
	c.cur_file = binder.FILE_ID_NONE

	user_file_count := 0
	for meta in prog.files {
		if meta.kind != .Lib && !meta.is_external_lib {
			user_file_count += 1
		}
	}

	checker_arena_opts := arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
	}
	if user_file_count >= 128 {
		checker_arena_opts.reserve_size = 16 * mem.Megabyte
		checker_arena_opts.commit_size = 2 * mem.Megabyte
		checker_arena_opts.advise_huge_pages = true
	}
	if a_err := arena.init(&c.arena, checker_arena_opts); a_err != nil {
		return .Out_Of_Memory
	}

	a_alloc := arena.allocator(&c.arena)

	// Zero-seed layered interner: atoms 0..<pb_atom_count are read directly from
	// the frozen shared `pb.interner` (O(1) startup, zero re-hashing across workers!);
	// only checker-only synthetic strings are interned into `c.interner` (arena-backed!) at offset `pb_atom_count`.
	pb_count := u32(len(c.pb.interner.entries))
	intern_cap := u32(1024) if user_file_count >= 128 else (u32(256) if user_file_count >= 32 else u32(64))
	if i_err := str.interner_init(&c.interner, str.Interner_Options{
		initial_cap = intern_cap,
	}, a_alloc); i_err != nil {
		arena.destroy(&c.arena)
		c^ = {}
		return i_err
	}
	c.pb_atom_count = pb_count

	if s_err := ct.store_init(&c.store, a_alloc, allocator); s_err != nil {
		arena.destroy(&c.arena)
		c^ = {}
		return s_err
	}
	ct.store_reserve_for_program(&c.store, len(prog.files))
	ct.relation_caches_init(&c.relations, allocator)
	_relater_state_init(&c.relater, allocator)
	_flow_state_init(&c.flow_state, allocator)
	_flow_memo_init(&c.flow_memo, a_alloc)
	_infer_memo_init(&c.infer_memo, allocator)
	_inst_memo_init(&c.inst_memo, allocator)
	c.cond_inst_cache.alloc = allocator
	c.mapped_inst_cache.alloc = allocator
	c.sig_inst_cache.alloc = allocator
	c.index_type_memo.alloc = allocator
	c.base_constraint_memo.alloc = allocator
	c.cond_base_constraint_memo.alloc = allocator
	c.mapped_homomorphic_src.alloc = allocator
	c.lazy_mapped_props.alloc = allocator
	c.indexed_access_union_memo.alloc = allocator
	c.template_literal_results.alloc = allocator
	c.generic_mapped_memo.alloc = allocator
	c.outer_params_cache.alloc = allocator
	c.mentions_tp_memo.alloc = allocator
	_alias_inst_cache_init(&c.alias_inst_cache, allocator)
	_variance_cache_init(&c.variance_cache, allocator)
	_member_builder_init(&c.member_builder, allocator)
	ast.walk_ctx_init(&c.scratch_walk_ctx, allocator)

	// Allocate flat direct-indexed caches.
	file_count := len(c.pb.files)
	if file_count > 0 {
		nt, nt_err := make([][]ct.Type_Id, file_count, a_alloc)
		if nt_err != nil {
			checker_destroy(c)
			return nt_err
		}
		c.node_types = nt

		nc, nc_err := make([]u8, file_count, a_alloc)
		if nc_err != nil {
			checker_destroy(c)
			return nc_err
		}
		c.file_nocheck_cache = nc
	}

	sym_count := max(len(c.pb.symbols), 1)
	st, st_err := make([]ct.Type_Id, sym_count, a_alloc)
	if st_err != nil {
		checker_destroy(c)
		return st_err
	}
	c.symbol_types = st

	dt, dt_err := make([]ct.Type_Id, sym_count, a_alloc)
	if dt_err != nil {
		checker_destroy(c)
		return dt_err
	}
	c.declared_types = dt

	rv, rv_err := make([]bool, sym_count, a_alloc)
	if rv_err != nil {
		checker_destroy(c)
		return rv_err
	}
	c.resolving_value = rv

	rd, rd_err := make([]bool, sym_count, a_alloc)
	if rd_err != nil {
		checker_destroy(c)
		return rd_err
	}
	c.resolving_declared = rd

	res_stack, rs_err := make([dynamic]Resolution_Entry, 0, 32, allocator)
	if rs_err != nil {
		checker_destroy(c)
		return rs_err
	}
	c.resolution_stack = res_stack
	c.pending_heritage_merges, _ = make([dynamic]Pending_Heritage_Merge, 0, 8, allocator)
	c.pending_ref_rematerializations, _ = make([dynamic]ct.Type_Id, 0, 8, allocator)
	c.pending_constraint_checks, _ = make([dynamic]Pending_Constraint_Check, 0, 8, allocator)
	c.pending_deferred_types, _ = make([dynamic]Pending_Deferred_Type, 0, 8, allocator)
	c.instantiating_objects, _ = make([dynamic]Instantiating_Object_Entry, 0, 8, allocator)
	c.active_alias_insts, _ = make([dynamic]Active_Alias_Inst, 0, 8, allocator)
	c.template_str_buf, _ = make([dynamic]u8, 0, 0, allocator)
	c.cond_flow_substs, _ = make([dynamic]Cond_Flow_Entry, 0, 0, allocator)

	// Pre-intern well-known atoms on checker interner.
	c.atom_length = intern_str(c, "length")
	c.atom_then = intern_str(c, "then")
	c.atom_const = intern_str(c, "const")
	c.atom_globalthis = intern_str(c, "globalThis")
	c.atom_nan = intern_str(c, "NaN")
	c.atom_infinity = intern_str(c, "Infinity")
	c.atom_array = intern_str(c, "Array")
	c.atom_readonly_array = intern_str(c, "ReadonlyArray")
	c.atom_promise = intern_str(c, "Promise")
	c.atom_promise_like = intern_str(c, "PromiseLike")
	c.atom_iterable = intern_str(c, "Iterable")
	c.atom_async_iterable = intern_str(c, "AsyncIterable")
	c.atom_object = intern_str(c, "Object")
	c.atom_function = intern_str(c, "Function")
	c.atom_string = intern_str(c, "String")
	c.atom_number = intern_str(c, "Number")
	c.atom_boolean = intern_str(c, "Boolean")
	c.atom_regexp = intern_str(c, "RegExp")
	c.atom_symbol = intern_str(c, "Symbol")
	c.atom_bigint = intern_str(c, "BigInt")
	c.atom_uppercase = intern_str(c, "Uppercase")
	c.atom_lowercase = intern_str(c, "Lowercase")
	c.atom_capitalize = intern_str(c, "Capitalize")
	c.atom_uncapitalize = intern_str(c, "Uncapitalize")
	c.atom_noinfer = intern_str(c, "NoInfer")
	c.atom_builtin_iterator_return = intern_str(c, "BuiltinIteratorReturn")
	c.atom_default_export = str.ATOM_DEFAULT
	c.atom_this = intern_str(c, "this")
	c.atom_this_type = intern_str(c, "ThisType")

	c.atom_jsx = intern_str(c, "JSX")
	c.atom_react = intern_str(c, "React")
	c.atom_fragment = intern_str(c, "Fragment")
	c.atom_intrinsic_elements = intern_str(c, "IntrinsicElements")
	c.atom_jsx_element = intern_str(c, "Element")
	c.atom_jsx_element_type = intern_str(c, "ElementType")
	c.atom_jsx_element_class = intern_str(c, "ElementClass")
	c.atom_element_attributes_property = intern_str(c, "ElementAttributesProperty")
	c.atom_element_children_attribute = intern_str(c, "ElementChildrenAttribute")
	c.atom_intrinsic_attributes = intern_str(c, "IntrinsicAttributes")
	c.atom_intrinsic_class_attributes = intern_str(c, "IntrinsicClassAttributes")
	c.atom_library_managed_attributes = intern_str(c, "LibraryManagedAttributes")
	c.atom_children = intern_str(c, "children")
	c.atom_props = intern_str(c, "props")

	return nil
}

checker_destroy :: proc(c: ^Checker) {
	if c == nil {
		return
	}
	_lazy_lib_destroy(&c.lazy_lib)
	_variance_cache_destroy(&c.variance_cache)
	_steady_pair_map_destroy(&c.mentions_tp_memo)
	if c.prop_lookup_cache != nil {
		delete(c.prop_lookup_cache, c.heap_alloc)
	}
	_alias_inst_cache_destroy(&c.alias_inst_cache)
	_steady_pair_map_destroy(&c.outer_params_cache)
	_steady_pair_map_destroy(&c.generic_mapped_memo)
	_steady_pair_map_destroy(&c.template_literal_results)
	_steady_pair_map_destroy(&c.indexed_access_union_memo)
	_lazy_mapped_table_destroy(&c.lazy_mapped_props)
	_steady_type_map_destroy(&c.mapped_homomorphic_src)
	_steady_type_map_destroy(&c.cond_base_constraint_memo)
	_steady_type_map_destroy(&c.base_constraint_memo)
	_steady_type_map_destroy(&c.index_type_memo)
	_sig_inst_cache_destroy(&c.sig_inst_cache)
	_canonical_inst_cache_destroy(&c.mapped_inst_cache)
	_canonical_inst_cache_destroy(&c.cond_inst_cache)
	if c.inst_front_cache != nil {
		delete(c.inst_front_cache, c.heap_alloc)
	}
	_inst_memo_destroy(&c.inst_memo)
	_infer_memo_destroy(&c.infer_memo)
	_flow_memo_destroy(&c.flow_memo)
	_flow_state_destroy(&c.flow_state)
	_relater_state_destroy(&c.relater)
	if c.mentions_cache != nil {
		delete(c.mentions_cache, c.heap_alloc)
	}
	_member_builder_destroy(&c.member_builder)
	ast.walk_ctx_destroy(&c.scratch_walk_ctx)
	delete(c.template_str_buf)
	delete(c.resolution_stack)
	delete(c.pending_heritage_merges)
	delete(c.pending_ref_rematerializations)
	delete(c.pending_constraint_checks)
	delete(c.pending_deferred_types)
	delete(c.instantiating_objects)
	delete(c.active_alias_insts)
	delete(c.cond_flow_substs)
	if c.has_decl_diags {
		diag.bag_destroy(&c.decl_diags)
	}
	// CRITICAL: destroy pool_alloc-backed Type_Store & Relation_Caches BEFORE arena.destroy(&c.arena)!
	ct.relation_caches_destroy(&c.relations)
	ct.store_destroy(&c.store)
	// c.interner lives inside c.arena, reclaimed in O(1) by arena.destroy.
	c.interner = {}
	arena.destroy(&c.arena)
	c^ = {}
}

// Estimate total memory footprint (arena + Type_Store pools + Relation_Caches + checker caches)
// so worker pool memory-budget watermarks account for dual-allocator heap pools accurately.
@(require_results)
checker_estimated_bytes :: proc "contextless" (c: ^Checker) -> uint {
	if c == nil {
		return 0
	}
	total := arena.total_used(&c.arena)
	total += ct.store_heap_bytes(&c.store)
	total += ct.relation_caches_heap_bytes(&c.relations)
	total += _relater_heap_bytes(&c.relater)
	total += uint(len(c.flow_memo.slots)) * size_of(Flow_Memo_Slot) + uint(len(c.flow_memo.tags))
	total += uint(len(c.inst_memo.entries)) * size_of(Inst_Memo_Entry)
	total += uint(len(c.inst_front_cache)) * size_of(Inst_Memo_Entry)
	total += uint(len(c.cond_inst_cache.entries)) * size_of(Canonical_Inst_Entry)
	total += uint(len(c.mapped_inst_cache.entries)) * size_of(Canonical_Inst_Entry)
	total += uint(len(c.sig_inst_cache.entries)) * size_of(Sig_Inst_Entry)
	total += uint(len(c.index_type_memo.entries)) * size_of(Steady_Type_Entry)
	total += uint(len(c.base_constraint_memo.entries)) * size_of(Steady_Type_Entry)
	total += uint(len(c.cond_base_constraint_memo.entries)) * size_of(Steady_Type_Entry)
	total += uint(len(c.mapped_homomorphic_src.entries)) * size_of(Steady_Type_Entry)
	total += uint(len(c.lazy_mapped_props.entries)) * size_of(Lazy_Mapped_Entry)
	total += uint(len(c.indexed_access_union_memo.entries)) * size_of(Steady_Pair_Entry)
	total += uint(len(c.template_literal_results.entries)) * size_of(Steady_Pair_Entry)
	total += uint(len(c.generic_mapped_memo.entries)) * size_of(Steady_Pair_Entry)
	total += uint(len(c.outer_params_cache.entries)) * size_of(Steady_Pair_Entry)
	total += uint(len(c.alias_inst_cache.entries)) * size_of(Alias_Inst_Entry)
	total += uint(len(c.variance_cache.entries)) * size_of(Variance_Cache_Entry)
	total += uint(len(c.variance_cache.alias_origins.entries)) * size_of(Alias_Origin_Entry)
	total += uint(len(c.variance_cache.this_arg_cache.entries)) * size_of(Steady_Pair_Entry)
	total += uint(len(c.mentions_tp_memo.entries)) * size_of(Steady_Pair_Entry)
	total += uint(len(c.prop_lookup_cache)) * size_of(Prop_Lookup_Entry)
	total += uint(len(c.infer_memo.entries)) * size_of(Infer_Memo_Entry)
	total += uint(len(c.infer_memo.long_targets)) * size_of(ct.Type_Id)
	total += uint(len(c.infer_memo.walk_entries)) * size_of(Infer_Walk_Entry)
	total += uint(len(c.infer_memo.deadreturn_entries)) * size_of(u32)
	total += uint(len(c.mentions_cache)) * size_of(Mentions_Param_Entry)
	total += uint(cap(c.template_str_buf))
	total += uint(cap(c.member_builder.props)) * size_of(ct.Prop_Info)
	total += uint(cap(c.member_builder.call_sigs)) * size_of(ct.Sig_Id)
	total += uint(cap(c.member_builder.construct_sigs)) * size_of(ct.Sig_Id)
	total += uint(cap(c.member_builder.index_infos)) * size_of(ct.Index_Info)
	total += uint(cap(c.member_builder.base_types)) * size_of(ct.Type_Id)
	total += uint(cap(c.member_builder.frames)) * size_of(Member_Builder_Frame)
	total += uint(cap(c.pending_ref_rematerializations)) * size_of(ct.Type_Id)
	if c.has_decl_diags {
		total += uint(cap(c.decl_diags.items)) * size_of(diag.Diagnostic)
	}
	return total
}

// =============================================================================
// Re-Entrant Member_Builder_Stack (Zero Per-Object Heap Allocations)
// =============================================================================

@(private = "file")
_member_builder_init :: proc(mb: ^Member_Builder_Stack, alloc: mem.Allocator) {
	mb.props = make([dynamic]ct.Prop_Info, 0, 0, alloc)
	mb.call_sigs = make([dynamic]ct.Sig_Id, 0, 0, alloc)
	mb.construct_sigs = make([dynamic]ct.Sig_Id, 0, 0, alloc)
	mb.index_infos = make([dynamic]ct.Index_Info, 0, 0, alloc)
	mb.base_types = make([dynamic]ct.Type_Id, 0, 0, alloc)
	mb.frames = make([dynamic]Member_Builder_Frame, 0, 0, alloc)
}

@(private = "file")
_member_builder_destroy :: proc(mb: ^Member_Builder_Stack) {
	delete(mb.props)
	delete(mb.call_sigs)
	delete(mb.construct_sigs)
	delete(mb.index_infos)
	delete(mb.base_types)
	delete(mb.frames)
	mb^ = {}
}

@(private = "package", require_results)
member_builder_push :: proc(c: ^Checker, obj_id: ct.Type_Id = ct.TYPE_NONE) -> Member_Builder_Mark {
	mb := &c.member_builder
	frame_idx := len(mb.frames)
	props_base := len(mb.props)
	indexes_base := len(mb.index_infos)
	if _, err := append(&mb.frames, Member_Builder_Frame{
		obj_id       = obj_id,
		props_base   = u32(props_base),
		indexes_base = u32(indexes_base),
	}); err != nil {
		c.oom = true
	}
	return Member_Builder_Mark{
		props_base   = props_base,
		calls_base   = len(mb.call_sigs),
		ctors_base   = len(mb.construct_sigs),
		indexes_base = indexes_base,
		bases_base   = len(mb.base_types),
		frame_idx    = frame_idx,
	}
}

@(private = "package")
member_builder_reset_frame :: #force_inline proc "contextless" (c: ^Checker, mark: Member_Builder_Mark) {
	mb := &c.member_builder
	(^runtime.Raw_Dynamic_Array)(&mb.props).len = mark.props_base
	(^runtime.Raw_Dynamic_Array)(&mb.call_sigs).len = mark.calls_base
	(^runtime.Raw_Dynamic_Array)(&mb.construct_sigs).len = mark.ctors_base
	(^runtime.Raw_Dynamic_Array)(&mb.index_infos).len = mark.indexes_base
	(^runtime.Raw_Dynamic_Array)(&mb.base_types).len = mark.bases_base
}

@(private = "package")
member_builder_pop :: #force_inline proc "contextless" (c: ^Checker, mark: Member_Builder_Mark) {
	mb := &c.member_builder
	(^runtime.Raw_Dynamic_Array)(&mb.props).len = mark.props_base
	(^runtime.Raw_Dynamic_Array)(&mb.call_sigs).len = mark.calls_base
	(^runtime.Raw_Dynamic_Array)(&mb.construct_sigs).len = mark.ctors_base
	(^runtime.Raw_Dynamic_Array)(&mb.index_infos).len = mark.indexes_base
	(^runtime.Raw_Dynamic_Array)(&mb.base_types).len = mark.bases_base
	if mark.frame_idx < len(mb.frames) {
		(^runtime.Raw_Dynamic_Array)(&mb.frames).len = mark.frame_idx
	}
}

// Live-visible slices for a mid-resolution `.Members_Resolving` object currently being built
// on the re-entrant `Member_Builder_Stack` (zero allocations, exact frame bounds `[base : next_base]`).
@(private = "package", require_results)
member_builder_live_props :: proc "contextless" (c: ^Checker, obj_id: ct.Type_Id) -> []ct.Prop_Info {
	if obj_id == ct.TYPE_NONE {
		return nil
	}
	mb := &c.member_builder
	n := len(mb.frames)
	for i := n - 1; i >= 0; i -= 1 {
		if mb.frames[i].obj_id == obj_id {
			start := int(mb.frames[i].props_base)
			end := int(mb.frames[i + 1].props_base) if (i + 1) < n else len(mb.props)
			if start <= end && end <= len(mb.props) {
				return mb.props[start:end]
			}
			return nil
		}
	}
	return nil
}

@(private = "package", require_results)
member_builder_live_find_prop :: proc "contextless" (c: ^Checker, obj_id: ct.Type_Id, name: str.Atom) -> (ct.Prop_Info, bool) {
	for p in member_builder_live_props(c, obj_id) {
		if p.name == name {
			return p, true
		}
	}
	return {}, false
}

@(private = "package", require_results)
member_builder_live_index_infos :: proc "contextless" (c: ^Checker, obj_id: ct.Type_Id) -> []ct.Index_Info {
	if obj_id == ct.TYPE_NONE {
		return nil
	}
	mb := &c.member_builder
	n := len(mb.frames)
	for i := n - 1; i >= 0; i -= 1 {
		if mb.frames[i].obj_id == obj_id {
			start := int(mb.frames[i].indexes_base)
			end := int(mb.frames[i + 1].indexes_base) if (i + 1) < n else len(mb.index_infos)
			if start <= end && end <= len(mb.index_infos) {
				return mb.index_infos[start:end]
			}
			return nil
		}
	}
	return nil
}

@(private = "package", require_results)
member_builder_props :: #force_inline proc "contextless" (c: ^Checker, mark: Member_Builder_Mark) -> []ct.Prop_Info {
	return c.member_builder.props[mark.props_base:]
}

@(private = "package", require_results)
member_builder_find_prop :: proc "contextless" (
	c: ^Checker,
	mark: Member_Builder_Mark,
	name: str.Atom,
) -> (^ct.Prop_Info, bool) {
	slice := c.member_builder.props[mark.props_base:]
	for &p in slice {
		if p.name == name {
			return &p, true
		}
	}
	return nil, false
}

// Add or overwrite a property within the active builder frame; returns relative index from mark.props_base.
@(private = "package")
member_builder_add_prop :: proc(c: ^Checker, mark: Member_Builder_Mark, prop: ct.Prop_Info) -> int {
	mb := &c.member_builder
	slice := mb.props[mark.props_base:]
	for &p, rel_idx in slice {
		if p.name == prop.name {
			p = prop
			return rel_idx
		}
	}
	rel_idx := len(mb.props) - mark.props_base
	if _, err := append(&mb.props, prop); err != nil {
		c.oom = true
	}
	return rel_idx
}

// O(1) append when caller guarantees `prop.name` is unique within the active builder frame.
@(private = "package")
member_builder_push_prop_unique :: #force_inline proc(c: ^Checker, prop: ct.Prop_Info) {
	if _, err := append(&c.member_builder.props, prop); err != nil {
		c.oom = true
	}
}

@(private = "package")
member_builder_add_call_sig :: proc(c: ^Checker, mark: Member_Builder_Mark, sig: ct.Sig_Id, dedup: bool = false) {
	mb := &c.member_builder
	if dedup {
		for existing in mb.call_sigs[mark.calls_base:] {
			if existing == sig {
				return
			}
		}
	}
	if _, err := append(&mb.call_sigs, sig); err != nil {
		c.oom = true
	}
}

@(private = "package")
member_builder_add_construct_sig :: proc(c: ^Checker, mark: Member_Builder_Mark, sig: ct.Sig_Id, dedup: bool = false) {
	mb := &c.member_builder
	if dedup {
		for existing in mb.construct_sigs[mark.ctors_base:] {
			if existing == sig {
				return
			}
		}
	}
	if _, err := append(&mb.construct_sigs, sig); err != nil {
		c.oom = true
	}
}

@(private = "package")
member_builder_add_index_info :: proc(c: ^Checker, mark: Member_Builder_Mark, info: ct.Index_Info, dedup_by_key: bool = false) {
	mb := &c.member_builder
	if dedup_by_key {
		for existing in mb.index_infos[mark.indexes_base:] {
			if existing.key_type == info.key_type {
				return
			}
		}
	}
	if _, err := append(&mb.index_infos, info); err != nil {
		c.oom = true
	}
}

@(private = "package")
member_builder_add_base_type :: proc(c: ^Checker, mark: Member_Builder_Mark, base: ct.Type_Id, dedup: bool = true) {
	mb := &c.member_builder
	if dedup {
		for existing in mb.base_types[mark.bases_base:] {
			if existing == base {
				return
			}
		}
	}
	if _, err := append(&mb.base_types, base); err != nil {
		c.oom = true
	}
}

// Freeze the active builder frame into exact-sized immutable arena slices on `obj_id`.
// Does NOT pop the frame (caller uses `defer member_builder_pop(c, mark)`).
@(private = "package")
member_builder_freeze :: proc(c: ^Checker, obj_id: ct.Type_Id, mark: Member_Builder_Mark) {
	mb := &c.member_builder
	if err := ct.object_freeze_members(
		&c.store,
		obj_id,
		mb.props[mark.props_base:],
		mb.call_sigs[mark.calls_base:],
		mb.construct_sigs[mark.ctors_base:],
		mb.index_infos[mark.indexes_base:],
		mb.base_types[mark.bases_base:],
	); err != nil {
		c.oom = true
	}
}

// Type-check all top-level statements in a single file of `c.prog` without applying
// per-file `@ts-ignore` / `@ts-expect-error` filtering (used by `check_program`,
// `check_memory_files`, and `check_program_parallel`, which apply directives in a clean
// post-check pass over the complete multi-file diagnostic bag).
@(private = "package")
_check_file_raw :: proc(c: ^Checker, file_id: binder.File_Id) {
	if c == nil || c.pb == nil || file_id == binder.FILE_ID_NONE {
		return
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || f.program == nil {
		return
	}
	if _file_has_ts_nocheck(c, file_id) {
		return
	}

	_ensure_file_node_cache(c, file_id)

	save_file := c.cur_file
	save_ret := c.cur_return_type
	save_inf := c.cur_inferred_returns
	save_cls := c.cur_class_sym
	save_this := c.cur_this_type
	save_non_arrow := c.in_non_arrow_fn
	save_async := c.in_async
	save_gen := c.in_generator
	save_const := c.in_const_context
	save_ctx := c.contextual_type

	c.cur_file = file_id
	c.cur_return_type = ct.TYPE_NONE
	c.cur_inferred_returns = nil
	c.cur_class_sym = binder.SYMBOL_ID_NONE
	c.cur_this_type = ct.TYPE_NONE
	c.in_non_arrow_fn = false
	c.in_async = false
	c.in_generator = false
	c.in_const_context = false
	c.contextual_type = ct.TYPE_NONE

	defer {
		c.cur_file = save_file
		c.cur_return_type = save_ret
		c.cur_inferred_returns = save_inf
		c.cur_class_sym = save_cls
		c.cur_this_type = save_this
		c.in_non_arrow_fn = save_non_arrow
		c.in_async = save_async
		c.in_generator = save_gen
		c.in_const_context = save_const
		c.contextual_type = save_ctx
	}

	// Reset monotonic per-file complexity budgets ONCE per file (NEVER per stmt/expr).
	c.file_instantiation_count = 0
	c.file_relation_steps = 0
	c.cross_file_instantiation_count = 0
	c.cross_file_relation_steps = 0
	c.cross_file_budget_depth = 0
	c.file_overload_probes = 0
	c.instantiation_limit_hits = 0
	c.file_aborted = false
	c.file_abort_diag_emitted = false
	c.file_had_complexity_error = false

	for stmt in f.program.body {
		if c.oom || c.file_aborted || c.store.budget_exceeded {
			break
		}
		c.instantiation_count = 0
		c.stmt_overload_probes = 0
		c.mapped_eval_depth = 0
		c.complexity_limit_emitted = false
		check_stmt(c, file_id, stmt)
		if _can_drain_pending_constraint_checks(c) {
			_drain_pending_constraint_checks(c)
		}
	}
	if _can_drain_pending_constraint_checks(c) {
		_drain_pending_constraint_checks(c)
	}
	_flush_decl_diags(c)

	if !_is_declaration_file(c, file_id) && _is_cjs_module_file(c, file_id) {
		if (.Has_Top_Level_Await in f.program.flags) || _stmts_have_top_level_await(f.program.body) {
			emit_diag(c, file_id, f.program.span, diag.DIAG_T_INVALID_IMPORT_EXPORT, "top_level_await_in_cjs", "ESM module", "top-level await")
		}
	}
}

@(private = "file", require_results)
_stmts_have_top_level_await :: proc(stmts: []ast.Stmt) -> bool {
	for s in stmts {
		if _stmt_has_top_level_await(s) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_stmt_has_top_level_await :: proc(stmt: ast.Stmt) -> bool {
	if stmt == nil {
		return false
	}
	#partial switch s in stmt {
	case ^ast.Expr_Stmt:
		return s != nil && _expr_has_top_level_await(s.expression)
	case ^ast.Variable_Declaration:
		if s == nil {
			return false
		}
		if s.kind == .Await_Using {
			return true
		}
		for &d in s.declarations {
			if _expr_has_top_level_await(d.init) {
				return true
			}
		}
	case ^ast.Block_Stmt:
		return s != nil && _stmts_have_top_level_await(s.body)
	case ^ast.If_Stmt:
		return s != nil && (_expr_has_top_level_await(s.test) || _stmt_has_top_level_await(s.consequent) || _stmt_has_top_level_await(s.alternate))
	case ^ast.While_Stmt:
		return s != nil && (_expr_has_top_level_await(s.test) || _stmt_has_top_level_await(s.body))
	case ^ast.Do_While_Stmt:
		return s != nil && (_stmt_has_top_level_await(s.body) || _expr_has_top_level_await(s.test))
	case ^ast.For_Stmt:
		if s == nil {
			return false
		}
		switch init in s.init {
		case ^ast.Variable_Declaration:
			if _stmt_has_top_level_await(init) {
				return true
			}
		case ast.Expr:
			if _expr_has_top_level_await(init) {
				return true
			}
		}
		return _expr_has_top_level_await(s.test) || _expr_has_top_level_await(s.update) || _stmt_has_top_level_await(s.body)
	case ^ast.For_In_Stmt:
		return s != nil && (_expr_has_top_level_await(s.right) || _stmt_has_top_level_await(s.body))
	case ^ast.For_Of_Stmt:
		return s != nil && (s.await || _expr_has_top_level_await(s.right) || _stmt_has_top_level_await(s.body))
	case ^ast.Switch_Stmt:
		if s == nil {
			return false
		}
		if _expr_has_top_level_await(s.discriminant) {
			return true
		}
		for cs in s.cases {
			if cs != nil && (_expr_has_top_level_await(cs.test) || _stmts_have_top_level_await(cs.consequent)) {
				return true
			}
		}
	case ^ast.Try_Stmt:
		if s == nil {
			return false
		}
		if s.block != nil && _stmts_have_top_level_await(s.block.body) {
			return true
		}
		if s.handler != nil && s.handler.body != nil && _stmts_have_top_level_await(s.handler.body.body) {
			return true
		}
		if s.finalizer != nil && _stmts_have_top_level_await(s.finalizer.body) {
			return true
		}
	case ^ast.Throw_Stmt:
		return s != nil && _expr_has_top_level_await(s.argument)
	case ^ast.Labeled_Stmt:
		return s != nil && _stmt_has_top_level_await(s.body)
	case ^ast.Export_Declaration:
		return s != nil && s.declaration != nil && _stmt_has_top_level_await(ast.decl_to_stmt(s.declaration))
	case ^ast.Export_Default_Declaration:
		if s != nil {
			if e, is_e := s.declaration.(ast.Expr); is_e {
				return _expr_has_top_level_await(e)
			}
		}
	}
	return false
}

@(private = "file", require_results)
_expr_has_top_level_await :: proc(expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	#partial switch e in expr {
	case ^ast.Await_Expr:
		return true
	case ^ast.Paren_Expr:
		return e != nil && _expr_has_top_level_await(e.expression)
	case ^ast.Unary_Expr:
		return e != nil && _expr_has_top_level_await(e.argument)
	case ^ast.Binary_Expr:
		return e != nil && (_expr_has_top_level_await(e.left) || _expr_has_top_level_await(e.right))
	case ^ast.Logical_Expr:
		return e != nil && (_expr_has_top_level_await(e.left) || _expr_has_top_level_await(e.right))
	case ^ast.Conditional_Expr:
		return e != nil && (_expr_has_top_level_await(e.test) || _expr_has_top_level_await(e.consequent) || _expr_has_top_level_await(e.alternate))
	case ^ast.Assignment_Expr:
		return e != nil && _expr_has_top_level_await(e.right)
	case ^ast.Sequence_Expr:
		if e != nil {
			for sub in e.expressions {
				if _expr_has_top_level_await(sub) {
					return true
				}
			}
		}
	case ^ast.Call_Expr:
		if e != nil {
			if _expr_has_top_level_await(e.callee) {
				return true
			}
			for arg in e.arguments {
				if ae, ok := ast.argument_as_expr(arg); ok && _expr_has_top_level_await(ae) {
					return true
				}
				if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp && sp_el != nil && _expr_has_top_level_await(sp_el.argument) {
					return true
				}
			}
		}
	case ^ast.New_Expr:
		if e != nil {
			if _expr_has_top_level_await(e.callee) {
				return true
			}
			for arg in e.arguments {
				if ae, ok := ast.argument_as_expr(arg); ok && _expr_has_top_level_await(ae) {
					return true
				}
			}
		}
	case ^ast.Static_Member_Expr:
		return e != nil && _expr_has_top_level_await(e.object)
	case ^ast.Computed_Member_Expr:
		return e != nil && (_expr_has_top_level_await(e.object) || _expr_has_top_level_await(e.expression))
	case ^ast.Array_Expr:
		if e != nil {
			for el in e.elements {
				if ae, ok := ast.array_elem_as_expr(el); ok {
					if _expr_has_top_level_await(ae) {
						return true
					}
				} else if sp_el, is_sp := el.(^ast.Spread_Element); is_sp && sp_el != nil && _expr_has_top_level_await(sp_el.argument) {
					return true
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			for prop in e.properties {
				#partial switch p in prop {
				case ^ast.Object_Property:
					if p != nil && _expr_has_top_level_await(p.value) {
						return true
					}
				case ^ast.Spread_Element:
					if p != nil && _expr_has_top_level_await(p.argument) {
						return true
					}
				}
			}
		}
	case ^ast.Template_Literal:
		if e != nil {
			for sub in e.expressions {
				if _expr_has_top_level_await(sub) {
					return true
				}
			}
		}
	case ^ast.Ts_As_Expr:
		return e != nil && _expr_has_top_level_await(e.expression)
	case ^ast.Ts_Satisfies_Expr:
		return e != nil && _expr_has_top_level_await(e.expression)
	case ^ast.Ts_Type_Assertion:
		return e != nil && _expr_has_top_level_await(e.expression)
	case ^ast.Ts_Non_Null_Expr:
		return e != nil && _expr_has_top_level_await(e.expression)
	case ^ast.Chain_Expr:
		if e != nil {
			switch ce in e.expression {
			case ^ast.Static_Member_Expr:
				return _expr_has_top_level_await(ce)
			case ^ast.Computed_Member_Expr:
				return _expr_has_top_level_await(ce)
			case ^ast.Private_Field_Expr:
				return ce != nil && _expr_has_top_level_await(ce.object)
			case ^ast.Call_Expr:
				return _expr_has_top_level_await(ce)
			case ^ast.Ts_Non_Null_Expr:
				return _expr_has_top_level_await(ce)
			}
		}
	}
	return false
}

// Type-check all top-level statements in a single file of `c.prog`.
// Standalone callers also get per-file `@ts-ignore` / `@ts-expect-error` filtering.
check_file :: proc(c: ^Checker, file_id: binder.File_Id) {
	if c == nil || c.pb == nil || file_id == binder.FILE_ID_NONE {
		return
	}
	diag_start := len(c.diags.items) if c.diags != nil else 0
	_check_file_raw(c, file_id)
	if c.diags == nil || _file_has_ts_nocheck(c, file_id) {
		return
	}
	f := binder.get_file(c.pb, file_id)
	if f != nil && f.sf != nil && _has_ts_suppression_marker(f.sf.text) {
		_apply_ts_comment_directives_for_file(c.prog, c.diags, f.sf.text, f.sf.id, f.sf.desc.base_offset, diag_start, c.heap_alloc)
	}
}

// Type-check all eligible user files in `prog` (skipping lib files and, when `skipLibCheck`
// is enabled, declaration files). Merges both program-load diagnostics and typechecker
// diagnostics cleanly into `diags` with owned string clones. Returns true iff zero errors.
@(require_results)
check_program :: proc(
	prog: ^program.Program,
	diags: ^diag.Diag_Bag,
	allocator: mem.Allocator = context.allocator,
) -> bool {
	if prog == nil {
		return false
	}

	local_bag: diag.Diag_Bag
	if err := diag.bag_init(&local_bag, diag.Bag_Options{unlimited = true}, allocator); err != .None {
		return false
	}
	defer diag.bag_destroy(&local_bag)

	c: Checker
	if err := checker_init(&c, prog, &local_bag, allocator); err != nil {
		return false
	}
	defer checker_destroy(&c)

	for meta in prog.files {
		if meta.kind == .Lib {
			continue
		}
		if prog.options.skip_lib_check && (meta.is_declaration_file || meta.is_external_lib) {
			continue
		}
		if _is_unchecked_js_file(prog, meta) {
			continue
		}
		if meta.prog == nil {
			continue
		}
		_check_file_raw(&c, meta.file_id)
	}

	_apply_ts_comment_directives_for_program(prog, &local_bag, allocator)

	if diags != nil {
		_ = diag.bag_merge_cloned(diags, &prog.diags)
		_ = diag.bag_merge_cloned(diags, &local_bag)
		diag.bag_sort_and_dedup(diags)
		return !diag.bag_has_errors(diags)
	}
	return !diag.bag_has_errors(&prog.diags) && !diag.bag_has_errors(&local_bag)
}

// Ergonomic single-call helper: loads in-memory files into a Program, initializes a Checker,
// checks all non-lib user files, and returns combined diagnostics plus the live Checker
// (enabling `get_type_at_node` queries in tests & tools).
@(require_results)
check_memory_files :: proc(
	files: []program.Memory_File,
	root_paths: []string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
	allocator: mem.Allocator = context.allocator,
) -> Check_Memory_Result {
	res := Check_Memory_Result{allocator = allocator}
	if d_err := diag.bag_init(&res.diags, {}, allocator); d_err != .None {
		return res
	}

	prog, _ := program.program_load_memory(files, root_paths, cfg, allocator)
	if prog == nil {
		return res
	}
	res.prog = prog

	chk, chk_err := new(Checker, allocator)
	if chk_err != .None || chk == nil {
		return res
	}
	res.checker = chk

	local_bag: diag.Diag_Bag
	if d_err := diag.bag_init(&local_bag, diag.Bag_Options{unlimited = true}, allocator); d_err != .None {
		return res
	}
	defer diag.bag_destroy(&local_bag)

	if c_err := checker_init(chk, prog, &local_bag, allocator); c_err != nil {
		chk.diags = nil
		return res
	}

	for meta in prog.files {
		if meta.kind == .Lib {
			continue
		}
		if prog.options.skip_lib_check && (meta.is_declaration_file || meta.is_external_lib) {
			continue
		}
		if _is_unchecked_js_file(prog, meta) {
			continue
		}
		if meta.prog == nil {
			continue
		}
		_check_file_raw(chk, meta.file_id)
	}

	_apply_ts_comment_directives_for_program(prog, &local_bag, allocator)

	// Clear borrowed pointer to stack-local `local_bag` before returning.
	chk.diags = nil
	chk.has_decl_diags = false
	diag.bag_destroy(&chk.decl_diags)
	_ = diag.bag_merge_cloned(&res.diags, &prog.diags)
	_ = diag.bag_merge_cloned(&res.diags, &local_bag)
	diag.bag_sort_and_dedup(&res.diags)

	res.has_errors = diag.bag_has_errors(&res.diags)
	res.ok = !res.has_errors
	return res
}

check_memory_result_destroy :: proc(res: ^Check_Memory_Result) {
	if res == nil {
		return
	}
	if res.checker != nil {
		checker_destroy(res.checker)
		if res.allocator.procedure != nil {
			free(res.checker, res.allocator)
		}
	}
	diag.bag_destroy(&res.diags)
	program.program_destroy(res.prog)
	res^ = {}
}

// Query the cached or computed type of AST node `node_id` in `file_id`.
@(require_results)
get_type_at_node :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
) -> ct.Type_Id {
	if c == nil || c.pb == nil || file_id == binder.FILE_ID_NONE || node_id == syntax.NODE_ID_NONE {
		return ct.TYPE_NONE
	}
	if int(file_id) < len(c.node_types) {
		nt := c.node_types[file_id]
		if int(node_id) < len(nt) && nt[node_id] != ct.TYPE_NONE {
			return nt[node_id]
		}
	}

	f := binder.get_file(c.pb, file_id)
	if f == nil || int(node_id) >= len(f.nodes) {
		return ct.TYPE_NONE
	}

	// Check if node has a direct bound symbol.
	if int(node_id) < len(f.node_symbol) {
		sym_id := f.node_symbol[node_id]
		if sym_id != binder.SYMBOL_ID_NONE {
			sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id))
			if sym != nil {
				if (sym.flags & binder.SYMBOL_VALUE_MASK) != {} || .Alias in sym.flags {
					return get_type_of_symbol(c, sym_id)
				}
				return get_declared_type_of_symbol(c, sym_id)
			}
		}
	}

	// If it is a Ts_Type node, evaluate directly.
	node := f.nodes[node_id]
	if expr, is_expr := _ast_node_as_expr(node); is_expr {
		return check_expr(c, file_id, expr)
	}
	return ct.TYPE_NONE
}

@(private = "file")
_resolve_lazy_anon_for_print :: proc(c: ^Checker, id: ct.Type_Id, depth: int) {
	if c == nil || id < ct.TYPE_FIRST_DYNAMIC || depth <= 0 {
		return
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return
	}
	#partial switch h.kind {
	case .Object:
		if (.Instantiated in h.object_flags) && (.Reference not_in h.object_flags) && (.Members_Resolved not_in h.object_flags) {
			ensure_object_members_resolved(c, id)
		}
		if depth > 1 {
			if obj := ct.store_object(&c.store, id); obj != nil {
				n := min(len(ct.object_props(&c.store, obj)), 8)
				for i in 0 ..< n {
					pt := ct.object_props(&c.store, ct.store_object(&c.store, id))[i].type_id
					_resolve_lazy_anon_for_print(c, pt, depth - 1)
				}
			}
		}
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			n := min(len(u.types), 8)
			for i in 0 ..< n {
				mt := ct.store_union(&c.store, id).types[i]
				_resolve_lazy_anon_for_print(c, mt, depth - 1)
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			n := min(len(inter.types), 8)
			for i in 0 ..< n {
				mt := ct.store_intersection(&c.store, id).types[i]
				_resolve_lazy_anon_for_print(c, mt, depth - 1)
			}
		}
	}
}

// Format a Type_Id into a compact string allocated on `c.arena`.
@(require_results)
type_string :: proc(c: ^Checker, id: ct.Type_Id, max_depth: int = 8) -> string {
	if c == nil {
		return ""
	}
	_resolve_lazy_anon_for_print(c, id, min(max_depth, 2))
	return ct.type_to_string_layered(&c.store, &c.pb.interner, &c.interner, c.pb_atom_count, id, arena.allocator(&c.arena), max_depth)
}

// Format a property key atom for user-facing diagnostics, translating internal
// `\x00__sym#<id>` keys into readable `[BRAND]` / `[Symbol.iterator]` names.
@(private = "package", require_results)
prop_display_name :: proc(c: ^Checker, atom: str.Atom) -> string {
	if c == nil || atom == str.ATOM_NONE {
		return ""
	}
	raw := atom_str(c, atom)
	if len(raw) == 0 || raw[0] != 0 {
		return raw
	}
	return ct.format_prop_name_layered(&c.store, &c.pb.interner, &c.interner, c.pb_atom_count, atom, arena.allocator(&c.arena))
}

// =============================================================================
// Internal Cache, Interner & Diagnostic Helpers
// =============================================================================

@(private = "package")
_ensure_file_node_cache :: proc(c: ^Checker, file_id: binder.File_Id) {
	if int(file_id) >= len(c.node_types) || c.node_types[file_id] != nil {
		return
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil {
		return
	}
	n := len(f.nodes)
	if n == 0 {
		return
	}
	sl, err := make([]ct.Type_Id, n, arena.allocator(&c.arena))
	if err != nil {
		c.oom = true
		return
	}
	c.node_types[file_id] = sl
}

@(private = "package")
_cache_node_type :: #force_inline proc(
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
	tid: ct.Type_Id,
) {
	if file_id == binder.FILE_ID_NONE || node_id == syntax.NODE_ID_NONE || int(file_id) >= len(c.node_types) {
		return
	}
	if c.node_types[file_id] == nil {
		_ensure_file_node_cache(c, file_id)
	}
	nt := c.node_types[file_id]
	if int(node_id) < len(nt) {
		nt[node_id] = tid
	}
}

@(private = "package", require_results)
_get_cached_node_type :: #force_inline proc "contextless" (
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
) -> ct.Type_Id {
	if file_id == binder.FILE_ID_NONE || node_id == syntax.NODE_ID_NONE || int(file_id) >= len(c.node_types) {
		return ct.TYPE_NONE
	}
	nt := c.node_types[file_id]
	if int(node_id) < len(nt) {
		return nt[node_id]
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_intern_str_local :: #force_no_inline proc(c: ^Checker, s: string) -> str.Atom {
	local_atom, err := str.interner_intern_copy(&c.interner, s)
	if err != nil {
		c.oom = true
		return str.ATOM_NONE
	}
	return str.Atom(c.pb_atom_count + u32(local_atom))
}

@(private = "package", require_results)
intern_str :: #force_inline proc(c: ^Checker, s: string) -> str.Atom {
	if atom, ok := str.interner_lookup(&c.pb.interner, s); ok {
		return atom
	}
	return _intern_str_local(c, s)
}

// =============================================================================
// Zero-Allocation Stack-Backed Temporary Slice Helpers (Cold Heap Fallback)
// =============================================================================

@(private = "package", require_results)
_stack_or_heap_copy :: #force_inline proc(
	src: []$T,
	stack: []T,
	alloc: mem.Allocator,
) -> (dst: []T, on_heap: bool) {
	n := len(src)
	if n == 0 {
		return nil, false
	}
	if n <= len(stack) {
		dst = stack[:n]
	} else {
		dst, _ = non_zero_make([]T, n, alloc)
		if dst == nil {
			return nil, false
		}
		on_heap = true
	}
	if n <= 4 {
		for i in 0 ..< n {
			dst[i] = src[i]
		}
	} else {
		copy(dst, src)
	}
	return dst, on_heap
}

@(private = "package", require_results)
_stack_or_heap_alloc :: #force_inline proc(
	$T: typeid,
	stack: []T,
	n: int,
	alloc: mem.Allocator,
) -> (dst: []T, on_heap: bool) {
	if n <= 0 {
		return nil, false
	}
	if n <= len(stack) {
		return stack[:n], false
	}
	dst, _ = non_zero_make([]T, n, alloc)
	return dst, dst != nil
}

@(private = "package", require_results)
atom_str :: #force_inline proc "contextless" (c: ^Checker, atom: str.Atom) -> string {
	if u32(atom) < c.pb_atom_count {
		return str.interner_str(&c.pb.interner, atom)
	}
	return str.interner_str(&c.interner, str.Atom(u32(atom) - c.pb_atom_count))
}

@(private = "package", require_results)
lookup_pb_atom :: #force_inline proc(c: ^Checker, s: string) -> (str.Atom, bool) {
	return str.interner_lookup(&c.pb.interner, s)
}

@(private = "package", require_results)
source_id_for_file :: #force_inline proc "contextless" (c: ^Checker, file_id: binder.File_Id) -> sp.Source_Id {
	f := binder.get_file(c.pb, file_id)
	if f == nil || f.sf == nil {
		return sp.SOURCE_ID_NONE
	}
	return f.sf.id
}

@(private = "file", require_results)
_has_suffix_bytes :: #force_inline proc "contextless" (s: string, suffix: string) -> bool {
	return len(s) >= len(suffix) && s[len(s) - len(suffix):] == suffix
}

@(private = "package", require_results)
_is_plain_js_path :: proc "contextless" (path: string) -> bool {
	return _has_suffix_bytes(path, ".js") ||
		_has_suffix_bytes(path, ".jsx") ||
		_has_suffix_bytes(path, ".mjs") ||
		_has_suffix_bytes(path, ".cjs")
}

@(private = "file")
_Ts_Check_Pragma :: enum u8 {
	None     = 0,
	Check    = 1,
	No_Check = 2,
}

@(private = "file", require_results)
_is_pragma_word_char :: #force_inline proc "contextless" (b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b == '-'
}

// Scan leading trivia at the top of `src` for `// @ts-check` or `// @ts-nocheck` pragmas.
// Stops immediately at the first non-trivia code token (O(1) on normal files; last pragma wins).
@(private = "file", require_results)
_scan_ts_check_pragma :: proc "contextless" (src: string) -> _Ts_Check_Pragma {
	n := len(src)
	if n < 10 {
		return .None
	}
	i := 0
	// Skip UTF-8 BOM.
	if n >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
		i = 3
	}
	// Skip optional shebang line.
	if i + 1 < n && src[i] == '#' && src[i + 1] == '!' {
		i += 2
		for i < n && src[i] != '\n' && src[i] != '\r' {
			i += 1
		}
	}

	result := _Ts_Check_Pragma.None
	for i < n {
		// Skip whitespace & line breaks.
		for i < n {
			b := src[i]
			if b == ' ' || b == '\t' || b == '\r' || b == '\n' || b == '\v' || b == '\f' {
				i += 1
			} else {
				break
			}
		}
		if i + 1 >= n || src[i] != '/' {
			break
		}
		if src[i + 1] == '/' {
			// Single-line comment `// ...` or `/// ...`.
			i += 2
			line_start := i
			for i < n && src[i] != '\n' && src[i] != '\r' {
				i += 1
			}
			line_end := i
			p := line_start
			for p < line_end && src[p] == '/' {
				p += 1
			}
			for p < line_end && (src[p] == ' ' || src[p] == '\t') {
				p += 1
			}
			if p < line_end && src[p] == '@' {
				rem := src[p + 1:line_end]
				if len(rem) >= 10 && rem[:10] == "ts-nocheck" && (len(rem) == 10 || !_is_pragma_word_char(rem[10])) {
					result = .No_Check
				} else if len(rem) >= 8 && rem[:8] == "ts-check" && (len(rem) == 8 || !_is_pragma_word_char(rem[8])) {
					result = .Check
				}
			}
			continue
		}
		if src[i + 1] == '*' {
			// Skip leading block comment `/* ... */`.
			i += 2
			for i + 1 < n && !(src[i] == '*' && src[i + 1] == '/') {
				i += 1
			}
			if i + 1 < n {
				i += 2
			} else {
				i = n
			}
			continue
		}
		break
	}
	return result
}

@(private = "package", require_results)
_has_ts_check_directive :: proc "contextless" (src: string) -> bool {
	return _scan_ts_check_pragma(src) == .Check
}

@(private = "package", require_results)
_has_ts_nocheck_directive :: proc "contextless" (src: string) -> bool {
	return _scan_ts_check_pragma(src) == .No_Check
}

@(private = "file")
_Ts_Directive_Kind :: enum u8 {
	None         = 0,
	Ignore       = 1,
	Expect_Error = 2,
}

@(private = "file")
_Ts_Comment_Directive :: struct {
	line: u32,
	span: sp.Span,
	kind: _Ts_Directive_Kind,
	used: bool,
}

@(private = "file", require_results)
_match_ts_comment_directive :: proc "contextless" (
	src: string,
	start, end: int,
	multiline: bool,
) -> _Ts_Directive_Kind {
	pos := start
	if multiline {
		for pos < end && (src[pos] == ' ' || src[pos] == '\t') {
			pos += 1
		}
		for pos < end && (src[pos] == '/' || src[pos] == '*') {
			pos += 1
		}
	} else {
		pos += 2
		for pos < end && src[pos] == '/' {
			pos += 1
		}
	}
	for pos < end && (src[pos] == ' ' || src[pos] == '\t') {
		pos += 1
	}
	if pos >= end || src[pos] != '@' {
		return .None
	}
	pos += 1
	rem := src[pos:end]
	if len(rem) >= 15 && rem[:15] == "ts-expect-error" {
		return .Expect_Error
	}
	if len(rem) >= 9 && rem[:9] == "ts-ignore" {
		return .Ignore
	}
	return .None
}

@(private = "file", require_results)
_line_of_local_offset :: proc "contextless" (line_starts: []u32, local_off: u32) -> u32 {
	lo := u32(0)
	hi := u32(len(line_starts))
	for lo + 1 < hi {
		mid := lo + (hi - lo) / 2
		if line_starts[mid] <= local_off {
			lo = mid
		} else {
			hi = mid
		}
	}
	return lo
}

@(private = "file", require_results)
_find_directive_on_line :: proc "contextless" (directives: []_Ts_Comment_Directive, line: u32) -> ^_Ts_Comment_Directive {
	lo := 0
	hi := len(directives)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if directives[mid].line == line {
			return &directives[mid]
		}
		if directives[mid].line < line {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return nil
}

@(private = "file")
_record_ts_directive :: proc(
	directives: ^[dynamic]_Ts_Comment_Directive,
	line: u32,
	base_offset: u32,
	start, end: int,
	kind: _Ts_Directive_Kind,
) {
	entry := _Ts_Comment_Directive{
		line = line,
		span = sp.Span{start = base_offset + u32(start), end = base_offset + u32(end)},
		kind = kind,
		used = false,
	}
	if len(directives^) > 0 && directives^[len(directives^) - 1].line == line {
		directives^[len(directives^) - 1] = entry
		return
	}
	_, _ = append(directives, entry)
}

@(private = "file", require_results)
_is_js_ident_start :: #force_inline proc "contextless" (b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_' || b == '$'
}

@(private = "file", require_results)
_is_js_ident_part :: #force_inline proc "contextless" (b: u8) -> bool {
	return _is_js_ident_start(b) || (b >= '0' && b <= '9')
}

@(private = "file", require_results)
_is_regex_prefix_keyword :: proc "contextless" (word: string) -> bool {
	switch word {
	case "return", "case", "throw", "in", "of", "instanceof", "typeof",
	     "void", "delete", "yield", "await", "new", "do", "else",
	     "extends", "export", "default", "import":
		return true
	}
	return false
}

// Single-pass SIMD scan returning true iff `src` contains `"@ts-ignore"` or `"@ts-expect-error"`.
// Matches `'@'` at `pos` paired with `'-'` at `pos + 3` across 32-byte chunks so JSDoc-heavy
// files (`@param`, `@returns`, `@example`, `@type`, `@throws`) hit zero scalar fallbacks.
@(private = "package", require_results)
_has_ts_suppression_marker :: proc "contextless" (src: string) -> bool {
	n := len(src)
	if n < 10 {
		return false
	}
	raw := raw_data(src)
	v_at32 := simd.u8x32('@')
	v_dash32 := simd.u8x32('-')

	i := 0
	for i + 35 <= n {
		c0 := intrinsics.unaligned_load((^simd.u8x32)(raw[i:]))
		c3 := intrinsics.unaligned_load((^simd.u8x32)(raw[i + 3:]))
		eq := simd.lanes_eq(c0, v_at32) & simd.lanes_eq(c3, v_dash32)
		mask := transmute(u32)simd.extract_msbs(eq)
		for mask != 0 {
			bit := intrinsics.count_trailing_zeros(mask)
			mask &= mask - 1
			pos := i + int(bit)
			if raw[pos + 1] == 't' && raw[pos + 2] == 's' {
				if pos + 10 <= n && src[pos + 4:pos + 10] == "ignore" {
					return true
				}
				if pos + 16 <= n && src[pos + 4:pos + 16] == "expect-error" {
					return true
				}
			}
		}
		i += 32
	}

	v_at16 := simd.u8x16('@')
	v_dash16 := simd.u8x16('-')
	for i + 19 <= n {
		c0 := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
		c3 := intrinsics.unaligned_load((^simd.u8x16)(raw[i + 3:]))
		eq := simd.lanes_eq(c0, v_at16) & simd.lanes_eq(c3, v_dash16)
		mask := transmute(u16)simd.extract_msbs(eq)
		for mask != 0 {
			bit := intrinsics.count_trailing_zeros(mask)
			mask &= mask - 1
			pos := i + int(bit)
			if raw[pos + 1] == 't' && raw[pos + 2] == 's' {
				if pos + 10 <= n && src[pos + 4:pos + 10] == "ignore" {
					return true
				}
				if pos + 16 <= n && src[pos + 4:pos + 16] == "expect-error" {
					return true
				}
			}
		}
		i += 16
	}

	limit := n - 10
	for i <= limit {
		if raw[i] == '@' && raw[i + 3] == '-' && raw[i + 1] == 't' && raw[i + 2] == 's' {
			if src[i + 4:i + 10] == "ignore" {
				return true
			}
			if i + 16 <= n && src[i + 4:i + 16] == "expect-error" {
				return true
			}
		}
		i += 1
	}
	return false
}

// Post-check pass over ALL eligible checkable user files in `prog` applying
// `// @ts-ignore` and `// @ts-expect-error` directives across the complete diagnostic bag
// (including cross-file diagnostics emitted lazily while checking another file or worker).
@(private = "package")
_apply_ts_comment_directives_for_program :: proc(
	prog: ^program.Program,
	bag: ^diag.Diag_Bag,
	allocator: mem.Allocator,
) {
	if prog == nil || bag == nil {
		return
	}
	for meta in prog.files {
		if meta.kind == .Lib || meta.prog == nil || meta.sf == nil {
			continue
		}
		if prog.options.skip_lib_check && (meta.is_declaration_file || meta.is_external_lib) {
			continue
		}
		if _is_unchecked_js_file(prog, meta) {
			continue
		}
		src := meta.sf.text
		// Single-pass SIMD fast path: skip files without `@ts-ignore` / `@ts-expect-error` with ZERO allocations!
		if !_has_ts_suppression_marker(src) {
			continue
		}
		if _has_ts_nocheck_directive(src) {
			continue
		}
		_apply_ts_comment_directives_for_file(prog, bag, src, meta.sf.id, meta.sf.desc.base_offset, 0, allocator)
	}
}

@(private = "file")
_apply_ts_comment_directives_for_file :: proc(
	prog: ^program.Program,
	bag: ^diag.Diag_Bag,
	src: string,
	src_id: sp.Source_Id,
	base_offset: u32,
	diag_start: int,
	allocator: mem.Allocator,
) {
	if bag == nil {
		return
	}
	n := len(src)
	line_starts, ls_err := make([dynamic]u32, 0, max(16, n / 40), allocator)
	if ls_err != nil {
		return
	}
	defer delete(line_starts)

	line_is_trivia, lt_err := make([dynamic]bool, 0, max(16, n / 40), allocator)
	if lt_err != nil {
		return
	}
	defer delete(line_is_trivia)

	directives, dir_err := make([dynamic]_Ts_Comment_Directive, 0, 8, allocator)
	if dir_err != nil {
		return
	}
	defer delete(directives)

	_, _ = append(&line_starts, u32(0))
	_, _ = append(&line_is_trivia, true)

	// Single comment-, string-, template-, and regex-aware scan over `src` collecting line starts,
	// blank/comment-only line flags, and `@ts-ignore` / `@ts-expect-error` directives.
	tpl_brace_stack: [dynamic; 16]int
	in_template := false
	can_start_regex := true
	i := 0
	for i < n {
		cur_line := u32(len(line_starts) - 1)
		b := src[i]

		if in_template {
			if b == '\\' && i + 1 < n {
				i += 1
				if src[i] == '\r' && i + 1 < n && src[i + 1] == '\n' {
					i += 2
					_, _ = append(&line_starts, u32(i))
					_, _ = append(&line_is_trivia, false)
				} else if src[i] == '\n' || src[i] == '\r' {
					i += 1
					_, _ = append(&line_starts, u32(i))
					_, _ = append(&line_is_trivia, false)
				} else {
					i += 1
				}
				continue
			}
			if b == '`' {
				in_template = false
				can_start_regex = false
				i += 1
				continue
			}
			if b == '$' && i + 1 < n && src[i + 1] == '{' {
				in_template = false
				can_start_regex = true
				if len(tpl_brace_stack) < cap(tpl_brace_stack) {
					append(&tpl_brace_stack, 1)
				}
				i += 2
				continue
			}
			if b == '\r' || b == '\n' {
				if b == '\r' && i + 1 < n && src[i + 1] == '\n' {
					i += 2
				} else {
					i += 1
				}
				_, _ = append(&line_starts, u32(i))
				_, _ = append(&line_is_trivia, false)
				continue
			}
			i += 1
			continue
		}

		// Line breaks.
		if b == '\r' || b == '\n' {
			if b == '\r' && i + 1 < n && src[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
			_, _ = append(&line_starts, u32(i))
			_, _ = append(&line_is_trivia, true)
			continue
		}

		// Horizontal whitespace.
		if b == ' ' || b == '\t' || b == '\v' || b == '\f' {
			i += 1
			continue
		}

		// Comments (`//` and `/* ... */`) and regex literals (`/.../flags`).
		if b == '/' {
			if i + 1 < n {
				next := src[i + 1]
				if next == '/' {
					start := i
					i += 2
					for i < n && src[i] != '\n' && src[i] != '\r' {
						i += 1
					}
					if kind := _match_ts_comment_directive(src, start, i, false); kind != .None {
						_record_ts_directive(&directives, cur_line, base_offset, start, i, kind)
					}
					continue
				}
				if next == '*' {
					start := i
					last_line_start := start
					i += 2
					for i < n {
						if src[i] == '*' && i + 1 < n && src[i + 1] == '/' {
							i += 2
							break
						}
						if src[i] == '\r' || src[i] == '\n' {
							if src[i] == '\r' && i + 1 < n && src[i + 1] == '\n' {
								i += 2
							} else {
								i += 1
							}
							_, _ = append(&line_starts, u32(i))
							_, _ = append(&line_is_trivia, true)
							last_line_start = i
							continue
						}
						i += 1
					}
					end_line := u32(len(line_starts) - 1)
					if kind := _match_ts_comment_directive(src, last_line_start, i, true); kind != .None {
						_record_ts_directive(&directives, end_line, base_offset, last_line_start, i, kind)
					}
					continue
				}
			}

			line_is_trivia[cur_line] = false
			if can_start_regex {
				// Scan JS regex literal (`/.../flags`) respecting escapes `\.` and character classes `[...]`.
				i += 1
				in_class := false
				for i < n {
					rb := src[i]
					if rb == '\\' && i + 1 < n {
						if src[i + 1] == '\n' || src[i + 1] == '\r' {
							break
						}
						i += 2
						continue
					}
					if rb == '\n' || rb == '\r' {
						break
					}
					if rb == '[' {
						in_class = true
						i += 1
						continue
					}
					if rb == ']' && in_class {
						in_class = false
						i += 1
						continue
					}
					if rb == '/' && !in_class {
						i += 1
						for i < n && _is_js_ident_part(src[i]) {
							i += 1
						}
						break
					}
					i += 1
				}
				can_start_regex = false
				continue
			}

			// Division operator (`/` or `/=`).
			if i + 1 < n && src[i + 1] == '=' {
				i += 2
			} else {
				i += 1
			}
			can_start_regex = true
			continue
		}

		// Single- or double-quoted string literal (terminates at unescaped line break).
		if b == '\'' || b == '"' {
			line_is_trivia[cur_line] = false
			quote := b
			i += 1
			for i < n {
				c_b := src[i]
				if c_b == '\\' && i + 1 < n {
					i += 1
					if src[i] == '\r' && i + 1 < n && src[i + 1] == '\n' {
						i += 2
						_, _ = append(&line_starts, u32(i))
						_, _ = append(&line_is_trivia, false)
					} else if src[i] == '\n' || src[i] == '\r' {
						i += 1
						_, _ = append(&line_starts, u32(i))
						_, _ = append(&line_is_trivia, false)
					} else {
						i += 1
					}
					continue
				}
				if c_b == quote {
					i += 1
					break
				}
				if c_b == '\n' || c_b == '\r' {
					break
				}
				i += 1
			}
			can_start_regex = false
			continue
		}

		// Template literal start.
		if b == '`' {
			line_is_trivia[cur_line] = false
			in_template = true
			can_start_regex = false
			i += 1
			continue
		}

		// Identifier or keyword (tracks expression-prefix keywords that allow a regex next).
		if _is_js_ident_start(b) {
			line_is_trivia[cur_line] = false
			start := i
			i += 1
			for i < n && _is_js_ident_part(src[i]) {
				i += 1
			}
			can_start_regex = _is_regex_prefix_keyword(src[start:i])
			continue
		}

		// Numeric literal.
		if b >= '0' && b <= '9' {
			line_is_trivia[cur_line] = false
			i += 1
			for i < n && (_is_js_ident_part(src[i]) || src[i] == '.') {
				i += 1
			}
			can_start_regex = false
			continue
		}

		// Track nested `${ ... }` braces inside template literals.
		if len(tpl_brace_stack) > 0 {
			if b == '{' {
				tpl_brace_stack[len(tpl_brace_stack) - 1] += 1
			} else if b == '}' {
				top := tpl_brace_stack[len(tpl_brace_stack) - 1] - 1
				if top <= 0 {
					_ = pop(&tpl_brace_stack)
					in_template = true
					can_start_regex = false
					line_is_trivia[cur_line] = false
					i += 1
					continue
				} else {
					tpl_brace_stack[len(tpl_brace_stack) - 1] = top
				}
			}
		}

		line_is_trivia[cur_line] = false
		if (b == '+' || b == '-') && i + 1 < n && src[i + 1] == b {
			// Preserve `can_start_regex`: postfix `x++ / 2` keeps false, prefix `++x` keeps true.
			i += 2
			continue
		}
		switch b {
		case '=', '(', '[', '{', '}', ',', ';', ':', '!', '&', '|', '?', '+', '-', '*', '%', '^', '~', '<', '>':
			can_start_regex = true
		case ')', ']', '.':
			can_start_regex = false
		}
		i += 1
	}

	if len(directives) == 0 {
		return
	}

	// Mark any `@ts-expect-error` satisfied by a read-only parser/binder diagnostic in `prog.diags`
	// or by a program-level diagnostic already suppressed during program load (e.g. TS2307).
	if prog != nil {
		for &pd in prog.diags.items {
			if pd.source_id != src_id {
				continue
			}
			local_off := pd.span.start - base_offset if pd.span.start >= base_offset else 0
			d_line := _line_of_local_offset(line_starts[:], local_off)
			for line := int(d_line) - 1; line >= 0; line -= 1 {
				if dir := _find_directive_on_line(directives[:], u32(line)); dir != nil {
					dir.used = true
					break
				}
				if !line_is_trivia[line] {
					break
				}
			}
		}
		for sd in prog.suppressed_diags {
			if sd.source_id != src_id {
				continue
			}
			local_off := sd.span.start - base_offset if sd.span.start >= base_offset else 0
			d_line := _line_of_local_offset(line_starts[:], local_off)
			for line := int(d_line) - 1; line >= 0; line -= 1 {
				if dir := _find_directive_on_line(directives[:], u32(line)); dir != nil {
					dir.used = true
					break
				}
				if !line_is_trivia[line] {
					break
				}
			}
		}
	}

	// Filter checker diagnostics in `bag.items[diag_start:]` belonging to `src_id`.
	write_idx := diag_start
	for idx := diag_start; idx < len(bag.items); idx += 1 {
		d := bag.items[idx]
		if d.source_id != src_id {
			bag.items[write_idx] = d
			write_idx += 1
			continue
		}

		local_off := d.span.start - base_offset if d.span.start >= base_offset else 0
		d_line := _line_of_local_offset(line_starts[:], local_off)
		suppressed := false
		for line := int(d_line) - 1; line >= 0; line -= 1 {
			if dir := _find_directive_on_line(directives[:], u32(line)); dir != nil {
				dir.used = true
				suppressed = true
				break
			}
			if !line_is_trivia[line] {
				break
			}
		}

		if suppressed {
			#partial switch d.severity {
			case .Error:
				if bag.error_count > 0 {
					bag.error_count -= 1
				}
			case .Warning:
				if bag.warning_count > 0 {
					bag.warning_count -= 1
				}
			}
			if bag.owns_cloned_strings {
				diag.diag_destroy_cloned(&d, bag.allocator)
			}
			continue
		}

		bag.items[write_idx] = d
		write_idx += 1
	}
	resize(&bag.items, write_idx)

	// Emit diagnostic for every unused `@ts-expect-error` directive.
	for dir in directives {
		if dir.kind == .Expect_Error && !dir.used {
			diag.bag_push(bag, diag.Diagnostic{
				span      = dir.span,
				source_id = src_id,
				code      = diag.DIAG_T_INVALID_ASSERTION,
				severity  = .Error,
				tag       = "unused_ts_expect_error",
				expected  = "error",
				found     = "@ts-expect-error",
			})
		}
	}
}

// Return true iff `meta` is a plain JS/JSX file that should NOT be typechecked
// (i.e. `allowJs` without `checkJs` and without `// @ts-check`).
@(private = "package", require_results)
_is_unchecked_js_file :: proc "contextless" (prog: ^program.Program, meta: program.Program_File_Meta) -> bool {
	if prog == nil || meta.user_data_host != .None || !_is_plain_js_path(meta.path) {
		return false
	}
	if prog.options.check_js {
		return false
	}
	if meta.sf != nil && _has_ts_check_directive(meta.sf.text) {
		return false
	}
	return true
}

@(private = "package", require_results)
_file_has_ts_nocheck :: proc "contextless" (c: ^Checker, file_id: binder.File_Id) -> bool {
	if c == nil || file_id == binder.FILE_ID_NONE {
		return false
	}
	if int(file_id) < len(c.file_nocheck_cache) {
		cached := c.file_nocheck_cache[file_id]
		if cached != 0 {
			return cached == 2
		}
		is_nocheck := false
		if c.prog != nil && int(file_id) < len(c.prog.files) {
			if sf := c.prog.files[file_id].sf; sf != nil {
				is_nocheck = _has_ts_nocheck_directive(sf.text)
			}
		} else if c.pb != nil {
			if f := binder.get_file(c.pb, file_id); f != nil && f.sf != nil {
				is_nocheck = _has_ts_nocheck_directive(f.sf.text)
			}
		}
		c.file_nocheck_cache[file_id] = 2 if is_nocheck else 1
		return is_nocheck
	}
	if c.prog != nil && int(file_id) < len(c.prog.files) {
		if sf := c.prog.files[file_id].sf; sf != nil {
			return _has_ts_nocheck_directive(sf.text)
		}
	}
	return false
}

// Return true iff diagnostics emitted for `file_id` should be suppressed
// (all standard lib files, plus declaration files / external libs under `skipLibCheck`,
// plain JS files when `checkJs` is disabled, and `// @ts-nocheck` files).
@(private = "package", require_results)
_should_suppress_diags_for_file :: proc "contextless" (c: ^Checker, file_id: binder.File_Id) -> bool {
	if c == nil || c.prog == nil || file_id == binder.FILE_ID_NONE {
		return false
	}
	if int(file_id) < len(c.prog.files) {
		meta := c.prog.files[file_id]
		if meta.kind == .Lib {
			return true
		}
		if c.opts.skip_lib_check && (meta.is_declaration_file || meta.is_external_lib) {
			return true
		}
		if _is_unchecked_js_file(c.prog, meta) {
			return true
		}
		if _file_has_ts_nocheck(c, file_id) {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_enter_cross_file_budget :: proc "contextless" (c: ^Checker, decl_file: binder.File_Id) -> Cross_File_Budget_Guard {
	if c == nil || decl_file == binder.FILE_ID_NONE || c.cur_file == binder.FILE_ID_NONE || decl_file == c.cur_file {
		return {}
	}
	if c.cross_file_budget_depth >= 32 {
		return {}
	}
	is_outer := c.cross_file_budget_depth == 0
	if is_outer {
		if c.cross_file_instantiation_count >= CROSS_FILE_INSTANTIATION_BUDGET ||
			c.cross_file_relation_steps >= CROSS_FILE_RELATION_BUDGET {
			return {}
		}
		guard := Cross_File_Budget_Guard{
			active               = true,
			is_outer             = true,
			saved_inst_count     = c.instantiation_count,
			saved_file_inst      = c.file_instantiation_count,
			saved_file_rel_steps = c.file_relation_steps,
		}
		c.cross_file_budget_depth += 1
		c.instantiation_count = 0
		c.file_instantiation_count = c.cross_file_instantiation_count
		c.file_relation_steps = c.cross_file_relation_steps
		return guard
	}
	if c.file_instantiation_count >= CROSS_FILE_INSTANTIATION_BUDGET ||
		c.file_relation_steps >= CROSS_FILE_RELATION_BUDGET {
		return {}
	}
	guard := Cross_File_Budget_Guard{
		active           = true,
		is_outer         = false,
		saved_inst_count = c.instantiation_count,
	}
	c.cross_file_budget_depth += 1
	c.instantiation_count = 0
	return guard
}

@(private = "package")
_exit_cross_file_budget :: proc "contextless" (c: ^Checker, guard: Cross_File_Budget_Guard) {
	if !guard.active || c == nil {
		return
	}
	c.cross_file_budget_depth -= 1
	c.instantiation_count = guard.saved_inst_count
	if guard.is_outer {
		c.cross_file_instantiation_count = c.file_instantiation_count
		c.cross_file_relation_steps = c.file_relation_steps
		c.file_instantiation_count = guard.saved_file_inst
		c.file_relation_steps = guard.saved_file_rel_steps
	}
}

// Return true iff `ref` is a module/global/namespace-level declaration (or declared in another file),
// whose own declaration-level diagnostics are invariant under speculative caller probes (`c.diags = nil`).
@(private = "package", require_results)
_is_module_level_decl :: proc(c: ^Checker, ref: binder.Node_Ref) -> bool {
	if c == nil || ref.file == binder.FILE_ID_NONE {
		return false
	}
	f := binder.get_file(c.pb, ref.file)
	if f == nil || ref.node == syntax.NODE_ID_NONE || int(ref.node) >= len(f.parents) {
		return false
	}
	cur := f.parents[ref.node]
	for _ in 0 ..< 8 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return false
		}
		#partial switch _ in f.nodes[cur] {
		case ^ast.Program, ^ast.Ts_Module_Block:
			return true
		case ^ast.Export_Declaration, ^ast.Export_Default_Declaration, ^ast.Variable_Declaration,
		     ^ast.Ts_Type_Parameter_Declaration, ^ast.Ts_Type_Parameter, ^ast.Ts_Interface_Body,
		     ^ast.Ts_Module_Declaration, ^ast.Ts_Type_Alias_Declaration,
		     ^ast.Ts_Interface_Declaration, ^ast.Class_Node, ^ast.Function_Node:
			cur = f.parents[cur]
		case:
			return false
		}
	}
	return false
}

// Choose the diagnostic bag to use while lazily resolving a declaration `ref`:
// - Always `nil` when `ref.file` is suppressed (`.Lib`, `.d.ts` under `skipLibCheck`, `@ts-nocheck`, unchecked JS).
// - Routes module-level / cross-file declarations into `c.decl_diags` so neither speculative
//   `c.diags = nil` probes nor `overloads.odin`/`inference.odin` `diag.bag_rewind` checkpoints can
//   drop declaration errors OR falsely reject overloads due to lazy first-time declaration resolution.
// - Preserves active `c.diags` for local declarations inside function/callback bodies.
@(private = "package", require_results)
_decl_diags_for_file :: proc(c: ^Checker, ref: binder.Node_Ref) -> ^diag.Diag_Bag {
	if c == nil || _should_suppress_diags_for_file(c, ref.file) {
		return nil
	}
	if c.has_decl_diags && _is_module_level_decl(c, ref) {
		return &c.decl_diags
	}
	return c.diags
}

@(private = "package")
_flush_decl_diags :: proc(c: ^Checker) {
	if c == nil || !c.has_decl_diags || c.diags == nil || len(c.decl_diags.items) == 0 {
		return
	}
	for d in c.decl_diags.items {
		diag.bag_push(c.diags, d)
	}
	diag.bag_rewind(&c.decl_diags, 0)
}

@(private = "package")
emit_diag :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	code: diag.Diag_Code,
	tag: string,
	expected: string = "",
	found: string = "",
	hint: string = "",
	severity: diag.Severity = .Error,
) {
	if c == nil || c.diags == nil || _should_suppress_diags_for_file(c, file_id) {
		return
	}
	diag.bag_push(c.diags, diag.Diagnostic{
		span      = span,
		source_id = source_id_for_file(c, file_id),
		code      = code,
		severity  = severity,
		tag       = tag,
		expected  = expected,
		found     = found,
		hint      = hint,
	})
}

@(private = "package")
emit_assign_error :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	code: diag.Diag_Code,
	source: ct.Type_Id,
	target: ct.Type_Id,
	tag: string = "type_not_assignable",
	hint: string = "",
) {
	if c == nil || c.diags == nil || _should_suppress_diags_for_file(c, file_id) {
		return
	}
	exp_str := type_string(c, target)
	fnd_str := type_string(c, source)
	emit_diag(c, file_id, span, code, tag, exp_str, fnd_str, hint)
}

@(private = "package", require_results)
_clone_arena_str :: proc(c: ^Checker, s: string) -> string {
	if len(s) == 0 {
		return ""
	}
	cloned, err := strings.clone(s, arena.allocator(&c.arena))
	if err != nil {
		c.oom = true
		return ""
	}
	return cloned
}

@(private = "package")
_register_symbol_display_name :: proc(c: ^Checker, sym_id: binder.Symbol_Id) {
	if sym_id == binder.SYMBOL_ID_NONE {
		return
	}
	canon := binder.get_canonical_symbol(c.pb, sym_id)
	sym := binder.get_symbol(c.pb, canon)
	if sym == nil || sym.name == str.ATOM_NONE || sym.name == str.ATOM_EMPTY {
		return
	}
	_ = ct.store_register_symbol_name(&c.store, canon, sym.name)
}

// =============================================================================
// Well-Known Global Resolution
// =============================================================================

@(private = "package")
_ensure_globals_cached :: proc(c: ^Checker) {
	if c.globals_cached {
		return
	}
	c.globals_cached = true
	c.global_array_sym = _lookup_global_symbol(c, "Array")
	c.global_readonly_array_sym = _lookup_global_symbol(c, "ReadonlyArray")
	c.global_promise_sym = _lookup_global_symbol(c, "Promise")
	c.global_promise_like_sym = _lookup_global_symbol(c, "PromiseLike")
	c.global_iterable_sym = _lookup_global_symbol(c, "Iterable")
	c.global_async_iterable_sym = _lookup_global_symbol(c, "AsyncIterable")
	c.global_object_sym = _lookup_global_symbol(c, "Object")
	c.global_function_sym = _lookup_global_symbol(c, "Function")
	c.global_string_sym = _lookup_global_symbol(c, "String")
	c.global_number_sym = _lookup_global_symbol(c, "Number")
	c.global_boolean_sym = _lookup_global_symbol(c, "Boolean")
	c.global_regexp_sym = _lookup_global_symbol(c, "RegExp")
	c.global_symbol_sym = _lookup_global_symbol(c, "Symbol")
	c.global_bigint_sym = _lookup_global_symbol(c, "BigInt")
	c.global_this_type_sym = _lookup_global_symbol(c, "ThisType")
	c.global_import_meta_sym = _lookup_global_symbol(c, "ImportMeta")
}

@(private = "package", require_results)
_lookup_global_symbol :: proc(c: ^Checker, name: string) -> binder.Symbol_Id {
	atom, ok := lookup_pb_atom(c, name)
	if !ok {
		return binder.SYMBOL_ID_NONE
	}
	sym_id, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, atom)
	if !found {
		return binder.SYMBOL_ID_NONE
	}
	return binder.get_canonical_symbol(c.pb, sym_id)
}

@(private = "file", require_results)
_ast_node_as_expr :: proc "contextless" (n: ast.Ast_Node) -> (ast.Expr, bool) {
	#partial switch v in n {
	case ^ast.Invalid_Expr:
		return v, true
	case ^ast.Host_Expr:
		return v, true
	case ^ast.Jsx_Element:
		return v, true
	case ^ast.Jsx_Fragment:
		return v, true
	case ^ast.Boolean_Literal:
		return v, true
	case ^ast.Null_Literal:
		return v, true
	case ^ast.Numeric_Literal:
		return v, true
	case ^ast.BigInt_Literal:
		return v, true
	case ^ast.String_Literal:
		return v, true
	case ^ast.RegExp_Literal:
		return v, true
	case ^ast.Ident_Ref:
		return v, true
	case ^ast.This_Expr:
		return v, true
	case ^ast.Super_Expr:
		return v, true
	case ^ast.Array_Expr:
		return v, true
	case ^ast.Object_Expr:
		return v, true
	case ^ast.Function_Node:
		return v, true
	case ^ast.Arrow_Function_Expr:
		return v, true
	case ^ast.Class_Node:
		return v, true
	case ^ast.Template_Literal:
		return v, true
	case ^ast.Tagged_Template_Expr:
		return v, true
	case ^ast.Computed_Member_Expr:
		return v, true
	case ^ast.Static_Member_Expr:
		return v, true
	case ^ast.Private_Field_Expr:
		return v, true
	case ^ast.Call_Expr:
		return v, true
	case ^ast.New_Expr:
		return v, true
	case ^ast.Import_Meta:
		return v, true
	case ^ast.New_Target:
		return v, true
	case ^ast.Update_Expr:
		return v, true
	case ^ast.Unary_Expr:
		return v, true
	case ^ast.Binary_Expr:
		return v, true
	case ^ast.Private_In_Expr:
		return v, true
	case ^ast.Logical_Expr:
		return v, true
	case ^ast.Conditional_Expr:
		return v, true
	case ^ast.Assignment_Expr:
		return v, true
	case ^ast.Sequence_Expr:
		return v, true
	case ^ast.Await_Expr:
		return v, true
	case ^ast.Chain_Expr:
		return v, true
	case ^ast.Paren_Expr:
		return v, true
	case ^ast.Yield_Expr:
		return v, true
	case ^ast.Import_Expr:
		return v, true
	case ^ast.V8_Intrinsic_Expr:
		return v, true
	case ^ast.Ts_As_Expr:
		return v, true
	case ^ast.Ts_Satisfies_Expr:
		return v, true
	case ^ast.Ts_Type_Assertion:
		return v, true
	case ^ast.Ts_Non_Null_Expr:
		return v, true
	case ^ast.Ts_Instantiation_Expr:
		return v, true
	}
	return nil, false
}
