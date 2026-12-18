# Deterministic comment-freshness checker for tracked SweetMX Swift and shell files.
# Invoked by scripts/check-comments.sh under isolated offline uv-managed Python >=3.11
# so comment rules, path guards, and lexing stay testable and complexity-checked.

from __future__ import annotations

import errno
import os
import re
import stat
import subprocess
import sys
from dataclasses import dataclass, field

# Construct banned patterns indirectly so this checker never matches its own source.
BANNED_ATTRIBUTION = (
    (
        "attribution trailer",
        re.compile(r"\b" + "co-" + "authored-by" + r"\s*:", re.IGNORECASE),
    ),
    (
        "generation banner",
        re.compile(r"\b" + "gener" + "ated" + r"\s+(?:by|with)\b", re.IGNORECASE),
    ),
    ("disallowed icon", re.compile("\U0001f916")),
)

MIN_SWIFT_HEADER_CHARS = 8
MIN_SHELL_HEADER_CHARS = 10
MAX_SHEBANG_BYTES = 255
DECL_SCAN_LIMIT = 40
REGULAR_GIT_MODES = frozenset({b"100644", b"100755"})

EXCLUDED_LOWER_PATHS = frozenset({"scripts/setup-hooks"})
EXCLUDED_LOWER_PREFIXES = ("tests/sweetmxtests/__snapshots__/",)
SWIFT_LOWER_EXACT = frozenset({"package.swift"})
SWIFT_LOWER_PREFIXES = (
    "sources/",
    "tests/sweetmxtests/",
    "tests/sweetmxbenchmarks/",
    "scripts/",
)
SHELL_LOWER_PREFIXES = (
    "scripts/",
    ".githooks/pre-commit.d/",
    ".githooks/pre-push.d/",
)

INTERPRETER_PREFIX = r"^[ \t]*([^ \t]*/)?(env[ \t]+(-S[ \t]+)?)?([^ \t]*/)?"
SHELL_INTERPRETER_RE = re.compile(
    INTERPRETER_PREFIX + r"(sh|bash|dash|ksh|mksh)(?:\s|$)"
)

LINT_DIRECTIVE_RE = re.compile(r"^(?:swiftlint:|swift-format-)", re.IGNORECASE)
HEADER_IGNORED_RE = re.compile(
    r"^(?:swiftlint:|swift-format-|MARK:|TODO:|FIXME:|swift-tools-version:)",
    re.IGNORECASE,
)
SHELL_DIRECTIVE_RE = re.compile(r"^shellcheck\b", re.IGNORECASE)
SHELL_SET_RE = re.compile(r"^set\s+-[A-Za-z+o]")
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
LETTER_RE = re.compile(r"[A-Za-z]")
TRAILING_WORD_RE = re.compile(r"([A-Za-z_][A-Za-z0-9_]*)$")
REGEX_PREFIX_KEYWORDS = frozenset(
    {
        "as",
        "await",
        "case",
        "do",
        "else",
        "guard",
        "if",
        "in",
        "is",
        "repeat",
        "return",
        "throw",
        "try",
        "where",
        "while",
    }
)
REGEX_DISALLOW_PREV = frozenset(")]}\"'?!")
SHELL_SEP_BEFORE_HASH = frozenset(" \t;|&()")
PLACEHOLDER_CHARS = frozenset("-=_*# ")


@dataclass(slots=True)
class SwiftLine:
    """Per-line Swift lex output keeping raw code and a string-masked channel in lockstep."""

    no: int
    code: str
    masked: str
    comments: list[tuple[str, str]]
    first: str | None


