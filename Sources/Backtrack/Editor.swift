import AppKit
import AVKit
import SwiftUI

/// One piece of the clip between two split points.
struct Part: Equatable {
    let start: Double
    let end: Double
    let removed: Bool
    var length: Double { end - start }
}

/// The whole edit as one value, so undo/redo is a stack of snapshots.
/// `removed` holds the start time of every deleted part (parts are identified by where they start).
struct EditState: Equatable {
    var trimIn: Double
    var trimOut: Double
    var splits: [Double]
    var removed: Set<Double>
}

/// Simple editing: trim the ends with handles, Split at the playhead, select a part, Delete it.
/// Clicking or dragging on the strip only ever moves the playhead.
@MainActor
final class EditorModel: ObservableObject {
    let url: URL
    let player: AVPlayer
    @Published var duration: Double = 0
    @Published var current: Double = 0
    @Published var playing = false
    @Published var state = EditState(trimIn: 0, trimOut: 0, splits: [], removed: [])
    @Published var selected: Double?             // start time of the selected part
    @Published var thumbs: [(t: Double, img: NSImage)] = []
    @Published var exportProgress: Float?
    @Published var message: String?
    @Published var zoom: Double = 1
    @Published var viewStart: Double = 0
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    var fps: Double = 60
    private var undoStack: [EditState] = []
    private var redoStack: [EditState] = []
    private var dragOrigin: EditState?
    var dragMode: TimelineView.Mode = .idle
    private var observer: Any?
    private var keyMonitor: Any?

