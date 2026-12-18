#!/usr/bin/env bash
# Geometry, frame, display, visibility, and menu-bar indicator assertions for
# live window manager checks; sourced by run.sh and check modules.
# Sourced-only library; assertion functions return 0 when matched and 1 otherwise.

[[ -z "${WM_LIVE_ASSERTIONS_LOADED:-}" ]] || return 0
WM_LIVE_ASSERTIONS_LOADED=1

# shellcheck source=scripts/wm-live/lib.sh
[[ -n "${WM_LIVE_LIB_LOADED:-}" ]] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

# A real frame may differ from the model's by this many points and still match.
readonly FRAME_TOLERANCE=2
# Whole-point edge snapping in Layout.swift rounds each edge by at most half a
# point, so snapped outer edges stay within 1 pt of screen + outer (matching
# WMState.snapTolerance).
readonly SNAP_TOLERANCE=1
# Minimum visible corner extent in points distinguishing on-screen from hidden.
readonly VISIBLE_POINTS=40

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

# Matches the menu bar title and, when provided, the dropdown workspace line.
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
