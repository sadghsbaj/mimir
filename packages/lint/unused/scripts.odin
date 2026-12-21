#+vet explicit-allocators
package lint_unused

import "mimir:arena"

// Lightweight shell command tokenizer for `package.json` `scripts` values.
// Extracts invoked CLI binaries and local script file arguments (`node scripts/foo.mjs`).
@(private = "package")
parse_package_script :: proc(
	a: ^arena.Arena,
	script: Script_Entry,
	bins_out: ^[dynamic]Script_Binary_Ref,
	files_out: ^[dynamic]Script_File_Ref,
	pkg_scripts: []Script_Entry,
) {
	cmd := script.command
	if len(cmd) == 0 {
		return
	}

	tokens, tok_ok := _tokenize_shell(a, cmd)
	if !tok_ok || len(tokens) == 0 {
		return
	}

	i := 0
	for i < len(tokens) {
		// Find next command segment bounded by `;`, `&&`, `||`, `|`, `&`, `\n`.
		seg_start := i
		for i < len(tokens) && !tokens[i].is_sep {
			i += 1
		}
		seg := tokens[seg_start:i]
		if i < len(tokens) && tokens[i].is_sep {
			i += 1
		}
		if len(seg) > 0 {
			_analyze_script_segment(seg, script, bins_out, files_out, pkg_scripts)
		}
	}
}

@(private = "file")
_Shell_Token :: struct {
	text:   string,
	is_sep: bool,
}

@(private = "file", require_results)
_tokenize_shell :: proc(a: ^arena.Arena, cmd: string) -> ([]_Shell_Token, bool) {
	alloc := arena.allocator(a)
	out, err := make([dynamic]_Shell_Token, 0, 16, alloc)
	if err != nil {
		return nil, false
	}

	n := len(cmd)
	i := 0
	for i < n {
		// Skip horizontal whitespace.
		for i < n && (cmd[i] == ' ' || cmd[i] == '\t' || cmd[i] == '\r') {
			i += 1
		}
		if i >= n {
			break
		}

		c := cmd[i]
		if c == '\n' || c == ';' {
			_, _ = append(&out, _Shell_Token{text = cmd[i:i + 1], is_sep = true})
			i += 1
			continue
		}
		if c == '&' || c == '|' {
			if i + 1 < n && cmd[i + 1] == c {
				_, _ = append(&out, _Shell_Token{text = cmd[i:i + 2], is_sep = true})
				i += 2
			} else {
				_, _ = append(&out, _Shell_Token{text = cmd[i:i + 1], is_sep = true})
				i += 1
			}
			continue
		}
		if c == '(' || c == ')' {
			_, _ = append(&out, _Shell_Token{text = cmd[i:i + 1], is_sep = true})
			i += 1
			continue
		}
		// Skip shell redirections like `2>&1`, `>/dev/null`, `<input`.
		if c == '>' || c == '<' {
			for i < n && cmd[i] != ' ' && cmd[i] != '\t' && cmd[i] != ';' && cmd[i] != '&' && cmd[i] != '|' && cmd[i] != '\n' {
				i += 1
			}
			continue
		}

		// Scan a shell word (handling quotes and backslash escapes).
		start := i
		has_quotes := false
		for i < n {
			ch := cmd[i]
			if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' || ch == ';' || ch == '&' || ch == '|' || ch == '(' || ch == ')' {
				break
			}
			if ch == '\\' && i + 1 < n {
				has_quotes = true
				i += 2
				continue
			}
			if ch == '\'' {
				has_quotes = true
				i += 1
				for i < n && cmd[i] != '\'' {
					i += 1
				}
				if i < n {
					i += 1
				}
				continue
			}
			if ch == '"' {
				has_quotes = true
				i += 1
				for i < n && cmd[i] != '"' {
					if cmd[i] == '\\' && i + 1 < n {
						i += 2
					} else {
						i += 1
					}
				}
				if i < n {
					i += 1
				}
				continue
			}
			i += 1
		}

		word := cmd[start:i]
		if has_quotes {
			word = _unquote_shell_word(a, word)
		}
		if len(word) > 0 {
			_, _ = append(&out, _Shell_Token{text = word, is_sep = false})
		}
	}

	return out[:], true
}

@(private = "file", require_results)
_unquote_shell_word :: proc(a: ^arena.Arena, raw: string) -> string {
	buf, err := arena.alloc_slice(a, u8, len(raw))
	if err != nil {
		return raw
	}
	w := 0
	i := 0
	n := len(raw)
	for i < n {
		c := raw[i]
		if c == '\\' && i + 1 < n {
			buf[w] = raw[i + 1]
			w += 1
			i += 2
		} else if c == '\'' {
			i += 1
			for i < n && raw[i] != '\'' {
				buf[w] = raw[i]
				w += 1
				i += 1
			}
			if i < n {
				i += 1
			}
		} else if c == '"' {
			i += 1
			for i < n && raw[i] != '"' {
				if raw[i] == '\\' && i + 1 < n {
					buf[w] = raw[i + 1]
					w += 1
					i += 2
				} else {
					buf[w] = raw[i]
					w += 1
					i += 1
				}
			}
			if i < n {
				i += 1
			}
		} else {
			buf[w] = c
			w += 1
			i += 1
		}
	}
	return string(buf[:w])
}

