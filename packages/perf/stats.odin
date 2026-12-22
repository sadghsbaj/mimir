#+vet explicit-allocators
package mimir_perf

import "core:math"
import "core:mem"
import "core:slice"

// Sanitize a float to prevent NaN/Inf propagation.
@(private = "file", require_results)
_finite_or_zero :: #force_inline proc "contextless" (v: f64) -> f64 {
	if math.is_nan(v) || math.is_inf(v, 0) {
		return 0.0
	}
	return v
}

// Compute linear-interpolated percentile `q` in [0.0, 1.0] on a pre-sorted non-empty slice.
@(private = "file", require_results)
_sorted_percentile :: proc "contextless" (sorted: []f64, q: f64) -> f64 {
	n := len(sorted)
	if n == 0 {
		return 0.0
	}
	if n == 1 {
		return sorted[0]
	}
	clamped_q := clamp(q, 0.0, 1.0)
	pos := clamped_q * f64(n - 1)
	lo := int(math.floor(pos))
	hi := int(math.ceil(pos))
	if lo < 0 {
		lo = 0
	}
	if hi >= n {
		hi = n - 1
	}
	if lo == hi {
		return sorted[lo]
	}
	frac := pos - f64(lo)
	return sorted[lo] + frac * (sorted[hi] - sorted[lo])
}

// Compute summary statistics (min, max, p50, p95, p99, mean, iqr, cv_pct, ops_per_sec)
// without mutating `samples`.
// `unit_per_sec` converts sample units to operations per second (1e9 for ns/op, 1e3 for ms/op).
@(require_results)
compute_stats :: proc(
	samples: []f64,
	allocator: mem.Allocator,
	unit_per_sec: f64 = 1e9,
) -> Stats_Summary {
	n := len(samples)
	if n == 0 {
		return {}
	}

	sorted, err := make([]f64, n, allocator)
	if err != .None {
		return {}
	}
	defer delete(sorted, allocator)

	sum := 0.0
	for v, i in samples {
		fv := _finite_or_zero(v)
		sorted[i] = fv
		sum += fv
	}
	slice.sort(sorted)

	mean := sum / f64(n)
	p25 := _sorted_percentile(sorted, 0.25)
	p50 := _sorted_percentile(sorted, 0.50)
	p75 := _sorted_percentile(sorted, 0.75)
	p95 := _sorted_percentile(sorted, 0.95)
	p99 := _sorted_percentile(sorted, 0.99)
	iqr := p75 - p25

	var_sum := 0.0
	for v in sorted {
		d := v - mean
		var_sum += d * d
	}
	std_dev := 0.0
	if n > 1 {
		std_dev = math.sqrt(var_sum / f64(n - 1))
	}

	cv_pct := 0.0
	if math.abs(mean) > 1e-12 {
		cv_pct = (std_dev / math.abs(mean)) * 100.0
	}

	ops_per_sec := 0.0
	if p50 > 1e-12 && unit_per_sec > 0.0 {
		ops_per_sec = unit_per_sec / p50
	}

	return Stats_Summary{
		count       = n,
		min         = _finite_or_zero(sorted[0]),
		max         = _finite_or_zero(sorted[n - 1]),
		p50         = _finite_or_zero(p50),
		p95         = _finite_or_zero(p95),
		p99         = _finite_or_zero(p99),
		mean        = _finite_or_zero(mean),
		iqr         = _finite_or_zero(iqr),
		cv_pct      = _finite_or_zero(cv_pct),
		ops_per_sec = _finite_or_zero(ops_per_sec),
	}
}

