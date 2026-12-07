import Foundation

/// Direction of a directory synchronization profile.
public enum SyncDirection: String, Codable, CaseIterable, Identifiable, Sendable {
    /// One-way: Source → Destination.
    case push
    /// One-way: Destination → Source.
    case pull
    /// Two-way: Source ↔ Destination (3-way baseline with conflict detection).
    case bidirectional

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .push: "One-Way Push (Source → Peer)"
        case .pull: "One-Way Pull (Peer → Source)"
        case .bidirectional: "Two-Way Sync (Source ↔ Peer)"
        }
    }

    public var shortTitle: String {
        switch self {
        case .push: "Push"
        case .pull: "Pull"
        case .bidirectional: "Two-Way"
        }
    }

    public var symbol: String {
        switch self {
        case .push: "arrow.right"
        case .pull: "arrow.left"
        case .bidirectional: "arrow.left.arrow.right"
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = SyncDirection(rawValue: raw) ?? .push
    }
}

/// How files travel when both endpoints are remote servers.
public enum SyncTransport: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Relay only changed files through this Mac using Tether's existing SSH connections,
    /// jump hosts, ControlMaster, and keychain authentication.
    case viaThisMac
    /// Run rsync directly on the source server talking to the destination server over SSH.
    case direct

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .viaThisMac: "Via This Mac (Delta Relay)"
        case .direct: "Direct (Server to Server)"
        }
    }

    public var detail: String {
        switch self {
        case .viaThisMac:
            "Uses Tether's SSH connections, jump hosts, and keychain auth. Only changed files pass through this Mac; works even when servers cannot reach each other."
        case .direct:
            "Runs rsync on the source server directly to the peer over SSH (fast datacenter speed). Requires network reachability and SSH auth between the servers."
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = SyncTransport(rawValue: raw) ?? .viaThisMac
    }
}

/// How synchronization conflicts are handled.
public enum SyncConflictPolicy: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Pause and let the user resolve each conflict in the review sheet.
    case ask
    /// Prefer the side with the newer modification time (adjusted for server clock offset).
    case newerWins
    /// Source always wins.
    case preferSource
    /// Peer (destination) always wins.
    case preferTarget
    /// Keep both versions by renaming the losing copy with a `.conflict-<host>-<timestamp>` suffix.
    case keepBoth
    /// Skip conflicting files and sync everything else.
    case skip

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .ask: "Ask Me (Review Conflicts)"
        case .newerWins: "Newer File Wins"
        case .preferSource: "Prefer Source Host"
        case .preferTarget: "Prefer Peer Host"
        case .keepBoth: "Keep Both (Conflict Copy)"
        case .skip: "Skip Conflicting Files"
        }
    }

    public var detail: String {
        switch self {
        case .ask: "Safest: opens the conflict resolver before any conflicting file is touched."
        case .newerWins: "Compares modification times (accounting for clock skew between hosts)."
        case .preferSource: "Overwrites the peer's conflicting version with the source's version."
        case .preferTarget: "Overwrites the source's conflicting version with the peer's version."
        case .keepBoth: "Preserves both versions by saving the older/other side as name.conflict-host-time.ext."
        case .skip: "Leaves conflicting files untouched while syncing non-conflicting changes."
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = SyncConflictPolicy(rawValue: raw) ?? .ask
    }
}

/// Whether deletions are propagated to the other side.
public enum SyncDeletionMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Never delete files on either side (additive sync).
    case none
    /// Delete files removed on the other side (verified against the 3-way baseline in two-way mode).
    case propagate

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .none: "Never Delete (Keep Extra Files)"
        case .propagate: "Propagate Deletions (--delete)"
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = SyncDeletionMode(rawValue: raw) ?? .none
    }
}

/// How files are compared to detect changes.
public enum SyncCompareMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Standard fast comparison using file size and modification time.
    case sizeAndTime
    /// Compare file contents using checksums (-c / SHA-256). Slower, exact.
    case checksum
    /// Compare file size only (--size-only), ignoring modification times.
    case sizeOnly

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .sizeAndTime: "Size & Modified Time (Default)"
        case .checksum: "Checksum (-c, Slower & Exact)"
        case .sizeOnly: "Size Only (--size-only)"
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = SyncCompareMode(rawValue: raw) ?? .sizeAndTime
    }
}

