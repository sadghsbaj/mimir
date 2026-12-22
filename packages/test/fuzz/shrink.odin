#+vet explicit-allocators
package fuzz

import "core:math"
import "core:mem"
import "core:strings"
import "core:time"

SHRINK_SPECULATIVE_BATCH :: 16
SHRINK_MAX_ROUNDS        :: 256
SHRINK_HANG_MAX_STEPS    :: 16
SHRINK_HANG_MAX_MS       :: 2500

// Callback evaluating a batch of candidate wire payloads during shrinking.
// Must return `(hit_index, matched)` where `hit_index` is the FIRST index in `batch_wires`
// that reproduced the exact target `Fuzz_Oracle_Kind` (or `(-1, false)` if none reproduced).
Shrink_Batch_Eval_Proc :: #type proc(
	user_data: rawptr,
	batch_wires: [][]u8,
) -> (
	hit_index: int,
	matched: bool,
)

Shrink_Result :: struct {
	args:  []Wire_Value,
	wire:  []u8,
	steps: u32,
}

shrink_result_destroy :: proc(r: ^Shrink_Result, allocator: mem.Allocator) {
	if r == nil {
		return
	}
	wire_destroy_args(r.args, allocator)
	if len(r.wire) > 0 {
		delete(r.wire, allocator)
	}
	r^ = {}
}

// Speculative batched `ddmin` shrinker minimizing a failing input while verifying that every
// accepted step reproduces the exact same `Fuzz_Oracle_Kind` and preserves schema invariants.
@(require_results)
shrink_args_with_oracle :: proc(
	initial_args: []Wire_Value,
	params: []^Fuzz_Schema,
	oracle: Fuzz_Oracle_Kind,
	eval_proc: Shrink_Batch_Eval_Proc,
	user_data: rawptr,
	allocator: mem.Allocator,
) -> Shrink_Result {
	best, _ := wire_clone_args(initial_args, allocator)
	best_wire_dyn, _ := make([dynamic]u8, 0, 64, allocator)
	_ = wire_encode_args(best, &best_wire_dyn)
	shrink(&best_wire_dyn)
	best_wire := best_wire_dyn[:]

	if len(best) == 0 || eval_proc == nil {
		return Shrink_Result{args = best, wire = best_wire, steps = 0}
	}

	is_hang := oracle == .Hang_Timeout
	batch_cap := 1 if is_hang else SHRINK_SPECULATIVE_BATCH
	max_steps := SHRINK_HANG_MAX_STEPS if is_hang else 256
	deadline := time.tick_add(time.tick_now(), time.Duration(SHRINK_HANG_MAX_MS if is_hang else 4000) * time.Millisecond)

	steps: u32 = 0
	candidates, _ := make([dynamic][]Wire_Value, 0, 64, allocator)
	defer delete(candidates)

	for round := 0; round < SHRINK_MAX_ROUNDS && int(steps) < max_steps; round += 1 {
		if time.tick_diff(time.tick_now(), deadline) <= 0 {
			break
		}

		_generate_shrink_candidates(best, params, &candidates, is_hang, allocator)
		if len(candidates) == 0 {
			break
		}

		improved := false
		cursor := 0
		for cursor < len(candidates) && int(steps) < max_steps {
			if time.tick_diff(time.tick_now(), deadline) <= 0 {
				break
			}
			end := min(cursor + batch_cap, len(candidates))
			slice_len := end - cursor

			wires, werr := make([][]u8, slice_len, allocator)
			if werr != .None {
				break
			}
			for j in 0 ..< slice_len {
				buf, _ := make([dynamic]u8, 0, 64, allocator)
				_ = wire_encode_args(candidates[cursor + j], &buf)
				shrink(&buf)
				wires[j] = buf[:]
			}

			hit_idx, matched := eval_proc(user_data, wires)

			if matched && hit_idx >= 0 && hit_idx < slice_len {
				chosen_cand := candidates[cursor + hit_idx]
				chosen_wire := wires[hit_idx]

				wire_destroy_args(best, allocator)
				delete(best_wire, allocator)
				best = chosen_cand
				best_wire = chosen_wire
				candidates[cursor + hit_idx] = nil
				wires[hit_idx] = nil

				for j in 0 ..< slice_len {
					if len(wires[j]) > 0 {
						delete(wires[j], allocator)
					}
				}
				delete(wires, allocator)

				steps += 1
				improved = true
				break
			}

			for j in 0 ..< slice_len {
				if len(wires[j]) > 0 {
					delete(wires[j], allocator)
				}
			}
			delete(wires, allocator)
			cursor = end
		}

		for c in candidates {
			if len(c) > 0 {
				wire_destroy_args(c, allocator)
			}
		}
		clear(&candidates)

		if !improved {
			break
		}
	}

	return Shrink_Result{
		args  = best,
		wire  = best_wire,
		steps = steps,
	}
}

