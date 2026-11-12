import AppKit
import Carbon.HIToolbox

enum Codec: String, CaseIterable, Identifiable {
    case h264, hevc
    var id: String { rawValue }
    var label: String { self == .h264 ? "H.264" : "HEVC" }
}

enum CaptureResolution: Int, CaseIterable, Identifiable {
    case native = 0, p1440 = 1440, p1080 = 1080, p720 = 720
    var id: Int { rawValue }
    var label: String { self == .native ? "Native" : "\(rawValue)p" }
}

enum SourceKind: String { case display, app, window }

enum ShareMode: String, CaseIterable, Identifiable {
    case permanent, temporary
    var id: String { rawValue }
}

enum ShotFormat: String, CaseIterable, Identifiable {
    case png, jpeg
    var id: String { rawValue }
}

enum BufferStorage: String, CaseIterable, Identifiable {
    case disk, memory
    var id: String { rawValue }
}

struct Hotkey: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt   // NSEvent.ModifierFlags raw value (device-independent part)
    var key: String       // printable key label captured at record time

    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers) }

    var carbonModifiers: UInt32 {
        var m: UInt32 = 0
        if flags.contains(.command) { m |= UInt32(cmdKey) }
        if flags.contains(.option) { m |= UInt32(optionKey) }
        if flags.contains(.control) { m |= UInt32(controlKey) }
        if flags.contains(.shift) { m |= UInt32(shiftKey) }
        return m
    }

    var display: String {
        var s = ""
        if flags.contains(.control) { s += "⌃" }
        if flags.contains(.option) { s += "⌥" }
        if flags.contains(.shift) { s += "⇧" }
        if flags.contains(.command) { s += "⌘" }
        return s + key
    }

    // Two-key chords. Option + letter: free in games, never clashes with ⌃C / ⌘ shortcuts.
    static let defaultSave = Hotkey(keyCode: UInt32(kVK_ANSI_C), modifiers: NSEvent.ModifierFlags.option.rawValue, key: "C")
    static let defaultRecord = Hotkey(keyCode: UInt32(kVK_ANSI_R), modifiers: NSEvent.ModifierFlags.option.rawValue, key: "R")
    static let defaultShot = Hotkey(keyCode: UInt32(kVK_ANSI_S), modifiers: NSEvent.ModifierFlags.option.rawValue, key: "S")
}

