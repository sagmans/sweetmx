#!/usr/bin/env bash
# P2 live tiling, restore, rescue, isolation, and benchmark checks; sourced by run.sh.
# Each check_* function returns 0 on pass and 1 on failure.

# shellcheck source=scripts/wm-live/lib.sh
[[ -n "${WM_LIVE_LIB_LOADED:-}" ]] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# shellcheck source=scripts/wm-live/lib-assertions.sh
[[ -n "${WM_LIVE_ASSERTIONS_LOADED:-}" ]] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-assertions.sh"
# shellcheck source=scripts/wm-live/lib-apps.sh
[[ -n "${WM_LIVE_APPS_LOADED:-}" ]] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-apps.sh"

# The engine looks at the permission every two seconds.
readonly PERMISSION_SECONDS=5
# Stranded windows retry with exponential backoff up to 5 seconds.
readonly STRANDED_SECONDS=12
# The launcher may take this much longer to open beside a stopped app than it
# did before: the factor and the floor that the performance gate gives a time.
readonly LAUNCHER_FACTOR=1.5
readonly LAUNCHER_SLACK_MS=5
readonly LAUNCHER_SAMPLES=9
readonly EVIDENCE_NAME=p2-tile-three.png

# Three windows of a real app tile, and the real frames are the model's.
check_tile_three() {
	local pid file files=() middle
	for file in one two three; do
		printf 'SweetMX live check: %s\n' "$file" >"$scratch/$file.txt"
		files+=("$scratch/$file.txt")
	done
	start_tiled_textedit 3 "${files[@]}" || return 1
	pid=$textedit_pid

	start_app && tile "$pid" || return 1
	[[ $(tiled_count) -eq 3 ]] || fail "the model tiles $(tiled_count) windows, not 3" || return 1
	wait_for "$REACTION_SECONDS" frames_match "$pid" || fail 'the real frames are not the frames of wmctl query' || return 1
	fills_screen || fail 'three windows do not fill the screen' || return 1
	save_screenshot "$EVIDENCE_NAME" || return 1

	# The middle window closes, as a user closes it; the other two fill the screen.
	middle=$(jq '[.windows[] | select(.frame)] | sort_by(.frame.x) | .[1].id' "$scratch/query.json")
	probe close "$pid" "$middle" || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(tiled_count) -eq 2 ]] && fills_screen && frames_match $pid" ||
		fail 'the other two windows did not fill the screen within the time limit' || return 1

	# The windows hold no text, so TextEdit ends with no question.
	stop_app
	kill "$pid" 2>/dev/null || true
}

# Helper windows tile; a window with a smallest size keeps it; turning tiling
# off gives every window back as it was.
check_tile_and_restore() {
	local original
	start_windows --count 3 --min-width 900 || return 1
	original=$(probe frames "$window_pid")
	start_app && tile "$window_pid" || return 1
	[[ $(tiled_count) -eq 3 ]] || fail "the model tiles $(tiled_count) windows, not 3" || return 1
	# The engine learns a smallest size a moment after the first frames, and the
	# layout changes then, so the model is read again on each try.
	wait_for "$REACTION_SECONDS" eval "query && jq -e '[.windows[] | select(.frame.width >= 900)] | length == 1' '$scratch/query.json' >/dev/null" ||
		fail 'the window that takes no less than 900 points did not get them' || return 1
	wait_for "$REACTION_SECONDS" eval "query && frames_match $window_pid" || fail 'the real frames are not the frames of wmctl query' || return 1
	fills_screen || fail 'three windows do not fill the screen' || return 1
	ctl off || return 1
	frames_are "$original" "$window_pid" || fail 'turning tiling off did not give every window back as it was' || return 1
}

# A Save dialog, a window that cannot change size and the launcher all float:
# the layout is the same with them on the screen.
check_float() {
	local layout
	start_windows --count 2 --fixed 1 --save-dialog 2 || return 1
	start_app && tile "$window_pid" || return 1
	[[ $(tiled_count) -eq 2 ]] || fail "the model tiles $(tiled_count) windows, not the 2 that can change size" || return 1
	layout=$(jq -c '.state' "$scratch/query.json")
	wait_for "$START_SECONDS" eval "[[ \$(probe frames $window_pid | jq length) -eq 4 ]]" || fail 'the Save dialog did not open' || return 1
	ctl launcher >/dev/null || fail 'the launcher did not open' || return 1
	sleep "$REACTION_SECONDS"
	query || return 1
	[[ $(jq -c '.state' "$scratch/query.json") == "$layout" ]] || fail 'a floating window changed the layout' || return 1
	frames_match "$window_pid" || fail 'a tiled window moved' || return 1
}

# An app that is killed leaves no gap.
check_app_killed() {
	local first
	start_windows --count 2 || return 1
	first=$window_pid
	start_windows --count 1 || return 1
	start_app && tile "$first" "$window_pid" || return 1
	[[ $(tiled_count) -eq 3 ]] || fail "the model tiles $(tiled_count) windows, not 3" || return 1
	kill -KILL "$window_pid"
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(tiled_count) -eq 2 ]] && fills_screen && frames_match $first" ||
		fail 'the gap of the killed app did not close within the time limit' || return 1
}

# SIGTERM to SweetMX: every window is on the screen again.
check_sigterm() {
	start_windows --count 3 || return 1
	start_app && tile "$window_pid" && hide_two "$window_pid" || return 1
	kill -TERM "$app_pid"
	wait_for "$START_SECONDS" eval "! kill -0 $app_pid 2>/dev/null" || fail 'SweetMX did not end on SIGTERM' || return 1
	all_on_screen "$window_pid" || fail 'a window stayed hidden after SIGTERM' || return 1
}

