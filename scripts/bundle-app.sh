#!/usr/bin/env bash
# Builds and seals the local SweetMX.app bundle, or verifies an existing bundle
# with --check. The Makefile targets `bundle` and `bundle-check` both call this
# script so packaging guards, release-binary verification, and local signing
# stay in one shellcheck- and shfmt-linted file.
#
# Usage:
#   scripts/bundle-app.sh --check <app-bundle> <app-name>
#   APP_NAME=... BUILD_DIR=... APP_BUNDLE=... ENTITLEMENTS=... \
#     ICON_BINARY=... ICON_TIMEOUT=... ICON_KILL_AFTER=... \
#     LOCAL_SIGNING_NAME=... LOCAL_SIGNING_SETUP=... \
#     [LOCAL_SIGNING_IDENTITY=...] scripts/bundle-app.sh
#
# Environment: expects Xcode (for actool icon compilation), codesign, and timeout;
# validates APP_BUNDLE is a relative .build/*.app path before any removal.
# Exit: 0 on valid bundle/check; 1 on guard, icon, release-check, or signing failure; 2 on usage error.
set -euo pipefail

# Refuse `rm -rf` on anything outside a relative `.build/...*.app` path.
readonly BUNDLE_PATH_REGEX='^\.build/.+\.app$'
# Development tools that must never ship; the bundle guard refuses them by name.
readonly WM_DEV_TOOLS=(wm-sim wmctl wm-windows)
# Menu bar status item artwork; both resolutions ship for crisp Retina display.
readonly MENU_BAR_ICONS=(
	Resources/MenuBarIconTemplate.png
	Resources/MenuBarIconTemplate@2x.png
)
readonly INFO_PLIST='Resources/Info.plist'
readonly APP_ICON_ICNS='Resources/AppIcon.icns'
readonly ICON_CATALOG_REL='.build/app-icon'
readonly ICON_CATALOG_NAME='Assets.car'
# `-` is codesign's sentinel for ad-hoc signing when no local identity exists.
readonly ADHOC_SIGNING_IDENTITY='-'

readonly GREEN=$'\033[0;32m'
readonly YELLOW=$'\033[0;33m'
readonly BLUE=$'\033[0;34m'
readonly NC=$'\033[0m'

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
readonly CHECK_RELEASE_SCRIPT="$script_dir/check-release-binary.sh"

# Judges a bundle by one deny-by-default rule: it must hold the app executable
# and no other executable or development tool in any folder.
bundle_guard() {
	local app_bundle="$1" app_name="$2"
	local app_exec="$app_bundle/Contents/MacOS/$app_name"
	if [ ! -x "$app_exec" ]; then
		printf 'error: %s has no %s executable\n' "$app_bundle" "$app_name" >&2
		return 1
	fi

	local find_args=("$app_bundle" '!' -type d '(' -perm -u+x -o -perm -g+x -o -perm -o+x)
	local tool
	for tool in "${WM_DEV_TOOLS[@]}"; do
		find_args+=(-o -name "$tool")
	done
	find_args+=(')' '!' -path "$app_exec")

	local strays
	strays="$(find "${find_args[@]}")" || return 1
	if [ -n "$strays" ]; then
		printf 'error: %s may hold one program, %s; found:\n%s\n' "$app_bundle" "$app_name" "$strays" >&2
		return 1
	fi
}

# Refuses an unsafe bundle path before any removal runs so a misconfigured
# BUILD_DIR or APP_BUNDLE can never delete outside `.build/*.app`.
validate_bundle_path() {
	local app_bundle="$1"
	if [[ "$app_bundle" == *..* || "$app_bundle" == *$'\n'* ]]; then
		printf 'error: APP_BUNDLE "%s" contains '\''..'\'' or a newline; refusing to remove it\n' "$app_bundle" >&2
		exit 1
	fi
	if [[ ! "$app_bundle" =~ $BUNDLE_PATH_REGEX ]]; then
		printf 'error: APP_BUNDLE "%s" is not a relative .build/*.app path; refusing to remove it\n' "$app_bundle" >&2
		exit 1
	fi
}

