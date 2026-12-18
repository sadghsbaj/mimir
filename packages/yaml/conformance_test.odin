package mimir_yaml

import "core:fmt"
import "core:log"
import "core:math"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import mimir_json "../../packages/json"

@(private = "file")
find_references_root :: proc(allocator: mem.Allocator) -> (string, bool) {
	candidates := [?]string{
		"references",
		"../../references",
		"../../../references",
		"../../../../references",
	}
	for c in candidates {
		if os.exists(c) {
			return strings.clone(c, allocator), true
		}
	}
	return "", false
}

@(private = "file")
collect_yaml_test_suite_cases :: proc(base_dir: string, allocator: mem.Allocator) -> [dynamic]string {
	cases := make([dynamic]string, allocator)
	walk_dir :: proc(dir: string, out: ^[dynamic]string, allocator: mem.Allocator) {
		entries, err := os.read_directory_by_path(dir, -1, allocator)
		if err != nil {
			return
		}
		defer os.file_info_slice_delete(entries, allocator)

		has_in_yaml := false
		for e in entries {
			if e.type != .Directory && e.name == "in.yaml" {
				has_in_yaml = true
				break
			}
		}
		if has_in_yaml {
			append(out, strings.clone(dir, allocator))
			return
		}
		for e in entries {
			if e.type == .Directory && e.name != "tags" && !strings.has_prefix(e.name, ".") {
				sub, _ := filepath.join({dir, e.name}, allocator)
				defer delete(sub, allocator)
				walk_dir(sub, out, allocator)
			}
		}
	}
	walk_dir(base_dir, &cases, allocator)
	slice.sort(cases[:])
	return cases
}

@(private = "file")
collect_yaml_files_recursive :: proc(base_dir: string, allocator: mem.Allocator) -> [dynamic]string {
	files := make([dynamic]string, allocator)
	walk_dir :: proc(dir: string, out: ^[dynamic]string, allocator: mem.Allocator) {
		entries, err := os.read_directory_by_path(dir, -1, allocator)
		if err != nil {
			return
		}
		defer os.file_info_slice_delete(entries, allocator)

		for e in entries {
			full, _ := filepath.join({dir, e.name}, allocator)
			if e.type == .Directory {
				walk_dir(full, out, allocator)
				delete(full, allocator)
			} else if strings.has_suffix(e.name, ".yaml") {
				append(out, full)
			} else {
				delete(full, allocator)
			}
		}
	}
	walk_dir(base_dir, &files, allocator)
	slice.sort(files[:])
	return files
}

// Compare a parsed YAML Value against a parsed JSON Value (for yaml-test-suite `in.json`).
@(private = "file")
yaml_matches_json :: proc(yv: ^Value, jv: ^mimir_json.Value, depth: int = 0) -> bool {
	if depth > 128 {
		return false
	}
	ry, ok := resolve_alias(yv)
	if !ok || jv == nil {
		return false
	}

	switch jv.kind {
	case .Null:
		return ry.kind == .Null
	case .Bool:
		jb, _ := mimir_json.value_bool(jv)
		yb, yok := value_bool(ry)
		return yok && yb == jb
	case .Int:
		ji, _ := mimir_json.value_int(jv)
		if yi, yok := value_int(ry); yok {
			return yi == ji
		}
		if yf, fok := value_float(ry); fok {
			return yf == f64(ji)
		}
		return false
	case .Float:
		jf, _ := mimir_json.value_float(jv)
		if yf, fok := value_float(ry); fok {
			if math.is_nan(jf) && math.is_nan(yf) {
				return true
			}
			return math.abs(yf - jf) <= 1e-9 * max(1.0, math.abs(jf))
		}
		if yi, iok := value_int(ry); iok {
			return math.abs(f64(yi) - jf) <= 1e-9 * max(1.0, math.abs(jf))
		}
		return false
	case .String:
		js, _ := mimir_json.value_string(jv)
		ys, yok := value_string(ry)
		return yok && ys == js
	case .Array:
		ja, _ := mimir_json.value_array(jv)
		ys, yok := value_seq(ry)
		if !yok || len(ja) != len(ys) {
			return false
		}
		for i in 0 ..< len(ja) {
			if !yaml_matches_json(&ys[i], &ja[i], depth + 1) {
				return false
			}
		}
		return true
	case .Object:
		jo, _ := mimir_json.value_object(jv)
		ym, yok := value_map(ry)
		if !yok || jo == nil || ym == nil {
			return false
		}
		if len(jo.members) != len(ym.entries) {
			return false
		}
		for i in 0 ..< len(jo.members) {
			jmem := &jo.members[i]
			yent, found := map_get(ym, jmem.key)
			if !found {
				return false
			}
			if !yaml_matches_json(&yent.value, &jmem.value, depth + 1) {
				return false
			}
		}
		return true
	}
	return false
}

