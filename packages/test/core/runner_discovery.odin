#+vet explicit-allocators
package test_core

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "mimir:arena"
import json "../../json"

@(private = "file")
_MAX_ANCESTOR_WALK :: 64

@(private = "file")
g_sandbox_seq: u64 = 0

// Ephemeral per-run sandbox directory holding stdout/stderr logs and runner reports.
Run_Sandbox :: struct {
	base_dir:           string,
	run_dir:            string,
	stdout_log:         string,
	stderr_log:         string,
	report_path:        string,
	used_temp_fallback: bool,
	keep:               bool,
	_alloc:             mem.Allocator,
}

// Zero-shell deterministic runner discovery:
// 1. Explicit `opts.runner_cmd`
// 2. `.Node` -> `node --test`
// 3. Walk upward from `project_root` for `node_modules/.bin/vitest`
// 4. Fallback `pnpm exec vitest` / `npm exec -- vitest` / `bunx vitest` if `package.json` references `vitest`
// 5. Else `.Runner_Not_Found` with actionable static hint (zero heap ownership on error).
@(require_results)
discover_runner :: proc(opts: Run_Options, alloc: mem.Allocator) -> (spec: Runner_Spec, err: Discovery_Error) {
	if len(opts.project_root) == 0 || !os.is_directory(opts.project_root) {
		return Runner_Spec{
			hint = "project_root does not exist or is not a directory",
		}, .Invalid_Root
	}

	clean_root, clean_ok := _canonicalize_path_alloc(opts.project_root, alloc)
	if !clean_ok {
		return Runner_Spec{hint = "out of memory normalizing project_root"}, .OOM
	}
	defer delete(clean_root, alloc)

	// 1. Explicit runner command override (P1-5: Custom with empty runner_cmd must NOT fall back to Vitest).
	if len(opts.runner_cmd) > 0 {
		kind := opts.runner_kind if opts.runner_kind != .Auto else .Custom
		cov := detect_installed_coverage_provider(clean_root, alloc)
		return _build_runner_spec(
			kind,
			opts.runner_cmd,
			opts.runner_cmd[0],
			clean_root,
			"",
			cov,
			alloc,
		)
	}
	if opts.runner_kind == .Custom {
		return Runner_Spec{
			kind = .Custom,
			hint = "runner_kind is Custom but runner_cmd is empty; pass --runner-cmd",
		}, .Runner_Not_Found
	}

	// 2. Native `node --test` mode.
	if opts.runner_kind == .Node {
		node_bin, node_ok := _resolve_executable_path("node", clean_root, alloc)
		if !node_ok {
			return Runner_Spec{
				kind = .Node,
				hint = "node executable not found on PATH; install Node.js or pass --runner-cmd",
			}, .Runner_Not_Found
		}
		defer delete(node_bin, alloc)
		argv := [2]string{node_bin, "--test"}
		return _build_runner_spec(.Node, argv[:], "node --test", clean_root, "", .Mimir_V8, alloc)
	}

	// 3. Walk upward for local `node_modules/.bin/vitest` (zero shell, zero package-manager overhead).
	cov_provider := detect_installed_coverage_provider(clean_root, alloc)
	if vitest_bin, found := _walk_up_for_vitest_bin(clean_root, alloc); found {
		defer delete(vitest_bin, alloc)
		argv := [1]string{vitest_bin}
		return _build_runner_spec(.Vitest, argv[:], "vitest", clean_root, vitest_bin, cov_provider, alloc)
	}

	// 4. If `package.json` references `vitest`, fall back to `pnpm exec` / `npm exec` / `bunx`.
	if _package_json_references_vitest(clean_root, alloc) {
		if pm_argv, pm_name, pm_ok := _resolve_pkg_manager_vitest(clean_root, alloc); pm_ok {
			defer _free_string_slice(pm_argv, alloc)
			return _build_runner_spec(.Vitest, pm_argv, pm_name, clean_root, "", cov_provider, alloc)
		}
		return Runner_Spec{
			kind = .Vitest,
			hint = "vitest referenced in package.json but node_modules/.bin/vitest and pnpm/npm/bunx are unavailable; run package install",
		}, .Runner_Not_Found
	}

	return Runner_Spec{
		kind = opts.runner_kind,
		hint = "vitest not found; install vitest (e.g. pnpm add -D vitest) or pass --runner-cmd",
	}, .Runner_Not_Found
}

