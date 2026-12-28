#+vet explicit-allocators
package test_mutate

import "core:fmt"
import "core:hash/xxhash"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"
import astro "../../astro"
import cfg "../../config"
import svelte "../../svelte"
import workspace "../../workspace"

// Maximum source byte length of an expression mutant whose replacement copies sub-expressions.
// Prevents pathological O(N^2) blowup on machine-generated multi-kilobyte expression trees.
MAX_EXPR_MUTANT_BYTES :: u32(8192)

// Discovered source target ready for AST mutant collection.
Target_File :: struct {
	rel_path: string,
	abs_path: string,
	kind:     workspace.File_Kind,
}

// =============================================================================
// Public Dialect Helpers & Target Discovery
// =============================================================================

// Returns true iff `kind` is a mutable JS/TS/JSX/TSX/Svelte/Astro dialect.
@(require_results)
file_kind_is_mutable :: proc "contextless" (kind: workspace.File_Kind) -> bool {
	#partial switch kind {
	case .JS, .MJS, .CJS, .JSX, .TS, .MTS, .CTS, .TSX, .Svelte, .Astro:
		return true
	}
	return false
}

// Returns true iff `kind` is eligible for `packages/check` type pre-filtering
// (TypeScript dialects plus `.svelte` `<script lang="ts">` and `.astro` TS frontmatter).
@(require_results)
file_kind_is_ts_checkable :: proc "contextless" (kind: workspace.File_Kind) -> bool {
	#partial switch kind {
	case .TS, .MTS, .CTS, .TSX, .Svelte, .Astro:
		return true
	}
	return false
}

// Returns true iff `globs` is empty or matches the canonical default `[test.mutate].include` (`["src/**"]`).
@(private = "file", require_results)
_is_default_mutate_include :: proc "contextless" (globs: []string) -> bool {
	if len(globs) == 0 {
		return true
	}
	if len(globs) != len(cfg.DEFAULT_TEST_MUTATE_INCLUDE) {
		return false
	}
	for g, i in globs {
		if g != cfg.DEFAULT_TEST_MUTATE_INCLUDE[i] {
			return false
		}
	}
	return true
}

// Discovers all mutable source files in `project_root` honoring `target_files`,
// `changed_only` + `changed_files`, `include`, `exclude`, `workspace_include`,
// `workspace_ignore`, `cache_dir`, and `.gitignore`.
// Returned slices and strings are allocated on `alloc`; free via `destroy_target_files`.
@(require_results)
discover_target_files :: proc(
	project_root: string,
	target_files: []string,
	include_globs: []string,
	exclude_globs: []string,
	changed_only: bool,
	changed_files: []string,
	alloc: mem.Allocator,
	cache_dir: string = "",
	workspace_include: []string = nil,
	workspace_ignore: []string = nil,
	respect_gitignore: bool = true,
) -> (
	targets: [dynamic]Target_File,
	ok: bool,
) {
	targets = make([dynamic]Target_File, 0, 16, alloc)
	if len(project_root) == 0 || !os.is_directory(project_root) {
		return targets, false
	}

	abs_root, rerr := os.get_absolute_path(project_root, alloc)
	if rerr != nil {
		return targets, false
	}
	defer delete(abs_root, alloc)
	norm_root := _strip_trailing_slashes(abs_root)
	raw_root := _strip_trailing_slashes(project_root)

	base_exclude := exclude_globs if len(exclude_globs) > 0 else cfg.DEFAULT_TEST_MUTATE_EXCLUDE[:]
	merged_exclude, me_err := make([dynamic]string, 0, len(base_exclude) + len(workspace_ignore), alloc)
	if me_err != .None {
		return targets, false
	}
	defer delete(merged_exclude)
	for ex in base_exclude {
		_, _ = append(&merged_exclude, ex)
	}
	for wi in workspace_ignore {
		if len(wi) > 0 {
			_, _ = append(&merged_exclude, wi)
		}
	}
	eff_exclude := merged_exclude[:]

	excl_set, excl_ok := workspace.glob_set_init(eff_exclude, alloc)
	if !excl_ok {
		return targets, false
	}
	defer workspace.glob_set_destroy(&excl_set)

	// Build normalized changed-file lookup set when `changed_only` is enabled.
	changed_set: map[string]struct{}
	changed_keys: [dynamic]string
	if changed_only {
		if len(changed_files) == 0 {
			return targets, true
		}
		changed_set = make(map[string]struct{}, max(8, len(changed_files) * 2), alloc)
		changed_keys = make([dynamic]string, 0, len(changed_files), alloc)
		for cf in changed_files {
			norm, nok := _normalize_rel_path_alloc(cf, norm_root, alloc, raw_root)
			if !nok || len(norm) == 0 {
				if nok {
					delete(norm, alloc)
				}
				continue
			}
			if _, exists := changed_set[norm]; exists {
				delete(norm, alloc)
				continue
			}
			changed_set[norm] = {}
			_, _ = append(&changed_keys, norm)
		}
	}
	defer {
		delete(changed_set)
		for k in changed_keys {
			delete(k, alloc)
		}
		delete(changed_keys)
	}

	seen := make(map[string]struct{}, 32, alloc)
	defer delete(seen)

	push_candidate :: proc(
		targets: ^[dynamic]Target_File,
		seen: ^map[string]struct{},
		norm_root: string,
		abs_path: string,
		rel_path: string,
		kind: workspace.File_Kind,
		excl_set: ^workspace.Glob_Set,
		apply_exclude: bool,
		changed_only: bool,
		changed_set: ^map[string]struct{},
		alloc: mem.Allocator,
	) {
		if !file_kind_is_mutable(kind) {
			return
		}
		if apply_exclude && workspace.glob_set_matches(excl_set, rel_path, false) {
			return
		}
		if changed_only {
			if _, hit := changed_set[rel_path]; !hit {
				return
			}
		}
		if _, dup := seen[rel_path]; dup {
			return
		}
		rel_c, e1 := strings.clone(rel_path, alloc)
		abs_c, e2 := strings.clone(abs_path, alloc)
		if e1 != .None || e2 != .None {
			if e1 == .None {
				delete(rel_c, alloc)
			}
			if e2 == .None {
				delete(abs_c, alloc)
			}
			return
		}
		seen[rel_c] = {}
		if _, aerr := append(targets, Target_File{
			rel_path = rel_c,
			abs_path = abs_c,
			kind     = kind,
		}); aerr != .None {
			delete_key(seen, rel_c)
			delete(rel_c, alloc)
			delete(abs_c, alloc)
		}
	}

	skip_dirs_buf := [4]string{"node_modules", ".git", ".mimir", cache_dir}
	skip_dirs := skip_dirs_buf[:4] if len(cache_dir) > 0 else skip_dirs_buf[:3]

	if len(target_files) > 0 {
		for raw in target_files {
			if len(raw) == 0 {
				continue
			}
			resolved, res_ok := _resolve_target_path(norm_root, raw, alloc)
			if !res_ok {
				continue
			}
			defer delete(resolved, alloc)

			if os.is_directory(resolved) {
				wres, werr := workspace.walk_workspace(workspace.Walk_Options{
					root_dir          = resolved,
					project_root      = norm_root,
					ignore            = eff_exclude,
					skip_rel_dirs     = skip_dirs,
					respect_gitignore = respect_gitignore,
				}, alloc)
				if werr == .None {
					for entry in wres.entries {
						push_candidate(
							&targets,
							&seen,
							norm_root,
							entry.abs_path,
							entry.rel_path,
							entry.kind,
							&excl_set,
							true,
							changed_only,
							&changed_set,
							alloc,
						)
					}
					workspace.walk_result_destroy(&wres)
				}
			} else if os.is_file(resolved) {
				rel, rel_ok := _normalize_rel_path_alloc(resolved, norm_root, alloc, raw_root)
				if rel_ok {
					kind := workspace.classify_path(resolved)
					// Explicit file target bypasses exclude globs unless non-mutable dialect.
					push_candidate(
						&targets,
						&seen,
						norm_root,
						resolved,
						rel,
						kind,
						&excl_set,
						false,
						changed_only,
						&changed_set,
						alloc,
					)
					delete(rel, alloc)
				}
			}
		}
	} else {
		eff_include := include_globs if len(include_globs) > 0 else cfg.DEFAULT_TEST_MUTATE_INCLUDE[:]

		// Polyglot root expansion: when `[test.mutate].include` uses the default `["src/**"]`
		// (or was omitted) AND `<project_root>/src` does not exist AND JS package root(s) are
		// discovered via `workspace.discover_workspace_package_roots`, expand per-package
		// `<pkg_rel>/src/**` (intersected with `[workspace].include` if non-empty), or fall back
		// to `[workspace].include` for packages without a `src/` directory.
		expanded_includes, ei_err := make([dynamic]string, 0, 4, alloc)
		if ei_err != .None {
			destroy_target_files(&targets, alloc)
			return targets, false
		}
		defer {
			for s in expanded_includes {
				delete(s, alloc)
			}
			delete(expanded_includes)
		}

		ws_inc_set: workspace.Glob_Set
		has_ws_inc_filter := false
		defer if has_ws_inc_filter {
			workspace.glob_set_destroy(&ws_inc_set)
		}

		if _is_default_mutate_include(include_globs) {
			root_src, rs_ok := _join_path_alloc(norm_root, "src", alloc)
			has_root_src := false
			if rs_ok {
				has_root_src = os.is_directory(root_src)
				delete(root_src, alloc)
			}
			if !has_root_src {
				pkg_roots, pkg_ok := workspace.discover_workspace_package_roots(
					norm_root,
					workspace_include,
					workspace_ignore,
					respect_gitignore,
					alloc,
				)
				if pkg_ok {
					defer {
						for pr in pkg_roots {
							delete(pr, alloc)
						}
						delete(pkg_roots, alloc)
					}
					if len(pkg_roots) > 0 {
						canon_root, cr_ok := workspace.confine_subdir_in_root(norm_root, ".", alloc)
						if !cr_ok {
							if cl, cerr := strings.clone(norm_root, alloc); cerr == .None {
								canon_root = cl
								cr_ok = true
							}
						}
						defer if cr_ok {
							delete(canon_root, alloc)
						}

						added_root_ws_inc := false
						for pr in pkg_roots {
							pkg_rel := ""
							if cr_ok && pr != canon_root && workspace.is_within_or_eq_canonical(pr, canon_root) {
								pkg_rel = pr[1:] if canon_root == "/" else pr[len(canon_root) + 1:]
							}
							pkg_src, ps_ok := _join_path_alloc(pr, "src", alloc)
							has_pkg_src := false
							if ps_ok {
								has_pkg_src = os.is_directory(pkg_src)
								delete(pkg_src, alloc)
							}
							if has_pkg_src {
								pat: string
								perr: mem.Allocator_Error
								if len(pkg_rel) > 0 {
									pat, perr = strings.concatenate({pkg_rel, "/src/**"}, alloc)
								} else {
									pat, perr = strings.clone("src/**", alloc)
								}
								if perr == .None {
									_, _ = append(&expanded_includes, pat)
								}
							} else if len(workspace_include) > 0 {
								if len(pkg_rel) > 0 {
									if pat, perr := strings.concatenate({pkg_rel, "/**"}, alloc); perr == .None {
										_, _ = append(&expanded_includes, pat)
									}
								} else if !added_root_ws_inc {
									added_root_ws_inc = true
									for wi in workspace_include {
										if pat, perr := strings.clone(wi, alloc); perr == .None {
											_, _ = append(&expanded_includes, pat)
										}
									}
								}
							}
						}

						if len(expanded_includes) > 0 {
							eff_include = expanded_includes[:]
							if len(workspace_include) > 0 {
								if gs, gs_ok := workspace.glob_set_init(workspace_include, alloc); gs_ok {
									ws_inc_set = gs
									has_ws_inc_filter = true
								}
							}
						}
					}
				}
			}
		}

		wres, werr := workspace.walk_workspace(workspace.Walk_Options{
			root_dir          = norm_root,
			project_root      = norm_root,
			include           = eff_include,
			ignore            = eff_exclude,
			skip_rel_dirs     = skip_dirs,
			respect_gitignore = respect_gitignore,
		}, alloc)
		if werr != .None {
			destroy_target_files(&targets, alloc)
			return targets, false
		}
		defer workspace.walk_result_destroy(&wres)

		for entry in wres.entries {
			if has_ws_inc_filter && !workspace.glob_set_matches(&ws_inc_set, entry.rel_path, false) {
				continue
			}
			push_candidate(
				&targets,
				&seen,
				norm_root,
				entry.abs_path,
				entry.rel_path,
				entry.kind,
				&excl_set,
				true,
				changed_only,
				&changed_set,
				alloc,
			)
		}
	}

	slice.sort_by(targets[:], proc(a, b: Target_File) -> bool {
		return a.rel_path < b.rel_path
	})
	return targets, true
}

