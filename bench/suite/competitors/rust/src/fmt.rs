use std::borrow::Cow;
use std::fs;
use std::path::Path;

use biome_css_formatter::context::CssFormatOptions;
use biome_css_parser::CssParserOptions;
use biome_formatter::{IndentStyle, IndentWidth, LineWidth, QuoteStyle};
use biome_html_formatter::context::{
    HtmlFormatOptions, WhitespaceSensitivity as BiomeHtmlWhitespaceSensitivity,
};
use biome_html_parser::HtmlParserOptions;
use biome_js_formatter::context::{JsFormatOptions, Semicolons, TrailingCommas};
use biome_js_parser::JsParserOptions;
use biome_json_formatter::context::JsonFormatOptions;
use biome_json_parser::JsonParserOptions;
use biome_languages::{CssFileSource, HtmlFileSource, JsFileSource};
use dprint_plugin_markdown::configuration::{
    ConfigurationBuilder as DprintMdConfigBuilder, TextWrap as DprintMdTextWrap,
};
use dprint_plugin_markdown::ArenaPool as DprintMdArenaPool;
use lightningcss::printer::PrinterOptions;
use lightningcss::stylesheet::{ParserOptions, StyleSheet};
use markup_fmt::config::{
    FormatOptions as MarkupFormatOptions, LanguageOptions as MarkupLanguageOptions,
    LayoutOptions as MarkupLayoutOptions, Quotes as MarkupQuotes,
    WhitespaceSensitivity as MarkupWhitespaceSensitivity,
};
use markup_fmt::Language as MarkupLanguage;
use oxc_formatter::{
    format_program as oxfmt_format_program, parse_for_format as oxfmt_parse_for_format,
    JsFormatOptions as OxfmtJsFormatOptions, QuoteStyle as OxfmtQuoteStyle,
    Semicolons as OxfmtSemicolons, TrailingCommas as OxfmtTrailingCommas,
};
use oxc_formatter_core::{
    IndentStyle as OxfmtIndentStyle, IndentWidth as OxfmtIndentWidth, LineWidth as OxfmtLineWidth,
};
use oxfmt_allocator::Allocator as OxfmtAllocator;
use oxfmt_parser::Source as OxfmtSource;
use oxfmt_span::SourceType as OxfmtSourceType;

use crate::metrics::{run_bench_with_state, BenchResult, RoundSummary};

const MIB: f64 = 1024.0 * 1024.0;

#[inline]
fn output_observable(out: &str) -> usize {
    let bytes = out.as_bytes();
    if bytes.is_empty() {
        return 0;
    }
    bytes.len() ^ (bytes[0] as usize) ^ ((bytes[bytes.len() - 1] as usize) << 8)
}

