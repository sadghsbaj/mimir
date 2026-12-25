#+vet explicit-allocators
package browser_chaos

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import cdp "mimir_browser:cdp"
import driver "mimir_browser:driver"
import runner "mimir_browser:runner"

Oracle_Signature :: struct {
	code:       string,
	msg_prefix: string,
}

// Compute stable oracle signature so shrinking preserves the exact bug class & primary error prefix.
@(require_results)
make_oracle_signature :: proc "contextless" (code: string, detail: string) -> Oracle_Signature {
	prefix := detail
	// Strip timing suffix like " within 42ms" so duplicate-post timing jitter doesn't break signature matching.
	for i := 0; i + 8 <= len(prefix); i += 1 {
		if prefix[i:i + 8] == " within " {
			prefix = prefix[:i]
			break
		}
	}
	if len(prefix) > 48 {
		prefix = prefix[:48]
	}
	for i in 0 ..< len(prefix) {
		if prefix[i] == '\n' || prefix[i] == '\r' {
			prefix = prefix[:i]
			break
		}
	}
	return Oracle_Signature{
		code       = code,
		msg_prefix = prefix,
	}
}

@(require_results)
signature_matches :: proc(want: Oracle_Signature, got: Oracle_Signature) -> bool {
	if want.code != got.code {
		return false
	}
	if len(want.msg_prefix) == 0 {
		return true
	}
	return strings.has_prefix(got.msg_prefix, want.msg_prefix) ||
		strings.has_prefix(want.msg_prefix, got.msg_prefix)
}

Ddmin_Predicate :: #type proc(subset: []int, user_data: rawptr) -> bool

// Bounded deterministic Zeller ddmin over an index slice (unit-testable without Chrome!).
// Strictly enforces `max_attempts` and `timeout_ms` budget.
@(require_results)
ddmin_indices :: proc(
	items: []int,
	max_attempts: int,
	timeout_ms: int,
	pred: Ddmin_Predicate,
	user_data: rawptr,
	allocator: mem.Allocator,
) -> []int {
	if len(items) == 0 || pred == nil {
		return nil
	}
	cur, cerr := make([dynamic]int, len(items), len(items), allocator)
	if cerr != .None {
		return nil
	}
	copy(cur[:], items)

	if len(cur) <= 1 || max_attempts <= 0 {
		return cur[:]
	}

	budget_attempts := max_attempts
	attempts := 0
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(timeout_ms if timeout_ms > 0 else DEFAULT_SHRINK_TIMEOUT_MS) * i64(time.Millisecond),
	}

	cand, cand_err := make([dynamic]int, 0, len(items), allocator)
	if cand_err != .None {
		return cur[:]
	}
	defer delete(cand)

	n_chunks := 2
	for len(cur) > 1 && attempts < budget_attempts {
		if time.tick_now()._nsec >= deadline._nsec {
			break
		}
		if n_chunks > len(cur) {
			n_chunks = len(cur)
		}
		chunk_size := len(cur) / n_chunks
		if chunk_size < 1 {
			chunk_size = 1
		}
		reduced := false

		// Try removing each chunk complement first (preserves ordering of remaining items).
		start := 0
		for start < len(cur) && attempts < budget_attempts {
			if time.tick_now()._nsec >= deadline._nsec {
				break
			}
			end := min(start + chunk_size, len(cur))
			if end - start == len(cur) {
				break
			}
			clear(&cand)
			for i in 0 ..< start {
				_, _ = append(&cand, cur[i])
			}
			for i in end ..< len(cur) {
				_, _ = append(&cand, cur[i])
			}
			attempts += 1
			if pred(cand[:], user_data) {
				clear(&cur)
				for v in cand {
					_, _ = append(&cur, v)
				}
				n_chunks = max(n_chunks - 1, 2)
				reduced = true
				break
			}
			start = end
		}

		if !reduced {
			if n_chunks >= len(cur) {
				break
			}
			n_chunks = min(len(cur), n_chunks * 2)
		}
	}

	return cur[:]
}

@(private = "file")
write_toml_escaped_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		switch ch {
		case '"':
			strings.write_string(b, `\"`)
		case '\\':
			strings.write_string(b, `\\`)
		case '\n':
			strings.write_string(b, `\n`)
		case '\r':
			strings.write_string(b, `\r`)
		case '\t':
			strings.write_string(b, `\t`)
		case 0x08:
			strings.write_string(b, `\b`)
		case 0x0c:
			strings.write_string(b, `\f`)
		case:
			if ch < 0x20 || ch == 0x7f {
				fmt.sbprintf(b, `\u%04x`, u32(ch))
			} else {
				strings.write_byte(b, ch)
			}
		}
	}
	strings.write_byte(b, '"')
}

@(private = "file")
expect_kind_to_str :: proc "contextless" (k: runner.Expect_Kind) -> string {
	switch k {
	case .None:
		return ""
	case .Visible:
		return "visible"
	case .Hidden:
		return "hidden"
	case .Text:
		return "text"
	case .Text_Contains:
		return "text_contains"
	case .Value:
		return "value"
	case .Checked:
		return "checked"
	case .Unchecked:
		return "unchecked"
	case .Enabled:
		return "enabled"
	case .Disabled:
		return "disabled"
	case .Count:
		return "count"
	case .Attr:
		return "attr"
	case .URL:
		return "url"
	case .URL_Contains:
		return "url_contains"
	case .Title:
		return "title"
	case .Title_Contains:
		return "title_contains"
	case .Eval_Truthy:
		return "eval"
	case .Console_Clean:
		return "console_clean"
	case .Network_Ok:
		return "network_ok"
	case .Style:
		return "style"
	case .No_Overflow:
		return "no_overflow"
	}
	return ""
}

