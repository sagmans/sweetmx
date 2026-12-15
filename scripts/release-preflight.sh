#!/usr/bin/env bash
# Single authority for release tool, signing certificate, notarization
# credential, and full 6-point pre-flight checks. Invoked by release.mk via
# RELEASE_PREFLIGHT so all configuration stays in release.mk while every check
# runs under shellcheck and shfmt.
#
# Usage:
#   RELEASE_TOOLS=... TEAM_ID=... DEVELOPER_ID=... NOTARIZE_PROFILE=... \
#   NOTARIZE_CREDS_TIMEOUT=... NOTARIZE_CREDS_KILL_AFTER=... \
#     scripts/release-preflight.sh <tools|cert|notarize-creds>
#     scripts/release-preflight.sh all <version> <remote-tag-timeout>
set -euo pipefail

# `git ls-remote --exit-code` status for "no such ref".
readonly GIT_NO_SUCH_REF=2
readonly TOTAL_CHECKS=6
readonly RED=$'\033[0;31m'
readonly GREEN=$'\033[0;32m'
readonly YELLOW=$'\033[0;33m'
readonly BLUE=$'\033[0;34m'
readonly NC=$'\033[0m'
readonly RULE='━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'

require_env() {
	local name="$1"
	if [ -z "${!name:-}" ]; then
		printf 'release-preflight: required environment variable %s is unset (run via release.mk)\n' "$name" >&2
		exit 2
	fi
}

check_release_tools() {
	require_env RELEASE_TOOLS
	local -a tools=()
	read -r -a tools <<<"$RELEASE_TOOLS"
	if [ "${#tools[@]}" -eq 0 ]; then
		printf 'release-preflight: RELEASE_TOOLS must list at least one tool\n' >&2
		exit 2
	fi
	local tool
	for tool in "${tools[@]}"; do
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
	require_env TEAM_ID
	require_env DEVELOPER_ID
	local identities
	identities="$(security find-identity -v -p codesigning)"
	if grep -qF -- "$TEAM_ID" <<<"$identities"; then
		printf '%sOK: Developer ID certificate found%s\n' "$GREEN" "$NC"
		grep -F -- "$TEAM_ID" <<<"$identities"
	else
		printf '%sERROR: Developer ID certificate not found!%s\n' "$RED" "$NC" >&2
		printf '%sExpected: %s%s\n' "$YELLOW" "$DEVELOPER_ID" "$NC" >&2
		printf '\nTo fix:\n  1. Open Keychain Access\n  2. Import your Developer ID certificate\n  3. Or download from Apple Developer portal\n' >&2
		exit 1
	fi
}

check_notarize_creds() {
	require_env NOTARIZE_PROFILE
	require_env NOTARIZE_CREDS_TIMEOUT
	require_env NOTARIZE_CREDS_KILL_AFTER
	# notarytool's own error output stays visible so missing profiles, revoked keys,
	# and dead networks remain distinguishable.
	if timeout -k "$NOTARIZE_CREDS_KILL_AFTER" "$NOTARIZE_CREDS_TIMEOUT" \
		xcrun notarytool history --keychain-profile "$NOTARIZE_PROFILE" >/dev/null; then
		printf '%sOK: profile %s is accepted by Apple%s\n' "$GREEN" "$NOTARIZE_PROFILE" "$NC"
	else
		printf '%sERROR: profile %s failed the check (limit %ss); the cause is above%s\n' \
			"$RED" "$NOTARIZE_PROFILE" "$NOTARIZE_CREDS_TIMEOUT" "$NC" >&2
		printf '%sSee RELEASE.md, section 2 (Notarization Credentials)%s\n' "$YELLOW" "$NC" >&2
		exit 1
	fi
}

run_all() {
	if [ "$#" -ne 2 ]; then
		printf 'release-preflight: usage: %s all <version> <remote-tag-timeout>\n' "$0" >&2
		exit 2
	fi
	local version="$1" remote_tag_timeout="$2"

	printf '\n%sRunning pre-flight checks...%s\n%s\n\n' "$BLUE" "$NC" "$RULE"

	# Verify required tools first so `timeout` and `gh` exist before checks use them.
	printf '%s[1/%d] Release tools...%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	check_release_tools
	local auth_status
	auth_status="$(gh auth status 2>&1 || true)"
	printf '%s\n' "$auth_status" | sed -n '1,2p'
	printf '\n'

	printf '%s[2/%d] Code signing certificate...%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	check_signing_cert
	printf '\n'

	printf '%s[3/%d] Notarization credentials...%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	printf 'Profile: %s\n' "${NOTARIZE_PROFILE:-}"
	check_notarize_creds
	printf '\n'

	printf '%s[4/%d] Git status...%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	if [ -n "$(git status --porcelain)" ]; then
		printf '%sWARNING: Uncommitted changes detected%s\n' "$YELLOW" "$NC"
		git status --short
	else
		printf '%sOK: Working tree clean%s\n' "$GREEN" "$NC"
	fi
	printf '\n'

	printf '%s[5/%d] Version check...%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	printf 'Current version: %s\n' "$version"
	# Stop before the long build and Apple waits when the tag already exists
	# locally or on origin. --foreground keeps git able to ask for a passphrase.
	local remote=0
	timeout --foreground "$remote_tag_timeout" git ls-remote --exit-code --tags -- origin \
		"refs/tags/v$version" >/dev/null || remote=$?
	if git rev-parse -q --verify "refs/tags/v$version" >/dev/null || [ "$remote" -eq 0 ]; then
		printf '%sERROR: Tag v%s already exists!%s\n' "$RED" "$version" "$NC" >&2
		printf '%sUse: make version-bump V=x.y.z%s\n' "$YELLOW" "$NC" >&2
		exit 1
	elif [ "$remote" -ne "$GIT_NO_SUCH_REF" ]; then
		printf '%sERROR: could not ask origin for tag v%s (git exit %d, limit %ss)%s\n' \
			"$RED" "$version" "$remote" "$remote_tag_timeout" "$NC" >&2
		exit 1
	else
		printf '%sOK: Tag v%s available%s\n' "$GREEN" "$version" "$NC"
	fi
	printf '\n'

	printf '%s[6/%d] Swift toolchain...%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	local swift_ver
	swift_ver="$(swift --version)"
	printf '%s\n' "$swift_ver" | sed -n '1p'
	printf '%sOK%s\n\n' "$GREEN" "$NC"

	printf '%s\n%sPre-flight checks complete%s\n\n' "$RULE" "$GREEN" "$NC"
}

main() {
	local cmd="${1:-}"
	if [ "$#" -lt 1 ]; then
		printf 'release-preflight: usage: %s <tools|cert|notarize-creds|all> [args...]\n' "$0" >&2
		exit 2
	fi
	shift
	case "$cmd" in
	tools)
		printf '%sChecking release tools...%s\n' "$BLUE" "$NC"
		check_release_tools
		;;
	cert)
		printf '%sChecking Developer ID certificate...%s\n' "$BLUE" "$NC"
		check_signing_cert
		;;
	notarize-creds)
		printf '%sChecking notarization credentials...%s\n' "$BLUE" "$NC"
		check_notarize_creds
		;;
	all)
		run_all "$@"
		;;
	*)
		printf 'release-preflight: unknown command: %s\n' "$cmd" >&2
		exit 2
		;;
	esac
}

main "$@"
