import AppKit
import AVFoundation
import SwiftUI

// Headless editor tests: drive the real timeline gesture code with simulated clicks/drags at exact
// pixel positions on a 1000 pt timeline, then check the edit and the exported files.

@MainActor var failures = 0
@MainActor func check(_ ok: Bool, _ what: String) { print(ok ? "  PASS  \(what)" : "  FAIL  \(what)"); if !ok { failures += 1 } }
func near(_ a: Double, _ b: Double, _ tol: Double = 0.02) -> Bool { abs(a - b) <= tol }

@main struct EditorTests {
    @MainActor static func main() async throws {
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        let outDir = URL(fileURLWithPath: CommandLine.arguments[2])
        let m = EditorModel(url: url)
        for _ in 0..<100 where m.duration == 0 || m.thumbs.count < 12 { try await Task.sleep(nanoseconds: 100_000_000) }
        print("clip: \(m.duration)s @ \(m.fps) fps")
        let tv = TimelineView(m: m)
        let W: CGFloat = 1000
        func geo() -> TimelineView.Geo { .init(W: W, viewStart: m.viewStart, span: m.span, duration: m.duration) }
        let y: CGFloat = 22 + 14
        func x(_ t: Double) -> CGFloat { geo().x(t) }
        func settle() async { for _ in 0..<50 where m.isSeeking { try? await Task.sleep(nanoseconds: 20_000_000) } }
        func click(_ px: CGFloat, _ py: CGFloat = y, jitter: CGFloat = 0) async {
            let g = geo()
            tv.changed(start: CGPoint(x: px, y: py), location: CGPoint(x: px + jitter, y: py), translation: CGSize(width: jitter, height: 0), g)
            tv.ended(location: CGPoint(x: px + jitter, y: py), g)
            await settle()
        }
        func drag(_ a: CGFloat, _ b: CGFloat, _ py: CGFloat = y) async {
            let g = geo()
            var px = a
            while abs(px - b) > 0.5 {
                px += (b - px) > 0 ? min(8, b - px) : max(-8, b - px)
                tv.changed(start: CGPoint(x: a, y: py), location: CGPoint(x: px, y: py), translation: CGSize(width: px - a, height: 0), g)
            }
            tv.ended(location: CGPoint(x: b, y: py), g)
            await settle()
        }
        func playhead(_ t: Double) async { m.seek(t); await settle() }

        print("1. Clicks and drags on the strip never edit")
        await click(x(5)); check(!m.edited && near(m.current, 5, 0.04), "click at 5 s moves the playhead only")
        for t in stride(from: 1.0, to: 29, by: 2.3) { await click(x(t), jitter: 2) }
        check(!m.edited && m.state.splits.isEmpty, "13 shaky clicks: zero edits, zero splits")
        await drag(x(4), x(20)); check(!m.edited && near(m.current, 20, 0.04), "dragging across the strip just scrubs to 20 s")

        print("2. Split, select, delete")
        await playhead(10); m.split()
        await playhead(15); m.split()
        check(m.parts.count == 3 && !m.edited, "two splits → 3 parts, nothing deleted yet")
        await click(x(12)); check(m.selected == 10, "clicking the middle part selects it")
        m.toggleSelected()
        check(near(m.keptDuration, 25) && m.kept.count == 2, "Delete: 10–15 s removed, 25.00 s left (\(m.keptDuration))")

        print("3. Deleted parts")
        await click(x(12.5), 22 + 66 - 6)
        check(near(m.keptDuration, 25), "clicking inside the deleted part only moves the playhead")
        let deleted = m.parts.first { $0.removed }!
        let r = tv.restoreRect(deleted, geo())
        await click(r.midX, r.midY); check(m.state.removed.isEmpty, "↺ button restores it")
        m.undo(); check(m.state.removed.count == 1, "undo brings the deletion back")

        print("4. Adjusting")
        await drag(x(10), x(8)); check(m.state.splits.contains(8) && m.state.removed.contains(8), "dragging the cut line 10→8 s grows the deleted part")
        check(near(m.keptDuration, 23), "23.00 s left (\(m.keptDuration))")
        await drag(x(0) + 6, x(3)); check(near(m.state.trimIn, 3), "left trim handle → 3 s")
        await drag(x(30) - 6, x(27)); check(near(m.state.trimOut, 27), "right trim handle → 27 s")
        check(near(m.keptDuration, (8 - 3) + (27 - 15)), "17.00 s left (\(m.keptDuration))")

        print("5. Rules that prevent accidents")
        let splitsBefore = m.state.splits.count
        await playhead(15.02); m.split(); check(m.state.splits.count == splitsBefore, "can't split right on top of an existing cut")
        await playhead(11); m.split(); check(m.state.removed.contains(11), "splitting inside a deleted part keeps both halves deleted")
        m.undo()

        print("6. Undo / redo")
        m.undo(); m.undo(); m.undo()
        check(near(m.state.trimIn, 0) && near(m.state.trimOut, 30) && m.state.splits.contains(10), "undo ×3 → back to the first deletion")
        m.redo(); m.redo(); m.redo(); check(near(m.keptDuration, 17), "redo ×3 → 17 s edit again")

        print("7. Playback skips deleted parts and loops in the trim")
        m.playing = true
        m.onTime(8.1); await settle(); check(near(m.current, 15, 0.05), "playing into the deleted part jumps to 15 s")
        m.onTime(27.05); await settle(); check(near(m.current, 3, 0.05), "reaching the trim end loops to 3 s")
        m.playing = false; m.player.pause()

        print("8. Only-part guard")
        let g2 = EditorModel(url: url)
        for _ in 0..<50 where g2.duration == 0 { try await Task.sleep(nanoseconds: 100_000_000) }
        g2.toggleSelected(); check(!g2.edited, "can't delete the whole clip")

        print("9. Zoom precision")
        m.setZoom(8, anchor: 20); check(near(m.span, 3.75), "8× zoom shows 3.75 s")
        await playhead(20.5); m.split(); check(m.state.splits.contains { near($0, 20.5, 0.001) }, "split lands exactly on 20.50 s")
        m.undo(); m.setZoom(1)

        print("10. Export")
        let o1 = outDir.appendingPathComponent("edit-original.mp4"), o2 = outDir.appendingPathComponent("edit-h264.mp4")
        try? FileManager.default.removeItem(at: o1); try? FileManager.default.removeItem(at: o2)
        let t0 = Date()
        try await Exporter.exportOriginal(url, to: o1, ranges: m.ranges) { _ in }
        let d1 = try await AVURLAsset(url: o1).load(.duration).seconds
        let a1 = try await AVURLAsset(url: o1).loadTracks(withMediaType: .audio).count
        check(d1 >= m.keptDuration - 0.02 && d1 <= m.keptDuration + 2.05 && a1 == 1,
              String(format: "Original: %.2f s with sound in %.1f s (edit %.2f s + keyframe lead-in)", d1, Date().timeIntervalSince(t0), m.keptDuration))
        try await Exporter.export(url, to: o2, ranges: m.ranges, resolution: .source, codec: .h264) { _ in }
        let d2 = try await AVURLAsset(url: o2).load(.duration).seconds
        let a2 = try await AVURLAsset(url: o2).loadTracks(withMediaType: .audio).count
        check(near(d2, m.keptDuration, 0.05) && a2 == 1, String(format: "H.264: %.2f s, frame-exact, with sound", d2))

        // Snapshot for a visual check
        m.selected = 15
        await playhead(18)
        let view = TimelineView(m: m).frame(width: W).padding(20).background(Theme.bg).environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        if let img = renderer.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            try png.write(to: outDir.appendingPathComponent("timeline.png"))
        }
        print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
