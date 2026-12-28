#+vet explicit-allocators
package checker

import "core:strings"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

// =============================================================================
// JSX / TSX Typechecking (mirrors TypeScript / tsgo `checker/jsx.go`)
// =============================================================================

@(private = "file")
_Jsx_Ref_Kind :: enum u8 {
	Component = 0, // construct signatures (class component)
	Function  = 1, // call signatures (stateless function component)
	Mixed     = 2, // intrinsic or mixed union
}

// Type-check a JSX element (`<div ...>children</div>`, `<Comp<T> ... />`).
@(require_results)
check_jsx_element :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Jsx_Element,
) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_ERROR
	}
	if cached := _get_cached_node_type(c, file_id, e.id); cached != ct.TYPE_NONE {
		return cached
	}
	diags_before := len(c.diags.items) if c.diags != nil else 0
	res := _check_jsx_element_inner(c, file_id, e)
	if c.flow_state.eval_depth == 0 && (c.diags == nil || len(c.diags.items) == diags_before) {
		_cache_node_type(c, file_id, e.id, res)
	}
	return res
}

@(private = "file", require_results)
_check_jsx_element_inner :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Jsx_Element,
) -> ct.Type_Id {
	open := &e.opening_element
	_check_jsx_preconditions(c, file_id, open.span, e.id)

	ns_sym := _resolve_jsx_namespace(c, file_id, e.id)
	jsx_elem_t := _get_jsx_type(c, ns_sym, c.atom_jsx_element)
	ret_elem_t := jsx_elem_t if jsx_elem_t != ct.TYPE_NONE else ct.TYPE_ANY

	// 1. Intrinsic elements (`<div />`, `<svg:path />`, `<my-element />`).
	if _is_jsx_intrinsic_name(open.name) {
		// TS2639: React components cannot include JSX namespace names (e.g. `<A:foo />`)
		// when JSX transform is enabled (`react` / `react-jsx` / `react-jsxdev`).
		if ns_name, is_ns := open.name.(^ast.Jsx_Namespaced_Name); is_ns && ns_name != nil {
			if c.opts.jsx == .React || c.opts.jsx == .React_JSX || c.opts.jsx == .React_JSX_Dev {
				if !_is_intrinsic_jsx_ident(ns_name.namespace.name) {
					emit_diag(
						c,
						file_id,
						ns_name.span,
						diag.DIAG_T_JSX_INVALID_COMPONENT,
						"jsx_namespaced_component",
						"lowercase intrinsic namespace",
						ns_name.namespace.name,
					)
				}
			}
		}

		if open.type_arguments != nil && len(open.type_arguments.params) > 0 {
			for ta in open.type_arguments.params {
				_ = get_type_from_type_node(c, file_id, ta)
			}
			emit_diag(
				c,
				file_id,
				open.type_arguments.span,
				diag.DIAG_T_JSX_NO_TYPE_ARGS_ON_INTRINSIC,
				"jsx_no_type_args_on_intrinsic",
				"0 type arguments",
				_jsx_element_name_text(open.name),
			)
		}

		tag_name := _jsx_element_name_text(open.name)
		tag_span := ast.jsx_element_name_span(open.name)
		target_props := _resolve_intrinsic_props_type(c, file_id, ns_sym, tag_name, tag_span)

		// Check `JSX.ElementType` constraint if declared (TS 5.1+).
		if elem_type_bound := _get_jsx_element_type_bound(c, ns_sym); elem_type_bound != ct.TYPE_NONE {
			lit_atom := intern_str(c, tag_name)
			lit_t, _ := ct.make_string_literal(&c.store, lit_atom, tag_name)
			if !is_type_assignable_to(c, lit_t, elem_type_bound) {
				emit_assign_error(
					c,
					file_id,
					tag_span,
					diag.DIAG_T_JSX_RETURN_TYPE_NOT_ASSIGNABLE,
					lit_t,
					elem_type_bound,
					"jsx_not_valid_element_type",
				)
			}
		}

		attrs_t := _build_jsx_attributes_type(c, file_id, e, ns_sym, target_props, false)
		if target_props != ct.TYPE_ANY && target_props != ct.TYPE_ERROR &&
			attrs_t != ct.TYPE_ANY && attrs_t != ct.TYPE_ERROR {
			_ = check_type_assignable_to(c, attrs_t, target_props, file_id, tag_span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
		}
		return ret_elem_t
	}

	// 2. Value components (`<Foo />`, `<App.Nav.Item />`, `<this.Item />`).
	tag_span := ast.jsx_element_name_span(open.name)
	tag_t := _check_jsx_tag_expr(c, file_id, open.name)
	// Also type-check closing tag expression (for non-intrinsic components) to catch broken refs.
	if e.has_closing && !_is_jsx_intrinsic_name(e.closing_element.name) {
		_ = _check_jsx_tag_expr(c, file_id, e.closing_element.name)
	}

	tag_f := ct.store_flags(&c.store, tag_t)
	if .Any in tag_f || .Error_Flag in tag_f {
		_ = _build_jsx_attributes_type(c, file_id, e, ns_sym, ct.TYPE_NONE, false)
		return ret_elem_t
	}

	// String type variable (`const Tag: string = ...`): permissive intrinsic.
	if .String in tag_f {
		_ = _build_jsx_attributes_type(c, file_id, e, ns_sym, ct.TYPE_NONE, false)
		return ret_elem_t
	}

	// String literal variable (`const Tag: "h1" = "h1"`): resolve via `JSX.IntrinsicElements`.
	if .String_Literal in tag_f {
		lit := ct.store_literal(&c.store, tag_t)
		lit_name := lit.raw_text if lit != nil else ""
		target_props := _resolve_intrinsic_props_type(c, file_id, ns_sym, lit_name, tag_span)
		attrs_t := _build_jsx_attributes_type(c, file_id, e, ns_sym, target_props, false)
		if target_props != ct.TYPE_ANY && target_props != ct.TYPE_ERROR &&
			attrs_t != ct.TYPE_ANY && attrs_t != ct.TYPE_ERROR {
			_ = check_type_assignable_to(c, attrs_t, target_props, file_id, tag_span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
		}
		return ret_elem_t
	}

	// Collect construct signatures first (class components), then call signatures (function components).
	apparent := get_apparent_type(c, tag_t)
	if apparent == ct.TYPE_NONE || apparent == ct.TYPE_ERROR {
		_ = _build_jsx_attributes_type(c, file_id, e, ns_sym, ct.TYPE_NONE, false)
		return ret_elem_t
	}

	construct_sigs := _get_construct_signatures(c, apparent)
	defer delete(construct_sigs, c.heap_alloc)
	call_sigs := _get_call_signatures(c, apparent)
	defer delete(call_sigs, c.heap_alloc)

	ref_kind := _Jsx_Ref_Kind.Mixed
	sigs: []ct.Sig_Id
	if len(construct_sigs) > 0 {
		sigs = construct_sigs
		ref_kind = .Component
	} else if len(call_sigs) > 0 {
		sigs = call_sigs
		ref_kind = .Function
	}

	// Union of mixed construct/call components (`FC | ClassComp` or `string | FC`):
	if len(sigs) == 0 && ct.store_kind(&c.store, apparent) == .Union {
		if _check_jsx_union_component(c, file_id, e, ns_sym, apparent, tag_t, tag_span) {
			return ret_elem_t
		}
	}

	if len(sigs) == 0 {
		_ = _build_jsx_attributes_type(c, file_id, e, ns_sym, ct.TYPE_NONE, false)
		emit_diag(
			c,
			file_id,
			tag_span,
			diag.DIAG_T_JSX_INVALID_COMPONENT,
			"jsx_no_construct_or_call_signatures",
			"JSX component",
			type_string(c, tag_t),
		)
		return ret_elem_t
	}

	// Select and instantiate the best matching component signature (supporting explicit & inferred generics).
	inst_sig_id, target_props, matched_ok := _resolve_jsx_component_call(
		c,
		file_id,
		e,
		ns_sym,
		tag_t,
		tag_span,
		sigs,
		ref_kind,
	)

	// Final attribute check against the chosen signature's props type.
	if matched_ok {
		attrs_t := _build_jsx_attributes_type(c, file_id, e, ns_sym, target_props, false)
		if target_props != ct.TYPE_ANY && target_props != ct.TYPE_ERROR && target_props != ct.TYPE_NONE && target_props != ct.TYPE_UNKNOWN &&
			attrs_t != ct.TYPE_ANY && attrs_t != ct.TYPE_ERROR {
			_ = check_type_assignable_to(c, attrs_t, target_props, file_id, tag_span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
		}
	}

	// Validate component return / instance type against `JSX.ElementType` (TS 5.1+) or `JSX.Element`/`JSX.ElementClass`.
	if elem_type_bound := _get_jsx_element_type_bound(c, ns_sym); elem_type_bound != ct.TYPE_NONE {
		if !is_type_assignable_to(c, tag_t, elem_type_bound) {
			emit_assign_error(
				c,
				file_id,
				tag_span,
				diag.DIAG_T_JSX_RETURN_TYPE_NOT_ASSIGNABLE,
				tag_t,
				elem_type_bound,
				"jsx_not_valid_element_type",
			)
		}
	} else if inst_sig_id != ct.SIG_ID_NONE {
		if sig := ct.store_signature(&c.store, inst_sig_id); sig != nil {
			_check_jsx_return_bound(c, file_id, ns_sym, ref_kind, sig.return_type, tag_span)
		}
	}

	return ret_elem_t
}

// Type-check a JSX fragment (`<>children</>`).
@(require_results)
check_jsx_fragment :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^ast.Jsx_Fragment,
) -> ct.Type_Id {
	if f == nil {
		return ct.TYPE_ERROR
	}
	if cached := _get_cached_node_type(c, file_id, f.id); cached != ct.TYPE_NONE {
		return cached
	}
	diags_before := len(c.diags.items) if c.diags != nil else 0
	res := _check_jsx_fragment_inner(c, file_id, f)
	if c.flow_state.eval_depth == 0 && (c.diags == nil || len(c.diags.items) == diags_before) {
		_cache_node_type(c, file_id, f.id, res)
	}
	return res
}

@(private = "file", require_results)
_check_jsx_fragment_inner :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^ast.Jsx_Fragment,
) -> ct.Type_Id {
	open_id := f.id
	_check_jsx_preconditions(c, file_id, f.span, open_id, true)

	// In classic `.React` mode, setting `jsxFactory` (or `@jsx`) without `jsxFragmentFactory` (or `@jsxFrag`) is an error.
	if c.opts.jsx == .React {
		meta := _get_file_meta(c, file_id)
		has_factory := len(c.opts.jsx_factory) > 0 || (meta != nil && len(meta.jsx_pragmas.jsx_factory) > 0)
		has_frag_factory := len(c.opts.jsx_fragment_factory) > 0 || (meta != nil && len(meta.jsx_pragmas.jsx_fragment_factory) > 0)
		if has_factory && !has_frag_factory {
			emit_diag(
				c,
				file_id,
				f.span,
				diag.DIAG_T_JSX_FRAGMENT_NO_FACTORY,
				"jsx_fragment_requires_factory",
				"jsxFragmentFactory or @jsxFrag",
				"<>...</>",
			)
		}
	}

	// Check all children expressions.
	child_types := _check_jsx_children(c, file_id, f.children, ct.TYPE_NONE, false)
	delete(child_types, c.heap_alloc)

	ns_sym := _resolve_jsx_namespace(c, file_id, open_id)
	jsx_elem_t := _get_jsx_type(c, ns_sym, c.atom_jsx_element)
	if jsx_elem_t == ct.TYPE_NONE || jsx_elem_t == ct.TYPE_ERROR {
		return ct.TYPE_ANY
	}
	return jsx_elem_t
}

// =============================================================================
// Preconditions & JSX Namespace Resolution
// =============================================================================

@(private = "file")
_check_jsx_preconditions :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	err_span: sp.Span,
	node_id: syntax.Node_Id,
	is_fragment: bool = false,
) {
	if c.opts.jsx == .None {
		emit_diag(
			c,
			file_id,
			err_span,
			diag.DIAG_T_JSX_REQUIRES_FLAG,
			"jsx_requires_flag",
			"--jsx option",
			"JSX",
		)
		return
	}
	// TS2874: In classic `.React` mode (when not using automatic `jsx-runtime`), the JSX factory
	// root identifier (`@jsx` pragma -> `jsxFactory` -> `"React"`, plus fragment factory for `<>`)
	// must be in scope as a value!
	if c.opts.jsx == .React {
		meta := _get_file_meta(c, file_id)
		has_auto_runtime := meta != nil && (meta.jsx_runtime_file_id != binder.FILE_ID_NONE || len(meta.jsx_runtime_spec) > 0)
		if !has_auto_runtime {
			factory_root := "React"
			if meta != nil && len(meta.jsx_pragmas.jsx_factory) > 0 {
				factory_root = _first_dotted_ident(meta.jsx_pragmas.jsx_factory)
			} else if len(c.opts.jsx_factory) > 0 {
				factory_root = _first_dotted_ident(c.opts.jsx_factory)
			}
			_check_jsx_factory_in_scope(c, file_id, err_span, node_id, factory_root)
			if is_fragment {
				frag_factory := ""
				if meta != nil && len(meta.jsx_pragmas.jsx_fragment_factory) > 0 {
					frag_factory = _first_dotted_ident(meta.jsx_pragmas.jsx_fragment_factory)
				} else if len(c.opts.jsx_fragment_factory) > 0 {
					frag_factory = _first_dotted_ident(c.opts.jsx_fragment_factory)
				}
				if len(frag_factory) > 0 && frag_factory != "null" && frag_factory != factory_root {
					_check_jsx_factory_in_scope(c, file_id, err_span, node_id, frag_factory)
				}
			}
		}
	}
}

