#!/usr/bin/env bash
# The live window manager checks and what they share; sourced by run.sh.
# One function for each check, named check_<name>. Each one starts what it
# needs and leaves the cleanup to run.sh, which ends every process it started.
#
# Every check works on windows it opened itself. The development build is told
# to manage only those processes (`wmctl scope`), runs with a home folder of its
# own and with tiling off at its start, and is stopped by process ID, so a
# check never moves a window or ends a process that belongs to the person at
# the Mac.

# A real frame may differ from the model's by this many points and still match.
readonly FRAME_TOLERANCE=2
# How long a tool may take to start, and how often a wait looks again.
readonly START_SECONDS=10
readonly POLL_SECONDS=0.05
# The helper windows close by themselves after this long, so a check that dies
# cannot leave them on the screen.
readonly WINDOW_LIFETIME=300
readonly SIMULATED_HOME=home
readonly WM_CONFIG_RELPATH='Library/Application Support/SweetMX/window-manager.toml'
# The name of the setting that the menu switch saves (`preferenceKey` in
# WindowManagerController.swift), plus launcher shortcut overrides so live
# checks stay independent of the user's saved UserDefaults.
readonly TILING_SETTING=WindowManager.tiling
readonly APP_SHORTCUT_SETTING=GlobalShortcut.application
readonly CLIPBOARD_SHORTCUT_SETTING=GlobalShortcut.clipboard
readonly SOCKET_FOLDER=sock
readonly SOCKET_FOLDER_MODE=700

# Set by run.sh before a check runs: the folder of this run, and the folder
# of the built tools.
scratch=''
bin_dir=''
readonly DEFAULT_EVIDENCE=.build/wm-live/evidence
readonly evidence=${WM_LIVE_EVIDENCE:-$DEFAULT_EVIDENCE}

app_pid=''
# Every process a check started, so the exit trap ends them all, by ID.
started_pids=()
# Scratch processes with unsaved documents (such as TextEdit) that must be
# killed directly so SIGTERM does not open a Save Changes sheet on failure.
force_kill_pids=()

# fail <message>: one check failed; `check` names it.
fail() {
	printf '❌ wm-live: %s: %s\n' "${check:-setup}" "$1" >&2
	# What the build said last and what the screen holds, so one run is enough to see why.
	if [[ -s "$scratch/query.json" ]]; then
		printf 'model: %s\n' "$(jq -c '[.windows[] | {id, frame, actual}]' "$scratch/query.json" 2>/dev/null)" >&2
		printf 'real:  %s\n' "$(probe frames "${started_pids[@]}" 2>/dev/null)" >&2
	fi
	return 1
}

now_ms() {
	perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'
}

# wait_for <seconds> <command...>: runs the command until it succeeds.
wait_for() {
	local limit_ms=$(($1 * 1000)) start
	shift
	start=$(now_ms)
	until "$@" >/dev/null 2>&1; do
		if [[ $(($(now_ms) - start)) -ge "$limit_ms" ]]; then
			return 1
		fi
		sleep "$POLL_SECONDS"
	done
}

ctl() {
	"$bin_dir/wmctl" "$@"
}

probe() {
	"$scratch/probe" "$@"
}

is_running() {
	kill -0 "$1" 2>/dev/null
}

# start_app: a development build of SweetMX with its own clean home folder and
# its own socket. Sets `app_pid`.
#
# The home folder does not keep the system from reading the settings that a
# build saved in the real home. Command-line arguments win over saved settings,
# so tiling starts off and launcher shortcuts pin to the default presets.
start_app() {
	rm -f -- "$scratch/$SIMULATED_HOME/$WM_CONFIG_RELPATH"
	mkdir -p "$scratch/$SIMULATED_HOME"
	[[ -d "$scratch/$SOCKET_FOLDER" ]] || mkdir -m "$SOCKET_FOLDER_MODE" "$scratch/$SOCKET_FOLDER"
	export SWEETMX_WM_SOCKET="$scratch/$SOCKET_FOLDER/control.sock"
	CFFIXED_USER_HOME="$scratch/$SIMULATED_HOME" "$bin_dir/SweetMX" \
		"-$TILING_SETTING" NO \
		"-$APP_SHORTCUT_SETTING" commandSpace \
		"-$CLIPBOARD_SHORTCUT_SETTING" optionSpace \
		>>"$scratch/app.log" 2>&1 &
	app_pid=$!
	started_pids+=("$app_pid")
	wait_for "$START_SECONDS" ctl query || fail "the development build did not answer on $SWEETMX_WM_SOCKET"
}

# end_started: ends every process a check started, by ID, and removes any
# per-check config file so later checks always start from clean defaults.
end_started() {
	stop_app
	local pid
	for pid in "${force_kill_pids[@]:-}"; do
		[[ -n "$pid" ]] || continue
		kill -KILL "$pid" 2>/dev/null || true
	done
	force_kill_pids=()
	for pid in "${started_pids[@]:-}"; do
		[[ -n "$pid" ]] || continue
		kill -CONT "$pid" 2>/dev/null || true
		kill "$pid" 2>/dev/null || true
	done
	started_pids=()
	if [[ -n "$scratch" ]]; then
		rm -f -- "$scratch/$SIMULATED_HOME/$WM_CONFIG_RELPATH"
	fi
}

# stop_app: gives every window back, then ends the build.
stop_app() {
	[[ -n "$app_pid" ]] || return 0
	if is_running "$app_pid"; then
		ctl off >/dev/null 2>&1 || true
		kill "$app_pid" 2>/dev/null || true
		wait_for "$START_SECONDS" eval "! kill -0 $app_pid 2>/dev/null" || kill -KILL "$app_pid" 2>/dev/null || true
	fi
	app_pid=''
}

