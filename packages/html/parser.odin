#+vet explicit-allocators
package mimir_html

import "base:intrinsics"
import "core:mem"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"

@(private = "file")
Open_Frame :: struct {
	elem:       ^Element,
	child_base: int,
	child_ns:   Namespace,
	known_tag:  Known_Tag,
	bucket:     u8,
}

@(private = "file")
Parser :: struct {
	a:                      ^arena.Arena,
	alloc:                  mem.Allocator,
	src:                    string,
	source_id:              sp.Source_Id,
	base_offset:            u32,
	bag:                    ^diag.Diag_Bag,
	opts:                   Parse_Options,
	max_depth:              u32,
	max_recoveries:         u32,
	recoveries:             u32,
	next_id:                u32,
	tok:                    Tokenizer,
	open_tag_buckets:       [128]u16,
	has_errors:             bool,
	oom_hit:                bool,
	seen_element:           bool,
	recovery_limit_emitted: bool,
}

@(private = "file", require_results)
tag_hash_bucket :: #force_inline proc "contextless" (lower_tag: string) -> u8 #no_bounds_check {
	h := u32(2166136261)
	for i in 0 ..< len(lower_tag) {
		h = (h ~ u32(lower_tag[i])) * 16777619
	}
	return u8(h & 127)
}

@(private = "file")
Scratch :: struct($T: typeid) {
	data: [^]T,
	len:  int,
	cap:  int,
}

@(private = "file", require_results)
scratch_push :: #force_inline proc(p: ^Parser, s: ^Scratch($T), val: T) -> bool #no_bounds_check {
	n := s.len
	if intrinsics.likely(n < s.cap) {
		s.data[n] = val
		s.len = n + 1
		return true
	}
	return _scratch_push_grow(p, s, val)
}

@(private = "file", cold, require_results)
_scratch_push_grow :: #force_no_inline proc(p: ^Parser, s: ^Scratch($T), val: T) -> bool #no_bounds_check {
	new_cap := max(s.cap * 2, 32)
	buf, err := arena.alloc_slice(p.a, T, new_cap)
	if err != nil {
		parser_emit_oom(p)
		return false
	}
	if s.len > 0 {
		copy(buf[:s.len], s.data[:s.len])
	}
	s.data = raw_data(buf)
	s.cap = new_cap
	s.data[s.len] = val
	s.len += 1
	return true
}

@(private = "file")
scratch_truncate :: #force_inline proc "contextless" (s: ^Scratch($T), new_len: int) {
	s.len = new_len
}

@(private = "file", require_results)
push_open_frame :: #force_inline proc(
	p: ^Parser,
	stack: ^Scratch(Open_Frame),
	elem: ^Element,
	child_base: int,
	child_ns: Namespace,
	known_tag: Known_Tag,
) -> bool {
	bucket := tag_hash_bucket(elem.lower_tag_name)
	if !scratch_push(p, stack, Open_Frame{
		elem       = elem,
		child_base = child_base,
		child_ns   = child_ns,
		known_tag  = known_tag,
		bucket     = bucket,
	}) {
		return false
	}
	p.open_tag_buckets[bucket] += 1
	return true
}

@(private = "file")
pop_open_frame :: #force_inline proc "contextless" (p: ^Parser, stack: ^Scratch(Open_Frame)) #no_bounds_check {
	stack.len -= 1
	top := stack.data[stack.len]
	p.open_tag_buckets[top.bucket] -= 1
}

@(private = "file", require_results)
parser_next_id :: #force_inline proc "contextless" (p: ^Parser) -> Node_Id {
	id := Node_Id(p.next_id)
	p.next_id += 1
	return id
}

@(private = "file")
parser_emit_oom :: proc(p: ^Parser) {
	if p.oom_hit {
		return
	}
	p.oom_hit = true
	p.has_errors = true
	if p.bag != nil {
		diag.bag_push(p.bag, diag.Diagnostic{
			span      = sp.empty_at(p.base_offset) if p.base_offset < max(u32) else sp.SPAN_EMPTY,
			source_id = p.source_id,
			code      = diag.DIAG_X_ENGINE_OOM,
			severity  = .Error,
			flags     = {.Fatal},
			tag       = "html.oom",
			hint      = "arena exhausted while parsing HTML",
		})
	}
}

