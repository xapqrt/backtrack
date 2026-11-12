import AppKit
import AVFoundation

/// Free, account-less share links via catbox.moe (permanent, ≤200 MB) or its sister
/// litterbox.catbox.moe (expires after 72 h, ≤1 GB). Discord embeds both as playable video.
enum ShareService {
    struct Host {
        let endpoint: URL
        let limit: Int64
        let extraFields: [String: String]
    }

    static func host(_ mode: ShareMode) -> Host {
        switch mode {
        case .permanent:
            return Host(endpoint: URL(string: "https://catbox.moe/user/api.php")!, limit: 200 * 1_000_000, extraFields: [:])
        case .temporary:
            return Host(endpoint: URL(string: "https://litterbox.catbox.moe/resources/internals/api.php")!,
                        limit: 1_000 * 1_000_000, extraFields: ["time": "72h"])
        }
    }

    enum Phase { case preparing(Float), uploading(Float) }

    /// Returns the public URL. `phase` is called on the main thread.
    static func share(_ clip: Clip, mode: ShareMode, phase: @escaping (Phase) -> Void) async throws -> String {
        let h = host(mode)
        var file = clip.url
        var temp: URL?
        defer { if let temp { try? FileManager.default.removeItem(at: temp) } }

        if !clip.isImage {
            // Make it play everywhere (H.264) and fit the host's size limit; otherwise upload as-is.
            let codec = await Exporter.codec(of: clip.url)
            if codec != .h264 || clip.size > h.limit {
                let asset = AVURLAsset(url: clip.url)
                let dur = (try? await asset.load(.duration).seconds) ?? 1
                let budgetBits = Double(h.limit) * 0.92 * 8
                let videoBits = Int(budgetBits / max(dur, 1)) - 200_000
                let natural = (try? await asset.loadTracks(withMediaType: .video).first?.load(.naturalSize)) ?? .zero
                // Plenty for 1080p60; cap so short clips don't balloon.
                let cap = natural.height > 1080 ? 24_000_000 : 16_000_000
                let bitrate = max(2_000_000, min(cap, videoBits))
                let res: ExportResolution = (clip.size > h.limit || natural.height > 1440) ? .p1080 : .source
                let out = FileManager.default.temporaryDirectory.appendingPathComponent("backtrack-share-\(UUID().uuidString).mp4")
                try await Exporter.export(clip.url, to: out, ranges: [CMTimeRange(start: .zero, duration: CMTime(seconds: dur, preferredTimescale: 600))],
                                          resolution: res, codec: .h264, bitrate: bitrate) { p in phase(.preparing(p)) }
                file = out; temp = out
            }
        }

        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? 0
        guard size <= h.limit else {
            throw BTError.writer("File is \(formatBytes(size)) — over the \(formatBytes(h.limit)) limit for this link type.")
        }

        let body = try multipartFile(for: file, fields: ["reqtype": "fileupload"].merging(h.extraFields) { a, _ in a })
        defer { try? FileManager.default.removeItem(at: body.url) }
        var req = URLRequest(url: h.endpoint)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(body.boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue("Backtrack/1.0 (macOS clip recorder)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 600

        let delegate = UploadProgress { p in DispatchQueue.main.async { phase(.uploading(p)) } }
        let (data, resp) = try await URLSession.shared.upload(for: req, fromFile: body.url, delegate: delegate)
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if status == 403 && mode == .temporary {
            throw BTError.writer("72-hour links are blocked on your network. Switch Share links to Permanent in Settings.")
        }
        guard status == 200, text.hasPrefix("https://") else {
            let reason = text.hasPrefix("<") ? "the server refused it (HTTP \(status))" : String(text.prefix(100))
            throw BTError.writer("Upload failed — \(reason)")
        }
        return text
    }

    /// Streams the multipart body to a temp file so large clips never sit in RAM.
    private static func multipartFile(for file: URL, fields: [String: String]) throws -> (url: URL, boundary: String) {
        let boundary = "Backtrack-\(UUID().uuidString)"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("backtrack-upload-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let out = try FileHandle(forWritingTo: url)
        defer { try? out.close() }
        func w(_ s: String) throws { try out.write(contentsOf: Data(s.utf8)) }
        for (k, v) in fields.sorted(by: { $0.key < $1.key }) {
            try w("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n")
        }
        let mime = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg"][file.pathExtension.lowercased()] ?? "video/mp4"
        try w("--\(boundary)\r\nContent-Disposition: form-data; name=\"fileToUpload\"; filename=\"\(file.lastPathComponent)\"\r\nContent-Type: \(mime)\r\n\r\n")
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 4 << 20), !chunk.isEmpty { try out.write(contentsOf: chunk) }
        try w("\r\n--\(boundary)--\r\n")
        return (url, boundary)
    }
}

private final class UploadProgress: NSObject, URLSessionTaskDelegate {
    let onProgress: (Float) -> Void
    init(_ f: @escaping (Float) -> Void) { onProgress = f }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        onProgress(Float(totalBytesSent) / Float(totalBytesExpectedToSend))
    }
}

// MARK: share history — every link ever made, kept even if the clip is renamed or deleted

struct SharedLink: Codable, Identifiable, Equatable {
    var id: String { link }
    let link: String
    let fileName: String
    let date: Date
    let size: Int64
    let isImage: Bool
}

final class ShareHistory: ObservableObject {
    static let shared = ShareHistory()
    @Published private(set) var items: [SharedLink] = []

    private let file: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Backtrack", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("shared-links.json")
    }()

    private init() {
        if let d = try? Data(contentsOf: file), let list = try? JSONDecoder().decode([SharedLink].self, from: d) { items = list }
    }

    func add(_ link: String, for clip: Clip, uploadedSize: Int64? = nil) {
        items.removeAll { $0.link == link }
        items.insert(SharedLink(link: link, fileName: clip.url.lastPathComponent, date: Date(),
                                size: uploadedSize ?? clip.size, isImage: clip.isImage), at: 0)
        save()
    }

    func remove(_ item: SharedLink) {
        items.removeAll { $0 == item }
        save()
    }

    /// Newest link made from a file with this name (fallback when the file's own tag is missing).
    func link(forFileName name: String) -> String? { items.first { $0.fileName == name }?.link }

    private func save() {
        guard let d = try? JSONEncoder().encode(items) else { return }
        try? d.write(to: file, options: .atomic)
    }
}
