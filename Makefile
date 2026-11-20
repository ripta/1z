# Every target here is a command, not a file. A target is phony as soon as it carries the
# `## description` comment that `help` reads, so documenting a target is what declares it.
.PHONY: $(shell grep -oE '^[a-zA-Z0-9_-]+:.*## ' $(MAKEFILE_LIST) | cut -d: -f1)

export DEVELOPER_DIR := /Library/Developer/CommandLineTools
SHELL := /bin/bash

# The macOS SDK the toolchain reads headers and stub libraries out of.
#
# Zig 0.15 targets arm64-macos and picks an SDK by matching the running OS, with no override. On
# macOS 26 that lands on an SDK whose libSystem stub declares only x86_64 and arm64e, so the link
# resolves nothing and every libc reference comes back undefined.
#
# Handing zig a DEVELOPER_DIR that xcrun rejects is what stops it asking the OS. It then falls back
# to the libSystem stub it ships, which does carry arm64-macos. MACOS_SDK names the SDK for
# everything that still needs real headers, and build.zig reads it as ONEZ_MACOS_SDK.
#
# The override has to be on zig's own command line, because the build runner is linked before
# build.zig runs. Zig then hands its environment to every compile child and every test or AOT step
# it spawns, so build.zig puts ONEZ_HOST_DEVELOPER_DIR back as DEVELOPER_DIR for all of them. A
# test binary shelling out to cc, and an AOT build shelling out to zig cc, both need a real SDK.
#
# Set MACOS_SDK empty to hand SDK selection back to zig.
MACOS_SDK ?= $(wildcard /Library/Developer/CommandLineTools/SDKs/MacOSX15.4.sdk)
export ONEZ_MACOS_SDK := $(MACOS_SDK)
export ONEZ_HOST_DEVELOPER_DIR := $(if $(MACOS_SDK),$(DEVELOPER_DIR),)
#
# `env` rather than a bare VAR=value prefix, because most call sites run under `timeout`, which
# execs its argument directly and cannot parse an assignment.
ZIG = $(if $(MACOS_SDK),env DEVELOPER_DIR=$(CURDIR)/.no-macos-sdk ,)zig
TARGET_TIMEOUT ?= 60
TEST_CASE_TIMEOUT ?= 10
AOT_TIMEOUT ?= 10

# AOT build steps compile C and are categorically heavier than test runs, so
# they get four times the per-case budget. The heaviest fixture (lint_driver_free)
# measured 22.3s in a fully uncached -j14 pass against 8s standalone.
AOT_BUILD_TIMEOUT ?= $(shell expr $(TEST_CASE_TIMEOUT) \* 4)

ZIG_PREFIX ?= zig-out

# `build` and `release` install into separate prefixes so neither can silently
# overwrite the other's binary. Every target that wants a ReleaseFast binary
# depends on `release` and reads $(RELEASE_PREFIX), never $(ZIG_PREFIX), whose
# `bin/1z` is always the Debug build `build` last installed.
RELEASE_PREFIX ?= $(ZIG_PREFIX)/release

DOCKER_IMAGE ?= gcr.io/$(GCP_PROJECT_ID)/zag:v0.15.2
TEST_FILTER_ARG = $(if $(TEST_FILTER),-Dtest-filter=$(TEST_FILTER))

# Optional CPU target for the build. Empty selects the Zig default (baseline
# CPU for the native arch); set ZIG_CPU=native to enable host CPU features such
# as the SIMD paths inside std.mem.indexOf.
ZIG_CPU ?=
ZIG_CPU_ARG = $(if $(ZIG_CPU),-Dcpu=$(ZIG_CPU))

# Within each zig build invocation, the build runner parallelizes independent
# test steps automatically. JOBS controls the zig build runner thread count.
# Tests marked .serial=true in their .zon metadata, e.g., HTTP server tests,
# are chained to avoid port conflicts.
JOBS ?= $(shell sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4)
ZIG_JOBS_ARG = -j$(JOBS)

# Process-spawning test passes use >1 core per slot; size them to the P-core
# count to avoid saturation.
TEST_JOBS ?= $(shell sysctl -n hw.perflevel0.logicalcpu 2>/dev/null || nproc 2>/dev/null || echo 4)
ZIG_TEST_JOBS_ARG = -j$(TEST_JOBS)

# Whole-suite time limits for the suites that outgrow TARGET_TIMEOUT at low parallelism. A suite's
# runtime is roughly its total work divided by TEST_JOBS, so each budget is in core-seconds and the
# limit is the budget spread over TEST_JOBS. TARGET_TIMEOUT stays the floor: no suite gets less time
# than it did before, and CI's large TARGET_TIMEOUT still wins there. Per-case and per-file limits
# are untouched.
#
# Measured at TEST_JOBS=4, with 50% margin: integration and eager took 66-83s in either thread mode,
# and aot-test took 266s.
SUITE_BUDGET ?= 500
AOT_SUITE_BUDGET ?= 1600
suite_timeout = $(shell n=$$(( ($(1) + $(TEST_JOBS) - 1) / $(TEST_JOBS) )); echo $$(( n > $(TARGET_TIMEOUT) ? n : $(TARGET_TIMEOUT) )))
SUITE_TIMEOUT = $(call suite_timeout,$(SUITE_BUDGET))
AOT_SUITE_TIMEOUT = $(call suite_timeout,$(AOT_SUITE_BUDGET))

# Using kcov for code coverage. kcov's ptrace tracing is flaky on macOS under
# heavy parallelism, so integration coverage runs at a reduced worker count and
# retries any crashed file serially; raise COVERAGE_JOBS on Linux where kcov is
# stable.
KCOV ?= kcov
COVERAGE_DIR ?= $(ZIG_PREFIX)/coverage
KCOV_ARGS ?= --include-path=src
COVERAGE_JOBS ?= 4

# mktemp inside $(shell ...) yields an empty string on failure and make keeps
# going, so a later `-o $(VAR)` would swallow the next argument as the output
# path. Abort the recipe instead.
mktemp_or_die = $(or $(shell mktemp $(1)),$(error mktemp failed for $(1)))

# Neither the suite nor anything writing a committed artifact may read a developer's own startup
# file. The targets here are the ones that reach an executing subcommand outside the `zig build`
# harness, which sets the variable itself in configureIntegrationRun. `run` is deliberately absent:
# that is the developer running their own program.
#
# The pattern and the explicit list are separate lines because make rejects a rule mixing pattern
# and normal targets.
lib-test lib-check games-test docs profiles benchmark lint api-coverage api-coverage-check update-api-coverage: export ONEZ_NO_STARTUP := 1
benchmark-%: export ONEZ_NO_STARTUP := 1

all: build test ## Build and run all tests

branch-info: ## Print branch, HEAD, and describe before building/testing
	@if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then \
		echo "[git] $$(git rev-parse --abbrev-ref HEAD) @ $$(git rev-parse --short HEAD) ($$(git describe --tags --always --dirty))"; \
	else \
		echo "[git] not in a git repository"; \
	fi

build: branch-info ## Build the project (default)
	$(ZIG) build --prefix $(ZIG_PREFIX) $(ZIG_CPU_ARG)

build-leaks: branch-info ## Build with allocation stack traces, so leak reports name the allocation site
	$(ZIG) build -Dalloc-stack-traces --prefix $(ZIG_PREFIX) $(ZIG_CPU_ARG)

release: branch-info ## Build with optimizations, installed to $(RELEASE_PREFIX) so it never overwrites the Debug binary
	$(ZIG) build --release=fast --prefix $(RELEASE_PREFIX) $(ZIG_CPU_ARG)

# `release` is not a prerequisite here: the recipe needs to snapshot the Debug binary
# before `release` runs and again afterward, which a prerequisite (which would run
# before this recipe starts) cannot straddle. Kept out of `make test`, because a full
# `make release` costs about as much as the Debug build itself.
release-prefix-check: build ## Verify build and release install to separate prefixes without clobbering each other (not part of make test)
	@debug_size=$$(stat -c %s $(ZIG_PREFIX)/bin/1z 2>/dev/null || stat -f %z $(ZIG_PREFIX)/bin/1z); \
	$(MAKE) release; \
	release_size=$$(stat -c %s $(RELEASE_PREFIX)/bin/1z 2>/dev/null || stat -f %z $(RELEASE_PREFIX)/bin/1z); \
	debug_size_after_release=$$(stat -c %s $(ZIG_PREFIX)/bin/1z 2>/dev/null || stat -f %z $(ZIG_PREFIX)/bin/1z); \
	if [ "$$debug_size" != "$$debug_size_after_release" ]; then \
		echo "FAIL: make release changed $(ZIG_PREFIX)/bin/1z (was $$debug_size bytes, now $$debug_size_after_release)"; \
		exit 1; \
	fi; \
	if [ "$$release_size" = "$$debug_size_after_release" ]; then \
		echo "FAIL: $(RELEASE_PREFIX)/bin/1z matches the Debug binary's size ($$release_size bytes); release build did not take effect"; \
		exit 1; \
	fi; \
	$(MAKE) build; \
	release_size_after_build=$$(stat -c %s $(RELEASE_PREFIX)/bin/1z 2>/dev/null || stat -f %z $(RELEASE_PREFIX)/bin/1z); \
	if [ "$$release_size" != "$$release_size_after_build" ]; then \
		echo "FAIL: make build changed $(RELEASE_PREFIX)/bin/1z (was $$release_size bytes, now $$release_size_after_build)"; \
		exit 1; \
	fi; \
	echo "PASS: build and release install to separate prefixes and do not overwrite each other"

run: build ## Build and run the 1z interpreter
	./$(ZIG_PREFIX)/bin/1z $(ARGS)

fmt: build ## Format zig and 1z source files
	timeout $(TARGET_TIMEOUT) zig fmt src/ build.zig
	timeout $(TARGET_TIMEOUT) ./$(ZIG_PREFIX)/bin/1z fmt $$(find . \( -path './.zig-cache' -o -path './$(ZIG_PREFIX)' \) -prune -o -name '*.1z' -print)

# `aot-checks` and `wasm-freestanding-build` run here rather than inside the two
# thread-mode targets: both assert build-time behavior, which has no thread-mode
# axis.
#
# The wasm cross-compile is the only coverage the browser tier has. Nothing else
# in the suite compiles for wasm32-freestanding, so a hosted-only declaration
# newly named from a wasm-reachable function breaks `make wasm` and nothing says
# so until someone builds the browser module by hand.
test: branch-info leak-goldens-check module-less-benchmark-check body-entry-slope-check aot-checks wasm-freestanding-build lib-check lint api-coverage-check test-threads-1 test-threads-auto capi-test ## Run all tests under both --threads=1 and --threads=auto

leak-goldens-check: ## Fail if any test golden has baked-in GPA leak text
	@if grep -rl 'error(gpa)' tests/ --include='*.golden'; then \
		echo "FAIL: GPA leak text baked into the golden(s) above; a leaking test is being masked"; \
		exit 1; \
	fi
	@echo "PASS: no GPA leak text in golden files"

MODULE_LESS_BENCHMARK := tests/benchmark/module_less_bodies.1z

# Whole-line comments are dropped first, because the file's header discusses the
# very words this looks for.
#
# Dropping from a backslash instead would be wrong. A backslash opens a comment
# only when whitespace follows it, and never inside a string, so a string escape
# would take an import on the same line down with it. This way a trailing comment
# is searched too, which costs a false positive and never a false negative.
module-less-benchmark-check: ## Fail if the pinned module-less benchmark grows an import
	@if [ ! -f $(MODULE_LESS_BENCHMARK) ]; then \
		echo "FAIL: $(MODULE_LESS_BENCHMARK) is missing. Three benchmark scripts name that path,"; \
		echo "      and the grep below reports nothing when the file is gone."; \
		exit 1; \
	fi
	@if grep -nv '^[[:space:]]*\\' $(MODULE_LESS_BENCHMARK) | grep -wE 'use|load|borrow|reexport|import'; then \
		echo "FAIL: $(MODULE_LESS_BENCHMARK) imports on the line(s) above; it is the benchmark suite's"; \
		echo "      only guaranteed module-less row, and an import takes it out of the class it measures."; \
		echo "      An import is not the only way out: a local binding captures a lexical frame, which"; \
		echo "      this check cannot see."; \
		exit 1; \
	fi
	@echo "PASS: $(MODULE_LESS_BENCHMARK) loads no module"

