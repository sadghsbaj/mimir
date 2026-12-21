package sqlite

import "core:c"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
_Progress_Budget :: struct {
	ticks:     int,
	max_ticks: int,
}

@(private = "file")
_budget_progress_handler :: proc "c" (user_data: rawptr) -> c.int {
	if user_data == nil {
		return 0
	}
	budget := (^_Progress_Budget)(user_data)
	budget.ticks += 1
	if budget.ticks > budget.max_ticks {
		return 1
	}
	return 0
}

@(private = "file")
_make_temp_dir :: proc(t: ^testing.T, prefix: string) -> string {
	dir, err := os.make_directory_temp("", prefix, context.allocator)
	testing.expect_value(t, err, nil)
	return dir
}

@(private = "file")
_remove_temp_dir :: proc(dir: string) {
	if len(dir) == 0 {
		return
	}
	_ = os.remove_all(dir)
	delete(dir, context.allocator)
}

@(test)
test_version_compile_options_and_core_bindings :: proc(t: ^testing.T) {
	alloc := context.allocator

	testing.expect(t, libversion_number() >= 3_055_000, "SQLite version must be >= 3.55.0")
	testing.expect(t, compileoption_used("ENABLE_FTS5"), "SQLITE_ENABLE_FTS5 must be enabled")
	testing.expect(t, compileoption_used("OMIT_LOAD_EXTENSION"), "SQLITE_OMIT_LOAD_EXTENSION must be enabled")
	testing.expect(t, compileoption_used("ENABLE_MATH_FUNCTIONS"), "SQLITE_ENABLE_MATH_FUNCTIONS must be enabled")
	testing.expect(t, compileoption_used("DQS=0"), "SQLITE_DQS=0 must be enabled")
	testing.expect(t, compileoption_used("OMIT_DEPRECATED"), "SQLITE_OMIT_DEPRECATED must be enabled")

	db, rc := open(":memory:", {.Read_Write, .Create, .Ex_Res_Code}, alloc)
	testing.expect_value(t, rc, Result_Code.OK)

	// Verify explicit-length non-NUL-terminated sub-slice binding and empty string != NULL.
	stmt, tail, prep_rc := prepare(&db, "SELECT ?1, ?2, ?3, ?4, ?5")
	testing.expect_value(t, prep_rc, Result_Code.OK)
	testing.expect_value(t, tail, "")

	full_str := "hello_world_not_nul_terminated"
	sub_slice := full_str[0:5]
	testing.expect_value(t, bind_text(&stmt, 1, sub_slice), Result_Code.OK)
	testing.expect_value(t, bind_text(&stmt, 2, ""), Result_Code.OK)
	testing.expect_value(t, bind_int64(&stmt, 3, 42), Result_Code.OK)
	testing.expect_value(t, bind_double(&stmt, 4, 3.5), Result_Code.OK)
	testing.expect_value(t, bind_null(&stmt, 5), Result_Code.OK)

	testing.expect_value(t, step(&stmt), Result_Code.ROW)
	testing.expect_value(t, column_count(&stmt), 5)
	testing.expect_value(t, column_type(&stmt, 0), Column_Type.Text)
	testing.expect_value(t, column_text(&stmt, 0), "hello")
	testing.expect_value(t, column_bytes(&stmt, 0), 5)
	testing.expect_value(t, column_type(&stmt, 1), Column_Type.Text)
	testing.expect_value(t, column_text(&stmt, 1), "")
	testing.expect_value(t, column_type(&stmt, 2), Column_Type.Integer)
	testing.expect_value(t, column_int64(&stmt, 2), i64(42))
	testing.expect_value(t, column_type(&stmt, 3), Column_Type.Float)
	testing.expect_value(t, column_double(&stmt, 3), f64(3.5))
	testing.expect_value(t, column_type(&stmt, 4), Column_Type.Null)
	testing.expect_value(t, step(&stmt), Result_Code.DONE)

	// Strict close MUST return .BUSY while an unfinalized statement exists.
	testing.expect_value(t, close(&db), Result_Code.BUSY)
	testing.expect(t, db.raw != nil, "db handle must remain open after .BUSY")

	testing.expect_value(t, reset(&stmt), Result_Code.OK)
	testing.expect_value(t, clear_bindings(&stmt), Result_Code.OK)
	testing.expect_value(t, finalize(&stmt), Result_Code.OK)
	testing.expect_value(t, close(&db), Result_Code.OK)
}

