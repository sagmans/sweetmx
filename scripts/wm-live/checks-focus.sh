#!/usr/bin/env bash
# Live close and minimize focus-recovery checks verifying SweetMX stays on the
# active workspace instead of jumping to a corner-hidden sibling; sourced by run.sh.
# Each check_* function returns 0 on pass and 1 on failure.

# shellcheck source=scripts/wm-live/lib.sh
[[ -n "${WM_LIVE_LIB_LOADED:-}" ]] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# shellcheck source=scripts/wm-live/lib-assertions.sh
[[ -n "${WM_LIVE_ASSERTIONS_LOADED:-}" ]] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-assertions.sh"

# Exceeds FocusTracker.gracePeriod (350 ms) plus split AppKit close notification
# delays so checks prove close-fallback protection outlasts delayed echoes and
# that post-grace explicit activations still switch workspaces.
readonly CLOSE_GRACE_SETTLE_SECONDS=0.5
# Bounds horizontal focus walks in live checks so missing window IDs fail fast instead of looping.
readonly MAX_FOCUS_WALK_STEPS=8

# focused_window_id: the WindowID currently holding model focus on the focused display.
focused_window_id() {
	jq -r '[.displays[] | select(.focused)][0].focus' "$scratch/query.json"
}

# Focuses a specific tiled window on the active workspace (works for horizontal splits).
focus_tiled_window() {
	local target=$1 step current next dir
	current=$(focused_window_id)
	for dir in left right; do
		step=0
		while [[ "$current" != "$target" && "$step" -lt "$MAX_FOCUS_WALK_STEPS" ]]; do
			ctl 'do' focus "$dir" >"$scratch/query.json" || return 1
			next=$(focused_window_id)
			[[ "$next" == "$current" ]] && break
			current=$next
			step=$((step + 1))
		done
	done
	[[ "$current" == "$target" ]] ||
		fail "could not focus tiled window $target" || return 1
}

# Bounces away and back to `workspace` so SweetMX raises `expected_win` as AXMain, waits past the
# switch grace window, and verifies macOS keyboard focus sits on `expected_pid expected_win`.
settle_focused_window_past_grace() {
	local label=$1 workspace=$2 menu_line=$3 bounce_ws=$4 expected_pid=$5 expected_win=$6 focused_pair
	ctl 'do' goto "$bounce_ws" >/dev/null || return 1
	ctl 'do' goto "$workspace" >"$scratch/query.json" || return 1
	sleep "$CLOSE_GRACE_SETTLE_SECONDS"
	expect_indicator "$workspace" "$menu_line" || return 1
	focused_pair=$(probe focused) || return 1
	[[ "$focused_pair" == "$expected_pid $expected_win" ]] ||
		fail "$label precondition expected OS focus on $expected_win ($expected_pid $expected_win), saw '$focused_pair'" || return 1
}

# Closes or minimizes `target_win` and verifies SweetMX stays on workspace 1, keeps `hidden_win`
# hidden, re-tiles the remaining windows, and recovers macOS keyboard focus onto the replacement.
assert_visible_departure_recovery() {
	local label=$1 action=$2 target_pid=$3 target_win=$4 expected_total=$5 expected_tiled=$6
	local hidden_pid=$7 hidden_win=$8 focus_pid=$9 focus_win=${10}
	shift 10
	local focused_pair
	probe "$action" "$target_pid" "$target_win" || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(jq '.windows | length' '$scratch/query.json') -eq $expected_total ]]" ||
		fail "$label: $action on $target_win did not remove it from SweetMX tiling" || return 1
	sleep "$CLOSE_GRACE_SETTLE_SECONDS"
	expect_indicator '1' 'Workspace: 1 (0,0)' || return 1
	[[ $(tiled_count) -eq $expected_tiled ]] ||
		fail "$label expected $expected_tiled tiled window(s) on workspace 1, saw $(tiled_count)" || return 1
	windows_hidden "$hidden_pid" "$hidden_win" || fail "$label revealed hidden sibling $hidden_win" || return 1
	fills_screen && frames_match "$@" ||
		fail "$label remaining windows did not fill workspace 1" || return 1
	focused_pair=$(probe focused) || return 1
	[[ "$focused_pair" == "$focus_pid $focus_win" ]] ||
		fail "$label expected OS focus on $focus_win ($focus_pid $focus_win), saw '$focused_pair'" || return 1
}

