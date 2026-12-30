#+vet explicit-allocators
package check_types

import "base:intrinsics"
import "core:hash"
import "core:math"
import "core:mem"
import "core:strconv"
import "mimir:str"
import binder "mimir_check:binder"

@(private = "file")
INTERN_INIT_CAP :: u32(32)

@(private = "file")
INTERN_MAX_CAP :: u32(1) << 21

// Cold-path hard ceilings on Type_Store growth (checked ONLY on chunk / hash-table growth).
DEFAULT_STORE_MAX_TYPES :: u32(1_000_000)
DEFAULT_STORE_MAX_BYTES :: uint(512 * mem.Megabyte)

@(private = "file")
UNION_FRONT_CACHE_SIZE :: 1024

@(private = "file")
UNION_FRONT_CACHE_MASK :: UNION_FRONT_CACHE_SIZE - 1

@(private = "file")
TYPE_LIST_INIT_CAP :: u32(32)

@(private = "file")
TYPE_LIST_SLAB_CAP :: 1024

@(private = "file")
SINGLETON_SLAB_SHIFT :: u32(10)

@(private = "file")
SINGLETON_SLAB_LEN :: 1024

@(private = "file")
SINGLETON_SLAB_MASK :: u32(SINGLETON_SLAB_LEN - 1)

@(private = "file")
PROP_SMALL_CAP :: 8

@(private = "file")
PROP_INIT_BUCKETS :: u32(32)

@(private = "file")
FIB_HASH_32 :: u32(2654435769)

@(private = "file")
CANONICAL_NAN_BITS :: u64(0x7FF8_0000_0000_0000)

@(private = "file")
MAX_INTERSECTION_DISTRIBUTION :: 1024

// TypeScript TS2590 / TS2799 caps on union, tuple, intersection, and template placeholder constituents.
MAX_UNION_CONSTITUENTS :: 100_000
MAX_TUPLE_ELEMENTS :: 10_000
MAX_INTERSECTION_CONSTITUENTS :: 10_000
MAX_TEMPLATE_LITERAL_PLACEHOLDERS :: 512

// Flat 8-byte open-addressed interning bucket (zero Type_Info).
// id == TYPE_NONE (0) indicates an empty slot.
Intern_Bucket :: struct {
	hash: u32,
	id:   Type_Id,
}
#assert(size_of(Intern_Bucket) == 8 && align_of(Intern_Bucket) == 4)

Intern_Table :: struct {
	buckets: []Intern_Bucket,
	count:   u32,
	mask:    u32,
}

// Lazily allocated 16 KiB direct-mapped front-cache entry for hot 2- and 3-element unions
// (`T | undefined`, `T | null`, literal pairs/triples). Ordered t0 <= t1 (<= t2); t2 == TYPE_NONE for pairs.
Union_Front_Entry :: struct {
	t0:     Type_Id,
	t1:     Type_Id,
	t2:     Type_Id,
	result: Type_Id, // TYPE_NONE == empty slot
}
#assert(size_of(Union_Front_Entry) == 16 && align_of(Union_Front_Entry) == 4)

// Compact 4-byte keyless open-addressed interning table for Type_Reference `(target, type_args_list)`.
Ref_Inst_Table :: struct {
	buckets: []Type_Id, // TYPE_NONE == empty
	count:   u32,
	mask:    u32,
}

// Interned immutable []Type_Id pool:
// - Element slabs are immutable arena_alloc slices (pointer-stable for entire store lifetime!).
// - len <= 3: 16-byte packed inline fast-key table (zero slab indirection on hit).
// - len >= 4: 8-byte hash table backed by arena_alloc slabs.
Type_List_Short_Entry :: struct {
	t0:            Type_Id,
	t1:            Type_Id,
	t2:            Type_Id,
	packed_len_id: u32, // 0 == empty; top 2 bits = len (1..3), low 30 bits = Type_List_Id
}
#assert(size_of(Type_List_Short_Entry) == 16 && align_of(Type_List_Short_Entry) == 4)

Type_List_Long_Bucket :: struct {
	hash: u32,
	id:   Type_List_Id, // TYPE_LIST_NONE == empty
}
#assert(size_of(Type_List_Long_Bucket) == 8 && align_of(Type_List_Long_Bucket) == 4)

Type_List_Pool :: struct {
	slabs:           [dynamic][]Type_Id,      // pool_alloc; each slab lives in arena_alloc
	singleton_slabs: [dynamic][]Type_Id,      // pool_alloc; pointer-stable 1024-entry identity slabs in arena_alloc
	cur_slab:        []Type_Id,
	cur_slab_len:    int,
	meta:            [dynamic][]Type_Id,      // pool_alloc; index 0 = TYPE_LIST_NONE sentinel (nil)
	short_table:     []Type_List_Short_Entry, // pool_alloc
	short_count:     u32,
	short_mask:      u32,
	long_table:      []Type_List_Long_Bucket, // pool_alloc
	long_count:      u32,
	long_mask:       u32,
}

// Optional sparse Symbol_Id -> str.Atom table so printer & diagnostics can display
// interface/class/type-alias/type-param names without requiring a binder reference.
Symbol_Name_Entry :: struct {
	sym:  binder.Symbol_Id,
	name: str.Atom,
}
#assert(size_of(Symbol_Name_Entry) == 8 && align_of(Symbol_Name_Entry) == 4)

Symbol_Name_Table :: struct {
	entries: []Symbol_Name_Entry,
	count:   u32,
	mask:    u32,
}

// Data-oriented, dual-allocator Type Store owning all canonicalized types, payloads,
// signatures, composable mappers, and interning tables:
//   - `arena_alloc`: append-only, never-resized immutable slices, Type_List slabs, and interned strings.
//   - `pool_alloc`:  pointer-stable Paged_Pool value slabs, rehashing intern tables, and scratch buffers
//                    (reclaiming old slabs immediately while guaranteeing stable element pointers).
Type_Store :: struct {
	arena_alloc:         mem.Allocator,
	pool_alloc:          mem.Allocator,
	arena_supports_free: bool,

	// Hot 24-byte headers indexed directly by Type_Id (pointer-stable Paged_Pool, 512/chunk = 12 KiB).
	headers: Paged_Pool(Type_Header, 9),

	// Dense per-kind payload pools indexed by Type_Header.payload_idx (pointer-stable Paged_Pools).
	literals:          Paged_Pool(Literal_Data, 7),
	unique_symbols:    Paged_Pool(Unique_Symbol_Data, 6),
	objects:           Paged_Pool(Object_Type_Data, 8),
	members:           Paged_Pool(Structured_Members, 7), // index 0 = MEMBERS_ID_NONE sentinel
	object_cold:       Object_Cold_Table,                 // sparse cold fields (<2% of objects) (pool_alloc)
	tuples:            Paged_Pool(Tuple_Data, 6),
	unions:            Paged_Pool(Union_Data, 8),
	intersections:     Paged_Pool(Intersection_Data, 7),
	type_params:       Paged_Pool(Type_Param_Data, 7),
	index_types:       Paged_Pool(Index_Type_Data, 6),
	indexed_accesses:  Paged_Pool(Indexed_Access_Data, 6),
	conditionals:      Paged_Pool(Conditional_Data, 6),
	mapped_types:      Paged_Pool(Mapped_Data, 6),
	template_literals: Paged_Pool(Template_Literal_Data, 6),
	string_mappings:   Paged_Pool(String_Mapping_Data, 6),
	substitutions:     Paged_Pool(Substitution_Data, 6),

	// Call/construct signatures (index 0 reserved as SIG_ID_NONE) (pointer-stable Paged_Pool).
	signatures: Paged_Pool(Signature, 8),

	// Composable value-interned substitution mappers (index 0 reserved as MAPPER_ID_NONE).
	mappers:       Paged_Pool(Type_Mapper, 8),
	mapper_intern: Mapper_Intern_Table,

	// Interned immutable []Type_Id pool (index 0 reserved as TYPE_LIST_NONE).
	type_lists: Type_List_Pool,

	// Zero-Type_Info flat open-addressed interning tables (pool_alloc).
	str_lit_intern:        Intern_Table,
	num_lit_intern:        Intern_Table,
	bigint_lit_intern:     Intern_Table,
	union_intern:             Intern_Table,
	union_front_cache:        []Union_Front_Entry, // lazily allocated [1024] direct-mapped cache (16 KiB, pool_alloc)
	intersection_intern:      Intern_Table,
	intersection_front_cache: []Union_Front_Entry, // lazily allocated [1024] ordered direct-mapped cache (16 KiB, pool_alloc)
	tuple_intern:          Intern_Table,
	ref_inst_cache:        Ref_Inst_Table,      // 4 B keyless open-addressed `(target, type_args)` cache (pool_alloc)
	index_intern:          Intern_Table,
	indexed_access_intern: Intern_Table,
	template_lit_intern:   Intern_Table,
	string_mapping_intern: Intern_Table,
	substitution_intern:   Intern_Table,

	// Optional Symbol_Id -> display name atom lookup for printing (pool_alloc).
	symbol_names: Symbol_Name_Table,

	// Deduplicates `unique symbol` types by declaring Symbol_Id (pool_alloc).
	unique_symbols_by_sym: map[binder.Symbol_Id]Type_Id,

	// Owned string allocations (ONLY populated when arena_supports_free == true!) (pool_alloc).
	owned_strings: [dynamic]string,

	// Exact byte counter for any Structured_Members slices allocated in pool_alloc.
	member_heap_bytes: uint,

	// True iff any Structured_Members entry owns a slice in pool_alloc (enables O(1) teardown skip).
	any_heap_member_slices: bool,

	// Set when `make_union` exceeds `MAX_UNION_CONSTITUENTS` (TS2590 guard; decoupled from `diag`).
	union_complexity_exceeded: bool,

	// True iff any `const` type parameter (`<const T>`) has been created in this store.
	has_const_type_param: bool,

	// Cold-path ceilings enforced ONLY on chunk/table growth (0 = unlimited).
	max_types:       u32,
	max_bytes:       uint,
	budget_exceeded: bool,
}

@(private = "package", require_results)
_store_check_budget_cold :: #force_no_inline proc(s: ^Type_Store, extra_bytes: uint = 0) -> mem.Allocator_Error {
	if s == nil {
		return nil
	}
	if s.budget_exceeded {
		return .Out_Of_Memory
	}
	if s.max_types > 0 && u32(paged_pool_len(&s.headers)) >= s.max_types {
		s.budget_exceeded = true
		return .Out_Of_Memory
	}
	if s.max_bytes > 0 && store_heap_bytes(s) + extra_bytes > s.max_bytes {
		s.budget_exceeded = true
		return .Out_Of_Memory
	}
	return nil
}

@(private = "package", require_results)
_store_pool_append :: #force_inline proc(
	s: ^Type_Store,
	p: ^Paged_Pool($T, $SHIFT),
	val: T,
) -> (int, mem.Allocator_Error) {
	if u32(uint(p.len) >> SHIFT) >= p.chunks_len {
		if err := _store_check_budget_cold(s, uint(1 << SHIFT) * size_of(T)); err != nil {
			return 0, err
		}
	}
	return paged_pool_append(p, val)
}

// Initialize a dual-allocator Type_Store with all 24 reserved intrinsic singleton slots populated.
@(require_results)
store_init :: proc(
	s: ^Type_Store,
	arena_alloc: mem.Allocator,
	pool_alloc: mem.Allocator,
) -> mem.Allocator_Error {
	s^ = {}
	s.arena_alloc = arena_alloc
	s.pool_alloc = pool_alloc
	s.arena_supports_free = .Free in mem.query_features(arena_alloc)
	s.max_types = DEFAULT_STORE_MAX_TYPES
	s.max_bytes = DEFAULT_STORE_MAX_BYTES

	// Initialize all 18 pointer-stable Paged_Pools with explicit pool_alloc (0 upfront bytes for sparse pools).
	paged_pool_init(&s.headers, pool_alloc)
	paged_pool_init(&s.literals, pool_alloc)
	paged_pool_init(&s.unique_symbols, pool_alloc)
	paged_pool_init(&s.objects, pool_alloc)
	paged_pool_init(&s.members, pool_alloc)
	paged_pool_init(&s.tuples, pool_alloc)
	paged_pool_init(&s.unions, pool_alloc)
	paged_pool_init(&s.intersections, pool_alloc)
	paged_pool_init(&s.type_params, pool_alloc)
	paged_pool_init(&s.index_types, pool_alloc)
	paged_pool_init(&s.indexed_accesses, pool_alloc)
	paged_pool_init(&s.conditionals, pool_alloc)
	paged_pool_init(&s.mapped_types, pool_alloc)
	paged_pool_init(&s.template_literals, pool_alloc)
	paged_pool_init(&s.string_mappings, pool_alloc)
	paged_pool_init(&s.substitutions, pool_alloc)
	paged_pool_init(&s.signatures, pool_alloc)
	paged_pool_init(&s.mappers, pool_alloc)
	s.owned_strings = make([dynamic]string, 0, 0, pool_alloc)

	if err := paged_pool_resize_zeroed(&s.headers, int(TYPE_FIRST_DYNAMIC)); err != nil {
		store_destroy(s)
		return err
	}
	if err := paged_pool_resize_zeroed(&s.literals, 2); err != nil {
		store_destroy(s)
		return err
	}
	if err := paged_pool_resize_zeroed(&s.objects, 1); err != nil {
		store_destroy(s)
		return err
	}
	if err := paged_pool_resize_zeroed(&s.members, 1); err != nil {
		store_destroy(s)
		return err
	}
	if err := paged_pool_resize_zeroed(&s.signatures, 1); err != nil {
		store_destroy(s)
		return err
	}
	if err := paged_pool_resize_zeroed(&s.mappers, 1); err != nil {
		store_destroy(s)
		return err
	}

	// Pre-populate boolean literal payloads at indices 0 (true) and 1 (false).
	paged_pool_get(&s.literals, 0)^ = Literal_Data{
		raw_text     = "true",
		regular_type = TYPE_TRUE,
		kind         = .Boolean,
		bool_val     = true,
	}
	paged_pool_get(&s.literals, 1)^ = Literal_Data{
		raw_text     = "false",
		regular_type = TYPE_FALSE,
		kind         = .Boolean,
		bool_val     = false,
	}

	// Pre-populate empty object payload at index 0.
	paged_pool_get(&s.objects, 0)^ = Object_Type_Data{
		name = str.ATOM_NONE,
	}

	// Seed reserved intrinsic singleton headers (0..=23).
	paged_pool_get(&s.headers, int(TYPE_NONE))^ = Type_Header{kind = .Intrinsic, flags = {}}
	paged_pool_get(&s.headers, int(TYPE_ERROR))^ = Type_Header{kind = .Intrinsic, flags = {.Any, .Error_Flag}}
	paged_pool_get(&s.headers, int(TYPE_ANY))^ = Type_Header{kind = .Intrinsic, flags = {.Any}}
	paged_pool_get(&s.headers, int(TYPE_UNKNOWN))^ = Type_Header{kind = .Intrinsic, flags = {.Unknown}}
	paged_pool_get(&s.headers, int(TYPE_NEVER))^ = Type_Header{kind = .Intrinsic, flags = {.Never}}
	paged_pool_get(&s.headers, int(TYPE_VOID))^ = Type_Header{kind = .Intrinsic, flags = {.Void}}
	paged_pool_get(&s.headers, int(TYPE_UNDEFINED))^ = Type_Header{kind = .Intrinsic, flags = {.Undefined}}
	paged_pool_get(&s.headers, int(TYPE_NULL))^ = Type_Header{kind = .Intrinsic, flags = {.Null}}
	paged_pool_get(&s.headers, int(TYPE_STRING))^ = Type_Header{kind = .Intrinsic, flags = {.String}}
	paged_pool_get(&s.headers, int(TYPE_NUMBER))^ = Type_Header{kind = .Intrinsic, flags = {.Number}}
	paged_pool_get(&s.headers, int(TYPE_BIGINT))^ = Type_Header{kind = .Intrinsic, flags = {.BigInt}}
	paged_pool_get(&s.headers, int(TYPE_BOOLEAN))^ = Type_Header{kind = .Intrinsic, flags = {.Boolean}}
	paged_pool_get(&s.headers, int(TYPE_TRUE))^ = Type_Header{kind = .Literal, flags = {.Boolean_Literal}, payload_idx = 0}
	paged_pool_get(&s.headers, int(TYPE_FALSE))^ = Type_Header{kind = .Literal, flags = {.Boolean_Literal}, payload_idx = 1}
	paged_pool_get(&s.headers, int(TYPE_ES_SYMBOL))^ = Type_Header{kind = .Intrinsic, flags = {.ES_Symbol}}
	paged_pool_get(&s.headers, int(TYPE_NON_PRIMITIVE_OBJECT))^ = Type_Header{kind = .Intrinsic, flags = {.Non_Primitive}}
	paged_pool_get(&s.headers, int(TYPE_EMPTY_OBJECT))^ = Type_Header{
		kind         = .Object,
		flags        = {.Object},
		object_flags = {.Anonymous, .Members_Resolved, .Base_Types_Resolved},
		payload_idx  = 0,
	}
	paged_pool_get(&s.headers, int(TYPE_SILENT_NEVER))^ = Type_Header{kind = .Intrinsic, flags = {.Never}}
	paged_pool_get(&s.headers, int(TYPE_AUTO))^ = Type_Header{kind = .Intrinsic, flags = {.Any}}
	paged_pool_get(&s.headers, int(TYPE_WILDCARD))^ = Type_Header{kind = .Intrinsic, flags = {.Any}}
	paged_pool_get(&s.headers, int(TYPE_MARKER_SUPER))^ = Type_Header{kind = .Intrinsic, flags = {}}
	paged_pool_get(&s.headers, int(TYPE_MARKER_SUB))^ = Type_Header{kind = .Intrinsic, flags = {}}
	paged_pool_get(&s.headers, int(TYPE_MARKER_OTHER))^ = Type_Header{kind = .Intrinsic, flags = {}}
	paged_pool_get(&s.headers, 23)^ = Type_Header{kind = .Intrinsic, flags = {}}

	return nil
}

// Pre-reserve only the tiny outer chunk-pointer arrays for multi-file programs
// (zero wasted upfront element slabs).
store_reserve_for_program :: proc(s: ^Type_Store, file_count: int) {
	if s == nil || file_count < 16 {
		return
	}
	est_headers := clamp(file_count * 16, 1024, 8192)
	est_objects := clamp(file_count * 6, 256, 2048)
	est_members := est_objects / 2
	est_sigs := clamp(file_count * 6, 256, 2048)
	est_mappers := clamp(file_count * 3, 128, 1024)
	est_lits := clamp(file_count * 2, 128, 512)
	est_unions := clamp(file_count * 2, 128, 512)
	est_tparams := clamp(file_count, 64, 512)
	if file_count >= 64 {
		est_headers = clamp(file_count * 48, 2048, 16384)
		est_objects = clamp(file_count * 24, 512, 8192)
		est_members = est_objects
		est_sigs = clamp(file_count * 16, 512, 8192)
	}

	_ = paged_pool_reserve_chunks(&s.headers, est_headers)
	_ = paged_pool_reserve_chunks(&s.objects, est_objects)
	_ = paged_pool_reserve_chunks(&s.members, est_members)
	_ = paged_pool_reserve_chunks(&s.signatures, est_sigs)
	_ = paged_pool_reserve_chunks(&s.mappers, est_mappers)
	_ = paged_pool_reserve_chunks(&s.literals, est_lits)
	_ = paged_pool_reserve_chunks(&s.unions, est_unions)
	_ = paged_pool_reserve_chunks(&s.intersections, est_unions)
	_ = paged_pool_reserve_chunks(&s.type_params, est_tparams)
	if file_count >= 64 {
		_ = paged_pool_reserve_chunks(&s.index_types, clamp(file_count * 2, 64, 512))
	}
}

// Estimate total heap-allocated bytes owned by Type_Store's pool_alloc containers & tables.
// Used alongside arena.total_used for accurate worker memory-budget watermarks.
@(require_results)
store_heap_bytes :: proc "contextless" (s: ^Type_Store) -> uint {
	if s == nil {
		return 0
	}
	total := s.member_heap_bytes
	total += paged_pool_bytes(&s.headers)
	total += paged_pool_bytes(&s.literals)
	total += paged_pool_bytes(&s.unique_symbols)
	total += paged_pool_bytes(&s.objects)
	total += paged_pool_bytes(&s.members)
	total += uint(len(s.object_cold.entries)) * size_of(Object_Cold_Data)
	total += paged_pool_bytes(&s.tuples)
	total += paged_pool_bytes(&s.unions)
	total += paged_pool_bytes(&s.intersections)
	total += paged_pool_bytes(&s.type_params)
	total += paged_pool_bytes(&s.index_types)
	total += paged_pool_bytes(&s.indexed_accesses)
	total += paged_pool_bytes(&s.conditionals)
	total += paged_pool_bytes(&s.mapped_types)
	total += paged_pool_bytes(&s.template_literals)
	total += paged_pool_bytes(&s.string_mappings)
	total += paged_pool_bytes(&s.substitutions)
	total += paged_pool_bytes(&s.signatures)
	total += paged_pool_bytes(&s.mappers)
	total += uint(len(s.mapper_intern.buckets)) * size_of(Mapper_Intern_Bucket)
	total += uint(cap(s.type_lists.slabs)) * size_of([]Type_Id)
	total += uint(cap(s.type_lists.singleton_slabs)) * size_of([]Type_Id)
	total += uint(cap(s.type_lists.meta)) * size_of([]Type_Id)
	total += uint(len(s.type_lists.short_table)) * size_of(Type_List_Short_Entry)
	total += uint(len(s.type_lists.long_table)) * size_of(Type_List_Long_Bucket)
	total += uint(len(s.str_lit_intern.buckets)) * size_of(Intern_Bucket)
	total += uint(len(s.num_lit_intern.buckets)) * size_of(Intern_Bucket)
	total += uint(len(s.bigint_lit_intern.buckets)) * size_of(Intern_Bucket)
	total += uint(len(s.union_intern.buckets)) * size_of(Intern_Bucket)
	total += uint(len(s.union_front_cache)) * size_of(Union_Front_Entry)
	total += uint(len(s.intersection_intern.buckets)) * size_of(Intern_Bucket)
	total += uint(len(s.intersection_front_cache)) * size_of(Union_Front_Entry)
	total += uint(len(s.tuple_intern.buckets)) * size_of(Intern_Bucket)
	total += uint(len(s.ref_inst_cache.buckets)) * size_of(Type_Id)
	total += uint(len(s.index_intern.buckets)) * size_of(Intern_Bucket)
	total += uint(len(s.indexed_access_intern.buckets)) * size_of(Intern_Bucket)
	total += uint(len(s.template_lit_intern.buckets)) * size_of(Intern_Bucket)
	total += uint(len(s.string_mapping_intern.buckets)) * size_of(Intern_Bucket)
	total += uint(len(s.substitution_intern.buckets)) * size_of(Intern_Bucket)
	total += uint(len(s.symbol_names.entries)) * size_of(Symbol_Name_Entry)
	total += uint(cap(s.owned_strings)) * size_of(string)
	return total
}

