#+vet explicit-allocators
package mimir_perf

import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

// =============================================================================
// Compact Human / AI-Agent-First Unit Formatting
// =============================================================================

@(require_results)
format_duration_ns :: proc(ns: f64, alloc: mem.Allocator) -> string {
	v := ns if (!math.is_nan(ns) && !math.is_inf(ns, 0)) else 0.0
	av := math.abs(v)
	if av < 1_000.0 {
		return fmt.aprintf("%.1fns", v, allocator = alloc)
	}
	if av < 1_000_000.0 {
		return fmt.aprintf("%.2fus", v / 1_000.0, allocator = alloc)
	}
	if av < 1_000_000_000.0 {
		return fmt.aprintf("%.2fms", v / 1_000_000.0, allocator = alloc)
	}
	return fmt.aprintf("%.2fs", v / 1_000_000_000.0, allocator = alloc)
}

@(require_results)
format_bytes :: proc(b: f64, alloc: mem.Allocator) -> string {
	v := b if (!math.is_nan(b) && !math.is_inf(b, 0)) else 0.0
	av := math.abs(v)
	if av < 1024.0 {
		return fmt.aprintf("%.0fB", v, allocator = alloc)
	}
	if av < 1024.0 * 1024.0 {
		return fmt.aprintf("%.1fKB", v / 1024.0, allocator = alloc)
	}
	return fmt.aprintf("%.2fMB", v / (1024.0 * 1024.0), allocator = alloc)
}

@(private = "file")
_sb_write_json_str :: proc(sb: ^strings.Builder, s: string) {
	hex := "0123456789abcdef"
	strings.write_byte(sb, '"')
	start := 0
	i := 0
	n := len(s)
	for i < n {
		b := s[i]
		if b >= 0x20 && b < 0x80 && b != '"' && b != '\\' {
			i += 1
			continue
		}
		if b >= 0x80 {
			r, size := utf8.decode_rune_in_string(s[i:])
			if r == utf8.RUNE_ERROR && size == 1 {
				if i > start {
					strings.write_string(sb, s[start:i])
				}
				strings.write_string(sb, `\uFFFD`)
				i += 1
				start = i
			} else {
				i += size
			}
			continue
		}
		if i > start {
			strings.write_string(sb, s[start:i])
		}
		switch b {
		case '"':  strings.write_string(sb, `\"`)
		case '\\': strings.write_string(sb, `\\`)
		case '\b': strings.write_string(sb, `\b`)
		case '\f': strings.write_string(sb, `\f`)
		case '\n': strings.write_string(sb, `\n`)
		case '\r': strings.write_string(sb, `\r`)
		case '\t': strings.write_string(sb, `\t`)
		case:
			esc := [6]u8{'\\', 'u', '0', '0', hex[(b >> 4) & 0xF], hex[b & 0xF]}
			strings.write_string(sb, string(esc[:]))
		}
		i += 1
		start = i
	}
	if start < n {
		strings.write_string(sb, s[start:])
	}
	strings.write_byte(sb, '"')
}

@(private = "file")
_sb_write_f64 :: proc(sb: ^strings.Builder, v: f64, decimals: int = 3) {
	fv := v if (!math.is_nan(v) && !math.is_inf(v, 0)) else 0.0
	switch decimals {
	case 0: fmt.sbprintf(sb, "%.0f", fv)
	case 1: fmt.sbprintf(sb, "%.1f", fv)
	case 2: fmt.sbprintf(sb, "%.2f", fv)
	case 4: fmt.sbprintf(sb, "%.4f", fv)
	case:   fmt.sbprintf(sb, "%.3f", fv)
	}
}

@(private = "file")
_sb_write_opt_f64 :: proc(sb: ^strings.Builder, present: bool, v: f64, decimals: int = 2) {
	if !present {
		strings.write_string(sb, "null")
		return
	}
	_sb_write_f64(sb, v, decimals)
}

