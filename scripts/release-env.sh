#!/usr/bin/env bash
# Shared loader and validator for SweetMX release signing identifiers
# (`DEVELOPER_ID` and `TEAM_ID`). Keeps personal Apple Developer identifiers
# out of `release.mk` and tracked scripts while failing closed on invalid or
# mismatched values.
#
# Precedence:
#   1. Non-empty value already present in the environment (including Make CLI
#      overrides exported by `release.mk` or CI workflow `env:` blocks).
#   2. Optional git-ignored dotenv file at `RELEASE_ENV_FILE` (default `.env`).
#      Set `RELEASE_ENV_FILE=` (empty) to disable dotenv fallback.
#
# Security: parses only allowlisted keys line by line in-process — never runs
# `source` or `eval`, rejects symlinks and non-regular files, rejects control
# characters, whitespace padding, ad-hoc `-`, `.env.example` placeholders, and
# `DEVELOPER_ID`/`TEAM_ID` mismatches.
#
# Usage (sourced by sibling release scripts):
#   . "$script_dir/release-env.sh"
#   load_release_env TEAM_ID [DEVELOPER_ID]
#   release_env_validate TEAM_ID "$team_id" 'CASK_TEAM_ID'
#
# Usage (direct CLI, used by `make sign`):
#   [RELEASE_ENV_FILE=.env] [DEVELOPER_ID=...] [TEAM_ID=...] \
#     scripts/release-env.sh get <DEVELOPER_ID|TEAM_ID>
#
# Exit: 0 when requested key(s) are loaded and valid; 1 on missing, invalid, symlinked, or mismatched values.
set -euo pipefail

if [ "${_RELEASE_ENV_LOADED:-0}" -ne 1 ]; then
	readonly _RELEASE_ENV_LOADED=1
	readonly RELEASE_ENV_DEFAULT_FILE='.env'
	# Matches Apple's 10-character uppercase alphanumeric Team Identifier format.
	readonly RELEASE_ENV_TEAM_ID_PATTERN='^[A-Z0-9]{10}$'
	# Matches Apple's Developer ID Application certificate common name ending in (TEAM_ID).
	readonly RELEASE_ENV_DEVELOPER_ID_CN_PATTERN='^Developer ID Application: [^[:space:]].* \(([A-Z0-9]{10})\)$'
	# Matches a 40-character hexadecimal SHA-1 certificate fingerprint accepted by codesign.
	readonly RELEASE_ENV_DEVELOPER_ID_SHA1_PATTERN='^[0-9A-Fa-f]{40}$'
	# Rejects values copied verbatim or partially from .env.example before running codesign.
	readonly RELEASE_ENV_PLACEHOLDER_TEAM='YOUR_TEAM_ID'
	readonly RELEASE_ENV_PLACEHOLDER_NAME='Developer ID Application: Your Name ('
	readonly RELEASE_ENV_KEY_PATTERN='^[A-Za-z_][A-Za-z0-9_]*$'
	readonly RELEASE_ENV_USAGE='usage: [RELEASE_ENV_FILE=<path>] [DEVELOPER_ID=...] [TEAM_ID=...] release-env.sh get <DEVELOPER_ID|TEAM_ID>'
fi

# Module-scoped buffers populated in-process by `_release_env_parse_*` so
# `set -euo pipefail` stays active (no `$(...) || status=$?` suppression).
_release_env_parsed_value=''
_release_env_file_developer_id=''
_release_env_file_developer_id_set=0
_release_env_file_team_id=''
_release_env_file_team_id_set=0

_release_env_fail() {
	printf 'release-env: ERROR: %s\n' "$1" >&2
	exit 1
}

# Returns 0 when the value is a 40-character hexadecimal SHA-1 certificate hash.
release_env_is_sha1() {
	local LC_ALL=C
	[[ $1 =~ $RELEASE_ENV_DEVELOPER_ID_SHA1_PATTERN ]]
}