destroy_target_files :: proc(targets: ^[dynamic]Target_File, alloc: mem.Allocator) {
	if targets == nil {
		return
	}
	for t in targets^ {
		delete(t.rel_path, alloc)
		delete(t.abs_path, alloc)
	}
	delete(targets^)
	targets^ = {}
}

// =============================================================================
// Multi-Dialect AST Mutant Collector
// =============================================================================

@(private = "file")
_Suppress_Range :: struct {
	start_line: u32, // 1-based inclusive
	end_line:   u32, // 1-based inclusive
}

@(private = "file")
_Host_Dialect :: enum u8 {
	Js_Ts = 0,
	Svelte,
	Astro,
}

@(private = "file")
_Collect_Ctx :: struct {
	out_arena:       ^arena.Arena,
	scratch_alloc:   mem.Allocator,
	sf:              ^source.Source_File,
	file_rel:        string,
	file_abs:        string,
	dialect:         _Host_Dialect,
	enabled:         Mutator_Set,
	suppress_ranges: []_Suppress_Range,
	next_id:         ^u32,
	out:             ^[dynamic]Mutant,
}

// Collects all AST mutants for a single source file (JS, MJS, CJS, JSX, TS, MTS, CTS, TSX,
// Svelte `<script>` + `<script module>`, or Astro frontmatter).
// Strings on emitted `Mutant`s are allocated in `out_arena`.
// `next_id` is incremented monotonically (starting from 1 so ID 0 is reserved for dry-run).
@(require_results)
collect_mutants_for_source :: proc(
	out_arena: ^arena.Arena,
	file_rel: string,
	file_abs: string,
	source_text: string,
	kind: workspace.File_Kind,
	enabled: Mutator_Set,
	next_id: ^u32,
	out: ^[dynamic]Mutant,
	alloc: mem.Allocator,
) -> (
	ok: bool,
) {
	if out_arena == nil || next_id == nil || out == nil || !file_kind_is_mutable(kind) {
		return false
	}

	file_rel_a, e1 := arena.alloc_string(out_arena, file_rel)
	file_abs_a, e2 := arena.alloc_string(out_arena, file_abs)
	if e1 != nil || e2 != nil {
		return false
	}

	desc := _descriptor_for_kind(kind)
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, file_abs, source_text, desc)
	if sf_err != nil {
		return false
	}
	defer source.destroy(&sf)

	if li_err := source.line_index_ensure(&sf, alloc); li_err != .None {
		return false
	}

	parse_arena: arena.Arena
	if arena.init(&parse_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	}) != nil {
		return false
	}
	defer arena.destroy(&parse_arena)

	bag: diag.Diag_Bag
	if diag.bag_init(&bag, {}, alloc) != .None {
		return false
	}
	defer diag.bag_destroy(&bag)

	start_count := len(out^)

	#partial switch kind {
	case .Svelte:
		sres := svelte.parse(&parse_arena, &sf, &bag, svelte.SVELTE_OPTIONS_DEFAULT)
		if sres.oom_hit || sres.doc == nil {
			return false
		}
		// Collect from BOTH `<script module>` and `<script>` in deterministic source order.
		scripts: [2]^svelte.Script_Block
		sc := 0
		if sres.doc.module_script != nil && sres.doc.module_script.parsed && sres.doc.module_script.parse.program != nil {
			scripts[sc] = sres.doc.module_script
			sc += 1
		}
		if sres.doc.instance_script != nil && sres.doc.instance_script.parsed && sres.doc.instance_script.parse.program != nil {
			scripts[sc] = sres.doc.instance_script
			sc += 1
		}
		if sc == 2 && scripts[1].body_span.start < scripts[0].body_span.start {
			scripts[0], scripts[1] = scripts[1], scripts[0]
		}
		for i in 0 ..< sc {
			prog := scripts[i].parse.program
			if prog == nil || scripts[i].parse.has_fatal_error || scripts[i].parse.has_errors {
				continue
			}
			_collect_from_program(out_arena, &sf, prog, file_rel_a, file_abs_a, .Svelte, enabled, next_id, out, alloc)
		}

	case .Astro:
		ares := astro.parse(&parse_arena, &sf, &bag, astro.ASTRO_OPTIONS_DEFAULT)
		if ares.oom_hit || ares.has_errors || ares.doc == nil {
			return false
		}
		if ares.doc.frontmatter != nil && ares.doc.frontmatter.program != nil {
			_collect_from_program(out_arena, &sf, ares.doc.frontmatter.program, file_rel_a, file_abs_a, .Astro, enabled, next_id, out, alloc)
		}

	case:
		pres := parser.parse(&parse_arena, &sf, &bag, parser.Parse_Options{
			skip_module_record = true,
		})
		if pres.has_fatal_error || pres.has_errors || pres.program == nil {
			return false
		}
		_collect_from_program(out_arena, &sf, pres.program, file_rel_a, file_abs_a, .Js_Ts, enabled, next_id, out, alloc)
	}

	// Assign deterministic content hashes with per-line ordinal disambiguation.
	_assign_mutant_hashes(out^[start_count:], &sf, alloc)
	return true
}

@(private = "file")
_collect_from_program :: proc(
	out_arena: ^arena.Arena,
	sf: ^source.Source_File,
	prog: ^ast.Program,
	file_rel: string,
	file_abs: string,
	dialect: _Host_Dialect,
	enabled: Mutator_Set,
	next_id: ^u32,
	out: ^[dynamic]Mutant,
	alloc: mem.Allocator,
) {
	if prog == nil {
		return
	}

	suppressions := _extract_suppression_ranges(sf, prog.comments, alloc)
	defer delete(suppressions)

	cctx := _Collect_Ctx{
		out_arena       = out_arena,
		scratch_alloc   = alloc,
		sf              = sf,
		file_rel        = file_rel,
		file_abs        = file_abs,
		dialect         = dialect,
		enabled         = enabled,
		suppress_ranges = suppressions[:],
		next_id         = next_id,
		out             = out,
	}

	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &cctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := ast.Visitor{
		enter_node = _visit_enter_node,
	}
	ast.walk_program(prog, &v, &wctx)
}

// =============================================================================
// AST Visitor Implementation
// =============================================================================

@(private = "file")
_visit_enter_node :: proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
	cctx := (^_Collect_Ctx)(ctx.user_data)
	kind := ast.node_kind(node)

	// 1. Hard-skip ALL TypeScript type positions & type-only declarations.
	if u8(kind) >= u8(ast.Ast_Kind.Ts_Any_Keyword) && u8(kind) <= u8(ast.Ast_Kind.Jsdoc_Unknown_Type) {
		return .Skip_Children
	}
	#partial switch kind {
	case .Ts_Type_Alias_Declaration,
	     .Ts_Interface_Declaration,
	     .Ts_Interface_Body,
	     .Ts_Interface_Heritage,
	     .Ts_Class_Implements,
	     .Ts_Property_Signature,
	     .Ts_Index_Signature,
	     .Ts_Index_Signature_Name,
	     .Ts_Call_Signature_Declaration,
	     .Ts_Method_Signature,
	     .Ts_Construct_Signature_Declaration,
	     .Ts_This_Parameter,
	     .Ts_Type_Parameter_Declaration,
	     .Ts_Type_Parameter,
	     .Ts_Type_Parameter_Instantiation,
	     .Ts_Import_Equals_Declaration,
	     .Ts_External_Module_Reference,
	     .Ts_Namespace_Export_Declaration,
	     .Import_Declaration,
	     .Export_Named_Declaration,
	     .Export_From_Declaration,
	     .Export_All_Declaration,
	     .Directive,
	     .Hashbang:
		return .Skip_Children
	}

	#partial switch n in node {
	case ^ast.Function_Node:
		if n.kind == .TS_Declare_Function || n.kind == .TS_Empty_Body_Function || (.Declare in n.flags) {
			return .Skip_Children
		}
		return .Continue

	case ^ast.Class_Node:
		if .Declare in n.flags {
			return .Skip_Children
		}
		return .Continue

	case ^ast.Variable_Declaration:
		if n.declare {
			return .Skip_Children
		}
		return .Continue

	case ^ast.Ts_Module_Declaration:
		if n.declare {
			return .Skip_Children
		}
		return .Continue

	case ^ast.Ts_Enum_Declaration:
		// P0-5: Skip ALL TypeScript enum declarations unconditionally (mutating enum initializers
		// with runtime schemata breaks TS18033/TS1061 constant-expression requirements).
		return .Skip_Children

	case ^ast.Export_Declaration:
		if n.export_kind == .Type {
			return .Skip_Children
		}
		return .Continue

	case ^ast.Variable_Declarator:
		// Astro hard guard: NEVER mutate `export const prerender` / `export const partial` initializers.
		if cctx.dialect == .Astro && _is_astro_protected_declarator(ctx, n) {
			return .Skip_Children
		}
		return .Continue

	case ^ast.Import_Expr:
		// Never mutate dynamic `import("...")` module specifier strings.
		return .Skip_Children

	case ^ast.Binary_Expr:
		_collect_binary_expr(cctx, ctx, n)
		return .Continue

	case ^ast.Logical_Expr:
		_collect_logical_expr(cctx, ctx, n)
		return .Continue

	case ^ast.Unary_Expr:
		_collect_unary_expr(cctx, ctx, n)
		return .Continue

	case ^ast.Update_Expr:
		_collect_update_expr(cctx, ctx, n)
		return .Continue

	case ^ast.Assignment_Expr:
		_collect_assignment_expr(cctx, ctx, n)
		return .Continue

	case ^ast.Conditional_Expr:
		_collect_conditional_expr(cctx, ctx, n)
		return .Continue

	case ^ast.If_Stmt:
		_collect_if_stmt(cctx, ctx, n)
		return .Continue

	case ^ast.Switch_Case:
		_collect_switch_case(cctx, ctx, n)
		return .Continue

	case ^ast.While_Stmt:
		_collect_while_stmt(cctx, ctx, n)
		return .Continue

	case ^ast.Do_While_Stmt:
		_collect_do_while_stmt(cctx, ctx, n)
		return .Continue

	case ^ast.For_Stmt:
		_collect_for_stmt(cctx, ctx, n)
		return .Continue

	case ^ast.Boolean_Literal:
		_collect_boolean_literal(cctx, ctx, n)
		return .Continue

	case ^ast.String_Literal:
		_collect_string_literal(cctx, ctx, n)
		return .Continue

	case ^ast.Template_Literal:
		_collect_template_literal(cctx, ctx, n)
		return .Continue

	case ^ast.RegExp_Literal:
		_collect_regexp_literal(cctx, ctx, n)
		return .Continue

	case ^ast.Array_Expr:
		_collect_array_expr(cctx, ctx, n)
		return .Continue

	case ^ast.New_Expr:
		_collect_new_expr(cctx, ctx, n)
		return .Continue

	case ^ast.Object_Expr:
		_collect_object_expr(cctx, ctx, n)
		return .Continue

	case ^ast.Arrow_Function_Expr:
		_collect_arrow_function_expr(cctx, ctx, n)
		return .Continue

	case ^ast.Block_Stmt:
		_collect_block_stmt(cctx, ctx, n)
		return .Continue

	case ^ast.Function_Body:
		_collect_function_body(cctx, ctx, n)
		return .Continue

	case ^ast.Chain_Expr:
		_collect_chain_expr(cctx, ctx, n)
		return .Continue

	case ^ast.Call_Expr:
		return _collect_call_expr(cctx, ctx, n)
	}

	return .Continue
}

// =============================================================================
// Per-Node Mutator Collectors
// =============================================================================

