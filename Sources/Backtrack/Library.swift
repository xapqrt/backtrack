import AppKit
import AVFoundation
import ImageIO

enum ItemKind { case clip, recording, screenshot }

struct Clip: Identifiable, Hashable {
    let url: URL
    var id: URL { url }
    var name: String { url.deletingPathExtension().lastPathComponent }
    let date: Date
    let size: Int64
    var duration: Double?
    var favorite: Bool
    var link: String?
    var kind: ItemKind {
        if ["png", "jpg", "jpeg", "heic"].contains(url.pathExtension.lowercased()) { return .screenshot }
        return name.hasPrefix("Recording") ? .recording : .clip
    }
    var isRecording: Bool { kind == .recording }
    var isImage: Bool { kind == .screenshot }

    /// "Clip 2026-11-12 at 11.26.05" → "11:26:05"; custom names are shown as-is.
    var title: String {
        for p in ["Clip ", "Recording ", "Screenshot "] where name.hasPrefix(p) {
            if let r = name.range(of: " at ") {
                return name[r.upperBound...].replacingOccurrences(of: ".", with: ":")
                    + (name.hasSuffix(" edit") ? " edit" : "")
            }
        }
        return name
    }
    var kindLabel: String {
        switch kind { case .clip: "Clip"; case .recording: "Recording"; case .screenshot: "Screenshot" }
    }
}

final class Library: ObservableObject {
    static let shared = Library()
    @Published private(set) var clips: [Clip] = []
    private var durations: [URL: Double] = [:]
    private let thumbs = NSCache<NSURL, NSImage>()
    static let favoriteTag = "Backtrack Favorite"
    private static let linkAttr = "dev.xapqrt.backtrack.link"

    static func newFileURL(prefix: String, ext: String = "mp4", in dir: URL? = nil) -> URL {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let base = "\(prefix) \(f.string(from: Date()))"
        let dir = dir ?? AppSettings.shared.libraryURL
        var url = dir.appendingPathComponent(base + "." + ext)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(base) \(n).\(ext)"); n += 1
        }
        return url
    }

    /// Hidden sibling used while writing, so half-written files never show up in the library.
    static func tempURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent)
    }

    func refresh() {
        let dirs = [AppSettings.shared.libraryURL, AppSettings.shared.screenshotsURL]
        DispatchQueue.global(qos: .utility).async {
            let keys: [URLResourceKey] = [.creationDateKey, .fileSizeKey, .tagNamesKey]
            let exts: Set<String> = ["mp4", "mov", "m4v", "png", "jpg", "jpeg", "heic"]
            var list: [Clip] = []
            for dir in dirs {
                let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys,
                                                                         options: [.skipsHiddenFiles])) ?? []
                for u in urls where exts.contains(u.pathExtension.lowercased()) {
                    guard let v = try? u.resourceValues(forKeys: Set(keys)) else { continue }
                    list.append(Clip(url: u, date: v.creationDate ?? .distantPast, size: Int64(v.fileSize ?? 0),
                                     favorite: v.tagNames?.contains(Self.favoriteTag) ?? false,
                                     link: Self.readLink(u) ?? ShareHistory.shared.link(forFileName: u.lastPathComponent)))
                }
            }
            list.sort { $0.date > $1.date }
            DispatchQueue.main.async {
                self.clips = list.map { var c = $0; c.duration = self.durations[c.url]; return c }
                self.loadDurations()
            }
        }
    }

    private func loadDurations() {
        for c in clips where c.duration == nil && !c.isImage {
            let url = c.url
            Task {
                guard let d = try? await AVURLAsset(url: url).load(.duration) else { return }
                await MainActor.run {
                    self.durations[url] = d.seconds
                    if let i = self.clips.firstIndex(where: { $0.url == url }) { self.clips[i].duration = d.seconds }
                }
            }
        }
    }

    func thumbnail(for url: URL, completion: @escaping (NSImage?) -> Void) {
        if let t = thumbs.object(forKey: url as NSURL) { completion(t); return }
        Task.detached(priority: .utility) {
            var cg: CGImage?
            if ["png", "jpg", "jpeg", "heic"].contains(url.pathExtension.lowercased()) {
                if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
                    cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceThumbnailMaxPixelSize: 640,
                        kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
                }
            } else {
                let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 640, height: 360)
                cg = try? await gen.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image
            }
            let ns = cg.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            await MainActor.run {
                if let ns { self.thumbs.setObject(ns, forKey: url as NSURL) }
                completion(ns)
            }
        }
    }

    // MARK: favorites (Finder tag — survives renames, visible in Finder)

    func setFavorite(_ clip: Clip, _ on: Bool) {
        var tags = (try? clip.url.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
        tags.removeAll { $0 == Self.favoriteTag }
        if on { tags.append(Self.favoriteTag) }
        try? (clip.url as NSURL).setResourceValue(tags, forKey: .tagNamesKey)
        if let i = clips.firstIndex(where: { $0.url == clip.url }) { clips[i].favorite = on }
    }

    // MARK: share link (extended attribute on the file)

    static func readLink(_ url: URL) -> String? {
        let n = getxattr(url.path, linkAttr, nil, 0, 0, 0)
        guard n > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: n)
        guard getxattr(url.path, linkAttr, &buf, n, 0, 0) == n else { return nil }
        return String(decoding: buf, as: UTF8.self)
    }

    func setLink(_ url: URL, _ link: String) {
        let bytes = Array(link.utf8)
        setxattr(url.path, Self.linkAttr, bytes, bytes.count, 0, 0)
        if let i = clips.firstIndex(where: { $0.url == url }) { clips[i].link = link }
    }

    func trash(_ clip: Clip) {
        NSWorkspace.shared.recycle([clip.url]) { _, _ in self.refresh() }
    }

    func rename(_ clip: Clip, to name: String) -> URL? {
        let clean = name.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return nil }
        let dest = clip.url.deletingLastPathComponent().appendingPathComponent(clean).appendingPathExtension(clip.url.pathExtension)
        guard !FileManager.default.fileExists(atPath: dest.path),
              (try? FileManager.default.moveItem(at: clip.url, to: dest)) != nil else { return nil }
        thumbs.removeObject(forKey: clip.url as NSURL)
        durations[dest] = durations[clip.url]
        refresh()
        return dest
    }
}