/// Periodic scheduling behavior for a sync profile.
public enum SyncScheduleMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Only runs when the user clicks Preview or Sync Now.
    case manual
    /// Periodically scans for changes and displays a drift badge without modifying files.
    case checkOnly
    /// Periodically synchronizes automatically (pauses safely if unresolved conflicts occur under Ask policy).
    case autoSync

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .manual: "Manual Only"
        case .checkOnly: "Periodic Check Only (Dry-Run Badge)"
        case .autoSync: "Periodic Auto-Sync"
        }
    }

    public var detail: String {
        switch self {
        case .manual: "Never runs in the background. Trigger sync manually from the File Browser or Host Settings."
        case .checkOnly: "Checks for pending changes on the chosen interval and badges the Sync bar without transferring files."
        case .autoSync: "Runs automatically on the chosen interval. Unresolved conflicts under 'Ask Me' pause safely for your review."
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = SyncScheduleMode(rawValue: raw) ?? .manual
    }
}

/// Detailed rsync and sync behavior options.
public struct SyncOptions: Codable, Hashable, Sendable {
    public var compareMode: SyncCompareMode
    public var deletionMode: SyncDeletionMode
    public var deleteExcluded: Bool
    public var backupOverwritten: Bool
    public var backupDirName: String
    public var compress: Bool
    /// Maximum transfer speed in KB/s (0 = unlimited).
    public var bandwidthLimitKBps: Int
    public var preservePermissions: Bool
    public var preserveTimestamps: Bool
    public var preserveSymlinks: Bool
    public var copySymlinkTargets: Bool
    public var preserveOwnerGroup: Bool
    public var preserveHardLinks: Bool
    public var preserveExtendedAttrs: Bool
    public var partialResume: Bool
    public var inPlace: Bool
    public var oneFileSystem: Bool
    public var respectGitignore: Bool
    public var excludePatterns: [String]
    public var includePatterns: [String]
    /// Maximum file size accepted by rsync (e.g. "500M", empty = no limit).
    public var maxFileSize: String
    /// Minimum file size accepted by rsync (e.g. "1K", empty = no limit).
    public var minFileSize: String
    /// Custom rsync binary on this Mac (empty = auto-detect best available).
    public var localRsyncPath: String
    /// Custom remote rsync path on the source host (empty = default `rsync`).
    public var sourceRsyncPath: String
    /// Custom remote rsync path on the peer host (empty = default `rsync`).
    public var targetRsyncPath: String
    /// Direct mode: pass `-A` to SSH so the source host can use this Mac's SSH agent.
    public var directForwardAgent: Bool
    /// Direct mode: optional `user@host` or SSH alias as seen from the source server (empty = auto-resolved).
    public var directTargetOverride: String
    /// Direct mode: extra SSH options passed inside `-e "ssh ..."` on the source host.
    public var directSSHExtraArgs: String
    /// Additional raw rsync flags (whitespace/shell-quoted split).
    public var extraRsyncArgs: String

    public static let defaultExcludes: [String] = [".DS_Store", ".tether-sync-backup/"]

    public static let presetExcludes: [String] = [
        ".git/", "node_modules/", ".DS_Store", "*.log", ".env", "__pycache__/",
        ".venv/", "build/", "dist/", "target/", ".cache/", "*.tmp",
    ]

