#+vet explicit-allocators
// Interface and generic reference lazy member resolution, merged declaration checks, and heritage merging.
package checker

import "core:mem"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Interface, Class & Generic Reference Lazy Member Resolution
// =============================================================================

@(private = "package", require_results)
_create_interface_shell :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> ct.Type_Id {
	obj_id, err := ct.make_object_type(&c.store, {.Interface}, sym.id, sym.name)
	if err != nil {
		return ct.TYPE_ERROR
	}
	// Cache immediately so recursive references (`interface Node { next?: Node }`) hit cache!
	c.declared_types[sym.id] = obj_id

	// Create dedicated polymorphic `this` type parameter constrained to this interface.
	if this_tp, tp_err := ct.make_type_param(&c.store, sym.id, c.atom_this, obj_id, ct.TYPE_NONE, true, false); tp_err == nil {
		ct.store_object(&c.store, obj_id).this_type = this_tp
	}

	// Resolve type parameters from the merged declaration with the largest arity (handles merged
	// generic interfaces where a later declaration adds defaulted type parameters, e.g. `Foo<A>`
	// merged with `Foo<A, B = undefined>`), and unify type-param symbols across ALL declarations.
	best_tp_decl: ^ast.Ts_Type_Parameter_Declaration = nil
	best_tp_ref := binder.NODE_REF_NONE
	best_tp_len := 0
	if_it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&if_it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		if iface, ok := f.nodes[ref.node].(^ast.Ts_Interface_Declaration); ok && iface != nil {
			if iface.type_parameters != nil && len(iface.type_parameters.params) > best_tp_len {
				best_tp_decl = iface.type_parameters
				best_tp_ref = ref
				best_tp_len = len(iface.type_parameters.params)
			}
		}
	}
	if best_tp_decl != nil {
		save_diags := c.diags
		c.diags = _decl_diags_for_file(c, best_tp_ref)
		_register_and_resolve_object_type_params(c, sym, obj_id, best_tp_ref.file, best_tp_decl)
		c.diags = save_diags
	}
	return obj_id
}

@(private = "package", require_results)
_create_class_instance_shell :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> ct.Type_Id {
	obj_id, err := ct.make_object_type(&c.store, {.Class, .Is_Class_Instance}, sym.id, sym.name)
	if err != nil {
		return ct.TYPE_ERROR
	}
	c.declared_types[sym.id] = obj_id

	// Create dedicated polymorphic `this` type parameter constrained to this class instance.
	if this_tp, tp_err := ct.make_type_param(&c.store, sym.id, c.atom_this, obj_id, ct.TYPE_NONE, true, false); tp_err == nil {
		ct.store_object(&c.store, obj_id).this_type = this_tp
	}

	cls_it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&cls_it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		if cls, ok := f.nodes[ref.node].(^ast.Class_Node); ok && cls != nil {
			save_diags := c.diags
			c.diags = _decl_diags_for_file(c, ref)
			outer_buf: [8]ct.Type_Id = ---
			outer_tps: []ct.Type_Id
			outer_heap := false
			if cls.kind == .Expression {
				outer_tps, outer_heap = _collect_enclosing_type_params(c, ref.file, cls.id, outer_buf[:])
			}
			defer if outer_heap {
				delete(outer_tps, c.heap_alloc)
			}
			if cls.type_parameters != nil && len(cls.type_parameters.params) > 0 {
				_register_and_resolve_object_type_params(c, sym, obj_id, ref.file, cls.type_parameters, outer_tps)
			} else if len(outer_tps) > 0 {
				_ = ct.object_set_type_params(&c.store, obj_id, outer_tps)
				ct.store_object(&c.store, obj_id).outer_type_param_count = u16(len(outer_tps))
				ct.store_header(&c.store, obj_id).object_flags += {.Is_Generic_Object_Type}
			}
			c.diags = save_diags
			break
		}
	}
	return obj_id
}

// Allocate and attach Type_Parameter shells onto `obj_id` BEFORE resolving type-parameter
// constraints/defaults so recursive self-referential constraints (`class C<T extends C<T>>`,
// `interface AA<T extends AA<T>>`) see `obj_id`'s full arity immediately!
@(private = "file")
_register_and_resolve_object_type_params :: proc(
	c: ^Checker,
	sym: ^binder.Check_Symbol,
	obj_id: ct.Type_Id,
	file_id: binder.File_Id,
	tp_decl: ^ast.Ts_Type_Parameter_Declaration,
	outer_tps: []ct.Type_Id = nil,
) {
	if tp_decl == nil || len(tp_decl.params) == 0 {
		return
	}
	own_n := len(tp_decl.params)
	outer_n := len(outer_tps)
	n := outer_n + own_n
	shells_stack: [8]ct.Type_Id = ---
	shells, shells_heap := _stack_or_heap_alloc(ct.Type_Id, shells_stack[:], n, c.heap_alloc)
	if len(shells) != n {
		return
	}
	defer if shells_heap {
		delete(shells, c.heap_alloc)
	}
	if outer_n > 0 {
		copy(shells[:outer_n], outer_tps)
	}

	// Pass 1: create/reuse Type_Parameter shells and register them on `obj_id` BEFORE bounds!
	for &tp, i in tp_decl.params {
		psym := _node_symbol(c, file_id, tp.id)
		if psym != binder.SYMBOL_ID_NONE && int(psym) < len(c.declared_types) && c.declared_types[psym] != ct.TYPE_NONE {
			shells[outer_n + i] = c.declared_types[psym]
			continue
		}
		pname := intern_str(c, tp.name.name) if tp.name != nil else str.ATOM_NONE
		_register_symbol_display_name(c, psym)
		tp_decl_ref := binder.Node_Ref{file = file_id, node = tp.id}
		tid, _ := ct.make_type_param(&c.store, psym, pname, ct.TYPE_NONE, ct.TYPE_NONE, false, .Const in tp.flags, tp_decl_ref, tp.default_type != nil)
		if psym != binder.SYMBOL_ID_NONE && int(psym) < len(c.declared_types) {
			c.declared_types[psym] = tid
		}
		shells[outer_n + i] = tid
	}
	_ = ct.object_set_type_params(&c.store, obj_id, shells)
	if outer_n > 0 {
		ct.store_object(&c.store, obj_id).outer_type_param_count = u16(outer_n)
	}
	ct.store_header(&c.store, obj_id).object_flags += {.Is_Generic_Object_Type}
	_unify_merged_type_params(c, sym, shells[outer_n:])

	// Pass 2: resolve constraints, defaults, and default-vs-constraint checks with shells live.
	// When inside an active type-alias resolution AND a constraint/default actually references
	// a currently-resolving type alias (e.g. `type SchemaNode = StringSchema | ArraySchema<SchemaNode>`
	// where `interface ArraySchema<Item extends SchemaNode>`), defer Pass 2 until the enclosing
	// type alias finishes resolving so constraints/defaults do not trigger false `T3157 circular_type`!
	if c.resolving_type_alias_depth > 0 && _tp_decl_refs_resolving_alias(c, file_id, tp_decl) {
		_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
			type_id   = obj_id,
			file_id   = file_id,
			node      = tp_decl.id,
			kind      = .Object_Type_Param_Bounds,
			this_type = c.cur_this_type,
		})
		return
	}
	// Increment `members_resolving_depth` so self-referential type-param constraints
	// (`interface Foo<T extends Foo<T>>`, `interface Bar<T extends Bar<T>> extends Foo<T>`)
	// defer constraint checks until `T`'s own constraint is populated!
	c.members_resolving_depth += 1
	tparams := _resolve_type_param_list(c, file_id, tp_decl)
	delete(tparams, c.heap_alloc)
	if binder.symbol_has_multiple_decls(sym) {
		_resolve_merged_type_param_bounds(c, sym, tp_decl, shells[outer_n:])
	}
	c.members_resolving_depth -= 1
	if _can_drain_pending_constraint_checks(c) {
		_drain_pending_constraint_checks(c)
	}
}

// Map type-parameter symbols from secondary merged declarations of a generic interface/class
// to the canonical Type_Ids created by the primary declaration.
@(private = "file")
_unify_merged_type_params :: proc(c: ^Checker, sym: ^binder.Check_Symbol, canonical: []ct.Type_Id) {
	if len(canonical) == 0 || !binder.symbol_has_multiple_decls(sym) {
		return
	}
	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		tp_decl: ^ast.Ts_Type_Parameter_Declaration
		#partial switch d in f.nodes[ref.node] {
		case ^ast.Ts_Interface_Declaration:
			if d != nil {
				tp_decl = d.type_parameters
			}
		case ^ast.Class_Node:
			if d != nil {
				tp_decl = d.type_parameters
			}
		}
		if tp_decl == nil {
			continue
		}
		for &param, idx in tp_decl.params {
			if idx >= len(canonical) {
				break
			}
			psym := _node_symbol(c, ref.file, param.id)
			if psym != binder.SYMBOL_ID_NONE && int(psym) < len(c.declared_types) && c.declared_types[psym] == ct.TYPE_NONE {
				c.declared_types[psym] = canonical[idx]
			}
			if param.default_type != nil {
				if tpd := ct.store_type_param(&c.store, canonical[idx]); tpd != nil && !tpd.has_default {
					tpd.has_default = true
				}
			}
		}
	}
}

// Populate missing constraints and defaults on canonical type parameters from secondary
// merged `interface` / `class` declarations (e.g. `interface Foo<T extends Bar = Baz>`
// merged with `class Foo<T>`).
@(private = "package")
_resolve_merged_type_param_bounds :: proc(
	c: ^Checker,
	sym: ^binder.Check_Symbol,
	primary_tp_decl: ^ast.Ts_Type_Parameter_Declaration,
	canonical: []ct.Type_Id,
) {
	if len(canonical) == 0 || sym == nil || !binder.symbol_has_multiple_decls(sym) {
		return
	}
	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		sec_tp_decl: ^ast.Ts_Type_Parameter_Declaration
		#partial switch d in f.nodes[ref.node] {
		case ^ast.Ts_Interface_Declaration:
			if d != nil {
				sec_tp_decl = d.type_parameters
			}
		case ^ast.Class_Node:
			if d != nil {
				sec_tp_decl = d.type_parameters
			}
		}
		if sec_tp_decl == nil || sec_tp_decl == primary_tp_decl {
			continue
		}
		save_diags := c.diags
		c.diags = _decl_diags_for_file(c, ref)
		// Resolve constraints before defaults so defaults referencing earlier params see their constraints.
		for &param, idx in sec_tp_decl.params {
			if idx >= len(canonical) {
				break
			}
			if param.constraint == nil {
				continue
			}
			if tpd := ct.store_type_param(&c.store, canonical[idx]); tpd != nil && tpd.constraint == ct.TYPE_NONE {
				_, _ = _resolve_type_param_bounds(c, ref.file, &param, canonical[idx], true, false)
			}
		}
		for &param, idx in sec_tp_decl.params {
			if idx >= len(canonical) {
				break
			}
			if param.default_type == nil {
				continue
			}
			if tpd := ct.store_type_param(&c.store, canonical[idx]); tpd != nil && tpd.default_type == ct.TYPE_NONE {
				tpd.has_default = true
				_, _ = _resolve_type_param_bounds(c, ref.file, &param, canonical[idx], false, true)
			}
		}
		c.diags = save_diags
	}
}

