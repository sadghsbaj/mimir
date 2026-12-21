#+vet explicit-allocators
#+private
package sqlite

import "core:c"

SQLITE_USE_SYSTEM :: #config(MIMIR_SQLITE_SYSTEM, false)

@(private = "file")
_STATIC_LIB :: (
	"lib/linux-amd64/libsqlite3.a"  when ODIN_OS == .Linux && ODIN_ARCH == .amd64
	else "lib/linux-arm64/libsqlite3.a"  when ODIN_OS == .Linux && ODIN_ARCH == .arm64
	else "lib/darwin-arm64/libsqlite3.a" when ODIN_OS == .Darwin && ODIN_ARCH == .arm64
	else ""
)

when !SQLITE_USE_SYSTEM && _STATIC_LIB != "" && #exists(_STATIC_LIB) {
	when ODIN_OS == .Linux {
		foreign import sqlite3 { _STATIC_LIB, "system:m", "system:pthread", "system:dl" }
	} else {
		foreign import sqlite3 { _STATIC_LIB }
	}
} else {
	foreign import sqlite3 "system:sqlite3"
}

Raw_DB :: struct {}
Raw_Stmt :: struct {}

SQLITE_STATIC    :: uintptr(0)
SQLITE_TRANSIENT :: ~uintptr(0)

Raw_Exec_Callback :: #type proc "c" (
	user_data: rawptr,
	col_count: c.int,
	col_values: [^]cstring,
	col_names: [^]cstring,
) -> c.int

Raw_Authorizer_Proc :: #type proc "c" (
	user_data: rawptr,
	action_code: c.int,
	arg1: cstring,
	arg2: cstring,
	db_name: cstring,
	trigger_or_view: cstring,
) -> c.int

Raw_Progress_Proc :: #type proc "c" (user_data: rawptr) -> c.int

@(default_calling_convention = "c")
foreign sqlite3 {
	sqlite3_open_v2 :: proc(
		filename: cstring,
		pp_db: ^^Raw_DB,
		flags: c.int,
		z_vfs: cstring,
	) -> c.int ---

	sqlite3_close :: proc(db: ^Raw_DB) -> c.int ---

	sqlite3_exec :: proc(
		db: ^Raw_DB,
		sql: cstring,
		callback: Raw_Exec_Callback,
		user_data: rawptr,
		errmsg: ^cstring,
	) -> c.int ---

	sqlite3_prepare_v2 :: proc(
		db: ^Raw_DB,
		z_sql: [^]u8,
		n_byte: c.int,
		pp_stmt: ^^Raw_Stmt,
		pz_tail: ^[^]u8,
	) -> c.int ---

	sqlite3_finalize :: proc(stmt: ^Raw_Stmt) -> c.int ---
	sqlite3_reset :: proc(stmt: ^Raw_Stmt) -> c.int ---
	sqlite3_clear_bindings :: proc(stmt: ^Raw_Stmt) -> c.int ---
	sqlite3_step :: proc(stmt: ^Raw_Stmt) -> c.int ---

	sqlite3_bind_text :: proc(
		stmt: ^Raw_Stmt,
		idx: c.int,
		val: [^]u8,
		n_bytes: c.int,
		destructor: uintptr,
	) -> c.int ---

	sqlite3_bind_int64 :: proc(stmt: ^Raw_Stmt, idx: c.int, val: i64) -> c.int ---
	sqlite3_bind_double :: proc(stmt: ^Raw_Stmt, idx: c.int, val: f64) -> c.int ---
	sqlite3_bind_null :: proc(stmt: ^Raw_Stmt, idx: c.int) -> c.int ---

	sqlite3_column_count :: proc(stmt: ^Raw_Stmt) -> c.int ---
	sqlite3_column_name :: proc(stmt: ^Raw_Stmt, col: c.int) -> cstring ---
	sqlite3_column_type :: proc(stmt: ^Raw_Stmt, col: c.int) -> c.int ---
	sqlite3_column_text :: proc(stmt: ^Raw_Stmt, col: c.int) -> [^]u8 ---
	sqlite3_column_blob :: proc(stmt: ^Raw_Stmt, col: c.int) -> [^]u8 ---
	sqlite3_column_bytes :: proc(stmt: ^Raw_Stmt, col: c.int) -> c.int ---
	sqlite3_column_int64 :: proc(stmt: ^Raw_Stmt, col: c.int) -> i64 ---
	sqlite3_column_double :: proc(stmt: ^Raw_Stmt, col: c.int) -> f64 ---

	sqlite3_changes :: proc(db: ^Raw_DB) -> c.int ---
	sqlite3_last_insert_rowid :: proc(db: ^Raw_DB) -> i64 ---

	sqlite3_errcode :: proc(db: ^Raw_DB) -> c.int ---
	sqlite3_extended_errcode :: proc(db: ^Raw_DB) -> c.int ---
	sqlite3_errmsg :: proc(db: ^Raw_DB) -> cstring ---

	sqlite3_libversion_number :: proc() -> c.int ---
	sqlite3_compileoption_used :: proc(opt_name: cstring) -> c.int ---

	sqlite3_limit :: proc(db: ^Raw_DB, id: c.int, new_val: c.int) -> c.int ---
	sqlite3_db_config :: proc(db: ^Raw_DB, op: c.int, #c_vararg args: ..any) -> c.int ---

	sqlite3_set_authorizer :: proc(
		db: ^Raw_DB,
		x_auth: Raw_Authorizer_Proc,
		user_data: rawptr,
	) -> c.int ---

	sqlite3_progress_handler :: proc(
		db: ^Raw_DB,
		n_ops: c.int,
		x_progress: Raw_Progress_Proc,
		user_data: rawptr,
	) ---

	sqlite3_busy_timeout :: proc(db: ^Raw_DB, ms: c.int) -> c.int ---

	sqlite3_wal_checkpoint_v2 :: proc(
		db: ^Raw_DB,
		z_db: cstring,
		e_mode: c.int,
		pn_log: ^c.int,
		pn_ckpt: ^c.int,
	) -> c.int ---
}
