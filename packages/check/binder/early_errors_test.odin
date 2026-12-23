#+vet explicit-allocators
package binder

import "core:testing"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import "mimir:str"

@(private = "file")
_EE_File :: struct {
	sf:   ^source.Source_File,
	prog: ^ast.Program,
	id:   File_Id,
}

@(private = "file")
_ee_parse_and_add :: proc(
	t: ^testing.T,
	pb: ^Program_Binder,
	parse_arena: ^arena.Arena,
	src_id: sp.Source_Id,
	path: string,
	code: string,
	desc: source.Source_Descriptor,
) -> _EE_File {
	sf_val, s_err := source.from_string(src_id, path, code, desc)
	testing.expect(t, s_err == nil, "source.from_string failed")
	sf, a_err := arena.alloc_clone(parse_arena, sf_val)
	testing.expect(t, a_err == nil && sf != nil, "alloc_clone Source_File failed")

	pbag: diag.Diag_Bag
	b_err := diag.bag_init(&pbag, {}, context.allocator)
	testing.expect(t, b_err == nil, "bag_init failed")
	defer diag.bag_destroy(&pbag)

	pr := parser.parse(parse_arena, sf, &pbag)
	testing.expect(t, pr.program != nil, "parser returned nil program")
	testing.expect(t, !pr.has_fatal_error, "parser hit fatal error")

	fid, f_err := program_binder_add_file(pb, sf, pr.program)
	testing.expect(t, f_err == nil, "program_binder_add_file failed")
	return _EE_File{sf = sf, prog = pr.program, id = fid}
}

@(private = "file")
_has_diag :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code, tag: string = "") -> bool {
	for d in bag.items {
		if d.code == code && (len(tag) == 0 || d.tag == tag) {
			return true
		}
	}
	return false
}

@(private = "file")
_EE_Ctx :: struct {
	pb:  Program_Binder,
	pa:  arena.Arena,
	bag: diag.Diag_Bag,
	fid: File_Id,
}

@(private = "file")
_bind_single :: proc(
	t: ^testing.T,
	ctx: ^_EE_Ctx,
	src: string,
	desc: source.Source_Descriptor,
	opts: Program_Binder_Options = {},
) {
	ctx^ = {}
	testing.expect(t, arena.init(&ctx.pa) == nil, "parse arena")
	testing.expect(t, diag.bag_init(&ctx.bag, {}, context.allocator) == nil, "bag init")
	testing.expect(t, program_binder_init(&ctx.pb, &ctx.bag, context.allocator, opts) == nil, "pb init")
	bf := _ee_parse_and_add(t, &ctx.pb, &ctx.pa, sp.Source_Id(1), "test.ts", src, desc)
	testing.expect(t, program_binder_link(&ctx.pb) == nil, "link")
	ctx.fid = bf.id
}

@(private = "file")
_ee_destroy :: proc(ctx: ^_EE_Ctx) {
	program_binder_destroy(&ctx.pb)
	diag.bag_destroy(&ctx.bag)
	arena.destroy(&ctx.pa)
}

// =============================================================================
// 1. P0 Timeout #1: Unreachable loops never self-loop
// =============================================================================

@(test)
test_unreachable_loops_no_self_loop :: proc(t: ^testing.T) {
	ctx: _EE_Ctx
	_bind_single(t, &ctx, `
		function f(arr: number[]) {
			while (true) {}
			while (null) {}
			do {} while (false);
			for (const x of arr) { void x; }
			for (const k in arr) { void k; }
			if (arr) { void arr; }
			const dead = arr;
			return dead;
		}
	`, source.descriptor_ts(.Module))
	defer _ee_destroy(&ctx)
	testing.expect_value(t, ctx.bag.error_count, u32(0))

	f := get_file(&ctx.pb, ctx.fid)
	for fn, idx in f.flow_nodes {
		if .Loop_Label in fn.flags {
			edges := flow_node_edges(fn, f.flow_edges)
			testing.expect(t, !(len(edges) == 1 && edges[0] == Flow_Id(idx)), "Loop_Label must never self-loop as sole antecedent")
		}
	}
}

