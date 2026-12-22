# Mindora tasks. Run `make` to list them.
SHELL := /bin/bash
.DEFAULT_GOAL := help

# Builds use full Xcode even while xcode-select points at the Command Line Tools.
DEVELOPER_DIR ?= $(shell scripts/developer-dir.sh)
export DEVELOPER_DIR

PROJECT_SPEC := Apps/macOS/project.yml
PROJECT      := Apps/macOS/Mindora.xcodeproj
DERIVED_DATA := .build/xcode
CONFIG       ?= Debug
# What `make install` and `make run` put in ~/Applications: optimized, because it runs all day
# (Q1: Release takes 3.5x less CPU for dictation). RUN_CONFIG=Debug installs a debuggable copy.
RUN_CONFIG   ?= Release
APP          := $(DERIVED_DATA)/Build/Products/$(CONFIG)/Mindora.app
INSTALL_DIR  ?= $(HOME)/Applications
# Rust for the terminal UI: Homebrew's rustup is keg-only, so it isn't always on PATH.
CARGO        ?= $(shell command -v cargo 2>/dev/null || echo /opt/homebrew/opt/rustup/bin/cargo)
BIN_DIR      ?= $(HOME)/.local/bin
# Xcode doesn't apply the package traits Package.swift asks of FluidAudio (its `Diarizer` trait,
# for speaker names, M1.4), so the condition is set here; `swift build` gets it from the manifest.
XCODEBUILD   := xcodebuild -project $(PROJECT) -scheme Mindora -configuration $(CONFIG) \
                -destination "platform=macOS" -derivedDataPath $(DERIVED_DATA) -quiet \
                'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$$(inherited) Diarizer'

.PHONY: help bootstrap gen build test test-core test-app test-tui tui install-tui install run dmg update-keys appcast cask lint ci clean

help: ## List the tasks
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  make %-10s %s\n", $$1, $$2}'

bootstrap: ## Check the toolchain (Xcode 27+, XcodeGen)
	@scripts/bootstrap.sh

gen: ## Generate the Xcode project from Apps/macOS/project.yml
	@xcodegen generate --spec $(PROJECT_SPEC) --quiet

build: gen ## Build Mindora.app and its engine helper (CONFIG=Release for release)
	@$(XCODEBUILD) build

test: lint test-core test-tui test-app ## Everything: import lint, package and Rust tests, app self-test

test-core: ## Package tests only (swift test): fast, no app bundle
	@swift test

test-tui: ## Terminal UI tests (cargo test)
	@cd tui && PATH="$(dir $(CARGO)):$$PATH" "$(CARGO)" test --quiet

tui: ## Build the `mindora` terminal UI (release)
	@cd tui && PATH="$(dir $(CARGO)):$$PATH" "$(CARGO)" build --release --quiet

install-tui: tui ## Install `mindora` in ~/.local/bin
	@mkdir -p "$(BIN_DIR)" && cp tui/target/release/mindora "$(BIN_DIR)/mindora" && echo "Installed $(BIN_DIR)/mindora"

test-app: build ## Real app <-> helper XPC round trip (Mindora --self-test)
	@"$(APP)/Contents/MacOS/Mindora" --self-test

install: ## Install Mindora.app (Release; RUN_CONFIG=Debug to debug) in ~/Applications, where permission lists can find it
	@$(MAKE) --no-print-directory build CONFIG=$(RUN_CONFIG)
	@pkill -x Mindora 2>/dev/null || true
	@mkdir -p "$(INSTALL_DIR)"
	@rm -rf "$(INSTALL_DIR)/Mindora.app"
	@ditto "$(DERIVED_DATA)/Build/Products/$(RUN_CONFIG)/Mindora.app" "$(INSTALL_DIR)/Mindora.app"

run: install ## Build, install in ~/Applications, then (re)launch the menu-bar app
	@open "$(INSTALL_DIR)/Mindora.app"

update-keys: ## Make the updates' EdDSA signing key once (private half stays in the login Keychain); prints the public key
	@.build/xcode/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys

appcast: ## Sign the newest DMG and add it to releases/updates/appcast.xml on its channel (U1)
	@scripts/make-appcast.sh

cask: ## Write the Homebrew cask for the newest DMG into releases/homebrew/Casks (for the homebrew-mindora tap)
	@scripts/make-cask.sh

dmg: ## Release build packed as .build/Mindora-<version>.dmg (drag to Applications)
	@$(MAKE) --no-print-directory build CONFIG=Release
	@scripts/make-dmg.sh "$(DERIVED_DATA)/Build/Products/Release/Mindora.app" .build

lint: ## MindoraCore must stay platform-neutral
	@scripts/check-core-imports.sh

ci: bootstrap test ## What CI runs

clean: ## Remove build output and the generated project
	@rm -rf .build $(PROJECT) Apps/macOS/App/Info.plist Apps/macOS/EngineService/Info.plist