// Release all memory allocated by Type_Store.
// When `arena_supports_free` is false (real bump arena.Arena), skips per-slice arena loops for O(1) teardown
// and frees ONLY pool_alloc pools & tables; when true (tracking allocator), frees both with 0 leaks.
store_destroy :: proc(s: ^Type_Store) {
	if s == nil {
		return
	}
	if s.arena_supports_free && s.arena_alloc.procedure != nil {
		for i in 0 ..< paged_pool_len(&s.members) {
			_members_free_slices(s, paged_pool_get(&s.members, i), free_arena = true)
		}
		for i in 0 ..< paged_pool_len(&s.tuples) {
			tup := paged_pool_get(&s.tuples, i)
			if tup.elem_types != nil {
				delete(tup.elem_types, s.arena_alloc)
			}
			if tup.elem_flags != nil {
				delete(tup.elem_flags, s.arena_alloc)
			}
			if tup.elem_names != nil {
				delete(tup.elem_names, s.arena_alloc)
			}
		}
		for i in 0 ..< paged_pool_len(&s.unions) {
			u := paged_pool_get(&s.unions, i)
			if u.types != nil {
				delete(u.types, s.arena_alloc)
			}
		}
		for i in 0 ..< paged_pool_len(&s.intersections) {
			inter := paged_pool_get(&s.intersections, i)
			if inter.types != nil {
				delete(inter.types, s.arena_alloc)
			}
		}
		for i in 0 ..< paged_pool_len(&s.conditionals) {
			cond := paged_pool_get(&s.conditionals, i)
			if cond.infer_params != nil {
				delete(cond.infer_params, s.arena_alloc)
			}
		}
		for i in 0 ..< paged_pool_len(&s.template_literals) {
			tpl := paged_pool_get(&s.template_literals, i)
			if tpl.texts != nil {
				delete(tpl.texts, s.arena_alloc)
			}
			if tpl.types != nil {
				delete(tpl.types, s.arena_alloc)
			}
		}
		for i in 0 ..< paged_pool_len(&s.signatures) {
			sig := paged_pool_get(&s.signatures, i)
			if sig.type_params != nil {
				delete(sig.type_params, s.arena_alloc)
			}
			if sig.params != nil {
				delete(sig.params, s.arena_alloc)
			}
		}
		for owned in s.owned_strings {
			delete(owned, s.arena_alloc)
		}
		for slab in s.type_lists.slabs {
			delete(slab, s.arena_alloc)
		}
		for slab in s.type_lists.singleton_slabs {
			if slab != nil {
				delete(slab, s.arena_alloc)
			}
		}
	} else if s.any_heap_member_slices && s.pool_alloc.procedure != nil {
		for i in 0 ..< paged_pool_len(&s.members) {
			m := paged_pool_get(&s.members, i)
			if m.heap_mask != {} {
				_members_free_slices(s, m, free_arena = false)
			}
		}
	}

	if s.pool_alloc.procedure != nil {
		delete(s.owned_strings)
		paged_pool_destroy(&s.headers)
		paged_pool_destroy(&s.literals)
		paged_pool_destroy(&s.unique_symbols)
		paged_pool_destroy(&s.objects)
		paged_pool_destroy(&s.members)
		if s.object_cold.entries != nil {
			delete(s.object_cold.entries, s.pool_alloc)
		}
		paged_pool_destroy(&s.tuples)
		paged_pool_destroy(&s.unions)
		paged_pool_destroy(&s.intersections)
		paged_pool_destroy(&s.type_params)
		paged_pool_destroy(&s.index_types)
		paged_pool_destroy(&s.indexed_accesses)
		paged_pool_destroy(&s.conditionals)
		paged_pool_destroy(&s.mapped_types)
		paged_pool_destroy(&s.template_literals)
		paged_pool_destroy(&s.string_mappings)
		paged_pool_destroy(&s.substitutions)
		paged_pool_destroy(&s.signatures)
		paged_pool_destroy(&s.mappers)

		_mapper_intern_destroy(&s.mapper_intern, s.pool_alloc)
		_type_list_pool_destroy(&s.type_lists, s.pool_alloc)

		_intern_destroy(&s.str_lit_intern, s.pool_alloc)
		_intern_destroy(&s.num_lit_intern, s.pool_alloc)
		_intern_destroy(&s.bigint_lit_intern, s.pool_alloc)
		_intern_destroy(&s.union_intern, s.pool_alloc)
		if s.union_front_cache != nil {
			delete(s.union_front_cache, s.pool_alloc)
		}
		_intern_destroy(&s.intersection_intern, s.pool_alloc)
		if s.intersection_front_cache != nil {
			delete(s.intersection_front_cache, s.pool_alloc)
		}
		_intern_destroy(&s.tuple_intern, s.pool_alloc)
		if s.ref_inst_cache.buckets != nil {
			delete(s.ref_inst_cache.buckets, s.pool_alloc)
		}
		_intern_destroy(&s.index_intern, s.pool_alloc)
		_intern_destroy(&s.indexed_access_intern, s.pool_alloc)
		_intern_destroy(&s.template_lit_intern, s.pool_alloc)
		_intern_destroy(&s.string_mapping_intern, s.pool_alloc)
		_intern_destroy(&s.substitution_intern, s.pool_alloc)

		if s.symbol_names.entries != nil {
			delete(s.symbol_names.entries, s.pool_alloc)
		}
		delete(s.unique_symbols_by_sym)
	}
	s^ = {}
}

// ============================================================================
// Header & Payload Accessors
// ============================================================================

@(require_results)
store_type_count :: #force_inline proc "contextless" (s: ^Type_Store) -> int {
	return paged_pool_len(&s.headers) if s != nil else 0
}

@(require_results)
store_sig_count :: #force_inline proc "contextless" (s: ^Type_Store) -> int {
	return paged_pool_len(&s.signatures) if s != nil else 0
}

@(require_results)
store_object_count :: #force_inline proc "contextless" (s: ^Type_Store) -> int {
	return paged_pool_len(&s.objects) if s != nil else 0
}

@(require_results)
store_mapper_count :: #force_inline proc "contextless" (s: ^Type_Store) -> int {
	return paged_pool_len(&s.mappers) if s != nil else 0
}

@(require_results)
store_header :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id) -> ^Type_Header {
	if s == nil || int(id) >= paged_pool_len(&s.headers) {
		return nil
	}
	return paged_pool_get(&s.headers, int(id))
}

@(require_results)
store_flags :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id) -> Type_Flags {
	if s == nil || int(id) >= paged_pool_len(&s.headers) {
		return {}
	}
	return paged_pool_get(&s.headers, int(id)).flags
}

@(require_results)
store_object_flags :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id) -> Object_Flags {
	if s == nil || int(id) >= paged_pool_len(&s.headers) {
		return {}
	}
	return paged_pool_get(&s.headers, int(id)).object_flags
}

@(require_results)
store_kind :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id) -> Type_Kind {
	if s == nil || int(id) >= paged_pool_len(&s.headers) {
		return .Intrinsic
	}
	return paged_pool_get(&s.headers, int(id)).kind
}

@(require_results)
store_literal :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id) -> ^Literal_Data {
	h := store_header(s, id)
	if h == nil || h.kind != .Literal || int(h.payload_idx) >= paged_pool_len(&s.literals) {
		return nil
	}
	return paged_pool_get(&s.literals, int(h.payload_idx))
}

@(require_results)
store_unique_symbol :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id) -> ^Unique_Symbol_Data {
	h := store_header(s, id)
	if h == nil || h.kind != .Unique_Symbol || int(h.payload_idx) >= paged_pool_len(&s.unique_symbols) {
		return nil
	}
	return paged_pool_get(&s.unique_symbols, int(h.payload_idx))
}

@(require_results)
store_object :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id) -> ^Object_Type_Data {
	h := store_header(s, id)
	if h == nil || h.kind != .Object || int(h.payload_idx) >= paged_pool_len(&s.objects) {
		return nil
	}
	return paged_pool_get(&s.objects, int(h.payload_idx))
}

@(require_results)
store_tuple :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id) -> ^Tuple_Data {
	h := store_header(s, id)
	if h == nil || h.kind != .Tuple || int(h.payload_idx) >= paged_pool_len(&s.tuples) {
		return nil
	}
	return paged_pool_get(&s.tuples, int(h.payload_idx))
}

@(require_results)
store_union :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id) -> ^Union_Data {
	h := store_header(s, id)
	if h == nil || h.kind != .Union || int(h.payload_idx) >= paged_pool_len(&s.unions) {
		return nil
	}
	return paged_pool_get(&s.unions, int(h.payload_idx))
}

@(require_results)
store_intersection :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id) -> ^Intersection_Data {
	h := store_header(s, id)
	if h == nil || h.kind != .Intersection || int(h.payload_idx) >= paged_pool_len(&s.intersections) {
		return nil
	}
	return paged_pool_get(&s.intersections, int(h.payload_idx))
}

@(require_results)
store_type_param :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id) -> ^Type_Param_Data {
	h := store_header(s, id)
	if h == nil || h.kind != .Type_Parameter || int(h.payload_idx) >= paged_pool_len(&s.type_params) {
		return nil
	}
	return paged_pool_get(&s.type_params, int(h.payload_idx))
}

@(require_results)
store_index_type :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id) -> ^Index_Type_Data {
	h := store_header(s, id)
	if h == nil || h.kind != .Index || int(h.payload_idx) >= paged_pool_len(&s.index_types) {
		return nil
	}
	return paged_pool_get(&s.index_types, int(h.payload_idx))
}

@(require_results)
store_indexed_access :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id) -> ^Indexed_Access_Data {
	h := store_header(s, id)
	if h == nil || h.kind != .Indexed_Access || int(h.payload_idx) >= paged_pool_len(&s.indexed_accesses) {
		return nil
	}
	return paged_pool_get(&s.indexed_accesses, int(h.payload_idx))
}

@(require_results)
store_conditional :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id) -> ^Conditional_Data {
	h := store_header(s, id)
	if h == nil || h.kind != .Conditional || int(h.payload_idx) >= paged_pool_len(&s.conditionals) {
		return nil
	}
	return paged_pool_get(&s.conditionals, int(h.payload_idx))
}

@(require_results)
store_mapped :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id) -> ^Mapped_Data {
	h := store_header(s, id)
	if h == nil || h.kind != .Mapped || int(h.payload_idx) >= paged_pool_len(&s.mapped_types) {
		return nil
	}
	return paged_pool_get(&s.mapped_types, int(h.payload_idx))
}

@(require_results)
store_template_literal :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id) -> ^Template_Literal_Data {
	h := store_header(s, id)
	if h == nil || h.kind != .Template_Literal || int(h.payload_idx) >= paged_pool_len(&s.template_literals) {
		return nil
	}
	return paged_pool_get(&s.template_literals, int(h.payload_idx))
}

@(require_results)
store_string_mapping :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id) -> ^String_Mapping_Data {
	h := store_header(s, id)
	if h == nil || h.kind != .String_Mapping || int(h.payload_idx) >= paged_pool_len(&s.string_mappings) {
		return nil
	}
	return paged_pool_get(&s.string_mappings, int(h.payload_idx))
}

@(require_results)
store_substitution :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id) -> ^Substitution_Data {
	h := store_header(s, id)
	if h == nil || h.kind != .Substitution || int(h.payload_idx) >= paged_pool_len(&s.substitutions) {
		return nil
	}
	return paged_pool_get(&s.substitutions, int(h.payload_idx))
}

@(require_results)
store_signature :: #force_inline proc "contextless" (s: ^Type_Store, id: Sig_Id) -> ^Signature {
	if s == nil || id == SIG_ID_NONE || int(id) >= paged_pool_len(&s.signatures) {
		return nil
	}
	return paged_pool_get(&s.signatures, int(id))
}

// Append a Signature to the store (cloning its immutable slices into s.arena_alloc) and return its 1-based Sig_Id.
@(require_results)
store_add_signature :: proc(s: ^Type_Store, sig: Signature) -> (Sig_Id, mem.Allocator_Error) {
	copy_sig := sig
	if len(sig.type_params) > 0 {
		tp, err := _clone_type_slice(s.arena_alloc, sig.type_params)
		if err != nil {
			return SIG_ID_NONE, err
		}
		copy_sig.type_params = tp
	} else {
		copy_sig.type_params = nil
	}
	if len(sig.params) > 0 {
		n := len(sig.params)
		ps, err := non_zero_make([]Param_Info, n, s.arena_alloc)
		if err != nil {
			if s.arena_supports_free && copy_sig.type_params != nil {
				delete(copy_sig.type_params, s.arena_alloc)
			}
			return SIG_ID_NONE, err
		}
		if n <= 4 {
			for i in 0 ..< n {
				ps[i] = sig.params[i]
			}
		} else {
			copy(ps, sig.params)
		}
		copy_sig.params = ps
	} else {
		copy_sig.params = nil
	}

	id := Sig_Id(paged_pool_len(&s.signatures))
	copy_sig.id = id
	_, err := _store_pool_append(s, &s.signatures, copy_sig)
	if err != nil {
		if s.arena_supports_free {
			if copy_sig.type_params != nil {
				delete(copy_sig.type_params, s.arena_alloc)
			}
			if copy_sig.params != nil {
				delete(copy_sig.params, s.arena_alloc)
			}
		}
		return SIG_ID_NONE, err
	}
	return id, nil
}

store_signature_set_type_params :: proc(
	s: ^Type_Store,
	sig_id: Sig_Id,
	type_params: []Type_Id,
) -> mem.Allocator_Error {
	sig := store_signature(s, sig_id)
	if sig == nil {
		return nil
	}
	old := sig.type_params
	if len(type_params) > 0 {
		tp, err := _clone_type_slice(s.arena_alloc, type_params)
		if err != nil {
			return err
		}
		sig.type_params = tp
	} else {
		sig.type_params = nil
	}
	if s.arena_supports_free && old != nil {
		delete(old, s.arena_alloc)
	}
	return nil
}

// Register a display name atom for a binder.Symbol_Id (used by type_to_string).
@(require_results)
store_register_symbol_name :: proc(
	s: ^Type_Store,
	sym: binder.Symbol_Id,
	name: str.Atom,
) -> mem.Allocator_Error {
	if sym == binder.SYMBOL_ID_NONE {
		return nil
	}
	tbl := &s.symbol_names
	if len(tbl.entries) == 0 {
		if err := _symbol_name_grow(s, tbl, 32, s.pool_alloc); err != nil {
			return err
		}
	} else if (u64(tbl.count) + 1) * 10 > u64(len(tbl.entries)) * 7 {
		new_cap := u32(len(tbl.entries)) << 1
		if new_cap == 0 || new_cap > INTERN_MAX_CAP {
			return .Out_Of_Memory
		}
		if err := _symbol_name_grow(s, tbl, new_cap, s.pool_alloc); err != nil {
			return err
		}
	}

	entries := raw_data(tbl.entries)
	mask := tbl.mask
	slot := _hash_u32(u32(sym)) & mask
	for {
		e := &entries[slot]
		if e.sym == binder.SYMBOL_ID_NONE {
			e^ = Symbol_Name_Entry{sym = sym, name = name}
			tbl.count += 1
			return nil
		}
		if e.sym == sym {
			e.name = name
			return nil
		}
		slot = (slot + 1) & mask
	}
}

@(require_results)
store_symbol_name :: proc "contextless" (s: ^Type_Store, sym: binder.Symbol_Id) -> (str.Atom, bool) {
	if s == nil || sym == binder.SYMBOL_ID_NONE || len(s.symbol_names.entries) == 0 {
		return str.ATOM_NONE, false
	}
	entries := raw_data(s.symbol_names.entries)
	mask := s.symbol_names.mask
	slot := _hash_u32(u32(sym)) & mask
	for {
		e := entries[slot]
		if e.sym == binder.SYMBOL_ID_NONE {
			return str.ATOM_NONE, false
		}
		if e.sym == sym {
			return e.name, true
		}
		slot = (slot + 1) & mask
	}
}

// ============================================================================
// Object Type_List, Structured_Members & Cold-Field Helpers
// ============================================================================

@(require_results)
object_type_params :: #force_inline proc "contextless" (s: ^Type_Store, obj: ^Object_Type_Data) -> []Type_Id {
	if s == nil || obj == nil {
		return nil
	}
	return store_type_list(s, obj.type_params)
}

@(require_results)
object_type_args :: #force_inline proc "contextless" (s: ^Type_Store, obj: ^Object_Type_Data) -> []Type_Id {
	if s == nil || obj == nil {
		return nil
	}
	return store_type_list(s, obj.type_args)
}

@(require_results)
object_set_type_params :: proc(s: ^Type_Store, id: Type_Id, params: []Type_Id) -> mem.Allocator_Error {
	list_id, err := intern_type_list(s, params)
	if err != nil {
		return err
	}
	if obj := store_object(s, id); obj != nil {
		obj.type_params = list_id
	}
	return nil
}

@(require_results)
object_set_type_args :: proc(s: ^Type_Store, id: Type_Id, args: []Type_Id) -> mem.Allocator_Error {
	list_id, err := intern_type_list(s, args)
	if err != nil {
		return err
	}
	if obj := store_object(s, id); obj != nil {
		obj.type_args = list_id
	}
	return nil
}

@(require_results)
object_members :: #force_inline proc "contextless" (s: ^Type_Store, obj: ^Object_Type_Data) -> ^Structured_Members {
	if s == nil || obj == nil || obj.members_id == MEMBERS_ID_NONE || int(obj.members_id) >= paged_pool_len(&s.members) {
		return nil
	}
	return paged_pool_get(&s.members, int(obj.members_id))
}

@(require_results)
object_props :: #force_inline proc "contextless" (s: ^Type_Store, obj: ^Object_Type_Data) -> []Prop_Info {
	m := object_members(s, obj)
	return m.props if m != nil else nil
}

@(require_results)
object_call_sigs :: #force_inline proc "contextless" (s: ^Type_Store, obj: ^Object_Type_Data) -> []Sig_Id {
	m := object_members(s, obj)
	return m.call_sigs if m != nil else nil
}

@(require_results)
object_construct_sigs :: #force_inline proc "contextless" (s: ^Type_Store, obj: ^Object_Type_Data) -> []Sig_Id {
	m := object_members(s, obj)
	return m.construct_sigs if m != nil else nil
}

@(require_results)
object_index_infos :: #force_inline proc "contextless" (s: ^Type_Store, obj: ^Object_Type_Data) -> []Index_Info {
	m := object_members(s, obj)
	return m.index_infos if m != nil else nil
}

@(require_results)
object_base_types :: #force_inline proc "contextless" (s: ^Type_Store, obj: ^Object_Type_Data) -> []Type_Id {
	m := object_members(s, obj)
	return m.base_types if m != nil else nil
}

@(require_results)
object_find_prop :: proc "contextless" (s: ^Type_Store, obj: ^Object_Type_Data, name: str.Atom) -> (^Prop_Info, bool) {
	m := object_members(s, obj)
	if m == nil || len(m.props) == 0 {
		return nil, false
	}
	if len(m.prop_buckets) == 0 {
		for &p in m.props {
			if p.name == name {
				return &p, true
			}
		}
		return nil, false
	}

	buckets := raw_data(m.prop_buckets)
	props := raw_data(m.props)
	mask := m.prop_mask
	slot := ((u32(name) * FIB_HASH_32) >> m.prop_shift) & mask
	for {
		idx_plus_one := buckets[slot]
		if idx_plus_one == 0 {
			return nil, false
		}
		if props[idx_plus_one - 1].name == name {
			return &props[idx_plus_one - 1], true
		}
		slot = (slot + 1) & mask
	}
}

@(require_results)
object_find_prop_by_id :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id, name: str.Atom) -> (^Prop_Info, bool) {
	return object_find_prop(s, store_object(s, id), name)
}

