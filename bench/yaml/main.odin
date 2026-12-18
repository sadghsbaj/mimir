package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import mimir_yaml "../../packages/yaml"

TARGET_CORPUS_BYTES :: 400 * 1024
WARMUP_ITERS :: 3
TRIALS :: 5
ITERS_PER_TRIAL :: 10

Workload :: struct {
	name:      string,
	filename:  string,
	text:      string,
	is_batch:  bool,
	batch_docs: []string,
}

Trial_Stats :: struct {
	median_mb_s: f64,
	best_mb_s:   f64,
	median_ms:   f64,
}

// =============================================================================
// 1. GitHub Actions CI Workflow (~400 KiB: jobs, matrix, steps, env, comments)
// =============================================================================

make_github_actions_yaml :: proc(allocator: mem.Allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `# Monorepo CI/CD Verification Workflow
name: Mimir Full CI Matrix
on:
  push:
    branches: [main, release/*]
  pull_request:
    branches: [main]
  workflow_dispatch:
    inputs:
      profile:
        description: "Build optimization profile"
        default: "speed"
        required: false

concurrency:
  group: ci-${{ github.ref }}
  cancel-in-progress: true

env:
  ODIN_VERSION: "dev-2026-12"
  CARGO_TERM_COLOR: always
  CI_TIMEOUT_SECONDS: 900
  ENABLE_ASAN: true

jobs:
`)
	os_list := [?]string{"ubuntu-24.04", "ubuntu-24.04-arm", "macos-15"}
	idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		runner := os_list[idx % len(os_list)]
		fmt.sbprintf(
			&sb,
			`  # Verification job #%03d
  verify_pkg_%03d:
    name: "Verify package-%03d (%s)"
    runs-on: %s
    timeout-minutes: 20
    permissions:
      contents: read
      checks: write
    strategy:
      fail-fast: false
      matrix:
        opt: [debug, minimal, speed]
        sanitizer: [none, address]
        include:
          - opt: speed
            extra_flags: "-no-bounds-check"
            threshold_mb_s: 120.5
    env:
      PKG_NAME: pkg_%03d
      MAX_RETRIES: 3
      STRICT_VET: true
    steps:
      - name: Checkout repository
        uses: actions/checkout@v4
        with:
          fetch-depth: 1
          submodules: false
      - name: Restore compiler cache
        uses: actions/cache@v4
        with:
          path: |
            ~/.cache/odin
            .build/pkg_%03d
          key: odin-${{ runner.os }}-pkg_%03d-${{ hashFiles('packages/**') }}
      - name: Run static vet and tests
        run: |
          set -euo pipefail
          make check PKG=pkg_%03d
          make test PKG=pkg_%03d
          make asan PKG=pkg_%03d
      - name: Upload diagnostics artifact
        if: always()
        uses: actions/upload-artifact@v4
        with:
          name: diag-pkg_%03d
          path: artifacts/pkg_%03d/*.json
          retention-days: 7
`,
			idx, idx, idx, runner, runner, idx, idx, idx, idx, idx, idx, idx, idx,
		)
		idx += 1
	}
	return strings.to_string(sb)
}

// =============================================================================
// 2. Kubernetes Multi-Document Manifest (~400 KiB: --- Deployments & Services)
// =============================================================================

make_kubernetes_multidoc_yaml :: proc(allocator: mem.Allocator) -> string {
	sb := strings.builder_make(allocator)
	namespaces := [?]string{"production", "staging", "analytics", "edge-gw"}
	idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		ns := namespaces[idx % len(namespaces)]
		port := 8000 + (idx % 100)
		replicas := 2 + (idx % 6)
		fmt.sbprintf(
			&sb,
			`---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: svc-%04d
  namespace: %s
  labels:
    app.kubernetes.io/name: svc-%04d
    app.kubernetes.io/part-of: mimir-cloud
    tier: backend
    region: NO
spec:
  replicas: %d
  revisionHistoryLimit: 5
  selector:
    matchLabels:
      app: svc-%04d
  template:
    metadata:
      labels:
        app: svc-%04d
      annotations:
        prometheus.io/scrape: "true"
        prometheus.io/port: "%d"
    spec:
      serviceAccountName: sa-svc-%04d
      terminationGracePeriodSeconds: 30
      containers:
        - name: app
          image: ghcr.io/mimir/svc-%04d:v2.14.%d
          imagePullPolicy: IfNotPresent
          ports:
            - name: http
              containerPort: %d
              protocol: TCP
          env:
            - name: LOG_LEVEL
              value: info
            - name: WORKERS
              value: "8"
            - name: ENABLE_TRACING
              value: "true"
          resources:
            requests:
              cpu: 250m
              memory: 256Mi
            limits:
              cpu: "2"
              memory: 1Gi
          livenessProbe:
            httpGet:
              path: /healthz
              port: http
            initialDelaySeconds: 10
            periodSeconds: 15
---
apiVersion: v1
kind: Service
metadata:
  name: svc-%04d
  namespace: %s
spec:
  type: ClusterIP
  selector:
    app: svc-%04d
  ports:
    - name: http
      port: 80
      targetPort: %d
`,
			idx, ns, idx, replicas, idx, idx, port, idx, idx, idx % 50, port, idx, ns, idx, port,
		)
		idx += 1
	}
	return strings.to_string(sb)
}