@(require_results)
runner_step_to_recorded :: proc(st: ^runner.Step, allocator: mem.Allocator) -> Recorded_Step {
	cloned_headers: [][2]string
	if len(st.headers) > 0 {
		if hs, err := make([][2]string, len(st.headers), allocator); err == .None {
			for h, i in st.headers {
				hs[i][0] = clone_str(h[0], allocator)
				hs[i][1] = clone_str(h[1], allocator)
			}
			cloned_headers = hs
		}
	}
	cloned_files: []string
	if len(st.files) > 0 {
		if fs, err := make([]string, len(st.files), allocator); err == .None {
			for f, i in st.files {
				fs[i] = clone_str(f, allocator)
			}
			cloned_files = fs
		}
	}
	return Recorded_Step{
		action            = clone_str(runner.step_kind_name(st.kind), allocator),
		name              = clone_str(st.name, allocator),
		url               = clone_str(st.url, allocator),
		selector          = clone_str(st.selector, allocator),
		target            = clone_str(st.target, allocator),
		value             = clone_str(st.value, allocator),
		text              = clone_str(st.text, allocator),
		key               = clone_str(st.key, allocator),
		preset            = clone_str(st.preset, allocator),
		color_scheme      = clone_str(st.color_scheme, allocator),
		reduced_motion    = clone_str(st.reduced_motion, allocator),
		expr              = clone_str(st.expr, allocator),
		out               = clone_str(st.out, allocator),
		mode              = clone_str(st.mode, allocator),
		format            = clone_str(st.format, allocator),
		wait_until        = clone_str(st.wait_until, allocator),
		state             = clone_str(st.state, allocator),
		attr              = clone_str(st.attr, allocator),
		prop              = clone_str(st.prop, allocator),
		contains          = clone_str(st.contains, allocator),
		axis              = clone_str(st.axis, allocator),
		prompt_text       = clone_str(st.prompt_text, allocator),
		scope             = clone_str(st.scope, allocator),
		domain            = clone_str(st.domain, allocator),
		cookie_path       = clone_str(st.cookie_path, allocator),
		same_site         = clone_str(st.same_site, allocator),
		storage_kind      = clone_str(st.storage_kind, allocator),
		filename_contains = clone_str(st.filename_contains, allocator),
		url_contains      = clone_str(st.url_contains, allocator),
		title_contains    = clone_str(st.title_contains, allocator),
		method            = clone_str(st.method, allocator),
		content_type      = clone_str(st.content_type, allocator),
		body              = clone_str(st.body, allocator),
		body_json         = clone_str(st.body_json, allocator),
		body_file         = clone_str(st.body_file, allocator),
		fail_reason       = clone_str(st.fail_reason, allocator),
		expect_assert     = clone_str(expect_kind_to_str(st.expect_kind), allocator),
		button            = clone_str(st.button, allocator),
		headers           = cloned_headers,
		files             = cloned_files,
		width             = st.width,
		height            = st.height,
		timeout_ms        = st.timeout_ms,
		delay_ms          = st.delay_ms,
		ms                = st.ms,
		status            = st.status,
		times             = st.times,
		count             = st.count,
		max_depth         = st.max_depth,
		max_bytes         = st.max_bytes,
		quality           = st.quality,
		min_bytes         = st.min_bytes,
		tab_index         = st.tab_index,
		drag_steps        = st.drag_steps,
		dx                = st.dx,
		dy                = st.dy,
		expires           = st.expires,
		accept            = st.accept,
		has_accept        = st.has_accept,
		has_prompt_text   = st.has_prompt_text,
		interactive_only  = st.interactive_only,
		exact             = st.exact,
		negate            = st.negate,
		has_count         = st.has_count,
		http_only         = st.http_only,
		secure            = st.secure,
		has_expires       = st.has_expires,
		has_tab_index     = st.has_tab_index,
		has_drag_steps    = st.has_drag_steps,
		latest            = st.latest,
		passthrough       = st.passthrough,
	}
}

@(private = "file")
append_unique_str :: proc(dst: ^[dynamic]string, val: string) {
	if len(val) == 0 {
		return
	}
	for existing in dst^ {
		if existing == val {
			return
		}
	}
	_, _ = append(dst, val)
}

@(private = "file")
write_toml_string_array :: proc(b: ^strings.Builder, key: string, vals: []string) {
	strings.write_string(b, key)
	strings.write_string(b, " = [")
	for v, i in vals {
		if i > 0 {
			strings.write_string(b, ", ")
		}
		write_toml_escaped_string(b, v)
	}
	strings.write_string(b, "]\n")
}

// Normalize a same-origin URL (matching `base_origin`) into a port-agnostic wildcard pattern
// (`*<path_and_query>`, e.g. `*/api/data` or `*/api/items?q=a`) so exported repros replay cleanly
// across ephemeral ports in both `driver.mock_add` and `runner.matches_ignore_pattern`.
@(require_results)
normalize_same_origin_pattern :: proc(
	url: string,
	base_origin: string,
	allocator: mem.Allocator,
) -> (
	out: string,
	allocated: bool,
) {
	if len(url) == 0 || len(base_origin) == 0 {
		return url, false
	}
	cand_origin := extract_url_origin(url)
	if len(cand_origin) == 0 || !strings.equal_fold(cand_origin, base_origin) {
		return url, false
	}
	rest := url[len(cand_origin):]
	if len(rest) == 0 || (rest[0] != '/' && rest[0] != '?') {
		return url, false
	}
	joined, jerr := strings.concatenate({"*", rest}, allocator)
	if jerr != .None {
		return url, false
	}
	return joined, true
}

@(private = "file", require_results)
replace_url_origin :: proc(
	url: string,
	old_origin: string,
	new_origin: string,
	allocator: mem.Allocator,
) -> (
	out: string,
	replaced: bool,
) {
	if len(url) == 0 || len(old_origin) == 0 || len(new_origin) == 0 {
		return "", false
	}
	cand_origin := extract_url_origin(url)
	if len(cand_origin) == 0 || !strings.equal_fold(cand_origin, old_origin) {
		return "", false
	}
	rest := url[len(cand_origin):]
	joined, jerr := strings.concatenate({new_origin, rest}, allocator)
	if jerr != .None {
		return "", false
	}
	return joined, true
}

// Rewrite any hardcoded same-origin URLs in an already-loaded scenario (such as saved legacy repros)
// when `new_base_url` overrides `sc.base_url` with a different origin/ephemeral port.
rewrite_scenario_origin :: proc(sc: ^runner.Scenario, new_base_url: string) {
	if sc == nil || len(new_base_url) == 0 || len(sc.base_url) == 0 || sc.allocator.procedure == nil {
		return
	}
	old_origin := extract_url_origin(sc.base_url)
	new_origin := extract_url_origin(new_base_url)
	if len(old_origin) == 0 || len(new_origin) == 0 || strings.equal_fold(old_origin, new_origin) {
		return
	}
	a := sc.allocator
	for i in 0 ..< len(sc.ignore_network_urls) {
		if rewritten, ok := replace_url_origin(sc.ignore_network_urls[i], old_origin, new_origin, a); ok {
			delete(sc.ignore_network_urls[i], a)
			sc.ignore_network_urls[i] = rewritten
		}
	}
	for &st in sc.steps {
		if (st.kind == .Mock || st.kind == .Goto) && len(st.url) > 0 {
			if rewritten, ok := replace_url_origin(st.url, old_origin, new_origin, a); ok {
				delete(st.url, a)
				st.url = rewritten
			}
		}
	}
}

// Strip a matching `base_origin` from a `goto` URL into a portable root-relative path
// (e.g. `http://127.0.0.1:44961/bug-503` -> `/bug-503`, `http://127.0.0.1:44961` -> `/`).
@(require_results)
strip_same_origin_to_relative :: proc(
	url: string,
	base_origin: string,
	allocator: mem.Allocator,
) -> (
	out: string,
	allocated: bool,
) {
	if len(url) == 0 || len(base_origin) == 0 {
		return url, false
	}
	cand_origin := extract_url_origin(url)
	if len(cand_origin) == 0 || !strings.equal_fold(cand_origin, base_origin) {
		return url, false
	}
	rest := url[len(cand_origin):]
	if len(rest) == 0 {
		return "/", false
	}
	if rest[0] == '/' {
		return rest, false
	}
	if rest[0] == '?' || rest[0] == '#' {
		joined, jerr := strings.concatenate({"/", rest}, allocator)
		if jerr != .None {
			return url, false
		}
		return joined, true
	}
	return url, false
}

