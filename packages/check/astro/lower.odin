#+vet explicit-allocators
package astro_check

import "core:mem"
import "core:slice"
import "core:strings"
import "mimir:arena"
import js_ast "mimir:ast"
import "mimir:diag"
import js_sem "mimir:semantic"
import sp "mimir:span"
import "mimir:syntax"
import astro "../../astro"

// Output of lowering a parsed Astro component into pure TypeScript (no JSX).
Lower_Result :: struct {
	ts_text:              string,
	span_map:             Span_Map,
	has_props:            bool,
	has_generic_props:    bool,
	has_get_static_paths: bool,
	oom_hit:              bool,
}

// Lower a parsed Astro component `doc` into pure, syntax-valid TypeScript with a sorted
// byte-span map (`Span_Map`) and suppressed synthetic ignore ranges (`Ignore_Range`).
// Final `ts_text`, `span_map.entries`, and `span_map.ignore_ranges` are allocated in `a`.
@(require_results)
lower_astro_to_ts :: proc(
	a: ^arena.Arena,
	doc: ^astro.Document,
	raw_text: string,
	file_path: string = "",
	scratch_alloc: mem.Allocator = context.allocator,
	sem: ^astro.Semantic_Model = nil,
	diags: ^diag.Diag_Bag = nil,
	source_id: sp.Source_Id = sp.SOURCE_ID_NONE,
) -> Lower_Result {
	if a == nil {
		return Lower_Result{oom_hit = true}
	}
	if doc == nil {
		return Lower_Result{}
	}

	init_cap := max(len(raw_text) * 2 + 256, 512)
	buf, berr := make([dynamic]u8, 0, init_cap, scratch_alloc)
	if berr != .None {
		return Lower_Result{oom_hit = true}
	}
	defer delete(buf)

	entries, eerr := make([dynamic]Span_Map_Entry, 0, 64, scratch_alloc)
	if eerr != .None {
		return Lower_Result{oom_hit = true}
	}
	defer delete(entries)

	ignore_ranges, ierr := make([dynamic]Ignore_Range, 0, 16, scratch_alloc)
	if ierr != .None {
		return Lower_Result{oom_hit = true}
	}
	defer delete(ignore_ranges)

	host_scratch, herr := make([dynamic]^js_ast.Host_Expr, 0, 0, scratch_alloc)
	if herr != .None {
		return Lower_Result{oom_hit = true}
	}
	defer delete(host_scratch)

	deferred_scripts, dserr := make([dynamic]_Deferred_Script, 0, 0, scratch_alloc)
	if dserr != .None {
		return Lower_Result{oom_hit = true}
	}
	defer delete(deferred_scripts)

	e := _Emitter{
		scratch_alloc    = scratch_alloc,
		raw_text         = raw_text,
		base_offset      = doc.span.start,
		buf              = buf,
		entries          = entries,
		ignore_ranges    = ignore_ranges,
		host_scratch     = host_scratch,
		deferred_scripts = deferred_scripts,
		sem              = sem,
		diags            = diags,
		source_id        = source_id,
	}
	defer {
		buf = e.buf
		entries = e.entries
		ignore_ranges = e.ignore_ranges
		host_scratch = e.host_scratch
		deferred_scripts = e.deferred_scripts
	}

	// 1. Analyze frontmatter AST for Props, generic Props<T>, getStaticPaths, top-level returns,
	//    and top-level declared names (for collision-safe component export & script isolation).
	fm_meta := _Frontmatter_Meta{}
	fm_all_names, fan_err := make(map[string]struct{}, 32, scratch_alloc)
	if fan_err != .None {
		return Lower_Result{oom_hit = true}
	}
	defer delete(fm_all_names)

	fm_value_names, fvn_err := make([dynamic]string, 0, 16, scratch_alloc)
	if fvn_err != .None {
		return Lower_Result{oom_hit = true}
	}
	defer delete(fm_value_names)

	fm_value_seen, fvs_err := make(map[string]struct{}, 16, scratch_alloc)
	if fvs_err != .None {
		return Lower_Result{oom_hit = true}
	}
	defer delete(fm_value_seen)

	top_returns, tr_err := make([dynamic]^js_ast.Return_Stmt, 0, 4, scratch_alloc)
	if tr_err != .None {
		return Lower_Result{oom_hit = true}
	}
	defer delete(top_returns)

	fm_meta.all_names = &fm_all_names
	fm_meta.value_names = &fm_value_names
	fm_meta.value_seen = &fm_value_seen
	fm_meta.top_returns = &top_returns

	// Reserve ambient Astro globals in the frontmatter value shadow set so client `<script>` blocks
	// cannot silently read server-only `Astro` or `Fragment`.
	_record_fm_value(&fm_meta, "Astro")
	_record_fm_value(&fm_meta, "Fragment")

	if doc.frontmatter != nil && doc.frontmatter.program != nil {
		_analyze_frontmatter(&fm_meta, doc.frontmatter.program)
	}

	// 2. Emit frontmatter verbatim at module top level (rewriting top-level `return` at depth 0).
	if doc.frontmatter != nil && !sp.is_empty(doc.frontmatter.content_span) {
		_emit_frontmatter(&e, doc.frontmatter, top_returns[:])
	}

	// 3. Hoist static `import` statements from processed/module `<script>` blocks to module top level
	//    (aliasing any imported local bindings that collide with frontmatter or earlier scripts).
	script_plans: [dynamic]_Script_Plan
	if len(doc.scripts) > 0 {
		sp_arr, sp_err := make([dynamic]_Script_Plan, len(doc.scripts), scratch_alloc)
		if sp_err != .None {
			return Lower_Result{oom_hit = true}
		}
		script_plans = sp_arr
	}
	defer {
		for &pl in script_plans {
			delete(pl.local_names)
			delete(pl.aliases)
		}
		delete(script_plans)
	}

	if len(doc.scripts) > 0 && !e.oom_hit {
		_hoist_script_imports(&e, doc.scripts, &fm_all_names, script_plans[:])
	}

	// 4. Derive collision-safe component function name from `file_path`.
	comp_name_buf: [128]u8 = ---
	comp_name := _derive_comp_name(file_path, &fm_all_names, comp_name_buf[:])

	// 5. Emit `getStaticPaths` helper types when `getStaticPaths` is exported.
	if fm_meta.has_get_static_paths && !e.oom_hit {
		_emit_get_static_paths_helpers(&e, fm_meta.gsp_local_name)
	}

	// 6. Emit per-file `Fragment` and `Astro` bindings when `Props` or `getStaticPaths` is present.
	if (fm_meta.has_props || fm_meta.has_get_static_paths) && !e.oom_hit {
		_emit_str(&e, "declare const Fragment: any;\n")
		_emit_str(&e, "declare const Astro: Readonly<import(\"astro\").AstroGlobal<")
		if fm_meta.has_generic_props && fm_meta.props_type_params != nil {
			_emit_str(&e, "Props<")
			_emit_generic_props_internal_args(&e, fm_meta.props_type_params.params)
			_emit_byte(&e, '>')
		} else if fm_meta.has_props {
			_emit_str(&e, "Props")
		} else {
			_emit_str(&e, "ASTRO__Get<ASTRO__MergeUnion<ASTRO__InferredGetStaticPath>, \"props\", Record<string, any>>")
		}
		_emit_str(&e, ", typeof ")
		_emit_str(&e, comp_name)
		if fm_meta.has_get_static_paths {
			_emit_str(&e, ", ASTRO__Get<ASTRO__MergeUnion<ASTRO__InferredGetStaticPath>, \"params\", Record<string, string | undefined>>")
		}
		_emit_str(&e, ">>;\n")
	}

	// 7. Emit collision-safe default component export function signature.
	if !e.oom_hit {
		if !fm_meta.has_default_export {
			_emit_str(&e, "export default ")
		}
		_emit_str(&e, "function ")
		_emit_str(&e, comp_name)
		if fm_meta.has_generic_props && fm_meta.props_type_params != nil {
			_emit_generic_param_decl(&e, fm_meta.props_type_params)
		}
		_emit_str(&e, "(_props: ")
		if fm_meta.has_generic_props && fm_meta.props_type_params != nil {
			_emit_str(&e, "Props<")
			_emit_generic_param_names(&e, fm_meta.props_type_params.params)
			_emit_byte(&e, '>')
		} else if fm_meta.has_props {
			_emit_str(&e, "Props")
		} else if fm_meta.has_get_static_paths {
			_emit_str(&e, "ASTRO__Get<ASTRO__MergeUnion<ASTRO__InferredGetStaticPath>, \"props\", Record<string, any>>")
		} else {
			_emit_str(&e, "Record<string, any>")
		}
		_emit_str(&e, "): any {}\n")
	}

	// 8. Lower template body inside `async function __mimir_astro_template() { ... }`.
	if !e.oom_hit {
		// Map `^astro.Script_Block` -> index in `script_plans` so template lowering emits
		// opening attrs + isolated script bodies right in document order.
		script_index_map: map[^astro.Script_Block]int
		if len(doc.scripts) > 0 {
			sm, sm_err := make(map[^astro.Script_Block]int, len(doc.scripts), scratch_alloc)
			if sm_err != .None {
				e.oom_hit = true
			} else {
				for sb, idx in doc.scripts {
					sm[sb] = idx
				}
				script_index_map = sm
			}
		}
		defer delete(script_index_map)

		e.fm_value_names = fm_value_names[:]
		e.script_plans = script_plans[:]
		e.script_index_map = &script_index_map

		_emit_str(&e, "const __mimir_astro_template = async () => {\n")
		_lower_nodes_stmt(&e, doc.children, 0)
		_emit_str(&e, "};\nvoid __mimir_astro_template;\n")

		// 9. Emit deferred `<script>` namespaces for scripts with aliased colliding imports,
		//    using first-class TS `import X = __mimir_si...;` entity aliases inside a module-level
		//    namespace so generic classes/interfaces (`Box<T>`), namespace imports (`ns.Foo`), and
		//    value-only TS2749 diagnostics all work with 100% fidelity.
		for ds in e.deferred_scripts {
			if e.oom_hit {
				break
			}
			_emit_deferred_script_namespace(&e, ds)
		}
	}

	if e.oom_hit {
		return Lower_Result{
			has_props            = fm_meta.has_props,
			has_generic_props    = fm_meta.has_generic_props,
			has_get_static_paths = fm_meta.has_get_static_paths,
			oom_hit              = true,
		}
	}

	ts_text, terr := arena.alloc_string(a, string(e.buf[:]))
	if terr != nil {
		return Lower_Result{oom_hit = true}
	}
	final_entries, fe_err := arena.alloc_slice_clone(a, e.entries[:])
	if fe_err != nil {
		return Lower_Result{oom_hit = true}
	}
	final_ignores, fi_err := arena.alloc_slice_clone(a, e.ignore_ranges[:])
	if fi_err != nil {
		return Lower_Result{oom_hit = true}
	}

	return Lower_Result{
		ts_text = ts_text,
		span_map = Span_Map{
			entries       = final_entries,
			ignore_ranges = final_ignores,
		},
		has_props            = fm_meta.has_props,
		has_generic_props    = fm_meta.has_generic_props,
		has_get_static_paths = fm_meta.has_get_static_paths,
		oom_hit              = false,
	}
}

// =============================================================================
// Internal Emitter & Metadata Types
// =============================================================================

@(private = "file")
_MAX_LOWER_DEPTH :: u32(512)

@(private = "file")
_Script_Alias :: struct {
	local_name: string,
	sidx:       u32,
	alias_id:   u32,
	span:       sp.Span,
	is_type:    bool,
}

@(private = "file")
_Script_Plan :: struct {
	local_names: map[string]struct{},
	aliases:     [dynamic]_Script_Alias,
	has_imports: bool,
}

@(private = "file")
_Frontmatter_Meta :: struct {
	has_props:            bool,
	has_generic_props:    bool,
	has_get_static_paths: bool,
	has_default_export:   bool,
	gsp_local_name:       string,
	props_type_params:    ^js_ast.Ts_Type_Parameter_Declaration,
	all_names:            ^map[string]struct{},
	value_names:          ^[dynamic]string,
	value_seen:           ^map[string]struct{},
	top_returns:          ^[dynamic]^js_ast.Return_Stmt,
}

@(private = "file")
_Deferred_Script :: struct {
	sb:         ^astro.Script_Block,
	plan:       ^_Script_Plan,
	script_idx: int,
	ns_id:      u32,
	dv_id:      u32,
	has_dv_var: bool,
	dv_dir:     ^astro.Directive,
}

@(private = "file")
_Emitter :: struct {
	scratch_alloc:    mem.Allocator,
	raw_text:         string,
	base_offset:      u32,
	buf:              [dynamic]u8,
	entries:          [dynamic]Span_Map_Entry,
	ignore_ranges:    [dynamic]Ignore_Range,
	host_scratch:     [dynamic]^js_ast.Host_Expr,
	deferred_scripts: [dynamic]_Deferred_Script,
	fm_value_names:   []string,
	script_plans:     []_Script_Plan,
	script_index_map: ^map[^astro.Script_Block]int,
	sem:              ^astro.Semantic_Model,
	diags:            ^diag.Diag_Bag,
	source_id:        sp.Source_Id,
	tmp_counter:      u32,
	ignore_depth:     u32,
	oom_hit:          bool,
}

@(private = "file", require_results)
_cur_gen_pos :: #force_inline proc "contextless" (e: ^_Emitter) -> u32 {
	return u32(len(e.buf))
}

@(private = "file", require_results)
_next_tmp :: #force_inline proc "contextless" (e: ^_Emitter) -> u32 {
	id := e.tmp_counter
	e.tmp_counter += 1
	return id
}