enum BiomeDialect {
    Js(JsFileSource),
    Css,
    Json,
    Html,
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

fn biome_dialect_for(path: &Path, case: &str) -> BiomeDialect {
    if let Some(ext) = path.extension().and_then(|e| e.to_str()) {
        match ext {
            "css" => return BiomeDialect::Css,
            "json" | "jsonc" => return BiomeDialect::Json,
            "html" | "htm" => return BiomeDialect::Html,
            _ => {}
        }
    }
    if case.starts_with("fmt_css") {
        BiomeDialect::Css
    } else if case.starts_with("fmt_json") {
        BiomeDialect::Json
    } else if case.starts_with("fmt_html") {
        BiomeDialect::Html
    } else {
        BiomeDialect::Js(biome_source_type_for(path, case))
    }
}

fn oxfmt_source_type_for(path: &Path, case: &str) -> OxfmtSourceType {
    if let Ok(st) = OxfmtSourceType::from_path(path) {
        return st;
    }
    if case.contains("_tsx") {
        OxfmtSourceType::tsx()
    } else if case.contains("_jsx") {
        OxfmtSourceType::jsx()
    } else if case.contains("_ts") {
        OxfmtSourceType::ts()
    } else {
        OxfmtSourceType::mjs()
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
        Some("oxfmt") => "oxfmt",
        Some("lightningcss") => "lightningcss",
        Some("serde_json") => "serde_json",
        Some("markup_fmt") => "markup_fmt",
        Some("dprint-md") => "dprint-md",
        Some("toml") => "toml",
        Some(other) => return Err(format!("unknown fmt competitor '{other}'")),
        None if case.starts_with("fmt_css") => "biome",
        None if case.starts_with("fmt_json") => "biome",
        None if case.starts_with("fmt_html") => "biome",
        None if case.starts_with("fmt_md") => "dprint-md",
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
            let line_width = LineWidth::try_from(100).unwrap();
            let indent_width = IndentWidth::try_from(2).unwrap();
            let mut state = State { sink: 0, diags: 0 };

            let result = match biome_dialect_for(fixture_path, case) {
                BiomeDialect::Js(source_type) => {
                    let options = JsFormatOptions::new(source_type)
                        .with_line_width(line_width)
                        .with_indent_style(IndentStyle::Space)
                        .with_indent_width(indent_width)
                        .with_quote_style(QuoteStyle::Double)
                        .with_semicolons(Semicolons::Always)
                        .with_trailing_commas(TrailingCommas::All);

                    run_bench_with_state(
                        "biome",
                        "biome",
                        "fmt",
                        case,
                        bytes,
                        rounds,
                        &mut state,
                        |_| {},
                        |st| {
                            let parsed = biome_js_parser::parse(
                                &src,
                                source_type,
                                JsParserOptions::default(),
                            );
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
                    )
                }
                BiomeDialect::Css => {
                    let source_type = CssFileSource::css();
                    let options = CssFormatOptions::new(source_type)
                        .with_line_width(line_width)
                        .with_indent_style(IndentStyle::Space)
                        .with_indent_width(indent_width)
                        .with_quote_style(QuoteStyle::Double);

                    run_bench_with_state(
                        "biome",
                        "biome",
                        "fmt",
                        case,
                        bytes,
                        rounds,
                        &mut state,
                        |_| {},
                        |st| {
                            let parsed = biome_css_parser::parse_css(
                                &src,
                                source_type,
                                CssParserOptions::default(),
                            );
                            let parse_errs = parsed.diagnostics().len();
                            match biome_css_formatter::format_node(
                                options.clone(),
                                &parsed.syntax(),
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
                    )
                }
                BiomeDialect::Json => {
                    let options = JsonFormatOptions::new()
                        .with_line_width(line_width)
                        .with_indent_style(IndentStyle::Space)
                        .with_indent_width(indent_width);

                    run_bench_with_state(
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
                                biome_json_parser::parse_json(&src, JsonParserOptions::default());
                            let parse_errs = parsed.diagnostics().len();
                            match biome_json_formatter::format_node(
                                options.clone(),
                                &parsed.syntax(),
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
                    )
                }
                BiomeDialect::Html => {
                    let options = HtmlFormatOptions::new(HtmlFileSource::html())
                        .with_line_width(line_width)
                        .with_indent_style(IndentStyle::Space)
                        .with_indent_width(indent_width)
                        .with_whitespace_sensitivity(BiomeHtmlWhitespaceSensitivity::Css);

                    run_bench_with_state(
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
                                biome_html_parser::parse_html(&src, HtmlParserOptions::default());
                            let parse_errs = parsed.diagnostics().len();
                            match biome_html_formatter::format_node(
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
                    )
                }
            };
            Ok(result)
        }
        "oxfmt" => {
            let source_type = oxfmt_source_type_for(fixture_path, case);
            let options = OxfmtJsFormatOptions {
                line_width: OxfmtLineWidth::try_from(100).unwrap(),
                indent_style: OxfmtIndentStyle::Space,
                indent_width: OxfmtIndentWidth::try_from(2).unwrap(),
                quote_style: OxfmtQuoteStyle::Double,
                jsx_quote_style: OxfmtQuoteStyle::Double,
                semicolons: OxfmtSemicolons::Always,
                trailing_commas: OxfmtTrailingCommas::All,
                ..OxfmtJsFormatOptions::default()
            };

            struct OxfmtState {
                alloc: OxfmtAllocator,
                sink: usize,
                diags: usize,
            }

            let mut state = OxfmtState {
                alloc: OxfmtAllocator::default(),
                sink: 0,
                diags: 0,
            };
            let result = run_bench_with_state(
                "oxfmt",
                "oxfmt",
                "fmt",
                case,
                bytes,
                rounds,
                &mut state,
                |st| {
                    st.alloc.reset();
                },
                |st| {
                    let source = OxfmtSource::from_str(&src, source_type, &st.alloc);
                    let ret = oxfmt_parse_for_format(source);
                    let parse_errs = ret.diagnostics.len();
                    if parse_errs > 0 {
                        st.sink = 0;
                        st.diags = parse_errs;
                        return 0;
                    }
                    let formatted = oxfmt_format_program(&st.alloc, &ret.program, options.clone());
                    match formatted.print() {
                        Ok(printed) => {
                            let code = printed.as_code();
                            st.sink = code.len();
                            st.diags = usize::from(code.is_empty());
                            output_observable(code)
                        }
                        Err(_) => {
                            st.sink = 0;
                            st.diags = 1;
                            0
                        }
                    }
                },
                |st, is_last| RoundSummary {
                    sink: if is_last { st.sink } else { 0 },
                    diags: if is_last { st.diags } else { 0 },
                    arena_mib: if is_last {
                        st.alloc.used_bytes() as f64 / MIB
                    } else {
                        0.0
                    },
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
        "markup_fmt" => {
            let options = MarkupFormatOptions {
                layout: MarkupLayoutOptions {
                    print_width: 100,
                    use_tabs: false,
                    indent_width: 2,
                    ..MarkupLayoutOptions::default()
                },
                language: MarkupLanguageOptions {
                    quotes: MarkupQuotes::Double,
                    whitespace_sensitivity: MarkupWhitespaceSensitivity::Css,
                    ..MarkupLanguageOptions::default()
                },
            };

            let mut state = State { sink: 0, diags: 0 };
            let result = run_bench_with_state(
                "markup_fmt",
                "markup_fmt",
                "fmt",
                case,
                bytes,
                rounds,
                &mut state,
                |_| {},
                |st| match markup_fmt::format_text(&src, MarkupLanguage::Html, &options, |raw, _| {
                    Ok(Cow::Borrowed(raw))
                }) {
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
                |st, is_last| RoundSummary {
                    sink: if is_last { st.sink } else { 0 },
                    diags: if is_last { st.diags } else { 0 },
                    arena_mib: 0.0,
                },
            );
            Ok(result)
        }
        "dprint-md" => {
            let config = DprintMdConfigBuilder::new()
                .line_width(100)
                .text_wrap(DprintMdTextWrap::Maintain)
                .build();

            struct DprintMdState {
                arena_pool: DprintMdArenaPool,
                sink: usize,
                diags: usize,
            }

            let mut state = DprintMdState {
                arena_pool: DprintMdArenaPool::new(),
                sink: 0,
                diags: 0,
            };
            let result = run_bench_with_state(
                "dprint-md",
                "dprint-md",
                "fmt",
                case,
                bytes,
                rounds,
                &mut state,
                |_| {},
                |st| match dprint_plugin_markdown::format_text(
                    &src,
                    &config,
                    &st.arena_pool,
                    |_, _, _| Ok(None),
                ) {
                    Ok(Some(out)) => {
                        st.sink = out.len();
                        st.diags = usize::from(out.is_empty());
                        output_observable(&out)
                    }
                    Ok(None) => {
                        // Ok(None) signals formatted output is byte-identical to input.
                        st.sink = src.len();
                        st.diags = usize::from(src.is_empty());
                        output_observable(&src)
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
