#+vet explicit-allocators
package lint_typos

import "base:runtime"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import "mimir:span"

@(test)
test_dictionary_invariants :: proc(t: ^testing.T) {
	testing.expect(t, TYPO_DICT_COUNT >= 1200, "dictionary should contain at least 1,200 vetted entries")
	testing.expect_value(t, len(TYPO_DICT), TYPO_DICT_COUNT)
	testing.expect(t, MIN_TYPO_LEN >= 4, "minimum typo key length must be >= 4 to prevent acronym FPs")

	// 1. Strictly sorted ascending, zero duplicates, lowercase ASCII [a-z], wrong != right.
	for i in 0 ..< TYPO_DICT_COUNT {
		entry := TYPO_DICT[i]
		testing.expect(t, len(entry.wrong) >= MIN_TYPO_LEN && len(entry.wrong) <= MAX_TYPO_LEN, "key length within bounds")
		testing.expect(t, len(entry.right) > 0, "replacement must be non-empty")
		testing.expect(t, entry.wrong != entry.right, "typo key must differ from replacement")

		for j in 0 ..< len(entry.wrong) {
			b := entry.wrong[j]
			testing.expect(t, b >= 'a' && b <= 'z', "typo key must be lowercase ASCII a-z")
		}
		for j in 0 ..< len(entry.right) {
			b := entry.right[j]
			testing.expect(t, b >= 'a' && b <= 'z', "replacement must be lowercase ASCII a-z")
		}

		if i > 0 {
			testing.expect(t, TYPO_DICT[i - 1].wrong < entry.wrong, "TYPO_DICT must be strictly sorted ascending")
		}

		// Every dictionary entry must round-trip through TWO_CHAR_INDEX + lookup_typo.
		corr, found := lookup_typo(entry.wrong)
		testing.expect(t, found, "entry must be discoverable via lookup_typo")
		testing.expect_value(t, corr, entry.right)
	}

	// 2. Verify TWO_CHAR_INDEX partitions TYPO_DICT cleanly.
	total_indexed := 0
	for b in 0 ..< 676 {
		r := TWO_CHAR_INDEX[b]
		testing.expect(t, r.start <= r.end && int(r.end) <= TYPO_DICT_COUNT, "valid bucket bounds")
		c0 := u8('a' + b / 26)
		c1 := u8('a' + b % 26)
		for k in int(r.start) ..< int(r.end) {
			w := TYPO_DICT[k].wrong
			testing.expect(t, w[0] == c0 && w[1] == c1, "entry prefix must match TWO_CHAR_INDEX bucket")
		}
		total_indexed += int(r.end - r.start)
	}
	testing.expect_value(t, total_indexed, TYPO_DICT_COUNT)

	// 3. Strictly banned UK / technical / abbreviation / foreign / valid English words MUST NOT exist.
	banned := []string{
		"referer", "colour", "behaviour", "cancelled", "initialise", "optimise", "serialise",
		"grey", "centre", "licence", "catalogue", "analyse", "modelling", "labelled",
		"params", "param", "alloc", "deinit", "init", "impl", "svelte", "astro", "mimir",
		"deprecated", "depreciated", "wether", "creat", "umount", "strtok", "memcpy",
		"oklch", "rgba", "hsla", "numer", "complies", "manger", "waring", "teh", "fo",
		"ba", "nd", "nicht", "oder", "avec", "para", "ture", "strat", "handel", "becaus",
	}
	for word in banned {
		_, found := lookup_typo(word)
		testing.expectf(t, !found, "banned/valid word %q must NOT be flagged as a typo", word)
	}

	// 4. High-value real programming & documentation typos MUST exist.
	must_catch := [][2]string{
		{"lenght", "length"},
		{"recieve", "receive"},
		{"occured", "occurred"},
		{"seperate", "separate"},
		{"definately", "definitely"},
		{"accomodate", "accommodate"},
		{"algoritm", "algorithm"},
		{"asyncronous", "asynchronous"},
		{"avaliable", "available"},
		{"calback", "callback"},
		{"compatability", "compatibility"},
		{"constuctor", "constructor"},
		{"defualt", "default"},
		{"depedency", "dependency"},
		{"depricated", "deprecated"},
		{"docuemnt", "document"},
		{"enviroment", "environment"},
		{"fucntion", "function"},
		{"heirarchy", "hierarchy"},
		{"identifer", "identifier"},
		{"implemet", "implement"},
		{"initalize", "initialize"},
		{"inteface", "interface"},
		{"mismtach", "mismatch"},
		{"neccessary", "necessary"},
		{"occurence", "occurrence"},
		{"paramter", "parameter"},
		{"peformance", "performance"},
		{"poitner", "pointer"},
		{"proccess", "process"},
		{"propery", "property"},
		{"reciever", "receiver"},
		{"refrence", "reference"},
		{"reqeust", "request"},
		{"resposne", "response"},
		{"reutrn", "return"},
		{"seperator", "separator"},
		{"serailize", "serialize"},
		{"statment", "statement"},
		{"stirng", "string"},
		{"stucture", "structure"},
		{"succesful", "successful"},
		{"syncronize", "synchronize"},
		{"temaplte", "template"},
		{"threshhold", "threshold"},
		{"timout", "timeout"},
		{"undefiend", "undefined"},
		{"unkown", "unknown"},
		{"unnecesary", "unnecessary"},
		{"udpate", "update"},
		{"valdiate", "validate"},
		{"varaible", "variable"},
		{"verison", "version"},
		{"visibilty", "visibility"},
		{"widht", "width"},
		{"wihtout", "without"},
		{"workpsace", "workspace"},
		{"yeild", "yield"},
	}
	for pair in must_catch {
		corr, found := lookup_typo(pair[0])
		testing.expectf(t, found, "expected %q to be in dictionary", pair[0])
		testing.expect_value(t, corr, pair[1])
	}
}

