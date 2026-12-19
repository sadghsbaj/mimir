#+vet explicit-allocators
#+private
package parser

import "base:intrinsics"
import "core:mem"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"

// Discriminant for flat cover-grammar elements parsed inside `(...)` before `=>` disambiguation.
Cover_Element_Kind :: enum u8 {
	Ident           = 0,
	Ident_With_Init = 1,
	Lit_With_Init   = 2,
	Expr            = 3,
	Spread          = 4,
}

// Single item recorded during CoverParenthesizedExpressionAndArrowParameterList parsing.
Cover_Element :: struct {
	kind:          Cover_Element_Kind,
	span:          sp.Span,
	expr:          ast.Expr,
	ident_span:    sp.Span,
	ident_name:    string,
	ident_escaped: bool,
	init:          ast.Expr,
	spread_span:   sp.Span,
}

// Deferred `{ a = expr }` cover initialized name awaiting object-destructuring consumption.
Cover_Initialized_Name :: struct {
	span:        sp.Span,
	initializer: ast.Expr,
}

// Records a parenthesized assignment target error span keyed by the inner expression's start offset.
Parenthesized_Target :: struct {
	expr_start: u32,
	error_span: sp.Span,
}

// Arena-backed scratch stack for CoverParenthesizedExpressionAndArrowParameterList elements.
// Uses 1-instruction `len = base` truncation (zero `runtime::_resize_dynamic_array` calls) and
// cold direct `arena.alloc_slice` growth (zero `mem.Allocator` indirection).
Cover_Scratch :: struct {
	data: [^]Cover_Element,
	len:  int,
	cap:  int,
}

cover_scratch_push :: #force_inline proc(p: ^Parser, elem: Cover_Element) #no_bounds_check {
	s := &p.state.cover_elements
	n := s.len
	if intrinsics.likely(n < s.cap) {
		s.data[n] = elem
		s.len = n + 1
		return
	}
	_cover_scratch_push_grow(p, elem)
}

@(private = "file", cold)
_cover_scratch_push_grow :: #force_no_inline proc(p: ^Parser, elem: Cover_Element) #no_bounds_check {
	s := &p.state.cover_elements
	new_cap := max(s.cap * 2, 16)
	buf, err := arena.alloc_slice(p.a, Cover_Element, new_cap)
	if err != nil {
		handle_oom(p)
		return
	}
	if s.len > 0 {
		copy(buf[:s.len], s.data[:s.len])
	}
	buf[s.len] = elem
	s.data = raw_data(buf)
	s.cap = new_cap
	s.len += 1
}

cover_scratch_truncate :: #force_inline proc "contextless" (s: ^Cover_Scratch, new_len: int) {
	s.len = new_len
}

@(require_results)
cover_scratch_slice :: #force_inline proc "contextless" (s: ^Cover_Scratch, lo, hi: int) -> []Cover_Element #no_bounds_check {
	if lo >= hi || s.data == nil {
		return nil
	}
	return s.data[lo:hi]
}

// Auxiliary parser state for cover grammar, trailing commas, TS lookahead caches, and deferred errors.
Parser_State :: struct {
	cover_elements:             Cover_Scratch,
	cover_depth:                u32,
	mentions_await:             bool,
	cover_parenthesized:        [dynamic]u32,
	cover_initialized_name:     map[u32]Cover_Initialized_Name,
	trailing_commas:            map[u32]sp.Span,
	parenthesized_targets:      [dynamic]Parenthesized_Target,
	deferred_script_errors:     [dynamic]diag.Diagnostic,
	deferred_module_errors:     [dynamic]diag.Diagnostic,
	has_module_syntax:            bool,
	encountered_await_identifier: bool,
	statement_checkpoints:        [dynamic]Statement_Checkpoint,
	not_parenthesized_arrow:      map[u32]struct{},
	type_argument_depth:        u32,
	type_argument_lookahead:    ^Type_Argument_Lookahead,
	in_ts_namespace_body:       bool,
	reported_ambient_statement: bool,
}

// Configure allocators lazily on all containers in s with zero initial allocations.
state_init :: proc "contextless" (s: ^Parser_State, alloc: mem.Allocator) {
	s^ = {}
	s.cover_parenthesized.allocator = alloc
	s.cover_initialized_name.allocator = alloc
	s.trailing_commas.allocator = alloc
	s.parenthesized_targets.allocator = alloc
	s.deferred_script_errors.allocator = alloc
	s.deferred_module_errors.allocator = alloc
	s.statement_checkpoints.allocator = alloc
	s.not_parenthesized_arrow.allocator = alloc
}