// MARK: export

enum ExportResolution: String, CaseIterable, Identifiable {
    case source = "Source", p1080 = "1080p", p720 = "720p"
    var id: String { rawValue }
}

/// Frame-accurate multi-range export (trim + cut out middles) via AVAssetReader → AVAssetWriter.
/// Each kept range is read on its own and re-timed to butt against the previous one; no Apple export
/// presets (they drop hi-res H.264 to 30 fps) and no video compositor (it re-renders colors).
enum Exporter {
    static func codec(of url: URL) async -> Codec {
        guard let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
              let fmt = try? await track.load(.formatDescriptions).first else { return .h264 }
        return CMFormatDescriptionGetMediaSubType(fmt) == kCMVideoCodecType_HEVC ? .hevc : .h264
    }

    static func export(_ src: URL, to dest: URL, ranges: [CMTimeRange], resolution: ExportResolution, codec: Codec,
                       bitrate overrideBitrate: Int? = nil, progress: @escaping (Float) -> Void) async throws {
        let asset = AVURLAsset(url: src)
        guard let vTrack = try await asset.loadTracks(withMediaType: .video).first else { throw BTError.writer("no video") }
        let aTrack = try await asset.loadTracks(withMediaType: .audio).first
        let natural = try await vTrack.load(.naturalSize)
        let fps = Double(try await vTrack.load(.nominalFrameRate))
        guard !ranges.isEmpty else { throw BTError.empty }

        var w = natural.width, h = natural.height
        let cap: CGFloat? = resolution == .p1080 ? 1080 : (resolution == .p720 ? 720 : nil)
        if let cap, h > cap { w = (w * cap / h).rounded(); h = cap }
        let width = Int(w) & ~1, height = Int(h) & ~1
        // Match the source, never undercut it: same bits per pixel as the recording (scaled for the
        // output size), +60% when going HEVC → H.264 (H.264 needs more bits for the same look).
        // The old fixed estimate exported a 32 Mbps recording at 10 Mbps — visibly worse.
        let srcRate = Double(try await vTrack.load(.estimatedDataRate))
        let srcCodec = await Exporter.codec(of: src)
        let pixelRatio = Double(width * height) / max(1, Double(natural.width * natural.height))
        let codecFactor = (srcCodec == .hevc && codec == .h264) ? 1.6 : ((srcCodec == .h264 && codec == .hevc) ? 0.75 : 1.1)
        let matched = srcRate * pixelRatio * codecFactor
        let floor = Double(width * height) * max(fps, 30) * (codec == .h264 ? 0.12 : 0.08)
        let bitrate = overrideBitrate ?? Int(min(120_000_000, max(matched, floor)))

        try? FileManager.default.removeItem(at: dest)
        let writer = try AVAssetWriter(outputURL: dest, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: Int(fps.rounded()),
            AVVideoAllowFrameReorderingKey: false,
        ]
        if codec == .h264 { compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec == .h264 ? AVVideoCodecType.h264 : AVVideoCodecType.hevc,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
            AVVideoCompressionPropertiesKey: compression,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: kCVImageBufferTransferFunction_sRGB as String,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ])
        vIn.expectsMediaDataInRealTime = false
        vIn.mediaTimeScale = 600
        writer.add(vIn)
        var aIn: AVAssetWriterInput?
        if aTrack != nil {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000])
            a.expectsMediaDataInRealTime = false
            writer.add(a); aIn = a
        }
        guard writer.startWriting() else { throw BTError.writer(writer.error?.localizedDescription ?? "write") }
        writer.startSession(atSourceTime: .zero)

        let total = ranges.reduce(0) { $0 + $1.duration.seconds }
        let end = ranges.reduce(CMTime.zero) { $0 + $1.duration }
        let vFeed = RangeFeeder(asset: asset, track: vTrack, ranges: ranges, isVideo: true, fps: fps)
        let aFeed = aTrack.map { RangeFeeder(asset: asset, track: $0, ranges: ranges, isVideo: false, fps: fps) }

        // Each input pulls from its own feeder on its own queue; AVAssetWriter picks the interleave.
        await withTaskGroup(of: Void.self) { g in
            g.addTask { await pump(vIn, vFeed) { t in DispatchQueue.main.async { progress(Float(min(1, t / total))) } } }
            if let aIn, let aFeed { g.addTask { await pump(aIn, aFeed) { _ in } } }
        }
        if let e = vFeed.error ?? aFeed?.error {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: dest)
            throw e
        }
        writer.endSession(atSourceTime: end)

        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: dest)
            throw BTError.writer(writer.error?.localizedDescription ?? "export failed")
        }
        // Never hand back a short file that claims to be complete: check the real video length.
        let outAsset = AVURLAsset(url: dest)
        if let vt = try? await outAsset.loadTracks(withMediaType: .video).first,
           let tr = try? await vt.load(.timeRange), tr.duration.seconds < total - 0.5 {
            try? FileManager.default.removeItem(at: dest)
            throw BTError.writer(String(format: "Export stopped early (%.0fs of %.0fs) — nothing was saved, try again", tr.duration.seconds, total))
        }
        DispatchQueue.main.async { progress(1) }
    }

    private static func pump(_ input: AVAssetWriterInput, _ feed: RangeFeeder, onTime: @escaping (Double) -> Void) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            var done = false
            input.requestMediaDataWhenReady(on: DispatchQueue(label: "backtrack.export")) {
                while !done && input.isReadyForMoreMediaData {
                    guard let sb = feed.next(), input.append(sb) else {
                        done = true
                        input.markAsFinished()
                        c.resume()
                        return
                    }
                    onTime(ptsOf(sb).seconds)
                }
            }
        }
    }
}

