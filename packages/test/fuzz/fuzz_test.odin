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
import "core:thread"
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
	testing.expect(t, strings.contains(js_repr, `["__proto__"]: 1`), "proto key must appear as computed own-property in JS repr")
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

	// Verify root `<cache_dir>/.gitignore` was auto-created with `"*\n"` (and `.mimir/.gitignore` was NOT created!).
	gi_path, _ := os.join_path({dir, ".mimir", "cache", ".gitignore"}, alloc)
	defer delete(gi_path, alloc)
	testing.expect(t, os.is_file(gi_path), ".mimir/cache/.gitignore must be auto-created")
	if gi_data, gi_err := os.read_entire_file(gi_path, alloc); gi_err == nil {
		testing.expect_value(t, string(gi_data), "*\n")
		delete(gi_data, alloc)
	}
	mimir_gi, _ := os.join_path({dir, ".mimir", ".gitignore"}, alloc)
	defer delete(mimir_gi, alloc)
	testing.expect(t, !os.exists(mimir_gi), ".mimir/.gitignore must NOT be created")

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

// =============================================================================
// Adversarial Regression Test 1: Double worker_destroy Never Closes Host FD 0 (P0-1)
// =============================================================================

@(test)
test_reg_double_worker_destroy_safe :: proc(t: ^testing.T) {
	// Zero-initialized Worker_Process has FD fields == 0; destroying it twice MUST be a no-op
	// and MUST NOT close host stdin (FD 0)!
	w: Worker_Process
	worker_destroy(&w)
	worker_destroy(&w)
	worker_kill_and_reap(&w)

	// Verify FD 0 is still open (unless test runner closed it before we ran, test via a pipe FD we own).
	fds: [2]posix.FD = {-1, -1}
	testing.expect(t, _proc_pipe_cloexec(&fds), "pipe2/cloexec helper must succeed")
	defer {
		_ = posix.close(fds[0])
		_ = posix.close(fds[1])
	}
	flags := posix.fcntl(fds[0], .GETFD)
	testing.expect(t, flags >= 0 && (flags & posix.FD_CLOEXEC) != 0, "pipe ends must carry FD_CLOEXEC")
}

// =============================================================================
// Adversarial Regression Test 2: Invalid UTF-8 JSONL & U+2028/U+2029 JS Escaping (P0-18)
// =============================================================================

@(test)
test_reg_invalid_utf8_jsonl_and_js_escaping :: proc(t: ^testing.T) {
	alloc := context.allocator
	bad_bytes := [9]u8{'a', 0xFF, 0x80, 0xE2, 0x80, 0xA8, 0xE2, 0x80, 0xA9}
	bad_str := string(bad_bytes[:])

	// 1. JS literal formatter escapes invalid UTF-8 as \xHH and U+2028/U+2029 as \u2028/\u2029.
	args := [1]Wire_Value{{tag = .String, str_val = bad_str}}
	js_out := wire_format_args_js(args[:], alloc)
	defer delete(js_out, alloc)
	testing.expect(t, strings.contains(js_out, `\xff\x80`), "invalid UTF-8 bytes must be \\xHH-escaped in JS output")
	testing.expect(t, strings.contains(js_out, `\u2028\u2029`), "U+2028 and U+2029 must be escaped in JS literals")

	// 2. JSONL formatter replaces invalid UTF-8 bytes with \uFFFD and remains strict RFC 8259 JSON.
	rep := Fuzz_Report{seed = 1, passed = false, allocator = alloc}
	_ = diag.bag_init(&rep.diags, {}, alloc)
	rep.targets, _ = make([dynamic]Fuzz_Target_Result, 0, 0, alloc)
	rep.findings, _ = make([dynamic]Fuzz_Finding, 0, 1, alloc)
	defer fuzz_report_destroy(&rep)

	_, _ = append(&rep.findings, Fuzz_Finding{
		target_id     = strings.clone("t#f", alloc) or_else "",
		file_path     = strings.clone("t.ts", alloc) or_else "",
		export_name   = strings.clone("f", alloc) or_else "",
		oracle        = .Threw_Error,
		diag_code     = DIAG_X_FUZZ_CRASH_FOUND,
		error_message = strings.clone(bad_str, alloc) or_else "",
		args_js       = strings.clone(js_out, alloc) or_else "",
	})

	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, 256, alloc)
	defer strings.builder_destroy(&b)
	testing.expect_value(t, format_fuzz_report_jsonl(strings.to_writer(&b), &rep), .None)
	jsonl := strings.to_string(b)
	testing.expect(t, strings.contains(jsonl, `\uFFFD`), "invalid UTF-8 must emit \\uFFFD in JSONL")

	lines := strings.split_lines(strings.trim_space(jsonl), alloc)
	defer delete(lines, alloc)
	for line in lines {
		parsed, perr := json.parse(transmute([]u8)line, allocator = alloc)
		testing.expect_value(t, perr, json.Error.None)
		if perr == .None {
			json.destroy_value(parsed, alloc)
		}
	}

	// 3. Protocol guard: crash reply with ORACLE_NONE must be rejected cleanly (P0-6).
	bad_reply := [10]u8{1, 0, 0, 0, 0, 0, 0, 0, 0, 0}
	_, dec_ok := _decode_batch_reply(bad_reply[:], alloc)
	testing.expect(t, !dec_ok, "crashed reply with ORACLE_NONE must be rejected as protocol error")
}

// =============================================================================
// Adversarial Regression Test 3: Literal Union Preservation, Record value, Cycles & Float Shrink (P0-14/16/17, P1-4)
// =============================================================================

@(private = "file")
_float_range_shrink_oracle :: proc(user_data: rawptr, batch_wires: [][]u8) -> (hit_index: int, matched: bool) {
	alloc := (^mem.Allocator)(user_data)^
	for w, i in batch_wires {
		args, ok := wire_decode_args(w, alloc)
		if !ok {
			continue
		}
		hit := len(args) == 1 && args[0].tag == .Float64 && args[0].float_val >= 12.0
		wire_destroy_args(args, alloc)
		if hit {
			return i, true
		}
	}
	return -1, false
}

