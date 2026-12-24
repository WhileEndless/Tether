import Foundation
import os
import Observation
import SSHTransport
import TetherCore

/// Live system information for one host, shared by every view that shows it.
///
/// While at least one view is interested (`retain`/`release`), a single remote loop streams a
/// snapshot every few seconds over the shared ssh connection. Nothing runs when nobody looks.
@MainActor
@Observable
public final class RemoteMonitor {
    public struct Sample: Identifiable, Sendable {
        public var date: Date
        public var cpu: Double
        public var memory: Double
        public var gpu: Double?
        public var rx: Double?
        public var tx: Double?
        public var id: Date { date }
    }

    /// How this host is reached; replaced when the ssh settings change (the next probe uses it).
    public var executor: RemoteExecutor {
        // Settings changed (ssh program, connection sharing): its traffic view follows.
        didSet { traffic.executor = executor }
    }
    /// Traffic per process on this host (streamed only while someone looks).
    public let traffic: ProcessTraffic
    public struct StripGPU: Identifiable, Equatable, Sendable {
        public var id: Int { index }
        public var index: Int
        public var name: String
        public var utilizationPercent: Int?
        public var temperatureC: Int?
    }

    /// Rounded values shown by `HostStatusStrip`. Published only when a displayed value changes so
    /// identical samples never redraw the status bar.
    public struct StripSummary: Equatable, Sendable {
        public var cpuPercent: Int?
        public var cpuCount: Int
        public var memPercent: Int
        public var memUsedBytes: Int64
        public var memTotalBytes: Int64
        public var diskMount: String?
        public var diskPercent: Int?
        public var diskFreeBytes: Int64?
        public var load1Text: String?
        public var loadAllText: String?
        public var rxRate: Double?
        public var txRate: Double?
        public var gpus: [StripGPU]

        init(_ s: SystemSnapshot) {
            cpuPercent = s.cpuUsage.map { Int(($0 * 100).rounded()) }
            cpuCount = s.cpuCount
            memPercent = Int((s.memFraction * 100).rounded())
            // Round byte counts to 16 MiB buckets so tiny idle memory jitter does not trigger redraws.
            let memStep: Int64 = 16 * 1024 * 1024
            memUsedBytes = (s.memUsed / memStep) * memStep
            memTotalBytes = s.memTotal
            if let root = s.disks.first(where: { $0.mount == "/" }) ?? s.disks.first {
                diskMount = root.mount
                diskPercent = Int((root.fraction * 100).rounded())
                let free = root.availableKB * 1024
                let diskStep: Int64 = 64 * 1024 * 1024
                diskFreeBytes = (free / diskStep) * diskStep
            }
            if let first = s.load.first {
                load1Text = String(format: "%.2f", first)
                loadAllText = s.load.prefix(3).map { String(format: "%.2f", $0) }.joined(separator: " ")
            }
            if let net = s.networkRates {
                rxRate = Self.roundRate(net.rx)
                txRate = Self.roundRate(net.tx)
            }
            gpus = s.gpus.map { g in
                StripGPU(index: g.index, name: g.name,
                         utilizationPercent: g.utilization.map { Int(($0 * 100).rounded()) },
                         temperatureC: g.temperature.map { Int($0) })
            }
        }

        private static func roundRate(_ bytesPerSec: Double) -> Double {
            if bytesPerSec < 512 { return 0 }
            if bytesPerSec < 1024 * 1024 { return (bytesPerSec / 1024).rounded() * 1024 }
            return (bytesPerSec / (1024 * 1024) * 10).rounded() / 10 * (1024 * 1024)
        }
    }