/// Walks the kept ranges in order with one AVAssetReader per range, yielding decoded samples
/// re-timed so the ranges butt together (range k starts where range k-1 ended).
final class RangeFeeder {
    private let asset: AVAsset, track: AVAssetTrack, ranges: [CMTimeRange], isVideo: Bool
    private let halfFrame: CMTime
    private var idx = -1
    private var reader: AVAssetReader?
    private var out: AVAssetReaderTrackOutput?
    private var offset = CMTime.zero
    private var lastEnd = CMTime.zero
    private(set) var error: Error?

    init(asset: AVAsset, track: AVAssetTrack, ranges: [CMTimeRange], isVideo: Bool, fps: Double) {
        self.asset = asset; self.track = track; self.ranges = ranges; self.isVideo = isVideo
        halfFrame = CMTime(seconds: 0.5 / max(fps, 1), preferredTimescale: 60_000)
    }

    /// Source time just past the last sample handed out in the current range (resume point).
    private var resumeAt: CMTime?
    private var retries = 0

    private func open(_ range: CMTimeRange, from start: CMTime) throws {
        let r = try AVAssetReader(asset: asset)
        r.timeRange = CMTimeRange(start: start, end: range.end)
        let o = AVAssetReaderTrackOutput(track: track, outputSettings: isVideo
            ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            : [AVFormatIDKey: kAudioFormatLinearPCM])
        o.alwaysCopiesSampleData = false
        r.add(o)
        guard r.startReading() else { throw r.error ?? BTError.writer("could not read the clip") }
        reader = r; out = o
    }