@(private = "file")
_check_jsx_factory_in_scope :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	err_span: sp.Span,
	node_id: syntax.Node_Id,
	ident_name: string,
) {
	if len(ident_name) == 0 || ident_name == "null" {
		return
	}
	if atom, ok := lookup_pb_atom(c, ident_name); ok {
		sym := binder.resolve_name(
			c.pb,
			file_id,
			node_id,
			atom,
			binder.SYMBOL_VALUE_MASK | {.Alias},
		)
		if sym != binder.SYMBOL_ID_NONE {
			return
		}
	}
	emit_diag(
		c,
		file_id,
		err_span,
		diag.DIAG_T_CANNOT_FIND_NAME,
		"jsx_factory_not_in_scope",
		ident_name,
		ident_name,
	)
}

@(private = "file", require_results)
_is_intrinsic_jsx_ident :: #force_inline proc "contextless" (name: string) -> bool {
	if len(name) == 0 {
		return false
	}
	ch := name[0]
	return (ch >= 'a' && ch <= 'z') || ch == '_' || ch == '$'
}

@(private = "package", require_results)
_get_file_meta :: proc "contextless" (c: ^Checker, file_id: binder.File_Id) -> ^program.Program_File_Meta {
	if c == nil || c.prog == nil || file_id == binder.FILE_ID_NONE {
		return nil
	}
	idx := int(file_id)
	if idx < 0 || idx >= len(c.prog.files) {
		return nil
	}
	return &c.prog.files[idx]
}

