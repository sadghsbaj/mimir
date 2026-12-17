#+vet explicit-allocators
package source

import "core:hash/xxhash"
import "core:mem"
import "core:os"
import "core:strings"
import "mimir:span"

// Source size limit errors.
Source_Limit_Error :: enum u8 {
	None           = 0,
	File_Too_Large = 1,
}

// Unified source file loading / validation error.
Source_Error :: union #shared_nil {
	os.Error,
	mem.Allocator_Error,
	Source_Limit_Error,
}

#assert(size_of(Source_Error) == 12 && align_of(Source_Error) == 4)

// Immutable source text buffer (owned or borrowed) with lazy line index and XXH3_64 content hash.
Source_File :: struct {
	text:             string,
	path:             string,
	line_index:       Line_Index,
	content_hash_val: u64,
	allocator:        mem.Allocator,
	desc:             Source_Descriptor,
	id:               span.Source_Id,
	version:          u32,
	has_bom:          bool,
	has_content_hash: bool,
	owns_text:        bool,
	owns_path:        bool,
}

// Create a zero-allocation borrowed Source_File view over text.
// Preserves raw UTF-8 bytes (including BOM if present) so byte offsets match disk/LSP 1:1.
@(require_results)
from_string :: proc "contextless" (
	id: span.Source_Id,
	path, text: string,
	desc: Source_Descriptor,
) -> (Source_File, Source_Error) {
	if uint(len(text)) > uint(span.MAX_SOURCE_LEN) {
		return {}, Source_Limit_Error.File_Too_Large
	}
	return Source_File{
		text    = text,
		path    = path,
		desc    = desc,
		id      = id,
		has_bom = detect_utf8_bom(text),
	}, nil
}

// Read a source file from disk into allocator, cloning path and inferring Source_Descriptor unless overridden.
@(require_results)
load_file :: proc(
	id: span.Source_Id,
	path: string,
	allocator: mem.Allocator,
	desc_override: Maybe(Source_Descriptor) = nil,
) -> (Source_File, Source_Error) {
	raw_bytes, read_err := os.read_entire_file(path, allocator)
	if read_err != nil {
		return {}, read_err
	}

	if uint(len(raw_bytes)) > uint(span.MAX_SOURCE_LEN) {
		delete(raw_bytes, allocator)
		return {}, Source_Limit_Error.File_Too_Large
	}

	cloned_path, clone_err := strings.clone(path, allocator)
	if clone_err != .None {
		delete(raw_bytes, allocator)
		return {}, clone_err
	}

	desc: Source_Descriptor
	if override, has_override := desc_override.?; has_override {
		desc = override
	} else if detected, detected_ok := descriptor_from_path(path); detected_ok {
		desc = detected
	}

	text := string(raw_bytes)
	return Source_File{
		text      = text,
		path      = cloned_path,
		allocator = allocator,
		desc      = desc,
		id        = id,
		has_bom   = detect_utf8_bom(text),
		owns_text = true,
		owns_path = true,
	}, nil
}

// Destroy line_index and release owned text/path buffers, zeroing sf.
destroy :: proc(sf: ^Source_File) {
	if sf == nil {
		return
	}
	line_index_destroy(&sf.line_index)
	if sf.owns_text && sf.allocator.procedure != nil {
		delete(sf.text, sf.allocator)
	}
	if sf.owns_path && sf.allocator.procedure != nil {
		delete(sf.path, sf.allocator)
	}
	sf^ = {}
}

// Compute and cache the XXH3_64 digest of sf.text on first call.
@(require_results)
content_hash :: proc(sf: ^Source_File) -> u64 {
	if sf == nil {
		return 0
	}
	if !sf.has_content_hash {
		sf.content_hash_val = xxhash.XXH3_64(transmute([]u8)sf.text)
		sf.has_content_hash = true
	}
	return sf.content_hash_val
}

// Extract sf.text slice for host-coordinate span s, subtracting sf.desc.base_offset safely.
@(require_results)
slice :: #force_inline proc "contextless" (sf: ^Source_File, s: span.Span) -> (string, bool) {
	if sf == nil {
		return "", false
	}
	local, ok := span.unshift(s, sf.desc.base_offset)
	if !ok {
		return "", false
	}
	return span.slice(local, sf.text)
}

// Lazily build sf.line_index on allocator if not yet built or if mode differs.
@(require_results)
line_index_ensure :: proc(
	sf: ^Source_File,
	allocator: mem.Allocator,
	mode: Line_Break_Mode = .Standard_CRLF,
) -> mem.Allocator_Error {
	if sf.line_index.built && sf.line_index.mode == mode {
		return .None
	}
	return line_index_build(&sf.line_index, sf.text, mode, allocator)
}

// Return 0-based line number for host_offset (uses Line_Index if built, else zero-alloc scan).
@(require_results)
line_of :: proc "contextless" (sf: ^Source_File, host_offset: u32) -> u32 {
	if sf == nil {
		return 0
	}
	local_off := host_to_local_offset(host_offset, sf.desc.base_offset)
	if sf.line_index.built {
		return line_index_line_of(&sf.line_index, local_off)
	}
	return scan_line_of(sf.text, local_off)
}

// Convert host_offset to 0-based Line_Col (uses Line_Index if built, else zero-alloc scan).
@(require_results)
offset_to_line_col :: proc "contextless" (sf: ^Source_File, host_offset: u32) -> Line_Col {
	if sf == nil {
		return {}
	}
	local_off := host_to_local_offset(host_offset, sf.desc.base_offset)
	if sf.line_index.built {
		return line_index_offset_to_line_col(&sf.line_index, sf.text, local_off)
	}
	return scan_offset_to_line_col(sf.text, local_off)
}

