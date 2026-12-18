#!/usr/bin/env bash
# Generates local LLVM code coverage reports and shields.io badge JSON for SweetMX.
# Replaces the standalone Python badge script so coverage reporting and badge
# generation share one test run and use jq without requiring a Python runtime.
#
# Usage: ./scripts/coverage-report.sh [options]
#
# Options:
#   --badge         Generate shields.io coverage badge JSON (writes coverage-badge.json)
#   --json          Output raw LLVM coverage JSON
#   --html          Generate HTML coverage report (opens in browser)
#   --summary       Show only the summary line
#   --help          Show this help message
#
# Environment: requires swift, xcrun llvm-cov, and jq (for --badge only).
# Exit: 0 on success; 1 on missing tools/data or test failure; 2 on unknown option.
set -euo pipefail

readonly GREEN=$'\033[0;32m'
readonly CYAN=$'\033[0;36m'
readonly NC=$'\033[0m'

readonly HTML_DIR='.build/coverage-html'
readonly IGNORE_REGEX='.build|Tests'
readonly BADGE_OUTPUT_PATH='coverage-badge.json'
readonly BADGE_SCHEMA_VERSION=1
readonly BADGE_LABEL='coverage'
readonly COLOR_BRIGHTGREEN_MIN=80
readonly COLOR_GREEN_MIN=60
readonly COLOR_YELLOW_MIN=40
readonly COLOR_ORANGE_MIN=20

test_log=''
tmp_badge=''

cleanup() {
	if [ -n "$test_log" ]; then
		rm -f -- "$test_log"
	fi
	if [ -n "$tmp_badge" ]; then
		rm -f -- "$tmp_badge"
	fi
}
trap cleanup EXIT

usage() {
	cat <<'EOF'
Usage: ./scripts/coverage-report.sh [options]

Options:
  --badge         Generate shields.io coverage badge JSON (writes coverage-badge.json)
  --json          Output raw LLVM coverage JSON
  --html          Generate HTML coverage report (opens in browser)
  --summary       Show only the summary line
  --help          Show this help message
EOF
}