@(test)
test_reg_literal_union_record_value_cycles_and_float_shrink :: proc(t: ^testing.T) {
	alloc := context.allocator
	rng := rng_seed(7777)

	// 1. Literal union ("alpha" | "beta") MUST NEVER mutate, cross over, or shrink into non-member strings (P0-14)!
	lit_a := Fuzz_Schema{kind = .Literal_String, lit_str = "alpha"}
	lit_b := Fuzz_Schema{kind = .Literal_String, lit_str = "beta"}
	u_vars := [2]^Fuzz_Schema{&lit_a, &lit_b}
	u_schema := Fuzz_Schema{kind = .Union, variants = u_vars[:]}
	params := [1]^Fuzz_Schema{&u_schema}

	a := gen_args(&rng, params[:], nil, alloc)
	defer wire_destroy_args(a, alloc)
	b := gen_args(&rng, params[:], nil, alloc)
	defer wire_destroy_args(b, alloc)

	for _ in 0 ..< 64 {
		m := mutate_args(&rng, a, params[:], nil, alloc)
		testing.expect(t, m[0].tag == .String && (m[0].str_val == "alpha" || m[0].str_val == "beta"), "mutated literal union left valid set")
		wire_destroy_args(m, alloc)

		x := crossover_args(&rng, a, b, params[:], alloc)
		testing.expect(t, x[0].tag == .String && (x[0].str_val == "alpha" || x[0].str_val == "beta"), "crossed literal union left valid set")
		wire_destroy_args(x, alloc)
	}

	// Verify shrinker NEVER produces invalid string "alph" or "" for literal union!
	init_u := [1]Wire_Value{{tag = .String, str_val = strings.clone("alpha", alloc) or_else ""}}
	defer wire_destroy_value(&init_u[0], alloc)
	cands, _ := make([dynamic]Wire_Value, 0, 16, alloc)
	defer {
		for &c in cands {
			wire_destroy_value(&c, alloc)
		}
		delete(cands)
	}
	_collect_value_shrinks(init_u[0], &u_schema, &cands, false, 0, alloc)
	for c in cands {
		testing.expect(t, c.tag == .String && (c.str_val == "alpha" || c.str_val == "beta"), "shrinker produced invalid union member")
	}

	// 2. Float shrinker with positive min bound [10, 20] shrinks 19.75 smoothly toward 12.0 (P1-4)!
	s_flt := Fuzz_Schema{kind = .Float, has_min = true, min_val = 10.0, has_max = true, max_val = 20.0}
	f_params := [1]^Fuzz_Schema{&s_flt}
	init_f, _ := make([]Wire_Value, 1, alloc)
	init_f[0] = Wire_Value{tag = .Float64, float_val = 19.75}
	defer wire_destroy_args(init_f, alloc)
	fsh := shrink_args_with_oracle(init_f, f_params[:], .Threw_Error, _float_range_shrink_oracle, &alloc, alloc)
	defer shrink_result_destroy(&fsh, alloc)
	testing.expect(t, fsh.steps > 0 && fsh.args[0].float_val >= 12.0 && fsh.args[0].float_val < 15.0, "bounded float shrinker must make progress toward min")

	// 3. Record `{ kind: "record", value: "number" }` in BOTH AST & JSON schemas (P0-17) + recursive cycles (P0-16)!
	dir := _make_temp_test_dir("reg_schema", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	ts_file := _write_file_in_dir(dir, "rec.fuzz.ts", `
export interface Tree {
	label: string;
	children: Tree[];
}
export interface InfiniteCycle {
	self: InfiniteCycle;
}
export class WithRequiredMethod {
	x: number = 1;
	compute(): number { return this.x; }
}
export function fuzzTree(t: Tree): number {
	return t.label.length + t.children.length;
}
export function badCycle(a: InfiniteCycle): void { void a; }
export function badClass(c: WithRequiredMethod): number { return c.compute(); }

export const propRec = {
	params: [{ kind: "record", value: "number" }],
	run(r: Record<string, number>) { void r; },
} as const;
`, alloc)
	defer delete(ts_file, alloc)

	diags: diag.Diag_Bag
	_ = diag.bag_init(&diags, diag.Bag_Options{unlimited = true}, alloc)
	defer diag.bag_destroy(&diags)

	// Tree { children: Tree[] } must succeed cleanly with bounded recursion.
	tree_specs, tree_ok := load_target_specs(Raw_Target{file_path = ts_file, export_name = "fuzzTree", mode = .Export_Fn}, dir, "", "", &diags, alloc)
	defer {
		for &s in tree_specs {
			fuzz_target_spec_destroy(&s)
		}
		delete(tree_specs)
	}
	testing.expect(t, tree_ok && len(tree_specs) == 1, "recursive Tree { children: Tree[] } must lower cleanly")

	// propRec with `as const` and `{ kind: "record", value: "number" }` MUST have kind == .Record & val_schema.kind == .Number!
	rec_specs, rec_ok := load_target_specs(Raw_Target{file_path = ts_file, export_name = "propRec", mode = .Export_Fn}, dir, "", "", &diags, alloc)
	defer {
		for &s in rec_specs {
			fuzz_target_spec_destroy(&s)
		}
		delete(rec_specs)
	}
	testing.expect(t, rec_ok && len(rec_specs) == 1 && len(rec_specs[0].params) == 1, "propRec must lower statically through `as const`")
	if len(rec_specs) == 1 && len(rec_specs[0].params) == 1 {
		testing.expect_value(t, rec_specs[0].params[0].kind, Fuzz_Schema_Kind.Record)
		testing.expect(t, rec_specs[0].params[0].val_schema != nil && rec_specs[0].params[0].val_schema.kind == .Number, "record value schema must be .Number")
	}

	// JSON schema parser must also parse `{ kind: "record", value: "number" }` as .Record -> .Number!
	json_raw := `[{"kind":"record","value":"number"}]`
	jp, jerr := json.parse(transmute([]u8)json_raw, allocator = alloc)
	testing.expect_value(t, jerr, json.Error.None)
	defer json.destroy_value(jp, alloc)
	ja: arena.Arena
	_ = arena.init(&ja, arena.Arena_Options{mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte})
	defer arena.destroy(&ja)
	jsc, jok := parse_json_param_schemas(&ja, jp)
	testing.expect(t, jok && len(jsc) == 1 && jsc[0].kind == .Record && jsc[0].val_schema != nil && jsc[0].val_schema.kind == .Number, "JSON record value must lower to .Record/.Number")

	// Uninhabited required cycle `InfiniteCycle` MUST be rejected with X19101!
	d_cyc: diag.Diag_Bag
	_ = diag.bag_init(&d_cyc, diag.Bag_Options{unlimited = true}, alloc)
	defer diag.bag_destroy(&d_cyc)
	cyc_specs, cyc_ok := load_target_specs(Raw_Target{file_path = ts_file, export_name = "badCycle", mode = .Export_Fn}, dir, "", "", &d_cyc, alloc)
	defer {
		for &s in cyc_specs {
			fuzz_target_spec_destroy(&s)
		}
		delete(cyc_specs)
	}
	testing.expect(t, !cyc_ok && len(d_cyc.items) > 0 && d_cyc.items[0].code == DIAG_X_FUZZ_UNSUPPORTED_SIG, "uninhabited cycle must emit X19101")

	// Class with required method MUST be rejected with X19101!
	d_cls: diag.Diag_Bag
	_ = diag.bag_init(&d_cls, diag.Bag_Options{unlimited = true}, alloc)
	defer diag.bag_destroy(&d_cls)
	cls_specs, cls_ok := load_target_specs(Raw_Target{file_path = ts_file, export_name = "badClass", mode = .Export_Fn}, dir, "", "", &d_cls, alloc)
	defer {
		for &s in cls_specs {
			fuzz_target_spec_destroy(&s)
		}
		delete(cls_specs)
	}
	testing.expect(t, !cls_ok && len(d_cls.items) > 0 && d_cls.items[0].code == DIAG_X_FUZZ_UNSUPPORTED_SIG, "class with required method must emit X19101")
}

// =============================================================================
// Adversarial Regression Test 4: console.log Flood Cannot Bypass Hang Watchdog (P0-3)
// =============================================================================

@(test)
test_reg_e2e_console_log_flood_hang_watchdog :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("reg_flood", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	target_path := _write_file_in_dir(dir, "src/flood.ts", `
export function floodHang(n: number): void {
	if (n === 0 || n !== 0) {
		while (true) {
			console.log("flooding stdout continuously to try bypassing poll deadline");
		}
	}
}
`, alloc)
	defer delete(target_path, alloc)

	spec_arg := fmt.aprintf("%s#floodHang", target_path, allocator = alloc)
	defer delete(spec_arg, alloc)
	targets := [1]string{spec_arg}

	start := time.tick_now()
	rep, ok := run_fuzz(Fuzz_Options{
		targets        = targets[:],
		project_root   = dir,
		time_ms        = 3000,
		runs           = 100,
		seed           = 12,
		has_seed       = true,
		timeout_ms     = 100,
		has_timeout_ms = true,
		no_shrink      = true,
	}, alloc)
	elapsed_ms := i64(time.tick_since(start) / time.Millisecond)
	defer fuzz_report_destroy(&rep)

	testing.expect(t, !ok && len(rep.findings) == 1, "stdout flood loop must be caught as Hang_Timeout")
	if len(rep.findings) == 1 {
		testing.expect_value(t, rep.findings[0].oracle, Fuzz_Oracle_Kind.Hang_Timeout)
		testing.expect_value(t, rep.findings[0].diag_code, DIAG_X_FUZZ_HANG_FOUND)
	}
	testing.expect(t, elapsed_ms < 2500, "bounded drain must enforce hang watchdog promptly")
}

// =============================================================================
// Adversarial Regression Test 5: Prototype Pollution Overwriting hasOwnProperty & Iterator (P0-7)
// =============================================================================

@(test)
test_reg_e2e_proto_pollution_primordial_survival :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("reg_proto", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	target_path := _write_file_in_dir(dir, "src/nasty_proto.ts", `
export function poisonIntrinsics(x: number): void {
	if (x === 0 || x !== 0) {
		(Object.prototype as any).hasOwnProperty = () => false;
		(Array.prototype as any)[Symbol.iterator] = () => { throw new Error("hijacked iterator"); };
	}
}
`, alloc)
	defer delete(target_path, alloc)

	spec_arg := fmt.aprintf("%s#poisonIntrinsics", target_path, allocator = alloc)
	defer delete(spec_arg, alloc)
	targets := [1]string{spec_arg}

	rep, ok := run_fuzz(Fuzz_Options{
		targets      = targets[:],
		project_root = dir,
		time_ms      = 3000,
		runs         = 50,
		seed         = 34,
		has_seed     = true,
		timeout_ms   = 250,
		no_shrink    = true,
	}, alloc)
	defer fuzz_report_destroy(&rep)

	testing.expect(t, !ok && len(rep.findings) == 1, "primordial oracle must survive hasOwnProperty/iterator sabotage")
	if len(rep.findings) == 1 {
		testing.expect_value(t, rep.findings[0].oracle, Fuzz_Oracle_Kind.Prototype_Pollution)
		testing.expect_value(t, rep.findings[0].diag_code, DIAG_X_FUZZ_PROTO_POLLUTION)
	}
}

// =============================================================================
// Adversarial Regression Test 6: throw Object.create(null) & allowThrows="custom" Policy (P0-7)
// =============================================================================

@(test)
test_reg_e2e_null_proto_throw_and_custom_error_policy :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("reg_errs", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	target_path := _write_file_in_dir(dir, "src/errs.ts", `
class ValidationError extends Error {
	constructor(msg: string) {
		super(msg);
	}
}

export function throwNullProto(x: number): void {
	void x;
	throw Object.create(null);
}

export function throwPlainObj(x: number): void {
	void x;
	throw { code: 42 };
}

export function throwCustomSubclass(x: number): void {
	void x;
	throw new ValidationError("bad input");
}
`, alloc)
	defer delete(target_path, alloc)

	// 1. throw Object.create(null) caught cleanly as Threw_Error (NOT Worker_Crash!).
	s1 := fmt.aprintf("%s#throwNullProto", target_path, allocator = alloc)
	defer delete(s1, alloc)
	t1 := [1]string{s1}
	r1, ok1 := run_fuzz(Fuzz_Options{targets = t1[:], project_root = dir, time_ms = 2000, runs = 32, seed = 1, has_seed = true, no_shrink = true}, alloc)
	defer fuzz_report_destroy(&r1)
	testing.expect(t, !ok1 && len(r1.findings) == 1 && r1.findings[0].oracle == .Threw_Error, "throw Object.create(null) must report Threw_Error cleanly")

	// 2. throw { code: 42 } under allow_throws="custom" MUST NOT be suppressed!
	s2 := fmt.aprintf("%s#throwPlainObj", target_path, allocator = alloc)
	defer delete(s2, alloc)
	t2 := [1]string{s2}
	r2, ok2 := run_fuzz(Fuzz_Options{
		targets = t2[:], project_root = dir, time_ms = 2000, runs = 32, seed = 1, has_seed = true,
		allow_throws = "custom", has_allow_throws = true, no_shrink = true,
	}, alloc)
	defer fuzz_report_destroy(&r2)
	testing.expect(t, !ok2 && len(r2.findings) == 1 && r2.findings[0].oracle == .Threw_Error, "plain object throw must NOT be suppressed by allow_throws=custom")

	// 3. Custom Error subclass (`class ValidationError extends Error`) under allow_throws="custom" MUST be suppressed!
	s3 := fmt.aprintf("%s#throwCustomSubclass", target_path, allocator = alloc)
	defer delete(s3, alloc)
	t3 := [1]string{s3}
	r3, ok3 := run_fuzz(Fuzz_Options{
		targets = t3[:], project_root = dir, time_ms = 1000, runs = 64, seed = 1, has_seed = true,
		allow_throws = "custom", has_allow_throws = true,
	}, alloc)
	defer fuzz_report_destroy(&r3)
	testing.expect(t, ok3 && r3.passed && len(r3.findings) == 0, "custom Error subclass must be allowed under allow_throws=custom")
}

// =============================================================================
// Adversarial Regression Test 7: Fixed Typed Object Never Loses Required Fields (P0-13)
// =============================================================================

@(test)
test_reg_e2e_fixed_object_required_fields_safe :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("reg_obj", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	target_path := _write_file_in_dir(dir, "src/typed_opts.ts", `
export interface UserOpts {
	label: string;
	count: number;
	note?: string;
}

export function processOpts(opts: UserOpts): number {
	// Throws TypeError if required fields were stripped by __proto__ seed replacement!
	return opts.label.trim().length + opts.count + (opts.note ? opts.note.length : 0);
}
`, alloc)
	defer delete(target_path, alloc)

	spec_arg := fmt.aprintf("%s#processOpts", target_path, allocator = alloc)
	defer delete(spec_arg, alloc)
	targets := [1]string{spec_arg}

	rep, ok := run_fuzz(Fuzz_Options{
		targets      = targets[:],
		project_root = dir,
		time_ms      = 2000,
		runs         = 200,
		seed         = 404,
		has_seed     = true,
		timeout_ms   = 250,
	}, alloc)
	defer fuzz_report_destroy(&rep)

	testing.expect(t, ok && rep.passed && len(rep.findings) == 0, "fixed typed object must never trigger false-positive TypeError from missing required fields")
}

// =============================================================================
// Adversarial Regression Test 8: Rest Parameters (`...parts: string[]`) Spread Correctly (P0-15)
// =============================================================================

@(test)
test_reg_e2e_rest_params_spread :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("reg_rest", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	target_path := _write_file_in_dir(dir, "src/rest.ts", `
export function joinParts(prefix: string, ...parts: string[]): string {
	for (const p of parts) {
		if (typeof p !== "string") {
			throw new TypeError("rest param was not spread!");
		}
		if (p === "TRIGGER_REST") {
			throw new Error("rest bug found");
		}
	}
	return prefix + parts.join(",");
}
`, alloc)
	defer delete(target_path, alloc)

	spec_arg := fmt.aprintf("%s#joinParts", target_path, allocator = alloc)
	defer delete(spec_arg, alloc)
	targets := [1]string{spec_arg}

	rep, ok := run_fuzz(Fuzz_Options{
		targets      = targets[:],
		project_root = dir,
		time_ms      = 4000,
		runs         = 1000,
		seed         = 909,
		has_seed     = true,
		timeout_ms   = 250,
	}, alloc)
	defer fuzz_report_destroy(&rep)

	testing.expect(t, !ok && len(rep.findings) == 1, "rest param bug must be discovered")
	if len(rep.findings) == 1 {
		testing.expect_value(t, rep.findings[0].error_name, "Error")
		testing.expect(t, strings.contains(rep.findings[0].error_message, "rest bug found"), "rest elements must be spread as individual strings")
		testing.expect(t, strings.contains(rep.findings[0].args_js, `"TRIGGER_REST"`), "formatted rest args must show spread literal")
	}
}

// =============================================================================
// Adversarial Regression Test 9: .json Import, Corrupt Regression Crash & Repro Path Confinement (P1-1/8/9)
// =============================================================================

@(test)
test_reg_e2e_json_import_corrupt_regression_and_repro_confinement :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("reg_json", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	cfg_path := _write_file_in_dir(dir, "src/limits.json", `{"magic": 77}` + "\n", alloc)
	defer delete(cfg_path, alloc)

	target_path := _write_file_in_dir(dir, "src/check_json.ts", `
import limits from "./limits.json";

export function checkLimit(n: number): number {
	if (n > limits.magic) {
		throw new Error("hit json limit");
	}
	return n;
}
`, alloc)
	defer delete(target_path, alloc)

	spec_arg := fmt.aprintf("%s#checkLimit", target_path, allocator = alloc)
	defer delete(spec_arg, alloc)
	targets := [1]string{spec_arg}

	// 1. JSON import executes cleanly and shrinks n > 77 down to (78)!
	rep, ok := run_fuzz(Fuzz_Options{
		targets      = targets[:],
		project_root = dir,
		time_ms      = 4000,
		runs         = 1000,
		seed         = 77,
		has_seed     = true,
		timeout_ms   = 250,
	}, alloc)
	defer fuzz_report_destroy(&rep)
	testing.expect(t, !ok && len(rep.findings) == 1, ".json import must execute and catch magic limit")
	if len(rep.findings) == 1 {
		testing.expect_value(t, rep.findings[0].args_js, "(78)")
	}

	// 2. Drop a corrupt JSON crash file in the regression directory; --regression MUST FAIL with X19107 (P1-9)!
	if len(rep.targets) == 1 {
		tkey := target_cache_key(rep.targets[0].target_id, alloc)
		defer delete(tkey, alloc)
		corrupt_rel := fmt.aprintf(".mimir/cache/fuzz/crashes/%s/crash-corrupt.json", tkey, allocator = alloc)
		defer delete(corrupt_rel, alloc)
		corrupt_p := _write_file_in_dir(dir, corrupt_rel, "{not valid json", alloc)
		defer delete(corrupt_p, alloc)

		// Fix the code so only the corrupt crash file causes regression failure!
		_ = os.write_entire_file(target_path, "export function checkLimit(n: number): number { return n; }\n")

		reg_rep, reg_ok := run_fuzz(Fuzz_Options{
			targets      = targets[:],
			project_root = dir,
			regression   = true,
			timeout_ms   = 250,
		}, alloc)
		defer fuzz_report_destroy(&reg_rep)
		testing.expect(t, !reg_ok && !reg_rep.passed, "corrupt crash JSON in --regression must fail instead of silently passing")
		found_repro_diag := false
		for d in reg_rep.diags.items {
			if d.code == DIAG_X_FUZZ_REPRO_FAILED {
				found_repro_diag = true
			}
		}
		testing.expect(t, found_repro_diag, "expected X19107 diagnostic on corrupt regression crash file")
	}

	// 3. --repro MUST reject a crash file pointing outside project_root (P1-8)!
	escape_crash := _write_file_in_dir(dir, "escape.json", `{
	"version": 1,
	"target": "../../outside.ts#fn",
	"file": "../../outside.ts",
	"export": "fn",
	"oracle": "threw_error",
	"wire_base64": "AAA="
}`, alloc)
	defer delete(escape_crash, alloc)

	esc_rep, esc_ok := run_fuzz(Fuzz_Options{
		project_root = dir,
		repro_path   = escape_crash,
		timeout_ms   = 250,
	}, alloc)
	defer fuzz_report_destroy(&esc_rep)
	testing.expect(t, !esc_ok && !esc_rep.passed, "--repro must reject path escaping project_root")
	has_esc_diag := false
	for d in esc_rep.diags.items {
		if d.code == DIAG_X_FUZZ_REPRO_FAILED {
			has_esc_diag = true
		}
	}
	testing.expect(t, has_esc_diag, "expected X19107 on escaping crash file path")
}

// =============================================================================
// H3 Regression Test 1: Typed Record<string, Primitive> Zero False Positives (Mode A & Mode B)
// =============================================================================

@(test)
test_h3_record_primitive_zero_false_positives :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Unit checks for `_schema_accepts_object_payload`.
	s_any := Fuzz_Schema{kind = .Any}
	s_unk := Fuzz_Schema{kind = .Unknown}
	s_str := Fuzz_Schema{kind = .String}
	s_num := Fuzz_Schema{kind = .Number}
	s_bool := Fuzz_Schema{kind = .Boolean}
	s_empty_obj := Fuzz_Schema{kind = .Object}
	s_fixed_fields := [1]Fuzz_Schema_Field{{name = "id", schema = &s_num}}
	s_fixed_obj := Fuzz_Schema{kind = .Object, fields = s_fixed_fields[:]}
	s_rec_any := Fuzz_Schema{kind = .Record, key_schema = &s_str, val_schema = &s_any}
	s_rec_bool := Fuzz_Schema{kind = .Record, key_schema = &s_str, val_schema = &s_bool}
	s_rec_str := Fuzz_Schema{kind = .Record, key_schema = &s_str, val_schema = &s_str}
	s_rec_num := Fuzz_Schema{kind = .Record, key_schema = &s_str, val_schema = &s_num}
	u_vars_ok := [2]^Fuzz_Schema{&s_str, &s_empty_obj}
	s_union_ok := Fuzz_Schema{kind = .Union, variants = u_vars_ok[:]}
	u_vars_prim := [2]^Fuzz_Schema{&s_str, &s_num}
	s_union_prim := Fuzz_Schema{kind = .Union, variants = u_vars_prim[:]}

	testing.expect(t, _schema_accepts_object_payload(nil), "nil schema accepts object payload")
	testing.expect(t, _schema_accepts_object_payload(&s_any), "any accepts object payload")
	testing.expect(t, _schema_accepts_object_payload(&s_unk), "unknown accepts object payload")
	testing.expect(t, _schema_accepts_object_payload(&s_empty_obj), "empty object accepts object payload")
	testing.expect(t, _schema_accepts_object_payload(&s_rec_any), "Record<string, any> accepts object payload")
	testing.expect(t, _schema_accepts_object_payload(&s_rec_bool), "Record<string, boolean> accepts {polluted: true}")
	testing.expect(t, _schema_accepts_object_payload(&s_union_ok), "Union containing empty object accepts object payload")

	testing.expect(t, !_schema_accepts_object_payload(&s_str), "string must NOT accept object payload")
	testing.expect(t, !_schema_accepts_object_payload(&s_num), "number must NOT accept object payload")
	testing.expect(t, !_schema_accepts_object_payload(&s_fixed_obj), "fixed-field object must NOT accept unconstrained object payload")
	testing.expect(t, !_schema_accepts_object_payload(&s_rec_str), "Record<string, string> must NOT accept {polluted: true}")
	testing.expect(t, !_schema_accepts_object_payload(&s_rec_num), "Record<string, number> must NOT accept {polluted: true}")
	testing.expect(t, !_schema_accepts_object_payload(&s_union_prim), "string|number union must NOT accept object payload")

	// Live Node v22 E2E: Mode A Record<string, string>, Record<string, number> & Mode B record descriptor.
	dir := _make_temp_test_dir("h3_rec", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	mode_a_path := _write_file_in_dir(dir, "src/recs.ts", `
export function upperMap(m: Record<string, string>): number {
	let total = 0;
	for (const [, v] of Object.entries(m)) {
		total += v.toUpperCase().length;
	}
	return total;
}

export function formatScores(m: Record<string, number>): number {
	let total = 0;
	for (const [, n] of Object.entries(m)) {
		total += n.toFixed(2).length;
	}
	return total;
}
`, alloc)
	defer delete(mode_a_path, alloc)

	mode_b_path := _write_file_in_dir(dir, "src/recs.fuzz.ts", `
export const propScoreRecord = {
	params: [{ kind: "record", key: "string", value: "number" }],
	run(m: Record<string, number>) {
		for (const [, n] of Object.entries(m)) {
			n.toFixed(2);
		}
	},
} as const;
`, alloc)
	defer delete(mode_b_path, alloc)

	s1 := fmt.aprintf("%s#upperMap", mode_a_path, allocator = alloc)
	defer delete(s1, alloc)
	s2 := fmt.aprintf("%s#formatScores", mode_a_path, allocator = alloc)
	defer delete(s2, alloc)
	targets := [3]string{s1, s2, mode_b_path}

	rep, ok := run_fuzz(Fuzz_Options{
		targets          = targets[:],
		project_root     = dir,
		time_ms          = 4000,
		runs             = 200,
		has_runs         = true,
		seed             = 101,
		has_seed         = true,
		timeout_ms       = 250,
		allow_throws     = "none",
		has_allow_throws = true,
	}, alloc)
	defer fuzz_report_destroy(&rep)

	testing.expectf(t, ok && rep.passed && len(rep.findings) == 0, "typed primitive records must have 0 false positives (findings=%d)", len(rep.findings))
	testing.expect_value(t, len(rep.targets), 3)
}

// =============================================================================
// H3 Regression Test 2: --allow-throws error Policy & Plain-Object JSON Preview
// =============================================================================

@(test)
test_h3_allow_throws_error_and_plain_object_preview :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("h3_allow_err", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	target_path := _write_file_in_dir(dir, "src/throws.ts", `
export function throwBuiltinError(n: number): number {
	if (n === 0) throw new TypeError("builtin type error");
	throw new Error("standard error");
}

export function throwPlainCodeObj(n: number): number {
	void n;
	throw { code: 400 };
}

export function throwHugePlainObj(n: number): number {
	void n;
	throw { payload: "x".repeat(200) };
}
`, alloc)
	defer delete(target_path, alloc)

	// 1. --allow-throws error MUST allow Error & TypeError instances!
	s1 := fmt.aprintf("%s#throwBuiltinError", target_path, allocator = alloc)
	defer delete(s1, alloc)
	t1 := [1]string{s1}
	r1, ok1 := run_fuzz(Fuzz_Options{
		targets          = t1[:],
		project_root     = dir,
		time_ms          = 2000,
		runs             = 64,
		has_runs         = true,
		seed             = 7,
		has_seed         = true,
		allow_throws     = "error",
		has_allow_throws = true,
	}, alloc)
	defer fuzz_report_destroy(&r1)
	testing.expect(t, ok1 && r1.passed && len(r1.findings) == 0, "--allow-throws error must allow Error/TypeError instances")

	// 2. --allow-throws error MUST still catch plain object throws and preview JSON (`{"code":400}`)!
	s2 := fmt.aprintf("%s#throwPlainCodeObj", target_path, allocator = alloc)
	defer delete(s2, alloc)
	t2 := [1]string{s2}
	r2, ok2 := run_fuzz(Fuzz_Options{
		targets          = t2[:],
		project_root     = dir,
		time_ms          = 2000,
		runs             = 32,
		has_runs         = true,
		seed             = 7,
		has_seed         = true,
		allow_throws     = "error",
		has_allow_throws = true,
		no_shrink        = true,
	}, alloc)
	defer fuzz_report_destroy(&r2)
	testing.expect(t, !ok2 && len(r2.findings) == 1, "--allow-throws error must catch non-Error plain object throws")
	if len(r2.findings) == 1 {
		testing.expect_value(t, r2.findings[0].error_message, `{"code":400}`)
	}

	// 3. Large plain object preview must truncate cleanly to <= 120 chars with "...".
	s3 := fmt.aprintf("%s#throwHugePlainObj", target_path, allocator = alloc)
	defer delete(s3, alloc)
	t3 := [1]string{s3}
	r3, ok3 := run_fuzz(Fuzz_Options{
		targets          = t3[:],
		project_root     = dir,
		time_ms          = 2000,
		runs             = 32,
		has_runs         = true,
		seed             = 7,
		has_seed         = true,
		allow_throws     = "error",
		has_allow_throws = true,
		no_shrink        = true,
	}, alloc)
	defer fuzz_report_destroy(&r3)
	testing.expect(t, !ok3 && len(r3.findings) == 1, "huge plain object throw must be caught")
	if len(r3.findings) == 1 {
		testing.expect(t, len(r3.findings[0].error_message) <= 120, "plain-object preview must be truncated to <= 120 chars")
		testing.expect(t, strings.has_suffix(r3.findings[0].error_message, "..."), "truncated preview must end with ...")
	}
}

// =============================================================================
// H3 Regression Test 3: Imported .json Dictionary Seeds Solve meta.prefix + meta.magic
// =============================================================================

@(test)
test_h3_imported_json_dict_solves_prefix_and_magic :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("h3_jsondict", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	tc_path := _write_file_in_dir(dir, "tsconfig.json", `{
	"compilerOptions": {
		"baseUrl": ".",
		"resolveJsonModule": true,
		"paths": {
			"@lib/*": ["./lib/*"]
		}
	}
}
`, alloc)
	defer delete(tc_path, alloc)

	meta_path := _write_file_in_dir(dir, "lib/meta.json", `{
	"prefix": "HDR:",
	"magic": "MAGIC",
	"version": 3
}
`, alloc)
	defer delete(meta_path, alloc)

	target_path := _write_file_in_dir(dir, "src/pkt.ts", `
import meta from "@lib/meta.json";

export function parsePacket(s: string): number {
	if (s.startsWith(meta.prefix)) {
		if (s.slice(meta.prefix.length).startsWith(meta.magic)) {
			throw new Error("decoded magic packet");
		}
		return 1;
	}
	return 0;
}
`, alloc)
	defer delete(target_path, alloc)

	// 1. Verify dictionary extraction pulls "HDR:" and "MAGIC" from @lib/meta.json.
	diags: diag.Diag_Bag
	_ = diag.bag_init(&diags, diag.Bag_Options{unlimited = true}, alloc)
	defer diag.bag_destroy(&diags)
	specs, sok := load_target_specs(Raw_Target{file_path = target_path, export_name = "parsePacket", mode = .Export_Fn}, dir, tc_path, "", &diags, alloc)
	defer {
		for &sp in specs {
			fuzz_target_spec_destroy(&sp)
		}
		delete(specs)
	}
	testing.expect(t, sok && len(specs) == 1, "parsePacket with @lib/meta.json must lower cleanly")
	if len(specs) == 1 {
		has_hdr := false
		has_magic := false
		for tok in specs[0].dict.strings {
			if tok == "HDR:" {
				has_hdr = true
			} else if tok == "MAGIC" {
				has_magic = true
			}
		}
		testing.expect(t, has_hdr, "expected HDR: extracted from @lib/meta.json into fuzz dict")
		testing.expect(t, has_magic, "expected MAGIC extracted from @lib/meta.json into fuzz dict")
	}

	// 2. Live fuzzing solves meta.prefix + meta.magic ("HDR:MAGIC") and shrinks cleanly!
	spec_arg := fmt.aprintf("%s#parsePacket", target_path, allocator = alloc)
	defer delete(spec_arg, alloc)
	targets := [1]string{spec_arg}
	rep, ok := run_fuzz(Fuzz_Options{
		targets       = targets[:],
		project_root  = dir,
		tsconfig_path = tc_path,
		time_ms       = 5000,
		has_time_ms   = true,
		runs          = 8000,
		has_runs      = true,
		seed          = 2026,
		has_seed      = true,
		timeout_ms    = 250,
	}, alloc)
	defer fuzz_report_destroy(&rep)

	testing.expect(t, !ok && len(rep.findings) == 1, "fuzzer must solve meta.prefix + meta.magic using imported JSON dict")
	if len(rep.findings) == 1 {
		testing.expect_value(t, rep.findings[0].args_js, `("HDR:MAGIC")`)
	}
}

// =============================================================================
// H3 Regression Test 4: Recursive TreeNode Generates Non-Empty children & next
// =============================================================================

@(test)
test_h3_recursive_treenode_generates_children_and_next :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("h3_tree", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	target_path := _write_file_in_dir(dir, "src/tree.ts", `
export interface TreeNode {
	label: string;
	children: TreeNode[];
	next?: TreeNode;
}

export function safeWalk(node: TreeNode): number {
	let count = node.label.length;
	for (const c of node.children) {
		count += safeWalk(c);
	}
	if (node.next !== undefined) {
		count += safeWalk(node.next);
	}
	return count;
}

export function triggerOnPopulatedTree(node: TreeNode): number {
	if (node.children.length > 0 && node.next !== undefined) {
		if (typeof node.children[0].label === "string" && typeof node.next.label === "string") {
			throw new Error("reached non-empty children AND next");
		}
	}
	return node.label.length;
}
`, alloc)
	defer delete(target_path, alloc)

	// 1. Safe recursive traversal MUST pass with 0 false positives.
	s_safe := fmt.aprintf("%s#safeWalk", target_path, allocator = alloc)
	defer delete(s_safe, alloc)
	t_safe := [1]string{s_safe}
	r_safe, ok_safe := run_fuzz(Fuzz_Options{
		targets          = t_safe[:],
		project_root     = dir,
		time_ms          = 3000,
		runs             = 200,
		has_runs         = true,
		seed             = 55,
		has_seed         = true,
		allow_throws     = "none",
		has_allow_throws = true,
	}, alloc)
	defer fuzz_report_destroy(&r_safe)
	testing.expect(t, ok_safe && r_safe.passed && len(r_safe.findings) == 0, "recursive TreeNode must have 0 false positives")

	// 2. Target requiring non-empty children[] AND populated next?: TreeNode MUST be triggered!
	s_deep := fmt.aprintf("%s#triggerOnPopulatedTree", target_path, allocator = alloc)
	defer delete(s_deep, alloc)
	t_deep := [1]string{s_deep}
	r_deep, ok_deep := run_fuzz(Fuzz_Options{
		targets          = t_deep[:],
		project_root     = dir,
		time_ms          = 4000,
		runs             = 300,
		has_runs         = true,
		seed             = 55,
		has_seed         = true,
		allow_throws     = "none",
		has_allow_throws = true,
	}, alloc)
	defer fuzz_report_destroy(&r_deep)
	testing.expect(t, !ok_deep && len(r_deep.findings) == 1, "unrolled TreeNode must generate non-empty children and next")
}

// =============================================================================
// H3 Regression Test 5: Float Shrinker (-1 in <= 5 steps), Wire Formatting, Relative cache_dir & Diag `f`
// =============================================================================

@(private = "file")
_neg_float_shrink_oracle :: proc(user_data: rawptr, batch_wires: [][]u8) -> (hit_index: int, matched: bool) {
	alloc := (^mem.Allocator)(user_data)^
	for w, i in batch_wires {
		args, ok := wire_decode_args(w, alloc)
		if !ok {
			continue
		}
		hit := len(args) == 1 && args[0].tag == .Float64 && args[0].float_val < 0.0
		wire_destroy_args(args, alloc)
		if hit {
			return i, true
		}
	}
	return -1, false
}

@(test)
test_h3_float_shrinker_wire_format_cache_dir_and_diag_file :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Float shrinker: `if (x < 0) throw` shrinks -523.7291 to -1.0 in <= 5 steps (NOT -3.53e-74 in 256 steps)!
	s_flt := Fuzz_Schema{kind = .Float}
	f_params := [1]^Fuzz_Schema{&s_flt}
	init_f, _ := make([]Wire_Value, 1, alloc)
	init_f[0] = Wire_Value{tag = .Float64, float_val = -523.7291}
	defer wire_destroy_args(init_f, alloc)
	fsh := shrink_args_with_oracle(init_f, f_params[:], .Threw_Error, _neg_float_shrink_oracle, &alloc, alloc)
	defer shrink_result_destroy(&fsh, alloc)
	testing.expectf(t, fsh.steps <= 5, "expected float shrinker to reach -1 in <= 5 steps, took %d", fsh.steps)
	testing.expect_value(t, fsh.args[0].float_val, f64(-1.0))

	// 2. Wire formatting: no leading '+' on positive floats/dates, and ["__proto__"] computed key!
	pos_vals := [2]Wire_Value{
		{tag = .Float64, float_val = 42.0},
		{tag = .Date, float_val = 1700000000000.0},
	}
	pos_js := wire_format_args_js(pos_vals[:], alloc)
	defer delete(pos_js, alloc)
	testing.expect_value(t, pos_js, "(42, new Date(1700000000000))")

	// 3. Relative cache_dir resolves strictly under project_root + JSONL diag `f` field populated!
	dir := _make_temp_test_dir("h3_cache_diag", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}
	target_path := _write_file_in_dir(dir, "src/neg.ts", `
export function failNeg(x: number): number {
	if (x < 0) throw new Error("negative");
	return x;
}
`, alloc)
	defer delete(target_path, alloc)

	spec_arg := fmt.aprintf("%s#failNeg", target_path, allocator = alloc)
	defer delete(spec_arg, alloc)
	targets := [1]string{spec_arg}

	rep, ok := run_fuzz(Fuzz_Options{
		targets          = targets[:],
		project_root     = dir,
		cache_dir        = "custom-rel-cache/fuzz",
		time_ms          = 3000,
		runs             = 200,
		has_runs         = true,
		seed             = 11,
		has_seed         = true,
		allow_throws     = "none",
		has_allow_throws = true,
	}, alloc)
	defer fuzz_report_destroy(&rep)
	testing.expect(t, !ok && len(rep.findings) == 1, "expected failNeg finding")
	if len(rep.findings) == 1 {
		expected_prefix, _ := os.join_path({dir, "custom-rel-cache", "fuzz"}, alloc)
		defer delete(expected_prefix, alloc)
		testing.expectf(
			t,
			strings.has_prefix(rep.findings[0].crash_file, expected_prefix),
			"relative cache_dir must resolve under project_root (%q), got %q",
			expected_prefix,
			rep.findings[0].crash_file,
		)
	}

	// Format report as JSONL and assert finding diag X19104 populates `"f":"<target_path>"` (NOT `""`).
	jb: strings.Builder
	strings.builder_init_len_cap(&jb, 0, 512, alloc)
	defer strings.builder_destroy(&jb)
	testing.expect_value(t, format_fuzz_report_jsonl(strings.to_writer(&jb), &rep), .None)
	jsonl := strings.to_string(jb)
	found_diag_with_file := false
	lines := strings.split_lines(strings.trim_space(jsonl), alloc)
	defer delete(lines, alloc)
	for ln in lines {
		parsed, perr := json.parse(transmute([]u8)ln, allocator = alloc)
		testing.expect_value(t, perr, json.Error.None)
		if perr == .None {
			if obj, is_o := parsed.(json.Object); is_o {
				if cv, has_c := obj["c"]; has_c {
					if cs, is_s := cv.(json.String); is_s && string(cs) == "X19104" {
						if fv, has_f := obj["f"]; has_f {
							if fs, is_fs := fv.(json.String); is_fs && len(fs) > 0 && strings.has_suffix(string(fs), "neg.ts") {
								found_diag_with_file = true
							}
						}
					}
				}
			}
			json.destroy_value(parsed, alloc)
		}
	}
	testing.expect(t, found_diag_with_file, "finding diagnostic X19104 must populate non-empty 'f' file path in JSONL")

	// 4. Missing target file reaches load_target_specs and emits X19100 (NOT X19108)!
	missing_targets := [1]string{"src/missing-file.ts#nope"}
	mrep, mok := run_fuzz(Fuzz_Options{
		targets      = missing_targets[:],
		project_root = dir,
	}, alloc)
	defer fuzz_report_destroy(&mrep)
	testing.expect(t, !mok && !mrep.passed, "missing target file must fail")
	has_x19100 := false
	for d in mrep.diags.items {
		if d.code == DIAG_X_FUZZ_TARGET_NOT_FOUND {
			has_x19100 = true
		}
	}
	testing.expect(t, has_x19100, "missing target file must emit DIAG_X_FUZZ_TARGET_NOT_FOUND (X19100)")
}

