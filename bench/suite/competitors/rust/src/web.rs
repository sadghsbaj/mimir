use std::fs;
use std::path::Path;

use cssparser::{ParseError, Parser as CssParser, ParserInput, Token};
use html5ever::tendril::{StrTendril, TendrilSink};
use html5ever::{parse_document, ParseOpts};
use lightningcss::stylesheet::{ParserOptions, StyleSheet};
use markup5ever_rcdom::{Handle, RcDom};
use pulldown_cmark::{html as md_html, Options as MdOptions, Parser as MdParser};

use crate::metrics::{run_bench_with_state, BenchResult, RoundSummary};

fn count_css_tokens<'i>(parser: &mut CssParser<'i, '_>) -> usize {
    let mut count = 0usize;
    while let Ok(tok) = parser.next_including_whitespace_and_comments() {
        count += 1;
        if matches!(
            tok,
            Token::CurlyBracketBlock
                | Token::ParenthesisBlock
                | Token::SquareBracketBlock
                | Token::Function(_)
        ) {
            let nested: Result<usize, ParseError<'i, ()>> =
                parser.parse_nested_block(|inner| Ok(count_css_tokens(inner)));
            if let Ok(inner_count) = nested {
                count += inner_count + 1;
            }
        }
    }
    count
}

pub fn run_css(
    case: &str,
    fixture_path: &Path,
    rounds: usize,
    extra: Option<&str>,
) -> Result<BenchResult, String> {
    let src = fs::read_to_string(fixture_path)
        .map_err(|e| format!("failed to read fixture '{}': {e}", fixture_path.display()))?;
    let bytes = src.len();

    let competitor = match extra {
        Some("cssparser") => "cssparser",
        Some("lightningcss") => "lightningcss",
        Some(other) => return Err(format!("unknown css competitor '{other}'")),
        None if case.starts_with("lex_") => "cssparser",
        None if case.starts_with("parse_") => "lightningcss",
        None => return Err(format!("unknown css case '{case}'")),
    };

    match competitor {
        "cssparser" => {
            let mut last_sink = 0usize;
            let result = run_bench_with_state(
                "cssparser",
                "cssparser",
                "css",
                case,
                bytes,
                rounds,
                &mut last_sink,
                |_| {},
                |sink| {
                    let mut input = ParserInput::new(&src);
                    let mut parser = CssParser::new(&mut input);
                    let count = count_css_tokens(&mut parser);
                    *sink = count;
                    count
                },
                |sink, is_last| RoundSummary {
                    sink: if is_last { *sink } else { 0 },
                    diags: 0,
                    arena_mib: 0.0,
                },
            );
            Ok(result)
        }
        "lightningcss" => {
            struct State {
                sink: usize,
                diags: usize,
            }
            let mut state = State { sink: 0, diags: 0 };
            let result = run_bench_with_state(
                "lightningcss",
                "lightningcss",
                "css",
                case,
                bytes,
                rounds,
                &mut state,
                |_| {},
                |st| match StyleSheet::parse(&src, ParserOptions::default()) {
                    Ok(sheet) => {
                        st.sink = sheet.rules.0.len();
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
        _ => unreachable!(),
    }
}

fn count_dom_nodes(root: &Handle) -> usize {
    let mut stack = vec![root.clone()];
    let mut count = 0usize;
    while let Some(node) = stack.pop() {
        count += 1;
        for child in node.children.borrow().iter() {
            stack.push(child.clone());
        }
    }
    count
}

pub fn run_html(
    case: &str,
    fixture_path: &Path,
    rounds: usize,
    extra: Option<&str>,
) -> Result<BenchResult, String> {
    if let Some(comp) = extra {
        if comp != "html5ever" {
            return Err(format!("unknown html competitor '{comp}'"));
        }
    }

    let src = fs::read_to_string(fixture_path)
        .map_err(|e| format!("failed to read fixture '{}': {e}", fixture_path.display()))?;
    let bytes = src.len();
    let tendril: StrTendril = src.as_str().into();

    // Compute exact deterministic node count and error count once outside the timed loop.
    let verify_dom =
        parse_document(RcDom::default(), ParseOpts::default()).one(tendril.clone());
    let verified_sink = count_dom_nodes(&verify_dom.document);
    let verified_diags = verify_dom.errors.borrow().len();
    drop(verify_dom);

    let mut unit = ();
    let result = run_bench_with_state(
        "html5ever",
        "html5ever",
        "html",
        case,
        bytes,
        rounds,
        &mut unit,
        |_| {},
        |_| {
            let dom =
                parse_document(RcDom::default(), ParseOpts::default()).one(tendril.clone());
            let child_count = dom.document.children.borrow().len();
            child_count
        },
        |_, is_last| RoundSummary {
            sink: if is_last { verified_sink } else { 0 },
            diags: if is_last { verified_diags } else { 0 },
            arena_mib: 0.0,
        },
    );

    Ok(result)
}

pub fn run_xml(
    case: &str,
    fixture_path: &Path,
    rounds: usize,
    extra: Option<&str>,
) -> Result<BenchResult, String> {
    if let Some(comp) = extra {
        if comp != "roxmltree" {
            return Err(format!("unknown xml competitor '{comp}'"));
        }
    }

    let src = fs::read_to_string(fixture_path)
        .map_err(|e| format!("failed to read fixture '{}': {e}", fixture_path.display()))?;
    let bytes = src.len();

    let (verified_sink, verified_diags) = match roxmltree::Document::parse(&src) {
        Ok(doc) => (
            doc.descendants().filter(|n| n.is_element()).count(),
            0usize,
        ),
        Err(_) => (0usize, 1usize),
    };

    let mut unit = ();
    let result = run_bench_with_state(
        "roxmltree",
        "roxmltree",
        "xml",
        case,
        bytes,
        rounds,
        &mut unit,
        |_| {},
        |_| match roxmltree::Document::parse(&src) {
            Ok(doc) => doc.root().id().get() as usize,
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

pub fn run_md(
    case: &str,
    fixture_path: &Path,
    rounds: usize,
    extra: Option<&str>,
) -> Result<BenchResult, String> {
    let comp_name = match extra {
        None | Some("pulldown-cmark") => "pulldown-cmark",
        Some("pulldown_cmark") => "pulldown_cmark",
        Some(other) => return Err(format!("unknown md competitor '{other}'")),
    };

    let src = fs::read_to_string(fixture_path)
        .map_err(|e| format!("failed to read fixture '{}': {e}", fixture_path.display()))?;
    let bytes = src.len();
    let opts = MdOptions::ENABLE_TABLES
        | MdOptions::ENABLE_STRIKETHROUGH
        | MdOptions::ENABLE_TASKLISTS
        | MdOptions::ENABLE_FOOTNOTES;

    if case.starts_with("parse_") {
        let mut last_sink = 0usize;
        let result = run_bench_with_state(
            comp_name,
            comp_name,
            "md",
            case,
            bytes,
            rounds,
            &mut last_sink,
            |_| {},
            |sink| {
                let count = MdParser::new_ext(&src, opts).count();
                *sink = count;
                count
            },
            |sink, is_last| RoundSummary {
                sink: if is_last { *sink } else { 0 },
                diags: 0,
                arena_mib: 0.0,
            },
        );
        Ok(result)
    } else if case.starts_with("html_") {
        struct State {
            out: String,
            sink: usize,
        }
        let mut state = State {
            out: String::with_capacity(bytes.saturating_mul(2)),
            sink: 0,
        };
        let result = run_bench_with_state(
            comp_name,
            comp_name,
            "md",
            case,
            bytes,
            rounds,
            &mut state,
            |st| {
                st.out.clear();
            },
            |st| {
                let parser = MdParser::new_ext(&src, opts);
                md_html::push_html(&mut st.out, parser);
                st.sink = st.out.len();
                st.sink
            },
            |st, is_last| RoundSummary {
                sink: if is_last { st.sink } else { 0 },
                diags: 0,
                arena_mib: 0.0,
            },
        );
        Ok(result)
    } else {
        Err(format!("unknown md case '{case}'"))
    }
}