// Freeze finalized member slices into exact-sized immutable `s.arena_alloc` slices with
// one-shot `prop_buckets` construction (0 pool_alloc churn!). Empty objects keep `members_id == 0`.
@(require_results)
object_freeze_members :: proc(
	s: ^Type_Store,
	id: Type_Id,
	props: []Prop_Info,
	call_sigs: []Sig_Id = nil,
	construct_sigs: []Sig_Id = nil,
	index_infos: []Index_Info = nil,
	base_types: []Type_Id = nil,
) -> mem.Allocator_Error {
	obj := store_object(s, id)
	if obj == nil {
		return .Invalid_Argument
	}
	if len(props) == 0 && len(call_sigs) == 0 && len(construct_sigs) == 0 && len(index_infos) == 0 && len(base_types) == 0 {
		if obj.members_id != MEMBERS_ID_NONE && int(obj.members_id) < paged_pool_len(&s.members) {
			m_old := paged_pool_get(&s.members, int(obj.members_id))
			_members_free_slices(s, m_old, free_arena = s.arena_supports_free)
			m_old^ = {}
			obj.members_id = MEMBERS_ID_NONE
		}
		return nil
	}

	mid, m_err := _object_ensure_members(s, id)
	if m_err != nil {
		return m_err
	}
	m := paged_pool_get(&s.members, int(mid))
	if m.props != nil || m.prop_buckets != nil || m.call_sigs != nil || m.construct_sigs != nil || m.index_infos != nil || m.base_types != nil {
		_members_free_slices(s, m, free_arena = s.arena_supports_free)
		m^ = {}
	}

	if len(props) > 0 {
		dst, err := non_zero_make([]Prop_Info, len(props), s.arena_alloc)
		if err != nil {
			return err
		}
		if len(props) <= 4 {
			for i in 0 ..< len(props) {
				dst[i] = props[i]
			}
		} else {
			copy(dst, props)
		}
		m.props = dst
		m.prop_cap = u32(len(dst))

		if len(dst) > PROP_SMALL_CAP {
			b_cap := _prop_bucket_cap_for_count(u32(len(dst)))
			buckets, b_err := make([]u32, int(b_cap), s.arena_alloc)
			if b_err != nil {
				return b_err
			}
			log2_cap := u8(intrinsics.count_trailing_zeros(b_cap))
			shift := u8(32) - log2_cap
			mask := b_cap - 1
			nb := raw_data(buckets)
			for p, idx in dst {
				slot := ((u32(p.name) * FIB_HASH_32) >> shift) & mask
				for nb[slot] != 0 {
					slot = (slot + 1) & mask
				}
				nb[slot] = u32(idx) + 1
			}
			m.prop_buckets = buckets
			m.prop_mask = mask
			m.prop_shift = shift
		}
	}

	if len(call_sigs) > 0 {
		dst, err := non_zero_make([]Sig_Id, len(call_sigs), s.arena_alloc)
		if err != nil {
			return err
		}
		if len(call_sigs) <= 4 {
			for i in 0 ..< len(call_sigs) {
				dst[i] = call_sigs[i]
			}
		} else {
			copy(dst, call_sigs)
		}
		m.call_sigs = dst
		m.call_cap = u32(len(dst))
	}

	if len(construct_sigs) > 0 {
		dst, err := non_zero_make([]Sig_Id, len(construct_sigs), s.arena_alloc)
		if err != nil {
			return err
		}
		if len(construct_sigs) <= 4 {
			for i in 0 ..< len(construct_sigs) {
				dst[i] = construct_sigs[i]
			}
		} else {
			copy(dst, construct_sigs)
		}
		m.construct_sigs = dst
		m.construct_cap = u32(len(dst))
	}

	if len(index_infos) > 0 {
		dst, err := non_zero_make([]Index_Info, len(index_infos), s.arena_alloc)
		if err != nil {
			return err
		}
		if len(index_infos) <= 4 {
			for i in 0 ..< len(index_infos) {
				dst[i] = index_infos[i]
			}
		} else {
			copy(dst, index_infos)
		}
		m.index_infos = dst
		m.index_cap = u32(len(dst))
	}

	if len(base_types) > 0 {
		dst, err := _clone_type_slice(s.arena_alloc, base_types)
		if err != nil {
			return err
		}
		m.base_types = dst
		m.base_cap = u32(len(dst))
	}

	m.frozen = true
	return nil
}

// Add or overwrite a property on an object type (safe both before and after freeze).
// Incremental / post-freeze growth uses geometric pool_alloc backing (0 bump-arena slab leaks).
@(require_results)
object_add_prop :: proc(s: ^Type_Store, id: Type_Id, prop: Prop_Info) -> mem.Allocator_Error {
	mid, m_err := _object_ensure_members(s, id)
	if m_err != nil {
		return m_err
	}
	m := paged_pool_get(&s.members, int(mid))

	if len(m.prop_buckets) == 0 {
		for &p in m.props {
			if p.name == prop.name {
				p = prop
				return nil
			}
		}
		if err := _members_append_prop_slot(s, m, prop); err != nil {
			return err
		}
		if len(m.props) > PROP_SMALL_CAP {
			return _members_rehash_props(s, m, PROP_INIT_BUCKETS)
		}
		return nil
	}

	buckets := raw_data(m.prop_buckets)
	props := raw_data(m.props)
	mask := m.prop_mask
	slot := ((u32(prop.name) * FIB_HASH_32) >> m.prop_shift) & mask
	for {
		idx_plus_one := buckets[slot]
		if idx_plus_one == 0 {
			break
		}
		if props[idx_plus_one - 1].name == prop.name {
			props[idx_plus_one - 1] = prop
			return nil
		}
		slot = (slot + 1) & mask
	}

	if (u64(len(m.props)) + 1) * 10 > u64(len(m.prop_buckets)) * 7 {
		new_cap := u32(len(m.prop_buckets)) << 1
		if new_cap == 0 || new_cap > INTERN_MAX_CAP {
			return .Out_Of_Memory
		}
		if err := _members_rehash_props(s, m, new_cap); err != nil {
			return err
		}
		buckets = raw_data(m.prop_buckets)
		mask = m.prop_mask
		slot = ((u32(prop.name) * FIB_HASH_32) >> m.prop_shift) & mask
		for buckets[slot] != 0 {
			slot = (slot + 1) & mask
		}
	}

	idx := u32(len(m.props))
	if err := _members_append_prop_slot(s, m, prop); err != nil {
		return err
	}
	buckets[slot] = idx + 1
	return nil
}

@(require_results)
object_add_call_sig :: proc(s: ^Type_Store, id: Type_Id, sig: Sig_Id, dedup: bool = false) -> mem.Allocator_Error {
	mid, m_err := _object_ensure_members(s, id)
	if m_err != nil {
		return m_err
	}
	m := paged_pool_get(&s.members, int(mid))
	if dedup {
		for existing in m.call_sigs {
			if existing == sig {
				return nil
			}
		}
	}
	return _members_append_slice_elem(s, &m.call_sigs, &m.call_cap, &m.heap_mask, .Call_Sigs, sig)
}

@(require_results)
object_add_construct_sig :: proc(s: ^Type_Store, id: Type_Id, sig: Sig_Id, dedup: bool = false) -> mem.Allocator_Error {
	mid, m_err := _object_ensure_members(s, id)
	if m_err != nil {
		return m_err
	}
	m := paged_pool_get(&s.members, int(mid))
	if dedup {
		for existing in m.construct_sigs {
			if existing == sig {
				return nil
			}
		}
	}
	return _members_append_slice_elem(s, &m.construct_sigs, &m.construct_cap, &m.heap_mask, .Construct_Sigs, sig)
}

@(require_results)
object_add_index_info :: proc(s: ^Type_Store, id: Type_Id, info: Index_Info, dedup_by_key: bool = false) -> mem.Allocator_Error {
	mid, m_err := _object_ensure_members(s, id)
	if m_err != nil {
		return m_err
	}
	m := paged_pool_get(&s.members, int(mid))
	if dedup_by_key {
		for existing in m.index_infos {
			if existing.key_type == info.key_type {
				return nil
			}
		}
	}
	return _members_append_slice_elem(s, &m.index_infos, &m.index_cap, &m.heap_mask, .Index_Infos, info)
}

@(require_results)
object_add_base_type :: proc(s: ^Type_Store, id: Type_Id, base: Type_Id, dedup: bool = false) -> mem.Allocator_Error {
	mid, m_err := _object_ensure_members(s, id)
	if m_err != nil {
		return m_err
	}
	m := paged_pool_get(&s.members, int(mid))
	if dedup {
		for existing in m.base_types {
			if existing == base {
				return nil
			}
		}
	}
	return _members_append_slice_elem(s, &m.base_types, &m.base_cap, &m.heap_mask, .Base_Types, base)
}

// Sparse cold metadata accessors (<2% of objects).
@(require_results)
object_cold_data :: proc "contextless" (s: ^Type_Store, id: Type_Id) -> ^Object_Cold_Data {
	if s == nil || id == TYPE_NONE || len(s.object_cold.entries) == 0 {
		return nil
	}
	entries := raw_data(s.object_cold.entries)
	mask := s.object_cold.mask
	slot := _hash_u32(u32(id)) & mask
	for {
		e := &entries[slot]
		if e.obj_id == TYPE_NONE {
			return nil
		}
		if e.obj_id == id {
			return e
		}
		slot = (slot + 1) & mask
	}
}

@(require_results)
object_alias_type_args :: proc "contextless" (s: ^Type_Store, id: Type_Id) -> []Type_Id {
	c := object_cold_data(s, id)
	if c == nil {
		return nil
	}
	return store_type_list(s, c.alias_type_args)
}

@(require_results)
object_set_alias_type_args :: proc(s: ^Type_Store, id: Type_Id, args: []Type_Id) -> mem.Allocator_Error {
	list_id, err := intern_type_list(s, args)
	if err != nil {
		return err
	}
	c, c_err := _object_ensure_cold(s, id)
	if c_err != nil {
		return c_err
	}
	c.alias_type_args = list_id
	return nil
}

@(require_results)
object_evolving_element :: proc "contextless" (s: ^Type_Store, id: Type_Id) -> Type_Id {
	c := object_cold_data(s, id)
	return c.evolving_element_type if c != nil else TYPE_NONE
}

@(require_results)
object_set_evolving_element :: proc(s: ^Type_Store, id: Type_Id, elem: Type_Id) -> mem.Allocator_Error {
	c, err := _object_ensure_cold(s, id)
	if err != nil {
		return err
	}
	c.evolving_element_type = elem
	return nil
}

@(require_results)
object_reverse_mapped :: proc "contextless" (s: ^Type_Store, id: Type_Id) -> (source, target: Type_Id) {
	c := object_cold_data(s, id)
	if c == nil {
		return TYPE_NONE, TYPE_NONE
	}
	return c.reverse_mapped_source, c.reverse_mapped_target
}

@(require_results)
object_set_reverse_mapped :: proc(s: ^Type_Store, id: Type_Id, source, target: Type_Id) -> mem.Allocator_Error {
	c, err := _object_ensure_cold(s, id)
	if err != nil {
		return err
	}
	c.reverse_mapped_source = source
	c.reverse_mapped_target = target
	return nil
}

@(private = "file", require_results)
_object_ensure_members :: proc(s: ^Type_Store, id: Type_Id) -> (Members_Id, mem.Allocator_Error) {
	obj := store_object(s, id)
	if obj == nil {
		return MEMBERS_ID_NONE, .Invalid_Argument
	}
	if obj.members_id != MEMBERS_ID_NONE {
		return obj.members_id, nil
	}
	mid := Members_Id(paged_pool_len(&s.members))
	if _, err := _store_pool_append(s, &s.members, Structured_Members{}); err != nil {
		return MEMBERS_ID_NONE, err
	}
	obj.members_id = mid
	return mid, nil
}

@(private = "file", require_results)
_prop_bucket_cap_for_count :: #force_inline proc "contextless" (count: u32) -> u32 {
	cap_v := PROP_INIT_BUCKETS
	for (u64(count) * 10 > u64(cap_v) * 7) && cap_v < INTERN_MAX_CAP {
		cap_v <<= 1
	}
	return cap_v
}

@(private = "file", require_results)
_next_pow2_u32 :: #force_inline proc "contextless" (v: u32) -> u32 {
	if v <= 4 {
		return 4
	}
	x := v - 1
	x |= x >> 1
	x |= x >> 2
	x |= x >> 4
	x |= x >> 8
	x |= x >> 16
	return x + 1
}

@(private = "file", require_results)
_members_append_prop_slot :: proc(s: ^Type_Store, m: ^Structured_Members, prop: Prop_Info) -> mem.Allocator_Error {
	return _members_append_slice_elem(s, &m.props, &m.prop_cap, &m.heap_mask, .Props, prop)
}

@(private = "file", require_results)
_members_append_slice_elem :: proc(
	s: ^Type_Store,
	slice_ptr: ^[]$T,
	cap_ptr: ^u32,
	heap_mask: ^Member_Heap_Flags,
	flag: Member_Heap_Flag,
	elem: T,
) -> mem.Allocator_Error {
	cur := slice_ptr^
	cur_len := len(cur)
	in_heap := flag in heap_mask^
	if !in_heap || cur_len >= int(cap_ptr^) {
		new_cap := max(u32(4), _next_pow2_u32(u32(cur_len) + 1))
		buf, err := non_zero_make([]T, int(new_cap), s.pool_alloc)
		if err != nil {
			return err
		}
		if cur_len > 0 {
			copy(buf[:cur_len], cur)
		}
		if cur != nil {
			if in_heap {
				old_bytes := uint(cap_ptr^) * size_of(T)
				if s.member_heap_bytes >= old_bytes {
					s.member_heap_bytes -= old_bytes
				}
				delete(raw_data(cur)[:int(cap_ptr^)], s.pool_alloc)
			} else if s.arena_supports_free {
				delete(cur, s.arena_alloc)
			}
		}
		buf[cur_len] = elem
		slice_ptr^ = buf[:cur_len + 1]
		cap_ptr^ = new_cap
		heap_mask^ += {flag}
		s.any_heap_member_slices = true
		s.member_heap_bytes += uint(new_cap) * size_of(T)
		return nil
	}
	full := raw_data(cur)[:int(cap_ptr^)]
	full[cur_len] = elem
	slice_ptr^ = full[:cur_len + 1]
	return nil
}

@(private = "file", require_results)
_members_rehash_props :: proc(
	s: ^Type_Store,
	m: ^Structured_Members,
	new_cap: u32,
) -> mem.Allocator_Error {
	new_buckets, err := make([]u32, int(new_cap), s.pool_alloc)
	if err != nil {
		return err
	}
	log2_cap := u8(intrinsics.count_trailing_zeros(new_cap))
	new_shift := u8(32) - log2_cap
	new_mask := new_cap - 1

	nb := raw_data(new_buckets)
	for p, idx in m.props {
		slot := ((u32(p.name) * FIB_HASH_32) >> new_shift) & new_mask
		for nb[slot] != 0 {
			slot = (slot + 1) & new_mask
		}
		nb[slot] = u32(idx) + 1
	}

	if m.prop_buckets != nil {
		if .Prop_Buckets in m.heap_mask {
			old_bytes := uint(len(m.prop_buckets)) * size_of(u32)
			if s.member_heap_bytes >= old_bytes {
				s.member_heap_bytes -= old_bytes
			}
			delete(m.prop_buckets, s.pool_alloc)
		} else if s.arena_supports_free {
			delete(m.prop_buckets, s.arena_alloc)
		}
	}
	m.prop_buckets = new_buckets
	m.prop_mask = new_mask
	m.prop_shift = new_shift
	m.heap_mask += {.Prop_Buckets}
	s.any_heap_member_slices = true
	s.member_heap_bytes += uint(new_cap) * size_of(u32)
	return nil
}

@(private = "file")
_members_free_slices :: proc(s: ^Type_Store, m: ^Structured_Members, free_arena: bool) {
	if m.props != nil {
		if .Props in m.heap_mask {
			old_bytes := uint(m.prop_cap) * size_of(Prop_Info)
			if s.member_heap_bytes >= old_bytes {
				s.member_heap_bytes -= old_bytes
			}
			delete(raw_data(m.props)[:int(m.prop_cap)], s.pool_alloc)
		} else if free_arena {
			delete(m.props, s.arena_alloc)
		}
	}
	if m.prop_buckets != nil {
		if .Prop_Buckets in m.heap_mask {
			old_bytes := uint(len(m.prop_buckets)) * size_of(u32)
			if s.member_heap_bytes >= old_bytes {
				s.member_heap_bytes -= old_bytes
			}
			delete(m.prop_buckets, s.pool_alloc)
		} else if free_arena {
			delete(m.prop_buckets, s.arena_alloc)
		}
	}
	if m.call_sigs != nil {
		if .Call_Sigs in m.heap_mask {
			old_bytes := uint(m.call_cap) * size_of(Sig_Id)
			if s.member_heap_bytes >= old_bytes {
				s.member_heap_bytes -= old_bytes
			}
			delete(raw_data(m.call_sigs)[:int(m.call_cap)], s.pool_alloc)
		} else if free_arena {
			delete(m.call_sigs, s.arena_alloc)
		}
	}
	if m.construct_sigs != nil {
		if .Construct_Sigs in m.heap_mask {
			old_bytes := uint(m.construct_cap) * size_of(Sig_Id)
			if s.member_heap_bytes >= old_bytes {
				s.member_heap_bytes -= old_bytes
			}
			delete(raw_data(m.construct_sigs)[:int(m.construct_cap)], s.pool_alloc)
		} else if free_arena {
			delete(m.construct_sigs, s.arena_alloc)
		}
	}
	if m.index_infos != nil {
		if .Index_Infos in m.heap_mask {
			old_bytes := uint(m.index_cap) * size_of(Index_Info)
			if s.member_heap_bytes >= old_bytes {
				s.member_heap_bytes -= old_bytes
			}
			delete(raw_data(m.index_infos)[:int(m.index_cap)], s.pool_alloc)
		} else if free_arena {
			delete(m.index_infos, s.arena_alloc)
		}
	}
	if m.base_types != nil {
		if .Base_Types in m.heap_mask {
			old_bytes := uint(m.base_cap) * size_of(Type_Id)
			if s.member_heap_bytes >= old_bytes {
				s.member_heap_bytes -= old_bytes
			}
			delete(raw_data(m.base_types)[:int(m.base_cap)], s.pool_alloc)
		} else if free_arena {
			delete(m.base_types, s.arena_alloc)
		}
	}
}

