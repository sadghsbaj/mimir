#+vet explicit-allocators
package examples

import "core:math"
import "core:strconv"
import "core:strings"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import css_ast "mimir_css:ast"
import css_parser "mimir_css:parser"
import css_syntax "mimir_css:syntax"
import css_values "mimir_css:values"

// CSS minifier options; zero value {} strips comments/whitespace, constant-folds `calc(...)`,
// and shortens `#aabbcc` hex colors via `mimir_css:values`.
Css_Minify_Options :: struct {
	parse_opts:             css_parser.Css_Parse_Options,
	disable_calc_folding:   bool,
	disable_hex_shortening: bool,
}

// Minification telemetry returned alongside minified CSS output.
Css_Minify_Stats :: struct {
	rules_emitted: int,
	calc_folded:   int,
	hex_shortened: int,
}

// Parse `sf` with comments stripped, fold constant `calc(...)` expressions via
// `css_values.parse_math_expr` + `css_values.simplify_math_expr`, shorten `#aabbcc` hex colors
// via `css_values.parse_color`, and emit valid minified CSS into arena `a`.
@(require_results)
minify_css_source :: proc(
	a: ^arena.Arena,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	opts: Css_Minify_Options = {},
	out_stats: ^Css_Minify_Stats = nil,
) -> (
	output: string,
	ok: bool,
) {
	if a == nil || sf == nil {
		return "", false
	}

	parse_opts := opts.parse_opts
	parse_opts.skip_comments = true

	parse_res := css_parser.parse(a, sf, bag, parse_opts)
	if parse_res.sheet == nil || parse_res.has_errors || parse_res.has_fatal_error {
		return "", false
	}

	alloc := arena.allocator(a)
	sb: strings.Builder
	strings.builder_init(&sb, alloc)
	minify_css_sheet(a, sf, parse_res.sheet, &sb, opts, out_stats)
	return strings.to_string(sb), true
}

// Emit minified CSS for an already-parsed `css_ast.Stylesheet` into caller-supplied `out`.
minify_css_sheet :: proc(
	a: ^arena.Arena,
	sf: ^source.Source_File,
	sheet: ^css_ast.Stylesheet,
	out: ^strings.Builder,
	opts: Css_Minify_Options = {},
	out_stats: ^Css_Minify_Stats = nil,
) {
	if sheet == nil || out == nil {
		return
	}
	m := _Css_Minifier{
		a    = a,
		sf   = sf,
		sb   = out,
		opts = opts,
	}
	_emit_block_items(&m, sheet.items, is_top_level = sheet.embedding != .Inline_Declarations)
	if out_stats != nil {
		out_stats^ = m.stats
	}
}

// --- Internal CSS Minifier Emitter ---

@(private = "file")
_Css_Minifier :: struct {
	a:     ^arena.Arena,
	sf:    ^source.Source_File,
	sb:    ^strings.Builder,
	opts:  Css_Minify_Options,
	stats: Css_Minify_Stats,
}

@(private = "file", rodata)
_UNIT_NAMES := [css_syntax.Unit_Kind]string{
	.Unknown = "",
	.Em      = "em",
	.Rem     = "rem",
	.Ex      = "ex",
	.Rex     = "rex",
	.Cap     = "cap",
	.Rcap    = "rcap",
	.Ch      = "ch",
	.Rch     = "rch",
	.Ic      = "ic",
	.Ric     = "ric",
	.Lh      = "lh",
	.Rlh     = "rlh",
	.Vw      = "vw",
	.Vh      = "vh",
	.Vi      = "vi",
	.Vb      = "vb",
	.Vmin    = "vmin",
	.Vmax    = "vmax",
	.Svw     = "svw",
	.Svh     = "svh",
	.Svi     = "svi",
	.Svb     = "svb",
	.Svmin   = "svmin",
	.Svmax   = "svmax",
	.Lvw     = "lvw",
	.Lvh     = "lvh",
	.Lvi     = "lvi",
	.Lvb     = "lvb",
	.Lvmin   = "lvmin",
	.Lvmax   = "lvmax",
	.Dvw     = "dvw",
	.Dvh     = "dvh",
	.Dvi     = "dvi",
	.Dvb     = "dvb",
	.Dvmin   = "dvmin",
	.Dvmax   = "dvmax",
	.Cqw     = "cqw",
	.Cqh     = "cqh",
	.Cqi     = "cqi",
	.Cqb     = "cqb",
	.Cqmin   = "cqmin",
	.Cqmax   = "cqmax",
	.Px      = "px",
	.Cm      = "cm",
	.Mm      = "mm",
	.Q       = "q",
	.In      = "in",
	.Pc      = "pc",
	.Pt      = "pt",
	.Deg     = "deg",
	.Grad    = "grad",
	.Rad     = "rad",
	.Turn    = "turn",
	.S       = "s",
	.Ms      = "ms",
	.Hz      = "hz",
	.Khz     = "khz",
	.Dpi     = "dpi",
	.Dpcm    = "dpcm",
	.Dppx    = "dppx",
	.X       = "x",
	.Fr      = "fr",
}

