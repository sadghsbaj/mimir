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

// Zero-allocation sticky-error io.Writer adapter so `fmt.wprintf` and `io.write_*`
// consistently surface the first underlying write failure.
@(private = "file")
_Err_Writer_State :: struct {
	inner: io.Writer,
	err:   io.Error,
}

@(private = "file")
_err_writer_proc :: proc(
	stream_data: rawptr,
	mode: io.Stream_Mode,
	p: []byte,
	offset: i64,
	whence: io.Seek_From,
) -> (
	n: i64,
	err: io.Error,
) {
	_ = offset
	_ = whence
	st := (^_Err_Writer_State)(stream_data)
	#partial switch mode {
	case .Write:
		if st.err != .None {
			return 0, st.err
		}
		written, werr := io.write(st.inner, p)
		if werr != .None {
			st.err = werr
		}
		return i64(written), werr
	case .Query:
		return io.query_utility({.Write})
	}
	return 0, .Empty
}

// Formats `res` either as compact AI-first text (`json == false`) or strict RFC 8259 JSONL (`json == true`).
format_mutate_result :: proc(w: io.Writer, res: ^Mutate_Result, json: bool = false) -> io.Error {
	if json {
		return format_mutate_result_jsonl(w, res)
	}
	return format_mutate_result_compact(w, res)
}

// Compact AI-first text report:
// - 1-line summary header with Stryker score and counts (includes `runtime_error=<N>` whenever > 0)
// - Concise actionable list of SURVIVED, NO_COVERAGE, and RUNTIME_ERROR mutants:
//     SURVIVED file:line:col [mutator] orig -> repl (tests=N)
//     NO_COVERAGE file:line:col [mutator] orig -> repl (tests=0)
//     RUNTIME_ERROR file:line:col [mutator] orig -> repl (error=...)
// - Diagnostics (if any)
format_mutate_result_compact :: proc(w: io.Writer, res: ^Mutate_Result) -> io.Error {
	if res == nil {
		return .None
	}

	ew_state := _Err_Writer_State{inner = w}
	ew := io.Writer{procedure = _err_writer_proc, data = &ew_state}

	s := res.summary
	if s.has_score {
		_ = fmt.wprintf(
			ew,
			"mutate: score=%.1f%% killed=%d timeout=%d survived=%d no_coverage=%d compile_error=%d",
			s.score,
			s.killed,
			s.timeout,
			s.survived,
			s.no_coverage,
			s.compile_error,
		)
	} else {
		_ = fmt.wprintf(
			ew,
			"mutate: score=n/a killed=%d timeout=%d survived=%d no_coverage=%d compile_error=%d",
			s.killed,
			s.timeout,
			s.survived,
			s.no_coverage,
			s.compile_error,
		)
	}
	if s.runtime_error > 0 {
		_ = fmt.wprintf(ew, " runtime_error=%d", s.runtime_error)
	}
	_ = fmt.wprintf(
		ew,
		" ignored=%d total=%d cache=%d duration=%dms\n",
		s.ignored,
		s.total,
		s.cache_hits,
		s.duration_ms,
	)

	for m in res.mutants {
		if m.status != .Survived && m.status != .No_Coverage && m.status != .Runtime_Error {
			continue
		}
		label := "SURVIVED"
		if m.status == .No_Coverage {
			label = "NO_COVERAGE"
		} else if m.status == .Runtime_Error {
			label = "RUNTIME_ERROR"
		}
		_ = fmt.wprintf(ew, "%s %s:%d:%d [%s] ", label, m.file_rel, m.line, m.col, m.mutator)
		_write_compact_snippet(ew, m.original, _MAX_COMPACT_SNIPPET)
		_, _ = io.write_string(ew, " -> ")
		_write_compact_snippet(ew, m.replacement, _MAX_COMPACT_SNIPPET)
		if m.status == .Runtime_Error {
			err_msg := m.error_message if len(m.error_message) > 0 else m.killing_test
			_, _ = io.write_string(ew, " (error=")
			if len(err_msg) > 0 {
				_write_single_line(ew, err_msg)
			} else {
				_, _ = io.write_string(ew, "unknown")
			}
			_, _ = io.write_string(ew, ")\n")
		} else {
			_ = fmt.wprintf(ew, " (tests=%d)\n", len(m.covering_tests))
		}
	}

	for d in res.diagnostics {
		_ = diag.code_write(ew, d.code)
		_, _ = io.write_string(ew, ": ")
		_write_single_line(ew, d.message)
		if len(d.file) > 0 {
			_, _ = io.write_string(ew, " [")
			_, _ = io.write_string(ew, d.file)
			_ = io.write_byte(ew, ']')
		}
		if len(d.hint) > 0 {
			_, _ = io.write_string(ew, " | hint: ")
			_write_single_line(ew, d.hint)
		}
		_ = io.write_byte(ew, '\n')
	}

	return ew_state.err
}

