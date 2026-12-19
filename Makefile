.DEFAULT_GOAL := help
.PHONY: check test asan bench refs bench-tsgo verify help

PKG ?=
REFS ?= check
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

verify: check test asan ## Run full verification gate (check + test + asan)

help: ## Show available targets
	@echo "mimir build & quality gates (optional: PKG=<name>, REFS=<group|--list>, BENCH_ARGS=<flags>)"
	@echo ""
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z_-]+:.*## / {printf "  %-12s %s\n", $$1, $$2}' $(MAKEFILE_LIST)
