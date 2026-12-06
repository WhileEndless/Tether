import Foundation
import SSHTransport
import TetherCore

/// What the watcher says about one terminal (see `ProbeScripts.commandWatch`).
public enum WatchEvent: Equatable, Sendable {
    case busy(pid: Int, commandLine: String)
    case idle
    case gone

    /// `<tab> busy <pid> <command line>`, `<tab> idle`, `<tab> gone`; `.` and anything else: nil.
    static func parse(_ line: String) -> (tab: Int, event: WatchEvent)? {
        // Stream records keep their line break (and Windows output may end in CR).
        let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let f = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true).map(String.init)
        guard f.count >= 2, let tab = Int(f[0]), tab >= 0 else { return nil }
        switch f[1] {
        case "busy":
            guard f.count >= 3, let pid = Int(f[2]) else { return nil }
            return (tab, .busy(pid: pid, commandLine: f.count > 3 ? f[3].trimmingCharacters(in: .whitespaces) : ""))
        case "idle": return (tab, .idle)
        case "gone": return (tab, .gone)
        default: return nil
        }
    }
}

/// Everything about running commands on one host, done once for all its terminals:
///
/// - one watcher on the host (`commandWatch`) for every terminal's shell, which says at once when a
///   command starts or ends — idle terminals then cost nothing, and short commands are still seen;
/// - one look (`command`) per round for every terminal that wants one, sharing what is read from
///   the host (processes, sockets, counters) between them.
///
/// Nothing is left on the host: the watcher writes a heartbeat and ends when nobody reads it (or
/// is stopped with its stream), looks are single commands. Without terminals the hub is idle.
@MainActor
public final class CommandHub {
    /// Replaced when the ssh settings change (the next watcher and looks use it).
    public var executor: RemoteExecutor
    private var samplers: [UUID: CommandSampler] = [:]
    private var loop: Task<Void, Never>?
    private var nap: Task<Void, Never>?
    private var generation = 0

    /// Settings (Settings ▸ Monitoring): the watcher, how often it checks, how often to look.
    public var watchEnabled = true { didSet { if watchEnabled != oldValue { restartWatcher() } } }
    public var watchInterval: TimeInterval = 0.5 { didSet { if watchInterval != oldValue { restartWatcher() } } }

    /// No Tether window is visible: the watcher goes on (it costs nothing while commands are idle,
    /// and keeps the history's starts and ends right), looks at running commands only every 15 s.
    public var backgrounded = false { didSet { if backgrounded != oldValue { wake() } } }
    private var lastLook: Date?

    private var watcher: RemoteStream?
    private var localWatchTask: Task<Void, Never>?
    private var hasActiveWatcher: Bool { watcher != nil || localWatchTask != nil }
    /// The terminals the running watcher reports on, by its tab numbers.
    private var watched: [UUID] = []
    private var watchedAnchors: [ShellAnchor] = []
    private var watcherRetryAt: Date?
    private var anchorsRefreshedAt: Date?

    public init(executor: RemoteExecutor) {
        self.executor = executor
    }

    public func register(_ sampler: CommandSampler) {
        samplers[sampler.id] = sampler
        sampler.hub = self
        samplerChanged(sampler)
    }

    func unregister(_ sampler: CommandSampler) {
        samplers[sampler.id] = nil
        if samplers.values.allSatisfy({ !$0.isOnline }) { stop() } else { wake() }
    }

    /// A terminal went on- or offline or its foreground changed: look soon, keep the watcher's list
    /// current (the anchors are asked again only when the set of online terminals changed).
    func samplerChanged(_ sampler: CommandSampler, onlineChanged: Bool = true) {
        if onlineChanged { anchorsRefreshedAt = nil }
        if samplers.values.contains(where: \.isOnline) { start() } else { stop() }
        wake()
    }

    /// Cuts the current wait short (a command started, a view opened).
    public func wake() { nap?.cancel() }

    /// Starts again after `stop()` if a terminal is online (the Mac woke up).
    public func resume() {
        if samplers.values.contains(where: \.isOnline) { start() }
    }

    /// Ends the loop and the watcher (no terminals left online, the Mac goes to sleep, the app quits).
    public func stop() {
        generation += 1
        loop?.cancel()
        loop = nil
        nap?.cancel()
        nap = nil
        stopWatcher()
    }