@(private = "file")
_emit_byte :: proc(e: ^_Emitter, b: u8) {
	if e.oom_hit {
		return
	}
	if _, err := append(&e.buf, b); err != nil {
		e.oom_hit = true
	}
}

@(private = "file")
_emit_str :: proc(e: ^_Emitter, s: string) {
	if e.oom_hit || len(s) == 0 {
		return
	}
	if _, err := append(&e.buf, ..transmute([]u8)s); err != nil {
		e.oom_hit = true
	}
}

@(private = "file")
_emit_u32 :: proc(e: ^_Emitter, n: u32) {
	if e.oom_hit {
		return
	}
	var_buf: [12]u8 = ---
	v := n
	i := len(var_buf)
	if v == 0 {
		_emit_byte(e, '0')
		return
	}
	for v > 0 {
		i -= 1
		var_buf[i] = u8('0' + (v % 10))
		v /= 10
	}
	_emit_str(e, string(var_buf[i:]))
}

@(private = "file", require_results)
_slice_raw :: proc "contextless" (e: ^_Emitter, s: sp.Span) -> (text: string, ok: bool) {
	if !sp.is_valid(s) || s.start < e.base_offset {
		return "", false
	}
	lo := int(s.start - e.base_offset)
	hi := int(s.end - e.base_offset)
	if lo < 0 || hi < lo || hi > len(e.raw_text) {
		return "", false
	}
	return e.raw_text[lo:hi], true
}

@(private = "file")
_push_map_entry :: proc(e: ^_Emitter, gen_start, gen_end, orig_start, orig_end: u32) {
	if e.oom_hit || gen_end <= gen_start {
		return
	}
	if len(e.entries) > 0 && gen_start < e.entries[len(e.entries) - 1].gen_end {
		return
	}
	if _, err := append(&e.entries, Span_Map_Entry{
		gen_start  = gen_start,
		gen_end    = gen_end,
		orig_start = orig_start,
		orig_end   = orig_end,
	}); err != nil {
		e.oom_hit = true
	}
}

@(private = "file")
_emit_verbatim_span :: proc(e: ^_Emitter, orig_span: sp.Span) -> bool {
	if e.oom_hit {
		return false
	}
	txt, ok := _slice_raw(e, orig_span)
	if !ok || len(txt) == 0 {
		return false
	}
	gs := _cur_gen_pos(e)
	_emit_str(e, txt)
	ge := _cur_gen_pos(e)
	_push_map_entry(e, gs, ge, orig_span.start, orig_span.end)
	return true
}

@(private = "file")
_emit_mapped_str :: proc(e: ^_Emitter, text: string, orig_span: sp.Span) {
	if e.oom_hit || len(text) == 0 {
		return
	}
	gs := _cur_gen_pos(e)
	_emit_str(e, text)
	ge := _cur_gen_pos(e)
	if sp.is_valid(orig_span) && orig_span.end > orig_span.start {
		_push_map_entry(e, gs, ge, orig_span.start, orig_span.end)
	}
}

@(private = "file", require_results)
_begin_ignore :: proc(e: ^_Emitter) -> u32 {
	e.ignore_depth += 1
	return _cur_gen_pos(e)
}

@(private = "file")
_end_ignore :: proc(e: ^_Emitter, start: u32) {
	if e.ignore_depth == 0 {
		return
	}
	e.ignore_depth -= 1
	if e.ignore_depth > 0 || e.oom_hit {
		return
	}
	end := _cur_gen_pos(e)
	if end <= start {
		return
	}
	if len(e.ignore_ranges) > 0 && start < e.ignore_ranges[len(e.ignore_ranges) - 1].gen_end {
		return
	}
	if _, err := append(&e.ignore_ranges, Ignore_Range{
		gen_start = start,
		gen_end   = end,
	}); err != nil {
		e.oom_hit = true
	}
}

@(private = "file")
_emit_js_string_lit :: proc(e: ^_Emitter, s: string) {
	_emit_byte(e, '"')
	for i := 0; i < len(s); i += 1 {
		b := s[i]
		switch b {
		case '\\':
			_emit_str(e, "\\\\")
		case '"':
			_emit_str(e, "\\\"")
		case '\n':
			_emit_str(e, "\\n")
		case '\r':
			_emit_str(e, "\\r")
		case '\t':
			_emit_str(e, "\\t")
		case 0:
			_emit_str(e, "\\u0000")
		case 0xE2:
			if i + 2 < len(s) && s[i + 1] == 0x80 && (s[i + 2] == 0xA8 || s[i + 2] == 0xA9) {
				if s[i + 2] == 0xA8 {
					_emit_str(e, "\\u2028")
				} else {
					_emit_str(e, "\\u2029")
				}
				i += 2
			} else {
				_emit_byte(e, b)
			}
		case:
			_emit_byte(e, b)
		}
	}
	_emit_byte(e, '"')
}

@(private = "file")
_emit_js_string_lit_mapped :: proc(e: ^_Emitter, s: string, orig_span: sp.Span) {
	gs := _cur_gen_pos(e)
	_emit_js_string_lit(e, s)
	ge := _cur_gen_pos(e)
	if sp.is_valid(orig_span) && orig_span.end > orig_span.start {
		_push_map_entry(e, gs, ge, orig_span.start, orig_span.end)
	}
}

@(private = "file", require_results)
_is_valid_js_ident :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	b0 := s[0]
	if !((b0 >= 'a' && b0 <= 'z') || (b0 >= 'A' && b0 <= 'Z') || b0 == '_' || b0 == '$') {
		return false
	}
	for i := 1; i < len(s); i += 1 {
		b := s[i]
		if !((b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b == '$') {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_is_js_reserved_word :: proc "contextless" (s: string) -> bool {
	switch s {
	case "break", "case", "catch", "class", "const", "continue", "debugger", "default",
	     "delete", "do", "else", "enum", "export", "extends", "false", "finally", "for",
	     "function", "if", "import", "in", "instanceof", "new", "null", "return", "super",
	     "switch", "this", "throw", "true", "try", "typeof", "var", "void", "while", "with",
	     "yield", "let", "static", "implements", "interface", "package", "private",
	     "protected", "public", "await", "eval", "arguments":
		return true
	}
	return false
}

@(private = "file", require_results)
_is_valid_js_callee :: proc "contextless" (name: string) -> bool {
	if len(name) == 0 {
		return false
	}
	seg_start := 0
	for i := 0; i <= len(name); i += 1 {
		if i == len(name) || name[i] == '.' {
			seg := name[seg_start:i]
			if !_is_valid_js_ident(seg) {
				return false
			}
			if seg_start == 0 && _is_js_reserved_word(seg) {
				return false
			}
			seg_start = i + 1
		}
	}
	return true
}

@(private = "file")
_emit_prop_key :: proc(e: ^_Emitter, name: string, name_span: sp.Span) {
	if _is_valid_js_ident(name) {
		_emit_mapped_str(e, name, name_span)
	} else {
		_emit_js_string_lit_mapped(e, name, name_span)
	}
}

// =============================================================================
// Frontmatter Inspection: Props, Generic Props<T>, getStaticPaths, Returns
// =============================================================================

@(private = "file")
_record_fm_all :: proc(m: ^_Frontmatter_Meta, name: string) {
	if len(name) == 0 || m.all_names == nil {
		return
	}
	m.all_names^[name] = {}
}

@(private = "file")
_record_fm_value :: proc(m: ^_Frontmatter_Meta, name: string) {
	if len(name) == 0 || !_is_valid_js_ident(name) || _is_js_reserved_word(name) {
		return
	}
	_record_fm_all(m, name)
	if m.value_seen != nil {
		if _, exists := m.value_seen^[name]; exists {
			return
		}
		m.value_seen^[name] = {}
	}
	if m.value_names != nil {
		_, _ = append(m.value_names, name)
	}
}

@(private = "file")
_collect_pattern_bindings :: proc(pat: js_ast.Binding_Pattern, cb: proc(ud: rawptr, name: string), ud: rawptr, depth: u32 = 0) {
	if pat == nil || depth > 64 {
		return
	}
	#partial switch p in pat {
	case ^js_ast.Binding_Ident:
		if p != nil && len(p.name) > 0 {
			cb(ud, p.name)
		}
	case ^js_ast.Object_Pattern:
		if p != nil {
			for &pr in p.properties {
				_collect_pattern_bindings(pr.value, cb, ud, depth + 1)
			}
			if p.rest != nil {
				_collect_pattern_bindings(p.rest.argument, cb, ud, depth + 1)
			}
		}
	case ^js_ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				switch el in elem {
				case ^js_ast.Elision:
				case js_ast.Binding_Pattern:
					_collect_pattern_bindings(el, cb, ud, depth + 1)
				}
			}
			if p.rest != nil {
				_collect_pattern_bindings(p.rest.argument, cb, ud, depth + 1)
			}
		}
	case ^js_ast.Assignment_Pattern:
		if p != nil {
			_collect_pattern_bindings(p.left, cb, ud, depth + 1)
		}
	}
}

@(private = "file")
_fm_value_cb :: proc(ud: rawptr, name: string) {
	_record_fm_value((^_Frontmatter_Meta)(ud), name)
}

@(private = "file")
_gsp_check_cb :: proc(ud: rawptr, name: string) {
	m := (^_Frontmatter_Meta)(ud)
	_record_fm_value(m, name)
	if name == "getStaticPaths" {
		m.has_get_static_paths = true
		m.gsp_local_name = "getStaticPaths"
	}
}

@(private = "file", require_results)
_module_export_name_str :: proc "contextless" (men: js_ast.Module_Export_Name) -> string {
	switch v in men {
	case ^js_ast.Ident_Name:
		return v.name if v != nil else ""
	case ^js_ast.Ident_Ref:
		return v.name if v != nil else ""
	case ^js_ast.String_Literal:
		return string(v.value) if v != nil else ""
	}
	return ""
}

@(private = "file")
_record_props_decl :: proc(m: ^_Frontmatter_Meta, name: ^js_ast.Binding_Ident, tparams: ^js_ast.Ts_Type_Parameter_Declaration) {
	if name == nil || len(name.name) == 0 {
		return
	}
	_record_fm_all(m, name.name)
	if name.name == "Props" {
		m.has_props = true
		if tparams != nil && len(tparams.params) > 0 {
			m.has_generic_props = true
			m.props_type_params = tparams
		}
	}
}

@(private = "file")
_analyze_frontmatter :: proc(m: ^_Frontmatter_Meta, prog: ^js_ast.Program) {
	if prog == nil {
		return
	}

	for stmt in prog.body {
		#partial switch s in stmt {
		case ^js_ast.Ts_Interface_Declaration:
			if s != nil {
				_record_props_decl(m, s.name, s.type_parameters)
			}

		case ^js_ast.Ts_Type_Alias_Declaration:
			if s != nil {
				_record_props_decl(m, s.name, s.type_parameters)
			}

		case ^js_ast.Ts_Enum_Declaration:
			if s != nil && s.name != nil {
				_record_fm_value(m, s.name.name)
			}

		case ^js_ast.Ts_Module_Declaration:
			if s != nil {
				if id, ok := s.name.(^js_ast.Binding_Ident); ok && id != nil {
					_record_fm_all(m, id.name)
				}
			}

		case ^js_ast.Variable_Declaration:
			if s != nil {
				for &d in s.declarations {
					_collect_pattern_bindings(d.binding, _fm_value_cb, m)
				}
			}

		case ^js_ast.Function_Node:
			if s != nil && s.name != nil {
				_record_fm_value(m, s.name.name)
			}

		case ^js_ast.Class_Node:
			if s != nil && s.name != nil {
				_record_fm_value(m, s.name.name)
			}

		case ^js_ast.Import_Declaration:
			if s == nil {
				continue
			}
			for spec in s.specifiers {
				switch sp_node in spec {
				case ^js_ast.Import_Specifier:
					if sp_node == nil || sp_node.local == nil {
						continue
					}
					lname := sp_node.local.name
					if lname == "Props" {
						m.has_props = true
					}
					if s.import_kind == .Type || sp_node.import_kind == .Type {
						_record_fm_all(m, lname)
					} else {
						_record_fm_value(m, lname)
					}
				case ^js_ast.Import_Default_Specifier:
					if sp_node == nil || sp_node.local == nil {
						continue
					}
					lname := sp_node.local.name
					// Only `import type Props from "..."` counts as Astro Props type;
					// value default imports `import Props from "..."` are rejected.
					if s.import_kind == .Type {
						if lname == "Props" {
							m.has_props = true
						}
						_record_fm_all(m, lname)
					} else {
						_record_fm_value(m, lname)
					}
				case ^js_ast.Import_Namespace_Specifier:
					if sp_node == nil || sp_node.local == nil {
						continue
					}
					// `import * as Props from "..."` is NEVER an Astro Props type.
					if s.import_kind == .Type {
						_record_fm_all(m, sp_node.local.name)
					} else {
						_record_fm_value(m, sp_node.local.name)
					}
				}
			}

		case ^js_ast.Ts_Import_Equals_Declaration:
			if s != nil && s.name != nil {
				if s.import_kind == .Type {
					_record_fm_all(m, s.name.name)
				} else {
					_record_fm_value(m, s.name.name)
				}
			}

		case ^js_ast.Export_Declaration:
			if s == nil {
				continue
			}
			is_type_export := s.export_kind == .Type
			#partial switch d in s.declaration {
			case ^js_ast.Ts_Interface_Declaration:
				if d != nil {
					_record_props_decl(m, d.name, d.type_parameters)
				}
			case ^js_ast.Ts_Type_Alias_Declaration:
				if d != nil {
					_record_props_decl(m, d.name, d.type_parameters)
				}
			case ^js_ast.Ts_Enum_Declaration:
				if d != nil && d.name != nil {
					_record_fm_value(m, d.name.name)
				}
			case ^js_ast.Ts_Module_Declaration:
				if d != nil {
					if id, ok := d.name.(^js_ast.Binding_Ident); ok && id != nil {
						_record_fm_all(m, id.name)
					}
				}
			case ^js_ast.Function_Node:
				if d != nil && d.name != nil {
					_record_fm_value(m, d.name.name)
					if !is_type_export && d.name.name == "getStaticPaths" {
						m.has_get_static_paths = true
						m.gsp_local_name = "getStaticPaths"
					}
				}
			case ^js_ast.Class_Node:
				if d != nil && d.name != nil {
					_record_fm_value(m, d.name.name)
				}
			case ^js_ast.Variable_Declaration:
				if d != nil {
					cb := _fm_value_cb if is_type_export else _gsp_check_cb
					for &decl in d.declarations {
						_collect_pattern_bindings(decl.binding, cb, m)
					}
				}
			}

		case ^js_ast.Export_Named_Declaration:
			if s == nil || s.export_kind == .Type {
				continue
			}
			for spec in s.specifiers {
				if spec == nil || spec.export_kind == .Type {
					continue
				}
				exp_name := _module_export_name_str(spec.exported)
				loc_name := _module_export_name_str(spec.local)
				if len(exp_name) == 0 {
					exp_name = loc_name
				}
				if exp_name == "getStaticPaths" && len(loc_name) > 0 {
					m.has_get_static_paths = true
					m.gsp_local_name = loc_name
				}
			}

		case ^js_ast.Export_Default_Declaration:
			if s != nil {
				m.has_default_export = true
			}
		}
	}

	// Collect all top-level `return` statements at function depth 0 (preserving CFA narrowing).
	Ret_Scan :: struct {
		out:      ^[dynamic]^js_ast.Return_Stmt,
		fn_depth: u32,
	}
	rscan := Ret_Scan{out = m.top_returns}
	wctx: js_ast.Walk_Ctx
	wctx.user_data = &rscan
	v := js_ast.Visitor{
		enter_node = proc(ctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) -> js_ast.Walk_Control {
			c := (^Ret_Scan)(ctx.user_data)
			#partial switch n in node {
			case ^js_ast.Function_Node, ^js_ast.Arrow_Function_Expr, ^js_ast.Static_Block:
				c.fn_depth += 1
				return .Skip_Children
			case ^js_ast.Return_Stmt:
				if c.fn_depth == 0 && n != nil {
					_, _ = append(c.out, n)
				}
			}
			return .Continue
		},
		leave_node = proc(ctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) {
			c := (^Ret_Scan)(ctx.user_data)
			#partial switch _ in node {
			case ^js_ast.Function_Node, ^js_ast.Arrow_Function_Expr, ^js_ast.Static_Block:
				if c.fn_depth > 0 {
					c.fn_depth -= 1
				}
			}
		},
	}
	js_ast.walk_program(prog, &v, &wctx)

	if len(m.top_returns^) > 1 {
		slice.sort_by(m.top_returns[:], proc(a, b: ^js_ast.Return_Stmt) -> bool {
			return a.span.start < b.span.start
		})
	}
}

