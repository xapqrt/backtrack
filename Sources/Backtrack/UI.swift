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

// MARK: HUD toast — visible over fullscreen games, never steals focus, excluded from capture

@MainActor
enum HUD {
    private static var panel: NSPanel?
    private static var hideWork: DispatchWorkItem?

    static func show(_ text: String, symbol: String, isError: Bool = false) {
        let view = HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isError ? Theme.rec : Theme.text)
            Text(text).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text)
        }
        .padding(.horizontal, 16).frame(height: 40)
        .background(Material(material: .hudWindow, blending: .behindWindow))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.08)))
        .fixedSize()
        .preferredColorScheme(.dark)

        let host = NSHostingView(rootView: view)
        let size = host.fittingSize
        let p: NSPanel = panel ?? {
            let p = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.level = .screenSaver
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel = p
            return p
        }()
        p.contentView = host
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        guard let f = screen?.visibleFrame else { return }
        let target = NSRect(x: f.midX - size.width / 2, y: f.maxY - size.height - 18, width: size.width, height: size.height)
        let wasVisible = p.isVisible && p.alphaValue > 0.5
        p.setFrame(wasVisible ? target : target.offsetBy(dx: 0, dy: 8), display: true)
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            p.animator().alphaValue = 1
            p.animator().setFrame(target, display: true)
        }
        hideWork?.cancel()
        let w = DispatchWorkItem {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.15
                p.animator().alphaValue = 0
            }, completionHandler: { if p.alphaValue < 0.01 { p.orderOut(nil) } })
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: w)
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
