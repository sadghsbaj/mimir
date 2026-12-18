package mimir_html

import "core:log"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import "mimir:arena"
import json "../json"

@(private = "file")
HTML5LIB_FILES := [13]string{
	"contentModelFlags.test",
	"domjs.test",
	"entities.test",
	"escapeFlag.test",
	"namedEntities.test",
	"numericEntities.test",
	"pendingSpecChanges.test",
	"test1.test",
	"test2.test",
	"test3.test",
	"test4.test",
	"unicodeChars.test",
	"unicodeCharsProblematic.test",
}

@(private = "file")
find_html5lib_dir :: proc() -> (string, bool) {
	candidates := [?]string{
		"references/html5lib-tests/tokenizer",
		"../../references/html5lib-tests/tokenizer",
		"../../../references/html5lib-tests/tokenizer",
		"../../../../references/html5lib-tests/tokenizer",
	}
	for dir in candidates {
		if os.exists(dir) {
			return dir, true
		}
	}
	return "", false
}

// Decode html5lib `doubleEscaped` strings (`\uHHHH` sequences -> UTF-8 / WTF-8 bytes).
// Unpaired surrogates (U+D800..U+DFFF) are encoded as 3-byte WTF-8 sequences so byte-level
// pass-through in Data state can be verified cleanly while noting UTF-8 surrogate semantics.
@(private = "file")
unescape_double_escaped :: proc(s: string, allocator: mem.Allocator) -> (string, bool) {
	if !strings.contains(s, "\\u") {
		return s, false
	}
	sb, _ := strings.builder_make_len_cap(0, len(s), allocator)
	has_lone_surrogate := false
	i := 0
	for i < len(s) {
		if s[i] == '\\' && i + 5 < len(s) && s[i + 1] == 'u' {
			cp: u32 = 0
			ok := true
			for k in 0 ..< 4 {
				c := s[i + 2 + k]
				v: u32
				if c >= '0' && c <= '9' {
					v = u32(c - '0')
				} else if c >= 'a' && c <= 'f' {
					v = u32(c - 'a' + 10)
				} else if c >= 'A' && c <= 'F' {
					v = u32(c - 'A' + 10)
				} else {
					ok = false
					break
				}
				cp = (cp << 4) | v
			}
			if ok {
				if cp >= 0xD800 && cp <= 0xDFFF {
					has_lone_surrogate = true
					// Encode as 3-byte WTF-8 surrogate sequence.
					strings.write_byte(&sb, u8(0xE0 | (cp >> 12)))
					strings.write_byte(&sb, u8(0x80 | ((cp >> 6) & 0x3F)))
					strings.write_byte(&sb, u8(0x80 | (cp & 0x3F)))
				} else {
					enc, enc_len := utf8.encode_rune(rune(cp))
					strings.write_bytes(&sb, enc[:enc_len])
				}
				i += 6
				continue
			}
		}
		strings.write_byte(&sb, s[i])
		i += 1
	}
	return strings.to_string(sb), has_lone_surrogate
}

@(private = "file")
state_from_html5lib_name :: proc(name: string) -> (Tokenizer_State, bool) {
	switch name {
	case "Data state":
		return .Data, true
	case "PLAINTEXT state":
		return .Plaintext, true
	case "RCDATA state":
		return .Rcdata, true
	case "RAWTEXT state":
		return .Rawtext, true
	case "Script data state":
		return .Script_Data, true
	case "CDATA section state":
		return .Cdata_Section, true
	}
	return .Data, false
}

@(private = "file")
Norm_Token_Kind :: enum u8 {
	Doctype,
	StartTag,
	EndTag,
	Comment,
	Character,
	ProcessingInstruction,
}

@(private = "file")
Norm_Token :: struct {
	kind:          Norm_Token_Kind,
	name:          string,
	has_name:      bool,
	data:          string,
	public_id:     string,
	has_public_id: bool,
	system_id:     string,
	has_system_id: bool,
	correctness:   bool,
	self_closing:  bool,
	attrs:         []Attribute,
}