BODY_ENTRY_SLOPE_BENCHMARK := tests/benchmark/body_entry_slope.1z

# Native stack bytes one interpreted body entry may cost on a release build.
BODY_ENTRY_SLOPE_MAX := 10000

# Reads the release binary because the Debug build inlines nothing, so a cold callee folded back into
# the interpreter's frame shows up only here.
#
# The three slopes have to agree as well as clear the bound. Disagreement means the chain stopped
# entering one interpreted body per link, and the figure no longer measures an entry.
body-entry-slope-check: release ## Fail if one interpreted body entry costs more native stack than its bound on a release build
	@out=$$(ONEZ_NO_STARTUP=1 timeout $(TARGET_TIMEOUT) $(RELEASE_PREFIX)/bin/1z run --compile=off $(BODY_ENTRY_SLOPE_BENCHMARK)) || { \
		echo "$$out"; \
		echo "FAIL: $(BODY_ENTRY_SLOPE_BENCHMARK) did not run to completion"; \
		exit 1; \
	}; \
	echo "$$out" | awk -v max=$(BODY_ENTRY_SLOPE_MAX) ' \
		{ lines = lines $$0 "\n" } \
		$$1 == "slope" { n++; v = $$NF + 0; if (n == 1) first = v; if (v != first) split_ = 1; if (v > max) over = 1 } \
		END { \
			if (n != 3) { printf "%s", lines; print "FAIL: expected three slope lines, read " n; exit 1 } \
			if (split_) { printf "%s", lines; print "FAIL: the slopes disagree, so the chain no longer measures one entry per link"; exit 1 } \
			if (over) { printf "%s", lines; print "FAIL: one interpreted body entry costs " first " bytes, above the bound of " max; exit 1 } \
			print "PASS: one interpreted body entry costs " first " bytes, within the bound of " max \
		}'

ENTRY_CENSUS_PREFIX ?= $(ZIG_PREFIX)/entry-census

ENTRY_CENSUS_DIR := tests/benchmark/entry_census

# Synthetic shapes whose composition is known by construction, as FILE|ANCHOR|EXPECTED. Each one
# checks that the census classifies what it was built from, before the library shapes are trusted.
#
# A tail-position `if` arm or `call` body runs as a trampoline iteration and leaves no entry of its
# own, so no shape expects a `tail_native` entry.
ENTRY_CENSUS_SYNTHETIC := \
	'compound_chain|nontail_compound:*|nontail_compound:*' \
	'tail_if|nontail_compound:r|nontail_compound:r' \
	'nontail_if|nontail_compound:r|nontail_compound:r,nontail_native:if' \
	'call|nontail_compound:r|nontail_compound:r' \
	'when_nontail|nontail_compound:r|nontail_compound:r,nontail_compound:when' \
	'when_tail|nontail_compound:r|nontail_compound:r' \
	'dip|nontail_native:dip|nontail_native:dip'

# Library recursion paths, as FILE|ANCHOR. Their composition is the measurement, so nothing is
# expected of it beyond the levels agreeing with each other.
ENTRY_CENSUS_LIBRARY := \
	'json_object|nontail_compound:parse-json-value' \
	'json_array|nontail_compound:parse-json-value' \
	'pratt_paren|nontail_compound:parse-pratt' \
	'pratt_infix|nontail_compound:parse-pratt'

entry-census-build: branch-info ## Build a release binary that records the live body entries at the deepest native stack point, into its own prefix
	$(ZIG) build --release=fast -Dentry-census=true --prefix $(ENTRY_CENSUS_PREFIX) $(ZIG_CPU_ARG)

# Not part of `make test`: it is a measurement, and it needs a build of its own.
benchmark-entry-census: entry-census-build ## Report the live body entries per recursion level, by class, for synthetic and library recursion shapes
	@set -o pipefail; \
	status=0; \
	for spec in $(ENTRY_CENSUS_SYNTHETIC); do \
		IFS='|' read -r file anchor expect <<< "$$spec"; \
		echo "== $$file"; \
		ONEZ_NO_STARTUP=1 timeout $(TARGET_TIMEOUT) $(ENTRY_CENSUS_PREFIX)/bin/1z run --compile=off $(ENTRY_CENSUS_DIR)/$$file.1z 2>&1 >/dev/null \
			| python3 scripts/entry-census.py - "$$anchor" --expect "$$expect" || status=1; \
	done; \
	for spec in $(ENTRY_CENSUS_LIBRARY); do \
		IFS='|' read -r file anchor <<< "$$spec"; \
		echo "== $$file"; \
		ONEZ_NO_STARTUP=1 timeout $(TARGET_TIMEOUT) $(ENTRY_CENSUS_PREFIX)/bin/1z run --compile=off $(ENTRY_CENSUS_DIR)/$$file.1z 2>&1 >/dev/null \
			| python3 scripts/entry-census.py - "$$anchor" || status=1; \
	done; \
	exit $$status

test-threads-1: ## Run all tests with default --threads=1 for integration tests
	$(MAKE) unit-test
	$(MAKE) embed-stdlib-test
	timeout $(SUITE_TIMEOUT) $(ZIG) build integration-test --prefix $(ZIG_PREFIX) $(ZIG_TEST_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT) -Dtest-threads=1 $(TEST_FILTER_ARG)
	timeout $(TARGET_TIMEOUT) $(ZIG) build fmt-test --prefix $(ZIG_PREFIX) $(ZIG_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT) $(TEST_FILTER_ARG)
	timeout $(TARGET_TIMEOUT) $(ZIG) build fmt-1z-test --prefix $(ZIG_PREFIX) $(ZIG_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT) $(TEST_FILTER_ARG)
	timeout $(SUITE_TIMEOUT) $(ZIG) build eager-integration-test --prefix $(ZIG_PREFIX) $(ZIG_TEST_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT) -Dtest-threads=1 $(TEST_FILTER_ARG)
	timeout $(TARGET_TIMEOUT) $(ZIG) build lsp-test --prefix $(ZIG_PREFIX) $(ZIG_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT) $(TEST_FILTER_ARG)
	timeout $(AOT_SUITE_TIMEOUT) $(ZIG) build aot-test --prefix $(ZIG_PREFIX) $(ZIG_TEST_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT) -Daot-build-timeout=$(AOT_BUILD_TIMEOUT) $(TEST_FILTER_ARG)
	$(MAKE) lib-test
	$(MAKE) games-test

test-threads-auto: ## Run all tests with default --threads=auto for integration tests
	$(MAKE) unit-test
	$(MAKE) embed-stdlib-test
	timeout $(SUITE_TIMEOUT) $(ZIG) build integration-test --prefix $(ZIG_PREFIX) $(ZIG_TEST_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT) -Dtest-threads=auto $(TEST_FILTER_ARG)
	timeout $(TARGET_TIMEOUT) $(ZIG) build fmt-test --prefix $(ZIG_PREFIX) $(ZIG_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT) $(TEST_FILTER_ARG)
	timeout $(TARGET_TIMEOUT) $(ZIG) build fmt-1z-test --prefix $(ZIG_PREFIX) $(ZIG_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT) $(TEST_FILTER_ARG)
	timeout $(SUITE_TIMEOUT) $(ZIG) build eager-integration-test --prefix $(ZIG_PREFIX) $(ZIG_TEST_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT) -Dtest-threads=auto $(TEST_FILTER_ARG)
	timeout $(TARGET_TIMEOUT) $(ZIG) build lsp-test --prefix $(ZIG_PREFIX) $(ZIG_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT) $(TEST_FILTER_ARG)
	timeout $(AOT_SUITE_TIMEOUT) $(ZIG) build aot-test --prefix $(ZIG_PREFIX) $(ZIG_TEST_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT) -Daot-build-timeout=$(AOT_BUILD_TIMEOUT) $(TEST_FILTER_ARG)
	$(MAKE) lib-test
	$(MAKE) games-test

# The compile runs outside the timeout. Only the run is held to TARGET_TIMEOUT, so a slow compile under
# load cannot masquerade as a hung test.
unit-test: ## Run unit tests
	$(ZIG) build test-build --prefix $(ZIG_PREFIX) $(ZIG_JOBS_ARG)
	timeout $(TARGET_TIMEOUT) $(ZIG) build test --prefix $(ZIG_PREFIX) $(ZIG_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT)

capi-test: ## Run hosted C-API embedding-library unit tests
	timeout $(TARGET_TIMEOUT) $(ZIG) build capi-test --prefix $(ZIG_PREFIX) $(ZIG_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT) -Dembed-stdlib=true $(TEST_FILTER_ARG)

capi-release-run: ## Build the embedding example against a ReleaseFast lib1z and run it
	$(ZIG) build --release=fast --prefix $(RELEASE_PREFIX) $(ZIG_CPU_ARG)
	$(ZIG) cc -o $(RELEASE_PREFIX)/embed examples/embed.c -Iinclude $(RELEASE_PREFIX)/clib/lib1z.a $(if $(MACOS_SDK),-L$(MACOS_SDK)/usr/lib) -lffi
	./$(RELEASE_PREFIX)/embed

embed-stdlib-test: ## Run unit tests with -Dembed-stdlib=true
	$(ZIG) build test-build --prefix $(ZIG_PREFIX) $(ZIG_JOBS_ARG) -Dembed-stdlib=true
	timeout $(TARGET_TIMEOUT) $(ZIG) build test --prefix $(ZIG_PREFIX) $(ZIG_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT) -Dembed-stdlib=true

unit-coverage: ## Measure unit-test coverage with kcov (report under $(COVERAGE_DIR)/unit)
	$(ZIG) build unit-test-bin --prefix $(ZIG_PREFIX) $(ZIG_CPU_ARG)
	rm -rf $(COVERAGE_DIR)/unit $(COVERAGE_DIR)/combined
	mkdir -p $(COVERAGE_DIR)/unit
	$(KCOV) $(KCOV_ARGS) $(COVERAGE_DIR)/unit ./$(ZIG_PREFIX)/test/1z-unit-test
	@pct=$$(grep -o '"percent_covered": "[0-9.]*"' $(COVERAGE_DIR)/unit/1z-unit-test/coverage.json | tail -1 | grep -o '[0-9.]*'); echo "Unit coverage: $${pct:-?}%, report at $(COVERAGE_DIR)/unit/index.html"

integration-coverage: build ## Measure integration + formatter + lib coverage with kcov (report under $(COVERAGE_DIR)/integration; honors TEST_FILTER)
	ONEZ=./$(ZIG_PREFIX)/bin/1z KCOV='$(KCOV)' KCOV_ARGS='$(KCOV_ARGS)' COVERAGE_DIR='$(COVERAGE_DIR)' JOBS=$(COVERAGE_JOBS) TEST_CASE_TIMEOUT=$(TEST_CASE_TIMEOUT) TEST_FILTER='$(TEST_FILTER)' scripts/coverage-integration.sh

