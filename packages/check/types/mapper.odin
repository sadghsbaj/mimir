#+vet explicit-allocators
package check_types

import "core:mem"

Mapper_Kind :: enum u8 {
	Identity  = 0,
	Simple    = 1,
	Array     = 2,
	Merged    = 3,
	Composite = 4,
}

// Compact 16-byte value-interned type substitution map.
// Index 0 (MAPPER_ID_NONE) in Type_Store.mappers represents the identity mapper.
Type_Mapper :: struct {
	kind: Mapper_Kind,
	_pad: [3]u8,
	a:    u32, // Simple: source Type_Id | Array: sources Type_List_Id | Merged/Composite: m1 Mapper_Id
	b:    u32, // Simple: target Type_Id | Array: targets Type_List_Id | Merged/Composite: m2 Mapper_Id
	hash: u32, // cached value hash
}
#assert(size_of(Type_Mapper) == 16 && align_of(Type_Mapper) == 4)

Mapper_Intern_Bucket :: struct {
	hash: u32,
	id:   Mapper_Id, // MAPPER_ID_NONE (0) == empty
}
#assert(size_of(Mapper_Intern_Bucket) == 8 && align_of(Mapper_Intern_Bucket) == 4)

Mapper_Intern_Table :: struct {
	buckets: []Mapper_Intern_Bucket,
	count:   u32,
	mask:    u32,
}

@(require_results)
make_simple_mapper :: proc(s: ^Type_Store, source, target: Type_Id) -> (Mapper_Id, mem.Allocator_Error) {
	if source == TYPE_NONE || source == target {
		return MAPPER_ID_NONE, nil
	}
	return _intern_mapper(s, .Simple, u32(source), u32(target))
}

// Create a simple mapper preserving identity bindings (`T -> T`) so `merge_mappers`
// can shadow an outer mapper's binding for `T` without collapsing to `MAPPER_ID_NONE`.
@(require_results)
make_shadow_simple_mapper :: proc(s: ^Type_Store, source, target: Type_Id) -> (Mapper_Id, mem.Allocator_Error) {
	if source == TYPE_NONE {
		return MAPPER_ID_NONE, nil
	}
	return _intern_mapper(s, .Simple, u32(source), u32(target))
}

@(require_results)
make_array_mapper :: proc(
	s: ^Type_Store,
	sources: []Type_Id,
	targets: []Type_Id,
) -> (Mapper_Id, mem.Allocator_Error) {
	return _make_array_mapper_internal(s, sources, targets, collapse_identity = true)
}

// Create an array mapper preserving identity bindings (`params -> params`) for
// shadowing outer mappers via `merge_mappers`.
@(require_results)
make_shadow_array_mapper :: proc(
	s: ^Type_Store,
	sources: []Type_Id,
	targets: []Type_Id,
) -> (Mapper_Id, mem.Allocator_Error) {
	return _make_array_mapper_internal(s, sources, targets, collapse_identity = false)
}

@(private = "file", require_results)
_make_array_mapper_internal :: proc(
	s: ^Type_Store,
	sources: []Type_Id,
	targets: []Type_Id,
	collapse_identity: bool,
) -> (Mapper_Id, mem.Allocator_Error) {
	n := len(sources)
	if n == 0 {
		return MAPPER_ID_NONE, nil
	}
	if n == 1 {
		target := targets[0] if len(targets) > 0 else TYPE_ANY
		if collapse_identity {
			return make_simple_mapper(s, sources[0], target)
		}
		return make_shadow_simple_mapper(s, sources[0], target)
	}

	if collapse_identity {
		all_id := true
		for i in 0 ..< n {
			tgt := targets[i] if i < len(targets) else TYPE_ANY
			if sources[i] != tgt {
				all_id = false
				break
			}
		}
		if all_id {
			return MAPPER_ID_NONE, nil
		}
	}

	// Normalize targets slice to exact length `n` (padding missing slots with TYPE_ANY).
	norm_targets := targets
	stack_tgts: [16]Type_Id = ---
	heap_tgts: []Type_Id
	if len(targets) != n {
		if n <= len(stack_tgts) {
			for i in 0 ..< n {
				stack_tgts[i] = targets[i] if i < len(targets) else TYPE_ANY
			}
			norm_targets = stack_tgts[:n]
		} else {
			buf, err := non_zero_make([]Type_Id, n, s.pool_alloc)
			if err != nil {
				return MAPPER_ID_NONE, err
			}
			for i in 0 ..< n {
				buf[i] = targets[i] if i < len(targets) else TYPE_ANY
			}
			heap_tgts = buf
			norm_targets = buf
		}
	}
	defer if heap_tgts != nil {
		delete(heap_tgts, s.pool_alloc)
	}

	src_list, src_err := intern_type_list(s, sources)
	if src_err != nil {
		return MAPPER_ID_NONE, src_err
	}
	tgt_list, tgt_err := intern_type_list(s, norm_targets)
	if tgt_err != nil {
		return MAPPER_ID_NONE, tgt_err
	}
	return _intern_mapper(s, .Array, u32(src_list), u32(tgt_list))
}