# start_windows <wm-windows arguments...>: opens helper windows and waits until
# they are on the screen. Sets `window_pid`. Not for a command substitution:
# the helper must be a child of this shell, so the exit trap can end it.
window_pid=''
start_windows() {
	local log
	log=$(mktemp "$scratch/windows.XXXXXX")
	"$bin_dir/wm-windows" --lifetime "$WINDOW_LIFETIME" "$@" >"$log" 2>&1 &
	window_pid=$!
	started_pids+=("$window_pid")
	wait_for "$START_SECONDS" grep -q '^ready ' "$log" || fail "the helper windows did not open: $(cat "$log")" || return 1
	wait_for "$START_SECONDS" frames_rest "$window_pid" || fail 'the helper windows did not come to rest'
}

# frames_rest <pid>...: two readings some time apart are the same. A window
# grows into place as it opens, and a frame read in that time is not its frame.
readonly REST_SECONDS=0.3
frames_rest() {
	local first
	first=$(probe frames "$@") || return 1
	sleep "$REST_SECONDS"
	[[ "$(probe frames "$@")" == "$first" ]]
}

# tile <pid>...: turns tiling on for these processes only.
tile() {
	ctl scope "$@" >/dev/null || fail 'the scope was refused' || return 1
	ctl on >"$scratch/query.json" || fail 'tiling did not start' || return 1
	jq '.screen' "$scratch/query.json" >"$scratch/screen.json"
}

# query: the build's state, into query.json.
query() {
	ctl query >"$scratch/query.json"
}

# tiled_count: how many windows the model has on the screen.
tiled_count() {
	jq '[.windows[] | select(.frame)] | length' "$scratch/query.json"
}

# frames_match <pid>...: every window the model has on the screen is where the
# model says, as the window server sees it.
frames_match() {
	local real
	real=$(probe frames "$@") || return 1
	jq -e --argjson real "$real" --argjson tolerance "$FRAME_TOLERANCE" '
		[.windows[] | select(.frame)] as $tiled
		| ($tiled | length) > 0
		and all($tiled[]; . as $window
			| [$real[] | select(.id == $window.id)] as $seen
			| ($seen | length) == 1
			and ([$window.frame.x - $seen[0].x, $window.frame.y - $seen[0].y,
				$window.frame.width - $seen[0].width, $window.frame.height - $seen[0].height]
				| map(fabs) | max) <= $tolerance)
	' "$scratch/query.json" >/dev/null
}

# fills_screen: the tiled frames cover the whole tiling area and nothing more.
# With no gaps and no overlap (a rule of the model) equal areas mean exactly that.
fills_screen() {
	jq -e --argjson tolerance "$FRAME_TOLERANCE" '
		([.windows[] | select(.frame) | .frame.width * .frame.height] | add) as $tiled
		| (.screen.width * .screen.height) as $screen
		| (($tiled - $screen) | fabs) <= $tolerance * (.screen.width + .screen.height)
	' "$scratch/query.json" >/dev/null
}

# all_on_screen <pid>...: every window of the processes is inside the tiling area for more than
# its corner. A hidden window shows one point; a real one shows its title bar.
readonly VISIBLE_POINTS=40
all_on_screen() {
	local real
	real=$(probe frames "$@") || return 1
	jq -e --argjson need "$VISIBLE_POINTS" --slurpfile state "$scratch/screen.json" '
		$state[0] as $screen
		| length > 0
		and all(.[]; .x + $need <= $screen.x + $screen.width and .y + $need <= $screen.y + $screen.height
			and .x + .width >= $screen.x + $need and .y + .height >= $screen.y + $need)
	' <<<"$real" >/dev/null
}

# frames_are <frames json> <pid>...: the windows are where the JSON says. On a
# difference it prints both, so the failure can be read without a second run.
frames_are() {
	local expected=$1 real
	shift
	real=$(probe frames "$@") || return 1
	[[ "$real" == "$expected" ]] && return 0
	printf 'expected: %s\nreal:     %s\n' "$expected" "$real" >&2
	return 1
}

# A closed gap, a withdrawn permission and a returned window must show within
# this long.
readonly REACTION_SECONDS=1
# The engine looks at the permission every two seconds.
readonly PERMISSION_SECONDS=5
# The launcher may take this much longer to open beside a stopped app than it
# did before: the factor and the floor that the performance gate gives a time.
readonly LAUNCHER_FACTOR=1.5
readonly LAUNCHER_SLACK_MS=5
readonly TEXTEDIT=TextEdit
readonly OTHER_MANAGER=AeroSpace
readonly EVIDENCE_NAME=p2-tile-three.png
readonly ZOOM_BEFORE_EVIDENCE=p4-zoom-before.png
readonly ZOOM_AFTER_EVIDENCE=p4-zoom-after.png
readonly GRID_SWITCH_PAIRS=10
readonly CLIPBOARD_CAPTURE_SECONDS=1

# ensure_textedit_aerospace: fails closed if AeroSpace is active unless opted in,
# returning 0 with `other_manager=1` when floating TextEdit windows is permitted.
other_manager=''
ensure_textedit_aerospace() {
	other_manager=''
	if pgrep -x "$OTHER_MANAGER" >/dev/null && aerospace list-windows --all >/dev/null 2>&1; then
		[[ "${WM_LIVE_USE_OTHER_MANAGER:-}" == 1 ]] ||
			fail "$OTHER_MANAGER is running and would also move $TEXTEDIT's windows; set WM_LIVE_USE_OTHER_MANAGER=1 to let this check float those windows there" || return 1
		other_manager=1
	fi
}

float_in_aerospace() {
	local pid=$1 window
	[[ -n "$other_manager" ]] || return 0
	for window in $(probe frames "$pid" | jq '.[].id'); do
		aerospace layout floating --window-id "$window" >/dev/null || fail "$OTHER_MANAGER did not let go of window $window" || return 1
	done
}

