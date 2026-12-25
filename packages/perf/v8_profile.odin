#+vet explicit-allocators
package mimir_perf

import "core:mem"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "mimir:arena"
import "mimir:source"
import test_coverage "mimir_test:coverage"
import json "../json"

@(private = "file")
_PROFILE_JSON_OPTS :: json.Parse_Options{
	allow_lone_surrogates = true,
	max_depth             = 512,
}

@(private = "file")
_CPU_Node :: struct {
	id:            i64,
	parent_idx:    int, // -1 if root / none
	function_name: string,
	url:           string,
	line_1based:   int,
	col_0based:    int,
	frame_key:     string,
}

@(private = "file")
_Frame_Accum :: struct {
	function_name: string,
	url:           string,
	line_1based:   int,
	col_0based:    int,
	self_us:       f64,
	total_us:      f64,
}

@(private = "file")
_Alloc_Accum :: struct {
	function_name: string,
	url:           string,
	line_1based:   int,
	col_0based:    int,
	total_bytes:   f64,
}

@(private = "file", require_results)
_is_special_v8_frame :: proc "contextless" (fn_name: string) -> bool {
	return fn_name == "(root)" ||
		fn_name == "(idle)" ||
		fn_name == "(program)" ||
		fn_name == "(garbage collector)"
}

@(private = "file", require_results)
_is_profiler_overhead_url :: proc(url: string) -> bool {
	return url == "node:inspector" ||
		strings.has_prefix(url, "node:inspector/") ||
		strings.has_prefix(url, "node:internal/inspector") ||
		strings.contains(url, "__mimir_cdp__")
}

@(private = "file", require_results)
_is_excluded_url :: proc(url: string, exclude_url: string) -> bool {
	if len(exclude_url) == 0 || len(url) == 0 {
		return false
	}
	if url == exclude_url {
		return true
	}
	if strings.has_suffix(url, exclude_url) || strings.has_suffix(exclude_url, url) {
		return true
	}
	return false
}

@(private = "file", require_results)
_is_native_or_node_url :: proc(url: string) -> bool {
	return len(url) == 0 || strings.has_prefix(url, "node:")
}

// Returns true when `nodes[idx]` is a native/C++/Blink or `node:` internal frame whose
// first non-internal ancestor is an excluded harness or profiler-overhead URL with no
// intervening user frame. Such frames belong to harness overhead, not user hotspots.
@(private = "file", require_results)
_is_harness_owned_internal_node :: proc(nodes: []_CPU_Node, idx: int, exclude_url: string) -> bool {
	if idx < 0 || idx >= len(nodes) {
		return false
	}
	node := &nodes[idx]
	if _is_special_v8_frame(node.function_name) || !_is_native_or_node_url(node.url) {
		return false
	}
	cur := node.parent_idx
	depth := 0
	for cur >= 0 && cur < len(nodes) && depth < 1024 {
		anc := &nodes[cur]
		if _is_special_v8_frame(anc.function_name) {
			return false
		}
		if _is_profiler_overhead_url(anc.url) || _is_excluded_url(anc.url, exclude_url) {
			return true
		}
		if !_is_native_or_node_url(anc.url) {
			return false
		}
		cur = anc.parent_idx
		depth += 1
	}
	return false
}

@(private = "file", require_results)
_strip_file_url_prefix :: proc(url: string) -> string {
	if strings.has_prefix(url, "file://") {
		return url[len("file://"):]
	}
	return url
}

@(private = "file", require_results)
_make_frame_key :: proc(a: ^arena.Arena, fn_name: string, url: string, line_1based: int) -> string {
	// Format: "<fn>\x00<url>\x00<line>" into arena.
	buf_digits: [24]u8 = ---
	n := line_1based
	neg := false
	if n < 0 {
		neg = true
		n = -n
	}
	dpos := len(buf_digits)
	if n == 0 {
		dpos -= 1
		buf_digits[dpos] = '0'
	} else {
		for n > 0 {
			dpos -= 1
			buf_digits[dpos] = u8('0' + (n % 10))
			n /= 10
		}
	}
	if neg {
		dpos -= 1
		buf_digits[dpos] = '-'
	}
	line_str := string(buf_digits[dpos:])

	total_len := len(fn_name) + 1 + len(url) + 1 + len(line_str)
	out, err := arena.alloc_slice(a, u8, total_len)
	if err != nil {
		return ""
	}
	off := 0
	copy(out[off:], fn_name); off += len(fn_name)
	out[off] = 0; off += 1
	copy(out[off:], url); off += len(url)
	out[off] = 0; off += 1
	copy(out[off:], line_str)
	return string(out)
}