@(test)
test_upsert_preserves_symbol_id_and_foreign_key_refs :: proc(t: ^testing.T) {
	alloc := context.allocator

	db, rc := open(":memory:", {.Read_Write, .Create, .Ex_Res_Code}, alloc)
	testing.expect_value(t, rc, Result_Code.OK)
	defer testing.expect_value(t, close(&db), Result_Code.OK)

	schema := `
		PRAGMA foreign_keys = ON;
		CREATE TABLE files (
			id INTEGER PRIMARY KEY,
			path TEXT UNIQUE NOT NULL
		);
		CREATE TABLE symbols (
			id INTEGER PRIMARY KEY,
			file_id INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
			symbol_key TEXT NOT NULL,
			name TEXT NOT NULL,
			signature TEXT NOT NULL,
			UNIQUE(file_id, symbol_key)
		);
		CREATE TABLE refs (
			id INTEGER PRIMARY KEY,
			src_file_id INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
			dst_symbol_id INTEGER NOT NULL REFERENCES symbols(id) ON DELETE CASCADE
		);
	`
	testing.expect_value(t, exec(&db, schema, alloc), Result_Code.OK)

	testing.expect_value(t, exec(&db, "INSERT INTO files(path) VALUES ('a.ts'), ('b.ts');", alloc), Result_Code.OK)
	testing.expect_value(t, changes(&db), 2)

	// Insert initial symbol and capture its rowid via RETURNING id.
	upsert_sql := `
		INSERT INTO symbols(file_id, symbol_key, name, signature)
		VALUES (?1, ?2, ?3, ?4)
		ON CONFLICT(file_id, symbol_key) DO UPDATE SET
			name = excluded.name,
			signature = excluded.signature
		RETURNING id
	`
	upsert_stmt, tail, prep_rc := prepare(&db, upsert_sql)
	testing.expect_value(t, prep_rc, Result_Code.OK)
	testing.expect_value(t, strings.trim_space(tail), "")
	defer testing.expect_value(t, finalize(&upsert_stmt), Result_Code.OK)

	testing.expect_value(t, bind_int64(&upsert_stmt, 1, 1), Result_Code.OK)
	testing.expect_value(t, bind_text(&upsert_stmt, 2, "fn:greet"), Result_Code.OK)
	testing.expect_value(t, bind_text(&upsert_stmt, 3, "greet"), Result_Code.OK)
	testing.expect_value(t, bind_text(&upsert_stmt, 4, "(name: string) => void"), Result_Code.OK)
	testing.expect_value(t, step(&upsert_stmt), Result_Code.ROW)
	orig_sym_id := column_int64(&upsert_stmt, 0)
	testing.expect(t, orig_sym_id > 0, "inserted symbol must have positive id")
	testing.expect_value(t, step(&upsert_stmt), Result_Code.DONE)

	// Create incoming reference from file 2 -> orig_sym_id.
	ref_stmt, _, ref_rc := prepare(&db, "INSERT INTO refs(src_file_id, dst_symbol_id) VALUES (2, ?1)")
	testing.expect_value(t, ref_rc, Result_Code.OK)
	testing.expect_value(t, bind_int64(&ref_stmt, 1, orig_sym_id), Result_Code.OK)
	testing.expect_value(t, step(&ref_stmt), Result_Code.DONE)
	ref_id := last_insert_rowid(&db)
	testing.expect(t, ref_id > 0)
	testing.expect_value(t, finalize(&ref_stmt), Result_Code.OK)

	// Re-index same (file_id, symbol_key) via ON CONFLICT DO UPDATE RETURNING id.
	testing.expect_value(t, reset(&upsert_stmt), Result_Code.OK)
	testing.expect_value(t, bind_int64(&upsert_stmt, 1, 1), Result_Code.OK)
	testing.expect_value(t, bind_text(&upsert_stmt, 2, "fn:greet"), Result_Code.OK)
	testing.expect_value(t, bind_text(&upsert_stmt, 3, "greet"), Result_Code.OK)
	testing.expect_value(t, bind_text(&upsert_stmt, 4, "(name: string, loud?: boolean) => string"), Result_Code.OK)
	testing.expect_value(t, step(&upsert_stmt), Result_Code.ROW)
	updated_sym_id := column_int64(&upsert_stmt, 0)
	testing.expect_value(t, step(&upsert_stmt), Result_Code.DONE)

	// B1 invariant: symbols.id AND incoming refs.dst_symbol_id MUST be preserved!
	testing.expect_value(t, updated_sym_id, orig_sym_id)

	verify_stmt, _, verify_rc := prepare(
		&db,
		"SELECT r.dst_symbol_id, s.signature FROM refs r JOIN symbols s ON s.id = r.dst_symbol_id WHERE r.id = ?1",
	)
	testing.expect_value(t, verify_rc, Result_Code.OK)
	defer testing.expect_value(t, finalize(&verify_stmt), Result_Code.OK)

	testing.expect_value(t, bind_int64(&verify_stmt, 1, ref_id), Result_Code.OK)
	testing.expect_value(t, step(&verify_stmt), Result_Code.ROW)
	testing.expect_value(t, column_int64(&verify_stmt, 0), orig_sym_id)
	testing.expect_value(t, column_text(&verify_stmt, 1), "(name: string, loud?: boolean) => string")
	testing.expect_value(t, step(&verify_stmt), Result_Code.DONE)
}

