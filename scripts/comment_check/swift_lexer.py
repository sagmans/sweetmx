# Swift tokenizer emitting raw code, string-masked code, and comment channels per line.
# Isolates comments, raw/multiline strings, and regex literals so structural checks never
# confuse delimiters or words inside literals for syntax or comments.

from __future__ import annotations

from dataclasses import dataclass, field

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
REGEX_DISALLOW_PREV = frozenset(")]}\"'?!`")
HORIZONTAL_SPACE = " \t\r\f\v"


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
    """Mutable scan state shared across Swift lexing helpers."""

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
    first_element_kind: str | None = None
    lines: list[SwiftLine] = field(default_factory=list)

    def flush_line(self) -> None:
        self.lines.append(
            SwiftLine(
                no=self.line_no,
                code="".join(self.cur_code),
                masked="".join(self.cur_masked),
                comments=self.cur_comments,
                first=self.first_element_kind,
            )
        )
        self.cur_code = []
        self.cur_masked = []
        self.cur_comments = []
        self.first_element_kind = None
        self.line_no += 1

    def mark_code(self) -> None:
        if self.first_element_kind is None:
            self.first_element_kind = "code"

    def append_both(self, text: str) -> None:
        self.cur_code.append(text)
        self.cur_masked.append(text)

    def append_masked(self, raw: str, masked: str) -> None:
        self.cur_code.append(raw)
        self.cur_masked.append(masked)


def _iter_code_chars_reversed(chunks: list[str]):
    for chunk in reversed(chunks):
        yield from reversed(chunk)


def _is_word_char(ch: str) -> bool:
    return ch.isalnum() or ch == "_"


def _prev_token_before_regex(chunks: list[str]) -> tuple[str, str]:
    word_chars: list[str] = []
    in_word = False
    after_word = False
    for ch in _iter_code_chars_reversed(chunks):
        if ch in HORIZONTAL_SPACE:
            if in_word:
                in_word = False
                after_word = True
            continue
        if after_word:
            return ch, "".join(reversed(word_chars))
        if _is_word_char(ch):
            in_word = True
            word_chars.append(ch)
            continue
        if in_word:
            return ch, "".join(reversed(word_chars))
        return ch, ""
    return "", "".join(reversed(word_chars))


def _prev_allows_bare_regex(chunks: list[str]) -> bool:
    last, word = _prev_token_before_regex(chunks)
    if not word:
        return last not in REGEX_DISALLOW_PREV
    if last == ".":
        return False
    return word in REGEX_PREFIX_KEYWORDS


def _lex_block_comment(st: _LexerState) -> None:
    src = st.source
    if src.startswith("/*", st.idx):
        if st.first_element_kind is None:
            st.first_element_kind = "block"
        st.block_depth += 1
        st.idx += 2
        return
    if src.startswith("*/", st.idx):
        if st.first_element_kind is None:
            st.first_element_kind = "block"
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
    if st.first_element_kind is None:
        st.first_element_kind = "block"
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
    if st.first_element_kind is None:
        st.first_element_kind = kind
    st.idx = end


def _try_lex_extended_regex(st: _LexerState, end_hashes: int, hashes: int) -> bool:
    close_delim = "/" + ("#" * hashes)
    close_idx = st.source.find(close_delim, end_hashes + 1)
    if close_idx == -1:
        return False
    st.mark_code()
    st.append_both(st.source[st.idx : end_hashes + 1])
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
        st.append_both(st.source[st.idx : j + 3])
        st.string_stack.append((hashes, True))
        st.idx = j + 3
        return True
    if j < st.length and st.source[j] == '"':
        st.mark_code()
        st.append_both(st.source[st.idx : j + 1])
        st.string_stack.append((hashes, False))
        st.idx = j + 1
        return True
    if j < st.length and st.source[j] == "/":
        return _try_lex_extended_regex(st, j, hashes)
    return False


def _find_bare_regex_end(source: str, start: int, length: int) -> int:
    idx = start + 1
    if idx >= length or source[idx] in HORIZONTAL_SPACE + "\n/*":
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
            return idx if source[idx - 1] not in HORIZONTAL_SPACE else -1
        idx += 1
    return -1


def _try_lex_bare_regex(st: _LexerState) -> bool:
    if not _prev_allows_bare_regex(st.cur_code):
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
    if ch in HORIZONTAL_SPACE:
        st.append_both(ch)
        st.idx += 1
        return
    if st.source.startswith("//", st.idx):
        _lex_line_comment(st)
        return
    if st.source.startswith("/*", st.idx):
        _lex_block_comment(st)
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
    if st.cur_code or st.cur_comments or st.first_element_kind is not None:
        st.flush_line()
    return st.lines