@(private = "file")
_collect_binary_expr :: proc(cctx: ^_Collect_Ctx, wctx: ^ast.Walk_Ctx, n: ^ast.Binary_Expr) {
	if sp.length(n.span) > MAX_EXPR_MUTANT_BYTES {
		return
	}
	fam: Mutator_Family
	reps: Op_Replacements
	if syntax.binary_op_is_arithmetic(n.op) {
		if .Arithmetic not_in cctx.enabled {
			return
		}
		fam = .Arithmetic
		reps = arithmetic_binary_mutations(n.op)
	} else if syntax.binary_op_is_equality(n.op) || syntax.binary_op_is_compare(n.op) {
		if .Equality not_in cctx.enabled {
			return
		}
		fam = .Equality
		reps = equality_binary_mutations(n.op)
	} else if syntax.binary_op_is_bitwise(n.op) {
		if .Bitwise not_in cctx.enabled {
			return
		}
		fam = .Bitwise
		reps = bitwise_binary_mutations(n.op)
	} else {
		return
	}
	if reps.count == 0 {
		return
	}

	left_span := ast.expr_span(n.left)
	right_span := ast.expr_span(n.right)
	op_str := syntax.binary_op_as_str(n.op)
	op_span, found := _find_operator_between(cctx.sf.text, left_span.end, right_span.start, op_str)
	if !found {
		return
	}

	needs_semi := _expr_needs_stmt_semi(wctx, n.span)
	// P0-5: Guard binary operator token merging (`a+-b`->`a- -b`, `a-+b`->`a+ +b`, `a*/*c*/b`->`a/ /*c*/b`, `a*/re/`->`a/ /re/`).
	pad_left := op_span.start > n.span.start && _is_op_merge_byte(cctx.sf.text[op_span.start - 1])
	pad_right := op_span.end < n.span.end && _is_op_merge_byte(cctx.sf.text[op_span.end])
	for i in 0 ..< reps.count {
		op_buf: [8]u8 = ---
		op_len := 0
		if pad_left {
			op_buf[op_len] = ' '
			op_len += 1
		}
		copy(op_buf[op_len:], reps.ops[i])
		op_len += len(reps.ops[i])
		if pad_right {
			op_buf[op_len] = ' '
			op_len += 1
		}
		repl, rok := _replace_subspan_arena(cctx.out_arena, cctx.sf.text, n.span, op_span, string(op_buf[:op_len]))
		if !rok {
			continue
		}
		_emit_mutant(cctx, fam, n.span, repl, false, .Expr, 0, false, needs_semi)
	}
}

@(private = "file")
_collect_logical_expr :: proc(cctx: ^_Collect_Ctx, wctx: ^ast.Walk_Ctx, n: ^ast.Logical_Expr) {
	needs_semi := _expr_needs_stmt_semi(wctx, n.span)

	if .Logical in cctx.enabled && sp.length(n.span) <= MAX_EXPR_MUTANT_BYTES {
		reps := logical_op_mutations(n.op)
		if reps.count > 0 {
			left_span := ast.expr_span(n.left)
			right_span := ast.expr_span(n.right)
			op_str := syntax.logical_op_as_str(n.op)
			if op_span, found := _find_operator_between(cctx.sf.text, left_span.end, right_span.start, op_str); found {
				// P0-4: Chained `a ?? b ?? c` replacing outer `??` with `&&` requires parenthesizing
				// unparenthesized `.Coalesce` sub-expressions (`(a ?? b) && c`) because JS forbids mixing `??` and `&&`.
				wrap_left := false
				wrap_right := false
				if n.op == .Coalesce {
					if l_log, is_log := n.left.(^ast.Logical_Expr); is_log && l_log.op == .Coalesce {
						wrap_left = true
					}
					if r_log, is_log := n.right.(^ast.Logical_Expr); is_log && r_log.op == .Coalesce {
						wrap_right = true
					}
				}

				for i in 0 ..< reps.count {
					repl: string
					rok: bool
					if wrap_left || wrap_right {
						repl, rok = _build_logical_wrapped_repl(
							cctx.out_arena,
							cctx.sf.text,
							n.span,
							left_span,
							op_span,
							right_span,
							reps.ops[i],
							wrap_left,
							wrap_right,
						)
					} else {
						repl, rok = _replace_subspan_arena(cctx.out_arena, cctx.sf.text, n.span, op_span, reps.ops[i])
					}
					if !rok {
						continue
					}
					_emit_mutant(cctx, .Logical, n.span, repl, false, .Expr, 0, false, needs_semi)
				}
			}
		}
	}

	// Conditional short-circuit on standalone/nested boolean logical expressions (`a && b`, `a || b`).
	// Skip direct `if`/`ternary`/`while`/`do-while`/`for` test expressions to avoid duplicates,
	// and respect enclosing loop test negation parity (`while (check(a && b))` suppresses `true`;
	// `while (!(a && b))` suppresses `false` so `!false` never creates an infinite loop).
	if .Conditional in cctx.enabled &&
	   (n.op == .And || n.op == .Or) &&
	   !_is_direct_conditional_test(wctx, rawptr(n)) {
		loop_info := _loop_test_info(wctx, rawptr(n))
		if !loop_info.in_loop_test || loop_info.negated {
			_emit_mutant(cctx, .Conditional, n.span, "true", false, .Expr, 0, false, needs_semi)
		}
		if !loop_info.in_loop_test || !loop_info.negated {
			_emit_mutant(cctx, .Conditional, n.span, "false", false, .Expr, 0, false, needs_semi)
		}
	}
}

@(private = "file")
_collect_unary_expr :: proc(cctx: ^_Collect_Ctx, wctx: ^ast.Walk_Ctx, n: ^ast.Unary_Expr) {
	if .Unary not_in cctx.enabled || sp.length(n.span) > MAX_EXPR_MUTANT_BYTES {
		return
	}
	arg_span := ast.expr_span(n.argument)
	if !sp.is_valid(arg_span) {
		return
	}

	#partial switch n.op {
	case .Unary_Plus:
		op_span, found := _find_operator_between(cctx.sf.text, n.span.start, arg_span.start, "+")
		if !found {
			return
		}
		// Prevent BOTH `a-+b` -> `a--b` AND `+-a` -> `--a` token merging!
		pad_l := n.span.start > 0 && cctx.sf.text[n.span.start - 1] == '-'
		pad_r := int(op_span.end) < len(cctx.sf.text) && cctx.sf.text[op_span.end] == '-'
		minus_op := " - " if (pad_l && pad_r) else (" -" if pad_l else ("- " if pad_r else "-"))
		repl, rok := _replace_subspan_arena(cctx.out_arena, cctx.sf.text, n.span, op_span, minus_op)
		if !rok {
			return
		}
		needs_semi := _expr_needs_stmt_semi(wctx, n.span)
		_emit_mutant(cctx, .Unary, n.span, repl, false, .Expr, 0, false, needs_semi)

	case .Unary_Negation:
		op_span, found := _find_operator_between(cctx.sf.text, n.span.start, arg_span.start, "-")
		if !found {
			return
		}
		// P0-5: Prevent BOTH `a+-b` -> `a++b` AND `-+a` -> `++a` token merging!
		pad_l := n.span.start > 0 && cctx.sf.text[n.span.start - 1] == '+'
		pad_r := int(op_span.end) < len(cctx.sf.text) && cctx.sf.text[op_span.end] == '+'
		plus_op := " + " if (pad_l && pad_r) else (" +" if pad_l else ("+ " if pad_r else "+"))
		repl, rok := _replace_subspan_arena(cctx.out_arena, cctx.sf.text, n.span, op_span, plus_op)
		if !rok {
			return
		}
		needs_semi := _expr_needs_stmt_semi(wctx, n.span)
		_emit_mutant(cctx, .Unary, n.span, repl, false, .Expr, 0, false, needs_semi)

	case .Bitwise_Not, .Logical_Not:
		arg_src, aok := sp.slice(arg_span, cctx.sf.text)
		if !aok || len(arg_src) == 0 {
			return
		}
		repl, err := arena.alloc_string(cctx.out_arena, arg_src)
		if err != nil {
			return
		}
		needs_semi := _expr_needs_stmt_semi(wctx, n.span)
		_emit_mutant(cctx, .Unary, n.span, repl, false, .Expr, 0, false, needs_semi)
	}
}

@(private = "file")
_collect_update_expr :: proc(cctx: ^_Collect_Ctx, wctx: ^ast.Walk_Ctx, n: ^ast.Update_Expr) {
	if .Update not_in cctx.enabled || sp.length(n.span) > MAX_EXPR_MUTANT_BYTES {
		return
	}
	arg_span := ast.simple_assign_target_span(n.argument)
	if !sp.is_valid(arg_span) {
		return
	}
	op_str := syntax.update_op_as_str(n.op)
	inv_str := update_op_inverse(n.op)
	if len(inv_str) == 0 {
		return
	}

	search_start := n.span.start if n.prefix else arg_span.end
	search_end := arg_span.start if n.prefix else n.span.end
	op_span, found := _find_operator_between(cctx.sf.text, search_start, search_end, op_str)
	if !found {
		return
	}

	repl, rok := _replace_subspan_arena(cctx.out_arena, cctx.sf.text, n.span, op_span, inv_str)
	if !rok {
		return
	}
	needs_semi := _expr_needs_stmt_semi(wctx, n.span)
	_emit_mutant(cctx, .Update, n.span, repl, false, .Expr, 0, false, needs_semi)
}

@(private = "file")
_collect_assignment_expr :: proc(cctx: ^_Collect_Ctx, wctx: ^ast.Walk_Ctx, n: ^ast.Assignment_Expr) {
	if .Assignment not_in cctx.enabled || sp.length(n.span) > MAX_EXPR_MUTANT_BYTES {
		return
	}
	reps := assignment_op_mutations(n.op)
	if reps.count == 0 {
		return
	}

	left_span := ast.assign_target_span(n.left)
	right_span := ast.expr_span(n.right)
	op_str := syntax.assignment_op_as_str(n.op)
	op_span, found := _find_operator_between(cctx.sf.text, left_span.end, right_span.start, op_str)
	if !found {
		return
	}

	needs_semi := _expr_needs_stmt_semi(wctx, n.span)
	for i in 0 ..< reps.count {
		repl, rok := _replace_subspan_arena(cctx.out_arena, cctx.sf.text, n.span, op_span, reps.ops[i])
		if !rok {
			continue
		}
		_emit_mutant(cctx, .Assignment, n.span, repl, false, .Expr, 0, false, needs_semi)
	}
}

@(private = "file")
_collect_conditional_expr :: proc(cctx: ^_Collect_Ctx, wctx: ^ast.Walk_Ctx, n: ^ast.Conditional_Expr) {
	if .Conditional not_in cctx.enabled {
		return
	}
	test_span := ast.expr_span(n.test)
	if !sp.is_valid(test_span) || sp.is_empty(test_span) {
		return
	}
	is_bool, bval := _expr_is_bool_literal(n.test)
	needs_semi := _expr_needs_stmt_semi(wctx, test_span)
	if !(is_bool && bval) {
		_emit_mutant(cctx, .Conditional, test_span, "true", false, .Expr, 0, false, needs_semi)
	}
	if !(is_bool && !bval) {
		_emit_mutant(cctx, .Conditional, test_span, "false", false, .Expr, 0, false, needs_semi)
	}
}

@(private = "file")
_collect_if_stmt :: proc(cctx: ^_Collect_Ctx, _: ^ast.Walk_Ctx, n: ^ast.If_Stmt) {
	if .Conditional not_in cctx.enabled {
		return
	}
	test_span := ast.expr_span(n.test)
	if !sp.is_valid(test_span) || sp.is_empty(test_span) {
		return
	}
	is_bool, bval := _expr_is_bool_literal(n.test)
	if !(is_bool && bval) {
		_emit_mutant(cctx, .Conditional, test_span, "true", false, .Expr, 0, false, false)
	}
	if !(is_bool && !bval) {
		_emit_mutant(cctx, .Conditional, test_span, "false", false, .Expr, 0, false, false)
	}
}