@(private = "file")
_push_candidate :: proc(
	base: []Wire_Value,
	arg_idx: int,
	replacement: Wire_Value,
	out: ^[dynamic][]Wire_Value,
	allocator: mem.Allocator,
) {
	cloned, err := wire_clone_args(base, allocator)
	if err != .None {
		rep := replacement
		wire_destroy_value(&rep, allocator)
		return
	}
	wire_destroy_value(&cloned[arg_idx], allocator)
	cloned[arg_idx] = replacement
	if _, aerr := append(out, cloned); aerr != .None {
		wire_destroy_args(cloned, allocator)
	}
}

@(private = "file")
_generate_shrink_candidates :: proc(
	base: []Wire_Value,
	params: []^Fuzz_Schema,
	out: ^[dynamic][]Wire_Value,
	is_hang: bool,
	allocator: mem.Allocator,
) {
	for arg, ai in base {
		schema := params[ai] if ai < len(params) else nil
		vals, _ := make([dynamic]Wire_Value, 0, 24, allocator)
		_collect_value_shrinks(arg, schema, &vals, is_hang, 0, allocator)
		for v in vals {
			_push_candidate(base, ai, v, out, allocator)
		}
		delete(vals)
	}
}

@(private = "package")
_collect_value_shrinks :: proc(
	v: Wire_Value,
	schema: ^Fuzz_Schema,
	out: ^[dynamic]Wire_Value,
	is_hang: bool,
	depth: int,
	allocator: mem.Allocator,
) {
	if depth > 4 || len(out) >= 48 {
		return
	}

	// Unwrap Optional/Nullable/Union schemas strictly preserving schema invariants (P0-14)!
	eff_schema := schema
	for eff_schema != nil {
		#partial switch eff_schema.kind {
		case .Literal_String, .Literal_Number, .Literal_Bool, .Undefined, .Null:
			return
		case .Optional:
			if v.tag != .Undefined {
				_, _ = append(out, Wire_Value{tag = .Undefined})
			}
			eff_schema = eff_schema.elem
			continue
		case .Nullable:
			if v.tag != .Null {
				_, _ = append(out, Wire_Value{tag = .Null})
			}
			eff_schema = eff_schema.elem
			continue
		case .Union:
			cur_comp := wire_value_complexity(v)
			// Offer simpler valid leaf variants from the union first (e.g. undefined, null, false, 0, shorter literal).
			for m in eff_schema.variants {
				if m == nil || len(out) >= 44 {
					continue
				}
				#partial switch m.kind {
				case .Undefined:
					if v.tag != .Undefined {
						_, _ = append(out, Wire_Value{tag = .Undefined})
					}
				case .Null:
					if v.tag != .Null {
						_, _ = append(out, Wire_Value{tag = .Null})
					}
				case .Literal_Bool:
					cand := Wire_Value{tag = .Bool, bool_val = m.lit_bool}
					if (v.tag != .Bool || v.bool_val != m.lit_bool) && wire_value_complexity(cand) < cur_comp {
						_, _ = append(out, cand)
					}
				case .Literal_Number:
					cand := Wire_Value{tag = .Int53, int_val = _safe_i64_from_f64(m.lit_num)}
					if wire_value_complexity(cand) < cur_comp {
						_, _ = append(out, cand)
					}
				case .Literal_String:
					if v.tag != .String || len(m.lit_str) < len(v.str_val) {
						cloned, cerr := strings.clone(m.lit_str, allocator)
						if cerr == .None {
							cand := Wire_Value{tag = .String, str_val = cloned}
							if wire_value_complexity(cand) < cur_comp {
								_, _ = append(out, cand)
							} else {
								wire_destroy_value(&cand, allocator)
							}
						}
					}
				}
			}
			// Now narrow to the matching variant so we never violate variant constraints!
			matched := _match_union_variant(v, eff_schema)
			if matched == nil || matched == eff_schema {
				return
			}
			eff_schema = matched
			continue
		case .Any, .Unknown:
			if v.tag != .Undefined && v.tag != .Null && v.tag != .Int53 {
				_, _ = append(out, Wire_Value{tag = .Int53, int_val = 0})
			}
		}
		break
	}

	switch v.tag {
	case .Undefined, .Null:
		return

	case .Bool:
		if v.bool_val {
			_, _ = append(out, Wire_Value{tag = .Bool, bool_val = false})
		}

	case .Int53:
		_shrink_int(v.int_val, eff_schema, out)

	case .Float64:
		_shrink_float(v.float_val, eff_schema, out)

	case .String:
		_shrink_string(v.str_val, eff_schema, out, is_hang, allocator)

	case .Bytes:
		_shrink_bytes(v.bytes_val, eff_schema, out, allocator)

	case .Array, .Set:
		_shrink_array(v, eff_schema, out, is_hang, depth, allocator)

	case .Object:
		_shrink_object(v, eff_schema, out, is_hang, depth, allocator)

	case .Map:
		_shrink_map(v, eff_schema, out, is_hang, depth, allocator)

	case .Date:
		if v.float_val != 0 {
			_, _ = append(out, Wire_Value{tag = .Date, float_val = 0})
		}

	case .BigInt:
		if v.str_val != "0" {
			z, _ := strings.clone("0", allocator)
			_, _ = append(out, Wire_Value{tag = .BigInt, str_val = z})
		}
	}
}