@(test)
test_external_content_fts5_cascade_integrity :: proc(t: ^testing.T) {
	alloc := context.allocator

	db, rc := open(":memory:", {.Read_Write, .Create, .Ex_Res_Code}, alloc)
	testing.expect_value(t, rc, Result_Code.OK)
	defer testing.expect_value(t, close(&db), Result_Code.OK)

	schema := `
		PRAGMA foreign_keys = ON;
		CREATE TABLE files (
			id INTEGER PRIMARY KEY,
			path TEXT UNIQUE NOT NULL
		);
		CREATE TABLE symbols (
			id INTEGER PRIMARY KEY,
			file_id INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
			symbol_key TEXT NOT NULL,
			name TEXT NOT NULL,
			UNIQUE(file_id, symbol_key)
		);
		CREATE VIRTUAL TABLE fts_symbols USING fts5(
			name,
			symbol_key,
			content='symbols',
			content_rowid='id'
		);
		CREATE TRIGGER symbols_ai AFTER INSERT ON symbols BEGIN
			INSERT INTO fts_symbols(rowid, name, symbol_key)
			VALUES (new.id, new.name, new.symbol_key);
		END;
		CREATE TRIGGER symbols_ad AFTER DELETE ON symbols BEGIN
			INSERT INTO fts_symbols(fts_symbols, rowid, name, symbol_key)
			VALUES ('delete', old.id, old.name, old.symbol_key);
		END;
		CREATE TRIGGER symbols_au AFTER UPDATE ON symbols BEGIN
			INSERT INTO fts_symbols(fts_symbols, rowid, name, symbol_key)
			VALUES ('delete', old.id, old.name, old.symbol_key);
			INSERT INTO fts_symbols(rowid, name, symbol_key)
			VALUES (new.id, new.name, new.symbol_key);
		END;
	`
	testing.expect_value(t, exec(&db, schema, alloc), Result_Code.OK)

	seed := `
		INSERT INTO files(id, path) VALUES (1, 'alpha.ts'), (2, 'beta.ts');
		INSERT INTO symbols(file_id, symbol_key, name) VALUES
			(1, 'fn:alphaOne', 'alphaOne'),
			(1, 'fn:alphaTwo', 'alphaTwo'),
			(2, 'fn:betaKeep', 'betaKeep');
		UPDATE symbols SET name = 'alphaRenamed' WHERE file_id = 1 AND symbol_key = 'fn:alphaOne';
	`
	testing.expect_value(t, exec(&db, seed, alloc), Result_Code.OK)

	// Delete file 1 -> ON DELETE CASCADE deletes its symbols -> fires AFTER DELETE trigger -> cleans FTS5.
	testing.expect_value(t, exec(&db, "DELETE FROM files WHERE id = 1;", alloc), Result_Code.OK)

	// Verify 0 orphan FTS5 rows remain for deleted file 1 and betaKeep still resolves.
	count_stmt, _, count_rc := prepare(&db, "SELECT count(*) FROM fts_symbols WHERE fts_symbols MATCH '\"alphaRenamed\"'")
	testing.expect_value(t, count_rc, Result_Code.OK)
	testing.expect_value(t, step(&count_stmt), Result_Code.ROW)
	testing.expect_value(t, column_int64(&count_stmt, 0), i64(0))
	testing.expect_value(t, finalize(&count_stmt), Result_Code.OK)

	keep_stmt, _, keep_rc := prepare(&db, "SELECT count(*) FROM fts_symbols WHERE fts_symbols MATCH '\"betaKeep\"'")
	testing.expect_value(t, keep_rc, Result_Code.OK)
	testing.expect_value(t, step(&keep_stmt), Result_Code.ROW)
	testing.expect_value(t, column_int64(&keep_stmt, 0), i64(1))
	testing.expect_value(t, finalize(&keep_stmt), Result_Code.OK)

	// B8 invariant: FTS5 integrity-check MUST pass with zero errors after ON DELETE CASCADE.
	testing.expect_value(
		t,
		exec(&db, "INSERT INTO fts_symbols(fts_symbols) VALUES ('integrity-check');", alloc),
		Result_Code.OK,
	)
}

