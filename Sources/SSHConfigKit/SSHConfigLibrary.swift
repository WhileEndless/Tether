import Foundation

/// One configured source root read by `SSHConfigLibrary`, in effective order.
public struct SSHConfigRoot: Hashable, Sendable, Identifiable {
    public enum Kind: String, Sendable, Hashable {
        case tetherPrivate
        case external
        case shared
    }

    public let id: String
    public let kind: Kind
    public let name: String
    public let url: URL

    public init(id: String, kind: Kind, name: String, url: URL) {
        self.id = id
        self.kind = kind
        self.name = name
        self.url = url
    }

    public static func shared(url: URL) -> SSHConfigRoot {
        SSHConfigRoot(id: "shared", kind: .shared, name: "Shared config", url: url)
    }
}

/// Loads the configured ssh config roots together with the files they pull in via `Include`,
/// and writes changes back safely (with backups).
public struct SSHConfigLibrary: Sendable {
    public private(set) var documents: [SSHConfigDocument]
    private var entriesByPattern: [String: SSHHostEntry] = [:]
    public private(set) var hosts: [SSHHostEntry] = []
    /// The roots in the order ssh reads them.
    public let roots: [SSHConfigRoot]
    /// The shared/primary config (kept for compatibility with single-file callers).
    public let mainURL: URL
    private var ownersByPath: [String: SSHConfigRoot] = [:]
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

    /// A destination source that is not among the configured roots.
    public struct UnknownRoot: LocalizedError, Equatable {
        public let rootID: String
        public var errorDescription: String? {
            "The selected SSH config source is not available."
        }
    }

    public init(mainURL: URL) {
        self.init(roots: [.shared(url: mainURL)])
    }

    public init(roots: [SSHConfigRoot]) {
        self.roots = roots
        mainURL = roots.first(where: { $0.kind == .shared })?.url ?? roots.first?.url ?? URL(fileURLWithPath: "")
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
        var owners: [String: SSHConfigRoot] = [:]
        // A file that could not be read this time keeps what was read of it before, Includes and all
        // (hosts do not vanish because of a passing error).
        let previous = Dictionary(documents.compactMap { d in d.sourceURL.map { ($0.standardizedFileURL.path, d) } },
                                  uniquingKeysWith: { a, _ in a })
        for root in roots {
            Self.load(url: root.url, root: root, depth: 0, into: &docs, visited: &visited, failed: &failed,
                      previous: previous, owners: &owners, read: read)
        }
        documents = docs
        ownersByPath = owners
        indexHosts()
        unreadable = failed
    }

