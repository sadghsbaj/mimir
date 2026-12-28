#+vet explicit-allocators
package mimir_workspace

import "core:os"
import "core:testing"

@(private = "file")
_make_temp_workspace :: proc(t: ^testing.T, prefix: string) -> string {
	dir, err := os.make_directory_temp("", prefix, context.allocator)
	testing.expect_value(t, err, nil)
	return dir
}

@(private = "file")
_write_temp_file :: proc(t: ^testing.T, root: string, rel: string, content: string) {
	full, jerr := os.join_path({root, rel}, context.allocator)
	testing.expect_value(t, jerr, nil)
	defer delete(full, context.allocator)

	parent := os.dir(full)
	if len(parent) > 0 && !os.exists(parent) {
		testing.expect_value(t, os.make_directory_all(parent), nil)
	}
	testing.expect_value(t, os.write_entire_file(full, content), nil)
}

@(test)
test_is_within_or_eq_canonical_boundaries :: proc(t: ^testing.T) {
	testing.expect(t, is_within_or_eq_canonical("/repo", "/repo"))
	testing.expect(t, is_within_or_eq_canonical("/repo/", "/repo"))
	testing.expect(t, is_within_or_eq_canonical("/repo", "/repo/"))
	testing.expect(t, is_within_or_eq_canonical("/repo/apps/desktop/frontend", "/repo"))
	testing.expect(t, is_within_or_eq_canonical("/tmp/foo", "/"))
	testing.expect(t, is_within_or_eq_canonical("/", "/"))

	// Sibling prefix collision MUST be rejected!
	testing.expect(t, !is_within_or_eq_canonical("/repo-evil", "/repo"))
	testing.expect(t, !is_within_or_eq_canonical("/repo-evil/sub", "/repo"))
	testing.expect(t, !is_within_or_eq_canonical("/rep", "/repo"))
	testing.expect(t, !is_within_or_eq_canonical("", "/repo"))
	testing.expect(t, !is_within_or_eq_canonical("/repo", ""))
}

