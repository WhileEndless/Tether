import Foundation
import TetherCore
import SSHTransport

/// Detected rsync binary and feature flags (GNU rsync 3.x vs macOS openrsync / rsync 2.6.9).
public struct RsyncCapabilities: Equatable, Sendable {
    public var path: String
    public var rawVersionLine: String
    public var versionString: String
    public var majorVersion: Int
    public var minorVersion: Int
    public var isOpenRsync: Bool

    public init(path: String, rawVersionLine: String, versionString: String,
                majorVersion: Int, minorVersion: Int, isOpenRsync: Bool) {
        self.path = path
        self.rawVersionLine = rawVersionLine
        self.versionString = versionString
        self.majorVersion = majorVersion
        self.minorVersion = minorVersion
        self.isOpenRsync = isOpenRsync
    }

    /// `--info=progress2` requires GNU rsync 3.1+.
    public var supportsInfoProgress2: Bool {
        !isOpenRsync && (majorVersion > 3 || (majorVersion == 3 && minorVersion >= 1))
    }

    /// `--protect-args` (`-s`) requires GNU rsync 3.0+.
    public var supportsProtectArgs: Bool {
        !isOpenRsync && majorVersion >= 3
    }

    /// `--mkpath` requires GNU rsync 3.2.3+.
    public var supportsMkpath: Bool {
        !isOpenRsync && (majorVersion > 3 || (majorVersion == 3 && minorVersion >= 2))
    }

    /// `--from0` works on GNU rsync 2.6.9+, GNU rsync 3.x, and macOS openrsync.
    public var supportsFrom0: Bool { true }

    public var summary: String {
        if isOpenRsync {
            return "openrsync (\(versionString))"
        }
        return "rsync \(versionString)"
    }

    /// Parses the first line of `rsync --version`.
    public static func parse(versionOutput: String, path: String) -> RsyncCapabilities {
        let firstLine = versionOutput
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty }) ?? ""
        let lower = firstLine.lowercased()
        let isOpen = lower.contains("openrsync")

        // Match e.g. "version 3.2.7" or "version 2.6.9"
        if let range = firstLine.range(of: #"(?i)version\s+([0-9]+)\.([0-9]+)(?:\.([0-9]+))?"#, options: .regularExpression) {
            let match = String(firstLine[range])
            let nums = match.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            let major = nums.first ?? (isOpen ? 2 : 0)
            let minor = nums.count > 1 ? nums[1] : 0
            let ver = nums.map(String.init).joined(separator: ".")
            return RsyncCapabilities(path: path, rawVersionLine: firstLine, versionString: ver.isEmpty ? "unknown" : ver,
                                     majorVersion: major, minorVersion: minor, isOpenRsync: isOpen)
        }
        if isOpen, let range = firstLine.range(of: #"(?i)protocol\s+version\s+([0-9]+)"#, options: .regularExpression) {
            let proto = String(firstLine[range])
            return RsyncCapabilities(path: path, rawVersionLine: firstLine, versionString: proto,
                                     majorVersion: 2, minorVersion: 6, isOpenRsync: true)
        }
        return RsyncCapabilities(path: path, rawVersionLine: firstLine, versionString: "unknown",
                                 majorVersion: 0, minorVersion: 0, isOpenRsync: isOpen)
    }
}

/// Package-manager install suggestion for a missing prerequisite command (Tether never installs
/// anything automatically on servers).
public struct RsyncInstallSuggestion: Equatable, Sendable {
    public var command: String?
    public var note: String

    public init(command: String?, note: String) {
        self.command = command
        self.note = note
    }

