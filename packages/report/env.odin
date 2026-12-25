#+vet explicit-allocators
package mimir_report

import "core:crypto/hash"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:time"
import test_core "mimir_test:core"

// =============================================================================
// Build Metadata & Freshness Verification
// =============================================================================

@(require_results)
current_build_info :: proc "contextless" () -> Binary_Build_Info {
	return Binary_Build_Info{
		version     = MIMIR_VERSION,
		git_sha     = MIMIR_GIT_SHA,
		commit_time = MIMIR_COMMIT_TIME,
		build_time  = MIMIR_BUILD_TIME,
		git_dirty   = MIMIR_GIT_DIRTY == "true",
	}
}

// Parse an RFC3339 timestamp with either 'Z'/'z' or '±HH:MM' offset into exact UTC Unix seconds.
@(require_results)
parse_rfc3339_utc_unix :: proc "contextless" (s: string) -> (i64, bool) {
	// Minimum valid RFC3339: "YYYY-MM-DDTHH:MM:SSZ" (20 bytes).
	if len(s) < 20 {
		return 0, false
	}
	if s[4] != '-' || s[7] != '-' || (s[10] != 'T' && s[10] != 't' && s[10] != ' ') ||
	   s[13] != ':' || s[16] != ':' {
		return 0, false
	}

	year, y_ok := _parse_fixed_digits(s[0:4])
	month, mo_ok := _parse_fixed_digits(s[5:7])
	day, d_ok := _parse_fixed_digits(s[8:10])
	hour, h_ok := _parse_fixed_digits(s[11:13])
	minute, mi_ok := _parse_fixed_digits(s[14:16])
	sec, s_ok := _parse_fixed_digits(s[17:19])
	if !y_ok || !mo_ok || !d_ok || !h_ok || !mi_ok || !s_ok {
		return 0, false
	}
	if month < 1 || month > 12 || hour > 23 || minute > 59 || sec > 59 {
		return 0, false
	}
	max_day := _days_in_month(year, month)
	if day < 1 || day > max_day {
		return 0, false
	}

	idx := 19
	if idx < len(s) && s[idx] == '.' {
		idx += 1
		frac_digits := 0
		for idx < len(s) && s[idx] >= '0' && s[idx] <= '9' {
			idx += 1
			frac_digits += 1
		}
		if frac_digits == 0 || frac_digits > 9 {
			return 0, false
		}
	}

	if idx >= len(s) {
		return 0, false
	}

	offset_secs: i64 = 0
	tz := s[idx:]
	if len(tz) == 1 && (tz[0] == 'Z' || tz[0] == 'z') {
		offset_secs = 0
	} else if len(tz) == 6 && (tz[0] == '+' || tz[0] == '-') && tz[3] == ':' {
		oh, oh_ok := _parse_fixed_digits(tz[1:3])
		om, om_ok := _parse_fixed_digits(tz[4:6])
		if !oh_ok || !om_ok || oh > 23 || om > 59 {
			return 0, false
		}
		mag := i64(oh) * 3600 + i64(om) * 60
		offset_secs = mag if tz[0] == '+' else -mag
	} else {
		return 0, false
	}

	days := _days_from_civil(i64(year), i64(month), i64(day))
	local_secs := days * 86400 + i64(hour) * 3600 + i64(minute) * 60 + i64(sec)
	return local_secs - offset_secs, true
}

// Format a time.Time in UTC RFC3339 format ("YYYY-MM-DDTHH:MM:SSZ").
@(require_results)
format_utc_rfc3339 :: proc(t: time.Time, allocator: mem.Allocator) -> string {
	y, mo, d := time.date(t)
	h, mi, s := time.clock_from_time(t)
	return fmt.aprintf(
		"%04d-%02d-%02dT%02d:%02d:%02dZ",
		y,
		int(mo),
		d,
		h,
		mi,
		s,
		allocator = allocator,
	)
}

