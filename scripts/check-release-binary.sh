#!/usr/bin/env bash
# Proves that a built release program holds no development-only code.
#
# Development builds include the window manager control socket (`wmctl`) and the
# isolated Quick Scratchpad dogfood runner. Neither may ship in Release builds:
# both sit behind `#if DEBUG`, and this check reads raw symbols, demangled Swift
# symbols, and strings in the built binary to prove the compiler left them out.
#
# It fails closed: a name that is no longer in the sources fails the check too,
# because a stale list would silently pass any program.
# Usage: scripts/check-release-binary.sh <program>   (make release-check)
# Environment: requires nm, otool, strings, swift, and repository source directories.
# Exit: 0 when no dev-only symbols, strings, or frameworks appear; 1 on leaks, stale lists, or errors.
set -euo pipefail

# Types that exist only in development-only code. A type that was compiled in
# leaves its name in raw or demangled symbols even when nothing calls it.
readonly DEV_ONLY_TYPES=(
	ControlSocket
	ControlWire
	DevelopmentFault
	ScratchpadDogfoodRunner
	ScratchpadDogfoodAppDelegate
	ScratchpadDogfoodCapture
	ScratchpadDogfoodFrameProbe
	ScratchpadDogfoodFrameRegistry
	ScratchpadDogfoodHarness
	ScratchpadDogfoodMetrics
	ScratchpadDogfoodLaunch
	DebugGeometrySnapshot
	debugGeometrySnapshot
	debugForceFullRestyle
	debugTextView
)
# Text that only development-only code holds: control socket and dogfood keys.
readonly DEV_ONLY_TEXT=(
	SWEETMX_WM_SOCKET
	control.sock
	SWEETMX_SCRATCHPAD_DOGFOOD_DIR
	SWEETMX_SCRATCHPAD_DOGFOOD_OUT
	SWEETMX_SCRATCHPAD_DOGFOOD_FILTER
	ScratchpadDogfoodRootSpace
)
# Case-insensitive symbol/string prefixes that must never appear in Release.
readonly DEV_ONLY_PREFIXES=(
	ScratchpadDogfood
	Dogfood
)
# Frameworks linked exclusively by development-only code.
readonly DEV_ONLY_FRAMEWORKS=(
	ScreenCaptureKit
)
# Where that code lives; each name must still be found there.
readonly DEV_ONLY_SOURCES=(
	Sources/WMControl
	Sources/SweetMX/WindowManager
	Sources/SweetMX/Scratchpad
)

fail() {
	printf '❌ release-check: %s\n' "$1" >&2
	exit 1
}

[[ $# -eq 1 ]] || fail "usage: $0 <program>"
readonly program=$1
[[ -f "$program" ]] || fail "$program is not a file; build it first"
for tool in nm otool strings swift; do
	command -v "$tool" >/dev/null 2>&1 || fail "$tool is not installed"
done

for name in "${DEV_ONLY_TYPES[@]}" "${DEV_ONLY_TEXT[@]}" "${DEV_ONLY_PREFIXES[@]}" "${DEV_ONLY_FRAMEWORKS[@]}"; do
	grep -rqF -- "$name" "${DEV_ONLY_SOURCES[@]}" ||
		fail "'$name' is not in ${DEV_ONLY_SOURCES[*]}; update the names in $0"
done

# Symbols only, without the debug map: that map lists the path of every object
# file, and a file that compiled to nothing is still listed there.
symbols=$(nm "$program") || fail "cannot read the symbols of $program"
demangled=$(swift demangle <<<"$symbols") || fail "cannot demangle symbols of $program"
# Strip `.o` references so object-file debug paths cannot cause false matches on dead files.
text=$(strings -a - "$program" | grep -v '\.o$') || fail "cannot read $program"
linked=$(otool -L "$program") || fail "cannot read linked libraries of $program"

found=()
for name in "${DEV_ONLY_TYPES[@]}"; do
	if grep -qF -- "$name" <<<"$symbols" || grep -qF -- "$name" <<<"$demangled"; then
		found+=("$name")
	fi
done
for name in "${DEV_ONLY_TEXT[@]}"; do
	if grep -qF -- "$name" <<<"$text"; then
		found+=("$name")
	fi
done
for prefix in "${DEV_ONLY_PREFIXES[@]}"; do
	if grep -qiF -- "$prefix" <<<"$symbols" ||
		grep -qiF -- "$prefix" <<<"$demangled" ||
		grep -qiF -- "$prefix" <<<"$text"; then
		found+=("prefix:$prefix")
	fi
done
for fw in "${DEV_ONLY_FRAMEWORKS[@]}"; do
	if grep -qF -- "$fw" <<<"$linked"; then
		found+=("framework:$fw")
	fi
done
if [[ ${#found[@]} -gt 0 ]]; then
	fail "$program holds development-only code: ${found[*]}"
fi
printf 'Release program holds no control socket or dogfood code: %s\n' "$program"