coverage: unit-coverage integration-coverage ## Measure combined unit + integration coverage (report under $(COVERAGE_DIR)/combined)
	rm -rf $(COVERAGE_DIR)/combined
	$(KCOV) --merge $(COVERAGE_DIR)/combined $(COVERAGE_DIR)/unit $(COVERAGE_DIR)/integration
	@pct=$$(grep -o '"percent_covered": "[0-9.]*"' $(COVERAGE_DIR)/combined/kcov-merged/coverage.json | tail -1 | grep -o '[0-9.]*'); echo "Combined coverage (union of both): $${pct:-?}%, report at $(COVERAGE_DIR)/combined/index.html"

integration-test: ## Run integration tests
	timeout $(SUITE_TIMEOUT) $(ZIG) build integration-test --prefix $(ZIG_PREFIX) $(ZIG_TEST_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT) $(TEST_FILTER_ARG)

lib-test: build ## Run *_test.1z unit tests under lib/
	find lib -name '*_test.1z' -print0 | xargs -0 -P $(TEST_JOBS) -n 1 timeout $(TARGET_TIMEOUT) ./$(ZIG_PREFIX)/bin/1z test

lib-check: build ## Run `1z check` over every lib/ module and list the files it rejects
	scripts/lib-check.sh ./$(ZIG_PREFIX)/bin/1z $(TARGET_TIMEOUT)

games-test: build ## Run *_test.1z unit tests under every examples/wasm-*/ game directory
	find examples -path 'examples/wasm-*' -name '*_test.1z' -print0 | xargs -0 -P $(TEST_JOBS) -n 1 timeout $(TARGET_TIMEOUT) ./$(ZIG_PREFIX)/bin/1z test

# Each file is linted in its own process, so one file's check-load cannot change what another file's
# lint sees. A file passes only with no diagnostics at all. A rule a file does not yet satisfy is
# named in that file's `pragma{ lint-suppress: { ... } }`, and the change that fixes the file drops
# it from the list. The release binary runs it because linting the prelude takes over a minute on
# the Debug one.
lint: release ## Run `1z lint` over the prelude and every non-test file under lib/
	{ echo src/prelude.1z; find lib -name '*.1z' ! -name '*_test.1z'; } | \
		xargs -P $(TEST_JOBS) -n 1 timeout $(TARGET_TIMEOUT) ./$(RELEASE_PREFIX)/bin/1z lint --stdlib-path=lib

API_COVERAGE_GOLDEN := tests/lint/api-coverage.golden

api-coverage: build ## Print per-file doc, stack effect, and type annotation coverage of the public API
	timeout $(TARGET_TIMEOUT) ./$(ZIG_PREFIX)/bin/1z run --stdlib-path=lib tools/api-coverage.1z

api-coverage-check: build ## Diff the API coverage report against its committed golden
	@timeout $(TARGET_TIMEOUT) ./$(ZIG_PREFIX)/bin/1z run --stdlib-path=lib tools/api-coverage.1z > $(ZIG_PREFIX)/api-coverage.out
	@diff -u $(API_COVERAGE_GOLDEN) $(ZIG_PREFIX)/api-coverage.out
	@echo "PASS: API coverage matches $(API_COVERAGE_GOLDEN)"

update-api-coverage: build ## Regenerate the API coverage golden (commit the result)
	timeout $(TARGET_TIMEOUT) ./$(ZIG_PREFIX)/bin/1z run --stdlib-path=lib tools/api-coverage.1z > $(API_COVERAGE_GOLDEN)

jit-build: ## Build only the 1z-jit binary
	timeout $(TIMEOUT) $(ZIG) build jit-build --prefix $(ZIG_PREFIX)

jit-test: ## Run integration tests with JIT auto-compilation
	timeout $(TARGET_TIMEOUT) $(ZIG) build integration-test --prefix $(ZIG_PREFIX) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT)

eager-test: ## Run integration tests with eager compilation
	timeout $(SUITE_TIMEOUT) $(ZIG) build eager-integration-test --prefix $(ZIG_PREFIX) $(ZIG_TEST_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT) $(TEST_FILTER_ARG)

fmt-test: ## Run formatter tests
	timeout $(TARGET_TIMEOUT) $(ZIG) build fmt-test --prefix $(ZIG_PREFIX) $(ZIG_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT) $(TEST_FILTER_ARG)

fmt-1z-test: ## Compare the 1z formatter against the phases of the Zig formatter it has reached
	timeout $(TARGET_TIMEOUT) $(ZIG) build fmt-1z-test --prefix $(ZIG_PREFIX) $(ZIG_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT) $(TEST_FILTER_ARG)

aot-determinism-check: build ## Verify double-builds of the AOT corpus emit byte-identical C in both image modes
	@scripts/aot-determinism-check.sh ./$(ZIG_PREFIX)/bin/1z

aot-build: ## AOT-compile a 1z file to OUT without running it, using the already-built compiler (FILE= OUT= ARGS= AOT_TIMEOUT=10)
	timeout $(AOT_TIMEOUT) ./$(ZIG_PREFIX)/bin/1z build $(FILE) -o $(OUT) $(ARGS)

aot-run: build ## AOT-compile and run a 1z file (FILE= ARGS= AOT_TIMEOUT=10)
	$(eval _aot_tmp := $(call mktemp_or_die,/tmp/1z-aot-run-XXXXXX))
	@trap 'rm -f $(_aot_tmp)' EXIT; \
	timeout $(AOT_TIMEOUT) ./$(ZIG_PREFIX)/bin/1z build $(FILE) -o $(_aot_tmp) $(ARGS) && \
	chmod +x $(_aot_tmp) && \
	timeout $(AOT_TIMEOUT) $(_aot_tmp)

# Compiler-behavior assertions over AOT build output, kept separate from the
# golden suite so `test` can depend on them directly. They inspect emitted C,
# linker symbols, and trace output, none of which a golden can capture.
aot-checks: aot-interpreter-strip-check aot-line-directives-check aot-asm-name-check aot-string-literal-direct-check aot-symbol-literal-direct-check aot-trace-instr-check aot-trace-word-filter-check aot-param-inference-check aot-determinism-check ## Run the AOT compiler-behavior checks

aot-checks-linux: ## Run aot-checks inside the project's Debian Docker image
	docker build --build-arg BASE_IMAGE=gcr.io/$(GCP_PROJECT_ID)/zag:v0.15.2.1 --tag 1z-build:local .
	docker run --rm \
	    --volume $(CURDIR):/workspace \
	    --workdir /workspace \
	    --user 0:0 \
	    1z-build:local \
	    bash -c 'make build && make aot-checks'

aot-test: aot-checks ## Run AOT build integration tests
	timeout $(AOT_SUITE_TIMEOUT) $(ZIG) build aot-test --prefix $(ZIG_PREFIX) $(ZIG_TEST_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT) -Daot-build-timeout=$(AOT_BUILD_TIMEOUT) $(TEST_FILTER_ARG)

aot-line-directives-check: build ## Verify AOT-emitted C carries `#line` directives at word and quotation function entries
	$(eval _bin := $(call mktemp_or_die,/tmp/1z-line-directives-XXXXXX))
	$(eval _stderr := $(call mktemp_or_die,/tmp/1z-line-directives-stderr-XXXXXX))
	@trap 'rm -f $(_bin) $(_stderr)' EXIT; \
	./$(ZIG_PREFIX)/bin/1z build --save-temps -o $(_bin) tests/aot/aot_line_directives.1z 2>$(_stderr); \
	saved=$$(grep -m1 '^Saved: ' $(_stderr) | sed 's/^Saved: //'); \
	if [ -z "$$saved" ]; then \
		echo "FAIL: build did not report a saved C file (missing --save-temps output)"; \
		cat $(_stderr); exit 1; \
	fi; \
	trap "rm -f $(_bin) $(_stderr) $$saved" EXIT; \
	if ! grep -qE '^#line 6 "tests/aot/aot_line_directives.1z"' "$$saved"; then \
		echo "FAIL: missing #line for user-defined word 'double' (expected line 6)"; \
		grep '^#line.*aot_line_directives' "$$saved" || true; exit 1; \
	fi; \
	if ! grep -qE '^#line 9 "tests/aot/aot_line_directives.1z"' "$$saved"; then \
		echo "FAIL: missing #line for inline quotation (expected line 9)"; \
		grep '^#line.*aot_line_directives' "$$saved" || true; exit 1; \
	fi; \
	if ! grep -qE '^#line [0-9]+ "src/prelude.1z"' "$$saved"; then \
		echo "FAIL: missing #line for a prelude word (expected src/prelude.1z path)"; \
		grep '^#line.*prelude' "$$saved" | head -5 || true; exit 1; \
	fi; \
	abs_body=$$(awk '/^int32_t onez_w_abs\(uintptr_t jit_ctx\)$$/,/^\}/' "$$saved"); \
	if ! echo "$$abs_body" | grep -qE '^#line 16 "tests/aot/aot_line_directives.1z"'; then \
		echo "FAIL: missing #line 16 inside onez_w_abs (if-true arm body)"; \
		echo "$$abs_body" | grep '^#line' || true; exit 1; \
	fi; \
	if ! echo "$$abs_body" | grep -qE '^#line 17 "tests/aot/aot_line_directives.1z"'; then \
		echo "FAIL: missing #line 17 inside onez_w_abs (if-false arm body)"; \
		echo "$$abs_body" | grep '^#line' || true; exit 1; \
	fi; \
	entry_body=$$(awk '/^int32_t onez_w___entry__\(uintptr_t jit_ctx\)$$/,/^\}/' "$$saved"); \
	if ! echo "$$entry_body" | grep -qE '^#line 26 "tests/aot/aot_line_directives.1z"'; then \
		echo "FAIL: missing #line 26 inside onez_w___entry__ (multi-line loop body)"; \
		echo "$$entry_body" | grep '^#line' || true; exit 1; \
	fi; \
	if ! grep -B1 '^int32_t onez_w_aot_line_directives_mod_O1z_Dline_probe(uintptr_t jit_ctx)$$' "$$saved" | grep -qE '^#line 5 "aot_line_directives_mod.1z"'; then \
		echo "FAIL: private{ helper 'line-probe' does not carry its module's file (expected line 5 of aot_line_directives_mod.1z)"; \
		grep -B1 'onez_w_aot_line_directives_mod_O1z_Dline_probe(uintptr_t jit_ctx)$$' "$$saved" || true; exit 1; \
	fi; \
	echo "PASS: AOT-emitted C carries #line directives for user words, quotations, prelude, if arms, loop bodies, and private module helpers"

aot-trace-instr-check: build ## Verify --trace-aot=instr fires per-instruction for a non-recursive word and locates its NC.13
	$(eval _bin := $(call mktemp_or_die,/tmp/1z-trace-instr-XXXXXX))
	$(eval _stderr := $(call mktemp_or_die,/tmp/1z-trace-instr-stderr-XXXXXX))
	@trap 'rm -f $(_bin) $(_stderr)' EXIT; \
	: 'TraceWriter re-creates a File.Writer per line, so a seekable stderr overwrites at offset 0; pipe stderr through cat to keep it non-seekable and preserve every line.'; \
	./$(ZIG_PREFIX)/bin/1z build tests/aot/aot_trace_instr.1z -o $(_bin) --interpreter-fallback=false --trace-aot=instr 2>&1 1>/dev/null | cat > $(_stderr) || true; \
	if ! grep -qE '^AOT instr bad-nonrec ' $(_stderr); then \
		echo "FAIL: --trace-aot=instr did not fire for the non-recursive word 'bad-nonrec'"; \
		grep -E '^AOT instr ' $(_stderr) | head -5 || true; exit 1; \
	fi; \
	if ! grep -qE '^AOT instr bad-nonrec op=call_word_direct target=drop sp=0 ' $(_stderr); then \
		echo "FAIL: instr trace did not locate the underflowing 'drop' at sp=0"; \
		grep -E '^AOT instr bad-nonrec ' $(_stderr) || true; exit 1; \
	fi; \
	if ! grep -qE "word 'bad-nonrec': NC.13" $(_stderr); then \
		echo "FAIL: build did not reject 'bad-nonrec' with NC.13"; \
		grep -E 'could not be compiled|NC\.' $(_stderr) || true; exit 1; \
	fi; \
	echo "PASS: --trace-aot=instr fires for a non-recursive word and locates its NC.13 underflow to an instruction"