// Extract a stored chaos seed from a `.e2e.toml` repro's header comment
// (`# mimir-chaos: ... seed=0x...`) or fallback to a `-<16-hex>.e2e.toml` filename suffix.
@(require_results)
extract_repro_seed :: proc(path: string, content: string) -> (seed: u64, ok: bool) {
	// 1. Scan leading comment / blank lines for `# mimir-chaos: ... seed=<seed>`.
	rest := content
	for len(rest) > 0 {
		line := rest
		if nl := strings.index_byte(rest, '\n'); nl >= 0 {
			line = rest[:nl]
			rest = rest[nl + 1:]
		} else {
			rest = ""
		}
		trimmed := strings.trim_space(line)
		if len(trimmed) == 0 {
			continue
		}
		if trimmed[0] != '#' {
			break
		}
		if marker := strings.index(trimmed, "mimir-chaos:"); marker >= 0 {
			after_marker := trimmed[marker + len("mimir-chaos:"):]
			if sidx := strings.index(after_marker, "seed="); sidx >= 0 {
				tok := after_marker[sidx + len("seed="):]
				end := len(tok)
				for i in 0 ..< len(tok) {
					if tok[i] == ' ' || tok[i] == '\t' || tok[i] == '\r' || tok[i] == '\n' {
						end = i
						break
					}
				}
				if v, pok := parse_seed(tok[:end]); pok {
					return v, true
				}
			}
		}
	}

	// 2. Fallback: extract 16-hex-digit `-<seed>.e2e.toml` suffix from filename.
	base := filepath.base(path)
	if strings.has_suffix(base, ".e2e.toml") {
		stem := base[:len(base) - len(".e2e.toml")]
		if len(stem) >= 17 && stem[len(stem) - 17] == '-' {
			hex16 := stem[len(stem) - 16:]
			all_hex := true
			for i in 0 ..< len(hex16) {
				ch := hex16[i]
				is_hex := (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F')
				if !is_hex {
					all_hex = false
					break
				}
			}
			if all_hex {
				if v, pok := strconv.parse_u64_of_base(hex16, 16); pok {
					return v, true
				}
			}
		}
	}
	return 0, false
}

// Export a 100% standard valid `.e2e.toml` repro scenario (round-trip parseable by `runner.parse_scenario_toml`).
@(require_results)
format_repro_toml :: proc(
	name: string,
	base_url: string,
	viewport: string,
	seed: u64,
	profile: string,
	oracle_code: string,
	orig_steps: int,
	shrunk_steps: int,
	steps: []Recorded_Step,
	allocator: mem.Allocator,
	extra_ignore_console_errors: []string = nil,
	extra_ignore_network_urls: []string = nil,
	omit_base_url: bool = false,
) -> string {
	b := strings.builder_make(0, 1024, allocator)
	defer strings.builder_destroy(&b)

	fmt.sbprintf(
		&b,
		"# mimir-chaos: seed=0x%016x profile=%s oracle=%s original_steps=%d shrunk_steps=%d\n",
		seed,
		profile,
		oracle_code,
		orig_steps,
		shrunk_steps,
	)

	eff_name := name if len(name) > 0 else "chaos-repro"
	strings.write_string(&b, "name = ")
	write_toml_escaped_string(&b, eff_name)
	strings.write_byte(&b, '\n')

	if !omit_base_url && len(base_url) > 0 {
		strings.write_string(&b, "base_url = ")
		write_toml_escaped_string(&b, base_url)
		strings.write_byte(&b, '\n')
	}
	if len(viewport) > 0 {
		strings.write_string(&b, "viewport = ")
		write_toml_escaped_string(&b, viewport)
		strings.write_byte(&b, '\n')
	}

	ignore_con, _ := make([dynamic]string, 0, len(extra_ignore_console_errors), allocator)
	defer delete(ignore_con)
	for pat in extra_ignore_console_errors {
		append_unique_str(&ignore_con, pat)
	}
	if len(ignore_con) > 0 {
		write_toml_string_array(&b, "ignore_console_errors", ignore_con[:])
	}

	// Collect deduplicated ignore_network_urls: any caller-supplied patterns + every synthetic 503 mock URL
	// so `mimir test e2e`, `--replay`, and shrinking ignore synthetic 503s and test only the actual bug.
	// Normalize same-origin URLs to port-agnostic `*<path_and_query>` so replays work across ephemeral ports.
	base_origin := extract_url_origin(base_url)
	owned_norm, _ := make([dynamic]string, 0, len(extra_ignore_network_urls) + 4, allocator)
	defer {
		for s in owned_norm {
			delete(s, allocator)
		}
		delete(owned_norm)
	}

	ignore_net, _ := make([dynamic]string, 0, len(extra_ignore_network_urls) + 4, allocator)
	defer delete(ignore_net)
	for pat in extra_ignore_network_urls {
		norm_pat, alloc_pat := normalize_same_origin_pattern(pat, base_origin, allocator)
		if alloc_pat {
			_, _ = append(&owned_norm, norm_pat)
		}
		append_unique_str(&ignore_net, norm_pat)
	}
	for st in steps {
		if st.action == "mock" && st.status == 503 && len(st.url) > 0 {
			norm_url, alloc_url := normalize_same_origin_pattern(st.url, base_origin, allocator)
			if alloc_url {
				_, _ = append(&owned_norm, norm_url)
			}
			append_unique_str(&ignore_net, norm_url)
		}
	}
	if len(ignore_net) > 0 {
		write_toml_string_array(&b, "ignore_network_urls", ignore_net[:])
	}
	strings.write_byte(&b, '\n')

	for st in steps {
		strings.write_string(&b, "[[steps]]\n")
		strings.write_string(&b, "action = ")
		write_toml_escaped_string(&b, st.action)
		strings.write_byte(&b, '\n')

		if len(st.name) > 0 {
			strings.write_string(&b, "name = ")
			write_toml_escaped_string(&b, st.name)
			strings.write_byte(&b, '\n')
		}
		if len(st.url) > 0 {
			eff_url := st.url
			alloc_eff := false
			if st.action == "mock" {
				eff_url, alloc_eff = normalize_same_origin_pattern(st.url, base_origin, allocator)
			} else if omit_base_url && st.action == "goto" {
				eff_url, alloc_eff = strip_same_origin_to_relative(st.url, base_origin, allocator)
			}
			strings.write_string(&b, "url = ")
			write_toml_escaped_string(&b, eff_url)
			strings.write_byte(&b, '\n')
			if alloc_eff {
				delete(eff_url, allocator)
			}
		}
		if len(st.selector) > 0 {
			strings.write_string(&b, "selector = ")
			write_toml_escaped_string(&b, st.selector)
			strings.write_byte(&b, '\n')
		}
		if len(st.target) > 0 {
			strings.write_string(&b, "target = ")
			write_toml_escaped_string(&b, st.target)
			strings.write_byte(&b, '\n')
		}
		if len(st.button) > 0 {
			strings.write_string(&b, "button = ")
			write_toml_escaped_string(&b, st.button)
			strings.write_byte(&b, '\n')
		}
		if len(st.value) > 0 || st.action == "fill" {
			strings.write_string(&b, "value = ")
			write_toml_escaped_string(&b, st.value)
			strings.write_byte(&b, '\n')
		}
		if len(st.text) > 0 {
			strings.write_string(&b, "text = ")
			write_toml_escaped_string(&b, st.text)
			strings.write_byte(&b, '\n')
		}
		if len(st.key) > 0 {
			strings.write_string(&b, "key = ")
			write_toml_escaped_string(&b, st.key)
			strings.write_byte(&b, '\n')
		}
		if len(st.preset) > 0 {
			strings.write_string(&b, "preset = ")
			write_toml_escaped_string(&b, st.preset)
			strings.write_byte(&b, '\n')
		}
		if len(st.color_scheme) > 0 {
			strings.write_string(&b, "color_scheme = ")
			write_toml_escaped_string(&b, st.color_scheme)
			strings.write_byte(&b, '\n')
		}
		if len(st.reduced_motion) > 0 {
			strings.write_string(&b, "reduced_motion = ")
			write_toml_escaped_string(&b, st.reduced_motion)
			strings.write_byte(&b, '\n')
		}
		if len(st.out) > 0 {
			strings.write_string(&b, "out = ")
			write_toml_escaped_string(&b, st.out)
			strings.write_byte(&b, '\n')
		}
		if len(st.mode) > 0 {
			strings.write_string(&b, "mode = ")
			write_toml_escaped_string(&b, st.mode)
			strings.write_byte(&b, '\n')
		}
		if len(st.format) > 0 {
			strings.write_string(&b, "format = ")
			write_toml_escaped_string(&b, st.format)
			strings.write_byte(&b, '\n')
		}
		if len(st.scope) > 0 {
			strings.write_string(&b, "scope = ")
			write_toml_escaped_string(&b, st.scope)
			strings.write_byte(&b, '\n')
		}
		if len(st.domain) > 0 {
			strings.write_string(&b, "domain = ")
			write_toml_escaped_string(&b, st.domain)
			strings.write_byte(&b, '\n')
		}
		if len(st.cookie_path) > 0 {
			strings.write_string(&b, "path = ")
			write_toml_escaped_string(&b, st.cookie_path)
			strings.write_byte(&b, '\n')
		}
		if len(st.same_site) > 0 {
			strings.write_string(&b, "same_site = ")
			write_toml_escaped_string(&b, st.same_site)
			strings.write_byte(&b, '\n')
		}
		if len(st.storage_kind) > 0 {
			strings.write_string(&b, "kind = ")
			write_toml_escaped_string(&b, st.storage_kind)
			strings.write_byte(&b, '\n')
		}
		if len(st.filename_contains) > 0 {
			strings.write_string(&b, "filename_contains = ")
			write_toml_escaped_string(&b, st.filename_contains)
			strings.write_byte(&b, '\n')
		}
		if len(st.url_contains) > 0 {
			strings.write_string(&b, "url_contains = ")
			write_toml_escaped_string(&b, st.url_contains)
			strings.write_byte(&b, '\n')
		}
		if len(st.title_contains) > 0 {
			strings.write_string(&b, "title_contains = ")
			write_toml_escaped_string(&b, st.title_contains)
			strings.write_byte(&b, '\n')
		}
		if st.has_prompt_text || len(st.prompt_text) > 0 {
			strings.write_string(&b, "prompt_text = ")
			write_toml_escaped_string(&b, st.prompt_text)
			strings.write_byte(&b, '\n')
		}
		if len(st.method) > 0 {
			strings.write_string(&b, "method = ")
			write_toml_escaped_string(&b, st.method)
			strings.write_byte(&b, '\n')
		}
		if len(st.content_type) > 0 {
			strings.write_string(&b, "content_type = ")
			write_toml_escaped_string(&b, st.content_type)
			strings.write_byte(&b, '\n')
		}
		if len(st.body) > 0 {
			strings.write_string(&b, "body = ")
			write_toml_escaped_string(&b, st.body)
			strings.write_byte(&b, '\n')
		}
		if len(st.body_json) > 0 {
			strings.write_string(&b, "body_json = ")
			write_toml_escaped_string(&b, st.body_json)
			strings.write_byte(&b, '\n')
		}
		if len(st.body_file) > 0 {
			strings.write_string(&b, "body_file = ")
			write_toml_escaped_string(&b, st.body_file)
			strings.write_byte(&b, '\n')
		}
		if len(st.fail_reason) > 0 {
			strings.write_string(&b, "fail_reason = ")
			write_toml_escaped_string(&b, st.fail_reason)
			strings.write_byte(&b, '\n')
		}
		if len(st.headers) > 0 {
			strings.write_string(&b, "headers = { ")
			for h, i in st.headers {
				if i > 0 {
					strings.write_string(&b, ", ")
				}
				write_toml_escaped_string(&b, h[0])
				strings.write_string(&b, " = ")
				write_toml_escaped_string(&b, h[1])
			}
			strings.write_string(&b, " }\n")
		}
		if len(st.files) > 0 {
			write_toml_string_array(&b, "files", st.files)
		}
		if len(st.expect_assert) > 0 {
			strings.write_string(&b, "assert = ")
			write_toml_escaped_string(&b, st.expect_assert)
			strings.write_byte(&b, '\n')
		}
		if len(st.attr) > 0 {
			strings.write_string(&b, "attr = ")
			write_toml_escaped_string(&b, st.attr)
			strings.write_byte(&b, '\n')
		}
		if len(st.prop) > 0 {
			strings.write_string(&b, "prop = ")
			write_toml_escaped_string(&b, st.prop)
			strings.write_byte(&b, '\n')
		}
		if len(st.contains) > 0 {
			strings.write_string(&b, "contains = ")
			write_toml_escaped_string(&b, st.contains)
			strings.write_byte(&b, '\n')
		}
		if len(st.expr) > 0 {
			strings.write_string(&b, "expr = ")
			write_toml_escaped_string(&b, st.expr)
			strings.write_byte(&b, '\n')
		}
		if len(st.axis) > 0 {
			strings.write_string(&b, "axis = ")
			write_toml_escaped_string(&b, st.axis)
			strings.write_byte(&b, '\n')
		}
		if len(st.state) > 0 {
			strings.write_string(&b, "state = ")
			write_toml_escaped_string(&b, st.state)
			strings.write_byte(&b, '\n')
		}
		if len(st.wait_until) > 0 {
			strings.write_string(&b, "wait_until = ")
			write_toml_escaped_string(&b, st.wait_until)
			strings.write_byte(&b, '\n')
		}
		if st.width > 0 {
			fmt.sbprintf(&b, "width = %d\n", st.width)
		}
		if st.height > 0 {
			fmt.sbprintf(&b, "height = %d\n", st.height)
		}
		if st.delay_ms > 0 {
			fmt.sbprintf(&b, "delay_ms = %d\n", st.delay_ms)
		}
		if st.ms > 0 {
			fmt.sbprintf(&b, "ms = %d\n", st.ms)
		}
		if st.status > 0 {
			fmt.sbprintf(&b, "status = %d\n", st.status)
		}
		if st.times > 0 {
			fmt.sbprintf(&b, "times = %d\n", st.times)
		}
		if st.timeout_ms > 0 {
			fmt.sbprintf(&b, "timeout_ms = %d\n", st.timeout_ms)
		}
		if st.has_count {
			fmt.sbprintf(&b, "count = %d\n", st.count)
		}
		if st.max_depth > 0 {
			fmt.sbprintf(&b, "max_depth = %d\n", st.max_depth)
		}
		if st.max_bytes > 0 {
			fmt.sbprintf(&b, "max_bytes = %d\n", st.max_bytes)
		}
		if st.quality > 0 {
			fmt.sbprintf(&b, "quality = %d\n", st.quality)
		}
		if st.min_bytes > 0 {
			fmt.sbprintf(&b, "min_bytes = %d\n", st.min_bytes)
		}
		if st.has_tab_index {
			fmt.sbprintf(&b, "index = %d\n", st.tab_index)
		}
		if st.has_drag_steps {
			fmt.sbprintf(&b, "steps = %d\n", st.drag_steps)
		}
		if st.dx != 0 {
			fmt.sbprintf(&b, "dx = %g\n", st.dx)
		}
		if st.dy != 0 {
			fmt.sbprintf(&b, "dy = %g\n", st.dy)
		}
		if st.has_expires {
			fmt.sbprintf(&b, "expires = %g\n", st.expires)
		}
		if st.has_accept {
			if st.accept {
				strings.write_string(&b, "accept = true\n")
			} else {
				strings.write_string(&b, "accept = false\n")
			}
		}
		if st.interactive_only {
			strings.write_string(&b, "interactive_only = true\n")
		}
		if st.exact {
			strings.write_string(&b, "exact = true\n")
		}
		if st.negate {
			strings.write_string(&b, "negate = true\n")
		}
		if st.http_only {
			strings.write_string(&b, "http_only = true\n")
		}
		if st.secure {
			strings.write_string(&b, "secure = true\n")
		}
		if st.latest {
			strings.write_string(&b, "latest = true\n")
		}
		if st.passthrough {
			strings.write_string(&b, "passthrough = true\n")
		}
		strings.write_byte(&b, '\n')
	}

	out, _ := strings.clone(strings.to_string(b), allocator)
	return out
}

@(private = "file", require_results)
sanitize_repro_stem :: proc(raw: string, allocator: mem.Allocator) -> string {
	b := strings.builder_make(0, 32, allocator)
	defer strings.builder_destroy(&b)
	for i in 0 ..< len(raw) {
		ch := raw[i]
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' {
			strings.write_byte(&b, ch)
		} else if ch == ' ' || ch == '.' || ch == '/' || ch == ':' {
			if strings.builder_len(b) > 0 && b.buf[len(b.buf) - 1] != '-' {
				strings.write_byte(&b, '-')
			}
		}
		if strings.builder_len(b) >= 40 {
			break
		}
	}
	trimmed := strings.trim(strings.to_string(b), "-")
	if len(trimmed) == 0 {
		return clone_str("chaos", allocator)
	}
	return clone_str(trimmed, allocator)
}