// Parse `in.json` (which may contain 0, 1, or multiple whitespace-separated JSON documents for multi-doc YAML).
@(private = "file")
verify_stream_against_in_json :: proc(
	a: ^arena.Arena,
	stream: ^Stream,
	json_text: string,
) -> bool {
	trimmed := strings.trim_space(json_text)
	if len(trimmed) == 0 {
		return len(stream.documents) == 0
	}

	// Single-document fast path.
	if len(stream.documents) == 1 {
		jres := mimir_json.parse_string(a, trimmed)
		if !jres.has_errors && jres.doc != nil && jres.doc.has_root {
			return yaml_matches_json(&stream.documents[0].root, &jres.doc.root)
		}
	}

	// Multi-document `in.json`: split by balanced JSON values or wrap in `[...]`?
	// Scan top-level JSON values by finding each document boundary cleanly.
	doc_idx := 0
	pos := 0
	n := len(trimmed)
	for pos < n {
		for pos < n && (trimmed[pos] == ' ' || trimmed[pos] == '\t' || trimmed[pos] == '\n' || trimmed[pos] == '\r') {
			pos += 1
		}
		if pos >= n {
			break
		}
		if doc_idx >= len(stream.documents) {
			return false
		}
		end := find_json_value_end(trimmed, pos)
		if end <= pos {
			return false
		}
		jres := mimir_json.parse_string(a, trimmed[pos:end])
		if jres.has_errors || jres.doc == nil || !jres.doc.has_root {
			return false
		}
		if !yaml_matches_json(&stream.documents[doc_idx].root, &jres.doc.root) {
			return false
		}
		doc_idx += 1
		pos = end
	}
	return doc_idx == len(stream.documents)
}

@(private = "file")
find_json_value_end :: proc(s: string, start: int) -> int {
	n := len(s)
	if start >= n {
		return start
	}
	c := s[start]
	if c == '{' || c == '[' {
		depth := 0
		in_str := false
		i := start
		for i < n {
			b := s[i]
			if in_str {
				if b == '\\' {
					i += 2
					continue
				}
				if b == '"' {
					in_str = false
				}
			} else {
				if b == '"' {
					in_str = true
				} else if b == '{' || b == '[' {
					depth += 1
				} else if b == '}' || b == ']' {
					depth -= 1
					if depth == 0 {
						return i + 1
					}
				}
			}
			i += 1
		}
		return n
	}
	if c == '"' {
		i := start + 1
		for i < n {
			if s[i] == '\\' {
				i += 2
				continue
			}
			if s[i] == '"' {
				return i + 1
			}
			i += 1
		}
		return n
	}
	i := start
	for i < n && s[i] != ' ' && s[i] != '\t' && s[i] != '\n' && s[i] != '\r' {
		i += 1
	}
	return i
}

// Normalize CRLF in expected `test.event` files to LF.
@(private = "file")
normalize_lf :: proc(s: string, allocator: mem.Allocator) -> (string, bool) {
	return strings.replace_all(s, "\r\n", "\n", allocator)
}

