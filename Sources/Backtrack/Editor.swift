import AppKit
import AVKit
import SwiftUI

/// A removed section in the middle of a clip.
struct Cut: Identifiable, Equatable {
    var id = UUID()
    var start: Double
    var end: Double
    var length: Double { end - start }
}

/// The whole edit, as one value so undo/redo is a simple stack of snapshots.
struct EditState: Equatable {
    var trimIn: Double
    var trimOut: Double
    var cuts: [Cut]
}

/// Editing model: trim the ends with handles, remove middle sections by selecting them.
/// A plain click only ever moves the playhead — nothing is edited by accident.
@MainActor
final class EditorModel: ObservableObject {
    let url: URL
    let player: AVPlayer
    @Published var duration: Double = 0
    @Published var current: Double = 0
    @Published var playing = false
    @Published var state = EditState(trimIn: 0, trimOut: 0, cuts: [])
    @Published var selection: ClosedRange<Double>?
    @Published var thumbs: [(t: Double, img: NSImage)] = []
    @Published var exportProgress: Float?
    @Published var message: String?
    @Published var zoom: Double = 1          // 1 = whole clip fits the timeline
    @Published var viewStart: Double = 0     // left edge (seconds) when zoomed in
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    var fps: Double = 60
    private var undoStack: [EditState] = []
    private var redoStack: [EditState] = []
    private var dragOrigin: EditState?
    /// Timeline gesture state (lives here so it survives view updates and can be unit-tested).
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
        state = EditState(trimIn: 0, trimOut: duration, cuts: [])
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let r = try? await track.load(.nominalFrameRate), r > 0 { fps = Double(r) }

