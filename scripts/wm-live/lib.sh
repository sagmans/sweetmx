#!/usr/bin/env bash
# Shared harness primitives for the live window manager checks; sourced by run.sh
# and each check module.
#
# Every check works on windows it opened itself. The development build is told
# to manage only those processes (`wmctl scope`), runs with a home folder of its
# own and with tiling off at its start, and is stopped by process ID, so a
# check never moves a window or ends a process that belongs to the person at
# the Mac.

[[ -z "${WM_LIVE_LIB_LOADED:-}" ]] || return 0
WM_LIVE_LIB_LOADED=1

# A real frame may differ from the model's by this many points and still match.
readonly FRAME_TOLERANCE=2
# Whole-point edge snapping in Layout.swift rounds each edge by at most half a
# point, so snapped outer edges stay within 1 pt of screen + outer (matching
# WMState.snapTolerance).
readonly SNAP_TOLERANCE=1
# How long a tool may take to start, and how often a wait looks again.
readonly START_SECONDS=10
readonly POLL_SECONDS=0.05
# A closed gap, a withdrawn permission, an indicator update and a returned
# window must show within this long.
readonly REACTION_SECONDS=1
# Two frame readings this far apart must match before a new window is at rest.
readonly REST_SECONDS=0.3
# The helper windows close by themselves after this long, so a check that dies
# cannot leave them on the screen.
readonly WINDOW_LIFETIME=300
readonly SIMULATED_HOME=home
readonly WM_CONFIG_RELPATH='Library/Application Support/SweetMX/window-manager.toml'
readonly WM_RESCUE_RELPATH='Library/Application Support/SweetMX/wm-rescue.json'
readonly WM_SESSION_RELPATH='Library/Application Support/SweetMX/wm-session.json'
readonly APP_SETTINGS_RELPATH='Library/Application Support/SweetMX/app-settings.json'
readonly APP_CACHE_RELPATH='Library/Application Support/SweetMX/applications_cache.json'
# The name of the setting that the menu switch saves (`preferenceKey` in
# WindowManagerController.swift), plus launcher shortcut overrides so live
# checks stay independent of the user's saved UserDefaults.
readonly TILING_SETTING=WindowManager.tiling
readonly APP_SHORTCUT_SETTING=GlobalShortcut.application
readonly CLIPBOARD_SHORTCUT_SETTING=GlobalShortcut.clipboard
readonly CLIPBOARD_PAUSED_SETTING=ClipboardCapturePaused
readonly SETTINGS_SYNCED_SETTING=AppSettings.synced
readonly SOCKET_FOLDER=sock
readonly SOCKET_FOLDER_MODE=700
readonly VISIBLE_POINTS=40
readonly VK_RETURN=36
readonly VK_SPACE=49
readonly VK_ESCAPE=53
readonly TEXTEDIT=TextEdit
readonly OTHER_MANAGER=AeroSpace
readonly DEFAULT_EVIDENCE=.build/wm-live/evidence
readonly evidence=${WM_LIVE_EVIDENCE:-$DEFAULT_EVIDENCE}

# Set by run.sh before a check runs: the folder of this run, and the folder
# of the built tools.
scratch=''
bin_dir=''

app_pid=''
window_pid=''
textedit_pid=''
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

# launch_app: starts a development build of SweetMX against the current
# simulated home folder without clearing per-check config or rescue files.
launch_app() {
	mkdir -p "$scratch/$SIMULATED_HOME"
	[[ -d "$scratch/$SOCKET_FOLDER" ]] || mkdir -m "$SOCKET_FOLDER_MODE" "$scratch/$SOCKET_FOLDER"
	export SWEETMX_WM_SOCKET="$scratch/$SOCKET_FOLDER/control.sock"
	CFFIXED_USER_HOME="$scratch/$SIMULATED_HOME" "$bin_dir/SweetMX" \
		"-$TILING_SETTING" NO \
		"-$APP_SHORTCUT_SETTING" commandSpace \
		"-$CLIPBOARD_SHORTCUT_SETTING" optionSpace \
		"-$CLIPBOARD_PAUSED_SETTING" NO \
		"-$SETTINGS_SYNCED_SETTING" YES \
		>>"$scratch/app.log" 2>&1 &
	app_pid=$!
	started_pids+=("$app_pid")
	wait_for "$START_SECONDS" ctl query || fail "the development build did not answer on $SWEETMX_WM_SOCKET"
}