// Evaluate whether the currently running mimir binary includes the fix recorded on a report.
@(require_results)
check_binary_freshness :: proc "contextless" (
	meta: ^Report_Meta,
	build: Binary_Build_Info,
	current_bin_sha256: string,
) -> Binary_Fix_Status {
	if meta == nil || meta.status != .Fixed {
		return .Not_Applicable
	}
	if len(meta.fixed_in_commit) == 0 && len(meta.fixed_at) == 0 {
		return .Unknown_Remote
	}
	if len(build.git_sha) == 0 && len(build.commit_time) == 0 && len(build.build_time) == 0 {
		return .Unknown_Dev
	}
	if _hex_prefix_match(build.git_sha, meta.fixed_in_commit) {
		return .Included_Exact
	}
	if len(meta.mimir_bin_sha256) > 0 && len(current_bin_sha256) > 0 &&
	   current_bin_sha256 == meta.mimir_bin_sha256 {
		return .Outdated
	}

	if build_ct, b_ok := parse_rfc3339_utc_unix(build.commit_time); b_ok {
		if fixed_ct, f_ok := parse_rfc3339_utc_unix(meta.fixed_commit_time); f_ok {
			if build_ct > fixed_ct {
				return .Likely_Included
			}
			if build_ct < fixed_ct {
				return .Outdated
			}
		}
	}

	if build_bt, b_ok := parse_rfc3339_utc_unix(build.build_time); b_ok {
		if fixed_at, f_ok := parse_rfc3339_utc_unix(meta.fixed_at); f_ok {
			if build_bt >= fixed_at {
				return .Likely_Included
			}
			return .Outdated
		}
	}

	return .Unknown_Dev
}

// =============================================================================
// Environment Collection
// =============================================================================

@(require_results)
current_os_arch :: proc "contextless" () -> string {
	os_name :: #config(MIMIR_TEST_OS, "")
	_ = os_name
	when ODIN_OS == .Linux {
		OS_STR :: "linux"
	} else when ODIN_OS == .Darwin {
		OS_STR :: "darwin"
	} else when ODIN_OS == .Windows {
		OS_STR :: "windows"
	} else {
		OS_STR :: "unknown"
	}

	when ODIN_ARCH == .arm64 {
		ARCH_STR :: "arm64"
	} else when ODIN_ARCH == .amd64 {
		ARCH_STR :: "amd64"
	} else {
		ARCH_STR :: "unknown"
	}

	return OS_STR + "/" + ARCH_STR
}

// Collect current environment metadata for attaching to a report or verification event.
@(require_results)
collect_env :: proc(project_root: string, allocator: mem.Allocator) -> Env_Info {
	build := current_build_info()

	proj_name := ""
	if len(project_root) > 0 {
		trimmed := strings.trim_right(project_root, "/\\")
		base := os.base(trimmed)
		if len(base) > 0 && base != "." && base != "/" {
			proj_name = _clone_str_or_empty(base, allocator)
		}
	}
	if len(proj_name) == 0 {
		proj_name = _clone_str_or_empty("unknown", allocator)
	}

	proj_rev := _git_short_rev(project_root, allocator)
	bin_sha := _current_executable_sha256(allocator)
	now_str := format_utc_rfc3339(time.now(), allocator)

	return Env_Info{
		project          = proj_name,
		project_rev      = proj_rev,
		mimir_version    = _clone_str_or_empty(build.version, allocator),
		mimir_git_sha    = _clone_str_or_empty(build.git_sha, allocator),
		mimir_bin_sha256 = bin_sha,
		os_arch          = _clone_str_or_empty(current_os_arch(), allocator),
		now_rfc3339      = now_str,
		allocator        = allocator,
	}
}

// =============================================================================
// Internal Helpers
// =============================================================================

@(private = "file", require_results)
_parse_fixed_digits :: proc "contextless" (s: string) -> (int, bool) {
	if len(s) == 0 {
		return 0, false
	}
	val := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		val = val * 10 + int(c - '0')
	}
	return val, true
}

@(private = "file", require_results)
_is_leap_year :: proc "contextless" (y: int) -> bool {
	return (y % 4 == 0 && y % 100 != 0) || (y % 400 == 0)
}

@(private = "file", require_results)
_days_in_month :: proc "contextless" (y, m: int) -> int {
	switch m {
	case 1, 3, 5, 7, 8, 10, 12:
		return 31
	case 4, 6, 9, 11:
		return 30
	case 2:
		return 29 if _is_leap_year(y) else 28
	}
	return 0
}