    init(url: URL) {
        self.url = url
        player = AVPlayer(url: url)
        player.actionAtItemEnd = .pause
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.onTime(t.seconds) }
        }
        Task { await load() }
    }

    func teardown() {
        if let observer { player.removeTimeObserver(observer) }
        observer = nil
        player.pause()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    private func load() async {
        let asset = AVURLAsset(url: url)
        guard let d = try? await asset.load(.duration) else { return }
        duration = d.seconds
        state = EditState(trimIn: 0, trimOut: duration, splits: [], removed: [])
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let r = try? await track.load(.nominalFrameRate), r > 0 { fps = Double(r) }

        let gen = AVAssetImageGenerator(asset: asset)
        gen.maximumSize = CGSize(width: 220, height: 124)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        let n = max(12, min(60, Int(duration / 2)))
        let times = (0..<n).map { CMTime(seconds: duration * (Double($0) + 0.5) / Double(n), preferredTimescale: 600) }
        var out: [(Double, NSImage)] = []
        for await r in gen.images(for: times) {
            if let cg = try? r.image {
                out.append((r.requestedTime.seconds, NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))))
                if out.count % 8 == 0 { thumbs = out }
            }
        }
        thumbs = out
    }

    // MARK: derived

    var minLen: Double { 3 / fps }
    var span: Double { max(0.001, duration / zoom) }

    /// Every part between split points, in order.
    var parts: [Part] {
        let b = [0] + state.splits.sorted() + [duration]
        return zip(b, b.dropFirst()).map { Part(start: $0, end: $1, removed: state.removed.contains($0)) }
    }

    /// What survives: non-deleted parts, clipped to the trim.
    var kept: [ClosedRange<Double>] {
        var out: [ClosedRange<Double>] = []
        for p in parts where !p.removed {
            let s = max(p.start, state.trimIn), e = min(p.end, state.trimOut)
            guard e - s >= 0.5 / fps else { continue }
            if let last = out.last, abs(last.upperBound - s) < 1e-6 { out[out.count - 1] = last.lowerBound...e }   // merge touching
            else { out.append(s...e) }
        }
        return out
    }
    var keptDuration: Double { kept.reduce(0) { $0 + $1.upperBound - $1.lowerBound } }
    var edited: Bool {
        state.trimIn > 0.001 || state.trimOut < duration - 0.001 || !state.removed.isEmpty
    }
    var removedCount: Int { parts.filter { $0.removed && $0.end > state.trimIn && $0.start < state.trimOut }.count }

    func part(at t: Double) -> Part? { parts.first { t >= $0.start && t < $0.end } ?? parts.last }
    var selectedPart: Part? { selected.flatMap { s in parts.first { $0.start == s } } }

    func snap(_ t: Double) -> Double { max(0, min(duration, (t * fps).rounded() / fps)) }

    // MARK: playback

    private var chaseTarget: CMTime?
    private var seeking = false
    var isSeeking: Bool { seeking }

    func onTime(_ t: Double) {
        guard !seeking else { return }
        current = t
        guard playing else { return }
        if zoom > 1, t > viewStart + span * 0.92 { viewStart = t - span * 0.08; clampView() }
        let eps = 0.5 / fps
        if t >= state.trimOut - eps || t < state.trimIn - eps { loopToStart(); return }
        if let p = part(at: t + eps), p.removed {
            if p.end >= state.trimOut - eps { loopToStart() } else { seek(p.end) }
        }
    }

    private func loopToStart() {
        guard let first = kept.first else { return }
        seek(first.lowerBound)
    }

    func togglePlay() {
        if playing { player.pause(); playing = false; return }
        let eps = 0.5 / fps
        let inside = kept.contains { current >= $0.lowerBound - eps && current < $0.upperBound - eps }
        if !inside, let next = kept.first(where: { $0.lowerBound >= current }) ?? kept.first { seek(next.lowerBound) }
        player.play(); playing = true
    }

    /// Coalesced seeking: only the newest target is kept while a seek is in flight, so scrubbing
    /// never queues up dozens of seeks.
    func seek(_ t: Double, precise: Bool = true) {
        let c = max(0, min(duration, t))
        current = c
        chaseTarget = CMTime(seconds: c, preferredTimescale: 60_000)
        if !seeking { runSeek(precise: precise) }
    }

    private func runSeek(precise: Bool) {
        guard let target = chaseTarget else { seeking = false; return }
        seeking = true
        let tol = precise ? CMTime.zero : CMTime(value: 1, timescale: 30)
        player.seek(to: target, toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.chaseTarget == target { self.chaseTarget = nil; self.seeking = false } else { self.runSeek(precise: precise) }
            }
        }
    }

    func step(_ frames: Int) {
        if playing { player.pause(); playing = false }
        seek(snap(current + Double(frames) / fps))
        ensureVisible(current)
    }

    // MARK: zoom

    func clampView() { viewStart = max(0, min(max(0, duration - span), viewStart)) }
    func ensureVisible(_ t: Double) {
        guard zoom > 1 else { return }
        if t < viewStart || t > viewStart + span { viewStart = t - span / 2; clampView() }
    }
    func setZoom(_ z: Double, anchor: Double? = nil) {
        let a = anchor ?? current
        let frac = span > 0 ? (a - viewStart) / span : 0.5
        zoom = max(1, min(40, z))
        viewStart = a - frac * span
        clampView()
    }

    // MARK: edits

    private func checkpoint(_ before: EditState? = nil) {
        undoStack.append(before ?? state)
        if undoStack.count > 300 { undoStack.removeFirst() }
        redoStack.removeAll()
        canUndo = true; canRedo = false
    }

    func undo() {
        guard let last = undoStack.popLast() else { return }
        redoStack.append(state); state = last
        canUndo = !undoStack.isEmpty; canRedo = true
        validateSelection()
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(state); state = next
        canUndo = true; canRedo = !redoStack.isEmpty
        validateSelection()
    }

    private func validateSelection() {
        if let s = selected, !parts.contains(where: { $0.start == s }) { selected = nil }
    }

    /// Cut the clip in two at the playhead. Both halves keep the original part's state.
    func split() {
        let t = snap(current)
        guard t > minLen, t < duration - minLen,
              !state.splits.contains(where: { abs($0 - t) < minLen }) else {
            message = "Move the playhead away from the existing cut to split"
            return
        }
        checkpoint()
        let wasRemoved = part(at: t)?.removed ?? false
        state.splits.append(t)
        state.splits.sort()
        if wasRemoved { state.removed.insert(t) }
        selected = t                      // select the right-hand half — the usual next step is Delete
        message = nil
    }

    /// Delete the selected part (or restore it if it's already deleted).
    func toggleSelected() {
        guard let p = selectedPart ?? part(at: current) else { return }
        if !p.removed {
            // Don't allow deleting the last thing that's left.
            let remaining = kept.filter { !($0.lowerBound >= p.start - 1e-6 && $0.upperBound <= p.end + 1e-6) }
            if remaining.isEmpty { message = "That's the only part left"; return }
        }
        checkpoint()
        if p.removed { state.removed.remove(p.start) } else { state.removed.insert(p.start) }
        selected = p.start
        if playing { onTime(current) }
    }

    func restore(_ start: Double) {
        guard state.removed.contains(start) else { return }
        checkpoint()
        state.removed.remove(start)
    }

    func select(at t: Double) {
        selected = parts.count > 1 ? part(at: t)?.start : nil
    }

    func trimStartToPlayhead() {
        let t = snap(current)
        guard t < state.trimOut - minLen else { return }
        checkpoint(); state.trimIn = t
    }

    func trimEndToPlayhead() {
        let t = snap(current)
        guard t > state.trimIn + minLen else { return }
        checkpoint(); state.trimOut = t
    }

    func resetEdits() {
        guard edited || !state.splits.isEmpty else { return }
        checkpoint()
        state = EditState(trimIn: 0, trimOut: duration, splits: [], removed: [])
        selected = nil
    }

    // Live drags: one undo step per gesture.
    func beginDrag() {
        dragOrigin = state
        if playing { player.pause(); playing = false }
    }
    func endDrag() {
        if let o = dragOrigin, o != state { checkpoint(o) }
        dragOrigin = nil
    }
    func dragTrimIn(_ t: Double) {
        state.trimIn = snap(max(0, min(state.trimOut - minLen, t)))
        seek(state.trimIn, precise: false)
    }
    func dragTrimOut(_ t: Double) {
        state.trimOut = snap(min(duration, max(state.trimIn + minLen, t)))
        seek(state.trimOut, precise: false)
    }
    /// Move split `i` (index into the sorted splits) — the part it starts keeps its deleted state.
    func dragSplit(_ i: Int, _ t: Double) {
        var s = state.splits.sorted()
        guard s.indices.contains(i) else { return }
        let lo = (i > 0 ? s[i - 1] : 0) + minLen
        let hi = (i + 1 < s.count ? s[i + 1] : duration) - minLen
        let old = s[i], new = snap(max(lo, min(hi, t)))
        guard new != old else { return }
        s[i] = new
        state.splits = s
        if state.removed.remove(old) != nil { state.removed.insert(new) }
        if selected == old { selected = new }
        seek(new, precise: false)
    }

    // MARK: keys (no animation on any of these — they're used constantly)

    func installKeys() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, e.window?.identifier?.rawValue == "main",
                  !(e.window?.firstResponder is NSTextView) else { return e }
            let f = e.modifierFlags.intersection([.command, .option, .control, .shift])
            let ch = e.charactersIgnoringModifiers?.lowercased()
            if f == .command, ch == "z" { self.undo(); return nil }
            if f == [.command, .shift], ch == "z" { self.redo(); return nil }
            if f == .command, ch == "b" { self.split(); return nil }
            guard f.subtracting(.shift).isEmpty else { return e }
            let shift = f.contains(.shift)
            switch e.keyCode {
            case 49: self.togglePlay()                                          // space
            case 123: self.step(shift ? -Int(self.fps) : -1)                     // ←
            case 124: self.step(shift ? Int(self.fps) : 1)                       // →
            case 51, 117: self.toggleSelected()                                  // ⌫ ⌦
            case 53:                                                             // esc
                if self.selected != nil { self.selected = nil } else { return e }
            default:
                switch ch {
                case "s": self.split()
                case "i": self.trimStartToPlayhead()
                case "o": self.trimEndToPlayhead()
                case "=", "+": self.setZoom(self.zoom * 1.6)
                case "-": self.setZoom(self.zoom / 1.6)
                default: return e
                }
            }
            return nil
        }
    }

    // MARK: export

    var ranges: [CMTimeRange] {
        kept.map { CMTimeRange(start: CMTime(seconds: $0.lowerBound, preferredTimescale: 60_000),
                               end: CMTime(seconds: $0.upperBound, preferredTimescale: 60_000)) }
    }

    /// Lossless — the default everywhere. Saves next to the original, never over it.
    func saveAsNew(select: @escaping (URL) -> Void) {
        guard edited, exportProgress == nil else { return }
        let base = url.deletingPathExtension().lastPathComponent
        let dir = url.deletingLastPathComponent()
        var dest = dir.appendingPathComponent("\(base) edit.mp4")
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) { dest = dir.appendingPathComponent("\(base) edit \(n).mp4"); n += 1 }
        run(to: dest, quality: .original) { select(dest) }
    }

    func export(quality: ExportQuality) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + (edited ? " edit" : "") + ".mp4"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.canCreateDirectories = true
        presentPanel(panel) { [weak self] resp in
            guard resp == .OK, let dest = panel.url, let self else { return }
            guard dest.standardizedFileURL != self.url.standardizedFileURL else {
                self.message = "Choose a different name — that's the original clip"
                return
            }
            self.run(to: dest, quality: quality) { NSWorkspace.shared.activateFileViewerSelecting([dest]) }
        }
    }

    private func run(to dest: URL, quality: ExportQuality, done: @escaping () -> Void) {
        if playing { togglePlay() }
        exportProgress = 0
        message = nil
        let src = url, edited = edited, ranges = ranges
        // Write next to the destination under a hidden name, then move into place: a failed or
        // interrupted export can never replace an existing file with a broken one.
        let temp = dest.deletingLastPathComponent().appendingPathComponent(".\(dest.lastPathComponent).partial")
        Task {
            do {
                try? FileManager.default.removeItem(at: temp)
                if !edited && quality == .original {
                    try FileManager.default.copyItem(at: src, to: temp)       // nothing changed: exact copy
                } else if quality == .original {
                    try await Exporter.exportOriginal(src, to: temp, ranges: ranges) { p in
                        MainActor.assumeIsolated { if self.exportProgress != nil { self.exportProgress = p } }
                    }
                } else {
                    try await Exporter.export(src, to: temp, ranges: ranges, resolution: quality == .h264_720 ? .p720 : (quality == .h264_1080 ? .p1080 : .source),
                                              codec: .h264) { p in
                        MainActor.assumeIsolated { if self.exportProgress != nil { self.exportProgress = p } }
                    }
                }
                if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
                try FileManager.default.moveItem(at: temp, to: dest)
                exportProgress = nil
                message = "Saved \(dest.lastPathComponent)"
                Library.shared.refresh()
                done()
            } catch {
                try? FileManager.default.removeItem(at: temp)
                exportProgress = nil
                message = error.localizedDescription
            }
        }
    }
}