    public private(set) var snapshot: SystemSnapshot?
    /// Rounded summary for `HostStatusStrip` (only mutates when a displayed value changes).
    public private(set) var stripSummary: StripSummary?
    /// Static / rarely changing host capabilities so `InspectorTabBar` and `CommandPanel` do not
    /// re-evaluate on every telemetry tick.
    public private(set) var hasGPUs = false
    public private(set) var hasContainerTool: Bool?
    public private(set) var hasKubernetesTool: Bool?
    public private(set) var cpuCount: Int = 0
    public private(set) var memTotal: Int64 = 0
    public private(set) var history: [Sample] = []
    public private(set) var processes: [ProcessEntry] = []
    public private(set) var gpuProcesses: [GPUProcess] = []
    public private(set) var logins: [LoginEntry] = []
    public private(set) var connections: [ConnectionEntry] = []
    public private(set) var services: [ServiceEntry] = []
    public private(set) var containers: [ContainerEntry] = []
    /// nil until loaded, or when the host has no Kubernetes client.
    public private(set) var kubernetes: Result<KubeCluster, KubeError>?
    public private(set) var kubernetesLoaded = false
    public private(set) var remoteSessions: [RemoteSessionEntry] = []
    /// Sockets the server listens on (for the ports overview and quick forwarding).
    public private(set) var listeningPorts: [ListeningSocket] = []
    public private(set) var logText = ""
    /// Why the last log could not be read; nil when it was.
    public private(set) var logError: String?
    public private(set) var error: String?
    public private(set) var isStreaming = false
    /// Latency of short commands over the shared connection (for hosts without a tmux session).
    public private(set) var commandLatency: Double?

    /// Published in 10 ms steps: a new value every few seconds that looks the same would redraw the
    /// host panel and status bar for nothing.
    private func noteCommandLatency(_ seconds: Double) {
        let rounded = (seconds * 100).rounded() / 100
        if commandLatency != rounded { commandLatency = rounded }
    }
    /// The host's platform, once known (Windows hosts have no load average, tmux, etc.).
    public private(set) var platform: RemotePlatform?

    @ObservationIgnored private var stream: RemoteStream?
    @ObservationIgnored private var sessionsRefreshing = false
    /// A fresh look was asked for while one was running (e.g. right after ending a session).
    @ObservationIgnored private var sessionsRefreshAgain = false
    @ObservationIgnored private var sessionsRefreshedAt: Date?
    @ObservationIgnored private var interest = 0
    @ObservationIgnored private var interval: TimeInterval = 3
    @ObservationIgnored private var restartTask: Task<Void, Never>?
    @ObservationIgnored private var pace = RetryPace()

    /// How long a panel waits before asking the host again: `base` while it answers, longer and
    /// longer while it does not (as the stream's own retries) — a host that went away is not asked
    /// every few seconds for as long as its panel is open; it is at once again when it answers.
    public func panelWait(_ base: TimeInterval) -> TimeInterval {
        guard pace.failures > 0 else { return base }
        return Backoff.delay(base: base, doublings: pace.failures, longest: max(RetryPace.longest, base), maxDoublings: 12)
    }
    @ObservationIgnored private var lastFrameAt: Date?
    /// The stream has sent nothing for a while (its connection may be gone): what is shown is from
    /// `staleSince`'s last frame, and the stream is started again.
    public private(set) var stale = false
    public var lastUpdate: Date? { lastFrameAt }
    @ObservationIgnored private var staleWatch: Task<Void, Never>?