@(private = "file", rodata)
_HEX_LOWER := [16]u8{'0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a', 'b', 'c', 'd', 'e', 'f'}

@(private = "file")
_emit_block_items :: proc(m: ^_Css_Minifier, items: []css_ast.Block_Item, is_top_level: bool) {
	// Track last non-empty item index so the final declaration before `}` can omit its trailing `;`.
	last_non_empty := -1
	for item, idx in items {
		if _, is_empty := item.(^css_ast.Empty_Stmt); !is_empty && item != nil {
			last_non_empty = idx
		}
	}

	for item, idx in items {
		if item == nil {
			continue
		}
		has_following := idx < last_non_empty
		switch n in item {
		case ^css_ast.Empty_Stmt:
			continue

		case ^css_ast.Declaration:
			_emit_declaration(m, n)
			if has_following || is_top_level {
				strings.write_byte(m.sb, ';')
			}

		case ^css_ast.Nested_Declarations:
			for d, j in n.declarations {
				if d == nil {
					continue
				}
				_emit_declaration(m, d)
				if j + 1 < len(n.declarations) || has_following {
					strings.write_byte(m.sb, ';')
				}
			}

		case ^css_ast.Style_Rule:
			m.stats.rules_emitted += 1
			_emit_selector_list(m, n.selectors)
			strings.write_byte(m.sb, '{')
			_emit_block_items(m, n.items, is_top_level = false)
			strings.write_byte(m.sb, '}')

		case ^css_ast.Media_Rule:
			m.stats.rules_emitted += 1
			strings.write_string(m.sb, "@media")
			if len(n.prelude) > 0 {
				if n.prelude[0].kind != .Simple_Block {
					strings.write_byte(m.sb, ' ')
				}
				_emit_values(m, n.prelude, in_math_func = false, in_url_func = false)
			}
			strings.write_byte(m.sb, '{')
			_emit_block_items(m, n.items, is_top_level = false)
			strings.write_byte(m.sb, '}')

		case ^css_ast.Supports_Rule:
			m.stats.rules_emitted += 1
			strings.write_string(m.sb, "@supports")
			if n.condition != nil {
				if _supports_cond_needs_leading_space(n.condition) {
					strings.write_byte(m.sb, ' ')
				}
				_emit_supports_condition(m, n.condition)
			} else if len(n.prelude) > 0 {
				if n.prelude[0].kind != .Simple_Block {
					strings.write_byte(m.sb, ' ')
				}
				_emit_values(m, n.prelude, in_math_func = false, in_url_func = false)
			}
			strings.write_byte(m.sb, '{')
			_emit_block_items(m, n.items, is_top_level = false)
			strings.write_byte(m.sb, '}')

		case ^css_ast.Container_Rule:
			m.stats.rules_emitted += 1
			strings.write_string(m.sb, "@container")
			if len(n.name) > 0 {
				strings.write_byte(m.sb, ' ')
				strings.write_string(m.sb, n.name)
			}
			if n.condition != nil {
				if len(n.name) > 0 || _container_cond_needs_leading_space(n.condition) {
					strings.write_byte(m.sb, ' ')
				}
				_emit_container_condition(m, n.condition)
			} else if len(n.query) > 0 {
				if len(n.name) > 0 || n.query[0].kind != .Simple_Block {
					strings.write_byte(m.sb, ' ')
				}
				_emit_values(m, n.query, in_math_func = false, in_url_func = false)
			}
			strings.write_byte(m.sb, '{')
			_emit_block_items(m, n.items, is_top_level = false)
			strings.write_byte(m.sb, '}')

		case ^css_ast.Scope_Rule:
			m.stats.rules_emitted += 1
			strings.write_string(m.sb, "@scope")
			if len(n.from_selectors) > 0 {
				strings.write_byte(m.sb, '(')
				_emit_selector_list(m, n.from_selectors)
				strings.write_byte(m.sb, ')')
			}
			if .Has_To_Limit in n.flags || len(n.to_selectors) > 0 {
				strings.write_string(m.sb, " to (")
				_emit_selector_list(m, n.to_selectors)
				strings.write_byte(m.sb, ')')
			}
			strings.write_byte(m.sb, '{')
			_emit_block_items(m, n.items, is_top_level = false)
			strings.write_byte(m.sb, '}')

		case ^css_ast.Starting_Style_Rule:
			m.stats.rules_emitted += 1
			strings.write_string(m.sb, "@starting-style{")
			_emit_block_items(m, n.items, is_top_level = false)
			strings.write_byte(m.sb, '}')

		case ^css_ast.Layer_Block_Rule:
			m.stats.rules_emitted += 1
			strings.write_string(m.sb, "@layer")
			if len(n.name.parts) > 0 {
				strings.write_byte(m.sb, ' ')
				_emit_layer_name(m, n.name)
			}
			strings.write_byte(m.sb, '{')
			_emit_block_items(m, n.items, is_top_level = false)
			strings.write_byte(m.sb, '}')

		case ^css_ast.Layer_Statement_Rule:
			m.stats.rules_emitted += 1
			strings.write_string(m.sb, "@layer ")
			for ln, li in n.names {
				if li > 0 {
					strings.write_byte(m.sb, ',')
				}
				_emit_layer_name(m, ln)
			}
			strings.write_byte(m.sb, ';')

		case ^css_ast.Keyframes_Rule:
			m.stats.rules_emitted += 1
			_emit_keyframes_rule(m, n)

		case ^css_ast.Property_Rule:
			m.stats.rules_emitted += 1
			strings.write_string(m.sb, "@property ")
			strings.write_string(m.sb, n.name)
			strings.write_byte(m.sb, '{')
			_emit_decl_list(m, n.declarations)
			strings.write_byte(m.sb, '}')

		case ^css_ast.Font_Face_Rule:
			m.stats.rules_emitted += 1
			strings.write_string(m.sb, "@font-face{")
			_emit_decl_list(m, n.declarations)
			strings.write_byte(m.sb, '}')

		case ^css_ast.Position_Try_Rule:
			m.stats.rules_emitted += 1
			strings.write_string(m.sb, "@position-try ")
			strings.write_string(m.sb, n.name)
			strings.write_byte(m.sb, '{')
			_emit_decl_list(m, n.declarations)
			strings.write_byte(m.sb, '}')

		case ^css_ast.View_Transition_Rule:
			m.stats.rules_emitted += 1
			strings.write_string(m.sb, "@view-transition{")
			_emit_decl_list(m, n.declarations)
			strings.write_byte(m.sb, '}')

		case ^css_ast.Counter_Style_Rule:
			m.stats.rules_emitted += 1
			strings.write_string(m.sb, "@counter-style ")
			strings.write_string(m.sb, n.name)
			strings.write_byte(m.sb, '{')
			_emit_decl_list(m, n.declarations)
			strings.write_byte(m.sb, '}')

		case ^css_ast.Color_Profile_Rule:
			m.stats.rules_emitted += 1
			strings.write_string(m.sb, "@color-profile ")
			strings.write_string(m.sb, n.name)
			strings.write_byte(m.sb, '{')
			_emit_decl_list(m, n.declarations)
			strings.write_byte(m.sb, '}')

		case ^css_ast.Font_Palette_Values_Rule:
			m.stats.rules_emitted += 1
			strings.write_string(m.sb, "@font-palette-values ")
			strings.write_string(m.sb, n.name)
			strings.write_byte(m.sb, '{')
			_emit_decl_list(m, n.declarations)
			strings.write_byte(m.sb, '}')

		case ^css_ast.Import_Rule:
			m.stats.rules_emitted += 1
			strings.write_string(m.sb, "@import ")
			if raw_url, ok := source.slice(m.sf, n.url_span); ok {
				strings.write_string(m.sb, raw_url)
			}
			if n.has_layer {
				strings.write_string(m.sb, " layer")
				if len(n.layer_name) > 0 {
					strings.write_byte(m.sb, '(')
					strings.write_string(m.sb, n.layer_name)
					strings.write_byte(m.sb, ')')
				}
			}
			if .Has_Supports in n.flags {
				strings.write_string(m.sb, " supports(")
				if n.supports_condition != nil {
					_emit_supports_condition(m, n.supports_condition)
				} else {
					_emit_values(m, n.supports_values, in_math_func = false, in_url_func = false)
				}
				strings.write_byte(m.sb, ')')
			}
			if .Has_Media in n.flags && len(n.media_values) > 0 {
				strings.write_byte(m.sb, ' ')
				_emit_values(m, n.media_values, in_math_func = false, in_url_func = false)
			}
			strings.write_byte(m.sb, ';')

		case ^css_ast.Charset_Rule:
			m.stats.rules_emitted += 1
			strings.write_string(m.sb, "@charset ")
			if raw_enc, ok := source.slice(m.sf, n.encoding_span); ok {
				strings.write_string(m.sb, raw_enc)
			}
			strings.write_byte(m.sb, ';')

		case ^css_ast.Namespace_Rule:
			m.stats.rules_emitted += 1
			strings.write_string(m.sb, "@namespace ")
			if len(n.prefix) > 0 {
				strings.write_string(m.sb, n.prefix)
				strings.write_byte(m.sb, ' ')
			}
			if raw_uri, ok := source.slice(m.sf, n.uri_span); ok {
				strings.write_string(m.sb, raw_uri)
			}
			strings.write_byte(m.sb, ';')

		case ^css_ast.Custom_Media_Rule:
			m.stats.rules_emitted += 1
			strings.write_string(m.sb, "@custom-media ")
			strings.write_string(m.sb, n.name)
			strings.write_byte(m.sb, ' ')
			if n.is_bool_value {
				strings.write_string(m.sb, "true" if n.bool_value else "false")
			} else {
				_emit_values(m, n.query, in_math_func = false, in_url_func = false)
			}
			strings.write_byte(m.sb, ';')

		case ^css_ast.Document_Rule:
			m.stats.rules_emitted += 1
			strings.write_string(m.sb, "@-moz-document " if n.at_kind == .Moz_Document else "@document ")
			_emit_values(m, n.prelude, in_math_func = false, in_url_func = false)
			strings.write_byte(m.sb, '{')
			_emit_block_items(m, n.items, is_top_level = false)
			strings.write_byte(m.sb, '}')

		case ^css_ast.Function_Rule:
			m.stats.rules_emitted += 1
			strings.write_string(m.sb, "@function ")
			strings.write_string(m.sb, n.name)
			strings.write_byte(m.sb, '(')
			for param, pi in n.params {
				if pi > 0 {
					strings.write_byte(m.sb, ',')
				}
				strings.write_string(m.sb, param.name)
				if len(param.type_values) > 0 {
					strings.write_byte(m.sb, ' ')
					_emit_values(m, param.type_values, in_math_func = false, in_url_func = false)
				}
				if len(param.default_value) > 0 {
					strings.write_byte(m.sb, ':')
					_emit_values(m, param.default_value, in_math_func = false, in_url_func = false)
				}
			}
			strings.write_byte(m.sb, ')')
			if len(n.return_type) > 0 {
				strings.write_string(m.sb, " returns ")
				_emit_values(m, n.return_type, in_math_func = false, in_url_func = false)
			}
			strings.write_byte(m.sb, '{')
			_emit_block_items(m, n.items, is_top_level = false)
			strings.write_byte(m.sb, '}')

		case ^css_ast.Font_Feature_Values_Rule,
		     ^css_ast.Font_Feature_Block_Rule,
		     ^css_ast.Page_Rule,
		     ^css_ast.Page_Margin_Rule,
		     ^css_ast.Viewport_Rule,
		     ^css_ast.Css_Module_Value_Rule,
		     ^css_ast.Tailwind_At_Rule,
		     ^css_ast.Unknown_At_Rule,
		     ^css_ast.Bogus_Rule,
		     ^css_ast.Bogus_Decl,
		     ^css_ast.Bogus_At_Rule:
			if raw, ok := source.slice(m.sf, css_ast.block_item_span(item)); ok {
				strings.write_string(m.sb, raw)
			}
		}
	}
}

