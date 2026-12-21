#!/usr/bin/env bash
# Scenario checks for the window manager: run its development tools as a user
# does and compare what they print and how they exit. They carry the proof for
# each window manager step, so `make test` runs them and `pre-push` runs them
# on every pushed tip.
#
# A scenario file (Tests/WMScenarios/<name>.scn) is a list of inputs for the
# window manager model. `wm-sim` prints the screen after each line, and that
# output must equal <name>.expected byte for byte. To add or change one, write
# the .scn file, run `swift run wm-sim <file> > <name>.expected`, and read the
# result line by line before committing it: the expected file is the proof.
# Usage: WM_SCENARIO_TIMEOUT=<s> WM_FUZZ_TIMEOUT=<s> scripts/wm-scenarios.sh
#        (make wm-scenarios)
# Environment: requires swift, timeout, diff, grep, WM_SCENARIO_TIMEOUT, and WM_FUZZ_TIMEOUT.
# Exit: 0 when all scenarios, golden files, fuzzers, and CLI checks pass; 1 on any failure.
set -euo pipefail

readonly RUN_SECONDS="${WM_SCENARIO_TIMEOUT:?set by make wm-scenarios}"
readonly FUZZ_SECONDS="${WM_FUZZ_TIMEOUT:?set by make wm-scenarios}"
readonly SIMULATOR=wm-sim
readonly CONTROL=wmctl
# The model version is semantic; the exact value lives only in WMCore.
readonly VERSION_LINE="^${SIMULATOR} [0-9]+\.[0-9]+\.[0-9]+\$"
readonly USAGE_LINE="usage: ${SIMULATOR} .*"
# The control client prints the reason first and then one usage line for each
# request it knows.
readonly CONTROL_USAGE_LINES="${CONTROL}: (no request|not a request: .*)|usage: ${CONTROL} .*| +${CONTROL} .*"
# The client reads the socket path from this variable. The scenarios set it,
# so they never reach a development build that happens to run.
readonly CONTROL_PATH_VARIABLE=SWEETMX_WM_SOCKET
# Longer than a socket address can hold on any system.
readonly LONG_PATH_LENGTH=200
# sysexits.h values the tools use: a bad command line, and a service that is
# not there yet.
readonly EXIT_OK=0
readonly EXIT_USAGE=64
readonly EXIT_DATA=65
readonly EXIT_NO_INPUT=66
readonly EXIT_UNAVAILABLE=69
readonly SCENARIO_DIR=Tests/WMScenarios
# Files the model must refuse; each has the one error line it must print.
readonly INVALID_DIR="$SCENARIO_DIR/invalid"
readonly CONFIG_DIR="$SCENARIO_DIR/config"
readonly INVALID_CONFIG_DIR="$CONFIG_DIR/invalid"
readonly CONFIG_DEFAULTS_EXPECTED="$CONFIG_DIR/defaults.golden"
readonly GESTURE_DIR="$SCENARIO_DIR/gestures"
readonly INVALID_GESTURE_DIR="$GESTURE_DIR/invalid"
readonly EXAMPLE_CONFIG=Resources/window-manager.example.toml
readonly SCENARIO_SUFFIX=.scn
readonly CONFIG_SUFFIX=.toml
readonly GESTURE_SUFFIX=.jsonl
readonly EXPECTED_SUFFIX=.expected
# The scenarios that the window manager plan names as proof of the model. The
# run fails when one is missing, so deleting a file cannot make it pass.
readonly REQUIRED_SCENARIOS=(three-way-split zoom-in zoom-create deep-zoom grid-walk destroy-zoomed zoom-out-at-root workspace-switch workspace-send focus-follow zoom-multi-workspace multi-display display-focus-move display-fullscreen display-main-migration native-fullscreen session-replay-same-boot session-replay-reboot session-replay-restarted-app session-replay-fullscreen app-rule-placement)
# Config error cases required by the window manager plan (P3/P5/P6) and parser hardening.
readonly REQUIRED_INVALID_CONFIGS=(unknown-command bad-display-target duplicate-key duplicate-key-alias conflict-app-search conflict-clipboard conflict-scratchpad conflict-world-clock unknown-key raw-keycode int-min-coord trailing-text control-escape custom-workspaces-no-bindings rule-unknown-workspace rule-duplicate-app rule-conflict-float-workspace rule-missing-action rule-invalid-app-id rule-unknown-key rule-missing-app-id rule-table-not-array array-table-non-rule unknown-gesture duplicate-gesture duplicate-gesture-alias gesture-with-modifier)
# Real S1 MacBook trackpad recordings (01-20) plus negative/behavioral streams (21-28).
readonly REQUIRED_GESTURES=(01-swipe-left-4 02-swipe-left-4 03-swipe-left-4 04-swipe-left-4 05-swipe-right-4 06-swipe-right-4 07-swipe-right-4 08-swipe-right-4 09-swipe-up-4 10-swipe-up-4 11-swipe-up-4 12-swipe-up-4 13-swipe-down-4 14-swipe-down-4 15-swipe-down-4 16-swipe-down-4 17-pinch-in-4 18-pinch-in-4 19-pinch-out-4 20-pinch-out-4 21-two-finger-scroll 22-two-finger-pinch 23-three-finger-drag 24-five-finger-slide 25-four-finger-pinch-in 26-four-finger-pinch-out 27-one-gesture-per-placement 28-two-placements)
# Random inputs in the property runs, and the lines clean runs print.
readonly FUZZ_STEPS=100000
readonly FUZZ_LINE="^fuzz ok: steps=${FUZZ_STEPS} seed=[0-9]+ rules=[1-9][0-9]* .*\$"
readonly CONFIG_FUZZ_STEPS=10000
readonly CONFIG_FUZZ_LINE="^config fuzz ok: steps=${CONFIG_FUZZ_STEPS} seed=[0-9]+ accepted=[1-9][0-9]* rejected=[1-9][0-9]*\$"
readonly GESTURE_FUZZ_STEPS=10000
readonly GESTURE_FUZZ_LINE="^gesture fuzz ok: steps=${GESTURE_FUZZ_STEPS} seed=[0-9]+ gestures=[1-9][0-9]* resets=[1-9][0-9]*\$"
readonly SESSION_FUZZ_STEPS=10000
readonly SESSION_FUZZ_LINE="^session fuzz ok: steps=${SESSION_FUZZ_STEPS} seed=[0-9]+ accepted=[1-9][0-9]* rejected=[1-9][0-9]* replays=[1-9][0-9]*\$"