@(require_results)
resolve_chaos_repros_dir :: proc(
	workspace_root: string,
	cache_dir: string,
	repro_dir_override: string,
	allocator: mem.Allocator,
) -> (string, bool) {
	if len(repro_dir_override) > 0 {
		return clone_str(repro_dir_override, allocator), true
	}
	base := workspace_root
	owns_base := false
	if len(base) == 0 {
		cwd, err := os.get_working_directory(allocator)
		if err != nil {
			return "", false
		}
		base = cwd
		owns_base = true
	}
	defer if owns_base {
		delete(base, allocator)
	}

	raw_cache := cache_dir if len(cache_dir) > 0 else ".mimir/cache"
	cache_root, cerr := driver.confine_path_to_workspace(base, raw_cache, allocator)
	if cerr != .None {
		return "", false
	}
	defer delete(cache_root, allocator)

	repros_dir, rerr := driver.confine_path_to_workspace(cache_root, "e2e/chaos-repros", allocator)
	if rerr != .None {
		return "", false
	}
	return repros_dir, true
}

// Write a `.e2e.toml` repro strictly confined inside `<cache_dir>/e2e/chaos-repros/<name>-<seed>.e2e.toml`.
@(require_results)
write_repro_toml :: proc(
	opts: Chaos_Options,
	name: string,
	seed: u64,
	toml_content: string,
	allocator: mem.Allocator,
) -> (string, bool) {
	repros_dir, dir_ok := resolve_chaos_repros_dir(opts.workspace_root, opts.cache_dir, opts.repro_dir_override, allocator)
	if !dir_ok || len(repros_dir) == 0 {
		return "", false
	}
	defer delete(repros_dir, allocator)

	if !os.is_directory(repros_dir) {
		if err := os.make_directory_all(repros_dir, os.perm(0o755)); err != nil && !os.is_directory(repros_dir) {
			return "", false
		}
	}
	if len(opts.repro_dir_override) == 0 {
		// Ensure `<cache_dir>/.gitignore` (`*\n`) exists whenever writing into the workspace cache.
		base := opts.workspace_root
		owns_base := false
		if len(base) == 0 {
			if cwd, err := os.get_working_directory(allocator); err == nil {
				base = cwd
				owns_base = true
			}
		}
		if len(base) > 0 {
			raw_cache := opts.cache_dir if len(opts.cache_dir) > 0 else ".mimir/cache"
			if cache_root, cerr := driver.confine_path_to_workspace(base, raw_cache, allocator); cerr == .None {
				driver.ensure_artifacts_gitignore(cache_root, allocator)
				delete(cache_root, allocator)
			}
		}
		if owns_base {
			delete(base, allocator)
		}
	}

	stem := sanitize_repro_stem(name, allocator)
	defer delete(stem, allocator)

	filename := fmt.aprintf("%s-%016x.e2e.toml", stem, seed, allocator = allocator)
	defer delete(filename, allocator)

	out_path, cerr := driver.confine_path_to_workspace(repros_dir, filename, allocator)
	if cerr != .None {
		return "", false
	}

	if werr := os.write_entire_file(out_path, transmute([]u8)toml_content); werr != nil {
		delete(out_path, allocator)
		return "", false
	}
	return out_path, true
}

