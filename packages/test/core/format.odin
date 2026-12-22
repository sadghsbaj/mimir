#+vet explicit-allocators
package test_core

import "core:fmt"
import "core:io"
import "core:unicode/utf8"
import "mimir:diag"

// Writes strict RFC 8259 JSON-escaped string content (without surrounding quotes) to `w`.
// Replaces any invalid UTF-8 byte sequence with `\uFFFD` so output is always valid UTF-8 JSON.
write_json_string_content :: proc(w: io.Writer, s: string) -> io.Error {
	hex := "0123456789abcdef"
	seg_start := 0
	i := 0
	for i < len(s) {
		b := s[i]
		if b >= 0x80 {
			r, size := utf8.decode_rune_in_string(s[i:])
			if r == utf8.RUNE_ERROR && size == 1 {
				if i > seg_start {
					io.write_string(w, s[seg_start:i]) or_return
				}
				io.write_string(w, `\uFFFD`) or_return
				i += 1
				seg_start = i
				continue
			}
			i += size
			continue
		}
		esc := ""
		switch b {
		case '"':
			esc = `\"`
		case '\\':
			esc = `\\`
		case '\b':
			esc = `\b`
		case '\f':
			esc = `\f`
		case '\n':
			esc = `\n`
		case '\r':
			esc = `\r`
		case '\t':
			esc = `\t`
		case:
			if b < 0x20 {
				if i > seg_start {
					io.write_string(w, s[seg_start:i]) or_return
				}
				buf := [6]u8{'\\', 'u', '0', '0', hex[(b >> 4) & 0xf], hex[b & 0xf]}
				io.write(w, buf[:]) or_return
				i += 1
				seg_start = i
				continue
			}
			i += 1
			continue
		}
		if i > seg_start {
			io.write_string(w, s[seg_start:i]) or_return
		}
		io.write_string(w, esc) or_return
		i += 1
		seg_start = i
	}
	if seg_start < len(s) {
		io.write_string(w, s[seg_start:]) or_return
	}
	return .None
}

// Writes a strict RFC 8259 JSON-escaped quoted string to `w`.
write_json_string :: proc(w: io.Writer, s: string) -> io.Error {
	io.write_byte(w, '"') or_return
	write_json_string_content(w, s) or_return
	return io.write_byte(w, '"')
}

// Formats `res` in the requested output format (`.Compact` or `.Jsonl`).
format_run_result :: proc(w: io.Writer, res: ^Test_Run_Result, format: Output_Format) {
	switch format {
	case .Compact:
		format_run_result_compact(w, res)
	case .Jsonl:
		format_run_result_jsonl(w, res)
	}
}

