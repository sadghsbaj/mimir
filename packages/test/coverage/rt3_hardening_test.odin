#+vet explicit-allocators
package test_coverage

import "core:os"
import "core:testing"

@(test)
test_rt3_istanbul_coverage_file_size_cap :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-rt3-cov-cap-*", alloc)
	testing.expect_value(t, terr, nil)
	if terr != nil {
		return
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	huge_path, jerr := os.join_path({tmp_dir, "coverage-final.json"}, alloc)
	testing.expect_value(t, jerr, nil)
	defer delete(huge_path, alloc)

	// Create a sparse 65 MiB file (> MAX_COVERAGE_FILE_BYTES = 64 MiB) using 0 real disk blocks.
	f, oerr := os.open(huge_path, {.Write, .Create, .Trunc})
	testing.expect_value(t, oerr, nil)
	if oerr != nil {
		return
	}
	trunc_err := os.truncate(f, i64(MAX_COVERAGE_FILE_BYTES) + 1024)
	_ = os.close(f)
	testing.expect_value(t, trunc_err, nil)

	rep, err := parse_istanbul_coverage_file(huge_path, tmp_dir, .Vitest_Istanbul, alloc)
	defer coverage_report_destroy(&rep)
	testing.expect_value(t, err, Coverage_Error.IO_Error)
}