    public static func build(package: String, os: String, pm: String, isRoot: Bool, hasSudo: Bool) -> RsyncInstallSuggestion {
        let mac = os == "Darwin"
        let install: String? = switch pm {
        case "brew": "brew install \(package)"
        case "apt-get": "apt-get update && apt-get install -y \(package)"
        case "dnf": "dnf install -y \(package)"
        case "yum": "yum install -y \(package)"
        case "zypper": "zypper install -y \(package)"
        case "apk": "apk add \(package)"
        case "pacman": "pacman -S \(package)"
        case "xbps-install": "xbps-install -y \(package)"
        case "pkgin": "pkgin -y install \(package)"
        case "pkg": "pkg install -y \(package)"
        case "port": "port install \(package)"
        case "emerge": "emerge net-misc/\(package)"
        default: nil
        }
        guard let install else {
            return RsyncInstallSuggestion(
                command: nil,
                note: mac
                    ? "Install Homebrew (brew.sh) and run `brew install \(package)`."
                    : "No supported package manager was detected. Install `\(package)` using your system's package manager."
            )
        }
        let needsRoot = pm != "brew"
        if needsRoot, !isRoot, !hasSudo {
            return RsyncInstallSuggestion(
                command: install,
                note: "Run this as root (this account has no sudo), or ask the server administrator to install `\(package)`."
            )
        }
        let prefix = (needsRoot && !isRoot) ? "sudo " : ""
        let fullCommand: String
        if pm == "apt-get", needsRoot, !isRoot {
            fullCommand = "sudo apt-get update && sudo apt-get install -y \(package)"
        } else {
            fullCommand = prefix + install
        }
        return RsyncInstallSuggestion(
            command: fullCommand,
            note: "Run this command in a terminal on the host to install `\(package)`."
        )
    }
}

/// Result of checking a single endpoint's readiness for rsync directory sync.
public struct HostSyncEnvironment: Equatable, Sendable {
    public var target: ConnectionTarget
    public var rsync: RsyncCapabilities?
    public var hasSSH: Bool
    public var directoryExists: Bool
    public var directoryWritable: Bool
    public var resolvedDirectory: String?
    public var error: String?
    public var rsyncInstallSuggestion: RsyncInstallSuggestion?
    public var sshInstallSuggestion: RsyncInstallSuggestion?

    public init(
        target: ConnectionTarget,
        rsync: RsyncCapabilities? = nil,
        hasSSH: Bool = true,
        directoryExists: Bool = false,
        directoryWritable: Bool = false,
        resolvedDirectory: String? = nil,
        error: String? = nil,
        rsyncInstallSuggestion: RsyncInstallSuggestion? = nil,
        sshInstallSuggestion: RsyncInstallSuggestion? = nil
    ) {
        self.target = target
        self.rsync = rsync
        self.hasSSH = hasSSH
        self.directoryExists = directoryExists
        self.directoryWritable = directoryWritable
        self.resolvedDirectory = resolvedDirectory
        self.error = error
        self.rsyncInstallSuggestion = rsyncInstallSuggestion
        self.sshInstallSuggestion = sshInstallSuggestion
    }

    public var isReady: Bool {
        error == nil && rsync != nil && directoryExists
    }
}

/// Combined prerequisite check across all machines involved in a sync profile.
public struct SyncPrerequisiteReport: Equatable, Sendable {
    public var local: HostSyncEnvironment?
    public var source: HostSyncEnvironment
    public var destination: HostSyncEnvironment
    public var directConnectivity: DirectConnectivityResult?

    public init(local: HostSyncEnvironment?, source: HostSyncEnvironment, destination: HostSyncEnvironment,
                directConnectivity: DirectConnectivityResult? = nil) {
        self.local = local
        self.source = source
        self.destination = destination
        self.directConnectivity = directConnectivity
    }

    public var hasBlockingIssues: Bool {
        if let local, local.rsync == nil || local.error != nil { return true }
        if source.rsync == nil || source.error != nil || !source.directoryExists { return true }
        if destination.rsync == nil || destination.error != nil || !destination.directoryExists { return true }
        if let direct = directConnectivity, !direct.reachable { return true }
        return false
    }
}

public struct DirectConnectivityResult: Equatable, Sendable {
    public var reachable: Bool
    public var targetSpec: String
    public var detail: String

