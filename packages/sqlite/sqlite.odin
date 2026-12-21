#+vet explicit-allocators
package sqlite

import "core:c"
import "core:mem"
import "core:strings"

// Opaque SQLite database connection handle.
DB :: struct {
	raw: ^Raw_DB,
}

// Opaque prepared SQLite statement handle.
Stmt :: struct {
	raw: ^Raw_Stmt,
}

// SQLite primary and key extended result codes.
Result_Code :: enum c.int {
	OK                 = 0,
	ERROR              = 1,
	PERM               = 3,
	BUSY               = 5,
	LOCKED             = 6,
	NOMEM              = 7,
	READONLY           = 8,
	INTERRUPT          = 9,
	IOERR              = 10,
	CORRUPT            = 11,
	CANTOPEN           = 14,
	TOOBIG             = 18,
	CONSTRAINT         = 19,
	AUTH               = 23,
	NOTADB             = 26,
	ROW                = 100,
	DONE               = 101,
	READONLY_RECOVERY  = 1032,
	READONLY_CANTINIT  = 1288,
	READONLY_DIRECTORY = 1544,
}

// Bit indices for `sqlite3_open_v2` flags.
Open_Flag :: enum u32 {
	Read_Only   = 0,  // 0x00000001
	Read_Write  = 1,  // 0x00000002
	Create      = 2,  // 0x00000004
	Uri         = 6,  // 0x00000040
	Memory      = 7,  // 0x00000080
	No_Mutex    = 15, // 0x00008000
	Full_Mutex  = 16, // 0x00010000
	No_Follow   = 24, // 0x01000000
	Ex_Res_Code = 25, // 0x02000000
}

Open_Flags :: bit_set[Open_Flag; c.int]

#assert(1 << u32(Open_Flag.Read_Only)   == 0x00000001)
#assert(1 << u32(Open_Flag.Read_Write)  == 0x00000002)
#assert(1 << u32(Open_Flag.Create)      == 0x00000004)
#assert(1 << u32(Open_Flag.Uri)         == 0x00000040)
#assert(1 << u32(Open_Flag.Memory)      == 0x00000080)
#assert(1 << u32(Open_Flag.No_Mutex)    == 0x00008000)
#assert(1 << u32(Open_Flag.Full_Mutex)  == 0x00010000)
#assert(1 << u32(Open_Flag.No_Follow)   == 0x01000000)
#assert(1 << u32(Open_Flag.Ex_Res_Code) == 0x02000000)

// Dynamic SQLite column storage classes.
Column_Type :: enum c.int {
	Integer = 1,
	Float   = 2,
	Text    = 3,
	Blob    = 4,
	Null    = 5,
}

// Connection resource limit identifiers for `sqlite3_limit`.
Limit_Id :: enum c.int {
	Length              = 0,
	SQL_Length          = 1,
	Column              = 2,
	Expr_Depth          = 3,
	Compound_Select     = 4,
	VDBE_Op             = 5,
	Function_Arg        = 6,
	Attached            = 7,
	Like_Pattern_Length = 8,
	Variable_Number     = 9,
	Trigger_Depth       = 10,
	Worker_Threads      = 11,
	Parser_Depth        = 12,
	Schema              = 13,
	Trigger_Steps       = 14,
	CTEs                = 15,
}

// Boolean connection configuration verbs for `sqlite3_db_config`.
DB_Config :: enum c.int {
	Enable_FKey           = 1002,
	Enable_Trigger        = 1003,
	Enable_Load_Extension = 1005,
	No_Ckpt_On_Close      = 1006,
	Defensive             = 1010,
	Writable_Schema       = 1011,
	DQS_DML               = 1013,
	DQS_DDL               = 1014,
	Enable_View           = 1015,
	Trusted_Schema        = 1017,
	Enable_Attach_Create  = 1020,
	Enable_Attach_Write   = 1021,
}

