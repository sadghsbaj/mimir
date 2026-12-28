#+vet explicit-allocators
package lint_unused

import "core:mem"
import "core:os"
import "core:slice"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import "mimir_check:resolver"
import lint_core "mimir_lint:core"
import workspace "../../workspace"

// Default directories ignored when `analyze_unused` walks a project itself.
@(private = "file", rodata)
DEFAULT_WALK_IGNORES := [?]string{
	"**/node_modules/**",
	"node_modules/**",
	"**/.git/**",
	".git/**",
	"**/dist/**",
	"dist/**",
	"**/build/**",
	"build/**",
	"**/.svelte-kit/**",
	".svelte-kit/**",
	"**/.astro/**",
	".astro/**",
	"**/.next/**",
	".next/**",
	"**/.nuxt/**",
	".nuxt/**",
	"**/coverage/**",
	"coverage/**",
}

// Run whole-project Knip unused-code analysis (all 8 `unused/*` diagnostic classes: X17001..=X17008).
// Accepts an optional reusable P11 `scratch_arena` for temporary parsing/graph state.
// When `out_graph != nil`, also populates `out_graph^` with the resolved `Project_Graph` from the
// same single parse & resolution pass (zero duplicate file parsing for downstream `arch/*` passes).
// Release the returned `Unused_Result` with `unused_result_destroy`.
@(require_results)
analyze_unused :: proc(
	opts: Unused_Options,
	scratch_arena: ^arena.Arena = nil,
	out_graph: ^Project_Graph = nil,
) -> Unused_Result {
	res: Unused_Result
	if len(opts.root_dir) == 0 {
		return res
	}

	// Quick exit if all 8 `unused/*` rules are disabled (still populate `out_graph` if requested).
	if !_any_unused_rule_enabled(opts.rules) {
		if out_graph != nil {
			out_graph^ = build_project_graph(opts, scratch_arena)
		}
		return res
	}

	if a_err := arena.init(&res._arena, {
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
	}); a_err != nil {
		res.oom_hit = true
		return res
	}

	// P11 reusable scratch arena with aliasing guard against `res._arena` and `out_graph._arena`.
	owned_scratch: arena.Arena
	scratch := scratch_arena
	owns_scratch := false
	if scratch == nil || scratch == &res._arena || (out_graph != nil && scratch == &out_graph._arena) {
		if s_err := arena.init(&owned_scratch, {
			mode         = .Growing_VM,
			reserve_size = 4 * mem.Megabyte,
		}); s_err != nil {
			res.oom_hit = true
			return res
		}
		scratch = &owned_scratch
		owns_scratch = true
	}
	defer if owns_scratch {
		arena.destroy(&owned_scratch)
	}

	scratch_tmp := arena.temp_begin(scratch)
	defer arena.temp_end(scratch_tmp)

	scratch_alloc := arena.allocator(scratch)
	out_alloc := arena.allocator(&res._arena)

	// 1. Canonicalize `root_dir` to an absolute `/`-normalized path.
	abs_root_raw, abs_err := os.get_absolute_path(opts.root_dir, scratch_alloc)
	if abs_err != nil || len(abs_root_raw) == 0 {
		return res
	}
	root_dir := resolver.normalize_path(&res._arena, abs_root_raw)
	for len(root_dir) > 1 && root_dir[len(root_dir) - 1] == '/' {
		root_dir = root_dir[:len(root_dir) - 1]
	}

	// 2. Discover project files (either caller-supplied `opts.files` or via `mimir_workspace.walk_workspace`).
	col := _collect_project_files(&res._arena, scratch, root_dir, opts)

	// 3. Discover root & monorepo/polyglot workspace packages (`package.json`, `pnpm-workspace.yaml`, `tsconfig.json`).
	pkgs, ws_ok := discover_workspaces(&res._arena, scratch, root_dir, col.all_rel_paths[:], col.source_files[:])
	if !ws_ok || len(pkgs) == 0 {
		res.oom_hit = true
		return res
	}
	res.workspaces_found = u32(len(pkgs))

	// 3b. When `[workspace].include` narrows discovery (e.g. `["apps/desktop/frontend/src/**"]`),
	// probe depth-1 config entry files (`vite.config.*`, `vitest.config.*`, `tailwind.config.*`, etc.)
	// in `root_dir` AND every discovered child `pkg.dir` (skipping nested `mimir.toml` dirs).
	if !col.from_explicit && len(col.includes) > 0 {
		if _collect_workspace_config_files(
			&res._arena,
			scratch,
			root_dir,
			pkgs,
			col.ignores,
			opts.respect_gitignore,
			&col.seen_abs,
			&col.all_rel_paths,
			&col.source_files,
		) && len(col.source_files) > 1 {
			slice.sort_by(col.source_files[:], proc(a, b: File_Module_Info) -> bool {
				return a.abs_path < b.abs_path
			})
		}
	}

	source_files := col.source_files[:]

	// 4. Assign each source file to its deepest enclosing Workspace_Pkg and index by absolute path.
	file_index_by_abs := make(map[string]int, len(source_files) * 2 + 8, scratch_alloc)
	for &f, fi in source_files {
		pi := _find_owning_workspace(pkgs, f.abs_path)
		f.pkg_idx = pi
		f.pkg_rel_path = _compute_pkg_rel_path(pkgs[pi].dir, f.abs_path)
		file_index_by_abs[f.abs_path] = fi

		// Update implicit framework file presence flags on owning workspace from actual files on disk.
		#partial switch f.kind {
		case .Svelte:
			pkgs[pi].has_svelte_files = true
		case .Astro:
			pkgs[pi].has_astro_files = true
		case .JSX:
			pkgs[pi].has_jsx_files = true
		case .TS, .MTS, .CTS:
			pkgs[pi].has_ts_files = true
		case .TSX:
			pkgs[pi].has_ts_files = true
			pkgs[pi].has_jsx_files = true
		}
		if _is_sveltekit_route_path(f.pkg_rel_path) {
			pkgs[pi].has_sveltekit_files = true
		}
	}

	// Build preparsed-file lookup map when caller provides pre-parsed files.
	preparsed_by_abs := make(map[string]^Preparsed_File, len(opts.preparsed_files) + 4, scratch_alloc)
	for &pf in opts.preparsed_files {
		if len(pf.path) == 0 {
			continue
		}
		norm := resolver.normalize_path(scratch, pf.path)
		if !str_has_prefix(norm, "/") {
			norm = resolver.join_path(scratch, root_dir, norm)
		}
		preparsed_by_abs[norm] = &pf
	}

	// 5. Parse `package.json` `scripts` per workspace to extract CLI binaries and local script files.
	script_bins_per_pkg := make([][]Script_Binary_Ref, len(pkgs), scratch_alloc)
	script_files_per_pkg := make([][]Script_File_Ref, len(pkgs), scratch_alloc)
	for &pkg, pi in pkgs {
		if len(pkg.scripts) == 0 {
			continue
		}
		bins, _ := make([dynamic]Script_Binary_Ref, 0, len(pkg.scripts), scratch_alloc)
		sfiles, _ := make([dynamic]Script_File_Ref, 0, 4, scratch_alloc)
		for sc in pkg.scripts {
			parse_package_script(scratch, sc, &bins, &sfiles, pkg.scripts)
		}
		script_bins_per_pkg[pi] = bins[:]
		script_files_per_pkg[pi] = sfiles[:]
	}

	// 6. Resolve entry points across all workspaces.
	resolve_entry_points(scratch, pkgs, source_files, file_index_by_abs, opts.entry_points, script_files_per_pkg)
	for &f in source_files {
		if f.is_entry {
			res.entry_files_count += 1
		}
	}

	// 7. Extract imports, exports, duplicate exports, and namespace usages per source file.
	for &f in source_files {
		pf := preparsed_by_abs[f.abs_path]
		extract_file_module_info(&res._arena, scratch, &f, pf)
	}
	res.files_analyzed = u32(len(source_files))

	// 8. Build module graph, run reachability BFS, and propagate demand-driven export usages.
	graph_out := build_and_propagate_graph(scratch, pkgs, source_files, file_index_by_abs)
	if out_graph != nil {
		_export_project_graph(out_graph, root_dir, source_files, scratch)
	}

	// 9. Emit all 8 diagnostic classes respecting `opts.rules` severities.
	diags, _ := make([dynamic]Unused_Diagnostic, 0, 32, out_alloc)
	seen_diags := make(map[_Diag_Dedup_Key]struct{}, 64, scratch_alloc)

	_emit_unused_files(&res._arena, opts.rules, source_files, &diags, &seen_diags)
	_emit_unused_exports_and_types(&res._arena, opts.rules, source_files, &diags, &seen_diags)
	_emit_duplicate_exports(&res._arena, opts.rules, source_files, &diags, &seen_diags)
	_emit_unlisted_dependencies(&res._arena, opts.rules, source_files, graph_out.unlisted_deps[:], &diags, &seen_diags)
	_emit_unresolved_imports(&res._arena, opts.rules, source_files, graph_out.unresolved_imports[:], &diags, &seen_diags)
	_emit_unused_deps_and_binaries(
		&res._arena,
		scratch,
		root_dir,
		opts.rules,
		pkgs,
		source_files,
		&graph_out,
		script_bins_per_pkg,
		&diags,
		&seen_diags,
	)

	// 10. Sort deterministically by `(file_path, span.start, span.end, code, found)`.
	if len(diags) > 1 {
		slice.sort_by(diags[:], proc(a, b: Unused_Diagnostic) -> bool {
			if a.file_path != b.file_path {
				return a.file_path < b.file_path
			}
			if a.diag.span.start != b.diag.span.start {
				return a.diag.span.start < b.diag.span.start
			}
			if a.diag.span.end != b.diag.span.end {
				return a.diag.span.end < b.diag.span.end
			}
			if a.diag.code != b.diag.code {
				return u16(a.diag.code) < u16(b.diag.code)
			}
			return a.diag.found < b.diag.found
		})
	}

	for d in diags {
		#partial switch d.diag.severity {
		case .Error:
			res.error_count += 1
		case .Warning:
			res.warning_count += 1
		}
	}

	res.diagnostics = diags[:]
	return res
}