// Lookup a sourcemap entry for `url` (checking exact key and stripped file:// path),
// parse it via `mimir_test:coverage.parse_sourcemap_json`, and remap `(line_1based, col_0based)`.
@(private = "file", require_results)
_remap_via_sourcemap :: proc(
	url: string,
	line_1based: int,
	col_0based: int,
	sourcemaps: map[string]string,
	sm_cache: ^map[string]test_coverage.Source_Map,
	sm_arena: ^arena.Arena,
	scratch_arena: ^arena.Arena,
	allocator: mem.Allocator,
) -> (
	file_out: string,
	line_out: int,
	col_out: int,
	remapped: bool,
) {
	if len(url) == 0 || len(sourcemaps) == 0 || line_1based <= 0 {
		return _strip_file_url_prefix(url), line_1based, col_0based, false
	}

	sm, cached := sm_cache[url]
	if !cached {
		raw_sm, has_sm := sourcemaps[url]
		if !has_sm {
			stripped := _strip_file_url_prefix(url)
			if stripped != url {
				raw_sm, has_sm = sourcemaps[stripped]
			}
		}
		if has_sm && len(raw_sm) > 0 {
			sm_json := raw_sm
			decoded_owned := ""
			defer if len(decoded_owned) > 0 {
				delete(decoded_owned, allocator)
			}
			if strings.has_prefix(raw_sm, "data:") {
				if dec, dok := test_coverage.decode_inline_sourcemap_json(raw_sm, allocator); dok {
					decoded_owned = dec
					sm_json = dec
				}
			}
			parsed_sm, pok := test_coverage.parse_sourcemap_json(sm_arena, sm_json, allocator, scratch_arena)
			if pok && parsed_sm.valid {
				sm = parsed_sm
			}
		}
		if key_arena, kerr := arena.alloc_string(sm_arena, url); kerr == nil {
			sm_cache[key_arena] = sm
		}
	}

	if !sm.valid {
		return _strip_file_url_prefix(url), line_1based, col_0based, false
	}

	orig := test_coverage.sourcemap_lookup_line_best(
		&sm,
		u32(line_1based),
		u32(max(0, col_0based)),
	)
	if !orig.found {
		return _strip_file_url_prefix(url), line_1based, col_0based, false
	}

	resolved_file := _strip_file_url_prefix(url)
	if len(orig.source) > 0 {
		stripped_url := _strip_file_url_prefix(url)
		map_dir := filepath.dir(stripped_url)
		if res := test_coverage.resolve_sourcemap_source_path(sm_arena, sm.source_root, orig.source, map_dir, allocator); len(res) > 0 {
			resolved_file = _strip_file_url_prefix(res)
		} else {
			resolved_file = _strip_file_url_prefix(orig.source)
		}
	}
	return resolved_file, int(orig.line), int(orig.col), true
}

