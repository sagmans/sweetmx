#!/usr/bin/env bash
# Fast, deterministic comment-freshness checker for SweetMX.
# Enforces five high-signal invariants across tracked Swift sources/scripts and
# repository shell scripts so comments stay accurate as development continues:
#   (a) Swift files under Sources/, Tests/SweetMXTests/ (excluding __Snapshots__/),
#       Tests/SweetMXBenchmarks/, and scripts/ start with a concise purpose header
#       before imports or declarations.
#   (b) Every `///` doc block is non-empty and attaches to a declaration (no blank
#       lines, non-directive `//` comments, closing braces, `#endif`, or EOF).
#   (c) Every `- Parameter <name>:` or `- Parameters:` entry in a `///` doc block
#       matches an actual label or parameter name on the following declaration.
#   (d) No empty `///` placeholders or banned attribution tokens in comments.
#   (e) Shell scripts under scripts/ (except scripts/setup-hooks) start with a
#       concise `#` purpose header after the shebang (and optional `set -` lines).
#
# Usage:
#   scripts/check-comments.sh [--] [paths...]   # check tracked files or explicit paths
#   scripts/check-comments.sh --filter          # filter NUL-delimited repo-relative paths on stdin
#
# Environment: requires offline uv-managed Python >=3.11 (same runtime contract as
# scripts/mise-tool.sh); refuses symlinks and paths outside the repository root.
# Exit: 0 when all checks pass (or --filter completes); 1 on violations/errors; 2 on usage error.
set -euo pipefail

readonly INTERPRETER_PREFIX='^[[:blank:]]*([^[:blank:]]*/)?(env[[:blank:]]+(-S[[:blank:]]+)?)?([^[:blank:]]*/)?'
readonly SHELL_INTERPRETER="${INTERPRETER_PREFIX}(sh|bash|dash|ksh|mksh)([[:space:]]|$)"

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repo_root=$(cd -- "$script_dir/.." && pwd -P)

# Single authority for which tracked or staged paths fall under comment checks.
classify_rel_path() {
	local path="$1"
	local lower file="$repo_root/$path" marker interpreter
	lower=$(printf '%s' "$path" | LC_ALL=C tr '[:upper:]' '[:lower:]')
	case "/$path/" in */../* | //*) return 1 ;; esac
	case "$lower" in
	scripts/setup-hooks | tests/sweetmxtests/__snapshots__/*)
		return 1
		;;
	sources/*.swift | tests/sweetmxtests/*.swift | tests/sweetmxbenchmarks/*.swift | scripts/*.swift)
		printf 'swift\n'
		return 0
		;;
	scripts/*.sh)
		printf 'shell\n'
		return 0
		;;
	scripts/*)
		# Also cover executable extensionless shell utilities such as setup-local-signing.
		[ -f "$file" ] && [ ! -L "$file" ] && [ -x "$file" ] || return 1
		{
			IFS= LC_ALL=C read -r -n 2 marker || return 1
			[ "$marker" = '#!' ] || return 1
			IFS= LC_ALL=C read -r -n 253 interpreter || :
		} <"$file"
		if [[ $interpreter =~ $SHELL_INTERPRETER ]]; then
			printf 'shell\n'
			return 0
		fi
		return 1
		;;
	*)
		return 1
		;;
	esac
}

if [ "${1:-}" = "--filter" ]; then
	if [ "$#" -ne 1 ]; then
		echo "check-comments: --filter accepts no extra arguments" >&2
		exit 2
	fi
	while IFS= read -r -d '' path; do
		if classify_rel_path "$path" >/dev/null; then
			printf '%s\0' "$path"
		fi
	done
	exit 0
fi

case "${1:-}" in
--)
	shift
	;;
-*)
	echo "check-comments: unknown option: $1" >&2
	exit 2
	;;
esac

normalize_explicit_path() {
	local raw="$1" dir base abs
	if [ -L "$raw" ]; then
		echo "check-comments: refusing symlink target: $raw" >&2
		exit 1
	fi
	if [ ! -f "$raw" ]; then
		echo "check-comments: target file not found: $raw" >&2
		exit 1
	fi
	dir=$(dirname -- "$raw")
	base=$(basename -- "$raw")
	abs="$(cd -- "$dir" && pwd -P)/$base"
	case "$abs" in
	"$repo_root"/*)
		printf '%s\n' "${abs#"$repo_root/"}"
		;;
	*)
		echo "check-comments: path outside repository root ($repo_root): $raw" >&2
		exit 1
		;;
	esac
}

swift_files=()
shell_files=()

if [ "$#" -eq 0 ]; then
	cd "$repo_root"
	ls_file=$(mktemp "${TMPDIR:-/tmp}/sweetmx-comments-ls.XXXXXX")
	# shellcheck disable=SC2329  # invoked via EXIT trap
	cleanup_ls() {
		case "$ls_file" in
		*/sweetmx-comments-ls.*) rm -f -- "$ls_file" ;;
		esac
	}
	trap cleanup_ls EXIT
	trap 'exit 129' HUP
	trap 'exit 130' INT
	trap 'exit 143' TERM
	git -C "$repo_root" ls-files --stage -z >"$ls_file"
	while IFS= read -r -d '' entry; do
		mode=${entry%% *}
		path=${entry#*	}
		# Restrict to regular git file modes so symlinks and submodules are skipped.
		case "$mode" in
		100644 | 100755) ;;
		*) continue ;;
		esac
		[ -f "$path" ] && [ ! -L "$path" ] || continue
		if kind=$(classify_rel_path "$path"); then
			case "$kind" in
			swift) swift_files+=("$path") ;;
			shell) shell_files+=("$path") ;;
			esac
		fi
	done <"$ls_file"
	cleanup_ls
	trap - EXIT HUP INT TERM
	if [ "${#swift_files[@]}" -eq 0 ] && [ "${#shell_files[@]}" -eq 0 ]; then
		echo "check-comments: no tracked Swift or script files matched" >&2
		exit 1
	fi