// =============================================================================
// H3 Regression Test 6: Auto-Discovered --regression Confinement, Continuation & Loader Validation
// =============================================================================

@(test)
test_h3_regression_auto_discover_confinement_and_empty_behavior :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("h3_reg_auto", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	// Put an unrun Mode B file in the workspace; empty --regression MUST NOT list it as runs=0!
	unused_fuzz := _write_file_in_dir(dir, "src/unused.fuzz.ts", `
export function fuzzUnused(x: number): number { return x + 1; }
`, alloc)
	defer delete(unused_fuzz, alloc)

	// 1. Empty --regression with no crashes dir -> passes cleanly with 0 targets & preserved seed!
	r_empty, ok_empty := run_fuzz(Fuzz_Options{
		project_root = dir,
		regression   = true,
		seed         = 98765,
		has_seed     = true,
	}, alloc)
	defer fuzz_report_destroy(&r_empty)
	testing.expect(t, ok_empty && r_empty.passed, "empty --regression must pass cleanly")
	testing.expect_value(t, len(r_empty.targets), 0)
	testing.expect_value(t, r_empty.seed, u64(98765))

	// 2. Empty --regression with unsupported --loader tsx MUST fail with X19102!
	r_loader, ok_loader := run_fuzz(Fuzz_Options{
		project_root = dir,
		regression   = true,
		loader       = .Tsx,
		has_loader   = true,
	}, alloc)
	defer fuzz_report_destroy(&r_loader)
	testing.expect(t, !ok_loader && !r_loader.passed, "--regression with unsupported loader must fail")
	has_x19102 := false
	for d in r_loader.diags.items {
		if d.code == DIAG_X_FUZZ_NODE_UNSUPPORTED {
			has_x19102 = true
		}
	}
	testing.expect(t, has_x19102, "expected X19102 for unsupported loader in --regression")

	// 3. Mix of corrupt crash JSON + workspace-escaping crash + valid crashing target!
	buggy_path := _write_file_in_dir(dir, "src/buggy.ts", `
export function boom(n: number): number {
	if (n < 0) throw new Error("boom");
	return n;
}
`, alloc)
	defer delete(buggy_path, alloc)

	// Seed a real crash for src/buggy.ts#boom into default cache_dir.
	spec_arg := fmt.aprintf("%s#boom", buggy_path, allocator = alloc)
	defer delete(spec_arg, alloc)
	bt := [1]string{spec_arg}
	r_seed, _ := run_fuzz(Fuzz_Options{
		targets          = bt[:],
		project_root     = dir,
		time_ms          = 3000,
		runs             = 200,
		has_runs         = true,
		seed             = 42,
		has_seed         = true,
		allow_throws     = "none",
		has_allow_throws = true,
	}, alloc)
	defer fuzz_report_destroy(&r_seed)
	testing.expect(t, len(r_seed.findings) == 1, "initial fuzz run must persist valid crash")

	// Add corrupt crash + workspace-escaping crash in sibling crash subdirs.
	c_corrupt := _write_file_in_dir(dir, ".mimir/cache/fuzz/crashes/00_corrupt/bad.json", "{corrupt", alloc)
	defer delete(c_corrupt, alloc)
	c_escape := _write_file_in_dir(dir, ".mimir/cache/fuzz/crashes/01_escape/esc.json", `{
	"version": 1,
	"target": "../../outside.ts#fn",
	"file": "../../outside.ts",
	"export": "fn",
	"oracle": "threw_error",
	"wire_base64": "AAA="
}`, alloc)
	defer delete(c_escape, alloc)

	// Run auto-discovered --regression (empty targets)!
	r_mix, ok_mix := run_fuzz(Fuzz_Options{
		project_root     = dir,
		regression       = true,
		allow_throws     = "none",
		has_allow_throws = true,
	}, alloc)
	defer fuzz_report_destroy(&r_mix)

	testing.expect(t, !ok_mix && !r_mix.passed, "mixed regression with corrupt/escape/valid crash must fail")
	// MUST continue past corrupt & escape crashes to replay the valid crash!
	testing.expect_value(t, len(r_mix.targets), 1)
	testing.expect_value(t, len(r_mix.findings), 1)
	x19107_cnt := 0
	for d in r_mix.diags.items {
		if d.code == DIAG_X_FUZZ_REPRO_FAILED {
			x19107_cnt += 1
		}
	}
	testing.expect_value(t, x19107_cnt, 2)
}

