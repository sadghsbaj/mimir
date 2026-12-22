package browser_driver

import "core:fmt"
import "core:math"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mimir:arena"
import "mimir:source"
import json "../../json"
import bproc "mimir_browser:proc"

// =============================================================================
// Unit Tests: Box Shorthand, Cascade Overrides, WCAG 2.1 Math, Formatters
// =============================================================================

@(test)
test_format_box_shorthand :: proc(t: ^testing.T) {
	alloc := context.allocator

	cases := [?]struct {
		vals: [4]f64,
		want: string,
	}{
		{{0, 0, 0, 0}, "0"},
		{{16, 16, 16, 16}, "16px"},
		{{0, 16, 0, 16}, "0 16px"},
		{{8, 12, 8, 12}, "8px 12px"},
		{{4, 8, 12, 8}, "4px 8px 12px"},
		{{4, 8, 4, 12}, "4px 8px 4px 12px"},
		{{1.5, 0, 1.5, 0}, "1.5px 0"},
		{{-8, 0, 0, 0}, "-8px 0 0"},
	}
	for tc in cases {
		got := format_box_shorthand(tc.vals, alloc)
		testing.expect_value(t, got, tc.want)
		delete(got, alloc)
	}
}

@(test)
test_compute_cascade_overrides_precedence :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Ascending cascade order:
	//   [0] .base (low specificity): color: gray, padding: 4px, background: red !important, margin: 2px !important
	//   [1] #hero (high specificity): color: blue, padding: 8px, background: green (normal - loses to earlier !important!), margin: 10px !important (beats earlier !important!)
	//   [2] inline: padding: 16px (beats #hero padding), background: yellow (normal - STILL loses to .base !important!)
	d0 := [?]Matched_Decl{
		{name = "color", value = "gray"},
		{name = "padding", value = "4px"},
		{name = "background", value = "red", important = true},
		{name = "margin", value = "2px", important = true},
		{name = "color", value = "silver"}, // duplicate inside same rule beats earlier gray
	}
	d1 := [?]Matched_Decl{
		{name = "color", value = "blue"},
		{name = "padding", value = "8px"},
		{name = "background", value = "green"},
		{name = "margin", value = "10px", important = true},
	}
	d2 := [?]Matched_Decl{
		{name = "padding", value = "16px"},
		{name = "background", value = "yellow"},
	}
	rules := [?]Matched_Rule{
		{selector = ".base", source = "styles.css:2", origin = "regular", declarations = d0[:]},
		{selector = "#hero", source = "styles.css:10", origin = "regular", declarations = d1[:]},
		{selector = "inline", source = "inline", origin = "inline", is_inline = true, declarations = d2[:]},
	}

	compute_cascade_overrides(rules[:], alloc)

	// color: #hero blue wins; both .base color decls overridden
	testing.expect(t, rules[0].declarations[0].overridden)
	testing.expect(t, rules[0].declarations[4].overridden)
	testing.expect(t, !rules[1].declarations[0].overridden)

	// padding: inline 16px wins; .base and #hero overridden
	testing.expect(t, rules[0].declarations[1].overridden)
	testing.expect(t, rules[1].declarations[1].overridden)
	testing.expect(t, !rules[2].declarations[0].overridden)

	// background: .base !important wins over BOTH #hero normal AND inline normal!
	testing.expect(t, !rules[0].declarations[2].overridden)
	testing.expect(t, rules[1].declarations[2].overridden)
	testing.expect(t, rules[2].declarations[1].overridden)

	// margin: later #hero !important beats earlier .base !important!
	testing.expect(t, rules[0].declarations[3].overridden)
	testing.expect(t, !rules[1].declarations[3].overridden)
}

@(test)
test_wcag_contrast_math_and_alpha_compositing :: proc(t: ^testing.T) {
	black, ok_b := parse_css_color("#000")
	white, ok_w := parse_css_color("#fff")
	testing.expect(t, ok_b && ok_w)

	// 1. Black on white == 21.0:1
	r_bw := wcag_contrast_ratio(black, white)
	testing.expectf(t, math.abs(r_bw - 21.0) < 0.01, "expected 21.0:1, got %.4f", r_bw)

	// 2. #777 on #fff == 4.48:1 (fails AA 4.5:1 normal text, passes 3.0:1 large text!)
	gray_777, ok_777 := parse_css_color("#777")
	testing.expect(t, ok_777)
	r_777 := wcag_contrast_ratio(gray_777, white)
	testing.expectf(t, math.abs(r_777 - 4.48) < 0.02, "expected ~4.48:1 for #777 on #fff, got %.4f", r_777)
	testing.expect(t, r_777 < wcag_required_ratio(16, 400))
	testing.expect(t, r_777 >= wcag_required_ratio(24, 400))
	testing.expect(t, r_777 >= wcag_required_ratio(18.66, 700))

	// 3. #595959 on #fff == 7.0:1 (passes AA 4.5:1 AND AAA 7.0:1!)
	gray_59, ok_59 := parse_css_color("#595959")
	testing.expect(t, ok_59)
	r_59 := wcag_contrast_ratio(gray_59, white)
	testing.expectf(t, math.abs(r_59 - 7.0) < 0.02, "expected ~7.0:1 for #595959 on #fff, got %.4f", r_59)
	testing.expect(t, r_59 >= wcag_required_ratio(16, 400))

	// 4. RGBA alpha compositing: rgba(0, 0, 0, 0.5) over #fff -> rgb(127.5, 127.5, 127.5)
	semi_black, ok_sb := parse_css_color("rgba(0, 0, 0, 0.5)")
	testing.expect(t, ok_sb)
	blended := composite_rgba(semi_black, white)
	testing.expectf(t, math.abs(blended.r - 127.5) < 0.01, "expected 127.5, got %.2f", blended.r)
	testing.expectf(t, math.abs(blended.a - 1.0) < 0.001, "expected opaque 1.0, got %.4f", blended.a)
	r_semi := wcag_contrast_ratio(semi_black, white)
	// rgb(127.5, 127.5, 127.5) on white is ~3.95:1 (< 4.5 fail!)
	testing.expectf(t, r_semi > 3.8 && r_semi < 4.1, "expected ~3.95:1 for 50%% black on white, got %.3f", r_semi)

	// 5. CSS Color 4 space/slash syntax `rgb(255 0 0 / 50%)`
	c4, ok_c4 := parse_css_color("rgb(255 0 0 / 50%)")
	testing.expect(t, ok_c4)
	testing.expectf(t, math.abs(c4.r - 255) < 0.01 && math.abs(c4.a - 0.5) < 0.01, "unexpected color4 parse: %v", c4)
}

