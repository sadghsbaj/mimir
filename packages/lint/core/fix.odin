#+vet explicit-allocators
package lint_core

import "core:hash/xxhash"
import "core:mem"
import "core:slice"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"

// Auto-fix eligibility policy.
Fix_Mode :: enum u8 {
	None,
	Safe_Only,
	Include_Suggestions,
}

// Maximum multi-pass convergence iterations before halting.
MAX_FIX_PASSES :: 10

// Callback invoked on each fix iteration; returns syntax error count for regression guarding.
Lint_Fix_Callback :: #type proc(src: string, user_data: rawptr, bag: ^diag.Diag_Bag) -> (syntax_errors: int)

// Result of run_fix_loop.
// Ownership: when changed == true and len(output) > 0, output is allocated on alloc and owned by the caller.
// When changed == false, output borrows initial_src (no allocation).
Fix_Pass_Result :: struct {
	output:                       string,
	edits_applied:                int,
	passes_run:                   int,
	changed:                      bool,
	stopped_on_cycle:             bool,
	stopped_on_syntax_regression: bool,
}

@(private = "file")
Candidate_Fix :: struct {
	edits:      []diag.Fix_Edit,
	min_start:  u32,
	min_end:    u32,
	diag_index: int,
}

// Collect sorted, non-overlapping, atomically validated source.Text_Edit entries from diags
// according to mode. Multi-edit fixes are accepted or rejected atomically.
// Returned slice is allocated on alloc (nil if no edits apply).
@(require_results)
collect_applicable_edits :: proc(
	diags: []diag.Diagnostic,
	mode: Fix_Mode,
	alloc := context.allocator,
	src_len: u32 = sp.MAX_SOURCE_LEN,
	base_offset: u32 = 0,
	src: string = "",
) -> []source.Text_Edit {
	if mode == .None || len(diags) == 0 {
		return nil
	}

	candidates, c_err := make([dynamic]Candidate_Fix, 0, min(len(diags), 32), alloc)
	if c_err != .None {
		return nil
	}
	defer delete(candidates)

	for &d, idx in diags {
		safety, has_fix := diag.diag_fix_safety(&d)
		if !has_fix {
			continue
		}
		if mode == .Safe_Only && safety != .Safe {
			continue
		}
		if mode == .Include_Suggestions && safety == .Dangerous {
			continue
		}
		edits := diag.diag_fix_edits(&d)
		if len(edits) == 0 {
			continue
		}
		min_s, min_e, valid := validate_fix_group(edits, src_len, base_offset, src)
		if !valid {
			continue
		}
		_, app_err := append(
			&candidates,
			Candidate_Fix{
				edits      = edits,
				min_start  = min_s,
				min_end    = min_e,
				diag_index = idx,
			},
		)
		if app_err != .None {
			return nil
		}
	}

	if len(candidates) == 0 {
		return nil
	}

	slice.sort_by(candidates[:], candidate_fix_less)

	accepted, a_err := make([dynamic]source.Text_Edit, 0, len(candidates), alloc)
	if a_err != .None {
		return nil
	}

	for cand in candidates {
		if group_conflicts_with_accepted(cand.edits, accepted[:]) {
			continue
		}
		for ed in cand.edits {
			_, app_err := append(&accepted, ed)
			if app_err != .None {
				delete(accepted)
				return nil
			}
		}
	}

	if len(accepted) == 0 {
		delete(accepted)
		return nil
	}

	slice.sort_by(accepted[:], text_edit_less)
	return accepted[:]
}

