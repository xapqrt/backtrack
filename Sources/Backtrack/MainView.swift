import AppKit
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers

struct MainView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var library: Library
    let onHotkeysChanged: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Sidebar()
                .frame(width: 236)
                .background(Material(material: .sidebar))
            Rectangle().fill(Color.black.opacity(0.5)).frame(width: 1)
            ZStack {
                Theme.bg
                if model.showingSettings {
                    SettingsView(onHotkeysChanged: onHotkeysChanged)
                } else if model.showingShared {
                    SharedLinksPage()
                } else if !model.hasPermission {
                    PermissionPane()
                } else if let url = model.selectedClip, let clip = library.clips.first(where: { $0.url == url }) {
                    Group {
                        if clip.isImage { ImageViewer(clip: clip) } else { EditorView(clip: clip) }
                    }
                    .id(clip.url)
                } else {
                    Gallery()
                }
            }
        }
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            library.refresh()
        }
    }
}

// MARK: sidebar

struct Sidebar: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var library: Library
    @ObservedObject private var history = ShareHistory.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Spacer().frame(height: 52)   // traffic lights

            Theme.label("Library").padding(.horizontal, 22).padding(.bottom, 6)
            ForEach(LibraryPage.allCases) { p in
                NavRow(page: p, count: library.clips.filter { p.includes($0) }.count,
                       selected: model.page == p && model.selectedClip == nil && !model.showingSettings && !model.showingShared) {
                    model.page = p
                    model.selectedClip = nil
                    model.showingSettings = false
                    model.showingShared = false
                }
            }

            Theme.label("Sharing").padding(.horizontal, 22).padding(.top, 16).padding(.bottom, 6)
            SidebarRow(symbol: "link", title: "Shared links", count: history.items.count,
                       selected: model.showingShared && !model.showingSettings) {
                model.showingShared = true; model.showingSettings = false; model.selectedClip = nil
            }

            Spacer()
            SidebarRow(symbol: "gearshape", title: "Settings", selected: model.showingSettings) {
                model.showingSettings.toggle()
            }
            CapturePanel().padding(12).padding(.top, 2)
        }
    }
}

struct SidebarRow: View {
    let symbol: String
    let title: String
    var count: Int = 0
    let selected: Bool
    let action: () -> Void
    @Local private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(selected ? Theme.text : Theme.sub).frame(width: 18)
                Text(title).font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Theme.text : Theme.sub)
                Spacer()
                if count > 0 {
                    Text("\(count)").font(.system(size: 11.5, weight: .medium, design: .rounded)).foregroundStyle(Theme.faint)
                }
            }
            .padding(.horizontal, 10).frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.white.opacity(selected ? 0.09 : (hover ? 0.04 : 0))))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .onHover { hover = $0 }
    }
}

/// Every link ever made — survives renames and deleted clips.
struct SharedLinksPage: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var history = ShareHistory.shared
    @EnvironmentObject var library: Library

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Shared links").font(.system(size: 26, weight: .semibold)).foregroundStyle(Theme.text)
                Text(history.items.isEmpty ? "Nothing shared yet" : "\(history.items.count) links · kept even if you delete the clip")
                    .font(.system(size: 12.5)).foregroundStyle(Theme.faint)
            }
            .padding(.horizontal, 36).padding(.top, 44).padding(.bottom, 24)

            if history.items.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "link").font(.system(size: 32, weight: .ultraLight)).foregroundStyle(Theme.faint)
                    Text("No links yet").font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.sub)
                    Text("Open a clip and press Share — the link shows up here for good.")
                        .font(.system(size: 12.5)).foregroundStyle(Theme.faint)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity).padding(.bottom, 60)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(history.items) { item in LinkRow(item: item) }
                    }
                    .padding(.horizontal, 36).padding(.bottom, 40)
                }
            }
        }
    }
}

struct LinkRow: View {
    let item: SharedLink
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var library: Library
    @Local private var hover = false
    @Local private var copied = false
    @Local private var thumb: NSImage? = nil

