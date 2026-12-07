import Foundation
import Observation
import TetherCore
import SSHTransport

/// Lightweight drift status shown as a badge in the File Browser and Host Settings.
public struct SyncDriftStatus: Equatable, Sendable {
    public var checkedAt: Date
    public var changeCount: Int
    public var conflictCount: Int
    public var summary: String
    public var error: String?

    public init(checkedAt: Date = Date(), changeCount: Int, conflictCount: Int, summary: String, error: String? = nil) {
        self.checkedAt = checkedAt
        self.changeCount = changeCount
        self.conflictCount = conflictCount
        self.summary = summary
        self.error = error
    }
}

/// Live state of a single sync preview or execution run.
@MainActor
@Observable
public final class SyncRun: Identifiable {
    public enum Phase: Equatable {
        case checking
        case scanning
        case reviewing
        case syncing(step: String)
        case completed(summary: String)
        case failed(String)
        case cancelled
    }

    public let id = UUID()
    public let profileID: UUID
    public var phase: Phase = .checking
    public var prerequisites: SyncPrerequisiteReport?
    public var plan: SyncPlan?
    public var progress: Double = 0
    public var currentFile: String = ""
    public var speedText: String = ""
    public var logLines: [String] = []
    public let startedAt = Date()
    public var finishedAt: Date?

    @ObservationIgnored private static let maxLogLines = 2000

    public init(profileID: UUID) {
        self.profileID = profileID
    }

    public var isActive: Bool {
        switch phase {
        case .checking, .scanning, .syncing: true
        default: false
        }
    }

    public var isFinished: Bool {
        switch phase {
        case .completed, .failed, .cancelled: true
        default: false
        }
    }

    public func appendLog(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty else { return }
        if logLines.count >= Self.maxLogLines {
            logLines.removeFirst(logLines.count - Self.maxLogLines + 1)
        }
        logLines.append(trimmed)
    }
}

/// Orchestrates directory sync prerequisite checks, 3-way dry-run planning, conflict resolution,
/// rsync execution (local↔remote, delta relay via this Mac, and direct server-to-server),
/// baseline persistence, and optional periodic checks / auto-sync.
@MainActor
@Observable
public final class SyncManager {
    /// Most recent (or currently active) run per profile ID.
    public private(set) var runs: [UUID: SyncRun] = [:]
    /// Latest drift check status per profile ID (for badges).
    public private(set) var drift: [UUID: SyncDriftStatus] = [:]

    @ObservationIgnored private let optionsProvider: () -> SSHOptions
    @ObservationIgnored private let stateDirectory: URL
    @ObservationIgnored private let stagingBaseDirectory: URL
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeProcesses: [UUID: Process] = [:]
    @ObservationIgnored private var schedulerTask: Task<Void, Never>?
    @ObservationIgnored private var profilesProvider: () -> [DirectorySyncProfile] = { [] }
    @ObservationIgnored private var lastScheduledAttempt: [UUID: Date] = [:]
    @ObservationIgnored nonisolated(unsafe) private var quitObserver: NSObjectProtocol?

    /// Invoked when a profile finishes syncing so the app can persist `lastSyncedAt` / `lastSummary`
    /// and invalidate open file browsers on both endpoints.
    @ObservationIgnored public var onSyncFinished: ((_ profile: DirectorySyncProfile, _ summary: String, _ failed: Bool) -> Void)?
    /// Invoked when periodic auto-sync detects unresolved conflicts under `.ask` policy.
    @ObservationIgnored public var onAutoSyncConflicts: ((_ profile: DirectorySyncProfile, _ conflictCount: Int) -> Void)?
    /// Tells the scheduler whether the Mac is asleep (skips ticks while asleep).
    @ObservationIgnored public var isAsleep: () -> Bool = { false }

