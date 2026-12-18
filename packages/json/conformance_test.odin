package mimir_json

import "core:log"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"

@(private = "file")
find_json_test_suite_dir :: proc() -> (string, bool) {
	candidates := [?]string{
		"references/json-test-suite/test_parsing",
		"../../references/json-test-suite/test_parsing",
		"../../../references/json-test-suite/test_parsing",
	}
	for c in candidates {
		if os.exists(c) {
			return c, true
		}
	}
	return "", false
}

@(test)
test_json_test_suite_conformance :: proc(t: ^testing.T) {
	suite_dir, found := find_json_test_suite_dir()
	if !found {
		log.warn("JSONTestSuite directory not found; skipping conformance test")
		return
	}

	infos, dir_err := os.read_all_directory_by_path(suite_dir, context.allocator)
	testing.expectf(t, dir_err == nil, "failed to read JSONTestSuite directory %q: %v", suite_dir, dir_err)
	if dir_err != nil {
		return
	}
	defer os.file_info_slice_delete(infos, context.allocator)

	// Sort deterministically by filename.
	slice.sort_by(infos, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})

	a: arena.Arena
	arena_err := arena.init(&a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 128 * mem.Kilobyte,
	})
	testing.expect_value(t, arena_err, nil)
	defer arena.destroy(&a)

	y_total, y_pass: int
	n_total, n_pass: int
	i_total, i_safe, i_accepted, i_rejected: int

	for info in infos {
		if info.type != .Regular || !strings.has_suffix(info.name, ".json") {
			continue
		}

		data, read_err := os.read_entire_file(info.fullpath, context.allocator)
		testing.expectf(t, read_err == nil, "failed to read %q: %v", info.fullpath, read_err)
		if read_err != nil {
			continue
		}
		defer delete(data, context.allocator)

		arena.reset(&a)
		bag: diag.Diag_Bag
		bag_err := diag.bag_init(&bag, {}, arena.allocator(&a))
		testing.expect_value(t, bag_err, mem.Allocator_Error.None)

		res := parse_string(&a, string(data), &bag, JSON_OPTIONS_STRICT)

		if strings.has_prefix(info.name, "y_") {
			y_total += 1
			if !res.has_errors && res.doc != nil && res.doc.has_root && len(bag.items) == 0 {
				y_pass += 1
			} else {
				log.errorf(
					"JSONTestSuite FAIL (expected accept): %s (has_errors=%v, diags=%d, first=%v)",
					info.name,
					res.has_errors,
					len(bag.items),
					bag.items[0].tag if len(bag.items) > 0 else "",
				)
			}
		} else if strings.has_prefix(info.name, "n_") {
			n_total += 1
			if res.has_errors && len(bag.items) > 0 {
				n_pass += 1
			} else {
				log.errorf(
					"JSONTestSuite FAIL (expected reject): %s (has_errors=%v, diags=%d)",
					info.name,
					res.has_errors,
					len(bag.items),
				)
			}
		} else if strings.has_prefix(info.name, "i_") {
			i_total += 1
			// Implementation-defined: must never crash, panic, OOM, or leak; either clean accept or clean reject.
			if !res.oom_hit {
				i_safe += 1
			}
			if res.has_errors {
				i_rejected += 1
			} else {
				i_accepted += 1
			}
		}
	}

	log.infof(
		"JSONTestSuite results: y=%d/%d, n=%d/%d, i=%d/%d safe (accepted=%d, rejected=%d)",
		y_pass, y_total,
		n_pass, n_total,
		i_safe, i_total,
		i_accepted, i_rejected,
	)

	testing.expect_value(t, y_total, 95)
	testing.expect_value(t, y_pass, y_total)
	testing.expect_value(t, n_total, 188)
	testing.expect_value(t, n_pass, n_total)
	testing.expect_value(t, i_total, 35)
	testing.expect_value(t, i_safe, i_total)
}