    var local: Clip? { library.clips.first { $0.url.lastPathComponent == item.fileName } }

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.surface)
                if let thumb { Image(nsImage: thumb).resizable().aspectRatio(contentMode: .fill) }
                else { Image(systemName: item.isImage ? "photo" : "film").foregroundStyle(Theme.faint) }
            }
            .frame(width: 96, height: 54)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                Text(item.link).font(Theme.mono(12.5, .medium)).foregroundStyle(Theme.text).lineLimit(1).textSelection(.enabled)
                Text("\((item.fileName as NSString).deletingPathExtension) · \(item.date.formatted(.relative(presentation: .named)))\(local == nil ? " · file deleted" : "")")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.faint).lineLimit(1)
            }
            Spacer(minLength: 12)
            Button(copied ? "Copied" : "Copy") { model.copyText(item.link); copied = true }
                .buttonStyle(PrimaryButtonStyle())
            CircleButton(symbol: "safari", help: "Open in browser", tint: Theme.sub) {
                if let u = URL(string: item.link) { NSWorkspace.shared.open(u) }
            }
            if let local {
                CircleButton(symbol: "arrow.right.circle", help: "Open the clip", tint: Theme.sub) {
                    model.showingShared = false; model.selectedClip = local.url
                }
            }
            CircleButton(symbol: "xmark", help: "Remove from this list (the link keeps working)", tint: Theme.faint) {
                ShareHistory.shared.remove(item)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(hover ? 0.06 : 0.035)))
        .onHover { hover = $0 }
        .onAppear { if let local { Library.shared.thumbnail(for: local.url) { thumb = $0 } } }
    }
}

struct NavRow: View {
    let page: LibraryPage
    let count: Int
    let selected: Bool
    let action: () -> Void
    @Local private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: selected && page == .favorites ? "star.fill" : page.symbol)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(selected ? (page == .favorites ? Theme.trim : Theme.text) : Theme.sub)
                    .frame(width: 18)
                Text(page.title).font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Theme.text : Theme.sub)
                Spacer()
                if count > 0 {
                    Text("\(count)").font(.system(size: 11.5, weight: .medium, design: .rounded)).foregroundStyle(Theme.faint)
                }
            }
            .padding(.horizontal, 10).frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.white.opacity(selected ? 0.09 : (hover ? 0.04 : 0))))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .onHover { hover = $0 }
    }
}

/// Source + status + the three capture actions, tucked into the bottom of the sidebar.
struct CapturePanel: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var settings: AppSettings
    @Local private var showSources = false

    var body: some View {
        let recording = model.recordingSeconds != nil
        VStack(alignment: .leading, spacing: 12) {
            Button { showSources.toggle() } label: {
                HStack(spacing: 8) {
                    Image(systemName: sourceIcon).font(.system(size: 12)).foregroundStyle(Theme.sub).frame(width: 16)
                    Text(settings.sourceLabel).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.text).lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.faint)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showSources, arrowEdge: .trailing) { SourcePicker(close: { showSources = false }) }
            .help("Choose what to capture")

            HStack(spacing: 7) {
                Circle().fill(dotColor).frame(width: 7, height: 7)
                    .shadow(color: dotColor.opacity(0.6), radius: recording ? 4 : 0)
                Text(statusText).font(.system(size: 12)).foregroundStyle(recording ? Theme.rec : Theme.sub).lineLimit(1)
                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                ActionTile(symbol: "camera", label: "Shot", key: settings.shotHotkey.display, action: model.takeScreenshot)
                ActionTile(symbol: "gobackward", label: "Clip", key: settings.saveHotkey.display, enabled: model.running && settings.replayEnabled,
                           action: model.saveReplay)
                ActionTile(symbol: recording ? "stop.fill" : "record.circle", label: recording ? "Stop" : "Record",
                           key: settings.recordHotkey.display, tint: Theme.rec, active: recording, action: model.toggleRecording)
            }

            Text(meter).font(.system(size: 10.5, design: .rounded)).foregroundStyle(Theme.faint).lineLimit(1)
                .help("Backtrack's own CPU and memory. 'Repeated' counts frames that had to be duplicated — 0 is perfect.")
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.045)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.06)))
    }

    var sourceIcon: String {
        switch settings.sourceKind { case .display: "display"; case .app: "app.dashed"; case .window: "macwindow" }
    }
    var dotColor: Color {
        if model.recordingSeconds != nil { return Theme.rec }
        if model.running { return Theme.live }
        return model.lastError != nil ? Theme.trim : Theme.faint
    }
    var statusText: String {
        if let r = model.recordingSeconds { return "Recording · \(AppModel.mmss(r))" }
        if model.running {
            return settings.replayEnabled ? "Replay · \(AppModel.mmss(model.bufferedSeconds)) buffered" : "Live"
        }
        if let e = model.lastError { return e }
        return settings.replayEnabled ? "Starting…" : "Replay off"
    }
    var meter: String {
        guard model.running else { return "Idle" }
        let h = Int(CaptureEngine.shared.outputSize.height)
        var s = "\(h)p\(settings.fps) · \(String(format: "%.0f", model.cpu))% CPU · \(formatBytes(model.memory))"
        if model.dropped > 0 { s += " · \(model.dropped) repeated" }
        return s
    }
}