@(private = "file")
_emit_decl_list :: proc(m: ^_Css_Minifier, decls: []^css_ast.Declaration) {
	first := true
	for d in decls {
		if d == nil {
			continue
		}
		if !first {
			strings.write_byte(m.sb, ';')
		}
		_emit_declaration(m, d)
		first = false
	}
}

@(private = "file")
_emit_declaration :: proc(m: ^_Css_Minifier, decl: ^css_ast.Declaration) {
	if decl == nil {
		return
	}
	strings.write_string(m.sb, decl.name)
	strings.write_byte(m.sb, ':')
	_emit_values(m, decl.values, in_math_func = false, in_url_func = false)
	if .Is_Important in decl.flags {
		strings.write_string(m.sb, "!important")
	}
}

@(private = "file")
_emit_layer_name :: proc(m: ^_Css_Minifier, name: css_ast.Layer_Name) {
	for seg, i in name.parts {
		if i > 0 {
			strings.write_byte(m.sb, '.')
		}
		strings.write_string(m.sb, seg)
	}
}

@(private = "file")
_emit_keyframes_rule :: proc(m: ^_Css_Minifier, r: ^css_ast.Keyframes_Rule) {
	#partial switch r.at_kind {
	case .Webkit_Keyframes:
		strings.write_string(m.sb, "@-webkit-keyframes ")
	case .Moz_Keyframes:
		strings.write_string(m.sb, "@-moz-keyframes ")
	case .Ms_Keyframes:
		strings.write_string(m.sb, "@-ms-keyframes ")
	case .O_Keyframes:
		strings.write_string(m.sb, "@-o-keyframes ")
	case:
		strings.write_string(m.sb, "@keyframes ")
	}
	strings.write_string(m.sb, r.name)
	strings.write_byte(m.sb, '{')
	for blk in r.blocks {
		for stop, si in blk.selectors {
			if si > 0 {
				strings.write_byte(m.sb, ',')
			}
			switch stop.kind {
			case .From:
				strings.write_string(m.sb, "0%")
			case .To:
				strings.write_string(m.sb, "to")
			case .Percentage:
				if stop.percentage == 100 {
					strings.write_string(m.sb, "to")
				} else {
					_write_compact_f64(m.sb, stop.percentage)
					strings.write_byte(m.sb, '%')
				}
			case .Named_Range:
				if raw, ok := source.slice(m.sf, stop.span); ok {
					strings.write_string(m.sb, raw)
				}
			case .Bogus:
				if raw, ok := source.slice(m.sf, stop.span); ok {
					strings.write_string(m.sb, raw)
				}
			}
		}
		strings.write_byte(m.sb, '{')
		_emit_decl_list(m, blk.declarations)
		strings.write_byte(m.sb, '}')
	}
	strings.write_byte(m.sb, '}')
}

