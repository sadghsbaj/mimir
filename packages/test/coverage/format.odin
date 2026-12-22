#+vet explicit-allocators
package test_coverage

import "core:fmt"
import "core:io"
import "core:math"
import test_core "mimir_test:core"

// Max uncovered line ranges / functions / exports emitted inline in compact format.
MAX_COMPACT_UNCOVERED_RANGES :: 16
MAX_COMPACT_UNCOVERED_ITEMS  :: 12

// Formats `rep` in the requested format (`.Compact` or `.Jsonl`).
format_coverage :: proc(
	w: io.Writer,
	rep: ^Coverage_Report,
	format: Output_Format,
	show_all: bool = false,
) {
	switch format {
	case .Compact:
		format_coverage_compact(w, rep, show_all)
	case .Jsonl:
		format_coverage_jsonl(w, rep)
	}
}

// Compact AI-first lowest-coverage-first report with coalesced `L14-29, L44` ranges,
// uncovered functions/exports, and `(+N files at 100%)` folding summary.
format_coverage_compact :: proc(w: io.Writer, rep: ^Coverage_Report, show_all: bool = false) {
	if rep == nil {
		return
	}
	t := rep.totals
	_ = fmt.wprintf(
		w,
		"coverage (%s): stmts=%d/%d (%.1f%%) lines=%d/%d (%.1f%%) branches=%d/%d (%.1f%%) funcs=%d/%d (%.1f%%) files=%d\n",
		provider_kind_name(rep.provider),
		t.stmts_hit,
		t.stmts_total,
		_clean_pct(t.stmt_pct),
		t.lines_hit,
		t.lines_total,
		_clean_pct(t.line_pct),
		t.branches_hit,
		t.branches_total,
		_clean_pct(t.branch_pct),
		t.funcs_hit,
		t.funcs_total,
		_clean_pct(t.func_pct),
		t.files_total,
	)

	hidden_100 := 0
	for f in rep.files {
		if !show_all && file_is_full_100(f) {
			hidden_100 += 1
			continue
		}
		_ = fmt.wprintf(
			w,
			"%s  S:%.1f%% (%d/%d)  L:%.1f%% (%d/%d)  B:%.1f%% (%d/%d)  F:%.1f%% (%d/%d)\n",
			f.rel_path,
			_clean_pct(f.stmt_pct),
			f.stmts_hit,
			f.stmts_total,
			_clean_pct(f.line_pct),
			f.lines_hit,
			f.lines_total,
			_clean_pct(f.branch_pct),
			f.branches_hit,
			f.branches_total,
			_clean_pct(f.func_pct),
			f.funcs_hit,
			f.funcs_total,
		)

		if len(f.uncovered_lines) > 0 {
			_, _ = io.write_string(w, "  uncovered: ")
			limit := min(len(f.uncovered_lines), MAX_COMPACT_UNCOVERED_RANGES)
			for i in 0 ..< limit {
				if i > 0 {
					_, _ = io.write_string(w, ", ")
				}
				_write_line_range(w, f.uncovered_lines[i])
			}
			if len(f.uncovered_lines) > limit {
				_ = fmt.wprintf(w, " (+%d more)", len(f.uncovered_lines) - limit)
			}
			_ = io.write_byte(w, '\n')
		}

		if len(f.uncovered_funcs) > 0 {
			_, _ = io.write_string(w, "  uncovered_fn: ")
			limit := min(len(f.uncovered_funcs), MAX_COMPACT_UNCOVERED_ITEMS)
			for i in 0 ..< limit {
				if i > 0 {
					_, _ = io.write_string(w, ", ")
				}
				uf := f.uncovered_funcs[i]
				_ = fmt.wprintf(w, "%s@L%d", uf.name, uf.line)
			}
			if len(f.uncovered_funcs) > limit {
				_ = fmt.wprintf(w, " (+%d more)", len(f.uncovered_funcs) - limit)
			}
			_ = io.write_byte(w, '\n')
		}

		if len(f.uncovered_exports) > 0 {
			_, _ = io.write_string(w, "  uncovered_export: ")
			limit := min(len(f.uncovered_exports), MAX_COMPACT_UNCOVERED_ITEMS)
			for i in 0 ..< limit {
				if i > 0 {
					_, _ = io.write_string(w, ", ")
				}
				ue := f.uncovered_exports[i]
				_ = fmt.wprintf(w, "%s@L%d", ue.qualname, ue.start_line)
			}
			if len(f.uncovered_exports) > limit {
				_ = fmt.wprintf(w, " (+%d more)", len(f.uncovered_exports) - limit)
			}
			_ = io.write_byte(w, '\n')
		}
	}

	if !show_all && hidden_100 > 0 {
		if hidden_100 == 1 {
			_, _ = io.write_string(w, "(+1 file at 100%)\n")
		} else {
			_ = fmt.wprintf(w, "(+%d files at 100%%)\n", hidden_100)
		}
	}
}