// =============================================================================
// 3. OpenAPI 3.1 Specification (~400 KiB: deep schemas, paths, responses, flow)
// =============================================================================

make_openapi_spec_yaml :: proc(allocator: mem.Allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `openapi: 3.1.0
info:
  title: Mimir Compiler Telemetry API
  version: 2.4.0
  license:
    name: Apache-2.0
    identifier: Apache-2.0
servers:
  - url: https://api.mimir.internal/v2
    description: Production cluster
paths:
`)
	idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES / 2 {
		fmt.sbprintf(
			&sb,
			`  /v2/workspaces/{{workspaceId}}/modules/mod_%04d:
    get:
      operationId: getModule%04d
      summary: Retrieve analyzed module metadata for mod_%04d
      tags: [modules, analysis, v2]
      parameters:
        - name: workspaceId
          in: path
          required: true
          schema:
            type: string
            minLength: 8
            maxLength: 64
        - name: includeDiagnostics
          in: query
          required: false
          schema:
            type: boolean
            default: true
      responses:
        "200":
          description: Module analysis payload
          content:
            application/json:
              schema:
                $ref: "#/components/schemas/ModuleReport%04d"
        "404":
          description: Module not found
          content:
            application/json:
              schema:
                type: object
                required: [code, message]
                properties:
                  code:
                    type: integer
                    example: 404
                  message:
                    type: string
`,
			idx, idx, idx, idx,
		)
		idx += 1
	}

	strings.write_string(&sb, "components:\n  schemas:\n")
	s_idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		fmt.sbprintf(
			&sb,
			`    ModuleReport%04d:
      type: object
      additionalProperties: false
      required: [id, hash, elapsedMs, status]
      properties:
        id:
          type: string
          format: uuid
        hash:
          type: string
          pattern: "^[0-9a-f]{{64}}$"
        elapsedMs:
          type: number
          minimum: 0.0
          maximum: 60000.0
        status:
          type: string
          enum: [ok, warning, error, skipped]
        metrics:
          type: object
          properties:
            tokens: {{ type: integer, minimum: 0 }}
            nodes: {{ type: integer, minimum: 0 }}
            arenaBytes: {{ type: integer, minimum: 0 }}
`,
			s_idx,
		)
		s_idx += 1
	}
	return strings.to_string(sb)
}

// =============================================================================
// 4. Block Scalars & Anchors/Aliases (~400 KiB: |, >, &anchor, *alias, tags)
// =============================================================================

make_block_scalars_anchors_yaml :: proc(allocator: mem.Allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `defaults:
  retry_policy: &default_retry
    max_attempts: 4
    backoff_ms: 250
    jitter: 0.15
    retryable_codes: [429, 502, 503, 504]
  runtime_env: &default_env
    TZ: UTC
    LANG: en_US.UTF-8
    COLOR: "1"

pipelines:
`)
	idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		fmt.sbprintf(
			&sb,
			`  - id: pipe_%04d
    retry: *default_retry
    env: *default_env
    tag_hint: !!str %04d
    summary: >
      Pipeline stage %04d validates lexical tokens, folds multiline YAML
      documentation blocks, and checks structural invariants across all
      configured targets without heap churn.

      Second paragraph inside folded block scalar with preserved blank line.
    script: |-
      #!/usr/bin/env bash
      set -euo pipefail
      echo "running stage %04d"
      for f in packages/*/src/*.odin; do
        printf "checking %%s\n" "$f"
      done
    template: |2+
        indented header %04d
      normal body line with "quotes" and 'apostrophes'

`,
			idx, idx, idx, idx, idx,
		)
		idx += 1
	}
	return strings.to_string(sb)
}

