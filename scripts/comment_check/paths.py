# Path classification, symlink-safe file I/O, and tracked-file discovery for comment checks.
# Keeps all repository boundary guards in one module shared by Swift and shell checks.

from __future__ import annotations

import errno
import os
import re
import shutil
import stat
import subprocess  # nosec B404  # invoked with resolved git binary and fixed argv without shell

MAX_SHEBANG_BYTES = 255
GIT_TIMEOUT_SECONDS = 30
REGULAR_GIT_MODES = frozenset({b"100644", b"100755"})

EXCLUDED_LOWER_PATHS = frozenset({"scripts/setup-hooks"})
EXCLUDED_LOWER_PREFIXES = ("tests/sweetmxtests/__snapshots__/",)
SWIFT_LOWER_EXACT = frozenset({"package.swift"})
SWIFT_LOWER_PREFIXES = ("sources/", "tests/", "scripts/")
SHELL_LOWER_PREFIXES = (
    "scripts/",
    ".githooks/pre-commit.d/",
    ".githooks/pre-push.d/",
)
SHELL_EXTENSIONS = (".sh", ".bash")

# Keep aligned with INTERPRETER_PREFIX / SHELL_INTERPRETER in scripts/lint-scripts.sh:20-21.
INTERPRETER_PREFIX = r"^[ \t]*([^ \t]*/)?(env[ \t]+(-S[ \t]+)?)?([^ \t]*/)?"
SHELL_INTERPRETER_RE = re.compile(
    INTERPRETER_PREFIX + r"(sh|bash|dash|ksh|mksh)(?:\s|$)"
)


class DiscoveryError(RuntimeError):
    """Raised when git cannot list tracked files safely within GIT_TIMEOUT_SECONDS."""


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
        if not (os.fstat(fd).st_mode & 0o111):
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
        if lower.endswith(SHELL_EXTENSIONS):
            return "shell"
        if _is_executable_shell_script(repo_root, path):
            return "shell"
    return None


def _is_inside_repo(repo_root: str, candidate: str) -> bool:
    real = os.path.realpath(candidate)
    return os.path.commonpath([repo_root, real]) == repo_root


def _reject_raw_symlinks(raw: str, repo_root: str) -> None:
    cur = "/" if os.path.isabs(raw) else os.getcwd()
    for part in raw.split("/"):
        if not part or part == ".":
            continue
        if part == "..":
            cur = os.path.dirname(cur)
            continue
        parent_inside = _is_inside_repo(repo_root, cur)
        cur = os.path.join(cur, part)
        if not os.path.islink(cur):
            continue
        if parent_inside:
            raise ValueError(f"refusing symlink target: {raw}")
        # Permit OS-level ancestor symlinks (such as /tmp -> /private/tmp) above repo_root only.
        resolved = os.path.realpath(cur)
        if not (repo_root == resolved or repo_root.startswith(resolved + os.sep)):
            raise ValueError(f"refusing symlink target: {raw}")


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
    _reject_raw_symlinks(raw, repo_root)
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
    git_bin = shutil.which("git")
    if git_bin is None:
        raise DiscoveryError("git executable not found")
    try:
        proc = subprocess.run(  # nosec B603  # fixed argv list with shell=False and timeout
            [git_bin, "-C", repo_root, "ls-files", "--stage", "-z"],
            check=True,
            capture_output=True,
            timeout=GIT_TIMEOUT_SECONDS,
        )
    except (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as exc:
        detail = ""
        if isinstance(exc, subprocess.CalledProcessError) and exc.stderr:
            detail = exc.stderr.decode("utf-8", errors="replace").strip()
        raise DiscoveryError(
            f"cannot list tracked files in {repo_root}: {detail or exc}"
        ) from exc
    seen: set[str] = set()
    targets: list[tuple[str, str]] = []
    for entry in proc.stdout.split(b"\0"):
        if not entry or b"\t" not in entry:
            continue
        meta, raw_path = entry.split(b"\t", 1)
        if meta.split(b" ", 1)[0] not in REGULAR_GIT_MODES:
            continue
        path = raw_path.decode("utf-8", errors="surrogateescape")
        if path in seen:
            continue
        seen.add(path)
        kind = classify_rel_path(path, repo_root)
        if kind is not None:
            targets.append((kind, path))
    return targets