// Ordinary Least Squares simple linear regression of `ys[i]` against `x = 0, 1, ..., n-1`.
// Safely handles short, constant, or zero-variance series with zero NaN/Inf values.
@(require_results)
ols_regression :: proc "contextless" (ys: []f64) -> OLS_Result {
	n := len(ys)
	if n == 0 {
		return {}
	}
	if n == 1 {
		y0 := _finite_or_zero(ys[0])
		return OLS_Result{
			n         = 1,
			intercept = y0,
		}
	}

	nf := f64(n)
	mean_x := 0.5 * (nf - 1.0)
	sum_y := 0.0
	for v in ys {
		sum_y += _finite_or_zero(v)
	}
	mean_y := sum_y / nf

	sxx := 0.0
	sxy := 0.0
	syy := 0.0
	for v, i in ys {
		dx := f64(i) - mean_x
		dy := _finite_or_zero(v) - mean_y
		sxx += dx * dx
		sxy += dx * dy
		syy += dy * dy
	}

	total_delta := _finite_or_zero(ys[n - 1]) - _finite_or_zero(ys[0])
	if sxx <= 1e-15 {
		return OLS_Result{
			n           = n,
			intercept   = _finite_or_zero(mean_y),
			total_delta = _finite_or_zero(total_delta),
		}
	}

	slope := sxy / sxx
	intercept := mean_y - slope * mean_x

	// Constant series (zero y-variance): slope = 0, r2 = 0, t_stat = 0.
	if syy <= 1e-15 {
		return OLS_Result{
			n           = n,
			slope       = 0.0,
			intercept   = _finite_or_zero(mean_y),
			r2          = 0.0,
			t_stat      = 0.0,
			total_delta = _finite_or_zero(total_delta),
		}
	}

	sse := 0.0
	for v, i in ys {
		pred := intercept + slope * f64(i)
		resid := _finite_or_zero(v) - pred
		sse += resid * resid
	}

	r2 := 1.0 - (sse / syy)
	r2 = clamp(r2, 0.0, 1.0)

	t_stat := 0.0
	if n > 2 {
		s2 := sse / f64(n - 2) if sse > 0.0 else 0.0
		se_slope := math.sqrt(s2 / sxx) if s2 > 0.0 else 0.0
		if se_slope > 1e-15 {
			t_stat = slope / se_slope
		} else if math.abs(slope) > 1e-15 {
			// Exact or near-exact linear fit: give large finite t-statistic preserving sign of slope.
			t_stat = 1e6 if slope > 0.0 else -1e6
		}
	}

	return OLS_Result{
		n           = n,
		slope       = _finite_or_zero(slope),
		intercept   = _finite_or_zero(intercept),
		r2          = _finite_or_zero(r2),
		t_stat      = _finite_or_zero(t_stat),
		total_delta = _finite_or_zero(total_delta),
	}
}

@(private = "file")
_Ranked_Sample :: struct {
	val:     f64,
	is_curr: bool,
}

