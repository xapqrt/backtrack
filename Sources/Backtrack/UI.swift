import AppKit
import SwiftUI

// MARK: design tokens

/// Quiet graphite surfaces, one warm accent (favorites + trim), one alarm (recording).
enum Theme {
    static let bg = Color(hex: 0x111113)
    static let surface = Color(hex: 0x18181B)
    static let raised = Color(hex: 0x202024)
    static let hover = Color(hex: 0x2A2A2F)
    static let line = Color.white.opacity(0.07)
    static let text = Color(hex: 0xF2F2F0)
    static let sub = Color(hex: 0xA1A1A6)
    static let faint = Color(hex: 0x6E6E74)
    static let trim = Color(hex: 0xFFC53D)
    static let rec = Color(hex: 0xFF453A)
    static let live = Color(hex: 0x30D158)

    static let ease = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.2)   // strong ease-out
    static let press = Animation.easeOut(duration: 0.12)

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
    static func label(_ s: String) -> some View {
        Text(s).font(.system(size: 11, weight: .semibold)).foregroundStyle(faint)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: 1)
    }
}

func formatBytes(_ b: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
}

func timecode(_ s: Double) -> String {
    let t = max(0, s)
    let m = Int(t) / 60, sec = Int(t) % 60
    let f = Int((t - floor(t)) * 100)
    return String(format: "%d:%02d.%02d", m, sec, f)
}

// MARK: buttons (every pressable scales to 0.97 — the UI should feel like it heard you)

struct PrimaryButtonStyle: ButtonStyle {
    var fill: Color = Theme.text
    var fg: Color = .black
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(fg)
            .padding(.horizontal, 14).frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(fill))
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(Theme.press, value: configuration.isPressed)
    }
}

struct GhostButtonStyle: ButtonStyle {
    var fg: Color = Theme.text
    func makeBody(configuration: Configuration) -> some View {
        GhostBody(configuration: configuration, fg: fg)
    }
    private struct GhostBody: View {
        let configuration: Configuration
        let fg: Color
        @Local private var hover = false
        var body: some View {
            configuration.label
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(fg)
                .padding(.horizontal, 12).frame(height: 32)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.white.opacity(hover ? 0.10 : 0.06)))
                .contentShape(Rectangle())
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .animation(Theme.press, value: configuration.isPressed)
                .onHover { hover = $0 }
        }
    }
}

/// Round icon button used in headers and card overlays.
struct CircleButton: View {
    let symbol: String
    let help: String
    var tint: Color = Theme.text
    var size: CGFloat = 32
    var filled = false
    let action: () -> Void
    @Local private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.4, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: size, height: size)
                .background(Circle().fill(filled ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(Color.white.opacity(hover ? 0.10 : 0.0001))))
                .contentShape(Circle())
        }
        .buttonStyle(PressStyle())
        .onHover { hover = $0 }
        .help(help)
    }
}

struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(Theme.press, value: configuration.isPressed)
    }
}

struct KeyHint: View {
    let text: String
    var onLight = false
    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .foregroundStyle(onLight ? Color.black.opacity(0.45) : Theme.faint)
    }
}

/// Hosting view that takes the very first click even when Backtrack isn't the active app, so a
/// control never "eats" a click just to activate the window.
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Inline segmented choice: every option visible, one click, no popup menu to lose a selection in.
struct Segmented<T: Hashable>: View {
    @Binding var selection: T
    let options: [(T, String)]
    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, opt in
                let on = selection == opt.0
                Button { selection = opt.0 } label: {
                    Text(opt.1)
                        .font(.system(size: 12, weight: on ? .semibold : .medium))
                        .foregroundStyle(on ? Color.black : Theme.sub)
                        .padding(.horizontal, 11).frame(height: 26)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(on ? Theme.text : Color.clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.06)))
    }
}

/// Native translucent material (sidebar, HUD).
struct Material: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .sidebar
    var blending: NSVisualEffectView.BlendingMode = .behindWindow
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = blending
        v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

/// Thin circular progress ring.
struct Ring: View {
    let progress: Double
    var size: CGFloat = 14
    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.15), lineWidth: 2)
            Circle().trim(from: 0, to: max(0.03, progress)).stroke(Theme.text, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size, height: size)
    }
}

// MARK: dialogs — always as sheets on the main window

/// Menu-bar (accessory) apps can lose a free-floating modal dialog behind other windows, leaving
/// the app blocked on something you can't see. Attaching it as a sheet keeps it on top of Backtrack.
@MainActor
func presentPanel(_ panel: NSSavePanel, _ done: @escaping (NSApplication.ModalResponse) -> Void) {
    if let w = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" && $0.isVisible }) {
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
        panel.beginSheetModal(for: w, completionHandler: done)
    } else {
        NSApp.activate()
        done(panel.runModal())
    }
}