// =============================================================================
// 5. Markdown Frontmatter Batch (~400 KiB across ~1200 embedded YAML headers)
// =============================================================================

make_md_frontmatter_batch :: proc(allocator: mem.Allocator) -> (combined: string, docs: []string) {
	combined_sb := strings.builder_make(allocator)
	list := make([dynamic]string, allocator)
	categories := [?]string{"compilers", "systems", "odin", "yaml", "performance"}

	idx := 0
	for strings.builder_len(combined_sb) < TARGET_CORPUS_BYTES {
		cat := categories[idx % len(categories)]
		draft := "false" if (idx % 7) != 0 else "true"
		doc_sb := strings.builder_make(allocator)
		fmt.sbprintf(
			&doc_sb,
			`title: "Engineering Note #%04d: Zero-Copy Parsing"
slug: engineering-note-%04d
date: "2026-12-%02d"
draft: %s
category: %s
reading_time: %d
rating: %.2f
country: NO
tags: [odin, mimir, %s, note-%02d]
author:
  name: Ada Lovelace
  handle: "@ada_%03d"
`,
			idx, idx, 1 + (idx % 28), draft, cat, 3 + (idx % 12), 4.2 + f64(idx % 8) * 0.1, cat, idx % 100, idx % 1000,
		)
		doc_str := strings.to_string(doc_sb)
		append(&list, doc_str)
		strings.write_string(&combined_sb, "---\n")
		strings.write_string(&combined_sb, doc_str)
		idx += 1
	}
	return strings.to_string(combined_sb), list[:]
}

// =============================================================================
// Timing & Runner
// =============================================================================

compute_stats :: proc(trial_ns: []f64, total_bytes_per_trial: f64) -> Trial_Stats {
	sorted: [TRIALS]f64
	copy(sorted[:], trial_ns)
	slice.sort(sorted[:])
	median_ns := sorted[TRIALS / 2]
	best_ns := sorted[0]
	mb := total_bytes_per_trial / (1024.0 * 1024.0)
	return Trial_Stats{
		median_mb_s = mb / (median_ns / 1e9),
		best_mb_s   = mb / (best_ns / 1e9),
		median_ms   = (median_ns / f64(ITERS_PER_TRIAL)) / 1e6,
	}
}

bench_mimir_yaml_single :: proc(sf: ^source.Source_File) -> (Trial_Stats, f64) {
	a: arena.Arena
	err := arena.init(&a, {
		mode         = .Static_VM,
		reserve_size = 16 * mem.Megabyte,
		commit_size  = 4 * mem.Megabyte,
	})
	assert(err == nil, "arena.init failed")
	defer arena.destroy(&a)

	sink := 0
	arena_used: uint = 0

	for _ in 0 ..< WARMUP_ITERS {
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)
		res := mimir_yaml.parse(&a, sf, &bag, mimir_yaml.Parse_Options{max_alias_expansions = 100_000})
		if res.has_errors || res.stream == nil {
			for d in bag.items {
				fmt.eprintfln("bench parse error in %s at %d..%d: code=%d tag=%s hint=%s", sf.path, d.span.start, d.span.end, u16(d.code), d.tag, d.hint)
			}
			assert(false, "benchmark fixture failed to parse")
		}
		sink += len(res.stream.documents)
		arena_used = arena.total_used(&a)
	}

	trials: [TRIALS]f64
	for tr in 0 ..< TRIALS {
		t0 := time.tick_now()
		for _ in 0 ..< ITERS_PER_TRIAL {
			arena.reset(&a)
			res := mimir_yaml.parse(&a, sf, nil, mimir_yaml.Parse_Options{max_alias_expansions = 100_000})
			sink += len(res.stream.documents)
		}
		trials[tr] = f64(time.duration_nanoseconds(time.tick_since(t0)))
	}
	if sink == -1 {
		fmt.println(sink)
	}

	ratio := f64(arena_used) / f64(len(sf.text))
	return compute_stats(trials[:], f64(len(sf.text)) * f64(ITERS_PER_TRIAL)), ratio
}