@(test)
test_hardened_readonly_sql_sandbox :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir := _make_temp_dir(t, "mimir_sqlite_ro_")
	defer _remove_temp_dir(tmp_dir)

	db_path, path_err := os.join_path({tmp_dir, "index.db"}, alloc)
	testing.expect_value(t, path_err, nil)
	defer delete(db_path, alloc)

	// Seed an on-disk WAL database with symbols + FTS5.
	{
		rw_db, open_rc := open(db_path, {.Read_Write, .Create, .Ex_Res_Code}, alloc)
		testing.expect_value(t, open_rc, Result_Code.OK)
		testing.expect_value(t, busy_timeout(&rw_db, 2000), Result_Code.OK)

		seed_sql := `
			PRAGMA journal_mode = WAL;
			PRAGMA foreign_keys = ON;
			CREATE TABLE files (id INTEGER PRIMARY KEY, path TEXT UNIQUE NOT NULL);
			CREATE TABLE symbols (id INTEGER PRIMARY KEY, file_id INTEGER NOT NULL, name TEXT NOT NULL);
			CREATE VIRTUAL TABLE fts_symbols USING fts5(name, content='symbols', content_rowid='id');
			INSERT INTO files(id, path) VALUES (1, 'src/foo.ts');
			INSERT INTO symbols(id, file_id, name) VALUES (1, 1, 'foo');
			INSERT INTO fts_symbols(rowid, name) VALUES (1, 'foo');
		`
		testing.expect_value(t, exec(&rw_db, seed_sql, alloc), Result_Code.OK)

		_, _, ckpt_rc := wal_checkpoint_v2(&rw_db, .Truncate)
		testing.expect_value(t, ckpt_rc, Result_Code.OK)
		testing.expect_value(t, close(&rw_db), Result_Code.OK)
	}

	// Open read-only connection and apply full hardening.
	ro_db, ro_rc := open(db_path, {.Read_Only, .No_Follow, .Ex_Res_Code}, alloc)
	testing.expect_value(t, ro_rc, Result_Code.OK)
	defer testing.expect_value(t, close(&ro_db), Result_Code.OK)

	budget := _Progress_Budget{max_ticks = 200}
	testing.expect_value(
		t,
		harden_readonly_sql_connection(
			&ro_db,
			default_readonly_authorizer,
			nil,
			_budget_progress_handler,
			&budget,
			100,
		),
		Result_Code.OK,
	)

	// Confirm hardened limits were applied.
	testing.expect_value(t, get_limit(&ro_db, .Length), HARDENED_LIMIT_LENGTH)
	testing.expect_value(t, get_limit(&ro_db, .SQL_Length), HARDENED_LIMIT_SQL_LENGTH)
	testing.expect_value(t, get_limit(&ro_db, .Like_Pattern_Length), HARDENED_LIMIT_LIKE_PATTERN_LENGTH)
	testing.expect_value(t, HARDENED_LIMIT_LIKE_PATTERN_LENGTH, i32(50))
	testing.expect_value(t, get_limit(&ro_db, .Attached), HARDENED_LIMIT_ATTACHED)

	// 0. Oversized LIKE pattern (>50 chars) -> rejected cleanly by hardened LIKE limit (M16).
	{
		budget.ticks = 0
		long_like_sql := "SELECT 'x' LIKE 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'" // 51 chars
		stmt, _, rc := prepare(&ro_db, long_like_sql)
		testing.expect_value(t, rc, Result_Code.OK)
		step_rc := primary_result_code(step(&stmt))
		testing.expect(t, step_rc == .ERROR || step_rc == .TOOBIG, "LIKE pattern >50 chars must be rejected")
		_ = finalize(&stmt)
	}

	// 0b. Valid BLOB read via column_blob returns exact raw bytes without UTF-8 mangling.
	{
		budget.ticks = 0
		stmt, _, rc := prepare(&ro_db, "SELECT X'fffe0042'")
		testing.expect_value(t, rc, Result_Code.OK)
		testing.expect_value(t, step(&stmt), Result_Code.ROW)
		testing.expect_value(t, column_type(&stmt, 0), Column_Type.Blob)
		blob := column_blob(&stmt, 0)
		testing.expect_value(t, len(blob), 4)
		if len(blob) == 4 {
			testing.expect_value(t, blob[0], u8(0xff))
			testing.expect_value(t, blob[1], u8(0xfe))
			testing.expect_value(t, blob[2], u8(0x00))
			testing.expect_value(t, blob[3], u8(0x42))
		}
		_ = finalize(&stmt)
	}

	// 1. zeroblob(1000000000) -> rejected with TOOBIG by SQLITE_LIMIT_LENGTH (1 MiB).
	{
		budget.ticks = 0
		stmt, _, rc := prepare(&ro_db, "SELECT zeroblob(1000000000)")
		testing.expect_value(t, rc, Result_Code.OK)
		step_rc := primary_result_code(step(&stmt))
		testing.expect(t, step_rc == .TOOBIG || step_rc == .AUTH, "zeroblob(1e9) must be rejected with TOOBIG or AUTH")
		_ = finalize(&stmt)
	}

	// 2. printf('%999999999s', '') -> rejected (TOOBIG).
	{
		budget.ticks = 0
		stmt, _, rc := prepare(&ro_db, "SELECT printf('%999999999s', '')")
		testing.expect_value(t, rc, Result_Code.OK)
		testing.expect_value(t, primary_result_code(step(&stmt)), Result_Code.TOOBIG)
		_ = finalize(&stmt)
	}

	// 3. Exponential string-doubling recursive CTE -> rejected (TOOBIG or INTERRUPT).
	{
		budget.ticks = 0
		cte_sql := "WITH RECURSIVE r(s) AS (SELECT 'aaaaaaaaaa' UNION ALL SELECT s||s FROM r) SELECT length(s) FROM r LIMIT 100"
		stmt, _, rc := prepare(&ro_db, cte_sql)
		testing.expect_value(t, rc, Result_Code.OK)
		step_rc := Result_Code.ROW
		for step_rc == .ROW {
			step_rc = primary_result_code(step(&stmt))
		}
		testing.expect(
			t,
			step_rc == .TOOBIG || step_rc == .INTERRUPT,
			"exponential recursive CTE must fail with TOOBIG or INTERRUPT",
		)
		_ = finalize(&stmt)
	}

	// 4. Unbounded counting CTE -> rejected with INTERRUPT via progress handler.
	{
		budget.ticks = 0
		inf_sql := "WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM r) SELECT count(*) FROM r"
		stmt, _, rc := prepare(&ro_db, inf_sql)
		testing.expect_value(t, rc, Result_Code.OK)
		testing.expect_value(t, primary_result_code(step(&stmt)), Result_Code.INTERRUPT)
		_ = finalize(&stmt)
	}

	// 5. Forbidden write / attach / pragma / DDL statements -> rejected with AUTH.
	forbidden := [?]string{
		"INSERT INTO files(path) VALUES ('evil.ts')",
		"ATTACH DATABASE ':memory:' AS aux",
		"PRAGMA user_version = 99",
		"PRAGMA query_only = OFF",
		"PRAGMA data_version = 1",
		"DROP TABLE files",
	}
	for bad_sql in forbidden {
		stmt, _, rc := prepare(&ro_db, bad_sql)
		testing.expect_value(t, primary_result_code(rc), Result_Code.AUTH)
		testing.expect(t, stmt.raw == nil, "rejected statement must not return a handle")
		testing.expect(t, len(errmsg(&ro_db)) > 0, "errmsg should be populated on AUTH denial")
		testing.expect_value(t, primary_result_code(errcode(&ro_db)), Result_Code.AUTH)
		testing.expect_value(t, primary_result_code(extended_errcode(&ro_db)), Result_Code.AUTH)
	}

	// 6. Multi-statement injection -> rejected via non-empty tail guard.
	{
		stmt, tail, rc := prepare(&ro_db, "SELECT 1; DROP TABLE files;")
		testing.expect_value(t, rc, Result_Code.OK)
		testing.expect(t, len(strings.trim_space(tail)) > 0, "multi-statement SQL must expose non-empty tail")
		testing.expect_value(t, finalize(&stmt), Result_Code.OK)
	}

	// 7. Valid SELECT + FTS5 MATCH -> succeeds!
	{
		budget.ticks = 0
		valid_sql := `SELECT s.name FROM symbols s JOIN fts_symbols f ON f.rowid = s.id WHERE fts_symbols MATCH '"foo"'`
		stmt, tail, rc := prepare(&ro_db, valid_sql)
		testing.expect_value(t, rc, Result_Code.OK)
		testing.expect_value(t, tail, "")
		testing.expect_value(t, column_name(&stmt, 0), "name")
		testing.expect_value(t, step(&stmt), Result_Code.ROW)
		testing.expect_value(t, column_text(&stmt, 0), "foo")
		testing.expect_value(t, step(&stmt), Result_Code.DONE)
		testing.expect_value(t, finalize(&stmt), Result_Code.OK)
	}
}

