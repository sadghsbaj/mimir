#+vet explicit-allocators
package lint_plugin

// Current C-ABI contract version shared between host and native Odin plugins.
MIMIR_PLUGIN_ABI_VERSION :: u32(1)

// Host-enforced safety ceilings against buggy or malicious plugins.
MAX_PLUGIN_EDITS_PER_DIAG :: u32(64)
MAX_PLUGIN_RULE_NAME_LEN  :: u32(128)
MAX_PLUGIN_MESSAGE_LEN    :: u32(4096)
MAX_PLUGIN_FIX_DESC_LEN   :: u32(512)
MAX_PLUGIN_EDIT_REPL_LEN  :: u32(65536)
MAX_PLUGIN_META_STR_LEN   :: u32(128)

// Dialect IDs (u8) passed in Mimir_Plugin_File_View.dialect.
MIMIR_DIALECT_JS       :: u8(1)
MIMIR_DIALECT_TS       :: u8(2)
MIMIR_DIALECT_JSX      :: u8(3)
MIMIR_DIALECT_TSX      :: u8(4)
MIMIR_DIALECT_HTML     :: u8(5)
MIMIR_DIALECT_CSS      :: u8(6)
MIMIR_DIALECT_SVELTE   :: u8(7)
MIMIR_DIALECT_ASTRO    :: u8(8)
MIMIR_DIALECT_JSON     :: u8(9)
MIMIR_DIALECT_TOML     :: u8(10)
MIMIR_DIALECT_YAML     :: u8(11)
MIMIR_DIALECT_XML      :: u8(12)
MIMIR_DIALECT_MARKDOWN :: u8(13)

// Dialect bitmask flags (u32) returned in Mimir_Plugin_Info.dialect_mask.
MIMIR_DIALECT_MASK_JS       :: u32(1 << 0)
MIMIR_DIALECT_MASK_TS       :: u32(1 << 1)
MIMIR_DIALECT_MASK_JSX      :: u32(1 << 2)
MIMIR_DIALECT_MASK_TSX      :: u32(1 << 3)
MIMIR_DIALECT_MASK_HTML     :: u32(1 << 4)
MIMIR_DIALECT_MASK_CSS      :: u32(1 << 5)
MIMIR_DIALECT_MASK_SVELTE   :: u32(1 << 6)
MIMIR_DIALECT_MASK_ASTRO    :: u32(1 << 7)
MIMIR_DIALECT_MASK_JSON     :: u32(1 << 8)
MIMIR_DIALECT_MASK_TOML     :: u32(1 << 9)
MIMIR_DIALECT_MASK_YAML     :: u32(1 << 10)
MIMIR_DIALECT_MASK_XML      :: u32(1 << 11)
MIMIR_DIALECT_MASK_MARKDOWN :: u32(1 << 12)
MIMIR_DIALECT_MASK_ALL      :: u32(0xFFFF_FFFF)

// Diagnostic severities (u8) passed in Mimir_Plugin_Diag.severity.
MIMIR_SEV_WARNING :: u8(1)
MIMIR_SEV_ERROR   :: u8(2)

// Autofix kinds (u8) passed in Mimir_Plugin_Diag.fix_kind.
MIMIR_FIX_NONE       :: u8(0)
MIMIR_FIX_SAFE       :: u8(1)
MIMIR_FIX_SUGGESTION :: u8(2)

// C-ABI UTF-8 string slice (non-owning pointer + byte length).
Mimir_Str :: struct {
	ptr:  [^]u8,
	len:  u32,
	_pad: u32,
}

// C-ABI byte span [start, end) relative to the file source buffer.
Mimir_Span :: struct {
	start: u32,
	end:   u32,
}

// C-ABI lexical token descriptor exposed in Mimir_Plugin_File_View.
Mimir_Plugin_Token :: struct {
	kind:  u16,
	_pad:  u16,
	start: u32,
	end:   u32,
}

// C-ABI single text replacement edit attached to a plugin diagnostic.
Mimir_Plugin_Fix_Edit :: struct {
	start:       u32,
	end:         u32,
	replacement: Mimir_Str,
}

