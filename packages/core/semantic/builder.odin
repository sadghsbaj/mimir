#+vet explicit-allocators
#+private
package semantic

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "mimir:ast"
import "mimir:cfg"
import "mimir:diag"
import "mimir:ecmascript"
import "mimir:source"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"

// Flat entry in the unresolved-reference vector resolved in a single walk-up pass.
Pending_Unresolved :: struct {
	name:            str.Atom,
	ref_id:          syntax.Reference_Id,
	lookup_scope_id: syntax.Scope_Id,
}

Module_Instance_State :: enum u8 {
	Non_Instantiated = 0,
	Instantiated     = 1,
	Const_Enum_Only  = 2,
}

// Hard OS-stack recursion cap for non-spine nested traversal in semantic analysis.
@(private = "file")
SEMANTIC_MAX_VISIT_DEPTH :: u32(1024)

// Switch left-spine chains (member/call/binary/logical/paren) from direct recursion to
// heap-spillable iterative traversal once visit_depth reaches this threshold, keeping
// normal real-world code on the zero-overhead recursive fast path while bounding OS stack.
@(private = "file")
SEMANTIC_ITER_CHAIN_DEPTH :: u32(64)

Semantic_Builder :: struct {
	sem:                       Semantic,
	bag:                       ^diag.Diag_Bag,
	opts:                      Semantic_Options,
	allocator:                 mem.Allocator,

	// Feature gates derived from opts + Source_Descriptor
	is_script:                 bool,
	check_syntax:              bool,
	build_nodes:               bool,
	build_cfg:                 bool,
	track_leaves:              bool,
	build_class_table:         bool,
	eval_enums:                bool,
	had_errors:                bool,

	// Hot traversal state
	current_scope_id:          syntax.Scope_Id,
	current_reference_flags:   syntax.Reference_Flags,
	formal_parameter_excludes: syntax.Symbol_Flags,
	ambient_depth:             u32,
	visit_depth:               u32,
	catch_body_scope_id:       syntax.Scope_Id,
	atom_arguments:            str.Atom,
	max_special_atom:          str.Atom,
	strict_reserved_mask:      u32,
	checked_ident_mask:        u32,

	// Scratch structures (freed/reclaimed at end of analyze)
	ancestry:                  Ancestry_Stack,
	unresolved_refs:           [dynamic]Pending_Unresolved,
	hoisting_vars:             map[u64]syntax.Symbol_Id,
	module_instance_cache:     map[rawptr]Module_Instance_State,
	seen_class_elems:          map[_Class_Elem_Key][2]u32,
	has_seen_class_elems:      bool,
	labels:                    Label_Builder,
	cfg_builder:               cfg.Builder,
}

// Lightweight stack-backed scratch allocator for transient CFG/label/ancestry stacks.
// Serves small transient stacks from a stack buffer (0 persistent arena bytes, 0 context.allocator
// calls) and falls back cleanly to the caller's allocator for unusually deep nesting.
_Stack_Scratch_State :: struct {
	buf:      []u8,
	offset:   int,
	fallback: mem.Allocator,
}

@(require_results)
_stack_scratch_allocator :: proc "contextless" (s: ^_Stack_Scratch_State) -> mem.Allocator {
	return mem.Allocator{
		procedure = _stack_scratch_alloc_proc,
		data      = s,
	}
}

@(private = "file")
_stack_scratch_alloc_proc :: proc(
	allocator_data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	s := (^_Stack_Scratch_State)(allocator_data)
	base := uintptr(raw_data(s.buf))
	end := base + uintptr(len(s.buf))

	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if size <= 0 {
			return nil, nil
		}
		eff_align := uintptr(max(alignment, 1))
		cur_addr := base + uintptr(s.offset)
		aligned_addr := (cur_addr + (eff_align - 1)) &~ (eff_align - 1)
		next_offset := int(aligned_addr - base) + size
		if intrinsics.likely(next_offset <= len(s.buf)) {
			s.offset = next_offset
			out := ([^]byte)(aligned_addr)[:size]
			if mode == .Alloc {
				mem.zero_slice(out)
			}
			return out, nil
		}
		return s.fallback.procedure(s.fallback.data, mode, size, alignment, nil, 0, loc)

	case .Resize, .Resize_Non_Zeroed:
		if old_memory == nil {
			alloc_mode: mem.Allocator_Mode = .Alloc if mode == .Resize else .Alloc_Non_Zeroed
			return _stack_scratch_alloc_proc(allocator_data, alloc_mode, size, alignment, nil, 0, loc)
		}
		ptr := uintptr(old_memory)
		if ptr >= base && ptr < end {
			if size <= old_size {
				return ([^]byte)(old_memory)[:size], nil
			}
			new_bytes, err := _stack_scratch_alloc_proc(allocator_data, .Alloc_Non_Zeroed, size, alignment, nil, 0, loc)
			if err != nil {
				return nil, err
			}
			if old_size > 0 {
				mem.copy_non_overlapping(raw_data(new_bytes), old_memory, old_size)
			}
			if mode == .Resize && size > old_size {
				mem.zero_slice(new_bytes[old_size:])
			}
			return new_bytes, nil
		}
		return s.fallback.procedure(s.fallback.data, mode, size, alignment, old_memory, old_size, loc)

	case .Free:
		if old_memory == nil {
			return nil, nil
		}
		ptr := uintptr(old_memory)
		if ptr >= base && ptr < end {
			return nil, nil
		}
		return s.fallback.procedure(s.fallback.data, .Free, 0, alignment, old_memory, old_size, loc)

	case .Query_Features:
		set := (^mem.Allocator_Mode_Set)(old_memory)
		if set != nil {
			set^ = {.Alloc, .Alloc_Non_Zeroed, .Free, .Resize, .Resize_Non_Zeroed, .Query_Features}
		}
		return nil, nil
	}
	return nil, .Mode_Not_Implemented
}

@(require_results)
_builder_init :: proc(
	b: ^Semantic_Builder,
	prog: ^ast.Program,
	bag: ^diag.Diag_Bag,
	opts: Semantic_Options,
	allocator: mem.Allocator,
	scratch_allocator: mem.Allocator,
) -> bool {
	// Initialize every field except `b.ancestry.inline_frames` (1,536 B), which is guarded by `inline_len = 0`.
	// All cleanup-touched containers are zeroed before any early `return false`.
	b.sem = Semantic{
		source_desc = prog.source_desc,
		source_id   = prog.source_id,
		is_module   = .Is_Module in prog.flags,
		is_ts       = source.descriptor_is_ts(prog.source_desc),
		is_dts      = source.descriptor_is_dts(prog.source_desc),
		allocator   = allocator,
	}
	b.bag = bag
	b.opts = opts
	b.allocator = allocator

	is_module := b.sem.is_module
	is_ts := b.sem.is_ts
	is_jsx := source.descriptor_is_jsx(prog.source_desc)

	b.is_script = !is_module && !source.descriptor_is_commonjs(prog.source_desc)
	b.check_syntax = !opts.skip_syntax_checks
	b.build_nodes = opts.build_nodes
	b.build_cfg = opts.build_cfg
	b.track_leaves = opts.build_nodes || opts.build_cfg
	b.build_class_table = !opts.skip_class_table || b.check_syntax
	b.eval_enums = opts.eval_enums
	b.had_errors = false

	b.current_scope_id = syntax.SCOPE_ID_NONE
	b.current_reference_flags = {}
	b.formal_parameter_excludes = TS_EXCLUDES_FUNCTION_SCOPED_VARIABLE
	b.ambient_depth = 0
	b.visit_depth = 0
	b.catch_body_scope_id = syntax.SCOPE_ID_NONE
	b.atom_arguments = str.ATOM_ARGUMENTS
	b.max_special_atom = str.ATOM_NONE
	b.strict_reserved_mask = 0
	b.checked_ident_mask = 0

	ancestry_init(&b.ancestry, scratch_allocator)
	b.unresolved_refs = {}
	b.unresolved_refs.allocator = allocator
	b.hoisting_vars = {}
	b.hoisting_vars.allocator = allocator
	b.module_instance_cache = {}
	b.module_instance_cache.allocator = allocator
	b.seen_class_elems = {}
	b.has_seen_class_elems = false
	b.labels = {}
	b.cfg_builder = {}

	nc := int(prog.node_count)
	scope_cap := max(nc / 16, 16)
	sym_cap := max(nc / 8, 16) if is_ts else max(nc / 10, 16)
	ref_cap := max(nc / 5, 32) if is_ts else max((nc * 9) / 40, 32)
	interner_buckets := u32(max(nc / 8, 128))

	if err := scoping_init_with_capacity(&b.sem.scoping, scope_cap, sym_cap, ref_cap, interner_buckets, allocator); err != nil {
		b.had_errors = true
		return false
	}

	// Seed strict-mode reserved words right after well-known atoms (Atom 1..21) so all
	// checked identifier words fit in Atom(1..27) and can be tested in a single integer compare + bitmask.
	strict_mask :=
		(u32(1) << u32(str.ATOM_YIELD)) |
		(u32(1) << u32(str.ATOM_STATIC)) |
		(u32(1) << u32(str.ATOM_LET))
	extra_strict := [6]string{"implements", "interface", "package", "private", "protected", "public"}
	max_atom := str.ATOM_LET
	for kw in extra_strict {
		if a, err := scoping_intern(&b.sem.scoping, kw); err == nil && u32(a) < 32 {
			strict_mask |= u32(1) << u32(a)
			if a > max_atom {
				max_atom = a
			}
		}
	}
	b.max_special_atom = max_atom
	b.strict_reserved_mask = strict_mask
	b.checked_ident_mask =
		strict_mask |
		(u32(1) << u32(str.ATOM_EVAL)) |
		(u32(1) << u32(str.ATOM_ARGUMENTS)) |
		(u32(1) << u32(str.ATOM_AWAIT))

	if b.build_nodes {
		if err := ast_nodes_init(&b.sem.nodes, prog.node_count, allocator); err != nil {
			b.had_errors = true
			return false
		}
		b.sem.has_nodes = true
	}
	if b.build_cfg {
		block_cap, edge_cap, instr_cap: int
		if !is_ts {
			// JS/JSX has dense executable control-flow nodes (~22% blocks, ~48% edges, ~20% instrs).
			block_cap = max(nc / 4, 16)
			edge_cap = max(nc / 2, 32)
			instr_cap = max((nc * 9) / 40, 16)
		} else if is_jsx {
			// TSX blends type annotations with JSX/JS control flow (~15% blocks, ~28% edges).
			block_cap = max(nc / 6, 16)
			edge_cap = max(nc / 3, 32)
			instr_cap = max(nc / 10, 16)
		} else {
			// Pure TS has heavy non-executable type nodes (~6% blocks, ~10% edges, ~6% instrs).
			block_cap = max(nc / 14, 16)
			edge_cap = max(nc / 9, 32)
			instr_cap = max(nc / 14, 16)
		}
		cfg.init_with_capacity(&b.sem.cfg_graph, block_cap, edge_cap, instr_cap, allocator)
		cfg.builder_init_with_capacity(&b.cfg_builder, &b.sem.cfg_graph, 16, 32, 8, 8, 8, scratch_allocator)
		b.sem.has_cfg = true
	}
	if b.build_class_table {
		if err := class_table_init(&b.sem.class_table, allocator); err != nil {
			b.had_errors = true
			return false
		}
		b.sem.has_class_table = true
	}
	if b.eval_enums {
		if err := enum_data_init(&b.sem.enum_data, allocator); err != nil {
			b.had_errors = true
			return false
		}
		b.sem.has_enum_data = true
	}

	_ = non_zero_reserve(&b.unresolved_refs, ref_cap)
	if err := label_builder_init(&b.labels, scratch_allocator); err != nil {
		b.had_errors = true
		return false
	}
	return true
}

_builder_cleanup_scratch :: proc(b: ^Semantic_Builder) {
	ancestry_destroy(&b.ancestry)
	delete(b.unresolved_refs)
	delete(b.hoisting_vars)
	delete(b.module_instance_cache)
	if b.has_seen_class_elems {
		delete(b.seen_class_elems)
	}
	label_builder_destroy(&b.labels)
	if b.build_cfg {
		cfg.builder_destroy(&b.cfg_builder)
	}
}

// =============================================================================
// Diagnostics & Context Helpers
// =============================================================================

_emit_error :: proc(
	b: ^Semantic_Builder,
	code: diag.Diag_Code,
	span: sp.Span,
	tag: string,
	found: string = "",
	expected: string = "",
	hint: string = "",
	prev_span: sp.Span = sp.SPAN_NONE,
	prev_kind: diag.Label_Kind = .Prev_Decl,
) {
	b.had_errors = true
	if b.bag == nil {
		return
	}
	labels: []diag.Diag_Label
	if !sp.is_none(prev_span) {
		lbls, err := make([]diag.Diag_Label, 1, b.allocator)
		if err == nil {
			lbls[0] = diag.Diag_Label{
				span      = prev_span,
				source_id = b.sem.source_id,
				kind      = prev_kind,
			}
			labels = lbls
		}
	}
	diag.bag_push(
		b.bag,
		diag.Diagnostic{
			span      = span,
			source_id = b.sem.source_id,
			code      = code,
			severity  = .Error,
			tag       = tag,
			expected  = expected,
			found     = found,
			hint      = hint,
			labels    = labels,
		},
	)
}

@(require_results)
_current_scope_flags :: #force_inline proc "contextless" (b: ^Semantic_Builder) -> syntax.Scope_Flags {
	return scoping_scope_flags(&b.sem.scoping, b.current_scope_id)
}

@(require_results)
_strict_mode :: #force_inline proc "contextless" (b: ^Semantic_Builder) -> bool {
	return .Strict_Mode in _current_scope_flags(b)
}

@(require_results)
_in_ambient :: #force_inline proc "contextless" (b: ^Semantic_Builder) -> bool {
	return b.ambient_depth > 0
}

_enter_ambient :: #force_inline proc "contextless" (b: ^Semantic_Builder, is_ambient: bool) {
	if is_ambient {
		b.ambient_depth += 1
	}
}

_leave_ambient :: #force_inline proc "contextless" (b: ^Semantic_Builder, is_ambient: bool) {
	if is_ambient && b.ambient_depth > 0 {
		b.ambient_depth -= 1
	}
}

@(require_results)
_has_use_strict_directive :: proc "contextless" (directives: []^ast.Directive) -> bool {
	for d in directives {
		if d != nil && d.directive == "use strict" {
			return true
		}
	}
	return false
}

// =============================================================================
// Node / Scope Lifecycle
// =============================================================================

@(private = "file")
_enter_node_tracked :: #force_no_inline proc "contextless" (
	b: ^Semantic_Builder,
	node: ast.Ast_Node,
	node_id: syntax.Node_Id,
) {
	has_cfg := b.build_cfg
	if intrinsics.likely(b.build_nodes) {
		parent_id := ancestry_current_node_id(&b.ancestry)
		cfg_block := b.cfg_builder.current_block if has_cfg else cfg.BLOCK_ID_NONE
		ast_nodes_push(&b.sem.nodes, node, node_id, parent_id, b.current_scope_id, cfg_block, {})
	}
	if has_cfg {
		cfg.record_ast_node(&b.cfg_builder, node_id)
	}
}

_enter_node :: #force_inline proc "contextless" (b: ^Semantic_Builder, node: ast.Ast_Node, node_id: syntax.Node_Id) {
	if b.track_leaves {
		_enter_node_tracked(b, node, node_id)
	}
	ancestry_push(
		&b.ancestry,
		Ancestor_Frame{
			node     = node,
			node_id  = node_id,
			scope_id = b.current_scope_id,
		},
	)
}

_leave_node :: #force_inline proc(b: ^Semantic_Builder, node: ast.Ast_Node) {
	if b.check_syntax {
		_check_node(b, node)
	}
	ancestry_pop(&b.ancestry)
}

_leave_node_no_check :: #force_inline proc "contextless" (b: ^Semantic_Builder) {
	ancestry_pop(&b.ancestry)
}

_visit_leaf_node :: #force_inline proc "contextless" (b: ^Semantic_Builder, node: ast.Ast_Node, node_id: syntax.Node_Id) {
	if b.track_leaves {
		_enter_node_tracked(b, node, node_id)
	}
}

@(require_results)
_enter_scope :: proc "contextless" (
	b: ^Semantic_Builder,
	node_id: syntax.Node_Id,
	flags: syntax.Scope_Flags,
) -> syntax.Scope_Id {
	parent_id := b.current_scope_id
	scope_id := scoping_add_scope(&b.sem.scoping, parent_id, node_id, flags)
	if intrinsics.unlikely(syntax.scope_id_is_none(scope_id)) {
		b.had_errors = true
		return parent_id
	}
	b.current_scope_id = scope_id
	return scope_id
}

_leave_scope :: proc "contextless" (b: ^Semantic_Builder) {
	cur := b.current_scope_id
	parent_id := scoping_scope_parent(&b.sem.scoping, cur)
	if !syntax.scope_id_is_none(parent_id) && int(parent_id) < len(b.sem.scoping.scopes) {
		if .Direct_Eval in scoping_scope_flags(&b.sem.scoping, cur) {
			#no_bounds_check b.sem.scoping.scopes.flags[parent_id] |= {.Direct_Eval}
		}
		b.current_scope_id = parent_id
	}
}

@(require_results)
_scope_is_descendant_of :: proc "contextless" (
	s: ^Scoping,
	scope_id: syntax.Scope_Id,
	ancestor_id: syntax.Scope_Id,
) -> bool {
	cur := scoping_scope_parent(s, scope_id)
	steps := 0
	max_steps := int(scoping_scope_count(s))
	for !syntax.scope_id_is_none(cur) && int(cur) < max_steps && steps < max_steps {
		if cur == ancestor_id {
			return true
		}
		cur = scoping_scope_parent(s, cur)
		steps += 1
	}
	return false
}

// =============================================================================
// Symbol Declaration, Redeclaration & Reference Resolution
// =============================================================================

@(require_results)
_declare_symbol_on_scope :: proc(
	b: ^Semantic_Builder,
	span: sp.Span,
	name: string,
	scope_id: syntax.Scope_Id,
	includes: syntax.Symbol_Flags,
	excludes: syntax.Symbol_Flags,
) -> syntax.Symbol_Id {
	if len(name) == 0 {
		return syntax.SYMBOL_ID_NONE
	}
	atom, err := scoping_intern(&b.sem.scoping, name)
	if err != nil {
		return syntax.SYMBOL_ID_NONE
	}

	if intrinsics.likely(
		len(b.hoisting_vars) == 0 &&
		(syntax.scope_id_is_none(b.catch_body_scope_id) || b.catch_body_scope_id != scope_id) &&
		!syntax.scope_id_is_none(scope_id) &&
		atom != str.ATOM_NONE,
	) {
		decl_node_id := ancestry_current_node_id(&b.ancestry)
		sym_id, existed := scoping_declare_fresh_binding(
			&b.sem.scoping,
			scope_id,
			atom,
			span,
			decl_node_id,
			includes,
		)
		if intrinsics.likely(!existed) {
			return sym_id
		}
		return _declare_symbol_on_scope_slow(
			b,
			span,
			name,
			scope_id,
			atom,
			sym_id,
			true,
			includes,
			excludes,
		)
	}

	existing_sym, scope_has_binding := scoping_find_binding(&b.sem.scoping, scope_id, atom)
	return _declare_symbol_on_scope_slow(
		b,
		span,
		name,
		scope_id,
		atom,
		existing_sym,
		scope_has_binding,
		includes,
		excludes,
	)
}

@(private = "file", cold, require_results)
_declare_symbol_on_scope_slow :: #force_no_inline proc(
	b: ^Semantic_Builder,
	span: sp.Span,
	name: string,
	scope_id: syntax.Scope_Id,
	atom: str.Atom,
	existing_sym: syntax.Symbol_Id,
	scope_has_binding: bool,
	includes: syntax.Symbol_Flags,
	excludes: syntax.Symbol_Flags,
) -> syntax.Symbol_Id {
	is_catch_body := !syntax.scope_id_is_none(b.catch_body_scope_id) && b.catch_body_scope_id == scope_id
	had_err_before := b.had_errors
	bag_len_before := len(b.bag.items) if b.bag != nil else 0

	redeclared_sym, has_redecl := _check_redeclaration_with_binding(
		b,
		scope_id,
		existing_sym,
		scope_has_binding,
		span,
		atom,
		name,
		excludes,
	)

	no_new_err := (len(b.bag.items) == bag_len_before) if b.bag != nil else (b.had_errors == had_err_before)
	if is_catch_body && no_new_err {
		_check_catch_parameter_redeclaration(b, scope_id, span, atom, name, includes)
	}

	decl_node_id := ancestry_current_node_id(&b.ancestry)
	if has_redecl && (syntax.symbol_flags_is_value(includes) || scope_has_binding) {
		scoping_add_redeclaration(&b.sem.scoping, redeclared_sym, span, decl_node_id, includes)
		return redeclared_sym
	}

	return scoping_add_binding(&b.sem.scoping, scope_id, atom, span, decl_node_id, includes)
}

@(require_results)
_declare_symbol :: #force_inline proc(
	b: ^Semantic_Builder,
	span: sp.Span,
	name: string,
	includes: syntax.Symbol_Flags,
	excludes: syntax.Symbol_Flags,
) -> syntax.Symbol_Id {
	return _declare_symbol_on_scope(b, span, name, b.current_scope_id, includes, excludes)
}

@(require_results)
_check_redeclaration_with_binding :: proc(
	b: ^Semantic_Builder,
	scope_id: syntax.Scope_Id,
	binding_id: syntax.Symbol_Id,
	has_binding: bool,
	span: sp.Span,
	atom: str.Atom,
	name: string,
	excludes: syntax.Symbol_Flags,
) -> (
	syntax.Symbol_Id,
	bool,
) {
	if has_binding {
		flags := scoping_symbol_flags(&b.sem.scoping, binding_id)
		// Named function expression's own name does not conflict with a same-named parameter.
		if .Function_Expression in flags {
			return syntax.SYMBOL_ID_NONE, false
		}
		if (flags & excludes) != {} {
			prev_span := scoping_symbol_span(&b.sem.scoping, binding_id)
			_emit_error(b, diag.DIAG_S_REDECLARATION, span, "redeclaration", found = name, prev_span = prev_span)
			return binding_id, true
		}
	}

	if len(b.hoisting_vars) > 0 {
		if hoisted_id, has_hoisted := b.hoisting_vars[_pack_scope_atom(scope_id, atom)]; has_hoisted {
			h_flags := scoping_symbol_flags(&b.sem.scoping, hoisted_id)
			if (h_flags & (excludes & syntax.SYMBOL_FLAGS_VALUE)) != {} {
				prev_span := scoping_symbol_span(&b.sem.scoping, hoisted_id)
				_emit_error(b, diag.DIAG_S_REDECLARATION, span, "redeclaration", found = name, prev_span = prev_span)
			}
			if has_binding {
				return binding_id, true
			}
			return hoisted_id, true
		}
	}

	if has_binding {
		return binding_id, true
	}
	return syntax.SYMBOL_ID_NONE, false
}

_check_catch_parameter_redeclaration :: proc(
	b: ^Semantic_Builder,
	catch_body_scope_id: syntax.Scope_Id,
	span: sp.Span,
	atom: str.Atom,
	name: string,
	includes: syntax.Symbol_Flags,
) {
	if !syntax.symbol_flags_is_value(includes) {
		return
	}
	// Annex B.3.3: `if (x) function e() {}` is treated as its own block in sloppy JS.
	if !b.sem.is_ts {
		if cur, ok := ancestry_current(&b.ancestry); ok {
			if fn, is_fn := cur.node.(^ast.Function_Node); is_fn && fn != nil && _is_function_decl(fn) {
				if _is_function_decl_part_of_if_stmt(fn, b) {
					return
				}
			}
		}
	}
	catch_scope_id := scoping_scope_parent(&b.sem.scoping, catch_body_scope_id)
	if syntax.scope_id_is_none(catch_scope_id) {
		return
	}
	if sym_id, ok := scoping_find_binding(&b.sem.scoping, catch_scope_id, atom); ok {
		prev_span := scoping_symbol_span(&b.sem.scoping, sym_id)
		_emit_error(b, diag.DIAG_S_REDECLARATION, span, "redeclaration", found = name, prev_span = prev_span)
	}
}

_scoping_move_binding :: proc(
	s: ^Scoping,
	from_scope: syntax.Scope_Id,
	to_scope: syntax.Scope_Id,
	atom: str.Atom,
	sym_id: syntax.Symbol_Id,
) {
	if scope_binding_map_delete(&s.bindings, _pack_scope_atom(from_scope, atom)) {
		_scoping_dec_binding_count(s, from_scope)
	}
	if inserted, err := scope_binding_map_put(&s.bindings, _pack_scope_atom(to_scope, atom), sym_id); err == nil && inserted {
		_scoping_inc_binding_count(s, to_scope)
	}
	if !syntax.symbol_id_is_none(sym_id) && int(sym_id) < len(s.symbols) {
		s.symbols.scope_id[sym_id] = to_scope
	}
}