// --- Structured `@supports` & `@container` Condition Emitters ---

@(private = "file", require_results)
_supports_cond_needs_leading_space :: proc "contextless" (c: css_ast.Supports_Condition) -> bool {
	switch n in c {
	case ^css_ast.Supports_Not:
		return true
	case ^css_ast.Supports_Binary:
		return _supports_cond_needs_leading_space(n.left)
	case ^css_ast.Supports_Decl:
		return false
	case ^css_ast.Supports_Feature_Test:
		return len(n.name) > 0
	}
	return false
}

@(private = "file")
_emit_supports_condition :: proc(m: ^_Css_Minifier, c: css_ast.Supports_Condition) {
	switch n in c {
	case ^css_ast.Supports_Not:
		if n == nil {
			return
		}
		strings.write_string(m.sb, "not ")
		need_parens := _supports_is_compound(n.inner)
		if need_parens {
			strings.write_byte(m.sb, '(')
		}
		_emit_supports_condition(m, n.inner)
		if need_parens {
			strings.write_byte(m.sb, ')')
		}

	case ^css_ast.Supports_Binary:
		if n == nil {
			return
		}
		left_wrap := _supports_needs_child_parens(n.left, n.op)
		if left_wrap {
			strings.write_byte(m.sb, '(')
		}
		_emit_supports_condition(m, n.left)
		if left_wrap {
			strings.write_byte(m.sb, ')')
		}

		strings.write_string(m.sb, " and " if n.op == .And else " or ")

		right_wrap := _supports_needs_child_parens(n.right, n.op)
		if right_wrap {
			strings.write_byte(m.sb, '(')
		}
		_emit_supports_condition(m, n.right)
		if right_wrap {
			strings.write_byte(m.sb, ')')
		}

	case ^css_ast.Supports_Decl:
		if n == nil || n.decl == nil {
			return
		}
		strings.write_byte(m.sb, '(')
		_emit_declaration(m, n.decl)
		strings.write_byte(m.sb, ')')

	case ^css_ast.Supports_Feature_Test:
		if n == nil {
			return
		}
		if len(n.name) > 0 {
			strings.write_string(m.sb, n.name)
		}
		strings.write_byte(m.sb, '(')
		if n.kind == .Selector && n.selector != nil {
			_emit_complex_selector(m, n.selector^)
		} else {
			_emit_values(m, n.values, in_math_func = false, in_url_func = false)
		}
		strings.write_byte(m.sb, ')')
	}
}