// Run tokenizer and coalesce adjacent character tokens per html5lib-tests specification.
@(private = "file")
run_tokenizer_coalesced :: proc(
	a: ^arena.Arena,
	input: string,
	initial_state: Tokenizer_State,
	last_start_tag: string,
) -> []Norm_Token {
	alloc := arena.allocator(a)
	out := make([dynamic]Norm_Token, 0, 8, alloc)

	tok_state: Tokenizer
	tokenizer_init(&tok_state, a, input, 0, 0, 0, nil, Tokenizer_Options{
		initial_state      = initial_state,
		last_start_tag     = last_start_tag,
		allow_cdata        = false,
		emit_cdata_tokens  = false,
		preserve_pi        = true,
		template_exprs     = false,
		double_mustache    = false,
		decode_text        = true,
		strict_diagnostics = false,
	})

	for {
		tk := tokenizer_next(&tok_state)
		if tk.kind == .Eof {
			break
		}
		#partial switch tk.kind {
		case .Text:
			if len(tk.data) == 0 {
				continue
			}
			if len(out) > 0 && out[len(out) - 1].kind == .Character {
				prev := &out[len(out) - 1]
				prev.data = strings.concatenate({prev.data, tk.data}, alloc)
			} else {
				append(&out, Norm_Token{
					kind = .Character,
					data = tk.data,
				})
			}
		case .Start_Tag:
			// Filter out duplicate attributes (html5lib keeps first occurrence).
			unique := make([dynamic]Attribute, 0, len(tk.attrs), alloc)
			for attr in tk.attrs {
				if !attr.is_duplicate {
					append(&unique, attr)
				}
			}
			append(&out, Norm_Token{
				kind         = .StartTag,
				name         = tk.lower_name,
				self_closing = tk.self_closing,
				attrs        = unique[:],
			})
		case .End_Tag:
			append(&out, Norm_Token{
				kind = .EndTag,
				name = tk.lower_name,
			})
		case .Comment:
			append(&out, Norm_Token{
				kind = .Comment,
				data = tk.data,
			})
		case .Processing_Instruction:
			append(&out, Norm_Token{
				kind = .ProcessingInstruction,
				name = tk.name,
				data = tk.data,
			})
		case .Doctype:
			append(&out, Norm_Token{
				kind          = .Doctype,
				name          = tk.name,
				has_name      = tk.has_name,
				public_id     = tk.public_id,
				has_public_id = tk.has_public_id,
				system_id     = tk.system_id,
				has_system_id = tk.has_system_id,
				correctness   = !tk.force_quirks,
			})
		}
	}

	return out[:]
}

