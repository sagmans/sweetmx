# Swift file-header, doc-comment attachment, placeholder, and parameter-name checks.
# Consumes SwiftLine records produced by swift_lexer so string contents never skew parsing.

from __future__ import annotations

import re

from . import LETTER_RE, check_banned
from .paths import read_text_nofollow
from .swift_lexer import SwiftLine, lex_swift_lines

MIN_SWIFT_HEADER_CHARS = 8
DECL_SCAN_LIMIT = 40

LINT_DIRECTIVE_RE = re.compile(r"^(?:swiftlint:|swift-format-)", re.IGNORECASE)
HEADER_IGNORED_RE = re.compile(
    r"^(?:swiftlint:|swift-format-|MARK:|TODO:|FIXME:|swift-tools-version:)",
    re.IGNORECASE,
)
PARAM_SINGLE_RE = re.compile(r"^\s*-\s+[Pp]arameter\s+`?([A-Za-z_][A-Za-z0-9_]*)`?\s*:")
PARAM_MULTI_RE = re.compile(r"^\s*-\s+[Pp]arameters\s*:\s*$")
PARAM_BULLET_RE = re.compile(r"^(\s*)-\s+`?([A-Za-z_][A-Za-z0-9_]*)`?\s*:")
NON_PARAM_CALLOUT_RE = re.compile(
    r"^\s*-\s+(?:Returns|Throws|Note|Notes|Complexity|Precondition|Postcondition|"
    r"Warning|Important|SeeAlso|Invariant|Remark|Experiment|Attention|Bug|Copyright|"
    r"Example|Requires|Since|Version|Tag|Author|Authors|Date|Callout)\s*:",
    re.IGNORECASE,
)
DECL_WITH_PARAMS_RE = re.compile(r"\b(?:func|init|subscript|macro|case)\b")
SWIFT_DECL_STOP_RE = re.compile(r"^(?:\}|\]|\)|#endif\b|#else\b|#elseif\b|import\b)")
PARAM_MODIFIERS = frozenset(
    {"inout", "borrowing", "consuming", "isolated", "sending", "var", "let"}
)
IDENT_RE = re.compile(r"`?([A-Za-z_][A-Za-z0-9_]*)`?")
PLACEHOLDER_CHARS = frozenset("-=_*# ")

OPEN_DEPTH_INDEX = {"(": 0, "[": 1, "{": 2}
CLOSE_DEPTH_INDEX = {")": 0, "]": 1, "}": 2}
ANGLE_DEPTH_SLOT = 3


def skip_balanced_delims(
    text: str, start: int, open_ch: str, close_ch: str
) -> int | None:
    """Returns the index right after the matching close_ch, or None when unbalanced."""
    depth = 0
    for idx in range(start, len(text)):
        ch = text[idx]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return idx + 1
    return None


def skip_attribute_args(texts: list[str], idx: int, pos: int) -> tuple[int, int] | None:
    """Consumes @name and optional balanced (...) arguments across masked line texts."""
    if pos >= len(texts[idx]) or texts[idx][pos] != "@":
        return idx, pos
    pos += 1
    line = texts[idx]
    while pos < len(line) and (line[pos].isalnum() or line[pos] in "._"):
        pos += 1
    if pos >= len(line) or line[pos] != "(":
        return idx, pos
    depth = 0
    while idx < len(texts):
        line = texts[idx]
        while pos < len(line):
            if line[pos] == "(":
                depth += 1
            elif line[pos] == ")":
                depth -= 1
                if depth == 0:
                    return idx, pos + 1
            pos += 1
        idx += 1
        pos = 0
    return None


