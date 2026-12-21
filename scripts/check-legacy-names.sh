#!/usr/bin/env bash
# Reject legacy pre-rename identifiers in tracked paths, snapshot trees, and text blobs so
# deprecated product names and bundle IDs cannot re-enter the repository.
# Usage:
#   scripts/check-legacy-names.sh                  # scan tracked regular files in worktree
#   scripts/check-legacy-names.sh --snapshot <dir> # scan a staged snapshot directory
# Note: uses `git grep -I` to skip binary blobs (which also skips NUL/UTF-16 files).
# Exit: 0 when clean; 1 on match or unsafe file state; 2 on usage error.
set -euo pipefail

# Build pattern via concatenated single-quoted chunks so this checker never matches itself.
readonly LEGACY_PATTERN='(apple''box|bite''key)'
readonly SCRATCH_PREFIX='sweetmx-legacy-ls'
readonly SIGNAL_STATUS_HUP=129
readonly SIGNAL_STATUS_INT=130
readonly SIGNAL_STATUS_TERM=143

mode="worktree"
snapshot_arg=""
case "${1:-}" in
"") ;;
--snapshot)
	if [ "$#" -ne 2 ] || [ -z "${2:-}" ]; then
		echo "check-legacy-names: --snapshot requires a non-empty directory" >&2
		exit 2
	fi
	mode="snapshot"
	snapshot_arg="$2"
	shift 2
	;;
*)
	echo "check-legacy-names: unknown option: $1" >&2
	exit 2
	;;
esac

if [ "$#" -ne 0 ]; then
	echo "check-legacy-names: unexpected arguments: $*" >&2
	exit 2
fi

ls_file=""
# Remove only this invocation's temp list while preserving exit status.
# shellcheck disable=SC2329  # invoked via EXIT trap
cleanup_ls() {
	local rc=$?
	case "$ls_file" in
	*/"${SCRATCH_PREFIX}".*) rm -f -- "$ls_file" ;;
	esac
	return "$rc"
}

arm_list_cleanup() {
	ls_file=$(mktemp "${TMPDIR:-/tmp}/${SCRATCH_PREFIX}.XXXXXX")
	trap cleanup_ls EXIT
	trap 'exit "$SIGNAL_STATUS_HUP"' HUP
	trap 'exit "$SIGNAL_STATUS_INT"' INT
	trap 'exit "$SIGNAL_STATUS_TERM"' TERM
}

disarm_list_cleanup() {
	cleanup_ls
	ls_file=""
	trap - EXIT HUP INT TERM
}

check_legacy_path() {
	local path="$1"
	shopt -s nocasematch
	if [[ $path =~ $LEGACY_PATTERN ]]; then
		shopt -u nocasematch
		echo "❌ check-legacy-names: forbidden pre-rename path: $path" >&2
		exit 1
	fi
	shopt -u nocasematch
}

run_git_grep() {
	local target_dir="$1"
	shift
	local rc=0 out
	out=$(git -C "$target_dir" grep "$@" --no-color -I -i -n -E -e "$LEGACY_PATTERN") || rc=$?
	case "$rc" in
	0)
		echo "❌ check-legacy-names: forbidden pre-rename identifier(s) found:" >&2
		printf '%s\n' "$out" >&2
		return 1
		;;
	1)
		return 0
		;;
	*)
		echo "❌ check-legacy-names: git grep failed (exit $rc)" >&2
		return 1
		;;
	esac
}

if [ "$mode" = "snapshot" ]; then
	if [ -L "$snapshot_arg" ] || [ ! -d "$snapshot_arg" ]; then
		echo "❌ check-legacy-names: invalid snapshot directory: $snapshot_arg" >&2
		exit 1
	fi
	snapshot_root=$(cd -- "$snapshot_arg" && pwd -P)

	# Write find output to a temp list so `set -e` and traps catch traversal failures cleanly.
	arm_list_cleanup
	find "$snapshot_root" -mindepth 1 -print0 >"$ls_file"

	file_count=0
	while IFS= read -r -d '' entry; do
		rel_path=${entry#"$snapshot_root"/}
		if [ -L "$entry" ]; then
			echo "❌ check-legacy-names: refusing symlink path: $rel_path" >&2
			exit 1
		fi
		if [ -d "$entry" ]; then
			check_legacy_path "$rel_path"
			continue
		fi
		if [ ! -f "$entry" ]; then
			echo "❌ check-legacy-names: refusing non-regular path: $rel_path" >&2
			exit 1
		fi
		file_count=$((file_count + 1))
		check_legacy_path "$rel_path"
	done <"$ls_file"
	disarm_list_cleanup

	if [ "$file_count" -eq 0 ]; then
		echo "❌ check-legacy-names: empty snapshot directory" >&2
		exit 1
	fi

	run_git_grep "$snapshot_root" --no-index --no-exclude-standard
	echo "Legacy names check OK"
	exit 0
fi

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repo_root=$(cd -- "$script_dir/.." && pwd -P)

# Write index entries to a temp file so piping never masks git ls-files errors.
arm_list_cleanup
git -C "$repo_root" ls-files --stage -z >"$ls_file"
if [ ! -s "$ls_file" ]; then
	echo "❌ check-legacy-names: empty tracked index" >&2
	exit 1
fi

seen_dirs=$'\n'
while IFS= read -r -d '' entry; do
	git_mode=${entry%% *}
	path=${entry#*$'\t'}
	case "$git_mode" in
	100644 | 100755) ;;
	*)
		echo "❌ check-legacy-names: refusing non-regular tracked entry ($git_mode): $path" >&2
		exit 1
		;;
	esac
	if [ -L "$repo_root/$path" ]; then
		echo "❌ check-legacy-names: refusing symlink path: $path" >&2
		exit 1
	fi
	parent="${path%/*}"
	if [ "$parent" != "$path" ]; then
		while [ -n "$parent" ]; do
			case "$seen_dirs" in
			*$'\n'"$parent"$'\n'*) break ;;
			esac
			if [ -L "$repo_root/$parent" ]; then
				echo "❌ check-legacy-names: refusing symlink directory: $parent" >&2
				exit 1
			fi
			seen_dirs="${seen_dirs}${parent}"$'\n'
			case "$parent" in
			*/*) parent="${parent%/*}" ;;
			*) parent="" ;;
			esac
		done
	fi
	check_legacy_path "$path"
done <"$ls_file"
disarm_list_cleanup

run_git_grep "$repo_root"
echo "Legacy names check OK"
