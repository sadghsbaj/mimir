#+vet explicit-allocators
package arena

import "core:mem"
import "core:mem/virtual"
import "core:sync"

DEFAULT_POOL_MAX_IDLE :: 16

// Zero value `{}` uses `DEFAULT_POOL_MAX_IDLE` (16) and default `Arena_Options{}`.
Pool_Options :: struct {
	arena_opts: Arena_Options,
	max_idle:   int,
}

Pool :: struct {
	mu:            sync.Mutex,
	free_list:     [dynamic]^Arena,
	arena_opts:    Arena_Options,
	max_idle:      int,
	backing_alloc: mem.Allocator,
}

// Initializes `p` with an explicit backing allocator for `^Arena` headers and the idle stack.
pool_init :: proc(p: ^Pool, opts: Pool_Options = {}, backing_alloc: mem.Allocator = context.allocator) {
	p^ = {}
	p.arena_opts = opts.arena_opts
	p.max_idle = opts.max_idle if opts.max_idle > 0 else DEFAULT_POOL_MAX_IDLE
	p.backing_alloc = backing_alloc
	p.free_list = make([dynamic]^Arena, 0, p.max_idle, backing_alloc)
}

// Destroys every idle arena, frees `^Arena` headers and the free list, and zeroes `p^`.
pool_destroy :: proc(p: ^Pool) {
	sync.mutex_lock(&p.mu)
	for a in p.free_list {
		destroy(a)
		free(a, p.backing_alloc)
	}
	delete(p.free_list)
	sync.mutex_unlock(&p.mu)
	p^ = {}
}

// Pops an idle arena LIFO under `p.mu`, or allocates and initializes a fresh arena outside the lock.
@(require_results)
pool_acquire :: proc(p: ^Pool) -> (^Arena, virtual.Allocator_Error) {
	if sync.guard(&p.mu) {
		if len(p.free_list) > 0 {
			return pop(&p.free_list), nil
		}
	}

	a, alloc_err := new(Arena, p.backing_alloc)
	if alloc_err != nil {
		return nil, alloc_err
	}
	if init_err := init(a, p.arena_opts); init_err != nil {
		free(a, p.backing_alloc)
		return nil, init_err
	}
	return a, nil
}

// Resets `a` outside the lock, then returns it to the LIFO stack or destroys/frees it if full.
pool_release :: proc(p: ^Pool, a: ^Arena) {
	if a == nil {
		return
	}

	reset(a)

	kept := false
	if sync.guard(&p.mu) {
		if len(p.free_list) < p.max_idle {
			append(&p.free_list, a)
			kept = true
		}
	}

	if !kept {
		destroy(a)
		free(a, p.backing_alloc)
	}
}