# Live regression check: closing or minimizing a visible managed window of a multi-window app
# never yanks SweetMX to another workspace holding a corner-hidden sibling, actively recovers OS
# keyboard focus onto a remaining visible window on the active workspace (same-app or cross-app),
# holds empty workspaces across split AppKit notifications, and preserves post-grace activations.
check_close_hidden_sibling() {
	local app_pid_multi other_pid w1 w2 w3 w4 w_min other_w
	start_windows --count 1 || return 1
	other_pid=$window_pid
	other_w=$(probe frames "$other_pid" | jq -r '.[0].id') || return 1
	[[ -n "$other_w" && "$other_w" != "null" ]] || fail 'missing other helper window ID' || return 1

	start_windows --count 1 || return 1
	app_pid_multi=$window_pid
	w1=$(probe frames "$app_pid_multi" | jq -r '.[0].id') || return 1
	[[ -n "$w1" && "$w1" != "null" ]] || fail 'missing initial multi-window helper ID' || return 1

	start_app && tile "$other_pid" "$app_pid_multi" || return 1
	[[ $(tiled_count) -eq 2 ]] || fail "expected 2 tiled windows on workspace 1, saw $(tiled_count)" || return 1

	# Focus w1 before opening w3 so w3 splits directly beside w1 (making w1 its tree sibling).
	focus_tiled_window "$w1" || return 1

	open_helper_window "$app_pid_multi" 3 || return 1
	w3=$(jq -r --argjson w1 "$w1" --argjson other "$other_w" \
		'.windows[] | select(.id != $w1 and .id != $other) | .id' "$scratch/query.json")
	[[ -n "$w3" ]] || fail 'could not identify w3 on workspace 1' || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(tiled_count) -eq 3 ]] && fills_screen && frames_match $other_pid $app_pid_multi" ||
		fail 'workspace 1 did not tile 3 windows' || return 1

	# Open w2 on workspace A so w2 rises ahead of w1 in AppKit orderedWindows, then return to
	# workspace 1 where SweetMX raises w3 (leaving app orderedWindows = [w3, w2(hidden A), w1]).
	ctl 'do' goto A >"$scratch/query.json" || return 1
	expect_indicator 'A' 'Workspace: A (0,1)' || return 1
	open_helper_window "$app_pid_multi" 4 || return 1
	w2=$(jq -r --argjson w1 "$w1" --argjson w3 "$w3" --argjson other "$other_w" \
		'.windows[] | select(.id != $w1 and .id != $w3 and .id != $other) | .id' "$scratch/query.json")
	[[ -n "$w2" ]] || fail 'could not identify w2 on workspace A' || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(tiled_count) -eq 1 ]] && frames_match $app_pid_multi" ||
		fail 'w2 did not tile on workspace A' || return 1

	ctl 'do' goto 1 >"$scratch/query.json" || return 1
	expect_indicator '1' 'Workspace: 1 (0,0)' || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(tiled_count) -eq 3 ]] && frames_match $other_pid $app_pid_multi" ||
		fail 'returning to workspace 1 did not restore 3 windows' || return 1
	windows_hidden "$app_pid_multi" "$w2" || fail 'w2 remained visible after returning to workspace 1' || return 1

	# Wait past goto-1 grace so close-fallback protection alone is exercised.
	probe activate "$app_pid_multi" || return 1
	sleep "$CLOSE_GRACE_SETTLE_SECONDS"
	query || return 1
	[[ "$(jq -r '.workspace.name' "$scratch/query.json")" == "1" ]] ||
		fail 'activating app on workspace 1 jumped workspaces before close' || return 1

	# Same-app sibling recovery: close w3 while w2 sits hidden on A ahead of visible sibling w1.
	assert_visible_departure_recovery 'same-app recovery' close "$app_pid_multi" "$w3" 3 2 \
		"$app_pid_multi" "$w2" "$app_pid_multi" "$w1" "$other_pid" "$app_pid_multi" || return 1

	# Cross-app sibling recovery: close w1 (last window of app_pid_multi on workspace 1) beside other_w.
	assert_visible_departure_recovery 'cross-app recovery' close "$app_pid_multi" "$w1" 2 1 \
		"$app_pid_multi" "$w2" "$other_pid" "$other_w" "$other_pid" || return 1

	# Minimize recovery: open w_min beside other_w on workspace 1 while w2 is hidden on A, give
	# w_min live OS focus past grace, and minimize it -> recover OS focus onto other_w.
	open_helper_window "$app_pid_multi" 3 || return 1
	w_min=$(jq -r --argjson w2 "$w2" --argjson other "$other_w" \
		'.windows[] | select(.id != $w2 and .id != $other) | .id' "$scratch/query.json")
	[[ -n "$w_min" ]] || fail 'could not identify w_min on workspace 1' || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(tiled_count) -eq 2 ]] && fills_screen && frames_match $other_pid $app_pid_multi" ||
		fail 'workspace 1 did not tile w_min beside other_w' || return 1
	focus_tiled_window "$w_min" || return 1
	settle_focused_window_past_grace 'minimize' '1' 'Workspace: 1 (0,0)' 'B' "$app_pid_multi" "$w_min" || return 1
	assert_visible_departure_recovery 'minimize recovery' minimize "$app_pid_multi" "$w_min" 2 1 \
		"$app_pid_multi" "$w2" "$other_pid" "$other_w" "$other_pid" || return 1

	# Empty-workspace hold: open sole window w4 on empty workspace B while w2 is hidden on A, then
	# close w4 -> stay on empty workspace B across split AppKit notifications and grace expiration.
	ctl 'do' goto B >"$scratch/query.json" || return 1
	expect_indicator 'B' 'Workspace: B (1,1)' || return 1
	[[ $(tiled_count) -eq 0 ]] || fail 'workspace B did not start empty' || return 1
	open_helper_window "$app_pid_multi" 3 || return 1
	w4=$(jq -r --argjson w2 "$w2" --argjson other "$other_w" \
		'.windows[] | select(.id != $w2 and .id != $other) | .id' "$scratch/query.json")
	[[ -n "$w4" ]] || fail 'could not identify w4 on workspace B' || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(tiled_count) -eq 1 ]] && frames_match $app_pid_multi" ||
		fail 'w4 did not tile on workspace B' || return 1
	settle_focused_window_past_grace 'empty-workspace' 'B' 'Workspace: B (1,1)' '1' "$app_pid_multi" "$w4" || return 1

	probe close "$app_pid_multi" "$w4" || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(jq '.windows | length' '$scratch/query.json') -eq 2 ]]" ||
		fail 'closing w4 did not drop it from SweetMX' || return 1
	sleep "$CLOSE_GRACE_SETTLE_SECONDS"
	expect_indicator 'B' 'Workspace: B (1,1)' || return 1
	[[ $(tiled_count) -eq 0 ]] || fail "empty-workspace hold expected empty workspace B, saw $(tiled_count) tiled" || return 1
	windows_hidden "$app_pid_multi" "$w2" || fail 'empty-workspace hold revealed hidden sibling w2' || return 1

	# Post-grace explicit activation: external activations still switch workspaces cleanly.
	probe activate "$other_pid" || return 1
	wait_for "$REACTION_SECONDS" eval "query && jq -e '.workspace.name == \"1\"' '$scratch/query.json' >/dev/null && frames_match $other_pid" ||
		fail 'explicit activation of other_pid did not switch to workspace 1' || return 1
	sleep "$CLOSE_GRACE_SETTLE_SECONDS"

	probe activate "$app_pid_multi" || return 1
	wait_for "$REACTION_SECONDS" eval "query && jq -e '.workspace.name == \"A\"' '$scratch/query.json' >/dev/null && frames_match $app_pid_multi" ||
		fail 'post-grace explicit activation of app_pid_multi did not switch to workspace A' || return 1
	expect_indicator 'A' 'Workspace: A (0,1)' || return 1
	windows_hidden "$other_pid" "$other_w" || fail 'other_w remained visible after switching to workspace A' || return 1
}

