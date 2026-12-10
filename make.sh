#!/bin/bash
# Build Mool.app. No Xcode: swift build -> hand-rolled bundle -> codesign.
#
#   ./make.sh            build only → build/Mool.app
#   ./make.sh dmg        package Apple Silicon and Intel downloads → build/downloads/
#   ./make.sh release    build the DMGs and publish the GitHub release for this version
#   ./make.sh run        build, reveal the dev copy in Finder
#   ./make.sh install    build, replace /Applications/Mool.app, reveal it
#   ./make.sh logs       live log stream (all levels) from the running Mool
#   ./make.sh diag       what's running + persisted log of the last 30 min
#   ./make.sh snap       ask the running Mool for a diagnostics file
set -euo pipefail
cd "$(dirname "$0")"

CONFIG="${CONFIG:-release}"
APP="build/Mool.app"
IDENTITY="${MOOL_IDENTITY:-MoolDev}"
SUBSYSTEM="com.hweidiqais.mool"
MOOL_OAUTH_CONFIG="${MOOL_YOUTUBE_OAUTH_JSON:-$HOME/Library/Application Support/Mool/YouTubeOAuth.json}"

case "${1:-}" in
release)
	# Publish the version in Resources/Info.plist from a clean, pushed main.
	# The "Sync release" GitHub Action then updates Homebrew and the website.
	version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
	tag="v$version"
	[ "$(git branch --show-current)" = main ] || { echo "Release from main." >&2; exit 1; }
	[ -z "$(git status --porcelain)" ] || { echo "Commit or stash your changes first." >&2; exit 1; }
	git fetch -q origin main
	[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || { echo "Push main first (local and origin/main differ)." >&2; exit 1; }
	if gh release view "$tag" >/dev/null 2>&1; then
		echo "$tag is already released. Bump CFBundleShortVersionString in Resources/Info.plist." >&2
		exit 1
	fi
	"$0" dmg
	gh release create "$tag" --target "$(git rev-parse HEAD)" --title "Mool $version" --generate-notes \
		"build/downloads/Mool-$version-arm64.dmg" "build/downloads/Mool-$version-x86_64.dmg"
	echo "Released $tag. Homebrew and the website update in a minute:"
	echo "  https://github.com/Qais-Hweidi/mool/actions/workflows/release.yml"
	exit 0
	;;
logs)
	exec log stream --predicate "subsystem == \"$SUBSYSTEM\"" --info --style compact
	;;
snap)
	SNAP_MARKER="$(mktemp)"
	trap 'rm -f "$SNAP_MARKER"' EXIT
	pkill -USR1 -x Mool || { echo "Mool is not running"; exit 1; }
	# Log collection can take several seconds. Wait for this report instead of
	# returning an older one after a fixed delay.
	for attempt in {1..30}; do
		for report in "$HOME/Library/Logs/Mool"/diag-*.txt; do
			if [ -f "$report" ] && [ "$report" -nt "$SNAP_MARKER" ]; then
				echo "$report"
				exit 0
			fi
		done
		sleep 0.5
	done
	echo "Timed out waiting for Mool's diagnostics report." >&2
	exit 1
	;;
diag)
	echo "## running"
	ps -o pid,lstart,command -p "$(pgrep -x Mool || true)" 2>/dev/null || echo "Mool is not running"
	for p in /Applications/Mool.app build/Mool.app; do
		[ -d "$p" ] && echo "$p → $(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$p/Contents/Info.plist" 2>/dev/null)"
	done
	echo; echo "## diagnostics files"
	ls -t ~/Library/Logs/Mool/ 2>/dev/null | head -3 || true
	echo; echo "## persisted log, last ${2:-30} min (notice + error; run 'make.sh logs' for info-level live)"
	log show --last "${2:-30}m" --predicate "subsystem == \"$SUBSYSTEM\"" --style compact \
		| awk '!/^(Timestamp|Filtering|Skipping)/ { print substr($0, 1, 300) }'
	echo
	echo "## Control Center visibility decisions for Mool"
	log show --last "${2:-30}m" --style compact \
		--predicate 'process == "ControlCenter" AND category == "appStatusItems" AND eventMessage CONTAINS[c] "com.hweidiqais.mool"'
	exit 0
	;;
esac

if [ "${1:-}" = dmg ]; then
    # Each build stages a fresh bundle, independent of the personal app in build/.
    if [ -z "${2:-}" ]; then
        "$0" dmg arm64
        exec "$0" dmg x86_64
    fi
    case "$2" in arm64|x86_64) ;; *) echo "Expected arm64 or x86_64." >&2; exit 1 ;; esac
    CONFIG=release
    mkdir -p build
    STAGE="$(mktemp -d "$PWD/build/dmg.XXXXXX")"
    trap 'rm -rf "$STAGE"' EXIT
    APP="$STAGE/volume/Mool.app"
fi

# Regenerate the icon whenever its source changes (or on demand: ./make.sh icon).
if [ ! -f Resources/AppIcon.icns ] || [ Resources/MakeIcon.swift -nt Resources/AppIcon.icns ] \
	|| [ "${1:-}" = "icon" ]; then
	swift Resources/MakeIcon.swift . >/dev/null
	iconutil -c icns build/AppIcon.iconset -o Resources/AppIcon.icns
	echo "regenerated Resources/AppIcon.icns"
fi

build_args=(-c "$CONFIG")
if [ "${1:-}" = dmg ]; then
    build_args+=(--arch "$2" --scratch-path ".build/dmg-$2")
