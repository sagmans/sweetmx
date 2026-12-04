#!/usr/bin/env bash
# Proves that a built program holds no development-only window manager code.
#
# A development build has a control socket, so `wmctl` can send commands to
# the window manager and act out faults. The shipped app must not have it: a
# socket that moves windows on request is an attack surface. The code sits in
# `#if DEBUG`, and this check reads the built program to prove that the
# compiler left it out.
#
# It fails closed: a name that is no longer in the sources fails the check
# too, because a list of stale names would pass any program.
# Usage: scripts/check-release-binary.sh <program>   (make release-check)
set -euo pipefail

# Types that exist only in the development-only code. A type that was compiled
# in leaves its name in the symbols, even when nothing calls it.
readonly DEV_ONLY_TYPES=(
	ControlSocket
	ControlWire
	DevelopmentFault
	ScratchpadDogfoodRunner
	ScratchpadDogfoodAppDelegate
	ScratchpadDogfoodCapture
	ScratchpadDogfoodFrameProbe
)
# Text that only that code holds: control socket and dogfood environment keys.
readonly DEV_ONLY_TEXT=(
	SWEETMX_WM_SOCKET
	control.sock
	SWEETMX_SCRATCHPAD_DOGFOOD_DIR
	SWEETMX_SCRATCHPAD_DOGFOOD_OUT
)
# Where that code lives; each name must still be found there.
readonly DEV_ONLY_SOURCES=(
	Sources/WMControl
	Sources/SweetMX/WindowManager
	Sources/SweetMX/Scratchpad/Dogfood
)

fail() {
	printf '❌ release-check: %s\n' "$1" >&2
	exit 1
}

[[ $# -eq 1 ]] || fail "usage: $0 <program>"
readonly program=$1
[[ -f "$program" ]] || fail "$program is not a file; build it first"
for tool in nm strings; do
	command -v "$tool" >/dev/null 2>&1 || fail "$tool is not installed"
done

for name in "${DEV_ONLY_TYPES[@]}" "${DEV_ONLY_TEXT[@]}"; do
	grep -rqF -- "$name" "${DEV_ONLY_SOURCES[@]}" ||
		fail "'$name' is not in ${DEV_ONLY_SOURCES[*]}; update the names in $0"
done

# Symbols only, without the debug map: that map lists the path of every object
# file, and a file that compiled to nothing is still listed there.
symbols=$(nm "$program") || fail "cannot read the symbols of $program"
text=$(strings -a - "$program" | grep -v '\.o$') || fail "cannot read $program"
found=()
for name in "${DEV_ONLY_TYPES[@]}"; do
	if grep -qF -- "$name" <<<"$symbols"; then
		found+=("$name")
	fi
done
for name in "${DEV_ONLY_TEXT[@]}"; do
	if grep -qF -- "$name" <<<"$text"; then
		found+=("$name")
	fi
done
if [[ ${#found[@]} -gt 0 ]]; then
	fail "$program holds development-only code: ${found[*]}"
fi
printf 'Release program holds no control socket code: %s\n' "$program"