    /// Watches a running stream: no frame for three intervals (at least 15 s, awake time) — it is
    /// marked stale and started again.
    private func watchForStaleness(_ s: RemoteStream) {
        staleWatch?.cancel()
        let limit = max(3 * interval, 15)
        staleWatch = Task { [weak self] in
            var quietSince = ProcessInfo.processInfo.systemUptime
            var lastSeen = self?.lastFrameAt
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(limit / 3))
                guard let self, self.stream === s, !self.paused else { return }
                if self.lastFrameAt != lastSeen { lastSeen = self.lastFrameAt; quietSince = ProcessInfo.processInfo.systemUptime; continue }
                // The user is answering a question for this host (its sign-in): not stale.
                let host = self.executor.target.key
                if AskPassBridge.shared.waitsOnUser(where: { HostLinks.sameServer($0, host) }) {
                    quietSince = ProcessInfo.processInfo.systemUptime
                    continue
                }
                guard ProcessInfo.processInfo.systemUptime - quietSince > limit else { continue }
                self.stale = true
                self.stopStream()
                // Started again like a stream that ended without data: later and later while the
                // server keeps not answering (`serverAnswered` starts it at once).
                guard self.interest > 0 else { return }
                let wait = self.pace.next(first: 5)
                self.restartTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(wait))
                    guard let self, !Task.isCancelled, self.interest > 0, self.stream == nil else { return }
                    self.startStream()
                }
                return
            }
        }
    }
    /// Demo data loaded: never contact the host.
    @ObservationIgnored private var frozen = false
    /// Whether a feature may run on this host (Settings ▸ Monitoring and the host's own choices).
    /// Nothing switched off is ever run; set by the app.
    @ObservationIgnored public var allows: (HostFeature) -> Bool = { _ in true }

    /// The switches changed: the live stream stops or starts to match at once.
    public func featuresChanged() {
        if !allows(.monitoring) { stopStream() } else if interest > 0 && stream == nil && !frozen && !paused { startStream() }
    }

    public init(executor: RemoteExecutor) {
        self.executor = executor
        traffic = ProcessTraffic(executor: executor)
    }

    // MARK: Interest

    /// A view starts showing this host's data. `detail`: the host panel (all of it, at the
    /// interval set); without one, only the status bar above the terminal shows the host, and a
    /// look every few seconds is enough (`stripInterval`).
    public func retain(interval: TimeInterval, detail: Bool = true) {
        interest += 1
        if detail { detailInterest += 1 }
        requested = max(interval, 1)
        if !hasActiveStream && !frozen && !paused && allows(.monitoring) { startStream() } else { intervalMayHaveChanged() }
    }

    /// The status bar alone (right inspector panel closed) looks much less often to keep idle CPU low.
    public static let stripInterval: TimeInterval = 15
    @ObservationIgnored private var detailInterest = 0
    @ObservationIgnored private var requested: TimeInterval = 3

    /// What the stream runs at for who is watching now.
    var wantedInterval: TimeInterval { detailInterest > 0 ? requested : max(requested, Self.stripInterval) }

    /// The panel opened or closed while streaming: the stream starts again at the pace now wanted.
    private func intervalMayHaveChanged() {
        guard hasActiveStream, wantedInterval != interval else { return }
        stopStream()
        if interest > 0 && !frozen && !paused && allows(.monitoring) { startStream() }
    }

    /// While paused (no window of the app is visible), nothing is streamed; the last data stays.
    public var paused = false {
        didSet {
            guard paused != oldValue else { return }
            traffic.paused = paused
            if paused { stopStream() } else if interest > 0 && !hasActiveStream && !frozen && allows(.monitoring) { startStream() }
        }
    }

    /// A view stops showing it. The stream ends shortly after the last one goes away.
    public func release(detail: Bool = true) {
        interest = max(interest - 1, 0)
        if detail { detailInterest = max(detailInterest - 1, 0) }
        guard interest == 0 else {
            // The panel went: the status bar goes on at its own pace, a moment later (switching
            // panel tabs gives it back right away).
            if detail, detailInterest == 0 {
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(5))
                    self?.intervalMayHaveChanged()
                }
            }
            return
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, self.interest == 0 else { return }
            self.stopStream()
        }
    }

    @ObservationIgnored private var localTask: Task<Void, Never>?
    private var hasActiveStream: Bool { stream != nil || localTask != nil }

    private func startStream() {
        guard !frozen, !paused, allows(.monitoring) else { return }
        restartTask?.cancel()
        if executor.target.isLocal {
            startLocalStream()
            return
        }
        let s = RemoteStream(separator: "@@end\n")
        let previous = OSAllocatedUnfairLock(initialState: snapshot)
        s.prepareRecord = { [weak self, weak s] text in
            let next = previous.withLock { previous in
                let next = ProbeParser.system(text, previous: previous)
                previous = next
                return next
            }
            return { [weak self, weak s] in
                guard let self, let s, self.stream === s, self.allows(.monitoring) else { return }
                self.apply(next)
            }
        }
        // `s` weakly: the stream keeps this closure, and a strong reference would keep the stream (its
        // ssh process and pipes) alive for ever.
        s.onEnd = { [weak self, weak s] status, err in
            guard let self, let s, self.stream === s else { return }
            self.stream = nil
            self.isStreaming = false
            self.stale = self.snapshot != nil
            // A network device or limited shell: nothing was sent, and nothing will be.
            if err.contains(RemoteExecutor.deviceMessage) { return }
            if status != 0 && status != 15, !err.isEmpty {
                self.error = err.split(separator: "\n").suffix(2).joined(separator: "\n")
            }
            // Keep data flowing while someone is watching (e.g. after a reconnect); a server that
            // keeps not answering is asked less often (`serverAnswered` asks again at once).
            if self.interest > 0 {
                let wait = self.pace.next(first: 5)
                self.restartTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(wait))
                    guard let self, !Task.isCancelled, self.interest > 0, self.stream == nil else { return }
                    self.startStream()
                }
            }
        }
        stream = s
        stale = snapshot != nil
        isStreaming = true
        interval = wantedInterval
        let executor = self.executor
        let interval = self.interval
        Task { [weak self] in
            // A terminal may be logging in to this host right now: stream over its connection.
            // Wait for a login to this host in progress, shared connection or not: its host-key
            // question is answered once, and known_hosts has the key when this ssh starts.
            await ConnectionGate.shared.waitForTurn(executor.target.key)
            let platform = await executor.resolvedPlatform(quiet: true)
            guard let self, self.stream === s else { return }
            // The host needs a password and no tab has signed in: nothing is started (see
            // BackgroundSignIn); the panel says so and tries again while someone watches.
            guard await executor.backgroundWorkAllowed() else { s.onEnd?(255, executor.backgroundWaitingMessage); return }
            guard self.stream === s else { return }
            self.platform = platform
            s.start(executor: executor, script: RemoteScript(ProbeScripts.systemStream, windows: WindowsProbeScripts.systemStream),
                    platform: platform, arguments: [String(Int(interval))], purpose: "monitor")
            // From now on (not while it waited its turn behind a sign-in): a stream that goes quiet
            // is started again.
            self.watchForStaleness(s)
        }
    }

    /// A terminal to this host connected: a stream waiting to try again starts now.
    public func serverAnswered() {
        pace.reset()
        traffic.serverAnswered()
        guard stream == nil, interest > 0, restartTask != nil else { return }
        restartTask?.cancel()
        restartTask = nil
        startStream()
    }

    private func startLocalStream() {
        localTask?.cancel()
        staleWatch?.cancel()
        staleWatch = nil
        interval = wantedInterval
        isStreaming = true
        stale = snapshot != nil
        let stepSeconds = max(Int(interval), 1)
        let diskPeriod = detailInterest > 0 ? 30 : 60
        let diskEvery = max((diskPeriod + stepSeconds - 1) / stepSeconds, 1)
        localTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                guard let self, !self.frozen, !self.paused, self.allows(.monitoring) else { break }
                let prev = self.snapshot
                let includeStatic = tick == 0
                let includeDisks = tick % diskEvery == 0
                let next = await Task.detached(priority: .utility) {
                    LocalSystemSampler.sample(previous: prev, includeStatic: includeStatic, includeDisks: includeDisks)
                }.value
                guard !Task.isCancelled, !self.frozen, self.allows(.monitoring) else { break }
                self.apply(next)
                tick += 1
                try? await Task.sleep(for: .seconds(stepSeconds))
            }
            if let self, !Task.isCancelled {
                self.isStreaming = false
                self.localTask = nil
            }
        }
    }

    private func stopStream() {
        restartTask?.cancel()
        restartTask = nil
        staleWatch?.cancel()
        staleWatch = nil
        localTask?.cancel()
        localTask = nil
        stream?.stop()
        stream = nil
        isStreaming = false
        stale = snapshot != nil
    }

    private func apply(_ snap: SystemSnapshot) {
        snapshot = snap
        let nextSummary = StripSummary(snap)
        if stripSummary != nextSummary { stripSummary = nextSummary }
        let gpusPresent = !snap.gpus.isEmpty
        if hasGPUs != gpusPresent { hasGPUs = gpusPresent }
        if hasContainerTool != snap.hasContainerTool { hasContainerTool = snap.hasContainerTool }
        if hasKubernetesTool != snap.hasKubernetesTool { hasKubernetesTool = snap.hasKubernetesTool }
        if cpuCount != snap.cpuCount { cpuCount = snap.cpuCount }
        if memTotal != snap.memTotal { memTotal = snap.memTotal }
        if error != nil { error = nil }
        pace.reset()
        let gpu = snap.gpus.compactMap(\.utilization).max()
        let net = snap.networkRates
        history.append(Sample(date: snap.timestamp, cpu: snap.cpuUsage ?? 0, memory: snap.memFraction, gpu: gpu,
                              rx: net?.rx, tx: net?.tx))
        if history.count > 200 { history.removeFirst(history.count - 200) }
        lastFrameAt = Date()
        if stale { stale = false }
    }

    /// One-off refresh (e.g. the Retry button).
    public func refresh(firstSample: Bool = false) async {
        guard !frozen, allows(.monitoring) else { return }
        pace.reset()
        let activeStream = stream
        let start = Date()
        if executor.target.isLocal {
            let previous = snapshot
            let next = await Task.detached(priority: .utility) {
                LocalSystemSampler.sample(previous: previous, includeStatic: true, includeDisks: true)
            }.value
            guard !frozen, allows(.monitoring) else { return }
            apply(next)
            if interest > 0 && localTask == nil { startStream() }
            return
        }
        do {
            let text = try await executor.output(RemoteScript(ProbeScripts.system, windows: WindowsProbeScripts.system), arguments: ["1"], timeout: 20, purpose: "monitor")
            guard activeStream === stream, !frozen, allows(.monitoring) else { return }
            noteCommandLatency(Date().timeIntervalSince(start))
            let previous = snapshot
            let next = await Task.detached { ProbeParser.system(text, previous: previous) }.value
            guard activeStream === stream, !frozen, allows(.monitoring), (lastUpdate ?? .distantPast) <= start else { return }
            apply(next)
        } catch {
            guard activeStream === stream, !frozen, allows(.monitoring), (lastUpdate ?? .distantPast) <= start else { return }
            self.error = error.localizedDescription
        }
        if interest > 0 && stream == nil { startStream() }
    }

    // MARK: On-demand data

    /// Tracks whether containers were checked at least once so `refreshListeningPorts` does not
    /// repeatedly spawn `docker`/`podman` every 10 s forever on hosts with 0 containers.
    @ObservationIgnored private var containersChecked = false

    // Panels that refresh over and over skip their rounds while no window is visible (`paused`);
    // one-time loads (and the agent status behind notifications) always run.
    public func refreshProcesses() async {
        guard !frozen, !paused, allows(.processesPanel) else { return }
        if let text = try? await executor.output(RemoteScript(ProbeScripts.processes, windows: WindowsProbeScripts.processes), timeout: 20, purpose: "monitor") {
            let parsed = await Task.detached(priority: .utility) { ProbeParser.processes(text) }.value
            if parsed != processes { processes = parsed }
        }
    }

    public func refreshListeningPorts() async {
        guard !frozen, !paused, allows(.portsPanel), allows(.monitoring) else { return }
        if let text = try? await executor.output(RemoteScript(ProbeScripts.listening, windows: WindowsProbeScripts.listening), timeout: 20, purpose: "monitor") {
            if containers.isEmpty && !containersChecked { await refreshContainers() }
            let snapshotContainers = containers
            let parsed = await Task.detached(priority: .utility) { ProbeParser.listening(text, containers: snapshotContainers) }.value
            if parsed != listeningPorts { listeningPorts = parsed }
        }
    }

    public func refreshGPUProcesses() async {
        guard !frozen, !paused, allows(.gpuPanel) else { return }
        if let text = try? await executor.output(RemoteScript(ProbeScripts.gpuProcesses, windows: WindowsProbeScripts.gpuProcesses), timeout: 20, purpose: "monitor") {
            let parsed = await Task.detached(priority: .utility) { ProbeParser.gpuProcesses(text) }.value
            if parsed != gpuProcesses { gpuProcesses = parsed }
        }
    }

    public func refreshConnections() async {
        guard !frozen, !paused, allows(.networkPanel) else { return }
        if let text = try? await executor.output(RemoteScript(ProbeScripts.connections, windows: WindowsProbeScripts.connections), timeout: 20, purpose: "monitor") {
            let parsed = await Task.detached(priority: .utility) { ProbeParser.connections(text) }.value
            if parsed.logins != logins { logins = parsed.logins }
            if parsed.connections != connections { connections = parsed.connections }
        }
    }

    public func refreshServices() async {
        guard !frozen, !paused, allows(.servicesPanel) else { return }
        if let text = try? await executor.output(RemoteScript(ProbeScripts.services, windows: WindowsProbeScripts.services), timeout: 20, purpose: "monitor") {
            let parsed = await Task.detached(priority: .utility) { ProbeParser.services(text) }.value
            if parsed != services { services = parsed }
        }
    }

    public func refreshContainers() async {
        guard !frozen, !paused, allows(.containersPanel) else { return }
        containersChecked = true
        if let text = try? await executor.output(RemoteScript(ProbeScripts.containers, windows: WindowsProbeScripts.containers), timeout: 20, purpose: "monitor") {
            let parsed = await Task.detached(priority: .utility) { ProbeParser.containers(text) }.value
            if parsed != containers { containers = parsed }
        }
    }

    public func refreshKubernetes() async {
        guard !frozen, !paused, allows(.kubernetesPanel) else { return }
        if let text = try? await executor.output(RemoteScript(KubeScripts.list, windows: KubeScripts.listWindows),
                                                 timeout: 30, purpose: "monitor") {
            let parsed = await Task.detached(priority: .utility) { ProbeParser.kubernetes(text) }.value
            kubernetes = parsed
        }
        kubernetesLoaded = true
    }

    /// logs / describe / delete for a pod. Returns the output (or the error).
    public func kubernetes(_ action: String, _ pod: KubePod) async -> (ok: Bool, output: String) {
        // The tool name came from the host: only a known client is ever run.
        guard case .success(let cluster)? = kubernetes, KubeScripts.tools.contains(cluster.tool),
              ["logs", "describe", "delete"].contains(action) else { return (false, "Not available.") }
        let r = await executor.run(RemoteScript(KubeScripts.action, windows: KubeScripts.actionWindows),
                                   arguments: [cluster.tool, action, pod.namespace, pod.name], timeout: 60, purpose: "kubernetes")
        if action == "delete" { await refreshKubernetes() }
        return (r.succeeded, r.output + r.errorOutput)
    }

    /// Lists the host's tmux/screen sessions and what runs in them. One look at a time per host;
    /// with `maxAge`, a list younger than that is kept (several views ask on their own schedules).
    /// Called after every look at the server sessions (the app names tabs after coding agents; it
    /// changes nothing when nothing changed).
    @ObservationIgnored public var onRemoteSessions: (([RemoteSessionEntry]) -> Void)?

    public func refreshRemoteSessions(maxAge: TimeInterval = 0) async {
        guard !frozen, allows(.serverSessions) || allows(.sessionsPanel) || allows(.agentStatus) else { return }
        if sessionsRefreshing {
            // The running look may have started before the change the caller knows about.
            if maxAge == 0 { sessionsRefreshAgain = true }
            return
        }
        if maxAge > 0, let at = sessionsRefreshedAt, Date().timeIntervalSince(at) < maxAge { return }
        sessionsRefreshing = true
        repeat {
            sessionsRefreshAgain = false
            await lookAtRemoteSessions()
        } while sessionsRefreshAgain && !frozen
        sessionsRefreshing = false
    }

    private func lookAtRemoteSessions() async {
        let start = Date()
        // A few MB at most: the script bounds its lines, and a server that prints more anyway is not read.
        if let text = try? await executor.output(RemoteScript(ProbeScripts.remoteSessions, windows: WindowsProbeScripts.remoteSessions), timeout: 20, purpose: "monitor",
                                                 maxOutput: 4 << 20) {
            noteCommandLatency(Date().timeIntervalSince(start))
            sessionsRefreshedAt = Date()
            // Parse off `@MainActor`; unchanged lists are not assigned so observers (the sidebar)
            // are not redrawn for nothing.
            let found = await Task.detached(priority: .utility) { ProbeParser.remoteSessions(text) }.value
            if found != remoteSessions { remoteSessions = found }
            onRemoteSessions?(found)
        }
    }

    /// Reads the details of one tmux or screen session on demand (the terminal footer's Session
    /// Info popover). Nil when the host cannot tell or monitoring is switched off.
    public func sessionDetails(kind: RemoteSessionEntry.Kind, name: String) async -> RemoteSessionEntry? {
        guard !frozen, allows(.monitoring), !name.isEmpty else { return nil }
        guard let text = try? await executor.output(RemoteScript(ProbeScripts.sessionDetails),
                                                    arguments: [kind.rawValue, name], timeout: 10,
                                                    purpose: "monitor", stopOnCancel: true) else { return nil }
        return await Task.detached(priority: .utility) { ProbeParser.sessionDetails(text) }.value
    }

    public func loadLogs(_ source: LogSource, lines: Int, level: LogLevel = .all) async {
        guard !frozen, allows(.logsPanel) else { return }
        let (script, args) = ProbeScripts.logs(source, lines: lines, level: level)
        let windowsArgs = [WindowsProbeScripts.logName(source), String(max(lines, 10)), level.rawValue]
        do {
            let platform = await executor.resolvedPlatform()
            logText = try await executor.output(RemoteScript(script, windows: WindowsProbeScripts.logs),
                                                arguments: platform.isWindows ? windowsArgs : args, timeout: 30, purpose: "logs")
            logError = nil
        } catch {
            // What was shown stays (a follow that fails once does not wipe it); the error says why.
            logError = error.localizedDescription
            self.error = error.localizedDescription
        }
    }

    public func serviceLogs(_ unit: String, lines: Int) async -> String {
        (try? await executor.output(RemoteScript(#"journalctl -u "$1" -n "$2" --no-pager -o short-iso 2>&1"#,
                                                 windows: WindowsProbeScripts.serviceLogs),
                                    arguments: [unit, String(lines)], timeout: 30, purpose: "logs")) ?? ""
    }

    /// The name the host gives an address (for "where does this connection go"); nil when it has none.
    public func hostName(of address: String) async -> String? {
        guard !frozen, !address.isEmpty, address != "*" else { return nil }
        let r = await executor.run(RemoteScript(ProbeScripts.reverseLookup, windows: WindowsProbeScripts.reverseLookup),
                                   arguments: [address], timeout: 10, purpose: "monitor")
        let name = r.output.split(whereSeparator: \.isNewline).first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        return name.isEmpty || name == address ? nil : name
    }

    /// Stops a running command and everything it started (`ProbeScripts.stopCommand`). Returns a
    /// message when something could not be stopped, nil when all of it ended.
    public func stopCommand(_ processes: [CommandProcess], shellPid: Int?, signal: String) async -> String? {
        guard !frozen, let leader = processes.first else { return nil }
        let args = [signal, String(shellPid ?? 0), leader.group.map(String.init) ?? ""] + processes.map { String($0.pid) }
        let r = await executor.run(RemoteScript(ProbeScripts.stopCommand, windows: WindowsProbeScripts.stopCommand),
                                   arguments: args, timeout: 20, purpose: "kill")
        guard r.succeeded else {
            let msg = DiagnosticLog.tail(r.errorOutput)
            return msg.isEmpty ? "Stopping failed with code \(r.status)." : msg
        }
        let alive = r.output.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("alive ") }.count
        guard alive > 0 else { return nil }
        return signal == "KILL"
            ? "\(alive) process\(alive == 1 ? "" : "es") could not be stopped (owned by another user, e.g. started with sudo)."
            : "\(alive) process\(alive == 1 ? "" : "es") still running after \(signal) — use Kill to end them at once."
    }

    /// Sends a signal to a remote process. Returns an error message on failure.
    public func signal(_ pid: Int, signal: String) async -> String? {
        let r = await executor.run(RemoteScript(ProbeScripts.kill, windows: WindowsProbeScripts.kill), arguments: [signal, String(pid)], timeout: 15, purpose: "kill")
        if r.succeeded {
            await refreshProcesses()
            return nil
        }
        let msg = r.errorOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        return msg.isEmpty ? "kill failed with code \(r.status)" : msg
    }

    /// start / stop / restart a service. Returns an error message on failure.
    public func service(_ action: String, _ unit: String) async -> String? {
        let r = await executor.run(RemoteScript(ProbeScripts.serviceAction, windows: WindowsProbeScripts.serviceAction), arguments: [action, unit], timeout: 60, purpose: "service")
        await refreshServices()
        if r.succeeded { return nil }
        let msg = r.errorOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        return msg.contains("password is required") || msg.contains("a password")
            ? "Needs root: passwordless sudo is not available for this user." : (msg.isEmpty ? "Failed (\(r.status))" : msg)
    }

    /// start / stop / restart / logs for a container. Returns output (logs) or an error.
    public func container(_ action: String, _ c: ContainerEntry) async -> (ok: Bool, output: String) {
        let r = await executor.run(RemoteScript(ProbeScripts.containerAction, windows: WindowsProbeScripts.containerAction), arguments: [c.engine, action, c.id],
                                   timeout: 60, purpose: "containers")
        if action != "logs" { await refreshContainers() }
        return (r.succeeded, r.output + r.errorOutput)
    }

    /// Drops a server session from the list right away (it was just ended); a refresh confirms it.
    public func forgetRemoteSession(named name: String) {
        remoteSessions.removeAll { $0.name == name }
    }

    /// Ends a session the user chose on the server. Whether it is gone afterwards.
    @discardableResult
    public func killRemoteSession(_ entry: RemoteSessionEntry) async -> Bool {
        let ended = await end(entry, unlessAttached: false)
        await refreshRemoteSessions()
        return ended
    }

    /// Ends these sessions on the server (the caller chose them: never "every Tether session",
    /// which on a shared account would include other people's). One somebody attached to since the
    /// list was read is left alone. Returns the names of those that are gone now.
    @discardableResult
    public func endSessions(_ entries: [RemoteSessionEntry]) async -> Set<String> {
        var ended = Set<String>()
        for e in entries where await end(e, unlessAttached: true) { ended.insert(e.name) }
        await refreshRemoteSessions()
        return ended
    }

    private func end(_ entry: RemoteSessionEntry, unlessAttached: Bool) async -> Bool {
        let r = await executor.run(RemoteScript(entry.kind == .tmux ? Self.endTmux : Self.endScreen),
                                   arguments: [entry.name, unlessAttached ? "1" : "0"], timeout: 15, purpose: "sessions")
        return r.succeeded
    }

    /// `$1` the session, `$2` 1 to leave it alone while a client is attached. Exit 0 only when it is
    /// gone afterwards.
    static let endTmux = #"""
