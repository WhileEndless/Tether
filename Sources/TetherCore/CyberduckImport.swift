import Foundation

/// One SFTP-capable bookmark read from a Cyberduck bookmark file.
///
/// Passwords, passphrases and key contents are never part of a bookmark file and are never read by
/// this importer. Only the host settings needed to create an SSH config Host block are kept.
public struct CyberduckBookmark: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let sourceFile: String
    public let nickname: String
    public let protocolName: String
    public let hostname: String
    public let username: String
    public let port: Int?
    public let portIsInvalid: Bool
    public let privateKeyPath: String?
    public let comment: String
    public let initialPath: String?

    public init(id: UUID = UUID(), sourceFile: String, nickname: String, protocolName: String,
                hostname: String, username: String, port: Int?, portIsInvalid: Bool = false,
                privateKeyPath: String?, comment: String, initialPath: String?) {
        self.id = id
        self.sourceFile = sourceFile
        self.nickname = nickname
        self.protocolName = protocolName
        self.hostname = hostname
        self.username = username
        self.port = port
        self.portIsInvalid = portIsInvalid
        self.privateKeyPath = privateKeyPath
        self.comment = comment
        self.initialPath = initialPath
    }

    public var isSFTP: Bool {
        let name = protocolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return name == "sftp" || name == "ssh"
    }
}

public enum CyberduckBookmarkParseError: LocalizedError, Equatable {
    case invalidPropertyList
    case missingProtocol

    public var errorDescription: String? {
        switch self {
        case .invalidPropertyList: "This is not a Cyberduck bookmark property list."
        case .missingProtocol: "The bookmark has no protocol."
        }
    }
}

public struct CyberduckReadResult: Sendable, Equatable {
    public var bookmarks: [CyberduckBookmark]
    public var failures: [String]

    public init(bookmarks: [CyberduckBookmark] = [], failures: [String] = []) {
        self.bookmarks = bookmarks
        self.failures = failures
    }
}

/// Reads Cyberduck `.duck` (and older `.cyberduck`) bookmark files without changing them.
public enum CyberduckBookmarkReader {
    public static let maximumFileBytes = 2_000_000
    public static let maximumFiles = 500

    private static let fileExtensions: Set<String> = ["duck", "cyberduck"]

    /// Cyberduck's macOS bookmark folders, in the order the current app writes then older installs.
    public static func defaultBookmarkDirectories(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        let library = home.appendingPathComponent("Library", isDirectory: true)
        let group = library
            .appendingPathComponent("Group Containers", isDirectory: true)
            .appendingPathComponent("G69SCX94XU.duck", isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("duck", isDirectory: true)
            .appendingPathComponent("Bookmarks", isDirectory: true)
        let legacy = library
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("Cyberduck", isDirectory: true)
            .appendingPathComponent("Bookmarks", isDirectory: true)
        return [group, legacy]
    }

    public static func read(files: [URL]) -> CyberduckReadResult {
        var result = CyberduckReadResult()
        let selected = files.prefix(maximumFiles)
        if files.count > maximumFiles {
            result.failures.append("Only the first \(maximumFiles) bookmark files were read.")
        }
        for url in selected {
            guard hasBookmarkExtension(url) else {
                result.failures.append("\(url.lastPathComponent): not a Cyberduck bookmark file.")
                continue
            }
            readOne(url, into: &result)
        }
        return result
    }

    public static func read(directory: URL) -> CyberduckReadResult {
        var result = CyberduckReadResult()
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
            .filter(isFile)
            .filter(hasBookmarkExtension)
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        } catch {
            result.failures.append("The bookmarks folder could not be read: \(directory.lastPathComponent)")
            return result
        }
        let selected = urls.prefix(maximumFiles)
        if urls.count > maximumFiles {
            result.failures.append("Only the first \(maximumFiles) bookmark files were read.")
        }
        for url in selected { readOne(url, into: &result) }
        return result
    }

    /// Parses one bookmark property list. Exposed for tests; does not touch the filesystem.
    public static func parse(data: Data, sourceFile: String) throws -> CyberduckBookmark {
        let object: Any
        do {
            object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            throw CyberduckBookmarkParseError.invalidPropertyList
        }
        guard let dictionary = object as? [String: Any] else {
            throw CyberduckBookmarkParseError.invalidPropertyList
        }
        guard let protocolValue = text(dictionary["Protocol"]), !protocolValue.isEmpty else {
            throw CyberduckBookmarkParseError.missingProtocol
        }
        let keyPath = nestedText(dictionary["Private Key File Dictionary"], key: "Path")
            ?? text(dictionary["Private Key File"])
        let (port, invalidPort) = portValue(dictionary["Port"])
        return CyberduckBookmark(
            sourceFile: sourceFile,
            nickname: text(dictionary["Nickname"]) ?? "",
            protocolName: protocolValue,
            hostname: text(dictionary["Hostname"]) ?? "",
            username: text(dictionary["Username"]) ?? "",
            port: port,
            portIsInvalid: invalidPort,
            privateKeyPath: keyPath?.trimmingCharacters(in: .whitespacesAndNewlines),
            comment: text(dictionary["Comment"]) ?? "",
            initialPath: text(dictionary["Path"])?.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private static func readOne(_ url: URL, into result: inout CyberduckReadResult) {
        let name = url.lastPathComponent
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            result.failures.append("\(name): the bookmark file could not be read.")
            return
        }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= maximumFileBytes else {
            result.failures.append("\(name): the bookmark file is too large.")
            return
        }
        do {
            let data = try Data(contentsOf: url)
            result.bookmarks.append(try parse(data: data, sourceFile: url.path))
        } catch {
            result.failures.append("\(name): \(error.localizedDescription)")
        }
    }

    private static func hasBookmarkExtension(_ url: URL) -> Bool {
        fileExtensions.contains(url.pathExtension.lowercased())
    }

    private static func isFile(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    private static func text(_ value: Any?) -> String? {
        switch value {
        case let string as String:
            return string
        case let number as NSNumber:
            return number.stringValue
        default:
            return nil
        }
    }

    private static func nestedText(_ value: Any?, key: String) -> String? {
        guard let dictionary = value as? [String: Any] else { return nil }
        return text(dictionary[key])
    }

    private static func portValue(_ value: Any?) -> (Int?, Bool) {
        guard let value else { return (nil, false) }
        if let number = value as? NSNumber {
            let p = number.intValue
            return (1...65535).contains(p) ? (p, false) : (nil, true)
        }
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return (nil, false) }
            guard let p = Int(trimmed), (1...65535).contains(p) else { return (nil, true) }
            return (p, false)
        }
        return (nil, true)
    }
}