@(private = "file")
_collect_switch_case :: proc(cctx: ^_Collect_Ctx, wctx: ^ast.Walk_Ctx, n: ^ast.Switch_Case) {
	if .Conditional not_in cctx.enabled || len(n.consequent) == 0 {
		return
	}
	if _stmts_are_type_only(n.consequent) {
		return
	}
	// Never wrap a `case` containing top-level lexical declarations (`let`/`const`/`using`/`class`/`function`),
	// as sibling cases inside the same `switch` block may share lexical scope with them.
	if _switch_consequent_has_lexical_decl(n.consequent) {
		return
	}
	if len(n.consequent) == 1 {
		// Avoid duplicating `.Block` when a case body is a single `{ ... }` block and `.Block` is active.
		if _, is_blk := n.consequent[0].(^ast.Block_Stmt); is_blk && (.Block in cctx.enabled) {
			return
		}
		// Removing a lone unlabeled `break;` on a trailing case (last case, or followed only by empty cases)
		// is an equivalent mutant.
		if brk, is_brk := n.consequent[0].(^ast.Break_Stmt); is_brk && brk.label == nil && _is_trailing_switch_case(wctx, n) {
			return
		}
	}

	first_span := ast.stmt_span(n.consequent[0])
	last_span := ast.stmt_span(n.consequent[len(n.consequent) - 1])
	if !sp.is_valid(first_span) || !sp.is_valid(last_span) || !sp.is_valid(n.span) {
		return
	}

	search_start: u32
	if n.test != nil {
		test_span := ast.expr_span(n.test)
		if !sp.is_valid(test_span) {
			return
		}
		search_start = test_span.end
	} else {
		// `default:` — advance past the 7-byte `"default"` keyword.
		if int(n.span.start) + 7 > len(cctx.sf.text) {
			return
		}
		search_start = n.span.start + 7
	}

	colon_span, found := _find_operator_between(cctx.sf.text, search_start, first_span.start, ":")
	if !found {
		return
	}
	if colon_span.end > first_span.start || colon_span.end >= n.span.end || last_span.end > n.span.end {
		return
	}
	if colon_span.end - n.span.start > MAX_EXPR_MUTANT_BYTES {
		return
	}
	header_src, hok := sp.slice(sp.from_bounds(n.span.start, colon_span.end), cctx.sf.text)
	if !hok || len(header_src) == 0 {
		return
	}
	_emit_mutant(cctx, .Conditional, n.span, header_src, true, .Switch_Case_Body, colon_span.end, false, false)
}

@(private = "file")
_collect_while_stmt :: proc(cctx: ^_Collect_Ctx, _: ^ast.Walk_Ctx, n: ^ast.While_Stmt) {
	if .Conditional not_in cctx.enabled {
		return
	}
	test_span := ast.expr_span(n.test)
	if !sp.is_valid(test_span) || sp.is_empty(test_span) {
		return
	}
	// NEVER mutate loop condition to `true`! Only `false`.
	is_bool, bval := _expr_is_bool_literal(n.test)
	if is_bool && !bval {
		return
	}
	_emit_mutant(cctx, .Conditional, test_span, "false", false, .Expr, 0, false, false)
}

@(private = "file")
_collect_do_while_stmt :: proc(cctx: ^_Collect_Ctx, _: ^ast.Walk_Ctx, n: ^ast.Do_While_Stmt) {
	if .Conditional not_in cctx.enabled {
		return
	}
	test_span := ast.expr_span(n.test)
	if !sp.is_valid(test_span) || sp.is_empty(test_span) {
		return
	}
	// NEVER mutate loop condition to `true`! Only `false`.
	is_bool, bval := _expr_is_bool_literal(n.test)
	if is_bool && !bval {
		return
	}
	_emit_mutant(cctx, .Conditional, test_span, "false", false, .Expr, 0, false, false)
}

@(private = "file")
_collect_for_stmt :: proc(cctx: ^_Collect_Ctx, _: ^ast.Walk_Ctx, n: ^ast.For_Stmt) {
	if .Conditional not_in cctx.enabled || n.test == nil {
		return
	}
	test_span := ast.expr_span(n.test)
	if !sp.is_valid(test_span) || sp.is_empty(test_span) {
		return
	}
	// NEVER mutate loop condition to `true`! Only `false`.
	is_bool, bval := _expr_is_bool_literal(n.test)
	if is_bool && !bval {
		return
	}
	_emit_mutant(cctx, .Conditional, test_span, "false", false, .Expr, 0, false, false)
}

@(private = "file")
_collect_boolean_literal :: proc(cctx: ^_Collect_Ctx, wctx: ^ast.Walk_Ctx, n: ^ast.Boolean_Literal) {
	if .Boolean not_in cctx.enabled {
		return
	}
	// Guard: NEVER mutate `while (false)`, `do ... while (false)`, or `for (; false;)` to `true`!
	if !n.value && _is_direct_loop_condition(wctx, rawptr(n)) {
		return
	}
	// P2-4: Avoid duplicate `true -> false` / `false -> true` mutants when `.Conditional`
	// already mutates the direct test expression of `if`/`ternary`/`while`/`do-while`/`for`.
	if .Conditional in cctx.enabled && _is_direct_conditional_test(wctx, rawptr(n)) {
		return
	}
	repl := "false" if n.value else "true"
	needs_semi := _expr_needs_stmt_semi(wctx, n.span)
	_emit_mutant(cctx, .Boolean, n.span, repl, false, .Expr, 0, false, needs_semi)
}

@(private = "file")
_collect_string_literal :: proc(cctx: ^_Collect_Ctx, wctx: ^ast.Walk_Ctx, n: ^ast.String_Literal) {
	if .String not_in cctx.enabled {
		return
	}
	if _should_skip_string_literal(cctx, wctx, n) {
		return
	}
	raw_src, ok := sp.slice(n.span, cctx.sf.text)
	if !ok || len(raw_src) < 2 {
		return
	}
	is_empty := len(raw_src) == 2 // `""` or `''`
	repl := `"__mimir_mut__"` if is_empty else `""`
	needs_semi := _expr_needs_stmt_semi(wctx, n.span)
	_emit_mutant(cctx, .String, n.span, repl, false, .Expr, 0, false, needs_semi)
}

@(private = "file")
_collect_template_literal :: proc(cctx: ^_Collect_Ctx, wctx: ^ast.Walk_Ctx, n: ^ast.Template_Literal) {
	if .String not_in cctx.enabled {
		return
	}
	if _should_skip_template_literal(wctx, n) {
		return
	}
	raw_src, ok := sp.slice(n.span, cctx.sf.text)
	if !ok || len(raw_src) < 2 || raw_src[0] != '`' || raw_src[len(raw_src) - 1] != '`' {
		return
	}
	is_empty := len(n.expressions) == 0 && len(raw_src) == 2 // ``
	repl := "`__mimir_mut__`" if is_empty else "``"
	needs_semi := _expr_needs_stmt_semi(wctx, n.span)
	_emit_mutant(cctx, .String, n.span, repl, false, .Expr, 0, false, needs_semi)
}

@(private = "file")
_collect_regexp_literal :: proc(cctx: ^_Collect_Ctx, wctx: ^ast.Walk_Ctx, n: ^ast.RegExp_Literal) {
	if .Regex not_in cctx.enabled {
		return
	}
	if .Has_Invalid_Flags in n.lit_flags || .Has_Invalid_Pattern in n.lit_flags {
		return
	}
	cands := generate_regex_mutations(n, cctx.scratch_alloc)
	defer {
		for s in cands {
			delete(s, cctx.scratch_alloc)
		}
		delete(cands)
	}
	needs_semi := _expr_needs_stmt_semi(wctx, n.span)
	for cand in cands {
		repl, err := arena.alloc_string(cctx.out_arena, cand)
		if err != nil {
			continue
		}
		_emit_mutant(cctx, .Regex, n.span, repl, false, .Expr, 0, false, needs_semi)
	}
}

@(private = "file")
_collect_array_expr :: proc(cctx: ^_Collect_Ctx, wctx: ^ast.Walk_Ctx, n: ^ast.Array_Expr) {
	if .Array not_in cctx.enabled {
		return
	}
	repl := `["__mimir_mut__"]` if len(n.elements) == 0 else "[]"
	needs_semi := _expr_needs_stmt_semi(wctx, n.span)
	_emit_mutant(cctx, .Array, n.span, repl, false, .Expr, 0, false, needs_semi)
}

@(private = "file")
_collect_new_expr :: proc(cctx: ^_Collect_Ctx, wctx: ^ast.Walk_Ctx, n: ^ast.New_Expr) {
	if .Array not_in cctx.enabled {
		return
	}
	id, is_id := n.callee.(^ast.Ident_Ref)
	if !is_id || id.name != "Array" {
		return
	}
	needs_semi := _expr_needs_stmt_semi(wctx, n.span)
	args_repl := "()" if len(n.arguments) > 0 else `("__mimir_mut__")`

	if n.type_arguments != nil &&
	   sp.is_valid(n.type_arguments.span) &&
	   sp.contains(n.span, n.type_arguments.span) &&
	   n.type_arguments.span.end - n.span.start <= MAX_EXPR_MUTANT_BYTES {
		prefix, pok := sp.slice(sp.from_bounds(n.span.start, n.type_arguments.span.end), cctx.sf.text)
		if !pok {
			return
		}
		buf, berr := arena.alloc_slice(cctx.out_arena, u8, len(prefix) + len(args_repl))
		if berr != nil {
			return
		}
		copy(buf[:len(prefix)], prefix)
		copy(buf[len(prefix):], args_repl)
		_emit_mutant(cctx, .Array, n.span, string(buf), false, .Expr, 0, false, needs_semi)
		return
	}

	repl := "new Array()" if len(n.arguments) > 0 else `new Array("__mimir_mut__")`
	_emit_mutant(cctx, .Array, n.span, repl, false, .Expr, 0, false, needs_semi)
}

@(private = "file")
_collect_object_expr :: proc(cctx: ^_Collect_Ctx, wctx: ^ast.Walk_Ctx, n: ^ast.Object_Expr) {
	if .Object not_in cctx.enabled || len(n.properties) == 0 {
		return
	}
	needs_semi := _expr_needs_stmt_semi(wctx, n.span)
	_emit_mutant(cctx, .Object, n.span, "{}", false, .Expr, 0, false, needs_semi)
}

@(private = "file")
_collect_arrow_function_expr :: proc(cctx: ^_Collect_Ctx, _: ^ast.Walk_Ctx, n: ^ast.Arrow_Function_Expr) {
	if .Arrow not_in cctx.enabled || .Expression not_in n.flags {
		return
	}
	body_expr, is_expr := n.body.(ast.Expr)
	if !is_expr || body_expr == nil {
		return
	}
	if _, is_inv := body_expr.(^ast.Invalid_Expr); is_inv {
		return
	}
	if _expr_is_undefined(body_expr) {
		return
	}
	body_span := ast.expr_span(body_expr)
	if !sp.is_valid(body_span) || sp.is_empty(body_span) {
		return
	}
	_emit_mutant(cctx, .Arrow, body_span, "undefined", false, .Expr, 0, false, false)
}

@(private = "file")
_collect_block_stmt :: proc(cctx: ^_Collect_Ctx, _: ^ast.Walk_Ctx, n: ^ast.Block_Stmt) {
	if .Block not_in cctx.enabled || len(n.body) == 0 {
		return
	}
	// P2-4: Skip blocks containing ONLY TypeScript type-only declarations (`{ type T = number; }`).
	if _stmts_are_type_only(n.body) {
		return
	}
	if !_span_is_braced_block(cctx.sf.text, n.span) {
		return
	}
	_emit_mutant(cctx, .Block, n.span, "{}", true, .Statement_Block, n.span.start + 1, false, false)
}

@(private = "file")
_collect_function_body :: proc(cctx: ^_Collect_Ctx, wctx: ^ast.Walk_Ctx, n: ^ast.Function_Body) {
	if .Block not_in cctx.enabled || len(n.statements) == 0 {
		return
	}
	// P2-4: Skip function bodies containing ONLY TypeScript type-only declarations.
	if _stmts_are_type_only(n.statements) {
		return
	}
	if !_span_is_braced_block(cctx.sf.text, n.span) {
		return
	}
	// Hard guard: skip constructor bodies containing `super(...)` or belonging to a derived class!
	if _is_protected_constructor_body(wctx, n, cctx.scratch_alloc) {
		return
	}

	inner_start := n.span.start + 1
	if len(n.directives) > 0 {
		last_dir := n.directives[len(n.directives) - 1]
		if last_dir != nil && sp.is_valid(last_dir.span) && last_dir.span.end < n.span.end {
			inner_start = last_dir.span.end
		}
	}
	_emit_mutant(cctx, .Block, n.span, "{}", true, .Statement_Block, inner_start, false, false)
}

