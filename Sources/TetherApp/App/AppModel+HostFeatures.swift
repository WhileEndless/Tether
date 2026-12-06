import Foundation
import TetherCore
import MonitorKit
import SessionKit
import SSHTransport

/// What may run on, or show for, each host (see `HostFeature`): the system setting, the host's own
/// choice, and the one place every subsystem asks.
extension AppModel {
    func feature(_ f: HostFeature, for target: ConnectionTarget) -> (on: Bool, origin: HostFeatureOrigin) {
        if f.needsScripts, isDevice(target) { return (false, .unsupported) }
        return settings.isEnabled(f, host: metadata(for: target.key).features)
    }

    // MARK: Network devices and limited shells

    /// Tether sends this host nothing but the terminal's login (see `ShellAccess`).
    func isDevice(_ target: ConnectionTarget) -> Bool {
        !target.isLocal && PlatformCache.shared.isDevice(target.key)
    }

    /// The user's choice of how Tether may use a host (host editor ▸ Shell).
    func shellAccess(for target: ConnectionTarget) -> ShellAccess {
        metadata(for: target.key).shellAccess ?? .automatic
    }

    func setShellAccess(_ access: ShellAccess, for target: ConnectionTarget) {
        updateMetadata(for: target.key) { $0.shellAccess = access == .automatic ? nil : access }
        PlatformCache.shared.setAccess(access, for: target.key)
        hostFeaturesChanged(target)
    }

    /// What was found on first contact, for the host editor ("Detected: …").
    func detectedShell(for target: ConnectionTarget) -> String? {
        if metadata(for: target.key).detectedDevice == true { return "a network device or limited shell" }
        return PlatformCache.shared.cached(target.key)?.title
    }

    func isEnabled(_ f: HostFeature, for target: ConnectionTarget) -> Bool { feature(f, for: target).on }

    /// The host's own choice (nil: it follows the system setting).
    func hostChoice(_ f: HostFeature, for target: ConnectionTarget) -> Bool? {
        metadata(for: target.key).features?[f.rawValue]
    }

    func setHostChoice(_ f: HostFeature, for target: ConnectionTarget, _ value: Bool?) {
        updateMetadata(for: target.key) { m in
            var own = m.features ?? [:]
            own[f.rawValue] = value
            m.features = own.isEmpty ? nil : own
        }
        hostFeaturesChanged(target)
    }

    /// Turns a feature on or off system-wide.
    func setSystemFeature(_ f: HostFeature, _ on: Bool) {
        settings.setEnabled(f, on)
        settingsChanged()
    }

    /// Everything that runs for the host follows the switches at once.
    func hostFeaturesChanged(_ target: ConnectionTarget) {
        monitors[target.key]?.featuresChanged()
        applyCommandSettings()
        for s in sessions.sessions(for: target.key) { applyAgentSettings(to: s) }
    }

    /// Whether the host panel shows a tab: switched on, and — for GPU, containers and
    /// Kubernetes — the host has what it needs (unless the host turned the tab on itself).
    func showsPanel(_ tab: InspectorTab, for target: ConnectionTarget, monitor: RemoteMonitor) -> Bool {
        let f = tab.feature
        guard isEnabled(f, for: target) else { return false }
        switch tab {
        case .gpu:
            return monitor.hasGPUs
        case .ports:
            return !target.isLocal          // forwards go through a server: none for this Mac itself
        case .containers, .kubernetes:
            guard settings.hideAbsentToolPanels, hostChoice(f, for: target) != true else { return true }
            let has = tab == .containers ? monitor.hasContainerTool : monitor.hasKubernetesTool
            return has ?? true          // not known yet: shown
        default:
            return true
        }
    }
}

extension InspectorTab {
    var feature: HostFeature {
        switch self {
        case .overview: .overviewPanel
        case .command: .commandPanel
        case .processes: .processesPanel
        case .gpu: .gpuPanel
        case .services: .servicesPanel
        case .containers: .containersPanel
        case .kubernetes: .kubernetesPanel
        case .files: .filesPanel
        case .ports: .portsPanel
        case .logs: .logsPanel
        case .connections: .networkPanel
        case .sessions: .sessionsPanel
        }
    }
}

// MARK: Coding agents

