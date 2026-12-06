import Foundation
import CryptoKit
import os
import TetherCore

public struct RecordingInfo: Identifiable, Hashable, Sendable {
    public var url: URL
    public var isCompressed: Bool { RecordingCompression.isCompressed(url) }
    public var targetKey: String
    public var size: Int64
    public var modified: Date
    public var isActive: Bool
    /// Earlier output of a long session, moved aside and compressed while it ran (`RecordingParts`).
    public var parts: [URL] = []
    /// The recording's files: its parts, then the file itself.
    public var files: [URL] { parts + [url] }
    public var id: URL { url }
}

/// Lists recordings and keeps their total size under the configured quota.
public enum RecordingStore {
    public static let fileExtension = "ttylog"

    nonisolated(unsafe) private static var active = Set<String>()
    nonisolated(unsafe) private static var quotaBytes: Int64 = 1024 * 1024 * 1024
    nonisolated(unsafe) private static var retentionDays = 0
    nonisolated(unsafe) private static var compressAfterDays = 7
    nonisolated(unsafe) private static var _partBytes = 16 * 1024 * 1024
    nonisolated(unsafe) private static var shortenLargest = true
    /// Free space kept on the recordings' volume (0: not watched).
    nonisolated(unsafe) private static var minFreeBytes: Int64 = 5 * 1024 * 1024 * 1024
    /// The free space of the volume holding `directory`.
    static func freeSpace(_ url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }
    private static let lock = NSLock()
    private static let queue = DispatchQueue(label: "tether.recording-quota", qos: .utility)

    public static func sanitize(_ key: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.@"))
        let s = key.unicodeScalars.map { allowed.contains($0) ? String($0) : "_" }.joined()
        return s.isEmpty ? "unknown" : s
    }

    static func markActive(_ url: URL) { lock.lock(); active.insert(url.path); lock.unlock() }
    static func markInactive(_ url: URL) { lock.lock(); active.remove(url.path); lock.unlock() }
    /// Whether a session is still writing this recording.
    public static func isActive(_ url: URL) -> Bool { lock.lock(); defer { lock.unlock() }; return active.contains(url.path) }

    /// - Parameters:
    ///   - partMB: a recording still being written moves its output aside as a compressed part
    ///     every this many MB (0 = never: it is compressed only after the session, as configured).
    ///   - shortenLargestFirst: when space runs out, a recording that holds more than half of it
    ///     loses its oldest parts before any other recording is removed.
    ///   - minFreeGB: free space kept on the disk (0: not watched): below it, the oldest closed
    ///     recordings go even while they cannot be compressed (Tether locked, encryption on).
    public static func configure(quotaMB: Int, retentionDays days: Int, compressAfterDays compressDays: Int = 7,
                                 partMB: Int = 16, shortenLargestFirst: Bool = true, minFreeGB: Int = 5) {
        lock.lock()
        let values = (Int64(max(quotaMB, 16)) * 1024 * 1024, max(days, 0), max(compressDays, 0), max(partMB, 0) * 1024 * 1024)
        let minFree = Int64(max(minFreeGB, 0)) * 1024 * 1024 * 1024
        // Settings change for many reasons (every keystroke in a field): a pass only when these did.
        let first = !configured
        let changed = first || values != (quotaBytes, retentionDays, compressAfterDays, _partBytes)
            || shortenLargestFirst != shortenLargest || minFree != minFreeBytes
        (quotaBytes, retentionDays, compressAfterDays, _partBytes) = values
        shortenLargest = shortenLargestFirst
        minFreeBytes = minFree
        configured = true
        lock.unlock()
        // At launch the pass waits a minute: tabs coming back continue their recordings on the same
        // queue, and must not wait behind compressing or encrypting old ones to connect.
        if changed { requestQuotaEnforcement(after: first ? 60 : 0) }
    }
    nonisolated(unsafe) private static var configured = false
    /// Folders a pass is already queued for: requests made meanwhile are covered by it.
    nonisolated(unsafe) private static var queuedPasses = Set<String>()