    public init(
        compareMode: SyncCompareMode = .sizeAndTime,
        deletionMode: SyncDeletionMode = .none,
        deleteExcluded: Bool = false,
        backupOverwritten: Bool = false,
        backupDirName: String = ".tether-sync-backup",
        compress: Bool = true,
        bandwidthLimitKBps: Int = 0,
        preservePermissions: Bool = true,
        preserveTimestamps: Bool = true,
        preserveSymlinks: Bool = true,
        copySymlinkTargets: Bool = false,
        preserveOwnerGroup: Bool = false,
        preserveHardLinks: Bool = false,
        preserveExtendedAttrs: Bool = false,
        partialResume: Bool = true,
        inPlace: Bool = false,
        oneFileSystem: Bool = false,
        respectGitignore: Bool = false,
        excludePatterns: [String] = SyncOptions.defaultExcludes,
        includePatterns: [String] = [],
        maxFileSize: String = "",
        minFileSize: String = "",
        localRsyncPath: String = "",
        sourceRsyncPath: String = "",
        targetRsyncPath: String = "",
        directForwardAgent: Bool = true,
        directTargetOverride: String = "",
        directSSHExtraArgs: String = "",
        extraRsyncArgs: String = ""
    ) {
        self.compareMode = compareMode
        self.deletionMode = deletionMode
        self.deleteExcluded = deleteExcluded
        self.backupOverwritten = backupOverwritten
        self.backupDirName = backupDirName
        self.compress = compress
        self.bandwidthLimitKBps = bandwidthLimitKBps
        self.preservePermissions = preservePermissions
        self.preserveTimestamps = preserveTimestamps
        self.preserveSymlinks = preserveSymlinks
        self.copySymlinkTargets = copySymlinkTargets
        self.preserveOwnerGroup = preserveOwnerGroup
        self.preserveHardLinks = preserveHardLinks
        self.preserveExtendedAttrs = preserveExtendedAttrs
        self.partialResume = partialResume
        self.inPlace = inPlace
        self.oneFileSystem = oneFileSystem
        self.respectGitignore = respectGitignore
        self.excludePatterns = excludePatterns
        self.includePatterns = includePatterns
        self.maxFileSize = maxFileSize
        self.minFileSize = minFileSize
        self.localRsyncPath = localRsyncPath
        self.sourceRsyncPath = sourceRsyncPath
        self.targetRsyncPath = targetRsyncPath
        self.directForwardAgent = directForwardAgent
        self.directTargetOverride = directTargetOverride
        self.directSSHExtraArgs = directSSHExtraArgs
        self.extraRsyncArgs = extraRsyncArgs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SyncOptions()
        compareMode = (try? c.decodeIfPresent(SyncCompareMode.self, forKey: .compareMode)) ?? d.compareMode
        deletionMode = (try? c.decodeIfPresent(SyncDeletionMode.self, forKey: .deletionMode)) ?? d.deletionMode
        deleteExcluded = (try? c.decodeIfPresent(Bool.self, forKey: .deleteExcluded)) ?? d.deleteExcluded
        backupOverwritten = (try? c.decodeIfPresent(Bool.self, forKey: .backupOverwritten)) ?? d.backupOverwritten
        backupDirName = (try? c.decodeIfPresent(String.self, forKey: .backupDirName)) ?? d.backupDirName
        compress = (try? c.decodeIfPresent(Bool.self, forKey: .compress)) ?? d.compress
        bandwidthLimitKBps = (try? c.decodeIfPresent(Int.self, forKey: .bandwidthLimitKBps)) ?? d.bandwidthLimitKBps
        preservePermissions = (try? c.decodeIfPresent(Bool.self, forKey: .preservePermissions)) ?? d.preservePermissions
        preserveTimestamps = (try? c.decodeIfPresent(Bool.self, forKey: .preserveTimestamps)) ?? d.preserveTimestamps
        preserveSymlinks = (try? c.decodeIfPresent(Bool.self, forKey: .preserveSymlinks)) ?? d.preserveSymlinks
        copySymlinkTargets = (try? c.decodeIfPresent(Bool.self, forKey: .copySymlinkTargets)) ?? d.copySymlinkTargets
        preserveOwnerGroup = (try? c.decodeIfPresent(Bool.self, forKey: .preserveOwnerGroup)) ?? d.preserveOwnerGroup
        preserveHardLinks = (try? c.decodeIfPresent(Bool.self, forKey: .preserveHardLinks)) ?? d.preserveHardLinks
        preserveExtendedAttrs = (try? c.decodeIfPresent(Bool.self, forKey: .preserveExtendedAttrs)) ?? d.preserveExtendedAttrs
        partialResume = (try? c.decodeIfPresent(Bool.self, forKey: .partialResume)) ?? d.partialResume
        inPlace = (try? c.decodeIfPresent(Bool.self, forKey: .inPlace)) ?? d.inPlace
        oneFileSystem = (try? c.decodeIfPresent(Bool.self, forKey: .oneFileSystem)) ?? d.oneFileSystem
        respectGitignore = (try? c.decodeIfPresent(Bool.self, forKey: .respectGitignore)) ?? d.respectGitignore
        excludePatterns = (try? c.decodeIfPresent([String].self, forKey: .excludePatterns)) ?? d.excludePatterns
        includePatterns = (try? c.decodeIfPresent([String].self, forKey: .includePatterns)) ?? d.includePatterns
        maxFileSize = (try? c.decodeIfPresent(String.self, forKey: .maxFileSize)) ?? d.maxFileSize
        minFileSize = (try? c.decodeIfPresent(String.self, forKey: .minFileSize)) ?? d.minFileSize
        localRsyncPath = (try? c.decodeIfPresent(String.self, forKey: .localRsyncPath)) ?? d.localRsyncPath
        sourceRsyncPath = (try? c.decodeIfPresent(String.self, forKey: .sourceRsyncPath)) ?? d.sourceRsyncPath
        targetRsyncPath = (try? c.decodeIfPresent(String.self, forKey: .targetRsyncPath)) ?? d.targetRsyncPath
        directForwardAgent = (try? c.decodeIfPresent(Bool.self, forKey: .directForwardAgent)) ?? d.directForwardAgent
        directTargetOverride = (try? c.decodeIfPresent(String.self, forKey: .directTargetOverride)) ?? d.directTargetOverride
        directSSHExtraArgs = (try? c.decodeIfPresent(String.self, forKey: .directSSHExtraArgs)) ?? d.directSSHExtraArgs
        extraRsyncArgs = (try? c.decodeIfPresent(String.self, forKey: .extraRsyncArgs)) ?? d.extraRsyncArgs
    }
}