// Resolve the active `JSX` namespace symbol in exact TypeScript priority order:
// 1. Implicit automatic `jsx-runtime` / `jsx-dev-runtime` module's exported `JSX` namespace
//    (when `react-jsx` / `react-jsxdev` / `jsxImportSource` / `@jsxImportSource` is active).
// 2. Active factory root namespace (`@jsx` pragma -> `jsxFactory` -> `"React"`), looking up `.JSX`.
// 3. Global `JSX` namespace (`pb.globals["JSX"]`).
@(private = "package", require_results)
_resolve_jsx_namespace :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
) -> binder.Symbol_Id {
	meta := _get_file_meta(c, file_id)

	// 1. Implicit `jsx-runtime` / `jsx-dev-runtime` module's exported `JSX` namespace
	//    (physical resolved module first, then ambient `declare module "<source>/jsx-(dev-)runtime"`).
	if meta != nil {
		if meta.jsx_runtime_file_id != binder.FILE_ID_NONE {
			if jsx_pb, has_jsx := lookup_pb_atom(c, "JSX"); has_jsx {
				if exp_sym, amb := binder.resolve_module_export(c.pb, meta.jsx_runtime_file_id, jsx_pb, emit_diag = false); !amb && exp_sym != binder.SYMBOL_ID_NONE {
					canon := binder.get_canonical_symbol(c.pb, exp_sym)
					if r_mem, r_ok := _resolve_alias(c, canon); r_ok {
						canon = binder.get_canonical_symbol(c.pb, r_mem)
					}
					if ms := binder.get_symbol(c.pb, canon); ms != nil && (ms.flags & (binder.SYMBOL_NAMESPACE_MASK | {.Alias})) != {} {
						return canon
					}
				}
			}
		}
		if len(meta.jsx_runtime_spec) > 0 {
			amb_mod := binder.get_ambient_module(c.pb, meta.jsx_runtime_spec)
			if amb_mod == binder.SYMBOL_ID_NONE && c.prog != nil {
				if _, matched_sym, ok := program.program_match_ambient_module(c.prog, meta.jsx_runtime_spec); ok {
					amb_mod = matched_sym
				}
			}
			if amb_mod != binder.SYMBOL_ID_NONE {
				if jsx_ns := _lookup_export_symbol(c, amb_mod, c.atom_jsx, binder.SYMBOL_NAMESPACE_MASK | {.Alias}); jsx_ns != binder.SYMBOL_ID_NONE {
					return jsx_ns
				}
			}
		}
	}

	// 2. Factory root namespace (e.g. `React.JSX`, `h.JSX`, `preact.JSX`).
	factory_root := "React"
	if meta != nil && len(meta.jsx_pragmas.jsx_factory) > 0 {
		factory_root = _first_dotted_ident(meta.jsx_pragmas.jsx_factory)
	} else if len(c.opts.jsx_factory) > 0 {
		factory_root = _first_dotted_ident(c.opts.jsx_factory)
	}
	if root_atom, ok := lookup_pb_atom(c, factory_root); ok {
		root_sym := binder.resolve_name(
			c.pb,
			file_id,
			node_id,
			root_atom,
			binder.SYMBOL_NAMESPACE_MASK | binder.SYMBOL_VALUE_MASK | {.Alias},
		)
		if root_sym != binder.SYMBOL_ID_NONE {
			if jsx_ns := _lookup_export_symbol(c, root_sym, c.atom_jsx, binder.SYMBOL_NAMESPACE_MASK | {.Alias}); jsx_ns != binder.SYMBOL_ID_NONE {
				return jsx_ns
			}
		}
	}

	// 3. Global `JSX` namespace fallback.
	if jsx_pb, ok := lookup_pb_atom(c, "JSX"); ok {
		if gsym, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, jsx_pb); found {
			canon := binder.get_canonical_symbol(c.pb, gsym)
			if resolved, r_ok := _resolve_alias(c, canon); r_ok {
				return binder.get_canonical_symbol(c.pb, resolved)
			}
			return canon
		}
	}

	return binder.SYMBOL_ID_NONE
}

@(private = "file", require_results)
_first_dotted_ident :: proc "contextless" (s: string) -> string {
	dot := strings.index_byte(s, '.')
	if dot > 0 {
		return s[:dot]
	}
	return s
}

@(private = "file", require_results)
_lookup_export_symbol :: proc(
	c: ^Checker,
	container_sym_in: binder.Symbol_Id,
	name_atom: str.Atom,
	allowed_flags: binder.Check_Symbol_Flags,
) -> binder.Symbol_Id {
	if container_sym_in == binder.SYMBOL_ID_NONE {
		return binder.SYMBOL_ID_NONE
	}
	container_sym := binder.get_canonical_symbol(c.pb, container_sym_in)
	if resolved, ok := _resolve_alias(c, container_sym); ok {
		container_sym = binder.get_canonical_symbol(c.pb, resolved)
	}
	cs := binder.get_symbol(c.pb, container_sym)
	if cs == nil || cs.exports == binder.SYMBOL_TABLE_ID_NONE {
		return binder.SYMBOL_ID_NONE
	}
	pb_atom, ok := lookup_pb_atom(c, atom_str(c, name_atom))
	if !ok {
		return binder.SYMBOL_ID_NONE
	}
	if mem_id, found := binder.symbol_table_pool_get(&c.pb.tables, cs.exports, pb_atom); found {
		mem_canon := binder.get_canonical_symbol(c.pb, mem_id)
		if r_mem, r_ok := _resolve_alias(c, mem_canon); r_ok {
			mem_canon = binder.get_canonical_symbol(c.pb, r_mem)
		}
		if ms := binder.get_symbol(c.pb, mem_canon); ms != nil && (ms.flags & allowed_flags) != {} {
			return mem_canon
		}
	}
	return binder.SYMBOL_ID_NONE
}

@(private = "file", require_results)
_get_jsx_symbol :: proc(
	c: ^Checker,
	ns_sym: binder.Symbol_Id,
	name_atom: str.Atom,
) -> binder.Symbol_Id {
	return _lookup_export_symbol(c, ns_sym, name_atom, binder.SYMBOL_TYPE_MASK | {.Alias})
}

@(private = "package", require_results)
_get_jsx_type :: proc(
	c: ^Checker,
	ns_sym: binder.Symbol_Id,
	name_atom: str.Atom,
) -> ct.Type_Id {
	sym_id := _get_jsx_symbol(c, ns_sym, name_atom)
	if sym_id == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE
	}
	t := get_declared_type_of_symbol(c, sym_id)
	if t == ct.TYPE_ERROR {
		return ct.TYPE_NONE
	}
	return t
}

// Instantiate a JSX type alias or generic interface with `type_args` (filling optional defaults).
@(private = "file", require_results)
_instantiate_jsx_symbol :: proc(
	c: ^Checker,
	sym_id: binder.Symbol_Id,
	type_args: []ct.Type_Id,
) -> ct.Type_Id {
	if sym_id == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id))
	if sym == nil {
		return ct.TYPE_NONE
	}

	if .Type_Alias in sym.flags {
		decl_node, decl_file := _find_type_alias_decl(c, sym)
		body_t := get_declared_type_of_symbol(c, sym.id)
		if decl_node == nil || decl_node.type_parameters == nil || len(decl_node.type_parameters.params) == 0 {
			return body_t
		}
		tparams := _resolve_type_param_list(c, decl_file, decl_node.type_parameters)
		defer delete(tparams, c.heap_alloc)
		if len(tparams) < len(type_args) {
			return ct.TYPE_NONE
		}
		filled, f_err := make([]ct.Type_Id, len(tparams), c.heap_alloc)
		if f_err != nil {
			return ct.TYPE_NONE
		}
		defer delete(filled, c.heap_alloc)
		for tp, i in tparams {
			if i < len(type_args) {
				filled[i] = type_args[i]
			} else if tpd := ct.store_type_param(&c.store, tp); tpd != nil && tpd.default_type != ct.TYPE_NONE {
				filled[i] = tpd.default_type
			} else {
				filled[i] = ct.TYPE_ANY
			}
		}
		mapper, _ := ct.make_array_mapper(&c.store, tparams, filled)
		return instantiate_type(c, body_t, mapper)
	}

	decl_t := get_declared_type_of_symbol(c, sym.id)
	if ct.store_kind(&c.store, decl_t) == .Object {
		ensure_object_members_resolved(c, decl_t)
		obj := ct.store_object(&c.store, decl_t)
		obj_tparams := ct.object_type_params(&c.store, obj)
		if obj != nil && len(obj_tparams) > 0 {
			if len(obj_tparams) < len(type_args) {
				return ct.TYPE_NONE
			}
			tparams, tp_err := make([]ct.Type_Id, len(obj_tparams), c.heap_alloc)
			if tp_err != nil {
				return ct.TYPE_NONE
			}
			defer delete(tparams, c.heap_alloc)
			copy(tparams, obj_tparams)

			filled, f_err := make([]ct.Type_Id, len(tparams), c.heap_alloc)
			if f_err != nil {
				return ct.TYPE_NONE
			}
			defer delete(filled, c.heap_alloc)
			for tp, i in tparams {
				if i < len(type_args) {
					filled[i] = type_args[i]
				} else if tpd := ct.store_type_param(&c.store, tp); tpd != nil && tpd.default_type != ct.TYPE_NONE {
					filled[i] = tpd.default_type
				} else {
					filled[i] = ct.TYPE_ANY
				}
			}
			ref_t, _ := ct.make_type_reference(&c.store, decl_t, filled)
			return ref_t
		}
	}
	return decl_t
}

@(private = "file", require_results)
_get_jsx_element_type_bound :: proc(c: ^Checker, ns_sym: binder.Symbol_Id) -> ct.Type_Id {
	sym_id := _get_jsx_symbol(c, ns_sym, c.atom_jsx_element_type)
	if sym_id == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE
	}
	t := _instantiate_jsx_symbol(c, sym_id, nil)
	if t == ct.TYPE_ERROR {
		return ct.TYPE_NONE
	}
	return t
}

// =============================================================================
// Tag Name Inspection & Intrinsic Element Lookup
// =============================================================================

@(private = "file", require_results)
_is_jsx_intrinsic_name :: #force_inline proc "contextless" (name: ast.Jsx_Element_Name) -> bool {
	#partial switch _ in name {
	case ast.Jsx_Identifier, ^ast.Jsx_Namespaced_Name:
		return true
	}
	return false
}