@(test)
test_apply_case_like :: proc(t: ^testing.T) {
	buf: [64]u8 = ---
	testing.expect_value(t, apply_case_like("lenght", "length", buf[:]), "length")
	testing.expect_value(t, apply_case_like("Lenght", "length", buf[:]), "Length")
	testing.expect_value(t, apply_case_like("LENGHT", "length", buf[:]), "LENGTH")
	testing.expect_value(t, apply_case_like("rEcIeVe", "receive", buf[:]), "receive")

	// Tiny buffer must safely fall back without OOB.
	tiny: [2]u8 = ---
	testing.expect_value(t, apply_case_like("LENGHT", "length", tiny[:]), "length")
}

@(test)
test_identifier_splitting_and_spans :: proc(t: ^testing.T) {
	src := "const getLenghtValue = MAX_LENGHT + recieve_data + XMLHttpReciever + parseHTMLDocuemnt;"
	sf, sf_err := source.from_string(span.Source_Id(1), "test.ts", src, {})
	testing.expect(t, sf_err == nil, "from_string should succeed")

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), diag.bag_init(&diag.Diag_Bag{}, {}, context.allocator))
	defer diag.bag_destroy(&bag)

	lint_typos(src, .TS, &sf, DEFAULT_TYPOS_OPTIONS, &bag, nil, context.allocator)
	testing.expect_value(t, len(bag.items), 5)

	expected := [5][2]string{
		{"Lenght", "Length"},
		{"LENGHT", "LENGTH"},
		{"recieve", "receive"},
		{"Reciever", "Receiver"},
		{"Docuemnt", "Document"},
	}

	edits: [5]source.Text_Edit = ---
	for i in 0 ..< 5 {
		d := &bag.items[i]
		testing.expect_value(t, d.code, DIAG_X_LINT_TYPOS)
		testing.expect_value(t, d.severity, diag.Severity.Warning)
		testing.expect_value(t, d.tag, TYPOS_RULE_TAG)
		testing.expect_value(t, d.found, expected[i][0])
		testing.expect_value(t, d.expected, expected[i][1])

		sliced, slice_ok := source.slice(&sf, d.span)
		testing.expect(t, slice_ok, "span slice must be valid")
		testing.expect_value(t, sliced, expected[i][0])

		safety, has_fix := diag.diag_fix_safety(d)
		testing.expect(t, has_fix, "identifier typo should emit a suggestion fix")
		testing.expect_value(t, safety, diag.Fix_Safety.Suggestion)

		fix_edits := diag.diag_fix_edits(d)
		testing.expect_value(t, len(fix_edits), 1)
		testing.expect_value(t, fix_edits[0].replacement, expected[i][1])
		edits[i] = fix_edits[0]
	}

	fixed, edit_err := source.apply_edits(src, edits[:], context.allocator)
	testing.expect(t, edit_err == nil, "apply_edits should succeed")
	defer delete(fixed, context.allocator)
	testing.expect_value(
		t,
		fixed,
		"const getLengthValue = MAX_LENGTH + receive_data + XMLHttpReceiver + parseHTMLDocument;",
	)
}

@(test)
test_escape_sequences_no_false_positives :: proc(t: ^testing.T) {
	src := `const a = "hello\nworld"; const b = "foo\tbar"; const c = "\u0061bc"; const d = "line\r\ntext"; const e = "path\\new\\test"; const f = "\x41lpha";`
	sf, _ := source.from_string(span.Source_Id(2), "esc.ts", src, {})

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	lint_typos(src, .TS, &sf, DEFAULT_TYPOS_OPTIONS, &bag, nil, context.allocator)
	testing.expect_value(t, len(bag.items), 0)

	// Ensure a real typo right after an escape sequence IS still caught accurately with .None fix.
	src2 := `const msg = "hello\nrecieve\tworld";`
	sf2, _ := source.from_string(span.Source_Id(3), "esc2.ts", src2, {})
	lint_typos(src2, .TS, &sf2, DEFAULT_TYPOS_OPTIONS, &bag, nil, context.allocator)
	testing.expect_value(t, len(bag.items), 1)
	testing.expect_value(t, bag.items[0].found, "recieve")
	testing.expect_value(t, bag.items[0].expected, "receive")
	testing.expect_value(t, diag.diag_fix_count(&bag.items[0]), 0)
	sliced, ok := source.slice(&sf2, bag.items[0].span)
	testing.expect(t, ok && sliced == "recieve", "exact byte span after escape sequence")
}

