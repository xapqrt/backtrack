import AppKit
import ScreenCaptureKit

enum LibraryPage: String, CaseIterable, Identifiable {
    case all, clips, recordings, screenshots, favorites
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: "All"; case .clips: "Clips"; case .recordings: "Recordings"
        case .screenshots: "Screenshots"; case .favorites: "Favorites"
        }
    }
    var symbol: String {
        switch self {
        case .all: "square.grid.2x2"; case .clips: "film"; case .recordings: "record.circle"
        case .screenshots: "photo"; case .favorites: "star"
        }
    }
    func includes(_ c: Clip) -> Bool {
        switch self {
        case .all: true; case .clips: c.kind == .clip; case .recordings: c.kind == .recording
        case .screenshots: c.kind == .screenshot; case .favorites: c.favorite
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()
    let engine = CaptureEngine.shared
    let settings = AppSettings.shared

    @Published var hasPermission = CGPreflightScreenCaptureAccess()
    @Published var running = false
    @Published var bufferedSeconds: Double = 0
    @Published var bufferedBytes = 0
    @Published var recordingSeconds: Double?
    @Published var saving = false
    @Published var lastError: String?
    @Published var selectedClip: URL?
    @Published var page: LibraryPage = .all
    @Published var showingSettings = false
    @Published var showingShared = false
    /// The item whose link was just created — the UI pops the link open so it can't be missed.
    @Published var justShared: URL?
    /// Upload progress per item (nil = idle). 0…1 for preparing+uploading combined.
    @Published var sharing: [URL: Double] = [:]
    @Published var cpu: Double = 0
    @Published var memory: Int64 = 0
    @Published var dropped = 0
    @Published var framesEncoded = 0

    private var statsTimer: Timer?
    private let meter = ProcessMeter()
    /// The UI is the only consumer of stats; poll fast only while a window is visible.
    var uiVisible = false { didSet { scheduleStats() } }
    var onStatusChange: (() -> Void)?

    init() {
        engine.onChange = { [weak self] in
            Task { @MainActor in self?.syncState() }
        }
        scheduleStats()
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.engine.stop(keepWanted: true) }
        }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                self?.startIfWanted()
            }
        }
        // App / window capture: start automatically when the chosen game launches.
        ws.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let id = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            Task { @MainActor in
                guard let self, self.settings.sourceKind != .display, id == self.settings.sourceApp, !self.running else { return }
                try? await Task.sleep(nanoseconds: 3_000_000_000)   // let it open a window
                self.startIfWanted()
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in if self?.running == true { await self?.engine.restart() } }
        }
    }

    private func scheduleStats() {
        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: uiVisible ? 1.0 : 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        statsTimer?.tolerance = 0.3
    }

    private func syncState() {
        running = engine.isRunning
        onStatusChange?()
    }

    private func tick() {
        if !hasPermission {
            hasPermission = CGPreflightScreenCaptureAccess()
            if hasPermission { startIfWanted() }
        }
        if uiVisible {
            let m = meter.sample()
            cpu = m.cpu; memory = m.rss
        }
        guard running else {
            if bufferedSeconds != 0 || recordingSeconds != nil { bufferedSeconds = 0; recordingSeconds = nil }
            return
        }
        let s = engine.stats()
        bufferedSeconds = s.bufferedSeconds
        bufferedBytes = s.bufferedBytes
        dropped = s.dropped
        framesEncoded = s.framesEncoded
        let wasRecording = recordingSeconds != nil
        recordingSeconds = s.recordingSeconds
        if wasRecording != (recordingSeconds != nil) { onStatusChange?() }
    }

    /// Engine runs whenever the replay buffer is enabled or a recording is in progress.
    func startIfWanted() {
        guard hasPermission, settings.replayEnabled, !running else { return }
        Task { await start() }
    }

    func start() async {
        do {
            try await engine.start()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
            hasPermission = CGPreflightScreenCaptureAccess()
        }
        syncState()
    }

    func applySettings() {
        Task {
            let wasRecording = engine.isRecording
            await engine.stop()
            if settings.replayEnabled || wasRecording { await start() }
            syncState()
        }
    }

    func saveReplay() {
        guard running, settings.replayEnabled else {
            HUD.show(lastError ?? "Replay buffer is off", symbol: "exclamationmark.circle", isError: true)
            return
        }
        guard !saving else { return }
        saving = true
        Sounds.play("Tink")
        HUD.show("Clipping last \(Self.mmss(bufferedSeconds))…", symbol: "gobackward")
        let secs = bufferedSeconds
        engine.saveReplay { [weak self] result in
            guard let self else { return }
            self.saving = false
            switch result {
            case .success:
                HUD.show("Clipped last \(Self.mmss(secs))", symbol: "checkmark")
                Library.shared.refresh()
            case .failure(let e):
                HUD.show(e.localizedDescription, symbol: "exclamationmark.triangle", isError: true)
            }
        }
    }

    /// Set the moment a start is requested, so a second press during engine start-up cancels it
    /// instead of racing a second start.
    private var recordPending = false
    private var recordToken = 0

    func toggleRecording() {
        CaptureEngine.trace("hotkey: toggleRecording")
        if recordPending || recordingSeconds != nil || engine.isRecording {
            let wasPending = recordPending && recordingSeconds == nil
            recordPending = false
            if wasPending { return }   // the pending start sees the flag and bails out
            // Feedback first, on the key press itself; the file finishes in the background.
            Sounds.play("Bottle")
            HUD.show("Recording saved", symbol: "checkmark")
            let secs = recordingSeconds
            recordingSeconds = nil
            onStatusChange?()
            CaptureEngine.trace("record: stop feedback shown")
            Task {
                await engine.finishRecording()
                _ = secs
                if !settings.replayEnabled { await engine.stop() }
                Library.shared.refresh()
                syncState()
            }
        } else {
            recordPending = true
            recordToken += 1
            let token = recordToken
            Sounds.play("Pop")
            HUD.show("Recording", symbol: "record.circle", isError: true)
            CaptureEngine.trace("record: start feedback shown")
            Task {
                if !running { await start() }
                guard recordPending, token == recordToken else {     // cancelled or superseded while starting
                    if !recordPending, recordingSeconds == nil, !engine.isRecording, !settings.replayEnabled {
                        await engine.stop()
                    }
                    syncState()
                    return
                }
                guard running else {
                    recordPending = false
                    HUD.show(lastError ?? "Couldn't start capture", symbol: "exclamationmark.triangle", isError: true)
                    return
                }
                engine.startRecording()
                recordingSeconds = 0
                recordPending = false
                CaptureEngine.trace("record: recording started")
                onStatusChange?()
            }
        }
    }

    func takeScreenshot() {
        guard hasPermission else { HUD.show("Screen Recording access needed", symbol: "exclamationmark.triangle", isError: true); return }
        Sounds.play("Purr")
        Task {
            do {
                let url = try await engine.screenshot()
                HUD.show("Screenshot saved", symbol: "camera")
                Library.shared.refresh()
                _ = url
            } catch {
                HUD.show(error.localizedDescription, symbol: "exclamationmark.triangle", isError: true)
            }
        }
    }

    func toggleFavorite(_ clip: Clip) {
        Library.shared.setFavorite(clip, !clip.favorite)
    }

    /// Upload (or re-copy an existing link). The link lands on the clipboard either way.
    func share(_ clip: Clip, force: Bool = false) {
        if let link = clip.link, !force {
            copyText(link)
            HUD.show("Link copied", symbol: "link")
            return
        }
        guard sharing[clip.url] == nil else { return }
        if settings.confirmUploads {
            let a = NSAlert()
            a.messageText = "Upload to get a share link?"
            a.informativeText = settings.shareMode == .permanent
                ? "The file goes to catbox.moe. Anyone with the link can watch it, and permanent links can't be deleted later."
                : "The file goes to litterbox.catbox.moe. Anyone with the link can watch it for 72 hours, then it's deleted."
            a.addButton(withTitle: "Upload")
            a.addButton(withTitle: "Cancel")
            a.showsSuppressionButton = true
            a.suppressionButton?.title = "Don't ask again"
            presentAlert(a) { [weak self] resp in
                guard let self, resp == .alertFirstButtonReturn else { return }
                if a.suppressionButton?.state == .on { self.settings.confirmUploads = false }
                self.upload(clip)
            }
            return
        }
        upload(clip)
    }

    private func upload(_ clip: Clip) {
        guard sharing[clip.url] == nil else { return }
        sharing[clip.url] = 0
        let needsPrep = !clip.isImage
        Task {
            do {
                let link = try await ShareService.share(clip, mode: settings.shareMode) { [weak self] phase in
                    switch phase {
                    case .preparing(let p): self?.sharing[clip.url] = needsPrep ? Double(p) * 0.4 : 0
                    case .uploading(let p): self?.sharing[clip.url] = (needsPrep ? 0.4 : 0) + Double(p) * (needsPrep ? 0.6 : 1)
                    }
                }
                sharing[clip.url] = nil
                Library.shared.setLink(clip.url, link)
                ShareHistory.shared.add(link, for: clip)
                justShared = clip.url
                copyText(link)
                Sounds.play("Glass")
                HUD.show("Link copied · \(link.replacingOccurrences(of: "https://", with: ""))", symbol: "link")
            } catch {
                sharing[clip.url] = nil
                HUD.show(error.localizedDescription, symbol: "exclamationmark.triangle", isError: true)
            }
        }
    }

    func copyText(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    func requestPermission() {
        if !CGRequestScreenCaptureAccess() {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        }
    }

    func relaunch() {
        let path = Bundle.main.bundlePath
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 0.6; /usr/bin/open \"\(path)\""]
        try? p.run()
        NSApp.terminate(nil)
    }

    static func mmss(_ s: Double) -> String {
        let t = max(0, Int(s.rounded(.down)))
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
                         : String(format: "%d:%02d", t / 60, t % 60)
    }
}