else
	for arg in "$@"; do
		rel=$(normalize_explicit_path "$arg")
		if ! kind=$(classify_rel_path "$rel"); then
			echo "check-comments: unsupported or excluded target path: $arg" >&2
			exit 1
		fi
		case "$kind" in
		swift) swift_files+=("$rel") ;;
		shell) shell_files+=("$rel") ;;
		esac
	done
	cd "$repo_root"
fi

if ! command -v uv >/dev/null 2>&1; then
	echo "check-comments: uv is required for the offline managed Python >=3.11 runtime" >&2
	exit 1
fi

manifest=$(mktemp "${TMPDIR:-/tmp}/sweetmx-comments-files.XXXXXX")
# shellcheck disable=SC2329  # invoked via EXIT trap
cleanup_manifest() {
	case "$manifest" in
	*/sweetmx-comments-files.*) rm -f -- "$manifest" ;;
	esac
}
trap cleanup_manifest EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "${#swift_files[@]}" -gt 0 ]; then
	for path in "${swift_files[@]}"; do
		printf 'swift\0%s\0' "$path" >>"$manifest"
	done
fi
if [ "${#shell_files[@]}" -gt 0 ]; then
	for path in "${shell_files[@]}"; do
		printf 'shell\0%s\0' "$path" >>"$manifest"
	done
fi

# Run isolated managed Python offline so host packages or user configs cannot alter results.
uv --no-config run --offline --no-project --managed-python --python '>=3.11' \
	python -I - "$manifest" <<'PY'
import re
import sys

# Construct banned patterns indirectly so this checker never matches its own source.
BANNED_ATTRIBUTION = [
    ("attribution trailer", re.compile(r"\b" + "co-" + "authored-by" + r"\s*:", re.IGNORECASE)),
    ("generation banner", re.compile(r"\b" + "gener" + "ated" + r"\s+(?:by|with)\b", re.IGNORECASE)),
    ("disallowed icon", re.compile("\U0001f916")),
]

MIN_SWIFT_HEADER_CHARS = 8
MIN_SHELL_HEADER_CHARS = 10