@(private = "file")
_shrink_int :: proc(val: i64, schema: ^Fuzz_Schema, out: ^[dynamic]Wire_Value) {
	target := _clamp_int(0, schema)
	if val == target {
		return
	}

	cands: [6]i64
	n := 0
	add_unique :: proc(arr: ^[6]i64, count: ^int, cur, cand: i64, s: ^Fuzz_Schema) {
		clamped := _clamp_int(cand, s)
		if clamped == cur || count^ >= len(arr) {
			return
		}
		for i in 0 ..< count^ {
			if arr[i] == clamped {
				return
			}
		}
		arr[count^] = clamped
		count^ += 1
	}

	add_unique(&cands, &n, val, target, schema)
	if val < 0 {
		add_unique(&cands, &n, val, -val, schema)
	}
	diff := val - target
	add_unique(&cands, &n, val, target + diff / 2, schema)
	add_unique(&cands, &n, val, target + (diff * 3) / 4, schema)
	if diff > 1 {
		add_unique(&cands, &n, val, val - 1, schema)
	} else if diff < -1 {
		add_unique(&cands, &n, val, val + 1, schema)
	}

	for i in 0 ..< n {
		_, _ = append(out, Wire_Value{tag = .Int53, int_val = cands[i]})
	}
}

@(private = "file")
_shrink_float :: proc(val: f64, schema: ^Fuzz_Schema, out: ^[dynamic]Wire_Value) {
	target := _clamp_f64(0.0, schema)

	cands: [10]f64
	n := 0
	add_f64 :: proc(arr: ^[10]f64, count: ^int, cur, cand: f64, s: ^Fuzz_Schema) {
		cl := _clamp_f64(cand, s)
		if math.is_nan(cl) || math.is_inf(cl, 0) || cl == cur || count^ >= len(arr) {
			return
		}
		for i in 0 ..< count^ {
			if arr[i] == cl {
				return
			}
		}
		arr[count^] = cl
		count^ += 1
	}

	if math.is_nan(val) || math.is_inf(val, 0) {
		add_f64(&cands, &n, val, target, schema)
		add_f64(&cands, &n, val, 0.0, schema)
		add_f64(&cands, &n, val, 1.0, schema)
		add_f64(&cands, &n, val, -1.0, schema)
		for i in 0 ..< n {
			_, _ = append(out, Wire_Value{tag = .Float64, float_val = cands[i]})
		}
		return
	}
	if val == target {
		return
	}

	is_int := math.trunc(val) == val
	dist := math.abs(val - target)

	// 1. Always test canonical integers clamped to [min, max] FIRST before bisecting!
	//    Guarantees strict progress (never cycles): integers only move to strictly closer
	//    integers (or flip negative -> positive once), while non-integers try 0, 1, -1, trunc(val).
	add_f64(&cands, &n, val, target, schema)
	if !is_int || math.abs(0.0 - target) < dist {
		add_f64(&cands, &n, val, 0.0, schema)
	}
	if !is_int || val < 0 || math.abs(1.0 - target) < dist {
		add_f64(&cands, &n, val, 1.0, schema)
	}
	if !is_int || (val < 0 && math.abs(-1.0 - target) < dist) {
		add_f64(&cands, &n, val, -1.0, schema)
	}
	if !is_int {
		add_f64(&cands, &n, val, math.trunc(val), schema)
	}
	if val < 0 {
		add_f64(&cands, &n, val, -val, schema)
	}

	// 2. Integer-preserving bisection toward target when |val - target| > 1.
	if dist > 1.0 {
		mid_i := math.trunc((val + target) * 0.5)
		if math.abs(mid_i - target) < dist {
			add_f64(&cands, &n, val, mid_i, schema)
		}
		q3_i := math.trunc((val * 3.0 + target) * 0.25)
		if math.abs(q3_i - target) < dist {
			add_f64(&cands, &n, val, q3_i, schema)
		}
		step_i := math.trunc(val) - 1.0 if val > target else math.trunc(val) + 1.0
		if math.abs(step_i - target) < dist {
			add_f64(&cands, &n, val, step_i, schema)
		}
	}

	// 3. Fractional bisection ONLY for already non-integer floats with bounded precision (> 1e-6),
	//    so canonical integers like -1 never degrade into -3.53e-74 over 256 steps!
	if !is_int && dist > 1e-6 {
		mid := (val + target) * 0.5
		if math.abs(mid - val) > 1e-6 {
			add_f64(&cands, &n, val, mid, schema)
		}
		q3 := (val * 3.0 + target) * 0.25
		if math.abs(q3 - val) > 1e-6 {
			add_f64(&cands, &n, val, q3, schema)
		}
	}

	for i in 0 ..< n {
		_, _ = append(out, Wire_Value{tag = .Float64, float_val = cands[i]})
	}
}

