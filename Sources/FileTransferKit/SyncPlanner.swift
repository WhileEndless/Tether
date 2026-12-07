import Foundation
import TetherCore
import SSHTransport

/// Snapshot of a single directory tree captured right before planning or right after syncing.
public struct SyncManifest: Equatable, Sendable {
    public var directory: String
    public var serverEpoch: Int64
    public var entries: [String: SyncFileFingerprint]

    public init(directory: String, serverEpoch: Int64 = Int64(Date().timeIntervalSince1970),
                entries: [String: SyncFileFingerprint] = [:]) {
        self.directory = directory
        self.serverEpoch = serverEpoch
        self.entries = entries
    }
}

/// Why two endpoints disagree on a relative path.
public enum SyncConflictReason: String, Codable, Equatable, Sendable {
    case bothModified
    case modifiedOnSourceDeletedOnDest
    case deletedOnSourceModifiedOnDest
    case initialMismatch
    case destinationDrifted
    case sourceDrifted
    case typeMismatch

    public var title: String {
        switch self {
        case .bothModified: "Modified on both sides"
        case .modifiedOnSourceDeletedOnDest: "Modified on source, deleted on peer"
        case .deletedOnSourceModifiedOnDest: "Deleted on source, modified on peer"
        case .initialMismatch: "Different on both sides (first sync)"
        case .destinationDrifted: "Peer was modified since last sync"
        case .sourceDrifted: "Source was modified since last sync"
        case .typeMismatch: "Different file types (e.g. file vs folder)"
        }
    }
}

/// Classification of a planned change before user/policy resolution.
public enum SyncChangeKind: Equatable, Sendable {
    case addToDest
    case updateDest
    case deleteOnDest
    case addToSource
    case updateSource
    case deleteOnSource
    case conflict(SyncConflictReason)

    public var isConflict: Bool {
        if case .conflict = self { return true }
        return false
    }

    public var isDeletion: Bool {
        self == .deleteOnDest || self == .deleteOnSource
    }
}

/// Concrete action that will be executed for one item in a `SyncPlan`.
public enum SyncItemAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case copyToDest
    case copyToSource
    case deleteOnDest
    case deleteOnSource
    case keepBoth
    case skip
    case unresolved

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .copyToDest: "Use Source →"
        case .copyToSource: "← Use Peer"
        case .deleteOnDest: "Delete on Peer"
        case .deleteOnSource: "Delete on Source"
        case .keepBoth: "Keep Both"
        case .skip: "Skip"
        case .unresolved: "Choose…"
        }
    }
}

/// One relative path in a `SyncPlan`.
public struct SyncPlanItem: Identifiable, Equatable, Sendable {
    public var id: String { relativePath }
    public var relativePath: String
    public var source: SyncFileFingerprint?
    public var destination: SyncFileFingerprint?
    public var change: SyncChangeKind
    public var action: SyncItemAction
    /// User can uncheck individual non-conflict items in the review sheet.
    public var included: Bool

    public init(relativePath: String, source: SyncFileFingerprint?, destination: SyncFileFingerprint?,
                change: SyncChangeKind, action: SyncItemAction, included: Bool = true) {
        self.relativePath = relativePath
        self.source = source
        self.destination = destination
        self.change = change
        self.action = action
        self.included = included
    }

    public var kind: SyncFileFingerprint.Kind {
        source?.kind ?? destination?.kind ?? .file
    }

    public var effectiveTransferBytes: Int64 {
        guard included else { return 0 }
        switch action {
        case .copyToDest: return source?.kind == .file ? (source?.size ?? 0) : 0
        case .copyToSource: return destination?.kind == .file ? (destination?.size ?? 0) : 0
        case .keepBoth:
            let s = source?.kind == .file ? (source?.size ?? 0) : 0
            let d = destination?.kind == .file ? (destination?.size ?? 0) : 0
            return s + d
        case .deleteOnDest, .deleteOnSource, .skip, .unresolved: return 0
        }
    }
}

/// Complete dry-run / execution plan produced by `SyncPlanner`.
public struct SyncPlan: Equatable, Sendable {
    public var profileID: UUID
    public var generatedAt: Date
    public var sourceDirectory: String
    public var destinationDirectory: String
    /// `sourceEpoch - destinationEpoch`, used only to adjust `newerWins` comparisons.
    public var clockOffsetSeconds: Int64
    public var items: [SyncPlanItem]