@(test)
test_inspect_and_audit_formatters_strict_rfc8259 :: proc(t: ^testing.T) {
	alloc := context.allocator

	comp := [?]Style_Prop{
		{name = "display", value = "flex"},
		{name = "gap", value = "12px"},
		{name = "color", value = "rgb(17, 24, 39)"},
	}
	mdecls := [?]Matched_Decl{
		{name = "display", value = "flex", important = false, overridden = false},
		{name = "color", value = "red", important = false, overridden = true},
	}
	mrules := [?]Matched_Rule{
		{selector = ".card", source = "styles.css:14", origin = "regular", declarations = mdecls[:]},
	}
	vars := [?]Style_Prop{
		{name = "--brand", value = "#2563eb"},
	}

	ir := Inspect_Result{
		selector      = "#card",
		tag           = "div",
		id            = "card",
		classes       = "panel primary",
		x             = 20,
		y             = 40,
		width         = 320,
		height        = 180,
		viewport_w    = 1280,
		viewport_h    = 720,
		scroll_w      = 320,
		client_w      = 320,
		scroll_h      = 180,
		client_h      = 180,
		margin        = {0, 16, 0, 16},
		padding       = {8, 12, 8, 12},
		border        = {1, 1, 1, 1},
		box_from_cdp  = true,
		computed      = comp[:],
		has_matched   = true,
		matched_rules = mrules[:],
		matched_total = 1,
		has_vars      = true,
		vars          = vars[:],
	}

	txt := format_inspect_text(&ir, alloc)
	defer delete(txt, alloc)
	testing.expect(t, strings.contains(txt, "target: <div#card.panel.primary>"))
	testing.expect(t, strings.contains(txt, "margin=0 16px padding=8px 12px border=1px"))
	testing.expect(t, strings.contains(txt, "display: flex; gap: 12px"))
	testing.expect(t, strings.contains(txt, ".card (styles.css:14): display: flex [overridden: color]"))
	testing.expect(t, strings.contains(txt, "--brand: #2563eb"))

	js := format_inspect_json(&ir, alloc)
	defer delete(js, alloc)
	a: arena.Arena
	testing.expect(t, arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) == nil)
	defer arena.destroy(&a)
	sf := source.Source_File{text = js}
	pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
	testing.expect(t, !pr.has_errors && pr.doc != nil && pr.doc.has_root)

	issues := [?]Audit_Issue{
		{
			check    = "contrast",
			severity = "warn",
			selector = "p#muted",
			detail   = `contrast 2.85:1 < 4.5:1 (rgb(153, 153, 153) on rgb(255, 255, 255)) "Low contrast"`,
			ratio    = 2.85,
			required = 4.5,
			fg       = "rgb(153, 153, 153)",
			bg       = "rgb(255, 255, 255)",
			sample   = "Low contrast",
		},
	}
	ar := Audit_Result{
		url          = "http://127.0.0.1:8080/",
		viewport_w   = 1280,
		viewport_h   = 720,
		checks       = "overflow,zero_size,contrast,offscreen",
		total_issues = 1,
		issues       = issues[:],
	}
	atxt := format_audit_text(&ar, alloc)
	defer delete(atxt, alloc)
	testing.expect(t, strings.contains(atxt, "audit: 1 issue(s)"))
	testing.expect(t, strings.contains(atxt, "[contrast] p#muted:"))

	ajs := format_audit_json(&ar, alloc)
	defer delete(ajs, alloc)
	arena.reset(&a)
	sf2 := source.Source_File{text = ajs}
	pr2 := json.parse(&a, &sf2, nil, json.JSON_OPTIONS_STRICT)
	testing.expect(t, !pr2.has_errors && pr2.doc != nil && pr2.doc.has_root)
}

// =============================================================================
// Live Chrome Tests: inspect_element, audit_layout, style & no_overflow helpers
// =============================================================================

@(private = "file")
INSPECT_EXT_CSS :: `/* line 1 */
:root {
  --brand: #2563eb;
  --base-gap: 14px;
}
/* line 6 */
.card {
  display: flex;
  gap: var(--base-gap);
  padding: 12px 20px;
  color: rgb(100, 100, 100);
  background-color: #ffffff;
}
/* line 14 */
#hero-card {
  color: rgb(17, 24, 39);
  border: 2px solid #2563eb;
}
/* line 19 */
.force-bg {
  background-color: rgb(240, 244, 248) !important;
}
`

@(private = "file")
INSPECT_OOPIF_CSS :: `/* oopif line 1 */
:root { --oopif-accent: #10b981; }
#oopif-card {
  display: grid;
  gap: 10px;
  color: rgb(6, 95, 70);
  padding: 6px 12px;
}
`

@(private = "file")
INSPECT_OOPIF_HTML :: `<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <link rel="stylesheet" href="/oopif.css">
</head>
<body style="margin:0;padding:8px;background:#fff;">
  <div id="oopif-card" data-testid="oopif-card">OOPIF Styled Box</div>
</body>
</html>`

@(private = "file")
INSPECT_AUDIT_BAD_HTML :: `<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <title>Audit Issues Page</title>
  <style>
    body { margin: 0; font-family: sans-serif; background: #ffffff; color: #111111; }
    #wide-box { width: 1800px; height: 40px; background: #1e293b; color: #ffffff; }
    #zero-btn { width: 0; height: 0; padding: 0; border: 0; overflow: hidden; }
    #hidden-btn { display: none; width: 0; height: 0; }
    #low-contrast { color: #999999; background: #ffffff; font-size: 14px; }
    #good-contrast { color: #111111; background: #ffffff; font-size: 14px; }
    #grad-wrap { background-image: linear-gradient(90deg, #1e3a8a, #3b82f6); padding: 12px; }
    #gradient-text { color: #cccccc; font-size: 14px; }
    #offscreen-btn { position: absolute; left: -500px; top: 80px; width: 120px; height: 32px; }
    #scroll-panel { width: 120px; height: 60px; overflow-x: auto; white-space: nowrap; }
    #clip-panel { width: 100px; height: 60px; overflow-x: hidden; overflow-y: hidden; }
  </style>
</head>
<body>
  <div id="wide-box">Too wide for viewport</div>
  <button id="zero-btn" type="button"></button>
  <button id="hidden-btn" type="button">Hidden</button>
  <p id="low-contrast">Hard to read muted gray text</p>
  <p id="good-contrast">Clear readable text</p>
  <div id="grad-wrap"><p id="gradient-text">Text over gradient must be skipped</p></div>
  <button id="offscreen-btn" type="button">Offscreen Action</button>
  <div id="scroll-panel"><div style="width:400px;">Intentional scroll container</div></div>
  <div id="clip-panel"><div style="width:300px;height:200px;">Clipped box</div></div>
</body>
</html>`

@(private = "file")
INSPECT_CLEAN_HTML :: `<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <title>Clean Audit Page</title>
  <style>
    body { margin: 0; padding: 24px; font-family: sans-serif; background: #ffffff; color: #111111; }
    .btn { padding: 8px 16px; background: #1d4ed8; color: #ffffff; border: none; font-size: 14px; }
    #scroll-ok { width: 200px; overflow-x: auto; white-space: nowrap; }
    #ellipsis-ok { width: 120px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  </style>
</head>
<body>
  <h1>Clean Page</h1>
  <p>Accessible dark text on white background.</p>
  <button class="btn" type="button">Save Changes</button>
  <div id="scroll-ok"><span style="display:inline-block;width:500px;">Scrollable ticker</span></div>
  <div id="ellipsis-ok">A very long truncated title with intentional ellipsis</div>
</body>
</html>`

@(private = "file")
Inspect_HTTP_Server :: struct {
	listener:   net.TCP_Socket,
	port:       int,
	oopif_port: int,
	stop:       bool,
}