// Serialize `[]Hotspot_Entry` as a compact RFC 8259 JSON array (used by SQLite store and JSONL output).
@(require_results)
format_hotspots_json_array :: proc(hotspots: []Hotspot_Entry, alloc: mem.Allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, alloc)
	strings.write_byte(&sb, '[')
	for h, i in hotspots {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		strings.write_string(&sb, `{"fn":`)
		_sb_write_json_str(&sb, h.function_name)
		strings.write_string(&sb, `,"file":`)
		_sb_write_json_str(&sb, h.file)
		fmt.sbprintf(&sb, `,"line":%d,"self_pct":`, h.line)
		_sb_write_f64(&sb, h.self_pct, 2)
		strings.write_string(&sb, `,"total_pct":`)
		_sb_write_f64(&sb, h.total_pct, 2)
		fmt.sbprintf(&sb, `,"remapped":%s`, "true" if h.remapped else "false")
		strings.write_byte(&sb, '}')
	}
	strings.write_byte(&sb, ']')
	return strings.to_string(sb)
}

@(private = "file")
_write_alloc_json_array :: proc(sb: ^strings.Builder, hotspots: []Alloc_Entry) {
	strings.write_byte(sb, '[')
	for h, i in hotspots {
		if i > 0 {
			strings.write_byte(sb, ',')
		}
		strings.write_string(sb, `{"fn":`)
		_sb_write_json_str(sb, h.function_name)
		strings.write_string(sb, `,"file":`)
		_sb_write_json_str(sb, h.file)
		fmt.sbprintf(sb, `,"line":%d,"bytes_per_op":`, h.line)
		_sb_write_f64(sb, h.bytes_per_op, 1)
		strings.write_string(sb, `,"mb_per_sec":`)
		_sb_write_f64(sb, h.mb_per_sec, 2)
		strings.write_string(sb, `,"pct":`)
		_sb_write_f64(sb, h.pct, 2)
		strings.write_byte(sb, '}')
	}
	strings.write_byte(sb, ']')
}

// =============================================================================
// Stufe 1: Node / Library Text & JSONL Formatters
// =============================================================================