@(require_results)
_take_reference_flags :: #force_inline proc "contextless" (b: ^Semantic_Builder) -> syntax.Reference_Flags {
	if b.current_reference_flags == {} {
		return {.Read}
	}
	flags := b.current_reference_flags
	b.current_reference_flags = {}
	return flags
}

@(private = "file", cold)
_push_unresolved_ref_grow :: #force_no_inline proc(b: ^Semantic_Builder, entry: Pending_Unresolved) {
	new_cap := max(2 * cap(b.unresolved_refs) + 8, 32)
	if non_zero_reserve(&b.unresolved_refs, new_cap) != nil {
		b.had_errors = true
		return
	}
	raw := (^runtime.Raw_Dynamic_Array)(&b.unresolved_refs)
	n := raw.len
	#no_bounds_check (([^]Pending_Unresolved)(raw.data))[n] = entry
	raw.len = n + 1
}

@(require_results)
_reference_identifier :: proc(b: ^Semantic_Builder, ident: ^ast.Ident_Ref) -> str.Atom {
	if ident == nil {
		return str.ATOM_NONE
	}
	flags := _take_reference_flags(b)
	ref_id := scoping_add_reference(&b.sem.scoping, ident.id, b.current_scope_id, flags)
	ident.reference_id = ref_id
	if intrinsics.unlikely(syntax.reference_id_is_none(ref_id)) {
		b.had_errors = true
		return str.ATOM_NONE
	}

	atom, err := scoping_intern(&b.sem.scoping, ident.name)
	if err != nil {
		return str.ATOM_NONE
	}
	entry := Pending_Unresolved{
		name            = atom,
		ref_id          = ref_id,
		lookup_scope_id = b.current_scope_id,
	}
	raw := (^runtime.Raw_Dynamic_Array)(&b.unresolved_refs)
	n := raw.len
	if intrinsics.likely(n < raw.cap) {
		#no_bounds_check (([^]Pending_Unresolved)(raw.data))[n] = entry
		raw.len = n + 1
	} else {
		_push_unresolved_ref_grow(b, entry)
	}
	return atom
}

@(require_results)
_try_resolve_reference :: proc(
	b: ^Semantic_Builder,
	ref_id: syntax.Reference_Id,
	sym_id: syntax.Symbol_Id,
) -> bool {
	if intrinsics.unlikely(
		syntax.reference_id_is_none(ref_id) ||
		syntax.symbol_id_is_none(sym_id) ||
		int(ref_id) >= len(b.sem.scoping.references) ||
		int(sym_id) >= len(b.sem.scoping.symbols),
	) {
		return false
	}
	sym_flags := b.sem.scoping.symbols.flags[sym_id]
	ref_flags := b.sem.scoping.references.flags[ref_id]

	can_resolve: bool
	if .Namespace in ref_flags &&
	   .Value_As_Type not_in ref_flags &&
	   !syntax.symbol_flags_can_be_referenced_as_namespace(sym_flags) {
		can_resolve = false
	} else {
		can_resolve =
			(syntax.reference_flags_is_value(ref_flags) && syntax.symbol_flags_is_value(sym_flags)) ||
			(syntax.reference_flags_is_type(ref_flags) && syntax.symbol_flags_can_be_referenced_by_type(sym_flags)) ||
			(syntax.reference_flags_is_value_as_type(ref_flags) && syntax.symbol_flags_can_be_referenced_by_value_as_type(sym_flags))
	}

	if !can_resolve {
		return false
	}

	if syntax.symbol_flags_is_value(sym_flags) && syntax.reference_flags_is_value(ref_flags) {
		ref_flags -= {.Type}
	} else if .Namespace in ref_flags && .Read in ref_flags {
		ref_flags -= {.Type}
	} else {
		ref_flags = {.Type}
	}

	b.sem.scoping.references.flags[ref_id] = ref_flags
	scoping_resolve_reference(&b.sem.scoping, ref_id, sym_id)
	return true
}

@(require_results)
_walk_up_resolve_reference :: proc(
	b: ^Semantic_Builder,
	entry: Pending_Unresolved,
	last_scope_id: syntax.Scope_Id,
) -> bool {
	s := &b.sem.scoping
	cur := entry.lookup_scope_id
	steps := 0
	max_steps := len(s.scopes)
	parents := s.scopes.parent_id
	counts := s.scopes.binding_count
	for !syntax.scope_id_is_none(cur) && int(cur) < max_steps && steps < max_steps {
		if counts[cur] > 0 {
			if sym_id, ok := scope_binding_map_get(&s.bindings, _pack_scope_atom(cur, entry.name)); ok {
				if _try_resolve_reference(b, entry.ref_id, sym_id) {
					return true
				}
			}
		}
		if cur == last_scope_id {
			return false
		}
		cur = parents[cur]
		steps += 1
	}
	return false
}

@(cold, require_results)
_resolve_arguments_reference :: proc(
	b: ^Semantic_Builder,
	entry: Pending_Unresolved,
	last_scope_id: syntax.Scope_Id,
) -> bool {
	s := &b.sem.scoping
	flags := scoping_reference_flags(s, entry.ref_id)
	if (flags & (syntax.REFERENCE_FLAGS_VALUE | {.Value_As_Type})) == {} {
		return _walk_up_resolve_reference(b, entry, last_scope_id)
	}

	cur := entry.lookup_scope_id
	steps := 0
	max_steps := len(s.scopes)
	parents := s.scopes.parent_id
	counts := s.scopes.binding_count
	for !syntax.scope_id_is_none(cur) && int(cur) < max_steps && steps < max_steps {
		if counts[cur] > 0 {
			if sym_id, ok := scope_binding_map_get(&s.bindings, _pack_scope_atom(cur, entry.name)); ok {
				if !(.Function_Expression in scoping_symbol_flags(s, sym_id)) {
					if _try_resolve_reference(b, entry.ref_id, sym_id) {
						return true
					}
				}
			}
		}
		sflags := s.scopes.flags[cur]
		if .Function in sflags && !(.Arrow in sflags) {
			scoping_add_root_unresolved(s, entry.name, entry.ref_id)
			return true
		}
		if cur == last_scope_id {
			return false
		}
		cur = parents[cur]
		steps += 1
	}
	return false
}

@(require_results)
_resolve_reference :: #force_inline proc(
	b: ^Semantic_Builder,
	entry: Pending_Unresolved,
	last_scope_id: syntax.Scope_Id,
) -> bool {
	if entry.name == b.atom_arguments {
		return _resolve_arguments_reference(b, entry, last_scope_id)
	}
	return _walk_up_resolve_reference(b, entry, last_scope_id)
}

_resolve_references_for_current_scope :: proc(b: ^Semantic_Builder, start_idx: int) {
	if len(b.unresolved_refs) <= start_idx {
		return
	}
	cur_scope := b.current_scope_id
	parent_scope := scoping_scope_parent(&b.sem.scoping, cur_scope)
	if syntax.scope_id_is_none(parent_scope) {
		return
	}

	write := start_idx
	for i in start_idx ..< len(b.unresolved_refs) {
		entry := b.unresolved_refs[i]
		if entry.lookup_scope_id != cur_scope &&
		   !_scope_is_descendant_of(&b.sem.scoping, entry.lookup_scope_id, cur_scope) {
			b.unresolved_refs[write] = entry
			write += 1
			continue
		}
		if _resolve_reference(b, entry, cur_scope) {
			continue
		}
		entry.lookup_scope_id = parent_scope
		b.unresolved_refs[write] = entry
		write += 1
	}
	((^runtime.Raw_Dynamic_Array)(&b.unresolved_refs)).len = write
}

_resolve_all_references :: proc(b: ^Semantic_Builder) {
	root := syntax.SCOPE_ID_ROOT
	for entry in b.unresolved_refs {
		if !_resolve_reference(b, entry, root) {
			scoping_add_root_unresolved(&b.sem.scoping, entry.name, entry.ref_id)
		}
	}
	clear(&b.unresolved_refs)
	scoping_finalize_resolved_refs(&b.sem.scoping)
}

// =============================================================================
// Binders
// =============================================================================

_Var_Bind_Ctx :: struct {
	b:        ^Semantic_Builder,
	includes: syntax.Symbol_Flags,
	excludes: syntax.Symbol_Flags,
}

_bind_lexical_var_cb :: proc(ident: ^ast.Binding_Ident, user_data: rawptr) {
	ctx := (^_Var_Bind_Ctx)(user_data)
	ident.symbol_id = _declare_symbol(ctx.b, ident.span, ident.name, ctx.includes, ctx.excludes)
}

_Hoist_Var_Bind_Ctx :: struct {
	b:               ^Semantic_Builder,
	target_scope_id: syntax.Scope_Id,
	var_scopes:      []syntax.Scope_Id,
	includes:        syntax.Symbol_Flags,
	excludes:        syntax.Symbol_Flags,
}

_bind_hoisted_var_cb :: proc(ident: ^ast.Binding_Ident, user_data: rawptr) {
	ctx := (^_Hoist_Var_Bind_Ctx)(user_data)
	b := ctx.b
	if ident == nil || len(ident.name) == 0 {
		return
	}
	atom, err := scoping_intern(&b.sem.scoping, ident.name)
	if err != nil {
		return
	}

	declared_sym := syntax.SYMBOL_ID_NONE
	catch_sym := syntax.SYMBOL_ID_NONE
	decl_node_id := ancestry_current_node_id(&b.ancestry)

	for scope_id in ctx.var_scopes {
		if sym_id, has_binding := scoping_find_binding(&b.sem.scoping, scope_id, atom); has_binding {
			if checked_id, checked_ok := _check_redeclaration_with_binding(
				b,
				scope_id,
				sym_id,
				true,
				ident.span,
				atom,
				ident.name,
				ctx.excludes,
			); checked_ok {
				c_flags := scoping_symbol_flags(&b.sem.scoping, checked_id)
				if syntax.symbol_flags_is_value(c_flags) {
					if .Catch_Variable in c_flags {
						if syntax.symbol_id_is_none(catch_sym) {
							catch_sym = checked_id
						}
						continue
					}
					scoping_add_redeclaration(&b.sem.scoping, checked_id, ident.span, decl_node_id, ctx.includes)
					declared_sym = checked_id
					if _, target_has := scoping_find_binding(&b.sem.scoping, ctx.target_scope_id, atom); !target_has {
						_scoping_move_binding(&b.sem.scoping, scope_id, ctx.target_scope_id, atom, checked_id)
					}
					break
				}
			}
		}
	}

	sym_id := declared_sym
	if syntax.symbol_id_is_none(sym_id) {
		sym_id = _declare_symbol_on_scope(b, ident.span, ident.name, ctx.target_scope_id, ctx.includes, ctx.excludes)
	}

	if !syntax.symbol_id_is_none(catch_sym) {
		scoping_add_redeclaration(&b.sem.scoping, catch_sym, ident.span, decl_node_id, ctx.includes)
		b.sem.scoping.catch_var_bindings[catch_sym] = sym_id
		ident.symbol_id = catch_sym
	} else {
		ident.symbol_id = sym_id
	}

	for scope_id in ctx.var_scopes {
		b.hoisting_vars[_pack_scope_atom(scope_id, atom)] = sym_id
	}
}

_bind_variable_declarator :: proc(b: ^Semantic_Builder, decl: ^ast.Variable_Declarator) {
	parent, ok := ancestry_parent(&b.ancestry)
	if !ok {
		return
	}
	var_decl, is_var := parent.node.(^ast.Variable_Declaration)
	if !is_var || var_decl == nil {
		return
	}

	includes: syntax.Symbol_Flags
	excludes: syntax.Symbol_Flags
	is_lexical := false
	switch var_decl.kind {
	case .Const, .Using, .Await_Using:
		includes = {.Block_Scoped_Variable, .Const_Variable}
		excludes = TS_EXCLUDES_BLOCK_SCOPED_VARIABLE
		is_lexical = true
	case .Let:
		includes = {.Block_Scoped_Variable}
		excludes = TS_EXCLUDES_BLOCK_SCOPED_VARIABLE
		is_lexical = true
	case .Var:
		includes = {.Function_Scoped_Variable}
		excludes = TS_EXCLUDES_FUNCTION_SCOPED_VARIABLE
	}
	if var_decl.declare {
		includes |= {.Ambient}
	}

	if is_lexical {
		ctx := _Var_Bind_Ctx{b = b, includes = includes, excludes = excludes}
		ecmascript.bound_names_of_pattern(decl.binding, _bind_lexical_var_cb, &ctx)
	} else {
		target_scope := b.current_scope_id
		inline_scopes: [dynamic; 16]syntax.Scope_Id
		spill_scopes: [dynamic]syntax.Scope_Id
		defer delete(spill_scopes)

		cur := target_scope
		steps := 0
		max_steps := int(scoping_scope_count(&b.sem.scoping))
		for !syntax.scope_id_is_none(cur) && int(cur) < max_steps && steps < max_steps {
			if syntax.scope_flags_is_var(scoping_scope_flags(&b.sem.scoping, cur)) {
				target_scope = cur
				break
			}
			if len(spill_scopes) == 0 && append(&inline_scopes, cur) == 0 {
				spill_scopes = make([dynamic]syntax.Scope_Id, 0, 32, b.allocator)
				_, _ = append(&spill_scopes, ..inline_scopes[:])
				_, _ = append(&spill_scopes, cur)
			} else if len(spill_scopes) > 0 {
				_, _ = append(&spill_scopes, cur)
			}
			cur = scoping_scope_parent(&b.sem.scoping, cur)
			steps += 1
		}

		var_scopes := spill_scopes[:] if len(spill_scopes) > 0 else inline_scopes[:]
		ctx := _Hoist_Var_Bind_Ctx{
			b               = b,
			target_scope_id = target_scope,
			var_scopes      = var_scopes,
			includes        = includes,
			excludes        = excludes,
		}
		ecmascript.bound_names_of_pattern(decl.binding, _bind_hoisted_var_cb, &ctx)
	}

	// Track @__NO_SIDE_EFFECTS__ pure function initializers.
	if ident, is_ident := decl.binding.(^ast.Binding_Ident); is_ident && ident != nil {
		if !syntax.symbol_id_is_none(ident.symbol_id) && decl.init != nil {
			is_pure := false
			#partial switch init in decl.init {
			case ^ast.Function_Node:
				is_pure = init != nil && (.Pure in init.flags)
			case ^ast.Arrow_Function_Expr:
				is_pure = init != nil && (.Pure in init.flags)
			}
			if is_pure {
				b.sem.scoping.no_side_effects_symbols[ident.symbol_id] = {}
			}
		}
	}
}

@(require_results)
_is_function_decl :: #force_inline proc "contextless" (fn: ^ast.Function_Node) -> bool {
	return fn.kind == .Declaration || fn.kind == .TS_Declare_Function
}

@(require_results)
_is_function_expr :: #force_inline proc "contextless" (fn: ^ast.Function_Node) -> bool {
	return fn.kind == .Expression || fn.kind == .TS_Empty_Body_Function
}

_bind_function :: proc(b: ^Semantic_Builder, fn: ^ast.Function_Node) {
	is_decl := _is_function_decl(fn)
	if fn.name != nil {
		includes := syntax.Symbol_Flags{.Function}
		if .Declare in fn.flags {
			includes |= {.Ambient}
		}
		if _is_function_expr(fn) {
			includes |= {.Function_Expression}
		}
		if .Async in fn.flags || .Generator in fn.flags {
			includes |= {.Async_Or_Generator_Function}
		}

		excludes: syntax.Symbol_Flags
		if b.sem.is_ts {
			excludes = TS_EXCLUDES_FUNCTION
		} else if is_decl && _is_function_decl_part_of_if_stmt(fn, b) {
			excludes = {}
		} else {
			excludes = TS_EXCLUDES_FUNCTION - {.Function_Scoped_Variable}
		}

		sym_id := _declare_symbol(b, fn.name.span, fn.name.name, includes, excludes)
		fn.name.symbol_id = sym_id

		sflags := _current_scope_flags(b)
		// Annex B.3.2.1: Sloppy-mode plain function declaration inside block scope hoists to var scope,
		// unless block_scope itself or any intermediate scope between block_scope and var_scope binds `atom` lexically.
		if is_decl &&
		   !(.Async in fn.flags) &&
		   !(.Generator in fn.flags) &&
		   !b.sem.is_ts &&
		   !syntax.scope_flags_is_var(sflags) &&
		   !syntax.scope_flags_is_strict_mode(sflags) {
			if atom, ok := str.interner_lookup(&b.sem.scoping.interner, fn.name.name); ok {
				block_scope := b.current_scope_id
				blocked := (scoping_symbol_flags(&b.sem.scoping, sym_id) & syntax.SYMBOL_FLAGS_BLOCK_SCOPED) != {}
				var_scope := syntax.SCOPE_ID_NONE
				cur := scoping_scope_parent(&b.sem.scoping, block_scope)
				steps := 0
				max_steps := int(scoping_scope_count(&b.sem.scoping))
				for !blocked && !syntax.scope_id_is_none(cur) && steps < max_steps {
					if syntax.scope_flags_is_var(scoping_scope_flags(&b.sem.scoping, cur)) {
						var_scope = cur
						break
					}
					if mid_sym, has_mid := scoping_find_binding(&b.sem.scoping, cur, atom); has_mid {
						mid_flags := scoping_symbol_flags(&b.sem.scoping, mid_sym)
						if (mid_flags & (syntax.SYMBOL_FLAGS_BLOCK_SCOPED | {.Function})) != {} ||
						   !(.Function_Scoped_Variable in mid_flags) {
							blocked = true
							break
						}
					}
					cur = scoping_scope_parent(&b.sem.scoping, cur)
					steps += 1
				}
				if !blocked && !syntax.scope_id_is_none(var_scope) {
					if _, exists := scoping_find_binding(&b.sem.scoping, var_scope, atom); !exists {
						_scoping_move_binding(&b.sem.scoping, block_scope, var_scope, atom, sym_id)
						b.hoisting_vars[_pack_scope_atom(block_scope, atom)] = sym_id
					}
				}
			}
		}

		if .Pure in fn.flags && !syntax.symbol_id_is_none(sym_id) {
			b.sem.scoping.no_side_effects_symbols[sym_id] = {}
		}
	}

	// Set GetAccessor / SetAccessor scope flags for Object_Method_Property values.
	if !is_decl {
		if parent, ok := ancestry_parent(&b.ancestry); ok {
			if omp, is_omp := parent.node.(^ast.Object_Method_Property); is_omp && omp != nil && omp.value == fn {
				if !syntax.scope_id_is_none(b.current_scope_id) && int(b.current_scope_id) < len(b.sem.scoping.scopes) {
					switch omp.kind {
					case .Get:
						b.sem.scoping.scopes.flags[b.current_scope_id] |= {.Get_Accessor}
					case .Set:
						b.sem.scoping.scopes.flags[b.current_scope_id] |= {.Set_Accessor}
					case .Init:
					}
				}
			}
		}
	}
}

_bind_class :: proc(b: ^Semantic_Builder, cls: ^ast.Class_Node) {
	if cls.name == nil {
		return
	}
	includes := syntax.Symbol_Flags{.Class}
	if .Declare in cls.flags {
		includes |= {.Ambient}
	}
	cls.name.symbol_id = _declare_symbol(b, cls.name.span, cls.name.name, includes, TS_EXCLUDES_CLASS)
}

_bind_param_cb :: proc(ident: ^ast.Binding_Ident, user_data: rawptr) {
	ctx := (^_Var_Bind_Ctx)(user_data)
	ident.symbol_id = _declare_symbol(ctx.b, ident.span, ident.name, ctx.includes, ctx.excludes)
}

_bind_catch_param :: proc(b: ^Semantic_Builder, param: ^ast.Catch_Param) {
	if ident, is_ident := param.pattern.(^ast.Binding_Ident); is_ident && ident != nil {
		atom, err := scoping_intern(&b.sem.scoping, ident.name)
		if err != nil {
			return
		}
		includes := syntax.Symbol_Flags{.Function_Scoped_Variable, .Catch_Variable}
		ident.symbol_id = scoping_add_shadow_symbol(
			&b.sem.scoping,
			b.current_scope_id,
			atom,
			ident.span,
			ancestry_current_node_id(&b.ancestry),
			includes,
		)
	} else {
		ctx := _Var_Bind_Ctx{
			b        = b,
			includes = {.Block_Scoped_Variable, .Catch_Variable},
			excludes = TS_EXCLUDES_BLOCK_SCOPED_VARIABLE,
		}
		ecmascript.bound_names_of_pattern(param.pattern, _bind_param_cb, &ctx)
	}
}

_bind_import_ident :: proc(b: ^Semantic_Builder, ident: ^ast.Binding_Ident, is_type: bool) {
	if ident == nil {
		return
	}
	parent_is_type := false
	if parent, ok := ancestry_parent(&b.ancestry); ok {
		if imp, is_imp := parent.node.(^ast.Import_Declaration); is_imp && imp != nil {
			parent_is_type = imp.import_kind == .Type
		}
	}
	includes := syntax.Symbol_Flags{.Type_Import} if (is_type || parent_is_type) else syntax.Symbol_Flags{.Import}
	ident.symbol_id = _declare_symbol(b, ident.span, ident.name, includes, TS_EXCLUDES_IMPORT_BINDING)
}

_bind_ts_type_param :: proc(b: ^Semantic_Builder, param: ^ast.Ts_Type_Parameter) {
	if param == nil || param.name == nil {
		return
	}
	target_scope := b.current_scope_id
	if parent, ok := ancestry_parent(&b.ancestry); ok {
		if _, is_infer := parent.node.(^ast.Ts_Infer_Type); is_infer {
			cur := b.current_scope_id
			steps := 0
			max_steps := int(scoping_scope_count(&b.sem.scoping))
			for !syntax.scope_id_is_none(cur) && int(cur) < max_steps && steps < max_steps {
				if .TS_Conditional in scoping_scope_flags(&b.sem.scoping, cur) {
					target_scope = cur
					break
				}
				cur = scoping_scope_parent(&b.sem.scoping, cur)
				steps += 1
			}
		}
	}
	param.name.symbol_id = _declare_symbol_on_scope(
		b,
		param.name.span,
		param.name.name,
		target_scope,
		{.Type_Parameter},
		TS_EXCLUDES_TYPE_PARAMETER,
	)
}

// =============================================================================
// TS Namespace Instantiation Classifier (mirrors Oxc binder.rs)
// =============================================================================

@(require_results)
_ts_module_is_external :: #force_inline proc "contextless" (decl: ^ast.Ts_Module_Declaration) -> bool {
	if decl == nil {
		return false
	}
	_, is_str := decl.name.(^ast.String_Literal)
	return decl.kind == .Module && is_str
}

@(require_results)
_ts_module_is_global :: #force_inline proc "contextless" (decl: ^ast.Ts_Module_Declaration) -> bool {
	return decl != nil && decl.kind == .Global
}

@(require_results)
_ts_module_is_namespace :: #force_inline proc "contextless" (decl: ^ast.Ts_Module_Declaration) -> bool {
	if decl == nil || decl.kind == .Global {
		return false
	}
	_, is_ident := decl.name.(^ast.Binding_Ident)
	return is_ident
}

@(require_results)
_get_module_instance_state :: proc(b: ^Semantic_Builder, decl: ^ast.Ts_Module_Declaration) -> Module_Instance_State {
	if decl == nil {
		return .Non_Instantiated
	}
	if cached, ok := b.module_instance_cache[rawptr(decl)]; ok {
		return cached
	}

	state := Module_Instance_State.Non_Instantiated
	if _ts_module_is_external(decl) && decl.body == nil {
		state = .Instantiated
		b.module_instance_cache[rawptr(decl)] = state
		return state
	}

	switch body in decl.body {
	case ^ast.Ts_Module_Declaration:
		state = _get_module_instance_state(b, body)
	case ^ast.Ts_Module_Block:
		if body != nil {
			for stmt in body.body {
				st := _get_stmt_instance_state(b, stmt, body.body)
				if st != .Non_Instantiated {
					state = st
					break
				}
			}
		}
	}

	b.module_instance_cache[rawptr(decl)] = state
	return state
}

@(require_results)
_get_stmt_instance_state :: proc(
	b: ^Semantic_Builder,
	stmt: ast.Stmt,
	block_stmts: []ast.Stmt,
) -> Module_Instance_State {
	key := ast.stmt_rawptr(stmt)
	if key == nil {
		return .Non_Instantiated
	}
	if cached, ok := b.module_instance_cache[key]; ok {
		return cached
	}

	state := Module_Instance_State.Instantiated
	#partial switch s in stmt {
	case ^ast.Ts_Interface_Declaration, ^ast.Ts_Type_Alias_Declaration, ^ast.Ts_Import_Equals_Declaration:
		state = .Non_Instantiated
	case ^ast.Ts_Enum_Declaration:
		if s != nil && s.is_const {
			state = .Const_Enum_Only
		} else {
			state = .Instantiated
		}
	case ^ast.Export_Default_Declaration:
		if s != nil {
			if _, is_iface := s.declaration.(^ast.Ts_Interface_Declaration); is_iface {
				state = .Non_Instantiated
			}
		}
	case ^ast.Export_Declaration:
		if s != nil {
			switch d in s.declaration {
			case ^ast.Ts_Module_Declaration:
				state = _get_module_instance_state(b, d)
			case ^ast.Ts_Interface_Declaration, ^ast.Ts_Type_Alias_Declaration:
				state = .Non_Instantiated
			case ^ast.Variable_Declaration,
			     ^ast.Function_Node,
			     ^ast.Class_Node,
			     ^ast.Ts_Enum_Declaration,
			     ^ast.Ts_Import_Equals_Declaration:
				state = .Instantiated
			}
		}
	case ^ast.Export_Named_Declaration:
		if s != nil {
			state = .Non_Instantiated
			for spec in s.specifiers {
				if spec == nil {
					continue
				}
				st := _get_alias_target_instance_state(b, spec, block_stmts)
				if st != .Non_Instantiated {
					state = st
					break
				}
			}
		}
	case ^ast.Ts_Module_Declaration:
		state = _get_module_instance_state(b, s)
	}

	b.module_instance_cache[key] = state
	return state
}