// Action codes delivered to `Authorizer_Proc`.
Auth_Action :: enum c.int {
	Create_Index        = 1,
	Create_Table        = 2,
	Create_Temp_Index   = 3,
	Create_Temp_Table   = 4,
	Create_Temp_Trigger = 5,
	Create_Temp_View    = 6,
	Create_Trigger      = 7,
	Create_View         = 8,
	Delete              = 9,
	Drop_Index          = 10,
	Drop_Table          = 11,
	Drop_Temp_Index     = 12,
	Drop_Temp_Table     = 13,
	Drop_Temp_Trigger   = 14,
	Drop_Temp_View      = 15,
	Drop_Trigger        = 16,
	Drop_View           = 17,
	Insert              = 18,
	Pragma              = 19,
	Read                = 20,
	Select              = 21,
	Transaction         = 22,
	Update              = 23,
	Attach              = 24,
	Detach              = 25,
	Alter_Table         = 26,
	Reindex             = 27,
	Analyze             = 28,
	Create_VTable       = 29,
	Drop_VTable         = 30,
	Function            = 31,
	Savepoint           = 32,
	Recursive           = 33,
}

// Return decision from `Authorizer_Proc`.
Auth_Result :: enum c.int {
	OK     = 0,
	Deny   = 1,
	Ignore = 2,
}

// Checkpoint modes for `wal_checkpoint_v2`.
Checkpoint_Mode :: enum c.int {
	Passive  = 0,
	Full     = 1,
	Restart  = 2,
	Truncate = 3,
}

Authorizer_Proc :: #type proc "c" (
	user_data: rawptr,
	action: Auth_Action,
	arg1: cstring,
	arg2: cstring,
	db_name: cstring,
	trigger_or_view: cstring,
) -> Auth_Result

Progress_Proc :: #type proc "c" (user_data: rawptr) -> c.int

// Hardened read-only SQL sandbox defaults.
HARDENED_LIMIT_LENGTH              :: i32(1 * 1024 * 1024)
HARDENED_LIMIT_SQL_LENGTH          :: i32(64 * 1024)
HARDENED_LIMIT_COLUMN              :: i32(64)
HARDENED_LIMIT_EXPR_DEPTH          :: i32(100)
HARDENED_LIMIT_COMPOUND_SELECT     :: i32(16)
HARDENED_LIMIT_VDBE_OP             :: i32(25_000)
HARDENED_LIMIT_LIKE_PATTERN_LENGTH :: i32(50)
HARDENED_LIMIT_ATTACHED            :: i32(0)

@(private = "file", rodata)
_EMPTY_BYTE: u8 = 0

// Extracts the low 8-bit primary SQLite result code from an extended code.
primary_result_code :: proc(rc: Result_Code) -> Result_Code {
	return Result_Code(c.int(rc) & 0xff)
}

// Opens a SQLite database with explicit flags. On failure, closes any partially
// allocated handle and returns `DB{}` with the failure result code.
open :: proc(
	path: string,
	flags: Open_Flags,
	allocator: mem.Allocator,
	vfs: string = "",
) -> (db: DB, rc: Result_Code) {
	cpath, path_err := strings.clone_to_cstring(path, allocator)
	if path_err != nil {
		return DB{}, .NOMEM
	}
	defer delete(cpath, allocator)

	cvfs: cstring = nil
	if len(vfs) > 0 {
		vfs_err: mem.Allocator_Error
		cvfs, vfs_err = strings.clone_to_cstring(vfs, allocator)
		if vfs_err != nil {
			return DB{}, .NOMEM
		}
	}
	defer if cvfs != nil {
		delete(cvfs, allocator)
	}

	raw: ^Raw_DB = nil
	rc = Result_Code(sqlite3_open_v2(cpath, &raw, transmute(c.int)flags, cvfs))
	if rc != .OK {
		if raw != nil {
			_ = sqlite3_close(raw)
		}
		return DB{}, rc
	}
	return DB{raw = raw}, .OK
}