@(require_results)
format_node_report_text :: proc(rep: ^Node_Run_Report, alloc: mem.Allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, alloc)
	if rep == nil {
		return strings.to_string(sb)
	}

	for r in rep.results {
		if !r.ok {
			fmt.sbprintf(&sb, "FAIL %s [%s]: %s\n", r.target, perf_diag_code_string(r.error_code), r.error_message)
			continue
		}
		p50_s := format_duration_ns(r.stats.p50, alloc); defer delete(p50_s, alloc)
		p95_s := format_duration_ns(r.stats.p95, alloc); defer delete(p95_s, alloc)
		p99_s := format_duration_ns(r.stats.p99, alloc); defer delete(p99_s, alloc)
		fmt.sbprintf(
			&sb,
			"%s: p50=%s p95=%s p99=%s ops/s=%.0f cv=%.1f%% n=%d",
			r.target,
			p50_s,
			p95_s,
			p99_s,
			r.stats.ops_per_sec,
			r.stats.cv_pct,
			r.stats.count,
		)
		if r.has_heap {
			bop_s := format_bytes(r.heap.bytes_per_op, alloc); defer delete(bop_s, alloc)
			fmt.sbprintf(&sb, " | alloc=%s/op (%.1fMB/s)", bop_s, r.heap.mb_per_sec)
		}
		if r.has_cpu {
			fmt.sbprintf(&sb, " | GC=%.1f%%", r.cpu.gc_pct)
		}
		if r.leak.ran {
			if r.leak.leak_suspect {
				if r.leak.heap_leak_suspect && r.leak.ext_leak_suspect {
					hsl_s := format_bytes(r.leak.heap_ols.slope, alloc); defer delete(hsl_s, alloc)
					esl_s := format_bytes(r.leak.external_ols.slope, alloc); defer delete(esl_s, alloc)
					dom_ols := r.leak.external_ols if r.leak.external_ols.slope >= r.leak.heap_ols.slope else r.leak.heap_ols
					fmt.sbprintf(&sb, " | LEAK_SUSPECT (heap +%s/cyc, ext +%s/cyc R2=%.2f t=%.1f)", hsl_s, esl_s, dom_ols.r2, dom_ols.t_stat)
				} else if r.leak.ext_leak_suspect {
					sl_s := format_bytes(r.leak.external_ols.slope, alloc); defer delete(sl_s, alloc)
					fmt.sbprintf(&sb, " | LEAK_SUSPECT (ext +%s/cyc R2=%.2f t=%.1f)", sl_s, r.leak.external_ols.r2, r.leak.external_ols.t_stat)
				} else {
					sl_s := format_bytes(r.leak.heap_ols.slope, alloc); defer delete(sl_s, alloc)
					fmt.sbprintf(&sb, " | LEAK_SUSPECT (+%s/cyc R2=%.2f t=%.1f)", sl_s, r.leak.heap_ols.r2, r.leak.heap_ols.t_stat)
				}
			} else {
				strings.write_string(&sb, " | leak=ok")
			}
		}
		strings.write_byte(&sb, '\n')

		if r.has_cpu && len(r.cpu.hotspots) > 0 {
			strings.write_string(&sb, "  cpu:")
			for h, i in r.cpu.hotspots {
				if i > 0 {
					strings.write_string(&sb, ",")
				}
				if len(h.file) > 0 && h.line > 0 {
					fmt.sbprintf(&sb, " %s(%s:%d) %.1f%%/%.1f%%", h.function_name, h.file, h.line, h.self_pct, h.total_pct)
				} else {
					fmt.sbprintf(&sb, " %s %.1f%%/%.1f%%", h.function_name, h.self_pct, h.total_pct)
				}
			}
			strings.write_byte(&sb, '\n')
		}
		if r.has_heap && len(r.heap.hotspots) > 0 {
			strings.write_string(&sb, "  alloc:")
			for h, i in r.heap.hotspots {
				if i > 0 {
					strings.write_string(&sb, ",")
				}
				bop_s := format_bytes(h.bytes_per_op, alloc); defer delete(bop_s, alloc)
				if len(h.file) > 0 && h.line > 0 {
					fmt.sbprintf(&sb, " %s(%s:%d) %s/op", h.function_name, h.file, h.line, bop_s)
				} else {
					fmt.sbprintf(&sb, " %s %s/op", h.function_name, bop_s)
				}
			}
			strings.write_byte(&sb, '\n')
		}
	}

	for d in rep.diags {
		sev := "E" if d.severity == .Error else "W"
		if len(d.target) > 0 {
			fmt.sbprintf(&sb, "%s[%s] %s (%s): %s\n", sev, perf_diag_code_string(d.code), perf_diag_slug(d.code), d.target, d.message)
		} else {
			fmt.sbprintf(&sb, "%s[%s] %s: %s\n", sev, perf_diag_code_string(d.code), perf_diag_slug(d.code), d.message)
		}
	}

	return strings.to_string(sb)
}

