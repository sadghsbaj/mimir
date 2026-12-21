package lint_arch

import "core:os"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"
import lint_core "mimir_lint:core"
import lint_unused "mimir_lint:unused"
import config "../../config"

@(private = "file")
_write_temp_file :: proc(t: ^testing.T, root: string, parts: []string, content: string) -> string {
	alloc := context.allocator
	full, _ := make([]string, len(parts) + 1, alloc)
	defer delete(full, alloc)
	full[0] = root
	for p, i in parts {
		full[i + 1] = p
	}
	path, jerr := os.join_path(full, alloc)
	testing.expect_value(t, jerr, nil)

	// Ensure parent directories exist.
	slash := strings.last_index_byte(path, '/')
	if slash > 0 {
		_ = os.make_directory_all(path[:slash])
	}
	werr := os.write_entire_file(path, content)
	testing.expect_value(t, werr, nil)
	return path
}

@(test)
test_cycles_two_three_self_type_only_and_canonical_order :: proc(t: ^testing.T) {
	// 1. Direct 2-file cycle (b -> a -> b), deliberately ordered [b, a] to verify canonical start at src/a.ts.
	{
		e_b := [1]lint_unused.Graph_Edge{{target_file = 1, specifier = "./a", span = sp.from_bounds(10, 15), is_type_only = false}}
		e_a := [1]lint_unused.Graph_Edge{{target_file = 0, specifier = "./b", span = sp.from_bounds(20, 25), is_type_only = false}}
		files := [2]lint_unused.Graph_File{
			{abs_path = "/proj/src/b.ts", rel_path = "src/b.ts", edges = e_b[:]},
			{abs_path = "/proj/src/a.ts", rel_path = "src/a.ts", edges = e_a[:]},
		}
		g := lint_unused.Project_Graph{root_dir = "/proj", files = files[:]}
		rules := lint_core.default_rule_config()

		res := analyze_arch(&g, Arch_Options{rules = &rules})
		defer arch_result_destroy(&res)

		testing.expect_value(t, res.cycles_found, u32(1))
		testing.expect_value(t, res.error_count, u32(1))
		testing.expect_value(t, len(res.diagnostics), 1)
		d := res.diagnostics[0]
		testing.expect_value(t, d.file_path, "/proj/src/a.ts")
		testing.expect_value(t, d.diag.code, lint_core.DIAG_X_LINT_ARCH_NO_CYCLES)
		testing.expect_value(t, d.diag.span, sp.from_bounds(20, 25))
		testing.expect_value(t, d.diag.expected, "acyclic dependency graph")
		testing.expect_value(t, d.diag.found, "src/a.ts -> src/b.ts -> src/a.ts")
		testing.expect(t, strings.contains(d.diag.hint, "import type"))
	}

	// 2. 3-file cycle (c -> a -> b -> c), ordered [c, b, a] -> canonical start at src/a.ts!
	{
		e_c := [1]lint_unused.Graph_Edge{{target_file = 2, specifier = "./a", span = sp.from_bounds(1, 5), is_type_only = false}}
		e_b := [1]lint_unused.Graph_Edge{{target_file = 0, specifier = "./c", span = sp.from_bounds(6, 10), is_type_only = false}}
		e_a := [1]lint_unused.Graph_Edge{{target_file = 1, specifier = "./b", span = sp.from_bounds(11, 15), is_type_only = false}}
		files := [3]lint_unused.Graph_File{
			{abs_path = "/proj/src/c.ts", rel_path = "src/c.ts", edges = e_c[:]},
			{abs_path = "/proj/src/b.ts", rel_path = "src/b.ts", edges = e_b[:]},
			{abs_path = "/proj/src/a.ts", rel_path = "src/a.ts", edges = e_a[:]},
		}
		g := lint_unused.Project_Graph{root_dir = "/proj", files = files[:]}
		rules := lint_core.default_rule_config()

		res := analyze_arch(&g, Arch_Options{rules = &rules})
		defer arch_result_destroy(&res)

		testing.expect_value(t, res.cycles_found, u32(1))
		testing.expect_value(t, len(res.diagnostics), 1)
		testing.expect_value(t, res.diagnostics[0].file_path, "/proj/src/a.ts")
		testing.expect_value(t, res.diagnostics[0].diag.span, sp.from_bounds(11, 15))
		testing.expect_value(t, res.diagnostics[0].diag.found, "src/a.ts -> src/b.ts -> src/c.ts -> src/a.ts")
	}

	// 3. Self-import (src/self.ts -> src/self.ts) -> 1 cycle error.
	{
		e_self := [1]lint_unused.Graph_Edge{{target_file = 0, specifier = "./self", span = sp.from_bounds(15, 23), is_type_only = false}}
		files := [1]lint_unused.Graph_File{
			{abs_path = "/proj/src/self.ts", rel_path = "src/self.ts", edges = e_self[:]},
		}
		g := lint_unused.Project_Graph{root_dir = "/proj", files = files[:]}
		rules := lint_core.default_rule_config()

		res := analyze_arch(&g, Arch_Options{rules = &rules})
		defer arch_result_destroy(&res)

		testing.expect_value(t, res.cycles_found, u32(1))
		testing.expect_value(t, len(res.diagnostics), 1)
		testing.expect_value(t, res.diagnostics[0].diag.found, "src/self.ts -> src/self.ts")
		testing.expect_value(t, res.diagnostics[0].diag.span, sp.from_bounds(15, 23))
	}

	// 4. Type-only back-edge (a runtime -> b, b `import type` -> a) -> 0 errors!
	{
		e_a := [1]lint_unused.Graph_Edge{{target_file = 1, specifier = "./b", span = sp.from_bounds(10, 15), is_type_only = false}}
		e_b := [1]lint_unused.Graph_Edge{{target_file = 0, specifier = "./a", span = sp.from_bounds(20, 25), is_type_only = true}}
		files := [2]lint_unused.Graph_File{
			{abs_path = "/proj/src/a.ts", rel_path = "src/a.ts", edges = e_a[:]},
			{abs_path = "/proj/src/b.ts", rel_path = "src/b.ts", edges = e_b[:]},
		}
		g := lint_unused.Project_Graph{root_dir = "/proj", files = files[:]}
		rules := lint_core.default_rule_config()

		res := analyze_arch(&g, Arch_Options{rules = &rules})
		defer arch_result_destroy(&res)

		testing.expect_value(t, res.cycles_found, u32(0))
		testing.expect_value(t, len(res.diagnostics), 0)
	}

	// 5. Diamond DAG (a -> b, a -> c, b -> d, c -> d) -> 0 errors (zero false positives).
	{
		e_a := [2]lint_unused.Graph_Edge{
			{target_file = 1, specifier = "./b", span = sp.from_bounds(0, 5)},
			{target_file = 2, specifier = "./c", span = sp.from_bounds(6, 11)},
		}
		e_b := [1]lint_unused.Graph_Edge{{target_file = 3, specifier = "./d", span = sp.from_bounds(0, 5)}}
		e_c := [1]lint_unused.Graph_Edge{{target_file = 3, specifier = "./d", span = sp.from_bounds(0, 5)}}
		files := [4]lint_unused.Graph_File{
			{abs_path = "/proj/src/a.ts", rel_path = "src/a.ts", edges = e_a[:]},
			{abs_path = "/proj/src/b.ts", rel_path = "src/b.ts", edges = e_b[:]},
			{abs_path = "/proj/src/c.ts", rel_path = "src/c.ts", edges = e_c[:]},
			{abs_path = "/proj/src/d.ts", rel_path = "src/d.ts"},
		}
		g := lint_unused.Project_Graph{root_dir = "/proj", files = files[:]}
		rules := lint_core.default_rule_config()

		res := analyze_arch(&g, Arch_Options{rules = &rules})
		defer arch_result_destroy(&res)

		testing.expect_value(t, res.cycles_found, u32(0))
		testing.expect_value(t, len(res.diagnostics), 0)
	}
}

