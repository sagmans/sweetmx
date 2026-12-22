#!/usr/bin/env bash
# Core harness lifecycle, process, socket, and helper-window primitives for
# live window manager checks; sourced by run.sh and each check module.
#
# Every check works on windows it opened itself. The development build is told
# to manage only those processes (`wmctl scope`), runs with a home folder of its
# own and with tiling off at its start, and is stopped by process ID, so a
# check never moves a window or ends a process that belongs to the person at
# the Mac.
# Sourced-only library; helper functions return 0 on success and 1 on failure.

[[ -z "${WM_LIVE_LIB_LOADED:-}" ]] || return 0
WM_LIVE_LIB_LOADED=1

# How long a tool may take to start, and how often a wait looks again.
readonly START_SECONDS=10
readonly POLL_SECONDS=0.05
# A closed gap, a withdrawn permission, an indicator update and a returned
# window must show within this long.
# shellcheck disable=SC2034  # shared timeout constant used by sourced helper and check modules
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
readonly SIMULATED_HOME_FILES=(
	"$WM_CONFIG_RELPATH"
	"$WM_RESCUE_RELPATH"
	"$WM_SESSION_RELPATH"
	"$APP_SETTINGS_RELPATH"
	"$APP_CACHE_RELPATH"
)
# Setting keys passed as launch arguments so live checks stay independent of
# saved UserDefaults (`preferenceKey` in WindowManagerController.swift).
readonly TILING_SETTING=WindowManager.tiling
readonly APP_SHORTCUT_SETTING=GlobalShortcut.application
readonly CLIPBOARD_SHORTCUT_SETTING=GlobalShortcut.clipboard
readonly CLIPBOARD_PAUSED_SETTING=ClipboardCapturePaused
readonly SETTINGS_SYNCED_SETTING=AppSettings.synced
readonly SOCKET_FOLDER=sock
readonly SOCKET_FOLDER_MODE=700
readonly DEFAULT_EVIDENCE=.build/wm-live/evidence
readonly evidence=${WM_LIVE_EVIDENCE:-$DEFAULT_EVIDENCE}

# Set by run.sh before a check runs: the folder of this run, and the folder
# of the built tools.
scratch=''
bin_dir=''

app_pid=''
window_pid=''
# Assigned by setup_six_windows_and_zoom_b for sourced live check modules.
# shellcheck disable=SC2034
wm_live_original_frames=''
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

# clear_simulated_home: removes per-check config, rescue, session, settings,
# and app-cache files from the simulated home so checks start from clean defaults.
clear_simulated_home() {
	[[ -n "$scratch" ]] || return 0
	local rel
	for rel in "${SIMULATED_HOME_FILES[@]}"; do
		rm -f -- "$scratch/$SIMULATED_HOME/$rel"
	done
}

# launch_app: starts a development build of SweetMX against the current
# simulated home folder without clearing per-check config or rescue files.
launch_app() {
	mkdir -p "$scratch/$SIMULATED_HOME"
	[[ -d "$scratch/$SOCKET_FOLDER" ]] || mkdir -m "$SOCKET_FOLDER_MODE" "$scratch/$SOCKET_FOLDER"
	export SWEETMX_WM_SOCKET="$scratch/$SOCKET_FOLDER/control.sock"
	# CFFIXED_USER_HOME isolates FileManager/UserDefaults lookups from the user's real home.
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
# Command-line arguments win over saved UserDefaults in the real home, so
# tiling starts off and launcher shortcuts pin to the default presets.
start_app() {
	clear_simulated_home
	launch_app
}

# end_started: ends every process a check started, by ID, and clears per-check
# simulated-home files so later checks start from clean defaults.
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
		# SIGCONT wakes helpers left SIGSTOP'd by a failed check so SIGTERM can terminate them.
		kill -CONT "$pid" 2>/dev/null || true
		kill "$pid" 2>/dev/null || true
	done
	started_pids=()
	clear_simulated_home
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

# setup_six_windows_and_zoom_b: opens 6 helper windows, launches SweetMX, sends
# windows to workspaces A and B, focuses B, and zooms in. Sets `wm_live_original_frames`.
setup_six_windows_and_zoom_b() {
	start_windows --count 6 || return 1
	# shellcheck disable=SC2034  # exported into caller shell for frame restoration checks
	wm_live_original_frames=$(probe frames "$window_pid") || return 1
	start_app && tile "$window_pid" || return 1
	[[ $(tiled_count) -eq 6 ]] || fail "expected 6 tiled windows, saw $(tiled_count)" || return 1

	ctl 'do' send A >/dev/null || return 1
	ctl 'do' send A >/dev/null || return 1
	ctl 'do' send B >/dev/null || return 1
	ctl 'do' send B >/dev/null || return 1
	ctl 'do' send B >/dev/null || return 1
	ctl 'do' goto B >"$scratch/query.json" || return 1
}

# query: the build's state, into query.json.
query() {
	ctl query >"$scratch/query.json"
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