@(private = "file")
_analyze_script_segment :: proc(
	seg: []_Shell_Token,
	script: Script_Entry,
	bins_out: ^[dynamic]Script_Binary_Ref,
	files_out: ^[dynamic]Script_File_Ref,
	pkg_scripts: []Script_Entry,
) {
	idx := 0
	// Skip leading shell keywords (`if`, `then`, `else`, `elif`, `fi`, `do`, `done`, `!`).
	for idx < len(seg) {
		t := seg[idx].text
		if t == "!" || t == "if" || t == "then" || t == "else" || t == "elif" || t == "fi" || t == "do" || t == "done" {
			idx += 1
			continue
		}
		// Skip leading `VAR=value` environment assignments.
		if _is_env_assignment(t) {
			idx += 1
			continue
		}
		break
	}
	if idx >= len(seg) {
		return
	}

	// Unwrap command prefixes (`env`, `cross-env`, `npx`, `pnpx`, `bunx`, `exec`, `time`, `nohup`, `command`, `dotenv`).
	for idx < len(seg) {
		cmd := seg[idx].text
		if cmd == "env" || cmd == "exec" || cmd == "time" || cmd == "nohup" || cmd == "command" || cmd == "nice" {
			idx += 1
			for idx < len(seg) && (_is_env_assignment(seg[idx].text) || str_has_prefix(seg[idx].text, "-")) {
				idx += 1
			}
			continue
		}
		if cmd == "cross-env" {
			_, _ = append(bins_out, Script_Binary_Ref{
				name        = cmd,
				script_name = script.name,
				span        = script.value_span,
			})
			idx += 1
			for idx < len(seg) && _is_env_assignment(seg[idx].text) {
				idx += 1
			}
			continue
		}
		if cmd == "dotenv" {
			_, _ = append(bins_out, Script_Binary_Ref{
				name        = cmd,
				script_name = script.name,
				span        = script.value_span,
			})
			idx += 1
			for idx < len(seg) {
				t := seg[idx].text
				if t == "--" {
					idx += 1
					break
				}
				if t == "-e" || t == "-f" || t == "-v" {
					idx += 2
					continue
				}
				if str_has_prefix(t, "-") {
					idx += 1
					continue
				}
				break
			}
			continue
		}
		if cmd == "npx" || cmd == "pnpx" || cmd == "bunx" {
			idx += 1
			for idx < len(seg) {
				t := seg[idx].text
				if t == "--" {
					idx += 1
					break
				}
				if t == "-p" || t == "--package" || t == "-c" || t == "--call" {
					idx += 2
					continue
				}
				if str_has_prefix(t, "-") {
					idx += 1
					continue
				}
				break
			}
			continue
		}
		break
	}

	if idx >= len(seg) {
		return
	}

	bin := seg[idx].text
	args := seg[idx + 1:]

	// Skip shell variable expansion (`$BIN`, `${CMD}`).
	if len(bin) == 0 || bin[0] == '$' || bin[0] == '#' {
		return
	}

	// Package manager subcommands (`npm run x`, `pnpm exec vitest`, `yarn build`, `bun run x`).
	if bin == "npm" || bin == "pnpm" || bin == "yarn" || bin == "bun" {
		_analyze_pkg_manager_cmd(bin, args, script, bins_out, files_out, pkg_scripts)
		return
	}

	// Local executable path (`./scripts/run.mjs` or `node_modules/.bin/tsc`).
	if _looks_like_path(bin) {
		if str_has_prefix(bin, "node_modules/.bin/") || str_has_prefix(bin, "./node_modules/.bin/") {
			base := _path_basename(bin)
			if len(base) > 0 {
				_, _ = append(bins_out, Script_Binary_Ref{
					name        = base,
					script_name = script.name,
					span        = script.value_span,
				})
			}
		} else if _looks_like_script_file(bin) {
			_, _ = append(files_out, Script_File_Ref{
				path        = bin,
				script_name = script.name,
				span        = script.value_span,
			})
		}
		return
	}

	// Record binary invocation.
	_, _ = append(bins_out, Script_Binary_Ref{
		name        = bin,
		script_name = script.name,
		span        = script.value_span,
	})

	// If this is a JS/TS runtime, extract local script file path from arguments (`node scripts/gen.mjs`).
	if _is_js_runtime(bin) {
		_extract_runtime_script_files(args, script, files_out)
	}
}

