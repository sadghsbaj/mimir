#+vet explicit-allocators
package browser_runner

import "core:fmt"
import "core:mem"
import "core:strings"
import cdp "mimir_browser:cdp"

// Compact, AI-agent-first text report (high signal per token, zero prose narrative).
@(require_results)
format_report_text :: proc(res: ^Run_Result, allocator: mem.Allocator) -> string {
	if res == nil {
		return ""
	}
	b := strings.builder_make(0, 512, allocator)
	defer strings.builder_destroy(&b)

	status := "PASS" if res.passed else "FAIL"
	fmt.sbprintf(
		&b,
		"%s scenario=%q steps=%d/%d ms=%.1f run_id=%s run_dir=%s\n",
		status,
		res.scenario_name,
		res.passed_steps,
		res.total_steps,
		res.duration_ms,
		res.run_id,
		res.run_dir,
	)
	if len(res.error_code) > 0 || len(res.error_detail) > 0 {
		fmt.sbprintf(&b, "  error code=%s msg=%q\n", res.error_code, res.error_detail)
	}
	if len(res.failure_screenshot) > 0 {
		fmt.sbprintf(&b, "  failure_screenshot=%s\n", res.failure_screenshot)
	}
	if len(res.failure_snapshot) > 0 {
		strings.write_string(&b, "  failure_snapshot:\n")
		lines := strings.split(res.failure_snapshot, "\n", allocator)
		limit := min(len(lines), 30)
		for i in 0 ..< limit {
			if len(lines[i]) > 0 {
				fmt.sbprintf(&b, "    %s\n", lines[i])
			}
		}
		delete(lines, allocator)
	}
	if len(res.failure_recording) > 0 {
		fmt.sbprintf(&b, "  failure_recording=%s\n", res.failure_recording)
	}

	for st in res.steps {
		mark := "OK" if st.ok else "ERR"
		fmt.sbprintf(&b, "  [%d] %s %s ms=%.1f", st.index, mark, st.action, st.duration_ms)
		if len(st.name) > 0 {
			fmt.sbprintf(&b, " name=%q", st.name)
		}
		if len(st.artifact_path) > 0 {
			fmt.sbprintf(&b, " artifact=%s", st.artifact_path)
		}
		if !st.ok {
			fmt.sbprintf(&b, " code=%s msg=%q", st.error_code, st.error_msg)
		}
		strings.write_byte(&b, '\n')

		// B-P1-10: Surface step output (eval/snapshot/recording warning) concisely!
		if len(st.output) > 0 {
			if !strings.contains_any(st.output, "\r\n") && len(st.output) <= 200 {
				fmt.sbprintf(&b, "    output=%s\n", st.output)
			} else {
				strings.write_string(&b, "    output:\n")
				lines := strings.split(st.output, "\n", allocator)
				limit := min(len(lines), 30)
				for i in 0 ..< limit {
					if len(lines[i]) > 0 {
						fmt.sbprintf(&b, "      %s\n", lines[i])
					}
				}
				delete(lines, allocator)
			}
		}

		if !st.ok {
			if len(st.failure_screenshot) > 0 {
				fmt.sbprintf(&b, "    failure_screenshot=%s\n", st.failure_screenshot)
			}
			if len(st.failure_snapshot) > 0 {
				strings.write_string(&b, "    failure_snapshot:\n")
				lines := strings.split(st.failure_snapshot, "\n", allocator)
				limit := min(len(lines), 30)
				for i in 0 ..< limit {
					if len(lines[i]) > 0 {
						fmt.sbprintf(&b, "      %s\n", lines[i])
					}
				}
				delete(lines, allocator)
			}
		}
	}

	if !res.passed {
		if len(res.console_tail) > 0 {
			strings.write_string(&b, "  console_tail:\n")
			for ce in res.console_tail {
				fmt.sbprintf(&b, "    [%s] %s\n", ce.level, ce.text)
			}
		}
		if len(res.exceptions) > 0 {
			strings.write_string(&b, "  exceptions:\n")
			for ex in res.exceptions {
				fmt.sbprintf(&b, "    %s (%s:%d:%d)\n", ex.text, ex.url, ex.line, ex.column)
			}
		}
		if len(res.network_errors) > 0 {
			strings.write_string(&b, "  network_errors:\n")
			for ne in res.network_errors {
				fmt.sbprintf(&b, "    %s %s status=%d err=%q\n", ne.method, ne.url, ne.status, ne.error_text)
			}
		}
	}

	out, _ := strings.clone(strings.to_string(b), allocator)
	return out
}

