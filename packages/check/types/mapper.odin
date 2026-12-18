#+vet explicit-allocators
package check_types

import "core:mem"

Mapper_Simple :: struct {
	source: Type_Id,
	target: Type_Id,
}

Mapper_Array :: struct {
	sources: []Type_Id,
	targets: []Type_Id,
}

// Merged mapper: resolves via m1 first, falling back to m2 if m1 does not bind the parameter.
Mapper_Merged :: struct {
	m1: Mapper_Id,
	m2: Mapper_Id,
}

// Composite mapper: applies m1 first, then m2 to the result.
Mapper_Composite :: struct {
	m1: Mapper_Id,
	m2: Mapper_Id,
}

// Composable arena-allocated type substitution map.
// Index 0 (MAPPER_ID_NONE) in Type_Store.mappers represents the identity mapper.
Type_Mapper :: union {
	Mapper_Simple,
	Mapper_Array,
	Mapper_Merged,
	Mapper_Composite,
}

@(require_results)
make_simple_mapper :: proc(s: ^Type_Store, source, target: Type_Id) -> (Mapper_Id, mem.Allocator_Error) {
	if source == TYPE_NONE {
		return MAPPER_ID_NONE, nil
	}
	id := Mapper_Id(len(s.mappers))
	_, err := append(&s.mappers, Type_Mapper(Mapper_Simple{source = source, target = target}))
	if err != nil {
		return MAPPER_ID_NONE, err
	}
	return id, nil
}

@(require_results)
make_array_mapper :: proc(
	s: ^Type_Store,
	sources: []Type_Id,
	targets: []Type_Id,
) -> (Mapper_Id, mem.Allocator_Error) {
	if len(sources) == 0 {
		return MAPPER_ID_NONE, nil
	}
	if len(sources) == 1 {
		target := targets[0] if len(targets) > 0 else TYPE_ANY
		return make_simple_mapper(s, sources[0], target)
	}

	src_copy, src_err := _clone_type_slice(s.alloc, sources)
	if src_err != nil {
		return MAPPER_ID_NONE, src_err
	}
	tgt_copy, tgt_err := _clone_type_slice(s.alloc, targets)
	if tgt_err != nil {
		delete(src_copy, s.alloc)
		return MAPPER_ID_NONE, tgt_err
	}

	id := Mapper_Id(len(s.mappers))
	_, err := append(&s.mappers, Type_Mapper(Mapper_Array{sources = src_copy, targets = tgt_copy}))
	if err != nil {
		delete(src_copy, s.alloc)
		delete(tgt_copy, s.alloc)
		return MAPPER_ID_NONE, err
	}
	return id, nil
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
	id := Mapper_Id(len(s.mappers))
	_, err := append(&s.mappers, Type_Mapper(Mapper_Merged{m1 = m1, m2 = m2}))
	if err != nil {
		return MAPPER_ID_NONE, err
	}
	return id, nil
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
	id := Mapper_Id(len(s.mappers))
	_, err := append(&s.mappers, Type_Mapper(Mapper_Composite{m1 = m1, m2 = m2}))
	if err != nil {
		return MAPPER_ID_NONE, err
	}
	return id, nil
}

// Return pointer to the Type_Mapper for id, or nil for MAPPER_ID_NONE / out-of-bounds.
@(require_results)
store_mapper :: #force_inline proc "contextless" (s: ^Type_Store, id: Mapper_Id) -> ^Type_Mapper {
	if s == nil || id == MAPPER_ID_NONE || int(id) >= len(s.mappers) {
		return nil
	}
	return &s.mappers[id]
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
	if int(mapper_id) >= len(s.mappers) {
		return TYPE_NONE, false
	}

	switch m in s.mappers[mapper_id] {
	case Mapper_Simple:
		if param_id == m.source {
			return m.target, true
		}
		return TYPE_NONE, false

	case Mapper_Array:
		for src, i in m.sources {
			if src == param_id {
				if i < len(m.targets) {
					return m.targets[i], true
				}
				return TYPE_ANY, true
			}
		}
		return TYPE_NONE, false

	case Mapper_Merged:
		if t1, ok := _mapper_lookup_depth(s, m.m1, param_id, depth + 1); ok {
			return t1, true
		}
		return _mapper_lookup_depth(s, m.m2, param_id, depth + 1)

	case Mapper_Composite:
		if t1, ok1 := _mapper_lookup_depth(s, m.m1, param_id, depth + 1); ok1 {
			if t2, ok2 := _mapper_lookup_depth(s, m.m2, t1, depth + 1); ok2 {
				return t2, true
			}
			return t1, true
		}
		return _mapper_lookup_depth(s, m.m2, param_id, depth + 1)
	}
	return TYPE_NONE, false
}
