import AppKit
import UniformTypeIdentifiers

/// Finds files on a pasteboard: copied Finder files, and images that exist only as data
/// (a screenshot copied with ⌃⇧⌘4, an image copied from Preview or a browser). Image data is
/// saved to a temporary file first so it can be uploaded like any other file.
public enum PasteboardFiles {
    /// Where pasted images and dropped file promises are written. Files older than a week are removed.
    public static var stagingDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Tether Pasted Files", isDirectory: true)
    }

    /// Copied files, if the pasteboard holds any.
    public static func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        return urls.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "heic", "heif", "avif", "tif", "tiff"]

    /// True when the pasteboard carries image data without real text. Browsers and chat apps often
    /// put a bare image URL or image filename alongside the image on "Copy Image"; real text (a
    /// selection with text and images, or a link copied without image data) still pastes as text.
    public static func hasImageOnly(_ pasteboard: NSPasteboard) -> Bool {
        guard pasteboard.canReadObject(forClasses: [NSImage.self], options: nil) else { return false }
        guard let text = pasteboard.string(forType: .string) else { return true }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        // Multi-line or multi-word text is always real text, never an image-copy placeholder.
        guard !trimmed.contains(where: \.isWhitespace) else { return false }
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            // Browser "Copy Image" adds the image URL as text alongside the PNG/TIFF payload.
            if Self.imageExtensions.contains(url.pathExtension.lowercased()) { return true }
            if pasteboard.types?.contains(.URL) == true || pasteboard.types?.contains(.html) == true { return true }
        }
        let ext = (trimmed as NSString).pathExtension.lowercased()
        return Self.imageExtensions.contains(ext) && !trimmed.contains("/")
    }

    /// What pasting should upload: copied files first, otherwise an image saved as PNG.
    /// Returns nil when the pasteboard should be pasted as text.
    public static func filesToPaste(from pasteboard: NSPasteboard, now: Date = Date()) -> [URL]? {
        let urls = fileURLs(on: pasteboard)
        // Finder also puts the file name on the pasteboard as text; a file URL wins over it.
        if !urls.isEmpty, pasteboard.types?.contains(.fileURL) == true || pasteboard.string(forType: .string) == nil {
            return urls
        }
        if hasImageOnly(pasteboard), let url = saveImage(from: pasteboard, now: now) {
            return [url]
        }
        return nil
    }

    /// Writes the pasteboard's image as PNG (keeping PNG data as is) and returns the new file.
    static func saveImage(from pasteboard: NSPasteboard, now: Date) -> URL? {
        let data: Data?
        if let png = pasteboard.data(forType: .png) {
            data = png
        } else if let image = NSImage(pasteboard: pasteboard), let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff) {
            data = rep.representation(using: .png, properties: [:])
        } else {
            data = nil
        }
        guard let data, let dir = prepareStaging() else { return nil }
        let stamp = Self.timestampString(now)
        var n = 1
        var url = dir.appendingPathComponent("pasted-image-\(stamp).png")
        var fd: Int32 = -1
        while n < 10_000 {
            // Created with mode 0600 (never readable by others, not even for a moment), and never
            // over a file that appeared meanwhile; retry on EEXIST so concurrent saves never fail.
            fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            if fd >= 0 { break }
            guard errno == EEXIST else { return nil }
            n += 1
            url = dir.appendingPathComponent("pasted-image-\(stamp)-\(n).png")
        }
        guard fd >= 0 else { return nil }
        do {
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }

    /// Receives dragged file promises (e.g. the screenshot thumbnail, Photos, Mail attachments).
    public static func receivePromises(from pasteboard: NSPasteboard, completion: @escaping @MainActor ([URL]) -> Void) -> Bool {
        guard let receivers = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver],
              !receivers.isEmpty, let dir = prepareStaging() else { return false }
        let dest = dir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let group = DispatchGroup()
        let lock = NSLock()
        var received: [URL] = []
        for receiver in receivers {
            for _ in receiver.fileNames { group.enter() }
            receiver.receivePromisedFiles(atDestination: dest, options: [:], operationQueue: .main) { url, error in
                if error == nil {
                    lock.lock()
                    received.append(url)
                    lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let urls = received
            MainActor.assumeIsolated { completion(urls.sorted { $0.lastPathComponent < $1.lastPathComponent }) }
        }
        return true
    }

    /// Removes what was pasted or dropped more than a week ago (also at launch and once a day).
    public static func removeOldFiles(now: Date = Date()) {
        let fm = FileManager.default
        let cutoff = now.addingTimeInterval(-7 * 24 * 3600)
        for item in (try? fm.contentsOfDirectory(at: stagingDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let date = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let date, date < cutoff { try? fm.removeItem(at: item) }
        }
    }

    private static func timestampString(_ date: Date) -> String {
        var t = time_t(date.timeIntervalSince1970)
        var tm = Darwin.tm()
        localtime_r(&t, &tm)
        return String(format: "%04d%02d%02d-%02d%02d%02d",
                      Int(tm.tm_year) + 1900, Int(tm.tm_mon) + 1, Int(tm.tm_mday),
                      Int(tm.tm_hour), Int(tm.tm_min), Int(tm.tm_sec))
    }

    private static let cleanupLock = NSLock()
    nonisolated(unsafe) private static var lastCleanupAt: TimeInterval = 0

    /// Creates the staging directory and schedules throttled background cleanup of week-old leftovers
    /// (never scanning the directory synchronously on `@MainActor` during paste/drop).
    private static func prepareStaging() -> URL? {
        let dir = stagingDirectory
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let now = ProcessInfo.processInfo.systemUptime
        let shouldClean: Bool = cleanupLock.withLock {
            guard now - lastCleanupAt >= 3600 else { return false }
            lastCleanupAt = now
            return true
        }
        if shouldClean {
            DispatchQueue.global(qos: .utility).async { removeOldFiles() }
        }
        return dir
    }
}