@(private = "file", require_results)
_supports_is_compound :: proc "contextless" (c: css_ast.Supports_Condition) -> bool {
	#partial switch _ in c {
	case ^css_ast.Supports_Not, ^css_ast.Supports_Binary:
		return true
	}
	return false
}

@(private = "file", require_results)
_supports_needs_child_parens :: proc "contextless" (c: css_ast.Supports_Condition, parent_op: css_ast.Logical_Op) -> bool {
	#partial switch n in c {
	case ^css_ast.Supports_Not:
		return true
	case ^css_ast.Supports_Binary:
		return n != nil && n.op != parent_op
	}
	return false
}

@(private = "file", require_results)
_container_cond_needs_leading_space :: proc "contextless" (c: css_ast.Container_Condition) -> bool {
	switch n in c {
	case ^css_ast.Container_Not:
		return true
	case ^css_ast.Container_Binary:
		return _container_cond_needs_leading_space(n.left)
	case ^css_ast.Container_Size_Query:
		return false
	case ^css_ast.Container_Style_Query,
	     ^css_ast.Container_Scroll_State_Query,
	     ^css_ast.Container_Anchored_Query:
		return true
	}
	return false
}

@(private = "file")
_emit_container_condition :: proc(m: ^_Css_Minifier, c: css_ast.Container_Condition) {
	switch n in c {
	case ^css_ast.Container_Not:
		if n == nil {
			return
		}
		strings.write_string(m.sb, "not ")
		need_parens := _container_is_compound(n.inner)
		if need_parens {
			strings.write_byte(m.sb, '(')
		}
		_emit_container_condition(m, n.inner)
		if need_parens {
			strings.write_byte(m.sb, ')')
		}

	case ^css_ast.Container_Binary:
		if n == nil {
			return
		}
		left_wrap := _container_needs_child_parens(n.left, n.op)
		if left_wrap {
			strings.write_byte(m.sb, '(')
		}
		_emit_container_condition(m, n.left)
		if left_wrap {
			strings.write_byte(m.sb, ')')
		}

		strings.write_string(m.sb, " and " if n.op == .And else " or ")

		right_wrap := _container_needs_child_parens(n.right, n.op)
		if right_wrap {
			strings.write_byte(m.sb, '(')
		}
		_emit_container_condition(m, n.right)
		if right_wrap {
			strings.write_byte(m.sb, ')')
		}

	case ^css_ast.Container_Size_Query:
		if n == nil {
			return
		}
		strings.write_byte(m.sb, '(')
		_emit_values(m, n.values, in_math_func = false, in_url_func = false)
		strings.write_byte(m.sb, ')')

	case ^css_ast.Container_Style_Query:
		if n == nil {
			return
		}
		strings.write_string(m.sb, "style(")
		if n.kind == .Decl && n.decl != nil {
			_emit_declaration(m, n.decl)
		} else {
			_emit_values(m, n.values, in_math_func = false, in_url_func = false)
		}
		strings.write_byte(m.sb, ')')

	case ^css_ast.Container_Scroll_State_Query:
		if n == nil {
			return
		}
		strings.write_string(m.sb, "scroll-state(")
		_emit_values(m, n.values, in_math_func = false, in_url_func = false)
		strings.write_byte(m.sb, ')')

	case ^css_ast.Container_Anchored_Query:
		if n == nil {
			return
		}
		strings.write_string(m.sb, "anchored(")
		_emit_values(m, n.values, in_math_func = false, in_url_func = false)
		strings.write_byte(m.sb, ')')
	}
}

