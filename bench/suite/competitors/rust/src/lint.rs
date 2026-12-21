use std::borrow::Cow;
use std::fs;
use std::path::Path;
use std::sync::Arc;

use biome_analyze::{
    AnalysisFilter as BiomeCssFilter, AnalyzerOptions as BiomeCssAnalyzerOptions,
    ControlFlow as BiomeCssControlFlow, GroupCategory as BiomeCssGroupCategory,
    Never as BiomeCssNever, Queryable as BiomeCssQueryable,
    RegistryVisitor as BiomeCssRegistryVisitor, Rule as BiomeCssRule,
    RuleCategoriesBuilder as BiomeCssRuleCategoriesBuilder, RuleCategory as BiomeCssRuleCategory,
    RuleFilter as BiomeCssRuleFilter, RuleGroup as BiomeCssRuleGroup,
};
use biome_analyze_05::{
    AnalysisFilter as BiomeJsFilter, AnalyzerOptions as BiomeJsAnalyzerOptions,
    ControlFlow as BiomeJsControlFlow, GroupCategory as BiomeJsGroupCategory,
    Never as BiomeJsNever, Queryable as BiomeJsQueryable,
    RegistryVisitor as BiomeJsRegistryVisitor, Rule as BiomeJsRule,
    RuleCategories as BiomeJsRuleCategories, RuleCategory as BiomeJsRuleCategory,
    RuleFilter as BiomeJsRuleFilter, RuleGroup as BiomeJsRuleGroup,
};
use biome_css_analyze::CssAnalyzerServices;
use biome_css_parser::CssParserOptions;
use biome_js_parser_05::JsParserOptions as BiomeJsParserOptions;
use biome_js_syntax_05::{JsFileSource as BiomeJsFileSource, JsLanguage as BiomeJsLanguage};
use biome_languages::CssFileSource;
use oxc_linter::{
    ConfigStore, ConfigStoreBuilder, ContextSubHost, ContextSubHostOptions, ExternalPluginStore,
    LintOptions, Linter, ModuleRecord,
};
use oxfmt_allocator::Allocator as OxlintAllocator;
use oxfmt_parser::Source as OxlintSource;
use oxfmt_span::SourceType as OxlintSourceType;
use oxlint_semantic::SemanticBuilder as OxlintSemanticBuilder;
use rustc_hash::FxHashMap;

use crate::metrics::{run_bench_with_state, BenchResult, RoundSummary};

const MIB: f64 = 1024.0 * 1024.0;

// ---------------------------------------------------------------------------
// Biome Recommended Rule Collectors
// ---------------------------------------------------------------------------

struct BiomeJsRecommendedCollector {
    rules: Vec<BiomeJsRuleFilter<'static>>,
}

impl BiomeJsRegistryVisitor<BiomeJsLanguage> for BiomeJsRecommendedCollector {
    fn record_rule<R>(&mut self)
    where
        R: BiomeJsRule + 'static,
        R::Query: BiomeJsQueryable<Language = BiomeJsLanguage>,
        <R::Query as BiomeJsQueryable>::Output: Clone,
    {
        if R::METADATA.recommended
            && <<R::Group as BiomeJsRuleGroup>::Category as BiomeJsGroupCategory>::CATEGORY
                == BiomeJsRuleCategory::Lint
        {
            self.rules.push(BiomeJsRuleFilter::Rule(
                <R::Group as BiomeJsRuleGroup>::NAME,
                R::METADATA.name,
            ));
        }
    }
}

struct BiomeCssRecommendedCollector {
    rules: Vec<BiomeCssRuleFilter<'static>>,
}

impl BiomeCssRegistryVisitor<biome_css_syntax::CssLanguage> for BiomeCssRecommendedCollector {
    fn record_rule<R>(&mut self)
    where
        R: BiomeCssRule<
                Query: BiomeCssQueryable<Language = biome_css_syntax::CssLanguage, Output: Clone>,
            > + 'static,
    {
        if R::METADATA.recommended
            && <<R::Group as BiomeCssRuleGroup>::Category as BiomeCssGroupCategory>::CATEGORY
                == BiomeCssRuleCategory::Lint
        {
            self.rules.push(BiomeCssRuleFilter::Rule(
                <R::Group as BiomeCssRuleGroup>::NAME,
                R::METADATA.name,
            ));
        }
    }
}

