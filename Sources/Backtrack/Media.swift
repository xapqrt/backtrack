import AVFoundation

@inline(__always) func ptsOf(_ sb: CMSampleBuffer) -> CMTime { CMSampleBufferGetPresentationTimeStamp(sb) }

func isKeyframe(_ sb: CMSampleBuffer) -> Bool {
    guard let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
          let a = arr.first else { return true }
    return !((a[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
}

// MARK: audio (16-bit interleaved stereo, 48 kHz — half the size of SCK's float32)

enum PCM {
    static let rate: Int32 = 48_000
    static let bytesPerFrame = 4   // 2ch × Int16

    static let format: CMAudioFormatDescription = {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2,
            mBitsPerChannel: 16, mReserved: 0)
        var fd: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
                                       magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fd)
        return fd!
    }()

    /// Converts an SCK audio buffer (float32, any layout, 1–2 ch) to interleaved Int16 bytes.
    /// SCK's own buffer is released immediately afterwards (holding it starves SCK's pool).
    static func convert(_ sb: CMSampleBuffer) -> Data? {
        guard let fd = CMSampleBufferGetFormatDescription(sb),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee,
              asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 32 else { return nil }
        let frames = CMSampleBufferGetNumSamples(sb)
        guard frames > 0 else { return nil }
        var block: CMBlockBuffer?
        var sizeNeeded = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: &sizeNeeded, bufferListOut: nil,
            bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        let ablRaw = UnsafeMutableRawPointer.allocate(byteCount: sizeNeeded, alignment: 16)
        defer { ablRaw.deallocate() }
        let abl = ablRaw.bindMemory(to: AudioBufferList.self, capacity: 1)
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: nil, bufferListOut: abl,
            bufferListSize: sizeNeeded, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &block) == noErr else { return nil }

        let bufs = UnsafeMutableAudioBufferListPointer(abl)
        let channels = Int(asbd.mChannelsPerFrame)
        let interleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        var out = Data(count: frames * bytesPerFrame)
        out.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Int16.self).baseAddress!
            @inline(__always) func s16(_ f: Float) -> Int16 { Int16(max(-1, min(1, f)) * 32767) }
            if interleaved, let p = bufs[0].mData?.assumingMemoryBound(to: Float.self) {
                for i in 0..<frames {
                    let l = p[i * channels], r = channels > 1 ? p[i * channels + 1] : l
                    dst[i * 2] = s16(l); dst[i * 2 + 1] = s16(r)
                }
            } else if let l = bufs[0].mData?.assumingMemoryBound(to: Float.self) {
                let r = bufs.count > 1 ? bufs[1].mData?.assumingMemoryBound(to: Float.self) ?? l : l
                for i in 0..<frames { dst[i * 2] = s16(l[i]); dst[i * 2 + 1] = s16(r[i]) }
            }
        }
        return out
    }

    static func sampleBuffer(_ data: Data, at pts: CMTime) -> CMSampleBuffer? {
        let frames = data.count / bytesPerFrame
        guard frames > 0 else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count,
                                                 blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == noErr, let block else { return nil }
        _ = data.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                                                  offsetIntoDestination: 0, dataLength: data.count) }
        var sb: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: format,
                                                                   sampleCount: frames, presentationTimeStamp: pts,
                                                                   packetDescriptions: nil, sampleBufferOut: &sb) == noErr else { return nil }
        return sb
    }
}

// MARK: replay ring

/// Replay buffer of already-encoded video + 16-bit PCM. Payload bytes live either in rolling
/// segment files on disk (default: RAM use is just a small index) or in memory. Always starts on a
/// keyframe and is trimmed by whole GOPs, so saving is a passthrough copy — no re-encode.
/// Not thread safe: owned by CaptureEngine's sink queue.
final class ReplayRing {
    struct Entry {
        var pts: CMTime
        var dur: CMTime
        var key: Bool
        var fmt: Int          // index into videoFormats (video only)
        var seg: Int          // disk: segment id
        var off: Int
        var len: Int
        var data: Data?       // memory mode
    }
    struct Snapshot {
        var video: [Entry]; var audio: [Entry]; var formats: [CMFormatDescription]; var dir: URL?; var pin: Int
    }