def _consume_leading_attributes(masked_lines: list[str], start_idx: int) -> int:
    cur_idx = start_idx
    pos = 0
    while cur_idx < len(masked_lines):
        line = masked_lines[cur_idx]
        while pos < len(line) and line[pos].isspace():
            pos += 1
        if pos >= len(line):
            return cur_idx + 1
        if line[pos] != "@":
            return cur_idx
        advanced = skip_attribute_args(masked_lines, cur_idx, pos)
        if advanced is None:
            return len(masked_lines)
        cur_idx, pos = advanced
    return len(masked_lines)


def _is_lint_directive_line(rec: SwiftLine, stripped: str) -> bool:
    if rec.first != "line" or stripped:
        return False
    comment = "".join(t for k, t in rec.comments if k == "line").strip()
    return LINT_DIRECTIVE_RE.match(comment) is not None


def strip_attribute_lines(
    lines: list[SwiftLine], masked_lines: list[str], idx: int
) -> int:
    """Advances past lint directives, #if guards (plus immediate blanks), and standalone @attributes."""
    total = len(lines)
    saw_cond_dir = False
    while idx < total:
        stripped = masked_lines[idx]
        if _is_lint_directive_line(lines[idx], stripped):
            idx += 1
            continue
        if stripped.startswith("#if ") or stripped == "#if":
            saw_cond_dir = True
            idx += 1
            continue
        if saw_cond_dir and not stripped and lines[idx].first is None:
            idx += 1
            continue
        if stripped.startswith("@"):
            # Blanks after an attribute break doc attachment even inside a #if block.
            saw_cond_dir = False
            next_idx = _consume_leading_attributes(masked_lines, idx)
            if next_idx == idx:
                return idx
            idx = next_idx
            continue
        break
    return idx


def _consume_multi_param_line(
    raw: str, line_no: int, multi_indent: int, params: list[tuple[int, str]]
) -> bool:
    if NON_PARAM_CALLOUT_RE.match(raw):
        return False
    bullet = PARAM_BULLET_RE.match(raw)
    if not bullet:
        return True
    if len(bullet.group(1)) > multi_indent:
        params.append((line_no, bullet.group(2)))
        return True
    return False


def parse_doc_parameters(doc_lines: list[tuple[int, str]]) -> list[tuple[int, str]]:
    """Extracts documented parameter names from - Parameter x: and - Parameters: DocC blocks."""
    params: list[tuple[int, str]] = []
    in_multi = False
    multi_indent = 0
    for line_no, raw in doc_lines:
        if not raw.strip():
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
            in_multi = _consume_multi_param_line(raw, line_no, multi_indent, params)
    return params


def _collect_signature(lines: list[SwiftLine], start_idx: int) -> str:
    chunks: list[str] = []
    limit = min(len(lines), start_idx + DECL_SCAN_LIMIT)
    paren_depth = 0
    seen_paren = False
    for idx in range(start_idx, limit):
        masked = lines[idx].masked
        kept: list[str] = []
        done = False
        for ch in masked:
            if ch == "(":
                paren_depth += 1
                seen_paren = True
            elif ch == ")" and paren_depth > 0:
                paren_depth -= 1
            elif paren_depth == 0 and (ch == "{" or (ch == ";" and not seen_paren)):
                done = True
                break
            kept.append(ch)
        chunks.append("".join(kept))
        if done:
            break
    return "\n".join(chunks)


def _find_param_list_open(sig: str, start: int, keyword: str) -> int:
    is_case = keyword == "case"
    is_func = keyword == "func"
    pos = start
    while pos < len(sig):
        ch = sig[pos]
        if (
            ch == "<"
            and not is_case
            and pos + 1 < len(sig)
            and (sig[pos + 1].isalpha() or sig[pos + 1] in "_`")
        ):
            end = skip_balanced_delims(sig, pos, "<", ">")
            if end is None:
                return -1
            pos = end
            continue
        if ch == "(":
            return pos
        # Allow '=' inside `func` operator names such as `func ==` or `func <=`.
        if ch in ("{", ";") or (ch == "=" and not is_func) or (is_case and ch == ","):
            return -1
        pos += 1
    return -1