    func next() -> CMSampleBuffer? {
        while true {
            if out == nil {
                if idx >= 0 { offset = offset + ranges[idx].duration }
                idx += 1
                guard idx < ranges.count else { return nil }
                resumeAt = nil
                do { try open(ranges[idx], from: ranges[idx].start) } catch { self.error = error; return nil }
            }
            guard let sb = out?.copyNextSampleBuffer() else {
                // nil means "range done" ONLY if the reader completed. A failed reader used to be
                // mistaken for the end — that silently truncated a 15-min export at 10:17.
                if let r = reader, r.status == .failed || r.status == .unknown || r.status == .reading {
                    let why = r.error?.localizedDescription ?? "decoder stopped"
                    NSLog("Backtrack export: reader stopped early (%@) — resuming", why)
                    r.cancelReading()
                    retries += 1
                    guard retries <= 4, let at = resumeAt ?? Optional(ranges[idx].start), at < ranges[idx].end else {
                        error = BTError.writer("Couldn't read the whole clip (\(why))")
                        return nil
                    }
                    do { try open(ranges[idx], from: at) } catch { self.error = error; return nil }
                    continue
                }
                reader?.cancelReading(); reader = nil; out = nil
                continue
            }
            let range = ranges[idx]
            let p = ptsOf(sb)
            let d = CMSampleBufferGetDuration(sb)
            if isVideo {
                guard p >= range.start - halfFrame, p < range.end - halfFrame else { continue }
                if let at = resumeAt, p < at - halfFrame { continue }      // already written before a resume
                resumeAt = p + (d.isValid && d > .zero ? d : halfFrame + halfFrame)
                return retime(sb, to: max(.zero, p - range.start) + offset)
            } else {
                let t = p - range.start + offset
                guard t >= lastEnd - CMTime(value: 1, timescale: 1000) else { continue }   // never overlap
                lastEnd = t + d
                resumeAt = p + d
                return retime(sb, to: t)
            }
        }
    }

    private func retime(_ sb: CMSampleBuffer, to pts: CMTime) -> CMSampleBuffer? {
        var info = CMSampleTimingInfo()
        guard CMSampleBufferGetSampleTimingInfo(sb, at: 0, timingInfoOut: &info) == noErr else { return nil }
        info.presentationTimeStamp = pts
        info.decodeTimeStamp = .invalid
        var o: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sb, sampleTimingEntryCount: 1,
                                              sampleTimingArray: &info, sampleBufferOut: &o)
        return o
    }
}