    /// The file currently holding a recording: compression renames `x.ttylog` to `x.ttylog.lzfse`.
    // MARK: Which secret rules a recording was masked with

    /// For recordings no archived session refers to: the rules they were last looked through with
    /// (a fingerprint, in an extended attribute of the file), so each is read only once per set of rules.
    private static let redactionAttribute = "io.github.whileendless.tether.masked"

    public static func redactionMark(of url: URL) -> String? {
        let size = getxattr(url.path, redactionAttribute, nil, 0, 0, XATTR_NOFOLLOW)
        guard size > 0, size < 256 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard getxattr(url.path, redactionAttribute, &bytes, size, 0, XATTR_NOFOLLOW) == size else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    public static func setRedactionMark(_ mark: String, on url: URL) {
        let bytes = Array(mark.utf8)
        _ = setxattr(url.path, redactionAttribute, bytes, bytes.count, 0, XATTR_NOFOLLOW)
    }

    public static func resolve(_ path: String) -> URL? {
        let fm = FileManager.default
        if fm.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
        let compressed = path + "." + RecordingCompression.compressedExtension
        return fm.fileExists(atPath: compressed) ? URL(fileURLWithPath: compressed) : nil
    }

    /// Recordings older than this many days are compressed (0: never).
    static var compressionDays: Int { lock.withLock { compressAfterDays } }

    /// Compresses inactive recordings older than the configured number of days.
    @discardableResult
    public static func compressOld(in directory: URL = AppPaths.recordingsDirectory, now: Date = Date(),
                                   olderThanDays: Int? = nil) -> Int {
        lock.lock(); let days = olderThanDays ?? compressAfterDays; lock.unlock()
        // Parts are never written to again: they are compressed right away, whatever their age.
        var count = RecordingParts.compressAll(in: directory)
        guard days > 0 else { return count }
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        for item in all(in: directory) where !item.isActive && !item.isCompressed && item.modified < cutoff {
            if (try? RecordingCompression.compress(item.url)) != nil { count += 1 }
        }
        return count
    }

    /// Bytes of output after which a recording being written starts a new part (0 = never).
    static var partBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return _partBytes
    }

    /// Asks for a maintenance pass (compression, encryption, the storage limit). Requests that come
    /// while one is waiting to start are covered by it: busy recorders ask every few megabytes.
    /// With `minimumGap`, the pass starts no sooner than that long after the previous one (a
    /// recorder writing hundreds of megabytes a minute would otherwise list the folder every few seconds).
    public static func requestQuotaEnforcement(in directory: URL = AppPaths.recordingsDirectory,
                                               minimumGap: TimeInterval = 0, after: TimeInterval = 0) {
        let delay: TimeInterval? = lock.withLock {
            guard queuedPasses.insert(directory.path).inserted else { return nil }
            let since = lastPass[directory.path].map { Date().timeIntervalSince($0) } ?? .infinity
            return max(after, minimumGap - since)
        }
        guard let delay else { return }
        let run = {
            lock.withLock {
                _ = queuedPasses.remove(directory.path)
                lastPass[directory.path] = Date()
            }
            enforceQuota(in: directory)
        }
        if delay <= 0 {
            queue.async(execute: run)
        } else {
            queue.asyncAfter(deadline: .now() + delay, execute: run)
        }
    }
    nonisolated(unsafe) private static var lastPass: [String: Date] = [:]

    /// Runs `work` on the maintenance queue, after (and never at the same time as) quota checks,
    /// compression and other passes, so two of them never rewrite the same recording at once.
    public static func perform<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    /// Waits until queued maintenance (quota, compression of parts) has run.
    static func waitForMaintenance() { queue.sync {} }