_Match_Name_Ctx :: struct {
	target: string,
	found:  bool,
}

_match_name_cb :: proc(ident: ^ast.Binding_Ident, user_data: rawptr) {
	ctx := (^_Match_Name_Ctx)(user_data)
	if ident != nil && ident.name == ctx.target {
		ctx.found = true
	}
}

@(require_results)
_stmt_declares_name :: proc(stmt: ast.Stmt, target: string) -> bool {
	#partial switch s in stmt {
	case ^ast.Variable_Declaration:
		ctx := _Match_Name_Ctx{target = target}
		ecmascript.bound_names_of_var_decl(s, _match_name_cb, &ctx)
		return ctx.found
	case ^ast.Function_Node:
		return s != nil && s.name != nil && s.name.name == target
	case ^ast.Class_Node:
		return s != nil && s.name != nil && s.name.name == target
	case ^ast.Ts_Enum_Declaration:
		return s != nil && s.name != nil && s.name.name == target
	case ^ast.Ts_Type_Alias_Declaration:
		return s != nil && s.name != nil && s.name.name == target
	case ^ast.Ts_Interface_Declaration:
		return s != nil && s.name != nil && s.name.name == target
	case ^ast.Ts_Module_Declaration:
		if s != nil {
			if id, ok := s.name.(^ast.Binding_Ident); ok && id != nil {
				return id.name == target
			}
		}
	case ^ast.Ts_Import_Equals_Declaration:
		return s != nil && s.name != nil && s.name.name == target
	case ^ast.Export_Declaration:
		if s != nil {
			ctx := _Match_Name_Ctx{target = target}
			ecmascript.bound_names_of_decl(s.declaration, _match_name_cb, &ctx)
			return ctx.found
		}
	case ^ast.Export_Default_Declaration:
		if s != nil {
			switch d in s.declaration {
			case ^ast.Function_Node:
				return d != nil && d.name != nil && d.name.name == target
			case ^ast.Class_Node:
				return d != nil && d.name != nil && d.name.name == target
			case ^ast.Ts_Interface_Declaration:
				return d != nil && d.name != nil && d.name.name == target
			case ast.Expr:
			}
		}
	}
	return false
}

@(require_results)
_get_alias_target_instance_state :: proc(
	b: ^Semantic_Builder,
	spec: ^ast.Export_Specifier,
	block_stmts: []ast.Stmt,
) -> Module_Instance_State {
	local_ident, is_ref := spec.local.(^ast.Ident_Ref)
	if !is_ref || local_ident == nil {
		return .Instantiated
	}
	name := local_ident.name

	for stmt in block_stmts {
		if _stmt_declares_name(stmt, name) {
			if _, is_imp_eq := stmt.(^ast.Ts_Import_Equals_Declaration); is_imp_eq {
				return .Instantiated
			}
			return _get_stmt_instance_state(b, stmt, nil)
		}
	}

	// Walk enclosing block/module/program ancestors on the ancestry stack.
	n := ancestry_len(&b.ancestry)
	for i := n - 2; i >= 0; i -= 1 {
		f, _ := ancestry_index(&b.ancestry, i)
		stmts: []ast.Stmt
		#partial switch node in f.node {
		case ^ast.Program:
			stmts = node.body
		case ^ast.Ts_Module_Block:
			stmts = node.body
		case ^ast.Block_Stmt:
			stmts = node.body
		case:
			continue
		}
		for stmt in stmts {
			if _stmt_declares_name(stmt, name) {
				if _, is_imp_eq := stmt.(^ast.Ts_Import_Equals_Declaration); is_imp_eq {
					return .Instantiated
				}
				return _get_stmt_instance_state(b, stmt, nil)
			}
		}
	}

	return .Instantiated
}

// =============================================================================
// Class Table Declaration Helpers
// =============================================================================

_declare_class_body :: proc(b: ^Semantic_Builder, cls: ^ast.Class_Node, body: ^ast.Class_Body) {
	if !b.build_class_table || cls == nil || body == nil {
		return
	}
	cid := class_table_enter_class(
		&b.sem.class_table,
		cls.id,
		.Abstract in cls.flags,
		cls.super_class != nil,
	)
	cls.class_id = cid

	for elem in body.body {
		switch e in elem {
		case ^ast.Property_Definition:
			if e != nil {
				_class_table_record_key(
					b,
					cid,
					e.key,
					.Computed in e.flags,
					{.Property},
					.Static in e.flags,
					.Abstract in e.flags,
					.Override in e.flags,
				)
			}
		case ^ast.Accessor_Property:
			if e != nil {
				_class_table_record_key(
					b,
					cid,
					e.key,
					.Computed in e.flags,
					{.Accessor},
					.Static in e.flags,
					.Abstract in e.flags,
					.Override in e.flags,
				)
			}
		case ^ast.Method_Definition:
			if e == nil || e.kind == .Constructor {
				continue
			}
			if e.value != nil && (e.value.kind == .TS_Empty_Body_Function || e.value.kind == .TS_Declare_Function) {
				continue
			}
			mflags: syntax.Class_Element_Flags
			switch e.kind {
			case .Method:
				mflags = {.Method}
			case .Get:
				mflags = {.Method, .Getter}
			case .Set:
				mflags = {.Method, .Setter}
			case .Constructor:
				continue
			}
			_class_table_record_key(
				b,
				cid,
				e.key,
				.Computed in e.flags,
				mflags,
				.Static in e.flags,
				.Abstract in e.flags,
				.Override in e.flags,
			)
		case ^ast.Static_Block, ^ast.Ts_Index_Signature:
		}
	}
}

_class_table_record_key :: proc(
	b: ^Semantic_Builder,
	cid: syntax.Class_Id,
	key: ast.Property_Key,
	computed: bool,
	flags: syntax.Class_Element_Flags,
	is_static: bool,
	is_abstract: bool,
	is_override: bool,
) {
	is_private := false
	name: string
	name_ok := false
	span := ast.property_key_span(key)

	if priv, is_priv := key.(^ast.Private_Ident); is_priv && priv != nil {
		is_private = true
		name = priv.name
		name_ok = len(name) > 0
		span = priv.span
	} else {
		name, name_ok = ecmascript.prop_name(key, computed)
	}

	if !name_ok {
		return
	}
	atom, err := scoping_intern(&b.sem.scoping, name)
	if err != nil {
		return
	}
	_ = class_table_add_element(
		&b.sem.class_table,
		cid,
		Class_Element_Record{
			name        = atom,
			span        = span,
			flags       = flags,
			is_private  = is_private,
			is_static   = is_static,
			is_abstract = is_abstract,
			is_override = is_override,
		},
	)
}

// =============================================================================
// Program & Statement Visitors
// =============================================================================

_visit_program :: proc(b: ^Semantic_Builder, prog: ^ast.Program) {
	error_harness := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		error_harness = cfg.attach_error_harness(&b.cfg_builder, .Error_Implicit)
		_ = cfg.new_basic_block_normal(&b.cfg_builder, prog.id)
	}

	// Program root scope has no parent.
	root_flags := syntax.Scope_Flags{.Top}
	if b.sem.is_module || _has_use_strict_directive(prog.directives) {
		root_flags |= {.Strict_Mode}
	}
	root_scope := scoping_add_scope(&b.sem.scoping, syntax.SCOPE_ID_NONE, prog.id, root_flags)
	b.current_scope_id = root_scope
	prog.scope_id = root_scope

	// Push Program onto ancestry & Ast_Nodes (self-parented root matches Oxc).
	ancestry_push(
		&b.ancestry,
		Ancestor_Frame{
			node     = prog,
			node_id  = prog.id,
			scope_id = root_scope,
		},
	)
	if b.build_nodes {
		cfg_block := b.cfg_builder.current_block if b.build_cfg else cfg.BLOCK_ID_NONE
		ast_nodes_push_kind(&b.sem.nodes, prog, .Program, prog.id, prog.id, root_scope, cfg_block, {})
	}

	_enter_ambient(b, b.sem.is_dts)

	// Dialect enter hook (zero cost when nil).
	if hooks := b.opts.dialect_hooks; hooks != nil && hooks.on_enter_root != nil {
		dctx := Dialect_Ctx{builder = b, user_data = hooks.user_data}
		hooks.on_enter_root(&dctx, prog)
	}

	if prog.hashbang != nil {
		_enter_node(b, prog.hashbang, prog.hashbang.id)
		_leave_node(b, prog.hashbang)
	}

	for d in prog.directives {
		_visit_directive(b, d)
	}

	_visit_stmts(b, prog.body)

	// Dialect exit hook (runs while root scope and CFG error harness are active,
	// before reference resolution so synthetic template references resolve cleanly).
	if hooks := b.opts.dialect_hooks; hooks != nil && hooks.on_exit_root != nil {
		dctx := Dialect_Ctx{builder = b, user_data = hooks.user_data}
		hooks.on_exit_root(&dctx, prog)
	}

	if b.build_cfg {
		cfg.release_error_harness(&b.cfg_builder, error_harness)
	}

	_resolve_all_references(b)

	_leave_node(b, prog)
	_leave_ambient(b, b.sem.is_dts)
}

_visit_directive :: proc(b: ^Semantic_Builder, d: ^ast.Directive) {
	if d == nil {
		return
	}
	_enter_node(b, d, d.id)
	if d.expression != nil {
		_enter_node(b, d.expression, d.expression.id)
		_leave_node(b, d.expression)
	}
	_leave_node(b, d)
}

_visit_stmts :: proc(b: ^Semantic_Builder, stmts: []ast.Stmt) {
	for s in stmts {
		_visit_stmt(b, s)
	}
}

_visit_stmt :: proc(b: ^Semantic_Builder, stmt: ast.Stmt) {
	if stmt == nil {
		return
	}
	if intrinsics.unlikely(b.visit_depth >= SEMANTIC_MAX_VISIT_DEPTH) {
		return
	}
	b.visit_depth += 1
	defer b.visit_depth -= 1
	switch s in stmt {
	case ^ast.Invalid_Stmt:
		if s != nil {
			_visit_leaf_node(b, s, s.id)
		}
	case ^ast.Block_Stmt:
		_visit_block_stmt(b, s)
	case ^ast.Empty_Stmt:
		if s != nil {
			if b.track_leaves {
				_enter_node(b, s, s.id)
				if b.build_cfg {
					cfg.push_statement(&b.cfg_builder, s.id)
				}
				_leave_node_no_check(b)
			}
		}
	case ^ast.Expr_Stmt:
		if s != nil {
			_enter_node(b, s, s.id)
			if b.build_cfg {
				cfg.push_statement(&b.cfg_builder, s.id)
			}
			_visit_expr(b, s.expression)
			_leave_node_no_check(b)
		}
	case ^ast.If_Stmt:
		_visit_if_stmt(b, s)
	case ^ast.Do_While_Stmt:
		_visit_do_while_stmt(b, s)
	case ^ast.While_Stmt:
		_visit_while_stmt(b, s)
	case ^ast.For_Stmt:
		_visit_for_stmt(b, s)
	case ^ast.For_In_Stmt:
		_visit_for_in_stmt(b, s)
	case ^ast.For_Of_Stmt:
		_visit_for_of_stmt(b, s)
	case ^ast.Continue_Stmt:
		_visit_continue_stmt(b, s)
	case ^ast.Break_Stmt:
		_visit_break_stmt(b, s)
	case ^ast.Return_Stmt:
		_visit_return_stmt(b, s)
	case ^ast.With_Stmt:
		_visit_with_stmt(b, s)
	case ^ast.Switch_Stmt:
		_visit_switch_stmt(b, s)
	case ^ast.Labeled_Stmt:
		_visit_labeled_stmt(b, s)
	case ^ast.Throw_Stmt:
		_visit_throw_stmt(b, s)
	case ^ast.Try_Stmt:
		_visit_try_stmt(b, s)
	case ^ast.Debugger_Stmt:
		if s != nil {
			_enter_node(b, s, s.id)
			if b.build_cfg {
				cfg.push_statement(&b.cfg_builder, s.id)
			}
			_leave_node(b, s)
		}
	case ^ast.Variable_Declaration:
		_visit_variable_declaration(b, s)
	case ^ast.Function_Node:
		_visit_function(b, s, {.Function})
	case ^ast.Class_Node:
		_visit_class(b, s)
	case ^ast.Ts_Enum_Declaration:
		_visit_ts_enum_declaration(b, s)
	case ^ast.Ts_Type_Alias_Declaration:
		_visit_ts_type_alias_declaration(b, s)
	case ^ast.Ts_Interface_Declaration:
		_visit_ts_interface_declaration(b, s)
	case ^ast.Ts_Module_Declaration:
		_visit_ts_module_declaration(b, s)
	case ^ast.Ts_Import_Equals_Declaration:
		_visit_ts_import_equals_declaration(b, s)
	case ^ast.Import_Declaration:
		_visit_import_declaration(b, s)
	case ^ast.Export_Declaration:
		_visit_export_declaration(b, s)
	case ^ast.Export_Named_Declaration:
		_visit_export_named_declaration(b, s)
	case ^ast.Export_From_Declaration:
		_visit_export_from_declaration(b, s)
	case ^ast.Export_Default_Declaration:
		_visit_export_default_declaration(b, s)
	case ^ast.Export_All_Declaration:
		_visit_export_all_declaration(b, s)
	case ^ast.Ts_Export_Assignment:
		_visit_ts_export_assignment(b, s)
	case ^ast.Ts_Namespace_Export_Declaration:
		if s != nil {
			_enter_node(b, s, s.id)
			_visit_ident_name(b, s.name)
			_leave_node(b, s)
		}
	}
}

_visit_block_stmt :: proc(b: ^Semantic_Builder, stmt: ^ast.Block_Stmt) {
	if stmt == nil {
		return
	}
	_enter_node(b, stmt, stmt.id)
	if b.build_cfg {
		cfg.push_statement(&b.cfg_builder, stmt.id)
	}

	parent_scope := b.current_scope_id
	stmt.scope_id = _enter_scope(b, stmt.id, {})

	prev_catch_body := b.catch_body_scope_id
	if .Catch_Clause in scoping_scope_flags(&b.sem.scoping, parent_scope) {
		b.catch_body_scope_id = stmt.scope_id
	}

	_visit_stmts(b, stmt.body)

	b.catch_body_scope_id = prev_catch_body
	_leave_scope(b)
	_leave_node_no_check(b)
}

_visit_if_stmt :: proc(b: ^Semantic_Builder, stmt: ^ast.If_Stmt) {
	if stmt == nil {
		return
	}
	_enter_node(b, stmt, stmt.id)
	if b.build_cfg {
		cfg.push_statement(&b.cfg_builder, stmt.id)
	}

	before_if := cfg.BLOCK_ID_NONE
	cond_bb := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		before_if = b.cfg_builder.current_block
		cond_bb = cfg.new_basic_block_normal(&b.cfg_builder, stmt.id)
		cfg.record_ast_nodes(&b.cfg_builder)
	}

	_visit_expr(b, stmt.test)

	test_node_id := syntax.NODE_ID_NONE
	after_test := cfg.BLOCK_ID_NONE
	conseq_start := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		test_node_id = cfg.retrieve_recorded_ast_node(&b.cfg_builder)
		cfg.append_condition_to(&b.cfg_builder, cond_bb, test_node_id)
		after_test = b.cfg_builder.current_block
		conseq_start = cfg.new_basic_block_normal(&b.cfg_builder, ast.stmt_id(stmt.consequent))
	}

	_visit_stmt(b, stmt.consequent)

	after_conseq := b.cfg_builder.current_block if b.build_cfg else cfg.BLOCK_ID_NONE
	alt_start := cfg.BLOCK_ID_NONE
	after_alt := cfg.BLOCK_ID_NONE
	has_alt := stmt.alternate != nil

	if has_alt {
		if b.build_cfg {
			alt_start = cfg.new_basic_block_normal(&b.cfg_builder, ast.stmt_id(stmt.alternate))
		}
		_visit_stmt(b, stmt.alternate)
		if b.build_cfg {
			after_alt = b.cfg_builder.current_block
		}
	}

	if b.build_cfg {
		_ = cfg.add_edge(&b.sem.cfg_graph, before_if, cond_bb, .Normal)
		_ = cfg.add_edge(&b.sem.cfg_graph, after_test, conseq_start, .True_Branch, test_node_id)

		if has_alt {
			after_if := cfg.new_basic_block_normal(&b.cfg_builder)
			_ = cfg.add_edge(&b.sem.cfg_graph, after_conseq, after_if, .Normal)
			_ = cfg.add_edge(&b.sem.cfg_graph, after_test, alt_start, .False_Branch, test_node_id)
			_ = cfg.add_edge(&b.sem.cfg_graph, after_alt, after_if, .Normal)
		} else {
			implicit_else := cfg.new_basic_block_normal(&b.cfg_builder, stmt.id, {.Implicit_Else})
			after_if := cfg.new_basic_block_normal(&b.cfg_builder)
			_ = cfg.add_edge(&b.sem.cfg_graph, after_conseq, after_if, .Normal)
			_ = cfg.add_edge(&b.sem.cfg_graph, after_test, implicit_else, .False_Branch, test_node_id)
			_ = cfg.add_edge(&b.sem.cfg_graph, implicit_else, after_if, .Normal)
		}
	}

	_leave_node(b, stmt)
}

_visit_while_stmt :: proc(b: ^Semantic_Builder, stmt: ^ast.While_Stmt) {
	if stmt == nil {
		return
	}
	_enter_node(b, stmt, stmt.id)
	if b.build_cfg {
		cfg.push_statement(&b.cfg_builder, stmt.id)
	}

	before_while := cfg.BLOCK_ID_NONE
	cond_bb := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		before_while = b.cfg_builder.current_block
		cond_bb = cfg.new_basic_block_normal(&b.cfg_builder, stmt.id)
		cfg.record_ast_nodes(&b.cfg_builder)
	}

	_visit_expr(b, stmt.test)

	test_node_id := syntax.NODE_ID_NONE
	after_test := cfg.BLOCK_ID_NONE
	body_bb := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		test_node_id = cfg.retrieve_recorded_ast_node(&b.cfg_builder)
		cfg.append_condition_to(&b.cfg_builder, cond_bb, test_node_id)
		after_test = b.cfg_builder.current_block
		body_bb = cfg.new_basic_block_normal(&b.cfg_builder, ast.stmt_id(stmt.body))
		cfg.ctx_new(&b.cfg_builder, {.Break, .Continue})
	}

	_visit_stmt(b, stmt.body)

	if b.build_cfg {
		after_body := b.cfg_builder.current_block
		after_while := cfg.new_basic_block_normal(&b.cfg_builder)

		_ = cfg.add_edge(&b.sem.cfg_graph, before_while, cond_bb, .Normal)
		_ = cfg.add_edge(&b.sem.cfg_graph, after_test, body_bb, .True_Branch, test_node_id)
		_ = cfg.add_edge(&b.sem.cfg_graph, after_body, cond_bb, .Backedge)
		_ = cfg.add_edge(&b.sem.cfg_graph, after_test, after_while, .False_Branch, test_node_id)

		cfg.ctx_set_break_jmp(&b.cfg_builder, after_while)
		cfg.ctx_set_continue_jmp(&b.cfg_builder, cond_bb)
		cfg.ctx_resolve_with_upper_label(&b.cfg_builder)
	}

	_leave_node(b, stmt)
}

_visit_do_while_stmt :: proc(b: ^Semantic_Builder, stmt: ^ast.Do_While_Stmt) {
	if stmt == nil {
		return
	}
	_enter_node(b, stmt, stmt.id)
	if b.build_cfg {
		cfg.push_statement(&b.cfg_builder, stmt.id)
	}

	before_do := cfg.BLOCK_ID_NONE
	start_body := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		before_do = b.cfg_builder.current_block
		start_body = cfg.new_basic_block_normal(&b.cfg_builder, ast.stmt_id(stmt.body))
		cfg.ctx_new(&b.cfg_builder, {.Break, .Continue})
	}

	_visit_stmt(b, stmt.body)

	after_body := cfg.BLOCK_ID_NONE
	cond_bb := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		after_body = b.cfg_builder.current_block
		cond_bb = cfg.new_basic_block_normal(&b.cfg_builder, stmt.id)
		cfg.record_ast_nodes(&b.cfg_builder)
	}

	_visit_expr(b, stmt.test)

	if b.build_cfg {
		test_node_id := cfg.retrieve_recorded_ast_node(&b.cfg_builder)
		cfg.append_condition_to(&b.cfg_builder, cond_bb, test_node_id)
		end_cond := b.cfg_builder.current_block
		end_do := cfg.new_basic_block_normal(&b.cfg_builder)

		_ = cfg.add_edge(&b.sem.cfg_graph, before_do, start_body, .Normal)
		_ = cfg.add_edge(&b.sem.cfg_graph, after_body, cond_bb, .Normal)

		cfg.ctx_set_break_jmp(&b.cfg_builder, end_do)
		cfg.ctx_set_continue_jmp(&b.cfg_builder, cond_bb)
		cfg.ctx_resolve_with_upper_label(&b.cfg_builder)

		_ = cfg.add_edge(&b.sem.cfg_graph, end_cond, end_do, .False_Branch, test_node_id)
		_ = cfg.add_edge(&b.sem.cfg_graph, end_cond, start_body, .Backedge, test_node_id)
	}

	_leave_node(b, stmt)
}

_visit_for_stmt :: proc(b: ^Semantic_Builder, stmt: ^ast.For_Stmt) {
	if stmt == nil {
		return
	}
	_enter_node(b, stmt, stmt.id)
	if b.build_cfg {
		cfg.push_statement(&b.cfg_builder, stmt.id)
	}
	stmt.scope_id = _enter_scope(b, stmt.id, {})

	if stmt.init != nil {
		switch init in stmt.init {
		case ^ast.Variable_Declaration:
			_visit_variable_declaration(b, init)
		case ast.Expr:
			_visit_expr(b, init)
		}
	}

	before_for := cfg.BLOCK_ID_NONE
	test_bb := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		before_for = b.cfg_builder.current_block
		test_bb = cfg.new_basic_block_normal(&b.cfg_builder, stmt.id)
	}

	test_node_id := syntax.NODE_ID_NONE
	if stmt.test != nil {
		if b.build_cfg {
			cfg.record_ast_nodes(&b.cfg_builder)
		}
		_visit_expr(b, stmt.test)
		if b.build_cfg {
			test_node_id = cfg.retrieve_recorded_ast_node(&b.cfg_builder)
			cfg.append_condition_to(&b.cfg_builder, test_bb, test_node_id)
		}
	}

	after_test := cfg.BLOCK_ID_NONE
	update_bb := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		after_test = b.cfg_builder.current_block
		update_bb = cfg.new_basic_block_normal(&b.cfg_builder)
	}

	if stmt.update != nil {
		_visit_expr(b, stmt.update)
	}

	after_update := cfg.BLOCK_ID_NONE
	body_bb := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		after_update = b.cfg_builder.current_block
		body_bb = cfg.new_basic_block_normal(&b.cfg_builder, ast.stmt_id(stmt.body))
		cfg.ctx_new(&b.cfg_builder, {.Break, .Continue})
	}

	_visit_stmt(b, stmt.body)

	if b.build_cfg {
		after_body := b.cfg_builder.current_block
		after_for := cfg.new_basic_block_normal(&b.cfg_builder)

		_ = cfg.add_edge(&b.sem.cfg_graph, before_for, test_bb, .Normal)
		_ = cfg.add_edge(&b.sem.cfg_graph, after_test, body_bb, .Jump, test_node_id)
		_ = cfg.add_edge(&b.sem.cfg_graph, after_body, update_bb, .Backedge)
		_ = cfg.add_edge(&b.sem.cfg_graph, after_update, test_bb, .Backedge)
		if stmt.test != nil {
			_ = cfg.add_edge(&b.sem.cfg_graph, after_test, after_for, .Normal, test_node_id)
		} else {
			cfg.block_mark_unreachable(&b.sem.cfg_graph, after_for)
		}

		cfg.ctx_set_break_jmp(&b.cfg_builder, after_for)
		cfg.ctx_set_continue_jmp(&b.cfg_builder, update_bb)
		cfg.ctx_resolve_with_upper_label(&b.cfg_builder)
	}

	_leave_scope(b)
	_leave_node(b, stmt)
}

