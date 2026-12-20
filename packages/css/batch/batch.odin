#+vet explicit-allocators
package css_batch

import "core:mem"
import "core:os"
import "core:slice"
import "core:sync"
import "core:thread"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_parser "mimir_css:parser"
import css_semantic "mimir_css:semantic"
import css_syntax "mimir_css:syntax"

// Upper bound on worker threads spawned by a single run_batch invocation.
MAX_WORKERS :: 64

// Fallback worker count when os.get_processor_core_count() cannot determine core count.
DEFAULT_FALLBACK_WORKERS :: 4

// Initial VM reservation for each worker's persistent output arena (results + escaping diags).
@(private = "file")
WORKER_OUT_ARENA_RESERVE :: 256 * mem.Kilobyte

// Single in-memory CSS source unit passed to run_batch.
Batch_File_Input :: struct {
	path:    string,
	text:    string,
	id:      sp.Source_Id,
	options: css_syntax.Css_Source_Options,
}

// Per-file parse and optional semantic metrics returned in input order inside Batch_Summary.results.
// `path` borrows Batch_File_Input.path (zero-copy).
// `rule_count` holds semantic rule count when run_semantic is true, or top-level sheet item count when parse-only.
Batch_File_Result :: struct {
	path:            string,
	source_id:       sp.Source_Id,
	rule_count:      u32,
	node_count:      u32,
	var_ref_count:   u32,
	diag_count:      u32,
	has_errors:      bool,
	has_fatal_error: bool,
	oom_hit:         bool,
}

// Optional per-file callback invoked on the worker thread BEFORE its file arena is reset.
// `sem_res` is nil when run_semantic == false or when parsing hit a fatal error / OOM.
File_Callback :: #type proc(
	input: ^Batch_File_Input,
	parse_res: ^css_parser.Parse_Result,
	sem_res: ^css_semantic.Semantic_Result,
	user_data: rawptr,
)

// Configuration for run_batch; zero value {} auto-detects core count, runs parse-only,
// uses Growing_VM per-worker arenas, and skips global diagnostic cloning.
Batch_Options :: struct {
	num_workers:         int,
	parse_opts:          css_parser.Css_Parse_Options,
	semantic_opts:       css_semantic.Css_Semantic_Options,
	run_semantic:        bool,
	worker_arena_bytes:  int,
	collect_diagnostics: bool,
	file_callback:       File_Callback,
	user_data:           rawptr,
}

// Complete output of run_batch. Always release with destroy_summary(&summary, allocator).
Batch_Summary :: struct {
	files_total:        u64,
	bytes_total:        u64,
	rules_total:        u64,
	nodes_total:        u64,
	errors_total:       u64,
	fatal_errors_total: u64,
	oom_files:          u64,
	results:            []Batch_File_Result,
	diags:              []diag.Diagnostic,
}

// Worker-local tagged per-file result so workers never write to shared slices in the hot loop.
@(private = "file")
_Indexed_Result :: struct {
	file_index: int,
	result:     Batch_File_Result,
}

// Worker-local tagged diagnostic preserving deterministic input index and emission order.
@(private = "file")
_Indexed_Diag :: struct {
	file_index: int,
	diag_index: u32,
	diag:       diag.Diagnostic,
}

// Cache-line isolated worker state owning a persistent per-file VM arena and output arena.
// Initialized inside the worker thread for NUMA first-touch with zero shared mutable state in the hot loop.
@(private)
Worker_Slot :: struct #align(64) {
	shared:             ^_Shared_State,
	worker_id:          int,
	file_arena:         arena.Arena,
	out_arena:          arena.Arena,
	local_results:      [dynamic]_Indexed_Result,
	local_diags:        [dynamic]_Indexed_Diag,
	files_processed:    u64,
	bytes_processed:    u64,
	rules_total:        u64,
	nodes_total:        u64,
	errors_total:       u64,
	fatal_errors_total: u64,
	oom_files:          u64,
	out_arena_init:     bool,
	file_arena_failed:  bool,
	out_arena_failed:   bool,
}

#assert(align_of(Worker_Slot) == 64)
#assert(size_of(Worker_Slot) % 64 == 0)

@(private)
_Atomic_Cursor :: struct #align(64) {
	next_idx: int,
}

#assert(align_of(_Atomic_Cursor) == 64)

