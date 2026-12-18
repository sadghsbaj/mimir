package main

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "mimir:arena"
import "mimir:source"
import sp "mimir:span"
import mimir_json "../../packages/json"

TARGET_CORPUS_BYTES :: 400 * 1024
WARMUP_ITERS :: 4
TRIALS :: 5
ITERS_PER_TRIAL :: 15

Workload :: struct {
	name:      string,
	filename:  string,
	text:      string,
	is_jsonc:  bool,
}

Trial_Stats :: struct {
	median_mb_s: f64,
	best_mb_s:   f64,
	median_ms:   f64,
}

// =============================================================================
// 1. Realistic tsconfig.jsonc (~400 KiB: comments, trailing commas, nested paths)
// =============================================================================

make_tsconfig_jsonc :: proc(allocator: mem.Allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `/* ============================================================================
 * Monorepo TypeScript Workspace Configuration (JSONC)
 * Auto-generated realistic fixture with line comments, block comments,
 * trailing commas, path aliases, and project references.
 * ============================================================================ */
{
  // Base compiler configuration shared across all workspace packages.
  "compilerOptions": {
    "target": "ES2024",
    "module": "NodeNext",
    "moduleResolution": "NodeNext",
    "lib": [
      "ES2024",
      "DOM",
      "DOM.Iterable", // Trailing comma inside lib array
    ],
    "strict": true,
    "exactOptionalPropertyTypes": true,
    "noUncheckedIndexedAccess": true,
    "noImplicitOverride": true,
    "isolatedModules": true,
    "verbatimModuleSyntax": true,
    "declaration": true,
    "declarationMap": true,
    "sourceMap": true,
    "composite": true,
    "incremental": true,
    "skipLibCheck": true,
    /* Workspace path mappings for fast IDE resolution */
    "paths": {
`)

	idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES / 2 {
		fmt.sbprintf(
			&sb,
			`      // Package alias #%d for internal module resolution
      "@workspace/pkg-%04d/*": [
        "./packages/pkg-%04d/src/*",
        "./packages/pkg-%04d/types/*", // fallback types
      ],
`,
			idx, idx, idx, idx,
		)
		idx += 1
	}

	strings.write_string(&sb, `    }, // end paths
  }, // end compilerOptions
  /* Composite project references */
  "references": [
`)

	ref_idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES - 2048 {
		fmt.sbprintf(
			&sb,
			`    /* Project reference #%d */
    {{ "path": "./packages/service-%04d/tsconfig.json", "prepend": false, }},
`,
			ref_idx, ref_idx,
		)
		ref_idx += 1
	}

	strings.write_string(&sb, `  ],
  "include": [
    "packages/*/src/**/*.ts",
    "packages/*/src/**/*.tsx",
    "tools/**/*.mts",
  ],
  "exclude": [
    "**/node_modules",
    "**/dist",
    "**/.turbo",
  ],
}
`)
	return strings.to_string(sb)
}

// =============================================================================
// 2. Realistic REST/GraphQL API Payload (~400 KiB: mixed objects, arrays, strings)
// =============================================================================

