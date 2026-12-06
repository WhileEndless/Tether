import Foundation

/// Loads an ssh config file together with the files it pulls in via `Include`,
/// and writes changes back safely (with backups).
public struct SSHConfigLibrary: Sendable {
    public private(set) var documents: [SSHConfigDocument]
    private var entriesByPattern: [String: SSHHostEntry] = [:]
    public private(set) var hosts: [SSHHostEntry] = []
    public let mainURL: URL
    /// Files that exist but could not be read at the last load (no file descriptor left, no
    /// permission, not UTF-8). Their hosts are kept from the load before, if there was one, and they
    /// are never written: what Tether holds for them is not what is on disk.
    public private(set) var unreadable: Set<String> = []

    /// An edit of a file that could not be read: refused, so the file is never replaced by an empty
    /// or outdated copy.
    public struct UnreadableFile: LocalizedError, Equatable {
        public let path: String
        public var errorDescription: String? {
            "\((path as NSString).abbreviatingWithTildeInPath) could not be read, so Tether did not change it. Check the file and try again."
        }
    }

    public init(mainURL: URL) {
        self.mainURL = mainURL
        documents = []
        reload()
    }

    public mutating func reload() {
        reload(read: { try String(contentsOf: $0, encoding: .utf8) })
    }

    /// - Parameter read: reads one file (replaced in tests).
    mutating func reload(read: (URL) throws -> String) {
        var docs: [SSHConfigDocument] = []
        var visited = Set<String>()
        var failed = Set<String>()
        // A file that could not be read this time keeps what was read of it before, Includes and all
        // (hosts do not vanish because of a passing error).
        let previous = Dictionary(documents.compactMap { d in d.sourceURL.map { ($0.standardizedFileURL.path, d) } },
                                  uniquingKeysWith: { a, _ in a })
        Self.load(url: mainURL, depth: 0, into: &docs, visited: &visited, failed: &failed, previous: previous, read: read)
        documents = docs
        indexHosts()
        unreadable = failed
    }

    private static func load(url: URL, depth: Int, into docs: inout [SSHConfigDocument], visited: inout Set<String>,
                             failed: inout Set<String>, previous: [String: SSHConfigDocument], read: (URL) throws -> String) {
        let path = url.standardizedFileURL.path
        guard depth < 8, !visited.contains(path) else { return }
        visited.insert(path)
        let doc: SSHConfigDocument
        if !FileManager.default.fileExists(atPath: path) {
            doc = SSHConfigDocument(text: "", sourceURL: url)       // not there (yet): nothing in it
        } else if let text = try? read(url) {
            doc = SSHConfigDocument(text: text, sourceURL: url)
        } else {
            failed.insert(path)
            doc = previous[path] ?? SSHConfigDocument(text: "", sourceURL: url)
        }
        docs.append(doc)
        for (i, line) in doc.lines.enumerated() {
            _ = i
            guard let (key, value) = SSHConfigDocument.parseLine(line),
                  key.caseInsensitiveCompare("Include") == .orderedSame else { continue }
            for pattern in SSHConfigDocument.tokenize(value) {
                for included in expandInclude(pattern) {
                    load(url: included, depth: depth + 1, into: &docs, visited: &visited, failed: &failed, previous: previous, read: read)
                }
            }
        }
    }

    /// Resolves an Include argument: `~` expansion, paths relative to ~/.ssh, and globs.
    static func expandInclude(_ pattern: String) -> [URL] {
        var p = (pattern as NSString).expandingTildeInPath
        if !p.hasPrefix("/") {
            p = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh").appendingPathComponent(p).path
        }
        var g = glob_t()
        defer { globfree(&g) }
        guard glob(p, 0, nil, &g) == 0 else { return [] }
        var urls: [URL] = []
        for i in 0..<Int(g.gl_pathc) {
            if let c = g.gl_pathv[i], let s = String(validatingCString: c) {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: s, isDirectory: &isDir), !isDir.boolValue {
                    urls.append(URL(fileURLWithPath: s))
                }
            }
        }
        return urls.sorted { $0.path < $1.path }
    }

    /// All concrete (non-wildcard) hosts across all files, first definition wins.
    private mutating func indexHosts() {
        entriesByPattern.removeAll(keepingCapacity: true)
        var seen = Set<String>()
        var out: [SSHHostEntry] = []
        for doc in documents {
            for h in doc.hosts where !h.isWildcardOnly {
                guard let a = h.alias, !seen.contains(a) else { continue }
                seen.insert(a)
                out.append(h)
                for pattern in h.patterns where entriesByPattern[pattern] == nil { entriesByPattern[pattern] = h }
            }
        }
        hosts = out
    }

    public var aliases: [String] { hosts.compactMap(\.alias) }

    public func entry(for alias: String) -> SSHHostEntry? {
        entriesByPattern[alias]
    }

    /// Index of the document that defines `alias`, or the main document for new hosts.
    public func documentIndex(for alias: String?) -> Int {
        if let alias, let i = documents.firstIndex(where: { $0.host(named: alias) != nil }) { return i }
        return 0
    }

    /// Applies an edit to the document that owns `alias` and writes it to disk.
    public mutating func edit(alias: String?, backupDirectory: URL?, _ change: (inout SSHConfigDocument) throws -> Void) throws {
        if documents.isEmpty { documents = [SSHConfigDocument(text: "", sourceURL: mainURL)] }
        let index = documentIndex(for: alias)
        var doc = documents[index]
        if let path = doc.sourceURL?.standardizedFileURL.path, unreadable.contains(path) { throw UnreadableFile(path: path) }
        try change(&doc)
        try Self.write(doc, backupDirectory: backupDirectory)
        documents[index] = doc
        indexHosts()
    }

    /// Writes a document atomically with 0600 permissions, keeping a timestamped backup
    /// of the previous contents (at most 10 per file).
    public static func write(_ doc: SSHConfigDocument, backupDirectory: URL?) throws {
        guard let url = doc.sourceURL else { return }
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        if let backupDirectory, fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let name = url.lastPathComponent + "." + stamp + ".bak"
            try? fm.copyItem(at: url, to: backupDirectory.appendingPathComponent(name))
            pruneBackups(in: backupDirectory, prefix: url.lastPathComponent + ".", keep: 10)
        }
        try Data(doc.text.utf8).write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func pruneBackups(in dir: URL, prefix: String, keep: Int) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        let backups = items.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".bak") }.sorted()
        for name in backups.dropLast(keep) {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }
}
