#+vet explicit-allocators
package test_mutate

import "core:fmt"
import "core:io"
import "core:unicode/utf8"
import "mimir:diag"
import test_core "mimir_test:core"

// Maximum snippet length displayed in compact AI-first text lines before truncation.
@(private = "file")
_MAX_COMPACT_SNIPPET :: 48

// Formats `res` either as compact AI-first text (`json == false`) or strict RFC 8259 JSONL (`json == true`).
format_mutate_result :: proc(w: io.Writer, res: ^Mutate_Result, json: bool = false) {
	if json {
		format_mutate_result_jsonl(w, res)
	} else {
		format_mutate_result_compact(w, res)
	}
}

// Compact AI-first text report:
// - 1-line summary header with Stryker score and counts
// - Concise actionable list of SURVIVED and NO_COVERAGE mutants:
//     SURVIVED file:line:col [mutator] orig -> repl (tests=N)
//     NO_COVERAGE file:line:col [mutator] orig -> repl (tests=0)
// - Diagnostics (if any)
format_mutate_result_compact :: proc(w: io.Writer, res: ^Mutate_Result) {
	if res == nil {
		return
	}

	s := res.summary
	if s.has_score {
		_ = fmt.wprintf(
			w,
			"mutate: score=%.1f%% killed=%d timeout=%d survived=%d no_coverage=%d compile_error=%d ignored=%d total=%d cache=%d duration=%dms\n",
			s.score,
			s.killed,
			s.timeout,
			s.survived,
			s.no_coverage,
			s.compile_error,
			s.ignored,
			s.total,
			s.cache_hits,
			s.duration_ms,
		)
	} else {
		_ = fmt.wprintf(
			w,
			"mutate: score=n/a killed=%d timeout=%d survived=%d no_coverage=%d compile_error=%d ignored=%d total=%d cache=%d duration=%dms\n",
			s.killed,
			s.timeout,
			s.survived,
			s.no_coverage,
			s.compile_error,
			s.ignored,
			s.total,
			s.cache_hits,
			s.duration_ms,
		)
	}

	for m in res.mutants {
		if m.status != .Survived && m.status != .No_Coverage {
			continue
		}
		label := "SURVIVED" if m.status == .Survived else "NO_COVERAGE"
		_ = fmt.wprintf(w, "%s %s:%d:%d [%s] ", label, m.file_rel, m.line, m.col, m.mutator)
		_write_compact_snippet(w, m.original, _MAX_COMPACT_SNIPPET)
		_, _ = io.write_string(w, " -> ")
		_write_compact_snippet(w, m.replacement, _MAX_COMPACT_SNIPPET)
		_ = fmt.wprintf(w, " (tests=%d)\n", len(m.covering_tests))
	}

	for d in res.diagnostics {
		_ = diag.code_write(w, d.code)
		_, _ = io.write_string(w, ": ")
		_write_single_line(w, d.message)
		if len(d.file) > 0 {
			_, _ = io.write_string(w, " [")
			_, _ = io.write_string(w, d.file)
			_ = io.write_byte(w, ']')
		}
		if len(d.hint) > 0 {
			_, _ = io.write_string(w, " | hint: ")
			_write_single_line(w, d.hint)
		}
		_ = io.write_byte(w, '\n')
	}
}

