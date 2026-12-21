#+vet explicit-allocators
package lint_js

// Sorted read-only table of standard ECMAScript 2025, Browser/DOM, WebWorker, Node.js,
// Bun, Deno, Astro, Svelte 5 runes, and Jest/Vitest globals for zero-FP `no-undef`.
// INVARIANT: Strictly sorted in ascending lexicographical byte order (verified in tests).
@(rodata)
BUILTIN_GLOBALS := [?]string{
	"$bindable",
	"$derived",
	"$effect",
	"$host",
	"$inspect",
	"$props",
	"$state",
	"AbortController",
	"AbortSignal",
	"AggregateError",
	"Animation",
	"Array",
	"ArrayBuffer",
	"Astro",
	"AsyncDisposableStack",
	"Atomics",
	"Audio",
	"BigInt",
	"BigInt64Array",
	"BigUint64Array",
	"Blob",
	"Boolean",
	"BroadcastChannel",
	"Buffer",
	"Bun",
	"ByteLengthQueuingStrategy",
	"CSS",
	"Cache",
	"CacheStorage",
	"CanvasRenderingContext2D",
	"CharacterData",
	"CloseEvent",
	"Comment",
	"CompressionStream",
	"CountQueuingStrategy",
	"Crypto",
	"CryptoKey",
	"CustomElementRegistry",
	"CustomEvent",
	"DOMException",
	"DOMMatrix",
	"DOMParser",
	"DOMPoint",
	"DOMRect",
	"DataTransfer",
	"DataView",
	"Date",
	"DecompressionStream",
	"Deno",
	"DisposableStack",
	"Document",
	"DocumentFragment",
	"DragEvent",
	"Element",
	"Error",
	"ErrorEvent",
	"EvalError",
	"Event",
	"EventSource",
	"EventTarget",
	"File",
	"FileList",
	"FileReader",
	"FinalizationRegistry",
	"Float16Array",
	"Float32Array",
	"Float64Array",
	"FocusEvent",
	"FormData",
	"Function",
	"HTMLAnchorElement",
	"HTMLAudioElement",
	"HTMLButtonElement",
	"HTMLCanvasElement",
	"HTMLDialogElement",
	"HTMLDivElement",
	"HTMLElement",
	"HTMLFormElement",
	"HTMLIFrameElement",
	"HTMLImageElement",
	"HTMLInputElement",
	"HTMLLabelElement",
	"HTMLLinkElement",
	"HTMLMediaElement",
	"HTMLOptionElement",
	"HTMLScriptElement",
	"HTMLSelectElement",
	"HTMLSpanElement",
	"HTMLStyleElement",
	"HTMLTableElement",
	"HTMLTemplateElement",
	"HTMLTextAreaElement",
	"HTMLVideoElement",
	"HashChangeEvent",
	"Headers",
	"History",
	"Image",
	"ImageBitmap",
	"ImageData",
	"Infinity",
	"InputEvent",
	"Int16Array",
	"Int32Array",
	"Int8Array",
	"IntersectionObserver",
	"Intl",
	"Iterator",
	"JSON",
	"KeyboardEvent",
	"Location",
	"Map",
	"Math",
	"MediaQueryList",
	"MessageChannel",
	"MessageEvent",
	"MessagePort",
	"MouseEvent",
	"MutationObserver",
	"NaN",
	"Navigator",
	"Node",
	"NodeList",
	"Notification",
	"Number",
	"Object",
	"OffscreenCanvas",
	"Path2D",
	"Performance",
	"PerformanceObserver",
	"PointerEvent",
	"PopStateEvent",
	"ProgressEvent",
	"Promise",
	"PromiseRejectionEvent",
	"Proxy",
	"Range",
	"RangeError",
	"ReadableByteStreamController",
	"ReadableStream",
	"ReadableStreamBYOBReader",
	"ReadableStreamDefaultReader",
	"ReferenceError",
	"Reflect",
	"RegExp",
	"Request",
	"ResizeObserver",
	"Response",
	"SVGElement",
	"Screen",
	"Selection",
	"ServiceWorker",
	"Set",
	"ShadowRoot",
	"SharedArrayBuffer",
	"SharedWorker",
	"Storage",
	"StorageEvent",
	"String",
	"SubtleCrypto",
	"SuppressedError",
	"Symbol",
	"SyntaxError",
	"Text",
	"TextDecoder",
	"TextDecoderStream",
	"TextEncoder",
	"TextEncoderStream",
	"TouchEvent",
	"TransformStream",
	"TypeError",
	"URIError",
	"URL",
	"URLPattern",
	"URLSearchParams",
	"Uint16Array",
	"Uint32Array",
	"Uint8Array",
	"Uint8ClampedArray",
	"WeakMap",
	"WeakRef",
	"WeakSet",
	"WebAssembly",
	"WebSocket",
	"WheelEvent",
	"Window",
	"Worker",
	"WritableStream",
	"WritableStreamDefaultWriter",
	"XMLHttpRequest",
	"XMLSerializer",
	"__dirname",
	"__filename",
	"addEventListener",
	"afterAll",
	"afterEach",
	"alert",
	"arguments",
	"atob",
	"beforeAll",
	"beforeEach",
	"btoa",
	"caches",
	"cancelAnimationFrame",
	"cancelIdleCallback",
	"clearImmediate",
	"clearInterval",
	"clearTimeout",
	"close",
	"confirm",
	"console",
	"crypto",
	"customElements",
	"decodeURI",
	"decodeURIComponent",
	"describe",
	"devicePixelRatio",
	"dispatchEvent",
	"document",
	"encodeURI",
	"encodeURIComponent",
	"escape",
	"eval",
	"expect",
	"exports",
	"fetch",
	"frames",
	"getComputedStyle",
	"global",
	"globalThis",
	"history",
	"import",
	"importScripts",
	"innerHeight",
	"innerWidth",
	"isFinite",
	"isNaN",
	"it",
	"jest",
	"localStorage",
	"location",
	"matchMedia",
	"module",
	"navigator",
	"open",
	"origin",
	"outerHeight",
	"outerWidth",
	"parent",
	"parseFloat",
	"parseInt",
	"performance",
	"postMessage",
	"print",
	"process",
	"prompt",
	"queueMicrotask",
	"removeEventListener",
	"reportError",
	"requestAnimationFrame",
	"requestIdleCallback",
	"require",
	"screen",
	"scroll",
	"scrollBy",
	"scrollTo",
	"self",
	"sessionStorage",
	"setImmediate",
	"setInterval",
	"setTimeout",
	"structuredClone",
	"test",
	"top",
	"undefined",
	"unescape",
	"vi",
	"window",
}