enum ExportQuality: String, CaseIterable, Identifiable {
    case original, h264, h264_1080, h264_720
    var id: String { rawValue }
    var label: String {
        switch self {
        case .original: "Original"
        case .h264: "H.264"
        case .h264_1080: "1080p"
        case .h264_720: "720p"
        }
    }
    var detail: String {
        switch self {
        case .original: "Exact original video and sound — no quality loss, takes seconds. Each part starts on the nearest keyframe (up to 1 s earlier)."
        case .h264: "Re-encoded to H.264 at the original resolution and a matching bitrate. Frame-exact cuts; plays everywhere."
        case .h264_1080: "H.264, scaled to 1080p. Frame-exact cuts."
        case .h264_720: "H.264, scaled to 720p — smallest file. Frame-exact cuts."
        }
    }
}

struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.player = player
        v.controlsStyle = .none
        v.videoGravity = .resizeAspect
        v.allowsVideoFrameAnalysis = false
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.black.cgColor
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) {}
}

struct EditorView: View {
    let clip: Clip
    @EnvironmentObject var model: AppModel
    @StateObject private var m: EditorModel
    @Local private var showExport = false
    @Local private var quality: ExportQuality = .original

    init(clip: Clip) {
        self.clip = clip
        _m = StateObject(wrappedValue: EditorModel(url: clip.url))
    }

