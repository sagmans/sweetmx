#!/usr/bin/env bash
# P4 live workspace grid, zoom, App Search, Clipboard History, and quit-restore
# checks; sourced by run.sh.

# shellcheck source=scripts/wm-live/lib.sh
[[ -n "${WM_LIVE_LIB_LOADED:-}" ]] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

readonly ZOOM_BEFORE_EVIDENCE=p4-zoom-before.png
readonly ZOOM_AFTER_EVIDENCE=p4-zoom-after.png
readonly GRID_SWITCH_PAIRS=10
readonly CLIPBOARD_CAPTURE_SECONDS=1
# Exceeds FocusTracker.gracePeriod (350 ms) plus split AppKit close notification
# delays so checks prove close-fallback protection outlasts delayed echoes and
# that post-grace explicit activations still switch workspaces.
readonly CLOSE_GRACE_SETTLE_SECONDS=0.5

# P4 Live 1: 3 windows on workspace 1 + 2 on workspace A across 20 switches.
# Uses row-1 workspace A (0,1) so secondary monitors occupying row 0 never change
# single-display hide/show semantics on multi-monitor Macs.
check_grid_switch() {
	local ws1_frames ws2_frames real_now i
	local -a ws1_ids=() ws2_ids=()
	start_windows --count 3 || return 1
	start_app && tile "$window_pid" || return 1
	[[ $(tiled_count) -eq 3 ]] || fail "expected 3 tiled windows on workspace 1, saw $(tiled_count)" || return 1
	wait_for "$REACTION_SECONDS" frames_match "$window_pid" || fail 'workspace 1 initial frames did not match model' || return 1
	fills_screen || fail 'workspace 1 windows do not fill the screen' || return 1
	expect_indicator '1' 'Workspace: 1 (0,0)' || return 1
	ws1_frames=$(probe frames "$window_pid") || return 1
	while IFS= read -r id; do ws1_ids+=("$id"); done < <(jq -r '.[].id' <<<"$ws1_frames")
	[[ ${#ws1_ids[@]} -eq 3 ]] || fail "expected 3 workspace 1 window IDs, saw ${#ws1_ids[@]}" || return 1

	ctl 'do' goto A >"$scratch/query.json" || return 1
	expect_indicator 'A' 'Workspace: A (0,1)' || return 1
	open_helper_window "$window_pid" 4 || return 1
	open_helper_window "$window_pid" 5 || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(tiled_count) -eq 2 ]] && fills_screen && frames_match $window_pid" ||
		fail 'workspace A did not tile 2 windows' || return 1
	while IFS= read -r id; do ws2_ids+=("$id"); done < <(jq -r '.windows[] | select(.frame) | .id' "$scratch/query.json")
	[[ ${#ws2_ids[@]} -eq 2 ]] || fail "expected 2 workspace A window IDs, saw ${#ws2_ids[@]}" || return 1
	real_now=$(probe frames "$window_pid") || return 1
	ws2_frames=$(jq --slurpfile q "$scratch/query.json" '
		[$q[0].windows[] | select(.frame) | .id] as $ids
		| [.[] | select(.id as $id | $ids | index($id))]
	' <<<"$real_now") || return 1

	# 20 workspace switches (10 round trips: 1 -> A).
	for i in $(seq "$GRID_SWITCH_PAIRS"); do
		ctl 'do' goto 1 >"$scratch/query.json" || fail "switch to workspace 1 failed on pair $i" || return 1
		[[ $(tiled_count) -eq 3 ]] || fail "workspace 1 had $(tiled_count) tiled windows on pair $i" || return 1
		ctl 'do' goto A >"$scratch/query.json" || fail "switch to workspace A failed on pair $i" || return 1
		[[ $(tiled_count) -eq 2 ]] || fail "workspace A had $(tiled_count) tiled windows on pair $i" || return 1
	done

	wait_for "$REACTION_SECONDS" frames_match "$window_pid" || fail 'workspace A frames drifted after 20 switches' || return 1
	frames_match_subset "$ws2_frames" "$window_pid" || fail 'workspace A windows did not keep their frames' || return 1
	windows_hidden "$window_pid" "${ws1_ids[@]}" || fail 'a workspace 1 window remained visible on workspace A' || return 1
	expect_indicator 'A' 'Workspace: A (0,1)' || return 1

	ctl 'do' goto 1 >"$scratch/query.json" || return 1
	wait_for "$REACTION_SECONDS" frames_match "$window_pid" || fail 'workspace 1 frames drifted after returning' || return 1
	frames_match_subset "$ws1_frames" "$window_pid" || fail 'workspace 1 windows did not keep their frames' || return 1
	windows_hidden "$window_pid" "${ws2_ids[@]}" || fail 'a workspace A window remained visible on workspace 1' || return 1
	expect_indicator '1' 'Workspace: 1 (0,0)' || return 1
}

# P4 Live 2: zoom in, open 2 windows, zoom out -> real frames match P1 scenario 3.
check_zoom_create() {
	local gaps_line screen_line sim_frames real_sorted expected_sim
	start_windows --count 3 || return 1
	start_app && tile "$window_pid" || return 1
	ctl 'do' focus left >"$scratch/query.json" || return 1
	wait_for "$REACTION_SECONDS" frames_match "$window_pid" || fail 'initial 3-window layout did not match model' || return 1
	fills_screen || fail 'initial 3 windows do not fill screen' || return 1
	save_screenshot "$ZOOM_BEFORE_EVIDENCE" || return 1

	ctl 'do' zoom in >"$scratch/query.json" || return 1
	[[ $(tiled_count) -eq 1 ]] || fail "zoom in left $(tiled_count) windows visible" || return 1
	wait_for "$REACTION_SECONDS" frames_match "$window_pid" || fail 'zoomed window did not fill screen' || return 1
	expect_indicator '1 z1' 'Workspace: 1 (0,0) z1' || return 1
	jq -e '.workspace.zoomDepth == 1' "$scratch/query.json" >/dev/null || fail 'expected zoomDepth == 1' || return 1
	save_screenshot "$ZOOM_AFTER_EVIDENCE" || return 1

	open_helper_window "$window_pid" 4 || return 1
	open_helper_window "$window_pid" 5 || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(tiled_count) -eq 3 ]] && jq -e '.workspace.zoomDepth == 1' '$scratch/query.json' >/dev/null" ||
		fail 'opening 2 windows while zoomed did not stay at zoom depth 1 with 3 visible windows' || return 1

	ctl 'do' zoom out >"$scratch/query.json" || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(tiled_count) -eq 5 ]] && fills_screen && frames_match $window_pid" ||
		fail 'zoom out did not restore all 5 windows matching model frames' || return 1
	expect_indicator '1' 'Workspace: 1 (0,0)' || return 1
	jq -e '.workspace.zoomDepth == 0' "$scratch/query.json" >/dev/null || fail 'zoomDepth did not clear after zoom out' || return 1

	# Compare real WindowServer frames against `wm-sim` running P1 scenario 3 on this screen rect.
	gaps_line=$(jq -er 'select((.gaps | type) == "object" and (.gaps.inner | type) == "number" and (.gaps.outer | type) == "number") | "\(.gaps.inner) \(.gaps.outer)"' "$scratch/query.json") ||
		fail 'missing gaps in query.json' || return 1
	screen_line=$(jq -er 'select(.screen != null) | "\(.screen.x) \(.screen.y) \(.screen.width) \(.screen.height)"' "$scratch/query.json") ||
		fail 'missing screen in query.json' || return 1
	cat >"$scratch/p4-zoom.scn" <<EOF
gaps $gaps_line
screen $screen_line
create
create
create
focus left
zoom in
create
create
zoom out
EOF
	sim_frames=$("$bin_dir/wm-sim" "$scratch/p4-zoom.scn" | awk '/^> zoom out$/{p=1; next} p && /^frame /{print $3,$4,$5,$6}' |
		jq -Rs '[split("\n")[] | select(length > 0) | split(" ") | map(tonumber) | {x: .[0], y: .[1], width: .[2], height: .[3]}] | sort_by(.x, .y)') || return 1
	real_sorted=$(probe frames "$window_pid" | jq 'sort_by(.x, .y)') || return 1
	expected_sim=$(jq -n --argjson sim "$sim_frames" --argjson real "$real_sorted" '
		if ($sim | length) == 5 and ($real | length) == 5 then
			[range(5) | $sim[.] + {id: $real[.].id}]
		else [] end
	') || return 1
	frames_match_subset "$expected_sim" "$window_pid" ||
		fail "real frames after zoom out differed from wm-sim scenario 3: sim=$sim_frames real=$real_sorted" || return 1
}

# P4 Live 3: grid move up into an empty cell, open a window, move down, move up -> window stays.
check_grid_empty_cell() {
	local new_id
	start_windows --count 2 || return 1
	start_app && tile "$window_pid" || return 1
	ctl 'do' grid up >"$scratch/query.json" || return 1
	expect_indicator '(0,-1)' 'Workspace: (0,-1)' || return 1
	jq -e '.workspace.x == 0 and .workspace.y == -1 and .workspace.name == null' "$scratch/query.json" >/dev/null ||
		fail "unexpected unnamed cell state: $(jq -c '.workspace' "$scratch/query.json")" || return 1
	[[ $(tiled_count) -eq 0 ]] || fail 'empty cell should have 0 tiled windows' || return 1

	open_helper_window "$window_pid" 3 || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(tiled_count) -eq 1 ]] && fills_screen && frames_match $window_pid" ||
		fail 'window opened in empty cell did not fill screen' || return 1
	new_id=$(jq -r '.windows[] | select(.frame) | .id' "$scratch/query.json")

	ctl 'do' grid down >"$scratch/query.json" || return 1
	[[ $(tiled_count) -eq 2 ]] || fail 'moving back down did not restore 2 windows on (0,0)' || return 1
	windows_hidden "$window_pid" "$new_id" || fail 'window in (0,-1) stayed visible on (0,0)' || return 1

	ctl 'do' grid up >"$scratch/query.json" || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(tiled_count) -eq 1 ]] && fills_screen && frames_match $window_pid" ||
		fail 'returning to (0,-1) did not restore the window' || return 1
	jq -e --argjson id "$new_id" '[.windows[] | select(.frame) | .id] == [$id]' "$scratch/query.json" >/dev/null ||
		fail 'different window appeared in (0,-1)' || return 1
}

