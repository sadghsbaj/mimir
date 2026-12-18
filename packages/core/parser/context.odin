#+vet explicit-allocators
#+private
package parser

import "mimir:source"

// ECMAScript / TypeScript grammar context flags (analogous to Oxc's Context).
Context_Flag :: enum u16 {
	In                         = 0,
	Yield                      = 1,
	Await                      = 2,
	Return                     = 3,
	Decorator                  = 4,
	Disallow_Conditional_Types = 5,
	Ambient                    = 6,
	Top_Level                  = 7,
	New_Target                 = 8,
	Disallow_Await_Expr        = 9,
	Disallow_Yield_Expr        = 10,
	Disallow_Arrow_Return_Type = 11,
	Disallow_As_Expr           = 12,
}

Context :: bit_set[Context_Flag; u16]

// Syntactic context in which a statement is parsed (governs lexical/function declarations).
Statement_Context :: enum u8 {
	Program        = 0,
	Statement_List = 1,
	If             = 2,
	Label          = 3,
	Do             = 4,
	While          = 5,
	With           = 6,
	For            = 7,
}

// Return true iff stmt_ctx is a single-statement position (if/for/while/do/with/label).
@(require_results)
stmt_ctx_is_single_statement :: #force_inline proc "contextless" (ctx: Statement_Context) -> bool {
	return ctx != .Program && ctx != .Statement_List
}

// Derive the initial parser Context for a Source_Descriptor and Parse_Options.
@(require_results)
default_context :: proc "contextless" (
	desc: source.Source_Descriptor,
	opts: Parse_Options,
) -> Context {
	ctx := Context{.In, .Top_Level}
	if desc.module_kind == .Module {
		ctx += {.Await}
	}
	if desc.module_kind == .CommonJS {
		ctx += {.Return, .New_Target}
	}
	if opts.allow_return_outside_function {
		ctx += {.Return}
	}
	if source.descriptor_is_dts(desc) {
		ctx += {.Ambient}
	}
	return ctx
}

@(require_results)
ctx_has_in :: #force_inline proc "contextless" (ctx: Context) -> bool {
	return .In in ctx
}

@(require_results)
ctx_has_yield :: #force_inline proc "contextless" (ctx: Context) -> bool {
	return .Yield in ctx
}

@(require_results)
ctx_has_await :: #force_inline proc "contextless" (ctx: Context) -> bool {
	return .Await in ctx
}

@(require_results)
ctx_has_return :: #force_inline proc "contextless" (ctx: Context) -> bool {
	return .Return in ctx
}

@(require_results)
ctx_has_decorator :: #force_inline proc "contextless" (ctx: Context) -> bool {
	return .Decorator in ctx
}

@(require_results)
ctx_has_disallow_conditional_types :: #force_inline proc "contextless" (ctx: Context) -> bool {
	return .Disallow_Conditional_Types in ctx
}

@(require_results)
ctx_has_ambient :: #force_inline proc "contextless" (ctx: Context) -> bool {
	return .Ambient in ctx
}

@(require_results)
ctx_has_top_level :: #force_inline proc "contextless" (ctx: Context) -> bool {
	return .Top_Level in ctx
}

@(require_results)
ctx_has_new_target :: #force_inline proc "contextless" (ctx: Context) -> bool {
	return .New_Target in ctx
}

@(require_results)
ctx_has_disallow_await_expr :: #force_inline proc "contextless" (ctx: Context) -> bool {
	return .Disallow_Await_Expr in ctx
}

@(require_results)
ctx_has_disallow_yield_expr :: #force_inline proc "contextless" (ctx: Context) -> bool {
	return .Disallow_Yield_Expr in ctx
}

@(require_results)
ctx_has_disallow_arrow_return_type :: #force_inline proc "contextless" (ctx: Context) -> bool {
	return .Disallow_Arrow_Return_Type in ctx
}

@(require_results)
ctx_has_disallow_as_expr :: #force_inline proc "contextless" (ctx: Context) -> bool {
	return .Disallow_As_Expr in ctx
}

// Update p.ctx by adding `add` and removing `remove`, returning the previous Context for restoration.
@(require_results)
ctx_with :: #force_inline proc "contextless" (
	p: ^Parser,
	add: Context,
	remove: Context = {},
) -> Context {
	prev := p.ctx
	p.ctx = (p.ctx | add) - remove
	return prev
}

// Restore p.ctx to a previously saved Context.
ctx_restore :: #force_inline proc "contextless" (p: ^Parser, prev: Context) {
	p.ctx = prev
}
