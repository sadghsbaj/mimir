#+vet explicit-allocators
package mimir_refactor

import "core:mem"
import config "../config"
import workspace "../workspace"

// Maximum symlink resolution hops (POSIX SYMLOOP_MAX guard).
MAX_SYMLINK_HOPS :: 40

// Maximum single file size supported by refactoring reads (64 MiB guard).
MAX_REFACTOR_FILE_BYTES :: i64(64 * 1024 * 1024)

// Structured error classification for all refactoring operations.
Refactor_Error :: enum u8 {
	None = 0,
	Invalid_Options,
	Path_Escape,
	Source_Not_Found,
	Source_Not_Regular,
	Same_Path,
	Dest_Exists,
	Dialect_Mismatch,
	Edit_Overlap,
	Edit_Out_Of_Bounds,
	Verify_Failed,
	Map_Sync_Failed,
	IO_Error,
	OOM,
}

// Single byte-range replacement `[byte_start, byte_end)` within a source buffer.
Text_Edit :: struct {
	byte_start: u32,
	byte_end:   u32,
	new_text:   string,
	old_text:   string,
	line:       u32,
	col:        u32,
}

// Planned edits and computed in-memory buffers for one affected file.
File_Edit_Plan :: struct {
	rel_path:  string,
	abs_path:  string,
	old_text:  string,
	new_text:  string,
	edits:     []Text_Edit,
	file_kind: workspace.File_Kind,
	is_moved:  bool,
}

// Non-fatal caveat reported when dynamic/glob/config references may require manual review.
Refactor_Warning :: struct {
	code:    string,
	path:    string,
	line:    u32,
	message: string,
}

// Input options for `refactor_move`.
Move_Options :: struct {
	project_root: string,
	cwd:          string,
	src:          string,
	dst:          string,
	cfg:          ^config.Config,
	threads:      int,
	dry_run:      bool,
	no_verify:    bool,
}

// Complete outcome of `refactor_move` (caller owns and must call `move_result_destroy`).
Move_Result :: struct {
	src_rel:        string,
	dst_rel:        string,
	moved_old_text: string,
	moved_new_text: string,
	files_edited:   []File_Edit_Plan,
	warnings:       []Refactor_Warning,
	error_detail:   string,
	total_edits:    int,
	dry_run:        bool,
	verified:       bool,
	rollback_done:  bool,
	allocator:      mem.Allocator,
}

// Release all heap memory owned by `res`. Safe to call on zero-initialized values.
move_result_destroy :: proc(res: ^Move_Result) {
	if res == nil {
		return
	}
	alloc := res.allocator
	if alloc.procedure == nil {
		res^ = {}
		return
	}
	if len(res.src_rel) > 0 {
		delete(res.src_rel, alloc)
	}
	if len(res.dst_rel) > 0 {
		delete(res.dst_rel, alloc)
	}
	if len(res.moved_old_text) > 0 {
		delete(res.moved_old_text, alloc)
	}
	if len(res.moved_new_text) > 0 {
		delete(res.moved_new_text, alloc)
	}
	for &plan in res.files_edited {
		file_edit_plan_destroy(&plan, alloc)
	}
	if raw_data(res.files_edited) != nil {
		delete(res.files_edited, alloc)
	}
	for &w in res.warnings {
		if len(w.code) > 0 {
			delete(w.code, alloc)
		}
		if len(w.path) > 0 {
			delete(w.path, alloc)
		}
		if len(w.message) > 0 {
			delete(w.message, alloc)
		}
	}
	if raw_data(res.warnings) != nil {
		delete(res.warnings, alloc)
	}
	if len(res.error_detail) > 0 {
		delete(res.error_detail, alloc)
	}
	res^ = {}
}

// Release heap memory owned by a single `File_Edit_Plan`.
file_edit_plan_destroy :: proc(plan: ^File_Edit_Plan, alloc: mem.Allocator) {
	if plan == nil {
		return
	}
	if len(plan.rel_path) > 0 {
		delete(plan.rel_path, alloc)
	}
	if len(plan.abs_path) > 0 {
		delete(plan.abs_path, alloc)
	}
	if len(plan.old_text) > 0 {
		delete(plan.old_text, alloc)
	}
	if len(plan.new_text) > 0 {
		delete(plan.new_text, alloc)
	}
	for &e in plan.edits {
		if len(e.new_text) > 0 {
			delete(e.new_text, alloc)
		}
		if len(e.old_text) > 0 {
			delete(e.old_text, alloc)
		}
	}
	if raw_data(plan.edits) != nil {
		delete(plan.edits, alloc)
	}
	plan^ = {}
}