@(private = "file")
_emit_frontmatter :: proc(e: ^_Emitter, fm: ^astro.Frontmatter, top_returns: []^js_ast.Return_Stmt) {
	cspan := fm.content_span
	if sp.is_empty(cspan) {
		return
	}

	if len(top_returns) == 0 {
		_emit_verbatim_span(e, cspan)
		_emit_byte(e, '\n')
		return
	}

	cursor := cspan.start
	for rs in top_returns {
		if rs == nil || rs.span.start < cursor || rs.span.start >= cspan.end {
			continue
		}
		if rs.span.start > cursor {
			_emit_verbatim_span(e, sp.from_bounds(cursor, rs.span.start))
		}

		// Measure `return` keyword span (normally exact 6 bytes).
		kw_end := min(rs.span.start + 6, cspan.end)
		if kw_txt, ok := _slice_raw(e, sp.from_bounds(rs.span.start, kw_end)); !ok || kw_txt != "return" {
			// Handle escaped identifier fallback gracefully.
			pos := rs.span.start
			for pos < cspan.end {
				ch, ch_ok := _slice_raw(e, sp.from_bounds(pos, pos + 1))
				if !ch_ok || len(ch) == 0 {
					break
				}
				b := ch[0]
				if (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '\\' || b == '_' || b == '$' || (b >= '0' && b <= '9') {
					pos += 1
				} else {
					break
				}
			}
			kw_end = pos
		}

		kw_span := sp.from_bounds(rs.span.start, kw_end)
		if rs.argument != nil {
			// Exact 6-byte replacement (`return` -> `throw `) preserves 1:1 span mapping!
			_emit_mapped_str(e, "throw ", kw_span)
		} else {
			_emit_mapped_str(e, "throw undefined", kw_span)
		}
		cursor = kw_end
	}

	if cursor < cspan.end {
		_emit_verbatim_span(e, sp.from_bounds(cursor, cspan.end))
	}
	_emit_byte(e, '\n')
}

@(private = "file")
_emit_get_static_paths_helpers :: proc(e: ^_Emitter, gsp_local: string) {
	name := gsp_local if len(gsp_local) > 0 else "getStaticPaths"
	ig := _begin_ignore(e)
	_emit_str(e, "type ASTRO__ArrayElement<ArrayType extends readonly unknown[]> = ArrayType extends readonly (infer ElementType)[] ? ElementType : never;\n")
	_emit_str(e, "type ASTRO__Flattened<T> = T extends Array<infer U> ? ASTRO__Flattened<U> : T;\n")
	_emit_str(e, "type ASTRO__InferredGetStaticPath = ASTRO__Flattened<ASTRO__ArrayElement<Awaited<ReturnType<typeof ")
	_emit_str(e, name)
	_emit_str(e, ">>>>;\n")
	_emit_str(e, "type ASTRO__MergeUnion<T, K extends PropertyKey = T extends unknown ? keyof T : never> = T extends unknown ? T & { [P in Exclude<K, keyof T>]?: never } : never;\n")
	_emit_str(e, "type ASTRO__Get<T, K, D = never> = T extends undefined ? undefined : K extends keyof T ? T[K] : D;\n")
	_end_ignore(e, ig)
}

@(private = "file")
_emit_generic_param_decl :: proc(e: ^_Emitter, tparams: ^js_ast.Ts_Type_Parameter_Declaration) {
	if tparams == nil || len(tparams.params) == 0 {
		return
	}
	_emit_byte(e, '<')
	for &pr, idx in tparams.params {
		if pr.name == nil {
			continue
		}
		if idx > 0 {
			_emit_str(e, ", ")
		}
		if .Const in pr.flags {
			_emit_str(e, "const ")
		}
		_emit_mapped_str(e, pr.name.name, pr.name.span)
		if pr.constraint != nil {
			cspan := js_ast.ts_type_span(pr.constraint)
			if !sp.is_empty(cspan) {
				_emit_str(e, " extends ")
				_emit_verbatim_span(e, cspan)
			}
		}
		if pr.default_type != nil {
			dspan := js_ast.ts_type_span(pr.default_type)
			if !sp.is_empty(dspan) {
				_emit_str(e, " = ")
				_emit_verbatim_span(e, dspan)
			}
		}
	}
	_emit_byte(e, '>')
}

@(private = "file")
_emit_generic_param_names :: proc(e: ^_Emitter, params: []js_ast.Ts_Type_Parameter) {
	first := true
	for &pr in params {
		if pr.name == nil {
			continue
		}
		if !first {
			_emit_str(e, ", ")
		}
		first = false
		_emit_str(e, pr.name.name)
	}
}

@(private = "file", require_results)
_ts_qualified_root_ident :: proc "contextless" (q: ^js_ast.Ts_Qualified_Name) -> string {
	cur := q
	for cur != nil {
		#partial switch l in cur.left {
		case ^js_ast.Ident_Ref:
			return l.name if l != nil else ""
		case ^js_ast.Ts_Qualified_Name:
			cur = l
		case:
			return ""
		}
	}
	return ""
}

// Return true iff `ty` contains any type reference to a type parameter declared in `params`.
@(private = "file", require_results)
_ts_type_references_any_param :: proc(
	ty: js_ast.Ts_Type,
	params: []js_ast.Ts_Type_Parameter,
	alloc: mem.Allocator,
) -> bool {
	if ty == nil || len(params) == 0 {
		return false
	}
	Scan :: struct {
		params: []js_ast.Ts_Type_Parameter,
		found:  bool,
	}
	scan := Scan{params = params}
	wctx: js_ast.Walk_Ctx
	wctx.user_data = &scan
	wctx.allocator = alloc

	v := js_ast.Visitor{
		kind_filter = {.Ts_Type_Reference},
		enter_node = proc(ctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) -> js_ast.Walk_Control {
			s := (^Scan)(ctx.user_data)
			tref, ok := node.(^js_ast.Ts_Type_Reference)
			if !ok || tref == nil {
				return .Continue
			}
			rname := _ts_qualified_root_ident(tref.qualified) if tref.qualified != nil else tref.ident.name
			if len(rname) == 0 {
				return .Continue
			}
			for &tp in s.params {
				if tp.name != nil && tp.name.name == rname {
					s.found = true
					return .Stop
				}
			}
			return .Continue
		},
	}
	js_ast.walk_ts_type(ty, &v, &wctx)
	return scan.found
}

// Emit concrete fallback type arguments for `Astro.props` inside a generic `Props<T>` component:
// prefers each parameter's default type, then its `extends` constraint, then `any` —
// falling back past any default/constraint that references a type parameter from `params`
// (such as `K extends keyof T = keyof T`) so module-level `AstroGlobal<Props<...>>` never emits TS2304.
@(private = "file")
_emit_generic_props_internal_args :: proc(e: ^_Emitter, params: []js_ast.Ts_Type_Parameter) {
	first := true
	for &pr in params {
		if pr.name == nil {
			continue
		}
		if !first {
			_emit_str(e, ", ")
		}
		first = false
		if pr.default_type != nil && !_ts_type_references_any_param(pr.default_type, params, e.scratch_alloc) {
			dspan := js_ast.ts_type_span(pr.default_type)
			if !sp.is_empty(dspan) {
				_emit_verbatim_span(e, dspan)
				continue
			}
		}
		if pr.constraint != nil && !_ts_type_references_any_param(pr.constraint, params, e.scratch_alloc) {
			cspan := js_ast.ts_type_span(pr.constraint)
			if !sp.is_empty(cspan) {
				_emit_verbatim_span(e, cspan)
				continue
			}
		}
		_emit_str(e, "any")
	}
}

@(private = "file", require_results)
_derive_comp_name :: proc(
	file_path: string,
	used: ^map[string]struct{},
	buf: []u8,
) -> string {
	// Extract basename without directory and `.astro` suffix.
	base := file_path
	for i := len(base) - 1; i >= 0; i -= 1 {
		if base[i] == '/' || base[i] == '\\' {
			base = base[i + 1:]
			break
		}
	}
	if len(base) >= 6 && _eq_ascii_ci_local(base[len(base) - 6:], ".astro") {
		base = base[:len(base) - 6]
	}

	// Sanitize into a valid ASCII identifier (PascalCase-friendly, prefixing `_` for leading digits).
	w := 0
	max_base := min(len(buf) - 16, 80)
	if len(base) > 0 && w < max_base {
		if base[0] >= '0' && base[0] <= '9' {
			buf[w] = '_'
			w += 1
		}
		for i in 0 ..< len(base) {
			if w >= max_base {
				break
			}
			c := base[i]
			if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '$' {
				buf[w] = c
			} else {
				buf[w] = '_'
			}
			w += 1
		}
	}

	// Ensure non-empty and not reserved / colliding with ambient names.
	cand := string(buf[:w])
	if len(cand) == 0 || cand == "_" || _is_js_reserved_word(cand) ||
	   cand == "Astro" || cand == "Fragment" || cand == "Props" || cand == "getStaticPaths" {
		fallback := "__MimirAstroComponent"
		copy(buf[:len(fallback)], fallback)
		w = len(fallback)
		cand = string(buf[:w])
	}

	if used == nil {
		return cand
	}
	if _, collides := used^[cand]; !collides {
		return cand
	}

	// Append `_1`, `_2`, ... until collision-free.
	for suffix := u32(1); suffix < 10000; suffix += 1 {
		pos := w
		if pos + 8 >= len(buf) {
			break
		}
		buf[pos] = '_'
		pos += 1
		num_buf: [10]u8 = ---
		v := suffix
		ni := len(num_buf)
		for v > 0 {
			ni -= 1
			num_buf[ni] = u8('0' + (v % 10))
			v /= 10
		}
		copy(buf[pos:], num_buf[ni:])
		pos += len(num_buf) - ni
		next_cand := string(buf[:pos])
		if _, collides := used^[next_cand]; !collides {
			return next_cand
		}
	}
	return "__MimirAstroComponent"
}

@(private = "file", require_results)
_eq_ascii_ci_local :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		ca := a[i]
		cb := b[i]
		if ca >= 'A' && ca <= 'Z' {
			ca += 32
		}
		if cb >= 'A' && cb <= 'Z' {
			cb += 32
		}
		if ca != cb {
			return false
		}
	}
	return true
}

// =============================================================================
// `<script>` Import Hoisting & Local Binding Collection
// =============================================================================

@(private = "file", require_results)
_is_checkable_script :: proc "contextless" (sb: ^astro.Script_Block) -> bool {
	if sb == nil || sb.program == nil || sp.is_empty(sb.body_span) {
		return false
	}
	#partial switch sb.script_kind {
	case .Processed_Module, .Module_JS, .Inline_JS:
		return true
	}
	return false
}

