#+vet explicit-allocators
package semantic

import "core:mem"
import "mimir:arena"
import "mimir:ast"
import "mimir:cfg"
import "mimir:diag"
import "mimir:ecmascript"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"

// Optional host-dialect lifecycle hooks enabling embedded formats (Svelte, Vue, Astro, JSX)
// to inject synthetic symbols/scopes and visit template expressions at zero cost when nil.
Dialect_Hooks :: struct {
	user_data:     rawptr,
	on_enter_root: proc(ctx: ^Dialect_Ctx, prog: ^ast.Program),
	on_exit_root:  proc(ctx: ^Dialect_Ctx, prog: ^ast.Program),
	on_host_expr:  proc(ctx: ^Dialect_Ctx, expr: ^ast.Host_Expr),
}

// Opaque hook context passed to Dialect_Hooks callbacks.
Dialect_Ctx :: struct {
	builder:   ^Semantic_Builder,
	user_data: rawptr,
}

// Configuration for semantic.analyze; zero value {} runs JS+TS early syntax checks and
// builds Scoping + Class_Table while leaving Ast_Nodes, CFG, Enum_Data, and Dialect_Hooks opt-in.
Semantic_Options :: struct {
	skip_syntax_checks: bool,
	build_nodes:        bool,
	build_cfg:          bool,
	skip_class_table:   bool,
	eval_enums:         bool,
	dialect_hooks:      ^Dialect_Hooks,
}

// Complete semantic analysis output allocated in the caller-supplied Arena.
Semantic :: struct {
	scoping:            Scoping,
	nodes:              Ast_Nodes,
	has_nodes:          bool,
	cfg_graph:          cfg.Graph,
	has_cfg:            bool,
	class_table:        Class_Table,
	has_class_table:    bool,
	enum_data:          Enum_Data,
	has_enum_data:      bool,
	unused_label_nodes: []syntax.Node_Id,
	source_desc:        source.Source_Descriptor,
	source_id:          sp.Source_Id,
	is_module:          bool,
	is_ts:              bool,
	is_dts:             bool,
	allocator:          mem.Allocator,
}

// Output returned by semantic.analyze.
Semantic_Result :: struct {
	semantic:   Semantic,
	has_errors: bool,
}

// Run single-pass semantic analysis over prog into arena a, pushing any JS/TS early errors to bag.
// Total on malformed/partial ASTs containing Invalid_* nodes.
@(require_results)
analyze :: proc(
	a: ^arena.Arena,
	prog: ^ast.Program,
	bag: ^diag.Diag_Bag,
	opts: Semantic_Options = {},
) -> Semantic_Result {
	if a == nil || prog == nil {
		return {}
	}

	alloc := arena.allocator(a)
	scratch_buf: [4096]u8 = ---
	scratch_state := _Stack_Scratch_State{
		buf      = scratch_buf[:],
		fallback = alloc,
	}
	b: Semantic_Builder = ---
	if !_builder_init(&b, prog, bag, opts, alloc, _stack_scratch_allocator(&scratch_state)) {
		_builder_cleanup_scratch(&b)
		if bag != nil {
			diag.bag_push(bag, diag.Diagnostic{
				span      = prog.span,
				source_id = prog.source_id,
				code      = diag.DIAG_X_ENGINE_OOM,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "engine_oom",
			})
		}
		return Semantic_Result{
			semantic   = b.sem,
			has_errors = true,
		}
	}
	defer _builder_cleanup_scratch(&b)

	_visit_program(&b, prog)

	if b.build_cfg && (b.sem.cfg_graph.oom || b.cfg_builder.oom) {
		b.had_errors = true
	}

	// Finalize unused labels slice in arena.
	if len(b.labels.unused_label_nodes) > 0 {
		unused, err := arena.alloc_slice_clone(a, b.labels.unused_label_nodes[:])
		if err == nil {
			b.sem.unused_label_nodes = unused
		} else {
			b.had_errors = true
		}
	}

	return Semantic_Result{
		semantic   = b.sem,
		has_errors = b.had_errors,
	}
}

// Release resources owned by sem. Safe no-op for arena-backed analyses (where arena.reset/destroy
// reclaims all memory in O(1)), and frees backing containers if heap-backed.
destroy :: proc(sem: ^Semantic) {
	if sem == nil {
		return
	}
	scoping_destroy(&sem.scoping)
	if sem.has_nodes {
		ast_nodes_destroy(&sem.nodes)
	}
	if sem.has_cfg {
		cfg.destroy(&sem.cfg_graph)
	}
	if sem.has_class_table {
		class_table_destroy(&sem.class_table)
	}
	if sem.has_enum_data {
		enum_data_destroy(&sem.enum_data)
	}
	if len(sem.unused_label_nodes) > 0 && sem.allocator.procedure != nil {
		delete(sem.unused_label_nodes, sem.allocator)
	}
	sem^ = {}
}

// =============================================================================
// Dialect Hook Helpers
// =============================================================================

// Declare a host-synthesized symbol (e.g. Svelte `$state`, `$derived`, Vue `defineProps`)
// in the currently active lexical scope.
@(require_results)
dialect_declare_synthetic_symbol :: proc(
	ctx: ^Dialect_Ctx,
	name: string,
	span: sp.Span,
	flags: syntax.Symbol_Flags,
) -> syntax.Symbol_Id {
	if ctx == nil || ctx.builder == nil || len(name) == 0 {
		return syntax.SYMBOL_ID_NONE
	}
	b := ctx.builder
	atom, err := scoping_intern(&b.sem.scoping, name)
	if err != nil {
		return syntax.SYMBOL_ID_NONE
	}
	return scoping_add_binding(
		&b.sem.scoping,
		b.current_scope_id,
		atom,
		span,
		ancestry_current_node_id(&b.ancestry),
		flags,
	)
}

