#!/usr/bin/env bash
# Runs the isolated real-app Quick Scratchpad dogfooding suite against a debug
# build of SweetMX, capturing live TextKit/SwiftUI geometry metrics and @2x
# Retina screenshots without touching any running SweetMX process, Application
# Support folder, or saved UserDefaults.
#
# Usage:
#   scripts/scratchpad-dogfood.sh [scenario-filter...]
#   DOGFOOD_OUT=/path/to/dir make scratchpad-dogfood
#   make scratchpad-dogfood SCENARIOS="D01,D05"
set -euo pipefail

readonly DEFAULT_OUT_DIR='.build/scratchpad-dogfood/latest'
readonly RUN_TIMEOUT_SECONDS=240
readonly PRIVATE_DIR_MODE=700

fail() {
	printf '❌ scratchpad-dogfood: %s\n' "$1" >&2
	exit 1
}

for tool in swift jq timeout; do
	command -v "$tool" >/dev/null 2>&1 || fail "$tool is not installed"
done

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repo_root=$(cd -- "$script_dir/.." && pwd -P)
cd "$repo_root"

work_dir=$(mktemp -d "${TMPDIR:-/tmp}/sweetmx-scratchpad-dogfood.XXXXXX")
chmod "$PRIVATE_DIR_MODE" "$work_dir"

# shellcheck disable=SC2329  # invoked by the EXIT trap below
cleanup() {
	case "$work_dir" in
	*/sweetmx-scratchpad-dogfood.*) rm -rf -- "$work_dir" ;;
	esac
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

out_dir="${DOGFOOD_OUT:-$repo_root/$DEFAULT_OUT_DIR}"
if [[ -L "$out_dir" ]]; then
	fail "refusing symlink output path: $out_dir"
fi
mkdir -p "$out_dir"
chmod "$PRIVATE_DIR_MODE" "$out_dir"

filter_csv=''
if [[ $# -gt 0 ]]; then
	filter_csv=$(
		IFS=,
		printf '%s' "$*"
	)
fi

printf 'Building debug SweetMX...\n'
swift build --product SweetMX

bin_dir=$(swift build --show-bin-path)
app_bin="$bin_dir/SweetMX"
[[ -x "$app_bin" ]] || fail "debug binary missing at $app_bin"

printf 'Running real-app Quick Scratchpad dogfood suite (output: %s)...\n' "$out_dir"
status=0
SWEETMX_SCRATCHPAD_DOGFOOD_DIR="$work_dir" \
	SWEETMX_SCRATCHPAD_DOGFOOD_OUT="$out_dir" \
	SWEETMX_SCRATCHPAD_DOGFOOD_FILTER="$filter_csv" \
	timeout "$RUN_TIMEOUT_SECONDS" "$app_bin" || status=$?

report_json="$out_dir/report.json"
summary_txt="$out_dir/summary.txt"
[[ -s "$report_json" ]] || fail "dogfood run produced no report.json (exit $status)"

if [[ -f "$summary_txt" ]]; then
	cat "$summary_txt"
fi

jq -r '
	"JSON Report: \(.summary.passedScenarios)/\(.summary.totalScenarios) scenarios passed, \(.summary.passedMetrics)/\(.summary.totalMetrics) metrics passed"
' "$report_json"

exit "$status"