    var body: some View {
        VStack(spacing: 0) {
            DetailHeader(clip: clip, subtitle: subtitle, onTrash: { m.teardown() })

            PlayerSurface(player: m.player)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.06)))
                .contentShape(Rectangle())
                .onTapGesture { m.togglePlay() }
                .padding(.horizontal, 28)

            transport.padding(.horizontal, 28).padding(.top, 16).frame(height: 62)
            TimelineView(m: m).padding(.horizontal, 28)
            footer.padding(.horizontal, 28).padding(.top, 14).padding(.bottom, 22)
        }
        .onAppear { m.installKeys() }
        .onDisappear { m.teardown() }
    }

    var subtitle: String {
        "\(clip.date.formatted(date: .abbreviated, time: .shortened)) · \(Int(m.fps.rounded())) fps · \(formatBytes(clip.size))"
    }

    var transport: some View {
        HStack(spacing: 14) {
            Button { m.togglePlay() } label: {
                Image(systemName: m.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 14)).foregroundStyle(.black)
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(Theme.text))
            }.buttonStyle(PressStyle()).help("Play / pause (Space)")

            HStack(spacing: 6) {
                Text(timecode(m.current)).font(Theme.mono(13, .medium)).foregroundStyle(Theme.text)
                Text("/").foregroundStyle(Theme.faint)
                Text(timecode(m.duration)).font(Theme.mono(13)).foregroundStyle(Theme.faint)
            }

            Spacer(minLength: 12)

            HStack(spacing: 2) {
                ToolChip(symbol: "scissors", label: "Split", key: "S", action: m.split)
                ToolChip(symbol: m.selectedPart?.removed == true ? "arrow.uturn.backward" : "trash",
                         label: m.selectedPart?.removed == true ? "Restore part" : "Delete part", key: "⌫",
                         tint: m.selectedPart != nil && m.selectedPart?.removed != true ? Theme.rec : nil,
                         action: m.toggleSelected)
                Rectangle().fill(Color.white.opacity(0.08)).frame(width: 1, height: 18).padding(.horizontal, 6)
                ToolChip(symbol: "arrow.right.to.line", label: "Trim start", key: "I", action: m.trimStartToPlayhead)
                ToolChip(symbol: "arrow.left.to.line", label: "Trim end", key: "O", action: m.trimEndToPlayhead)
                Rectangle().fill(Color.white.opacity(0.08)).frame(width: 1, height: 18).padding(.horizontal, 6)
                CircleButton(symbol: "arrow.uturn.backward", help: "Undo (⌘Z)", tint: m.canUndo ? Theme.text : Theme.faint, size: 30, action: m.undo)
                    .disabled(!m.canUndo)
                CircleButton(symbol: "arrow.uturn.forward", help: "Redo (⇧⌘Z)", tint: m.canRedo ? Theme.text : Theme.faint, size: 30, action: m.redo)
                    .disabled(!m.canRedo)
            }
            .padding(4)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.05)))

            Spacer(minLength: 12)

            HStack(spacing: 2) {
                CircleButton(symbol: "minus.magnifyingglass", help: "Zoom out (−)", tint: m.zoom > 1 ? Theme.text : Theme.faint, size: 28) {
                    m.setZoom(m.zoom / 1.6)
                }.disabled(m.zoom <= 1)
                CircleButton(symbol: "plus.magnifyingglass", help: "Zoom in (+) — or pinch the timeline", tint: Theme.text, size: 28) {
                    m.setZoom(m.zoom * 1.6)
                }
            }

            VStack(alignment: .trailing, spacing: 1) {
                Text(timecode(m.keptDuration)).font(Theme.mono(13, .semibold))
                    .foregroundStyle(m.edited ? Theme.trim : Theme.sub)
                Text(summary).font(.system(size: 11)).foregroundStyle(Theme.faint)
            }
            .frame(minWidth: 96, alignment: .trailing)
        }
    }

    var summary: String {
        guard m.edited else { return m.parts.count > 1 ? "\(m.parts.count) parts" : "Full length" }
        let trimmed = m.state.trimIn > 0.001 || m.state.trimOut < m.duration - 0.001
        let n = m.removedCount
        return [trimmed ? "trimmed" : nil, n > 0 ? "\(n) deleted" : nil].compactMap { $0 }.joined(separator: " · ")
    }

    var footer: some View {
        HStack(spacing: 10) {
            if let p = m.exportProgress {
                Ring(progress: Double(p), size: 14)
                Text("Saving \(Int(p * 100))%").font(.system(size: 12)).foregroundStyle(Theme.sub)
            } else if let msg = m.message {
                Text(msg).font(.system(size: 12)).foregroundStyle(Theme.sub).lineLimit(1)
            } else {
                Text("S splits at the playhead · click a part, then ⌫ to delete it · drag the yellow handles to trim")
                    .font(.system(size: 12)).foregroundStyle(Theme.faint).lineLimit(1)
            }
            Spacer()
            if m.edited || !m.state.splits.isEmpty {
                Button("Revert") { m.resetEdits() }.buttonStyle(GhostButtonStyle(fg: Theme.sub))
            }
            Button("Export…") { showExport = true }
                .buttonStyle(GhostButtonStyle())
                .disabled(m.exportProgress != nil)
                .popover(isPresented: $showExport, arrowEdge: .top) { exportPopover }
            Button(m.exportProgress != nil ? "Saving…" : "Save as new clip") { m.saveAsNew { model.selectedClip = $0 } }
                .buttonStyle(PrimaryButtonStyle(fill: m.edited ? Theme.trim : Color.white.opacity(0.08), fg: m.edited ? .black : Theme.faint))
                .disabled(!m.edited || m.exportProgress != nil)
                .help("Saves your edit in original quality next to this clip")
        }
    }

    var exportPopover: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Export").font(.system(size: 14, weight: .semibold))
            Segmented(selection: $quality, options: ExportQuality.allCases.map { ($0, $0.label) })
            Text(quality.detail)
                .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(m.edited ? "Exports your edit · \(timecode(m.keptDuration))" : "Exports the whole clip · \(timecode(m.duration))")
                .font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.sub)
            HStack {
                Spacer()
                Button("Choose location…") {
                    showExport = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { m.export(quality: quality) }
                }.buttonStyle(PrimaryButtonStyle())
            }
        }
        .padding(18).frame(width: 340)
        .preferredColorScheme(.dark)
    }
}