// Lazily populate properties, signatures, indexers, and inherited heritage members of any Object type.
ensure_object_members_resolved :: proc(c: ^Checker, type_id: ct.Type_Id) {
	if c == nil || type_id == ct.TYPE_NONE {
		return
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil || h.kind != .Object {
		return
	}
	if (.Members_Resolved in h.object_flags) || (.Members_Resolving in h.object_flags) {
		return
	}
	// Keep deferred class constructor shells empty while the class is still mid-heritage-resolution
	// so circular mixin bases (`class Base extends Doc<typeof Sub>; class Sub extends Mixin(Base)`)
	// observe no construct signatures during the cycle instead of looping or fabricating one.
	if (.Is_Constructor_Type in h.object_flags) && h.symbol != binder.SYMBOL_ID_NONE && _is_in_heritage_stack(c, h.symbol) {
		return
	}
	// Isolate one-time cross-file declaration member resolution from `c.cur_file`'s budget.
	obj_decl_file := binder.FILE_ID_NONE
	if (.Reference not_in h.object_flags) && (.Instantiated not_in h.object_flags) {
		if h.symbol != binder.SYMBOL_ID_NONE {
			if osym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, h.symbol)); osym != nil && binder.symbol_has_decls(osym) {
				obj_decl_file = binder.symbol_first_decl(osym).file
			}
		} else if odata := ct.store_object(&c.store, type_id); odata != nil {
			obj_decl_file = odata.decl.file
		}
	}
	xf_guard := _enter_cross_file_budget(c, obj_decl_file)
	defer _exit_cross_file_budget(c, xf_guard)
	prev_active_cond_base := c.active_cond_base
	c.active_cond_base = nil
	defer c.active_cond_base = prev_active_cond_base

	// Mark resolving (NOT yet resolved) up-front so recursive cycles do not loop infinitely
	// while re-entrant heritage merges detect that `type_id` is still incomplete!
	h.object_flags += {.Members_Resolving}
	c.members_resolving_depth += 1

	_resolve_object_members_body(c, type_id)

	if h_done := ct.store_header(&c.store, type_id); h_done != nil {
		h_done.object_flags -= {.Members_Resolving}
		// If `type_id` is a generic `Type_Reference` or lazy `.Instantiated` anonymous object
		// whose `target` is STILL mid-resolution on the active stack OR awaiting a pending
		// heritage merge, leave `.Members_Resolved` unset and record `type_id` so draining
		// `pending_heritage_merges` invalidates any stale materialization.
		target_incomplete := false
		if (.Reference in h_done.object_flags) || (.Instantiated in h_done.object_flags) {
			if ref_obj := ct.store_object(&c.store, type_id); ref_obj != nil && ref_obj.target != ct.TYPE_NONE {
				if th := ct.store_header(&c.store, ref_obj.target); th != nil && (.Members_Resolving in th.object_flags) {
					target_incomplete = true
				} else if len(c.pending_heritage_merges) > 0 && _has_pending_heritage_dst(c, ref_obj.target) {
					target_incomplete = true
				}
			}
		}
		if !target_incomplete {
			h_done.object_flags += {.Members_Resolved}
			if (.Instantiated in h_done.object_flags) && (.Reference not_in h_done.object_flags) {
				h_done.object_flags -= {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
			}
		} else {
			_record_pending_ref_rematerialization(c, type_id)
		}
	}
	// Replay any heritage merges that ran while `type_id` was still mid-resolution
	// WHILE `c.members_resolving_depth` is still elevated so re-entrant `keyof`,
	// assignability, and property lookups never snapshot a half-merged target (D-3).
	if len(c.pending_heritage_merges) > 0 {
		_drain_pending_heritage_merges(c, type_id)
	}
	if len(c.pending_ref_rematerializations) > 0 {
		_invalidate_pending_refs_for_target(c, type_id)
	}
	c.members_resolving_depth -= 1

	// Validate explicit TS 4.7 `in` / `out` variance annotations ONCE per generic interface or class
	// after `.Members_Resolved` is set and heritage merges are complete.
	if c.diags != nil || c.has_decl_diags {
		if h_var := ct.store_header(&c.store, type_id); h_var != nil && h_var.kind == .Object &&
			(.Reference not_in h_var.object_flags) &&
			((.Interface in h_var.object_flags) || (.Class in h_var.object_flags)) {
			if obj_var := ct.store_object(&c.store, type_id); obj_var != nil && len(ct.object_type_params(&c.store, obj_var)) > int(obj_var.outer_type_param_count) {
				save_var_diags := c.diags
				if h_var.symbol != binder.SYMBOL_ID_NONE {
					if vsym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, h_var.symbol)); vsym != nil && binder.symbol_has_decls(vsym) {
						c.diags = _decl_diags_for_file(c, binder.symbol_first_decl(vsym))
					}
				}
				if c.diags != nil {
					_check_explicit_variance_annotations(c, binder.FILE_ID_NONE, type_id)
				}
				c.diags = save_var_diags
			}
		}
	}

	// Once all active object member & type alias resolutions have unwound, run deferred type-arg
	// constraint checks so mutually recursive interfaces and aliases are 100% complete!
	if _can_drain_pending_constraint_checks(c) {
		_drain_pending_constraint_checks(c)
	}
}

@(private = "package", require_results)
_can_drain_pending_constraint_checks :: #force_inline proc "contextless" (c: ^Checker) -> bool {
	return c.members_resolving_depth == 0 &&
		c.resolving_type_alias_depth == 0 &&
		len(c.variance_cache.stack) == 0 &&
		_is_relater_root(&c.relater) &&
		len(c.pending_heritage_merges) == 0 &&
		len(c.pending_constraint_checks) > 0
}

