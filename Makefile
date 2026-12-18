.DEFAULT_GOAL := help
.PHONY: check test asan bench verify help

PKG ?=

check: ## Strict odin check across packages/* (or PKG=<name>)
	@PKG="$(PKG)" ./scripts/check.sh

test: ## Run package tests with bad-memory fail gate (or PKG=<name>)
	@PKG="$(PKG)" ./scripts/test.sh

asan: ## Run package tests under AddressSanitizer (or PKG=<name>)
	@PKG="$(PKG)" ./scripts/asan.sh

bench: ## Run -o:speed benchmarks under bench/ (or PKG=<name>)
	@PKG="$(PKG)" ./scripts/bench.sh

verify: check test asan ## Run full verification gate (check + test + asan)

help: ## Show available targets
	@echo "mimir build & quality gates (optional: PKG=<name>, e.g. PKG=lexer, PKG=core, PKG=css, PKG=css/lexer)"
	@echo ""
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z_-]+:.*## / {printf "  %-10s %s\n", $$1, $$2}' $(MAKEFILE_LIST)