@(private)
_Shared_State :: struct {
	files:        []Batch_File_Input,
	opts:         Batch_Options,
	worker_count: int,
	cursor:       _Atomic_Cursor,
}

// Execute parallel CSS parsing (and optional semantic analysis) across files using per-worker
// persistent VM arenas and lock-free atomic work stealing.
// Results are returned in exact input order; collected diagnostics are deterministically sorted
// by input file index, then canonical span order.
@(require_results)
run_batch :: proc(
	files: []Batch_File_Input,
	opts: Batch_Options = {},
	allocator: mem.Allocator = context.allocator,
) -> (
	Batch_Summary,
	mem.Allocator_Error,
) {
	if len(files) == 0 {
		return {}, .None
	}

	worker_count := _resolve_worker_count(opts.num_workers, len(files))

	shared := _Shared_State{
		files        = files,
		opts         = opts,
		worker_count = worker_count,
	}

	slots, slots_err := make([]Worker_Slot, worker_count, allocator)
	if slots_err != .None {
		return {}, slots_err
	}
	defer delete(slots, allocator)

	for i in 0 ..< worker_count {
		slots[i].shared = &shared
		slots[i].worker_id = i
	}

	// Ensure all worker persistent output arenas are released on every exit path after join.
	defer {
		for i in 0 ..< worker_count {
			if slots[i].out_arena_init {
				arena.destroy(&slots[i].out_arena)
				slots[i].out_arena_init = false
			}
		}
	}

	if worker_count == 1 {
		_worker_entry(&slots[0])
	} else {
		spawn_count := worker_count - 1
		threads, threads_err := make([]^thread.Thread, spawn_count, allocator)
		if threads_err != .None {
			// Fallback cleanly to single-threaded execution on allocator failure.
			shared.worker_count = 1
			_worker_entry(&slots[0])
			worker_count = 1
		} else {
			defer delete(threads, allocator)

			for i in 0 ..< spawn_count {
				threads[i] = thread.create_and_start_with_data(&slots[i + 1], _worker_entry)
			}

			// Worker 0 executes directly on the calling thread to avoid 1 extra thread spawn/join.
			_worker_entry(&slots[0])

			for t in threads {
				if t != nil {
					thread.join(t)
					thread.destroy(t)
				}
			}
		}
	}

	// Check for fatal worker-side output arena failure before constructing summary.
	for i in 0 ..< worker_count {
		if slots[i].out_arena_failed {
			return {}, .Out_Of_Memory
		}
	}

	summary: Batch_Summary
	ok := false
	defer if !ok {
		destroy_summary(&summary, allocator)
	}

	results, res_err := make([]Batch_File_Result, len(files), allocator)
	if res_err != .None {
		return {}, res_err
	}
	summary.results = results

	total_diags := 0
	for i in 0 ..< worker_count {
		slot := &slots[i]
		summary.files_total += slot.files_processed
		summary.bytes_total += slot.bytes_processed
		summary.rules_total += slot.rules_total
		summary.nodes_total += slot.nodes_total
		summary.errors_total += slot.errors_total
		summary.fatal_errors_total += slot.fatal_errors_total
		summary.oom_files += slot.oom_files

		for entry in slot.local_results {
			summary.results[entry.file_index] = entry.result
		}
		total_diags += len(slot.local_diags)
	}

	// If every worker failed file_arena initialization, no files could be processed.
	if summary.files_total < u64(len(files)) {
		return {}, .Out_Of_Memory
	}

	if opts.collect_diagnostics && total_diags > 0 {
		merged, merge_err := make([dynamic]_Indexed_Diag, 0, total_diags, allocator)
		if merge_err != .None {
			return {}, merge_err
		}
		defer delete(merged)

		for i in 0 ..< worker_count {
			if len(slots[i].local_diags) > 0 {
				_, app_err := append(&merged, ..slots[i].local_diags[:])
				if app_err != .None {
					return {}, app_err
				}
			}
		}

		slice.sort_by(merged[:], _indexed_diag_less)

		out_diags, diags_err := make([]diag.Diagnostic, len(merged), allocator)
		if diags_err != .None {
			return {}, diags_err
		}
		summary.diags = out_diags

		for &entry, i in merged {
			cloned, clone_err := diag.diag_clone(&entry.diag, allocator)
			if clone_err != .None {
				return {}, clone_err
			}
			summary.diags[i] = cloned
		}
	}

	ok = true
	return summary, .None
}

