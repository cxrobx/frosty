#!/bin/sh
# Build a Release Frosty and install it into /Applications, replacing a running copy.
#
# Set FROSTY_APP_DIR to install somewhere else, e.g. ~/Applications on a managed Mac
# where /Applications is not writable.
#
# The installed app is re-signed with the first "Developer ID Application" identity in
# the keychain (security find-identity -v -p codesigning), the same kind of identity a
# release carries. macOS records a Developer ID app's Accessibility grant as "App Store
# or Developer ID from this team", so a build signed with Apple Development (or ad-hoc)
# never satisfies it: badges and App Menu stay dead however often the grant is removed
# and re-added. With no Developer ID identity it falls back to Apple Development, which
# then needs its own grant. Set FROSTY_SIGN_IDENTITY to pick another identity, or to "-"
# to leave it ad-hoc.
#
# This is the local-dev install. Releases come from scripts/release.sh (Developer ID,
# notarized).
set -eu
cd "$(dirname "$0")/.."
APP_DIR="${FROSTY_APP_DIR:-/Applications}"
IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null)"
SIGN_IDENTITY="${FROSTY_SIGN_IDENTITY:-$(printf '%s\n' "$IDENTITIES" \
    | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -n 1)}"
SIGN_IDENTITY="${SIGN_IDENTITY:-$(printf '%s\n' "$IDENTITIES" \
    | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -n 1)}"

xcodegen generate --quiet
xcodebuild -project Frosty.xcodeproj -scheme Frosty -configuration Release -derivedDataPath build build -quiet

# A normal quit, so Frosty restores the real Dock before it is replaced.
osascript -e 'quit app "Frosty"' 2>/dev/null || true
while pgrep -x Frosty >/dev/null; do sleep 0.2; done

mkdir -p "$APP_DIR"
rm -rf "$APP_DIR/Frosty.app"
cp -R build/Build/Products/Release/Frosty.app "$APP_DIR/"
if [ -n "$SIGN_IDENTITY" ] && [ "$SIGN_IDENTITY" != "-" ]; then
    # Inside out. The hardened runtime refuses to load a framework signed by another
    # team (or ad-hoc), so Sparkle's pieces must carry the same identity as the app.
    SPARKLE="$APP_DIR/Frosty.app/Contents/Frameworks/Sparkle.framework"
    for nested in "$SPARKLE/Versions/B/XPCServices/Installer.xpc" \
                  "$SPARKLE/Versions/B/XPCServices/Downloader.xpc" \
                  "$SPARKLE/Versions/B/Autoupdate" \
                  "$SPARKLE/Versions/B/Updater.app" \
                  "$SPARKLE"; do
        [ -e "$nested" ] && codesign --force --options runtime --preserve-metadata=entitlements --sign "$SIGN_IDENTITY" "$nested"
    done
    codesign --force --options runtime --sign "$SIGN_IDENTITY" "$APP_DIR/Frosty.app"
else
    echo "Frosty is ad-hoc signed: re-grant Accessibility after this install." >&2
fi
open "$APP_DIR/Frosty.app"