if ! command -v timeout >/dev/null 2>&1; then
	printf '❌ wm-scenarios: timeout is not installed\n' >&2
	exit 1
fi

scratch=$(mktemp -d "${TMPDIR:-/tmp}/wm-scenarios.XXXXXX")
cleanup() {
	case "$scratch" in
	*/wm-scenarios.*) rm -rf -- "$scratch" ;;
	esac
}
trap cleanup EXIT

swift build --product "$SIMULATOR" >&2
swift build --product "$CONTROL" >&2
bin_dir=$(swift build --show-bin-path)

failures=0
# The stream must be empty; a scenario names this where it expects no output.
readonly EMPTY='-'

# stream_matches <file> <pattern | EMPTY>: every line must match the pattern.
stream_matches() {
	if [[ "$2" == "$EMPTY" ]]; then
		[[ ! -s "$1" ]]
	else
		# grep exits 1 when no line fails the pattern. Any other status,
		# such as 2 for a pattern that does not compile, must not pass.
		local status=0
		grep -Evqx -- "$2" "$1" || status=$?
		[[ -s "$1" && "$status" -eq 1 ]]
	fi
}

# run_tool <seconds> <tool> [args...]: runs one tool with a time limit and
# leaves its streams in the scratch folder and its exit status in `status`.
run_tool() {
	status=0
	: >"$scratch/diff"
	timeout "$1" "$bin_dir/$2" "${@:3}" >"$scratch/stdout" 2>"$scratch/stderr" || status=$?
}

