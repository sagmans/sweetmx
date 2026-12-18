#!/usr/bin/env bash
# Launcher shortcut, external window manager conflict, and TextEdit app harness
# helpers for live window manager checks; sourced by run.sh and check modules.
# Sourced-only library; functions return 0 on success and 1 on failure.

[[ -z "${WM_LIVE_APPS_LOADED:-}" ]] || return 0
WM_LIVE_APPS_LOADED=1

# shellcheck source=scripts/wm-live/lib.sh
[[ -n "${WM_LIVE_LIB_LOADED:-}" ]] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

readonly VK_RETURN=36
readonly VK_SPACE=49
readonly VK_ESCAPE=53
readonly TEXTEDIT=TextEdit
readonly OTHER_MANAGER=AeroSpace

textedit_pid=''

# open_launcher <mods> <label>: presses <mods>+Space and waits for SweetMX's launcher panel.
open_launcher() {
	local mods=$1 label=$2
	probe key "$VK_SPACE" "$mods" >/dev/null || return 1
	wait_for "$REACTION_SECONDS" probe has-panel "$app_pid" ||
		fail "$label did not open"
}

# dismiss_launcher <label>: presses Escape and waits for SweetMX's launcher panel to close.
dismiss_launcher() {
	local label=$1
	probe key "$VK_ESCAPE" 'none' >/dev/null || return 1
	wait_for "$REACTION_SECONDS" eval "! probe has-panel $app_pid" ||
		fail "Escape did not close $label"
}

# submit_launcher <label>: presses Return and waits for SweetMX's launcher panel to close.
submit_launcher() {
	local label=$1
	probe key "$VK_RETURN" 'none' >/dev/null || return 1
	wait_for "$REACTION_SECONDS" eval "! probe has-panel $app_pid" ||
		fail "$label did not close after Return"
}

# other_manager_active: succeeds when AeroSpace is running and answering.
other_manager_active() {
	pgrep -x "$OTHER_MANAGER" >/dev/null && aerospace list-windows --all >/dev/null 2>&1
}

# require_other_manager_permission <label>: fails closed before launching a
# regular app window if AeroSpace is active without WM_LIVE_USE_OTHER_MANAGER=1.
require_other_manager_permission() {
	local label=$1
	other_manager_active || return 0
	[[ "${WM_LIVE_USE_OTHER_MANAGER:-}" == 1 ]] ||
		fail "$OTHER_MANAGER is running and would also move $label's windows; set WM_LIVE_USE_OTHER_MANAGER=1 to let this check float those windows there"
}

# float_in_other_manager <pid> <label>: floats windows of <pid> in AeroSpace
# when it is active so only SweetMX moves them during the check.
float_in_other_manager() {
	local pid=$1 label=$2 window
	other_manager_active || return 0
	require_other_manager_permission "$label" || return 1
	for window in $(probe frames "$pid" | jq '.[].id'); do
		aerospace layout floating --window-id "$window" >/dev/null || fail "$OTHER_MANAGER did not let go of window $window" || return 1
	done
}

# start_textedit <expected_windows> <file...>: starts a fresh TextEdit copy
# with the given files and waits for its windows. Sets `textedit_pid`.
start_textedit() {
	local expected=$1 before after
	shift
	before=$(pgrep -x "$TEXTEDIT" || true)
	# A new copy with no saved state: the windows of a copy that already runs stay as they are.
	open -n -F -a "$TEXTEDIT" "$@"
	# Diff sorted PID lists so only the newly launched TextEdit instance is tracked and stopped.
	wait_for "$START_SECONDS" eval "[[ -n \$(comm -13 <(printf '%s\n' $before | sort) <(pgrep -x $TEXTEDIT | sort)) ]]" ||
		fail "$TEXTEDIT did not start" || return 1
	after=$(pgrep -x "$TEXTEDIT" | sort)
	textedit_pid=$(comm -13 <(printf '%s\n' "$before" | sort) <(printf '%s\n' "$after") | head -1)
	started_pids+=("$textedit_pid")
	wait_for "$START_SECONDS" eval "[[ \$(probe frames $textedit_pid | jq length) -eq $expected ]]" ||
		fail "$TEXTEDIT did not open $expected window(s)" || return 1
}

# start_tiled_textedit <expected_windows> <file...>: starts TextEdit for tiling
# checks, floating its windows in AeroSpace if allowed, and waits until at rest.
start_tiled_textedit() {
	local expected=$1
	shift
	require_other_manager_permission "$TEXTEDIT" || return 1
	start_textedit "$expected" "$@" || return 1
	float_in_other_manager "$textedit_pid" "$TEXTEDIT" || return 1
	wait_for "$START_SECONDS" frames_rest "$textedit_pid" || fail "the $TEXTEDIT windows did not come to rest"
}