@(private = "package", require_results)
_has_pending_heritage_dst :: proc "contextless" (c: ^Checker, dst_id: ct.Type_Id) -> bool {
	for entry in c.pending_heritage_merges {
		if entry.dst == dst_id {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_ref_target_of :: proc "contextless" (c: ^Checker, type_id: ct.Type_Id) -> ct.Type_Id {
	h := ct.store_header(&c.store, type_id)
	if h == nil || h.kind != .Object || (.Reference not_in h.object_flags) {
		return ct.TYPE_NONE
	}
	obj := ct.store_object(&c.store, type_id)
	return obj.target if obj != nil else ct.TYPE_NONE
}

@(private = "file")
_record_pending_ref_rematerialization :: proc(c: ^Checker, ref_id: ct.Type_Id) {
	if c == nil || ref_id == ct.TYPE_NONE {
		return
	}
	for existing in c.pending_ref_rematerializations {
		if existing == ref_id {
			return
		}
	}
	if _, err := append(&c.pending_ref_rematerializations, ref_id); err != nil {
		c.oom = true
	}
}

@(private = "file")
_invalidate_pending_refs_for_target :: proc(c: ^Checker, target_id: ct.Type_Id) {
	if c == nil || target_id == ct.TYPE_NONE || len(c.pending_ref_rematerializations) == 0 {
		return
	}
	keep_pending := _has_pending_heritage_dst(c, target_id)
	write_i := 0
	for ref_id in c.pending_ref_rematerializations {
		obj := ct.store_object(&c.store, ref_id)
		if obj != nil && obj.target == target_id {
			if rh := ct.store_header(&c.store, ref_id); rh != nil {
				rh.object_flags -= {.Members_Resolved, .Base_Types_Resolved}
			}
			if keep_pending {
				c.pending_ref_rematerializations[write_i] = ref_id
				write_i += 1
			}
		} else {
			c.pending_ref_rematerializations[write_i] = ref_id
			write_i += 1
		}
	}
	resize(&c.pending_ref_rematerializations, write_i)
}

@(private = "file")
_drain_pending_heritage_merges :: proc(c: ^Checker, completed_base: ct.Type_Id) {
	// Propagate transitively: if `B` waited on `A` (or `A<T...>`), and `C` waited on `B`,
	// replay `B <- entry.base` then `C <- entry.base`.
	worklist, w_err := make([dynamic]ct.Type_Id, 0, 8, c.heap_alloc)
	if w_err != nil {
		return
	}
	defer delete(worklist)
	_, _ = append(&worklist, completed_base)

	ready, d_err := make([dynamic]Pending_Heritage_Merge, 0, 8, c.heap_alloc)
	if d_err != nil {
		return
	}
	defer delete(ready)

	for work_idx := 0; work_idx < len(worklist) && len(c.pending_heritage_merges) > 0; work_idx += 1 {
		cur_base := worklist[work_idx]
		_invalidate_pending_refs_for_target(c, cur_base)
		clear(&ready)

		write_i := 0
		for i in 0 ..< len(c.pending_heritage_merges) {
			entry := c.pending_heritage_merges[i]
			if entry.base == cur_base || _ref_target_of(c, entry.base) == cur_base {
				_, _ = append(&ready, entry)
			} else {
				c.pending_heritage_merges[write_i] = entry
				write_i += 1
			}
		}
		resize(&c.pending_heritage_merges, write_i)

		for pair in ready {
			if bh := ct.store_header(&c.store, pair.base); bh != nil && bh.kind == .Object &&
				((.Reference in bh.object_flags) || (.Instantiated in bh.object_flags)) {
				bh.object_flags -= {.Members_Resolved, .Base_Types_Resolved}
			}
			// Mark `pair.dst` as `.Members_Resolving` (and clear `.Members_Resolved`) across
			// `_merge_base_type_into_object` so re-entrant `keyof`/relation checks during base
			// property instantiation cannot observe or cache a half-merged destination (D-3).
			dst_was_resolved := false
			if dh := ct.store_header(&c.store, pair.dst); dh != nil && dh.kind == .Object {
				dst_was_resolved = .Members_Resolved in dh.object_flags
				dh.object_flags -= {.Members_Resolved}
				dh.object_flags += {.Members_Resolving}
			}
			_merge_base_type_into_object(c, pair.dst, pair.base)
			if dh := ct.store_header(&c.store, pair.dst); dh != nil && dh.kind == .Object {
				dh.object_flags -= {.Members_Resolving}
				if dst_was_resolved {
					dh.object_flags += {.Members_Resolved}
				}
			}
			_invalidate_pending_refs_for_target(c, pair.dst)
			already_queued := false
			for w in worklist {
				if w == pair.dst {
					already_queued = true
					break
				}
			}
			if !already_queued {
				_, _ = append(&worklist, pair.dst)
			}
		}
		if len(ready) > 0 {
			_invalidate_prop_lookup_cache(c)
		}
	}
}

@(private = "package")
_invalidate_prop_lookup_cache :: #force_inline proc(c: ^Checker) {
	if c.prop_lookup_cache != nil {
		mem.zero_slice(c.prop_lookup_cache)
	}
}

@(private = "package")
_drain_pending_constraint_checks :: proc(c: ^Checker) {
	if c.diags == nil || !_can_drain_pending_constraint_checks(c) {
		return
	}
	saved_inst_count := c.instantiation_count
	defer c.instantiation_count = saved_inst_count
	MAX_CONSTRAINT_DRAIN_ROUNDS :: 256
	rounds := 0
	for len(c.pending_constraint_checks) > 0 {
		rounds += 1
		if rounds > MAX_CONSTRAINT_DRAIN_ROUNDS {
			clear(&c.pending_constraint_checks)
			return
		}
		batch, err := make([]Pending_Constraint_Check, len(c.pending_constraint_checks), c.heap_alloc)
		if err != nil {
			clear(&c.pending_constraint_checks)
			return
		}
		copy(batch, c.pending_constraint_checks[:])
		clear(&c.pending_constraint_checks)
		for chk in batch {
			if c.file_instantiation_count <= FILE_INSTANTIATION_BUDGET {
				c.instantiation_count = 0
			}
			save_chk_diags := c.diags
			if chk.to_decl_diags && c.has_decl_diags {
				c.diags = &c.decl_diags
			}
			if c.diags == nil {
				c.diags = save_chk_diags
				continue
			}
			con := chk.constraint
			if chk.raw_constraint != ct.TYPE_NONE {
				con = instantiate_type(c, chk.raw_constraint, chk.mapper) if chk.mapper != ct.MAPPER_ID_NONE else chk.raw_constraint
			}
			if ct.store_kind(&c.store, con) == .Index {
				if ix := ct.store_index_type(&c.store, con); ix != nil && !could_contain_type_variables(c, ix.target) {
					con = eval_keyof_type(c, ix.target)
				}
			}
			if con == ct.TYPE_NONE || con == ct.TYPE_ERROR || con == ct.TYPE_ANY {
				c.diags = save_chk_diags
				continue
			}
			check_con := get_type_with_this_argument(c, con, chk.arg)
			if !is_type_assignable_to(c, chk.arg, check_con) {
				err_code := chk.code if chk.code != 0 else diag.DIAG_T_TYPE_ARG_CONSTRAINT
				err_tag := chk.tag if len(chk.tag) > 0 else "type_arg_constraint"
				emit_assign_error(
					c,
					chk.file_id,
					chk.span,
					err_code,
					chk.arg,
					check_con,
					err_tag,
				)
			}
			c.diags = save_chk_diags
		}
		delete(batch, c.heap_alloc)
	}
}

@(private = "file")
_resolve_object_members_body :: proc(c: ^Checker, type_id: ct.Type_Id) {
	h := ct.store_header(&c.store, type_id)
	obj := ct.store_object(&c.store, type_id)
	if h == nil || obj == nil {
		return
	}

	// Case 0: Deferred class constructor shell created while the class was mid-heritage-resolution.
	if .Is_Constructor_Type in h.object_flags {
		if h.symbol != binder.SYMBOL_ID_NONE {
			if sym := binder.get_symbol(c.pb, h.symbol); sym != nil {
				_ = _populate_class_constructor_type(c, sym, type_id)
			}
		}
		return
	}

	// Case 0b: Deferred nested namespace shell created in `_populate_exports_into_object` Pass 1.
	if (.Anonymous in h.object_flags) && (.Reference not_in h.object_flags) && (.Instantiated not_in h.object_flags) && h.symbol != binder.SYMBOL_ID_NONE {
		if sym := binder.get_symbol(c.pb, h.symbol); sym != nil && (.Value_Module in sym.flags) && sym.exports != binder.SYMBOL_TABLE_ID_NONE {
			_populate_exports_into_object(c, type_id, sym.exports, false)
			return
		}
	}

	// Case 1: Generic Type_Reference (`Box<number>`, `Array<string>`, `Promise<User>`).
	if (.Reference in h.object_flags) && obj.target != ct.TYPE_NONE {
		target := obj.target

		ensure_object_members_resolved(c, target)
		tobj := ct.store_object(&c.store, target)
		if tobj == nil {
			return
		}

		mapper := _get_or_create_ref_mapper(c, type_id, target)

		// Snapshot target's members before instantiating (store arrays may grow!).
		tobj = ct.store_object(&c.store, target)
		t_props := ct.object_props(&c.store, tobj)
		t_calls := ct.object_call_sigs(&c.store, tobj)
		t_ctors := ct.object_construct_sigs(&c.store, tobj)
		t_idxs := ct.object_index_infos(&c.store, tobj)

		props_stack: [16]ct.Prop_Info = ---
		props_snap, props_heap := _stack_or_heap_copy(t_props, props_stack[:], c.heap_alloc)
		defer if props_heap {
			delete(props_snap, c.heap_alloc)
		}

		calls_stack: [8]ct.Sig_Id = ---
		calls_snap, calls_heap := _stack_or_heap_copy(t_calls, calls_stack[:], c.heap_alloc)
		defer if calls_heap {
			delete(calls_snap, c.heap_alloc)
		}

		ctors_stack: [8]ct.Sig_Id = ---
		ctors_snap, ctors_heap := _stack_or_heap_copy(t_ctors, ctors_stack[:], c.heap_alloc)
		defer if ctors_heap {
			delete(ctors_snap, c.heap_alloc)
		}

		idx_stack: [4]ct.Index_Info = ---
		idx_snap, idx_heap := _stack_or_heap_copy(t_idxs, idx_stack[:], c.heap_alloc)
		defer if idx_heap {
			delete(idx_snap, c.heap_alloc)
		}

		mb_mark := member_builder_push(c)
		defer member_builder_pop(c, mb_mark)

		for p in props_snap {
			// Reuse properties already materialized lazily via `get_instantiated_property_of_ref`
			// so we always freeze once into exact-sized arena_alloc slices (0 post-freeze reallocs!).
			if existing, already := ct.object_find_prop(&c.store, ct.store_object(&c.store, type_id), p.name); already {
				member_builder_add_prop(c, mb_mark, existing^)
				continue
			}
			np := p
			if mapper != ct.MAPPER_ID_NONE {
				np.type_id = _rebind_instantiated_callable_tparams(c, instantiate_type(c, p.type_id, mapper), mapper)
				if p.write_type_id != ct.TYPE_NONE {
					np.write_type_id = instantiate_type(c, p.write_type_id, mapper)
				}
			}
			member_builder_add_prop(c, mb_mark, np)
		}
		for sid in calls_snap {
			ns := _rebind_instantiated_sig_tparams(c, instantiate_signature(c, sid, mapper), mapper) if mapper != ct.MAPPER_ID_NONE else sid
			member_builder_add_call_sig(c, mb_mark, ns, true)
		}
		for sid in ctors_snap {
			ns := _rebind_instantiated_sig_tparams(c, instantiate_signature(c, sid, mapper), mapper) if mapper != ct.MAPPER_ID_NONE else sid
			member_builder_add_construct_sig(c, mb_mark, ns, true)
		}
		for ii in idx_snap {
			nii := ii
			if mapper != ct.MAPPER_ID_NONE {
				nii.key_type = instantiate_type(c, ii.key_type, mapper)
				nii.value_type = instantiate_type(c, ii.value_type, mapper)
			}
			member_builder_add_index_info(c, mb_mark, nii, true)
		}
		// Preserve any pre-existing base types before freezing exact-sized slices.
		if cur_obj := ct.store_object(&c.store, type_id); cur_obj != nil && cur_obj.members_id != ct.MEMBERS_ID_NONE {
			for bt in ct.object_base_types(&c.store, cur_obj) {
				member_builder_add_base_type(c, mb_mark, bt, true)
			}
		}
		member_builder_freeze(c, type_id, mb_mark)
		return
	}

	// Case 1b: Lazy instantiated anonymous object (`tsgo` `resolveAnonymousTypeMembers`).
	if (.Instantiated in h.object_flags) && (.Reference not_in h.object_flags) &&
		obj.target != ct.TYPE_NONE && obj.mapper != ct.MAPPER_ID_NONE {
		target := obj.target
		mapper := obj.mapper
		ensure_object_members_resolved(c, target)
		tobj := ct.store_object(&c.store, target)
		if tobj == nil {
			return
		}

		t_props := ct.object_props(&c.store, tobj)
		t_calls := ct.object_call_sigs(&c.store, tobj)
		t_ctors := ct.object_construct_sigs(&c.store, tobj)
		t_idxs := ct.object_index_infos(&c.store, tobj)

		props_stack: [16]ct.Prop_Info = ---
		props_snap, props_heap := _stack_or_heap_copy(t_props, props_stack[:], c.heap_alloc)
		defer if props_heap {
			delete(props_snap, c.heap_alloc)
		}

		calls_stack: [8]ct.Sig_Id = ---
		calls_snap, calls_heap := _stack_or_heap_copy(t_calls, calls_stack[:], c.heap_alloc)
		defer if calls_heap {
			delete(calls_snap, c.heap_alloc)
		}

		ctors_stack: [8]ct.Sig_Id = ---
		ctors_snap, ctors_heap := _stack_or_heap_copy(t_ctors, ctors_stack[:], c.heap_alloc)
		defer if ctors_heap {
			delete(ctors_snap, c.heap_alloc)
		}

		idx_stack: [4]ct.Index_Info = ---
		idx_snap, idx_heap := _stack_or_heap_copy(t_idxs, idx_stack[:], c.heap_alloc)
		defer if idx_heap {
			delete(idx_snap, c.heap_alloc)
		}

		mb_mark := member_builder_push(c, type_id)
		defer member_builder_pop(c, mb_mark)
		hits_before := c.instantiation_limit_hits
		aborted := false

		for p in props_snap {
			if existing, already := ct.object_find_prop(&c.store, ct.store_object(&c.store, type_id), p.name); already {
				member_builder_add_prop(c, mb_mark, existing^)
				continue
			}
			if _should_abort_instantiation(c, hits_before) {
				aborted = true
				break
			}
			np := p
			np.type_id = instantiate_type(c, p.type_id, mapper)
			if p.write_type_id != ct.TYPE_NONE {
				if _should_abort_instantiation(c, hits_before) {
					aborted = true
					break
				}
				np.write_type_id = instantiate_type(c, p.write_type_id, mapper)
			}
			member_builder_add_prop(c, mb_mark, np)
		}
		if !aborted {
			for sid in calls_snap {
				if _should_abort_instantiation(c, hits_before) {
					aborted = true
					break
				}
				ns := instantiate_signature(c, sid, mapper)
				member_builder_add_call_sig(c, mb_mark, ns, true)
			}
		}
		if !aborted {
			for sid in ctors_snap {
				if _should_abort_instantiation(c, hits_before) {
					aborted = true
					break
				}
				ns := instantiate_signature(c, sid, mapper)
				member_builder_add_construct_sig(c, mb_mark, ns, true)
			}
		}
		if !aborted {
			for ii in idx_snap {
				if _should_abort_instantiation(c, hits_before) {
					aborted = true
					break
				}
				nii := ii
				nii.key_type = instantiate_type(c, ii.key_type, mapper)
				nii.value_type = instantiate_type(c, ii.value_type, mapper)
				member_builder_add_index_info(c, mb_mark, nii, true)
			}
		}
		member_builder_freeze(c, type_id, mb_mark)
		return
	}

	// Case 2: Deferred anonymous object / function / constructor type literal backed by `obj.decl`.
	if h.symbol == binder.SYMBOL_ID_NONE && obj.decl != binder.NODE_REF_NONE {
		f := binder.get_file(c.pb, obj.decl.file)
		if f == nil || int(obj.decl.node) >= len(f.nodes) {
			return
		}
		save_this := c.cur_this_type
		if obj.this_type != ct.TYPE_NONE {
			c.cur_this_type = obj.this_type
		}
		defer c.cur_this_type = save_this

		save_diags := c.diags
		c.diags = _decl_diags_for_file(c, obj.decl)
		defer c.diags = save_diags

		decl_file := obj.decl.file
		#partial switch d in f.nodes[obj.decl.node] {
		case ^ast.Ts_Type_Literal:
			if d != nil {
				mb_mark := member_builder_push(c, type_id)
				defer member_builder_pop(c, mb_mark)
				_populate_type_literal_signatures(c, decl_file, mb_mark, d, true)
				member_builder_freeze(c, type_id, mb_mark)
			}
		case ^ast.Ts_Function_Type:
			if d != nil {
				if c.diags != nil {
					_check_signature_params_no_initializers(c, decl_file, d.params)
				}
				sig_id := _build_signature_from_parts(
					c,
					decl_file,
					d.id,
					d.type_parameters,
					d.this_param,
					d.params,
					d.return_type,
					false,
					false,
					true,
				)
				single_sig := [1]ct.Sig_Id{sig_id}
				_ = ct.object_freeze_members(&c.store, type_id, nil, single_sig[:], nil, nil, nil)
			}
		case ^ast.Ts_Constructor_Type:
			if d != nil {
				if c.diags != nil {
					_check_signature_params_no_initializers(c, decl_file, d.params)
				}
				sig_id := _build_signature_from_parts(
					c,
					decl_file,
					d.id,
					d.type_parameters,
					nil,
					d.params,
					d.return_type,
					false,
					d.is_abstract,
					true,
				)
				single_sig := [1]ct.Sig_Id{sig_id}
				_ = ct.object_freeze_members(&c.store, type_id, nil, nil, single_sig[:], nil, nil)
			}
		}
		return
	}

	// Case 3: Interface or Class instance object backed by `h.symbol`.
	sym_id := h.symbol
	if sym_id == binder.SYMBOL_ID_NONE {
		return
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id))
	if sym == nil {
		return
	}

	this_t := obj.this_type if obj.this_type != ct.TYPE_NONE else type_id
	save_this := c.cur_this_type
	save_cls := c.cur_class_sym
	c.cur_this_type = this_t
	is_class_sym := .Class in sym.flags
	if is_class_sym {
		c.cur_class_sym = sym.id
	}
	defer {
		c.cur_this_type = save_this
		c.cur_class_sym = save_cls
	}

	// Defer unannotated class field initializers, getter bodies, and method return-type inference
	// until AFTER all own class members, merged interfaces, AND `extends` heritage members have
	// been populated on `type_id`. Zero stack zeroing for interfaces / non-class objects!
	deferred_class: _Deferred_Class_Inferences = ---
	if is_class_sym {
		deferred_class = {}
	}
	defer if is_class_sym {
		_deferred_class_inferences_destroy(&deferred_class)
	}

	// Populate own members + inherited heritage members in a single re-entrant builder frame
	// indexed by `type_id` (zero per-interface heap allocs, AND 100% live-visible to self-references
	// like `interface Foo { a: number; b: Foo["a"] }` while `.Members_Resolving` is active!).
	mb_mark := member_builder_push(c, type_id)
	defer member_builder_pop(c, mb_mark)

	if is_class_sym {
		cls_it := binder.symbol_decl_iter(c.pb, sym)
		for ref in binder.symbol_decl_next(&cls_it) {
			f := binder.get_file(c.pb, ref.file)
			if f == nil || int(ref.node) >= len(f.nodes) {
				continue
			}
			d, is_cls := f.nodes[ref.node].(^ast.Class_Node)
			if !is_cls || d == nil {
				continue
			}
			save_diags := c.diags
			c.diags = _decl_diags_for_file(c, ref)
			_populate_class_instance_members(c, ref.file, mb_mark, d, sym.id, &deferred_class)
			c.diags = save_diags
		}
	}
	decl_stack: [16]binder.Node_Ref = ---
	decls_buf, decls_heap := binder.symbol_collect_decls(c.pb, sym, decl_stack[:], c.heap_alloc)
	defer if decls_heap {
		delete(decls_buf, c.heap_alloc)
	}
	#reverse for ref in decls_buf {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		d, is_iface := f.nodes[ref.node].(^ast.Ts_Interface_Declaration)
		if !is_iface || d == nil || d.body == nil {
			continue
		}
		save_diags := c.diags
		c.diags = _decl_diags_for_file(c, ref)
		_populate_interface_body_signatures(c, ref.file, mb_mark, d)
		c.diags = save_diags
	}

	// Resolve heritage (`extends`) directly into `mb_mark` BEFORE freezing & inferring unannotated class bodies.
	_resolve_heritage_for_symbol(c, type_id, sym, &mb_mark)

	// Freeze own + inherited members into exact-sized immutable arena slices on `type_id`.
	member_builder_freeze(c, type_id, mb_mark)

	// Run deferred class property/getter/method/constructor-assigned body inference now that all own + inherited members exist.
	if is_class_sym && (len(deferred_class.props) > 0 || len(deferred_class.ctor_props) > 0 || len(deferred_class.getters) > 0 || len(deferred_class.methods) > 0) {
		_run_deferred_class_inferences(c, type_id, &deferred_class)
	}

	// TS2411: validate dynamic computed class instance members (e.g. `get [1 << 6]()`) against index signatures.
	if is_class_sym && c.diags != nil {
		if cls_obj := ct.store_object(&c.store, type_id); cls_obj != nil && len(ct.object_index_infos(&c.store, cls_obj)) > 0 {
			_check_dynamic_computed_class_members_index_compat(c, type_id, sym)
		}
	}

	// Validate declaration-merging invariants (TS2428 type-parameter list identity & TS2717/TS2687 property conflicts).
	// Fast O(1) skip for single-declaration symbols and when diagnostics are disabled.
	if binder.symbol_has_multiple_decls(sym) && (c.diags != nil || c.has_decl_diags) {
		skip_merged_check := false
		save_m_diags := c.diags
		if binder.symbol_has_decls(sym) {
			first_decl := binder.symbol_first_decl(sym)
			if c.cur_file != binder.FILE_ID_NONE && first_decl.file != c.cur_file &&
				(c.relater.call_depth > 0 || len(c.variance_cache.stack) > 0) {
				skip_merged_check = true
			} else {
				c.diags = _decl_diags_for_file(c, first_decl)
			}
		}
		if !skip_merged_check && c.diags != nil {
			save_rel_count := c.relater.relation_count
			c.relater.relation_count = 0
			_check_merged_type_declarations(c, type_id, sym)
			c.relater.relation_count = save_rel_count
		}
		c.diags = save_m_diags
	}
}