@(private = "file", require_results)
_jsx_element_name_text :: proc(name: ast.Jsx_Element_Name) -> string {
	switch n in name {
	case ast.Jsx_Identifier:
		return n.name
	case ^ast.Ident_Ref:
		return n.name if n != nil else ""
	case ^ast.This_Expr:
		return "this"
	case ^ast.Jsx_Namespaced_Name:
		if n != nil {
			return n.name.name
		}
		return ""
	case ^ast.Jsx_Member_Expression:
		if n != nil {
			return n.property.name
		}
		return ""
	}
	return ""
}

@(private = "file", require_results)
_jsx_attr_name_atom :: proc(c: ^Checker, item: ast.Jsx_Attribute_Item) -> (str.Atom, string, bool) {
	if item.kind == .Spread {
		return str.ATOM_NONE, "", false
	}
	if !item.is_namespaced {
		return intern_str(c, item.name.ident), item.name.ident, true
	}
	n := item.name.namespaced
	if n == nil {
		return str.ATOM_NONE, "", false
	}
	// Build `ns:name` in checker arena for exact lookup & duplicate detection.
	joined, err := strings.concatenate({n.namespace.name, ":", n.name.name}, c.heap_alloc)
	if err != nil {
		return str.ATOM_NONE, "", false
	}
	defer delete(joined, c.heap_alloc)
	atom := intern_str(c, joined)
	return atom, atom_str(c, atom), true
}

@(private = "file", require_results)
_jsx_element_full_tag_name :: proc(c: ^Checker, name: ast.Jsx_Element_Name) -> (str.Atom, string) {
	switch n in name {
	case ast.Jsx_Identifier:
		return intern_str(c, n.name), n.name
	case ^ast.Jsx_Namespaced_Name:
		if n == nil {
			return str.ATOM_NONE, ""
		}
		joined, err := strings.concatenate({n.namespace.name, ":", n.name.name}, c.heap_alloc)
		if err != nil {
			return str.ATOM_NONE, ""
		}
		defer delete(joined, c.heap_alloc)
		atom := intern_str(c, joined)
		return atom, atom_str(c, atom)
	case ^ast.Ident_Ref:
		if n == nil {
			return str.ATOM_NONE, ""
		}
		return intern_str(c, n.name), n.name
	case ^ast.This_Expr:
		return c.atom_this, "this"
	case ^ast.Jsx_Member_Expression:
		return str.ATOM_NONE, ""
	}
	return str.ATOM_NONE, ""
}

@(private = "file", require_results)
_resolve_intrinsic_props_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ns_sym: binder.Symbol_Id,
	tag_name: string,
	tag_span: sp.Span,
) -> ct.Type_Id {
	intr_t := _get_jsx_type(c, ns_sym, c.atom_intrinsic_elements)
	if intr_t == ct.TYPE_NONE || intr_t == ct.TYPE_ERROR {
		if c.opts.no_implicit_any {
			emit_diag(
				c,
				file_id,
				tag_span,
				diag.DIAG_T_JSX_MISSING_ELEMENT_TYPE,
				"jsx_missing_intrinsic_elements",
				"JSX.IntrinsicElements",
				"any",
			)
		}
		return ct.TYPE_ANY
	}
	tag_atom := intern_str(c, tag_name)
	if prop, ok := get_property_of_type(c, intr_t, tag_atom); ok {
		return prop.type_id
	}
	if idx_t, ok := get_index_value_of_type(c, intr_t, ct.TYPE_STRING); ok {
		return idx_t
	}
	emit_diag(
		c,
		file_id,
		tag_span,
		diag.DIAG_T_JSX_UNKNOWN_INTRINSIC,
		"jsx_unknown_intrinsic_element",
		"JSX.IntrinsicElements",
		tag_name,
	)
	return ct.TYPE_ANY
}

@(private = "file", require_results)
_check_jsx_tag_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	name: ast.Jsx_Element_Name,
) -> ct.Type_Id {
	switch n in name {
	case ^ast.Ident_Ref:
		return check_expr(c, file_id, n)
	case ^ast.This_Expr:
		return check_expr(c, file_id, n)
	case ^ast.Jsx_Member_Expression:
		return _check_jsx_member_expr(c, file_id, n)
	case ast.Jsx_Identifier, ^ast.Jsx_Namespaced_Name:
		return ct.TYPE_ANY
	}
	return ct.TYPE_ERROR
}

@(private = "file", require_results)
_check_jsx_member_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	mem: ^ast.Jsx_Member_Expression,
) -> ct.Type_Id {
	if mem == nil {
		return ct.TYPE_ERROR
	}
	obj_t: ct.Type_Id
	switch obj in mem.object {
	case ^ast.Ident_Ref:
		obj_t = check_expr(c, file_id, obj)
	case ^ast.This_Expr:
		obj_t = check_expr(c, file_id, obj)
	case ^ast.Jsx_Member_Expression:
		obj_t = _check_jsx_member_expr(c, file_id, obj)
	}
	prop_atom := intern_str(c, mem.property.name)
	if obj_t == ct.TYPE_ANY || obj_t == ct.TYPE_ERROR {
		return obj_t
	}
	if prop, ok := get_property_of_type(c, obj_t, prop_atom); ok {
		return prop.type_id
	}
	if idx_t, ok := get_index_value_of_type(c, obj_t, ct.TYPE_STRING); ok {
		return idx_t
	}
	emit_diag(
		c,
		file_id,
		mem.property.span,
		diag.DIAG_T_PROPERTY_NOT_EXIST,
		"property_not_exist",
		type_string(c, obj_t),
		mem.property.name,
	)
	return ct.TYPE_ERROR
}

// =============================================================================
// JSX Props Extraction, IntrinsicAttributes, LibraryManagedAttributes & Children Name
// =============================================================================

@(private = "file", require_results)
_get_jsx_children_prop_name :: proc(c: ^Checker, ns_sym: binder.Symbol_Id) -> (str.Atom, bool) {
	if c.opts.jsx == .React_JSX || c.opts.jsx == .React_JSX_Dev {
		return c.atom_children, true
	}
	container_t := _get_jsx_type(c, ns_sym, c.atom_element_children_attribute)
	if container_t == ct.TYPE_NONE || container_t == ct.TYPE_ERROR {
		return str.ATOM_NONE, false
	}
	if ct.store_kind(&c.store, container_t) == .Object {
		ensure_object_members_resolved(c, container_t)
		obj := ct.store_object(&c.store, container_t)
		props := ct.object_props(&c.store, obj)
		if obj != nil && len(props) == 1 {
			return props[0].name, true
		}
	}
	return str.ATOM_NONE, false
}

// Returns `(prop_name_atom, has_named_prop, use_instance_directly)` from `JSX.ElementAttributesProperty`.
@(private = "file", require_results)
_get_jsx_element_attributes_prop_name :: proc(
	c: ^Checker,
	ns_sym: binder.Symbol_Id,
) -> (
	prop_atom: str.Atom,
	has_named: bool,
	use_instance: bool,
) {
	container_t := _get_jsx_type(c, ns_sym, c.atom_element_attributes_property)
	if container_t == ct.TYPE_NONE || container_t == ct.TYPE_ERROR {
		return str.ATOM_NONE, false, false
	}
	if ct.store_kind(&c.store, container_t) == .Object {
		ensure_object_members_resolved(c, container_t)
		obj := ct.store_object(&c.store, container_t)
		if obj != nil {
			props := ct.object_props(&c.store, obj)
			if len(props) == 0 {
				return str.ATOM_NONE, false, true
			}
			if len(props) == 1 {
				return props[0].name, true, false
			}
		}
	}
	return str.ATOM_NONE, false, false
}

@(private = "file", require_results)
_intersect_with_intrinsic_attributes :: proc(
	c: ^Checker,
	ns_sym: binder.Symbol_Id,
	props_t: ct.Type_Id,
) -> ct.Type_Id {
	intr_attrs := _get_jsx_type(c, ns_sym, c.atom_intrinsic_attributes)
	if intr_attrs == ct.TYPE_NONE || intr_attrs == ct.TYPE_ERROR {
		return props_t
	}
	inter, _ := ct.make_intersection2(&c.store, intr_attrs, props_t)
	return inter
}