@(private = "file")
parser_emit_error :: proc(
	p: ^Parser,
	code: diag.Diag_Code,
	span: sp.Span,
	tag: string,
	hint: string,
	expected: string = "",
	found: string = "",
	opened_at: sp.Span = sp.SPAN_NONE,
	opened_text: string = "",
) {
	p.has_errors = true
	if p.bag == nil {
		return
	}

	labels: []diag.Diag_Label
	if opened_at != sp.SPAN_NONE && p.a != nil && !p.oom_hit {
		lbl, err := arena.alloc_slice_clone(p.a, []diag.Diag_Label{
			{
				text      = opened_text,
				span      = opened_at,
				source_id = p.source_id,
				kind      = .Opened_At,
			},
		})
		if err == nil {
			labels = lbl
		} else {
			parser_emit_oom(p)
		}
	}

	diag.bag_push(p.bag, diag.Diagnostic{
		span      = span,
		source_id = p.source_id,
		code      = code,
		severity  = .Error,
		tag       = tag,
		expected  = expected,
		found     = found,
		hint      = hint,
		labels    = labels,
	})
}

@(private = "file")
parser_check_recovery :: proc(p: ^Parser, span: sp.Span) -> bool {
	if p.recoveries < p.max_recoveries {
		p.recoveries += 1
		return true
	}
	if !p.recovery_limit_emitted {
		p.recovery_limit_emitted = true
		parser_emit_error(
			p,
			DIAG_M_HTML_RECOVERY_LIMIT,
			span,
			"html.recovery_limit",
			"maximum HTML error recovery limit reached",
		)
	}
	return false
}

@(private = "file")
append_child :: #force_inline proc(p: ^Parser, child_stage: ^Scratch(Node), n: Node) -> bool {
	if intrinsics.unlikely(p.oom_hit) {
		return false
	}
	return scratch_push(p, child_stage, n)
}

@(private = "file")
finalize_frame_children :: #force_inline proc(p: ^Parser, frame: ^Open_Frame, child_stage: ^Scratch(Node)) #no_bounds_check {
	base := frame.child_base
	total := child_stage.len
	if total <= base {
		frame.elem.children = nil
		return
	}
	cloned, err := arena.alloc_slice_clone_fast(p.a, child_stage.data[base:total])
	if intrinsics.unlikely(err != nil) {
		parser_emit_oom(p)
		frame.elem.children = nil
		return
	}
	frame.elem.children = cloned
	scratch_truncate(child_stage, base)
}

@(private = "file")
current_namespace :: #force_inline proc "contextless" (stack: ^Scratch(Open_Frame)) -> Namespace #no_bounds_check {
	if stack.len == 0 {
		return .Html
	}
	return stack.data[stack.len - 1].child_ns
}

@(private = "file")
sync_tokenizer_cdata :: #force_inline proc "contextless" (p: ^Parser, stack: ^Scratch(Open_Frame)) {
	p.tok.allow_cdata = current_namespace(stack) != .Html
}