@(private = "file")
inspect_http_server_proc :: proc(t: ^thread.Thread) {
	srv := (^Inspect_HTTP_Server)(t.data)
	for !sync.atomic_load_explicit(&srv.stop, .Acquire) {
		sock, _, err := net.accept_tcp(srv.listener)
		if err != nil {
			break
		}
		_ = net.set_option(sock, .Receive_Timeout, 150 * time.Millisecond)
		_ = net.set_option(sock, .Send_Timeout, 1 * time.Second)
		req_buf: [2048]u8
		n, rerr := net.recv_tcp(sock, req_buf[:])
		if rerr == nil && n > 0 {
			req := string(req_buf[:n])
			body := ""
			owns_body := false
			ctype := "text/html; charset=utf-8"
			if strings.has_prefix(req, "GET /styles.css") {
				body = INSPECT_EXT_CSS
				ctype = "text/css; charset=utf-8"
			} else if strings.has_prefix(req, "GET /oopif.css") {
				body = INSPECT_OOPIF_CSS
				ctype = "text/css; charset=utf-8"
			} else if strings.has_prefix(req, "GET /oopif") {
				body = INSPECT_OOPIF_HTML
			} else if strings.has_prefix(req, "GET /audit-bad") {
				body = INSPECT_AUDIT_BAD_HTML
			} else if strings.has_prefix(req, "GET /clean") {
				body = INSPECT_CLEAN_HTML
			} else {
				port_s := fmt.aprintf("%d", srv.oopif_port, allocator = context.allocator)
				defer delete(port_s, context.allocator)
				body, _ = strings.concatenate(
					{
						`<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <title>Inspect Test Page</title>
  <link rel="stylesheet" href="/styles.css">
  <style>
    .inline-tag {
      font-size: 18px;
      --local-token: 42px;
    }
    #hidden-el {
      display: none;
      margin: 4px 8px;
      padding: 2px 6px;
    }
  </style>
</head>
<body style="margin:0;padding:16px;">
  <div id="hero-card" class="card force-bg inline-tag" style="padding: 8px 16px; background-color: rgb(255, 0, 0);">Hero Content</div>
  <div id="hidden-el">Hidden Box</div>
  <div id="shadow-host"></div>
  <iframe id="oopif-frame" src="http://localhost:`,
						port_s,
						`/oopif" width="320" height="90" style="border:1px solid #ccc;"></iframe>
  <script>
    var host = document.getElementById("shadow-host");
    var root = host.attachShadow({ mode: "open" });
    root.innerHTML = '<style>:host { --shadow-var: #7c3aed; } #shadow-box { display: flex; gap: 6px; color: rgb(124, 58, 237); padding: 4px 10px; }</style><div id="shadow-box">Shadow Styled</div>';
  </script>
</body>
</html>`,
					},
					context.allocator,
				)
				owns_body = true
			}
			hdr := fmt.aprintf(
				"HTTP/1.1 200 OK\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
				ctype,
				len(body),
				allocator = context.allocator,
			)
			_, _ = net.send_tcp(sock, transmute([]u8)hdr)
			_, _ = net.send_tcp(sock, transmute([]u8)body)
			delete(hdr, context.allocator)
			if owns_body {
				delete(body, context.allocator)
			}
		}
		net.close(sock)
	}
}