aot-trace-word-filter-check: build ## Verify --trace-aot-word=PAT scopes the trace to matching words on a per-word and the instr axis
	$(eval _bin := $(call mktemp_or_die,/tmp/1z-trace-word-XXXXXX))
	$(eval _stderr := $(call mktemp_or_die,/tmp/1z-trace-word-stderr-XXXXXX))
	@trap 'rm -f $(_bin) $(_stderr)' EXIT; \
	: 'TraceWriter re-creates a File.Writer per line, so a seekable stderr overwrites at offset 0; pipe stderr through cat to keep it non-seekable and preserve every line.'; \
	./$(ZIG_PREFIX)/bin/1z build tests/aot/aot_trace_word_filter.1z -o $(_bin) --interpreter-fallback=false --trace-aot=freeze --trace-aot-word=keep-me 2>&1 1>/dev/null | cat > $(_stderr) || true; \
	if ! grep -qE '^AOT freeze word keep-me ' $(_stderr); then \
		echo "FAIL: --trace-aot-word=keep-me dropped the freeze line for the matching word"; \
		grep -E '^AOT freeze word (keep-me|skip-me) ' $(_stderr) || true; exit 1; \
	fi; \
	if grep -qE '^AOT freeze word skip-me ' $(_stderr); then \
		echo "FAIL: --trace-aot-word=keep-me did not filter out the non-matching word skip-me on the freeze axis"; \
		grep -E '^AOT freeze word skip-me ' $(_stderr) || true; exit 1; \
	fi; \
	./$(ZIG_PREFIX)/bin/1z build tests/aot/aot_trace_word_filter.1z -o $(_bin) --interpreter-fallback=false --trace-aot=instr --trace-aot-word=keep-me 2>&1 1>/dev/null | cat > $(_stderr) || true; \
	if ! grep -qE '^AOT instr keep-me ' $(_stderr); then \
		echo "FAIL: --trace-aot-word=keep-me dropped the instr lines for the matching word"; \
		grep -E '^AOT instr (keep-me|skip-me) ' $(_stderr) | head -5 || true; exit 1; \
	fi; \
	if grep -qE '^AOT instr skip-me ' $(_stderr); then \
		echo "FAIL: --trace-aot-word=keep-me did not filter out the non-matching word skip-me on the instr axis"; \
		grep -E '^AOT instr skip-me ' $(_stderr) | head -5 || true; exit 1; \
	fi; \
	echo "PASS: --trace-aot-word=PAT scopes both a per-word axis and the instr firehose to the matching word"

aot-param-inference-check: build ## Verify freeze-time call-site inference proves parameter types, and gates arithmetic on the lock
	$(eval _bin := $(call mktemp_or_die,/tmp/1z-param-inference-XXXXXX))
	$(eval _stderr := $(call mktemp_or_die,/tmp/1z-param-inference-stderr-XXXXXX))
	@trap 'rm -f $(_bin) $(_stderr)' EXIT; \
	: 'TraceWriter re-creates a File.Writer per line, so a seekable stderr overwrites at offset 0; pipe stderr through cat to keep it non-seekable and preserve every line.'; \
	./$(ZIG_PREFIX)/bin/1z build tests/aot/param_type_inference.1z -o $(_bin) --interpreter-fallback=false --lock-interpreter-setting --trace-aot=freeze 2>&1 1>/dev/null | cat > $(_stderr) || true; \
	: 'fib #0 comes from two literal call sites and stays plain. The fib-step trio rests on arithmetic, which the cold arm can promote to bignum, so each demands the entry tag check a declared proof carries. Whole-line matches, since fixnum is a prefix of fixnum_declared.'; \
	for want in 'fib #0 -> fixnum' 'fib-step #0 -> fixnum_declared' 'fib-step #1 -> fixnum_declared' 'fib-step #2 -> fixnum_declared'; do \
		if ! grep -qxF "AOT freeze param $$want" $(_stderr); then \
			echo "FAIL: locked build did not prove '$$want'"; \
			grep -E '^AOT freeze param ' $(_stderr) || true; exit 1; \
		fi; \
	done; \
	: 'The dip-invoked [ swap over + ] body is narrowed through its combinator call site, under its emitted C symbol.'; \
	if ! grep -qE '^AOT freeze param onez_q_[0-9]+ #0 -> fixnum_declared' $(_stderr); then \
		echo "FAIL: locked build did not prove the dip-invoked quotation's parameters"; \
		grep -E '^AOT freeze param ' $(_stderr) || true; exit 1; \
	fi; \
	: 'Without the lock, fixnum arithmetic can promote to bignum, so only the literal-fed parameter is provable.'; \
	./$(ZIG_PREFIX)/bin/1z build tests/aot/param_type_inference.1z -o $(_bin) --trace-aot=freeze 2>&1 1>/dev/null | cat > $(_stderr) || true; \
	if ! grep -qxF 'AOT freeze param fib #0 -> fixnum' $(_stderr); then \
		echo "FAIL: unlocked build dropped the literal-fed parameter, which needs no arithmetic rule"; \
		grep -E '^AOT freeze param ' $(_stderr) || true; exit 1; \
	fi; \
	if grep -qE '^AOT freeze param fib-step ' $(_stderr); then \
		echo "FAIL: unlocked build typed a parameter that only holds when fixnum arithmetic cannot promote"; \
		grep -E '^AOT freeze param fib-step ' $(_stderr) || true; exit 1; \
	fi; \
	: 'A parameter default body is in neither the word list nor the quotation list, so the call inside it is the one the census is most likely to miss.'; \
	./$(ZIG_PREFIX)/bin/1z build tests/aot/param_type_inference_parameter_default.1z -o $(_bin) --trace-aot=freeze 2>&1 1>/dev/null | cat > $(_stderr) || true; \
	if grep -qE '^AOT freeze param scale-it ' $(_stderr); then \
		echo "FAIL: the call site inside a parameter default was missed, so a contradicted type was proved"; \
		grep -E '^AOT freeze param scale-it ' $(_stderr) || true; exit 1; \
	fi; \
	echo "PASS: call-site inference proves word and quotation parameter types, with arithmetic gated on the lock"

aot-asm-name-check: build ## Verify AOT-emitted C carries `asm("...")` overrides so linker symbols show verbatim 1z names
	$(eval _bin := $(call mktemp_or_die,/tmp/1z-asm-name-XXXXXX))
	$(eval _stderr := $(call mktemp_or_die,/tmp/1z-asm-name-stderr-XXXXXX))
	@trap 'rm -f $(_bin) $(_stderr)' EXIT; \
	./$(ZIG_PREFIX)/bin/1z build --save-temps -o $(_bin) tests/aot/aot_asm_names.1z 2>$(_stderr); \
	saved=$$(grep -m1 '^Saved: ' $(_stderr) | sed 's/^Saved: //'); \
	if [ -z "$$saved" ]; then \
		echo "FAIL: build did not report a saved C file (missing --save-temps output)"; \
		cat $(_stderr); exit 1; \
	fi; \
	trap "rm -f $(_bin) $(_stderr) $$saved" EXIT; \
	if ! grep -qE 'int32_t onez_w_parse_json_Q\(uintptr_t jit_ctx\) asm\("parse-json\?"\);' "$$saved"; then \
		echo "FAIL: missing asm-name clause for user-defined word 'parse-json?'"; \
		grep -E '^int32_t onez_w_.* asm\(' "$$saved" || true; exit 1; \
	fi; \
	if ! grep -qE 'int32_t onez_w__Gfoo\(uintptr_t jit_ctx\) asm\(">foo"\);' "$$saved"; then \
		echo "FAIL: missing asm-name clause for user-defined word '>foo'"; \
		grep -E '^int32_t onez_w_.* asm\(' "$$saved" || true; exit 1; \
	fi; \
	if ! grep -qE 'int32_t onez_w_print_line\(uintptr_t jit_ctx\) asm\("print-line"\);' "$$saved"; then \
		echo "FAIL: missing asm-name clause for prelude word 'print-line'"; \
		grep -E '^int32_t onez_w_.* asm\(' "$$saved" || true; exit 1; \
	fi; \
	if ! grep -qE 'int32_t onez_q_[0-9]+\(uintptr_t jit_ctx\) asm\("pick-quot/quot@21:3"\);' "$$saved"; then \
		echo "FAIL: missing asm-name for compiled quotation pick-quot/quot@21:3"; \
		grep -E '^int32_t onez_q_.* asm\(' "$$saved" || true; exit 1; \
	fi; \
	if ! grep -qE 'int32_t onez_q_[0-9]+\(uintptr_t jit_ctx\) asm\("pick-quot/quot@22:3"\);' "$$saved"; then \
		echo "FAIL: missing asm-name for compiled quotation pick-quot/quot@22:3"; \
		grep -E '^int32_t onez_q_.* asm\(' "$$saved" || true; exit 1; \
	fi; \
	if ! grep -qE 'int32_t onez_q_[0-9]+\(uintptr_t jit_ctx\) asm\("flip/quot@29:18"\);' "$$saved"; then \
		echo "FAIL: missing asm-name for compiled quotation flip/quot@29:18 (same-line sibling)"; \
		grep -E '^int32_t onez_q_.* asm\(' "$$saved" || true; exit 1; \
	fi; \
	if ! grep -qE 'int32_t onez_q_[0-9]+\(uintptr_t jit_ctx\) asm\("flip/quot@29:38"\);' "$$saved"; then \
		echo "FAIL: missing asm-name for compiled quotation flip/quot@29:38 (same-line sibling)"; \
		grep -E '^int32_t onez_q_.* asm\(' "$$saved" || true; exit 1; \
	fi; \
	if ! grep -qE 'int32_t onez_w_serial_G_G\(uintptr_t jit_ctx\) asm\("person/serial>>"\);' "$$saved"; then \
		echo "FAIL: missing asm-name clause for struct field accessor 'person/serial>>'"; \
		grep -E '^int32_t onez_w_.* asm\(' "$$saved" || true; exit 1; \
	fi; \
	if ! grep -qE 'int32_t onez_w_status_Q\(uintptr_t jit_ctx\) asm\("status/status\?"\);' "$$saved"; then \
		echo "FAIL: missing asm-name clause for enum aggregate predicate 'status/status?'"; \
		grep -E '^int32_t onez_w_.* asm\(' "$$saved" || true; exit 1; \
	fi; \
	if ! grep -qE 'int32_t onez_w_fixtures_Daot_asm_names_mod_O1z_Dtagged_probe\(uintptr_t jit_ctx\) asm\("fixtures/aot_asm_names_mod\.1z/tagged-probe"\);' "$$saved"; then \
		echo "FAIL: missing module-qualified identifier and asm-name for module word 'tagged-probe'"; \
		grep -E '^int32_t onez_w_.* asm\(' "$$saved" || true; exit 1; \
	fi; \
	if ! nm $(_bin) | grep -qE ' T parse-json\?$$'; then \
		echo "FAIL: nm did not report 'parse-json?' as a linker symbol"; \
		nm $(_bin) | grep -E ' T (parse-json|>foo|print-line)' || true; exit 1; \
	fi; \
	if ! nm $(_bin) | grep -qE ' T >foo$$'; then \
		echo "FAIL: nm did not report '>foo' as a linker symbol"; \
		nm $(_bin) | grep -E ' T (parse-json|>foo|print-line)' || true; exit 1; \
	fi; \
	if ! nm $(_bin) | grep -qE ' T print-line$$'; then \
		echo "FAIL: nm did not report 'print-line' as a linker symbol (prelude)"; \
		nm $(_bin) | grep -E ' T (parse-json|>foo|print-line)' || true; exit 1; \
	fi; \
	: 'ELF reserves @ for symbol versioning and strips the @line:col suffix, collapsing sibling quotations onto one name. Mach-O keeps it. See docs/guides/aot-symbols.md.'; \
	if ! nm $(_bin) | grep -qE ' T pick-quot/quot(@21:3)?$$'; then \
		echo "FAIL: nm did not report 'pick-quot/quot@21:3' as a linker symbol"; \
		nm $(_bin) | grep -E ' T (pick-quot|flip)/quot' || true; exit 1; \
	fi; \
	if ! nm $(_bin) | grep -qE ' T flip/quot(@29:38)?$$'; then \
		echo "FAIL: nm did not report 'flip/quot@29:38' as a linker symbol"; \
		nm $(_bin) | grep -E ' T (pick-quot|flip)/quot' || true; exit 1; \
	fi; \
	if ! nm $(_bin) | grep -qE ' T person/serial>>$$'; then \
		echo "FAIL: nm did not report 'person/serial>>' as a linker symbol (struct field accessor)"; \
		nm $(_bin) | grep -E ' T (person|status)/' || true; exit 1; \
	fi; \
	if ! nm $(_bin) | grep -qE ' T status/status\?$$'; then \
		echo "FAIL: nm did not report 'status/status?' as a linker symbol (enum aggregate predicate)"; \
		nm $(_bin) | grep -E ' T (person|status)/' || true; exit 1; \
	fi; \
	if ! nm $(_bin) | grep -qE ' T fixtures/aot_asm_names_mod\.1z/tagged-probe$$'; then \
		echo "FAIL: nm did not report 'fixtures/aot_asm_names_mod.1z/tagged-probe' as a linker symbol (module word)"; \
		nm $(_bin) | grep -E ' T .*tagged-probe' || true; exit 1; \
	fi; \
	echo "PASS: AOT-emitted C carries asm-name overrides for user words, prelude words, compiled quotations, generated words, and module words; nm shows verbatim symbols"