// Tie-corrected two-sided Mann-Whitney U test comparing `curr` against `base` (lower is faster).
// Uses combined sort + average tie ranks + tie variance correction `T = sum(t^3 - t)`
// + 0.5 continuity correction + `p = erfc(|z| / sqrt(2))`.
// Requires `len(base) >= 5 && len(curr) >= 5` (otherwise verdict is `.Insufficient_Data`).
@(require_results)
mann_whitney_u :: proc(
	base: []f64,
	curr: []f64,
	threshold_pct: f64,
	allocator: mem.Allocator,
) -> MWU_Result {
	n1 := len(base)
	n2 := len(curr)

	base_stats := compute_stats(base, allocator)
	curr_stats := compute_stats(curr, allocator)
	base_p50 := base_stats.p50
	curr_p50 := curr_stats.p50

	delta_pct := 0.0
	if math.abs(base_p50) > 1e-12 {
		delta_pct = ((curr_p50 - base_p50) / math.abs(base_p50)) * 100.0
	} else if curr_p50 > 1e-12 {
		delta_pct = 100.0
	}

	if n1 < 5 || n2 < 5 {
		return MWU_Result{
			n1        = n1,
			n2        = n2,
			p_value   = 1.0,
			base_p50  = _finite_or_zero(base_p50),
			curr_p50  = _finite_or_zero(curr_p50),
			delta_pct = _finite_or_zero(delta_pct),
			verdict   = .Insufficient_Data,
		}
	}

	total_n := n1 + n2
	combined, err := make([]_Ranked_Sample, total_n, allocator)
	if err != .None {
		return MWU_Result{
			n1        = n1,
			n2        = n2,
			p_value   = 1.0,
			base_p50  = _finite_or_zero(base_p50),
			curr_p50  = _finite_or_zero(curr_p50),
			delta_pct = _finite_or_zero(delta_pct),
			verdict   = .Insufficient_Data,
		}
	}
	defer delete(combined, allocator)

	for v, i in base {
		combined[i] = _Ranked_Sample{val = _finite_or_zero(v), is_curr = false}
	}
	for v, i in curr {
		combined[n1 + i] = _Ranked_Sample{val = _finite_or_zero(v), is_curr = true}
	}

	slice.sort_by(combined, proc(a, b: _Ranked_Sample) -> bool {
		return a.val < b.val
	})

	// Assign 1-based average ranks across ties and accumulate tie correction T = sum(t^3 - t).
	r1 := 0.0
	tie_sum := 0.0
	i := 0
	for i < total_n {
		j := i + 1
		for j < total_n && combined[j].val == combined[i].val {
			j += 1
		}
		tie_len := j - i
		avg_rank := 0.5 * (f64(i + 1) + f64(j))
		for k in i ..< j {
			if !combined[k].is_curr {
				r1 += avg_rank
			}
		}
		if tie_len > 1 {
			tf := f64(tie_len)
			tie_sum += tf * tf * tf - tf
		}
		i = j
	}

	nf1 := f64(n1)
	nf2 := f64(n2)
	nf := f64(total_n)

	u1 := r1 - (nf1 * (nf1 + 1.0)) * 0.5
	u2 := nf1 * nf2 - u1
	u_stat := min(u1, u2)

	mu := 0.5 * nf1 * nf2
	denom_tie := nf * (nf - 1.0)
	var_term := (nf + 1.0) - (tie_sum / denom_tie if denom_tie > 0.0 else 0.0)
	variance := (nf1 * nf2 / 12.0) * max(0.0, var_term)

	z_score := 0.0
	p_value := 1.0
	if variance > 1e-15 {
		sigma := math.sqrt(variance)
		diff := math.abs(u_stat - mu)
		corr := max(0.0, diff - 0.5)
		z_score = corr / sigma
		if u1 < mu {
			z_score = -z_score
		}
		p_value = math.erfc(math.abs(z_score) / math.sqrt(2.0))
		p_value = clamp(p_value, 0.0, 1.0)
	}

	zero_base_regression := math.abs(base_p50) <= 1e-12 && curr_p50 > 1e-12
	thresh := max(0.0, _finite_or_zero(threshold_pct))
	verdict := MWU_Verdict.Noise
	if p_value < 0.05 {
		if zero_base_regression {
			verdict = .Slower
		} else if thresh == 0.0 {
			if delta_pct < 0.0 {
				verdict = .Faster
			} else if delta_pct > 0.0 {
				verdict = .Slower
			} else if z_score > 0.0 {
				verdict = .Faster
			} else if z_score < 0.0 {
				verdict = .Slower
			}
		} else {
			if delta_pct <= -thresh {
				verdict = .Faster
			} else if delta_pct >= thresh {
				verdict = .Slower
			}
		}
	}

	return MWU_Result{
		n1        = n1,
		n2        = n2,
		u_stat    = _finite_or_zero(u_stat),
		z_score   = _finite_or_zero(z_score),
		p_value   = _finite_or_zero(p_value),
		base_p50  = _finite_or_zero(base_p50),
		curr_p50  = _finite_or_zero(curr_p50),
		delta_pct = _finite_or_zero(delta_pct),
		verdict   = verdict,
	}
}