struct ActionTile: View {
    let symbol: String
    let label: String
    let key: String
    var enabled = true
    var tint: Color = Theme.text
    var active = false
    let action: () -> Void
    @Local private var hover = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 15, weight: .regular))
                    .foregroundStyle(active ? .white : (tint == Theme.text ? Theme.text : tint))
                Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(active ? .white : Theme.sub)
            }
            .frame(maxWidth: .infinity).frame(height: 54)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(active ? Theme.rec : Color.white.opacity(hover ? 0.09 : 0.05)))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .onHover { hover = $0 }
        .help("\(label)  \(key)")
    }
}

// MARK: gallery

struct Gallery: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var library: Library
    @EnvironmentObject var settings: AppSettings
    @Local private var query = ""

    var items: [Clip] {
        library.clips.filter { model.page.includes($0) && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.page.title).font(.system(size: 26, weight: .semibold)).foregroundStyle(Theme.text)
                    Text(subtitle).font(.system(size: 12.5)).foregroundStyle(Theme.faint)
                }
                Spacer()
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").font(.system(size: 11.5)).foregroundStyle(Theme.faint)
                    TextField("Search", text: $query).textFieldStyle(.plain).font(.system(size: 13)).foregroundStyle(Theme.text)
                }
                .padding(.horizontal, 11).frame(width: 220, height: 32)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.06)))
            }
            .padding(.horizontal, 36).padding(.top, 44).padding(.bottom, 24)

            if items.isEmpty {
                EmptyGallery(page: model.page, searching: !query.isEmpty)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 250, maximum: 380), spacing: 22)], spacing: 30) {
                        ForEach(items) { clip in
                            ClipCard(clip: clip)
                        }
                    }
                    .padding(.horizontal, 36).padding(.bottom, 40)
                }
            }
        }
    }

    var subtitle: String {
        let total = items.reduce(Int64(0)) { $0 + $1.size }
        let n = items.count
        return n == 0 ? "Nothing yet" : "\(n) \(n == 1 ? "item" : "items") · \(formatBytes(total))"
    }
}

