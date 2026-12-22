#+vet explicit-allocators
package fuzz

import "core:io"
import "core:strconv"
import "core:unicode/utf8"
import "mimir:diag"

@(private = "file")
_write_str :: #force_inline proc(w: io.Writer, s: string) -> io.Error {
	if len(s) == 0 {
		return .None
	}
	_, err := io.write_string(w, s)
	return err
}

@(private = "file")
_write_u64 :: proc(w: io.Writer, v: u64) -> io.Error {
	buf: [32]u8 = ---
	return _write_str(w, strconv.write_uint(buf[:], v, 10))
}

@(private = "file")
_write_json_string :: proc(w: io.Writer, s: string) -> io.Error {
	if err := _write_str(w, `"`); err != .None {
		return err
	}
	hex := "0123456789abcdef"
	chunk_start := 0
	for i := 0; i < len(s); {
		ch := s[i]
		if ch < 0x80 {
			if ch >= 0x20 && ch != '"' && ch != '\\' {
				i += 1
				continue
			}
			if i > chunk_start {
				if err := _write_str(w, s[chunk_start:i]); err != .None {
					return err
				}
			}
			esc_err: io.Error
			switch ch {
			case '"':
				esc_err = _write_str(w, `\"`)
			case '\\':
				esc_err = _write_str(w, `\\`)
			case '\b':
				esc_err = _write_str(w, `\b`)
			case '\f':
				esc_err = _write_str(w, `\f`)
			case '\n':
				esc_err = _write_str(w, `\n`)
			case '\r':
				esc_err = _write_str(w, `\r`)
			case '\t':
				esc_err = _write_str(w, `\t`)
			case:
				esc: [6]u8 = {'\\', 'u', '0', '0', hex[ch >> 4], hex[ch & 0x0F]}
				esc_err = _write_str(w, string(esc[:]))
			}
			if esc_err != .None {
				return esc_err
			}
			i += 1
			chunk_start = i
			continue
		}

		// Non-ASCII byte: validate UTF-8 sequence; emit \uFFFD on invalid bytes (strict RFC 8259).
		r, width := utf8.decode_rune_in_string(s[i:])
		if r == utf8.RUNE_ERROR && width == 1 {
			if i > chunk_start {
				if err := _write_str(w, s[chunk_start:i]); err != .None {
					return err
				}
			}
			if err := _write_str(w, `\uFFFD`); err != .None {
				return err
			}
			i += 1
			chunk_start = i
			continue
		}
		i += width
	}
	if chunk_start < len(s) {
		if err := _write_str(w, s[chunk_start:]); err != .None {
			return err
		}
	}
	return _write_str(w, `"`)
}

@(private = "file")
_write_diag_code :: proc(w: io.Writer, code: diag.Diag_Code) -> io.Error {
	if code == diag.DIAG_NONE {
		return _write_str(w, "X0000")
	}
	if err := _write_str(w, "X"); err != .None {
		return err
	}
	return _write_u64(w, u64(code))
}