# Validates one resolved release identifier against its strict format rules.
# Single authority shared by `load_release_env` and `scripts/publish-homebrew-cask.sh`.
release_env_validate() {
	local LC_ALL=C
	local name="$1" value="$2" source_label="$3"
	[ -n "$value" ] || _release_env_fail "$name from $source_label is empty"
	if [[ $value =~ [[:cntrl:]] ]]; then
		_release_env_fail "$name from $source_label contains control characters"
	fi
	if [[ $value =~ ^[[:space:]] || $value =~ [[:space:]]$ ]]; then
		_release_env_fail "$name from $source_label has leading or trailing whitespace"
	fi
	if [[ $value == *"$RELEASE_ENV_PLACEHOLDER_TEAM"* ]]; then
		_release_env_fail "$name from $source_label still contains placeholder '$RELEASE_ENV_PLACEHOLDER_TEAM'; set your real Apple Developer value (see RELEASE.md)"
	fi
	case "$name" in
	TEAM_ID)
		if ! [[ $value =~ $RELEASE_ENV_TEAM_ID_PATTERN ]]; then
			_release_env_fail "TEAM_ID from $source_label is not a 10-character Apple Team ID: '$value'"
		fi
		;;
	DEVELOPER_ID)
		if [[ $value == -* ]]; then
			_release_env_fail "DEVELOPER_ID from $source_label must not start with '-' (ad-hoc '-' is not allowed for release signing)"
		fi
		if [[ $value == "$RELEASE_ENV_PLACEHOLDER_NAME"* ]]; then
			_release_env_fail "DEVELOPER_ID from $source_label still contains placeholder 'Your Name'; set your real Apple Developer value (see RELEASE.md)"
		fi
		if ! [[ $value =~ $RELEASE_ENV_DEVELOPER_ID_CN_PATTERN ]] && ! [[ $value =~ $RELEASE_ENV_DEVELOPER_ID_SHA1_PATTERN ]]; then
			_release_env_fail "DEVELOPER_ID from $source_label must be 'Developer ID Application: <Name> (<TEAM_ID>)' or a 40-hex SHA-1 fingerprint"
		fi
		;;
	*)
		_release_env_fail "unsupported release variable '$name' (expected DEVELOPER_ID or TEAM_ID)"
		;;
	esac
}

# Unwraps an optional single or double quote pair in-process without shell
# expansion so spaces and parentheses in `DEVELOPER_ID` stay intact while
# malformed quotes fail closed immediately.
_release_env_parse_value() {
	local raw="$1" source_name="$2" line_no="$3"
	raw="${raw#"${raw%%[![:blank:]]*}"}"
	raw="${raw%"${raw##*[![:blank:]]}"}"

	if [ -z "$raw" ]; then
		_release_env_parsed_value=''
		return 0
	fi

	local first="${raw:0:1}"
	if [ "$first" = '"' ] || [ "$first" = "'" ]; then
		local last="${raw: -1}"
		if [ "${#raw}" -lt 2 ] || [ "$last" != "$first" ]; then
			_release_env_fail "$source_name:$line_no: unterminated quoted value"
		fi
		local inner="${raw:1:${#raw}-2}"
		if [[ $inner == *"$first"* ]]; then
			_release_env_fail "$source_name:$line_no: unexpected quote inside quoted value"
		fi
		_release_env_parsed_value="$inner"
		return 0
	fi

	_release_env_parsed_value="$raw"
}

# Parses allowlisted release keys from a local dotenv file in a single
# in-process pass without executing it. Missing default `.env` leaves the
# file buffers unset; symlinks, unreadable files, and syntax errors fail closed.
_release_env_parse_file() {
	local env_file="$1" explicit_file="$2"
	_release_env_file_developer_id=''
	_release_env_file_developer_id_set=0
	_release_env_file_team_id=''
	_release_env_file_team_id_set=0

	if [ -L "$env_file" ]; then
		_release_env_fail "refusing symlink release env file: $env_file"
	fi
	if [ ! -e "$env_file" ]; then
		if [ "$explicit_file" -eq 1 ]; then
			_release_env_fail "release env file not found: $env_file"
		fi
		return 0
	fi
	if [ ! -f "$env_file" ] || [ ! -r "$env_file" ]; then
		_release_env_fail "release env file is not a readable regular file: $env_file"
	fi

	local LC_ALL=C
	local line_no=0 line key raw source_name="$env_file"
	while IFS= read -r line || [ -n "$line" ]; do
		line_no=$((line_no + 1))
		line="${line%$'\r'}"
		line="${line#"${line%%[![:blank:]]*}"}"
		if [ -z "$line" ] || [ "${line:0:1}" = '#' ]; then
			continue
		fi
		if [[ $line =~ ^export[[:blank:]]+(.+)$ ]]; then
			line="${BASH_REMATCH[1]}"
			line="${line#"${line%%[![:blank:]]*}"}"
		fi
		if [[ $line != *=* ]]; then
			_release_env_fail "$source_name:$line_no: expected KEY=VALUE"
		fi
		key="${line%%=*}"
		key="${key%"${key##*[![:blank:]]}"}"
		raw="${line#*=}"
		if ! [[ $key =~ $RELEASE_ENV_KEY_PATTERN ]]; then
			_release_env_fail "$source_name:$line_no: invalid variable name '$key'"
		fi
		case "$key" in
		DEVELOPER_ID)
			_release_env_parse_value "$raw" "$source_name" "$line_no"
			_release_env_file_developer_id="$_release_env_parsed_value"
			_release_env_file_developer_id_set=1
			;;
		TEAM_ID)
			_release_env_parse_value "$raw" "$source_name" "$line_no"
			_release_env_file_team_id="$_release_env_parsed_value"
			_release_env_file_team_id_set=1
			;;
		esac
	done <"$env_file"
}

