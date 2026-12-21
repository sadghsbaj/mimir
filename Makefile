.DEFAULT_GOAL := help
.PHONY: build install install-template check test asan bench refs bench-tsgo bench-all bench-suite bench-diff bench-doctor verify help

PREFIX ?= $(HOME)/.local
CONFIG_DIR ?= $(if $(XDG_CONFIG_HOME),$(XDG_CONFIG_HOME),$(HOME)/.config)/mimir
PKG ?=
REFS ?= check
SUITE ?= all
HOSTS ?= both
BENCH_ARGS ?=

build: ## Build release mimir CLI binary (bin/mimir)
	@./scripts/build.sh

install: build ## Install mimir binary to $(PREFIX)/bin and default template to $(CONFIG_DIR)
	@install -d "$(PREFIX)/bin"
	@install -m 755 bin/mimir "$(PREFIX)/bin/mimir"
	@echo "[install] binary -> $(PREFIX)/bin/mimir"
	@install -d "$(CONFIG_DIR)"
	@if [ -e "$(CONFIG_DIR)/mimir.toml" ]; then \
		if cmp -s templates/mimir.toml "$(CONFIG_DIR)/mimir.toml"; then \
			echo "[install] template up to date at $(CONFIG_DIR)/mimir.toml"; \
		else \
			echo "[install] template preserved at $(CONFIG_DIR)/mimir.toml (differs from templates/mimir.toml; run 'make install-template' to overwrite)"; \
		fi; \
	else \
		install -m 644 templates/mimir.toml "$(CONFIG_DIR)/mimir.toml"; \
		echo "[install] template -> $(CONFIG_DIR)/mimir.toml"; \
	fi
	@for tpl in fmt/css-order.toml fmt/import-order.toml; do \
		if [ -f "templates/$$tpl" ]; then \
			install -d "$(CONFIG_DIR)/fmt"; \
			if [ -e "$(CONFIG_DIR)/$$tpl" ]; then \
				if cmp -s "templates/$$tpl" "$(CONFIG_DIR)/$$tpl"; then \
					echo "[install] template up to date at $(CONFIG_DIR)/$$tpl"; \
				else \
					echo "[install] template preserved at $(CONFIG_DIR)/$$tpl (differs from templates/$$tpl; run 'make install-template' to overwrite)"; \
				fi; \
			else \
				install -m 644 "templates/$$tpl" "$(CONFIG_DIR)/$$tpl"; \
				echo "[install] template -> $(CONFIG_DIR)/$$tpl"; \
			fi; \
		fi; \
	done

install-template: ## Overwrite $(CONFIG_DIR)/mimir.toml and fmt templates with repo templates/
	@install -d "$(CONFIG_DIR)"
	@install -m 644 templates/mimir.toml "$(CONFIG_DIR)/mimir.toml"
	@echo "[install-template] template -> $(CONFIG_DIR)/mimir.toml"
	@for tpl in fmt/css-order.toml fmt/import-order.toml; do \
		if [ -f "templates/$$tpl" ]; then \
			install -d "$(CONFIG_DIR)/fmt"; \
			install -m 644 "templates/$$tpl" "$(CONFIG_DIR)/$$tpl"; \
			echo "[install-template] template -> $(CONFIG_DIR)/$$tpl"; \
		fi; \
	done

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

bench-all: ## Run full unified 14-suite benchmark across configured hosts (HOSTS=both|local|peer)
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
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z_-]+:.*## / {printf "  %-17s %s\n", $$1, $$2}' $(MAKEFILE_LIST)