@(private = "file")
_script_local_cb :: proc(ud: rawptr, name: string) {
	m := (^map[string]struct{})(ud)
	if m != nil && len(name) > 0 {
		m^[name] = {}
	}
}

@(private = "file")
_collect_script_locals :: proc(prog: ^js_ast.Program, out: ^map[string]struct{}) {
	if prog == nil || out == nil {
		return
	}
	for stmt in prog.body {
		#partial switch s in stmt {
		case ^js_ast.Variable_Declaration:
			if s != nil {
				for &d in s.declarations {
					_collect_pattern_bindings(d.binding, _script_local_cb, out)
				}
			}
		case ^js_ast.Function_Node:
			if s != nil && s.name != nil {
				out^[s.name.name] = {}
			}
		case ^js_ast.Class_Node:
			if s != nil && s.name != nil {
				out^[s.name.name] = {}
			}
		case ^js_ast.Ts_Interface_Declaration:
			if s != nil && s.name != nil {
				out^[s.name.name] = {}
			}
		case ^js_ast.Ts_Type_Alias_Declaration:
			if s != nil && s.name != nil {
				out^[s.name.name] = {}
			}
		case ^js_ast.Ts_Enum_Declaration:
			if s != nil && s.name != nil {
				out^[s.name.name] = {}
			}
		case ^js_ast.Import_Declaration:
			if s != nil {
				for spec in s.specifiers {
					switch sp_node in spec {
					case ^js_ast.Import_Specifier:
						if sp_node != nil && sp_node.local != nil {
							out^[sp_node.local.name] = {}
						}
					case ^js_ast.Import_Default_Specifier:
						if sp_node != nil && sp_node.local != nil {
							out^[sp_node.local.name] = {}
						}
					case ^js_ast.Import_Namespace_Specifier:
						if sp_node != nil && sp_node.local != nil {
							out^[sp_node.local.name] = {}
						}
					}
				}
			}
		case ^js_ast.Ts_Import_Equals_Declaration:
			if s != nil && s.name != nil {
				out^[s.name.name] = {}
			}
		case ^js_ast.Export_Declaration:
			if s != nil {
				#partial switch d in s.declaration {
				case ^js_ast.Variable_Declaration:
					if d != nil {
						for &decl in d.declarations {
							_collect_pattern_bindings(decl.binding, _script_local_cb, out)
						}
					}
				case ^js_ast.Function_Node:
					if d != nil && d.name != nil {
						out^[d.name.name] = {}
					}
				case ^js_ast.Class_Node:
					if d != nil && d.name != nil {
						out^[d.name.name] = {}
					}
				case ^js_ast.Ts_Interface_Declaration:
					if d != nil && d.name != nil {
						out^[d.name.name] = {}
					}
				case ^js_ast.Ts_Type_Alias_Declaration:
					if d != nil && d.name != nil {
						out^[d.name.name] = {}
					}
				case ^js_ast.Ts_Enum_Declaration:
					if d != nil && d.name != nil {
						out^[d.name.name] = {}
					}
				}
			}
		}
	}
}

@(private = "file")
_hoist_script_imports :: proc(
	e: ^_Emitter,
	scripts: []^astro.Script_Block,
	top_names: ^map[string]struct{},
	plans: []_Script_Plan,
) {
	for sb, sidx in scripts {
		if e.oom_hit {
			return
		}
		if !_is_checkable_script(sb) {
			continue
		}
		plan := &plans[sidx]
		loc_map, lerr := make(map[string]struct{}, 8, e.scratch_alloc)
		if lerr != .None {
			e.oom_hit = true
			return
		}
		plan.local_names = loc_map
		_collect_script_locals(sb.program, &plan.local_names)

		for stmt in sb.program.body {
			if e.oom_hit {
				return
			}
			#partial switch imp in stmt {
			case ^js_ast.Import_Declaration:
				if imp == nil {
					continue
				}
				plan.has_imports = true
				collides := false
				for spec in imp.specifiers {
					lname := ""
					switch sp_node in spec {
					case ^js_ast.Import_Specifier:
						if sp_node != nil && sp_node.local != nil {
							lname = sp_node.local.name
						}
					case ^js_ast.Import_Default_Specifier:
						if sp_node != nil && sp_node.local != nil {
							lname = sp_node.local.name
						}
					case ^js_ast.Import_Namespace_Specifier:
						if sp_node != nil && sp_node.local != nil {
							lname = sp_node.local.name
						}
					}
					if len(lname) > 0 {
						if _, exists := top_names^[lname]; exists {
							collides = true
							break
						}
					}
				}

				if !collides {
					// Emit verbatim at module top level (1:1 span-mapped) and reserve names.
					_emit_stmt_verbatim(e, stmt)
					for spec in imp.specifiers {
						switch sp_node in spec {
						case ^js_ast.Import_Specifier:
							if sp_node != nil && sp_node.local != nil {
								top_names^[sp_node.local.name] = {}
							}
						case ^js_ast.Import_Default_Specifier:
							if sp_node != nil && sp_node.local != nil {
								top_names^[sp_node.local.name] = {}
							}
						case ^js_ast.Import_Namespace_Specifier:
							if sp_node != nil && sp_node.local != nil {
								top_names^[sp_node.local.name] = {}
							}
						}
					}
				} else {
					_emit_aliased_script_import(e, imp, u32(sidx), plan)
				}

			case ^js_ast.Ts_Import_Equals_Declaration:
				if imp == nil || imp.name == nil {
					continue
				}
				plan.has_imports = true
				if _, exists := top_names^[imp.name.name]; !exists {
					_emit_stmt_verbatim(e, stmt)
					top_names^[imp.name.name] = {}
				}
			}
		}
	}
}

@(private = "file")
_emit_aliased_script_import :: proc(
	e: ^_Emitter,
	imp: ^js_ast.Import_Declaration,
	sidx: u32,
	plan: ^_Script_Plan,
) {
	if imp == nil || imp.source == nil {
		return
	}
	if plan.aliases.allocator.procedure == nil {
		arr, aerr := make([dynamic]_Script_Alias, 0, len(imp.specifiers), e.scratch_alloc)
		if aerr != .None {
			e.oom_hit = true
			return
		}
		plan.aliases = arr
	}

	is_type_decl := imp.import_kind == .Type
	_emit_str(e, "import ")
	if is_type_decl {
		_emit_str(e, "type ")
	}

	// Separate default, namespace, and named specifiers cleanly.
	def_spec: ^js_ast.Import_Default_Specifier
	ns_spec: ^js_ast.Import_Namespace_Specifier
	named_count := 0
	for spec in imp.specifiers {
		switch sp_node in spec {
		case ^js_ast.Import_Default_Specifier:
			def_spec = sp_node
		case ^js_ast.Import_Namespace_Specifier:
			ns_spec = sp_node
		case ^js_ast.Import_Specifier:
			named_count += 1
		}
	}

	emitted_any := false
	if def_spec != nil && def_spec.local != nil {
		aid := _next_tmp(e)
		_emit_script_alias_ident_mapped(e, sidx, aid, def_spec.local.span)
		_, _ = append(&plan.aliases, _Script_Alias{
			local_name = def_spec.local.name,
			sidx       = sidx,
			alias_id   = aid,
			span       = def_spec.local.span,
			is_type    = is_type_decl,
		})
		emitted_any = true
	}
	if ns_spec != nil && ns_spec.local != nil {
		if emitted_any {
			_emit_str(e, ", ")
		}
		aid := _next_tmp(e)
		_emit_str(e, "* as ")
		_emit_script_alias_ident_mapped(e, sidx, aid, ns_spec.local.span)
		_, _ = append(&plan.aliases, _Script_Alias{
			local_name = ns_spec.local.name,
			sidx       = sidx,
			alias_id   = aid,
			span       = ns_spec.local.span,
			is_type    = is_type_decl,
		})
		emitted_any = true
	}
	if named_count > 0 {
		if emitted_any {
			_emit_str(e, ", ")
		}
		_emit_str(e, "{ ")
		first := true
		for spec in imp.specifiers {
			sp_node, ok := spec.(^js_ast.Import_Specifier)
			if !ok || sp_node == nil || sp_node.local == nil {
				continue
			}
			if !first {
				_emit_str(e, ", ")
			}
			first = false
			spec_is_type := is_type_decl || sp_node.import_kind == .Type
			if !is_type_decl && sp_node.import_kind == .Type {
				_emit_str(e, "type ")
			}
			imp_name := _module_export_name_str(sp_node.imported)
			if len(imp_name) == 0 {
				imp_name = sp_node.local.name
			}
			_emit_prop_key(e, imp_name, sp_node.span)
			aid := _next_tmp(e)
			_emit_str(e, " as ")
			_emit_script_alias_ident_mapped(e, sidx, aid, sp_node.local.span)
			_, _ = append(&plan.aliases, _Script_Alias{
				local_name = sp_node.local.name,
				sidx       = sidx,
				alias_id   = aid,
				span       = sp_node.local.span,
				is_type    = spec_is_type,
			})
		}
		_emit_str(e, " }")
	}

	_emit_str(e, " from ")
	_emit_verbatim_span(e, imp.source.span)
	_emit_str(e, ";\n")
}

@(private = "file")
_emit_script_alias_ident :: proc(e: ^_Emitter, sidx: u32, alias_id: u32) {
	_emit_str(e, "__mimir_si")
	_emit_u32(e, sidx)
	_emit_byte(e, '_')
	_emit_u32(e, alias_id)
}

@(private = "file")
_emit_script_alias_ident_mapped :: proc(e: ^_Emitter, sidx: u32, alias_id: u32, orig_span: sp.Span) {
	gs := _cur_gen_pos(e)
	_emit_script_alias_ident(e, sidx, alias_id)
	ge := _cur_gen_pos(e)
	if sp.is_valid(orig_span) && orig_span.end > orig_span.start {
		_push_map_entry(e, gs, ge, orig_span.start, orig_span.end)
	}
}

@(private = "file")
_emit_stmt_verbatim :: proc(e: ^_Emitter, stmt: js_ast.Stmt) {
	span := js_ast.stmt_span(stmt)
	if sp.is_empty(span) {
		return
	}
	txt, ok := _slice_raw(e, span)
	if !ok || len(txt) == 0 {
		return
	}
	_emit_verbatim_span(e, span)
	last := txt[len(txt) - 1]
	if last == ';' || last == '}' {
		_emit_byte(e, '\n')
		return
	}
	#partial switch _ in stmt {
	case ^js_ast.Block_Stmt,
	     ^js_ast.Empty_Stmt,
	     ^js_ast.If_Stmt,
	     ^js_ast.For_Stmt,
	     ^js_ast.For_In_Stmt,
	     ^js_ast.For_Of_Stmt,
	     ^js_ast.While_Stmt,
	     ^js_ast.Switch_Stmt,
	     ^js_ast.Try_Stmt,
	     ^js_ast.Function_Node,
	     ^js_ast.Class_Node,
	     ^js_ast.Ts_Interface_Declaration,
	     ^js_ast.Ts_Enum_Declaration,
	     ^js_ast.Ts_Module_Declaration:
		_emit_byte(e, '\n')
	case:
		_emit_str(e, ";\n")
	}
}

// =============================================================================
// Template Lowering (Statement Mode inside `__mimir_astro_template`)
// =============================================================================

@(private = "file")
_lower_nodes_stmt :: proc(e: ^_Emitter, nodes: []astro.Node, depth: u32) {
	if e.oom_hit || len(nodes) == 0 || depth > _MAX_LOWER_DEPTH {
		return
	}
	for node in nodes {
		if e.oom_hit {
			return
		}
		_lower_node_stmt(e, node, depth)
	}
}

@(private = "file")
_lower_node_stmt :: proc(e: ^_Emitter, node: astro.Node, depth: u32) {
	if node == nil || e.oom_hit || depth > _MAX_LOWER_DEPTH {
		return
	}

	#partial switch n in node {
	case ^astro.Text, ^astro.Comment, ^astro.Doctype, ^astro.Bogus, ^astro.Frontmatter, ^astro.Document:
		// No TypeScript to emit.

	case ^astro.Fragment:
		if n != nil {
			_lower_nodes_stmt(e, n.children, depth + 1)
		}

	case ^astro.Element:
		if n != nil {
			_lower_element_stmt(e, n, depth)
		}

	case ^astro.Component:
		if n != nil {
			_lower_component_stmt(e, n, depth)
		}

	case ^astro.Slot:
		if n != nil {
			_lower_slot_stmt(e, n, depth)
		}

	case ^astro.Style_Block:
		if n != nil {
			_lower_style_block_stmt(e, n, depth)
		}

	case ^astro.Script_Block:
		if n != nil {
			_lower_script_block_stmt(e, n, depth)
		}

	case ^astro.Expression:
		if n != nil {
			_lower_expression_stmt(e, n, depth)
		}
	}
}