aot-string-literal-direct-check: build ## Verify AOT string literals are constructed inline with no jitPushString trampoline or allocation
	$(eval _bin := $(call mktemp_or_die,/tmp/1z-string-literal-XXXXXX))
	$(eval _stderr := $(call mktemp_or_die,/tmp/1z-string-literal-stderr-XXXXXX))
	@trap 'rm -f $(_bin) $(_stderr)' EXIT; \
	./$(ZIG_PREFIX)/bin/1z build --save-temps -o $(_bin) tests/aot/aot_string_literal_direct.1z 2>$(_stderr); \
	saved=$$(grep -m1 '^Saved: ' $(_stderr) | sed 's/^Saved: //'); \
	if [ -z "$$saved" ]; then \
		echo "FAIL: build did not report a saved C file (missing --save-temps output)"; \
		cat $(_stderr); exit 1; \
	fi; \
	trap "rm -f $(_bin) $(_stderr) $$saved" EXIT; \
	if ! grep -qE '\*\(\(uintptr_t\*\)d_[0-9]+\) = \(uintptr_t\)onez_lit_[0-9]+;' "$$saved"; then \
		echo "FAIL: emitted C does not construct a string literal slice pointer inline"; \
		grep -E 'onez_lit_[0-9]+;' "$$saved" || true; exit 1; \
	fi; \
	if grep -E 'onez_push_string\(' "$$saved" | grep -vq '^static int32_t onez_push_string'; then \
		echo "FAIL: emitted C still calls the onez_push_string trampoline for a string literal"; \
		grep -E 'onez_push_string\(' "$$saved" || true; exit 1; \
	fi; \
	echo "PASS: AOT string literals are constructed inline via ValueLayout offsets with no jitPushString trampoline"

aot-symbol-literal-direct-check: build ## Verify AOT symbol literals are constructed inline with no jitPushSymbol trampoline or allocation
	$(eval _bin := $(call mktemp_or_die,/tmp/1z-symbol-literal-XXXXXX))
	$(eval _stderr := $(call mktemp_or_die,/tmp/1z-symbol-literal-stderr-XXXXXX))
	@trap 'rm -f $(_bin) $(_stderr)' EXIT; \
	./$(ZIG_PREFIX)/bin/1z build --save-temps -o $(_bin) tests/aot/aot_symbol_literal_direct.1z 2>$(_stderr); \
	saved=$$(grep -m1 '^Saved: ' $(_stderr) | sed 's/^Saved: //'); \
	if [ -z "$$saved" ]; then \
		echo "FAIL: build did not report a saved C file (missing --save-temps output)"; \
		cat $(_stderr); exit 1; \
	fi; \
	trap "rm -f $(_bin) $(_stderr) $$saved" EXIT; \
	if ! grep -qE '\*\(\(uintptr_t\*\)d_[0-9]+\) = \(uintptr_t\)onez_lit_[0-9]+;' "$$saved"; then \
		echo "FAIL: emitted C does not construct a symbol literal slice pointer inline"; \
		grep -E 'onez_lit_[0-9]+;' "$$saved" || true; exit 1; \
	fi; \
	if grep -E 'onez_push_symbol\(' "$$saved" | grep -vq '^static int32_t onez_push_symbol'; then \
		echo "FAIL: emitted C still calls the onez_push_symbol trampoline for a symbol literal"; \
		grep -E 'onez_push_symbol\(' "$$saved" || true; exit 1; \
	fi; \
	echo "PASS: AOT symbol literals are constructed inline via ValueLayout offsets with no jitPushSymbol trampoline"

aot-symbol-verify: build ## Verify nm + samply + perf consume verbatim 1z names from AOT binaries
	$(eval _bin := $(call mktemp_or_die,/tmp/1z-symbol-verify-XXXXXX))
	$(eval _samply_profile := $(call mktemp_or_die,/tmp/1z-symbol-verify-samply-XXXXXX).json.gz)
	$(eval _samply_log := $(call mktemp_or_die,/tmp/1z-symbol-verify-samply-log-XXXXXX))
	$(eval _perf_data := $(call mktemp_or_die,/tmp/1z-symbol-verify-perf-XXXXXX))
	$(eval _perf_report := $(call mktemp_or_die,/tmp/1z-symbol-verify-perf-report-XXXXXX))
	@trap 'rm -f $(_bin) $(_samply_profile) $(_samply_profile).syms.json $(_samply_log) $(_perf_data) $(_perf_report)' EXIT; \
	./$(ZIG_PREFIX)/bin/1z build -o $(_bin) tests/aot/aot_symbol_verify_workload.1z > /dev/null 2>&1; \
	echo "--- nm ---"; \
	for name in 'parse-json?' '>foo' 'pick-quot'; do \
		if nm $(_bin) | awk -v n="$$name" '$$2=="T" && $$3==n {found=1} END {exit !found}'; then \
			echo "PASS nm: $$name present"; \
		else \
			echo "FAIL nm: $$name missing from symbol table"; exit 1; \
		fi; \
	done; \
	if nm $(_bin) | awk '$$2=="T" && $$3 ~ /\/quot@[0-9]+:[0-9]+$$/ {found=1} END {exit !found}'; then \
		echo "PASS nm: compiled-quotation /quot@<line>:<col> symbols preserved (Mach-O)"; \
	elif nm $(_bin) | awk '$$2=="T" && $$3 ~ /\/quot$$/ {found=1} END {exit !found}'; then \
		echo "NOTE nm: compiled-quotation symbols collapsed to bare /quot (ELF strips @<line>:<col> as version syntax)"; \
	else \
		echo "FAIL nm: no compiled-quotation symbols visible at all"; exit 1; \
	fi; \
	echo "--- samply ---"; \
	if command -v samply > /dev/null 2>&1; then \
		if samply record --unstable-presymbolicate --save-only --no-open -o $(_samply_profile) -- $(_bin) > $(_samply_log) 2>&1; then \
			syms="$(_samply_profile).syms.json"; \
			if [ ! -f "$$syms" ]; then \
				echo "FAIL samply: --unstable-presymbolicate did not emit $$syms"; \
				ls -lh $(_samply_profile)* || true; exit 1; \
			fi; \
			for name in 'parse-json?' '>foo' 'pick-quot'; do \
				if grep -qF "\"$$name\"" "$$syms"; then \
					echo "PASS samply: $$name present in syms sidecar"; \
				else \
					echo "FAIL samply: $$name missing from syms sidecar"; \
					grep -oE '"[A-Za-z>?_/<@:.0-9-]{4,40}"' "$$syms" | sort -u | head -20; \
					exit 1; \
				fi; \
			done; \
		else \
			rc=$$?; \
			echo "SKIP samply: record exited $$rc (likely missing entitlement on macOS or perf_event_paranoid on Linux)"; \
			tail -20 $(_samply_log) | sed 's/^/  /'; \
		fi; \
	else \
		echo "SKIP samply: not installed"; \
	fi; \
	echo "--- perf ---"; \
	if command -v perf > /dev/null 2>&1; then \
		if perf record -F 99 -g -o $(_perf_data) -- $(_bin) > /dev/null 2>&1; then \
			perf report --stdio --no-children -i $(_perf_data) > $(_perf_report) 2>&1; \
			for name in 'parse-json?' '>foo'; do \
				if grep -qF "$$name" $(_perf_report); then \
					echo "PASS perf: $$name present in report"; \
				else \
					echo "FAIL perf: $$name missing from report"; \
					head -50 $(_perf_report) | sed 's/^/  /'; exit 1; \
				fi; \
			done; \
		else \
			echo "SKIP perf: record failed (likely perf_event_paranoid restricts perf_event_open under Docker)"; \
		fi; \
	else \
		echo "SKIP perf: not installed (Linux-only)"; \
	fi; \
	echo "PASS: aot-symbol-verify"

aot-symbol-verify-linux: ## Run aot-symbol-verify inside the project's Debian Docker image
	docker build --build-arg BASE_IMAGE=gcr.io/$(GCP_PROJECT_ID)/zag:v0.15.2.1 --tag 1z-build:local .
	docker run --rm \
	    --security-opt seccomp=unconfined \
	    --cap-add SYS_ADMIN \
	    --volume $(CURDIR):/workspace \
	    --workdir /workspace \
	    --user 0:0 \
	    1z-build:local \
	    bash -c 'echo 1 > /proc/sys/kernel/perf_event_paranoid 2>/dev/null || true; make build && make aot-symbol-verify'

# Words in tests/benchmark/jit_symbol_verify_workload.1z that jit-symbol-verify looks for.
JIT_VERIFY_WORDS := jit-verify-inner jit-verify-outer jit-verify-sum