    public static func all(in directory: URL = AppPaths.recordingsDirectory) -> [RecordingInfo] {
        let fm = FileManager.default
        guard let e = fm.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return [] }
        lock.lock(); let activeNow = active; lock.unlock()
        var list: [RecordingInfo] = []
        var parts: [String: [(url: URL, size: Int64)]] = [:]
        for case let url as URL in e {
            if RecordingParts.isPart(url) {
                guard url.pathExtension != "tmp", let owner = RecordingParts.owner(of: url) else { continue }
                parts[owner, default: []].append((url, Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)))
                continue
            }
            guard url.pathExtension == fileExtension
                || (url.pathExtension == RecordingCompression.compressedExtension && url.deletingPathExtension().pathExtension == fileExtension) else { continue }
            let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            list.append(RecordingInfo(url: url, targetKey: url.deletingLastPathComponent().lastPathComponent,
                                      size: Int64(v?.fileSize ?? 0), modified: v?.contentModificationDate ?? .distantPast,
                                      isActive: activeNow.contains(url.path)))
        }
        // A recording's parts count as the recording (listed, sized and removed with it). Parts
        // whose recording is gone (it was removed while a part was being compressed) are listed
        // under their own name, so the quota still sees and removes them.
        for i in list.indices {
            let owner = RecordingCompression.isCompressed(list[i].url) ? list[i].url.deletingPathExtension().path : list[i].url.path
            guard let mine = parts.removeValue(forKey: owner) else { continue }
            let sorted = mine.sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }
            list[i].parts = sorted.map(\.url)
            list[i].size += sorted.reduce(0) { $0 + $1.size }
        }
        for orphan in parts.values.flatMap({ $0 }) {
            let v = try? orphan.url.resourceValues(forKeys: [.contentModificationDateKey])
            list.append(RecordingInfo(url: orphan.url, targetKey: orphan.url.deletingLastPathComponent().lastPathComponent,
                                      size: orphan.size, modified: v?.contentModificationDate ?? .distantPast, isActive: false))
        }
        return list.sorted { $0.modified > $1.modified }
    }

    public static func totalSize(in directory: URL = AppPaths.recordingsDirectory) -> Int64 {
        all(in: directory).reduce(0) { $0 + $1.size }
    }

    /// Deletes the oldest inactive recordings until the total fits the quota,
    /// and anything older than the retention period.
    /// `keepFree` and `free` stand in for the configured free space and the disk's (tests).
    @discardableResult
    public static func enforceQuota(in directory: URL = AppPaths.recordingsDirectory,
                                    quota: Int64? = nil, now: Date = Date(),
                                    keepFree: Int64? = nil, free: ((URL) -> Int64?)? = nil) -> [URL] {
        lock.lock()
        var limit = quota ?? quotaBytes
        let days = retentionDays
        let minFree = keepFree ?? (quota == nil ? minFreeBytes : 0)
        let freeOf = free ?? freeSpace
        lock.unlock()
        // Leftovers of an interrupted compression or encryption (possibly plain text) go first.
        removeStaleTemporaryFiles(in: directory, now: now)
        // The disk is close to full: this much has to go (compressing first, then the oldest).
        func shortOfSpace() -> Int64 {
            guard minFree > 0, let free = freeOf(directory), free >= 0 else { return 0 }
            return max(minFree - free, 0)
        }
        // Single directory scan reused across compression check, encryption/decryption, and pruning;
        // re-scan only when compression or encryption actually rewrote files.
        var items = all(in: directory)
        var changedFiles = false
        // Compressing waits until the Mac is idle (`IdleCompression`) — unless the limit is reached
        // or the disk runs short: then it comes first, as it frees most of the space without losing anything.
        // Skip while locked with encryption on (compressing encrypted files requires the key).
        let canCompress = !(RecordingCrypto.encryptNew && RecordingCrypto.key == nil)
        if quota == nil, canCompress, items.reduce(0, { $0 + $1.size }) > limit || shortOfSpace() > 0 {
            if compressOld(in: directory, now: now) > 0 { changedFiles = true }
        }
        // Recordings follow the encryption switch once they are closed: those still open when it was
        // turned on are encrypted, those still open when it was turned off are decrypted (only while
        // Tether is unlocked, when the key is there).
        if quota == nil, let key = RecordingCrypto.key {
            let candidates = (changedFiles ? all(in: directory) : items).flatMap { $0.isActive ? $0.parts : $0.files }
            let converted = RecordingCrypto.encryptNew
                ? encryptFiles(candidates, with: key)
                : decryptFiles(candidates)
            if converted > 0 { changedFiles = true }
        }
        let fm = FileManager.default
        if changedFiles { items = all(in: directory) }
        items.sort { $0.modified < $1.modified } // oldest first
        var removed: [URL] = []
        if days > 0 {
            let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
            for item in items where !item.isActive && item.modified < cutoff {
                if remove(item) { removed.append(item.url) }
            }
            items.removeAll { removed.contains($0.url) }
        }
        var total = items.reduce(0) { $0 + $1.size }
        let short = shortOfSpace()
        // Encrypted recordings while Tether is locked cannot be compressed (that needs the key): the
        // limit may be passed for now instead of deleting what compressing would have kept. Once
        // unlocked, the next pass compresses first. Not without end while the disk is watched: up
        // to twice the limit, and never into the free space kept.
        if quota == nil, RecordingCrypto.encryptNew, RecordingCrypto.key == nil, total > limit,
           short == 0, total <= limit * 2 {
            requestQuotaEnforcement(in: directory, after: minFree == 0 ? 600 : 60)
            return removed
        }
        // Short of free space: the limit is lowered by what is missing, so the oldest go until the
        // disk has that much free again (recordings still being written are never removed; the
        // largest loses its oldest parts, see below). When something else filled the disk, the
        // recordings are not thrown away for it: nothing goes when removing every one of them would
        // not free enough, and never below a quarter of the limit.
        if short > 0 {
            let log = Logger(subsystem: "io.github.whileendless.tether", category: "recordings")
            if total <= short {
                log.notice("The disk is short of the free space kept for it, by more than all recordings take; none removed")
            } else {
                limit = min(limit, max(total - short, limit / 4))
                log.notice("The disk is short of the free space kept for it; removing the oldest recordings")
            }
        }
        lock.lock(); let shorten = shortenLargest; lock.unlock()
        if shorten, total > limit {
            // One very long session must not push every other recording out: while the largest
            // holds more than half of the space, its oldest output goes first (part by part, the
            // file being written is never touched).
            for i in items.indices.sorted(by: { items[$0].size > items[$1].size }).prefix(1) {
                var item = items[i]
                while total > limit, item.size > limit / 2, let oldest = item.parts.first {
                    let size = Int64((try? oldest.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                    // Under the lock readers take the list of parts with: a read in progress sees
                    // the list change and reads again (positions after a removed part all shift).
                    guard RecordingParts.rotation.withLock({
                        let ok = (try? fm.removeItem(at: oldest)) != nil
                        if ok { RecordingParts.rotationGeneration &+= 1 }
                        return ok
                    }) else { break }
                    item.parts.removeFirst()
                    item.size -= size
                    total -= size
                    removed.append(oldest)
                }
                items[i] = item
            }
        }
        for item in items where total > limit && !item.isActive {
            if remove(item) {
                total -= item.size
                removed.append(item.url)
            }
        }
        // Remove now-empty host folders only when something was actually removed.
        if !removed.isEmpty, let folders = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for f in folders where (try? fm.contentsOfDirectory(atPath: f.path))?.isEmpty == true {
                try? fm.removeItem(at: f)
            }
        }
        return removed
    }

    public static func deleteAll(in directory: URL = AppPaths.recordingsDirectory) {
        for item in all(in: directory) where !item.isActive { remove(item) }
    }

    /// Removes only inactive recordings whose canonical (uncompressed) path was selected by the
    /// archive.  Call this from `perform` so it cannot race compression or encryption.
    @discardableResult
    public static func delete(paths: Set<String>, in directory: URL = AppPaths.recordingsDirectory) -> Int {
        guard !paths.isEmpty else { return 0 }
        let selected = Set(paths.map(canonicalPath))
        var removed = 0
        for item in all(in: directory) where !item.isActive {
            if selected.contains(canonicalPath(of: item)), remove(item) { removed += 1 }
        }
        return removed
    }

    /// Removes inactive recordings no archive entry refers to.  This intentionally leaves active
    /// sessions and every transcript still visible in Archive alone.
    @discardableResult
    public static func deleteUnlisted(referencedPaths: Set<String>, in directory: URL = AppPaths.recordingsDirectory) -> Int {
        let referenced = Set(referencedPaths.map(canonicalPath))
        var removed = 0
        for item in all(in: directory) where !item.isActive {
            if !referenced.contains(canonicalPath(of: item)), remove(item) { removed += 1 }
        }
        return removed
    }

    /// Stored archive paths and `FileManager` enumeration can spell the same temporary volume as
    /// `/var` and `/private/var`. Compare resolved, uncompressed paths so cleanup cannot miss one.
    private static func canonicalPath(of item: RecordingInfo) -> String {
        canonicalPath(item.isCompressed ? item.url.deletingPathExtension().path : item.url.path)
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Removes a recording with its parts. True if the recording itself is gone.
    @discardableResult
    static func remove(_ item: RecordingInfo) -> Bool {
        let fm = FileManager.default
        guard (try? fm.removeItem(at: item.url)) != nil else { return false }
        for part in item.parts { try? fm.removeItem(at: part) }
        return true
    }

    /// Removes the recording at `path` (an archived session's) with its parts, on the maintenance
    /// queue (so a compression running at that moment cannot bring it back).
    public static func delete(path: String) {
        queue.async {
            guard let url = resolve(path) else { return }
            for part in RecordingParts.parts(of: url) { try? FileManager.default.removeItem(at: part.url) }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Reads up to `maxBytes` of a recording centred on `fraction` (0…1) of the file.
    /// Returns the data and where the requested position lies within it (0…1).
    public static func slice(of url: URL, around fraction: Double, maxBytes: Int = 16 * 1024 * 1024) -> (Data, Double) {
        RecordingReader.slice(of: url, around: fraction, maxBytes: maxBytes)
    }

    /// Reads the tail of a recording (bounded so huge logs stay responsive).
    public static func tail(of url: URL, maxBytes: Int = 16 * 1024 * 1024) -> Data {
        RecordingReader.slice(of: url, around: 1, maxBytes: maxBytes).0
    }

    // MARK: Encryption

    /// Encrypts every inactive plain recording with `key` (when encryption is switched on, and in
    /// the regular maintenance pass for recordings that were still open then). Returns how many.
    @discardableResult
    public static func encryptAll(with key: SymmetricKey, in directory: URL = AppPaths.recordingsDirectory) -> Int {
        encryptFiles(files(in: directory), with: key)
    }

    private static func encryptFiles(_ urls: [URL], with key: SymmetricKey) -> Int {
        // Everything not really encrypted with this key, including output that merely starts like an
        // encrypted file (a server can print that). Recordings of a key that was reset are removed
        // (`RecordingCrypto.revoke`, `deleteEncrypted`), so none is left to be wrapped again.
        let id = RecordingCrypto.keyID(key)
        return urls.filter { !isEncrypted($0, with: key, keyID: id) }
            .reduce(0) { $0 + (RecordingCrypto.encryptFile($1, key: key) ? 1 : 0) }
    }

    /// Files found encrypted with a key in an earlier pass, while unchanged (same size and date):
    /// each pass would otherwise open every recording and check its header again.
    nonisolated(unsafe) private static var encryptedFiles: [String: (size: Int, modified: Date, keyID: Data)] = [:]
    /// Files found plain (not encrypted) in an earlier pass, while unchanged (same size and date).
    nonisolated(unsafe) private static var plainFiles: [String: (size: Int, modified: Date)] = [:]

    private static func isEncrypted(_ url: URL, with key: SymmetricKey, keyID: Data) -> Bool {
        guard let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = v.fileSize, let modified = v.contentModificationDate else { return RecordingCrypto.isEncrypted(url, with: key) }
        if let seen = lock.withLock({ encryptedFiles[url.path] }), seen.size == size, seen.modified == modified, seen.keyID == keyID {
            return true
        }
        guard RecordingCrypto.isEncrypted(url, with: key) else { return false }
        lock.withLock {
            if encryptedFiles.count > 20_000 { encryptedFiles.removeAll() }
            encryptedFiles[url.path] = (size, modified, keyID)
            plainFiles.removeValue(forKey: url.path)
        }
        return true
    }

    private static func looksEncryptedCached(_ url: URL) -> Bool {
        guard let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = v.fileSize, let modified = v.contentModificationDate else { return RecordingCrypto.isEncrypted(url) }
        if let seen = lock.withLock({ plainFiles[url.path] }), seen.size == size, seen.modified == modified {
            return false
        }
        if RecordingCrypto.isEncrypted(url) { return true }
        lock.withLock {
            if plainFiles.count > 20_000 { plainFiles.removeAll() }
            plainFiles[url.path] = (size, modified)
            encryptedFiles.removeValue(forKey: url.path)
        }
        return false
    }

    /// Decrypts every inactive recording the loaded key opens (when encryption is switched off).
    @discardableResult
    public static func decryptAll(in directory: URL = AppPaths.recordingsDirectory) -> Int {
        decryptFiles(files(in: directory))
    }

    private static func decryptFiles(_ urls: [URL]) -> Int {
        urls.filter { looksEncryptedCached($0) }
            .reduce(0) { $0 + (RecordingCrypto.decryptFile($1) ? 1 : 0) }
    }

    /// Every file of every recording that is not being written: inactive recordings with their
    /// parts, and the parts of active ones (never written to again).
    private static func files(in directory: URL) -> [URL] {
        all(in: directory).flatMap { $0.isActive ? $0.parts : $0.files }
    }

    /// Removes `*.tmp` files older than an hour (from an interrupted compression or encryption).
    static func removeStaleTemporaryFiles(in directory: URL, now: Date = Date()) {
        let fm = FileManager.default
        guard let e = fm.enumerator(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for case let url as URL in e where url.pathExtension == "tmp" {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(modified) > 3600 { try? fm.removeItem(at: url) }
        }
    }

    /// Whether any recording is encrypted with the key that has this id.
    /// Stops at the first one (asked at launch and unlock: the whole list is not needed).
    public static func anyEncrypted(keyID: Data, in directory: URL = AppPaths.recordingsDirectory) -> Bool {
        guard let e = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else { return false }
        for case let url as URL in e where url.pathExtension != "tmp" {
            guard url.lastPathComponent.contains("." + fileExtension) else { continue }
            if RecordingCrypto.keyID(of: url) == keyID { return true }
        }
        return false
    }

    /// Deletes every encrypted recording (its key is gone for good).
    public static func deleteEncrypted(in directory: URL = AppPaths.recordingsDirectory) {
        // Only files built like encrypted ones throughout: plain output that merely starts with
        // the same letters is the user's text and stays.
        for url in files(in: directory) where RecordingCrypto.isEncrypted(url) && RecordingCrypto.isWellFormed(url) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// How many recordings are encrypted, out of how many.
    public static func encryptionStatus(in directory: URL = AppPaths.recordingsDirectory) -> (encrypted: Int, total: Int) {
        let items = all(in: directory)
        let key = RecordingCrypto.key
        let keyID = key.map(RecordingCrypto.keyID)
        let encrypted = items.filter { item in
            item.files.allSatisfy { url in
                if let key, let keyID { return isEncrypted(url, with: key, keyID: keyID) }
                return RecordingCrypto.isEncrypted(url)
            }
        }
        return (encrypted.count, items.count)
    }
}