_visit_for_left :: proc(b: ^Semantic_Builder, left: ast.For_Left) {
	if left == nil {
		return
	}
	switch l in left {
	case ^ast.Variable_Declaration:
		_visit_variable_declaration(b, l)
	case ast.Assign_Target:
		_visit_assign_target(b, l)
	}
}

_visit_for_in_stmt :: proc(b: ^Semantic_Builder, stmt: ^ast.For_In_Stmt) {
	if stmt == nil {
		return
	}
	_enter_node(b, stmt, stmt.id)
	if b.build_cfg {
		cfg.push_statement(&b.cfg_builder, stmt.id)
	}
	stmt.scope_id = _enter_scope(b, stmt.id, {})

	_visit_for_left(b, stmt.left)

	before_for := cfg.BLOCK_ID_NONE
	prep_bb := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		before_for = b.cfg_builder.current_block
		prep_bb = cfg.new_basic_block_normal(&b.cfg_builder, stmt.id)
		cfg.record_ast_nodes(&b.cfg_builder)
	}

	_visit_expr(b, stmt.right)

	end_prep := cfg.BLOCK_ID_NONE
	iter_bb := cfg.BLOCK_ID_NONE
	body_bb := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		right_node_id := cfg.retrieve_recorded_ast_node(&b.cfg_builder)
		end_prep = b.cfg_builder.current_block
		iter_bb = cfg.new_basic_block_normal(&b.cfg_builder, stmt.id)
		cfg.append_iteration(&b.cfg_builder, right_node_id, false)
		body_bb = cfg.new_basic_block_normal(&b.cfg_builder, ast.stmt_id(stmt.body))
		cfg.ctx_new(&b.cfg_builder, {.Break, .Continue})
	}

	_visit_stmt(b, stmt.body)

	if b.build_cfg {
		end_body := b.cfg_builder.current_block
		after_for := cfg.new_basic_block_normal(&b.cfg_builder)
		_ = cfg.add_edge(&b.sem.cfg_graph, before_for, prep_bb, .Normal)
		_ = cfg.add_edge(&b.sem.cfg_graph, end_prep, iter_bb, .Normal)
		_ = cfg.add_edge(&b.sem.cfg_graph, iter_bb, body_bb, .Jump)
		_ = cfg.add_edge(&b.sem.cfg_graph, end_body, iter_bb, .Backedge)
		_ = cfg.add_edge(&b.sem.cfg_graph, iter_bb, after_for, .Normal)

		cfg.ctx_set_break_jmp(&b.cfg_builder, after_for)
		cfg.ctx_set_continue_jmp(&b.cfg_builder, iter_bb)
		cfg.ctx_resolve_with_upper_label(&b.cfg_builder)
	}

	_leave_scope(b)
	_leave_node(b, stmt)
}

_visit_for_of_stmt :: proc(b: ^Semantic_Builder, stmt: ^ast.For_Of_Stmt) {
	if stmt == nil {
		return
	}
	_enter_node(b, stmt, stmt.id)
	if b.build_cfg {
		cfg.push_statement(&b.cfg_builder, stmt.id)
	}
	stmt.scope_id = _enter_scope(b, stmt.id, {})

	_visit_for_left(b, stmt.left)

	before_for := cfg.BLOCK_ID_NONE
	prep_bb := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		before_for = b.cfg_builder.current_block
		prep_bb = cfg.new_basic_block_normal(&b.cfg_builder, stmt.id)
		cfg.record_ast_nodes(&b.cfg_builder)
	}

	_visit_expr(b, stmt.right)

	end_prep := cfg.BLOCK_ID_NONE
	iter_bb := cfg.BLOCK_ID_NONE
	body_bb := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		right_node_id := cfg.retrieve_recorded_ast_node(&b.cfg_builder)
		end_prep = b.cfg_builder.current_block
		iter_bb = cfg.new_basic_block_normal(&b.cfg_builder, stmt.id)
		cfg.append_iteration(&b.cfg_builder, right_node_id, true)
		body_bb = cfg.new_basic_block_normal(&b.cfg_builder, ast.stmt_id(stmt.body))
		cfg.ctx_new(&b.cfg_builder, {.Break, .Continue})
	}

	_visit_stmt(b, stmt.body)

	if b.build_cfg {
		end_body := b.cfg_builder.current_block
		after_for := cfg.new_basic_block_normal(&b.cfg_builder)
		_ = cfg.add_edge(&b.sem.cfg_graph, before_for, prep_bb, .Normal)
		_ = cfg.add_edge(&b.sem.cfg_graph, end_prep, iter_bb, .Normal)
		_ = cfg.add_edge(&b.sem.cfg_graph, iter_bb, body_bb, .Jump)
		_ = cfg.add_edge(&b.sem.cfg_graph, end_body, iter_bb, .Backedge)
		_ = cfg.add_edge(&b.sem.cfg_graph, iter_bb, after_for, .Normal)

		cfg.ctx_set_break_jmp(&b.cfg_builder, after_for)
		cfg.ctx_set_continue_jmp(&b.cfg_builder, iter_bb)
		cfg.ctx_resolve_with_upper_label(&b.cfg_builder)
	}

	_leave_scope(b)
	_leave_node(b, stmt)
}

_visit_break_stmt :: proc(b: ^Semantic_Builder, stmt: ^ast.Break_Stmt) {
	if stmt == nil {
		return
	}
	_enter_node(b, stmt, stmt.id)

	if stmt.label != nil {
		_reference_label(b, stmt.label)
		_visit_label_ident(b, stmt.label)
	}

	if b.build_cfg {
		if stmt.label != nil {
			cfg.append_break(&b.cfg_builder, stmt.id, stmt.label.name, true)
		} else {
			cfg.append_break(&b.cfg_builder, stmt.id)
		}
	}

	_leave_node(b, stmt)
}

_visit_continue_stmt :: proc(b: ^Semantic_Builder, stmt: ^ast.Continue_Stmt) {
	if stmt == nil {
		return
	}
	_enter_node(b, stmt, stmt.id)

	if stmt.label != nil {
		_reference_label(b, stmt.label)
		_visit_label_ident(b, stmt.label)
	}

	if b.build_cfg {
		if stmt.label != nil {
			cfg.append_continue(&b.cfg_builder, stmt.id, stmt.label.name, true)
		} else {
			cfg.append_continue(&b.cfg_builder, stmt.id)
		}
	}

	_leave_node(b, stmt)
}

_visit_return_stmt :: proc(b: ^Semantic_Builder, stmt: ^ast.Return_Stmt) {
	if stmt == nil {
		return
	}
	_enter_node(b, stmt, stmt.id)

	has_val := stmt.argument != nil
	if has_val {
		_visit_expr(b, stmt.argument)
	}

	if b.build_cfg {
		cfg.push_return(&b.cfg_builder, has_val, stmt.id)
		cfg.append_unreachable(&b.cfg_builder)
	}

	_leave_node_no_check(b)
}

_visit_throw_stmt :: proc(b: ^Semantic_Builder, stmt: ^ast.Throw_Stmt) {
	if stmt == nil {
		return
	}
	_enter_node(b, stmt, stmt.id)
	_visit_expr(b, stmt.argument)
	if b.build_cfg {
		cfg.append_throw(&b.cfg_builder, stmt.id)
	}
	_leave_node_no_check(b)
}

_visit_with_stmt :: proc(b: ^Semantic_Builder, stmt: ^ast.With_Stmt) {
	if stmt == nil {
		return
	}
	_enter_node(b, stmt, stmt.id)
	if b.build_cfg {
		cfg.push_statement(&b.cfg_builder, stmt.id)
	}

	before_with := cfg.BLOCK_ID_NONE
	cond_bb := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		before_with = b.cfg_builder.current_block
		cond_bb = cfg.new_basic_block_normal(&b.cfg_builder, stmt.id)
	}

	_visit_expr(b, stmt.object)
	stmt.scope_id = _enter_scope(b, stmt.id, {.With})

	after_cond := cfg.BLOCK_ID_NONE
	body_bb := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		after_cond = b.cfg_builder.current_block
		body_bb = cfg.new_basic_block_normal(&b.cfg_builder, ast.stmt_id(stmt.body))
	}

	_visit_stmt(b, stmt.body)

	if b.build_cfg {
		end_body := b.cfg_builder.current_block
		after_body := cfg.new_basic_block_normal(&b.cfg_builder)
		_ = cfg.add_edge(&b.sem.cfg_graph, before_with, cond_bb, .Normal)
		_ = cfg.add_edge(&b.sem.cfg_graph, after_cond, body_bb, .Normal)
		_ = cfg.add_edge(&b.sem.cfg_graph, end_body, after_body, .Normal)
	}

	_leave_scope(b)
	_leave_node(b, stmt)
}

_Switch_Case_Span :: struct {
	start:      cfg.Block_Id,
	body_start: cfg.Block_Id,
	end:        cfg.Block_Id,
	is_default: bool,
}

_visit_switch_stmt :: proc(b: ^Semantic_Builder, stmt: ^ast.Switch_Stmt) {
	if stmt == nil {
		return
	}
	_enter_node(b, stmt, stmt.id)
	if b.build_cfg {
		cfg.push_statement(&b.cfg_builder, stmt.id)
	}

	_visit_expr(b, stmt.discriminant)
	stmt.scope_id = _enter_scope(b, stmt.id, {})

	disc_bb := cfg.BLOCK_ID_NONE
	inline_case_spans: [16]_Switch_Case_Span = ---
	inline_case_len := 0
	spill_case_spans: [dynamic]_Switch_Case_Span
	defer delete(spill_case_spans)
	have_default := false

	if b.build_cfg {
		disc_bb = b.cfg_builder.current_block
		cfg.ctx_new(&b.cfg_builder, {.Break})
		if len(stmt.cases) > len(inline_case_spans) {
			spill_case_spans.allocator = b.allocator
			_ = non_zero_reserve(&spill_case_spans, len(stmt.cases))
		}
	}

	for c in stmt.cases {
		if c == nil {
			continue
		}
		before_case := cfg.BLOCK_ID_NONE
		if b.build_cfg {
			before_case = cfg.new_basic_block_normal(&b.cfg_builder, c.id)
		}
		body_start := _visit_switch_case(b, c)
		if b.build_cfg {
			is_def := c.test == nil
			if is_def {
				have_default = true
			}
			rec := _Switch_Case_Span{
				start      = before_case,
				body_start = body_start,
				end        = b.cfg_builder.current_block,
				is_default = is_def,
			}
			if cap(spill_case_spans) == 0 && inline_case_len < len(inline_case_spans) {
				inline_case_spans[inline_case_len] = rec
				inline_case_len += 1
			} else {
				if len(spill_case_spans) == 0 && inline_case_len > 0 {
					spill_case_spans.allocator = b.allocator
					_ = non_zero_reserve(&spill_case_spans, inline_case_len + 8)
					_, _ = non_zero_append(&spill_case_spans, ..inline_case_spans[:inline_case_len])
					inline_case_len = 0
				}
				_, _ = non_zero_append(&spill_case_spans, rec)
			}
		}
	}

	if b.build_cfg {
		case_spans := spill_case_spans[:] if len(spill_case_spans) > 0 else inline_case_spans[:inline_case_len]
		for i in 0 ..< len(case_spans) {
			span := case_spans[i]
			if i + 1 < len(case_spans) {
				// Linear test-fail chain (O(N) edges instead of O(N^2)).
				_ = cfg.add_edge(&b.sem.cfg_graph, span.start, case_spans[i + 1].start, .Normal)
				// Fallthrough jumps directly to the next case's body, skipping its test expression.
				_ = cfg.add_edge(&b.sem.cfg_graph, span.end, case_spans[i + 1].body_start, .Normal)
			}
			edge_kind: cfg.Edge_Kind = .Case_Default if span.is_default else .Case_Match
			_ = cfg.add_edge(&b.sem.cfg_graph, disc_bb, span.start, edge_kind, stmt.id)
		}

		end_switch := cfg.new_basic_block_normal(&b.cfg_builder)
		if len(case_spans) > 0 {
			_ = cfg.add_edge(&b.sem.cfg_graph, case_spans[len(case_spans) - 1].end, end_switch, .Normal)
		}
		if !have_default {
			_ = cfg.add_edge(&b.sem.cfg_graph, disc_bb, end_switch, .Normal)
		}

		cfg.ctx_set_break_jmp(&b.cfg_builder, end_switch)
		cfg.ctx_resolve(&b.cfg_builder)
	}

	_leave_scope(b)
	_leave_node_no_check(b)
}

@(require_results)
_visit_switch_case :: proc(b: ^Semantic_Builder, c: ^ast.Switch_Case) -> cfg.Block_Id {
	_enter_node(b, c, c.id)

	test_node_id := syntax.NODE_ID_NONE
	if c.test != nil {
		cond_bb := cfg.BLOCK_ID_NONE
		if b.build_cfg {
			cond_bb = b.cfg_builder.current_block
			cfg.record_ast_nodes(&b.cfg_builder)
		}
		_visit_expr(b, c.test)
		if b.build_cfg {
			test_node_id = cfg.retrieve_recorded_ast_node(&b.cfg_builder)
			cfg.append_condition_to(&b.cfg_builder, cond_bb, test_node_id)
		}
	}

	body_bb := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		after_test := b.cfg_builder.current_block
		body_bb = cfg.new_basic_block_normal(&b.cfg_builder, c.id)
		edge_kind: cfg.Edge_Kind = .Case_Match if c.test != nil else .Case_Default
		_ = cfg.add_edge(&b.sem.cfg_graph, after_test, body_bb, edge_kind, test_node_id)
	}

	_visit_stmts(b, c.consequent)
	_leave_node_no_check(b)
	return body_bb
}

@(require_results)
_stmt_is_iteration :: proc "contextless" (stmt: ast.Stmt) -> bool {
	#partial switch s in stmt {
	case ^ast.For_Stmt, ^ast.For_In_Stmt, ^ast.For_Of_Stmt, ^ast.While_Stmt, ^ast.Do_While_Stmt:
		return s != nil
	}
	return false
}

_reference_label :: proc(b: ^Semantic_Builder, label: ^ast.Label_Ident) {
	if label == nil {
		return
	}
	atom, err := scoping_intern(&b.sem.scoping, label.name)
	if err != nil {
		return
	}
	entry, found, _ := label_reference(&b.labels, atom)
	if found {
		label.label_id = entry.label_id
	} else {
		label.label_id = syntax.LABEL_ID_NONE
	}
}

_visit_labeled_stmt :: proc(b: ^Semantic_Builder, stmt: ^ast.Labeled_Stmt) {
	if stmt == nil {
		return
	}
	_enter_node(b, stmt, stmt.id)
	if b.build_cfg {
		cfg.push_statement(&b.cfg_builder, stmt.id)
	}

	pushed_label := false
	label_name := ""
	if stmt.label != nil {
		label_name = stmt.label.name
		if atom, err := scoping_intern(&b.sem.scoping, stmt.label.name); err == nil {
			// Check whether target (unwrapping nested labels) is an iteration statement.
			target := stmt.body
			for {
				nested, is_lbl := target.(^ast.Labeled_Stmt)
				if !is_lbl || nested == nil {
					break
				}
				target = nested.body
			}
			lbl_id, _, _ := label_enter(&b.labels, atom, stmt.label.span, stmt.id, _stmt_is_iteration(target))
			stmt.label.label_id = lbl_id
			pushed_label = true
		}
	}

	if b.build_cfg {
		flags := cfg.Ctx_Flags{.Break}
		if _stmt_is_iteration(stmt.body) {
			flags |= {.Continue}
		}
		cfg.ctx_new(&b.cfg_builder, flags, label_name, stmt.label != nil)
	}

	_visit_label_ident(b, stmt.label)
	_visit_stmt(b, stmt.body)

	if b.build_cfg {
		after_body := b.cfg_builder.current_block
		after_labeled := cfg.new_basic_block_normal(&b.cfg_builder)
		_ = cfg.add_edge(&b.sem.cfg_graph, after_body, after_labeled, .Normal)
		cfg.ctx_set_break_jmp(&b.cfg_builder, after_labeled, label_name, stmt.label != nil)
		cfg.ctx_resolve(&b.cfg_builder)
	}

	if pushed_label {
		label_leave(&b.labels)
	}
	_leave_node(b, stmt)
}

_visit_try_stmt :: proc(b: ^Semantic_Builder, stmt: ^ast.Try_Stmt) {
	if stmt == nil {
		return
	}
	_enter_node(b, stmt, stmt.id)
	if b.build_cfg {
		cfg.push_statement(&b.cfg_builder, stmt.id)
	}

	before_try := cfg.BLOCK_ID_NONE
	error_harness := cfg.BLOCK_ID_NONE
	before_fin := cfg.BLOCK_ID_NONE
	try_start := cfg.BLOCK_ID_NONE

	if b.build_cfg {
		before_try = b.cfg_builder.current_block
		if stmt.handler != nil {
			error_harness = cfg.attach_error_harness(&b.cfg_builder, .Error_Explicit)
		}
		if stmt.finalizer != nil {
			before_fin = cfg.attach_finalizer(&b.cfg_builder)
		}
		try_start = cfg.new_basic_block_normal(&b.cfg_builder, stmt.block.id if stmt.block != nil else stmt.id)
	}

	_visit_block_stmt(b, stmt.block)

	after_try := b.cfg_builder.current_block if b.build_cfg else cfg.BLOCK_ID_NONE
	catch_end := cfg.BLOCK_ID_NONE
	has_catch := stmt.handler != nil

	if has_catch {
		if b.build_cfg {
			cfg.release_error_harness(&b.cfg_builder, error_harness)
			catch_start := cfg.new_basic_block_normal(&b.cfg_builder, stmt.handler.id)
			_ = cfg.add_edge(&b.sem.cfg_graph, error_harness, catch_start, .Normal)
		}
		_visit_catch_clause(b, stmt.handler)
		if b.build_cfg {
			catch_end = b.cfg_builder.current_block
		}
	}

	fin_end := cfg.BLOCK_ID_NONE
	has_fin := stmt.finalizer != nil

	if has_fin {
		if b.build_cfg {
			cfg.release_finalizer(&b.cfg_builder, before_fin)
			fin_start := cfg.new_basic_block_normal(&b.cfg_builder, stmt.finalizer.id)
			_ = cfg.add_edge(&b.sem.cfg_graph, before_fin, fin_start, .Normal)
		}
		_visit_block_stmt(b, stmt.finalizer)
		if b.build_cfg {
			fin_end = b.cfg_builder.current_block
		}
	}

	if b.build_cfg {
		_ = cfg.add_edge(&b.sem.cfg_graph, before_try, try_start, .Normal)
		if has_catch && !has_fin {
			after_stmt := cfg.new_basic_block_normal(&b.cfg_builder)
			_ = cfg.add_edge(&b.sem.cfg_graph, after_try, after_stmt, .Normal)
			_ = cfg.add_edge(&b.sem.cfg_graph, catch_end, after_stmt, .Normal)
		}
		if has_fin {
			after_stmt := cfg.new_basic_block_normal(&b.cfg_builder)
			if has_catch {
				both_unreach :=
					cfg.block_is_unreachable(&b.sem.cfg_graph, after_try) &&
					cfg.block_is_unreachable(&b.sem.cfg_graph, catch_end)
				edge_kind: cfg.Edge_Kind = .Unreachable if both_unreach else .Normal
				_ = cfg.add_edge(&b.sem.cfg_graph, fin_end, after_stmt, edge_kind)
			} else {
				edge_kind: cfg.Edge_Kind = .Unreachable if cfg.block_is_unreachable(&b.sem.cfg_graph, after_try) else .Join
				_ = cfg.add_edge(&b.sem.cfg_graph, fin_end, after_stmt, edge_kind)
			}
		}
	}

	_leave_node_no_check(b)
}

_visit_catch_clause :: proc(b: ^Semantic_Builder, clause: ^ast.Catch_Clause) {
	if clause == nil {
		return
	}
	_enter_node(b, clause, clause.id)
	clause.scope_id = _enter_scope(b, clause.id, {.Catch_Clause})

	if clause.param != nil {
		_visit_catch_param(b, clause.param)
	}
	_visit_block_stmt(b, clause.body)

	_leave_scope(b)
	_leave_node(b, clause)
}

_visit_catch_param :: proc(b: ^Semantic_Builder, param: ^ast.Catch_Param) {
	if param == nil {
		return
	}
	_enter_node(b, param, param.id)
	_bind_catch_param(b, param)

	unresolved_start := len(b.unresolved_refs)
	_visit_binding_pattern(b, param.pattern)
	if param.type_annotation != nil {
		_visit_ts_type_annotation(b, param.type_annotation)
	}
	_resolve_references_for_current_scope(b, unresolved_start)

	_leave_node(b, param)
}

_visit_variable_declaration :: proc(b: ^Semantic_Builder, decl: ^ast.Variable_Declaration) {
	if decl == nil {
		return
	}
	_enter_node(b, decl, decl.id)
	_enter_ambient(b, decl.declare)
	if b.build_cfg {
		cfg.push_statement(&b.cfg_builder, decl.id)
	}
	for &d in decl.declarations {
		_visit_variable_declarator(b, &d)
	}
	_leave_node(b, decl)
	_leave_ambient(b, decl.declare)
}

_visit_variable_declarator :: proc(b: ^Semantic_Builder, decl: ^ast.Variable_Declarator) {
	if decl == nil {
		return
	}
	_enter_node(b, decl, decl.id)
	_bind_variable_declarator(b, decl)
	_visit_binding_pattern(b, decl.binding)
	if decl.type_annotation != nil {
		_visit_ts_type_annotation(b, decl.type_annotation)
	}
	if decl.init != nil {
		_visit_expr(b, decl.init)
	}
	_leave_node(b, decl)
}

// =============================================================================
// Functions, Parameters & Classes
// =============================================================================

_visit_function :: proc(b: ^Semantic_Builder, fn: ^ast.Function_Node, scope_flags: syntax.Scope_Flags) {
	if fn == nil {
		return
	}

	before_fn := cfg.BLOCK_ID_NONE
	error_harness := cfg.BLOCK_ID_NONE
	fn_bb := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		before_fn = b.cfg_builder.current_block
		cfg.push_finalization_stack(&b.cfg_builder)
		error_harness = cfg.attach_error_harness(&b.cfg_builder, .Error_Implicit)
		fn_bb = cfg.new_basic_block_function(&b.cfg_builder, fn.id)
		cfg.ctx_new(&b.cfg_builder, {.Function})
	}

	_enter_node(b, fn, fn.id)
	_enter_ambient(b, .Declare in fn.flags)

	if _is_function_decl(fn) {
		_bind_function(b, fn)
	}

	eff_flags := scope_flags
	if fn.body != nil && _has_use_strict_directive(fn.body.directives) {
		eff_flags |= {.Strict_Mode}
	}
	fn.scope_id = _enter_scope(b, fn.id, eff_flags)

	if _is_function_expr(fn) {
		_bind_function(b, fn)
	}

	if fn.name != nil {
		_visit_binding_ident(b, fn.name)
	}

	if b.build_cfg {
		_ = cfg.add_edge(&b.sem.cfg_graph, before_fn, fn_bb, .New_Function)
	}

	unresolved_start := len(b.unresolved_refs)

	if fn.type_parameters != nil {
		_visit_ts_type_param_decl(b, fn.type_parameters)
	}
	if fn.this_param != nil {
		_visit_ts_this_param(b, fn.this_param)
	}
	if fn.params != nil {
		_visit_formal_parameters(b, fn.params)
	}
	if fn.return_type != nil {
		_visit_ts_type_annotation(b, fn.return_type)
	}

	_resolve_references_for_current_scope(b, unresolved_start)

	if fn.body != nil {
		_visit_function_body(b, fn.body)
	}

	if b.build_cfg {
		last_kind, _, has_last := cfg.block_last_instruction(&b.sem.cfg_graph, b.cfg_builder.current_block)
		if !has_last || last_kind != .Unreachable {
			cfg.push_implicit_return(&b.cfg_builder)
		}
		cfg.ctx_resolve_expect(&b.cfg_builder, {.Function})
		cfg.release_error_harness(&b.cfg_builder, error_harness)
		cfg.pop_finalization_stack(&b.cfg_builder)
		after_fn := cfg.new_basic_block_normal(&b.cfg_builder)
		_ = cfg.add_edge(&b.sem.cfg_graph, before_fn, after_fn, .Normal)
	}

	_leave_scope(b)
	_leave_node(b, fn)
	_leave_ambient(b, .Declare in fn.flags)
}

_visit_function_body :: proc(b: ^Semantic_Builder, body: ^ast.Function_Body) {
	if body == nil {
		return
	}
	label_push_boundary(&b.labels)
	_enter_node(b, body, body.id)
	for d in body.directives {
		_visit_directive(b, d)
	}
	_visit_stmts(b, body.statements)
	_leave_node(b, body)
	label_pop_boundary(&b.labels)
}

