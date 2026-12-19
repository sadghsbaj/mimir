package source

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:testing"
import "core:unicode/utf8"
import "mimir:span"

@(test)
test_layouts_and_descriptor_constructors :: proc(t: ^testing.T) {
	testing.expect_value(t, size_of(Source_Descriptor), 12)
	testing.expect_value(t, align_of(Source_Descriptor), 4)
	testing.expect_value(t, size_of(Line_Col), 12)
	testing.expect_value(t, align_of(Line_Col), 4)
	testing.expect_value(t, size_of(Text_Edit), 24)
	testing.expect_value(t, align_of(Text_Edit), 8)
	testing.expect_value(t, size_of(Source_Error), 12)
	testing.expect_value(t, align_of(Source_Error), 4)

	js := descriptor_js()
	testing.expect_value(t, js.language, Language.JavaScript)
	testing.expect_value(t, js.module_kind, Module_Kind.Unambiguous)
	testing.expect_value(t, js.host, Host_Format.None)
	testing.expect_value(t, descriptor_is_ts(js), false)
	testing.expect_value(t, descriptor_is_dts(js), false)
	testing.expect_value(t, descriptor_is_jsx(js), false)
	testing.expect_value(t, descriptor_is_module(js), false)
	testing.expect_value(t, descriptor_is_commonjs(js), false)

	js_mod := descriptor_js(.Module)
	testing.expect_value(t, descriptor_is_module(js_mod), true)
	testing.expect_value(t, descriptor_is_commonjs(js_mod), false)

	js_cjs := descriptor_js(.CommonJS)
	testing.expect_value(t, descriptor_is_module(js_cjs), false)
	testing.expect_value(t, descriptor_is_commonjs(js_cjs), true)

	ts := descriptor_ts()
	testing.expect_value(t, ts.language, Language.TypeScript)
	testing.expect_value(t, ts.module_kind, Module_Kind.Unambiguous)
	testing.expect_value(t, descriptor_is_ts(ts), true)
	testing.expect_value(t, descriptor_is_dts(ts), false)
	testing.expect_value(t, descriptor_is_jsx(ts), false)

	dts := descriptor_dts()
	testing.expect_value(t, dts.language, Language.TypeScript_Definition)
	testing.expect_value(t, dts.module_kind, Module_Kind.Module)
	testing.expect_value(t, descriptor_is_ts(dts), true)
	testing.expect_value(t, descriptor_is_dts(dts), true)
	testing.expect_value(t, descriptor_is_module(dts), true)
}

@(test)
test_descriptor_from_path_matrix :: proc(t: ^testing.T) {
	Case :: struct {
		path:        string,
		ok:          bool,
		lang:        Language,
		module_kind: Module_Kind,
		host:        Host_Format,
		ext:         File_Extension,
		is_ts:       bool,
		is_dts:      bool,
		is_jsx:      bool,
	}

	cases := [?]Case{
		// Core JS/TS/JSX/TSX/SFC extensions
		{"app.js", true, .JavaScript, .Unambiguous, .None, .JS, false, false, false},
		{"src/app.mjs", true, .JavaScript, .Module, .None, .MJS, false, false, false},
		{"C:\\proj\\app.cjs", true, .JavaScript, .CommonJS, .None, .CJS, false, false, false},
		{"ui/Button.jsx", true, .JavaScript, .Unambiguous, .JSX, .JSX, false, false, true},
		{"src/main.ts", true, .TypeScript, .Unambiguous, .None, .TS, true, false, false},
		{"src/main.mts", true, .TypeScript, .Module, .None, .MTS, true, false, false},
		{"src/main.cts", true, .TypeScript, .CommonJS, .None, .CTS, true, false, false},
		{"ui/App.tsx", true, .TypeScript, .Unambiguous, .JSX, .TSX, true, false, true},
		{"src/Page.svelte", true, .JavaScript, .Module, .Svelte, .Svelte, false, false, false},
		{"src/Page.vue", true, .JavaScript, .Module, .Vue, .Vue, false, false, false},
		{"src/pages/index.astro", true, .TypeScript, .Module, .Astro, .Astro, true, false, false},
		// Case-insensitive extension matching
		{"README_MOD.MJS", true, .JavaScript, .Module, .None, .MJS, false, false, false},
		{"types/Index.D.TS", true, .TypeScript_Definition, .Unambiguous, .None, .TS, true, true, false},
		{"src/pages/About.ASTRO", true, .TypeScript, .Module, .Astro, .Astro, true, false, false},
		// Oxc-matching .d.ts / .d.mts / .d.cts / .d.<ext>.ts matrix
		{"index.d.ts", true, .TypeScript_Definition, .Unambiguous, .None, .TS, true, true, false},
		{"dir/sub/index.d.ts", true, .TypeScript_Definition, .Unambiguous, .None, .TS, true, true, false},
		{"foo.d.mts", true, .TypeScript_Definition, .Module, .None, .MTS, true, true, false},
		{"foo.d.cts", true, .TypeScript_Definition, .CommonJS, .None, .CTS, true, true, false},
		{"foo.d.css.ts", true, .TypeScript_Definition, .Unambiguous, .None, .TS, true, true, false},
		{"foo.d.json.mts", true, .TypeScript_Definition, .Module, .None, .MTS, true, true, false},
		{"foo.d.html.cts", true, .TypeScript_Definition, .CommonJS, .None, .CTS, true, true, false},
		// Negative .d.ts edge cases (valid JS/TS files, NOT .d.ts)
		{"d.ts", true, .TypeScript, .Unambiguous, .None, .TS, true, false, false},
		{".d.ts", true, .TypeScript, .Unambiguous, .None, .TS, true, false, false},
		{".d.css.ts", true, .TypeScript, .Unambiguous, .None, .TS, true, false, false},
		{"foo.d..ts", true, .TypeScript, .Unambiguous, .None, .TS, true, false, false},
		{"foo.d.a.b.ts", true, .TypeScript, .Unambiguous, .None, .TS, true, false, false},
		{"foo.d.js", true, .JavaScript, .Unambiguous, .None, .JS, false, false, false},
		{"foo.d.tsx", true, .TypeScript, .Unambiguous, .JSX, .TSX, true, false, true},
		{"a/b.d/foo.ts", true, .TypeScript, .Unambiguous, .None, .TS, true, false, false},
		// Unknown / invalid paths
		{"", false, .JavaScript, .Script, .None, .Unknown, false, false, false},
		{"/", false, .JavaScript, .Script, .None, .Unknown, false, false, false},
		{"Makefile", false, .JavaScript, .Script, .None, .Unknown, false, false, false},
		{".ts", false, .JavaScript, .Script, .None, .Unknown, false, false, false},
		{"foo.", false, .JavaScript, .Script, .None, .Unknown, false, false, false},
		{"package.json", false, .JavaScript, .Script, .None, .Unknown, false, false, false},
		{"styles.css", false, .JavaScript, .Script, .None, .Unknown, false, false, false},
	}

	for c in cases {
		d, ok := descriptor_from_path(c.path)
		testing.expectf(t, ok == c.ok, "path=%q: ok=%v, expected %v", c.path, ok, c.ok)
		if !c.ok {
			continue
		}
		testing.expectf(
			t,
			d.language == c.lang,
			"path=%q: language=%v, expected %v",
			c.path,
			d.language,
			c.lang,
		)
		testing.expectf(
			t,
			d.module_kind == c.module_kind,
			"path=%q: module_kind=%v, expected %v",
			c.path,
			d.module_kind,
			c.module_kind,
		)
		testing.expectf(
			t,
			d.host == c.host,
			"path=%q: host=%v, expected %v",
			c.path,
			d.host,
			c.host,
		)
		testing.expectf(
			t,
			d.extension == c.ext,
			"path=%q: extension=%v, expected %v",
			c.path,
			d.extension,
			c.ext,
		)
		testing.expectf(
			t,
			descriptor_is_ts(d) == c.is_ts,
			"path=%q: is_ts=%v, expected %v",
			c.path,
			descriptor_is_ts(d),
			c.is_ts,
		)
		testing.expectf(
			t,
			descriptor_is_dts(d) == c.is_dts,
			"path=%q: is_dts=%v, expected %v",
			c.path,
			descriptor_is_dts(d),
			c.is_dts,
		)
		testing.expectf(
			t,
			descriptor_is_jsx(d) == c.is_jsx,
			"path=%q: is_jsx=%v, expected %v",
			c.path,
			descriptor_is_jsx(d),
			c.is_jsx,
		)
	}

	// Verify exact Astro descriptor features.
	astro_desc, astro_ok := descriptor_from_path("src/pages/index.astro")
	testing.expect_value(t, astro_ok, true)
	testing.expect_value(
		t,
		astro_desc,
		Source_Descriptor{
			language    = .TypeScript,
			module_kind = .Module,
			host        = .Astro,
			extension   = .Astro,
			features    = {.TypeScript, .Embedded_Script},
		},
	)
}

