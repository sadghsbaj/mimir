#+vet explicit-allocators
package browser_chaos

import "core:fmt"
import "core:mem"
import "core:strings"
import cdp "mimir_browser:cdp"

// Ultra-compact AI-agent-first text report (high signal per token, deterministic seed always shown).
@(require_results)
format_chaos_report_text :: proc(res: ^Chaos_Result, allocator: mem.Allocator) -> string {
	if res == nil {
		return ""
	}
	b := strings.builder_make(0, 512, allocator)
	defer strings.builder_destroy(&b)

	status := "PASS" if res.passed else "FAIL"
	fmt.sbprintf(
		&b,
		"CHAOS %s mode=%s target=%q seed=0x%016x profiles=%d steps=%d states=%d findings=%d warnings=%d ms=%.1f\n",
		status,
		res.mode,
		res.target,
		res.seed,
		res.profiles_run,
		res.steps_executed,
		res.states_discovered,
		len(res.findings),
		len(res.warnings),
		res.duration_ms,
	)

	if len(res.error_code) > 0 || len(res.error_detail) > 0 {
		fmt.sbprintf(&b, "  E[%s] %s\n", res.error_code, res.error_detail)
	}

	for f in res.findings {
		fmt.sbprintf(&b, "  E[%s] profile=%s", f.code, f.profile)
		if f.step_index >= 0 {
			fmt.sbprintf(&b, " step=%d", f.step_index)
		}
		if len(f.url) > 0 {
			fmt.sbprintf(&b, " url=%q", f.url)
		}
		fmt.sbprintf(&b, " detail=%q", f.detail)
		if len(f.repro_path) > 0 {
			fmt.sbprintf(&b, " repro=%s (steps=%d/%d)", f.repro_path, f.shrunk_steps, f.original_steps)
		}
		strings.write_byte(&b, '\n')
	}

	for w in res.warnings {
		fmt.sbprintf(&b, "  W[%s] profile=%s", w.code, w.profile)
		if w.step_index >= 0 {
			fmt.sbprintf(&b, " step=%d", w.step_index)
		}
		fmt.sbprintf(&b, " detail=%q\n", w.detail)
	}

	out, _ := strings.clone(strings.to_string(b), allocator)
	return out
}

@(private = "file")
write_finding_jsonl :: proc(b: ^strings.Builder, w: ^cdp.JSON_Writer, f: ^Chaos_Finding, seed_hex: string) {
	cdp.jw_reset(w)
	cdp.jw_begin_object(w)
	cdp.jw_kv_string(w, "type", "chaos_finding")
	cdp.jw_kv_string(w, "code", f.code)
	cdp.jw_kv_string(w, "severity", f.severity)
	cdp.jw_kv_string(w, "profile", f.profile)
	if len(f.scenario) > 0 {
		cdp.jw_kv_string(w, "scenario", f.scenario)
	}
	cdp.jw_kv_string(w, "seed", seed_hex)
	cdp.jw_kv_int(w, "step_index", i64(f.step_index))
	if len(f.url) > 0 {
		cdp.jw_kv_string(w, "url", f.url)
	}
	cdp.jw_kv_string(w, "detail", f.detail)
	if len(f.repro_path) > 0 {
		cdp.jw_kv_string(w, "repro_path", f.repro_path)
		cdp.jw_kv_int(w, "shrunk_steps", i64(f.shrunk_steps))
		cdp.jw_kv_int(w, "original_steps", i64(f.original_steps))
	}
	cdp.jw_end_object(w)
	strings.write_string(b, cdp.jw_string(w))
	strings.write_byte(b, '\n')
}

// Strict RFC 8259 JSONL reporter (`chaos_finding` lines + final `chaos_summary` line).
@(require_results)
format_chaos_report_jsonl :: proc(res: ^Chaos_Result, allocator: mem.Allocator) -> string {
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

	seed_hex := format_seed_hex(res.seed, allocator)
	defer delete(seed_hex, allocator)

	for &f in res.findings {
		write_finding_jsonl(&b, &w, &f, seed_hex)
	}
	for &warn in res.warnings {
		write_finding_jsonl(&b, &w, &warn, seed_hex)
	}

	if len(res.error_code) > 0 {
		cdp.jw_reset(&w)
		cdp.jw_begin_object(&w)
		cdp.jw_kv_string(&w, "type", "chaos_error")
		cdp.jw_kv_bool(&w, "ok", false)
		cdp.jw_kv_string(&w, "code", res.error_code)
		cdp.jw_kv_string(&w, "error", res.error_detail)
		cdp.jw_end_object(&w)
		strings.write_string(&b, cdp.jw_string(&w))
		strings.write_byte(&b, '\n')
	}

	cdp.jw_reset(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "type", "chaos_summary")
	cdp.jw_kv_string(&w, "mode", res.mode)
	cdp.jw_kv_string(&w, "target", res.target)
	cdp.jw_kv_string(&w, "seed", seed_hex)
	cdp.jw_kv_bool(&w, "passed", res.passed)
	cdp.jw_kv_int(&w, "profiles_run", i64(res.profiles_run))
	cdp.jw_kv_int(&w, "steps_executed", i64(res.steps_executed))
	cdp.jw_kv_int(&w, "states_discovered", i64(res.states_discovered))
	cdp.jw_kv_int(&w, "findings_count", i64(len(res.findings)))
	cdp.jw_kv_int(&w, "warnings_count", i64(len(res.warnings)))
	cdp.jw_kv_float(&w, "duration_ms", res.duration_ms)
	cdp.jw_end_object(&w)
	strings.write_string(&b, cdp.jw_string(&w))
	strings.write_byte(&b, '\n')

	out, _ := strings.clone(strings.to_string(b), allocator)
	return out
}

// Strict RFC 8259 JSONL error line (`chaos_error`).
@(require_results)
format_chaos_error_jsonl :: proc(code: string, msg: string, allocator: mem.Allocator) -> string {
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 160 + len(msg), allocator) != .None {
		return ""
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "type", "chaos_error")
	cdp.jw_kv_bool(&w, "ok", false)
	cdp.jw_kv_string(&w, "code", code)
	cdp.jw_kv_string(&w, "error", msg)
	cdp.jw_end_object(&w)
	out, _ := strings.concatenate({cdp.jw_string(&w), "\n"}, allocator)
	return out
}