// Resolve `--replay <seed|file>` target to a `.e2e.toml` path.
@(require_results)
resolve_repro_path :: proc(
	target: string,
	workspace_root: string,
	cache_dir: string,
	cwd: string,
	allocator: mem.Allocator,
	repro_dir_override: string = "",
) -> (string, bool) {
	trimmed := strings.trim_space(target)
	if len(trimmed) == 0 {
		return "", false
	}

	// 1. Direct file path lookup strictly confined to workspace_root (never escaping workspace or process CWD).
	confine_root := workspace_root
	if len(confine_root) == 0 {
		confine_root = cwd
	}
	if len(confine_root) == 0 {
		confine_root = repro_dir_override
	}
	cand := trimmed
	owns_cand := false
	if !filepath.is_abs(trimmed) && len(cwd) > 0 {
		if joined, jerr := filepath.join({cwd, trimmed}, allocator); jerr == .None {
			cand = joined
			owns_cand = true
		}
	}
	if confined, cerr := driver.confine_path_to_workspace(confine_root, cand, allocator); cerr == .None {
		if os.is_file(confined) {
			if owns_cand {
				delete(cand, allocator)
			}
			return confined, true
		}
		delete(confined, allocator)
	}
	if owns_cand {
		delete(cand, allocator)
	}
	// If invoked from a workspace subdirectory with a workspace-relative path, also check strictly under workspace_root.
	if len(workspace_root) > 0 && len(cwd) > 0 && cwd != workspace_root && !filepath.is_abs(trimmed) {
		if confined, cerr := driver.confine_path_to_workspace(workspace_root, trimmed, allocator); cerr == .None {
			if os.is_file(confined) {
				return confined, true
			}
			delete(confined, allocator)
		}
	}

	// 2. Seed lookup inside `<cache_dir>/e2e/chaos-repros/*-<hex16>.e2e.toml`.
	seed_val, seed_ok := parse_seed(trimmed)
	if !seed_ok {
		return "", false
	}
	repros_dir, dir_ok := resolve_chaos_repros_dir(workspace_root, cache_dir, repro_dir_override, allocator)
	if !dir_ok || !os.is_directory(repros_dir) {
		delete(repros_dir, allocator)
		return "", false
	}
	defer delete(repros_dir, allocator)

	suffix := fmt.aprintf("-%016x.e2e.toml", seed_val, allocator = allocator)
	defer delete(suffix, allocator)

	entries, err := os.read_all_directory_by_path(repros_dir, allocator)
	if err != nil {
		return "", false
	}
	defer os.file_info_slice_delete(entries, allocator)

	matches, merr := make([dynamic]string, 0, 4, allocator)
	if merr != .None {
		return "", false
	}
	defer {
		for m in matches {
			delete(m, allocator)
		}
		delete(matches)
	}

	for fi in entries {
		if fi.type != .Regular {
			continue
		}
		if strings.has_suffix(fi.name, suffix) {
			if confined, cerr := driver.confine_path_to_workspace(repros_dir, fi.name, allocator); cerr == .None {
				_, _ = append(&matches, confined)
			}
		}
	}
	if len(matches) == 0 {
		return "", false
	}
	if len(matches) > 1 {
		slice.sort(matches[:])
	}
	return clone_str(matches[0], allocator), true
}