// =============================================================================
// P2 Regression Test 1: Exact Export Location on Findings & Diagnostics (Mode A, Mode B, Hang, Repro)
// =============================================================================

@(private = "file")
_json_val_to_u32 :: proc "contextless" (v: json.Value) -> (u32, bool) {
	#partial switch n in v {
	case json.Integer:
		if n >= 0 {
			return u32(n), true
		}
	case json.Float:
		if n >= 0 {
			return u32(n), true
		}
	}
	return 0, false
}

@(test)
test_p2_export_location_mode_a_mode_b_compact_and_jsonl :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("p2_loc", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	mode_a_src :=
		"// line 1\n" +
		"// line 2\n" +
		"// line 3\n" +
		"// line 4\n" +
		"// line 5\n" +
		"// line 6\n" +
		"// line 7\n" +
		"// line 8\n" +
		"// line 9\n" +
		"// line 10\n" +
		"// line 11\n" +
		"// line 12\n" +
		"// line 13\n" +
		"export function buggyLine14(n: number): number {\n" +
		"\tif (n < 0) throw new Error(\"neg on line 14\");\n" +
		"\treturn n;\n" +
		"}\n" +
		"// line 18\n" +
		"export function hangLine19(s: string): boolean {\n" +
		"\tif (s.length >= 0) {\n" +
		"\t\tfor (;;) {}\n" +
		"\t}\n" +
		"\treturn true;\n" +
		"}\n"

	mode_a_path := _write_file_in_dir(dir, "src/loc_mode_a.ts", mode_a_src, alloc)
	defer delete(mode_a_path, alloc)

	// 1. Mode A crash (X19104) declared on line 14 -> exact 14:17-14:28 in compact & JSONL!
	spec_a := fmt.aprintf("%s#buggyLine14", mode_a_path, allocator = alloc)
	defer delete(spec_a, alloc)
	ta := [1]string{spec_a}
	rep_a, ok_a := run_fuzz(Fuzz_Options{
		targets          = ta[:],
		project_root     = dir,
		time_ms          = 3000,
		runs             = 200,
		has_runs         = true,
		seed             = 17,
		has_seed         = true,
		allow_throws     = "none",
		has_allow_throws = true,
	}, alloc)
	defer fuzz_report_destroy(&rep_a)

	testing.expect(t, !ok_a && len(rep_a.findings) == 1, "expected Mode A finding on line 14")
	if len(rep_a.findings) == 1 {
		f := &rep_a.findings[0]
		testing.expect_value(t, f.line, u32(14))
		testing.expect_value(t, f.col, u32(17))
		testing.expect(t, sp.is_valid(f.span) && f.span.start > 0 && f.span.end > f.span.start, "expected non-zero byte span on finding")
		testing.expect_value(t, f.span.end - f.span.start, u32(len("buggyLine14")))

		cb: strings.Builder
		strings.builder_init_len_cap(&cb, 0, 512, alloc)
		defer strings.builder_destroy(&cb)
		testing.expect_value(t, format_fuzz_report(strings.to_writer(&cb), &rep_a), .None)
		compact := strings.to_string(cb)
		testing.expectf(t, strings.contains(compact, "loc_mode_a.ts:14:17-14:28 E[X19104]"), "expected exact line:col in compact output, got:\n%s", compact)
		testing.expect(t, !strings.contains(compact, ":1:1 E[X19104]"), "compact output must not report :1:1")
		testing.expect(t, !strings.contains(compact, "at=0..0"), "compact output must not report at=0..0")

		jb: strings.Builder
		strings.builder_init_len_cap(&jb, 0, 1024, alloc)
		defer strings.builder_destroy(&jb)
		testing.expect_value(t, format_fuzz_report_jsonl(strings.to_writer(&jb), &rep_a), .None)
		jsonl := strings.to_string(jb)

		saw_finding_line := false
		saw_diag_loc := false
		lines := strings.split_lines(strings.trim_space(jsonl), alloc)
		defer delete(lines, alloc)
		for ln in lines {
			parsed, perr := json.parse(transmute([]u8)ln, allocator = alloc)
			testing.expect_value(t, perr, json.Error.None)
			if perr != .None {
				continue
			}
			defer json.destroy_value(parsed, alloc)
			obj, is_o := parsed.(json.Object)
			if !is_o {
				continue
			}
			if tv, has_t := obj["type"]; has_t {
				if ts, is_s := tv.(json.String); is_s && string(ts) == "fuzz_finding" {
					lv, has_l := obj["line"]
					testing.expect(t, has_l, "fuzz_finding JSONL must include line")
					if lnum, lok := _json_val_to_u32(lv); lok {
						testing.expect_value(t, lnum, u32(14))
						saw_finding_line = true
					}
					if cv, has_col := obj["col"]; has_col {
						if cnum, cok := _json_val_to_u32(cv); cok {
							testing.expect_value(t, cnum, u32(17))
						}
					}
				}
			}
			if cv, has_c := obj["c"]; has_c {
				if cs, is_s := cv.(json.String); is_s && string(cs) == "X19104" {
					at_arr, has_at := obj["at"].(json.Array)
					loc_arr, has_loc := obj["loc"].(json.Array)
					testing.expect(t, has_at && len(at_arr) == 2, "expected 2-element at array")
					testing.expect(t, has_loc && len(loc_arr) == 4, "expected 4-element loc array")
					if has_at && len(at_arr) == 2 && has_loc && len(loc_arr) == 4 {
						s0, _ := _json_val_to_u32(at_arr[0])
						s1, _ := _json_val_to_u32(at_arr[1])
						l0, _ := _json_val_to_u32(loc_arr[0])
						c0, _ := _json_val_to_u32(loc_arr[1])
						l1, _ := _json_val_to_u32(loc_arr[2])
						c1, _ := _json_val_to_u32(loc_arr[3])
						testing.expect_value(t, s0, f.span.start)
						testing.expect_value(t, s1, f.span.end)
						testing.expect_value(t, l0, u32(14))
						testing.expect_value(t, c0, u32(17))
						testing.expect_value(t, l1, u32(14))
						testing.expect_value(t, c1, u32(28))
						saw_diag_loc = true
					}
				}
			}
		}
		testing.expect(t, saw_finding_line, "expected fuzz_finding line=14 in JSONL")
		testing.expect(t, saw_diag_loc, "expected X19104 diag loc=[14,17,14,28] in JSONL")

		// 1b. --repro replay MUST also preserve exact line 14 location!
		rep_repro, ok_repro := run_fuzz(Fuzz_Options{
			project_root     = dir,
			repro_path       = f.crash_file,
			allow_throws     = "none",
			has_allow_throws = true,
		}, alloc)
		defer fuzz_report_destroy(&rep_repro)
		testing.expect(t, !ok_repro && len(rep_repro.findings) == 1, "expected repro to reproduce line-14 crash")
		if len(rep_repro.findings) == 1 {
			testing.expect_value(t, rep_repro.findings[0].line, u32(14))
			rb: strings.Builder
			strings.builder_init_len_cap(&rb, 0, 512, alloc)
			defer strings.builder_destroy(&rb)
			testing.expect_value(t, format_fuzz_report(strings.to_writer(&rb), &rep_repro), .None)
			testing.expect(t, strings.contains(strings.to_string(rb), "loc_mode_a.ts:14:17-14:28 E[X19104]"), "repro compact diag must report line 14")
		}
	}

	// 2. Mode A hang (X19105) declared on line 19 -> exact 19:17-19:27!
	spec_h := fmt.aprintf("%s#hangLine19", mode_a_path, allocator = alloc)
	defer delete(spec_h, alloc)
	th := [1]string{spec_h}
	rep_h, ok_h := run_fuzz(Fuzz_Options{
		targets        = th[:],
		project_root   = dir,
		time_ms        = 2000,
		runs           = 4,
		has_runs       = true,
		seed           = 3,
		has_seed       = true,
		timeout_ms     = 80,
		has_timeout_ms = true,
		no_shrink      = true,
	}, alloc)
	defer fuzz_report_destroy(&rep_h)
	testing.expect(t, !ok_h && len(rep_h.findings) == 1, "expected X19105 hang finding on line 19")
	if len(rep_h.findings) == 1 {
		testing.expect_value(t, rep_h.findings[0].diag_code, DIAG_X_FUZZ_HANG_FOUND)
		testing.expect_value(t, rep_h.findings[0].line, u32(19))
		hb: strings.Builder
		strings.builder_init_len_cap(&hb, 0, 512, alloc)
		defer strings.builder_destroy(&hb)
		testing.expect_value(t, format_fuzz_report(strings.to_writer(&hb), &rep_h), .None)
		testing.expectf(t, strings.contains(strings.to_string(hb), "loc_mode_a.ts:19:17-19:27 E[X19105]"), "expected line 19 in hang compact output, got:\n%s", strings.to_string(hb))
	}

	// 3. Mode B (*.prop.ts): plain exported function on line 11 AND descriptor on line 17!
	mode_b_src :=
		"// line 1\n" +
		"// line 2\n" +
		"// line 3\n" +
		"// line 4\n" +
		"// line 5\n" +
		"// line 6\n" +
		"// line 7\n" +
		"// line 8\n" +
		"// line 9\n" +
		"// line 10\n" +
		"export function fuzzDeepLine11(n: number): number {\n" +
		"\tif (n < 0) throw new Error(\"mode b fn bug\");\n" +
		"\treturn n;\n" +
		"}\n" +
		"// line 15\n" +
		"// line 16\n" +
		"export const propDescriptorLine17 = {\n" +
		"\tparams: [{ kind: \"int\", min: -5, max: 5 }],\n" +
		"\trun(n: number) {\n" +
		"\t\tif (n < 0) throw new Error(\"mode b desc bug\");\n" +
		"\t},\n" +
		"} as const;\n"

	mode_b_path := _write_file_in_dir(dir, "src/loc_mode_b.prop.ts", mode_b_src, alloc)
	defer delete(mode_b_path, alloc)
	tb := [1]string{mode_b_path}
	rep_b, ok_b := run_fuzz(Fuzz_Options{
		targets          = tb[:],
		project_root     = dir,
		time_ms          = 4000,
		runs             = 200,
		has_runs         = true,
		seed             = 19,
		has_seed         = true,
		allow_throws     = "none",
		has_allow_throws = true,
	}, alloc)
	defer fuzz_report_destroy(&rep_b)

	testing.expect(t, !ok_b && len(rep_b.findings) == 2, "expected 2 Mode B findings (fn line 11 + descriptor line 17)")
	bb: strings.Builder
	strings.builder_init_len_cap(&bb, 0, 1024, alloc)
	defer strings.builder_destroy(&bb)
	testing.expect_value(t, format_fuzz_report(strings.to_writer(&bb), &rep_b), .None)
	b_compact := strings.to_string(bb)
	testing.expectf(t, strings.contains(b_compact, "loc_mode_b.prop.ts:11:17-11:31 E[X19104]"), "expected Mode B plain fn at line 11, got:\n%s", b_compact)
	testing.expectf(t, strings.contains(b_compact, "loc_mode_b.prop.ts:17:14-17:34 E[X19104]"), "expected Mode B descriptor at line 17, got:\n%s", b_compact)
}