// Build a standalone resolved `Project_Graph` without running Knip entry-point or export-usage analysis.
// Used by `arch/*` guardrails when `unused/*` is disabled. Release with `project_graph_destroy`.
@(require_results)
build_project_graph :: proc(
	opts: Unused_Options,
	scratch_arena: ^arena.Arena = nil,
) -> Project_Graph {
	g: Project_Graph
	if len(opts.root_dir) == 0 {
		return g
	}

	if a_err := arena.init(&g._arena, {
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
	}); a_err != nil {
		g.oom_hit = true
		return g
	}

	// P11 reusable scratch arena with aliasing guard against `g._arena`.
	owned_scratch: arena.Arena
	scratch := scratch_arena
	owns_scratch := false
	if scratch == nil || scratch == &g._arena {
		if s_err := arena.init(&owned_scratch, {
			mode         = .Growing_VM,
			reserve_size = 4 * mem.Megabyte,
		}); s_err != nil {
			g.oom_hit = true
			return g
		}
		scratch = &owned_scratch
		owns_scratch = true
	}
	defer if owns_scratch {
		arena.destroy(&owned_scratch)
	}

	scratch_tmp := arena.temp_begin(scratch)
	defer arena.temp_end(scratch_tmp)

	scratch_alloc := arena.allocator(scratch)

	abs_root_raw, abs_err := os.get_absolute_path(opts.root_dir, scratch_alloc)
	if abs_err != nil || len(abs_root_raw) == 0 {
		return g
	}
	root_dir := resolver.normalize_path(&g._arena, abs_root_raw)
	for len(root_dir) > 1 && root_dir[len(root_dir) - 1] == '/' {
		root_dir = root_dir[:len(root_dir) - 1]
	}
	g.root_dir = root_dir

	// Long-lived arena for `source_files`, `pkgs`, and extracted `imports` — strictly disjoint
	// from `scratch` so `temp_begin`/`temp_end` inside manifest/tsconfig/file extractors never
	// rewind or ASan-poison live workspace metadata.
	info_arena: arena.Arena
	if i_err := arena.init(&info_arena, {
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
	}); i_err != nil {
		g.oom_hit = true
		return g
	}
	defer arena.destroy(&info_arena)

	col := _collect_project_files(&info_arena, scratch, root_dir, opts)
	pkgs, ws_ok := discover_workspaces(&info_arena, scratch, root_dir, col.all_rel_paths[:], col.source_files[:])
	if !ws_ok || len(pkgs) == 0 {
		g.oom_hit = true
		return g
	}

	if !col.from_explicit && len(col.includes) > 0 {
		if _collect_workspace_config_files(
			&info_arena,
			scratch,
			root_dir,
			pkgs,
			col.ignores,
			opts.respect_gitignore,
			&col.seen_abs,
			&col.all_rel_paths,
			&col.source_files,
		) && len(col.source_files) > 1 {
			slice.sort_by(col.source_files[:], proc(a, b: File_Module_Info) -> bool {
				return a.abs_path < b.abs_path
			})
		}
	}

	source_files := col.source_files[:]

	file_index_by_abs := make(map[string]int, len(source_files) * 2 + 8, scratch_alloc)
	for &f, fi in source_files {
		pi := _find_owning_workspace(pkgs, f.abs_path)
		f.pkg_idx = pi
		f.pkg_rel_path = _compute_pkg_rel_path(pkgs[pi].dir, f.abs_path)
		file_index_by_abs[f.abs_path] = fi
	}

	preparsed_by_abs := make(map[string]^Preparsed_File, len(opts.preparsed_files) + 4, scratch_alloc)
	for &pf in opts.preparsed_files {
		if len(pf.path) == 0 {
			continue
		}
		norm := resolver.normalize_path(scratch, pf.path)
		if !str_has_prefix(norm, "/") {
			norm = resolver.join_path(scratch, root_dir, norm)
		}
		preparsed_by_abs[norm] = &pf
	}

	for &f in source_files {
		pf := preparsed_by_abs[f.abs_path]
		extract_file_module_info(&info_arena, scratch, &f, pf)
	}

	_ = build_and_propagate_graph(scratch, pkgs, source_files, file_index_by_abs, resolve_only = true)
	_populate_project_graph_into(&g, root_dir, source_files, scratch)
	return g
}