@(test)
test_confine_subdir_in_root_security :: proc(t: ^testing.T) {
	alloc := context.allocator

	outer := _make_temp_workspace(t, "mimir-pkg-confine-")
	defer {
		_ = os.remove_all(outer)
		delete(outer, alloc)
	}

	_write_temp_file(t, outer, "repo/apps/desktop/frontend/package.json", `{"name":"fe"}`)
	_write_temp_file(t, outer, "repo/file.txt", "hello")
	_write_temp_file(t, outer, "repo-evil/apps/package.json", `{"name":"evil"}`)
	_write_temp_file(t, outer, "outside/package.json", `{"name":"out"}`)

	repo_root, r_err := os.join_path({outer, "repo"}, alloc)
	testing.expect_value(t, r_err, nil)
	defer delete(repo_root, alloc)

	canon_repo, cr_ok := _pkg_resolve_realpath(repo_root, alloc)
	testing.expect(t, cr_ok)
	defer delete(canon_repo, alloc)

	// Valid relative subdir.
	sub1, ok1 := confine_subdir_in_root(repo_root, "apps/desktop/frontend", alloc)
	testing.expect(t, ok1)
	defer delete(sub1, alloc)
	expected_fe, fe_err := os.join_path({canon_repo, "apps", "desktop", "frontend"}, alloc)
	testing.expect_value(t, fe_err, nil)
	defer delete(expected_fe, alloc)
	testing.expect_value(t, sub1, expected_fe)

	// Valid "." -> resolves to canonical root.
	sub_dot, ok_dot := confine_subdir_in_root(repo_root, ".", alloc)
	testing.expect(t, ok_dot)
	defer delete(sub_dot, alloc)
	testing.expect_value(t, sub_dot, canon_repo)

	// Valid absolute path inside root.
	sub_abs, ok_abs := confine_subdir_in_root(repo_root, expected_fe, alloc)
	testing.expect(t, ok_abs)
	defer delete(sub_abs, alloc)
	testing.expect_value(t, sub_abs, expected_fe)

	// Reject empty, NUL, `..`, non-dir file, nonexistent, and sibling prefix `/repo-evil`.
	if d, ok := confine_subdir_in_root(repo_root, "", alloc); ok {
		delete(d, alloc)
		testing.fail(t)
	}
	if d, ok := confine_subdir_in_root(repo_root, "apps/\x00desktop", alloc); ok {
		delete(d, alloc)
		testing.fail(t)
	}
	if d, ok := confine_subdir_in_root(repo_root, "../outside", alloc); ok {
		delete(d, alloc)
		testing.fail(t)
	}
	if d, ok := confine_subdir_in_root(repo_root, "apps/../../outside", alloc); ok {
		delete(d, alloc)
		testing.fail(t)
	}
	if d, ok := confine_subdir_in_root(repo_root, "file.txt", alloc); ok {
		delete(d, alloc)
		testing.fail(t)
	}
	if d, ok := confine_subdir_in_root(repo_root, "does-not-exist", alloc); ok {
		delete(d, alloc)
		testing.fail(t)
	}

	evil_dir, ev_err := os.join_path({outer, "repo-evil", "apps"}, alloc)
	testing.expect_value(t, ev_err, nil)
	defer delete(evil_dir, alloc)
	if d, ok := confine_subdir_in_root(repo_root, evil_dir, alloc); ok {
		delete(d, alloc)
		testing.fail(t)
	}

	// Reject escaping symlink `repo/apps/evil -> outer/outside`.
	when ODIN_OS == .Linux || ODIN_OS == .Darwin {
		outside_dir, o_err := os.join_path({outer, "outside"}, alloc)
		testing.expect_value(t, o_err, nil)
		defer delete(outside_dir, alloc)

		evil_link, el_err := os.join_path({repo_root, "apps", "evil"}, alloc)
		testing.expect_value(t, el_err, nil)
		defer delete(evil_link, alloc)
		testing.expect_value(t, os.symlink(outside_dir, evil_link), nil)

		if d, ok := confine_subdir_in_root(repo_root, "apps/evil", alloc); ok {
			delete(d, alloc)
			testing.fail(t)
		}
	}
}