struct ToolChip: View {
    let symbol: String
    let label: String
    let key: String
    var tint: Color? = nil
    let action: () -> Void
    @Local private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 11.5, weight: .medium))
                Text(label).font(.system(size: 12, weight: .medium))
                Text(key).font(.system(size: 10.5, weight: .medium, design: .rounded)).foregroundStyle(Theme.faint)
            }
            .foregroundStyle(tint ?? (hover ? Theme.text : Theme.sub))
            .padding(.horizontal, 10).frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(hover ? 0.08 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .onHover { hover = $0 }
        .help("\(label)  (\(key))")
    }
}

// MARK: timeline

/// Ruler + filmstrip + parts + trim handles + playhead in one Canvas with one gesture.
/// Grab priority: trim handles, split lines, the restore button; anything else moves the playhead.
struct TimelineView: View {
    @ObservedObject var m: EditorModel
    private let rulerH: CGFloat = 22
    private let stripH: CGFloat = 66
    private let overviewH: CGFloat = 14
    private let handleW: CGFloat = 12
    @Local private var hoverX: CGFloat? = nil
    @Local private var pinchBase: Double? = nil
    private var mode: Mode {
        get { m.dragMode }
        nonmutating set { m.dragMode = newValue }
    }

    enum Mode: Equatable { case idle, pending, scrub, trimIn, trimOut, split(Int), restore(Double), pan }