// Strict RFC 8259 JSONL format:
// - Per-mutant records: `{"type":"mutate_mutant",...}`
// - Per-diagnostic records (if any): `{"type":"mutate_diagnostic",...}`
// - Final summary record: `{"type":"mutate_summary",...}`
format_mutate_result_jsonl :: proc(w: io.Writer, res: ^Mutate_Result) {
	if res == nil {
		return
	}

	for m in res.mutants {
		_, _ = io.write_string(w, `{"type":"mutate_mutant","id":`)
		_ = fmt.wprintf(w, `%d,"hash":"%016x","file":`, m.id, m.hash)
		_ = test_core.write_json_string(w, m.file_rel)
		_ = fmt.wprintf(
			w,
			`,"line":%d,"col":%d,"end_line":%d,"end_col":%d,"mutator":`,
			m.line,
			m.col,
			m.end_line,
			m.end_col,
		)
		_ = test_core.write_json_string(w, m.mutator)
		_, _ = io.write_string(w, `,"status":`)
		_ = test_core.write_json_string(w, mutant_status_name(m.status))
		_, _ = io.write_string(w, `,"original":`)
		_ = test_core.write_json_string(w, m.original)
		_, _ = io.write_string(w, `,"replacement":`)
		_ = test_core.write_json_string(w, m.replacement)
		_, _ = io.write_string(w, `,"killing_test":`)
		_ = test_core.write_json_string(w, m.killing_test)
		_ = fmt.wprintf(
			w,
			`,"duration_ms":%d,"tests":%d,"static_hit":%s,"from_cache":%s`,
			m.duration_ms,
			len(m.covering_tests),
			"true" if m.is_static_hit else "false",
			"true" if m.from_cache else "false",
		)
		_, _ = io.write_string(w, "}\n")
	}

	for d in res.diagnostics {
		_, _ = io.write_string(w, `{"type":"mutate_diagnostic","code":"`)
		_ = diag.code_write(w, d.code)
		_, _ = io.write_string(w, `","message":`)
		_ = test_core.write_json_string(w, d.message)
		_, _ = io.write_string(w, `,"hint":`)
		_ = test_core.write_json_string(w, d.hint)
		_, _ = io.write_string(w, `,"file":`)
		_ = test_core.write_json_string(w, d.file)
		_, _ = io.write_string(w, "}\n")
	}

	s := res.summary
	_, _ = io.write_string(w, `{"type":"mutate_summary","ok":`)
	_, _ = io.write_string(w, "true" if res.ok else "false")
	if s.has_score {
		_ = fmt.wprintf(w, `,"score":%.2f`, s.score)
	} else {
		_, _ = io.write_string(w, `,"score":null`)
	}
	_ = fmt.wprintf(
		w,
		`,"total":%d,"killed":%d,"timeout":%d,"survived":%d,"no_coverage":%d,"compile_error":%d,"runtime_error":%d,"ignored":%d,"pending":%d,"cache_hits":%d,"files":%d,"budget_truncated":%s,"dry_run_ms":%d,"duration_ms":%d`,
		s.total,
		s.killed,
		s.timeout,
		s.survived,
		s.no_coverage,
		s.compile_error,
		s.runtime_error,
		s.ignored,
		s.pending,
		s.cache_hits,
		s.files_analyzed,
		"true" if s.budget_truncated else "false",
		s.dry_run_ms,
		s.duration_ms,
	)
	_, _ = io.write_string(w, "}\n")
}

@(private = "file")
_write_single_line :: proc(w: io.Writer, s: string) {
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch == '\n' || ch == '\r' || ch == '\t' {
			_ = io.write_byte(w, ' ')
		} else {
			_ = io.write_byte(w, ch)
		}
	}
}

@(private = "file")
_write_compact_snippet :: proc(w: io.Writer, s: string, max_len: int) {
	written := 0
	prev_ws := false
	i := 0
	for i < len(s) {
		b := s[i]
		if b < 0x80 {
			is_ws := b == '\n' || b == '\r' || b == '\t' || b == ' '
			if is_ws {
				i += 1
				if prev_ws || written == 0 {
					continue
				}
				if written >= max_len {
					_, _ = io.write_string(w, "...")
					return
				}
				_ = io.write_byte(w, ' ')
				written += 1
				prev_ws = true
				continue
			}
			prev_ws = false
			if written >= max_len {
				_, _ = io.write_string(w, "...")
				return
			}
			_ = io.write_byte(w, b)
			written += 1
			i += 1
		} else {
			prev_ws = false
			_, sz := utf8.decode_rune_in_string(s[i:])
			if sz <= 0 {
				sz = 1
			}
			if written + sz > max_len {
				_, _ = io.write_string(w, "...")
				return
			}
			_, _ = io.write_string(w, s[i:i + sz])
			written += sz
			i += sz
		}
	}
}