    public init(profileID: UUID, generatedAt: Date = Date(), sourceDirectory: String,
                destinationDirectory: String, clockOffsetSeconds: Int64 = 0, items: [SyncPlanItem]) {
        self.profileID = profileID
        self.generatedAt = generatedAt
        self.sourceDirectory = sourceDirectory
        self.destinationDirectory = destinationDirectory
        self.clockOffsetSeconds = clockOffsetSeconds
        self.items = items
    }

    public var conflicts: [SyncPlanItem] { items.filter { $0.change.isConflict } }
    public var unresolvedConflicts: [SyncPlanItem] { items.filter { $0.included && $0.action == .unresolved } }
    public var activeItems: [SyncPlanItem] { items.filter { $0.included && $0.action != .skip } }
    public var toDestCount: Int { activeItems.filter { $0.action == .copyToDest }.count }
    public var toSourceCount: Int { activeItems.filter { $0.action == .copyToSource }.count }
    public var keepBothCount: Int { activeItems.filter { $0.action == .keepBoth }.count }
    public var deleteCount: Int { activeItems.filter { $0.action == .deleteOnDest || $0.action == .deleteOnSource }.count }
    public var totalTransferBytes: Int64 { items.reduce(0) { $0 + $1.effectiveTransferBytes } }
    public var hasChanges: Bool { !activeItems.isEmpty }

    public var summaryText: String {
        if items.isEmpty { return "Directories are in sync" }
        var parts: [String] = []
        let c = conflicts.count
        if c > 0 { parts.append("\(c) conflict\(c == 1 ? "" : "s")") }
        let up = toDestCount
        if up > 0 { parts.append("\(up) → peer") }
        let down = toSourceCount
        if down > 0 { parts.append("\(down) ← peer") }
        let kb = keepBothCount
        if kb > 0 { parts.append("\(kb) keep both") }
        let del = deleteCount
        if del > 0 { parts.append("\(del) delete\(del == 1 ? "" : "s")") }
        return parts.isEmpty ? "No changes selected" : parts.joined(separator: " · ")
    }
}

/// Evaluates rsync-style exclude/include rules and size bounds against relative paths.
public struct SyncPathFilter: Sendable {
    public var excludes: [String]
    public var includes: [String]
    public var minBytes: Int64?
    public var maxBytes: Int64?

    public init(options: SyncOptions) {
        var ex = options.excludePatterns.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if options.backupOverwritten {
            let b = options.backupDirName.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            if !b.isEmpty && !ex.contains(b) && !ex.contains(b + "/") {
                ex.append(b + "/")
            }
        }
        self.excludes = ex
        self.includes = options.includePatterns.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        self.minBytes = Self.parseByteSize(options.minFileSize)
        self.maxBytes = Self.parseByteSize(options.maxFileSize)
    }

    public func shouldInclude(relativePath: String, kind: SyncFileFingerprint.Kind, size: Int64) -> Bool {
        if kind == .file {
            if let minBytes, size < minBytes { return false }
            if let maxBytes, size > maxBytes { return false }
        }
        // Include patterns take precedence over exclude patterns (same order as rsync `--include` before `--exclude`).
        for inc in includes {
            if Self.matches(pattern: inc, path: relativePath, isDirectory: kind == .directory) {
                return true
            }
        }
        for exc in excludes {
            if Self.matches(pattern: exc, path: relativePath, isDirectory: kind == .directory) {
                return false
            }
        }
        return true
    }

    /// Simple directory names that can be pruned during `find` traversal (only when no `includes`
    /// could re-include something inside them).
    public var prunableDirectoryNames: [String] {
        guard includes.isEmpty else { return [] }
        var names: [String] = []
        for p in excludes {
            let clean = p.hasSuffix("/") ? String(p.dropLast()) : p
            guard !clean.isEmpty, !clean.contains("/"), !clean.contains("*"), !clean.contains("?"), !clean.contains("[") else { continue }
            names.append(clean)
        }
        return names
    }