// Run a bounded multi-pass auto-fix loop (up to MAX_FIX_PASSES) with cycle detection and
// syntax-regression rollback.
// Ownership: when changed == true and len(output) > 0, output is allocated on alloc; when
// changed == false, output borrows initial_src.
@(require_results)
run_fix_loop :: proc(
	initial_src: string,
	mode: Fix_Mode,
	lint_cb: Lint_Fix_Callback,
	user_data: rawptr,
	alloc := context.allocator,
	scratch_arena: ^arena.Arena = nil,
) -> Fix_Pass_Result {
	if mode == .None || lint_cb == nil || uint(len(initial_src)) > uint(sp.MAX_SOURCE_LEN) {
		return Fix_Pass_Result{output = initial_src}
	}

	use_scratch := scratch_arena != nil && alloc.data != rawptr(scratch_arena)
	work_alloc := alloc
	tmp: arena.Temp
	if use_scratch {
		tmp = arena.temp_begin(scratch_arena)
		work_alloc = arena.allocator(scratch_arena)
	}
	defer if use_scratch {
		arena.temp_end(tmp)
	}

	bag: diag.Diag_Bag
	if init_err := diag.bag_init(&bag, {unlimited = true}, work_alloc); init_err != .None {
		return Fix_Pass_Result{output = initial_src}
	}
	defer if !use_scratch {
		diag.bag_destroy(&bag)
	} else {
		diag.bag_reset(&bag)
	}

	seen_hashes: [MAX_FIX_PASSES + 1]u64 = ---
	seen_hashes[0] = _hash_src(initial_src)
	seen_count := 1

	current_src := initial_src
	current_owned := false
	baseline_syntax_errors := lint_cb(current_src, user_data, &bag)

	res := Fix_Pass_Result{
		output = initial_src,
	}

	for _ in 0 ..< MAX_FIX_PASSES {
		edits := collect_applicable_edits(bag.items[:], mode, work_alloc, u32(len(current_src)), 0, current_src)
		if len(edits) == 0 {
			break
		}
		edit_count := len(edits)

		next_src, edit_err := source.apply_edits(current_src, edits, alloc)
		if !use_scratch {
			delete(edits, work_alloc)
		}
		if edit_err != nil {
			break
		}

		if next_src == current_src {
			free_owned_string(next_src, alloc)
			break
		}

		next_hash := _hash_src(next_src)
		is_cycle := false
		for h in seen_hashes[:seen_count] {
			if h == next_hash {
				is_cycle = true
				break
			}
		}
		if is_cycle {
			free_owned_string(next_src, alloc)
			res.stopped_on_cycle = true
			break
		}

		// Verify next_src via lint_cb for syntax regressions and collect next pass diagnostics.
		diag.bag_reset(&bag)
		next_syntax_errors := lint_cb(next_src, user_data, &bag)
		if next_syntax_errors > baseline_syntax_errors {
			free_owned_string(next_src, alloc)
			res.stopped_on_syntax_regression = true
			break
		}
		if next_syntax_errors < baseline_syntax_errors {
			baseline_syntax_errors = next_syntax_errors
		}

		if current_owned {
			free_owned_string(current_src, alloc)
		}
		current_src = next_src
		current_owned = true
		seen_hashes[seen_count] = next_hash
		seen_count += 1

		res.changed = true
		res.edits_applied += edit_count
		res.passes_run += 1
		res.output = current_src
	}

	return res
}

// --- Internal helpers ---

@(private = "file")
validate_fix_group :: proc "contextless" (
	edits: []diag.Fix_Edit,
	src_len: u32,
	base_offset: u32,
	src: string = "",
) -> (min_start: u32, min_end: u32, ok: bool) {
	if len(edits) == 0 {
		return 0, 0, false
	}
	min_s := max(u32)
	min_e := max(u32)
	for ed, i in edits {
		if !sp.is_valid(ed.span) {
			return 0, 0, false
		}
		local, unshift_ok := sp.unshift(ed.span, base_offset)
		if !unshift_ok || local.end > src_len {
			return 0, 0, false
		}
		if len(src) > 0 {
			if !_is_utf8_codepoint_boundary(src, local.start) || !_is_utf8_codepoint_boundary(src, local.end) {
				return 0, 0, false
			}
		}
		if ed.span.start < min_s || (ed.span.start == min_s && ed.span.end < min_e) {
			min_s = ed.span.start
			min_e = ed.span.end
		}
		// Reject internally overlapping multi-edit groups.
		for j in 0 ..< i {
			if edits_conflict(edits[j].span, ed.span) {
				return 0, 0, false
			}
		}
	}
	return min_s, min_e, true
}

@(private = "file", require_results)
_is_utf8_codepoint_boundary :: #force_inline proc "contextless" (src: string, off: u32) -> bool {
	idx := int(off)
	if idx < 0 || idx > len(src) {
		return false
	}
	if idx == 0 || idx == len(src) {
		return true
	}
	#no_bounds_check return (src[idx] & 0xC0) != 0x80
}

@(private = "file")
group_conflicts_with_accepted :: proc "contextless" (
	group: []diag.Fix_Edit,
	accepted: []source.Text_Edit,
) -> bool {
	for ed in group {
		for acc in accepted {
			if edits_conflict(ed.span, acc.span) {
				return true
			}
		}
	}
	return false
}

// Two valid spans conflict iff they strictly overlap or are duplicate zero-width insertions at the same offset.
@(private = "file")
edits_conflict :: #force_inline proc "contextless" (a, b: sp.Span) -> bool {
	if a.start < b.end && b.start < a.end {
		return true
	}
	return a.start == a.end && b.start == b.end && a.start == b.start
}

@(private = "file")
candidate_fix_less :: proc(a, b: Candidate_Fix) -> bool {
	if a.min_start != b.min_start {
		return a.min_start < b.min_start
	}
	if a.min_end != b.min_end {
		return a.min_end < b.min_end
	}
	return a.diag_index < b.diag_index
}

@(private = "file")
text_edit_less :: proc(a, b: source.Text_Edit) -> bool {
	if a.span.start != b.span.start {
		return a.span.start < b.span.start
	}
	return a.span.end < b.span.end
}

@(private = "file")
_hash_src :: #force_inline proc(s: string) -> u64 {
	if len(s) == 0 {
		empty: [1]u8
		return xxhash.XXH3_64(empty[:0])
	}
	return xxhash.XXH3_64(transmute([]u8)s)
}

@(private = "file")
free_owned_string :: proc(s: string, alloc: mem.Allocator) {
	if len(s) > 0 {
		delete(s, alloc)
	}
}