@(private = "file", require_results)
_is_ascii_js_ident :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	c0 := s[0]
	if !((c0 >= 'A' && c0 <= 'Z') || (c0 >= 'a' && c0 <= 'z') || c0 == '_' || c0 == '$') {
		return false
	}
	for i := 1; i < len(s); i += 1 {
		c := s[i]
		if !((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '$') {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_write_proto_prop :: proc(w: io.Writer, proto_name, key: string) -> io.Error {
	if err := _write_str(w, proto_name); err != .None {
		return err
	}
	if _is_ascii_js_ident(key) {
		if err := _write_str(w, "."); err != .None {
			return err
		}
		return _write_str(w, key)
	}
	if err := _write_str(w, "["); err != .None {
		return err
	}
	if err := _write_json_string(w, key); err != .None {
		return err
	}
	return _write_str(w, "]")
}

// Write a compact, token-efficient, AI-agent-first text summary of a Fuzz_Report.
@(require_results)
format_fuzz_report :: proc(w: io.Writer, report: ^Fuzz_Report) -> io.Error {
	if report == nil {
		return .None
	}

	verdict := "PASS" if report.passed else "FAIL"
	if err := _write_str(w, "fuzz "); err != .None {
		return err
	}
	if err := _write_str(w, verdict); err != .None {
		return err
	}
	if err := _write_str(w, " | seed="); err != .None {
		return err
	}
	if err := _write_u64(w, report.seed); err != .None {
		return err
	}
	if err := _write_str(w, " runs="); err != .None {
		return err
	}
	if err := _write_u64(w, report.total_runs); err != .None {
		return err
	}
	if err := _write_str(w, " edges="); err != .None {
		return err
	}
	if err := _write_u64(w, u64(report.total_edges)); err != .None {
		return err
	}
	if err := _write_str(w, " elapsed_ms="); err != .None {
		return err
	}
	if err := _write_u64(w, report.elapsed_ms); err != .None {
		return err
	}
	if report.elapsed_ms > 0 {
		eps := (report.total_runs * 1000) / report.elapsed_ms
		if err := _write_str(w, " execs_per_sec="); err != .None {
			return err
		}
		if err := _write_u64(w, eps); err != .None {
			return err
		}
	}
	if err := _write_str(w, " findings="); err != .None {
		return err
	}
	if err := _write_u64(w, u64(len(report.findings))); err != .None {
		return err
	}
	if err := _write_str(w, "\n"); err != .None {
		return err
	}

	for tr in report.targets {
		status := "ok" if tr.passed else "FAIL"
		if err := _write_str(w, "  ["); err != .None {
			return err
		}
		if err := _write_str(w, status); err != .None {
			return err
		}
		if err := _write_str(w, "] "); err != .None {
			return err
		}
		if err := _write_str(w, tr.target_id); err != .None {
			return err
		}
		if err := _write_str(w, " runs="); err != .None {
			return err
		}
		if err := _write_u64(w, tr.runs); err != .None {
			return err
		}
		if err := _write_str(w, " edges="); err != .None {
			return err
		}
		if err := _write_u64(w, u64(tr.edges_covered)); err != .None {
			return err
		}
		if err := _write_str(w, " corpus="); err != .None {
			return err
		}
		if err := _write_u64(w, u64(tr.corpus_size)); err != .None {
			return err
		}
		if err := _write_str(w, " ms="); err != .None {
			return err
		}
		if err := _write_u64(w, tr.elapsed_ms); err != .None {
			return err
		}
		if err := _write_str(w, "\n"); err != .None {
			return err
		}
	}

	for f in report.findings {
		if err := _write_str(w, "finding "); err != .None {
			return err
		}
		if err := _write_diag_code(w, f.diag_code); err != .None {
			return err
		}
		if err := _write_str(w, " ["); err != .None {
			return err
		}
		if err := _write_str(w, oracle_name(f.oracle)); err != .None {
			return err
		}
		if err := _write_str(w, "] "); err != .None {
			return err
		}
		if err := _write_str(w, f.target_id); err != .None {
			return err
		}
		if err := _write_str(w, "\n  args: "); err != .None {
			return err
		}
		if err := _write_str(w, f.args_js); err != .None {
			return err
		}
		if f.shrink_steps > 0 {
			if err := _write_str(w, " (shrunk in "); err != .None {
				return err
			}
			if err := _write_u64(w, u64(f.shrink_steps)); err != .None {
				return err
			}
			if err := _write_str(w, " steps)"); err != .None {
				return err
			}
		}
		if err := _write_str(w, "\n"); err != .None {
			return err
		}
		if f.oracle == .Prototype_Pollution {
			if err := _write_str(w, "  polluted: "); err != .None {
				return err
			}
			if err := _write_proto_prop(w, f.polluted_target, f.polluted_key); err != .None {
				return err
			}
			if err := _write_str(w, "\n"); err != .None {
				return err
			}
		} else if len(f.error_name) > 0 || len(f.error_message) > 0 {
			if err := _write_str(w, "  error: "); err != .None {
				return err
			}
			if len(f.error_name) > 0 {
				if err := _write_str(w, f.error_name); err != .None {
					return err
				}
				if len(f.error_message) > 0 {
					if err := _write_str(w, ": "); err != .None {
						return err
					}
				}
			}
			if err := _write_str(w, f.error_message); err != .None {
				return err
			}
			if err := _write_str(w, "\n"); err != .None {
				return err
			}
		}
		if len(f.crash_file) > 0 {
			if err := _write_str(w, "  repro: mimir test fuzz --repro "); err != .None {
				return err
			}
			if err := _write_str(w, f.crash_file); err != .None {
				return err
			}
			if err := _write_str(w, "\n"); err != .None {
				return err
			}
		}
	}

	if len(report.diags.items) > 0 {
		if len(report.diag_sources) > 0 {
			if err := diag.format_bag_compact_multi(w, &report.diags, report.diag_sources[:]); err != .None {
				return err
			}
		} else {
			if err := diag.format_bag_compact(w, &report.diags); err != .None {
				return err
			}
		}
	}
	return .None
}

// Write a strict RFC 8259 JSONL representation of a Fuzz_Report (one JSON object per line).
@(require_results)
format_fuzz_report_jsonl :: proc(w: io.Writer, report: ^Fuzz_Report) -> io.Error {
	if report == nil {
		return .None
	}

	// Summary record.
	if err := _write_str(w, `{"type":"fuzz_summary","passed":`); err != .None {
		return err
	}
	if err := _write_str(w, "true" if report.passed else "false"); err != .None {
		return err
	}
	if err := _write_str(w, `,"seed":`); err != .None {
		return err
	}
	if err := _write_u64(w, report.seed); err != .None {
		return err
	}
	if err := _write_str(w, `,"runs":`); err != .None {
		return err
	}
	if err := _write_u64(w, report.total_runs); err != .None {
		return err
	}
	if err := _write_str(w, `,"edges":`); err != .None {
		return err
	}
	if err := _write_u64(w, u64(report.total_edges)); err != .None {
		return err
	}
	if err := _write_str(w, `,"elapsed_ms":`); err != .None {
		return err
	}
	if err := _write_u64(w, report.elapsed_ms); err != .None {
		return err
	}
	if err := _write_str(w, `,"findings":`); err != .None {
		return err
	}
	if err := _write_u64(w, u64(len(report.findings))); err != .None {
		return err
	}
	if err := _write_str(w, "}\n"); err != .None {
		return err
	}

	// Per-target records.
	for tr in report.targets {
		if err := _write_str(w, `{"type":"fuzz_target","target":`); err != .None {
			return err
		}
		if err := _write_json_string(w, tr.target_id); err != .None {
			return err
		}
		if err := _write_str(w, `,"file":`); err != .None {
			return err
		}
		if err := _write_json_string(w, tr.file_path); err != .None {
			return err
		}
		if err := _write_str(w, `,"export":`); err != .None {
			return err
		}
		if err := _write_json_string(w, tr.export_name); err != .None {
			return err
		}
		if err := _write_str(w, `,"passed":`); err != .None {
			return err
		}
		if err := _write_str(w, "true" if tr.passed else "false"); err != .None {
			return err
		}
		if err := _write_str(w, `,"runs":`); err != .None {
			return err
		}
		if err := _write_u64(w, tr.runs); err != .None {
			return err
		}
		if err := _write_str(w, `,"edges":`); err != .None {
			return err
		}
		if err := _write_u64(w, u64(tr.edges_covered)); err != .None {
			return err
		}
		if err := _write_str(w, `,"corpus":`); err != .None {
			return err
		}
		if err := _write_u64(w, u64(tr.corpus_size)); err != .None {
			return err
		}
		if err := _write_str(w, `,"elapsed_ms":`); err != .None {
			return err
		}
		if err := _write_u64(w, tr.elapsed_ms); err != .None {
			return err
		}
		if err := _write_str(w, "}\n"); err != .None {
			return err
		}
	}

	// Finding records.
	for f in report.findings {
		if err := _write_str(w, `{"type":"fuzz_finding","code":`); err != .None {
			return err
		}
		if err := _write_str(w, `"`); err != .None {
			return err
		}
		if err := _write_diag_code(w, f.diag_code); err != .None {
			return err
		}
		if err := _write_str(w, `","oracle":`); err != .None {
			return err
		}
		if err := _write_json_string(w, oracle_name(f.oracle)); err != .None {
			return err
		}
		if err := _write_str(w, `,"target":`); err != .None {
			return err
		}
		if err := _write_json_string(w, f.target_id); err != .None {
			return err
		}
		if err := _write_str(w, `,"file":`); err != .None {
			return err
		}
		if err := _write_json_string(w, f.file_path); err != .None {
			return err
		}
		if err := _write_str(w, `,"export":`); err != .None {
			return err
		}
		if err := _write_json_string(w, f.export_name); err != .None {
			return err
		}
		if f.line > 0 {
			if err := _write_str(w, `,"line":`); err != .None {
				return err
			}
			if err := _write_u64(w, u64(f.line)); err != .None {
				return err
			}
			if f.col > 0 {
				if err := _write_str(w, `,"col":`); err != .None {
					return err
				}
				if err := _write_u64(w, u64(f.col)); err != .None {
					return err
				}
			}
		}
		if err := _write_str(w, `,"seed":`); err != .None {
			return err
		}
		if err := _write_u64(w, f.seed); err != .None {
			return err
		}
		if err := _write_str(w, `,"args":`); err != .None {
			return err
		}
		if err := _write_json_string(w, f.args_js); err != .None {
			return err
		}
		if err := _write_str(w, `,"error_name":`); err != .None {
			return err
		}
		if err := _write_json_string(w, f.error_name); err != .None {
			return err
		}
		if err := _write_str(w, `,"error_message":`); err != .None {
			return err
		}
		if err := _write_json_string(w, f.error_message); err != .None {
			return err
		}
		if err := _write_str(w, `,"stack":`); err != .None {
			return err
		}
		if err := _write_json_string(w, f.stack); err != .None {
			return err
		}
		if err := _write_str(w, `,"polluted_target":`); err != .None {
			return err
		}
		if err := _write_json_string(w, f.polluted_target); err != .None {
			return err
		}
		if err := _write_str(w, `,"polluted_key":`); err != .None {
			return err
		}
		if err := _write_json_string(w, f.polluted_key); err != .None {
			return err
		}
		if err := _write_str(w, `,"shrink_steps":`); err != .None {
			return err
		}
		if err := _write_u64(w, u64(f.shrink_steps)); err != .None {
			return err
		}
		if err := _write_str(w, `,"crash_file":`); err != .None {
			return err
		}
		if err := _write_json_string(w, f.crash_file); err != .None {
			return err
		}
		if err := _write_str(w, "}\n"); err != .None {
			return err
		}
	}

	if len(report.diags.items) > 0 {
		if len(report.diag_sources) > 0 {
			if err := diag.format_bag_jsonl_multi(w, &report.diags, report.diag_sources[:]); err != .None {
				return err
			}
		} else {
			if err := diag.format_bag_jsonl(w, &report.diags); err != .None {
				return err
			}
		}
	}
	return .None
}
