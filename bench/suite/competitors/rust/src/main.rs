mod core;
mod data;
mod fmt;
mod lint;
mod metrics;
mod web;

use std::env;
use std::path::Path;
use std::process::ExitCode;

fn usage() -> &'static str {
    "Usage: rust-competitor-driver <suite> <case> <fixture_path> <rounds> [competitor_or_workers]\n\
     Suites: core, css, html, json, yaml, xml, md, toml, fmt, lint"
}

fn dispatch() -> Result<metrics::BenchResult, String> {
    let args: Vec<String> = env::args().collect();
    if args.len() < 5 || args.len() > 6 {
        return Err(usage().to_owned());
    }

    let suite = args[1].as_str();
    let case = args[2].as_str();
    let fixture_path = Path::new(&args[3]);
    let rounds: usize = args[4]
        .parse()
        .map_err(|_| format!("invalid rounds '{}': expected positive integer", args[4]))?;
    if rounds == 0 {
        return Err("rounds must be >= 1".to_owned());
    }
    let extra = args.get(5).map(String::as_str);

    match suite {
        "core" => core::run(case, fixture_path, rounds, extra),
        "css" => web::run_css(case, fixture_path, rounds, extra),
        "html" => web::run_html(case, fixture_path, rounds, extra),
        "xml" => web::run_xml(case, fixture_path, rounds, extra),
        "md" => web::run_md(case, fixture_path, rounds, extra),
        "json" => data::run_json(case, fixture_path, rounds, extra),
        "yaml" => data::run_yaml(case, fixture_path, rounds, extra),
        "toml" => data::run_toml(case, fixture_path, rounds, extra),
        "fmt" => fmt::run_fmt(case, fixture_path, rounds, extra),
        "lint" => lint::run_lint(case, fixture_path, rounds, extra),
        other => Err(format!("unknown suite '{other}'\n{}", usage())),
    }
}

fn main() -> ExitCode {
    match dispatch() {
        Ok(res) => {
            println!("{}", res.to_json_line());
            ExitCode::SUCCESS
        }
        Err(err) => {
            eprintln!("error: {err}");
            ExitCode::FAILURE
        }
    }
}
