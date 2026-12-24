#+vet explicit-allocators
package libs

import "core:compress/deflate"
import "core:mem"
import "mimir:arena"

// Virtual directory prefix assigned to source paths decompressed from the embedded Microsoft TS lib bundle.
EMBEDDED_LIB_DIR_PREFIX :: "<mimir:lib>"

// Metadata for a single file inside the embedded TypeScript standard library bundle.
// All `name` slices point directly into static read-only bundle memory (zero allocations).
Embedded_Lib_Entry :: struct {
	index:       int,
	name:        string,
	data_offset: u32,
	comp_len:    u32,
	raw_len:     u32,
	deps_start:  u16,
	deps_len:    u16,
}

@(private = "file")
_BUNDLE_MAGIC :: "MTSLIB\x00\x01"
@(private = "file")
_BUNDLE_HEADER_SIZE :: 20
@(private = "file")
_BUNDLE_ENTRY_SIZE :: 24

@(private = "file", rodata)
_EMBEDDED_LIBS_BUNDLE := #load("embedded_libs_bundle.bin")

// Return the number of official TypeScript `lib.*.d.ts` files embedded in the binary.
@(require_results)
embedded_lib_count :: proc "contextless" () -> int {
	count, _, _, ok := _bundle_header()
	if !ok {
		return 0
	}
	return int(count)
}

// Return metadata for the `index`-th entry in the sorted embedded library table.
@(require_results)
embedded_lib_entry :: proc "contextless" (index: int) -> (Embedded_Lib_Entry, bool) {
	count, _, _, ok := _bundle_header()
	if !ok || index < 0 || index >= int(count) {
		return {}, false
	}
	return _read_entry(index)
}

// Look up an embedded library by filename (e.g. "lib.dom.d.ts"), virtual path
// (e.g. "<mimir:lib>/lib.dom.d.ts"), or canonical lib name (e.g. "ES2022", "dom", "esnext.float16").
// Pure read-only O(log N) binary search with zero allocations; 100% thread-safe.
@(require_results)
embedded_lib_lookup :: proc "contextless" (name: string) -> (Embedded_Lib_Entry, bool) {
	if len(name) == 0 {
		return {}, false
	}
	base := _basename_of_lib_path(name)
	if len(base) == 0 {
		return {}, false
	}

	if entry, found := _binary_search_entry(base); found {
		return entry, true
	}

	if canon, known := canonical_lib_filename(base); known && canon != base {
		return _binary_search_entry(canon)
	}
	return {}, false
}

// Return the pre-indexed direct `/// <reference lib="..." />` filenames for `entry`
// without decompressing the file payload. Allocated as a single slice in `a` pointing
// to zero-copy rodata filename slices.
@(require_results)
embedded_lib_dep_names :: proc(entry: Embedded_Lib_Entry, a: ^arena.Arena) -> []string {
	if a == nil || entry.deps_len == 0 {
		return nil
	}
	entry_count, deps_offset, deps_count, ok := _bundle_header()
	if !ok {
		return nil
	}
	start := u32(entry.deps_start)
	count := u32(entry.deps_len)
	if start + count > deps_count {
		return nil
	}
	table_end := uint(deps_offset) + uint(start + count) * 2
	if table_end > uint(len(_EMBEDDED_LIBS_BUNDLE)) {
		return nil
	}

	out, err := arena.alloc_slice(a, string, int(count))
	if err != nil {
		return nil
	}
	w := 0
	for i in 0 ..< int(count) {
		pos := int(deps_offset) + (int(start) + i) * 2
		dep_idx := int(_read_u16le(_EMBEDDED_LIBS_BUNDLE[:], pos))
		if dep_idx < 0 || dep_idx >= int(entry_count) {
			continue
		}
		if dep_entry, dep_ok := _read_entry(dep_idx); dep_ok {
			out[w] = dep_entry.name
			w += 1
		}
	}
	return out[:w]
}

// Decompress `entry` from the static read-only bundle into a single exact-sized allocation on `alloc`.
// 100% thread-safe: touches no shared mutable state and uses only `alloc`.
@(require_results)
embedded_lib_decompress_entry :: proc(
	entry: Embedded_Lib_Entry,
	alloc: mem.Allocator,
) -> (
	string,
	bool,
) {
	if entry.raw_len == 0 {
		return "", true
	}
	bundle := _EMBEDDED_LIBS_BUNDLE[:]
	start := uint(entry.data_offset)
	end := start + uint(entry.comp_len)
	if end > uint(len(bundle)) || start > end {
		return "", false
	}

	raw_len := int(entry.raw_len)
	buf, make_err := make([dynamic]u8, 0, raw_len, alloc)
	if make_err != .None {
		return "", false
	}

	comp_slice := bundle[start:end]
	dec_err := deflate.decompress_raw(
		&buf,
		comp_slice,
		expected_output_size = raw_len,
		allocator = alloc,
	)
	if dec_err != nil || len(buf) != raw_len {
		delete(buf)
		return "", false
	}

	return string(buf[:]), true
}

