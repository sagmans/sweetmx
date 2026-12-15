#!/usr/bin/env bash
# Runs the 6-point pre-flight release verification. When invoked by `make preflight`
# with `--prereqs-checked`, skips re-running tool, signing certificate, and notarization
# credential checks that Make already verified; standalone runs verify every check directly.
# Extracted from release.mk so git-tag and timeout logic stay under shellcheck
# and shfmt instead of running as unlinted inline Make shell text.
#
# Usage: scripts/release-preflight.sh [--prereqs-checked] <version> <notarize-profile> <remote-tag-timeout>
set -euo pipefail

# `git ls-remote --exit-code` status for "no such ref".
readonly GIT_NO_SUCH_REF=2
readonly TOTAL_CHECKS=6
readonly DEFAULT_RELEASE_TOOLS=(gh jq timeout)
readonly DEFAULT_TEAM_ID='6C96BU4M82'
readonly DEFAULT_DEVELOPER_ID_NAME='Developer ID Application: Ahmet Sercan Sagman'
readonly DEFAULT_NOTARIZE_CREDS_TIMEOUT=60
readonly DEFAULT_NOTARIZE_CREDS_KILL_AFTER=5
readonly RED=$'\033[0;31m'
readonly GREEN=$'\033[0;32m'
readonly YELLOW=$'\033[0;33m'
readonly BLUE=$'\033[0;34m'
readonly NC=$'\033[0m'
readonly RULE='━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'

check_release_tools() {
	local tool
	for tool in "${DEFAULT_RELEASE_TOOLS[@]}"; do
		if command -v "$tool" >/dev/null 2>&1; then
			printf '%sOK: %s available%s\n' "$GREEN" "$tool" "$NC"
		else
			printf '%sERROR: %s not found%s\n' "$RED" "$tool" "$NC" >&2
			printf '%sSee RELEASE.md, section Required Tools%s\n' "$YELLOW" "$NC" >&2
			exit 1
		fi
	done
}

check_signing_cert() {
	local team_id="${TEAM_ID:-$DEFAULT_TEAM_ID}"
	local developer_id="${DEVELOPER_ID:-${DEFAULT_DEVELOPER_ID_NAME} (${team_id})}"
	local identities
	identities="$(security find-identity -v -p codesigning)"
	if grep -qF -- "$team_id" <<<"$identities"; then
		printf '%sOK: Developer ID certificate found%s\n' "$GREEN" "$NC"
		grep -F -- "$team_id" <<<"$identities"
	else
		printf '%sERROR: Developer ID certificate not found!%s\n' "$RED" "$NC" >&2
		printf '%sExpected: %s%s\n' "$YELLOW" "$developer_id" "$NC" >&2
		exit 1
	fi
}

check_notarize_creds() {
	local notarize_profile="$1"
	local creds_timeout="${NOTARIZE_CREDS_TIMEOUT:-$DEFAULT_NOTARIZE_CREDS_TIMEOUT}"
	local kill_after="${NOTARIZE_CREDS_KILL_AFTER:-$DEFAULT_NOTARIZE_CREDS_KILL_AFTER}"
	if timeout -k "$kill_after" "$creds_timeout" \
		xcrun notarytool history --keychain-profile "$notarize_profile" >/dev/null; then
		printf '%sOK: profile %s is accepted by Apple%s\n' "$GREEN" "$notarize_profile" "$NC"
	else
		printf '%sERROR: profile %s failed the check (limit %ss); the cause is above%s\n' \
			"$RED" "$notarize_profile" "$creds_timeout" "$NC" >&2
		printf '%sSee RELEASE.md, section 2 (Notarization Credentials)%s\n' "$YELLOW" "$NC" >&2
		exit 1
	fi
}

main() {
	local prereqs_checked=false
	if [ "${1:-}" = '--prereqs-checked' ]; then
		prereqs_checked=true
		shift
	fi
	if [ "$#" -ne 3 ]; then
		printf 'release-preflight: usage: %s [--prereqs-checked] <version> <notarize-profile> <remote-tag-timeout>\n' "$0" >&2
		exit 2
	fi
	local version="$1" notarize_profile="$2" remote_tag_timeout="$3"

	printf '\n%sRunning pre-flight checks...%s\n%s\n\n' "$BLUE" "$NC" "$RULE"

	printf '%s[1/%d] Git status...%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	if [ -n "$(git status --porcelain)" ]; then
		printf '%sWARNING: Uncommitted changes detected%s\n' "$YELLOW" "$NC"
		git status --short
	else
		printf '%sOK: Working tree clean%s\n' "$GREEN" "$NC"
	fi
	printf '\n'

	printf '%s[2/%d] Version check...%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	printf 'Current version: %s\n' "$version"
	if [ "$prereqs_checked" = false ] && ! command -v timeout >/dev/null 2>&1; then
		printf '%sERROR: timeout not found%s\n' "$RED" "$NC" >&2
		printf '%sSee RELEASE.md, section Required Tools%s\n' "$YELLOW" "$NC" >&2
		exit 1
	fi
	# Stop before the long build and Apple waits when the tag already exists
	# locally or on origin. --foreground keeps git able to ask for a passphrase.
	local remote=0
	timeout --foreground "$remote_tag_timeout" git ls-remote --exit-code --tags origin -- \
		"refs/tags/v$version" >/dev/null || remote=$?
	if git rev-parse -q --verify "refs/tags/v$version" >/dev/null || [ "$remote" -eq 0 ]; then
		printf '%sERROR: Tag v%s already exists!%s\n' "$RED" "$version" "$NC"
		printf '%sUse: make version-bump V=x.y.z%s\n' "$YELLOW" "$NC"
		exit 1
	elif [ "$remote" -ne "$GIT_NO_SUCH_REF" ]; then
		printf '%sERROR: could not ask origin for tag v%s (git exit %d, limit %ss)%s\n' \
			"$RED" "$version" "$remote" "$remote_tag_timeout" "$NC"
		exit 1
	else
		printf '%sOK: Tag v%s available%s\n' "$GREEN" "$version" "$NC"
	fi
	printf '\n'

	printf '%s[3/%d] Release tools...%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	if [ "$prereqs_checked" = true ]; then
		printf '%sOK: Checked above%s\n' "$GREEN" "$NC"
	else
		check_release_tools
	fi
	local auth_status
	auth_status="$(gh auth status 2>&1 || true)"
	printf '%s\n' "$auth_status" | sed -n '1,2p'
	printf '\n'

	printf '%s[4/%d] Code signing certificate...%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	if [ "$prereqs_checked" = true ]; then
		printf '%sOK: Checked above%s\n\n' "$GREEN" "$NC"
	else
		check_signing_cert
		printf '\n'
	fi

	printf '%s[5/%d] Notarization credentials...%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	printf 'Profile: %s\n' "$notarize_profile"
	if [ "$prereqs_checked" = true ]; then
		printf '%sOK: Checked above%s\n\n' "$GREEN" "$NC"
	else
		check_notarize_creds "$notarize_profile"
		printf '\n'
	fi

	printf '%s[6/%d] Swift toolchain...%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	local swift_ver
	swift_ver="$(swift --version)"
	printf '%s\n' "$swift_ver" | sed -n '1p'
	printf '%sOK%s\n\n' "$GREEN" "$NC"

	printf '%s\n%sPre-flight checks complete%s\n\n' "$RULE" "$GREEN" "$NC"
}

main "$@"
