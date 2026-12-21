#!/usr/bin/env bash
# P6 live daily-use safety checks: SIGKILL multi-workspace crash rescue, native
# macOS full-screen round-trip, per-app rules, and display topology reconciliation;
# sourced by run.sh. Each check_* function returns 0 on pass and 1 on failure.

# shellcheck source=scripts/wm-live/lib.sh
[[ -n "${WM_LIVE_LIB_LOADED:-}" ]] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# shellcheck source=scripts/wm-live/lib-assertions.sh
[[ -n "${WM_LIVE_ASSERTIONS_LOADED:-}" ]] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-assertions.sh"
# shellcheck source=scripts/wm-live/lib-apps.sh
[[ -n "${WM_LIVE_APPS_LOADED:-}" ]] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-apps.sh"

# Native macOS full-screen Space animations take ~1-2 seconds to complete.
readonly FULLSCREEN_SECONDS=8
# Longer than `TilingRun.Timing.wakeSettleDelay` (500 ms) so a spurious wake while locked
# definitely reaches `completeWake` and proves tiling stayed paused.
readonly WAKE_SETTLE_WAIT_SECONDS=0.7
readonly RESCUE_DIR_MODE=700
readonly RESCUE_FILE_MODE=600
readonly DEFAULT_GAP=4
readonly RELOADED_GAP=12

