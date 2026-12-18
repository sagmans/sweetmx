# Signing, notarization, packaging, Homebrew cask, and release targets for SweetMX.
# Included exclusively by Makefile after shared app and path variables are defined,
# preserving the two-file layout pinned by .githooks/pre-commit.d/10-staged-style.
# See RELEASE.md.

.PHONY: sign verify-sign check-adhoc check-cert notarize check-notarize \
        check-notarize-creds notary-check zip dmg dist preflight tag tag-push \
        release ship cask cask-render cask-check _gh-release check-release-tools \
        check-release-notes record-release-inputs FORCE

# --- Release Configuration ---

# Dedicated packaging root outside $(BUILD_DIR) so SwiftPM's `.build/release`
# symlink replacement on clean release builds cannot wipe release state.
RELEASE_WORK_DIR := $(BUILD_ROOT)/packaging
# Finished release artifacts only; work happens in PACKAGE_WORK_DIR first.
DIST_DIR := $(RELEASE_WORK_DIR)/dist
ZIP_NAME := $(APP_NAME)-v$(VERSION)-macOS.zip
DMG_NAME := $(APP_NAME)-v$(VERSION)-macOS.dmg
# Real files, not phony targets, so repeated dist/release never resubmits to Apple.
ZIP_PATH := $(DIST_DIR)/$(ZIP_NAME)
DMG_PATH := $(DIST_DIR)/$(DMG_NAME)
REPO_URL := https://github.com/sagmans/sweetmx

# Release signing identifiers come from the environment (or Make CLI overrides),
# falling back to RELEASE_ENV_FILE (git-ignored `.env` by default) only when a
# signing, notarization, or publication target actually needs them.
RELEASE_ENV_FILE ?= .env
RELEASE_ENV_SCRIPT := scripts/release-env.sh
DEVELOPER_ID ?=
TEAM_ID ?=
NOTARIZE_PROFILE ?= SweetMX-Notarize
# Pass release identifiers via environment so Make and /bin/sh never expand
# quotes, backticks, or `$` from env vars or Make CLI overrides.
export RELEASE_ENV_FILE DEVELOPER_ID TEAM_ID NOTARIZE_PROFILE
# Shared notarytool submission wait limit across both app and disk image.
NOTARIZE_TIMEOUT := 30m
# Bounds credential check in `preflight` so a dead network fails fast.
NOTARIZE_CREDS_TIMEOUT := 60
NOTARIZE_CREDS_KILL_AFTER := 5
NOTARIZE_ENV := NOTARIZE_TIMEOUT="$(NOTARIZE_TIMEOUT)"
NOTARIZE_SCRIPT := scripts/notarize-artifact.sh
NOTARIZE_ARTIFACT := $(NOTARIZE_ENV) bash $(NOTARIZE_SCRIPT)
NOTARY_CHECK_SCRIPT := scripts/notary-check.sh
RELEASE_PREFLIGHT_SCRIPT := scripts/release-preflight.sh
# Single authority for release tool, certificate, credential, ticket, and preflight checks.
RELEASE_PREFLIGHT = RELEASE_TOOLS="$(RELEASE_TOOLS)" \
	NOTARIZE_CREDS_TIMEOUT="$(NOTARIZE_CREDS_TIMEOUT)" \
	NOTARIZE_CREDS_KILL_AFTER="$(NOTARIZE_CREDS_KILL_AFTER)" \
	bash "$(RELEASE_PREFLIGHT_SCRIPT)"