@(test)
test_discover_owning_package_root_boundaries_and_security :: proc(t: ^testing.T) {
	alloc := context.allocator

	outer := _make_temp_workspace(t, "mimir-pkg-owner-")
	defer {
		_ = os.remove_all(outer)
		delete(outer, alloc)
	}

	// Outer parent has a package.json — MUST NEVER be escaped to from inside `repo`!
	_write_temp_file(t, outer, "package.json", `{"name":"outer-parent"}`)
	_write_temp_file(t, outer, "outside/package.json", `{"name":"outside"}`)
	_write_temp_file(t, outer, "outside/src/x.ts", "export const x = 1;\n")

	// Repo has NO root package.json; only `apps/desktop/frontend/package.json` and a bare `crates/` dir.
	_write_temp_file(t, outer, "repo/mimir.toml", "[workspace]\n")
	_write_temp_file(t, outer, "repo/apps/desktop/frontend/package.json", `{"name":"fe"}`)
	_write_temp_file(t, outer, "repo/apps/desktop/frontend/src/app.ts", "export const a = 1;\n")
	_write_temp_file(t, outer, "repo/crates/core/src/lib.rs", "pub fn f() {}\n")

	// Nested subproject with `mimir.toml` and NO `package.json`, inside a repo that ALSO has a parent package.json.
	_write_temp_file(t, outer, "repo/apps/desktop/frontend/nested_sub/mimir.toml", "[workspace]\n")
	_write_temp_file(t, outer, "repo/apps/desktop/frontend/nested_sub/src/z.ts", "export const z = 1;\n")

	repo_root, r_err := os.join_path({outer, "repo"}, alloc)
	testing.expect_value(t, r_err, nil)
	defer delete(repo_root, alloc)

	canon_repo, cr_ok := _pkg_resolve_realpath(repo_root, alloc)
	testing.expect(t, cr_ok)
	defer delete(canon_repo, alloc)

	// 1. File under `apps/desktop/frontend/src/app.ts` resolves to `apps/desktop/frontend`.
	app_ts, a_err := os.join_path({repo_root, "apps", "desktop", "frontend", "src", "app.ts"}, alloc)
	testing.expect_value(t, a_err, nil)
	defer delete(app_ts, alloc)

	pkg1, found1 := discover_owning_package_root(app_ts, repo_root, alloc)
	testing.expect(t, found1)
	defer delete(pkg1, alloc)
	expected_fe, fe_err := os.join_path({canon_repo, "apps", "desktop", "frontend"}, alloc)
	testing.expect_value(t, fe_err, nil)
	defer delete(expected_fe, alloc)
	testing.expect_value(t, pkg1, expected_fe)

	// 2. File in `crates/core/src/lib.rs` MUST NOT escape up to `outer/package.json`!
	lib_rs, l_err := os.join_path({repo_root, "crates", "core", "src", "lib.rs"}, alloc)
	testing.expect_value(t, l_err, nil)
	defer delete(lib_rs, alloc)
	if p, ok := discover_owning_package_root(lib_rs, repo_root, alloc); ok {
		delete(p, alloc)
		testing.fail(t)
	}

	// 3. Nested `mimir.toml` guard: `nested_sub/src/z.ts` MUST NOT cross above `nested_sub/mimir.toml`
	//    to pick up `apps/desktop/frontend/package.json`!
	nested_z, nz_err := os.join_path({repo_root, "apps", "desktop", "frontend", "nested_sub", "src", "z.ts"}, alloc)
	testing.expect_value(t, nz_err, nil)
	defer delete(nested_z, alloc)
	if p, ok := discover_owning_package_root(nested_z, repo_root, alloc); ok {
		delete(p, alloc)
		testing.fail(t)
	}

	// 4. Escaping symlink inside repo MUST be rejected!
	when ODIN_OS == .Linux || ODIN_OS == .Darwin {
		outside_dir, o_err := os.join_path({outer, "outside"}, alloc)
		testing.expect_value(t, o_err, nil)
		defer delete(outside_dir, alloc)

		evil_link, el_err := os.join_path({repo_root, "apps", "evil"}, alloc)
		testing.expect_value(t, el_err, nil)
		defer delete(evil_link, alloc)
		testing.expect_value(t, os.symlink(outside_dir, evil_link), nil)

		evil_file, ef_err := os.join_path({evil_link, "src", "x.ts"}, alloc)
		testing.expect_value(t, ef_err, nil)
		defer delete(evil_file, alloc)
		if p, ok := discover_owning_package_root(evil_file, repo_root, alloc); ok {
			delete(p, alloc)
			testing.fail(t)
		}

		// Symlinked `package.json` pointing outside MUST be ignored (stat_do_not_follow_links).
		outside_pj, opj_err := os.join_path({outside_dir, "package.json"}, alloc)
		testing.expect_value(t, opj_err, nil)
		defer delete(outside_pj, alloc)

		sym_pj, spj_err := os.join_path({repo_root, "crates", "core", "package.json"}, alloc)
		testing.expect_value(t, spj_err, nil)
		defer delete(sym_pj, alloc)
		testing.expect_value(t, os.symlink(outside_pj, sym_pj), nil)

		if p, ok := discover_owning_package_root(lib_rs, repo_root, alloc); ok {
			delete(p, alloc)
			testing.fail(t)
		}
	}
}

