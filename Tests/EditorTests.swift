import AppKit
import AVFoundation
import SwiftUI

@MainActor var failures = 0
@MainActor func check(_ ok: Bool, _ what: String) { print(ok ? "  PASS  \(what)" : "  FAIL  \(what)"); if !ok { failures += 1 } }
func near(_ a: Double, _ b: Double, _ tol: Double = 0.02) -> Bool { abs(a - b) <= tol }

@main struct EditorTests {
    @MainActor static func main() async throws {
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        let m = EditorModel(url: url)
        for _ in 0..<100 where m.duration == 0 || m.thumbs.count < 12 { try await Task.sleep(nanoseconds: 100_000_000) }
        print("clip: \(m.duration)s @ \(m.fps) fps, \(m.thumbs.count) thumbs")
        let tv = TimelineView(m: m)
        let W: CGFloat = 1000
        func geo() -> TimelineView.Geo { .init(W: W, viewStart: m.viewStart, span: m.span, duration: m.duration) }
        let y: CGFloat = 22 + 20          // inside the filmstrip, away from the restore pill's row
        func x(_ t: Double) -> CGFloat { geo().x(t) }
        func click(_ px: CGFloat, _ py: CGFloat = y, jitter: CGFloat = 0) {
            let g = geo()
            tv.changed(start: CGPoint(x: px, y: py), location: CGPoint(x: px + jitter, y: py), translation: CGSize(width: jitter, height: 0), g)
            tv.ended(location: CGPoint(x: px + jitter, y: py), g)
        }
        func drag(_ a: CGFloat, _ b: CGFloat, _ py: CGFloat = y) {
            let g = geo()
            var px = a
            while abs(px - b) > 0.5 {   // move in small steps like a real mouse
                px += (b - px) > 0 ? min(8, b - px) : max(-8, b - px)
                tv.changed(start: CGPoint(x: a, y: py), location: CGPoint(x: px, y: py), translation: CGSize(width: px - a, height: 0), g)
            }
            tv.ended(location: CGPoint(x: b, y: py), g)
        }

        print("1. Clicks never edit")
        click(x(5)); check(!m.edited && near(m.current, 5, 0.04), "click at 5s moves playhead only (now \(String(format: "%.2f", m.current))s)")
        click(x(12), jitter: 3); check(!m.edited && m.selection == nil, "a shaky 3 pt click still doesn't select or cut")
        for t in stride(from: 1.0, to: 29, by: 2.3) { click(x(t)) }
        check(!m.edited && m.state.cuts.isEmpty, "13 rapid clicks across the strip: zero edits")

        func settle() async { for _ in 0..<50 where m.isSeeking { try? await Task.sleep(nanoseconds: 20_000_000) } }
        m.seek(29.5); await settle()     // park the playhead away from the edits so snapping doesn't kick in

        print("2. Drag selects, Remove cuts it out")
        drag(x(10), x(15)); check(m.selection.map { near($0.lowerBound, 10) && near($0.upperBound, 15) } ?? false, "drag 10→15 selects 10.00–15.00 (\(m.selection.map { "\($0.lowerBound)–\($0.upperBound)" } ?? "nil"))")
        check(!m.edited, "selecting alone doesn't edit")
        m.removeSelection()
        check(m.state.cuts.count == 1 && near(m.keptDuration, 25), "removed: 1 cut, 25.00 s left (\(m.keptDuration))")
        check(m.kept.count == 2 && near(m.kept[0].upperBound, 10) && near(m.kept[1].lowerBound, 15), "kept parts = 0–10 and 15–30")

        print("3. Clicking a removed part doesn't change it")
        click(x(12.5), 22 + 66 - 6)   // bottom of the cut, below the restore button
        check(m.state.cuts.count == 1 && near(m.keptDuration, 25), "click inside the cut only seeks")

        print("4. Handles trim, cut edges resize")
        drag(x(0) + 6, x(3)); check(near(m.state.trimIn, 3), "left handle dragged to 3.00 s (\(m.state.trimIn))")
        drag(x(30) - 6, x(27)); check(near(m.state.trimOut, 27), "right handle dragged to 27.00 s (\(m.state.trimOut))")
        drag(x(10), x(8)); check(near(m.state.cuts.first?.start ?? 0, 8), "cut's left edge dragged 10→8 s")
        check(near(m.keptDuration, (8 - 3) + (27 - 15)), "length now 17.00 s (\(m.keptDuration))")

        m.seek(29.5); await settle()
        print("5. Snapping")
        m.seek(20); click(x(20))
        drag(x(17), x(20) + 5)   // ends 5 pt from the playhead → should snap onto it
        check(m.selection.map { near($0.upperBound, 20, 0.001) } ?? false, "selection edge snaps onto the playhead at 20 s (\(m.selection?.upperBound ?? -1))")
        m.clearSelection()

        print("6. Undo / redo")
        m.undo(); check(near(m.state.cuts.first?.start ?? 0, 10), "undo: cut edge back to 10 s")
        m.undo(); check(near(m.state.trimOut, 30), "undo: right trim back to 30 s")
        m.undo(); check(near(m.state.trimIn, 0), "undo: left trim back to 0 s")
        m.redo(); m.redo(); m.redo(); check(near(m.keptDuration, 17), "redo ×3 restores the 17 s edit")

        print("7. Restore button")
        let cut = m.state.cuts[0]
        let r = tv.restoreRect(cut, geo())
        click(r.midX, r.midY); check(m.state.cuts.isEmpty, "clicking ↺ on the removed part restores it")
        m.undo(); check(m.state.cuts.count == 1, "undo brings the cut back")

        await settle()
        print("8. Playback skips cuts and loops inside the trim")
        m.playing = true
        m.onTime(8.2); await settle(); check(near(m.current, 15, 0.05), "playing into the cut jumps to 15 s (now \(m.current))")
        m.onTime(27.1); await settle(); check(near(m.current, 3, 0.05), "reaching the trim end loops to 3 s")
        m.playing = false; m.player.pause()

        m.seek(29.5); await settle()
        print("9. Zoom keeps precision")
        m.setZoom(8, anchor: 15); check(near(m.span, 3.75), "8× zoom shows 3.75 s across the timeline")
        check(m.viewStart <= 15 && m.viewStart + m.span >= 15, "zoom stays anchored on 15 s")
        let before = m.keptDuration
        drag(x(15.5), x(16.25))
        check(m.selection.map { near($0.upperBound - $0.lowerBound, 0.75, 0.034) } ?? false, "zoomed drag selects a 0.75 s sliver (\(m.selection.map { $0.upperBound - $0.lowerBound } ?? 0))")
        m.removeSelection(); check(near(m.keptDuration, before - 0.75, 0.034), "and cuts it precisely")
        m.setZoom(1)

        print("10. Export matches the preview")
        let dest = URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent("edit-test.mp4")
        try? FileManager.default.removeItem(at: dest)
        try await Exporter.export(url, to: dest, ranges: m.ranges, resolution: .p1080, codec: .h264) { _ in }
        let out = try await AVURLAsset(url: dest).load(.duration).seconds
        check(near(out, m.keptDuration, 0.05), "exported \(String(format: "%.3f", out)) s = edit length \(String(format: "%.3f", m.keptDuration)) s")

        // Snapshot of the timeline for a visual check
        m.seek(18)
        m.setSelection(20, 23)
        let view = TimelineView(m: m).frame(width: W).padding(20).background(Theme.bg).environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        if let img = renderer.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            try png.write(to: URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent("timeline.png"))
            print("snapshot written")
        }
        print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