make_api_objects_json :: proc(allocator: mem.Allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"apiVersion":"2026-12-01","requestId":"req_01JFM9X4Q8V2B7K3N5P1W6Z8","status":"ok","pagination":{"page":1,"perPage":500,"hasNext":true,"nextCursor":"eyJpZCI6NTAwfQ=="},"items":[`)

	roles := [?]string{"admin", "maintainer", "developer", "analyst", "viewer"}
	regions := [?]string{"eu-central-1", "us-east-1", "ap-northeast-1", "eu-west-2"}
	currencies := [?]string{"EUR", "USD", "GBP", "JPY"}

	idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		if idx > 0 {
			strings.write_byte(&sb, ',')
		}
		role := roles[idx % len(roles)]
		region := regions[idx % len(regions)]
		cur := currencies[idx % len(currencies)]
		active := "true" if (idx % 5) != 0 else "false"
		deleted := "null" if (idx % 7) != 0 else `"2026-11-12T08:42:19Z"`
		score := f64(50 + (idx * 37) % 5000) / 100.0
		fmt.sbprintf(
			&sb,
			`{{"id":%d,"uuid":"550e8400-e29b-41d4-a716-%012d","username":"user_%05d","email":"user_%05d@example-corp.internal","role":"%s","active":%s,"deletedAt":%s,"region":"%s","score":%.2f,"loginCount":%d,"tags":["tier-%d","%s","verified","active-2026"],"profile":{{"displayName":"Member %d","locale":"en-US","timezone":"Europe/Berlin","newsletter":%s,"bio":"Engineer working on distributed compilers & fast data pipelines (#%d)."}},"billing":{{"currency":"%s","balanceCents":%d,"plan":"enterprise","seats":%d}}}}`,
			100000 + idx,
			idx,
			idx,
			idx,
			role,
			active,
			deleted,
			region,
			score,
			(idx * 13) % 997,
			idx % 4,
			region,
			idx,
			active,
			idx,
			cur,
			(idx * 1299) % 250000,
			4 + (idx % 64),
		)
		idx += 1
	}

	strings.write_string(&sb, `],"meta":{"generatedBy":"mimir-bench","elapsedMs":12.48}}`)
	return strings.to_string(sb)
}

// =============================================================================
// 3. Realistic GeoJSON Float-Heavy Workload (~400 KiB: coordinate rings & floats)
// =============================================================================

make_geo_floats_json :: proc(allocator: mem.Allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"type":"FeatureCollection","name":"telemetry-polygons","features":[`)

	idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		if idx > 0 {
			strings.write_byte(&sb, ',')
		}
		base_lon := -122.4194155 + f64(idx % 90) * 0.013712
		base_lat := 37.7749295 + f64((idx / 90) % 60) * 0.009421
		elev := 14.25 + f64(idx % 400) * 1.125
		area := 1.48291e+4 + f64(idx) * 3.14159265
		fmt.sbprintf(
			&sb,
			`{{"type":"Feature","id":%d,"properties":{{"zone":"Z-%04d","elevation":%.3f,"areaSqM":%.6e,"density":%.5f,"active":true}},"geometry":{{"type":"Polygon","coordinates":[[`,
			idx, idx, elev, area, 0.00125 + f64(idx % 100) * 0.00417,
		)

		for pt in 0 ..< 16 {
			if pt > 0 {
				strings.write_byte(&sb, ',')
			}
			lon := base_lon + f64(pt) * 0.0008312 - 0.0041
			lat := base_lat + f64((pt * 5) % 13) * 0.0006194 - 0.0029
			alt := elev + f64(pt) * 0.375
			fmt.sbprintf(&sb, `[%.7f,%.7f,%.3f]`, lon, lat, alt)
		}

		// Close polygon ring
		fmt.sbprintf(&sb, `,[%.7f,%.7f,%.3f]]]}}}}`, base_lon - 0.0041, base_lat - 0.0029, elev)
		idx += 1
	}

	strings.write_string(&sb, `]}`)
	return strings.to_string(sb)
}

// =============================================================================
// 4. Realistic Minified ESTree/TS AST JSON (~400 KiB: zero whitespace, deep trees)
// =============================================================================