    public init(
        options: @escaping () -> SSHOptions,
        stateDirectory: URL = AppPaths.syncStateDirectory,
        stagingDirectory: URL = AppPaths.syncStagingDirectory
    ) {
        self.optionsProvider = options
        self.stateDirectory = stateDirectory
        self.stagingBaseDirectory = stagingDirectory
        quitObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("NSApplicationWillTerminateNotification"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancelAll() }
        }
    }

    deinit {
        if let quitObserver { NotificationCenter.default.removeObserver(quitObserver) }
    }

    public func isRunning(_ profileID: UUID) -> Bool {
        runs[profileID]?.isActive == true
    }

    public func run(for profileID: UUID) -> SyncRun? {
        runs[profileID]
    }

    // MARK: Public Entry Points

    /// Starts a preview (check prerequisites + scan + 3-way plan). If `autoApplyIfClean` is true
    /// and there are no unresolved conflicts (and no blocking prerequisite errors), applies at once.
    @discardableResult
    public func start(profile: DirectorySyncProfile, previewOnly: Bool = false, autoApplyIfClean: Bool = false) -> SyncRun {
        cancel(profileID: profile.id)
        let run = SyncRun(profileID: profile.id)
        runs[profile.id] = run
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.prepareAndOptionallyExecute(profile: profile, run: run,
                                                   previewOnly: previewOnly, autoApplyIfClean: autoApplyIfClean)
        }
        tasks[profile.id] = task
        return run
    }

    /// Applies an already-reviewed (and conflict-resolved) plan.
    public func apply(plan: SyncPlan, profile: DirectorySyncProfile, run: SyncRun) {
        guard plan.unresolvedConflicts.isEmpty else {
            run.phase = .failed("Resolve all conflicts before applying.")
            return
        }
        tasks[profile.id]?.cancel()
        run.plan = plan
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.executePlan(plan, profile: profile, run: run)
        }
        tasks[profile.id] = task
    }

    /// Cancels an active run for `profileID`.
    public func cancel(profileID: UUID) {
        tasks[profileID]?.cancel()
        tasks[profileID] = nil
        if let proc = activeProcesses.removeValue(forKey: profileID), proc.isRunning {
            proc.terminate()
        }
        if let run = runs[profileID], run.isActive {
            run.phase = .cancelled
            run.finishedAt = Date()
        }
    }

    public func cancelAll() {
        schedulerTask?.cancel()
        schedulerTask = nil
        let ids = Set(tasks.keys).union(activeProcesses.keys)
        for id in ids { cancel(profileID: id) }
    }

    // MARK: Periodic Scheduler

    public func startScheduler(profiles: @escaping () -> [DirectorySyncProfile]) {
        profilesProvider = profiles
        guard schedulerTask == nil else { return }
        schedulerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let self, !Task.isCancelled else { return }
                if self.isAsleep() { continue }
                let now = Date()
                for profile in self.profilesProvider() where profile.scheduleMode != .manual {
                    guard !self.isRunning(profile.id) else { continue }
                    let interval = TimeInterval(max(profile.scheduleIntervalMinutes, 1) * 60)
                    let last = self.lastScheduledAttempt[profile.id] ?? profile.lastSyncedAt ?? .distantPast
                    guard now.timeIntervalSince(last) >= interval else { continue }
                    self.lastScheduledAttempt[profile.id] = now
                    await self.runScheduledTick(for: profile)
                }
            }
        }
    }

    private func runScheduledTick(for profile: DirectorySyncProfile) async {
        let sshOptions = optionsProvider()
        do {
            // Scheduled background checks always use the quiet "monitor" purpose so they never
            // trigger unsolicited password or Touch ID prompts in the background.
            let prereq = await RsyncProbe.checkProfile(profile, options: sshOptions, purpose: "monitor")
            guard !Task.isCancelled, !isRunning(profile.id) else { return }
            if prereq.hasBlockingIssues {
                drift[profile.id] = SyncDriftStatus(changeCount: 0, conflictCount: 0,
                                                    summary: "Prerequisites need attention",
                                                    error: Self.prerequisiteErrorSummary(prereq))
                return
            }
            async let src = SyncPlanner.scan(target: profile.sourceTarget, directory: profile.normalizedSourcePath,
                                             options: profile.options, sshOptions: sshOptions, purpose: "monitor")
            async let dst = SyncPlanner.scan(target: profile.destinationTarget, directory: profile.normalizedDestinationPath,
                                             options: profile.options, sshOptions: sshOptions, purpose: "monitor")
            let (srcManifest, dstManifest) = try await (src, dst)
            guard !Task.isCancelled, !isRunning(profile.id) else { return }
            let baseline = loadBaseline(for: profile.id)
            let plan = SyncPlanner.plan(profile: profile, source: srcManifest, destination: dstManifest, baseline: baseline)
            drift[profile.id] = SyncDriftStatus(
                changeCount: plan.activeItems.count + plan.unresolvedConflicts.count,
                conflictCount: plan.conflicts.count,
                summary: plan.summaryText
            )
            guard profile.scheduleMode == .autoSync, plan.hasChanges || !plan.unresolvedConflicts.isEmpty else { return }
            if !plan.unresolvedConflicts.isEmpty {
                // Never overwrite unresolved conflicts during background auto-sync.
                onAutoSyncConflicts?(profile, plan.unresolvedConflicts.count)
                return
            }
            guard !isRunning(profile.id), tasks[profile.id] == nil else { return }
            let run = SyncRun(profileID: profile.id)
            run.prerequisites = prereq
            run.plan = plan
            runs[profile.id] = run
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.executePlan(plan, profile: profile, run: run, purpose: "monitor")
                if self.runs[profile.id] === run {
                    self.tasks[profile.id] = nil
                }
            }
            tasks[profile.id] = task
            await task.value
        } catch {
            drift[profile.id] = SyncDriftStatus(changeCount: 0, conflictCount: 0,
                                                summary: "Check failed", error: error.localizedDescription)
        }
    }

    // MARK: Pipeline Implementation

    private func prepareAndOptionallyExecute(
        profile: DirectorySyncProfile,
        run: SyncRun,
        previewOnly: Bool,
        autoApplyIfClean: Bool
    ) async {
        let sshOptions = optionsProvider()
        run.phase = .checking
        run.appendLog("Checking rsync and directories for “\(profile.displayName)”…")
        let prereq = await RsyncProbe.checkProfile(profile, options: sshOptions)
        guard !Task.isCancelled else { run.phase = .cancelled; run.finishedAt = Date(); return }
        run.prerequisites = prereq
        if prereq.hasBlockingIssues {
            let msg = Self.prerequisiteErrorSummary(prereq)
            run.appendLog("Prerequisite check failed: \(msg)")
            run.phase = .failed(msg)
            run.finishedAt = Date()
            return
        }

        run.phase = .scanning
        run.appendLog("Scanning \(profile.sourceTarget.displayName):\(profile.normalizedSourcePath) and \(profile.destinationTarget.displayName):\(profile.normalizedDestinationPath)…")
        do {
            async let srcTask = SyncPlanner.scan(target: profile.sourceTarget, directory: profile.normalizedSourcePath,
                                                 options: profile.options, sshOptions: sshOptions, stopOnCancel: true)
            async let dstTask = SyncPlanner.scan(target: profile.destinationTarget, directory: profile.normalizedDestinationPath,
                                                 options: profile.options, sshOptions: sshOptions, stopOnCancel: true)
            let (srcManifest, dstManifest) = try await (srcTask, dstTask)
            guard !Task.isCancelled else { run.phase = .cancelled; run.finishedAt = Date(); return }

            let baseline = loadBaseline(for: profile.id)
            let plan = SyncPlanner.plan(profile: profile, source: srcManifest, destination: dstManifest, baseline: baseline)
            run.plan = plan
            drift[profile.id] = SyncDriftStatus(
                changeCount: plan.activeItems.count + plan.unresolvedConflicts.count,
                conflictCount: plan.conflicts.count,
                summary: plan.summaryText
            )
            run.appendLog("Plan ready: \(plan.summaryText)")

            if plan.items.isEmpty {
                // Only mutate baseline / last-synced status on an actual sync run, not a dry-run preview.
                if !previewOnly {
                    let fresh = SyncPlanner.buildBaseline(profileID: profile.id, source: srcManifest, destination: dstManifest)
                    saveBaseline(fresh)
                    onSyncFinished?(profile, "Already in sync", false)
                }
                run.phase = .completed(summary: "Directories are already in sync")
                run.progress = 1
                run.finishedAt = Date()
                return
            }

            if !plan.hasChanges && plan.unresolvedConflicts.isEmpty {
                // All differences were skipped (e.g. `.skip` conflict policy). Never poison baseline;
                // stay in review for preview runs so the user can inspect or override skipped items.
                if previewOnly {
                    run.phase = .reviewing
                } else {
                    let count = plan.items.count
                    let summary = "Skipped \(count) conflicting item\(count == 1 ? "" : "s")"
                    run.phase = .completed(summary: summary)
                    run.progress = 1
                    run.finishedAt = Date()
                    onSyncFinished?(profile, summary, false)
                }
                return
            }

            if autoApplyIfClean && !previewOnly && plan.unresolvedConflicts.isEmpty {
                await executePlan(plan, profile: profile, run: run)
            } else {
                run.phase = .reviewing
            }
        } catch is CancellationError {
            run.phase = .cancelled
            run.finishedAt = Date()
        } catch {
            run.appendLog("Scan failed: \(error.localizedDescription)")
            run.phase = .failed(error.localizedDescription)
            run.finishedAt = Date()
        }
    }

    private func executePlan(_ plan: SyncPlan, profile: DirectorySyncProfile, run: SyncRun, purpose: String = "files") async {
        let sshOptions = optionsProvider()
        do {
            let prereq: SyncPrerequisiteReport
            if let existing = run.prerequisites {
                prereq = existing
            } else {
                run.phase = .checking
                prereq = await RsyncProbe.checkProfile(profile, options: sshOptions, purpose: purpose)
                run.prerequisites = prereq
                if prereq.hasBlockingIssues {
                    throw RemoteError(Self.prerequisiteErrorSummary(prereq))
                }
            }

            let sourceRoot = Self.validatedRootDirectory(
                plan.sourceDirectory,
                configured: profile.normalizedSourcePath,
                resolved: prereq.source.resolvedDirectory
            )
            let destRoot = Self.validatedRootDirectory(
                plan.destinationDirectory,
                configured: profile.normalizedDestinationPath,
                resolved: prereq.destination.resolvedDirectory
            )

            var toDestPaths: [String] = []
            var toSourcePaths: [String] = []
            var deleteOnDestPaths: [String] = []
            var deleteOnSourcePaths: [String] = []

            let keepBothItems = plan.activeItems.filter { $0.action == .keepBoth }
            if !keepBothItems.isEmpty {
                run.phase = .syncing(step: "Preserving \(keepBothItems.count) conflict cop\(keepBothItems.count == 1 ? "y" : "ies")…")
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyyMMdd-HHmmss"
                let stamp = formatter.string(from: Date())
                for item in keepBothItems {
                    try Task.checkCancellation()
                    let conflictPath = SyncPlanner.conflictCopyPath(
                        for: item.relativePath,
                        hostLabel: profile.destinationTarget.displayName,
                        timestamp: stamp
                    )
                    // Move destination's conflicting file to a free conflict copy name so neither copy
                    // is overwritten; then source's version goes to dest and conflict copy goes to source.
                    let actualConflictPath = try await renameRemoteRelative(
                        target: profile.destinationTarget,
                        rootDir: destRoot,
                        from: item.relativePath,
                        to: conflictPath,
                        sshOptions: sshOptions,
                        purpose: purpose
                    )
                    run.appendLog("Preserved conflict copy on \(profile.destinationTarget.displayName): \(actualConflictPath)")
                    toDestPaths.append(item.relativePath)
                    toSourcePaths.append(actualConflictPath)
                }
            }

            for item in plan.activeItems {
                switch item.action {
                case .copyToDest: toDestPaths.append(item.relativePath)
                case .copyToSource: toSourcePaths.append(item.relativePath)
                case .deleteOnDest: deleteOnDestPaths.append(item.relativePath)
                case .deleteOnSource: deleteOnSourcePaths.append(item.relativePath)
                case .keepBoth, .skip, .unresolved: break
                }
            }

            let totalSteps = (toDestPaths.isEmpty ? 0 : 1) + (toSourcePaths.isEmpty ? 0 : 1)
                + (deleteOnDestPaths.isEmpty ? 0 : 1) + (deleteOnSourcePaths.isEmpty ? 0 : 1)
            var completedSteps = 0

            func advanceStep() {
                completedSteps += 1
                if totalSteps > 0 {
                    run.progress = min(0.95, Double(completedSteps) / Double(totalSteps))
                }
            }

            if !toDestPaths.isEmpty {
                try Task.checkCancellation()
                run.phase = .syncing(step: "Syncing \(toDestPaths.count) item\(toDestPaths.count == 1 ? "" : "s") → \(profile.destinationTarget.displayName)…")
                try await transferPaths(
                    toDestPaths,
                    from: profile.sourceTarget,
                    fromDir: sourceRoot,
                    to: profile.destinationTarget,
                    toDir: destRoot,
                    profile: profile,
                    prereq: prereq,
                    sshOptions: sshOptions,
                    purpose: purpose,
                    run: run
                )
                advanceStep()
            }

            if !toSourcePaths.isEmpty {
                try Task.checkCancellation()
                run.phase = .syncing(step: "Syncing \(toSourcePaths.count) item\(toSourcePaths.count == 1 ? "" : "s") → \(profile.sourceTarget.displayName)…")
                try await transferPaths(
                    toSourcePaths,
                    from: profile.destinationTarget,
                    fromDir: destRoot,
                    to: profile.sourceTarget,
                    toDir: sourceRoot,
                    profile: profile,
                    prereq: prereq,
                    sshOptions: sshOptions,
                    purpose: purpose,
                    run: run
                )
                advanceStep()
            }

            if !deleteOnDestPaths.isEmpty {
                try Task.checkCancellation()
                run.phase = .syncing(step: "Removing \(deleteOnDestPaths.count) item\(deleteOnDestPaths.count == 1 ? "" : "s") on \(profile.destinationTarget.displayName)…")
                try await deleteRemoteRelative(
                    target: profile.destinationTarget,
                    rootDir: destRoot,
                    relativePaths: deleteOnDestPaths,
                    backup: profile.options.backupOverwritten ? profile.options.backupDirName : nil,
                    sshOptions: sshOptions,
                    purpose: purpose
                )
                run.appendLog("Removed \(deleteOnDestPaths.count) item(s) on \(profile.destinationTarget.displayName)")
                advanceStep()
            }

            if !deleteOnSourcePaths.isEmpty {
                try Task.checkCancellation()
                run.phase = .syncing(step: "Removing \(deleteOnSourcePaths.count) item\(deleteOnSourcePaths.count == 1 ? "" : "s") on \(profile.sourceTarget.displayName)…")
                try await deleteRemoteRelative(
                    target: profile.sourceTarget,
                    rootDir: sourceRoot,
                    relativePaths: deleteOnSourcePaths,
                    backup: profile.options.backupOverwritten ? profile.options.backupDirName : nil,
                    sshOptions: sshOptions,
                    purpose: purpose
                )
                run.appendLog("Removed \(deleteOnSourcePaths.count) item(s) on \(profile.sourceTarget.displayName)")
                advanceStep()
            }

            // Refresh 3-way baseline after sync completes, preserving prior baseline entries for
            // skipped conflicts or unchecked items so divergent files are never treated as synced.
            run.phase = .syncing(step: "Updating sync state…")
            let excludedFromBaseline = Set(plan.items.filter { !$0.included || $0.action == .skip || $0.action == .unresolved }.map(\.relativePath))
            let previousBaseline = loadBaseline(for: profile.id)
            async let newSrc = SyncPlanner.scan(target: profile.sourceTarget, directory: sourceRoot,
                                                options: profile.options, sshOptions: sshOptions, purpose: purpose, stopOnCancel: true)
            async let newDst = SyncPlanner.scan(target: profile.destinationTarget, directory: destRoot,
                                                options: profile.options, sshOptions: sshOptions, purpose: purpose, stopOnCancel: true)
            let (sManifest, dManifest) = try await (newSrc, newDst)
            saveBaseline(SyncPlanner.buildBaseline(
                profileID: profile.id,
                source: sManifest,
                destination: dManifest,
                previous: previousBaseline,
                excludedPaths: excludedFromBaseline
            ))

            let transferred = toDestPaths.count + toSourcePaths.count
            let deleted = deleteOnDestPaths.count + deleteOnSourcePaths.count
            var summaryParts: [String] = []
            if transferred > 0 { summaryParts.append("\(transferred) synced") }
            if deleted > 0 { summaryParts.append("\(deleted) removed") }
            if !keepBothItems.isEmpty { summaryParts.append("\(keepBothItems.count) conflict cop\(keepBothItems.count == 1 ? "y" : "ies") kept") }
            let summary = summaryParts.isEmpty ? "Up to date" : summaryParts.joined(separator: " · ")

            run.progress = 1
            run.phase = .completed(summary: summary)
            run.finishedAt = Date()
            if excludedFromBaseline.isEmpty {
                drift[profile.id] = SyncDriftStatus(changeCount: 0, conflictCount: 0, summary: "Directories are in sync")
            } else {
                let remaining = excludedFromBaseline.count
                let remainingConflicts = plan.items.filter { excludedFromBaseline.contains($0.relativePath) && $0.change.isConflict }.count
                drift[profile.id] = SyncDriftStatus(
                    changeCount: remaining,
                    conflictCount: remainingConflicts,
                    summary: "\(remaining) skipped item\(remaining == 1 ? "" : "s")"
                )
            }
            onSyncFinished?(profile, summary, false)
        } catch is CancellationError {
            run.phase = .cancelled
            run.finishedAt = Date()
        } catch {
            let msg = error.localizedDescription
            run.appendLog("Error: \(msg)")
            run.phase = .failed(msg)
            run.finishedAt = Date()
            onSyncFinished?(profile, msg, true)
        }
    }

    private static func validatedRootDirectory(_ candidate: String, configured: String, resolved: String?) -> String {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if let resolved, !resolved.isEmpty, trimmed == resolved {
            return resolved
        }
        if !configured.isEmpty, trimmed == configured {
            return configured
        }
        if let resolved, !resolved.isEmpty {
            return resolved
        }
        return configured
    }

    // MARK: Transfer Backends

    private func transferPaths(
        _ relativePaths: [String],
        from: ConnectionTarget,
        fromDir: String,
        to: ConnectionTarget,
        toDir: String,
        profile: DirectorySyncProfile,
        prereq: SyncPrerequisiteReport,
        sshOptions: SSHOptions,
        purpose: String,
        run: SyncRun
    ) async throws {
        let safePaths = relativePaths.filter(Self.isSafeRelativePath)
        guard safePaths.count == relativePaths.count else {
            throw RemoteError("Refused unsafe relative path in rsync file list.")
        }
        guard !safePaths.isEmpty else { return }

        // Case 1: Both local (used in local folder sync & integration tests).
        if from.isLocal && to.isLocal {
            guard let caps = prereq.local?.rsync ?? prereq.source.rsync else {
                throw RemoteError("Local rsync binary was not found.")
            }
            let inv = RsyncCommandBuilder.localInvocation(
                sourceSpec: RsyncCommandBuilder.remoteSpec(target: .local, path: fromDir),
                destinationSpec: RsyncCommandBuilder.remoteSpec(target: .local, path: toDir),
                remoteTarget: nil,
                sshOptions: nil,
                options: profile.options,
                capabilities: caps,
                relativePaths: safePaths
            )
            try await runProcess(executable: inv.executable, arguments: inv.arguments,
                                 environment: ChildEnvironment.local, stdin: inv.filesFromInput,
                                 profileID: profile.id, run: run)
            return
        }

        // Case 2: Local ↔ Remote (single direct rsync over Tether's RemoteChannel).
        if from.isLocal || to.isLocal {
            guard let localCaps = prereq.local?.rsync else {
                throw RemoteError("Local rsync binary was not found.")
            }
            let remote = from.isLocal ? to : from
            let remoteRsyncPath = remote.key == profile.sourceTarget.key
                ? profile.options.sourceRsyncPath : profile.options.targetRsyncPath
            let remoteCaps = remote.key == profile.sourceTarget.key ? prereq.source.rsync : prereq.destination.rsync
            try await runLocalToRemoteRsync(
                from: from, fromDir: fromDir, to: to, toDir: toDir,
                remote: remote, remoteRsyncPath: remoteRsyncPath,
                relativePaths: safePaths, options: profile.options,
                localCaps: localCaps, remoteCaps: remoteCaps,
                sshOptions: sshOptions, purpose: purpose,
                profileID: profile.id, run: run
            )
            return
        }

        // Case 3: Remote ↔ Remote — Direct Server-to-Server.
        if profile.transport == .direct {
            try await runDirectServerToServerRsync(
                from: from, fromDir: fromDir, to: to, toDir: toDir,
                relativePaths: safePaths, profile: profile, prereq: prereq,
                sshOptions: sshOptions, purpose: purpose, run: run
            )
            return
        }

        // Case 4: Remote ↔ Remote — Delta Relay via This Mac.
        guard let localCaps = prereq.local?.rsync else {
            throw RemoteError("Local rsync binary was not found for relay.")
        }
        let stageDir = stagingBaseDirectory.appendingPathComponent("sync-\(run.id.uuidString)-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { Self.removeStagingDirectory(stageDir) }

        let fromRsyncPath = from.key == profile.sourceTarget.key ? profile.options.sourceRsyncPath : profile.options.targetRsyncPath
        let toRsyncPath = to.key == profile.sourceTarget.key ? profile.options.sourceRsyncPath : profile.options.targetRsyncPath
        let fromCaps = from.key == profile.sourceTarget.key ? prereq.source.rsync : prereq.destination.rsync
        let toCaps = to.key == profile.sourceTarget.key ? prereq.source.rsync : prereq.destination.rsync

        run.appendLog("Relay step 1/2: fetching \(safePaths.count) item(s) from \(from.displayName)…")
        try await runLocalToRemoteRsync(
            from: from, fromDir: fromDir, to: .local, toDir: stageDir.path,
            remote: from, remoteRsyncPath: fromRsyncPath,
            relativePaths: safePaths, options: profile.options,
            localCaps: localCaps, remoteCaps: fromCaps,
            sshOptions: sshOptions, purpose: purpose,
            profileID: profile.id, run: run
        )

        try Task.checkCancellation()
        run.appendLog("Relay step 2/2: sending \(safePaths.count) item(s) to \(to.displayName)…")
        try await runLocalToRemoteRsync(
            from: .local, fromDir: stageDir.path, to: to, toDir: toDir,
            remote: to, remoteRsyncPath: toRsyncPath,
            relativePaths: safePaths, options: profile.options,
            localCaps: localCaps, remoteCaps: toCaps,
            sshOptions: sshOptions, purpose: purpose,
            profileID: profile.id, run: run
        )
    }

    private static func removeStagingDirectory(_ url: URL) {
        let fm = FileManager.default
        if (try? fm.removeItem(at: url)) != nil { return }
        // Files copied with `-p` may include read-only directories (e.g. 0555); make writable before removal.
        if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: nil) {
            for case let itemURL as URL in enumerator {
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: itemURL.path)
            }
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        try? fm.removeItem(at: url)
    }

    private func runLocalToRemoteRsync(
        from: ConnectionTarget,
        fromDir: String,
        to: ConnectionTarget,
        toDir: String,
        remote: ConnectionTarget,
        remoteRsyncPath: String,
        relativePaths: [String],
        options: SyncOptions,
        localCaps: RsyncCapabilities,
        remoteCaps: RsyncCapabilities?,
        sshOptions: SSHOptions,
        purpose: String,
        profileID: UUID,
        run: SyncRun
    ) async throws {
        let opening = await RemoteChannel.open(remote, options: sshOptions, purpose: purpose)
        guard case .ready(let channel) = opening else {
            if case .refused(let res) = opening {
                throw RemoteError(RemoteExecutor.cleanError(res.errorOutput, fallback: "Could not connect to \(remote.displayName)."))
            }
            throw RemoteError("Could not connect to \(remote.displayName).")
        }
        await channel.began()
        let bothProtectArgs = localCaps.supportsProtectArgs && (remoteCaps?.supportsProtectArgs ?? false)
        let srcSpec = RsyncCommandBuilder.remoteSpec(target: from, path: fromDir, escapeForRemoteShell: !bothProtectArgs)
        let dstSpec = RsyncCommandBuilder.remoteSpec(target: to, path: toDir, escapeForRemoteShell: !bothProtectArgs)
        let inv = RsyncCommandBuilder.localInvocation(
            sourceSpec: srcSpec,
            destinationSpec: dstSpec,
            remoteTarget: remote,
            sshOptions: channel.options,
            options: options,
            capabilities: localCaps,
            relativePaths: relativePaths,
            remoteRsyncPath: remoteRsyncPath,
            protectRemoteArgs: bothProtectArgs
        )
        do {
            try await runProcess(executable: inv.executable, arguments: inv.arguments,
                                 environment: channel.processEnvironment, stdin: inv.filesFromInput,
                                 waitWhile: channel.questionWait,
                                 profileID: profileID, run: run)
            channel.ended(status: 0, stderr: "", stopped: false)
        } catch {
            channel.ended(status: -1, stderr: error.localizedDescription, stopped: Task.isCancelled)
            throw error
        }
    }

    private func runDirectServerToServerRsync(
        from: ConnectionTarget,
        fromDir: String,
        to: ConnectionTarget,
        toDir: String,
        relativePaths: [String],
        profile: DirectorySyncProfile,
        prereq: SyncPrerequisiteReport,
        sshOptions: SSHOptions,
        purpose: String,
        run: SyncRun
    ) async throws {
        // Always execute rsync on `profile.sourceTarget` (the host whose direct connectivity to
        // `profile.destinationTarget` was verified).
        let pull = (from.key == profile.destinationTarget.key)
        guard let sourceCaps = prereq.source.rsync else {
            throw RemoteError("rsync is not available on \(profile.sourceTarget.displayName).")
        }
        let resolvedPeer = await RsyncProbe.resolveDirectDestination(
            for: profile.destinationTarget,
            overrideSpec: profile.options.directTargetOverride,
            options: sshOptions
        )
        let remoteCmd = RsyncCommandBuilder.directRemoteCommand(
            sourcePath: pull ? toDir : fromDir,
            peerHostSpec: resolvedPeer.hostSpec,
            peerPort: resolvedPeer.port,
            peerPath: pull ? fromDir : toDir,
            pull: pull,
            options: profile.options,
            sourceCapabilities: sourceCaps,
            selectiveFilesFrom: true,
            peerSupportsProtectArgs: prereq.destination.rsync?.supportsProtectArgs ?? false
        )
        let activeChannel: RemoteChannel
        let sshArgs: [String]
        if profile.options.directForwardAgent {
            var directOpts = sshOptions
            directOpts.useControlMaster = false
            directOpts.controlPath = nil
            activeChannel = RemoteChannel(target: profile.sourceTarget, options: directOpts, purpose: purpose)
            sshArgs = directOpts.commonOptions(multiplex: false)
                + ["-T", "-A", "-o", "ConnectTimeout=\(directOpts.connectTimeout)"]
                + (activeChannel.quiet ? ["-o", "BatchMode=yes"] : [])
                + directOpts.destination(profile.sourceTarget)
                + [remoteCmd]
        } else {
            let opening = await RemoteChannel.open(profile.sourceTarget, options: sshOptions, purpose: purpose)
            guard case .ready(let channel) = opening else {
                if case .refused(let res) = opening {
                    throw RemoteError(RemoteExecutor.cleanError(res.errorOutput, fallback: "Could not connect to \(profile.sourceTarget.displayName)."))
                }
                throw RemoteError("Could not connect to \(profile.sourceTarget.displayName).")
            }
            activeChannel = channel
            sshArgs = channel.command(remoteCmd)
        }
        let input = Data((relativePaths.joined(separator: "\0") + (relativePaths.isEmpty ? "" : "\0")).utf8)
        await activeChannel.began()
        do {
            try await runProcess(executable: sshOptions.sshBinary, arguments: sshArgs,
                                 environment: activeChannel.processEnvironment, stdin: input,
                                 waitWhile: activeChannel.questionWait,
                                 profileID: profile.id, run: run)
            activeChannel.ended(status: 0, stderr: "", stopped: false)
        } catch {
            activeChannel.ended(status: -1, stderr: error.localizedDescription, stopped: Task.isCancelled)
            throw error
        }
    }

    // MARK: Remote Helpers (Rename for KeepBoth, Safe Deletion)

    private func renameRemoteRelative(
        target: ConnectionTarget,
        rootDir: String,
        from relFrom: String,
        to relTo: String,
        sshOptions: SSHOptions,
        purpose: String
    ) async throws -> String {
        guard Self.isSafeRelativePath(relFrom), Self.isSafeRelativePath(relTo) else {
            throw RemoteError("Refused unsafe relative path during conflict rename.")
        }
        let script = #"""
root="$1"; src="$2"; dst="$3"
case "$root" in
  "~") root="$HOME" ;;
  "~/"*) root="$HOME/${root#\~/}" ;;