@(require_results)
format_node_report_jsonl :: proc(rep: ^Node_Run_Report, alloc: mem.Allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, alloc)
	if rep == nil {
		return strings.to_string(sb)
	}

	for r in rep.results {
		strings.write_string(&sb, `{"type":"perf_bench","target":`)
		_sb_write_json_str(&sb, r.target)
		fmt.sbprintf(&sb, `,"ok":%s,"is_async":%s,"batch_ops":%d`, "true" if r.ok else "false", "true" if r.is_async else "false", r.batch_ops)
		if !r.ok {
			strings.write_string(&sb, `,"code":`)
			_sb_write_json_str(&sb, perf_diag_code_string(r.error_code))
			strings.write_string(&sb, `,"error":`)
			_sb_write_json_str(&sb, r.error_message)
			strings.write_string(&sb, "}\n")
			continue
		}
		strings.write_string(&sb, `,"stats":{"count":`)
		fmt.sbprintf(&sb, `%d,"min_ns":`, r.stats.count)
		_sb_write_f64(&sb, r.stats.min, 2)
		strings.write_string(&sb, `,"p50_ns":`)
		_sb_write_f64(&sb, r.stats.p50, 2)
		strings.write_string(&sb, `,"p95_ns":`)
		_sb_write_f64(&sb, r.stats.p95, 2)
		strings.write_string(&sb, `,"p99_ns":`)
		_sb_write_f64(&sb, r.stats.p99, 2)
		strings.write_string(&sb, `,"mean_ns":`)
		_sb_write_f64(&sb, r.stats.mean, 2)
		strings.write_string(&sb, `,"iqr_ns":`)
		_sb_write_f64(&sb, r.stats.iqr, 2)
		strings.write_string(&sb, `,"cv_pct":`)
		_sb_write_f64(&sb, r.stats.cv_pct, 2)
		strings.write_string(&sb, `,"ops_per_sec":`)
		_sb_write_f64(&sb, r.stats.ops_per_sec, 1)
		strings.write_byte(&sb, '}')

		if r.has_cpu {
			strings.write_string(&sb, `,"cpu":{"gc_pct":`)
			_sb_write_f64(&sb, r.cpu.gc_pct, 2)
			strings.write_string(&sb, `,"idle_pct":`)
			_sb_write_f64(&sb, r.cpu.idle_pct, 2)
			strings.write_string(&sb, `,"program_pct":`)
			_sb_write_f64(&sb, r.cpu.program_pct, 2)
			strings.write_string(&sb, `,"hotspots":`)
			hj := format_hotspots_json_array(r.cpu.hotspots, alloc)
			strings.write_string(&sb, hj)
			delete(hj, alloc)
			strings.write_byte(&sb, '}')
		}
		if r.has_heap {
			strings.write_string(&sb, `,"alloc":{"bytes_per_op":`)
			_sb_write_f64(&sb, r.heap.bytes_per_op, 1)
			strings.write_string(&sb, `,"mb_per_sec":`)
			_sb_write_f64(&sb, r.heap.mb_per_sec, 2)
			strings.write_string(&sb, `,"hotspots":`)
			_write_alloc_json_array(&sb, r.heap.hotspots)
			strings.write_byte(&sb, '}')
		}
		if r.leak.ran {
			use_ext_primary := r.leak.ext_leak_suspect && (!r.leak.heap_leak_suspect || r.leak.external_ols.slope >= r.leak.heap_ols.slope)
			primary_ols := r.leak.external_ols if use_ext_primary else r.leak.heap_ols
			strings.write_string(&sb, `,"leak":{`)
			fmt.sbprintf(
				&sb,
				`"cycles":%d,"ops_per_cycle":%d,"suspect":%s,"heap_suspect":%s,"external_suspect":%s,"heap_slope":`,
				r.leak.cycles,
				r.leak.ops_per_cycle,
				"true" if r.leak.leak_suspect else "false",
				"true" if r.leak.heap_leak_suspect else "false",
				"true" if r.leak.ext_leak_suspect else "false",
			)
			_sb_write_f64(&sb, r.leak.heap_ols.slope, 1)
			strings.write_string(&sb, `,"external_slope":`)
			_sb_write_f64(&sb, r.leak.external_ols.slope, 1)
			strings.write_string(&sb, `,"r2":`)
			_sb_write_f64(&sb, primary_ols.r2, 4)
			strings.write_string(&sb, `,"t_stat":`)
			_sb_write_f64(&sb, primary_ols.t_stat, 2)
			strings.write_string(&sb, `,"total_delta":`)
			_sb_write_f64(&sb, primary_ols.total_delta, 1)
			strings.write_string(&sb, `,"external_total_delta":`)
			_sb_write_f64(&sb, r.leak.external_ols.total_delta, 1)
			strings.write_byte(&sb, '}')
		}
		strings.write_string(&sb, "}\n")
	}

	for d in rep.diags {
		strings.write_string(&sb, `{"type":"perf_diag","code":`)
		_sb_write_json_str(&sb, perf_diag_code_string(d.code))
		strings.write_string(&sb, `,"slug":`)
		_sb_write_json_str(&sb, perf_diag_slug(d.code))
		strings.write_string(&sb, `,"severity":`)
		_sb_write_json_str(&sb, "error" if d.severity == .Error else "warning")
		strings.write_string(&sb, `,"target":`)
		_sb_write_json_str(&sb, d.target)
		strings.write_string(&sb, `,"message":`)
		_sb_write_json_str(&sb, d.message)
		strings.write_string(&sb, "}\n")
	}

	return strings.to_string(sb)
}

