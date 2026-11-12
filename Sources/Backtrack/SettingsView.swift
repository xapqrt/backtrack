import AppKit
import Carbon.HIToolbox
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var s: AppSettings
    let onHotkeysChanged: () -> Void
    @Local private var loginItem = SMAppService.mainApp.status == .enabled
    @Local private var pendingApply: DispatchWorkItem? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Settings").font(.system(size: 26, weight: .semibold)).foregroundStyle(Theme.text)
                Text("Changes apply instantly.").font(.system(size: 12.5)).foregroundStyle(Theme.faint)
            }
            .frame(maxWidth: 680, alignment: .leading)
            .padding(.horizontal, 36).padding(.top, 44).padding(.bottom, 8)

            Form {
                shortcuts
                replay
                video
                capture
                sharing
                library
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(maxWidth: 700)
            .padding(.horizontal, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Theme.bg)
        .preferredColorScheme(.dark)
        .onChange(of: s.replayEnabled) { scheduleApply() }
        .onChange(of: s.replaySeconds) { scheduleApply() }
        .onChange(of: s.bufferStorage) { scheduleApply() }
        .onChange(of: s.resolution) { scheduleApply() }
        .onChange(of: s.fps) { scheduleApply() }
        .onChange(of: s.codec) { scheduleApply() }
        .onChange(of: s.bitrateMbps) { scheduleApply() }
        .onChange(of: s.captureCursor) { scheduleApply() }
        .onChange(of: s.captureAudio) { scheduleApply() }
    }

    var shortcuts: some View {
        Section {
            LabeledContent("Screenshot") { HotkeyField(hotkey: $s.shotHotkey, onChange: onHotkeysChanged) }
            LabeledContent("Save replay clip") { HotkeyField(hotkey: $s.saveHotkey, onChange: onHotkeysChanged) }
            LabeledContent("Start / stop recording") { HotkeyField(hotkey: $s.recordHotkey, onChange: onHotkeysChanged) }
        } header: {
            Text("Shortcuts")
        } footer: {
            Text("Two keys each: one modifier + one key, or a single F-key. They work everywhere, including fullscreen games.")
        }
    }

    var replay: some View {
        Section {
            Toggle("Instant replay", isOn: $s.replayEnabled)
            Picker("Keep the last", selection: $s.replaySeconds) {
                Text("30 seconds").tag(30); Text("1 minute").tag(60); Text("2 minutes").tag(120)
                Text("5 minutes").tag(300); Text("10 minutes").tag(600)
            }
            Picker("Buffer stored", selection: $s.bufferStorage) {
                Text("On disk — lowest RAM").tag(BufferStorage.disk)
                Text("In memory — no SSD writes").tag(BufferStorage.memory)
            }
        } header: {
            Text("Instant replay")
        } footer: {
            Text(s.bufferStorage == .disk ? "Uses about \(s.estimatedBufferMB) MB of temporary disk space; memory stays at a few MB."
                                          : "Uses about \(s.estimatedBufferMB) MB of memory.")
        }
    }

    var video: some View {
        Section {
            Picker("Resolution", selection: $s.resolution) {
                ForEach(CaptureResolution.allCases) { Text($0.label).tag($0) }
            }
            Picker("Frame rate", selection: $s.fps) {
                Text("30 fps").tag(30); Text("60 fps").tag(60); Text("120 fps").tag(120)
            }
            Picker("Encoder", selection: $s.codec) {
                Text("HEVC — best quality per MB").tag(Codec.hevc)
                Text("H.264 — plays everywhere").tag(Codec.h264)
            }
            Picker("Quality", selection: $s.bitrateMbps) {
                Text("Low · 10 Mbps").tag(10); Text("Standard · 20 Mbps").tag(20)
                Text("High · 35 Mbps").tag(35); Text("Max · 50 Mbps").tag(50)
            }
        } header: {
            Text("Video")
        } footer: {
            Text("Encoded on the Media Engine, not the CPU, at a constant frame rate.")
        }
    }

    var capture: some View {
        Section("Capture") {
            Toggle("Record sound", isOn: $s.captureAudio)
            Toggle("Show cursor in videos", isOn: $s.captureCursor)
            Picker("Screenshot format", selection: $s.shotFormat) {
                Text("PNG — lossless").tag(ShotFormat.png)
                Text("JPEG — smaller").tag(ShotFormat.jpeg)
            }
        }
    }

    var sharing: some View {
        Section {
            Picker("Share links", selection: $s.shareMode) {
                Text("Permanent · up to 200 MB").tag(ShareMode.permanent)
                Text("Expire after 72 h · up to 1 GB").tag(ShareMode.temporary)
            }
            Toggle("Ask before uploading", isOn: $s.confirmUploads)
        } header: {
            Text("Sharing")
        } footer: {
            Text("Free, no account: files go to catbox.moe. Anyone with the link can view it. Videos are converted to H.264 so they play inline in Discord and browsers.")
        }
    }

    var library: some View {
        Section("Library") {
            LabeledContent("Folder") {
                HStack(spacing: 10) {
                    Text((s.libraryPath as NSString).abbreviatingWithTildeInPath)
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Button("Change…") { chooseFolder() }
                }
            }
            Toggle("Play sounds", isOn: $s.playSound)
            Toggle("Open at login", isOn: $loginItem)
                .onChange(of: loginItem) { _, on in
                    do { on ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
                    catch { loginItem = SMAppService.mainApp.status == .enabled }
                }
        }
    }

    /// Capture changes restart the stream; debounce so a burst of edits restarts once.
    private func scheduleApply() {
        pendingApply?.cancel()
        let w = DispatchWorkItem { model.applySettings() }
        pendingApply = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w)
    }

    private func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.directoryURL = s.libraryURL
        if p.runModal() == .OK, let u = p.url {
            s.libraryPath = u.path
            Library.shared.refresh()
        }
    }
}

/// Click, then press the new shortcut. Accepts exactly one modifier + one key, or a lone F-key.
struct HotkeyField: View {
    @Binding var hotkey: Hotkey
    let onChange: () -> Void
    @Local private var recording = false
    @Local private var monitor: Any? = nil

    var body: some View {
        Button { recording ? stop() : start() } label: {
            Text(recording ? "Press keys…" : hotkey.display)
                .font(.system(size: 12.5, weight: .medium, design: .rounded))
                .foregroundStyle(recording ? Theme.trim : Theme.text)
                .frame(minWidth: 96).frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(recording ? 0.1 : 0.06)))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(recording ? Theme.trim.opacity(0.6) : .clear))
        }
        .buttonStyle(PressStyle())
        .onDisappear { stop() }
    }

    private func start() {
        recording = true
        HotkeyCenter.shared.unregisterAll()   // so the current shortcut doesn't fire while rebinding
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == UInt16(kVK_Escape) { stop(); return nil }
            let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
            let isF = Self.fKeys[e.keyCode] != nil
            let modCount = [NSEvent.ModifierFlags.command, .option, .control, .shift].filter { mods.contains($0) }.count
            guard (isF && modCount == 0) || modCount == 1 else { NSSound.beep(); return nil }
            hotkey = Hotkey(keyCode: UInt32(e.keyCode), modifiers: mods.rawValue, key: Self.name(e))
            stop()
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if recording { recording = false; onChange() }
    }

    static let fKeys: [UInt16: String] = [
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
        101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15",
    ]

    static func name(_ e: NSEvent) -> String {
        if let f = fKeys[e.keyCode] { return f }
        switch Int(e.keyCode) {
        case kVK_Space: return "Space"
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        default: return (e.charactersIgnoringModifiers ?? "?").uppercased()
        }
    }
}