// Release all memory owned by summary (results slice and deep-cloned diagnostics) and zero summary^.
destroy_summary :: proc(summary: ^Batch_Summary, allocator: mem.Allocator = context.allocator) {
	if summary == nil {
		return
	}
	if allocator.procedure != nil {
		if summary.diags != nil {
			for &d in summary.diags {
				diag.diag_destroy_cloned(&d, allocator)
			}
			delete(summary.diags, allocator)
		}
		if summary.results != nil {
			delete(summary.results, allocator)
		}
	}
	summary^ = {}
}

// --- Internal helpers ---

@(private = "file", require_results)
_resolve_worker_count :: proc(requested: int, file_count: int) -> int {
	n := requested
	if n <= 0 {
		n = os.get_processor_core_count()
		if n <= 0 {
			n = DEFAULT_FALLBACK_WORKERS
		}
	}
	if n > MAX_WORKERS {
		n = MAX_WORKERS
	}
	if n > file_count {
		n = file_count
	}
	return max(n, 1)
}

@(private = "file", require_results)
_worker_file_arena_opts :: proc "contextless" (worker_arena_bytes: int) -> arena.Arena_Options {
	if worker_arena_bytes > 0 {
		cap_bytes := uint(worker_arena_bytes)
		return arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = cap_bytes,
			commit_size  = min(cap_bytes, arena.DEFAULT_STATIC_COMMIT),
		}
	}
	return arena.Arena_Options{
		mode = .Growing_VM,
	}
}

@(private = "file")
_worker_entry :: proc(data: rawptr) {
	slot := (^Worker_Slot)(data)
	shared := slot.shared
	n := len(shared.files)

	// Initialize per-worker arenas inside the worker thread for NUMA first-touch locality.
	file_arena_opts := _worker_file_arena_opts(shared.opts.worker_arena_bytes)
	if arena.init(&slot.file_arena, file_arena_opts) != nil {
		slot.file_arena_failed = true
		return
	}
	defer arena.destroy(&slot.file_arena)

	if arena.init(&slot.out_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = WORKER_OUT_ARENA_RESERVE,
	}) != nil {
		slot.out_arena_failed = true
		return
	}
	slot.out_arena_init = true

	out_alloc := arena.allocator(&slot.out_arena)
	init_cap := max(n / max(shared.worker_count, 1) + 16, 16)
	res_buf, res_err := make([dynamic]_Indexed_Result, 0, init_cap, out_alloc)
	if res_err != .None {
		slot.out_arena_failed = true
		return
	}
	slot.local_results = res_buf
	slot.local_diags.allocator = out_alloc

	run_sem := shared.opts.run_semantic
	collect_diags := shared.opts.collect_diagnostics
	base_parse_opts := shared.opts.parse_opts
	sem_opts := shared.opts.semantic_opts
	cb := shared.opts.file_callback
	ud := shared.opts.user_data

	for {
		idx := sync.atomic_add(&shared.cursor.next_idx, 1)
		if idx >= n {
			break
		}

		inp := shared.files[idx]
		sf, sf_err := source.from_string(inp.id, inp.path, inp.text, {})
		if sf_err != nil {
			file_res := Batch_File_Result{
				path            = inp.path,
				source_id       = inp.id,
				has_errors      = true,
				has_fatal_error = true,
			}
			slot.files_processed += 1
			slot.bytes_processed += u64(len(inp.text))
			slot.errors_total += 1
			slot.fatal_errors_total += 1
			if !_worker_push_result(slot, idx, file_res) {
				slot.out_arena_failed = true
				return
			}
			continue
		}

		file_bag: diag.Diag_Bag
		_ = diag.bag_init(&file_bag, {}, arena.allocator(&slot.file_arena))

		file_parse_opts := base_parse_opts
		if inp.options.embedding != .Stylesheet {
			file_parse_opts.source_opts.embedding = inp.options.embedding
		}
		file_parse_opts.source_opts.dialects += inp.options.dialects

		parse_res := css_parser.parse(&slot.file_arena, &sf, &file_bag, file_parse_opts)

		sem_res: css_semantic.Semantic_Result
		sem_ptr: ^css_semantic.Semantic_Result
		if run_sem && !parse_res.has_fatal_error && !parse_res.oom_hit && parse_res.sheet != nil {
			sem_res = css_semantic.analyze(&slot.file_arena, parse_res.sheet, &sf, &file_bag, sem_opts)
			sem_ptr = &sem_res
		}

		file_oom := parse_res.oom_hit || sem_res.oom_hit
		file_has_err := parse_res.has_errors || sem_res.has_errors || diag.bag_has_errors(&file_bag) || file_oom
		file_has_fatal := parse_res.has_fatal_error || diag.bag_has_fatal(&file_bag) || file_oom

		node_count: u32
		if parse_res.sheet != nil {
			node_count = parse_res.sheet.node_count
		}

		rule_count: u32
		var_ref_count: u32
		if sem_ptr != nil && sem_ptr.sem != nil {
			rule_count = css_semantic.rule_count(sem_ptr.sem)
			var_ref_count = css_semantic.var_ref_count(sem_ptr.sem)
		} else if !run_sem && parse_res.sheet != nil {
			rule_count = u32(len(parse_res.sheet.items))
		}

		file_res := Batch_File_Result{
			path            = inp.path,
			source_id       = inp.id,
			rule_count      = rule_count,
			node_count      = node_count,
			var_ref_count   = var_ref_count,
			diag_count      = u32(len(file_bag.items)),
			has_errors      = file_has_err,
			has_fatal_error = file_has_fatal,
			oom_hit         = file_oom,
		}

		slot.files_processed += 1
		slot.bytes_processed += u64(len(inp.text))
		slot.rules_total += u64(rule_count)
		slot.nodes_total += u64(node_count)
		if file_bag.error_count > 0 {
			slot.errors_total += u64(file_bag.error_count)
		} else if file_has_err {
			slot.errors_total += 1
		}
		if file_has_fatal {
			slot.fatal_errors_total += 1
		}
		if file_oom {
			slot.oom_files += 1
		}

		if cb != nil {
			cb(&inp, &parse_res, sem_ptr, ud)
		}

		if !_worker_push_result(slot, idx, file_res) {
			slot.out_arena_failed = true
			source.destroy(&sf)
			arena.reset(&slot.file_arena)
			return
		}

		// Clone escaping diagnostics into the worker's persistent out_arena BEFORE arena.reset().
		if collect_diags && len(file_bag.items) > 0 {
			if !_worker_collect_diags(slot, idx, &file_bag) {
				slot.out_arena_failed = true
				source.destroy(&sf)
				arena.reset(&slot.file_arena)
				return
			}
		}

		source.destroy(&sf)
		arena.reset(&slot.file_arena)
	}
}