// Push a host-owned lexical scope (e.g. `.Template_Scope` or `.Script_Setup`) as a child
// of the active scope. Must be paired with dialect_pop_scope.
@(require_results)
dialect_push_scope :: proc(
	ctx: ^Dialect_Ctx,
	node_id: syntax.Node_Id,
	flags: syntax.Scope_Flags,
) -> syntax.Scope_Id {
	if ctx == nil || ctx.builder == nil {
		return syntax.SCOPE_ID_NONE
	}
	return _enter_scope(ctx.builder, node_id, flags)
}

// Pop the innermost host-owned lexical scope previously opened by dialect_push_scope.
dialect_pop_scope :: proc(ctx: ^Dialect_Ctx) {
	if ctx == nil || ctx.builder == nil {
		return
	}
	_leave_scope(ctx.builder)
}

// Visit an externally parsed expression (e.g. embedded template interpolation) inside the
// active semantic scope so its identifier references resolve against host and script bindings.
dialect_visit_extra_expr :: proc(ctx: ^Dialect_Ctx, expr: ast.Expr) {
	if ctx == nil || ctx.builder == nil || expr == nil {
		return
	}
	_visit_expr(ctx.builder, expr)
}

// Visit an externally parsed slice of statements (e.g. an instance `<script>` body living as a
// child scope of `<script module>`, or an embedded `{@const ...}` declaration) in the active scope.
dialect_visit_extra_stmts :: proc(ctx: ^Dialect_Ctx, stmts: []ast.Stmt) {
	if ctx == nil || ctx.builder == nil || len(stmts) == 0 {
		return
	}
	_visit_stmts(ctx.builder, stmts)
}

// Declare all bindings in an externally parsed binding pattern (e.g. `{#each}`, `{#await}`,
// `{@const}`, `{let}`, `let:`) in the active scope and visit any computed property keys,
// default initializers, and optional TS type annotation.
dialect_visit_extra_binding_pattern :: proc(
	ctx: ^Dialect_Ctx,
	pat: ast.Binding_Pattern,
	flags: syntax.Symbol_Flags,
	type_ann: ast.Ts_Type = nil,
) {
	if ctx == nil || ctx.builder == nil {
		return
	}
	b := ctx.builder
	if pat != nil {
		excludes: syntax.Symbol_Flags
		if .Block_Scoped_Variable in flags || .Const_Variable in flags {
			excludes = TS_EXCLUDES_BLOCK_SCOPED_VARIABLE
		} else if .Function_Scoped_Variable in flags {
			excludes = TS_EXCLUDES_FUNCTION_SCOPED_VARIABLE
		}
		bind_ctx := _Var_Bind_Ctx{
			b        = b,
			includes = flags,
			excludes = excludes,
		}
		ecmascript.bound_names_of_pattern(pat, _bind_lexical_var_cb, &bind_ctx)
		_visit_binding_pattern(b, pat)
	}
	if type_ann != nil {
		_visit_ts_type_annotation(b, type_ann)
	}
}

// Declare externally parsed formal parameters and optional TS type parameters
// (e.g. `{#snippet name<T>(param1: T, param2 = 1)}` or `<script lang="ts" generics="T">`)
// in the active semantic scope.
dialect_visit_extra_params :: proc(
	ctx: ^Dialect_Ctx,
	params: ^ast.Formal_Parameters,
	type_params: ^ast.Ts_Type_Parameter_Declaration = nil,
) {
	if ctx == nil || ctx.builder == nil {
		return
	}
	b := ctx.builder
	if type_params != nil {
		_visit_ts_type_param_decl(b, type_params)
	}
	if params != nil {
		_visit_formal_parameters(b, params)
	}
}

// Record an identifier reference discovered in host markup/directives (e.g. `<Component />`,
// `use:action`, `transition:fade`, `bind:value`, `class:active`, `$store`) in the active scope
// so referenced script and template symbols are marked as used.
dialect_record_extra_ident_ref :: proc(
	ctx: ^Dialect_Ctx,
	name: string,
	node_id: syntax.Node_Id,
	flags: syntax.Reference_Flags,
) -> syntax.Reference_Id {
	if ctx == nil || ctx.builder == nil || len(name) == 0 {
		return syntax.REFERENCE_ID_NONE
	}
	b := ctx.builder
	atom, err := scoping_intern(&b.sem.scoping, name)
	if err != nil {
		return syntax.REFERENCE_ID_NONE
	}
	ref_flags := flags if flags != {} else syntax.Reference_Flags{.Read}
	ref_id := scoping_add_reference(&b.sem.scoping, node_id, b.current_scope_id, ref_flags)
	if syntax.reference_id_is_none(ref_id) {
		return syntax.REFERENCE_ID_NONE
	}
	_, _ = append(
		&b.unresolved_refs,
		Pending_Unresolved{
			name            = atom,
			ref_id          = ref_id,
			lookup_scope_id = b.current_scope_id,
		},
	)
	return ref_id
}