# start_app: a development build of SweetMX with its own clean home folder and
# its own socket. Sets `app_pid`.
#
# The home folder does not keep the system from reading the settings that a
# build saved in the real home. Command-line arguments win over saved settings,
# so tiling starts off and launcher shortcuts pin to the default presets.
start_app() {
	rm -f -- "$scratch/$SIMULATED_HOME/$WM_CONFIG_RELPATH"
	rm -f -- "$scratch/$SIMULATED_HOME/$WM_RESCUE_RELPATH"
	rm -f -- "$scratch/$SIMULATED_HOME/$WM_SESSION_RELPATH"
	rm -f -- "$scratch/$SIMULATED_HOME/$APP_SETTINGS_RELPATH"
	rm -f -- "$scratch/$SIMULATED_HOME/$APP_CACHE_RELPATH"
	launch_app
}

# end_started: ends every process a check started, by ID, and removes any
# per-check config and rescue files so later checks start from clean defaults.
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
		rm -f -- "$scratch/$SIMULATED_HOME/$WM_RESCUE_RELPATH"
		rm -f -- "$scratch/$SIMULATED_HOME/$WM_SESSION_RELPATH"
		rm -f -- "$scratch/$SIMULATED_HOME/$APP_SETTINGS_RELPATH"
		rm -f -- "$scratch/$SIMULATED_HOME/$APP_CACHE_RELPATH"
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
	jq '[.displays[].screen]' "$scratch/query.json" >"$scratch/displays.json"
}

# query: the build's state, into query.json.
query() {
	ctl query >"$scratch/query.json"
}

# focused_display_id: the CoreGraphics display ID of the currently focused display.
focused_display_id() {
	jq -e '[.displays[] | select(.focused)][0].id' "$scratch/query.json"
}

# tiled_count: how many windows the model tiles on the focused display.
tiled_count() {
	local display_id
	display_id=$(focused_display_id) || return 1
	display_tiled_count "$display_id"
}

# display_tiled_count <display_id>: how many windows the model tiles on <display_id>.
display_tiled_count() {
	jq --argjson d "$1" '[.windows[] | select(.frame and .display == $d)] | length' "$scratch/query.json"
}

