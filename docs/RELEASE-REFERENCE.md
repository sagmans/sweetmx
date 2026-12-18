# SweetMX Release Reference

Technical reference for code signing, Apple notarization, release scripts,
`RELEASE_INPUTS` fingerprinting, Make variables, and troubleshooting. For the
step-by-step release runbook, see [RELEASE.md](../RELEASE.md).

## Code Signing

| Component | Purpose |
| --- | --- |
| Developer ID Certificate | Identifies the Apple developer for outside-App-Store distribution |
| Hardened Runtime | Required macOS boundary (`--options runtime`) for notarization |
| Secure Timestamp | Records trusted signing time (`--timestamp`) beyond cert expiry |
| Entitlements | `Resources/SweetMX.entitlements`: `app-sandbox` (`false` for hotkeys/AX), `automation.apple-events` (`true` for Finder Trash hand-off) |

Local builds (`make bundle` / `make install`) use `"SweetMX Local Development"`
(or ad-hoc `-`). Release targets (`make sign`, `make check-adhoc`, `make ship`)
require a Developer ID signature and team identifier; `make check-adhoc` exits
with a warning-free notice only when no bundle exists yet.

Verify bundle signature details:

```bash
make check-adhoc
codesign -dv --verbose=2 .build/release/SweetMX.app 2>&1 | grep -E "Signature|Authority|Team"
```

## Notarization

Apple scans both the app archive and the `.dmg`. `scripts/notarize-artifact.sh`
reads `notarytool`'s JSON verdict (`Accepted`, `In Progress`, `Invalid`, or
`Rejected`), fails closed on non-`Accepted` answers, and runs `stapler staple` +
`stapler validate`. Submissions write Apple's JSON answers outside `dist/` to
`.build/packaging/notarize/{app,dmg}.json`.

```bash
make notary-check                                     # 9-point pre-submission check
make check-notarize ID=<submission-uuid>              # Query status and log by UUID
```

| Issue | Cause | Fix |
| --- | --- | --- |
| Stuck `In Progress` | Ad-hoc signed bundle | Re-sign with `make sign`, then `make notarize` |
| Invalid signature / missing timestamp | Missing hardened runtime or timestamp | Ensure `release.mk` uses `--options runtime --timestamp` |
| Credentials error | Missing or revoked keychain profile | Re-store `SweetMX-Notarize` ([RELEASE.md](../RELEASE.md#2-notarization-credentials)) |

## Build and Release Architecture

Build and release targets split across `Makefile` (development, testing, bundle,
local install; sets `.NOTPARALLEL:`) and `release.mk` (signing, notarization,
packaging, cask, `ship`), enforced by `.githooks/pre-commit.d/10-staged-style`:

| Script | Role |
| --- | --- |
| `scripts/bundle-app.sh` | Stages `SweetMX.app` (path guards, `actool` icon catalog, stray-executable guard, `check-release-binary.sh`, local signing) and `--check` (`make bundle-check`); in `RELEASE_INPUTS` |
| `scripts/release-env.sh` | Fail-closed loader/validator for `DEVELOPER_ID` and `TEAM_ID` (no shell `source`/`eval`, rejects symlinks and `.env.example` placeholders); in `RELEASE_INPUTS` |
| `scripts/release-preflight.sh` | Verifies tools, Developer ID cert, `SweetMX-Notarize` profile, git status, unused `v$(VERSION)` tag, app ticket, and Swift toolchain (`make preflight`) |
| `scripts/notary-check.sh` | 9-point Apple compliance verification (`make notary-check`) |
| `scripts/notarize-artifact.sh` | Unified `notarytool submit` + `stapler staple` + `stapler validate` |
| `scripts/package-dmg.sh` | Stages, creates (`diskutil image`), signs, notarizes, and atomically moves `.dmg` |
| `scripts/release-inputs.sh` | Content-hash guard (`record`, `commit`, `current`) invalidating cached tickets on input or signing-identity change |
| `scripts/publish-homebrew-cask.sh` | Checks (`brew style`), renders, verifies downloaded `.dmg` signature/ticket/hash, and pushes to `sagmans/homebrew-tap` |
| `scripts/check-release-binary.sh` | Fails if any `#if DEBUG` control-socket or Scratchpad dogfood symbol/string/framework (`ScreenCaptureKit`) appears in Release |

### Input Fingerprinting and Reuse

`$(ZIP_PATH)` and `$(DMG_PATH)` depend on `$(APP_TICKET)`
(`.build/release/SweetMX.app/Contents/CodeResources`). `make dist` reuses a
notarized bundle only when every input in `RELEASE_INPUTS` (`release.mk`) plus
hashed `TEAM_ID`/`DEVELOPER_ID` match `.build/packaging/release-inputs.sha256`
(signing values are never stored in plaintext). Running `make bundle`,
`make run`, `make install`, `make sign`, or `make notary-check` replaces the
bundle and removes the ticket. Packages stage in
`.build/packaging/package-work/` and move atomically to `.build/packaging/dist/`.

## Configuration Variables

Run `make help` for the complete list of targets in `Makefile` and `release.mk`.

| Variable | Defined In | Default | Description |
| --- | --- | --- | --- |
| `VERSION` | `Makefile` | `Resources/Info.plist` | Release version (override via `VERSION=x.y.z`; bump via `make version-bump V=x.y.z`) |
| `APP_BUNDLE` | `Makefile` | `.build/release/SweetMX.app` | Bundle output path (validated under `.build/*.app`) |
| `RELEASE_ENV_FILE` | `release.mk` | `.env` | Optional git-ignored dotenv fallback (set empty for env/CLI only) |
| `DEVELOPER_ID` | env / `.env` | required for sign/notarize | `"Developer ID Application: Name (TEAM_ID)"` or 40-hex SHA-1 |
| `TEAM_ID` | env / `.env` | required for sign/cask | 10-character Apple Developer Team ID |
| `NOTARIZE_PROFILE` | `release.mk` | `SweetMX-Notarize` | Keychain profile for `notarytool` |
| `NOTARIZE_TIMEOUT` | `release.mk` | `30m` | Wait limit per notarization submission |
| `NOTES` / `NOTES_FILE` | env / CLI | required for `release`/`ship` | Release notes (`NOTES_FILE` takes precedence) |
| `HOMEBREW_TAP` | `release.mk` | `sagmans/tap` | Target Homebrew tap (`HOMEBREW_CASK_TOKEN=sweetmx`) |

## Troubleshooting

- **"damaged and can't be opened" / Gatekeeper blocks app:** check
  `spctl -a -t exec -vv .build/release/SweetMX.app` and re-run `make notarize`.
- **Notarization stuck `In Progress`:** usually ad-hoc signed; run
  `make check-adhoc && make sign && make notarize`.
- **Developer ID certificate not found:** check
  `security find-identity -v -p codesigning` and install from Apple Developer
  Portal.
- **Git tag already exists:** `make preflight` rejects existing local/remote
  `v$(VERSION)`. Bump via `make version-bump V=x.y.z` (or delete an unpublished
  tag with `git tag -d vX.Y.Z && git push origin --delete vX.Y.Z`).
- **Homebrew fails `"released image differs"` or serves old version:** delete
  the stale local `.dmg` in `.build/packaging/dist/` and run
  `make cask VERSION=x.y.z`.
- **GitHub release already exists:** delete the unpublished release/tag
  (`gh release delete vX.Y.Z --yes && git push origin --delete vX.Y.Z`) before
  retrying.

Release notes and version history live in [CHANGELOG.md](../CHANGELOG.md).
