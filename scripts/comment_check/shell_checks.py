# Shell script purpose-header and quote-aware inline attribution comment checks.

from __future__ import annotations

import re

from . import LETTER_RE, check_banned
from .paths import read_text_nofollow

MIN_SHELL_HEADER_CHARS = 10
SHELL_DIRECTIVE_RE = re.compile(r"^shellcheck\b", re.IGNORECASE)
SHELL_SET_RE = re.compile(r"^set\s+-[A-Za-z+o]")
SHELL_SEP_BEFORE_HASH = frozenset(" \t;|&()")


def _step_quote_mode(ch: str, quote: str) -> tuple[str | None, bool]:
    if quote == "single":
        return (None if ch == "'" else quote), False
    if ch == "\\":
        return quote, True
    if ch == "'":
        return None, False
    return quote, False


def _is_comment_hash(line: str, idx: int, quote: str | None) -> bool:
    return (
        quote is None
        and line[idx] == "#"
        and (idx == 0 or line[idx - 1] in SHELL_SEP_BEFORE_HASH)
    )


def _step_general_char(
    ch: str, quote: str | None, dollar_run: int
) -> tuple[str | None, bool, int]:
    if ch == "\\":
        return quote, True, 0
    if ch == '"':
        return (None if quote == "double" else "double"), False, 0
    if ch == "'" and quote is None:
        return ("ansi_single" if dollar_run % 2 == 1 else "single"), False, 0
    next_dollars = dollar_run + 1 if ch == "$" and quote is None else 0
    return quote, False, next_dollars


def extract_shell_comments(line: str) -> str | None:
    """Returns trailing or standalone comment text, honoring single, double, and $'...' quotes.

    Operates on one line at a time, so closing quotes of multiline strings on later lines
    are not tracked across line boundaries.
    """
    quote: str | None = None
    escaped = False
    dollar_run = 0
    for idx, ch in enumerate(line):
        if escaped:
            escaped = False
            dollar_run = 0
            continue
        if quote in ("single", "ansi_single"):
            quote, escaped = _step_quote_mode(ch, quote)
            dollar_run = 0
            continue
        if _is_comment_hash(line, idx, quote):
            return line[idx + 1 :]
        quote, escaped, dollar_run = _step_general_char(ch, quote, dollar_run)
    return None


def check_shell(path: str, repo_root: str, errors: list[str]) -> None:
    """Validates shebang, purpose header, and comment attribution on one shell script."""
    try:
        raw_lines = read_text_nofollow(repo_root, path).splitlines()
    except (OSError, UnicodeDecodeError) as exc:
        errors.append(f"{path}:1: unreadable shell script ({exc})")
        return
    if not raw_lines or not raw_lines[0].startswith("#!"):
        errors.append(f"{path}:1: shell script missing shebang line")
        return
    for line_no, raw in enumerate(raw_lines[1:], start=2):
        comment = extract_shell_comments(raw)
        if comment is not None:
            check_banned(path, line_no, comment, errors)
    header_parts: list[str] = []
    for raw in raw_lines[1:]:
        stripped = raw.strip()
        if not stripped or SHELL_SET_RE.match(stripped):
            continue
        if stripped.startswith("#"):
            text = stripped.lstrip("#").strip()
            if text and not SHELL_DIRECTIVE_RE.match(text):
                header_parts.append(text)
            continue
        break
    header_text = " ".join(header_parts).strip()
    if len(header_text) < MIN_SHELL_HEADER_CHARS or not LETTER_RE.search(header_text):
        errors.append(
            f"{path}:1: missing concise '#' purpose header comment after shebang"
        )