// ---------------------------------------------------------------------------
// Typos Built-in Dictionary Adapter (matches typos-cli BuiltIn lookup)
// ---------------------------------------------------------------------------

struct TyposBuiltInDict;

impl typos::Dictionary for TyposBuiltInDict {
    fn correct_ident<'s>(
        &'s self,
        _ident: typos::tokens::Identifier<'_>,
    ) -> Option<typos::Status<'s>> {
        None
    }

    fn correct_word<'s>(&'s self, word: typos::tokens::Word<'_>) -> Option<typos::Status<'s>> {
        let key = unicase::UniCase::new(word.token());
        let corrections = typos_dict::WORD.find(&key)?;
        if corrections.is_empty() {
            Some(typos::Status::Invalid)
        } else {
            let list = corrections.iter().map(|s| Cow::Borrowed(*s)).collect();
            Some(typos::Status::Corrections(list))
        }
    }
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn biome_js_source_for(path: &Path, case: &str) -> BiomeJsFileSource {
    if let Some(ext) = path.extension().and_then(|e| e.to_str()) {
        match ext {
            "tsx" => return BiomeJsFileSource::tsx(),
            "jsx" => return BiomeJsFileSource::jsx(),
            "ts" | "mts" | "cts" => return BiomeJsFileSource::ts(),
            "js" | "mjs" | "cjs" => return BiomeJsFileSource::js_module(),
            _ => {}
        }
    }
    if case.contains("_tsx") {
        BiomeJsFileSource::tsx()
    } else if case.contains("_jsx") {
        BiomeJsFileSource::jsx()
    } else if case.contains("_ts") {
        BiomeJsFileSource::ts()
    } else {
        BiomeJsFileSource::js_module()
    }
}

fn oxlint_source_type_for(path: &Path, case: &str) -> OxlintSourceType {
    if let Ok(st) = OxlintSourceType::from_path(path) {
        return st;
    }
    if case.contains("_tsx") {
        OxlintSourceType::tsx()
    } else if case.contains("_jsx") {
        OxlintSourceType::jsx()
    } else if case.contains("_ts") {
        OxlintSourceType::ts()
    } else {
        OxlintSourceType::mjs()
    }
}

// ---------------------------------------------------------------------------
// Suite Entry Point
// ---------------------------------------------------------------------------