@(private = "file", require_results)
_object_ensure_cold :: proc(s: ^Type_Store, id: Type_Id) -> (^Object_Cold_Data, mem.Allocator_Error) {
	if id == TYPE_NONE {
		return nil, .Invalid_Argument
	}
	tbl := &s.object_cold
	if len(tbl.entries) == 0 {
		if err := _object_cold_grow(s, tbl, 16, s.pool_alloc); err != nil {
			return nil, err
		}
	} else if (u64(tbl.count) + 1) * 10 > u64(len(tbl.entries)) * 7 {
		new_cap := u32(len(tbl.entries)) << 1
		if new_cap == 0 || new_cap > INTERN_MAX_CAP {
			return nil, .Out_Of_Memory
		}
		if err := _object_cold_grow(s, tbl, new_cap, s.pool_alloc); err != nil {
			return nil, err
		}
	}
	entries := raw_data(tbl.entries)
	mask := tbl.mask
	slot := _hash_u32(u32(id)) & mask
	for {
		e := &entries[slot]
		if e.obj_id == TYPE_NONE {
			e^ = Object_Cold_Data{obj_id = id}
			tbl.count += 1
			return e, nil
		}
		if e.obj_id == id {
			return e, nil
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file", require_results)
_object_cold_grow :: proc(
	s: ^Type_Store,
	tbl: ^Object_Cold_Table,
	new_cap: u32,
	alloc: mem.Allocator,
) -> mem.Allocator_Error {
	if b_err := _store_check_budget_cold(s, uint(new_cap) * size_of(Object_Cold_Data)); b_err != nil {
		return b_err
	}
	new_entries, err := make([]Object_Cold_Data, int(new_cap), alloc)
	if err != nil {
		return err
	}
	new_mask := new_cap - 1
	ne := raw_data(new_entries)
	for e in tbl.entries {
		if e.obj_id == TYPE_NONE {
			continue
		}
		slot := _hash_u32(u32(e.obj_id)) & new_mask
		for ne[slot].obj_id != TYPE_NONE {
			slot = (slot + 1) & new_mask
		}
		ne[slot] = e
	}
	if tbl.entries != nil {
		delete(tbl.entries, alloc)
	}
	tbl.entries = new_entries
	tbl.mask = new_mask
	return nil
}

// ============================================================================
// Literal, Unique Symbol & Freshness Constructors
// ============================================================================

@(require_results)
make_string_literal :: proc(
	s: ^Type_Store,
	atom: str.Atom,
	raw_text: string,
) -> (Type_Id, mem.Allocator_Error) {
	return _make_string_literal_internal(s, atom, raw_text, binder.SYMBOL_ID_NONE, {.String_Literal})
}

@(require_results)
make_number_literal :: proc(s: ^Type_Store, val: f64) -> (Type_Id, mem.Allocator_Error) {
	return _make_number_literal_internal(s, val, binder.SYMBOL_ID_NONE, {.Number_Literal})
}

@(require_results)
make_bigint_literal :: proc(
	s: ^Type_Store,
	atom: str.Atom,
	raw_text: string,
) -> (Type_Id, mem.Allocator_Error) {
	h := _hash_u32(u32(atom))
	if len(s.bigint_lit_intern.buckets) > 0 {
		buckets := raw_data(s.bigint_lit_intern.buckets)
		mask := s.bigint_lit_intern.mask
		slot := h & mask
		for {
			b := buckets[slot]
			if b.id == TYPE_NONE {
				break
			}
			if b.hash == h {
				lit := paged_pool_get(&s.literals, int(paged_pool_get(&s.headers, int(b.id)).payload_idx))
				if lit.str_atom == atom && lit.enum_symbol == binder.SYMBOL_ID_NONE {
					return b.id, nil
				}
			}
			slot = (slot + 1) & mask
		}
	}

	owned_text, text_err := _clone_string(s, raw_text)
	if text_err != nil {
		return TYPE_NONE, text_err
	}
	payload_idx := u32(paged_pool_len(&s.literals))
	id := Type_Id(paged_pool_len(&s.headers))
	_, l_err := _store_pool_append(s, &s.literals, Literal_Data{
		raw_text     = owned_text,
		str_atom     = atom,
		regular_type = id,
		kind         = .BigInt,
	})
	if l_err != nil {
		return TYPE_NONE, l_err
	}
	_, h_err := _store_pool_append(s, &s.headers, Type_Header{
		flags       = {.BigInt_Literal},
		payload_idx = payload_idx,
		kind        = .Literal,
	})
	if h_err != nil {
		return TYPE_NONE, h_err
	}
	if i_err := _intern_put(s, &s.bigint_lit_intern, h, id, s.pool_alloc); i_err != nil {
		return TYPE_NONE, i_err
	}
	return id, nil
}

// Create an interned enum member literal backed by a string or number literal base type.
@(require_results)
make_enum_literal :: proc(
	s: ^Type_Store,
	enum_symbol: binder.Symbol_Id,
	base_lit: Type_Id,
	enum_parent: binder.Symbol_Id = binder.SYMBOL_ID_NONE,
) -> (Type_Id, mem.Allocator_Error) {
	lit := store_literal(s, base_lit)
	if lit == nil {
		return TYPE_ERROR, nil
	}
	id: Type_Id
	err: mem.Allocator_Error
	#partial switch lit.kind {
	case .String:
		id, err = _make_string_literal_internal(
			s,
			lit.str_atom,
			lit.raw_text,
			enum_symbol,
			{.String_Literal, .Enum_Literal},
		)
	case .Number:
		id, err = _make_number_literal_internal(
			s,
			lit.num_val,
			enum_symbol,
			{.Number_Literal, .Enum_Literal},
		)
	case:
		return TYPE_ERROR, nil
	}
	if err == nil && enum_parent != binder.SYMBOL_ID_NONE {
		if res_lit := store_literal(s, id); res_lit != nil {
			res_lit.enum_parent = enum_parent
		}
	}
	return id, err
}

@(require_results)
make_unique_symbol :: proc(
	s: ^Type_Store,
	name: str.Atom,
	symbol: binder.Symbol_Id,
) -> (Type_Id, mem.Allocator_Error) {
	if symbol != binder.SYMBOL_ID_NONE {
		if existing, ok := s.unique_symbols_by_sym[symbol]; ok {
			return existing, nil
		}
	}
	payload_idx := u32(paged_pool_len(&s.unique_symbols))
	id := Type_Id(paged_pool_len(&s.headers))
	_, err := _store_pool_append(s, &s.unique_symbols, Unique_Symbol_Data{name = name, symbol = symbol})
	if err != nil {
		return TYPE_NONE, err
	}
	_, h_err := _store_pool_append(s, &s.headers, Type_Header{
		flags       = {.Unique_ES_Symbol},
		payload_idx = payload_idx,
		symbol      = symbol,
		kind        = .Unique_Symbol,
	})
	if h_err != nil {
		return TYPE_NONE, h_err
	}
	if symbol != binder.SYMBOL_ID_NONE {
		if s.unique_symbols_by_sym == nil {
			m, m_err := make(map[binder.Symbol_Id]Type_Id, 8, s.pool_alloc)
			if m_err != nil {
				return TYPE_NONE, m_err
			}
			s.unique_symbols_by_sym = m
		}
		s.unique_symbols_by_sym[symbol] = id
	}
	return id, nil
}

// Return the fresh (widening) counterpart of a literal type, caching it on the regular literal.
@(require_results)
make_fresh_literal :: proc(s: ^Type_Store, id: Type_Id) -> (Type_Id, mem.Allocator_Error) {
	h := store_header(s, id)
	if h == nil || h.kind != .Literal {
		return id, nil
	}
	if .Fresh_Literal in h.object_flags {
		return id, nil
	}
	reg_idx := h.payload_idx
	reg_lit_ptr := paged_pool_get(&s.literals, int(reg_idx))
	if reg_lit_ptr.fresh_type != TYPE_NONE {
		return reg_lit_ptr.fresh_type, nil
	}

	reg_lit := reg_lit_ptr^
	reg_header := h^
	fresh_payload_idx := u32(paged_pool_len(&s.literals))
	fresh_id := Type_Id(paged_pool_len(&s.headers))

	fresh_lit := reg_lit
	fresh_lit.fresh_type = fresh_id
	fresh_lit.regular_type = id

	_, l_err := _store_pool_append(s, &s.literals, fresh_lit)
	if l_err != nil {
		return TYPE_NONE, l_err
	}
	fresh_header := reg_header
	fresh_header.object_flags |= {.Fresh_Literal}
	fresh_header.payload_idx = fresh_payload_idx
	_, h_err := _store_pool_append(s, &s.headers, fresh_header)
	if h_err != nil {
		return TYPE_NONE, h_err
	}
	reg_lit_ptr.fresh_type = fresh_id
	return fresh_id, nil
}

// Strip `.Fresh_Literal` freshness from a literal, fresh object literal, or union.
@(require_results)
get_regular_type :: proc "contextless" (s: ^Type_Store, id: Type_Id) -> Type_Id {
	h := store_header(s, id)
	if h == nil {
		return id
	}
	#partial switch h.kind {
	case .Literal:
		if .Fresh_Literal in h.object_flags {
			reg := paged_pool_get(&s.literals, int(h.payload_idx)).regular_type
			if reg != TYPE_NONE {
				return reg
			}
		}
	case .Object:
		if .Fresh_Literal in h.object_flags {
			reg := paged_pool_get(&s.objects, int(h.payload_idx)).regular_type
			if reg != TYPE_NONE {
				return reg
			}
		}
	case .Union:
		reg := paged_pool_get(&s.unions, int(h.payload_idx)).regular_type
		if reg != TYPE_NONE {
			return reg
		}
	}
	return id
}

// ============================================================================
// Structured & Type-Level Constructors
// ============================================================================

@(require_results)
make_object_type :: proc(
	s: ^Type_Store,
	obj_flags: Object_Flags,
	symbol: binder.Symbol_Id = binder.SYMBOL_ID_NONE,
	name: str.Atom = str.ATOM_NONE,
) -> (Type_Id, mem.Allocator_Error) {
	payload_idx := u32(paged_pool_len(&s.objects))
	id := Type_Id(paged_pool_len(&s.headers))
	_, o_err := _store_pool_append(s, &s.objects, Object_Type_Data{name = name})
	if o_err != nil {
		return TYPE_NONE, o_err
	}
	_, h_err := _store_pool_append(s, &s.headers, Type_Header{
		flags        = {.Object},
		object_flags = obj_flags - {.Instantiable_Checked, .Is_Instantiable},
		payload_idx  = payload_idx,
		symbol       = symbol,
		kind         = .Object,
	})
	if h_err != nil {
		return TYPE_NONE, h_err
	}
	return id, nil
}

// Create or reuse an interned generic type instantiation / reference `Target<Arg0, Arg1, ...>`.
// Uses a 4-byte keyless open-addressed `ref_inst_cache` keyed by `(target, arg_list: Type_List_Id)`.
@(require_results)
make_type_reference :: proc(
	s: ^Type_Store,
	target: Type_Id,
	type_args: []Type_Id = nil,
) -> (Type_Id, mem.Allocator_Error) {
	args_list, list_err := intern_type_list(s, type_args)
	if list_err != nil {
		return TYPE_NONE, list_err
	}

	h := _hash_u32_pair(u32(target), u32(args_list))
	if len(s.ref_inst_cache.buckets) > 0 {
		buckets := raw_data(s.ref_inst_cache.buckets)
		mask := s.ref_inst_cache.mask
		slot := h & mask
		for {
			bid := buckets[slot]
			if bid == TYPE_NONE {
				break
			}
			obj := paged_pool_get(&s.objects, int(paged_pool_get(&s.headers, int(bid)).payload_idx))
			if obj.target == target && obj.type_args == args_list {
				return bid, nil
			}
			slot = (slot + 1) & mask
		}
	}

	target_sym := binder.SYMBOL_ID_NONE
	target_name := str.ATOM_NONE
	if th := store_header(s, target); th != nil {
		target_sym = th.symbol
		if th.kind == .Object {
			target_name = paged_pool_get(&s.objects, int(th.payload_idx)).name
		}
	}

	obj_flags := Object_Flags{.Reference}
	if args_list != TYPE_LIST_NONE {
		obj_flags |= {.Instantiated}
	}

	payload_idx := u32(paged_pool_len(&s.objects))
	id := Type_Id(paged_pool_len(&s.headers))
	_, o_err := _store_pool_append(s, &s.objects, Object_Type_Data{
		name      = target_name,
		target    = target,
		type_args = args_list,
	})
	if o_err != nil {
		return TYPE_NONE, o_err
	}
	_, h_err := _store_pool_append(s, &s.headers, Type_Header{
		flags        = {.Object},
		object_flags = obj_flags,
		payload_idx  = payload_idx,
		symbol       = target_sym,
		kind         = .Object,
	})
	if h_err != nil {
		return TYPE_NONE, h_err
	}
	if i_err := _ref_inst_put(s, h, id); i_err != nil {
		return TYPE_NONE, i_err
	}
	return id, nil
}

@(require_results)
make_tuple_type :: proc(
	s: ^Type_Store,
	elem_types: []Type_Id,
	elem_flags: []Tuple_Elem_Flags = nil,
	elem_names: []str.Atom = nil,
	is_readonly: bool = false,
) -> (Type_Id, mem.Allocator_Error) {
	n := len(elem_types)
	if n > MAX_TUPLE_ELEMENTS {
		s.union_complexity_exceeded = true
		return TYPE_ERROR, nil
	}
	h := _hash_tuple(elem_types, elem_flags, elem_names, is_readonly)
	if len(s.tuple_intern.buckets) > 0 {
		buckets := raw_data(s.tuple_intern.buckets)
		mask := s.tuple_intern.mask
		slot := h & mask
		for {
			b := buckets[slot]
			if b.id == TYPE_NONE {
				break
			}
			if b.hash == h {
				tup := paged_pool_get(&s.tuples, int(paged_pool_get(&s.headers, int(b.id)).payload_idx))
				if _tuple_matches(tup, elem_types, elem_flags, elem_names, is_readonly) {
					return b.id, nil
				}
			}
			slot = (slot + 1) & mask
		}
	}

	types_copy: []Type_Id
	flags_copy: []Tuple_Elem_Flags
	names_copy: []str.Atom

	if n > 0 {
		tc, t_err := _clone_type_slice(s.arena_alloc, elem_types)
		if t_err != nil {
			return TYPE_NONE, t_err
		}
		types_copy = tc

		fc, f_err := non_zero_make([]Tuple_Elem_Flags, n, s.arena_alloc)
		if f_err != nil {
			if s.arena_supports_free {
				delete(types_copy, s.arena_alloc)
			}
			return TYPE_NONE, f_err
		}
		for i in 0 ..< n {
			if i < len(elem_flags) && elem_flags[i] != {} {
				fc[i] = elem_flags[i]
			} else {
				fc[i] = {.Required}
			}
		}
		flags_copy = fc

		if len(elem_names) > 0 {
			nc, n_err := non_zero_make([]str.Atom, n, s.arena_alloc)
			if n_err != nil {
				if s.arena_supports_free {
					delete(types_copy, s.arena_alloc)
					delete(flags_copy, s.arena_alloc)
				}
				return TYPE_NONE, n_err
			}
			for i in 0 ..< n {
				nc[i] = elem_names[i] if i < len(elem_names) else str.ATOM_NONE
			}
			names_copy = nc
		}
	}

	min_len: u32 = 0
	fixed_len: u32 = 0
	seen_variadic_or_rest := false
	combined: Tuple_Elem_Flags
	for f in flags_copy {
		combined |= f
		if .Required in f {
			min_len += 1
		}
		if (.Rest in f) || (.Variadic in f) {
			seen_variadic_or_rest = true
		} else if !seen_variadic_or_rest {
			fixed_len += 1
		}
	}

	obj_flags := Object_Flags{.Reference, .Tuple}
	if is_readonly {
		obj_flags |= {.Readonly_Tuple}
	}

	payload_idx := u32(paged_pool_len(&s.tuples))
	id := Type_Id(paged_pool_len(&s.headers))
	_, tup_err := _store_pool_append(s, &s.tuples, Tuple_Data{
		elem_types     = types_copy,
		elem_flags     = flags_copy,
		elem_names     = names_copy,
		min_length     = min_len,
		fixed_length   = fixed_len,
		is_readonly    = is_readonly,
		combined_flags = combined,
	})
	if tup_err != nil {
		if s.arena_supports_free {
			if types_copy != nil {
				delete(types_copy, s.arena_alloc)
			}
			if flags_copy != nil {
				delete(flags_copy, s.arena_alloc)
			}
			if names_copy != nil {
				delete(names_copy, s.arena_alloc)
			}
		}
		return TYPE_NONE, tup_err
	}
	_, h_err := _store_pool_append(s, &s.headers, Type_Header{
		flags        = {.Object},
		object_flags = obj_flags,
		payload_idx  = payload_idx,
		kind         = .Tuple,
	})
	if h_err != nil {
		return TYPE_NONE, h_err
	}
	if i_err := _intern_put(s, &s.tuple_intern, h, id, s.pool_alloc); i_err != nil {
		return TYPE_NONE, i_err
	}
	return id, nil
}

// Allocate a non-interned Type_Reference shell whose `type_args` are populated via
// `object_set_type_args` after an enclosing recursive type alias finishes resolving.
@(require_results)
make_deferred_type_reference :: proc(
	s: ^Type_Store,
	target: Type_Id,
	arity: int = 0,
) -> (Type_Id, mem.Allocator_Error) {
	target_sym := binder.SYMBOL_ID_NONE
	target_name := str.ATOM_NONE
	if th := store_header(s, target); th != nil {
		target_sym = th.symbol
		if th.kind == .Object {
			target_name = paged_pool_get(&s.objects, int(th.payload_idx)).name
		}
	}

	obj_flags := Object_Flags{.Reference}
	type_args_id := TYPE_LIST_NONE
	if arity > 0 {
		obj_flags |= {.Instantiated}
		// Intern a placeholder list of `arity` TYPE_NONE entries so callers checking
		// `len(object_type_args(s, shell))` or scanning for unresolved `TYPE_NONE` args
		// (e.g. `could_contain_type_variables`) behave identically until `object_set_type_args`
		// replaces `type_args` with the resolved interned `Type_List_Id`.
		zero_stack: [16]Type_Id
		if arity <= len(zero_stack) {
			tl_id, tl_err := intern_type_list(s, zero_stack[:arity])
			if tl_err != nil {
				return TYPE_NONE, tl_err
			}
			type_args_id = tl_id
		} else {
			zeros, z_err := make([]Type_Id, arity, s.pool_alloc)
			if z_err != nil {
				return TYPE_NONE, z_err
			}
			defer delete(zeros, s.pool_alloc)
			tl_id, tl_err := intern_type_list(s, zeros)
			if tl_err != nil {
				return TYPE_NONE, tl_err
			}
			type_args_id = tl_id
		}
	}

	payload_idx := u32(paged_pool_len(&s.objects))
	id := Type_Id(paged_pool_len(&s.headers))
	_, o_err := _store_pool_append(s, &s.objects, Object_Type_Data{
		name      = target_name,
		target    = target,
		type_args = type_args_id,
	})
	if o_err != nil {
		return TYPE_NONE, o_err
	}
	_, h_err := _store_pool_append(s, &s.headers, Type_Header{
		flags        = {.Object},
		object_flags = obj_flags,
		payload_idx  = payload_idx,
		symbol       = target_sym,
		kind         = .Object,
	})
	if h_err != nil {
		return TYPE_NONE, h_err
	}
	return id, nil
}

// Allocate a non-interned Tuple shell whose element types are populated after
// an enclosing recursive type alias finishes resolving.
@(require_results)
make_deferred_tuple_shell :: proc(
	s: ^Type_Store,
	is_readonly: bool = false,
) -> (Type_Id, mem.Allocator_Error) {
	obj_flags := Object_Flags{.Reference, .Tuple}
	if is_readonly {
		obj_flags |= {.Readonly_Tuple}
	}
	payload_idx := u32(paged_pool_len(&s.tuples))
	id := Type_Id(paged_pool_len(&s.headers))
	_, tup_err := _store_pool_append(s, &s.tuples, Tuple_Data{
		is_readonly = is_readonly,
	})
	if tup_err != nil {
		return TYPE_NONE, tup_err
	}
	_, h_err := _store_pool_append(s, &s.headers, Type_Header{
		flags        = {.Object},
		object_flags = obj_flags,
		payload_idx  = payload_idx,
		kind         = .Tuple,
	})
	if h_err != nil {
		return TYPE_NONE, h_err
	}
	return id, nil
}

// Populate a deferred tuple shell previously created by `make_deferred_tuple_shell`.
populate_deferred_tuple_shell :: proc(
	s: ^Type_Store,
	id: Type_Id,
	elem_types: []Type_Id,
	elem_flags: []Tuple_Elem_Flags = nil,
	elem_names: []str.Atom = nil,
) -> mem.Allocator_Error {
	tup := store_tuple(s, id)
	if tup == nil {
		return nil
	}
	n := len(elem_types)
	types_copy: []Type_Id
	flags_copy: []Tuple_Elem_Flags
	names_copy: []str.Atom

	if n > 0 {
		tc, t_err := _clone_type_slice(s.arena_alloc, elem_types)
		if t_err != nil {
			return t_err
		}
		types_copy = tc

		fc, f_err := non_zero_make([]Tuple_Elem_Flags, n, s.arena_alloc)
		if f_err != nil {
			if s.arena_supports_free {
				delete(types_copy, s.arena_alloc)
			}
			return f_err
		}
		for i in 0 ..< n {
			if i < len(elem_flags) && elem_flags[i] != {} {
				fc[i] = elem_flags[i]
			} else {
				fc[i] = {.Required}
			}
		}
		flags_copy = fc

		if len(elem_names) > 0 {
			nc, n_err := non_zero_make([]str.Atom, n, s.arena_alloc)
			if n_err != nil {
				if s.arena_supports_free {
					delete(types_copy, s.arena_alloc)
					delete(flags_copy, s.arena_alloc)
				}
				return n_err
			}
			for i in 0 ..< n {
				nc[i] = elem_names[i] if i < len(elem_names) else str.ATOM_NONE
			}
			names_copy = nc
		}
	}

	min_len: u32 = 0
	fixed_len: u32 = 0
	seen_variadic_or_rest := false
	combined: Tuple_Elem_Flags
	for f in flags_copy {
		combined |= f
		if .Required in f {
			min_len += 1
		}
		if (.Rest in f) || (.Variadic in f) {
			seen_variadic_or_rest = true
		} else if !seen_variadic_or_rest {
			fixed_len += 1
		}
	}

	if s.arena_supports_free {
		if tup.elem_types != nil {
			delete(tup.elem_types, s.arena_alloc)
		}
		if tup.elem_flags != nil {
			delete(tup.elem_flags, s.arena_alloc)
		}
		if tup.elem_names != nil {
			delete(tup.elem_names, s.arena_alloc)
		}
	}
	tup.elem_types = types_copy
	tup.elem_flags = flags_copy
	tup.elem_names = names_copy
	tup.min_length = min_len
	tup.fixed_length = fixed_len
	tup.combined_flags = combined
	return nil
}

@(require_results)
make_type_param :: proc(
	s: ^Type_Store,
	symbol: binder.Symbol_Id = binder.SYMBOL_ID_NONE,
	name: str.Atom = str.ATOM_NONE,
	constraint: Type_Id = TYPE_NONE,
	default_type: Type_Id = TYPE_NONE,
	is_this_type: bool = false,
	is_const: bool = false,
	decl: binder.Node_Ref = binder.NODE_REF_NONE,
	has_default: bool = false,
) -> (Type_Id, mem.Allocator_Error) {
	payload_idx := u32(paged_pool_len(&s.type_params))
	id := Type_Id(paged_pool_len(&s.headers))
	_, err := _store_pool_append(s, &s.type_params, Type_Param_Data{
		name         = name,
		symbol       = symbol,
		decl         = decl,
		constraint   = constraint,
		default_type = default_type,
		is_this_type = is_this_type,
		is_const     = is_const,
		has_default  = has_default || default_type != TYPE_NONE,
	})
	if err != nil {
		return TYPE_NONE, err
	}
	_, h_err := _store_pool_append(s, &s.headers, Type_Header{
		flags       = {.Type_Parameter},
		payload_idx = payload_idx,
		symbol      = symbol,
		kind        = .Type_Parameter,
	})
	if h_err != nil {
		return TYPE_NONE, h_err
	}
	if is_const {
		s.has_const_type_param = true
	}
	return id, nil
}

@(require_results)
make_index_type :: proc(
	s: ^Type_Store,
	target: Type_Id,
	strings_only: bool = false,
) -> (Type_Id, mem.Allocator_Error) {
	h := _hash_u32_pair(u32(target), u32(1 if strings_only else 0))
	if len(s.index_intern.buckets) > 0 {
		buckets := raw_data(s.index_intern.buckets)
		mask := s.index_intern.mask
		slot := h & mask
		for {
			b := buckets[slot]
			if b.id == TYPE_NONE {
				break
			}
			if b.hash == h {
				idx_t := paged_pool_get(&s.index_types, int(paged_pool_get(&s.headers, int(b.id)).payload_idx))
				if idx_t.target == target && idx_t.strings_only == strings_only {
					return b.id, nil
				}
			}
			slot = (slot + 1) & mask
		}
	}

	payload_idx := u32(paged_pool_len(&s.index_types))
	id := Type_Id(paged_pool_len(&s.headers))
	_, err := _store_pool_append(s, &s.index_types, Index_Type_Data{target = target, strings_only = strings_only})
	if err != nil {
		return TYPE_NONE, err
	}
	_, h_err := _store_pool_append(s, &s.headers, Type_Header{
		flags       = {.Index},
		payload_idx = payload_idx,
		kind        = .Index,
	})
	if h_err != nil {
		return TYPE_NONE, h_err
	}
	if i_err := _intern_put(s, &s.index_intern, h, id, s.pool_alloc); i_err != nil {
		return TYPE_NONE, i_err
	}
	return id, nil
}

@(require_results)
make_indexed_access_type :: proc(
	s: ^Type_Store,
	object_type, index_type: Type_Id,
) -> (Type_Id, mem.Allocator_Error) {
	h := _hash_u32_pair(u32(object_type), u32(index_type))
	if len(s.indexed_access_intern.buckets) > 0 {
		buckets := raw_data(s.indexed_access_intern.buckets)
		mask := s.indexed_access_intern.mask
		slot := h & mask
		for {
			b := buckets[slot]
			if b.id == TYPE_NONE {
				break
			}
			if b.hash == h {
				ia := paged_pool_get(&s.indexed_accesses, int(paged_pool_get(&s.headers, int(b.id)).payload_idx))
				if ia.object_type == object_type && ia.index_type == index_type {
					return b.id, nil
				}
			}
			slot = (slot + 1) & mask
		}
	}

	payload_idx := u32(paged_pool_len(&s.indexed_accesses))
	id := Type_Id(paged_pool_len(&s.headers))
	_, err := _store_pool_append(s, &s.indexed_accesses, Indexed_Access_Data{
		object_type = object_type,
		index_type  = index_type,
	})
	if err != nil {
		return TYPE_NONE, err
	}
	_, h_err := _store_pool_append(s, &s.headers, Type_Header{
		flags       = {.Indexed_Access},
		payload_idx = payload_idx,
		kind        = .Indexed_Access,
	})
	if h_err != nil {
		return TYPE_NONE, h_err
	}
	if i_err := _intern_put(s, &s.indexed_access_intern, h, id, s.pool_alloc); i_err != nil {
		return TYPE_NONE, i_err
	}
	return id, nil
}

@(require_results)
make_conditional_type :: proc(
	s: ^Type_Store,
	data: Conditional_Data,
) -> (Type_Id, mem.Allocator_Error) {
	copy_data := data
	if len(data.infer_params) > 0 {
		ip, err := _clone_type_slice(s.arena_alloc, data.infer_params)
		if err != nil {
			return TYPE_NONE, err
		}
		copy_data.infer_params = ip
	} else {
		copy_data.infer_params = nil
	}

	payload_idx := u32(paged_pool_len(&s.conditionals))
	id := Type_Id(paged_pool_len(&s.headers))
	if copy_data.origin == TYPE_NONE {
		copy_data.origin = id
	}
	_, err := _store_pool_append(s, &s.conditionals, copy_data)
	if err != nil {
		if s.arena_supports_free && copy_data.infer_params != nil {
			delete(copy_data.infer_params, s.arena_alloc)
		}
		return TYPE_NONE, err
	}
	_, h_err := _store_pool_append(s, &s.headers, Type_Header{
		flags       = {.Conditional},
		payload_idx = payload_idx,
		kind        = .Conditional,
	})
	if h_err != nil {
		return TYPE_NONE, h_err
	}
	return id, nil
}

@(require_results)
make_mapped_type :: proc(s: ^Type_Store, data: Mapped_Data) -> (Type_Id, mem.Allocator_Error) {
	payload_idx := u32(paged_pool_len(&s.mapped_types))
	id := Type_Id(paged_pool_len(&s.headers))
	copy_data := data
	if copy_data.origin == TYPE_NONE {
		copy_data.origin = id
	}
	_, err := _store_pool_append(s, &s.mapped_types, copy_data)
	if err != nil {
		return TYPE_NONE, err
	}
	_, h_err := _store_pool_append(s, &s.headers, Type_Header{
		flags        = {.Object},
		object_flags = {.Mapped},
		payload_idx  = payload_idx,
		kind         = .Mapped,
	})
	if h_err != nil {
		return TYPE_NONE, h_err
	}
	return id, nil
}

@(require_results)
make_template_literal_type :: proc(
	s: ^Type_Store,
	texts: []string,
	types: []Type_Id,
) -> (Type_Id, mem.Allocator_Error) {
	if len(types) > MAX_TEMPLATE_LITERAL_PLACEHOLDERS {
		s.union_complexity_exceeded = true
		return TYPE_ERROR, nil
	}
	h := _hash_template_literal(texts, types)
	if len(s.template_lit_intern.buckets) > 0 {
		buckets := raw_data(s.template_lit_intern.buckets)
		mask := s.template_lit_intern.mask
		slot := h & mask
		for {
			b := buckets[slot]
			if b.id == TYPE_NONE {
				break
			}
			if b.hash == h {
				tpl := paged_pool_get(&s.template_literals, int(paged_pool_get(&s.headers, int(b.id)).payload_idx))
				if _string_slices_eq(tpl.texts, texts) && _type_slices_eq(tpl.types, types) {
					return b.id, nil
				}
			}
			slot = (slot + 1) & mask
		}
	}

	texts_copy: []string
	if len(texts) > 0 {
		tc, err := non_zero_make([]string, len(texts), s.arena_alloc)
		if err != nil {
			return TYPE_NONE, err
		}
		for t, i in texts {
			owned, s_err := _clone_string(s, t)
			if s_err != nil {
				if s.arena_supports_free {
					delete(tc, s.arena_alloc)
				}
				return TYPE_NONE, s_err
			}
			tc[i] = owned
		}
		texts_copy = tc
	}
	types_copy: []Type_Id
	if len(types) > 0 {
		tyc, err := _clone_type_slice(s.arena_alloc, types)
		if err != nil {
			if s.arena_supports_free && texts_copy != nil {
				delete(texts_copy, s.arena_alloc)
			}
			return TYPE_NONE, err
		}
		types_copy = tyc
	}

	payload_idx := u32(paged_pool_len(&s.template_literals))
	id := Type_Id(paged_pool_len(&s.headers))
	_, err := _store_pool_append(s, &s.template_literals, Template_Literal_Data{
		texts = texts_copy,
		types = types_copy,
	})
	if err != nil {
		if s.arena_supports_free {
			if texts_copy != nil {
				delete(texts_copy, s.arena_alloc)
			}
			if types_copy != nil {
				delete(types_copy, s.arena_alloc)
			}
		}
		return TYPE_NONE, err
	}
	_, h_err := _store_pool_append(s, &s.headers, Type_Header{
		flags       = {.Template_Literal},
		payload_idx = payload_idx,
		kind        = .Template_Literal,
	})
	if h_err != nil {
		return TYPE_NONE, h_err
	}
	if i_err := _intern_put(s, &s.template_lit_intern, h, id, s.pool_alloc); i_err != nil {
		return TYPE_NONE, i_err
	}
	return id, nil
}

@(require_results)
make_string_mapping_type :: proc(
	s: ^Type_Store,
	kind: String_Mapping_Kind,
	target: Type_Id,
) -> (Type_Id, mem.Allocator_Error) {
	h := _hash_u32_pair(u32(kind), u32(target))
	if len(s.string_mapping_intern.buckets) > 0 {
		buckets := raw_data(s.string_mapping_intern.buckets)
		mask := s.string_mapping_intern.mask
		slot := h & mask
		for {
			b := buckets[slot]
			if b.id == TYPE_NONE {
				break
			}
			if b.hash == h {
				sm := paged_pool_get(&s.string_mappings, int(paged_pool_get(&s.headers, int(b.id)).payload_idx))
				if sm.kind == kind && sm.target == target {
					return b.id, nil
				}
			}
			slot = (slot + 1) & mask
		}
	}

	payload_idx := u32(paged_pool_len(&s.string_mappings))
	id := Type_Id(paged_pool_len(&s.headers))
	_, err := _store_pool_append(s, &s.string_mappings, String_Mapping_Data{target = target, kind = kind})
	if err != nil {
		return TYPE_NONE, err
	}
	_, h_err := _store_pool_append(s, &s.headers, Type_Header{
		flags       = {.String_Mapping},
		payload_idx = payload_idx,
		kind        = .String_Mapping,
	})
	if h_err != nil {
		return TYPE_NONE, h_err
	}
	if i_err := _intern_put(s, &s.string_mapping_intern, h, id, s.pool_alloc); i_err != nil {
		return TYPE_NONE, i_err
	}
	return id, nil
}

@(require_results)
make_substitution_type :: proc(
	s: ^Type_Store,
	base_type, constraint: Type_Id,
	is_no_infer: bool = false,
) -> (Type_Id, mem.Allocator_Error) {
	h := _hash_u32_triple(u32(base_type), u32(constraint), u32(1 if is_no_infer else 0))
	if len(s.substitution_intern.buckets) > 0 {
		buckets := raw_data(s.substitution_intern.buckets)
		mask := s.substitution_intern.mask
		slot := h & mask
		for {
			b := buckets[slot]
			if b.id == TYPE_NONE {
				break
			}
			if b.hash == h {
				sub := paged_pool_get(&s.substitutions, int(paged_pool_get(&s.headers, int(b.id)).payload_idx))
				if sub.base_type == base_type && sub.constraint == constraint && sub.is_no_infer == is_no_infer {
					return b.id, nil
				}
			}
			slot = (slot + 1) & mask
		}
	}

	payload_idx := u32(paged_pool_len(&s.substitutions))
	id := Type_Id(paged_pool_len(&s.headers))
	_, err := _store_pool_append(s, &s.substitutions, Substitution_Data{
		base_type   = base_type,
		constraint  = constraint,
		is_no_infer = is_no_infer,
	})
	if err != nil {
		return TYPE_NONE, err
	}
	_, h_err := _store_pool_append(s, &s.headers, Type_Header{
		flags       = {.Substitution},
		payload_idx = payload_idx,
		kind        = .Substitution,
	})
	if h_err != nil {
		return TYPE_NONE, h_err
	}
	if i_err := _intern_put(s, &s.substitution_intern, h, id, s.pool_alloc); i_err != nil {
		return TYPE_NONE, i_err
	}
	return id, nil
}

// ============================================================================
// Canonical Union & Intersection Construction
// ============================================================================

@(require_results)
make_union2 :: proc(s: ^Type_Store, a, b: Type_Id) -> (Type_Id, mem.Allocator_Error) {
	pair := [2]Type_Id{a, b}
	return make_union(s, pair[:])
}

// Build a canonical, flattened, deduplicated, complexity-sorted, interned union type.
@(require_results)
make_union :: proc(s: ^Type_Store, types: []Type_Id) -> (Type_Id, mem.Allocator_Error) {
	if len(types) == 0 {
		return TYPE_NEVER, nil
	}
	if len(types) == 1 {
		return types[0], nil
	}

	// Fast direct-mapped front-cache for 2- and 3-element unions (`T | undefined`, `T | null`, literal pairs/triples).
	can_front_cache := false
	fc_a, fc_b, fc_c: Type_Id
	fc_slot: u32
	if len(types) == 2 {
		fc_a, fc_b = types[0], types[1]
		if fc_a == fc_b {
			return fc_a, nil
		}
		if fc_a != TYPE_NONE && fc_b != TYPE_NONE {
			if fc_a > fc_b {
				fc_a, fc_b = fc_b, fc_a
			}
			can_front_cache = true
			fc_slot = _hash_u32_pair(u32(fc_a), u32(fc_b)) & UNION_FRONT_CACHE_MASK
			if s.union_front_cache != nil {
				fe := s.union_front_cache[fc_slot]
				if fe.result != TYPE_NONE && fe.t2 == TYPE_NONE && fe.t0 == fc_a && fe.t1 == fc_b {
					return fe.result, nil
				}
			}
		}
	} else if len(types) == 3 {
		fc_a, fc_b, fc_c = types[0], types[1], types[2]
		if fc_a != TYPE_NONE && fc_b != TYPE_NONE && fc_c != TYPE_NONE {
			if fc_a > fc_b {
				fc_a, fc_b = fc_b, fc_a
			}
			if fc_b > fc_c {
				fc_b, fc_c = fc_c, fc_b
			}
			if fc_a > fc_b {
				fc_a, fc_b = fc_b, fc_a
			}
			can_front_cache = true
			fc_slot = _hash_u32_triple(u32(fc_a), u32(fc_b), u32(fc_c)) & UNION_FRONT_CACHE_MASK
			if s.union_front_cache != nil {
				fe := s.union_front_cache[fc_slot]
				if fe.result != TYPE_NONE && fe.t0 == fc_a && fe.t1 == fc_b && fe.t2 == fc_c {
					return fe.result, nil
				}
			}
		}
	}

	stack_buf: [dynamic; 32]Type_Id
	heap_buf: [dynamic]Type_Id
	use_heap := false
	defer if use_heap {
		delete(heap_buf)
	}

	has_error := false
	has_any := false
	any_id := TYPE_ANY
	has_unknown := false
	has_string := false
	has_number := false
	has_bigint := false
	has_boolean := false
	has_es_symbol := false
	has_true := false
	has_false := false
	exceeded := false

	// Flatten input (including nested unions) and record absorbing base types.
	for input_t in types {
		if err := _union_collect(
			s,
			input_t,
			&stack_buf,
			&heap_buf,
			&use_heap,
			&has_error,
			&has_any,
			&any_id,
			&has_unknown,
			&has_string,
			&has_number,
			&has_bigint,
			&has_boolean,
			&has_es_symbol,
			&has_true,
			&has_false,
			&exceeded,
		); err != nil {
			return TYPE_NONE, err
		}
		if exceeded {
			s.union_complexity_exceeded = true
			return TYPE_ERROR, nil
		}
	}

	result: Type_Id
	if has_error {
		result = TYPE_ERROR
	} else if has_any {
		result = any_id
	} else if has_unknown {
		result = TYPE_UNKNOWN
	} else {
		if has_true && has_false {
			has_boolean = true
		}

		if has_boolean {
			// Ensure TYPE_BOOLEAN is present if synthesized from true | false.
			if err := _buf_push(s.pool_alloc, &stack_buf, &heap_buf, &use_heap, TYPE_BOOLEAN); err != nil {
				return TYPE_NONE, err
			}
		}

		items := heap_buf[:] if use_heap else stack_buf[:]

		// Filter literals/subtypes absorbed by present base primitives.
		write_idx := 0
		for t in items {
			f := paged_pool_get(&s.headers, int(t)).flags
			if has_string && (f & Type_Flags{.String_Literal, .Template_Literal, .String_Mapping}) != {} {
				continue
			}
			if has_number && (.Number_Literal in f) {
				continue
			}
			if has_bigint && (.BigInt_Literal in f) {
				continue
			}
			if has_boolean && (.Boolean_Literal in f) {
				continue
			}
			if has_es_symbol && (.Unique_ES_Symbol in f) {
				continue
			}
			items[write_idx] = t
			write_idx += 1
		}
		items = items[:write_idx]

		if len(items) == 0 {
			result = TYPE_NEVER
		} else {
			_sort_types(s, items)

			// Deduplicate identical Type_Ids and collapse fresh + regular of the same literal.
			dedup_idx := 0
			for t in items {
				if dedup_idx > 0 {
					prev := items[dedup_idx - 1]
					if prev == t {
						continue
					}
					// If both regular and fresh of same literal exist, keep the regular one.
					prev_h := paged_pool_get(&s.headers, int(prev))
					if prev_h.kind == .Literal {
						cur_h := paged_pool_get(&s.headers, int(t))
						if cur_h.kind == .Literal &&
							((.Fresh_Literal in prev_h.object_flags) || (.Fresh_Literal in cur_h.object_flags)) &&
							get_regular_type(s, prev) == get_regular_type(s, t) {
							if .Fresh_Literal in prev_h.object_flags {
								items[dedup_idx - 1] = t
							}
							continue
						}
					}
				}
				items[dedup_idx] = t
				dedup_idx += 1
			}
			items = items[:dedup_idx]

			if len(items) == 1 {
				result = items[0]
			} else if use_heap && len(items) > MAX_UNION_CONSTITUENTS {
				s.union_complexity_exceeded = true
				return TYPE_ERROR, nil
			} else {
				interned, err := _intern_union_slice(s, items)
				if err != nil {
					return TYPE_NONE, err
				}
				result = interned
			}
		}
	}

	if can_front_cache && result != TYPE_NONE && result != TYPE_ERROR && !s.union_complexity_exceeded {
		if s.union_front_cache == nil {
			buf, fc_err := make([]Union_Front_Entry, UNION_FRONT_CACHE_SIZE, s.pool_alloc)
			if fc_err == nil {
				s.union_front_cache = buf
			}
		}
		if s.union_front_cache != nil {
			s.union_front_cache[fc_slot] = Union_Front_Entry{
				t0     = fc_a,
				t1     = fc_b,
				t2     = fc_c,
				result = result,
			}
		}
	}
	return result, nil
}

@(require_results)
make_intersection2 :: proc(s: ^Type_Store, a, b: Type_Id) -> (Type_Id, mem.Allocator_Error) {
	pair := [2]Type_Id{a, b}
	return make_intersection(s, pair[:])
}

// Build a canonical, order-preserving, flattened, reduced, interned intersection type.
@(require_results)
make_intersection :: proc(s: ^Type_Store, types: []Type_Id) -> (Type_Id, mem.Allocator_Error) {
	if len(types) == 0 {
		return TYPE_UNKNOWN, nil
	}
	if len(types) == 1 {
		return types[0], nil
	}

	// Fast direct-mapped front-cache for ordered 2-element intersections (`A & B`).
	// Preserves left-to-right order (never swaps `a, b`).
	can_front_cache := false
	fc_a, fc_b: Type_Id
	fc_slot: u32
	if len(types) == 2 {
		fc_a, fc_b = types[0], types[1]
		if fc_a != TYPE_NONE && fc_b != TYPE_NONE {
			if fc_a == fc_b {
				return fc_a, nil
			}
			can_front_cache = true
			fc_slot = _hash_u32_pair(u32(fc_a), u32(fc_b)) & UNION_FRONT_CACHE_MASK
			if s.intersection_front_cache != nil {
				fe := s.intersection_front_cache[fc_slot]
				if fe.result != TYPE_NONE && fe.t2 == TYPE_NONE && fe.t0 == fc_a && fe.t1 == fc_b {
					return fe.result, nil
				}
			}
		}
	}

	stack_buf: [dynamic; 32]Type_Id
	heap_buf: [dynamic]Type_Id
	use_heap := false
	defer if use_heap {
		delete(heap_buf)
	}

	has_never := false
	has_error := false
	has_any := false
	any_id := TYPE_ANY
	has_union := false
	has_unresolved_obj := false
	exceeded := false

	for input_t in types {
		if err := _intersection_collect(
			s,
			input_t,
			&stack_buf,
			&heap_buf,
			&use_heap,
			&has_never,
			&has_error,
			&has_any,
			&any_id,
			&has_union,
			&has_unresolved_obj,
			&exceeded,
		); err != nil {
			return TYPE_NONE, err
		}
		if exceeded {
			s.union_complexity_exceeded = true
			return TYPE_ERROR, nil
		}
		if has_never {
			break
		}
	}

	result: Type_Id
	if has_never {
		result = TYPE_NEVER
	} else if has_error {
		result = TYPE_ERROR
	} else if has_any {
		result = any_id
	} else {
		items := heap_buf[:] if use_heap else stack_buf[:]
		if len(items) == 0 {
			result = TYPE_UNKNOWN
		} else {
			// Preserve left-to-right order while deduplicating exact repeats.
			unique_len := 0
			if len(items) > 64 {
				seen, map_err := make(map[Type_Id]struct{}, len(items), s.pool_alloc)
				if map_err != nil {
					return TYPE_NONE, map_err
				}
				defer delete(seen)
				for i in 0 ..< len(items) {
					t := items[i]
					if t not_in seen {
						seen[t] = {}
						items[unique_len] = t
						unique_len += 1
					}
				}
			} else {
				for i in 0 ..< len(items) {
					t := items[i]
					dup := false
					for j in 0 ..< unique_len {
						if items[j] == t {
							dup = true
							break
						}
					}
					if !dup {
						items[unique_len] = t
						unique_len += 1
					}
				}
			}
			items = items[:unique_len]

			if len(items) == 1 {
				result = items[0]
			} else if has_union {
				// Distribute bounded intersections over union constituents: (A | B) & C => (A & C) | (B & C).
				// Also enforce TS2590 complexity cap when the cumulative union cross-product reaches MAX_UNION_CONSTITUENTS.
				product := u64(1)
				complexity_exceeded := false
				for t in items {
					th := paged_pool_get(&s.headers, int(t))
					if th.kind == .Union {
						u_members := paged_pool_get(&s.unions, int(th.payload_idx)).types
						u_len := u64(len(u_members))
						if u_len > 0 {
							if u_len >= u64(MAX_UNION_CONSTITUENTS) ||
							   product >= (u64(MAX_UNION_CONSTITUENTS) + u_len - 1) / u_len {
								complexity_exceeded = true
								break
							}
							product *= u_len
						}
						if can_front_cache && !has_unresolved_obj {
							for um in u_members {
								if _contains_unresolved_object(s, um, 0) {
									has_unresolved_obj = true
									break
								}
							}
						}
					}
				}
				if complexity_exceeded {
					s.union_complexity_exceeded = true
					return TYPE_ERROR, nil
				}
				if product <= u64(MAX_INTERSECTION_DISTRIBUTION) {
					dist, dist_err := _distribute_intersection_over_unions(s, items)
					if dist_err != nil {
						return TYPE_NONE, dist_err
					}
					result = dist
				} else {
					result = _finish_non_union_intersection(s, items)
					if result == TYPE_NONE {
						return TYPE_NONE, .Out_Of_Memory
					}
				}
			} else {
				res, fin_err := _finish_non_union_intersection_err(s, items)
				if fin_err != nil {
					return TYPE_NONE, fin_err
				}
				result = res
			}
		}
	}

	if can_front_cache && result != TYPE_NONE && result != TYPE_ERROR && !s.union_complexity_exceeded &&
		(!has_unresolved_obj || result == TYPE_NEVER) {
		if s.intersection_front_cache == nil {
			buf, fc_err := make([]Union_Front_Entry, UNION_FRONT_CACHE_SIZE, s.pool_alloc)
			if fc_err == nil {
				s.intersection_front_cache = buf
			}
		}
		if s.intersection_front_cache != nil {
			s.intersection_front_cache[fc_slot] = Union_Front_Entry{
				t0     = fc_a,
				t1     = fc_b,
				t2     = TYPE_NONE,
				result = result,
			}
		}
	}
	return result, nil
}

@(private = "file", require_results)
_contains_unresolved_object :: proc(s: ^Type_Store, id: Type_Id, depth: int) -> bool {
	if int(id) >= paged_pool_len(&s.headers) {
		return false
	}
	if depth >= 8 {
		return true
	}
	h := paged_pool_get(&s.headers, int(id))
	#partial switch h.kind {
	case .Object:
		return .Members_Resolved not_in h.object_flags
	case .Union:
		for m in paged_pool_get(&s.unions, int(h.payload_idx)).types {
			if _contains_unresolved_object(s, m, depth + 1) {
				return true
			}
		}
	case .Intersection:
		for m in paged_pool_get(&s.intersections, int(h.payload_idx)).types {
			if _contains_unresolved_object(s, m, depth + 1) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_finish_non_union_intersection :: proc(s: ^Type_Store, items: []Type_Id) -> Type_Id {
	res, err := _finish_non_union_intersection_err(s, items)
	if err != nil {
		return TYPE_NONE
	}
	return res
}

@(private = "file", require_results)
_finish_non_union_intersection_err :: proc(s: ^Type_Store, items_in: []Type_Id) -> (Type_Id, mem.Allocator_Error) {
	items := items_in
	// Check disjoint primitive/null/void/unit domains -> collapse to `never`.
	if _intersection_is_disjoint(s, items) {
		return TYPE_NEVER, nil
	}

	// Eliminate redundant supertypes (e.g., `string & "a" -> "a"`, `void & undefined -> undefined`).
	has_string_sub := false
	has_number_sub := false
	has_bigint_sub := false
	has_bool_sub := false
	has_sym_sub := false
	has_undefined := false
	for t in items {
		f := paged_pool_get(&s.headers, int(t)).flags
		if (f & Type_Flags{.String_Literal, .Template_Literal, .String_Mapping}) != {} {
			has_string_sub = true
		}
		if .Number_Literal in f {
			has_number_sub = true
		}
		if .BigInt_Literal in f {
			has_bigint_sub = true
		}
		if .Boolean_Literal in f {
			has_bool_sub = true
		}
		if .Unique_ES_Symbol in f {
			has_sym_sub = true
		}
		if .Undefined in f {
			has_undefined = true
		}
	}

	write_idx := 0
	for t in items {
		th := paged_pool_get(&s.headers, int(t))
		f := th.flags
		if has_string_sub && (.String in f) {
			continue
		}
		if has_number_sub && (.Number in f) {
			continue
		}
		if has_bigint_sub && (.BigInt in f) {
			continue
		}
		if has_bool_sub && (.Boolean in f) {
			continue
		}
		if has_sym_sub && (.ES_Symbol in f) {
			continue
		}
		if has_undefined && (.Void in f) {
			continue
		}
		// Collapse fresh literal if its regular counterpart is also present.
		if th.kind == .Literal && (.Fresh_Literal in th.object_flags) {
			reg := get_regular_type(s, t)
			has_reg := false
			for other in items {
				if other == reg {
					has_reg = true
					break
				}
			}
			if has_reg {
				continue
			}
		}
		items[write_idx] = t
		write_idx += 1
	}
	items = items[:write_idx]

	if len(items) == 0 {
		return TYPE_UNKNOWN, nil
	}
	if len(items) == 1 {
		return items[0], nil
	}

	return _intern_intersection_slice(s, items)
}

// ============================================================================
// Ordering & Type Query Helpers
// ============================================================================

// Deterministic total order on Type_Ids ordered by complexity-ascending Type_Flags,
// then Type_Kind, then literal payload, then Type_Id tie-breaker.
@(require_results)
compare_types :: proc "contextless" (s: ^Type_Store, a, b: Type_Id) -> int {
	if a == b {
		return 0
	}
	ha := paged_pool_get(&s.headers, int(a))^
	hb := paged_pool_get(&s.headers, int(b))^

	fa := transmute(u32)ha.flags
	fb := transmute(u32)hb.flags
	if fa != fb {
		return -1 if fa < fb else 1
	}

	if ha.kind != hb.kind {
		return -1 if ha.kind < hb.kind else 1
	}

	if ha.kind == .Literal {
		la := paged_pool_get(&s.literals, int(ha.payload_idx))^
		lb := paged_pool_get(&s.literals, int(hb.payload_idx))^
		if la.kind != lb.kind {
			return -1 if la.kind < lb.kind else 1
		}
		switch la.kind {
		case .String, .BigInt:
			if la.raw_text != lb.raw_text {
				return -1 if la.raw_text < lb.raw_text else 1
			}
		case .Number:
			a_nan := math.is_nan(la.num_val)
			b_nan := math.is_nan(lb.num_val)
			if a_nan != b_nan {
				return 1 if a_nan else -1
			}
			if !a_nan && la.num_val != lb.num_val {
				return -1 if la.num_val < lb.num_val else 1
			}
		case .Boolean:
			if la.bool_val != lb.bool_val {
				return -1 if !la.bool_val else 1
			}
		}
		if la.enum_symbol != lb.enum_symbol {
			return -1 if la.enum_symbol < lb.enum_symbol else 1
		}
		a_fresh := .Fresh_Literal in ha.object_flags
		b_fresh := .Fresh_Literal in hb.object_flags
		if a_fresh != b_fresh {
			return 1 if a_fresh else -1
		}
	}

	return -1 if a < b else 1
}

@(require_results)
is_unit_type :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id) -> bool {
	return (store_flags(s, id) & TYPE_FLAGS_UNIT) != {}
}

@(require_results)
is_falsy_type :: proc "contextless" (s: ^Type_Store, id: Type_Id) -> bool {
	h := store_header(s, id)
	if h == nil {
		return false
	}
	if (h.flags & Type_Flags{.Undefined, .Null, .Void, .Never}) != {} {
		return true
	}
	if h.kind == .Literal {
		lit := paged_pool_get(&s.literals, int(h.payload_idx))^
		switch lit.kind {
		case .Boolean:
			return !lit.bool_val
		case .String:
			return len(lit.raw_text) == 0
		case .Number:
			return lit.num_val == 0 || math.is_nan(lit.num_val)
		case .BigInt:
			return lit.raw_text == "0" || lit.raw_text == "-0"
		}
	}
	if h.kind == .Union {
		u := paged_pool_get(&s.unions, int(h.payload_idx))^
		if len(u.types) == 0 {
			return true
		}
		for member in u.types {
			if !is_falsy_type(s, member) {
				return false
			}
		}
		return true
	}
	return false
}

@(require_results)
is_nullable_type :: proc "contextless" (s: ^Type_Store, id: Type_Id) -> bool {
	h := store_header(s, id)
	if h == nil {
		return false
	}
	if (h.flags & TYPE_FLAGS_NULLABLE) != {} {
		return true
	}
	if h.kind == .Union {
		for member in paged_pool_get(&s.unions, int(h.payload_idx)).types {
			if (paged_pool_get(&s.headers, int(member)).flags & TYPE_FLAGS_NULLABLE) != {} {
				return true
			}
		}
	}
	return false
}

// Strip `null` and `undefined` from a type (matching TypeScript `NonNullable<T>`).
@(require_results)
get_non_nullable_type :: proc(s: ^Type_Store, id: Type_Id) -> (Type_Id, mem.Allocator_Error) {
	h := store_header(s, id)
	if h == nil {
		return id, nil
	}
	if (h.flags & TYPE_FLAGS_NULLABLE) != {} {
		return TYPE_NEVER, nil
	}
	if id == TYPE_UNKNOWN {
		return TYPE_EMPTY_OBJECT, nil
	}
	if h.kind == .Union {
		members := paged_pool_get(&s.unions, int(h.payload_idx)).types
		has_null := false
		for m in members {
			if (paged_pool_get(&s.headers, int(m)).flags & TYPE_FLAGS_NULLABLE) != {} {
				has_null = true
				break
			}
		}
		if !has_null {
			return id, nil
		}

		stack_buf: [dynamic; 32]Type_Id
		heap_buf: [dynamic]Type_Id
		use_heap := false
		defer if use_heap {
			delete(heap_buf)
		}
		for m in members {
			if (paged_pool_get(&s.headers, int(m)).flags & TYPE_FLAGS_NULLABLE) != {} {
				continue
			}
			if err := _buf_push(s.pool_alloc, &stack_buf, &heap_buf, &use_heap, m); err != nil {
				return TYPE_NONE, err
			}
		}
		filtered := heap_buf[:] if use_heap else stack_buf[:]
		return make_union(s, filtered)
	}
	return id, nil
}

// Widen any literal type to its base primitive (`"a" -> string`, `42 -> number`, `true -> boolean`, `1n -> bigint`).
@(require_results)
widen_literal_type :: proc "contextless" (s: ^Type_Store, id: Type_Id) -> Type_Id {
	f := store_flags(s, id)
	if .String_Literal in f {
		return TYPE_STRING
	}
	if .Number_Literal in f {
		return TYPE_NUMBER
	}
	if .BigInt_Literal in f {
		return TYPE_BIGINT
	}
	if .Boolean_Literal in f {
		return TYPE_BOOLEAN
	}
	return id
}

// Widen only `.Fresh_Literal` types to their base primitives; non-fresh literals remain unchanged.
@(require_results)
widen_fresh_literal_type :: proc "contextless" (s: ^Type_Store, id: Type_Id) -> Type_Id {
	if .Fresh_Literal in store_object_flags(s, id) {
		return widen_literal_type(s, id)
	}
	return id
}

// Return true iff `id` (or any constituent of a union/intersection) matches any flag in `mask`.
@(require_results)
type_contains_flag :: proc "contextless" (s: ^Type_Store, id: Type_Id, mask: Type_Flags) -> bool {
	h := store_header(s, id)
	if h == nil {
		return false
	}
	if (h.flags & mask) != {} {
		return true
	}
	#partial switch h.kind {
	case .Union:
		for m in paged_pool_get(&s.unions, int(h.payload_idx)).types {
			if type_contains_flag(s, m, mask) {
				return true
			}
		}
	case .Intersection:
		for m in paged_pool_get(&s.intersections, int(h.payload_idx)).types {
			if type_contains_flag(s, m, mask) {
				return true
			}
		}
	}
	return false
}

// ============================================================================
// Private Helpers
// ============================================================================

@(private = "package", require_results)
_clone_type_slice :: proc(alloc: mem.Allocator, src: []Type_Id) -> ([]Type_Id, mem.Allocator_Error) {
	n := len(src)
	if n == 0 {
		return nil, nil
	}
	dst, err := non_zero_make([]Type_Id, n, alloc)
	if err != nil {
		return nil, err
	}
	if n <= 4 {
		for i in 0 ..< n {
			dst[i] = src[i]
		}
	} else {
		copy(dst, src)
	}
	return dst, nil
}

@(private = "file", require_results)
_clone_string :: proc(s: ^Type_Store, src: string) -> (string, mem.Allocator_Error) {
	if len(src) == 0 {
		return "", nil
	}
	raw, err := non_zero_make([]u8, len(src), s.arena_alloc)
	if err != nil {
		return "", err
	}
	copy(raw, src)
	owned := string(raw)
	if s.arena_supports_free {
		_, a_err := append(&s.owned_strings, owned)
		if a_err != nil {
			delete(raw, s.arena_alloc)
			return "", a_err
		}
	}
	return owned, nil
}

@(private = "file", require_results)
_make_string_literal_internal :: proc(
	s: ^Type_Store,
	atom: str.Atom,
	raw_text: string,
	enum_symbol: binder.Symbol_Id,
	flags: Type_Flags,
) -> (Type_Id, mem.Allocator_Error) {
	h := _hash_u32_pair(u32(atom), u32(enum_symbol))
	if len(s.str_lit_intern.buckets) > 0 {
		buckets := raw_data(s.str_lit_intern.buckets)
		mask := s.str_lit_intern.mask
		slot := h & mask
		for {
			b := buckets[slot]
			if b.id == TYPE_NONE {
				break
			}
			if b.hash == h {
				lit := paged_pool_get(&s.literals, int(paged_pool_get(&s.headers, int(b.id)).payload_idx))
				if lit.str_atom == atom && lit.enum_symbol == enum_symbol {
					return b.id, nil
				}
			}
			slot = (slot + 1) & mask
		}
	}

	owned_text, text_err := _clone_string(s, raw_text)
	if text_err != nil {
		return TYPE_NONE, text_err
	}
	payload_idx := u32(paged_pool_len(&s.literals))
	id := Type_Id(paged_pool_len(&s.headers))
	_, l_err := _store_pool_append(s, &s.literals, Literal_Data{
		raw_text     = owned_text,
		str_atom     = atom,
		regular_type = id,
		enum_symbol  = enum_symbol,
		kind         = .String,
	})
	if l_err != nil {
		return TYPE_NONE, l_err
	}
	_, h_err := _store_pool_append(s, &s.headers, Type_Header{
		flags       = flags,
		payload_idx = payload_idx,
		symbol      = enum_symbol,
		kind        = .Literal,
	})
	if h_err != nil {
		return TYPE_NONE, h_err
	}
	if i_err := _intern_put(s, &s.str_lit_intern, h, id, s.pool_alloc); i_err != nil {
		return TYPE_NONE, i_err
	}
	return id, nil
}

@(private = "file", require_results)
_canonical_f64 :: #force_inline proc "contextless" (val: f64) -> (norm_val: f64, bits: u64) {
	if math.is_nan(val) {
		return transmute(f64)CANONICAL_NAN_BITS, CANONICAL_NAN_BITS
	}
	if val == 0 {
		// Normalize -0.0 to +0.0 per JS/TS number literal semantics.
		return 0.0, 0
	}
	return val, transmute(u64)val
}