@(private = "file")
_Edge_Dedup_Key :: struct {
	target_file: int,
	start:       u32,
	end:         u32,
}

@(private = "file")
_export_project_graph :: proc(
	dst: ^Project_Graph,
	root_dir: string,
	source_files: []File_Module_Info,
	scratch: ^arena.Arena,
) {
	if dst == nil {
		return
	}
	if a_err := arena.init(&dst._arena, {
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
	}); a_err != nil {
		dst.oom_hit = true
		return
	}
	if r, rerr := arena.alloc_string(&dst._arena, root_dir); rerr == nil {
		dst.root_dir = r
	} else {
		dst.oom_hit = true
		return
	}
	_populate_project_graph_into(dst, dst.root_dir, source_files, scratch)
}

@(private = "file")
_populate_project_graph_into :: proc(
	dst: ^Project_Graph,
	root_dir: string,
	source_files: []File_Module_Info,
	scratch: ^arena.Arena,
) {
	dst.root_dir = root_dir
	n := len(source_files)
	if n == 0 {
		return
	}

	gfiles, ferr := arena.alloc_slice(&dst._arena, Graph_File, n)
	if ferr != nil {
		dst.oom_hit = true
		return
	}

	scratch_alloc := arena.allocator(scratch)
	tmp_edges, _ := make([dynamic]Graph_Edge, 0, 16, scratch_alloc)
	edge_map := make(map[_Edge_Dedup_Key]int, 16, scratch_alloc)

	for &f, fi in source_files {
		owned_abs, aerr := arena.alloc_string(&dst._arena, f.abs_path)
		owned_rel, rerr := arena.alloc_string(&dst._arena, f.rel_path)
		if aerr != nil || rerr != nil {
			dst.oom_hit = true
			return
		}

		clear(&tmp_edges)
		clear(&edge_map)

		for &imp in f.imports {
			tgt := imp.target_file
			if tgt < 0 || tgt >= n {
				continue
			}
			key := _Edge_Dedup_Key{
				target_file = tgt,
				start       = imp.span.start,
				end         = imp.span.end,
			}
			if eidx, exists := edge_map[key]; exists {
				// If ANY specifier on this import statement is a runtime import, the edge is runtime.
				if !imp.is_type {
					tmp_edges[eidx].is_type_only = false
				}
				continue
			}
			owned_spec := ""
			if len(imp.specifier) > 0 {
				if sp_s, serr := arena.alloc_string(&dst._arena, imp.specifier); serr == nil {
					owned_spec = sp_s
				}
			}
			edge_map[key] = len(tmp_edges)
			_, _ = append(&tmp_edges, Graph_Edge{
				target_file  = tgt,
				specifier    = owned_spec,
				span         = imp.span,
				is_type_only = imp.is_type,
			})
		}

		var_edges: []Graph_Edge
		if len(tmp_edges) > 0 {
			if es, eerr := arena.alloc_slice(&dst._arena, Graph_Edge, len(tmp_edges)); eerr == nil {
				copy(es, tmp_edges[:])
				var_edges = es
			} else {
				dst.oom_hit = true
				return
			}
		}

		gfiles[fi] = Graph_File{
			abs_path = owned_abs,
			rel_path = owned_rel,
			edges    = var_edges,
		}
	}

	dst.files = gfiles
}

// =============================================================================
// Diagnostic Emitters (X17001..=X17008)
// =============================================================================

@(private = "file")
_Diag_Dedup_Key :: struct {
	file_path: string,
	start:     u32,
	end:       u32,
	code:      u16,
	found:     string,
}