        let gen = AVAssetImageGenerator(asset: asset)
        gen.maximumSize = CGSize(width: 220, height: 124)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        let n = max(12, min(60, Int(duration / 2)))
        let times = (0..<n).map { CMTime(seconds: duration * (Double($0) + 0.5) / Double(n), preferredTimescale: 600) }
        var out: [(Double, NSImage)] = []
        for await r in gen.images(for: times) {
            if let cg = try? r.image {
                out.append((r.requestedTime.seconds, NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))))
                if out.count % 8 == 0 { thumbs = out }   // fill in progressively
            }
        }
        thumbs = out
    }

    // MARK: derived

    var minLen: Double { 2 / fps }
    var span: Double { max(0.001, duration / zoom) }

    /// What survives the edit, in order.
    var kept: [ClosedRange<Double>] {
        var out: [ClosedRange<Double>] = []
        var cursor = state.trimIn
        for c in state.cuts.sorted(by: { $0.start < $1.start }) where c.end > state.trimIn && c.start < state.trimOut {
            let s = max(c.start, state.trimIn), e = min(c.end, state.trimOut)
            if s > cursor { out.append(cursor...s) }
            cursor = max(cursor, e)
        }
        if state.trimOut > cursor { out.append(cursor...state.trimOut) }
        return out.filter { $0.upperBound - $0.lowerBound >= 0.5 / fps }
    }
    var keptDuration: Double { kept.reduce(0) { $0 + $1.upperBound - $1.lowerBound } }
    var edited: Bool { state.trimIn > 0.001 || state.trimOut < duration - 0.001 || !state.cuts.isEmpty }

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
        if let c = state.cuts.first(where: { t >= $0.start - eps && t < $0.end - eps }) {
            if c.end >= state.trimOut - eps { loopToStart() } else { seek(c.end) }
        }
    }

    private func loopToStart() {
        guard let first = kept.first else { return }
        seek(first.lowerBound)
    }

    func togglePlay() {
        if playing {
            player.pause(); playing = false
            return
        }
        let eps = 0.5 / fps
        let inside = kept.contains { current >= $0.lowerBound - eps && current < $0.upperBound - eps }
        if !inside {
            // Jump to the next kept part after the playhead, or the first one.
            let next = kept.first { $0.lowerBound >= current } ?? kept.first
            if let next { seek(next.lowerBound) }
        }
        player.play(); playing = true
    }

    /// Coalesced seeking: while a seek is in flight, only the latest target is kept, so dragging
    /// the playhead never queues up dozens of seeks (that's what made scrubbing feel sticky).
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

    // MARK: zoom / view

    func clampView() { viewStart = max(0, min(max(0, duration - span), viewStart)) }
    func ensureVisible(_ t: Double) {
        guard zoom > 1 else { return }
        if t < viewStart || t > viewStart + span { viewStart = t - span / 2; clampView() }
    }
    /// Zoom keeping `anchor` (seconds) under the same spot on screen.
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
        selection = nil
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(state); state = next
        canUndo = true; canRedo = !redoStack.isEmpty
        selection = nil
    }

    func setSelection(_ a: Double, _ b: Double) {
        let lo = snap(min(a, b)), hi = snap(max(a, b))
        selection = hi - lo >= minLen ? lo...hi : nil
    }

    func clearSelection() { selection = nil }

    /// Remove the selected section (or restore if it's exactly an existing cut).
    func removeSelection() {
        guard let sel = selection else { return }
        let lo = max(sel.lowerBound, state.trimIn), hi = min(sel.upperBound, state.trimOut)
        guard hi - lo >= minLen else { selection = nil; return }
        var next = state
        next.cuts.append(Cut(start: lo, end: hi))
        next.cuts = Self.normalized(next.cuts)
        if Self.keptLength(next, fps: fps) < minLen { message = "That would remove everything"; return }
        checkpoint()
        state = next
        selection = nil
        if playing { onTime(current) }
    }

    /// Keep only the selection (trim both ends to it).
    func keepSelection() {
        guard let sel = selection else { return }
        checkpoint()
        state.trimIn = sel.lowerBound
        state.trimOut = sel.upperBound
        state.cuts = state.cuts.filter { $0.end > sel.lowerBound && $0.start < sel.upperBound }
        selection = nil
        seek(sel.lowerBound)
    }

    func restoreCut(_ id: UUID) {
        checkpoint()
        state.cuts.removeAll { $0.id == id }
    }

    func trimStartToPlayhead() {
        let t = snap(current)
        guard t < state.trimOut - minLen else { return }
        checkpoint()
        state.trimIn = t
    }

    func trimEndToPlayhead() {
        let t = snap(current)
        guard t > state.trimIn + minLen else { return }
        checkpoint()
        state.trimOut = t
    }

    func resetEdits() {
        guard edited else { return }
        checkpoint()
        state = EditState(trimIn: 0, trimOut: duration, cuts: [])
        selection = nil
    }

    // Live drags: one undo step per gesture.
    func beginDrag() {
        dragOrigin = state
        if playing { player.pause(); playing = false }
    }
    func endDrag() {
        if let o = dragOrigin, o != state { checkpoint(o); state.cuts = Self.normalized(state.cuts) }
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
    func dragCutEdge(_ id: UUID, start: Bool, _ t: Double) {
        guard let i = state.cuts.firstIndex(where: { $0.id == id }) else { return }
        if start { state.cuts[i].start = snap(max(0, min(state.cuts[i].end - minLen, t))) }
        else { state.cuts[i].end = snap(min(duration, max(state.cuts[i].start + minLen, t))) }
        seek(start ? state.cuts[i].start : state.cuts[i].end, precise: false)
    }

    private static func normalized(_ cuts: [Cut]) -> [Cut] {
        var out: [Cut] = []
        for c in cuts.sorted(by: { $0.start < $1.start }) {
            if var last = out.last, c.start <= last.end + 1e-6 {
                last.end = max(last.end, c.end); out[out.count - 1] = last
            } else { out.append(c) }
        }
        return out
    }

    private static func keptLength(_ s: EditState, fps: Double) -> Double {
        var total = s.trimOut - s.trimIn
        for c in s.cuts { total -= max(0, min(c.end, s.trimOut) - max(c.start, s.trimIn)) }
        return total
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
            guard f.subtracting(.shift).isEmpty else { return e }
            let shift = f.contains(.shift)
            switch e.keyCode {
            case 49: self.togglePlay()                                          // space
            case 123: self.step(shift ? -Int(self.fps) : -1)                     // ←
            case 124: self.step(shift ? Int(self.fps) : 1)                       // →
            case 51, 117:                                                        // ⌫ ⌦
                if self.selection != nil { self.removeSelection() } else { return e }
            case 53:                                                             // esc
                if self.selection != nil { self.clearSelection() } else { return e }
            default:
                switch ch {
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

    func saveAsNew(select: @escaping (URL) -> Void) {
        guard edited, exportProgress == nil else { return }
        let base = url.deletingPathExtension().lastPathComponent
        let dir = url.deletingLastPathComponent()
        var dest = dir.appendingPathComponent("\(base) edit.mp4")
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) { dest = dir.appendingPathComponent("\(base) edit \(n).mp4"); n += 1 }
        run(to: dest, res: .source, codec: nil) { select(dest) }
    }

    func export(res: ExportResolution, codec: Codec) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + ".mp4"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.canCreateDirectories = true
        presentPanel(panel) { [weak self] resp in
            guard resp == .OK, let dest = panel.url, let self else { return }
            guard dest.standardizedFileURL != self.url.standardizedFileURL else {
                self.message = "Choose a different name — that's the original clip"
                return
            }
            self.run(to: dest, res: res, codec: codec) { NSWorkspace.shared.activateFileViewerSelecting([dest]) }
        }
    }

    private func run(to dest: URL, res: ExportResolution, codec: Codec?, done: @escaping () -> Void) {
        if playing { togglePlay() }
        exportProgress = 0
        message = nil
        let src = url, edited = edited, ranges = ranges
        Task {
            do {
                let srcCodec = await Exporter.codec(of: src)
                let c = codec ?? srcCodec
                if !edited && res == .source && c == srcCodec {
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.copyItem(at: src, to: dest)       // nothing changed: lossless copy
                } else {
                    try await Exporter.export(src, to: dest, ranges: ranges, resolution: res, codec: c) { p in
                        MainActor.assumeIsolated { if self.exportProgress != nil { self.exportProgress = p } }
                    }
                }
                exportProgress = nil
                message = "Saved \(dest.lastPathComponent)"
                Library.shared.refresh()
                done()
            } catch {
                exportProgress = nil
                message = error.localizedDescription
            }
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
        v.allowsVideoFrameAnalysis = false      // no Live Text button over gameplay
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
    @Local private var exportRes: ExportResolution = .source
    @Local private var exportCodec: Codec = .h264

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

            if let sel = m.selection {
                // Context bar: what you can do with the selected section.
                HStack(spacing: 8) {
                    Text("\(String(format: "%.2f", sel.upperBound - sel.lowerBound))s selected")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.sub)
                    Button { m.removeSelection() } label: {
                        Label("Remove section", systemImage: "scissors").labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(PrimaryButtonStyle(fill: Theme.rec, fg: .white))
                    .help("Cut this part out (⌫)")
                    Button("Keep only this") { m.keepSelection() }.buttonStyle(GhostButtonStyle())
                    CircleButton(symbol: "xmark", help: "Clear selection (Esc)", tint: Theme.sub, size: 28) { m.clearSelection() }
                }
            } else {
                HStack(spacing: 2) {
                    ToolChip(symbol: "arrow.right.to.line", label: "Trim start here", key: "I", action: m.trimStartToPlayhead)
                    ToolChip(symbol: "arrow.left.to.line", label: "Trim end here", key: "O", action: m.trimEndToPlayhead)
                    Rectangle().fill(Color.white.opacity(0.08)).frame(width: 1, height: 18).padding(.horizontal, 6)
                    CircleButton(symbol: "arrow.uturn.backward", help: "Undo (⌘Z)", tint: m.canUndo ? Theme.text : Theme.faint, size: 30, action: m.undo)
                        .disabled(!m.canUndo)
                    CircleButton(symbol: "arrow.uturn.forward", help: "Redo (⇧⌘Z)", tint: m.canRedo ? Theme.text : Theme.faint, size: 30, action: m.redo)
                        .disabled(!m.canRedo)
                }
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.05)))
            }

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
                Text(m.edited ? editSummary : "Full length")
                    .font(.system(size: 11)).foregroundStyle(Theme.faint)
            }
            .frame(minWidth: 96, alignment: .trailing)
        }
    }

    var editSummary: String {
        let n = m.state.cuts.count
        let trimmed = m.state.trimIn > 0.001 || m.state.trimOut < m.duration - 0.001
        return [trimmed ? "trimmed" : nil, n > 0 ? "\(n) cut\(n == 1 ? "" : "s")" : nil].compactMap { $0 }.joined(separator: " · ")
    }

    var footer: some View {
        HStack(spacing: 10) {
            if let p = m.exportProgress {
                Ring(progress: Double(p), size: 14)
                Text("Exporting \(Int(p * 100))%").font(.system(size: 12)).foregroundStyle(Theme.sub)
            } else if let msg = m.message {
                Text(msg).font(.system(size: 12)).foregroundStyle(Theme.sub).lineLimit(1)
            } else {
                Text("Drag across the strip to select a part to remove · drag the yellow handles to trim · click to move the playhead")
                    .font(.system(size: 12)).foregroundStyle(Theme.faint).lineLimit(1)
            }
            Spacer()
            if m.edited {
                Button("Revert") { m.resetEdits() }.buttonStyle(GhostButtonStyle(fg: Theme.sub))
            }
            Button("Export…") { showExport = true }
                .buttonStyle(GhostButtonStyle())
                .disabled(m.exportProgress != nil)
                .popover(isPresented: $showExport, arrowEdge: .top) { exportPopover }
            Button(m.exportProgress != nil ? "Saving…" : "Save as new clip") { m.saveAsNew { model.selectedClip = $0 } }
                .buttonStyle(PrimaryButtonStyle(fill: m.edited ? Theme.trim : Color.white.opacity(0.08), fg: m.edited ? .black : Theme.faint))
                .disabled(!m.edited || m.exportProgress != nil)
        }
    }

    var exportPopover: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Export").font(.system(size: 14, weight: .semibold))
            Segmented(selection: $exportRes, options: ExportResolution.allCases.map { ($0, $0.rawValue) })
            Segmented(selection: $exportCodec, options: [(.h264, "H.264"), (.hevc, "HEVC")])
            Text(m.edited ? "Exports your edit (\(timecode(m.keptDuration))), frame-accurate, same frame rate."
                          : "Exports the whole clip at its original frame rate.")
                .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Choose location…") {
                    showExport = false
                    DispatchQueue.main.async { m.export(res: exportRes, codec: exportCodec) }
                }.buttonStyle(PrimaryButtonStyle())
            }
        }
        .padding(18).frame(width: 300)
        .preferredColorScheme(.dark)
    }
}

