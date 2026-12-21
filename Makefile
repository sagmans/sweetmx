# Primary developer entrypoint for building, testing, linting, bundling, and local
# installation. Release packaging lives in release.mk to keep the two-file layout
# pinned by .githooks/pre-commit.d/10-staged-style.

.PHONY: build test wm-scenarios wm-live scratchpad-dogfood release-check benchmark-windows \
        python-policy format format-check swiftformat-version swiftlint-version lint lint-scripts \
        check-comments check-legacy-names hooks bundle bundle-check run stop status logs install uninstall clean icons \
        audit-swift-dependencies swift-sast duplication benchmark benchmark-baseline \
        profile-app profile-trace local-signing version-bump help

# --- Configuration ---

APP_NAME := SweetMX
BUNDLE_ID := com.sagmans.sweetmx
# Fixed build root; SwiftPM, bundle-app.sh, icon catalog guards, and `clean` all pin `.build`.
override BUILD_ROOT := .build
BUILD_DIR := $(BUILD_ROOT)/release
APP_BUNDLE := $(BUILD_DIR)/$(APP_NAME).app
VERSION ?= $(shell /usr/libexec/PlistBuddy -c "Print CFBundleVersion" Resources/Info.plist 2>/dev/null || echo "0.0.0")
ENTITLEMENTS := Resources/SweetMX.entitlements
RELEASE_MAKEFILE := release.mk
BUNDLE_SCRIPT := scripts/bundle-app.sh
INSTALL_DIR := $(HOME)/Applications
INSTALLED_BUNDLE := $(INSTALL_DIR)/$(APP_NAME).app
# Shared operands so check, install, and uninstall always guard the same bundle.
INSTALLER_ARGS = "$(APP_BUNDLE)" "$(INSTALLED_BUNDLE)" "$(BUNDLE_ID)"
LOCAL_INSTALLER := scripts/install-local.swift
# Multi-file Swift icon generator compiled into `.build` with absolute source
# paths so it locates the repository root from its compile-time path.
ICON_GENERATOR := scripts/icons
ICON_SOURCES := $(abspath $(wildcard $(ICON_GENERATOR)/*.swift))
ICON_BUILD_DIR := $(BUILD_ROOT)/icons
ICON_BINARY := $(ICON_BUILD_DIR)/render-icons
# Local builds sign with a stable self-signed identity so macOS retains privacy
# grants across rebuilds; read only inside `bundle` so lint/test skip Keychain.
LOCAL_SIGNING_NAME := SweetMX Local Development
LOCAL_SIGNING_SETUP := scripts/setup-local-signing
LOCAL_SIGNING_IDENTITY ?=
# Poll interval and retry cap so `stop` waits for graceful exit and window restore.
STOP_POLL_SECONDS := 1
STOP_POLL_LIMIT := 10
LOG_DIR := $(HOME)/Library/Logs/$(APP_NAME)
# Exact SwiftFormat/SwiftLint pins live in mise.toml and fail closed via helper.
MISE_TOOL := bash scripts/mise-tool.sh
PROFILE_SCRIPT := scripts/profile-app.swift
PROBE_SCRIPT := scripts/wm-live/probe.swift
# `Sources` spans every target so style, SAST, and duplication cover new targets.
SWIFT_STYLE_PATHS := Package.swift Sources Tests $(PROFILE_SCRIPT) $(LOCAL_INSTALLER) $(ICON_GENERATOR) $(PROBE_SCRIPT)
# Dedicated benchmark scratch avoids forcing full rebuilds of plain `.build/release`.
BENCHMARK_SCRATCH := $(BUILD_ROOT)/benchmark
BENCHMARK_FLAGS := -c release -Xswiftc -enable-testing --scratch-path $(BENCHMARK_SCRATCH)
BENCHMARK_FILTER := SweetMXBenchmarks
BENCHMARK_RESULTS := $(BENCHMARK_SCRATCH)/results.json
# Binary-size gate reads the shipped release executable, not `-enable-testing`.
RELEASE_BINARY := $(BUILD_DIR)/$(APP_NAME)
# Outer cap prevents hung benchmark runs from blocking pre-push indefinitely.
BENCHMARK_TIMEOUT := 900
BENCHMARK_RUN = SWEETMX_BENCHMARK=1 SWEETMX_BENCHMARK_BINARY="$(CURDIR)/$(RELEASE_BINARY)" \
	SWEETMX_BENCHMARK_RESULTS="$(CURDIR)/$(BENCHMARK_RESULTS)" \
	timeout $(BENCHMARK_TIMEOUT) swift test $(BENCHMARK_FLAGS) --filter $(BENCHMARK_FILTER)
# Shipped build produces the app only; dev WM tools stay debug-only.
RELEASE_BUILD := swift build -c release --product $(APP_NAME)
# Bounds single tool runs (30 s) and 100k debug fuzz runs (180 s) in scenarios.
WM_SCENARIO_TIMEOUT := 30
WM_FUZZ_TIMEOUT := 180
# Shell fragment (not sub-make) so `make -n test` stays a true dry run.
WM_SCENARIOS = WM_SCENARIO_TIMEOUT=$(WM_SCENARIO_TIMEOUT) WM_FUZZ_TIMEOUT=$(WM_FUZZ_TIMEOUT) bash scripts/wm-scenarios.sh
# Application Support folder name; must match AppDataLocation.folderName.
DATA_FOLDER_NAME := $(APP_NAME)
PROFILE_SECONDS := 10
TRACE_SECONDS := 30
TRACE_DIR := $(BUILD_ROOT)/profiles
TRACE_TEMPLATE := Time Profiler
SWIFT_SCAN_TIMEOUT := 120
# Includes Resources to catch entitlements or Info.plist keys weakening ATS/runtime.
SWIFT_SAST_PATHS := Sources Resources $(PROFILE_SCRIPT) $(LOCAL_INSTALLER) $(ICON_GENERATOR)
# Production Swift only; tests intentionally repeat setup for standalone clarity.
DUPLICATION_PATHS := Sources $(PROFILE_SCRIPT) $(LOCAL_INSTALLER) $(ICON_GENERATOR)
DUPLICATION_TIMEOUT := 120
# Outer wall-clock bound and kill grace for Xcode icon/catalog commands.
ICON_TIMEOUT := 120
ICON_KILL_AFTER := 10

RED := \033[0;31m
GREEN := \033[0;32m
YELLOW := \033[0;33m
BLUE := \033[0;34m
NC := \033[0m

# --- Help ---

help:
	@echo ""
	@echo "$(BLUE)SweetMX Makefile$(NC)"
	@echo "=================="
	@echo ""
	@echo "$(GREEN)Development:$(NC)"
	@echo "  make build        - Build release binary"
	@echo "  make test         - Run test suite and the window manager scenarios"
	@echo "  make wm-scenarios - Run only the window manager scenario checks"
	@echo "  make wm-live      - Tile real windows with a development build (unlocked screen)"
	@echo "  make scratchpad-dogfood - Run isolated real-app Scratchpad geometry & Retina screenshot suite"
	@echo "  make release-check - Prove the release program holds no dev-only control or dogfood code"
	@echo "  make benchmark    - Performance gate against benchmarks/baseline.json"
	@echo "  make benchmark-windows - The gate plus the timing of real windows (unlocked screen)"
	@echo "  make benchmark-baseline - Record new limits (METRICS=a,b for some only)"
	@echo "  make profile-app  - CPU, wakeups, memory and disk of the running app"
	@echo "  make profile-trace - Time Profiler trace of the running app (needs Xcode)"
	@echo "  make format       - Auto-format Sources/ and Tests/ (SwiftFormat)"
	@echo "  make format-check - Fail if formatting is needed (SwiftFormat --lint)"
	@echo "  make lint         - Run SwiftLint"
	@echo "  make lint-scripts - Format-check and lint repo shell and Python scripts"
	@echo "  make check-comments - Verify comment headers, doc attachment, param drift, and attribution"
	@echo "  make check-legacy-names - Fail if pre-rename identifiers appear in tracked files"
	@echo "  make hooks        - Enable tracked git hooks (run once per clone)"
	@echo "  make icons        - Regenerate the committed icon files"
	@echo "  make bundle       - Create .app bundle"
	@echo "  make bundle-check - Fail if the bundle holds any program but the app"
	@echo "  make run          - Build, bundle, and run app"
	@echo "  make stop         - Stop running app"
	@echo "  make status       - Check if app is running"
	@echo "  make logs         - Stream app logs"
	@echo ""
	@echo "$(GREEN)Installation:$(NC)"
	@echo "  make local-signing - Create the local signing identity (once) so permissions survive rebuilds"
	@echo "  make install      - Install or update in ~/Applications"
	@echo "  make uninstall    - Move the local bundle to Trash, keeping history"
	@echo ""
	@$(HELP_RELEASE)
	@echo "$(GREEN)Maintenance:$(NC)"
	@echo "  make clean        - Remove all build artifacts"
	@echo "  make version-bump V=x.y.z - Update version in Info.plist"
	@echo ""
	@echo "$(GREEN)Examples:$(NC)"
	@echo "  make ship VERSION=1.2.0 NOTES=\"Bug fixes\""
	@echo "  make release VERSION=1.2.0 NOTES_FILE=CHANGELOG.md"
	@echo "  make check-notarize ID=b9976e01-0b7d-4f0a-9a61-79d65ef0731a"
	@echo ""

# --- Development & Verification ---

build:
	@echo "$(BLUE)Building $(APP_NAME)...$(NC)"
	@$(RELEASE_BUILD)
	@echo "$(GREEN)Build complete$(NC)"

python-policy:
	@bash scripts/check-python-runtime.sh

test: python-policy
	@echo "$(BLUE)Running tests...$(NC)"
	@swift test
	@$(WM_SCENARIOS)
	@echo "$(GREEN)All tests passed$(NC)"

wm-scenarios:
	@$(WM_SCENARIOS)

# Needs an unlocked screen and Accessibility permission; see docs/TESTING.md.
wm-live:
	@bash scripts/wm-live/run.sh $(CHECKS)

# Isolated #if DEBUG Quick Scratchpad suite; SCENARIOS filters, DOGFOOD_OUT overrides output.
scratchpad-dogfood:
	@bash scripts/scratchpad-dogfood.sh $(SCENARIOS)

# Proves the shipped binary contains no development-only control or dogfood code.
release-check:
	@$(RELEASE_BUILD)
	@bash scripts/check-release-binary.sh "$(RELEASE_BINARY)"

audit-swift-dependencies:
	@bash scripts/audit-swift-dependencies.sh

swift-sast:
	@SWIFT_SCAN_TIMEOUT=$(SWIFT_SCAN_TIMEOUT) bash scripts/swift-sast.sh $(SWIFT_SAST_PATHS)

duplication:
	@DUPLICATION_TIMEOUT=$(DUPLICATION_TIMEOUT) bash scripts/check-duplication.sh $(DUPLICATION_PATHS)

# Measures hot paths, memory, idle cost, and binary size; see docs/PERFORMANCE.md.
benchmark:
	@echo "$(BLUE)Running the performance gate (release build)...$(NC)"
	@$(RELEASE_BUILD)
	@rm -f "$(BENCHMARK_RESULTS)"
	@$(BENCHMARK_RUN)
	@# Fail closed if a skipped or filtered test exits 0 without recording metrics.
	@test -s "$(BENCHMARK_RESULTS)" || { echo "$(RED)The performance gate measured nothing; is the test skipped?$(NC)" >&2; exit 1; }
	@echo "$(YELLOW)Not measured here: the time to tile real windows (run make benchmark-windows)$(NC)"
	@echo "$(GREEN)Performance within baseline$(NC)"

# Performance gate plus real-window timing; needs an unlocked screen and Accessibility.
benchmark-windows:
	@$(RELEASE_BUILD)
	@rm -f "$(BENCHMARK_RESULTS)"
	@SWEETMX_BENCHMARK_WINDOWS=1 $(BENCHMARK_RUN)
	@test -s "$(BENCHMARK_RESULTS)" || { echo "$(RED)The performance gate measured nothing; is the test skipped?$(NC)" >&2; exit 1; }
	@echo "$(GREEN)Performance within baseline, real windows included$(NC)"

# Rewrites committed limits after an intended change; METRICS filters entries, WINDOWS=1 adds live metrics.
benchmark-baseline:
	@$(RELEASE_BUILD)
	@SWEETMX_BENCHMARK_WINDOWS="$(WINDOWS)" SWEETMX_BENCHMARK_RECORD="$(or $(METRICS),1)" $(BENCHMARK_RUN)

profile-app:
	@swift "$(PROFILE_SCRIPT)" "$(BUNDLE_ID)" "$(PROFILE_SECONDS)" "$(DATA_FOLDER_NAME)"

# Captures a Time Profiler trace with AppTelemetry signposts; only a missing trace fails.
profile-trace:
	@pid="$$(pgrep -x "$(APP_NAME)" | head -n 1)"; \
	if [ -z "$$pid" ]; then echo "$(RED)$(APP_NAME) is not running; start it with 'make run'$(NC)" >&2; exit 1; fi; \
	mkdir -p "$(TRACE_DIR)"; \
	out="$(TRACE_DIR)/$(APP_NAME)-$$(date +%Y%m%d-%H%M%S).trace"; \
	status=0; xcrun xctrace record --template "$(TRACE_TEMPLATE)" --attach "$$pid" --time-limit "$(TRACE_SECONDS)s" \
		--output "$$out" --no-prompt || status=$$?; \
	if [ ! -d "$$out" ]; then echo "$(RED)No trace recorded (xctrace exit $$status)$(NC)" >&2; exit 1; fi; \
	if [ "$$status" -ne 0 ]; then echo "$(YELLOW)xctrace reported run issues (exit $$status); the trace is still readable$(NC)"; fi; \
	echo "$(GREEN)Trace saved: $$out$(NC)"

# --- Code Style & Assets ---

swiftformat-version:
	@$(MISE_TOOL) check swiftformat

format:
	@echo "$(BLUE)Formatting Swift sources (SwiftFormat)...$(NC)"
	@$(MISE_TOOL) run swiftformat -- $(SWIFT_STYLE_PATHS)
	@echo "$(GREEN)Formatting complete$(NC)"

# Keeps stdout/stderr readable and lets CI log reporters activate when set.
format-check:
	@echo "$(BLUE)Checking formatting (SwiftFormat --lint)...$(NC)"
	@if [ "$$GITHUB_ACTIONS" = "true" ]; then \
		$(MISE_TOOL) run swiftformat -- $(SWIFT_STYLE_PATHS) --lint --reporter github-actions-log; \
	else \
		$(MISE_TOOL) run swiftformat -- $(SWIFT_STYLE_PATHS) --lint; \
	fi
	@echo "$(GREEN)Formatting OK$(NC)"

hooks:
	@./scripts/setup-hooks

swiftlint-version:
	@$(MISE_TOOL) check swiftlint

lint:
	@echo "$(BLUE)Linting Swift sources (SwiftLint)...$(NC)"
	@REPORTER=xcode; \
	if [ "$$GITHUB_ACTIONS" = "true" ]; then REPORTER=github-actions-logging; fi; \
	$(MISE_TOOL) run swiftlint -- lint --strict --config .swiftlint.yml --force-exclude --reporter $$REPORTER
	@echo "$(GREEN)Lint OK$(NC)"

lint-scripts:
	@echo "$(BLUE)Checking repo shell and Python scripts (shellcheck, shfmt, ruff)...$(NC)"
	@bash scripts/lint-scripts.sh
	@echo "$(GREEN)Scripts OK$(NC)"

# Fails closed on missing file headers, orphaned `///`, parameter drift, and banned attribution.
check-comments:
	@echo "$(BLUE)Checking comment freshness...$(NC)"
	@bash scripts/check-comments.sh

# Fails closed if pre-rename identifiers re-enter any tracked regular file.
check-legacy-names:
	@echo "$(BLUE)Checking for forbidden pre-rename identifiers...$(NC)"
	@bash scripts/check-legacy-names.sh

# Compiles the icon generator atomically via a temp binary so a killed compile
# never leaves a partial output that Make treats as up to date.
$(ICON_BINARY): $(ICON_SOURCES)
	@echo "$(BLUE)Compiling the icon generator...$(NC)"
	@mkdir -p "$(ICON_BUILD_DIR)"
	@rm -f "$(ICON_BINARY).tmp"
	@timeout -k $(ICON_KILL_AFTER) $(ICON_TIMEOUT) swiftc -O $(ICON_SOURCES) -o "$(ICON_BINARY).tmp"
	@mv -f "$(ICON_BINARY).tmp" "$(ICON_BINARY)"

icons: $(ICON_BINARY)
	@echo "$(BLUE)Generating icon sources...$(NC)"
	@timeout -k $(ICON_KILL_AFTER) $(ICON_TIMEOUT) "$(ICON_BINARY)" sources
	@echo "$(BLUE)Rendering icon bitmaps (needs Xcode)...$(NC)"
	@timeout -k $(ICON_KILL_AFTER) $(ICON_TIMEOUT) "$(ICON_BINARY)" bitmaps

# --- Bundle & Local Installation ---

# Any new bundle input must also be listed in RELEASE_INPUTS in release.mk.
bundle: build $(ICON_BINARY)
	@APP_NAME="$(APP_NAME)" BUILD_DIR="$(BUILD_DIR)" APP_BUNDLE="$(APP_BUNDLE)" \
		ENTITLEMENTS="$(ENTITLEMENTS)" ICON_BINARY="$(ICON_BINARY)" \
		ICON_TIMEOUT="$(ICON_TIMEOUT)" ICON_KILL_AFTER="$(ICON_KILL_AFTER)" \
		LOCAL_SIGNING_NAME="$(LOCAL_SIGNING_NAME)" \
		LOCAL_SIGNING_SETUP="$(LOCAL_SIGNING_SETUP)" \
		LOCAL_SIGNING_IDENTITY="$(LOCAL_SIGNING_IDENTITY)" \
		bash "$(BUNDLE_SCRIPT)"

bundle-check:
	@bash "$(BUNDLE_SCRIPT)" --check "$(APP_BUNDLE)" "$(APP_NAME)"

run: stop bundle
	@mkdir -p "$(LOG_DIR)"
	@open "$(APP_BUNDLE)"
	@echo "$(GREEN)Started $(APP_NAME)$(NC)"

# Shell fragment (not sub-make) so `install` runs it mid-recipe without invoking
# $(MAKE), which would execute real commands during `make -n install`.
# Matches only the exact SweetMX process name so helpers/scripts are not signaled.
STOP_APP = if pkill -x "$(APP_NAME)" 2>/dev/null; then \
	for _ in $$(seq $(STOP_POLL_LIMIT)); do pgrep -x "$(APP_NAME)" >/dev/null || break; sleep $(STOP_POLL_SECONDS); done; \
	if pgrep -x "$(APP_NAME)" >/dev/null; then \
		echo "$(RED)$(APP_NAME) still running after $(STOP_POLL_LIMIT) checks; quit it from the menu bar$(NC)"; exit 1; \
	fi; \
	echo "$(YELLOW)Stopped $(APP_NAME)$(NC)"; \
fi

stop:
	@$(STOP_APP)

status:
	@pgrep -x $(APP_NAME) >/dev/null && echo "$(GREEN)$(APP_NAME) running (PID: $$(pgrep -x $(APP_NAME)))$(NC)" || echo "$(YELLOW)$(APP_NAME) not running$(NC)"

logs:
	@log stream --style compact --predicate 'subsystem == "$(BUNDLE_ID)"' 2>/dev/null || echo "No logs yet"

local-signing:
	@bash "$(LOCAL_SIGNING_SETUP)" "$(LOCAL_SIGNING_NAME)"

# Build and pre-check before stopping the live copy so refused installs leave it
# running; failed installs reopen the untouched bundle when one was active.
install: bundle
	@running_bundle="$$(swift "$(LOCAL_INSTALLER)" check $(INSTALLER_ARGS))" || exit 1; \
	$(STOP_APP); \
	if swift "$(LOCAL_INSTALLER)" install $(INSTALLER_ARGS); then \
		if [ -n "$$running_bundle" ] && ! open "$(INSTALLED_BUNDLE)"; then \
			echo "$(RED)Installed, but $(APP_NAME) did not open; open $(INSTALLED_BUNDLE)$(NC)"; exit 1; \
		fi; \
	else \
		status=$$?; \
		if [ -n "$$running_bundle" ] && [ -d "$$running_bundle" ] && open "$$running_bundle"; then \
			echo "$(YELLOW)Install failed; reopened $$running_bundle$(NC)"; \
		elif [ -n "$$running_bundle" ]; then \
			echo "$(RED)Install failed and $(APP_NAME) was not reopened; open $$running_bundle$(NC)"; \
		fi; \
		exit $$status; \
	fi

uninstall:
	@swift "$(LOCAL_INSTALLER)" uninstall $(INSTALLER_ARGS)

# Release steps must run sequentially; Swift builds parallelize internally.
.NOTPARALLEL:

include $(RELEASE_MAKEFILE)

# --- Utilities & Clean ---

# Refuse empty V before editing Info.plist so release metadata cannot be blanked.
version-bump:
	@if [ -z "$(V)" ]; then \
		echo "$(RED)Usage: make version-bump V=x.y.z$(NC)"; \
		echo "Current version: $(VERSION)"; \
		exit 1; \
	fi
	@echo "$(BLUE)Bumping version to $(V)...$(NC)"
	@/usr/libexec/PlistBuddy -c "Set CFBundleVersion $(V)" Resources/Info.plist
	@/usr/libexec/PlistBuddy -c "Set CFBundleShortVersionString $(V)" Resources/Info.plist
	@echo "$(GREEN)Version updated to $(V)$(NC)"
	@echo ""
	@echo "Don't forget to commit:"
	@echo "  git add Resources/Info.plist"
	@echo "  git commit -s -S -m \"chore: bump version to $(V)\""

# Stop first so cleaning does not delete files under a running app; BUILD_ROOT is
# locked with `override` above so a caller cannot aim rm -rf outside `.build`.
clean: stop
	@echo "$(BLUE)Cleaning build artifacts...$(NC)"
	@swift package clean 2>/dev/null || true
	@rm -rf -- "$(BUILD_ROOT)" .swiftpm build DerivedData *.xcodeproj xcuserdata *.dSYM *.dSYM.zip
	@find . -name ".DS_Store" -delete 2>/dev/null || true
	@echo "$(GREEN)Cleaned$(NC)"