@(test)
test_live_chrome_inspect_audit_style_and_overflow :: proc(t: ^testing.T) {
	alloc := context.allocator

	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	// Start two servers (127.0.0.1 + localhost) for genuine Cross-Site OOPIF testing!
	sock2, lerr2 := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr2 == nil)
	ep2, _ := net.bound_endpoint(sock2)
	srv2 := Inspect_HTTP_Server{listener = sock2, port = ep2.port}
	th2 := thread.create(inspect_http_server_proc)
	th2.data = &srv2
	thread.start(th2)
	defer {
		sync.atomic_store_explicit(&srv2.stop, true, .Release)
		_ = net.shutdown(sock2, .Both)
		if wake_s, werr := net.dial_tcp_from_endpoint(
			net.Endpoint{address = net.IP4_Loopback, port = srv2.port},
		); werr == nil {
			net.close(wake_s)
		}
		net.close(sock2)
		thread.join(th2)
		thread.destroy(th2)
	}

	sock1, lerr1 := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr1 == nil)
	ep1, _ := net.bound_endpoint(sock1)
	srv1 := Inspect_HTTP_Server{listener = sock1, port = ep1.port, oopif_port = ep2.port}
	th1 := thread.create(inspect_http_server_proc)
	th1.data = &srv1
	thread.start(th1)
	defer {
		sync.atomic_store_explicit(&srv1.stop, true, .Release)
		_ = net.shutdown(sock1, .Both)
		if wake_s, werr := net.dial_tcp_from_endpoint(
			net.Endpoint{address = net.IP4_Loopback, port = srv1.port},
		); werr == nil {
			net.close(wake_s)
		}
		net.close(sock1)
		thread.join(th1)
		thread.destroy(th1)
	}

	br, detail, lerr := browser_launch(
		bproc.Chrome_Options{browser_path = disc.path, sandbox = .Auto, startup_timeout_ms = 15_000},
		alloc,
	)
	delete(detail, alloc)
	testing.expect_value(t, lerr, Driver_Error.None)
	if lerr != .None {
		return
	}
	defer browser_close(br)

	sess, serr := session_create(br.cdp, Session_Options{viewport_width = 1280, viewport_height = 720}, alloc)
	testing.expect_value(t, serr, Driver_Error.None)
	if serr != .None {
		return
	}
	defer session_close(sess)

	base_url := fmt.aprintf("http://127.0.0.1:%d/", srv1.port, allocator = alloc)
	defer delete(base_url, alloc)
	testing.expect_value(t, goto(sess, base_url, .Load, 10_000), Driver_Error.None)

	// 1. Default compact inspect_element + presets (layout, box, type, colors) + custom CSV (--brand).
	{
		res, err := inspect_element(sess, "#hero-card", Inspect_Options{}, alloc)
		defer inspect_result_destroy(&res)
		testing.expect_value(t, err, Driver_Error.None)
		testing.expect_value(t, res.tag, "div")
		testing.expect_value(t, res.id, "hero-card")
		testing.expect(t, strings.contains(res.classes, "card"))
		testing.expect(t, res.box_from_cdp)
		testing.expect(t, len(res.computed) == len(INSPECT_PROPS_DEFAULT))

		txt := format_inspect_text(&res, alloc)
		defer delete(txt, alloc)
		line_count := strings.count(txt, "\n")
		testing.expectf(t, line_count >= 5 && line_count <= 16, "expected compact 5-16 lines, got %d:\n%s", line_count, txt)
		testing.expect(t, strings.contains(txt, "padding=8px 16px"))
		testing.expect(t, strings.contains(txt, "display: flex"))
		testing.expect(t, strings.contains(txt, "gap: 14px"))
	}

	// Presets: layout, box, type, colors, custom CSV (including --brand custom property!)
	for preset in ([?]string{"layout", "box", "type", "colors"}) {
		pr, perr := inspect_element(sess, "#hero-card", Inspect_Options{props = preset}, alloc)
		testing.expect_value(t, perr, Driver_Error.None)
		testing.expect(t, len(pr.computed) > 0)
		inspect_result_destroy(&pr)
	}
	{
		ar_all, aerr := inspect_element(sess, "#hero-card", Inspect_Options{props = "all", matched = true, include_ua = true}, alloc)
		defer inspect_result_destroy(&ar_all)
		testing.expect_value(t, aerr, Driver_Error.None)
		testing.expect(t, len(ar_all.computed) > 200)
		saw_ua := false
		for rule in ar_all.matched_rules {
			if rule.origin == "user-agent" {
				saw_ua = true
			}
		}
		testing.expect(t, saw_ua)
	}
	{
		cr, cerr := inspect_element(sess, "#hero-card", Inspect_Options{props = "display,gap,--brand,--local-token"}, alloc)
		defer inspect_result_destroy(&cr)
		testing.expect_value(t, cerr, Driver_Error.None)
		testing.expect_value(t, len(cr.computed), 4)
		testing.expect_value(t, cr.computed[0].value, "flex")
		testing.expect_value(t, cr.computed[1].value, "14px")
		testing.expect_value(t, cr.computed[2].value, "#2563eb")
		testing.expect_value(t, cr.computed[3].value, "42px")
	}

	// 2. Matched cascade rules + overrides + !important + external styles.css:line + inline <style>:line + --vars!
	{
		mr, merr := inspect_element(sess, "#hero-card", Inspect_Options{matched = true, vars = true}, alloc)
		defer inspect_result_destroy(&mr)
		testing.expect_value(t, merr, Driver_Error.None)
		testing.expect(t, len(mr.matched_rules) >= 4)

		saw_inline := false
		saw_ext_css := false
		saw_inline_style_tag := false
		saw_important_win := false
		saw_inline_bg_overridden := false
		saw_card_color_overridden := false

		for rule in mr.matched_rules {
			if rule.is_inline {
				saw_inline = true
				for d in rule.declarations {
					if d.name == "background-color" && d.overridden {
						saw_inline_bg_overridden = true
					}
				}
			}
			if rule.selector == ".card" {
				testing.expect_value(t, rule.source, "styles.css:7")
				saw_ext_css = true
				for d in rule.declarations {
					if d.name == "color" && d.overridden {
						saw_card_color_overridden = true
					}
				}
			}
			if rule.selector == "#hero-card" {
				testing.expect_value(t, rule.source, "styles.css:15")
			}
			if rule.selector == ".inline-tag" {
				testing.expect_value(t, rule.source, "<style>:8")
				saw_inline_style_tag = true
			}
			if strings.contains(rule.selector, ".force-bg") {
				testing.expect_value(t, rule.source, "styles.css:20")
				for d in rule.declarations {
					if d.name == "background-color" && d.important && !d.overridden {
						saw_important_win = true
					}
				}
			}
		}
		testing.expect(t, saw_inline)
		testing.expect(t, saw_ext_css)
		testing.expect(t, saw_inline_style_tag)
		testing.expect(t, saw_important_win)
		testing.expect(t, saw_inline_bg_overridden)
		testing.expect(t, saw_card_color_overridden)

		// Vars must resolve BOTH inherited :root (--brand, --base-gap) AND element-level (--local-token)!
		saw_brand := false
		saw_gap := false
		saw_local := false
		for v in mr.vars {
			if v.name == "--brand" && v.value == "#2563eb" { saw_brand = true }
			if v.name == "--base-gap" && v.value == "14px" { saw_gap = true }
			if v.name == "--local-token" && v.value == "42px" { saw_local = true }
		}
		testing.expect(t, saw_brand)
		testing.expect(t, saw_gap)
		testing.expect(t, saw_local)
	}

	// 3. Inspecting a `display: none` / 0x0 element works cleanly (falls back from DOM.getBoxModel)!
	{
		hr, herr := inspect_element(sess, "#hidden-el", Inspect_Options{matched = true}, alloc)
		defer inspect_result_destroy(&hr)
		testing.expect_value(t, herr, Driver_Error.None)
		testing.expect_value(t, hr.width, f64(0))
		testing.expect_value(t, hr.height, f64(0))
		testing.expect(t, !hr.box_from_cdp)
		testing.expect(t, !hr.off_viewport)
		testing.expect_value(t, hr.margin[0], f64(4))
		testing.expect_value(t, hr.margin[1], f64(8))
		testing.expect_value(t, hr.padding[0], f64(2))
		testing.expect_value(t, hr.padding[1], f64(6))
		testing.expect(t, len(hr.matched_rules) >= 1)
	}

	// 4. Inspecting inside Open Shadow DOM (`#shadow-host >> #shadow-box`)!
	{
		sr, sh_err := inspect_element(sess, "#shadow-host >> #shadow-box", Inspect_Options{props = "display,gap,color", matched = true, vars = true}, alloc)
		defer inspect_result_destroy(&sr)
		testing.expect_value(t, sh_err, Driver_Error.None)
		testing.expect_value(t, sr.id, "shadow-box")
		testing.expect_value(t, sr.computed[0].value, "flex")
		testing.expect_value(t, sr.computed[1].value, "6px")
		testing.expect(t, len(sr.matched_rules) >= 1)
		saw_sv := false
		for v in sr.vars {
			if v.name == "--shadow-var" && v.value == "#7c3aed" { saw_sv = true }
		}
		testing.expect(t, saw_sv)
	}

	// 5. Inspecting inside Cross-Origin OOPIF (`iframe#oopif-frame >> #oopif-card`) with external `oopif.css:line`!
	{
		// Wait briefly for OOPIF auto-attach & load.
		oo_ok := false
		for _ in 0 ..< 40 {
			or, oerr := inspect_element(sess, `iframe#oopif-frame >> #oopif-card`, Inspect_Options{props = "display,gap,--oopif-accent", matched = true, vars = true}, alloc)
			if oerr == .None {
				testing.expect_value(t, or.id, "oopif-card")
				testing.expect_value(t, or.computed[0].value, "grid")
				testing.expect_value(t, or.computed[1].value, "10px")
				testing.expect_value(t, or.computed[2].value, "#10b981")
				saw_oopif_css := false
				for r in or.matched_rules {
					if strings.has_prefix(r.source, "oopif.css:") {
						saw_oopif_css = true
					}
				}
				testing.expect(t, saw_oopif_css)
				inspect_result_destroy(&or)
				oo_ok = true
				break
			}
			inspect_result_destroy(&or)
			time.sleep(50 * time.Millisecond)
		}
		testing.expect(t, oo_ok)
	}

	// 6. Lightweight E2E helpers: read_computed_style_prop (standard + custom + Shadow DOM + OOPIF).
	{
		v1, e1 := read_computed_style_prop(sess, "#hero-card", "display", 3000, alloc)
		defer delete(v1, alloc)
		testing.expect_value(t, e1, Driver_Error.None)
		testing.expect_value(t, v1, "flex")

		v2, e2 := read_computed_style_prop(sess, "#hero-card", "--brand", 3000, alloc)
		defer delete(v2, alloc)
		testing.expect_value(t, e2, Driver_Error.None)
		testing.expect_value(t, v2, "#2563eb")

		v3, e3 := read_computed_style_prop(sess, "#shadow-host >> #shadow-box", "gap", 3000, alloc)
		defer delete(v3, alloc)
		testing.expect_value(t, e3, Driver_Error.None)
		testing.expect_value(t, v3, "6px")

		v4, e4 := read_computed_style_prop(sess, `iframe#oopif-frame >> #oopif-card`, "display", 3000, alloc)
		defer delete(v4, alloc)
		testing.expect_value(t, e4, Driver_Error.None)
		testing.expect_value(t, v4, "grid")
	}

	// 7. audit_layout on page WITH issues: overflow, zero_size, contrast (NOT gradient!), offscreen!
	bad_url := fmt.aprintf("http://127.0.0.1:%d/audit-bad", srv1.port, allocator = alloc)
	defer delete(bad_url, alloc)
	testing.expect_value(t, goto(sess, bad_url, .Load, 10_000), Driver_Error.None)

	{
		ar, aerr := audit_layout(sess, Audit_Options{}, alloc)
		defer audit_result_destroy(&ar)
		testing.expect_value(t, aerr, Driver_Error.None)

		saw_doc_overflow := false
		saw_zero_btn := false
		saw_hidden_btn := false
		saw_low_contrast := false
		saw_gradient_fp := false
		saw_offscreen_btn := false
		saw_scroll_panel_fp := false

		for iss in ar.issues {
			if iss.check == "overflow" && iss.selector == "html" { saw_doc_overflow = true }
			if iss.check == "zero_size" && iss.selector == "button#zero-btn" { saw_zero_btn = true }
			if iss.selector == "button#hidden-btn" { saw_hidden_btn = true }
			if iss.check == "contrast" && iss.selector == "p#low-contrast" { saw_low_contrast = true }
			if iss.check == "contrast" && iss.selector == "p#gradient-text" { saw_gradient_fp = true }
			if iss.check == "offscreen" && iss.selector == "button#offscreen-btn" { saw_offscreen_btn = true }
			if iss.check == "overflow" && iss.selector == "div#scroll-panel" { saw_scroll_panel_fp = true }
		}
		testing.expect(t, saw_doc_overflow)
		testing.expect(t, saw_zero_btn)
		testing.expect(t, !saw_hidden_btn)
		testing.expect(t, saw_low_contrast)
		testing.expect(t, !saw_gradient_fp)
		testing.expect(t, saw_offscreen_btn)
		testing.expect(t, !saw_scroll_panel_fp)
	}

	// Check filtering (only contrast) & check_no_overflow (document + clipped element x/y/both)!
	{
		ar_c, err_c := audit_layout(sess, Audit_Options{checks = "contrast"}, alloc)
		defer audit_result_destroy(&ar_c)
		testing.expect_value(t, err_c, Driver_Error.None)
		testing.expect(t, len(ar_c.issues) >= 1)
		for iss in ar_c.issues {
			testing.expect_value(t, iss.check, "contrast")
		}
	}
	{
		ok_doc, det_doc, err_doc := check_no_overflow(sess, "", "x", 3000, alloc)
		defer delete(det_doc, alloc)
		testing.expect_value(t, err_doc, Driver_Error.None)
		testing.expect(t, !ok_doc)
		testing.expect(t, strings.contains(det_doc, "scrollWidth="))

		ok_clip_y, det_clip_y, err_clip_y := check_no_overflow(sess, "#clip-panel", "y", 3000, alloc)
		defer delete(det_clip_y, alloc)
		testing.expect_value(t, err_clip_y, Driver_Error.None)
		testing.expect(t, !ok_clip_y)
		testing.expect(t, strings.contains(det_clip_y, "scrollHeight="))

		ok_clip_both, det_clip_both, err_clip_both := check_no_overflow(sess, "#clip-panel", "both", 3000, alloc)
		defer delete(det_clip_both, alloc)
		testing.expect_value(t, err_clip_both, Driver_Error.None)
		testing.expect(t, !ok_clip_both)
		testing.expect(t, strings.contains(det_clip_both, "scrollWidth=") && strings.contains(det_clip_both, "scrollHeight="))
	}

	// 8. Clean page: audit_layout MUST report ZERO issues and check_no_overflow MUST pass!
	clean_url := fmt.aprintf("http://127.0.0.1:%d/clean", srv1.port, allocator = alloc)
	defer delete(clean_url, alloc)
	testing.expect_value(t, goto(sess, clean_url, .Load, 10_000), Driver_Error.None)

	{
		ar_clean, err_clean := audit_layout(sess, Audit_Options{}, alloc)
		defer audit_result_destroy(&ar_clean)
		testing.expect_value(t, err_clean, Driver_Error.None)
		if ar_clean.total_issues != 0 {
			dbg := format_audit_text(&ar_clean, alloc)
			defer delete(dbg, alloc)
			testing.expectf(t, false, "expected 0 issues on clean page, got:\n%s", dbg)
		}

		ok_no, det_no, err_no := check_no_overflow(sess, "", "x", 3000, alloc)
		defer delete(det_no, alloc)
		testing.expect_value(t, err_no, Driver_Error.None)
		testing.expect(t, ok_no)
	}
}

