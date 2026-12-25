#+vet explicit-allocators
package fuzz

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import "mimir:arena"

@(private = "file")
_w3_make_temp_dir :: proc(prefix: string, alloc: mem.Allocator) -> string {
	pat := fmt.aprintf("mimir-%s-*", prefix, allocator = alloc)
	defer delete(pat, alloc)
	dir, err := os.make_directory_temp("", pat, alloc)
	assert(err == nil)
	return dir
}

// =============================================================================
// BUG-3B-1 (P0): Heap Use-After-Free on MSG_INIT_ERR (syntax/import error & .tsx)
// =============================================================================

@(test)
test_w3_init_err_no_uaf_tsx_and_import_error :: proc(t: ^testing.T) {
	alloc := context.allocator

	dir := _w3_make_temp_dir("w3_init_err", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	// 1. Target importing a .tsx file -> worker emits MSG_INIT_ERR with code="unsupported_tsx" -> X19101!
	tsx_dep, _ := os.join_path({dir, "widget.tsx"}, alloc)
	defer delete(tsx_dep, alloc)
	testing.expect_value(t, os.write_entire_file(tsx_dep, "export const W = () => <div />;\n"), nil)

	tsx_importer, _ := os.join_path({dir, "uses_tsx.ts"}, alloc)
	defer delete(tsx_importer, alloc)
	testing.expect_value(
		t,
		os.write_entire_file(
			tsx_importer,
			"import { W } from './widget.tsx';\nexport function runWidget(x: number): number { return W ? x + 1 : x; }\n",
		),
		nil,
	)

	spec_tsx := fmt.aprintf("%s#runWidget", tsx_importer, allocator = alloc)
	defer delete(spec_tsx, alloc)
	rep_tsx, ok_tsx := run_fuzz(
		Fuzz_Options{
			project_root = dir,
			targets      = {spec_tsx},
			runs         = 10,
			has_runs     = true,
			seed         = 1,
			has_seed     = true,
		},
		alloc,
	)
	defer fuzz_report_destroy(&rep_tsx)
	testing.expect(t, !ok_tsx && !rep_tsx.passed, "importing .tsx must fail cleanly")
	found_x19101 := false
	for d in rep_tsx.diags.items {
		if d.code == DIAG_X_FUZZ_UNSUPPORTED_SIG && strings.contains(d.tag, "TSX/JSX") {
			found_x19101 = true
		}
	}
	testing.expect(t, found_x19101, "MSG_INIT_ERR unsupported_tsx must classify as X19101 with uncorrupted message")

	// 2. Target that throws during module top-level evaluation -> MSG_INIT_ERR code="import_error" -> X19103!
	broken_mod, _ := os.join_path({dir, "broken_init.ts"}, alloc)
	defer delete(broken_mod, alloc)
	testing.expect_value(
		t,
		os.write_entire_file(
			broken_mod,
			"throw new Error('module_boom_sentinel_w3');\nexport function neverReached(n: number): number { return n; }\n",
		),
		nil,
	)

	spec_broken := fmt.aprintf("%s#neverReached", broken_mod, allocator = alloc)
	defer delete(spec_broken, alloc)
	rep_broken, ok_broken := run_fuzz(
		Fuzz_Options{
			project_root = dir,
			targets      = {spec_broken},
			runs         = 10,
			has_runs     = true,
			seed         = 1,
			has_seed     = true,
		},
		alloc,
	)
	defer fuzz_report_destroy(&rep_broken)
	testing.expect(t, !ok_broken && !rep_broken.passed, "throwing module init must fail cleanly")
	found_x19103 := false
	for d in rep_broken.diags.items {
		if d.code == DIAG_X_FUZZ_WORKER_ERROR && strings.contains(d.tag, "module_boom_sentinel_w3") {
			found_x19103 = true
		}
	}
	testing.expect(t, found_x19103, "MSG_INIT_ERR import_error must classify as X19103 with uncorrupted message")
}

// =============================================================================
// BUG-3B-2 (P1): Seeded Fuzz Determinism & Sorted Persisted Corpus Loading
// =============================================================================

@(test)
test_w3_persisted_corpus_sorted_and_skipped_when_seeded :: proc(t: ^testing.T) {
	alloc := context.allocator

	dir := _w3_make_temp_dir("w3_seed_det", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	// 1. load_persisted_corpus returns files in deterministic sorted filename order.
	tkey := "sort_check"
	cdir, _ := os.join_path({dir, "corpus", tkey}, alloc)
	defer delete(cdir, alloc)
	testing.expect_value(t, os.make_directory_all(cdir), nil)

	names := [4]string{"ffff.bin", "0001.bin", "0010.bin", "0002.bin"}
	vals := [4]u8{4, 1, 3, 2}
	for name, i in names {
		p, _ := os.join_path({cdir, name}, alloc)
		werr := os.write_entire_file(p, []u8{vals[i]})
		delete(p, alloc)
		testing.expect_value(t, werr, nil)
	}

	loaded := load_persisted_corpus(dir, tkey, alloc)
	defer {
		for item in loaded {
			delete(item, alloc)
		}
		delete(loaded)
	}
	testing.expect_value(t, len(loaded), 4)
	if len(loaded) == 4 {
		testing.expect_value(t, loaded[0][0], u8(1))
		testing.expect_value(t, loaded[1][0], u8(2))
		testing.expect_value(t, loaded[2][0], u8(3))
		testing.expect_value(t, loaded[3][0], u8(4))
	}

	// 2. When has_seed=true, persisted corpus files are NOT loaded so identical --seed runs
	//    are 100% reproducible even when a crashing seed exists on disk in the corpus cache!
	src_path, _ := os.join_path({dir, "det.ts"}, alloc)
	defer delete(src_path, alloc)
	testing.expect_value(
		t,
		os.write_entire_file(
			src_path,
			"export function checkMagic(s: string): number {\n" +
			"  if (s.length === 10 && s.charCodeAt(0) === 122 && s.charCodeAt(1) === 121 && s.charCodeAt(2) === 120 && s.charCodeAt(3) === 119 && s.charCodeAt(4) === 118 && s.charCodeAt(5) === 117) {\n" +
			"    throw new Error('disk_corpus_hit');\n" +
			"  }\n" +
			"  return s.length;\n" +
			"}\n",
		),
		nil,
	)

	cache_dir, _ := os.join_path({dir, ".mimir", "cache", "fuzz"}, alloc)
	defer delete(cache_dir, alloc)

	spec_arg := fmt.aprintf("%s#checkMagic", src_path, allocator = alloc)
	defer delete(spec_arg, alloc)

	// First seeded run establishes clean baseline (50 runs, passes).
	rep1, ok1 := run_fuzz(
		Fuzz_Options{
			project_root = dir,
			cache_dir    = cache_dir,
			targets      = {spec_arg},
			runs         = 50,
			has_runs     = true,
			seed         = 42,
			has_seed     = true,
			allow_throws = "none",
			has_allow_throws = true,
		},
		alloc,
	)
	defer fuzz_report_destroy(&rep1)
	testing.expect(t, ok1 && rep1.passed, "first seeded run should pass")
	testing.expect_value(t, len(rep1.targets), 1)
	if len(rep1.targets) != 1 {
		return
	}

	// Inject a persisted corpus seed that crashes immediately if loaded!
	poison_key := target_cache_key(rep1.targets[0].target_id, alloc)
	defer delete(poison_key, alloc)
	poison_buf, _ := make([dynamic]u8, 0, 64, alloc)
	defer delete(poison_buf)
	poison_args := [1]Wire_Value{{tag = .String, str_val = "zyxwvutsrq"}}
	testing.expect_value(t, wire_encode_args(poison_args[:], &poison_buf), mem.Allocator_Error.None)
	persist_corpus_seed(cache_dir, poison_key, poison_buf[:], alloc)

	// Second seeded run with identical --seed MUST skip persisted corpus and match run 1 identically!
	rep2, ok2 := run_fuzz(
		Fuzz_Options{
			project_root = dir,
			cache_dir    = cache_dir,
			targets      = {spec_arg},
			runs         = 50,
			has_runs     = true,
			seed         = 42,
			has_seed     = true,
			allow_throws = "none",
			has_allow_throws = true,
		},
		alloc,
	)
	defer fuzz_report_destroy(&rep2)
	testing.expect(t, ok2 && rep2.passed, "seeded run must ignore persisted corpus for 100% reproducibility")
	testing.expect_value(t, rep2.total_runs, rep1.total_runs)

	// Default unseeded run (has_seed=false) MUST still warm-start from persisted corpus and catch the crash!
	rep3, ok3 := run_fuzz(
		Fuzz_Options{
			project_root = dir,
			cache_dir    = cache_dir,
			targets      = {spec_arg},
			runs         = 50,
			has_runs     = true,
			has_seed     = false,
			allow_throws = "none",
			has_allow_throws = true,
		},
		alloc,
	)
	defer fuzz_report_destroy(&rep3)
	testing.expect(t, !ok3 && !rep3.passed, "unseeded run must warm-start from persisted corpus")
	testing.expect_value(t, len(rep3.findings), 1)
}

// =============================================================================
// BUG-3B-3 (P1): Detached Floating Promise Rejection & Async Timer Throws
// =============================================================================

@(test)
test_w3_floating_promise_rejection_and_async_timer_throw :: proc(t: ^testing.T) {
	alloc := context.allocator

	dir := _w3_make_temp_dir("w3_async_oracles", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	src_path, _ := os.join_path({dir, "async_bugs.ts"}, alloc)
	defer delete(src_path, alloc)
	testing.expect_value(
		t,
		os.write_entire_file(
			src_path,
			"export function floatingReject(s: string): number {\n" +
			"  if (s === 'float_boom') {\n" +
			"    Promise.reject(new Error('detached_float_err'));\n" +
			"  }\n" +
			"  return s.length;\n" +
			"}\n" +
			"export function timerThrow(s: string): number {\n" +
			"  if (s === 'timer_boom') {\n" +
			"    setTimeout(() => { throw new Error('async_timer_err'); }, 0);\n" +
			"  }\n" +
			"  return s.length;\n" +
			"}\n",
		),
		nil,
	)

	// 1. Detached floating Promise.reject(...) detected, pinpointed, and shrunk!
	spec_float := fmt.aprintf("%s#floatingReject", src_path, allocator = alloc)
	defer delete(spec_float, alloc)
	rep_f, ok_f := run_fuzz(
		Fuzz_Options{
			project_root     = dir,
			targets          = {spec_float},
			runs             = 500,
			has_runs         = true,
			seed             = 7,
			has_seed         = true,
			allow_throws     = "none",
			has_allow_throws = true,
		},
		alloc,
	)
	defer fuzz_report_destroy(&rep_f)
	testing.expect(t, !ok_f && !rep_f.passed, "floating Promise.reject must be detected")
	testing.expect_value(t, len(rep_f.findings), 1)
	if len(rep_f.findings) == 1 {
		testing.expect_value(t, rep_f.findings[0].oracle, Fuzz_Oracle_Kind.Async_Rejection)
		testing.expect_value(t, rep_f.findings[0].args_js, `("float_boom")`)
		testing.expect(t, strings.contains(rep_f.findings[0].error_message, "detached_float_err"))
	}

	// 2. Async setTimeout(() => { throw ... }, 0) detected, pinpointed, and shrunk!
	spec_timer := fmt.aprintf("%s#timerThrow", src_path, allocator = alloc)
	defer delete(spec_timer, alloc)
	rep_t, ok_t := run_fuzz(
		Fuzz_Options{
			project_root     = dir,
			targets          = {spec_timer},
			runs             = 500,
			has_runs         = true,
			seed             = 11,
			has_seed         = true,
			allow_throws     = "none",
			has_allow_throws = true,
		},
		alloc,
	)
	defer fuzz_report_destroy(&rep_t)
	testing.expect(t, !ok_t && !rep_t.passed, "setTimeout throw must be detected")
	testing.expect_value(t, len(rep_t.findings), 1)
	if len(rep_t.findings) == 1 {
		testing.expect_value(t, rep_t.findings[0].oracle, Fuzz_Oracle_Kind.Threw_Error)
		testing.expect_value(t, rep_t.findings[0].args_js, `("timer_boom")`)
		testing.expect(t, strings.contains(rep_t.findings[0].error_message, "async_timer_err"))
	}
}

// =============================================================================
// BUG-3B-4 (P1): Float Literal Union Shrinker Preserves Float64 Precision
// =============================================================================

@(test)
test_w3_float_literal_union_shrink_preserves_float :: proc(t: ^testing.T) {
	alloc := context.allocator

	a: arena.Arena
	testing.expect_value(t, arena.init(&a, arena.Arena_Options{mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte}), nil)
	defer arena.destroy(&a)
	aa := arena.allocator(&a)

	v_half, _ := new(Fuzz_Schema, aa)
	v_half.kind = .Literal_Number
	v_half.lit_num = 0.5

	v_two, _ := new(Fuzz_Schema, aa)
	v_two.kind = .Literal_Number
	v_two.lit_num = 2.0

	v_big, _ := new(Fuzz_Schema, aa)
	v_big.kind = .Literal_Number
	v_big.lit_num = 10.5

	variants := [3]^Fuzz_Schema{v_half, v_two, v_big}
	u_schema, _ := new(Fuzz_Schema, aa)
	u_schema.kind = .Union
	u_schema.variants = variants[:]

	out, _ := make([dynamic]Wire_Value, 0, 16, alloc)
	defer {
		for &v in out {
			wire_destroy_value(&v, alloc)
		}
		delete(out)
	}

	_collect_value_shrinks(Wire_Value{tag = .Float64, float_val = 10.5}, u_schema, &out, false, 0, alloc)

	saw_half_float := false
	saw_truncated_zero := false
	saw_two_int := false
	for cand in out {
		if cand.tag == .Float64 && cand.float_val == 0.5 {
			saw_half_float = true
		}
		if cand.tag == .Int53 && cand.int_val == 0 {
			saw_truncated_zero = true
		}
		if cand.tag == .Int53 && cand.int_val == 2 {
			saw_two_int = true
		}
	}
	testing.expect(t, saw_half_float, "float literal union variant 0.5 must shrink to Float64(0.5)")
	testing.expect(t, !saw_truncated_zero, "float literal 0.5 must NOT be truncated to Int53(0)")
	testing.expect(t, saw_two_int, "integer literal union variant 2.0 must emit Int53(2)")
}

// =============================================================================
// BUG-3B-5 (P2): Unsettled Async Promise Hang Classified as X19105 Hang_Timeout
// =============================================================================

@(test)
test_w3_unsettled_promise_hang_classified_as_hang_timeout :: proc(t: ^testing.T) {
	alloc := context.allocator

	dir := _w3_make_temp_dir("w3_async_hang", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	src_path, _ := os.join_path({dir, "hang_async.ts"}, alloc)
	defer delete(src_path, alloc)
	testing.expect_value(
		t,
		os.write_entire_file(
			src_path,
			"export async function hangOnPositive(n: number): Promise<number> {\n" +
			"  if (n >= 1) {\n" +
			"    await new Promise(() => {});\n" +
			"  }\n" +
			"  return n;\n" +
			"}\n",
		),
		nil,
	)

	spec := fmt.aprintf("%s#hangOnPositive", src_path, allocator = alloc)
	defer delete(spec, alloc)
	rep, ok := run_fuzz(
		Fuzz_Options{
			project_root   = dir,
			targets        = {spec},
			runs           = 100,
			has_runs       = true,
			timeout_ms     = 200,
			has_timeout_ms = true,
			seed           = 3,
			has_seed       = true,
		},
		alloc,
	)
	defer fuzz_report_destroy(&rep)
	testing.expect(t, !ok && !rep.passed, "unsettled async promise must fail")
	testing.expect_value(t, len(rep.findings), 1)
	if len(rep.findings) == 1 {
		testing.expect_value(t, rep.findings[0].oracle, Fuzz_Oracle_Kind.Hang_Timeout)
		testing.expect_value(t, rep.findings[0].diag_code, DIAG_X_FUZZ_HANG_FOUND)
	}
}

// =============================================================================
// BUG-3B-6 (P2): Expanded WATCHED_PROTOS (String/Promise/Error/etc.)
// =============================================================================

@(test)
test_w3_expanded_watched_protos_detected :: proc(t: ^testing.T) {
	alloc := context.allocator

	dir := _w3_make_temp_dir("w3_protos", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	src_path, _ := os.join_path({dir, "proto_extra.ts"}, alloc)
	defer delete(src_path, alloc)
	testing.expect_value(
		t,
		os.write_entire_file(
			src_path,
			"export function polluteString(x: number): number {\n" +
			"  (String.prototype as any).w3Evil = x;\n" +
			"  return x;\n" +
			"}\n" +
			"export function pollutePromise(x: number): number {\n" +
			"  (Promise.prototype as any).w3Evil = x;\n" +
			"  return x;\n" +
			"}\n",
		),
		nil,
	)

	for tc in ([2]struct {
		fn:    string,
		proto: string,
	}{
		{"polluteString", "String.prototype"},
		{"pollutePromise", "Promise.prototype"},
	}) {
		spec := fmt.aprintf("%s#%s", src_path, tc.fn, allocator = alloc)
		defer delete(spec, alloc)
		rep, ok := run_fuzz(
			Fuzz_Options{
				project_root = dir,
				targets      = {spec},
				runs         = 10,
				has_runs     = true,
				seed         = 1,
				has_seed     = true,
				no_shrink    = true,
			},
			alloc,
		)
		defer fuzz_report_destroy(&rep)
		testing.expect(t, !ok && !rep.passed)
		testing.expect_value(t, len(rep.findings), 1)
		if len(rep.findings) == 1 {
			testing.expect_value(t, rep.findings[0].oracle, Fuzz_Oracle_Kind.Prototype_Pollution)
			testing.expect_value(t, rep.findings[0].diag_code, DIAG_X_FUZZ_PROTO_POLLUTION)
			testing.expect_value(t, rep.findings[0].polluted_target, tc.proto)
			testing.expect_value(t, rep.findings[0].polluted_key, "w3Evil")
		}
	}
}

// =============================================================================
// BUG-3B-7 (P2): UTF-8 Rune-Safe String Shrinking
// =============================================================================

@(private = "file")
_Utf8_Shrink_Ctx :: struct {
	saw_invalid_utf8: bool,
	needle:           string,
	alloc:            mem.Allocator,
}

@(private = "file")
_utf8_shrink_eval :: proc(user_data: rawptr, batch_wires: [][]u8) -> (int, bool) {
	ctx := (^_Utf8_Shrink_Ctx)(user_data)
	for w, idx in batch_wires {
		args, ok := wire_decode_args(w, ctx.alloc)
		if !ok || len(args) == 0 {
			continue
		}
		defer wire_destroy_args(args, ctx.alloc)
		if args[0].tag != .String {
			continue
		}
		if !utf8.valid_string(args[0].str_val) {
			ctx.saw_invalid_utf8 = true
			return -1, false
		}
		if strings.contains(args[0].str_val, ctx.needle) {
			return idx, true
		}
	}
	return -1, false
}

@(test)
test_w3_utf8_rune_safe_string_shrinking :: proc(t: ^testing.T) {
	alloc := context.allocator

	a: arena.Arena
	testing.expect_value(t, arena.init(&a, arena.Arena_Options{mode = .Growing_VM, reserve_size = 16 * mem.Kilobyte}), nil)
	defer arena.destroy(&a)
	sc, _ := new(Fuzz_Schema, arena.allocator(&a))
	sc.kind = .String

	init_s, _ := strings.clone("héllo🔥日本語world", alloc)
	init_args := [1]Wire_Value{{tag = .String, str_val = init_s}}
	defer wire_destroy_value(&init_args[0], alloc)

	ctx := _Utf8_Shrink_Ctx{needle = "🔥", alloc = alloc}
	params := [1]^Fuzz_Schema{sc}
	sh := shrink_args_with_oracle(init_args[:], params[:], .Threw_Error, _utf8_shrink_eval, &ctx, alloc)
	defer shrink_result_destroy(&sh, alloc)

	testing.expect(t, !ctx.saw_invalid_utf8, "string shrinker must NEVER produce invalid UTF-8 candidates")
	testing.expect_value(t, len(sh.args), 1)
	if len(sh.args) == 1 {
		testing.expect_value(t, sh.args[0].str_val, "🔥")
		testing.expect(t, utf8.valid_string(sh.args[0].str_val))
	}
}

// =============================================================================
// BUG-3B-8 (P2): Float Shrinker Logarithmic Steps & Infinity Fallback
// =============================================================================

@(private = "file")
_Float_Shrink_Ctx :: struct {
	threshold: f64,
	negative:  bool,
	alloc:     mem.Allocator,
}

@(private = "file")
_float_shrink_eval :: proc(user_data: rawptr, batch_wires: [][]u8) -> (int, bool) {
	ctx := (^_Float_Shrink_Ctx)(user_data)
	for w, idx in batch_wires {
		args, ok := wire_decode_args(w, ctx.alloc)
		if !ok || len(args) == 0 {
			continue
		}
		defer wire_destroy_args(args, ctx.alloc)
		if args[0].tag != .Float64 {
			continue
		}
		v := args[0].float_val
		if ctx.negative {
			if v < ctx.threshold {
				return idx, true
			}
		} else {
			if v > ctx.threshold {
				return idx, true
			}
		}
	}
	return -1, false
}

@(test)
test_w3_float_shrink_logarithmic_and_infinity :: proc(t: ^testing.T) {
	alloc := context.allocator

	a: arena.Arena
	testing.expect_value(t, arena.init(&a, arena.Arena_Options{mode = .Growing_VM, reserve_size = 16 * mem.Kilobyte}), nil)
	defer arena.destroy(&a)
	sc, _ := new(Fuzz_Schema, arena.allocator(&a))
	sc.kind = .Number
	params := [1]^Fuzz_Schema{sc}

	// 1. +Infinity with predicate x > 1000 shrinks cleanly to 1001!
	{
		init := [1]Wire_Value{{tag = .Float64, float_val = math.inf_f64(1)}}
		ctx := _Float_Shrink_Ctx{threshold = 1000.0, alloc = alloc}
		sh := shrink_args_with_oracle(init[:], params[:], .Threw_Error, _float_shrink_eval, &ctx, alloc)
		defer shrink_result_destroy(&sh, alloc)
		testing.expect_value(t, sh.args[0].float_val, 1001.0)
		testing.expectf(t, sh.steps < 40, "expected fast convergence from +Inf, got %d steps", sh.steps)
	}

	// 2. -Infinity with predicate x < -1000 shrinks cleanly to -1001!
	{
		init := [1]Wire_Value{{tag = .Float64, float_val = math.inf_f64(-1)}}
		ctx := _Float_Shrink_Ctx{threshold = -1000.0, negative = true, alloc = alloc}
		sh := shrink_args_with_oracle(init[:], params[:], .Threw_Error, _float_shrink_eval, &ctx, alloc)
		defer shrink_result_destroy(&sh, alloc)
		testing.expect_value(t, sh.args[0].float_val, -1001.0)
		testing.expectf(t, sh.steps < 40, "expected fast convergence from -Inf, got %d steps", sh.steps)
	}

	// 3. 1e308 with predicate x > 500 shrinks cleanly to 501 in < 40 steps!
	{
		init := [1]Wire_Value{{tag = .Float64, float_val = 1e308}}
		ctx := _Float_Shrink_Ctx{threshold = 500.0, alloc = alloc}
		sh := shrink_args_with_oracle(init[:], params[:], .Threw_Error, _float_shrink_eval, &ctx, alloc)
		defer shrink_result_destroy(&sh, alloc)
		testing.expect_value(t, sh.args[0].float_val, 501.0)
		testing.expectf(t, sh.steps < 40, "expected fast convergence from 1e308, got %d steps", sh.steps)
	}
}

// =============================================================================
// BUG-3B-9 (P2): Invalid Dynamic Mode B Descriptor Schema Emits X19101
// =============================================================================

@(test)
test_w3_invalid_dynamic_mode_b_descriptor_emits_x19101 :: proc(t: ^testing.T) {
	alloc := context.allocator

	dir := _w3_make_temp_dir("w3_bad_mode_b", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	fuzz_file, _ := os.join_path({dir, "invalid.fuzz.ts"}, alloc)
	defer delete(fuzz_file, alloc)
	testing.expect_value(
		t,
		os.write_entire_file(
			fuzz_file,
			"function makeBadParams(): any { return [123]; }\n" +
			"export const badProp = {\n" +
			"  params: makeBadParams(),\n" +
			"  run(x: any) { return x; },\n" +
			"};\n",
		),
		nil,
	)

	rep, ok := run_fuzz(
		Fuzz_Options{
			project_root = dir,
			targets      = {fuzz_file},
			runs         = 10,
			has_runs     = true,
			seed         = 1,
			has_seed     = true,
		},
		alloc,
	)
	defer fuzz_report_destroy(&rep)
	testing.expect(t, !ok && !rep.passed, "invalid dynamic Mode B schema must fail instead of silently running with 0 args")
	found_x19101 := false
	for d in rep.diags.items {
		if d.code == DIAG_X_FUZZ_UNSUPPORTED_SIG {
			found_x19101 = true
		}
	}
	testing.expect(t, found_x19101, "expected X19101 diagnostic for invalid dynamic Mode B descriptor")
}

// =============================================================================
// BUG-3B-10 (P3): Explicit CLI --runs/--time/--allow-throws Override JSDoc
// =============================================================================

@(test)
test_w3_cli_overrides_take_precedence_over_jsdoc :: proc(t: ^testing.T) {
	alloc := context.allocator

	dir := _w3_make_temp_dir("w3_jsdoc_prec", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	src_path, _ := os.join_path({dir, "jsdoc_target.ts"}, alloc)
	defer delete(src_path, alloc)
	testing.expect_value(
		t,
		os.write_entire_file(
			src_path,
			"/**\n" +
			" * @mimir-fuzz runs=5000 time=10s allowThrows=none\n" +
			" */\n" +
			"export function alwaysThrows(n: number): number {\n" +
			"  throw new Error('always_boom_' + n);\n" +
			"}\n",
		),
		nil,
	)

	spec := fmt.aprintf("%s#alwaysThrows", src_path, allocator = alloc)
	defer delete(spec, alloc)

	// 1. Explicit CLI overrides (`runs=7`, `allow_throws="all"`) MUST beat JSDoc (`runs=5000`, `allowThrows=none`)!
	rep_ov, ok_ov := run_fuzz(
		Fuzz_Options{
			project_root     = dir,
			targets          = {spec},
			runs             = 7,
			has_runs         = true,
			allow_throws     = "all",
			has_allow_throws = true,
			seed             = 1,
			has_seed         = true,
		},
		alloc,
	)
	defer fuzz_report_destroy(&rep_ov)
	testing.expect(t, ok_ov && rep_ov.passed, "explicit allow_throws='all' must override JSDoc allowThrows=none")
	testing.expect_value(t, rep_ov.total_runs, u64(7))

	// 2. Without explicit overrides, JSDoc `allowThrows=none` still applies and catches the error!
	rep_def, ok_def := run_fuzz(
		Fuzz_Options{
			project_root = dir,
			targets      = {spec},
			seed         = 1,
			has_seed     = true,
			no_shrink    = true,
		},
		alloc,
	)
	defer fuzz_report_destroy(&rep_def)
	testing.expect(t, !ok_def && !rep_def.passed, "JSDoc allowThrows=none must apply when CLI did not override")
}

// =============================================================================
// BUG-3B-11 (P3): BigInt & Date Bisection Shrinking Toward 0
// =============================================================================

@(private = "file")
_BigInt_Date_Ctx :: struct {
	threshold: i64,
	negative:  bool,
	is_date:   bool,
	alloc:     mem.Allocator,
}

@(private = "file")
_bigint_date_eval :: proc(user_data: rawptr, batch_wires: [][]u8) -> (int, bool) {
	ctx := (^_BigInt_Date_Ctx)(user_data)
	for w, idx in batch_wires {
		args, ok := wire_decode_args(w, ctx.alloc)
		if !ok || len(args) == 0 {
			continue
		}
		defer wire_destroy_args(args, ctx.alloc)
		if ctx.is_date {
			if args[0].tag != .Date {
				continue
			}
			v := args[0].float_val
			if ctx.negative {
				if v < f64(ctx.threshold) {
					return idx, true
				}
			} else if v > f64(ctx.threshold) {
				return idx, true
			}
		} else {
			if args[0].tag != .BigInt {
				continue
			}
			s := args[0].str_val
			if v, pok := strconv.parse_i64(s, 10); pok {
				if ctx.negative {
					if v < ctx.threshold {
						return idx, true
					}
				} else if v > ctx.threshold {
					return idx, true
				}
			} else if len(s) > 0 {
				// Huge positive/negative decimal string beyond i64 range.
				is_neg := s[0] == '-'
				if ctx.negative && is_neg {
					return idx, true
				}
				if !ctx.negative && !is_neg {
					return idx, true
				}
			}
		}
	}
	return -1, false
}

@(test)
test_w3_bigint_and_date_bisection_shrinking :: proc(t: ^testing.T) {
	alloc := context.allocator

	a: arena.Arena
	testing.expect_value(t, arena.init(&a, arena.Arena_Options{mode = .Growing_VM, reserve_size = 16 * mem.Kilobyte}), nil)
	defer arena.destroy(&a)
	aa := arena.allocator(&a)

	// 1. Huge positive BigInt shrinks via logarithmic + binary bisection to 1001!
	{
		bi_sc, _ := new(Fuzz_Schema, aa)
		bi_sc.kind = .BigInt
		params := [1]^Fuzz_Schema{bi_sc}

		big_str, _ := strings.clone("1000000000000000000000", alloc)
		init := [1]Wire_Value{{tag = .BigInt, str_val = big_str}}
		defer wire_destroy_value(&init[0], alloc)

		ctx := _BigInt_Date_Ctx{threshold = 1000, alloc = alloc}
		sh := shrink_args_with_oracle(init[:], params[:], .Threw_Error, _bigint_date_eval, &ctx, alloc)
		defer shrink_result_destroy(&sh, alloc)
		testing.expect_value(t, sh.args[0].str_val, "1001")
	}

	// 2. Negative BigInt shrinks cleanly to -43!
	{
		bi_sc, _ := new(Fuzz_Schema, aa)
		bi_sc.kind = .BigInt
		params := [1]^Fuzz_Schema{bi_sc}

		neg_str, _ := strings.clone("-500000", alloc)
		init := [1]Wire_Value{{tag = .BigInt, str_val = neg_str}}
		defer wire_destroy_value(&init[0], alloc)

		ctx := _BigInt_Date_Ctx{threshold = -42, negative = true, alloc = alloc}
		sh := shrink_args_with_oracle(init[:], params[:], .Threw_Error, _bigint_date_eval, &ctx, alloc)
		defer shrink_result_destroy(&sh, alloc)
		testing.expect_value(t, sh.args[0].str_val, "-43")
	}

	// 3. Date timestamp bisects toward 0 -> converges to 10001!
	{
		dt_sc, _ := new(Fuzz_Schema, aa)
		dt_sc.kind = .Date
		params := [1]^Fuzz_Schema{dt_sc}

		init := [1]Wire_Value{{tag = .Date, float_val = 1_700_000_000_000.0}}
		ctx := _BigInt_Date_Ctx{threshold = 10000, is_date = true, alloc = alloc}
		sh := shrink_args_with_oracle(init[:], params[:], .Threw_Error, _bigint_date_eval, &ctx, alloc)
		defer shrink_result_destroy(&sh, alloc)
		testing.expect_value(t, sh.args[0].float_val, 10001.0)
	}
}