@(private = "file", require_results)
_format_js_number :: proc(s: ^Type_Store, val: f64) -> (string, mem.Allocator_Error) {
	if math.is_nan(val) {
		return "NaN", nil
	}
	if math.is_inf(val, 1) {
		return "Infinity", nil
	}
	if math.is_inf(val, -1) {
		return "-Infinity", nil
	}
	if val == 0 {
		return "0", nil
	}
	buf: [64]u8
	formatted, _ := strconv.write_float(buf[:], val, 'g', -1, 64, {})
	return _clone_string(s, formatted)
}

@(private = "file", require_results)
_make_number_literal_internal :: proc(
	s: ^Type_Store,
	val: f64,
	enum_symbol: binder.Symbol_Id,
	flags: Type_Flags,
) -> (Type_Id, mem.Allocator_Error) {
	norm_val, bits := _canonical_f64(val)
	h := _hash_u32_triple(u32(bits), u32(bits >> 32), u32(enum_symbol))
	if len(s.num_lit_intern.buckets) > 0 {
		buckets := raw_data(s.num_lit_intern.buckets)
		mask := s.num_lit_intern.mask
		slot := h & mask
		for {
			b := buckets[slot]
			if b.id == TYPE_NONE {
				break
			}
			if b.hash == h {
				lit := paged_pool_get(&s.literals, int(paged_pool_get(&s.headers, int(b.id)).payload_idx))
				_, existing_bits := _canonical_f64(lit.num_val)
				if existing_bits == bits && lit.enum_symbol == enum_symbol {
					return b.id, nil
				}
			}
			slot = (slot + 1) & mask
		}
	}

	raw_text, text_err := _format_js_number(s, norm_val)
	if text_err != nil {
		return TYPE_NONE, text_err
	}
	payload_idx := u32(paged_pool_len(&s.literals))
	id := Type_Id(paged_pool_len(&s.headers))
	_, l_err := _store_pool_append(s, &s.literals, Literal_Data{
		raw_text     = raw_text,
		num_val      = norm_val,
		regular_type = id,
		enum_symbol  = enum_symbol,
		kind         = .Number,
	})
	if l_err != nil {
		return TYPE_NONE, l_err
	}
	_, h_err := _store_pool_append(s, &s.headers, Type_Header{
		flags       = flags,
		payload_idx = payload_idx,
		symbol      = enum_symbol,
		kind        = .Literal,
	})
	if h_err != nil {
		return TYPE_NONE, h_err
	}
	if i_err := _intern_put(s, &s.num_lit_intern, h, id, s.pool_alloc); i_err != nil {
		return TYPE_NONE, i_err
	}
	return id, nil
}