// =============================================================================
// 2. R2: .Export_Value in SYMBOL_VALUE_MASK & type-only export *
// =============================================================================

@(test)
test_export_value_in_symbol_value_mask :: proc(t: ^testing.T) {
	testing.expect(t, .Export_Value in SYMBOL_VALUE_MASK, ".Export_Value must be in SYMBOL_VALUE_MASK")

	ctx: _EE_Ctx
	_bind_single(t, &ctx, `
		export default "hello";
	`, source.descriptor_ts(.Module))
	defer _ee_destroy(&ctx)
	testing.expect_value(t, ctx.bag.error_count, u32(0))
	def_sym, amb := resolve_module_export(&ctx.pb, ctx.fid, str.ATOM_DEFAULT)
	testing.expect(t, !amb && def_sym != SYMBOL_ID_NONE, "default export resolved")
	sym := get_symbol(&ctx.pb, def_sym)
	testing.expect(t, sym != nil && (sym.flags & SYMBOL_VALUE_MASK) != {}, "default expr export has value meaning")
}

// =============================================================================
// 3. R3: Script-mode namespaces & same-block non-exported locals
// =============================================================================

@(test)
test_script_namespace_merging_and_local_conflict :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect(t, arena.init(&pa) == nil, "parse arena")
	defer arena.destroy(&pa)

	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == nil, "bag init")
	defer diag.bag_destroy(&bag)

	pb: Program_Binder
	testing.expect(t, program_binder_init(&pb, &bag, context.allocator) == nil, "pb init")
	defer program_binder_destroy(&pb)

	// Two script files with `namespace A { export ... }` MUST remain scripts and merge into globals.
	f1 := _ee_parse_and_add(t, &pb, &pa, sp.Source_Id(1), "a.ts", `
		namespace SharedNS {
			export var x = 1;
		}
		class Point {
			static Origin = 0;
		}
		namespace Point {
			function Origin() { return 1; }
		}
	`, source.descriptor_ts(.Unambiguous))
	f2 := _ee_parse_and_add(t, &pb, &pa, sp.Source_Id(2), "b.ts", `
		namespace SharedNS {
			export var y = 2;
		}
		const sum = SharedNS.x + SharedNS.y;
	`, source.descriptor_ts(.Unambiguous))
	testing.expect(t, program_binder_link(&pb) == nil, "link")

	testing.expect(t, !get_file(&pb, f1.id).is_external_module, "namespace script file 1 is not external module")
	testing.expect(t, !get_file(&pb, f2.id).is_external_module, "namespace script file 2 is not external module")
	testing.expect_value(t, bag.error_count, u32(0))

	ns_atom, ok := str.interner_lookup(&pb.interner, "SharedNS")
	testing.expect(t, ok, "SharedNS interned")
	ns_sym_id := resolve_name(&pb, f2.id, f2.prog.id, ns_atom, SYMBOL_VALUE_MASK)
	testing.expect(t, ns_sym_id != SYMBOL_ID_NONE, "SharedNS merged in globals")
	ns_sym := get_symbol(&pb, ns_sym_id)
	x_atom, _ := str.interner_lookup(&pb.interner, "x")
	y_atom, _ := str.interner_lookup(&pb.interner, "y")
	_, has_x := symbol_table_pool_get(&pb.tables, ns_sym.exports, x_atom)
	_, has_y := symbol_table_pool_get(&pb.tables, ns_sym.exports, y_atom)
	testing.expect(t, has_x && has_y, "merged namespace exports both x and y")

	// Same-block conflict between exported and non-exported local MUST still error.
	ctx2: _EE_Ctx
	_bind_single(t, &ctx2, `
		namespace SameBlock {
			export let dup = 1;
			let dup = 2;
		}
	`, source.descriptor_ts(.Unambiguous))
	defer _ee_destroy(&ctx2)
	testing.expect(t, _has_diag(&ctx2.bag, diag.DIAG_T_DUPLICATE_IDENTIFIER), "same-block local vs export conflicts")
}

// =============================================================================
// 4. R4: Shorthand ambient module flag
// =============================================================================