@(test)
test_skip_urls_hex_uuids_base64_minified_nonascii :: proc(t: ^testing.T) {
	// Build a minified >500-char line containing deliberate typos, followed by a normal line with one typo.
	b := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&b)

	strings.write_string(&b, "// URL: https://example.com/recieve/lenght?seperate=1\n")
	strings.write_string(&b, "// Mail: mailto:recieve@seperate.example.com and admin@defualt.org\n")
	strings.write_string(&b, "// Hex: 0xdeadbeef 0xCAFE_BABE #aabbcc #12345678\n")
	strings.write_string(&b, "// UUID: 550e8400-e29b-41d4-a716-446655440000\n")
	strings.write_string(&b, "// Base64: SGVsbG8gd29ybGQhMTIzNDU2Nzg5MA== eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9\n")
	strings.write_string(&b, "// Hash: a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6\n")
	strings.write_string(&b, "// Accented: für überprüfung résumé naïve\n")
	strings.write_string(&b, "// ")
	for _ in 0 ..< 60 {
		strings.write_string(&b, "recieve_lenght_")
	}
	strings.write_string(&b, "\n")
	strings.write_string(&b, "// Normal line with “occured” typo\n")

	src := strings.to_string(b)
	sf, _ := source.from_string(span.Source_Id(4), "skip.ts", src, {})

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	lint_typos(src, .TS, &sf, DEFAULT_TYPOS_OPTIONS, &bag, nil, context.allocator)
	testing.expect_value(t, len(bag.items), 1)
	testing.expect_value(t, bag.items[0].found, "occured")
	testing.expect_value(t, bag.items[0].expected, "occurred")
}

@(test)
test_js_ts_dialect_fix_safety_and_imports :: proc(t: ^testing.T) {
	src := `import "./recieve";
import { ok } from "./seperate";
export { ok } from "./defualt";
const dyn = import("./occured");
const cjs = require("./calback");
const re = /recieve/gi;
// recieve comment
/* seperate block */
const myLenght = 1;
const msg = "occured string";
const tpl = ` + "`defualt text ${myLenght}`;"

	desc := source.Source_Descriptor{base_offset = 100}
	sf, _ := source.from_string(span.Source_Id(5), "mod.ts", src, desc)

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	lint_typos(src, .TS, &sf, DEFAULT_TYPOS_OPTIONS, &bag, nil, context.allocator)

	// Expect exactly 6 diagnostics:
	// 1. recieve (line comment) -> .Safe
	// 2. seperate (block comment) -> .Safe
	// 3. Lenght (decl ident) -> .Suggestion
	// 4. occured (string) -> .None
	// 5. defualt (template text) -> .None
	// 6. Lenght (template expr ident) -> .Suggestion
	testing.expect_value(t, len(bag.items), 6)

	check_item :: proc(
		t: ^testing.T,
		d: ^diag.Diagnostic,
		sf: ^source.Source_File,
		want_found: string,
		want_exp: string,
		want_has_fix: bool,
		want_safety: diag.Fix_Safety,
	) {
		testing.expect_value(t, d.found, want_found)
		testing.expect_value(t, d.expected, want_exp)
		testing.expect_value(t, d.source_id, sf.id)
		sliced, ok := source.slice(sf, d.span)
		testing.expect(t, ok && sliced == want_found, "shifted span must slice back to original word")
		safety, has_fix := diag.diag_fix_safety(d)
		testing.expect_value(t, has_fix, want_has_fix)
		if want_has_fix {
			testing.expect_value(t, safety, want_safety)
		}
	}

	check_item(t, &bag.items[0], &sf, "recieve", "receive", true, .Safe)
	check_item(t, &bag.items[1], &sf, "seperate", "separate", true, .Safe)
	check_item(t, &bag.items[2], &sf, "Lenght", "Length", true, .Suggestion)
	check_item(t, &bag.items[3], &sf, "occured", "occurred", false, .Safe)
	check_item(t, &bag.items[4], &sf, "defualt", "default", false, .Safe)
	check_item(t, &bag.items[5], &sf, "Lenght", "Length", true, .Suggestion)
	testing.expect_value(t, bag.items[0].hint, "typo `recieve` should be `receive`")
}

