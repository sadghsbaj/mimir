use std::fs;
use std::path::Path;

use biome_formatter::{IndentStyle, IndentWidth, LineWidth, QuoteStyle};
use biome_js_formatter::context::{JsFormatOptions, Semicolons, TrailingCommas};
use biome_js_parser::JsParserOptions;
use biome_languages::JsFileSource;
use lightningcss::printer::PrinterOptions;
use lightningcss::stylesheet::{ParserOptions, StyleSheet};

use crate::metrics::{run_bench_with_state, BenchResult, RoundSummary};

#[inline]
fn output_observable(out: &str) -> usize {
    let bytes = out.as_bytes();
    if bytes.is_empty() {
        return 0;
    }
    bytes.len() ^ (bytes[0] as usize) ^ ((bytes[bytes.len() - 1] as usize) << 8)
}

fn biome_source_type_for(path: &Path, case: &str) -> JsFileSource {
    if let Some(ext) = path.extension().and_then(|e| e.to_str()) {
        match ext {
            "tsx" => return JsFileSource::tsx(),
            "jsx" => return JsFileSource::jsx(),
            "ts" | "mts" | "cts" => return JsFileSource::ts(),
            "js" | "mjs" | "cjs" => return JsFileSource::js_module(),
            _ => {}
        }
    }
    if case.contains("_tsx") {
        JsFileSource::tsx()
    } else if case.contains("_jsx") {
        JsFileSource::jsx()
    } else if case.contains("_ts") {
        JsFileSource::ts()
    } else {
        JsFileSource::js_module()
    }
}

pub fn run_fmt(
    case: &str,
    fixture_path: &Path,
    rounds: usize,
    extra: Option<&str>,
) -> Result<BenchResult, String> {
    let src = fs::read_to_string(fixture_path)
        .map_err(|e| format!("failed to read fixture '{}': {e}", fixture_path.display()))?;
    let bytes = src.len();

    let competitor = match extra {
        Some("biome") => "biome",
        Some("lightningcss") => "lightningcss",
        Some("serde_json") => "serde_json",
        Some("toml") => "toml",
        Some(other) => return Err(format!("unknown fmt competitor '{other}'")),
        None if case.starts_with("fmt_css") => "lightningcss",
        None if case.starts_with("fmt_json") => "serde_json",
        None if case.starts_with("fmt_toml") => "toml",
        None if case.starts_with("fmt_js")
            || case.starts_with("fmt_ts")
            || case.starts_with("fmt_tsx")
            || case.starts_with("fmt_jsx") =>
        {
            "biome"
        }
        None => return Err(format!("unknown fmt case '{case}'")),
    };

    struct State {
        sink: usize,
        diags: usize,
    }

    match competitor {
        "biome" => {
            let source_type = biome_source_type_for(fixture_path, case);
            let options = JsFormatOptions::new(source_type)
                .with_line_width(LineWidth::try_from(100).unwrap())
                .with_indent_style(IndentStyle::Space)
                .with_indent_width(IndentWidth::try_from(2).unwrap())
                .with_quote_style(QuoteStyle::Double)
                .with_semicolons(Semicolons::Always)
                .with_trailing_commas(TrailingCommas::All);

            let mut state = State { sink: 0, diags: 0 };
            let result = run_bench_with_state(
                "biome",
                "biome",
                "fmt",
                case,
                bytes,
                rounds,
                &mut state,
                |_| {},
                |st| {
                    let parsed =
                        biome_js_parser::parse(&src, source_type, JsParserOptions::default());
                    let parse_errs = parsed.diagnostics().len();
                    match biome_js_formatter::format_node(
                        options.clone(),
                        &parsed.syntax(),
                        Vec::new(),
                    ) {
                        Ok(formatted) => match formatted.print() {
                            Ok(printed) => {
                                let code = printed.as_code();
                                st.sink = code.len();
                                st.diags = parse_errs + usize::from(code.is_empty());
                                output_observable(code)
                            }
                            Err(_) => {
                                st.sink = 0;
                                st.diags = parse_errs + 1;
                                0
                            }
                        },
                        Err(_) => {
                            st.sink = 0;
                            st.diags = parse_errs + 1;
                            0
                        }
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
        "lightningcss" => {
            let mut state = State { sink: 0, diags: 0 };
            let result = run_bench_with_state(
                "lightningcss",
                "lightningcss",
                "fmt",
                case,
                bytes,
                rounds,
                &mut state,
                |_| {},
                |st| match StyleSheet::parse(&src, ParserOptions::default()) {
                    Ok(sheet) => {
                        let print_opts = PrinterOptions {
                            minify: false,
                            ..PrinterOptions::default()
                        };
                        match sheet.to_css(print_opts) {
                            Ok(printed) => {
                                st.sink = printed.code.len();
                                st.diags = usize::from(printed.code.is_empty());
                                output_observable(&printed.code)
                            }
                            Err(_) => {
                                st.sink = 0;
                                st.diags = 1;
                                0
                            }
                        }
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
        "serde_json" => {
            let mut state = State { sink: 0, diags: 0 };
            let result = run_bench_with_state(
                "serde_json",
                "serde_json",
                "fmt",
                case,
                bytes,
                rounds,
                &mut state,
                |_| {},
                |st| match serde_json::from_str::<serde_json::Value>(&src) {
                    Ok(val) => match serde_json::to_string_pretty(&val) {
                        Ok(out) => {
                            st.sink = out.len();
                            st.diags = usize::from(out.is_empty());
                            output_observable(&out)
                        }
                        Err(_) => {
                            st.sink = 0;
                            st.diags = 1;
                            0
                        }
                    },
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
        "toml" => {
            let mut state = State { sink: 0, diags: 0 };
            let result = run_bench_with_state(
                "toml",
                "toml",
                "fmt",
                case,
                bytes,
                rounds,
                &mut state,
                |_| {},
                |st| match toml::from_str::<toml::Value>(&src) {
                    Ok(val) => match toml::to_string_pretty(&val) {
                        Ok(out) => {
                            st.sink = out.len();
                            st.diags = usize::from(out.is_empty());
                            output_observable(&out)
                        }
                        Err(_) => {
                            st.sink = 0;
                            st.diags = 1;
                            0
                        }
                    },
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
        _ => unreachable!(),
    }
}