/// The key file to write into `IdentityFile`, if any, and a warning for the preview otherwise.
public struct CyberduckKeyDecision: Equatable, Sendable {
    public let identityFile: String?
    public let warning: String?

    public init(identityFile: String?, warning: String?) {
        self.identityFile = identityFile
        self.warning = warning
    }
}

/// Pure rules used by the import preview and writer.
public enum CyberduckImportRules {
    public static func validationIssue(for bookmark: CyberduckBookmark) -> String? {
        guard bookmark.isSFTP else {
            return "Only SFTP bookmarks can be imported."
        }
        let host = bookmark.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return "The bookmark has no server name." }
        guard !host.contains(where: { $0.isWhitespace }) && isValidText(host) else {
            return "The server name is not valid."
        }
        guard isValidText(bookmark.username) else { return "The user name is not valid." }
        guard !bookmark.portIsInvalid else { return "The port is not valid." }
        return nil
    }

    public static func isValidAlias(_ alias: String) -> Bool {
        !alias.isEmpty && !alias.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "#" || $0.isNewline })
    }

    /// A safe, readable base alias from the bookmark nickname, falling back to the server name.
    public static func aliasBase(nickname: String, hostname: String) -> String {
        let fromNickname = cleanAlias(nickname)
        if !fromNickname.isEmpty { return fromNickname }
        let fromHost = cleanAlias(hostname)
        return fromHost.isEmpty ? "cyberduck" : fromHost
    }

    /// Adds a numeric suffix until the alias does not collide with an existing or earlier one.
    public static func uniqueAlias(base: String, taken: Set<String>) -> String {
        guard taken.contains(base) else { return base }
        var n = 2
        while taken.contains("\(base)-\(n)") { n += 1 }
        return "\(base)-\(n)"
    }

    /// Resolves the bookmark's SSH key path without reading the key or touching the keychain.
    public static func identityFile(for path: String?, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> CyberduckKeyDecision {
        guard let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return CyberduckKeyDecision(identityFile: nil, warning: nil)
        }
        guard isValidText(raw) else {
            return CyberduckKeyDecision(identityFile: nil,
                                        warning: "The SSH key path is not valid, so the host will use your SSH agent and default keys.")
        }
        if URL(fileURLWithPath: raw).pathExtension.lowercased() == "pub" {
            return CyberduckKeyDecision(identityFile: nil,
                                        warning: "Cyberduck's public-key selection is not imported; the host will use your SSH agent and default keys.")
        }
        let expanded = expandedPath(raw, home: home)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return CyberduckKeyDecision(identityFile: nil,
                                        warning: "The SSH key file was not found, so the host will use your SSH agent and default keys.")
        }
        return CyberduckKeyDecision(identityFile: raw, warning: nil)
    }

    /// A remote initial folder for the file browser, when Cyberduck stored an absolute path.
    public static func initialDirectory(_ path: String?) -> String? {
        guard let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines), raw.hasPrefix("/"), isValidText(raw) else {
            return nil
        }
        return raw
    }

    public static func notes(_ comment: String) -> String {
        String(comment.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4_000))
    }

    private static func isValidText(_ value: String) -> Bool {
        !value.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    private static func cleanAlias(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        var out = ""
        var lastWasDash = false
        for scalar in trimmed.unicodeScalars {
            let invalid = scalar.properties.generalCategory == .control
                || scalar.properties.isWhitespace
                || scalar == "\""
                || scalar == "#"
            if invalid {
                if !lastWasDash { out.append("-"); lastWasDash = true }
            } else {
                out.unicodeScalars.append(scalar)
                lastWasDash = false
            }
            if out.count >= 64 { break }
        }
        while out.hasPrefix("-") { out.removeFirst() }
        while out.hasSuffix("-") { out.removeLast() }
        return out
    }

    private static func expandedPath(_ path: String, home: URL) -> String {
        if path == "~" { return home.path }
        if path.hasPrefix("~/") {
            return home.appendingPathComponent(String(path.dropFirst(2))).path
        }
        return path
    }
}