@(test)
test_shorthand_ambient_module_flag :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect(t, arena.init(&pa) == nil, "parse arena")
	defer arena.destroy(&pa)

	pb: Program_Binder
	testing.expect(t, program_binder_init(&pb, nil, context.allocator) == nil, "pb init")
	defer program_binder_destroy(&pb)

	_ = _ee_parse_and_add(t, &pb, &pa, sp.Source_Id(1), "amb.d.ts", `
		declare module "shorthand-only";
		declare module "merged-amb";
		declare module "merged-amb" {
			export const val: number;
		}
	`, source.descriptor_dts(.Script))
	testing.expect(t, program_binder_link(&pb) == nil, "link")

	sh := get_symbol(&pb, get_ambient_module(&pb, "shorthand-only"))
	testing.expect(t, sh != nil && .Shorthand_Ambient_Module in sh.flags, "shorthand flag set")
	testing.expect_value(t, sh.exports, SYMBOL_TABLE_ID_NONE)

	mg := get_symbol(&pb, get_ambient_module(&pb, "merged-amb"))
	testing.expect(t, mg != nil && .Shorthand_Ambient_Module not_in mg.flags, "shorthand flag cleared when merged with body")
	testing.expect(t, mg.exports != SYMBOL_TABLE_ID_NONE, "merged ambient module has exports")
}

// =============================================================================
// 5. R7: Strict-mode eval/arguments & strict reserved words
// =============================================================================

@(test)
test_strict_mode_eval_arguments_and_reserved_words :: proc(t: ^testing.T) {
	// Negative: ES module strict mode catches eval/arguments bindings, assignments, and reserved words.
	{
		ctx: _EE_Ctx
		_bind_single(t, &ctx, `
			export const eval = 1;
			arguments = 2;
			arguments++;
			const static = 3;
			import { x as yield } from "./other";
		`, source.descriptor_ts(.Module))
		defer _ee_destroy(&ctx)
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_S_STRICT_MODE_ASSIGN, "strict_mode_binding"), "eval binding error")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_S_STRICT_MODE_ASSIGN, "strict_mode_assign"), "arguments assign error")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_S_RESERVED_KEYWORD, "strict_reserved_keyword"), "strict reserved word error")
	}

	// Negative: always_strict option enables strict checks in script files.
	{
		ctx: _EE_Ctx
		_bind_single(t, &ctx, `
			function arguments() {}
			var package = 1;
		`, source.descriptor_ts(.Script), Program_Binder_Options{always_strict = true})
		defer _ee_destroy(&ctx)
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_S_STRICT_MODE_ASSIGN, "strict_mode_binding"), "always_strict arguments binding")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_S_RESERVED_KEYWORD, "strict_reserved_keyword"), "always_strict reserved word")
	}

	// Positive: property accesses, ambient declarations, and type signatures remain valid.
	{
		ctx: _EE_Ctx
		_bind_single(t, &ctx, `
			export declare function eval(x: string): any;
			export type Fn = (arguments: any, static: number) => void;
			export function ok(obj: any) {
				obj.eval = 1;
				obj.arguments++;
				arguments[0] = 42;
				return obj.static;
			}
		`, source.descriptor_ts(.Module))
		defer _ee_destroy(&ctx)
		testing.expect_value(t, ctx.bag.error_count, u32(0))
	}
}

// =============================================================================
// 6. R9: Jump targets, labels, and boundary crossings
// =============================================================================

@(test)
test_jump_targets_and_labels :: proc(t: ^testing.T) {
	// Valid labels, breaks, continues, and inner function reusing label name.
	{
		ctx: _EE_Ctx
		_bind_single(t, &ctx, `
			outer: while (true) {
				inner: {
					if (Math.random() > 0.5) break inner;
					if (Math.random() > 0.5) continue outer;
				}
				const fn = () => {
					outer: {
						break outer;
					}
				};
				void fn;
				break;
			}
		`, source.descriptor_ts(.Module))
		defer _ee_destroy(&ctx)
		testing.expect_value(t, ctx.bag.error_count, u32(0))
	}

	// Duplicate label, break across boundary, continue non-iteration label, unlabeled continue outside loop, label on decl.
	{
		ctx: _EE_Ctx
		_bind_single(t, &ctx, `
			export function bad() {
				dup: { dup: {} }
				lbl: { continue lbl; }
				outer: while (true) {
					const f = () => { break outer; };
					void f;
				}
				continue;
				badLbl: const x = 1;
				void x;
			}
		`, source.descriptor_ts(.Module))
		defer _ee_destroy(&ctx)
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_S_INVALID_LABEL, "duplicate_label"), "duplicate label")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_S_INVALID_LABEL, "continue_non_iteration_label"), "continue non-iter")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_S_INVALID_LABEL, "label_crosses_boundary"), "cross-boundary break")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_S_INVALID_BREAK_CONTINUE, "invalid_continue"), "unlabeled continue")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_S_INVALID_LABEL, "label_not_allowed"), "label on decl")
	}
}