# P6 Live 3: SIGKILL SweetMX while zoomed across 3 workspaces, then restart with
# tiling OFF -> every hidden window from every workspace returns to its original
# frame on screen and wm-rescue.json is cleaned up. Uses row-1 workspaces A and B
# so the check behaves identically on single- and multi-monitor Macs.
check_sigkill_multi_workspace_rescue() {
	local original hidden_original rescue_path rescue_dir dir_mode file_mode
	rescue_path="$scratch/$SIMULATED_HOME/$WM_RESCUE_RELPATH"
	rescue_dir=$(dirname "$rescue_path")
	start_windows --count 6 || return 1
	original=$(probe frames "$window_pid") || return 1
	start_app && tile "$window_pid" || return 1
	[[ $(tiled_count) -eq 6 ]] || fail "expected 6 tiled windows, saw $(tiled_count)" || return 1

	ctl 'do' send A >/dev/null || return 1
	ctl 'do' send A >/dev/null || return 1
	ctl 'do' send B >/dev/null || return 1
	ctl 'do' send B >/dev/null || return 1
	ctl 'do' send B >/dev/null || return 1
	ctl 'do' goto B >"$scratch/query.json" || return 1
	ctl 'do' zoom in >"$scratch/query.json" || return 1
	[[ $(tiled_count) -eq 1 ]] || fail 'zoom in on workspace B did not leave 1 visible window' || return 1
	! all_on_screen "$window_pid" || fail 'expected hidden windows across 3 workspaces before SIGKILL' || return 1
	hidden_original=$(jq --slurpfile q "$scratch/query.json" '
		[$q[0].windows[] | select(.frame == null) | .id] as $hidden
		| [.[] | select(.id as $id | $hidden | index($id))]
	' <<<"$original") || return 1
	[[ $(jq 'length' <<<"$hidden_original") -eq 5 ]] ||
		fail "expected 5 hidden windows before SIGKILL, saw $(jq 'length' <<<"$hidden_original")" || return 1

	wait_for "$REACTION_SECONDS" test -f "$rescue_path" || fail 'wm-rescue.json was not written while windows were hidden' || return 1
	dir_mode=$(stat -f '%Lp' "$rescue_dir")
	file_mode=$(stat -f '%Lp' "$rescue_path")
	[[ "$dir_mode" == "$RESCUE_DIR_MODE" ]] || fail "rescue directory mode is $dir_mode, expected $RESCUE_DIR_MODE" || return 1
	[[ "$file_mode" == "$RESCUE_FILE_MODE" ]] || fail "rescue file mode is $file_mode, expected $RESCUE_FILE_MODE" || return 1

	kill -KILL "$app_pid"
	wait_for "$START_SECONDS" eval "! kill -0 $app_pid 2>/dev/null" || fail 'SweetMX did not die on SIGKILL' || return 1
	app_pid=''
	! all_on_screen "$window_pid" || fail 'windows unexpectedly moved on screen before restart' || return 1

	# Restart SweetMX with tiling OFF: startup rescue must return every hidden window
	# to its pre-tiling frame while leaving all 6 windows on screen, then delete wm-rescue.json.
	launch_app || return 1
	wait_for "$START_SECONDS" all_on_screen "$window_pid" ||
		fail 'startup rescue did not return every hidden window after SIGKILL' || return 1
	wait_for "$START_SECONDS" frames_match_subset "$hidden_original" "$window_pid" ||
		fail 'startup rescue did not restore every hidden window to its original frame' || return 1
	wait_for "$REACTION_SECONDS" eval "[[ ! -e '$rescue_path' ]]" ||
		fail 'wm-rescue.json was not deleted after all windows were restored' || return 1
}

# P6 Live 4: entering native macOS full screen removes the window from the tree
# so siblings fill the screen; exiting returns it to its middle slot.
check_native_fullscreen_roundtrip() {
	local middle_id
	require_other_manager_permission 'wm-windows' || return 1
	start_windows --count 3 --fullscreen || return 1
	float_in_other_manager "$window_pid" 'wm-windows' || return 1
	wait_for "$START_SECONDS" frames_rest "$window_pid" || fail 'fullscreen helper windows did not come to rest' || return 1

	start_app && tile "$window_pid" || return 1
	[[ $(tiled_count) -eq 3 ]] || fail "expected 3 tiled windows, saw $(tiled_count)" || return 1
	wait_for "$REACTION_SECONDS" frames_match "$window_pid" || fail 'initial 3-window layout did not match model' || return 1
	middle_id=$(jq '[.windows[] | select(.frame)] | sort_by(.frame.x) | .[1].id' "$scratch/query.json")

	# Toggle middle window into native macOS full screen.
	kill -USR2 "$window_pid"
	wait_for "$FULLSCREEN_SECONDS" eval "query && [[ \$(tiled_count) -eq 2 ]] && jq -e --argjson id '$middle_id' '.fullScreenWindows == [\$id]' '$scratch/query.json' >/dev/null && fills_screen" ||
		fail 'native full screen did not remove middle window from the tree and expand siblings' || return 1

	# Toggle middle window back out of native macOS full screen.
	kill -USR2 "$window_pid"
	wait_for "$FULLSCREEN_SECONDS" eval "query && [[ \$(tiled_count) -eq 3 ]] && jq -e '.fullScreenWindows == []' '$scratch/query.json' >/dev/null && fills_screen && frames_match $window_pid" ||
		fail 'exiting native full screen did not re-tile all 3 windows' || return 1
	jq -e --argjson id "$middle_id" '([.windows[] | select(.frame)] | sort_by(.frame.x) | .[1].id) == $id' "$scratch/query.json" >/dev/null ||
		fail "window $middle_id did not return to its middle slot after exiting native full screen" || return 1
}

# P6 Live: per-app [[rules]] place matching apps onto their target workspace and
# float them cleanly on live config reload.
check_app_rule_placement() {
	local config_path pid
	config_path="$scratch/$SIMULATED_HOME/$WM_CONFIG_RELPATH"
	printf 'SweetMX P6 app rule check\n' >"$scratch/app-rule.txt"
	start_windows --count 2 || return 1
	start_tiled_textedit 1 "$scratch/app-rule.txt" || return 1
	pid=$textedit_pid
	force_kill_pids+=("$pid")

	mkdir -p "$(dirname "$config_path")"
	cat >"$config_path" <<'EOF'
[[rules]]
app_id = "com.apple.TextEdit"
workspace = "W"
EOF
	launch_app && tile "$window_pid" "$pid" || return 1
	jq -e '.rulesCount == 1 and .configError == null' "$scratch/query.json" >/dev/null ||
		fail "expected 1 active app rule, saw $(jq -c '{rulesCount, configError}' "$scratch/query.json")" || return 1
	# Workspace 1 holds the 2 helper windows; TextEdit was placed on inactive workspace W.
	[[ $(tiled_count) -eq 2 ]] || fail "expected 2 tiled windows on workspace 1, saw $(tiled_count)" || return 1
	jq -e --argjson pid "$pid" '
		([.workspaces[] | select(.name == "W")] | first) as $target
		| $target != null
		and ([.windows[] | select(.pid == $pid and .workspace.x == $target.x and .workspace.y == $target.y)] | length == 1)
	' "$scratch/query.json" >/dev/null ||
		fail 'TextEdit was not placed onto workspace W by its [[rules]] entry' || return 1

	ctl 'do' goto W >"$scratch/query.json" || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(tiled_count) -eq 1 ]] && frames_match $pid" ||
		fail 'TextEdit did not tile on workspace W' || return 1

	# Reload with float = true: TextEdit must leave the tree immediately.
	cat >"$config_path" <<'EOF'
