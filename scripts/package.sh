#!/bin/bash
# Builds A2M and packages it for a GitHub release:
#   dist/A2M-<version>.dmg   disk image: open it, drag A2M to Applications
#   dist/A2M-<version>.zip   the same app, zipped
#
# Every release is built brand new from a pristine copy of the source (no build output, old packages,
# editor or Finder files), with paths from this Mac rewritten and debug symbols stripped, and is then
# checked so nothing of the builder's (username, home folder) ends up in it.
#
# The app is ad-hoc signed (no Apple Developer account needed), which is enough for it to run on any
# Mac, Apple Silicon or Intel. Because it isn't notarized, macOS asks people to confirm the first
# time they open it; README.md › Install explains how.
#
# Usage: scripts/package.sh            (version comes from MARKETING_VERSION in project.yml)
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$(pwd)

# 1. A pristine copy of the source, in a temporary folder.
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
SRC="$WORK/A2M"
rsync -a --exclude '/build/' --exclude '/dist/' --exclude '.git/' --exclude 'xcuserdata/' \
    --exclude '.DS_Store' --exclude '.claude/' --exclude '*.swp' "$ROOT/" "$SRC/"
cd "$SRC"
if command -v xcodegen >/dev/null; then xcodegen generate --quiet; fi

# 2. A clean Release build (universal: Apple Silicon + Intel): source paths rewritten to /A2M,
#    symbols stripped, then signed.
echo "Building…"
xcodebuild -project A2M.xcodeproj -scheme A2M -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$WORK/build" -quiet build \
    OTHER_SWIFT_FLAGS="\$(inherited) -file-prefix-map $SRC=/A2M -file-prefix-map $WORK=/build" \
    DEPLOYMENT_POSTPROCESSING=YES STRIP_INSTALLED_PRODUCT=YES STRIP_STYLE=non-global \
    DEBUG_INFORMATION_FORMAT=dwarf CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
    2> >(grep -v -e IDERunDestination -e IDESchemeActionsInvocationRecord >&2) # Xcode's harmless log noise
APP="$WORK/build/Build/Products/Release/A2M.app"

# 3. Check what we're shipping: signed, both architectures, and nothing of this Mac's in it.
codesign --verify --deep --strict "$APP"
# A released app must not let other programs attach to it (debuggers can read its memory).
ENTITLEMENTS=$(codesign -d --entitlements - "$APP" 2>/dev/null || true)
SIGNATURE=$(codesign -dv "$APP" 2>&1 || true)
if [[ $ENTITLEMENTS == *get-task-allow* ]]; then
    echo "error: the app allows debuggers to attach (get-task-allow); not packaging" >&2
    exit 1
fi
if [[ $SIGNATURE != *runtime* ]]; then
    echo "error: Hardened Runtime is off; not packaging" >&2
    exit 1
fi
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
echo "Built A2M $VERSION ($(lipo -archs "$APP/Contents/MacOS/A2M"))"
LEAKS=$(find "$APP" -type f -print0 | xargs -0 grep -a -l -i -e "$HOME" -e "$(id -un)" 2>/dev/null || true)
if [ -n "$LEAKS" ]; then
    echo "error: these files mention this Mac's user or home folder; not packaging:" >&2
    echo "$LEAKS" | sed "s|$APP/|  |" >&2
    exit 1
fi
xattr -cr "$APP" # no local file metadata in the package

# 4. Package.
mkdir -p "$ROOT/dist"
DMG="$ROOT/dist/A2M-$VERSION.dmg"
ZIP="$ROOT/dist/A2M-$VERSION.zip"
rm -f "$DMG" "$ZIP"

STAGE="$WORK/stage"
mkdir "$STAGE"
ditto --norsrc --noextattr "$APP" "$STAGE/A2M.app"
ln -s /Applications "$STAGE/Applications" # drag-to-install shortcut inside the disk image
hdiutil create -quiet -volname "A2M $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"

(cd "$STAGE" && ditto -c -k --norsrc --noextattr --keepParent A2M.app "$ZIP")

echo
echo "Ready to upload to a GitHub release:"
for f in "$DMG" "$ZIP"; do
    printf "  %-24s %6s  sha256 %s\n" "dist/$(basename "$f")" "$(du -h "$f" | cut -f1)" "$(shasum -a 256 "$f" | cut -d' ' -f1)"
done