# Selects `target_win` (`target_pid`) away from `start_win` on `src_ws`, sends the focused window
# to `dest_ws`, and asserts `target_win` moved while `stay_wins_json` stayed visible and re-tiled.
assert_select_and_send() {
	local label=$1 start_win=$2 target_pid=$3 target_win=$4 settle_mode=$5
	local src_ws=$6 dest_ws=$7 stay_wins_json=$8
	shift 8
	local frame_pids="$*" focused_pair expected_tiled
	expected_tiled=$(jq 'length' <<<"$stay_wins_json") || return 1

	focus_tiled_window "$start_win" || return 1
	sleep "$CLOSE_GRACE_SETTLE_SECONDS"
	probe raise "$target_pid" "$target_win" || return 1
	if [[ "$settle_mode" == "settled" ]]; then
		sleep "$CLOSE_GRACE_SETTLE_SECONDS"
		focused_pair=$(probe focused) || return 1
		[[ "$focused_pair" == "$target_pid $target_win" ]] ||
			fail "$label expected OS focus on $target_pid $target_win, saw '$focused_pair'" || return 1
		query || return 1
		[[ "$(focused_window_id)" == "$target_win" ]] ||
			fail "$label model focus stayed at $(focused_window_id) instead of $target_win" || return 1
	elif [[ "$settle_mode" == "immediate" ]]; then
		wait_for "$REACTION_SECONDS" eval "[[ \$(probe focused) == '$target_pid $target_win' ]]" ||
			fail "$label OS focus did not reach $target_pid $target_win" || return 1
	else
		fail "$label unknown settle mode: $settle_mode" || return 1
	fi

	ctl 'do' send "$dest_ws" >"$scratch/query.json" || return 1
	[[ $(tiled_count) -eq "$expected_tiled" ]] ||
		fail "$label expected $expected_tiled tiled window(s) on workspace $src_ws, saw $(tiled_count)" || return 1
	jq -e --arg ws "$dest_ws" --argjson w "$target_win" '
		([.workspaces[] | select(.name == $ws)][0].windows // []) | index($w) != null
	' "$scratch/query.json" >/dev/null ||
		fail "$label send $dest_ws did not move $target_win to workspace $dest_ws" || return 1
	jq -e --arg ws "$src_ws" --argjson stay "$stay_wins_json" '
		.windows as $all_windows
		| ([.workspaces[] | select(.name == $ws)][0].windows // []) as $ws_windows
		| all($stay[]; . as $id
			| ($ws_windows | index($id) != null)
			and ([$all_windows[] | select(.id == $id and .frame != null)] | length == 1))
	' "$scratch/query.json" >/dev/null ||
		fail "$label send $dest_ws moved the wrong window off workspace $src_ws" || return 1
	windows_hidden "$target_pid" "$target_win" ||
		fail "$label $target_win remained visible after send $dest_ws" || return 1
	wait_for "$REACTION_SECONDS" eval "query && fills_screen && frames_match $frame_pids" ||
		fail "$label remaining windows did not re-tile workspace $src_ws" || return 1
}

# Live regression check: selecting a window whose app returns nil for AXFocusedUIElement
# (matching Chromium/Electron apps) updates focus for follow-focus, immediate send, and
# same-app sibling send instead of moving a previously focused window.
check_select_and_send_no_focused_ui() {
	local config_path="$scratch/$SIMULATED_HOME/$WM_CONFIG_RELPATH"
	local native_pid electron_pid w_native w_e1 w_e2
	start_windows --count 1 || return 1
	native_pid=$window_pid
	w_native=$(probe frames "$native_pid" | jq -r '.[0].id') || return 1
	[[ -n "$w_native" && "$w_native" != "null" ]] || fail 'missing native helper window ID' || return 1

	start_windows --count 2 --no-focused-ui || return 1
	electron_pid=$window_pid
	w_e1=$(probe frames "$electron_pid" | jq -r '.[0].id') || return 1
	w_e2=$(probe frames "$electron_pid" | jq -r '.[1].id') || return 1
	[[ -n "$w_e1" && "$w_e1" != "null" && -n "$w_e2" && "$w_e2" != "null" && "$w_e1" != "$w_e2" ]] ||
		fail 'missing no-focused-ui helper window IDs' || return 1

	clear_simulated_home
	mkdir -p "$(dirname "$config_path")"
	cat >"$config_path" <<'EOF'
# Empty [bindings] avoids contending with a running SweetMX's global hotkeys.
[bindings]
EOF
	launch_app && tile "$native_pid" "$electron_pid" || return 1
	[[ $(tiled_count) -eq 3 ]] || fail "expected 3 tiled windows on workspace 1, saw $(tiled_count)" || return 1
	wait_for "$REACTION_SECONDS" frames_match "$native_pid" "$electron_pid" ||
		fail 'initial 3 windows did not match model frames' || return 1
	fills_screen || fail 'initial 3 windows do not fill screen' || return 1

	# Scenario A: cross-app click/raise past grace followed by send 2 must move w_e1, not w_native.
	assert_select_and_send 'scenario A' "$w_native" "$electron_pid" "$w_e1" \
		settled 1 2 "[$w_native, $w_e2]" "$native_pid" "$electron_pid" || return 1

	# Scenario B: immediate select -> send 3 without waiting for grace exercises pre-command
	# visible sync when the debounced reconcile has not yet run (and rapid follow-focus + send
	# otherwise).
	assert_select_and_send 'scenario B' "$w_native" "$electron_pid" "$w_e2" \
		immediate 1 3 "[$w_native]" "$native_pid" || return 1

	# Wait for Scenario B's post-send raise of w_native to settle past FocusTracker.gracePeriod
	# so suppressedProcesses[electron_pid] expires before Scenario C raises hidden w_e1.
	wait_for "$REACTION_SECONDS" eval "[[ \$(probe focused) == '$native_pid $w_native' ]]" ||
		fail 'scenario C precondition: OS focus did not settle on w_native' || return 1
	sleep "$CLOSE_GRACE_SETTLE_SECONDS"

	# Scenario C: external activation of hidden no-focused-ui window switches workspace to it.
	probe raise "$electron_pid" "$w_e1" || return 1
	wait_for "$REACTION_SECONDS" eval "query && jq -e '.workspace.name == \"2\"' '$scratch/query.json' >/dev/null && frames_match $electron_pid" ||
		fail 'scenario C external raise of hidden no-focused-ui window did not switch to workspace 2' || return 1
	expect_indicator '2' 'Workspace: 2 (1,0)' || return 1
	windows_hidden "$native_pid" "$w_native" || fail 'scenario C w_native remained visible after switching to workspace 2' || return 1

	# Scenario D: same-app sibling selection followed by send 1 moves the newly selected sibling.
	ctl 'do' send 3 >/dev/null || return 1
	ctl 'do' goto 3 >"$scratch/query.json" || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(tiled_count) -eq 2 ]] && fills_screen && frames_match $electron_pid" ||
		fail 'scenario D workspace 3 did not tile both no-focused-ui siblings' || return 1
	assert_select_and_send 'scenario D' "$w_e1" "$electron_pid" "$w_e2" \
		settled 3 1 "[$w_e1]" "$electron_pid" || return 1
}