def _is_generic_angle_open(text: str, idx: int) -> bool:
    if idx == 0 or idx + 1 >= len(text):
        return False
    prev_ch = text[idx - 1]
    next_ch = text[idx + 1]
    return (prev_ch.isalnum() or prev_ch in "_`])") and (
        next_ch.isalpha() or next_ch in "_`[("
    )


def _update_depths(text: str, idx: int, depths: list[int]) -> None:
    ch = text[idx]
    if ch in OPEN_DEPTH_INDEX:
        depths[OPEN_DEPTH_INDEX[ch]] += 1
    elif ch in CLOSE_DEPTH_INDEX:
        slot = CLOSE_DEPTH_INDEX[ch]
        if depths[slot] > 0:
            depths[slot] -= 1
    elif ch == "<" and _is_generic_angle_open(text, idx):
        depths[ANGLE_DEPTH_SLOT] += 1
    elif ch == ">" and depths[ANGLE_DEPTH_SLOT] > 0:
        depths[ANGLE_DEPTH_SLOT] -= 1


def _split_top_level(text: str, delimiter: str) -> list[str]:
    parts: list[str] = []
    cur: list[str] = []
    depths = [0, 0, 0, 0]
    for idx, ch in enumerate(text):
        if ch == delimiter and not any(depths):
            parts.append("".join(cur))
            cur = []
            continue
        _update_depths(text, idx, depths)
        cur.append(ch)
    parts.append("".join(cur))
    return parts


def _extract_param_clause_names(clause: str) -> set[str]:
    text = clause.strip()
    while text.startswith("@"):
        advanced = skip_attribute_args([text], 0, 0)
        if advanced is None:
            return set()
        text = text[advanced[1] :].lstrip()
    head_parts = _split_top_level(text, ":")
    if len(head_parts) < 2:
        return set()
    head = head_parts[0].strip()
    return {
        m.group(1)
        for m in IDENT_RE.finditer(head)
        if m.group(1) not in PARAM_MODIFIERS and m.group(1) != "_"
    }


def extract_declaration_params(
    lines: list[SwiftLine], start_idx: int
) -> tuple[bool, set[str] | None]:
    """Returns (is_callable, accepted_names) for the declaration starting at start_idx."""
    sig = _collect_signature(lines, start_idx)
    kw = DECL_WITH_PARAMS_RE.search(sig)
    if kw is None:
        return False, None
    open_pos = _find_param_list_open(sig, kw.end(), kw.group(0))
    if open_pos == -1:
        return True, set()
    close_end = skip_balanced_delims(sig, open_pos, "(", ")")
    if close_end is None:
        return True, None
    inner = sig[open_pos + 1 : close_end - 1]
    if not inner.strip():
        return True, set()
    accepted: set[str] = set()
    for part in _split_top_level(inner, ","):
        accepted.update(_extract_param_clause_names(part))
    return True, accepted


def check_swift_header(path: str, lines: list[SwiftLine], errors: list[str]) -> None:
    """Checks for a concise purpose comment header before imports or declarations."""
    start_idx = 1 if lines[0].code.startswith("#!") else 0
    header_parts: list[str] = []
    for rec in lines[start_idx:]:
        stripped_code = rec.code.strip()
        if rec.first is None and not stripped_code:
            continue
        if rec.first in ("line", "doc", "block") and not stripped_code:
            for _kind, text in rec.comments:
                cleaned = text.strip().lstrip("*").strip()
                if cleaned and not HEADER_IGNORED_RE.match(cleaned):
                    header_parts.append(cleaned)
            continue
        break
    header_text = " ".join(header_parts).strip()
    if len(header_text) < MIN_SWIFT_HEADER_CHARS or not LETTER_RE.search(header_text):
        errors.append(
            f"{path}:1: missing concise file-level purpose comment header before imports/declarations"
        )