    var body: some View {
        GeometryReader { g in
            let geo = Geo(W: g.size.width, viewStart: m.viewStart, span: m.span, duration: m.duration)
            Canvas { ctx, _ in draw(ctx, geo) }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { v in changed(start: v.startLocation, location: v.location, translation: v.translation, geo) }
                    .onEnded { v in ended(location: v.location, geo) })
                .simultaneousGesture(MagnifyGesture().onChanged { v in
                    if pinchBase == nil { pinchBase = m.zoom }
                    m.setZoom((pinchBase ?? 1) * v.magnification, anchor: hoverX.map { geo.t($0) })
                }.onEnded { _ in pinchBase = nil })
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let p):
                        hoverX = p.y > rulerH + stripH ? nil : p.x
                        if mode == .idle { cursor(for: p, geo).set() }
                    case .ended:
                        hoverX = nil
                        NSCursor.arrow.set()
                    }
                }
        }
        .frame(height: rulerH + stripH + overviewH + 6)
    }

    struct Geo {
        let W: CGFloat, viewStart: Double, span: Double, duration: Double
        func x(_ t: Double) -> CGFloat { CGFloat((t - viewStart) / span) * W }
        func t(_ x: CGFloat) -> Double { max(0, min(duration, viewStart + Double(x / W) * span)) }
        func ox(_ t: Double) -> CGFloat { duration > 0 ? CGFloat(t / duration) * W : 0 }
    }

    // MARK: hit testing

    private var stripTop: CGFloat { rulerH }
    private var stripBottom: CGFloat { rulerH + stripH }

    func restoreRect(_ p: Part, _ g: Geo) -> CGRect {
        let cx = (g.x(p.start) + g.x(p.end)) / 2
        return CGRect(x: cx - 12, y: stripTop + stripH / 2 - 12, width: 24, height: 24)
    }

    func hit(_ pt: CGPoint, _ g: Geo) -> Mode {
        if pt.y > stripBottom + 2 { return m.zoom > 1 ? .pan : .scrub }
        if pt.y < stripTop { return .scrub }
        let s = m.state
        for p in m.parts where p.removed && g.x(p.end) - g.x(p.start) > 34 && restoreRect(p, g).insetBy(dx: -4, dy: -4).contains(pt) {
            return .restore(p.start)
        }
        if abs(pt.x - (g.x(s.trimIn) + handleW / 2)) <= handleW { return .trimIn }
        if abs(pt.x - (g.x(s.trimOut) - handleW / 2)) <= handleW { return .trimOut }
        for (i, x) in s.splits.sorted().enumerated() where abs(pt.x - g.x(x)) <= 6 { return .split(i) }
        return .pending
    }

    private func cursor(for p: CGPoint, _ g: Geo) -> NSCursor {
        switch hit(p, g) {
        case .trimIn, .trimOut, .split: return .resizeLeftRight
        case .restore: return .pointingHand
        case .pan: return .openHand
        default: return .arrow
        }
    }

    /// Snap to the playhead and other edges within 7 pt, never to the thing being dragged.
    private func snapped(_ t: Double, _ g: Geo, ignore: Double? = nil) -> Double {
        let targets = [m.current, m.state.trimIn, m.state.trimOut] + m.state.splits
        let x = g.x(t)
        let best = targets.filter { $0 != ignore }.min { abs(g.x($0) - x) < abs(g.x($1) - x) }
        if let best, abs(g.x(best) - x) <= 7 { return best }
        return t
    }

    // MARK: gesture

    func changed(start: CGPoint, location: CGPoint, translation: CGSize, _ g: Geo) {
        if mode == .idle {
            let h = hit(start, g)
            switch h {
            case .trimIn, .trimOut, .split: m.beginDrag()
            case .scrub, .pending: if m.playing { m.togglePlay() }
            default: break
            }
            mode = h
        }
        let t = g.t(location.x)
        switch mode {
        case .pending:
            if abs(translation.width) > 4 { mode = .scrub; m.seek(t, precise: false) }
        case .scrub: m.seek(t, precise: false)
        case .trimIn: m.dragTrimIn(snapped(t, g, ignore: m.state.trimIn))
        case .trimOut: m.dragTrimOut(snapped(t, g, ignore: m.state.trimOut))
        case .split(let i):
            let cur = m.state.splits.sorted()[safe: i]
            m.dragSplit(i, snapped(t, g, ignore: cur))
        case .pan:
            m.viewStart = Double(location.x / g.W) * m.duration - m.span / 2
            m.clampView()
        default: break
        }
    }

    func ended(location: CGPoint, _ g: Geo) {
        let t = g.t(location.x)
        switch mode {
        case .pending:
            // A click: move the playhead there and select the part under it. Never edits.
            m.seek(m.snap(t))
            m.select(at: t)
        case .restore(let s):
            if let p = m.parts.first(where: { $0.start == s }), restoreRect(p, g).insetBy(dx: -6, dy: -6).contains(location) {
                m.restore(s)
            }
        case .scrub: m.seek(m.snap(t))
        case .trimIn, .trimOut, .split: m.endDrag()
        default: break
        }
        mode = .idle
    }

    // MARK: drawing

    private func draw(_ ctx: GraphicsContext, _ g: Geo) {
        guard m.duration > 0 else { return }
        let W = g.W
        let strip = CGRect(x: 0, y: stripTop, width: W, height: stripH)
        let s = m.state

        // Ruler
        let pxPerSec = W / CGFloat(m.span)
        let steps: [Double] = [0.1, 0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600]
        let major = steps.first { CGFloat($0) * pxPerSec >= 80 } ?? 1200
        let minor = major / 5
        var tt = (m.viewStart / minor).rounded(.down) * minor
        while tt <= m.viewStart + m.span + minor {
            let px = g.x(tt)
            let isMajor = abs(tt / major - (tt / major).rounded()) < 1e-6
            ctx.fill(Path(CGRect(x: px, y: isMajor ? 12 : 16, width: 1, height: isMajor ? 8 : 4)),
                     with: .color(isMajor ? Theme.sub.opacity(0.8) : Theme.faint.opacity(0.5)))
            if isMajor {
                ctx.draw(Text(major < 1 ? String(format: "%.1fs", tt) : AppModel.mmss(tt)).font(Theme.mono(9.5)).foregroundColor(Theme.faint),
                         at: CGPoint(x: px + 3, y: 6), anchor: .leading)
            }
            tt += minor
        }

        ctx.drawLayer { l in
            l.clip(to: Path(roundedRect: strip, cornerRadius: 8, style: .continuous))
            l.fill(Path(strip), with: .color(Theme.surface))
            // Filmstrip
            let n = max(1, m.thumbs.count)
            let tileW = W * CGFloat(m.zoom) / CGFloat(n)
            for (i, th) in m.thumbs.enumerated() {
                let x0 = g.x(m.duration * Double(i) / Double(n))
                guard x0 + tileW >= 0, x0 <= W else { continue }
                let tile = CGRect(x: x0, y: stripTop, width: tileW + 0.5, height: stripH)
                let sz = th.img.size
                let scale = max(tile.width / max(1, sz.width), tile.height / max(1, sz.height))
                let dw = sz.width * scale, dh = sz.height * scale
                l.drawLayer { tl in
                    tl.clip(to: Path(tile))
                    tl.draw(Image(nsImage: th.img), in: CGRect(x: tile.midX - dw / 2, y: tile.midY - dh / 2, width: dw, height: dh))
                }
            }
            // Outside the trim: dimmed
            l.fill(Path(CGRect(x: 0, y: stripTop, width: max(0, g.x(s.trimIn)), height: stripH)), with: .color(.black.opacity(0.68)))
            l.fill(Path(CGRect(x: g.x(s.trimOut), y: stripTop, width: max(0, W - g.x(s.trimOut)), height: stripH)), with: .color(.black.opacity(0.68)))

            // Deleted parts: dark + red hatch
            for p in m.parts where p.removed {
                let r = CGRect(x: g.x(p.start), y: stripTop, width: max(1, g.x(p.end) - g.x(p.start)), height: stripH)
                l.fill(Path(r), with: .color(.black.opacity(0.74)))
                var hatch = Path()
                var sx = r.minX - stripH
                while sx < r.maxX { hatch.move(to: CGPoint(x: sx, y: r.maxY)); hatch.addLine(to: CGPoint(x: sx + stripH, y: r.minY)); sx += 8 }
                l.drawLayer { hl in
                    hl.clip(to: Path(r))
                    hl.stroke(hatch, with: .color(Theme.rec.opacity(0.4)), lineWidth: 1)
                }
            }

            // Selected part: white outline
            if let p = m.selectedPart {
                let r = CGRect(x: g.x(p.start), y: stripTop, width: g.x(p.end) - g.x(p.start), height: stripH)
                l.fill(Path(r), with: .color(.white.opacity(p.removed ? 0.04 : 0.10)))
                l.stroke(Path(roundedRect: r.insetBy(dx: 1.25, dy: 1.25), cornerRadius: 4), with: .color(.white), lineWidth: 2.5)
            }
        }

        // Split lines (white, with a grab knob)
        for x in s.splits {
            let px = g.x(x)
            guard px > -4, px < W + 4 else { continue }
            ctx.fill(Path(CGRect(x: px - 1, y: stripTop - 4, width: 2, height: stripH + 8)), with: .color(Theme.text))
            ctx.fill(Path(roundedRect: CGRect(x: px - 4, y: stripTop - 8, width: 8, height: 6), cornerRadius: 1.5), with: .color(Theme.text))
        }

        // Restore buttons on deleted parts
        for p in m.parts where p.removed && g.x(p.end) - g.x(p.start) > 34 {
            let r = restoreRect(p, g)
            ctx.fill(Path(ellipseIn: r), with: .color(Color(hex: 0x2A2A2F)))
            ctx.stroke(Path(ellipseIn: r), with: .color(.white.opacity(0.15)), lineWidth: 1)
            ctx.draw(Image(systemName: "arrow.uturn.backward").resizable(), in: r.insetBy(dx: 7, dy: 7))
            if g.x(p.end) - g.x(p.start) > 110 {
                ctx.draw(Text("Deleted \(String(format: "%.1f", p.length))s").font(.system(size: 10, weight: .medium)).foregroundColor(Theme.rec),
                         at: CGPoint(x: r.midX, y: r.maxY + 10), anchor: .center)
            }
        }

        // Trim frame + handles
        let xi = g.x(s.trimIn), xo = g.x(s.trimOut)
        if xo > xi {
            ctx.fill(Path(CGRect(x: xi, y: stripTop, width: xo - xi, height: 2.5)), with: .color(Theme.trim))
            ctx.fill(Path(CGRect(x: xi, y: stripBottom - 2.5, width: xo - xi, height: 2.5)), with: .color(Theme.trim))
        }
        for (x, left) in [(xi, true), (xo - handleW, false)] where x > -handleW && x < W + handleW {
            let r = CGRect(x: x, y: stripTop, width: handleW, height: stripH)
            ctx.fill(Path(roundedRect: r, cornerRadii: RectangleCornerRadii(topLeading: left ? 6 : 0, bottomLeading: left ? 6 : 0,
                                                                            bottomTrailing: left ? 0 : 6, topTrailing: left ? 0 : 6)),
                     with: .color(Theme.trim))
            ctx.fill(Path(roundedRect: CGRect(x: r.midX - 1, y: r.midY - 9, width: 2, height: 18), cornerRadius: 1), with: .color(.black.opacity(0.5)))
        }

        // Hover readout
        if let hx = hoverX, mode == .idle {
            ctx.fill(Path(CGRect(x: hx - 0.5, y: stripTop, width: 1, height: stripH)), with: .color(.white.opacity(0.3)))
            ctx.draw(Text(timecode(g.t(hx))).font(Theme.mono(9.5, .medium)).foregroundColor(Theme.text),
                     at: CGPoint(x: min(max(hx, 30), W - 30), y: 6), anchor: .center)
        }

        // Playhead (yellow so it never reads as a split line)
        let px = g.x(m.current)
        if px >= -2 && px <= W + 2 {
            ctx.fill(Path(CGRect(x: px - 1, y: 4, width: 2, height: stripBottom - 2)), with: .color(Theme.trim))
            var head = Path()
            head.move(to: CGPoint(x: px - 6, y: 0)); head.addLine(to: CGPoint(x: px + 6, y: 0)); head.addLine(to: CGPoint(x: px, y: 8))
            ctx.fill(head, with: .color(Theme.trim))
        }

        // Overview bar when zoomed
        let oy = stripBottom + 6
        if m.zoom > 1 {
            ctx.fill(Path(roundedRect: CGRect(x: 0, y: oy + 3, width: W, height: 6), cornerRadius: 3), with: .color(.white.opacity(0.07)))
            for p in m.parts where p.removed {
                ctx.fill(Path(CGRect(x: g.ox(p.start), y: oy + 3, width: max(1, g.ox(p.end) - g.ox(p.start)), height: 6)), with: .color(Theme.rec.opacity(0.6)))
            }
            let vr = CGRect(x: g.ox(m.viewStart), y: oy + 1, width: max(8, g.ox(m.viewStart + m.span) - g.ox(m.viewStart)), height: 10)
            ctx.fill(Path(roundedRect: vr, cornerRadius: 4), with: .color(.white.opacity(0.22)))
            ctx.fill(Path(CGRect(x: g.ox(m.current) - 0.5, y: oy, width: 1, height: 12)), with: .color(Theme.trim))
        }
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
