#+vet explicit-allocators
package diag

import "core:mem"
import "core:slice"

// Default upper bound on diagnostics collected in a single Diag_Bag.
DEFAULT_MAX_DIAGNOSTICS :: u32(1024)

// Configuration for Diag_Bag; zero value {} caps at DEFAULT_MAX_DIAGNOSTICS.
Bag_Options :: struct {
	max_diagnostics: u32,
	initial_cap:     u32,
	unlimited:       bool,
}

// Bounded diagnostic sink supporting speculative parser rewind, stable sorting, dedup, and deep-cloned merges.
Diag_Bag :: struct {
	items:               [dynamic]Diagnostic,
	allocator:           mem.Allocator,
	error_count:         u32,
	warning_count:       u32,
	max_diagnostics:     u32,
	unlimited:           bool,
	truncated:           bool,
	owns_cloned_strings: bool,
}

// Initialize b on allocator with opts (zero value {} uses DEFAULT_MAX_DIAGNOSTICS).
@(require_results)
bag_init :: proc(
	b: ^Diag_Bag,
	opts: Bag_Options = {},
	allocator: mem.Allocator = context.allocator,
) -> mem.Allocator_Error {
	if b == nil {
		return .None
	}
	if b.allocator.procedure != nil || cap(b.items) > 0 {
		bag_destroy(b)
	}

	max_diags := opts.max_diagnostics
	if !opts.unlimited && max_diags == 0 {
		max_diags = DEFAULT_MAX_DIAGNOSTICS
	}

	items, err := make([dynamic]Diagnostic, 0, int(opts.initial_cap), allocator)
	if err != .None {
		return err
	}

	b^ = Diag_Bag{
		items           = items,
		allocator       = allocator,
		max_diagnostics = max_diags,
		unlimited       = opts.unlimited,
	}
	return .None
}

// Clear all diagnostics while preserving allocated backing capacity.
bag_reset :: proc(b: ^Diag_Bag) {
	if b == nil {
		return
	}
	if b.owns_cloned_strings {
		for &item in b.items {
			diag_destroy_cloned(&item, b.allocator)
		}
	}
	clear(&b.items)
	b.error_count = 0
	b.warning_count = 0
	b.truncated = false
}

// Release all memory owned by b (including cloned strings/slices if owns_cloned_strings) and zero b.
bag_destroy :: proc(b: ^Diag_Bag) {
	if b == nil {
		return
	}
	if b.owns_cloned_strings {
		for &item in b.items {
			diag_destroy_cloned(&item, b.allocator)
		}
	}
	if b.items != nil || cap(b.items) > 0 {
		delete(b.items)
	}
	b^ = {}
}

// Append d to b if below max_diagnostics; otherwise mark b.truncated = true. Safe no-op if b == nil.
bag_push :: proc(b: ^Diag_Bag, d: Diagnostic) {
	if b == nil {
		return
	}
	if !b.unlimited {
		limit := b.max_diagnostics if b.max_diagnostics > 0 else DEFAULT_MAX_DIAGNOSTICS
		if u32(len(b.items)) >= limit {
			b.truncated = true
			return
		}
	}
	if b.items.allocator.procedure == nil && cap(b.items) == 0 {
		b.truncated = true
		return
	}

	item := d
	if b.owns_cloned_strings {
		cloned, c_err := diag_clone(&item, b.allocator)
		if c_err != .None {
			b.truncated = true
			return
		}
		item = cloned
	}

	_, err := append(&b.items, item)
	if err != .None {
		if b.owns_cloned_strings {
			diag_destroy_cloned(&item, b.allocator)
		}
		b.truncated = true
		return
	}

	#partial switch d.severity {
	case .Error:
		b.error_count += 1
	case .Warning:
		b.warning_count += 1
	}
}

// Rewind b back to checkpoint_len for speculative parser checkpoints, updating counts cleanly.
bag_rewind :: proc(b: ^Diag_Bag, checkpoint_len: int) {
	if b == nil {
		return
	}
	target := max(0, checkpoint_len)
	if target >= len(b.items) {
		return
	}

	for i in target ..< len(b.items) {
		#partial switch b.items[i].severity {
		case .Error:
			if b.error_count > 0 {
				b.error_count -= 1
			}
		case .Warning:
			if b.warning_count > 0 {
				b.warning_count -= 1
			}
		}
		if b.owns_cloned_strings {
			diag_destroy_cloned(&b.items[i], b.allocator)
		}
	}

	resize(&b.items, target)
	if !b.unlimited && b.max_diagnostics > 0 && u32(target) < b.max_diagnostics {
		b.truncated = false
	}
}