@(test)
test_html_svelte_astro_dialects :: proc(t: ^testing.T) {
	// 1. HTML
	html_src := `<!-- recieve html comment -->
<img class="recieve-class" href="/seperate" alt="defualt banner" title="occured hover" />
<p>Please seperate items &amp; &becaus;</p>
<style>
.recieve-btn { color: #aabbcc; }
/* lenght style comment */
</style>
<script>
// calback script comment
const myLenght = "timout msg";
</script>`

	sf_html, _ := source.from_string(span.Source_Id(6), "page.html", html_src, {})
	bag_html: diag.Diag_Bag
	_ = diag.bag_init(&bag_html, {}, context.allocator)
	defer diag.bag_destroy(&bag_html)

	lint_typos(html_src, .HTML, &sf_html, DEFAULT_TYPOS_OPTIONS, &bag_html, nil, context.allocator)
	testing.expect_value(t, len(bag_html.items), 8)
	// 0: recieve (.Safe), 1: defualt (.Safe), 2: occured (.Safe), 3: seperate (.Safe),
	// 4: lenght (.Safe), 5: calback (.Safe), 6: Lenght (.Suggestion), 7: timout (.None)
	testing.expect_value(t, bag_html.items[0].found, "recieve")
	testing.expect_value(t, bag_html.items[1].found, "defualt")
	testing.expect_value(t, bag_html.items[2].found, "occured")
	testing.expect_value(t, bag_html.items[3].found, "seperate")
	testing.expect_value(t, bag_html.items[4].found, "lenght")
	testing.expect_value(t, bag_html.items[5].found, "calback")
	testing.expect_value(t, bag_html.items[6].found, "Lenght")
	testing.expect_value(t, bag_html.items[7].found, "timout")

	s6, ok6 := diag.diag_fix_safety(&bag_html.items[6])
	testing.expect(t, ok6 && s6 == .Suggestion, "script ident should be .Suggestion")
	testing.expect_value(t, diag.diag_fix_count(&bag_html.items[7]), 0)

	// 2. Svelte
	svelte_src := `<script lang="ts">
let getRecieved = 1;
</script>
<p>{getRecieved} occured</p>`
	sf_sv, _ := source.from_string(span.Source_Id(7), "App.svelte", svelte_src, {})
	bag_sv: diag.Diag_Bag
	_ = diag.bag_init(&bag_sv, {}, context.allocator)
	defer diag.bag_destroy(&bag_sv)

	lint_typos(svelte_src, .Svelte, &sf_sv, DEFAULT_TYPOS_OPTIONS, &bag_sv, nil, context.allocator)
	testing.expect_value(t, len(bag_sv.items), 3)
	s0, ok0 := diag.diag_fix_safety(&bag_sv.items[0])
	s1, ok1 := diag.diag_fix_safety(&bag_sv.items[1])
	s2, ok2 := diag.diag_fix_safety(&bag_sv.items[2])
	testing.expect(t, ok0 && s0 == .Suggestion, "svelte script ident -> .Suggestion")
	testing.expect(t, ok1 && s1 == .Suggestion, "svelte mustache ident -> .Suggestion")
	testing.expect(t, ok2 && s2 == .Safe, "svelte text -> .Safe")

	// 3. Astro frontmatter + markup
	astro_src := `---
const maxLenght = 42;
---
<h1>Seperate title</h1>`
	sf_as, _ := source.from_string(span.Source_Id(8), "Page.astro", astro_src, {})
	bag_as: diag.Diag_Bag
	_ = diag.bag_init(&bag_as, {}, context.allocator)
	defer diag.bag_destroy(&bag_as)

	lint_typos(astro_src, .Astro, &sf_as, DEFAULT_TYPOS_OPTIONS, &bag_as, nil, context.allocator)
	testing.expect_value(t, len(bag_as.items), 2)
	testing.expect_value(t, bag_as.items[0].found, "Lenght")
	testing.expect_value(t, bag_as.items[1].found, "Seperate")
	as0, aok0 := diag.diag_fix_safety(&bag_as.items[0])
	as1, aok1 := diag.diag_fix_safety(&bag_as.items[1])
	testing.expect(t, aok0 && as0 == .Suggestion, "astro frontmatter ident -> .Suggestion")
	testing.expect(t, aok1 && as1 == .Safe, "astro heading text -> .Safe")
}

@(test)
test_css_dialect :: proc(t: ^testing.T) {
	src := `.recieve-card {
	--seperate-gap: 12px;
	content: "/* occured inside string */";
}
/* defualt css comment */`
	sf, _ := source.from_string(span.Source_Id(9), "app.css", src, {})
	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	lint_typos(src, .CSS, &sf, DEFAULT_TYPOS_OPTIONS, &bag, nil, context.allocator)
	testing.expect_value(t, len(bag.items), 1)
	testing.expect_value(t, bag.items[0].found, "defualt")
	safety, has_fix := diag.diag_fix_safety(&bag.items[0])
	testing.expect(t, has_fix && safety == .Safe, "CSS comment typo -> .Safe")
}

@(test)
test_markdown_dialect :: proc(t: ^testing.T) {
	src := "# Recieve Guide\n" +
		"\n" +
		"Check [seperate docs](https://example.com/recieve/defualt) and inline `occured` or ``calback``.\n" +
		"\n" +
		"```ts\n" +
		"const ignoredLenght = 1;\n" +
		"```\n" +
		"\n" +
		"~~~\n" +
		"ignored recieved block\n" +
		"~~~\n" +
		"\n" +
		"[ref]: ./recieve-path.md\n" +
		"<!-- timout html comment -->\n"

	sf, _ := source.from_string(span.Source_Id(10), "guide.md", src, {})
	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	lint_typos(src, .Markdown, &sf, DEFAULT_TYPOS_OPTIONS, &bag, nil, context.allocator)
	testing.expect_value(t, len(bag.items), 3)
	testing.expect_value(t, bag.items[0].found, "Recieve")
	testing.expect_value(t, bag.items[0].expected, "Receive")
	testing.expect_value(t, bag.items[1].found, "seperate")
	testing.expect_value(t, bag.items[2].found, "timout")
	for &d in bag.items {
		safety, has_fix := diag.diag_fix_safety(&d)
		testing.expect(t, has_fix && safety == .Safe, "Markdown prose & comment fixes -> .Safe")
	}
}