@(private = "file")
_collect_chain_expr :: proc(cctx: ^_Collect_Ctx, wctx: ^ast.Walk_Ctx, n: ^ast.Chain_Expr) {
	if .Optional_Chain not_in cctx.enabled || sp.length(n.span) > MAX_EXPR_MUTANT_BYTES {
		return
	}
	// P0-6: NEVER wrap `delete obj?.prop` in a ternary (would turn `delete` into a no-op even in dry-run!).
	if _is_inside_delete_operand(wctx, rawptr(n)) {
		return
	}
	needs_semi := _expr_needs_stmt_semi(wctx, n.span)

	// Walk every chain element in `n` (outer to inner) and emit one mutant per optional `?.` link,
	// anchored at the enclosing `Chain_Expr` span to preserve short-circuit semantics!
	cur: ast.Expr
	switch ce in n.expression {
	case ^ast.Call_Expr:
		cur = ce
	case ^ast.Static_Member_Expr:
		cur = ce
	case ^ast.Computed_Member_Expr:
		cur = ce
	case ^ast.Private_Field_Expr:
		cur = ce
	case ^ast.Ts_Non_Null_Expr:
		cur = ce
	}

	for cur != nil {
		#partial switch e in cur {
		case ^ast.Static_Member_Expr:
			if e.optional {
				obj_s := ast.expr_span(e.object)
				if qdot, ok := _find_operator_between(cctx.sf.text, obj_s.end, e.property.span.start, "?."); ok {
					// P2-2: `1?.toString()` -> `1 .toString()` (avoid `1.toString()` SyntaxError!).
					dot_repl := " ." if (qdot.start > 0 && cctx.sf.text[qdot.start - 1] >= '0' && cctx.sf.text[qdot.start - 1] <= '9') else "."
					if repl, rok := _replace_subspan_arena(cctx.out_arena, cctx.sf.text, n.span, qdot, dot_repl); rok {
						_emit_mutant(cctx, .Optional_Chain, n.span, repl, false, .Optional_Chain, 0, false, needs_semi)
					}
				}
			}
			cur = e.object

		case ^ast.Private_Field_Expr:
			if e.optional && e.field != nil {
				obj_s := ast.expr_span(e.object)
				if qdot, ok := _find_operator_between(cctx.sf.text, obj_s.end, e.field.span.start, "?."); ok {
					dot_repl := " ." if (qdot.start > 0 && cctx.sf.text[qdot.start - 1] >= '0' && cctx.sf.text[qdot.start - 1] <= '9') else "."
					if repl, rok := _replace_subspan_arena(cctx.out_arena, cctx.sf.text, n.span, qdot, dot_repl); rok {
						_emit_mutant(cctx, .Optional_Chain, n.span, repl, false, .Optional_Chain, 0, false, needs_semi)
					}
				}
			}
			cur = e.object

		case ^ast.Computed_Member_Expr:
			if e.optional {
				obj_s := ast.expr_span(e.object)
				expr_s := ast.expr_span(e.expression)
				if qdot, ok := _find_operator_between(cctx.sf.text, obj_s.end, expr_s.start, "?."); ok {
					if repl, rok := _replace_subspan_arena(cctx.out_arena, cctx.sf.text, n.span, qdot, ""); rok {
						_emit_mutant(cctx, .Optional_Chain, n.span, repl, false, .Optional_Chain, 0, false, needs_semi)
					}
				}
			}
			cur = e.object

		case ^ast.Call_Expr:
			if e.optional {
				callee_s := ast.expr_span(e.callee)
				// Svelte 5 rune guard: never mutate optional call on rune.
				if !(cctx.dialect == .Svelte && is_svelte_rune_call(e)) {
					if qdot, ok := _find_operator_between(cctx.sf.text, callee_s.end, e.span.end, "?."); ok {
						if repl, rok := _replace_subspan_arena(cctx.out_arena, cctx.sf.text, n.span, qdot, ""); rok {
							_emit_mutant(cctx, .Optional_Chain, n.span, repl, false, .Optional_Chain, 0, false, needs_semi)
						}
					}
				}
			}
			cur = e.callee

		case ^ast.Ts_Non_Null_Expr:
			cur = e.expression

		case:
			cur = nil
		}
	}
}

@(private = "file")
_collect_call_expr :: proc(cctx: ^_Collect_Ctx, wctx: ^ast.Walk_Ctx, n: ^ast.Call_Expr) -> ast.Walk_Control {
	// Svelte 5 hard guard: NEVER mutate rune call heads (`$state`, `$derived`, `$props`, `$effect`, etc.).
	// Skip `$inspect(...)` completely (dev-only diagnostic rune); for all other runes still descend
	// into arguments so `$state(a + b)` / `$derived(x > 0)` / `$effect(() => { ... })` get mutated.
	if cctx.dialect == .Svelte && is_svelte_rune_call(n) {
		if _is_svelte_inspect_call(n) {
			return .Skip_Children
		}
		return .Continue
	}

	if .Method_Expr not_in cctx.enabled {
		return .Continue
	}

	mem_expr, is_static_mem := n.callee.(^ast.Static_Member_Expr)
	if !is_static_mem {
		return .Continue
	}

	prop_name := mem_expr.property.name
	if swapped, has_swap := method_expr_inverse(prop_name); has_swap {
		obj_span := ast.expr_span(mem_expr.object)
		prop_span := mem_expr.property.span
		if mem_expr.optional {
			if qdot, ok := _find_operator_between(cctx.sf.text, obj_span.end, prop_span.start, "?."); ok {
				_emit_mutant(cctx, .Method_Expr, prop_span, swapped, false, .Method_Property, qdot.end, true, false)
			}
		} else {
			if dot, ok := _find_operator_between(cctx.sf.text, obj_span.end, prop_span.start, "."); ok {
				_emit_mutant(cctx, .Method_Expr, prop_span, swapped, false, .Method_Property, dot.start, false, false)
			}
		}
	}

	if method_expr_is_receiver_passthrough(prop_name) {
		// P0-5: Reject `super.<method>(...)` because standalone `(super)` is a SyntaxError!
		if _, is_super := mem_expr.object.(^ast.Super_Expr); !is_super {
			obj_span := ast.expr_span(mem_expr.object)
			if obj_src, ok := sp.slice(obj_span, cctx.sf.text); ok && len(obj_src) > 0 {
				if chain, in_chain := _enclosing_chain_spine(wctx, rawptr(n)); in_chain {
					if !_is_inside_delete_operand(wctx, rawptr(chain)) && sp.length(chain.span) <= MAX_EXPR_MUTANT_BYTES {
						preserve_opt := mem_expr.optional || n.optional
						if repl, rok := _replace_chain_call_passthrough_arena(
							cctx.out_arena,
							cctx.sf.text,
							chain.span,
							n.span,
							obj_src,
							preserve_opt,
						); rok {
							needs_semi := _expr_needs_stmt_semi(wctx, chain.span)
							_emit_mutant(cctx, .Method_Expr, chain.span, repl, false, .Expr, 0, false, needs_semi)
						}
					}
				} else if sp.length(n.span) <= MAX_EXPR_MUTANT_BYTES {
					if repl, err := arena.alloc_string(cctx.out_arena, obj_src); err == nil {
						needs_semi := _expr_needs_stmt_semi(wctx, n.span)
						_emit_mutant(cctx, .Method_Expr, n.span, repl, false, .Expr, 0, false, needs_semi)
					}
				}
			}
		}
	} else if prop_name == "charAt" {
		if chain, in_chain := _enclosing_chain_spine(wctx, rawptr(n)); in_chain {
			if !_is_inside_delete_operand(wctx, rawptr(chain)) && sp.length(chain.span) <= MAX_EXPR_MUTANT_BYTES {
				if repl, rok := _replace_subspan_arena(cctx.out_arena, cctx.sf.text, chain.span, n.span, `""`); rok {
					needs_semi := _expr_needs_stmt_semi(wctx, chain.span)
					_emit_mutant(cctx, .Method_Expr, chain.span, repl, false, .Expr, 0, false, needs_semi)
				}
			}
		} else {
			needs_semi := _expr_needs_stmt_semi(wctx, n.span)
			_emit_mutant(cctx, .Method_Expr, n.span, `""`, false, .Expr, 0, false, needs_semi)
		}
	}

	return .Continue
}

// =============================================================================
// Guards & Context Predicates
// =============================================================================

@(private = "file", require_results)
_is_astro_protected_declarator :: proc "contextless" (wctx: ^ast.Walk_Ctx, d: ^ast.Variable_Declarator) -> bool {
	if d == nil {
		return false
	}
	bi, is_ident := d.binding.(^ast.Binding_Ident)
	if !is_ident || !is_astro_protected_export(bi.name) {
		return false
	}
	// Parent is `Variable_Declaration`, grandparent is `Export_Declaration`.
	gp, has_gp := ast.walk_ctx_ancestor(wctx, 1)
	if !has_gp {
		return false
	}
	_, is_export := gp.(^ast.Export_Declaration)
	return is_export
}

@(private = "file", require_results)
_expr_is_bool_literal :: proc "contextless" (e: ast.Expr) -> (is_bool: bool, val: bool) {
	cur := e
	for {
		#partial switch x in cur {
		case ^ast.Paren_Expr:
			cur = x.expression
		case ^ast.Boolean_Literal:
			return true, x.value
		case:
			return false, false
		}
	}
}

@(private = "file", require_results)
_is_direct_loop_condition :: proc "contextless" (wctx: ^ast.Walk_Ctx, node_ptr: rawptr) -> bool {
	// Walk upward past any Paren_Expr wrappers.
	child_ptr := node_ptr
	for lvl := 0; ; lvl += 1 {
		anc, ok := ast.walk_ctx_ancestor(wctx, lvl)
		if !ok {
			return false
		}
		#partial switch a in anc {
		case ^ast.Paren_Expr:
			child_ptr = rawptr(a)
			continue
		case ^ast.While_Stmt:
			return ast.expr_rawptr(a.test) == child_ptr
		case ^ast.Do_While_Stmt:
			return ast.expr_rawptr(a.test) == child_ptr
		case ^ast.For_Stmt:
			return ast.expr_rawptr(a.test) == child_ptr
		case:
			return false
		}
	}
}

@(private = "file", require_results)
_enclosing_chain_spine :: proc "contextless" (wctx: ^ast.Walk_Ctx, node_ptr: rawptr) -> (^ast.Chain_Expr, bool) {
	cur_ptr := node_ptr
	for lvl := 0; ; lvl += 1 {
		anc, ok := ast.walk_ctx_ancestor(wctx, lvl)
		if !ok {
			return nil, false
		}
		#partial switch a in anc {
		case ^ast.Chain_Expr:
			return a, true
		case ^ast.Static_Member_Expr:
			if ast.expr_rawptr(a.object) != cur_ptr {
				return nil, false
			}
			cur_ptr = rawptr(a)
		case ^ast.Computed_Member_Expr:
			if ast.expr_rawptr(a.object) != cur_ptr {
				return nil, false
			}
			cur_ptr = rawptr(a)
		case ^ast.Private_Field_Expr:
			if ast.expr_rawptr(a.object) != cur_ptr {
				return nil, false
			}
			cur_ptr = rawptr(a)
		case ^ast.Call_Expr:
			if ast.expr_rawptr(a.callee) != cur_ptr {
				return nil, false
			}
			cur_ptr = rawptr(a)
		case ^ast.Ts_Non_Null_Expr:
			if ast.expr_rawptr(a.expression) != cur_ptr {
				return nil, false
			}
			cur_ptr = rawptr(a)
		case:
			return nil, false
		}
	}
}

@(private = "file", require_results)
_expr_is_undefined :: proc "contextless" (e: ast.Expr) -> bool {
	cur := e
	for {
		#partial switch x in cur {
		case ^ast.Paren_Expr:
			cur = x.expression
		case ^ast.Ident_Ref:
			return x.name == "undefined"
		case ^ast.Unary_Expr:
			if x.op == .Void {
				arg := x.argument
				for {
					if p, is_p := arg.(^ast.Paren_Expr); is_p {
						arg = p.expression
						continue
					}
					break
				}
				if num, is_num := arg.(^ast.Numeric_Literal); is_num && num.value == 0 {
					return true
				}
			}
			return false
		case:
			return false
		}
	}
}