@(private = "file", require_results)
_apply_library_managed_attributes :: proc(
	c: ^Checker,
	ns_sym: binder.Symbol_Id,
	ctor_t: ct.Type_Id,
	props_t: ct.Type_Id,
) -> ct.Type_Id {
	lma_sym := _get_jsx_symbol(c, ns_sym, c.atom_library_managed_attributes)
	if lma_sym == binder.SYMBOL_ID_NONE {
		return props_t
	}
	args := [2]ct.Type_Id{ctor_t, props_t}
	res := _instantiate_jsx_symbol(c, lma_sym, args[:])
	if res == ct.TYPE_NONE || res == ct.TYPE_ERROR {
		return props_t
	}
	return res
}

@(private = "file", require_results)
_get_effective_props_for_signature :: proc(
	c: ^Checker,
	ns_sym: binder.Symbol_Id,
	ctor_t: ct.Type_Id,
	sig_id: ct.Sig_Id,
	ref_kind: _Jsx_Ref_Kind,
	file_id: binder.File_Id = binder.FILE_ID_NONE,
	err_span: sp.Span = {},
	has_attrs: bool = false,
	report: bool = false,
) -> ct.Type_Id {
	sig_ptr := ct.store_signature(&c.store, sig_id)
	if sig_ptr == nil {
		return ct.TYPE_ANY
	}
	// Copy signature header by value because helper calls below may reallocate `c.store.signatures`.
	sig := sig_ptr^

	props_t := ct.TYPE_UNKNOWN
	if ref_kind == .Component {
		prop_atom, has_named, use_instance := _get_jsx_element_attributes_prop_name(c, ns_sym)
		inst_t := sig.return_type
		if has_named {
			if (ct.store_flags(&c.store, inst_t) & {.Any, .Error_Flag}) != {} {
				props_t = inst_t
			} else if p, ok := get_property_of_type(c, inst_t, prop_atom); ok {
				props_t = p.type_id
			} else {
				// TS2607: JSX element class does not support attributes because it does not have a 'props' property.
				if has_attrs && report && file_id != binder.FILE_ID_NONE {
					emit_diag(
						c,
						file_id,
						err_span,
						diag.DIAG_T_JSX_INVALID_COMPONENT,
						"jsx_class_no_props_property",
						atom_str(c, prop_atom),
						type_string(c, inst_t),
					)
				}
				return ct.TYPE_UNKNOWN
			}
		} else if use_instance {
			props_t = inst_t
		} else if len(sig.params) > 0 {
			props_t = sig.params[0].type_id
		} else {
			props_t = ct.TYPE_UNKNOWN
		}

		props_t = _apply_library_managed_attributes(c, ns_sym, ctor_t, props_t)
		if props_t == ct.TYPE_ANY || props_t == ct.TYPE_ERROR {
			return props_t
		}

		// Intersect with `JSX.IntrinsicClassAttributes<Instance>`.
		ica_sym := _get_jsx_symbol(c, ns_sym, c.atom_intrinsic_class_attributes)
		if ica_sym != binder.SYMBOL_ID_NONE {
			ica_args := [1]ct.Type_Id{inst_t}
			ica_t := _instantiate_jsx_symbol(c, ica_sym, ica_args[:])
			if ica_t != ct.TYPE_NONE && ica_t != ct.TYPE_ERROR {
				props_t, _ = ct.make_intersection2(&c.store, ica_t, props_t)
			}
		}
		return _intersect_with_intrinsic_attributes(c, ns_sym, props_t)
	}

	// Function component: 1st parameter type, or `unknown` when 0 parameters
	// (which intersects cleanly with `JSX.IntrinsicAttributes` when present, matching TS).
	if len(sig.params) > 0 {
		props_t = sig.params[0].type_id
	} else {
		props_t = ct.TYPE_UNKNOWN
	}
	props_t = _apply_library_managed_attributes(c, ns_sym, ctor_t, props_t)
	if props_t == ct.TYPE_ANY || props_t == ct.TYPE_ERROR {
		return props_t
	}
	return _intersect_with_intrinsic_attributes(c, ns_sym, props_t)
}

// =============================================================================
// Component Overload & Generic Type Argument Resolution (Explicit + Inferred)
// =============================================================================

@(private = "file", require_results)
_resolve_jsx_component_call :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Jsx_Element,
	ns_sym: binder.Symbol_Id,
	tag_t: ct.Type_Id,
	tag_span: sp.Span,
	sigs: []ct.Sig_Id,
	ref_kind: _Jsx_Ref_Kind,
) -> (
	inst_sig_id: ct.Sig_Id,
	target_props: ct.Type_Id,
	ok: bool,
) {
	open := &e.opening_element
	ta_node := open.type_arguments

	if len(sigs) == 1 {
		inst_id, props_t, _ := _instantiate_jsx_signature(c, file_id, e, ns_sym, tag_t, tag_span, sigs[0], ta_node, ref_kind, true)
		return inst_id, props_t, true
	}

	ordered := reorder_overload_candidates(c, sigs, c.heap_alloc)
	defer delete(ordered, c.heap_alloc)

	checkpoint := len(c.diags.items) if c.diags != nil else 0
	for sid in ordered {
		inst_id, props_t, inst_ok := _instantiate_jsx_signature(c, file_id, e, ns_sym, tag_t, tag_span, sid, ta_node, ref_kind, false)
		if inst_ok {
			attrs_t := _build_jsx_attributes_type(c, file_id, e, ns_sym, props_t, true)
			matched := props_t == ct.TYPE_ANY || attrs_t == ct.TYPE_ANY || is_type_assignable_to(c, attrs_t, props_t)
			if matched {
				if c.diags != nil {
					diag.bag_rewind(c.diags, checkpoint)
				}
				_invalidate_jsx_element_caches(c, file_id, e)
				return inst_id, props_t, true
			}
		}
		if c.diags != nil {
			diag.bag_rewind(c.diags, checkpoint)
		}
		_invalidate_jsx_element_caches(c, file_id, e)
	}

	// Fallback: check against first signature and report errors.
	inst_id, props_t, _ := _instantiate_jsx_signature(c, file_id, e, ns_sym, tag_t, tag_span, sigs[0], ta_node, ref_kind, true)
	return inst_id, props_t, true
}