// =============================================================================
// 7. R11: Duplicate declarations & preserved valid TS merging
// =============================================================================

@(test)
test_duplicate_decls_and_valid_merging :: proc(t: ^testing.T) {
	// Valid merges: interface+interface, interface+class, get+set pair, static+instance, method overloads.
	{
		ctx: _EE_Ctx
		_bind_single(t, &ctx, `
			export interface M<T> { a: T; }
			export interface M<T> { a: T; b: number; }
			export interface C { x: number; }
			export class C {
				x: number = 1;
				static x: string = "s";
				get v(): number { return 1; }
				set v(val: number) { void val; }
				foo(a: number): void;
				foo(a: string): void;
				foo(a: any) { void a; }
			}
		`, source.descriptor_ts(.Module))
		defer _ee_destroy(&ctx)
		testing.expect_value(t, ctx.bag.error_count, u32(0))
	}

	// Duplicates: class prop+accessor, duplicate type params, numeric key equivalence, duplicate type literal prop, computed Symbol dup.
	{
		ctx: _EE_Ctx
		_bind_single(t, &ctx, `
			export class Bad1 {
				x: number = 1;
				get x() { return 1; }
			}
			export class Bad2<T, T> {
				1 = 1;
				1.0 = 2;
				[Symbol.iterator]() {}
				[Symbol.iterator]() {}
			}
			export type Bad3 = { a: number; a: string };
		`, source.descriptor_ts(.Module))
		defer _ee_destroy(&ctx)
		dup_count := 0
		for d in ctx.bag.items {
			if d.code == diag.DIAG_T_DUPLICATE_IDENTIFIER {
				dup_count += 1
			}
		}
		testing.expect(t, dup_count >= 5, "expected at least 5 duplicate identifier diagnostics")
	}
}

// =============================================================================
// 8. R15: Multiple default exports, export = conflict, ambient export & UMD
// =============================================================================

@(test)
test_module_exports_and_umd_globals :: proc(t: ^testing.T) {
	// Multiple default exports & export = conflict & export declare module
	{
		ctx: _EE_Ctx
		_bind_single(t, &ctx, `
			export default class A {}
			export default class B {}
			export declare module "bad-amb" {}
		`, source.descriptor_ts(.Module))
		defer _ee_destroy(&ctx)
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_S_DUPLICATE_EXPORT, "multiple_default_exports"), "multiple default exports")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_T_INVALID_NAMESPACE_CONTEXT, "export_ambient_module"), "export declare module")
	}
	{
		ctx: _EE_Ctx
		_bind_single(t, &ctx, `
			export const x = 1;
			export = x;
		`, source.descriptor_ts(.Module))
		defer _ee_destroy(&ctx)
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_T_EXPORT_ASSIGNMENT_CONFLICT), "export = conflict")
	}

	// UMD `export as namespace Foo;` resolves in scripts (all meanings) and modules (type/ns only).
	{
		pa: arena.Arena
		testing.expect(t, arena.init(&pa) == nil, "parse arena")
		defer arena.destroy(&pa)
		pb: Program_Binder
		testing.expect(t, program_binder_init(&pb, nil, context.allocator) == nil, "pb init")
		defer program_binder_destroy(&pb)

		_ = _ee_parse_and_add(t, &pb, &pa, sp.Source_Id(1), "lib.d.ts", `
			export function fn(): number;
			export interface Thing { n: number; }
			export as namespace UmdLib;
		`, source.descriptor_dts(.Module))
		f_script := _ee_parse_and_add(t, &pb, &pa, sp.Source_Id(2), "script.ts", `
			const r = UmdLib.fn();
		`, source.descriptor_ts(.Script))
		f_mod := _ee_parse_and_add(t, &pb, &pa, sp.Source_Id(3), "mod.ts", `
			export type T = UmdLib.Thing;
		`, source.descriptor_ts(.Module))
		testing.expect(t, program_binder_link(&pb) == nil, "link")

		umd_atom, ok := str.interner_lookup(&pb.interner, "UmdLib")
		testing.expect(t, ok, "UmdLib interned")
		testing.expect(t, resolve_name(&pb, f_script.id, f_script.prog.id, umd_atom, SYMBOL_VALUE_MASK) != SYMBOL_ID_NONE, "UMD value in script")
		testing.expect(t, resolve_name(&pb, f_mod.id, f_mod.prog.id, umd_atom, SYMBOL_NAMESPACE_MASK) != SYMBOL_ID_NONE, "UMD namespace in module")
		testing.expect_value(t, resolve_name(&pb, f_mod.id, f_mod.prog.id, umd_atom, SYMBOL_VALUE_MASK), SYMBOL_ID_NONE)
	}
}