# Resolves and validates one or more requested release keys (`DEVELOPER_ID`,
# `TEAM_ID`) into the caller's variables, reading `RELEASE_ENV_FILE` at most
# once. When both keys are requested and `DEVELOPER_ID` uses CN format, also
# enforces that its embedded `(TEAM_ID)` matches `TEAM_ID`.
load_release_env() {
	[ "$#" -ge 1 ] || _release_env_fail 'load_release_env requires at least one key (DEVELOPER_ID or TEAM_ID)'
	local key need_file=0 want_developer_id=0 want_team_id=0
	for key in "$@"; do
		case "$key" in
		DEVELOPER_ID)
			want_developer_id=1
			[ -n "${DEVELOPER_ID:-}" ] || need_file=1
			;;
		TEAM_ID)
			want_team_id=1
			[ -n "${TEAM_ID:-}" ] || need_file=1
			;;
		*)
			_release_env_fail "unsupported release variable '$key' (expected DEVELOPER_ID or TEAM_ID)"
			;;
		esac
	done

	local env_file="$RELEASE_ENV_DEFAULT_FILE" explicit_file=0
	if [ "${RELEASE_ENV_FILE+x}" = 'x' ]; then
		env_file="$RELEASE_ENV_FILE"
		if [ -n "$env_file" ] && [ "$env_file" != "$RELEASE_ENV_DEFAULT_FILE" ]; then
			explicit_file=1
		fi
	fi

	if [ "$need_file" -eq 1 ] && [ -n "$env_file" ]; then
		_release_env_parse_file "$env_file" "$explicit_file"
	else
		_release_env_file_developer_id=''
		_release_env_file_developer_id_set=0
		_release_env_file_team_id=''
		_release_env_file_team_id_set=0
	fi

	for key in "$@"; do
		if [ -n "${!key:-}" ]; then
			release_env_validate "$key" "${!key}" 'environment'
			continue
		fi
		if [ "$key" = 'DEVELOPER_ID' ] && [ "$_release_env_file_developer_id_set" -eq 1 ]; then
			release_env_validate DEVELOPER_ID "$_release_env_file_developer_id" "$env_file"
			DEVELOPER_ID="$_release_env_file_developer_id"
			continue
		fi
		if [ "$key" = 'TEAM_ID' ] && [ "$_release_env_file_team_id_set" -eq 1 ]; then
			release_env_validate TEAM_ID "$_release_env_file_team_id" "$env_file"
			TEAM_ID="$_release_env_file_team_id"
			continue
		fi
		if [ -n "$env_file" ]; then
			_release_env_fail "$key is not set. Export $key or define it in $env_file (see .env.example and RELEASE.md)"
		else
			_release_env_fail "$key is not set in the environment (dotenv fallback disabled because RELEASE_ENV_FILE is empty)"
		fi
	done

	if [ "$want_developer_id" -eq 1 ] && [ "$want_team_id" -eq 1 ]; then
		local LC_ALL=C
		if [[ $DEVELOPER_ID =~ $RELEASE_ENV_DEVELOPER_ID_CN_PATTERN ]]; then
			local embedded_team="${BASH_REMATCH[1]}"
			if [ "$embedded_team" != "$TEAM_ID" ]; then
				_release_env_fail "DEVELOPER_ID team '$embedded_team' does not match TEAM_ID '$TEAM_ID'"
			fi
		fi
	fi
}

_release_env_main() {
	if [ "$#" -ne 2 ] || [ "$1" != 'get' ]; then
		_release_env_fail "$RELEASE_ENV_USAGE"
	fi
	local target="$2"
	load_release_env "$target"
	printf '%s\n' "${!target}"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	_release_env_main "$@"
fi