# judge <name> <problems> <command...>: counts and prints one result. Both
# kinds of scenario end here, so a failure always shows the same evidence.
judge() {
	local name=$1 problems=$2
	shift 2
	if [[ -z "$problems" ]]; then
		printf 'ok   %s\n' "$name"
		return 0
	fi
	failures=$((failures + 1))
	{
		printf '❌ wm-scenarios: %s: unexpected%s (%s)\n' "$name" "$problems" "$*"
		printf -- '--- stdout\n'
		cat "$scratch/stdout"
		printf -- '--- stderr\n'
		cat "$scratch/stderr"
		printf -- '--- difference from the expected file\n'
		cat "$scratch/diff"
	} >&2
}

# scenario <name> <seconds> <exit> <stdout> <stderr> <tool> [args...]
# Each stream is a pattern for every line, or EMPTY. One call per scenario, so
# a new one is one line and every scenario judges the exit status and both
# streams: none can pass on a partial check. The time limit is an argument, so
# no scenario runs under a limit that an earlier line left behind.
scenario() {
	local name=$1 seconds=$2 expected=$3 out_pattern=$4 err_pattern=$5 status problems=''
	shift 5
	run_tool "$seconds" "$@"
	[[ "$status" -eq "$expected" ]] || problems+=" exit=$status (expected $expected)"
	stream_matches "$scratch/stdout" "$out_pattern" || problems+=' stdout'
	stream_matches "$scratch/stderr" "$err_pattern" || problems+=' stderr'
	judge "$name" "$problems" "$@"
}

# scenario_exact <name> <exit> <stream> <expected file> <tool> [args...]
# <stream> (stdout or stderr) must equal the file byte for byte, and the other
# stream must be empty. A pattern cannot prove a whole screen; a file can.
scenario_exact() {
	local name=$1 expected=$2 stream=$3 file=$4 other=stderr status problems=''
	shift 4
	[[ "$stream" == stdout ]] || other=stdout
	run_tool "$RUN_SECONDS" "$@"
	[[ "$status" -eq "$expected" ]] || problems+=" exit=$status (expected $expected)"
	diff -u -- "$file" "$scratch/$stream" >"$scratch/diff" 2>&1 || problems+=" $stream"
	stream_matches "$scratch/$other" "$EMPTY" || problems+=" $other"
	judge "$name" "$problems" "$@"
}

# fail <message>: a problem with the scenario files themselves.
fail() {
	failures=$((failures + 1))
	printf '❌ wm-scenarios: %s\n' "$1" >&2
}