# Packages the release binary, compiled glass icon catalog, and resources into
# the bundle, verifies its contents, and seals it with the local identity.
create_bundle() {
	local app_name="${APP_NAME:?APP_NAME is required}"
	local build_dir="${BUILD_DIR:?BUILD_DIR is required}"
	local app_bundle="${APP_BUNDLE:?APP_BUNDLE is required}"
	local entitlements="${ENTITLEMENTS:?ENTITLEMENTS is required}"
	local icon_binary="${ICON_BINARY:?ICON_BINARY is required}"
	local icon_timeout="${ICON_TIMEOUT:?ICON_TIMEOUT is required}"
	local icon_kill_after="${ICON_KILL_AFTER:?ICON_KILL_AFTER is required}"
	local signing_name="${LOCAL_SIGNING_NAME:?LOCAL_SIGNING_NAME is required}"
	local signing_setup="${LOCAL_SIGNING_SETUP:?LOCAL_SIGNING_SETUP is required}"
	local signing_identity="${LOCAL_SIGNING_IDENTITY:-}"

	validate_bundle_path "$app_bundle"

	# Absolute path: actool's shared daemon resolves relative paths against its
	# own working directory, which can point at another checkout.
	local icon_catalog_dir
	icon_catalog_dir="$(pwd -P)/$ICON_CATALOG_REL"
	local icon_catalog="$icon_catalog_dir/$ICON_CATALOG_NAME"

	printf '%sCompiling the app icon (needs Xcode)...%s\n' "$BLUE" "$NC"
	# Compile before creating the bundle and drop any older bundle on failure so
	# a bundle without the glass icon never looks finished.
	if ! timeout -k "$icon_kill_after" "$icon_timeout" "$icon_binary" catalog "$icon_catalog_dir"; then
		rm -rf -- "$app_bundle"
		exit 1
	fi

	printf '%sCreating app bundle...%s\n' "$BLUE" "$NC"
	rm -rf -- "$app_bundle"
	mkdir -p "$app_bundle/Contents/MacOS" "$app_bundle/Contents/Resources"
	cp "$build_dir/$app_name" "$app_bundle/Contents/MacOS/"
	cp "$INFO_PLIST" "$app_bundle/Contents/"
	# Both icons ship: Assets.car gives macOS 26 the glass icon, and the
	# committed .icns stays for Finder fallback and the disk image.
	cp "$icon_catalog" "$app_bundle/Contents/Resources/"
	cp "$APP_ICON_ICNS" "$app_bundle/Contents/Resources/"
	cp "${MENU_BAR_ICONS[@]}" "$app_bundle/Contents/Resources/"
	# Refresh the bundle mtime so Finder invalidates cached icon/metadata after updates.
	touch "$app_bundle"
	if [ -f "$entitlements" ]; then
		cp "$entitlements" "$app_bundle/Contents/Resources/"
	fi

	# Run both guards after the last copy and before signing; drop a refused
	# bundle so it can never look finished.
	if ! bundle_guard "$app_bundle" "$app_name"; then
		rm -rf -- "$app_bundle"
		exit 1
	fi
	if ! bash "$CHECK_RELEASE_SCRIPT" "$app_bundle/Contents/MacOS/$app_name"; then
		rm -rf -- "$app_bundle"
		exit 1
	fi

	# Seal the whole bundle so macOS privacy grants stay attached across rebuilds.
	local identity="$signing_identity"
	if [ -z "$identity" ]; then
		identity="$(bash "$signing_setup" --resolve "$signing_name")" || exit 1
	fi
	if [ -z "$identity" ] || [ "$identity" = "$ADHOC_SIGNING_IDENTITY" ]; then
		identity="$ADHOC_SIGNING_IDENTITY"
		printf '%sAd-hoc signing: macOS forgets the paste permission after each build. Run '\''make local-signing'\'' once to keep it.%s\n' "$YELLOW" "$NC"
	fi
	codesign --force --sign "$identity" "$app_bundle"
	codesign --verify --strict "$app_bundle"
	printf '%sBundle created: %s%s\n' "$GREEN" "$app_bundle" "$NC"
}

main() {
	if [ "${1:-}" = "--check" ]; then
		if [ "$#" -ne 3 ]; then
			printf 'usage: %s --check <app-bundle> <app-name>\n' "$0" >&2
			exit 2
		fi
		bundle_guard "$2" "$3"
		printf '%sBundle holds only %s%s\n' "$GREEN" "$3" "$NC"
		exit 0
	fi
	if [ "$#" -ne 0 ]; then
		printf 'usage: %s [--check <app-bundle> <app-name>]\n' "$0" >&2
		exit 2
	fi
	create_bundle
}

main "$@"