@(private = "file")
_lower_expression_stmt :: proc(e: ^_Emitter, n: ^astro.Expression, depth: u32) {
	if n.is_empty {
		return
	}

	// Preserve `{/* @ts-expect-error */}` and `{/* @ts-ignore */}` comment-only expressions.
	if n.is_comment_only && len(n.implicit_children) == 0 {
		if _contains_ts_directive_comment(n.raw) && !sp.is_empty(n.expr_span) {
			_emit_verbatim_span(e, n.expr_span)
			_emit_byte(e, '\n')
		}
		return
	}

	if len(n.implicit_children) > 0 {
		_lower_nodes_stmt(e, n.implicit_children, depth + 1)
		return
	}

	// Preserve leading `@ts-expect-error` / `@ts-ignore` comments inside `{/* @ts-expect-error */ expr}`.
	if n.span.start + 1 < n.expr_span.start {
		prefix_span := sp.from_bounds(n.span.start + 1, n.expr_span.start)
		if ptxt, ok := _slice_raw(e, prefix_span); ok && _contains_ts_directive_comment(ptxt) {
			_emit_verbatim_span(e, prefix_span)
			_emit_byte(e, '\n')
		}
	}

	if n.expr != nil {
		_emit_str(e, "void (")
		_emit_js_expr_with_host_subst(e, n.expr, n.expr_span, depth + 1)
		_emit_str(e, ");\n")
	} else if !sp.is_empty(n.expr_span) {
		// Unparsed/error expression fallback: ignore to keep lowered TS valid.
		_emit_str(e, "void (undefined as any);\n")
	}
}

@(private = "file", require_results)
_contains_ts_directive_comment :: proc(s: string) -> bool {
	return strings.contains(s, "@ts-expect-error") ||
		strings.contains(s, "@ts-ignore") ||
		strings.contains(s, "@ts-nocheck")
}

// =============================================================================
// Duplicate Key Tracker (Zero-Heap Inline <= 16)
// =============================================================================

@(private = "file")
_Seen_Keys :: struct {
	inline_buf: [16]string,
	inline_len: int,
	overflow:   [dynamic]string,
}

@(private = "file")
_seen_keys_destroy :: proc(s: ^_Seen_Keys) {
	if s.overflow.allocator.procedure != nil {
		delete(s.overflow)
	}
}

@(private = "file", require_results)
_seen_keys_add :: proc(s: ^_Seen_Keys, key: string, alloc: mem.Allocator) -> (is_dup: bool) {
	for i in 0 ..< s.inline_len {
		if s.inline_buf[i] == key {
			return true
		}
	}
	for k in s.overflow {
		if k == key {
			return true
		}
	}
	if s.inline_len < len(s.inline_buf) {
		s.inline_buf[s.inline_len] = key
		s.inline_len += 1
		return false
	}
	if s.overflow.allocator.procedure == nil {
		s.overflow, _ = make([dynamic]string, 0, 16, alloc)
	}
	_, _ = append(&s.overflow, key)
	return false
}

@(private = "file", require_results)
_is_html_passthrough_attr :: proc "contextless" (name: string, name_lower: string) -> bool {
	if len(name_lower) >= 5 && name_lower[:5] == "data-" {
		return true
	}
	if len(name_lower) >= 2 && name_lower[:2] == "--" {
		return true
	}
	// Namespaced XML/Alpine/framework attributes (`xlink:href`, `xml:lang`, `x-on:click`, `@click`, `:class`)
	// are not part of `astroHTML.JSX.HTMLAttributes` and must not fail strict excess-property checks.
	if len(name) > 0 && (name[0] == '@' || name[0] == ':') {
		return true
	}
	for i in 0 ..< len(name) {
		if name[i] == ':' {
			return true
		}
	}
	return false
}

// =============================================================================
// Element, Component, Slot, Style & Script Lowering (Statement Mode)
// =============================================================================

@(private = "file")
_lower_element_stmt :: proc(e: ^_Emitter, n: ^astro.Element, depth: u32) {
	tag_name := n.name if n.ns == .SVG else n.name_lower
	_emit_element_call_stmt(e, tag_name, n.name_span, n.attrs, depth)
	if !n.is_raw && !(.No_Expressions in n.flags) {
		_lower_nodes_stmt(e, n.children, depth + 1)
	}
}

@(private = "file")
_emit_element_call_stmt :: proc(
	e: ^_Emitter,
	tag_name: string,
	tag_span: sp.Span,
	attrs: []astro.Attr_Item,
	depth: u32,
) {
	seen := _Seen_Keys{}
	defer _seen_keys_destroy(&seen)

	_emit_str(e, "__mimir_astro_el(")
	_emit_js_string_lit_mapped(e, tag_name, tag_span)
	_emit_str(e, ", {")

	first_attr := true
	for item in attrs {
		switch a in item {
		case ^astro.Attribute:
			if a == nil || a.is_duplicate {
				continue
			}
			if _is_html_passthrough_attr(a.name, a.name_lower) {
				continue
			}
			key := a.name if len(tag_name) > 0 && _is_svg_case_sensitive_attr(a.name) else a.name_lower
			if _seen_keys_add(&seen, key, e.scratch_alloc) {
				continue
			}
			if !first_attr {
				_emit_str(e, ", ")
			}
			first_attr = false
			_emit_prop_key(e, key, a.name_span)
			_emit_str(e, ": ")
			_emit_attr_value(e, a, depth)

		case ^astro.Spread_Attribute:
			if a == nil || (a.expr == nil && sp.is_empty(a.expr_span)) {
				continue
			}
			if !first_attr {
				_emit_str(e, ", ")
			}
			first_attr = false
			_emit_str(e, "...")
			_emit_attr_expr_val(e, a.expr, a.expr_span, a.span, depth)

		case ^astro.Shorthand_Attribute:
			if a == nil || len(a.name) == 0 || !_is_valid_js_ident(a.name) {
				continue
			}
			if _is_html_passthrough_attr(a.name, a.name) || _seen_keys_add(&seen, a.name, e.scratch_alloc) {
				continue
			}
			if !first_attr {
				_emit_str(e, ", ")
			}
			first_attr = false
			_emit_mapped_str(e, a.name, a.name_span)

		case ^astro.Directive, ^astro.Tag_Comment:
			// Directives checked post-call via typed helpers.
		}
	}
	_emit_str(e, "});\n")

	// Post-call checks: directives, passthrough `data-*` expressions, and duplicate dynamic attrs.
	_emit_post_attrs_stmt(e, attrs, check_slot_attr = false, depth = depth)
}

@(private = "file", require_results)
_is_svg_case_sensitive_attr :: proc "contextless" (name: string) -> bool {
	switch name {
	case "viewBox", "preserveAspectRatio", "gradientUnits", "gradientTransform",
	     "patternUnits", "patternTransform", "clipPathUnits", "maskUnits",
	     "filterUnits", "stdDeviation", "baseFrequency", "numOctaves",
	     "markerWidth", "markerHeight", "refX", "refY", "pathLength",
	     "spreadMethod", "startOffset", "textLength", "lengthAdjust":
		return true
	}
	return false
}

@(private = "file")
_lower_component_stmt :: proc(e: ^_Emitter, n: ^astro.Component, depth: u32) {
	if n.is_fragment_named || n.name == "Fragment" {
		_emit_post_attrs_stmt(e, n.attrs, check_slot_attr = true, depth = depth)
		// Also evaluate any dynamic non-directive attribute expressions on `<Fragment>`.
		for item in n.attrs {
			switch a in item {
			case ^astro.Attribute:
				if a != nil && a.name != "slot" && (a.value_kind == .Expression || a.value_kind == .Template_Literal) {
					_emit_str(e, "void (")
					_emit_attr_value(e, a, depth)
					_emit_str(e, ");\n")
				}
			case ^astro.Spread_Attribute:
				if a != nil && (a.expr != nil || !sp.is_empty(a.expr_span)) {
					_emit_str(e, "void (")
					_emit_attr_expr_val(e, a.expr, a.expr_span, a.span, depth)
					_emit_str(e, ");\n")
				}
			case ^astro.Shorthand_Attribute:
				if a != nil && _is_valid_js_ident(a.name) {
					_emit_str(e, "void (")
					_emit_mapped_str(e, a.name, a.name_span)
					_emit_str(e, ");\n")
				}
			case ^astro.Directive, ^astro.Tag_Comment:
			}
		}
		if !n.is_raw {
			_lower_nodes_stmt(e, n.children, depth + 1)
		}
		return
	}

	// Namespaced XML / non-JS component tags (e.g. `<svg:path>`, `<rdf:RDF>`, `<Foo-Bar>`):
	// lower via `__mimir_astro_el` so output stays 100% valid TypeScript.
	if !_is_valid_js_callee(n.name) {
		_emit_element_call_stmt(e, n.name, n.name_span, n.attrs, depth)
		if !n.is_raw {
			_lower_nodes_stmt(e, n.children, depth + 1)
		}
		return
	}

	// 1. Validate Astro component directives (`client:*`, `server:defer`, `transition:*`, etc.)
	//    and Astro built-in `slot="..."` attribute.
	_emit_post_attrs_stmt(e, n.attrs, check_slot_attr = true, depth = depth)

	// 2. Multi-host component call `__mimir_astro_comp(Comp, { ... })` supporting Astro, TSX/React/
	//    Preact/Solid (0-arg, 1-arg, class), and Svelte 5 `(internals, props)` islands with full
	//    generic inference, missing required prop checks, and pinpoint excess/type diagnostics.
	seen := _Seen_Keys{}
	defer _seen_keys_destroy(&seen)

	_emit_str(e, "__mimir_astro_comp(")
	_emit_mapped_str(e, n.name, n.name_span)
	_emit_str(e, ", ")
	props_gen_start := _cur_gen_pos(e)
	entries_before := len(e.entries)
	_emit_byte(e, '{')

	first_prop := true
	for item in n.attrs {
		switch a in item {
		case ^astro.Attribute:
			if a == nil || a.is_duplicate || a.name == "slot" {
				continue
			}
			if _seen_keys_add(&seen, a.name, e.scratch_alloc) {
				continue
			}
			if !first_prop {
				_emit_str(e, ", ")
			}
			first_prop = false
			_emit_prop_key(e, a.name, a.name_span)
			_emit_str(e, ": ")
			_emit_attr_value(e, a, depth)

		case ^astro.Spread_Attribute:
			if a == nil || (a.expr == nil && sp.is_empty(a.expr_span)) {
				continue
			}
			if !first_prop {
				_emit_str(e, ", ")
			}
			first_prop = false
			_emit_str(e, "...")
			_emit_attr_expr_val(e, a.expr, a.expr_span, a.span, depth)

		case ^astro.Shorthand_Attribute:
			if a == nil || len(a.name) == 0 || !_is_valid_js_ident(a.name) || a.name == "slot" {
				continue
			}
			if _seen_keys_add(&seen, a.name, e.scratch_alloc) {
				continue
			}
			if !first_prop {
				_emit_str(e, ", ")
			}
			first_prop = false
			_emit_mapped_str(e, a.name, a.name_span)

		case ^astro.Directive, ^astro.Tag_Comment:
		}
	}

	_emit_byte(e, '}')
	if len(e.entries) == entries_before && !sp.is_empty(n.name_span) {
		_push_map_entry(e, props_gen_start, _cur_gen_pos(e), n.name_span.start, n.name_span.end)
	}
	if !n.is_raw && _has_semantic_children(n.children) {
		_emit_str(e, ", true")
	}
	_emit_str(e, ");\n")

	if !n.is_raw {
		_lower_nodes_stmt(e, n.children, depth + 1)
	}
}

@(private = "file", require_results)
_attrs_have_named_slot :: proc "contextless" (attrs: []astro.Attr_Item) -> bool {
	for item in attrs {
		switch a in item {
		case ^astro.Attribute:
			if a != nil && a.name == "slot" {
				return true
			}
		case ^astro.Shorthand_Attribute:
			if a != nil && a.name == "slot" {
				return true
			}
		case ^astro.Spread_Attribute, ^astro.Directive, ^astro.Tag_Comment:
		}
	}
	return false
}

@(private = "file", require_results)
_has_semantic_children :: proc "contextless" (children: []astro.Node, depth: u32 = 0) -> bool {
	if depth > 64 {
		return false
	}
	for ch in children {
		if ch == nil {
			continue
		}
		#partial switch n in ch {
		case ^astro.Text:
			if n != nil {
				for i in 0 ..< len(n.raw) {
					b := n.raw[i]
					if b != ' ' && b != '\t' && b != '\n' && b != '\r' && b != '\f' {
						return true
					}
				}
			}
		case ^astro.Expression:
			if n != nil && !n.is_empty && (!n.is_comment_only || len(n.implicit_children) > 0) {
				return true
			}
		case ^astro.Element:
			if n != nil && !_attrs_have_named_slot(n.attrs) {
				return true
			}
		case ^astro.Component:
			if n == nil || _attrs_have_named_slot(n.attrs) {
				continue
			}
			if n.is_fragment_named || n.name == "Fragment" {
				if _has_semantic_children(n.children, depth + 1) {
					return true
				}
			} else {
				return true
			}
		case ^astro.Fragment:
			if n != nil && _has_semantic_children(n.children, depth + 1) {
				return true
			}
		case ^astro.Slot:
			return true
		}
	}
	return false
}

@(private = "file")
_lower_slot_stmt :: proc(e: ^_Emitter, n: ^astro.Slot, depth: u32) {
	_emit_element_call_stmt(e, "slot", n.name_span, n.attrs, depth)
	_lower_nodes_stmt(e, n.children, depth + 1)
}

@(private = "file")
_lower_style_block_stmt :: proc(e: ^_Emitter, n: ^astro.Style_Block, depth: u32) {
	if len(n.attrs) > 0 {
		_emit_element_call_stmt(e, "style", n.open_span, n.attrs, depth)
	}
}