extension AppModel {
    /// Hosts with a tab running a coding agent: their agents' status is looked at every few
    /// seconds (Settings ▸ Monitoring), so a plan approval or a question is noticed in any tab —
    /// not only on the host shown. Other hosts get nothing extra.
    func startAgentWatch() {
        guard agentWatch == nil else { return }
        agentWatch = Task { @MainActor [weak self] in
            var lastPollByHost: [String: Date] = [:]
            while !Task.isCancelled {
                guard let self else { return }
                let interval = max(self.settings.agentPollInterval, 2)
                if self.isAsleep {
                    try? await Task.sleep(for: .seconds(max(interval, 10)))
                    continue
                }
                let now = Date()
                // Classify each host with an online tmux agent tab: active (working or recent I/O)
                // polls at `interval`; completely idle agent tabs relax to `idleInterval` (≥ 20 s)
                // to avoid constant `tmux`/`ps`/`lsof`/`sqlite3` subprocesses while staring at idle TUIs.
                var hosts: [String: (target: ConnectionTarget, active: Bool)] = [:]
                for s in self.sessions.sessions where s.phase.isOnline && s.persistence == .tmux && self.runsAgent(s) {
                    let t = s.descriptor.target
                    guard self.isEnabled(.agentStatus, for: t) else { continue }
                    let recentIO = s.outputActive
                        || now.timeIntervalSince(s.lastInputAt) < 20
                        || now.timeIntervalSince(s.lastVisibleOutputAt) < 20
                    let working = AgentActivity.isWorking(reported: s.agent?.activity, outputActive: s.outputActive)
                    let active = recentIO || working || s.agent == nil
                    if let existing = hosts[t.key] {
                        hosts[t.key] = (t, existing.active || active)
                    } else {
                        hosts[t.key] = (t, active)
                    }
                }
                // Drop stale keys for closed hosts.
                lastPollByHost = lastPollByHost.filter { hosts[$0.key] != nil }
                let idleInterval = max(interval * 4, 20)
                var hasActiveHost = false
                for (key, info) in hosts {
                    if info.active { hasActiveHost = true }
                    let hostInterval = info.active ? interval : idleInterval
                    if let last = lastPollByHost[key], now.timeIntervalSince(last) < hostInterval - 0.5 {
                        continue
                    }
                    lastPollByHost[key] = now
                    let monitor = self.monitor(for: info.target)
                    Task { @MainActor in await monitor.refreshRemoteSessions(maxAge: hostInterval - 1) }
                }
                let sleepSeconds: TimeInterval = if hosts.isEmpty {
                    max(interval, 10)
                } else if hasActiveHost {
                    interval
                } else {
                    min(interval * 2, 10)
                }
                try? await Task.sleep(for: .seconds(sleepSeconds))
            }
        }
    }

    /// The agent and tab-activity settings a session follows.
    func applyAgentSettings(to s: TerminalSession) {
        let target = s.descriptor.target
        s.agentStatusEnabled = isEnabled(.agentStatus, for: target)
        s.notifyAgentWaiting = settings.notifyAgentWaiting && s.agentStatusEnabled
        s.notifyAgentDone = settings.notifyAgentDone && s.agentStatusEnabled
        s.outputQuietDelay = max(settings.workingQuietDelay, 1)
    }

    /// A coding agent runs in the session's terminal, as far as Tether knows (including Node/Python
    /// runtime wrappers whose actual script name is discovered by the host tmux probe).
    func runsAgent(_ s: TerminalSession) -> Bool {
        if s.agent != nil || s.agentTitle != nil { return true }
        if let fg = s.foregroundName, AgentKind(program: fg) != nil || AgentKind.isRuntimeWrapper(fg) { return true }
        if let line = commandSamplers[s.id]?.leaderCommandLine, AgentKind.from(commandLine: line) != nil {
            return true
        }
        return false
    }

    /// The agent a session's tab shows (its symbol), if any.
    /// The container tool in the terminal's foreground, and what it is doing (from its command line
    /// when the command watcher has it).
    func containerTool(of s: TerminalSession) -> (kind: ToolKind, doing: String?)? {
        guard settings.showToolIcons else { return nil }
        let line = commandSamplers[s.id]?.leaderCommandLine
        guard let program = s.foregroundName ?? line.flatMap({ $0.split(separator: " ").first.map(String.init) }),
              let kind = ToolKind(program: program, commandLine: line) else { return nil }
        return (kind, ToolKind.doing(line))
    }

    func agentKind(of s: TerminalSession) -> AgentKind? {
        guard settings.showAgentIcons else { return nil }
        if let kind = s.agent?.kind { return kind }
        if let fg = s.foregroundName, let kind = AgentKind(program: fg) { return kind }
        if let line = commandSamplers[s.id]?.frame?.leader?.commandLine {
            return AgentKind.from(commandLine: line)
        }
        return nil
    }
}