// Strict RFC 8259 JSONL format:
// - Per-mutant records: `{"type":"mutate_mutant",...}`
// - Per-diagnostic records (if any): `{"type":"mutate_diagnostic",...}`
// - Final summary record: `{"type":"mutate_summary",...}`
format_mutate_result_jsonl :: proc(w: io.Writer, res: ^Mutate_Result) -> io.Error {
	if res == nil {
		return .None
	}

	ew_state := _Err_Writer_State{inner = w}
	ew := io.Writer{procedure = _err_writer_proc, data = &ew_state}

	for m in res.mutants {
		_, _ = io.write_string(ew, `{"type":"mutate_mutant","id":`)
		_ = fmt.wprintf(ew, `%d,"hash":"%016x","file":`, m.id, m.hash)
		_ = test_core.write_json_string(ew, m.file_rel)
		_ = fmt.wprintf(
			ew,
			`,"line":%d,"col":%d,"end_line":%d,"end_col":%d,"mutator":`,
			m.line,
			m.col,
			m.end_line,
			m.end_col,
		)
		_ = test_core.write_json_string(ew, m.mutator)
		_, _ = io.write_string(ew, `,"status":`)
		_ = test_core.write_json_string(ew, mutant_status_name(m.status))
		_, _ = io.write_string(ew, `,"original":`)
		_ = test_core.write_json_string(ew, m.original)
		_, _ = io.write_string(ew, `,"replacement":`)
		_ = test_core.write_json_string(ew, m.replacement)
		_, _ = io.write_string(ew, `,"killing_test":`)
		_ = test_core.write_json_string(ew, m.killing_test)
		if len(m.error_message) > 0 || m.status == .Runtime_Error {
			_, _ = io.write_string(ew, `,"error_message":`)
			err_msg := m.error_message if len(m.error_message) > 0 else m.killing_test
			_ = test_core.write_json_string(ew, err_msg)
		}
		_ = fmt.wprintf(
			ew,
			`,"duration_ms":%d,"tests":%d,"static_hit":%s,"from_cache":%s`,
			m.duration_ms,
			len(m.covering_tests),
			"true" if m.is_static_hit else "false",
			"true" if m.from_cache else "false",
		)
		_, _ = io.write_string(ew, "}\n")
	}

	for d in res.diagnostics {
		_, _ = io.write_string(ew, `{"type":"mutate_diagnostic","code":"`)
		_ = diag.code_write(ew, d.code)
		_, _ = io.write_string(ew, `","message":`)
		_ = test_core.write_json_string(ew, d.message)
		_, _ = io.write_string(ew, `,"hint":`)
		_ = test_core.write_json_string(ew, d.hint)
		_, _ = io.write_string(ew, `,"file":`)
		_ = test_core.write_json_string(ew, d.file)
		_, _ = io.write_string(ew, "}\n")
	}

	s := res.summary
	_, _ = io.write_string(ew, `{"type":"mutate_summary","ok":`)
	_, _ = io.write_string(ew, "true" if res.ok else "false")
	if s.has_score {
		_ = fmt.wprintf(ew, `,"score":%.2f`, s.score)
	} else {
		_, _ = io.write_string(ew, `,"score":null`)
	}
	_ = fmt.wprintf(
		ew,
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
	_, _ = io.write_string(ew, "}\n")

	return ew_state.err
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