@(private = "file")
_lower_script_block_stmt :: proc(e: ^_Emitter, sb: ^astro.Script_Block, depth: u32) {
	// 1. Capture `define:vars` in frontmatter scope AND check opening tag attrs.
	dv_dir: ^astro.Directive
	for item in sb.attrs {
		if d, ok := item.(^astro.Directive); ok && d != nil && d.prefix == .Define_Vars && !d.is_duplicate {
			dv_dir = d
			break
		}
	}

	dv_id := u32(0)
	has_dv_var := false
	if dv_dir != nil && (dv_dir.value_kind == .Expression || dv_dir.value_kind == .Template_Literal) {
		dv_id = _next_tmp(e)
		has_dv_var = true
		_emit_str(e, "const __mimir_dv")
		_emit_u32(e, dv_id)
		_emit_str(e, " = ")
		_emit_directive_value(e, dv_dir, depth)
		_emit_str(e, ";\n__mimir_astro_directive_define_vars(__mimir_dv")
		_emit_u32(e, dv_id)
		_emit_str(e, ");\n")
	}

	// Emit remaining non-define:vars opening attrs/directives on `<script>`.
	if len(sb.attrs) > 0 {
		for item in sb.attrs {
			switch a in item {
			case ^astro.Attribute:
				if a != nil && (a.value_kind == .Expression || a.value_kind == .Template_Literal) {
					_emit_str(e, "void (")
					_emit_attr_value(e, a, depth)
					_emit_str(e, ");\n")
				}
			case ^astro.Directive:
				if a != nil && a != dv_dir {
					_emit_directive_check_stmt(e, a, depth)
				}
			case ^astro.Spread_Attribute:
				if a != nil && (a.expr != nil || !sp.is_empty(a.expr_span)) {
					_emit_str(e, "void (")
					_emit_attr_expr_val(e, a.expr, a.expr_span, a.span, depth)
					_emit_str(e, ");\n")
				}
			case ^astro.Shorthand_Attribute:
				if a != nil && _is_valid_js_ident(a.name) {
					_emit_str(e, "void (")
					_emit_mapped_str(e, a.name, a.name_span)
					_emit_str(e, ");\n")
				}
			case ^astro.Tag_Comment:
			}
		}
	}

	// 2. Skip non-JS/TS script bodies (`Json`, `Raw`, `Unknown`) or empty/unparsed scripts.
	if !_is_checkable_script(sb) {
		return
	}

	plan: ^_Script_Plan
	script_idx := -1
	if e.script_index_map != nil {
		if sidx, ok := e.script_index_map^[sb]; ok && sidx >= 0 && sidx < len(e.script_plans) {
			plan = &e.script_plans[sidx]
			script_idx = sidx
		}
	}

	// If this script has colliding hoisted imports (`len(plan.aliases) > 0`), defer its body
	// to a module-level `namespace __mimir_sc<id>` so we can use real TS entity aliases
	// (`import X = __mimir_si...;` / `import type X = __mimir_si...;`), preserving generic
	// classes/interfaces (`Box<T>`), namespace imports (`ns.Foo`), and value-only TS2749!
	if plan != nil && len(plan.aliases) > 0 {
		ns_id := _next_tmp(e)
		if has_dv_var {
			_emit_str(e, "void __mimir_sc")
			_emit_u32(e, ns_id)
			_emit_str(e, ".__run(__mimir_dv")
			_emit_u32(e, dv_id)
			_emit_str(e, ");\n")
		}
		if _, derr := append(&e.deferred_scripts, _Deferred_Script{
			sb         = sb,
			plan       = plan,
			script_idx = script_idx,
			ns_id      = ns_id,
			dv_id      = dv_id,
			has_dv_var = has_dv_var,
			dv_dir     = dv_dir,
		}); derr != nil {
			e.oom_hit = true
		}
		return
	}

	_emit_script_body_iife(e, sb, plan, script_idx, has_dv_var, dv_id, dv_dir, emit_as_run_export = false)
}

@(private = "file")
_emit_deferred_script_namespace :: proc(e: ^_Emitter, ds: _Deferred_Script) {
	if ds.sb == nil || ds.plan == nil || e.oom_hit {
		return
	}
	ig := _begin_ignore(e)
	_emit_str(e, "namespace __mimir_sc")
	_emit_u32(e, ds.ns_id)
	_emit_str(e, " {\n")

	for al in ds.plan.aliases {
		if al.is_type {
			_emit_str(e, "import type ")
		} else {
			_emit_str(e, "import ")
		}
		_emit_str(e, al.local_name)
		_emit_str(e, " = ")
		_emit_script_alias_ident(e, al.sidx, al.alias_id)
		_emit_str(e, ";\n")
	}
	_end_ignore(e, ig)

	_emit_script_body_iife(e, ds.sb, ds.plan, ds.script_idx, ds.has_dv_var, ds.dv_id, ds.dv_dir, emit_as_run_export = ds.has_dv_var)
	_emit_str(e, "}\n")
}

@(private = "file")
_Script_Leak_Walk :: struct {
	e:          ^_Emitter,
	script_sem: ^js_sem.Semantic,
	shadowed:   ^map[string]struct{},
}

@(private = "file")
_emit_script_frontmatter_leak_diags :: proc(
	e: ^_Emitter,
	prog: ^js_ast.Program,
	script_sem: ^js_sem.Semantic,
	shadowed: ^map[string]struct{},
) {
	if e == nil || e.diags == nil || prog == nil || script_sem == nil || shadowed == nil || len(shadowed^) == 0 {
		return
	}

	state := _Script_Leak_Walk{
		e          = e,
		script_sem = script_sem,
		shadowed   = shadowed,
	}
	wctx: js_ast.Walk_Ctx
	js_ast.walk_ctx_init(&wctx, e.scratch_alloc, &state)
	defer js_ast.walk_ctx_destroy(&wctx)

	v := js_ast.Visitor{
		kind_filter = {.Ident_Ref},
		enter_node = proc(ctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) -> js_ast.Walk_Control {
			st := (^_Script_Leak_Walk)(ctx.user_data)
			ident, ok := node.(^js_ast.Ident_Ref)
			if !ok || ident == nil || sp.is_empty(ident.span) {
				return .Continue
			}
			if _, is_shadowed := st.shadowed^[ident.name]; !is_shadowed {
				return .Continue
			}
			if syntax.reference_id_is_none(ident.reference_id) {
				return .Continue
			}
			// Only unresolved references escape all inner script scopes (params, block locals, hoisted var, define:vars).
			if js_sem.scoping_reference_symbol(&st.script_sem.scoping, ident.reference_id) != syntax.SYMBOL_ID_NONE {
				return .Continue
			}
			flags := js_sem.scoping_reference_flags(&st.script_sem.scoping, ident.reference_id)
			if (flags & {.Read, .Write, .Value_As_Type}) == {} {
				return .Continue
			}
			// Runtime `typeof undeclared` is valid in JS/TS (returns "undefined"); type query `type T = typeof x`
			// has parent `^js_ast.Ts_Type_Query` and IS flagged.
			if parent, has_parent := js_ast.walk_ctx_parent(ctx); has_parent {
				if un, is_un := parent.(^js_ast.Unary_Expr); is_un && un != nil && un.op == .Typeof {
					return .Continue
				}
			}
			hint := "server-only Astro binding is not available in client <script>" if (ident.name == "Astro" || ident.name == "Fragment") else "frontmatter binding is not accessible in client <script>; pass via define:vars"
			diag.bag_push(st.e.diags, diag.Diagnostic{
				span      = ident.span,
				source_id = st.e.source_id,
				code      = diag.DIAG_T_CANNOT_FIND_NAME,
				severity  = .Error,
				flags     = {.Host_Span_Adjusted},
				tag       = "cannot_find_name",
				found     = ident.name,
				hint      = hint,
			})
			return .Continue
		},
	}

	js_ast.walk_program(prog, &v, &wctx)
}

@(private = "file")
_emit_script_body_iife :: proc(
	e: ^_Emitter,
	sb: ^astro.Script_Block,
	plan: ^_Script_Plan,
	script_idx: int,
	has_dv_var: bool,
	dv_id: u32,
	dv_dir: ^astro.Directive,
	emit_as_run_export: bool,
) {
	// Extract `define:vars` keys from Object_Expr literal so client script gets exact frontmatter types!
	dv_keys := make([dynamic]_Define_Var_Key, 0, 4, e.scratch_alloc)
	defer delete(dv_keys)
	dv_key_set := make(map[string]struct{}, 8, e.scratch_alloc)
	defer delete(dv_key_set)
	if has_dv_var && dv_dir != nil && dv_dir.expr != nil {
		_extract_define_vars_keys(dv_dir.expr, &dv_keys, &dv_key_set)
	}

	script_sem: ^js_sem.Semantic
	if e.sem != nil && script_idx >= 0 && script_idx < len(e.sem.script_sems) {
		script_sem = e.sem.script_sems[script_idx]
	}

	// 3. Emit isolated script IIFE (async for ES module scripts to allow top-level await).
	is_async := sb.script_kind == .Processed_Module || sb.script_kind == .Module_JS
	if emit_as_run_export {
		if is_async {
			_emit_str(e, "export const __run = async (__mimir_dv")
		} else {
			_emit_str(e, "export const __run = (__mimir_dv")
		}
		_emit_u32(e, dv_id)
		_emit_str(e, ": Record<string, any>) => {\n")
	} else if is_async {
		_emit_str(e, "void (async () => {\n")
	} else {
		_emit_str(e, "void (() => {\n")
	}

	// 3a. Isolate client `<script>` from frontmatter value bindings:
	//     - Emit `let <name>: any = undefined;` inside the ignored preamble so frontmatter types never
	//       leak into client `<script>` and TS never emits internal `used_before_assigned exp="never"`
	//       or cascading `never` diagnostics.
	//     - Report any unresolved client `<script>` reference to a shadowed frontmatter name as a clean
	//       `E[T3116] cannot_find_name` using `script_sem.scoping` (zero-alloc O(K) fast path when clean).
	//     - For standard browser/JS globals (e.g. `const document = await getEntry(...)` in frontmatter),
	//       re-bind from `globalThis` instead of shadowing or leaking the frontmatter local.
	if len(e.fm_value_names) > 0 {
		leaked_shadowed: map[string]struct{}
		defer delete(leaked_shadowed)

		ig := _begin_ignore(e)
		for name in e.fm_value_names {
			if _, in_dv := dv_key_set[name]; in_dv {
				continue
			}
			if plan != nil {
				if _, in_local := plan.local_names[name]; in_local {
					continue
				}
			}
			if script_sem != nil {
				if _, has_root := js_sem.find_binding_str(&script_sem.scoping, syntax.SCOPE_ID_ROOT, name); has_root {
					continue
				}
			}
			if gtype, is_glob := _standard_browser_or_js_global_type(name); is_glob {
				if name == "globalThis" {
					_emit_str(e, "const globalThis: any = undefined;\n")
				} else if len(gtype) > 0 {
					_emit_str(e, "const ")
					_emit_str(e, name)
					_emit_str(e, ": ")
					_emit_str(e, gtype)
					_emit_str(e, " = (globalThis as any).")
					_emit_str(e, name)
					_emit_str(e, ";\n")
				} else {
					_emit_str(e, "const ")
					_emit_str(e, name)
					_emit_str(e, " = (globalThis as any).")
					_emit_str(e, name)
					_emit_str(e, ";\n")
				}
				continue
			}
			_emit_str(e, "let ")
			_emit_str(e, name)
			_emit_str(e, ": any = undefined;\n")

			if script_sem != nil && e.diags != nil {
				if len(js_sem.scoping_root_unresolved_str(&script_sem.scoping, name)) > 0 {
					if leaked_shadowed == nil {
						if m, merr := make(map[string]struct{}, 4, e.scratch_alloc); merr == .None {
							leaked_shadowed = m
						} else {
							e.oom_hit = true
						}
					}
					if leaked_shadowed != nil {
						leaked_shadowed[name] = {}
					}
				}
			}
		}
		_end_ignore(e, ig)

		if len(leaked_shadowed) > 0 && !e.oom_hit {
			_emit_script_frontmatter_leak_diags(e, sb.program, script_sem, &leaked_shadowed)
		}
	}

	// 3b. Re-bind `define:vars` keys with their exact frontmatter types.
	if has_dv_var && len(dv_keys) > 0 {
		ig := _begin_ignore(e)
		for kv in dv_keys {
			_emit_str(e, "const ")
			_emit_str(e, kv.name)
			_emit_str(e, " = __mimir_dv")
			_emit_u32(e, dv_id)
			_emit_str(e, "[")
			_emit_js_string_lit(e, kv.name)
			_emit_str(e, "];\n")
		}
		_end_ignore(e, ig)
	}

	// 3c. Emit `<script>` statements (skipping hoisted imports and stripping top-level `export`).
	for stmt in sb.program.body {
		if e.oom_hit {
			break
		}
		#partial switch s in stmt {
		case ^js_ast.Import_Declaration, ^js_ast.Ts_Import_Equals_Declaration:
			// Already hoisted to module top level.
		case ^js_ast.Export_Named_Declaration, ^js_ast.Export_From_Declaration,
		     ^js_ast.Export_All_Declaration, ^js_ast.Ts_Export_Assignment,
		     ^js_ast.Ts_Namespace_Export_Declaration:
			// Not valid inside IIFE; skip.
		case ^js_ast.Export_Default_Declaration:
			if s != nil {
				inner_span := js_ast.export_default_decl_kind_span(s.declaration)
				if !sp.is_empty(inner_span) {
					_emit_str(e, "void (")
					_emit_verbatim_span(e, inner_span)
					_emit_str(e, ");\n")
				}
			}
		case ^js_ast.Export_Declaration:
			if s != nil {
				_emit_stmt_verbatim(e, js_ast.decl_to_stmt(s.declaration))
			}
		case:
			_emit_stmt_verbatim(e, stmt)
		}
	}

	if emit_as_run_export {
		_emit_str(e, "};\n")
	} else {
		_emit_str(e, "})();\n")
	}
}

