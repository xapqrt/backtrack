# Backtrack

A lightweight native macOS game clipper: instant replay, full recordings, screenshots, a multi-cut editor and one-click share links.

- **Capture:** ScreenCaptureKit → VideoToolbox (Media Engine), strict constant frame rate, sRGB-correct color. Whole display, one app, or one window (with only that app's audio).
- **Instant replay:** rolling buffer on disk (few MB of RAM) or in memory; saving is a passthrough copy.
- **Shortcuts:** ⌥S screenshot · ⌥C save replay · ⌥R start/stop recording (global, no Accessibility permission).
- **Editor:** split, delete parts, trim, undo/redo, frame-accurate export at the original frame rate.
- **Library:** clips, recordings, screenshots, favorites (Finder tags), drag-out, share links via catbox.moe.

## Build

Requires the Xcode Command Line Tools (macOS 15+).

```bash
./scripts/build.sh --install
```

The script signs every build with the same certificate (set `BACKTRACK_SIGN_ID` to your identity's SHA-1),
so the Screen Recording permission survives rebuilds.

URL hooks: `backtrack://save`, `backtrack://record`, `backtrack://shot`, `backtrack://library`, `backtrack://settings`.