// Walks upward from `project_root` looking for installed `@vitest/coverage-v8` or
// `@vitest/coverage-istanbul` packages. Returns `.None` if neither is installed.
@(require_results)
detect_installed_coverage_provider :: proc(
	project_root: string,
	alloc: mem.Allocator,
) -> Coverage_Provider_Kind {
	if len(project_root) == 0 {
		return .None
	}
	cur, cerr := os.clean_path(project_root, alloc)
	if cerr != nil {
		return .None
	}
	defer delete(cur, alloc)

	for _ in 0 ..< _MAX_ANCESTOR_WALK {
		v8_pkg, v8_ok := _join_path_alloc(cur, "node_modules/@vitest/coverage-v8/package.json", alloc)
		if v8_ok {
			exists := os.is_file(v8_pkg)
			delete(v8_pkg, alloc)
			if exists {
				return .Vitest_V8
			}
		}

		ist_pkg, ist_ok := _join_path_alloc(cur, "node_modules/@vitest/coverage-istanbul/package.json", alloc)
		if ist_ok {
			exists := os.is_file(ist_pkg)
			delete(ist_pkg, alloc)
			if exists {
				return .Vitest_Istanbul
			}
		}

		parent := _parent_dir(cur)
		if len(parent) == 0 || parent == cur {
			break
		}
		next, nerr := strings.clone(parent, alloc)
		if nerr != .None {
			break
		}
		delete(cur, alloc)
		cur = next
	}
	return .None
}

// Checks whether a specific Vitest coverage provider package (`@vitest/coverage-v8` or
// `@vitest/coverage-istanbul`) is installed in `node_modules` walking upward from `project_root`.
// Returns true for `.Mimir_V8` (zero external dependencies) and false for `.None`.
@(require_results)
is_coverage_provider_installed :: proc(
	project_root: string,
	provider: Coverage_Provider_Kind,
	alloc: mem.Allocator,
) -> bool {
	if provider == .Mimir_V8 {
		return true
	}
	pkg_rel := ""
	switch provider {
	case .Vitest_V8:
		pkg_rel = "node_modules/@vitest/coverage-v8/package.json"
	case .Vitest_Istanbul:
		pkg_rel = "node_modules/@vitest/coverage-istanbul/package.json"
	case .None, .Mimir_V8:
		return false
	}
	if len(project_root) == 0 {
		return false
	}
	cur, cerr := os.clean_path(project_root, alloc)
	if cerr != nil {
		return false
	}
	defer delete(cur, alloc)

	for _ in 0 ..< _MAX_ANCESTOR_WALK {
		cand, jok := _join_path_alloc(cur, pkg_rel, alloc)
		if jok {
			exists := os.is_file(cand)
			delete(cand, alloc)
			if exists {
				return true
			}
		}
		parent := _parent_dir(cur)
		if len(parent) == 0 || parent == cur {
			break
		}
		next, nerr := strings.clone(parent, alloc)
		if nerr != .None {
			break
		}
		delete(cur, alloc)
		cur = next
	}
	return false
}

// Selects the effective coverage provider: explicit `preferred`, else installed Vitest
// provider (Path A), else zero-dep `Mimir_V8` (Path B).
@(require_results)
select_coverage_provider :: proc(
	project_root: string,
	preferred: Coverage_Provider_Kind,
	alloc: mem.Allocator,
) -> Coverage_Provider_Kind {
	if preferred != .None {
		return preferred
	}
	installed := detect_installed_coverage_provider(project_root, alloc)
	if installed != .None {
		return installed
	}
	return .Mimir_V8
}