@(private = "file")
_push_unused_diag :: proc(
	out_arena: ^arena.Arena,
	rules: ^lint_core.Rule_Config,
	rule_id: lint_core.Rule_Id,
	file_path: string,
	span: sp.Span,
	found: string,
	expected: string,
	hint: string,
	diags: ^[dynamic]Unused_Diagnostic,
	seen: ^map[_Diag_Dedup_Key]struct{},
) {
	sev, enabled := lint_core.to_diag_severity(lint_core.rule_severity(rules, rule_id))
	if !enabled {
		return
	}
	meta := lint_core.ALL_RULES[rule_id]
	key := _Diag_Dedup_Key{
		file_path = file_path,
		start     = span.start,
		end       = span.end,
		code      = meta.code,
		found     = found,
	}
	if key in seen^ {
		return
	}
	seen^[key] = {}

	owned_path, _ := arena.alloc_string(out_arena, file_path)
	owned_found := ""
	if len(found) > 0 {
		owned_found, _ = arena.alloc_string(out_arena, found)
	}
	owned_expected := ""
	if len(expected) > 0 {
		owned_expected, _ = arena.alloc_string(out_arena, expected)
	}
	owned_hint := ""
	if len(hint) > 0 {
		owned_hint, _ = arena.alloc_string(out_arena, hint)
	}

	_, _ = append(diags, Unused_Diagnostic{
		file_path = owned_path,
		diag      = diag.Diagnostic{
			span     = span,
			code     = diag.Diag_Code(meta.code),
			severity = sev,
			tag      = meta.name,
			found    = owned_found,
			expected = owned_expected,
			hint     = owned_hint,
		},
	})
}

// 1. `unused/files` (X17001).
@(private = "file")
_emit_unused_files :: proc(
	out_arena: ^arena.Arena,
	rules: ^lint_core.Rule_Config,
	files: []File_Module_Info,
	diags: ^[dynamic]Unused_Diagnostic,
	seen: ^map[_Diag_Dedup_Key]struct{},
) {
	if !lint_core.rule_enabled(rules, .Unused_Files) {
		return
	}
	for &f in files {
		if f.is_entry || f.is_reachable || f.is_declaration_only {
			continue
		}
		_push_unused_diag(
			out_arena,
			rules,
			.Unused_Files,
			f.abs_path,
			sp.SPAN_EMPTY,
			f.rel_path,
			"imported from an entry point",
			"remove dead file or add to entry_points",
			diags,
			seen,
		)
	}
}

// 2. `unused/exports` (X17002) & 3. `unused/types` (X17003).
@(private = "file")
_emit_unused_exports_and_types :: proc(
	out_arena: ^arena.Arena,
	rules: ^lint_core.Rule_Config,
	files: []File_Module_Info,
	diags: ^[dynamic]Unused_Diagnostic,
	seen: ^map[_Diag_Dedup_Key]struct{},
) {
	want_exports := lint_core.rule_enabled(rules, .Unused_Exports)
	want_types := lint_core.rule_enabled(rules, .Unused_Types)
	if !want_exports && !want_types {
		return
	}

	for &f in files {
		// FP guards: NEVER report exports of entry files, unreachable files, `.d.ts` files, or escaped namespaces.
		if f.is_entry || !f.is_reachable || f.is_declaration_only || f.all_exports_used {
			continue
		}
		for exp, ei in f.exports {
			if exp.is_public || exp.is_reexport {
				continue
			}
			if ei < len(f.export_used) && f.export_used[ei] {
				continue
			}
			if exp.is_type {
				if want_types {
					_push_unused_diag(
						out_arena,
						rules,
						.Unused_Types,
						f.abs_path,
						exp.span,
						exp.export_name,
						"referenced externally",
						"remove export keyword or annotate with /** @public */",
						diags,
						seen,
					)
				}
			} else if want_exports {
				_push_unused_diag(
					out_arena,
					rules,
					.Unused_Exports,
					f.abs_path,
					exp.span,
					exp.export_name,
					"imported by another module",
					"remove export keyword or annotate with /** @public */",
					diags,
					seen,
				)
			}
		}
	}
}

// 7. `unused/duplicate-exports` (X17007).
@(private = "file")
_emit_duplicate_exports :: proc(
	out_arena: ^arena.Arena,
	rules: ^lint_core.Rule_Config,
	files: []File_Module_Info,
	diags: ^[dynamic]Unused_Diagnostic,
	seen: ^map[_Diag_Dedup_Key]struct{},
) {
	if !lint_core.rule_enabled(rules, .Unused_Duplicate_Exports) {
		return
	}
	for &f in files {
		if !f.is_reachable {
			continue
		}
		for d in f.duplicate_exports {
			hint, herr := arena.alloc_concat(out_arena, "symbol '", d.local_name, "' is already exported as '", d.first_export_name, "'")
			if herr != nil {
				hint = "remove redundant export of same local binding"
			}
			_push_unused_diag(
				out_arena,
				rules,
				.Unused_Duplicate_Exports,
				f.abs_path,
				d.dup_span,
				d.dup_export_name,
				"single export per local symbol",
				hint,
				diags,
				seen,
			)
		}
	}
}

// 5. `unused/unlisted-dependencies` (X17005).
@(private = "file")
_emit_unlisted_dependencies :: proc(
	out_arena: ^arena.Arena,
	rules: ^lint_core.Rule_Config,
	files: []File_Module_Info,
	hits: []Unlisted_Dep_Hit,
	diags: ^[dynamic]Unused_Diagnostic,
	seen: ^map[_Diag_Dedup_Key]struct{},
) {
	if !lint_core.rule_enabled(rules, .Unused_Unlisted_Dependencies) {
		return
	}
	for hit in hits {
		if hit.file_idx < 0 || hit.file_idx >= len(files) {
			continue
		}
		// Only report unlisted dependencies from reachable files to avoid cascading noise from dead files.
		if !files[hit.file_idx].is_reachable {
			continue
		}
		_push_unused_diag(
			out_arena,
			rules,
			.Unused_Unlisted_Dependencies,
			files[hit.file_idx].abs_path,
			hit.span,
			hit.pkg_name,
			"listed in package.json",
			"add package to dependencies or devDependencies",
			diags,
			seen,
		)
	}
}