    /// Matches an rsync-style pattern against a relative path (without leading slash).
    public static func matches(pattern rawPattern: String, path: String, isDirectory: Bool) -> Bool {
        var pattern = rawPattern
        let dirOnly = pattern.hasSuffix("/")
        if dirOnly { pattern.removeLast() }
        let anchored = pattern.hasPrefix("/")
        if anchored { pattern.removeFirst() }
        guard !pattern.isEmpty else { return false }

        let components = path.split(separator: "/").map(String.init)
        if dirOnly {
            // Matches the directory itself or any descendant inside a matching directory.
            if anchored {
                if isDirectory && globMatches(pattern: pattern, text: path) { return true }
                // Check every ancestor prefix
                var prefix = ""
                for i in 0..<(components.count - (isDirectory ? 0 : 1)) {
                    prefix = prefix.isEmpty ? components[i] : prefix + "/" + components[i]
                    if globMatches(pattern: pattern, text: prefix) { return true }
                }
                return false
            } else if !pattern.contains("/") {
                let limit = isDirectory ? components.count : max(0, components.count - 1)
                for i in 0..<limit where globMatches(pattern: pattern, text: components[i]) { return true }
                return false
            } else {
                // Multi-segment unanchored directory pattern
                for start in 0..<components.count {
                    let maxEnd = isDirectory ? components.count : max(start, components.count - 1)
                    var sub = ""
                    for end in start..<maxEnd {
                        sub = sub.isEmpty ? components[end] : sub + "/" + components[end]
                        if globMatches(pattern: pattern, text: sub) { return true }
                    }
                }
                return false
            }
        }

        if anchored || pattern.contains("/") {
            if globMatches(pattern: pattern, text: path) { return true }
            // Also exclude descendants if an ancestor directory matches the pattern.
            var prefix = ""
            for i in 0..<max(0, components.count - 1) {
                prefix = prefix.isEmpty ? components[i] : prefix + "/" + components[i]
                if globMatches(pattern: pattern, text: prefix) { return true }
            }
            return false
        }

        // Unanchored single-segment pattern: matches filename or any ancestor folder component.
        for comp in components where globMatches(pattern: pattern, text: comp) { return true }
        return false
    }

    private static func globMatches(pattern: String, text: String) -> Bool {
        if !pattern.contains("**") {
            return fnmatch(pattern, text, FNM_PATHNAME) == 0
        }
        var regex = "^"
        var i = pattern.startIndex
        while i < pattern.endIndex {
            let ch = pattern[i]
            if ch == "*" {
                let next = pattern.index(after: i)
                if next < pattern.endIndex && pattern[next] == "*" {
                    let afterStars = pattern.index(after: next)
                    if afterStars < pattern.endIndex && pattern[afterStars] == "/" {
                        regex += "(?:.*/)?"
                        i = pattern.index(after: afterStars)
                    } else {
                        regex += ".*"
                        i = afterStars
                    }
                    continue
                }
                regex += "[^/]*"
            } else if ch == "?" {
                regex += "[^/]"
            } else if ch == "[" {
                if let close = pattern[pattern.index(after: i)...].firstIndex(of: "]") {
                    regex += String(pattern[i...close])
                    i = pattern.index(after: close)
                    continue
                }
                regex += "\\["
            } else {
                regex += NSRegularExpression.escapedPattern(for: String(ch))
            }
            i = pattern.index(after: i)
        }
        regex += "$"
        return text.range(of: regex, options: .regularExpression) != nil
    }

    /// Parses rsync size notation such as `500`, `500B`, `10K`, `10KB`, `25M`, `25MB`, `1G`, `1GB`.
    public static func parseByteSize(_ raw: String) -> Int64? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !s.isEmpty else { return nil }
        if s.hasSuffix("B") {
            s.removeLast()
            guard !s.isEmpty else { return nil }
        }
        let suffix = s.last
        let multiplier: Double
        let numberPart: Substring
        switch suffix {
        case "K": multiplier = 1024; numberPart = s.dropLast()
        case "M": multiplier = 1024 * 1024; numberPart = s.dropLast()
        case "G": multiplier = 1024 * 1024 * 1024; numberPart = s.dropLast()
        case "T": multiplier = 1024 * 1024 * 1024 * 1024; numberPart = s.dropLast()
        default: multiplier = 1; numberPart = Substring(s)
        }
        guard !numberPart.isEmpty, let val = Double(numberPart), val.isFinite, val >= 0 else { return nil }
        let scaled = val * multiplier
        guard scaled.isFinite else { return nil }
        if scaled >= Double(Int64.max) { return Int64.max }
        return Int64(scaled)
    }
}

/// Scans directory trees over SSH/local and computes 3-way sync plans with conflict detection.
public enum SyncPlanner {
    /// Portable POSIX script that prints `@@EPOCH`, `@@DIR`, and tab-separated entries:
    /// `<kind>\t<size>\t<mtime>\t<checksum>\t<linkTarget>\t<relPath>`
    public static let manifestScript = #"""
export LC_ALL=C
d="$1"; use_hash="$2"; shift 2
case "$d" in
  "~") d="$HOME" ;;
  "~/"*) d="$HOME/${d#\~/}" ;;