// Return true iff b contains at least one .Error diagnostic.
@(require_results)
bag_has_errors :: #force_inline proc "contextless" (b: ^Diag_Bag) -> bool {
	return b != nil && b.error_count > 0
}

// Return true iff b contains any diagnostic marked .Fatal.
@(require_results)
bag_has_fatal :: proc "contextless" (b: ^Diag_Bag) -> bool {
	if b == nil {
		return false
	}
	for d in b.items {
		if .Fatal in d.flags {
			return true
		}
	}
	return false
}

// Stable, in-place, zero-allocation sort by (source_id, span.start, span.end, severity, code, tag, found, expected).
bag_sort :: proc(b: ^Diag_Bag) {
	if b == nil || len(b.items) <= 1 {
		return
	}
	slice.sort_by(b.items[:], diag_less)
}

// Sort and deduplicate identical (source_id, span, code, tag, found, expected) records in-place, updating counts.
bag_sort_and_dedup :: proc(b: ^Diag_Bag) {
	if b == nil || len(b.items) <= 1 {
		return
	}
	bag_sort(b)

	write_idx := 1
	for read_idx in 1 ..< len(b.items) {
		prev := &b.items[write_idx - 1]
		cur := &b.items[read_idx]
		if prev.source_id == cur.source_id &&
			prev.span == cur.span &&
			prev.code == cur.code &&
			prev.tag == cur.tag &&
			prev.found == cur.found &&
			prev.expected == cur.expected {
			if b.owns_cloned_strings {
				diag_destroy_cloned(cur, b.allocator)
			}
			continue
		}
		if write_idx != read_idx {
			b.items[write_idx] = cur^
		}
		write_idx += 1
	}

	if write_idx < len(b.items) {
		resize(&b.items, write_idx)
		bag_recount(b)
	}
}

// Deep-clone all diagnostics from src into dst using dst.allocator so dst outlives src's arena.
@(require_results)
bag_merge_cloned :: proc(dst: ^Diag_Bag, src: ^Diag_Bag) -> mem.Allocator_Error {
	if dst == nil || src == nil {
		return .None
	}
	if src.truncated {
		dst.truncated = true
	}
	if len(src.items) == 0 {
		return .None
	}

	// Ensure any previously borrowed diagnostics in dst are promoted to owned clones before flipping the flag.
	if !dst.owns_cloned_strings && len(dst.items) > 0 {
		for i in 0 ..< len(dst.items) {
			cloned_existing, err := diag_clone(&dst.items[i], dst.allocator)
			if err != .None {
				for j in 0 ..< i {
					diag_destroy_cloned(&dst.items[j], dst.allocator)
				}
				return err
			}
			dst.items[i] = cloned_existing
		}
	}
	dst.owns_cloned_strings = true

	for &item in src.items {
		if !dst.unlimited {
			limit := dst.max_diagnostics if dst.max_diagnostics > 0 else DEFAULT_MAX_DIAGNOSTICS
			if u32(len(dst.items)) >= limit {
				dst.truncated = true
				break
			}
		}

		cloned, clone_err := diag_clone(&item, dst.allocator)
		if clone_err != .None {
			return clone_err
		}

		_, app_err := append(&dst.items, cloned)
		if app_err != .None {
			diag_destroy_cloned(&cloned, dst.allocator)
			return app_err
		}

		#partial switch cloned.severity {
		case .Error:
			dst.error_count += 1
		case .Warning:
			dst.warning_count += 1
		}
	}

	return .None
}

// --- Internal helpers ---

@(private = "file")
diag_less :: proc(a, b: Diagnostic) -> bool {
	if a.source_id != b.source_id {
		return a.source_id < b.source_id
	}
	if a.span.start != b.span.start {
		return a.span.start < b.span.start
	}
	if a.span.end != b.span.end {
		return a.span.end < b.span.end
	}
	if a.severity != b.severity {
		return a.severity < b.severity
	}
	if a.code != b.code {
		return a.code < b.code
	}
	if a.tag != b.tag {
		return a.tag < b.tag
	}
	if a.found != b.found {
		return a.found < b.found
	}
	return a.expected < b.expected
}

@(private = "file")
bag_recount :: proc "contextless" (b: ^Diag_Bag) {
	errs: u32 = 0
	warns: u32 = 0
	for d in b.items {
		#partial switch d.severity {
		case .Error:
			errs += 1
		case .Warning:
			warns += 1
		}
	}
	b.error_count = errs
	b.warning_count = warns
}
