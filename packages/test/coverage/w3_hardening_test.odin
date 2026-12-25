#+vet explicit-allocators
package test_coverage

import "core:os"
import "core:testing"
import "mimir:arena"
import sqlite "mimir_sqlite:."

// =============================================================================
// BUG-3A-2 (P2): `map_join.odin` includes uncovered class `get`, `set`, `ctor`
// =============================================================================

@(test)
test_w3_map_join_includes_class_get_set_ctor :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-w3-cov-map-join-*", alloc)
	testing.expect_value(t, terr, nil)
	if terr != nil {
		return
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	db_path, jerr := os.join_path({tmp_dir, "index.v1.sqlite"}, alloc)
	testing.expect_value(t, jerr, nil)
	defer delete(db_path, alloc)

	db, rc := sqlite.open(db_path, {.Read_Write, .Create}, alloc)
	testing.expect_value(t, rc, sqlite.Result_Code.OK)
	if rc != .OK {
		return
	}

	schema_sql := `
PRAGMA user_version = 2;
CREATE TABLE files (
	id INTEGER PRIMARY KEY,
	rel_path TEXT NOT NULL,
	size_bytes INTEGER NOT NULL,
	mtime_ns INTEGER NOT NULL
);
CREATE TABLE symbols (
	id INTEGER PRIMARY KEY,
	file_id INTEGER NOT NULL,
	parent_id INTEGER,
	qualname TEXT NOT NULL,
	name TEXT NOT NULL,
	kind TEXT NOT NULL,
	ns TEXT NOT NULL,
	visibility TEXT NOT NULL,
	start_line INTEGER NOT NULL,
	end_line INTEGER NOT NULL
);
INSERT INTO files (id, rel_path, size_bytes, mtime_ns) VALUES (1, 'src/widget.ts', 200, 0);
INSERT INTO symbols (id, file_id, parent_id, qualname, name, kind, ns, visibility, start_line, end_line) VALUES
	(10, 1, NULL, 'Widget', 'Widget', 'class', 'any', 'exported', 1, 20),
	(11, 1, 10, 'Widget.constructor', 'constructor', 'ctor', 'value', 'internal', 2, 4),
	(12, 1, 10, 'Widget.count', 'count', 'get', 'value', 'internal', 5, 7),
	(13, 1, 10, 'Widget.count', 'count', 'set', 'value', 'internal', 8, 10),
	(14, 1, 10, 'Widget.unusedMethod', 'unusedMethod', 'method', 'value', 'internal', 11, 13),
	(15, 1, 10, 'Widget.coveredMethod', 'coveredMethod', 'method', 'value', 'internal', 14, 16);
`
	testing.expect_value(t, sqlite.exec(&db, schema_sql, alloc), sqlite.Result_Code.OK)
	testing.expect_value(t, sqlite.close(&db), sqlite.Result_Code.OK)

	rep: Coverage_Report
	rep._alloc = alloc
	rep._arena, _ = new(arena.Arena, alloc)
	testing.expect_value(t, arena.init(rep._arena, arena.Arena_Options{mode = .Growing_VM, reserve_size = 64 * 1024}), nil)
	defer coverage_report_destroy(&rep)

	files_sl, _ := arena.alloc_slice(rep._arena, File_Coverage, 1)
	cov_lines := [1]Line_Range{{start = 15, end = 15}}
	uncov_lines := [4]Line_Range{
		{start = 3, end = 3},
		{start = 6, end = 6},
		{start = 9, end = 9},
		{start = 12, end = 12},
	}
	// V8 reports constructors under the class name ("Widget"), getters as "get count", setters as "set count".
	uncov_fns := [4]Uncovered_Function{
		{name = "Widget", line = 2},
		{name = "get count", line = 5},
		{name = "set count", line = 8},
		{name = "unusedMethod", line = 11},
	}
	files_sl[0] = File_Coverage{
		rel_path        = "src/widget.ts",
		lines_total     = 5,
		lines_hit       = 1,
		covered_lines   = cov_lines[:],
		uncovered_lines = uncov_lines[:],
		uncovered_funcs = uncov_fns[:],
	}
	rep.files = files_sl

	joined := join_uncovered_exports(&rep, db_path, alloc, check_freshness = false)
	testing.expect(t, joined, "join_uncovered_exports should succeed")
	testing.expect_value(t, len(rep.files[0].uncovered_exports), 4)

	saw_ctor := false
	saw_get := false
	saw_set := false
	saw_method := false
	saw_covered := false
	for ue in rep.files[0].uncovered_exports {
		if ue.kind == "ctor" && ue.qualname == "Widget.constructor" {
			saw_ctor = true
		} else if ue.kind == "get" && ue.qualname == "Widget.count" {
			saw_get = true
		} else if ue.kind == "set" && ue.qualname == "Widget.count" {
			saw_set = true
		} else if ue.kind == "method" && ue.qualname == "Widget.unusedMethod" {
			saw_method = true
		} else if ue.qualname == "Widget.coveredMethod" {
			saw_covered = true
		}
	}
	testing.expect(t, saw_ctor, "uncovered class constructor (ctor) must be reported")
	testing.expect(t, saw_get, "uncovered class getter (get) must be reported")
	testing.expect(t, saw_set, "uncovered class setter (set) must be reported")
	testing.expect(t, saw_method, "uncovered class method must be reported")
	testing.expect(t, !saw_covered, "covered class method must NOT be reported")
}
