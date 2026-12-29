#+vet explicit-allocators
package lint_unused

import "mimir:arena"

// Sorted table of Node.js built-in module names (checked via binary search in O(log N)).
@(private = "file", rodata)
NODE_BUILTINS := [?]string{
	"_http_agent",
	"_http_client",
	"_http_common",
	"_http_incoming",
	"_http_outgoing",
	"_http_server",
	"_stream_duplex",
	"_stream_passthrough",
	"_stream_readable",
	"_stream_transform",
	"_stream_wrap",
	"_stream_writable",
	"_tls_common",
	"_tls_wrap",
	"assert",
	"assert/strict",
	"async_hooks",
	"buffer",
	"child_process",
	"cluster",
	"console",
	"constants",
	"crypto",
	"dgram",
	"diagnostics_channel",
	"dns",
	"dns/promises",
	"domain",
	"events",
	"fs",
	"fs/promises",
	"http",
	"http2",
	"https",
	"inspector",
	"inspector/promises",
	"module",
	"net",
	"os",
	"path",
	"path/posix",
	"path/win32",
	"perf_hooks",
	"process",
	"punycode",
	"querystring",
	"readline",
	"readline/promises",
	"repl",
	"sea",
	"sqlite",
	"stream",
	"stream/consumers",
	"stream/promises",
	"stream/web",
	"string_decoder",
	"sys",
	"test",
	"test/reporters",
	"timers",
	"timers/promises",
	"tls",
	"trace_events",
	"tty",
	"url",
	"util",
	"util/types",
	"v8",
	"vm",
	"wasi",
	"worker_threads",
	"zlib",
}

// Sorted table of POSIX/shell/OS/runtime executables that should never be flagged as unlisted binaries.
@(private = "file", rodata)
POSIX_SHELL_BUILTINS := [?]string{
	".",
	":",
	"[",
	"[[",
	"awk",
	"basename",
	"bash",
	"bun",
	"bunx",
	"cargo",
	"cat",
	"cd",
	"chmod",
	"chown",
	"clear",
	"cmd",
	"command",
	"corepack",
	"cp",
	"curl",
	"cut",
	"date",
	"deno",
	"diff",
	"dirname",
	"docker",
	"echo",
	"env",
	"eval",
	"exec",
	"exit",
	"export",
	"expr",
	"false",
	"find",
	"git",
	"grep",
	"head",
	"kill",
	"ln",
	"ls",
	"make",
	"mkdir",
	"mv",
	"nice",
	"node",
	"nohup",
	"npm",
	"npx",
	"open",
	"pnpm",
	"pnpx",
	"printf",
	"pwd",
	"python",
	"python3",
	"read",
	"realpath",
	"rm",
	"rmdir",
	"rustc",
	"rustup",
	"sed",
	"set",
	"sh",
	"shift",
	"sleep",
	"sort",
	"source",
	"tail",
	"tar",
	"tee",
	"test",
	"time",
	"touch",
	"tr",
	"true",
	"uname",
	"uniq",
	"unset",
	"wait",
	"wc",
	"wget",
	"which",
	"xargs",
	"yarn",
	"zsh",
}

@(private = "package")
Bin_Pkg_Pair :: struct {
	bin: string,
	pkg: string,
}