// =============================================================================
// 9. R17 & R18 & R12/R13: Decorators, #private, Octals, Overloads & Structural Rules
// =============================================================================

@(test)
test_decorators_private_octals_and_structural_rules :: proc(t: ^testing.T) {
	// Decorators & #private outside class
	{
		ctx: _EE_Ctx
		_bind_single(t, &ctx, `
			declare let dec: any;
			@dec((x: any) => x.#priv)
			abstract class A {
				#priv = 1;
				@dec abstract f: number;
				@dec abstract m(): void;
				ok(@dec p: number) { void p; }
			}
			interface BadPriv { #foo: string; }
		`, source.descriptor_ts(.Module))
		defer _ee_destroy(&ctx)
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_S_PRIVATE_NOT_IN_CLASS), "#private outside class / in interface")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_T_INVALID_DECORATOR_TARGET, "decorator_not_valid_here"), "invalid decorator target")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_T_INVALID_DECORATOR_TARGET, "decorator_requires_implementation"), "decorator on abstract method")
	}

	// Octals & leading-zero decimals
	{
		ctx: _EE_Ctx
		_bind_single(t, &ctx, `
			export const a = 0123;
			export const b = 08;
			export const ok = 0o123 + 0x10 + 0;
		`, source.descriptor_ts(.Module))
		defer _ee_destroy(&ctx)
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_S_STRICT_LITERAL, "legacy_octal_literal"), "legacy octal")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_S_STRICT_LITERAL, "leading_zero_decimal"), "leading zero decimal")
	}

	// Overloads, param props, static constructor, setter params, predefined type names, ambient statements
	{
		ctx: _EE_Ctx
		_bind_single(t, &ctx, `
			export function missingImpl(x: number): void;
			export class C {
				constructor(public x: number);
				constructor(x: number) { void x; }
				static constructor() {}
				set a(v?: number) { void v; }
				set b(v = 1) { void v; }
			}
			export class string {}
			export declare namespace Amb {
				interface I {};
			}
		`, source.descriptor_ts(.Module))
		defer _ee_destroy(&ctx)
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_T_MISSING_IMPLEMENTATION, "function_impl_missing"), "missing function impl")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_T_PARAM_PROP_NO_IMPL, "parameter_property_not_allowed"), "param prop on overload")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_T_INVALID_MODIFIER, "static_constructor"), "static constructor")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_P_INVALID_GETTER_SETTER, "setter_optional_param"), "setter optional param")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_P_INVALID_GETTER_SETTER, "setter_param_initializer"), "setter initializer")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_S_RESERVED_KEYWORD, "predefined_type_name"), "predefined type name")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, "statement_in_ambient_context"), "ambient statement")
	}
}

// =============================================================================
// 10. Wave-2 Conformance Early Errors
// =============================================================================