// Closes the database using strict `sqlite3_close` (NOT `sqlite3_close_v2`).
// Returns `.BUSY` if any prepared statements were not finalized, leaving `db`
// open so the caller can finalize them and retry.
close :: proc(db: ^DB) -> Result_Code {
	if db == nil || db.raw == nil {
		return .OK
	}
	rc := Result_Code(sqlite3_close(db.raw))
	if rc == .OK {
		db.raw = nil
	}
	return rc
}

// Executes one or more SQL statements without returning rows.
exec :: proc(db: ^DB, sql: string, allocator: mem.Allocator) -> Result_Code {
	if db == nil || db.raw == nil {
		return .ERROR
	}
	csql, err := strings.clone_to_cstring(sql, allocator)
	if err != nil {
		return .NOMEM
	}
	defer delete(csql, allocator)
	return Result_Code(sqlite3_exec(db.raw, csql, nil, nil, nil))
}

// Prepares the first SQL statement in `sql` using explicit byte length (safe for
// non-NUL-terminated Odin slices). Returns the remaining unparsed `tail` slice
// so callers can enforce single-statement execution.
prepare :: proc(db: ^DB, sql: string) -> (stmt: Stmt, tail: string, rc: Result_Code) {
	if db == nil || db.raw == nil {
		return Stmt{}, "", .ERROR
	}
	if len(sql) > int(max(c.int)) {
		return Stmt{}, "", .TOOBIG
	}

	base_ptr: [^]u8 = &_EMPTY_BYTE
	if len(sql) > 0 {
		base_ptr = raw_data(sql)
	}

	raw_stmt: ^Raw_Stmt = nil
	raw_tail: [^]u8 = nil
	rc = Result_Code(sqlite3_prepare_v2(db.raw, base_ptr, c.int(len(sql)), &raw_stmt, &raw_tail))
	if rc != .OK {
		return Stmt{}, "", rc
	}

	if raw_tail != nil && len(sql) > 0 {
		consumed := int(uintptr(raw_tail) - uintptr(base_ptr))
		if consumed >= 0 && consumed <= len(sql) {
			tail = sql[consumed:]
		}
	}
	return Stmt{raw = raw_stmt}, tail, .OK
}

// Finalizes a prepared statement and clears its handle.
finalize :: proc(stmt: ^Stmt) -> Result_Code {
	if stmt == nil || stmt.raw == nil {
		return .OK
	}
	rc := Result_Code(sqlite3_finalize(stmt.raw))
	stmt.raw = nil
	return rc
}

reset :: proc(stmt: ^Stmt) -> Result_Code {
	if stmt == nil || stmt.raw == nil {
		return .ERROR
	}
	return Result_Code(sqlite3_reset(stmt.raw))
}

clear_bindings :: proc(stmt: ^Stmt) -> Result_Code {
	if stmt == nil || stmt.raw == nil {
		return .ERROR
	}
	return Result_Code(sqlite3_clear_bindings(stmt.raw))
}

step :: proc(stmt: ^Stmt) -> Result_Code {
	if stmt == nil || stmt.raw == nil {
		return .ERROR
	}
	return Result_Code(sqlite3_step(stmt.raw))
}

// Binds UTF-8 text using explicit byte length and `SQLITE_TRANSIENT` so non-NUL-terminated
// Odin slices are copied safely and empty strings bind as `""` (never `NULL`).
bind_text :: proc(stmt: ^Stmt, index: int, val: string) -> Result_Code {
	if stmt == nil || stmt.raw == nil {
		return .ERROR
	}
	if len(val) > int(max(c.int)) {
		return .TOOBIG
	}
	ptr: [^]u8 = &_EMPTY_BYTE
	if len(val) > 0 {
		ptr = raw_data(val)
	}
	return Result_Code(sqlite3_bind_text(stmt.raw, c.int(index), ptr, c.int(len(val)), SQLITE_TRANSIENT))
}

bind_int64 :: proc(stmt: ^Stmt, index: int, val: i64) -> Result_Code {
	if stmt == nil || stmt.raw == nil {
		return .ERROR
	}
	return Result_Code(sqlite3_bind_int64(stmt.raw, c.int(index), val))
}