@(private = "file")
_shrink_string :: proc(
	s: string,
	schema: ^Fuzz_Schema,
	out: ^[dynamic]Wire_Value,
	is_hang: bool,
	allocator: mem.Allocator,
) {
	min_l, _ := _effective_str_bounds(schema)
	n := len(s)
	if n <= min_l {
		if !is_hang {
			for i in 0 ..< min(n, 8) {
				if s[i] != 'a' && s[i] != '0' {
					buf, err := make([]u8, n, allocator)
					if err == .None {
						copy(buf, s)
						buf[i] = 'a'
						_, _ = append(out, Wire_Value{tag = .String, str_val = string(buf)})
					}
				}
			}
		}
		return
	}

	// 1. Empty string first if allowed.
	if min_l == 0 {
		_, _ = append(out, Wire_Value{tag = .String, str_val = ""})
	}

	// 2. ddmin chunk removal across granularities 2, 4, 8, 16 (covers 33..64-char ReDoS witnesses too!).
	max_gran := 16 if (is_hang && n > 24) else 8
	for gran := 2; gran <= max_gran && gran <= n; gran *= 2 {
		chunk := n / gran
		if chunk == 0 {
			break
		}
		for c := 0; c < gran; c += 1 {
			start := c * chunk
			end := n if c == gran - 1 else start + chunk
			rem_len := n - (end - start)
			if rem_len < min_l || rem_len == n {
				continue
			}
			buf, err := make([]u8, rem_len, allocator)
			if err == .None {
				copy(buf[:start], s[:start])
				copy(buf[start:], s[end:])
				_, _ = append(out, Wire_Value{tag = .String, str_val = string(buf)})
			}
			if len(out) >= 32 {
				break
			}
		}
	}

	// 3. Single-character deletion (up to 64 chars for hangs so ReDoS pump hits exact threshold!).
	single_limit := 64 if is_hang else 32
	if n <= single_limit && n - 1 >= min_l {
		if b1, e1 := strings.clone(s[1:], allocator); e1 == .None {
			_, _ = append(out, Wire_Value{tag = .String, str_val = b1})
		}
		if b2, e2 := strings.clone(s[:n - 1], allocator); e2 == .None {
			_, _ = append(out, Wire_Value{tag = .String, str_val = b2})
		}
		if !is_hang {
			for i := 1; i < n - 1 && len(out) < 40; i += 1 {
				buf, err := make([]u8, n - 1, allocator)
				if err == .None {
					copy(buf[:i], s[:i])
					copy(buf[i:], s[i + 1:])
					_, _ = append(out, Wire_Value{tag = .String, str_val = string(buf)})
				}
			}
		}
	}

	// 4. Character simplification toward 'a'.
	if !is_hang && n <= 24 {
		for i := 0; i < n && len(out) < 46; i += 1 {
			if s[i] != 'a' && s[i] != '0' {
				buf, err := make([]u8, n, allocator)
				if err == .None {
					copy(buf, s)
					buf[i] = 'a'
					_, _ = append(out, Wire_Value{tag = .String, str_val = string(buf)})
				}
			}
		}
	}
}