@(private = "file")
_Seen_Merged_Prop :: struct {
	type_id:  ct.Type_Id,
	optional: bool,
}

@(private = "file", cold)
_check_merged_type_declarations :: #force_no_inline proc(
	c: ^Checker,
	obj_id: ct.Type_Id,
	sym: ^binder.Check_Symbol,
) {
	type_decl_count := 0
	iface_decl_count := 0
	cls_decl_count := 0
	has_non_suppressed := false

	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		#partial switch d in f.nodes[ref.node] {
		case ^ast.Ts_Interface_Declaration:
			if d != nil {
				type_decl_count += 1
				iface_decl_count += 1
				if !_should_suppress_diags_for_file(c, ref.file) {
					has_non_suppressed = true
				}
			}
		case ^ast.Class_Node:
			if d != nil {
				type_decl_count += 1
				cls_decl_count += 1
				if !_should_suppress_diags_for_file(c, ref.file) {
					has_non_suppressed = true
				}
			}
		}
	}

	if !has_non_suppressed || type_decl_count <= 1 {
		return
	}

	_check_merged_type_param_lists(c, obj_id, sym)
	if iface_decl_count > 1 {
		_check_merged_interface_property_conflicts(c, sym)
	}
	if cls_decl_count > 0 && iface_decl_count > 0 {
		_check_merged_class_interface_modifier_conflicts(c, obj_id, sym)
	}
}

// TS2428: All merged declarations of a generic interface/class must have identical type parameters.
@(private = "file")
_check_merged_type_param_lists :: proc(
	c: ^Checker,
	obj_id: ct.Type_Id,
	sym: ^binder.Check_Symbol,
) {
	obj := ct.store_object(&c.store, obj_id)
	if obj == nil {
		return
	}
	target_params := ct.object_type_params(&c.store, obj)
	max_count := len(target_params)
	min_count := 0
	for tp, i in target_params {
		if tpd := ct.store_type_param(&c.store, tp); tpd == nil || tpd.default_type == ct.TYPE_NONE {
			min_count = i + 1
		}
	}

	identical := true
	chk_it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&chk_it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		tp_decl: ^ast.Ts_Type_Parameter_Declaration
		is_type_decl := false
		#partial switch d in f.nodes[ref.node] {
		case ^ast.Ts_Interface_Declaration:
			if d != nil {
				tp_decl = d.type_parameters
				is_type_decl = true
			}
		case ^ast.Class_Node:
			if d != nil {
				tp_decl = d.type_parameters
				is_type_decl = true
			}
		}
		if !is_type_decl {
			continue
		}

		src_count := len(tp_decl.params) if tp_decl != nil else 0
		if src_count < min_count || src_count > max_count {
			identical = false
			break
		}
		if tp_decl == nil {
			continue
		}

		save_diags := c.diags
		if _should_suppress_diags_for_file(c, ref.file) {
			c.diags = nil
		}
		for &param, i in tp_decl.params {
			target_tp := target_params[i]
			tpd := ct.store_type_param(&c.store, target_tp)
			if tpd == nil {
				continue
			}
			if param.name == nil || param.name.name != atom_str(c, tpd.name) {
				identical = false
				break
			}
			target_con := tpd.constraint
			if param.constraint != nil && target_con != ct.TYPE_NONE {
				src_con := get_type_from_type_node(c, ref.file, param.constraint)
				if src_con != ct.TYPE_ERROR && target_con != ct.TYPE_ERROR && !is_type_identical_to(c, src_con, target_con) {
					identical = false
					break
				}
			}
			// Re-fetch tpd in case resolving constraint grew store pools.
			tpd = ct.store_type_param(&c.store, target_tp)
			target_def := tpd.default_type if tpd != nil else ct.TYPE_NONE
			if param.default_type != nil && target_def != ct.TYPE_NONE {
				src_def := get_type_from_type_node(c, ref.file, param.default_type)
				if src_def != ct.TYPE_ERROR && target_def != ct.TYPE_ERROR && !is_type_identical_to(c, src_def, target_def) {
					identical = false
					break
				}
			}
		}
		c.diags = save_diags
		if !identical {
			break
		}
	}

	if !identical {
		sym_name := atom_str(c, sym.name)
		err_it := binder.symbol_decl_iter(c.pb, sym)
		for ref in binder.symbol_decl_next(&err_it) {
			f := binder.get_file(c.pb, ref.file)
			if f == nil || int(ref.node) >= len(f.nodes) {
				continue
			}
			span := sp.SPAN_NONE
			#partial switch d in f.nodes[ref.node] {
			case ^ast.Ts_Interface_Declaration:
				if d != nil {
					span = d.name.span if d.name != nil else d.span
				}
			case ^ast.Class_Node:
				if d != nil {
					span = d.name.span if d.name != nil else d.span
				}
			}
			if span != sp.SPAN_NONE {
				emit_diag(c, ref.file, span, diag.DIAG_T_INVALID_INTERFACE, "merged_type_params_mismatch", "", sym_name)
			}
		}
	}
}

