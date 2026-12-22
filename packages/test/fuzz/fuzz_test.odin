package fuzz

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"
import "mimir:arena"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import config "../../config"

@(private = "file")
_temp_dir_seq: u64 = 0

@(private = "file")
_make_temp_test_dir :: proc(label: string, allocator: mem.Allocator) -> string {
	seq := sync.atomic_add(&_temp_dir_seq, 1) + 1
	pid := u64(posix.getpid())
	tick := u64(time.tick_now()._nsec) & 0xFFFF_FFFF
	dir := fmt.aprintf("/tmp/mimir-fuzz-test-%s-%d-%d-%x", label, pid, seq, tick, allocator = allocator)
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
_write_file_in_dir :: proc(dir: string, rel: string, content: string, allocator: mem.Allocator) -> string {
	full, err := os.join_path({dir, rel}, allocator)
	assert(err == .None)
	parent := _path_dirname(full)
	if len(parent) > 0 && parent != "." {
		_ = os.make_directory_all(parent)
	}
	werr := os.write_entire_file(full, content)
	assert(werr == nil)
	return full
}

// =============================================================================
// Unit Test 1: Deterministic PRNG & Bounded Sampling
// =============================================================================

@(test)
test_rng_determinism_and_ranges :: proc(t: ^testing.T) {
	r1 := rng_seed(0xDEADBEEF_CAFEBABE)
	r2 := rng_seed(0xDEADBEEF_CAFEBABE)
	r3 := rng_seed(0x12345678_9ABCDEF0)

	diff_count := 0
	for _ in 0 ..< 128 {
		a := rng_next_u64(&r1)
		b := rng_next_u64(&r2)
		c := rng_next_u64(&r3)
		testing.expect_value(t, a, b)
		if a != c {
			diff_count += 1
		}
	}
	testing.expect(t, diff_count > 100, "distinct seeds must diverge")

	for _ in 0 ..< 256 {
		idx := rng_index(&r1, 7)
		testing.expect(t, idx >= 0 && idx < 7, "rng_index out of [0, 7)")
		iv := rng_int_range(&r1, -50, 50)
		testing.expect(t, iv >= -50 && iv <= 50, "rng_int_range out of [-50, 50]")
		u := rng_f64_unit(&r1)
		testing.expect(t, u >= 0.0 && u < 1.0, "rng_f64_unit out of [0, 1)")
	}
}

// =============================================================================
// Unit Test 2: Binary Wire Roundtrip, JS Formatting & Malformed Rejection
// =============================================================================

@(test)
test_wire_roundtrip_and_malformed_rejection :: proc(t: ^testing.T) {
	alloc := context.allocator

	bytes_data, _ := make([]u8, 3, alloc)
	bytes_data[0] = 0x01
	bytes_data[1] = 0x7F
	bytes_data[2] = 0xFF

	arr_elems, _ := make([]Wire_Value, 2, alloc)
	arr_elems[0] = Wire_Value{tag = .Int53, int_val = -42}
	arr_elems[1] = Wire_Value{tag = .Bool, bool_val = true}

	obj_props, _ := make([]Wire_Obj_Prop, 1, alloc)
	proto_k, _ := strings.clone("__proto__", alloc)
	obj_props[0] = Wire_Obj_Prop{key = proto_k, val = Wire_Value{tag = .Int53, int_val = 1}}

	map_entries, _ := make([]Wire_Map_Entry, 1, alloc)
	mk, _ := strings.clone("k", alloc)
	map_entries[0] = Wire_Map_Entry{
		key = Wire_Value{tag = .String, str_val = mk},
		val = Wire_Value{tag = .Float64, float_val = 3.5},
	}

	set_elems, _ := make([]Wire_Value, 1, alloc)
	sv, _ := strings.clone("item", alloc)
	set_elems[0] = Wire_Value{tag = .String, str_val = sv}

	hello_s, _ := strings.clone("hello\n\"world\"", alloc)
	bi_s, _ := strings.clone("9007199254740993", alloc)

	orig, _ := make([]Wire_Value, 13, alloc)
	orig[0] = Wire_Value{tag = .Undefined}
	orig[1] = Wire_Value{tag = .Null}
	orig[2] = Wire_Value{tag = .Bool, bool_val = true}
	orig[3] = Wire_Value{tag = .Int53, int_val = 9007199254740991}
	orig[4] = Wire_Value{tag = .Float64, float_val = -12.75}
	orig[5] = Wire_Value{tag = .String, str_val = hello_s}
	orig[6] = Wire_Value{tag = .Bytes, bytes_val = bytes_data}
	orig[7] = Wire_Value{tag = .Array, elems = arr_elems}
	orig[8] = Wire_Value{tag = .Object, props = obj_props}
	orig[9] = Wire_Value{tag = .Map, entries = map_entries}
	orig[10] = Wire_Value{tag = .Set, elems = set_elems}
	orig[11] = Wire_Value{tag = .Date, float_val = 1700000000000.0}
	orig[12] = Wire_Value{tag = .BigInt, str_val = bi_s}
	defer wire_destroy_args(orig, alloc)

	buf, _ := make([dynamic]u8, 0, 256, alloc)
	defer delete(buf)
	testing.expect_value(t, wire_encode_args(orig, &buf), mem.Allocator_Error.None)

	decoded, ok := wire_decode_args(buf[:], alloc)
	testing.expect(t, ok, "valid wire payload must decode cleanly")
	defer wire_destroy_args(decoded, alloc)

	testing.expect_value(t, len(decoded), 13)
	testing.expect_value(t, decoded[0].tag, Wire_Tag.Undefined)
	testing.expect_value(t, decoded[1].tag, Wire_Tag.Null)
	testing.expect_value(t, decoded[2].bool_val, true)
	testing.expect_value(t, decoded[3].int_val, i64(9007199254740991))
	testing.expect_value(t, decoded[4].float_val, f64(-12.75))
	testing.expect_value(t, decoded[5].str_val, "hello\n\"world\"")
	testing.expect_value(t, len(decoded[6].bytes_val), 3)
	testing.expect_value(t, decoded[6].bytes_val[2], u8(0xFF))
	testing.expect_value(t, len(decoded[7].elems), 2)
	testing.expect_value(t, decoded[7].elems[0].int_val, i64(-42))
	testing.expect_value(t, len(decoded[8].props), 1)
	testing.expect_value(t, decoded[8].props[0].key, "__proto__")
	testing.expect_value(t, len(decoded[9].entries), 1)
	testing.expect_value(t, decoded[9].entries[0].key.str_val, "k")
	testing.expect_value(t, len(decoded[10].elems), 1)
	testing.expect_value(t, decoded[11].float_val, f64(1700000000000.0))
	testing.expect_value(t, decoded[12].str_val, "9007199254740993")

	// Human-readable JS formatter check.
	js_repr := wire_format_args_js(decoded, alloc)
	defer delete(js_repr, alloc)
	testing.expect(t, strings.contains(js_repr, `\"world\"`), "JS string escaping expected")
	testing.expect(t, strings.contains(js_repr, `"__proto__": 1`), "proto key must appear in JS repr")
	testing.expect(t, strings.contains(js_repr, "9007199254740993n"), "BigInt suffix expected")
	testing.expect(t, strings.contains(js_repr, "new Uint8Array([1, 127, 255])"), "Uint8Array literal expected")

	// Malformed / truncated / trailing garbage wire buffers must be rejected cleanly with zero leaks.
	empty_res, empty_ok := wire_decode_args(nil, alloc)
	testing.expect(t, !empty_ok && len(empty_res) == 0, "empty wire must fail")

	trunc_res, trunc_ok := wire_decode_args(buf[:len(buf) / 2], alloc)
	testing.expect(t, !trunc_ok && len(trunc_res) == 0, "truncated wire must fail cleanly")

	bad_tag := [3]u8{1, 0, 99}
	bt_res, bt_ok := wire_decode_args(bad_tag[:], alloc)
	testing.expect(t, !bt_ok && len(bt_res) == 0, "unknown wire tag must fail")

	// Trailing garbage after valid payload must fail.
	_, _ = append(&buf, u8(0xAA))
	tr_res, tr_ok := wire_decode_args(buf[:], alloc)
	testing.expect(t, !tr_ok && len(tr_res) == 0, "trailing garbage must fail")
}

// =============================================================================
// Unit Test 3: AST Dictionary & ReDoS Pump Synthesis
// =============================================================================

@(test)
test_dict_and_redos_pump_synthesis :: proc(t: ^testing.T) {
	alloc := context.allocator
	src_code := `
const TOKEN = "SECRET_KEY";
const RE1 = /^(a+)+$/;
const RE2 = new RegExp("^(\\d+)+$");
const RE3 = /^(ab|aba)+$/;
export function check(s: string, n: number): boolean {
	if (s === "MAGIC_HEADER" && n > 42) return RE1.test(s) || RE2.test(s) || RE3.test(s);
	return s.startsWith(` + "`prefix_`" + `);
}
`
	desc, _ := source.descriptor_from_path("sample.ts")
	sf, sferr := source.from_string(sp.Source_Id(1), "sample.ts", src_code, desc)
	testing.expect(t, sferr == nil, "source.from_string must succeed")
	defer source.destroy(&sf)

	p_arena: arena.Arena
	testing.expect_value(t, arena.init(&p_arena, arena.Arena_Options{mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}), nil)
	defer arena.destroy(&p_arena)

	pres := parser.parse(&p_arena, &sf, nil, {})
	testing.expect(t, pres.program != nil, "parser must produce AST")

	d: Fuzz_Dict
	testing.expect_value(t, fuzz_dict_init(&d, alloc), mem.Allocator_Error.None)
	defer fuzz_dict_destroy(&d)

	fuzz_dict_extract_program(&d, pres.program)

	has_secret := false
	has_magic := false
	has_prefix := false
	for s in d.strings {
		if s == "SECRET_KEY" {
			has_secret = true
		} else if s == "MAGIC_HEADER" {
			has_magic = true
		} else if s == "prefix_" {
			has_prefix = true
		}
	}
	testing.expect(t, has_secret, "expected SECRET_KEY in AST dict")
	testing.expect(t, has_magic, "expected MAGIC_HEADER in AST dict")
	testing.expect(t, has_prefix, "expected template quasi prefix_ in AST dict")

	has_42 := false
	has_43 := false
	for nv in d.numbers {
		if nv == 42 {
			has_42 = true
		} else if nv == 43 {
			has_43 = true
		}
	}
	testing.expect(t, has_42 && has_43, "expected 42 and adjacent boundary 43 in numeric dict")

	has_a_pump := false
	has_0_pump := false
	for p in d.pumps {
		if strings.has_prefix(p, "aaaaaaaaaaaaaaaaaaaaaaaaaa") && strings.has_suffix(p, "!") {
			has_a_pump = true
		}
		if strings.has_prefix(p, "00000000000000000000000000") && strings.has_suffix(p, "!") {
			has_0_pump = true
		}
	}
	testing.expect(t, has_a_pump, "expected synthesized ReDoS 'a' pump for (a+)+")
	testing.expect(t, has_0_pump, "expected synthesized ReDoS '0' pump for (\\d+)+")
}

// =============================================================================
// Unit Test 4: TypeScript Schema Lowering, JSDoc Hints & Workspace-Only ResolveMap
// =============================================================================

@(test)
test_schema_lowering_and_jsdoc_hints :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("schema", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	dts_path := _write_file_in_dir(dir, "types.d.ts", "export interface AmbientOnly { x: number; }\n", alloc)
	defer delete(dts_path, alloc)
	helper_path := _write_file_in_dir(dir, "helper.ts", "export function helperAdd(a: number, b: number): number { return a + b; }\n", alloc)
	defer delete(helper_path, alloc)

	target_src := `
import { helperAdd } from "./helper";
import type { AmbientOnly } from "./types";

export enum Mode { Fast = "fast", Safe = "safe" }
export interface Opts {
	label: string;
	retries?: number;
}
export interface TreeNode {
	val: number;
	next?: TreeNode;
}

/**
 * @mimir-fuzz runs=200 allowThrows=ValidationError
 * @mimir-param count int min=1 max=50
 * @mimir-param tag minLen=2 maxLen=12
 */
export function complexTarget(
	tag: string,
	count: number,
	flag: boolean,
	mode: Mode,
	opts: Opts,
	items: [string, number],
	bag: Record<string, number>,
	raw: Uint8Array,
	when: Date,
	tree: TreeNode,
): number {
	const _unused: AmbientOnly | null = null;
	void _unused;
	return helperAdd(count, flag ? 1 : 0) + tag.length + mode.length + opts.label.length + items[1] + Object.keys(bag).length + raw.length + when.getTime() + tree.val;
}

export function withCallback(cb: (x: number) => void): void {
	cb(1);
}
`
	target_path := _write_file_in_dir(dir, "target.ts", target_src, alloc)
	defer delete(target_path, alloc)

	diags: diag.Diag_Bag
	_ = diag.bag_init(&diags, diag.Bag_Options{unlimited = true}, alloc)
	defer diag.bag_destroy(&diags)

	specs, ok := load_target_specs(Raw_Target{
		file_path   = target_path,
		export_name = "complexTarget",
		mode        = .Export_Fn,
	}, dir, "", "", &diags, alloc)
	defer {
		for &sp in specs {
			fuzz_target_spec_destroy(&sp)
		}
		delete(specs)
	}
	testing.expect(t, ok && len(specs) == 1, "complexTarget schema lowering must succeed")
	sp := &specs[0]
	testing.expect_value(t, len(sp.params), 10)
	testing.expect_value(t, sp.runs_override, 200)
	testing.expect_value(t, sp.allow_throws_override, "ValidationError")

	// Param 0: tag: string with JSDoc minLen=2 maxLen=12
	testing.expect_value(t, sp.params[0].kind, Fuzz_Schema_Kind.String)
	testing.expect(t, sp.params[0].has_min_len && sp.params[0].min_len == 2, "expected JSDoc minLen=2")
	testing.expect(t, sp.params[0].has_max_len && sp.params[0].max_len == 12, "expected JSDoc maxLen=12")

	// Param 1: count: number tightened to int [1, 50]
	testing.expect_value(t, sp.params[1].kind, Fuzz_Schema_Kind.Int)
	testing.expect(t, sp.params[1].has_min && sp.params[1].min_val == 1, "expected JSDoc min=1")
	testing.expect(t, sp.params[1].has_max && sp.params[1].max_val == 50, "expected JSDoc max=50")

	// Param 2: boolean
	testing.expect_value(t, sp.params[2].kind, Fuzz_Schema_Kind.Boolean)
	// Param 3: enum Mode ("fast" | "safe")
	testing.expect_value(t, sp.params[3].kind, Fuzz_Schema_Kind.Union)
	// Param 4: interface Opts
	testing.expect_value(t, sp.params[4].kind, Fuzz_Schema_Kind.Object)
	testing.expect_value(t, len(sp.params[4].fields), 2)
	// Param 5: tuple [string, number]
	testing.expect_value(t, sp.params[5].kind, Fuzz_Schema_Kind.Tuple)
	testing.expect_value(t, len(sp.params[5].variants), 2)
	// Param 6: Record<string, number>
	testing.expect_value(t, sp.params[6].kind, Fuzz_Schema_Kind.Record)
	// Param 7: Uint8Array -> Bytes
	testing.expect_value(t, sp.params[7].kind, Fuzz_Schema_Kind.Bytes)
	// Param 8: Date -> Date
	testing.expect_value(t, sp.params[8].kind, Fuzz_Schema_Kind.Date)
	// Param 9: recursive TreeNode bounded cleanly -> Object
	testing.expect_value(t, sp.params[9].kind, Fuzz_Schema_Kind.Object)

	// Verify resolve_edges includes helper.ts and NEVER includes .d.ts or node_modules!
	found_helper := false
	for e in sp.resolve_edges {
		testing.expect(t, !strings.has_suffix(e.target_file, ".d.ts"), ".d.ts must NEVER appear in resolveMap")
		testing.expect(t, !strings.contains(e.target_file, "node_modules"), "node_modules must NEVER appear in resolveMap")
		if e.specifier == "./helper" && strings.has_suffix(e.target_file, "helper.ts") {
			found_helper = true
		}
	}
	testing.expect(t, found_helper, "expected ./helper -> helper.ts in workspace resolveMap")

	// Unsupported callback parameter must emit DIAG_X_FUZZ_UNSUPPORTED_SIG (X19101).
	cb_diags: diag.Diag_Bag
	_ = diag.bag_init(&cb_diags, diag.Bag_Options{unlimited = true}, alloc)
	defer diag.bag_destroy(&cb_diags)

	cb_specs, cb_ok := load_target_specs(Raw_Target{
		file_path   = target_path,
		export_name = "withCallback",
		mode        = .Export_Fn,
	}, dir, "", "", &cb_diags, alloc)
	defer {
		for &cs in cb_specs {
			fuzz_target_spec_destroy(&cs)
		}
		delete(cb_specs)
	}
	testing.expect(t, !cb_ok, "callback target must fail schema lowering")
	testing.expect(t, len(cb_diags.items) > 0 && cb_diags.items[0].code == DIAG_X_FUZZ_UNSUPPORTED_SIG, "expected X19101 diagnostic")
}

// =============================================================================
// Unit Test 5: Mutator, Crossover Bounds & Entropic Corpus Scheduler
// =============================================================================

@(test)
test_mutator_bounds_and_entropic_corpus :: proc(t: ^testing.T) {
	alloc := context.allocator
	rng := rng_seed(42)

	s_int := Fuzz_Schema{kind = .Int, has_min = true, min_val = 10, has_max = true, max_val = 20}
	s_str := Fuzz_Schema{kind = .String, has_min_len = true, min_len = 3, has_max_len = true, max_len = 8}
	params := [2]^Fuzz_Schema{&s_int, &s_str}

	dict: Fuzz_Dict
	_ = fuzz_dict_init(&dict, alloc)
	defer fuzz_dict_destroy(&dict)
	fuzz_dict_add_string(&dict, "SUPERLONGSTRINGTHATEXCEEDSBOUND")
	fuzz_dict_add_number(&dict, 15)

	a := gen_args(&rng, params[:], &dict, alloc)
	defer wire_destroy_args(a, alloc)
	b := gen_args(&rng, params[:], &dict, alloc)
	defer wire_destroy_args(b, alloc)

	for _ in 0 ..< 64 {
		m := mutate_args(&rng, a, params[:], &dict, alloc)
		testing.expect(t, m[0].int_val >= 10 && m[0].int_val <= 20, "mutated int out of [10, 20]")
		testing.expect(t, len(m[1].str_val) >= 3 && len(m[1].str_val) <= 8, "mutated string out of [3, 8]")
		wire_destroy_args(m, alloc)

		x := crossover_args(&rng, a, b, params[:], alloc)
		testing.expect(t, x[0].int_val >= 10 && x[0].int_val <= 20, "crossed int out of [10, 20]")
		testing.expect(t, len(x[1].str_val) >= 3 && len(x[1].str_val) <= 8, "crossed string out of [3, 8]")
		wire_destroy_args(x, alloc)
	}

	// AFL hit buckets check.
	testing.expect_value(t, afl_hit_bucket(0), u8(0))
	testing.expect_value(t, afl_hit_bucket(1), u8(1))
	testing.expect_value(t, afl_hit_bucket(3), u8(3))
	testing.expect_value(t, afl_hit_bucket(4), u8(4))
	testing.expect_value(t, afl_hit_bucket(12), u8(5))
	testing.expect_value(t, afl_hit_bucket(20), u8(6))
	testing.expect_value(t, afl_hit_bucket(100), u8(7))
	testing.expect_value(t, afl_hit_bucket(500), u8(8))

	// Entropic scheduler energy check: rare edge seed > common-only edge seed.
	c: Corpus
	_ = corpus_init(&c, alloc)
	defer corpus_destroy(&c)

	common_hits := [1]Edge_Hit{{edge_id = 100, bucket = 1}}
	rare_hits := [2]Edge_Hit{{edge_id = 100, bucket = 1}, {edge_id = 999, bucket = 1}}

	testing.expect(t, corpus_record_coverage(&c, common_hits[:]), "first edge must be novel")
	testing.expect(t, !corpus_record_coverage(&c, common_hits[:]), "same edge+bucket must not be novel")
	testing.expect(t, corpus_record_coverage(&c, rare_hits[:]), "new edge 999 must be novel")

	w1 := [3]u8{1, 0, 0}
	w2 := [3]u8{1, 0, 1}
	w3 := [3]u8{1, 0, 2}
	testing.expect(t, corpus_add_seed(&c, w1[:], common_hits[:], 1), "seed 1 added")
	testing.expect(t, !corpus_add_seed(&c, w1[:], common_hits[:], 2), "duplicate wire must be ignored")
	testing.expect(t, corpus_add_seed(&c, w2[:], common_hits[:], 3), "seed 2 added")
	testing.expect(t, corpus_add_seed(&c, w3[:], rare_hits[:], 4), "seed 3 (rare edge) added")

	e_common := corpus_entry_energy(&c, 0)
	e_rare := corpus_entry_energy(&c, 2)
	testing.expect(t, e_rare > e_common, "rare-edge seed must receive strictly higher Entropic energy")
}

// =============================================================================
// Unit Test 6: Speculative Batched ddmin Shrinker (Pure Odin)
// =============================================================================

@(private = "file")
_pure_shrink_oracle :: proc(user_data: rawptr, batch_wires: [][]u8) -> (hit_index: int, matched: bool) {
	alloc := (^mem.Allocator)(user_data)^
	for w, i in batch_wires {
		args, ok := wire_decode_args(w, alloc)
		if !ok {
			continue
		}
		is_bug := len(args) == 2 &&
			args[0].tag == .String &&
			strings.contains(args[0].str_val, "MAGIC") &&
			args[1].tag == .Int53 &&
			args[1].int_val > 42
		wire_destroy_args(args, alloc)
		if is_bug {
			return i, true
		}
	}
	return -1, false
}

@(test)
test_shrinker_ddmin_pure_odin :: proc(t: ^testing.T) {
	alloc := context.allocator
	s_str := Fuzz_Schema{kind = .String}
	s_int := Fuzz_Schema{kind = .Int}
	params := [2]^Fuzz_Schema{&s_str, &s_int}

	init_args, _ := make([]Wire_Value, 2, alloc)
	init_args[0] = Wire_Value{tag = .String, str_val = strings.clone("zzzz_PREFIX_MAGIC_SUFFIX_9999", alloc) or_else ""}
	init_args[1] = Wire_Value{tag = .Int53, int_val = 123456}
	defer wire_destroy_args(init_args, alloc)

	sh := shrink_args_with_oracle(init_args, params[:], .Threw_Error, _pure_shrink_oracle, &alloc, alloc)
	defer shrink_result_destroy(&sh, alloc)

	testing.expect(t, sh.steps > 0, "shrinker must perform simplification steps")
	testing.expect_value(t, sh.args[0].str_val, "MAGIC")
	testing.expect_value(t, sh.args[1].int_val, i64(43))
}

// =============================================================================
// Unit Test 7: Compact Text & RFC 8259 JSONL Escaping
// =============================================================================

@(test)
test_format_text_and_jsonl_escaping :: proc(t: ^testing.T) {
	alloc := context.allocator
	rep := Fuzz_Report{
		seed       = 1337,
		elapsed_ms = 250,
		total_runs = 1000,
		total_edges = 42,
		passed     = false,
		allocator  = alloc,
	}
	_ = diag.bag_init(&rep.diags, {}, alloc)
	rep.targets, _ = make([dynamic]Fuzz_Target_Result, 0, 1, alloc)
	rep.findings, _ = make([dynamic]Fuzz_Finding, 0, 1, alloc)
	defer fuzz_report_destroy(&rep)

	_, _ = append(&rep.targets, Fuzz_Target_Result{
		target_id     = strings.clone("src/a.ts#fn", alloc) or_else "",
		file_path     = strings.clone("/tmp/src/a.ts", alloc) or_else "",
		export_name   = strings.clone("fn", alloc) or_else "",
		seed          = 1337,
		runs          = 1000,
		elapsed_ms    = 250,
		edges_covered = 42,
		corpus_size   = 5,
		finding_index = 0,
		passed        = false,
	})
	_, _ = append(&rep.findings, Fuzz_Finding{
		target_id     = strings.clone("src/a.ts#fn", alloc) or_else "",
		file_path     = strings.clone("/tmp/src/a.ts", alloc) or_else "",
		export_name   = strings.clone("fn", alloc) or_else "",
		oracle        = .Threw_Error,
		diag_code     = DIAG_X_FUZZ_CRASH_FOUND,
		error_name    = strings.clone("Error", alloc) or_else "",
		error_message = strings.clone("bad \"quote\"\nline2\t\x00\x1b\\slash", alloc) or_else "",
		args_js       = strings.clone("(\"a\\nb\")", alloc) or_else "",
		seed          = 1337,
		shrink_steps  = 4,
	})

	txt_b: strings.Builder
	strings.builder_init_len_cap(&txt_b, 0, 256, alloc)
	defer strings.builder_destroy(&txt_b)
	testing.expect_value(t, format_fuzz_report(strings.to_writer(&txt_b), &rep), .None)
	txt := strings.to_string(txt_b)
	testing.expect(t, strings.contains(txt, "fuzz FAIL"), "text report must contain verdict")
	testing.expect(t, strings.contains(txt, "X19104"), "text report must contain X19104")

	jsonl_b: strings.Builder
	strings.builder_init_len_cap(&jsonl_b, 0, 512, alloc)
	defer strings.builder_destroy(&jsonl_b)
	testing.expect_value(t, format_fuzz_report_jsonl(strings.to_writer(&jsonl_b), &rep), .None)
	jsonl := strings.to_string(jsonl_b)

	// Parse EVERY JSONL line with core:encoding/json to prove strict RFC 8259 validity!
	lines := strings.split_lines(strings.trim_space(jsonl), alloc)
	defer delete(lines, alloc)
	testing.expect(t, len(lines) >= 3, "expected summary + target + finding JSONL lines")
	for line in lines {
		parsed, perr := json.parse(transmute([]u8)line, allocator = alloc)
		testing.expect_value(t, perr, json.Error.None)
		if perr == .None {
			json.destroy_value(parsed, alloc)
		}
	}
	_ = math.F64_MAX
}

// =============================================================================
// Live Node v22 E2E Test 1: Coverage-Guided Nested Branch Bug + Clean Shrink
// =============================================================================

@(test)
test_e2e_1_coverage_guided_nested_branch_and_shrink :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("e2e1", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	target_path := _write_file_in_dir(dir, "src/branch.ts", `
export function checkNested(s: string, n: number): number {
	if (s.includes("MAGIC")) {
		if (n > 42) {
			throw new Error("boom");
		}
		return 1;
	}
	return 0;
}
`, alloc)
	defer delete(target_path, alloc)

	spec_arg := fmt.aprintf("%s#checkNested", target_path, allocator = alloc)
	defer delete(spec_arg, alloc)

	targets := [1]string{spec_arg}
	rep, ok := run_fuzz(Fuzz_Options{
		targets      = targets[:],
		project_root = dir,
		time_ms      = 5000,
		runs         = 4000,
		seed         = 12345,
		has_seed     = true,
		timeout_ms   = 250,
	}, alloc)
	defer fuzz_report_destroy(&rep)

	testing.expect(t, !ok && !rep.passed, "fuzzer must catch nested branch bug")
	testing.expect_value(t, len(rep.findings), 1)
	if len(rep.findings) == 1 {
		f := &rep.findings[0]
		testing.expect_value(t, f.oracle, Fuzz_Oracle_Kind.Threw_Error)
		testing.expect_value(t, f.diag_code, DIAG_X_FUZZ_CRASH_FOUND)
		testing.expect(t, strings.contains(f.error_message, "boom"), "expected 'boom' error message")
		testing.expect(t, strings.contains(f.args_js, `"MAGIC"`), "shrunk args must contain MAGIC")
		testing.expect(t, strings.contains(f.args_js, "43"), "shrunk number must reach minimal boundary 43")
		testing.expect(t, len(f.crash_file) > 0 && os.is_file(f.crash_file), "crash artifact must be persisted")
	}
}

// =============================================================================
// Live Node v22 E2E Test 2: Prototype Pollution Oracle
// =============================================================================

@(test)
test_e2e_2_prototype_pollution_oracle :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("e2e2", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	target_path := _write_file_in_dir(dir, "src/merge.ts", `
export function unsafeMerge(input: Record<string, any>): Record<string, any> {
	const dst: Record<string, any> = {};
	if (!input || typeof input !== "object") return dst;
	for (const k of Object.keys(input)) {
		const v = input[k];
		if (v && typeof v === "object") {
			const cur = dst[k];
			if (cur && typeof cur === "object") {
				for (const ik of Object.keys(v)) {
					cur[ik] = v[ik];
				}
			} else {
				dst[k] = v;
			}
		} else {
			dst[k] = v;
		}
	}
	return dst;
}
`, alloc)
	defer delete(target_path, alloc)

	spec_arg := fmt.aprintf("%s#unsafeMerge", target_path, allocator = alloc)
	defer delete(spec_arg, alloc)

	targets := [1]string{spec_arg}
	rep, ok := run_fuzz(Fuzz_Options{
		targets      = targets[:],
		project_root = dir,
		time_ms      = 5000,
		runs         = 2000,
		seed         = 777,
		has_seed     = true,
		timeout_ms   = 250,
	}, alloc)
	defer fuzz_report_destroy(&rep)

	testing.expect(t, !ok && !rep.passed, "fuzzer must catch prototype pollution")
	testing.expect_value(t, len(rep.findings), 1)
	if len(rep.findings) == 1 {
		f := &rep.findings[0]
		testing.expect_value(t, f.oracle, Fuzz_Oracle_Kind.Prototype_Pollution)
		testing.expect_value(t, f.diag_code, DIAG_X_FUZZ_PROTO_POLLUTION)
		testing.expect_value(t, f.polluted_target, "Object.prototype")
		testing.expect(t, len(f.polluted_key) > 0, "polluted key must be reported")
	}
}

// =============================================================================
// Live Node v22 E2E Test 3: ReDoS / Hang Watchdog + PGID Kill + Batch Bisection
// =============================================================================

@(test)
test_e2e_3_redos_hang_watchdog_pgid_bisect :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("e2e3", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	target_path := _write_file_in_dir(dir, "src/redos.ts", `
const EVIL_RE = /^(a+)+$/;
export function validateTag(s: string): boolean {
	return EVIL_RE.test(s);
}
`, alloc)
	defer delete(target_path, alloc)

	spec_arg := fmt.aprintf("%s#validateTag", target_path, allocator = alloc)
	defer delete(spec_arg, alloc)

	targets := [1]string{spec_arg}
	rep, ok := run_fuzz(Fuzz_Options{
		targets      = targets[:],
		project_root = dir,
		time_ms      = 5000,
		runs         = 1000,
		seed         = 99,
		has_seed     = true,
		timeout_ms   = 120,
		has_timeout_ms = true,
	}, alloc)
	defer fuzz_report_destroy(&rep)

	testing.expect(t, !ok && !rep.passed, "fuzzer must catch ReDoS hang via OS poll watchdog")
	testing.expect_value(t, len(rep.findings), 1)
	if len(rep.findings) == 1 {
		f := &rep.findings[0]
		testing.expect_value(t, f.oracle, Fuzz_Oracle_Kind.Hang_Timeout)
		testing.expect_value(t, f.diag_code, DIAG_X_FUZZ_HANG_FOUND)
		testing.expect(t, strings.contains(f.args_js, "aaaa"), "bisected hang witness must be the ReDoS pump string")
	}

	// Verify temp worker file was cleaned up cleanly from cache dir.
	cache_fuzz, _ := os.join_path({dir, ".mimir", "cache", "fuzz"}, alloc)
	defer delete(cache_fuzz, alloc)
	if infos, rerr := os.read_all_directory_by_path(cache_fuzz, alloc); rerr == nil {
		defer os.file_info_slice_delete(infos, alloc)
		for fi in infos {
			testing.expect(t, !strings.has_prefix(fi.name, ".mimir-fuzz-worker-"), "temp worker script must be removed on shutdown")
		}
	}
}

// =============================================================================
// Live Node v22 E2E Test 4: Async Rejection & allow_throws Policy
// =============================================================================

@(test)
test_e2e_4_async_rejection_and_allow_throws :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("e2e4", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	target_path := _write_file_in_dir(dir, "src/async_port.ts", `
export async function parsePort(n: number): Promise<number> {
	await Promise.resolve();
	if (n < 0) {
		throw new RangeError("negative port");
	}
	if (n > 100) {
		throw new TypeError("unexpected port overflow");
	}
	return n;
}

export async function onlyRangeError(n: number): Promise<number> {
	await Promise.resolve();
	if (n < 0) {
		throw new RangeError("expected range error");
	}
	return n;
}
`, alloc)
	defer delete(target_path, alloc)

	// 1. allow_throws = "RangeError" suppresses RangeError, catches TypeError as Async_Rejection!
	spec1 := fmt.aprintf("%s#parsePort", target_path, allocator = alloc)
	defer delete(spec1, alloc)
	t1 := [1]string{spec1}
	rep1, ok1 := run_fuzz(Fuzz_Options{
		targets          = t1[:],
		project_root     = dir,
		time_ms          = 4000,
		runs             = 2000,
		seed             = 555,
		has_seed         = true,
		timeout_ms       = 250,
		allow_throws     = "RangeError",
		has_allow_throws = true,
	}, alloc)
	defer fuzz_report_destroy(&rep1)

	testing.expect(t, !ok1 && !rep1.passed, "TypeError must NOT be suppressed by allow_throws=RangeError")
	testing.expect_value(t, len(rep1.findings), 1)
	if len(rep1.findings) == 1 {
		f := &rep1.findings[0]
		testing.expect_value(t, f.oracle, Fuzz_Oracle_Kind.Async_Rejection)
		testing.expect_value(t, f.error_name, "TypeError")
	}

	// 2. Function that only throws RangeError MUST pass when allow_throws = "RangeError"!
	spec2 := fmt.aprintf("%s#onlyRangeError", target_path, allocator = alloc)
	defer delete(spec2, alloc)
	t2 := [1]string{spec2}
	rep2, ok2 := run_fuzz(Fuzz_Options{
		targets          = t2[:],
		project_root     = dir,
		time_ms          = 1000,
		runs             = 200,
		seed             = 555,
		has_seed         = true,
		timeout_ms       = 250,
		allow_throws     = "RangeError",
		has_allow_throws = true,
	}, alloc)
	defer fuzz_report_destroy(&rep2)

	testing.expect(t, ok2 && rep2.passed && len(rep2.findings) == 0, "expected RangeError must be cleanly suppressed")
}

// =============================================================================
// Live Node v22 E2E Test 5: tsconfig.paths Alias + TS enum with ZERO node_modules
// =============================================================================

@(test)
test_e2e_5_tsconfig_paths_and_ts_enum_zero_node_modules :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("e2e5", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	ts_cfg_path := _write_file_in_dir(dir, "tsconfig.json", `{
	"compilerOptions": {
		"target": "ES2022",
		"module": "ESNext",
		"moduleResolution": "Bundler",
		"paths": {
			"@lib/*": ["./src/lib/*"]
		}
	}
}`, alloc)
	defer delete(ts_cfg_path, alloc)

	status_path := _write_file_in_dir(dir, "src/lib/status.ts", `
export enum StatusCode {
	Ok = 200,
	Bad = 500,
}

export function classifyCode(n: number): StatusCode {
	return n === 1337 ? StatusCode.Bad : StatusCode.Ok;
}
`, alloc)
	defer delete(status_path, alloc)

	handler_path := _write_file_in_dir(dir, "src/handler.ts", `
import { StatusCode, classifyCode } from "@lib/status";

export function handleRequest(code: number): number {
	const st = classifyCode(code);
	if (st === StatusCode.Bad) {
		throw new Error("internal status failure");
	}
	return st;
}
`, alloc)
	defer delete(handler_path, alloc)

	spec_arg := fmt.aprintf("%s#handleRequest", handler_path, allocator = alloc)
	defer delete(spec_arg, alloc)

	targets := [1]string{spec_arg}
	rep, ok := run_fuzz(Fuzz_Options{
		targets      = targets[:],
		project_root = dir,
		time_ms      = 5000,
		runs         = 2000,
		seed         = 2026,
		has_seed     = true,
		timeout_ms   = 250,
	}, alloc)
	defer fuzz_report_destroy(&rep)

	testing.expect(t, !ok && !rep.passed, "tsconfig.paths + TS enum target must run and catch bug")
	testing.expect_value(t, len(rep.findings), 1)
	if len(rep.findings) == 1 {
		f := &rep.findings[0]
		testing.expect_value(t, f.oracle, Fuzz_Oracle_Kind.Threw_Error)
		testing.expect(t, strings.contains(f.error_message, "internal status failure"), "expected enum-triggered error")
		testing.expect_value(t, f.args_js, "(1337)")
	}
}

// =============================================================================
// Live Node v22 E2E Test 6: Mode B *.fuzz.ts Property File + Crash Persist + --repro
// =============================================================================

@(test)
test_e2e_6_mode_b_property_file_persist_and_repro :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("e2e6", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	fuzz_file_path := _write_file_in_dir(dir, "tests/clamp.fuzz.ts", `
export function fuzzIdentity(x: number): void {
	if (Number.isFinite(x) && x - x !== 0) {
		throw new Error("math broke");
	}
}

export const propClamp = {
	params: [{ kind: "int", min: -100, max: 100 }],
	run(x: number) {
		if (x > 50) {
			throw new Error("clamp invariant violated");
		}
	},
};
`, alloc)
	defer delete(fuzz_file_path, alloc)

	// 1. Auto-discover **/*.fuzz.* in project_root!
	cfg := config.default_test_fuzz_config()
	rep, ok := run_fuzz(Fuzz_Options{
		cfg          = cfg,
		has_cfg      = true,
		project_root = dir,
		time_ms      = 4000,
		runs         = 500,
		seed         = 4242,
		has_seed     = true,
		timeout_ms   = 250,
	}, alloc)
	defer fuzz_report_destroy(&rep)

	testing.expect(t, !ok && !rep.passed, "Mode B discovery must catch propClamp violation")
	testing.expect_value(t, len(rep.targets), 2)
	testing.expect_value(t, len(rep.findings), 1)
	if len(rep.findings) != 1 {
		return
	}

	crash_path, _ := strings.clone(rep.findings[0].crash_file, alloc)
	defer delete(crash_path, alloc)
	testing.expect(t, len(crash_path) > 0 && os.is_file(crash_path), "crash artifact JSON must exist")
	testing.expect_value(t, rep.findings[0].args_js, "(51)")

	// Verify .mimir/.gitignore was auto-created!
	gi_path, _ := os.join_path({dir, ".mimir", ".gitignore"}, alloc)
	defer delete(gi_path, alloc)
	testing.expect(t, os.is_file(gi_path), ".mimir/.gitignore must be auto-created")

	// 2. --repro on buggy code MUST fail fast (<500ms)!
	repro_fail, rf_ok := run_fuzz(Fuzz_Options{
		project_root = dir,
		repro_path   = crash_path,
		timeout_ms   = 250,
	}, alloc)
	defer fuzz_report_destroy(&repro_fail)
	testing.expect(t, !rf_ok && !repro_fail.passed, "--repro must reproduce bug before fix")
	testing.expect_value(t, len(repro_fail.findings), 1)

	// 3. Fix the bug in clamp.fuzz.ts and re-run --repro -> MUST exit clean!
	_ = os.write_entire_file(fuzz_file_path, `
export function fuzzIdentity(x: number): void {
	if (Number.isFinite(x) && x - x !== 0) {
		throw new Error("math broke");
	}
}

export const propClamp = {
	params: [{ kind: "int", min: -100, max: 100 }],
	run(x: number) {
		const clamped = Math.min(50, Math.max(-50, x));
		if (clamped > 50 || clamped < -50) {
			throw new Error("clamp invariant violated");
		}
	},
};
`)

	repro_pass, rp_ok := run_fuzz(Fuzz_Options{
		project_root = dir,
		repro_path   = crash_path,
		timeout_ms   = 250,
	}, alloc)
	defer fuzz_report_destroy(&repro_pass)
	testing.expect(t, rp_ok && repro_pass.passed && len(repro_pass.findings) == 0, "--repro must pass once bug is fixed")
}

// =============================================================================
// Live Node v22 E2E Test 7: V8 unhitHoles Coverage Growth, FD 1 Isolation & Corpus Persistence
// =============================================================================

@(test)
test_e2e_7_v8_coverage_unhit_holes_stdout_isolation_and_corpus_cache :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("e2e7", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	target_path := _write_file_in_dir(dir, "src/noisy_branches.ts", `
export function classify(s: string, n: number): number {
	console.log("NOISY_STDOUT_MMFZ_FAKE_FRAME", n);
	if (n < 0) {
		if (s.length > 3) {
			return -2;
		}
		return -1;
	}
	if (n > 10) {
		if (s === "ALPHA") {
			return 100;
		}
		return 10;
	}
	return 0;
}
`, alloc)
	defer delete(target_path, alloc)

	spec_arg := fmt.aprintf("%s#classify", target_path, allocator = alloc)
	defer delete(spec_arg, alloc)

	targets := [1]string{spec_arg}
	rep, ok := run_fuzz(Fuzz_Options{
		targets      = targets[:],
		project_root = dir,
		time_ms      = 2000,
		runs         = 300,
		seed         = 8080,
		has_seed     = true,
		timeout_ms   = 250,
	}, alloc)
	defer fuzz_report_destroy(&rep)

	testing.expect(t, ok && rep.passed, "noisy clean target must pass without IPC framing corruption")
	testing.expect_value(t, len(rep.targets), 1)
	if len(rep.targets) == 1 {
		testing.expect(t, rep.targets[0].edges_covered >= 3, "V8 precise coverage + unhitHoles must discover multiple branch edges")
		testing.expect(t, rep.targets[0].corpus_size >= 2, "novel coverage branches must grow corpus")

		// Verify persisted corpus .bin files exist on disk.
		tkey := target_cache_key(rep.targets[0].target_id, alloc)
		defer delete(tkey, alloc)
		cache_dir, _ := os.join_path({dir, ".mimir", "cache", "fuzz"}, alloc)
		defer delete(cache_dir, alloc)
		persisted := load_persisted_corpus(cache_dir, tkey, alloc)
		defer {
			for p in persisted {
				delete(p, alloc)
			}
			delete(persisted)
		}
		testing.expect(t, len(persisted) >= 2, "corpus seeds must be persisted atomically to .mimir/cache/fuzz/corpus/")
	}
}

// =============================================================================
// Live Node v22 E2E Test 8: stub_assets + Dynamic Mode B Descriptor Schema
// =============================================================================

@(test)
test_e2e_8_stub_assets_and_dynamic_mode_b_schema :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("e2e8", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	css_path := _write_file_in_dir(dir, "src/theme.css", ".btn { color: red; }\n", alloc)
	defer delete(css_path, alloc)

	fuzz_path := _write_file_in_dir(dir, "src/dynamic.fuzz.ts", `
import "./theme.css";

function buildParams() {
	return [{ kind: "int", min: 0, max: 20 }];
}

export const propDynamic = {
	params: buildParams(),
	run(x: number) {
		if (x === 17) {
			throw new Error("dynamic schema bug");
		}
	},
};
`, alloc)
	defer delete(fuzz_path, alloc)

	targets := [1]string{fuzz_path}
	rep, ok := run_fuzz(Fuzz_Options{
		targets         = targets[:],
		project_root    = dir,
		time_ms         = 4000,
		runs            = 500,
		seed            = 31415,
		has_seed        = true,
		timeout_ms      = 250,
		stub_assets     = true,
		has_stub_assets = true,
	}, alloc)
	defer fuzz_report_destroy(&rep)

	testing.expect(t, !ok && !rep.passed, "dynamic Mode B descriptor with stub_assets must find bug")
	testing.expect_value(t, len(rep.findings), 1)
	if len(rep.findings) == 1 {
		testing.expect_value(t, rep.findings[0].args_js, "(17)")
		testing.expect(t, strings.contains(rep.findings[0].error_message, "dynamic schema bug"), "expected dynamic error message")
	}
}

// =============================================================================
// Live Node v22 E2E Test 9: --regression Replays Persisted Crashes
// =============================================================================

@(test)
test_e2e_9_regression_mode_replays_persisted_crashes :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("e2e9", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	target_path := _write_file_in_dir(dir, "src/reg.ts", `
export function guardNonZero(n: number): number {
	if (n === 0) {
		throw new Error("division by zero");
	}
	return 100 / n;
}
`, alloc)
	defer delete(target_path, alloc)

	spec_arg := fmt.aprintf("%s#guardNonZero", target_path, allocator = alloc)
	defer delete(spec_arg, alloc)
	targets := [1]string{spec_arg}

	// 1. Discover and persist crash.
	rep1, ok1 := run_fuzz(Fuzz_Options{
		targets      = targets[:],
		project_root = dir,
		time_ms      = 3000,
		runs         = 500,
		seed         = 111,
		has_seed     = true,
		timeout_ms   = 250,
	}, alloc)
	defer fuzz_report_destroy(&rep1)
	testing.expect(t, !ok1 && len(rep1.findings) == 1, "initial fuzz must persist crash")

	// 2. --regression on buggy code must fail.
	reg1, rok1 := run_fuzz(Fuzz_Options{
		targets      = targets[:],
		project_root = dir,
		regression   = true,
		timeout_ms   = 250,
	}, alloc)
	defer fuzz_report_destroy(&reg1)
	testing.expect(t, !rok1 && !reg1.passed && len(reg1.findings) == 1, "--regression must fail before fix")

	// 3. Fix code and re-run --regression -> passes clean!
	_ = os.write_entire_file(target_path, `
export function guardNonZero(n: number): number {
	if (n === 0 || !Number.isFinite(n)) {
		return 0;
	}
	return 100 / n;
}
`)

	reg2, rok2 := run_fuzz(Fuzz_Options{
		targets      = targets[:],
		project_root = dir,
		regression   = true,
		timeout_ms   = 250,
	}, alloc)
	defer fuzz_report_destroy(&reg2)
	testing.expect(t, rok2 && reg2.passed && len(reg2.findings) == 0, "--regression must pass after fix")
}
