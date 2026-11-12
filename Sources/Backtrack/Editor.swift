import AppKit
import AVKit
import SwiftUI

struct Segment: Identifiable, Equatable {
    var id = UUID()
    var start: Double
    var end: Double
    var removed = false
    var length: Double { end - start }
}

@MainActor
final class EditorModel: ObservableObject {
    let url: URL
    let player: AVPlayer
    @Published var duration: Double = 0
    @Published var current: Double = 0
    @Published var playing = false
    @Published var segments: [Segment] = []
    @Published var selected: UUID?
    @Published var thumbs: [NSImage] = []
    @Published var exportProgress: Float?
    @Published var message: String?
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    var fps: Double = 60
    private var undoStack: [[Segment]] = []
    private var redoStack: [[Segment]] = []
    private var observer: Any?
    private var keyMonitor: Any?

    var kept: [Segment] { segments.filter { !$0.removed } }
    var keptDuration: Double { kept.reduce(0) { $0 + $1.length } }
    var edited: Bool { segments.count > 1 || segments.contains { $0.removed } }
    var cutCount: Int { segments.filter(\.removed).count }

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
        segments = [Segment(start: 0, end: duration)]
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let r = try? await track.load(.nominalFrameRate), r > 0 { fps = Double(r) }

        let gen = AVAssetImageGenerator(asset: asset)
        gen.maximumSize = CGSize(width: 200, height: 112)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        let n = 20
        let times = (0..<n).map { CMTime(seconds: duration * (Double($0) + 0.5) / Double(n), preferredTimescale: 600) }
        var imgs: [NSImage] = []
        for await r in gen.images(for: times) {
            if let cg = try? r.image { imgs.append(NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))) }
        }
        thumbs = imgs
    }

    // MARK: playback

    func segmentIndex(at t: Double) -> Int? {
        segments.firstIndex { t >= $0.start && t < $0.end } ?? (segments.isEmpty ? nil : segments.count - 1)
    }

    private func onTime(_ t: Double) {
        current = t
        guard playing else { return }
        // Skip removed parts and loop the edit, so preview == export.
        if let i = segmentIndex(at: t + 0.5 / fps), segments[i].removed || t >= duration - 0.5 / fps {
            if let next = segments[(i + 1)...].first(where: { !$0.removed }), t < duration - 0.5 / fps {
                seek(next.start)
            } else if let first = kept.first {
                seek(first.start)
            }
            player.play()
        }
    }

    func togglePlay() {
        if playing {
            player.pause(); playing = false
        } else {
            if let i = segmentIndex(at: current), segments[i].removed || current >= duration - 0.05,
               let first = segments[i...].first(where: { !$0.removed }) ?? kept.first {
                seek(first.start)
            }
            player.play(); playing = true
        }
    }

    func seek(_ t: Double, precise: Bool = true) {
        let c = max(0, min(duration, t))
        current = c
        let tol = precise ? CMTime.zero : CMTime(value: 1, timescale: 30)
        player.seek(to: CMTime(seconds: c, preferredTimescale: 60_000), toleranceBefore: tol, toleranceAfter: tol)
    }

    func step(_ frames: Int) {
        if playing { player.pause(); playing = false }
        seek(snap(current + Double(frames) / fps))
    }

    func jumpToCut(forward: Bool) {
        let edges = Array(Set(segments.flatMap { [$0.start, $0.end] })).sorted()
        let eps = 0.5 / fps
        if let t = forward ? edges.first(where: { $0 > current + eps }) : edges.last(where: { $0 < current - eps }) {
            seek(min(t, duration - 1 / fps))
        }
    }

    func snap(_ t: Double) -> Double { (t * fps).rounded() / fps }

    // MARK: edits

    private func checkpoint() {
        undoStack.append(segments)
        if undoStack.count > 200 { undoStack.removeFirst() }
        redoStack.removeAll()
        canUndo = true; canRedo = false
    }

    func undo() {
        guard let last = undoStack.popLast() else { return }
        redoStack.append(segments); segments = last
        canUndo = !undoStack.isEmpty; canRedo = true
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(segments); segments = next
        canUndo = true; canRedo = !redoStack.isEmpty
    }

    /// Blade at the playhead (snapped to a frame).
    func split() {
        let t = snap(current)
        let minLen = 2 / fps
        guard let i = segments.firstIndex(where: { t > $0.start + minLen && t < $0.end - minLen }) else { return }
        checkpoint()
        let s = segments[i]
        let left = Segment(start: s.start, end: t, removed: s.removed)
        let right = Segment(start: t, end: s.end, removed: s.removed)
        segments.replaceSubrange(i...i, with: [left, right])
        selected = right.id
    }

    /// Delete or restore the selected segment (or the one under the playhead).
    func toggleRemove() {
        let target = selected.flatMap { id in segments.firstIndex { $0.id == id } } ?? segmentIndex(at: current)
        guard let i = target else { return }
        if !segments[i].removed && kept.count == 1 { message = "Can't delete the only part left"; return }
        checkpoint()
        segments[i].removed.toggle()
    }

    /// Remove everything before (I) / after (O) the playhead.
    func trimStart() { trim(before: true) }
    func trimEnd() { trim(before: false) }
    private func trim(before: Bool) {
        let t = snap(current)
        guard t > 1 / fps, t < duration - 1 / fps else { return }
        checkpoint()
        if let i = segments.firstIndex(where: { t > $0.start + 0.5 / fps && t < $0.end - 0.5 / fps }) {
            let s = segments[i]
            segments.replaceSubrange(i...i, with: [Segment(start: s.start, end: t, removed: s.removed),
                                                   Segment(start: t, end: s.end, removed: s.removed)])
        }
        for k in segments.indices where before ? segments[k].end <= t + 1e-6 : segments[k].start >= t - 1e-6 {
            segments[k].removed = true
        }
        if kept.isEmpty { undo(); return }
        if before, let f = kept.first { seek(f.start) }
    }

    func resetEdits() {
        guard edited else { return }
        checkpoint()
        segments = [Segment(start: 0, end: duration)]
        selected = nil
    }

    private var dragOrigin: [Segment]?
    func beginBoundaryDrag() { dragOrigin = segments }
    /// Move the cut between segment i and i+1.
    func moveBoundary(_ i: Int, to t: Double) {
        guard i >= 0, i + 1 < segments.count else { return }
        let minLen = 2 / fps
        let c = snap(max(segments[i].start + minLen, min(segments[i + 1].end - minLen, t)))
        segments[i].end = c
        segments[i + 1].start = c
        seek(c, precise: false)
    }
    func endBoundaryDrag() {
        if let o = dragOrigin, o != segments {
            undoStack.append(o); redoStack.removeAll(); canUndo = true; canRedo = false
        }
        dragOrigin = nil
    }

    // MARK: keys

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
            case 126: self.jumpToCut(forward: false)                             // ↑
            case 125: self.jumpToCut(forward: true)                              // ↓
            case 51, 117: self.toggleRemove()                                    // ⌫ / ⌦
            default:
                switch ch {
                case "s", "b": self.split()
                case "i": self.trimStart()
                case "o": self.trimEnd()
                default: return e
                }
            }
            return nil
        }
    }

    // MARK: export

    var ranges: [CMTimeRange] {
        kept.map { CMTimeRange(start: CMTime(seconds: $0.start, preferredTimescale: 60_000),
                               end: CMTime(seconds: $0.end, preferredTimescale: 60_000)) }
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
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        run(to: dest, res: res, codec: codec) { NSWorkspace.shared.activateFileViewerSelecting([dest]) }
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
        v.allowsVideoFrameAnalysis = false      // no Live Text button over gameplay
        v.videoGravity = .resizeAspect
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

            transport.padding(.horizontal, 28).padding(.top, 18)
            TimelineView(m: m).padding(.horizontal, 28).padding(.top, 14)
            footer.padding(.horizontal, 28).padding(.top, 16).padding(.bottom, 24)
        }
        .onAppear { m.installKeys() }
        .onDisappear { m.teardown() }
    }

    var subtitle: String {
        "\(clip.date.formatted(date: .abbreviated, time: .shortened)) · \(Int(m.fps.rounded())) fps · \(formatBytes(clip.size))"
    }

    var transport: some View {
        HStack(spacing: 14) {
            HStack(spacing: 2) {
                CircleButton(symbol: "backward.end.fill", help: "Previous cut (↑)", tint: Theme.sub, size: 30) { m.jumpToCut(forward: false) }
                Button { m.togglePlay() } label: {
                    Image(systemName: m.playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 14)).foregroundStyle(.black)
                        .frame(width: 38, height: 38)
                        .background(Circle().fill(Theme.text))
                }.buttonStyle(PressStyle()).help("Play / pause (Space)")
                CircleButton(symbol: "forward.end.fill", help: "Next cut (↓)", tint: Theme.sub, size: 30) { m.jumpToCut(forward: true) }
            }

            HStack(spacing: 6) {
                Text(timecode(m.current)).font(Theme.mono(13, .medium)).foregroundStyle(Theme.text)
                Text("/").foregroundStyle(Theme.faint)
                Text(timecode(m.duration)).font(Theme.mono(13)).foregroundStyle(Theme.faint)
            }

            Spacer(minLength: 16)

            HStack(spacing: 2) {
                ToolChip(symbol: "scissors", label: "Split", key: "S", action: m.split)
                ToolChip(symbol: "minus.circle", label: "Delete", key: "⌫", action: m.toggleRemove)
                ToolChip(symbol: "arrow.right.to.line", label: "Trim start", key: "I", action: m.trimStart)
                ToolChip(symbol: "arrow.left.to.line", label: "Trim end", key: "O", action: m.trimEnd)
                Rectangle().fill(Color.white.opacity(0.08)).frame(width: 1, height: 18).padding(.horizontal, 6)
                CircleButton(symbol: "arrow.uturn.backward", help: "Undo (⌘Z)", tint: m.canUndo ? Theme.text : Theme.faint, size: 30, action: m.undo)
                    .disabled(!m.canUndo)
                CircleButton(symbol: "arrow.uturn.forward", help: "Redo (⇧⌘Z)", tint: m.canRedo ? Theme.text : Theme.faint, size: 30, action: m.redo)
                    .disabled(!m.canRedo)
            }
            .padding(4)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.05)))

            Spacer(minLength: 16)

            VStack(alignment: .trailing, spacing: 1) {
                Text(timecode(m.keptDuration)).font(Theme.mono(13, .semibold))
                    .foregroundStyle(m.edited ? Theme.trim : Theme.sub)
                Text(m.edited ? "\(m.cutCount) part\(m.cutCount == 1 ? "" : "s") removed" : "Full length")
                    .font(.system(size: 11)).foregroundStyle(Theme.faint)
            }
        }
    }

    var footer: some View {
        HStack(spacing: 10) {
            if let p = m.exportProgress {
                Ring(progress: Double(p), size: 14)
                Text("Exporting \(Int(p * 100))%").font(.system(size: 12)).foregroundStyle(Theme.sub)
            } else if let msg = m.message {
                Text(msg).font(.system(size: 12)).foregroundStyle(Theme.sub).lineLimit(1)
            } else {
                Text("Click a part to select it · drag a cut line to fine-tune")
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
            Button("Save as new clip") { m.saveAsNew { model.selectedClip = $0 } }
                .buttonStyle(PrimaryButtonStyle(fill: m.edited ? Theme.trim : Color.white.opacity(0.08), fg: m.edited ? .black : Theme.faint))
                .disabled(!m.edited || m.exportProgress != nil)
        }
    }

    var exportPopover: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Export").font(.system(size: 14, weight: .semibold))
            Picker("Resolution", selection: $exportRes) {
                ForEach(ExportResolution.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            Picker("Codec", selection: $exportCodec) {
                Text("H.264").tag(Codec.h264)
                Text("HEVC").tag(Codec.hevc)
            }.pickerStyle(.segmented)
            Text(m.edited ? "Exports your edit (\(timecode(m.keptDuration))), frame-accurate, same frame rate."
                          : "Exports the whole clip at its original frame rate.")
                .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Choose location…") {
                    showExport = false
                    DispatchQueue.main.async { m.export(res: exportRes, codec: exportCodec) }
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(width: 310)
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

/// Ruler + filmstrip + segment overlays + cut handles + playhead.
struct TimelineView: View {
    @ObservedObject var m: EditorModel
    private let rulerH: CGFloat = 18
    private let stripH: CGFloat = 60
    @Local private var mode: DragMode = .none
    enum DragMode: Equatable { case none, scrub, boundary(Int) }

    var body: some View {
        GeometryReader { g in
            let W = g.size.width
            let x: (Double) -> CGFloat = { m.duration > 0 ? CGFloat($0 / m.duration) * W : 0 }
            let t: (CGFloat) -> Double = { max(0, min(m.duration, Double($0 / W) * m.duration)) }

            ZStack(alignment: .topLeading) {
                ruler(W: W)

                HStack(spacing: 0) {
                    ForEach(Array(m.thumbs.enumerated()), id: \.offset) { _, img in
                        Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                            .frame(width: W / CGFloat(max(1, m.thumbs.count)), height: stripH).clipped()
                    }
                }
                .frame(width: W, height: stripH, alignment: .leading)
                .background(Theme.raised)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .offset(y: rulerH)

                Canvas { ctx, size in
                    for s in m.segments {
                        let r = CGRect(x: x(s.start), y: rulerH, width: x(s.end) - x(s.start), height: stripH)
                        if s.removed {
                            ctx.fill(Path(r), with: .color(.black.opacity(0.72)))
                            var stripes = Path()
                            var sx = r.minX - stripH
                            while sx < r.maxX {
                                stripes.move(to: CGPoint(x: sx, y: r.maxY)); stripes.addLine(to: CGPoint(x: sx + stripH, y: r.minY))
                                sx += 7
                            }
                            ctx.drawLayer { l in
                                l.clip(to: Path(r))
                                l.stroke(stripes, with: .color(Theme.rec.opacity(0.35)), lineWidth: 1)
                            }
                        }
                        if s.id == m.selected {
                            ctx.stroke(Path(r.insetBy(dx: 1, dy: 1)), with: .color(Theme.trim), lineWidth: 2)
                        }
                    }
                    for (i, s) in m.segments.enumerated() where i < m.segments.count - 1 {
                        let cx = x(s.end)
                        ctx.fill(Path(CGRect(x: cx - 1, y: rulerH - 3, width: 2, height: stripH + 6)), with: .color(Theme.text))
                        ctx.fill(Path(roundedRect: CGRect(x: cx - 4, y: rulerH - 7, width: 8, height: 6), cornerRadius: 1.5),
                                 with: .color(Theme.text))
                    }
                    let px = x(m.current)
                    ctx.fill(Path(CGRect(x: px - 0.75, y: 0, width: 1.5, height: rulerH + stripH + 4)), with: .color(Theme.trim))
                    var head = Path()
                    head.move(to: CGPoint(x: px - 5, y: 0)); head.addLine(to: CGPoint(x: px + 5, y: 0)); head.addLine(to: CGPoint(x: px, y: 6))
                    ctx.fill(head, with: .color(Theme.trim))
                }
                .allowsHitTesting(false)
            }
            .frame(width: W, height: rulerH + stripH + 4)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                if mode == .none {
                    // Grab a cut line if the press lands within 6 pt of one, otherwise scrub.
                    let hit = m.segments.indices.dropLast().first { abs(x(m.segments[$0].end) - v.startLocation.x) < 6 }
                    if let hit { mode = .boundary(hit); m.beginBoundaryDrag() } else { mode = .scrub }
                    if m.playing { m.togglePlay() }
                }
                switch mode {
                case .boundary(let i): m.moveBoundary(i, to: t(v.location.x))
                default: m.seek(t(v.location.x), precise: false)
                }
            }.onEnded { v in
                if case .boundary = mode { m.endBoundaryDrag() }
                else {
                    let tt = t(v.location.x)
                    m.seek(tt)
                    if abs(v.translation.width) < 3, let i = m.segmentIndex(at: tt) {
                        m.selected = m.segments.count > 1 ? m.segments[i].id : nil
                    }
                }
                mode = .none
            })
            .onContinuousHover { phase in
                if case .active(let p) = phase,
                   m.segments.indices.dropLast().contains(where: { abs(x(m.segments[$0].end) - p.x) < 6 }) {
                    NSCursor.resizeLeftRight.set()
                } else {
                    NSCursor.arrow.set()
                }
            }
        }
        .frame(height: rulerH + stripH + 4)
    }

    func ruler(W: CGFloat) -> some View {
        Canvas { ctx, size in
            guard m.duration > 0 else { return }
            let pxPerSec = W / CGFloat(m.duration)
            let steps: [Double] = [0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300]
            let major = steps.first { CGFloat($0) * pxPerSec >= 70 } ?? 600
            let minor = major / 5
            var tt = 0.0
            while tt <= m.duration {
                let px = CGFloat(tt) * pxPerSec
                let isMajor = abs(tt / major - (tt / major).rounded()) < 1e-6
                ctx.fill(Path(CGRect(x: px, y: isMajor ? 9 : 13, width: 1, height: isMajor ? 8 : 4)),
                         with: .color(isMajor ? Theme.sub : Theme.faint.opacity(0.6)))
                if isMajor {
                    ctx.draw(Text(AppModel.mmss(tt)).font(Theme.mono(9)).foregroundColor(Theme.faint),
                             at: CGPoint(x: px + 3, y: 4), anchor: .leading)
                }
                tt += minor
            }
        }
        .frame(width: W, height: rulerH)
    }
}
