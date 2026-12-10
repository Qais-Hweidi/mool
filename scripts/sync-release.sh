#!/bin/bash
# Point the Homebrew cask and the website at a published Mool release.
#
#   scripts/sync-release.sh vX.Y.Z TAP_DIR SITE_DIR
#
# Downloads the release DMGs to hash them, then rewrites
#   TAP_DIR/Casks/mool.rb   version, sha256 values, minimum macOS
#   SITE_DIR/mool/index.html download links, version and minimum macOS
# Run by .github/workflows/release.yml; safe to rerun (no change if current).
set -euo pipefail

TAG="${1:?usage: sync-release.sh vX.Y.Z TAP_DIR SITE_DIR}"
TAP="${2:?missing TAP_DIR}"
SITE="${3:?missing SITE_DIR}"
REPO="${GITHUB_REPOSITORY:-Qais-Hweidi/mool}"
VERSION="${TAG#v}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Tag must look like v1.2.3, got $TAG" >&2; exit 1; }

CASK="$TAP/Casks/mool.rb"
PAGE="$SITE/mool/index.html"
[ -f "$CASK" ] || { echo "Missing $CASK" >&2; exit 1; }
[ -f "$PAGE" ] || { echo "Missing $PAGE" >&2; exit 1; }

# Minimum macOS comes from the app's Info.plist at the released tag.
PLIST="$(gh api "repos/$REPO/contents/Resources/Info.plist?ref=$TAG" -H 'Accept: application/vnd.github.raw')"
MIN_MACOS="$(printf '%s\n' "$PLIST" | awk '/<key>LSMinimumSystemVersion<\/key>/ { getline; gsub(/.*<string>|<\/string>.*/, ""); print; exit }')"
case "${MIN_MACOS%%.*}" in
	13) MACOS_NAME=ventura ;;
	14) MACOS_NAME=sonoma ;;
	15) MACOS_NAME=sequoia ;;
	26) MACOS_NAME=tahoe ;;
	*) echo "Add a Homebrew name for macOS $MIN_MACOS to $0" >&2; exit 1 ;;
esac

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
for arch in arm64 x86_64; do
	gh release download "$TAG" -R "$REPO" -p "Mool-$VERSION-$arch.dmg" -D "$WORK"
done
SHA_ARM="$(shasum -a 256 "$WORK/Mool-$VERSION-arm64.dmg" | cut -d' ' -f1)"
SHA_INTEL="$(shasum -a 256 "$WORK/Mool-$VERSION-x86_64.dmg" | cut -d' ' -f1)"

# Fail instead of silently skipping if a pattern stops matching.
replace() { # file perl-substitution description
	perl -0pi -e "\$n = ($2); die qq{no match: $3\n} unless \$n" "$1"
}

replace "$CASK" "s/^(\s*version \")[^\"]+\"/\${1}$VERSION\"/m" "cask version"
replace "$CASK" "s/(sha256 arm:\s*\")[0-9a-f]{64}\"/\${1}$SHA_ARM\"/" "cask arm sha256"
replace "$CASK" "s/(intel:\s*\")[0-9a-f]{64}\"/\${1}$SHA_INTEL\"/" "cask intel sha256"
replace "$CASK" "s/(depends_on macos: :)[a-z_]+/\${1}$MACOS_NAME/" "cask minimum macOS"

replace "$PAGE" "s{releases/download/v[0-9.]+/Mool-[0-9.]+-}{releases/download/v$VERSION/Mool-$VERSION-}g" "site download links"
replace "$PAGE" "s{(<small class=\"compat\">)v[0-9.]+ · macOS [0-9.]+\+}{\${1}v$VERSION · macOS $MIN_MACOS+}" "site version line"

echo "Synced Mool $VERSION (macOS $MIN_MACOS+, $MACOS_NAME)"