@(private = "file", require_results)
_container_is_compound :: proc "contextless" (c: css_ast.Container_Condition) -> bool {
	#partial switch _ in c {
	case ^css_ast.Container_Not, ^css_ast.Container_Binary:
		return true
	}
	return false
}

@(private = "file", require_results)
_container_needs_child_parens :: proc "contextless" (c: css_ast.Container_Condition, parent_op: css_ast.Logical_Op) -> bool {
	#partial switch n in c {
	case ^css_ast.Container_Not:
		return true
	case ^css_ast.Container_Binary:
		return n != nil && n.op != parent_op
	}
	return false
}

// --- Minified Selector Emitter ---

@(private = "file")
_emit_selector_list :: proc(m: ^_Css_Minifier, sels: []css_ast.Complex_Selector) {
	for sel, i in sels {
		if i > 0 {
			strings.write_byte(m.sb, ',')
		}
		_emit_complex_selector(m, sel)
	}
}

@(private = "file")
_emit_complex_selector :: proc(m: ^_Css_Minifier, sel: css_ast.Complex_Selector) {
	for comp, idx in sel.compounds {
		_emit_combinator(m, comp.combinator_before, is_leading = idx == 0)
		_emit_compound_selector(m, comp)
	}
}

@(private = "file")
_emit_combinator :: proc(m: ^_Css_Minifier, comb: css_ast.Combinator, is_leading: bool) {
	switch comb {
	case .None:
	case .Descendant:
		if !is_leading {
			strings.write_byte(m.sb, ' ')
		}
	case .Child:
		strings.write_byte(m.sb, '>')
	case .Next_Sibling:
		strings.write_byte(m.sb, '+')
	case .Subsequent_Sibling:
		strings.write_byte(m.sb, '~')
	case .Column:
		strings.write_string(m.sb, "||")
	case .Deep_Vue:
		strings.write_string(m.sb, ">>>")
	}
}

@(private = "file")
_emit_compound_selector :: proc(m: ^_Css_Minifier, comp: css_ast.Compound_Selector) {
	if comp.type_sel != nil {
		if .Has_Ns in comp.type_sel.flags {
			strings.write_string(m.sb, comp.type_sel.ns)
			strings.write_byte(m.sb, '|')
		}
		strings.write_string(m.sb, comp.type_sel.name)
	}

	for sub in comp.sub_selectors {
		switch s in sub {
		case ^css_ast.Type_Selector:
			if s == nil {
				continue
			}
			if .Has_Ns in s.flags {
				strings.write_string(m.sb, s.ns)
				strings.write_byte(m.sb, '|')
			}
			strings.write_string(m.sb, s.name)

		case ^css_ast.Id_Selector:
			if s == nil {
				continue
			}
			strings.write_byte(m.sb, '#')
			strings.write_string(m.sb, s.name)

		case ^css_ast.Class_Selector:
			if s == nil {
				continue
			}
			strings.write_byte(m.sb, '.')
			strings.write_string(m.sb, s.name)

		case ^css_ast.Nesting_Selector:
			if s != nil {
				strings.write_byte(m.sb, '&')
			}

		case ^css_ast.Attr_Selector:
			if s == nil {
				continue
			}
			strings.write_byte(m.sb, '[')
			if .Has_Ns in s.flags {
				strings.write_string(m.sb, s.ns)
				strings.write_byte(m.sb, '|')
			}
			strings.write_string(m.sb, s.name)
			if s.matcher != .None {
				switch s.matcher {
				case .None:
				case .Exact:
					strings.write_byte(m.sb, '=')
				case .Includes:
					strings.write_string(m.sb, "~=")
				case .Dash_Match:
					strings.write_string(m.sb, "|=")
				case .Prefix:
					strings.write_string(m.sb, "^=")
				case .Suffix:
					strings.write_string(m.sb, "$=")
				case .Substring:
					strings.write_string(m.sb, "*=")
				}
				if raw_val, ok := source.slice(m.sf, s.value_span); ok && len(raw_val) > 0 {
					strings.write_string(m.sb, raw_val)
				} else {
					strings.write_string(m.sb, s.value)
				}
				switch s.modifier {
				case .None:
				case .I:
					strings.write_string(m.sb, " i")
				case .S:
					strings.write_string(m.sb, " s")
				}
			}
			strings.write_byte(m.sb, ']')

		case ^css_ast.Pseudo_Class_Selector:
			if s == nil {
				continue
			}
			strings.write_byte(m.sb, ':')
			strings.write_string(m.sb, s.name)
			if .Functional in s.flags {
				strings.write_byte(m.sb, '(')
				_emit_pseudo_arg(m, s.arg)
				strings.write_byte(m.sb, ')')
			}

		case ^css_ast.Pseudo_Element_Selector:
			if s == nil {
				continue
			}
			strings.write_string(m.sb, ":" if .Legacy_Single in s.flags else "::")
			strings.write_string(m.sb, s.name)
			if .Functional in s.flags {
				strings.write_byte(m.sb, '(')
				_emit_pseudo_arg(m, s.arg)
				strings.write_byte(m.sb, ')')
			}

		case ^css_ast.Bogus_Sub_Selector:
			if s != nil {
				if raw, ok := source.slice(m.sf, s.span); ok {
					strings.write_string(m.sb, raw)
				}
			}
		}
	}
}