// Howard Hinnant's exact civil-date to days-since-1970-01-01 algorithm.
@(private = "file", require_results)
_days_from_civil :: proc "contextless" (y_in, m, d: i64) -> i64 {
	y := y_in - (1 if m <= 2 else 0)
	era := (y if y >= 0 else y - 399) / 400
	yoe := y - era * 400
	m_adj := m + (9 if m <= 2 else -3)
	doy := (153 * m_adj + 2) / 5 + d - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return era * 146097 + doe - 719468
}

@(private = "file", require_results)
_hex_prefix_match :: proc "contextless" (a, b: string) -> bool {
	min_len := len(a) if len(a) < len(b) else len(b)
	if min_len < 7 {
		return false
	}
	for i in 0 ..< len(a) {
		if !_is_hex_digit(a[i]) {
			return false
		}
	}
	for i in 0 ..< len(b) {
		if !_is_hex_digit(b[i]) {
			return false
		}
	}
	return _eq_ascii_ci(a[:min_len], b[:min_len])
}

@(private = "file", require_results)
_is_hex_digit :: proc "contextless" (c: u8) -> bool {
	return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
}

@(private = "file", require_results)
_current_executable_sha256 :: proc(allocator: mem.Allocator) -> string {
	exe_path, perr := os.get_executable_path(allocator)
	if perr != nil || len(exe_path) == 0 {
		if len(exe_path) > 0 {
			delete(exe_path, allocator)
		}
		return ""
	}
	defer delete(exe_path, allocator)

	digest, herr := hash.hash_file_by_name(.SHA256, exe_path, false, allocator)
	if herr != nil || len(digest) == 0 {
		if len(digest) > 0 {
			delete(digest, allocator)
		}
		return ""
	}
	defer delete(digest, allocator)

	return _bytes_to_lower_hex(digest, allocator)
}

@(private = "package", require_results)
_bytes_to_lower_hex :: proc(data: []u8, allocator: mem.Allocator) -> string {
	hex := "0123456789abcdef"
	buf, err := make([]u8, len(data) * 2, allocator)
	if err != .None {
		return ""
	}
	for b, i in data {
		buf[i * 2] = hex[(b >> 4) & 0x0f]
		buf[i * 2 + 1] = hex[b & 0x0f]
	}
	return string(buf)
}

@(private = "package", require_results)
_run_short_git_cmd :: proc(
	working_dir: string,
	args: []string,
	allocator: mem.Allocator,
) -> (
	string,
	bool,
) {
	if len(working_dir) == 0 || !os.is_directory(working_dir) {
		return "", false
	}
	tmp_dir, terr := os.make_directory_temp("", "mimir-git-*", allocator)
	if terr != nil {
		return "", false
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, allocator)
	}

	out_path, jerr := os.join_path({tmp_dir, "out.txt"}, allocator)
	if jerr != .None {
		return "", false
	}
	defer delete(out_path, allocator)

	argv, aerr := make([]string, len(args) + 1, allocator)
	if aerr != .None {
		return "", false
	}
	defer delete(argv, allocator)
	argv[0] = "git"
	for arg, i in args {
		argv[i + 1] = arg
	}

	res := test_core.run_command_with_pgid_timeout(
		test_core.Proc_Options{
			argv          = argv,
			working_dir   = working_dir,
			stdout_path   = out_path,
			timeout_ms    = 2_000,
			kill_grace_ms = 250,
		},
		allocator,
	)
	if res.err != .None || res.timed_out || !res.exited || res.exit_code != 0 {
		return "", false
	}

	raw, rerr := read_regular_file_bounded(out_path, 4096, allocator)
	if !report_err_ok(rerr) {
		report_error_destroy(&rerr)
		return "", false
	}
	defer delete(raw, allocator)

	trimmed := strings.trim_space(string(raw))
	if len(trimmed) == 0 {
		return "", false
	}
	return _clone_str_or_empty(trimmed, allocator), true
}

@(private = "file", require_results)
_git_short_rev :: proc(project_root: string, allocator: mem.Allocator) -> string {
	rev, ok := _run_short_git_cmd(project_root, {"rev-parse", "--short=12", "HEAD"}, allocator)
	if !ok {
		return ""
	}
	return rev
}