// Parse a V8 `CPUProfile` JSON object already decoded into a `json.Object`.
@(require_results)
parse_cpu_profile_object :: proc(
	root_obj: ^json.Object,
	top_n: int,
	exclude_url: string,
	sourcemaps: map[string]string,
	allocator: mem.Allocator,
) -> (
	summary: CPU_Profile_Summary,
	ok: bool,
) {
	if root_obj == nil {
		return {}, false
	}

	key_arena: arena.Arena
	if arena.init(&key_arena, {mode = .Growing_VM, reserve_size = 4 * mem.Megabyte, commit_size = 64 * mem.Kilobyte}) != nil {
		return {}, false
	}
	defer arena.destroy(&key_arena)

	// Accept either raw CPUProfile `{nodes, samples, timeDeltas}` or wrapped `{profile: {...}}`.
	prof_obj := root_obj
	if inner, has_inner := json.object_get_object(root_obj, "profile"); has_inner {
		prof_obj = inner
	}

	nodes_arr, has_nodes := json.object_get_array(prof_obj, "nodes")
	if !has_nodes {
		return {}, false
	}

	nodes, nerr := make([]_CPU_Node, len(nodes_arr), allocator)
	if nerr != .None {
		return {}, false
	}
	defer delete(nodes, allocator)

	id_to_idx, merr := make(map[i64]int, max(16, len(nodes_arr) * 2), allocator)
	if merr != .None {
		return {}, false
	}
	defer delete(id_to_idx)

	for &nv, idx in nodes_arr {
		nobj, nok := json.value_object(&nv)
		if !nok {
			nodes[idx].parent_idx = -1
			continue
		}
		nid, _ := json.object_get_int(nobj, "id")
		fn_name := "(anonymous)"
		url := ""
		line_1based := 0
		col_0based := 0
		if cf, has_cf := json.object_get_object(nobj, "callFrame"); has_cf {
			if s, sok := json.object_get_string(cf, "functionName"); sok && len(s) > 0 {
				fn_name = s
			}
			if u, uok := json.object_get_string(cf, "url"); uok {
				url = u
			}
			if ln, lok := json.object_get_int(cf, "lineNumber"); lok && ln >= 0 {
				line_1based = int(ln) + 1
			}
			if cl, cok := json.object_get_int(cf, "columnNumber"); cok && cl >= 0 {
				col_0based = int(cl)
			}
		}
		nodes[idx] = _CPU_Node{
			id            = nid,
			parent_idx    = -1,
			function_name = fn_name,
			url           = url,
			line_1based   = line_1based,
			col_0based    = col_0based,
			frame_key     = _make_frame_key(&key_arena, fn_name, url, line_1based),
		}
		id_to_idx[nid] = idx
	}

	// Build parent links from `children` arrays.
	for &nv, idx in nodes_arr {
		nobj, nok := json.value_object(&nv)
		if !nok {
			continue
		}
		if children, has_ch := json.object_get_array(nobj, "children"); has_ch {
			for &cv in children {
				if cid, cok := json.value_int(&cv); cok {
					if cidx, found := id_to_idx[cid]; found && cidx != idx {
						nodes[cidx].parent_idx = idx
					}
				}
			}
		}
	}

	samples_arr, has_samples := json.object_get_array(prof_obj, "samples")
	deltas_arr, has_deltas := json.object_get_array(prof_obj, "timeDeltas")
	start_time, has_start := json.object_get_number(prof_obj, "startTime")
	end_time, has_end := json.object_get_number(prof_obj, "endTime")
	use_cdp_alignment := has_start && has_end && has_deltas

	last_ts := start_time
	if use_cdp_alignment && has_samples {
		n_deltas := min(len(samples_arr), len(deltas_arr))
		for k in 0 ..< n_deltas {
			if d, dok := json.value_number(&deltas_arr[k]); dok {
				last_ts += d
			}
		}
	}

	accums, aerr := make(map[string]_Frame_Accum, 64, allocator)
	if aerr != .None {
		return {}, false
	}
	defer delete(accums)

	seen_in_sample, serr := make(map[string]struct{}, 32, allocator)
	if serr != .None {
		return {}, false
	}
	defer delete(seen_in_sample)

	total_us := 0.0
	gc_us := 0.0
	idle_us := 0.0
	program_us := 0.0

	if has_samples {
		for &sv, sidx in samples_arr {
			sid, sok := json.value_int(&sv)
			if !sok {
				continue
			}
			// Per CDP Profiler.Profile spec: timeDeltas[0] = t[0] - startTime,
			// timeDeltas[i] = t[i] - t[i-1], so sample i covers timeDeltas[i+1]
			// (for i < n-1) and max(0, endTime - last_ts) for the last sample.
			// Fall back to direct indexing when startTime/endTime are absent.
			dt := 100.0
			if use_cdp_alignment {
				if sidx + 1 < len(deltas_arr) {
					if d, dok := json.value_number(&deltas_arr[sidx + 1]); dok {
						dt = max(0.0, d)
					} else {
						dt = 0.0
					}
				} else if sidx == len(samples_arr) - 1 {
					dt = max(0.0, end_time - last_ts)
				} else {
					dt = 0.0
				}
			} else if has_deltas && sidx < len(deltas_arr) {
				if d, dok := json.value_number(&deltas_arr[sidx]); dok {
					dt = max(0.0, d)
				}
			}
			total_us += dt

			leaf_idx, found := id_to_idx[sid]
			if !found {
				continue
			}
			leaf := &nodes[leaf_idx]

			// Categorize V8 special frames and node:inspector / harness-owned native overhead on leaf.
			if leaf.function_name == "(garbage collector)" {
				gc_us += dt
			} else if leaf.function_name == "(idle)" {
				idle_us += dt
			} else if leaf.function_name == "(program)" ||
			          _is_profiler_overhead_url(leaf.url) ||
			          _is_harness_owned_internal_node(nodes, leaf_idx, exclude_url) {
				program_us += dt
			} else if leaf.function_name != "(root)" && !_is_excluded_url(leaf.url, exclude_url) {
				if existing, has_ex := accums[leaf.frame_key]; has_ex {
					existing.self_us += dt
					accums[leaf.frame_key] = existing
				} else {
					accums[leaf.frame_key] = _Frame_Accum{
						function_name = leaf.function_name,
						url           = leaf.url,
						line_1based   = leaf.line_1based,
						col_0based    = leaf.col_0based,
						self_us       = dt,
					}
				}
			}

			// Walk parent links for Total-Time with per-sample `(func, url, line)` deduplication
			// so recursive call chains NEVER exceed 100% total time.
			clear(&seen_in_sample)
			cur := leaf_idx
			depth := 0
			for cur >= 0 && depth < 1024 {
				node := &nodes[cur]
				if !_is_special_v8_frame(node.function_name) &&
				   !_is_profiler_overhead_url(node.url) &&
				   !_is_excluded_url(node.url, exclude_url) &&
				   !_is_harness_owned_internal_node(nodes, cur, exclude_url) {
					if _, already := seen_in_sample[node.frame_key]; !already {
						seen_in_sample[node.frame_key] = {}
						if existing, has_ex := accums[node.frame_key]; has_ex {
							existing.total_us += dt
							accums[node.frame_key] = existing
						} else {
							accums[node.frame_key] = _Frame_Accum{
								function_name = node.function_name,
								url           = node.url,
								line_1based   = node.line_1based,
								col_0based    = node.col_0based,
								total_us      = dt,
							}
						}
					}
				}
				cur = node.parent_idx
				depth += 1
			}
		}
	}

	// Rank user frames by Self-Time desc, tie-break Total-Time desc, then function name.
	// Filter out negligible noise frames (< 0.05% self AND < 0.05% total, which format as 0.0%/0.0%).
	active_us := max(0.0, total_us - idle_us)
	denom := total_us if total_us > 0.0 else 1.0

	ranked, rerr := make([dynamic]_Frame_Accum, 0, len(accums), allocator)
	if rerr != .None {
		return {}, false
	}
	defer delete(ranked)

	for _, acc in accums {
		if acc.self_us <= 0.0 && acc.total_us <= 0.0 {
			continue
		}
		self_pct := min(100.0, (acc.self_us / denom) * 100.0) if total_us > 0.0 else 0.0
		total_pct := min(100.0, (acc.total_us / denom) * 100.0) if total_us > 0.0 else 0.0
		if self_pct < 0.05 && total_pct < 0.05 {
			continue
		}
		_, _ = append(&ranked, acc)
	}
	slice.sort_by(ranked[:], proc(a, b: _Frame_Accum) -> bool {
		if a.self_us != b.self_us {
			return a.self_us > b.self_us
		}
		if a.total_us != b.total_us {
			return a.total_us > b.total_us
		}
		return a.function_name < b.function_name
	})

	limit := top_n if top_n > 0 else 5
	out_count := min(limit, len(ranked))

	sm_arena: arena.Arena
	sm_scratch: arena.Arena
	has_sm_arenas := false
	if len(sourcemaps) > 0 && out_count > 0 {
		if arena.init(&sm_arena, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte, commit_size = 64 * mem.Kilobyte}) == nil {
			if arena.init(&sm_scratch, {mode = .Growing_VM, reserve_size = 1 * mem.Megabyte, commit_size = 64 * mem.Kilobyte}) == nil {
				has_sm_arenas = true
			} else {
				arena.destroy(&sm_arena)
			}
		}
	}
	defer if has_sm_arenas {
		arena.destroy(&sm_scratch)
		arena.destroy(&sm_arena)
	}

	sm_cache, smc_err := make(map[string]test_coverage.Source_Map, 8, allocator)
	if smc_err != .None {
		return {}, false
	}
	defer delete(sm_cache)

	hotspots, herr := make([]Hotspot_Entry, out_count, allocator)
	if herr != .None {
		return {}, false
	}

	for i in 0 ..< out_count {
		acc := ranked[i]
		file_s := _strip_file_url_prefix(acc.url)
		line_num := acc.line_1based
		col_num := acc.col_0based
		remapped := false
		if has_sm_arenas {
			file_s, line_num, col_num, remapped = _remap_via_sourcemap(
				acc.url,
				acc.line_1based,
				acc.col_0based,
				sourcemaps,
				&sm_cache,
				&sm_arena,
				&sm_scratch,
				allocator,
			)
		}
		fn_clone, _ := strings.clone(acc.function_name, allocator)
		url_clone, _ := strings.clone(acc.url, allocator)
		file_clone, _ := strings.clone(file_s, allocator)
		hotspots[i] = Hotspot_Entry{
			function_name = fn_clone,
			url           = url_clone,
			file          = file_clone,
			line          = line_num,
			col           = col_num,
			self_us       = acc.self_us,
			total_us      = acc.total_us,
			self_pct      = min(100.0, (acc.self_us / denom) * 100.0) if total_us > 0.0 else 0.0,
			total_pct     = min(100.0, (acc.total_us / denom) * 100.0) if total_us > 0.0 else 0.0,
			remapped      = remapped,
		}
	}

	summary = CPU_Profile_Summary{
		total_us    = total_us,
		active_us   = active_us,
		gc_pct      = min(100.0, (gc_us / denom) * 100.0) if total_us > 0.0 else 0.0,
		idle_pct    = min(100.0, (idle_us / denom) * 100.0) if total_us > 0.0 else 0.0,
		program_pct = min(100.0, (program_us / denom) * 100.0) if total_us > 0.0 else 0.0,
		hotspots    = hotspots,
		allocator   = allocator,
	}
	return summary, true
}