// Thread-safe `Lib_Reader` callback backed by the embedded Microsoft TypeScript `lib.*.d.ts` bundle.
// Decompresses only the exact requested file into `alloc`.
@(require_results)
embedded_lib_reader :: proc(
	path: string,
	alloc: mem.Allocator,
	user_data: rawptr,
) -> (
	string,
	bool,
) {
	_ = user_data
	entry, ok := embedded_lib_lookup(path)
	if !ok {
		return "", false
	}
	return embedded_lib_decompress_entry(entry, alloc)
}

// --- Internal Binary Format Readers ---

@(private = "file", require_results)
_bundle_header :: proc "contextless" () -> (entry_count: u32, deps_offset: u32, deps_count: u32, ok: bool) {
	b := _EMBEDDED_LIBS_BUNDLE[:]
	if len(b) < _BUNDLE_HEADER_SIZE {
		return 0, 0, 0, false
	}
	if string(b[:8]) != _BUNDLE_MAGIC {
		return 0, 0, 0, false
	}
	entry_count = _read_u32le(b, 8)
	deps_offset = _read_u32le(b, 12)
	deps_count = _read_u32le(b, 16)
	entries_end := uint(_BUNDLE_HEADER_SIZE) + uint(entry_count) * _BUNDLE_ENTRY_SIZE
	if entries_end > uint(len(b)) || uint(deps_offset) < entries_end || uint(deps_offset) + uint(deps_count) * 2 > uint(len(b)) {
		return 0, 0, 0, false
	}
	return entry_count, deps_offset, deps_count, true
}

@(private = "file", require_results)
_read_entry :: proc "contextless" (index: int) -> (Embedded_Lib_Entry, bool) {
	b := _EMBEDDED_LIBS_BUNDLE[:]
	off := _BUNDLE_HEADER_SIZE + index * _BUNDLE_ENTRY_SIZE
	if off < _BUNDLE_HEADER_SIZE || off + _BUNDLE_ENTRY_SIZE > len(b) {
		return {}, false
	}

	name_off := _read_u32le(b, off + 0)
	name_len := _read_u32le(b, off + 4)
	data_off := _read_u32le(b, off + 8)
	comp_len := _read_u32le(b, off + 12)
	raw_len := _read_u32le(b, off + 16)
	deps_start := _read_u16le(b, off + 20)
	deps_len := _read_u16le(b, off + 22)

	if uint(name_off) + uint(name_len) > uint(len(b)) || uint(data_off) + uint(comp_len) > uint(len(b)) {
		return {}, false
	}

	return Embedded_Lib_Entry{
		index       = index,
		name        = string(b[name_off:name_off + name_len]),
		data_offset = data_off,
		comp_len    = comp_len,
		raw_len     = raw_len,
		deps_start  = deps_start,
		deps_len    = deps_len,
	}, true
}

@(private = "file", require_results)
_binary_search_entry :: proc "contextless" (filename: string) -> (Embedded_Lib_Entry, bool) {
	count, _, _, ok := _bundle_header()
	if !ok || count == 0 {
		return {}, false
	}
	lo := 0
	hi := int(count) - 1
	for lo <= hi {
		mid := lo + (hi - lo) / 2
		entry, entry_ok := _read_entry(mid)
		if !entry_ok {
			return {}, false
		}
		if entry.name == filename {
			return entry, true
		}
		if entry.name < filename {
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	return {}, false
}

@(private = "file", require_results)
_basename_of_lib_path :: proc "contextless" (p: string) -> string {
	for i := len(p) - 1; i >= 0; i -= 1 {
		if p[i] == '/' || p[i] == '\\' {
			return p[i + 1:]
		}
	}
	return p
}

@(private = "file", require_results)
_read_u16le :: #force_inline proc "contextless" (b: []u8, off: int) -> u16 {
	return u16(b[off]) | (u16(b[off + 1]) << 8)
}

@(private = "file", require_results)
_read_u32le :: #force_inline proc "contextless" (b: []u8, off: int) -> u32 {
	return u32(b[off]) | (u32(b[off + 1]) << 8) | (u32(b[off + 2]) << 16) | (u32(b[off + 3]) << 24)
}
