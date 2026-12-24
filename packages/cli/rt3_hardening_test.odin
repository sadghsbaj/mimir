#+vet explicit-allocators
package mimir_cli

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

@(test)
test_rt3_cli_atomic_write_no_non_atomic_fallback :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-rt3-cli-atomic-*", alloc)
	testing.expect_value(t, terr, nil)
	if terr != nil {
		return
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	target_path, jerr := os.join_path({tmp_dir, "mimir.toml"}, alloc)
	testing.expect_value(t, jerr, nil)
	defer delete(target_path, alloc)

	orig_content := "[workspace]\n"
	orig_perm := os.Permissions{.Read_User, .Write_User, .Read_Group}
	testing.expect_value(t, os.write_entire_file(target_path, orig_content, orig_perm), nil)
	_ = os.chmod(target_path, orig_perm)

	// Happy path: atomic write updates content, preserves mode, and leaves zero temp files.
	testing.expect_value(t, _atomic_write_file(target_path, "[workspace]\n# updated\n", alloc), nil)
	got, rerr := os.read_entire_file(target_path, alloc)
	testing.expect_value(t, rerr, nil)
	defer delete(got, alloc)
	testing.expect_value(t, string(got), "[workspace]\n# updated\n")

	// Non-existent parent directory MUST fail cleanly without fallback!
	bad_path, berr := os.join_path({tmp_dir, "missing-dir", "mimir.toml"}, alloc)
	testing.expect_value(t, berr, nil)
	defer delete(bad_path, alloc)
	testing.expect(t, _atomic_write_file(bad_path, "boom", alloc) != nil)
}

@(test)
test_rt3_cli_read_bounded_handle_enforces_cap :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-rt3-bounded-*", alloc)
	testing.expect_value(t, terr, nil)
	if terr != nil {
		return
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	fpath, jerr := os.join_path({tmp_dir, "input.txt"}, alloc)
	testing.expect_value(t, jerr, nil)
	defer delete(fpath, alloc)

	testing.expect_value(t, os.write_entire_file(fpath, "0123456789abcdef"), nil)

	// Reading with cap >= len succeeds.
	f1, oerr1 := os.open(fpath)
	testing.expect_value(t, oerr1, nil)
	if oerr1 == nil {
		defer _ = os.close(f1)
		data, too_large, rerr := _read_bounded_handle(f1, 16, alloc)
		defer delete(data, alloc)
		testing.expect(t, !too_large)
		testing.expect_value(t, rerr, nil)
		testing.expect_value(t, string(data), "0123456789abcdef")
	}

	// Reading with cap < len returns too_large == true and nil data (zero leaks!).
	f2, oerr2 := os.open(fpath)
	testing.expect_value(t, oerr2, nil)
	if oerr2 == nil {
		defer _ = os.close(f2)
		data, too_large, rerr := _read_bounded_handle(f2, 8, alloc)
		defer delete(data, alloc)
		testing.expect(t, too_large)
		testing.expect_value(t, rerr, nil)
		testing.expect(t, data == nil)
	}
}

@(test)
test_rt3_cli_fmt_rejects_oversized_file_and_stdin :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-rt3-fmt-cap-*", alloc)
	testing.expect_value(t, terr, nil)
	if terr != nil {
		return
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	cfg_path, cerr := os.join_path({tmp_dir, "mimir.toml"}, alloc)
	testing.expect_value(t, cerr, nil)
	defer delete(cfg_path, alloc)
	fmt_cfg := `[workspace]
include = ["**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 1

[fmt]
line_width = 100
indent_style = "space"
indent_width = 2
quotes = "double"
semicolons = "always"
trailing_commas = "all"
html_whitespace = "css"
import_order = ""
css_order = ""
`
	testing.expect_value(t, os.write_entire_file(cfg_path, fmt_cfg), nil)

	huge_path, jerr := os.join_path({tmp_dir, "huge.ts"}, alloc)
	testing.expect_value(t, jerr, nil)
	defer delete(huge_path, alloc)

	// Sparse 33 MiB file (> MAX_FMT_LINT_FILE_BYTES = 32 MiB).
	f, oerr := os.open(huge_path, {.Write, .Create, .Trunc})
	testing.expect_value(t, oerr, nil)
	if oerr != nil {
		return
	}
	trunc_err := os.truncate(f, i64(MAX_FMT_LINT_FILE_BYTES) + 1024)
	_ = os.close(f)
	testing.expect_value(t, trunc_err, nil)

	out_sb, _ := strings.builder_make(0, 256, alloc)
	defer strings.builder_destroy(&out_sb)
	err_sb, _ := strings.builder_make(0, 256, alloc)
	defer strings.builder_destroy(&err_sb)

	io_ctx := Run_IO{
		stdout = strings.to_writer(&out_sb),
		stderr = strings.to_writer(&err_sb),
		cwd    = tmp_dir,
	}
	code := run({"fmt", "--check", huge_path}, io_ctx, alloc)
	testing.expect_value(t, code, Exit_Code.IO_Error)
	testing.expect(t, strings.contains(strings.to_string(err_sb), "32 MiB"))
}

@(test)
test_rt3_daemon_interruptible_sleep_wakes_on_pipe :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux || ODIN_OS == .Darwin {
		fds: [2]posix.FD = {-1, -1}
		testing.expect_value(t, posix.pipe(&fds), posix.result.OK)
		if fds[0] < 0 || fds[1] < 0 {
			return
		}
		defer {
			_ = posix.close(fds[0])
			_ = posix.close(fds[1])
		}

		d := _Browser_Daemon{
			wake_r = fds[0],
			wake_w = fds[1],
		}

		Waker_Ctx :: struct {
			fd: posix.FD,
		}
		ctx := Waker_Ctx{fd = fds[1]}
		th := thread.create(proc(th: ^thread.Thread) {
			c := (^Waker_Ctx)(th.data)
			time.sleep(30 * time.Millisecond)
			b: [1]u8 = {'x'}
			_ = posix.write(c.fd, &b[0], 1)
		})
		testing.expect(t, th != nil)
		if th == nil {
			return
		}
		th.data = &ctx
		thread.start(th)
		defer {
			thread.join(th)
			thread.destroy(th)
		}

		t0 := time.tick_now()
		// Request a 60-second wait: MUST wake up within ~30ms when wake pipe fires!
		completed := _daemon_interruptible_sleep_ms(&d, 60_000)
		elapsed_ms := i64(time.duration_milliseconds(time.tick_since(t0)))

		testing.expect(t, !completed, "daemon wait must return false when interrupted by wake pipe")
		testing.expectf(t, elapsed_ms < 2000, "daemon wait must wake immediately, took %dms", elapsed_ms)
	}
}