@(private = "file")
compare_token_output :: proc(
	actual: []Norm_Token,
	expected_arr: []json.Value,
	double_escaped: bool,
	alloc: mem.Allocator,
) -> (bool, string) {
	if len(actual) != len(expected_arr) {
		return false, "token count mismatch"
	}

	get_str :: proc(v: ^json.Value, double_escaped: bool, alloc: mem.Allocator) -> (string, bool) {
		if json.value_is_null(v) {
			return "", false
		}
		s, ok := json.value_string(v)
		if !ok {
			return "", false
		}
		if double_escaped {
			u, _ := unescape_double_escaped(s, alloc)
			return u, true
		}
		return s, true
	}

	for i in 0 ..< len(actual) {
		exp_v := expected_arr[i]
		exp_elems, ok := json.value_array(&exp_v)
		if !ok || len(exp_elems) < 2 {
			return false, "invalid expected token array"
		}
		exp_kind, _ := json.value_string(&exp_elems[0])
		act := actual[i]

		switch exp_kind {
		case "Character":
			if act.kind != .Character {
				return false, "expected Character token"
			}
			exp_data, _ := get_str(&exp_elems[1], double_escaped, alloc)
			if act.data != exp_data {
				return false, "Character data mismatch"
			}

		case "Comment":
			if act.kind != .Comment {
				return false, "expected Comment token"
			}
			exp_data, _ := get_str(&exp_elems[1], double_escaped, alloc)
			if act.data != exp_data {
				return false, "Comment data mismatch"
			}

		case "ProcessingInstruction":
			if act.kind != .ProcessingInstruction {
				return false, "expected ProcessingInstruction token"
			}
			exp_target, _ := get_str(&exp_elems[1], double_escaped, alloc)
			if act.name != exp_target {
				return false, "ProcessingInstruction target mismatch"
			}
			exp_data := ""
			if len(exp_elems) >= 3 {
				exp_data, _ = get_str(&exp_elems[2], double_escaped, alloc)
			}
			if act.data != exp_data {
				return false, "ProcessingInstruction data mismatch"
			}

		case "EndTag":
			if act.kind != .EndTag {
				return false, "expected EndTag token"
			}
			exp_name, _ := get_str(&exp_elems[1], double_escaped, alloc)
			if act.name != exp_name {
				return false, "EndTag name mismatch"
			}

		case "StartTag":
			if act.kind != .StartTag {
				return false, "expected StartTag token"
			}
			exp_name, _ := get_str(&exp_elems[1], double_escaped, alloc)
			if act.name != exp_name {
				return false, "StartTag name mismatch"
			}
			exp_sc := false
			if len(exp_elems) >= 4 {
				b, bok := json.value_bool(&exp_elems[3])
				if bok {
					exp_sc = b
				}
			}
			if act.self_closing != exp_sc {
				return false, "StartTag self_closing mismatch"
			}
			exp_obj, obj_ok := json.value_object(&exp_elems[2])
			if !obj_ok {
				return false, "StartTag expected attributes object"
			}
			if len(act.attrs) != len(exp_obj.members) {
				return false, "StartTag attribute count mismatch"
			}
			for m in exp_obj.members {
				exp_k := m.key
				if double_escaped {
					exp_k, _ = unescape_double_escaped(exp_k, alloc)
				}
				mv := m.value
				exp_val, _ := get_str(&mv, double_escaped, alloc)
				found_attr := false
				for a in act.attrs {
					if a.lower_name == exp_k {
						if a.value != exp_val {
							return false, "StartTag attribute value mismatch"
						}
						found_attr = true
						break
					}
				}
				if !found_attr {
					return false, "StartTag missing expected attribute"
				}
			}

		case "DOCTYPE":
			if act.kind != .Doctype {
				return false, "expected DOCTYPE token"
			}
			exp_name, exp_has_name := get_str(&exp_elems[1], double_escaped, alloc)
			exp_pub, exp_has_pub := get_str(&exp_elems[2], double_escaped, alloc)
			exp_sys, exp_has_sys := get_str(&exp_elems[3], double_escaped, alloc)
			exp_corr, _ := json.value_bool(&exp_elems[4])
			if act.has_name != exp_has_name || (exp_has_name && act.name != exp_name) {
				return false, "DOCTYPE name mismatch"
			}
			if act.has_public_id != exp_has_pub || (exp_has_pub && act.public_id != exp_pub) {
				return false, "DOCTYPE public_id mismatch"
			}
			if act.has_system_id != exp_has_sys || (exp_has_sys && act.system_id != exp_sys) {
				return false, "DOCTYPE system_id mismatch"
			}
			if act.correctness != exp_corr {
				return false, "DOCTYPE correctness/quirks mismatch"
			}

		case:
			return false, "unknown expected token kind"
		}
	}

	return true, ""
}