DMG_PACKAGER := scripts/package-dmg.sh
# Staging area moved to DIST_DIR only once artifacts are sealed and stapled.
PACKAGE_WORK_DIR := $(RELEASE_WORK_DIR)/package-work
SUBMISSION_ZIP := $(PACKAGE_WORK_DIR)/$(APP_NAME)-notarize.zip
# Records Apple's JSON response per attempt outside DIST_DIR.
NOTARIZE_ANSWER_DIR := $(RELEASE_WORK_DIR)/notarize
APP_NOTARIZE_ANSWER := $(NOTARIZE_ANSWER_DIR)/app.json
DMG_NOTARIZE_ANSWER := $(NOTARIZE_ANSWER_DIR)/dmg.json
# Ticket file `stapler` writes into the bundle; removed on every `make bundle`.
APP_TICKET := $(APP_BUNDLE)/Contents/CodeResources
# Refuses packaging if the bundle changed after notarization or belongs to another team.
REQUIRE_APP_TICKET = $(RELEASE_PREFLIGHT) app-ticket "$(APP_BUNDLE)"
# Everything that can change bundle bytes; keep in step with build, bundle, sign.
RELEASE_INPUTS := Makefile $(RELEASE_MAKEFILE) $(RELEASE_ENV_SCRIPT) $(BUNDLE_SCRIPT) Package.swift Package.resolved Sources Resources $(ICON_GENERATOR)
RELEASE_INPUTS_STAMP := $(RELEASE_WORK_DIR)/release-inputs.sha256
RELEASE_INPUTS_CHECK := bash scripts/release-inputs.sh
# Exit status from scripts/release-inputs.sh `current` when inputs drifted.
RELEASE_INPUTS_CHANGED := 3
RELEASE_TOOLS := gh jq timeout
REMOTE_TAG_TIMEOUT := 30

HOMEBREW_TAP := sagmans/tap
HOMEBREW_CASK_TOKEN := sweetmx
HOMEBREW_TAP_REPO := $(dir $(HOMEBREW_TAP))homebrew-$(notdir $(HOMEBREW_TAP))
HOMEBREW_CASK_TEMPLATE := packaging/homebrew/$(HOMEBREW_CASK_TOKEN).rb.template
HOMEBREW_CASK_SCRIPT = CASK_VERSION="$(VERSION)" CASK_TEMPLATE="$(HOMEBREW_CASK_TEMPLATE)" \
	CASK_TOKEN="$(HOMEBREW_CASK_TOKEN)" CASK_BUNDLE_ID="$(BUNDLE_ID)" \
	CASK_REPO_URL="$(REPO_URL)" \
	CASK_LOCAL_DMG="$(DMG_PATH)" \
	CASK_TAP_REPO="$(HOMEBREW_TAP_REPO)" \
	bash scripts/publish-homebrew-cask.sh
CASK_RENDER_DIR := $(RELEASE_WORK_DIR)/cask

# Kept here so release help stays in step with targets defined in this file.
HELP_RELEASE = \
	echo "$(GREEN)Code Signing:$(NC)"; \
	echo "  make sign         - Sign app with Developer ID"; \
	echo "  make verify-sign  - Verify code signature"; \
	echo "  make check-adhoc  - Check for ad-hoc signature (warning)"; \
	echo "  make notary-check - $(YELLOW)FULL notarization readiness check$(NC)"; \
	echo "  make notarize     - Build, sign, notarize the app and staple its ticket"; \
	echo "  make check-notarize ID=xxx - Check notarization status"; \
	echo ""; \
	echo "$(GREEN)Packaging:$(NC)"; \
	echo "  make zip          - Create .zip of the notarized app (notarizes if necessary)"; \
	echo "  make dmg          - Create signed, notarized .dmg"; \
	echo "  make dist         - Create both .zip and .dmg"; \
	echo ""; \
	echo "$(GREEN)Release:$(NC)"; \
	echo "  make preflight    - Run all pre-release checks"; \
	echo "  make tag          - Create signed git tag"; \
	echo "  make tag-push     - Create and push tag"; \
	echo "  make release      - Package if necessary, tag, push the tag, upload, publish the cask"; \
	echo "  make cask         - Publish the Homebrew cask for the released version"; \
	echo "  make cask-render  - Write that cask to a file; publish nothing"; \
	echo "  make cask-check   - Check the cask template with brew style"; \
	echo "  make ship         - $(YELLOW)FULL PIPELINE$(NC): clean → test → sign → notarize → dist → release → cask"; \
	echo ""

# --- Code Signing & Notarization ---