// Create a merged mapper that tries m1 first and falls back to m2 when m1 does not map a parameter.
@(require_results)
merge_mappers :: proc(s: ^Type_Store, m1, m2: Mapper_Id) -> (Mapper_Id, mem.Allocator_Error) {
	if m1 == MAPPER_ID_NONE {
		return m2, nil
	}
	if m2 == MAPPER_ID_NONE {
		return m1, nil
	}
	if m1 == m2 {
		return m1, nil
	}
	return _intern_mapper(s, .Merged, u32(m1), u32(m2))
}

// Create a composite mapper that applies m1 first, then m2 to the mapped result.
@(require_results)
combine_mappers :: proc(s: ^Type_Store, m1, m2: Mapper_Id) -> (Mapper_Id, mem.Allocator_Error) {
	if m1 == MAPPER_ID_NONE {
		return m2, nil
	}
	if m2 == MAPPER_ID_NONE {
		return m1, nil
	}
	return _intern_mapper(s, .Composite, u32(m1), u32(m2))
}

// Return pointer to the Type_Mapper for id, or nil for MAPPER_ID_NONE / out-of-bounds.
@(require_results)
store_mapper :: #force_inline proc "contextless" (s: ^Type_Store, id: Mapper_Id) -> ^Type_Mapper {
	if s == nil || id == MAPPER_ID_NONE || int(id) >= paged_pool_len(&s.mappers) {
		return nil
	}
	return paged_pool_get(&s.mappers, int(id))
}

// Look up the direct mapping of type parameter `param_id` through `mapper_id`.
// Returns (mapped_type, true) if bound, or (TYPE_NONE, false) if unchanged.
@(require_results)
mapper_lookup :: proc "contextless" (
	s: ^Type_Store,
	mapper_id: Mapper_Id,
	param_id: Type_Id,
) -> (Type_Id, bool) {
	return _mapper_lookup_depth(s, mapper_id, param_id, 0)
}

@(private = "file")
MAX_MAPPER_DEPTH :: 64

@(private = "file", require_results)
_mapper_lookup_depth :: proc "contextless" (
	s: ^Type_Store,
	mapper_id: Mapper_Id,
	param_id: Type_Id,
	depth: int,
) -> (Type_Id, bool) {
	if s == nil || mapper_id == MAPPER_ID_NONE || param_id == TYPE_NONE || depth >= MAX_MAPPER_DEPTH {
		return TYPE_NONE, false
	}
	if int(mapper_id) >= paged_pool_len(&s.mappers) {
		return TYPE_NONE, false
	}

	m := paged_pool_get(&s.mappers, int(mapper_id))^
	switch m.kind {
	case .Identity:
		return TYPE_NONE, false

	case .Simple:
		if param_id == Type_Id(m.a) {
			return Type_Id(m.b), true
		}
		return TYPE_NONE, false

	case .Array:
		srcs := store_type_list(s, Type_List_Id(m.a))
		tgts := store_type_list(s, Type_List_Id(m.b))
		for src, i in srcs {
			if src == param_id {
				if i < len(tgts) {
					return tgts[i], true
				}
				return TYPE_ANY, true
			}
		}
		return TYPE_NONE, false

	case .Merged:
		if t1, ok := _mapper_lookup_depth(s, Mapper_Id(m.a), param_id, depth + 1); ok {
			return t1, true
		}
		return _mapper_lookup_depth(s, Mapper_Id(m.b), param_id, depth + 1)

	case .Composite:
		if t1, ok1 := _mapper_lookup_depth(s, Mapper_Id(m.a), param_id, depth + 1); ok1 {
			if t2, ok2 := _mapper_lookup_depth(s, Mapper_Id(m.b), t1, depth + 1); ok2 {
				return t2, true
			}
			return t1, true
		}
		return _mapper_lookup_depth(s, Mapper_Id(m.b), param_id, depth + 1)
	}
	return TYPE_NONE, false
}