@(test)
test_html5lib_tokenizer_conformance :: proc(t: ^testing.T) {
	dir, found := find_html5lib_dir()
	if !found {
		log.info("references/html5lib-tests/tokenizer not present; skipping html5lib conformance suite")
		return
	}

	file_arena: arena.Arena
	testing.expect_value(t, arena.init(&file_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 32 * mem.Megabyte,
		commit_size  = 2 * mem.Megabyte,
	}), nil)
	defer arena.destroy(&file_arena)

	run_arena: arena.Arena
	testing.expect_value(t, arena.init(&run_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&run_arena)

	total_cases := 0
	total_runs := 0
	total_passed := 0
	total_failed := 0
	surrogate_cases := 0
	max_logged := 30

	for fname in HTML5LIB_FILES {
		arena.reset(&file_arena)
		fa := arena.allocator(&file_arena)

		path := strings.concatenate({dir, "/", fname}, fa)
		raw, rerr := os.read_entire_file(path, fa)
		testing.expectf(t, rerr == nil, "failed to read %s: %v", path, rerr)
		if rerr != nil {
			continue
		}

		jres := json.parse_string(&file_arena, string(raw), nil, json.Parse_Options{
			allow_lone_surrogates = true,
		})
		testing.expectf(t, !jres.has_errors && jres.doc != nil && jres.doc.has_root, "failed to parse JSON %s", fname)
		if jres.doc == nil || !jres.doc.has_root {
			continue
		}

		root_obj, root_ok := json.value_object(&jres.doc.root)
		testing.expect(t, root_ok)
		tests_mem, tests_ok := json.object_get(root_obj, "tests")
		testing.expect(t, tests_ok)
		tests_arr, arr_ok := json.value_array(&tests_mem.value)
		testing.expect(t, arr_ok)

		file_passed := 0
		file_failed := 0

		for idx in 0 ..< len(tests_arr) {
			total_cases += 1
			tc_val := tests_arr[idx]
			tc_obj, ok := json.value_object(&tc_val)
			if !ok {
				continue
			}

			desc := ""
			if dm, dok := json.object_get(tc_obj, "description"); dok {
				desc, _ = json.value_string(&dm.value)
			}
			input_str := ""
			if im, iok := json.object_get(tc_obj, "input"); iok {
				input_str, _ = json.value_string(&im.value)
			}
			double_escaped := false
			if dem, deok := json.object_get(tc_obj, "doubleEscaped"); deok {
				double_escaped, _ = json.value_bool(&dem.value)
			}
			last_start_tag := ""
			if lm, lok := json.object_get(tc_obj, "lastStartTag"); lok {
				last_start_tag, _ = json.value_string(&lm.value)
			}

			out_mem, out_ok := json.object_get(tc_obj, "output")
			if !out_ok {
				continue
			}
			exp_out, exp_ok := json.value_array(&out_mem.value)
			if !exp_ok {
				continue
			}

			// Collect initialStates (defaults to ["Data state"]).
			states_buf: [8]Tokenizer_State
			state_count := 0
			if sm, sok := json.object_get(tc_obj, "initialStates"); sok {
				if sarr, saok := json.value_array(&sm.value); saok {
					for sv in sarr {
						sv_copy := sv
						sname, _ := json.value_string(&sv_copy)
						if st, st_ok := state_from_html5lib_name(sname); st_ok && state_count < len(states_buf) {
							states_buf[state_count] = st
							state_count += 1
						}
					}
				}
			}
			if state_count == 0 {
				states_buf[0] = .Data
				state_count = 1
			}

			case_ok := true
			for s_i in 0 ..< state_count {
				arena.reset(&run_arena)
				ra := arena.allocator(&run_arena)
				total_runs += 1

				eff_input := input_str
				if double_escaped {
					has_surr: bool
					eff_input, has_surr = unescape_double_escaped(input_str, ra)
					if has_surr && s_i == 0 {
						surrogate_cases += 1
					}
				}

				actual := run_tokenizer_coalesced(&run_arena, eff_input, states_buf[s_i], last_start_tag)
				matched, reason := compare_token_output(actual, exp_out, double_escaped, ra)
				if !matched {
					case_ok = false
					if total_failed < max_logged {
						log.errorf(
							"[html5lib] FAIL %s #%d (%s) state=%v lastStartTag=%q input=%q reason=%s actual_count=%d exp_count=%d actual=%v",
							fname,
							idx,
							desc,
							states_buf[s_i],
							last_start_tag,
							input_str,
							reason,
							len(actual),
							len(exp_out),
							actual,
						)
					}
					break
				}
			}

			if case_ok {
				file_passed += 1
				total_passed += 1
			} else {
				file_failed += 1
				total_failed += 1
			}
		}

		log.infof("[html5lib] %-30s %4d / %4d passed (%d failed)", fname, file_passed, len(tests_arr), file_failed)
	}

	log.infof(
		"[html5lib] TOTAL: %d / %d cases passed (%d state runs, %d failed, %d unpaired-surrogate WTF-8 cases verified)",
		total_passed,
		total_cases,
		total_runs,
		total_failed,
		surrogate_cases,
	)
	testing.expect_value(t, total_cases, 6820)
	testing.expect_value(t, total_failed, 0)
}