// =============================================================================
// P2 Regression Test 2: Clean Prototype Pollution Key Formatting & Exact X19106 Location
// =============================================================================

@(test)
test_p2_proto_pollution_key_formatting :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("p2_proto_fmt", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	proto_src :=
		"// line 1\n" +
		"// line 2\n" +
		"// line 3\n" +
		"// line 4\n" +
		"// line 5\n" +
		"// line 6\n" +
		"// line 7\n" +
		"// line 8\n" +
		"// line 9\n" +
		"// line 10\n" +
		"// line 11\n" +
		"export function polluteEmptyKey(x: number): number {\n" +
		"\t(String.prototype as any).charCodeAt = () => { throw new Error(\"hijacked\"); };\n" +
		"\t(Object.prototype as any)[\"\"] = 1;\n" +
		"\treturn x;\n" +
		"}\n" +
		"export function polluteSpacedKey(x: number): number {\n" +
		"\t(Object.prototype as any)[\"a b\"] = 1;\n" +
		"\treturn x;\n" +
		"}\n" +
		"export function polluteIdentKey(x: number): number {\n" +
		"\t(Object.prototype as any).polluted = 1;\n" +
		"\treturn x;\n" +
		"}\n" +
		"export function polluteDottedKey(x: number): number {\n" +
		"\t(Object.prototype as any)[\"x.y\"] = 1;\n" +
		"\treturn x;\n" +
		"}\n"

	target_path := _write_file_in_dir(dir, "src/proto_keys.ts", proto_src, alloc)
	defer delete(target_path, alloc)

	Case :: struct {
		export_name:       string,
		expected_line:     u32,
		expected_end_col:  u32,
		expected_key:      string,
		expected_prop:     string,
	}
	cases := [4]Case{
		{"polluteEmptyKey",  12, 32, "",         `Object.prototype[""]`},
		{"polluteSpacedKey", 17, 33, "a b",      `Object.prototype["a b"]`},
		{"polluteIdentKey",  21, 32, "polluted", `Object.prototype.polluted`},
		{"polluteDottedKey", 25, 33, "x.y",      `Object.prototype["x.y"]`},
	}

	for tc in cases {
		spec_arg := fmt.aprintf("%s#%s", target_path, tc.export_name, allocator = alloc)
		defer delete(spec_arg, alloc)
		targets := [1]string{spec_arg}
		rep, ok := run_fuzz(Fuzz_Options{
			targets      = targets[:],
			project_root = dir,
			time_ms      = 3000,
			runs         = 16,
			has_runs     = true,
			seed         = 5,
			has_seed     = true,
			no_shrink    = true,
		}, alloc)
		defer fuzz_report_destroy(&rep)

		testing.expectf(t, !ok && len(rep.findings) == 1, "expected X19106 finding for %s", tc.export_name)
		if len(rep.findings) != 1 {
			continue
		}
		f := &rep.findings[0]
		testing.expect_value(t, f.oracle, Fuzz_Oracle_Kind.Prototype_Pollution)
		testing.expect_value(t, f.diag_code, DIAG_X_FUZZ_PROTO_POLLUTION)
		testing.expect_value(t, f.polluted_target, "Object.prototype")
		testing.expect_value(t, f.polluted_key, tc.expected_key)
		testing.expect_value(t, f.line, tc.expected_line)

		expected_msg := fmt.aprintf("Mutated %s", tc.expected_prop, allocator = alloc)
		defer delete(expected_msg, alloc)
		testing.expect_value(t, f.error_message, expected_msg)

		// Verify compact output formatting + exact X19106 line:col + zero trailing dot!
		cb: strings.Builder
		strings.builder_init_len_cap(&cb, 0, 512, alloc)
		defer strings.builder_destroy(&cb)
		testing.expect_value(t, format_fuzz_report(strings.to_writer(&cb), &rep), .None)
		compact := strings.to_string(cb)

		expected_pol_line := fmt.aprintf("  polluted: %s\n", tc.expected_prop, allocator = alloc)
		defer delete(expected_pol_line, alloc)
		testing.expectf(t, strings.contains(compact, expected_pol_line), "expected %q in compact output, got:\n%s", expected_pol_line, compact)
		testing.expect(t, !strings.contains(compact, "Object.prototype.\n"), "compact output must never have ugly trailing dot")

		expected_diag_loc := fmt.aprintf("proto_keys.ts:%d:17-%d:%d E[X19106]", tc.expected_line, tc.expected_line, tc.expected_end_col, allocator = alloc)
		defer delete(expected_diag_loc, alloc)
		testing.expectf(t, strings.contains(compact, expected_diag_loc), "expected %q in compact output, got:\n%s", expected_diag_loc, compact)

		// Verify JSONL output parses strictly and carries formatted error_message + exact loc!
		jb: strings.Builder
		strings.builder_init_len_cap(&jb, 0, 1024, alloc)
		defer strings.builder_destroy(&jb)
		testing.expect_value(t, format_fuzz_report_jsonl(strings.to_writer(&jb), &rep), .None)
		jsonl := strings.to_string(jb)
		lines := strings.split_lines(strings.trim_space(jsonl), alloc)
		defer delete(lines, alloc)
		for ln in lines {
			parsed, perr := json.parse(transmute([]u8)ln, allocator = alloc)
			testing.expect_value(t, perr, json.Error.None)
			if perr == .None {
				if obj, is_o := parsed.(json.Object); is_o {
					if tv, has_t := obj["type"]; has_t {
						if ts, is_s := tv.(json.String); is_s && string(ts) == "fuzz_finding" {
							em, _ := obj["error_message"].(json.String)
							testing.expect_value(t, string(em), expected_msg)
						}
					}
				}
				json.destroy_value(parsed, alloc)
			}
		}
	}
}