// Compact AI-first test report: zero prose fluff, exact locations, diff, top-3 frames, summary.
format_run_result_compact :: proc(w: io.Writer, res: ^Test_Run_Result) {
	if res == nil {
		return
	}

	if len(res.stderr_tail) > 0 {
		_, _ = io.write_string(w, `,"stderr_tail":`)
		_ = write_json_string(w, res.stderr_tail)
	}
	if len(res.stdout_tail) > 0 && (res.status == .Runner_Error || res.status == .Timeout || (res.status == .Fail && len(res.failures) == 0)) {
		_, _ = io.write_string(w, `,"stdout_tail":`)
		_ = write_json_string(w, res.stdout_tail)
	}
	if res.has_scope {
		_ = fmt.wprintf(
			w,
			"scope: %s changed=%d impacted=%d",
			res.scope.scope if len(res.scope.scope) > 0 else "all",
			len(res.scope.changed_files),
			len(res.scope.impacted_tests),
		)
		if res.scope.escalated {
			_, _ = io.write_string(w, " escalated=true")
			if len(res.scope.escalation_reason) > 0 {
				_, _ = io.write_string(w, " reason=")
				_, _ = io.write_string(w, res.scope.escalation_reason)
			}
		}
		_ = io.write_byte(w, '\n')
	}

	for f in res.failures {
		_, _ = io.write_string(w, "FAIL ")
		if len(f.file) > 0 {
			_, _ = io.write_string(w, f.file)
			if f.line > 0 {
				_ = fmt.wprintf(w, ":%d", f.line)
				if f.col > 0 {
					_ = fmt.wprintf(w, ":%d", f.col)
				}
			}
			_ = io.write_byte(w, ' ')
		}
		if len(f.suite) > 0 {
			_, _ = io.write_string(w, f.suite)
			_, _ = io.write_string(w, " > ")
		}
		_, _ = io.write_string(w, f.name)
		if f.kind != .Assertion {
			_ = fmt.wprintf(w, " [%s]", failure_kind_name(f.kind))
		}
		_ = io.write_byte(w, '\n')

		if len(f.message) > 0 {
			_, _ = io.write_string(w, "  msg: ")
			_write_single_line(w, f.message)
			_ = io.write_byte(w, '\n')
		}
		if len(f.expected) > 0 || len(f.got) > 0 {
			_, _ = io.write_string(w, "  expected: ")
			_write_single_line(w, f.expected)
			_, _ = io.write_string(w, " | got: ")
			_write_single_line(w, f.got)
			_ = io.write_byte(w, '\n')
		}
		for fr in f.frames {
			_, _ = io.write_string(w, "  at ")
			_, _ = io.write_string(w, fr.file)
			if fr.line > 0 {
				_ = fmt.wprintf(w, ":%d", fr.line)
				if fr.col > 0 {
					_ = fmt.wprintf(w, ":%d", fr.col)
				}
			}
			if len(fr.func) > 0 {
				_, _ = io.write_string(w, " (")
				_, _ = io.write_string(w, fr.func)
				_ = io.write_byte(w, ')')
			}
			_ = io.write_byte(w, '\n')
		}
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

	// P2: Surface stderr_tail on Timeout as well as Runner_Error (and unexplained Fail).
	if (res.status == .Runner_Error || res.status == .Timeout || (res.status == .Fail && len(res.failures) == 0)) &&
	   len(res.stderr_tail) > 0 {
		_, _ = io.write_string(w, "stderr: ")
		_write_single_line(w, res.stderr_tail)
		_ = io.write_byte(w, '\n')
	}

	_ = fmt.wprintf(
		w,
		"test: %s passed=%d failed=%d skipped=%d total=%d suites=%d/%d duration=%dms\n",
		test_status_name(res.status),
		res.passed,
		res.failed,
		res.skipped,
		res.total,
		res.suites_passed,
		res.suites_total,
		res.duration_ms,
	)
}

// Strict RFC 8259 JSONL format (`test_failure`, `test_diagnostic`, `test_summary`).
format_run_result_jsonl :: proc(w: io.Writer, res: ^Test_Run_Result) {
	if res == nil {
		return
	}

	for f in res.failures {
		_, _ = io.write_string(w, `{"type":"test_failure","file":`)
		_ = write_json_string(w, f.file)
		_ = fmt.wprintf(w, `,"line":%d,"col":%d,"suite":`, f.line, f.col)
		_ = write_json_string(w, f.suite)
		_, _ = io.write_string(w, `,"name":`)
		_ = write_json_string(w, f.name)
		_, _ = io.write_string(w, `,"kind":`)
		_ = write_json_string(w, failure_kind_name(f.kind))
		_, _ = io.write_string(w, `,"message":`)
		_ = write_json_string(w, f.message)
		_, _ = io.write_string(w, `,"expected":`)
		_ = write_json_string(w, f.expected)
		_, _ = io.write_string(w, `,"got":`)
		_ = write_json_string(w, f.got)
		_, _ = io.write_string(w, `,"frames":[`)
		for fr, i in f.frames {
			if i > 0 {
				_ = io.write_byte(w, ',')
			}
			_, _ = io.write_string(w, `{"file":`)
			_ = write_json_string(w, fr.file)
			_ = fmt.wprintf(w, `,"line":%d,"col":%d,"func":`, fr.line, fr.col)
			_ = write_json_string(w, fr.func)
			_ = io.write_byte(w, '}')
		}
		_, _ = io.write_string(w, "]}\n")
	}

	for d in res.diagnostics {
		_, _ = io.write_string(w, `{"type":"test_diagnostic","code":"`)
		_ = diag.code_write(w, d.code)
		_, _ = io.write_string(w, `","message":`)
		_ = write_json_string(w, d.message)
		_, _ = io.write_string(w, `,"hint":`)
		_ = write_json_string(w, d.hint)
		_, _ = io.write_string(w, `,"file":`)
		_ = write_json_string(w, d.file)
		_, _ = io.write_string(w, "}\n")
	}

	_, _ = io.write_string(w, `{"type":"test_summary","status":`)
	_ = write_json_string(w, test_status_name(res.status))
	_, _ = io.write_string(w, `,"runner":`)
	_ = write_json_string(w, runner_kind_name(res.runner))
	_ = fmt.wprintf(
		w,
		`,"exit_code":%d,"signal":%d,"timed_out":%s,"duration_ms":%d,"passed":%d,"failed":%d,"skipped":%d,"todo":%d,"total":%d,"suites_passed":%d,"suites_failed":%d,"suites_total":%d,"report_valid":%s`,
		res.exit_code,
		res.signal,
		"true" if res.timed_out else "false",
		res.duration_ms,
		res.passed,
		res.failed,
		res.skipped,
		res.todo,
		res.total,
		res.suites_passed,
		res.suites_failed,
		res.suites_total,
		"true" if res.report_valid else "false",
	)
	if len(res.stderr_tail) > 0 {
		_, _ = io.write_string(w, `,"stderr_tail":`)
		_ = write_json_string(w, res.stderr_tail)
	}
	if len(res.stdout_tail) > 0 && (res.status == .Runner_Error || res.status == .Timeout || (res.status == .Fail && len(res.failures) == 0)) {
		_, _ = io.write_string(w, `,"stdout_tail":`)
		_ = write_json_string(w, res.stdout_tail)
	}
	if res.has_scope {
		_, _ = io.write_string(w, `,"scope":{"scope":`)
		_ = write_json_string(w, res.scope.scope)
		_ = fmt.wprintf(
			w,
			`,"escalated":%s,"escalation_reason":`,
			"true" if res.scope.escalated else "false",
		)
		_ = write_json_string(w, res.scope.escalation_reason)
		_, _ = io.write_string(w, `,"changed_files":[`)
		for cf, i in res.scope.changed_files {
			if i > 0 {
				_ = io.write_byte(w, ',')
			}
			_ = write_json_string(w, cf)
		}
		_, _ = io.write_string(w, `],"impacted_tests":[`)
		for it, i in res.scope.impacted_tests {
			if i > 0 {
				_ = io.write_byte(w, ',')
			}
			_ = write_json_string(w, it)
		}
		_, _ = io.write_string(w, "]}")
	}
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
