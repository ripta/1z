.PHONY: all build release run fmt test unit-test integration-test eager-test fmt-test lsp-test aot-test update-golden update-fmt-golden update-aot-golden update-lsp-golden benchmark build-example clean help docs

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
# build.zig runs. Zig then hands its environment to every compile child and every test step it
# spawns, so build.zig puts ONEZ_HOST_DEVELOPER_DIR back as DEVELOPER_DIR for those steps.
#
# Set MACOS_SDK empty to hand SDK selection back to zig.
MACOS_SDK ?= $(wildcard /Library/Developer/CommandLineTools/SDKs/MacOSX15.4.sdk)
export ONEZ_MACOS_SDK := $(MACOS_SDK)
export ONEZ_HOST_DEVELOPER_DIR := $(if $(MACOS_SDK),$(DEVELOPER_DIR),)
#
# `env` rather than a bare VAR=value prefix, because most call sites run under `timeout`, which
# execs its argument directly and cannot parse an assignment.
ZIG = $(if $(MACOS_SDK),env DEVELOPER_DIR=$(CURDIR)/.no-macos-sdk ,)zig

TIMEOUT := 60
MAKEFLAGS += -j4

all: build test

build: ## Build the project (default)
	( time $(ZIG) build )

release: ## Build with optimizations
	$(ZIG) build --release

run: build ## Build and run the 1z interpreter
	./zig-out/bin/1z

fmt: build ## Format zig and 1z source files
	$(ZIG) fmt src/ build.zig
	./zig-out/bin/1z fmt $$(find . \( -path './.zig-cache' -o -path './zig-out' \) -prune -o -name '*.1z' -print)

test: unit-test integration-test fmt-test eager-test lsp-test aot-test ## Run all tests

unit-test: ## Run unit tests
	( time timeout $(TIMEOUT) $(ZIG) build test $(if $(VERBOSE),--summary all,) )

integration-test: ## Run integration tests
	( time timeout $(TIMEOUT) $(ZIG) build integration-test $(if $(VERBOSE),--summary all,) )

jit-build: ## Build only the 1z-jit binary
	( time timeout $(TIMEOUT) $(ZIG) build jit-build )

jit-test: ## Run integration tests with JIT auto-compilation
	( time timeout $(TIMEOUT) $(ZIG) build jit-integration-test $(if $(VERBOSE),--summary all,) )

eager-test: ## Run integration tests with eager compilation
	( time timeout $(TIMEOUT) $(ZIG) build eager-integration-test $(if $(VERBOSE),--summary all,) )

fmt-test: ## Run formatter tests
	( time timeout $(TIMEOUT) $(ZIG) build fmt-test $(if $(VERBOSE),--summary all,) )

lint: ## Check src/ and lib/ comments for em-dash and prose double-dash usage
	./scripts/lint-dashes.sh

aot-test: ## Run AOT build integration tests
	timeout $(TIMEOUT) $(ZIG) build aot-test $(if $(VERBOSE),--summary all,)

lsp-test: ## Run LSP server tests
	timeout $(TIMEOUT) $(ZIG) build lsp-test $(if $(VERBOSE),--summary all,)

update-aot-golden: ## Update AOT test golden files
	timeout $(TIMEOUT) $(ZIG) build update-aot-golden

update-lsp-golden: ## Update LSP test golden files
	timeout $(TIMEOUT) $(ZIG) build update-lsp-golden

update-golden: ## Update integration test golden files
	( time timeout $(TIMEOUT) $(ZIG) build update-golden )

update-fmt-golden: ## Update formatter test golden files
	( time timeout $(TIMEOUT) $(ZIG) build update-fmt-golden )

BENCHMARK_FILES := $(wildcard tests/benchmark/*.1z)

benchmark: build ## Run benchmarks
	@for f in $(BENCHMARK_FILES); do echo "--- $$f ---"; ./zig-out/bin/1z "$$f"; echo; done

build-example: build ## Build the C embedding example
	zig cc -o zig-out/embed examples/embed.c -Iinclude zig-out/clib/lib1z.a -lffi

clean: ## Remove build artifacts
	rm -rf zig-out .zig-cache

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  %-20s %s\n", $$1, $$2}'

docs: build ## Generate API reference documentation
	./zig-out/bin/1z tools/gen-docs.1z
