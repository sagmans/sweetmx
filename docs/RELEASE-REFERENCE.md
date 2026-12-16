# SweetMX Release Reference

Deep-dive reference for SweetMX code signing, Apple notarization, build and
release scripts, Make targets, configuration variables, and troubleshooting.
For the step-by-step release runbook, see [RELEASE.md](../RELEASE.md).

## Contents

- [Code Signing Deep Dive](#code-signing-deep-dive)
- [Notarization Deep Dive](#notarization-deep-dive)
- [Build and Release Architecture](#build-and-release-architecture)
- [Makefile and `release.mk` Targets](#makefile-and-releasemk-targets)
- [Configuration Variables](#configuration-variables)
- [Troubleshooting](#troubleshooting)
- [Version History](#version-history)

---

## Code Signing Deep Dive

### Signing Components

| Component | Purpose |
| --- | --- |
| Developer ID Certificate | Identifies the registered Apple developer for distribution outside the App Store |
| Hardened Runtime | Required macOS security boundary (`--options runtime`) for Apple notarization |
| Secure Timestamp | Proves signing time (`--timestamp`) so signatures stay valid after cert expiry |
| Entitlements | XML plist (`Resources/SweetMX.entitlements`) declaring required capabilities |

### Ad-Hoc vs Developer ID Signing

Local builds (`make bundle` / `make install`) use the self-signed `"SweetMX
Local Development"` identity (or ad-hoc `-` with a warning). Distribution
builds (`make sign` / `make ship`) require Developer ID:

| Property | Local / Ad-Hoc (Not Distributable) | Developer ID (Required for Release) |
| --- | --- | --- |
| Signature | `Signature=adhoc` or self-signed | `Authority=Developer ID Application: ...` |
| Team ID | `not set` | `TeamIdentifier=<TEAM_ID>` |
| Gatekeeper & Notarization | Blocked; cannot notarize | Approved after notarization |

Check the current bundle signature:

```bash
make check-adhoc
codesign -dv --verbose=2 .build/release/SweetMX.app 2>&1 | grep -E "Signature|Authority|Team"
```

### Entitlements

`Resources/SweetMX.entitlements` declares:

| Entitlement | Value | Purpose |
| --- | --- | --- |
| `com.apple.security.app-sandbox` | `false` | Required for global hotkeys and Accessibility APIs |
| `com.apple.security.automation.apple-events` | `true` | Sends structured Apple Events for Finder uninstall hand-off |

---

## Notarization Deep Dive

Apple scans both the app archive and the final disk image for malware and
issues a notarization ticket stapled onto each artifact.

### Status Values

| Status | Meaning |
| --- | --- |
| `In Progress` | Apple is still scanning (typically 5–15 minutes) |
| `Accepted` | Approved; `scripts/notarize-artifact.sh` staples and validates the ticket |
| `Invalid` | Rejected for signing/packaging issues; inspect the log via submission ID |
| `Rejected` | Malware or policy violation |

### Readiness Check and Status Inspection

```bash
# Run the 9-point Apple compliance check (scripts/notary-check.sh)
make notary-check

# Inspect a submission by UUID
make check-notarize ID=b9976e01-0b7d-4f0a-9a61-79d65ef0731a

# Fetch raw notarization log directly
xcrun notarytool log <ID> --keychain-profile "SweetMX-Notarize"
```

Each submission records Apple's JSON answer in `.build/packaging/notarize/`
(`app.json` for the app, `dmg.json` for the disk image) outside `dist/`.

### Common Notarization Issues

| Issue | Cause | Fix |
| --- | --- | --- |
| Stuck `In Progress` | Ad-hoc signed bundle | Run `make sign` with Developer ID, then `make notarize` |
| Invalid signature | Hardened runtime missing | Ensure `--options runtime` is active in `release.mk` |
| Missing timestamp | Secure timestamp missing | Ensure `--timestamp` is active in `release.mk` |
| Credentials error | Missing or revoked keychain profile | Re-store `SweetMX-Notarize` (see [RELEASE.md](../RELEASE.md)) |

---

## Build and Release Architecture

Build definitions are split across two Make files (both pinned by
`.githooks/pre-commit.d/10-staged-style`) plus standalone `shellcheck`- and
`shfmt`-linted scripts:

| File | Responsibility |
| --- | --- |
| `Makefile` | Development, test, lint, benchmark, local install, and bundle targets; sets `.NOTPARALLEL:` and includes `release.mk` |
| `release.mk` | Release configuration variables, Developer ID signing, notarization, `.zip`/`.dmg` packaging, Homebrew cask, and `ship` |
| `scripts/bundle-app.sh` | Builds and seals `SweetMX.app` (path guards, icon catalog compile, stray-executable guard, release-binary check, local signing) and implements `--check` for `make bundle-check`; included in `RELEASE_INPUTS` |
| `scripts/notary-check.sh` | 9-point Apple notarization readiness verification (`make notary-check`) |
| `scripts/release-env.sh` | Fail-closed loader and validator for `DEVELOPER_ID` and `TEAM_ID` (sourced by release scripts, with CLI `get` for `make sign`); included in `RELEASE_INPUTS` |
| `scripts/release-preflight.sh` | 6-point git status, remote tag, tool, cert, profile, app-ticket, and Swift verification (`make preflight`) |
| `scripts/notarize-artifact.sh` | Unified fail-closed `notarytool submit` + `stapler staple` + `stapler validate` flow for both app and `.dmg` |
| `scripts/package-dmg.sh` | Stages, creates (`diskutil image`), signs, notarizes, and atomically moves the release `.dmg` |
| `scripts/release-inputs.sh` | Content-hash fingerprint (`record`, `commit`, `current`) invalidating cached tickets whenever any `RELEASE_INPUTS` file or signing identity changes |
| `scripts/publish-homebrew-cask.sh` | Renders, `brew style`-checks, verifies against GitHub release `.dmg`, and publishes the cask |
| `scripts/check-release-binary.sh` | Proves zero `#if DEBUG` control-socket or Scratchpad dogfood symbols/strings ship in Release |

### Input Fingerprinting and Reuse

`$(ZIP_PATH)` and `$(DMG_PATH)` are real file targets depending on
`$(APP_TICKET)`. Packaging reuses an existing notarized bundle only when every
file in `RELEASE_INPUTS` (`Makefile`, `release.mk`, `scripts/release-env.sh`,
`scripts/bundle-app.sh`, `Package.swift`, `Package.resolved`, `Sources`,
`Resources`, `scripts/icons`) and the resolved `TEAM_ID`/`DEVELOPER_ID` hash
match `.build/packaging/release-inputs.sha256` (signing identifiers are hashed
only, never stored in plaintext). Running `make bundle`, `make run`,
`make install`, `make sign`, or `make notary-check` rebuilds the bundle and
removes the ticket, so the next package target notarizes again. Packages are
staged in `.build/packaging/package-work/` and moved into
`.build/packaging/dist/` only when complete.

---

## Makefile and `release.mk` Targets

```bash
# Development & Packaging (Makefile)
make build              # Build release binary
make test               # Python policy + Swift tests + window manager scenarios
make bundle             # Build and verify SweetMX.app (scripts/bundle-app.sh)
make bundle-check       # Verify SweetMX.app holds only SweetMX executable
make release-check      # Prove release binary excludes all #if DEBUG code
make run | stop | logs  # Run, stop, or stream unified logs for SweetMX
make version-bump V=x.y.z  # Bump Info.plist and print signed commit command (git commit -s -S)
make clean              # Remove all build artifacts

# Signing, Notarization & Release (release.mk)
make check-cert         # Verify Developer ID certificate in Keychain
make check-adhoc        # Fail if bundle is ad-hoc or non-Developer-ID signed
make check-notarize-creds  # Verify SweetMX-Notarize profile with Apple
make sign               # Sign executable and bundle with Developer ID + runtime
make verify-sign        # Display codesign details and Gatekeeper assessment
make notary-check       # Run 9-point notarization readiness check
make notarize           # Record inputs, sign, notarize app, staple ticket
make check-notarize ID=xxx  # Query notarization status and log by ID
make zip | dmg | dist   # Create .zip, signed/notarized .dmg, or both
make preflight          # Run all pre-release tool, cert, cred, and tag checks
make tag | tag-push     # Create (and push) signed annotated tag v$(VERSION)
make release            # Validate notes, dist, tag-push, GitHub release, cask
make cask | cask-render | cask-check  # Publish, preview, or brew-style the cask
make ship               # Full clean -> preflight -> test -> notarize -> release
```

---

## Configuration Variables

| Variable | Defined In | Default | Description |
| --- | --- | --- | --- |
| `VERSION` | `Makefile` | from `Resources/Info.plist` | Release version (override with `VERSION=x.y.z`) |
| `APP_BUNDLE` | `Makefile` | `.build/release/SweetMX.app` | Target app bundle path (must stay under `.build/*.app`) |
| `RELEASE_ENV_FILE` | `release.mk` | `.env` | Optional git-ignored dotenv fallback (set empty to require env/CLI only) |
| `DEVELOPER_ID` | env / `.env` | required for signing | Distribution signing identity (e.g. `Developer ID Application: Name (TEAM_ID)`) |
| `TEAM_ID` | env / `.env` | required for signing/cask | 10-character Apple Developer Team ID |
| `NOTARIZE_PROFILE` | `release.mk` | `SweetMX-Notarize` | `notarytool` keychain profile |
| `NOTARIZE_TIMEOUT` | `release.mk` | `30m` | Wait limit per notarization submission |
| `NOTES` / `NOTES_FILE` | env / CLI | required for `release`/`ship` | Release notes (`NOTES_FILE` wins if both given) |
| `HOMEBREW_TAP` | `release.mk` | `sagmans/tap` | Target Homebrew tap |

```bash
# Examples
make ship VERSION=2.0.0 NOTES="Major release"
make ship VERSION=1.2.0 NOTES_FILE=CHANGELOG.md
make check-notarize ID=abc123-def456
```

---

## Troubleshooting

### "damaged and can't be opened"

The app was not notarized or its ticket was not stapled. Check Gatekeeper and
re-notarize:

```bash
spctl -a -t exec -vv .build/release/SweetMX.app
make notarize
```

### Notarization Stuck `In Progress`

Usually caused by an ad-hoc signature. Verify and re-sign with Developer ID:

```bash
make check-adhoc
make sign && make notarize
```

### Developer ID Certificate Not Found

Inspect installed signing identities and install the Developer ID certificate
from the Apple Developer Portal if absent:

```bash
security find-identity -v -p codesigning
```

### Gatekeeper Blocks App

Confirm Gatekeeper reports `accepted` and `Notarized Developer ID`:

```bash
spctl -a -t exec -vv .build/release/SweetMX.app
```

### Git Tag Already Exists

`make preflight` stops when `v$(VERSION)` exists locally or on `origin`. Bump
the version with `make version-bump V=x.y.z`. Delete a tag only if its release
was never published:

```bash
git tag -d v1.2.0
git push origin --delete v1.2.0
```

### Homebrew Still Installs the Old Version

Re-publish the cask for the released version. If it reports `"released image
differs"`, remove the stale local `.dmg` in `.build/packaging/dist/` first:

```bash
make cask VERSION=1.2.0
```

### GitHub Release Already Exists

Delete the unpublished draft/release (and tag if needed) before retrying:

```bash
gh release delete v1.2.0 --yes
git push origin --delete v1.2.0
```

---

## Version History

| Version | Date | Notes |
| --- | --- | --- |
| 1.1.0 | 2026-01-15 | Code signing and notarization support |
| 1.0.0 | 2026-01-15 | Initial release |
