#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
"$ROOT/scripts/build-app.sh" "$@"
cd "$ROOT/dist"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' ReelConverter.app/Contents/Info.plist)"
ARCH="$(uname -m)"
NAME="ReelConverter-v$VERSION-macos-$ARCH"
STAGING="$(mktemp -d "${TMPDIR:-/tmp}/reelconverter-dmg.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT
mkdir "$STAGING/volume"
ditto ReelConverter.app "$STAGING/volume/ReelConverter.app"
ln -s /Applications "$STAGING/volume/Applications"
hdiutil create -volname ReelConverter -fs HFS+ -format UDZO -srcfolder "$STAGING/volume" "$STAGING/$NAME.dmg"
rm -f "$NAME.zip"
ditto -c -k --sequesterRsrc --keepParent ReelConverter.app "$NAME.zip"
mv -f "$STAGING/$NAME.dmg" "$NAME.dmg"
shasum -a 256 "$NAME.dmg" "$NAME.zip" | tee SHA256SUMS