@(private = "file", require_results)
_buf_push :: proc(
	alloc: mem.Allocator,
	stack_buf: ^[dynamic; 32]Type_Id,
	heap_buf: ^[dynamic]Type_Id,
	use_heap: ^bool,
	t: Type_Id,
) -> mem.Allocator_Error {
	if !use_heap^ {
		if len(stack_buf^) < cap(stack_buf^) {
			append(stack_buf, t)
			return nil
		}
		hb, err := make([dynamic]Type_Id, len(stack_buf^), 64, alloc)
		if err != nil {
			return err
		}
		copy(hb[:], stack_buf[:])
		heap_buf^ = hb
		use_heap^ = true
	}
	_, err := append(heap_buf, t)
	return err
}

@(private = "file", require_results)
_union_collect :: proc(
	s: ^Type_Store,
	t: Type_Id,
	stack_buf: ^[dynamic; 32]Type_Id,
	heap_buf: ^[dynamic]Type_Id,
	use_heap: ^bool,
	has_error: ^bool,
	has_any: ^bool,
	any_id: ^Type_Id,
	has_unknown: ^bool,
	has_string: ^bool,
	has_number: ^bool,
	has_bigint: ^bool,
	has_boolean: ^bool,
	has_es_symbol: ^bool,
	has_true: ^bool,
	has_false: ^bool,
	exceeded: ^bool,
) -> mem.Allocator_Error {
	if exceeded^ || t == TYPE_NONE || int(t) >= paged_pool_len(&s.headers) {
		return nil
	}
	h := paged_pool_get(&s.headers, int(t))^
	if h.kind == .Union {
		for m in paged_pool_get(&s.unions, int(h.payload_idx)).types {
			if err := _union_collect(
				s,
				m,
				stack_buf,
				heap_buf,
				use_heap,
				has_error,
				has_any,
				any_id,
				has_unknown,
				has_string,
				has_number,
				has_bigint,
				has_boolean,
				has_es_symbol,
				has_true,
				has_false,
				exceeded,
			); err != nil {
				return err
			}
			if exceeded^ {
				return nil
			}
		}
		return nil
	}
	if .Never in h.flags {
		return nil
	}
	if .Error_Flag in h.flags {
		has_error^ = true
		return nil
	}
	if .Any in h.flags {
		if !has_any^ || t == TYPE_ANY {
			any_id^ = t
		}
		has_any^ = true
		return nil
	}
	if .Unknown in h.flags {
		has_unknown^ = true
		return nil
	}
	if .String in h.flags {
		has_string^ = true
	} else if .Number in h.flags {
		has_number^ = true
	} else if .BigInt in h.flags {
		has_bigint^ = true
	} else if .Boolean in h.flags {
		has_boolean^ = true
	} else if .ES_Symbol in h.flags {
		has_es_symbol^ = true
	} else if .Boolean_Literal in h.flags && h.kind == .Literal {
		if paged_pool_get(&s.literals, int(h.payload_idx)).bool_val {
			has_true^ = true
		} else {
			has_false^ = true
		}
	}
	if use_heap^ && len(heap_buf^) >= MAX_UNION_CONSTITUENTS {
		exceeded^ = true
		return nil
	}
	return _buf_push(s.pool_alloc, stack_buf, heap_buf, use_heap, t)
}

@(private = "file", require_results)
_intern_union_slice :: proc(s: ^Type_Store, items: []Type_Id) -> (Type_Id, mem.Allocator_Error) {
	h := _hash_type_slice(items)
	if len(s.union_intern.buckets) > 0 {
		buckets := raw_data(s.union_intern.buckets)
		mask := s.union_intern.mask
		slot := h & mask
		for {
			b := buckets[slot]
			if b.id == TYPE_NONE {
				break
			}
			if b.hash == h {
				u := paged_pool_get(&s.unions, int(paged_pool_get(&s.headers, int(b.id)).payload_idx))
				if _type_slices_eq(u.types, items) {
					return b.id, nil
				}
			}
			slot = (slot + 1) & mask
		}
	}

	types_copy, c_err := _clone_type_slice(s.arena_alloc, items)
	if c_err != nil {
		return TYPE_NONE, c_err
	}
	payload_idx := u32(paged_pool_len(&s.unions))
	id := Type_Id(paged_pool_len(&s.headers))
	_, u_err := _store_pool_append(s, &s.unions, Union_Data{
		types    = types_copy,
		key_prop = str.ATOM_NONE,
	})
	if u_err != nil {
		if s.arena_supports_free {
			delete(types_copy, s.arena_alloc)
		}
		return TYPE_NONE, u_err
	}
	_, h_err := _store_pool_append(s, &s.headers, Type_Header{
		flags       = {.Union},
		payload_idx = payload_idx,
		kind        = .Union,
	})
	if h_err != nil {
		return TYPE_NONE, h_err
	}
	if i_err := _intern_put(s, &s.union_intern, h, id, s.pool_alloc); i_err != nil {
		return TYPE_NONE, i_err
	}
	return id, nil
}

@(private = "file", require_results)
_intersection_collect :: proc(
	s: ^Type_Store,
	t: Type_Id,
	stack_buf: ^[dynamic; 32]Type_Id,
	heap_buf: ^[dynamic]Type_Id,
	use_heap: ^bool,
	has_never: ^bool,
	has_error: ^bool,
	has_any: ^bool,
	any_id: ^Type_Id,
	has_union: ^bool,
	has_unresolved_obj: ^bool,
	exceeded: ^bool,
) -> mem.Allocator_Error {
	if exceeded^ || t == TYPE_NONE || int(t) >= paged_pool_len(&s.headers) {
		return nil
	}
	h := paged_pool_get(&s.headers, int(t))^
	if h.kind == .Intersection {
		for m in paged_pool_get(&s.intersections, int(h.payload_idx)).types {
			if err := _intersection_collect(
				s,
				m,
				stack_buf,
				heap_buf,
				use_heap,
				has_never,
				has_error,
				has_any,
				any_id,
				has_union,
				has_unresolved_obj,
				exceeded,
			); err != nil {
				return err
			}
			if has_never^ || exceeded^ {
				return nil
			}
		}
		return nil
	}
	if .Never in h.flags {
		has_never^ = true
		return nil
	}
	if .Unknown in h.flags {
		return nil
	}
	if .Error_Flag in h.flags {
		has_error^ = true
		return nil
	}
	if .Any in h.flags {
		if !has_any^ || t == TYPE_ANY {
			any_id^ = t
		}
		has_any^ = true
		return nil
	}
	if h.kind == .Union {
		has_union^ = true
	} else if h.kind == .Object && (.Members_Resolved not_in h.object_flags) {
		has_unresolved_obj^ = true
	}
	if use_heap^ && len(heap_buf^) >= MAX_INTERSECTION_CONSTITUENTS {
		exceeded^ = true
		return nil
	}
	return _buf_push(s.pool_alloc, stack_buf, heap_buf, use_heap, t)
}

