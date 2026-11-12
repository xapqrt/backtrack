import AVFoundation
import ScreenCaptureKit
import VideoToolbox
import ImageIO

enum BTError: LocalizedError {
    case noDisplay, encoder(OSStatus), empty, writer(String), notRunning, sourceMissing(String)
    var errorDescription: String? {
        switch self {
        case .noDisplay: return "No display available to capture."
        case .encoder(let s): return "Hardware encoder failed to start (\(s))."
        case .empty: return "Nothing buffered yet."
        case .writer(let m): return "Could not write file: \(m)"
        case .notRunning: return "Capture is not running."
        case .sourceMissing(let n): return "Waiting for \(n) to open."
        }
    }
}

/// One ScreenCaptureKit stream → one hardware encoder → fan-out to the replay ring buffer and
/// the (optional) continuous recorder. Output is strictly constant frame rate: every slot on a
/// fixed 1/fps grid gets exactly one frame (SCK frames are snapped to the grid; gaps from a static
/// screen are filled by repeating the previous frame).
final class CaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate {
    static let shared = CaptureEngine()

    private let videoQ = DispatchQueue(label: "backtrack.video", qos: .userInteractive)
    private let audioQ = DispatchQueue(label: "backtrack.audio", qos: .userInteractive)
    /// Owns the replay buffer and recorder. Encoded video and retimed audio both land here, in order.
    private let sinkQ = DispatchQueue(label: "backtrack.sink", qos: .userInitiated)

    private var stream: SCStream?
    static let debug = ProcessInfo.processInfo.environment["BT_DEBUG"] != nil

    // ---- videoQ state
    private var session: VTCompressionSession?
    private var fps = 60
    private var t0: Double?
    private var lastSlot = -1
    private var lastPixelBuffer: CVPixelBuffer?
    private var forceKeyframe = false
    private var fillTimer: DispatchSourceTimer?

    // ---- sinkQ state
    private let replay = ReplayRing()
    private var replayOn = true
    private var recorder: Recorder?
    private var sinkT0: Double?
    private var hasAudio = false

    // ---- main thread state
    private(set) var isRunning = false
    private(set) var outputSize = CGSize.zero
    private(set) var wantRunning = false
    private var activity: NSObjectProtocol?

    // ---- frame accounting (videoQ): a "drop" is a slot we had to fill while the screen was changing
    private var sawIdle = false
    private var dropped = 0
    private var encoderDrops = 0
    var onChange: (() -> Void)?

    // MARK: lifecycle

    private var startTask: Task<Void, Error>?

    /// Re-entrancy safe: concurrent callers share one in-flight start instead of creating two streams.
    @MainActor
    func start() async throws {
        wantRunning = true
        guard !isRunning else { return }
        if let t = startTask { try await t.value; return }
        let t = Task { @MainActor in try await self.performStart() }
        startTask = t
        defer { startTask = nil }
        try await t.value
    }

    static let t0Wall = Date()
    static func trace(_ m: String) { if debug { NSLog("BTTRACE %.3f %@", Date().timeIntervalSince(t0Wall), m) } }

    @MainActor
    private func performStart() async throws {
        Self.trace("start: begin")
        let s = AppSettings.shared
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        let (filter, isWindow) = try Self.makeFilter(content, s)
        Self.trace("start: content+filter")

        // Native pixel size of the source, optionally scaled down to a height cap.
        let scale = CGFloat(filter.pointPixelScale)
        var w = filter.contentRect.width * scale
        var h = filter.contentRect.height * scale
        if s.resolution != .native, h > CGFloat(s.resolution.rawValue) {
            let k = CGFloat(s.resolution.rawValue) / h
            w *= k; h *= k
        }
        let width = max(64, Int(w) & ~1), height = max(64, Int(h) & ~1)

        let cfg = SCStreamConfiguration()
        cfg.width = width
        cfg.height = height
        // Ask slightly faster than the target: an exact 1/fps interval makes SCK drop callbacks that
        // arrive a hair early (→ ~55fps). Extra frames are discarded when snapping to the grid.
        cfg.minimumFrameInterval = CMTime(value: 4, timescale: CMTimeScale(s.fps * 5))
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange   // 420v, what the encoder wants
        cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        cfg.colorSpaceName = CGColorSpace.sRGB
        cfg.showsCursor = s.captureCursor
        cfg.queueDepth = 4                       // each 1440p frame is ~5.5 MB of IOSurface; 4 is plenty
        if isWindow {
            cfg.scalesToFit = true
            cfg.ignoreShadowsSingleWindow = true
            cfg.shouldBeOpaque = true
        }
        cfg.capturesAudio = s.captureAudio
        cfg.sampleRate = 48_000
        cfg.channelCount = 2
        cfg.excludesCurrentProcessAudio = true

        let session = try Self.makeEncoder(width: width, height: height, fps: s.fps,
                                           codec: s.codec, bitrate: s.bitrateMbps * 1_000_000)
        let onDisk = s.bufferStorage == .disk
        Self.trace("start: encoder created")

        let stream = SCStream(filter: filter, configuration: cfg, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQ)
        if s.captureAudio { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQ) }