# samply must launch 1z itself. A launch through make or /bin/sh strips DYLD_INSERT_LIBRARIES, which
# is how samply finds the jitdump on macOS.
jit-symbol-verify: build ## Verify samply names JIT-compiled words from the jitdump (SKIP without samply)
	$(eval _dir := $(call mktemp_or_die,/tmp/1z-jit-symbol-verify-XXXXXX))
	@trap 'rm -rf $(_dir)' EXIT; \
	rm -f $(_dir); mkdir -p $(_dir); \
	if ! command -v samply > /dev/null 2>&1; then \
		echo "SKIP samply: not installed"; exit 0; \
	fi; \
	echo "--- samply (jitdump) ---"; \
	samply record --save-only --no-open -o $(_dir)/with.json.gz -- ./$(ZIG_PREFIX)/bin/1z run --compile=eager --jitdump-dir=$(_dir) tests/benchmark/jit_symbol_verify_workload.1z > $(_dir)/with.log 2>&1; rc=$$?; \
	if [ $$rc -ne 0 ]; then \
		if grep -qiE 'samply setup|task_for_pid|entitle|codesign|not permitted|permission denied|perf_event' $(_dir)/with.log; then \
			echo "SKIP samply: record exited $$rc on a permission problem; try samply setup"; \
			tail -20 $(_dir)/with.log | sed 's/^/  /'; exit 0; \
		fi; \
		echo "FAIL samply: record exited $$rc; samply passes on the exit status of 1z itself"; \
		tail -20 $(_dir)/with.log | sed 's/^/  /'; exit 1; \
	fi; \
	python3 -I scripts/jit-symbol-profile-check.py $(_dir)/with.json.gz $(JIT_VERIFY_WORDS) || exit 1; \
	echo "--- samply (no jitdump, control) ---"; \
	if ! samply record --save-only --no-open -o $(_dir)/without.json.gz -- ./$(ZIG_PREFIX)/bin/1z run --compile=eager tests/benchmark/jit_symbol_verify_workload.1z > $(_dir)/without.log 2>&1; then \
		echo "FAIL control: record failed"; tail -20 $(_dir)/without.log | sed 's/^/  /'; exit 1; \
	fi; \
	python3 -I scripts/jit-symbol-profile-check.py $(_dir)/without.json.gz $(JIT_VERIFY_WORDS) > /dev/null 2>&1; rc=$$?; \
	if [ $$rc -eq 0 ]; then \
		echo "FAIL control: the words are named without a jitdump, so the check proves nothing"; exit 1; \
	elif [ $$rc -ne 1 ]; then \
		echo "FAIL control: the profile could not be read (status $$rc)"; exit 1; \
	fi; \
	echo "PASS control: the words are anonymous without a jitdump"; \
	echo "PASS: jit-symbol-verify"

jit-symbol-verify-linux: ## Run jit-symbol-verify and the perf inject path inside the project's Debian Docker image
	docker build --build-arg BASE_IMAGE=gcr.io/$(GCP_PROJECT_ID)/zag:v0.15.2.1 --tag 1z-build:local .
	docker run --rm \
	    --security-opt seccomp=unconfined \
	    --cap-add SYS_ADMIN \
	    --volume $(CURDIR):/workspace \
	    --workdir /workspace \
	    --user 0:0 \
	    1z-build:local \
	    bash -c 'echo 1 > /proc/sys/kernel/perf_event_paranoid 2>/dev/null || true; make build && make jit-symbol-verify && make jit-symbol-verify-perf'

jit-symbol-verify-perf: build ## Verify perf inject --jit names JIT-compiled words (Linux, needs perf)
	$(eval _dir := $(call mktemp_or_die,/tmp/1z-jit-symbol-perf-XXXXXX))
	@trap 'rm -rf $(_dir)' EXIT; \
	rm -f $(_dir); mkdir -p $(_dir); \
	if ! command -v perf > /dev/null 2>&1; then \
		echo "SKIP perf: not installed (Linux-only)"; exit 0; \
	fi; \
	if ! perf record -k 1 -F 99 -g -o $(_dir)/perf.data -- ./$(ZIG_PREFIX)/bin/1z run --compile=eager --jitdump-dir=$(_dir) tests/benchmark/jit_symbol_verify_workload.1z > /dev/null 2>&1; then \
		echo "SKIP perf: record failed (likely perf_event_paranoid restricts perf_event_open under Docker)"; exit 0; \
	fi; \
	perf inject --jit -i $(_dir)/perf.data -o $(_dir)/perf.jitted.data > /dev/null 2>&1 || { echo "FAIL perf: inject --jit failed"; exit 1; }; \
	perf report --stdio --no-children -i $(_dir)/perf.jitted.data > $(_dir)/report.txt 2>&1; \
	for name in $(JIT_VERIFY_WORDS); do \
		if grep -qF "$$name" $(_dir)/report.txt; then \
			echo "PASS perf: $$name present in report"; \
		else \
			echo "FAIL perf: $$name missing from report"; head -50 $(_dir)/report.txt | sed 's/^/  /'; exit 1; \
		fi; \
	done; \
	echo "PASS: jit-symbol-verify-perf"

aot-interpreter-strip-check: build ## Verify linker GC strips the prelude loader from interpreter-free AOT binaries
	$(eval _free_bin := $(call mktemp_or_die,/tmp/1z-strip-check-free-XXXXXX))
	$(eval _linked_bin := $(call mktemp_or_die,/tmp/1z-strip-check-linked-XXXXXX))
	@trap 'rm -f $(_free_bin) $(_linked_bin)' EXIT; \
	./$(ZIG_PREFIX)/bin/1z build --interpreter-fallback=false --lock-interpreter-setting -o $(_free_bin) tests/aot/interpreter_free_lock_explicit.1z && \
	./$(ZIG_PREFIX)/bin/1z build --interpreter-fallback=true -o $(_linked_bin) tests/aot/interpreter_free_lock_explicit.1z && \
	: 'Mach-O prefixes exported symbols with an underscore and ELF does not, so match both.'; \
	if nm $(_free_bin) | grep -qE '(^| )_?onez_load_prelude$$'; then \
		echo "FAIL: interpreter-free binary still contains onez_load_prelude (linker GC did not strip)"; exit 1; \
	fi; \
	if ! nm $(_linked_bin) | grep -qE '(^| )_?onez_load_prelude$$'; then \
		echo "FAIL: interpreter-linked binary missing onez_load_prelude (build is broken or codegen mis-routed)"; exit 1; \
	fi; \
	: 'GNU stat -f reports filesystem status and exits 0, so ask for the GNU size format first and fall back to the BSD one.'; \
	free_size=$$(stat -c %s $(_free_bin) 2>/dev/null || stat -f %z $(_free_bin)); \
	linked_size=$$(stat -c %s $(_linked_bin) 2>/dev/null || stat -f %z $(_linked_bin)); \
	echo "PASS: _onez_load_prelude absent from interpreter-free, present in interpreter-linked"; \
	echo "      interpreter-free size:   $$free_size bytes"; \
	echo "      interpreter-linked size: $$linked_size bytes"; \
	echo "      delta:                   $$((linked_size - free_size)) bytes"; \
	free_inspect=$$(./$(ZIG_PREFIX)/bin/1z inspect $(_free_bin)); \
	linked_inspect=$$(./$(ZIG_PREFIX)/bin/1z inspect $(_linked_bin)); \
	if ! echo "$$free_inspect" | grep -q '^interpreter: linked=no, fallback=false, locked=yes$$'; then \
		echo "FAIL: 1z inspect on free binary did not report linked=no with fallback=false, locked=yes:"; \
		echo "$$free_inspect"; exit 1; \
	fi; \
	if ! echo "$$linked_inspect" | grep -q '^interpreter: linked=yes, fallback=true, locked=no$$'; then \
		echo "FAIL: 1z inspect on linked binary did not report linked=yes with fallback=true, locked=no:"; \
		echo "$$linked_inspect"; exit 1; \
	fi; \
	for required in '^1z-version: ' '^prelude-hash: '; do \
		if ! echo "$$free_inspect" | grep -q "$$required"; then \
			echo "FAIL: 1z inspect on free binary missing required row matching $$required"; \
			echo "$$free_inspect"; exit 1; \
		fi; \
		if ! echo "$$linked_inspect" | grep -q "$$required"; then \
			echo "FAIL: 1z inspect on linked binary missing required row matching $$required"; \
			echo "$$linked_inspect"; exit 1; \
		fi; \
	done; \
	echo "PASS: 1z inspect reports linked=no for interpreter-free, linked=yes for interpreter-linked"

bail-stats: build ## AOT-compile a file and run it with bail stats on (FILE=)
	$(eval _aot_tmp := $(call mktemp_or_die,/tmp/1z-bail-stats-XXXXXX))
	@trap 'rm -f $(_aot_tmp)' EXIT; \
	timeout $(AOT_TIMEOUT) ./$(ZIG_PREFIX)/bin/1z build $(FILE) -o $(_aot_tmp) && \
	chmod +x $(_aot_tmp) && \
	ONEZ_BAIL_STATS=1 timeout $(AOT_TIMEOUT) $(_aot_tmp)

bail-stats-hybrid: build ## Run a file under hybrid compilation with bail stats on (FILE=)
	./$(ZIG_PREFIX)/bin/1z run --compile=hybrid --bail-stats $(FILE)

ir-check: ## Verify ext/ir/ matches pinned upstream plus patches/
	./ext/ir/check-local-patches.sh

ir-check-upstream: ## Also report whether ext/ir/ patches still apply at upstream HEAD
	CHECK_UPSTREAM_HEAD=1 ./ext/ir/check-local-patches.sh

ir-vendor: ## Re-vendor ext/ir/ (set IR_COMMIT=<sha> to bump the pin)
	IR_COMMIT=$(IR_COMMIT) ./ext/ir/vendor.sh

lua-vendor: ## Re-vendor ext/lua/ (set LUA_VERSION and LUA_SHA256 to bump the pin)
	./ext/lua/vendor.sh

font8x8-vendor: ## Re-vendor ext/font8x8/ (set FONT8X8_COMMIT and FONT8X8_SHA256 to bump the pin)
	./ext/font8x8/vendor.sh

lsp-test: ## Run LSP server tests
	timeout $(TARGET_TIMEOUT) $(ZIG) build lsp-test --prefix $(ZIG_PREFIX) $(ZIG_JOBS_ARG) -Dtest-case-timeout=$(TEST_CASE_TIMEOUT) $(TEST_FILTER_ARG)

tree-sitter-test: ## Run tree-sitter grammar tests for contrib/tree-sitter/
	cd contrib/tree-sitter && npm test

contrib: tree-sitter-test ## Run all non-Zig contrib tooling checks (tree-sitter, and future additions)

update-golden: update-integration-golden update-aot-golden update-lsp-golden update-fmt-golden ## Update all golden files

update-aot-golden: ## Update AOT test golden files
	timeout $(AOT_SUITE_TIMEOUT) $(ZIG) build update-aot-golden --prefix $(ZIG_PREFIX) $(ZIG_TEST_JOBS_ARG) $(TEST_FILTER_ARG)

update-lsp-golden: ## Update LSP test golden files
	timeout $(TARGET_TIMEOUT) $(ZIG) build update-lsp-golden --prefix $(ZIG_PREFIX) $(ZIG_JOBS_ARG) $(TEST_FILTER_ARG)

update-integration-golden: ## Update integration test golden files
	timeout $(SUITE_TIMEOUT) $(ZIG) build update-golden --prefix $(ZIG_PREFIX) $(ZIG_TEST_JOBS_ARG) $(TEST_FILTER_ARG)

update-fmt-golden: ## Update formatter test golden files
	timeout $(TARGET_TIMEOUT) $(ZIG) build update-fmt-golden --prefix $(ZIG_PREFIX) $(ZIG_JOBS_ARG) $(TEST_FILTER_ARG)

