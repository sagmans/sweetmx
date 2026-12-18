#!/usr/bin/env bash
# Runs the 9-point Apple notarization readiness check against a signed bundle.
# Extracted from release.mk so the verification logic stays under shellcheck
# and shfmt instead of running as unlinted inline Make shell text.
#
# Based on Apple Developer Documentation:
# https://developer.apple.com/documentation/security/resolving-common-notarization-issues
#
# Usage: scripts/notary-check.sh <app-bundle>
# Environment: requires macOS codesign and spctl against a signed .app bundle.
# Exit: 0 when all checks pass (pre-notarization Gatekeeper warning allowed); 1 on failures or usage errors.
set -euo pipefail

readonly RED=$'\033[0;31m'
readonly GREEN=$'\033[0;32m'
readonly YELLOW=$'\033[0;33m'
readonly BLUE=$'\033[0;34m'
readonly NC=$'\033[0m'
readonly RULE='━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
readonly TOTAL_CHECKS=9

fail_usage() {
	printf 'notary-check: ERROR: %s\n' "$1" >&2
	exit 1
}

main() {
	[ "$#" -eq 1 ] || fail_usage "usage: $0 <app-bundle>"
	local app_bundle="$1"
	[ -d "$app_bundle" ] || fail_usage "app bundle not found: $app_bundle"

	printf '\n%s%s%s\n' "$BLUE" "$RULE" "$NC"
	printf '%s  NOTARIZATION READINESS CHECK                                   %s\n' "$BLUE" "$NC"
	printf '%s  Based on: Apple Developer Documentation                        %s\n' "$BLUE" "$NC"
	printf '%s%s%s\n\n' "$BLUE" "$RULE" "$NC"

	local pass=0 fail=0 warn=0
	local dvv_out dv_out entitlements
	# Collect all codesign outputs up front with `|| true` so every check reports in one pass.
	dvv_out="$(codesign -dvv "$app_bundle" 2>&1 || true)"
	dv_out="$(codesign -dv "$app_bundle" 2>&1 || true)"
	entitlements="$(codesign -d --entitlements :- "$app_bundle" 2>&1 || true)"

	printf '%s[1/%d] Code Signature Verification (--deep --strict)%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	if codesign -vvv --deep --strict "$app_bundle" 2>&1; then
		printf '%s  ✓ PASS: Code signature valid%s\n' "$GREEN" "$NC"
		pass=$((pass + 1))
	else
		printf '%s  ✗ FAIL: Code signature invalid%s\n' "$RED" "$NC"
		fail=$((fail + 1))
	fi
	printf '\n'

	printf '%s[2/%d] Developer ID Certificate%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	local authority
	authority="$(grep -m1 'Authority=Developer ID' <<<"$dvv_out" || true)"
	if [ -n "$authority" ]; then
		printf '%s  ✓ PASS: %s%s\n' "$GREEN" "$authority" "$NC"
		pass=$((pass + 1))
	else
		printf '%s  ✗ FAIL: Not signed with Developer ID certificate%s\n' "$RED" "$NC"
		fail=$((fail + 1))
	fi
	printf '\n'

	printf '%s[3/%d] Team Identifier%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	local team
	team="$(awk -F= '/TeamIdentifier=/{print $2; exit}' <<<"$dvv_out" || true)"
	if [ -n "$team" ] && [ "$team" != "not set" ]; then
		printf '%s  ✓ PASS: TeamIdentifier=%s%s\n' "$GREEN" "$team" "$NC"
		pass=$((pass + 1))
	else
		printf '%s  ✗ FAIL: TeamIdentifier not set%s\n' "$RED" "$NC"
		fail=$((fail + 1))
	fi
	printf '\n'

	printf '%s[4/%d] Hardened Runtime%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	local flags
	flags="$(grep -m1 'flags=' <<<"$dvv_out" || true)"
	if grep -q 'runtime' <<<"$flags"; then
		printf '%s  ✓ PASS: Hardened runtime enabled%s\n' "$GREEN" "$NC"
		printf '    %s\n' "$flags"
		pass=$((pass + 1))
	else
		printf '%s  ✗ FAIL: Hardened runtime NOT enabled%s\n' "$RED" "$NC"
		printf '    %s\n' "$flags"
		printf '%s    Fix: Add --options runtime to codesign%s\n' "$YELLOW" "$NC"
		fail=$((fail + 1))
	fi
	printf '\n'

	printf '%s[5/%d] Secure Timestamp%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	local timestamp signed_time
	timestamp="$(grep 'Timestamp=' <<<"$dvv_out" || true)"
	signed_time="$(grep 'Signed Time' <<<"$dvv_out" || true)"
	if [ -n "$timestamp" ]; then
		printf '%s  ✓ PASS: Secure timestamp present%s\n' "$GREEN" "$NC"
		printf '    %s\n' "$timestamp"
		pass=$((pass + 1))
	elif [ -n "$signed_time" ]; then
		printf '%s  ✗ FAIL: No secure timestamp (only Signed Time found)%s\n' "$RED" "$NC"
		printf '%s    Fix: Add --timestamp to codesign%s\n' "$YELLOW" "$NC"
		fail=$((fail + 1))
	else
		printf '%s  ✗ FAIL: No timestamp found%s\n' "$RED" "$NC"
		fail=$((fail + 1))
	fi
	printf '\n'

	printf '%s[6/%d] get-task-allow Entitlement (must NOT be present)%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	if grep -q 'get-task-allow.*true' <<<"$entitlements"; then
		printf '%s  ✗ FAIL: get-task-allow=true found (debug entitlement)%s\n' "$RED" "$NC"
		printf '%s    Fix: Remove get-task-allow or set to false%s\n' "$YELLOW" "$NC"
		printf '%s    This is injected by Xcode for debug builds%s\n' "$YELLOW" "$NC"
		fail=$((fail + 1))
	else
		printf '%s  ✓ PASS: get-task-allow not present%s\n' "$GREEN" "$NC"
		pass=$((pass + 1))
	fi
	printf '\n'

	printf '%s[7/%d] Entitlements Format (must NOT be binary plist)%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	# Apple notarization rejects binary-encoded entitlements; XML must be embedded instead.
	if grep -q 'bplist00' <<<"$entitlements"; then
		printf '%s  ✗ FAIL: Binary plist entitlements detected%s\n' "$RED" "$NC"
		printf '%s    Fix: Use XML format for entitlements file%s\n' "$YELLOW" "$NC"
		fail=$((fail + 1))
	else
		printf '%s  ✓ PASS: Entitlements are not binary plist%s\n' "$GREEN" "$NC"
		pass=$((pass + 1))
	fi
	printf '\n'

	printf '%s[8/%d] Ad-hoc Signature Check%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	local sig
	sig="$(awk -F= '/Signature=/{print $2; exit}' <<<"$dv_out" || true)"
	if [ "$sig" = "adhoc" ]; then
		printf '%s  ✗ FAIL: Ad-hoc signature detected%s\n' "$RED" "$NC"
		printf '%s    Fix: Sign with Developer ID certificate%s\n' "$YELLOW" "$NC"
		fail=$((fail + 1))
	else
		printf '%s  ✓ PASS: Not ad-hoc signed%s\n' "$GREEN" "$NC"
		pass=$((pass + 1))
	fi
	printf '\n'

	printf '%s[9/%d] Gatekeeper Assessment%s\n' "$BLUE" "$TOTAL_CHECKS" "$NC"
	local spctl_out spctl_exit=0
	spctl_out="$(spctl -a -vvv --type exec "$app_bundle" 2>&1)" || spctl_exit=$?
	if [ "$spctl_exit" -eq 0 ]; then
		printf '%s  ✓ PASS: Gatekeeper approved%s\n' "$GREEN" "$NC"
		printf '%s\n' "$spctl_out" | sed -n '1,2p' | sed 's/^/    /'
		pass=$((pass + 1))
	elif grep -q 'Unnotarized Developer ID' <<<"$spctl_out"; then
		printf '%s  ⚠ WARN: Signed but not yet notarized%s\n' "$YELLOW" "$NC"
		printf '%s\n' "$spctl_out" | sed -n '1,2p' | sed 's/^/    /'
		warn=$((warn + 1))
	else
		printf '%s  ✗ FAIL: Gatekeeper rejected%s\n' "$RED" "$NC"
		printf '%s\n' "$spctl_out" | sed -n '1,3p' | sed 's/^/    /'
		fail=$((fail + 1))
	fi
	printf '\n'

	printf '%s%s%s\n' "$BLUE" "$RULE" "$NC"
	printf '%s  SUMMARY%s\n' "$BLUE" "$NC"
	printf '%s%s%s\n\n' "$BLUE" "$RULE" "$NC"
	printf '  %sPASS: %d%s  %sWARN: %d%s  %sFAIL: %d%s\n\n' "$GREEN" "$pass" "$NC" "$YELLOW" "$warn" "$NC" "$RED" "$fail" "$NC"

	if [ "$fail" -eq 0 ]; then
		if [ "$warn" -eq 0 ]; then
			printf '%s  ✓ READY FOR NOTARIZATION%s\n' "$GREEN" "$NC"
		else
			printf '%s  ✓ READY FOR NOTARIZATION (warnings are expected before notarization)%s\n' "$GREEN" "$NC"
		fi
		printf '\n  Next step:\n    make notarize\n\n'
	else
		printf '%s  ✗ NOT READY - Fix the failures above%s\n\n' "$RED" "$NC"
		exit 1
	fi
}

main "$@"