@(private = "file")
_Loop_Test_Info :: struct {
	in_loop_test: bool,
	negated:      bool,
}

// Walks upward through ALL enclosing expression ancestors (stopping at function/class/statement
// boundaries) to determine whether `node_ptr` lies inside a `while`/`do-while`/`for` `.test`
// expression, tracking `Unary_Expr(.Logical_Not)` negation parity along the path.
@(private = "file", require_results)
_loop_test_info :: proc "contextless" (wctx: ^ast.Walk_Ctx, node_ptr: rawptr) -> _Loop_Test_Info {
	child_ptr := node_ptr
	negated := false
	for lvl := 0; ; lvl += 1 {
		anc, ok := ast.walk_ctx_ancestor(wctx, lvl)
		if !ok {
			return {}
		}
		#partial switch a in anc {
		case ^ast.While_Stmt:
			if ast.expr_rawptr(a.test) == child_ptr {
				return _Loop_Test_Info{in_loop_test = true, negated = negated}
			}
			return {}
		case ^ast.Do_While_Stmt:
			if ast.expr_rawptr(a.test) == child_ptr {
				return _Loop_Test_Info{in_loop_test = true, negated = negated}
			}
			return {}
		case ^ast.For_Stmt:
			if ast.expr_rawptr(a.test) == child_ptr {
				return _Loop_Test_Info{in_loop_test = true, negated = negated}
			}
			return {}
		case ^ast.Unary_Expr:
			if a.op == .Logical_Not {
				negated = !negated
			}
			child_ptr = rawptr(a)
			continue
		case ^ast.Arrow_Function_Expr, ^ast.Function_Node, ^ast.Class_Node:
			return {}
		}

		k := u8(ast.node_kind(anc))
		is_expr_anc := (k >= u8(ast.Ast_Kind.This_Expr) && k <= u8(ast.Ast_Kind.Assign_Target_Property_Property)) ||
			(k >= u8(ast.Ast_Kind.Ts_As_Expr) && k <= u8(ast.Ast_Kind.Ts_Instantiation_Expr)) ||
			(k >= u8(ast.Ast_Kind.Jsx_Element) && k <= u8(ast.Ast_Kind.Jsx_Spread_Child)) ||
			k == u8(ast.Ast_Kind.Host_Expr)
		if !is_expr_anc {
			return {}
		}
		child_ptr = ast.node_rawptr(anc)
	}
}

@(private = "file", require_results)
_stmt_is_lexical_decl :: proc "contextless" (s: ast.Stmt) -> bool {
	cur := s
	for {
		#partial switch st in cur {
		case ^ast.Variable_Declaration:
			return st.kind != .Var
		case ^ast.Class_Node, ^ast.Function_Node, ^ast.Ts_Enum_Declaration, ^ast.Ts_Module_Declaration:
			return true
		case ^ast.Labeled_Stmt:
			cur = st.body
			continue
		case:
			return false
		}
	}
}

@(private = "file", require_results)
_switch_consequent_has_lexical_decl :: proc "contextless" (stmts: []ast.Stmt) -> bool {
	for s in stmts {
		if _stmt_is_lexical_decl(s) {
			return true
		}
	}
	return false
}

// Returns true iff `sc` is the final case in its enclosing `Switch_Stmt`, or every subsequent
// case in that `Switch_Stmt` has an empty (or type-only) consequent.
@(private = "file", require_results)
_is_trailing_switch_case :: proc "contextless" (wctx: ^ast.Walk_Ctx, sc: ^ast.Switch_Case) -> bool {
	parent, has_parent := ast.walk_ctx_parent(wctx)
	if !has_parent {
		return false
	}
	sw, is_sw := parent.(^ast.Switch_Stmt)
	if !is_sw || len(sw.cases) == 0 {
		return false
	}
	idx := -1
	for c, i in sw.cases {
		if c == sc {
			idx = i
			break
		}
	}
	if idx < 0 {
		return false
	}
	for j := idx + 1; j < len(sw.cases); j += 1 {
		next := sw.cases[j]
		if next != nil && len(next.consequent) > 0 && !_stmts_are_type_only(next.consequent) {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_is_guarded_paren_string_context :: proc "contextless" (wctx: ^ast.Walk_Ctx, node_ptr: rawptr) -> bool {
	child_ptr := node_ptr
	for lvl := 0; ; lvl += 1 {
		anc, ok := ast.walk_ctx_ancestor(wctx, lvl)
		if !ok {
			return false
		}
		#partial switch a in anc {
		case ^ast.Paren_Expr:
			child_ptr = rawptr(a)
			continue
		case ^ast.Binary_Expr:
			if !syntax.binary_op_is_equality(a.op) {
				return false
			}
			if ast.expr_rawptr(a.left) == child_ptr && _expr_is_typeof(a.right) {
				return true
			}
			if ast.expr_rawptr(a.right) == child_ptr && _expr_is_typeof(a.left) {
				return true
			}
			return false
		case ^ast.Call_Expr:
			if id, is_id := a.callee.(^ast.Ident_Ref); is_id && id.name == "require" {
				return true
			}
			return false
		case ^ast.Import_Expr:
			return true
		case:
			return false
		}
	}
}

@(private = "file", require_results)
_should_skip_template_literal :: proc "contextless" (wctx: ^ast.Walk_Ctx, n: ^ast.Template_Literal) -> bool {
	parent, has_parent := ast.walk_ctx_parent(wctx)
	if !has_parent {
		return false
	}
	n_ptr := rawptr(n)
	#partial switch p in parent {
	case ^ast.Tagged_Template_Expr,
	     ^ast.Directive,
	     ^ast.Import_Expr:
		return true

	case ^ast.Call_Expr:
		if id, is_id := p.callee.(^ast.Ident_Ref); is_id && id.name == "require" {
			return true
		}

	case ^ast.Binary_Expr:
		if syntax.binary_op_is_equality(p.op) {
			if ast.expr_rawptr(p.left) == n_ptr && _expr_is_typeof(p.right) {
				return true
			}
			if ast.expr_rawptr(p.right) == n_ptr && _expr_is_typeof(p.left) {
				return true
			}
		}

	case ^ast.Paren_Expr:
		return _is_guarded_paren_string_context(wctx, n_ptr)
	}
	return false
}

@(private = "file", require_results)
_expr_is_typeof :: proc "contextless" (e: ast.Expr) -> bool {
	cur := e
	for {
		#partial switch x in cur {
		case ^ast.Paren_Expr:
			cur = x.expression
		case ^ast.Unary_Expr:
			return x.op == .Typeof
		case:
			return false
		}
	}
}

@(private = "file", require_results)
_should_skip_string_literal :: proc(cctx: ^_Collect_Ctx, wctx: ^ast.Walk_Ctx, n: ^ast.String_Literal) -> bool {
	parent, has_parent := ast.walk_ctx_parent(wctx)
	if !has_parent {
		return false
	}

	n_ptr := rawptr(n)

	#partial switch p in parent {
	case ^ast.Directive,
	     ^ast.Import_Declaration,
	     ^ast.Import_Specifier,
	     ^ast.Import_Attribute,
	     ^ast.Export_From_Declaration,
	     ^ast.Export_All_Declaration,
	     ^ast.Export_Specifier,
	     ^ast.Import_Expr,
	     ^ast.Ts_External_Module_Reference,
	     ^ast.Ts_Module_Declaration:
		return true

	case ^ast.Object_Property:
		if lit, is_lit := p.key.(^ast.String_Literal); is_lit && rawptr(lit) == n_ptr {
			return true
		}

	case ^ast.Object_Method_Property:
		if lit, is_lit := p.key.(^ast.String_Literal); is_lit && rawptr(lit) == n_ptr {
			return true
		}

	case ^ast.Property_Definition:
		if lit, is_lit := p.key.(^ast.String_Literal); is_lit && rawptr(lit) == n_ptr {
			return true
		}

	case ^ast.Method_Definition:
		if lit, is_lit := p.key.(^ast.String_Literal); is_lit && rawptr(lit) == n_ptr {
			return true
		}

	case ^ast.Accessor_Property:
		if lit, is_lit := p.key.(^ast.String_Literal); is_lit && rawptr(lit) == n_ptr {
			return true
		}

	case ^ast.Binding_Property:
		if lit, is_lit := p.key.(^ast.String_Literal); is_lit && rawptr(lit) == n_ptr {
			return true
		}

	case ^ast.Assign_Target_Property_Property:
		if lit, is_lit := p.name.(^ast.String_Literal); is_lit && rawptr(lit) == n_ptr {
			return true
		}

	case ^ast.Ts_Enum_Member:
		if name_lit, is_lit := p.name.(^ast.String_Literal); is_lit && rawptr(name_lit) == n_ptr {
			return true
		}

	case ^ast.Call_Expr:
		if id, is_id := p.callee.(^ast.Ident_Ref); is_id && id.name == "require" {
			return true
		}

	case ^ast.Expr_Stmt:
		// Guard directive prologues even if parsed as Expr_Stmt.
		if raw_s, ok := sp.slice(n.span, cctx.sf.text); ok && len(raw_s) >= 2 {
			inner := raw_s[1:len(raw_s) - 1]
			if is_protected_directive_string(inner) {
				return true
			}
		}

	case ^ast.Binary_Expr:
		if syntax.binary_op_is_equality(p.op) {
			if ast.expr_rawptr(p.left) == n_ptr && _expr_is_typeof(p.right) {
				return true
			}
			if ast.expr_rawptr(p.right) == n_ptr && _expr_is_typeof(p.left) {
				return true
			}
		}

	case ^ast.Paren_Expr:
		// Handle nested parens such as `typeof x === (("string"))` or `require((("./x")))`.
		return _is_guarded_paren_string_context(wctx, n_ptr)
	}

	return false
}

@(private = "file", require_results)
_is_protected_constructor_body :: proc(wctx: ^ast.Walk_Ctx, fb: ^ast.Function_Body, alloc: mem.Allocator) -> bool {
	// Function_Body -> parent: Function_Node -> grandparent: Method_Definition (kind == .Constructor).
	fn_node, has_fn := ast.walk_ctx_parent(wctx)
	if !has_fn {
		return false
	}
	if _, is_fn := fn_node.(^ast.Function_Node); !is_fn {
		return false
	}
	gp, has_gp := ast.walk_ctx_ancestor(wctx, 1)
	if !has_gp {
		return false
	}
	meth, is_meth := gp.(^ast.Method_Definition)
	if !is_meth || meth.kind != .Constructor {
		return false
	}

	// If enclosing class has `extends` (`super_class != nil`), clearing constructor body always throws.
	if cls_node, has_cls := ast.walk_ctx_ancestor(wctx, 3); has_cls {
		if cls, is_cls := cls_node.(^ast.Class_Node); is_cls && cls.super_class != nil {
			return true
		}
	}

	// Also explicitly scan body for any `super(...)` / `Super_Expr` occurrence.
	return _function_body_contains_super(fb, alloc)
}

@(private = "file", require_results)
_function_body_contains_super :: proc(fb: ^ast.Function_Body, alloc: mem.Allocator) -> bool {
	if fb == nil {
		return false
	}
	found := false
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, alloc, &found)
	defer ast.walk_ctx_destroy(&wctx)

	v := ast.Visitor{
		enter_node = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			f := (^bool)(ctx.user_data)
			if ast.node_kind(node) == .Super_Expr {
				f^ = true
				return .Stop
			}
			// Do not cross into nested classes/functions that aren't arrow functions.
			#partial switch _ in node {
			case ^ast.Function_Node, ^ast.Class_Node:
				return .Skip_Children
			}
			return .Continue
		},
	}
	for stmt in fb.statements {
		ast.walk_stmt(stmt, &v, &wctx)
		if found {
			return true
		}
	}
	return false
}