# The collision_*.1z build-cost drivers are AOT-built by benchmark-collision-build, never
# interpreted as benchmarks; the tcp+tls one dials sockets and cannot run standalone.
BENCHMARK_FILES := $(filter-out tests/benchmark/collision_% tests/benchmark/json_task_depth.1z,$(wildcard tests/benchmark/*.1z))

benchmark-fib: build ## Run fibonacci benchmark across all execution modes and record the sample
	@scripts/benchmark-fib.sh ./$(ZIG_PREFIX)/bin/1z tests/benchmark/fibonacci_simple.1z $(ZIG_PREFIX)/benchmark-fib-aot \
		> tests/benchmark/fibonacci_simple.sample
	@cat tests/benchmark/fibonacci_simple.sample

benchmark-quotation: build ## Run quotation sequence benchmark across all execution modes and record the sample
	@scripts/benchmark-quotation.sh ./$(ZIG_PREFIX)/bin/1z tests/benchmark/quotation_seq.1z $(ZIG_PREFIX)/benchmark-quotation-aot \
		> tests/benchmark/quotation_seq.sample
	@cat tests/benchmark/quotation_seq.sample

benchmark-quotation-bracket: build ## A/B what the transient lexical frame costs a flagged quotation body, per path and mode
	@scripts/benchmark-quotation-bracket.sh ./$(ZIG_PREFIX)/bin/1z $(ZIG_PREFIX) 7 \
		"splice|tests/benchmark/quotation_bracket_splice_bare.1z|tests/benchmark/quotation_bracket_splice_flagged.1z" \
		"per-element|tests/benchmark/quotation_bracket_each_bare.1z|tests/benchmark/quotation_bracket_each_flagged.1z" \
		> tests/benchmark/quotation_bracket.sample
	@cat tests/benchmark/quotation_bracket.sample

benchmark-scanner: build ## Run scanner vs direct benchmark across interpreter modes and record the sample
	@scripts/benchmark-scanner.sh ./$(ZIG_PREFIX)/bin/1z tests/benchmark/scanner_vs_direct.1z \
		> tests/benchmark/scanner_vs_direct.sample
	@cat tests/benchmark/scanner_vs_direct.sample

benchmark-word-resolution: build ## Run word-resolution benchmark across interpreter modes and record the sample
	@scripts/benchmark-word-resolution.sh ./$(ZIG_PREFIX)/bin/1z tests/benchmark/word_resolution.1z \
		> tests/benchmark/word_resolution.sample
	@cat tests/benchmark/word_resolution.sample

benchmark-interpreter-suite: release ## Record the interpreter-dispatch representative-suite baseline
	@scripts/benchmark-interpreter-suite.sh ./$(RELEASE_PREFIX)/bin/1z 7

# BASELINE is a 1z binary from another tree, usually a `git worktree` at the
# commit a change is being attributed against, built there with `make release`.
benchmark-ab: release ## Interleaved A/B of this tree against BASELINE=<path-to-1z>
	@test -n "$(BASELINE)" || { echo "usage: make benchmark-ab BASELINE=<path-to-1z>" >&2; exit 2; }
	@scripts/benchmark-ab.sh $(BASELINE) ./$(RELEASE_PREFIX)/bin/1z 7

benchmark-wall-ab: release ## Un-instrumented interleaved A/B of this tree against BASELINE=<path-to-1z>
	@test -n "$(BASELINE)" || { echo "usage: make benchmark-wall-ab BASELINE=<path-to-1z>" >&2; exit 2; }
	@scripts/benchmark-wall-ab.sh $(BASELINE) ./$(RELEASE_PREFIX)/bin/1z 7

benchmark-param-effects: release ## Record the annotated-quotation-parameter per-call cost table
	@scripts/benchmark-param-effects.sh ./$(RELEASE_PREFIX)/bin/1z 5 > tests/benchmark/param_effects.sample
	@cat tests/benchmark/param_effects.sample

benchmark-loop-paths: release ## Record the loop-combinator per-iteration cost table
	@scripts/benchmark-loop-paths.sh ./$(RELEASE_PREFIX)/bin/1z 5 > tests/benchmark/loop_paths.sample
	@cat tests/benchmark/loop_paths.sample

benchmark-param-inference: release ## Record the AOT freeze-time parameter-narrowing A/B on the Fibonacci repro
	@scripts/benchmark-param-inference.sh ./$(RELEASE_PREFIX)/bin/1z \
		tests/benchmark/param_inference_fib.1z tests/benchmark/param_inference_fib_startup.1z \
		$(ZIG_PREFIX) 7 > tests/benchmark/param_inference_fib.sample
	@cat tests/benchmark/param_inference_fib.sample

benchmark-protocol-dispatch: build ## Build and run the protocol-bounded dispatch benchmark under runtime-image AOT
	./$(ZIG_PREFIX)/bin/1z build --emit-runtime-image tests/benchmark/protocol_dispatch_aot.1z -o tests/benchmark/protocol_dispatch_aot.aot
	./tests/benchmark/protocol_dispatch_aot.aot > tests/benchmark/protocol_dispatch_aot.aot.sample

benchmark-lint: release ## Build the runtime-image AOT lint driver and time it against interpreted `1z lint`
	./$(RELEASE_PREFIX)/bin/1z build --emit-runtime-image tests/benchmark/lint_bench.1z -o tests/benchmark/lint_bench.aot
	@scripts/benchmark-lint.sh ./$(RELEASE_PREFIX)/bin/1z tests/benchmark/lint_bench.aot \
		tests/integration/combinators.1z lib/data/json.1z > tests/benchmark/lint_bench.sample
	@cat tests/benchmark/lint_bench.sample

benchmark-fmt: release ## Time the 1z formatter against the Zig formatter and record the sample
	@scripts/benchmark-fmt.sh ./$(RELEASE_PREFIX)/bin/1z \
		tests/formatting/def-align-basic.txt lib/strings.1z lib/formatter.1z src/prelude.1z @tree \
		> tests/benchmark/fmt_bench.sample
	@cat tests/benchmark/fmt_bench.sample

benchmark-fmt-profile: release ## Record the 1z formatter per-word time-attribution profile
	ONEZ_STDLIB=lib ./$(RELEASE_PREFIX)/bin/1z run --max-memory=4G --profile --profile-top=40 \
		tests/benchmark/fmt_bench.1z lib/strings.1z > tests/benchmark/fmt_bench.profile.sample
	@cat tests/benchmark/fmt_bench.profile.sample

benchmark-fmt-modes: release ## Time the 1z formatter interpreted, under both JIT modes, and out of both AOT classes
	@scripts/benchmark-fmt-modes.sh ./$(RELEASE_PREFIX)/bin/1z tests/benchmark/fmt_bench.1z \
		$(ZIG_PREFIX)/fmt_bench.aot lib/strings.1z lib/formatter.1z \
		> tests/benchmark/fmt_bench.modes.sample
	@cat tests/benchmark/fmt_bench.modes.sample

benchmark-local-binding: release ## Time a word that binds named locals interpreted, under both JIT modes, and out of both AOT classes
	@scripts/benchmark-local-binding.sh ./$(RELEASE_PREFIX)/bin/1z $(ZIG_PREFIX)/local_binding.aot \
		> tests/benchmark/local_binding.sample
	@cat tests/benchmark/local_binding.sample

benchmark-local-binding-sweep: build ## Record which lib/ words binding a named local compile to C, per AOT class
	@scripts/benchmark-local-binding-sweep.sh ./$(ZIG_PREFIX)/bin/1z $(ZIG_PREFIX)/local-binding-sweep \
		> tests/benchmark/local_binding_sweep.sample
	@cat tests/benchmark/local_binding_sweep.sample

benchmark-collision-build: release ## Record AOT build cost of the shipped stdlib collision pairs
	@scripts/benchmark-collision-build.sh ./$(RELEASE_PREFIX)/bin/1z > tests/benchmark/collision_build.sample
	@cat tests/benchmark/collision_build.sample

benchmark-retention: release ## Record the transient-value retention probe table
	@scripts/benchmark-retention-probes.sh ./$(RELEASE_PREFIX)/bin/1z 500000 > tests/benchmark/retention_probes.sample
	@cat tests/benchmark/retention_probes.sample

# BASELINE, when set, is a 1z binary without task stack growth, and adds its idle row for comparison.
benchmark-task-stack-residency: release ## Record task stack residency and mapping count, optionally against BASELINE=<path-to-1z>
	@scripts/benchmark-task-stack-residency.sh ./$(RELEASE_PREFIX)/bin/1z $(BASELINE) > tests/benchmark/task_stack_residency.sample
	@cat tests/benchmark/task_stack_residency.sample

# Checkout of the commit to compare against, with `make release` already run in it.
BASELINE_TREE ?=

.PHONY: benchmark-lsp-resident-set
benchmark-lsp-resident-set: release ## Compare language server resident set growth and latency of this tree against BASELINE_TREE=<checkout>
	@test -n "$(BASELINE_TREE)" || { echo "usage: make benchmark-lsp-resident-set BASELINE_TREE=<checkout>" >&2; exit 2; }
	@python3 scripts/benchmark-lsp-resident-set.py \
		baseline=$(BASELINE_TREE)/$(RELEASE_PREFIX)/bin/1z-lsp:$(BASELINE_TREE)/lib \
		candidate=$(RELEASE_PREFIX)/bin/1z-lsp:lib

.PHONY: benchmark-check-latency
benchmark-check-latency: release ## Compare onez_check latency of this tree against BASELINE_TREE=<checkout>, which needs a prior `make release`
	@test -n "$(BASELINE_TREE)" || { echo "usage: make benchmark-check-latency BASELINE_TREE=<checkout>" >&2; exit 2; }
	$(ZIG) cc -O2 -o $(ZIG_PREFIX)/check_latency_baseline tests/benchmark/check_latency.c -I$(BASELINE_TREE)/include $(BASELINE_TREE)/$(RELEASE_PREFIX)/clib/lib1z.a $(if $(MACOS_SDK),-L$(MACOS_SDK)/usr/lib) -lffi
	$(ZIG) cc -O2 -o $(ZIG_PREFIX)/check_latency_candidate tests/benchmark/check_latency.c -Iinclude $(RELEASE_PREFIX)/clib/lib1z.a $(if $(MACOS_SDK),-L$(MACOS_SDK)/usr/lib) -lffi
	@echo "baseline"
	@./$(ZIG_PREFIX)/check_latency_baseline $(BASELINE_TREE)/lib
	@echo "candidate"
	@./$(ZIG_PREFIX)/check_latency_candidate lib

benchmark-task-shapes: release ## Record the task-shape body-entry samples: first-visit cost and its steady-state control
	@scripts/benchmark-task-shape.sh ./$(RELEASE_PREFIX)/bin/1z 7 \
		tests/benchmark/task_body_entry.1z auto 1 > tests/benchmark/task_body_entry.sample
	@scripts/benchmark-task-shape.sh ./$(RELEASE_PREFIX)/bin/1z 7 \
		tests/benchmark/combinator_contention.1z auto > tests/benchmark/combinator_contention.sample
	@cat tests/benchmark/task_body_entry.sample
	@cat tests/benchmark/combinator_contention.sample

benchmark-tokenize: release ## Run the tokenizer scaling benchmark and record the linearity sample
	./$(RELEASE_PREFIX)/bin/1z run --max-memory=2G tests/benchmark/bench_tokenize_scaling.1z > tests/benchmark/bench_tokenize_scaling.sample
	@cat tests/benchmark/bench_tokenize_scaling.sample

benchmark-data-structures: release ## Run the data-structure benchmark, including the cons-list/bst scaling sweep, and record the sample
	./$(RELEASE_PREFIX)/bin/1z run tests/benchmark/data_structures.1z > tests/benchmark/data_structures.sample
	@cat tests/benchmark/data_structures.sample

benchmark-route-lookup: release ## Run the route-table lookup sweep against prefix-match and record the sample
	./$(RELEASE_PREFIX)/bin/1z run tests/benchmark/route_lookup.1z > tests/benchmark/route_lookup.sample
	@cat tests/benchmark/route_lookup.sample

benchmark-packed: release ## Run the packed-array iterator/#map scaling benchmark and record the sample
	./$(RELEASE_PREFIX)/bin/1z run tests/benchmark/packed_map.1z > tests/benchmark/packed_map.sample
	@cat tests/benchmark/packed_map.sample

# --compile=off matches the wasm tier, which is the only path the browser game platform runs on.
benchmark-game-draw: release ## Run the game drawing path benchmark and record its sample and per-word profile
	./$(RELEASE_PREFIX)/bin/1z run --compile=off tests/benchmark/game_draw.1z > tests/benchmark/game_draw.sample
	./$(RELEASE_PREFIX)/bin/1z run --compile=off --max-memory=2G --profile --profile-top=40 tests/benchmark/game_draw.1z > tests/benchmark/game_draw.profile.sample
	@cat tests/benchmark/game_draw.sample
	@cat tests/benchmark/game_draw.profile.sample

benchmark-tokenize-alloc: release ## Record the tokenizer per-token cost and allocation-attribution baseline
	./$(RELEASE_PREFIX)/bin/1z run --benchmark --compile=off tests/benchmark/bench_tokenize_alloc.1z > tests/benchmark/bench_tokenize_alloc.sample
	./$(RELEASE_PREFIX)/bin/1z run --benchmark=verbose --compile=off tests/benchmark/bench_tokenize_alloc.1z > tests/benchmark/bench_tokenize_alloc.benchmark.sample
	@cat tests/benchmark/bench_tokenize_alloc.sample

benchmark-char-interning: release ## Record the single-character string interning allocation comparison
	./$(RELEASE_PREFIX)/bin/1z run --benchmark --compile=off tests/benchmark/bench_char_interning.1z > tests/benchmark/bench_char_interning.sample
	@cat tests/benchmark/bench_char_interning.sample

benchmark-tokenize-profile: release ## Record the tokenizer per-word time-attribution profile
	./$(RELEASE_PREFIX)/bin/1z run --max-memory=2G --profile tests/benchmark/bench_tokenize_profile.1z > tests/benchmark/bench_tokenize_profile.profile.sample
	@cat tests/benchmark/bench_tokenize_profile.profile.sample

benchmark-expr: build ## Run the hosted expression pipeline benchmark and record the sample
	./$(ZIG_PREFIX)/bin/1z run tests/benchmark/expr_pipeline.1z > tests/benchmark/expr_pipeline.sample
	@cat tests/benchmark/expr_pipeline.sample

benchmark-fn: build ## Run the hosted function-definition benchmark and record the sample
	./$(ZIG_PREFIX)/bin/1z run tests/benchmark/fn_pipeline.1z > tests/benchmark/fn_pipeline.sample
	@cat tests/benchmark/fn_pipeline.sample

benchmark-stmt: build ## Run the hosted statement benchmark and record the sample
	./$(ZIG_PREFIX)/bin/1z run tests/benchmark/stmt_pipeline.1z > tests/benchmark/stmt_pipeline.sample
	@cat tests/benchmark/stmt_pipeline.sample

# NOTE(ripta): The focused split-based, index-based, flat (struct-free), and `while`-driven harnesses
#              build successfully with `--emit-runtime-image`. Their AOT runtime currently errors at
#              the first benchmark-auto call because run-benchmarks does not preserve stack state
#              across make-benchmark-report under `jitInterpretedCall`, so the `.aot.sample` captures
#              fall back to whatever stdout the binary emits before erroring (typically just the
#              timing header). The parent benchmark file additionally crashes at runtime under the
#              embedded runtime-image, so the parent build stays build-only.
benchmark-ffi-gen-filter: build ## Capture interpreter profiles and AOT timings for the ffi-gen filter variants on toy.h
	./$(ZIG_PREFIX)/bin/1z run --max-memory=2G --profile tests/benchmark/ffi_gen_filter_baseline.1z \
		> tests/benchmark/ffi_gen_filter_baseline.profile.sample
	./$(ZIG_PREFIX)/bin/1z run --max-memory=2G --profile tests/benchmark/ffi_gen_filter_index.1z \
		> tests/benchmark/ffi_gen_filter_index.profile.sample
	./$(ZIG_PREFIX)/bin/1z run --max-memory=2G --profile tests/benchmark/ffi_gen_filter_flat.1z \
		> tests/benchmark/ffi_gen_filter_flat.profile.sample
	./$(ZIG_PREFIX)/bin/1z run --max-memory=2G --profile tests/benchmark/ffi_gen_filter_while.1z \
		> tests/benchmark/ffi_gen_filter_while.profile.sample
	./$(ZIG_PREFIX)/bin/1z build --emit-runtime-image tests/benchmark/ffi_gen_filter_baseline.1z -o tests/benchmark/ffi_gen_filter_baseline.aot
	./$(ZIG_PREFIX)/bin/1z build --emit-runtime-image tests/benchmark/ffi_gen_filter_index.1z -o tests/benchmark/ffi_gen_filter_index.aot
	./$(ZIG_PREFIX)/bin/1z build --emit-runtime-image tests/benchmark/ffi_gen_filter_flat.1z -o tests/benchmark/ffi_gen_filter_flat.aot
	./$(ZIG_PREFIX)/bin/1z build --emit-runtime-image tests/benchmark/ffi_gen_filter_while.1z -o tests/benchmark/ffi_gen_filter_while.aot
	./$(ZIG_PREFIX)/bin/1z build --emit-runtime-image tests/benchmark/ffi_gen_filter.1z -o tests/benchmark/ffi_gen_filter.aot
	-./tests/benchmark/ffi_gen_filter_baseline.aot > tests/benchmark/ffi_gen_filter_baseline.aot.sample
	-./tests/benchmark/ffi_gen_filter_index.aot > tests/benchmark/ffi_gen_filter_index.aot.sample
	-./tests/benchmark/ffi_gen_filter_flat.aot > tests/benchmark/ffi_gen_filter_flat.aot.sample
	-./tests/benchmark/ffi_gen_filter_while.aot > tests/benchmark/ffi_gen_filter_while.aot.sample

benchmark: build ## Run benchmarks
	@for f in $(BENCHMARK_FILES); do echo "--- $$f ---"; ./$(ZIG_PREFIX)/bin/1z "$$f"; echo; done

PROFILE_FILES := $(wildcard tests/profiles/*.1z)

profiles: build ## Run profile sample workloads and refresh their .sample files
	@for f in $(PROFILE_FILES); do \
		echo "--- $$f ---"; \
		./$(ZIG_PREFIX)/bin/1z run --profile "$$f" > "$${f%.1z}.sample"; \
	done

build-example: build ## Build the C embedding example
	$(ZIG) cc -o $(ZIG_PREFIX)/embed examples/embed.c -Iinclude $(ZIG_PREFIX)/clib/lib1z.a $(if $(MACOS_SDK),-L$(MACOS_SDK)/usr/lib) -lffi

freestanding-build: ## Compile-check the freestanding capi library for riscv64
	@echo "Building lib1z.a for riscv64-freestanding-none..."
	$(ZIG) build --prefix $(ZIG_PREFIX)/freestanding-riscv64 -Dtarget=riscv64-freestanding-none --verbose install
	@if [ ! -f $(ZIG_PREFIX)/freestanding-riscv64/clib/lib1z.a ]; then \
		echo "FAIL: lib1z.a was not produced"; \
		exit 1; \
	fi
	@echo "Checking for banned host symbols..."
	@banned=$$(nm -u $(ZIG_PREFIX)/freestanding-riscv64/clib/lib1z.a 2>/dev/null | grep -E '(kqueue|epoll_create1|clock_gettime|dlopen|dlsym|getenv|selfExeDirPath)' || true); \
	if [ -n "$$banned" ]; then \
		echo "FAIL: freestanding lib1z.a references host-only symbols:"; \
		echo "$$banned"; \
		exit 1; \
	fi
	@echo "PASS: lib1z.a built for riscv64-freestanding-none with no host-only symbol references"

wasm-freestanding-build: ## Compile-check the wasm capi library for wasm32-freestanding
	@echo "Building lib1z.a for wasm32-freestanding..."
	$(ZIG) build --prefix $(ZIG_PREFIX)/wasm-freestanding -Dtarget=wasm32-freestanding -Dembed-stdlib=true --verbose install
	@if [ ! -f $(ZIG_PREFIX)/wasm-freestanding/clib/lib1z.a ]; then \
		echo "FAIL: lib1z.a was not produced"; \
		exit 1; \
	fi
	@echo "PASS: lib1z.a built for wasm32-freestanding"

wasm: ## Build the wasm32-freestanding browser module and copy it into examples/wasm-repl/, examples/wasm-game/, examples/wasm-snake/, and examples/wasm-minesweeper/
	$(ZIG) build wasm --prefix $(ZIG_PREFIX) $(ZIG_JOBS_ARG)
	@if [ ! -f $(ZIG_PREFIX)/wasm/1z.wasm ]; then \
		echo "FAIL: 1z.wasm was not produced"; \
		exit 1; \
	fi
	cp $(ZIG_PREFIX)/wasm/1z.wasm examples/wasm-repl/1z.wasm
	cp $(ZIG_PREFIX)/wasm/1z.wasm examples/wasm-game/1z.wasm
	cp $(ZIG_PREFIX)/wasm/1z.wasm examples/wasm-snake/1z.wasm
	cp $(ZIG_PREFIX)/wasm/1z.wasm examples/wasm-minesweeper/1z.wasm
	@echo "PASS: 1z.wasm built and copied into examples/wasm-repl/, examples/wasm-game/, examples/wasm-snake/, and examples/wasm-minesweeper/"

wasm-game-verify: wasm ## Headlessly verify the wasm game demo via Node (not part of make test)
	node --test tests/wasm/verify-game-demo.mjs

wasm-snake-verify: wasm ## Headlessly verify snake against the wasm build via Node (not part of make test)
	node --test tests/wasm/verify-snake.mjs

wasm-minesweeper-verify: wasm ## Headlessly verify minesweeper against the wasm build via Node (not part of make test)
	node --test tests/wasm/verify-minesweeper.mjs

baremetal-riscv64-test: ## Build the riscv64 virt platform and AOT freestanding ELFs, then boot them under QEMU and compare serial output
	timeout $(TARGET_TIMEOUT) $(ZIG) build baremetal-riscv64-test --prefix $(ZIG_PREFIX) $(ZIG_JOBS_ARG)
	scripts/baremetal-riscv64-test.sh $(ZIG_PREFIX)/baremetal/riscv64/1z-hello.elf tests/baremetal/riscv64/hello.serial.expected $(TARGET_TIMEOUT)
	scripts/baremetal-riscv64-test.sh $(ZIG_PREFIX)/baremetal/riscv64/1z-dispatch.elf tests/baremetal/riscv64/dispatch.serial.expected $(TARGET_TIMEOUT)
	scripts/baremetal-riscv64-test.sh $(ZIG_PREFIX)/baremetal/riscv64/1z-mixed-operand.elf tests/baremetal/riscv64/mixed_operand.serial.expected $(TARGET_TIMEOUT)
	scripts/baremetal-riscv64-test.sh $(ZIG_PREFIX)/baremetal/riscv64/1z-once.elf tests/baremetal/riscv64/once.serial.expected $(TARGET_TIMEOUT)
	scripts/baremetal-riscv64-test.sh $(ZIG_PREFIX)/baremetal/riscv64/1z-deep.elf tests/baremetal/riscv64/deep.serial.expected $(TARGET_TIMEOUT) 1

clean: ## Remove build artifacts
	mv .zig-cache .old.zig-cache
	rm -rf $(ZIG_PREFIX) .old.zig-cache

help: ## Show this help
	@grep -E '^[a-zA-Z0-9_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  %-20s %s\n", $$1, $$2}'

docs: build ## Generate API reference documentation
	./$(ZIG_PREFIX)/bin/1z tools/gen-docs.1z

docker-build: ## Build the project inside Docker (Linux)
	docker build --build-arg GCP_PROJECT_ID=$(GCP_PROJECT_ID) -t gcr.io/$(GCP_PROJECT_ID)/1z .

docker-test: ## Run integration tests inside a Docker container
	docker run --rm gcr.io/$(GCP_PROJECT_ID)/1z make integration-test

lint-dashes: ## Check src/ and lib/ comments for em-dash and prose double-dash usage
	./scripts/lint-dashes.sh