# P4 Live 4: picking a running app on another workspace in App Search switches to its workspace.
check_app_search_workspace() {
	local pid before_pids cache_path="$scratch/$SIMULATED_HOME/$APP_CACHE_RELPATH"
	printf 'SweetMX P4 app search check\n' >"$scratch/app-search.txt"
	start_tiled_textedit 1 "$scratch/app-search.txt" || return 1
	pid=$textedit_pid
	force_kill_pids+=("$pid")
	before_pids=$(pgrep -x "$TEXTEDIT" | sort)

	start_app && tile "$pid" || return 1
	jq -e '.launcherShortcuts.application == "Cmd+Space"' "$scratch/query.json" >/dev/null ||
		fail "development build does not own Cmd+Space: $(jq -c '.launcherShortcuts' "$scratch/query.json")" || return 1
	[[ $(tiled_count) -eq 1 ]] || fail "expected 1 tiled $TEXTEDIT window on workspace 1" || return 1
	# Wait for the cold async ApplicationIndexer scan in the fresh CFFIXED_USER_HOME to index TextEdit.
	wait_for "$START_SECONDS" grep -q "$TEXTEDIT" "$cache_path" ||
		fail "ApplicationIndexer did not finish indexing $TEXTEDIT in fresh home" || return 1

	ctl 'do' goto A >"$scratch/query.json" || return 1
	expect_indicator 'A' 'Workspace: A (0,1)' || return 1
	[[ $(tiled_count) -eq 0 ]] || fail "$TEXTEDIT remained tiled after switching to workspace A" || return 1

	open_launcher 'cmd' 'App Search' || return 1
	probe type "$TEXTEDIT" || return 1
	sleep "$REST_SECONDS"
	submit_launcher 'App Search' || return 1
	wait_for "$START_SECONDS" eval "query && jq -e '.workspace.name == \"1\" and ([.windows[] | select(.frame)] | length == 1)' '$scratch/query.json' >/dev/null && frames_match $pid" ||
		fail "picking running $TEXTEDIT in App Search did not switch back to workspace 1" || return 1
	expect_indicator '1' 'Workspace: 1 (0,0)' || return 1
	[[ "$(pgrep -x "$TEXTEDIT" | sort)" == "$before_pids" ]] ||
		fail "picking running $TEXTEDIT spawned an extra process instead of switching workspaces" || return 1
}