// TS2717: Subsequent property declarations across merged interfaces must have identical types.
@(private = "file")
_check_merged_interface_property_conflicts :: proc(c: ^Checker, sym: ^binder.Check_Symbol) {
	seen, m_err := make(map[str.Atom]_Seen_Merged_Prop, 16, c.heap_alloc)
	if m_err != nil {
		return
	}
	defer delete(seen)

	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		d, is_iface := f.nodes[ref.node].(^ast.Ts_Interface_Declaration)
		if !is_iface || d == nil || d.body == nil {
			continue
		}
		save_diags := c.diags
		if _should_suppress_diags_for_file(c, ref.file) {
			c.diags = nil
		}
		body_members := _get_interface_body_members(c, ref.file, d.body)
		if d.body.lazy {
			_lazy_lib_enter(c, ref.file, d.id)
		}
		for mem_sig in body_members {
			s, is_prop := mem_sig.(^ast.Ts_Property_Signature)
			if !is_prop || s == nil {
				continue
			}
			key_atom, key_ok := _property_key_atom(c, ref.file, ast.ts_property_signature_key(s), s.computed)
			if !key_ok {
				continue
			}
			prop_t := get_type_from_type_annotation(c, ref.file, s.type_annotation)
			if prop_t == ct.TYPE_NONE {
				prop_t = ct.TYPE_ANY
			}
			if prev, exists := seen[key_atom]; exists {
				if prev.type_id != ct.TYPE_ERROR && prop_t != ct.TYPE_ERROR {
					is_symbol_ctor_compat := false
					if sym.parent == binder.SYMBOL_ID_NONE && str.interner_str(&c.pb.interner, sym.name) == "SymbolConstructor" {
						// TypeScript backwards-compat rule (typescript-go#1212): allow merging
						// `readonly` `symbol` and `unique symbol` properties on global `SymbolConstructor`.
						p_is_sym := (ct.store_flags(&c.store, prev.type_id) & ct.TYPE_FLAGS_ES_SYMBOL_LIKE) != {}
						c_is_sym := (ct.store_flags(&c.store, prop_t) & ct.TYPE_FLAGS_ES_SYMBOL_LIKE) != {}
						if s.readonly && p_is_sym && c_is_sym && prev.optional == s.optional {
							is_symbol_ctor_compat = true
						}
					}
					if !is_symbol_ctor_compat && (!is_type_identical_to(c, prev.type_id, prop_t) || prev.optional != s.optional) {
						emit_diag(
							c,
							ref.file,
							s.span,
							diag.DIAG_T_INVALID_INTERFACE,
							"interface_property_conflict",
							type_string(c, prev.type_id),
							type_string(c, prop_t),
						)
					}
				}
			} else {
				seen[key_atom] = _Seen_Merged_Prop{
					type_id  = prop_t,
					optional = s.optional,
				}
			}
		}
		if d.body.lazy {
			_lazy_lib_exit(c)
		}
		c.diags = save_diags
	}
}

@(private = "file")
_resolve_heritage_for_symbol :: proc(
	c: ^Checker,
	obj_id: ct.Type_Id,
	sym: ^binder.Check_Symbol,
	mb_mark: ^Member_Builder_Mark = nil,
) {
	// Check if sym is already in Heritage resolution stack -> circular base!
	for entry in c.resolution_stack {
		if entry.sym == sym.id && entry.kind == .Heritage {
			return
		}
	}
	_, _ = append(&c.resolution_stack, Resolution_Entry{sym = sym.id, kind = .Heritage})
	defer _ = pop(&c.resolution_stack)

	// Pass 1: Resolve `Class_Node` `extends` BEFORE any merged `Ts_Interface_Declaration` `extends`
	// so `object_base_types[0]` is ALWAYS the class's own runtime superclass (`super.foo()`, `super()`,
	// `override`, and static inheritance all observe the true superclass even when an `interface`
	// declaration appears earlier in the file!).
	if .Class in sym.flags {
		cls_it := binder.symbol_decl_iter(c.pb, sym)
		for ref in binder.symbol_decl_next(&cls_it) {
			f := binder.get_file(c.pb, ref.file)
			if f == nil || int(ref.node) >= len(f.nodes) {
				continue
			}
			d, is_cls := f.nodes[ref.node].(^ast.Class_Node)
			if !is_cls || d == nil || d.super_class == nil {
				continue
			}
			save_diags := c.diags
			if _should_suppress_diags_for_file(c, ref.file) {
				c.diags = nil
			}
			base_t := _resolve_heritage_expr_as_type(c, ref.file, d.id, d.super_class, d.super_type_arguments, sym.id, ast.expr_span(d.super_class), true)
			if base_t != ct.TYPE_NONE && base_t != ct.TYPE_ERROR {
				_merge_base_type_into_object(c, obj_id, base_t, 0, mb_mark)
			}
			c.diags = save_diags
		}
	}

	// Pass 2: Resolve merged `Ts_Interface_Declaration` `extends` clauses.
	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		d, is_iface := f.nodes[ref.node].(^ast.Ts_Interface_Declaration)
		if !is_iface || d == nil {
			continue
		}
		save_diags := c.diags
		c.diags = _decl_diags_for_file(c, ref)
		for ext in d.extends {
			if ext == nil {
				continue
			}
			base_t := _resolve_heritage_expr_as_type(c, ref.file, ext.id, ext.expression, ext.type_arguments, sym.id, ext.span)
			if base_t != ct.TYPE_NONE && base_t != ct.TYPE_ERROR {
				_merge_base_type_into_object(c, obj_id, base_t, 0, mb_mark)
			}
		}
		c.diags = save_diags
	}
}