fi
swift build "${build_args[@]}"
BIN="$(swift build "${build_args[@]}" --show-bin-path)/Mool"
KEYCHAIN_BIN="$(dirname "$BIN")/MoolKeychainService"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# Keep Spotlight out of build/, or the dev copy shows up next to the installed
# one and you get two Mools in search results.
touch build/.metadata_never_index
cp "$BIN" "$APP/Contents/MacOS/Mool"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# Build stamp, so logs and 'make.sh diag' tell which binary is actually running.
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(date +%Y%m%d.%H%M%S)" "$APP/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"

# This helper has no app version/build stamp: its Keychain partition stays stable
# when only the main app changes. Sign it separately before sealing the outer app.
KEYCHAIN_APP="$APP/Contents/XPCServices/com.hweidiqais.mool.keychain.xpc"
mkdir -p "$KEYCHAIN_APP/Contents/MacOS"
cp "$KEYCHAIN_BIN" "$KEYCHAIN_APP/Contents/MacOS/MoolKeychainService"
cp Resources/KeychainService-Info.plist "$KEYCHAIN_APP/Contents/Info.plist"

# Desktop OAuth client configuration can be shared with app users. Google treats
# installed-app clients as public; account tokens are never bundled (Keychain only).
# The local developer configuration survives subsequent builds. Set
# MOOL_YOUTUBE_OAUTH_JSON to use a different Desktop client configuration.
if [ "${1:-}" != dmg ] && [ -f "$MOOL_OAUTH_CONFIG" ]; then
	cp "$MOOL_OAUTH_CONFIG" "$APP/Contents/Resources/YouTubeOAuth.json"
	chmod 644 "$APP/Contents/Resources/YouTubeOAuth.json"
elif [ "${1:-}" != dmg ] && [ -n "${MOOL_YOUTUBE_OAUTH_JSON:-}" ]; then
	echo "The specified Desktop OAuth JSON file does not exist." >&2
	exit 1
fi

# A stable signing identity preserves the designated requirement for TCC and
# authenticates the app/helper XPC connection. Create MoolDev once:
#   Keychain Access > Certificate Assistant > Create a Certificate...
#   Name: MoolDev, Type: Self Signed Root, Certificate Type: Code Signing
if security find-identity -v -p codesigning 2>/dev/null | grep -q "\"$IDENTITY\""; then
	SIGN="$IDENTITY"
else
	echo "Signing identity '$IDENTITY' not found. Restore it before building Mool." >&2
	exit 1
fi
timestamp=--timestamp=none
if [[ "$SIGN" == "Developer ID Application:"* ]]; then timestamp=--timestamp; fi
codesign -s "$SIGN" --force --options runtime "$timestamp" "$KEYCHAIN_APP" >/dev/null 2>&1
codesign -s "$SIGN" --force --options runtime --entitlements Resources/Mool.entitlements "$timestamp" "$APP" >/dev/null 2>&1
codesign --verify --deep --strict "$APP"

echo "built $APP  (signed: $SIGN)"

case "${1:-}" in
dmg)
    version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
    filename="Mool-$version-$2.dmg"
    lipo -verify_arch "$2" "$APP/Contents/MacOS/Mool"
    lipo -verify_arch "$2" "$KEYCHAIN_APP/Contents/MacOS/MoolKeychainService"
    ln -s /Applications "$STAGE/volume/Applications"
    # Background and icon layout for the Finder window (see Resources/DMG).
    cp Resources/DMG/background.tiff "$STAGE/volume/.background.tiff"
    cp Resources/DMG/DS_Store "$STAGE/volume/.DS_Store"
    hdiutil create -quiet -fs HFS+ -format UDZO -volname "Mool" \
        -srcfolder "$STAGE/volume" "$STAGE/$filename"
    # Gatekeeper refuses to even mount a downloaded DMG signed by an untrusted
    # certificate such as MoolDev, but mounts an unsigned one; the app inside
    # still gets its own check. So only a Developer ID signs the DMG.
    if [ "$timestamp" = --timestamp ]; then
        codesign -s "$SIGN" "$timestamp" "$STAGE/$filename"
    fi
    if [ -n "${MOOL_NOTARY_PROFILE:-}" ]; then
        xcrun notarytool submit "$STAGE/$filename" --keychain-profile "$MOOL_NOTARY_PROFILE" --wait
        xcrun stapler staple "$STAGE/$filename"
        xcrun stapler validate "$STAGE/$filename"
    fi
    hdiutil verify -quiet "$STAGE/$filename"
    mkdir -p build/downloads
    mv -f "$STAGE/$filename" "build/downloads/$filename"
    echo "Packaged build/downloads/$filename"
    ;;

run)
	pkill -x Mool 2>/dev/null || true
	sleep 0.3
	# Launch via Finder: Tahoe can attribute a terminal-launched status item
	# to the terminal's disabled menu bar entry, blocking Mool on future launches.
	open -R "$APP"
	echo "Open the selected Mool app in Finder (Command-Down)."
	;;
install)
	pkill -x Mool 2>/dev/null || true
	sleep 0.3
	rm -rf /Applications/Mool.app
	cp -R "$APP" /Applications/Mool.app
	# Drop the dev copy so Spotlight only ever finds one Mool.
	rm -rf "$APP"
	echo "installed /Applications/Mool.app"
	open -R /Applications/Mool.app
	echo "Open the selected Mool app in Finder (Command-Down)."
	;;
esac