_visit_arrow_function_expr :: proc(b: ^Semantic_Builder, expr: ^ast.Arrow_Function_Expr) {
	if expr == nil {
		return
	}

	before_fn := cfg.BLOCK_ID_NONE
	error_harness := cfg.BLOCK_ID_NONE
	fn_bb := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		before_fn = b.cfg_builder.current_block
		cfg.push_finalization_stack(&b.cfg_builder)
		error_harness = cfg.attach_error_harness(&b.cfg_builder, .Error_Implicit)
		fn_bb = cfg.new_basic_block_function(&b.cfg_builder, expr.id)
		cfg.ctx_new(&b.cfg_builder, {.Function})
	}

	_enter_node(b, expr, expr.id)

	eff_flags := syntax.Scope_Flags{.Function, .Arrow}
	if fb, is_fb := expr.body.(^ast.Function_Body); is_fb && fb != nil && _has_use_strict_directive(fb.directives) {
		eff_flags |= {.Strict_Mode}
	}
	expr.scope_id = _enter_scope(b, expr.id, eff_flags)

	unresolved_start := len(b.unresolved_refs)

	if expr.type_parameters != nil {
		_visit_ts_type_param_decl(b, expr.type_parameters)
	}
	if expr.params != nil {
		_visit_formal_parameters(b, expr.params)
	}

	if b.build_cfg {
		_ = cfg.add_edge(&b.sem.cfg_graph, before_fn, fn_bb, .New_Function)
	}

	if expr.return_type != nil {
		_visit_ts_type_annotation(b, expr.return_type)
	}

	_resolve_references_for_current_scope(b, unresolved_start)

	switch body in expr.body {
	case ^ast.Function_Body:
		_visit_function_body(b, body)
	case ast.Expr:
		_visit_expr(b, body)
	}

	if b.build_cfg {
		last_kind, _, has_last := cfg.block_last_instruction(&b.sem.cfg_graph, b.cfg_builder.current_block)
		if !has_last || last_kind != .Unreachable {
			cfg.push_implicit_return(&b.cfg_builder)
		}
		cfg.ctx_resolve_expect(&b.cfg_builder, {.Function})
		cfg.release_error_harness(&b.cfg_builder, error_harness)
		cfg.pop_finalization_stack(&b.cfg_builder)
		b.cfg_builder.current_block = before_fn
	}

	_leave_scope(b)
	_leave_node(b, expr)
}

_visit_formal_parameters :: proc(b: ^Semantic_Builder, params: ^ast.Formal_Parameters) {
	if params == nil {
		return
	}
	excludes := TS_EXCLUDES_FUNCTION_SCOPED_VARIABLE
	if params.kind == .Arrow_Formal ||
	   params.kind == .Unique_Formal ||
	   _strict_mode(b) ||
	   !ecmascript.is_simple_parameter_list(params) {
		excludes |= {.Function_Scoped_Variable}
	}
	prev_excludes := b.formal_parameter_excludes
	b.formal_parameter_excludes = excludes

	_enter_node(b, params, params.id)
	for &item in params.items {
		_visit_formal_parameter(b, &item)
	}
	if params.rest != nil {
		_visit_formal_parameter_rest(b, params.rest)
	}
	_leave_node(b, params)

	b.formal_parameter_excludes = prev_excludes
}

_visit_parameter_decorators :: proc(b: ^Semantic_Builder, decorators: []^ast.Decorator) {
	if len(decorators) == 0 {
		return
	}
	// Parameter decorators resolve in the enclosing class scope, not the constructor scope.
	fn_scope := b.current_scope_id
	parent_scope := scoping_scope_parent(&b.sem.scoping, fn_scope)
	if !syntax.scope_id_is_none(parent_scope) {
		b.current_scope_id = parent_scope
	}
	_visit_decorators(b, decorators)
	b.current_scope_id = fn_scope
}

_visit_formal_parameter :: proc(b: ^Semantic_Builder, param: ^ast.Formal_Parameter) {
	if param == nil {
		return
	}
	_enter_node(b, param, param.id)
	ctx := _Var_Bind_Ctx{
		b        = b,
		includes = {.Function_Scoped_Variable},
		excludes = b.formal_parameter_excludes,
	}
	ecmascript.bound_names_of_pattern(param.pattern, _bind_param_cb, &ctx)

	_visit_parameter_decorators(b, param.decorators)
	_visit_binding_pattern(b, param.pattern)
	if param.type_annotation != nil {
		_visit_ts_type_annotation(b, param.type_annotation)
	}
	if param.initializer != nil {
		_visit_expr(b, param.initializer)
	}
	_leave_node(b, param)
}

_visit_formal_parameter_rest :: proc(b: ^Semantic_Builder, param: ^ast.Formal_Parameter_Rest) {
	if param == nil {
		return
	}
	_enter_node(b, param, param.id)
	if param.rest != nil {
		ctx := _Var_Bind_Ctx{
			b        = b,
			includes = {.Function_Scoped_Variable},
			excludes = TS_EXCLUDES_FUNCTION_SCOPED_VARIABLE | {.Function_Scoped_Variable},
		}
		ecmascript.bound_names_of_pattern(param.rest.argument, _bind_param_cb, &ctx)
	}
	_visit_parameter_decorators(b, param.decorators)
	if param.rest != nil {
		_visit_binding_rest_element(b, param.rest)
	}
	if param.type_annotation != nil {
		_visit_ts_type_annotation(b, param.type_annotation)
	}
	_leave_node(b, param)
}

_visit_decorators :: proc(b: ^Semantic_Builder, decorators: []^ast.Decorator) {
	for d in decorators {
		if d == nil {
			continue
		}
		_enter_node(b, d, d.id)
		_visit_expr(b, d.expression)
		_leave_node(b, d)
	}
}

_visit_class :: proc(b: ^Semantic_Builder, cls: ^ast.Class_Node) {
	if cls == nil {
		return
	}
	_enter_node(b, cls, cls.id)
	if cls.kind == .Declaration {
		_bind_class(b, cls)
	}
	_visit_decorators(b, cls.decorators)
	_enter_ambient(b, .Declare in cls.flags)
	cls.scope_id = _enter_scope(b, cls.id, {.Strict_Mode})

	if cls.kind == .Expression {
		_bind_class(b, cls)
	}
	if cls.name != nil {
		_visit_binding_ident(b, cls.name)
	}
	if cls.type_parameters != nil {
		_visit_ts_type_param_decl(b, cls.type_parameters)
	}
	if cls.super_class != nil {
		if _in_ambient(b) {
			b.current_reference_flags = {.Value_As_Type}
		}
		_visit_expr(b, cls.super_class)
		b.current_reference_flags = {}
	}
	if cls.super_type_arguments != nil {
		_visit_ts_type_param_inst(b, cls.super_type_arguments)
	}
	for impl in cls.implements {
		_visit_ts_class_implements(b, impl)
	}

	entered_class := false
	if cls.body != nil {
		entered_class = b.build_class_table
		_visit_class_body(b, cls, cls.body)
	}

	_leave_scope(b)
	_leave_node(b, cls)
	_leave_ambient(b, .Declare in cls.flags)
	if entered_class {
		class_table_leave_class(&b.sem.class_table)
	}
}

_visit_class_body :: proc(b: ^Semantic_Builder, cls: ^ast.Class_Node, body: ^ast.Class_Body) {
	_enter_node(b, body, body.id)
	_declare_class_body(b, cls, body)

	for elem in body.body {
		switch e in elem {
		case ^ast.Static_Block:
			_visit_static_block(b, e)
		case ^ast.Method_Definition:
			_visit_method_definition(b, e)
		case ^ast.Property_Definition:
			_visit_property_definition(b, e)
		case ^ast.Accessor_Property:
			_visit_accessor_property(b, e)
		case ^ast.Ts_Index_Signature:
			_visit_ts_index_signature(b, e)
		}
	}

	_leave_node(b, body)
}

_visit_static_block :: proc(b: ^Semantic_Builder, blk: ^ast.Static_Block) {
	if blk == nil {
		return
	}
	label_push_boundary(&b.labels)
	if b.build_cfg {
		cfg.ctx_new(&b.cfg_builder, {.Function})
	}
	_enter_node(b, blk, blk.id)
	blk.scope_id = _enter_scope(b, blk.id, {.Class_Static_Block, .Strict_Mode})
	_visit_stmts(b, blk.body)
	_leave_scope(b)
	_leave_node_no_check(b)
	if b.build_cfg {
		cfg.ctx_resolve_expect(&b.cfg_builder, {.Function})
	}
	label_pop_boundary(&b.labels)
}

_visit_method_definition :: proc(b: ^Semantic_Builder, m: ^ast.Method_Definition) {
	if m == nil {
		return
	}
	_enter_node(b, m, m.id)
	_visit_decorators(b, m.decorators)
	if (.Computed in m.flags) && ((.Abstract in m.flags) || _in_ambient(b)) {
		b.current_reference_flags = {.Value_As_Type}
	}
	_visit_property_key(b, m.key)
	b.current_reference_flags = {}

	fn_scope_flags := syntax.Scope_Flags{.Function}
	switch m.kind {
	case .Constructor:
		fn_scope_flags |= {.Constructor}
	case .Get:
		fn_scope_flags |= {.Get_Accessor}
	case .Set:
		fn_scope_flags |= {.Set_Accessor}
	case .Method:
	}
	_visit_function(b, m.value, fn_scope_flags)
	_leave_node(b, m)
}

_visit_property_definition :: proc(b: ^Semantic_Builder, prop: ^ast.Property_Definition) {
	if prop == nil {
		return
	}
	_enter_node(b, prop, prop.id)
	_visit_decorators(b, prop.decorators)
	_enter_ambient(b, .Declare in prop.flags)
	if (.Computed in prop.flags) && ((.Abstract in prop.flags) || _in_ambient(b)) {
		b.current_reference_flags = {.Value_As_Type}
	}
	_visit_property_key(b, prop.key)
	b.current_reference_flags = {}
	if prop.type_annotation != nil {
		_visit_ts_type_annotation(b, prop.type_annotation)
	}
	if prop.value != nil {
		_visit_expr(b, prop.value)
	}
	_leave_node(b, prop)
	_leave_ambient(b, .Declare in prop.flags)
}

_visit_accessor_property :: proc(b: ^Semantic_Builder, prop: ^ast.Accessor_Property) {
	if prop == nil {
		return
	}
	_enter_node(b, prop, prop.id)
	_visit_decorators(b, prop.decorators)
	_enter_ambient(b, .Declare in prop.flags)
	if (.Computed in prop.flags) && ((.Abstract in prop.flags) || _in_ambient(b)) {
		b.current_reference_flags = {.Value_As_Type}
	}
	_visit_property_key(b, prop.key)
	b.current_reference_flags = {}
	if prop.type_annotation != nil {
		_visit_ts_type_annotation(b, prop.type_annotation)
	}
	if prop.value != nil {
		_visit_expr(b, prop.value)
	}
	_leave_node(b, prop)
	_leave_ambient(b, .Declare in prop.flags)
}

// =============================================================================
// Modules (Import / Export)
// =============================================================================

_visit_import_declaration :: proc(b: ^Semantic_Builder, decl: ^ast.Import_Declaration) {
	if decl == nil {
		return
	}
	_enter_node(b, decl, decl.id)
	for spec in decl.specifiers {
		switch s in spec {
		case ^ast.Import_Specifier:
			if s != nil {
				_enter_node(b, s, s.id)
				_bind_import_ident(b, s.local, s.import_kind == .Type)
				_visit_module_export_name(b, s.imported)
				_visit_binding_ident(b, s.local)
				_leave_node(b, s)
			}
		case ^ast.Import_Default_Specifier:
			if s != nil {
				_enter_node(b, s, s.id)
				_bind_import_ident(b, s.local, false)
				_visit_binding_ident(b, s.local)
				_leave_node(b, s)
			}
		case ^ast.Import_Namespace_Specifier:
			if s != nil {
				_enter_node(b, s, s.id)
				_bind_import_ident(b, s.local, false)
				_visit_binding_ident(b, s.local)
				_leave_node(b, s)
			}
		}
	}
	if decl.source != nil {
		_enter_node(b, decl.source, decl.source.id)
		_leave_node(b, decl.source)
	}
	if decl.with_clause != nil {
		_visit_with_clause(b, decl.with_clause)
	}
	_leave_node(b, decl)
}

_visit_with_clause :: proc(b: ^Semantic_Builder, wc: ^ast.With_Clause) {
	if wc == nil {
		return
	}
	_enter_node(b, wc, wc.id)
	for entry in wc.with_entries {
		if entry == nil {
			continue
		}
		_enter_node(b, entry, entry.id)
		switch k in entry.key {
		case ^ast.Ident_Name:
			_visit_ident_name(b, k)
		case ^ast.String_Literal:
			if k != nil {
				_enter_node(b, k, k.id)
				_leave_node(b, k)
			}
		}
		if entry.value != nil {
			_enter_node(b, entry.value, entry.value.id)
			_leave_node(b, entry.value)
		}
		_leave_node(b, entry)
	}
	_leave_node(b, wc)
}

_visit_module_export_name :: proc(b: ^Semantic_Builder, name: ast.Module_Export_Name) {
	if name == nil {
		return
	}
	switch n in name {
	case ^ast.Ident_Name:
		_visit_ident_name(b, n)
	case ^ast.Ident_Ref:
		_visit_ident_ref(b, n)
	case ^ast.String_Literal:
		if n != nil {
			_enter_node(b, n, n.id)
			_leave_node(b, n)
		}
	}
}

_visit_export_declaration :: proc(b: ^Semantic_Builder, decl: ^ast.Export_Declaration) {
	if decl == nil {
		return
	}
	_enter_node(b, decl, decl.id)
	switch d in decl.declaration {
	case ^ast.Variable_Declaration:
		_visit_variable_declaration(b, d)
	case ^ast.Function_Node:
		_visit_function(b, d, {.Function})
	case ^ast.Class_Node:
		_visit_class(b, d)
	case ^ast.Ts_Enum_Declaration:
		_visit_ts_enum_declaration(b, d)
	case ^ast.Ts_Type_Alias_Declaration:
		_visit_ts_type_alias_declaration(b, d)
	case ^ast.Ts_Interface_Declaration:
		_visit_ts_interface_declaration(b, d)
	case ^ast.Ts_Module_Declaration:
		_visit_ts_module_declaration(b, d)
	case ^ast.Ts_Import_Equals_Declaration:
		_visit_ts_import_equals_declaration(b, d)
	}
	_leave_node(b, decl)
}

_visit_export_named_declaration :: proc(b: ^Semantic_Builder, decl: ^ast.Export_Named_Declaration) {
	if decl == nil {
		return
	}
	_enter_node(b, decl, decl.id)
	for spec in decl.specifiers {
		if spec == nil {
			continue
		}
		if decl.export_kind == .Type || spec.export_kind == .Type {
			b.current_reference_flags = {.Type}
		} else {
			b.current_reference_flags = {.Read, .Type}
		}
		_enter_node(b, spec, spec.id)
		_visit_module_export_name(b, spec.local)
		b.current_reference_flags = {}
		_visit_module_export_name(b, spec.exported)
		_leave_node(b, spec)
	}
	b.current_reference_flags = {}
	_leave_node(b, decl)
}

_visit_export_from_declaration :: proc(b: ^Semantic_Builder, decl: ^ast.Export_From_Declaration) {
	if decl == nil {
		return
	}
	_enter_node(b, decl, decl.id)
	for spec in decl.specifiers {
		if spec == nil {
			continue
		}
		_enter_node(b, spec, spec.id)
		_visit_module_export_name(b, spec.local)
		_visit_module_export_name(b, spec.exported)
		_leave_node(b, spec)
	}
	if decl.source != nil {
		_enter_node(b, decl.source, decl.source.id)
		_leave_node(b, decl.source)
	}
	if decl.with_clause != nil {
		_visit_with_clause(b, decl.with_clause)
	}
	_leave_node(b, decl)
}

_visit_export_default_declaration :: proc(b: ^Semantic_Builder, decl: ^ast.Export_Default_Declaration) {
	if decl == nil {
		return
	}
	_enter_node(b, decl, decl.id)
	if b.build_cfg {
		cfg.push_statement(&b.cfg_builder, decl.id)
	}
	switch d in decl.declaration {
	case ^ast.Function_Node:
		_visit_function(b, d, {.Function})
	case ^ast.Class_Node:
		_visit_class(b, d)
	case ^ast.Ts_Interface_Declaration:
		_visit_ts_interface_declaration(b, d)
	case ast.Expr:
		if ident, is_ident := d.(^ast.Ident_Ref); is_ident && ident != nil {
			b.current_reference_flags = {.Read, .Type}
			_visit_ident_ref(b, ident)
		} else {
			_visit_expr(b, d)
		}
	}
	_leave_node(b, decl)
}

_visit_export_all_declaration :: proc(b: ^Semantic_Builder, decl: ^ast.Export_All_Declaration) {
	if decl == nil {
		return
	}
	_enter_node(b, decl, decl.id)
	if decl.exported != nil {
		_visit_module_export_name(b, decl.exported)
	}
	if decl.source != nil {
		_enter_node(b, decl.source, decl.source.id)
		_leave_node(b, decl.source)
	}
	if decl.with_clause != nil {
		_visit_with_clause(b, decl.with_clause)
	}
	_leave_node(b, decl)
}

// =============================================================================
// Expressions & Assignment Targets
// =============================================================================

_visit_expr :: proc(b: ^Semantic_Builder, expr: ast.Expr) {
	if expr == nil {
		return
	}
	if intrinsics.unlikely(b.visit_depth >= SEMANTIC_MAX_VISIT_DEPTH) {
		return
	}
	b.visit_depth += 1
	defer b.visit_depth -= 1
	switch e in expr {
	case ^ast.Invalid_Expr:
		if e != nil {
			_visit_leaf_node(b, e, e.id)
		}
	case ^ast.Host_Expr:
		if e != nil {
			if hooks := b.opts.dialect_hooks; hooks != nil && hooks.on_host_expr != nil {
				_enter_node(b, e, e.id)
				dctx := Dialect_Ctx{builder = b, user_data = hooks.user_data}
				hooks.on_host_expr(&dctx, e)
				_leave_node_no_check(b)
			} else {
				_visit_leaf_node(b, e, e.id)
			}
		}
	case ^ast.Boolean_Literal:
		if e != nil {
			_visit_leaf_node(b, e, e.id)
		}
	case ^ast.Null_Literal:
		if e != nil {
			_visit_leaf_node(b, e, e.id)
		}
	case ^ast.Numeric_Literal:
		if e != nil {
			if b.track_leaves {
				_enter_node(b, e, e.id)
				if b.check_syntax {
					_check_number_literal(b, e)
				}
				_leave_node_no_check(b)
			} else if b.check_syntax {
				_check_number_literal(b, e)
			}
		}
	case ^ast.BigInt_Literal:
		if e != nil {
			_visit_leaf_node(b, e, e.id)
		}
	case ^ast.String_Literal:
		if e != nil {
			if b.track_leaves {
				_enter_node(b, e, e.id)
				if b.check_syntax {
					_check_string_literal(b, e)
				}
				_leave_node_no_check(b)
			} else if b.check_syntax {
				_check_string_literal(b, e)
			}
		}
	case ^ast.RegExp_Literal:
		if e != nil {
			_visit_leaf_node(b, e, e.id)
		}
	case ^ast.Ident_Ref:
		_visit_ident_ref(b, e)
	case ^ast.This_Expr:
		if e != nil {
			_visit_leaf_node(b, e, e.id)
		}
	case ^ast.Super_Expr:
		if e != nil {
			_enter_node(b, e, e.id)
			if b.check_syntax {
				_check_super(b, e)
			}
			_leave_node_no_check(b)
		}
	case ^ast.Array_Expr:
		if e != nil {
			_enter_node(b, e, e.id)
			for elem in e.elements {
				if el, is_spread := elem.(^ast.Spread_Element); is_spread {
					_visit_spread_element(b, el)
				} else if el, is_el := elem.(^ast.Elision); is_el {
					if el != nil {
						_visit_leaf_node(b, el, el.id)
					}
				} else if el, is_expr := ast.array_elem_as_expr(elem); is_expr {
					_visit_expr(b, el)
				}
			}
			_leave_node_no_check(b)
		}
	case ^ast.Object_Expr:
		_visit_object_expr(b, e)
	case ^ast.Function_Node:
		_visit_function(b, e, {.Function})
	case ^ast.Arrow_Function_Expr:
		_visit_arrow_function_expr(b, e)
	case ^ast.Class_Node:
		_visit_class(b, e)
	case ^ast.Template_Literal:
		_visit_template_literal(b, e)
	case ^ast.Tagged_Template_Expr:
		if e != nil {
			if intrinsics.unlikely(b.visit_depth >= SEMANTIC_ITER_CHAIN_DEPTH && _expr_is_postfix_chain(e.tag)) {
				_visit_postfix_chain_iter(b, e)
			} else {
				_enter_node(b, e, e.id)
				_visit_expr(b, e.tag)
				if e.type_arguments != nil {
					_visit_ts_type_param_inst(b, e.type_arguments)
				}
				_visit_template_literal(b, e.quasi)
				_leave_node_no_check(b)
			}
		}
	case ^ast.Computed_Member_Expr:
		_visit_member_expr(b, e)
	case ^ast.Static_Member_Expr:
		_visit_member_expr(b, e)
	case ^ast.Private_Field_Expr:
		_visit_member_expr(b, e)
	case ^ast.Call_Expr:
		_visit_call_expr(b, e)
	case ^ast.New_Expr:
		if e != nil {
			_enter_node(b, e, e.id)
			_visit_expr(b, e.callee)
			if e.type_arguments != nil {
				_visit_ts_type_param_inst(b, e.type_arguments)
			}
			_visit_arguments(b, e.arguments)
			_leave_node_no_check(b)
		}
	case ^ast.Import_Meta:
		if e != nil {
			_visit_leaf_node(b, e, e.id)
		}
	case ^ast.New_Target:
		if e != nil {
			_visit_leaf_node(b, e, e.id)
		}
	case ^ast.Update_Expr:
		if e != nil {
			_enter_node(b, e, e.id)
			b.current_reference_flags = {.Read, .Write}
			_visit_simple_assign_target(b, e.argument)
			b.current_reference_flags = {}
			_leave_node_no_check(b)
		}
	case ^ast.Unary_Expr:
		if e != nil {
			_enter_node(b, e, e.id)
			if e.op == .Delete && _is_delete_member_target(e.argument) {
				b.current_reference_flags = {.Write}
			}
			_visit_expr(b, e.argument)
			b.current_reference_flags = {}
			if b.check_syntax {
				_check_unary_expression(b, e)
			}
			_leave_node_no_check(b)
		}
	case ^ast.Binary_Expr:
		if e != nil {
			if intrinsics.unlikely(b.visit_depth >= SEMANTIC_ITER_CHAIN_DEPTH) {
				if _, left_is_bin := e.left.(^ast.Binary_Expr); left_is_bin {
					_visit_binary_expr_iter(b, e)
					break
				}
			}
			_enter_node(b, e, e.id)
			_visit_expr(b, e.left)
			_visit_expr(b, e.right)
			_leave_node_no_check(b)
		}
	case ^ast.Private_In_Expr:
		if e != nil {
			_enter_node(b, e, e.id)
			_visit_private_ident(b, e.left)
			_visit_expr(b, e.right)
			_leave_node_no_check(b)
		}
	case ^ast.Logical_Expr:
		_visit_logical_expr(b, e)
	case ^ast.Conditional_Expr:
		_visit_conditional_expr(b, e)
	case ^ast.Assignment_Expr:
		_visit_assignment_expr(b, e)
	case ^ast.Sequence_Expr:
		if e != nil {
			_enter_node(b, e, e.id)
			for sub in e.expressions {
				_visit_expr(b, sub)
			}
			_leave_node_no_check(b)
		}
	case ^ast.Await_Expr:
		if e != nil {
			_enter_node(b, e, e.id)
			_visit_expr(b, e.argument)
			if b.check_syntax {
				_check_await_expression(b, e)
			}
			_leave_node_no_check(b)
		}
	case ^ast.Chain_Expr:
		if e != nil {
			_enter_node(b, e, e.id)
			switch ce in e.expression {
			case ^ast.Call_Expr:
				_visit_call_expr(b, ce)
			case ^ast.Ts_Non_Null_Expr:
				if ce != nil {
					_enter_node(b, ce, ce.id)
					_visit_expr(b, ce.expression)
					_leave_node_no_check(b)
				}
			case ^ast.Computed_Member_Expr:
				_visit_member_expr(b, ce)
			case ^ast.Static_Member_Expr:
				_visit_member_expr(b, ce)
			case ^ast.Private_Field_Expr:
				_visit_member_expr(b, ce)
			}
			_leave_node_no_check(b)
		}
	case ^ast.Paren_Expr:
		if e != nil {
			if intrinsics.unlikely(b.visit_depth >= SEMANTIC_ITER_CHAIN_DEPTH) {
				if _, inner_is_paren := e.expression.(^ast.Paren_Expr); inner_is_paren {
					_visit_paren_expr_iter(b, e)
					break
				}
			}
			_enter_node(b, e, e.id)
			_visit_expr(b, e.expression)
			_leave_node_no_check(b)
		}
	case ^ast.Yield_Expr:
		if e != nil {
			_enter_node(b, e, e.id)
			if e.argument != nil {
				_visit_expr(b, e.argument)
			}
			if b.check_syntax {
				_check_yield_expression(b, e)
			}
			_leave_node_no_check(b)
		}
	case ^ast.Import_Expr:
		if e != nil {
			_enter_node(b, e, e.id)
			_visit_expr(b, e.source)
			if e.options != nil {
				_visit_expr(b, e.options)
			}
			_leave_node_no_check(b)
		}
	case ^ast.V8_Intrinsic_Expr:
		if e != nil {
			_enter_node(b, e, e.id)
			_visit_ident_name(b, e.name)
			_visit_arguments(b, e.arguments)
			_leave_node_no_check(b)
		}
	case ^ast.Ts_As_Expr:
		if e != nil {
			if intrinsics.unlikely(b.visit_depth >= SEMANTIC_ITER_CHAIN_DEPTH && _expr_is_postfix_chain(e.expression)) {
				_visit_postfix_chain_iter(b, e)
			} else {
				_enter_node(b, e, e.id)
				_visit_expr(b, e.expression)
				_visit_ts_type(b, e.type_annotation)
				_leave_node_no_check(b)
			}
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			if intrinsics.unlikely(b.visit_depth >= SEMANTIC_ITER_CHAIN_DEPTH && _expr_is_postfix_chain(e.expression)) {
				_visit_postfix_chain_iter(b, e)
			} else {
				_enter_node(b, e, e.id)
				_visit_expr(b, e.expression)
				_visit_ts_type(b, e.type_annotation)
				_leave_node_no_check(b)
			}
		}
	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_enter_node(b, e, e.id)
			saved := b.current_reference_flags
			b.current_reference_flags = {}
			_visit_ts_type(b, e.type_annotation)
			b.current_reference_flags = saved
			_visit_expr(b, e.expression)
			_leave_node_no_check(b)
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			if intrinsics.unlikely(b.visit_depth >= SEMANTIC_ITER_CHAIN_DEPTH && _expr_is_postfix_chain(e.expression)) {
				_visit_postfix_chain_iter(b, e)
			} else {
				_enter_node(b, e, e.id)
				_visit_expr(b, e.expression)
				_leave_node_no_check(b)
			}
		}
	case ^ast.Ts_Instantiation_Expr:
		if e != nil {
			if intrinsics.unlikely(b.visit_depth >= SEMANTIC_ITER_CHAIN_DEPTH && _expr_is_postfix_chain(e.expression)) {
				_visit_postfix_chain_iter(b, e)
			} else {
				_enter_node(b, e, e.id)
				_visit_expr(b, e.expression)
				if e.type_arguments != nil {
					saved := b.current_reference_flags
					b.current_reference_flags = {}
					_visit_ts_type_param_inst(b, e.type_arguments)
					b.current_reference_flags = saved
				}
				_leave_node_no_check(b)
			}
		}
	case ^ast.Jsx_Element:
		_visit_jsx_element(b, e)
	case ^ast.Jsx_Fragment:
		_visit_jsx_fragment(b, e)
	}
}

