#+vet explicit-allocators
package browser_proc

import "core:fmt"
import "core:mem"
import "core:net"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:unicode/utf8"
import bws "mimir_browser:ws"

@(private = "file")
MAX_DEV_SERVER_SCAN_BYTES :: 64 * 1024

@(private = "file")
DEV_SERVER_IDLE_FLUSH :: 250 * time.Millisecond

@(private = "file")
HTTPS_UNSUPPORTED_DETAIL :: "HTTPS readiness probe is not supported for local E2E dev servers; use http://"

// Bind an ephemeral loopback TCP port via the OS, read the assigned port, and immediately release it.
@(require_results)
reserve_ephemeral_loopback_port :: proc() -> (int, Proc_Error) {
	sock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if lerr != nil {
		return 0, .Spawn_Failed
	}
	ep, eperr := net.bound_endpoint(sock)
	net.close(sock)
	if eperr != nil || ep.port <= 0 || ep.port > 65535 {
		return 0, .Spawn_Failed
	}
	return ep.port, .None
}

@(require_results)
build_ready_url :: proc(base_url: string, ready_path: string, allocator: mem.Allocator) -> (string, Proc_Error) {
	base := strings.trim_right(strings.trim_space(base_url), "/")
	if len(base) == 0 {
		return "", .Invalid_Args
	}
	rp := strings.trim_space(ready_path)
	if len(rp) == 0 {
		rp = "/"
	}
	if rp[0] != '/' {
		joined, err := strings.concatenate({base, "/", rp}, allocator)
		if err != .None {
			return "", .Alloc_Failed
		}
		return joined, .None
	}
	joined, err := strings.concatenate({base, rp}, allocator)
	if err != .None {
		return "", .Alloc_Failed
	}
	return joined, .None
}

// Strip ANSI CSI (`\x1b\[[0-9:;<=>?]*[ -/]*[@-~]`) and OSC (`\x1b]...(?:\x07|\x1b\\)`) escape sequences.
// Returns a slice of `raw` with `owned = false` on the fast path when no ESC byte is present.
@(private = "file", require_results)
strip_ansi_csi :: proc(raw: string, allocator: mem.Allocator) -> (clean: string, owned: bool) {
	if strings.index_byte(raw, 0x1b) < 0 {
		return raw, false
	}
	b := strings.builder_make(0, len(raw), allocator)
	i := 0
	for i < len(raw) {
		if raw[i] == 0x1b && i + 1 < len(raw) {
			if raw[i + 1] == '[' {
				j := i + 2
				for j < len(raw) && raw[j] >= 0x30 && raw[j] <= 0x3F {
					j += 1
				}
				for j < len(raw) && raw[j] >= 0x20 && raw[j] <= 0x2F {
					j += 1
				}
				if j < len(raw) && raw[j] >= 0x40 && raw[j] <= 0x7E {
					i = j + 1
					continue
				}
			} else if raw[i + 1] == ']' {
				j := i + 2
				found_term := false
				for j < len(raw) {
					if raw[j] == 0x07 {
						i = j + 1
						found_term = true
						break
					}
					if raw[j] == 0x1b && j + 1 < len(raw) && raw[j + 1] == '\\' {
						i = j + 2
						found_term = true
						break
					}
					if raw[j] == '\n' || raw[j] == '\r' {
						break
					}
					j += 1
				}
				if found_term {
					continue
				}
			}
		}
		strings.write_byte(&b, raw[i])
		i += 1
	}
	return strings.to_string(b), true
}

@(private = "file", require_results)
is_trailing_url_punct :: proc "contextless" (b: u8) -> bool {
	switch b {
	case '/', ',', ')', ']', '.', '"', '\'':
		return true
	}
	return false
}

@(private = "file", require_results)
is_ascii_scheme_char :: proc "contextless" (b: u8) -> bool {
	return (b >= 'a' && b <= 'z') ||
		(b >= 'A' && b <= 'Z') ||
		(b >= '0' && b <= '9') ||
		b == '+' || b == '-' || b == '.'
}

@(private = "file", require_results)
is_url_token_stop :: proc "contextless" (b: u8) -> bool {
	if b <= 0x20 || b >= 0x7F {
		return true
	}
	switch b {
	case '"', '\'', '<', '>', '{', '}', '|', '\\', '`', '(', ')', ',', ';':
		return true
	}
	return false
}

@(private = "file", require_results)
parse_strict_port :: proc "contextless" (s: string) -> (int, bool) {
	if len(s) == 0 || len(s) > 5 || s[0] == '0' {
		return 0, false
	}
	val := 0
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch < '0' || ch > '9' {
			return 0, false
		}
		val = val * 10 + int(ch - '0')
		if val > 65535 {
			return 0, false
		}
	}
	if val <= 0 || val > 65535 {
		return 0, false
	}
	return val, true
}