pub fn run_lint(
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
        Some("oxlint") => "oxlint",
        Some("typos") => "typos",
        Some(other) => return Err(format!("unknown lint competitor '{other}'")),
        None if case.starts_with("lint_typos_") => "typos",
        None if case.starts_with("lint_css") => "biome",
        None => "biome",
    };

    struct BasicState {
        sink: usize,
        diags: usize,
    }

    match competitor {
        "biome" if case.starts_with("lint_css") => {
            let mut collector = BiomeCssRecommendedCollector { rules: Vec::new() };
            biome_css_analyze::visit_registry(&mut collector);
            let enabled_rules = collector.rules;
            let options = BiomeCssAnalyzerOptions::default();
            let source_type = CssFileSource::css();
            let mut state = BasicState { sink: 0, diags: 0 };

            let result = run_bench_with_state(
                "biome",
                "biome",
                "lint",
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
                    let mut count = parsed.diagnostics().len();
                    let mut obs: usize = count;
                    let filter = BiomeCssFilter {
                        categories: BiomeCssRuleCategoriesBuilder::default().with_lint().build(),
                        enabled_rules: Some(enabled_rules.as_slice()),
                        ..BiomeCssFilter::default()
                    };
                    let services = CssAnalyzerServices::default().with_file_source(source_type);
                    let (_, errs) = biome_css_analyze::analyze(
                        &parsed.tree(),
                        filter,
                        &options,
                        services,
                        &[],
                        |signal| {
                            if let Some(diag) = signal.diagnostic() {
                                count += 1;
                                obs ^= count;
                                let _ = diag;
                            }
                            BiomeCssControlFlow::<BiomeCssNever>::Continue(())
                        },
                    );
                    count += errs.len();
                    st.diags = count;
                    st.sink = count + 1;
                    obs ^ st.sink
                },
                |st, is_last| RoundSummary {
                    sink: if is_last { st.sink } else { 0 },
                    diags: if is_last { st.diags } else { 0 },
                    arena_mib: 0.0,
                },
            );
            Ok(result)
        }
        "biome" => {
            let mut collector = BiomeJsRecommendedCollector { rules: Vec::new() };
            biome_js_analyze::visit_registry(&mut collector);
            let enabled_rules = collector.rules;
            let source_type = biome_js_source_for(fixture_path, case);
            let options = BiomeJsAnalyzerOptions::default();
            let mut state = BasicState { sink: 0, diags: 0 };

            let result = run_bench_with_state(
                "biome",
                "biome",
                "lint",
                case,
                bytes,
                rounds,
                &mut state,
                |_| {},
                |st| {
                    let parsed = biome_js_parser_05::parse(
                        &src,
                        source_type,
                        BiomeJsParserOptions::default(),
                    );
                    let mut count = parsed.diagnostics().len();
                    let mut obs: usize = count;
                    let filter = BiomeJsFilter {
                        categories: BiomeJsRuleCategories::LINT,
                        enabled_rules: Some(enabled_rules.as_slice()),
                        ..BiomeJsFilter::default()
                    };
                    let (_, errs) = biome_js_analyze::analyze(
                        &parsed.tree(),
                        filter,
                        &options,
                        source_type,
                        None,
                        |signal| {
                            if let Some(diag) = signal.diagnostic() {
                                count += 1;
                                obs ^= count;
                                let _ = diag;
                            }
                            BiomeJsControlFlow::<BiomeJsNever>::Continue(())
                        },
                    );
                    count += errs.len();
                    st.diags = count;
                    st.sink = count + 1;
                    obs ^ st.sink
                },
                |st, is_last| RoundSummary {
                    sink: if is_last { st.sink } else { 0 },
                    diags: if is_last { st.diags } else { 0 },
                    arena_mib: 0.0,
                },
            );
            Ok(result)
        }
        "oxlint" => {
            let source_type = oxlint_source_type_for(fixture_path, case);
            let mut external_plugin_store = ExternalPluginStore::new(false);
            let base_config = ConfigStoreBuilder::default()
                .build(&mut external_plugin_store)
                .map_err(|e| format!("oxc_linter config build failed: {e}"))?;
            let config_store =
                ConfigStore::new(base_config, FxHashMap::default(), external_plugin_store);
            let linter = Linter::new(LintOptions::default(), config_store, None);

            struct OxlintState {
                alloc: OxlintAllocator,
                sink: usize,
                diags: usize,
            }

            let mut state = OxlintState {
                alloc: OxlintAllocator::default(),
                sink: 0,
                diags: 0,
            };

            let result = run_bench_with_state(
                "oxlint",
                "oxlint",
                "lint",
                case,
                bytes,
                rounds,
                &mut state,
                |st| {
                    st.alloc.reset();
                },
                |st| {
                    let source = OxlintSource::from_str(&src, source_type, &st.alloc);
                    let ret = source.parse();
                    let parse_errs = ret.diagnostics.len();
                    let sret = OxlintSemanticBuilder::new_linter().build(&ret.program);
                    let module_record = Arc::new(ModuleRecord::new(
                        fixture_path,
                        &ret.module_record,
                        &sret.semantic,
                    ));
                    let sub_host = ContextSubHost::new(
                        sret.semantic,
                        module_record,
                        0,
                        ContextSubHostOptions::default(),
                    );
                    let messages = linter.run(fixture_path, vec![sub_host], &st.alloc);
                    let count = parse_errs + messages.len();
                    let mut obs = count;
                    if let Some(first) = messages.first() {
                        obs ^= first.span.start as usize;
                    }
                    st.diags = count;
                    st.sink = count + 1;
                    obs ^ st.sink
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
        "typos" => {
            let tokenizer = typos::tokens::Tokenizer::new();
            let dict = TyposBuiltInDict;
            let mut state = BasicState { sink: 0, diags: 0 };

            let result = run_bench_with_state(
                "typos",
                "typos",
                "lint",
                case,
                bytes,
                rounds,
                &mut state,
                |_| {},
                |st| {
                    let mut count: usize = 0;
                    let mut obs: usize = 0;
                    for typo in typos::check_str(&src, &tokenizer, &dict) {
                        count += 1;
                        obs ^= typo.byte_offset;
                    }
                    st.diags = count;
                    st.sink = count + 1;
                    obs ^ st.sink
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
