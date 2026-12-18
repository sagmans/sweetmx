#!/usr/bin/env bash
# Enforce the managed uv Python shebang on tracked Python entry points so
# coverage helpers never fall back to Apple's system Python in minimal shells.
#
# Environment: runs inside a git checkout using `git ls-files '*.py'`.
# Exit: 0 when all tracked Python entry points comply; 1 on any non-compliant shebang.
set -euo pipefail

MANAGED_SHEBANG='#!/usr/bin/env -S uv run --no-project --python-preference only-managed python'
REPOSITORY_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPOSITORY_ROOT"
python_files="$(git ls-files '*.py')"
while IFS= read -r file; do
	[[ -n "$file" ]] || continue
	IFS= read -r first_line <"$file"
	# Modules without a shebang are imported rather than executed directly.
	if [[ "$first_line" == '#!'* && "$first_line" != "$MANAGED_SHEBANG" ]]; then
		printf 'Python entry point must use the managed runtime: %s\n' "$file" >&2
		exit 1
	fi
done <<<"$python_files"
printf 'Python entry-point policy passed\n'