/// A saved directory synchronization pair between two hosts (or this Mac and a host).
public struct DirectorySyncProfile: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var sourceTarget: ConnectionTarget
    public var sourcePath: String
    public var destinationTarget: ConnectionTarget
    public var destinationPath: String
    public var direction: SyncDirection
    public var transport: SyncTransport
    public var conflictPolicy: SyncConflictPolicy
    public var alwaysPreview: Bool
    public var scheduleMode: SyncScheduleMode
    /// Interval in minutes when `scheduleMode != .manual`.
    public var scheduleIntervalMinutes: Int
    public var options: SyncOptions
    public var lastSyncedAt: Date?
    public var lastSummary: String?
    public var lastFailed: Bool

    public init(
        id: UUID = UUID(),
        name: String = "",
        sourceTarget: ConnectionTarget,
        sourcePath: String = "",
        destinationTarget: ConnectionTarget = .local,
        destinationPath: String = "",
        direction: SyncDirection = .push,
        transport: SyncTransport = .viaThisMac,
        conflictPolicy: SyncConflictPolicy = .ask,
        alwaysPreview: Bool = true,
        scheduleMode: SyncScheduleMode = .manual,
        scheduleIntervalMinutes: Int = 30,
        options: SyncOptions = SyncOptions(),
        lastSyncedAt: Date? = nil,
        lastSummary: String? = nil,
        lastFailed: Bool = false
    ) {
        self.id = id
        self.name = name
        self.sourceTarget = sourceTarget
        self.sourcePath = sourcePath
        self.destinationTarget = destinationTarget
        self.destinationPath = destinationPath
        self.direction = direction
        self.transport = transport
        self.conflictPolicy = conflictPolicy
        self.alwaysPreview = alwaysPreview
        self.scheduleMode = scheduleMode
        self.scheduleIntervalMinutes = scheduleIntervalMinutes
        self.options = options
        self.lastSyncedAt = lastSyncedAt
        self.lastSummary = lastSummary
        self.lastFailed = lastFailed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        sourceTarget = try c.decode(ConnectionTarget.self, forKey: .sourceTarget)
        sourcePath = (try? c.decodeIfPresent(String.self, forKey: .sourcePath)) ?? ""
        destinationTarget = try c.decode(ConnectionTarget.self, forKey: .destinationTarget)
        destinationPath = (try? c.decodeIfPresent(String.self, forKey: .destinationPath)) ?? ""
        direction = (try? c.decodeIfPresent(SyncDirection.self, forKey: .direction)) ?? .push
        transport = (try? c.decodeIfPresent(SyncTransport.self, forKey: .transport)) ?? .viaThisMac
        conflictPolicy = (try? c.decodeIfPresent(SyncConflictPolicy.self, forKey: .conflictPolicy)) ?? .ask
        alwaysPreview = (try? c.decodeIfPresent(Bool.self, forKey: .alwaysPreview)) ?? true
        scheduleMode = (try? c.decodeIfPresent(SyncScheduleMode.self, forKey: .scheduleMode)) ?? .manual
        scheduleIntervalMinutes = max(1, (try? c.decodeIfPresent(Int.self, forKey: .scheduleIntervalMinutes)) ?? 30)
        options = (try? c.decodeIfPresent(SyncOptions.self, forKey: .options)) ?? SyncOptions()
        lastSyncedAt = try? c.decodeIfPresent(Date.self, forKey: .lastSyncedAt)
        lastSummary = try? c.decodeIfPresent(String.self, forKey: .lastSummary)
        lastFailed = (try? c.decodeIfPresent(Bool.self, forKey: .lastFailed)) ?? false
    }

    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let folder = (normalizedSourcePath as NSString).lastPathComponent
        return folder.isEmpty || folder == "/"
            ? "\(sourceTarget.displayName) \(direction.symbolText) \(destinationTarget.displayName)"
            : folder
    }

    public var normalizedSourcePath: String { Self.normalizePath(sourcePath) }
    public var normalizedDestinationPath: String { Self.normalizePath(destinationPath) }

    /// Both endpoints are remote servers (determines whether Direct vs Via This Mac applies).
    public var isServerToServer: Bool { !sourceTarget.isLocal && !destinationTarget.isLocal }

    /// Whether this profile involves `target` on either side.
    public func involves(_ target: ConnectionTarget) -> Bool {
        sourceTarget.key == target.key || destinationTarget.key == target.key
    }

    /// Returns the path on `target` if this profile involves `target`.
    public func path(for target: ConnectionTarget) -> String? {
        if sourceTarget.key == target.key { return normalizedSourcePath }
        if destinationTarget.key == target.key { return normalizedDestinationPath }
        return nil
    }

    /// Returns the peer target and path relative to `target`.
    public func peer(for target: ConnectionTarget) -> (target: ConnectionTarget, path: String)? {
        if sourceTarget.key == target.key { return (destinationTarget, normalizedDestinationPath) }
        if destinationTarget.key == target.key { return (sourceTarget, normalizedSourcePath) }
        return nil
    }

    /// Whether `directory` on `target` is inside (or equal to) this profile's configured root.
    public func matches(directory: String, on target: ConnectionTarget) -> Bool {
        guard let root = path(for: target), !root.isEmpty else { return false }
        let dir = Self.normalizePath(directory)
        if dir == root { return true }
        if root == "/" { return dir.hasPrefix("/") }
        return dir.hasPrefix(root + "/")
    }

    /// Effective direction arrow as seen from `target`.
    public func arrowSymbol(from target: ConnectionTarget) -> String {
        switch direction {
        case .bidirectional: return "arrow.left.arrow.right"
        case .push: return sourceTarget.key == target.key ? "arrow.right" : "arrow.left"
        case .pull: return sourceTarget.key == target.key ? "arrow.left" : "arrow.right"
        }
    }

    public static func normalizePath(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }
}