# start_textedit <expected_windows> <file...>: starts a fresh TextEdit copy
# with the given files and waits for its windows. Sets `textedit_pid`.
textedit_pid=''
start_textedit() {
	local expected=$1 before after
	shift
	before=$(pgrep -x "$TEXTEDIT" || true)
	# A new copy with no saved state: the windows of a copy that already runs stay as they are.
	open -n -F -a "$TEXTEDIT" "$@"
	wait_for "$START_SECONDS" eval "[[ -n \$(comm -13 <(printf '%s\n' $before | sort) <(pgrep -x $TEXTEDIT | sort)) ]]" ||
		fail "$TEXTEDIT did not start" || return 1
	after=$(pgrep -x "$TEXTEDIT" | sort)
	textedit_pid=$(comm -13 <(printf '%s\n' "$before" | sort) <(printf '%s\n' "$after") | head -1)
	started_pids+=("$textedit_pid")
	wait_for "$START_SECONDS" eval "[[ \$(probe frames $textedit_pid | jq length) -eq $expected ]]" ||
		fail "$TEXTEDIT did not open $expected window(s)" || return 1
}

# Three windows of a real app tile, and the real frames are the model's.
# TextEdit is an app like any other, so another window manager would take its
# windows too. The check tells that one to leave these three windows alone,
# and only when it is allowed to: nothing else of that manager changes.
check_tile_three() {
	local pid file files=()
	# A manager that is switched off answers no command and moves no window.
	ensure_textedit_aerospace || return 1
	for file in one two three; do
		printf 'SweetMX live check: %s\n' "$file" >"$scratch/$file.txt"
		files+=("$scratch/$file.txt")
	done
	start_textedit 3 "${files[@]}" || return 1
	pid=$textedit_pid
	float_in_aerospace "$pid" || return 1
	wait_for "$START_SECONDS" frames_rest "$pid" || fail "the $TEXTEDIT windows did not come to rest" || return 1

	start_app && tile "$pid" || return 1
	[[ $(tiled_count) -eq 3 ]] || fail "the model tiles $(tiled_count) windows, not 3" || return 1
	wait_for "$REACTION_SECONDS" frames_match "$pid" || fail 'the real frames are not the frames of wmctl query' || return 1
	fills_screen || fail 'three windows do not fill the screen' || return 1
	mkdir -p "$evidence"
	screencapture -x "$evidence/$EVIDENCE_NAME" || fail 'cannot take the screenshot' || return 1
	printf 'screenshot: %s\n' "$evidence/$EVIDENCE_NAME"

	# The middle window closes, as a user closes it; the other two fill the screen.
	local middle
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

# hide_two <pid>: zooms in, so two of three windows are hidden at the corner.
hide_two() {
	ctl 'do' zoom in >"$scratch/query.json" || return 1
	[[ $(tiled_count) -eq 1 ]] || fail 'zoom in did not leave one window on the screen' || return 1
	! all_on_screen "$1" || fail 'no window is hidden, so the check would prove nothing' || return 1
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
readonly STRANDED_SECONDS=12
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

# The same, but tiling starts again before the app runs again. The next stop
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
	wait_for "$STRANDED_SECONDS" eval "query && [[ \$(tiled_count) -eq 3 ]] && frames_match $window_pid" ||
		fail 'the windows of the app did not tile after it ran again' || return 1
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
readonly LAUNCHER_SAMPLES=9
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

# P3 hotkey live verification constants (ANSI virtual key codes from Events.h).
readonly DEFAULT_BINDING_COUNT=69
readonly HOTKEY_LATENCY_LIMIT_MS=5.0
readonly HOTKEY_TIMING_SAMPLES=25
readonly VK_H=4
readonly VK_J=38
readonly VK_K=40
readonly VK_L=37
readonly VK_R=15
readonly VK_W=13
readonly VK_1=18
readonly VK_2=19
readonly VK_EQUAL=24
readonly VK_MINUS=27
readonly VK_BACKSLASH=42
readonly VK_RETURN=36
readonly VK_SPACE=49
readonly VK_ESCAPE=53
readonly VK_LEFT=123
readonly VK_RIGHT=124
readonly UNBOUND_TEXT_LENGTH=200

# hotkey_seq: sequence number of the last dispatched WM hotkey in query.json.
hotkey_seq() {
	jq -r '.lastHotkey.sequence // 0' "$scratch/query.json"
}

# require_default_bindings: verifies all built-in WM bindings registered cleanly
# before posting any synthetic WM key event.
require_default_bindings() {
	jq -e --argjson expected "$DEFAULT_BINDING_COUNT" '.bindingsCount == $expected and .configError == null' "$scratch/query.json" >/dev/null ||
		fail "expected $DEFAULT_BINDING_COUNT active bindings with no error, saw count=$(jq -r '.bindingsCount' "$scratch/query.json") error=$(jq -r '.configError // "none"' "$scratch/query.json")"
}

# send_hotkey <code> <mods> <expected_chord>: posts a synthetic key event and
# waits until SweetMX dispatches it and refreshes query.json.
send_hotkey() {
	local code=$1 mods=$2 expected_chord=$3 prev
	query || return 1
	prev=$(hotkey_seq)
	probe key "$code" "$mods" >"$scratch/posted_ns" || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(hotkey_seq) -gt $prev ]]" ||
		fail "hotkey $expected_chord was not dispatched" || return 1
	jq -e --arg chord "$expected_chord" '.lastHotkey.chord == $chord' "$scratch/query.json" >/dev/null ||
		fail "expected chord $expected_chord, saw $(jq -r '.lastHotkey.chord // "none"' "$scratch/query.json")"
}