@(private = "file", require_results)
_worker_push_result :: #force_inline proc(
	slot: ^Worker_Slot,
	file_index: int,
	res: Batch_File_Result,
) -> bool {
	_, err := append(&slot.local_results, _Indexed_Result{
		file_index = file_index,
		result     = res,
	})
	return err == .None
}

@(private = "file", cold, require_results)
_worker_collect_diags :: proc(
	slot: ^Worker_Slot,
	file_index: int,
	file_bag: ^diag.Diag_Bag,
) -> bool {
	out_alloc := arena.allocator(&slot.out_arena)
	for &item, j in file_bag.items {
		cloned, clone_err := diag.diag_clone(&item, out_alloc)
		if clone_err != .None {
			return false
		}
		_, app_err := append(&slot.local_diags, _Indexed_Diag{
			file_index = file_index,
			diag_index = u32(j),
			diag       = cloned,
		})
		if app_err != .None {
			return false
		}
	}
	return true
}

@(private = "file")
_indexed_diag_less :: proc(a, b: _Indexed_Diag) -> bool {
	if a.file_index != b.file_index {
		return a.file_index < b.file_index
	}
	if a.diag.span.start != b.diag.span.start {
		return a.diag.span.start < b.diag.span.start
	}
	if a.diag.span.end != b.diag.span.end {
		return a.diag.span.end < b.diag.span.end
	}
	if a.diag.severity != b.diag.severity {
		return a.diag.severity < b.diag.severity
	}
	if a.diag.code != b.diag.code {
		return a.diag.code < b.diag.code
	}
	if a.diag.tag != b.diag.tag {
		return a.diag.tag < b.diag.tag
	}
	return a.diag_index < b.diag_index
}