// Parse an HTML Source_File into arena `a`, pushing diagnostics to `bag`.
// Preserves exact host-coordinate byte spans via `sf.desc.base_offset`, skips UTF-8 BOM at offset 0
// (when `base_offset == 0`), enforces hard nesting ceiling (`MAX_HARD_DEPTH = 1024`),
// and never allocates from `context.allocator`.
@(require_results)
parse :: proc(
	a: ^arena.Arena,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
	opts: Parse_Options = HTML_OPTIONS_DEFAULT,
) -> Parse_Result {
	src := sf.text if sf != nil else ""
	source_id := sf.id if sf != nil else sp.SOURCE_ID_NONE
	base_offset := sf.desc.base_offset if sf != nil else 0

	eff_max_depth := opts.max_depth if opts.max_depth > 0 else DEFAULT_MAX_DEPTH
	if eff_max_depth > MAX_HARD_DEPTH {
		eff_max_depth = MAX_HARD_DEPTH
	}
	eff_max_recoveries := opts.max_recoveries if opts.max_recoveries > 0 else DEFAULT_MAX_RECOVERIES

	p := Parser{
		a              = a,
		alloc          = arena.allocator(a) if a != nil else {},
		src            = src,
		source_id      = source_id,
		base_offset    = base_offset,
		bag            = bag,
		opts           = opts,
		max_depth      = eff_max_depth,
		max_recoveries = eff_max_recoveries,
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
			err_span := sp.empty_at(base_offset) if base_offset < max(u32) else sp.SPAN_EMPTY
			diag.bag_push(bag, diag.Diagnostic{
				span      = err_span,
				source_id = source_id,
				code      = DIAG_M_HTML_FILE_TOO_LARGE,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "html.file_too_large",
				hint      = "input length or base_offset exceeds 32-bit span bounds",
			})
		}
		return Parse_Result{
			doc        = nil,
			has_errors = true,
			oom_hit    = false,
		}
	}

	// Skip UTF-8 BOM at byte offset 0 only for whole-file parses (`base_offset == 0`).
	start_pos := 0
	if base_offset == 0 && len(src) >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
		start_pos = 3
	}

	eof_offset := base_offset + u32(len(src))
	doc_span := sp.from_bounds(base_offset, eof_offset)
	doc, doc_err := arena.alloc_clone(a, Document{
		header = Node_Header{
			span = doc_span,
			id   = parser_next_id(&p),
			kind = .Document,
		},
		source_id = source_id,
	})
	if doc_err != nil {
		parser_emit_oom(&p)
		return Parse_Result{
			doc        = nil,
			has_errors = true,
			oom_hit    = true,
		}
	}

	tokenizer_init(&p.tok, a, src, start_pos, base_offset, source_id, bag, Tokenizer_Options{
		initial_state      = .Data,
		allow_cdata        = false,
		emit_cdata_tokens  = true,
		preserve_pi        = .Preserve_PI in opts.dialects,
		template_exprs     = .Template_Expressions in opts.dialects,
		double_mustache    = .Double_Mustache in opts.dialects,
		decode_text        = opts.decode_text,
		strict_diagnostics = .Strict_Diagnostics in opts.dialects,
	})

	child_inline: [64]Node = ---
	child_stage := Scratch(Node){
		data = raw_data(child_inline[:]),
		cap  = len(child_inline),
	}

	stack_inline: [32]Open_Frame = ---
	stack := Scratch(Open_Frame){
		data = raw_data(stack_inline[:]),
		cap  = len(stack_inline),
	}

	tok: Token
	for {
		tokenizer_next_into(&p.tok, &tok)
		if p.tok.oom_hit {
			p.oom_hit = true
			p.has_errors = true
			break
		}
		if p.tok.has_errors {
			p.has_errors = true
		}

		if tok.kind == .Eof {
			break
		}

		switch tok.kind {
		case .Eof:
			break

		case .Text:
			if len(tok.raw) == 0 {
				continue
			}
			t_flags: Node_Flags
			if tok.has_entities {
				t_flags += {.Has_Entities}
			}
			if stack.len > 0 {
				cm := stack.data[stack.len - 1].elem.content_model
				if cm == .Raw_Text || cm == .Script_Data || cm == .Plaintext {
					t_flags += {.Raw_Text}
				}
			}
			tnode, terr := arena.alloc_clone(a, Text{
				header = Node_Header{
					span  = tok.span,
					id    = parser_next_id(&p),
					kind  = .Text,
					flags = t_flags,
				},
				raw   = tok.raw,
				value = tok.data,
			})
			if terr != nil {
				parser_emit_oom(&p)
				break
			}
			_ = append_child(&p, &child_stage, tnode)

		case .Comment:
			cnode, cerr := arena.alloc_clone(a, Comment{
				header = Node_Header{
					span = tok.span,
					id   = parser_next_id(&p),
					kind = .Comment,
				},
				data_span = tok.data_span,
				data      = tok.data,
				is_bogus  = tok.is_bogus,
			})
			if cerr != nil {
				parser_emit_oom(&p)
				break
			}
			_ = append_child(&p, &child_stage, cnode)

		case .Cdata:
			cdnode, cderr := arena.alloc_clone(a, Cdata{
				header = Node_Header{
					span = tok.span,
					id   = parser_next_id(&p),
					kind = .Cdata,
				},
				data_span = tok.data_span,
				data      = tok.data,
			})
			if cderr != nil {
				parser_emit_oom(&p)
				break
			}
			_ = append_child(&p, &child_stage, cdnode)

		case .Processing_Instruction:
			pnode, perr := arena.alloc_clone(a, Processing_Instruction{
				header = Node_Header{
					span = tok.span,
					id   = parser_next_id(&p),
					kind = .Processing_Instruction,
				},
				target_span = tok.name_span,
				data_span   = tok.data_span,
				target      = tok.name,
				data        = tok.data,
			})
			if perr != nil {
				parser_emit_oom(&p)
				break
			}
			_ = append_child(&p, &child_stage, pnode)

		case .Interpolation:
			i_flags: Node_Flags
			if tok.is_unclosed {
				i_flags += {.Unclosed}
			}
			inode, ierr := arena.alloc_clone(a, Interpolation{
				header = Node_Header{
					span  = tok.span,
					id    = parser_next_id(&p),
					kind  = .Interpolation,
					flags = i_flags,
				},
				expr_span = tok.data_span,
				expr      = tok.data,
				is_double = tok.is_double_brace,
			})
			if ierr != nil {
				parser_emit_oom(&p)
				break
			}
			_ = append_child(&p, &child_stage, inode)

		case .Doctype:
			dt_flags: Node_Flags
			if tok.force_quirks {
				dt_flags += {.Quirks}
			}
			dtnode, dterr := arena.alloc_clone(a, Doctype{
				header = Node_Header{
					span  = tok.span,
					id    = parser_next_id(&p),
					kind  = .Doctype,
					flags = dt_flags,
				},
				name_span      = tok.name_span,
				public_id_span = tok.public_id_span,
				system_id_span = tok.system_id_span,
				name           = tok.name,
				public_id      = tok.public_id,
				system_id      = tok.system_id,
				has_name       = tok.has_name,
				has_public_id  = tok.has_public_id,
				has_system_id  = tok.has_system_id,
				force_quirks   = tok.force_quirks,
			})
			if dterr != nil {
				parser_emit_oom(&p)
				break
			}
			if doc.doctype != nil || p.seen_element || stack.len > 0 {
				if parser_check_recovery(&p, tok.span) {
					parser_emit_error(
						&p,
						DIAG_M_HTML_MISPLACED_DOCTYPE,
						tok.span,
						"html.misplaced_doctype",
						"DOCTYPE declaration must appear before any elements",
					)
				}
			} else {
				doc.doctype = dtnode
			}
			_ = append_child(&p, &child_stage, dtnode)

		case .Start_Tag:
			p.seen_element = true
			tok_tag := classify_known_tag(tok.lower_name)

			// WHATWG §13.2.6.5: HTML breakout start tags inside foreign content (SVG/MathML)
			// pop foreign elements back to an HTML/MathML integration point or HTML namespace.
			if stack.len > 0 && current_namespace(&stack) != .Html && is_foreign_breakout_start_tag(tok_tag, tok.attrs) {
				for stack.len > 0 && current_namespace(&stack) != .Html {
					top := &stack.data[stack.len - 1]
					close_frame_unclosed(&p, top, &child_stage, tok.span.start)
					if parser_check_recovery(&p, tok.span) {
						parser_emit_error(
							&p,
							DIAG_M_HTML_UNCLOSED_ELEMENT,
							tok.span,
							"html.foreign_breakout",
							"HTML breakout start tag implicitly closed foreign element",
							expected = top.elem.tag_name,
							found = tok.name,
							opened_at = top.elem.open_span,
							opened_text = "foreign element opened here",
						)
					}
					pop_open_frame(&p, &stack)
					sync_tokenizer_cdata(&p, &stack)
					if p.oom_hit {
						break
					}
				}
				if p.oom_hit {
					break
				}
			}

			// Implicitly close HTML elements when opening a sibling/block tag per WHATWG optional end tags.
			for stack.len > 0 && current_namespace(&stack) == .Html {
				top := &stack.data[stack.len - 1]
				if top.elem.namespace != .Html {
					break
				}
				if !should_implicitly_close_on_start_known(top.known_tag, tok_tag) {
					break
				}
				close_frame_implicitly(&p, top, &child_stage, tok.span.start)
				pop_open_frame(&p, &stack)
				sync_tokenizer_cdata(&p, &stack)
				if p.oom_hit {
					break
				}
			}
			if p.oom_hit {
				break
			}

			parent_ns := current_namespace(&stack)
			elem_ns := parent_ns
			cm: Content_Model
			child_ns := parent_ns
			eflags: Node_Flags

			// Per WHATWG §13.2.6.5, `<mglyph>` and `<malignmark>` inside a MathML text
			// integration point stay in MathML namespace rather than entering HTML.
			in_mathml_text_ip := stack.len > 0 &&
				stack.data[stack.len - 1].elem.namespace == .MathML &&
				is_mathml_text_integration_known(stack.data[stack.len - 1].known_tag)
			stay_mathml_child := in_mathml_text_ip && (tok_tag == .Mglyph || tok_tag == .Malignmark)

			if parent_ns == .Html && !stay_mathml_child {
				if tok_tag == .Svg {
					elem_ns = .Svg
					cm = .Foreign
					child_ns = .Svg
					eflags += {.Foreign}
				} else if tok_tag == .Math {
					elem_ns = .MathML
					cm = .Foreign
					child_ns = .MathML
					eflags += {.Foreign}
				} else {
					cm = html_content_model_known(tok_tag)
					child_ns = .Html
				}
			} else {
				if stay_mathml_child {
					elem_ns = .MathML
					child_ns = .MathML
				}
				cm = .Foreign
				eflags += {.Foreign}
				if elem_ns == .Svg && is_svg_html_integration_known(tok_tag) {
					child_ns = .Html
				} else if elem_ns == .MathML {
					if is_mathml_text_integration_known(tok_tag) {
						child_ns = .Html
					} else if tok_tag == .Annotation_Xml && is_mathml_annotation_xml_html_integration(tok.attrs) {
						child_ns = .Html
					}
				}
			}

			tag_kind := Tag_Kind.Normal
			should_push := true

			if cm == .Void {
				tag_kind = .Void
				should_push = false
			} else if tok.self_closing {
				if elem_ns != .Html || (.Allow_Xml_Self_Closing in opts.dialects) {
					tag_kind = .Self_Closing
					eflags += {.Self_Closing}
					should_push = false
				} else if .Strict_Diagnostics in opts.dialects {
					parser_emit_error(
						&p,
						DIAG_M_HTML_NON_VOID_SELF_CLOSING,
						tok.span,
						"html.non_void_self_closing",
						"self-closing syntax `/>` has no effect on non-void HTML elements",
					)
				}
			}

			elem, eerr := arena.alloc_clone(a, Element{
				header = Node_Header{
					span  = tok.span,
					id    = parser_next_id(&p),
					kind  = .Element,
					flags = eflags,
				},
				tag_name        = tok.name,
				lower_tag_name  = tok.lower_name,
				open_span       = tok.span,
				open_name_span  = tok.name_span,
				close_span      = sp.SPAN_NONE,
				close_name_span = sp.SPAN_NONE,
				body_span       = sp.SPAN_NONE,
				attrs           = tok.attrs,
				namespace       = elem_ns,
				content_model   = cm,
				tag_kind        = tag_kind,
			})
			if eerr != nil {
				parser_emit_oom(&p)
				break
			}

			if !append_child(&p, &child_stage, elem) {
				break
			}

			if should_push {
				if u32(stack.len) >= p.max_depth {
					if parser_check_recovery(&p, tok.span) {
						parser_emit_error(
							&p,
							DIAG_M_HTML_DEPTH_LIMIT,
							tok.span,
							"html.depth_limit",
							"maximum HTML element nesting depth exceeded",
						)
					}
				} else {
					if !push_open_frame(&p, &stack, elem, child_stage.len, child_ns, tok_tag) {
						break
					}
					sync_tokenizer_cdata(&p, &stack)

					// Switch tokenizer into rawtext / RCDATA / script / plaintext mode for HTML elements.
					if elem_ns == .Html {
						#partial switch cm {
						case .Rcdata:
							p.tok.state = .Rcdata
						case .Raw_Text:
							p.tok.state = .Rawtext
						case .Script_Data:
							p.tok.state = .Script_Data
						case .Plaintext:
							p.tok.state = .Plaintext
						}
					}
				}
			}

		case .End_Tag:
			// O(1) bucket filter rejects stray closing tags without scanning the open stack.
			end_bucket := tag_hash_bucket(tok.lower_name)
			match_idx := -1
			if p.open_tag_buckets[end_bucket] > 0 {
				for i := stack.len - 1; i >= 0; i -= 1 {
					if stack.data[i].elem.lower_tag_name == tok.lower_name {
						match_idx = i
						break
					}
				}
			}

			if match_idx < 0 {
				end_tag := classify_known_tag(tok.lower_name)
				if current_namespace(&stack) == .Html && is_void_known(end_tag) {
					if parser_check_recovery(&p, tok.span) {
						parser_emit_error(
							&p,
							DIAG_M_HTML_VOID_ELEMENT_END_TAG,
							tok.span,
							"html.void_element_end_tag",
							"void element cannot have a closing tag",
							found = tok.name,
						)
						bnode, berr := arena.alloc_clone(a, Bogus{
							header = Node_Header{
								span = tok.span,
								id   = parser_next_id(&p),
								kind = .Bogus,
							},
							raw       = tok.raw,
							diag_code = DIAG_M_HTML_VOID_ELEMENT_END_TAG,
						})
						if berr != nil {
							parser_emit_oom(&p)
							break
						}
						_ = append_child(&p, &child_stage, bnode)
					}
				} else {
					// Stray or mismatched closing tag with no matching ancestor: preserve as ^Bogus
					// up to `max_recoveries`, then drop safely without unwinding or growing arena.
					if parser_check_recovery(&p, tok.span) {
						opened_span := sp.SPAN_NONE
						opened_name := ""
						if stack.len > 0 {
							top_elem := stack.data[stack.len - 1].elem
							opened_span = top_elem.open_span
							opened_name = top_elem.tag_name
						}
						parser_emit_error(
							&p,
							DIAG_M_HTML_STRAY_END_TAG,
							tok.span,
							"html.stray_end_tag",
							"closing tag has no matching open element",
							expected = opened_name,
							found = tok.name,
							opened_at = opened_span,
							opened_text = "open element",
						)
						bnode, berr := arena.alloc_clone(a, Bogus{
							header = Node_Header{
								span = tok.span,
								id   = parser_next_id(&p),
								kind = .Bogus,
							},
							raw       = tok.raw,
							diag_code = DIAG_M_HTML_STRAY_END_TAG,
						})
						if berr != nil {
							parser_emit_oom(&p)
							break
						}
						_ = append_child(&p, &child_stage, bnode)
					}
				}
			} else {
				// Unwind any intermediate open frames between top of stack and `match_idx`.
				match_known := stack.data[match_idx].known_tag
				for stack.len - 1 > match_idx {
					top := &stack.data[stack.len - 1]
					if top.elem.namespace == .Html && can_implicitly_close_on_end_known(top.known_tag, match_known) {
						close_frame_implicitly(&p, top, &child_stage, tok.span.start)
					} else {
						close_frame_unclosed(&p, top, &child_stage, tok.span.start)
						if parser_check_recovery(&p, tok.span) {
							parser_emit_error(
								&p,
								DIAG_M_HTML_MISMATCHED_END_TAG,
								tok.span,
								"html.mismatched_end_tag",
								"element was not closed before ancestor closing tag",
								expected = top.elem.tag_name,
								found = tok.name,
								opened_at = top.elem.open_span,
								opened_text = "element opened here",
							)
						}
					}
					pop_open_frame(&p, &stack)
					if p.oom_hit {
						break
					}
				}
				if p.oom_hit {
					break
				}

				// Close the matching frame cleanly.
				matched := &stack.data[match_idx]
				matched.elem.close_span = tok.span
				matched.elem.close_name_span = tok.name_span
				matched.elem.body_span = sp.from_bounds(matched.elem.open_span.end, tok.span.start)
				matched.elem.header.span = sp.from_bounds(matched.elem.open_span.start, tok.span.end)
				finalize_frame_children(&p, matched, &child_stage)
				pop_open_frame(&p, &stack)
				sync_tokenizer_cdata(&p, &stack)
			}
		}

		if p.oom_hit {
			break
		}
	}

	if p.oom_hit {
		doc.has_errors = true
		doc.oom_hit = true
		return Parse_Result{
			doc        = nil,
			has_errors = true,
			oom_hit    = true,
		}
	}

	// Preserve truncated tag at EOF as a ^Bogus node for losslessness.
	if p.tok.eof_in_tag {
		bspan := sp.from_bounds(base_offset + u32(p.tok.eof_tag_start), eof_offset)
		bnode, berr := arena.alloc_clone(a, Bogus{
			header = Node_Header{
				span = bspan,
				id   = parser_next_id(&p),
				kind = .Bogus,
			},
			raw       = src[p.tok.eof_tag_start:],
			diag_code = DIAG_M_HTML_UNCLOSED_TAG,
		})
		if berr == nil {
			_ = append_child(&p, &child_stage, bnode)
		} else {
			parser_emit_oom(&p)
		}
	}

	// Close any remaining open frames at EOF.
	for stack.len > 0 && !p.oom_hit {
		top := &stack.data[stack.len - 1]
		if top.elem.namespace == .Html &&
		   (can_implicitly_close_at_eof_known(top.known_tag) || top.elem.content_model == .Plaintext) {
			close_frame_implicitly(&p, top, &child_stage, eof_offset)
		} else {
			close_frame_unclosed(&p, top, &child_stage, eof_offset)
			if parser_check_recovery(&p, top.elem.open_span) {
				parser_emit_error(
					&p,
					DIAG_M_HTML_UNCLOSED_ELEMENT,
					top.elem.open_span,
					"html.unclosed_element",
					"element was never closed before end of file",
					expected = top.elem.tag_name,
					found = "EOF",
					opened_at = top.elem.open_span,
					opened_text = "element opened here",
				)
			}
		}
		pop_open_frame(&p, &stack)
	}

	if p.oom_hit {
		doc.has_errors = true
		doc.oom_hit = true
		return Parse_Result{
			doc        = nil,
			has_errors = true,
			oom_hit    = true,
		}
	}

	if child_stage.len == 0 {
		doc.children = nil
	} else if child_stage.data == raw_data(child_inline[:]) {
		top_children, tc_err := arena.alloc_slice_clone_fast(a, child_stage.data[:child_stage.len])
		if tc_err != nil {
			parser_emit_oom(&p)
			doc.has_errors = true
			doc.oom_hit = true
			return Parse_Result{
				doc        = nil,
				has_errors = true,
				oom_hit    = true,
			}
		}
		doc.children = top_children
	} else {
		doc.children = child_stage.data[:child_stage.len]
	}
	doc.node_count = p.next_id
	doc.has_errors = p.has_errors
	doc.oom_hit = p.oom_hit
	return Parse_Result{
		doc        = doc,
		has_errors = p.has_errors,
		oom_hit    = p.oom_hit,
	}
}

