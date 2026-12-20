.DEFAULT_GOAL := help
.PHONY: check test asan bench refs bench-tsgo bench-all bench-suite bench-diff bench-doctor verify help

PKG ?=
REFS ?= check
SUITE ?= all
HOSTS ?= both
BENCH_ARGS ?=

check: ## Strict odin check across packages/* (or PKG=<name>)
	@PKG="$(PKG)" ./scripts/check.sh

test: ## Run package tests with bad-memory fail gate (or PKG=<name>)
	@PKG="$(PKG)" ./scripts/test.sh

asan: ## Run package tests under AddressSanitizer (or PKG=<name>)
	@PKG="$(PKG)" ./scripts/asan.sh

bench: ## Run -o:speed benchmarks under bench/ (or PKG=<name>)
	@PKG="$(PKG)" ./scripts/bench.sh

refs: ## Fetch/inspect pinned reference repos (REFS=check|all|--list|--status)
	@./scripts/fetch-references.sh $(REFS)

bench-tsgo: ## Run cold-CLI Mimir vs tsgo benchmark (BENCH_ARGS="--files 100,500 --runs 5")
	@./scripts/bench-vs-tsgo.sh $(BENCH_ARGS)

bench-all: ## Run full unified 13-suite benchmark across configured hosts (HOSTS=both|local|peer)
	@python3 bench/suite/runner.py run --hosts $(HOSTS) $(BENCH_ARGS)

bench-suite: ## Run selected benchmark suite(s) (SUITE=core,json HOSTS=both|local|peer)
	@python3 bench/suite/runner.py run --suite $(SUITE) --hosts $(HOSTS) $(BENCH_ARGS)

bench-diff: ## Diff latest benchmark results against saved per-host baselines
	@python3 bench/suite/runner.py diff $(BENCH_ARGS)

bench-doctor: ## Check benchmark toolchains, references, cache, and peer SSH
	@python3 bench/suite/runner.py doctor $(BENCH_ARGS)

verify: check test asan ## Run full verification gate (check + test + asan)

help: ## Show available targets
	@echo "mimir build & quality gates (optional: PKG=<name>, REFS=<group|--list>, SUITE=<csv>, HOSTS=<both|local|peer>, BENCH_ARGS=<flags>)"
	@echo ""
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z_-]+:.*## / {printf "  %-14s %s\n", $$1, $$2}' $(MAKEFILE_LIST)