# P4 Live 5: pasting a clip from Clipboard History while zoomed lands in the zoomed window.
check_clipboard_paste_zoomed() {
	local zoomed_id marker sibling sibling_text
	local -a siblings=()
	require_other_manager_permission 'wm-windows' || return 1
	start_windows --count 3 --editable || return 1
	float_in_other_manager "$window_pid" 'wm-windows' || return 1
	wait_for "$START_SECONDS" frames_rest "$window_pid" || fail 'the editable helper windows did not come to rest' || return 1

	start_app && tile "$window_pid" || return 1
	jq -e '.launcherShortcuts.clipboard == "Opt+Space"' "$scratch/query.json" >/dev/null ||
		fail "development build does not own Opt+Space: $(jq -c '.launcherShortcuts' "$scratch/query.json")" || return 1

	ctl 'do' focus left >"$scratch/query.json" || return 1
	ctl 'do' zoom in >"$scratch/query.json" || return 1
	[[ $(tiled_count) -eq 1 ]] || fail 'zoom in did not leave 1 visible window' || return 1
	zoomed_id=$(jq -r '.windows[] | select(.frame) | .id' "$scratch/query.json")
	while IFS= read -r sibling; do siblings+=("$sibling"); done < <(jq -r '.windows[] | select(.frame == null) | .id' "$scratch/query.json")
	[[ ${#siblings[@]} -eq 2 ]] || fail "expected 2 hidden siblings while zoomed, saw ${#siblings[@]}" || return 1

	# Bring the editable helper to the front via AX before Opt+Space so ClipboardReplay targets it, not Terminal.
	probe activate "$window_pid" || return 1
	sleep "$REST_SECONDS"

	marker="sweetmx-p4-zoom-paste-$$"
	printf '%s' "$marker" | pbcopy
	sleep "$CLIPBOARD_CAPTURE_SECONDS"

	open_launcher 'opt' 'Clipboard History' || return 1
	sleep "$REST_SECONDS"
	submit_launcher 'Clipboard History' || return 1
	wait_for "$START_SECONDS" eval "[[ \$(probe ax-text $window_pid $zoomed_id) == *'$marker'* ]]" ||
		fail 'pasted clip did not land in the zoomed window (verify paste permission for the debug build)' || return 1
	for sibling in "${siblings[@]}"; do
		sibling_text=$(probe ax-text "$window_pid" "$sibling") ||
			fail "could not read text of hidden sibling $sibling" || return 1
		[[ -z "$sibling_text" ]] ||
			fail "hidden sibling $sibling unexpectedly received pasted text" || return 1
	done
	expect_indicator '1 z1' 'Workspace: 1 (0,0) z1' || return 1
	jq -e '.workspace.zoomDepth == 1' "$scratch/query.json" >/dev/null || fail 'clipboard paste disturbed zoom depth' || return 1
	windows_hidden "$window_pid" "${siblings[@]}" || fail 'clipboard paste revealed hidden siblings' || return 1
}

# P4 Live 6: quitting SweetMX while zoomed on workspace B restores every window across all workspaces.
check_quit_zoomed_restore() {
	local original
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
	[[ $(tiled_count) -eq 3 ]] || fail "expected 3 windows on workspace B, saw $(tiled_count)" || return 1
	ctl 'do' zoom in >"$scratch/query.json" || return 1
	[[ $(tiled_count) -eq 1 ]] || fail 'zoom in on workspace B did not leave 1 visible window' || return 1
	expect_indicator 'B z1' 'Workspace: B (1,1) z1' || return 1
	jq -e '.workspace.name == "B" and .workspace.zoomDepth == 1 and ([.workspaces[] | select((.windows | length) > 0)] | length == 3)' "$scratch/query.json" >/dev/null ||
		fail "unexpected multi-workspace zoomed state: $(jq -c '{workspace, workspaces}' "$scratch/query.json")" || return 1
	! all_on_screen "$window_pid" || fail 'expected hidden windows across workspaces before quitting' || return 1

	kill -TERM "$app_pid"
	wait_for "$START_SECONDS" eval "! kill -0 $app_pid 2>/dev/null" || fail 'SweetMX did not quit on SIGTERM' || return 1
	all_on_screen "$window_pid" || fail 'at least one window remained hidden after quitting while zoomed on workspace B' || return 1
	frames_are "$original" "$window_pid" || fail 'quitting while zoomed did not restore every window to its original frame' || return 1
}

# Focuses a specific tiled window on the active workspace (works for 2-window horizontal splits).
focus_tiled_window() {
	local target=$1
	if [[ "$(jq -r '[.displays[] | select(.focused)][0].focus' "$scratch/query.json")" != "$target" ]]; then
		ctl 'do' focus right >"$scratch/query.json" || return 1
	fi
	if [[ "$(jq -r '[.displays[] | select(.focused)][0].focus' "$scratch/query.json")" != "$target" ]]; then
		ctl 'do' focus left >"$scratch/query.json" || return 1
	fi
	[[ "$(jq -r '[.displays[] | select(.focused)][0].focus' "$scratch/query.json")" == "$target" ]] ||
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