// Well-known CLI binary -> npm package mappings (sorted by `bin`, may have multiple rows per `bin`).
@(private = "package", rodata)
KNOWN_BIN_TO_PKG := [?]Bin_Pkg_Pair{
	{"astro", "astro"},
	{"babel", "@babel/cli"},
	{"biome", "@biomejs/biome"},
	{"c8", "c8"},
	{"changeset", "@changesets/cli"},
	{"concurrently", "concurrently"},
	{"cross-env", "cross-env"},
	{"cspell", "cspell"},
	{"cypress", "cypress"},
	{"dotenv", "dotenv-cli"},
	{"drizzle-kit", "drizzle-kit"},
	{"esbuild", "esbuild"},
	{"eslint", "eslint"},
	{"husky", "husky"},
	{"jest", "jest"},
	{"jiti", "jiti"},
	{"knip", "knip"},
	{"lint-staged", "lint-staged"},
	{"madge", "madge"},
	{"mocha", "mocha"},
	{"next", "next"},
	{"nodemon", "nodemon"},
	{"nuxt", "nuxt"},
	{"nuxi", "nuxt"},
	{"nyc", "nyc"},
	{"oxfmt", "oxfmt"},
	{"oxlint", "oxlint"},
	{"parcel", "parcel"},
	{"playwright", "@playwright/test"},
	{"playwright", "playwright"},
	{"postcss", "postcss"},
	{"postcss", "postcss-cli"},
	{"prettier", "prettier"},
	{"prisma", "prisma"},
	{"rimraf", "rimraf"},
	{"rollup", "rollup"},
	{"sass", "sass"},
	{"shx", "shx"},
	{"storybook", "storybook"},
	{"stylelint", "stylelint"},
	{"svelte-check", "svelte-check"},
	{"svelte-kit", "@sveltejs/kit"},
	{"svelte-package", "@sveltejs/package"},
	{"swc", "@swc/cli"},
	{"tailwindcss", "@tailwindcss/cli"},
	{"tailwindcss", "tailwindcss"},
	{"tauri", "@tauri-apps/cli"},
	{"tsc", "typescript"},
	{"ts-node", "ts-node"},
	{"tsserver", "typescript"},
	{"tsup", "tsup"},
	{"tsx", "tsx"},
	{"turbo", "turbo"},
	{"typedoc", "typedoc"},
	{"vite", "vite"},
	{"vite-node", "vite-node"},
	{"vitest", "vitest"},
	{"webpack", "webpack"},
	{"webpack", "webpack-cli"},
	{"wrangler", "wrangler"},
}

// Binary search helper over a sorted slice of ASCII strings.
@(private = "file", require_results)
_sorted_contains :: proc "contextless" (table: []string, key: string) -> bool {
	lo := 0
	hi := len(table)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		cand := table[mid]
		if cand < key {
			lo = mid + 1
		} else if cand > key {
			hi = mid
		} else {
			return true
		}
	}
	return false
}

// Return true iff `s` begins with `prefix`.
@(private = "package", require_results)
str_has_prefix :: #force_inline proc "contextless" (s, prefix: string) -> bool {
	return len(s) >= len(prefix) && s[:len(prefix)] == prefix
}

// Return true iff `s` ends with `suffix`.
@(private = "package", require_results)
str_has_suffix :: #force_inline proc "contextless" (s, suffix: string) -> bool {
	return len(s) >= len(suffix) && s[len(s) - len(suffix):] == suffix
}

// Return true iff `spec` is a Node.js built-in module (`node:*` or bare builtin name).
@(require_results)
is_node_builtin :: proc "contextless" (spec: string) -> bool {
	if len(spec) == 0 {
		return false
	}
	if str_has_prefix(spec, "node:") {
		return true
	}
	table := NODE_BUILTINS
	if _sorted_contains(table[:], spec) {
		return true
	}
	// Match subpaths of Node builtins (e.g., `fs/promises`, `assert/strict`, `stream/web`).
	for i in 0 ..< len(spec) {
		if spec[i] == '/' {
			return _sorted_contains(table[:], spec[:i])
		}
	}
	return false
}

// Return true iff `spec` is a framework virtual module, runtime scheme, or external URL.
// Note: `$lib/` is handled specially by SvelteKit resolution before falling back to virtual.
@(require_results)
is_virtual_or_url_specifier :: proc "contextless" (spec: string) -> bool {
	if len(spec) == 0 {
		return true
	}
	if str_has_prefix(spec, "$app/") ||
	   str_has_prefix(spec, "$env/") ||
	   spec == "$service-worker" ||
	   str_has_prefix(spec, "astro:") ||
	   str_has_prefix(spec, "virtual:") ||
	   str_has_prefix(spec, "bun:") ||
	   str_has_prefix(spec, "cloudflare:") ||
	   str_has_prefix(spec, "deno:") ||
	   str_has_prefix(spec, "jsr:") ||
	   str_has_prefix(spec, "npm:") ||
	   str_has_prefix(spec, "http://") ||
	   str_has_prefix(spec, "https://") ||
	   str_has_prefix(spec, "data:") ||
	   str_has_prefix(spec, "file:") ||
	   str_has_prefix(spec, "blob:") ||
	   str_has_prefix(spec, "mailto:") ||
	   str_has_prefix(spec, "tel:") ||
	   str_has_prefix(spec, "//") {
		return true
	}
	// Vite/Rollup virtual module convention (`\0...`).
	if spec[0] == 0 {
		return true
	}
	return false
}