@(test)
test_cascade_shorthand_longhands_level4_and_important_strip :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. strip_trailing_important eliminates duplicate `!important` cleanly.
	{
		v1, imp1 := strip_trailing_important("700 !important")
		testing.expect_value(t, v1, "700")
		testing.expect(t, imp1)

		v2, imp2 := strip_trailing_important("rgb(1, 2, 3) ! IMPORTANT !important")
		testing.expect_value(t, v2, "rgb(1, 2, 3)")
		testing.expect(t, imp2)

		v3, imp3 := strip_trailing_important("700")
		testing.expect_value(t, v3, "700")
		testing.expect(t, !imp3)
	}

	// 2. Shorthand vs longhand: partial override keeps shorthand active; full override marks shorthand overridden;
	//    later shorthand overrides earlier longhand; exact Cascade Level 4 tier order!
	{
		// Partial override: .base `padding: 4px` + #hero `padding-top: 12px` -> both active!
		d0 := [?]Matched_Decl{{name = "padding", value = "4px"}}
		d1 := [?]Matched_Decl{{name = "padding-top", value = "12px"}}
		rules_partial := [?]Matched_Rule{
			{selector = ".base", origin = "regular", declarations = d0[:]},
			{selector = "#hero", origin = "regular", declarations = d1[:]},
		}
		compute_cascade_overrides(rules_partial[:], alloc)
		testing.expect(t, !rules_partial[0].declarations[0].overridden, "shorthand with 3 winning longhands must remain active")
		testing.expect(t, !rules_partial[1].declarations[0].overridden)

		// Full override by all 4 longhands -> shorthand becomes overridden!
		f0 := [?]Matched_Decl{{name = "padding", value = "4px"}}
		f1 := [?]Matched_Decl{
			{name = "padding-top", value = "1px"},
			{name = "padding-right", value = "2px"},
			{name = "padding-bottom", value = "3px"},
			{name = "padding-left", value = "4px"},
		}
		rules_full := [?]Matched_Rule{
			{selector = ".base", origin = "regular", declarations = f0[:]},
			{selector = "#hero", origin = "regular", declarations = f1[:]},
		}
		compute_cascade_overrides(rules_full[:], alloc)
		testing.expect(t, rules_full[0].declarations[0].overridden, "shorthand with 0 winning longhands must be overridden")

		// Earlier longhand overridden by later shorthand (with explicit CDP longhands slice)!
		lh := [?]string{"margin-top", "margin-right", "margin-bottom", "margin-left"}
		m0 := [?]Matched_Decl{{name = "margin-top", value = "8px"}}
		m1 := [?]Matched_Decl{{name = "margin", value = "0", longhands = lh[:]}}
		rules_lh := [?]Matched_Rule{
			{selector = ".a", origin = "regular", declarations = m0[:]},
			{selector = ".b", origin = "regular", declarations = m1[:]},
		}
		compute_cascade_overrides(rules_lh[:], alloc)
		testing.expect(t, rules_lh[0].declarations[0].overridden)
		testing.expect(t, !rules_lh[1].declarations[0].overridden)

		// Exact Cascade Level 4 tier order: ua_imp > inline_imp > author_imp > inline > author > ua!
		ua_d := [?]Matched_Decl{
			{name = "color", value = "black"},
			{name = "display", value = "block", important = true},
		}
		au_d := [?]Matched_Decl{
			{name = "color", value = "blue"},
			{name = "display", value = "flex", important = true},
			{name = "gap", value = "4px", important = true},
		}
		in_d := [?]Matched_Decl{
			{name = "color", value = "green"},
			{name = "display", value = "grid", important = true},
			{name = "gap", value = "8px", important = true},
		}
		rules_l4 := [?]Matched_Rule{
			{selector = "div", origin = "user-agent", declarations = ua_d[:]},
			{selector = ".au", origin = "regular", declarations = au_d[:]},
			{selector = "inline", origin = "inline", is_inline = true, declarations = in_d[:]},
		}
		compute_cascade_overrides(rules_l4[:], alloc)
		// color: inline(3) > author(2) > ua(1)
		testing.expect(t, rules_l4[0].declarations[0].overridden)
		testing.expect(t, rules_l4[1].declarations[0].overridden)
		testing.expect(t, !rules_l4[2].declarations[0].overridden)
		// display: ua_imp(6) > inline_imp(5) > author_imp(4)
		testing.expect(t, !rules_l4[0].declarations[1].overridden)
		testing.expect(t, rules_l4[1].declarations[1].overridden)
		testing.expect(t, rules_l4[2].declarations[1].overridden)
		// gap: inline_imp(5) > author_imp(4)
		testing.expect(t, rules_l4[1].declarations[2].overridden)
		testing.expect(t, !rules_l4[2].declarations[2].overridden)
	}
}