// Returns true iff wrapping `span` in `(...)` sits at byte 0 of an `Expr_Stmt` inside a
// statement list (`Program`, `Block_Stmt`, `Function_Body`, `Switch_Case`, `Static_Block`)
// where omitting a leading `;` could merge with the preceding statement via ASI.
@(private = "file", require_results)
_expr_needs_stmt_semi :: proc "contextless" (wctx: ^ast.Walk_Ctx, span: sp.Span) -> bool {
	depth := ast.walk_ctx_depth(wctx)
	for lvl := 0; lvl < depth; lvl += 1 {
		anc, ok := ast.walk_ctx_ancestor(wctx, lvl)
		if !ok {
			return false
		}
		if ast.node_span(anc).start != span.start {
			return false
		}
		if _, is_es := anc.(^ast.Expr_Stmt); is_es {
			stmt_parent, has_sp := ast.walk_ctx_ancestor(wctx, lvl + 1)
			if !has_sp {
				return true
			}
			#partial switch _ in stmt_parent {
			case ^ast.Program, ^ast.Block_Stmt, ^ast.Function_Body, ^ast.Switch_Case, ^ast.Static_Block:
				return true
			}
			return false
		}
	}
	return false
}

// =============================================================================
// Mutant Emission, Inline Suppression & Deterministic XXH3_64 Hashing
// =============================================================================

@(private = "file")
_emit_mutant :: proc(
	cctx: ^_Collect_Ctx,
	fam: Mutator_Family,
	span: sp.Span,
	replacement: string,
	is_statement: bool,
	schemata_kind: Schemata_Kind,
	schemata_aux_offset: u32,
	is_optional_method: bool,
	needs_stmt_semi: bool,
) {
	if !sp.is_valid(span) || sp.is_empty(span) {
		return
	}
	orig_slice, ok := sp.slice(span, cctx.sf.text)
	if !ok || orig_slice == replacement {
		return
	}

	orig_a, oerr := arena.alloc_string(cctx.out_arena, orig_slice)
	if oerr != nil {
		return
	}
	repl_a := replacement
	// Ensure replacement lives in `out_arena` (static literals or already arena-backed strings are safe,
	// cloning small literals into out_arena keeps uniform ownership).
	if r_clone, rerr := arena.alloc_string(cctx.out_arena, replacement); rerr == nil {
		repl_a = r_clone
	}

	start_lc := source.offset_to_line_col(cctx.sf, span.start)
	end_lc := source.offset_to_line_col(cctx.sf, span.end)
	line1 := start_lc.line + 1
	col1 := start_lc.col_utf8 + 1
	end_line1 := end_lc.line + 1
	end_col1 := end_lc.col_utf8 + 1

	status: Mutant_Status = .Pending
	if _line_is_suppressed(line1, cctx.suppress_ranges) {
		status = .Ignored
	}

	id := cctx.next_id^
	cctx.next_id^ = id + 1

	_, _ = append(cctx.out, Mutant{
		id                  = id,
		file_rel            = cctx.file_rel,
		file_abs            = cctx.file_abs,
		mutator             = mutator_family_name(fam),
		span                = span,
		line                = line1,
		col                 = col1,
		end_line            = end_line1,
		end_col             = end_col1,
		original            = orig_a,
		replacement         = repl_a,
		is_statement        = is_statement,
		schemata_kind       = schemata_kind,
		schemata_aux_offset = schemata_aux_offset,
		is_optional_method  = is_optional_method,
		needs_stmt_semi     = needs_stmt_semi,
		status              = status,
	})
}

@(private = "file", require_results)
_extract_suppression_ranges :: proc(
	sf: ^source.Source_File,
	comments: []ast.Comment,
	alloc: mem.Allocator,
) -> [dynamic]_Suppress_Range {
	ranges := make([dynamic]_Suppress_Range, 0, 4, alloc)
	if len(comments) == 0 {
		return ranges
	}

	in_disable := false
	disable_start_line: u32 = 0

	for c in comments {
		txt, ok := sp.slice(c.content_span, sf.text)
		if !ok {
			continue
		}
		trimmed := strings.trim_space(txt)
		if len(trimmed) == 0 {
			continue
		}

		// Check `-next-line` BEFORE bare `-disable` to avoid prefix collision!
		if _directive_matches(trimmed, "mimir-mutate-disable-next-line") {
			end_lc := source.offset_to_line_col(sf, c.span.end)
			target_line := end_lc.line + 2 // 1-based next line
			_, _ = append(&ranges, _Suppress_Range{
				start_line = target_line,
				end_line   = target_line,
			})
		} else if _directive_matches(trimmed, "mimir-mutate-disable") {
			if !in_disable {
				start_lc := source.offset_to_line_col(sf, c.span.start)
				disable_start_line = start_lc.line + 1
				in_disable = true
			}
		} else if _directive_matches(trimmed, "mimir-mutate-enable") {
			if in_disable {
				end_lc := source.offset_to_line_col(sf, c.span.end)
				_, _ = append(&ranges, _Suppress_Range{
					start_line = disable_start_line,
					end_line   = end_lc.line + 1,
				})
				in_disable = false
			}
		}
	}

	if in_disable {
		_, _ = append(&ranges, _Suppress_Range{
			start_line = disable_start_line,
			end_line   = max(u32),
		})
	}
	return ranges
}

@(private = "file", require_results)
_directive_matches :: proc "contextless" (trimmed: string, keyword: string) -> bool {
	if len(trimmed) < len(keyword) {
		return false
	}
	if trimmed[:len(keyword)] != keyword {
		return false
	}
	if len(trimmed) == len(keyword) {
		return true
	}
	next := trimmed[len(keyword)]
	return next == ' ' || next == '\t' || next == ':' || next == '-' || next == '\r' || next == '\n'
}

@(private = "file", require_results)
_line_is_suppressed :: proc "contextless" (line1: u32, ranges: []_Suppress_Range) -> bool {
	for r in ranges {
		if line1 >= r.start_line && line1 <= r.end_line {
			return true
		}
	}
	return false
}

@(private = "file")
_assign_mutant_hashes :: proc(mutants: []Mutant, sf: ^source.Source_File, alloc: mem.Allocator) {
	if len(mutants) == 0 {
		return
	}
	// Track ordinal per `(line, mutator, original, replacement)` key within this file.
	ordinals := make(map[u64]u32, max(16, len(mutants) * 2), alloc)
	defer delete(ordinals)

	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, 256, alloc)
	defer strings.builder_destroy(&b)

	line_buf: strings.Builder
	strings.builder_init_len_cap(&line_buf, 0, 128, alloc)
	defer strings.builder_destroy(&line_buf)

	for &m in mutants {
		// Compute disambiguation key for ordinal_in_line.
		strings.builder_reset(&b)
		fmt.sbprintf(&b, "%d\x00%s\x00%s\x00%s", m.line, m.mutator, m.original, m.replacement)
		ord_key := xxhash.XXH3_64(transmute([]u8)strings.to_string(b))
		ord := ordinals[ord_key]
		ordinals[ord_key] = ord + 1

		// Extract and normalize line context.
		strings.builder_reset(&line_buf)
		_write_normalized_line_context(&line_buf, sf, m.span.start)
		norm_line := strings.to_string(line_buf)

		strings.builder_reset(&b)
		_ = strings.write_string(&b, m.file_rel)
		_ = strings.write_byte(&b, 0)
		_ = strings.write_string(&b, m.mutator)
		_ = strings.write_byte(&b, 0)
		_ = strings.write_string(&b, m.original)
		_ = strings.write_byte(&b, 0)
		_ = strings.write_string(&b, m.replacement)
		_ = strings.write_byte(&b, 0)
		_ = strings.write_string(&b, norm_line)
		_ = strings.write_byte(&b, 0)
		fmt.sbprintf(&b, "%d", ord)

		m.hash = xxhash.XXH3_64(transmute([]u8)strings.to_string(b))
	}
}

@(private = "file")
_write_normalized_line_context :: proc(b: ^strings.Builder, sf: ^source.Source_File, offset: u32) {
	if sf == nil || len(sf.text) == 0 {
		return
	}
	n := len(sf.text)
	pos := min(int(offset), n)
	start := pos
	for start > 0 && sf.text[start - 1] != '\n' && sf.text[start - 1] != '\r' {
		start -= 1
	}
	end := pos
	for end < n && sf.text[end] != '\n' && sf.text[end] != '\r' {
		end += 1
	}
	raw_line := strings.trim_space(sf.text[start:end])
	in_ws := false
	for i in 0 ..< len(raw_line) {
		ch := raw_line[i]
		if ch == ' ' || ch == '\t' {
			if !in_ws {
				_ = strings.write_byte(b, ' ')
				in_ws = true
			}
		} else {
			_ = strings.write_byte(b, ch)
			in_ws = false
		}
	}
}

// =============================================================================
// Low-Level Source / Operator / Path Utilities
// =============================================================================

// Finds the exact byte span of `op_str` within `text[start:end]`, skipping ASCII
// whitespace, `// ...` line comments, and `/* ... */` block comments.
@(private = "file", require_results)
_find_operator_between :: proc "contextless" (
	text: string,
	start: u32,
	end: u32,
	op_str: string,
) -> (
	op_span: sp.Span,
	ok: bool,
) {
	if len(op_str) == 0 || start >= end || int(end) > len(text) {
		return sp.SPAN_NONE, false
	}
	i := int(start)
	limit := int(end)
	op_len := len(op_str)

	for i < limit {
		ch := text[i]
		if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' {
			i += 1
			continue
		}
		if ch == '/' && i + 1 < limit {
			next := text[i + 1]
			if next == '/' {
				i += 2
				for i < limit && text[i] != '\n' && text[i] != '\r' {
					i += 1
				}
				continue
			}
			if next == '*' {
				i += 2
				for i + 1 < limit && !(text[i] == '*' && text[i + 1] == '/') {
					i += 1
				}
				if i + 1 < limit {
					i += 2
				}
				continue
			}
		}
		if i + op_len <= limit && text[i:i + op_len] == op_str {
			// Guard against matching `+` inside `++`/`+=`, `&` inside `&&`/`&=`, `>>` inside `>>>`/`>>=`, etc.
			after := text[i + op_len] if i + op_len < limit else 0
			if op_len == 1 {
				if (ch == '+' && (after == '+' || after == '=')) ||
				   (ch == '-' && (after == '-' || after == '=')) ||
				   (ch == '*' && (after == '*' || after == '=')) ||
				   (ch == '/' && after == '=') ||
				   (ch == '%' && after == '=') ||
				   (ch == '^' && after == '=') ||
				   (ch == '&' && (after == '&' || after == '=')) ||
				   (ch == '|' && (after == '|' || after == '=')) ||
				   (ch == '<' && (after == '=' || after == '<')) ||
				   (ch == '>' && (after == '=' || after == '>')) {
					i += 1
					continue
				}
			} else if op_len == 2 {
				if (op_str == "<<" && after == '=') ||
				   (op_str == ">>" && (after == '>' || after == '=')) {
					i += 1
					continue
				}
			}
			return sp.from_bounds(u32(i), u32(i + op_len)), true
		}
		i += 1
	}
	return sp.SPAN_NONE, false
}

@(private = "file", require_results)
_first_non_trivia_offset :: proc "contextless" (text: string, start: u32, end: u32) -> (u32, bool) {
	if start >= end || int(end) > len(text) {
		return 0, false
	}
	i := int(start)
	limit := int(end)
	for i < limit {
		ch := text[i]
		if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' {
			i += 1
			continue
		}
		if ch == '/' && i + 1 < limit {
			next := text[i + 1]
			if next == '/' {
				i += 2
				for i < limit && text[i] != '\n' && text[i] != '\r' {
					i += 1
				}
				continue
			}
			if next == '*' {
				i += 2
				for i + 1 < limit && !(text[i] == '*' && text[i + 1] == '/') {
					i += 1
				}
				if i + 1 < limit {
					i += 2
				}
				continue
			}
		}
		return u32(i), true
	}
	return 0, false
}

