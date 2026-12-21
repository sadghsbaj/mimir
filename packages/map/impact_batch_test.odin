#+vet explicit-allocators
package mimir_map

import "core:os"
import "core:testing"

@(test)
test_collect_impacted_files_batch_and_no_symbol_fallback :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp, mk_err := os.make_directory_temp("", "mimir-map-batch-*", alloc)
	testing.expect_value(t, mk_err, nil)
	defer {
		_ = os.remove_all(tmp)
		delete(tmp, alloc)
	}

	src_dir, _ := os.join_path({tmp, "src"}, alloc)
	defer delete(src_dir, alloc)
	testing.expect_value(t, os.make_directory(src_dir), nil)

	a_path, _ := os.join_path({src_dir, "a.ts"}, alloc)
	defer delete(a_path, alloc)
	b_path, _ := os.join_path({src_dir, "b.ts"}, alloc)
	defer delete(b_path, alloc)
	c_path, _ := os.join_path({src_dir, "c.ts"}, alloc)
	defer delete(c_path, alloc)
	u_path, _ := os.join_path({src_dir, "unrelated.ts"}, alloc)
	defer delete(u_path, alloc)

	testing.expect_value(t, os.write_entire_file(a_path, "export function helper(): number { return 1; }\n"), nil)
	testing.expect_value(t, os.write_entire_file(b_path, "import { helper } from \"./a\";\nexport function mid(): number { return helper(); }\n"), nil)
	testing.expect_value(t, os.write_entire_file(c_path, "import { mid } from \"./b\";\nexport const top = mid();\n"), nil)
	testing.expect_value(t, os.write_entire_file(u_path, "export function helper(): number { return 2; }\n"), nil)

	opts := Map_Options{
		project_root = tmp,
		include      = {"src/**"},
		threads      = 1,
	}

	// 1. Transitive batch lookup starting from `src/a.ts` + non-indexed symbol name `helper`
	//    must return `src/b.ts` and `src/c.ts`, NOT fail with Ambiguous_Target on `helper`,
	//    and NOT include `src/unrelated.ts`.
	impacted, ro, err := collect_impacted_files(opts, {"src/a.ts", "helper", "missing.txt"}, 10, alloc)
	defer {
		for s in impacted {
			delete(s, alloc)
		}
		delete(impacted, alloc)
	}
	testing.expect_value(t, err, Map_Error.None)
	testing.expect_value(t, ro, false)
	testing.expect_value(t, len(impacted), 2)
	if len(impacted) == 2 {
		testing.expect_value(t, impacted[0], "src/b.ts")
		testing.expect_value(t, impacted[1], "src/c.ts")
	}

	// 2. Passing both `src/a.ts` and `src/b.ts` as seeds excludes both seeds from impacted result.
	impacted2, ro2, err2 := collect_impacted_files(opts, {"src/a.ts", "src/b.ts"}, 10, alloc)
	defer {
		for s in impacted2 {
			delete(s, alloc)
		}
		delete(impacted2, alloc)
	}
	testing.expect_value(t, err2, Map_Error.None)
	testing.expect_value(t, ro2, false)
	testing.expect_value(t, len(impacted2), 1)
	if len(impacted2) == 1 {
		testing.expect_value(t, impacted2[0], "src/c.ts")
	}
}