SHRINK_TRIAL_MAX_ACTION_TIMEOUT_MS :: 1500

// Cap per-action & expect timeouts during ddmin candidate trials so invalid subsets fail fast
// instead of burning 8-10s per broken candidate.
@(require_results)
shrink_trial_options :: proc(opts: Chaos_Options) -> Chaos_Options {
	eff := effective_options(opts)
	eff.default_timeout_ms = min(eff.default_timeout_ms, SHRINK_TRIAL_MAX_ACTION_TIMEOUT_MS)
	eff.expect_timeout_ms = min(eff.expect_timeout_ms, SHRINK_TRIAL_MAX_ACTION_TIMEOUT_MS)
	return eff
}

// Execute a recorded step list in a fresh isolated BrowserContext and evaluate all chaos oracles.
// Used by both Stufe B shrinker and `--replay` verification!
@(require_results)
run_recorded_steps_check :: proc(
	br: ^driver.Browser,
	steps: []Recorded_Step,
	base_url: string,
	viewport: string,
	opts: Chaos_Options,
	check_overflow_always: bool,
	allocator: mem.Allocator,
) -> (hit: Oracle_Hit, has_hit: bool) {
	if br == nil || br.cdp == nil || len(steps) == 0 {
		return {}, false
	}
	eff := effective_options(opts)
	toml_src := format_repro_toml(
		"replay-probe",
		base_url,
		viewport,
		eff.seed,
		"replay",
		"",
		len(steps),
		len(steps),
		steps,
		allocator,
		eff.ignore_console_errors,
		eff.ignore_network_urls,
	)
	defer delete(toml_src, allocator)

	sc, msg, perr := runner.parse_scenario_toml(toml_src, allocator)
	delete(msg, allocator)
	if perr != .None {
		return {}, false
	}
	defer runner.scenario_destroy(&sc)

	return run_scenario_oracle_probe(br, &sc, eff, check_overflow_always, allocator)
}

@(private = "file")
Probe_Hook_State :: struct {
	oc:                    Oracle_Context,
	check_overflow_always: bool,
	saw_dup_trigger:       bool,
	saw_overflow_trigger:  bool,
	saw_mock_step:         bool,
	network_hold_ms:       int,
	stuck_busy_ms:         int,
	dup_since_seq:         u64,
	hit:                   Oracle_Hit,
	has_hit:               bool,
	allocator:             mem.Allocator,
}

@(private = "file")
probe_on_session_ready :: proc(s: ^driver.Session, sc: ^runner.Scenario, user_data: rawptr) {
	st := (^Probe_Hook_State)(user_data)
	st.oc.session = s
	oracle_init_session(s, st.allocator)
	st.oc.telemetry_baseline = driver.capture_telemetry_baseline(s, st.allocator)
	st.oc.has_telemetry_baseline = true
}

@(private = "file")
probe_on_session_teardown :: proc(s: ^driver.Session, sc: ^runner.Scenario, user_data: rawptr) {
	st := (^Probe_Hook_State)(user_data)
	// Wait (bounded) for pending delayed passthrough mocks to flush + short settle window,
	// then run a final oracle check so out-of-order response crashes & stuck spinners reproduce cleanly!
	if !st.has_hit {
		max_wait_ms := max(st.network_hold_ms, 500) + 300
		waited_delayed := driver.mock_wait_delayed_flush(s, max_wait_ms)
		if waited_delayed || st.saw_mock_step {
			time.sleep(150 * time.Millisecond)
			if settle_v, serr := driver.eval_string(s, "'settle'", st.allocator, 1500); serr == .None {
				delete(settle_v, st.allocator)
			}
			flags := Oracle_Check_Flags{
				check_overflow   = st.check_overflow_always || st.saw_overflow_trigger,
				check_dup_post   = st.saw_dup_trigger,
				dup_since_seq    = st.dup_since_seq,
				check_stuck_busy = st.saw_mock_step,
				stuck_busy_ms    = st.stuck_busy_ms,
			}
			if h, ok := oracle_check(&st.oc, flags, st.allocator); ok {
				if h.severity == "error" {
					st.hit = h
					st.has_hit = true
				} else {
					oracle_hit_destroy(&h)
				}
			}
		}
	}
	oracle_teardown_session(s)
}

@(private = "file")
probe_before_step :: proc(
	s: ^driver.Session,
	sc: ^runner.Scenario,
	step: ^runner.Step,
	step_idx: int,
	user_data: rawptr,
) -> runner.Step_Hook_Action {
	st := (^Probe_Hook_State)(user_data)
	if step.kind == .Dblclick {
		_, _, nseq := cdp.session_telemetry_seqs(s.cdp, s.session_id)
		st.dup_since_seq = nseq
		st.saw_dup_trigger = true
	}
	if step.kind == .Fill || step.kind == .Viewport {
		st.saw_overflow_trigger = true
	}
	if step.kind == .Mock {
		st.saw_mock_step = true
	}
	return .Continue
}