esac
[ -e "$root/$src" ] || [ -L "$root/$src" ] || { printf '%s\n' "$dst"; exit 0; }
chosen="$dst"
n=1
while [ -e "$root/$chosen" ] || [ -L "$root/$chosen" ]; do
  chosen="${dst}-${n}"
  n=$((n + 1))
done
parent=$(dirname -- "$root/$chosen")
mkdir -p -- "$parent" || exit 1
mv -- "$root/$src" "$root/$chosen" || exit 1
printf '%s\n' "$chosen"
"""#
        let executor = RemoteExecutor(target: target, options: sshOptions)
        let out = try await executor.output(RemoteScript(script, windows: nil), arguments: [rootDir, relFrom, relTo],
                                            timeout: 60, purpose: purpose, stopOnCancel: true)
        let chosen = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self.isSafeRelativePath(chosen) ? chosen : relTo
    }

    private func deleteRemoteRelative(
        target: ConnectionTarget,
        rootDir: String,
        relativePaths: [String],
        backup backupDirName: String?,
        sshOptions: SSHOptions,
        purpose: String
    ) async throws {
        // Delete deepest paths first so files inside deleted folders are processed cleanly.
        let ordered = relativePaths
            .filter(Self.isSafeRelativePath)
            .sorted { $0.split(separator: "/").count > $1.split(separator: "/").count }
        guard !ordered.isEmpty else { return }

        let cleanBackup = backupDirName?.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) ?? ""
        if !cleanBackup.isEmpty && !Self.isSafeRelativePath(cleanBackup) {
            throw RemoteError("Refused unsafe backup directory name: \(cleanBackup)")
        }
        let script = #"""