// MARK: original-quality export (no re-encode)

extension Exporter {
    /// Lossless: copies the recorded video and audio packets as-is, so the export looks and sounds
    /// exactly like the recording and takes seconds. Each part starts on the keyframe at or before
    /// its start (≤1 s earlier for Backtrack recordings); ends are frame-exact.
    static func exportOriginal(_ src: URL, to dest: URL, ranges: [CMTimeRange],
                               progress: @escaping (Float) -> Void) async throws {
        let asset = AVURLAsset(url: src)
        guard let vTrack = try await asset.loadTracks(withMediaType: .video).first,
              let vFmt = try await vTrack.load(.formatDescriptions).first else { throw BTError.writer("no video") }
        let aTrack = try await asset.loadTracks(withMediaType: .audio).first
        let aFmt = try await aTrack?.load(.formatDescriptions).first
        guard !ranges.isEmpty else { throw BTError.empty }

        // Where each part really starts: the keyframe the reader hands back first.
        var actual: [CMTimeRange] = []
        for r in ranges {
            let reader = try AVAssetReader(asset: asset)
            reader.timeRange = r
            let o = AVAssetReaderTrackOutput(track: vTrack, outputSettings: nil)
            reader.add(o)
            guard reader.startReading() else { throw reader.error ?? BTError.writer("read") }
            var start = r.start
            while let sb = o.copyNextSampleBuffer() {
                if CMSampleBufferGetNumSamples(sb) > 0 { start = min(ptsOf(sb), r.start); break }
            }
            reader.cancelReading()
            actual.append(CMTimeRange(start: start, end: r.end))
        }

        try? FileManager.default.removeItem(at: dest)
        let writer = try AVAssetWriter(outputURL: dest, fileType: .mp4)
        let total = actual.reduce(0) { $0 + $1.duration.seconds }
        writer.shouldOptimizeForNetworkUse = total < 600   // instant web preview for clips; skip the extra pass on huge files
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: vFmt)
        vIn.expectsMediaDataInRealTime = false
        vIn.mediaTimeScale = 600
        writer.add(vIn)
        var aIn: AVAssetWriterInput?
        if let aFmt {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: aFmt)
            a.expectsMediaDataInRealTime = false
            writer.add(a); aIn = a
        }
        guard writer.startWriting() else { throw BTError.writer(writer.error?.localizedDescription ?? "write") }
        writer.startSession(atSourceTime: .zero)

        let vFeed = PassthroughFeeder(asset: asset, track: vTrack, ranges: actual, isVideo: true)
        let aFeed = aTrack.map { PassthroughFeeder(asset: asset, track: $0, ranges: actual, isVideo: false) }
        await withTaskGroup(of: Void.self) { g in
            g.addTask { await passthroughPump(vIn, vFeed) { t in DispatchQueue.main.async { progress(Float(min(1, t / total))) } } }
            if let aIn, let aFeed { g.addTask { await passthroughPump(aIn, aFeed) { _ in } } }
        }
        if let e = vFeed.error ?? aFeed?.error {
            writer.cancelWriting(); try? FileManager.default.removeItem(at: dest); throw e
        }
        writer.endSession(atSourceTime: CMTime(seconds: total, preferredTimescale: 600))
        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: dest)
            throw BTError.writer(writer.error?.localizedDescription ?? "export failed")
        }
        let tr = try? await AVURLAsset(url: dest).loadTracks(withMediaType: .video).first?.load(.timeRange)
        if let tr, tr.duration.seconds < total - 0.5 {
            try? FileManager.default.removeItem(at: dest)
            throw BTError.writer(String(format: "Export stopped early (%.0fs of %.0fs) — nothing was saved, try again", tr.duration.seconds, total))
        }
        DispatchQueue.main.async { progress(1) }
    }

    /// The real start times an original-quality export will use (for showing the snap in the UI).
    static func keyframeStarts(_ src: URL, ranges: [CMTimeRange]) async -> [Double] {
        let asset = AVURLAsset(url: src)
        guard let vTrack = try? await asset.loadTracks(withMediaType: .video).first else { return ranges.map { $0.start.seconds } }
        var out: [Double] = []
        for r in ranges {
            guard let reader = try? AVAssetReader(asset: asset) else { out.append(r.start.seconds); continue }
            reader.timeRange = r
            let o = AVAssetReaderTrackOutput(track: vTrack, outputSettings: nil)
            reader.add(o)
            var start = r.start.seconds
            if reader.startReading() {
                while let sb = o.copyNextSampleBuffer() { if CMSampleBufferGetNumSamples(sb) > 0 { start = min(ptsOf(sb).seconds, start); break } }
            }
            reader.cancelReading()
            out.append(start)
        }
        return out
    }

    fileprivate static func passthroughPump(_ input: AVAssetWriterInput, _ feed: PassthroughFeeder, onTime: @escaping (Double) -> Void) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            var done = false
            input.requestMediaDataWhenReady(on: DispatchQueue(label: "backtrack.passthrough")) {
                while !done && input.isReadyForMoreMediaData {
                    guard let sb = feed.next(), input.append(sb) else {
                        done = true; input.markAsFinished(); c.resume(); return
                    }
                    onTime(ptsOf(sb).seconds)
                }
            }
        }
    }
}

