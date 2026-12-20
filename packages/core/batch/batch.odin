#+vet explicit-allocators
package batch

import "core:mem"
import "core:os"
import "core:sync"
import "core:thread"
import "mimir:arena"
import "mimir:diag"
import "mimir:parser"
import "mimir:semantic"
import "mimir:source"
import sp "mimir:span"

// Upper bound on worker threads spawned by a single batch.run invocation.
MAX_WORKERS :: 64

// Fallback worker count when os.get_processor_core_count() cannot determine core count.
DEFAULT_FALLBACK_WORKERS :: 4

// Single in-memory source unit passed to batch.run.
File_Input :: struct {
	path:      string,
	text:      string,
	desc:      source.Source_Descriptor,
	source_id: sp.Source_Id,
}

// Configuration for batch.run; zero value {} auto-detects core count, runs parse-only,
// uses default parser/semantic/arena options directly without option wrapping, and skips global diag cloning.
Batch_Options :: struct {
	num_workers:         int,
	run_semantic:        bool,
	parse_opts:          parser.Parse_Options,
	semantic_opts:       semantic.Semantic_Options,
	arena_opts:          arena.Arena_Options,
	collect_diagnostics: bool,
}

// Optional per-file callback invoked on the worker thread BEFORE its file arena is reset.
// `sem_res` is nil when `Batch_Options.run_semantic == false` or parsing hit a fatal error.
File_Callback :: #type proc(
	worker_id: int,
	file_index: int,
	sf: ^source.Source_File,
	parse_res: ^parser.Parse_Result,
	sem_res: ^semantic.Semantic_Result,
	bag: ^diag.Diag_Bag,
	user_data: rawptr,
)

// Aggregate counters accumulated lock-free across all workers.
Batch_Stats :: struct {
	files_processed: u64,
	bytes_processed: u64,
	total_nodes:     u64,
	total_scopes:    u64,
	total_symbols:   u64,
	error_files:     u64,
	fatal_files:     u64,
}

// Complete output of batch.run. Call result_destroy(&res) when collect_diagnostics == true.
Batch_Result :: struct {
	stats:       Batch_Stats,
	diagnostics: diag.Diag_Bag,
	has_errors:  bool,
}

// Cache-line isolated worker state owning a persistent file arena and optional diagnostic arena.
// Initialized inside the worker thread for NUMA first-touch with zero cross-thread arena contention.
@(private)
Worker_Slot :: struct #align(64) {
	shared:          ^_Shared_State,
	worker_id:       int,
	file_arena:      arena.Arena,
	diag_arena:      arena.Arena,
	collected_diags: diag.Diag_Bag,
	stats:           Batch_Stats,
	diag_arena_init: bool,
	arena_failed:    bool,
}

#assert(align_of(Worker_Slot) == 64)

@(private)
_Atomic_Cursor :: struct #align(64) {
	next_idx: int,
}

#assert(align_of(_Atomic_Cursor) == 64)

@(private)
_Shared_State :: struct {
	inputs:    []File_Input,
	opts:      Batch_Options,
	callback:  File_Callback,
	user_data: rawptr,
	cursor:    _Atomic_Cursor,
}

// Execute parallel JS/TS parsing (and optional semantic analysis) across inputs using per-worker
// persistent arenas and lock-free atomic work stealing. Diagnostics are deterministically sorted
// when opts.collect_diagnostics == true.
@(require_results)
run :: proc(
	inputs: []File_Input,
	opts: Batch_Options = {},
	callback: File_Callback = nil,
	user_data: rawptr = nil,
	allocator: mem.Allocator = context.allocator,
) -> Batch_Result {
	if len(inputs) == 0 {
		return {}
	}

	worker_count := _resolve_worker_count(opts.num_workers, len(inputs))

	shared := _Shared_State{
		inputs    = inputs,
		opts      = opts,
		callback  = callback,
		user_data = user_data,
	}

	slots, slots_err := make([]Worker_Slot, worker_count, allocator)
	if slots_err != .None {
		return Batch_Result{has_errors = true}
	}
	defer delete(slots, allocator)

	for i in 0 ..< worker_count {
		slots[i].shared = &shared
		slots[i].worker_id = i
	}

	if worker_count == 1 {
		_worker_entry(&slots[0])
	} else {
		spawn_count := worker_count - 1
		threads, threads_err := make([]^thread.Thread, spawn_count, allocator)
		if threads_err != .None {
			// Fallback cleanly to single-threaded execution on allocator failure.
			_worker_entry(&slots[0])
			worker_count = 1
		} else {
			defer delete(threads, allocator)

			for i in 0 ..< spawn_count {
				threads[i] = thread.create_and_start_with_data(&slots[i + 1], _worker_entry)
			}

			// Worker 0 executes directly on the calling thread to eliminate 1 thread spawn/join.
			_worker_entry(&slots[0])

			for t in threads {
				if t != nil {
					thread.join(t)
					thread.destroy(t)
				}
			}
		}
	}

	res: Batch_Result
	if opts.collect_diagnostics {
		_ = diag.bag_init(&res.diagnostics, diag.Bag_Options{unlimited = true}, allocator)
	}

	for i in 0 ..< worker_count {
		slot := &slots[i]
		res.stats.files_processed += slot.stats.files_processed
		res.stats.bytes_processed += slot.stats.bytes_processed
		res.stats.total_nodes += slot.stats.total_nodes
		res.stats.total_scopes += slot.stats.total_scopes
		res.stats.total_symbols += slot.stats.total_symbols
		res.stats.error_files += slot.stats.error_files
		res.stats.fatal_files += slot.stats.fatal_files

		if slot.diag_arena_init {
			if opts.collect_diagnostics {
				_ = diag.bag_merge_cloned(&res.diagnostics, &slot.collected_diags)
			}
			arena.destroy(&slot.diag_arena)
			slot.diag_arena_init = false
		}
		if slot.arena_failed {
			res.has_errors = true
		}
	}

	if opts.collect_diagnostics {
		diag.bag_sort(&res.diagnostics)
	}
	res.has_errors = res.has_errors || res.stats.error_files > 0 || diag.bag_has_errors(&res.diagnostics)
	return res
}

