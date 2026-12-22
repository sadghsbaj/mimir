#+vet explicit-allocators
package fuzz

import "base:intrinsics"
import "core:time"

// Deterministic xoshiro256** pseudo-random number generator seeded via splitmix64.
Rng :: struct {
	s: [4]u64,
}

@(private = "file", require_results)
_splitmix64 :: #force_inline proc "contextless" (state: ^u64) -> u64 {
	state^ += 0x9E3779B97F4A7C15
	z := state^
	z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
	z = (z ~ (z >> 27)) * 0x94D049BB133111EB
	return z ~ (z >> 31)
}

@(private = "file", require_results)
_rotl64 :: #force_inline proc "contextless" (x: u64, k: u64) -> u64 {
	return (x << k) | (x >> (64 - k))
}

// Initialize a deterministic xoshiro256** generator from a 64-bit seed.
@(require_results)
rng_seed :: proc "contextless" (seed: u64) -> Rng {
	st := seed
	r: Rng
	r.s[0] = _splitmix64(&st)
	r.s[1] = _splitmix64(&st)
	r.s[2] = _splitmix64(&st)
	r.s[3] = _splitmix64(&st)
	if (r.s[0] | r.s[1] | r.s[2] | r.s[3]) == 0 {
		r.s[0] = 0x243F6A8885A308D3
	}
	return r
}

// Maximum integer representable losslessly in IEEE-754 f64 / JS Number.MAX_SAFE_INTEGER (2^53 - 1).
MAX_SAFE_JSON_SEED :: (u64(1) << 53) - 1

// Produce an entropy-mixed default seed constrained to 53-bit safe JSON integers (1..2^53-1)
// when the user did not supply --seed, so JSON.parse() in JS/TS agents never corrupts --seed reproduction.
@(require_results)
default_random_seed :: proc() -> u64 {
	now_ns := u64(time.time_to_unix_nano(time.now()))
	tick := u64(time.tick_now()._nsec)
	st := now_ns ~ (tick * 0x9E3779B97F4A7C15)
	s := _splitmix64(&st) & MAX_SAFE_JSON_SEED
	return s if s != 0 else 1
}

// Next uniform 64-bit unsigned integer.
@(require_results)
rng_next_u64 :: #force_inline proc "contextless" (r: ^Rng) -> u64 {
	result := _rotl64(r.s[1] * 5, 7) * 9
	t := r.s[1] << 17

	r.s[2] ~= r.s[0]
	r.s[3] ~= r.s[1]
	r.s[1] ~= r.s[2]
	r.s[0] ~= r.s[3]

	r.s[2] ~= t
	r.s[3] = _rotl64(r.s[3], 45)
	return result
}

@(require_results)
rng_u32 :: #force_inline proc "contextless" (r: ^Rng) -> u32 {
	return u32(rng_next_u64(r) >> 32)
}

@(require_results)
rng_u8 :: #force_inline proc "contextless" (r: ^Rng) -> u8 {
	return u8(rng_next_u64(r) >> 56)
}

// Uniform index in [0, n); returns 0 if n <= 0.
@(require_results)
rng_index :: proc "contextless" (r: ^Rng, n: int) -> int {
	if n <= 1 {
		return 0
	}
	un := u64(n)
	// Lemire-style unbiased range reduction using 128-bit multiply.
	x := rng_next_u64(r)
	m := u128(x) * u128(un)
	lo := u64(m)
	if intrinsics.unlikely(lo < un) {
		threshold := (-un) % un
		for lo < threshold {
			x = rng_next_u64(r)
			m = u128(x) * u128(un)
			lo = u64(m)
		}
	}
	return int(m >> 64)
}

// Uniform signed integer in inclusive [lo, hi].
@(require_results)
rng_int_range :: proc "contextless" (r: ^Rng, lo, hi: i64) -> i64 {
	if hi <= lo {
		return lo
	}
	span := u64(hi) - u64(lo)
	if span == max(u64) {
		return i64(rng_next_u64(r))
	}
	n := span + 1
	x := rng_next_u64(r)
	m := u128(x) * u128(n)
	rem := u64(m)
	if intrinsics.unlikely(rem < n) {
		threshold := (-n) % n
		for rem < threshold {
			x = rng_next_u64(r)
			m = u128(x) * u128(n)
			rem = u64(m)
		}
	}
	return i64(u64(lo) + u64(m >> 64))
}

// Uniform float in [0.0, 1.0).
@(require_results)
rng_f64_unit :: #force_inline proc "contextless" (r: ^Rng) -> f64 {
	return f64(rng_next_u64(r) >> 11) * (1.0 / 9007199254740992.0)
}

@(require_results)
rng_bool :: #force_inline proc "contextless" (r: ^Rng) -> bool {
	return (rng_next_u64(r) & 1) != 0
}

// Returns true with probability num/den.
@(require_results)
rng_chance :: #force_inline proc "contextless" (r: ^Rng, num, den: int) -> bool {
	if num <= 0 || den <= 0 {
		return false
	}
	if num >= den {
		return true
	}
	return rng_index(r, den) < num
}