@(private = "file")
_shrink_bytes :: proc(b: []u8, schema: ^Fuzz_Schema, out: ^[dynamic]Wire_Value, allocator: mem.Allocator) {
	min_l, _ := _effective_str_bounds(schema)
	n := len(b)
	if n <= min_l {
		return
	}
	if min_l == 0 {
		_, _ = append(out, Wire_Value{tag = .Bytes})
	}
	if n >= 2 {
		half := n / 2
		if half >= min_l {
			c1, e1 := make([]u8, half, allocator)
			if e1 == .None {
				copy(c1, b[:half])
				_, _ = append(out, Wire_Value{tag = .Bytes, bytes_val = c1})
			}
			c2, e2 := make([]u8, n - half, allocator)
			if e2 == .None {
				copy(c2, b[half:])
				_, _ = append(out, Wire_Value{tag = .Bytes, bytes_val = c2})
			}
		}
	}
	if n - 1 >= min_l {
		c3, e3 := make([]u8, n - 1, allocator)
		if e3 == .None {
			copy(c3, b[:n - 1])
			_, _ = append(out, Wire_Value{tag = .Bytes, bytes_val = c3})
		}
	}
}

@(private = "file")
_shrink_array :: proc(
	v: Wire_Value,
	schema: ^Fuzz_Schema,
	out: ^[dynamic]Wire_Value,
	is_hang: bool,
	depth: int,
	allocator: mem.Allocator,
) {
	n := len(v.elems)
	is_tuple := schema != nil && schema.kind == .Tuple
	min_l, _ := _effective_arr_bounds(schema)

	if !is_tuple && n > min_l {
		if min_l == 0 {
			_, _ = append(out, Wire_Value{tag = v.tag})
		}
		if n >= 2 && n / 2 >= min_l {
			half := n / 2
			if left, err := wire_clone_args(v.elems[:half], allocator); err == .None {
				_, _ = append(out, Wire_Value{tag = v.tag, elems = left})
			}
			if right, err := wire_clone_args(v.elems[half:], allocator); err == .None {
				_, _ = append(out, Wire_Value{tag = v.tag, elems = right})
			}
		}
		for i := 0; i < n && len(out) < 28; i += 1 {
			if n - 1 < min_l {
				break
			}
			reduced, err := make([]Wire_Value, n - 1, allocator)
			if err != .None {
				break
			}
			w := 0
			ok_all := true
			for j in 0 ..< n {
				if j == i {
					continue
				}
				cl, cerr := wire_clone_value(v.elems[j], allocator)
				if cerr != .None {
					ok_all = false
					break
				}
				reduced[w] = cl
				w += 1
			}
			if ok_all {
				_, _ = append(out, Wire_Value{tag = v.tag, elems = reduced})
			} else {
				for k in 0 ..< w {
					wire_destroy_value(&reduced[k], allocator)
				}
				delete(reduced, allocator)
			}
		}
	}

	for i := 0; i < n && len(out) < 44; i += 1 {
		es: ^Fuzz_Schema = nil
		if is_tuple && i < len(schema.variants) {
			es = schema.variants[i]
		} else if schema != nil {
			es = schema.elem
		}
		sub, _ := make([dynamic]Wire_Value, 0, 8, allocator)
		_collect_value_shrinks(v.elems[i], es, &sub, is_hang, depth + 1, allocator)
		for sv in sub {
			if len(out) >= 44 {
				tmp := sv
				wire_destroy_value(&tmp, allocator)
				continue
			}
			cloned, cerr := wire_clone_args(v.elems, allocator)
			if cerr == .None {
				wire_destroy_value(&cloned[i], allocator)
				cloned[i] = sv
				_, _ = append(out, Wire_Value{tag = v.tag, elems = cloned})
			} else {
				tmp := sv
				wire_destroy_value(&tmp, allocator)
			}
		}
		delete(sub)
	}
}

