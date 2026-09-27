#!/bin/bash
# Build Mool.app. No Xcode: swift build -> hand-rolled bundle -> codesign.
#
#   ./make.sh            build only → build/Mool.app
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

# Regenerate the icon whenever its source changes (or on demand: ./make.sh icon).
if [ ! -f Resources/AppIcon.icns ] || [ Resources/MakeIcon.swift -nt Resources/AppIcon.icns ] \
	|| [ "${1:-}" = "icon" ]; then
	swift Resources/MakeIcon.swift . >/dev/null
	iconutil -c icns build/AppIcon.iconset -o Resources/AppIcon.icns
	echo "regenerated Resources/AppIcon.icns"
fi

swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)/Mool"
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
if [ -f "$MOOL_OAUTH_CONFIG" ]; then
	cp "$MOOL_OAUTH_CONFIG" "$APP/Contents/Resources/YouTubeOAuth.json"
	chmod 644 "$APP/Contents/Resources/YouTubeOAuth.json"
elif [ -n "${MOOL_YOUTUBE_OAUTH_JSON:-}" ]; then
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
codesign -s "$SIGN" --force --options runtime --timestamp=none "$KEYCHAIN_APP" >/dev/null 2>&1
codesign -s "$SIGN" --force --timestamp=none "$APP" >/dev/null 2>&1
codesign --verify --deep --strict "$APP"

echo "built $APP  (signed: $SIGN)"

case "${1:-}" in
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