        let fps = s.fps, seconds = s.replaySeconds, replayOn = s.replayEnabled, audio = s.captureAudio
        videoQ.sync {
            self.session = session
            self.fps = fps
            self.t0 = nil
            self.lastSlot = -1
            self.lastPixelBuffer = nil
            self.sawIdle = false
            self.dropped = 0
            self.encoderDrops = 0
        }
        sinkQ.sync {
            self.replay.reset(seconds: Double(seconds), onDisk: onDisk)
            self.replayOn = replayOn
            self.sinkT0 = nil
            self.hasAudio = audio
            self.nextAudioPTS = .zero
        }

        try await stream.startCapture()
        Self.trace("start: capture started")
        self.stream = stream
        outputSize = CGSize(width: width, height: height)
        isRunning = true
        // Keep App Nap / timer coalescing away from the capture threads while a game hogs the machine.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical, .idleSystemSleepDisabled], reason: "Recording gameplay")
        startFillTimer()
        startSilenceTimer()
        onChange?()
    }

    @MainActor
    func stop(keepWanted: Bool = false) async {
        if !keepWanted { wantRunning = false }
        guard isRunning else { return }
        isRunning = false
        Self.trace("stop: begin")
        await finishRecording()
        Self.trace("stop: recording finished")
        try? await stream?.stopCapture()
        Self.trace("stop: capture stopped")
        stream = nil
        videoQ.sync {
            fillTimer?.cancel(); fillTimer = nil
            if let session {
                VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(session)
            }
            session = nil
            lastPixelBuffer = nil
        }
        sinkQ.sync { silenceTimer?.cancel(); silenceTimer = nil; replay.reset(seconds: 0, onDisk: true) }
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        onChange?()
    }

    @MainActor
    func restart() async {
        let was = wantRunning
        await stop()
        if was { try? await start() }
    }

    /// Settings that apply to a running stream without restarting it (no gap in the buffer).
    func updateLive(bitrateMbps: Int, replaySeconds: Int) {
        let bps = bitrateMbps * 1_000_000
        videoQ.async {
            guard let session = self.session else { return }
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bps as CFTypeRef)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits,
                                 value: [Double(bps) * 1.5 / 8, 1.0] as CFArray)
        }
        sinkQ.async { self.replay.setSeconds(Double(replaySeconds)) }
    }

    // MARK: source

    static func makeFilter(_ content: SCShareableContent, _ s: AppSettings) throws -> (SCContentFilter, Bool) {
        let me = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
        let wanted = s.displayID == 0 ? CGMainDisplayID() : s.displayID
        let mainDisplay = content.displays.first(where: { $0.displayID == wanted }) ?? content.displays.first
        switch s.sourceKind {
        case .display:
            guard let d = mainDisplay else { throw BTError.noDisplay }
            return (SCContentFilter(display: d, excludingApplications: me, exceptingWindows: []), false)

        case .app:
            guard let app = content.applications.first(where: { $0.bundleIdentifier == s.sourceApp }) else {
                throw BTError.sourceMissing(s.sourceAppName.isEmpty ? "the app" : s.sourceAppName)
            }
            // Capture the display the app's biggest window is on; only that app's windows + audio.
            let wins = content.windows.filter { $0.owningApplication?.bundleIdentifier == s.sourceApp && $0.frame.width > 100 && $0.frame.height > 100 }
            let big = wins.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
            let d = big.flatMap { w in content.displays.first { $0.frame.intersects(w.frame) } } ?? mainDisplay
            guard let d else { throw BTError.noDisplay }
            return (SCContentFilter(display: d, including: [app], exceptingWindows: []), false)

        case .window:
            let wins = content.windows.filter {
                $0.owningApplication?.bundleIdentifier == s.sourceApp && $0.frame.width > 100 && $0.frame.height > 100
                    && $0.frame.width > 100 && $0.frame.height > 100
            }
            guard let w = wins.first(where: { $0.title == s.sourceWindow })
                    ?? wins.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else {
                throw BTError.sourceMissing(s.sourceAppName.isEmpty ? "the window" : s.sourceAppName)
            }
            return (SCContentFilter(desktopIndependentWindow: w), true)
        }
    }

    // MARK: screenshot

    /// Full native-resolution still of the current source (independent of the video stream, so it
    /// works with the replay buffer off). Saved as sRGB PNG/JPEG in the Screenshots folder.
    @MainActor
    func screenshot() async throws -> URL {
        let s = AppSettings.shared
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        let (filter, isWindow) = try Self.makeFilter(content, s)
        let scale = CGFloat(filter.pointPixelScale)
        let cfg = SCStreamConfiguration()
        cfg.width = Int(filter.contentRect.width * scale)
        cfg.height = Int(filter.contentRect.height * scale)
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.colorSpaceName = CGColorSpace.sRGB
        cfg.showsCursor = false
        if isWindow { cfg.ignoreShadowsSingleWindow = true }
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        let fmt = s.shotFormat
        let url = Library.newFileURL(prefix: "Screenshot", ext: fmt == .png ? "png" : "jpg", in: s.screenshotsURL)
        try await Task.detached(priority: .userInitiated) {
            let tmp = Library.tempURL(for: url)
            guard let dest = CGImageDestinationCreateWithURL(tmp as CFURL, (fmt == .png ? "public.png" : "public.jpeg") as CFString, 1, nil)
            else { throw BTError.writer("image") }
            let srgb = image.copy(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) ?? image
            CGImageDestinationAddImage(dest, srgb, fmt == .jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary : nil)
            guard CGImageDestinationFinalize(dest) else { throw BTError.writer("image") }
            try FileManager.default.moveItem(at: tmp, to: url)
        }.value
        return url
    }

    // MARK: encoder

    private static func makeEncoder(width: Int, height: Int, fps: Int, codec: Codec, bitrate: Int) throws -> VTCompressionSession {
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        var out: VTCompressionSession?
        let st = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height),
            codecType: codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC,
            encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &out)
        guard st == noErr, let s = out else { throw BTError.encoder(st) }

        func set(_ k: CFString, _ v: Any) { VTSessionSetProperty(s, key: k, value: v as CFTypeRef) }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue!)
        // Media engine is separate silicon; at ≤1440p it keeps 60 fps comfortably in its low-power mode.
        if height <= 1440 { set(kVTCompressionPropertyKey_MaximizePowerEfficiency, kCFBooleanTrue!) }
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse!)   // no B-frames: PTS == DTS, clean cuts
        set(kVTCompressionPropertyKey_ProfileLevel,
            codec == .h264 ? kVTProfileLevel_H264_High_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel)
        set(kVTCompressionPropertyKey_AverageBitRate, bitrate)
        set(kVTCompressionPropertyKey_DataRateLimits, [Double(bitrate) * 1.5 / 8, 1.0] as CFArray)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, fps)                 // keyframe every second
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 1.0)
        set(kVTCompressionPropertyKey_ColorPrimaries, kCMFormatDescriptionColorPrimaries_ITU_R_709_2)
        // SCK hands us sRGB-encoded values; tagging them 709 makes players brighten (washed-out look).
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_sRGB)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2)
        VTCompressionSessionPrepareToEncodeFrames(s)
        return s
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sb.isValid else { return }
        switch type {
        case .screen: handleScreen(sb)
        case .audio: handleAudio(sb)
        default: break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("Backtrack: stream stopped: \(error.localizedDescription)")
        Task { @MainActor in
            await self.stop(keepWanted: true)
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if self.wantRunning { try? await self.start() }
        }
    }

    /// videoQ
    private func handleScreen(_ sb: CMSampleBuffer) {
        guard let infos = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = infos.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else { return }
        if status == .idle { sawIdle = true; return }   // screen unchanged: repeats are legit, not drops
        guard status == .complete || status == .started, let pb = sb.imageBuffer else { return }

        let pts = sb.presentationTimeStamp.seconds
        if t0 == nil {
            t0 = pts
            lastSlot = -1
            let start = pts
            sinkQ.async { self.sinkT0 = start }
        }
        let slot = Int(((pts - t0!) * Double(fps)).rounded())
        guard slot > lastSlot else { return }          // already have a frame for this slot
        // SCK writes sRGB-encoded values but labels them BT.709; VideoToolbox would then "convert"
        // 709→sRGB (lifted mids, crushed shadows). Relabel to exactly what the session encodes so the
        // pixels pass through untouched and the stream says what it contains.
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferRemoveAttachment(pb, kCVImageBufferICCProfileKey)
        CVBufferRemoveAttachment(pb, kCVImageBufferCGColorSpaceKey)
        fill(upTo: slot - 1)
        encode(pb, slot: slot)
        lastPixelBuffer = pb
        sawIdle = false
    }

    /// Repeat the last frame for every empty slot up to `slot` (static screen / dropped frames).
    private func fill(upTo slot: Int) {
        guard let pb = lastPixelBuffer, slot > lastSlot else { return }
        if slot - lastSlot > fps * 3 {      // e.g. after sleep: don't burst thousands of frames
            lastSlot = slot
            return
        }
        if !sawIdle, lastSlot > fps * 2 { dropped += slot - lastSlot }   // ignore SCK warm-up
        for n in (lastSlot + 1)...slot { encode(pb, slot: n) }
    }

    private func startFillTimer() {
        videoQ.async {
            let t = DispatchSource.makeTimerSource(queue: self.videoQ)
            t.schedule(deadline: .now() + 0.1, repeating: 1.0 / 30, leeway: .milliseconds(5))
            t.setEventHandler { [weak self] in
                guard let self, let t0 = self.t0 else { return }
                let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
                // Lag 8 slots (~133 ms) behind real time so SCK frames that arrive late under heavy
                // GPU load still land in their own slot instead of being replaced by a repeat.
                let target = Int(((now - t0) * Double(self.fps)).rounded(.down)) - 8
                if target > self.lastSlot { self.fill(upTo: target) }
            }
            t.resume()
            self.fillTimer = t
        }
    }

    private func encode(_ pb: CVPixelBuffer, slot: Int) {
        lastSlot = slot
        guard let session else { return }
        let ts = CMTimeScale(fps)
        var props: CFDictionary?
        if forceKeyframe {
            props = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary
            forceKeyframe = false
        }
        VTCompressionSessionEncodeFrame(
            session, imageBuffer: pb,
            presentationTimeStamp: CMTime(value: CMTimeValue(slot), timescale: ts),
            duration: CMTime(value: 1, timescale: ts),
            frameProperties: props, infoFlagsOut: nil
        ) { [weak self] status, _, out in
            guard let self else { return }
            guard status == noErr, let out else { self.encoderDrops += 1; return }
            self.sinkQ.async { self.handleEncoded(out) }
        }
    }

    /// audioQ — convert immediately so SCK's pooled buffer is released right away.
    private func handleAudio(_ sb: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sb), let pcm = PCM.convert(sb) else { return }
        let hostPTS = sb.presentationTimeStamp.seconds
        sinkQ.async {
            guard let t0 = self.sinkT0 else { return }
            let rel = hostPTS - t0
            guard rel >= 0 else { return }
            self.ingestAudio(pcm, pts: CMTime(value: CMTimeValue((rel * Double(PCM.rate)).rounded()), timescale: PCM.rate))
        }
    }

    // ---- audio continuity (sinkQ). SCK sends nothing while the source is silent; AVAssetWriter
    // would then butt the next sound up against the previous one (A/V drift). Fill gaps with silence.
    private var nextAudioPTS = CMTime.zero
    private var silenceTimer: DispatchSourceTimer?

    private func deliverAudio(_ pcm: Data, pts: CMTime) {
        if replayOn { replay.appendAudio(pcm, pts: pts) }
        if let recorder, let sb = PCM.sampleBuffer(pcm, at: pts) { recorder.appendAudio(sb) }
    }

    private func ingestAudio(_ pcm: Data, pts: CMTime) {
        let frames = pcm.count / PCM.bytesPerFrame
        if pts < nextAudioPTS - CMTime(value: 48, timescale: PCM.rate) { return }   // overlaps filled silence
        if (pts - nextAudioPTS).seconds > 0.005 { fillSilence(to: pts) }
        deliverAudio(pcm, pts: pts)
        nextAudioPTS = pts + CMTime(value: CMTimeValue(frames), timescale: PCM.rate)
    }

    private func fillSilence(to end: CMTime) {
        while nextAudioPTS < end {
            let remaining = Int(((end - nextAudioPTS).seconds * Double(PCM.rate)).rounded())
            guard remaining > 0 else { break }
            let n = min(remaining, Int(PCM.rate) / 2)
            deliverAudio(Data(count: n * PCM.bytesPerFrame), pts: nextAudioPTS)
            nextAudioPTS = nextAudioPTS + CMTime(value: CMTimeValue(n), timescale: PCM.rate)
        }
    }

    private func startSilenceTimer() {
        sinkQ.async {
            let t = DispatchSource.makeTimerSource(queue: self.sinkQ)
            t.schedule(deadline: .now() + 0.5, repeating: 0.25, leeway: .milliseconds(50))
            t.setEventHandler { [weak self] in
                guard let self, self.hasAudio, let t0 = self.sinkT0 else { return }
                let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds - t0 - 0.5   // lag behind real audio
                let target = CMTime(value: CMTimeValue(now * Double(PCM.rate)), timescale: PCM.rate)
                if target > self.nextAudioPTS { self.fillSilence(to: target) }
            }
            t.resume()
            self.silenceTimer = t
        }
    }

    /// sinkQ
    private func handleEncoded(_ sb: CMSampleBuffer) {
        if replayOn { replay.appendVideo(sb) }
        recorder?.appendVideo(sb)
    }

    // MARK: actions

    struct Stats {
        var bufferedSeconds: Double; var bufferedBytes: Int; var recordingSeconds: Double?
        var framesEncoded: Int; var dropped: Int
    }

    func stats() -> Stats {
        let (frames, drops) = videoQ.sync { (lastSlot + 1, dropped + encoderDrops) }
        return sinkQ.sync {
            Stats(bufferedSeconds: replayOn ? replay.bufferedSeconds : 0,
                  bufferedBytes: replayOn ? replay.bytes : 0,
                  recordingSeconds: recorder?.seconds, framesEncoded: frames, dropped: drops)
        }
    }

    var isRecording: Bool { sinkQ.sync { recorder != nil } }

    /// Writes the replay buffer to a new file in the library.
    func saveReplay(completion: @escaping (Result<URL, Error>) -> Void) {
        sinkQ.async {
            let snap = self.replay.snapshot()
            DispatchQueue.global(qos: .utility).async {
                defer { self.sinkQ.async { self.replay.unpin(snap.pin) } }
                let final = Library.newFileURL(prefix: "Clip")
                let temp = Library.tempURL(for: final)
                do {
                    try ClipWriter.write(snap, to: temp)
                    try FileManager.default.moveItem(at: temp, to: final)
                    DispatchQueue.main.async { completion(.success(final)) }
                } catch {
                    NSLog("Backtrack: save failed: %@", String(describing: error))
                    try? FileManager.default.removeItem(at: temp)
                    DispatchQueue.main.async { completion(.failure(error)) }
                }
            }
        }
    }

    func startRecording() {
        let final = Library.newFileURL(prefix: "Recording")
        sinkQ.async {
            guard self.recorder == nil else { return }
            self.recorder = Recorder(finalURL: final, hasAudio: self.hasAudio)
            self.videoQ.async { self.forceKeyframe = true }   // start within one frame, not one GOP
        }
    }

    @MainActor
    func finishRecording() async {
        let r: Recorder? = sinkQ.sync { let r = recorder; recorder = nil; return r }
        guard let r else { return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            sinkQ.async { r.finish { _ in c.resume() } }
        }
    }
}