// Strict RFC 8259 JSONL reporter: one JSON object per step + final summary line.
@(require_results)
format_report_jsonl :: proc(res: ^Run_Result, allocator: mem.Allocator) -> string {
	if res == nil {
		return ""
	}
	b := strings.builder_make(0, 1024, allocator)
	defer strings.builder_destroy(&b)

	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 512, allocator) != .None {
		return ""
	}
	defer cdp.jw_destroy(&w)

	for st in res.steps {
		cdp.jw_reset(&w)
		cdp.jw_begin_object(&w)
		cdp.jw_kv_string(&w, "type", "step")
		cdp.jw_kv_int(&w, "index", i64(st.index))
		cdp.jw_kv_string(&w, "action", st.action)
		if len(st.name) > 0 {
			cdp.jw_kv_string(&w, "name", st.name)
		}
		cdp.jw_kv_bool(&w, "ok", st.ok)
		cdp.jw_kv_float(&w, "duration_ms", st.duration_ms)
		if len(st.output) > 0 {
			cdp.jw_kv_string(&w, "output", st.output)
		}
		if len(st.artifact_path) > 0 {
			cdp.jw_kv_string(&w, "artifact", st.artifact_path)
		}
		if !st.ok {
			cdp.jw_kv_string(&w, "error_code", st.error_code)
			cdp.jw_kv_string(&w, "error", st.error_msg)
			if len(st.failure_screenshot) > 0 {
				cdp.jw_kv_string(&w, "failure_screenshot", st.failure_screenshot)
			}
			if len(st.failure_snapshot) > 0 {
				cdp.jw_kv_string(&w, "failure_snapshot", st.failure_snapshot)
			}
		}
		cdp.jw_end_object(&w)
		strings.write_string(&b, cdp.jw_string(&w))
		strings.write_byte(&b, '\n')
	}

	// Summary JSONL line.
	cdp.jw_reset(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "type", "summary")
	cdp.jw_kv_string(&w, "scenario", res.scenario_name)
	cdp.jw_kv_string(&w, "run_id", res.run_id)
	cdp.jw_kv_string(&w, "run_dir", res.run_dir)
	cdp.jw_kv_bool(&w, "passed", res.passed)
	cdp.jw_kv_int(&w, "total_steps", i64(res.total_steps))
	cdp.jw_kv_int(&w, "passed_steps", i64(res.passed_steps))
	cdp.jw_kv_int(&w, "failed_step", i64(res.failed_step))
	cdp.jw_kv_float(&w, "duration_ms", res.duration_ms)
	if len(res.error_code) > 0 {
		cdp.jw_kv_string(&w, "error_code", res.error_code)
	}
	if len(res.error_detail) > 0 {
		cdp.jw_kv_string(&w, "error", res.error_detail)
	}
	if len(res.failure_screenshot) > 0 {
		cdp.jw_kv_string(&w, "failure_screenshot", res.failure_screenshot)
	}
	if len(res.failure_snapshot) > 0 {
		cdp.jw_kv_string(&w, "failure_snapshot", res.failure_snapshot)
	}
	if len(res.failure_recording) > 0 {
		cdp.jw_kv_string(&w, "failure_recording", res.failure_recording)
	}

	cdp.jw_key(&w, "console_tail")
	cdp.jw_begin_array(&w)
	for ce in res.console_tail {
		cdp.jw_begin_object(&w)
		cdp.jw_kv_string(&w, "level", ce.level)
		cdp.jw_kv_string(&w, "text", ce.text)
		cdp.jw_end_object(&w)
	}
	cdp.jw_end_array(&w)

	cdp.jw_key(&w, "network_errors")
	cdp.jw_begin_array(&w)
	for ne in res.network_errors {
		cdp.jw_begin_object(&w)
		cdp.jw_kv_string(&w, "method", ne.method)
		cdp.jw_kv_string(&w, "url", ne.url)
		cdp.jw_kv_int(&w, "status", ne.status)
		cdp.jw_kv_string(&w, "error", ne.error_text)
		cdp.jw_end_object(&w)
	}
	cdp.jw_end_array(&w)

	cdp.jw_key(&w, "exceptions")
	cdp.jw_begin_array(&w)
	for ex in res.exceptions {
		cdp.jw_begin_object(&w)
		cdp.jw_kv_string(&w, "text", ex.text)
		cdp.jw_kv_string(&w, "url", ex.url)
		cdp.jw_kv_int(&w, "line", ex.line)
		cdp.jw_kv_int(&w, "column", ex.column)
		cdp.jw_end_object(&w)
	}
	cdp.jw_end_array(&w)

	cdp.jw_end_object(&w)
	strings.write_string(&b, cdp.jw_string(&w))
	strings.write_byte(&b, '\n')

	out, _ := strings.clone(strings.to_string(b), allocator)
	return out
}
