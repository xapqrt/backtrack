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

## Shortcuts

Global hotkeys, work even when Backtrack is not frontmost. They are Carbon event hotkeys (RegisterEventHotKey), so no Accessibility permission is ever asked for.

| Keys | Action |
|---|---|
| ⌥S | Save a screenshot |
| ⌥C | Save the replay buffer as a clip (default: the last 2 minutes, configurable) |
| ⌥R | Start / stop a full recording |

## URL hooks

Backtrack registers the `backtrack://` scheme, so anything that can open a URL can drive it (Shortcuts, Alfred, a browser bookmarklet):

| URL | Action |
|---|---|
| `backtrack://save` | Save the current replay |
| `backtrack://record` | Toggle a full recording |
| `backtrack://shot` | Take a screenshot |
| `backtrack://library` | Open the library window |
| `backtrack://settings` | Open settings |

## Library

Clips, recordings and screenshots land in `~/Movies/Backtrack` by default (change it in Settings). Favorites are Finder tags, so they survive outside the app; anything can be dragged straight out of the window into Finder, Slack, or Discord.

## Sharing

Share links go through catbox.moe with no account:

- **Permanent** (`catbox.moe`): free, no account, up to 200 MB per file. Anyone with the link can view it, and permanent links cannot be deleted later.
- **Temporary** (`litterbox.catbox.moe`): up to 1 GB, deleted automatically after 72 hours. Blocked on some networks; if an upload fails, switch to Permanent.

Videos are converted to H.264 before upload so they play inline in Discord.

## Editor

The editor works on parts, not destructive cuts: split anywhere, delete ranges, trim the ends, undo/redo freely, and export at the original frame rate. Exports are lossless where the source allows it, matched bitrate otherwise, and never write a truncated file. The editor logic is covered by `scripts/test-editor.sh` and `Tests/EditorTests.swift`.

## Project layout

```
Sources/Backtrack/
  main.swift          app entry, URL-hook dispatch
  AppModel.swift      state machine: capture, replay, recording, share flow
  CaptureEngine.swift ScreenCaptureKit → VideoToolbox pipeline (constant fps)
  Editor.swift        parts model: split / delete / trim / undo
  Hotkeys.swift       global hotkeys via CGEvent taps
  Library.swift       library storage, Finder-tag favorites, drag-out
  Share.swift         catbox.moe / litterbox uploads
  Media.swift         demux/remux helpers, export validation
  Settings.swift      settings store + defaults
  SettingsView.swift  settings UI
  MainView.swift      main window UI
  UI.swift            shared UI helpers
Tests/EditorTests.swift   editor model tests
scripts/             build.sh, test-editor.sh
```

## Notes

- Screen Recording permission is granted once per signing identity; keep `BACKTRACK_SIGN_ID` stable across rebuilds or macOS will ask again.
- Replay saving is a passthrough copy of the buffer segment, so it is instant and lossless.
