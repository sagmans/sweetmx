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