@(private = "package", require_results)
_resolve_heritage_expr_as_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	context_node: syntax.Node_Id,
	expr: ast.Expr,
	type_args: ^ast.Ts_Type_Parameter_Instantiation,
	derived_sym: binder.Symbol_Id,
	span: sp.Span,
	is_class_extends: bool = false,
) -> ct.Type_Id {
	// Fast path: identifier or member chain referencing a named interface/class/type symbol.
	// Value-only symbols (e.g. mixin parameter `Base: TBase` where `TBase extends Constructor`)
	// fall through to value-expression evaluation below!
	if base_sym := _resolve_heritage_symbol(c, file_id, context_node, expr, is_class_extends); base_sym != binder.SYMBOL_ID_NONE {
		if resolved, ok := _resolve_alias(c, base_sym); ok {
			base_sym = resolved
		}
		base_sym = binder.get_canonical_symbol(c.pb, base_sym)
		bs := binder.get_symbol(c.pb, base_sym)
		if bs != nil && (bs.flags & (binder.SYMBOL_TYPE_MASK | {.Class, .Interface, .Type_Alias})) != {} {
			// Direct or indirect circular base check!
			if base_sym == derived_sym || _is_in_heritage_stack(c, base_sym) {
				emit_diag(c, file_id, span, diag.DIAG_T_CIRCULAR_BASE, "circular_base", "", atom_str(c, binder.get_symbol(c.pb, derived_sym).name))
				return ct.TYPE_ERROR
			}
			// Instantiate concrete or generic type aliases (e.g. `Omit<Base<T>, K>`, `Pick<Base, K>`,
			// `Partial<Base>`, `Readonly<Base>`, or intersection aliases `A & B`) directly!
			if .Type_Alias in bs.flags {
				return _instantiate_type_alias_with_args(c, file_id, bs, span, type_args)
			}
			base_decl := get_declared_type_of_symbol(c, base_sym)
			if base_decl == ct.TYPE_NONE || base_decl == ct.TYPE_ERROR {
				return ct.TYPE_ERROR
			}
			base_obj := ct.store_object(&c.store, base_decl)
			base_tparams := ct.object_type_params(&c.store, base_obj)
			if base_obj != nil && len(base_tparams) > 0 {
				tp_copy, _ := make([]ct.Type_Id, len(base_tparams), c.heap_alloc)
				defer delete(tp_copy, c.heap_alloc)
				copy(tp_copy, base_tparams)
				args, ok := _resolve_and_check_type_args(c, file_id, span, tp_copy, type_args)
				defer delete(args, c.heap_alloc)
				if !ok {
					return ct.TYPE_ERROR
				}
				inst, _ := ct.make_type_reference(&c.store, base_decl, args)
				return inst
			}
			return base_decl
		}
		// Unresolved import `.Alias` (missing module) in an interface `extends` clause:
		// do NOT fall through to value `check_expr` (stops spurious T3119 `type_only_import_as_value`
		// on `import type { Coords } from 'missing'; interface Pos extends Coords`).
		if !is_class_extends && bs != nil && (.Alias in bs.flags) {
			return ct.TYPE_ERROR
		}
	} else if !is_class_extends && _heritage_expr_has_unresolved_alias_root(c, file_id, context_node, expr) {
		return ct.TYPE_ERROR
	}

	// Fallback: evaluate `extends expr` as a value expression (including generic mixin `Base: TBase`,
	// intersection mixins `Mixin(ConcreteBase)`, or class expressions) and extract construct return type.
	ctor_t := check_expr(c, file_id, expr)
	eff_ctor := get_base_constraint_type(c, ctor_t) if ct.store_kind(&c.store, ctor_t) == .Type_Parameter else ctor_t
	eff_h := ct.store_header(&c.store, eff_ctor)
	if eff_h == nil {
		return ct.TYPE_NONE
	}
	if (eff_h.flags & {.Any, .Error_Flag, .Never, .Null}) != {} {
		return ct.TYPE_NONE
	}

	switch eff_h.kind {
	case .Object:
		ensure_object_members_resolved(c, eff_ctor)
		obj := ct.store_object(&c.store, eff_ctor)
		obj_ctors := ct.object_construct_sigs(&c.store, obj)
		if obj != nil && len(obj_ctors) > 0 {
			if sig := ct.store_signature(&c.store, obj_ctors[0]); sig != nil {
				return _instantiate_heritage_ctor_return(c, file_id, span, sig, type_args)
			}
		}
		if is_class_extends {
			emit_diag(c, file_id, span, diag.DIAG_T_NOT_CONSTRUCTABLE, "not_constructable_base", "constructor", type_string(c, ctor_t))
			return ct.TYPE_ERROR
		}
		return ct.TYPE_NONE

	case .Intersection:
		// Preserve ALL constructable layers of an intersection mixin constructor
		// (e.g. `typeof ConcreteBase & (abstract new (...args: any) => Mixin)` -> `ConcreteBase & Mixin`)!
		inter := ct.store_intersection(&c.store, eff_ctor)
		if inter != nil && len(inter.types) > 0 {
			m_stack: [8]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			rets_stack: [8]ct.Type_Id = ---
			rets_dyn: [dynamic]ct.Type_Id
			defer if rets_dyn.allocator.procedure != nil {
				delete(rets_dyn)
			}
			rets_len := 0
			has_permissive := false
			for m in members {
				em := get_base_constraint_type(c, m) if ct.store_kind(&c.store, m) == .Type_Parameter else m
				if (ct.store_flags(&c.store, em) & {.Any, .Error_Flag, .Never}) != {} {
					has_permissive = true
					continue
				}
				mbuf: _Sig_Buf
				_collect_signatures_buf(c, em, true, &mbuf)
				msigs := _sig_buf_slice(&mbuf)
				if len(msigs) > 0 {
					if sig := ct.store_signature(&c.store, msigs[0]); sig != nil && sig.return_type != ct.TYPE_NONE {
						rt := _instantiate_heritage_ctor_return(c, file_id, span, sig, type_args)
						if rt != ct.TYPE_NONE && rt != ct.TYPE_ERROR {
							if rets_dyn.allocator.procedure == nil {
								if rets_len < len(rets_stack) {
									rets_stack[rets_len] = rt
									rets_len += 1
								} else {
									rets_dyn, _ = make([dynamic]ct.Type_Id, rets_len, rets_len * 2, c.heap_alloc)
									copy(rets_dyn[:], rets_stack[:rets_len])
									_, _ = append(&rets_dyn, rt)
								}
							} else {
								_, _ = append(&rets_dyn, rt)
							}
						}
					}
				}
				_sig_buf_destroy(&mbuf)
			}
			rets := rets_dyn[:] if rets_dyn.allocator.procedure != nil else rets_stack[:rets_len]
			if len(rets) == 1 {
				return rets[0]
			}
			if len(rets) > 1 {
				combined, _ := ct.make_intersection(&c.store, rets)
				return combined
			}
			if has_permissive {
				return ct.TYPE_NONE
			}
		}
		if is_class_extends {
			emit_diag(c, file_id, span, diag.DIAG_T_NOT_CONSTRUCTABLE, "not_constructable_base", "constructor", type_string(c, ctor_t))
			return ct.TYPE_ERROR
		}
		return ct.TYPE_NONE

	case .Intrinsic, .Literal, .Unique_Symbol, .Tuple, .Type_Parameter, .Union, .Index, .Indexed_Access, .Conditional, .Mapped, .Template_Literal, .String_Mapping, .Substitution:
		sbuf: _Sig_Buf
		defer _sig_buf_destroy(&sbuf)
		_collect_signatures_buf(c, eff_ctor, true, &sbuf)
		sigs := _sig_buf_slice(&sbuf)
		if len(sigs) > 0 {
			if sig := ct.store_signature(&c.store, sigs[0]); sig != nil {
				return _instantiate_heritage_ctor_return(c, file_id, span, sig, type_args)
			}
		}
		if is_class_extends {
			// Allow unions whose every constituent is constructable or null/any/error/never.
			allow_union := false
			if eff_h.kind == .Union {
				if u := ct.store_union(&c.store, eff_ctor); u != nil && len(u.types) > 0 {
					all_ok := true
					for m in u.types {
						mf := ct.store_flags(&c.store, m)
						if (mf & {.Any, .Error_Flag, .Never, .Null}) != {} {
							continue
						}
						ubuf: _Sig_Buf
						_collect_signatures_buf(c, m, true, &ubuf)
						has_c := len(_sig_buf_slice(&ubuf)) > 0
						_sig_buf_destroy(&ubuf)
						if !has_c {
							all_ok = false
							break
						}
					}
					allow_union = all_ok
				}
			}
			if !allow_union {
				emit_diag(c, file_id, span, diag.DIAG_T_NOT_CONSTRUCTABLE, "not_constructable_base", "constructor", type_string(c, ctor_t))
				return ct.TYPE_ERROR
			}
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_instantiate_heritage_ctor_return :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	sig: ^ct.Signature,
	type_args: ^ast.Ts_Type_Parameter_Instantiation,
) -> ct.Type_Id {
	if sig == nil {
		return ct.TYPE_NONE
	}
	ret_t := sig.return_type
	if type_args != nil && len(type_args.params) > 0 && len(sig.type_params) > 0 {
		tp_copy, _ := make([]ct.Type_Id, len(sig.type_params), c.heap_alloc)
		defer delete(tp_copy, c.heap_alloc)
		copy(tp_copy, sig.type_params)
		args, ok := _resolve_and_check_type_args(c, file_id, span, tp_copy, type_args)
		defer delete(args, c.heap_alloc)
		if ok {
			if mapper, m_err := ct.make_array_mapper(&c.store, tp_copy, args); m_err == nil && mapper != ct.MAPPER_ID_NONE {
				return instantiate_type(c, ret_t, mapper)
			}
		}
	}
	return ret_t
}

@(private = "file", require_results)
_heritage_expr_has_unresolved_alias_root :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	context_node: syntax.Node_Id,
	expr: ast.Expr,
) -> bool {
	cur := ast.expr_without_parens(expr)
	for _ in 0 ..< 32 {
		#partial switch e in cur {
		case ^ast.Static_Member_Expr:
			if e == nil {
				return false
			}
			cur = ast.expr_without_parens(e.object)
		case ^ast.Ident_Ref:
			if e == nil {
				return false
			}
			atom, ok := lookup_pb_atom(c, e.name)
			if !ok {
				return false
			}
			root_sym := binder.resolve_name(
				c.pb,
				file_id,
				context_node,
				atom,
				binder.SYMBOL_TYPE_MASK | binder.SYMBOL_NAMESPACE_MASK | {.Alias},
			)
			if root_sym == binder.SYMBOL_ID_NONE {
				return false
			}
			rs := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, root_sym))
			return _is_unresolved_or_shorthand_alias_symbol(c, rs)
		case:
			return false
		}
	}
	return false
}

@(private = "file", require_results)
_resolve_heritage_symbol :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	context_node: syntax.Node_Id,
	expr: ast.Expr,
	is_class_extends: bool,
	is_qualifier: bool = false,
) -> binder.Symbol_Id {
	#partial switch e in expr {
	case ^ast.Ident_Ref:
		if e == nil {
			return binder.SYMBOL_ID_NONE
		}
		atom, ok := lookup_pb_atom(c, e.name)
		if !ok {
			return binder.SYMBOL_ID_NONE
		}
		meaning := binder.SYMBOL_TYPE_MASK | binder.SYMBOL_VALUE_MASK | binder.SYMBOL_NAMESPACE_MASK | {.Alias}
		if !is_class_extends {
			meaning = (binder.SYMBOL_NAMESPACE_MASK | {.Alias}) if is_qualifier else (binder.SYMBOL_TYPE_MASK | binder.SYMBOL_NAMESPACE_MASK | {.Alias})
		}
		return binder.resolve_name(
			c.pb,
			file_id,
			context_node,
			atom,
			meaning,
		)
	case ^ast.Static_Member_Expr:
		if e == nil {
			return binder.SYMBOL_ID_NONE
		}
		left_sym := _resolve_heritage_symbol(c, file_id, context_node, e.object, is_class_extends, true)
		if left_sym != binder.SYMBOL_ID_NONE {
			if resolved, ok := _resolve_alias(c, left_sym); ok {
				left_sym = resolved
			}
			ls := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, left_sym))
			if ls != nil && ls.exports != binder.SYMBOL_TABLE_ID_NONE {
				ratom, ok := lookup_pb_atom(c, e.property.name)
				if !ok {
					return binder.SYMBOL_ID_NONE
				}
				if mem, found := binder.symbol_table_pool_get(&c.pb.tables, ls.exports, ratom); found {
					return binder.get_canonical_symbol(c.pb, mem)
				}
				return binder.SYMBOL_ID_NONE
			}
		}
		// Resolve `extends globalThis.<TypeName>` (e.g. `interface Foo extends globalThis.ResponseInit`)
		// when `globalThis` is not shadowed by a local namespace/module.
		if lid, is_id := e.object.(^ast.Ident_Ref); is_id && lid != nil && lid.name == "globalThis" {
			if ratom, ok := lookup_pb_atom(c, e.property.name); ok {
				if g_sym, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, ratom); found {
					return binder.get_canonical_symbol(c.pb, g_sym)
				}
			}
		}
	}
	return binder.SYMBOL_ID_NONE
}

@(private = "package", require_results)
_is_in_heritage_stack :: proc "contextless" (c: ^Checker, sym: binder.Symbol_Id) -> bool {
	for e in c.resolution_stack {
		if e.sym == sym && e.kind == .Heritage {
			return true
		}
	}
	return false
}