@dataclass(slots=True)
class _LexerState:
    """Mutable cursor state shared across Swift lexing helper functions."""

    source: str
    length: int
    idx: int = 0
    line_no: int = 1
    block_depth: int = 0
    # Entries are (hash_count, is_multiline); active interpolation nesting lives in paren_stack.
    string_stack: list[tuple[int, bool]] = field(default_factory=list)
    paren_stack: list[int] = field(default_factory=list)
    cur_code: list[str] = field(default_factory=list)
    cur_masked: list[str] = field(default_factory=list)
    cur_comments: list[tuple[str, str]] = field(default_factory=list)
    first_token: str | None = None
    lines: list[SwiftLine] = field(default_factory=list)

    def flush_line(self) -> None:
        self.lines.append(
            SwiftLine(
                no=self.line_no,
                code="".join(self.cur_code),
                masked="".join(self.cur_masked),
                comments=self.cur_comments,
                first=self.first_token,
            )
        )
        self.cur_code = []
        self.cur_masked = []
        self.cur_comments = []
        self.first_token = None
        self.line_no += 1

    def mark_code(self) -> None:
        if self.first_token is None:
            self.first_token = "code"

    def append_both(self, text: str) -> None:
        self.cur_code.append(text)
        self.cur_masked.append(text)

    def append_masked(self, raw: str, masked: str) -> None:
        self.cur_code.append(raw)
        self.cur_masked.append(masked)


def is_unsafe_rel_path(path: str) -> bool:
    """Rejects absolute, empty, backslash, NUL, dot, dot-dot, and double-slash relative paths."""
    if (
        not path
        or "\0" in path
        or path.startswith("/")
        or path.endswith("/")
        or "\\" in path
    ):
        return True
    return any(part in ("", ".", "..") for part in path.split("/"))


