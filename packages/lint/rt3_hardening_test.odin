#+vet explicit-allocators
package lint

import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_rt3_lint_atomic_write_preserves_mode_and_cleans_temp :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-rt3-lint-atomic-*", alloc)
	testing.expect_value(t, terr, nil)
	if terr != nil {
		return
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	target_path, jerr := os.join_path({tmp_dir, "sample.ts"}, alloc)
	testing.expect_value(t, jerr, nil)
	defer delete(target_path, alloc)

	orig_perm := os.Permissions{.Read_User, .Write_User, .Execute_User, .Read_Group}
	testing.expect_value(t, os.write_entire_file(target_path, "const a = 1;\n", orig_perm), nil)
	_ = os.chmod(target_path, orig_perm)

	werr := _lint_atomic_write_file(target_path, "const a = 2;\n", alloc)
	testing.expect_value(t, werr, nil)

	got, rerr := os.read_entire_file(target_path, alloc)
	testing.expect_value(t, rerr, nil)
	defer delete(got, alloc)
	testing.expect_value(t, string(got), "const a = 2;\n")

	fi, serr := os.stat(target_path, alloc)
	testing.expect_value(t, serr, nil)
	if serr == nil {
		testing.expect_value(t, fi.mode & {.Read_User, .Write_User, .Execute_User, .Read_Group}, orig_perm)
		os.file_info_delete(fi, alloc)
	}

	// Ensure zero lingering .mimir-lint-fix-*.tmp sibling files.
	entries, derr := os.read_all_directory_by_path(tmp_dir, alloc)
	testing.expect_value(t, derr, nil)
	tmp_count := 0
	for e in entries {
		if strings.has_prefix(e.name, ".mimir-lint-fix-") {
			tmp_count += 1
		}
	}
	os.file_info_slice_delete(entries, alloc)
	testing.expect_value(t, tmp_count, 0)

	// Writing into a non-existent directory fails cleanly without corrupting anything.
	bad_path, berr := os.join_path({tmp_dir, "no-such-dir", "file.ts"}, alloc)
	testing.expect_value(t, berr, nil)
	defer delete(bad_path, alloc)
	testing.expect(t, _lint_atomic_write_file(bad_path, "x", alloc) != nil)
}

@(test)
test_rt3_lint_rejects_oversized_file_before_read :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-rt3-lint-cap-*", alloc)
	testing.expect_value(t, terr, nil)
	if terr != nil {
		return
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	huge_path, jerr := os.join_path({tmp_dir, "huge.ts"}, alloc)
	testing.expect_value(t, jerr, nil)
	defer delete(huge_path, alloc)

	// Sparse 33 MiB file (> MAX_FMT_LINT_FILE_BYTES = 32 MiB) using 0 disk blocks.
	f, oerr := os.open(huge_path, {.Write, .Create, .Trunc})
	testing.expect_value(t, oerr, nil)
	if oerr != nil {
		return
	}
	trunc_err := os.truncate(f, i64(MAX_FMT_LINT_FILE_BYTES) + 1024)
	_ = os.close(f)
	testing.expect_value(t, trunc_err, nil)

	targets := [1]Workspace_Target{{
		abs_path = huge_path,
		rel_path = "huge.ts",
		dialect  = .TS,
		opts     = {},
	}}
	res := lint_workspace(
		Workspace_Lint_Options{
			project_root = tmp_dir,
			targets      = targets[:],
			threads      = 1,
		},
		alloc,
	)
	defer workspace_lint_result_destroy(&res)

	testing.expect_value(t, len(res.files), 1)
	testing.expect(t, res.files[0].has_io_error)
	testing.expect(t, strings.contains(res.files[0].read_err, "32 MiB"))
}