@(test)
test_config_dialects_json_toml_yaml_xml :: proc(t: ^testing.T) {
	// 1. JSON / JSONC
	json_src := `{
	// recieve comment
	"seperate_key": "occured value",
	"nested": { "lenght_key": "defualt" }
}`
	sf_j, _ := source.from_string(span.Source_Id(11), "cfg.json", json_src, {})
	bag_j: diag.Diag_Bag
	_ = diag.bag_init(&bag_j, {}, context.allocator)
	defer diag.bag_destroy(&bag_j)
	lint_typos(json_src, .JSON, &sf_j, DEFAULT_TYPOS_OPTIONS, &bag_j, nil, context.allocator)
	testing.expect_value(t, len(bag_j.items), 3)
	testing.expect_value(t, bag_j.items[0].found, "recieve")
	testing.expect_value(t, bag_j.items[1].found, "occured")
	testing.expect_value(t, bag_j.items[2].found, "defualt")
	sj0, okj0 := diag.diag_fix_safety(&bag_j.items[0])
	testing.expect(t, okj0 && sj0 == .Safe, "JSON comment -> .Safe")
	testing.expect_value(t, diag.diag_fix_count(&bag_j.items[1]), 0)
	testing.expect_value(t, diag.diag_fix_count(&bag_j.items[2]), 0)

	// 2. TOML
	toml_src := `# recieve toml comment
[seperate_table]
lenght_key = "occured value"
inline = { calback_key = "defualt" }
`
	sf_t, _ := source.from_string(span.Source_Id(12), "cfg.toml", toml_src, {})
	bag_t: diag.Diag_Bag
	_ = diag.bag_init(&bag_t, {}, context.allocator)
	defer diag.bag_destroy(&bag_t)
	lint_typos(toml_src, .TOML, &sf_t, DEFAULT_TYPOS_OPTIONS, &bag_t, nil, context.allocator)
	testing.expect_value(t, len(bag_t.items), 3)
	testing.expect_value(t, bag_t.items[0].found, "recieve")
	testing.expect_value(t, bag_t.items[1].found, "occured")
	testing.expect_value(t, bag_t.items[2].found, "defualt")
	st0, okt0 := diag.diag_fix_safety(&bag_t.items[0])
	testing.expect(t, okt0 && st0 == .Safe, "TOML comment -> .Safe")
	testing.expect_value(t, diag.diag_fix_count(&bag_t.items[1]), 0)
	testing.expect_value(t, diag.diag_fix_count(&bag_t.items[2]), 0)

	// 3. YAML
	yaml_src := `# recieve yaml comment
seperate_key: "occured value"
lenght_key: defualt text # timout inline comment
`
	sf_y, _ := source.from_string(span.Source_Id(13), "cfg.yaml", yaml_src, {})
	bag_y: diag.Diag_Bag
	_ = diag.bag_init(&bag_y, {}, context.allocator)
	defer diag.bag_destroy(&bag_y)
	lint_typos(yaml_src, .YAML, &sf_y, DEFAULT_TYPOS_OPTIONS, &bag_y, nil, context.allocator)
	testing.expect_value(t, len(bag_y.items), 4)
	testing.expect_value(t, bag_y.items[0].found, "recieve")
	testing.expect_value(t, bag_y.items[1].found, "occured")
	testing.expect_value(t, bag_y.items[2].found, "defualt")
	testing.expect_value(t, bag_y.items[3].found, "timout")
	sy0, oky0 := diag.diag_fix_safety(&bag_y.items[0])
	sy3, oky3 := diag.diag_fix_safety(&bag_y.items[3])
	testing.expect(t, oky0 && sy0 == .Safe, "YAML comment -> .Safe")
	testing.expect(t, oky3 && sy3 == .Safe, "YAML trailing comment -> .Safe")
	testing.expect_value(t, diag.diag_fix_count(&bag_y.items[1]), 0)
	testing.expect_value(t, diag.diag_fix_count(&bag_y.items[2]), 0)

	// 4. XML
	xml_src := `<?xml version="1.0"?>
<!-- recieve xml comment -->
<seperateRoot xmlns:recieve="http://example.com/lenght" lenghtAttr="occured attr">defualt body</seperateRoot>`
	sf_x, _ := source.from_string(span.Source_Id(14), "cfg.xml", xml_src, {})
	bag_x: diag.Diag_Bag
	_ = diag.bag_init(&bag_x, {}, context.allocator)
	defer diag.bag_destroy(&bag_x)
	lint_typos(xml_src, .XML, &sf_x, DEFAULT_TYPOS_OPTIONS, &bag_x, nil, context.allocator)
	testing.expect_value(t, len(bag_x.items), 3)
	testing.expect_value(t, bag_x.items[0].found, "recieve")
	testing.expect_value(t, bag_x.items[1].found, "occured")
	testing.expect_value(t, bag_x.items[2].found, "defualt")
	sx0, okx0 := diag.diag_fix_safety(&bag_x.items[0])
	testing.expect(t, okx0 && sx0 == .Safe, "XML comment -> .Safe")
	testing.expect_value(t, diag.diag_fix_count(&bag_x.items[1]), 0)
	testing.expect_value(t, diag.diag_fix_count(&bag_x.items[2]), 0)
}