private extension SyncDirection {
    var symbolText: String {
        switch self {
        case .push: "→"
        case .pull: "←"
        case .bidirectional: "↔"
        }
    }
}

/// Lightweight fingerprint of one entry recorded after a completed sync (for 3-way conflict detection).
public struct SyncFileFingerprint: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case file, directory, symlink
    }

    public var kind: Kind
    public var size: Int64
    /// Epoch seconds on that host's own clock (never compared across hosts for baseline diffing).
    public var mtime: Int64
    public var linkTarget: String?
    public var checksum: String?

    public init(kind: Kind, size: Int64, mtime: Int64, linkTarget: String? = nil, checksum: String? = nil) {
        self.kind = kind
        self.size = size
        self.mtime = mtime
        self.linkTarget = linkTarget
        self.checksum = checksum
    }
}

/// Baseline entry from the last completed sync, tracking each endpoint's own metadata independently
/// so server clock skew never produces false conflicts.
public struct SyncBaselineEntry: Codable, Hashable, Sendable {
    public var source: SyncFileFingerprint
    public var destination: SyncFileFingerprint

    public init(source: SyncFileFingerprint, destination: SyncFileFingerprint) {
        self.source = source
        self.destination = destination
    }
}

/// Persistent 3-way baseline snapshot saved per sync profile under `AppPaths.syncStateDirectory`.
public struct SyncBaselineSnapshot: Codable, Hashable, Sendable {
    public var profileID: UUID
    public var updatedAt: Date
    public var entries: [String: SyncBaselineEntry]

    public init(profileID: UUID, updatedAt: Date = Date(), entries: [String: SyncBaselineEntry] = [:]) {
        self.profileID = profileID
        self.updatedAt = updatedAt
        self.entries = entries
    }
}