    public init(reachable: Bool, targetSpec: String, detail: String) {
        self.reachable = reachable
        self.targetSpec = targetSpec
        self.detail = detail
    }
}

/// Checks local and remote hosts for `rsync`, `ssh`, directory accessibility, and direct connectivity.
public enum RsyncProbe {
    /// Read-only POSIX script that checks rsync, version, ssh, target directory, and package manager.
    public static let remoteProbeScript = #"""
d="$1"
custom="$2"
echo "os=$(uname -s 2>/dev/null)"
echo "uid=$(id -u 2>/dev/null)"
command -v sudo >/dev/null 2>&1 && echo "sudo=1"
for p in brew apt-get dnf yum zypper apk pacman xbps-install pkgin pkg port emerge; do
  if command -v "$p" >/dev/null 2>&1; then echo "pm=$p"; break; fi
done
command -v ssh >/dev/null 2>&1 && echo "ssh=1" || echo "ssh=0"
rbin=""
if [ -n "$custom" ]; then
  case "$custom" in
    *" "*)
      # Multi-word --rsync-path such as "sudo rsync": verify the wrapper exists and probe the trailing binary.
      first_tok="${custom%% *}"
      last_tok="${custom##* }"
      if command -v "$first_tok" >/dev/null 2>&1; then
        if [ -x "$last_tok" ]; then rbin="$last_tok"
        elif command -v "$last_tok" >/dev/null 2>&1; then rbin=$(command -v "$last_tok"); fi
      fi
      ;;
    *)
      if [ -x "$custom" ]; then rbin="$custom"
      elif command -v "$custom" >/dev/null 2>&1; then rbin=$(command -v "$custom"); fi
      ;;
  esac
else
  for cand in /opt/homebrew/bin/rsync /usr/local/bin/rsync; do
    if [ -x "$cand" ]; then rbin="$cand"; break; fi
  done
  if [ -z "$rbin" ] && command -v rsync >/dev/null 2>&1; then
    rbin=$(command -v rsync)
  fi
fi
if [ -n "$rbin" ]; then
  echo "rsync_path=$rbin"
  v=$("$rbin" --version 2>&1 | head -n 1 | tr '\r\n' '  ')
  echo "rsync_version=$v"
fi
if [ -n "$d" ]; then
  case "$d" in
    "~") d="$HOME" ;;
    "~/"*) d="$HOME/${d#\~/}" ;;
  esac
  if [ -d "$d" ]; then
    echo "dir_exists=1"
    [ -w "$d" ] && echo "dir_writable=1" || echo "dir_writable=0"
    resolved=$(cd -- "$d" 2>/dev/null && pwd)
    [ -n "$resolved" ] && echo "dir_resolved=$resolved"
  else
    echo "dir_exists=0"
    echo "dir_writable=0"
  fi