// Fast lightweight reset of an already-initialized Parser_State for Embedded_Session reuse.
state_reset_reuse :: proc(s: ^Parser_State) {
	s.cover_elements.len = 0
	if intrinsics.unlikely(len(s.cover_parenthesized) > 0) { clear(&s.cover_parenthesized) }
	if intrinsics.unlikely(len(s.cover_initialized_name) > 0) { clear(&s.cover_initialized_name) }
	if intrinsics.unlikely(len(s.trailing_commas) > 0) { clear(&s.trailing_commas) }
	if intrinsics.unlikely(len(s.parenthesized_targets) > 0) { clear(&s.parenthesized_targets) }
	if intrinsics.unlikely(len(s.deferred_script_errors) > 0) { clear(&s.deferred_script_errors) }
	if intrinsics.unlikely(len(s.deferred_module_errors) > 0) { clear(&s.deferred_module_errors) }
	if intrinsics.unlikely(len(s.statement_checkpoints) > 0) { clear(&s.statement_checkpoints) }
	if intrinsics.unlikely(len(s.not_parenthesized_arrow) > 0) { clear(&s.not_parenthesized_arrow) }
	s.cover_depth = 0
	s.mentions_await = false
	s.has_module_syntax = false
	s.encountered_await_identifier = false
	s.type_argument_depth = 0
	s.type_argument_lookahead = nil
	s.in_ts_namespace_body = false
	s.reported_ambient_statement = false
}

// Record that an expression starting at `start` was wrapped in parentheses (used when omit_parens is true).
state_add_cover_parenthesized :: proc(s: ^Parser_State, start: u32) {
	_, _ = append(&s.cover_parenthesized, start)
}

// Return true iff `start` was recorded as parenthesized.
@(require_results)
state_is_cover_parenthesized :: #force_inline proc "contextless" (s: ^Parser_State, start: u32) -> bool {
	if intrinsics.unlikely(len(s.cover_parenthesized) > 0) {
		return _state_is_cover_parenthesized_slow(s, start)
	}
	return false
}

@(private = "file", require_results)
_state_is_cover_parenthesized_slow :: proc "contextless" (s: ^Parser_State, start: u32) -> bool {
	for i := len(s.cover_parenthesized) - 1; i >= 0; i -= 1 {
		if s.cover_parenthesized[i] == start {
			return true
		}
	}
	return false
}

// Record an invalid parenthesized assignment target span for an expression starting at `expr_start`.
state_add_parenthesized_target :: proc(s: ^Parser_State, expr_start: u32, error_span: sp.Span) {
	_, _ = append(&s.parenthesized_targets, Parenthesized_Target{
		expr_start = expr_start,
		error_span = error_span,
	})
}

// Pop and return the most recent parenthesized-target error span matching `expr_start`, if any.
@(require_results)
state_pop_parenthesized_target_error :: #force_inline proc(
	s: ^Parser_State,
	expr_start: u32,
) -> (
	sp.Span,
	bool,
) {
	if intrinsics.unlikely(len(s.parenthesized_targets) > 0) {
		return _state_pop_parenthesized_target_error_slow(s, expr_start)
	}
	return sp.SPAN_NONE, false
}

@(private = "file", cold, require_results)
_state_pop_parenthesized_target_error_slow :: proc(
	s: ^Parser_State,
	expr_start: u32,
) -> (
	sp.Span,
	bool,
) {
	for i := len(s.parenthesized_targets) - 1; i >= 0; i -= 1 {
		if s.parenthesized_targets[i].expr_start == expr_start {
			err_span := s.parenthesized_targets[i].error_span
			ordered_remove(&s.parenthesized_targets, i)
			return err_span, true
		}
	}
	return sp.SPAN_NONE, false
}

// Discard all parenthesized-target entries whose expr_start >= min_start.
state_clear_parenthesized_targets_from :: #force_inline proc(s: ^Parser_State, min_start: u32) {
	if intrinsics.unlikely(len(s.parenthesized_targets) > 0) {
		_state_clear_parenthesized_targets_from_slow(s, min_start)
	}
}

@(private = "file", cold)
_state_clear_parenthesized_targets_from_slow :: proc(s: ^Parser_State, min_start: u32) {
	if min_start == 0 {
		clear(&s.parenthesized_targets)
		return
	}
	w := 0
	for i in 0 ..< len(s.parenthesized_targets) {
		if s.parenthesized_targets[i].expr_start < min_start {
			s.parenthesized_targets[w] = s.parenthesized_targets[i]
			w += 1
		}
	}
	resize(&s.parenthesized_targets, w)
}

// Remove any cover_initialized_name and trailing_commas entries with key >= min_start (used on rewind).
state_trim_maps_from :: proc(s: ^Parser_State, min_start: u32) {
	if len(s.cover_initialized_name) > 0 {
		for {
			batch: [16]u32
			count := 0
			for k in s.cover_initialized_name {
				if k >= min_start {
					batch[count] = k
					count += 1
					if count == len(batch) {
						break
					}
				}
			}
			for i in 0 ..< count {
				delete_key(&s.cover_initialized_name, batch[i])
			}
			if count < len(batch) {
				break
			}
		}
	}

	if len(s.trailing_commas) > 0 {
		for {
			batch: [16]u32
			count := 0
			for k in s.trailing_commas {
				if k >= min_start {
					batch[count] = k
					count += 1
					if count == len(batch) {
						break
					}
				}
			}
			for i in 0 ..< count {
				delete_key(&s.trailing_commas, batch[i])
			}
			if count < len(batch) {
				break
			}
		}
	}
}