@(private = "file", require_results)
_standard_browser_or_js_global_type :: proc "contextless" (name: string) -> (type_name: string, is_global: bool) {
	switch name {
	case "document":
		return "Document", true
	case "window", "self":
		return "Window", true
	case "location":
		return "Location", true
	case "history":
		return "History", true
	case "navigator":
		return "Navigator", true
	case "localStorage", "sessionStorage":
		return "Storage", true
	case "console":
		return "Console", true
	case "globalThis":
		return "any", true
	// Remaining Browser / DOM / Web Platform globals
	case "screen", "frames", "parent", "top", "opener", "origin",
	     "indexedDB", "caches", "cookieStore",
	     "fetch", "alert", "confirm", "prompt", "open", "close", "print",
	     "postMessage", "atob", "btoa", "structuredClone", "queueMicrotask", "reportError",
	     "setTimeout", "clearTimeout", "setInterval", "clearInterval",
	     "requestAnimationFrame", "cancelAnimationFrame", "requestIdleCallback", "cancelIdleCallback",
	     "matchMedia", "getComputedStyle", "getSelection", "scrollTo", "scrollBy", "scroll",
	     "focus", "blur", "resizeTo", "resizeBy",
	     "customElements", "performance", "crypto", "visualViewport", "speechSynthesis",
	     "devicePixelRatio", "innerWidth", "innerHeight", "outerWidth", "outerHeight",
	     "scrollX", "scrollY", "pageXOffset", "pageYOffset", "isSecureContext",
	     "URL", "URLSearchParams", "Request", "Response", "Headers", "AbortController", "AbortSignal",
	     "Event", "CustomEvent", "EventTarget", "MessageEvent", "MouseEvent", "KeyboardEvent",
	     "PointerEvent", "TouchEvent", "FocusEvent", "InputEvent", "SubmitEvent", "DragEvent",
	     "ClipboardEvent", "WheelEvent", "AnimationEvent", "TransitionEvent", "ErrorEvent",
	     "PromiseRejectionEvent", "StorageEvent", "PopStateEvent", "HashChangeEvent",
	     "PageTransitionEvent", "MediaQueryList",
	     "FormData", "Blob", "File", "FileReader", "FileList", "TextEncoder", "TextDecoder",
	     "ReadableStream", "WritableStream", "TransformStream", "WebSocket", "EventSource",
	     "BroadcastChannel", "MessageChannel", "Worker", "SharedWorker", "ServiceWorker",
	     "XMLHttpRequest", "DOMParser", "XMLSerializer", "Image", "Audio", "Option", "Notification",
	     "MutationObserver", "IntersectionObserver", "ResizeObserver", "PerformanceObserver",
	     "Node", "NodeList", "Element", "HTMLElement", "HTMLAnchorElement", "HTMLButtonElement",
	     "HTMLCanvasElement", "HTMLDialogElement", "HTMLDivElement", "HTMLFormElement",
	     "HTMLImageElement", "HTMLInputElement", "HTMLLabelElement", "HTMLMediaElement",
	     "HTMLOptionElement", "HTMLSelectElement", "HTMLSpanElement", "HTMLTableElement",
	     "HTMLTemplateElement", "HTMLTextAreaElement", "HTMLVideoElement", "HTMLAudioElement",
	     "HTMLIFrameElement", "HTMLScriptElement", "HTMLStyleElement", "HTMLHeadElement",
	     "HTMLBodyElement", "HTMLDocument", "Document", "DocumentFragment", "ShadowRoot",
	     "SVGElement", "SVGSVGElement", "MathMLElement", "Window", "CSSStyleDeclaration",
	     "DOMTokenList", "DOMRect", "Range", "Selection", "CanvasRenderingContext2D",
	     "WebGLRenderingContext",
	     // Standard ECMAScript built-in globals
	     "Intl", "JSON", "Math", "Reflect", "Atomics", "WebAssembly",
	     "Object", "Function", "Boolean", "Symbol", "Error", "EvalError", "RangeError",
	     "ReferenceError", "SyntaxError", "TypeError", "URIError", "AggregateError",
	     "Number", "BigInt", "Date", "String", "RegExp",
	     "Array", "Int8Array", "Uint8Array", "Uint8ClampedArray", "Int16Array", "Uint16Array",
	     "Int32Array", "Uint32Array", "Float32Array", "Float64Array", "BigInt64Array",
	     "BigUint64Array", "ArrayBuffer", "SharedArrayBuffer", "DataView",
	     "Map", "Set", "WeakMap", "WeakSet", "WeakRef", "FinalizationRegistry", "Promise", "Proxy",
	     "NaN", "Infinity", "undefined", "isNaN", "isFinite", "parseFloat", "parseInt",
	     "decodeURI", "decodeURIComponent", "encodeURI", "encodeURIComponent":
		return "", true
	}
	return "", false
}

@(private = "file")
_Define_Var_Key :: struct {
	name: string,
	span: sp.Span,
}

@(private = "file")
_extract_define_vars_keys :: proc(
	expr: js_ast.Expr,
	out: ^[dynamic]_Define_Var_Key,
	seen: ^map[string]struct{},
) {
	inner := js_ast.expr_without_parens(expr)
	obj, ok := inner.(^js_ast.Object_Expr)
	if !ok || obj == nil {
		return
	}
	for prop in obj.properties {
		op, is_op := prop.(^js_ast.Object_Property)
		if !is_op || op == nil || .Computed in op.flags {
			continue
		}
		kname := ""
		kspan := op.span
		#partial switch k in js_ast.object_property_key(op) {
		case ^js_ast.Ident_Name:
			if k != nil {
				kname = k.name
				kspan = k.span
			}
		case ^js_ast.String_Literal:
			if k != nil {
				kname = string(k.value)
				kspan = k.span
			}
		}
		if len(kname) == 0 || !_is_valid_js_ident(kname) || _is_js_reserved_word(kname) {
			continue
		}
		if _, dup := seen^[kname]; !dup {
			seen^[kname] = {}
			_, _ = append(out, _Define_Var_Key{name = kname, span = kspan})
		}
	}
}

// =============================================================================
// Post-Call Directive & Passthrough Attribute Checking
// =============================================================================

@(private = "file")
_emit_post_attrs_stmt :: proc(
	e: ^_Emitter,
	attrs: []astro.Attr_Item,
	check_slot_attr: bool,
	depth: u32,
) {
	for item in attrs {
		switch a in item {
		case ^astro.Directive:
			if a != nil {
				_emit_directive_check_stmt(e, a, depth)
			}

		case ^astro.Attribute:
			if a == nil {
				continue
			}
			if check_slot_attr && a.name == "slot" {
				_emit_str(e, "__mimir_astro_slot_attr(")
				_emit_attr_value(e, a, depth)
				_emit_str(e, ");\n")
				continue
			}
			if (a.is_duplicate || (!check_slot_attr && _is_html_passthrough_attr(a.name, a.name_lower))) &&
			   (a.value_kind == .Expression || a.value_kind == .Template_Literal) {
				_emit_str(e, "void (")
				_emit_attr_value(e, a, depth)
				_emit_str(e, ");\n")
			}

		case ^astro.Shorthand_Attribute:
			if a == nil || !_is_valid_js_ident(a.name) {
				continue
			}
			if check_slot_attr && a.name == "slot" {
				_emit_str(e, "__mimir_astro_slot_attr(")
				_emit_mapped_str(e, a.name, a.name_span)
				_emit_str(e, ");\n")
			}

		case ^astro.Spread_Attribute, ^astro.Tag_Comment:
		}
	}
}

@(private = "file")
_emit_directive_check_stmt :: proc(e: ^_Emitter, d: ^astro.Directive, depth: u32) {
	_emit_directive_call_expr(e, d, depth)
	_emit_str(e, ";\n")
}

@(private = "file")
_emit_directive_call_expr :: proc(e: ^_Emitter, d: ^astro.Directive, depth: u32) {
	fn_name := _directive_helper_name(d)
	if len(fn_name) == 0 {
		// Still evaluate expression if present.
		_emit_str(e, "void (")
		_emit_directive_value(e, d, depth)
		_emit_byte(e, ')')
		return
	}
	_emit_str(e, fn_name)
	_emit_byte(e, '(')
	_emit_directive_value(e, d, depth)
	_emit_byte(e, ')')
}

@(private = "file", require_results)
_directive_helper_name :: proc "contextless" (d: ^astro.Directive) -> string {
	switch d.prefix {
	case .Class_List:
		return "__mimir_astro_directive_class_list"
	case .Set_Html:
		return "__mimir_astro_directive_set_html"
	case .Set_Text:
		return "__mimir_astro_directive_set_text"
	case .Client:
		switch d.sub_name {
		case "load":
			return "__mimir_astro_directive_client_load"
		case "idle":
			return "__mimir_astro_directive_client_idle"
		case "visible":
			return "__mimir_astro_directive_client_visible"
		case "media":
			return "__mimir_astro_directive_client_media"
		case "only":
			return "__mimir_astro_directive_client_only"
		case:
			return "__mimir_astro_directive_client_custom"
		}
	case .Server_Defer:
		return "__mimir_astro_directive_server_defer"
	case .Transition:
		switch d.sub_name {
		case "name":
			return "__mimir_astro_directive_transition_name"
		case "animate":
			return "__mimir_astro_directive_transition_animate"
		case "persist":
			return "__mimir_astro_directive_transition_persist"
		case "persist-props":
			return "__mimir_astro_directive_transition_persist_props"
		}
		return ""
	case .Is_Raw:
		return "__mimir_astro_directive_is_raw"
	case .Define_Vars:
		return "__mimir_astro_directive_define_vars"
	case .Is_Inline, .Is_Global:
		return ""
	}
	return ""
}

// =============================================================================
// Attribute & Directive Value Lowering
// =============================================================================

@(private = "file")
_emit_attr_value :: proc(e: ^_Emitter, a: ^astro.Attribute, depth: u32) {
	switch a.value_kind {
	case .Boolean:
		_emit_mapped_str(e, "true", a.name_span)
	case .Quoted, .Unquoted:
		vspan := a.value_span if !sp.is_empty(a.value_span) else a.span
		_emit_js_string_lit_mapped(e, a.decoded_value, vspan)
	case .Template_Literal:
		if a.expr != nil && !sp.is_empty(a.value_span) {
			_emit_js_expr_with_host_subst(e, a.expr, a.value_span, depth + 1)
		} else {
			vspan := a.value_span if !sp.is_empty(a.value_span) else a.span
			_emit_js_string_lit_mapped(e, a.decoded_value, vspan)
		}
	case .Expression:
		_emit_attr_expr_val(e, a.expr, a.value_span, a.span, depth)
	}
}

@(private = "file")
_emit_directive_value :: proc(e: ^_Emitter, d: ^astro.Directive, depth: u32) {
	switch d.value_kind {
	case .Boolean:
		_emit_mapped_str(e, "true", d.name_span)
	case .Quoted, .Unquoted:
		vspan := d.value_span if !sp.is_empty(d.value_span) else d.span
		_emit_js_string_lit_mapped(e, d.decoded_value, vspan)
	case .Template_Literal:
		if d.expr != nil && !sp.is_empty(d.value_span) {
			_emit_js_expr_with_host_subst(e, d.expr, d.value_span, depth + 1)
		} else {
			vspan := d.value_span if !sp.is_empty(d.value_span) else d.span
			_emit_js_string_lit_mapped(e, d.decoded_value, vspan)
		}
	case .Expression:
		_emit_attr_expr_val(e, d.expr, d.value_span, d.span, depth)
	}
}

@(private = "file")
_emit_attr_expr_val :: proc(
	e: ^_Emitter,
	expr: js_ast.Expr,
	val_span: sp.Span,
	fallback_span: sp.Span,
	depth: u32,
) {
	if expr != nil {
		// Wrap sequence expressions in `(...)` so `{ k: (a, b) }` stays valid inside object literals.
		_, is_seq := expr.(^js_ast.Sequence_Expr)
		if is_seq {
			_emit_byte(e, '(')
		}
		_emit_js_expr_with_host_subst(e, expr, val_span, depth + 1)
		if is_seq {
			_emit_byte(e, ')')
		}
		return
	}
	// Empty `attr={}` -> `(void 0)`.
	if txt, ok := _slice_raw(e, val_span); ok && len(strings.trim_space(txt)) == 0 {
		_emit_mapped_str(e, "(void 0)", fallback_span)
		return
	}
	_emit_str(e, "(undefined as any)")
}

// =============================================================================
// Recursive `Host_Expr` Substitution (Zero-Closure Comma-Sequence Lowering)
// =============================================================================

