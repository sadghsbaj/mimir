use std::env;
use std::fs;
use std::hint::black_box;
use std::process;
use std::time::Instant;

use oxc_allocator::Allocator;
use oxc_parser::{ParseOptions, Parser};
use oxc_span::SourceType;

fn read_vm_hwm_mib() -> f64 {
    #[cfg(target_os = "linux")]
    {
        if let Ok(status) = fs::read_to_string("/proc/self/status") {
            for line in status.lines() {
                if let Some(rest) = line.strip_prefix("VmHWM:") {
                    if let Some(tok) = rest.split_whitespace().next() {
                        if let Ok(kib) = tok.parse::<f64>() {
                            return kib / 1024.0;
                        }
                    }
                }
            }
        }
    }
    0.0
}

fn json_escape(input: &str) -> String {
    let mut out = String::with_capacity(input.len() + 2);
    out.push('"');
    for ch in input.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                out.push_str(&format!("\\u{:04x}", c as u32));
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn parse_once(source: &str) -> (usize, usize) {
    let allocator = Allocator::default();
    let ret = Parser::new(&allocator, black_box(source), SourceType::astro())
        .with_options(ParseOptions::default())
        .parse_astro();
    let fm_stmts = ret
        .root
        .frontmatter
        .as_deref()
        .map_or(0, |fm| fm.program.body.len());
    let nodes = ret.root.body.len() + fm_stmts;
    let diags = if ret.errors.is_empty() {
        0
    } else {
        astro_codegen::Diagnostic::from_oxc_list(source, &ret.errors).len()
    };
    black_box((nodes, diags))
}

fn main() {
    let args: Vec<String> = env::args().collect();
    if args.len() != 4 {
        eprintln!("Usage: astro-rs-driver <case> <fixture_path> <rounds>");
        process::exit(2);
    }

    let case_name = &args[1];
    let fixture_path = &args[2];
    let rounds: usize = match args[3].parse() {
        Ok(n) if n >= 1 => n,
        _ => {
            eprintln!("Invalid rounds: {}", args[3]);
            process::exit(2);
        }
    };

    let source = match fs::read_to_string(fixture_path) {
        Ok(s) => s,
        Err(err) => {
            eprintln!("Failed to read fixture '{}': {}", fixture_path, err);
            process::exit(1);
        }
    };
    let bytes = source.len();

    let warmup = if rounds >= 10 { 3 } else { 1 };
    let mut sink: usize = 0;
    let mut diags: usize = 0;
    for _ in 0..warmup {
        let (n, d) = parse_once(&source);
        sink = n;
        diags = d;
    }

    let mut durations_ms = Vec::with_capacity(rounds);
    for _ in 0..rounds {
        let t0 = Instant::now();
        let (n, d) = parse_once(&source);
        let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
        durations_ms.push(elapsed_ms);
        sink = n;
        diags = d;
    }

    durations_ms.sort_by(|a, b| a.total_cmp(b));
    let min_ms = durations_ms[0];
    let max_ms = durations_ms[durations_ms.len() - 1];
    let mid = durations_ms.len() / 2;
    let median_ms = if durations_ms.len() % 2 == 1 {
        durations_ms[mid]
    } else {
        (durations_ms[mid - 1] + durations_ms[mid]) / 2.0
    };
    let mb_s = if median_ms > 0.0 {
        (bytes as f64 / 1e6) / (median_ms / 1000.0)
    } else {
        0.0
    };
    let peak_rss_mib = read_vm_hwm_mib();

    println!(
        "{{\"tool\":\"astro-rs\",\"competitor\":\"astro-rs\",\"suite\":\"astro\",\"case\":{},\"bytes\":{},\"rounds\":{},\"median_ms\":{:.4},\"min_ms\":{:.4},\"max_ms\":{:.4},\"mb_s\":{:.4},\"peak_rss_mib\":{:.2},\"arena_mib\":null,\"diags\":{},\"sink\":{}}}",
        json_escape(case_name),
        bytes,
        rounds,
        median_ms,
        min_ms,
        max_ms,
        mb_s,
        peak_rss_mib,
        diags,
        sink,
    );
}