@(private = "file")
Hardening_HTTP_Server :: struct {
	listener: net.TCP_Socket,
	port:     int,
	stop:     bool,
}

@(private = "file")
hardening_http_server_proc :: proc(t: ^thread.Thread) {
	srv := (^Hardening_HTTP_Server)(t.data)
	for !sync.atomic_load_explicit(&srv.stop, .Acquire) {
		sock, _, err := net.accept_tcp(srv.listener)
		if err != nil {
			break
		}
		_ = net.set_option(sock, .Receive_Timeout, 150 * time.Millisecond)
		_ = net.set_option(sock, .Send_Timeout, 1 * time.Second)
		req_buf: [2048]u8
		n, rerr := net.recv_tcp(sock, req_buf[:])
		if rerr == nil && n > 0 {
			req := string(req_buf[:n])
			body := ""
			if strings.has_prefix(req, "GET /color4") {
				body = `<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <style>
    body { margin: 0; font-family: sans-serif; background: #ffffff; color: #111111; }
    #dark-oklch { background-color: oklch(0.18 0.02 260); color: #ffffff; padding: 12px; }
    #low-oklch-wrap { background-color: oklch(0.98 0.01 260); padding: 12px; }
    #low-oklch-text { color: oklch(0.86 0.01 260); font-size: 14px; }
    #mix-low { background-color: #ffffff; color: color-mix(in oklch, white 82%, black); font-size: 14px; }
    #p3-dark { background-color: color(display-p3 0.05 0.06 0.12); color: #ffffff; padding: 12px; }
    #dim-parent { opacity: 0.35; }
    #dim-text { color: #000000; font-size: 14px; }
  </style>
</head>
<body>
  <div id="dark-oklch"><p id="dark-oklch-p">Readable white on dark oklch</p></div>
  <div id="low-oklch-wrap"><p id="low-oklch-text">Low contrast oklch text</p></div>
  <p id="mix-low">Low contrast color-mix none hue</p>
  <div id="p3-dark"><p id="p3-text">Readable white on dark display-p3</p></div>
  <div id="dim-parent"><p id="dim-text">Dimmed by ancestor opacity</p></div>
  <div id="sh-dark" style="background-color: oklch(0.18 0.02 260); padding: 12px;"></div>
  <script>
    var host = document.getElementById("sh-dark");
    var sr = host.attachShadow({ mode: "open" });
    sr.innerHTML = '<p id="sh-good" style="color:#ffffff;font-size:14px;">White over dark shadow host</p><p id="sh-bad" style="color:#1e293b;font-size:14px;">Dark over dark shadow host</p>';
  </script>
</body>
</html>`
			} else if strings.has_prefix(req, "GET /mobile-table") {
				body = `<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <style>
    body { margin: 0; padding: 8px; background: #fff; color: #111; font-family: sans-serif; }
    #wide-table { width: 650px; border-collapse: collapse; }
    #wide-table td { border: 1px solid #ccc; padding: 4px; }
  </style>
</head>
<body>
  <table id="wide-table"><tr><td>Cell 1</td><td>Cell 2</td></tr></table>
</body>
</html>`
			} else if strings.has_prefix(req, "GET /a11y-clean") {
				body = `<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <style>
    body { margin: 0; padding: 16px; background: #fff; color: #111; font-family: sans-serif; }
    .sr-only { position: absolute; width: 1px; height: 1px; padding: 0; margin: -1px; overflow: hidden; clip: rect(0, 0, 0, 0); white-space: nowrap; border: 0; }
    .sr-only-modern { position: absolute; width: 1px; height: 1px; padding: 0; margin: -1px; overflow: hidden; clip-path: inset(50%); white-space: nowrap; border: 0; }
    .cv-hidden { content-visibility: hidden; }
    #real-zero-btn { width: 0; height: 0; padding: 0; border: 0; overflow: hidden; }
  </style>
</head>
<body>
  <button id="sr-classic" class="sr-only" type="button">Skip to content</button>
  <button id="sr-modern" class="sr-only-modern" type="button">Modern SR</button>
  <details id="closed-det">
    <summary>Expand details</summary>
    <button id="inside-closed-det" type="button" style="width:0;height:0;padding:0;border:0;">Hidden inside details</button>
  </details>
  <div class="cv-hidden"><button id="cv-btn" type="button" style="width:0;height:0;padding:0;border:0;">CV hidden</button></div>
  <div inert><button id="inert-btn" type="button" style="width:0;height:0;padding:0;border:0;">Inert hidden</button></div>
  <a id="contents-link" href="#top" style="display:contents;"><span>Visible contents link</span></a>
  <label style="display:inline-block;padding:8px 12px;cursor:pointer;">
    <input id="custom-cb" type="checkbox" style="position:absolute;width:0;height:0;margin:0;padding:0;border:0;">
    <span>Accept terms</span>
  </label>
  <button id="real-zero-btn" type="button"></button>
</body>
</html>`
			} else if strings.has_prefix(req, "GET /vite-css") {
				body = `<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <style>
.task-btn { padding: 4px 8px; font-weight: 700 !important; color: gray; }
#task-submit { padding: 12px 16px; color: rgb(17, 24, 39); }
/*# sourceURL=http://localhost:5173/src/TaskForm.svelte?svelte&type=style&lang.css */
  </style>
</head>
<body>
  <button id="task-submit" class="task-btn" type="button">Submit</button>
</body>
</html>`
			} else if strings.has_prefix(req, "GET /fixed-svg") {
				body = `<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <style>
    body { margin: 0; background: #fff; color: #111; }
    .clip-no-tf { width: 300px; height: 40px; overflow-x: hidden; }
    .clip-with-tf { width: 300px; height: 40px; overflow-x: hidden; transform: translateZ(0); }
    #fixed-escape { position: fixed; left: 0; top: 0; width: 2000px; height: 20px; }
    #fixed-trapped { position: fixed; left: 0; top: 0; width: 2000px; height: 20px; }
  </style>
</head>
<body>
  <div class="clip-no-tf"><div id="fixed-escape">Escapes overflow hidden</div></div>
  <div class="clip-with-tf"><div id="fixed-trapped">Clipped by transform container</div></div>
  <svg class="icon-wide primary" width="1600" height="20"><rect width="1600" height="20" fill="#111"/></svg>
</body>
</html>`
			} else {
				body = `<!doctype html><html><body><div id="cap-host"></div><script>
					var h = document.getElementById("cap-host");
					var frag = document.createDocumentFragment();
					for (var i = 0; i < 5200; i++) { frag.appendChild(document.createElement("span")); }
					h.appendChild(frag);
				</script></body></html>`
			}
			hdr := fmt.aprintf(
				"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
				len(body),
				allocator = context.allocator,
			)
			_, _ = net.send_tcp(sock, transmute([]u8)hdr)
			_, _ = net.send_tcp(sock, transmute([]u8)body)
			delete(hdr, context.allocator)
		}
		net.close(sock)
	}
}