/// Compressed packets for each part, shifted so the parts butt together.
final class PassthroughFeeder {
    private let asset: AVAsset, track: AVAssetTrack, ranges: [CMTimeRange], isVideo: Bool
    private var idx = -1
    private var reader: AVAssetReader?
    private var out: AVAssetReaderTrackOutput?
    private var offset = CMTime.zero
    private var lastEnd = CMTime.zero
    private(set) var error: Error?

    init(asset: AVAsset, track: AVAssetTrack, ranges: [CMTimeRange], isVideo: Bool) {
        self.asset = asset; self.track = track; self.ranges = ranges; self.isVideo = isVideo
    }

    func next() -> CMSampleBuffer? {
        while true {
            if out == nil {
                if idx >= 0 { offset = offset + ranges[idx].duration }
                idx += 1
                guard idx < ranges.count else { return nil }
                do {
                    let r = try AVAssetReader(asset: asset)
                    r.timeRange = ranges[idx]
                    let o = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                    r.add(o)
                    guard r.startReading() else { throw r.error ?? BTError.writer("read") }
                    reader = r; out = o
                } catch { self.error = error; return nil }
            }
            guard let sb = out?.copyNextSampleBuffer() else {
                if let r = reader, r.status == .failed {
                    error = BTError.writer("Couldn't read the clip (\(r.error?.localizedDescription ?? "unknown"))")
                    return nil
                }
                reader?.cancelReading(); reader = nil; out = nil
                continue
            }
            guard CMSampleBufferGetNumSamples(sb) > 0 else { continue }
            let range = ranges[idx]
            let p = ptsOf(sb)
            let d = CMSampleBufferGetDuration(sb)
            if isVideo {
                guard p < range.end - CMTime(value: 1, timescale: 240) else { continue }
            } else {
                guard p + d > range.start, p < range.end else { continue }
            }
            let shift = range.start - offset            // source time → output time
            let t = p - shift
            if !isVideo {
                guard t >= lastEnd - CMTime(value: 1, timescale: 1000) else { continue }   // no overlapping audio
                lastEnd = t + d
            }
            return Self.shifted(sb, by: shift)
        }
    }

    /// Shift every timing entry (PTS and DTS) by the same amount; payload untouched.
    private static func shifted(_ sb: CMSampleBuffer, by shift: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: max(1, count))
        CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count)
        for i in timing.indices {
            if timing[i].presentationTimeStamp.isValid { timing[i].presentationTimeStamp = timing[i].presentationTimeStamp - shift }
            if timing[i].decodeTimeStamp.isValid { timing[i].decodeTimeStamp = timing[i].decodeTimeStamp - shift }
        }
        var o: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sb, sampleTimingEntryCount: timing.count,
                                              sampleTimingArray: &timing, sampleBufferOut: &o)
        return o
    }
}