@(private = "file", require_results)
_instantiate_jsx_signature :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Jsx_Element,
	ns_sym: binder.Symbol_Id,
	tag_t: ct.Type_Id,
	tag_span: sp.Span,
	sig_id_in: ct.Sig_Id,
	ta_node: ^ast.Ts_Type_Parameter_Instantiation,
	ref_kind: _Jsx_Ref_Kind,
	report: bool,
) -> (
	inst_sig_id: ct.Sig_Id,
	props_t: ct.Type_Id,
	ok: bool,
) {
	sig_ptr := ct.store_signature(&c.store, sig_id_in)
	if sig_ptr == nil {
		return ct.SIG_ID_NONE, ct.TYPE_ERROR, false
	}
	sig := sig_ptr^

	has_attrs := len(e.opening_element.attributes) > 0

	// Non-generic signature.
	if len(sig.type_params) == 0 {
		if ta_node != nil && len(ta_node.params) > 0 {
			for ta in ta_node.params {
				_ = get_type_from_type_node(c, file_id, ta)
			}
			if report {
				emit_diag(c, file_id, ta_node.span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic", "0 type arguments", "")
			}
			return sig_id_in, _get_effective_props_for_signature(c, ns_sym, tag_t, sig_id_in, ref_kind, file_id, tag_span, has_attrs, report), false
		}
		return sig_id_in, _get_effective_props_for_signature(c, ns_sym, tag_t, sig_id_in, ref_kind, file_id, tag_span, has_attrs, report), true
	}

	tparams, tp_err := make([]ct.Type_Id, len(sig.type_params), c.heap_alloc)
	if tp_err != nil {
		return ct.SIG_ID_NONE, ct.TYPE_ERROR, false
	}
	defer delete(tparams, c.heap_alloc)
	copy(tparams, sig.type_params)

	// 1. Explicit type arguments: `<List<Item> items={items} />`.
	if ta_node != nil && len(ta_node.params) > 0 {
		targs, ta_ok := _resolve_and_check_type_args(c, file_id, tag_span, tparams, ta_node)
		defer delete(targs, c.heap_alloc)
		if !ta_ok {
			if !report {
				return ct.SIG_ID_NONE, ct.TYPE_ERROR, false
			}
			return sig_id_in, _get_effective_props_for_signature(c, ns_sym, tag_t, sig_id_in, ref_kind, file_id, tag_span, has_attrs, report), true
		}
		mapper, _ := ct.make_array_mapper(&c.store, tparams, targs)
		inst_id := instantiate_signature(c, sig_id_in, mapper, true)
		return inst_id, _get_effective_props_for_signature(c, ns_sym, tag_t, inst_id, ref_kind, file_id, tag_span, has_attrs, report), true
	}

	// 2. Generic type argument inference from JSX attributes + children!
	// Pass 1: Build attributes object skipping context-sensitive callbacks (`x => ...`) so non-sensitive
	// props like `items={[1, 2]}` establish clean inference candidates for `T`.
	uninst_props := _get_effective_props_for_signature(c, ns_sym, tag_t, sig_id_in, ref_kind, file_id, tag_span, has_attrs, false)

	diag_cp := len(c.diags.items) if c.diags != nil else 0
	pass1_attrs := _build_jsx_attributes_type(c, file_id, e, ns_sym, uninst_props, true)
	if c.diags != nil {
		diag.bag_rewind(c.diags, diag_cp)
	}

	// Unwrap homomorphic mapped intersection targets (e.g. `Readonly<{ x?: boolean } & T>`)
	// so JSX attribute inference matches `{ x?: boolean } & T` cleanly!
	infer_target := _unwrap_jsx_homomorphic_mapped_target(c, uninst_props)
	inferred := infer_types_for_jsx(c, tparams, pass1_attrs, infer_target, &sig)
	defer delete(inferred, c.heap_alloc)

	// Invalidate speculative node caches inside JSX attributes/children so final check runs
	// with the resolved contextual types (e.g. `renderItem={x => x.toFixed()}` sees `x: number`)!
	_invalidate_jsx_element_caches(c, file_id, e)

	if len(inferred) == 0 {
		return sig_id_in, uninst_props, true
	}

	// Check inferred constraints (clamp if violated under report mode, reject candidate if probing).
	mapper, _ := ct.make_array_mapper(&c.store, tparams, inferred)
	clamped := false
	for tp, i in tparams {
		if i >= len(inferred) {
			break
		}
		inf_t := inferred[i]
		if inf_t == ct.TYPE_ANY || inf_t == ct.TYPE_ERROR || inf_t == ct.TYPE_NEVER {
			continue
		}
		if con := get_type_param_constraint(c, tp); con != ct.TYPE_NONE {
			inst_con := instantiate_type(c, con, mapper)
			if inst_con != ct.TYPE_ANY && inst_con != ct.TYPE_ERROR && !is_type_assignable_to(c, inf_t, inst_con) {
				if !report {
					return ct.SIG_ID_NONE, ct.TYPE_ERROR, false
				}
				inferred[i] = inst_con
				clamped = true
			}
		}
	}
	if clamped {
		mapper, _ = ct.make_array_mapper(&c.store, tparams, inferred)
	}

	inst_id := instantiate_signature(c, sig_id_in, mapper, true)
	return inst_id, _get_effective_props_for_signature(c, ns_sym, tag_t, inst_id, ref_kind, file_id, tag_span, has_attrs, report), true
}

// Unwrap homomorphic mapped types over intersections (e.g. `Readonly<{ x?: boolean } & T>`)
// for JSX attribute inference so `T` receives direct intersection inference candidates.
@(private = "file", require_results)
_unwrap_jsx_homomorphic_mapped_target :: proc(c: ^Checker, target: ct.Type_Id) -> ct.Type_Id {
	if target == ct.TYPE_NONE {
		return target
	}
	if ct.store_kind(&c.store, target) == .Mapped {
		if md := ct.store_mapped(&c.store, target); md != nil && md.name_type == ct.TYPE_NONE {
			idx := ct.store_index_type(&c.store, md.constraint_type)
			if idx == nil && md.origin != ct.TYPE_NONE {
				if orig_md := ct.store_mapped(&c.store, md.origin); orig_md != nil {
					idx = ct.store_index_type(&c.store, orig_md.constraint_type)
				}
			}
			if idx != nil {
				inner := instantiate_type(c, idx.target, md.mapper) if md.mapper != ct.MAPPER_ID_NONE else idx.target
				if ct.store_kind(&c.store, inner) == .Intersection {
					return inner
				}
			}
		}
	}
	if ct.store_kind(&c.store, target) == .Intersection {
		if inter := ct.store_intersection(&c.store, target); inter != nil && len(inter.types) > 0 {
			m_stack: [8]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			changed := false
			for m, i in members {
				um := _unwrap_jsx_homomorphic_mapped_target(c, m)
				if um != m {
					members[i] = um
					changed = true
				}
			}
			if changed {
				res, _ := ct.make_intersection(&c.store, members)
				return res
			}
		}
	}
	return target
}

// Handle union component types (`FC<A> | ClassComp<B>`): extract each member's props and intersect them.
@(private = "file", require_results)
_check_jsx_union_component :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Jsx_Element,
	ns_sym: binder.Symbol_Id,
	union_t: ct.Type_Id,
	tag_t: ct.Type_Id,
	tag_span: sp.Span,
) -> bool {
	u := ct.store_union(&c.store, union_t)
	if u == nil || len(u.types) == 0 {
		return false
	}
	// Copy slice header by value because member resolution below may reallocate `c.store.unions`.
	u_types := u.types

	member_props, mp_err := make([dynamic]ct.Type_Id, 0, len(u_types), c.heap_alloc)
	if mp_err != nil {
		return false
	}
	defer delete(member_props)

	for m in u_types {
		mf := ct.store_flags(&c.store, m)
		if .String in mf {
			_, _ = append(&member_props, ct.TYPE_ANY)
			continue
		}
		if .String_Literal in mf {
			lit := ct.store_literal(&c.store, m)
			lit_name := lit.raw_text if lit != nil else ""
			intr_p := _resolve_intrinsic_props_type(c, file_id, ns_sym, lit_name, tag_span)
			_, _ = append(&member_props, intr_p)
			continue
		}
		cs := _get_construct_signatures(c, m)
		defer delete(cs, c.heap_alloc)
		if len(cs) > 0 {
			_, _ = append(&member_props, _get_effective_props_for_signature(c, ns_sym, m, cs[0], .Component))
			continue
		}
		fs := _get_call_signatures(c, m)
		defer delete(fs, c.heap_alloc)
		if len(fs) > 0 {
			_, _ = append(&member_props, _get_effective_props_for_signature(c, ns_sym, m, fs[0], .Function))
			continue
		}
		return false
	}

	combined_props, _ := ct.make_intersection(&c.store, member_props[:])
	attrs_t := _build_jsx_attributes_type(c, file_id, e, ns_sym, combined_props, false)
	if combined_props != ct.TYPE_ANY && combined_props != ct.TYPE_ERROR &&
		attrs_t != ct.TYPE_ANY && attrs_t != ct.TYPE_ERROR {
		_ = check_type_assignable_to(c, attrs_t, combined_props, file_id, tag_span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	if elem_type_bound := _get_jsx_element_type_bound(c, ns_sym); elem_type_bound != ct.TYPE_NONE {
		if !is_type_assignable_to(c, tag_t, elem_type_bound) {
			emit_assign_error(c, file_id, tag_span, diag.DIAG_T_JSX_RETURN_TYPE_NOT_ASSIGNABLE, tag_t, elem_type_bound, "jsx_not_valid_element_type")
		}
	}
	return true
}

@(private = "file")
_check_jsx_return_bound :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ns_sym: binder.Symbol_Id,
	ref_kind: _Jsx_Ref_Kind,
	ret_t: ct.Type_Id,
	tag_span: sp.Span,
) {
	if ret_t == ct.TYPE_NONE || ret_t == ct.TYPE_ANY || ret_t == ct.TYPE_ERROR {
		return
	}
	switch ref_kind {
	case .Function:
		jsx_elem := _get_jsx_type(c, ns_sym, c.atom_jsx_element)
		if jsx_elem == ct.TYPE_NONE {
			return
		}
		bound, _ := ct.make_union2(&c.store, jsx_elem, ct.TYPE_NULL)
		if !is_type_assignable_to(c, ret_t, bound) {
			emit_assign_error(
				c,
				file_id,
				tag_span,
				diag.DIAG_T_JSX_RETURN_TYPE_NOT_ASSIGNABLE,
				ret_t,
				bound,
				"jsx_return_type_not_assignable",
			)
		}
	case .Component:
		elem_class := _get_jsx_type(c, ns_sym, c.atom_jsx_element_class)
		if elem_class == ct.TYPE_NONE {
			return
		}
		if !is_type_assignable_to(c, ret_t, elem_class) {
			emit_assign_error(
				c,
				file_id,
				tag_span,
				diag.DIAG_T_JSX_RETURN_TYPE_NOT_ASSIGNABLE,
				ret_t,
				elem_class,
				"jsx_instance_type_not_assignable",
			)
		}
	case .Mixed:
		jsx_elem := _get_jsx_type(c, ns_sym, c.atom_jsx_element)
		elem_class := _get_jsx_type(c, ns_sym, c.atom_jsx_element_class)
		if jsx_elem == ct.TYPE_NONE || elem_class == ct.TYPE_NONE {
			return
		}
		sfc_bound, _ := ct.make_union2(&c.store, jsx_elem, ct.TYPE_NULL)
		combined, _ := ct.make_union2(&c.store, sfc_bound, elem_class)
		if !is_type_assignable_to(c, ret_t, combined) {
			emit_assign_error(
				c,
				file_id,
				tag_span,
				diag.DIAG_T_JSX_RETURN_TYPE_NOT_ASSIGNABLE,
				ret_t,
				combined,
				"jsx_element_type_not_assignable",
			)
		}
	}
}

// =============================================================================
// JSX Attributes & Children Object Construction
// =============================================================================

@(private = "file", require_results)
_build_jsx_attributes_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Jsx_Element,
	ns_sym: binder.Symbol_Id,
	contextual_props: ct.Type_Id,
	skip_context_sensitive: bool,
) -> ct.Type_Id {
	open := &e.opening_element
	fresh_flags := ct.Object_Flags{
		.Anonymous,
		.Object_Literal,
		.Fresh_Literal,
		.Jsx_Attributes,
		.Members_Resolved,
		.Base_Types_Resolved,
	}
	obj_id, err := ct.make_object_type(&c.store, fresh_flags)
	if err != nil {
		return ct.TYPE_ERROR
	}
	reg_id, _ := ct.make_object_type(&c.store, {.Anonymous, .Object_Literal, .Jsx_Attributes, .Members_Resolved, .Base_Types_Resolved})

	mb_mark := member_builder_push(c)
	defer member_builder_pop(c, mb_mark)
	fresh_diffs: _Fresh_Reg_Diff_Buf
	defer _fresh_reg_diff_destroy(&fresh_diffs)

	children_prop_atom, has_children_prop := _get_jsx_children_prop_name(c, ns_sym)
	explicit_children_attr := false
	has_spread := false
	has_spread_any := false
	generic_spreads: [dynamic]ct.Type_Id
	defer if generic_spreads.allocator.procedure != nil {
		delete(generic_spreads)
	}
	spread_acc := ct.TYPE_NONE

	// Track seen explicit attribute names for duplicate attribute checking (inline buffer, zero heap for <=16 attrs).
	seen_inline: [16]str.Atom
	seen_len := 0
	seen_overflow: map[str.Atom]struct{}
	defer if len(seen_overflow) > 0 {
		delete(seen_overflow)
	}

	for item in open.attributes {
		if item.kind == .Spread {
			sp_attr := item.value.spread
			if sp_attr == nil {
				continue
			}
			has_spread = true
			spread_ctx := ct.TYPE_NONE
			if contextual_props != ct.TYPE_NONE && contextual_props != ct.TYPE_ANY && contextual_props != ct.TYPE_UNKNOWN {
				#partial switch _ in ast.expr_without_parens(sp_attr.argument) {
				case ^ast.Object_Expr, ^ast.Conditional_Expr, ^ast.Logical_Expr:
					spread_ctx = contextual_props
				}
			}
			spread_t := check_expr(c, file_id, sp_attr.argument, spread_ctx)
			if !_is_valid_spread_type(c, spread_t) {
				if !skip_context_sensitive {
					emit_diag(c, file_id, sp_attr.span, diag.DIAG_T_SPREAD_TYPE, "spread_must_be_object", "object", type_string(c, spread_t))
				}
				continue
			}
			if spread_t == ct.TYPE_ANY {
				has_spread_any = true
				continue
			}
			if ct.store_kind(&c.store, spread_t) == .Union {
				collapsed_t, collapsed_opt, can_collapse := _try_collapse_nullable_union_spread(c, spread_t)
				if can_collapse {
					if collapsed_t != ct.TYPE_NONE {
						if collapsed_opt {
							_merge_optional_spread_props(c, mb_mark, &fresh_diffs, collapsed_t)
						} else {
							_merge_spread_props(c, mb_mark, &fresh_diffs, collapsed_t, &generic_spreads)
						}
					}
					continue
				}
				chunk := _flush_object_spread_chunk(c, mb_mark, &fresh_diffs, &generic_spreads)
				if chunk != ct.TYPE_NONE {
					spread_acc = _spread_combine_types(c, spread_acc, chunk, 0)
				}
				spread_acc = _spread_combine_types(c, spread_acc, spread_t, 0)
				continue
			}
			_merge_spread_props(c, mb_mark, &fresh_diffs, spread_t, &generic_spreads)
			continue
		}

		key_atom, key_str, key_ok := _jsx_attr_name_atom(c, item)
		if key_ok && !skip_context_sensitive {
			is_dup := false
			if seen_len < len(seen_inline) && len(seen_overflow) == 0 {
				for k in 0 ..< seen_len {
					if seen_inline[k] == key_atom {
						is_dup = true
						break
					}
				}
				if !is_dup {
					seen_inline[seen_len] = key_atom
					seen_len += 1
				}
			} else {
				if len(seen_overflow) == 0 {
					seen_overflow = make(map[str.Atom]struct{}, 32, c.heap_alloc)
					for k in 0 ..< seen_len {
						seen_overflow[seen_inline[k]] = {}
					}
				}
				if key_atom in seen_overflow {
					is_dup = true
				} else {
					seen_overflow[key_atom] = {}
				}
			}
			if is_dup {
				emit_diag(
					c,
					file_id,
					ast.jsx_attribute_name_span(item),
					diag.DIAG_T_JSX_DUPLICATE_ATTR,
					"jsx_duplicate_attribute",
					"unique attribute name",
					key_str,
				)
			}
		}

		prop_ctx := _get_contextual_property_type(c, contextual_props, key_atom) if (key_ok && contextual_props != ct.TYPE_NONE) else ct.TYPE_NONE
		val_t, skipped := _check_jsx_attribute_value(c, file_id, item, prop_ctx, skip_context_sensitive)
		if skipped || !key_ok {
			if key_ok && has_children_prop && key_atom == children_prop_atom {
				explicit_children_attr = true
			}
			continue
		}

		if has_children_prop && key_atom == children_prop_atom {
			explicit_children_attr = true
		}

		reg_val_t := val_t
		if !_context_prefers_literal(c, prop_ctx) {
			reg_val_t = widen_fresh_type(c, val_t)
		} else {
			reg_val_t = ct.get_regular_type(&c.store, val_t)
		}
		fresh_val_t := reg_val_t
		if raw_h := ct.store_header(&c.store, val_t); raw_h != nil &&
			raw_h.kind == .Object && (.Fresh_Literal in raw_h.object_flags) {
			fresh_val_t = val_t
		}

		fresh_pinfo := ct.Prop_Info{
			name    = key_atom,
			type_id = fresh_val_t,
			decl    = binder.Node_Ref{file = file_id, node = e.id},
		}
		rel_idx := member_builder_add_prop(c, mb_mark, fresh_pinfo)
		if fresh_val_t != reg_val_t || _fresh_reg_diff_nonempty(&fresh_diffs) {
			_fresh_reg_diff_record(&fresh_diffs, rel_idx, reg_val_t, c.heap_alloc)
		}
	}

	// Process semantic JSX children (ignoring trivia-only whitespace and empty `{/* comment */}`).
	if len(e.children) > 0 {
		children_ctx := _get_contextual_property_type(c, contextual_props, children_prop_atom) if (has_children_prop && contextual_props != ct.TYPE_NONE) else ct.TYPE_NONE
		child_types := _check_jsx_children(c, file_id, e.children, children_ctx, skip_context_sensitive)
		defer delete(child_types, c.heap_alloc)

		if len(child_types) > 0 && has_children_prop {
			if explicit_children_attr && !skip_context_sensitive {
				emit_diag(
					c,
					file_id,
					open.span,
					diag.DIAG_T_JSX_CHILDREN_SPECIFIED_TWICE,
					"jsx_children_specified_twice",
					"single children source",
					atom_str(c, children_prop_atom),
				)
			}

			children_t: ct.Type_Id
			if len(child_types) == 1 {
				children_t = child_types[0]
			} else if _contextual_expects_tuple(c, children_ctx) {
				children_t, _ = ct.make_tuple_type(&c.store, child_types)
			} else {
				elem_u, _ := ct.make_union(&c.store, child_types)
				children_t = make_array_type(c, elem_u, false)
			}

			cinfo := ct.Prop_Info{
				name    = children_prop_atom,
				type_id = children_t,
				decl    = binder.Node_Ref{file = file_id, node = e.id},
			}
			rel_idx := member_builder_add_prop(c, mb_mark, cinfo)
			if _fresh_reg_diff_nonempty(&fresh_diffs) {
				_fresh_reg_diff_record(&fresh_diffs, rel_idx, children_t, c.heap_alloc)
			}
		}
	}

	if has_spread_any {
		return ct.TYPE_ANY
	}
	if spread_acc != ct.TYPE_NONE {
		tail := _flush_object_spread_chunk(c, mb_mark, &fresh_diffs, &generic_spreads)
		if tail != ct.TYPE_NONE {
			spread_acc = _spread_combine_types(c, spread_acc, tail, 0)
		}
		return spread_acc
	}
	member_builder_freeze(c, obj_id, mb_mark)
	_fresh_reg_diff_apply(c, mb_mark, &fresh_diffs)
	member_builder_freeze(c, reg_id, mb_mark)
	if has_spread {
		ct.store_header(&c.store, obj_id).object_flags += {.Contains_Spread}
		ct.store_header(&c.store, obj_id).object_flags -= {.Fresh_Literal}
	}
	ct.store_object(&c.store, obj_id).regular_type = reg_id
	if len(generic_spreads) > 0 {
		if obj_data := ct.store_object(&c.store, obj_id); obj_data != nil && (len(ct.object_props(&c.store, obj_data)) > 0 || len(ct.object_index_infos(&c.store, obj_data)) > 0) {
			_, _ = append(&generic_spreads, obj_id)
		}
		inter, _ := ct.make_intersection(&c.store, generic_spreads[:])
		return inter
	}
	return obj_id
}

