import CryptoKit
import Foundation

/// An additional ssh_config file read by Tether in addition to Tether Private and the shared config.
public struct ExternalSSHConfig: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var path: String
    public var enabled: Bool

    public init(id: UUID = UUID(), name: String = "", path: String, enabled: Bool = true) {
        self.id = id
        self.name = name
        self.path = path
        self.enabled = enabled
    }

    /// Tolerant decoding: older saved settings or a missing field must never discard the list.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }

    public var resolvedURL: URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }

    /// Stable identifier used in settings and in the source picker.
    public var sourceID: String { SSHConfigSourceDescriptor.externalID(id) }

    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let last = resolvedURL.lastPathComponent
        return last.isEmpty ? (path as NSString).abbreviatingWithTildeInPath : last
    }

    public var hasValidPath: Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return !trimmed.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }
}

public enum SSHConfigSourceKind: String, Codable, Hashable, Sendable {
    case tetherPrivate
    case external
    case shared
}

/// One source in the effective ssh_config, in the exact order ssh reads them.
public struct SSHConfigSourceDescriptor: Hashable, Sendable, Identifiable {
    public let id: String
    public let kind: SSHConfigSourceKind
    public let name: String
    public let path: String
    public let url: URL
    public let enabled: Bool

    public static let privateID = "private"
    public static let sharedID = "shared"

    public static func externalID(_ id: UUID) -> String { "external:\(id.uuidString)" }

    public init(id: String, kind: SSHConfigSourceKind, name: String, path: String, url: URL, enabled: Bool = true) {
        self.id = id
        self.kind = kind
        self.name = name
        self.path = path
        self.url = url
        self.enabled = enabled
    }
}

public extension AppSettings {
    /// Every configured source, in effective order: Tether Private, external files (in listed order),
    /// then the shared/primary config. External files can be disabled; the other two are always read.
    func sshConfigSources(privateConfigURL: URL = AppPaths.tetherPrivateSSHConfig) -> [SSHConfigSourceDescriptor] {
        var result: [SSHConfigSourceDescriptor] = []
        result.append(SSHConfigSourceDescriptor(
            id: SSHConfigSourceDescriptor.privateID,
            kind: .tetherPrivate,
            name: "Tether Private",
            path: privateConfigURL.path,
            url: privateConfigURL,
            enabled: true
        ))
        for external in externalSSHConfigs where external.hasValidPath {
            let url = external.resolvedURL
            result.append(SSHConfigSourceDescriptor(
                id: external.sourceID,
                kind: .external,
                name: external.displayName,
                path: url.path,
                url: url,
                enabled: external.enabled
            ))
        }
        result.append(SSHConfigSourceDescriptor(
            id: SSHConfigSourceDescriptor.sharedID,
            kind: .shared,
            name: "Shared config",
            path: resolvedSSHConfigURL.path,
            url: resolvedSSHConfigURL,
            enabled: true
        ))
        return result
    }

    var activeSSHConfigSources: [SSHConfigSourceDescriptor] {
        sshConfigSources().filter(\.enabled)
    }

    func activeSSHConfigSources(privateConfigURL: URL) -> [SSHConfigSourceDescriptor] {
        sshConfigSources(privateConfigURL: privateConfigURL).filter(\.enabled)
    }

    func sshConfigSource(id: String) -> SSHConfigSourceDescriptor? {
        sshConfigSources().first { $0.id == id }
    }

    /// The configured destination for new hosts, falling back to Tether Private when the selected
    /// source was removed or disabled.
    var resolvedDefaultNewHostSourceID: String {
        if defaultNewHostSourceID != "shared" && defaultNewHostSourceID != SSHConfigSourceDescriptor.privateID {
            if let external = externalSSHConfigs.first(where: {
                $0.enabled && $0.hasValidPath && $0.sourceID == defaultNewHostSourceID
            }) {
                return external.sourceID
            }
        }
        if defaultNewHostSourceID == SSHConfigSourceDescriptor.sharedID { return SSHConfigSourceDescriptor.sharedID }
        return SSHConfigSourceDescriptor.privateID
    }
}

public enum SSHConfigComposerError: LocalizedError, Equatable {
    case invalidPath(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPath(let path):
            "The SSH config path contains invalid characters: \(path)"
        }
    }
}

/// Builds the private, derived ssh_config that Tether hands to ssh/scp with `-F`.
///
/// The file only contains `Include` lines, in effective order, and a hash of the source list in its
/// name. A changed source list gets a new name; if the new file cannot be written, `ssh` receives a
/// path that does not exist and fails closed instead of silently using an old configuration.
public enum SSHConfigComposer {
    public static let systemConfigPath = "/etc/ssh/ssh_config"

    public static func effectiveURL(for settings: AppSettings, directory: URL = AppPaths.effectiveSSHConfigDirectory,
                                    privateConfigURL: URL = AppPaths.tetherPrivateSSHConfig) -> URL {
        var material = ""
        for source in activeSources(for: settings, privateConfigURL: privateConfigURL) {
            material += "\(source.kind.rawValue)\u{1F}\(source.url.standardizedFileURL.path)\n"
        }
        if settings.sshConfigPath.isEmpty {
            material += "system:\(systemConfigPath)\n"
        }
        let digest = SHA256.hash(data: Data(material.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("effective-\(digest).conf")
    }

    public static func text(for settings: AppSettings, privateConfigURL: URL = AppPaths.tetherPrivateSSHConfig) throws -> String {
        var lines = ["# Generated by Tether from its SSH config sources. Do not edit; changes are overwritten."]
        for source in activeSources(for: settings, privateConfigURL: privateConfigURL) {
            guard isSafePath(source.url.path) else { throw SSHConfigComposerError.invalidPath(source.url.path) }
            lines.append(includeLine(source.url.path))
        }
        if settings.sshConfigPath.isEmpty {
            lines.append(includeLine(systemConfigPath))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    @discardableResult
    public static func writeEffectiveConfig(for settings: AppSettings, directory: URL = AppPaths.effectiveSSHConfigDirectory,
                                            privateConfigURL: URL = AppPaths.tetherPrivateSSHConfig) throws -> URL {
        let url = effectiveURL(for: settings, directory: directory, privateConfigURL: privateConfigURL)
        let content = try text(for: settings, privateConfigURL: privateConfigURL)
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try Data(content.utf8).write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }

    private static func activeSources(for settings: AppSettings,
                                      privateConfigURL: URL) -> [SSHConfigSourceDescriptor] {
        var seen = Set<String>()
        return settings.activeSSHConfigSources(privateConfigURL: privateConfigURL).filter { source in
            let path = source.url.standardizedFileURL.path
            return seen.insert(path).inserted
        }
    }

    private static func isSafePath(_ path: String) -> Bool {
        !path.isEmpty && !path.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    private static func includeLine(_ path: String) -> String {
        let escaped = path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "Include \"\(escaped)\""
    }
}