// =============================================================================
// Stufe 2: Browser E2E Text & JSONL Formatters
// =============================================================================

@(require_results)
format_browser_result_text :: proc(r: ^Browser_Perf_Result, alloc: mem.Allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, alloc)
	if r == nil {
		return strings.to_string(sb)
	}

	if !r.ok && len(r.duration_ms_arr) == 0 {
		fmt.sbprintf(&sb, "FAIL %s [%s]: %s\n", r.target, perf_diag_code_string(r.error_code), r.error_message)
	} else {
		fmt.sbprintf(&sb, "e2e %s: p50=%.2fms runs=%d", r.target, r.stats.p50, r.runs)
		if r.vitals.has_ttfb { fmt.sbprintf(&sb, " TTFB=%.1fms", r.vitals.ttfb_ms) }
		if r.vitals.has_fcp  { fmt.sbprintf(&sb, " FCP=%.1fms", r.vitals.fcp_ms) }
		if r.vitals.has_lcp  { fmt.sbprintf(&sb, " LCP=%.1fms", r.vitals.lcp_ms) }
		fmt.sbprintf(&sb, " CLS=%.3f TBT=%.1fms longtasks=%d\n", r.vitals.cls, r.vitals.tbt_ms, r.vitals.longtask_count)

		heap_s := format_bytes(r.metrics.js_heap_used_bytes, alloc); defer delete(heap_s, alloc)
		fmt.sbprintf(
			&sb,
			"  render: layout=%.0f (%.1fms) style=%.0f (%.1fms) script=%.1fms task=%.1fms | heap=%s nodes=%.0f listeners=%.0f",
			r.metrics.layout_count,
			r.metrics.layout_duration_ms,
			r.metrics.recalc_style_count,
			r.metrics.recalc_style_duration_ms,
			r.metrics.script_duration_ms,
			r.metrics.task_duration_ms,
			heap_s,
			r.metrics.nodes,
			r.metrics.js_event_listeners,
		)
		if r.metrics.layout_thrashing_suspect {
			strings.write_string(&sb, " | LAYOUT_THRASHING_SUSPECT")
		}
		strings.write_byte(&sb, '\n')

		if r.has_cpu && len(r.cpu.hotspots) > 0 {
			fmt.sbprintf(&sb, "  cpu (GC=%.1f%%):", r.cpu.gc_pct)
			for h, i in r.cpu.hotspots {
				if i > 0 { strings.write_string(&sb, ",") }
				if len(h.file) > 0 && h.line > 0 {
					fmt.sbprintf(&sb, " %s(%s:%d) %.1f%%/%.1f%%", h.function_name, h.file, h.line, h.self_pct, h.total_pct)
				} else {
					fmt.sbprintf(&sb, " %s %.1f%%/%.1f%%", h.function_name, h.self_pct, h.total_pct)
				}
			}
			strings.write_byte(&sb, '\n')
		}

		if r.leak.ran {
			status := "LEAK_SUSPECT" if r.leak.leak_suspect else "ok"
			fmt.sbprintf(
				&sb,
				"  leak (%d cycles): %s heap=%+.1fKB/cyc(R2=%.2f) nodes=%+.1f/cyc(R2=%.2f) listeners=%+.1f/cyc(R2=%.2f)\n",
				r.leak.cycles,
				status,
				r.leak.heap_ols.slope / 1024.0,
				r.leak.heap_ols.r2,
				r.leak.nodes_ols.slope,
				r.leak.nodes_ols.r2,
				r.leak.listeners_ols.slope,
				r.leak.listeners_ols.r2,
			)
		}
	}

	for d in r.diags {
		sev := "E" if d.severity == .Error else "W"
		fmt.sbprintf(&sb, "%s[%s] %s (%s): %s\n", sev, perf_diag_code_string(d.code), perf_diag_slug(d.code), d.target, d.message)
	}
	return strings.to_string(sb)
}

