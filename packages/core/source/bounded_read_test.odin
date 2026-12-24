#+build linux, darwin, freebsd, netbsd, openbsd
package source

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import "mimir:span"

@(test)
test_read_file_bounded_fifo_devzero_and_oversized :: proc(t: ^testing.T) {
	// 1. Reject a FIFO (named pipe) immediately via O_NONBLOCK + S_IFREG in < 100ms!
	fifo_path := fmt.aprintf("/tmp/mimir_bounded_fifo_%d_%d.pipe", os.get_pid(), time.tick_now()._nsec)
	defer delete(fifo_path)
	fifo_cstr := strings.clone_to_cstring(fifo_path)
	defer delete(fifo_cstr)

	_ = os.remove(fifo_path)
	mk_res := posix.mkfifo(fifo_cstr, {.IRUSR, .IWUSR})
	testing.expect_value(t, mk_res, posix.result.OK)
	defer _ = os.remove(fifo_path)

	t0 := time.tick_now()
	fifo_data, fifo_err := read_file_bounded(fifo_path, 1024, context.allocator)
	fifo_ms := time.duration_milliseconds(time.tick_since(t0))
	testing.expect_value(t, fifo_err, Bounded_Read_Error.Not_Regular_File)
	testing.expect_value(t, len(fifo_data), 0)
	testing.expectf(t, fifo_ms < 100.0, "FIFO read_file_bounded must reject in < 100ms, took %.2fms", fifo_ms)

	// `load_file` must also reject the FIFO in < 100ms without hanging.
	t1 := time.tick_now()
	_, lf_fifo_err := load_file(span.Source_Id(1), fifo_path, context.allocator)
	lf_fifo_ms := time.duration_milliseconds(time.tick_since(t1))
	testing.expect_value(t, lf_fifo_err, Source_Error(Source_Limit_Error.Not_Regular_File))
	testing.expectf(t, lf_fifo_ms < 100.0, "FIFO load_file must reject in < 100ms, took %.2fms", lf_fifo_ms)

	// 2. Reject `/dev/zero` immediately as non-regular device in < 100ms!
	if os.exists("/dev/zero") {
		t2 := time.tick_now()
		dz_data, dz_err := read_file_bounded("/dev/zero", 4096, context.allocator)
		dz_ms := time.duration_milliseconds(time.tick_since(t2))
		testing.expect_value(t, dz_err, Bounded_Read_Error.Not_Regular_File)
		testing.expect_value(t, len(dz_data), 0)
		testing.expectf(t, dz_ms < 100.0, "/dev/zero read_file_bounded must reject in < 100ms, took %.2fms", dz_ms)
	}

	// 3. Reject a directory as non-regular.
	dir_data, dir_err := read_file_bounded("/tmp", 4096, context.allocator)
	testing.expect_value(t, dir_err, Bounded_Read_Error.Not_Regular_File)
	testing.expect_value(t, len(dir_data), 0)

	// 4. Reject oversized regular file (> max_bytes) in < 100ms with zero leaks.
	big_path := fmt.aprintf("/tmp/mimir_bounded_big_%d_%d.txt", os.get_pid(), time.tick_now()._nsec)
	defer delete(big_path)
	payload := make([]u8, 4096)
	defer delete(payload)
	for i in 0 ..< len(payload) {
		payload[i] = 'a'
	}
	werr := os.write_entire_file(big_path, payload)
	testing.expect_value(t, werr, nil)
	defer _ = os.remove(big_path)

	t3 := time.tick_now()
	over_data, over_err := read_file_bounded(big_path, 1024, context.allocator)
	over_ms := time.duration_milliseconds(time.tick_since(t3))
	testing.expect_value(t, over_err, Bounded_Read_Error.Too_Large)
	testing.expect_value(t, len(over_data), 0)
	testing.expectf(t, over_ms < 100.0, "oversized read_file_bounded must reject in < 100ms, took %.2fms", over_ms)

	// Exact-size regular file succeeds cleanly.
	exact_data, exact_err := read_file_bounded(big_path, 4096, context.allocator)
	testing.expect_value(t, exact_err, Bounded_Read_Error.None)
	testing.expect_value(t, len(exact_data), 4096)
	delete(exact_data)

	// 5. Empty 0-byte regular file returns (nil, .None) with zero allocations.
	empty_path := fmt.aprintf("/tmp/mimir_bounded_empty_%d_%d.txt", os.get_pid(), time.tick_now()._nsec)
	defer delete(empty_path)
	ewerr := os.write_entire_file(empty_path, "")
	testing.expect_value(t, ewerr, nil)
	defer _ = os.remove(empty_path)

	empty_data, empty_err := read_file_bounded(empty_path, 1024, context.allocator)
	testing.expect_value(t, empty_err, Bounded_Read_Error.None)
	testing.expect_value(t, len(empty_data), 0)

	// 6. Missing file and invalid NUL path return explicit errors.
	_, miss_err := read_file_bounded("/tmp/mimir_does_not_exist_999888777.ts", 1024, context.allocator)
	testing.expect_value(t, miss_err, Bounded_Read_Error.Not_Found)

	_, nul_err := read_file_bounded("abc\x00def", 1024, context.allocator)
	testing.expect_value(t, nul_err, Bounded_Read_Error.Invalid_Path)
}