// Creates an ephemeral sandbox directory `<cache_dir>/test/run-<pid>-<seq>/`:
// - Ensures `<cache_dir>/.gitignore` exists with exact `"*\n"`.
// - Falls back to `<os.temp_directory()>/mimir-test/` if `<cache_dir>` is read-only.
// - Sweeps dead-PID stale `run-<pid>-<seq>` directories before creating the new run dir.
@(require_results)
create_run_sandbox :: proc(
	cache_dir: string,
	project_root: string,
	alloc: mem.Allocator,
	keep: bool = false,
) -> (
	sb: Run_Sandbox,
	ok: bool,
) {
	effective_cache := ""
	owned_cache := false
	if len(cache_dir) > 0 {
		effective_cache = cache_dir
	} else if len(project_root) > 0 {
		joined, jok := _join_path_alloc(project_root, ".mimir/cache", alloc)
		if !jok {
			return {}, false
		}
		effective_cache = joined
		owned_cache = true
	}
	defer if owned_cache {
		delete(effective_cache, alloc)
	}

	base_dir := ""
	used_fallback := false

	if len(effective_cache) > 0 && _ensure_cache_dir_gitignore(effective_cache, alloc) {
		cand, cok := _join_path_alloc(effective_cache, "test", alloc)
		if cok {
			if _ensure_writable_dir(cand, alloc) {
				base_dir = cand
			} else {
				delete(cand, alloc)
			}
		}
	}

	if len(base_dir) == 0 {
		tmp_root, tmp_err := os.temp_directory(alloc)
		if tmp_err != nil || len(tmp_root) == 0 {
			if len(tmp_root) > 0 {
				delete(tmp_root, alloc)
			}
			return {}, false
		}
		defer delete(tmp_root, alloc)

		// P1-7: Scope fallback temp dir by EUID with 0o700 permissions on multi-user systems.
		uid := os.get_euid()
		uid_dir_name := fmt.aprintf("mimir-test-%d", uid, allocator = alloc) if uid >= 0 else strings.clone("mimir-test", alloc)
		defer delete(uid_dir_name, alloc)

		cand, cok := _join_path_alloc(tmp_root, uid_dir_name, alloc)
		if !cok {
			return {}, false
		}
		if !os.is_directory(cand) {
			if mk_err := os.make_directory_all(cand, os.perm(0o700)); mk_err != nil && !os.is_directory(cand) {
				delete(cand, alloc)
				return {}, false
			}
		}
		_ = os.chmod(cand, os.perm(0o700))
		if !_dir_is_writable(cand, alloc) {
			delete(cand, alloc)
			return {}, false
		}
		base_dir = cand
		used_fallback = true
	}

	// Best-effort cleanup of dead-PID run directories left by previous crashed runs.
	_ = sweep_stale_sandboxes(base_dir, alloc)

	pid := current_pid()
	seq := intrinsics.atomic_add_explicit(&g_sandbox_seq, 1, .Relaxed) + 1
	run_name := fmt.aprintf("run-%d-%d", pid, seq, allocator = alloc)
	defer delete(run_name, alloc)

	run_dir, rd_ok := _join_path_alloc(base_dir, run_name, alloc)
	if !rd_ok {
		delete(base_dir, alloc)
		return {}, false
	}

	if mk_err := os.make_directory_all(run_dir); mk_err != nil && !os.is_directory(run_dir) {
		delete(run_dir, alloc)
		delete(base_dir, alloc)
		return {}, false
	}

	stdout_log, s1 := _join_path_alloc(run_dir, "stdout.log", alloc)
	stderr_log, s2 := _join_path_alloc(run_dir, "stderr.log", alloc)
	report_path, s3 := _join_path_alloc(run_dir, "vitest-report.json", alloc)
	if !s1 || !s2 || !s3 {
		if s1 {
			delete(stdout_log, alloc)
		}
		if s2 {
			delete(stderr_log, alloc)
		}
		if s3 {
			delete(report_path, alloc)
		}
		_ = os.remove_all(run_dir)
		delete(run_dir, alloc)
		delete(base_dir, alloc)
		return {}, false
	}

	return Run_Sandbox{
		base_dir           = base_dir,
		run_dir            = run_dir,
		stdout_log         = stdout_log,
		stderr_log         = stderr_log,
		report_path        = report_path,
		used_temp_fallback = used_fallback,
		keep               = keep,
		_alloc             = alloc,
	}, true
}

// Removes the ephemeral `run_dir` (unless `sb.keep` is true) and frees all owned strings.
destroy_run_sandbox :: proc(sb: ^Run_Sandbox) {
	if sb == nil {
		return
	}
	if !sb.keep && len(sb.run_dir) > 0 {
		_ = os.remove_all(sb.run_dir)
	}
	if sb._alloc.procedure != nil {
		if len(sb.base_dir) > 0 {
			delete(sb.base_dir, sb._alloc)
		}
		if len(sb.run_dir) > 0 {
			delete(sb.run_dir, sb._alloc)
		}
		if len(sb.stdout_log) > 0 {
			delete(sb.stdout_log, sb._alloc)
		}
		if len(sb.stderr_log) > 0 {
			delete(sb.stderr_log, sb._alloc)
		}
		if len(sb.report_path) > 0 {
			delete(sb.report_path, sb._alloc)
		}
	}
	sb^ = {}
}