DIRECTIVE_RE = re.compile(r"^(?:swiftlint:|swift-format-|MARK:|TODO:|FIXME:)", re.IGNORECASE)
SHELL_DIRECTIVE_RE = re.compile(r"^shellcheck\b", re.IGNORECASE)
SHELL_SET_RE = re.compile(r"^set\s+-[A-Za-z+o]")
PARAM_SINGLE_RE = re.compile(r"^\s*-\s+[Pp]arameter\s+`?([A-Za-z_][A-Za-z0-9_]*)`?\s*:")
PARAM_MULTI_RE = re.compile(r"^\s*-\s+[Pp]arameters\s*:\s*$")
PARAM_BULLET_RE = re.compile(r"^(\s*)-\s+`?([A-Za-z_][A-Za-z0-9_]*)`?\s*:")
NON_PARAM_CALLOUT_RE = re.compile(
    r"^\s*-\s+(?:Returns|Throws|Note|Notes|Complexity|Precondition|Postcondition|Warning|Important|SeeAlso|Invariant|Remark|Experiment|Attention|Bug|Copyright|Example|Requires|Since|Version|Tag|Author|Authors|Date|Callout)\s*:",
    re.IGNORECASE,
)
DECL_WITH_PARAMS_RE = re.compile(r"\b(?:func|init|subscript|macro|case)\b")
SWIFT_DECL_STOP_RE = re.compile(r"^(?:\}|\]|\)|#endif\b|#else\b|#elseif\b|import\b)")
PARAM_MODIFIERS = {"inout", "borrowing", "consuming", "isolated", "sending", "var", "let"}
IDENT_RE = re.compile(r"`?([A-Za-z_][A-Za-z0-9_]*)`?")
LETTER_RE = re.compile(r"[A-Za-z]")


def check_banned(path: str, line_no: int, text: str, errors: list[str]) -> None:
    for label, pattern in BANNED_ATTRIBUTION:
        if pattern.search(text):
            errors.append(f"{path}:{line_no}: banned {label} in comment")