make_minified_ast_json :: proc(allocator: mem.Allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"type":"Program","sourceType":"module","start":0,"end":409600,"body":[`)

	idx := 0
	offset := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		if idx > 0 {
			strings.write_byte(&sb, ',')
		}
		s0 := offset
		s1 := offset + 12
		s2 := offset + 28
		s4 := offset + 96
		fmt.sbprintf(
			&sb,
			`{{"type":"FunctionDeclaration","start":%d,"end":%d,"async":false,"generator":false,"id":{{"type":"Identifier","start":%d,"end":%d,"name":"computeMetric_%d"}},"params":[{{"type":"Identifier","start":%d,"end":%d,"name":"input"}},{{"type":"Identifier","start":%d,"end":%d,"name":"scale"}}],"body":{{"type":"BlockStatement","start":%d,"end":%d,"body":[{{"type":"VariableDeclaration","kind":"const","declarations":[{{"type":"VariableDeclarator","id":{{"type":"Identifier","name":"acc"}},"init":{{"type":"BinaryExpression","operator":"+","left":{{"type":"BinaryExpression","operator":"*","left":{{"type":"Identifier","name":"input"}},"right":{{"type":"Identifier","name":"scale"}}}},"right":{{"type":"Literal","value":%d,"raw":"%d"}}}}}}]}},{{"type":"ReturnStatement","argument":{{"type":"CallExpression","optional":false,"callee":{{"type":"MemberExpression","computed":false,"object":{{"type":"Identifier","name":"Math"}},"property":{{"type":"Identifier","name":"round"}}}},"arguments":[{{"type":"Identifier","name":"acc"}},{{"type":"Literal","value":"label\\n#%d","raw":"\"label\\n#%d\""}}]}}}}]}}}}`,
			s0, s4, s0 + 9, s1, idx,
			s1 + 1, s1 + 6, s1 + 8, s1 + 13,
			s2, s4,
			idx * 7 + 1, idx * 7 + 1,
			idx, idx,
		)
		offset += 100
		idx += 1
	}

	strings.write_string(&sb, `]}`)
	return strings.to_string(sb)
}

// =============================================================================
// Timing Helpers
// =============================================================================

compute_stats :: proc(trial_ns: []f64, total_bytes_per_trial: f64) -> Trial_Stats {
	sorted := make([]f64, len(trial_ns), context.allocator)
	defer delete(sorted, context.allocator)
	copy(sorted, trial_ns)
	slice.sort(sorted)

	best_ns := sorted[0]
	median_ns := sorted[len(sorted) / 2]

	best_sec := best_ns / 1e9
	median_sec := median_ns / 1e9
	mb := total_bytes_per_trial / (1024.0 * 1024.0)

	return Trial_Stats{
		median_mb_s = mb / median_sec if median_sec > 0 else 0,
		best_mb_s   = mb / best_sec if best_sec > 0 else 0,
		median_ms   = (median_ns / f64(ITERS_PER_TRIAL)) / 1e6,
	}
}

bench_mimir_json :: proc(sf: ^source.Source_File, opts: mimir_json.Parse_Options) -> (Trial_Stats, f64) {
	a: arena.Arena
	err := arena.init(&a, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 64 * mem.Megabyte,
		commit_size  = 4 * mem.Megabyte,
	})
	assert(err == nil, "failed to init benchmark arena")
	defer arena.destroy(&a)

	// Validate once & capture arena footprint.
	arena.reset(&a)
	check_res := mimir_json.parse(&a, sf, nil, opts)
	assert(!check_res.has_errors && !check_res.oom_hit && check_res.doc != nil && check_res.doc.has_root,
		"mimir_json failed to parse benchmark workload")
	arena_used := arena.total_used(&a)
	arena_x := f64(arena_used) / f64(len(sf.text))

	// Warmup
	sink: uintptr = 0
	for _ in 0 ..< WARMUP_ITERS {
		arena.reset(&a)
		r := mimir_json.parse(&a, sf, nil, opts)
		sink ~= uintptr(r.doc)
	}

	trials: [TRIALS]f64
	for tr in 0 ..< TRIALS {
		t0 := time.tick_now()
		for _ in 0 ..< ITERS_PER_TRIAL {
			arena.reset(&a)
			r := mimir_json.parse(&a, sf, nil, opts)
			sink ~= uintptr(r.doc)
		}
		trials[tr] = f64(time.duration_nanoseconds(time.tick_since(t0)))
	}
	if sink == 0xDEAD_BEEF_1234_5678 {
		fmt.println(sink)
	}

	return compute_stats(trials[:], f64(len(sf.text)) * f64(ITERS_PER_TRIAL)), arena_x
}

bench_stdlib_json :: proc(text: string, is_jsonc: bool) -> Trial_Stats {
	a: arena.Arena
	err := arena.init(&a, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 128 * mem.Megabyte,
		commit_size  = 8 * mem.Megabyte,
	})
	assert(err == nil, "failed to init stdlib benchmark arena")
	defer arena.destroy(&a)

	spec := json.Specification.JSON5 if is_jsonc else json.Specification.JSON
	alloc := arena.allocator(&a)

	// Validate once
	arena.reset(&a)
	val, jerr := json.parse_string(text, spec, parse_integers = true, allocator = alloc)
	assert(jerr == nil, "core:encoding/json failed to parse benchmark workload")
	_ = val

	// Warmup
	sink: int = 0
	for _ in 0 ..< WARMUP_ITERS {
		arena.reset(&a)
		v, _ := json.parse_string(text, spec, parse_integers = true, allocator = alloc)
		if obj, ok := v.(json.Object); ok {
			sink += len(obj)
		}
	}

	trials: [TRIALS]f64
	for tr in 0 ..< TRIALS {
		t0 := time.tick_now()
		for _ in 0 ..< ITERS_PER_TRIAL {
			arena.reset(&a)
			v, _ := json.parse_string(text, spec, parse_integers = true, allocator = alloc)
			if obj, ok := v.(json.Object); ok {
				sink += len(obj)
			}
		}
		trials[tr] = f64(time.duration_nanoseconds(time.tick_since(t0)))
	}
	if sink == -1 {
		fmt.println(sink)
	}

	return compute_stats(trials[:], f64(len(text)) * f64(ITERS_PER_TRIAL))
}

dump_fixtures :: proc(dir: string, workloads: []Workload) {
	if !os.exists(dir) {
		mk_err := os.make_directory_all(dir)
		if mk_err != nil {
			fmt.eprintfln("error: failed to create fixture directory %q: %v", dir, mk_err)
			os.exit(1)
		}
	}
	for w in workloads {
		path := fmt.tprintf("%s/%s", dir, w.filename)
		werr := os.write_entire_file(path, transmute([]u8)w.text)
		if werr != nil {
			fmt.eprintfln("error: failed to write %q: %v", path, werr)
			os.exit(1)
		}
		fmt.printfln("[dump] %s (%d bytes)", path, len(w.text))
	}
}

main :: proc() {
	dump_dir := ""
	dump_only := false

	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		if args[i] == "--dump-fixtures" && i + 1 < len(args) {
			dump_dir = args[i + 1]
			i += 1
		} else if args[i] == "--dump-only" {
			dump_only = true
		}
	}

	workloads := [4]Workload{
		{
			name     = "tsconfig_jsonc",
			filename = "tsconfig_jsonc.jsonc",
			text     = make_tsconfig_jsonc(context.allocator),
			is_jsonc = true,
		},
		{
			name     = "api_objects_json",
			filename = "api_objects_json.json",
			text     = make_api_objects_json(context.allocator),
			is_jsonc = false,
		},
		{
			name     = "geo_floats_json",
			filename = "geo_floats_json.json",
			text     = make_geo_floats_json(context.allocator),
			is_jsonc = false,
		},
		{
			name     = "minified_ast_json",
			filename = "minified_ast_json.json",
			text     = make_minified_ast_json(context.allocator),
			is_jsonc = false,
		},
	}
	defer {
		for w in workloads {
			delete(w.text, context.allocator)
		}
	}

	if len(dump_dir) > 0 {
		dump_fixtures(dump_dir, workloads[:])
		if dump_only {
			return
		}
	}

	fmt.println("==============================================================================================")
	fmt.println("Mimir JSON / JSONC Benchmark (ARM64 NEON, -o:speed, 5 trials x 15 iters)")
	fmt.println("==============================================================================================")
	fmt.printfln(
		"%-20s %9s | %11s %11s %7s | %11s | %8s",
		"Workload", "Bytes", "mimir med", "mimir best", "ArenaX", "stdlib med", "Speedup",
	)
	fmt.println("----------------------------------------------------------------------------------------------")

	for w in workloads {
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, w.filename, w.text, {})
		assert(sf_err == nil, "source.from_string failed")

		opts := mimir_json.JSON_OPTIONS_JSONC if w.is_jsonc else mimir_json.JSON_OPTIONS_STRICT
		m_stats, arena_x := bench_mimir_json(&sf, opts)
		s_stats := bench_stdlib_json(w.text, w.is_jsonc)
		speedup := m_stats.median_mb_s / s_stats.median_mb_s if s_stats.median_mb_s > 0 else 0

		fmt.printfln(
			"%-20s %9d | %8.1f MB/s %8.1f MB/s %5.2fx | %8.1f MB/s | %6.2fx",
			w.name, len(w.text),
			m_stats.median_mb_s, m_stats.best_mb_s, arena_x,
			s_stats.median_mb_s, speedup,
		)

		if w.is_jsonc {
			c_opts := mimir_json.JSON_OPTIONS_JSONC
			c_opts.retain_comments = true
			c_stats, c_arena_x := bench_mimir_json(&sf, c_opts)
			c_speedup := c_stats.median_mb_s / s_stats.median_mb_s if s_stats.median_mb_s > 0 else 0
			fmt.printfln(
				"%-20s %9d | %8.1f MB/s %8.1f MB/s %5.2fx | %8.1f MB/s | %6.2fx",
				"tsconfig+comments", len(w.text),
				c_stats.median_mb_s, c_stats.best_mb_s, c_arena_x,
				s_stats.median_mb_s, c_speedup,
			)
		}
	}
	fmt.println("==============================================================================================")
}