@(test)
test_ignore_words_case_insensitive :: proc(t: ^testing.T) {
	src := "const getLenght = 1; const myRecieve = 2; const otherLenght = 3;"
	sf, _ := source.from_string(span.Source_Id(15), "ign.ts", src, {})

	ignores := []string{"RECIEVE", "getLenght"}
	opts := Typos_Options{
		severity     = .Error,
		ignore_words = ignores,
	}

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	lint_typos(src, .TS, &sf, opts, &bag, nil, context.allocator)
	testing.expect_value(t, len(bag.items), 1)
	testing.expect_value(t, bag.items[0].found, "Lenght")
	testing.expect_value(t, bag.items[0].severity, diag.Severity.Error)
}

@(test)
test_reusable_scratch_arena_and_aliasing :: proc(t: ^testing.T) {
	src := "// recieve data\nconst getLenght = \"occured\";\n"
	sf, _ := source.from_string(span.Source_Id(16), "reuse.ts", src, {})

	scratch: arena.Arena
	err := arena.init(&scratch, {mode = .Growing_VM, reserve_size = 1024 * 1024})
	testing.expect(t, err == nil, "arena init must succeed")
	defer arena.destroy(&scratch)

	// 1. Repeated calls with reused scratch_arena must rewind to 0 bytes used and never leak.
	for _ in 0 ..< 20 {
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		lint_typos(src, .TS, &sf, DEFAULT_TYPOS_OPTIONS, &bag, &scratch, context.allocator)
		testing.expect_value(t, len(bag.items), 3)
		testing.expect_value(t, bag.items[0].found, "recieve")
		testing.expect_value(t, bag.items[1].found, "Lenght")
		testing.expect_value(t, bag.items[2].found, "occured")
		testing.expect_value(t, arena.total_used(&scratch), uint(0))
		diag.bag_destroy(&bag)
	}

	// 2. Aliasing guard: bag backed by the same arena as scratch_arena must not corrupt or UAF.
	aliased_bag: diag.Diag_Bag
	_ = diag.bag_init(&aliased_bag, {}, arena.allocator(&scratch))
	lint_typos(src, .TS, &sf, DEFAULT_TYPOS_OPTIONS, &aliased_bag, &scratch, context.allocator)
	testing.expect_value(t, len(aliased_bag.items), 3)
	testing.expect_value(t, aliased_bag.items[0].hint, "typo `recieve` should be `receive`")
	testing.expect_value(t, aliased_bag.items[1].hint, "typo `Lenght` should be `Length`")
	testing.expect_value(t, aliased_bag.items[2].hint, "typo `occured` should be `occurred`")
}

@(test)
test_real_readme_zero_false_positives :: proc(t: ^testing.T) {
	// Verify zero false positives on the repository's own README.md (when accessible from repo root)
	// plus a clean TypeScript + CSS + HTML sample.
	if data, read_err := os.read_entire_file("README.md", context.allocator); read_err == nil {
		defer delete(data, context.allocator)
		text := string(data)
		sf, _ := source.from_string(span.Source_Id(17), "README.md", text, {})
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		lint_typos(text, .Markdown, &sf, DEFAULT_TYPOS_OPTIONS, &bag, nil, context.allocator)
		testing.expect_value(t, len(bag.items), 0)
	}

	clean_ts := `// Modern TypeScript module with technical terms, UK spellings, and HTTP headers.
import { createServer } from "node:http";
export interface ServerConfig {
	referer: string;
	colour: string;
	behaviour: "cancelled" | "initialised";
	params: Record<string, unknown>;
	allocSize: number;
	deinitHandler?: () => void;
}
export async function initServer(cfg: ServerConfig): Promise<void> {
	const srv = createServer((req, res) => {
		const hdr = req.headers["referer"] ?? cfg.referer;
		res.end(String(hdr));
	});
	void srv;
}
`
	sf_ts, _ := source.from_string(span.Source_Id(18), "clean.ts", clean_ts, {})
	bag_ts: diag.Diag_Bag
	_ = diag.bag_init(&bag_ts, {}, context.allocator)
	defer diag.bag_destroy(&bag_ts)

	lint_typos(clean_ts, .TS, &sf_ts, DEFAULT_TYPOS_OPTIONS, &bag_ts, nil, context.allocator)
	testing.expect_value(t, len(bag_ts.items), 0)
}

@(test)
test_zero_alloc_clean_files_all_dialects :: proc(t: ^testing.T) {
	// Prove that scanning clean input performs ZERO heap allocations across all 14 dialects.
	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	samples := [Source_Dialect]string{
		.JS       = "export function computeLength(items) { return items.length; }\n",
		.TS       = "export const formatValue = (n: number): string => String(n);\n",
		.JSX      = "export const App = () => <main className=\"box\">Hello &amp; welcome</main>;\n",
		.TSX      = "export const View = ({ name }: { name: string }) => <h1>{name}</h1>;\n",
		.HTML     = "<!-- clean comment --><p title=\"hello\">World</p><script>const x = 1;</script><style>/* ok */ .a { color: red; }</style>",
		.Svelte   = "<script lang=\"ts\">let count = 0;</script><button>{count}</button>",
		.Astro    = "---\nconst title = 'Welcome';\n---\n<h1>{title}</h1>\n",
		.CSS      = "/* clean style */ .btn { display: flex; color: #aabbcc; }\n",
		.Markdown = "# Welcome\n\nClean prose with [link](https://example.com) and `code`.\n",
		.JSON     = "{\n  \"name\": \"mimir\",\n  \"version\": \"1.0.0\"\n}\n",
		.TOML     = "# clean config\n[project]\nname = \"mimir\"\n",
		.YAML     = "# clean yaml\nname: mimir\nitems:\n  - first\n",
		.XML      = "<?xml version=\"1.0\"?><!-- ok --><root attr=\"value\">hello</root>",
		.Plain    = "Clean plain text with https://example.com/recieve and 0xdeadbeef.\n",
	}

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	for dialect in Source_Dialect {
		src := samples[dialect]
		sf, _ := source.from_string(span.Source_Id(100), "clean", src, {})
		lint_typos(src, dialect, &sf, DEFAULT_TYPOS_OPTIONS, &bag, nil, runtime.panic_allocator())
	}
	testing.expect_value(t, len(bag.items), 0)
}