esac
[ -d "$d" ] || { echo "Directory not found: $d" >&2; exit 1; }
cd -- "$d" 2>/dev/null || { echo "Cannot open directory: $d" >&2; exit 1; }
echo "@@EPOCH $(date +%s)"
echo "@@DIR $(pwd)"
echo "@@END_HEADER"
T=$(printf '\t')
US=$(printf '\037')

hash_cmd=""
if [ "$use_hash" = "1" ]; then
  if command -v sha256sum >/dev/null 2>&1; then hash_cmd="sha256sum"
  elif command -v shasum >/dev/null 2>&1; then hash_cmd="shasum -a 256"
  elif command -v md5sum >/dev/null 2>&1; then hash_cmd="md5sum"
  fi
fi

# Build optional prune expression for simple excluded directory names.
prune=""
if [ "$#" -gt 0 ]; then
  prune="("
  first=1
  for name in "$@"; do
    if [ "$first" = "1" ]; then first=0; else prune="$prune -o"; fi
    # Safe literal check only (caller passes simple names without metacharacters).
    prune="$prune -name $name"
  done
  prune="$prune ) -type d -prune -o"
fi

emit_list() {
  if find . -maxdepth 0 -printf '' >/dev/null 2>&1; then
    if [ -n "$prune" ]; then
      # shellcheck disable=SC2086
      find . -mindepth 1 $prune -printf '%y\t%s\t%T@\t%l\t%P\n' 2>/dev/null
    else
      find . -mindepth 1 -printf '%y\t%s\t%T@\t%l\t%P\n' 2>/dev/null
    fi
  elif stat -c %s . >/dev/null 2>&1; then
    if [ -n "$prune" ]; then
      # shellcheck disable=SC2086
      find . -mindepth 1 $prune -exec stat -c "%F${T}%s${T}%Y${T}${T}%n" -- {} + 2>/dev/null
    else
      find . -mindepth 1 -exec stat -c "%F${T}%s${T}%Y${T}${T}%n" -- {} + 2>/dev/null
    fi
  else
    if [ -n "$prune" ]; then
      # shellcheck disable=SC2086
      find . -mindepth 1 $prune -exec stat -f "%HT${T}%z${T}%m${T}%Y${T}%N" {} + 2>/dev/null
    else
      find . -mindepth 1 -exec stat -f "%HT${T}%z${T}%m${T}%Y${T}%N" {} + 2>/dev/null
    fi
  fi
}

if [ -z "$hash_cmd" ]; then
  emit_list | awk -F '\t' 'BEGIN{OFS="\t"} NF>=5 {print $1,$2,$3,"",$4,$5}'
else
  # Re-delimit with ASCII Unit Separator (0x1f), a non-IFS-whitespace char so POSIX `read`
  # never collapses empty link-target fields between adjacent delimiters.
  emit_list | awk -F '\t' 'BEGIN{OFS="\037"} NF>=5 {print $1,$2,$3,$4,$5}' | while IFS="$US" read -r k sz mt lnk p; do
    p="${p#./}"
    h=""
    case "$k" in
      f|regular*|Regular*)
        if [ -f "$p" ] && [ ! -L "$p" ]; then
          h=$($hash_cmd -- "$p" 2>/dev/null | awk '{print $1}')
        fi
        ;;
    esac
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$k" "$sz" "$mt" "$h" "$lnk" "$p"
  done
