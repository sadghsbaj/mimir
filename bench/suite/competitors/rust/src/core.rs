use std::fs;
use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};

use oxc_allocator::Allocator;
use oxc_parser::Parser;
use oxc_semantic::SemanticBuilder;
use oxc_span::SourceType;

use crate::metrics::{run_bench_with_state, BenchResult, RoundSummary};

const MIB: f64 = 1024.0 * 1024.0;

fn source_type_for(path: &Path, case: &str) -> SourceType {
    if let Ok(st) = SourceType::from_path(path) {
        return st;
    }
    if case.contains("tsx") {
        SourceType::tsx()
    } else if case.contains("jsx") {
        SourceType::jsx()
    } else if case.contains("_ts_") || case.ends_with("_ts") || case.contains("ts_") {
        SourceType::ts()
    } else {
        SourceType::mjs()
    }
}

pub fn run(
    case: &str,
    fixture_path: &Path,
    rounds: usize,
    extra: Option<&str>,
) -> Result<BenchResult, String> {
    if case == "batch_e2e_1000" || case.starts_with("batch_") {
        return run_batch(case, fixture_path, rounds, extra);
    }

    let src = fs::read_to_string(fixture_path)
        .map_err(|e| format!("failed to read fixture '{}': {e}", fixture_path.display()))?;
    let source_type = source_type_for(fixture_path, case);
    let bytes = src.len();

    enum Mode {
        Parse,
        E2eCompiler,
        E2eLinter,
    }

    let mode = if case.starts_with("parse_") {
        Mode::Parse
    } else if case.starts_with("e2e_compiler_") {
        Mode::E2eCompiler
    } else if case.starts_with("e2e_linter_") {
        Mode::E2eLinter
    } else {
        return Err(format!("unknown core case '{case}'"));
    };

    struct State {
        alloc: Allocator,
        last_sink: usize,
        last_diags: usize,
    }

    let mut state = State {
        alloc: Allocator::default(),
        last_sink: 0,
        last_diags: 0,
    };

    let result = run_bench_with_state(
        "oxc",
        "oxc",
        "core",
        case,
        bytes,
        rounds,
        &mut state,
        |st| {
            st.alloc.reset();
        },
        |st| match mode {
            Mode::Parse => {
                let ret = Parser::new(&st.alloc, &src, source_type).parse();
                st.last_sink = ret.program.body.len();
                st.last_diags = ret.diagnostics.len();
                st.last_sink
            }
            Mode::E2eCompiler => {
                let ret = Parser::new(&st.alloc, &src, source_type).parse();
                let sret = SemanticBuilder::new_compiler()
                    .with_class_table(true)
                    .build(&ret.program);
                let sc = sret.semantic.scoping();
                st.last_sink = ret.program.body.len() + sc.symbols_len() + sc.scopes_len();
                st.last_diags = ret.diagnostics.len() + sret.diagnostics.len();
                st.last_sink
            }
            Mode::E2eLinter => {
                let ret = Parser::new(&st.alloc, &src, source_type).parse();
                let sret = SemanticBuilder::new()
                    .with_build_nodes(true)
                    .with_cfg(true)
                    .with_class_table(true)
                    .with_check_syntax_error(true)
                    .build(&ret.program);
                let sc = sret.semantic.scoping();
                st.last_sink = ret.program.body.len() + sc.symbols_len() + sc.scopes_len();
                st.last_diags = ret.diagnostics.len() + sret.diagnostics.len();
                st.last_sink
            }
        },
        |st, is_last| {
            if is_last {
                RoundSummary {
                    sink: st.last_sink,
                    diags: st.last_diags,
                    arena_mib: st.alloc.used_bytes() as f64 / MIB,
                }
            } else {
                RoundSummary {
                    sink: 0,
                    diags: 0,
                    arena_mib: 0.0,
                }
            }
        },
    );

    Ok(result)
}