@(test)
test_line_index_line_breaks_and_text :: proc(t: ^testing.T) {
	li: Line_Index
	defer line_index_destroy(&li)

	// Empty text: always 1 line starting at 0
	testing.expect_value(t, line_index_build(&li, "", .Standard_CRLF, context.allocator), nil)
	testing.expect_value(t, li.built, true)
	testing.expect_value(t, li.is_ascii, true)
	testing.expect_value(t, line_index_line_count(&li), u32(1))
	testing.expect_value(t, line_index_line_of(&li, 0), u32(0))
	testing.expect_value(t, line_index_line_of(&li, 42), u32(0))
	testing.expect_value(t, line_index_offset_to_line_col(&li, "", 0), Line_Col{0, 0, 0})
	txt, ok := line_index_line_text(&li, "", 0)
	testing.expect_value(t, ok, true)
	testing.expect_value(t, txt, "")
	_, ok_oob := line_index_line_text(&li, "", 1)
	testing.expect_value(t, ok_oob, false)

	// Single line without trailing newline (rebuilds cleanly without leaking previous buffer)
	single := "const x = 1;"
	testing.expect_value(t, line_index_build(&li, single, .Standard_CRLF, context.allocator), nil)
	testing.expect_value(t, line_index_line_count(&li), u32(1))
	testing.expect_value(t, line_index_offset_to_line_col(&li, single, 6), Line_Col{0, 6, 6})
	testing.expect_value(t, line_index_offset_to_line_col(&li, single, 999), Line_Col{0, 12, 12})
	txt, ok = line_index_line_text(&li, single, 0)
	testing.expect_value(t, ok, true)
	testing.expect_value(t, txt, single)

	// Trailing newline creates empty trailing line
	trailing := "a\n"
	testing.expect_value(
		t,
		line_index_build(&li, trailing, .Standard_CRLF, context.allocator),
		nil,
	)
	testing.expect_value(t, line_index_line_count(&li), u32(2))
	testing.expect_value(t, line_index_offset_to_line_col(&li, trailing, 1), Line_Col{0, 1, 1})
	testing.expect_value(t, line_index_offset_to_line_col(&li, trailing, 2), Line_Col{1, 0, 0})
	txt, ok = line_index_line_text(&li, trailing, 0)
	testing.expect_value(t, ok, true)
	testing.expect_value(t, txt, "a")
	txt, ok = line_index_line_text(&li, trailing, 1)
	testing.expect_value(t, ok, true)
	testing.expect_value(t, txt, "")

	// Mixed CRLF, consecutive CRLF, lone CR, and mid-CRLF normalization
	// Bytes: a(0) \r(1) \n(2) \r(3) \n(4) b(5) \r(6) c(7) \n(8) d(9)
	mixed := "a\r\n\r\nb\rc\nd"
	testing.expect_value(t, line_index_build(&li, mixed, .Standard_CRLF, context.allocator), nil)
	testing.expect_value(t, line_index_line_count(&li), u32(5))

	// Offset 1 is '\r' of first CRLF -> line 0, col 1
	testing.expect_value(t, line_index_offset_to_line_col(&li, mixed, 1), Line_Col{0, 1, 1})
	// Offset 2 is '\n' of first CRLF -> normalized to '\r' (line 0, col 1)
	testing.expect_value(t, line_index_offset_to_line_col(&li, mixed, 2), Line_Col{0, 1, 1})
	// Offset 3 is '\r' of second CRLF -> line 1, col 0
	testing.expect_value(t, line_index_offset_to_line_col(&li, mixed, 3), Line_Col{1, 0, 0})
	// Offset 4 is '\n' of second CRLF -> normalized to '\r' (line 1, col 0)
	testing.expect_value(t, line_index_offset_to_line_col(&li, mixed, 4), Line_Col{1, 0, 0})
	// Offset 5 is 'b' -> line 2, col 0
	testing.expect_value(t, line_index_offset_to_line_col(&li, mixed, 5), Line_Col{2, 0, 0})
	// Offset 7 is 'c' (after lone '\r') -> line 3, col 0
	testing.expect_value(t, line_index_offset_to_line_col(&li, mixed, 7), Line_Col{3, 0, 0})
	// Offset 9 is 'd' -> line 4, col 0
	testing.expect_value(t, line_index_offset_to_line_col(&li, mixed, 9), Line_Col{4, 0, 0})

	expected_lines := [?]string{"a", "", "b", "c", "d"}
	for exp, idx in expected_lines {
		got, line_ok := line_index_line_text(&li, mixed, u32(idx))
		testing.expect_value(t, line_ok, true)
		testing.expect_value(t, got, exp)
	}
}