# P3 Live 1: synthetic key events for default bindings produce expected state.
check_hotkeys_defaults() {
	start_windows --count 3 || return 1
	start_app && tile "$window_pid" && require_default_bindings || return 1

	# Focus left / right, move window, split, zoom in / out, grid moves, workspace jumps & send.
	send_hotkey "$VK_LEFT" 'ctrl,opt' 'Ctrl+Opt+Left' || return 1
	send_hotkey "$VK_RIGHT" 'ctrl,opt' 'Ctrl+Opt+Right' || return 1
	send_hotkey "$VK_H" 'ctrl,opt,shift' 'Ctrl+Opt+Shift+H' || return 1
	send_hotkey "$VK_L" 'ctrl,opt,shift' 'Ctrl+Opt+Shift+L' || return 1
	send_hotkey "$VK_EQUAL" 'ctrl,opt' 'Ctrl+Opt+=' || return 1
	[[ $(tiled_count) -eq 1 ]] || fail 'Ctrl+Opt+= did not zoom in to 1 window' || return 1
	send_hotkey "$VK_MINUS" 'ctrl,opt' 'Ctrl+Opt+-' || return 1
	[[ $(tiled_count) -eq 3 ]] || fail 'Ctrl+Opt+- did not zoom out to 3 windows' || return 1
	send_hotkey "$VK_BACKSLASH" 'ctrl,opt' "Ctrl+Opt+\\" || return 1
	send_hotkey "$VK_RETURN" 'ctrl,opt' 'Ctrl+Opt+Return' || return 1
	send_hotkey "$VK_L" 'ctrl,opt' 'Ctrl+Opt+L' || return 1
	jq -e '.state[0] | startswith("grid 1,0 ")' "$scratch/query.json" >/dev/null ||
		fail "Ctrl+Opt+L did not move to grid 1,0: $(jq -r '.state[0]' "$scratch/query.json")" || return 1
	send_hotkey "$VK_H" 'ctrl,opt' 'Ctrl+Opt+H' || return 1
	send_hotkey "$VK_J" 'ctrl,opt' 'Ctrl+Opt+J' || return 1
	send_hotkey "$VK_K" 'ctrl,opt' 'Ctrl+Opt+K' || return 1
	send_hotkey "$VK_2" 'cmd' 'Cmd+2' || return 1
	jq -e '.state[0] | startswith("grid 1,0 ")' "$scratch/query.json" >/dev/null ||
		fail 'Cmd+2 did not jump to workspace 2 (1,0)' || return 1
	send_hotkey "$VK_1" 'cmd' 'Cmd+1' || return 1
	send_hotkey "$VK_2" 'cmd,shift' 'Cmd+Shift+2' || return 1
	[[ $(tiled_count) -eq 2 ]] || fail 'Cmd+Shift+2 did not send one window to workspace 2' || return 1
	send_hotkey "$VK_W" 'opt' 'Opt+W' || return 1
	jq -e '.state[0] | startswith("grid 12,1 ")' "$scratch/query.json" >/dev/null ||
		fail 'Opt+W did not jump to workspace W (12,1)' || return 1
	send_hotkey "$VK_1" 'cmd' 'Cmd+1' || return 1
	send_hotkey "$VK_W" 'opt,shift' 'Opt+Shift+W' || return 1
	[[ $(tiled_count) -eq 1 ]] || fail 'Opt+Shift+W did not send one window to workspace W' || return 1
}

# P3 Live 2: breaking window-manager.toml and reloading keeps old bindings working
# and reports one error with its line number.
check_hotkeys_reload() {
	local config_path="$scratch/$SIMULATED_HOME/$WM_CONFIG_RELPATH"
	start_windows --count 2 || return 1
	start_app && tile "$window_pid" && require_default_bindings || return 1

	mkdir -p "$(dirname "$config_path")"
	cat >"$config_path" <<'EOF'
[bindings]
"ctrl+opt+h" = "grid left"
"ctrl+opt+l" = "fly away"
EOF
	# Reload via hotkey (Ctrl+Opt+R): must fail, record one error, keep old bindings.
	send_hotkey "$VK_R" 'ctrl,opt' 'Ctrl+Opt+R' || return 1
	wait_for "$REACTION_SECONDS" eval "query && jq -e '.configError | test(\":3: unknown command\")' '$scratch/query.json' >/dev/null" ||
		fail "broken reload did not report line 3 error: $(jq -r '.configError // "none"' "$scratch/query.json")" || return 1
	jq -e --argjson expected "$DEFAULT_BINDING_COUNT" '.bindingsCount == $expected' "$scratch/query.json" >/dev/null ||
		fail 'broken reload changed the active bindings count' || return 1
	# Old binding still works after the failed reload.
	send_hotkey "$VK_EQUAL" 'ctrl,opt' 'Ctrl+Opt+=' || return 1
	[[ $(tiled_count) -eq 1 ]] || fail 'old binding Ctrl+Opt+= stopped working after broken reload' || return 1

	# Direct wmctl reload also reports the error and exits non-zero.
	! ctl reload >/dev/null 2>"$scratch/reload_err" || fail 'wmctl reload succeeded on broken config' || return 1
	grep -q ':3: unknown command' "$scratch/reload_err" || fail "unexpected reload error: $(cat "$scratch/reload_err")" || return 1

	# Fixing the config clears the error and swaps to the new bindings atomically.
	cat >"$config_path" <<'EOF'
[bindings]
"ctrl+opt+-" = "zoom out"
"ctrl+opt+r" = "reload config"
EOF
	ctl reload >"$scratch/query.json" || fail 'valid reload failed' || return 1
	jq -e '.configError == null and .bindingsCount == 2' "$scratch/query.json" >/dev/null ||
		fail 'valid reload did not swap to the 2 new bindings' || return 1
	send_hotkey "$VK_MINUS" 'ctrl,opt' 'Ctrl+Opt+-' || return 1
	[[ $(tiled_count) -eq 2 ]] || fail 'reloaded Ctrl+Opt+- did not zoom out' || return 1
}