// Parse a V8 `CPUProfile` JSON string (from Node `inspector.Session` or Chrome CDP `Profiler.stop`).
@(require_results)
parse_cpu_profile_json :: proc(
	profile_json: string,
	top_n: int,
	exclude_url: string,
	sourcemaps: map[string]string,
	allocator: mem.Allocator,
) -> (
	summary: CPU_Profile_Summary,
	ok: bool,
) {
	if len(profile_json) == 0 {
		return {}, false
	}

	parse_arena: arena.Arena
	if arena.init(&parse_arena, {mode = .Growing_VM, reserve_size = 16 * mem.Megabyte, commit_size = 128 * mem.Kilobyte}) != nil {
		return {}, false
	}
	defer arena.destroy(&parse_arena)

	sf := source.Source_File{text = profile_json}
	pr := json.parse(&parse_arena, &sf, nil, _PROFILE_JSON_OPTS)
	if pr.has_errors || pr.doc == nil || !pr.doc.has_root {
		return {}, false
	}
	root_obj, root_ok := json.value_object(&pr.doc.root)
	if !root_ok {
		return {}, false
	}
	return parse_cpu_profile_object(root_obj, top_n, exclude_url, sourcemaps, allocator)
}

@(private = "file")
_walk_heap_node :: proc(
	node_obj: ^json.Object,
	exclude_url: string,
	key_arena: ^arena.Arena,
	accums: ^map[string]_Alloc_Accum,
	total_bytes: ^f64,
	under_harness: bool,
	depth: int,
) {
	if node_obj == nil || depth > 256 {
		return
	}

	fn_name := "(anonymous)"
	url := ""
	line_1based := 0
	col_0based := 0
	if cf, has_cf := json.object_get_object(node_obj, "callFrame"); has_cf {
		if s, sok := json.object_get_string(cf, "functionName"); sok && len(s) > 0 {
			fn_name = s
		}
		if u, uok := json.object_get_string(cf, "url"); uok {
			url = u
		}
		if ln, lok := json.object_get_int(cf, "lineNumber"); lok && ln >= 0 {
			line_1based = int(ln) + 1
		}
		if cl, cok := json.object_get_int(cf, "columnNumber"); cok && cl >= 0 {
			col_0based = int(cl)
		}
	}

	is_special := _is_special_v8_frame(fn_name)
	is_harness := _is_profiler_overhead_url(url) || _is_excluded_url(url, exclude_url)
	is_native_or_node := _is_native_or_node_url(url)
	is_harness_owned_native := !is_special && is_native_or_node && under_harness

	child_under_harness := under_harness
	if is_harness {
		child_under_harness = true
	} else if !is_special && !is_native_or_node {
		// Intervening user frame clears harness ownership for its callees.
		child_under_harness = false
	}

	self_size, has_sz := json.object_get_number(node_obj, "selfSize")
	if has_sz && self_size > 0.0 {
		if !is_special && !is_harness && !is_harness_owned_native {
			total_bytes^ += self_size
			key := _make_frame_key(key_arena, fn_name, url, line_1based)
			if existing, has_ex := accums[key]; has_ex {
				existing.total_bytes += self_size
				accums[key] = existing
			} else {
				accums[key] = _Alloc_Accum{
					function_name = fn_name,
					url           = url,
					line_1based   = line_1based,
					col_0based    = col_0based,
					total_bytes   = self_size,
				}
			}
		}
	}

	if children, has_ch := json.object_get_array(node_obj, "children"); has_ch {
		for &cv in children {
			if cobj, cok := json.value_object(&cv); cok {
				_walk_heap_node(cobj, exclude_url, key_arena, accums, total_bytes, child_under_harness, depth + 1)
			}
		}
	}
}