@(test)
test_line_index_unicode_roundtrip :: proc(t: ^testing.T) {
	// Line 0: "a£अ🍄z"
	//   'a': 0..1 (1B UTF-8, 1 UTF-16, 1 UTF-32)
	//   '£': 1..3 (2B UTF-8, 1 UTF-16, 1 UTF-32)
	//   'अ': 3..6 (3B UTF-8, 1 UTF-16, 1 UTF-32)
	//   '🍄': 6..10 (4B UTF-8, 2 UTF-16, 1 UTF-32)
	//   'z': 10..11 (1B UTF-8, 1 UTF-16, 1 UTF-32)
	// Line 1 (after \r\n at 11..13): "🍄£"
	//   '🍄': 13..17
	//   '£': 17..19
	text := "a£अ🍄z\r\n🍄£"

	li: Line_Index
	defer line_index_destroy(&li)
	testing.expect_value(t, line_index_build(&li, text, .Standard_CRLF, context.allocator), nil)
	testing.expect_value(t, li.is_ascii, false)
	testing.expect_value(t, line_index_line_count(&li), u32(2))

	Boundary :: struct {
		offset:    u32,
		line:      u32,
		col_utf8:  u32,
		col_utf16: u32,
		col_utf32: u32,
	}

	boundaries := [?]Boundary{
		{0, 0, 0, 0, 0},
		{1, 0, 1, 1, 1},
		{3, 0, 3, 2, 2},
		{6, 0, 6, 3, 3},
		{10, 0, 10, 5, 4},
		{11, 0, 11, 6, 5},
		{13, 1, 0, 0, 0},
		{17, 1, 4, 2, 1},
		{19, 1, 6, 3, 2},
	}

	for b in boundaries {
		lc := line_index_offset_to_line_col(&li, text, b.offset)
		testing.expect_value(t, lc, Line_Col{b.line, b.col_utf8, b.col_utf16})

		off8, ok8 := line_index_line_col_to_offset(&li, text, b.line, b.col_utf8, .Utf8)
		testing.expect_value(t, ok8, true)
		testing.expect_value(t, off8, b.offset)

		off16, ok16 := line_index_line_col_to_offset(&li, text, b.line, b.col_utf16, .Utf16)
		testing.expect_value(t, ok16, true)
		testing.expect_value(t, off16, b.offset)

		off32, ok32 := line_index_line_col_to_offset(&li, text, b.line, b.col_utf32, .Utf32)
		testing.expect_value(t, ok32, true)
		testing.expect_value(t, off32, b.offset)
	}

	// Surrogate-pair midpoint (col_utf16 = 4 falls inside '🍄' at byte 6) clamps to rune start
	mid_off, mid_ok := line_index_line_col_to_offset(&li, text, 0, 4, .Utf16)
	testing.expect_value(t, mid_ok, true)
	testing.expect_value(t, mid_off, u32(6))

	// Past-end columns & out-of-range lines return (0, false)
	_, ok_col8 := line_index_line_col_to_offset(&li, text, 0, 12, .Utf8)
	testing.expect_value(t, ok_col8, false)
	_, ok_col16 := line_index_line_col_to_offset(&li, text, 0, 7, .Utf16)
	testing.expect_value(t, ok_col16, false)
	_, ok_col32 := line_index_line_col_to_offset(&li, text, 0, 6, .Utf32)
	testing.expect_value(t, ok_col32, false)
	_, ok_line := line_index_line_col_to_offset(&li, text, 2, 0, .Utf16)
	testing.expect_value(t, ok_line, false)
}

