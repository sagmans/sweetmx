# SweetMX Release Guide

This runbook covers the end-to-end release procedure for SweetMX: one-time
machine setup, the automated `make ship` pipeline, manual step-by-step release,
and Homebrew cask updates.

For code signing and notarization internals, build/release scripts, Make target
and variable tables, and troubleshooting, see
[docs/RELEASE-REFERENCE.md](docs/RELEASE-REFERENCE.md).

## Overview

```text
make ship:
  check-release-notes -> clean -> preflight -> test -> build -> bundle -> sign
  -> notarize -> dist (.zip + notarized .dmg) -> tag-push -> GitHub release -> cask
```

---

## Quick Start

### One-Command Release

```bash
make ship VERSION=1.2.0 NOTES="Bug fixes and performance improvements"
```

This runs the complete pipeline:

1. Verify release notes are provided (`NOTES` or `NOTES_FILE`)
2. Clean all build artifacts (`make clean`)
3. Run pre-flight checks (`make preflight`)
4. Execute full test suite and window manager scenarios (`make test`)
5. Compile the release binary and package `SweetMX.app` (`scripts/bundle-app.sh`)
6. Sign with Developer ID and hardened runtime (`make sign`)
7. Submit the app to Apple notarization and staple its ticket (`make notarize`)
8. Create `.zip` and signed, notarized, stapled `.dmg` packages (`make dist`)
9. Create and push the signed git tag (`make tag-push`)
10. Create the GitHub release and upload both artifacts (`_gh-release`)
11. Publish the Homebrew cask to `sagmans/homebrew-tap` (`make cask`)

The pipeline waits for Apple twice: once for the app and once for the disk
image (each wait is capped at 30 minutes).

---

## Prerequisites

### Required Tools

| Tool | Purpose | Install |
| --- | --- | --- |
| Xcode 26 or later (full app) | Swift compiler, `codesign`, `actool` | App Store |
| `gh` | GitHub CLI for release uploads | `brew install gh` |
| `jq` | Parses Apple's notarization JSON answer | `brew install jq` |
| `timeout` | Bounds network and packaging steps | macOS 27, or `brew install coreutils` |
| Developer ID cert | Code signing for distribution | Apple Developer Portal |

Select full Xcode after installation:

```bash
xcode-select -s /Applications/Xcode.app
```

### One-Time Setup

#### 1. Developer ID Certificate

```bash
security find-identity -v -p codesigning | grep "Developer ID"
```

Expected output:

```text
A4B489BB... "Developer ID Application: Your Name (TEAM_ID)"
```