// Parse a V8 `SamplingHeapProfile` JSON object already decoded into a `json.Object`.
@(require_results)
parse_heap_profile_object :: proc(
	root_obj: ^json.Object,
	ops_count: f64,
	duration_sec: f64,
	top_n: int,
	exclude_url: string,
	sourcemaps: map[string]string,
	allocator: mem.Allocator,
) -> (
	summary: Heap_Profile_Summary,
	ok: bool,
) {
	if root_obj == nil {
		return {}, false
	}

	key_arena: arena.Arena
	if arena.init(&key_arena, {mode = .Growing_VM, reserve_size = 4 * mem.Megabyte, commit_size = 64 * mem.Kilobyte}) != nil {
		return {}, false
	}
	defer arena.destroy(&key_arena)

	prof_obj := root_obj
	if inner, has_inner := json.object_get_object(root_obj, "profile"); has_inner {
		prof_obj = inner
	}
	head_obj, has_head := json.object_get_object(prof_obj, "head")
	if !has_head {
		return {}, false
	}

	accums, aerr := make(map[string]_Alloc_Accum, 64, allocator)
	if aerr != .None {
		return {}, false
	}
	defer delete(accums)

	total_bytes := 0.0
	_walk_heap_node(head_obj, exclude_url, &key_arena, &accums, &total_bytes, false, 0)

	ranked, rerr := make([dynamic]_Alloc_Accum, 0, len(accums), allocator)
	if rerr != .None {
		return {}, false
	}
	defer delete(ranked)

	for _, acc in accums {
		if acc.total_bytes > 0.0 {
			_, _ = append(&ranked, acc)
		}
	}
	slice.sort_by(ranked[:], proc(a, b: _Alloc_Accum) -> bool {
		if a.total_bytes != b.total_bytes {
			return a.total_bytes > b.total_bytes
		}
		return a.function_name < b.function_name
	})

	limit := top_n if top_n > 0 else 5
	out_count := min(limit, len(ranked))

	sm_arena: arena.Arena
	sm_scratch: arena.Arena
	has_sm_arenas := false
	if len(sourcemaps) > 0 && out_count > 0 {
		if arena.init(&sm_arena, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte, commit_size = 64 * mem.Kilobyte}) == nil {
			if arena.init(&sm_scratch, {mode = .Growing_VM, reserve_size = 1 * mem.Megabyte, commit_size = 64 * mem.Kilobyte}) == nil {
				has_sm_arenas = true
			} else {
				arena.destroy(&sm_arena)
			}
		}
	}
	defer if has_sm_arenas {
		arena.destroy(&sm_scratch)
		arena.destroy(&sm_arena)
	}

	sm_cache, smc_err := make(map[string]test_coverage.Source_Map, 8, allocator)
	if smc_err != .None {
		return {}, false
	}
	defer delete(sm_cache)

	hotspots, herr := make([]Alloc_Entry, out_count, allocator)
	if herr != .None {
		return {}, false
	}

	mib := 1024.0 * 1024.0
	for i in 0 ..< out_count {
		acc := ranked[i]
		file_s := _strip_file_url_prefix(acc.url)
		line_num := acc.line_1based
		col_num := acc.col_0based
		remapped := false
		if has_sm_arenas {
			file_s, line_num, col_num, remapped = _remap_via_sourcemap(
				acc.url,
				acc.line_1based,
				acc.col_0based,
				sourcemaps,
				&sm_cache,
				&sm_arena,
				&sm_scratch,
				allocator,
			)
		}
		fn_clone, _ := strings.clone(acc.function_name, allocator)
		url_clone, _ := strings.clone(acc.url, allocator)
		file_clone, _ := strings.clone(file_s, allocator)
		hotspots[i] = Alloc_Entry{
			function_name = fn_clone,
			url           = url_clone,
			file          = file_clone,
			line          = line_num,
			col           = col_num,
			total_bytes   = acc.total_bytes,
			bytes_per_op  = (acc.total_bytes / ops_count) if ops_count > 0.0 else 0.0,
			mb_per_sec    = ((acc.total_bytes / mib) / duration_sec) if duration_sec > 0.0 else 0.0,
			pct           = min(100.0, (acc.total_bytes / total_bytes) * 100.0) if total_bytes > 0.0 else 0.0,
			remapped      = remapped,
		}
	}

	summary = Heap_Profile_Summary{
		total_bytes  = total_bytes,
		bytes_per_op = (total_bytes / ops_count) if ops_count > 0.0 else 0.0,
		mb_per_sec   = ((total_bytes / mib) / duration_sec) if duration_sec > 0.0 else 0.0,
		hotspots     = hotspots,
		allocator    = allocator,
	}
	return summary, true
}