// 8. `unused/unresolved-imports` (X17008).
@(private = "file")
_emit_unresolved_imports :: proc(
	out_arena: ^arena.Arena,
	rules: ^lint_core.Rule_Config,
	files: []File_Module_Info,
	hits: []Unresolved_Import_Hit,
	diags: ^[dynamic]Unused_Diagnostic,
	seen: ^map[_Diag_Dedup_Key]struct{},
) {
	if !lint_core.rule_enabled(rules, .Unused_Unresolved_Imports) {
		return
	}
	for hit in hits {
		if hit.file_idx < 0 || hit.file_idx >= len(files) {
			continue
		}
		if !files[hit.file_idx].is_reachable {
			continue
		}
		_push_unused_diag(
			out_arena,
			rules,
			.Unused_Unresolved_Imports,
			files[hit.file_idx].abs_path,
			hit.span,
			hit.specifier,
			"existing module path",
			"fix import specifier or create missing target file",
			diags,
			seen,
		)
	}
}

// 4. `unused/dependencies` (X17004) & 6. `unused/binaries` (X17006).
@(private = "file")
_emit_unused_deps_and_binaries :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	root_dir: string,
	rules: ^lint_core.Rule_Config,
	pkgs: []Workspace_Pkg,
	files: []File_Module_Info,
	graph_out: ^Graph_Output,
	script_bins_per_pkg: [][]Script_Binary_Ref,
	diags: ^[dynamic]Unused_Diagnostic,
	seen: ^map[_Diag_Dedup_Key]struct{},
) {
	want_deps := lint_core.rule_enabled(rules, .Unused_Dependencies)
	want_bins := lint_core.rule_enabled(rules, .Unused_Binaries)
	if !want_deps && !want_bins {
		return
	}

	scratch_alloc := arena.allocator(scratch)

	// Build declared-dependency maps and installed `bin -> pkg` maps per workspace.
	declared_per_ws := make([]map[string]struct{}, len(pkgs), scratch_alloc)
	installed_bins_per_ws := make([]map[string]string, len(pkgs), scratch_alloc)

	for &pkg, pi in pkgs {
		declared_per_ws[pi] = make(map[string]struct{}, len(pkg.deps) + 4, scratch_alloc)
		installed_bins_per_ws[pi] = make(map[string]string, 16, scratch_alloc)
		for dep in pkg.deps {
			declared_per_ws[pi][dep.name] = {}
			// Probe `node_modules/<dep>/package.json` `bin` field if present on disk.
			bins := read_installed_pkg_bins(out_arena, scratch, pkg.dir, root_dir, dep.name)
			for b in bins {
				installed_bins_per_ws[pi][b] = dep.name
			}
		}
	}

	// Aggregate framework file presence to root workspace as well (monorepos often install tooling at root).
	any_ts := false
	any_svelte := false
	any_sveltekit := false
	any_astro := false
	any_jsx := false
	for &pkg in pkgs {
		if pkg.has_ts_files || pkg.has_tsconfig { any_ts = true }
		if pkg.has_svelte_files { any_svelte = true }
		if pkg.has_sveltekit_files { any_sveltekit = true }
		if pkg.has_astro_files { any_astro = true }
	}
	for &f in files {
		if f.kind == .JSX || f.kind == .TSX {
			any_jsx = true
		}
	}

	for &pkg, pi in pkgs {
		if !pkg.has_pkg_json {
			continue
		}

		used := &graph_out.used_pkgs_per_ws[pi]

		// Mark packages referenced in `tsconfig.json` (`types`, `extends`, `jsxImportSource`).
		for t in pkg.tsconfig_types {
			if bare, ok := extract_bare_package_name(t); ok {
				used^[bare] = {}
				if typed_pkg, err := arena.alloc_concat(scratch, "@types/", bare); err == nil {
					used^[typed_pkg] = {}
				}
				if pi != 0 {
					graph_out.used_pkgs_per_ws[0][bare] = {}
					if typed_pkg, err := arena.alloc_concat(scratch, "@types/", bare); err == nil {
						graph_out.used_pkgs_per_ws[0][typed_pkg] = {}
					}
				}
			}
		}
		for ext in pkg.tsconfig_extends {
			if bare, ok := extract_bare_package_name(ext); ok {
				used^[bare] = {}
				if pi != 0 {
					graph_out.used_pkgs_per_ws[0][bare] = {}
				}
			}
		}
		if len(pkg.tsconfig_jsx_import_src) > 0 {
			if bare, ok := extract_bare_package_name(pkg.tsconfig_jsx_import_src); ok {
				used^[bare] = {}
				if pi != 0 {
					graph_out.used_pkgs_per_ws[0][bare] = {}
				}
			}
		}

		// Implicit framework tooling dependencies when matching files exist.
		if pkg.has_ts_files || pkg.has_tsconfig || (pkg.is_root && any_ts) {
			used^["typescript"] = {}
		}
		if pkg.has_svelte_files || (pkg.is_root && any_svelte) {
			used^["svelte"] = {}
		}
		if pkg.has_sveltekit_files || (pkg.is_root && any_sveltekit) {
			used^["@sveltejs/kit"] = {}
		}
		if pkg.has_astro_files || (pkg.is_root && any_astro) {
			used^["astro"] = {}
		}
		if (pkg.has_jsx_files || (pkg.is_root && any_jsx)) && ("react" in declared_per_ws[pi]) {
			used^["react"] = {}
		}

		// Process `package.json` `scripts` binaries:
		//   - Match against installed `node_modules` `bin`, `KNOWN_BIN_TO_PKG`, or exact dep name.
		//   - Mark matching declared packages as USED (prevents `X17004` FP on dev tools like `vitest`/`typescript`).
		//   - Emit `X17006` (`unused/binaries`) if binary is neither POSIX builtin nor provided by any declared dep.
		if pi < len(script_bins_per_pkg) {
			for bref in script_bins_per_pkg[pi] {
				if is_posix_builtin(bref.name) {
					continue
				}
				provided := _resolve_script_binary_provider(
					bref.name,
					pi,
					declared_per_ws,
					installed_bins_per_ws,
					graph_out.used_pkgs_per_ws,
				)
				if !provided && want_bins {
					_push_unused_diag(
						out_arena,
						rules,
						.Unused_Binaries,
						pkg.pkg_json_path,
						bref.span,
						bref.name,
						"provided by a declared dependency",
						"add the package providing this CLI binary to devDependencies",
						diags,
						seen,
					)
				}
			}
		}
	}

	// Emit `unused/dependencies` (X17004) after all workspaces have propagated root-dep usage.
	if want_deps {
		for &pkg, pi in pkgs {
			if !pkg.has_pkg_json {
				continue
			}
			used := &graph_out.used_pkgs_per_ws[pi]
			node_used := graph_out.used_node_per_ws[pi]

			for dep in pkg.deps {
				// Never report `peerDependencies` or `optionalDependencies` as unused.
				if dep.section == .Peer_Dependencies || dep.section == .Optional_Dependencies {
					continue
				}
				if dep.name in used^ {
					continue
				}
				// `@types/<pkg>` pairing: if `<pkg>` is used (or `@types/node` when Node builtins are used), mark used.
				if base_pkg, is_types := types_package_base(scratch, dep.name); is_types {
					if base_pkg in used^ {
						continue
					}
					if base_pkg == "node" && node_used {
						continue
					}
					// In monorepo root, `@types/<pkg>` is also used if any child workspace uses `<pkg>`.
					if pkg.is_root {
						used_in_child := false
						for ci in 1 ..< len(pkgs) {
							if (base_pkg in graph_out.used_pkgs_per_ws[ci]) || (base_pkg == "node" && graph_out.used_node_per_ws[ci]) {
								used_in_child = true
								break
							}
						}
						if used_in_child {
							continue
						}
					}
				}
				_push_unused_diag(
					out_arena,
					rules,
					.Unused_Dependencies,
					pkg.pkg_json_path,
					dep.span,
					dep.name,
					"imported in source or invoked in scripts",
					"remove unused dependency from package.json",
					diags,
					seen,
				)
			}
		}
	}
}