def lex_swift_lines(source: str) -> list[dict]:
    """Tokenizes Swift into per-line comment/code records without confusing strings for comments."""
    lines: list[dict] = []
    n = len(source)
    i = 0
    line_no = 1
    block_depth = 0
    # Stack entries: ("string", hash_count, is_multiline, interp_paren_depth_or_None)
    # Using a stack keeps nested string interpolations accurately tracked.
    string_stack: list[tuple[int, bool]] = []
    paren_stack: list[int] = []  # Tracks paren nesting inside active interpolation.

    cur_code: list[str] = []
    cur_comments: list[tuple[str, str]] = []  # (kind: "doc"|"line"|"block", text)
    first_token: str | None = None

    def flush_line() -> None:
        nonlocal cur_code, cur_comments, first_token, line_no
        lines.append({
            "no": line_no,
            "code": "".join(cur_code),
            "comments": cur_comments,
            "first": first_token,
        })
        cur_code = []
        cur_comments = []
        first_token = None
        line_no += 1

    while i < n:
        ch = source[i]

        # Handle active block comments (Swift supports nesting).
        if block_depth > 0:
            if source.startswith("/*", i):
                block_depth += 1
                i += 2
                continue
            if source.startswith("*/", i):
                block_depth -= 1
                i += 2
                continue
            start = i
            while i < n and source[i] != "\n" and not source.startswith("/*", i) and not source.startswith("*/", i):
                i += 1
            cur_comments.append(("block", source[start:i]))
            if i < n and source[i] == "\n":
                flush_line()
                i += 1
            continue

        # Handle active string literal (when not currently inside an interpolation expression).
        if string_stack and (len(paren_stack) < len(string_stack)):
            hashes, is_multi = string_stack[-1]
            esc = "\\" + ("#" * hashes)
            close_delim = ('"""' if is_multi else '"') + ("#" * hashes)
            if ch == "\n":
                cur_code.append("\n")
                flush_line()
                i += 1
                continue
            if source.startswith(esc + "(", i):
                cur_code.append(esc + "(")
                paren_stack.append(1)
                i += len(esc) + 1
                continue
            if source.startswith(esc, i) and i + len(esc) < n:
                cur_code.append(source[i : i + len(esc) + 1])
                i += len(esc) + 1
                continue
            if source.startswith(close_delim, i):
                cur_code.append(close_delim)
                string_stack.pop()
                i += len(close_delim)
                continue
            cur_code.append(ch)
            i += 1
            continue

        # Normal Swift code mode (or inside a string interpolation expression).
        if ch == "\n":
            flush_line()
            i += 1
            continue
        if ch in (" ", "\t", "\r"):
            cur_code.append(ch)
            i += 1
            continue

        # Line comment.
        if source.startswith("//", i):
            end = source.find("\n", i)
            if end == -1:
                end = n
            raw = source[i:end]
            is_doc = raw.startswith("///") and not raw.startswith("////")
            body = raw[3:] if is_doc else raw[2:]
            kind = "doc" if is_doc else "line"
            cur_comments.append((kind, body))
            if first_token is None:
                first_token = kind
            i = end
            continue

        # Block comment start.
        if source.startswith("/*", i):
            if first_token is None:
                first_token = "block"
            block_depth = 1
            i += 2
            continue

        # Track interpolation parens.
        if paren_stack:
            if ch == "(":
                paren_stack[-1] += 1
                cur_code.append(ch)
                i += 1
                continue
            if ch == ")":
                paren_stack[-1] -= 1
                cur_code.append(ch)
                if paren_stack[-1] == 0:
                    paren_stack.pop()
                i += 1
                continue

        # Extended raw string start (#"..."# or #"""..."""#).
        if ch == "#":
            j = i
            while j < n and source[j] == "#":
                j += 1
            hashes = j - i
            if source.startswith('"""', j):
                if first_token is None:
                    first_token = "code"
                cur_code.append(source[i : j + 3])
                string_stack.append((hashes, True))
                i = j + 3
                continue
            if j < n and source[j] == '"':
                if first_token is None:
                    first_token = "code"
                cur_code.append(source[i : j + 1])
                string_stack.append((hashes, False))
                i = j + 1
                continue

        # Standard single- or multiline string start.
        if source.startswith('"""', i):
            if first_token is None:
                first_token = "code"
            cur_code.append('"""')
            string_stack.append((0, True))
            i += 3
            continue
        if ch == '"':
            if first_token is None:
                first_token = "code"
            cur_code.append('"')
            string_stack.append((0, False))
            i += 1
            continue

        if first_token is None:
            first_token = "code"
        cur_code.append(ch)
        i += 1

    if cur_code or cur_comments or first_token is not None:
        lines.append({
            "no": line_no,
            "code": "".join(cur_code),
            "comments": cur_comments,
            "first": first_token,
        })
    return lines


def strip_attribute_lines(lines: list[dict], idx: int) -> int:
    """Advances past standalone `@attribute` lines, `#if`, and lint directives without swallowing inline declarations."""
    n = len(lines)
    while idx < n:
        stripped = lines[idx]["code"].strip()
        first = lines[idx]["first"]
        if first == "line" and not stripped:
            comment_text = "".join(t for k, t in lines[idx]["comments"] if k == "line").strip()
            if DIRECTIVE_RE.match(comment_text) and not comment_text.upper().startswith(("MARK:", "TODO:", "FIXME:")):
                idx += 1
                continue
            break
        if stripped.startswith("#if ") or stripped == "#if":
            idx += 1
            continue
        if stripped.startswith("@"):
            # Consume one or more leading attributes on this line; stop if a declaration follows on the same line.
            pos = 0
            cur_idx = idx
            line_text = stripped
            while True:
                if pos >= len(line_text):
                    idx = cur_idx + 1
                    break
                if line_text[pos].isspace():
                    pos += 1
                    continue
                if line_text[pos] != "@":
                    return cur_idx
                pos += 1
                while pos < len(line_text) and (line_text[pos].isalnum() or line_text[pos] in "._"):
                    pos += 1
                if pos < len(line_text) and line_text[pos] == "(":
                    depth = 0
                    while cur_idx < n:
                        while pos < len(line_text):
                            if line_text[pos] == "(":
                                depth += 1
                            elif line_text[pos] == ")":
                                depth -= 1
                                if depth == 0:
                                    pos += 1
                                    break
                            pos += 1
                        if depth == 0:
                            break
                        cur_idx += 1
                        if cur_idx >= n:
                            return n
                        line_text = lines[cur_idx]["code"].strip()
                        pos = 0
            continue
        break
    return idx