@(private = "file")
_emit_pseudo_arg :: proc(m: ^_Css_Minifier, arg: css_ast.Pseudo_Arg) {
	switch arg.form {
	case .None:
	case .Selector_List:
		_emit_selector_list(m, arg.data.selectors)
	case .Nth:
		nth := arg.data.nth
		if nth == nil {
			return
		}
		if .Is_Odd in nth.flags {
			strings.write_string(m.sb, "odd")
		} else if .Is_Even in nth.flags {
			strings.write_string(m.sb, "even")
		} else if nth.a == 0 {
			tmp: [16]u8 = ---
			strings.write_string(m.sb, strconv.write_int(tmp[:], i64(nth.b), 10))
		} else {
			if nth.a == 1 {
				strings.write_byte(m.sb, 'n')
			} else if nth.a == -1 {
				strings.write_string(m.sb, "-n")
			} else {
				tmp: [16]u8 = ---
				strings.write_string(m.sb, strconv.write_int(tmp[:], i64(nth.a), 10))
				strings.write_byte(m.sb, 'n')
			}
			if nth.b > 0 {
				tmp: [16]u8 = ---
				strings.write_byte(m.sb, '+')
				strings.write_string(m.sb, strconv.write_int(tmp[:], i64(nth.b), 10))
			} else if nth.b < 0 {
				tmp: [16]u8 = ---
				strings.write_string(m.sb, strconv.write_int(tmp[:], i64(nth.b), 10))
			}
		}
		if len(nth.of_selectors) > 0 {
			strings.write_string(m.sb, " of ")
			_emit_selector_list(m, nth.of_selectors)
		}
	case .Values:
		_emit_values(m, arg.data.values, in_math_func = false, in_url_func = false)
	}
}

// --- Value Minification (`calc(...)` Constant Folding + `#aabbcc` Hex Shortening) ---

@(private = "file")
_emit_values :: proc(
	m: ^_Css_Minifier,
	vals: []css_ast.Component_Value,
	in_math_func: bool,
	in_url_func: bool,
) {
	for cv, i in vals {
		if i > 0 && _need_space_between(vals[i - 1], cv, in_math_func) {
			strings.write_byte(m.sb, ' ')
		}

		switch cv.kind {
		case .Hash:
			if !m.opts.disable_hex_shortening && !in_url_func {
				if color, ok := css_values.parse_color(nil, vals[i:i + 1], m.sf); ok && color.kind == .Hex {
					raw, _ := source.slice(m.sf, cv.span)
					_write_shortened_hex(m, color, len(raw))
					continue
				}
			}
			if raw, ok := source.slice(m.sf, cv.span); ok {
				strings.write_string(m.sb, raw)
			}

		case .Function:
			fn := cv.payload.func
			if fn == nil {
				continue
			}
			_, is_math := css_values.lookup_math_func(fn.name)
			if is_math && !m.opts.disable_calc_folding && m.a != nil {
				if expr, parse_ok := css_values.parse_math_expr(m.a, cv, m.sf); parse_ok && expr != nil {
					if simp, simp_ok := css_values.simplify_math_expr(expr); simp_ok {
						if !math.is_nan(simp.value) && !math.is_inf(simp.value, 0) {
							_write_simplified_value(m.sb, simp)
							m.stats.calc_folded += 1
							continue
						}
					}
				}
			}
			strings.write_string(m.sb, fn.name)
			strings.write_byte(m.sb, '(')
			_emit_values(m, fn.args, in_math_func = is_math || in_math_func, in_url_func = css_syntax.ascii_ieq(fn.name, "url"))
			strings.write_byte(m.sb, ')')

		case .Simple_Block:
			blk := cv.payload.block
			if blk == nil {
				continue
			}
			open_ch, close_ch: u8
			switch blk.delim {
			case .None, .Paren:
				open_ch, close_ch = '(', ')'
			case .Brack:
				open_ch, close_ch = '[', ']'
			case .Curly:
				open_ch, close_ch = '{', '}'
			}
			strings.write_byte(m.sb, open_ch)
			_emit_values(m, blk.values, in_math_func = in_math_func, in_url_func = in_url_func)
			strings.write_byte(m.sb, close_ch)

		case .If_Function:
			if_fn := cv.payload.if_fn
			if if_fn == nil {
				continue
			}
			strings.write_string(m.sb, "if(")
			for br, bi in if_fn.branches {
				if bi > 0 {
					strings.write_byte(m.sb, ';')
				}
				_emit_values(m, br.test_values, in_math_func = false, in_url_func = false)
				strings.write_byte(m.sb, ':')
				_emit_values(m, br.result_values, in_math_func = false, in_url_func = false)
			}
			strings.write_byte(m.sb, ')')

		case .Attr_Function:
			if raw, ok := source.slice(m.sf, cv.span); ok {
				strings.write_string(m.sb, raw)
			}

		case .Ident,
		     .Dashed_Ident,
		     .String,
		     .Number,
		     .Percentage,
		     .Dimension,
		     .Url,
		     .Unicode_Range,
		     .Delim,
		     .At_Keyword,
		     .Bogus:
			if raw, ok := source.slice(m.sf, cv.span); ok {
				strings.write_string(m.sb, raw)
			}
		}
	}
}

