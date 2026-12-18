# Contributing to SweetMX

Thank you for your interest. This guide explains how to report issues, build
SweetMX, and satisfy collaborator checks.

## How to contribute

Everyone may open issues. Only project collaborators can push or open pull
requests; pull requests from external accounts are blocked.

- **Bug report:** include your macOS version, SweetMX version, and minimal
  reproduction steps.
- **Feature request:** describe the problem and proposed behavior.
- **Security issue:** never open a public issue; follow
  [SECURITY.md](SECURITY.md).

You may fork and modify SweetMX under the [MIT License](LICENSE).

## Build and test

SweetMX requires **macOS 26 or later**, **Swift 6.2 or later**, and full
**Xcode 26 or later** for bundle icon compilation (`make bundle`, `make install`,
`make icons`).

```bash
make build
make test
```

For local app installation and signing, see **Local Install** in
[README.md](README.md).

## Collaborator rules

### Hooks

SweetMX has no hosted CI. The tracked hooks in `.githooks/` are the only gate;
enable them once per clone with `make hooks` (warns on missing scanners) and
never bypass them with `--no-verify`. Hooks enforce secrets, formatting,
linting, commit rules, dependency/SAST/duplication/complexity checks, build,
`make test`, `make release-check`, and `make benchmark`
([docs/PERFORMANCE.md](docs/PERFORMANCE.md)).

See [AGENTS.md](AGENTS.md#git-hooks--tool-pins) for the full gate contract and
required tool pins.

### Comments

Comments explain **why** (purpose, invariants, ownership, failure modes, and
macOS/tooling constraints), never **what** the code already states. Update or
remove affected comments in the same commit as code changes so documentation
does not go stale.

- **Swift:** lead every file with a concise `//` purpose header before imports;
  use DocC `///` on types, methods, properties, and enum cases; include
  `- Parameter`, `- Returns`, or `- Throws` only when they carry non-obvious
  constraints, units, or failure semantics, keeping parameter names synced with
  the signature.
- **Shell and Make:** lead every script under `scripts/`,
  `.githooks/pre-commit.d/`, and `.githooks/pre-push.d/` (except
  `scripts/setup-hooks`) with a purpose header covering intent,
  environment/trust assumptions, and exit codes; use `#` inline for non-obvious
  flags, traps, security checks, and target dependencies.
- **No boilerplate or tool banners:** keep comments free of author/date headers,
  dead commented-out code, and attribution trailers or generation icons.

Run `make check-comments` locally (`scripts/check-comments.sh` wrapping
`scripts/check_comments.py` and `scripts/comment_check/`, covering
`Package.swift`, `Sources/`, `Tests/` outside `__Snapshots__/`, `scripts/`
including `scripts/wm-live/probe.swift`, and repo hook scripts); `pre-commit`
(`10-staged-style`) checks staged files in one snapshot (rescanning all tracked
files whenever the checker changes), and `pre-push` checks the full repository
tree alongside SwiftLint's `comment_spacing`, `local_doc_comment`, and
`orphaned_doc_comment` rules (the checker intentionally overlaps
`orphaned_doc_comment` to guarantee EOF, `}`, `#endif`, and blank-line edge
cases fail closed).

### Commits

Follow [.githooks/GIT_CONVENTION.md](.githooks/GIT_CONVENTION.md):

- Use a Conventional Commits subject (for example, `fix(clipboard): keep image
  clips after restart`).
- Write a body explaining **why** the change exists.
- Sign off (DCO) and cryptographically sign every commit with GPG or SSH:

  ```bash
  git commit -s -S
  ```

  SSH signing requires `gpg.ssh.allowedSignersFile` so `pre-push` can verify
  signatures. Keep each commit atomic, building, and passing tests, and rebase
  onto `main` before pushing.