@(private = "file", require_results)
_resolve_script_binary_provider :: proc(
	bin_name: string,
	ws_idx: int,
	declared_per_ws: []map[string]struct{},
	installed_bins_per_ws: []map[string]string,
	used_pkgs_per_ws: []map[string]struct{},
) -> bool {
	matched := false

	// 1. Check installed `node_modules/<pkg>/package.json` `bin` map in current workspace & root.
	if pkg_name, ok := installed_bins_per_ws[ws_idx][bin_name]; ok {
		used_pkgs_per_ws[ws_idx][pkg_name] = {}
		matched = true
	}
	if ws_idx != 0 {
		if pkg_name, ok := installed_bins_per_ws[0][bin_name]; ok {
			used_pkgs_per_ws[0][pkg_name] = {}
			matched = true
		}
	}

	// 2. Check exact package name match (`vitest` -> `vitest`, `eslint` -> `eslint`).
	if bin_name in declared_per_ws[ws_idx] {
		used_pkgs_per_ws[ws_idx][bin_name] = {}
		matched = true
	}
	if ws_idx != 0 && (bin_name in declared_per_ws[0]) {
		used_pkgs_per_ws[0][bin_name] = {}
		matched = true
	}

	// 3. Check `KNOWN_BIN_TO_PKG` table (`tsc` -> `typescript`, `svelte-kit` -> `@sveltejs/kit`, etc.).
	table := KNOWN_BIN_TO_PKG
	for pair in table {
		if pair.bin != bin_name {
			continue
		}
		if pair.pkg in declared_per_ws[ws_idx] {
			used_pkgs_per_ws[ws_idx][pair.pkg] = {}
			matched = true
		}
		if ws_idx != 0 && (pair.pkg in declared_per_ws[0]) {
			used_pkgs_per_ws[0][pair.pkg] = {}
			matched = true
		}
	}

	return matched
}

// =============================================================================
// Project File Discovery & Workspace Ownership Helpers
// =============================================================================

@(private = "file")
_Project_File_Collection :: struct {
	all_rel_paths: [dynamic]string,
	source_files:  [dynamic]File_Module_Info,
	seen_abs:      map[string]struct{},
	includes:      []string,
	ignores:       []string,
	from_explicit: bool,
}