@(test)
test_boundaries_deny_allow_same_layer_and_type_only :: proc(t: ^testing.T) {
	// Files:
	// 0: src/ui/Card.svelte      -> runtime imports 1 (src/db/client.ts), type-only imports 2 (src/db/types.ts)
	// 1: src/db/client.ts
	// 2: src/db/types.ts
	// 3: src/domain/order.ts     -> runtime imports 4 (src/domain/item.ts), 5 (src/shared/util.ts), 0 (src/ui/Card.svelte)
	// 4: src/domain/item.ts
	// 5: src/shared/util.ts
	e_ui := [2]lint_unused.Graph_Edge{
		{target_file = 1, specifier = "../db/client", span = sp.from_bounds(30, 44), is_type_only = false},
		{target_file = 2, specifier = "../db/types", span = sp.from_bounds(60, 73), is_type_only = true},
	}
	e_dom := [3]lint_unused.Graph_Edge{
		{target_file = 4, specifier = "./item", span = sp.from_bounds(10, 18), is_type_only = false},
		{target_file = 5, specifier = "../shared/util", span = sp.from_bounds(30, 46), is_type_only = false},
		{target_file = 0, specifier = "../ui/Card.svelte", span = sp.from_bounds(60, 79), is_type_only = false},
	}
	files := [6]lint_unused.Graph_File{
		{abs_path = "/proj/src/ui/Card.svelte", rel_path = "src/ui/Card.svelte", edges = e_ui[:]},
		{abs_path = "/proj/src/db/client.ts", rel_path = "src/db/client.ts"},
		{abs_path = "/proj/src/db/types.ts", rel_path = "src/db/types.ts"},
		{abs_path = "/proj/src/domain/order.ts", rel_path = "src/domain/order.ts", edges = e_dom[:]},
		{abs_path = "/proj/src/domain/item.ts", rel_path = "src/domain/item.ts"},
		{abs_path = "/proj/src/shared/util.ts", rel_path = "src/shared/util.ts"},
	}
	g := lint_unused.Project_Graph{root_dir = "/proj", files = files[:]}

	ui_from := [1]string{"src/ui/**"}
	ui_deny := [1]string{"src/db/**"}
	dom_from := [1]string{"src/domain/**"}
	dom_allow := [1]string{"src/shared/**"}

	// 1. ignore_type_only = true:
	//    - src/ui/Card.svelte -> src/db/client.ts DENIED (X17502, named "ui-no-db")
	//    - src/ui/Card.svelte -> src/db/types.ts SKIPPED (type-only)
	//    - src/domain/order.ts -> src/domain/item.ts ALLOWED (same layer)
	//    - src/domain/order.ts -> src/shared/util.ts ALLOWED (allow list)
	//    - src/domain/order.ts -> src/ui/Card.svelte BLOCKED (outside allow list, unnamed -> "boundaries[1]")
	{
		boundaries := [2]config.Boundary_Rule{
			{name = "ui-no-db", from = ui_from[:], deny = ui_deny[:], ignore_type_only = true},
			{name = "", from = dom_from[:], allow = dom_allow[:], ignore_type_only = true},
		}
		rules := lint_core.default_rule_config()
		rules.severities[.Arch_No_Cycles] = .Off

		res := analyze_arch(&g, Arch_Options{rules = &rules, boundaries = boundaries[:]})
		defer arch_result_destroy(&res)

		testing.expect_value(t, res.boundary_hits, u32(2))
		testing.expect_value(t, res.error_count, u32(2))
		testing.expect_value(t, len(res.diagnostics), 2)

		// Sorted by file_path: /proj/src/domain/order.ts comes before /proj/src/ui/Card.svelte.
		d0 := res.diagnostics[0]
		testing.expect_value(t, d0.file_path, "/proj/src/domain/order.ts")
		testing.expect_value(t, d0.diag.code, lint_core.DIAG_X_LINT_ARCH_NO_BOUNDARY_VIOLATION)
		testing.expect_value(t, d0.diag.found, "src/domain/order.ts -> src/ui/Card.svelte")
		testing.expect(t, strings.contains(d0.diag.expected, "boundaries[1]"))

		d1 := res.diagnostics[1]
		testing.expect_value(t, d1.file_path, "/proj/src/ui/Card.svelte")
		testing.expect_value(t, d1.diag.code, lint_core.DIAG_X_LINT_ARCH_NO_BOUNDARY_VIOLATION)
		testing.expect_value(t, d1.diag.found, "src/ui/Card.svelte -> src/db/client.ts")
		testing.expect(t, strings.contains(d1.diag.expected, "ui-no-db"))
	}

	// 2. ignore_type_only = false: type-only import src/ui/Card.svelte -> src/db/types.ts ALSO flagged!
	{
		boundaries := [1]config.Boundary_Rule{
			{name = "ui-no-db-strict", from = ui_from[:], deny = ui_deny[:], ignore_type_only = false},
		}
		rules := lint_core.default_rule_config()
		rules.severities[.Arch_No_Cycles] = .Off
		rules.severities[.Arch_No_Boundary_Violation] = .Warning

		res := analyze_arch(&g, Arch_Options{rules = &rules, boundaries = boundaries[:]})
		defer arch_result_destroy(&res)

		testing.expect_value(t, res.boundary_hits, u32(2))
		testing.expect_value(t, res.warning_count, u32(2))
		testing.expect_value(t, res.error_count, u32(0))
		testing.expect_value(t, res.diagnostics[0].diag.severity, diag.Severity.Warning)
		testing.expect_value(t, res.diagnostics[0].diag.found, "src/ui/Card.svelte -> src/db/client.ts")
		testing.expect_value(t, res.diagnostics[1].diag.found, "src/ui/Card.svelte -> src/db/types.ts")
	}
}