If missing, create a **Developer ID Application** certificate in the
[Apple Developer Portal](https://developer.apple.com/account/resources/certificates),
download it, and double-click to install it in your Keychain.

#### 2. Notarization Credentials

Releases use the `SweetMX-Notarize` keychain profile holding an App Store
Connect API key (scoped to the Developer role and revocable independently of
your Apple ID):

1. Open [App Store Connect API keys](https://appstoreconnect.apple.com/access/integrations/api)
   and select **Team Keys**.
2. Generate a key with **Developer** access and download the `.p8` file (one
   download only); record the Key ID and Issuer ID.
3. Store the credentials in your login keychain:

   ```bash
   xcrun notarytool store-credentials "SweetMX-Notarize" \
       --key "/path/to/AuthKey_YOUR_KEY_ID.p8" \
       --key-id "YOUR_KEY_ID" \
       --issuer "YOUR_ISSUER_ID"
   ```

4. Verify the stored profile:

   ```bash
   xcrun notarytool history --keychain-profile "SweetMX-Notarize"
   ```

5. Archive the `.p8` file in your password manager and delete it from disk.
   Never commit a `.p8` file to the repository.

#### 3. Release Signing Environment

Signing, notarization, and Homebrew cask publication read `DEVELOPER_ID` and
`TEAM_ID` from your environment, falling back to a git-ignored `.env` file in
the repository root (parsed safely by `scripts/release-env.sh` without shell
evaluation):

```bash
cp .env.example .env
chmod 600 .env
```

Edit `.env` with the exact signing identity and 10-character Team ID from step
1, or export `DEVELOPER_ID` and `TEAM_ID` in your shell or CI workflow (exported
variables and Make CLI overrides take precedence over `.env`). Never commit
`.env`.

#### 4. GitHub CLI Authentication

```bash
gh auth login
```

---

## Step-by-Step Manual Release

Use this sequence when you want manual checkpoints instead of `make ship`. A
manual release submits each artifact to Apple once (app in step 4, disk image
in step 5). Repeating a step with unchanged `RELEASE_INPUTS` reuses the stapled
ticket and sends nothing again. Close editors and avoid `make run` or
`make install` between steps 4 and 6 so inputs and the stapled bundle stay
unchanged.

### 1. Bump Version and Run Pre-Flight Checks

```bash
make version-bump V=1.2.0
git add Resources/Info.plist
git commit -s -S -m "chore: bump version to 1.2.0"
make preflight
```

`make preflight` (backed by `scripts/release-preflight.sh`) stops immediately
on a missing release tool, missing certificate, invalid notarization profile,
or an existing local/remote tag for `v$(VERSION)`.

### 2. Run Tests

```bash
make test
```

### 3. Build, Sign, and Check Readiness (Optional)

```bash
make notary-check
```

`make notary-check` builds, signs with Developer ID, and runs the 9-point
Apple readiness check (`scripts/notary-check.sh`) before submitting to Apple.
Step 4 rebuilds and signs again automatically.

### 4. Notarize the App

```bash
make notarize
```

Submits the app, waits for Apple's verdict, staples and validates the ticket,
and commits the `RELEASE_INPUTS` fingerprint stamp. On timeout, inspect status
with `make check-notarize ID=<submission-id>`.

### 5. Package `.zip` and `.dmg`

```bash
make dist
```

Reuses the stapled app from step 4 to create the `.zip` and signs, notarizes,
and staples the `.dmg` into `.build/packaging/dist/`.

### 6. Tag, Upload, and Publish the Cask

```bash
make release NOTES="Your release notes"
# or:
make release NOTES_FILE=RELEASE_NOTES.md
```

`make release` validates notes, creates and pushes the signed tag, uploads the
`.zip` and `.dmg` to GitHub, and runs `make cask`. Do not run `make tag-push`
beforehand. Keep `NOTES_FILE` outside directories removed by `make clean`
(`.build/`, `build/`, `DerivedData/`, `.swiftpm/`). If both `NOTES` and
`NOTES_FILE` are given, `NOTES_FILE` wins; escape literal `$` in inline
`NOTES` as `$$`.

---

## Homebrew Cask

Users install SweetMX via `brew install --cask sagmans/tap/sweetmx` from
[sagmans/homebrew-tap](https://github.com/sagmans/homebrew-tap)
(`Casks/sweetmx.rb`).

### Automated Publishing

`make ship` and `make release` finish with `make cask`, which runs
`scripts/publish-homebrew-cask.sh` to:

1. Download the released `.dmg` from GitHub.
2. Verify its Developer ID signature and stapled notarization ticket.
3. Compute its SHA-256 (matching `.build/packaging/dist/` if present locally).
4. Render `packaging/homebrew/sweetmx.rb.template` with version and checksum.
5. Sign, commit, and push the update to the tap (requires SSH push access in
   `ssh-agent` and a local signing key).

If publishing fails after the GitHub release exists, re-run safely:

```bash
make cask VERSION=1.2.0
```

### Editing and Verifying the Cask

Edit `packaging/homebrew/sweetmx.rb.template` (never the tap copy directly) and
verify before pushing:

```bash
make cask-check
make cask-render VERSION=1.2.0
```

Whenever SweetMX stores data in a new path, add it to the template's `zap`
stanza while keeping plain `brew uninstall` non-destructive. After publishing,
validate the tap formula:

```bash
brew update
brew install --cask sagmans/tap/sweetmx
brew style --cask sagmans/tap/sweetmx
brew audit --cask --strict sagmans/tap/sweetmx
brew uninstall --cask sweetmx
```

---

## Release Checklist

```text
Pre-Release:
[ ] Working tree clean (git status) and version bumped in Resources/Info.plist
[ ] CHANGELOG updated and full tests pass (make test)

Signing & Notarization:
[ ] Developer ID certificate valid and notarization profile verified
[ ] App signed with hardened runtime + secure timestamp (not ad-hoc)
[ ] App submitted, Accepted, and ticket stapled
[ ] Disk image signed, submitted, Accepted, and ticket stapled

Packaging & Publication:
[ ] .zip and .dmg created in .build/packaging/dist/
[ ] Signed git tag created and pushed; GitHub release assets uploaded
[ ] Homebrew cask published to sagmans/homebrew-tap

Post-Release:
[ ] Downloaded artifact opens on macOS without Gatekeeper warnings
[ ] `brew install --cask sagmans/tap/sweetmx` installs the new version
```