@(private = "file", require_results)
_collect_project_files :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	root_dir: string,
	opts: Unused_Options,
) -> _Project_File_Collection {
	scratch_alloc := arena.allocator(scratch)
	out_alloc := arena.allocator(out_arena)

	col := _Project_File_Collection{
		all_rel_paths = make([dynamic]string, 0, 64, scratch_alloc),
		source_files  = make([dynamic]File_Module_Info, 0, 64, out_alloc),
	}

	if len(opts.files) > 0 {
		col.from_explicit = true
		col.seen_abs = make(map[string]struct{}, len(opts.files) * 2 + 8, scratch_alloc)
		for raw_path in opts.files {
			if len(raw_path) == 0 {
				continue
			}
			abs_p := resolver.normalize_path(scratch, raw_path)
			if !str_has_prefix(abs_p, "/") {
				abs_p = resolver.join_path(scratch, root_dir, abs_p)
			}
			if abs_p in col.seen_abs {
				continue
			}
			col.seen_abs[abs_p] = {}
			rel_p := _compute_pkg_rel_path(root_dir, abs_p)
			if len(rel_p) > 0 {
				_, _ = append(&col.all_rel_paths, rel_p)
			}
			kind := workspace.classify_path(abs_p)
			if _is_analyzable_source_kind(kind) {
				owned_abs, aerr := arena.alloc_string(out_arena, abs_p)
				owned_rel, rerr := arena.alloc_string(out_arena, rel_p if len(rel_p) > 0 else abs_p)
				if aerr == nil && rerr == nil {
					_, _ = append(&col.source_files, File_Module_Info{
						abs_path            = owned_abs,
						rel_path            = owned_rel,
						kind                = kind,
						is_declaration_only = kind == .D_TS,
					})
				}
			}
		}
		if len(col.source_files) > 1 {
			slice.sort_by(col.source_files[:], proc(a, b: File_Module_Info) -> bool {
				return a.abs_path < b.abs_path
			})
		}
		return col
	}

	// Build ignore & include lists: defaults + caller `opts.ignore` / `opts.include`.
	def_ign := DEFAULT_WALK_IGNORES
	ignores, _ := make([dynamic]string, 0, len(def_ign) + len(opts.ignore), scratch_alloc)
	includes, _ := make([dynamic]string, 0, len(opts.include), scratch_alloc)
	for pat in def_ign {
		_, _ = append(&ignores, pat)
	}
	for pat in opts.include {
		if len(pat) > 0 {
			_, _ = append(&includes, pat)
		}
	}
	for pat in opts.ignore {
		if str_has_prefix(pat, INCLUDE_GLOB_PREFIX) {
			inc_pat := pat[len(INCLUDE_GLOB_PREFIX):]
			if len(inc_pat) > 0 {
				_, _ = append(&includes, inc_pat)
			}
			continue
		}
		_, _ = append(&ignores, pat)
	}
	col.includes = includes[:]
	col.ignores = ignores[:]

	default_skip_dirs := [1]string{".mimir/cache"}
	walk_res, walk_err := workspace.walk_workspace(workspace.Walk_Options{
		root_dir          = root_dir,
		include           = includes[:],
		ignore            = ignores[:],
		skip_rel_dirs     = default_skip_dirs[:],
		respect_gitignore = opts.respect_gitignore,
	}, scratch_alloc)
	if walk_err != .None {
		return col
	}
	defer workspace.walk_result_destroy(&walk_res)

	nested_mimir_cache := make(map[string]bool, 32, scratch_alloc)
	col.seen_abs = make(map[string]struct{}, len(walk_res.entries) + 16, scratch_alloc)

	for ent in walk_res.entries {
		// Skip files inside nested standalone sub-projects that have their own `mimir.toml`.
		if _is_path_in_nested_mimir_subproject(root_dir, ent.rel_path, &nested_mimir_cache, scratch) {
			continue
		}
		owned_rel_s, rserr := arena.alloc_string(scratch, ent.rel_path)
		if rserr == nil {
			_, _ = append(&col.all_rel_paths, owned_rel_s)
		}
		if _is_analyzable_source_kind(ent.kind) {
			owned_abs, aerr := arena.alloc_string(out_arena, ent.abs_path)
			owned_rel, rerr := arena.alloc_string(out_arena, ent.rel_path)
			if aerr == nil && rerr == nil {
				col.seen_abs[owned_abs] = {}
				_, _ = append(&col.source_files, File_Module_Info{
					abs_path            = owned_abs,
					rel_path            = owned_rel,
					kind                = ent.kind,
					is_declaration_only = ent.kind == .D_TS,
				})
			}
		} else if abs_key, kerr := arena.alloc_string(scratch, ent.abs_path); kerr == nil {
			col.seen_abs[abs_key] = {}
		}
	}

	return col
}

// Discover depth-1 config entry files (`vite.config.*`, `vitest.config.*`, `tailwind.config.*`, etc.)
// directly inside `root_dir` AND every discovered child `pkg.dir` when `[workspace].include` excludes
// package roots. Never recurses into nested `mimir.toml` subprojects and respects `ignores` & `.gitignore`.
@(private = "file")
_collect_workspace_config_files :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	root_dir: string,
	pkgs: []Workspace_Pkg,
	ignores: []string,
	respect_gitignore: bool,
	seen_abs: ^map[string]struct{},
	rels: ^[dynamic]string,
	srcs: ^[dynamic]File_Module_Info,
) -> bool {
	scratch_alloc := arena.allocator(scratch)

	ign_set, ign_ok := workspace.glob_set_init(ignores, scratch_alloc)
	defer if ign_ok {
		workspace.glob_set_destroy(&ign_set)
	}

	nested_mimir_cache := make(map[string]bool, 16, scratch_alloc)
	added := false

	for &pkg in pkgs {
		if !pkg.is_root && _is_dir_in_nested_mimir_subproject(root_dir, pkg.rel_dir, &nested_mimir_cache, scratch) {
			continue
		}
		if _collect_dir_config_files(
			out_arena,
			scratch,
			root_dir,
			pkg.dir,
			pkg.rel_dir,
			&ign_set if ign_ok else nil,
			respect_gitignore,
			seen_abs,
			rels,
			srcs,
		) {
			added = true
		}
	}

	return added
}

@(private = "file")
_push_gitignore_file :: proc(
	m: ^workspace.Gitignore_Matcher,
	dir_abs: string,
	base_rel: string,
	scratch: ^arena.Arena,
) -> bool {
	scratch_alloc := arena.allocator(scratch)
	gi_path, gi_err := arena.alloc_concat(scratch, dir_abs, "/.gitignore")
	if gi_err != nil {
		return false
	}
	gi_bytes, rerr := source.read_file_bounded(gi_path, source.DEFAULT_MAX_MANIFEST_FILE_BYTES, scratch_alloc)
	if rerr != .None || len(gi_bytes) == 0 {
		return false
	}
	return workspace.gitignore_push_level(m, base_rel, string(gi_bytes))
}

