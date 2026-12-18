#!/usr/bin/env bash
# P3 live hotkey, reload, text isolation, and dispatch-latency checks; sourced by run.sh.
# Each check_* function returns 0 on pass and 1 on failure.

# shellcheck source=scripts/wm-live/lib.sh
[[ -n "${WM_LIVE_LIB_LOADED:-}" ]] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# shellcheck source=scripts/wm-live/lib-assertions.sh
[[ -n "${WM_LIVE_ASSERTIONS_LOADED:-}" ]] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-assertions.sh"
# shellcheck source=scripts/wm-live/lib-apps.sh
[[ -n "${WM_LIVE_APPS_LOADED:-}" ]] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-apps.sh"

# P3 hotkey live verification constants (ANSI virtual key codes from Events.h).
readonly DEFAULT_BINDING_COUNT=73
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
readonly VK_RIGHT_BRACKET=30
readonly VK_LEFT_BRACKET=33
readonly VK_BACKSLASH=42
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

	# Focus left / right, display focus & move, move window, split, zoom in / out, grid moves, workspace jumps & send.
	send_hotkey "$VK_LEFT" 'ctrl,opt' 'Ctrl+Opt+Left' || return 1
	send_hotkey "$VK_RIGHT" 'ctrl,opt' 'Ctrl+Opt+Right' || return 1
	send_hotkey "$VK_RIGHT_BRACKET" 'ctrl,opt' 'Ctrl+Opt+]' || return 1
	send_hotkey "$VK_LEFT_BRACKET" 'ctrl,opt' 'Ctrl+Opt+[' || return 1
	send_hotkey "$VK_RIGHT_BRACKET" 'ctrl,opt,shift' 'Ctrl+Opt+Shift+]' || return 1
	send_hotkey "$VK_LEFT_BRACKET" 'ctrl,opt,shift' 'Ctrl+Opt+Shift+[' || return 1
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
	send_hotkey "$VK_2" 'cmd,opt' 'Opt+Cmd+2' || return 1
	[[ $(tiled_count) -eq 2 ]] || fail 'Opt+Cmd+2 did not send one window to workspace 2' || return 1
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

	open_launcher 'cmd' 'App Search (Cmd+Space)' || return 1
	dismiss_launcher 'App Search' || return 1

	open_launcher 'opt' 'Clipboard History (Opt+Space)' || return 1
	dismiss_launcher 'Clipboard History' || return 1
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