# P3 Live 3: 200 unbound characters typed into TextEdit all arrive untouched.
check_hotkeys_unbound_text() {
	local pid payload actual
	payload=$(perl -e 'print "abcdefghij" x 20')
	: >"$scratch/unbound.txt"
	# Scope to SweetMX's own PID so tiling never touches existing desktop windows while all hotkeys run.
	start_app && tile "$app_pid" && require_default_bindings || return 1

	start_textedit 1 "$scratch/unbound.txt" || return 1
	pid=$textedit_pid
	force_kill_pids+=("$pid")
	probe activate "$pid" || return 1
	sleep "$REST_SECONDS"
	probe type "$payload" || return 1
	wait_for "$START_SECONDS" eval "[[ \$(probe ax-text $pid | wc -c) -ge $UNBOUND_TEXT_LENGTH ]]" ||
		fail "fewer than $UNBOUND_TEXT_LENGTH characters arrived in $TEXTEDIT" || return 1
	actual=$(probe ax-text "$pid") || return 1
	[[ "$actual" == "$payload" ]] || fail "typed text mismatch (got ${#actual} chars)" || return 1
}

# P3 Live 4: with the switch off, Cmd+1 is unregistered and reaches the focused app.
check_hotkeys_switch_off() {
	local key_log="$scratch/received-keys.log"
	start_windows --count 1 --record-keys "$key_log" || return 1
	start_app && tile "$window_pid" && require_default_bindings || return 1
	probe activate "$window_pid" || return 1
	sleep "$REST_SECONDS"

	# While WM is on, SweetMX intercepts Cmd+1 and the app does not see it.
	send_hotkey "$VK_1" 'cmd' 'Cmd+1' || return 1
	[[ ! -s "$key_log" ]] || fail 'app saw Cmd+1 while the window manager was on' || return 1

	# Turn WM off: every registration is removed and Cmd+1 reaches the focused app.
	ctl off || return 1
	query || return 1
	jq -e '.bindingsCount == 0' "$scratch/query.json" >/dev/null ||
		fail 'turning the window manager off left shortcuts registered' || return 1
	probe activate "$window_pid" || return 1
	sleep "$REST_SECONDS"
	probe key "$VK_1" 'cmd' >/dev/null || return 1
	wait_for "$REACTION_SECONDS" grep -q "^${VK_1}:" "$key_log" ||
		fail 'Cmd+1 did not reach the focused app after turning the window manager off' || return 1
}

# P3 Live 5: Cmd+Space and Opt+Space still open App Search and Clipboard History with WM on.
check_hotkeys_launcher() {
	start_app && tile "$app_pid" && require_default_bindings || return 1
	# Verify this test build actually owns Cmd+Space and Opt+Space before posting synthetic keys.
	jq -e '.launcherShortcuts.application == "Cmd+Space" and .launcherShortcuts.clipboard == "Opt+Space"' "$scratch/query.json" >/dev/null ||
		fail "development build does not own Cmd+Space/Opt+Space (another launcher or SweetMX copy holds them): $(jq -c '.launcherShortcuts' "$scratch/query.json")" || return 1

	probe key "$VK_SPACE" 'cmd' >/dev/null || return 1
	wait_for "$REACTION_SECONDS" probe has-panel "$app_pid" ||
		fail 'Cmd+Space did not open App Search with the window manager on' || return 1
	probe key "$VK_ESCAPE" 'none' >/dev/null || return 1
	wait_for "$REACTION_SECONDS" eval "! probe has-panel $app_pid" ||
		fail 'Escape did not close App Search' || return 1

	probe key "$VK_SPACE" 'opt' >/dev/null || return 1
	wait_for "$REACTION_SECONDS" probe has-panel "$app_pid" ||
		fail 'Opt+Space did not open Clipboard History with the window manager on' || return 1
	probe key "$VK_ESCAPE" 'none' >/dev/null || return 1
	wait_for "$REACTION_SECONDS" eval "! probe has-panel $app_pid" ||
		fail 'Escape did not close Clipboard History' || return 1
}

# P3 Timing: key press to command dispatch median must be under 5 ms (no window moves).
check_hotkeys_timing() {
	local samples=() i code chord posted dispatched delta_ms median
	# Scope to SweetMX's own PID so zero real windows are tiled or moved during timing.
	start_app && tile "$app_pid" && require_default_bindings || return 1

	for i in $(seq "$HOTKEY_TIMING_SAMPLES"); do
		if ((i % 2 == 0)); then
			code=$VK_H
			chord='Ctrl+Opt+H'
		else
			code=$VK_L
			chord='Ctrl+Opt+L'
		fi
		send_hotkey "$code" 'ctrl,opt' "$chord" || return 1
		posted=$(cat "$scratch/posted_ns")
		dispatched=$(jq -r '.lastHotkey.dispatchedAtNs' "$scratch/query.json")
		delta_ms=$(perl -e 'printf "%.3f\n", ($ARGV[0] - $ARGV[1]) / 1000000.0' "$dispatched" "$posted")
		samples+=("$delta_ms")
	done
	median=$(printf '%s\n' "${samples[@]}" | sort -n | sed -n "$(((HOTKEY_TIMING_SAMPLES + 1) / 2))p")
	printf 'hotkey dispatch median: %s ms (limit: %s ms, n=%s)\n' "$median" "$HOTKEY_LATENCY_LIMIT_MS" "$HOTKEY_TIMING_SAMPLES"
	jq -en --argjson median "$median" --argjson limit "$HOTKEY_LATENCY_LIMIT_MS" '$median >= 0 and $median < $limit' >/dev/null ||
		fail "median hotkey dispatch latency $median ms exceeded $HOTKEY_LATENCY_LIMIT_MS ms" || return 1
}

