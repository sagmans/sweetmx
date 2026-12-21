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
# Environment: requires unlocked macOS session, Accessibility permission, jq, perl, swiftc, screencapture.
# Exit: 0 when all selected checks pass; 1 on locked screen, missing tool, unknown check, or failure.
set -euo pipefail

readonly CHECKS=(tile_three tile_and_restore float app_killed sigterm crash permission stopped_app stranded stranded_restart release_program timing hotkeys_defaults hotkeys_reload hotkeys_unbound_text hotkeys_switch_off hotkeys_launcher hotkeys_timing grid_switch zoom_create grid_empty_cell app_search_workspace clipboard_paste_zoomed quit_zoomed_restore close_hidden_sibling select_and_send_no_focused_ui sigkill_multi_workspace_rescue native_fullscreen_roundtrip app_rule_placement display_reconcile_smoke multi_display_synced screen_lock_and_overlap_heal fullscreen_restart_preserves_session stalled_app_restart_preserves_session)
readonly REQUIRED_TOOLS=(jq perl swiftc screencapture)

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
readonly here
# shellcheck source=scripts/wm-live/lib.sh
. "$here/lib.sh"
# shellcheck source=scripts/wm-live/lib-assertions.sh
. "$here/lib-assertions.sh"
# shellcheck source=scripts/wm-live/lib-apps.sh
. "$here/lib-apps.sh"
# shellcheck source=scripts/wm-live/checks-tiling.sh
. "$here/checks-tiling.sh"
# shellcheck source=scripts/wm-live/checks-hotkeys.sh
. "$here/checks-hotkeys.sh"
# shellcheck source=scripts/wm-live/checks-workspaces.sh
. "$here/checks-workspaces.sh"
# shellcheck source=scripts/wm-live/checks-focus.sh
. "$here/checks-focus.sh"
# shellcheck source=scripts/wm-live/checks-daily.sh
. "$here/checks-daily.sh"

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
	end_started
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
	end_started
done

if [[ "$failures" -gt 0 ]]; then
	printf '❌ wm-live: %s live check(s) failed\n' "$failures" >&2
	exit 1
fi
printf 'Window manager live checks OK\n'