@(private = "file")
probe_after_step :: proc(
	s: ^driver.Session,
	sc: ^runner.Scenario,
	step: ^runner.Step,
	step_idx: int,
	res: ^runner.Step_Result,
	user_data: rawptr,
) -> bool {
	st := (^Probe_Hook_State)(user_data)
	if step.kind == .Goto && !st.oc.baseline.captured {
		oracle_capture_baseline(&st.oc, st.allocator)
	}
	if step.kind == .Dblclick || step.kind == .Click || step.kind == .Fill || step.kind == .Viewport {
		time.sleep(120 * time.Millisecond)
	}
	flags := Oracle_Check_Flags{
		check_overflow = st.check_overflow_always || st.saw_overflow_trigger,
		check_dup_post = st.saw_dup_trigger,
		dup_since_seq  = st.dup_since_seq,
	}
	if h, ok := oracle_check(&st.oc, flags, st.allocator); ok {
		if h.severity == "error" {
			st.hit = h
			st.has_hit = true
			return false
		}
		oracle_hit_destroy(&h)
	}
	if !res.ok && step.kind == .Expect {
		st.hit = Oracle_Hit{
			code      = clone_str(DIAG_X_CHAOS_EXPECT_RACE, st.allocator),
			severity  = clone_str("error", st.allocator),
			detail    = clone_str(res.error_msg, st.allocator),
			allocator = st.allocator,
		}
		st.has_hit = true
		return false
	}
	return true
}

@(require_results)
run_scenario_oracle_probe :: proc(
	br: ^driver.Browser,
	sc: ^runner.Scenario,
	opts: Chaos_Options,
	check_overflow_always: bool,
	allocator: mem.Allocator,
) -> (hit: Oracle_Hit, has_hit: bool) {
	if len(opts.base_url_override) > 0 {
		rewrite_scenario_origin(sc, opts.base_url_override)
	}
	eff_ignore_con := merge_patterns(opts.ignore_console_errors, sc.ignore_console_errors, allocator)
	defer delete(eff_ignore_con, allocator)
	eff_ignore_net := merge_patterns(opts.ignore_network_urls, sc.ignore_network_urls, allocator)
	defer delete(eff_ignore_net, allocator)

	state := Probe_Hook_State{
		oc = Oracle_Context{
			duplicate_post_policy      = opts.duplicate_post_policy,
			duplicate_post_window_ms   = opts.duplicate_post_window_ms,
			ignore_console_errors      = eff_ignore_con,
			ignore_network_urls        = eff_ignore_net,
			ignore_duplicate_post_urls = opts.ignore_duplicate_post_urls,
			allocator                  = allocator,
		},
		check_overflow_always = check_overflow_always,
		network_hold_ms       = opts.network_hold_ms,
		stuck_busy_ms         = opts.stuck_busy_ms,
		allocator             = allocator,
	}
	defer oracle_context_destroy(&state.oc)

	hooks := runner.Step_Hooks{
		on_session_ready    = probe_on_session_ready,
		on_session_teardown = probe_on_session_teardown,
		before_step         = probe_before_step,
		after_step          = probe_after_step,
		user_data           = &state,
	}

	rr, _ := runner.run_scenario(
		sc,
		runner.Run_Options{
			workspace_root                = opts.workspace_root,
			cache_dir                     = opts.cache_dir,
			base_url_override             = opts.base_url_override,
			existing_browser              = br,
			default_timeout_ms            = opts.default_timeout_ms,
			navigation_timeout_ms         = opts.navigation_timeout_ms,
			expect_timeout_ms             = opts.expect_timeout_ms + opts.network_hold_ms,
			testid_attr                   = opts.testid_attr,
			ignore_console_errors         = opts.ignore_console_errors,
			ignore_network_urls           = opts.ignore_network_urls,
			disable_screenshot_on_failure = true,
			step_hooks                    = &hooks,
		},
		allocator,
	)
	defer runner.run_result_destroy(&rr)

	if state.has_hit {
		return state.hit, true
	}
	return {}, false
}

// Shrink a Stufe B explorer step trace (pins step 0 `goto` and final step `N-1`, ddmin on middle `1..<N-1`).
@(require_results)
shrink_explorer_steps :: proc(
	br: ^driver.Browser,
	steps: []Recorded_Step,
	base_url: string,
	viewport: string,
	want_sig: Oracle_Signature,
	opts: Chaos_Options,
	allocator: mem.Allocator,
) -> []Recorded_Step {
	if len(steps) <= 2 || opts.no_shrink {
		out, _ := make([]Recorded_Step, len(steps), allocator)
		for st, i in steps {
			out[i] = recorded_step_clone(st, allocator)
		}
		return out
	}

	Mid_Ctx :: struct {
		br:        ^driver.Browser,
		all_steps: []Recorded_Step,
		base_url:  string,
		viewport:  string,
		want_sig:  Oracle_Signature,
		opts:      Chaos_Options,
		allocator: mem.Allocator,
	}

	pred :: proc(subset: []int, user_data: rawptr) -> bool {
		ctx := (^Mid_Ctx)(user_data)
		trial, terr := make([dynamic]Recorded_Step, 0, len(subset) + 2, ctx.allocator)
		if terr != .None {
			return false
		}
		defer delete(trial)
		_, _ = append(&trial, ctx.all_steps[0])
		for idx in subset {
			_, _ = append(&trial, ctx.all_steps[idx])
		}
		_, _ = append(&trial, ctx.all_steps[len(ctx.all_steps) - 1])

		check_ov := ctx.want_sig.code == DIAG_X_CHAOS_OVERFLOW
		h, ok := run_recorded_steps_check(ctx.br, trial[:], ctx.base_url, ctx.viewport, ctx.opts, check_ov, ctx.allocator)
		if !ok {
			return false
		}
		got_sig := make_oracle_signature(h.code, h.detail)
		matched := signature_matches(ctx.want_sig, got_sig)
		oracle_hit_destroy(&h)
		return matched
	}

	mid_indices, _ := make([]int, len(steps) - 2, allocator)
	defer delete(mid_indices, allocator)
	for i in 0 ..< len(mid_indices) {
		mid_indices[i] = i + 1
	}

	trial_opts := shrink_trial_options(opts)
	ctx := Mid_Ctx{
		br        = br,
		all_steps = steps,
		base_url  = base_url,
		viewport  = viewport,
		want_sig  = want_sig,
		opts      = trial_opts,
		allocator = allocator,
	}

	// First try empty middle (only step 0 + final step) as a fast-path win!
	if pred(nil, &ctx) {
		out, _ := make([]Recorded_Step, 2, allocator)
		out[0] = recorded_step_clone(steps[0], allocator)
		out[1] = recorded_step_clone(steps[len(steps) - 1], allocator)
		return out
	}

	shrunk_mid := ddmin_indices(mid_indices, trial_opts.max_shrink_attempts, trial_opts.shrink_timeout_ms, pred, &ctx, allocator)
	defer delete(shrunk_mid, allocator)

	out, _ := make([]Recorded_Step, len(shrunk_mid) + 2, allocator)
	out[0] = recorded_step_clone(steps[0], allocator)
	for idx, i in shrunk_mid {
		out[i + 1] = recorded_step_clone(steps[idx], allocator)
	}
	out[len(out) - 1] = recorded_step_clone(steps[len(steps) - 1], allocator)
	return out
}

