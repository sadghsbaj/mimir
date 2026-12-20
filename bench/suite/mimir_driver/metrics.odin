#+vet explicit-allocators
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

// Unified benchmark output contract emitted as a single JSON line to stdout.
Bench_Result :: struct {
	suite:        string,
	case_name:    string,
	bytes:        u64,
	rounds:       int,
	median_ms:    f64,
	min_ms:       f64,
	max_ms:       f64,
	mb_s:         f64,
	peak_rss_mib: f64,
	arena_mib:    f64,
	diags:        u64,
	sink:         u64,
}

// Terminate with a concise diagnostic on stderr.
fail :: proc(format: string, args: ..any) -> ! {
	fmt.eprintf("mimir-bench-driver: ")
	fmt.eprintf(format, ..args)
	fmt.eprintln()
	os.exit(1)
}

// Compute warmup count for in-process suites: 0 for cold-CLI (rounds <= 1),
// 3 for rounds >= 10, else 1.
@(require_results)
warmup_rounds_for :: proc "contextless" (rounds: int) -> int {
	if rounds <= 1 {
		return 0
	}
	if rounds >= 10 {
		return 3
	}
	return 1
}

// Parse a strictly positive integer CLI argument.
@(require_results)
parse_positive_int :: proc(raw: string) -> (int, bool) {
	v, ok := strconv.parse_int(raw, 10)
	if !ok || v < 1 {
		return 0, false
	}
	return v, true
}

// Sort per-round millisecond durations in place and compute true median, min, max, and MB/s.
@(require_results)
summarize_timings :: proc(
	durations_ms: []f64,
	bytes: u64,
) -> (
	median_ms: f64,
	min_ms: f64,
	max_ms: f64,
	mb_s: f64,
) {
	n := len(durations_ms)
	if n == 0 {
		return 0.0, 0.0, 0.0, 0.0
	}
	slice.sort(durations_ms)
	min_ms = durations_ms[0]
	max_ms = durations_ms[n - 1]
	if n % 2 == 1 {
		median_ms = durations_ms[n / 2]
	} else {
		median_ms = (durations_ms[n / 2 - 1] + durations_ms[n / 2]) * 0.5
	}
	if median_ms > 0.0 {
		mb_s = (f64(bytes) / 1e6) / (median_ms / 1000.0)
	}
	return median_ms, min_ms, max_ms, mb_s
}

// Read process peak RSS (VmHWM in KiB -> MiB) from /proc/self/status on Linux; 0.0 elsewhere.
@(require_results)
read_peak_rss_mib :: proc(alloc: mem.Allocator) -> f64 {
	when ODIN_OS == .Linux {
		data, err := os.read_entire_file("/proc/self/status", alloc)
		if err != nil {
			return 0.0
		}
		defer delete(data, alloc)

		text := string(data)
		for line in strings.split_lines_iterator(&text) {
			if strings.has_prefix(line, "VmHWM:") {
				rest := strings.trim_space(line[len("VmHWM:"):])
				fields := strings.fields(rest, alloc)
				defer delete(fields, alloc)
				if len(fields) > 0 {
					if kib, ok := strconv.parse_f64(fields[0]); ok {
						return kib / 1024.0
					}
				}
				break
			}
		}
		return 0.0
	} else {
		_ = alloc
		return 0.0
	}
}

// Read an entire fixture file into an allocated string; exits on I/O failure.
@(require_results)
read_fixture_string :: proc(path: string, alloc: mem.Allocator) -> string {
	data, err := os.read_entire_file(path, alloc)
	if err != nil {
		fail("failed to read fixture %q: %v", path, err)
	}
	return string(data)
}

@(private = "file")
_write_json_escaped :: proc(sb: ^strings.Builder, s: string) {
	strings.write_byte(sb, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case '"':
			strings.write_string(sb, `\"`)
		case '\\':
			strings.write_string(sb, `\\`)
		case '\n':
			strings.write_string(sb, `\n`)
		case '\r':
			strings.write_string(sb, `\r`)
		case '\t':
			strings.write_string(sb, `\t`)
		case:
			strings.write_byte(sb, c)
		}
	}
	strings.write_byte(sb, '"')
}

// Print one clean JSON line conforming to the unified benchmark suite contract.
emit_json_result :: proc(res: Bench_Result, alloc: mem.Allocator) {
	sb, _ := strings.builder_make_len_cap(0, 256, alloc)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, `{"tool":"mimir","competitor":"mimir","suite":`)
	_write_json_escaped(&sb, res.suite)
	strings.write_string(&sb, `,"case":`)
	_write_json_escaped(&sb, res.case_name)
	fmt.sbprintf(
		&sb,
		`,"bytes":%d,"rounds":%d,"median_ms":%.3f,"min_ms":%.3f,"max_ms":%.3f,"mb_s":%.2f,"peak_rss_mib":%.2f,"arena_mib":%.2f,"diags":%d,"sink":%d}}`,
		res.bytes,
		res.rounds,
		res.median_ms,
		res.min_ms,
		res.max_ms,
		res.mb_s,
		res.peak_rss_mib,
		res.arena_mib,
		res.diags,
		res.sink,
	)
	fmt.println(strings.to_string(sb))
}