@(private = "file", require_results)
_check_jsx_attribute_value :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	attr: ast.Jsx_Attribute_Item,
	prop_ctx: ct.Type_Id,
	skip_context_sensitive: bool,
) -> (
	type_id: ct.Type_Id,
	skipped: bool,
) {
	switch attr.kind {
	case .Boolean:
		// Boolean shorthand `<Comp disabled />` has literal type `true`.
		return ct.TYPE_TRUE, false

	case .String:
		raw := string(attr.value.str)
		atom := intern_str(c, raw)
		lit, _ := ct.make_string_literal(&c.store, atom, raw)
		fresh, _ := ct.make_fresh_literal(&c.store, lit)
		return fresh, false

	case .Expr:
		if attr.value.expr == nil {
			return ct.TYPE_ERROR, false
		}
		if skip_context_sensitive && _is_context_sensitive_expr(attr.value.expr) {
			return ct.TYPE_NONE, true
		}
		return check_expr(c, file_id, attr.value.expr, prop_ctx), false

	case .Element:
		return check_jsx_element(c, file_id, attr.value.element), false

	case .Fragment:
		return check_jsx_fragment(c, file_id, attr.value.fragment), false

	case .Spread:
		return ct.TYPE_ANY, false
	}
	return ct.TYPE_ANY, false
}