@(test)
test_yaml_test_suite_conformance_402 :: proc(t: ^testing.T) {
	refs_root, ok := find_references_root(context.allocator)
	if !ok {
		log.warn("references/ not found; skipping yaml-test-suite conformance")
		return
	}
	defer delete(refs_root, context.allocator)

	suite_dir, _ := filepath.join({refs_root, "yaml-test-suite"}, context.allocator)
	defer delete(suite_dir, context.allocator)
	if !os.exists(suite_dir) {
		log.warn("references/yaml-test-suite not found; skipping")
		return
	}

	cases := collect_yaml_test_suite_cases(suite_dir, context.allocator)
	defer {
		for c in cases {
			delete(c, context.allocator)
		}
		delete(cases)
	}

	a: arena.Arena
	err := arena.init(&a, {
		mode         = .Static_VM,
		reserve_size = 8 * mem.Megabyte,
		commit_size  = 512 * mem.Kilobyte,
	})
	testing.expect(t, err == nil)
	defer arena.destroy(&a)

	ja: arena.Arena
	jerr := arena.init(&ja, {
		mode         = .Static_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	})
	testing.expect(t, jerr == nil)
	defer arena.destroy(&ja)

	total_cases := 0
	valid_total := 0
	valid_no_err := 0
	event_total := 0
	event_pass := 0
	json_total := 0
	json_pass := 0
	err_total := 0
	err_pass := 0

	fail_valid := make([dynamic]string, context.allocator)
	fail_event := make([dynamic]string, context.allocator)
	fail_json := make([dynamic]string, context.allocator)
	fail_err := make([dynamic]string, context.allocator)
	defer {
		delete(fail_valid)
		delete(fail_event)
		delete(fail_json)
		delete(fail_err)
	}

	for case_dir in cases {
		total_cases += 1
		arena.reset(&a)
		arena.reset(&ja)

		rel_id := case_dir[len(suite_dir) + 1:]

		yaml_path, _ := filepath.join({case_dir, "in.yaml"}, context.allocator)
		yaml_bytes, rerr := os.read_entire_file(yaml_path, context.allocator)
		delete(yaml_path, context.allocator)
		testing.expect(t, rerr == nil)
		defer delete(yaml_bytes, context.allocator)

		err_marker, _ := filepath.join({case_dir, "error"}, context.allocator)
		is_error_case := os.exists(err_marker)
		delete(err_marker, context.allocator)

		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		src := string(yaml_bytes)
		res := parse_string(&a, src, &bag)
		testing.expect(t, res.stream != nil, "parser must never return nil stream")

		if is_error_case {
			err_total += 1
			if res.has_errors {
				err_pass += 1
			} else {
				append(&fail_err, rel_id)
			}
			continue
		}

		valid_total += 1
		if !res.has_errors {
			valid_no_err += 1
		} else {
			append(&fail_valid, rel_id)
		}

		// Compare canonical test.event
		event_path, _ := filepath.join({case_dir, "test.event"}, context.allocator)
		if os.exists(event_path) {
			event_total += 1
			exp_bytes, eerr := os.read_entire_file(event_path, context.allocator)
			if eerr == nil {
				exp_str, was_alloc := normalize_lf(string(exp_bytes), context.allocator)
				sb := strings.builder_make(context.allocator)
				write_stream_events(&sb, res.stream, src)
				got_str := strings.to_string(sb)
				if got_str == exp_str {
					event_pass += 1
				} else {
					append(&fail_event, rel_id)
				}
				strings.builder_destroy(&sb)
				if was_alloc {
					delete(exp_str, context.allocator)
				}
				delete(exp_bytes, context.allocator)
			}
		}
		delete(event_path, context.allocator)

		// Compare in.json via mimir_json
		json_path, _ := filepath.join({case_dir, "in.json"}, context.allocator)
		if os.exists(json_path) {
			json_total += 1
			jbytes, jerr2 := os.read_entire_file(json_path, context.allocator)
			if jerr2 == nil {
				if verify_stream_against_in_json(&ja, res.stream, string(jbytes)) {
					json_pass += 1
				} else {
					append(&fail_json, rel_id)
				}
				delete(jbytes, context.allocator)
			}
		}
		delete(json_path, context.allocator)
	}

	fmt.printf(
		"[yaml-test-suite] total=%d | valid_no_err=%d/%d | event=%d/%d | in.json=%d/%d | error=%d/%d\n",
		total_cases, valid_no_err, valid_total, event_pass, event_total, json_pass, json_total, err_pass, err_total,
	)
	if len(fail_valid) > 0 {
		fmt.printf("  fail_valid (%d): %v\n", len(fail_valid), fail_valid[:min(len(fail_valid), 25)])
	}
	if len(fail_event) > 0 {
		fmt.printf("  fail_event (%d): %v\n", len(fail_event), fail_event[:min(len(fail_event), 25)])
	}
	if len(fail_json) > 0 {
		fmt.printf("  fail_json (%d): %v\n", len(fail_json), fail_json[:min(len(fail_json), 25)])
	}
	if len(fail_err) > 0 {
		fmt.printf("  fail_err (%d): %v\n", len(fail_err), fail_err[:min(len(fail_err), 25)])
	}

	testing.expect_value(t, total_cases, 402)
	testing.expect_value(t, valid_no_err, 308)
	testing.expect_value(t, event_pass, 308)
	testing.expect_value(t, json_pass, 279)
	testing.expect_value(t, err_pass, 94)
}