@(private = "file")
_merge_base_type_into_object :: proc(
	c: ^Checker,
	dst_id, base_id: ct.Type_Id,
	depth: int = 0,
	mb_mark: ^Member_Builder_Mark = nil,
	intersect_inherited: bool = false,
) {
	if depth >= 16 || dst_id == base_id || base_id == ct.TYPE_NONE || base_id == ct.TYPE_ERROR {
		return
	}
	bk := ct.store_kind(&c.store, base_id)
	if bk == .Substitution {
		if sub := ct.store_substitution(&c.store, base_id); sub != nil && sub.base_type != ct.TYPE_NONE && sub.base_type != base_id {
			_merge_base_type_into_object(c, dst_id, sub.base_type, depth + 1, mb_mark, intersect_inherited)
		}
		return
	}
	if bk == .Mapped {
		resolved := eval_mapped_type(c, base_id)
		if resolved != base_id && resolved != ct.TYPE_NONE && resolved != ct.TYPE_ERROR {
			_merge_base_type_into_object(c, dst_id, resolved, depth + 1, mb_mark, intersect_inherited)
		}
		return
	}
	if bk == .Intersection {
		if inter := ct.store_intersection(&c.store, base_id); inter != nil && len(inter.types) > 0 {
			m_stack: [8]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			for m in members {
				_merge_base_type_into_object(c, dst_id, m, depth + 1, mb_mark, true)
			}
		}
		return
	}
	if bk != .Object {
		return
	}

	// If `base_id` is a generic Type_Reference (e.g. `class Sub extends Box<number>`) and `dst`
	// has a polymorphic `this_type`, instantiate directly from `base.target` mapping
	// `[type_params -> type_args, target_this_types -> dst.this_type]` WITHOUT eagerly resolving
	// `base_id` first — eliminates double heritage instantiation!
	base_h := ct.store_header(&c.store, base_id)
	base_has_h := base_h != nil
	base_is_ref := base_has_h && (.Reference in base_h.object_flags)
	dst_this := ct.store_object(&c.store, dst_id).this_type
	src_obj_id := base_id
	inherit_mapper := ct.MAPPER_ID_NONE

	if base_is_ref && dst_this != ct.TYPE_NONE {
		ref_obj := ct.store_object(&c.store, base_id)
		if ref_obj != nil && ref_obj.target != ct.TYPE_NONE {
			target := ref_obj.target
			ensure_object_members_resolved(c, target)
			tobj := ct.store_object(&c.store, target)
			ref_obj = ct.store_object(&c.store, base_id)
			if tobj != nil && ref_obj != nil {
				this_tps: [dynamic; 32]ct.Type_Id
				_collect_hierarchy_this_types_wide(c, target, &this_tps)
				if len(this_tps) > 0 {
					t_tparams := ct.object_type_params(&c.store, tobj)
					r_targs := ct.object_type_args(&c.store, ref_obj)
					src_obj_id = target
					total := len(t_tparams) + len(this_tps)
					srcs_stack: [32]ct.Type_Id = ---
					tgts_stack: [32]ct.Type_Id = ---
					srcs, srcs_heap := _stack_or_heap_alloc(ct.Type_Id, srcs_stack[:], total, c.heap_alloc)
					tgts, tgts_heap := _stack_or_heap_alloc(ct.Type_Id, tgts_stack[:], total, c.heap_alloc)
					defer {
						if srcs_heap {
							delete(srcs, c.heap_alloc)
						}
						if tgts_heap {
							delete(tgts, c.heap_alloc)
						}
					}
					if len(srcs) != total || len(tgts) != total {
						c.oom = true
						return
					}
					n_tp := min(len(t_tparams), len(r_targs))
					for i in 0 ..< n_tp {
						srcs[i] = t_tparams[i]
						tgts[i] = r_targs[i]
					}
					w_idx := n_tp
					for tp in this_tps {
						srcs[w_idx] = tp
						tgts[w_idx] = dst_this
						w_idx += 1
					}
					inherit_mapper, _ = ct.make_array_mapper(&c.store, srcs[:w_idx], tgts[:w_idx])
				}
			}
		}
	}

	if src_obj_id == base_id {
		ensure_object_members_resolved(c, base_id)
		// Also rebind polymorphic `this_type`s inherited from non-generic base classes/interfaces
		// (`interface ZodUUID extends ZodString`), ONLY when `base_id` actually mentions a `this_type`!
		if dst_this != ct.TYPE_NONE && base_has_h && !base_is_ref &&
			_object_has_polymorphic_this(c, base_id) {
			this_tps: [dynamic; 32]ct.Type_Id
			_collect_hierarchy_this_types_wide(c, base_id, &this_tps)
			if len(this_tps) > 0 && !(len(this_tps) == 1 && this_tps[0] == dst_this) {
				tgts: [32]ct.Type_Id = ---
				for i in 0 ..< len(this_tps) {
					tgts[i] = dst_this
				}
				inherit_mapper, _ = ct.make_array_mapper(&c.store, this_tps[:], tgts[:len(this_tps)])
			}
		}
	}

	// If `src_obj_id` (or `base_id` / its generic target for a `Type_Reference`) is still
	// mid-resolution on the active stack (or awaits a pending base merge), defer a follow-up
	// merge once it completes so no properties/inherited bases are ever lost!
	bh_check := ct.store_header(&c.store, src_obj_id)
	base_incomplete := (bh_check != nil && (.Members_Resolving in bh_check.object_flags)) ||
		(len(c.pending_heritage_merges) > 0 && _has_pending_heritage_dst(c, src_obj_id))
	if !base_incomplete && src_obj_id == base_id && bh_check != nil && (.Reference in bh_check.object_flags) {
		if ref_target := _ref_target_of(c, base_id); ref_target != ct.TYPE_NONE {
			if th := ct.store_header(&c.store, ref_target); th != nil && (.Members_Resolving in th.object_flags) {
				base_incomplete = true
			} else if len(c.pending_heritage_merges) > 0 && _has_pending_heritage_dst(c, ref_target) {
				base_incomplete = true
			}
		}
	}
	if base_incomplete {
		dup := false
		for entry in c.pending_heritage_merges {
			if entry.dst == dst_id && entry.base == base_id {
				dup = true
				break
			}
		}
		if !dup {
			_, _ = append(&c.pending_heritage_merges, Pending_Heritage_Merge{dst = dst_id, base = base_id})
		}
	}

	if mb_mark != nil {
		member_builder_add_base_type(c, mb_mark^, base_id, true)
	} else {
		_ = ct.object_add_base_type(&c.store, dst_id, base_id, true)
	}

	base := ct.store_object(&c.store, src_obj_id)
	if base == nil {
		return
	}

	// Snapshot base members (store could grow during instantiation / add_prop).
	props_stack: [16]ct.Prop_Info = ---
	props_snap, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, base), props_stack[:], c.heap_alloc)
	defer if props_heap {
		delete(props_snap, c.heap_alloc)
	}

	calls_stack: [8]ct.Sig_Id = ---
	calls_snap, calls_heap := _stack_or_heap_copy(ct.object_call_sigs(&c.store, base), calls_stack[:], c.heap_alloc)
	defer if calls_heap {
		delete(calls_snap, c.heap_alloc)
	}

	ctors_stack: [8]ct.Sig_Id = ---
	ctors_snap, ctors_heap := _stack_or_heap_copy(ct.object_construct_sigs(&c.store, base), ctors_stack[:], c.heap_alloc)
	defer if ctors_heap {
		delete(ctors_snap, c.heap_alloc)
	}

	idx_stack: [4]ct.Index_Info = ---
	idx_snap, idx_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, base), idx_stack[:], c.heap_alloc)
	defer if idx_heap {
		delete(idx_snap, c.heap_alloc)
	}

	if mb_mark != nil {
		for p in props_snap {
			if existing, exists := member_builder_find_prop(c, mb_mark^, p.name); !exists {
				inherited := p
				inherited.flags += {.Inherited}
				if inherit_mapper != ct.MAPPER_ID_NONE {
					inherited.type_id = _rebind_instantiated_callable_tparams(c, instantiate_type(c, p.type_id, inherit_mapper), inherit_mapper)
					if p.write_type_id != ct.TYPE_NONE {
						inherited.write_type_id = instantiate_type(c, p.write_type_id, inherit_mapper)
					}
				}
				member_builder_push_prop_unique(c, inherited)
			} else if intersect_inherited && existing != nil && (.Inherited in existing.flags) {
				prev_t := existing.type_id
				inst_t := p.type_id
				if inherit_mapper != ct.MAPPER_ID_NONE {
					inst_t = _rebind_instantiated_callable_tparams(c, instantiate_type(c, p.type_id, inherit_mapper), inherit_mapper)
				}
				merged_t := prev_t
				if inst_t != prev_t {
					pair := [2]ct.Type_Id{prev_t, inst_t}
					merged_t = make_reduced_intersection(c, pair[:])
				}
				// Re-lookup after instantiation/intersection so pointer cannot be stale.
				if cur, cur_ok := member_builder_find_prop(c, mb_mark^, p.name); cur_ok && cur != nil {
					if .Optional not_in p.flags {
						cur.flags -= {.Optional}
					}
					cur.type_id = merged_t
				}
			}
		}
		for sid in calls_snap {
			ns := _rebind_instantiated_sig_tparams(c, instantiate_signature(c, sid, inherit_mapper), inherit_mapper) if inherit_mapper != ct.MAPPER_ID_NONE else sid
			member_builder_add_call_sig(c, mb_mark^, ns, true)
		}
		for sid in ctors_snap {
			ns := _rebind_instantiated_sig_tparams(c, instantiate_signature(c, sid, inherit_mapper), inherit_mapper) if inherit_mapper != ct.MAPPER_ID_NONE else sid
			member_builder_add_construct_sig(c, mb_mark^, ns, true)
		}
		for ii in idx_snap {
			nii := ii
			if inherit_mapper != ct.MAPPER_ID_NONE {
				nii.key_type = instantiate_type(c, ii.key_type, inherit_mapper)
				nii.value_type = instantiate_type(c, ii.value_type, inherit_mapper)
			}
			member_builder_add_index_info(c, mb_mark^, nii, true)
		}
		return
	}

	// Replayed deferred heritage merge adds members after initial freeze; invalidate cached
	// polymorphic-this bit so the next check reflects newly inherited members.
	if dh := ct.store_header(&c.store, dst_id); dh != nil {
		dh.object_flags -= {.Polymorphic_This_Checked, .Has_Polymorphic_This}
	}

	for p in props_snap {
		dst := ct.store_object(&c.store, dst_id)
		if existing, exists := ct.object_find_prop(&c.store, dst, p.name); !exists {
			inherited := p
			inherited.flags += {.Inherited}
			if inherit_mapper != ct.MAPPER_ID_NONE {
				inherited.type_id = _rebind_instantiated_callable_tparams(c, instantiate_type(c, p.type_id, inherit_mapper), inherit_mapper)
				if p.write_type_id != ct.TYPE_NONE {
					inherited.write_type_id = instantiate_type(c, p.write_type_id, inherit_mapper)
				}
			}
			_ = ct.object_add_prop(&c.store, dst_id, inherited)
		} else if intersect_inherited && existing != nil && (.Inherited in existing.flags) {
			prev_t := existing.type_id
			inst_t := p.type_id
			if inherit_mapper != ct.MAPPER_ID_NONE {
				inst_t = _rebind_instantiated_callable_tparams(c, instantiate_type(c, p.type_id, inherit_mapper), inherit_mapper)
			}
			merged_t := prev_t
			if inst_t != prev_t {
				pair := [2]ct.Type_Id{prev_t, inst_t}
				merged_t = make_reduced_intersection(c, pair[:])
			}
			// Re-lookup after instantiation/intersection so pointer cannot be stale.
			dst_after := ct.store_object(&c.store, dst_id)
			if cur, cur_ok := ct.object_find_prop(&c.store, dst_after, p.name); cur_ok && cur != nil {
				if .Optional not_in p.flags {
					cur.flags -= {.Optional}
				}
				cur.type_id = merged_t
			}
		}
	}
	for sid in calls_snap {
		ns := _rebind_instantiated_sig_tparams(c, instantiate_signature(c, sid, inherit_mapper), inherit_mapper) if inherit_mapper != ct.MAPPER_ID_NONE else sid
		_ = ct.object_add_call_sig(&c.store, dst_id, ns, true)
	}
	for sid in ctors_snap {
		ns := _rebind_instantiated_sig_tparams(c, instantiate_signature(c, sid, inherit_mapper), inherit_mapper) if inherit_mapper != ct.MAPPER_ID_NONE else sid
		_ = ct.object_add_construct_sig(&c.store, dst_id, ns, true)
	}
	for ii in idx_snap {
		nii := ii
		if inherit_mapper != ct.MAPPER_ID_NONE {
			nii.key_type = instantiate_type(c, ii.key_type, inherit_mapper)
			nii.value_type = instantiate_type(c, ii.value_type, inherit_mapper)
		}
		_ = ct.object_add_index_info(&c.store, dst_id, nii, true)
	}
}