// Sorted read-only table of synchronous Node.js FS / crypto methods flagged inside async functions.
// INVARIANT: Strictly sorted in ascending lexicographical byte order (verified in tests).
@(rodata)
SYNC_FS_METHODS := [?]string{
	"accessSync",
	"appendFileSync",
	"chmodSync",
	"chownSync",
	"closeSync",
	"copyFileSync",
	"existsSync",
	"fsyncSync",
	"lstatSync",
	"mkdirSync",
	"openSync",
	"pbkdf2Sync",
	"readFileSync",
	"readdirSync",
	"realpathSync",
	"renameSync",
	"rmSync",
	"scryptSync",
	"statSync",
	"unlinkSync",
	"writeFileSync",
}

// Sorted read-only table of bare Node.js core module specifiers that should use the `node:` protocol.
// Intentionally excludes `test`, `sqlite` (node:-only built-ins where bare names may be npm/local packages)
// and `punycode` (widely used npm userland package).
// INVARIANT: Strictly sorted in ascending lexicographical byte order (verified in tests).
@(rodata)
NODE_BUILTIN_MODULES := [?]string{
	"assert",
	"assert/strict",
	"async_hooks",
	"buffer",
	"child_process",
	"cluster",
	"console",
	"crypto",
	"dgram",
	"diagnostics_channel",
	"dns",
	"dns/promises",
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
	"querystring",
	"readline",
	"readline/promises",
	"repl",
	"stream",
	"stream/consumers",
	"stream/promises",
	"stream/web",
	"string_decoder",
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

@(private = "file")
_Global_Range :: struct {
	start: u16,
	end:   u16,
}

@(private = "file", rodata)
_BUILTIN_GLOBAL_INDEX := [128]_Global_Range{
	'$' = {0, 7},
	'A' = {7, 17},
	'B' = {17, 26},
	'C' = {26, 39},
	'D' = {39, 53},
	'E' = {53, 60},
	'F' = {60, 70},
	'H' = {70, 96},
	'I' = {96, 107},
	'J' = {107, 108},
	'K' = {108, 109},
	'L' = {109, 110},
	'M' = {110, 118},
	'N' = {118, 124},
	'O' = {124, 126},
	'P' = {126, 135},
	'R' = {135, 147},
	'S' = {147, 162},
	'T' = {162, 170},
	'U' = {170, 178},
	'W' = {178, 188},
	'X' = {188, 190},
	'_' = {190, 192},
	'a' = {192, 198},
	'b' = {198, 201},
	'c' = {201, 212},
	'd' = {212, 218},
	'e' = {218, 224},
	'f' = {224, 226},
	'g' = {226, 229},
	'h' = {229, 230},
	'i' = {230, 237},
	'j' = {237, 238},
	'l' = {238, 240},
	'm' = {240, 242},
	'n' = {242, 243},
	'o' = {243, 247},
	'p' = {247, 255},
	'q' = {255, 256},
	'r' = {256, 261},
	's' = {261, 271},
	't' = {271, 273},
	'u' = {273, 275},
	'v' = {275, 276},
	'w' = {276, 277},
}

// Return true iff name is a standard ES2025 / Web / Node / Bun / Deno / Framework / Test global.
@(require_results)
is_builtin_global :: proc "contextless" (name: string) -> bool {
	if len(name) == 0 {
		return false
	}
	#no_bounds_check c0 := name[0]
	if c0 >= 128 {
		return false
	}
	#no_bounds_check r := _BUILTIN_GLOBAL_INDEX[c0]
	return _binary_search_sorted_range(BUILTIN_GLOBALS[:], int(r.start), int(r.end), name)
}

// Return true iff name is a synchronous Node.js FS or crypto method flagged by `perf/no-sync-fs-in-async`.
@(require_results)
is_sync_fs_method :: proc "contextless" (name: string) -> bool {
	if len(name) < 6 || name[len(name) - 4:] != "Sync" {
		return false
	}
	return _binary_search_sorted_range(SYNC_FS_METHODS[:], 0, len(SYNC_FS_METHODS), name)
}

// Return true iff name is a restricted ECMAScript global name (`no-shadow-restricted-names`).
@(require_results)
is_restricted_name :: proc "contextless" (name: string) -> bool {
	switch name {
	case "undefined", "NaN", "Infinity", "eval", "arguments":
		return true
	}
	return false
}

// Return true iff s is one of the 8 valid ECMAScript `typeof` result strings.
@(require_results)
is_valid_typeof_str :: proc "contextless" (s: string) -> bool {
	switch s {
	case "undefined", "object", "boolean", "number", "string", "function", "symbol", "bigint":
		return true
	}
	return false
}

// Return true iff name is one of the 8 built-in ECMAScript Error constructors (`throw-new-error`).
@(require_results)
is_builtin_error_ctor :: proc "contextless" (name: string) -> bool {
	switch name {
	case "Error",
	     "TypeError",
	     "RangeError",
	     "SyntaxError",
	     "ReferenceError",
	     "URIError",
	     "EvalError",
	     "AggregateError":
		return true
	}
	return false
}

// Return true iff spec is a bare Node.js core module specifier without `node:` prefix (`prefer-node-protocol`).
@(require_results)
is_bare_node_builtin :: proc "contextless" (spec: string) -> bool {
	if len(spec) < 2 || len(spec) > 19 {
		return false
	}
	#no_bounds_check c0 := spec[0]
	if c0 < 'a' || c0 > 'z' {
		return false
	}
	return _binary_search_sorted_range(NODE_BUILTIN_MODULES[:], 0, len(NODE_BUILTIN_MODULES), spec)
}

@(private = "file", require_results)
_binary_search_sorted_range :: proc "contextless" (table: []string, lo_init, hi_init: int, target: string) -> bool {
	lo := lo_init
	hi := hi_init
	if lo >= hi {
		return false
	}
	for lo < hi {
		mid := int(uint(lo + hi) >> 1)
		#no_bounds_check if table[mid] < target {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo < hi_init {
		#no_bounds_check return table[lo] == target
	}
	return false
}