// Strict RFC 8259 JSONL format (`coverage_file` records lowest-first + `coverage_summary` with `provider`).
format_coverage_jsonl :: proc(w: io.Writer, rep: ^Coverage_Report) {
	if rep == nil {
		return
	}

	for f in rep.files {
		_, _ = io.write_string(w, `{"type":"coverage_file","file":`)
		_ = test_core.write_json_string(w, f.rel_path)
		_ = fmt.wprintf(
			w,
			`,"stmts_hit":%d,"stmts_total":%d,"stmts_pct":%.2f,"statements":{{"hit":%d,"total":%d,"pct":%.2f}},"lines":{{"hit":%d,"total":%d,"pct":%.2f}},"branches":{{"hit":%d,"total":%d,"pct":%.2f}},"functions":{{"hit":%d,"total":%d,"pct":%.2f}},"uncovered_lines":[`,
			f.stmts_hit,
			f.stmts_total,
			_clean_pct(f.stmt_pct),
			f.stmts_hit,
			f.stmts_total,
			_clean_pct(f.stmt_pct),
			f.lines_hit,
			f.lines_total,
			_clean_pct(f.line_pct),
			f.branches_hit,
			f.branches_total,
			_clean_pct(f.branch_pct),
			f.funcs_hit,
			f.funcs_total,
			_clean_pct(f.func_pct),
		)
		for lr, i in f.uncovered_lines {
			if i > 0 {
				_ = io.write_byte(w, ',')
			}
			_ = io.write_byte(w, '"')
			_write_line_range(w, lr)
			_ = io.write_byte(w, '"')
		}
		_, _ = io.write_string(w, `],"uncovered_functions":[`)
		for uf, i in f.uncovered_funcs {
			if i > 0 {
				_ = io.write_byte(w, ',')
			}
			_, _ = io.write_string(w, `{"name":`)
			_ = test_core.write_json_string(w, uf.name)
			_ = fmt.wprintf(w, `,"line":%d}}`, uf.line)
		}
		_, _ = io.write_string(w, `],"uncovered_exports":[`)
		for ue, i in f.uncovered_exports {
			if i > 0 {
				_ = io.write_byte(w, ',')
			}
			_, _ = io.write_string(w, `{"qualname":`)
			_ = test_core.write_json_string(w, ue.qualname)
			_, _ = io.write_string(w, `,"kind":`)
			_ = test_core.write_json_string(w, ue.kind)
			_ = fmt.wprintf(w, `,"line":%d}}`, ue.start_line)
		}
		_, _ = io.write_string(w, "]}\n")
	}

	t := rep.totals
	_, _ = io.write_string(w, `{"type":"coverage_summary","provider":`)
	_ = test_core.write_json_string(w, provider_kind_name(rep.provider))
	_ = fmt.wprintf(
		w,
		`,"files_total":%d,"files_at_100":%d,"map_joined":%s,"stmts_hit":%d,"stmts_total":%d,"stmts_pct":%.2f,"statements":{{"hit":%d,"total":%d,"pct":%.2f}},"lines":{{"hit":%d,"total":%d,"pct":%.2f}},"branches":{{"hit":%d,"total":%d,"pct":%.2f}},"functions":{{"hit":%d,"total":%d,"pct":%.2f}}}}` + "\n",
		t.files_total,
		t.files_full_100,
		"true" if rep.map_joined else "false",
		t.stmts_hit,
		t.stmts_total,
		_clean_pct(t.stmt_pct),
		t.stmts_hit,
		t.stmts_total,
		_clean_pct(t.stmt_pct),
		t.lines_hit,
		t.lines_total,
		_clean_pct(t.line_pct),
		t.branches_hit,
		t.branches_total,
		_clean_pct(t.branch_pct),
		t.funcs_hit,
		t.funcs_total,
		_clean_pct(t.func_pct),
	)
}

@(private = "file")
_write_line_range :: proc(w: io.Writer, lr: Line_Range) {
	if lr.start == lr.end {
		_ = fmt.wprintf(w, "L%d", lr.start)
	} else {
		_ = fmt.wprintf(w, "L%d-%d", lr.start, lr.end)
	}
}

@(private = "file", require_results)
_clean_pct :: #force_inline proc "contextless" (v: f64) -> f64 {
	if math.is_nan(v) || math.is_inf(v) {
		return 0.0
	}
	return v
}