def _check_doc_params(
    path: str,
    lines: list[SwiftLine],
    target_idx: int,
    doc_lines: list[tuple[int, str]],
    errors: list[str],
) -> None:
    doc_params = parse_doc_parameters(doc_lines)
    if not doc_params:
        return
    is_callable, actual = extract_declaration_params(lines, target_idx)
    if not is_callable:
        for p_line, p_name in doc_params:
            errors.append(
                f"{path}:{p_line}: '- Parameter {p_name}:' attached to non-callable declaration"
            )
        return
    if actual is None:
        return
    actual_desc = ", ".join(sorted(actual)) if actual else "none"
    for p_line, p_name in doc_params:
        if p_name not in actual:
            errors.append(
                f"{path}:{p_line}: '- Parameter {p_name}:' does not match declaration parameters ({actual_desc})"
            )


def _collect_doc_block(
    lines: list[SwiftLine], start_idx: int
) -> tuple[int, list[tuple[int, str]]]:
    i = start_idx
    doc_lines: list[tuple[int, str]] = []
    while i < len(lines) and lines[i].first == "doc" and not lines[i].code.strip():
        body = "".join(t for k, t in lines[i].comments if k == "doc")
        doc_lines.append((lines[i].no, body))
        i += 1
    return i, doc_lines


def _validate_doc_block(
    path: str,
    lines: list[SwiftLine],
    masked_lines: list[str],
    start_no: int,
    next_idx: int,
    doc_lines: list[tuple[int, str]],
    errors: list[str],
) -> None:
    substantive = [
        t.strip()
        for _, t in doc_lines
        if t.strip() and not set(t.strip()) <= PLACEHOLDER_CHARS
    ]
    if not substantive:
        errors.append(f"{path}:{start_no}: empty '///' placeholder doc comment")
        return
    target_idx = strip_attribute_lines(lines, masked_lines, next_idx)
    if target_idx >= len(lines):
        errors.append(f"{path}:{start_no}: orphaned '///' doc comment at end of file")
        return
    target_code = masked_lines[target_idx]
    if not target_code:
        reason = (
            "followed by blank line"
            if lines[target_idx].first is None
            else "separated from declaration by non-doc comment"
        )
        errors.append(f"{path}:{start_no}: orphaned '///' doc comment {reason}")
        return
    if SWIFT_DECL_STOP_RE.match(target_code):
        first_tok = target_code.split()[0]
        errors.append(
            f"{path}:{start_no}: orphaned '///' doc comment before '{first_tok}'"
        )
        return
    _check_doc_params(path, lines, target_idx, doc_lines, errors)


def check_swift_doc_blocks(
    path: str, lines: list[SwiftLine], errors: list[str]
) -> None:
    """Validates doc-comment attachment, placeholder text, and documented parameter names."""
    masked_lines = [rec.masked.strip() for rec in lines]
    i = 0
    total = len(lines)
    while i < total:
        if lines[i].first != "doc" or lines[i].code.strip():
            i += 1
            continue
        start_no = lines[i].no
        i, doc_lines = _collect_doc_block(lines, i)
        _validate_doc_block(path, lines, masked_lines, start_no, i, doc_lines, errors)


def check_swift(path: str, repo_root: str, errors: list[str]) -> None:
    """Runs attribution, header, doc-attachment, and parameter-name checks on one Swift file."""
    try:
        source = read_text_nofollow(repo_root, path)
    except (OSError, UnicodeDecodeError) as exc:
        errors.append(f"{path}:1: unreadable Swift file ({exc})")
        return
    lines = lex_swift_lines(source)
    if not lines:
        errors.append(f"{path}:1: empty Swift file (missing purpose header comment)")
        return
    for rec in lines:
        for _kind, text in rec.comments:
            check_banned(path, rec.no, text, errors)
    check_swift_header(path, lines, errors)
    check_swift_doc_blocks(path, lines, errors)