@(private = "file")
_shrink_object :: proc(
	v: Wire_Value,
	schema: ^Fuzz_Schema,
	out: ^[dynamic]Wire_Value,
	is_hang: bool,
	depth: int,
	allocator: mem.Allocator,
) {
	n := len(v.props)
	if n == 0 {
		return
	}
	is_fixed := schema != nil && schema.kind == .Object && len(schema.fields) > 0

	if !is_fixed {
		_, _ = append(out, Wire_Value{tag = .Object})
	}
	for i := 0; i < n && len(out) < 28; i += 1 {
		can_drop := !is_fixed
		if is_fixed {
			// Allow dropping optional declared fields AND any extra non-declared properties (like injected "__proto__").
			is_required := false
			for f in schema.fields {
				if f.name == v.props[i].key {
					is_required = !f.optional
					break
				}
			}
			can_drop = !is_required
		}
		if !can_drop {
			continue
		}
		if n == 1 {
			_, _ = append(out, Wire_Value{tag = .Object})
			continue
		}
		reduced, err := make([]Wire_Obj_Prop, n - 1, allocator)
		if err != .None {
			break
		}
		w := 0
		for j in 0 ..< n {
			if j == i {
				continue
			}
			kc, _ := strings.clone(v.props[j].key, allocator)
			vc, _ := wire_clone_value(v.props[j].val, allocator)
			reduced[w] = Wire_Obj_Prop{key = kc, val = vc}
			w += 1
		}
		_, _ = append(out, Wire_Value{tag = .Object, props = reduced})
	}

	for i := 0; i < n && len(out) < 44; i += 1 {
		fs: ^Fuzz_Schema = nil
		if is_fixed {
			for f in schema.fields {
				if f.name == v.props[i].key {
					fs = f.schema
					break
				}
			}
		} else if schema != nil {
			fs = schema.val_schema
		}
		sub, _ := make([dynamic]Wire_Value, 0, 8, allocator)
		_collect_value_shrinks(v.props[i].val, fs, &sub, is_hang, depth + 1, allocator)
		for sv in sub {
			if len(out) >= 44 {
				tmp := sv
				wire_destroy_value(&tmp, allocator)
				continue
			}
			cl_obj, cerr := wire_clone_value(v, allocator)
			if cerr == .None {
				wire_destroy_value(&cl_obj.props[i].val, allocator)
				cl_obj.props[i].val = sv
				_, _ = append(out, cl_obj)
			} else {
				tmp := sv
				wire_destroy_value(&tmp, allocator)
			}
		}
		delete(sub)
	}
}

@(private = "file")
_shrink_map :: proc(
	v: Wire_Value,
	schema: ^Fuzz_Schema,
	out: ^[dynamic]Wire_Value,
	is_hang: bool,
	depth: int,
	allocator: mem.Allocator,
) {
	n := len(v.entries)
	if n == 0 {
		return
	}
	_, _ = append(out, Wire_Value{tag = .Map})
	for i := 0; i < n && len(out) < 20; i += 1 {
		if n == 1 {
			continue
		}
		reduced, err := make([]Wire_Map_Entry, n - 1, allocator)
		if err != .None {
			break
		}
		w := 0
		for j in 0 ..< n {
			if j == i {
				continue
			}
			kc, _ := wire_clone_value(v.entries[j].key, allocator)
			vc, _ := wire_clone_value(v.entries[j].val, allocator)
			reduced[w] = Wire_Map_Entry{key = kc, val = vc}
			w += 1
		}
		_, _ = append(out, Wire_Value{tag = .Map, entries = reduced})
	}
	vs := schema.val_schema if schema != nil else nil
	for i := 0; i < n && len(out) < 40; i += 1 {
		sub, _ := make([dynamic]Wire_Value, 0, 6, allocator)
		_collect_value_shrinks(v.entries[i].val, vs, &sub, is_hang, depth + 1, allocator)
		for sv in sub {
			cl_map, cerr := wire_clone_value(v, allocator)
			if cerr == .None {
				wire_destroy_value(&cl_map.entries[i].val, allocator)
				cl_map.entries[i].val = sv
				_, _ = append(out, cl_map)
			} else {
				tmp := sv
				wire_destroy_value(&tmp, allocator)
			}
		}
		delete(sub)
	}
}