@(test)
test_live_chrome_audit_color4_mobile_a11y_cascade_and_hardening :: proc(t: ^testing.T) {
	alloc := context.allocator

	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ep, _ := net.bound_endpoint(listener)
	srv := Hardening_HTTP_Server{listener = listener, port = ep.port}
	th := thread.create(hardening_http_server_proc)
	th.data = &srv
	thread.start(th)
	defer {
		sync.atomic_store_explicit(&srv.stop, true, .Release)
		_ = net.shutdown(listener, .Both)
		if ws, werr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = srv.port}); werr == nil {
			net.close(ws)
		}
		net.close(listener)
		thread.join(th)
		thread.destroy(th)
	}

	br, detail, berr := browser_launch(
		bproc.Chrome_Options{browser_path = disc.path, sandbox = .Auto, startup_timeout_ms = 15_000},
		alloc,
	)
	delete(detail, alloc)
	testing.expect_value(t, berr, Driver_Error.None)
	if berr != .None {
		return
	}
	defer browser_close(br)

	sess, serr := session_create(br.cdp, Session_Options{viewport_width = 1280, viewport_height = 720}, alloc)
	testing.expect_value(t, serr, Driver_Error.None)
	if serr != .None {
		return
	}
	defer session_close(sess)

	// 1. Bug 3 & 8: CSS Color 4 (oklch dark-mode 0 FP, low-contrast oklch caught, color-mix none hue caught,
	//    display-p3 canvas fallback, ancestor opacity compositing, Shadow DOM host background)!
	{
		u := fmt.aprintf("http://127.0.0.1:%d/color4", srv.port, allocator = alloc)
		defer delete(u, alloc)
		testing.expect_value(t, goto(sess, u, .Load, 10_000), Driver_Error.None)

		ar, aerr := audit_layout(sess, Audit_Options{checks = "contrast"}, alloc)
		defer audit_result_destroy(&ar)
		testing.expect_value(t, aerr, Driver_Error.None)

		saw_dark_oklch_fp := false
		saw_low_oklch := false
		saw_mix_low := false
		saw_p3_fp := false
		saw_dim := false
		for iss in ar.issues {
			if iss.selector == "p#dark-oklch-p" { saw_dark_oklch_fp = true }
			if iss.selector == "p#low-oklch-text" { saw_low_oklch = true }
			if iss.selector == "p#mix-low" { saw_mix_low = true }
			if iss.selector == "p#p3-text" { saw_p3_fp = true }
			if iss.selector == "p#dim-text" { saw_dim = true }
		}
		testing.expect(t, !saw_dark_oklch_fp, "white on dark oklch(0.18 0.02 260) must have 0 false positives")
		testing.expect(t, saw_low_oklch, "low-contrast oklch(0.86 0.01 260) on oklch(0.98 0.01 260) must be caught")
		testing.expect(t, saw_mix_low, "low-contrast color-mix(in oklch, ...) with none hue must be caught")
		testing.expect(t, !saw_p3_fp, "white on dark color(display-p3 ...) must have 0 false positives")
		testing.expect(t, saw_dim, "black text dimmed by ancestor opacity:0.35 must be caught")

		// Scoped Shadow DOM contrast audit crosses shadowRoot.host to read dark oklch host background!
		sh_good, shg_err := audit_layout(sess, Audit_Options{selector = "#sh-dark >> #sh-good", checks = "contrast"}, alloc)
		defer audit_result_destroy(&sh_good)
		testing.expect_value(t, shg_err, Driver_Error.None)
		testing.expect_value(t, sh_good.total_issues, 0)

		sh_bad, shb_err := audit_layout(sess, Audit_Options{selector = "#sh-dark >> #sh-bad", checks = "contrast"}, alloc)
		defer audit_result_destroy(&sh_bad)
		testing.expect_value(t, shb_err, Driver_Error.None)
		testing.expect(t, sh_bad.total_issues >= 1)
	}

	// 2. Bug 4: `viewport mobile` (390x844, mobile=true) with 650px table reports viewport_w == 390 AND flags table!
	{
		testing.expect_value(t, set_viewport_preset(sess, "mobile"), Driver_Error.None)
		u := fmt.aprintf("http://127.0.0.1:%d/mobile-table", srv.port, allocator = alloc)
		defer delete(u, alloc)
		testing.expect_value(t, goto(sess, u, .Load, 10_000), Driver_Error.None)

		ar, aerr := audit_layout(sess, Audit_Options{checks = "overflow"}, alloc)
		defer audit_result_destroy(&ar)
		testing.expect_value(t, aerr, Driver_Error.None)
		testing.expect_value(t, ar.viewport_w, f64(390))
		testing.expect_value(t, ar.viewport_h, f64(844))
		saw_tbl := false
		for iss in ar.issues {
			if iss.check == "overflow" && iss.selector == "table#wide-table" {
				saw_tbl = true
			}
		}
		testing.expect(t, saw_tbl, "650px table under mobile 390px viewport must be flagged as [overflow]")
		testing.expect_value(t, set_viewport(sess, 1280, 720), Driver_Error.None)
	}

	// 3. Bug 5: .sr-only, .sr-only-modern, closed <details>, content-visibility:hidden, inert,
	//    display:contents link, and label-wrapped custom checkbox -> 0 FP, while static 0x0 #real-zero-btn STILL caught!
	{
		u := fmt.aprintf("http://127.0.0.1:%d/a11y-clean", srv.port, allocator = alloc)
		defer delete(u, alloc)
		testing.expect_value(t, goto(sess, u, .Load, 10_000), Driver_Error.None)

		ar, aerr := audit_layout(sess, Audit_Options{}, alloc)
		defer audit_result_destroy(&ar)
		testing.expect_value(t, aerr, Driver_Error.None)
		testing.expect_value(t, ar.total_issues, 1)
		testing.expect_value(t, len(ar.issues), 1)
		if len(ar.issues) == 1 {
			testing.expect_value(t, ar.issues[0].check, "zero_size")
			testing.expect_value(t, ar.issues[0].selector, "button#real-zero-btn")
		}
	}

	// 4. Bug 6: Live Chrome CSS inspect — single `!important`, shorthand override, Vite `<style>` `hasSourceURL`!
	{
		u := fmt.aprintf("http://127.0.0.1:%d/vite-css", srv.port, allocator = alloc)
		defer delete(u, alloc)
		testing.expect_value(t, goto(sess, u, .Load, 10_000), Driver_Error.None)

		ir, ierr := inspect_element(sess, "#task-submit", Inspect_Options{matched = true}, alloc)
		defer inspect_result_destroy(&ir)
		testing.expect_value(t, ierr, Driver_Error.None)

		txt := format_inspect_text(&ir, alloc)
		defer delete(txt, alloc)
		testing.expect(t, strings.contains(txt, "font-weight: 700 !important"))
		testing.expect(t, !strings.contains(txt, "!important !important"))

		saw_vite_src := false
		saw_padding_overridden := false
		for rule in ir.matched_rules {
			if rule.selector == ".task-btn" {
				if strings.has_prefix(rule.source, "TaskForm.svelte:") {
					saw_vite_src = true
				}
				for d in rule.declarations {
					if d.name == "font-weight" {
						testing.expect_value(t, d.value, "700")
						testing.expect(t, d.important)
					}
					if d.name == "padding" && d.overridden {
						saw_padding_overridden = true
					}
				}
			}
		}
		testing.expect(t, saw_vite_src, "Vite/Svelte <style> with sourceURL must resolve to TaskForm.svelte:N")
		testing.expect(t, saw_padding_overridden, "overridden padding shorthand in .task-btn must be marked overridden")
	}

	// 5. Bug 8: position:fixed vs overflow:hidden/transform + <svg class> compactSelector!
	{
		u := fmt.aprintf("http://127.0.0.1:%d/fixed-svg", srv.port, allocator = alloc)
		defer delete(u, alloc)
		testing.expect_value(t, goto(sess, u, .Load, 10_000), Driver_Error.None)

		ar, aerr := audit_layout(sess, Audit_Options{checks = "overflow"}, alloc)
		defer audit_result_destroy(&ar)
		testing.expect_value(t, aerr, Driver_Error.None)

		saw_fixed_escape := false
		saw_fixed_trapped := false
		saw_svg_cls := false
		for iss in ar.issues {
			if iss.selector == "div#fixed-escape" { saw_fixed_escape = true }
			if iss.selector == "div#fixed-trapped" { saw_fixed_trapped = true }
			if iss.selector == "svg.icon-wide.primary" { saw_svg_cls = true }
		}
		testing.expect(t, saw_fixed_escape, "position:fixed inside plain overflow:hidden is NOT clipped and must flag overflow")
		testing.expect(t, !saw_fixed_trapped, "position:fixed inside transform + overflow:hidden IS clipped and must not flag")
		testing.expect(t, saw_svg_cls, "SVG compactSelector must read class attribute via getAttribute('class')")
	}

	// 6. Bug 8: Iterative stack walk respects MAX_AUDIT_NODES = 5000 and sets `truncated = true`!
	{
		u := fmt.aprintf("http://127.0.0.1:%d/cap", srv.port, allocator = alloc)
		defer delete(u, alloc)
		testing.expect_value(t, goto(sess, u, .Load, 10_000), Driver_Error.None)

		ar, aerr := audit_layout(sess, Audit_Options{}, alloc)
		defer audit_result_destroy(&ar)
		testing.expect_value(t, aerr, Driver_Error.None)
		testing.expect(t, ar.truncated, "5200-node DOM must set truncated=true at MAX_AUDIT_NODES=5000")
		txt := format_audit_text(&ar, alloc)
		defer delete(txt, alloc)
		testing.expect(t, strings.contains(txt, "DOM walk truncated at node cap"))
	}
}