@MainActor
func presentAlert(_ alert: NSAlert, _ done: @escaping (NSApplication.ModalResponse) -> Void) {
    if let w = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" && $0.isVisible }) {
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
        alert.beginSheetModal(for: w, completionHandler: done)
    } else {
        NSApp.activate()
        done(alert.runModal())
    }
}

// MARK: sounds — loaded once at launch so a hotkey's feedback is instant

@MainActor
enum Sounds {
    private static var cache: [String: NSSound] = [:]
    static func preload() {
        for n in ["Tink", "Pop", "Bottle", "Glass", "Purr"] { _ = sound(n) }
        // One silent play spins up the audio output now instead of on the first hotkey.
        if let s = NSSound(named: "Tink") { s.volume = 0; s.play() }
    }
    private static func sound(_ name: String) -> NSSound? {
        if let s = cache[name] { return s }
        let s = NSSound(named: name)
        s?.volume = 0.6
        cache[name] = s
        return s
    }
    static func play(_ name: String) {
        guard AppSettings.shared.playSound, let s = sound(name) else { return }
        if s.isPlaying { s.stop() }
        s.play()
    }
}

// MARK: HUD toast — visible over fullscreen games, never steals focus, excluded from capture

@MainActor
enum HUD {
    private static var panel: NSPanel?
    private static var icon = NSImageView()
    private static var label = NSTextField(labelWithString: "")
    private static var hideWork: DispatchWorkItem?

    /// Build the panel once at launch; every later toast just swaps text (≈1 ms, no layout pass).
    static func warmUp() {
        let p = makePanel()
        // Put it on screen once, invisibly, so the window server has its backing ready.
        p.alphaValue = 0
        p.setFrame(NSRect(x: -400, y: -400, width: 200, height: 40), display: true)
        p.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if p.alphaValue < 0.01 { p.orderOut(nil) } }
    }

    private static func makePanel() -> NSPanel {
        if let panel { return panel }
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 40),
                        styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .screenSaver
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.appearance = NSAppearance(named: .darkAqua)

        let bg = NSVisualEffectView()
        bg.material = .hudWindow
        bg.blendingMode = .behindWindow
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 12
        bg.layer?.cornerCurve = .continuous
        bg.layer?.masksToBounds = true
        bg.layer?.borderWidth = 1
        bg.layer?.borderColor = NSColor.white.withAlphaComponent(0.08).cgColor

        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = NSColor(Theme.text)
        label.lineBreakMode = .byTruncatingMiddle
        icon.symbolConfiguration = .init(pointSize: 13, weight: .semibold)

        let stack = NSStackView(views: [icon, label])
        stack.orientation = .horizontal
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bg.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: bg.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: bg.centerYAnchor),
        ])
        p.contentView = bg
        panel = p
        return p
    }

    static func show(_ text: String, symbol: String, isError: Bool = false) {
        let p = makePanel()
        label.stringValue = text
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.contentTintColor = isError ? NSColor(Theme.rec) : NSColor(Theme.text)
        let width = min(560, ceil(label.intrinsicContentSize.width) + 16 + 10 + 18 + 16)

        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        guard let f = screen?.visibleFrame else { return }
        p.setFrame(NSRect(x: f.midX - width / 2, y: f.maxY - 40 - 18, width: width, height: 40), display: true)
        // Hotkey feedback appears instantly — no entrance animation on keyboard-triggered UI.
        p.alphaValue = 1
        p.orderFrontRegardless()

        hideWork?.cancel()
        let w = DispatchWorkItem {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                p.animator().alphaValue = 0
            }, completionHandler: { if p.alphaValue < 0.01 { p.orderOut(nil) } })
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + (text.count > 30 ? 3.0 : 1.8), execute: w)
    }
}

/// Drop-in for `@State`: the Command Line Tools SDK ships without the SwiftUI macro plugin that
/// `@State` now needs, so wrap `State` directly (SwiftUI installs nested DynamicProperties).
@propertyWrapper
struct Local<Value>: DynamicProperty {
    private let state: State<Value>
    init(wrappedValue: Value) { state = State(initialValue: wrappedValue) }
    var wrappedValue: Value {
        get { state.wrappedValue }
        nonmutating set { state.wrappedValue = newValue }
    }
    var projectedValue: Binding<Value> { state.projectedValue }
}

// MARK: process meter (shown in the capture panel so overhead is visible, not promised)

final class ProcessMeter {
    private var lastCPU: Double = 0
    private var lastWall = Date()

    /// (CPU % of one core since last call, physical footprint bytes)
    func sample() -> (cpu: Double, rss: Int64) {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        let now = Date()
        let pct = lastCPU > 0 ? (cpu - lastCPU) / now.timeIntervalSince(lastWall) * 100 : 0
        lastCPU = cpu; lastWall = now

        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return (max(0, pct), kr == KERN_SUCCESS ? Int64(info.phys_footprint) : 0)
    }
}