bind_double :: proc(stmt: ^Stmt, index: int, val: f64) -> Result_Code {
	if stmt == nil || stmt.raw == nil {
		return .ERROR
	}
	return Result_Code(sqlite3_bind_double(stmt.raw, c.int(index), val))
}

bind_null :: proc(stmt: ^Stmt, index: int) -> Result_Code {
	if stmt == nil || stmt.raw == nil {
		return .ERROR
	}
	return Result_Code(sqlite3_bind_null(stmt.raw, c.int(index)))
}

column_count :: proc(stmt: ^Stmt) -> int {
	if stmt == nil || stmt.raw == nil {
		return 0
	}
	return int(sqlite3_column_count(stmt.raw))
}

// Returns a borrowed column name valid until the statement is finalized.
column_name :: proc(stmt: ^Stmt, col: int) -> string {
	if stmt == nil || stmt.raw == nil {
		return ""
	}
	name := sqlite3_column_name(stmt.raw, c.int(col))
	if name == nil {
		return ""
	}
	return string(name)
}

column_type :: proc(stmt: ^Stmt, col: int) -> Column_Type {
	if stmt == nil || stmt.raw == nil {
		return .Null
	}
	return Column_Type(sqlite3_column_type(stmt.raw, c.int(col)))
}

// Returns a borrowed UTF-8 slice valid until the next `step`, `reset`, or `finalize`.
column_text :: proc(stmt: ^Stmt, col: int) -> string {
	if stmt == nil || stmt.raw == nil {
		return ""
	}
	ptr := sqlite3_column_text(stmt.raw, c.int(col))
	if ptr == nil {
		return ""
	}
	n := sqlite3_column_bytes(stmt.raw, c.int(col))
	if n <= 0 {
		return ""
	}
	return strings.string_from_ptr(ptr, int(n))
}

// Returns a borrowed byte slice valid until the next `step`, `reset`, or `finalize`.
column_blob :: proc(stmt: ^Stmt, col: int) -> []u8 {
	if stmt == nil || stmt.raw == nil {
		return nil
	}
	ptr := sqlite3_column_blob(stmt.raw, c.int(col))
	if ptr == nil {
		return nil
	}
	n := sqlite3_column_bytes(stmt.raw, c.int(col))
	if n <= 0 {
		return nil
	}
	return ptr[:int(n)]
}

column_bytes :: proc(stmt: ^Stmt, col: int) -> int {
	if stmt == nil || stmt.raw == nil {
		return 0
	}
	return int(sqlite3_column_bytes(stmt.raw, c.int(col)))
}

column_int64 :: proc(stmt: ^Stmt, col: int) -> i64 {
	if stmt == nil || stmt.raw == nil {
		return 0
	}
	return sqlite3_column_int64(stmt.raw, c.int(col))
}

column_double :: proc(stmt: ^Stmt, col: int) -> f64 {
	if stmt == nil || stmt.raw == nil {
		return 0
	}
	return sqlite3_column_double(stmt.raw, c.int(col))
}

changes :: proc(db: ^DB) -> int {
	if db == nil || db.raw == nil {
		return 0
	}
	return int(sqlite3_changes(db.raw))
}

last_insert_rowid :: proc(db: ^DB) -> i64 {
	if db == nil || db.raw == nil {
		return 0
	}
	return sqlite3_last_insert_rowid(db.raw)
}

errcode :: proc(db: ^DB) -> Result_Code {
	if db == nil || db.raw == nil {
		return .ERROR
	}
	return Result_Code(sqlite3_errcode(db.raw))
}

extended_errcode :: proc(db: ^DB) -> Result_Code {
	if db == nil || db.raw == nil {
		return .ERROR
	}
	return Result_Code(sqlite3_extended_errcode(db.raw))
}

// Returns a borrowed error message valid until the next SQLite API call on `db`.
errmsg :: proc(db: ^DB) -> string {
	if db == nil || db.raw == nil {
		return ""
	}
	msg := sqlite3_errmsg(db.raw)
	if msg == nil {
		return ""
	}
	return string(msg)
}

