#!/usr/bin/env bash
# P4 live workspace grid, zoom, App Search, Clipboard History, and quit-restore
# checks; sourced by run.sh. Each check_* function returns 0 on pass and 1 on failure.

# shellcheck source=scripts/wm-live/lib.sh
[[ -n "${WM_LIVE_LIB_LOADED:-}" ]] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# shellcheck source=scripts/wm-live/lib-assertions.sh
[[ -n "${WM_LIVE_ASSERTIONS_LOADED:-}" ]] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-assertions.sh"
# shellcheck source=scripts/wm-live/lib-apps.sh
[[ -n "${WM_LIVE_APPS_LOADED:-}" ]] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-apps.sh"

readonly ZOOM_BEFORE_EVIDENCE=p4-zoom-before.png
readonly ZOOM_AFTER_EVIDENCE=p4-zoom-after.png
readonly GRID_SWITCH_PAIRS=10
readonly CLIPBOARD_CAPTURE_SECONDS=1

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
