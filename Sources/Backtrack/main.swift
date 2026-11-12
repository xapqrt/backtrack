import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    let model = AppModel.shared
    private var statusItem: NSStatusItem!
    private var mainWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private let statsMeter = ProcessMeter()
    private var appActivity: NSObjectProtocol?

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateStatusIcon()
        model.onStatusChange = { [weak self] in self?.updateStatusIcon() }

        registerHotkeys()
        Sounds.preload()
        HUD.warmUp()
        // Never let App Nap throttle us: a napped menu-bar app can take seconds to react to a hotkey.
        appActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "Global hotkeys must respond instantly")
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURL(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass),
                                                     andEventID: AEEventID(kAEGetURL))
        Library.shared.refresh()
        model.startIfWanted()
        if !model.hasPermission { _ = CGRequestScreenCaptureAccess() }   // adds Backtrack to the list + system prompt
        if !model.hasPermission || !UserDefaults.standard.bool(forKey: "launchedBefore") {
            UserDefaults.standard.set(true, forKey: "launchedBefore")
            showLibrary()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showLibrary(); return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Finalize an in-progress recording instead of leaving a broken file.
        guard CaptureEngine.shared.isRecording else { return .terminateNow }
        Task { @MainActor in
            await CaptureEngine.shared.finishRecording()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func registerHotkeys() {
        let s = AppSettings.shared
        HotkeyCenter.shared.register(id: 1, s.saveHotkey) { [weak self] in self?.model.saveReplay() }
        HotkeyCenter.shared.register(id: 2, s.recordHotkey) { [weak self] in self?.model.toggleRecording() }
        HotkeyCenter.shared.register(id: 3, s.shotHotkey) { [weak self] in self?.model.takeScreenshot() }
    }

    /// backtrack://save  ·  backtrack://record  ·  backtrack://library
    @objc func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let s = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let host = URL(string: s)?.host else { return }
        switch host {
        case "save": model.saveReplay()
        case "shot": model.takeScreenshot()
        case "record": model.toggleRecording()
        case "library": showLibrary()
        case "settings": showSettings()
        case "stats":   // machine-readable counters for testing: ~/Library/Caches/dev.xapqrt.backtrack/stats.json
            let st = CaptureEngine.shared.stats()
            let m = statsMeter.sample()
            let json: [String: Any] = ["running": model.running, "cpuPercent": m.cpu, "footprintMB": Double(m.rss) / 1_048_576,
                                       "framesEncoded": st.framesEncoded, "dropped": st.dropped,
                                       "bufferedSeconds": st.bufferedSeconds, "bufferedMB": Double(st.bufferedBytes) / 1_048_576,
                                       "width": CaptureEngine.shared.outputSize.width, "height": CaptureEngine.shared.outputSize.height,
                                       "error": model.lastError ?? ""]
            let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("dev.xapqrt.backtrack")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
                .write(to: dir.appendingPathComponent("stats.json"))
        case "latest":
            showLibrary()
            Library.shared.refresh()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                self.model.selectedClip = Library.shared.clips.first?.url
            }
        default: break
        }
    }

    // MARK: status item

    func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let recording = model.recordingSeconds != nil
        let name = recording ? "record.circle.fill" : (model.running ? "gobackward" : "pause.circle")
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "Backtrack")
        img?.isTemplate = !recording
        button.image = recording ? img?.withSymbolConfiguration(.init(paletteColors: [.systemRed])) : img
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let s = AppSettings.shared
        let status: String
        if !model.hasPermission { status = "Needs Screen Recording access" }
        else if let r = model.recordingSeconds { status = "● Recording  \(AppModel.mmss(r))" }
        else if model.running { status = "Replay buffer · \(AppModel.mmss(model.bufferedSeconds)) of \(AppModel.mmss(Double(s.replaySeconds)))" }
        else { status = "Paused" }
        let head = NSMenuItem(title: status, action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        menu.addItem(.separator())
        menu.addItem(item("Save Replay   \(s.saveHotkey.display)", #selector(saveReplay)))
        menu.addItem(item(model.recordingSeconds != nil ? "Stop Recording   \(s.recordHotkey.display)"
                                                         : "Start Recording   \(s.recordHotkey.display)", #selector(toggleRecording)))
        menu.addItem(item("Take Screenshot   \(s.shotHotkey.display)", #selector(takeShot)))
        menu.addItem(item(s.replayEnabled ? "Pause Replay Buffer" : "Resume Replay Buffer", #selector(toggleBuffer)))
        menu.addItem(.separator())
        menu.addItem(item("Open Library", #selector(openLibrary), "l"))
        menu.addItem(item("Settings…", #selector(openSettings), ","))
        menu.addItem(.separator())
        menu.addItem(item("Quit Backtrack", #selector(quit), "q"))
    }

    private func item(_ title: String, _ sel: Selector, _ key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        i.target = self
        return i
    }

    @objc func saveReplay() { model.saveReplay() }
    @objc func takeShot() { model.takeScreenshot() }
    @objc func toggleRecording() { model.toggleRecording() }
    @objc func toggleBuffer() {
        AppSettings.shared.replayEnabled.toggle()
        model.applySettings()
    }
    @objc func openLibrary() { showLibrary() }
    @objc func openSettings() { showSettings() }
    @objc func quit() { NSApp.terminate(nil) }

    // MARK: windows

    func showLibrary() {
        if mainWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.title = "Backtrack"
            w.identifier = NSUserInterfaceItemIdentifier("main")
            w.isReleasedWhenClosed = false
            w.minSize = NSSize(width: 1000, height: 660)
            w.backgroundColor = NSColor(Theme.bg)
            w.contentView = FirstMouseHostingView(rootView: MainView(onHotkeysChanged: { [weak self] in self?.registerHotkeys() })
                .environmentObject(model).environmentObject(Library.shared).environmentObject(AppSettings.shared))
            w.delegate = self
            w.center()
            w.setFrameAutosaveName("BacktrackMain2")
            mainWindow = w
        }
        activate()
        mainWindow?.makeKeyAndOrderFront(nil)
        model.uiVisible = true
    }

    func showSettings() {
        model.showingSettings = true
        showLibrary()
    }

    /// Accessory → regular, then activate on the next runloop turn (the policy change has to land
    /// first, or macOS ignores the request and the window opens behind the frontmost app).
    private func activate() {
        NSApp.setActivationPolicy(.regular)
        DispatchQueue.main.async {
            NSApp.activate()
            self.mainWindow?.makeKeyAndOrderFront(nil)
            self.mainWindow?.orderFrontRegardless()
        }
    }

    func windowWillClose(_ note: Notification) {
        DispatchQueue.main.async {
            let visible = self.mainWindow?.isVisible == true
            self.model.uiVisible = self.mainWindow?.isVisible == true
            if !visible { NSApp.setActivationPolicy(.accessory) }   // back to menu-bar only, no Dock icon
        }
    }
}

MainActor.assumeIsolated {
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.mainMenu = {
    let main = NSMenu()
    let appItem = NSMenuItem(); main.addItem(appItem)
    let appMenu = NSMenu()
    appMenu.addItem(withTitle: "Quit Backtrack", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    appItem.submenu = appMenu
    let editItem = NSMenuItem(); main.addItem(editItem)
    let edit = NSMenu(title: "Edit")
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    editItem.submenu = edit
    let winItem = NSMenuItem(); main.addItem(winItem)
    let win = NSMenu(title: "Window")
    win.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    win.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
    winItem.submenu = win
    return main
}()
app.run()
}