def parse_doc_parameters(doc_lines: list[tuple[int, str]]) -> list[tuple[int, str]]:
    """Extracts documented parameter names from `- Parameter x:` and `- Parameters:` DocC blocks."""
    params: list[tuple[int, str]] = []
    in_multi = False
    multi_indent = 0
    for line_no, raw in doc_lines:
        stripped = raw.strip()
        if not stripped:
            in_multi = False
            continue
        single = PARAM_SINGLE_RE.match(raw)
        if single:
            in_multi = False
            params.append((line_no, single.group(1)))
            continue
        if PARAM_MULTI_RE.match(raw):
            in_multi = True
            multi_indent = len(raw) - len(raw.lstrip(" \t"))
            continue
        if in_multi:
            if NON_PARAM_CALLOUT_RE.match(raw):
                in_multi = False
                continue
            bullet = PARAM_BULLET_RE.match(raw)
            if bullet and len(bullet.group(1)) > multi_indent:
                params.append((line_no, bullet.group(2)))
                continue
            if bullet and len(bullet.group(1)) <= multi_indent:
                in_multi = False
    return params


def extract_declaration_params(lines: list[dict], start_idx: int) -> tuple[bool, set[str] | None]:
    """Returns (is_callable, accepted_names) for the declaration starting at start_idx."""
    chunks: list[str] = []
    limit = min(len(lines), start_idx + 40)
    for idx in range(start_idx, limit):
        code = lines[idx]["code"]
        chunks.append(code)
        # Wait until we have seen the opening paren or a declaration terminator.
        joined = "\n".join(chunks)
        if "{" in code or (";" in code and "(" not in joined):
            break
    sig = "\n".join(chunks)
    if not DECL_WITH_PARAMS_RE.search(sig):
        return False, None

    # Locate the matching keyword first so attributes/modifiers before it are ignored.
    kw = DECL_WITH_PARAMS_RE.search(sig)
    assert kw is not None
    pos = kw.end()
    is_case = kw.group(0) == "case"

    # Skip name, optional generic list `<...>`, and whitespace to reach parameter list `(`.
    angle = 0
    while pos < len(sig):
        ch = sig[pos]
        if angle > 0:
            if ch == "<":
                angle += 1
            elif ch == ">":
                angle -= 1
            pos += 1
            continue
        if ch == "<" and not is_case:
            # Guard operator functions such as `func <(...)` from being misread as generics.
            rest_after = sig[pos + 1 :].lstrip()
            if rest_after.startswith("(") or rest_after.startswith("="):
                pos += 1
                continue
            angle = 1
            pos += 1
            continue
        if ch == "(":
            break
        if ch in ("{", ";", "=") or (is_case and ch == ","):
            return True, set()
        pos += 1

    if pos >= len(sig) or sig[pos] != "(":
        return True, set()

    # Extract balanced parameter list content.
    depth = 0
    end_pos = pos
    while end_pos < len(sig):
        ch = sig[end_pos]
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                break
        end_pos += 1
    if depth != 0:
        return True, None
    inner = sig[pos + 1 : end_pos]
    if not inner.strip():
        return True, set()

    # Split top-level commas while respecting nested tuples, generics, arrays, and closures.
    parts: list[str] = []
    cur: list[str] = []
    p_depth = b_depth = c_depth = a_depth = 0
    for ch in inner:
        if ch == "(":
            p_depth += 1
        elif ch == ")":
            p_depth -= 1
        elif ch == "[":
            b_depth += 1
        elif ch == "]":
            b_depth -= 1
        elif ch == "{":
            c_depth += 1
        elif ch == "}":
            c_depth -= 1
        elif ch == "<":
            a_depth += 1
        elif ch == ">" and a_depth > 0:
            a_depth -= 1
        elif ch == "," and p_depth == 0 and b_depth == 0 and c_depth == 0 and a_depth == 0:
            parts.append("".join(cur))
            cur = []
            continue
        cur.append(ch)
    parts.append("".join(cur))

    accepted: set[str] = set()
    for part in parts:
        clause = part.strip()
        if not clause:
            continue
        # Remove leading attributes (e.g. @escaping, @Sendable, @available(...)).
        while clause.startswith("@"):
            idx = 1
            while idx < len(clause) and (clause[idx].isalnum() or clause[idx] in "._"):
                idx += 1
            if idx < len(clause) and clause[idx] == "(":
                ad = 0
                while idx < len(clause):
                    if clause[idx] == "(":
                        ad += 1
                    elif clause[idx] == ")":
                        ad -= 1
                        if ad == 0:
                            idx += 1
                            break
                    idx += 1
            clause = clause[idx:].lstrip()
        # Split off type annotation at the first top-level colon.
        colon_idx = -1
        pd = bd = ad = 0
        for idx, ch in enumerate(clause):
            if ch == "(":
                pd += 1
            elif ch == ")":
                pd -= 1
            elif ch == "[":
                bd += 1
            elif ch == "]":
                bd -= 1
            elif ch == "<":
                ad += 1
            elif ch == ">" and ad > 0:
                ad -= 1
            elif ch == ":" and pd == 0 and bd == 0 and ad == 0:
                colon_idx = idx
                break
        if colon_idx == -1:
            continue
        head = clause[:colon_idx].strip()
        tokens = [m.group(1) for m in IDENT_RE.finditer(head) if m.group(1) not in PARAM_MODIFIERS]
        for tok in tokens:
            if tok != "_":
                accepted.add(tok)
    return True, accepted