// Return true iff `spec` is a SvelteKit `$lib` or `$lib/...` alias specifier.
@(private = "package", require_results)
is_sveltekit_lib_specifier :: #force_inline proc "contextless" (spec: string) -> bool {
	return spec == "$lib" || str_has_prefix(spec, "$lib/")
}

// Return true iff `spec` is a relative or root-anchored path specifier (`./`, `../`, `.`, `..`, `/`).
@(private = "package", require_results)
is_relative_specifier :: proc "contextless" (spec: string) -> bool {
	if len(spec) == 0 {
		return false
	}
	if spec[0] == '/' {
		return true
	}
	if spec[0] == '.' {
		if len(spec) == 1 || spec[1] == '/' {
			return true
		}
		if spec[1] == '.' && (len(spec) == 2 || spec[2] == '/') {
			return true
		}
	}
	return false
}

// Strip Vite/bundler query (`?raw`, `?inline`, `?url`) and non-leading hash (`#...`) suffixes.
@(private = "package", require_results)
strip_specifier_query :: proc "contextless" (spec: string) -> string {
	if len(spec) == 0 {
		return spec
	}
	start := 1 if spec[0] == '#' else 0
	for i in start ..< len(spec) {
		if spec[i] == '?' || spec[i] == '#' {
			return spec[:i]
		}
	}
	return spec
}

// Extract the bare npm package name from `spec` (`@scope/pkg/sub` -> `@scope/pkg`, `pkg/sub` -> `pkg`).
// Returns `("", false)` for relative paths, `#imports`, URLs, virtuals, or invalid specifiers.
@(require_results)
extract_bare_package_name :: proc "contextless" (spec: string) -> (string, bool) {
	s := strip_specifier_query(spec)
	if len(s) == 0 || s[0] == '.' || s[0] == '/' || s[0] == '#' || s[0] == '$' || s[0] == '~' {
		return "", false
	}
	// Reject scheme-prefixed specifiers (`node:`, `astro:`, `https:`, etc.).
	for i in 0 ..< len(s) {
		c := s[i]
		if c == ':' {
			return "", false
		}
		if c == '/' {
			break
		}
	}
	if s[0] == '@' {
		first_slash := -1
		for i in 1 ..< len(s) {
			if s[i] == '/' {
				first_slash = i
				break
			}
		}
		if first_slash <= 1 || first_slash + 1 >= len(s) {
			return "", false
		}
		for i in first_slash + 1 ..< len(s) {
			if s[i] == '/' {
				return s[:i], true
			}
		}
		return s, true
	}
	for i in 0 ..< len(s) {
		if s[i] == '/' {
			return s[:i], true
		}
	}
	return s, true
}

// Return true iff `bin` is a POSIX/shell/OS/runtime executable.
@(require_results)
is_posix_builtin :: proc "contextless" (bin: string) -> bool {
	if len(bin) == 0 {
		return true
	}
	table := POSIX_SHELL_BUILTINS
	return _sorted_contains(table[:], bin)
}

// Map a `@types/<pkg>` package name to its paired runtime package name into `a`.
// Examples: `@types/lodash` -> `lodash`, `@types/babel__core` -> `@babel/core`.
@(private = "package", require_results)
types_package_base :: proc(a: ^arena.Arena, pkg_name: string) -> (string, bool) {
	prefix :: "@types/"
	if !str_has_prefix(pkg_name, prefix) || len(pkg_name) <= len(prefix) {
		return "", false
	}
	rest := pkg_name[len(prefix):]
	// DefinitelyTyped scoped package mangling: `scope__name` -> `@scope/name`.
	for i in 0 ..< len(rest) - 1 {
		if rest[i] == '_' && rest[i + 1] == '_' && i > 0 && i + 2 < len(rest) {
			if a == nil {
				return "", false
			}
			s, err := arena.alloc_concat(a, "@", rest[:i], "/", rest[i + 2:])
			if err != nil {
				return "", false
			}
			return s, true
		}
	}
	return rest, true
}