// C-ABI diagnostic record emitted by a plugin via Mimir_Plugin_Emit_Fn.
Mimir_Plugin_Diag :: struct {
	code:       u16,
	severity:   u8,
	fix_kind:   u8,
	_pad0:      u32,
	span:       Mimir_Span,
	rule_name:  Mimir_Str,
	message:    Mimir_Str,
	fix_desc:   Mimir_Str,
	edits:      [^]Mimir_Plugin_Fix_Edit,
	edit_count: u32,
	_pad1:      u32,
}

// C-ABI read-only file snapshot passed to mimir_plugin_lint.
Mimir_Plugin_File_View :: struct {
	path:        Mimir_Str,
	src:         Mimir_Str,
	dialect:     u8,
	_pad0:       [3]u8,
	line_count:  u32,
	tokens:      [^]Mimir_Plugin_Token,
	token_count: u32,
	_pad1:       u32,
}

// C-ABI plugin metadata returned by mimir_plugin_info.
Mimir_Plugin_Info :: struct {
	abi_version:  u32,
	dialect_mask: u32,
	name:         Mimir_Str,
	version:      Mimir_Str,
}

// C-ABI callback invoked by plugins to emit diagnostics into the host bag.
Mimir_Plugin_Emit_Fn :: #type proc "c" (host_ctx: rawptr, diag: ^Mimir_Plugin_Diag)

// C-ABI symbol `mimir_plugin_info` exported by every native plugin.
Mimir_Plugin_Info_Fn :: #type proc "c" () -> Mimir_Plugin_Info

// C-ABI symbol `mimir_plugin_lint` exported by every native plugin.
Mimir_Plugin_Lint_Fn :: #type proc "c" (
	file: ^Mimir_Plugin_File_View,
	emit: Mimir_Plugin_Emit_Fn,
	host_ctx: rawptr,
)

// Pin exact 64-bit C-ABI struct sizes and alignments at compile time.
#assert(size_of(rawptr) == 8)
#assert(size_of(Mimir_Str) == 16 && align_of(Mimir_Str) == 8)
#assert(size_of(Mimir_Span) == 8 && align_of(Mimir_Span) == 4)
#assert(size_of(Mimir_Plugin_Token) == 12 && align_of(Mimir_Plugin_Token) == 4)
#assert(size_of(Mimir_Plugin_Fix_Edit) == 24 && align_of(Mimir_Plugin_Fix_Edit) == 8)
#assert(size_of(Mimir_Plugin_Diag) == 80 && align_of(Mimir_Plugin_Diag) == 8)
#assert(size_of(Mimir_Plugin_File_View) == 56 && align_of(Mimir_Plugin_File_View) == 8)
#assert(size_of(Mimir_Plugin_Info) == 40 && align_of(Mimir_Plugin_Info) == 8)

// Convert an Odin string into a non-owning C-ABI Mimir_Str view.
@(require_results)
to_mimir_str :: #force_inline proc "contextless" (s: string) -> Mimir_Str {
	if len(s) == 0 {
		return {}
	}
	clamped_len := u32(min(uint(len(s)), uint(max(u32))))
	return Mimir_Str{
		ptr = raw_data(s),
		len = clamped_len,
	}
}

// Convert a C-ABI Mimir_Str view back into a non-owning Odin string slice.
@(require_results)
from_mimir_str :: #force_inline proc "contextless" (ms: Mimir_Str) -> string {
	if ms.ptr == nil || ms.len == 0 {
		return ""
	}
	return string(ms.ptr[:ms.len])
}

// Convert a MIMIR_DIALECT_* ID into its corresponding MIMIR_DIALECT_MASK_* bit (0 if unknown).
@(require_results)
dialect_to_mask :: #force_inline proc "contextless" (d: u8) -> u32 {
	if d < MIMIR_DIALECT_JS || d > MIMIR_DIALECT_MARKDOWN {
		return 0
	}
	return u32(1) << (d - 1)
}
