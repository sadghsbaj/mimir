use std::hint::black_box;
use std::time::Instant;

pub struct RoundSummary {
    pub sink: usize,
    pub diags: usize,
    pub arena_mib: f64,
}

pub struct BenchResult {
    pub tool: String,
    pub competitor: String,
    pub suite: String,
    pub case: String,
    pub bytes: usize,
    pub rounds: usize,
    pub median_ms: f64,
    pub min_ms: f64,
    pub max_ms: f64,
    pub mb_s: f64,
    pub peak_rss_mib: f64,
    pub arena_mib: f64,
    pub diags: usize,
    pub sink: usize,
}

#[inline]
pub fn warmup_rounds(rounds: usize) -> usize {
    if rounds >= 10 {
        3
    } else {
        1
    }
}

/// Runs warmup + timed rounds with shared mutable `state`, keeping setup (`prepare`)
/// and metric extraction (`after_round`) outside the timed `timed_work` region.
pub fn run_bench_with_state<S, P, W, A>(
    tool: &str,
    competitor: &str,
    suite: &str,
    case: &str,
    bytes: usize,
    rounds: usize,
    state: &mut S,
    mut prepare: P,
    mut timed_work: W,
    mut after_round: A,
) -> BenchResult
where
    P: FnMut(&mut S),
    W: FnMut(&mut S) -> usize,
    A: FnMut(&mut S, bool) -> RoundSummary,
{
    let rounds = rounds.max(1);
    let warmup = warmup_rounds(rounds);

    for i in 0..warmup {
        prepare(state);
        let obs = timed_work(state);
        black_box(obs);
        let _ = after_round(state, i + 1 == warmup);
    }

    let mut durations_ns = Vec::with_capacity(rounds);
    let mut final_summary = RoundSummary {
        sink: 0,
        diags: 0,
        arena_mib: 0.0,
    };

    for i in 0..rounds {
        prepare(state);
        let t0 = Instant::now();
        let obs = timed_work(state);
        black_box(obs);
        let dt = t0.elapsed();
        durations_ns.push(dt.as_nanos() as f64);
        let is_last = i + 1 == rounds;
        let summary = after_round(state, is_last);
        if is_last {
            final_summary = summary;
        }
    }

    durations_ns.sort_by(|a, b| a.total_cmp(b));
    let n = durations_ns.len();
    let min_ms = durations_ns[0] / 1e6;
    let max_ms = durations_ns[n - 1] / 1e6;
    let median_ns = if n % 2 == 1 {
        durations_ns[n / 2]
    } else {
        0.5 * (durations_ns[n / 2 - 1] + durations_ns[n / 2])
    };
    let median_ms = median_ns / 1e6;
    let mb_s = if median_ms > 0.0 {
        (bytes as f64 / 1e6) / (median_ms / 1000.0)
    } else {
        0.0
    };
    let peak_rss_mib = read_peak_rss_mib();

    BenchResult {
        tool: tool.to_owned(),
        competitor: competitor.to_owned(),
        suite: suite.to_owned(),
        case: case.to_owned(),
        bytes,
        rounds,
        median_ms,
        min_ms,
        max_ms,
        mb_s,
        peak_rss_mib,
        arena_mib: final_summary.arena_mib,
        diags: final_summary.diags,
        sink: final_summary.sink,
    }
}

/// Reads process Peak RSS (`VmHWM:` in KiB) from `/proc/self/status` on Linux and converts to MiB.
#[cfg(target_os = "linux")]
pub fn read_peak_rss_mib() -> f64 {
    let Ok(status) = std::fs::read_to_string("/proc/self/status") else {
        return 0.0;
    };
    for line in status.lines() {
        if let Some(rest) = line.strip_prefix("VmHWM:") {
            if let Some(kib_str) = rest.split_whitespace().next() {
                if let Ok(kib) = kib_str.parse::<f64>() {
                    return kib / 1024.0;
                }
            }
        }
    }
    0.0
}

#[cfg(not(target_os = "linux"))]
pub fn read_peak_rss_mib() -> f64 {
    0.0
}

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                use std::fmt::Write;
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
    out
}

impl BenchResult {
    pub fn to_json_line(&self) -> String {
        format!(
            "{{\"tool\":\"{}\",\"competitor\":\"{}\",\"suite\":\"{}\",\"case\":\"{}\",\"bytes\":{},\"rounds\":{},\"median_ms\":{:.3},\"min_ms\":{:.3},\"max_ms\":{:.3},\"mb_s\":{:.2},\"peak_rss_mib\":{:.2},\"arena_mib\":{:.2},\"diags\":{},\"sink\":{}}}",
            json_escape(&self.tool),
            json_escape(&self.competitor),
            json_escape(&self.suite),
            json_escape(&self.case),
            self.bytes,
            self.rounds,
            self.median_ms,
            self.min_ms,
            self.max_ms,
            self.mb_s,
            self.peak_rss_mib,
            self.arena_mib,
            self.diags,
            self.sink,
        )
    }
}