@(test)
test_multihost_cycles_and_boundaries_with_real_project_graph :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-arch-multihost-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. TS -> Svelte -> TS runtime cycle.
	p_ts := _write_temp_file(t, tmp_root, {"src", "a.ts"}, "import Comp from \"./Comp.svelte\";\nexport const label = Comp;\n")
	defer delete(p_ts, alloc)
	p_sv := _write_temp_file(t, tmp_root, {"src", "Comp.svelte"}, "<script lang=\"ts\">\n  import { label } from \"./a\";\n  import { query } from \"./db/client\";\n  console.warn(label, query);\n</script>\n<p>{label}</p>\n")
	defer delete(p_sv, alloc)

	// 2. Astro -> TS -> Astro runtime cycle.
	p_as := _write_temp_file(t, tmp_root, {"src", "pages", "Home.astro"}, "---\nimport { renderHome } from \"./helper\";\nconst out = renderHome();\n---\n<main>{out}</main>\n")
	defer delete(p_as, alloc)
	p_hl := _write_temp_file(t, tmp_root, {"src", "pages", "helper.ts"}, "import Home from \"./Home.astro\";\nexport function renderHome(): unknown { return Home; }\n")
	defer delete(p_hl, alloc)

	// 3. Type-only cycle: src/types_a.ts <-> src/types_b.ts -> 0 cycle errors!
	p_ta := _write_temp_file(t, tmp_root, {"src", "types_a.ts"}, "import { bVal } from \"./types_b\";\nexport type AType = { v: number };\nexport const aVal = bVal + 1;\n")
	defer delete(p_ta, alloc)
	p_tb := _write_temp_file(t, tmp_root, {"src", "types_b.ts"}, "import type { AType } from \"./types_a\";\nexport const bVal = 42;\nexport type BType = AType;\n")
	defer delete(p_tb, alloc)

	// 4. DB module imported by src/Comp.svelte (boundary test).
	p_db := _write_temp_file(t, tmp_root, {"src", "db", "client.ts"}, "export const query = () => 1;\n")
	defer delete(p_db, alloc)

	scratch: arena.Arena
	testing.expect_value(t, arena.init(&scratch, {mode = .Growing_VM}), nil)
	defer arena.destroy(&scratch)

	g := lint_unused.build_project_graph(lint_unused.Unused_Options{
		root_dir = tmp_root,
	}, &scratch)
	defer lint_unused.project_graph_destroy(&g)

	testing.expect(t, !g.oom_hit)
	testing.expect(t, len(g.files) >= 7)

	from_globs := [1]string{"src/*.svelte"}
	deny_globs := [1]string{"src/db/**"}
	boundaries := [1]config.Boundary_Rule{
		{name = "svelte-no-db", from = from_globs[:], deny = deny_globs[:], ignore_type_only = true},
	}
	rules := lint_core.default_rule_config()

	res := analyze_arch(&g, Arch_Options{rules = &rules, boundaries = boundaries[:]}, &scratch)
	defer arch_result_destroy(&res)

	testing.expect_value(t, res.cycles_found, u32(2))
	testing.expect_value(t, res.boundary_hits, u32(1))
	testing.expect_value(t, res.error_count, u32(3))

	saw_svelte_cycle := false
	saw_astro_cycle := false
	saw_boundary := false
	for d in res.diagnostics {
		if d.diag.code == lint_core.DIAG_X_LINT_ARCH_NO_CYCLES {
			if d.diag.found == "src/Comp.svelte -> src/a.ts -> src/Comp.svelte" {
				saw_svelte_cycle = true
			}
			if d.diag.found == "src/pages/Home.astro -> src/pages/helper.ts -> src/pages/Home.astro" {
				saw_astro_cycle = true
			}
		} else if d.diag.code == lint_core.DIAG_X_LINT_ARCH_NO_BOUNDARY_VIOLATION {
			if d.diag.found == "src/Comp.svelte -> src/db/client.ts" {
				saw_boundary = true
			}
		}
	}
	testing.expect(t, saw_svelte_cycle, "expected TS <-> Svelte cycle")
	testing.expect(t, saw_astro_cycle, "expected Astro <-> TS cycle")
	testing.expect(t, saw_boundary, "expected Svelte -> DB boundary violation")
}