@(private = "file")
_emit_js_expr_with_host_subst :: proc(
	e: ^_Emitter,
	expr: js_ast.Expr,
	expr_span: sp.Span,
	depth: u32,
) {
	if e.oom_hit || depth > _MAX_LOWER_DEPTH {
		_emit_str(e, "__mimir_astro_el_val")
		return
	}

	if expr == nil {
		if !sp.is_empty(expr_span) {
			_emit_verbatim_span(e, expr_span)
		} else {
			_emit_str(e, "undefined")
		}
		return
	}

	// Fast path 1: direct Host_Expr.
	if he, is_host := expr.(^js_ast.Host_Expr); is_host && he != nil {
		_emit_host_expr_as_ts(e, he, depth + 1)
		return
	}

	// Fast path 2: leaf literals / identifiers can never contain a Host_Expr.
	#partial switch _ in expr {
	case ^js_ast.Ident_Ref, ^js_ast.Boolean_Literal, ^js_ast.Null_Literal,
	     ^js_ast.Numeric_Literal, ^js_ast.String_Literal, ^js_ast.This_Expr,
	     ^js_ast.BigInt_Literal, ^js_ast.RegExp_Literal:
		_emit_verbatim_span(e, expr_span)
		return
	}

	// Collect top-level `^js_ast.Host_Expr` occurrences inside `expr` into reusable `e.host_scratch`.
	// `js_ast.walk_expr` does NOT descend into `Host_Expr.payload`, so every collected node
	// is a direct, non-overlapping host markup subtree inside `expr_span`.
	base := len(e.host_scratch)
	defer resize(&e.host_scratch, base)

	wctx: js_ast.Walk_Ctx = ---
	wctx.user_data = e
	wctx.allocator = {}
	clear(&wctx.inline_ancestors)
	wctx.overflow_ancestors = {}
	wctx.depth = 0
	wctx.stopped = false

	jv := js_ast.Visitor{
		kind_filter = {.Host_Expr},
		enter_node = proc(ctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) -> js_ast.Walk_Control {
			em := (^_Emitter)(ctx.user_data)
			if he, ok := node.(^js_ast.Host_Expr); ok && he != nil {
				if _, err := append(&em.host_scratch, he); err != nil {
					em.oom_hit = true
					return .Stop
				}
			}
			return .Continue
		},
	}
	js_ast.walk_expr(expr, &jv, &wctx)
	if e.oom_hit {
		return
	}

	end_idx := len(e.host_scratch)

	// Fast path 3: pure JS/TS expression with zero nested markup -> 1:1 verbatim emit!
	if end_idx == base {
		_emit_verbatim_span(e, expr_span)
		return
	}

	if end_idx - base > 1 {
		slice.sort_by(e.host_scratch[base:end_idx], proc(a, b: ^js_ast.Host_Expr) -> bool {
			return a.span.start < b.span.start
		})
	}

	// Iterate by index so nested `_emit_host_expr_as_ts` calls that grow `e.host_scratch`
	// past `end_idx` cannot invalidate our active range `[base ..< end_idx)`.
	cursor := expr_span.start
	for i := base; i < end_idx; i += 1 {
		he := e.host_scratch[i]
		if he.span.start < cursor || he.span.end > expr_span.end {
			continue
		}
		if he.span.start > cursor {
			_emit_verbatim_span(e, sp.from_bounds(cursor, he.span.start))
		}
		_emit_host_expr_as_ts(e, he, depth + 1)
		cursor = he.span.end
	}
	if cursor < expr_span.end {
		_emit_verbatim_span(e, sp.from_bounds(cursor, expr_span.end))
	}
}

// Lower a `^js_ast.Host_Expr` (embedded Astro markup inside JS) as a pure-TS expression returning
// `__MimirAstroElement` (`__mimir_astro_el_val`).
// Uses a closure-free comma sequence expression `((...), ..., __mimir_astro_el_val)` whenever
// possible so CFA narrowing works across `{maybe && <p>{maybe.name}</p>}` for BOTH `const` and `let`!
@(private = "file")
_emit_host_expr_as_ts :: proc(e: ^_Emitter, he: ^js_ast.Host_Expr, depth: u32) {
	node, ok := astro.host_expr_to_node(he)
	if !ok || node == nil || depth > _MAX_LOWER_DEPTH {
		_emit_str(e, "__mimir_astro_el_val")
		return
	}

	if _node_requires_iife(node, 0) {
		_emit_str(e, "(async () => {\n")
		_lower_node_stmt(e, node, depth + 1)
		_emit_str(e, "return __mimir_astro_el_val;\n})()")
		return
	}

	_emit_byte(e, '(')
	_lower_node_expr(e, node, depth + 1)
	_emit_str(e, ", __mimir_astro_el_val)")
}

@(private = "file", require_results)
_node_requires_iife :: proc(node: astro.Node, depth: u32) -> bool {
	if node == nil || depth > 64 {
		return false
	}
	#partial switch n in node {
	case ^astro.Script_Block:
		return n != nil
	case ^astro.Element:
		if n != nil && !n.is_raw {
			for ch in n.children {
				if _node_requires_iife(ch, depth + 1) {
					return true
				}
			}
		}
	case ^astro.Component:
		if n != nil && !n.is_raw {
			for ch in n.children {
				if _node_requires_iife(ch, depth + 1) {
					return true
				}
			}
		}
	case ^astro.Fragment:
		if n != nil {
			for ch in n.children {
				if _node_requires_iife(ch, depth + 1) {
					return true
				}
			}
		}
	case ^astro.Slot:
		if n != nil {
			for ch in n.children {
				if _node_requires_iife(ch, depth + 1) {
					return true
				}
			}
		}
	case ^astro.Expression:
		if n != nil {
			for ch in n.implicit_children {
				if _node_requires_iife(ch, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

// Emit an Astro node as a valid comma-separated JS expression (no statements).
@(private = "file")
_lower_node_expr :: proc(e: ^_Emitter, node: astro.Node, depth: u32) {
	if node == nil || e.oom_hit || depth > _MAX_LOWER_DEPTH {
		_emit_str(e, "void 0")
		return
	}

	#partial switch n in node {
	case ^astro.Element:
		if n == nil {
			_emit_str(e, "void 0")
			return
		}
		tag_name := n.name if n.ns == .SVG else n.name_lower
		_emit_element_call_expr(e, tag_name, n.name_span, n.attrs, depth)
		if !n.is_raw && !(.No_Expressions in n.flags) {
			_emit_children_comma_expr(e, n.children, depth + 1)
		}

	case ^astro.Component:
		if n == nil {
			_emit_str(e, "void 0")
			return
		}
		if n.is_fragment_named || n.name == "Fragment" {
			_emit_str(e, "void 0")
			_emit_post_attrs_comma_expr(e, n.attrs, check_slot_attr = true, depth = depth)
			if !n.is_raw {
				_emit_children_comma_expr(e, n.children, depth + 1)
			}
			return
		}
		if !_is_valid_js_callee(n.name) {
			_emit_element_call_expr(e, n.name, n.name_span, n.attrs, depth)
			if !n.is_raw {
				_emit_children_comma_expr(e, n.children, depth + 1)
			}
			return
		}
		_emit_component_call_expr(e, n, depth)
		if !n.is_raw {
			_emit_children_comma_expr(e, n.children, depth + 1)
		}

	case ^astro.Fragment:
		_emit_str(e, "void 0")
		if n != nil {
			_emit_children_comma_expr(e, n.children, depth + 1)
		}

	case ^astro.Slot:
		if n == nil {
			_emit_str(e, "void 0")
			return
		}
		_emit_element_call_expr(e, "slot", n.name_span, n.attrs, depth)
		_emit_children_comma_expr(e, n.children, depth + 1)

	case ^astro.Style_Block:
		if n != nil && len(n.attrs) > 0 {
			_emit_element_call_expr(e, "style", n.open_span, n.attrs, depth)
		} else {
			_emit_str(e, "void 0")
		}

	case ^astro.Expression:
		if n == nil || n.is_empty || (n.is_comment_only && len(n.implicit_children) == 0) {
			_emit_str(e, "void 0")
			return
		}
		if len(n.implicit_children) > 0 {
			_emit_str(e, "void 0")
			_emit_children_comma_expr(e, n.implicit_children, depth + 1)
			return
		}
		if n.expr != nil {
			_emit_str(e, "void (")
			_emit_js_expr_with_host_subst(e, n.expr, n.expr_span, depth + 1)
			_emit_byte(e, ')')
		} else {
			_emit_str(e, "void 0")
		}

	case:
		_emit_str(e, "void 0")
	}
}

@(private = "file")
_emit_children_comma_expr :: proc(e: ^_Emitter, children: []astro.Node, depth: u32) {
	if e.oom_hit || depth > _MAX_LOWER_DEPTH {
		return
	}
	for ch in children {
		if ch == nil {
			continue
		}
		#partial switch _ in ch {
		case ^astro.Text, ^astro.Comment, ^astro.Doctype, ^astro.Bogus, ^astro.Frontmatter, ^astro.Document:
			continue
		}
		_emit_str(e, ", ")
		_lower_node_expr(e, ch, depth)
	}
}

@(private = "file")
_emit_element_call_expr :: proc(
	e: ^_Emitter,
	tag_name: string,
	tag_span: sp.Span,
	attrs: []astro.Attr_Item,
	depth: u32,
) {
	seen := _Seen_Keys{}
	defer _seen_keys_destroy(&seen)

	_emit_str(e, "__mimir_astro_el(")
	_emit_js_string_lit_mapped(e, tag_name, tag_span)
	_emit_str(e, ", {")

	first_attr := true
	for item in attrs {
		switch a in item {
		case ^astro.Attribute:
			if a == nil || a.is_duplicate || _is_html_passthrough_attr(a.name, a.name_lower) {
				continue
			}
			key := a.name if len(tag_name) > 0 && _is_svg_case_sensitive_attr(a.name) else a.name_lower
			if _seen_keys_add(&seen, key, e.scratch_alloc) {
				continue
			}
			if !first_attr {
				_emit_str(e, ", ")
			}
			first_attr = false
			_emit_prop_key(e, key, a.name_span)
			_emit_str(e, ": ")
			_emit_attr_value(e, a, depth)

		case ^astro.Spread_Attribute:
			if a == nil || (a.expr == nil && sp.is_empty(a.expr_span)) {
				continue
			}
			if !first_attr {
				_emit_str(e, ", ")
			}
			first_attr = false
			_emit_str(e, "...")
			_emit_attr_expr_val(e, a.expr, a.expr_span, a.span, depth)

		case ^astro.Shorthand_Attribute:
			if a == nil || len(a.name) == 0 || !_is_valid_js_ident(a.name) {
				continue
			}
			if _is_html_passthrough_attr(a.name, a.name) || _seen_keys_add(&seen, a.name, e.scratch_alloc) {
				continue
			}
			if !first_attr {
				_emit_str(e, ", ")
			}
			first_attr = false
			_emit_mapped_str(e, a.name, a.name_span)

		case ^astro.Directive, ^astro.Tag_Comment:
		}
	}
	_emit_str(e, "})")
	_emit_post_attrs_comma_expr(e, attrs, check_slot_attr = false, depth = depth)
}

@(private = "file")
_emit_component_call_expr :: proc(e: ^_Emitter, n: ^astro.Component, depth: u32) {
	seen := _Seen_Keys{}
	defer _seen_keys_destroy(&seen)

	_emit_str(e, "__mimir_astro_comp(")
	_emit_mapped_str(e, n.name, n.name_span)
	_emit_str(e, ", ")
	props_gen_start := _cur_gen_pos(e)
	entries_before := len(e.entries)
	_emit_byte(e, '{')

	first_prop := true
	for item in n.attrs {
		switch a in item {
		case ^astro.Attribute:
			if a == nil || a.is_duplicate || a.name == "slot" {
				continue
			}
			if _seen_keys_add(&seen, a.name, e.scratch_alloc) {
				continue
			}
			if !first_prop {
				_emit_str(e, ", ")
			}
			first_prop = false
			_emit_prop_key(e, a.name, a.name_span)
			_emit_str(e, ": ")
			_emit_attr_value(e, a, depth)

		case ^astro.Spread_Attribute:
			if a == nil || (a.expr == nil && sp.is_empty(a.expr_span)) {
				continue
			}
			if !first_prop {
				_emit_str(e, ", ")
			}
			first_prop = false
			_emit_str(e, "...")
			_emit_attr_expr_val(e, a.expr, a.expr_span, a.span, depth)

		case ^astro.Shorthand_Attribute:
			if a == nil || len(a.name) == 0 || !_is_valid_js_ident(a.name) || a.name == "slot" {
				continue
			}
			if _seen_keys_add(&seen, a.name, e.scratch_alloc) {
				continue
			}
			if !first_prop {
				_emit_str(e, ", ")
			}
			first_prop = false
			_emit_mapped_str(e, a.name, a.name_span)

		case ^astro.Directive, ^astro.Tag_Comment:
		}
	}

	_emit_byte(e, '}')
	if len(e.entries) == entries_before && !sp.is_empty(n.name_span) {
		_push_map_entry(e, props_gen_start, _cur_gen_pos(e), n.name_span.start, n.name_span.end)
	}
	if !n.is_raw && _has_semantic_children(n.children) {
		_emit_str(e, ", true")
	}
	_emit_byte(e, ')')
	_emit_post_attrs_comma_expr(e, n.attrs, check_slot_attr = true, depth = depth)
}

@(private = "file")
_emit_post_attrs_comma_expr :: proc(
	e: ^_Emitter,
	attrs: []astro.Attr_Item,
	check_slot_attr: bool,
	depth: u32,
) {
	for item in attrs {
		switch a in item {
		case ^astro.Directive:
			if a != nil {
				_emit_str(e, ", ")
				_emit_directive_call_expr(e, a, depth)
			}
		case ^astro.Attribute:
			if a == nil {
				continue
			}
			if check_slot_attr && a.name == "slot" {
				_emit_str(e, ", __mimir_astro_slot_attr(")
				_emit_attr_value(e, a, depth)
				_emit_byte(e, ')')
				continue
			}
			if (a.is_duplicate || (!check_slot_attr && _is_html_passthrough_attr(a.name, a.name_lower))) &&
			   (a.value_kind == .Expression || a.value_kind == .Template_Literal) {
				_emit_str(e, ", void (")
				_emit_attr_value(e, a, depth)
				_emit_byte(e, ')')
			}
		case ^astro.Shorthand_Attribute:
			if a != nil && check_slot_attr && a.name == "slot" && _is_valid_js_ident(a.name) {
				_emit_str(e, ", __mimir_astro_slot_attr(")
				_emit_mapped_str(e, a.name, a.name_span)
				_emit_byte(e, ')')
			}
		case ^astro.Spread_Attribute, ^astro.Tag_Comment:
		}
	}
}