libversion_number :: proc() -> int {
	return int(sqlite3_libversion_number())
}

compileoption_used :: proc(opt_name: cstring) -> bool {
	return sqlite3_compileoption_used(opt_name) != 0
}

set_limit :: proc(db: ^DB, id: Limit_Id, new_val: i32) -> i32 {
	if db == nil || db.raw == nil {
		return -1
	}
	return i32(sqlite3_limit(db.raw, c.int(id), c.int(new_val)))
}

get_limit :: proc(db: ^DB, id: Limit_Id) -> i32 {
	return set_limit(db, id, -1)
}

set_db_config_bool :: proc(db: ^DB, cfg: DB_Config, enabled: bool) -> Result_Code {
	if db == nil || db.raw == nil {
		return .ERROR
	}
	val: c.int = 1 if enabled else 0
	return Result_Code(sqlite3_db_config(db.raw, c.int(cfg), val, (^c.int)(nil)))
}

set_authorizer :: proc(db: ^DB, cb: Authorizer_Proc, user_data: rawptr = nil) -> Result_Code {
	if db == nil || db.raw == nil {
		return .ERROR
	}
	raw_cb := cast(Raw_Authorizer_Proc)cb
	return Result_Code(sqlite3_set_authorizer(db.raw, raw_cb, user_data))
}

set_progress_handler :: proc(db: ^DB, n_ops: i32, cb: Progress_Proc, user_data: rawptr = nil) {
	if db == nil || db.raw == nil {
		return
	}
	raw_cb := cast(Raw_Progress_Proc)cb
	sqlite3_progress_handler(db.raw, c.int(n_ops), raw_cb, user_data)
}

busy_timeout :: proc(db: ^DB, ms: i32) -> Result_Code {
	if db == nil || db.raw == nil {
		return .ERROR
	}
	return Result_Code(sqlite3_busy_timeout(db.raw, c.int(ms)))
}

wal_checkpoint_v2 :: proc(
	db: ^DB,
	mode: Checkpoint_Mode,
	db_name: cstring = nil,
) -> (log_frames: i32, ckpt_frames: i32, rc: Result_Code) {
	if db == nil || db.raw == nil {
		return 0, 0, .ERROR
	}
	n_log: c.int = 0
	n_ckpt: c.int = 0
	rc = Result_Code(sqlite3_wal_checkpoint_v2(db.raw, db_name, c.int(mode), &n_log, &n_ckpt))
	return i32(n_log), i32(n_ckpt), rc
}

@(private = "file")
_cstr_eq_ignore_ascii_case :: proc "contextless" (a: cstring, b: string) -> bool {
	if a == nil {
		return false
	}
	ptr := ([^]u8)(a)
	for i := 0; i < len(b); i += 1 {
		ca := ptr[i]
		if ca == 0 {
			return false
		}
		if ca >= 'A' && ca <= 'Z' {
			ca += 32
		}
		cb := b[i]
		if cb >= 'A' && cb <= 'Z' {
			cb += 32
		}
		if ca != cb {
			return false
		}
	}
	return ptr[len(b)] == 0
}

// Default strict read-only SQL authorizer for untrusted/agent read queries.
// Permits SELECT, READ, RECURSIVE, safe SQL/FTS5 functions, and read-only
// `PRAGMA data_version` (required internally by SQLite FTS5's
// `fts5IndexDataVersion()`). Denies all writes, DDL, other PRAGMAs,
// ATTACH/DETACH, transactions, and `load_extension`.
// Oversized allocations (`zeroblob`, `printf`, recursive `||`) are bounded by
// `SQLITE_LIMIT_LENGTH` (`.TOOBIG`) and the progress handler (`.INTERRUPT`).
default_readonly_authorizer :: proc "c" (
	user_data: rawptr,
	action: Auth_Action,
	arg1: cstring,
	arg2: cstring,
	db_name: cstring,
	trigger_or_view: cstring,
) -> Auth_Result {
	#partial switch action {
	case .Select, .Read, .Recursive:
		return .OK
	case .Pragma:
		if arg2 == nil && _cstr_eq_ignore_ascii_case(arg1, "data_version") {
			return .OK
		}
		return .Deny
	case .Function:
		if _cstr_eq_ignore_ascii_case(arg2, "load_extension") {
			return .Deny
		}
		return .OK
	}
	return .Deny
}