bench_mimir_yaml_batch :: proc(docs: []string) -> (Trial_Stats, f64, int) {
	a: arena.Arena
	err := arena.init(&a, {
		mode         = .Static_VM,
		reserve_size = 16 * mem.Megabyte,
		commit_size  = 4 * mem.Megabyte,
	})
	assert(err == nil, "arena.init failed")
	defer arena.destroy(&a)

	total_bytes := 0
	for d in docs {
		total_bytes += len(d)
	}

	sink := 0
	arena_used: uint = 0

	for _ in 0 ..< WARMUP_ITERS {
		arena.reset(&a)
		for d, i in docs {
			res := mimir_yaml.parse_embedded(&a, d, sp.SOURCE_ID_FIRST, u32(4 + i * 8))
			assert(!res.has_errors && res.doc != nil, "frontmatter fixture failed to parse")
			sink += len(res.stream.documents)
		}
		arena_used = arena.total_used(&a)
	}

	trials: [TRIALS]f64
	for tr in 0 ..< TRIALS {
		t0 := time.tick_now()
		for _ in 0 ..< ITERS_PER_TRIAL {
			arena.reset(&a)
			for d, i in docs {
				res := mimir_yaml.parse_embedded(&a, d, sp.SOURCE_ID_FIRST, u32(4 + i * 8))
				sink += len(res.stream.documents)
			}
		}
		trials[tr] = f64(time.duration_nanoseconds(time.tick_since(t0)))
	}
	if sink == -1 {
		fmt.println(sink)
	}

	ratio := f64(arena_used) / f64(total_bytes)
	return compute_stats(trials[:], f64(total_bytes) * f64(ITERS_PER_TRIAL)), ratio, total_bytes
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

	fm_combined, fm_docs := make_md_frontmatter_batch(context.allocator)

	workloads := [5]Workload{
		{
			name     = "github_actions_yaml",
			filename = "github_actions_yaml.yaml",
			text     = make_github_actions_yaml(context.allocator),
		},
		{
			name     = "kubernetes_multidoc_yaml",
			filename = "kubernetes_multidoc_yaml.yaml",
			text     = make_kubernetes_multidoc_yaml(context.allocator),
		},
		{
			name     = "openapi_spec_yaml",
			filename = "openapi_spec_yaml.yaml",
			text     = make_openapi_spec_yaml(context.allocator),
		},
		{
			name     = "block_scalars_anchors_yaml",
			filename = "block_scalars_anchors_yaml.yaml",
			text     = make_block_scalars_anchors_yaml(context.allocator),
		},
		{
			name       = "md_frontmatter_batch_yaml",
			filename   = "md_frontmatter_batch_yaml.yaml",
			text       = fm_combined,
			is_batch   = true,
			batch_docs = fm_docs,
		},
	}
	defer {
		for w in workloads {
			delete(w.text, context.allocator)
			for d in w.batch_docs {
				delete(d, context.allocator)
			}
			delete(w.batch_docs, context.allocator)
		}
	}

	if len(dump_dir) > 0 {
		dump_fixtures(dump_dir, workloads[:])
		if dump_only {
			return
		}
	}

	fmt.println("====================================================================================")
	fmt.println("Mimir YAML 1.2.2 Benchmark (ARM64 NEON, -o:speed, 5 trials x 10 iters)")
	fmt.println("====================================================================================")
	fmt.printfln(
		"%-28s %9s | %11s %11s | %8s | %7s",
		"Workload", "Bytes", "mimir med", "mimir best", "ms/iter", "ArenaX",
	)
	fmt.println("------------------------------------------------------------------------------------")

	for w in workloads {
		if w.is_batch {
			stats, arena_x, total_bytes := bench_mimir_yaml_batch(w.batch_docs)
			fmt.printfln(
				"%-28s %9d | %8.1f MB/s %8.1f MB/s | %6.2fms | %5.2fx",
				w.name, total_bytes, stats.median_mb_s, stats.best_mb_s, stats.median_ms, arena_x,
			)
		} else {
			sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, w.filename, w.text, {})
			assert(sf_err == nil, "source.from_string failed")
			stats, arena_x := bench_mimir_yaml_single(&sf)
			fmt.printfln(
				"%-28s %9d | %8.1f MB/s %8.1f MB/s | %6.2fms | %5.2fx",
				w.name, len(w.text), stats.median_mb_s, stats.best_mb_s, stats.median_ms, arena_x,
			)
		}
	}
	fmt.println("====================================================================================")
}