def check_swift(path: str, errors: list[str]) -> None:
    try:
        with open(path, encoding="utf-8") as fh:
            source = fh.read()
    except (OSError, UnicodeDecodeError) as exc:
        errors.append(f"{path}:1: unreadable Swift file ({exc})")
        return

    lines = lex_swift_lines(source)
    if not lines:
        errors.append(f"{path}:1: empty Swift file (missing purpose header comment)")
        return

    # Check (d): attribution scan on every Swift comment fragment.
    for rec in lines:
        for _kind, text in rec["comments"]:
            check_banned(path, rec["no"], text, errors)

    # Check (a): file-level purpose comment header after optional shebang, before imports/code.
    start_idx = 0
    if lines[0]["code"].startswith("#!"):
        start_idx = 1
    header_parts: list[str] = []
    idx = start_idx
    while idx < len(lines):
        rec = lines[idx]
        first = rec["first"]
        stripped_code = rec["code"].strip()
        if first is None and not stripped_code:
            idx += 1
            continue
        if first in ("line", "doc", "block") and not stripped_code:
            for _kind, text in rec["comments"]:
                cleaned = text.strip().lstrip("*").strip()
                if cleaned and not DIRECTIVE_RE.match(cleaned):
                    header_parts.append(cleaned)
            idx += 1
            continue
        break
    header_text = " ".join(header_parts).strip()
    if len(header_text) < MIN_SWIFT_HEADER_CHARS or not LETTER_RE.search(header_text):
        errors.append(f"{path}:1: missing concise file-level purpose comment header before imports/declarations")

    # Checks (b) and (c): doc-comment attachment, empty placeholders, and parameter drift.
    i = 0
    total = len(lines)
    while i < total:
        if lines[i]["first"] != "doc" or lines[i]["code"].strip():
            i += 1
            continue
        block_start = i
        doc_lines: list[tuple[int, str]] = []
        while i < total and lines[i]["first"] == "doc" and not lines[i]["code"].strip():
            body = "".join(t for k, t in lines[i]["comments"] if k == "doc")
            doc_lines.append((lines[i]["no"], body))
            i += 1
        start_no = lines[block_start]["no"]

        substantive = [t.strip() for _, t in doc_lines if t.strip() and not set(t.strip()) <= set("-=_*# ")]
        if not substantive:
            errors.append(f"{path}:{start_no}: empty '///' placeholder doc comment")
            continue

        target_idx = strip_attribute_lines(lines, i)
        if target_idx >= total:
            errors.append(f"{path}:{start_no}: orphaned '///' doc comment at end of file")
            continue
        target = lines[target_idx]
        target_code = target["code"].strip()
        if not target_code:
            if target["first"] is None:
                errors.append(f"{path}:{start_no}: orphaned '///' doc comment followed by blank line")
            else:
                errors.append(f"{path}:{start_no}: orphaned '///' doc comment separated from declaration by non-doc comment")
            continue
        if SWIFT_DECL_STOP_RE.match(target_code):
            errors.append(f"{path}:{start_no}: orphaned '///' doc comment before '{target_code.split()[0]}'")
            continue

        doc_params = parse_doc_parameters(doc_lines)
        if doc_params:
            is_callable, actual = extract_declaration_params(lines, target_idx)
            if not is_callable:
                for p_line, p_name in doc_params:
                    errors.append(f"{path}:{p_line}: '- Parameter {p_name}:' attached to non-callable declaration")
            elif actual is not None:
                actual_desc = ", ".join(sorted(actual)) if actual else "none"
                for p_line, p_name in doc_params:
                    if p_name not in actual:
                        errors.append(f"{path}:{p_line}: '- Parameter {p_name}:' does not match declaration parameters ({actual_desc})")