@(test)
test_line_index_ecmascript_ls_ps :: proc(t: ^testing.T) {
	// U+2028 (LS) and U+2029 (PS) are line terminators only in .ECMAScript_All mode.
	text := "a\u2028b\u2029c"

	li: Line_Index
	defer line_index_destroy(&li)

	testing.expect_value(t, line_index_build(&li, text, .Standard_CRLF, context.allocator), nil)
	testing.expect_value(t, line_index_line_count(&li), u32(1))
	t0, ok0 := line_index_line_text(&li, text, 0)
	testing.expect_value(t, ok0, true)
	testing.expect_value(t, t0, text)

	testing.expect_value(t, line_index_build(&li, text, .ECMAScript_All, context.allocator), nil)
	testing.expect_value(t, li.is_ascii, false)
	testing.expect_value(t, line_index_line_count(&li), u32(3))

	// 'a'(0), LS(1..4), 'b'(4), PS(5..8), 'c'(8)
	testing.expect_value(t, line_index_offset_to_line_col(&li, text, 0), Line_Col{0, 0, 0})
	testing.expect_value(t, line_index_offset_to_line_col(&li, text, 1), Line_Col{0, 1, 1})
	testing.expect_value(t, line_index_offset_to_line_col(&li, text, 4), Line_Col{1, 0, 0})
	testing.expect_value(t, line_index_offset_to_line_col(&li, text, 8), Line_Col{2, 0, 0})

	for exp, idx in ([?]string{"a", "b", "c"}) {
		got, ok := line_index_line_text(&li, text, u32(idx))
		testing.expect_value(t, ok, true)
		testing.expect_value(t, got, exp)
	}

	off, ok := line_index_line_col_to_offset(&li, text, 2, 1, .Utf16)
	testing.expect_value(t, ok, true)
	testing.expect_value(t, off, u32(9))
}

@(test)
test_source_file_scan_fallback_matches_line_index :: proc(t: ^testing.T) {
	text := "let £ = 1;\r\nconst 🍄 = 'अ';\r\n\r\nfoo\rbar\n"
	desc := descriptor_ts()
	desc.base_offset = 64

	sf_scan, err1 := from_string(span.Source_Id(0), "a.ts", text, desc)
	testing.expect_value(t, err1, nil)
	defer destroy(&sf_scan)

	sf_indexed, err2 := from_string(span.Source_Id(1), "a.ts", text, desc)
	testing.expect_value(t, err2, nil)
	defer destroy(&sf_indexed)
	testing.expect_value(t, line_index_ensure(&sf_indexed, context.allocator), nil)

	// Verify line_of and offset_to_line_col match identically at every single byte offset (plus OOB)
	for local: u32 = 0; local <= u32(len(text)) + 2; local += 1 {
		host := desc.base_offset + local
		testing.expect_value(t, line_of(&sf_scan, host), line_of(&sf_indexed, host))
		testing.expect_value(
			t,
			offset_to_line_col(&sf_scan, host),
			offset_to_line_col(&sf_indexed, host),
		)
	}

	// Verify line_col_to_offset matches identically across all lines, columns, and encodings
	line_count := line_index_line_count(&sf_indexed.line_index)
	for line: u32 = 0; line <= line_count; line += 1 {
		for col: u32 = 0; col <= 16; col += 1 {
			for enc in Position_Encoding {
				o1, ok1 := line_col_to_offset(&sf_scan, line, col, enc)
				o2, ok2 := line_col_to_offset(&sf_indexed, line, col, enc)
				testing.expect_value(t, ok1, ok2)
				testing.expect_value(t, o1, o2)
			}
		}
	}

	// Verify every UTF-8 rune boundary round-trips via both scan and indexed paths
	pos := 0
	for pos <= len(text) {
		host := desc.base_offset + u32(pos)
		if !(pos > 0 && pos < len(text) && text[pos] == '\n' && text[pos - 1] == '\r') {
			lc := offset_to_line_col(&sf_indexed, host)
			back16, ok16 := line_col_to_offset(&sf_indexed, lc.line, lc.col_utf16, .Utf16)
			testing.expect_value(t, ok16, true)
			testing.expect_value(t, back16, host)

			back8, ok8 := line_col_to_offset(&sf_scan, lc.line, lc.col_utf8, .Utf8)
			testing.expect_value(t, ok8, true)
			testing.expect_value(t, back8, host)
		}
		if pos == len(text) {
			break
		}
		_, width := utf8.decode_rune_in_string(text[pos:])
		pos += max(width, 1)
	}
}

@(test)
test_source_file_from_string_zero_alloc_and_bom :: proc(t: ^testing.T) {
	bom_text := "\xEF\xBB\xBFconst x = 1;"
	plain_text := "const x = 1;"

	prev := context.allocator
	context.allocator = runtime.panic_allocator()

	sf_bom, err_bom := from_string(span.Source_Id(0), "bom.ts", bom_text, descriptor_ts())
	sf_plain, err_plain := from_string(span.Source_Id(1), "plain.ts", plain_text, descriptor_ts())
	sf_short, err_short := from_string(span.Source_Id(2), "short.js", "\xEF\xBB", descriptor_js())

	h1 := content_hash(&sf_plain)
	h2 := content_hash(&sf_plain)
	h_bom := content_hash(&sf_bom)

	// Zero-alloc scan queries under panic_allocator
	line0 := line_of(&sf_plain, 6)
	lc := offset_to_line_col(&sf_plain, 6)
	off, off_ok := line_col_to_offset(&sf_plain, 0, 6, .Utf16)
	sub, sub_ok := slice(&sf_plain, span.from_bounds(6, 7))
	destroy(&sf_bom)
	destroy(&sf_plain)
	destroy(&sf_short)

	context.allocator = prev

	testing.expect_value(t, err_bom, nil)
	testing.expect_value(t, err_plain, nil)
	testing.expect_value(t, err_short, nil)
	testing.expect_value(t, h1, h2)
	testing.expect(t, h1 != h_bom, "BOM prefix must change content_hash")
	testing.expect_value(t, line0, u32(0))
	testing.expect_value(t, lc, Line_Col{0, 6, 6})
	testing.expect_value(t, off_ok, true)
	testing.expect_value(t, off, u32(6))
	testing.expect_value(t, sub_ok, true)
	testing.expect_value(t, sub, "x")

	// Verify BOM flag and lazy cache flag transitions explicitly
	sf_check, err_check := from_string(span.Source_Id(3), "bom.ts", bom_text, descriptor_ts())
	testing.expect_value(t, err_check, nil)
	testing.expect_value(t, sf_check.has_bom, true)
	testing.expect_value(t, sf_check.text, bom_text)
	testing.expect_value(t, sf_check.has_content_hash, false)
	testing.expect_value(t, content_hash(&sf_check), h_bom)
	testing.expect_value(t, sf_check.has_content_hash, true)
	destroy(&sf_check)

	sf_nobom, _ := from_string(span.Source_Id(4), "short.js", "\xEF\xBB", descriptor_js())
	testing.expect_value(t, sf_nobom.has_bom, false)
	destroy(&sf_nobom)
}

