# Photo Repair

A free Mac app that repairs damaged photos and improves poor ones, entirely offline.
Gray or green blocks, shifted colour bands, photos that won't open or were cut off while copying:
Photo Repair puts back every piece of the picture that still exists and fills in only what is truly lost.

- Runs on Apple silicon and Intel Macs, macOS 13 Ventura or later
- Small (under 2 MB), nothing else to install
- Your photos never leave your Mac, and originals are never changed

## Download

**[Download the latest version](../../releases/latest)**: get the `.dmg`, open it and drag **Photo Repair** onto **Applications**.

After that the app keeps itself up to date: when a new version is out it shows what's new with an
**Install & Relaunch** button. (You can also choose **Photo Repair → Check for Updates…**.)

### Opening it the first time
The app isn't signed with a paid Apple Developer ID, so the first time macOS says it "can't verify" it. Allow it once:
1. Double-click Photo Repair, then click **Done** on the warning.
2. Open **System Settings → Privacy & Security**, scroll down and click **Open Anyway** next to Photo Repair, then confirm.

From then on it opens normally.

## What it can fix
| Problem | What Photo Repair does |
|---|---|
| Gray/green blocks, shifted bands or colours (camera JPEGs) | Bit-level repair: every intact stretch of data is put back in place, colour shifts are corrected, and only truly lost areas are filled in |
| Colours shifted after the damage point (a tint, or darker/brighter bands) even though the picture itself is complete | Measures every stretch of the photo against the camera's own preview and corrects the colours exactly; thin garbage lines at the damage points are smoothed over |
| Lost areas | Filled from the camera's preview (its real colours and shading), blended into the surrounding data, instead of smeared streaks |
| The photo's built-in preview is damaged too | Repairs the preview first (and corrects its colours) using the tiny EXIF thumbnail, then repairs the photo |
| The built-in preview belongs to another photo (memory-card mix-ups) | Detects it and uses the photo's own thumbnail instead |
| Damaged file header / won't open | Fixes damaged markers; if the image tables are destroyed, borrows them from a healthy photo from the same camera in the same folder |
| Start of the file wiped | Rebuilds the start around the surviving image tables |
| File cut off (half-copied) | Repairs what's there and rebuilds the missing end from the preview |
| RAW files (CR2, CR3, NEF, ARW, RAF, ORF, RW2, DNG…) | If the RAW is damaged, rescues and repairs the full-size JPEG the camera stored inside it |
| HEIC, PNG, TIFF, WebP, GIF, BMP | Saves whatever can still be read; otherwise recovers the embedded thumbnail |
| Blurry, noisy, faded, wrong rotation or colours | **Enhance** in the viewer: auto light and colour, reduce noise, sharpen, restore faded colours, rotate/flip |

**Known limits:** a cut-off HEIC usually can't be read at all; progressive JPEGs (common from phones and the web) are
saved if readable but can't yet be checked for hidden damage; Enhance uses classic filters and can't invent lost detail.

Very damaged photos can take a few minutes each. Photo Repair works at low priority, one photo at a time by default,
so your Mac stays cool and responsive.

## How to use
- Drop photos or folders on the window or the Dock icon, click **Choose Photos…** (⌘O), or right-click photos in
  Finder → **Open With → Photo Repair**.
- Repaired copies are saved to **Desktop/Repaired Photos** (change it in Settings).
- Every result is checked against the camera's own preview, and the card shows how much of the photo matches it.
  Photos where a noticeable part still doesn't match go to **Needs Attention**.
- Drag the handle on a card to compare before and after. Double-click a card for the large viewer, where
  **Show lost areas** marks in red what had to be filled in and in orange what still differs from the camera's preview.

| Shortcut | |
|---|---|
| ⌘O | Add photos |
| ⌘1 … ⌘6, ⌘− / ⌘= | Grid columns |
| ⌥⌘1 / ⌥⌘2 | Grid / list |
| Arrow keys, Space | Move the selection, open the viewer |
| ⌘R | Retry failed photos |
| ⌘K | Clear finished |
| ⌘, | Settings |

**Settings:** where to save (one folder or next to each original), file names, what to do if a file exists,
how many photos to repair at once, theme, grid and card options, automatic update checks.

**Command line** (same engine):
```bash
"/Applications/Photo Repair.app/Contents/MacOS/PhotoRepair" --cli PHOTO_OR_FOLDER [...] -o OUTPUT_FOLDER
```

## Privacy
Photo Repair makes one kind of network request: the daily update check, which downloads a small file from this
repository's releases and sends nothing about you or your photos. You can turn it off in Settings → Processing.

---

## For developers

### Build
```bash
./build.sh
```
Needs only Apple's command line tools (`xcode-select --install`); full Xcode isn't required.
Produces `build/Photo Repair.app` plus a `.dmg` and `.zip` in `dist/`. The version is set at the top of `build.sh`.

### Source
| File | |
|---|---|
| `src/jfix.c` | Repair engine: bit-level JPEG repair, header healing, damaged-preview decoding |
| `src/Engine.swift` | Pipeline: finds the preview, builds the reference, runs the engine, saves and verifies |
| `src/Formats.swift` | Other formats: salvage, RAW rescue |
| `src/Enhance.swift` | Enhance filters |
| `src/UI.swift` | Main window, library, viewer |
| `src/Settings.swift` | Preferences and the Settings window |
| `src/Updater.swift` | Update check, signature verification, install and relaunch |
| `src/main.swift` | Entry point (window, or `--cli`) |
| `tools/prtool.swift`, `release.sh` | Release signing and publishing |
| `tools/make-dmg.sh`, `tools/dmg-background.swift` | Install window: background with the first-open steps, saved layout (`assets/dmg-layout.DS_Store`) |
| `assets/AppIcon.icns` | Icon |

### Publishing a new version
Releases are GitHub releases of this repository; installed copies find them through the `appcast.json` attached
to the latest release.

One-time setup: `cp release.config.example release.config`, set `UPDATE_REPO="owner/repo"`, and sign in with
`gh auth login`. Then, for each version:
```bash
./release.sh 1.3 "What's new in this version"
```
This sets the version, builds, signs the update and creates release `v1.3` with the DMG, ZIP and `appcast.json`.
Add `--dry-run` to build and sign without publishing. Commit the version change in `build.sh` afterwards.

Updates are signed with an Ed25519 key kept in the publisher's Keychain ("Photo Repair update signing key");
the app contains only the public half (`release-public-key.txt`) and refuses any update that doesn't match it.
The private key is never committed.

### Signing with a Developer ID (optional)
With an Apple Developer ID the first-open warning disappears:
```bash
xcrun notarytool store-credentials photorepair --apple-id YOUR_APPLE_ID --team-id YOUR_TEAM_ID
DEVELOPER_ID="Developer ID Application: Your Name (YOUR_TEAM_ID)" NOTARY_PROFILE=photorepair ./build.sh
```
