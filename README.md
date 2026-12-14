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

## Source tour

Twelve Swift files, ~4,700 lines, no third-party dependencies. The layering, from the menu-bar app inward:

- **main.swift** (AppDelegate): owns the NSApplication, the menu, and installs the Carbon global hotkeys via `HotkeyCenter` (RegisterEventHotKey, so no Accessibility permission is ever requested).
- **MainView.swift** + **UI.swift**: the SwiftUI shell and the small widget kit built on top of it (buttons, segmented control, HUD toasts, a live process meter). `FirstMouseHostingView` makes the panel accept the first click without focus juggling.
- **AppModel.swift**: the single `@Published` state hub the views bind to — capture permission preflight, running state, buffered seconds/bytes, sharing progress. UI never touches the engine directly.
- **CaptureEngine.swift**: the core. One ScreenCaptureKit stream feeds one hardware `VTCompressionSession`; output is strictly constant frame rate (every slot on the fixed 1/fps grid gets exactly one frame, static-screen gaps are filled by repeating the last frame), and encoded frames fan out on `sinkQ` to the replay ring buffer and the optional continuous recorder. Frame accounting distinguishes real drops from idle fills (see `BT_DEBUG`).
- **Media.swift**: the byte-level work — SCK float32 audio down-converted to interleaved 16-bit stereo at 48 kHz (half the size), keyframe detection, mux helpers.
- **Editor.swift**: a plain-value edit model (`EditState`: trim in/out, split points, removed parts) so undo/redo is literally a stack of snapshots; export is frame-accurate at the original frame rate.
- **Library.swift / Share.swift**: clip library (Finder-tag favorites, drag-out, rename/trash) and one-click catbox.moe share links.

![Backtrack architecture](docs/architecture.svg)

The diagram is generated from the source tree by `scripts/arch_diagram.py` (`python3 scripts/arch_diagram.py` regenerates it); the arrows mirror the actual call paths, not an idealized design.