# Fails fast on ad-hoc or local self-signed bundles before distribution steps.
check-adhoc:
	@echo "$(BLUE)Checking for ad-hoc signature...$(NC)"
	@if [ -d "$(APP_BUNDLE)" ]; then \
		SIG=$$(codesign -dv "$(APP_BUNDLE)" 2>&1 | grep "Signature=" | cut -d= -f2); \
		if [ "$$SIG" = "adhoc" ]; then \
			echo "$(RED)ERROR: App has ad-hoc signature!$(NC)"; \
			echo "$(RED)This will NOT work for distribution.$(NC)"; \
			echo "$(YELLOW)Run 'make sign' to sign with Developer ID.$(NC)"; \
			exit 1; \
		elif ! codesign -dvv "$(APP_BUNDLE)" 2>&1 | grep -q "^Authority=Developer ID Application"; then \
			echo "$(RED)ERROR: App is not signed with Developer ID (local builds use a self-signed identity).$(NC)"; \
			echo "$(YELLOW)Run 'make sign' to sign with Developer ID.$(NC)"; \
			exit 1; \
		else \
			echo "$(GREEN)OK: Signed with Developer ID$(NC)"; \
		fi \
	else \
		echo "$(YELLOW)No bundle found yet$(NC)"; \
	fi

check-cert:
	@$(RELEASE_PREFLIGHT) cert

# Verifies the stored notarization profile before long build and test steps.
check-notarize-creds:
	@$(RELEASE_PREFLIGHT) notarize-creds

# Signs the executable first, then the outer bundle, with identical hardened flags.
sign: bundle check-cert
	@echo "$(BLUE)Signing $(APP_BUNDLE)...$(NC)"
	@set -e; \
	dev_id="$$(bash "$(RELEASE_ENV_SCRIPT)" get DEVELOPER_ID)"; \
	set -- --force --options runtime --sign "$$dev_id" --timestamp; \
	if [ -f "$(ENTITLEMENTS)" ]; then set -- "$$@" --entitlements "$(ENTITLEMENTS)"; fi; \
	codesign "$$@" "$(APP_BUNDLE)/Contents/MacOS/$(APP_NAME)"; \
	codesign "$$@" "$(APP_BUNDLE)"
	@echo "$(GREEN)Signed: $(APP_BUNDLE)$(NC)"
	@$(MAKE) verify-sign --no-print-directory

# Prints signing identity details; Gatekeeper rejection is expected until `notarize` staples.
verify-sign:
	@echo "$(BLUE)Verifying signature...$(NC)"
	@echo ""
	@echo "--- Signature Details ---"
	@codesign -dv --verbose=2 "$(APP_BUNDLE)" 2>&1 | grep -E "(Identifier|Authority|TeamIdentifier|Signature|Runtime)" || true
	@echo ""
	@echo "--- Gatekeeper Check ---"
	@spctl -a -t exec -vv "$(APP_BUNDLE)" 2>&1 && echo "$(GREEN)Gatekeeper: PASSED$(NC)" || echo "$(YELLOW)Gatekeeper: May require notarization$(NC)"
	@echo ""
	@SIG=$$(codesign -dv "$(APP_BUNDLE)" 2>&1 | grep "Signature=" | cut -d= -f2); \
	if [ "$$SIG" = "adhoc" ]; then \
		echo "$(RED)WARNING: Ad-hoc signature detected!$(NC)"; \
	fi

# Recorded before building and committed only after Apple's ticket is stapled.
record-release-inputs:
	@$(RELEASE_INPUTS_CHECK) record "$(RELEASE_INPUTS_STAMP)" $(RELEASE_INPUTS)