@(private = "file", require_results)
_distribute_intersection_over_unions :: proc(
	s: ^Type_Store,
	items: []Type_Id,
) -> (Type_Id, mem.Allocator_Error) {
	// Find first union constituent and expand recursively (bounded by caller).
	union_pos := -1
	for t, i in items {
		if paged_pool_get(&s.headers, int(t)).kind == .Union {
			union_pos = i
			break
		}
	}
	if union_pos < 0 {
		return make_intersection(s, items)
	}

	u_members := paged_pool_get(&s.unions, int(paged_pool_get(&s.headers, int(items[union_pos])).payload_idx)).types
	res_stack: [16]Type_Id = ---
	res_len := 0
	res_heap: [dynamic]Type_Id
	use_res_heap := len(u_members) > len(res_stack)
	if use_res_heap {
		r_err: mem.Allocator_Error
		res_heap, r_err = make([dynamic]Type_Id, 0, len(u_members), s.pool_alloc)
		if r_err != nil {
			return TYPE_NONE, r_err
		}
	}
	defer if use_res_heap {
		delete(res_heap)
	}

	work_stack: [16]Type_Id = ---
	work: []Type_Id
	work_heap := false
	if len(items) <= len(work_stack) {
		work = work_stack[:len(items)]
	} else {
		w_err: mem.Allocator_Error
		work, w_err = non_zero_make([]Type_Id, len(items), s.pool_alloc)
		if w_err != nil {
			return TYPE_NONE, w_err
		}
		work_heap = true
	}
	defer if work_heap {
		delete(work, s.pool_alloc)
	}
	copy(work, items)

	for m in u_members {
		work[union_pos] = m
		sub, err := make_intersection(s, work)
		if err != nil {
			return TYPE_NONE, err
		}
		if sub != TYPE_NEVER {
			if use_res_heap {
				_, a_err := append(&res_heap, sub)
				if a_err != nil {
					return TYPE_NONE, a_err
				}
			} else {
				res_stack[res_len] = sub
				res_len += 1
			}
		}
	}
	res_slice := res_heap[:] if use_res_heap else res_stack[:res_len]
	return make_union(s, res_slice)
}

@(private = "file")
_Prim_Domain :: enum u8 {
	None,
	String,
	Number,
	BigInt,
	Boolean,
	Symbol,
	Null,
	Undefined,
	Non_Primitive,
}

@(private = "file", require_results)
_prim_domain_of :: proc "contextless" (f: Type_Flags) -> _Prim_Domain {
	if (f & TYPE_FLAGS_STRING_LIKE) != {} {
		return .String
	}
	if (f & TYPE_FLAGS_NUMBER_LIKE) != {} {
		return .Number
	}
	if (f & TYPE_FLAGS_BIGINT_LIKE) != {} {
		return .BigInt
	}
	if (f & TYPE_FLAGS_BOOLEAN_LIKE) != {} {
		return .Boolean
	}
	if (f & TYPE_FLAGS_ES_SYMBOL_LIKE) != {} {
		return .Symbol
	}
	if .Null in f {
		return .Null
	}
	if .Undefined in f {
		return .Undefined
	}
	if .Non_Primitive in f {
		return .Non_Primitive
	}
	return .None
}

@(private = "file", require_results)
_intersection_is_disjoint :: proc "contextless" (s: ^Type_Store, items: []Type_Id) -> bool {
	seen_domain := _Prim_Domain.None
	has_void := false
	has_object := false
	resolved_obj_count := 0
	seen_unit := TYPE_NONE

	for t in items {
		h := paged_pool_get(&s.headers, int(t))
		f := h.flags
		if .Object in f {
			has_object = true
			if h.kind == .Object && (.Members_Resolved in h.object_flags) {
				resolved_obj_count += 1
			}
		}
		if .Void in f {
			has_void = true
		}
		dom := _prim_domain_of(f)
		if dom != .None {
			if seen_domain != .None && seen_domain != dom {
				return true
			}
			seen_domain = dom
		}
		if (f & TYPE_FLAGS_UNIT) != {} {
			reg := get_regular_type(s, t)
			if seen_unit != TYPE_NONE && seen_unit != reg {
				return true
			}
			seen_unit = reg
		}
	}

	// `null` / `undefined` cannot intersect with any object or `object`.
	// Note: `void & ObjectType` (e.g. `PropsWithChildren<void>`) must NOT collapse to `never`
	// (matching `tsgo` `checker.go:26200-26208` & `types.go:470,485,488`). `void & object`
	// is still caught below via `seen_domain == .Non_Primitive`.
	if (has_object || seen_domain == .Non_Primitive) &&
		(seen_domain == .Null || seen_domain == .Undefined) {
		return true
	}

	// `void` only intersects with `undefined` (among concrete primitive domains).
	if has_void && seen_domain != .None && seen_domain != .Undefined {
		return true
	}

	// TS 3.9+ discriminant reduction: two resolved object types with a common property
	// where at least one is required and their unit-type values are disjoint reduce to `never`.
	if resolved_obj_count >= 2 {
		n := len(items)
		for i in 0 ..< n {
			hi := paged_pool_get(&s.headers, int(items[i]))
			if hi.kind != .Object || (.Members_Resolved not_in hi.object_flags) {
				continue
			}
			oi := paged_pool_get(&s.objects, int(hi.payload_idx))
			if len(object_props(s, oi)) == 0 {
				continue
			}
			for j in i + 1 ..< n {
				hj := paged_pool_get(&s.headers, int(items[j]))
				if hj.kind != .Object || (.Members_Resolved not_in hj.object_flags) {
					continue
				}
				oj := paged_pool_get(&s.objects, int(hj.payload_idx))
				if len(object_props(s, oj)) == 0 {
					continue
				}
				if are_object_props_discriminant_disjoint(s, oi, oj) {
					return true
				}
			}
		}
	}

	return false
}

// Return true iff two object types share a property whose values cannot overlap
// via TS 3.9+ unit-type / discriminant conflict rules (e.g. `{ kind: 'a' } & { kind: 'b' }`).
// When `source_never_compatible` is true (directional type inference `a_obj -> b_obj`),
// a `never` property on `a_obj` (source) is compatible with every target property type
// (including type parameters like `{ bindings: B }`) and is NOT treated as a conflict.
@(require_results)
are_object_props_discriminant_disjoint :: proc "contextless" (
	s: ^Type_Store,
	a_obj, b_obj: ^Object_Type_Data,
	source_never_compatible: bool = false,
) -> bool {
	if s == nil || a_obj == nil || b_obj == nil {
		return false
	}
	a_props := object_props(s, a_obj)
	b_props := object_props(s, b_obj)
	if len(a_props) == 0 || len(b_props) == 0 {
		return false
	}
	// Iterate over the smaller property list for O(min(|A|, |B|)) lookup.
	small_props := a_props
	large := b_obj
	swapped := false
	if len(b_props) < len(a_props) {
		small_props = b_props
		large = a_obj
		swapped = true
	}
	for &p1 in small_props {
		p2, found := object_find_prop(s, large, p1.name)
		if !found {
			continue
		}
		if source_never_compatible {
			src_t := p2.type_id if swapped else p1.type_id
			if src_t == TYPE_NEVER ||
				(int(src_t) < paged_pool_len(&s.headers) && (.Never in paged_pool_get(&s.headers, int(src_t)).flags)) {
				continue
			}
		}
		if _are_discriminant_props_disjoint(s, p1, p2^) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_are_discriminant_props_disjoint :: proc "contextless" (
	s: ^Type_Store,
	p1, p2: Prop_Info,
) -> bool {
	opt1 := .Optional in p1.flags
	opt2 := .Optional in p2.flags
	// Both optional -> `{}` (property absent / undefined) inhabits the intersection.
	if opt1 && opt2 {
		return false
	}
	t1 := p1.type_id
	t2 := p2.type_id
	if t1 == t2 || t1 == TYPE_NONE || t2 == TYPE_NONE {
		return false
	}
	if int(t1) >= paged_pool_len(&s.headers) || int(t2) >= paged_pool_len(&s.headers) {
		return false
	}
	// TS 3.9+ only reduces object intersections when at least one side is a unit type
	// (or union exclusively of unit types), preserving e.g. `{ x: string } & { x: number }`.
	if _is_unit_or_unit_union(s, t1) {
		if !_unit_or_union_overlaps(s, t1, opt1, t2, opt2) {
			return true
		}
	} else if _is_unit_or_unit_union(s, t2) {
		if !_unit_or_union_overlaps(s, t2, opt2, t1, opt1) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_unit_or_unit_union :: proc "contextless" (s: ^Type_Store, id: Type_Id) -> bool {
	h := paged_pool_get(&s.headers, int(id))
	if (h.flags & (TYPE_FLAGS_UNIT | {.Boolean})) != {} {
		return true
	}
	if h.kind == .Union {
		u := paged_pool_get(&s.unions, int(h.payload_idx))
		if len(u.types) == 0 {
			return false
		}
		for m in u.types {
			if (paged_pool_get(&s.headers, int(m)).flags & (TYPE_FLAGS_UNIT | {.Boolean})) == {} {
				return false
			}
		}
		return true
	}
	return false
}

@(private = "file", require_results)
_unit_or_union_overlaps :: proc "contextless" (
	s: ^Type_Store,
	unit_side: Type_Id,
	unit_opt: bool,
	other: Type_Id,
	other_opt: bool,
) -> bool {
	if unit_opt && _single_unit_overlaps(s, TYPE_UNDEFINED, other, other_opt) {
		return true
	}
	h := paged_pool_get(&s.headers, int(unit_side))
	if .Boolean in h.flags {
		return _single_unit_overlaps(s, TYPE_TRUE, other, other_opt) ||
			_single_unit_overlaps(s, TYPE_FALSE, other, other_opt)
	}
	if h.kind == .Union {
		u := paged_pool_get(&s.unions, int(h.payload_idx))
		for m in u.types {
			mh := paged_pool_get(&s.headers, int(m))
			if .Boolean in mh.flags {
				if _single_unit_overlaps(s, TYPE_TRUE, other, other_opt) ||
					_single_unit_overlaps(s, TYPE_FALSE, other, other_opt) {
					return true
				}
			} else if _single_unit_overlaps(s, m, other, other_opt) {
				return true
			}
		}
		return false
	}
	if .Never in h.flags {
		return false
	}
	return _single_unit_overlaps(s, unit_side, other, other_opt)
}

@(private = "file", require_results)
_single_unit_overlaps :: proc "contextless" (
	s: ^Type_Store,
	unit_t: Type_Id,
	other: Type_Id,
	other_opt: bool,
) -> bool {
	uh := paged_pool_get(&s.headers, int(unit_t))
	uf := uh.flags
	if other_opt && (.Undefined in uf) {
		return true
	}
	oh := paged_pool_get(&s.headers, int(other))
	of := oh.flags
	if (of & (Type_Flags{.Any, .Unknown, .Error_Flag, .Template_Literal, .String_Mapping, .Intersection} | TYPE_FLAGS_INSTANTIABLE)) != {} {
		return true
	}
	if .Never in of {
		return false
	}
	if oh.kind == .Union {
		u := paged_pool_get(&s.unions, int(oh.payload_idx))
		for m in u.types {
			if _single_unit_overlaps(s, unit_t, m, false) {
				return true
			}
		}
		return false
	}
	if (of & TYPE_FLAGS_UNIT) != {} {
		if get_regular_type(s, unit_t) == get_regular_type(s, other) {
			return true
		}
		// Numeric literal vs numeric enum literal with same value overlap;
		// two distinct enum literals with different enum parents do NOT overlap.
		if uh.kind == .Literal && oh.kind == .Literal {
			ul := paged_pool_get(&s.literals, int(uh.payload_idx))
			ol := paged_pool_get(&s.literals, int(oh.payload_idx))
			if ul.kind == .Number && ol.kind == .Number && ul.num_val == ol.num_val {
				if (.Enum_Literal in uf) && (.Enum_Literal in of) {
					return ul.enum_parent == ol.enum_parent
				}
				return true
			}
		}
		return false
	}
	// Unit vs non-unit concrete type: match `_intersection_is_disjoint` rules.
	// `object` (`.Non_Primitive`) never overlaps primitive units, whereas `.Object`
	// (`{}` or branded object types) overlaps every non-nullish unit type.
	if .Non_Primitive in of {
		return false
	}
	if .Object in of {
		return (.Null not_in uf) && (.Undefined not_in uf)
	}
	if .Void in of {
		return .Undefined in uf
	}
	return _prim_domain_of(uf) == _prim_domain_of(of)
}

@(private = "file", require_results)
_intern_intersection_slice :: proc(s: ^Type_Store, items: []Type_Id) -> (Type_Id, mem.Allocator_Error) {
	h := _hash_type_slice(items)
	if len(s.intersection_intern.buckets) > 0 {
		buckets := raw_data(s.intersection_intern.buckets)
		mask := s.intersection_intern.mask
		slot := h & mask
		for {
			b := buckets[slot]
			if b.id == TYPE_NONE {
				break
			}
			if b.hash == h {
				inter := paged_pool_get(&s.intersections, int(paged_pool_get(&s.headers, int(b.id)).payload_idx))
				if _type_slices_eq(inter.types, items) {
					return b.id, nil
				}
			}
			slot = (slot + 1) & mask
		}
	}

	types_copy, c_err := _clone_type_slice(s.arena_alloc, items)
	if c_err != nil {
		return TYPE_NONE, c_err
	}
	payload_idx := u32(paged_pool_len(&s.intersections))
	id := Type_Id(paged_pool_len(&s.headers))
	_, i_err := _store_pool_append(s, &s.intersections, Intersection_Data{types = types_copy})
	if i_err != nil {
		if s.arena_supports_free {
			delete(types_copy, s.arena_alloc)
		}
		return TYPE_NONE, i_err
	}
	_, h_err := _store_pool_append(s, &s.headers, Type_Header{
		flags       = {.Intersection},
		payload_idx = payload_idx,
		kind        = .Intersection,
	})
	if h_err != nil {
		return TYPE_NONE, h_err
	}
	if put_err := _intern_put(s, &s.intersection_intern, h, id, s.pool_alloc); put_err != nil {
		return TYPE_NONE, put_err
	}
	return id, nil
}

// Precomputed monotone 64-bit sort key paired with Type_Id so `_sort_types` fetches
// headers once in O(N) instead of twice per comparison in O(N log N).
// Key layout:
//   bits 32..63 (32b): transmute(u32)h.flags
//   bits 26..31 (6b) : u8(h.kind)
//   bits 24..25 (2b) : u8(lit.kind) (0 for non-literals)
//   bits  0..23 (24b): 3-byte big-endian raw_text prefix for String/BigInt literals,
//                      bool_val (0/1) for Boolean literals, 0 otherwise.
@(private = "file")
_Type_Sort_Key :: struct {
	key: u64,
	id:  Type_Id,
}
#assert(len(Type_Kind) <= 64)
#assert(len(Literal_Kind) <= 4)

@(private = "file", require_results)
_compute_sort_key :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_Id) -> u64 {
	h := paged_pool_get(&s.headers, int(id))
	key := (u64(transmute(u32)h.flags) << 32) | (u64(h.kind) << 26)
	if h.kind == .Literal {
		lit := paged_pool_get(&s.literals, int(h.payload_idx))
		key |= u64(lit.kind) << 24
		switch lit.kind {
		case .String, .BigInt:
			raw := lit.raw_text
			n := len(raw)
			if n >= 3 {
				key |= (u64(raw[0]) << 16) | (u64(raw[1]) << 8) | u64(raw[2])
			} else if n == 2 {
				key |= (u64(raw[0]) << 16) | (u64(raw[1]) << 8)
			} else if n == 1 {
				key |= u64(raw[0]) << 16
			}
		case .Boolean:
			if lit.bool_val {
				key |= 1
			}
		case .Number:
			// Leave low 24 bits 0 so NaN / float ties use full `compare_types`.
		}
	}
	return key
}

@(private = "file", require_results)
_compare_sort_key :: #force_inline proc "contextless" (s: ^Type_Store, a, b: _Type_Sort_Key) -> int {
	if a.key != b.key {
		return -1 if a.key < b.key else 1
	}
	if a.id == b.id {
		return 0
	}
	if ((a.key >> 26) & 0x3F) == u64(Type_Kind.Literal) {
		return compare_types(s, a.id, b.id)
	}
	return -1 if a.id < b.id else 1
}

// In-place zero-allocation deterministic sort using compare_types.
// For `n >= 4` (`<= 256` stack fast-paths), precomputes monotone `(sort_key, Type_Id)` pairs
// in O(N) so comparisons avoid repeated Paged_Pool header loads.
@(private = "package")
_sort_types :: proc "contextless" (s: ^Type_Store, items: []Type_Id) {
	n := len(items)
	if n <= 1 {
		return
	}
	if n < 4 {
		_insertion_sort_types(s, items)
		return
	}
	if n <= 64 {
		_sort_types_keyed_64(s, items)
		return
	}
	if n <= 256 {
		_sort_types_keyed_256(s, items)
		return
	}
	_quicksort_types(s, items)
}

@(private = "file")
_sort_types_keyed_64 :: proc "contextless" (s: ^Type_Store, items: []Type_Id) {
	n := len(items)
	buf: [64]_Type_Sort_Key = ---
	keys := buf[:n]
	for id, i in items {
		keys[i] = _Type_Sort_Key{key = _compute_sort_key(s, id), id = id}
	}
	if n <= 24 {
		_insertion_sort_keys(s, keys)
	} else {
		_quicksort_keys(s, keys)
	}
	for k, i in keys {
		items[i] = k.id
	}
}

@(private = "file")
_sort_types_keyed_256 :: proc "contextless" (s: ^Type_Store, items: []Type_Id) {
	n := len(items)
	buf: [256]_Type_Sort_Key = ---
	keys := buf[:n]
	for id, i in items {
		keys[i] = _Type_Sort_Key{key = _compute_sort_key(s, id), id = id}
	}
	_quicksort_keys(s, keys)
	for k, i in keys {
		items[i] = k.id
	}
}

@(private = "file")
_insertion_sort_keys :: proc "contextless" (s: ^Type_Store, keys: []_Type_Sort_Key) {
	for i in 1 ..< len(keys) {
		cur := keys[i]
		j := i - 1
		for j >= 0 && _compare_sort_key(s, keys[j], cur) > 0 {
			keys[j + 1] = keys[j]
			j -= 1
		}
		keys[j + 1] = cur
	}
}

@(private = "file")
_quicksort_keys :: proc "contextless" (s: ^Type_Store, keys: []_Type_Sort_Key) {
	n := len(keys)
	if n <= 24 {
		_insertion_sort_keys(s, keys)
		return
	}
	mid := n / 2
	if _compare_sort_key(s, keys[mid], keys[0]) < 0 {
		keys[0], keys[mid] = keys[mid], keys[0]
	}
	if _compare_sort_key(s, keys[n - 1], keys[0]) < 0 {
		keys[0], keys[n - 1] = keys[n - 1], keys[0]
	}
	if _compare_sort_key(s, keys[n - 1], keys[mid]) < 0 {
		keys[mid], keys[n - 1] = keys[n - 1], keys[mid]
	}
	pivot := keys[mid]
	i, j := 0, n - 1
	for {
		for _compare_sort_key(s, keys[i], pivot) < 0 {
			i += 1
		}
		for _compare_sort_key(s, keys[j], pivot) > 0 {
			j -= 1
		}
		if i >= j {
			break
		}
		keys[i], keys[j] = keys[j], keys[i]
		i += 1
		j -= 1
	}
	_quicksort_keys(s, keys[:j + 1])
	_quicksort_keys(s, keys[j + 1:])
}

@(private = "package")
_insertion_sort_types :: proc "contextless" (s: ^Type_Store, items: []Type_Id) {
	for i in 1 ..< len(items) {
		key := items[i]
		j := i - 1
		for j >= 0 && compare_types(s, items[j], key) > 0 {
			items[j + 1] = items[j]
			j -= 1
		}
		items[j + 1] = key
	}
}

@(private = "file")
_quicksort_types :: proc "contextless" (s: ^Type_Store, items: []Type_Id) {
	n := len(items)
	if n <= 24 {
		_insertion_sort_types(s, items)
		return
	}
	// Median-of-three pivot selection.
	mid := n / 2
	if compare_types(s, items[mid], items[0]) < 0 {
		items[0], items[mid] = items[mid], items[0]
	}
	if compare_types(s, items[n - 1], items[0]) < 0 {
		items[0], items[n - 1] = items[n - 1], items[0]
	}
	if compare_types(s, items[n - 1], items[mid]) < 0 {
		items[mid], items[n - 1] = items[n - 1], items[mid]
	}
	pivot := items[mid]
	i, j := 0, n - 1
	for {
		for compare_types(s, items[i], pivot) < 0 {
			i += 1
		}
		for compare_types(s, items[j], pivot) > 0 {
			j -= 1
		}
		if i >= j {
			break
		}
		items[i], items[j] = items[j], items[i]
		i += 1
		j -= 1
	}
	_quicksort_types(s, items[:j + 1])
	_quicksort_types(s, items[j + 1:])
}

// ============================================================================
// Intern Table & Hash Primitives (Zero Type_Info)
// ============================================================================

@(private = "file")
_intern_destroy :: proc(tbl: ^Intern_Table, alloc: mem.Allocator) {
	if tbl.buckets != nil {
		delete(tbl.buckets, alloc)
	}
	tbl^ = {}
}

@(private = "file", require_results)
_intern_put :: proc(
	s: ^Type_Store,
	tbl: ^Intern_Table,
	h: u32,
	id: Type_Id,
	alloc: mem.Allocator,
) -> mem.Allocator_Error {
	if len(tbl.buckets) == 0 {
		if err := _intern_grow(s, tbl, INTERN_INIT_CAP, alloc); err != nil {
			return err
		}
	} else if (u64(tbl.count) + 1) * 10 > u64(len(tbl.buckets)) * 7 {
		new_cap := u32(len(tbl.buckets)) << 1
		if new_cap == 0 || new_cap > INTERN_MAX_CAP {
			return .Out_Of_Memory
		}
		if err := _intern_grow(s, tbl, new_cap, alloc); err != nil {
			return err
		}
	}

	buckets := raw_data(tbl.buckets)
	mask := tbl.mask
	slot := h & mask
	for buckets[slot].id != TYPE_NONE {
		slot = (slot + 1) & mask
	}
	buckets[slot] = Intern_Bucket{hash = h, id = id}
	tbl.count += 1
	return nil
}

@(private = "file", require_results)
_intern_grow :: proc(
	s: ^Type_Store,
	tbl: ^Intern_Table,
	new_cap: u32,
	alloc: mem.Allocator,
) -> mem.Allocator_Error {
	if b_err := _store_check_budget_cold(s, uint(new_cap) * size_of(Intern_Bucket)); b_err != nil {
		return b_err
	}
	new_buckets, err := make([]Intern_Bucket, int(new_cap), alloc)
	if err != nil {
		return err
	}
	new_mask := new_cap - 1
	nb := raw_data(new_buckets)
	for b in tbl.buckets {
		if b.id == TYPE_NONE {
			continue
		}
		slot := b.hash & new_mask
		for nb[slot].id != TYPE_NONE {
			slot = (slot + 1) & new_mask
		}
		nb[slot] = b
	}
	if tbl.buckets != nil {
		delete(tbl.buckets, alloc)
	}
	tbl.buckets = new_buckets
	tbl.mask = new_mask
	return nil
}

// ============================================================================
// Interned Immutable Type_List Pool (`Type_List_Id` <-> `[]Type_Id`)
// ============================================================================

@(require_results)
store_type_list :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_List_Id) -> []Type_Id {
	if s == nil || id == TYPE_LIST_NONE {
		return nil
	}
	raw := u32(id)
	if (raw & TYPE_LIST_INLINE_BIT) != 0 {
		t0 := raw & TYPE_LIST_INLINE_MASK
		slab_idx := int(t0 >> SINGLETON_SLAB_SHIFT)
		if slab_idx >= len(s.type_lists.singleton_slabs) {
			return nil
		}
		slab := s.type_lists.singleton_slabs[slab_idx]
		if slab == nil {
			return nil
		}
		off := int(t0 & SINGLETON_SLAB_MASK)
		return slab[off : off + 1]
	}
	if int(raw) >= len(s.type_lists.meta) {
		return nil
	}
	return s.type_lists.meta[raw]
}

@(require_results)
store_type_list_len :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_List_Id) -> int {
	if s == nil || id == TYPE_LIST_NONE {
		return 0
	}
	raw := u32(id)
	if (raw & TYPE_LIST_INLINE_BIT) != 0 {
		return 1
	}
	if int(raw) >= len(s.type_lists.meta) {
		return 0
	}
	return len(s.type_lists.meta[raw])
}