@(private = "file", require_results)
ascii_iequal_localhost :: proc "contextless" (s: string) -> bool {
	if len(s) != 9 {
		return false
	}
	target := "localhost"
	for i in 0 ..< 9 {
		b := s[i]
		if b >= 'A' && b <= 'Z' {
			b += 32
		}
		if b != target[i] {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
match_http_scheme_prefix :: proc "contextless" (s: string) -> (scheme: string, scheme_len: int, ok: bool) {
	if len(s) >= 7 &&
	   (s[0] == 'h' || s[0] == 'H') &&
	   (s[1] == 't' || s[1] == 'T') &&
	   (s[2] == 't' || s[2] == 'T') &&
	   (s[3] == 'p' || s[3] == 'P') {
		if s[4] == ':' && s[5] == '/' && s[6] == '/' {
			return "http", 7, true
		}
		if len(s) >= 8 &&
		   (s[4] == 's' || s[4] == 'S') &&
		   s[5] == ':' && s[6] == '/' && s[7] == '/' {
			return "https", 8, true
		}
	}
	return "", 0, false
}

@(private = "file", require_results)
has_https_scheme :: proc "contextless" (s: string) -> bool {
	scheme, _, ok := match_http_scheme_prefix(s)
	return ok && scheme == "https"
}

@(private = "file", require_results)
find_ascii_http_ci :: proc "contextless" (s: string) -> int {
	if len(s) < 7 {
		return -1
	}
	for i := 0; i <= len(s) - 7; i += 1 {
		b0 := s[i]
		if b0 != 'h' && b0 != 'H' {
			continue
		}
		if (s[i + 1] == 't' || s[i + 1] == 'T') &&
		   (s[i + 2] == 't' || s[i + 2] == 'T') &&
		   (s[i + 3] == 'p' || s[i + 3] == 'P') {
			return i
		}
	}
	return -1
}

// Validate and canonicalize a candidate dev-server URL.
// Enforces loopback-only SSRF rules: scheme must be `http://` or `https://` (case-insensitive,
// canonicalized to lowercase), host must be `127.0.0.1`, `localhost`, or `[::1]`, and explicit
// port must be in `1..=65535`.
// Strips trailing `/` and trailing punctuation (`,`, `)`, `]`, `.`, `"`, `'`).
// Returns canonical `scheme://host:port` (no trailing slash) + parsed port.
@(private = "file", require_results)
parse_and_validate_loopback_url :: proc(
	raw: string,
	allocator: mem.Allocator,
) -> (canon_url: string, port: int, ok: bool) {
	s := strings.trim_space(raw)
	for len(s) > 0 && is_trailing_url_punct(s[len(s) - 1]) {
		s = s[:len(s) - 1]
	}
	if len(s) == 0 {
		return "", 0, false
	}
	for i in 0 ..< len(s) {
		if s[i] <= 0x20 || s[i] >= 0x7F {
			return "", 0, false
		}
	}

	scheme, scheme_len, scheme_ok := match_http_scheme_prefix(s)
	if !scheme_ok {
		return "", 0, false
	}
	rest := s[scheme_len:]
	if len(rest) == 0 {
		return "", 0, false
	}

	auth_end := len(rest)
	for i in 0 ..< len(rest) {
		if rest[i] == '/' || rest[i] == '?' || rest[i] == '#' {
			auth_end = i
			break
		}
	}
	authority := rest[:auth_end]
	if len(authority) == 0 {
		return "", 0, false
	}
	// Block userinfo SSRF tricks like `http://localhost:80@evil.com`.
	if strings.index_byte(authority, '@') >= 0 {
		return "", 0, false
	}

	canon_host: string
	port_str: string
	if authority[0] == '[' {
		close_idx := strings.index_byte(authority, ']')
		if close_idx < 0 {
			return "", 0, false
		}
		if authority[1:close_idx] != "::1" {
			return "", 0, false
		}
		after := authority[close_idx + 1:]
		if len(after) < 2 || after[0] != ':' {
			return "", 0, false
		}
		canon_host = "[::1]"
		port_str = after[1:]
	} else {
		colon := strings.index_byte(authority, ':')
		if colon <= 0 || colon + 1 >= len(authority) {
			return "", 0, false
		}
		host := authority[:colon]
		port_str = authority[colon + 1:]
		if host == "127.0.0.1" {
			canon_host = "127.0.0.1"
		} else if ascii_iequal_localhost(host) {
			canon_host = "localhost"
		} else {
			return "", 0, false
		}
	}

	parsed_port, port_ok := parse_strict_port(port_str)
	if !port_ok {
		return "", 0, false
	}

	url_out := fmt.aprintf("%s://%s:%d", scheme, canon_host, parsed_port, allocator = allocator)
	return url_out, parsed_port, true
}

@(private = "file", require_results)
scan_line_for_loopback_url :: proc(
	line: string,
	allocator: mem.Allocator,
) -> (url: string, port: int, ok: bool) {
	pos := 0
	for pos < len(line) {
		rel := find_ascii_http_ci(line[pos:])
		if rel < 0 {
			break
		}
		idx := pos + rel
		if idx > 0 && is_ascii_scheme_char(line[idx - 1]) {
			pos = idx + 4
			continue
		}
		tail := line[idx:]
		_, scheme_len, scheme_ok := match_http_scheme_prefix(tail)
		if !scheme_ok {
			pos = idx + 4
			continue
		}
		end := scheme_len
		in_ipv6_bracket := end < len(tail) && tail[end] == '['
		if in_ipv6_bracket {
			end += 1
		}
		for end < len(tail) {
			ch := tail[end]
			if is_url_token_stop(ch) {
				break
			}
			if in_ipv6_bracket {
				if ch == '[' {
					break
				}
				if ch == ']' {
					in_ipv6_bracket = false
					end += 1
					continue
				}
			} else if ch == ']' || ch == '[' {
				break
			}
			end += 1
		}
		if canon, p, valid := parse_and_validate_loopback_url(tail[:end], allocator); valid {
			return canon, p, true
		}
		pos = idx + scheme_len
	}
	return "", 0, false
}

@(private = "file", require_results)
extract_dev_server_url_compiled :: proc(
	raw_output: string,
	has_custom_re: bool,
	custom_re: ^URL_Regex,
	custom_sc: ^Pike_Scratch,
	allocator: mem.Allocator,
) -> (url: string, port: int, ok: bool) {
	if len(raw_output) == 0 {
		return "", 0, false
	}

	clean, clean_owned := strip_ansi_csi(raw_output, allocator)
	defer if clean_owned {
		delete(clean, allocator)
	}

	if has_custom_re {
		pos := 0
		for pos < len(clean) {
			end := pos
			for end < len(clean) && clean[end] != '\n' && clean[end] != '\r' {
				end += 1
			}
			line := clean[pos:end]
			pos = end + 1
			if len(line) == 0 {
				continue
			}

			search_off := 0
			for search_off <= len(line) {
				candidate, m_start, m_end, matched := url_regex_match_line_from(
					custom_re,
					custom_sc,
					line,
					search_off,
				)
				if !matched {
					break
				}
				if canon_url, parsed_port, valid := parse_and_validate_loopback_url(candidate, allocator); valid {
					return canon_url, parsed_port, true
				}
				if m_end > m_start {
					search_off = m_end
				} else {
					base := max(search_off, m_start)
					if base >= len(line) {
						break
					}
					_, step := utf8.decode_rune_in_string(line[base:])
					if step <= 0 {
						step = 1
					}
					search_off = base + step
				}
			}
		}
		return "", 0, false
	}

	pos := 0
	for pos < len(clean) {
		end := pos
		for end < len(clean) && clean[end] != '\n' && clean[end] != '\r' {
			end += 1
		}
		line := clean[pos:end]
		pos = end + 1
		if len(line) == 0 {
			continue
		}
		if canon_url, parsed_port, valid := scan_line_for_loopback_url(line, allocator); valid {
			return canon_url, parsed_port, true
		}
	}
	return "", 0, false
}

// Extract the dynamically bound loopback base URL from dev-server output.
// Strips ANSI CSI/OSC escape sequences, scans line-by-line (using `custom_pattern` compiled via
// `mimir:regex` when provided, or the built-in loopback scanner otherwise), and enforces
// loopback-only SSRF rules.
// Returns canonical `scheme://host:port` (no trailing slash) + parsed port.
@(require_results)
extract_dev_server_url :: proc(
	raw_output: string,
	custom_pattern: string,
	allocator: mem.Allocator,
) -> (url: string, port: int, ok: bool) {
	if len(raw_output) == 0 {
		return "", 0, false
	}

	if len(custom_pattern) > 0 {
		re, re_ok := url_regex_compile(custom_pattern, allocator)
		if !re_ok {
			return "", 0, false
		}
		defer url_regex_destroy(&re)

		sc, sc_ok := pike_scratch_init(&re, allocator)
		if !sc_ok {
			return "", 0, false
		}
		defer pike_scratch_destroy(&sc)

		return extract_dev_server_url_compiled(raw_output, true, &re, &sc, allocator)
	}

	return extract_dev_server_url_compiled(raw_output, false, nil, nil, allocator)
}

@(private = "file", require_results)
has_port_placeholder :: proc(opts: Dev_Server_Options) -> bool {
	if strings.contains(opts.url, "{port}") {
		return true
	}
	for arg in opts.start_command {
		if strings.contains(arg, "{port}") {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
replace_port_placeholder_alloc :: proc(
	s: string,
	port_str: string,
	allocator: mem.Allocator,
) -> (string, mem.Allocator_Error) {
	if !strings.contains(s, "{port}") {
		return strings.clone(s, allocator)
	}
	replaced, was_alloc := strings.replace_all(s, "{port}", port_str, allocator)
	if !was_alloc {
		return "", .Out_Of_Memory
	}
	return replaced, .None
}

@(private = "file", require_results)
build_env_with_e2e_port :: proc(
	base_env: []string,
	port: int,
	allocator: mem.Allocator,
) -> (env_out: []string, port_entry: string, err: Proc_Error) {
	keep_count := 0
	for entry in base_env {
		if !strings.has_prefix(entry, "MIMIR_E2E_PORT=") {
			keep_count += 1
		}
	}
	out, merr := make([]string, keep_count + 1, allocator)
	if merr != .None {
		return nil, "", .Alloc_Failed
	}
	idx := 0
	for entry in base_env {
		if !strings.has_prefix(entry, "MIMIR_E2E_PORT=") {
			out[idx] = entry
			idx += 1
		}
	}
	port_kv := fmt.aprintf("MIMIR_E2E_PORT=%d", port, allocator = allocator)
	out[idx] = port_kv
	return out, port_kv, .None
}

@(private = "file", require_results)
parse_static_url_port :: proc(raw_url: string) -> int {
	if parsed, perr := bws.parse_url(raw_url); perr == .None {
		return parsed.port
	}
	s := strings.trim_space(raw_url)
	if !strings.has_prefix(s, "https://") {
		return 0
	}
	rest := s[8:]
	auth_end := len(rest)
	for i in 0 ..< len(rest) {
		if rest[i] == '/' || rest[i] == '?' || rest[i] == '#' {
			auth_end = i
			break
		}
	}
	authority := rest[:auth_end]
	if len(authority) == 0 {
		return 0
	}
	if authority[0] == '[' {
		close_idx := strings.index_byte(authority, ']')
		if close_idx < 0 {
			return 0
		}
		after := authority[close_idx + 1:]
		if len(after) == 0 {
			return 443
		}
		if after[0] != ':' {
			return 0
		}
		p, ok := parse_strict_port(after[1:])
		return p if ok else 0
	}
	if colon := strings.index_byte(authority, ':'); colon >= 0 {
		p, ok := parse_strict_port(authority[colon + 1:])
		return p if ok else 0
	}
	return 443
}

@(private = "file")
PORT_CONFLICT_HINT_PREFIX :: "hint: port already in use;"

@(private = "file")
LISTENER_ALIVE_HINT_PREFIX :: "hint: a server is already responding at"

@(private = "file", require_results)
is_ascii_alnum :: proc "contextless" (b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9')
}

@(private = "file", require_results)
is_ascii_hex :: proc "contextless" (b: u8) -> bool {
	return (b >= '0' && b <= '9') || (b >= 'a' && b <= 'f') || (b >= 'A' && b <= 'F')
}

@(private = "file", require_results)
ascii_lower_byte :: proc "contextless" (b: u8) -> u8 {
	if b >= 'A' && b <= 'Z' {
		return b + ('a' - 'A')
	}
	return b
}

@(private = "file", require_results)
contains_ascii_ci :: proc "contextless" (haystack: string, needle_lower: string) -> int {
	if len(needle_lower) == 0 || len(needle_lower) > len(haystack) {
		return -1
	}
	limit := len(haystack) - len(needle_lower)
	for i := 0; i <= limit; i += 1 {
		matched := true
		for j := 0; j < len(needle_lower); j += 1 {
			if ascii_lower_byte(haystack[i + j]) != needle_lower[j] {
				matched = false
				break
			}
		}
		if matched {
			return i
		}
	}
	return -1
}

@(private = "file", require_results)
has_prefix_ascii_ci :: proc "contextless" (s: string, prefix_lower: string) -> bool {
	if len(prefix_lower) > len(s) {
		return false
	}
	for i := 0; i < len(prefix_lower); i += 1 {
		if ascii_lower_byte(s[i]) != prefix_lower[i] {
			return false
		}
	}
	return true
}

// Parse a strict port number starting immediately at `start` (NO whitespace skipped),
// enforcing a non-alphanumeric trailing boundary and rejecting decimals or `:digits` timestamps/line:col.
@(private = "file", require_results)
parse_port_digits_strict :: proc "contextless" (s: string, start: int) -> (int, bool) {
	i := start
	for i < len(s) && s[i] >= '0' && s[i] <= '9' {
		i += 1
	}
	if i == start || i - start > 5 {
		return 0, false
	}
	if i < len(s) {
		next := s[i]
		if is_ascii_alnum(next) || next == '.' {
			return 0, false
		}
		if next == ':' && i + 1 < len(s) && s[i + 1] >= '0' && s[i + 1] <= '9' {
			return 0, false
		}
	}
	return parse_strict_port(s[start:i])
}

// Find the next word-bounded ASCII case-insensitive occurrence of "port" at index >= `from`.
// Rejects substrings inside words like "import", "export", "report", "support", "viewport", "ports".
@(private = "file", require_results)
find_word_bounded_port :: proc "contextless" (line: string, from: int) -> int {
	if from < 0 || from + 4 > len(line) {
		return -1
	}
	for i := from; i + 4 <= len(line); i += 1 {
		if ascii_lower_byte(line[i]) == 'p' &&
		   ascii_lower_byte(line[i + 1]) == 'o' &&
		   ascii_lower_byte(line[i + 2]) == 'r' &&
		   ascii_lower_byte(line[i + 3]) == 't' {
			left_ok := i == 0 || !is_ascii_alnum(line[i - 1])
			right_ok := i + 4 == len(line) || !is_ascii_alnum(line[i + 4])
			if left_ok && right_ok {
				return i
			}
		}
	}
	return -1
}

// Extract a port number immediately after a word-bounded "port" token, allowing optional ":"
// and horizontal spaces/tabs (e.g. "Port 5173", "Port: 5173", "port:5173").
@(private = "file", require_results)
extract_port_after_word :: proc "contextless" (line: string, word_end: int) -> (int, bool) {
	i := word_end
	for i < len(line) && (line[i] == ' ' || line[i] == '\t') {
		i += 1
	}
	if i < len(line) && line[i] == ':' {
		i += 1
		for i < len(line) && (line[i] == ' ' || line[i] == '\t') {
			i += 1
		}
	}
	return parse_port_digits_strict(line, i)
}

// Extract a port number preceded by an explicit bind-host prefix with NO whitespace after `:`:
//   `[::1]:`, `::1:`, `[::]:`, `:::`, `127.0.0.1:`, `localhost:`, `0.0.0.0:`, `*:`.
// Never matches non-host colons like `code: 98`, `[12:34]`, or `server.ts:120:5`.
@(private = "file", require_results)
extract_bind_host_port :: proc "contextless" (line: string) -> (port: int, is_ipv6_loopback: bool, ok: bool) {
	for i := 0; i < len(line); i += 1 {
		rest := line[i:]
		// Bracketed IPv6 loopback `[::1]:<port>`
		if has_prefix_ascii_ci(rest, "[::1]:") {
			if p, pok := parse_port_digits_strict(line, i + 6); pok {
				return p, true, true
			}
		}
		// Bracketed IPv6 wildcard `[::]:<port>`
		if has_prefix_ascii_ci(rest, "[::]:") {
			if p, pok := parse_port_digits_strict(line, i + 5); pok {
				return p, false, true
			}
		}
		// Node-style IPv6 wildcard `:::<port>` (not preceded by `:`)
		if has_prefix_ascii_ci(rest, ":::") && (i == 0 || line[i - 1] != ':') {
			if p, pok := parse_port_digits_strict(line, i + 3); pok {
				return p, false, true
			}
		}
		// Unbracketed IPv6 loopback `::1:<port>` (not preceded by `:` or hex digit)
		if has_prefix_ascii_ci(rest, "::1:") && (i == 0 || (line[i - 1] != ':' && !is_ascii_hex(line[i - 1]))) {
			if p, pok := parse_port_digits_strict(line, i + 4); pok {
				return p, true, true
			}
		}
		// IPv4 loopback `127.0.0.1:<port>`
		if has_prefix_ascii_ci(rest, "127.0.0.1:") && (i == 0 || (!is_ascii_alnum(line[i - 1]) && line[i - 1] != '.')) {
			if p, pok := parse_port_digits_strict(line, i + 10); pok {
				return p, false, true
			}
		}
		// `localhost:<port>`
		if has_prefix_ascii_ci(rest, "localhost:") && (i == 0 || (!is_ascii_alnum(line[i - 1]) && line[i - 1] != '.' && line[i - 1] != '-')) {
			if p, pok := parse_port_digits_strict(line, i + 10); pok {
				return p, false, true
			}
		}
		// IPv4 wildcard `0.0.0.0:<port>`
		if has_prefix_ascii_ci(rest, "0.0.0.0:") && (i == 0 || (!is_ascii_alnum(line[i - 1]) && line[i - 1] != '.')) {
			if p, pok := parse_port_digits_strict(line, i + 8); pok {
				return p, false, true
			}
		}
		// Wildcard `*:<port>` (bounded on the left by start/whitespace/delimiter)
		if has_prefix_ascii_ci(rest, "*:") {
			left_ok := i == 0 || line[i - 1] == ' ' || line[i - 1] == '\t' || line[i - 1] == '\'' || line[i - 1] == '"' || line[i - 1] == '(' || line[i - 1] == '['
			if left_ok {
				if p, pok := parse_port_digits_strict(line, i + 2); pok {
					return p, false, true
				}
			}
		}
	}
	return 0, false, false
}

// Detect port-conflict errors (Vite `--strictPort`, Node `EADDRINUSE`, Python/Go/Rust/Bun/Deno
// "address already in use", etc.) in captured dev-server output, optionally extracting the port
// and whether an IPv6 loopback host (`[::1]` / `::1`) was explicitly reported.
@(require_results)
detect_port_in_use_in_output :: proc(
	raw_output: string,
	allocator: mem.Allocator,
) -> (conflict: bool, port: int, is_ipv6_loopback: bool) {
	if len(raw_output) == 0 {
		return false, 0, false
	}
	clean, owned := strip_ansi_csi(raw_output, allocator)
	defer if owned {
		delete(clean, allocator)
	}

	line_start := 0
	for line_start <= len(clean) {
		rel_end := strings.index_any(clean[line_start:], "\r\n")
		line := clean[line_start:] if rel_end < 0 else clean[line_start:line_start + rel_end]
		next_start := len(clean) + 1 if rel_end < 0 else line_start + rel_end + 1

		line_conflict := false
		if contains_ascii_ci(line, "eaddrinuse") >= 0 ||
		   contains_ascii_ci(line, "addrinuse") >= 0 ||
		   contains_ascii_ci(line, "address already in use") >= 0 {
			line_conflict = true
		} else {
			for search := 0; search < len(line); {
				p_idx := find_word_bounded_port(line, search)
				if p_idx < 0 {
					break
				}
				after := line[p_idx + 4:]
				if contains_ascii_ci(after, "already in use") >= 0 ||
				   contains_ascii_ci(after, "is in use") >= 0 ||
				   contains_ascii_ci(after, "in use?") >= 0 ||
				   contains_ascii_ci(after, "in use,") >= 0 {
					line_conflict = true
					break
				}
				search = p_idx + 4
			}
		}

		if line_conflict {
			conflict = true
			// 1. Prefer explicit bind-host:port (captures `[::1]:5173` IPv6 loopback accurately).
			if bp, bp_v6, bok := extract_bind_host_port(line); bok {
				return true, bp, bp_v6
			}
			// 2. Otherwise scan ALL word-bounded "port" tokens on the matching line ("Port 5173", "Port: 5173").
			for search := 0; search < len(line); {
				p_idx := find_word_bounded_port(line, search)
				if p_idx < 0 {
					break
				}
				if p, pok := extract_port_after_word(line, p_idx + 4); pok {
					return true, p, false
				}
				search = p_idx + 4
			}
		}

		line_start = next_start
	}
	return conflict, 0, false
}

// Fast loopback probe checking whether ANY HTTP server is currently responding on `base_url`
// (accepts any parsed HTTP status > 0). Only called AFTER our spawned child has been stopped
// (or pre-spawn when reuse_existing is false).
@(private = "file", require_results)
probe_existing_http_listener :: proc(
	base_url: string,
	ready_path: string,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> bool {
	full_url, err := build_ready_url(base_url, ready_path, allocator)
	if err != .None {
		return false
	}
	defer delete(full_url, allocator)

	resp, herr := bws.http_get(full_url, timeout_ms, allocator)
	if herr != .None {
		return false
	}
	status := resp.status_code
	bws.http_response_destroy(&resp)
	return status > 0
}

// Format a concise, AI-agent-first `--url` hint when a dev server fails due to a port conflict
// or an already-running server on the target URL. Returns "" when unrelated (zero false hints).
@(require_results)
format_port_conflict_hint :: proc(
	static_url: string,
	output: string,
	listener_alive: bool,
	is_port_template: bool,
	allocator: mem.Allocator,
) -> string {
	output_conflict, conflict_port, conflict_ipv6 := detect_port_in_use_in_output(output, allocator)
	if !output_conflict && !listener_alive {
		return ""
	}

	suggested_url := ""
	suggested_owned := false
	trimmed := strings.trim_space(static_url)
	if len(trimmed) > 0 && trimmed != "auto" && !strings.contains(trimmed, "{port}") {
		suggested_url = trimmed
	} else if conflict_port > 0 {
		if conflict_ipv6 {
			suggested_url = fmt.aprintf("http://[::1]:%d", conflict_port, allocator = allocator)
		} else {
			suggested_url = fmt.aprintf("http://127.0.0.1:%d", conflict_port, allocator = allocator)
		}
		suggested_owned = true
	} else {
		suggested_url = "<running-url>"
	}
	defer if suggested_owned {
		delete(suggested_url, allocator)
	}

	alt_clause := "ensure [test.e2e].start_command binds '{port}'" if is_port_template else "use '{port}' in [test.e2e].start_command for an isolated port"
	if output_conflict {
		return fmt.aprintf(
			"%s pass --url %s to target the running server directly, or %s",
			PORT_CONFLICT_HINT_PREFIX,
			suggested_url,
			alt_clause,
			allocator = allocator,
		)
	}
	return fmt.aprintf(
		"%s %s; pass --url %s to target it directly, or %s",
		LISTENER_ALIVE_HINT_PREFIX,
		suggested_url,
		suggested_url,
		alt_clause,
		allocator = allocator,
	)
}

// Append a concise port-conflict / already-running `--url` hint to `detail` when applicable.
// MUST be called AFTER `dev_server_stop(ds)` so any probe checks only external servers.
@(private = "file", require_results)
augment_dev_server_error_detail :: proc(
	detail: string,
	static_url: string,
	ready_path: string,
	is_static_unreused: bool,
	is_port_template: bool,
	allocator: mem.Allocator,
) -> string {
	// Deduplicate ONLY against Mimir's own emitted hint prefixes (never suppress when server stderr contains "Hint:").
	if strings.contains(detail, PORT_CONFLICT_HINT_PREFIX) ||
	   strings.contains(detail, LISTENER_ALIVE_HINT_PREFIX) {
		return detail
	}
	output_conflict, _, _ := detect_port_in_use_in_output(detail, allocator)
	listener_alive := false
	if !output_conflict && is_static_unreused {
		listener_alive = probe_existing_http_listener(static_url, ready_path, 500, allocator)
	}
	hint := format_port_conflict_hint(static_url, detail, listener_alive, is_port_template, allocator)
	if len(hint) == 0 {
		return detail
	}
	defer delete(hint, allocator)

	trimmed := strings.trim_right(detail, "\r\n")
	if len(trimmed) == 0 {
		delete(detail, allocator)
		cloned, _ := strings.clone(hint, allocator)
		return cloned
	}
	merged, merr := strings.concatenate({trimmed, "\n", hint}, allocator)
	if merr != .None {
		return detail
	}
	delete(detail, allocator)
	return merged
}

@(private = "file", require_results)
format_not_ready_detail :: proc(
	url: string,
	ready_contains: string,
	last_status_code: int,
	last_body_mismatch: bool,
	snap: string,
	allocator: mem.Allocator,
) -> string {
	if !last_body_mismatch {
		return snap
	}
	if len(snap) > 0 {
		msg := fmt.aprintf(
			"server at %s returned HTTP %d but body did not match ready_contains=%q\n%s",
			url,
			last_status_code,
			ready_contains,
			snap,
			allocator = allocator,
		)
		delete(snap, allocator)
		return msg
	}
	return fmt.aprintf(
		"server at %s returned HTTP %d but body did not match ready_contains=%q",
		url,
		last_status_code,
		ready_contains,
		allocator = allocator,
	)
}

// Probe loopback HTTP GET `url + ready_path`.
// Accepts HTTP 200..399 ONLY (explicitly rejects 500 Vite cold-boot errors, 404, etc.).
// When `ready_contains` is non-empty, the response body MUST also contain `ready_contains`;
// otherwise `ready` is false and `body_mismatch` is true.
// Dual-stack: `bws.http_get` probes both 127.0.0.1 and [::1] for `localhost`.
@(require_results)
probe_dev_server_ready :: proc(
	base_url: string,
	ready_path: string,
	timeout_ms: int,
	allocator: mem.Allocator,
	ready_contains: string = "",
) -> (ready: bool, status_code: int, body_mismatch: bool) {
	full_url, err := build_ready_url(base_url, ready_path, allocator)
	if err != .None {
		return false, 0, false
	}
	defer delete(full_url, allocator)

	resp, herr := bws.http_get(full_url, timeout_ms, allocator)
	if herr != .None {
		return false, 0, false
	}
	defer bws.http_response_destroy(&resp)

	if resp.status_code < 200 || resp.status_code > 399 {
		return false, resp.status_code, false
	}
	if len(ready_contains) > 0 && !strings.contains(string(resp.body), ready_contains) {
		return false, resp.status_code, true
	}
	return true, resp.status_code, false
}

// Start or reuse a dev server for E2E runs.
// Supports three modes:
//   1. `{port}` ephemeral mode: reserves a free loopback port, substitutes `{port}` in `start_command`
//      and `url`, sets `MIMIR_E2E_PORT=<port>`, and NEVER reuses an existing server.
//   2. Auto-detect mode (`url == "auto"`, `url == ""`, or `ready_url_pattern != ""`): captures combined
//      stdout+stderr, extracts the loopback URL dynamically, probes readiness, and NEVER reuses.
//   3. Static URL mode: optionally reuses an existing server only when status is 200..399 AND
//      `ready_contains` matches (failing closed if a different app occupies the port).
// Spawns `opts.start_command` directly via execve (argv-only, NO /bin/sh -c) on the caller's thread.
// Returns captured output / diagnostic detail in `detail_err` on `.Premature_Exit` or `.Dev_Server_Not_Ready`.
@(require_results)
dev_server_start :: proc(
	opts: Dev_Server_Options,
	allocator: mem.Allocator,
) -> (ds_out: ^Dev_Server, detail_err: string, err: Proc_Error) {
	trimmed_url := strings.trim_space(opts.url)
	trimmed_pattern := strings.trim_space(opts.ready_url_pattern)
	is_port_template := has_port_placeholder(opts)
	is_auto_detect := !is_port_template && (trimmed_url == "auto" || len(trimmed_url) == 0 || len(trimmed_pattern) > 0)
	has_start_cmd := len(opts.start_command) > 0 && len(opts.start_command[0]) > 0

	resolved_url := ""
	ready_url := ""
	resolved_port := 0
	transferred := false
	defer if !transferred {
		if len(resolved_url) > 0 {
			delete(resolved_url, allocator)
		}
		if len(ready_url) > 0 {
			delete(ready_url, allocator)
		}
	}

	custom_re: URL_Regex
	custom_sc: Pike_Scratch
	has_custom_re := false
	defer if has_custom_re {
		pike_scratch_destroy(&custom_sc)
		url_regex_destroy(&custom_re)
	}

	if is_port_template {
		if !has_start_cmd {
			return nil, "", .Invalid_Args
		}
		if has_https_scheme(trimmed_url) {
			detail, derr := strings.clone(HTTPS_UNSUPPORTED_DETAIL, allocator)
			if derr != .None {
				return nil, "", .Alloc_Failed
			}
			return nil, detail, .Invalid_Args
		}
		port, perr := reserve_ephemeral_loopback_port()
		if perr != .None {
			return nil, "", perr
		}
		resolved_port = port
		port_str := fmt.aprintf("%d", port, allocator = allocator)
		defer delete(port_str, allocator)

		if len(trimmed_url) == 0 || trimmed_url == "auto" || !strings.contains(trimmed_url, "{port}") {
			resolved_url = fmt.aprintf("http://127.0.0.1:%d", port, allocator = allocator)
		} else {
			u, uerr := replace_port_placeholder_alloc(trimmed_url, port_str, allocator)
			if uerr != .None {
				return nil, "", .Alloc_Failed
			}
			resolved_url = u
		}

		if has_https_scheme(resolved_url) {
			detail, derr := strings.clone(HTTPS_UNSUPPORTED_DETAIL, allocator)
			if derr != .None {
				return nil, "", .Alloc_Failed
			}
			return nil, detail, .Invalid_Args
		}

		built_ready, rerr := build_ready_url(resolved_url, opts.ready_path, allocator)
		if rerr != .None {
			return nil, "", rerr
		}
		ready_url = built_ready
	} else if is_auto_detect {
		if !has_start_cmd {
			return nil, "", .Invalid_Args
		}
		if len(trimmed_pattern) > 0 {
			re, re_ok := url_regex_compile(trimmed_pattern, allocator)
			if !re_ok {
				detail := fmt.aprintf("invalid ready_url_pattern regex: %q", trimmed_pattern, allocator = allocator)
				return nil, detail, .Invalid_Args
			}
			sc, sc_ok := pike_scratch_init(&re, allocator)
			if !sc_ok {
				url_regex_destroy(&re)
				return nil, "", .Alloc_Failed
			}
			custom_re = re
			custom_sc = sc
			has_custom_re = true
		}
	} else {
		if has_https_scheme(trimmed_url) {
			detail, derr := strings.clone(HTTPS_UNSUPPORTED_DETAIL, allocator)
			if derr != .None {
				return nil, "", .Alloc_Failed
			}
			return nil, detail, .Invalid_Args
		}
		built_ready, rerr := build_ready_url(trimmed_url, opts.ready_path, allocator)
		if rerr != .None {
			return nil, "", rerr
		}
		ready_url = built_ready
		resolved_port = parse_static_url_port(trimmed_url)

		// Reuse existing server only on static URLs when both HTTP status and optional body match.
		if opts.reuse_existing {
			ok, status_code, body_mismatch := probe_dev_server_ready(
				trimmed_url,
				opts.ready_path,
				1000,
				allocator,
				opts.ready_contains,
			)
			if ok {
				ds, derr := new(Dev_Server, allocator)
				if derr != .None {
					return nil, "", .Alloc_Failed
				}
				url_copy, uerr := strings.clone(trimmed_url, allocator)
				if uerr != .None {
					free(ds, allocator)
					return nil, "", .Alloc_Failed
				}
				ds^ = Dev_Server{
					child     = Child_Process{stderr_fd = -1, stdout_fd = -1},
					url       = url_copy,
					ready_url = ready_url,
					port      = resolved_port,
					reused    = true,
					started   = false,
					allocator = allocator,
				}
				transferred = true
				return ds, "", .None
			}
			if status_code >= 200 && status_code <= 399 && body_mismatch {
				detail := fmt.aprintf(
					"existing server at %s returned HTTP %d but body did not match ready_contains=%q; refusing to test wrong app (use '{{port}}' or url='auto' for isolated E2E ports)",
					trimmed_url,
					status_code,
					opts.ready_contains,
					allocator = allocator,
				)
				return nil, detail, .Dev_Server_Not_Ready
			}
		}

		if !has_start_cmd {
			return nil, "", .Invalid_Args
		}
		// When reuse_existing is false on a static URL, fail fast BEFORE spawning `start_command`
		// if a server is already responding on `trimmed_url`. This prevents Phase-2 probe races
		// against the pre-existing server and immediately surfaces an actionable `--url` hint.
		if !opts.reuse_existing {
			if probe_existing_http_listener(trimmed_url, opts.ready_path, 500, allocator) {
				hint := format_port_conflict_hint(trimmed_url, "", true, false, allocator)
				defer delete(hint, allocator)
				detail := fmt.aprintf(
					"port already in use at %s (reuse_existing_server=false)\n%s",
					trimmed_url,
					hint,
					allocator = allocator,
				)
				return nil, detail, .Dev_Server_Not_Ready
			}
		}
		url_copy, uerr := strings.clone(trimmed_url, allocator)
		if uerr != .None {
			return nil, "", .Alloc_Failed
		}
		resolved_url = url_copy
	}

	// Prepare argv (substituting `{port}` in every arg in `{port}` mode).
	expanded_owned: []string
	defer if len(expanded_owned) > 0 {
		for s in expanded_owned {
			if len(s) > 0 {
				delete(s, allocator)
			}
		}
		delete(expanded_owned, allocator)
	}

	cmd_args := opts.start_command
	if is_port_template {
		port_str := fmt.aprintf("%d", resolved_port, allocator = allocator)
		defer delete(port_str, allocator)

		exp, exp_err := make([]string, len(opts.start_command), allocator)
		if exp_err != .None {
			return nil, "", .Alloc_Failed
		}
		expanded_owned = exp
		for arg, i in opts.start_command {
			rep, rerr := replace_port_placeholder_alloc(arg, port_str, allocator)
			if rerr != .None {
				return nil, "", .Alloc_Failed
			}
			expanded_owned[i] = rep
		}
		cmd_args = expanded_owned
	}

	resolved_exe, found := find_in_path(cmd_args[0], allocator)
	if !found {
		return nil, "", .Exec_Failed
	}
	defer delete(resolved_exe, allocator)

	argv, aerr := make([]string, len(cmd_args), allocator)
	if aerr != .None {
		return nil, "", .Alloc_Failed
	}
	defer delete(argv, allocator)
	argv[0] = resolved_exe
	for i in 1 ..< len(cmd_args) {
		argv[i] = cmd_args[i]
	}

	// Prepare env (adding `MIMIR_E2E_PORT=<port>` without duplication in `{port}` mode).
	child_env := opts.env
	owned_env: []string
	owned_port_kv := ""
	defer {
		if len(owned_port_kv) > 0 {
			delete(owned_port_kv, allocator)
		}
		if len(owned_env) > 0 {
			delete(owned_env, allocator)
		}
	}
	if is_port_template {
		env_slice, port_kv, env_err := build_env_with_e2e_port(opts.env, resolved_port, allocator)
		if env_err != .None {
			return nil, "", env_err
		}
		owned_env = env_slice
		owned_port_kv = port_kv
		child_env = owned_env
	}

	child, serr := spawn_process(
		Spawn_Options{
			argv                   = argv,
			cwd                    = opts.cwd,
			env                    = child_env,
			merge_stdout_to_stderr = true,
			capture_stderr         = true,
			new_process_group      = true,
			pdeathsig_kill         = true,
		},
		allocator,
	)
	if serr != .None {
		return nil, "", serr
	}

	ring, ring_err := new(Stderr_Ring, allocator)
	if ring_err != .None {
		terminate_child_pgid(&child, 2000, allocator)
		close_fd(child.stderr_fd)
		return nil, "", .Alloc_Failed
	}

	ds, derr := new(Dev_Server, allocator)
	if derr != .None {
		free(ring, allocator)
		terminate_child_pgid(&child, 2000, allocator)
		close_fd(child.stderr_fd)
		return nil, "", .Alloc_Failed
	}

	ds^ = Dev_Server{
		child          = child,
		url            = resolved_url,
		ready_url      = ready_url,
		port           = resolved_port,
		stderr_ring    = ring,
		reused         = false,
		started        = true,
		ephemeral_port = is_port_template || is_auto_detect,
		allocator      = allocator,
	}
	transferred = true

	timeout_ms := opts.startup_timeout_ms if opts.startup_timeout_ms > 0 else 30_000
	poll_ms := opts.poll_interval_ms if opts.poll_interval_ms > 0 else 150
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(timeout_ms) * i64(time.Millisecond),
	}

	is_static_unreused := !is_port_template && !is_auto_detect && !opts.reuse_existing && len(trimmed_url) > 0

	// Phase 1 (auto-detect mode): synchronously stream combined stdout+stderr line-by-line
	// BEFORE spawning `drain_thread`, guaranteeing noisy logs never evict the URL from the
	// 16 KiB ring, zero ring-full aliasing, and sub-millisecond detection on newline-terminated lines.
	if is_auto_detect {
		scan_buf, sb_err := make([dynamic]u8, 0, 4096, allocator)
		if sb_err != .None {
			dev_server_stop(ds)
			return nil, "", .Alloc_Failed
		}
		defer delete(scan_buf)

		detected_url := ""
		detected_port := 0
		found_url := false
		last_byte_tick := time.tick_now()
		idle_scanned_len := 0
		tmp: [4096]u8 = ---

		for {
			now := time.tick_now()
			if now._nsec >= deadline._nsec {
				if len(scan_buf) > 0 && idle_scanned_len != len(scan_buf) &&
				   time.tick_diff(last_byte_tick, now) >= DEV_SERVER_IDLE_FLUSH {
					if cand_url, cand_port, ok := extract_dev_server_url_compiled(
						string(scan_buf[:]),
						has_custom_re,
						&custom_re,
						&custom_sc,
						allocator,
					); ok {
						detected_url = cand_url
						detected_port = cand_port
						found_url = true
						break
					}
				}
				snap := stderr_ring_snapshot(ds.stderr_ring, allocator)
				dev_server_stop(ds)
				snap = augment_dev_server_error_detail(snap, trimmed_url, opts.ready_path, is_static_unreused, is_port_template, allocator)
				return nil, snap, .Dev_Server_Not_Ready
			}
			rem_ms := int(time.tick_diff(now, deadline) / time.Millisecond)
			if rem_ms <= 0 {
				rem_ms = 1
			}
			wait_ms := min(rem_ms, 50)

			n, eof, timed_out, rfail := poll_fd_read(ds.child.stderr_fd, tmp[:], wait_ms)
			if rfail || eof {
				if wait_timeout_nowait(&ds.child, 200) {
					snap := stderr_ring_snapshot(ds.stderr_ring, allocator)
					dev_server_stop(ds)
					snap = augment_dev_server_error_detail(snap, trimmed_url, opts.ready_path, is_static_unreused, is_port_template, allocator)
					return nil, snap, .Premature_Exit
				}
				if len(scan_buf) > 0 {
					if cand_url, cand_port, ok := extract_dev_server_url_compiled(
						string(scan_buf[:]),
						has_custom_re,
						&custom_re,
						&custom_sc,
						allocator,
					); ok {
						detected_url = cand_url
						detected_port = cand_port
						found_url = true
						break
					}
				}
				snap := stderr_ring_snapshot(ds.stderr_ring, allocator)
				dev_server_stop(ds)
				snap = augment_dev_server_error_detail(snap, trimmed_url, opts.ready_path, is_static_unreused, is_port_template, allocator)
				return nil, snap, .Dev_Server_Not_Ready
			}
			if timed_out || n <= 0 {
				if try_wait_nowait(&ds.child) {
					for {
						dn, deof, dtimed, drfail := poll_fd_read(ds.child.stderr_fd, tmp[:], 0)
						if drfail || deof || dtimed || dn <= 0 {
							break
						}
						stderr_ring_write(ds.stderr_ring, tmp[:dn])
					}
					snap := stderr_ring_snapshot(ds.stderr_ring, allocator)
					dev_server_stop(ds)
					snap = augment_dev_server_error_detail(snap, trimmed_url, opts.ready_path, is_static_unreused, is_port_template, allocator)
					return nil, snap, .Premature_Exit
				}
				// Only scan an unterminated tail after a genuine >= 250ms read-idle window.
				if len(scan_buf) > 0 && idle_scanned_len != len(scan_buf) {
					if time.tick_diff(last_byte_tick, time.tick_now()) >= DEV_SERVER_IDLE_FLUSH {
						idle_scanned_len = len(scan_buf)
						if cand_url, cand_port, ok := extract_dev_server_url_compiled(
							string(scan_buf[:]),
							has_custom_re,
							&custom_re,
							&custom_sc,
							allocator,
						); ok {
							detected_url = cand_url
							detected_port = cand_port
							found_url = true
							break
						}
					}
				}
				continue
			}

			last_byte_tick = time.tick_now()
			idle_scanned_len = 0
			stderr_ring_write(ds.stderr_ring, tmp[:n])
			if _, sb_app_err := append(&scan_buf, ..tmp[:n]); sb_app_err != .None {
				dev_server_stop(ds)
				return nil, "", .Alloc_Failed
			}

			// Scan all complete `\r`/`\n`-terminated lines immediately and discard them from `scan_buf`.
			if last_nl := strings.last_index_any(string(scan_buf[:]), "\r\n"); last_nl >= 0 {
				if cand_url, cand_port, ok := extract_dev_server_url_compiled(
					string(scan_buf[:last_nl + 1]),
					has_custom_re,
					&custom_re,
					&custom_sc,
					allocator,
				); ok {
					detected_url = cand_url
					detected_port = cand_port
					found_url = true
					break
				}
				tail_len := len(scan_buf) - (last_nl + 1)
				if tail_len > 0 {
					copy(scan_buf[:tail_len], scan_buf[last_nl + 1:])
				}
				resize(&scan_buf, tail_len)
			}
			if len(scan_buf) > MAX_DEV_SERVER_SCAN_BYTES {
				keep := 4096
				copy(scan_buf[:keep], scan_buf[len(scan_buf) - keep:])
				resize(&scan_buf, keep)
			}
		}

		if !found_url {
			snap := stderr_ring_snapshot(ds.stderr_ring, allocator)
			dev_server_stop(ds)
			snap = augment_dev_server_error_detail(snap, trimmed_url, opts.ready_path, is_static_unreused, is_port_template, allocator)
			return nil, snap, .Dev_Server_Not_Ready
		}

		if has_https_scheme(detected_url) {
			delete(detected_url, allocator)
			dev_server_stop(ds)
			detail, https_err := strings.clone(HTTPS_UNSUPPORTED_DETAIL, allocator)
			if https_err != .None {
				return nil, "", .Alloc_Failed
			}
			return nil, detail, .Invalid_Args
		}

		built_ready, br_err := build_ready_url(detected_url, opts.ready_path, allocator)
		if br_err != .None {
			delete(detected_url, allocator)
			dev_server_stop(ds)
			return nil, "", br_err
		}
		ds.url = detected_url
		ds.ready_url = built_ready
		ds.port = detected_port
	}

	// Start continuous output drain thread now so stdout+stderr never blocks the child during Phase 2+
	ds.drain_thread = start_stderr_drain(
		ds.child.stderr_fd,
		ds.stderr_ring,
		&ds.stop_drain,
		allocator,
	)

	// Phase 2: probe HTTP readiness (status 200..399 + optional ready_contains).
	last_body_mismatch := false
	last_status_code := 0
	for {
		// Check premature exit BEFORE probing (non-reaping so dev_server_stop sweeps -pgid race-free).
		if try_wait_nowait(&ds.child) {
			time.sleep(20 * time.Millisecond)
			snap := stderr_ring_snapshot(ds.stderr_ring, allocator)
			dev_server_stop(ds)
			snap = augment_dev_server_error_detail(snap, trimmed_url, opts.ready_path, is_static_unreused, is_port_template, allocator)
			return nil, snap, .Premature_Exit
		}
		now := time.tick_now()
		if now._nsec >= deadline._nsec {
			snap := stderr_ring_snapshot(ds.stderr_ring, allocator)
			detail := format_not_ready_detail(
				ds.url,
				opts.ready_contains,
				last_status_code,
				last_body_mismatch,
				snap,
				allocator,
			)
			dev_server_stop(ds)
			detail = augment_dev_server_error_detail(detail, trimmed_url, opts.ready_path, is_static_unreused, is_port_template, allocator)
			return nil, detail, .Dev_Server_Not_Ready
		}
		rem_ms := int(time.tick_diff(now, deadline) / time.Millisecond)
		if rem_ms <= 0 {
			rem_ms = 1
		}
		probe_timeout := min(rem_ms, 3000)
		ok, status_code, body_mismatch := probe_dev_server_ready(
			ds.url,
			opts.ready_path,
			probe_timeout,
			allocator,
			opts.ready_contains,
		)
		if ok {
			return ds, "", .None
		}
		if body_mismatch {
			last_body_mismatch = true
			last_status_code = status_code
		}
		// Check premature exit AFTER probing as well (non-reaping so dev_server_stop sweeps -pgid race-free).
		if try_wait_nowait(&ds.child) {
			time.sleep(20 * time.Millisecond)
			snap := stderr_ring_snapshot(ds.stderr_ring, allocator)
			dev_server_stop(ds)
			snap = augment_dev_server_error_detail(snap, trimmed_url, opts.ready_path, is_static_unreused, is_port_template, allocator)
			return nil, snap, .Premature_Exit
		}
		if time.tick_now()._nsec >= deadline._nsec {
			snap := stderr_ring_snapshot(ds.stderr_ring, allocator)
			detail := format_not_ready_detail(
				ds.url,
				opts.ready_contains,
				last_status_code,
				last_body_mismatch,
				snap,
				allocator,
			)
			dev_server_stop(ds)
			detail = augment_dev_server_error_detail(detail, trimmed_url, opts.ready_path, is_static_unreused, is_port_template, allocator)
			return nil, detail, .Dev_Server_Not_Ready
		}
		time.sleep(time.Duration(poll_ms) * time.Millisecond)
	}
}

// Tear down a dev server started by us (never touches reused servers):
// SIGTERM to -pgid (2s) -> SIGKILL to -pgid -> reap -> join drain thread.
dev_server_stop :: proc(ds: ^Dev_Server) {
	if ds == nil {
		return
	}
	if !ds.reused && ds.started {
		terminate_child_pgid(&ds.child, 2000, ds.allocator)
	}
	sync.atomic_store_explicit(&ds.stop_drain, true, .Release)
	if ds.drain_thread != nil {
		thread.join(ds.drain_thread)
		thread.destroy(ds.drain_thread)
		ds.drain_thread = nil
	}
	if !ds.reused && ds.child.stderr_fd >= 0 {
		close_fd(ds.child.stderr_fd)
		ds.child.stderr_fd = -1
	}

	alloc := ds.allocator
	if len(ds.url) > 0 {
		delete(ds.url, alloc)
	}
	if len(ds.ready_url) > 0 {
		delete(ds.ready_url, alloc)
	}
	if ds.stderr_ring != nil {
		free(ds.stderr_ring, alloc)
	}
	free(ds, alloc)
}