/// UserDefaults-backed settings. Engine reads a snapshot at start; UI binds to this.
final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    private let d = UserDefaults.standard

    @Published var replayEnabled: Bool { didSet { d.set(replayEnabled, forKey: "replayEnabled") } }
    @Published var replaySeconds: Int { didSet { d.set(replaySeconds, forKey: "replaySeconds") } }
    @Published var bufferStorage: BufferStorage { didSet { d.set(bufferStorage.rawValue, forKey: "bufferStorage") } }
    @Published var fps: Int { didSet { d.set(fps, forKey: "fps") } }
    @Published var resolution: CaptureResolution { didSet { d.set(resolution.rawValue, forKey: "resolution") } }
    @Published var codec: Codec { didSet { d.set(codec.rawValue, forKey: "codec") } }
    @Published var bitrateMbps: Int { didSet { d.set(bitrateMbps, forKey: "bitrateMbps") } }
    @Published var captureCursor: Bool { didSet { d.set(captureCursor, forKey: "captureCursor") } }
    @Published var captureAudio: Bool { didSet { d.set(captureAudio, forKey: "captureAudio") } }
    @Published var displayID: UInt32 { didSet { d.set(displayID, forKey: "displayID") } } // 0 = main display
    @Published var sourceKind: SourceKind { didSet { d.set(sourceKind.rawValue, forKey: "sourceKind") } }
    @Published var sourceApp: String { didSet { d.set(sourceApp, forKey: "sourceApp") } }          // bundle id
    @Published var sourceAppName: String { didSet { d.set(sourceAppName, forKey: "sourceAppName") } }
    @Published var sourceWindow: String { didSet { d.set(sourceWindow, forKey: "sourceWindow") } }  // window title
    @Published var playSound: Bool { didSet { d.set(playSound, forKey: "playSound") } }
    @Published var libraryPath: String { didSet { d.set(libraryPath, forKey: "libraryPath") } }
    @Published var saveHotkey: Hotkey { didSet { store(saveHotkey, "saveHotkey") } }
    @Published var recordHotkey: Hotkey { didSet { store(recordHotkey, "recordHotkey") } }
    @Published var shotHotkey: Hotkey { didSet { store(shotHotkey, "shotHotkey") } }
    @Published var shotFormat: ShotFormat { didSet { d.set(shotFormat.rawValue, forKey: "shotFormat") } }
    @Published var shareMode: ShareMode { didSet { d.set(shareMode.rawValue, forKey: "shareMode") } }
    @Published var confirmUploads: Bool { didSet { d.set(confirmUploads, forKey: "confirmUploads") } }

    var libraryURL: URL {
        let u = URL(fileURLWithPath: (libraryPath as NSString).expandingTildeInPath, isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    var screenshotsURL: URL {
        let u = libraryURL.appendingPathComponent("Screenshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    var sourceLabel: String {
        switch sourceKind {
        case .display: return "Entire display"
        case .app: return sourceAppName.isEmpty ? "App" : sourceAppName
        case .window: return sourceWindow.isEmpty ? sourceAppName : "\(sourceAppName) — \(sourceWindow)"
        }
    }

    private init() {
        d.register(defaults: [
            "replayEnabled": true, "replaySeconds": 120, "bufferStorage": "disk", "fps": 60, "resolution": 1440,
            "codec": "hevc", "bitrateMbps": 20, "captureCursor": true, "captureAudio": true,
            "displayID": 0, "sourceKind": "display", "sourceApp": "", "sourceAppName": "", "sourceWindow": "",
            "playSound": true, "libraryPath": "~/Movies/Backtrack",
            "shotFormat": "png", "shareMode": "permanent", "confirmUploads": true,
        ])
        replayEnabled = d.bool(forKey: "replayEnabled")
        replaySeconds = d.integer(forKey: "replaySeconds")
        bufferStorage = BufferStorage(rawValue: d.string(forKey: "bufferStorage") ?? "disk") ?? .disk
        fps = d.integer(forKey: "fps")
        resolution = CaptureResolution(rawValue: d.integer(forKey: "resolution")) ?? .p1440
        codec = Codec(rawValue: d.string(forKey: "codec") ?? "hevc") ?? .hevc
        bitrateMbps = d.integer(forKey: "bitrateMbps")
        captureCursor = d.bool(forKey: "captureCursor")
        captureAudio = d.bool(forKey: "captureAudio")
        displayID = UInt32(d.integer(forKey: "displayID"))
        sourceKind = SourceKind(rawValue: d.string(forKey: "sourceKind") ?? "display") ?? .display
        sourceApp = d.string(forKey: "sourceApp") ?? ""
        sourceAppName = d.string(forKey: "sourceAppName") ?? ""
        sourceWindow = d.string(forKey: "sourceWindow") ?? ""
        playSound = d.bool(forKey: "playSound")
        libraryPath = d.string(forKey: "libraryPath") ?? "~/Movies/Backtrack"
        saveHotkey = Self.load("saveHotkey") ?? .defaultSave
        recordHotkey = Self.load("recordHotkey") ?? .defaultRecord
        shotHotkey = Self.load("shotHotkey") ?? .defaultShot
        shotFormat = ShotFormat(rawValue: d.string(forKey: "shotFormat") ?? "png") ?? .png
        shareMode = ShareMode(rawValue: d.string(forKey: "shareMode") ?? "permanent") ?? .permanent
        confirmUploads = d.bool(forKey: "confirmUploads")
    }

    private func store(_ h: Hotkey, _ key: String) {
        d.set(try? JSONEncoder().encode(h), forKey: key)
    }
    private static func load(_ key: String) -> Hotkey? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Hotkey.self, from: data)
    }

    /// Size of the replay buffer (video + 16-bit PCM audio).
    var estimatedBufferMB: Int {
        let video = Double(bitrateMbps) * 1_000_000 / 8 * Double(replaySeconds)
        let audio = captureAudio ? 48_000.0 * 2 * 2 * Double(replaySeconds) : 0
        return Int((video + audio) / 1_048_576)
    }
}