// =============================================================================
// JSX / TSX Visitors
// =============================================================================

_visit_jsx_element :: proc(b: ^Semantic_Builder, el: ^ast.Jsx_Element) {
	if el == nil {
		return
	}
	_enter_node(b, el, el.id)
	_visit_jsx_opening_element(b, &el.opening_element)
	for child in el.children {
		_visit_jsx_child(b, child)
	}
	if el.has_closing {
		_visit_jsx_element_name(b, el.closing_element.name)
	}
	_leave_node_no_check(b)
}

_visit_jsx_opening_element :: proc(b: ^Semantic_Builder, open: ^ast.Jsx_Opening_Element) {
	if b.check_syntax && len(open.attributes) >= 2 {
		_check_jsx_opening_element(b, open)
	}
	_visit_jsx_element_name(b, open.name)
	if open.type_arguments != nil {
		saved := b.current_reference_flags
		b.current_reference_flags = {}
		_visit_ts_type_param_inst(b, open.type_arguments)
		b.current_reference_flags = saved
	}
	for attr in open.attributes {
		_visit_jsx_attribute_item(b, attr)
	}
}

_visit_jsx_fragment :: proc(b: ^Semantic_Builder, frag: ^ast.Jsx_Fragment) {
	if frag == nil {
		return
	}
	_enter_node(b, frag, frag.id)
	for child in frag.children {
		_visit_jsx_child(b, child)
	}
	_leave_node_no_check(b)
}

_visit_jsx_element_name :: proc(b: ^Semantic_Builder, name: ast.Jsx_Element_Name) {
	switch n in name {
	case ast.Jsx_Identifier:
	case ^ast.Ident_Ref:
		if n != nil {
			saved := b.current_reference_flags
			b.current_reference_flags = {.Read}
			_visit_ident_ref(b, n)
			b.current_reference_flags = saved
		}
	case ^ast.Jsx_Namespaced_Name:
		_visit_jsx_namespaced_name(b, n)
	case ^ast.Jsx_Member_Expression:
		_visit_jsx_member_expression(b, n)
	case ^ast.This_Expr:
		if n != nil {
			_visit_leaf_node(b, n, n.id)
		}
	}
}

_visit_jsx_namespaced_name :: proc(b: ^Semantic_Builder, ns: ^ast.Jsx_Namespaced_Name) {
	if ns == nil {
		return
	}
	_visit_leaf_node(b, ns, ns.id)
}

_visit_jsx_member_expression :: proc(b: ^Semantic_Builder, mem: ^ast.Jsx_Member_Expression) {
	if mem == nil {
		return
	}
	depth := 0
	cur := mem
	for {
		_enter_node(b, cur, cur.id)
		depth += 1
		switch obj in cur.object {
		case ^ast.Ident_Ref:
			if obj != nil {
				saved := b.current_reference_flags
				b.current_reference_flags = {.Read}
				_visit_ident_ref(b, obj)
				b.current_reference_flags = saved
			}
			for _ in 0 ..< depth {
				_leave_node_no_check(b)
			}
			return
		case ^ast.Jsx_Member_Expression:
			if obj == nil {
				for _ in 0 ..< depth {
					_leave_node_no_check(b)
				}
				return
			}
			cur = obj
		case ^ast.This_Expr:
			if obj != nil {
				_visit_leaf_node(b, obj, obj.id)
			}
			for _ in 0 ..< depth {
				_leave_node_no_check(b)
			}
			return
		case:
			for _ in 0 ..< depth {
				_leave_node_no_check(b)
			}
			return
		}
	}
}

_visit_jsx_attribute_item :: proc(b: ^Semantic_Builder, item: ast.Jsx_Attribute_Item) {
	if item.kind == .Spread {
		sp_attr := item.value.spread
		if sp_attr == nil {
			return
		}
		_enter_node(b, sp_attr, sp_attr.id)
		saved := b.current_reference_flags
		b.current_reference_flags = {.Read}
		_visit_expr(b, sp_attr.argument)
		b.current_reference_flags = saved
		_leave_node_no_check(b)
		return
	}
	if item.is_namespaced && item.name.namespaced != nil {
		_visit_jsx_namespaced_name(b, item.name.namespaced)
	}
	switch item.kind {
	case .Boolean, .String, .Spread:
		// JSX attribute strings have no JS escape sequences (skip strict octal escape check).
	case .Expr:
		_visit_jsx_expression_container_expr(b, item.value.expr)
	case .Element:
		_visit_jsx_element(b, item.value.element)
	case .Fragment:
		_visit_jsx_fragment(b, item.value.fragment)
	}
}

_visit_jsx_child :: proc(b: ^Semantic_Builder, child: ast.Jsx_Child) {
	switch child.kind {
	case .Text:
	case .Element:
		_visit_jsx_element(b, child.payload.element)
	case .Fragment:
		_visit_jsx_fragment(b, child.payload.fragment)
	case .Expression_Container:
		_visit_jsx_expression_container_expr(b, child.payload.expr)
	case .Spread_Child:
		sc := child.payload.spread
		if sc == nil {
			return
		}
		_enter_node(b, sc, sc.id)
		saved := b.current_reference_flags
		b.current_reference_flags = {.Read}
		_visit_expr(b, sc.expression)
		b.current_reference_flags = saved
		_leave_node_no_check(b)
	}
}

_visit_jsx_expression_container_expr :: proc(b: ^Semantic_Builder, expr: ast.Expr) {
	if expr != nil {
		saved := b.current_reference_flags
		b.current_reference_flags = {.Read}
		_visit_expr(b, expr)
		b.current_reference_flags = saved
	}
}

// Iterative left-spine traversal for deep `a + b + c...` Binary_Expr chains (prevents stack overflow).
@(cold)
_visit_binary_expr_iter :: #force_no_inline proc(b: ^Semantic_Builder, root: ^ast.Binary_Expr) {
	inline_chain: [16]^ast.Binary_Expr = ---
	inline_len := 0
	spill_chain: [dynamic]^ast.Binary_Expr
	defer if len(spill_chain) > 0 {
		delete(spill_chain)
	}

	cur: ast.Expr = root
	for {
		bin, is_bin := cur.(^ast.Binary_Expr)
		if !is_bin || bin == nil {
			break
		}
		_enter_node(b, bin, bin.id)
		if len(spill_chain) == 0 {
			if inline_len < len(inline_chain) {
				#no_bounds_check inline_chain[inline_len] = bin
				inline_len += 1
			} else {
				sc, err := make([dynamic]^ast.Binary_Expr, 0, 64, b.allocator)
				if err == nil {
					_, _ = append(&sc, ..inline_chain[:inline_len])
					_, _ = append(&sc, bin)
					spill_chain = sc
				} else {
					_leave_node_no_check(b)
					b.had_errors = true
					cur = nil
					break
				}
			}
		} else {
			if _, err := append(&spill_chain, bin); err != nil {
				_leave_node_no_check(b)
				b.had_errors = true
				cur = nil
				break
			}
		}
		cur = bin.left
	}

	if cur != nil {
		_visit_expr(b, cur)
	}

	chain := spill_chain[:] if len(spill_chain) > 0 else inline_chain[:inline_len]
	for i := len(chain) - 1; i >= 0; i -= 1 {
		bin := chain[i]
		_visit_expr(b, bin.right)
		_leave_node_no_check(b)
	}
}

// Iterative unwrap for deeply nested `((((x))))` Paren_Expr chains.
@(cold)
_visit_paren_expr_iter :: #force_no_inline proc(b: ^Semantic_Builder, root: ^ast.Paren_Expr) {
	depth := 0
	cur: ast.Expr = root
	for {
		p, is_p := cur.(^ast.Paren_Expr)
		if !is_p || p == nil {
			break
		}
		_enter_node(b, p, p.id)
		depth += 1
		cur = p.expression
	}

	_visit_expr(b, cur)

	for _ in 0 ..< depth {
		_leave_node_no_check(b)
	}
}

@(require_results)
_unwrap_inner_expr :: proc "contextless" (expr: ast.Expr) -> ast.Expr {
	cur := expr
	for {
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
		case:
			return cur
		}
	}
}

@(require_results)
_is_delete_member_target :: proc "contextless" (expr: ast.Expr) -> bool {
	inner := _unwrap_inner_expr(expr)
	#partial switch e in inner {
	case ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr, ^ast.Private_Field_Expr:
		return true
	case ^ast.Chain_Expr:
		if e == nil {
			return false
		}
		#partial switch ce in e.expression {
		case ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr, ^ast.Private_Field_Expr:
			return true
		}
	}
	return false
}

_visit_call_expr :: proc(b: ^Semantic_Builder, expr: ^ast.Call_Expr) {
	if expr == nil {
		return
	}
	if intrinsics.unlikely(b.visit_depth >= SEMANTIC_ITER_CHAIN_DEPTH && _expr_is_postfix_chain(expr.callee)) {
		_visit_postfix_chain_iter(b, expr)
		return
	}
	_enter_node(b, expr, expr.id)
	if !expr.optional {
		if ident, is_ident := ast.expr_without_parens(expr.callee).(^ast.Ident_Ref); is_ident && ident != nil && ident.name == "eval" {
			if !syntax.scope_id_is_none(b.current_scope_id) && int(b.current_scope_id) < len(b.sem.scoping.scopes) {
				b.sem.scoping.scopes.flags[b.current_scope_id] |= {.Direct_Eval}
			}
		}
	}
	_visit_expr(b, expr.callee)
	if expr.type_arguments != nil {
		_visit_ts_type_param_inst(b, expr.type_arguments)
	}
	_visit_arguments(b, expr.arguments)
	_leave_node_no_check(b)
}

_visit_arguments :: proc(b: ^Semantic_Builder, args: []ast.Argument) {
	for arg in args {
		if a, is_spread := arg.(^ast.Spread_Element); is_spread {
			_visit_spread_element(b, a)
		} else if a, is_expr := ast.argument_as_expr(arg); is_expr {
			_visit_expr(b, a)
		}
	}
}

_visit_spread_element :: proc(b: ^Semantic_Builder, sp_el: ^ast.Spread_Element) {
	if sp_el == nil {
		return
	}
	_enter_node(b, sp_el, sp_el.id)
	_visit_expr(b, sp_el.argument)
	_leave_node_no_check(b)
}

_visit_template_literal :: proc(b: ^Semantic_Builder, lit: ^ast.Template_Literal) {
	if lit == nil {
		return
	}
	_enter_node(b, lit, lit.id)
	if b.track_leaves {
		for &q in lit.quasis {
			_enter_node(b, &q, q.id)
			_leave_node_no_check(b)
		}
	}
	for e in lit.expressions {
		_visit_expr(b, e)
	}
	_leave_node_no_check(b)
}

_visit_object_expr :: proc(b: ^Semantic_Builder, obj: ^ast.Object_Expr) {
	if obj == nil {
		return
	}
	_enter_node(b, obj, obj.id)
	for prop in obj.properties {
		switch p in prop {
		case ^ast.Object_Property:
			if p != nil {
				_enter_node(b, p, p.id)
				_visit_property_key(b, ast.object_property_key(p))
				_visit_expr(b, p.value)
				_leave_node_no_check(b)
			}
		case ^ast.Object_Method_Property:
			if p != nil {
				_enter_node(b, p, p.id)
				_visit_property_key(b, p.key)
				_visit_function(b, p.value, {.Function})
				_leave_node_no_check(b)
			}
		case ^ast.Spread_Element:
			_visit_spread_element(b, p)
		}
	}
	if b.check_syntax {
		_check_object_expression(b, obj)
	}
	_leave_node_no_check(b)
}

_visit_property_key :: proc(b: ^Semantic_Builder, key: ast.Property_Key) {
	if key == nil {
		return
	}
	if id, is_id := key.(^ast.Ident_Name); is_id {
		_visit_ident_name(b, id)
		return
	}
	if priv, is_priv := key.(^ast.Private_Ident); is_priv {
		_visit_private_ident(b, priv)
		return
	}
	if expr, ok := ast.property_key_as_expr(key); ok {
		_visit_expr(b, expr)
	}
}

@(private = "file", require_results)
_expr_is_postfix_chain :: #force_inline proc "contextless" (e: ast.Expr) -> bool {
	#partial switch x in e {
	case ^ast.Static_Member_Expr:
		return x != nil
	case ^ast.Computed_Member_Expr:
		return x != nil
	case ^ast.Private_Field_Expr:
		return x != nil
	case ^ast.Call_Expr:
		return x != nil
	case ^ast.Tagged_Template_Expr:
		return x != nil
	case ^ast.Ts_As_Expr:
		return x != nil
	case ^ast.Ts_Satisfies_Expr:
		return x != nil
	case ^ast.Ts_Non_Null_Expr:
		return x != nil
	case ^ast.Ts_Instantiation_Expr:
		return x != nil
	}
	return false
}

_visit_member_expr :: proc(b: ^Semantic_Builder, mem_expr: ast.Member_Expr) {
	if mem_expr == nil {
		return
	}
	switch m in mem_expr {
	case ^ast.Computed_Member_Expr:
		if m != nil {
			if intrinsics.unlikely(b.visit_depth >= SEMANTIC_ITER_CHAIN_DEPTH && _expr_is_postfix_chain(m.object)) {
				_visit_postfix_chain_iter(b, m)
				return
			}
			if .Write in b.current_reference_flags {
				b.current_reference_flags = {.Read, .Member_Write_Target}
			} else {
				b.current_reference_flags -= {.Write}
			}
			_enter_node(b, m, m.id)
			_visit_expr(b, m.object)
			b.current_reference_flags -= {.Member_Write_Target}
			_visit_expr(b, m.expression)
			_leave_node_no_check(b)
		}
	case ^ast.Static_Member_Expr:
		if m != nil {
			if intrinsics.unlikely(b.visit_depth >= SEMANTIC_ITER_CHAIN_DEPTH && _expr_is_postfix_chain(m.object)) {
				_visit_postfix_chain_iter(b, m)
				return
			}
			if .Write in b.current_reference_flags {
				b.current_reference_flags = {.Read, .Member_Write_Target}
			} else {
				b.current_reference_flags -= {.Write}
			}
			_enter_node(b, m, m.id)
			_visit_expr(b, m.object)
			_visit_ident_name(b, &m.property)
			_leave_node_no_check(b)
		}
	case ^ast.Private_Field_Expr:
		if m != nil {
			if intrinsics.unlikely(b.visit_depth >= SEMANTIC_ITER_CHAIN_DEPTH && _expr_is_postfix_chain(m.object)) {
				_visit_postfix_chain_iter(b, m)
				return
			}
			if .Write in b.current_reference_flags {
				b.current_reference_flags = {.Read, .Member_Write_Target}
			} else {
				b.current_reference_flags -= {.Write}
			}
			_enter_node(b, m, m.id)
			_visit_expr(b, m.object)
			_visit_private_ident(b, m.field)
			_leave_node_no_check(b)
		}
	}

	b.current_reference_flags = {}
}

// Iterative left-spine traversal for arbitrarily deep postfix/member/call/TS-cast chains
// (`a.b.c...`, `f()()()...`, `a.b().c()...`, `x!!!!...`, `x as A as B...`) in O(1) call-stack depth.
@(cold)
_visit_postfix_chain_iter :: #force_no_inline proc(b: ^Semantic_Builder, root: ast.Expr) {
	inline_chain: [16]ast.Expr = ---
	inline_len := 0
	spill_chain: [dynamic]ast.Expr
	defer if len(spill_chain) > 0 {
		delete(spill_chain)
	}

	cur := root
	spine: for {
		next_child: ast.Expr
		#partial switch e in cur {
		case ^ast.Computed_Member_Expr:
			if e == nil {
				break spine
			}
			if .Write in b.current_reference_flags {
				b.current_reference_flags = {.Read, .Member_Write_Target}
			} else {
				b.current_reference_flags -= {.Write}
			}
			_enter_node(b, e, e.id)
			next_child = e.object
		case ^ast.Static_Member_Expr:
			if e == nil {
				break spine
			}
			if .Write in b.current_reference_flags {
				b.current_reference_flags = {.Read, .Member_Write_Target}
			} else {
				b.current_reference_flags -= {.Write}
			}
			_enter_node(b, e, e.id)
			next_child = e.object
		case ^ast.Private_Field_Expr:
			if e == nil {
				break spine
			}
			if .Write in b.current_reference_flags {
				b.current_reference_flags = {.Read, .Member_Write_Target}
			} else {
				b.current_reference_flags -= {.Write}
			}
			_enter_node(b, e, e.id)
			next_child = e.object
		case ^ast.Call_Expr:
			if e == nil {
				break spine
			}
			_enter_node(b, e, e.id)
			if !e.optional {
				if ident, is_ident := ast.expr_without_parens(e.callee).(^ast.Ident_Ref); is_ident && ident != nil && ident.name == "eval" {
					if !syntax.scope_id_is_none(b.current_scope_id) && int(b.current_scope_id) < len(b.sem.scoping.scopes) {
						b.sem.scoping.scopes.flags[b.current_scope_id] |= {.Direct_Eval}
					}
				}
			}
			next_child = e.callee
		case ^ast.Tagged_Template_Expr:
			if e == nil {
				break spine
			}
			_enter_node(b, e, e.id)
			next_child = e.tag
		case ^ast.Ts_As_Expr:
			if e == nil {
				break spine
			}
			_enter_node(b, e, e.id)
			next_child = e.expression
		case ^ast.Ts_Satisfies_Expr:
			if e == nil {
				break spine
			}
			_enter_node(b, e, e.id)
			next_child = e.expression
		case ^ast.Ts_Non_Null_Expr:
			if e == nil {
				break spine
			}
			_enter_node(b, e, e.id)
			next_child = e.expression
		case ^ast.Ts_Instantiation_Expr:
			if e == nil {
				break spine
			}
			_enter_node(b, e, e.id)
			next_child = e.expression
		case:
			break spine
		}

		pushed := false
		if len(spill_chain) == 0 {
			if inline_len < len(inline_chain) {
				#no_bounds_check inline_chain[inline_len] = cur
				inline_len += 1
				pushed = true
			} else {
				sc, make_err := make([dynamic]ast.Expr, 0, 64, b.allocator)
				if make_err == nil {
					if _, e1 := append(&sc, ..inline_chain[:inline_len]); e1 == nil {
						if _, e2 := append(&sc, cur); e2 == nil {
							spill_chain = sc
							pushed = true
						}
					}
				}
			}
		} else {
			if _, err := append(&spill_chain, cur); err == nil {
				pushed = true
			}
		}
		if !pushed {
			_leave_node_no_check(b)
			b.had_errors = true
			cur = nil
			break
		}

		cur = next_child
		if !_expr_is_postfix_chain(cur) {
			break
		}
	}

	if cur != nil {
		_visit_expr(b, cur)
	}

	chain := spill_chain[:] if len(spill_chain) > 0 else inline_chain[:inline_len]
	for i := len(chain) - 1; i >= 0; i -= 1 {
		#partial switch e in chain[i] {
		case ^ast.Computed_Member_Expr:
			b.current_reference_flags -= {.Member_Write_Target}
			_visit_expr(b, e.expression)
			_leave_node_no_check(b)
			b.current_reference_flags = {}
		case ^ast.Static_Member_Expr:
			_visit_ident_name(b, &e.property)
			_leave_node_no_check(b)
			b.current_reference_flags = {}
		case ^ast.Private_Field_Expr:
			_visit_private_ident(b, e.field)
			_leave_node_no_check(b)
			b.current_reference_flags = {}
		case ^ast.Call_Expr:
			if e.type_arguments != nil {
				_visit_ts_type_param_inst(b, e.type_arguments)
			}
			_visit_arguments(b, e.arguments)
			_leave_node_no_check(b)
		case ^ast.Tagged_Template_Expr:
			if e.type_arguments != nil {
				_visit_ts_type_param_inst(b, e.type_arguments)
			}
			_visit_template_literal(b, e.quasi)
			_leave_node_no_check(b)
		case ^ast.Ts_As_Expr:
			_visit_ts_type(b, e.type_annotation)
			_leave_node_no_check(b)
		case ^ast.Ts_Satisfies_Expr:
			_visit_ts_type(b, e.type_annotation)
			_leave_node_no_check(b)
		case ^ast.Ts_Non_Null_Expr:
			_leave_node_no_check(b)
		case ^ast.Ts_Instantiation_Expr:
			if e.type_arguments != nil {
				saved := b.current_reference_flags
				b.current_reference_flags = {}
				_visit_ts_type_param_inst(b, e.type_arguments)
				b.current_reference_flags = saved
			}
			_leave_node_no_check(b)
		}
	}
}

_visit_logical_expr :: proc(b: ^Semantic_Builder, expr: ^ast.Logical_Expr) {
	if expr == nil {
		return
	}
	if intrinsics.unlikely(b.visit_depth >= SEMANTIC_ITER_CHAIN_DEPTH) {
		if _, left_is_log := expr.left.(^ast.Logical_Expr); left_is_log {
			_visit_logical_expr_iter(b, expr)
			return
		}
	}

	_enter_node(b, expr, expr.id)

	before_log := cfg.BLOCK_ID_NONE
	cond_bb := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		before_log = b.cfg_builder.current_block
		cond_bb = cfg.new_basic_block_normal(&b.cfg_builder, expr.id)
		cfg.record_ast_nodes(&b.cfg_builder)
	}

	saved_flags := b.current_reference_flags
	if expr.op == .And {
		b.current_reference_flags -= {.Member_Write_Target}
	}
	_visit_expr(b, expr.left)

	left_node_id := syntax.NODE_ID_NONE
	left_end := cfg.BLOCK_ID_NONE
	right_start := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		left_node_id = cfg.retrieve_recorded_ast_node(&b.cfg_builder)
		cfg.append_condition_to(&b.cfg_builder, cond_bb, left_node_id)
		left_end = b.cfg_builder.current_block
		right_start = cfg.new_basic_block_normal(&b.cfg_builder, ast.expr_id(expr.right))
	}

	b.current_reference_flags = saved_flags
	_visit_expr(b, expr.right)
	b.current_reference_flags = {}

	if b.build_cfg {
		right_end := b.cfg_builder.current_block
		after_log := cfg.new_basic_block_normal(&b.cfg_builder)
		sc_kind: cfg.Edge_Kind = .Nullish_Short_Circuit if expr.op == .Coalesce else .Logical_Short_Circuit

		_ = cfg.add_edge(&b.sem.cfg_graph, before_log, cond_bb, .Normal)
		_ = cfg.add_edge(&b.sem.cfg_graph, left_end, right_start, .Normal, left_node_id)
		_ = cfg.add_edge(&b.sem.cfg_graph, left_end, after_log, sc_kind, left_node_id)
		_ = cfg.add_edge(&b.sem.cfg_graph, right_end, after_log, .Normal)
	}

	_leave_node_no_check(b)
}