@(require_results)
store_type_list_at :: #force_inline proc "contextless" (s: ^Type_Store, id: Type_List_Id, idx: int) -> Type_Id {
	if s == nil || id == TYPE_LIST_NONE || idx < 0 {
		return TYPE_NONE
	}
	raw := u32(id)
	if (raw & TYPE_LIST_INLINE_BIT) != 0 {
		return Type_Id(raw & TYPE_LIST_INLINE_MASK) if idx == 0 else TYPE_NONE
	}
	if int(raw) >= len(s.type_lists.meta) {
		return TYPE_NONE
	}
	sl := s.type_lists.meta[raw]
	return sl[idx] if idx < len(sl) else TYPE_NONE
}

@(require_results)
intern_type_list :: proc(s: ^Type_Store, items: []Type_Id) -> (Type_List_Id, mem.Allocator_Error) {
	n := len(items)
	if n == 0 {
		return TYPE_LIST_NONE, nil
	}
	pool := &s.type_lists

	// Inline 1-element fast path (`bit 31` tag, pointer-stable 1024-entry identity slab,
	// zero hashing, zero table probing).
	if n == 1 {
		t0 := u32(items[0])
		if t0 < TYPE_LIST_INLINE_BIT {
			slab_idx := int(t0 >> SINGLETON_SLAB_SHIFT)
			if slab_idx >= len(pool.singleton_slabs) || pool.singleton_slabs[slab_idx] == nil {
				if err := _type_list_ensure_singleton_slab(s, pool, slab_idx); err != nil {
					return TYPE_LIST_NONE, err
				}
			}
			return Type_List_Id(TYPE_LIST_INLINE_BIT | t0), nil
		}
	}

	// Fast path for len <= 3 (packed 16-byte inline key, zero slab indirection on hit).
	if n <= 3 {
		t0 := items[0]
		t1 := items[1] if n >= 2 else TYPE_NONE
		t2 := items[2] if n >= 3 else TYPE_NONE
		h := _hash_short_type_list(u32(n), t0, t1, t2)
		if len(pool.short_table) > 0 {
			entries := raw_data(pool.short_table)
			mask := pool.short_mask
			slot := h & mask
			for {
				e := entries[slot]
				if e.packed_len_id == 0 {
					break
				}
				if (e.packed_len_id >> 30) == u32(n) && e.t0 == t0 && e.t1 == t1 && e.t2 == t2 {
					return Type_List_Id(e.packed_len_id & 0x3FFF_FFFF), nil
				}
				slot = (slot + 1) & mask
			}
		}

		id, a_err := _type_list_append_slab(s, pool, items)
		if a_err != nil {
			return TYPE_LIST_NONE, a_err
		}
		if p_err := _type_list_short_put(s, pool, h, u32(n), t0, t1, t2, id, s.pool_alloc); p_err != nil {
			return TYPE_LIST_NONE, p_err
		}
		return id, nil
	}

	// Long path for len >= 4 (8-byte hash bucket + pointer-stable arena slab comparison).
	h := _hash_type_slice(items)
	if len(pool.long_table) > 0 {
		buckets := raw_data(pool.long_table)
		mask := pool.long_mask
		slot := h & mask
		for {
			b := buckets[slot]
			if b.id == TYPE_LIST_NONE {
				break
			}
			if b.hash == h {
				existing := store_type_list(s, b.id)
				if _type_slices_eq(existing, items) {
					return b.id, nil
				}
			}
			slot = (slot + 1) & mask
		}
	}

	id, a_err := _type_list_append_slab(s, pool, items)
	if a_err != nil {
		return TYPE_LIST_NONE, a_err
	}
	if p_err := _type_list_long_put(s, pool, h, id, s.pool_alloc); p_err != nil {
		return TYPE_LIST_NONE, p_err
	}
	return id, nil
}

@(private = "file", require_results)
_type_list_ensure_singleton_slab :: proc(
	s: ^Type_Store,
	pool: ^Type_List_Pool,
	slab_idx: int,
) -> mem.Allocator_Error {
	if pool.singleton_slabs.allocator.procedure == nil {
		arr, err := make([dynamic][]Type_Id, 0, max(4, slab_idx + 1), s.pool_alloc)
		if err != nil {
			return err
		}
		pool.singleton_slabs = arr
	}
	if slab_idx >= len(pool.singleton_slabs) {
		if err := resize(&pool.singleton_slabs, slab_idx + 1); err != nil {
			return err
		}
	}
	if pool.singleton_slabs[slab_idx] != nil {
		return nil
	}
	slab, sl_err := non_zero_make([]Type_Id, SINGLETON_SLAB_LEN, s.arena_alloc)
	if sl_err != nil {
		return sl_err
	}
	base := u32(slab_idx) << SINGLETON_SLAB_SHIFT
	for i in 0 ..< SINGLETON_SLAB_LEN {
		slab[i] = Type_Id(base + u32(i))
	}
	pool.singleton_slabs[slab_idx] = slab
	return nil
}

@(private = "file")
_type_list_pool_destroy :: proc(pool: ^Type_List_Pool, pool_alloc: mem.Allocator) {
	if pool == nil {
		return
	}
	if pool.slabs.allocator.procedure != nil {
		delete(pool.slabs)
	}
	if pool.singleton_slabs.allocator.procedure != nil {
		delete(pool.singleton_slabs)
	}
	if pool.meta.allocator.procedure != nil {
		delete(pool.meta)
	}
	if pool.short_table != nil {
		delete(pool.short_table, pool_alloc)
	}
	if pool.long_table != nil {
		delete(pool.long_table, pool_alloc)
	}
	pool^ = {}
}

@(private = "file", require_results)
_hash_short_type_list :: #force_inline proc "contextless" (n: u32, t0, t1, t2: Type_Id) -> u32 {
	h := _hash_u32_triple(u32(t0), u32(t1), u32(t2))
	return _hash_u32(h ~ (n * FIB_HASH_32))
}

@(private = "file", require_results)
_type_list_append_slab :: proc(
	s: ^Type_Store,
	pool: ^Type_List_Pool,
	items: []Type_Id,
) -> (Type_List_Id, mem.Allocator_Error) {
	if len(pool.meta) == 0 {
		m_arr, m_err := make([dynamic][]Type_Id, 1, 32, s.pool_alloc)
		if m_err != nil {
			return TYPE_LIST_NONE, m_err
		}
		pool.meta = m_arr
		sl_arr, sl_err := make([dynamic][]Type_Id, 0, 4, s.pool_alloc)
		if sl_err != nil {
			return TYPE_LIST_NONE, sl_err
		}
		pool.slabs = sl_arr
	}

	n := len(items)
	dst: []Type_Id
	if pool.cur_slab != nil && pool.cur_slab_len + n <= len(pool.cur_slab) {
		dst = pool.cur_slab[pool.cur_slab_len : pool.cur_slab_len + n]
		pool.cur_slab_len += n
	} else {
		slab_cap := max(TYPE_LIST_SLAB_CAP, n)
		new_slab, sl_err := non_zero_make([]Type_Id, slab_cap, s.arena_alloc)
		if sl_err != nil {
			return TYPE_LIST_NONE, sl_err
		}
		if _, app_err := append(&pool.slabs, new_slab); app_err != nil {
			if s.arena_supports_free {
				delete(new_slab, s.arena_alloc)
			}
			return TYPE_LIST_NONE, app_err
		}
		dst = new_slab[:n]
		if n < slab_cap {
			pool.cur_slab = new_slab
			pool.cur_slab_len = n
		}
	}

	if n <= 4 {
		for i in 0 ..< n {
			dst[i] = items[i]
		}
	} else {
		copy(dst, items)
	}

	id := Type_List_Id(len(pool.meta))
	if _, m_err := append(&pool.meta, dst); m_err != nil {
		return TYPE_LIST_NONE, m_err
	}
	return id, nil
}

@(private = "file", require_results)
_type_list_short_put :: proc(
	s: ^Type_Store,
	pool: ^Type_List_Pool,
	h: u32,
	n: u32,
	t0, t1, t2: Type_Id,
	id: Type_List_Id,
	alloc: mem.Allocator,
) -> mem.Allocator_Error {
	if len(pool.short_table) == 0 {
		if err := _type_list_short_grow(s, pool, TYPE_LIST_INIT_CAP, alloc); err != nil {
			return err
		}
	} else if (u64(pool.short_count) + 1) * 10 > u64(len(pool.short_table)) * 7 {
		new_cap := u32(len(pool.short_table)) << 1
		if new_cap == 0 || new_cap > INTERN_MAX_CAP {
			return .Out_Of_Memory
		}
		if err := _type_list_short_grow(s, pool, new_cap, alloc); err != nil {
			return err
		}
	}
	entries := raw_data(pool.short_table)
	mask := pool.short_mask
	slot := h & mask
	for entries[slot].packed_len_id != 0 {
		slot = (slot + 1) & mask
	}
	entries[slot] = Type_List_Short_Entry{
		t0            = t0,
		t1            = t1,
		t2            = t2,
		packed_len_id = (n << 30) | (u32(id) & 0x3FFF_FFFF),
	}
	pool.short_count += 1
	return nil
}

@(private = "file", require_results)
_type_list_short_grow :: proc(
	s: ^Type_Store,
	pool: ^Type_List_Pool,
	new_cap: u32,
	alloc: mem.Allocator,
) -> mem.Allocator_Error {
	if b_err := _store_check_budget_cold(s, uint(new_cap) * size_of(Type_List_Short_Entry)); b_err != nil {
		return b_err
	}
	new_entries, err := make([]Type_List_Short_Entry, int(new_cap), alloc)
	if err != nil {
		return err
	}
	new_mask := new_cap - 1
	ne := raw_data(new_entries)
	for e in pool.short_table {
		if e.packed_len_id == 0 {
			continue
		}
		n := e.packed_len_id >> 30
		slot := _hash_short_type_list(n, e.t0, e.t1, e.t2) & new_mask
		for ne[slot].packed_len_id != 0 {
			slot = (slot + 1) & new_mask
		}
		ne[slot] = e
	}
	if pool.short_table != nil {
		delete(pool.short_table, alloc)
	}
	pool.short_table = new_entries
	pool.short_mask = new_mask
	return nil
}

@(private = "file", require_results)
_type_list_long_put :: proc(
	s: ^Type_Store,
	pool: ^Type_List_Pool,
	h: u32,
	id: Type_List_Id,
	alloc: mem.Allocator,
) -> mem.Allocator_Error {
	if len(pool.long_table) == 0 {
		if err := _type_list_long_grow(s, pool, TYPE_LIST_INIT_CAP, alloc); err != nil {
			return err
		}
	} else if (u64(pool.long_count) + 1) * 10 > u64(len(pool.long_table)) * 7 {
		new_cap := u32(len(pool.long_table)) << 1
		if new_cap == 0 || new_cap > INTERN_MAX_CAP {
			return .Out_Of_Memory
		}
		if err := _type_list_long_grow(s, pool, new_cap, alloc); err != nil {
			return err
		}
	}
	buckets := raw_data(pool.long_table)
	mask := pool.long_mask
	slot := h & mask
	for buckets[slot].id != TYPE_LIST_NONE {
		slot = (slot + 1) & mask
	}
	buckets[slot] = Type_List_Long_Bucket{hash = h, id = id}
	pool.long_count += 1
	return nil
}

@(private = "file", require_results)
_type_list_long_grow :: proc(
	s: ^Type_Store,
	pool: ^Type_List_Pool,
	new_cap: u32,
	alloc: mem.Allocator,
) -> mem.Allocator_Error {
	if b_err := _store_check_budget_cold(s, uint(new_cap) * size_of(Type_List_Long_Bucket)); b_err != nil {
		return b_err
	}
	new_buckets, err := make([]Type_List_Long_Bucket, int(new_cap), alloc)
	if err != nil {
		return err
	}
	new_mask := new_cap - 1
	nb := raw_data(new_buckets)
	for b in pool.long_table {
		if b.id == TYPE_LIST_NONE {
			continue
		}
		slot := b.hash & new_mask
		for nb[slot].id != TYPE_LIST_NONE {
			slot = (slot + 1) & new_mask
		}
		nb[slot] = b
	}
	if pool.long_table != nil {
		delete(pool.long_table, alloc)
	}
	pool.long_table = new_buckets
	pool.long_mask = new_mask
	return nil
}

// ============================================================================
// 4-Byte Keyless Open-Addressed Type_Reference Intern Table
// ============================================================================

@(private = "file", require_results)
_ref_inst_put :: proc(s: ^Type_Store, h: u32, id: Type_Id) -> mem.Allocator_Error {
	tbl := &s.ref_inst_cache
	if len(tbl.buckets) == 0 {
		if err := _ref_inst_grow(s, INTERN_INIT_CAP); err != nil {
			return err
		}
	} else if (u64(tbl.count) + 1) * 10 > u64(len(tbl.buckets)) * 7 {
		new_cap := u32(len(tbl.buckets)) << 1
		if new_cap == 0 || new_cap > INTERN_MAX_CAP {
			return .Out_Of_Memory
		}
		if err := _ref_inst_grow(s, new_cap); err != nil {
			return err
		}
	}
	buckets := raw_data(tbl.buckets)
	mask := tbl.mask
	slot := h & mask
	for buckets[slot] != TYPE_NONE {
		slot = (slot + 1) & mask
	}
	buckets[slot] = id
	tbl.count += 1
	return nil
}

@(private = "file", require_results)
_ref_inst_grow :: proc(s: ^Type_Store, new_cap: u32) -> mem.Allocator_Error {
	if b_err := _store_check_budget_cold(s, uint(new_cap) * size_of(Type_Id)); b_err != nil {
		return b_err
	}
	tbl := &s.ref_inst_cache
	new_buckets, err := make([]Type_Id, int(new_cap), s.pool_alloc)
	if err != nil {
		return err
	}
	new_mask := new_cap - 1
	nb := raw_data(new_buckets)
	for bid in tbl.buckets {
		if bid == TYPE_NONE {
			continue
		}
		obj := paged_pool_get(&s.objects, int(paged_pool_get(&s.headers, int(bid)).payload_idx))
		slot := _hash_u32_pair(u32(obj.target), u32(obj.type_args)) & new_mask
		for nb[slot] != TYPE_NONE {
			slot = (slot + 1) & new_mask
		}
		nb[slot] = bid
	}
	if tbl.buckets != nil {
		delete(tbl.buckets, s.pool_alloc)
	}
	tbl.buckets = new_buckets
	tbl.mask = new_mask
	return nil
}

@(private = "file", require_results)
_symbol_name_grow :: proc(
	s: ^Type_Store,
	tbl: ^Symbol_Name_Table,
	new_cap: u32,
	alloc: mem.Allocator,
) -> mem.Allocator_Error {
	if b_err := _store_check_budget_cold(s, uint(new_cap) * size_of(Symbol_Name_Entry)); b_err != nil {
		return b_err
	}
	new_entries, err := make([]Symbol_Name_Entry, int(new_cap), alloc)
	if err != nil {
		return err
	}
	new_mask := new_cap - 1
	ne := raw_data(new_entries)
	for e in tbl.entries {
		if e.sym == binder.SYMBOL_ID_NONE {
			continue
		}
		slot := _hash_u32(u32(e.sym)) & new_mask
		for ne[slot].sym != binder.SYMBOL_ID_NONE {
			slot = (slot + 1) & new_mask
		}
		ne[slot] = e
	}
	if tbl.entries != nil {
		delete(tbl.entries, alloc)
	}
	tbl.entries = new_entries
	tbl.mask = new_mask
	return nil
}

@(private = "package", require_results)
_hash_u32 :: #force_inline proc "contextless" (x: u32) -> u32 {
	h := x
	h ~= h >> 16
	h *= 0x7FEB352D
	h ~= h >> 15
	h *= 0x846CA68B
	h ~= h >> 16
	return h
}

@(private = "package", require_results)
_hash_u32_pair :: #force_inline proc "contextless" (a, b: u32) -> u32 {
	h := _hash_u32(a)
	h = _hash_u32(h ~ (b * FIB_HASH_32))
	return h
}

@(private = "package", require_results)
_hash_u32_triple :: #force_inline proc "contextless" (a, b, c: u32) -> u32 {
	h := _hash_u32_pair(a, b)
	return _hash_u32(h ~ (c * FIB_HASH_32))
}

@(private = "package", require_results)
_hash_type_slice :: proc "contextless" (ts: []Type_Id) -> u32 {
	h := u32(2166136261)
	for t in ts {
		h ~= u32(t)
		h *= 16777619
	}
	return _hash_u32(h)
}

@(private = "file", require_results)
_hash_tuple :: proc "contextless" (
	elem_types: []Type_Id,
	elem_flags: []Tuple_Elem_Flags,
	elem_names: []str.Atom,
	is_readonly: bool,
) -> u32 {
	h := u32(2166136261) ~ u32(1 if is_readonly else 0)
	h *= 16777619
	for t, i in elem_types {
		h ~= u32(t)
		h *= 16777619
		f := elem_flags[i] if (i < len(elem_flags) && elem_flags[i] != {}) else Tuple_Elem_Flags{.Required}
		h ~= u32(transmute(u8)f)
		h *= 16777619
		name := elem_names[i] if i < len(elem_names) else str.ATOM_NONE
		if name != str.ATOM_NONE {
			h ~= u32(name)
			h *= 16777619
		}
	}
	return _hash_u32(h)
}

@(private = "file", require_results)
_hash_template_literal :: proc "contextless" (texts: []string, types: []Type_Id) -> u32 {
	h := u32(2166136261)
	for txt in texts {
		h ~= hash.fnv32a(transmute([]u8)txt)
		h *= 16777619
	}
	for t in types {
		h ~= u32(t)
		h *= 16777619
	}
	return _hash_u32(h)
}

@(private = "file", require_results)
_type_slices_eq :: proc "contextless" (a, b: []Type_Id) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_string_slices_eq :: proc "contextless" (a, b: []string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_tuple_matches :: proc "contextless" (
	tup: ^Tuple_Data,
	elem_types: []Type_Id,
	elem_flags: []Tuple_Elem_Flags,
	elem_names: []str.Atom,
	is_readonly: bool,
) -> bool {
	if tup.is_readonly != is_readonly || len(tup.elem_types) != len(elem_types) {
		return false
	}
	for i in 0 ..< len(elem_types) {
		if tup.elem_types[i] != elem_types[i] {
			return false
		}
		f := elem_flags[i] if (i < len(elem_flags) && elem_flags[i] != {}) else Tuple_Elem_Flags{.Required}
		if tup.elem_flags[i] != f {
			return false
		}
		existing_name := tup.elem_names[i] if i < len(tup.elem_names) else str.ATOM_NONE
		query_name := elem_names[i] if i < len(elem_names) else str.ATOM_NONE
		if existing_name != query_name {
			return false
		}
	}
	return true
}