// Release all memory owned by res (including cloned diagnostics) and zero res^.
result_destroy :: proc(res: ^Batch_Result) {
	if res == nil {
		return
	}
	diag.bag_destroy(&res.diagnostics)
	res^ = {}
}

// --- Internal helpers ---

@(private = "file", require_results)
_resolve_worker_count :: proc(requested: int, input_count: int) -> int {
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
	if n > input_count {
		n = input_count
	}
	return max(n, 1)
}

@(private = "file")
_worker_entry :: proc(data: rawptr) {
	slot := (^Worker_Slot)(data)
	shared := slot.shared
	n := len(shared.inputs)

	// Initialize per-worker arena inside the worker thread for NUMA first-touch locality.
	if arena.init(&slot.file_arena, shared.opts.arena_opts) != nil {
		slot.arena_failed = true
		return
	}
	defer arena.destroy(&slot.file_arena)

	run_sem := shared.opts.run_semantic
	collect_diags := shared.opts.collect_diagnostics
	parse_opts := shared.opts.parse_opts
	sem_opts := shared.opts.semantic_opts
	cb := shared.callback
	ud := shared.user_data
	wid := slot.worker_id

	for {
		idx := sync.atomic_add(&shared.cursor.next_idx, 1)
		if idx >= n {
			break
		}

		inp := shared.inputs[idx]
		sf, sf_err := source.from_string(inp.source_id, inp.path, inp.text, inp.desc)
		if sf_err != nil {
			slot.stats.files_processed += 1
			slot.stats.error_files += 1
			slot.stats.fatal_files += 1
			continue
		}

		file_bag: diag.Diag_Bag
		if diag.bag_init(&file_bag, {}, arena.allocator(&slot.file_arena)) != .None {
			file_bag.truncated = true
		}

		parse_res := parser.parse(&slot.file_arena, &sf, &file_bag, parse_opts)

		sem_res: semantic.Semantic_Result
		sem_ptr: ^semantic.Semantic_Result
		if run_sem && !parse_res.has_fatal_error && parse_res.program != nil {
			sem_res = semantic.analyze(&slot.file_arena, parse_res.program, &file_bag, sem_opts)
			sem_ptr = &sem_res
			slot.stats.total_scopes += u64(semantic.scoping_scope_count(&sem_res.semantic.scoping))
			slot.stats.total_symbols += u64(semantic.scoping_symbol_count(&sem_res.semantic.scoping))
		}

		slot.stats.files_processed += 1
		slot.stats.bytes_processed += u64(len(inp.text))
		if parse_res.program != nil {
			slot.stats.total_nodes += u64(parse_res.program.node_count)
		}

		file_has_err := parse_res.has_errors || sem_res.has_errors || diag.bag_has_errors(&file_bag)
		if file_has_err {
			slot.stats.error_files += 1
		}
		if parse_res.has_fatal_error {
			slot.stats.fatal_files += 1
		}

		if cb != nil {
			cb(wid, idx, &sf, &parse_res, sem_ptr, &file_bag, ud)
		}

		// Clone escaping diagnostics (or truncation state on tight-arena OOM) BEFORE arena.reset().
		if collect_diags && (len(file_bag.items) > 0 || file_bag.truncated) {
			_worker_collect_diags(slot, &file_bag)
		}

		source.destroy(&sf)
		arena.reset(&slot.file_arena)
	}
}

@(private = "file", cold)
_worker_collect_diags :: proc(slot: ^Worker_Slot, file_bag: ^diag.Diag_Bag) {
	if !slot.diag_arena_init {
		init_err := arena.init(&slot.diag_arena, arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = 256 * mem.Kilobyte,
		})
		if init_err != nil {
			return
		}
		bag_err := diag.bag_init(
			&slot.collected_diags,
			diag.Bag_Options{unlimited = true},
			arena.allocator(&slot.diag_arena),
		)
		if bag_err != .None {
			arena.destroy(&slot.diag_arena)
			return
		}
		slot.diag_arena_init = true
	}
	_ = diag.bag_merge_cloned(&slot.collected_diags, file_bag)
}
