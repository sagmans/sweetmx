#!/usr/bin/env bash
# Live checks for the window manager: tile real windows with a development
# build and judge the result from outside, through `wmctl` and the window
# server. They prove what no scenario file can: that real windows take the
# frames the model gives them, and that every window comes back.
#
# They need an unlocked screen and a terminal that may control this Mac
# (Privacy & Security settings), so no hook runs them. Run them before a push
# that changes how windows are found, moved or restored; see docs/TESTING.md.
# Usage: scripts/wm-live/run.sh [check...]   (make wm-live CHECKS="...")
#        WM_LIVE_EVIDENCE=<folder> sets where the screenshot goes.
set -euo pipefail

readonly CHECKS=(tile_three tile_and_restore float app_killed sigterm crash permission stopped_app release_program timing)
readonly REQUIRED_TOOLS=(jq perl swiftc screencapture)

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
readonly here
# shellcheck source=scripts/wm-live/checks.sh
. "$here/checks.sh"

for tool in "${REQUIRED_TOOLS[@]}"; do
	command -v "$tool" >/dev/null 2>&1 || {
		printf '❌ wm-live: %s is not installed\n' "$tool" >&2
		exit 1
	}
done

scratch=$(mktemp -d "${TMPDIR:-/tmp}/wm-live.XXXXXX")
# Ends everything a check started, by process ID, and removes only the folder
# this run made.
cleanup() {
	stop_app
	local pid
	for pid in "${started_pids[@]:-}"; do
		[[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
	done
	case "$scratch" in
	*/wm-live.*) rm -rf -- "$scratch" ;;
	esac
}
trap cleanup EXIT

swift build >&2
bin_dir=$(swift build --show-bin-path)
swiftc -O -o "$scratch/probe" "$here/probe.swift" >&2

if ! probe locked; then
	printf '❌ wm-live: the screen is locked; no window can be reached. Unlock it and run again.\n' >&2
	exit 1
fi

if [[ $# -gt 0 ]]; then
	selected=("$@")
else
	selected=("${CHECKS[@]}")
fi
failures=0
for check in "${selected[@]}"; do
	if ! declare -F "check_$check" >/dev/null; then
		printf '❌ wm-live: no check named %s (known: %s)\n' "$check" "${CHECKS[*]}" >&2
		exit 1
	fi
	if "check_$check"; then
		printf 'ok   %s\n' "$check"
	else
		failures=$((failures + 1))
	fi
	# Each check starts from nothing: no build, no helper window.
	stop_app
	for pid in "${started_pids[@]:-}"; do
		[[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
	done
	started_pids=()
done

if [[ "$failures" -gt 0 ]]; then
	printf '❌ wm-live: %s live check(s) failed\n' "$failures" >&2
	exit 1
fi
printf 'Window manager live checks OK\n'