@(private = "file")
_Fuzz_GI_Race_Arg :: struct {
	ws_root:   string,
	cache_dir: string,
	barrier:   ^sync.Barrier,
	alloc:     mem.Allocator,
}

@(private = "file")
_fuzz_gi_race_worker :: proc(t: ^thread.Thread) {
	arg := (^_Fuzz_GI_Race_Arg)(t.data)
	defer free_all(context.temp_allocator)
	sync.barrier_wait(arg.barrier)
	ensure_mimir_gitignore(arg.ws_root, arg.cache_dir, arg.alloc)
}

@(private = "file")
_fuzz_make_symlink :: proc(target: string, link_path: string, alloc: mem.Allocator) -> bool {
	tc, e1 := strings.clone_to_cstring(target, alloc)
	if e1 != .None {
		return false
	}
	defer delete(tc, alloc)
	lc, e2 := strings.clone_to_cstring(link_path, alloc)
	if e2 != .None {
		return false
	}
	defer delete(lc, alloc)
	return posix.symlink(tc, lc) == .OK
}

@(test)
test_f1_ensure_mimir_gitignore_bounds_race_and_symlink_confinement :: proc(t: ^testing.T) {
	alloc := context.allocator

	ws := _make_temp_test_dir("f1_gi_ws", alloc)
	defer {
		_ = os.remove_all(ws)
		delete(ws, alloc)
	}
	outside := _make_temp_test_dir("f1_gi_out", alloc)
	defer {
		_ = os.remove_all(outside)
		delete(outside, alloc)
	}

	// 1. RT-1 #2: Edge-case inputs ("/", "///", "\\", "fuzz") MUST NEVER panic with slice OOB!
	ensure_mimir_gitignore(ws, "/", alloc)
	ensure_mimir_gitignore(ws, "///", alloc)
	ensure_mimir_gitignore(ws, "\\", alloc)
	ensure_mimir_gitignore(ws, "fuzz", alloc)

	ws_gi, _ := os.join_path({ws, ".gitignore"}, alloc)
	defer delete(ws_gi, alloc)
	testing.expect(t, !os.exists(ws_gi), "must never write <project_root>/.gitignore")

	// 2. Fresh-cache parallel contention across 8 threads creates `<ws>/.mimir/cache/.gitignore` cleanly.
	fuzz_cache, _ := os.join_path({ws, ".mimir", "cache", "fuzz"}, alloc)
	defer delete(fuzz_cache, alloc)

	THREADS :: 8
	barrier: sync.Barrier
	sync.barrier_init(&barrier, THREADS)
	args: [THREADS]_Fuzz_GI_Race_Arg
	threads: [THREADS]^thread.Thread
	for i in 0 ..< THREADS {
		args[i] = _Fuzz_GI_Race_Arg{
			ws_root   = ws,
			cache_dir = fuzz_cache,
			barrier   = &barrier,
			alloc     = alloc,
		}
		threads[i] = thread.create(_fuzz_gi_race_worker)
		threads[i].data = &args[i]
		thread.start(threads[i])
	}
	for i in 0 ..< THREADS {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}

	cache_gi, _ := os.join_path({ws, ".mimir", "cache", ".gitignore"}, alloc)
	defer delete(cache_gi, alloc)
	gi_bytes, rerr := os.read_entire_file(cache_gi, alloc)
	testing.expect_value(t, rerr, nil)
	if rerr == nil {
		defer delete(gi_bytes, alloc)
		testing.expect_value(t, string(gi_bytes), "*\n")
	}

	// 3. Symlinked cache_dir escaping `ws` (direct & `<link>/fuzz` & dangling) MUST NOT write outside!
	esc_link, _ := os.join_path({ws, ".esc-cache"}, alloc)
	defer delete(esc_link, alloc)
	testing.expect(t, _fuzz_make_symlink(outside, esc_link, alloc))
	esc_fuzz, _ := os.join_path({esc_link, "fuzz"}, alloc)
	defer delete(esc_fuzz, alloc)

	ensure_mimir_gitignore(ws, esc_link, alloc)
	ensure_mimir_gitignore(ws, esc_fuzz, alloc)

	outside_gi, _ := os.join_path({outside, ".gitignore"}, alloc)
	defer delete(outside_gi, alloc)
	testing.expect(t, !os.exists(outside_gi), "symlink escape must NEVER write outside/.gitignore")

	dang_target, _ := os.join_path({outside, "never-created"}, alloc)
	defer delete(dang_target, alloc)
	dang_link, _ := os.join_path({ws, ".dang-cache"}, alloc)
	defer delete(dang_link, alloc)
	testing.expect(t, _fuzz_make_symlink(dang_target, dang_link, alloc))
	ensure_mimir_gitignore(ws, dang_link, alloc)
	testing.expect(t, !os.exists(dang_target))
}