@(private = "file", require_results)
_need_space_between :: proc "contextless" (
	prev: css_ast.Component_Value,
	cur: css_ast.Component_Value,
	in_math_func: bool,
) -> bool {
	if !(.Preceding_Whitespace in cur.flags) {
		return false
	}
	// Inside `calc(...)` / math functions, CSS Values L4 requires spaces around binary `+` and `-`.
	if in_math_func {
		if (prev.kind == .Delim && (prev.delim == '+' || prev.delim == '-')) ||
		   (cur.kind == .Delim && (cur.delim == '+' || cur.delim == '-')) {
			return true
		}
	}
	// Strip spaces adjacent to safe separator punctuation (`,`, `:`, `;`, `/`).
	if _is_tight_punct(prev) || _is_tight_punct(cur) {
		return false
	}
	return true
}

@(private = "file", require_results)
_is_tight_punct :: #force_inline proc "contextless" (cv: css_ast.Component_Value) -> bool {
	return cv.kind == .Delim && (cv.delim == ',' || cv.delim == ':' || cv.delim == ';' || cv.delim == '/')
}

@(private = "file")
_write_shortened_hex :: proc(m: ^_Css_Minifier, color: css_values.Css_Color, orig_len: int) {
	r, g, b, al := color.rgba[0], color.rgba[1], color.rgba[2], color.rgba[3]
	strings.write_byte(m.sb, '#')

	if !color.has_alpha || al == 0xFF {
		if _byte_has_equal_nibbles(r) && _byte_has_equal_nibbles(g) && _byte_has_equal_nibbles(b) {
			strings.write_byte(m.sb, _HEX_LOWER[r & 0xF])
			strings.write_byte(m.sb, _HEX_LOWER[g & 0xF])
			strings.write_byte(m.sb, _HEX_LOWER[b & 0xF])
			if orig_len > 4 {
				m.stats.hex_shortened += 1
			}
			return
		}
		_write_hex_byte(m.sb, r)
		_write_hex_byte(m.sb, g)
		_write_hex_byte(m.sb, b)
		if orig_len > 7 {
			m.stats.hex_shortened += 1
		}
		return
	}

	if _byte_has_equal_nibbles(r) &&
	   _byte_has_equal_nibbles(g) &&
	   _byte_has_equal_nibbles(b) &&
	   _byte_has_equal_nibbles(al) {
		strings.write_byte(m.sb, _HEX_LOWER[r & 0xF])
		strings.write_byte(m.sb, _HEX_LOWER[g & 0xF])
		strings.write_byte(m.sb, _HEX_LOWER[b & 0xF])
		strings.write_byte(m.sb, _HEX_LOWER[al & 0xF])
		if orig_len > 5 {
			m.stats.hex_shortened += 1
		}
		return
	}

	_write_hex_byte(m.sb, r)
	_write_hex_byte(m.sb, g)
	_write_hex_byte(m.sb, b)
	_write_hex_byte(m.sb, al)
}

@(private = "file", require_results)
_byte_has_equal_nibbles :: #force_inline proc "contextless" (v: u8) -> bool {
	return (v >> 4) == (v & 0xF)
}

@(private = "file")
_write_hex_byte :: #force_inline proc(sb: ^strings.Builder, v: u8) {
	strings.write_byte(sb, _HEX_LOWER[v >> 4])
	strings.write_byte(sb, _HEX_LOWER[v & 0xF])
}

@(private = "file")
_write_simplified_value :: proc(sb: ^strings.Builder, sv: css_values.Simplified_Value) {
	_write_compact_f64(sb, sv.value)
	switch sv.kind {
	case .Number:
	case .Percentage:
		strings.write_byte(sb, '%')
	case .Dimension:
		strings.write_string(sb, _UNIT_NAMES[sv.unit])
	}
}

@(private = "file")
_write_compact_f64 :: proc(sb: ^strings.Builder, val: f64) {
	v := 0.0 if val == 0.0 else val
	buf: [64]u8 = ---
	s, ok := strconv.write_float(buf[:], v, 'f', -1, 64, flags = {})
	if !ok {
		strings.write_byte(sb, '0')
		return
	}
	strings.write_string(sb, s)
}