    private static func load(url: URL, root: SSHConfigRoot, depth: Int, into docs: inout [SSHConfigDocument],
                             visited: inout Set<String>, failed: inout Set<String>,
                             previous: [String: SSHConfigDocument], owners: inout [String: SSHConfigRoot],
                             read: (URL) throws -> String) {
        let path = url.standardizedFileURL.path
        guard depth < 8, !visited.contains(path) else { return }
        visited.insert(path)
        owners[path] = root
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
                    load(url: included, root: root, depth: depth + 1, into: &docs, visited: &visited,
                         failed: &failed, previous: previous, owners: &owners, read: read)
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

    /// Index of the document that defines `alias`, or the first document for new hosts.
    public func documentIndex(for alias: String?) -> Int {
        if let alias, let i = documents.firstIndex(where: { $0.host(named: alias) != nil }) { return i }
        return 0
    }

    /// The root that owns `alias` (including a host read from a file it Includes).
    public func root(for alias: String) -> SSHConfigRoot? {
        guard let path = entry(for: alias)?.sourceURL?.standardizedFileURL.path else { return nil }
        return ownersByPath[path]
    }

    public func rootID(for alias: String) -> String? {
        root(for: alias)?.id
    }

    private func documentIndex(inRoot rootID: String) -> Int? {
        guard let root = roots.first(where: { $0.id == rootID }) else { return nil }
        let path = root.url.standardizedFileURL.path
        return documents.firstIndex { $0.sourceURL?.standardizedFileURL.path == path }
    }

    /// Applies an edit to the document that owns `alias` (or to the destination root's main file
    /// for new hosts) and writes it to disk.
    public mutating func edit(alias: String?, rootID: String? = nil, backupDirectory: URL?,
                              _ change: (inout SSHConfigDocument) throws -> Void) throws {
        if documents.isEmpty {
            documents = [SSHConfigDocument(text: "", sourceURL: roots.first?.url ?? mainURL)]
        }
        let index: Int
        if let alias {
            index = documentIndex(for: alias)
        } else if let rootID {
            guard let i = documentIndex(inRoot: rootID) else { throw UnknownRoot(rootID: rootID) }
            index = i
        } else {
            index = 0
        }
        var doc = documents[index]
        if let path = doc.sourceURL?.standardizedFileURL.path, unreadable.contains(path) { throw UnreadableFile(path: path) }
        try change(&doc)
        try Self.write(doc, backupDirectory: backupDirectory)
        documents[index] = doc
        indexHosts()
    }

    /// Saves a host (new, renamed, edited options or moved to another source) with one consistent
    /// operation. A move removes the host from the source first and restores that source if the
    /// destination write fails, so a failed move never leaves the host in two places or in none.
    public mutating func saveHost(oldAlias: String?, newAlias: String, rootID: String?, options: [(String, String)],
                                  backupDirectory: URL?) throws {
        guard SSHConfigDocument.isValidAlias(newAlias) else {
            throw SSHConfigDocument.EditError.invalidAlias(newAlias)
        }
        if documents.isEmpty {
            documents = [SSHConfigDocument(text: "", sourceURL: roots.first?.url ?? mainURL)]
        }
        if let oldAlias {
            guard let sourceIndex = documents.firstIndex(where: { $0.host(named: oldAlias) != nil }) else {
                throw SSHConfigDocument.EditError.hostNotFound(oldAlias)
            }
            let destinationIndex: Int
            if let rootID, rootID != self.rootID(for: oldAlias) {
                guard let i = documentIndex(inRoot: rootID) else { throw UnknownRoot(rootID: rootID) }
                destinationIndex = i
            } else {
                destinationIndex = sourceIndex
            }
            let sourcePath = documents[sourceIndex].sourceURL?.standardizedFileURL.path
            if let sourcePath, unreadable.contains(sourcePath) { throw UnreadableFile(path: sourcePath) }
            let destinationPath = documents[destinationIndex].sourceURL?.standardizedFileURL.path
            if let destinationPath, unreadable.contains(destinationPath) { throw UnreadableFile(path: destinationPath) }

            if destinationIndex == sourceIndex {
                if oldAlias != newAlias {
                    for doc in documents where doc.host(named: newAlias) != nil {
                        throw SSHConfigDocument.EditError.hostExists(newAlias)
                    }
                }
                var doc = documents[sourceIndex]
                if oldAlias != newAlias {
                    try doc.renameHost(oldAlias, to: newAlias)
                }
                try doc.replaceOptions(forHost: newAlias, with: options)
                try Self.write(doc, backupDirectory: backupDirectory)
                documents[sourceIndex] = doc
                indexHosts()
                return
            }

            // Moving to another source: refuse an alias that exists elsewhere.
            for (i, doc) in documents.enumerated() {
                if i == sourceIndex {
                    if newAlias != oldAlias, doc.host(named: newAlias) != nil {
                        throw SSHConfigDocument.EditError.hostExists(newAlias)
                    }
                } else if doc.host(named: newAlias) != nil {
                    throw SSHConfigDocument.EditError.hostExists(newAlias)
                }
            }
            let oldSource = documents[sourceIndex]
            let oldDestination = documents[destinationIndex]
            var newSource = oldSource
            try newSource.removeHost(oldAlias)
            var newDestination = oldDestination
            try newDestination.addHost(newAlias, options: options)
            try Self.write(newSource, backupDirectory: backupDirectory)
            do {
                try Self.write(newDestination, backupDirectory: backupDirectory)
            } catch {
                try? Self.write(oldSource, backupDirectory: nil)
                throw error
            }
            documents[sourceIndex] = newSource
            documents[destinationIndex] = newDestination
            indexHosts()
        } else {
            let index: Int
            if let rootID {
                guard let i = documentIndex(inRoot: rootID) else { throw UnknownRoot(rootID: rootID) }
                index = i
            } else {
                index = 0
            }
            if let path = documents[index].sourceURL?.standardizedFileURL.path, unreadable.contains(path) {
                throw UnreadableFile(path: path)
            }
            if documents.contains(where: { $0.host(named: newAlias) != nil }) {
                throw SSHConfigDocument.EditError.hostExists(newAlias)
            }
            var doc = documents[index]
            try doc.addHost(newAlias, options: options)
            try Self.write(doc, backupDirectory: backupDirectory)
            documents[index] = doc
            indexHosts()
        }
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
