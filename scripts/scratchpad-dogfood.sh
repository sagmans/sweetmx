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
#
# Environment: requires macOS with Retina display, Screen Recording permission,
# swift, jq, timeout, stat, id, and tr. DOGFOOD_OUT must stay outside live
# Application Support/SweetMX and any pre-existing directory must be user-owned 0700.
# Exit: propagates the debug runner exit status (0 on all passed); 1 on safety or missing-output failures.
set -euo pipefail

readonly DEFAULT_OUT_DIR='.build/scratchpad-dogfood/latest'
readonly RUN_TIMEOUT_SECONDS=240
readonly PRIVATE_DIR_MODE='0700'

fail() {
	printf '❌ scratchpad-dogfood: %s\n' "$1" >&2
	exit 1
}

strip_trailing_slashes() {
	local p="$1"
	while [[ ${#p} -gt 1 && "$p" == */ ]]; do
		p="${p%/}"
	done
	printf '%s' "$p"
}

# Resolves the deepest existing ancestor through symlinks while rejecting traversal
# segments so symlinked or not-yet-created output paths cannot target live user data.
resolve_canonical_future_path() {
	local target
	target=$(strip_trailing_slashes "$1")
	if [[ "$target" != /* ]]; then
		target="$PWD/$target"
	fi
	local suffix=''
	local probe="$target"
	while [[ ! -e "$probe" && ! -L "$probe" && "$probe" != "/" ]]; do
		local base
		base=$(basename -- "$probe")
		if [[ -n "$suffix" ]]; then
			suffix="$base/$suffix"
		else
			suffix="$base"
		fi
		probe=$(dirname -- "$probe")
	done
	if [[ -L "$probe" && ! -e "$probe" ]]; then
		fail "refusing dangling symlink in path: $probe"
	fi
	case "/$suffix/" in
	*/../* | */./*)
		fail "refusing non-normalized traversal in non-existent path: $1"
		;;
	esac
	local resolved_base
	if [[ -d "$probe" ]]; then
		resolved_base=$(cd -- "$probe" && pwd -P) || fail "cannot resolve directory: $probe"
	else
		local parent base
		parent=$(dirname -- "$probe")
		base=$(basename -- "$probe")
		resolved_base=$(cd -- "$parent" && pwd -P) || fail "cannot resolve parent directory: $parent"
		resolved_base="${resolved_base%/}/$base"
	fi
	if [[ -n "$suffix" ]]; then
		printf '%s/%s' "${resolved_base%/}" "$suffix"
	else
		printf '%s' "$resolved_base"
	fi
}

# Compare lowercased paths because macOS default APFS volumes are case-insensitive.
assert_outside_live_data() {
	local candidate live_root
	candidate=$(printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]')
	live_root=$(printf '%s' "$2" | LC_ALL=C tr '[:upper:]' '[:lower:]')
	if [[ "$candidate" == "$live_root" || "$candidate" == "$live_root/"* ]]; then
		fail "refusing output directory inside live SweetMX Application Support: $1"
	fi
}

# Existing output dirs must be user-owned mode 0700 so screenshots and text metrics
# are never written into a symlinked or shared directory.
verify_existing_private_dir() {
	local dir="$1"
	[[ ! -L "$dir" ]] || fail "refusing symlink output path: $dir"
	[[ -d "$dir" ]] || fail "output path exists and is not a directory: $dir"
	local owner mode my_uid
	my_uid=$(id -u)
	owner=$(stat -f '%u' "$dir") || fail "cannot stat output directory: $dir"
	mode=$(stat -f '%Mp%Lp' "$dir") || fail "cannot read mode of output directory: $dir"
	[[ "$owner" == "$my_uid" ]] || fail "refusing output directory not owned by current user: $dir"
	[[ "$mode" == "$PRIVATE_DIR_MODE" ]] || fail "refusing existing output directory with mode $mode (expected $PRIVATE_DIR_MODE): $dir"
}

for tool in swift jq timeout stat id tr; do
	command -v "$tool" >/dev/null 2>&1 || fail "$tool is not installed"
done

caller_pwd="$PWD"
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

out_dir=$(strip_trailing_slashes "${DOGFOOD_OUT:-$repo_root/$DEFAULT_OUT_DIR}")
[[ -n "$out_dir" ]] || fail "output path must not be empty"
if [[ "$out_dir" != /* ]]; then
	out_dir=$(strip_trailing_slashes "$caller_pwd/$out_dir")
fi

resolved_live=$(resolve_canonical_future_path "$HOME/Library/Application Support/SweetMX")
resolved_pre_out=$(resolve_canonical_future_path "$out_dir")
assert_outside_live_data "$resolved_pre_out" "$resolved_live"

if [[ -e "$out_dir" || -L "$out_dir" ]]; then
	verify_existing_private_dir "$out_dir"
else
	parent_dir=$(dirname -- "$out_dir")
	mkdir -p -- "$parent_dir"
	mkdir -m "$PRIVATE_DIR_MODE" -- "$out_dir"
fi

resolved_out=$(cd -- "$out_dir" && pwd -P)
assert_outside_live_data "$resolved_out" "$resolved_live"

report_json="$resolved_out/report.json"
summary_txt="$resolved_out/summary.txt"
for stale in "$report_json" "$summary_txt"; do
	[[ ! -L "$stale" ]] || fail "refusing symlink report file: $stale"
	rm -f -- "$stale"
done

filter_csv=''
if [[ $# -gt 0 ]]; then
	joined=$(printf ',%s' "$@")
	filter_csv="${joined#,}"
fi

printf 'Building debug SweetMX...\n'
swift build --product SweetMX

bin_dir=$(swift build --show-bin-path)
app_bin="$bin_dir/SweetMX"
[[ -x "$app_bin" ]] || fail "debug binary missing at $app_bin"

printf 'Running real-app Quick Scratchpad dogfood suite (output: %s)...\n' "$resolved_out"
status=0
SWEETMX_SCRATCHPAD_DOGFOOD_DIR="$work_dir" \
	SWEETMX_SCRATCHPAD_DOGFOOD_OUT="$resolved_out" \
	SWEETMX_SCRATCHPAD_DOGFOOD_FILTER="$filter_csv" \
	timeout "$RUN_TIMEOUT_SECONDS" "$app_bin" || status=$?

[[ -s "$report_json" ]] || fail "dogfood run produced no report.json (exit $status)"

if [[ -f "$summary_txt" ]]; then
	cat "$summary_txt"
fi

jq -r '
	"JSON Report: \(.summary.passedScenarios)/\(.summary.totalScenarios) scenarios passed, \(.summary.passedMetrics)/\(.summary.totalMetrics) metrics passed"
' "$report_json"

exit "$status"