@(test)
test_file_lock :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir := _make_temp_dir(t, "mimir_sqlite_lock_")
	defer _remove_temp_dir(tmp_dir)

	lock_path, path_err := os.join_path({tmp_dir, "index.lock"}, alloc)
	testing.expect_value(t, path_err, nil)
	defer delete(lock_path, alloc)

	l1, ok1 := lock_open(lock_path, alloc)
	testing.expect(t, ok1, "first lock_open must succeed")
	defer lock_close(&l1)

	l2, ok2 := lock_open(lock_path, alloc)
	testing.expect(t, ok2, "second lock_open must succeed")
	defer lock_close(&l2)

	l3, ok3 := lock_open(lock_path, alloc)
	testing.expect(t, ok3, "third lock_open must succeed")
	defer lock_close(&l3)

	// Two handles acquire shared locks simultaneously.
	testing.expect(t, lock_shared(&l1), "l1 shared lock must succeed")
	testing.expect(t, lock_shared(&l2), "l2 shared lock must succeed concurrently")

	// Exclusive try-lock must fail while any shared lock is held.
	testing.expect(t, !lock_try_exclusive(&l3), "l3 try_exclusive must fail while l1 & l2 hold shared locks")

	lock_unlock(&l1)
	testing.expect(t, !lock_try_exclusive(&l3), "l3 try_exclusive must still fail while l2 holds shared lock")

	lock_unlock(&l2)
	testing.expect(t, lock_try_exclusive(&l3), "l3 try_exclusive must succeed once all shared locks are released")

	// While exclusive lock is held, another try_exclusive must fail.
	testing.expect(t, !lock_try_exclusive(&l1), "l1 try_exclusive must fail while l3 holds exclusive lock")

	lock_unlock(&l3)
	testing.expect(t, lock_exclusive(&l1), "l1 blocking exclusive lock must succeed after l3 unlocks")
	lock_unlock(&l1)

	lock_close(&l1)
	lock_close(&l2)
	lock_close(&l3)

	// Sentinel lockfile must NEVER be unlinked by lock_close.
	testing.expect(t, os.exists(lock_path), "sentinel lockfile must remain on disk after lock_close")
}