// Iterative left-spine traversal for deep `a && b && c...` / `a || b || c...` chains (works in all modes).
@(cold)
_visit_logical_expr_iter :: #force_no_inline proc(b: ^Semantic_Builder, root: ^ast.Logical_Expr) {
	Logical_Frame :: struct {
		expr:        ^ast.Logical_Expr,
		saved_flags: syntax.Reference_Flags,
		before_log:  cfg.Block_Id,
		cond_bb:     cfg.Block_Id,
	}
	inline_chain: [16]Logical_Frame = ---
	inline_len := 0
	spill_chain: [dynamic]Logical_Frame
	defer if len(spill_chain) > 0 {
		delete(spill_chain)
	}

	cur: ast.Expr = root
	for {
		log_e, is_log := cur.(^ast.Logical_Expr)
		if !is_log || log_e == nil {
			break
		}
		_enter_node(b, log_e, log_e.id)

		before_log := cfg.BLOCK_ID_NONE
		cond_bb := cfg.BLOCK_ID_NONE
		if b.build_cfg {
			before_log = b.cfg_builder.current_block
			cond_bb = cfg.new_basic_block_normal(&b.cfg_builder, log_e.id)
			cfg.record_ast_nodes(&b.cfg_builder)
		}

		saved_flags := b.current_reference_flags
		if log_e.op == .And {
			b.current_reference_flags -= {.Member_Write_Target}
		}

		frame := Logical_Frame{
			expr        = log_e,
			saved_flags = saved_flags,
			before_log  = before_log,
			cond_bb     = cond_bb,
		}
		if len(spill_chain) == 0 {
			if inline_len < len(inline_chain) {
				#no_bounds_check inline_chain[inline_len] = frame
				inline_len += 1
			} else {
				sc, err := make([dynamic]Logical_Frame, 0, 64, b.allocator)
				if err == nil {
					_, _ = append(&sc, ..inline_chain[:inline_len])
					_, _ = append(&sc, frame)
					spill_chain = sc
				} else {
					_leave_node_no_check(b)
					b.had_errors = true
					cur = nil
					break
				}
			}
		} else {
			if _, err := append(&spill_chain, frame); err != nil {
				_leave_node_no_check(b)
				b.had_errors = true
				cur = nil
				break
			}
		}
		cur = log_e.left
	}

	if cur != nil {
		_visit_expr(b, cur)
	}

	chain := spill_chain[:] if len(spill_chain) > 0 else inline_chain[:inline_len]
	for i := len(chain) - 1; i >= 0; i -= 1 {
		f := chain[i]
		left_node_id := syntax.NODE_ID_NONE
		left_end := cfg.BLOCK_ID_NONE
		right_start := cfg.BLOCK_ID_NONE
		if b.build_cfg {
			left_node_id = cfg.retrieve_recorded_ast_node(&b.cfg_builder)
			cfg.append_condition_to(&b.cfg_builder, f.cond_bb, left_node_id)
			left_end = b.cfg_builder.current_block
			right_start = cfg.new_basic_block_normal(&b.cfg_builder, ast.expr_id(f.expr.right))
		}

		b.current_reference_flags = f.saved_flags
		_visit_expr(b, f.expr.right)
		b.current_reference_flags = {}

		if b.build_cfg {
			right_end := b.cfg_builder.current_block
			after_log := cfg.new_basic_block_normal(&b.cfg_builder)
			sc_kind: cfg.Edge_Kind = .Nullish_Short_Circuit if f.expr.op == .Coalesce else .Logical_Short_Circuit

			_ = cfg.add_edge(&b.sem.cfg_graph, f.before_log, f.cond_bb, .Normal)
			_ = cfg.add_edge(&b.sem.cfg_graph, left_end, right_start, .Normal, left_node_id)
			_ = cfg.add_edge(&b.sem.cfg_graph, left_end, after_log, sc_kind, left_node_id)
			_ = cfg.add_edge(&b.sem.cfg_graph, right_end, after_log, .Normal)
		}

		_leave_node_no_check(b)
	}
}

_visit_conditional_expr :: proc(b: ^Semantic_Builder, expr: ^ast.Conditional_Expr) {
	if expr == nil {
		return
	}
	_enter_node(b, expr, expr.id)

	before_cond := cfg.BLOCK_ID_NONE
	cond_bb := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		before_cond = b.cfg_builder.current_block
		cond_bb = cfg.new_basic_block_normal(&b.cfg_builder, expr.id)
		cfg.record_ast_nodes(&b.cfg_builder)
	}

	saved_flags := b.current_reference_flags
	b.current_reference_flags -= {.Member_Write_Target}
	_visit_expr(b, expr.test)
	b.current_reference_flags = saved_flags

	test_node_id := syntax.NODE_ID_NONE
	after_cond := cfg.BLOCK_ID_NONE
	conseq_start := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		test_node_id = cfg.retrieve_recorded_ast_node(&b.cfg_builder)
		cfg.append_condition_to(&b.cfg_builder, cond_bb, test_node_id)
		after_cond = b.cfg_builder.current_block
		conseq_start = cfg.new_basic_block_normal(&b.cfg_builder, ast.expr_id(expr.consequent))
	}

	_visit_expr(b, expr.consequent)

	after_conseq := cfg.BLOCK_ID_NONE
	alt_start := cfg.BLOCK_ID_NONE
	if b.build_cfg {
		after_conseq = b.cfg_builder.current_block
		alt_start = cfg.new_basic_block_normal(&b.cfg_builder, ast.expr_id(expr.alternate))
	}

	b.current_reference_flags = saved_flags
	_visit_expr(b, expr.alternate)
	b.current_reference_flags = {}

	if b.build_cfg {
		after_alt := b.cfg_builder.current_block
		after_expr := cfg.new_basic_block_normal(&b.cfg_builder)

		_ = cfg.add_edge(&b.sem.cfg_graph, before_cond, cond_bb, .Normal)
		_ = cfg.add_edge(&b.sem.cfg_graph, after_cond, conseq_start, .True_Branch, test_node_id)
		_ = cfg.add_edge(&b.sem.cfg_graph, after_conseq, after_expr, .Normal)
		_ = cfg.add_edge(&b.sem.cfg_graph, after_cond, alt_start, .False_Branch, test_node_id)
		_ = cfg.add_edge(&b.sem.cfg_graph, after_alt, after_expr, .Normal)
	}

	_leave_node_no_check(b)
}

_visit_assignment_expr :: proc(b: ^Semantic_Builder, expr: ^ast.Assignment_Expr) {
	if expr == nil {
		return
	}
	_enter_node(b, expr, expr.id)

	if expr.op != .Assign {
		b.current_reference_flags = {.Read, .Write}
	}

	is_logical := syntax.assignment_op_is_logical(expr.op)
	before_assign := cfg.BLOCK_ID_NONE
	cond_bb := cfg.BLOCK_ID_NONE
	if b.build_cfg && is_logical {
		before_assign = b.cfg_builder.current_block
		cond_bb = cfg.new_basic_block_normal(&b.cfg_builder, expr.id)
		cfg.record_ast_nodes(&b.cfg_builder)
	}

	_visit_assign_target(b, expr.left)
	b.current_reference_flags = {}

	target_node_id := syntax.NODE_ID_NONE
	target_end := cfg.BLOCK_ID_NONE
	rhs_start := cfg.BLOCK_ID_NONE
	if b.build_cfg && is_logical {
		target_node_id = cfg.retrieve_recorded_ast_node(&b.cfg_builder)
		cfg.append_condition_to(&b.cfg_builder, cond_bb, target_node_id)
		target_end = b.cfg_builder.current_block
		rhs_start = cfg.new_basic_block_normal(&b.cfg_builder, ast.expr_id(expr.right))
	}

	_visit_expr(b, expr.right)

	if b.build_cfg && is_logical {
		rhs_end := b.cfg_builder.current_block
		after_assign := cfg.new_basic_block_normal(&b.cfg_builder)
		sc_kind: cfg.Edge_Kind = .Nullish_Short_Circuit if expr.op == .Logical_Nullish else .Logical_Short_Circuit

		_ = cfg.add_edge(&b.sem.cfg_graph, before_assign, cond_bb, .Normal)
		_ = cfg.add_edge(&b.sem.cfg_graph, target_end, rhs_start, .Normal, target_node_id)
		_ = cfg.add_edge(&b.sem.cfg_graph, target_end, after_assign, sc_kind, target_node_id)
		_ = cfg.add_edge(&b.sem.cfg_graph, rhs_end, after_assign, .Normal)
	}

	_leave_node_no_check(b)
}

_visit_assign_target :: proc(b: ^Semantic_Builder, target: ast.Assign_Target) {
	if target == nil {
		return
	}
	switch t in target {
	case ^ast.Invalid_Expr:
		if t != nil {
			_enter_node(b, t, t.id)
			_leave_node(b, t)
		}
	case ^ast.Ident_Ref:
		_visit_simple_assign_target(b, t)
	case ^ast.Computed_Member_Expr:
		_visit_simple_assign_target(b, t)
	case ^ast.Static_Member_Expr:
		_visit_simple_assign_target(b, t)
	case ^ast.Private_Field_Expr:
		_visit_simple_assign_target(b, t)
	case ^ast.Ts_As_Expr:
		_visit_simple_assign_target(b, t)
	case ^ast.Ts_Satisfies_Expr:
		_visit_simple_assign_target(b, t)
	case ^ast.Ts_Non_Null_Expr:
		_visit_simple_assign_target(b, t)
	case ^ast.Ts_Type_Assertion:
		_visit_simple_assign_target(b, t)
	case ^ast.Array_Assign_Target:
		_visit_array_assign_target(b, t)
	case ^ast.Object_Assign_Target:
		_visit_object_assign_target(b, t)
	}
}

_visit_simple_assign_target :: proc(b: ^Semantic_Builder, target: ast.Simple_Assign_Target) {
	if target == nil {
		return
	}
	if !(.Write in b.current_reference_flags) {
		b.current_reference_flags = {.Write}
	}
	switch t in target {
	case ^ast.Invalid_Expr:
		b.current_reference_flags = {}
		if t != nil {
			_enter_node(b, t, t.id)
			_leave_node(b, t)
		}
	case ^ast.Ident_Ref:
		_visit_ident_ref(b, t)
	case ^ast.Computed_Member_Expr:
		_visit_member_expr(b, t)
	case ^ast.Static_Member_Expr:
		_visit_member_expr(b, t)
	case ^ast.Private_Field_Expr:
		_visit_member_expr(b, t)
	case ^ast.Ts_As_Expr:
		if t != nil {
			_enter_node(b, t, t.id)
			_visit_expr(b, t.expression)
			_visit_ts_type(b, t.type_annotation)
			_leave_node(b, t)
		}
	case ^ast.Ts_Satisfies_Expr:
		if t != nil {
			_enter_node(b, t, t.id)
			_visit_expr(b, t.expression)
			_visit_ts_type(b, t.type_annotation)
			_leave_node(b, t)
		}
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			_enter_node(b, t, t.id)
			_visit_expr(b, t.expression)
			_leave_node(b, t)
		}
	case ^ast.Ts_Type_Assertion:
		if t != nil {
			_enter_node(b, t, t.id)
			saved := b.current_reference_flags
			b.current_reference_flags = {}
			_visit_ts_type(b, t.type_annotation)
			b.current_reference_flags = saved
			_visit_expr(b, t.expression)
			_leave_node(b, t)
		}
	}
}

_visit_array_assign_target :: proc(b: ^Semantic_Builder, target: ^ast.Array_Assign_Target) {
	if target == nil {
		return
	}
	b.current_reference_flags = {}
	_enter_node(b, target, target.id)
	for elem in target.elements {
		switch e in elem {
		case ^ast.Elision:
			if e != nil {
				_enter_node(b, e, e.id)
				_leave_node(b, e)
			}
		case ^ast.Assign_Target_With_Default:
			_visit_assign_target_with_default(b, e)
		case ast.Assign_Target:
			_visit_assign_target(b, e)
		}
	}
	if target.rest != nil {
		_enter_node(b, target.rest, target.rest.id)
		_visit_assign_target(b, target.rest.target)
		_leave_node(b, target.rest)
	}
	_leave_node(b, target)
}

_visit_object_assign_target :: proc(b: ^Semantic_Builder, target: ^ast.Object_Assign_Target) {
	if target == nil {
		return
	}
	b.current_reference_flags = {}
	_enter_node(b, target, target.id)
	for prop in target.properties {
		switch p in prop {
		case ^ast.Assign_Target_Property_Ident:
			if p != nil {
				_enter_node(b, p, p.id)
				b.current_reference_flags = {.Write}
				_visit_ident_ref(b, p.binding)
				b.current_reference_flags = {}
				if p.init != nil {
					_visit_expr(b, p.init)
				}
				_leave_node(b, p)
			}
		case ^ast.Assign_Target_Property_Property:
			if p != nil {
				_enter_node(b, p, p.id)
				_visit_property_key(b, p.name)
				switch bind in p.binding {
				case ^ast.Assign_Target_With_Default:
					_visit_assign_target_with_default(b, bind)
				case ast.Assign_Target:
					_visit_assign_target(b, bind)
				}
				_leave_node(b, p)
			}
		}
	}
	if target.rest != nil {
		_enter_node(b, target.rest, target.rest.id)
		_visit_assign_target(b, target.rest.target)
		_leave_node(b, target.rest)
	}
	_leave_node(b, target)
}

_visit_assign_target_with_default :: proc(b: ^Semantic_Builder, def: ^ast.Assign_Target_With_Default) {
	if def == nil {
		return
	}
	_enter_node(b, def, def.id)
	_visit_assign_target(b, def.binding)
	b.current_reference_flags = {}
	if def.init != nil {
		_visit_expr(b, def.init)
	}
	_leave_node(b, def)
}

// =============================================================================
// Binding Patterns & Identifiers
// =============================================================================

_visit_binding_pattern :: proc(b: ^Semantic_Builder, pat: ast.Binding_Pattern) {
	if pat == nil {
		return
	}
	switch p in pat {
	case ^ast.Invalid_Binding:
		if p != nil {
			_enter_node(b, p, p.id)
			_leave_node(b, p)
		}
	case ^ast.Binding_Ident:
		_visit_binding_ident(b, p)
	case ^ast.Object_Pattern:
		if p != nil {
			_enter_node(b, p, p.id)
			for &prop in p.properties {
				_enter_node(b, &prop, prop.id)
				_visit_property_key(b, ast.binding_property_key(&prop))
				_visit_binding_pattern(b, prop.value)
				_leave_node(b, &prop)
			}
			if p.rest != nil {
				_visit_binding_rest_element(b, p.rest)
			}
			_leave_node(b, p)
		}
	case ^ast.Array_Pattern:
		if p != nil {
			_enter_node(b, p, p.id)
			for elem in p.elements {
				switch e in elem {
				case ^ast.Elision:
					if e != nil {
						_enter_node(b, e, e.id)
						_leave_node(b, e)
					}
				case ast.Binding_Pattern:
					_visit_binding_pattern(b, e)
				}
			}
			if p.rest != nil {
				_visit_binding_rest_element(b, p.rest)
			}
			_leave_node(b, p)
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			_enter_node(b, p, p.id)
			_visit_binding_pattern(b, p.left)
			_visit_expr(b, p.right)
			_leave_node(b, p)
		}
	}
}

_visit_binding_rest_element :: proc(b: ^Semantic_Builder, rest: ^ast.Binding_Rest_Element) {
	if rest == nil {
		return
	}
	_enter_node(b, rest, rest.id)
	_visit_binding_pattern(b, rest.argument)
	_leave_node(b, rest)
}

_visit_binding_ident :: proc(b: ^Semantic_Builder, ident: ^ast.Binding_Ident) {
	if ident == nil {
		return
	}
	_visit_leaf_node(b, ident, ident.id)
	if b.check_syntax {
		_check_binding_ident_fast(b, ident)
	}
}

_visit_ident_ref :: proc(b: ^Semantic_Builder, ident: ^ast.Ident_Ref) {
	if ident == nil {
		return
	}
	_visit_leaf_node(b, ident, ident.id)
	atom := _reference_identifier(b, ident)
	if b.check_syntax {
		_check_ident_ref_fast(b, ident, atom)
	}
}

_visit_ident_name :: #force_inline proc(b: ^Semantic_Builder, ident: ^ast.Ident_Name) {
	if ident != nil && b.track_leaves {
		_visit_leaf_node(b, ident, ident.id)
	}
}

_visit_label_ident :: proc(b: ^Semantic_Builder, ident: ^ast.Label_Ident) {
	if ident == nil {
		return
	}
	_enter_node(b, ident, ident.id)
	_leave_node(b, ident)
}

_visit_private_ident :: proc(b: ^Semantic_Builder, ident: ^ast.Private_Ident) {
	if ident == nil {
		return
	}
	_enter_node(b, ident, ident.id)

	if b.build_class_table {
		if parent, ok := ancestry_parent(&b.ancestry); ok {
			is_ref := false
			#partial switch _ in parent.node {
			case ^ast.Private_In_Expr, ^ast.Private_Field_Expr:
				is_ref = true
			}
			if is_ref {
				cur_class := class_table_current_class(&b.sem.class_table)
				if !syntax.class_id_is_none(cur_class) {
					if atom, err := scoping_intern(&b.sem.scoping, ident.name); err == nil {
						res_class, res_elem, resolved := class_table_resolve_private_ident(
							&b.sem.class_table,
							cur_class,
							atom,
						)
						target_class := res_class if resolved else cur_class
						class_table_add_private_ref(
							&b.sem.class_table,
							target_class,
							Private_Ident_Ref{
								name           = atom,
								span           = ident.span,
								node_id        = ident.id,
								resolved_class = res_class,
								resolved_elem  = res_elem,
							},
						)
					}
				}
			}
		}
	}

	_leave_node(b, ident)
}

// =============================================================================
// TypeScript Declarations, Signatures & Types
// =============================================================================

_visit_ts_enum_declaration :: proc(b: ^Semantic_Builder, decl: ^ast.Ts_Enum_Declaration) {
	if decl == nil {
		return
	}
	_enter_node(b, decl, decl.id)
	_enter_ambient(b, decl.declare)

	if decl.name != nil {
		includes := syntax.Symbol_Flags{.Const_Enum} if decl.is_const else syntax.Symbol_Flags{.Regular_Enum}
		excludes := TS_EXCLUDES_CONST_ENUM if decl.is_const else TS_EXCLUDES_REGULAR_ENUM
		if decl.declare {
			includes |= {.Ambient}
		}
		decl.name.symbol_id = _declare_symbol(b, decl.name.span, decl.name.name, includes, excludes)
		_visit_binding_ident(b, decl.name)
	}

	if decl.body != nil {
		_enter_node(b, decl.body, decl.body.id)
		body_scope := _enter_scope(b, decl.body.id, {})
		decl.body.scope_id = body_scope
		decl.scope_id = body_scope

		for member in decl.body.members {
			_visit_ts_enum_member(b, member)
		}

		_leave_scope(b)
		_leave_node(b, decl.body)
	}

	if b.eval_enums {
		evaluate_enum_members(&b.sem.enum_data, &b.sem.scoping, decl, _in_ambient(b), b.allocator)
	}

	_leave_node(b, decl)
	_leave_ambient(b, decl.declare)
}

_visit_ts_enum_member :: proc(b: ^Semantic_Builder, member: ^ast.Ts_Enum_Member) {
	if member == nil {
		return
	}
	_enter_node(b, member, member.id)

	name: string
	name_ok := false
	name_span := sp.SPAN_NONE
	switch n in member.name {
	case ^ast.Ident_Name:
		if n != nil {
			name = n.name
			name_ok = true
			name_span = n.span
		}
	case ^ast.String_Literal:
		if n != nil {
			name_span = n.span
			if !(.Has_Lone_Surrogate in n.flags) {
				name, name_ok = str.js_str_as_utf8(n.value)
			}
		}
	case ^ast.Template_Literal:
		if n != nil {
			name_span = n.span
			if len(n.expressions) == 0 && len(n.quasis) == 1 {
				q := &n.quasis[0]
				if !(.Cooked_Invalid in q.flags) && !(.Has_Lone_Surrogate in q.flags) {
					name, name_ok = str.js_str_as_utf8(q.cooked)
				}
			}
		}
	}

	if name_ok {
		_ = _declare_symbol(b, name_span, name, {.Enum_Member}, TS_EXCLUDES_ENUM_MEMBER)
	}

	switch n in member.name {
	case ^ast.Ident_Name:
		_visit_ident_name(b, n)
	case ^ast.String_Literal:
		if n != nil {
			_enter_node(b, n, n.id)
			_leave_node(b, n)
		}
	case ^ast.Template_Literal:
		_visit_template_literal(b, n)
	}

	if member.initializer != nil {
		_visit_expr(b, member.initializer)
	}

	_leave_node(b, member)
}

_visit_ts_type_alias_declaration :: proc(b: ^Semantic_Builder, decl: ^ast.Ts_Type_Alias_Declaration) {
	if decl == nil {
		return
	}
	_enter_node(b, decl, decl.id)
	_enter_ambient(b, decl.declare)

	if decl.name != nil {
		includes := syntax.Symbol_Flags{.Type_Alias}
		if decl.declare {
			includes |= {.Ambient}
		}
		decl.name.symbol_id = _declare_symbol(b, decl.name.span, decl.name.name, includes, TS_EXCLUDES_TYPE_ALIAS)
		_visit_binding_ident(b, decl.name)
	}

	decl.scope_id = _enter_scope(b, decl.id, {})
	if decl.type_parameters != nil {
		_visit_ts_type_param_decl(b, decl.type_parameters)
	}
	_visit_ts_type(b, decl.type_annotation)
	_leave_scope(b)

	_leave_node_no_check(b)
	_leave_ambient(b, decl.declare)
}

_visit_ts_interface_declaration :: proc(b: ^Semantic_Builder, decl: ^ast.Ts_Interface_Declaration) {
	if decl == nil {
		return
	}
	_enter_node(b, decl, decl.id)
	_enter_ambient(b, decl.declare)

	if decl.name != nil {
		includes := syntax.Symbol_Flags{.Interface}
		if decl.declare {
			includes |= {.Ambient}
		}
		decl.name.symbol_id = _declare_symbol(b, decl.name.span, decl.name.name, includes, TS_EXCLUDES_INTERFACE)
		_visit_binding_ident(b, decl.name)
	}

	decl.scope_id = _enter_scope(b, decl.id, {})
	if decl.type_parameters != nil {
		_visit_ts_type_param_decl(b, decl.type_parameters)
	}
	for h in decl.extends {
		_visit_ts_interface_heritage(b, h)
	}
	if decl.body != nil {
		_enter_node(b, decl.body, decl.body.id)
		for sig in decl.body.body {
			_visit_ts_signature(b, sig)
		}
		_leave_node_no_check(b)
	}
	_leave_scope(b)

	_leave_node_no_check(b)
	_leave_ambient(b, decl.declare)
}

_visit_ts_interface_heritage :: proc(b: ^Semantic_Builder, h: ^ast.Ts_Interface_Heritage) {
	if h == nil {
		return
	}
	_enter_node(b, h, h.id)
	b.current_reference_flags = {.Type}
	_visit_expr(b, h.expression)
	b.current_reference_flags = {}
	if h.type_arguments != nil {
		_visit_ts_type_param_inst(b, h.type_arguments)
	}
	_leave_node_no_check(b)
}

_visit_ts_class_implements :: proc(b: ^Semantic_Builder, impl: ^ast.Ts_Class_Implements) {
	if impl == nil {
		return
	}
	_enter_node(b, impl, impl.id)
	b.current_reference_flags = {.Type}
	_visit_ts_type_name(b, impl.expression)
	b.current_reference_flags = {}
	if impl.type_arguments != nil {
		_visit_ts_type_param_inst(b, impl.type_arguments)
	}
	_leave_node_no_check(b)
}