@(private = "file")
_collect_dir_config_files :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	root_dir: string,
	pkg_dir: string,
	pkg_rel_dir: string,
	ign_set: ^workspace.Glob_Set,
	respect_gitignore: bool,
	seen_abs: ^map[string]struct{},
	rels: ^[dynamic]string,
	srcs: ^[dynamic]File_Module_Info,
) -> bool {
	scratch_alloc := arena.allocator(scratch)
	entries, rd_err := os.read_all_directory_by_path(pkg_dir, scratch_alloc)
	if rd_err != nil || len(entries) == 0 {
		return false
	}

	gi: workspace.Gitignore_Matcher
	has_gi := false
	if respect_gitignore {
		if m, mok := workspace.gitignore_matcher_init(scratch_alloc); mok {
			any_pushed := _push_gitignore_file(&m, root_dir, "", scratch)
			if len(pkg_rel_dir) > 0 {
				for i := 0; i <= len(pkg_rel_dir); i += 1 {
					if i < len(pkg_rel_dir) && pkg_rel_dir[i] != '/' {
						continue
					}
					if i == 0 {
						continue
					}
					prefix := pkg_rel_dir[:i]
					sub_abs, serr := arena.alloc_concat(scratch, root_dir, "/", prefix)
					if serr == nil {
						if _push_gitignore_file(&m, sub_abs, prefix, scratch) {
							any_pushed = true
						}
					}
				}
			}
			if any_pushed {
				gi = m
				has_gi = true
			} else {
				workspace.gitignore_matcher_destroy(&m)
			}
		}
	}
	defer if has_gi {
		workspace.gitignore_matcher_destroy(&gi)
	}

	added := false
	for ent in entries {
		if ent.type != .Regular {
			continue
		}
		name := ent.name
		if len(name) == 0 || !_is_config_entry(name) {
			continue
		}
		kind := workspace.classify_path(name)
		if !_is_analyzable_source_kind(kind) {
			continue
		}
		rel_path := name
		if len(pkg_rel_dir) > 0 {
			rp, rperr := arena.alloc_concat(scratch, pkg_rel_dir, "/", name)
			if rperr != nil {
				continue
			}
			rel_path = rp
		}
		if ign_set != nil && workspace.glob_set_matches(ign_set, rel_path, false) {
			continue
		}
		if has_gi && workspace.gitignore_is_ignored_direct(&gi, rel_path, false) {
			continue
		}
		abs_p := resolver.join_path(scratch, pkg_dir, name)
		if abs_p in seen_abs^ {
			continue
		}
		owned_abs, aerr := arena.alloc_string(out_arena, abs_p)
		owned_rel, rerr := arena.alloc_string(out_arena, rel_path)
		if aerr != nil || rerr != nil {
			continue
		}
		seen_abs^[owned_abs] = {}
		if owned_rel_s, rserr := arena.alloc_string(scratch, rel_path); rserr == nil {
			_, _ = append(rels, owned_rel_s)
		}
		_, _ = append(srcs, File_Module_Info{
			abs_path            = owned_abs,
			rel_path            = owned_rel,
			kind                = kind,
			is_declaration_only = kind == .D_TS,
		})
		added = true
	}

	return added
}

@(private = "package", require_results)
_is_dir_in_nested_mimir_subproject :: proc(
	root_dir: string,
	rel_dir: string,
	dir_cache: ^map[string]bool,
	scratch: ^arena.Arena,
) -> bool {
	if len(rel_dir) == 0 {
		return false
	}
	for i := 0; i <= len(rel_dir); i += 1 {
		if i < len(rel_dir) && rel_dir[i] != '/' {
			continue
		}
		if i == 0 {
			continue
		}
		prefix := rel_dir[:i]
		if cached, ok := dir_cache^[prefix]; ok {
			if cached {
				return true
			}
			continue
		}
		tmp := arena.temp_begin(scratch)
		cand, cerr := arena.alloc_concat(scratch, root_dir, "/", prefix, "/mimir.toml")
		has_mimir := cerr == nil && os.is_file(cand)
		arena.temp_end(tmp)
		if key_owned, kerr := arena.alloc_string(scratch, prefix); kerr == nil {
			dir_cache^[key_owned] = has_mimir
		}
		if has_mimir {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_path_in_nested_mimir_subproject :: proc(
	root_dir: string,
	rel_path: string,
	dir_cache: ^map[string]bool,
	scratch: ^arena.Arena,
) -> bool {
	last_slash := -1
	for i := len(rel_path) - 1; i >= 0; i -= 1 {
		if rel_path[i] == '/' {
			last_slash = i
			break
		}
	}
	if last_slash <= 0 {
		return false
	}
	return _is_dir_in_nested_mimir_subproject(root_dir, rel_path[:last_slash], dir_cache, scratch)
}

@(private = "file", require_results)
_is_analyzable_source_kind :: proc "contextless" (kind: workspace.File_Kind) -> bool {
	#partial switch kind {
	case .JS, .MJS, .CJS, .JSX, .TS, .MTS, .CTS, .TSX, .D_TS, .Svelte, .Astro, .CSS:
		return true
	}
	return false
}

@(private = "file", require_results)
_find_owning_workspace :: proc "contextless" (pkgs: []Workspace_Pkg, abs_path: string) -> int {
	best_idx := 0
	best_len := -1
	for &pkg, pi in pkgs {
		d := pkg.dir
		if len(d) > best_len && _is_under_dir(abs_path, d) {
			best_len = len(d)
			best_idx = pi
		}
	}
	return best_idx
}

@(private = "file", require_results)
_is_under_dir :: proc "contextless" (path: string, dir: string) -> bool {
	if len(dir) == 0 || len(path) <= len(dir) {
		return false
	}
	if dir == "/" {
		return path[0] == '/'
	}
	return path[:len(dir)] == dir && path[len(dir)] == '/'
}

@(private = "file", require_results)
_compute_pkg_rel_path :: proc "contextless" (pkg_dir: string, abs_path: string) -> string {
	if _is_under_dir(abs_path, pkg_dir) {
		if pkg_dir == "/" {
			return abs_path[1:]
		}
		return abs_path[len(pkg_dir) + 1:]
	}
	return abs_path
}

@(private = "file", require_results)
_any_unused_rule_enabled :: proc "contextless" (rules: ^lint_core.Rule_Config) -> bool {
	return lint_core.rule_enabled(rules, .Unused_Files) ||
		lint_core.rule_enabled(rules, .Unused_Exports) ||
		lint_core.rule_enabled(rules, .Unused_Types) ||
		lint_core.rule_enabled(rules, .Unused_Dependencies) ||
		lint_core.rule_enabled(rules, .Unused_Unlisted_Dependencies) ||
		lint_core.rule_enabled(rules, .Unused_Binaries) ||
		lint_core.rule_enabled(rules, .Unused_Duplicate_Exports) ||
		lint_core.rule_enabled(rules, .Unused_Unresolved_Imports)
}