def open_regular_nofollow(repo_root: str, rel_path: str) -> int:
    """Opens a repo-relative regular file without following any symlink inside repo_root."""
    parts = rel_path.split("/")
    dir_fd = os.open(repo_root, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    try:
        for component in parts[:-1]:
            next_fd = os.open(
                component,
                os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC,
                dir_fd=dir_fd,
            )
            os.close(dir_fd)
            dir_fd = next_fd
        file_fd = os.open(
            parts[-1],
            os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK,
            dir_fd=dir_fd,
        )
    finally:
        os.close(dir_fd)
    try:
        if not stat.S_ISREG(os.fstat(file_fd).st_mode):
            raise OSError(errno.EINVAL, f"not a regular file: {rel_path}")
    except OSError:
        os.close(file_fd)
        raise
    return file_fd


def read_text_nofollow(repo_root: str, rel_path: str) -> str:
    """Reads UTF-8 text from a verified regular file inside repo_root."""
    fd = open_regular_nofollow(repo_root, rel_path)
    with os.fdopen(fd, "r", encoding="utf-8") as fh:
        return fh.read()


def _is_executable_shell_script(repo_root: str, rel_path: str) -> bool:
    try:
        fd = open_regular_nofollow(repo_root, rel_path)
    except OSError:
        return False
    try:
        mode = os.fstat(fd).st_mode
        if not (mode & 0o111):
            return False
        head = os.read(fd, MAX_SHEBANG_BYTES)
    except OSError:
        return False
    finally:
        os.close(fd)
    if not head.startswith(b"#!"):
        return False
    first_line = head[2:].split(b"\n", 1)[0].decode("utf-8", errors="ignore")
    return SHELL_INTERPRETER_RE.match(first_line) is not None


def classify_rel_path(path: str, repo_root: str) -> str | None:
    """Single authority deciding whether a repo-relative path is checked as swift or shell."""
    if is_unsafe_rel_path(path):
        return None
    lower = path.lower()
    if lower in EXCLUDED_LOWER_PATHS or lower.startswith(EXCLUDED_LOWER_PREFIXES):
        return None
    if lower in SWIFT_LOWER_EXACT or (
        lower.endswith(".swift") and lower.startswith(SWIFT_LOWER_PREFIXES)
    ):
        return "swift"
    if lower.startswith(SHELL_LOWER_PREFIXES):
        if lower.endswith(".sh"):
            return "shell"
        if _is_executable_shell_script(repo_root, path):
            return "shell"
    return None


def _has_symlink_ancestor(repo_root: str, rel_path: str) -> bool:
    cur = repo_root
    for part in rel_path.split("/"):
        cur = os.path.join(cur, part)
        if os.path.islink(cur):
            return True
    return False


def normalize_explicit_path(raw: str, repo_root: str) -> str:
    """Validates an explicit CLI path against symlinks and repository boundaries."""
    if not raw or "\0" in raw:
        raise ValueError(f"invalid target path: {raw!r}")
    if os.path.islink(raw):
        raise ValueError(f"refusing symlink target: {raw}")
    if not os.path.isfile(raw):
        raise ValueError(f"target file not found: {raw}")
    parent = os.path.dirname(raw) or "."
    base = os.path.basename(raw)
    abs_path = os.path.join(os.path.realpath(parent), base)
    if os.path.commonpath([repo_root, abs_path]) != repo_root or abs_path == repo_root:
        raise ValueError(f"path outside repository root ({repo_root}): {raw}")
    rel_path = os.path.relpath(abs_path, repo_root)
    if is_unsafe_rel_path(rel_path) or _has_symlink_ancestor(repo_root, rel_path):
        raise ValueError(f"refusing unsafe or symlinked target: {raw}")
    return rel_path


def discover_tracked_targets(repo_root: str) -> list[tuple[str, str]]:
    """Lists regular tracked files from git index stage entries, deduplicating merge conflicts."""
    proc = subprocess.run(
        ["git", "-C", repo_root, "ls-files", "--stage", "-z"],
        check=True,
        capture_output=True,
    )
    seen: set[str] = set()
    targets: list[tuple[str, str]] = []
    for entry in proc.stdout.split(b"\0"):
        if not entry or b"\t" not in entry:
            continue
        meta, raw_path = entry.split(b"\t", 1)
        mode = meta.split(b" ", 1)[0]
        if mode not in REGULAR_GIT_MODES:
            continue
        path = raw_path.decode("utf-8", errors="surrogateescape")
        if path in seen:
            continue
        seen.add(path)
        kind = classify_rel_path(path, repo_root)
        if kind is not None:
            targets.append((kind, path))
    return targets


def check_banned(path: str, line_no: int, text: str, errors: list[str]) -> None:
    for label, pattern in BANNED_ATTRIBUTION:
        if pattern.search(text):
            errors.append(f"{path}:{line_no}: banned {label} in comment")


def _lex_block_comment(st: _LexerState) -> None:
    src = st.source
    if src.startswith("/*", st.idx):
        if st.first_token is None:
            st.first_token = "block"
        st.block_depth += 1
        st.idx += 2
        return
    if src.startswith("*/", st.idx):
        if st.first_token is None:
            st.first_token = "block"
        st.block_depth -= 1
        st.idx += 2
        return
    start = st.idx
    while (
        st.idx < st.length
        and src[st.idx] != "\n"
        and not src.startswith("/*", st.idx)
        and not src.startswith("*/", st.idx)
    ):
        st.idx += 1
    if st.first_token is None:
        st.first_token = "block"
    st.cur_comments.append(("block", src[start : st.idx]))
    if st.idx < st.length and src[st.idx] == "\n":
        st.flush_line()
        st.idx += 1


def _lex_string_escape(st: _LexerState, esc: str) -> bool:
    src = st.source
    if src.startswith(esc + "(", st.idx):
        st.append_both(esc + "(")
        st.paren_stack.append(1)
        st.idx += len(esc) + 1
        return True
    if not (src.startswith(esc, st.idx) and st.idx + len(esc) < st.length):
        return False
    next_idx = st.idx + len(esc)
    # Flush multiline backslash continuations so subsequent line numbers never drift.
    if src[next_idx] == "\n":
        st.append_masked(esc, " " * len(esc))
        st.flush_line()
        st.idx = next_idx + 1
        return True
    if src.startswith("\r\n", next_idx):
        st.append_masked(esc + "\r", " " * (len(esc) + 1))
        st.flush_line()
        st.idx = next_idx + 2
        return True
    raw = src[st.idx : next_idx + 1]
    st.append_masked(raw, " " * len(raw))
    st.idx = next_idx + 1
    return True


def _lex_string_body(st: _LexerState) -> None:
    hashes, is_multi = st.string_stack[-1]
    esc = "\\" + ("#" * hashes)
    close_delim = ('"""' if is_multi else '"') + ("#" * hashes)
    ch = st.source[st.idx]
    if ch == "\n":
        st.flush_line()
        st.idx += 1
        return
    if _lex_string_escape(st, esc):
        return
    if st.source.startswith(close_delim, st.idx):
        st.append_both(close_delim)
        st.string_stack.pop()
        st.idx += len(close_delim)
        return
    st.append_masked(ch, " ")
    st.idx += 1


def _lex_line_comment(st: _LexerState) -> None:
    end = st.source.find("\n", st.idx)
    if end == -1:
        end = st.length
    raw = st.source[st.idx : end]
    is_doc = raw.startswith("///") and not raw.startswith("////")
    kind = "doc" if is_doc else "line"
    body = raw[3:] if is_doc else raw[2:]
    st.cur_comments.append((kind, body))
    if st.first_token is None:
        st.first_token = kind
    st.idx = end


def _try_lex_extended_regex(st: _LexerState, end_hashes: int, hashes: int) -> bool:
    close_delim = "/" + ("#" * hashes)
    close_idx = st.source.find(close_delim, end_hashes + 1)
    if close_idx == -1:
        return False
    st.mark_code()
    open_delim = st.source[st.idx : end_hashes + 1]
    st.append_both(open_delim)
    st.idx = end_hashes + 1
    while st.idx < close_idx:
        ch = st.source[st.idx]
        if ch == "\n":
            st.flush_line()
        else:
            st.append_masked(ch, " ")
        st.idx += 1
    st.append_both(close_delim)
    st.idx = close_idx + len(close_delim)
    return True


def _try_lex_hash_literal(st: _LexerState) -> bool:
    j = st.idx
    while j < st.length and st.source[j] == "#":
        j += 1
    hashes = j - st.idx
    if st.source.startswith('"""', j):
        st.mark_code()
        delim = st.source[st.idx : j + 3]
        st.append_both(delim)
        st.string_stack.append((hashes, True))
        st.idx = j + 3
        return True
    if j < st.length and st.source[j] == '"':
        st.mark_code()
        delim = st.source[st.idx : j + 1]
        st.append_both(delim)
        st.string_stack.append((hashes, False))
        st.idx = j + 1
        return True
    if j < st.length and st.source[j] == "/":
        return _try_lex_extended_regex(st, j, hashes)
    return False


def _prev_allows_bare_regex(code_so_far: str) -> bool:
    trimmed = code_so_far.rstrip(" \t\r")
    if not trimmed:
        return True
    last = trimmed[-1]
    if last in REGEX_DISALLOW_PREV:
        return False
    if last.isalnum() or last == "_":
        word = TRAILING_WORD_RE.search(trimmed)
        return word is not None and word.group(1) in REGEX_PREFIX_KEYWORDS
    return True


def _find_bare_regex_end(source: str, start: int, length: int) -> int:
    idx = start + 1
    if idx >= length or source[idx] in " \t\r\n/*":
        return -1
    in_class = False
    while idx < length and source[idx] != "\n":
        ch = source[idx]
        if ch == "\\":
            if idx + 1 >= length or source[idx + 1] == "\n":
                return -1
            idx += 2
            continue
        if ch == "[":
            in_class = True
        elif ch == "]":
            in_class = False
        elif ch == "/" and not in_class:
            return idx if source[idx - 1] not in " \t\r" else -1
        idx += 1
    return -1


def _try_lex_bare_regex(st: _LexerState) -> bool:
    if not _prev_allows_bare_regex("".join(st.cur_code)):
        return False
    end_idx = _find_bare_regex_end(st.source, st.idx, st.length)
    if end_idx == -1:
        return False
    st.mark_code()
    interior = st.source[st.idx + 1 : end_idx]
    st.append_both("/")
    st.append_masked(interior, " " * len(interior))
    st.append_both("/")
    st.idx = end_idx + 1
    return True


def _try_lex_delimited_start(st: _LexerState, ch: str) -> bool:
    if ch == "#" and _try_lex_hash_literal(st):
        return True
    if st.source.startswith('"""', st.idx):
        st.mark_code()
        st.append_both('"""')
        st.string_stack.append((0, True))
        st.idx += 3
        return True
    if ch == '"':
        st.mark_code()
        st.append_both('"')
        st.string_stack.append((0, False))
        st.idx += 1
        return True
    return ch == "/" and _try_lex_bare_regex(st)


def _lex_code_char(st: _LexerState) -> None:
    ch = st.source[st.idx]
    if ch == "\n":
        st.flush_line()
        st.idx += 1
        return
    if ch in (" ", "\t", "\r"):
        st.append_both(ch)
        st.idx += 1
        return
    if st.source.startswith("//", st.idx):
        _lex_line_comment(st)
        return
    if st.source.startswith("/*", st.idx):
        if st.first_token is None:
            st.first_token = "block"
        st.block_depth = 1
        st.idx += 2
        return
    if st.paren_stack and ch in ("(", ")"):
        st.paren_stack[-1] += 1 if ch == "(" else -1
        if st.paren_stack[-1] == 0:
            st.paren_stack.pop()
        st.append_both(ch)
        st.idx += 1
        return
    if _try_lex_delimited_start(st, ch):
        return
    st.mark_code()
    st.append_both(ch)
    st.idx += 1


def lex_swift_lines(source: str) -> list[SwiftLine]:
    """Tokenizes Swift into per-line comment, raw code, and string-masked code channels."""
    st = _LexerState(source=source, length=len(source))
    while st.idx < st.length:
        if st.block_depth > 0:
            _lex_block_comment(st)
        elif st.string_stack and len(st.paren_stack) < len(st.string_stack):
            _lex_string_body(st)
        else:
            _lex_code_char(st)
    if st.cur_code or st.cur_comments or st.first_token is not None:
        st.flush_line()
    return st.lines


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


def strip_attribute_lines(lines: list[SwiftLine], idx: int) -> int:
    """Advances past lint directives, #if guards (plus trailing blanks), and standalone @attributes."""
    total = len(lines)
    masked_lines = [rec.masked.strip() for rec in lines]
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
            next_idx = _consume_leading_attributes(masked_lines, idx)
            if next_idx == idx:
                return idx
            idx = next_idx
            continue
        break
    return idx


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


def _find_param_list_open(sig: str, start: int, is_case: bool) -> int:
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
        if ch in ("{", ";", "=") or (is_case and ch == ","):
            return -1
        pos += 1
    return -1


OPEN_DEPTH_INDEX = {"(": 0, "[": 1, "{": 2, "<": 3}
CLOSE_DEPTH_INDEX = {")": 0, "]": 1, "}": 2, ">": 3}


def _update_depths(ch: str, depths: list[int]) -> None:
    if ch in OPEN_DEPTH_INDEX:
        depths[OPEN_DEPTH_INDEX[ch]] += 1
    elif ch in CLOSE_DEPTH_INDEX:
        slot = CLOSE_DEPTH_INDEX[ch]
        if depths[slot] > 0:
            depths[slot] -= 1


def _split_top_level(text: str, delimiter: str) -> list[str]:
    parts: list[str] = []
    cur: list[str] = []
    depths = [0, 0, 0, 0]
    for ch in text:
        if ch == delimiter and not any(depths):
            parts.append("".join(cur))
            cur = []
            continue
        _update_depths(ch, depths)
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
    open_pos = _find_param_list_open(sig, kw.end(), kw.group(0) == "case")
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
    target_idx = strip_attribute_lines(lines, next_idx)
    if target_idx >= len(lines):
        errors.append(f"{path}:{start_no}: orphaned '///' doc comment at end of file")
        return
    target_code = lines[target_idx].masked.strip()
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
    i = 0
    total = len(lines)
    while i < total:
        if lines[i].first != "doc" or lines[i].code.strip():
            i += 1
            continue
        start_no = lines[i].no
        i, doc_lines = _collect_doc_block(lines, i)
        _validate_doc_block(path, lines, start_no, i, doc_lines, errors)


def check_swift(path: str, repo_root: str, errors: list[str]) -> None:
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


def extract_shell_comments(line: str) -> list[str]:
    """Returns trailing or standalone shell comment text without matching '#' inside quotes."""
    in_single = False
    in_double = False
    escaped = False
    for idx, ch in enumerate(line):
        if escaped:
            escaped = False
            continue
        if in_single:
            if ch == "'":
                in_single = False
            continue
        if ch == "\\":
            escaped = True
            continue
        if ch == '"':
            in_double = not in_double
            continue
        if ch == "'" and not in_double:
            in_single = True
            continue
        if (
            ch == "#"
            and not in_double
            and (idx == 0 or line[idx - 1] in SHELL_SEP_BEFORE_HASH)
        ):
            return [line[idx + 1 :]]
    return []


def check_shell(path: str, repo_root: str, errors: list[str]) -> None:
    try:
        raw_lines = read_text_nofollow(repo_root, path).splitlines()
    except (OSError, UnicodeDecodeError) as exc:
        errors.append(f"{path}:1: unreadable shell script ({exc})")
        return
    if not raw_lines or not raw_lines[0].startswith("#!"):
        errors.append(f"{path}:1: shell script missing shebang line")
        return
    for line_no, raw in enumerate(raw_lines[1:], start=2):
        for comment in extract_shell_comments(raw):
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


def _run_filter(repo_root: str) -> int:
    data = sys.stdin.buffer.read()
    for raw in data.split(b"\0"):
        if not raw:
            continue
        path = raw.decode("utf-8", errors="surrogateescape")
        if classify_rel_path(path, repo_root) is not None:
            sys.stdout.buffer.write(raw + b"\0")
    return 0


def _resolve_targets(args: list[str], repo_root: str) -> list[tuple[str, str]] | None:
    if not args:
        targets = discover_tracked_targets(repo_root)
        if not targets:
            print(
                "check-comments: no tracked Swift or script files matched",
                file=sys.stderr,
            )
            return None
        return targets
    targets = []
    for arg in args:
        try:
            rel = normalize_explicit_path(arg, repo_root)
        except ValueError as exc:
            print(f"check-comments: {exc}", file=sys.stderr)
            return None
        kind = classify_rel_path(rel, repo_root)
        if kind is None:
            print(
                f"check-comments: unsupported or excluded target path: {arg}",
                file=sys.stderr,
            )
            return None
        targets.append((kind, rel))
    return targets


def main(argv: list[str]) -> int:
    repo_root = os.path.realpath(
        os.path.join(os.path.dirname(os.path.abspath(__file__)), os.pardir)
    )
    if argv and argv[0] == "--filter":
        if len(argv) != 1:
            print(
                "check-comments: --filter accepts no extra arguments", file=sys.stderr
            )
            return 2
        return _run_filter(repo_root)
    if argv and argv[0] == "--":
        argv = argv[1:]
    elif argv and argv[0].startswith("-"):
        print(f"check-comments: unknown option: {argv[0]}", file=sys.stderr)
        return 2
    targets = _resolve_targets(argv, repo_root)
    if targets is None:
        return 1
    errors: list[str] = []
    swift_count = 0
    shell_count = 0
    for kind, path in targets:
        if kind == "swift":
            swift_count += 1
            check_swift(path, repo_root, errors)
        else:
            shell_count += 1
            check_shell(path, repo_root, errors)
    if errors:
        for err in errors:
            print(err, file=sys.stderr)
        print(
            f"check-comments: {len(errors)} issue(s) across {swift_count} Swift and {shell_count} shell file(s)",
            file=sys.stderr,
        )
        return 1
    print(f"Comments OK ({swift_count} Swift, {shell_count} shell file(s))")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
