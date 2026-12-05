#!/bin/bash
# Builds a self-contained "Photo Repair.app" (Apple silicon + Intel, no Python needed)
# and a drag-to-install disk image in dist/.
#
#   ./build.sh                     ad-hoc signed (others allow it once in Privacy & Security)
#   DEVELOPER_ID="Developer ID Application: Your Name (TEAMID)" \
#   NOTARY_PROFILE=photorepair ./build.sh
#                                  signed + notarized by Apple: opens on any Mac with no warning
#   (create the notary profile once with:
#    xcrun notarytool store-credentials photorepair --apple-id YOU --team-id TEAMID)
set -euo pipefail
cd "$(dirname "$0")"
VERSION="1.2"
BUNDLE_ID="app.photorepair.mac"     # the app's identity on macOS; keep it the same across versions so updates and settings carry over
APP="build/Photo Repair.app"
MINOS="13.0"
# updates: release.config (your GitHub repository, filled in once) + the public half of the release key
UPDATE_REPO=""; [ -f release.config ] && . ./release.config
UPDATE_FEED="${UPDATE_FEED_OVERRIDE:-}"; [ -z "$UPDATE_FEED" ] && [ -n "$UPDATE_REPO" ] && UPDATE_FEED="https://github.com/$UPDATE_REPO/releases/latest/download/appcast.json"
UPDATE_KEY=""; [ -f release-public-key.txt ] && UPDATE_KEY=$(tr -d '[:space:]' < release-public-key.txt)

rm -rf build dist
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources" dist

echo "• Building repair engine (universal)"
cc -O2 -Wno-absolute-value -arch arm64 -arch x86_64 -mmacosx-version-min=$MINOS -o "$APP/Contents/Helpers/jfix" src/jfix.c -lm

echo "• Building app (universal)"
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -target $arch-apple-macos$MINOS -o build/PhotoRepair-$arch \
    src/main.swift src/Engine.swift src/Formats.swift src/Enhance.swift src/Settings.swift src/UI.swift src/Updater.swift
done
lipo -create build/PhotoRepair-arm64 build/PhotoRepair-x86_64 -output "$APP/Contents/MacOS/PhotoRepair"
rm build/PhotoRepair-arm64 build/PhotoRepair-x86_64

cp assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Photo Repair</string>
  <key>CFBundleDisplayName</key><string>Photo Repair</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleExecutable</key><string>PhotoRepair</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>$MINOS</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.photography</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>PRUpdateFeedURL</key><string>$UPDATE_FEED</string>
  <key>PRUpdatePublicKey</key><string>$UPDATE_KEY</string>
  <key>NSHumanReadableCopyright</key><string>Your photos never leave this Mac.</string>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeName</key><string>Image</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSHandlerRank</key><string>Alternate</string>
    <key>LSItemContentTypes</key><array><string>public.image</string><string>public.camera-raw-image</string><string>public.folder</string></array>
  </dict></array>
</dict></plist>
PL

echo "• Signing"
if [ -n "${DEVELOPER_ID:-}" ]; then
  codesign --force --options runtime --timestamp --sign "$DEVELOPER_ID" "$APP/Contents/Helpers/jfix"
  codesign --force --options runtime --timestamp --sign "$DEVELOPER_ID" "$APP"
else
  codesign --force --sign - "$APP/Contents/Helpers/jfix"
  codesign --force --sign - "$APP"
fi
codesign --verify --strict --verbose=1 "$APP"

if [ -n "${DEVELOPER_ID:-}" ] && [ -n "${NOTARY_PROFILE:-}" ]; then
  echo "• Notarizing with Apple (takes a few minutes)"
  ditto -c -k --keepParent "$APP" build/notarize.zip
  xcrun notarytool submit build/notarize.zip --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP"
  rm build/notarize.zip
fi

echo "• Packaging"
STAGE=build/dmg
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "Photo Repair" -srcfolder "$STAGE" -ov -format UDZO "dist/Photo Repair $VERSION.dmg"
rm -rf "$STAGE"
if [ -n "${DEVELOPER_ID:-}" ]; then
  codesign --force --timestamp --sign "$DEVELOPER_ID" "dist/Photo Repair $VERSION.dmg"
  [ -n "${NOTARY_PROFILE:-}" ] && xcrun notarytool submit "dist/Photo Repair $VERSION.dmg" --keychain-profile "$NOTARY_PROFILE" --wait && xcrun stapler staple "dist/Photo Repair $VERSION.dmg"
fi
ditto -c -k --keepParent "$APP" "dist/Photo Repair $VERSION.zip"

echo
echo "Done:"
echo "  App: $(pwd)/$APP"
ls -lh dist | tail -n +2 | awk '{print "  " $5 "  dist/" substr($0, index($0,$9))}'