// ============================================================================
// Value-Keyed Mapper Interning (O(1) Canonical Mapper_Id)
// ============================================================================

@(private = "file")
MAPPER_INTERN_INIT_CAP :: u32(32)

@(private = "file")
MAPPER_INTERN_MAX_CAP :: u32(1) << 21

@(private = "file", require_results)
_intern_mapper :: proc(
	s: ^Type_Store,
	kind: Mapper_Kind,
	a, b: u32,
) -> (Mapper_Id, mem.Allocator_Error) {
	h := _hash_u32_triple(u32(kind), a, b)
	tbl := &s.mapper_intern
	if len(tbl.buckets) > 0 {
		buckets := raw_data(tbl.buckets)
		mask := tbl.mask
		slot := h & mask
		for {
			bk := buckets[slot]
			if bk.id == MAPPER_ID_NONE {
				break
			}
			if bk.hash == h {
				existing := paged_pool_get(&s.mappers, int(bk.id))^
				if existing.kind == kind && existing.a == a && existing.b == b {
					return bk.id, nil
				}
			}
			slot = (slot + 1) & mask
		}
	}

	id := Mapper_Id(paged_pool_len(&s.mappers))
	_, err := _store_pool_append(s, &s.mappers, Type_Mapper{
		kind = kind,
		a    = a,
		b    = b,
		hash = h,
	})
	if err != nil {
		return MAPPER_ID_NONE, err
	}
	if put_err := _mapper_intern_put(s, tbl, h, id, s.pool_alloc); put_err != nil {
		return MAPPER_ID_NONE, put_err
	}
	return id, nil
}

@(private = "file", require_results)
_mapper_intern_put :: proc(
	s: ^Type_Store,
	tbl: ^Mapper_Intern_Table,
	h: u32,
	id: Mapper_Id,
	alloc: mem.Allocator,
) -> mem.Allocator_Error {
	if len(tbl.buckets) == 0 {
		if err := _mapper_intern_grow(s, tbl, MAPPER_INTERN_INIT_CAP, alloc); err != nil {
			return err
		}
	} else if (u64(tbl.count) + 1) * 10 > u64(len(tbl.buckets)) * 7 {
		new_cap := u32(len(tbl.buckets)) << 1
		if new_cap == 0 || new_cap > MAPPER_INTERN_MAX_CAP {
			return .Out_Of_Memory
		}
		if err := _mapper_intern_grow(s, tbl, new_cap, alloc); err != nil {
			return err
		}
	}

	buckets := raw_data(tbl.buckets)
	mask := tbl.mask
	slot := h & mask
	for buckets[slot].id != MAPPER_ID_NONE {
		slot = (slot + 1) & mask
	}
	buckets[slot] = Mapper_Intern_Bucket{hash = h, id = id}
	tbl.count += 1
	return nil
}

@(private = "file", require_results)
_mapper_intern_grow :: proc(
	s: ^Type_Store,
	tbl: ^Mapper_Intern_Table,
	new_cap: u32,
	alloc: mem.Allocator,
) -> mem.Allocator_Error {
	if b_err := _store_check_budget_cold(s, uint(new_cap) * size_of(Mapper_Intern_Bucket)); b_err != nil {
		return b_err
	}
	new_buckets, err := make([]Mapper_Intern_Bucket, int(new_cap), alloc)
	if err != nil {
		return err
	}
	new_mask := new_cap - 1
	nb := raw_data(new_buckets)
	for b in tbl.buckets {
		if b.id == MAPPER_ID_NONE {
			continue
		}
		slot := b.hash & new_mask
		for nb[slot].id != MAPPER_ID_NONE {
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

@(private = "package")
_mapper_intern_destroy :: proc(tbl: ^Mapper_Intern_Table, alloc: mem.Allocator) {
	if tbl.buckets != nil {
		delete(tbl.buckets, alloc)
	}
	tbl^ = {}
}
