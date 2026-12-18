# Entry point for scripts/check-comments.sh running under isolated Python >=3.11 (-I).
# Verifies sibling module integrity without following symlinks before importing comment_check.

from __future__ import annotations

import os
import stat
import sys

PACKAGE_NAME = "comment_check"
PACKAGE_MODULES = (
    "__init__.py",
    "paths.py",
    "swift_lexer.py",
    "swift_checks.py",
    "shell_checks.py",
)


def _verify_and_enable_package() -> str:
    script_path = os.path.realpath(__file__)
    script_dir = os.path.dirname(script_path)
    pkg_dir = os.path.join(script_dir, PACKAGE_NAME)
    if os.path.islink(pkg_dir) or not os.path.isdir(pkg_dir):
        raise RuntimeError(f"missing or symlinked package directory: {pkg_dir}")
    for entry in os.listdir(pkg_dir):
        full = os.path.join(pkg_dir, entry)
        if entry.endswith(".py") and os.path.islink(full):
            raise RuntimeError(f"refusing symlinked module: {full}")
    for name in PACKAGE_MODULES:
        mod_path = os.path.join(pkg_dir, name)
        st = os.lstat(mod_path)
        if not stat.S_ISREG(st.st_mode) or st.st_size == 0:
            raise RuntimeError(f"missing, empty, or symlinked module: {mod_path}")
    # Safe to append only after verifying script_dir/comment_check contains regular local modules.
    if script_dir not in sys.path:
        sys.path.insert(0, script_dir)
    return os.path.realpath(os.path.join(script_dir, os.pardir))


def _run_filter(repo_root: str, classify_rel_path) -> int:
    data = sys.stdin.buffer.read()
    for raw in data.split(b"\0"):
        if not raw:
            continue
        path = raw.decode("utf-8", errors="surrogateescape")
        if classify_rel_path(path, repo_root) is not None:
            sys.stdout.buffer.write(raw + b"\0")
    return 0


def _resolve_targets(
    args: list[str],
    repo_root: str,
    classify_rel_path,
    normalize_explicit_path,
    discover_tracked_targets,
    discovery_error,
) -> list[tuple[str, str]] | None:
    if not args:
        try:
            targets = discover_tracked_targets(repo_root)
        except discovery_error as exc:
            print(f"check-comments: {exc}", file=sys.stderr)
            return None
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
    try:
        repo_root = _verify_and_enable_package()
    except (OSError, RuntimeError) as exc:
        print(f"check-comments: {exc}", file=sys.stderr)
        return 1
    from comment_check.paths import (
        DiscoveryError,
        classify_rel_path,
        discover_tracked_targets,
        normalize_explicit_path,
    )
    from comment_check.shell_checks import check_shell
    from comment_check.swift_checks import check_swift

    if argv and argv[0] == "--filter":
        if len(argv) != 1:
            print(
                "check-comments: --filter accepts no extra arguments", file=sys.stderr
            )
            return 2
        return _run_filter(repo_root, classify_rel_path)
    if argv and argv[0] == "--":
        argv = argv[1:]
    elif argv and argv[0].startswith("-"):
        print(f"check-comments: unknown option: {argv[0]}", file=sys.stderr)
        return 2
    targets = _resolve_targets(
        argv,
        repo_root,
        classify_rel_path,
        normalize_explicit_path,
        discover_tracked_targets,
        DiscoveryError,
    )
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