fi
"""#

    /// Validates that a relative path stays strictly inside its sync root and contains no control characters.
    public static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasSuffix("/") else { return false }
        if path.contains("\0") || path.contains("\n") || path.contains("\r") { return false }
        let comps = path.split(separator: "/", omittingEmptySubsequences: false)
        for c in comps {
            if c.isEmpty || c == "." || c == ".." { return false }
        }
        return true
    }

    /// Scans a host's directory and returns a filtered `SyncManifest`.
    public static func scan(target: ConnectionTarget, directory: String, options: SyncOptions,
                            sshOptions: SSHOptions, purpose: String = "files", stopOnCancel: Bool = true) async throws -> SyncManifest {
        let filter = SyncPathFilter(options: options)
        let prunes = filter.prunableDirectoryNames.filter { name in
            // Only pass strictly safe single-token names to find's shell-split prune clause.
            name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-")).contains($0) }
        }
        let executor = RemoteExecutor(target: target, options: sshOptions)
        let args = [directory, options.compareMode == .checksum ? "1" : "0"] + prunes
        let text = try await executor.output(
            RemoteScript(manifestScript, windows: nil),
            arguments: args,
            timeout: options.compareMode == .checksum ? 600 : 120,
            purpose: purpose,
            stopOnCancel: stopOnCancel
        )
        return parseManifest(text, filter: filter)
    }

    public static func parseManifest(_ text: String, filter: SyncPathFilter? = nil) -> SyncManifest {
        var dir = ""
        var epoch = Int64(Date().timeIntervalSince1970)
        var entries: [String: SyncFileFingerprint] = [:]
        var headerEnded = false
        var sawEpoch = false
        var sawDir = false

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            if !headerEnded {
                if line == "@@END_HEADER" {
                    headerEnded = true
                    continue
                }
                if !sawEpoch && line.hasPrefix("@@EPOCH ") {
                    epoch = Int64(line.dropFirst(8).trimmingCharacters(in: .whitespaces)) ?? epoch
                    sawEpoch = true
                    continue
                }
                if !sawDir && line.hasPrefix("@@DIR ") {
                    dir = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                    sawDir = true
                    continue
                }
            }
            let fields = line.split(separator: "\t", maxSplits: 5, omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 6 else { continue }
            headerEnded = true
            var rel = fields[5]
            while rel.hasPrefix("./") { rel.removeFirst(2) }
            guard isSafeRelativePath(rel) else { continue }

            let kind: SyncFileFingerprint.Kind
            switch fields[0].lowercased() {
            case "d", "directory": kind = .directory
            case "f", "regular file", "regular empty file": kind = .file
            case "l", "symbolic link": kind = .symlink
            default: continue
            }
            let size = Int64(fields[1]) ?? 0
            // GNU find `%T@` prints fractional seconds like `1700000000.123456`; truncate to integer seconds.
            let mtime = Int64(Double(fields[2]) ?? 0)
            let checksum = fields[3].isEmpty ? nil : fields[3]
            let linkTarget = fields[4].isEmpty ? nil : fields[4]

            if let filter, !filter.shouldInclude(relativePath: rel, kind: kind, size: size) {
                continue
            }
            entries[rel] = SyncFileFingerprint(kind: kind, size: size, mtime: mtime, linkTarget: linkTarget, checksum: checksum)
        }
        return SyncManifest(directory: dir, serverEpoch: epoch, entries: entries)
    }

    /// Computes a deterministic sync plan by comparing `source`, `destination`, and optional 3-way `baseline`.
    public static func plan(
        profile: DirectorySyncProfile,
        source: SyncManifest,
        destination: SyncManifest,
        baseline: SyncBaselineSnapshot?
    ) -> SyncPlan {
        let compareMode = profile.options.compareMode
        let clockOffset = source.serverEpoch - destination.serverEpoch
        let allPaths = Set(source.entries.keys).union(destination.entries.keys).sorted()
        var items: [SyncPlanItem] = []

        for path in allPaths {
            let src = source.entries[path]
            let dst = destination.entries[path]
            let base = baseline?.entries[path]

            // Directories: only create missing directories or remove empty/deleted directories;
            // never flag mtime differences between two directories as conflicts.
            if let s = src, let d = dst, s.kind == .directory, d.kind == .directory {
                continue
            }

            switch profile.direction {
            case .push:
                if let item = planOneWay(path: path, author: src, replica: dst,
                                         baseAuthor: base?.source, baseReplica: base?.destination,
                                         authorIsSource: true, profile: profile,
                                         compareMode: compareMode, clockOffset: clockOffset) {
                    items.append(item)
                }
            case .pull:
                if let item = planOneWay(path: path, author: dst, replica: src,
                                         baseAuthor: base?.destination, baseReplica: base?.source,
                                         authorIsSource: false, profile: profile,
                                         compareMode: compareMode, clockOffset: clockOffset) {
                    items.append(item)
                }
            case .bidirectional:
                if let item = planBidirectional(path: path, src: src, dst: dst, base: base,
                                                profile: profile, compareMode: compareMode,
                                                clockOffset: clockOffset) {
                    items.append(item)
                }
            }
        }

        // Conflicts first, then alphabetical by path.
        items.sort { a, b in
            if a.change.isConflict != b.change.isConflict { return a.change.isConflict }
            return a.relativePath.localizedStandardCompare(b.relativePath) == .orderedAscending
        }

        return SyncPlan(
            profileID: profile.id,
            sourceDirectory: source.directory.isEmpty ? profile.normalizedSourcePath : source.directory,
            destinationDirectory: destination.directory.isEmpty ? profile.normalizedDestinationPath : destination.directory,
            clockOffsetSeconds: clockOffset,
            items: items
        )
    }

    private static func planOneWay(
        path: String,
        author: SyncFileFingerprint?,
        replica: SyncFileFingerprint?,
        baseAuthor: SyncFileFingerprint?,
        baseReplica: SyncFileFingerprint?,
        authorIsSource: Bool,
        profile: DirectorySyncProfile,
        compareMode: SyncCompareMode,
        clockOffset: Int64
    ) -> SyncPlanItem? {
        let src = authorIsSource ? author : replica
        let dst = authorIsSource ? replica : author
        let copyAction: SyncItemAction = authorIsSource ? .copyToDest : .copyToSource
        let deleteReplicaAction: SyncItemAction = authorIsSource ? .deleteOnDest : .deleteOnSource

        switch (author, replica) {
        case (_?, nil):
            let change: SyncChangeKind = authorIsSource ? .addToDest : .addToSource
            return SyncPlanItem(relativePath: path, source: src, destination: dst, change: change, action: copyAction)

        case (nil, let r?):
            guard profile.options.deletionMode == .propagate else { return nil }
            let replicaDrifted = baseReplica.map { !fingerprintsEqual(r, $0, mode: compareMode) } ?? true
            let preferredAuthor = (authorIsSource && profile.conflictPolicy == .preferSource)
                || (!authorIsSource && profile.conflictPolicy == .preferTarget)
            if replicaDrifted && !preferredAuthor {
                let reason: SyncConflictReason = authorIsSource ? .destinationDrifted : .sourceDrifted
                let action = resolveConflict(reason: reason, src: src, dst: dst, policy: profile.conflictPolicy,
                                             clockOffset: clockOffset, preferAuthorFallback: deleteReplicaAction)
                return SyncPlanItem(relativePath: path, source: src, destination: dst, change: .conflict(reason), action: action)
            }
            let change: SyncChangeKind = authorIsSource ? .deleteOnDest : .deleteOnSource
            return SyncPlanItem(relativePath: path, source: src, destination: dst, change: change, action: deleteReplicaAction)

        case (let a?, let r?):
            if a.kind != r.kind {
                let action = resolveConflict(reason: .typeMismatch, src: src, dst: dst, policy: profile.conflictPolicy,
                                             clockOffset: clockOffset, preferAuthorFallback: copyAction)
                return SyncPlanItem(relativePath: path, source: src, destination: dst, change: .conflict(.typeMismatch), action: action)
            }
            if fingerprintsEqual(a, r, mode: compareMode, clockOffset: authorIsSource ? clockOffset : -clockOffset, crossHost: true) {
                return nil
            }
            let authorChanged = baseAuthor.map { !fingerprintsEqual(a, $0, mode: compareMode) } ?? true
            let replicaChanged = baseReplica.map { !fingerprintsEqual(r, $0, mode: compareMode) } ?? true
            if baseAuthor != nil && baseReplica != nil && !authorChanged && !replicaChanged {
                return nil
            }
            let preferredAuthor = (authorIsSource && profile.conflictPolicy == .preferSource)
                || (!authorIsSource && profile.conflictPolicy == .preferTarget)

            // If we have a baseline and the replica was untouched, this is a clean one-way update.
            if baseReplica != nil && !replicaChanged && authorChanged {
                let change: SyncChangeKind = authorIsSource ? .updateDest : .updateSource
                return SyncPlanItem(relativePath: path, source: src, destination: dst, change: change, action: copyAction)
            }
            if preferredAuthor {
                let change: SyncChangeKind = authorIsSource ? .updateDest : .updateSource
                return SyncPlanItem(relativePath: path, source: src, destination: dst, change: change, action: copyAction)
            }
            let reason: SyncConflictReason = baseReplica == nil ? .initialMismatch
                : (authorIsSource ? .destinationDrifted : .sourceDrifted)
            let action = resolveConflict(reason: reason, src: src, dst: dst, policy: profile.conflictPolicy,
                                         clockOffset: clockOffset, preferAuthorFallback: copyAction)
            return SyncPlanItem(relativePath: path, source: src, destination: dst, change: .conflict(reason), action: action)

        case (nil, nil):
            return nil
        }
    }

    private static func planBidirectional(
        path: String,
        src: SyncFileFingerprint?,
        dst: SyncFileFingerprint?,
        base: SyncBaselineEntry?,
        profile: DirectorySyncProfile,
        compareMode: SyncCompareMode,
        clockOffset: Int64
    ) -> SyncPlanItem? {
        switch (src, dst) {
        case (let s?, let d?):
            if s.kind != d.kind {
                let action = resolveConflict(reason: .typeMismatch, src: s, dst: d, policy: profile.conflictPolicy,
                                             clockOffset: clockOffset)
                return SyncPlanItem(relativePath: path, source: s, destination: d, change: .conflict(.typeMismatch), action: action)
            }
            if let base {
                let srcChanged = !fingerprintsEqual(s, base.source, mode: compareMode)
                let dstChanged = !fingerprintsEqual(d, base.destination, mode: compareMode)
                if !srcChanged && !dstChanged { return nil }
                if srcChanged && !dstChanged {
                    return SyncPlanItem(relativePath: path, source: s, destination: d, change: .updateDest, action: .copyToDest)
                }
                if !srcChanged && dstChanged {
                    return SyncPlanItem(relativePath: path, source: s, destination: d, change: .updateSource, action: .copyToSource)
                }
                // Both sides changed since last baseline — if they now match identically, no conflict!
                if fingerprintsEqual(s, d, mode: compareMode, clockOffset: clockOffset, crossHost: true) {
                    return nil
                }
                let action = resolveConflict(reason: .bothModified, src: s, dst: d, policy: profile.conflictPolicy,
                                             clockOffset: clockOffset)
                return SyncPlanItem(relativePath: path, source: s, destination: d, change: .conflict(.bothModified), action: action)
            } else {
                // First sync (no baseline): identical files need no action; differing files are conflicts.
                if fingerprintsEqual(s, d, mode: compareMode, clockOffset: clockOffset, crossHost: true) {
                    return nil
                }
                let action = resolveConflict(reason: .initialMismatch, src: s, dst: d, policy: profile.conflictPolicy,
                                             clockOffset: clockOffset)
                return SyncPlanItem(relativePath: path, source: s, destination: d, change: .conflict(.initialMismatch), action: action)
            }

        case (let s?, nil):
            if let base {
                let srcChanged = !fingerprintsEqual(s, base.source, mode: compareMode)
                if srcChanged {
                    let action = resolveConflict(reason: .modifiedOnSourceDeletedOnDest, src: s, dst: nil,
                                                 policy: profile.conflictPolicy, clockOffset: clockOffset)
                    return SyncPlanItem(relativePath: path, source: s, destination: nil,
                                        change: .conflict(.modifiedOnSourceDeletedOnDest), action: action)
                }
                if profile.options.deletionMode == .propagate {
                    return SyncPlanItem(relativePath: path, source: s, destination: nil,
                                        change: .deleteOnSource, action: .deleteOnSource)
                }
                // Additive mode (`deletionMode == .none`): restore to peer without deleting on source.
                return SyncPlanItem(relativePath: path, source: s, destination: nil,
                                    change: .addToDest, action: .copyToDest)
            } else {
                return SyncPlanItem(relativePath: path, source: s, destination: nil,
                                    change: .addToDest, action: .copyToDest)
            }

        case (nil, let d?):
            if let base {
                let dstChanged = !fingerprintsEqual(d, base.destination, mode: compareMode)
                if dstChanged {
                    let action = resolveConflict(reason: .deletedOnSourceModifiedOnDest, src: nil, dst: d,
                                                 policy: profile.conflictPolicy, clockOffset: clockOffset)
                    return SyncPlanItem(relativePath: path, source: nil, destination: d,
                                        change: .conflict(.deletedOnSourceModifiedOnDest), action: action)
                }
                if profile.options.deletionMode == .propagate {
                    return SyncPlanItem(relativePath: path, source: nil, destination: d,
                                        change: .deleteOnDest, action: .deleteOnDest)
                }
                return SyncPlanItem(relativePath: path, source: nil, destination: d,
                                    change: .addToSource, action: .copyToSource)
            } else {
                return SyncPlanItem(relativePath: path, source: nil, destination: d,
                                    change: .addToSource, action: .copyToSource)
            }

        case (nil, nil):
            return nil
        }
    }

    /// Maps a conflict + policy to its concrete resolution action.
    public static func resolveConflict(
        reason: SyncConflictReason,
        src: SyncFileFingerprint?,
        dst: SyncFileFingerprint?,
        policy: SyncConflictPolicy,
        clockOffset: Int64,
        preferAuthorFallback: SyncItemAction? = nil
    ) -> SyncItemAction {
        switch policy {
        case .ask:
            return .unresolved
        case .skip:
            return .skip
        case .preferSource:
            if src != nil { return .copyToDest }
            return .deleteOnDest
        case .preferTarget:
            if dst != nil { return .copyToSource }
            return .deleteOnSource
        case .keepBoth:
            if src != nil && dst != nil { return .keepBoth }
            // Modified on one side, deleted on the other: keeping the surviving copy preserves data.
            if src != nil { return .copyToDest }
            if dst != nil { return .copyToSource }
            return .skip
        case .newerWins:
            if let s = src, let d = dst {
                let adjustedSourceTime = s.mtime - clockOffset
                if adjustedSourceTime > d.mtime { return .copyToDest }
                if d.mtime > adjustedSourceTime { return .copyToSource }
                // Exact tie: never silently discard either side.
                return preferAuthorFallback ?? .keepBoth
            }
            // One side deleted, the other modified: prefer the surviving modified side.
            if src != nil { return .copyToDest }
            if dst != nil { return .copyToSource }
            return .skip
        }
    }

    /// Compares two fingerprints according to `mode`. When `crossHost == true`, adjusts timestamps
    /// by `clockOffset` (source - dest) with a 1-second tolerance for filesystem mtime granularity.
    public static func fingerprintsEqual(
        _ a: SyncFileFingerprint,
        _ b: SyncFileFingerprint,
        mode: SyncCompareMode,
        clockOffset: Int64 = 0,
        crossHost: Bool = false
    ) -> Bool {
        guard a.kind == b.kind else { return false }
        switch a.kind {
        case .directory:
            return true
        case .symlink:
            return a.linkTarget == b.linkTarget
        case .file:
            if a.size != b.size { return false }
            switch mode {
            case .sizeOnly:
                return true
            case .checksum:
                if let ha = a.checksum, let hb = b.checksum { return ha == hb }
                return a.size == b.size && abs((a.mtime - (crossHost ? clockOffset : 0)) - b.mtime) <= (crossHost ? 2 : 0)
            case .sizeAndTime:
                let diff = abs((a.mtime - (crossHost ? clockOffset : 0)) - b.mtime)
                return diff <= (crossHost ? 2 : 0)
            }
        }
    }

    /// Generates a safe conflict-copy relative path, e.g. `dir/app.conflict-prod-20261207-003500.conf`.
    public static func conflictCopyPath(for relativePath: String, hostLabel: String, timestamp: String) -> String {
        let safeHost = hostLabel.unicodeScalars.map {
            CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_")).contains($0) ? Character($0) : "-"
        }
        let hostTag = String(safeHost).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let tag = hostTag.isEmpty ? "host" : hostTag

        let ns = relativePath as NSString
        let dir = ns.deletingLastPathComponent
        let file = ns.lastPathComponent
        let base: String
        let ext: String
        if file.hasPrefix(".") {
            let tail = String(file.dropFirst())
            if let dot = tail.lastIndex(of: "."), dot != tail.startIndex {
                base = "." + String(tail[..<dot])
                ext = String(tail[dot...])
            } else {
                base = file
                ext = ""
            }
        } else if let dot = file.lastIndex(of: "."), dot != file.startIndex {
            base = String(file[..<dot])
            ext = String(file[dot...])
        } else {
            base = file
            ext = ""
        }
        let renamed = "\(base).conflict-\(tag)-\(timestamp)\(ext)"
        return dir.isEmpty ? renamed : dir + "/" + renamed
    }

    /// Builds a fresh 3-way baseline snapshot from both post-sync manifests.
    /// Paths in `excludedPaths` (skipped conflicts or unchecked items) carry forward their entry
    /// from `previous` instead of recording divergent files as synced.
    public static func buildBaseline(
        profileID: UUID,
        source: SyncManifest,
        destination: SyncManifest,
        previous: SyncBaselineSnapshot? = nil,
        excludedPaths: Set<String> = []
    ) -> SyncBaselineSnapshot {
        var entries: [String: SyncBaselineEntry] = [:]
        for (path, s) in source.entries {
            if excludedPaths.contains(path) {
                if let prev = previous?.entries[path] {
                    entries[path] = prev
                }
                continue
            }
            if let d = destination.entries[path], s.kind == d.kind {
                entries[path] = SyncBaselineEntry(source: s, destination: d)
            }
        }
        return SyncBaselineSnapshot(profileID: profileID, updatedAt: Date(), entries: entries)
    }
}