[[rules]]
app_id = "com.apple.TextEdit"
float = true
EOF
	ctl reload >"$scratch/query.json" || fail 'reload with float = true failed' || return 1
	wait_for "$REACTION_SECONDS" eval "query && jq -e --argjson pid '$pid' '[.windows[] | select(.pid == \$pid)] | length == 0' '$scratch/query.json' >/dev/null" ||
		fail 'reloading float = true did not release TextEdit from tiling' || return 1
}

# P6 Live: display topology query reports connected displays synced on one active
# workspace across switches and live gap/layout reconciliation.
check_display_reconcile_smoke() {
	local config_path
	config_path="$scratch/$SIMULATED_HOME/$WM_CONFIG_RELPATH"
	start_windows --count 2 || return 1
	start_app && tile "$window_pid" || return 1

	jq -e --argjson gap "$DEFAULT_GAP" '.gaps.inner == $gap and .gaps.outer == $gap' "$scratch/query.json" >/dev/null ||
		fail "expected default ${DEFAULT_GAP}/${DEFAULT_GAP} gaps, saw $(jq -c '.gaps' "$scratch/query.json")" || return 1
	jq -e '(.displays | length) >= 1 and ([.displays[] | select(.focused)] | length) == 1' "$scratch/query.json" >/dev/null ||
		fail "unexpected displays report: $(jq -c '.displays' "$scratch/query.json")" || return 1
	jq -e '.workspace.name == "1" and .workspace.x == 0 and .workspace.y == 0 and (([.displays[].windows | length] | add) == 2)' "$scratch/query.json" >/dev/null ||
		fail 'connected displays did not report both windows on synced workspace 1' || return 1
	wait_for "$REACTION_SECONDS" frames_match "$window_pid" || fail 'initial display frames did not match model' || return 1

	ctl 'do' goto 2 >"$scratch/query.json" || return 1
	jq -e '.workspace.name == "2" and .workspace.x == 1 and .workspace.y == 0 and all(.displays[]; (.windows | length) == 0)' "$scratch/query.json" >/dev/null ||
		fail 'connected displays did not switch together to empty workspace 2' || return 1

	ctl 'do' goto 1 >"$scratch/query.json" || return 1
	jq -e '.workspace.name == "1" and (([.displays[].windows | length] | add) == 2)' "$scratch/query.json" >/dev/null ||
		fail 'connected displays did not restore workspace 1 windows' || return 1
	mkdir -p "$(dirname "$config_path")"
	# Empty [bindings] avoids contending with another running SweetMX's global hotkeys while
	# verifying live gap reload and display layout reconciliation.
	cat >"$config_path" <<EOF
[gaps]
inner = $RELOADED_GAP
outer = $RELOADED_GAP

[bindings]
EOF
	ctl reload >"$scratch/query.json" || fail 'gap reload failed' || return 1
	jq -e --argjson gap "$RELOADED_GAP" '.gaps.inner == $gap and .gaps.outer == $gap' "$scratch/query.json" >/dev/null ||
		fail "expected reloaded ${RELOADED_GAP}/${RELOADED_GAP} gaps, saw $(jq -c '.gaps' "$scratch/query.json")" || return 1
	wait_for "$REACTION_SECONDS" eval "query && fills_screen && frames_match $window_pid" || fail 'display layout did not reconcile after gap reload' || return 1
}