@(test)
test_parse_inspect_props_combined_presets_and_dedup :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Combined presets `layout,box` expand both presets and deduplicate overlap (`box-sizing`, `width`, `height`).
	{
		props, is_all, ok := parse_inspect_props_spec("layout,box", alloc)
		defer {
			for p in props { delete(p, alloc) }
			delete(props, alloc)
		}
		testing.expect(t, ok && !is_all)
		expected_len := len(INSPECT_PROPS_LAYOUT) + len(INSPECT_PROPS_BOX) - 3 // box-sizing, width, height overlap
		testing.expect_value(t, len(props), expected_len)
		has_display := false
		has_margin_top := false
		width_count := 0
		for p in props {
			if p == "display" { has_display = true }
			if p == "margin-top" { has_margin_top = true }
			if p == "width" { width_count += 1 }
			testing.expect(t, p != "layout" && p != "box")
		}
		testing.expect(t, has_display && has_margin_top && width_count == 1)
	}

	// 2. Preset + literal properties (`layout,z-index,--accent`) deduplicates `z-index` and appends `--accent`.
	{
		props, is_all, ok := parse_inspect_props_spec("layout, z-index, --accent, --accent", alloc)
		defer {
			for p in props { delete(p, alloc) }
			delete(props, alloc)
		}
		testing.expect(t, ok && !is_all)
		testing.expect_value(t, len(props), len(INSPECT_PROPS_LAYOUT) + 1)
		testing.expect_value(t, props[len(props) - 1], "--accent")
	}

	// 3. `layout,all` resolves to `is_all = true`; invalid empty/whitespace token still fails!
	{
		props, is_all, ok := parse_inspect_props_spec("layout,all", alloc)
		testing.expect(t, ok && is_all && props == nil)

		_, _, ok_bad1 := parse_inspect_props_spec("layout, ", alloc)
		testing.expect(t, !ok_bad1)
		_, _, ok_bad2 := parse_inspect_props_spec("all, bad prop", alloc)
		testing.expect(t, !ok_bad2)
	}
}

@(test)
test_live_chrome_audit_skips_disabled_controls_for_contrast_wcag_1_4_3 :: proc(t: ^testing.T) {
	alloc := context.allocator

	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	br, detail, berr := browser_launch(
		bproc.Chrome_Options{browser_path = disc.path, sandbox = .Auto, startup_timeout_ms = 15_000},
		alloc,
	)
	delete(detail, alloc)
	testing.expect_value(t, berr, Driver_Error.None)
	if berr != .None {
		return
	}
	defer browser_close(br)

	sess, serr := session_create(
		br.cdp,
		Session_Options{viewport_width = 1024, viewport_height = 720, default_timeout_ms = 8000},
		alloc,
	)
	testing.expect_value(t, serr, Driver_Error.None)
	defer session_close(sess)

	page := `data:text/html;charset=utf-8,` +
		`<!doctype html><html><body style="margin:0;background:rgb(255,255,255);color:rgb(17,17,17);font-family:sans-serif;">` +
		`<button id="dis-native" disabled style="background:rgb(24,24,27);color:rgb(255,255,255);opacity:0.4;padding:8px 16px;">Disabled Submit</button>` +
		`<button id="dis-nested" disabled style="background:rgb(24,24,27);color:rgb(255,255,255);opacity:0.4;padding:8px 16px;"><span id="dis-span">Nested Label</span></button>` +
		`<button id="dis-aria" aria-disabled="true" style="background:rgb(24,24,27);color:rgb(255,255,255);opacity:0.4;padding:8px 16px;">Aria Disabled</button>` +
		`<fieldset disabled><button id="dis-fs-btn" style="background:rgb(24,24,27);color:rgb(255,255,255);opacity:0.4;padding:8px 16px;">Fieldset Disabled</button></fieldset>` +
		`<button id="active-low" style="background:rgb(255,255,255);color:rgb(170,170,170);padding:8px 16px;">Active Low Contrast</button>` +
		`<button id="dis-zero" disabled style="width:0;height:0;padding:0;border:0;overflow:hidden;"></button>` +
		`</body></html>`

	testing.expect_value(t, goto(sess, page, .Load, 10_000), Driver_Error.None)

	// 1. Contrast audit MUST skip all 4 disabled controls (WCAG 2.1 SC 1.4.3) and STILL catch active low-contrast button!
	{
		ar, aerr := audit_layout(sess, Audit_Options{checks = "contrast"}, alloc)
		defer audit_result_destroy(&ar)
		testing.expect_value(t, aerr, Driver_Error.None)
		testing.expect_value(t, len(ar.issues), 1)
		if len(ar.issues) == 1 {
			testing.expect_value(t, ar.issues[0].selector, "button#active-low")
		}
	}

	// 2. Non-contrast layout checks (zero_size) MUST still inspect disabled controls!
	{
		ar, aerr := audit_layout(sess, Audit_Options{checks = "zero_size"}, alloc)
		defer audit_result_destroy(&ar)
		testing.expect_value(t, aerr, Driver_Error.None)
		testing.expect_value(t, len(ar.issues), 1)
		if len(ar.issues) == 1 {
			testing.expect_value(t, ar.issues[0].selector, "button#dis-zero")
		}
	}

	// 3. Live `inspect_element` with combined presets `layout,box,--brand` returns real CSS properties (never literal `layout` or `box`)!
	{
		ir, ierr := inspect_element(sess, "#active-low", Inspect_Options{props = "layout,box"}, alloc)
		defer inspect_result_destroy(&ir)
		testing.expect_value(t, ierr, Driver_Error.None)
		saw_display := false
		saw_padding_top := false
		for p in ir.computed {
			if p.name == "display" { saw_display = true }
			if p.name == "padding-top" && p.value == "8px" { saw_padding_top = true }
			testing.expect(t, p.name != "layout" && p.name != "box")
		}
		testing.expect(t, saw_display && saw_padding_top)
	}
}