fi
"""#

    /// Parses output of `remoteProbeScript`.
    public static func parseRemoteOutput(_ output: String, target: ConnectionTarget) -> HostSyncEnvironment {
        var fields: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                fields[parts[0]] = parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        let os = fields["os"] ?? ""
        let pm = fields["pm"] ?? ""
        let isRoot = fields["uid"] == "0"
        let hasSudo = fields["sudo"] == "1"
        let hasSSH = fields["ssh"] == "1"
        let dirExists = fields["dir_exists"] == "1"
        let dirWritable = fields["dir_writable"] == "1"
        let resolvedDir = fields["dir_resolved"]

        var caps: RsyncCapabilities?
        if let path = fields["rsync_path"], !path.isEmpty {
            let ver = fields["rsync_version"] ?? ""
            caps = RsyncCapabilities.parse(versionOutput: ver, path: path)
        }

        let rsyncSuggestion = caps == nil
            ? RsyncInstallSuggestion.build(package: "rsync", os: os, pm: pm, isRoot: isRoot, hasSudo: hasSudo)
            : nil
        let sshSuggestion = !hasSSH
            ? RsyncInstallSuggestion.build(package: pm == "apt-get" ? "openssh-client" : "openssh",
                                           os: os, pm: pm, isRoot: isRoot, hasSudo: hasSudo)
            : nil

        return HostSyncEnvironment(
            target: target,
            rsync: caps,
            hasSSH: hasSSH,
            directoryExists: dirExists,
            directoryWritable: dirWritable,
            resolvedDirectory: resolvedDir,
            error: nil,
            rsyncInstallSuggestion: rsyncSuggestion,
            sshInstallSuggestion: sshSuggestion
        )
    }

    /// Detects the best available `rsync` binary on this Mac (preferring Homebrew rsync 3.x over
    /// macOS's built-in rsync unless `preferredPath` is specified).
    public static func checkLocal(preferredPath: String = "", directory: String? = nil) async -> HostSyncEnvironment {
        let localInfo: (foundPath: String?, dirExists: Bool, dirWritable: Bool, resolvedDir: String?, hasBrew: Bool, hasSSH: Bool, trimmed: String) =
            await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                let trimmed = preferredPath.trimmingCharacters(in: .whitespacesAndNewlines)
                var foundPath: String?
                if !trimmed.isEmpty {
                    let expanded = (trimmed as NSString).expandingTildeInPath
                    if fm.isExecutableFile(atPath: expanded) {
                        foundPath = expanded
                    }
                } else {
                    let candidates = ["/opt/homebrew/bin/rsync", "/usr/local/bin/rsync", "/usr/bin/rsync"]
                    foundPath = candidates.first { fm.isExecutableFile(atPath: $0) }
                }

                var dirExists = true
                var dirWritable = true
                var resolvedDir: String?
                if let directory, !directory.isEmpty {
                    let expanded = (directory as NSString).expandingTildeInPath
                    var isDir: ObjCBool = false
                    dirExists = fm.fileExists(atPath: expanded, isDirectory: &isDir) && isDir.boolValue
                    dirWritable = dirExists && fm.isWritableFile(atPath: expanded)
                    if dirExists {
                        resolvedDir = URL(fileURLWithPath: expanded).standardizedFileURL.path
                    }
                }

                let hasBrew = fm.isExecutableFile(atPath: "/opt/homebrew/bin/brew") || fm.isExecutableFile(atPath: "/usr/local/bin/brew")
                let hasSSH = fm.isExecutableFile(atPath: "/usr/bin/ssh")
                return (foundPath, dirExists, dirWritable, resolvedDir, hasBrew, hasSSH, trimmed)
            }.value

        var caps: RsyncCapabilities?
        if let path = localInfo.foundPath {
            let result = await ProcessRunner.run(path, arguments: ["--version"], timeout: 5)
            let verOutput = result.output.isEmpty ? result.errorOutput : result.output
            caps = RsyncCapabilities.parse(versionOutput: verOutput, path: path)
        }

        let suggestion = caps == nil
            ? RsyncInstallSuggestion.build(package: "rsync", os: "Darwin", pm: localInfo.hasBrew ? "brew" : "", isRoot: false, hasSudo: true)
            : nil

        return HostSyncEnvironment(
            target: .local,
            rsync: caps,
            hasSSH: localInfo.hasSSH,
            directoryExists: localInfo.dirExists,
            directoryWritable: localInfo.dirWritable,
            resolvedDirectory: localInfo.resolvedDir,
            error: (!localInfo.trimmed.isEmpty && caps == nil) ? "Custom rsync binary not found or not executable: \(localInfo.trimmed)" : nil,
            rsyncInstallSuggestion: suggestion,
            sshInstallSuggestion: nil
        )
    }

    /// Probes an endpoint (local or remote). Windows hosts and network devices get a clear error.
    public static func checkEndpoint(target: ConnectionTarget, directory: String, customRsyncPath: String,
                                     options: SSHOptions, purpose: String = "files") async -> HostSyncEnvironment {
        if target.isLocal {
            return await checkLocal(preferredPath: customRsyncPath, directory: directory)
        }
        if PlatformCache.shared.isDevice(target.key) {
            return HostSyncEnvironment(
                target: target,
                error: "\(target.displayName) is a network device or limited shell and does not support rsync directory sync."
            )
        }
        if PlatformCache.shared.cached(target.key)?.isWindows == true {
            return HostSyncEnvironment(
                target: target,
                error: "\(target.displayName) runs Windows; rsync directory sync currently requires a POSIX host."
            )
        }
        let executor = RemoteExecutor(target: target, options: options)
        let r = await executor.run(
            RemoteScript(remoteProbeScript, windows: nil),
            arguments: [directory, customRsyncPath.trimmingCharacters(in: .whitespacesAndNewlines)],
            timeout: 20,
            purpose: purpose
        )
        if r.status != 0 {
            let msg = RemoteExecutor.cleanError(r.errorOutput, fallback: "Could not inspect \(target.displayName) (exit \(r.status)).")
            return HostSyncEnvironment(target: target, error: msg)
        }
        var env = parseRemoteOutput(r.output, target: target)
        if !directory.isEmpty, !env.directoryExists {
            env.error = "Directory does not exist on \(target.displayName): \(directory)"
        }
        return env
    }

    /// Resolves `user@hostname` and optional port for a target using local `ssh -G` so Direct
    /// server-to-server rsync knows how the source host should reach the peer.
    public static func resolveDirectDestination(for target: ConnectionTarget, overrideSpec: String,
                                                options: SSHOptions) async -> (hostSpec: String, port: Int?) {
        let trimmed = overrideSpec.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return (trimmed, nil)
        }
        switch target {
        case .local:
            return ("localhost", nil)
        case .adhoc(let user, let host, let port, _, _):
            let h = host.contains(":") ? "[\(host)]" : host
            return ((user.map { "\($0)@" } ?? "") + h, port)
        case .alias(let alias):
            let args = options.resolveArguments(target: .alias(alias))
            let r = await ProcessRunner.run(options.sshBinary, arguments: args, timeout: 10)
            guard r.succeeded else { return (alias, nil) }
            var hostName: String?
            var user: String?
            var port: Int?
            for line in r.output.split(whereSeparator: \.isNewline) {
                let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { continue }
                switch parts[0].lowercased() {
                case "hostname": hostName = parts[1].trimmingCharacters(in: .whitespaces)
                case "user": user = parts[1].trimmingCharacters(in: .whitespaces)
                case "port": port = Int(parts[1].trimmingCharacters(in: .whitespaces))
                default: break
                }
            }
            let h = hostName ?? alias
            let formattedHost = h.contains(":") ? "[\(h)]" : h
            let spec = (user.map { "\($0)@" } ?? "") + formattedHost
            return (spec, port == 22 ? nil : port)
        }
    }

    /// Tests whether `source` can connect to `destination` over SSH (for Direct server-to-server mode).
    public static func testDirectSSH(from source: ConnectionTarget, to destination: ConnectionTarget,
                                     overrideSpec: String, forwardAgent: Bool, extraSSHArgs: String,
                                     options: SSHOptions, purpose: String = "files") async -> DirectConnectivityResult {
        if PlatformCache.shared.isDevice(source.key) || PlatformCache.shared.cached(source.key)?.isWindows == true {
            return DirectConnectivityResult(
                reachable: false,
                targetSpec: destination.displayName,
                detail: "\(source.displayName) does not support Direct SSH server-to-server sync."
            )
        }
        let resolved = await resolveDirectDestination(for: destination, overrideSpec: overrideSpec, options: options)
        var sshArgs = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8"]
        if let port = resolved.port { sshArgs += ["-p", String(port)] }
        let extraTokens = RsyncCommandBuilder.splitShellArguments(extraSSHArgs)
        sshArgs += extraTokens
        sshArgs += ["--", resolved.hostSpec, "true"]
        let testCmd = sshArgs.map(\.shellQuoted).joined(separator: " ")

        let activeChannel: RemoteChannel
        let args: [String]
        if forwardAgent {
            // Forwarded-agent connections must not ride a ControlMaster opened without `-A`.
            var directOpts = options
            directOpts.useControlMaster = false
            directOpts.controlPath = nil
            activeChannel = RemoteChannel(target: source, options: directOpts, purpose: purpose)
            args = directOpts.commonOptions(multiplex: false)
                + ["-T", "-A", "-o", "ConnectTimeout=15"]
                + (activeChannel.quiet ? ["-o", "BatchMode=yes"] : [])
                + directOpts.destination(source)
                + [testCmd]
        } else {
            let remoteChannel = await RemoteChannel.open(source, options: options, purpose: purpose)
            guard case .ready(let channel) = remoteChannel else {
                return DirectConnectivityResult(
                    reachable: false,
                    targetSpec: resolved.hostSpec,
                    detail: "Could not open SSH connection to \(source.displayName)."
                )
            }
            activeChannel = channel
            args = channel.command(testCmd, connectTimeout: 15)
        }
        await activeChannel.began()
        let r = await ProcessRunner.run(options.sshBinary, arguments: args,
                                        environment: activeChannel.processEnvironment,
                                        timeout: 20, waitWhile: activeChannel.questionWait)
        activeChannel.ended(status: r.status, stderr: r.errorOutput, stopped: r.timedOut)
        if r.succeeded {
            return DirectConnectivityResult(
                reachable: true,
                targetSpec: resolved.hostSpec,
                detail: "\(source.displayName) connected to \(resolved.hostSpec) successfully."
            )
        }
        let err = RemoteExecutor.cleanError(r.errorOutput, fallback: "SSH test exited with status \(r.status).")
        return DirectConnectivityResult(
            reachable: false,
            targetSpec: resolved.hostSpec,
            detail: "\(err) — Consider switching Transport to “Via This Mac (Delta Relay)”."
        )
    }

    /// Runs full prerequisite checks for a profile.
    public static func checkProfile(_ profile: DirectorySyncProfile, options: SSHOptions, purpose: String = "files") async -> SyncPrerequisiteReport {
        let needsLocal = !profile.isServerToServer || profile.transport == .viaThisMac
        async let localCheck: HostSyncEnvironment? = needsLocal
            ? checkLocal(preferredPath: profile.options.localRsyncPath,
                         directory: profile.sourceTarget.isLocal ? profile.normalizedSourcePath
                                    : (profile.destinationTarget.isLocal ? profile.normalizedDestinationPath : nil))
            : nil
        async let sourceCheck = checkEndpoint(
            target: profile.sourceTarget,
            directory: profile.normalizedSourcePath,
            customRsyncPath: profile.sourceTarget.isLocal ? profile.options.localRsyncPath : profile.options.sourceRsyncPath,
            options: options,
            purpose: purpose
        )
        async let destCheck = checkEndpoint(
            target: profile.destinationTarget,
            directory: profile.normalizedDestinationPath,
            customRsyncPath: profile.destinationTarget.isLocal ? profile.options.localRsyncPath : profile.options.targetRsyncPath,
            options: options,
            purpose: purpose
        )
        let (local, source, dest) = await (localCheck, sourceCheck, destCheck)
        var directResult: DirectConnectivityResult?
        if profile.isServerToServer, profile.transport == .direct, source.rsync != nil, source.hasSSH, dest.rsync != nil {
            directResult = await testDirectSSH(
                from: profile.sourceTarget,
                to: profile.destinationTarget,
                overrideSpec: profile.options.directTargetOverride,
                forwardAgent: profile.options.directForwardAgent,
                extraSSHArgs: profile.options.directSSHExtraArgs,
                options: options,
                purpose: purpose
            )
        }
        return SyncPrerequisiteReport(local: local, source: source, destination: dest, directConnectivity: directResult)
    }
}