emit_badge() {
	# `main` verifies jq before running the coverage test suite so missing jq fails fast.
	local coverage_path
	coverage_path="$(swift test --show-codecov-path)"
	if [ -z "$coverage_path" ] || [ ! -f "$coverage_path" ]; then
		printf "Error: Coverage data not found. Run 'swift test --enable-code-coverage' first.\n" >&2
		exit 1
	fi

	# Count line coverage across /Sources/ only, excluding /Tests/ and /.build/.
	local coverage_pct
	coverage_pct="$(jq -r '
		[(.data // [])[] | (.files // [])[]
			| select((.filename // "") as $f
				| ($f | contains("/Sources/"))
				and (($f | contains("/Tests/")) | not)
				and (($f | contains("/.build/")) | not))
			| .summary.lines // {}]
		| {
			total: (map(.count // 0) | add // 0),
			covered: (map(.covered // 0) | add // 0)
		  }
		| if .total == 0 then 0 else (.covered / .total) * 100 end
	' "$coverage_path")"

	local badge_json
	badge_json="$(jq -n \
		--argjson pct "$coverage_pct" \
		--argjson schema "$BADGE_SCHEMA_VERSION" \
		--arg label "$BADGE_LABEL" \
		--argjson t_bright "$COLOR_BRIGHTGREEN_MIN" \
		--argjson t_green "$COLOR_GREEN_MIN" \
		--argjson t_yellow "$COLOR_YELLOW_MIN" \
		--argjson t_orange "$COLOR_ORANGE_MIN" \
		'{
			schemaVersion: $schema,
			label: $label,
			message: "\($pct | round)%",
			color: (
				if $pct >= $t_bright then "brightgreen"
				elif $pct >= $t_green then "green"
				elif $pct >= $t_yellow then "yellow"
				elif $pct >= $t_orange then "orange"
				else "red"
				end
			)
		}')"

	# Write via a same-directory temp file so coverage-badge.json updates atomically.
	tmp_badge="$(mktemp "./${BADGE_OUTPUT_PATH}.XXXXXX")"
	printf '%s\n' "$badge_json" >"$tmp_badge"
	mv -f -- "$tmp_badge" "$BADGE_OUTPUT_PATH"
	tmp_badge=''

	printf '%s\n' "$badge_json"
	printf '\nBadge JSON saved to: %s\n' "$BADGE_OUTPUT_PATH" >&2
	# LC_ALL=C keeps decimal output dot-separated regardless of user locale.
	LC_ALL=C printf 'Coverage: %.2f%%\n' "$coverage_pct" >&2
}

main() {
	local badge_output=false
	local json_output=false
	local html_output=false
	local summary_only=false

	local arg
	for arg in "$@"; do
		case "$arg" in
		--badge)
			badge_output=true
			;;
		--json)
			json_output=true
			;;
		--html)
			html_output=true
			;;
		--summary)
			summary_only=true
			;;
		--help)
			usage
			exit 0
			;;
		*)
			printf 'Error: unknown option: %s\n' "$arg" >&2
			usage >&2
			exit 2
			;;
		esac
	done

	if [ "$badge_output" = true ]; then
		command -v jq >/dev/null 2>&1 || {
			printf 'Error: jq is required for --badge (brew install jq)\n' >&2
			exit 1
		}
	fi

	# Keep stdout clean for machine-readable modes (--json and --badge); status goes to stderr.
	if [ "$json_output" = true ] || [ "$badge_output" = true ]; then
		printf '%sRunning tests with code coverage...%s\n' "$CYAN" "$NC" >&2
	else
		printf '%sRunning tests with code coverage...%s\n' "$CYAN" "$NC"
	fi

	test_log="$(mktemp "${TMPDIR:-/tmp}/sweetmx-coverage.XXXXXX")"
	if ! swift test --enable-code-coverage >"$test_log" 2>&1; then
		cat "$test_log" >&2
		exit 1
	fi

	local bin_path profdata_path xctest_path
	bin_path="$(swift build --show-bin-path)"
	profdata_path="${bin_path}/codecov/default.profdata"
	xctest_path="${bin_path}/SweetMXPackageTests.xctest/Contents/MacOS/SweetMXPackageTests"

	if [ ! -f "$profdata_path" ]; then
		printf "Error: Coverage data not found. Run 'swift test --enable-code-coverage' first.\n" >&2
		exit 1
	fi

	if [ "$badge_output" = true ]; then
		emit_badge
		exit 0
	fi

	if [ "$json_output" = true ]; then
		local codecov_path
		codecov_path="$(swift test --show-codecov-path)"
		cat "$codecov_path"
		exit 0
	fi

	if [ "$html_output" = true ]; then
		mkdir -p "$HTML_DIR"
		xcrun llvm-cov show "$xctest_path" \
			-instr-profile="$profdata_path" \
			-ignore-filename-regex="$IGNORE_REGEX" \
			-format=html \
			-output-dir="$HTML_DIR"

		printf '%sHTML coverage report generated at: %s/index.html%s\n' "$GREEN" "$HTML_DIR" "$NC"
		open "$HTML_DIR/index.html"
		exit 0
	fi

	printf '\n%s=== Code Coverage Report ===%s\n\n' "$GREEN" "$NC"
	if [ "$summary_only" = true ]; then
		local report_out
		report_out="$(xcrun llvm-cov report "$xctest_path" \
			-instr-profile="$profdata_path" \
			-ignore-filename-regex="$IGNORE_REGEX" 2>&1)"
		printf '%s\n' "$report_out" | tail -n 1
	else
		xcrun llvm-cov report "$xctest_path" \
			-instr-profile="$profdata_path" \
			-ignore-filename-regex="$IGNORE_REGEX"
	fi

	printf '\n%sTip: Use --html for an interactive report or --badge for shields.io JSON%s\n' "$CYAN" "$NC"
}

main "$@"