// Shrink a Stufe A scenario repro step trace (trim trailing steps + ddmin intermediate non-pinned steps).
@(require_results)
shrink_scenario_repro_steps :: proc(
	br: ^driver.Browser,
	steps: []Recorded_Step,
	base_url: string,
	viewport: string,
	want_sig: Oracle_Signature,
	opts: Chaos_Options,
	allocator: mem.Allocator,
	ignore_console_errors: []string = nil,
	ignore_network_urls: []string = nil,
) -> []Recorded_Step {
	if len(steps) <= 2 || opts.no_shrink {
		out, _ := make([]Recorded_Step, len(steps), allocator)
		for st, i in steps {
			out[i] = recorded_step_clone(st, allocator)
		}
		return out
	}

	trial_opts := shrink_trial_options(opts)
	merged_con := merge_patterns(trial_opts.ignore_console_errors, ignore_console_errors, allocator)
	defer delete(merged_con, allocator)
	merged_net := merge_patterns(trial_opts.ignore_network_urls, ignore_network_urls, allocator)
	defer delete(merged_net, allocator)
	trial_opts.ignore_console_errors = merged_con
	trial_opts.ignore_network_urls = merged_net

	eff_attempts := trial_opts.max_shrink_attempts
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(trial_opts.shrink_timeout_ms) * i64(time.Millisecond),
	}
	check_ov := want_sig.code == DIAG_X_CHAOS_OVERFLOW

	// Phase 1: Trim trailing steps from the end while preserving exact oracle signature.
	cur_len := len(steps)
	attempts := 0
	for cur_len > 2 && attempts < eff_attempts / 2 && time.tick_now()._nsec < deadline._nsec {
		trial := steps[:cur_len - 1]
		attempts += 1
		h, ok := run_recorded_steps_check(br, trial, base_url, viewport, trial_opts, check_ov, allocator)
		if ok {
			got_sig := make_oracle_signature(h.code, h.detail)
			matched := signature_matches(want_sig, got_sig)
			oracle_hit_destroy(&h)
			if matched {
				cur_len -= 1
				continue
			}
		}
		break
	}

	trimmed := steps[:cur_len]
	if len(trimmed) <= 2 || attempts >= eff_attempts || time.tick_now()._nsec >= deadline._nsec {
		out, _ := make([]Recorded_Step, len(trimmed), allocator)
		for st, i in trimmed {
			out[i] = recorded_step_clone(st, allocator)
		}
		return out
	}

	// Phase 2: ddmin intermediate steps while keeping step 0 and final step pinned.
	rem_opts := trial_opts
	rem_opts.max_shrink_attempts = max(1, eff_attempts - attempts)
	return shrink_explorer_steps(br, trimmed, base_url, viewport, want_sig, rem_opts, allocator)
}

// Replay a saved `.e2e.toml` chaos repro (by seed or file path).
// Returns `repro_found = false` with `error_code = X9488` when missing or invalid!
@(require_results)
replay_repro :: proc(
	target: string,
	opts: Chaos_Options,
	cwd: string,
	allocator: mem.Allocator,
) -> (res: Chaos_Result, repro_found: bool) {
	t0 := time.tick_now()

	path, found := resolve_repro_path(target, opts.workspace_root, opts.cache_dir, cwd, allocator, opts.repro_dir_override)
	resolved_opts := opts
	if !resolved_opts.has_seed {
		if found && len(path) > 0 {
			raw_bytes, rerr := os.read_entire_file(path, allocator)
			if rerr == nil {
				if parsed_seed, sok := extract_repro_seed(path, string(raw_bytes)); sok {
					resolved_opts.seed = parsed_seed
					resolved_opts.has_seed = true
				}
				delete(raw_bytes, allocator)
			} else if parsed_seed, sok := extract_repro_seed(path, ""); sok {
				resolved_opts.seed = parsed_seed
				resolved_opts.has_seed = true
			}
		} else if parsed_seed, sok := parse_seed(target); sok {
			resolved_opts.seed = parsed_seed
			resolved_opts.has_seed = true
		}
	}
	eff := effective_options(resolved_opts)

	if !found || len(path) == 0 {
		return Chaos_Result{
			mode         = clone_str("replay", allocator),
			target       = clone_str(target, allocator),
			seed         = eff.seed,
			passed       = false,
			duration_ms  = f64(time.tick_since(t0)) / f64(time.Millisecond),
			error_code   = clone_str(DIAG_X_CHAOS_REPRO_NOT_FOUND, allocator),
			error_detail = fmt.aprintf("E[%s] chaos repro not found for %q", DIAG_X_CHAOS_REPRO_NOT_FOUND, target, allocator = allocator),
			allocator    = allocator,
		}, false
	}
	defer delete(path, allocator)

	sc, msg, lerr := runner.load_scenario_file(path, allocator)
	if lerr != .None {
		det := fmt.aprintf("E[%s] invalid chaos repro %q: %s", DIAG_X_CHAOS_REPRO_NOT_FOUND, path, msg, allocator = allocator)
		delete(msg, allocator)
		return Chaos_Result{
			mode         = clone_str("replay", allocator),
			target       = clone_str(path, allocator),
			seed         = eff.seed,
			passed       = false,
			duration_ms  = f64(time.tick_since(t0)) / f64(time.Millisecond),
			error_code   = clone_str(DIAG_X_CHAOS_REPRO_NOT_FOUND, allocator),
			error_detail = det,
			allocator    = allocator,
		}, false
	}
	delete(msg, allocator)
	defer runner.scenario_destroy(&sc)

	br := eff.existing_browser
	owns_br := false
	if br == nil {
		launched, detail, berr := driver.browser_launch(eff.browser_opts, allocator)
		if berr != .None {
			return Chaos_Result{
				mode         = clone_str("replay", allocator),
				target       = clone_str(path, allocator),
				seed         = eff.seed,
				passed       = false,
				duration_ms  = f64(time.tick_since(t0)) / f64(time.Millisecond),
				error_code   = clone_str(driver.driver_error_code(berr), allocator),
				error_detail = detail,
				allocator    = allocator,
			}, true
		}
		delete(detail, allocator)
		br = launched
		owns_br = true
	}
	defer if owns_br {
		driver.browser_close(br)
	}

	hit, has_hit := run_scenario_oracle_probe(br, &sc, eff, false, allocator)
	if !has_hit {
		return Chaos_Result{
			mode           = clone_str("replay", allocator),
			target         = clone_str(path, allocator),
			seed           = eff.seed,
			passed         = true,
			profiles_run   = 1,
			steps_executed = len(sc.steps),
			duration_ms    = f64(time.tick_since(t0)) / f64(time.Millisecond),
			allocator      = allocator,
		}, true
	}

	findings, _ := make([]Chaos_Finding, 1, allocator)
	findings[0] = Chaos_Finding{
		code           = hit.code,
		severity       = hit.severity,
		profile        = clone_str("replay", allocator),
		scenario       = clone_str(sc.name, allocator),
		seed           = eff.seed,
		step_index     = -1,
		url            = hit.url,
		detail         = hit.detail,
		repro_path     = clone_str(path, allocator),
		shrunk_steps   = len(sc.steps),
		original_steps = len(sc.steps),
		allocator      = allocator,
	}
	return Chaos_Result{
		mode           = clone_str("replay", allocator),
		target         = clone_str(path, allocator),
		seed           = eff.seed,
		passed         = false,
		profiles_run   = 1,
		steps_executed = len(sc.steps),
		duration_ms    = f64(time.tick_since(t0)) / f64(time.Millisecond),
		findings       = findings,
		allocator      = allocator,
	}, true
}
