#+vet explicit-allocators
package mimir_yaml

import "core:strings"

// Serialize a parsed YAML Stream into canonical `yaml-test-suite` `test.event` format
// (`+STR/+DOC/+MAP/+SEQ/=VAL/=ALI/-SEQ/-MAP/-DOC/-STR`).
// Requires the original `src` string (and optional `base_offset`) to emit exact unparsed lexical
// forms for plain non-string Core Schema scalars (e.g. `0x10`, `~`, `True`).
write_stream_events :: proc(
	sb: ^strings.Builder,
	stream: ^Stream,
	src: string,
	base_offset: u32 = 0,
) {
	strings.write_string(sb, "+STR\n")
	if stream != nil {
		for i in 0 ..< len(stream.documents) {
			doc := &stream.documents[i]
			if doc.has_explicit_start {
				strings.write_string(sb, "+DOC ---\n")
			} else {
				strings.write_string(sb, "+DOC\n")
			}
			if doc.has_root {
				write_value_events(sb, &doc.root, src, base_offset)
			}
			if doc.has_explicit_end {
				strings.write_string(sb, "-DOC ...\n")
			} else {
				strings.write_string(sb, "-DOC\n")
			}
		}
	}
	strings.write_string(sb, "-STR\n")
}

@(private = "file")
write_props_events :: proc(sb: ^strings.Builder, props: ^Node_Props) {
	if props == nil {
		return
	}
	if len(props.anchor) > 0 {
		strings.write_string(sb, " &")
		strings.write_string(sb, props.anchor)
	}
	if len(props.tag) > 0 {
		strings.write_string(sb, " <")
		strings.write_string(sb, props.tag)
		strings.write_byte(sb, '>')
	}
}

@(private = "file")
write_escaped_event_scalar :: proc(sb: ^strings.Builder, s: string) {
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case '\\':
			strings.write_string(sb, "\\\\")
		case '\n':
			strings.write_string(sb, "\\n")
		case '\r':
			strings.write_string(sb, "\\r")
		case '\t':
			strings.write_string(sb, "\\t")
		case '\b':
			strings.write_string(sb, "\\b")
		case 0:
			strings.write_string(sb, "\\0")
		case:
			strings.write_byte(sb, c)
		}
	}
}

@(private = "file")
extract_scalar_event_text :: proc "contextless" (
	v: ^Value,
	src: string,
	base_offset: u32,
) -> string {
	if v.kind == .String {
		if v._len == 0 || v.payload.str_ptr == nil {
			return ""
		}
		return string(v.payload.str_ptr[:v._len])
	}
	if .Implicit_Null in v.flags {
		return ""
	}
	if v.props != nil && (v.props.has_raw_text || len(v.props.raw_text) > 0) {
		return v.props.raw_text
	}
	// Plain Core Schema scalar (.Null, .Bool, .Int, .Float): recover exact source text via span!
	if v.span.start >= base_offset && v.span.end >= v.span.start {
		rel_start := int(v.span.start - base_offset)
		rel_end := int(v.span.end - base_offset)
		if rel_start <= len(src) && rel_end <= len(src) {
			if v.style == .Single_Quoted || v.style == .Double_Quoted {
				if rel_end - rel_start >= 2 {
					return src[rel_start + 1:rel_end - 1]
				}
			}
			return src[rel_start:rel_end]
		}
	}
	return ""
}

@(private = "file")
write_value_events :: proc(
	sb: ^strings.Builder,
	v: ^Value,
	src: string,
	base_offset: u32,
	depth: u32 = 0,
) {
	if v == nil {
		strings.write_string(sb, "=VAL :\n")
		return
	}
	if depth >= MAX_ALLOWED_DEPTH {
		return
	}

	switch v.kind {
	case .Alias:
		strings.write_string(sb, "=ALI *")
		if v.payload.alias_ptr != nil {
			strings.write_string(sb, v.payload.alias_ptr.name)
		}
		strings.write_byte(sb, '\n')

	case .Sequence:
		strings.write_string(sb, "+SEQ")
		if .Flow in v.flags {
			strings.write_string(sb, " []")
		}
		write_props_events(sb, v.props)
		strings.write_byte(sb, '\n')
		if v._len > 0 && v.payload.seq_ptr != nil {
			elems := v.payload.seq_ptr[:v._len]
			for i in 0 ..< len(elems) {
				write_value_events(sb, &elems[i], src, base_offset, depth + 1)
			}
		}
		strings.write_string(sb, "-SEQ\n")

	case .Mapping:
		strings.write_string(sb, "+MAP")
		if .Flow in v.flags {
			strings.write_string(sb, " {}")
		}
		write_props_events(sb, v.props)
		strings.write_byte(sb, '\n')
		if v.payload.map_ptr != nil {
			entries := v.payload.map_ptr.entries
			for i in 0 ..< len(entries) {
				write_value_events(sb, &entries[i].key, src, base_offset, depth + 1)
				write_value_events(sb, &entries[i].value, src, base_offset, depth + 1)
			}
		}
		strings.write_string(sb, "-MAP\n")

	case .Null, .Bool, .Int, .Float, .String:
		strings.write_string(sb, "=VAL")
		write_props_events(sb, v.props)
		strings.write_byte(sb, ' ')
		switch v.style {
		case .Plain:
			strings.write_byte(sb, ':')
		case .Single_Quoted:
			strings.write_byte(sb, '\'')
		case .Double_Quoted:
			strings.write_byte(sb, '"')
		case .Literal:
			strings.write_byte(sb, '|')
		case .Folded:
			strings.write_byte(sb, '>')
		}
		text := extract_scalar_event_text(v, src, base_offset)
		write_escaped_event_scalar(sb, text)
		strings.write_byte(sb, '\n')
	}
}