    private(set) var video: [Entry] = []
    private(set) var audio: [Entry] = []
    private var videoFormats: [CMFormatDescription] = []
    private var seconds: Double = 60
    private var onDisk = true
    private(set) var bytes = 0

    private let dir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("dev.xapqrt.backtrack/replay", isDirectory: true)
        try? FileManager.default.removeItem(at: base)   // stale from a previous run
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()
    private var seg = 0
    private var segHandle: FileHandle?
    private var segOffset = 0
    private var segStart = CMTime.zero
    private var pins: [Int: Int] = [:]   // pin id → oldest segment still needed by an in-flight save
    private var nextPin = 0

    func reset(seconds: Double, onDisk: Bool) {
        self.seconds = seconds
        self.onDisk = onDisk
        video.removeAll(); audio.removeAll(); videoFormats.removeAll(); bytes = 0
        try? segHandle?.close(); segHandle = nil
        if pins.isEmpty, let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for f in files { try? FileManager.default.removeItem(at: f) }
        }
    }

    func setSeconds(_ s: Double) { seconds = s; trim() }

    var bufferedSeconds: Double {
        guard let f = video.first, let l = video.last else { return 0 }
        return (l.pts - f.pts).seconds
    }

    private func segURL(_ id: Int) -> URL { dir.appendingPathComponent("\(id).seg") }

    private func store(_ bytesData: Data) -> (seg: Int, off: Int, data: Data?) {
        guard onDisk else { return (0, 0, bytesData) }
        if segHandle == nil {
            seg += 1
            FileManager.default.createFile(atPath: segURL(seg).path, contents: nil)
            segHandle = try? FileHandle(forWritingTo: segURL(seg))
            segOffset = 0
        }
        let off = segOffset
        try? segHandle?.write(contentsOf: bytesData)
        segOffset += bytesData.count
        return (seg, off, nil)
    }

    func appendVideo(_ sb: CMSampleBuffer) {
        let key = isKeyframe(sb)
        if video.isEmpty && !key { return }
        guard let fd = CMSampleBufferGetFormatDescription(sb), let bb = CMSampleBufferGetDataBuffer(sb) else { return }
        // Roll to a new segment file every ~10 s, on a keyframe, so old GOPs can be deleted whole.
        if onDisk, key, segHandle != nil, (ptsOf(sb) - segStart).seconds >= 10 {
            try? segHandle?.close(); segHandle = nil
        }
        if key && segHandle == nil { segStart = ptsOf(sb) }
        let len = CMBlockBufferGetDataLength(bb)
        var payload = Data(count: len)
        payload.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: $0.baseAddress!) }
        var fmt = videoFormats.count - 1
        if fmt < 0 || !CMFormatDescriptionEqual(videoFormats[fmt], otherFormatDescription: fd) {
            videoFormats.append(fd); fmt = videoFormats.count - 1
        }
        let s = store(payload)
        video.append(Entry(pts: ptsOf(sb), dur: CMSampleBufferGetDuration(sb), key: key, fmt: fmt,
                           seg: s.seg, off: s.off, len: len, data: s.data))
        bytes += len
        trim()
    }

    func appendAudio(_ pcm: Data, pts: CMTime) {
        guard let first = video.first, pts >= first.pts else { return }
        let s = store(pcm)
        audio.append(Entry(pts: pts, dur: CMTime(value: CMTimeValue(pcm.count / PCM.bytesPerFrame), timescale: PCM.rate),
                           key: true, fmt: 0, seg: s.seg, off: s.off, len: pcm.count, data: s.data))
        bytes += pcm.count
    }

    /// Drop leading GOPs while the remainder still covers `seconds`.
    private func trim() {
        guard let last = video.last else { return }
        let cutoff = last.pts.seconds - seconds
        var dropTo = 0, i = 0
        while i < video.count, video[i].pts.seconds <= cutoff {
            if video[i].key { dropTo = i }
            i += 1
        }
        guard dropTo > 0 else { return }
        for k in 0..<dropTo { bytes -= video[k].len }
        video.removeFirst(dropTo)
        let start = video[0].pts
        var a = 0
        while a < audio.count, audio[a].pts < start { bytes -= audio[a].len; a += 1 }
        if a > 0 { audio.removeFirst(a) }
        deleteOldSegments()
    }

    private func deleteOldSegments() {
        guard onDisk, let firstSeg = video.first?.seg else { return }
        let keepFrom = min(firstSeg, audio.first?.seg ?? firstSeg, pins.values.min() ?? .max)
        // Segment ids are sequential; remove every file older than the oldest one still referenced.
        if let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
            for f in files {
                if let id = Int(f.replacingOccurrences(of: ".seg", with: "")), id < keepFrom {
                    try? FileManager.default.removeItem(at: segURL(id))
                }
            }
        }
    }

    func snapshot() -> Snapshot {
        try? segHandle?.synchronize()
        nextPin += 1
        let pin = nextPin
        if let s = video.first?.seg { pins[pin] = s }
        return Snapshot(video: video, audio: audio, formats: videoFormats, dir: onDisk ? dir : nil, pin: pin)
    }

    func unpin(_ id: Int) { pins[id] = nil }
}