// Hardens a read-only SQLite connection for untrusted SELECT/FTS5 queries:
// 1. Sets `PRAGMA query_only = ON` and `PRAGMA temp_store = MEMORY` BEFORE
//    installing the authorizer (which blocks PRAGMA).
// 2. Applies strict `sqlite3_limit` bounds against memory/CPU/AST exhaustion.
// 3. Enables `DEFENSIVE` and disables `TRUSTED_SCHEMA`, `ENABLE_TRIGGER`, and `ENABLE_VIEW`.
// 4. Installs the caller's authorizer and optional progress handler.
harden_readonly_sql_connection :: proc(
	db: ^DB,
	authorizer_cb: Authorizer_Proc,
	auth_ctx: rawptr = nil,
	progress_cb: Progress_Proc = nil,
	progress_ctx: rawptr = nil,
	progress_ops: i32 = 1000,
) -> Result_Code {
	if db == nil || db.raw == nil {
		return .ERROR
	}

	rc := Result_Code(sqlite3_exec(db.raw, "PRAGMA query_only = ON; PRAGMA temp_store = MEMORY;", nil, nil, nil))
	if rc != .OK {
		return rc
	}

	_ = set_limit(db, .Length, HARDENED_LIMIT_LENGTH)
	_ = set_limit(db, .SQL_Length, HARDENED_LIMIT_SQL_LENGTH)
	_ = set_limit(db, .Column, HARDENED_LIMIT_COLUMN)
	_ = set_limit(db, .Expr_Depth, HARDENED_LIMIT_EXPR_DEPTH)
	_ = set_limit(db, .Compound_Select, HARDENED_LIMIT_COMPOUND_SELECT)
	_ = set_limit(db, .VDBE_Op, HARDENED_LIMIT_VDBE_OP)
	_ = set_limit(db, .Like_Pattern_Length, HARDENED_LIMIT_LIKE_PATTERN_LENGTH)
	_ = set_limit(db, .Attached, HARDENED_LIMIT_ATTACHED)

	if cfg_rc := set_db_config_bool(db, .Defensive, true); cfg_rc != .OK {
		return cfg_rc
	}
	if cfg_rc := set_db_config_bool(db, .Trusted_Schema, false); cfg_rc != .OK {
		return cfg_rc
	}
	if cfg_rc := set_db_config_bool(db, .Enable_Trigger, false); cfg_rc != .OK {
		return cfg_rc
	}
	if cfg_rc := set_db_config_bool(db, .Enable_View, false); cfg_rc != .OK {
		return cfg_rc
	}
	if cfg_rc := set_db_config_bool(db, .Enable_Load_Extension, false); cfg_rc != .OK {
		return cfg_rc
	}
	if cfg_rc := set_db_config_bool(db, .Enable_Attach_Create, false); cfg_rc != .OK {
		return cfg_rc
	}
	if cfg_rc := set_db_config_bool(db, .Enable_Attach_Write, false); cfg_rc != .OK {
		return cfg_rc
	}
	if cfg_rc := set_db_config_bool(db, .Writable_Schema, false); cfg_rc != .OK {
		return cfg_rc
	}
	if cfg_rc := set_db_config_bool(db, .DQS_DML, false); cfg_rc != .OK {
		return cfg_rc
	}
	if cfg_rc := set_db_config_bool(db, .DQS_DDL, false); cfg_rc != .OK {
		return cfg_rc
	}

	if auth_rc := set_authorizer(db, authorizer_cb, auth_ctx); auth_rc != .OK {
		return auth_rc
	}

	if progress_cb != nil && progress_ops > 0 {
		set_progress_handler(db, progress_ops, progress_cb, progress_ctx)
	}

	return .OK
}