@(test)
test_source_file_load_file_and_embedded_slice :: proc(t: ^testing.T) {
	// Write a temporary .ts file with UTF-8 BOM under /tmp and clean up via defer
	tmp_path := fmt.aprintf("/tmp/mimir_source_test_%d.ts", os.get_pid())
	defer delete(tmp_path)

	content := "\xEF\xBB\xBFexport const answer: number = 42;\n"
	write_err := os.write_entire_file(tmp_path, content)
	testing.expect_value(t, write_err, nil)
	defer os.remove(tmp_path)

	sf, load_err := load_file(span.Source_Id(7), tmp_path, context.allocator)
	testing.expect_value(t, load_err, nil)
	defer destroy(&sf)

	testing.expect_value(t, sf.id, span.Source_Id(7))
	testing.expect_value(t, sf.path, tmp_path)
	testing.expect_value(t, sf.text, content)
	testing.expect_value(t, sf.has_bom, true)
	testing.expect_value(t, sf.owns_text, true)
	testing.expect_value(t, sf.owns_path, true)
	testing.expect_value(t, sf.desc.language, Language.TypeScript)
	testing.expect_value(t, sf.desc.extension, File_Extension.TS)

	// Override descriptor on load_file
	override_desc := descriptor_dts(.Module)
	sf_over, over_err := load_file(span.Source_Id(8), tmp_path, context.allocator, override_desc)
	testing.expect_value(t, over_err, nil)
	defer destroy(&sf_over)
	testing.expect_value(t, descriptor_is_dts(sf_over.desc), true)
	testing.expect_value(t, descriptor_is_module(sf_over.desc), true)

	// Nonexistent file returns os.Error cleanly with zero leaks
	_, missing_err := load_file(
		span.Source_Id(9),
		"/tmp/mimir_definitely_does_not_exist_987654.ts",
		context.allocator,
	)
	testing.expect(t, missing_err != nil, "loading nonexistent file must return an error")
	_, is_os_err := missing_err.(os.Error)
	testing.expect_value(t, is_os_err, true)

	// Embedded Svelte script with base_offset > 0
	svelte_desc := descriptor_ts(.Module)
	svelte_desc.host = .Svelte
	svelte_desc.features += {.Embedded_Script, .Svelte_Runes}
	svelte_desc.base_offset = 100

	script_body := "let count = $state(0);"
	sf_emb, emb_err := from_string(span.Source_Id(10), "Counter.svelte", script_body, svelte_desc)
	testing.expect_value(t, emb_err, nil)
	defer destroy(&sf_emb)

	// Valid host span [104, 109) -> "count"
	s, ok := slice(&sf_emb, span.from_bounds(104, 109))
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "count")

	// Underflow span [0, 5) must fail cleanly without OOB panic
	s_uf, ok_uf := slice(&sf_emb, span.from_bounds(0, 5))
	testing.expect_value(t, ok_uf, false)
	testing.expect_value(t, s_uf, "")

	// Out-of-bounds span past end must fail cleanly
	s_oob, ok_oob := slice(&sf_emb, span.from_bounds(100, 150))
	testing.expect_value(t, ok_oob, false)
	testing.expect_value(t, s_oob, "")

	// SPAN_NONE must fail cleanly
	s_none, ok_none := slice(&sf_emb, span.SPAN_NONE)
	testing.expect_value(t, ok_none, false)
	testing.expect_value(t, s_none, "")

	// line_index_ensure idempotency + mode switch rebuild without leaks
	testing.expect_value(t, line_index_ensure(&sf_emb, context.allocator, .Standard_CRLF), nil)
	ptr_first := raw_data(sf_emb.line_index.line_starts)
	testing.expect_value(t, line_index_ensure(&sf_emb, context.allocator, .Standard_CRLF), nil)
	testing.expect_value(t, raw_data(sf_emb.line_index.line_starts), ptr_first)
	testing.expect_value(t, line_index_ensure(&sf_emb, context.allocator, .ECMAScript_All), nil)
	testing.expect_value(t, sf_emb.line_index.mode, Line_Break_Mode.ECMAScript_All)
}