@(private = "package")
_check_signature_params_no_initializers :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	params: ^ast.Formal_Parameters,
) {
	if params == nil || c.diags == nil || _is_js_file_id(c, file_id) {
		return
	}
	for &p in params.items {
		if p.initializer != nil {
			emit_diag(c, file_id, p.span, diag.DIAG_T_INVALID_TYPE_ANNOTATION, "param_initializer_not_allowed")
		}
	}
}

@(private = "package")
_check_fn_explicit_return_rules :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn: ^ast.Function_Node,
	sig_id: ct.Sig_Id,
) {
	if fn == nil || fn.return_type == nil || c.diags == nil || _is_js_file_id(c, file_id) {
		return
	}
	sig := ct.store_signature(&c.store, sig_id)
	if sig == nil {
		return
	}
	ret_t := sig.return_type
	// TS2505: A generator cannot have a 'void' type annotation.
	if (.Generator in fn.flags) && ret_t == ct.TYPE_VOID {
		emit_diag(c, file_id, fn.span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "generator_void_return", "Generator", "void")
		return
	}
	// TS1064: The return type of an async function or method must be the global Promise<T> type.
	if (.Async in fn.flags) && (.Generator not_in fn.flags) && ret_t != ct.TYPE_NONE && ret_t != ct.TYPE_ANY && ret_t != ct.TYPE_ERROR {
		_ensure_globals_cached(c)
		if c.global_promise_sym != binder.SYMBOL_ID_NONE {
			if rh := ct.store_header(&c.store, ret_t); rh != nil && rh.kind == .Object && rh.symbol != c.global_promise_sym {
				// Only flag explicit qualified or non-Promise class/interface returns (never type-alias wrappers of Promise,
				// which already resolve to `rh.symbol == c.global_promise_sym`).
				if (.Class in rh.object_flags) || (.Interface in rh.object_flags) || (.Reference in rh.object_flags) {
					emit_diag(c, file_id, fn.span, diag.DIAG_T_ASYNC_RETURN_NOT_PROMISE, "async_return_not_promise", "Promise<T>", type_string(c, ret_t))
				}
			}
		}
	}
}

// Collect enclosing outer type parameters (outer-to-inner) for a class expression nested inside
// generic functions / arrows / classes so generic instantiation substitutes captured outer params!
@(private = "file", require_results)
_collect_enclosing_type_params :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	start_node: syntax.Node_Id,
	stack_buf: []ct.Type_Id,
) -> (res: []ct.Type_Id, heap: bool) {
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(start_node) >= len(f.parents) {
		return nil, false
	}

	// Collect ancestor Ts_Type_Parameter_Declaration pointers (inner-to-outer), then emit outer-to-inner.
	decls_buf: [8]^ast.Ts_Type_Parameter_Declaration = ---
	decl_count := 0
	cur := f.parents[start_node]
	for _ in 0 ..< 64 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			break
		}
		tp_decl: ^ast.Ts_Type_Parameter_Declaration
		#partial switch n in f.nodes[cur] {
		case ^ast.Function_Node:
			if n != nil { tp_decl = n.type_parameters }
		case ^ast.Arrow_Function_Expr:
			if n != nil { tp_decl = n.type_parameters }
		case ^ast.Class_Node:
			if n != nil { tp_decl = n.type_parameters }
		}
		if tp_decl != nil && len(tp_decl.params) > 0 && decl_count < len(decls_buf) {
			decls_buf[decl_count] = tp_decl
			decl_count += 1
		}
		cur = f.parents[cur]
	}
	if decl_count == 0 {
		return nil, false
	}

	total := 0
	for i in 0 ..< decl_count {
		total += len(decls_buf[i].params)
	}
	out, is_heap := _stack_or_heap_alloc(ct.Type_Id, stack_buf, total, c.heap_alloc)
	if len(out) != total {
		return nil, false
	}
	w := 0
	for i := decl_count - 1; i >= 0; i -= 1 {
		for &tp in decls_buf[i].params {
			psym := _node_symbol(c, file_id, tp.id)
			tid := ct.TYPE_NONE
			if psym != binder.SYMBOL_ID_NONE && int(psym) < len(c.declared_types) {
				tid = c.declared_types[psym]
				if tid == ct.TYPE_NONE {
					tid = get_declared_type_of_symbol(c, psym)
				}
			}
			if tid != ct.TYPE_NONE && tid != ct.TYPE_ERROR {
				out[w] = tid
				w += 1
			}
		}
	}
	return out[:w], is_heap
}

// Validate TS7010 (implicit any return on signature), TS2386 (method overload optionality mismatch),
// and TS2371 (parameter initializers on non-implementation signatures) across interface / type-literal members.
@(private = "package")
_check_ts_signature_list_rules :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sigs: []ast.Ts_Signature,
) {
	if c.diags == nil || _is_js_file_id(c, file_id) || len(sigs) == 0 {
		return
	}
	is_decl_file := _is_declaration_file(c, file_id)
	_Seen_Method_Opt :: struct {
		name:     str.Atom,
		optional: bool,
	}
	seen_buf: [16]_Seen_Method_Opt = ---
	seen_len := 0

	for sig in sigs {
		#partial switch s in sig {
		case ^ast.Ts_Method_Signature:
			if s == nil {
				continue
			}
			_check_signature_params_no_initializers(c, file_id, s.params)
			if c.opts.no_implicit_any && !is_decl_file && s.kind != .Set && s.return_type == nil {
				emit_diag(c, file_id, s.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_return", "type annotation", "")
			}
			if s.kind == .Method {
				if key_atom, key_ok := _property_key_atom(c, file_id, s.key, s.computed); key_ok {
					found_prev := false
					for i in 0 ..< seen_len {
						if seen_buf[i].name == key_atom {
							found_prev = true
							if seen_buf[i].optional != s.optional {
								emit_diag(c, file_id, s.span, diag.DIAG_T_OVERLOAD_INCOMPATIBLE, "overload_optionality_mismatch", "", atom_str(c, key_atom))
							}
							break
						}
					}
					if !found_prev && seen_len < len(seen_buf) {
						seen_buf[seen_len] = _Seen_Method_Opt{name = key_atom, optional = s.optional}
						seen_len += 1
					}
				}
			}

		case ^ast.Ts_Call_Signature_Declaration:
			if s == nil {
				continue
			}
			_check_signature_params_no_initializers(c, file_id, s.params)
			if c.opts.no_implicit_any && !is_decl_file && s.return_type == nil {
				emit_diag(c, file_id, s.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_return", "type annotation", "")
			}

		case ^ast.Ts_Construct_Signature_Declaration:
			if s == nil {
				continue
			}
			_check_signature_params_no_initializers(c, file_id, s.params)
			if c.opts.no_implicit_any && !is_decl_file && s.return_type == nil {
				emit_diag(c, file_id, s.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_return", "type annotation", "")
			}
		}
	}
}

// TS2687: When a class merges with an interface, `private`/`protected` class members conflict
// with matching `public` interface declarations.
@(private = "file")
_check_merged_class_interface_modifier_conflicts :: proc(
	c: ^Checker,
	obj_id: ct.Type_Id,
	sym: ^binder.Check_Symbol,
) {
	if c.diags == nil || obj_id == ct.TYPE_NONE {
		return
	}
	non_public_stack: [32]str.Atom = ---
	non_public_len := 0
	cls_it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&cls_it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		cls, is_cls := f.nodes[ref.node].(^ast.Class_Node)
		if !is_cls || cls == nil || cls.body == nil {
			continue
		}
		for elem in cls.body.body {
			acc := ast.Ts_Accessibility.None
			key: ast.Property_Key
			computed := false
			#partial switch el in elem {
			case ^ast.Property_Definition:
				if el != nil && (.Static not_in el.flags) {
					acc = el.accessibility
					key = el.key
					computed = .Computed in el.flags
				}
			case ^ast.Accessor_Property:
				if el != nil && (.Static not_in el.flags) {
					acc = el.accessibility
					key = el.key
					computed = .Computed in el.flags
				}
			case ^ast.Method_Definition:
				if el != nil && (.Static not_in el.flags) && el.kind != .Constructor {
					acc = el.accessibility
					key = el.key
					computed = .Computed in el.flags
				}
			}
			if acc != .Private && acc != .Protected {
				continue
			}
			if key_atom, ok := _property_key_atom(c, ref.file, key, computed); ok && non_public_len < len(non_public_stack) {
				non_public_stack[non_public_len] = key_atom
				non_public_len += 1
			}
		}
	}
	if non_public_len == 0 {
		return
	}

	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		d, is_iface := f.nodes[ref.node].(^ast.Ts_Interface_Declaration)
		if !is_iface || d == nil || d.body == nil || _should_suppress_diags_for_file(c, ref.file) {
			continue
		}
		body_members := _get_interface_body_members(c, ref.file, d.body)
		if d.body.lazy {
			_lazy_lib_enter(c, ref.file, d.id)
		}
		for mem_sig in body_members {
			key_atom := str.ATOM_NONE
			key_ok := false
			err_span := sp.SPAN_NONE
			#partial switch s in mem_sig {
			case ^ast.Ts_Property_Signature:
				if s != nil {
					key_atom, key_ok = _property_key_atom(c, ref.file, ast.ts_property_signature_key(s), s.computed)
					err_span = s.span
				}
			case ^ast.Ts_Method_Signature:
				if s != nil {
					key_atom, key_ok = _property_key_atom(c, ref.file, s.key, s.computed)
					err_span = s.span
				}
			}
			if !key_ok {
				continue
			}
			for i in 0 ..< non_public_len {
				if non_public_stack[i] == key_atom {
					emit_diag(c, ref.file, err_span, diag.DIAG_T_INVALID_MODIFIER, "merged_member_modifier_conflict", "public", atom_str(c, key_atom))
					break
				}
			}
		}
		if d.body.lazy {
			_lazy_lib_exit(c)
		}
	}
}