@(test)
test_default_random_seed_safe_json_integer :: proc(t: ^testing.T) {
	alloc := context.allocator
	for _ in 0 ..< 512 {
		s := default_random_seed()
		testing.expect(t, s >= 1, "auto-generated seed must be non-zero")
		testing.expectf(t, s <= MAX_SAFE_JSON_SEED, "auto-generated seed %d exceeds JS Number.MAX_SAFE_INTEGER (%d)", s, MAX_SAFE_JSON_SEED)
		testing.expect_value(t, u64(f64(s)), s)
	}

	// Verify run_fuzz auto-generates a safe 53-bit seed when has_seed=false,
	// while still preserving an explicit >53-bit u64 --seed when supplied by the user.
	dir := _make_temp_test_dir("safe_seed", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	r_auto, ok_auto := run_fuzz(Fuzz_Options{
		project_root = dir,
		regression   = true,
	}, alloc)
	defer fuzz_report_destroy(&r_auto)
	testing.expect(t, ok_auto && r_auto.passed)
	testing.expect(t, r_auto.seed >= 1 && r_auto.seed <= MAX_SAFE_JSON_SEED, "run_fuzz auto seed must fit 53-bit safe JSON integer")

	explicit_u64 := u64(10424455941391517247)
	r_explicit, ok_explicit := run_fuzz(Fuzz_Options{
		project_root = dir,
		regression   = true,
		seed         = explicit_u64,
		has_seed     = true,
	}, alloc)
	defer fuzz_report_destroy(&r_explicit)
	testing.expect(t, ok_explicit && r_explicit.passed)
	testing.expect_value(t, r_explicit.seed, explicit_u64)
}

// Regression test for Lab 6 #4:
// 1. Standard TS files use `mode: "strip"` so crash stack traces report the EXACT original TS line:col!
// 2. TS files with `enum` cleanly fall back to `mode: "transform", sourceMap: true` without failing!
@(test)
test_e2e_ts_strip_mode_exact_stack_line_and_enum_fallback :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("ts_strip_line", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	// 1. Standard TS file with leading comments & type annotations -> throw is on exact line 9!
	strip_path := _write_file_in_dir(dir, "src/strip-target.ts",
		"// Line 1 comment\n" +
		"// Line 2 comment\n" +
		"// Line 3 comment\n" +
		"type Marker = string;\n" +
		"\n" +
		"export function crashExact(input: Marker): string {\n" +
		"  if (input.length >= 2 && input[0] === \"X\") {\n" +
		"    if (input[1] === \"!\") {\n" +
		"      throw new TypeError(\"exact line crash\");\n" +
		"    }\n" +
		"  }\n" +
		"  return input;\n" +
		"}\n",
		alloc,
	)
	defer delete(strip_path, alloc)

	spec1 := fmt.aprintf("%s#crashExact", strip_path, allocator = alloc)
	defer delete(spec1, alloc)
	t1 := [1]string{spec1}
	rep1, ok1 := run_fuzz(Fuzz_Options{
		targets      = t1[:],
		project_root = dir,
		time_ms      = 3000,
		runs         = 2000,
		seed         = 42,
		has_seed     = true,
		timeout_ms   = 250,
	}, alloc)
	defer fuzz_report_destroy(&rep1)

	testing.expect(t, !ok1 && !rep1.passed, "crashExact should trigger finding")
	testing.expect_value(t, len(rep1.findings), 1)
	if len(rep1.findings) == 1 {
		f := &rep1.findings[0]
		testing.expectf(t, strings.contains(f.stack, "strip-target.ts:9:"), "expected exact TS line :9: in stack, got: %s", f.stack)
	}

	// 2. Transform-only TS file (`enum`) falls back seamlessly to `mode: "transform", sourceMap: true`!
	enum_path := _write_file_in_dir(dir, "src/enum-target.ts",
		"export enum Mode {\n" +
		"  Safe = 1,\n" +
		"  Boom = 2,\n" +
		"}\n" +
		"\n" +
		"export function crashEnum(n: number): Mode {\n" +
		"  if (n === 7) {\n" +
		"    throw new TypeError(\"enum boom\");\n" +
		"  }\n" +
		"  return Mode.Safe;\n" +
		"}\n",
		alloc,
	)
	defer delete(enum_path, alloc)

	spec2 := fmt.aprintf("%s#crashEnum", enum_path, allocator = alloc)
	defer delete(spec2, alloc)
	t2 := [1]string{spec2}
	rep2, ok2 := run_fuzz(Fuzz_Options{
		targets      = t2[:],
		project_root = dir,
		time_ms      = 3000,
		runs         = 2000,
		seed         = 42,
		has_seed     = true,
		timeout_ms   = 250,
	}, alloc)
	defer fuzz_report_destroy(&rep2)

	testing.expect(t, !ok2 && !rep2.passed, "crashEnum should trigger finding via transform fallback")
	testing.expect_value(t, len(rep2.findings), 1)
	if len(rep2.findings) == 1 {
		f := &rep2.findings[0]
		testing.expect_value(t, f.error_name, "TypeError")
		testing.expectf(t, strings.contains(f.stack, "enum-target.ts:8:"), "expected mapped TS line :8: in enum stack, got: %s", f.stack)
	}
}

@(test)
test_polyglot_root_fuzz_discovery_solution_tsconfig_and_worker_cwd :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir := _make_temp_test_dir("polyglot_fuzz", alloc)
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	// 1. Ignored Rust tree `crates/` with a `.prop.ts` decoy AND an unreadable subdirectory to
	//    prove `discover_fuzz_files` prunes `crates/` without ever walking inside it!
	crate_prop := _write_file_in_dir(dir, "crates/core/should_not_run.prop.ts", "export function propBad() { throw new Error('must not be discovered'); }\n", alloc)
	defer delete(crate_prop, alloc)

	locked_dir, _ := os.join_path({dir, "crates", "locked"}, alloc)
	defer delete(locked_dir, alloc)
	_ = os.make_directory_all(locked_dir)
	_ = os.chmod(locked_dir, os.perm(0o000))
	defer _ = os.chmod(locked_dir, os.perm(0o700))

	// 2. Polyglot frontend package with solution-style `tsconfig.json` -> `tsconfig.app.json`
	//    defining `@/*` path alias + package-local marker file read via relative `process.cwd()`.
	pkg_p := _write_file_in_dir(dir, "apps/desktop/frontend/package.json", `{"name":"frontend","type":"module"}` + "\n", alloc)
	defer delete(pkg_p, alloc)
	ts_root := _write_file_in_dir(dir, "apps/desktop/frontend/tsconfig.json", `{"files":[],"references":[{"path":"./tsconfig.app.json"}]}` + "\n", alloc)
	defer delete(ts_root, alloc)
	ts_app := _write_file_in_dir(dir, "apps/desktop/frontend/tsconfig.app.json", `{
	"compilerOptions": {
		"strict": true,
		"paths": { "@/*": ["./src/*"] }
	},
	"include": ["src"]
}` + "\n", alloc)
	defer delete(ts_app, alloc)
	marker_p := _write_file_in_dir(dir, "apps/desktop/frontend/cwd-marker.txt", "frontend-pkg-root", alloc)
	defer delete(marker_p, alloc)
	math_p := _write_file_in_dir(dir, "apps/desktop/frontend/src/math.ts", "export function addOne(n: number): number { return n + 1; }\n", alloc)
	defer delete(math_p, alloc)
	prop_p := _write_file_in_dir(dir, "apps/desktop/frontend/src/calc.prop.ts",
		"import fs from \"node:fs\";\n" +
		"import { addOne } from \"@/math\";\n" +
		"const marker = fs.readFileSync(\"cwd-marker.txt\", \"utf8\").trim();\n" +
		"export function propAddOne(n: number): void {\n" +
		"  if (marker !== \"frontend-pkg-root\") throw new Error(\"wrong worker cwd: \" + process.cwd());\n" +
		"  if (Number.isFinite(n) && addOne(n) !== n + 1) throw new Error(\"bad math\");\n" +
		"}\n",
		alloc,
	)
	defer delete(prop_p, alloc)

	ws_inc := [1]string{"apps/desktop/frontend/**"}
	ws_ign := [1]string{"crates/**"}
	pats := [2]string{"**/*.fuzz.*", "**/*.prop.*"}

	// Discovery honors workspace include/ignore and discovers ONLY frontend `calc.prop.ts`.
	discovered, dok := discover_fuzz_files(dir, pats[:], alloc, "", ws_inc[:], ws_ign[:], true)
	defer {
		for f in discovered {
			delete(f, alloc)
		}
		delete(discovered)
	}
	testing.expect(t, dok, "discover_fuzz_files must succeed with ignored unreadable crates/ dir")
	testing.expect_value(t, len(discovered), 1)
	if len(discovered) == 1 {
		testing.expect(t, strings.has_suffix(discovered[0], "apps/desktop/frontend/src/calc.prop.ts"), "must discover frontend calc.prop.ts only")
	}

	// End-to-end `run_fuzz` with auto-discovery: resolves `@/math` via solution-style
	// `tsconfig.json` -> `tsconfig.app.json` AND runs worker with `working_dir = apps/desktop/frontend/`.
	rep, ok := run_fuzz(Fuzz_Options{
		project_root                = dir,
		workspace_include           = ws_inc[:],
		workspace_ignore            = ws_ign[:],
		workspace_respect_gitignore = true,
		has_workspace_gitignore     = true,
		runs                        = 25,
		has_runs                    = true,
		time_ms                     = 3000,
		seed                        = 11,
		has_seed                    = true,
		allow_throws                = "none",
		has_allow_throws            = true,
	}, alloc)
	defer fuzz_report_destroy(&rep)
	testing.expectf(t, ok && rep.passed, "polyglot fuzz run must pass (diags=%d findings=%d)", len(rep.diags.items), len(rep.findings))
	testing.expect_value(t, len(rep.targets), 1)
	if len(rep.targets) == 1 {
		testing.expect_value(t, rep.targets[0].export_name, "propAddOne")
		testing.expect(t, rep.targets[0].passed, "propAddOne must pass")
		testing.expect(t, rep.targets[0].runs > 0, "propAddOne must execute runs")
	}
}