// MARK: writers

private func aacSettings() -> [String: Any] {
    [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000]
}

/// Turns ring entries back into sample buffers and writes an MP4: video passthrough, audio → AAC.
enum ClipWriter {
    static func write(_ snap: ReplayRing.Snapshot, to url: URL) throws {
        guard let first = snap.video.first, let last = snap.video.last else { throw BTError.empty }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true   // moov up front: instant preview in Discord/browsers
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: snap.formats[first.fmt])
        vIn.expectsMediaDataInRealTime = false
        vIn.mediaTimeScale = 600
        writer.add(vIn)
        let audio = snap.audio.filter { $0.pts >= first.pts }
        var aIn: AVAssetWriterInput?
        if !audio.isEmpty {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings())
            a.expectsMediaDataInRealTime = false
            writer.add(a); aIn = a
        }
        guard writer.startWriting() else { throw BTError.writer(writer.error?.localizedDescription ?? "start") }
        writer.startSession(atSourceTime: first.pts)

        // Each input pulls its own samples on its own queue (AVAssetWriter decides the interleave;
        // feeding both from one thread can deadlock). Each feeder has its own file handles.
        let group = DispatchGroup()
        feed(vIn, snap.video, snap.dir, group, "backtrack.save.v") { d, e in videoSample(d, e, snap.formats[e.fmt]) }
        if let aIn { feed(aIn, audio, snap.dir, group, "backtrack.save.a") { d, e in PCM.sampleBuffer(d, at: e.pts) } }
        if group.wait(timeout: .now() + 120) == .timedOut { writer.cancelWriting(); throw BTError.writer("timed out") }

        writer.endSession(atSourceTime: last.pts + last.dur)
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else { throw BTError.writer(writer.error?.localizedDescription ?? "finish") }
    }

    private static func feed(_ input: AVAssetWriterInput, _ entries: [ReplayRing.Entry], _ dir: URL?,
                             _ group: DispatchGroup, _ label: String,
                             make: @escaping (Data, ReplayRing.Entry) -> CMSampleBuffer?) {
        group.enter()
        var i = 0
        var finished = false
        var handles: [Int: FileHandle] = [:]
        func bytes(_ e: ReplayRing.Entry) -> Data? {
            if let d = e.data { return d }
            guard let dir else { return nil }
            if handles[e.seg] == nil { handles[e.seg] = try? FileHandle(forReadingFrom: dir.appendingPathComponent("\(e.seg).seg")) }
            guard let h = handles[e.seg] else { return nil }
            try? h.seek(toOffset: UInt64(e.off))
            return try? h.read(upToCount: e.len)
        }
        input.requestMediaDataWhenReady(on: DispatchQueue(label: label)) {
            while !finished && input.isReadyForMoreMediaData {
                if i >= entries.count {
                    finished = true
                    input.markAsFinished()
                    handles.values.forEach { try? $0.close() }
                    group.leave()
                    return
                }
                let e = entries[i]; i += 1
                if let d = bytes(e), let sb = make(d, e) { input.append(sb) }
            }
        }
    }

    static func videoSample(_ d: Data, _ e: ReplayRing.Entry, _ fmt: CMFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: d.count, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: d.count,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block else { return nil }
        _ = d.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: d.count) }
        var timing = CMSampleTimingInfo(duration: e.dur, presentationTimeStamp: e.pts, decodeTimeStamp: e.pts)
        var size = d.count
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: fmt, sampleCount: 1,
                                        sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb) == noErr,
              let sb else { return nil }
        if !e.key, let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sb
    }
}