# windows_hidden <pid> <window_id>...: verifies none of the listed windows has
# at least VISIBLE_POINTS inside the tiling area (all are parked at the corner).
windows_hidden() {
	local pid=$1 real ids_json
	shift
	real=$(probe frames "$pid") || return 1
	ids_json=$(printf '%s\n' "$@" | jq -s '.')
	jq -e --argjson ids "$ids_json" --argjson need "$VISIBLE_POINTS" --slurpfile state "$scratch/screen.json" '
		$state[0] as $screen
		| all($ids[]; . as $id
			| [$real[] | select(.id == $id)] as $seen
			| ($seen | length) == 0
			or ($seen[0].x + $need > $screen.x + $screen.width
				or $seen[0].y + $need > $screen.y + $screen.height
				or $seen[0].x + $seen[0].width < $screen.x + $need
				or $seen[0].y + $seen[0].height < $screen.y + $need))
	' --argjson real "$real" <<<'null' >/dev/null
}

# frames_match_subset <expected_frames_json> <pid>: verifies every window in
# expected_frames_json still occupies that frame within FRAME_TOLERANCE.
frames_match_subset() {
	local expected=$1 pid=$2 real
	real=$(probe frames "$pid") || return 1
	jq -en --argjson expected "$expected" --argjson real "$real" --argjson tolerance "$FRAME_TOLERANCE" '
		($expected | length) > 0
		and all($expected[]; . as $want
			| [$real[] | select(.id == $want.id)] as $seen
			| ($seen | length) == 1
			and ([$want.x - $seen[0].x, $want.y - $seen[0].y,
				$want.width - $seen[0].width, $want.height - $seen[0].height]
				| map(fabs) | max) <= $tolerance)
	' >/dev/null
}

# open_helper_window <pid> <expected_total>: signals wm-windows to open one new
# window and waits until SweetMX manages `expected_total` windows.
open_helper_window() {
	local pid=$1 expected_total=$2
	kill -USR1 "$pid" || return 1
	wait_for "$START_SECONDS" eval "query && [[ \$(jq '.windows | length' '$scratch/query.json') -eq $expected_total ]]" ||
		fail "helper did not reach $expected_total managed windows"
}

# P4 Live 1: 3 windows on workspace 1 + 2 on workspace 2 across 20 switches.
check_grid_switch() {
	local ws1_frames ws2_frames i
	local -a ws1_ids=() ws2_ids=()
	start_windows --count 3 || return 1
	start_app && tile "$window_pid" || return 1
	[[ $(tiled_count) -eq 3 ]] || fail "expected 3 tiled windows on workspace 1, saw $(tiled_count)" || return 1
	wait_for "$REACTION_SECONDS" frames_match "$window_pid" || fail 'workspace 1 initial frames did not match model' || return 1
	fills_screen || fail 'workspace 1 windows do not fill the screen' || return 1
	jq -e '.menuBarTitle == "1" and .menuWorkspaceLine == "Workspace: 1 (0,0)"' "$scratch/query.json" >/dev/null ||
		fail "unexpected workspace 1 indicator: $(jq -c '{menuBarTitle, menuWorkspaceLine}' "$scratch/query.json")" || return 1
	ws1_frames=$(probe frames "$window_pid") || return 1
	while IFS= read -r id; do ws1_ids+=("$id"); done < <(jq -r '.[].id' <<<"$ws1_frames")

	ctl 'do' goto 2 >"$scratch/query.json" || return 1
	jq -e '.menuBarTitle == "2" and .menuWorkspaceLine == "Workspace: 2 (1,0)"' "$scratch/query.json" >/dev/null ||
		fail "unexpected workspace 2 indicator: $(jq -c '{menuBarTitle, menuWorkspaceLine}' "$scratch/query.json")" || return 1
	open_helper_window "$window_pid" 4 || return 1
	open_helper_window "$window_pid" 5 || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(tiled_count) -eq 2 ]] && fills_screen && frames_match $window_pid" ||
		fail 'workspace 2 did not tile 2 windows' || return 1
	while IFS= read -r id; do ws2_ids+=("$id"); done < <(jq -r '.windows[] | select(.frame) | .id' "$scratch/query.json")
	ws2_frames=$(probe frames "$window_pid" | jq --argjson ids "$(printf '%s\n' "${ws2_ids[@]}" | jq -s '.')" '[.[] | select(.id as $id | $ids | index($id))]')

	# 20 workspace switches (10 round trips: 1 -> 2).
	for i in $(seq "$GRID_SWITCH_PAIRS"); do
		ctl 'do' goto 1 >"$scratch/query.json" || fail "switch to workspace 1 failed on pair $i" || return 1
		[[ $(tiled_count) -eq 3 ]] || fail "workspace 1 had $(tiled_count) tiled windows on pair $i" || return 1
		ctl 'do' goto 2 >"$scratch/query.json" || fail "switch to workspace 2 failed on pair $i" || return 1
		[[ $(tiled_count) -eq 2 ]] || fail "workspace 2 had $(tiled_count) tiled windows on pair $i" || return 1
	done

	wait_for "$REACTION_SECONDS" frames_match "$window_pid" || fail 'workspace 2 frames drifted after 20 switches' || return 1
	frames_match_subset "$ws2_frames" "$window_pid" || fail 'workspace 2 windows did not keep their frames' || return 1
	windows_hidden "$window_pid" "${ws1_ids[@]}" || fail 'a workspace 1 window remained visible on workspace 2' || return 1
	jq -e '.menuBarTitle == "2" and .menuWorkspaceLine == "Workspace: 2 (1,0)"' "$scratch/query.json" >/dev/null ||
		fail 'menu bar indicator did not stay on workspace 2' || return 1

	ctl 'do' goto 1 >"$scratch/query.json" || return 1
	wait_for "$REACTION_SECONDS" frames_match "$window_pid" || fail 'workspace 1 frames drifted after returning' || return 1
	frames_match_subset "$ws1_frames" "$window_pid" || fail 'workspace 1 windows did not keep their frames' || return 1
	windows_hidden "$window_pid" "${ws2_ids[@]}" || fail 'a workspace 2 window remained visible on workspace 1' || return 1
	jq -e '.menuBarTitle == "1" and .menuWorkspaceLine == "Workspace: 1 (0,0)"' "$scratch/query.json" >/dev/null ||
		fail 'menu bar indicator did not return to workspace 1' || return 1
}

