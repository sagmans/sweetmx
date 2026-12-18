# SweetMX Release Guide

Step-by-step release runbook for SweetMX: one-time machine setup, `make ship`,
manual step-by-step releases, and Homebrew cask publishing. For signing
mechanics, scripts, `RELEASE_INPUTS` fingerprinting, Make variables, and
troubleshooting, see [docs/RELEASE-REFERENCE.md](docs/RELEASE-REFERENCE.md).

## Overview

```text
make ship:
  check-release-notes -> clean -> preflight -> test -> notarize (bundle + sign
  + staple) -> dist (.zip + notarized .dmg) -> tag-push -> GitHub release -> cask
```

## Quick Start

```bash
make ship VERSION=1.2.0 NOTES="Bug fixes and performance improvements"
```

`make ship` runs the full pipeline:

1. Validate `NOTES` or `NOTES_FILE` (`check-release-notes`)
2. Remove build artifacts (`make clean`)
3. Run 6-point pre-flight checks (`make preflight`)
4. Run Python policy, Swift tests, and window manager scenarios (`make test`)
5. Build, bundle, Developer ID sign, Apple-notarize, and staple `SweetMX.app`
   (`make notarize`)
6. Package `.zip` and signed, notarized `.dmg` in `.build/packaging/dist/`
   (`make dist`)
7. Create/push signed tag `v$(VERSION)`, create the GitHub release, and publish
   the Homebrew cask (`make release`)

Apple notarization runs twice (app archive, then `.dmg`), each bounded at 30
minutes.

## Prerequisites

### Required Tools

| Tool | Purpose | Install |
| --- | --- | --- |
| Xcode 26 or later (full app) | Swift compiler, `codesign`, `actool` | App Store |
| `gh` | GitHub CLI for release uploads | `brew install gh` |
| `jq` | Parses Apple's notarization JSON answer | `brew install jq` |
| `timeout` | Bounds network and packaging steps | `brew install coreutils` |
| Developer ID cert | Distribution code signing | Apple Developer Portal |

Select full Xcode once installed:

```bash
xcode-select -s /Applications/Xcode.app
```

### One-Time Setup

#### 1. Developer ID Certificate

Verify an installed **Developer ID Application** identity:

```bash
security find-identity -v -p codesigning | grep "Developer ID"
```

If missing, create and download a **Developer ID Application** certificate from
the [Apple Developer Portal](https://developer.apple.com/account/resources/certificates)
and install it in your login keychain.

#### 2. Notarization Credentials

Releases use the `SweetMX-Notarize` keychain profile with an App Store Connect
API key (Developer role):

1. Open [App Store Connect API keys](https://appstoreconnect.apple.com/access/integrations/api)
   under **Team Keys**, create a **Developer** key, download the `.p8` file,
   and note the Key ID and Issuer ID.
2. Store credentials in your login keychain and verify:

   ```bash
   xcrun notarytool store-credentials "SweetMX-Notarize" \
       --key "/path/to/AuthKey_YOUR_KEY_ID.p8" \
       --key-id "YOUR_KEY_ID" \
       --issuer "YOUR_ISSUER_ID"
   xcrun notarytool history --keychain-profile "SweetMX-Notarize"
   ```

3. Move the `.p8` file to a password manager and delete it from disk. Never
   commit `.p8` keys.

#### 3. Release Signing Environment

Signing, notarization, and cask publication read `DEVELOPER_ID` and `TEAM_ID`
from the environment, falling back to a git-ignored `.env` (parsed safely by
`scripts/release-env.sh` without shell evaluation):

```bash
cp .env.example .env
chmod 600 .env
```

Set your exact identity string (or 40-hex SHA-1) and 10-character Team ID in
`.env`, or export them in your shell / Make CLI invocation. Never commit `.env`.

#### 4. GitHub CLI Authentication

```bash
gh auth login
```

## Step-by-Step Manual Release

Use manual checkpoints when you do not want one uninterrupted `make ship` run.
Keep editors closed and avoid `make run` or `make install` between steps 4 and
6 so the stapled bundle and `RELEASE_INPUTS` stamp stay valid.

### 1. Bump Version and Run Pre-Flight Checks

```bash
make version-bump V=1.2.0
git add Resources/Info.plist
git commit -s -S -m "chore: bump version to 1.2.0"
make preflight
```

### 2. Run Tests

```bash
make test
```

### 3. Check Notarization Readiness (Optional)

```bash
make notary-check
```

Runs the 9-point signing check (`scripts/notary-check.sh`) before submitting to
Apple.

### 4. Notarize the App

```bash
make notarize
```

Builds, signs, submits to Apple, staples/validates the ticket, and commits the
`RELEASE_INPUTS` stamp. On timeout, query `make check-notarize ID=<uuid>`.

### 5. Package `.zip` and `.dmg`

```bash
make dist
```

Reuses the stapled app when `RELEASE_INPUTS` are unchanged, creates the `.zip`,
and builds, signs, notarizes, and staples the `.dmg` into
`.build/packaging/dist/`.

### 6. Tag, Upload, and Publish the Cask

```bash
make release NOTES="Your release notes"
# or:
make release NOTES_FILE=CHANGELOG.md
```

Do not run `make tag-push` separately. Keep custom `NOTES_FILE` paths outside
directories removed by `make clean` (`.build/`, `build/`, `DerivedData/`,
`.swiftpm/`). When both are passed, `NOTES_FILE` wins; escape literal `$` in
inline `NOTES` as `$$`.

## Homebrew Cask

Users install from [sagmans/homebrew-tap](https://github.com/sagmans/homebrew-tap)
(`Casks/sweetmx.rb`) via `brew install --cask sagmans/tap/sweetmx`.

`make ship` and `make release` run `make cask` (`scripts/publish-homebrew-cask.sh`),
which downloads the GitHub `.dmg`, verifies its Developer ID signature, ticket,
and checksum against any local build, renders `packaging/homebrew/sweetmx.rb.template`,
and signs, commits, and pushes to the tap (requires SSH access via `ssh-agent`
and a Git signing key).

To retry cask publishing alone after an upload:

```bash
make cask VERSION=1.2.0
```

Edit `packaging/homebrew/sweetmx.rb.template` (never the tap copy directly) and
add new persistent user data paths to `zap trash:` while keeping `brew uninstall`
non-destructive. Validate before and after publishing:

```bash
make cask-check
make cask-render VERSION=1.2.0
```

After release, verify the published cask:

```bash
brew update && brew install --cask sagmans/tap/sweetmx
brew style --cask sagmans/tap/sweetmx
brew audit --cask --strict sagmans/tap/sweetmx
brew uninstall --cask sweetmx
```

## Release Checklist

- [ ] Working tree clean, `Resources/Info.plist` bumped, `CHANGELOG.md` updated
- [ ] `make preflight` and `make test` pass
- [ ] App and `.dmg` signed with Developer ID (`--options runtime --timestamp`),
  notarized, and stapled in `.build/packaging/dist/`
- [ ] Signed tag pushed, GitHub release assets uploaded, Homebrew cask pushed
- [ ] Downloaded artifact opens without Gatekeeper warnings and
  `brew install --cask sagmans/tap/sweetmx` installs the new version