// Convert 0-based (line, col) to host byte offset (uses Line_Index if built, else zero-alloc scan).
@(require_results)
line_col_to_offset :: proc "contextless" (
	sf: ^Source_File,
	line, col: u32,
	enc: Position_Encoding = .Utf16,
) -> (u32, bool) {
	if sf == nil {
		return 0, false
	}
	local_off: u32
	ok: bool
	if sf.line_index.built {
		local_off, ok = line_index_line_col_to_offset(&sf.line_index, sf.text, line, col, enc)
	} else {
		local_off, ok = scan_line_col_to_offset(sf.text, line, col, enc)
	}
	if !ok {
		return 0, false
	}
	host_off := u64(sf.desc.base_offset) + u64(local_off)
	if host_off > u64(max(u32)) {
		return 0, false
	}
	return u32(host_off), true
}

// Return true iff [start, end) (host offsets) contains at least two line terminators
// (\r\n, \n, \r, U+2028, or U+2029), indicating a blank line between two tokens/nodes.
@(require_results)
has_blank_line_between :: proc "contextless" (sf: ^Source_File, start, end: u32) -> bool {
	if sf == nil || end <= start {
		return false
	}
	if start < sf.desc.base_offset || end < sf.desc.base_offset {
		return false
	}

	local_start := start - sf.desc.base_offset
	local_end := end - sf.desc.base_offset
	text_len := u32(len(sf.text))
	if local_start >= text_len {
		return false
	}
	if local_end > text_len {
		local_end = text_len
	}
	if local_end <= local_start {
		return false
	}

	bytes := transmute([]u8)sf.text[local_start:local_end]
	n := len(bytes)
	breaks: u32 = 0
	i := 0
	for i < n {
		b := bytes[i]
		if b == '\n' {
			breaks += 1
			if breaks >= 2 {
				return true
			}
			i += 1
		} else if b == '\r' {
			breaks += 1
			if breaks >= 2 {
				return true
			}
			if i + 1 < n && bytes[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
		} else if b == 0xE2 &&
			i + 2 < n &&
			bytes[i + 1] == 0x80 &&
			(bytes[i + 2] == 0xA8 || bytes[i + 2] == 0xA9) {
			breaks += 1
			if breaks >= 2 {
				return true
			}
			i += 3
		} else {
			i += 1
		}
	}
	return false
}

// --- Internal zero-alloc scan fallbacks ---

@(private = "file")
detect_utf8_bom :: #force_inline proc "contextless" (text: string) -> bool {
	return len(text) >= 3 && text[0] == 0xEF && text[1] == 0xBB && text[2] == 0xBF
}

@(private = "file")
host_to_local_offset :: #force_inline proc "contextless" (host_offset, base_offset: u32) -> u32 {
	if host_offset < base_offset {
		return 0
	}
	return host_offset - base_offset
}

@(private = "file")
scan_line_of :: proc "contextless" (text: string, offset: u32) -> u32 {
	bytes := transmute([]u8)text
	n := len(bytes)
	limit := int(min(offset, u32(n)))
	line: u32 = 0
	i := 0
	for i < limit {
		b := bytes[i]
		if b == '\n' {
			i += 1
			line += 1
		} else if b == '\r' {
			if i + 1 < n && bytes[i + 1] == '\n' {
				if i + 2 <= limit {
					i += 2
					line += 1
				} else {
					break
				}
			} else {
				i += 1
				line += 1
			}
		} else {
			i += 1
		}
	}
	return line
}

@(private = "file")
scan_offset_to_line_col :: proc "contextless" (text: string, offset: u32) -> Line_Col {
	off := normalize_offset_for_crlf(text, offset)
	bytes := transmute([]u8)text
	n := len(bytes)
	limit := int(off)
	line: u32 = 0
	line_start: u32 = 0
	i := 0
	for i < limit {
		b := bytes[i]
		if b == '\n' {
			i += 1
			line += 1
			line_start = u32(i)
		} else if b == '\r' {
			if i + 1 < n && bytes[i + 1] == '\n' {
				if i + 2 <= limit {
					i += 2
					line += 1
					line_start = u32(i)
				} else {
					break
				}
			} else {
				i += 1
				line += 1
				line_start = u32(i)
			}
		} else {
			i += 1
		}
	}

	col_utf8 := off - line_start
	col_utf16 := count_utf16_units(text[line_start:off])
	return Line_Col{line = line, col_utf8 = col_utf8, col_utf16 = col_utf16}
}

@(private = "file")
scan_line_col_to_offset :: proc "contextless" (
	text: string,
	target_line, col: u32,
	enc: Position_Encoding,
) -> (u32, bool) {
	bytes := transmute([]u8)text
	n := len(bytes)
	cur_line: u32 = 0
	line_start: u32 = 0
	i := 0

	for cur_line < target_line && i < n {
		b := bytes[i]
		if b == '\n' {
			i += 1
			cur_line += 1
			line_start = u32(i)
		} else if b == '\r' {
			if i + 1 < n && bytes[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
			cur_line += 1
			line_start = u32(i)
		} else {
			i += 1
		}
	}

	if cur_line != target_line {
		return 0, false
	}

	// Scan to the end of target_line (excluding its line terminator).
	line_end := line_start
	for int(line_end) < n {
		b := bytes[line_end]
		if b == '\n' || b == '\r' {
			break
		}
		line_end += 1
	}

	return col_to_offset_in_range(text, line_start, line_end, col, enc, is_ascii = false)
}