struct ClipCard: View {
    let clip: Clip
    @EnvironmentObject var model: AppModel
    @Local private var thumb: NSImage? = nil
    @Local private var hover = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack {
                Rectangle().fill(Theme.surface)
                if let thumb {
                    Image(nsImage: thumb).resizable().aspectRatio(contentMode: .fill)
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(hover ? 0.16 : 0.06)))
            .overlay(alignment: .bottomTrailing) {
                if let d = clip.duration {
                    Text(AppModel.mmss(d)).font(.system(size: 11, weight: .semibold, design: .rounded)).foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Capsule().fill(Color.black.opacity(0.55)))
                        .padding(9)
                }
            }
            .overlay(alignment: .topLeading) {
                if clip.kind == .recording {
                    HStack(spacing: 5) {
                        Circle().fill(Theme.rec).frame(width: 6, height: 6)
                        Text("Recording").font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(.white).padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(Color.black.opacity(0.55))).padding(9)
                }
            }
            .overlay(alignment: .topTrailing) {
                HStack(spacing: 6) {
                    if let p = model.sharing[clip.url] {
                        Ring(progress: p, size: 15).frame(width: 30, height: 30).background(Circle().fill(.ultraThinMaterial))
                    } else if hover || clip.link != nil {
                        CircleButton(symbol: clip.link != nil ? "link" : "arrow.up.forward", help: clip.link != nil ? "Copy share link" : "Share link",
                                     size: 30, filled: true) { model.share(clip) }
                    }
                    if hover || clip.favorite {
                        CircleButton(symbol: clip.favorite ? "star.fill" : "star", help: clip.favorite ? "Unfavorite" : "Favorite",
                                     tint: clip.favorite ? Theme.trim : Theme.text, size: 30, filled: true) { model.toggleFavorite(clip) }
                    }
                }
                .padding(9)
            }
            .contentShape(Rectangle())
            .onTapGesture { model.selectedClip = clip.url }

            VStack(alignment: .leading, spacing: 3) {
                Text(clip.title).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text).lineLimit(1)
                Text("\(clip.kindLabel) · \(clip.date.formatted(.relative(presentation: .named))) · \(formatBytes(clip.size))")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.faint).lineLimit(1)
            }
            .padding(.horizontal, 2)
        }
        .onHover { hover = $0 }
        .onDrag { NSItemProvider(contentsOf: clip.url) ?? NSItemProvider() }
        .contextMenu { ItemMenu(clip: clip) }
        .onAppear { Library.shared.thumbnail(for: clip.url) { thumb = $0 } }
    }
}

struct ItemMenu: View {
    @EnvironmentObject var model: AppModel
    let clip: Clip
    var body: some View {
        Button("Open") { model.selectedClip = clip.url }
        Button(clip.favorite ? "Remove from Favorites" : "Add to Favorites") { model.toggleFavorite(clip) }
        Divider()
        Button(clip.link != nil ? "Copy Share Link" : "Upload & Copy Share Link") { model.share(clip) }
        if clip.link != nil { Button("Upload Again") { model.share(clip, force: true) } }
        Button("Copy File") { copyFile(clip.url) }
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([clip.url]) }
        Button("Rename…") { renamePrompt(clip) { model.selectedClip = $0 } }
        Divider()
        Button("Move to Trash") {
            if model.selectedClip == clip.url { model.selectedClip = nil }
            Library.shared.trash(clip)
        }
    }
}

struct EmptyGallery: View {
    let page: LibraryPage
    let searching: Bool
    @EnvironmentObject var settings: AppSettings
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: searching ? "magnifyingglass" : page.symbol)
                .font(.system(size: 34, weight: .ultraLight)).foregroundStyle(Theme.faint)
            Text(searching ? "No matches" : headline).font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.sub)
            if !searching {
                Text(hint).font(.system(size: 12.5)).foregroundStyle(Theme.faint).multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 60)
    }
    var headline: String {
        switch page {
        case .favorites: "No favorites yet"
        case .screenshots: "No screenshots yet"
        case .recordings: "No recordings yet"
        default: "No clips yet"
        }
    }
    var hint: String {
        switch page {
        case .favorites: "Hover a clip and tap the star to keep it here."
        case .screenshots: "Press \(settings.shotHotkey.display) anywhere, even in a fullscreen game."
        case .recordings: "Press \(settings.recordHotkey.display) to start and stop a full recording."
        default: "Press \(settings.saveHotkey.display) to save the last \(AppModel.mmss(Double(settings.replaySeconds)))."
        }
    }
}

// MARK: detail chrome