@(private = "file")
_analyze_pkg_manager_cmd :: proc(
	pm: string,
	args: []_Shell_Token,
	script: Script_Entry,
	bins_out: ^[dynamic]Script_Binary_Ref,
	files_out: ^[dynamic]Script_File_Ref,
	pkg_scripts: []Script_Entry,
) {
	if len(args) == 0 {
		return
	}
	// Skip leading package manager flags (`pnpm --filter app ...`, `npm -s run ...`).
	i := 0
	for i < len(args) && str_has_prefix(args[i].text, "-") {
		t := args[i].text
		if t == "--filter" || t == "-F" || t == "--workspace" || t == "-w" || t == "--dir" || t == "-C" || t == "--prefix" {
			i += 2
		} else {
			i += 1
		}
	}
	if i >= len(args) {
		return
	}
	sub := args[i].text
	// `pnpm exec <bin>` / `npm exec <bin>` / `yarn exec <bin>` -> analyze rest as a command!
	if sub == "exec" || sub == "x" {
		if i + 1 < len(args) {
			_analyze_script_segment(args[i + 1:], script, bins_out, files_out, pkg_scripts)
		}
		return
	}
	// `bun run scripts/foo.ts` or `bun scripts/foo.ts`
	if pm == "bun" {
		target_idx := i + 1 if sub == "run" else i
		if target_idx < len(args) && _looks_like_script_file(args[target_idx].text) {
			_, _ = append(files_out, Script_File_Ref{
				path        = args[target_idx].text,
				script_name = script.name,
				span        = script.value_span,
			})
		}
		return
	}
	// `npm run <script>`, `pnpm <script>`, `yarn <script>` — no unlisted binary unless not a script/builtin.
	_ = pkg_scripts
}

@(private = "file")
_extract_runtime_script_files :: proc(
	args: []_Shell_Token,
	script: Script_Entry,
	files_out: ^[dynamic]Script_File_Ref,
) {
	i := 0
	for i < len(args) {
		t := args[i].text
		if t == "--" {
			if i + 1 < len(args) && _looks_like_script_file(args[i + 1].text) {
				_, _ = append(files_out, Script_File_Ref{
					path        = args[i + 1].text,
					script_name = script.name,
					span        = script.value_span,
				})
			}
			return
		}
		if t == "-e" || t == "--eval" || t == "-p" || t == "--print" {
			// Inline code evaluation; no script file.
			return
		}
		if t == "-r" || t == "--require" || t == "--import" || t == "--loader" || t == "--conditions" || t == "-C" || t == "--env-file" {
			i += 2
			continue
		}
		if str_has_prefix(t, "-") {
			i += 1
			continue
		}
		// First positional argument to node/tsx/ts-node/deno is the script path.
		if _looks_like_script_file(t) || _looks_like_path(t) {
			_, _ = append(files_out, Script_File_Ref{
				path        = t,
				script_name = script.name,
				span        = script.value_span,
			})
		}
		return
	}
}

@(private = "file", require_results)
_is_env_assignment :: proc "contextless" (s: string) -> bool {
	if len(s) < 2 {
		return false
	}
	c0 := s[0]
	if !((c0 >= 'A' && c0 <= 'Z') || (c0 >= 'a' && c0 <= 'z') || c0 == '_') {
		return false
	}
	for i in 1 ..< len(s) {
		c := s[i]
		if c == '=' {
			return true
		}
		if !((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_') {
			return false
		}
	}
	return false
}

@(private = "file", require_results)
_is_js_runtime :: proc "contextless" (bin: string) -> bool {
	switch bin {
	case "node", "tsx", "ts-node", "bun", "deno", "jiti", "vite-node":
		return true
	}
	return false
}

@(private = "file", require_results)
_looks_like_path :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	if s[0] == '.' || s[0] == '/' {
		return true
	}
	for i in 0 ..< len(s) {
		if s[i] == '/' || s[i] == '\\' {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_looks_like_script_file :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || s[0] == '-' || s[0] == '$' {
		return false
	}
	return str_has_suffix(s, ".js") ||
		str_has_suffix(s, ".mjs") ||
		str_has_suffix(s, ".cjs") ||
		str_has_suffix(s, ".ts") ||
		str_has_suffix(s, ".mts") ||
		str_has_suffix(s, ".cts") ||
		str_has_suffix(s, ".jsx") ||
		str_has_suffix(s, ".tsx")
}

@(private = "file", require_results)
_path_basename :: proc "contextless" (p: string) -> string {
	for i := len(p) - 1; i >= 0; i -= 1 {
		if p[i] == '/' || p[i] == '\\' {
			return p[i + 1:]
		}
	}
	return p
}
