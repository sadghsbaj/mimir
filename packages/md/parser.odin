#+vet explicit-allocators
package mimir_md

import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"

// Parse a Markdown Source_File into arena `a`, pushing any diagnostics to `bag`.
// Preserves host-coordinate byte spans via `sf.desc.base_offset`, skips UTF-8 BOM at offset 0,
// and replaces NUL bytes with U+FFFD per CommonMark 0.31.2 §2.3.
@(require_results)
parse :: proc(
	a: ^arena.Arena,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
	opts: Parse_Options = {},
) -> Parse_Result {
	src := sf.text if sf != nil else ""
	source_id := sf.id if sf != nil else sp.SOURCE_ID_NONE
	base_offset := sf.desc.base_offset if sf != nil else 0

	eff_max_depth := opts.max_depth if opts.max_depth > 0 else DEFAULT_MAX_DEPTH
	if eff_max_depth > MAX_HARD_DEPTH {
		eff_max_depth = MAX_HARD_DEPTH
	}

	p := Parser{
		a                       = a,
		src                     = src,
		source_id               = source_id,
		base_offset             = base_offset,
		bag                     = bag,
		opts                    = opts,
		max_depth               = eff_max_depth,
		max_link_paren_depth    = opts.max_link_paren_depth if opts.max_link_paren_depth > 0 else DEFAULT_MAX_LINK_PAREN_DEPTH,
		max_ref_expansion_bytes = opts.max_ref_expansion_bytes if opts.max_ref_expansion_bytes > 0 else DEFAULT_MAX_REF_EXPANSION_BYTES,
	}

	if a == nil {
		parser_emit_oom(&p)
		return Parse_Result{
			doc        = nil,
			has_errors = true,
			oom_hit    = true,
		}
	}

	if uint(len(src)) > uint(sp.MAX_SOURCE_LEN) ||
		u64(base_offset) + u64(len(src)) > u64(max(u32) - 1) {
		if bag != nil {
			diag.bag_push(bag, diag.Diagnostic{
				span      = sp.SPAN_EMPTY,
				source_id = source_id,
				code      = DIAG_M_MD_FILE_TOO_LARGE,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "md.file_too_large",
				hint      = "input exceeds maximum supported source length",
			})
		}
		return Parse_Result{
			doc        = nil,
			has_errors = true,
			oom_hit    = false,
		}
	}

	// Skip UTF-8 BOM at byte offset 0 while preserving exact host-coordinate offsets.
	start_pos := 0
	if len(src) >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
		start_pos = 3
	}

	// Phase 1: Block Structure.
	parse_blocks(&p, start_pos)
	if p.oom_hit {
		return Parse_Result{
			doc        = nil,
			has_errors = true,
			oom_hit    = true,
		}
	}

	// Phase 2: Inline Structure & AST Materialization.
	doc := materialize_document(&p)
	if doc == nil || p.oom_hit {
		if doc != nil {
			doc.has_errors = true
			doc.oom_hit = true
		}
		return Parse_Result{
			doc        = doc,
			has_errors = true,
			oom_hit    = p.oom_hit,
		}
	}

	doc.has_errors = p.has_errors
	doc.oom_hit = p.oom_hit
	return Parse_Result{
		doc        = doc,
		has_errors = p.has_errors,
		oom_hit    = p.oom_hit,
	}
}

// Convenience wrapper that parses an in-memory Markdown string into arena `a`.
@(require_results)
parse_string :: proc(
	a: ^arena.Arena,
	text: string,
	bag: ^diag.Diag_Bag = nil,
	opts: Parse_Options = {},
) -> Parse_Result {
	sf, err := source.from_string(sp.SOURCE_ID_FIRST, "<string>", text, {})
	if err != nil {
		if bag != nil {
			diag.bag_push(bag, diag.Diagnostic{
				span      = sp.SPAN_EMPTY,
				source_id = sp.SOURCE_ID_FIRST,
				code      = DIAG_M_MD_FILE_TOO_LARGE,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "md.file_too_large",
				hint      = "input exceeds maximum supported source length",
			})
		}
		return Parse_Result{
			doc        = nil,
			has_errors = true,
			oom_hit    = false,
		}
	}
	return parse(a, &sf, bag, opts)
}

// Parse an embedded Markdown section [range.start, range.end) of host_sf, preserving exact host-file byte offsets.
@(require_results)
parse_section :: proc(
	a: ^arena.Arena,
	host_sf: ^source.Source_File,
	range: sp.Span,
	bag: ^diag.Diag_Bag = nil,
	opts: Parse_Options = {},
) -> Parse_Result {
	host_base := host_sf.desc.base_offset if host_sf != nil else 0
	host_text := host_sf.text if host_sf != nil else ""
	max_host_len := uint(max(u32) - 1 - host_base) if host_base < max(u32) - 1 else 0
	text_len := u32(min(uint(len(host_text)), max_host_len))

	local_start: u32 = 0
	if range.start > host_base {
		local_start = min(range.start - host_base, text_len)
	}
	local_end: u32 = 0
	if range.end > host_base {
		local_end = min(range.end - host_base, text_len)
	}
	if local_end < local_start {
		local_end = local_start
	}

	desc := host_sf.desc if host_sf != nil else {}
	desc.base_offset = host_base + local_start

	sec_sf := source.Source_File{
		text = host_text[local_start:local_end],
		path = host_sf.path if host_sf != nil else "",
		desc = desc,
		id   = host_sf.id if host_sf != nil else sp.SOURCE_ID_NONE,
	}
	return parse(a, &sec_sf, bag, opts)
}