fn run_batch(
    case: &str,
    fixture_dir: &Path,
    rounds: usize,
    extra: Option<&str>,
) -> Result<BenchResult, String> {
    let workers = match extra {
        Some(w) => w
            .parse::<usize>()
            .map_err(|_| format!("invalid worker count '{w}' for {case}"))?
            .max(1),
        None => std::thread::available_parallelism()
            .map(|n| n.get())
            .unwrap_or(1),
    };

    let entries = fs::read_dir(fixture_dir)
        .map_err(|e| format!("failed to read batch dir '{}': {e}", fixture_dir.display()))?;

    let mut paths = Vec::new();
    for entry in entries {
        let entry = entry.map_err(|e| format!("dir entry error: {e}"))?;
        let path = entry.path();
        if path.is_file() && SourceType::from_path(&path).is_ok() {
            paths.push(path);
        }
    }
    paths.sort();

    if paths.is_empty() {
        return Err(format!(
            "no JS/TS fixture files found in '{}'",
            fixture_dir.display()
        ));
    }

    let mut files: Vec<(String, SourceType)> = Vec::with_capacity(paths.len());
    let mut total_bytes: usize = 0;
    for path in paths {
        let st = SourceType::from_path(&path)
            .map_err(|e| format!("invalid source type for '{}': {e}", path.display()))?;
        let src = fs::read_to_string(&path)
            .map_err(|e| format!("failed to read '{}': {e}", path.display()))?;
        total_bytes += src.len();
        files.push((src, st));
    }

    struct BatchState {
        last_sink: usize,
        last_diags: usize,
        last_arena_bytes: usize,
    }

    let mut state = BatchState {
        last_sink: 0,
        last_diags: 0,
        last_arena_bytes: 0,
    };

    let result = run_bench_with_state(
        "oxc",
        "oxc",
        "core",
        case,
        total_bytes,
        rounds,
        &mut state,
        |_| {},
        |st| {
            let next_idx = AtomicUsize::new(0);
            let total_sink = AtomicUsize::new(0);
            let total_diags = AtomicUsize::new(0);
            let total_arena = AtomicUsize::new(0);

            std::thread::scope(|scope| {
                for _ in 0..workers {
                    scope.spawn(|| {
                        let mut alloc = Allocator::default();
                        let mut local_sink: usize = 0;
                        let mut local_diags: usize = 0;
                        let mut peak_arena: usize = 0;

                        loop {
                            let idx = next_idx.fetch_add(1, Ordering::Relaxed);
                            if idx >= files.len() {
                                break;
                            }
                            alloc.reset();
                            let (ref src, source_type) = files[idx];
                            let ret = Parser::new(&alloc, src, source_type).parse();
                            let sret = SemanticBuilder::new_compiler()
                                .with_class_table(true)
                                .build(&ret.program);
                            let sc = sret.semantic.scoping();
                            local_sink += sc.symbols_len() + sc.scopes_len();
                            local_diags += ret.diagnostics.len() + sret.diagnostics.len();
                            let used = alloc.used_bytes();
                            if used > peak_arena {
                                peak_arena = used;
                            }
                        }

                        total_sink.fetch_add(local_sink, Ordering::Relaxed);
                        total_diags.fetch_add(local_diags, Ordering::Relaxed);
                        total_arena.fetch_add(peak_arena, Ordering::Relaxed);
                    });
                }
            });

            st.last_sink = total_sink.load(Ordering::Relaxed);
            st.last_diags = total_diags.load(Ordering::Relaxed);
            st.last_arena_bytes = total_arena.load(Ordering::Relaxed);
            st.last_sink
        },
        |st, is_last| {
            if is_last {
                RoundSummary {
                    sink: st.last_sink,
                    diags: st.last_diags,
                    arena_mib: st.last_arena_bytes as f64 / MIB,
                }
            } else {
                RoundSummary {
                    sink: 0,
                    diags: 0,
                    arena_mib: 0.0,
                }
            }
        },
    );

    Ok(result)
}