def check_shell(path: str, errors: list[str]) -> None:
    try:
        with open(path, encoding="utf-8") as fh:
            raw_lines = fh.readlines()
    except (OSError, UnicodeDecodeError) as exc:
        errors.append(f"{path}:1: unreadable shell script ({exc})")
        return

    if not raw_lines or not raw_lines[0].startswith("#!"):
        errors.append(f"{path}:1: shell script missing shebang line")
        return

    # Check (d): attribution scan on shell comment lines.
    for line_no, raw in enumerate(raw_lines, start=1):
        stripped = raw.lstrip()
        if stripped.startswith("#") and line_no > 1:
            check_banned(path, line_no, stripped[1:], errors)

    # Check (e): concise purpose header after shebang (allowing optional `set -` and shellcheck lines).
    header_parts: list[str] = []
    for raw in raw_lines[1:]:
        stripped = raw.strip()
        if not stripped:
            continue
        if SHELL_SET_RE.match(stripped):
            continue
        if stripped.startswith("#"):
            text = stripped.lstrip("#").strip()
            if text and not SHELL_DIRECTIVE_RE.match(text):
                header_parts.append(text)
            continue
        break
    header_text = " ".join(header_parts).strip()
    if len(header_text) < MIN_SHELL_HEADER_CHARS or not LETTER_RE.search(header_text):
        errors.append(f"{path}:1: missing concise '#' purpose header comment after shebang")


def main() -> int:
    manifest_path = sys.argv[1]
    with open(manifest_path, "rb") as fh:
        tokens = fh.read().split(b"\0")
    if tokens and tokens[-1] == b"":
        tokens.pop()
    if len(tokens) % 2 != 0:
        print("check-comments: corrupt file manifest", file=sys.stderr)
        return 1

    errors: list[str] = []
    swift_count = 0
    shell_count = 0
    for idx in range(0, len(tokens), 2):
        kind = tokens[idx].decode("utf-8")
        path = tokens[idx + 1].decode("utf-8")
        if kind == "swift":
            swift_count += 1
            check_swift(path, errors)
        elif kind == "shell":
            shell_count += 1
            check_shell(path, errors)

    if errors:
        for err in errors:
            print(err, file=sys.stderr)
        print(f"check-comments: {len(errors)} issue(s) across {swift_count} Swift and {shell_count} shell file(s)", file=sys.stderr)
        return 1
    print(f"Comments OK ({swift_count} Swift, {shell_count} shell file(s))")
    return 0


sys.exit(main())
PY