# P4 Live 2: zoom in, open 2 windows, zoom out -> real frames match P1 scenario 3.
check_zoom_create() {
	local screen_line sim_frames real_frames
	start_windows --count 3 || return 1
	start_app && tile "$window_pid" || return 1
	ctl 'do' focus left >"$scratch/query.json" || return 1
	wait_for "$REACTION_SECONDS" frames_match "$window_pid" || fail 'initial 3-window layout did not match model' || return 1
	fills_screen || fail 'initial 3 windows do not fill screen' || return 1
	mkdir -p "$evidence"
	screencapture -x "$evidence/$ZOOM_BEFORE_EVIDENCE" || fail 'cannot capture zoom-before screenshot' || return 1
	printf 'screenshot: %s\n' "$evidence/$ZOOM_BEFORE_EVIDENCE"

	ctl 'do' zoom in >"$scratch/query.json" || return 1
	[[ $(tiled_count) -eq 1 ]] || fail "zoom in left $(tiled_count) windows visible" || return 1
	wait_for "$REACTION_SECONDS" frames_match "$window_pid" || fail 'zoomed window did not fill screen' || return 1
	jq -e '.workspace.zoomDepth == 1 and .menuBarTitle == "1 z1" and .menuWorkspaceLine == "Workspace: 1 (0,0) z1"' "$scratch/query.json" >/dev/null ||
		fail "unexpected zoom indicator: $(jq -c '{workspace, menuBarTitle, menuWorkspaceLine}' "$scratch/query.json")" || return 1
	screencapture -x "$evidence/$ZOOM_AFTER_EVIDENCE" || fail 'cannot capture zoom-after screenshot' || return 1
	printf 'screenshot: %s\n' "$evidence/$ZOOM_AFTER_EVIDENCE"

	open_helper_window "$window_pid" 4 || return 1
	open_helper_window "$window_pid" 5 || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(tiled_count) -eq 3 ]] && jq -e '.workspace.zoomDepth == 1' '$scratch/query.json' >/dev/null" ||
		fail 'opening 2 windows while zoomed did not stay at zoom depth 1 with 3 visible windows' || return 1

	ctl 'do' zoom out >"$scratch/query.json" || return 1
	wait_for "$REACTION_SECONDS" eval "query && [[ \$(tiled_count) -eq 5 ]] && fills_screen && frames_match $window_pid" ||
		fail 'zoom out did not restore all 5 windows matching model frames' || return 1
	jq -e '.workspace.zoomDepth == 0 and .menuBarTitle == "1"' "$scratch/query.json" >/dev/null ||
		fail 'zoom indicator did not clear after zoom out' || return 1

	# Compare real WindowServer frames against `wm-sim` running P1 scenario 3 on this screen rect.
	screen_line=$(jq -r '"\(.screen.x) \(.screen.y) \(.screen.width) \(.screen.height)"' "$scratch/query.json")
	cat >"$scratch/p4-zoom.scn" <<EOF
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
		jq -Rs '[split("\n")[] | select(length > 0) | split(" ") | map(tonumber) | {x: .[0], y: .[1], width: .[2], height: .[3]}] | sort_by(.x, .y)')
	real_frames=$(probe frames "$window_pid" | jq 'map({x, y, width, height}) | sort_by(.x, .y)')
	jq -en --argjson sim "$sim_frames" --argjson real "$real_frames" --argjson tolerance "$FRAME_TOLERANCE" '
		($sim | length) == 5 and ($real | length) == 5
		and all(range(5); . as $i
			| ([$sim[$i].x - $real[$i].x, $sim[$i].y - $real[$i].y,
				$sim[$i].width - $real[$i].width, $sim[$i].height - $real[$i].height]
				| map(fabs) | max) <= $tolerance)
	' >/dev/null || fail "real frames after zoom out differed from wm-sim scenario 3: sim=$sim_frames real=$real_frames" || return 1
}