@(test)
test_discover_workspace_package_roots_polyglot_and_nested :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Single polyglot package with both `apps/desktop/frontend/**` AND `apps/desktop/frontend/src/**`.
	{
		root := _make_temp_workspace(t, "mimir-pkg-poly1-")
		defer {
			_ = os.remove_all(root)
			delete(root, alloc)
		}

		_write_temp_file(t, root, "mimir.toml", "[workspace]\n")
		_write_temp_file(t, root, "apps/desktop/frontend/package.json", `{"name":"fe"}`)
		_write_temp_file(t, root, "apps/desktop/frontend/src/index.ts", "export const a = 1;\n")
		_write_temp_file(t, root, "crates/core/src/lib.rs", "pub fn x() {}\n")

		canon_root, ok_r := _pkg_resolve_realpath(root, alloc)
		testing.expect(t, ok_r)
		defer delete(canon_root, alloc)
		expected_fe, fe_err := os.join_path({canon_root, "apps", "desktop", "frontend"}, alloc)
		testing.expect_value(t, fe_err, nil)
		defer delete(expected_fe, alloc)

		for globs in ([][]string{
			{"apps/desktop/frontend/**"},
			{"apps/desktop/frontend/src/**"},
		}) {
			pkgs, ok := discover_workspace_package_roots(root, globs, {"node_modules/**"}, false, alloc)
			testing.expect(t, ok)
			defer {
				for p in pkgs {
					delete(p, alloc)
				}
				delete(pkgs, alloc)
			}
			testing.expect_value(t, len(pkgs), 1)
			if len(pkgs) == 1 {
				testing.expect_value(t, pkgs[0], expected_fe)
			}
		}
	}

	// 2. Empty/config-only polyglot package (`apps/desktop/frontend/package.json`, no files in `src/`).
	{
		root := _make_temp_workspace(t, "mimir-pkg-empty-")
		defer {
			_ = os.remove_all(root)
			delete(root, alloc)
		}

		_write_temp_file(t, root, "apps/desktop/frontend/package.json", `{"name":"fe"}`)

		canon_root, ok_r := _pkg_resolve_realpath(root, alloc)
		testing.expect(t, ok_r)
		defer delete(canon_root, alloc)
		expected_fe, fe_err := os.join_path({canon_root, "apps", "desktop", "frontend"}, alloc)
		testing.expect_value(t, fe_err, nil)
		defer delete(expected_fe, alloc)

		pkgs, ok := discover_workspace_package_roots(root, {"apps/desktop/frontend/src/**"}, nil, false, alloc)
		testing.expect(t, ok)
		defer {
			for p in pkgs {
				delete(p, alloc)
			}
			delete(pkgs, alloc)
		}
		testing.expect_value(t, len(pkgs), 1)
		if len(pkgs) == 1 {
			testing.expect_value(t, pkgs[0], expected_fe)
		}
	}

	// 3. Two independent polyglot packages (`apps/desktop/frontend/` + `apps/admin/`) + nested `mimir.toml` skipped!
	{
		root := _make_temp_workspace(t, "mimir-pkg-poly2-")
		defer {
			_ = os.remove_all(root)
			delete(root, alloc)
		}

		_write_temp_file(t, root, "mimir.toml", "[workspace]\n")
		_write_temp_file(t, root, "apps/desktop/frontend/package.json", `{"name":"fe"}`)
		_write_temp_file(t, root, "apps/desktop/frontend/src/a.ts", "export const a = 1;\n")
		_write_temp_file(t, root, "apps/admin/package.json", `{"name":"admin"}`)
		_write_temp_file(t, root, "apps/admin/src/b.ts", "export const b = 2;\n")
		// Nested standalone subproject with its own `mimir.toml`: MUST be skipped!
		_write_temp_file(t, root, "apps/nested/mimir.toml", "[workspace]\n")
		_write_temp_file(t, root, "apps/nested/package.json", `{"name":"nested"}`)
		_write_temp_file(t, root, "apps/nested/src/c.ts", "export const c = 3;\n")

		canon_root, ok_r := _pkg_resolve_realpath(root, alloc)
		testing.expect(t, ok_r)
		defer delete(canon_root, alloc)
		exp_admin, ea_err := os.join_path({canon_root, "apps", "admin"}, alloc)
		testing.expect_value(t, ea_err, nil)
		defer delete(exp_admin, alloc)
		exp_fe, ef_err := os.join_path({canon_root, "apps", "desktop", "frontend"}, alloc)
		testing.expect_value(t, ef_err, nil)
		defer delete(exp_fe, alloc)

		pkgs, ok := discover_workspace_package_roots(root, {"apps/**"}, nil, false, alloc)
		testing.expect(t, ok)
		defer {
			for p in pkgs {
				delete(p, alloc)
			}
			delete(pkgs, alloc)
		}
		testing.expect_value(t, len(pkgs), 2)
		if len(pkgs) == 2 {
			// Sorted deterministically!
			testing.expect_value(t, pkgs[0], exp_admin)
			testing.expect_value(t, pkgs[1], exp_fe)
		}
	}

	// 4. Classic root package (`package.json` at project root).
	{
		root := _make_temp_workspace(t, "mimir-pkg-classic-")
		defer {
			_ = os.remove_all(root)
			delete(root, alloc)
		}

		_write_temp_file(t, root, "package.json", `{"name":"classic"}`)
		_write_temp_file(t, root, "src/index.ts", "export const x = 1;\n")

		canon_root, ok_r := _pkg_resolve_realpath(root, alloc)
		testing.expect(t, ok_r)
		defer delete(canon_root, alloc)

		pkgs, ok := discover_workspace_package_roots(root, {"src/**"}, nil, false, alloc)
		testing.expect(t, ok)
		defer {
			for p in pkgs {
				delete(p, alloc)
			}
			delete(pkgs, alloc)
		}
		testing.expect_value(t, len(pkgs), 1)
		if len(pkgs) == 1 {
			testing.expect_value(t, pkgs[0], canon_root)
		}
	}
}