@(test)
test_truncation_direct_push_and_compact_format :: proc(t: ^testing.T) {
	src := "// recieve seperate occured defualt lenght\n"
	sf, _ := source.from_string(span.Source_Id(20), "trunc.ts", src, {})

	// 1. Respect max_diagnostics cap cleanly.
	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {max_diagnostics = 2}, context.allocator)
	defer diag.bag_destroy(&bag)

	lint_typos(src, .TS, &sf, DEFAULT_TYPOS_OPTIONS, &bag, nil, context.allocator)
	testing.expect_value(t, len(bag.items), 2)
	testing.expect(t, bag.truncated, "bag must be marked truncated when cap is exceeded")

	// 2. Second call into a bag that already has owns_cloned_strings == true exercises direct_push.
	bag2: diag.Diag_Bag
	_ = diag.bag_init(&bag2, {}, context.allocator)
	defer diag.bag_destroy(&bag2)

	lint_typos("// recieve\n", .TS, &sf, DEFAULT_TYPOS_OPTIONS, &bag2, nil, context.allocator)
	testing.expect(t, bag2.owns_cloned_strings, "first typo call sets owns_cloned_strings")
	lint_typos("// seperate\n", .TS, &sf, DEFAULT_TYPOS_OPTIONS, &bag2, nil, context.allocator)
	testing.expect_value(t, len(bag2.items), 2)
	testing.expect_value(t, bag2.items[0].found, "recieve")
	testing.expect_value(t, bag2.items[1].found, "seperate")

	// 3. Verify AI-agent-first compact diagnostic format output.
	sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb)
	fmt_err := diag.format_compact(strings.to_writer(&sb), &bag2.items[0], &sf)
	testing.expect(t, fmt_err == .None, "format_compact must succeed")
	rendered := strings.to_string(sb)
	testing.expect(t, strings.contains(rendered, "X16001"), "formatted output must include X16001")
	testing.expect(t, strings.contains(rendered, "typos/no-misspelling"), "formatted output must include rule tag")
	testing.expect(t, strings.contains(rendered, "typo `recieve` should be `receive`"), "formatted output must include crisp hint")
}

@(test)
test_malformed_unterminated_inputs_and_plain_jsx :: proc(t: ^testing.T) {
	malformed := [][2]struct {
		d:   Source_Dialect,
		src: string,
	}{
		{{.TS, "/* recieve"}, {.TS, "const s = \"recieve\\"}},
		{{.TS, "const t = `recieve ${ `nested ${ `deep"}, {.TS, "const r = /unterminated"}},
		{{.HTML, "<!-- recieve"}, {.HTML, "<script>const a = recieve"}},
		{{.HTML, "<style>/* recieve"}, {.HTML, "<img alt=\"recieve"}},
		{{.Astro, "---\nconst myLenght = 1;"}, {.Svelte, "<p>{recieve"}},
		{{.CSS, "/* recieve"}, {.CSS, "a { content: \"recieve\\"}},
		{{.Markdown, "```ts\nrecieve"}, {.Markdown, "`recieve [link](http://x"}},
		{{.JSON, "{\"k\": \"recieve\\"}, {.TOML, "a = \"\"\"recieve"}},
		{{.YAML, "k: \"recieve\\"}, {.XML, "<!-- recieve"}},
	}

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	for pair in malformed {
		for tc in pair {
			sf, _ := source.from_string(span.Source_Id(30), "malformed", tc.src, {})
			lint_typos(tc.src, tc.d, &sf, DEFAULT_TYPOS_OPTIONS, &bag, nil, context.allocator)
		}
	}
	testing.expect(t, len(bag.items) > 0, "unterminated comments/strings should still report safely without panicking")

	// Verify Plain dialect emits .Safe fixes and TSX skips entities.
	diag.bag_reset(&bag)
	plain_src := "Please recieve this."
	sf_p, _ := source.from_string(span.Source_Id(31), "notes.txt", plain_src, {})
	lint_typos(plain_src, .Plain, &sf_p, DEFAULT_TYPOS_OPTIONS, &bag, nil, context.allocator)
	testing.expect_value(t, len(bag.items), 1)
	sp0, okp0 := diag.diag_fix_safety(&bag.items[0])
	testing.expect(t, okp0 && sp0 == .Safe, "Plain dialect fixes must be .Safe")

	diag.bag_reset(&bag)
	tsx_src := "export const C = () => <p title=\"recieve\">&becaus; {getLenght()}</p>;"
	sf_tsx, _ := source.from_string(span.Source_Id(32), "C.tsx", tsx_src, {})
	lint_typos(tsx_src, .TSX, &sf_tsx, DEFAULT_TYPOS_OPTIONS, &bag, nil, context.allocator)
	testing.expect_value(t, len(bag.items), 2)
	testing.expect_value(t, bag.items[0].found, "recieve")
	testing.expect_value(t, diag.diag_fix_count(&bag.items[0]), 0)
	testing.expect_value(t, bag.items[1].found, "Lenght")
	stsx, oktsx := diag.diag_fix_safety(&bag.items[1])
	testing.expect(t, oktsx && stsx == .Suggestion, "TSX identifier fix must be .Suggestion")
}