root="$1"; bdir="$2"; shift 2
case "$root" in
  "~") root="$HOME" ;;
  "~/"*) root="$HOME/${root#\~/}" ;;
esac
[ -d "$root" ] || { echo "Root directory missing: $root" >&2; exit 1; }
for rel in "$@"; do
  case "$rel" in ""|/*|..|../*|*/..|*/../*|.|./*|*/.|*/./*) echo "Unsafe path: $rel" >&2; exit 2 ;; esac
  full="$root/$rel"
  [ -e "$full" ] || [ -L "$full" ] || continue
  if [ -d "$full" ] && [ ! -L "$full" ]; then
    # Only remove directories if empty — never recursively delete excluded or newly created files.
    rmdir -- "$full" 2>/dev/null || true
    continue
  fi
  if [ -n "$bdir" ]; then
    base="$root/$bdir/$rel"
    dest="$base"
    n=1
    while [ -e "$dest" ] || [ -L "$dest" ]; do
      dest="${base}-${n}"
      n=$((n + 1))
    done
    mkdir -p -- "$(dirname -- "$dest")" || exit 1
    mv -- "$full" "$dest" || exit 1
  else
    rm -f -- "$full" || exit 1
  fi
done
"""#
        let executor = RemoteExecutor(target: target, options: sshOptions)
        _ = try await executor.output(RemoteScript(script, windows: nil),
                                      arguments: [rootDir, cleanBackup] + ordered,
                                      timeout: 180, purpose: purpose, stopOnCancel: true)
    }

    public static func isSafeRelativePath(_ path: String) -> Bool {
        SyncPlanner.isSafeRelativePath(path)
    }

    // MARK: Streaming Process Runner

    private final class StreamBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var outBuf = Data()
        private var errBuf = Data()
        private var stderrLines: [String] = []
        private var resumed = false
        private var cancelled = false
        private var timedOut = false
        private var openPipes = 2
        private var drainCompletion: (@Sendable () -> Void)?

        func append(_ data: Data, isError: Bool) -> [String] {
            lock.lock(); defer { lock.unlock() }
            if isError {
                errBuf.append(data)
                let lines = SyncManager.drainLines(&errBuf)
                stderrLines.append(contentsOf: lines)
                if stderrLines.count > 40 { stderrLines.removeFirst(stderrLines.count - 40) }
                return lines
            } else {
                outBuf.append(data)
                return SyncManager.drainLines(&outBuf)
            }
        }

        func flushRemainder(isError: Bool) -> [String] {
            lock.lock(); defer { lock.unlock() }
            if isError {
                guard !errBuf.isEmpty else { return [] }
                let text = String(decoding: errBuf, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                errBuf.removeAll()
                guard !text.isEmpty else { return [] }
                stderrLines.append(text)
                if stderrLines.count > 40 { stderrLines.removeFirst(stderrLines.count - 40) }
                return [text]
            } else {
                guard !outBuf.isEmpty else { return [] }
                let text = String(decoding: outBuf, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                outBuf.removeAll()
                return text.isEmpty ? [] : [text]
            }
        }

        func markCancelled() {
            lock.lock(); cancelled = true; lock.unlock()
        }

        func markTimedOut() {
            lock.lock(); timedOut = true; lock.unlock()
        }

        func pipeReachedEOF() {
            let call: (@Sendable () -> Void)? = lock.withLock {
                openPipes -= 1
                guard openPipes <= 0, let cb = drainCompletion else { return nil }
                drainCompletion = nil
                return cb
            }
            call?()
        }

        func whenDrained(limit: TimeInterval, _ completion: @escaping @Sendable () -> Void) {
            let immediate: Bool = lock.withLock {
                if openPipes <= 0 { return true }
                drainCompletion = completion
                return false
            }
            if immediate { completion(); return }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + limit) { [weak self] in
                guard let self else { return }
                let cb: (@Sendable () -> Void)? = self.lock.withLock {
                    defer { self.drainCompletion = nil }
                    return self.drainCompletion
                }
                cb?()
            }
        }

        func finish() -> (first: Bool, cancelled: Bool, timedOut: Bool, tailError: String) {
            lock.lock(); defer { lock.unlock() }
            let first = !resumed
            resumed = true
            if !errBuf.isEmpty {
                let text = String(decoding: errBuf, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                errBuf.removeAll()
                if !text.isEmpty { stderrLines.append(text) }
            }
            return (first, cancelled, timedOut, stderrLines.suffix(4).joined(separator: "\n"))
        }
    }

    private final class ProcessHandleBox: @unchecked Sendable {
        let process: Process
        let stream: StreamBuffer
        init(_ process: Process, stream: StreamBuffer) {
            self.process = process
            self.stream = stream
        }
        func stop() {
            stream.markCancelled()
            guard process.isRunning else { return }
            process.terminate()
            let pid = process.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [weak process] in
                guard let process, process.isRunning, pid > 0 else { return }
                kill(pid, SIGKILL)
            }
        }
    }

    private final class SyncTimerBox: @unchecked Sendable {
        private let lock = NSLock()
        private var timer: DispatchSourceTimer?
        private var stopped = false

        func schedule(after delay: TimeInterval, handler: @escaping @Sendable () -> Void) {
            let source: DispatchSourceTimer? = lock.withLock {
                guard !stopped else { return nil }
                timer?.cancel()
                let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                t.schedule(deadline: .now() + delay, leeway: .milliseconds(50))
                t.setEventHandler(handler: handler)
                timer = t
                return t
            }
            source?.resume()
        }

        func cancel() {
            let old: DispatchSourceTimer? = lock.withLock {
                stopped = true
                defer { timer = nil }
                return timer
            }
            old?.cancel()
        }
    }

    private func runProcess(
        executable: String,
        arguments: [String],
        environment: [String: String],
        stdin inputData: Data?,
        waitWhile: (@Sendable () -> Bool)? = nil,
        timeout: TimeInterval = 3600,
        profileID: UUID,
        run: SyncRun
    ) async throws {
        let process = Process()
        let stream = StreamBuffer()
        let box = ProcessHandleBox(process, stream: stream)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                guard let outPipe = ChildPipe(), let errPipe = ChildPipe() else {
                    cont.resume(throwing: RemoteError(ChildPipe.unavailableMessage))
                    return
                }
                var inPipe: ChildPipe?
                if inputData != nil {
                    guard let p = ChildPipe() else {
                        outPipe.closeBoth()
                        errPipe.closeBoth()
                        cont.resume(throwing: RemoteError(ChildPipe.unavailableMessage))
                        return
                    }
                    inPipe = p
                }

                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                process.environment = environment
                process.standardOutput = outPipe.write
                process.standardError = errPipe.write
                process.standardInput = inPipe?.read ?? FileHandle.nullDevice

                let timerBox = SyncTimerBox()
                let handleLines: @Sendable ([String]) -> Void = { lines in
                    guard !lines.isEmpty else { return }
                    Task { @MainActor in
                        for line in lines {
                            Self.consumeRsyncOutputLine(line, into: run)
                        }
                    }
                }

                @Sendable func complete(status: Int32) {
                    timerBox.cancel()
                    outPipe.read.readabilityHandler = nil
                    errPipe.read.readabilityHandler = nil
                    process.terminationHandler = nil
                    let end = stream.finish()
                    Task { @MainActor [weak self] in
                        if self?.activeProcesses[profileID] === process {
                            self?.activeProcesses[profileID] = nil
                        }
                    }
                    guard end.first else { return }
                    if end.cancelled || Task.isCancelled {
                        cont.resume(throwing: CancellationError())
                    } else if end.timedOut {
                        cont.resume(throwing: RemoteError("Sync process timed out."))
                    } else if status == 0 {
                        cont.resume(returning: ())
                    } else {
                        let msg = end.tailError.isEmpty ? "rsync exited with status \(status)." : end.tailError
                        cont.resume(throwing: RemoteError(msg))
                    }
                }

                process.terminationHandler = { proc in
                    let status = proc.terminationStatus
                    stream.whenDrained(limit: 1.5) { complete(status: status) }
                }

                activeProcesses[profileID] = process
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    outPipe.closeBoth()
                    errPipe.closeBoth()
                    inPipe?.closeBoth()
                    activeProcesses[profileID] = nil
                    cont.resume(throwing: error)
                    return
                }

                AskPassBridge.shared.bindToken(environment, pid: process.processIdentifier)
                outPipe.closeChildEnd(output: true)
                errPipe.closeChildEnd(output: true)
                inPipe?.closeChildEnd(output: false)

                outPipe.read.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                        handleLines(stream.flushRemainder(isError: false))
                        stream.pipeReachedEOF()
                    } else {
                        handleLines(stream.append(chunk, isError: false))
                    }
                }
                errPipe.read.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                        handleLines(stream.flushRemainder(isError: true))
                        stream.pipeReachedEOF()
                    } else {
                        handleLines(stream.append(chunk, isError: true))
                    }
                }

                if Task.isCancelled {
                    box.stop()
                }

                if let inputData, let inPipe {
                    DispatchQueue.global(qos: .utility).async {
                        try? inPipe.write.write(contentsOf: inputData)
                        try? inPipe.write.close()
                    }
                }

                if timeout > 0 {
                    @Sendable func expire() {
                        guard process.isRunning else { return }
                        if let waitWhile, waitWhile() {
                            timerBox.schedule(after: 1) { expire() }
                            return
                        }
                        stream.markTimedOut()
                        process.terminate()
                        let pid = process.processIdentifier
                        timerBox.schedule(after: 2) {
                            if process.isRunning, pid > 0 { kill(pid, SIGKILL) }
                            complete(status: -1)
                        }
                    }
                    timerBox.schedule(after: timeout) { expire() }
                }
            }
        } onCancel: {
            box.stop()
        }
    }

    private nonisolated static func drainLines(_ buffer: inout Data) -> [String] {
        var lines: [String] = []
        while let idx = buffer.firstIndex(where: { $0 == 0x0a || $0 == 0x0d }) {
            let lineData = buffer[..<idx]
            buffer.removeSubrange(...idx)
            if !lineData.isEmpty {
                let text = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespaces)
                if !text.isEmpty { lines.append(text) }
            }
        }
        return lines
    }

    @MainActor
    private static func consumeRsyncOutputLine(_ line: String, into run: SyncRun) {
        // Progress line e.g. "1,234,567  45%   12.34MB/s    0:00:02"
        if let pctRange = line.range(of: #"\b([0-9]{1,3})%\b"#, options: .regularExpression) {
            let num = line[pctRange].dropLast()
            if let pct = Double(num) {
                run.progress = max(0, min(0.95, pct / 100.0))
            }
            if let speedRange = line.range(of: #"[0-9]+(?:\.[0-9]+)?[KMGTP]?B/s"#, options: .regularExpression) {
                run.speedText = String(line[speedRange])
            }
            return
        }
        // Itemized change line e.g. ">f+++++++++ path/to/file.txt" or "<f.st...... file"
        if line.count > 12, let spaceIdx = line.firstIndex(of: " "),
           line.distance(from: line.startIndex, to: spaceIdx) == 11 {
            let file = String(line[line.index(after: spaceIdx)...])
            if !file.isEmpty { run.currentFile = file }
        }
        run.appendLog(line)
    }

    // MARK: Baseline Persistence

    public func baselineURL(for profileID: UUID) -> URL {
        stateDirectory.appendingPathComponent("\(profileID.uuidString).json")
    }

    public func loadBaseline(for profileID: UUID) -> SyncBaselineSnapshot? {
        let url = baselineURL(for: profileID)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SyncBaselineSnapshot.self, from: data)
    }

    public func saveBaseline(_ snapshot: SyncBaselineSnapshot) {
        try? FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        let url = baselineURL(for: snapshot.profileID)
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: url, options: .atomic)
        }
    }

    public func removeBaseline(for profileID: UUID) {
        try? FileManager.default.removeItem(at: baselineURL(for: profileID))
        drift[profileID] = nil
        runs[profileID] = nil
    }

    private static func prerequisiteErrorSummary(_ report: SyncPrerequisiteReport) -> String {
        var issues: [String] = []
        if let local = report.local {
            if let err = local.error { issues.append("This Mac: \(err)") }
            else if local.rsync == nil { issues.append("rsync is not installed on This Mac") }
        }
        if let err = report.source.error { issues.append("\(report.source.target.displayName): \(err)") }
        else if report.source.rsync == nil { issues.append("rsync is not installed on \(report.source.target.displayName)") }
        else if !report.source.directoryExists { issues.append("Source folder missing on \(report.source.target.displayName)") }

        if let err = report.destination.error { issues.append("\(report.destination.target.displayName): \(err)") }
        else if report.destination.rsync == nil { issues.append("rsync is not installed on \(report.destination.target.displayName)") }
        else if !report.destination.directoryExists { issues.append("Peer folder missing on \(report.destination.target.displayName)") }

        if let direct = report.directConnectivity, !direct.reachable {
            issues.append("Direct SSH failed: \(direct.detail)")
        }
        return issues.isEmpty ? "Prerequisite check failed." : issues.joined(separator: "\n")
    }
}