/// Back button + title + item actions, shared by the editor and the screenshot viewer.
struct DetailHeader: View {
    let clip: Clip
    var subtitle: String
    var onTrash: () -> Void = {}
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 14) {
            Button { model.selectedClip = nil } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left").font(.system(size: 12, weight: .semibold))
                    Text(model.page.title).font(.system(size: 13, weight: .medium))
                }
                .foregroundStyle(Theme.sub)
                .padding(.horizontal, 10).frame(height: 30)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.06)))
            }
            .buttonStyle(PressStyle())
            .keyboardShortcut(.escape, modifiers: [])

            VStack(alignment: .leading, spacing: 2) {
                Text(clip.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                Text(subtitle).font(.system(size: 11.5)).foregroundStyle(Theme.faint).lineLimit(1)
            }
            Spacer()

            HStack(spacing: 4) {
                CircleButton(symbol: clip.favorite ? "star.fill" : "star", help: "Favorite",
                             tint: clip.favorite ? Theme.trim : Theme.sub) { model.toggleFavorite(clip) }
                CircleButton(symbol: "doc.on.doc", help: "Copy file — paste into Discord, Finder…", tint: Theme.sub) {
                    copyFile(clip.url); HUD.show("File copied", symbol: "doc.on.doc")
                }
                CircleButton(symbol: "folder", help: "Show in Finder", tint: Theme.sub) {
                    NSWorkspace.shared.activateFileViewerSelecting([clip.url])
                }
                CircleButton(symbol: "pencil", help: "Rename", tint: Theme.sub) { renamePrompt(clip) { model.selectedClip = $0 } }
                CircleButton(symbol: "trash", help: "Move to Trash", tint: Theme.sub) {
                    onTrash()
                    model.selectedClip = nil
                    Library.shared.trash(clip)
                }
            }
            ShareButton(clip: clip)
        }
        .padding(.horizontal, 28).padding(.top, 40).padding(.bottom, 18)
    }
}

struct ShareButton: View {
    let clip: Clip
    @EnvironmentObject var model: AppModel
    @Local private var showLink = false

    var body: some View {
        Group {
            if let p = model.sharing[clip.url] {
                HStack(spacing: 7) {
                    Ring(progress: p, size: 13)
                    Text(p < 0.4 && !clip.isImage ? "Preparing…" : "Uploading \(Int(p * 100))%")
                }
                .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.sub)
                .padding(.horizontal, 14).frame(height: 32)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.06)))
            } else if let link = clip.link {
                // The link stays visible on the clip — click to copy, open, or re-upload.
                Button { showLink = true } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "link").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.trim)
                        Text(shortLink(link)).font(Theme.mono(11.5, .medium)).foregroundStyle(Theme.text).lineLimit(1)
                    }
                    .padding(.horizontal, 12).frame(height: 32)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.08)))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.trim.opacity(0.35)))
                }
                .buttonStyle(PressStyle())
                .help("Share link — click for options")
                .popover(isPresented: $showLink, arrowEdge: .bottom) { LinkCard(link: link, clip: clip, close: { showLink = false }) }
            } else {
                Button { model.share(clip) } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "arrow.up.forward").font(.system(size: 11.5, weight: .semibold))
                        Text("Share")
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .help("Upload and get a link you can paste anywhere")
            }
        }
        .onChange(of: model.justShared) { _, url in
            if url == clip.url { showLink = true; model.justShared = nil }
        }
    }
}

func shortLink(_ link: String) -> String {
    link.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "files.catbox.moe/", with: "catbox.moe/")
}

/// The link, big and copyable, with the useful actions next to it.
struct LinkCard: View {
    let link: String
    var clip: Clip? = nil
    var close: () -> Void = {}
    @EnvironmentObject var model: AppModel
    @Local private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.live)
                Text("Share link").font(.system(size: 13, weight: .semibold))
                Spacer()
            }
            Text(link)
                .font(Theme.mono(12, .medium)).foregroundStyle(Theme.text)
                .textSelection(.enabled)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.06)))
            HStack(spacing: 8) {
                Button(copied ? "Copied" : "Copy link") {
                    model.copyText(link); copied = true
                }.buttonStyle(PrimaryButtonStyle())
                Button("Open") { if let u = URL(string: link) { NSWorkspace.shared.open(u) } }
                    .buttonStyle(GhostButtonStyle())
                Spacer()
                if let clip {
                    Button("Upload again") { close(); model.share(clip, force: true) }
                        .buttonStyle(GhostButtonStyle(fg: Theme.sub))
                }
            }
            Text("Always saved under Shared links in the sidebar, even if you delete the clip.")
                .font(.system(size: 11)).foregroundStyle(Theme.faint)
        }
        .padding(16).frame(width: 380)
        .preferredColorScheme(.dark)
    }
}