# ASG-1515 Live: synced multi-display workspace switch, focus display, move
# display, and cross-display drag settling (full dual-display proof when 2+
# physical monitors are attached, clean no-op verification on 1-display hosts).
check_multi_display_synced() {
	local display_count d1 d2 d2_focus win_on_d1 d2_x d2_y
	start_windows --count 3 || return 1
	start_app && tile "$window_pid" || return 1
	[[ $(tiled_count) -eq 3 ]] || fail "expected 3 tiled windows on primary display, saw $(tiled_count)" || return 1
	wait_for "$REACTION_SECONDS" frames_match "$window_pid" || fail 'initial 3-window layout did not match model' || return 1

	display_count=$(jq '.displays | length' "$scratch/query.json")
	if [[ "$display_count" -lt 2 ]]; then
		ctl 'do' focus display next >"$scratch/query.json" || fail 'focus display next failed on single display' || return 1
		ctl 'do' focus display prev >"$scratch/query.json" || fail 'focus display prev failed on single display' || return 1
		ctl 'do' move display next >"$scratch/query.json" || fail 'move display next failed on single display' || return 1
		ctl 'do' move display prev >"$scratch/query.json" || fail 'move display prev failed on single display' || return 1
		[[ $(tiled_count) -eq 3 ]] || fail 'single-display focus/move display disturbed tiled window count' || return 1
		printf 'multi_display_synced: single-display host (verified safe no-ops; dual-display assertions require 2+ monitors)\n'
		return 0
	fi

	d1=$(focused_display_id) || fail 'could not read initial focused display' || return 1
	# Move focused window to the next display; focus follows and both displays tile independently.
	ctl 'do' move display next >"$scratch/query.json" || fail 'move display next failed' || return 1
	d2=$(focused_display_id) || fail 'could not read focused display after move display next' || return 1
	[[ "$d1" != "$d2" ]] || fail 'move display next did not switch focus to secondary display' || return 1
	[[ $(display_tiled_count "$d1") -eq 2 && $(display_tiled_count "$d2") -eq 1 ]] ||
		fail "expected 2 windows on display $d1 and 1 on display $d2" || return 1
	wait_for "$REACTION_SECONDS" frames_match "$window_pid" || fail 'frames did not match after move display next' || return 1
	fills_display "$d1" && fills_display "$d2" || fail 'both displays did not fill cleanly after move display next' || return 1

	# Synced workspace switch: both displays move to workspace 2 together and hide all 3 windows.
	ctl 'do' goto 2 >"$scratch/query.json" || return 1
	jq -e '.workspace.name == "2" and .workspace.x == 1 and .workspace.y == 0 and all(.displays[]; (.windows | length) == 0) and ([.windows[] | select(.frame)] | length == 0)' "$scratch/query.json" >/dev/null ||
		fail 'goto 2 did not sync all displays and hide workspace 1 windows' || return 1

	# Returning to workspace 1 keeps each window pinned to its own display.
	ctl 'do' goto 1 >"$scratch/query.json" || return 1
	[[ $(display_tiled_count "$d1") -eq 2 && $(display_tiled_count "$d2") -eq 1 ]] ||
		fail 'windows jumped displays after synced workspace round-trip' || return 1
	wait_for "$REACTION_SECONDS" frames_match "$window_pid" || fail 'frames did not match after synced workspace round-trip' || return 1

	# Focus display cycles back to display 1 and forward to display 2.
	ctl 'do' focus display prev >"$scratch/query.json" || return 1
	[[ $(focused_display_id) -eq "$d1" ]] || fail 'focus display prev did not focus display 1' || return 1
	ctl 'do' focus display next >"$scratch/query.json" || return 1
	[[ $(focused_display_id) -eq "$d2" ]] || fail 'focus display next did not focus display 2' || return 1

	# Simulate dragging an unfocused display-1 window onto display 2 via Accessibility position
	# change: the window joins display 2 without stealing focus from display 2's focused window.
	d2_focus=$(jq --argjson d2 "$d2" '[.displays[] | select(.id == $d2)][0].focus' "$scratch/query.json")
	win_on_d1=$(jq --argjson d1 "$d1" '[.windows[] | select(.display == $d1)][0].id' "$scratch/query.json")
	d2_x=$(jq --argjson d2 "$d2" --argjson inset "$VISIBLE_POINTS" '([.displays[] | select(.id == $d2)][0].screen) | (.x + $inset | floor)' "$scratch/query.json")
	d2_y=$(jq --argjson d2 "$d2" --argjson inset "$VISIBLE_POINTS" '([.displays[] | select(.id == $d2)][0].screen) | (.y + $inset | floor)' "$scratch/query.json")
	probe move "$window_pid" "$win_on_d1" "$d2_x" "$d2_y" || return 1
	wait_for "$START_SECONDS" eval "query && [[ \$(display_tiled_count $d1) -eq 1 && \$(display_tiled_count $d2) -eq 2 ]] && fills_display $d1 && fills_display $d2 && frames_match $window_pid" ||
		fail 'dragging a tiled window onto display 2 did not reassign it to display 2' || return 1
	jq -e --argjson d2 "$d2" --argjson focus "$d2_focus" '([.displays[] | select(.id == $d2)][0] | .focused and .focus == $focus)' "$scratch/query.json" >/dev/null ||
		fail 'passive cross-display drag unexpectedly stole focus from display 2' || return 1
}

