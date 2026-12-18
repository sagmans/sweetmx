# Cohesive modules backing scripts/check_comments.py under isolated Python >=3.11.
# Shared attribution checks live here so Swift and shell checkers reuse one rule set.

from __future__ import annotations

import re

# Construct banned patterns indirectly so this package never matches its own source.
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

LETTER_RE = re.compile(r"[A-Za-z]")


def check_banned(path: str, line_no: int, text: str, errors: list[str]) -> None:
    """Flags banned attribution tokens found inside a comment fragment."""
    for label, pattern in BANNED_ATTRIBUTION:
        if pattern.search(text):
            errors.append(f"{path}:{line_no}: banned {label} in comment")