// Sweeps dead-PID `run-<pid>-<seq>` directories under `base_test_dir`.
// Live sibling PIDs (including current PID) are never touched.
sweep_stale_sandboxes :: proc(base_test_dir: string, alloc: mem.Allocator) -> int {
	if len(base_test_dir) == 0 || !os.is_directory(base_test_dir) {
		return 0
	}
	entries, err := os.read_directory_by_path(base_test_dir, -1, alloc)
	if err != nil {
		return 0
	}
	defer {
		for fi in entries {
			os.file_info_delete(fi, alloc)
		}
		delete(entries, alloc)
	}

	self_pid := current_pid()
	swept := 0
	for fi in entries {
		if fi.type != .Directory {
			continue
		}
		pid, parsed := _parse_sandbox_dir_pid(fi.name)
		if !parsed || pid <= 0 || pid == self_pid {
			continue
		}
		if pid_is_alive(pid) {
			continue
		}
		full_path, jok := _join_path_alloc(base_test_dir, fi.name, alloc)
		if !jok {
			continue
		}
		if os.remove_all(full_path) == nil {
			swept += 1
		}
		delete(full_path, alloc)
	}
	return swept
}

// =============================================================================
// Internal Helpers
// =============================================================================

@(private = "file", require_results)
_parse_sandbox_dir_pid :: proc(name: string) -> (pid: i64, ok: bool) {
	prefix :: "run-"
	if len(name) <= len(prefix) || name[:len(prefix)] != prefix {
		return 0, false
	}
	rest := name[len(prefix):]
	dash := -1
	for i in 0 ..< len(rest) {
		if rest[i] == '-' {
			dash = i
			break
		}
	}
	if dash <= 0 || dash + 1 >= len(rest) {
		return 0, false
	}
	val, v_ok := strconv.parse_i64_of_base(rest[:dash], 10)
	if !v_ok || val <= 0 {
		return 0, false
	}
	return val, true
}

@(private = "file", require_results)
_ensure_writable_dir :: proc(dir: string, alloc: mem.Allocator) -> bool {
	if !os.is_directory(dir) {
		if err := os.make_directory_all(dir); err != nil && !os.is_directory(dir) {
			return false
		}
	}
	return _dir_is_writable(dir, alloc)
}

@(private = "file", require_results)
_ensure_cache_dir_gitignore :: proc(cache_dir: string, alloc: mem.Allocator) -> bool {
	if !_ensure_writable_dir(cache_dir, alloc) {
		return false
	}
	gi_path, ok := _join_path_alloc(cache_dir, ".gitignore", alloc)
	if !ok {
		return false
	}
	defer delete(gi_path, alloc)

	if !os.exists(gi_path) {
		if werr := os.write_entire_file(gi_path, "*\n"); werr != nil {
			if !os.exists(gi_path) {
				return false
			}
		}
	}
	return true
}

@(private = "file", require_results)
_parent_dir :: proc "contextless" (path: string) -> string {
	if len(path) == 0 || path == "/" {
		return ""
	}
	end := len(path)
	for end > 1 && path[end - 1] == '/' {
		end -= 1
	}
	for i := end - 1; i >= 0; i -= 1 {
		if path[i] == '/' {
			if i == 0 {
				return "/"
			}
			return path[:i]
		}
	}
	return ""
}

@(private = "file", require_results)
_walk_up_for_vitest_bin :: proc(root: string, alloc: mem.Allocator) -> (string, bool) {
	cur, cerr := strings.clone(root, alloc)
	if cerr != .None {
		return "", false
	}
	defer delete(cur, alloc)

	for _ in 0 ..< _MAX_ANCESTOR_WALK {
		cand, jok := _join_path_alloc(cur, "node_modules/.bin/vitest", alloc)
		if jok {
			if _is_executable_file(cand, alloc) {
				return cand, true
			}
			delete(cand, alloc)
		}
		parent := _parent_dir(cur)
		if len(parent) == 0 || parent == cur {
			break
		}
		next, nerr := strings.clone(parent, alloc)
		if nerr != .None {
			break
		}
		delete(cur, alloc)
		cur = next
	}
	return "", false
}