// Replaces `call_span` inside `chain_span` with `obj_src`, preserving optional short-circuiting
// when removing an optional method call (`opt?.arr?.filter(fn).length` -> `opt?.arr?.length`,
// `1?.trim().length` -> `1?.length`, `arr?.filter(fn)[0]` -> `arr?.[0]`).
@(private = "file", require_results)
_replace_chain_call_passthrough_arena :: proc(
	a: ^arena.Arena,
	text: string,
	chain_span: sp.Span,
	call_span: sp.Span,
	obj_src: string,
	preserve_optional: bool,
) -> (
	string,
	bool,
) {
	if !sp.contains(chain_span, call_span) || int(chain_span.end) > len(text) {
		return "", false
	}
	if !preserve_optional || call_span.end >= chain_span.end {
		return _replace_subspan_arena(a, text, chain_span, call_span, obj_src)
	}
	pos, has_pos := _first_non_trivia_offset(text, call_span.end, chain_span.end)
	if !has_pos {
		return _replace_subspan_arena(a, text, chain_span, call_span, obj_src)
	}
	ins := ""
	switch text[pos] {
	case '.':
		ins = "?"
	case '[', '(':
		ins = "?."
	}
	if len(ins) == 0 {
		return _replace_subspan_arena(a, text, chain_span, call_span, obj_src)
	}
	p0 := text[chain_span.start:call_span.start]
	mid := text[call_span.end:pos]
	tail := text[pos:chain_span.end]
	buf, err := arena.alloc_slice(a, u8, len(p0) + len(obj_src) + len(mid) + len(ins) + len(tail))
	if err != nil {
		return "", false
	}
	off := 0
	copy(buf[off:], p0)
	off += len(p0)
	copy(buf[off:], obj_src)
	off += len(obj_src)
	copy(buf[off:], mid)
	off += len(mid)
	copy(buf[off:], ins)
	off += len(ins)
	copy(buf[off:], tail)
	return string(buf), true
}

@(private = "file", require_results)
_replace_subspan_arena :: proc(
	a: ^arena.Arena,
	text: string,
	outer: sp.Span,
	inner: sp.Span,
	repl: string,
) -> (
	string,
	bool,
) {
	if !sp.contains(outer, inner) || int(outer.end) > len(text) {
		return "", false
	}
	prefix := text[outer.start:inner.start]
	suffix := text[inner.end:outer.end]
	total := len(prefix) + len(repl) + len(suffix)
	buf, err := arena.alloc_slice(a, u8, total)
	if err != nil {
		return "", false
	}
	copy(buf[:len(prefix)], prefix)
	off := len(prefix)
	copy(buf[off:off + len(repl)], repl)
	off += len(repl)
	copy(buf[off:], suffix)
	return string(buf), true
}

@(private = "file", require_results)
_span_is_braced_block :: proc "contextless" (text: string, span: sp.Span) -> bool {
	if !sp.is_valid(span) || sp.length(span) < 2 || int(span.end) > len(text) {
		return false
	}
	return text[span.start] == '{' && text[span.end - 1] == '}'
}

@(private = "package", require_results)
_descriptor_for_kind :: proc "contextless" (kind: workspace.File_Kind) -> source.Source_Descriptor {
	#partial switch kind {
	case .JS:
		return source.descriptor_js(.Unambiguous)
	case .MJS:
		return source.descriptor_js(.Module)
	case .CJS:
		return source.descriptor_js(.CommonJS)
	case .JSX:
		return source.descriptor_jsx(.Unambiguous)
	case .TS:
		return source.descriptor_ts(.Unambiguous)
	case .MTS:
		return source.descriptor_ts(.Module)
	case .CTS:
		return source.descriptor_ts(.CommonJS)
	case .TSX:
		return source.Source_Descriptor{
			language    = .TypeScript,
			module_kind = .Unambiguous,
			host        = .JSX,
			extension   = .TSX,
			features    = {.TypeScript, .JSX},
		}
	case .Svelte:
		return source.Source_Descriptor{
			language    = .JavaScript,
			module_kind = .Module,
			host        = .Svelte,
			extension   = .Svelte,
			features    = {.Embedded_Script, .Svelte_Runes},
		}
	case .Astro:
		return source.Source_Descriptor{
			language    = .TypeScript,
			module_kind = .Module,
			host        = .Astro,
			extension   = .Astro,
			features    = {.TypeScript, .Embedded_Script},
		}
	}
	return source.descriptor_ts(.Unambiguous)
}

@(private = "package", require_results)
_strip_trailing_slashes :: proc "contextless" (p: string) -> string {
	end := len(p)
	for end > 1 && (p[end - 1] == '/' || p[end - 1] == '\\') {
		end -= 1
	}
	return p[:end]
}

@(private = "package", require_results)
_join_path_alloc :: proc(a, b: string, alloc: mem.Allocator) -> (string, bool) {
	if len(a) == 0 {
		out, err := strings.clone(b, alloc)
		return out, err == .None
	}
	if len(b) == 0 {
		out, err := strings.clone(a, alloc)
		return out, err == .None
	}
	a_slash := a[len(a) - 1] == '/'
	b_slash := b[0] == '/'
	b_part := b[1:] if b_slash else b
	need_sep := !a_slash
	total := len(a) + len(b_part) + (1 if need_sep else 0)
	buf, err := make([]u8, total, alloc)
	if err != .None {
		return "", false
	}
	copy(buf[:len(a)], a)
	off := len(a)
	if need_sep {
		buf[off] = '/'
		off += 1
	}
	copy(buf[off:], b_part)
	return string(buf), true
}

@(private = "file", require_results)
_resolve_target_path :: proc(norm_root: string, raw: string, alloc: mem.Allocator) -> (string, bool) {
	cand := raw
	owned := false
	if len(raw) > 0 && raw[0] != '/' {
		joined, jok := _join_path_alloc(norm_root, raw, alloc)
		if !jok {
			return "", false
		}
		cand = joined
		owned = true
	}
	defer if owned {
		delete(cand, alloc)
	}
	if abs, aerr := os.get_absolute_path(cand, alloc); aerr == nil && len(abs) > 0 {
		return abs, true
	}
	cleaned, cerr := os.clean_path(cand, alloc)
	return cleaned, cerr == nil
}

@(private = "file", require_results)
_is_op_merge_byte :: proc "contextless" (b: u8) -> bool {
	switch b {
	case '+', '-', '*', '/', '%', '^', '=', '<', '>', '&', '|', '!', '?':
		return true
	}
	return false
}

@(private = "file", require_results)
_build_logical_wrapped_repl :: proc(
	a: ^arena.Arena,
	text: string,
	outer: sp.Span,
	left_span: sp.Span,
	op_span: sp.Span,
	right_span: sp.Span,
	op_repl: string,
	wrap_left: bool,
	wrap_right: bool,
) -> (
	string,
	bool,
) {
	if !sp.contains(outer, left_span) || !sp.contains(outer, op_span) || !sp.contains(outer, right_span) {
		return "", false
	}
	if int(outer.end) > len(text) || left_span.end > op_span.start || op_span.end > right_span.start {
		return "", false
	}
	p0 := text[outer.start:left_span.start]
	pl := text[left_span.start:left_span.end]
	pm1 := text[left_span.end:op_span.start]
	pm2 := text[op_span.end:right_span.start]
	pr := text[right_span.start:right_span.end]
	p1 := text[right_span.end:outer.end]

	total := len(p0) + len(pl) + len(pm1) + len(op_repl) + len(pm2) + len(pr) + len(p1)
	if wrap_left {
		total += 2
	}
	if wrap_right {
		total += 2
	}
	buf, err := arena.alloc_slice(a, u8, total)
	if err != nil {
		return "", false
	}
	off := 0
	copy(buf[off:], p0)
	off += len(p0)
	if wrap_left {
		buf[off] = '('
		off += 1
	}
	copy(buf[off:], pl)
	off += len(pl)
	if wrap_left {
		buf[off] = ')'
		off += 1
	}
	copy(buf[off:], pm1)
	off += len(pm1)
	copy(buf[off:], op_repl)
	off += len(op_repl)
	copy(buf[off:], pm2)
	off += len(pm2)
	if wrap_right {
		buf[off] = '('
		off += 1
	}
	copy(buf[off:], pr)
	off += len(pr)
	if wrap_right {
		buf[off] = ')'
		off += 1
	}
	copy(buf[off:], p1)
	return string(buf), true
}

@(private = "file", require_results)
_is_svelte_inspect_call :: proc "contextless" (call: ^ast.Call_Expr) -> bool {
	if call == nil {
		return false
	}
	return _callee_is_svelte_inspect(call.callee)
}

@(private = "file", require_results)
_callee_is_svelte_inspect :: proc "contextless" (callee: ast.Expr) -> bool {
	#partial switch c in callee {
	case ^ast.Ident_Ref:
		return c.name == "$inspect"
	case ^ast.Static_Member_Expr:
		if obj_id, ok := c.object.(^ast.Ident_Ref); ok {
			return obj_id.name == "$inspect"
		}
		if inner_call, ok := c.object.(^ast.Call_Expr); ok {
			return _is_svelte_inspect_call(inner_call)
		}
	case ^ast.Paren_Expr:
		return _callee_is_svelte_inspect(c.expression)
	}
	return false
}

@(private = "file", require_results)
_is_inside_delete_operand :: proc "contextless" (wctx: ^ast.Walk_Ctx, node_ptr: rawptr) -> bool {
	child_ptr := node_ptr
	for lvl := 0; ; lvl += 1 {
		anc, ok := ast.walk_ctx_ancestor(wctx, lvl)
		if !ok {
			return false
		}
		#partial switch a in anc {
		case ^ast.Paren_Expr:
			child_ptr = rawptr(a)
			continue
		case ^ast.Unary_Expr:
			return a.op == .Delete && ast.expr_rawptr(a.argument) == child_ptr
		case:
			return false
		}
	}
}

@(private = "file", require_results)
_is_direct_conditional_test :: proc "contextless" (wctx: ^ast.Walk_Ctx, node_ptr: rawptr) -> bool {
	child_ptr := node_ptr
	for lvl := 0; ; lvl += 1 {
		anc, ok := ast.walk_ctx_ancestor(wctx, lvl)
		if !ok {
			return false
		}
		#partial switch a in anc {
		case ^ast.Paren_Expr:
			child_ptr = rawptr(a)
			continue
		case ^ast.If_Stmt:
			return ast.expr_rawptr(a.test) == child_ptr
		case ^ast.Conditional_Expr:
			return ast.expr_rawptr(a.test) == child_ptr
		case ^ast.While_Stmt:
			return ast.expr_rawptr(a.test) == child_ptr
		case ^ast.Do_While_Stmt:
			return ast.expr_rawptr(a.test) == child_ptr
		case ^ast.For_Stmt:
			return ast.expr_rawptr(a.test) == child_ptr
		case:
			return false
		}
	}
}

@(private = "file", require_results)
_stmts_are_type_only :: proc "contextless" (stmts: []ast.Stmt) -> bool {
	for s in stmts {
		#partial switch st in s {
		case ^ast.Ts_Type_Alias_Declaration,
		     ^ast.Ts_Interface_Declaration,
		     ^ast.Empty_Stmt:
			continue
		case ^ast.Ts_Module_Declaration:
			if st.declare {
				continue
			}
			return false
		case ^ast.Ts_Enum_Declaration:
			if st.declare {
				continue
			}
			return false
		case ^ast.Function_Node:
			if st.kind == .TS_Declare_Function || st.kind == .TS_Empty_Body_Function || (.Declare in st.flags) {
				continue
			}
			return false
		case ^ast.Class_Node:
			if .Declare in st.flags {
				continue
			}
			return false
		case ^ast.Variable_Declaration:
			if st.declare {
				continue
			}
			return false
		case:
			return false
		}
	}
	return true
}

@(private = "package", require_results)
_normalize_rel_path_alloc :: proc(
	raw: string,
	norm_root: string,
	alloc: mem.Allocator,
	canon_root: string = "",
) -> (string, bool) {
	if len(raw) == 0 {
		return "", true
	}
	buf, err := make([]u8, len(raw), alloc)
	if err != .None {
		return "", false
	}
	w := 0
	prev_slash := false
	for i in 0 ..< len(raw) {
		ch := '/' if raw[i] == '\\' else raw[i]
		if ch == '/' {
			if prev_slash {
				continue
			}
			prev_slash = true
		} else {
			prev_slash = false
		}
		buf[w] = ch
		w += 1
	}
	s := string(buf[:w])
	if len(norm_root) > 0 && len(s) > len(norm_root) && s[:len(norm_root)] == norm_root && s[len(norm_root)] == '/' {
		s = s[len(norm_root) + 1:]
	} else if len(canon_root) > 0 && len(s) > len(canon_root) && s[:len(canon_root)] == canon_root && s[len(canon_root)] == '/' {
		s = s[len(canon_root) + 1:]
	}
	for len(s) >= 2 && s[0] == '.' && s[1] == '/' {
		s = s[2:]
	}
	if raw_data(s) == raw_data(buf) && len(s) == len(buf) {
		return s, true
	}
	out, cerr := strings.clone(s, alloc)
	delete(buf, alloc)
	return out, cerr == .None
}