# check_folder <folder> <suffix> <exit> <stream> [extra_sim_args...]: runs every
# file matching <suffix> in a folder through `wm-sim`, comparing <stream>
# (stdout for valid files, stderr for refused ones) with its .expected file.
check_folder() {
	local folder=$1 suffix=$2 expected=$3 stream=$4 file base found=0
	shift 4
	for file in "$folder"/*"$suffix"; do
		[[ -f "$file" ]] || continue
		found=$((found + 1))
		base=${file%"$suffix"}
		if [[ ! -f "$base$EXPECTED_SUFFIX" ]]; then
			fail "$file has no ${base##*/}$EXPECTED_SUFFIX"
		else
			scenario_exact "$file" "$expected" "$stream" "$base$EXPECTED_SUFFIX" "$SIMULATOR" "$@" "$file"
		fi
	done
	# A folder with no scenario would pass by running nothing.
	[[ "$found" -gt 0 ]] || fail "no $suffix file in $folder"
	for file in "$folder"/*"$EXPECTED_SUFFIX"; do
		[[ -f "$file" ]] || continue
		[[ -f "${file%"$EXPECTED_SUFFIX"}$suffix" ]] || fail "$file has no matching $suffix file"
	done
}

scenario "$SIMULATOR --version prints the version" "$RUN_SECONDS" "$EXIT_OK" "$VERSION_LINE" "$EMPTY" "$SIMULATOR" --version
# A tool that ignored a bad command line would let a later scenario pass
# without running it.
scenario "$SIMULATOR rejects no argument" "$RUN_SECONDS" "$EXIT_USAGE" "$EMPTY" "$USAGE_LINE" "$SIMULATOR"
scenario "$SIMULATOR rejects an unknown flag" "$RUN_SECONDS" "$EXIT_USAGE" "$EMPTY" "$USAGE_LINE" "$SIMULATOR" --no-such-flag
scenario "$SIMULATOR rejects an extra argument" "$RUN_SECONDS" "$EXIT_USAGE" "$EMPTY" "$USAGE_LINE" "$SIMULATOR" --version extra
scenario "$SIMULATOR rejects a missing scenario file" "$RUN_SECONDS" "$EXIT_NO_INPUT" "$EMPTY" "${SIMULATOR}: .*: cannot read the file" "$SIMULATOR" "$SCENARIO_DIR/no-such-file$SCENARIO_SUFFIX"
scenario "$SIMULATOR rejects a missing config file" "$RUN_SECONDS" "$EXIT_NO_INPUT" "$EMPTY" "${SIMULATOR}: .*: cannot read the file" "$SIMULATOR" --check-config "$CONFIG_DIR/no-such-file$CONFIG_SUFFIX"
scenario "$SIMULATOR rejects a missing gesture file" "$RUN_SECONDS" "$EXIT_NO_INPUT" "$EMPTY" "${SIMULATOR}: .*: cannot read the file" "$SIMULATOR" --replay-gesture "$GESTURE_DIR/no-such-file$GESTURE_SUFFIX"
scenario "$SIMULATOR rejects a property run of no steps" "$RUN_SECONDS" "$EXIT_USAGE" "$EMPTY" "$USAGE_LINE" "$SIMULATOR" --fuzz 0
scenario "$SIMULATOR rejects a seed that is not a number" "$RUN_SECONDS" "$EXIT_USAGE" "$EMPTY" "$USAGE_LINE" "$SIMULATOR" --fuzz 10 --seed x
scenario "$SIMULATOR rejects a config fuzz run of no steps" "$RUN_SECONDS" "$EXIT_USAGE" "$EMPTY" "$USAGE_LINE" "$SIMULATOR" --fuzz-config 0
scenario "$SIMULATOR rejects a gesture fuzz run of no steps" "$RUN_SECONDS" "$EXIT_USAGE" "$EMPTY" "$USAGE_LINE" "$SIMULATOR" --fuzz-gesture 0
scenario "$SIMULATOR rejects a session fuzz run of no steps" "$RUN_SECONDS" "$EXIT_USAGE" "$EMPTY" "$USAGE_LINE" "$SIMULATOR" --fuzz-session 0

for name in "${REQUIRED_SCENARIOS[@]}"; do
	[[ -f "$SCENARIO_DIR/$name$SCENARIO_SUFFIX" ]] || fail "required scenario $name is missing"
done
check_folder "$SCENARIO_DIR" "$SCENARIO_SUFFIX" "$EXIT_OK" stdout
check_folder "$INVALID_DIR" "$SCENARIO_SUFFIX" "$EXIT_DATA" stderr

# Config validation scenarios: built-in defaults, shipped example config, valid
# custom configs, required error cases, and seeded parser fuzzing.
for name in "${REQUIRED_INVALID_CONFIGS[@]}"; do
	[[ -f "$INVALID_CONFIG_DIR/$name$CONFIG_SUFFIX" ]] || fail "required invalid config $name is missing"
done
scenario_exact "$SIMULATOR --check-defaults matches defaults.golden" "$EXIT_OK" stdout "$CONFIG_DEFAULTS_EXPECTED" "$SIMULATOR" --check-defaults
scenario_exact "$EXAMPLE_CONFIG matches defaults.golden" "$EXIT_OK" stdout "$CONFIG_DEFAULTS_EXPECTED" "$SIMULATOR" --check-config "$EXAMPLE_CONFIG"
check_folder "$CONFIG_DIR" "$CONFIG_SUFFIX" "$EXIT_OK" stdout --check-config
check_folder "$INVALID_CONFIG_DIR" "$CONFIG_SUFFIX" "$EXIT_DATA" stderr --check-config
scenario "$SIMULATOR --fuzz-config $CONFIG_FUZZ_STEPS keeps every config rule" "$RUN_SECONDS" "$EXIT_OK" "$CONFIG_FUZZ_LINE" "$EMPTY" "$SIMULATOR" --fuzz-config "$CONFIG_FUZZ_STEPS"

# Trackpad gesture replay scenarios: all 20 S1 hardware captures plus negative
# 2-finger/3-finger/5-finger streams, latch checks, invalid JSONL, and fuzzing.
for name in "${REQUIRED_GESTURES[@]}"; do
	[[ -f "$GESTURE_DIR/$name$GESTURE_SUFFIX" ]] || fail "required gesture recording $name is missing"
done
check_folder "$GESTURE_DIR" "$GESTURE_SUFFIX" "$EXIT_OK" stdout --replay-gesture
check_folder "$INVALID_GESTURE_DIR" "$GESTURE_SUFFIX" "$EXIT_DATA" stderr --replay-gesture
scenario "$SIMULATOR --fuzz-gesture $GESTURE_FUZZ_STEPS keeps every gesture rule" "$RUN_SECONDS" "$EXIT_OK" "$GESTURE_FUZZ_LINE" "$EMPTY" "$SIMULATOR" --fuzz-gesture "$GESTURE_FUZZ_STEPS"
scenario "$SIMULATOR --fuzz-session $SESSION_FUZZ_STEPS keeps every session rule" "$RUN_SECONDS" "$EXIT_OK" "$SESSION_FUZZ_LINE" "$EMPTY" "$SIMULATOR" --fuzz-session "$SESSION_FUZZ_STEPS"

# Random inputs with the rules of a sound state checked after each one. The
# seed is fixed, so the run is the same on every machine and a failure can be
# replayed. A debug build takes about 11 s for this many steps.
scenario "$SIMULATOR --fuzz $FUZZ_STEPS keeps every rule" "$FUZZ_SECONDS" "$EXIT_OK" "$FUZZ_LINE" "$EMPTY" "$SIMULATOR" --fuzz "$FUZZ_STEPS"

# The control client alone: no development build listens on these paths, so
# each run must fail and say why. A client that exits 0 with nothing to talk
# to would let a live check pass without running.
export "$CONTROL_PATH_VARIABLE=$scratch/no-build.sock"
scenario "$CONTROL rejects no request" "$RUN_SECONDS" "$EXIT_USAGE" "$EMPTY" "$CONTROL_USAGE_LINES" "$CONTROL"
scenario "$CONTROL rejects a request it does not know" "$RUN_SECONDS" "$EXIT_USAGE" "$EMPTY" "$CONTROL_USAGE_LINES" "$CONTROL" no-such-request
scenario "$CONTROL says that no build is listening" "$RUN_SECONDS" "$EXIT_UNAVAILABLE" "$EMPTY" "${CONTROL}: no development build of SweetMX is listening at .*" "$CONTROL" query
export "$CONTROL_PATH_VARIABLE=$scratch/$(printf '%*s' "$LONG_PATH_LENGTH" '' | tr ' ' x)"
scenario "$CONTROL rejects a socket path that is too long" "$RUN_SECONDS" "$EXIT_USAGE" "$EMPTY" "${CONTROL}: the socket path is too long: .*" "$CONTROL" query

if [[ "$failures" -gt 0 ]]; then
	printf '❌ wm-scenarios: %s scenario check(s) failed\n' "$failures" >&2
	exit 1
fi
printf 'Window manager scenarios OK\n'