@(test)
test_biome_yaml_suite_conformance_126 :: proc(t: ^testing.T) {
	refs_root, ok := find_references_root(context.allocator)
	if !ok {
		log.warn("references/ not found; skipping Biome YAML suite")
		return
	}
	defer delete(refs_root, context.allocator)

	biome_root, _ := filepath.join(
		{refs_root, "biome-yaml", "crates", "biome_yaml_parser", "tests", "yaml_test_suite"},
		context.allocator,
	)
	defer delete(biome_root, context.allocator)
	if !os.exists(biome_root) {
		log.warn("Biome YAML suite not found; skipping")
		return
	}

	ok_dir, _ := filepath.join({biome_root, "ok"}, context.allocator)
	err_dir, _ := filepath.join({biome_root, "err"}, context.allocator)
	defer {
		delete(ok_dir, context.allocator)
		delete(err_dir, context.allocator)
	}

	ok_files := collect_yaml_files_recursive(ok_dir, context.allocator)
	err_files := collect_yaml_files_recursive(err_dir, context.allocator)
	defer {
		for f in ok_files {
			delete(f, context.allocator)
		}
		delete(ok_files)
		for f in err_files {
			delete(f, context.allocator)
		}
		delete(err_files)
	}

	a: arena.Arena
	err := arena.init(&a, {
		mode         = .Static_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	})
	testing.expect(t, err == nil)
	defer arena.destroy(&a)

	ok_pass := 0
	err_pass := 0
	fail_ok := make([dynamic]string, context.allocator)
	fail_err := make([dynamic]string, context.allocator)
	defer {
		delete(fail_ok)
		delete(fail_err)
	}

	for f in ok_files {
		arena.reset(&a)
		bytes, rerr := os.read_entire_file(f, context.allocator)
		testing.expect(t, rerr == nil)
		res := parse_string(&a, string(bytes), nil, Parse_Options{allow_undefined_aliases = true})
		if !res.has_errors {
			ok_pass += 1
		} else {
			append(&fail_ok, f[len(ok_dir) + 1:])
		}
		delete(bytes, context.allocator)
	}

	for f in err_files {
		arena.reset(&a)
		bytes, rerr := os.read_entire_file(f, context.allocator)
		testing.expect(t, rerr == nil)
		res := parse_string(&a, string(bytes), nil, Parse_Options{allow_undefined_aliases = true})
		if res.has_errors {
			err_pass += 1
		} else {
			append(&fail_err, f[len(err_dir) + 1:])
		}
		delete(bytes, context.allocator)
	}

	fmt.printf(
		"[biome-yaml] total=%d | ok=%d/%d | err=%d/%d\n",
		len(ok_files) + len(err_files), ok_pass, len(ok_files), err_pass, len(err_files),
	)
	if len(fail_ok) > 0 {
		fmt.printf("  fail_ok (%d): %v\n", len(fail_ok), fail_ok[:min(len(fail_ok), 25)])
	}
	if len(fail_err) > 0 {
		fmt.printf("  fail_err (%d): %v\n", len(fail_err), fail_err[:min(len(fail_err), 25)])
	}

	testing.expect_value(t, len(ok_files) + len(err_files), 126)
	testing.expect_value(t, ok_pass, 56)
	testing.expect_value(t, err_pass, 70)
}