// Parse a V8 `SamplingHeapProfile` JSON string (`{head: {callFrame, selfSize, children}}`).
@(require_results)
parse_heap_profile_json :: proc(
	profile_json: string,
	ops_count: f64,
	duration_sec: f64,
	top_n: int,
	exclude_url: string,
	sourcemaps: map[string]string,
	allocator: mem.Allocator,
) -> (
	summary: Heap_Profile_Summary,
	ok: bool,
) {
	if len(profile_json) == 0 {
		return {}, false
	}

	parse_arena: arena.Arena
	if arena.init(&parse_arena, {mode = .Growing_VM, reserve_size = 16 * mem.Megabyte, commit_size = 128 * mem.Kilobyte}) != nil {
		return {}, false
	}
	defer arena.destroy(&parse_arena)

	sf := source.Source_File{text = profile_json}
	pr := json.parse(&parse_arena, &sf, nil, _PROFILE_JSON_OPTS)
	if pr.has_errors || pr.doc == nil || !pr.doc.has_root {
		return {}, false
	}
	root_obj, root_ok := json.value_object(&pr.doc.root)
	if !root_ok {
		return {}, false
	}
	return parse_heap_profile_object(root_obj, ops_count, duration_sec, top_n, exclude_url, sourcemaps, allocator)
}
