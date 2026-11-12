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
        .onChange(of: s.replaySeconds) { applyLive() }
        .onChange(of: s.bufferStorage) { scheduleApply() }
        .onChange(of: s.resolution) { scheduleApply() }
        .onChange(of: s.fps) { scheduleApply() }
        .onChange(of: s.codec) { scheduleApply() }
        .onChange(of: s.bitrateMbps) { applyLive() }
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
            LabeledContent("Keep the last") {
                Segmented(selection: $s.replaySeconds, options: [(30, "30s"), (60, "1m"), (120, "2m"), (300, "5m"), (600, "10m")])
            }
            LabeledContent("Buffer stored") {
                Segmented(selection: $s.bufferStorage, options: [(.disk, "On disk"), (.memory, "In memory")])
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
            LabeledContent("Resolution") {
                Segmented(selection: $s.resolution, options: CaptureResolution.allCases.map { ($0, $0.label) })
            }
            LabeledContent("Frame rate") {
                Segmented(selection: $s.fps, options: [(30, "30"), (60, "60"), (120, "120")])
            }
            LabeledContent("Encoder") {
                Segmented(selection: $s.codec, options: [(.hevc, "HEVC"), (.h264, "H.264")])
            }
            LabeledContent("Quality") {
                Segmented(selection: $s.bitrateMbps, options: [(10, "Low"), (20, "Standard"), (35, "High"), (50, "Max")])
            }
        } header: {
            Text("Video")
        } footer: {
            Text("\(s.bitrateMbps) Mbps \(s.codec.label) at a constant \(s.fps) fps, encoded on the Media Engine — not the CPU. HEVC gives better quality per MB; H.264 plays everywhere. Quality changes apply instantly; the others restart capture for about a second.")
        }
    }

    var capture: some View {
        Section("Capture") {
            Toggle("Record sound", isOn: $s.captureAudio)
            Toggle("Show cursor in videos", isOn: $s.captureCursor)
            LabeledContent("Screenshot format") {
                Segmented(selection: $s.shotFormat, options: [(.png, "PNG"), (.jpeg, "JPEG")])
            }
        }
    }

    var sharing: some View {
        Section {
            LabeledContent("Share links") {
                Segmented(selection: $s.shareMode, options: [(.permanent, "Permanent"), (.temporary, "72 hours")])
            }
            Toggle("Ask before uploading", isOn: $s.confirmUploads)
        } header: {
            Text("Sharing")
        } footer: {
            Text(s.shareMode == .permanent
                 ? "Free, no account: catbox.moe, up to 200 MB per file. Anyone with the link can view it, and links can't be deleted. Videos are converted to H.264 so they play inline in Discord."
                 : "litterbox.catbox.moe, up to 1 GB, deleted after 72 hours. Note: blocked on some networks — if uploads fail, switch to Permanent.")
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

    private func applyLive() {
        CaptureEngine.shared.updateLive(bitrateMbps: s.bitrateMbps, replaySeconds: s.replaySeconds)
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
        presentPanel(p) { resp in
            guard resp == .OK, let u = p.url else { return }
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
