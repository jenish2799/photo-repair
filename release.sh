#!/bin/bash
# Publishes a new version of Photo Repair as a GitHub release that installed copies update to.
#
#   ./release.sh 1.3 "What's new in this version"        build, sign and publish
#   ./release.sh 1.3 "Notes" --dry-run                   build and sign only (files land in dist/release-1.3/)
#
# One-time setup (see README): copy release.config.example to release.config with your repository,
# install GitHub's tool (brew install gh) and sign in to it yourself (gh auth login).
# The signing key lives in your Keychain ("Photo Repair update signing key"); it never leaves this Mac.
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${1:-}"; NOTES="${2:-}"; MODE="${3:-}"
[ -n "$VERSION" ] && [ -n "$NOTES" ] || { echo "usage: ./release.sh <version> \"<release notes>\" [--dry-run]"; exit 1; }
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] || { echo "Version must look like 1.3 or 1.3.1"; exit 1; }
[ -f release.config ] || { echo "Missing release.config: copy release.config.example and put your GitHub repository in it."; exit 1; }
. ./release.config
[ -n "${UPDATE_REPO:-}" ] && [ "$UPDATE_REPO" != "your-github-username/photo-repair" ] || { echo "Set UPDATE_REPO in release.config first."; exit 1; }
FEED_BASE="${UPDATE_DOWNLOAD_BASE:-https://github.com/$UPDATE_REPO/releases/download/v$VERSION}"

KEY=$(security find-generic-password -s "Photo Repair update signing key" -a photorepair-release -w 2>/dev/null) \
  || { echo "The release signing key isn't in your Keychain."; exit 1; }

echo "• Setting version $VERSION"
sed -i '' "s/^VERSION=\"[^\"]*\"/VERSION=\"$VERSION\"/" build.sh
./build.sh

mkdir -p build/tools
[ -x build/tools/prtool ] || swiftc -O -o build/tools/prtool tools/prtool.swift

OUT="dist/release-$VERSION"
rm -rf "$OUT"; mkdir -p "$OUT"
ZIP="$OUT/Photo-Repair-$VERSION.zip"; DMG="$OUT/Photo-Repair-$VERSION.dmg"
cp "dist/Photo Repair $VERSION.zip" "$ZIP"
cp "dist/Photo Repair $VERSION.dmg" "$DMG"

echo "• Signing the update"
SIZE=$(stat -f%z "$ZIP")
SHA=$(shasum -a 256 "$ZIP" | cut -d' ' -f1)
SIG=$(printf '%s' "$KEY" | build/tools/prtool sign "$ZIP")
unset KEY
build/tools/prtool verify "$ZIP" "$SIG" "$(tr -d '[:space:]' < release-public-key.txt)" >/dev/null

python3 - "$OUT/appcast.json" "$VERSION" "$NOTES" "$FEED_BASE/Photo-Repair-$VERSION.zip" "$SIZE" "$SHA" "$SIG" <<'PY'
import json, sys
out, version, notes, url, size, sha, sig = sys.argv[1:]
json.dump({"version": version, "notes": notes, "url": url, "size": int(size), "sha256": sha, "signature": sig,
           "minimumSystemVersion": "13.0"}, open(out, "w"), indent=2)
PY
echo "  appcast.json, Photo-Repair-$VERSION.zip and .dmg are in $OUT"

# Release page text: your notes plus install steps for people downloading for the first time
cat > "$OUT/release-notes.md" <<MD
$NOTES

### Install
1. Download **Photo-Repair-$VERSION.dmg** below and open it.
2. Drag **Photo Repair** onto **Applications**.

### Opening it the first time
Photo Repair isn't from the App Store, so macOS asks you to allow it once. If it says it *could not verify* Photo Repair:
1. Click **Done** (not *Move to Bin*).
2. Open **System Settings → Privacy & Security**.
3. Scroll down, click **Open Anyway**, then confirm with your password or Touch ID.

Only needed once. Already have Photo Repair? It updates itself: **Photo Repair → Check for Updates…**
MD
echo "  Release page text: $OUT/release-notes.md (paste it as the release description)"

if [ "$MODE" = "--dry-run" ]; then echo "Dry run: nothing published."; exit 0; fi

command -v gh >/dev/null || { echo; echo "GitHub's tool isn't installed. Either install it (brew install gh, then gh auth login) and run this again,"; \
  echo "or create a release named v$VERSION on github.com/$UPDATE_REPO and upload the three files in $OUT."; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "Sign in to GitHub first: gh auth login"; exit 1; }

echo "• Publishing v$VERSION to github.com/$UPDATE_REPO"
gh release create "v$VERSION" "$ZIP" "$DMG" "$OUT/appcast.json" --repo "$UPDATE_REPO" \
  --title "Photo Repair $VERSION" --notes-file "$OUT/release-notes.md" --latest
echo
echo "Published. Installed copies of Photo Repair will offer this update within a day (or via Check for Updates…)."
echo "New users can download: https://github.com/$UPDATE_REPO/releases/latest"