# frames_match_subset <expected_frames_json> <pid>...: verifies every window in
# expected_frames_json occupies that frame within FRAME_TOLERANCE.
frames_match_subset() {
	local expected=$1 real
	shift
	real=$(probe frames "$@") || return 1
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

# frames_match <pid>...: every window the model has on the screen is where the
# model says, as the window server sees it.
frames_match() {
	local expected
	expected=$(jq '[.windows[] | select(.frame) | {id} + .frame]' "$scratch/query.json") || return 1
	frames_match_subset "$expected" "$@"
}

# fills_screen: the tiled frames on the focused display cover its whole tiling
# area and nothing more. Scoping to the focused display keeps the check valid
# on multi-monitor Macs where secondary displays hold their own tiled windows.
fills_screen() {
	local display_id
	display_id=$(focused_display_id) || return 1
	fills_display "$display_id"
}

# fills_display <display_id>: the tiled frames on <display_id> cover its whole
# tiling area once active inner and outer gaps are accounted for.
fills_display() {
	jq -e --argjson d "$1" --argjson tolerance "$FRAME_TOLERANCE" --argjson snap "$SNAP_TOLERANCE" '
		([.displays[] | select(.id == $d)][0].screen) as $screen
		| .gaps as $gaps
		| [.windows[] | select(.frame and .display == $d) | .frame] as $frames
		| if $screen == null
			or ($gaps | type) != "object"
			or ($gaps.inner | type) != "number"
			or ($gaps.outer | type) != "number"
			or $gaps.inner < 0 or $gaps.outer < 0
			or ($frames | length) == 0 then
			false
		else
			# Layout insets each leaf by inner/2 from its partition box, so inflating each
			# frame by inner reconstructs the exact partition of screen inset by (outer - inner/2).
			($screen.width - 2 * $gaps.outer + $gaps.inner) as $root_w
			| ($screen.height - 2 * $gaps.outer + $gaps.inner) as $root_h
			| ([$screen.x, $screen.x + $gaps.outer - $snap] | max) as $min_x
			| ([$screen.y, $screen.y + $gaps.outer - $snap] | max) as $min_y
			| ([$screen.x + $screen.width, $screen.x + $screen.width - $gaps.outer + $snap] | min) as $max_x
			| ([$screen.y + $screen.height, $screen.y + $screen.height - $gaps.outer + $snap] | min) as $max_y
			| ([$frames[] | (.width + $gaps.inner) * (.height + $gaps.inner)] | add) as $tiled
			| $root_w > 0 and $root_h > 0
				and all($frames[];
					.width > 0 and .height > 0
					and .x >= $min_x and .y >= $min_y
					and (.x + .width) <= $max_x
					and (.y + .height) <= $max_y)
				and (($tiled - ($root_w * $root_h)) | fabs) <= $tolerance * ($root_w + $root_h)
		end
	' "$scratch/query.json" >/dev/null
}

# all_on_screen <pid>...: every window of the processes is inside at least one connected
# display's tiling area for more than its corner. A hidden window shows one point; a real one
# shows its title bar.
all_on_screen() {
	local real
	real=$(probe frames "$@") || return 1
	jq -e --argjson need "$VISIBLE_POINTS" --slurpfile displays "$scratch/displays.json" '
		$displays[0] as $screens
		| length > 0
		and all(.[]; . as $w
			| any($screens[]; $w.x + $need <= .x + .width and $w.y + $need <= .y + .height
				and $w.x + $w.width >= .x + $need and $w.y + $w.height >= .y + $need))
	' <<<"$real" >/dev/null
}

# windows_hidden <pid> <window_id>...: verifies every listed window (at least one)
# has fewer than VISIBLE_POINTS inside every connected display's tiling area.
windows_hidden() {
	local pid=$1 real ids_json
	shift
	[[ $# -gt 0 ]] || return 1
	real=$(probe frames "$pid") || return 1
	ids_json=$(printf '%s\n' "$@" | jq -s '.') || return 1
	jq -en --argjson ids "$ids_json" --argjson real "$real" --argjson need "$VISIBLE_POINTS" --slurpfile displays "$scratch/displays.json" '
		$displays[0] as $screens
		| ($ids | length) > 0
		and all($ids[]; . as $id
			| [$real[] | select(.id == $id)] as $seen
			| ($seen | length) == 0
			or all($screens[]; $seen[0].x + $need > .x + .width
				or $seen[0].y + $need > .y + .height
				or $seen[0].x + $seen[0].width < .x + $need
				or $seen[0].y + $seen[0].height < .y + $need))
	' >/dev/null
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

# hide_two <pid>: zooms in, so two of three windows are hidden at the corner.
hide_two() {
	ctl 'do' zoom in >"$scratch/query.json" || return 1
	[[ $(tiled_count) -eq 1 ]] || fail 'zoom in did not leave one window on the screen' || return 1
	! all_on_screen "$1" || fail 'no window is hidden, so the check would prove nothing' || return 1
}

indicator_matches() {
	local title=$1 menu_line=${2:-}
	query || return 1
	if [[ -n "$menu_line" ]]; then
		jq -e --arg title "$title" --arg menu "$menu_line" \
			'.menuBarTitle == $title and .menuWorkspaceLine == $menu' "$scratch/query.json" >/dev/null
	else
		jq -e --arg title "$title" '.menuBarTitle == $title' "$scratch/query.json" >/dev/null
	fi
}

# expect_indicator <title> [menu_line]: waits for asynchronous onWorkspaceChange
# delivery to update SweetMX's real menu bar button title and dropdown line.
expect_indicator() {
	local title=$1 menu_line=${2:-}
	wait_for "$REACTION_SECONDS" indicator_matches "$title" "$menu_line" ||
		fail "expected indicator title='$title' menu='${menu_line:-*}', saw $(jq -c '{menuBarTitle, menuWorkspaceLine}' "$scratch/query.json")"
}

# open_helper_window <pid> <expected_total>: signals wm-windows to open one new
# window and waits until SweetMX manages `expected_total` windows.
open_helper_window() {
	local pid=$1 expected_total=$2
	kill -USR1 "$pid" || return 1
	wait_for "$START_SECONDS" eval "query && [[ \$(jq '.windows | length' '$scratch/query.json') -eq $expected_total ]]" ||
		fail "helper did not reach $expected_total managed windows"
}

# save_screenshot <name>: captures a screen evidence PNG into the evidence folder.
save_screenshot() {
	local name=$1
	mkdir -p "$evidence"
	screencapture -x "$evidence/$name" || fail "cannot take screenshot $name" || return 1
	printf 'screenshot: %s\n' "$evidence/$name"
}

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