@(test)
test_redteam_zero_fp_and_scanner_regressions :: proc(t: ^testing.T) {
	// 1. Removed programming & European-language words must never trigger false positives.
	removed_fps := []string{
		"ubound", "moduls", "explicite", "implicite", "correspondant", "correspondance",
		"langage", "instanciation", "substitue", "existant", "varient", "clases",
		"accesible", "inaccesible", "posible", "procede", "asume", "oficial",
		"construtor", "colateral", "excede", "compatibile", "parametr", "proces",
		"debuger", "standart",
	}
	for word in removed_fps {
		_, found := lookup_typo(word)
		testing.expectf(t, !found, "removed FP word %q must not be in dictionary", word)
	}

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	// 2. JSX/TSX closing tags (`</span><span>recieve</span>`) must not be misparsed as regex literals.
	jsx_src := "export const View = () => <div><span>ok</span><span>recieve</span></div>;\n"
	sf_jsx, _ := source.from_string(span.Source_Id(40), "View.tsx", jsx_src, {})
	lint_typos(jsx_src, .TSX, &sf_jsx, DEFAULT_TYPOS_OPTIONS, &bag, nil, context.allocator)
	testing.expect_value(t, len(bag.items), 1)
	if len(bag.items) == 1 {
		testing.expect_value(t, bag.items[0].found, "recieve")
		testing.expect_value(t, bag.items[0].expected, "receive")
	}

	// 3. Dynamic import template literals must skip specifier text both before and after `${...}`,
	//    while still checking identifiers inside `${...}`.
	diag.bag_reset(&bag)
	dyn_src := "const mod = import(`./recieve/${getLenght}/seperate.js`);\n"
	sf_dyn, _ := source.from_string(span.Source_Id(41), "dyn.ts", dyn_src, {})
	lint_typos(dyn_src, .TS, &sf_dyn, DEFAULT_TYPOS_OPTIONS, &bag, nil, context.allocator)
	testing.expect_value(t, len(bag.items), 1)
	if len(bag.items) == 1 {
		testing.expect_value(t, bag.items[0].found, "Lenght")
		testing.expect_value(t, bag.items[0].expected, "Length")
	}

	// 4. Markdown backslash-escaped backticks must not swallow subsequent prose as an inline code span.
	diag.bag_reset(&bag)
	md_src := "Use \\`foo\\` to recieve \\`bar\\` safely.\n"
	sf_md, _ := source.from_string(span.Source_Id(42), "doc.md", md_src, {})
	lint_typos(md_src, .Markdown, &sf_md, DEFAULT_TYPOS_OPTIONS, &bag, nil, context.allocator)
	testing.expect_value(t, len(bag.items), 1)
	if len(bag.items) == 1 {
		testing.expect_value(t, bag.items[0].found, "recieve")
		testing.expect_value(t, bag.items[0].expected, "receive")
	}

	// 5. Astro `{expr}` interpolation with embedded JSX closing tags (`</div>`, `</span>`)
	//    must NOT misparse closing tags as regex literals and swallow subsequent typos!
	diag.bag_reset(&bag)
	astro_src := "---\nconst show = true;\n---\n{show && <div><span>ok</span><span>recieve</span></div>}\n{show && <div>seperate</div>}\n"
	sf_astro, _ := source.from_string(span.Source_Id(43), "Card.astro", astro_src, {})
	lint_typos(astro_src, .Astro, &sf_astro, DEFAULT_TYPOS_OPTIONS, &bag, nil, context.allocator)
	testing.expect_value(t, len(bag.items), 2)
	if len(bag.items) == 2 {
		testing.expect_value(t, bag.items[0].found, "recieve")
		testing.expect_value(t, bag.items[0].expected, "receive")
		testing.expect_value(t, bag.items[1].found, "seperate")
		testing.expect_value(t, bag.items[1].expected, "separate")
	}
}

@(test)
test_bloom_filter_covers_all_typo_dict_entries :: proc(t: ^testing.T) {
	for entry in TYPO_DICT {
		testing.expect(t, _typo_bloom_may_contain(entry.wrong), "Bloom filter missed TYPO_DICT entry")
		corr, ok := lookup_typo(entry.wrong)
		testing.expect(t, ok, "lookup_typo failed for TYPO_DICT entry")
		testing.expect_value(t, corr, entry.right)
	}
}