# P4 Live 3: grid move up into an empty cell, open a window, move down, move up -> window stays.
check_grid_empty_cell() {
	local new_id
	start_windows --count 2 || return 1
	start_app && tile "$window_pid" || return 1
	ctl 'do' grid up >"$scratch/query.json" || return 1
	jq -e '.workspace.x == 0 and .workspace.y == -1 and .workspace.name == null and .menuBarTitle == "(0,-1)" and .menuWorkspaceLine == "Workspace: (0,-1)"' "$scratch/query.json" >/dev/null ||
		fail "unexpected unnamed cell state: $(jq -c '{workspace, menuBarTitle, menuWorkspaceLine}' "$scratch/query.json")" || return 1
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
	local pid
	ensure_textedit_aerospace || return 1
	printf 'SweetMX P4 app search check\n' >"$scratch/app-search.txt"
	start_textedit 1 "$scratch/app-search.txt" || return 1
	pid=$textedit_pid
	force_kill_pids+=("$pid")
	float_in_aerospace "$pid" || return 1
	wait_for "$START_SECONDS" frames_rest "$pid" || fail "the $TEXTEDIT window did not come to rest" || return 1

	start_app && tile "$pid" || return 1
	jq -e '.launcherShortcuts.application == "Cmd+Space"' "$scratch/query.json" >/dev/null ||
		fail "development build does not own Cmd+Space: $(jq -c '.launcherShortcuts' "$scratch/query.json")" || return 1
	[[ $(tiled_count) -eq 1 ]] || fail "expected 1 tiled $TEXTEDIT window on workspace 1" || return 1

	ctl 'do' goto 2 >"$scratch/query.json" || return 1
	[[ $(tiled_count) -eq 0 ]] || fail "$TEXTEDIT remained tiled after switching to workspace 2" || return 1

	probe key "$VK_SPACE" 'cmd' >/dev/null || return 1
	wait_for "$REACTION_SECONDS" probe has-panel "$app_pid" || fail 'Cmd+Space did not open App Search' || return 1
	probe type "$TEXTEDIT" || return 1
	sleep "$REST_SECONDS"
	probe key "$VK_RETURN" 'none' >/dev/null || return 1

	wait_for "$START_SECONDS" eval "query && jq -e '.workspace.name == \"1\" and ([.windows[] | select(.frame)] | length == 1)' '$scratch/query.json' >/dev/null && frames_match $pid" ||
		fail "picking running $TEXTEDIT in App Search did not switch back to workspace 1" || return 1
}

# P4 Live 5: pasting a clip from Clipboard History while zoomed lands in the zoomed window.
check_clipboard_paste_zoomed() {
	local zoomed_id marker sibling
	local -a siblings=()
	start_windows --count 3 --editable || return 1
	start_app && tile "$window_pid" || return 1
	jq -e '.launcherShortcuts.clipboard == "Opt+Space"' "$scratch/query.json" >/dev/null ||
		fail "development build does not own Opt+Space: $(jq -c '.launcherShortcuts' "$scratch/query.json")" || return 1

	ctl 'do' focus left >"$scratch/query.json" || return 1
	ctl 'do' zoom in >"$scratch/query.json" || return 1
	[[ $(tiled_count) -eq 1 ]] || fail 'zoom in did not leave 1 visible window' || return 1
	zoomed_id=$(jq -r '.windows[] | select(.frame) | .id' "$scratch/query.json")
	while IFS= read -r sibling; do siblings+=("$sibling"); done < <(jq -r '.windows[] | select(.frame == null) | .id' "$scratch/query.json")

	marker="sweetmx-p4-zoom-paste-$$"
	printf '%s' "$marker" | pbcopy
	sleep "$CLIPBOARD_CAPTURE_SECONDS"

	probe key "$VK_SPACE" 'opt' >/dev/null || return 1
	wait_for "$REACTION_SECONDS" probe has-panel "$app_pid" || fail 'Opt+Space did not open Clipboard History while zoomed' || return 1
	sleep "$REST_SECONDS"
	probe key "$VK_RETURN" 'none' >/dev/null || return 1

	wait_for "$START_SECONDS" eval "[[ \$(probe ax-text $window_pid $zoomed_id) == *'$marker'* ]]" ||
		fail 'pasted clip did not land in the zoomed window (verify paste permission for the debug build)' || return 1
	for sibling in "${siblings[@]}"; do
		[[ -z "$(probe ax-text "$window_pid" "$sibling")" ]] || fail "hidden sibling $sibling unexpectedly received pasted text" || return 1
	done
	query || return 1
	jq -e '.workspace.zoomDepth == 1 and .menuBarTitle == "1 z1"' "$scratch/query.json" >/dev/null ||
		fail 'clipboard paste disturbed zoom state' || return 1
	windows_hidden "$window_pid" "${siblings[@]}" || fail 'clipboard paste revealed hidden siblings' || return 1
}

# P4 Live 6: quitting SweetMX while zoomed on workspace 3 restores every window across all workspaces.
check_quit_zoomed_restore() {
	local original
	start_windows --count 6 || return 1
	original=$(probe frames "$window_pid") || return 1
	start_app && tile "$window_pid" || return 1
	[[ $(tiled_count) -eq 6 ]] || fail "expected 6 tiled windows, saw $(tiled_count)" || return 1

	ctl 'do' send 2 >/dev/null || return 1
	ctl 'do' send 2 >/dev/null || return 1
	ctl 'do' send 3 >/dev/null || return 1
	ctl 'do' send 3 >/dev/null || return 1
	ctl 'do' send 3 >/dev/null || return 1
	ctl 'do' goto 3 >"$scratch/query.json" || return 1
	[[ $(tiled_count) -eq 3 ]] || fail "expected 3 windows on workspace 3, saw $(tiled_count)" || return 1
	ctl 'do' zoom in >"$scratch/query.json" || return 1
	[[ $(tiled_count) -eq 1 ]] || fail 'zoom in on workspace 3 did not leave 1 visible window' || return 1
	jq -e '.workspace.name == "3" and .workspace.zoomDepth == 1 and .menuBarTitle == "3 z1" and (.workspaces | length == 3)' "$scratch/query.json" >/dev/null ||
		fail "unexpected multi-workspace zoomed state: $(jq -c '{workspace, menuBarTitle, workspaces}' "$scratch/query.json")" || return 1
	! all_on_screen "$window_pid" || fail 'expected hidden windows across workspaces before quitting' || return 1

	kill -TERM "$app_pid"
	wait_for "$START_SECONDS" eval "! kill -0 $app_pid 2>/dev/null" || fail 'SweetMX did not quit on SIGTERM' || return 1
	all_on_screen "$window_pid" || fail 'at least one window remained hidden after quitting while zoomed on workspace 3' || return 1
	frames_are "$original" "$window_pid" || fail 'quitting while zoomed did not restore every window to its original frame' || return 1
}