_visit_ts_module_declaration :: proc(b: ^Semantic_Builder, decl: ^ast.Ts_Module_Declaration) {
	if decl == nil {
		return
	}
	_enter_node(b, decl, decl.id)
	_enter_ambient(b, decl.declare)

	if _ts_module_is_namespace(decl) {
		if id, ok := decl.name.(^ast.Binding_Ident); ok && id != nil {
			inst := _get_module_instance_state(b, decl) != .Non_Instantiated
			includes := syntax.Symbol_Flags{.Value_Module} if inst else syntax.Symbol_Flags{.Namespace_Module}
			excludes := TS_EXCLUDES_VALUE_MODULE if inst else TS_EXCLUDES_NAMESPACE_MODULE
			if decl.declare {
				includes |= {.Ambient}
			}
			id.symbol_id = _declare_symbol(b, id.span, id.name, includes, excludes)
			_visit_binding_ident(b, id)
		}
	} else if _ts_module_is_external(decl) {
		if sl, ok := decl.name.(^ast.String_Literal); ok && sl != nil {
			_enter_node(b, sl, sl.id)
			_leave_node(b, sl)
		}
		if decl.attributes != nil {
			_visit_with_clause(b, decl.attributes)
		}
	} else if _ts_module_is_global(decl) {
		if id, ok := decl.name.(^ast.Ident_Name); ok && id != nil {
			_visit_ident_name(b, id)
		}
	}

	scope_flags := syntax.Scope_Flags{.TS_Module_Block}
	if blk, is_blk := decl.body.(^ast.Ts_Module_Block); is_blk && blk != nil && _has_use_strict_directive(blk.directives) {
		scope_flags |= {.Strict_Mode}
	}
	decl.scope_id = _enter_scope(b, decl.id, scope_flags)

	switch body in decl.body {
	case ^ast.Ts_Module_Declaration:
		_visit_ts_module_declaration(b, body)
	case ^ast.Ts_Module_Block:
		if body != nil {
			_enter_node(b, body, body.id)
			for d in body.directives {
				_visit_directive(b, d)
			}
			_visit_stmts(b, body.body)
			_leave_node(b, body)
		}
	}

	_leave_scope(b)
	_leave_node(b, decl)
	_leave_ambient(b, decl.declare)
}

_visit_ts_import_equals_declaration :: proc(b: ^Semantic_Builder, decl: ^ast.Ts_Import_Equals_Declaration) {
	if decl == nil {
		return
	}
	_enter_node(b, decl, decl.id)
	_bind_import_ident(b, decl.name, decl.import_kind == .Type)
	_visit_binding_ident(b, decl.name)

	if decl.import_kind == .Type {
		b.current_reference_flags = {.Type}
	} else {
		b.current_reference_flags = {.Read, .Type}
	}
	switch ref in decl.module_reference {
	case ^ast.Ts_External_Module_Reference:
		if ref != nil {
			_enter_node(b, ref, ref.id)
			if ref.expression != nil {
				_enter_node(b, ref.expression, ref.expression.id)
				_leave_node(b, ref.expression)
			}
			_leave_node(b, ref)
		}
	case ^ast.Ident_Ref:
		b.current_reference_flags |= {.Namespace}
		_visit_ident_ref(b, ref)
	case ^ast.Ts_Qualified_Name:
		_visit_ts_qualified_name(b, ref)
	}
	b.current_reference_flags = {}

	_leave_node(b, decl)
}

_visit_ts_export_assignment :: proc(b: ^Semantic_Builder, expr: ^ast.Ts_Export_Assignment) {
	if expr == nil {
		return
	}
	_enter_node(b, expr, expr.id)
	if _, is_ident := expr.expression.(^ast.Ident_Ref); is_ident {
		b.current_reference_flags = {.Read, .Type}
	}
	_visit_expr(b, expr.expression)
	b.current_reference_flags = {}
	_leave_node(b, expr)
}

_visit_ts_signature :: proc(b: ^Semantic_Builder, sig: ast.Ts_Signature) {
	if sig == nil {
		return
	}
	switch s in sig {
	case ^ast.Ts_Index_Signature:
		_visit_ts_index_signature(b, s)
	case ^ast.Ts_Property_Signature:
		if s != nil {
			_enter_node(b, s, s.id)
			if s.computed {
				b.current_reference_flags = {.Value_As_Type}
			}
			_visit_property_key(b, ast.ts_property_signature_key(s))
			b.current_reference_flags = {}
			if s.type_annotation != nil {
				_visit_ts_type_annotation(b, s.type_annotation)
			}
			_leave_node_no_check(b)
		}
	case ^ast.Ts_Call_Signature_Declaration:
		if s != nil {
			_enter_node(b, s, s.id)
			s.scope_id = _enter_scope(b, s.id, {})
			if s.type_parameters != nil {
				_visit_ts_type_param_decl(b, s.type_parameters)
			}
			if s.this_param != nil {
				_visit_ts_this_param(b, s.this_param)
			}
			if s.params != nil {
				_visit_formal_parameters(b, s.params)
			}
			if s.return_type != nil {
				_visit_ts_type_annotation(b, s.return_type)
			}
			_leave_scope(b)
			_leave_node_no_check(b)
		}
	case ^ast.Ts_Construct_Signature_Declaration:
		if s != nil {
			_enter_node(b, s, s.id)
			s.scope_id = _enter_scope(b, s.id, {})
			if s.type_parameters != nil {
				_visit_ts_type_param_decl(b, s.type_parameters)
			}
			if s.params != nil {
				_visit_formal_parameters(b, s.params)
			}
			if s.return_type != nil {
				_visit_ts_type_annotation(b, s.return_type)
			}
			_leave_scope(b)
			_leave_node_no_check(b)
		}
	case ^ast.Ts_Method_Signature:
		if s != nil {
			_enter_node(b, s, s.id)
			if s.computed {
				b.current_reference_flags = {.Value_As_Type}
			}
			_visit_property_key(b, s.key)
			b.current_reference_flags = {}
			s.scope_id = _enter_scope(b, s.id, {})
			if s.type_parameters != nil {
				_visit_ts_type_param_decl(b, s.type_parameters)
			}
			if s.this_param != nil {
				_visit_ts_this_param(b, s.this_param)
			}
			if s.params != nil {
				_visit_formal_parameters(b, s.params)
			}
			if s.return_type != nil {
				_visit_ts_type_annotation(b, s.return_type)
			}
			_leave_scope(b)
			_leave_node_no_check(b)
		}
	}
}

_visit_ts_index_signature :: proc(b: ^Semantic_Builder, sig: ^ast.Ts_Index_Signature) {
	if sig == nil {
		return
	}
	_enter_node(b, sig, sig.id)
	for p in sig.parameters {
		if p != nil {
			_enter_node(b, p, p.id)
			if p.type_annotation != nil {
				_visit_ts_type_annotation(b, p.type_annotation)
			}
			_leave_node_no_check(b)
		}
	}
	if sig.type_annotation != nil {
		_visit_ts_type_annotation(b, sig.type_annotation)
	}
	_leave_node_no_check(b)
}

_visit_ts_this_param :: proc(b: ^Semantic_Builder, tp: ^ast.Ts_This_Parameter) {
	if tp == nil {
		return
	}
	_enter_node(b, tp, tp.id)
	if tp.type_annotation != nil {
		_visit_ts_type_annotation(b, tp.type_annotation)
	}
	_leave_node_no_check(b)
}

_visit_ts_type_annotation :: #force_inline proc(b: ^Semantic_Builder, ann: ast.Ts_Type) {
	if ann == nil {
		return
	}
	_visit_ts_type(b, ann)
}

_visit_ts_type_param_decl :: proc(b: ^Semantic_Builder, decl: ^ast.Ts_Type_Parameter_Declaration) {
	if decl == nil {
		return
	}
	_enter_node(b, decl, decl.id)
	for &p in decl.params {
		_visit_ts_type_param(b, &p)
	}
	_leave_node_no_check(b)
}

_visit_ts_type_param :: proc(b: ^Semantic_Builder, param: ^ast.Ts_Type_Parameter) {
	if param == nil {
		return
	}
	_enter_node(b, param, param.id)
	_bind_ts_type_param(b, param)
	_visit_binding_ident(b, param.name)
	if param.constraint != nil {
		_visit_ts_type(b, param.constraint)
	}
	if param.default_type != nil {
		_visit_ts_type(b, param.default_type)
	}
	_leave_node_no_check(b)
}

_visit_ts_type_param_inst :: proc(b: ^Semantic_Builder, inst: ^ast.Ts_Type_Parameter_Instantiation) {
	if inst == nil {
		return
	}
	_enter_node(b, inst, inst.id)
	for t in inst.params {
		_visit_ts_type(b, t)
	}
	_leave_node_no_check(b)
}

_visit_ts_type_name :: proc(b: ^Semantic_Builder, name: ast.Ts_Type_Name) {
	if name == nil {
		return
	}
	switch n in name {
	case ^ast.Ident_Ref:
		_visit_ident_ref(b, n)
	case ^ast.Ts_Qualified_Name:
		_visit_ts_qualified_name(b, n)
	case ^ast.This_Expr:
		if n != nil {
			_visit_leaf_node(b, n, n.id)
		}
	}
}

_visit_ts_qualified_name :: proc(b: ^Semantic_Builder, qn: ^ast.Ts_Qualified_Name) {
	if qn == nil {
		return
	}
	_enter_node(b, qn, qn.id)
	if b.current_reference_flags == {} {
		b.current_reference_flags = {.Read, .Type, .Namespace}
	} else {
		b.current_reference_flags |= {.Namespace}
	}
	_visit_ts_type_name(b, qn.left)
	b.current_reference_flags = {}
	_visit_ident_name(b, qn.right)
	_leave_node_no_check(b)
}

_visit_ts_import_type :: proc(b: ^Semantic_Builder, it: ^ast.Ts_Import_Type) {
	if it == nil {
		return
	}
	_enter_node(b, it, it.id)
	if it.source != nil {
		_enter_node(b, it.source, it.source.id)
		_leave_node(b, it.source)
	}
	if it.options != nil {
		_visit_object_expr(b, it.options)
	}
	_visit_ts_import_type_qualifier(b, it.qualifier)
	if it.type_arguments != nil {
		_visit_ts_type_param_inst(b, it.type_arguments)
	}
	_leave_node(b, it)
}

_visit_ts_import_type_qualifier :: proc(b: ^Semantic_Builder, q: ast.Ts_Import_Type_Qualifier) {
	if q == nil {
		return
	}
	switch v in q {
	case ^ast.Ident_Name:
		_visit_ident_name(b, v)
	case ^ast.Ts_Import_Type_Qualified_Name:
		if v != nil {
			_enter_node(b, v, v.id)
			_visit_ts_import_type_qualifier(b, v.left)
			_visit_ident_name(b, v.right)
			_leave_node(b, v)
		}
	}
}

_visit_ts_type :: proc(b: ^Semantic_Builder, ty: ast.Ts_Type) {
	if ty == nil {
		return
	}
	switch t in ty {
	case ^ast.Invalid_Ts_Type:
		if t != nil {
			_visit_leaf_node(b, t, t.id)
		}
	case ^ast.Ts_Any_Keyword:
		if t != nil {
			_visit_leaf_node(b, t, t.id)
		}
	case ^ast.Ts_BigInt_Keyword:
		if t != nil {
			_visit_leaf_node(b, t, t.id)
		}
	case ^ast.Ts_Boolean_Keyword:
		if t != nil {
			_visit_leaf_node(b, t, t.id)
		}
	case ^ast.Ts_Intrinsic_Keyword:
		if t != nil {
			_visit_leaf_node(b, t, t.id)
		}
	case ^ast.Ts_Never_Keyword:
		if t != nil {
			_visit_leaf_node(b, t, t.id)
		}
	case ^ast.Ts_Null_Keyword:
		if t != nil {
			_visit_leaf_node(b, t, t.id)
		}
	case ^ast.Ts_Number_Keyword:
		if t != nil {
			_visit_leaf_node(b, t, t.id)
		}
	case ^ast.Ts_Object_Keyword:
		if t != nil {
			_visit_leaf_node(b, t, t.id)
		}
	case ^ast.Ts_String_Keyword:
		if t != nil {
			_visit_leaf_node(b, t, t.id)
		}
	case ^ast.Ts_Symbol_Keyword:
		if t != nil {
			_visit_leaf_node(b, t, t.id)
		}
	case ^ast.Ts_This_Type:
		if t != nil {
			_visit_leaf_node(b, t, t.id)
		}
	case ^ast.Ts_Undefined_Keyword:
		if t != nil {
			_visit_leaf_node(b, t, t.id)
		}
	case ^ast.Ts_Unknown_Keyword:
		if t != nil {
			_visit_leaf_node(b, t, t.id)
		}
	case ^ast.Ts_Void_Keyword:
		if t != nil {
			_visit_leaf_node(b, t, t.id)
		}
	case ^ast.Ts_Array_Type:
		if t != nil {
			_enter_node(b, t, t.id)
			_visit_ts_type(b, t.element_type)
			_leave_node_no_check(b)
		}
	case ^ast.Ts_Conditional_Type:
		if t != nil {
			_enter_node(b, t, t.id)
			_visit_ts_type(b, t.check_type)
			t.scope_id = _enter_scope(b, t.id, {.TS_Conditional})
			_visit_ts_type(b, t.extends_type)
			_visit_ts_type(b, t.true_type)
			_leave_scope(b)
			_visit_ts_type(b, t.false_type)
			_leave_node_no_check(b)
		}
	case ^ast.Ts_Constructor_Type:
		if t != nil {
			_enter_node(b, t, t.id)
			t.scope_id = _enter_scope(b, t.id, {})
			if t.type_parameters != nil {
				_visit_ts_type_param_decl(b, t.type_parameters)
			}
			if t.params != nil {
				_visit_formal_parameters(b, t.params)
			}
			if t.return_type != nil {
				_visit_ts_type_annotation(b, t.return_type)
			}
			_leave_scope(b)
			_leave_node_no_check(b)
		}
	case ^ast.Ts_Function_Type:
		if t != nil {
			_enter_node(b, t, t.id)
			t.scope_id = _enter_scope(b, t.id, {})
			if t.type_parameters != nil {
				_visit_ts_type_param_decl(b, t.type_parameters)
			}
			if t.this_param != nil {
				_visit_ts_this_param(b, t.this_param)
			}
			if t.params != nil {
				_visit_formal_parameters(b, t.params)
			}
			if t.return_type != nil {
				_visit_ts_type_annotation(b, t.return_type)
			}
			_leave_scope(b)
			_leave_node_no_check(b)
		}
	case ^ast.Ts_Import_Type:
		_visit_ts_import_type(b, t)
	case ^ast.Ts_Indexed_Access_Type:
		if t != nil {
			_enter_node(b, t, t.id)
			_visit_ts_type(b, t.object_type)
			_visit_ts_type(b, t.index_type)
			_leave_node_no_check(b)
		}
	case ^ast.Ts_Infer_Type:
		if t != nil {
			_enter_node(b, t, t.id)
			_visit_ts_type_param(b, t.type_parameter)
			_leave_node(b, t)
		}
	case ^ast.Ts_Intersection_Type:
		if t != nil {
			_enter_node(b, t, t.id)
			for sub in t.types {
				_visit_ts_type(b, sub)
			}
			_leave_node_no_check(b)
		}
	case ^ast.Ts_Literal_Type:
		if t != nil {
			_enter_node(b, t, t.id)
			switch lit in t.literal {
			case ^ast.Boolean_Literal:
				if lit != nil {
					_visit_leaf_node(b, lit, lit.id)
				}
			case ^ast.Numeric_Literal:
				if lit != nil {
					_visit_leaf_node(b, lit, lit.id)
					if b.check_syntax {
						_check_number_literal(b, lit)
					}
				}
			case ^ast.BigInt_Literal:
				if lit != nil {
					_visit_leaf_node(b, lit, lit.id)
				}
			case ^ast.String_Literal:
				if lit != nil {
					_visit_leaf_node(b, lit, lit.id)
					if b.check_syntax {
						_check_string_literal(b, lit)
					}
				}
			case ^ast.Template_Literal:
				_visit_template_literal(b, lit)
			case ^ast.Unary_Expr:
				_visit_expr(b, lit)
			}
			_leave_node_no_check(b)
		}
	case ^ast.Ts_Mapped_Type:
		if t != nil {
			_enter_node(b, t, t.id)
			t.scope_id = _enter_scope(b, t.id, {})
			if t.type_parameter != nil {
				_visit_ts_type_param(b, t.type_parameter)
			}
			if t.name_type != nil {
				_visit_ts_type(b, t.name_type)
			}
			if t.type_annotation != nil {
				_visit_ts_type(b, t.type_annotation)
			}
			_leave_scope(b)
			_leave_node_no_check(b)
		}
	case ^ast.Ts_Named_Tuple_Member:
		if t != nil {
			_enter_node(b, t, t.id)
			_visit_ident_name(b, t.label)
			_visit_ts_tuple_elem(b, t.element_type)
			_leave_node_no_check(b)
		}
	case ^ast.Ts_Parenthesized_Type:
		if t != nil {
			_enter_node(b, t, t.id)
			_visit_ts_type(b, t.type_annotation)
			_leave_node_no_check(b)
		}
	case ^ast.Ts_Template_Literal_Type:
		if t != nil {
			_enter_node(b, t, t.id)
			if b.track_leaves {
				for &q in t.quasis {
					_visit_leaf_node(b, &q, q.id)
				}
			}
			for sub in t.types {
				_visit_ts_type(b, sub)
			}
			_leave_node_no_check(b)
		}
	case ^ast.Ts_Tuple_Type:
		if t != nil {
			_enter_node(b, t, t.id)
			for el in t.element_types {
				_visit_ts_tuple_elem(b, el)
			}
			_leave_node_no_check(b)
		}
	case ^ast.Ts_Type_Literal:
		if t != nil {
			_enter_node(b, t, t.id)
			for m in t.members {
				_visit_ts_signature(b, m)
			}
			_leave_node_no_check(b)
		}
	case ^ast.Ts_Type_Operator:
		if t != nil {
			_enter_node(b, t, t.id)
			_visit_ts_type(b, t.type_annotation)
			_leave_node_no_check(b)
		}
	case ^ast.Ts_Type_Predicate:
		if t != nil {
			_enter_node(b, t, t.id)
			switch pn in t.parameter_name {
			case ^ast.Ident_Name:
				_visit_ident_name(b, pn)
			case ^ast.Ts_This_Type:
				if pn != nil {
					_visit_leaf_node(b, pn, pn.id)
				}
			}
			if t.type_annotation != nil {
				_visit_ts_type_annotation(b, t.type_annotation)
			}
			_leave_node(b, t)
		}
	case ^ast.Ts_Type_Query:
		if t != nil {
			_enter_node(b, t, t.id)
			b.current_reference_flags = {.Value_As_Type}
			switch en in t.expr_name {
			case ^ast.Ident_Ref:
				_visit_ident_ref(b, en)
			case ^ast.Ts_Qualified_Name:
				_visit_ts_qualified_name(b, en)
			case ^ast.This_Expr:
				if en != nil {
					_visit_leaf_node(b, en, en.id)
				}
			case ^ast.Ts_Import_Type:
				b.current_reference_flags = {}
				_visit_ts_import_type(b, en)
			}
			b.current_reference_flags = {}
			if t.type_arguments != nil {
				_visit_ts_type_param_inst(b, t.type_arguments)
			}
			_leave_node_no_check(b)
		}
	case ^ast.Ts_Type_Reference:
		if t != nil {
			_enter_node(b, t, t.id)
			b.current_reference_flags = {.Type}
			if t.qualified != nil {
				_visit_ts_type_name(b, t.qualified)
			} else {
				_visit_ident_ref(b, &t.ident)
			}
			b.current_reference_flags = {}
			if t.type_arguments != nil {
				_visit_ts_type_param_inst(b, t.type_arguments)
			}
			_leave_node_no_check(b)
		}
	case ^ast.Ts_Union_Type:
		if t != nil {
			_enter_node(b, t, t.id)
			for sub in t.types {
				_visit_ts_type(b, sub)
			}
			_leave_node_no_check(b)
		}
	case ^ast.Jsdoc_Nullable_Type:
		if t != nil {
			_enter_node(b, t, t.id)
			_visit_ts_type(b, t.type_annotation)
			_leave_node(b, t)
		}
	case ^ast.Jsdoc_Non_Nullable_Type:
		if t != nil {
			_enter_node(b, t, t.id)
			_visit_ts_type(b, t.type_annotation)
			_leave_node(b, t)
		}
	case ^ast.Jsdoc_Unknown_Type:
		if t != nil {
			_enter_node(b, t, t.id)
			_leave_node(b, t)
		}
	}
}

_visit_ts_tuple_elem :: proc(b: ^Semantic_Builder, el: ast.Ts_Tuple_Elem) {
	if el == nil {
		return
	}
	if opt, is_opt := el.(^ast.Ts_Optional_Type); is_opt {
		if opt != nil {
			_enter_node(b, opt, opt.id)
			_visit_ts_type(b, opt.type_annotation)
			_leave_node_no_check(b)
		}
		return
	}
	if rest, is_rest := el.(^ast.Ts_Rest_Type); is_rest {
		if rest != nil {
			_enter_node(b, rest, rest.id)
			_visit_ts_type(b, rest.type_annotation)
			_leave_node_no_check(b)
		}
		return
	}
	if ty, ok := ast.ts_tuple_elem_as_type(el); ok {
		_visit_ts_type(b, ty)
	}
}

// =============================================================================
// Early Syntax Checker Dispatch (called from _leave_node when b.check_syntax)
// =============================================================================

_check_node :: proc(b: ^Semantic_Builder, node: ast.Ast_Node) {
	#partial switch n in node {
	case ^ast.Program:
		_check_duplicate_class_elements(b)
		_check_unresolved_exports(b, n)
		_check_import_value_redeclarations(b)
		if b.sem.is_ts {
			_check_ts_export_assignment_in_program(b, n)
		}
	case ^ast.Binding_Ident:
		_check_identifier(b, n.name, n.span)
		_check_binding_identifier(b, n)
	case ^ast.Ident_Ref:
		_check_identifier(b, n.name, n.span)
		_check_identifier_reference(b, n)
	case ^ast.Label_Ident:
		_check_identifier(b, n.name, n.span)
	case ^ast.Private_Ident:
		_check_private_identifier_outside_class(b, n)
	case ^ast.Numeric_Literal:
		_check_number_literal(b, n)
	case ^ast.String_Literal:
		_check_string_literal(b, n)
	case ^ast.Directive:
		_check_directive(b, n)
	case ^ast.With_Stmt:
		_check_function_declaration(b, n.body, false)
		_check_with_statement(b, n)
	case ^ast.Break_Stmt:
		_check_break_statement(b, n)
	case ^ast.Continue_Stmt:
		_check_continue_statement(b, n)
	case ^ast.Labeled_Stmt:
		_check_labeled_statement(b, n)
		_check_function_declaration_in_labeled_statement(b, n.body)
	case ^ast.For_In_Stmt:
		_check_function_declaration(b, n.body, false)
		_check_for_statement_left(b, n.left, true)
		if b.sem.is_ts {
			_check_ts_for_statement_left(b, n.left, true)
		}
	case ^ast.For_Of_Stmt:
		_check_function_declaration(b, n.body, false)
		_check_for_of_statement(b, n)
		_check_for_statement_left(b, n.left, false)
		if b.sem.is_ts {
			_check_ts_for_statement_left(b, n.left, false)
		}
	case ^ast.While_Stmt:
		_check_function_declaration(b, n.body, false)
	case ^ast.Do_While_Stmt:
		_check_function_declaration(b, n.body, false)
	case ^ast.For_Stmt:
		_check_function_declaration(b, n.body, false)
	case ^ast.If_Stmt:
		_check_function_declaration(b, n.consequent, true)
		if n.alternate != nil {
			_check_function_declaration(b, n.alternate, true)
		}
	case ^ast.Class_Node:
		_check_class(b, n)
		if !b.sem.is_ts {
			_check_class_redeclaration(b, n)
		} else {
			_check_ts_class(b, n)
		}
	case ^ast.Function_Node:
		if !b.sem.is_ts {
			_check_function_redeclaration(b, n)
		}
	case ^ast.Method_Definition:
		if b.sem.is_ts {
			_check_ts_method_definition(b, n)
		}
	case ^ast.Super_Expr:
		_check_super(b, n)
	case ^ast.Formal_Parameters:
		if b.sem.is_ts {
			_check_ts_formal_parameters(b, n)
		}
	case ^ast.Await_Expr:
		_check_await_expression(b, n)
	case ^ast.Object_Expr:
		_check_object_expression(b, n)
	case ^ast.Unary_Expr:
		_check_unary_expression(b, n)
	case ^ast.Yield_Expr:
		_check_yield_expression(b, n)
	case ^ast.Variable_Declaration:
		_check_variable_declaration(b, n)
	case ^ast.Variable_Declarator:
		if !b.sem.is_ts {
			_check_variable_declarator_redeclaration(b, n)
		}
	case ^ast.Jsdoc_Nullable_Type:
		if b.sem.is_ts {
			_check_jsdoc_nullable_type(b, n)
		}
	case ^ast.Jsdoc_Non_Nullable_Type:
		if b.sem.is_ts {
			_check_jsdoc_non_nullable_type(b, n)
		}
	case ^ast.Jsdoc_Unknown_Type:
		if b.sem.is_ts {
			_check_jsdoc_unknown_type(b, n)
		}
	case ^ast.Ts_Type_Predicate:
		if b.sem.is_ts {
			_check_ts_type_predicate(b, n)
		}
	case ^ast.Ts_Module_Declaration:
		if b.sem.is_ts {
			if _ts_module_is_external(n) {
				_check_ts_external_module_declaration(b, n)
			} else if _ts_module_is_global(n) {
				_check_ts_global_declaration(b, n)
			} else {
				_check_ts_namespace_declaration(b, n)
			}
		}
	case ^ast.Ts_Enum_Declaration:
		if b.sem.is_ts {
			_check_ts_enum_declaration(b, n)
		}
	case ^ast.Ts_Infer_Type:
		if b.sem.is_ts {
			_check_ts_infer_type(b, n)
		}
	}
}
