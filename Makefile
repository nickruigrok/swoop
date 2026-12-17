# Swoop developer commands. Run `make help` for a summary.
#
# Requirements: Rust (rustup, toolchain pinned in rust-toolchain.toml), Xcode
# with the macOS 14+ SDK on Apple silicon, and XcodeGen only for `make project`.

SHELL := /bin/bash
.DEFAULT_GOAL := help

XCODE_PROJECT := apps/macos/Swoop.xcodeproj
DERIVED_DATA ?= build/DerivedData
CARGO_TARGET_DIR ?= target
ABI_DIR := $(CARGO_TARGET_DIR)/abi
CORE_ARCHIVE := $(CARGO_TARGET_DIR)/release/libswoop_core.a
XCODEBUILD := xcodebuild -project $(XCODE_PROJECT) -derivedDataPath "$(DERIVED_DATA)" -destination 'platform=macOS,arch=arm64'
UNAME := $(shell uname -s)
ifeq ($(UNAME),Darwin)
  ABI_LINK_LIBS :=
else
  ABI_LINK_LIBS := -lpthread -ldl -lm -lrt
endif

.PHONY: help build build-core build-macos test test-core test-abi test-macos check-integration-build test-integration replay bench qualify package project check-project run-fixture run clean

help: ## Show available commands
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "} {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'

build: build-core build-macos ## Build the Rust workspace and the macOS app, fixture and baseline (Debug)

build-core: ## Build the Rust workspace
	cargo build --workspace --locked

build-macos: ## Build the macOS app, fixture and shell baseline (Debug)
	$(XCODEBUILD) -scheme Swoop -configuration Debug build
	$(XCODEBUILD) -scheme SwoopFixture -configuration Debug build
	$(XCODEBUILD) -scheme SwoopShellBaseline -configuration Debug build

test: test-core test-abi test-macos ## Run every offline test (no permissions, capture, input or network)

test-core: ## Format check, lint and test the portable Rust core and fake platform
	cargo fmt --all --check
	cargo clippy --workspace --all-targets --locked -- -D warnings
	cargo test --workspace --locked

test-abi: ## Compile the C header and check layout and behavior against the static library
	cargo build -p swoop-core --lib --release --locked --target-dir "$(CARGO_TARGET_DIR)"
	mkdir -p "$(ABI_DIR)"
	cc -std=c11 -Wall -Wextra -Werror -I crates/swoop-core/include \
		crates/swoop-core/tests/c/abi_check.c "$(CORE_ARCHIVE)" $(ABI_LINK_LIBS) -o "$(ABI_DIR)/abi_check"
	"$(ABI_DIR)/abi_check"
	cc -std=c11 -Wall -Wextra -Werror -I crates/swoop-core/include -fsyntax-only crates/swoop-core/tests/c/commands.c
	cc -std=c11 -Wall -Wextra -Werror -I crates/swoop-core/include -DSWOOP_COMMANDS_WITH_CORE_HEADER \
		crates/swoop-core/tests/c/commands.c "$(CORE_ARCHIVE)" $(ABI_LINK_LIBS) -o "$(ABI_DIR)/commands"
	"$(ABI_DIR)/commands"

test-macos: ## Run Swift unit tests and fixture tests (Xcode)
	$(XCODEBUILD) -scheme Swoop $(SWIFT_TEST_FLAGS) test
	$(XCODEBUILD) -scheme SwoopFixture test

check-integration-build: ## Compile the fixture harness and confirm the disabled path without live access
	$(XCODEBUILD) -scheme SwoopIntegration -configuration Debug -quiet build
	SWOOP_INTEGRATION=0 "$(DERIVED_DATA)/Build/Products/Debug/SwoopIntegration"

test-integration: ## Opt-in live checks against a fresh fixture (SWOOP_INTEGRATION=1; requires existing permissions)
	DERIVED_DATA="$(DERIVED_DATA)" scripts/test-integration.sh

replay: ## Replay every synthetic trace and print the engine's decisions
	cargo run --locked -q -p swoop-fake-platform --bin swoop-replay -- fixtures/observation/*.trace

bench: ## Measure the release shell: bundle sizes and idle memory, Swift-only versus Swift plus Rust
	scripts/bench-shell.sh

QUALIFY_MODE ?= quick
QUALIFY_STEPS ?= size,launch,idle,stress
qualify: ## Run offline macOS qualification (QUALIFY_MODE=full for the full measurement windows)
	scripts/qualify-macos.sh "$(QUALIFY_MODE)" --only "$(QUALIFY_STEPS)"

package: ## Build a local release archive in dist/ (never published)
	scripts/test-bundle-check.sh
	DERIVED_DATA="$(DERIVED_DATA)" scripts/package-macos.sh

project: ## Regenerate the Xcode project from apps/macos/project.yml (requires XcodeGen)
	cd apps/macos && xcodegen generate

check-project: project ## Fail if the committed Xcode project differs from project.yml
	git diff --exit-code -- $(XCODE_PROJECT)

run-fixture: ## Build and open the fixture window
	$(XCODEBUILD) -scheme SwoopFixture -configuration Debug build
	open "$(DERIVED_DATA)/Build/Products/Debug/SwoopFixture.app"

run: ## Build and open Swoop (Debug)
	$(XCODEBUILD) -scheme Swoop -configuration Debug build
	open "$(DERIVED_DATA)/Build/Products/Debug/Swoop.app"

clean: ## Remove build outputs
	# Never delete a shared Cargo cache supplied by the caller.
	cargo clean --target-dir target
	rm -rf build dist
