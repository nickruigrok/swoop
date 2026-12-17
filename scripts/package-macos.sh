#!/bin/bash
# Builds a local release archive of Swoop.app in dist/. Nothing is uploaded or
# published. The archive is signed with the identity from the Xcode
# configuration (ad hoc by default) and is not notarized.
set -euo pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)
cd "$repo_root"
derived=${DERIVED_DATA:-build/DerivedData}
dist=dist

xcodebuild -project apps/macos/Swoop.xcodeproj -derivedDataPath "$derived" -destination "platform=macOS,arch=arm64" \
    -scheme Swoop -configuration Release build >/dev/null

app="$derived/Build/Products/Release/Swoop.app"
version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$app/Contents/Info.plist")
rm -rf "$dist"
mkdir -p "$dist"
ditto "$app" "$dist/Swoop.app"

fail() { echo "package check failed: $*" >&2; exit 1; }

scripts/check-bundle.sh "$dist/Swoop.app"
lipo -archs "$dist/Swoop.app/Contents/MacOS/Swoop" | grep -qx arm64 || fail "expected an arm64-only executable"
codesign --verify --deep --strict "$dist/Swoop.app" || fail "code signature does not verify"

archive="$dist/Swoop-$version-arm64.zip"
ditto -c -k --keepParent "$dist/Swoop.app" "$archive"
size_kib=$(du -sk "$dist/Swoop.app" | cut -f1)
echo "Packaged $archive"
echo "  app bundle: ${size_kib} KiB"
echo "  sha256: $(shasum -a 256 "$archive" | cut -d' ' -f1)"
echo "  signature: $(codesign -dv "$dist/Swoop.app" 2>&1 | grep '^Signature=' || echo unknown)"
echo "Local candidate only. Not notarized and not published."