@(test)
test_wave2_ambient_async_and_generator_rules :: proc(t: ^testing.T) {
	// Negative: TS1040 (async in ambient), TS1221 (generator in ambient), TS1222 (generator overload).
	{
		ctx: _EE_Ctx
		_bind_single(t, &ctx, `
			declare async function a(): Promise<void>;
			declare class AmbCls {
				async m(): Promise<void>;
				*g(): Iterable<any>;
			}
			function* ov(x: string): Iterable<any>;
			function* ov(x: any): Iterable<any> { void x; }
			class C {
				*gm(x: string): Iterable<any>;
				*gm(x: any): Iterable<any> { void x; }
			}
		`, source.descriptor_ts(.Module))
		defer _ee_destroy(&ctx)
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_T_INVALID_MODIFIER, "async_in_ambient"), "TS1040 async in ambient")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, "generator_in_ambient"), "TS1221 generator in ambient")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_T_UNEXPECTED_TS_SYNTAX, "generator_overload"), "TS1222 generator overload")
	}

	// Positive: non-generator overloads followed by generator implementation.
	{
		ctx: _EE_Ctx
		_bind_single(t, &ctx, `
			export function ok(x: string): Iterable<any>;
			export function* ok(x: any): Iterable<any> { yield x; }
			export class C {
				m(x: string): Iterable<any>;
				*m(x: any): Iterable<any> { yield x; }
			}
		`, source.descriptor_ts(.Module))
		defer _ee_destroy(&ctx)
		testing.expect_value(t, ctx.bag.error_count, u32(0))
	}
}

@(test)
test_wave2_exported_var_redecl_and_var_hoist_block_conflict :: proc(t: ^testing.T) {
	// Negative: TS2323 (duplicate export var in external module) & TS2481 (var hoisting past let/const).
	{
		ctx: _EE_Ctx
		_bind_single(t, &ctx, `
			export var dupExport: number;
			export var dupExport: number;
			for (let v of []) {
				var v = 0;
			}
		`, source.descriptor_ts(.Module))
		defer _ee_destroy(&ctx)
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_T_DUPLICATE_IDENTIFIER, "duplicate_identifier"), "TS2323 duplicate export var")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_T_DUPLICATE_IDENTIFIER, "var_shadows_block_scoped"), "TS2481 var shadows block-scoped")
	}

	// Positive: Annex B.3.5 `catch (e) { var e; }`, non-exported `var` redecl, and namespace `export var`.
	{
		ctx: _EE_Ctx
		_bind_single(t, &ctx, `
			var x = 1;
			var x = 2;
			export namespace N {
				export var n = 1;
				export var n = 2;
			}
			try {} catch (e) {
				var e = 1;
			}
			for (let k of []) {
				const fn = () => { var k = 1; return k; };
				void fn;
			}
		`, source.descriptor_ts(.Module))
		defer _ee_destroy(&ctx)
		testing.expect_value(t, ctx.bag.error_count, u32(0))
	}
}

@(test)
test_wave2_overload_accessibility_and_merged_member_modifiers :: proc(t: ^testing.T) {
	// Negative: TS2385 (constructor overload accessibility), TS2687 (merged class/interface modifiers), TS2386 (method sig optionality).
	{
		ctx: _EE_Ctx
		_bind_single(t, &ctx, `
			class BadCtor {
				public constructor(a: boolean);
				protected constructor(a: number);
				private constructor(a?: any) { void a; }
			}
			declare class C2 { protected x: number; }
			interface C2 { x: number; }
			type BadOpt = {
				fn?(x: number): number;
				fn(x: string): string;
			};
		`, source.descriptor_ts(.Module))
		defer _ee_destroy(&ctx)
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_T_INVALID_MODIFIER, "overload_accessibility_mismatch"), "TS2385 ctor accessibility")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_T_INVALID_MODIFIER, "conflicting_member_modifiers"), "TS2687 class/interface merge modifiers")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_T_INVALID_MODIFIER, "overload_optionality_mismatch"), "TS2386 method sig optionality")
	}

	// Positive: unspecified + explicit `public` match; matching class+interface public modifiers match.
	{
		ctx: _EE_Ctx
		_bind_single(t, &ctx, `
			export class GoodCtor {
				constructor(a: number);
				public constructor(a?: number) { void a; }
			}
			export declare class C1 { public x: number; }
			export interface C1 { x: number; }
			export type GoodOpt = {
				fn?(x: number): number;
				fn?(x: string): string;
			};
		`, source.descriptor_ts(.Module))
		defer _ee_destroy(&ctx)
		testing.expect_value(t, ctx.bag.error_count, u32(0))
	}
}