@(test)
test_has_blank_line_between :: proc(t: ^testing.T) {
	Case :: struct {
		text:     string,
		expected: bool,
	}

	cases := [?]Case{
		{"", false},
		{"   \t  ", false},
		{"\n", false},
		{"\r\n", false},
		{"\r", false},
		{"\u2028", false},
		{"\u2029", false},
		{"  \n  ", false},
		{"  \r\n  ", false},
		{"\n\n", true},
		{"\r\n\r\n", true},
		{"\n  \t \n", true},
		{"\r\n   \r\n", true},
		{"\r\r", true},
		{"\u2028\n", true},
		{"\u2029\r\n", true},
	}

	for c in cases {
		sf, err := from_string(span.Source_Id(0), "a.js", c.text, descriptor_js())
		testing.expect_value(t, err, nil)
		got := has_blank_line_between(&sf, 0, u32(len(c.text)))
		testing.expectf(
			t,
			got == c.expected,
			"text=%q: got %v, expected %v",
			c.text,
			got,
			c.expected,
		)
		destroy(&sf)
	}

	// Verify base_offset handling on embedded section
	desc := descriptor_ts()
	desc.base_offset = 50
	sf, _ := from_string(span.Source_Id(1), "App.svelte", "a\n\nb\nc", desc)
	defer destroy(&sf)

	// Between 'a' (50..51) and 'b' (53..54): gap [51, 53) is "\n\n" -> true
	testing.expect_value(t, has_blank_line_between(&sf, 51, 53), true)
	// Between 'b' (53..54) and 'c' (55..56): gap [54, 55) is "\n" -> false
	testing.expect_value(t, has_blank_line_between(&sf, 54, 55), false)
	// Underflow and inverted ranges -> false
	testing.expect_value(t, has_blank_line_between(&sf, 10, 53), false)
	testing.expect_value(t, has_blank_line_between(&sf, 53, 51), false)
}

@(test)
test_text_edits_and_apply_edits :: proc(t: ^testing.T) {
	// Empty edits: clones input so caller owns returned string uniformly
	src := "const x = 1;"
	empty_res, empty_err := apply_edits(src, nil, context.allocator)
	testing.expect_value(t, empty_err, nil)
	testing.expect_value(t, empty_res, src)
	testing.expect(
		t,
		raw_data(empty_res) != raw_data(src),
		"empty edits must clone non-empty input for uniform ownership",
	)
	delete(empty_res)

	// Pure insertion (start == end) at start, middle, and end
	ins_edits := [?]Text_Edit{
		{replacement = "/*hdr*/ ", span = span.empty_at(0)},
		{replacement = ": number", span = span.empty_at(7)},
		{replacement = " // end", span = span.empty_at(u32(len(src)))},
	}
	ins_res, ins_err := apply_edits(src, ins_edits[:], context.allocator)
	testing.expect_value(t, ins_err, nil)
	testing.expect_value(t, ins_res, "/*hdr*/ const x: number = 1; // end")
	delete(ins_res)

	// Pure deletion (partial and full-string deletion)
	del_edits := [?]Text_Edit{
		{replacement = "", span = span.from_bounds(0, 6)},
		{replacement = "", span = span.from_bounds(11, 12)},
	}
	del_res, del_err := apply_edits(src, del_edits[:], context.allocator)
	testing.expect_value(t, del_err, nil)
	testing.expect_value(t, del_res, "x = 1")
	delete(del_res)

	full_del := [?]Text_Edit{{replacement = "", span = span.from_bounds(0, u32(len(src)))}}
	full_del_res, full_del_err := apply_edits(src, full_del[:], context.allocator)
	testing.expect_value(t, full_del_err, nil)
	testing.expect_value(t, full_del_res, "")
	delete(full_del_res)

	// Multi-edit replacement + adjacent non-overlapping edits + insert adjacent to replace
	multi := "let a = b + c;"
	multi_edits := [?]Text_Edit{
		{replacement = "const", span = span.from_bounds(0, 3)},
		{replacement = "(", span = span.empty_at(8)},
		{replacement = "x", span = span.from_bounds(8, 9)},
		{replacement = "y", span = span.from_bounds(12, 13)},
		{replacement = ")", span = span.empty_at(13)},
	}
	multi_res, multi_err := apply_edits(multi, multi_edits[:], context.allocator)
	testing.expect_value(t, multi_err, nil)
	testing.expect_value(t, multi_res, "const a = (x + y);")
	delete(multi_res)

	// base_offset > 0 (embedded section edits in host coordinates)
	base :: u32(200)
	emb_src := "const n: number = 1;"
	emb_edits := [?]Text_Edit{
		{replacement = "", span = span.from_bounds(base + 7, base + 15)},
		{replacement = "2", span = span.from_bounds(base + 18, base + 19)},
	}
	emb_res, emb_err := apply_edits(emb_src, emb_edits[:], context.allocator, base)
	testing.expect_value(t, emb_err, nil)
	testing.expect_value(t, emb_res, "const n = 2;")
	delete(emb_res)

	// Validation error matrix
	// 1. Invalid_Span: SPAN_NONE and inverted span
	bad_none := [?]Text_Edit{{replacement = "x", span = span.SPAN_NONE}}
	testing.expect_value(
		t,
		edits_are_valid(u32(len(src)), bad_none[:]),
		Edit_Validation_Error.Invalid_Span,
	)
	_, err_none := apply_edits(src, bad_none[:], context.allocator)
	testing.expect_value(t, err_none, Edit_Error(Edit_Validation_Error.Invalid_Span))

	bad_inv := [?]Text_Edit{{replacement = "x", span = span.from_bounds(5, 3)}}
	testing.expect_value(
		t,
		edits_are_valid(u32(len(src)), bad_inv[:]),
		Edit_Validation_Error.Invalid_Span,
	)

	// 2. Out_Of_Bounds: end > len(text) and start < base_offset
	bad_oob := [?]Text_Edit{{replacement = "x", span = span.from_bounds(0, u32(len(src)) + 1)}}
	testing.expect_value(
		t,
		edits_are_valid(u32(len(src)), bad_oob[:]),
		Edit_Validation_Error.Out_Of_Bounds,
	)
	_, err_oob := apply_edits(src, bad_oob[:], context.allocator)
	testing.expect_value(t, err_oob, Edit_Error(Edit_Validation_Error.Out_Of_Bounds))

	bad_uf := [?]Text_Edit{{replacement = "x", span = span.from_bounds(199, 202)}}
	testing.expect_value(
		t,
		edits_are_valid(u32(len(emb_src)), bad_uf[:], base),
		Edit_Validation_Error.Out_Of_Bounds,
	)

	// 3. Unsorted_Or_Overlapping: unsorted, partial overlap, duplicate zero-width insertion
	bad_unsorted := [?]Text_Edit{
		{replacement = "b", span = span.from_bounds(6, 7)},
		{replacement = "a", span = span.from_bounds(0, 5)},
	}
	testing.expect_value(
		t,
		edits_are_valid(u32(len(src)), bad_unsorted[:]),
		Edit_Validation_Error.Unsorted_Or_Overlapping,
	)

	bad_overlap := [?]Text_Edit{
		{replacement = "a", span = span.from_bounds(0, 6)},
		{replacement = "b", span = span.from_bounds(5, 8)},
	}
	testing.expect_value(
		t,
		edits_are_valid(u32(len(src)), bad_overlap[:]),
		Edit_Validation_Error.Unsorted_Or_Overlapping,
	)

	bad_dup_zero := [?]Text_Edit{
		{replacement = "a", span = span.empty_at(5)},
		{replacement = "b", span = span.empty_at(5)},
	}
	testing.expect_value(
		t,
		edits_are_valid(u32(len(src)), bad_dup_zero[:]),
		Edit_Validation_Error.Unsorted_Or_Overlapping,
	)
	_, err_dup := apply_edits(src, bad_dup_zero[:], context.allocator)
	testing.expect_value(t, err_dup, Edit_Error(Edit_Validation_Error.Unsorted_Or_Overlapping))
}