@(require_results)
format_browser_result_jsonl :: proc(r: ^Browser_Perf_Result, alloc: mem.Allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, alloc)
	if r == nil {
		return strings.to_string(sb)
	}

	strings.write_string(&sb, `{"type":"perf_e2e","target":`)
	_sb_write_json_str(&sb, r.target)
	strings.write_string(&sb, `,"url":`)
	_sb_write_json_str(&sb, r.url)
	fmt.sbprintf(&sb, `,"ok":%s,"runs":%d`, "true" if r.ok else "false", r.runs)
	if !r.ok && len(r.duration_ms_arr) == 0 {
		strings.write_string(&sb, `,"code":`)
		_sb_write_json_str(&sb, perf_diag_code_string(r.error_code))
		strings.write_string(&sb, `,"error":`)
		_sb_write_json_str(&sb, r.error_message)
		strings.write_string(&sb, "}\n")
	} else {
		strings.write_string(&sb, `,"p50_ms":`)
		_sb_write_f64(&sb, r.stats.p50, 2)
		strings.write_string(&sb, `,"vitals":{"ttfb_ms":`)
		_sb_write_opt_f64(&sb, r.vitals.has_ttfb, r.vitals.ttfb_ms, 2)
		strings.write_string(&sb, `,"dcl_ms":`)
		_sb_write_opt_f64(&sb, r.vitals.has_dcl, r.vitals.dcl_ms, 2)
		strings.write_string(&sb, `,"load_ms":`)
		_sb_write_opt_f64(&sb, r.vitals.has_load, r.vitals.load_ms, 2)
		strings.write_string(&sb, `,"fcp_ms":`)
		_sb_write_opt_f64(&sb, r.vitals.has_fcp, r.vitals.fcp_ms, 2)
		strings.write_string(&sb, `,"lcp_ms":`)
		_sb_write_opt_f64(&sb, r.vitals.has_lcp, r.vitals.lcp_ms, 2)
		strings.write_string(&sb, `,"cls":`)
		_sb_write_f64(&sb, r.vitals.cls, 4)
		fmt.sbprintf(&sb, `,"longtask_count":%d,"longtask_max_ms":`, r.vitals.longtask_count)
		_sb_write_f64(&sb, r.vitals.longtask_max_ms, 2)
		strings.write_string(&sb, `,"tbt_ms":`)
		_sb_write_f64(&sb, r.vitals.tbt_ms, 2)
		strings.write_string(&sb, `},"metrics":{"layout_count":`)
		_sb_write_f64(&sb, r.metrics.layout_count, 0)
		strings.write_string(&sb, `,"layout_ms":`)
		_sb_write_f64(&sb, r.metrics.layout_duration_ms, 2)
		strings.write_string(&sb, `,"recalc_style_count":`)
		_sb_write_f64(&sb, r.metrics.recalc_style_count, 0)
		strings.write_string(&sb, `,"recalc_style_ms":`)
		_sb_write_f64(&sb, r.metrics.recalc_style_duration_ms, 2)
		strings.write_string(&sb, `,"script_ms":`)
		_sb_write_f64(&sb, r.metrics.script_duration_ms, 2)
		strings.write_string(&sb, `,"task_ms":`)
		_sb_write_f64(&sb, r.metrics.task_duration_ms, 2)
		strings.write_string(&sb, `,"js_heap_used_bytes":`)
		_sb_write_f64(&sb, r.metrics.js_heap_used_bytes, 0)
		strings.write_string(&sb, `,"nodes":`)
		_sb_write_f64(&sb, r.metrics.nodes, 0)
		strings.write_string(&sb, `,"listeners":`)
		_sb_write_f64(&sb, r.metrics.js_event_listeners, 0)
		fmt.sbprintf(&sb, `,"layout_thrashing_suspect":%s`, "true" if r.metrics.layout_thrashing_suspect else "false")
		strings.write_byte(&sb, '}')
		if r.has_cpu {
			strings.write_string(&sb, `,"cpu":{"gc_pct":`)
			_sb_write_f64(&sb, r.cpu.gc_pct, 2)
			strings.write_string(&sb, `,"hotspots":`)
			hj := format_hotspots_json_array(r.cpu.hotspots, alloc)
			strings.write_string(&sb, hj)
			delete(hj, alloc)
			strings.write_byte(&sb, '}')
		}
		if r.leak.ran {
			strings.write_string(&sb, `,"leak":{`)
			fmt.sbprintf(
				&sb,
				`"cycles":%d,"suspect":%s,"heap_suspect":%s,"dom_suspect":%s,"listener_suspect":%s,"heap_slope":`,
				r.leak.cycles,
				"true" if r.leak.leak_suspect else "false",
				"true" if r.leak.heap_leak_suspect else "false",
				"true" if r.leak.dom_leak_suspect else "false",
				"true" if r.leak.listener_leak_suspect else "false",
			)
			_sb_write_f64(&sb, r.leak.heap_ols.slope, 1)
			strings.write_string(&sb, `,"nodes_slope":`)
			_sb_write_f64(&sb, r.leak.nodes_ols.slope, 2)
			strings.write_string(&sb, `,"listeners_slope":`)
			_sb_write_f64(&sb, r.leak.listeners_ols.slope, 2)
			strings.write_byte(&sb, '}')
		}
		fmt.sbprintf(&sb, `,"dev_server_caveat":%s`, "true" if r.dev_server_hit else "false")
		strings.write_string(&sb, "}\n")
	}

	for d in r.diags {
		strings.write_string(&sb, `{"type":"perf_diag","code":`)
		_sb_write_json_str(&sb, perf_diag_code_string(d.code))
		strings.write_string(&sb, `,"slug":`)
		_sb_write_json_str(&sb, perf_diag_slug(d.code))
		strings.write_string(&sb, `,"severity":`)
		_sb_write_json_str(&sb, "error" if d.severity == .Error else "warning")
		strings.write_string(&sb, `,"target":`)
		_sb_write_json_str(&sb, d.target)
		strings.write_string(&sb, `,"message":`)
		_sb_write_json_str(&sb, d.message)
		strings.write_string(&sb, "}\n")
	}
	return strings.to_string(sb)
}