@(private = "file", require_results)
_check_jsx_children :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	children: []ast.Jsx_Child,
	children_ctx: ct.Type_Id,
	skip_context_sensitive: bool,
) -> []ct.Type_Id {
	// Count semantic (non-trivia, non-empty) children first for exact contextual typing.
	semantic_count := 0
	for ch in children {
		if _is_semantic_jsx_child(ch) {
			semantic_count += 1
		}
	}
	if semantic_count == 0 {
		return nil
	}

	out, err := make([dynamic]ct.Type_Id, 0, semantic_count, c.heap_alloc)
	if err != nil {
		return nil
	}

	sem_idx := 0
	for ch in children {
		if !_is_semantic_jsx_child(ch) {
			continue
		}
		child_ctx := _get_jsx_child_contextual_type(c, children_ctx, semantic_count, sem_idx)
		sem_idx += 1

		switch ch.kind {
		case .Text:
			_, _ = append(&out, ct.TYPE_STRING)

		case .Element:
			_, _ = append(&out, check_jsx_element(c, file_id, ch.payload.element))

		case .Fragment:
			_, _ = append(&out, check_jsx_fragment(c, file_id, ch.payload.fragment))

		case .Expression_Container:
			if ch.payload.expr != nil {
				if skip_context_sensitive && _is_context_sensitive_expr(ch.payload.expr) {
					continue
				}
				_, _ = append(&out, check_expr(c, file_id, ch.payload.expr, child_ctx))
			}

		case .Spread_Child:
			node := ch.payload.spread
			if node != nil {
				st := check_expr(c, file_id, node.expression)
				if st != ct.TYPE_ANY && st != ct.TYPE_ERROR {
					if elem_t, _, is_arr := get_array_element_type(c, st); is_arr {
						_, _ = append(&out, elem_t)
					} else {
						if !skip_context_sensitive {
							emit_diag(
								c,
								file_id,
								node.span,
								diag.DIAG_T_JSX_SPREAD_CHILD_NOT_ARRAY,
								"jsx_spread_child_not_array",
								"array type",
								type_string(c, st),
							)
						}
						_, _ = append(&out, st)
					}
				} else {
					_, _ = append(&out, st)
				}
			}
		}
	}

	return out[:]
}

@(private = "file", require_results)
_is_semantic_jsx_child :: #force_inline proc "contextless" (ch: ast.Jsx_Child) -> bool {
	switch ch.kind {
	case .Text:
		return !ch.only_trivia
	case .Expression_Container:
		return ch.payload.expr != nil
	case .Element:
		return ch.payload.element != nil
	case .Fragment:
		return ch.payload.fragment != nil
	case .Spread_Child:
		return ch.payload.spread != nil
	}
	return false
}

@(private = "file", require_results)
_get_jsx_child_contextual_type :: proc(
	c: ^Checker,
	children_ctx: ct.Type_Id,
	semantic_count: int,
	child_idx: int,
) -> ct.Type_Id {
	if children_ctx == ct.TYPE_NONE || children_ctx == ct.TYPE_ANY || children_ctx == ct.TYPE_ERROR {
		return ct.TYPE_NONE
	}
	if semantic_count == 1 {
		return children_ctx
	}
	// Multiple children: extract indexed element type from tuple/array contextual type.
	if ct.store_kind(&c.store, children_ctx) == .Tuple {
		if tup := ct.store_tuple(&c.store, children_ctx); tup != nil && child_idx < len(tup.elem_types) {
			return tup.elem_types[child_idx]
		}
	}
	if elem_t, _, is_arr := get_array_element_type(c, children_ctx); is_arr {
		return elem_t
	}
	if ct.store_kind(&c.store, children_ctx) == .Union {
		if u := ct.store_union(&c.store, children_ctx); u != nil {
			for m in u.types {
				if ct.store_kind(&c.store, m) == .Tuple {
					if tup := ct.store_tuple(&c.store, m); tup != nil && child_idx < len(tup.elem_types) {
						return tup.elem_types[child_idx]
					}
				}
				if elem_t, _, is_arr := get_array_element_type(c, m); is_arr {
					return elem_t
				}
			}
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_contextual_expects_tuple :: proc(c: ^Checker, ctx: ct.Type_Id) -> bool {
	if ctx == ct.TYPE_NONE {
		return false
	}
	if ct.store_kind(&c.store, ctx) == .Tuple {
		return true
	}
	if ct.store_kind(&c.store, ctx) == .Union {
		if u := ct.store_union(&c.store, ctx); u != nil {
			for m in u.types {
				if ct.store_kind(&c.store, m) == .Tuple {
					return true
				}
			}
		}
	}
	return false
}

// Surgically clear cached node types inside context-sensitive / contextualizable JSX
// attributes and expression children between speculative passes.
// NEVER wipes non-context-sensitive nested `<Child />` / `<>...</>` subtrees (prevents O(2^D) hang!).
@(private = "file")
_invalidate_jsx_element_caches :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Jsx_Element) {
	if e == nil {
		return
	}
	for item in e.opening_element.attributes {
		switch item.kind {
		case .Boolean, .String, .Element, .Fragment:
		case .Expr:
			if item.value.expr != nil {
				_invalidate_contextual_shell_cache(c, file_id, item.value.expr)
			}
		case .Spread:
			if item.value.spread != nil {
				_invalidate_contextual_shell_cache(c, file_id, item.value.spread.argument)
			}
		}
	}
	for ch in e.children {
		switch ch.kind {
		case .Text, .Element, .Fragment:
		case .Expression_Container:
			if ch.payload.expr != nil {
				_invalidate_contextual_shell_cache(c, file_id, ch.payload.expr)
			}
		case .Spread_Child:
			if ch.payload.spread != nil {
				_invalidate_contextual_shell_cache(c, file_id, ch.payload.spread.expression)
			}
		}
	}
}