@(test)
test_rebase_rel_path_to_pkg :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Subpackage rebasing.
	r1, ok1 := rebase_rel_path_to_pkg("/repo", "/repo/apps/desktop/frontend", "apps/desktop/frontend/src/a.test.ts", alloc)
	testing.expect(t, ok1)
	defer delete(r1, alloc)
	testing.expect_value(t, r1, "src/a.test.ts")

	// Leading `./` normalization.
	r2, ok2 := rebase_rel_path_to_pkg("/repo", "/repo/apps/desktop/frontend", "./apps/desktop/frontend/src/a.test.ts", alloc)
	testing.expect(t, ok2)
	defer delete(r2, alloc)
	testing.expect_value(t, r2, "src/a.test.ts")

	// Root package identity rebasing.
	r3, ok3 := rebase_rel_path_to_pkg("/repo", "/repo", "src/a.test.ts", alloc)
	testing.expect(t, ok3)
	defer delete(r3, alloc)
	testing.expect_value(t, r3, "src/a.test.ts")

	// Reject sibling prefix collision & unrelated package & traversal.
	if s, ok := rebase_rel_path_to_pkg("/repo", "/repo/apps/desktop/frontend", "apps/desktop/frontend-evil/src/a.ts", alloc); ok {
		delete(s, alloc)
		testing.fail(t)
	}
	if s, ok := rebase_rel_path_to_pkg("/repo", "/repo/apps/desktop/frontend", "apps/admin/src/a.ts", alloc); ok {
		delete(s, alloc)
		testing.fail(t)
	}
	if s, ok := rebase_rel_path_to_pkg("/repo", "/repo/apps/desktop/frontend", "apps/desktop/frontend/../secret.ts", alloc); ok {
		delete(s, alloc)
		testing.fail(t)
	}
	if s, ok := rebase_rel_path_to_pkg("/repo", "/repo-evil/pkg", "src/a.ts", alloc); ok {
		delete(s, alloc)
		testing.fail(t)
	}
}