# ASG-1551 Live: hidden-window escape re-hiding, visible tile overlap snap-back,
# and screen-lock / wake-while-locked / unlock preservation across workspaces.
check_screen_lock_and_overlap_heal() {
	local d1 hidden_id hidden_id2 right_id left_x left_y center_x center_y
	start_windows --count 4 || return 1
	start_app && tile "$window_pid" || return 1
	[[ $(tiled_count) -eq 4 ]] || fail "expected 4 tiled windows, saw $(tiled_count)" || return 1

	# Split across two workspaces: 2 windows on workspace 1, 2 windows hidden on workspace 2.
	ctl 'do' send 2 >/dev/null || return 1
	ctl 'do' send 2 >"$scratch/query.json" || return 1
	[[ $(tiled_count) -eq 2 ]] || fail "expected 2 tiled windows on workspace 1, saw $(tiled_count)" || return 1
	wait_for "$REACTION_SECONDS" frames_match "$window_pid" || fail 'workspace 1 frames did not settle' || return 1

	d1=$(focused_display_id) || return 1
	hidden_id=$(jq '[.windows[] | select(.frame == null)][0].id' "$scratch/query.json")
	hidden_id2=$(jq '[.windows[] | select(.frame == null)][1].id' "$scratch/query.json")
	windows_hidden "$window_pid" "$hidden_id" "$hidden_id2" || fail 'workspace 2 windows were not hidden off screen' || return 1

	right_id=$(jq --argjson d1 "$d1" '[.windows[] | select(.frame and .display == $d1)] | sort_by(.frame.x) | .[1].id' "$scratch/query.json")
	left_x=$(jq --argjson d1 "$d1" '[.windows[] | select(.frame and .display == $d1)] | sort_by(.frame.x) | .[0].frame.x | floor' "$scratch/query.json")
	left_y=$(jq --argjson d1 "$d1" '[.windows[] | select(.frame and .display == $d1)] | sort_by(.frame.x) | .[0].frame.y | floor' "$scratch/query.json")
	center_x=$(jq --argjson d1 "$d1" '([.displays[] | select(.id == $d1)][0].screen) | (.x + (.width / 3) | floor)' "$scratch/query.json")
	center_y=$(jq --argjson d1 "$d1" '([.displays[] | select(.id == $d1)][0].screen) | (.y + (.height / 3) | floor)' "$scratch/query.json")

	# Pull a hidden workspace-2 window into the middle of the visible display (simulating macOS
	# WindowServer/AppKit clamping on display unplug or unlock): SweetMX must re-hide it cleanly.
	probe move "$window_pid" "$hidden_id" "$center_x" "$center_y" || return 1
	wait_for "$START_SECONDS" eval "windows_hidden $window_pid $hidden_id $hidden_id2 && query && [[ \$(tiled_count) -eq 2 ]] && frames_match $window_pid" ||
		fail 'escaped hidden window was not re-hidden back off screen' || return 1

	# Shove the right tiled window on top of the left tiled window (overlapping): SweetMX must
	# snap it back into its non-overlapping split frame.
	probe move "$window_pid" "$right_id" "$left_x" "$left_y" || return 1
	wait_for "$START_SECONDS" eval "query && frames_match $window_pid && fills_display $d1" ||
		fail 'overlapping tiled window did not snap back into its non-overlapping split' || return 1

	# Lock the screen, displace a hidden window on screen, and send a spurious display wake while
	# still locked: tiling must stay paused without re-hiding or destroying workspace assignments.
	ctl fault lock >/dev/null || return 1
	probe move "$window_pid" "$hidden_id" "$center_x" "$center_y" || return 1
	ctl fault wake >/dev/null || return 1
	sleep "$WAKE_SETTLE_WAIT_SECONDS"
	! windows_hidden "$window_pid" "$hidden_id" ||
		fail 'spurious wake while locked unexpectedly resumed tiling and re-hid the displaced window' || return 1
	query || return 1
	jq -e '.workspace.name == "1" and ([.workspaces[] | select(.name == "1") | .windows | length][0] == 2) and ([.workspaces[] | select(.name == "2") | .windows | length][0] == 2)' "$scratch/query.json" >/dev/null ||
		fail 'screen lock or wake-while-locked disturbed workspace assignments' || return 1

	# Unlock: tiling resumes, re-hides the displaced workspace-2 window, and keeps both workspaces
	# cleanly split and non-overlapping.
	ctl fault unlock >/dev/null || return 1
	wait_for "$START_SECONDS" eval "windows_hidden $window_pid $hidden_id $hidden_id2 && query && [[ \$(tiled_count) -eq 2 ]] && frames_match $window_pid && fills_display $d1" ||
		fail 'unlock did not re-hide displaced workspace-2 window and keep workspace 1 tiled' || return 1

	ctl 'do' goto 2 >"$scratch/query.json" || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(tiled_count) -eq 2 ]] && frames_match $window_pid && fills_display $d1" ||
		fail 'workspace 2 did not preserve both windows cleanly split after unlock' || return 1
}