@(private = "file")
close_frame_implicitly :: proc(p: ^Parser, frame: ^Open_Frame, child_stage: ^Scratch(Node), end_offset: u32) {
	e := frame.elem
	e.tag_kind = .Implicitly_Closed
	e.header.flags += {.Implicit_Close}
	e.body_span = sp.from_bounds(e.open_span.end, end_offset)
	e.header.span = sp.from_bounds(e.open_span.start, end_offset)
	finalize_frame_children(p, frame, child_stage)
}

@(private = "file")
close_frame_unclosed :: proc(p: ^Parser, frame: ^Open_Frame, child_stage: ^Scratch(Node), end_offset: u32) {
	e := frame.elem
	e.tag_kind = .Unclosed
	e.header.flags += {.Unclosed}
	e.body_span = sp.from_bounds(e.open_span.end, end_offset)
	e.header.span = sp.from_bounds(e.open_span.start, end_offset)
	finalize_frame_children(p, frame, child_stage)
}

// Convenience wrapper that parses an in-memory HTML string into arena `a`.
@(require_results)
parse_string :: proc(
	a: ^arena.Arena,
	src: string,
	bag: ^diag.Diag_Bag = nil,
	opts: Parse_Options = HTML_OPTIONS_DEFAULT,
) -> Parse_Result {
	sf, err := source.from_string(sp.SOURCE_ID_FIRST, "<string>", src, {})
	if err != nil {
		if bag != nil {
			diag.bag_push(bag, diag.Diagnostic{
				span      = sp.SPAN_EMPTY,
				source_id = sp.SOURCE_ID_FIRST,
				code      = DIAG_M_HTML_FILE_TOO_LARGE,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "html.file_too_large",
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

// Parse an embedded HTML section [range.start, range.end) of `host_sf`, preserving exact host-file byte offsets.
@(require_results)
parse_section :: proc(
	a: ^arena.Arena,
	host_sf: ^source.Source_File,
	range: sp.Span,
	bag: ^diag.Diag_Bag = nil,
	opts: Parse_Options = HTML_OPTIONS_DEFAULT,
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