// =============================================================================
// Baseline Comparison & Management Formatters
// =============================================================================

@(require_results)
format_compare_text :: proc(rep: ^Compare_Report, alloc: mem.Allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, alloc)
	if rep == nil {
		return strings.to_string(sb)
	}
	fmt.sbprintf(&sb, "compare vs '%s' (threshold=%.1f%%):\n", rep.baseline_name, rep.threshold_pct)
	for e in rep.entries {
		if e.missing_in_base {
			fmt.sbprintf(&sb, "  %s: NEW (not in baseline '%s')\n", e.target, rep.baseline_name)
			continue
		}
		b_s := format_duration_ns(e.mwu.base_p50, alloc); defer delete(b_s, alloc)
		c_s := format_duration_ns(e.mwu.curr_p50, alloc); defer delete(c_s, alloc)
		p_str := "p<0.01" if e.mwu.p_value < 0.01 else fmt.aprintf("p=%.2f", e.mwu.p_value, allocator = alloc)
		defer if e.mwu.p_value >= 0.01 { delete(p_str, alloc) }

		ba_s := format_bytes(e.base_alloc_bop, alloc); defer delete(ba_s, alloc)
		ca_s := format_bytes(e.curr_alloc_bop, alloc); defer delete(ca_s, alloc)

		fmt.sbprintf(
			&sb,
			"  %s: p50 %s -> %s (%+.1f%%, %s %s) | alloc %s -> %s | GC %.1f%% -> %.1f%%\n",
			e.target,
			b_s,
			c_s,
			e.mwu.delta_pct,
			p_str,
			mwu_verdict_string(e.mwu.verdict),
			ba_s,
			ca_s,
			e.base_gc_pct,
			e.curr_gc_pct,
		)
	}
	return strings.to_string(sb)
}