# Notarizes the app and staples its ticket in one target so packages always get a stapled bundle.
notarize: record-release-inputs sign
	@echo "$(BLUE)Preparing for notarization...$(NC)"
	@mkdir -p "$(PACKAGE_WORK_DIR)" "$(NOTARIZE_ANSWER_DIR)"
	@# Clear earlier packages so an older bundle can never pass for this build.
	@rm -f "$(ZIP_PATH)" "$(DMG_PATH)"
	@echo "Creating ZIP for notarization..."
	@rm -f "$(SUBMISSION_ZIP)"
	@ditto -c -k --keepParent "$(APP_BUNDLE)" "$(SUBMISSION_ZIP)"
	@echo ""
	@echo "$(BLUE)Submitting to Apple notarization service...$(NC)"
	@echo "$(YELLOW)This may take 5-15 minutes...$(NC)"
	@echo ""
	@$(NOTARIZE_ARTIFACT) "$(SUBMISSION_ZIP)" "$(APP_NOTARIZE_ANSWER)" "$(APP_BUNDLE)"
	@rm -f "$(SUBMISSION_ZIP)"
	@$(RELEASE_INPUTS_CHECK) commit "$(RELEASE_INPUTS_STAMP)"
	@echo "$(GREEN)Notarization ACCEPTED!$(NC)"

# Empty prerequisite forces Make to re-check input hashes instead of trusting mtimes.
FORCE:

# Reuses the existing ticket only when input hashes match; compares contents, not mtimes.
$(APP_TICKET): FORCE
	@status=0; $(RELEASE_INPUTS_CHECK) current "$(RELEASE_INPUTS_STAMP)" $(RELEASE_INPUTS) || status=$$?; \
	if [ "$$status" -eq 0 ] && [ -f "$@" ]; then exit 0; fi; \
	if [ "$$status" -ne 0 ] && [ "$$status" -ne "$(RELEASE_INPUTS_CHANGED)" ]; then exit "$$status"; fi; \
	echo "$(YELLOW)No notarized app for the current sources (a new build, or 'make run' or 'make install' replaced the bundle); notarizing...$(NC)"; \
	$(MAKE) notarize --no-print-directory

check-notarize:
	@if [ -z "$(ID)" ]; then \
		echo "$(RED)Usage: make check-notarize ID=<submission-id>$(NC)"; \
		exit 1; \
	fi
	@echo "$(BLUE)Checking notarization status...$(NC)"
	@xcrun notarytool info "$(ID)" --keychain-profile "$$NOTARIZE_PROFILE"
	@echo ""
	@echo "$(BLUE)Fetching detailed log...$(NC)"
	@xcrun notarytool log "$(ID)" --keychain-profile "$$NOTARIZE_PROFILE" 2>/dev/null || echo "$(YELLOW)Log not available yet$(NC)"

# Depends on `sign` so readiness checks inspect a freshly signed bundle.
notary-check: sign
	@bash "$(NOTARY_CHECK_SCRIPT)" "$(APP_BUNDLE)"

# --- Packaging ---

$(ZIP_PATH): $(APP_TICKET)
	@$(REQUIRE_APP_TICKET)
	@echo "$(BLUE)Creating ZIP package...$(NC)"
	@mkdir -p "$(PACKAGE_WORK_DIR)" "$(DIST_DIR)"
	@ditto -c -k --keepParent "$(APP_BUNDLE)" "$(PACKAGE_WORK_DIR)/$(ZIP_NAME)"
	@mv -f "$(PACKAGE_WORK_DIR)/$(ZIP_NAME)" "$(ZIP_PATH)"
	@echo "$(GREEN)Created: $(ZIP_PATH)$(NC)"
	@ls -lh "$(ZIP_PATH)"

zip: $(ZIP_PATH)

$(DMG_PATH): $(APP_TICKET) $(DMG_PACKAGER) $(NOTARIZE_SCRIPT) $(RELEASE_ENV_SCRIPT)
	@$(REQUIRE_APP_TICKET)
	@echo "$(BLUE)Creating DMG package...$(NC)"
	@mkdir -p "$(NOTARIZE_ANSWER_DIR)"
	@$(NOTARIZE_ENV) bash "$(DMG_PACKAGER)" "$(APP_BUNDLE)" Resources/AppIcon.icns \
		"$(PACKAGE_WORK_DIR)" "$(DMG_NOTARIZE_ANSWER)" "$(DMG_PATH)"
	@echo "$(GREEN)Created: $(DMG_PATH)$(NC)"
	@ls -lh "$(DMG_PATH)"

dmg: $(DMG_PATH)