@(test)
test_wave2_type_predicate_position_and_param_rules :: proc(t: ^testing.T) {
	// Negative: TS1228 (type predicate on var/prop/getter), TS1346 (use strict non-simple params), TS1196 (catch annotation), TS2371 (sig initializer).
	{
		ctx: _EE_Ctx
		_bind_single(t, &ctx, `
			var badPred: this is string;
			class C {
				p: this is C;
				get g(): this is C { return true; }
			}
			function badStrict(a = 1) {
				"use strict";
				return a;
			}
			try {} catch (e: Error) { void e; }
			interface BadInit {
				(x = 1): void;
			}
		`, source.descriptor_ts(.Module))
		defer _ee_destroy(&ctx)
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_T_TYPE_PREDICATE_POSITION, "type_predicate_position"), "TS1228 type predicate position")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_S_STRICT_MODE_ASSIGN, "use_strict_non_simple_params"), "TS1346 use strict non-simple params")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_T_INVALID_TYPE_ANNOTATION, "catch_var_type_annotation"), "TS1196 catch var type annotation")
		testing.expect(t, _has_diag(&ctx.bag, diag.DIAG_T_UNEXPECTED_TS_SYNTAX, "param_initializer_in_signature"), "TS2371 sig param initializer")
	}

	// Positive: valid type predicates in function/method/arrow/call-sig/method-sig/fn-type return position, `catch (e: unknown)`.
	{
		ctx: _EE_Ctx
		_bind_single(t, &ctx, `
			export function isStr(x: unknown): x is string { return typeof x === "string"; }
			export const arrowPred = (x: unknown): x is number => typeof x === "number";
			export class C {
				isSelf(): this is C { return true; }
			}
			export interface I {
				(x: unknown): x is string;
				check(x: unknown): x is number;
			}
			export type FnPred = (x: unknown) => x is boolean;
			export function okStrict(a: number) {
				"use strict";
				return a;
			}
			try {} catch (e: unknown) { void e; }
		`, source.descriptor_ts(.Module))
		defer _ee_destroy(&ctx)
		testing.expect_value(t, ctx.bag.error_count, u32(0))
	}
}

@(test)
test_wave2_export_as_namespace_not_in_local_scope :: proc(t: ^testing.T) {
	pa: arena.Arena
	testing.expect(t, arena.init(&pa) == nil, "parse arena")
	defer arena.destroy(&pa)

	pb: Program_Binder
	testing.expect(t, program_binder_init(&pb, nil, context.allocator) == nil, "pb init")
	defer program_binder_destroy(&pb)

	f0 := _ee_parse_and_add(t, &pb, &pa, sp.Source_Id(1), "0.ts", `export const a = 1;`, source.descriptor_ts(.Module))
	f1 := _ee_parse_and_add(t, &pb, &pa, sp.Source_Id(2), "1.ts", `export * as ns from "./0";`, source.descriptor_ts(.Module))
	testing.expect(t, program_binder_set_module_edge(&pb, f1.id, "./0", f0.id) == nil, "edge")
	testing.expect(t, program_binder_link(&pb) == nil, "link")

	ns_atom, ok := str.interner_lookup(&pb.interner, "ns")
	testing.expect(t, ok, "ns interned")
	// `ns` MUST NOT resolve inside 1.ts's own lexical scope.
	testing.expect_value(t, resolve_name(&pb, f1.id, f1.prog.id, ns_atom, SYMBOL_ALL_MASK), SYMBOL_ID_NONE)
	// `ns` MUST still be exported externally on 1.ts's module exports table.
	exp_sym, amb := resolve_module_export(&pb, f1.id, ns_atom)
	testing.expect(t, !amb && exp_sym != SYMBOL_ID_NONE, "ns exported externally")
}
