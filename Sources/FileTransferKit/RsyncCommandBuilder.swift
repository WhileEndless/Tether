import Foundation
import TetherCore
import SSHTransport

/// Builds version-aware, shell-safe `rsync` argument lists for local↔remote, local↔local,
/// and direct remote→remote transfers.
public enum RsyncCommandBuilder {
    public struct Invocation: Equatable, Sendable {
        public var executable: String
        public var arguments: [String]
        /// Optional NUL-separated (`--from0`) list of relative paths piped on stdin for `--files-from=-`.
        public var filesFromInput: Data?

        public init(executable: String, arguments: [String], filesFromInput: Data? = nil) {
            self.executable = executable
            self.arguments = arguments
            self.filesFromInput = filesFromInput
        }
    }

    /// Builds the common rsync option flags from `SyncOptions`, gated by `capabilities` so
    /// macOS `openrsync` and legacy `rsync 2.6.9` never receive unsupported GNU 3.x flags.
    public static func baseFlags(
        options: SyncOptions,
        capabilities: RsyncCapabilities,
        dryRun: Bool = false,
        selectiveFilesFrom: Bool = false,
        includeDelete: Bool = false,
        remoteRsyncPath: String = ""
    ) -> [String] {
        var args: [String] = []
        // With `--files-from=-`, use `-d` (--dirs) instead of `-r` so rsync never descends into
        // listed directories and copies excluded, unchecked, or skipped children.
        args.append(selectiveFilesFrom ? "-d" : "-r")
        if options.copySymlinkTargets {
            args.append("-L")
        } else if options.preserveSymlinks {
            args.append("-l")
        }
        if options.preservePermissions { args.append("-p") }
        if options.preserveTimestamps { args.append("-t") }
        if options.preserveOwnerGroup { args += ["-o", "-g"] }
        if options.preserveHardLinks { args.append("-H") }
        if options.preserveExtendedAttrs { args.append("-X") }
        if options.compress { args.append("-z") }

        switch options.compareMode {
        case .sizeAndTime: break
        case .checksum: args.append("-c")
        case .sizeOnly: args.append("--size-only")
        }

        if options.partialResume { args.append("--partial") }
        if options.inPlace { args.append("--inplace") }
        if options.oneFileSystem { args.append("-x") }
        if options.bandwidthLimitKBps > 0 {
            args.append("--bwlimit=\(options.bandwidthLimitKBps)")
        }

        let maxSize = options.maxFileSize.trimmingCharacters(in: .whitespacesAndNewlines)
        if !maxSize.isEmpty { args.append("--max-size=\(maxSize)") }
        let minSize = options.minFileSize.trimmingCharacters(in: .whitespacesAndNewlines)
        if !minSize.isEmpty { args.append("--min-size=\(minSize)") }

        if options.backupOverwritten {
            let trimmed = options.backupDirName.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            let dir = SyncPlanner.isSafeRelativePath(trimmed) ? trimmed : ".tether-sync-backup"
            args.append("--backup")
            args.append("--backup-dir=\(dir)")
        }

        if includeDelete && !selectiveFilesFrom && options.deletionMode == .propagate {
            args.append("--delete")
            if options.deleteExcluded { args.append("--delete-excluded") }
        }

        if !selectiveFilesFrom {
            if options.respectGitignore {
                args.append("--filter=:- .gitignore")
            }
            for inc in options.includePatterns.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }).filter({ !$0.isEmpty }) {
                args.append("--include=\(inc)")
            }
            var excludes = options.excludePatterns.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if options.backupOverwritten {
                let trimmed = options.backupDirName.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
                let dir = SyncPlanner.isSafeRelativePath(trimmed) ? trimmed : ".tether-sync-backup"
                if !excludes.contains(dir) && !excludes.contains(dir + "/") {
                    excludes.append(dir + "/")
                }
            }
            for exc in excludes {
                args.append("--exclude=\(exc)")
            }
        }

        let rpath = remoteRsyncPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rpath.isEmpty {
            args.append("--rsync-path=\(rpath)")
        }

        if selectiveFilesFrom {
            args += ["--files-from=-", "--from0"]
        }

        if dryRun {
            args += ["--dry-run", "--itemize-changes"]
        } else if capabilities.supportsInfoProgress2 {
            args += ["--info=progress2", "--itemize-changes"]
        } else {
            args += ["--progress", "--itemize-changes"]
        }

        let extra = safeExtraRsyncArgs(options.extraRsyncArgs)
        if !extra.isEmpty {
            args += extra
        }
        return args
    }

    /// Filters user-supplied extra rsync arguments so they cannot override Tether's transport,
    /// selective `--files-from` list, or deletion safeguards.
    public static func safeExtraRsyncArgs(_ raw: String) -> [String] {
        let tokens = splitShellArguments(raw)
        var result: [String] = []
        var skipNext = false
        for token in tokens {
            if skipNext {
                skipNext = false
                continue
            }
            if token == "-e" || token == "--rsh" || token == "--files-from" || token == "--rsync-path" {
                skipNext = true
                continue
            }
            if token.hasPrefix("-e") && token.count > 2 { continue }
            if token.hasPrefix("--rsh=") || token.hasPrefix("--files-from=") || token.hasPrefix("--rsync-path=") { continue }
            if token == "--from0" || token == "--remove-source-files" { continue }
            if token == "--delete" || token.hasPrefix("--delete-") { continue }
            result.append(token)
        }
        return result
    }

    /// Escapes a remote path for POSIX shells used by `rsync` when `--protect-args` is unavailable.
    /// Preserves a leading `~/` so the remote shell still expands the home directory.
    public static func remoteShellEscapePath(_ path: String) -> String {
        let special = CharacterSet(charactersIn: " \t'\"\\$`;&|()<>*?[]#!{}")
        var out = ""
        out.reserveCapacity(path.count + 8)
        for scalar in path.unicodeScalars {
            if special.contains(scalar) {
                out.append("\\")
            }
            out.unicodeScalars.append(scalar)
        }
        return out
    }

    /// Builds the `-e` SSH transport command string so local `rsync` rides on Tether's
    /// prepared `SSHOptions` (ControlMaster socket, custom `-F` config, port, jump host, key).
    public static func sshTransportCommand(for target: ConnectionTarget, sshOptions: SSHOptions) -> String {
        var tokens: [String] = [sshOptions.sshBinary]
        tokens += sshOptions.commonOptions()
        if !sshOptions.usesSharedConnection {
            tokens += ["-o", "ConnectTimeout=\(sshOptions.connectTimeout)"]
        }
        switch target {
        case .local, .alias:
            break
        case .adhoc(let user, _, let port, let jump, let identity):
            if let port { tokens += ["-p", String(port)] }
            if !sshOptions.usesSharedConnection, let jump, !jump.isEmpty { tokens += ["-J", jump] }
            if let user, !user.isEmpty { tokens += ["-l", user] }
            if let identity, !identity.isEmpty {
                tokens += ["-i", (identity as NSString).expandingTildeInPath, "-o", "IdentitiesOnly=yes"]
            }
        }
        return tokens.map(\.shellQuoted).joined(separator: " ")
    }

    /// Formats a local or remote endpoint for `rsync`: `host:/path/`.
    public static func remoteSpec(target: ConnectionTarget, path: String, escapeForRemoteShell: Bool = false) -> String {
        let clean = ensureTrailingSlash(path)
        switch target {
        case .local:
            return clean.hasPrefix("-") ? "./" + clean : clean
        case .alias(let alias):
            let remotePath = escapeForRemoteShell ? remoteShellEscapePath(clean) : clean
            return "\(alias):\(remotePath)"
        case .adhoc(let user, let host, _, _, _):
            let h = host.contains(":") ? "[\(host)]" : host
            let prefix = user.map { "\($0)@" } ?? ""
            let remotePath = escapeForRemoteShell ? remoteShellEscapePath(clean) : clean
            return "\(prefix)\(h):\(remotePath)"
        }
    }

    /// Builds a local `rsync` invocation (local↔local or local↔remote).
    public static func localInvocation(
        sourceSpec: String,
        destinationSpec: String,
        remoteTarget: ConnectionTarget?,
        sshOptions: SSHOptions?,
        options: SyncOptions,
        capabilities: RsyncCapabilities,
        relativePaths: [String]? = nil,
        dryRun: Bool = false,
        remoteRsyncPath: String = "",
        protectRemoteArgs: Bool = false
    ) -> Invocation {
        let selective = relativePaths != nil
        var args = baseFlags(
            options: options,
            capabilities: capabilities,
            dryRun: dryRun,
            selectiveFilesFrom: selective,
            includeDelete: !selective,
            remoteRsyncPath: remoteRsyncPath
        )
        if let remoteTarget, !remoteTarget.isLocal, let sshOptions {
            if protectRemoteArgs && capabilities.supportsProtectArgs {
                args.append("--protect-args")
            }
            args += ["-e", sshTransportCommand(for: remoteTarget, sshOptions: sshOptions)]
        }
        args += ["--", sourceSpec, destinationSpec]
        let input: Data? = relativePaths.map { paths in
            Data((paths.joined(separator: "\0") + (paths.isEmpty ? "" : "\0")).utf8)
        }
        return Invocation(executable: capabilities.path, arguments: args, filesFromInput: input)
    }

    /// Builds a shell command line to run `rsync` directly on the source server targeting the peer server.
    public static func directRemoteCommand(
        sourcePath: String,
        peerHostSpec: String,
        peerPort: Int?,
        peerPath: String,
        pull: Bool,
        options: SyncOptions,
        sourceCapabilities: RsyncCapabilities,
        selectiveFilesFrom: Bool,
        dryRun: Bool = false,
        peerSupportsProtectArgs: Bool = false
    ) -> String {
        let customTokens = splitShellArguments(options.sourceRsyncPath)
        let rsyncPrefix = customTokens.isEmpty ? [sourceCapabilities.path] : customTokens
        var args = baseFlags(
            options: options,
            capabilities: sourceCapabilities,
            dryRun: dryRun,
            selectiveFilesFrom: selectiveFilesFrom,
            includeDelete: !selectiveFilesFrom,
            remoteRsyncPath: options.targetRsyncPath
        )
        let useProtectArgs = sourceCapabilities.supportsProtectArgs && peerSupportsProtectArgs
        if useProtectArgs {
            args.append("--protect-args")
        }
        var sshTokens = ["ssh", "-o", "BatchMode=yes"]
        if let peerPort { sshTokens += ["-p", String(peerPort)] }
        let extraSSH = splitShellArguments(options.directSSHExtraArgs)
        if !extraSSH.isEmpty { sshTokens += extraSSH }
        args += ["-e", sshTokens.map(\.shellQuoted).joined(separator: " ")]

        let rawLocal = ensureTrailingSlash(sourcePath)
        let localDir = rawLocal.hasPrefix("-") ? "./" + rawLocal : rawLocal
        let rawPeer = ensureTrailingSlash(peerPath)
        let formattedPeer = useProtectArgs ? rawPeer : remoteShellEscapePath(rawPeer)
        let remoteDir = "\(peerHostSpec):\(formattedPeer)"
        if pull {
            args += ["--", remoteDir, localDir]
        } else {
            args += ["--", localDir, remoteDir]
        }
        return (rsyncPrefix + args).map(\.shellQuoted).joined(separator: " ")
    }

    /// Generates a human-readable command preview for the Profile Editor UI.
    public static func previewCommand(
        profile: DirectorySyncProfile,
        capabilities: RsyncCapabilities = RsyncCapabilities(path: "rsync", rawVersionLine: "", versionString: "3.2",
                                                            majorVersion: 3, minorVersion: 2, isOpenRsync: false)
    ) -> String {
        let flags = baseFlags(
            options: profile.options,
            capabilities: capabilities,
            dryRun: false,
            selectiveFilesFrom: false,
            includeDelete: profile.options.deletionMode == .propagate,
            remoteRsyncPath: profile.options.targetRsyncPath
        )
        let src = profile.sourceTarget.isLocal
            ? ensureTrailingSlash(profile.normalizedSourcePath.isEmpty ? "/path/to/source" : profile.normalizedSourcePath)
            : "\(profile.sourceTarget.displayName):\(ensureTrailingSlash(profile.normalizedSourcePath.isEmpty ? "/path/to/source" : profile.normalizedSourcePath))"
        let dst = profile.destinationTarget.isLocal
            ? ensureTrailingSlash(profile.normalizedDestinationPath.isEmpty ? "/path/to/dest" : profile.normalizedDestinationPath)
            : "\(profile.destinationTarget.displayName):\(ensureTrailingSlash(profile.normalizedDestinationPath.isEmpty ? "/path/to/dest" : profile.normalizedDestinationPath))"

        let flagText = flags.map(\.shellQuoted).joined(separator: " ")
        if profile.isServerToServer && profile.transport == .viaThisMac {
            let dirNote = profile.direction == .bidirectional ? "# Two-way delta relay via this Mac"
                : "# Delta relay via this Mac (only changed files cross this Mac)"
            return "\(dirNote)\nrsync \(flagText) --files-from=- \(profile.direction == .pull ? dst : src) <staging>\nrsync \(flagText) --files-from=- <staging> \(profile.direction == .pull ? src : dst)"
        }
        if profile.isServerToServer && profile.transport == .direct {
            let peer = profile.options.directTargetOverride.isEmpty ? profile.destinationTarget.displayName : profile.options.directTargetOverride
            let peerSpec = "\(peer):\(ensureTrailingSlash(profile.normalizedDestinationPath.isEmpty ? "/path/to/dest" : profile.normalizedDestinationPath))"
            let localSpec = ensureTrailingSlash(profile.normalizedSourcePath.isEmpty ? "/path/to/source" : profile.normalizedSourcePath)
            let pair = profile.direction == .pull ? "\(peerSpec) \(localSpec)" : "\(localSpec) \(peerSpec)"
            return "# Runs on \(profile.sourceTarget.displayName)\(profile.options.directForwardAgent ? " (with SSH agent forwarding -A)" : "")\nrsync \(flagText) \(pair)"
        }
        let pair = profile.direction == .pull ? "\(dst) \(src)" : "\(src) \(dst)"
        return "rsync \(flagText) \(pair)"
    }

    public static func ensureTrailingSlash(_ path: String) -> String {
        guard !path.isEmpty else { return "/" }
        return path.hasSuffix("/") ? path : path + "/"
    }

    /// Splits a shell-style extra arguments string respecting single and double quotes.
    public static func splitShellArguments(_ raw: String) -> [String] {
        var result: [String] = []
        var current = ""
        var quote: Character?
        var escaping = false

        for ch in raw {
            if escaping {
                current.append(ch)
                escaping = false
                continue
            }
            if ch == "\\" && quote != "'" {
                escaping = true
                continue
            }
            if let q = quote {
                if ch == q {
                    quote = nil
                } else {
                    current.append(ch)
                }
                continue
            }
            if ch == "'" || ch == "\"" {
                quote = ch
                continue
            }
            if ch.isWhitespace {
                if !current.isEmpty {
                    result.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