// Pure scalar reference implementation of line_index_build for parity testing against SIMD paths.
@(private = "file")
scalar_ref_line_starts :: proc(
	text: string,
	mode: Line_Break_Mode,
	allocator := context.allocator,
) -> (
	starts: [dynamic]u32,
	is_ascii: bool,
) {
	starts = make([dynamic]u32, 0, 16, allocator)
	append(&starts, u32(0))
	bytes := transmute([]u8)text
	n := len(bytes)
	or_bits: u8 = 0
	i := 0
	for i < n {
		b := bytes[i]
		or_bits |= b
		if b == '\n' {
			i += 1
			append(&starts, u32(i))
		} else if b == '\r' {
			if i + 1 < n && bytes[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
			append(&starts, u32(i))
		} else if mode == .ECMAScript_All &&
			b == 0xE2 &&
			i + 2 < n &&
			bytes[i + 1] == 0x80 &&
			(bytes[i + 2] == 0xA8 || bytes[i + 2] == 0xA9) {
			or_bits |= bytes[i + 1] | bytes[i + 2]
			i += 3
			append(&starts, u32(i))
		} else {
			i += 1
		}
	}
	return starts, (or_bits & 0x80) == 0
}

@(private = "file")
scalar_ref_has_blank_line :: proc(text: string) -> bool {
	bytes := transmute([]u8)text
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

@(private = "file")
expect_line_index_matches_scalar :: proc(
	t: ^testing.T,
	text: string,
	mode: Line_Break_Mode,
	label: string,
) {
	li: Line_Index
	defer line_index_destroy(&li)
	err := line_index_build(&li, text, mode, context.allocator)
	testing.expect_value(t, err, nil)

	ref_starts, ref_ascii := scalar_ref_line_starts(text, mode, context.allocator)
	defer delete(ref_starts)

	testing.expectf(
		t,
		li.is_ascii == ref_ascii,
		"%s (mode=%v, len=%d): is_ascii=%v, expected %v",
		label,
		mode,
		len(text),
		li.is_ascii,
		ref_ascii,
	)
	testing.expectf(
		t,
		len(li.line_starts) == len(ref_starts),
		"%s (mode=%v, len=%d): line_count=%d, expected %d",
		label,
		mode,
		len(text),
		len(li.line_starts),
		len(ref_starts),
	)
	if len(li.line_starts) == len(ref_starts) {
		for exp, idx in ref_starts {
			testing.expectf(
				t,
				li.line_starts[idx] == exp,
				"%s (mode=%v, len=%d): line_starts[%d]=%d, expected %d",
				label,
				mode,
				len(text),
				idx,
				li.line_starts[idx],
				exp,
			)
		}
	}
}

@(test)
test_line_index_simd_chunk_boundaries :: proc(t: ^testing.T) {
	modes := [?]Line_Break_Mode{.Standard_CRLF, .ECMAScript_All}

	// 1. Cross-chunk CRLF: '\r' at 15 + '\n' at 16 (16B boundary) and 63 + 64 (64B boundary)
	for boundary in ([?]int{15, 63}) {
		buf := make([]u8, boundary + 20)
		defer delete(buf)
		for idx in 0 ..< len(buf) {
			buf[idx] = 'x'
		}
		buf[boundary] = '\r'
		buf[boundary + 1] = '\n'
		text := string(buf)
		for mode in modes {
			expect_line_index_matches_scalar(t, text, mode, "cross_chunk_crlf")
		}

		// Exact-end cross-chunk CRLF (no trailing bytes after '\n')
		exact_text := string(buf[:boundary + 2])
		for mode in modes {
			expect_line_index_matches_scalar(t, exact_text, mode, "cross_chunk_crlf_exact_end")
		}

		// Verify scan fallbacks + has_blank_line_between agree at every offset across CRLF boundary
		sf_scan, _ := from_string(span.Source_Id(0), "b.ts", text, descriptor_ts())
		defer destroy(&sf_scan)
		sf_idx, _ := from_string(span.Source_Id(1), "b.ts", text, descriptor_ts())
		defer destroy(&sf_idx)
		testing.expect_value(t, line_index_ensure(&sf_idx, context.allocator), nil)

		testing.expect_value(t, has_blank_line_between(&sf_scan, 0, u32(len(text))), false)
		for off: u32 = 0; off <= u32(len(text)); off += 1 {
			testing.expect_value(t, line_of(&sf_scan, off), line_of(&sf_idx, off))
			testing.expect_value(
				t,
				offset_to_line_col(&sf_scan, off),
				offset_to_line_col(&sf_idx, off),
			)
		}
		for line: u32 = 0; line < 2; line += 1 {
			o1, ok1 := line_col_to_offset(&sf_scan, line, 0, .Utf16)
			o2, ok2 := line_col_to_offset(&sf_idx, line, 0, .Utf16)
			testing.expect_value(t, ok1, ok2)
			testing.expect_value(t, o1, o2)
		}

		// 2. Lone '\r' at chunk end (15 or 63) followed by 'a' at 16 or 64
		buf[boundary + 1] = 'a'
		lone_text := string(buf)
		for mode in modes {
			expect_line_index_matches_scalar(t, lone_text, mode, "lone_cr_at_chunk_end")
		}
	}

	// 3. U+2028 (LS: E2 80 A8) and U+2029 (PS: E2 80 A9) starting at offsets 14, 15, 16, 62, 63, 64
	sep_bytes := [?][3]u8{{0xE2, 0x80, 0xA8}, {0xE2, 0x80, 0xA9}}
	for sep in sep_bytes {
		for start_off in ([?]int{14, 15, 16, 62, 63, 64}) {
			buf := make([]u8, start_off + 20)
			defer delete(buf)
			for idx in 0 ..< len(buf) {
				buf[idx] = 'a'
			}
			buf[start_off] = sep[0]
			buf[start_off + 1] = sep[1]
			buf[start_off + 2] = sep[2]
			text := string(buf)

			for mode in modes {
				expect_line_index_matches_scalar(t, text, mode, "cross_chunk_ls_ps")
			}

			// Also test exact-end right after the 3-byte separator
			exact := string(buf[:start_off + 3])
			for mode in modes {
				expect_line_index_matches_scalar(t, exact, mode, "cross_chunk_ls_ps_exact_end")
			}

			// Verify has_blank_line_between: single LS/PS -> false; LS/PS + '\n' -> true
			sf1, _ := from_string(span.Source_Id(0), "ls.js", text, descriptor_js())
			testing.expect_value(t, has_blank_line_between(&sf1, 0, u32(len(text))), false)
			destroy(&sf1)

			buf[start_off + 3] = '\n'
			sf2, _ := from_string(span.Source_Id(1), "ls2.js", string(buf), descriptor_js())
			testing.expect_value(t, has_blank_line_between(&sf2, 0, u32(len(buf))), true)
			destroy(&sf2)
		}
	}

	// 4. Non-ASCII byte (0xC3) at offsets 0, 15, 16, 63, 64, and final tail byte (len - 1)
	buf_len :: 75
	buf := make([]u8, buf_len)
	defer delete(buf)
	for pos in ([?]int{0, 15, 16, 63, 64, buf_len - 1}) {
		for idx in 0 ..< buf_len {
			buf[idx] = 'z'
		}
		// Pure ASCII baseline first
		for mode in modes {
			li: Line_Index
			testing.expect_value(t, line_index_build(&li, string(buf), mode, context.allocator), nil)
			testing.expect_value(t, li.is_ascii, true)
			line_index_destroy(&li)
		}
		// Insert single 0xC3 at target offset
		buf[pos] = 0xC3
		for mode in modes {
			li: Line_Index
			testing.expect_value(t, line_index_build(&li, string(buf), mode, context.allocator), nil)
			testing.expectf(
				t,
				!li.is_ascii,
				"0xC3 at offset %d (mode=%v): expected is_ascii=false",
				pos,
				mode,
			)
			line_index_destroy(&li)
		}
	}
}

@(test)
test_line_index_simd_length_sweep_and_growth :: proc(t: ^testing.T) {
	// Deterministic pattern mixing \n, \r\n, lone \r, U+2028, U+2029, non-ASCII UTF-8, and ASCII
	pattern := "a\nb\r\nc\rd\u2028e\u2029f£🍄g\r\n\r\nh\r\ni\n"
	full := make([dynamic]u8, 0, 160)
	defer delete(full)
	for len(full) < 140 {
		append(&full, ..transmute([]u8)pattern)
	}

	modes := [?]Line_Break_Mode{.Standard_CRLF, .ECMAScript_All}

	// Sweep every prefix length 0..=135 (covers scalar tail, 16B, and 64B SIMD boundaries)
	for length in 0 ..= 135 {
		sub := string(full[:length])
		for mode in modes {
			expect_line_index_matches_scalar(t, sub, mode, "length_sweep")
		}

		// Also verify has_blank_line_between against scalar reference for every prefix
		sf, err := from_string(span.Source_Id(0), "sweep.ts", sub, descriptor_ts())
		testing.expect_value(t, err, nil)
		got_blank := has_blank_line_between(&sf, 0, u32(len(sub)))
		exp_blank := scalar_ref_has_blank_line(sub)
		testing.expectf(
			t,
			got_blank == exp_blank,
			"sweep len=%d: has_blank_line_between=%v, expected %v",
			length,
			got_blank,
			exp_blank,
		)
		destroy(&sf)
	}

	// Dense-newline growth stress test (exceeds initial_cap heuristic n/48 + 16 multiple times)
	dense := make([]u8, 512)
	defer delete(dense)
	for idx in 0 ..< len(dense) {
		switch idx % 5 {
		case 0:
			dense[idx] = '\n'
		case 1:
			dense[idx] = '\r'
		case 2:
			dense[idx] = '\n'
		case 3:
			dense[idx] = '\r'
		case 4:
			dense[idx] = 'x'
		}
	}
	for mode in modes {
		expect_line_index_matches_scalar(t, string(dense), mode, "dense_growth_stress")
	}
}