command -v tmux >/dev/null 2>&1 || exit 2
if [ "$2" = 1 ] && [ -n "$(tmux list-clients -t "=$1" 2>/dev/null)" ]; then exit 3; fi
tmux kill-session -t "=$1" 2>/dev/null
tmux has-session -t "=$1" 2>/dev/null && exit 1
exit 0
"""#

    static let endScreen = #"""
export LC_ALL=C
command -v screen >/dev/null 2>&1 || exit 2
listed() { screen -ls 2>/dev/null | N="$1" A="$2" awk 'BEGIN { n = ENVIRON["N"] } { i = index($1, "."); if (i && substr($1, i + 1) == n && (ENVIRON["A"] == "" || $0 ~ /Attached/)) f = 1 } END { exit !f }'; }
if [ "$2" = 1 ] && listed "$1" attached; then exit 3; fi
screen -S "$1" -X quit >/dev/null 2>&1
for i in 1 2 3; do
  listed "$1" "" || exit 0
  sleep 1
done
exit 1
"""#

    #if DEBUG
    /// Debug builds only: fills the monitor with prepared probe output (in the real probe formats,
    /// so the real parsers run) and stops it from contacting the host. Used for demo screenshots.
    public func loadDemo(_ demo: DemoData) {
        frozen = true
        stopStream()
        var snap = ProbeParser.system(demo.systemFrame, previous: nil)
        for i in snap.interfaces.indices {
            if let r = demo.rates[snap.interfaces[i].name] { snap.interfaces[i].rxRate = r.rx; snap.interfaces[i].txRate = r.tx }
        }
        snap.cpuUsage = demo.history.last?.cpu
        snapshot = snap
        stripSummary = StripSummary(snap)
        hasGPUs = !snap.gpus.isEmpty
        hasContainerTool = snap.hasContainerTool
        hasKubernetesTool = snap.hasKubernetesTool
        cpuCount = snap.cpuCount
        memTotal = snap.memTotal
        let now = Date()
        history = demo.history.enumerated().map { i, h in
            Sample(date: now.addingTimeInterval(Double(i - demo.history.count) * 5), cpu: h.cpu, memory: h.memory,
                   gpu: h.gpu, rx: h.rx, tx: h.tx)
        }
        containers = ProbeParser.containers(demo.containers)
        processes = ProbeParser.processes(demo.processes)
        services = ProbeParser.services(demo.services)
        listeningPorts = ProbeParser.listening(demo.listening, containers: containers)
        let parsed = ProbeParser.connections(demo.connections)
        logins = parsed.logins
        connections = parsed.connections
        remoteSessions = ProbeParser.remoteSessions(demo.remoteSessions)
        gpuProcesses = ProbeParser.gpuProcesses(demo.gpuProcesses)
        logText = demo.logs
        commandLatency = demo.latency
        error = nil
    }

    public struct DemoData {
        public var systemFrame = ""
        public var rates: [String: (rx: Double, tx: Double)] = [:]
        public var history: [(cpu: Double, memory: Double, gpu: Double?, rx: Double?, tx: Double?)] = []
        public var processes = ""
        public var services = ""
        public var containers = ""
        public var listening = ""
        public var connections = ""
        public var remoteSessions = ""
        public var gpuProcesses = ""
        public var logs = ""
        public var latency: Double?
        public init() {}
    }
    #endif
}