struct ToolChip: View {
    let symbol: String
    let label: String
    let key: String
    let action: () -> Void
    @Local private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 11.5, weight: .medium))
                Text(label).font(.system(size: 12, weight: .medium))
                Text(key).font(.system(size: 10.5, weight: .medium, design: .rounded)).foregroundStyle(Theme.faint)
            }
            .foregroundStyle(hover ? Theme.text : Theme.sub)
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

/// Ruler + filmstrip + trim handles + cuts + selection + playhead, drawn in one Canvas with one
/// gesture so hit-testing is predictable: handles and cut edges win, a click seeks, a drag selects.
struct TimelineView: View {
    @ObservedObject var m: EditorModel
    private let rulerH: CGFloat = 22
    private let stripH: CGFloat = 66
    private let overviewH: CGFloat = 14
    private let handleW: CGFloat = 12
    private var mode: Mode {
        get { m.dragMode }
        nonmutating set { m.dragMode = newValue }
    }
    @Local private var hoverX: CGFloat? = nil
    @Local private var pinchBase: Double? = nil

    enum Mode: Equatable {
        case idle, pending, scrub, select(Double), trimIn, trimOut, cutEdge(UUID, Bool), restore(UUID), pan(Double)
    }

    var body: some View {
        GeometryReader { g in
            let W = g.size.width
            let geo = Geo(W: W, viewStart: m.viewStart, span: m.span, duration: m.duration)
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
        func ox(_ t: Double) -> CGFloat { duration > 0 ? CGFloat(t / duration) * W : 0 }   // overview bar
    }

    // MARK: hit testing

    private var stripTop: CGFloat { rulerH }
    private var stripBottom: CGFloat { rulerH + stripH }

    func restoreRect(_ c: Cut, _ g: Geo) -> CGRect {
        let cx = (g.x(c.start) + g.x(c.end)) / 2
        return CGRect(x: cx - 12, y: stripTop + stripH / 2 - 12, width: 24, height: 24)
    }

    private func hit(_ p: CGPoint, _ g: Geo) -> Mode {
        if p.y > stripBottom + 2 { return m.zoom > 1 ? .pan(g.t(0)) : .scrub }
        if p.y < stripTop { return .scrub }
        let s = m.state
        for c in s.cuts where g.x(c.end) - g.x(c.start) > 34 && restoreRect(c, g).insetBy(dx: -4, dy: -4).contains(p) {
            return .restore(c.id)
        }
        if abs(p.x - (g.x(s.trimIn) + handleW / 2)) <= handleW { return .trimIn }
        if abs(p.x - (g.x(s.trimOut) - handleW / 2)) <= handleW { return .trimOut }
        for c in s.cuts {
            if abs(p.x - g.x(c.start)) <= 6 { return .cutEdge(c.id, true) }
            if abs(p.x - g.x(c.end)) <= 6 { return .cutEdge(c.id, false) }
        }
        return .pending
    }

    private func cursor(for p: CGPoint, _ g: Geo) -> NSCursor {
        switch hit(p, g) {
        case .trimIn, .trimOut, .cutEdge: return .resizeLeftRight
        case .restore: return .pointingHand
        case .pan: return .openHand
        default: return .arrow
        }
    }

    /// Snap a time to nearby edges / the playhead (within 7 pt) so cuts line up exactly.
    private func snapped(_ t: Double, _ g: Geo, ignore: Double? = nil) -> Double {
        // Never include the selection being dragged: snapping to its own last position makes it stick.
        let targets = [m.current, m.state.trimIn, m.state.trimOut] + m.state.cuts.flatMap { [$0.start, $0.end] }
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
            case .trimIn, .trimOut, .cutEdge: m.beginDrag()
            case .scrub: if m.playing { m.togglePlay() }
            default: break
            }
            mode = h
        }
        let t = g.t(location.x)
        switch mode {
        case .pending:
            if abs(translation.width) > 4 {
                let anchor = snapped(g.t(start.x), g)
                mode = .select(anchor)
                if m.playing { m.togglePlay() }
                m.setSelection(anchor, snapped(t, g))
            }
        case .select(let anchor): m.setSelection(anchor, snapped(t, g))
        case .scrub: m.seek(t, precise: false)
        case .trimIn: m.dragTrimIn(snapped(t, g, ignore: m.state.trimIn))
        case .trimOut: m.dragTrimOut(snapped(t, g, ignore: m.state.trimOut))
        case .cutEdge(let id, let start):
            let cur = m.state.cuts.first { $0.id == id }.map { start ? $0.start : $0.end }
            m.dragCutEdge(id, start: start, snapped(t, g, ignore: cur))
        case .pan:
            let frac = Double(location.x / g.W)
            m.viewStart = frac * m.duration - m.span / 2
            m.clampView()
        default: break
        }
    }

    func ended(location: CGPoint, _ g: Geo) {
        let t = g.t(location.x)
        switch mode {
        case .pending:
            // A plain click: move the playhead. Clicking outside the selection clears it.
            if let sel = m.selection, !sel.contains(t) { m.clearSelection() }
            m.seek(m.snap(t))
        case .restore(let id):
            if let c = m.state.cuts.first(where: { $0.id == id }), restoreRect(c, g).insetBy(dx: -6, dy: -6).contains(location) {
                m.restoreCut(id)
            }
        case .scrub: m.seek(m.snap(t))
        case .trimIn, .trimOut, .cutEdge: m.endDrag()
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

        // Filmstrip
        ctx.drawLayer { l in
            l.clip(to: Path(roundedRect: strip, cornerRadius: 8, style: .continuous))
            l.fill(Path(strip), with: .color(Theme.surface))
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

            // Cuts: dark + red hatch
            for c in s.cuts {
                let r = CGRect(x: g.x(c.start), y: stripTop, width: max(1, g.x(c.end) - g.x(c.start)), height: stripH)
                l.fill(Path(r), with: .color(.black.opacity(0.74)))
                var hatch = Path()
                var sx = r.minX - stripH
                while sx < r.maxX { hatch.move(to: CGPoint(x: sx, y: r.maxY)); hatch.addLine(to: CGPoint(x: sx + stripH, y: r.minY)); sx += 8 }
                l.drawLayer { hl in
                    hl.clip(to: Path(r))
                    hl.stroke(hatch, with: .color(Theme.rec.opacity(0.4)), lineWidth: 1)
                }
                l.fill(Path(CGRect(x: r.minX, y: r.minY, width: 2, height: r.height)), with: .color(Theme.rec))
                l.fill(Path(CGRect(x: r.maxX - 2, y: r.minY, width: 2, height: r.height)), with: .color(Theme.rec))
            }

            // Selection
            if let sel = m.selection {
                let r = CGRect(x: g.x(sel.lowerBound), y: stripTop, width: g.x(sel.upperBound) - g.x(sel.lowerBound), height: stripH)
                l.fill(Path(r), with: .color(.white.opacity(0.16)))
                l.stroke(Path(roundedRect: r.insetBy(dx: 0.75, dy: 0.75), cornerRadius: 3), with: .color(.white.opacity(0.9)), lineWidth: 1.5)
            }
        }

        // Restore buttons on cuts
        for c in s.cuts where g.x(c.end) - g.x(c.start) > 34 {
            let r = restoreRect(c, g)
            ctx.fill(Path(ellipseIn: r), with: .color(Color(hex: 0x2A2A2F)))
            ctx.stroke(Path(ellipseIn: r), with: .color(.white.opacity(0.15)), lineWidth: 1)
            ctx.draw(Image(systemName: "arrow.uturn.backward").resizable(), in: r.insetBy(dx: 7, dy: 7))
            if g.x(c.end) - g.x(c.start) > 110 {
                ctx.draw(Text("Removed \(String(format: "%.1f", c.length))s").font(.system(size: 10, weight: .medium)).foregroundColor(Theme.rec),
                         at: CGPoint(x: r.midX, y: r.maxY + 10), anchor: .center)
            }
        }

        // Trim frame + handles (yellow, Photos-style)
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
        if let hx = hoverX, mode == .idle || mode == .pending {
            ctx.fill(Path(CGRect(x: hx - 0.5, y: stripTop, width: 1, height: stripH)), with: .color(.white.opacity(0.35)))
            ctx.draw(Text(timecode(g.t(hx))).font(Theme.mono(9.5, .medium)).foregroundColor(Theme.text),
                     at: CGPoint(x: min(max(hx, 30), W - 30), y: 6), anchor: .center)
        }

        // Selection length label
        if let sel = m.selection {
            let cx = (g.x(sel.lowerBound) + g.x(sel.upperBound)) / 2
            ctx.draw(Text(String(format: "%.2fs", sel.upperBound - sel.lowerBound)).font(Theme.mono(10, .semibold)).foregroundColor(.white),
                     at: CGPoint(x: cx, y: stripTop + stripH / 2), anchor: .center)
        }

        // Playhead
        let px = g.x(m.current)
        if px >= -2 && px <= W + 2 {
            ctx.fill(Path(CGRect(x: px - 1, y: 4, width: 2, height: stripBottom - 2)), with: .color(.white))
            ctx.fill(Path(ellipseIn: CGRect(x: px - 5, y: 0, width: 10, height: 10)), with: .color(.white))
        }

        // Overview bar (only when zoomed): whole clip + draggable viewport
        let oy = stripBottom + 6
        if m.zoom > 1 {
            ctx.fill(Path(roundedRect: CGRect(x: 0, y: oy + 3, width: W, height: 6), cornerRadius: 3), with: .color(.white.opacity(0.07)))
            for c in s.cuts {
                ctx.fill(Path(CGRect(x: g.ox(c.start), y: oy + 3, width: max(1, g.ox(c.end) - g.ox(c.start)), height: 6)), with: .color(Theme.rec.opacity(0.6)))
            }
            let vr = CGRect(x: g.ox(m.viewStart), y: oy + 1, width: max(8, g.ox(m.viewStart + m.span) - g.ox(m.viewStart)), height: 10)
            ctx.fill(Path(roundedRect: vr, cornerRadius: 4), with: .color(.white.opacity(0.22)))
            ctx.fill(Path(CGRect(x: g.ox(m.current) - 0.5, y: oy, width: 1, height: 12)), with: .color(.white))
        }
    }
}