dist: zip dmg
	@echo ""
	@echo "$(GREEN)Distribution packages ready:$(NC)"
	@echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
	@ls -lh "$(DIST_DIR)/"*.zip "$(DIST_DIR)/"*.dmg 2>/dev/null || true
	@echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

# --- Release & Homebrew Cask ---

# Fails before credential checks so a missing `timeout` reports accurately.
check-release-tools:
	@$(RELEASE_PREFLIGHT) tools

preflight:
	@$(RELEASE_PREFLIGHT) all "$(VERSION)" "$(REMOTE_TAG_TIMEOUT)"

# Signed annotated tags are required by release verification and GitHub release creation.
tag:
	@echo "$(BLUE)Creating git tag v$(VERSION)...$(NC)"
	@git tag -s -a "v$(VERSION)" -m "Release v$(VERSION)"
	@echo "$(GREEN)Created tag: v$(VERSION)$(NC)"

tag-push: tag
	@echo "$(BLUE)Pushing tag to origin...$(NC)"
	@git push origin "v$(VERSION)"
	@echo "$(GREEN)Pushed tag: v$(VERSION)$(NC)"

# Pass notes via environment so quotes or backticks are never expanded by Make.
export NOTES NOTES_FILE

# Single authority for release notes; stops before Apple waits or tag push.
check-release-notes:
	@if [ -n "$$NOTES_FILE" ] && [ ! -f "$$NOTES_FILE" ]; then \
		echo "$(RED)ERROR: NOTES_FILE not found: $$NOTES_FILE$(NC)"; \
		exit 1; \
	elif [ -z "$$NOTES_FILE" ] && [ -z "$$NOTES" ]; then \
		echo "$(RED)ERROR: Provide NOTES='...' or NOTES_FILE=path$(NC)"; \
		exit 1; \
	fi

# Usage: make release NOTES="..." or make release NOTES_FILE=path
release: check-release-notes dist tag-push _gh-release cask

_gh-release: check-release-notes
	@echo "$(BLUE)Creating GitHub release...$(NC)"
	@if [ -n "$$NOTES_FILE" ]; then \
		set -- --notes-file "$$NOTES_FILE"; \
	else \
		set -- --notes "$$NOTES"; \
	fi; \
	gh release create "v$(VERSION)" \
		--title "$(APP_NAME) v$(VERSION)" \
		"$$@" \
		"$(ZIP_PATH)" \
		"$(DMG_PATH)"
	@echo ""
	@echo "$(GREEN)Released: $(REPO_URL)/releases/tag/v$(VERSION)$(NC)"

cask:
	@echo "$(BLUE)Publishing the Homebrew cask for v$(VERSION)...$(NC)"
	@$(HOMEBREW_CASK_SCRIPT) publish
	@echo "$(GREEN)Install: brew install --cask $(HOMEBREW_TAP)/$(HOMEBREW_CASK_TOKEN)$(NC)"

cask-check:
	@echo "$(BLUE)Checking the Homebrew cask template...$(NC)"
	@$(HOMEBREW_CASK_SCRIPT) check

cask-render:
	@mkdir -p "$(CASK_RENDER_DIR)"
	@$(HOMEBREW_CASK_SCRIPT) render "$(CASK_RENDER_DIR)/$(HOMEBREW_CASK_TOKEN).rb"

# Fails fast on missing notes before `clean` discards build outputs or Apple waits start.
# Usage: make ship VERSION=1.2.0 NOTES="..." (or NOTES_FILE=CHANGELOG.md)
ship: check-release-notes clean preflight test notarize release
	@echo ""
	@echo "$(GREEN)━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━$(NC)"
	@echo "$(GREEN)  SHIP COMPLETE: $(APP_NAME) v$(VERSION)$(NC)"
	@echo "$(GREEN)━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━$(NC)"
	@echo ""
	@echo "  Release URL: $(REPO_URL)/releases/tag/v$(VERSION)"
	@echo ""
	@echo "  Artifacts:"
	@ls -lh "$(DIST_DIR)/"*.zip "$(DIST_DIR)/"*.dmg 2>/dev/null | awk '{print "    " $$9 " (" $$5 ")"}'
	@echo ""