@(private = "file", require_results)
_package_json_references_vitest :: proc(root: string, alloc: mem.Allocator) -> bool {
	cur, cerr := strings.clone(root, alloc)
	if cerr != .None {
		return false
	}
	defer delete(cur, alloc)

	for _ in 0 ..< _MAX_ANCESTOR_WALK {
		pkg_path, jok := _join_path_alloc(cur, "package.json", alloc)
		if jok {
			if os.is_file(pkg_path) {
				found := _check_package_json_file_for_vitest(pkg_path, alloc)
				delete(pkg_path, alloc)
				if found {
					return true
				}
			} else {
				delete(pkg_path, alloc)
			}
		}
		parent := _parent_dir(cur)
		if len(parent) == 0 || parent == cur {
			break
		}
		next, nerr := strings.clone(parent, alloc)
		if nerr != .None {
			break
		}
		delete(cur, alloc)
		cur = next
	}
	return false
}

@(private = "file", require_results)
_check_package_json_file_for_vitest :: proc(pkg_path: string, alloc: mem.Allocator) -> bool {
	data, rerr := os.read_entire_file(pkg_path, alloc)
	if rerr != nil {
		return false
	}
	defer delete(data, alloc)

	a: arena.Arena
	if aerr := arena.init(&a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 512 * mem.Kilobyte,
		commit_size  = 64 * mem.Kilobyte,
	}); aerr != nil {
		return false
	}
	defer arena.destroy(&a)

	parsed := json.parse_string(&a, string(data), nil, json.Parse_Options{
		allow_lone_surrogates = true,
		max_depth             = 64,
	})
	if parsed.doc == nil || !parsed.doc.has_root {
		return false
	}
	root_obj, ok := json.value_object(&parsed.doc.root)
	if !ok {
		return false
	}

	dep_sections := [4]string{"devDependencies", "dependencies", "peerDependencies", "optionalDependencies"}
	for sec in dep_sections {
		if deps, dok := json.object_get_object(root_obj, sec); dok {
			if json.object_has_key(deps, "vitest") {
				return true
			}
		}
	}

	if scripts, sok := json.object_get_object(root_obj, "scripts"); sok {
		for &m in scripts.members {
			if s, ok_s := json.value_string(&m.value); ok_s {
				if strings.contains(s, "vitest") {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_has_ancestor_file :: proc(root: string, filename: string, alloc: mem.Allocator) -> bool {
	cur, cerr := strings.clone(root, alloc)
	if cerr != .None {
		return false
	}
	defer delete(cur, alloc)

	for _ in 0 ..< _MAX_ANCESTOR_WALK {
		cand, jok := _join_path_alloc(cur, filename, alloc)
		if jok {
			exists := os.is_file(cand)
			delete(cand, alloc)
			if exists {
				return true
			}
		}
		parent := _parent_dir(cur)
		if len(parent) == 0 || parent == cur {
			break
		}
		next, nerr := strings.clone(parent, alloc)
		if nerr != .None {
			break
		}
		delete(cur, alloc)
		cur = next
	}
	return false
}

@(private = "file", require_results)
_make_owned_argv :: proc(parts: []string, alloc: mem.Allocator) -> ([]string, bool) {
	out, err := make([]string, len(parts), alloc)
	if err != .None {
		return nil, false
	}
	for p, i in parts {
		c, cerr := strings.clone(p, alloc)
		if cerr != .None {
			for j in 0 ..< i {
				delete(out[j], alloc)
			}
			delete(out, alloc)
			return nil, false
		}
		out[i] = c
	}
	return out, true
}

@(private = "file", require_results)
_resolve_pkg_manager_vitest :: proc(
	root: string,
	alloc: mem.Allocator,
) -> (
	argv: []string,
	display: string,
	ok: bool,
) {
	try_pnpm := proc(root: string, alloc: mem.Allocator) -> ([]string, string, bool) {
		bin, found := _resolve_executable_path("pnpm", root, alloc)
		if !found {
			return nil, "", false
		}
		defer delete(bin, alloc)
		parts := [3]string{bin, "exec", "vitest"}
		out, ok_m := _make_owned_argv(parts[:], alloc)
		return out, "pnpm exec vitest", ok_m
	}
	try_yarn := proc(root: string, alloc: mem.Allocator) -> ([]string, string, bool) {
		bin, found := _resolve_executable_path("yarn", root, alloc)
		if !found {
			return nil, "", false
		}
		defer delete(bin, alloc)
		// `yarn vitest` works across both Yarn v1 (Classic) and Yarn v2+ (Berry) without auto-downloading.
		parts := [2]string{bin, "vitest"}
		out, ok_m := _make_owned_argv(parts[:], alloc)
		return out, "yarn vitest", ok_m
	}
	try_npm := proc(root: string, alloc: mem.Allocator) -> ([]string, string, bool) {
		bin, found := _resolve_executable_path("npm", root, alloc)
		if !found {
			return nil, "", false
		}
		defer delete(bin, alloc)
		// P1-5: `--no` prevents npm exec from downloading packages or prompting interactively.
		parts := [5]string{bin, "exec", "--no", "--", "vitest"}
		out, ok_m := _make_owned_argv(parts[:], alloc)
		return out, "npm exec --no -- vitest", ok_m
	}
	try_bunx := proc(root: string, alloc: mem.Allocator) -> ([]string, string, bool) {
		bin, found := _resolve_executable_path("bunx", root, alloc)
		if !found {
			return nil, "", false
		}
		defer delete(bin, alloc)
		// P1-5: `--no-install` prevents bunx from downloading packages from the network.
		parts := [3]string{bin, "--no-install", "vitest"}
		out, ok_m := _make_owned_argv(parts[:], alloc)
		return out, "bunx --no-install vitest", ok_m
	}

	// Lockfile hint first.
	if _has_ancestor_file(root, "pnpm-lock.yaml", alloc) {
		if a, d, ok_p := try_pnpm(root, alloc); ok_p {
			return a, d, true
		}
	}
	if _has_ancestor_file(root, "yarn.lock", alloc) {
		if a, d, ok_y := try_yarn(root, alloc); ok_y {
			return a, d, true
		}
	}
	if _has_ancestor_file(root, "bun.lock", alloc) || _has_ancestor_file(root, "bun.lockb", alloc) {
		if a, d, ok_b := try_bunx(root, alloc); ok_b {
			return a, d, true
		}
	}
	if _has_ancestor_file(root, "package-lock.json", alloc) {
		if a, d, ok_n := try_npm(root, alloc); ok_n {
			return a, d, true
		}
	}

	// Deterministic fallback order: pnpm -> yarn -> npm -> bunx.
	if a, d, ok_p := try_pnpm(root, alloc); ok_p {
		return a, d, true
	}
	if a, d, ok_y := try_yarn(root, alloc); ok_y {
		return a, d, true
	}
	if a, d, ok_n := try_npm(root, alloc); ok_n {
		return a, d, true
	}
	if a, d, ok_b := try_bunx(root, alloc); ok_b {
		return a, d, true
	}
	return nil, "", false
}

@(private = "file", require_results)
_build_runner_spec :: proc(
	kind: Runner_Kind,
	argv: []string,
	display_name: string,
	project_root: string,
	vitest_bin_path: string,
	cov_provider: Coverage_Provider_Kind,
	alloc: mem.Allocator,
) -> (
	spec: Runner_Spec,
	err: Discovery_Error,
) {
	a, nerr := new(arena.Arena, alloc)
	if nerr != .None {
		return {}, .OOM
	}
	if aerr := arena.init(a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 64 * mem.Kilobyte,
		commit_size  = 16 * mem.Kilobyte,
	}); aerr != nil {
		free(a, alloc)
		return {}, .OOM
	}

	args_slice, sl_err := arena.alloc_slice(a, string, len(argv))
	if sl_err != nil {
		arena.destroy(a)
		free(a, alloc)
		return {}, .OOM
	}
	for arg, i in argv {
		s, serr := arena.alloc_string(a, arg)
		if serr != nil {
			arena.destroy(a)
			free(a, alloc)
			return {}, .OOM
		}
		args_slice[i] = s
	}

	disp, e1 := arena.alloc_string(a, display_name)
	root_s, e2 := arena.alloc_string(a, project_root)
	vbin_s, e3 := arena.alloc_string(a, vitest_bin_path)
	if e1 != nil || e2 != nil || e3 != nil {
		arena.destroy(a)
		free(a, alloc)
		return {}, .OOM
	}

	return Runner_Spec{
		kind              = kind,
		argv              = args_slice,
		display_name      = disp,
		project_root      = root_s,
		vitest_bin_path   = vbin_s,
		coverage_provider = cov_provider,
		_arena            = a,
		_alloc            = alloc,
	}, .None
}
