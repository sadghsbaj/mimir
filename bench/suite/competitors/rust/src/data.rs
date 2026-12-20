use std::fs;
use std::mem::MaybeUninit;
use std::path::Path;

use jsonc_parser::ast::Value as JsoncValue;
use jsonc_parser::{CollectOptions, CommentCollectionStrategy, ParseOptions};
use saphyr::{LoadableYamlNode, Yaml};
use simd_json::value::borrowed::{self as simd_borrowed, Value as SimdBorrowedValue};
use simd_json::Buffers as SimdBuffers;
use unsafe_libyaml::{
    yaml_document_delete, yaml_document_get_root_node, yaml_document_t, yaml_parser_delete,
    yaml_parser_initialize, yaml_parser_load, yaml_parser_set_input_string, yaml_parser_t,
};

use crate::metrics::{run_bench_with_state, BenchResult, RoundSummary};

fn count_serde_value(val: &serde_json::Value) -> usize {
    match val {
        serde_json::Value::Array(arr) => 1 + arr.iter().map(count_serde_value).sum::<usize>(),
        serde_json::Value::Object(map) => 1 + map.values().map(count_serde_value).sum::<usize>(),
        _ => 1,
    }
}

fn count_simd_value(val: &SimdBorrowedValue<'_>) -> usize {
    match val {
        SimdBorrowedValue::Array(arr) => 1 + arr.iter().map(count_simd_value).sum::<usize>(),
        SimdBorrowedValue::Object(map) => 1 + map.values().map(count_simd_value).sum::<usize>(),
        _ => 1,
    }
}

fn count_jsonc_value(val: &JsoncValue<'_>) -> usize {
    match val {
        JsoncValue::Array(arr) => 1 + arr.elements.iter().map(count_jsonc_value).sum::<usize>(),
        JsoncValue::Object(obj) => {
            1 + obj
                .properties
                .iter()
                .map(|p| count_jsonc_value(&p.value))
                .sum::<usize>()
        }
        _ => 1,
    }
}

pub fn run_json(
    case: &str,
    fixture_path: &Path,
    rounds: usize,
    extra: Option<&str>,
) -> Result<BenchResult, String> {
    let src = fs::read_to_string(fixture_path)
        .map_err(|e| format!("failed to read fixture '{}': {e}", fixture_path.display()))?;
    let bytes = src.len();

    let competitor = match extra {
        Some("serde_json") => "serde_json",
        Some("simd_json") | Some("simd-json") => "simd_json",
        Some("jsonc_parser") | Some("jsonc-parser") => "jsonc_parser",
        Some(other) => return Err(format!("unknown json competitor '{other}'")),
        None if case.contains("jsonc") => "jsonc_parser",
        None => "serde_json",
    };

    match competitor {
        "serde_json" => {
            let (verified_sink, verified_diags) =
                match serde_json::from_str::<serde_json::Value>(&src) {
                    Ok(v) => (count_serde_value(&v), 0usize),
                    Err(_) => (0usize, 1usize),
                };

            let mut unit = ();
            let result = run_bench_with_state(
                "serde_json",
                "serde_json",
                "json",
                case,
                bytes,
                rounds,
                &mut unit,
                |_| {},
                |_| match serde_json::from_str::<serde_json::Value>(&src) {
                    Ok(v) => match v {
                        serde_json::Value::Object(m) => m.len(),
                        serde_json::Value::Array(a) => a.len(),
                        _ => 1,
                    },
                    Err(_) => 0,
                },
                |_, is_last| RoundSummary {
                    sink: if is_last { verified_sink } else { 0 },
                    diags: if is_last { verified_diags } else { 0 },
                    arena_mib: 0.0,
                },
            );
            Ok(result)
        }
        "simd_json" => {
            let mut verify_buf = src.as_bytes().to_vec();
            let (verified_sink, verified_diags) = match simd_borrowed::to_value(&mut verify_buf) {
                Ok(v) => (count_simd_value(&v), 0usize),
                Err(_) => (0usize, 1usize),
            };
            drop(verify_buf);

            struct State {
                buf: Vec<u8>,
                buffers: SimdBuffers,
            }
            let mut state = State {
                buf: Vec::with_capacity(bytes),
                buffers: SimdBuffers::new(bytes),
            };

            let result = run_bench_with_state(
                "simd_json",
                "simd_json",
                "json",
                case,
                bytes,
                rounds,
                &mut state,
                |st| {
                    st.buf.clear();
                    st.buf.extend_from_slice(src.as_bytes());
                },
                |st| match simd_borrowed::to_value_with_buffers(&mut st.buf, &mut st.buffers) {
                    Ok(v) => match v {
                        SimdBorrowedValue::Object(m) => m.len(),
                        SimdBorrowedValue::Array(a) => a.len(),
                        _ => 1,
                    },
                    Err(_) => 0,
                },
                |_, is_last| RoundSummary {
                    sink: if is_last { verified_sink } else { 0 },
                    diags: if is_last { verified_diags } else { 0 },
                    arena_mib: 0.0,
                },
            );
            Ok(result)
        }
        "jsonc_parser" => {
            let collect_opts = CollectOptions {
                comments: CommentCollectionStrategy::Separate,
                tokens: false,
            };
            let parse_opts = ParseOptions::default();

            let (verified_sink, verified_diags) =
                match jsonc_parser::parse_to_ast(&src, &collect_opts, &parse_opts) {
                    Ok(res) => {
                        let value_nodes = res.value.as_ref().map_or(0, count_jsonc_value);
                        let comment_count = res
                            .comments
                            .as_ref()
                            .map_or(0, |cm| cm.values().map(|v| v.len()).sum::<usize>());
                        (value_nodes + comment_count, 0usize)
                    }
                    Err(_) => (0usize, 1usize),
                };

            let mut unit = ();
            let result = run_bench_with_state(
                "jsonc_parser",
                "jsonc_parser",
                "json",
                case,
                bytes,
                rounds,
                &mut unit,
                |_| {},
                |_| match jsonc_parser::parse_to_ast(&src, &collect_opts, &parse_opts) {
                    Ok(res) => usize::from(res.value.is_some()),
                    Err(_) => 0,
                },
                |_, is_last| RoundSummary {
                    sink: if is_last { verified_sink } else { 0 },
                    diags: if is_last { verified_diags } else { 0 },
                    arena_mib: 0.0,
                },
            );
            Ok(result)
        }
        _ => unreachable!(),
    }
}