# session_has_windows_and_workspaces <session_path> <expected_windows> <expected_workspaces> [expected_fs_slots]:
# checks that wm-session.json still holds all expected windows, workspace cells, and optional full-screen slots.
session_has_windows_and_workspaces() {
	local path=$1 want_windows=$2 want_workspaces=$3 want_fs=${4:-}
	[[ -f "$path" ]] || return 1
	if [[ -n "$want_fs" ]]; then
		jq -e \
			--argjson w "$want_windows" \
			--argjson ws "$want_workspaces" \
			--argjson fs "$want_fs" \
			'(.windows | length) == $w and (.workspaces | length) == $ws and (.fullScreenSlots | length) == $fs' \
			"$path" >/dev/null
	else
		jq -e \
			--argjson w "$want_windows" \
			--argjson ws "$want_workspaces" \
			'(.windows | length) == $w and (.workspaces | length) == $ws' \
			"$path" >/dev/null
	fi
}

# ASG-1588 Live: two consecutive SIGTERM restarts while a window is in a native
# macOS Full-Screen Space must keep every desktop window deferred in wm-session.json
# and restore all original workspaces after exiting full screen.
check_fullscreen_restart_preserves_session() {
	local session_path fs_pid other_pid fs_id sib_id ws_a_id expected_map round
	session_path="$scratch/$SIMULATED_HOME/$WM_SESSION_RELPATH"
	require_other_manager_permission 'wm-windows' || return 1
	start_windows --count 3 --fullscreen || return 1
	fs_pid=$window_pid
	float_in_other_manager "$fs_pid" 'wm-windows' || return 1
	wait_for "$START_SECONDS" frames_rest "$fs_pid" || fail 'fullscreen helper windows did not come to rest' || return 1
	start_windows --count 2 || return 1
	other_pid=$window_pid

	start_app && tile "$fs_pid" "$other_pid" || return 1
	[[ $(tiled_count) -eq 5 ]] || fail "expected 5 tiled windows, saw $(tiled_count)" || return 1
	wait_for "$REACTION_SECONDS" frames_match "$fs_pid" "$other_pid" || fail 'initial 5-window layout did not match model' || return 1

	# wm-windows SIGUSR2 toggles windows[count / 2], which matches the middle tiled slot of fs_pid.
	sib_id=$(jq --argjson pid "$fs_pid" '[.windows[] | select(.pid == $pid and .frame)] | sort_by(.frame.x) | .[0].id' "$scratch/query.json")
	fs_id=$(jq --argjson pid "$fs_pid" '[.windows[] | select(.pid == $pid and .frame)] | sort_by(.frame.x) | .[1].id' "$scratch/query.json")
	ws_a_id=$(jq --argjson pid "$fs_pid" '[.windows[] | select(.pid == $pid and .frame)] | sort_by(.frame.x) | .[2].id' "$scratch/query.json")

	focus_tiled_window "$ws_a_id" || return 1
	ctl 'do' send A >"$scratch/query.json" || return 1
	wait_for "$REACTION_SECONDS" eval "query && frames_match $fs_pid $other_pid" || fail 'workspace A send did not settle' || return 1

	focus_tiled_window "$sib_id" || return 1
	ctl 'do' send 2 >"$scratch/query.json" || return 1
	wait_for "$REACTION_SECONDS" eval "query && frames_match $fs_pid $other_pid" || fail 'workspace 2 sibling send did not settle' || return 1

	focus_tiled_window "$fs_id" || return 1
	ctl 'do' send 2 >"$scratch/query.json" || return 1
	wait_for "$REACTION_SECONDS" eval "query && frames_match $fs_pid $other_pid" || fail 'full-screen target send did not settle' || return 1

	ctl 'do' goto 2 >"$scratch/query.json" || return 1
	wait_for "$REACTION_SECONDS" frames_match "$fs_pid" "$other_pid" || fail 'workspace 2 did not settle before full screen' || return 1

	expected_map=$(jq -c '[.windows[] | {key: (.id | tostring), value: [.workspace.x, .workspace.y]}] | sort_by(.key) | from_entries' "$scratch/query.json")
	wait_for "$REACTION_SECONDS" session_has_windows_and_workspaces "$session_path" 5 3 ||
		fail 'initial wm-session.json did not persist 5 windows across 3 workspaces' || return 1

	# Enter native macOS full screen on the middle window placed on workspace 2.
	kill -USR2 "$fs_pid"
	wait_for "$FULLSCREEN_SECONDS" eval "query && jq -e --argjson id '$fs_id' '.fullScreenWindows == [\$id]' '$scratch/query.json' >/dev/null" ||
		fail 'window did not enter native full screen before restart' || return 1
	wait_for "$REACTION_SECONDS" session_has_windows_and_workspaces "$session_path" 5 3 1 ||
		fail 'wm-session.json did not record the full-screen slot alongside all 5 windows across 3 workspaces' || return 1

	for round in 1 2; do
		kill -TERM "$app_pid"
		wait_for "$START_SECONDS" eval "! kill -0 $app_pid 2>/dev/null" || fail "SweetMX did not exit on restart $round" || return 1
		app_pid=''
		session_has_windows_and_workspaces "$session_path" 5 3 1 ||
			fail "wm-session.json lost desktop workspaces or full-screen slot on SIGTERM $round" || return 1
		launch_app && tile "$fs_pid" "$other_pid" || return 1
		sleep "$WAKE_SETTLE_WAIT_SECONDS"
		session_has_windows_and_workspaces "$session_path" 5 3 1 ||
			fail "wm-session.json was truncated after restart $round while in native full screen" || return 1
	done

	# Exit native full screen and verify every window returns to its original saved workspace.
	kill -USR2 "$fs_pid"
	wait_for "$FULLSCREEN_SECONDS" eval "query && jq -e '.fullScreenWindows == [] and (.windows | length) == 5' '$scratch/query.json' >/dev/null" ||
		fail 'exiting native full screen did not restore all 5 managed windows' || return 1
	jq -e --argjson want "$expected_map" \
		'([.windows[] | {key: (.id | tostring), value: [.workspace.x, .workspace.y]}] | sort_by(.key) | from_entries) == $want' \
		"$scratch/query.json" >/dev/null ||
		fail "workspaces shifted after full-screen restart: expected=$expected_map got=$(jq -c '[.windows[] | {key: (.id | tostring), value: [.workspace.x, .workspace.y]}] | sort_by(.key) | from_entries' "$scratch/query.json")" || return 1
	wait_for "$REACTION_SECONDS" eval "query && frames_match $fs_pid $other_pid" ||
		fail 'window frames did not match after full-screen restart recovery' || return 1
}

