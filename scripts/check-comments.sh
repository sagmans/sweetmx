#!/usr/bin/env bash
# Fast, deterministic comment-freshness wrapper invoking scripts/check_comments.py
# under isolated offline uv-managed Python >=3.11 so host configs never alter checks.
#
# Usage:
#   scripts/check-comments.sh [--] [paths...]   # check tracked files or explicit paths
#   scripts/check-comments.sh --filter          # filter NUL-delimited repo-relative paths on stdin
#
# Environment: requires offline uv-managed Python >=3.11; ignores repo mise.toml so
# standalone runs work in untrusted clones under MISE_PARANOID=1 without MISE_NO_CONFIG=1.
# Exit: 0 when all checks pass (or --filter completes); 1 on violations/errors; 2 on usage error.
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repo_root=$(cd -- "$script_dir/.." && pwd -P)
checker="$script_dir/check_comments.py"

if [ -L "$checker" ] || [ ! -f "$checker" ] || [ ! -s "$checker" ]; then
	echo "check-comments: missing, empty, or symlinked $checker" >&2
	exit 1
fi
if ! command -v uv >/dev/null 2>&1; then
	echo "check-comments: uv is required for the offline managed Python >=3.11 runtime" >&2
	exit 1
fi

export MISE_IGNORED_CONFIG_PATHS="${MISE_IGNORED_CONFIG_PATHS:+$MISE_IGNORED_CONFIG_PATHS:}$repo_root"
exec uv --no-config run --offline --no-project --managed-python --python '>=3.11' \
	python -I -B "$checker" "$@"