/// Loads all YAML documents in `src` via `unsafe-libyaml` (C libyaml 0.2.5 transpiled to Rust),
/// freeing every document and the parser cleanly on each invocation.
fn load_libyaml_documents(src: &[u8]) -> (usize, usize) {
    unsafe {
        let mut parser = MaybeUninit::<yaml_parser_t>::zeroed();
        let parser_ptr = parser.as_mut_ptr();
        if yaml_parser_initialize(parser_ptr).fail {
            return (0, 1);
        }
        yaml_parser_set_input_string(parser_ptr, src.as_ptr(), src.len() as _);

        let mut doc_count = 0usize;
        let mut diags = 0usize;
        let mut doc = MaybeUninit::<yaml_document_t>::zeroed();
        let doc_ptr = doc.as_mut_ptr();

        loop {
            if yaml_parser_load(parser_ptr, doc_ptr).fail {
                diags += 1;
                break;
            }
            let root = yaml_document_get_root_node(doc_ptr);
            let done = root.is_null();
            yaml_document_delete(doc_ptr);
            if done {
                break;
            }
            doc_count += 1;
        }

        yaml_parser_delete(parser_ptr);
        (doc_count, diags)
    }
}

pub fn run_yaml(
    case: &str,
    fixture_path: &Path,
    rounds: usize,
    extra: Option<&str>,
) -> Result<BenchResult, String> {
    let src = fs::read_to_string(fixture_path)
        .map_err(|e| format!("failed to read fixture '{}': {e}", fixture_path.display()))?;
    let bytes = src.len();

    let competitor = match extra {
        None | Some("saphyr") => "saphyr",
        Some("libyaml") | Some("unsafe_libyaml") | Some("unsafe-libyaml") => "libyaml",
        Some(other) => return Err(format!("unknown yaml competitor '{other}'")),
    };

    match competitor {
        "saphyr" => {
            struct State {
                sink: usize,
                diags: usize,
            }
            let mut state = State { sink: 0, diags: 0 };
            let result = run_bench_with_state(
                "saphyr",
                "saphyr",
                "yaml",
                case,
                bytes,
                rounds,
                &mut state,
                |_| {},
                |st| match Yaml::load_from_str(&src) {
                    Ok(docs) => {
                        st.sink = docs.len();
                        st.diags = 0;
                        st.sink
                    }
                    Err(_) => {
                        st.sink = 0;
                        st.diags = 1;
                        0
                    }
                },
                |st, is_last| RoundSummary {
                    sink: if is_last { st.sink } else { 0 },
                    diags: if is_last { st.diags } else { 0 },
                    arena_mib: 0.0,
                },
            );
            Ok(result)
        }
        "libyaml" => {
            struct State {
                sink: usize,
                diags: usize,
            }
            let mut state = State { sink: 0, diags: 0 };
            let src_bytes = src.as_bytes();
            let result = run_bench_with_state(
                "libyaml",
                "libyaml",
                "yaml",
                case,
                bytes,
                rounds,
                &mut state,
                |_| {},
                |st| {
                    let (docs, diags) = load_libyaml_documents(src_bytes);
                    st.sink = docs;
                    st.diags = diags;
                    docs
                },
                |st, is_last| RoundSummary {
                    sink: if is_last { st.sink } else { 0 },
                    diags: if is_last { st.diags } else { 0 },
                    arena_mib: 0.0,
                },
            );
            Ok(result)
        }
        _ => unreachable!(),
    }
}

pub fn run_toml(
    case: &str,
    fixture_path: &Path,
    rounds: usize,
    extra: Option<&str>,
) -> Result<BenchResult, String> {
    if let Some(comp) = extra {
        if comp != "toml" {
            return Err(format!("unknown toml competitor '{comp}'"));
        }
    }

    let src = fs::read_to_string(fixture_path)
        .map_err(|e| format!("failed to read fixture '{}': {e}", fixture_path.display()))?;
    let bytes = src.len();

    struct State {
        sink: usize,
        diags: usize,
    }
    let mut state = State { sink: 0, diags: 0 };

    let result = run_bench_with_state(
        "toml",
        "toml",
        "toml",
        case,
        bytes,
        rounds,
        &mut state,
        |_| {},
        |st| match src.parse::<toml::Table>() {
            Ok(table) => {
                st.sink = table.len();
                st.diags = 0;
                st.sink
            }
            Err(_) => {
                st.sink = 0;
                st.diags = 1;
                0
            }
        },
        |st, is_last| RoundSummary {
            sink: if is_last { st.sink } else { 0 },
            diags: if is_last { st.diags } else { 0 },
            arena_mib: 0.0,
        },
    );

    Ok(result)
}