# ASG-1588 Live: restarting SweetMX while a managed app is SIGSTOP'd must keep
# its saved workspace intact in wm-session.json and return its window there once
# the app resumes instead of dropping it into the active workspace.
check_stalled_app_restart_preserves_session() {
	local session_path first_pid stalled_pid stalled_win_id
	session_path="$scratch/$SIMULATED_HOME/$WM_SESSION_RELPATH"
	start_windows --count 2 || return 1
	first_pid=$window_pid
	start_windows --count 1 || return 1
	stalled_pid=$window_pid

	start_app && tile "$first_pid" "$stalled_pid" || return 1
	[[ $(tiled_count) -eq 3 ]] || fail "expected 3 tiled windows, saw $(tiled_count)" || return 1

	stalled_win_id=$(jq --argjson pid "$stalled_pid" '[.windows[] | select(.pid == $pid)][0].id' "$scratch/query.json")
	# Ensure the stalled app's window holds focus before sending it to workspace A.
	probe raise "$stalled_pid" "$stalled_win_id" >/dev/null || fail 'could not raise stalled app window' || return 1
	wait_for "$REACTION_SECONDS" eval "query && jq -e --argjson id '$stalled_win_id' '([.displays[] | select(.focused)][0].focus) == \$id' '$scratch/query.json' >/dev/null" ||
		fail 'SweetMX did not follow focus to stalled app window' || return 1
	ctl 'do' send A >"$scratch/query.json" || return 1
	wait_for "$REACTION_SECONDS" eval "query && jq -e --argjson pid '$stalled_pid' '([.windows[] | select(.pid == \$pid and .workspace.x == 0 and .workspace.y == 1)] | length) == 1' '$scratch/query.json' >/dev/null" ||
		fail 'could not place stalled app window on workspace A before stop' || return 1
	wait_for "$REACTION_SECONDS" session_has_windows_and_workspaces "$session_path" 3 2 ||
		fail 'wm-session.json did not persist 3 windows across 2 workspaces' || return 1

	kill -STOP "$stalled_pid"
	kill -TERM "$app_pid"
	wait_for "$START_SECONDS" eval "! kill -0 $app_pid 2>/dev/null" || fail 'SweetMX did not exit on SIGTERM beside stopped app' || return 1
	app_pid=''

	launch_app && tile "$first_pid" "$stalled_pid" || return 1
	sleep "$WAKE_SETTLE_WAIT_SECONDS"
	session_has_windows_and_workspaces "$session_path" 3 2 ||
		fail 'wm-session.json dropped the stopped app workspace on restart' || return 1
	[[ $(tiled_count) -eq 2 ]] || fail "expected 2 live windows tiled on workspace 1, saw $(tiled_count)" || return 1

	kill -CONT "$stalled_pid"
	wait_for "$STRANDED_SECONDS" eval "query && jq -e --argjson id '$stalled_win_id' '([.windows[] | select(.id == \$id and .workspace.x == 0 and .workspace.y == 1)] | length) == 1 and (.windows | length) == 3' '$scratch/query.json' >/dev/null" ||
		fail 'resumed app window did not return to its saved workspace A' || return 1
	wait_for "$REACTION_SECONDS" eval "query && frames_match $first_pid" ||
		fail 'workspace 1 frames did not stay valid after stalled app resumed' || return 1
}