# A crash of SweetMX: the hidden windows come back.
check_crash() {
	start_windows --count 3 || return 1
	start_app && tile "$window_pid" && hide_two "$window_pid" || return 1
	ctl fault crash || return 1
	wait_for "$START_SECONDS" eval "! kill -0 $app_pid 2>/dev/null" || fail 'SweetMX did not crash on request' || return 1
	all_on_screen "$window_pid" || fail 'a window stayed hidden after the crash' || return 1
}

# A window that tiling hid, of an app that does not answer when tiling stops,
# stays at the corner. It must come back by itself when the app runs again.
check_stranded() {
	local original
	start_windows --count 3 || return 1
	original=$(probe frames "$window_pid")
	start_app && tile "$window_pid" && hide_two "$window_pid" || return 1
	kill -STOP "$window_pid"
	ctl off || fail 'tiling did not stop beside a stopped app' || return 1
	! all_on_screen "$window_pid" || fail 'no window stayed hidden, so the check would prove nothing' || return 1
	kill -CONT "$window_pid"
	wait_for "$STRANDED_SECONDS" frames_are "$original" "$window_pid" 2>/dev/null ||
		frames_are "$original" "$window_pid" || fail 'a window left hidden at the stop did not come back' || return 1
}

# The same, but tiling starts again before the app runs again. The saved zoomed
# state must come back when the app resumes, and the next stop after unzooming
# must give each window the frame it had before the first start, not the corner.
check_stranded_restart() {
	local original
	start_windows --count 3 || return 1
	original=$(probe frames "$window_pid")
	start_app && tile "$window_pid" && hide_two "$window_pid" || return 1
	kill -STOP "$window_pid"
	ctl off || fail 'tiling did not stop beside a stopped app' || return 1
	ctl on >/dev/null || fail 'tiling did not start beside a stopped app' || return 1
	kill -CONT "$window_pid"
	wait_for "$STRANDED_SECONDS" eval "query && jq -e '(.windows | length) == 3 and .workspace.zoomDepth == 1' '$scratch/query.json' >/dev/null && [[ \$(tiled_count) -eq 1 ]] && frames_match $window_pid" ||
		fail 'the zoomed session did not restore after the stopped app ran again' || return 1
	ctl 'do' zoom out >/dev/null || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(tiled_count) -eq 3 ]] && frames_match $window_pid" ||
		fail 'unzooming after the stopped app resumed did not tile all 3 windows' || return 1
	ctl off || return 1
	frames_are "$original" "$window_pid" || fail 'the second stop did not give every window its first frame' || return 1
}

# The permission goes away: tiling stops, SweetMX says why, app search works.
# The build acts the loss out; the real permission is not touched.
check_permission() {
	local original
	start_windows --count 3 || return 1
	original=$(probe frames "$window_pid")
	start_app && tile "$window_pid" && hide_two "$window_pid" || return 1
	ctl fault permission || return 1
	wait_for "$PERMISSION_SECONDS" eval "ctl query | jq -e '.status | test(\"may not control\")'" ||
		fail 'SweetMX did not stop and report the missing permission' || return 1
	frames_are "$original" "$window_pid" || fail 'a window that could still be reached was not given back' || return 1
	ctl launcher >/dev/null || fail 'app search did not open without the permission' || return 1
	! ctl on >/dev/null 2>"$scratch/refused" || fail 'tiling started without the permission' || return 1
	grep -q 'may not control' "$scratch/refused" || fail "the refusal does not name the cause: $(cat "$scratch/refused")" || return 1
}

# launcher_ms: the median time to open the launcher. One opening can be slow
# for a reason that has nothing to do with windows; the median leaves it out.
launcher_ms() {
	local sample samples=()
	for _ in $(seq "$LAUNCHER_SAMPLES"); do
		sample=$(ctl launcher) || return 1
		samples+=("$sample")
	done
	printf '%s\n' "${samples[@]}" | sort -n | sed -n "$(((LAUNCHER_SAMPLES + 1) / 2))p"
}

# An app that is stopped holds a tiled window: the launcher opens as fast as
# before, commands still return, and the app gets its frame when it runs again.
check_stopped_app() {
	local first before after
	start_windows --count 2 || return 1
	first=$window_pid
	start_windows --count 1 || return 1
	start_app && tile "$first" "$window_pid" || return 1
	ctl launcher >/dev/null || return 1
	before=$(launcher_ms) || return 1
	kill -STOP "$window_pid"
	ctl 'do' zoom in >/dev/null && ctl 'do' zoom out >/dev/null || fail 'a command did not return beside a stopped app' || return 1
	after=$(launcher_ms) || fail 'the launcher did not open beside a stopped app' || return 1
	kill -CONT "$window_pid"
	printf 'launcher: %s ms before, %s ms beside a stopped app\n' "$before" "$after"
	jq -en --argjson before "$before" --argjson after "$after" --argjson factor "$LAUNCHER_FACTOR" --argjson slack "$LAUNCHER_SLACK_MS" \
		'$after <= ([$before * $factor, $before + $slack] | max)' >/dev/null ||
		fail "the launcher took $after ms beside a stopped app, $before ms before" || return 1
	wait_for "$START_SECONDS" eval "query && frames_match $first $window_pid" || fail 'the app did not get its frame after it ran again' || return 1
}

# The release program holds no control socket code, and the check can fail.
check_release_program() {
	make release-check || return 1
	! bash scripts/check-release-binary.sh "$bin_dir/SweetMX" >/dev/null 2>&1 ||
		fail 'the check passed a development build, so it proves nothing' || return 1
}

# The time from a command to the last frame, against benchmarks/baseline.json.
check_timing() {
	make benchmark-windows
}