@(require_results)
format_compare_jsonl :: proc(rep: ^Compare_Report, alloc: mem.Allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, alloc)
	if rep == nil {
		return strings.to_string(sb)
	}
	for e in rep.entries {
		strings.write_string(&sb, `{"type":"perf_compare","baseline":`)
		_sb_write_json_str(&sb, rep.baseline_name)
		strings.write_string(&sb, `,"target":`)
		_sb_write_json_str(&sb, e.target)
		fmt.sbprintf(&sb, `,"missing_in_base":%s,"verdict":`, "true" if e.missing_in_base else "false")
		_sb_write_json_str(&sb, mwu_verdict_string(e.mwu.verdict))
		strings.write_string(&sb, `,"base_p50_ns":`)
		_sb_write_f64(&sb, e.mwu.base_p50, 2)
		strings.write_string(&sb, `,"curr_p50_ns":`)
		_sb_write_f64(&sb, e.mwu.curr_p50, 2)
		strings.write_string(&sb, `,"delta_pct":`)
		_sb_write_f64(&sb, e.mwu.delta_pct, 2)
		strings.write_string(&sb, `,"p_value":`)
		_sb_write_f64(&sb, e.mwu.p_value, 4)
		strings.write_string(&sb, `,"base_alloc_bop":`)
		_sb_write_f64(&sb, e.base_alloc_bop, 1)
		strings.write_string(&sb, `,"curr_alloc_bop":`)
		_sb_write_f64(&sb, e.curr_alloc_bop, 1)
		strings.write_string(&sb, `,"base_gc_pct":`)
		_sb_write_f64(&sb, e.base_gc_pct, 2)
		strings.write_string(&sb, `,"curr_gc_pct":`)
		_sb_write_f64(&sb, e.curr_gc_pct, 2)
		strings.write_string(&sb, "}\n")
	}
	return strings.to_string(sb)
}

@(require_results)
format_baselines_list_text :: proc(list: []Baseline_Info, alloc: mem.Allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, alloc)
	if len(list) == 0 {
		strings.write_string(&sb, "no saved perf baselines\n")
		return strings.to_string(sb)
	}
	for b in list {
		fmt.sbprintf(&sb, "%s  mode=%s  records=%d  created=%d", b.name, b.mode, b.record_count, b.created_at)
		if len(b.node_version) > 0 {
			fmt.sbprintf(&sb, "  node=%s", b.node_version)
		}
		if len(b.git_sha) > 0 {
			fmt.sbprintf(&sb, "  git=%s", b.git_sha)
		}
		strings.write_byte(&sb, '\n')
	}
	return strings.to_string(sb)
}

@(require_results)
format_baselines_list_jsonl :: proc(list: []Baseline_Info, alloc: mem.Allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, alloc)
	for b in list {
		strings.write_string(&sb, `{"type":"perf_baseline","name":`)
		_sb_write_json_str(&sb, b.name)
		strings.write_string(&sb, `,"mode":`)
		_sb_write_json_str(&sb, b.mode)
		fmt.sbprintf(&sb, `,"records":%d,"created_at":%d,"node_version":`, b.record_count, b.created_at)
		_sb_write_json_str(&sb, b.node_version)
		strings.write_string(&sb, `,"git_sha":`)
		_sb_write_json_str(&sb, b.git_sha)
		strings.write_string(&sb, "}\n")
	}
	return strings.to_string(sb)
}