struct ImageViewer: View {
    let clip: Clip
    @Local private var image: NSImage? = nil
    var body: some View {
        VStack(spacing: 0) {
            DetailHeader(clip: clip, subtitle: subtitle)
            ZStack {
                if let image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .shadow(color: .black.opacity(0.4), radius: 24, y: 8)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 28).padding(.bottom, 20)
            HStack {
                Text("Drag the image out, or copy it straight to the clipboard.").font(.system(size: 12)).foregroundStyle(Theme.faint)
                Spacer()
                Button("Copy image") {
                    if let image { NSPasteboard.general.clearContents(); NSPasteboard.general.writeObjects([image]) }
                    HUD.show("Image copied", symbol: "photo")
                }.buttonStyle(GhostButtonStyle())
            }
            .padding(.horizontal, 28).padding(.bottom, 24)
        }
        .onDrag { NSItemProvider(contentsOf: clip.url) ?? NSItemProvider() }
        .onAppear { image = NSImage(contentsOf: clip.url) }
    }
    var subtitle: String {
        let px = image.flatMap { $0.representations.first }.map { "\($0.pixelsWide)×\($0.pixelsHigh)" } ?? ""
        return [clip.date.formatted(date: .abbreviated, time: .shortened), px, formatBytes(clip.size)]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

func copyFile(_ url: URL) {
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.writeObjects([url as NSURL])
}

@MainActor
func renamePrompt(_ clip: Clip, done: @escaping (URL) -> Void) {
    let alert = NSAlert()
    alert.messageText = "Rename"
    alert.addButton(withTitle: "Rename")
    alert.addButton(withTitle: "Cancel")
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
    field.stringValue = clip.name
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    presentAlert(alert) { resp in
        if resp == .alertFirstButtonReturn, let u = Library.shared.rename(clip, to: field.stringValue) { done(u) }
    }
}

// MARK: source picker

@MainActor
final class SourceCatalog: ObservableObject {
    struct App: Identifiable { let id: String; let name: String; let icon: NSImage?; let windows: [(title: String, size: CGSize)] }
    @Published var apps: [App] = []
    @Published var displays: [(id: UInt32, name: String)] = []

    func load() {
        displays = NSScreen.screens.compactMap { sc in
            guard let n = sc.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return (n.uint32Value, "\(sc.localizedName) · \(sc.maximumFramesPerSecond) Hz")
        }
        Task {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) else { return }
            let mine = Bundle.main.bundleIdentifier
            var byApp: [String: [(String, CGSize)]] = [:]
            for w in content.windows where w.windowLayer < 1000 && w.frame.width > 200 && w.frame.height > 150 {
                guard let id = w.owningApplication?.bundleIdentifier, id != mine else { continue }
                byApp[id, default: []].append((w.title ?? "", w.frame.size))
            }
            let running = NSWorkspace.shared.runningApplications
            let regular = Set(running.filter { $0.activationPolicy == .regular }.compactMap(\.bundleIdentifier))
            apps = content.applications.compactMap { a in
                guard regular.contains(a.bundleIdentifier), let wins = byApp[a.bundleIdentifier], !wins.isEmpty else { return nil }
                let icon = running.first { $0.bundleIdentifier == a.bundleIdentifier }?.icon
                return App(id: a.bundleIdentifier, name: a.applicationName, icon: icon,
                           windows: wins.filter { !$0.0.isEmpty }.map { (title: $0.0, size: $0.1) })
            }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }
}

struct SourcePicker: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var settings: AppSettings
    @StateObject private var catalog = SourceCatalog()
    let close: () -> Void
    @Local private var expanded: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Theme.label("Display").padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 6)
            ForEach(catalog.displays, id: \.id) { d in
                row(icon: Image(systemName: "display"), title: d.name, sub: "Everything on screen · all sound",
                    selected: settings.sourceKind == .display && (settings.displayID == d.id || (settings.displayID == 0 && d.id == CGMainDisplayID()))) {
                    settings.sourceKind = .display; settings.displayID = d.id; apply()
                }
            }
            Theme.label("App or window · only its sound").padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 6)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(catalog.apps) { a in
                        row(icon: a.icon.map { Image(nsImage: $0) } ?? Image(systemName: "app"), title: a.name,
                            sub: "All of its windows",
                            selected: settings.sourceKind == .app && settings.sourceApp == a.id,
                            trailing: a.windows.isEmpty ? nil : (expanded == a.id ? "chevron.up" : "chevron.down"),
                            onTrailing: { expanded = expanded == a.id ? nil : a.id }) {
                            settings.sourceKind = .app; settings.sourceApp = a.id; settings.sourceAppName = a.name
                            settings.sourceWindow = ""; apply()
                        }
                        if expanded == a.id {
                            ForEach(Array(a.windows.enumerated()), id: \.offset) { _, w in
                                row(icon: Image(systemName: "macwindow"), title: w.title,
                                    sub: "\(Int(w.size.width))×\(Int(w.size.height)) pt", indent: 24,
                                    selected: settings.sourceKind == .window && settings.sourceApp == a.id && settings.sourceWindow == w.title) {
                                    settings.sourceKind = .window; settings.sourceApp = a.id; settings.sourceAppName = a.name
                                    settings.sourceWindow = w.title; apply()
                                }
                            }
                        }
                    }
                }
            }
            .frame(height: min(340, CGFloat(catalog.apps.count + (catalog.apps.first { $0.id == expanded }?.windows.count ?? 0)) * 42))
            Text("Pick a game once — Backtrack starts capturing whenever it launches.")
                .font(.system(size: 11)).foregroundStyle(Theme.faint).padding(14)
        }
        .frame(width: 330)
        .preferredColorScheme(.dark)
        .onAppear { catalog.load() }
    }

    private func apply() { close(); model.applySettings() }

    func row(icon: Image, title: String, sub: String, indent: CGFloat = 0, selected: Bool,
             trailing: String? = nil, onTrailing: (() -> Void)? = nil, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            icon.resizable().aspectRatio(contentMode: .fit).frame(width: 18, height: 18).foregroundStyle(Theme.sub)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.text).lineLimit(1)
                Text(sub).font(.system(size: 11)).foregroundStyle(Theme.faint).lineLimit(1)
            }
            Spacer()
            if selected { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.trim) }
            if let trailing, let onTrailing {
                Button(action: onTrailing) {
                    Image(systemName: trailing).font(.system(size: 9.5, weight: .bold)).foregroundStyle(Theme.faint)
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }.buttonStyle(.plain).help("Pick a single window")
            }
        }
        .padding(.leading, 14 + indent).padding(.trailing, 10).frame(height: 42)
        .background(RoundedRectangle(cornerRadius: 7).fill(selected ? Color.white.opacity(0.07) : .clear).padding(.horizontal, 6))
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
    }
}

struct PermissionPane: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: "rectangle.dashed.badge.record").font(.system(size: 30, weight: .light)).foregroundStyle(Theme.sub)
            Text("Allow screen recording").font(.system(size: 22, weight: .semibold)).foregroundStyle(Theme.text)
            Text("Turn on Backtrack in System Settings → Privacy & Security → Screen & System Audio Recording, then relaunch. You only do this once.")
                .font(.system(size: 13)).foregroundStyle(Theme.sub).frame(maxWidth: 440, alignment: .leading)
            HStack(spacing: 10) {
                Button("Open System Settings") { model.requestPermission() }.buttonStyle(PrimaryButtonStyle())
                Button("Relaunch") { model.relaunch() }.buttonStyle(GhostButtonStyle())
            }.padding(.top, 6)
        }
        .padding(48)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}