    private func start() {
        guard loop == nil else { return }
        generation += 1
        let generation = generation
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.generation == generation else { return }
                await self.round()
                guard !Task.isCancelled, self.generation == generation else { return }
                await self.pause(generation: generation)
            }
        }
    }

    /// Waits until the next terminal is due, or sleeps indefinitely until `wake()` when every
    /// online terminal is idle and covered by the watcher.
    private func pause(generation: Int) async {
        guard self.generation == generation, !Task.isCancelled else { return }
        guard samplers.values.contains(where: \.isOnline) else { stop(); return }
        // Every pass must suspend, even when a sampler is due but the background throttle
        // prevents a look. An async function that returns immediately does not yield the actor.
        let now = Date()
        let nextDue = samplers.values.compactMap { $0.isOnline ? $0.timeUntilDue(at: now) : nil }.min()
        let delay: TimeInterval?
        if let nextDue {
            if backgrounded, let lastLook {
                let bgRemaining = max(0.05, 15 - now.timeIntervalSince(lastLook))
                delay = max(nextDue, bgRemaining)
            } else {
                delay = max(0.05, nextDue)
            }
        } else if hasActiveWatcher {
            // Every online terminal is idle and watched: sleep until a watcher event or wake().
            delay = nil
        } else if let retry = watcherRetryAt {
            delay = max(1, retry.timeIntervalSince(now))
        } else {
            delay = 5
        }
        let t = Task<Void, Never> {
            if let delay {
                try? await Task.sleep(for: .seconds(delay))
            } else {
                // Effectively indefinite until cancelled by `wake()` or `stop()`.
                try? await Task.sleep(for: .seconds(86_400))
            }
        }
        nap = t
        await withTaskCancellationHandler { await t.value } onCancel: { t.cancel() }
        if self.generation == generation { nap = nil }
    }

    static func pauseInterval(backgrounded: Bool, lastLook: Date?, now: Date) -> TimeInterval {
        guard backgrounded, let lastLook else { return 1 }
        return min(1, max(0.05, 15 - now.timeIntervalSince(lastLook)))
    }

    // MARK: Looking

    private func round() async {
        await keepWatcherCurrent()
        guard !Task.isCancelled else { return }
        let now = Date()
        if backgrounded, let lastLook, now.timeIntervalSince(lastLook) < 15 { return }
        let due = samplers.values.filter { $0.isOnline && $0.isDue(at: now) }
        guard !due.isEmpty else { return }
        lastLook = now
        var anchors: [ShellAnchor] = []
        var asked: [(CommandSampler, CommandSampler.LookToken)] = []
        for s in due {
            guard !Task.isCancelled else { return }
            guard let a = await s.anchorForLook() else { s.noAnchor(); continue }
            anchors.append(a)
            asked.append((s, s.lookToken))
        }
        guard !anchors.isEmpty else { return }
        // For local POSIX tabs when no UI inspector is watching per-process sockets/nettop,
        // sample directly via Darwin Mach/libproc with zero subprocesses.
        let wantsDetailedNetwork = asked.contains { $0.0.isWatchedByUI }
        if executor.target.isLocal, !wantsDetailedNetwork, anchors.allSatisfy({ if case .posix = $0 { true } else { false } }) {
            let batchAnchors = anchors
            let frames = await Task.detached(priority: .utility) {
                LocalCommandProbe.sample(anchors: batchAnchors)
            }.value
            guard !Task.isCancelled else { return }
            for ((s, token), frame) in zip(asked, frames) { s.took(frame, token: token, stderr: "") }
            return
        }
        let r = await executor.run(RemoteScript(ProbeScripts.command, windows: WindowsProbeScripts.command),
                                   arguments: anchors.flatMap(\.probeArguments), timeout: 20, purpose: "monitor")
        guard !Task.isCancelled else { return }
        guard r.succeeded else {
            let errors = DiagnosticLog.tail(r.errorOutput)
            let why = r.timedOut ? "The host did not answer within 20 s." : r.status == 255
                ? "Could not reach the host. " + errors : "The look at the running commands failed (exit \(r.status)). " + errors
            asked.forEach { $0.0.lookFailed(why) }
            return
        }
        let output = r.output
        let errOutput = r.errorOutput
        let batchAnchors = anchors
        let (frames, errors) = await Task.detached(priority: .utility) {
            (ProbeParser.commandBatch(output, anchors: batchAnchors), DiagnosticLog.tail(errOutput))
        }.value
        guard !Task.isCancelled else { return }
        for ((s, token), frame) in zip(asked, frames) { s.took(frame, token: token, stderr: errors) }
    }

    // MARK: Watcher

    /// Starts, restarts or stops the watcher so it covers exactly the online terminals.
    private func keepWatcherCurrent() async {
        let online = samplers.values.filter(\.isOnline).sorted { $0.id.uuidString < $1.id.uuidString }
        guard watchEnabled, !online.isEmpty else { stopWatcher(); return }
        if let retry = watcherRetryAt, Date() < retry { return }
        // Resolve anchors on startup, after an online/offline change, or for any tab without one
        // yet (no 30 s idle tmux polling; watcher `.gone` invalidates `anchorsRefreshedAt`).
        if anchorsRefreshedAt == nil || online.contains(where: { $0.knownAnchor == nil }) {
            for s in online where anchorsRefreshedAt == nil || s.knownAnchor == nil {
                guard !Task.isCancelled else { return }
                _ = await s.resolveAnchor()
            }
            guard !Task.isCancelled else { return }
            anchorsRefreshedAt = Date()
        }
        let covered = online.filter { $0.knownAnchor != nil }
        let anchors = covered.compactMap(\.knownAnchor)
        if hasActiveWatcher && anchors == watchedAnchors && covered.map(\.id) == watched { return }
        guard !Task.isCancelled else { return }
        stopWatcher()
        guard !anchors.isEmpty else { return }
        if executor.target.isLocal, anchors.allSatisfy({ if case .posix = $0 { true } else { false } }) {
            startLocalWatcher(covered: covered, anchors: anchors)
            return
        }
        guard await executor.backgroundWorkAllowed() else { return }
        let platform = await executor.resolvedPlatform(quiet: true)
        // Stopped (no terminals left, the Mac going to sleep) or another round started one while this
        // one waited: a watcher started now would run on with nobody to stop it.
        guard !Task.isCancelled, !hasActiveWatcher else { return }
        let s = RemoteStream(separator: "\n")
        watched = covered.map(\.id)
        watchedAnchors = anchors
        // Lines still queued from a watcher that was replaced would map to the new tab list: dropped.
        // `s` weakly: the stream keeps these closures, and a strong reference would keep it (its ssh
        // process and pipes) alive for ever.
        s.onRecord = { [weak self, weak s] line in
            guard let self, let s, self.watcher === s else { return }
            self.watcherSaid(line)
        }
        s.onEnd = { [weak self, weak s] status, err in
            guard let self, let s, self.watcher === s else { return }
            self.watcher = nil
            self.watched = []
            self.watchedAnchors = []
            if err.contains(RemoteExecutor.deviceMessage) { self.watcherRetryAt = Date().addingTimeInterval(600); return }
            // Ended on its own (the host has no sh features it needs, or it failed): looks go on as
            // before; tried again in a minute.
            self.watcherRetryAt = Date().addingTimeInterval(60)
            for sampler in self.samplers.values { sampler.watched(.gone) }
            if status != 0 && status != 15 {
                let why = "The command watcher stopped (exit \(status)). " + DiagnosticLog.tail(err)
                self.samplers.values.forEach { $0.note(why) }
            }
            self.wake()
        }
        watcher = s
        // Non-Linux remote hosts (macOS/BSD) fork `ps | awk` on each tick; pass `-m 1.5` to cap
        // their polling pace while Linux keeps reading `/proc` with shell built-ins at `watchInterval`.
        let args = platform.isWindows ? anchors.flatMap(\.probeArguments)
            : ["-i", Self.format(watchInterval), "-m", "1.5"] + anchors.flatMap(\.probeArguments)
        s.start(executor: executor, script: RemoteScript(ProbeScripts.commandWatch, windows: WindowsProbeScripts.commandWatch),
                platform: platform, arguments: args, purpose: "monitor")
    }

    /// Native in-process watcher for local POSIX shells: reads `proc_pidinfo(PROC_PIDTBSDINFO)` off
    /// the main actor with zero subprocesses and notifies only when a tab's foreground state changes.
    private func startLocalWatcher(covered: [CommandSampler], anchors: [ShellAnchor]) {
        watched = covered.map(\.id)
        watchedAnchors = anchors
        let ids = watched
        let pids: [Int] = anchors.compactMap { if case .posix(let pid) = $0 { pid } else { nil } }
        let step = max(watchInterval, 0.5)
        let taskGeneration = generation
        localWatchTask = Task { [weak self] in
            var previous: [WatchEvent?] = Array(repeating: nil, count: pids.count)
            while !Task.isCancelled {
                let events = await Task.detached(priority: .utility) {
                    pids.map { LocalCommandProbe.watchEvent(forShellPid: $0) }
                }.value
                guard !Task.isCancelled, let self, self.generation == taskGeneration, self.watched == ids else { return }
                var changed = false
                for i in events.indices where events[i] != previous[i] {
                    previous[i] = events[i]
                    if let s = self.samplers[ids[i]] {
                        s.watched(events[i])
                        if events[i] == .gone { self.anchorsRefreshedAt = nil }
                        changed = true
                    }
                }
                if changed { self.wake() }
                try? await Task.sleep(for: .seconds(step))
            }
        }
    }

    private func watcherSaid(_ line: String) {
        guard let (tab, event) = WatchEvent.parse(line), tab < watched.count, let s = samplers[watched[tab]] else { return }
        s.watched(event)
        if event == .gone { anchorsRefreshedAt = nil }
        wake()
    }

    private func stopWatcher() {
        watcher?.stop()
        localWatchTask?.cancel()
        localWatchTask = nil
        // Its news no longer holds: those terminals are looked at by their own schedule again.
        for id in watched { samplers[id]?.watcherStopped() }
        watcher = nil
        watched = []
        watchedAnchors = []
    }

    private func restartWatcher() {
        stopWatcher()
        watcherRetryAt = nil
        wake()
    }

    static func format(_ seconds: TimeInterval) -> String {
        seconds == seconds.rounded() ? String(Int(seconds)) : String(format: "%.1f", seconds)
    }
}
