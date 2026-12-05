#!/bin/bash
# Makes the install disk image: Photo Repair + an Applications shortcut, on a background that shows
# how to install and how to open it the first time (assets/dmg-background.tiff).
#
#   tools/make-dmg.sh "build/Photo Repair.app" "dist/Photo Repair 1.3.dmg"
#   tools/make-dmg.sh --layout APP OUT.dmg     also re-saves the window layout (assets/dmg-layout.DS_Store) via Finder
#
# The window layout (size, icon positions, background) is a saved Finder .DS_Store, so normal builds don't need to
# control Finder. Re-run with --layout only after changing the background size or icon positions.
set -euo pipefail
cd "$(dirname "$0")/.."
LAYOUT=0; [ "${1:-}" = "--layout" ] && { LAYOUT=1; shift; }
APP="$1"; OUT="$2"
VOL="Photo Repair"
W=660; H=470; APP_X=170; APPS_X=490; ICON_Y=130     # must match tools/dmg-background.swift

[ -d "$APP" ] || { echo "No app at $APP" >&2; exit 1; }
[ -d "/Volumes/$VOL" ] && { echo "Eject the \"$VOL\" disk image first (it's mounted)." >&2; exit 1; }
[ "$LAYOUT" = 1 ] || [ -f assets/dmg-layout.DS_Store ] || LAYOUT=1

TMP=$(mktemp -d)
trap 'hdiutil detach -quiet "/Volumes/$VOL" 2>/dev/null || true; rm -rf "$TMP"' EXIT
SIZE_MB=$(( $(du -sm "$APP" | cut -f1) + 20 ))
hdiutil create -quiet -size ${SIZE_MB}m -fs HFS+ -volname "$VOL" -ov "$TMP/rw.dmg"
hdiutil attach -quiet -noautoopen $([ "$LAYOUT" = 1 ] || echo -nobrowse) "$TMP/rw.dmg"
M="/Volumes/$VOL"

ditto "$APP" "$M/Photo Repair.app"
ln -s /Applications "$M/Applications"
mkdir "$M/.background"
cp assets/dmg-background.tiff "$M/.background/background.tiff"

if [ "$LAYOUT" = 1 ]; then
  echo "  Saving the window layout with Finder (macOS may ask to let this app control Finder: allow it)"
  osascript <<OSA
tell application "Finder"
  tell disk "$VOL"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set bounds of container window to {200, 120, 200 + $W, 120 + $H}
    set o to the icon view options of container window
    set arrangement of o to not arranged
    set icon size of o to 112
    set text size of o to 13
    set background picture of o to file ".background:background.tiff"
    set position of item "Photo Repair.app" of container window to {$APP_X, $ICON_Y}
    set position of item "Applications" of container window to {$APPS_X, $ICON_Y}
    update without registering applications
    delay 1
    close
    -- reopen once so Finder also saves the window size and hides the toolbar
    open
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set bounds of container window to {200, 120, 200 + $W, 120 + $H}
    delay 2
    close
  end tell
end tell
OSA
  sync; sleep 3
  grep -q bwsp "$M/.DS_Store" || echo "  Warning: Finder didn't save the window size"
  cp "$M/.DS_Store" assets/dmg-layout.DS_Store
  echo "  Saved assets/dmg-layout.DS_Store"
else
  cp assets/dmg-layout.DS_Store "$M/.DS_Store"
fi
chflags hidden "$M/.background"

hdiutil detach -quiet "$M"
rm -f "$OUT"
hdiutil convert -quiet "$TMP/rw.dmg" -format UDZO -imagekey zlib-level=9 -o "$OUT"
echo "  $OUT"