/// Continuous recording fed live from the shared encoder. Owned by the sink queue.
/// Never drops a compressed frame: if the writer is momentarily busy, samples queue until it isn't
/// (dropping a P-frame would corrupt video until the next keyframe).
final class Recorder {
    let finalURL: URL
    let tempURL: URL
    private let hasAudio: Bool
    private var writer: AVAssetWriter?
    private var vIn: AVAssetWriterInput?
    private var aIn: AVAssetWriterInput?
    private var pendingV: [CMSampleBuffer] = []
    private var pendingA: [CMSampleBuffer] = []
    private var start: CMTime?
    private var end = CMTime.zero
    private var failed = false

    init(finalURL: URL, hasAudio: Bool) {
        self.finalURL = finalURL
        self.tempURL = Library.tempURL(for: finalURL)
        self.hasAudio = hasAudio
    }

    var seconds: Double { start.map { (end - $0).seconds } ?? 0 }

    func appendVideo(_ sb: CMSampleBuffer) {
        guard !failed else { return }
        if writer == nil {
            guard isKeyframe(sb), let fmt = CMSampleBufferGetFormatDescription(sb) else { return }
            do {
                let w = try AVAssetWriter(outputURL: tempURL, fileType: .mp4)
                let v = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: fmt)
                v.expectsMediaDataInRealTime = true
                v.mediaTimeScale = 600
                w.add(v)
                if hasAudio {
                    let a = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings())
                    a.expectsMediaDataInRealTime = true
                    w.add(a); aIn = a
                }
                guard w.startWriting() else { failed = true; return }
                w.startSession(atSourceTime: ptsOf(sb))
                writer = w; vIn = v; start = ptsOf(sb)
            } catch { failed = true; return }
        }
        pendingV.append(sb)
        end = ptsOf(sb) + CMSampleBufferGetDuration(sb)
        drain()
    }

    func appendAudio(_ sb: CMSampleBuffer) {
        guard let start, aIn != nil, ptsOf(sb) >= start else { return }
        pendingA.append(sb)
        drain()
    }

    private func drain() {
        if let vIn { while !pendingV.isEmpty, vIn.isReadyForMoreMediaData { vIn.append(pendingV.removeFirst()) } }
        if let aIn { while !pendingA.isEmpty, aIn.isReadyForMoreMediaData { aIn.append(pendingA.removeFirst()) } }
        if pendingV.count > 600 { failed = true }   // writer wedged (disk full?) — stop rather than eat RAM
    }

    func finish(_ completion: @escaping (URL?) -> Void) {
        guard let writer, writer.status == .writing else {
            try? FileManager.default.removeItem(at: tempURL)
            completion(nil); return
        }
        // Flush whatever is queued (non-real-time now, so it's fine to wait briefly).
        for _ in 0..<2000 where !(pendingV.isEmpty && pendingA.isEmpty) { drain(); usleep(1000) }
        vIn?.markAsFinished(); aIn?.markAsFinished()
        writer.endSession(atSourceTime: end)
        writer.finishWriting { [tempURL, finalURL] in
            let ok = writer.status == .completed && (try? FileManager.default.moveItem(at: tempURL, to: finalURL)) != nil
            DispatchQueue.main.async {
                completion(ok ? finalURL : nil)
                Library.shared.refresh()
            }
        }
    }
}
