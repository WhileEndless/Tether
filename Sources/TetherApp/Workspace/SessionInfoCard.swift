import SwiftUI
import TetherCore
import MonitorKit
import SessionKit

/// Session details shown in the popover opened from the terminal footer's persistence label:
/// local tab metadata, the persistence backend, and what the server reports about a tmux or screen
/// session. The remote query starts only when the popover appears (a click).
struct SessionInfoCard: View {
    let monitor: RemoteMonitor
    let session: TerminalSession

    @State private var remote: RemoteSessionEntry?
    @State private var loading = false
    @State private var failed = false

    private var isWindows: Bool { monitor.platform?.isWindows ?? false }

    /// The backend the tab runs on; while connecting, the requested persistence stands in.
    private var kind: RemoteSessionEntry.Kind? {
        switch session.persistence {
        case .tmux: .tmux
        case .screen: .screen
        case .plain: nil
        case .unknown:
            switch session.descriptor.persistence {
            case .tmux: .tmux
            case .screen: .screen
            case .auto, .off: nil
            }
        }
    }

    private var remoteName: String { session.descriptor.remoteSessionName }

    private var canQuery: Bool {
        kind != nil && !remoteName.isEmpty && session.phase.isOnline && !isWindows
    }

    private var requestKey: String {
        guard canQuery, let kind else { return "" }
        return kind.rawValue + "|" + remoteName
    }

    /// The server details, from the query or the monitor's last session list while it loads.
    private var entry: RemoteSessionEntry? {
        guard session.phase.isOnline, let kind, !remoteName.isEmpty else { return nil }
        return remote ?? monitor.remoteSessions.first { $0.kind == kind && $0.name == remoteName }
    }

    private var backendTitle: String {
        if let kind { return kind == .tmux ? "tmux" : "GNU screen" }
        if isWindows { return "Windows shell" }
        if session.persistence == .plain { return "Plain shell" }
        switch session.descriptor.persistence {
        case .off: return "Plain shell"
        case .auto: return "Automatic"
        case .tmux: return "tmux"
        case .screen: return "GNU screen"
        }
    }

    private var statusText: String {
        switch session.phase {
        case .connecting: return "Connecting"
        case .online: return "Online"
        case .waiting(let attempt, _): return "Reconnecting (attempt \(attempt))"
        case .suspended: return "Suspended"
        case .dead(let reason):
            let cleaned = DisplayText.clean(reason, limit: 120)
            return cleaned.isEmpty ? "Ended" : cleaned
        }
    }

    private var serverCreatedText: String {
        if let created = entry?.created { return dateText(created) }
        if isWindows { return "Not available on Windows" }
        if !session.phase.isOnline { return "Not connected" }
        return loading ? "Looking…" : "—"
    }

    var body: some View {
        Card(title: "Session Info") {
            VStack(alignment: .leading, spacing: 6) {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                    row("Session", session.displayTitle, limit: 2)
                    row("Type", backendTitle)
                    if kind != nil, !remoteName.isEmpty {
                        row("Server session", DisplayText.clean(remoteName, limit: 120), limit: 1, monospaced: true)
                    }
                    row("Tab created", dateText(session.descriptor.createdAt))
                    if kind != nil, !remoteName.isEmpty {
                        row("Server created", serverCreatedText)
                    }
                    if let entry {
                        row("Attached", entry.attached ? "Yes" : "No")
                        if let windows = entry.windows {
                            row("Windows", String(windows))
                        }
                        if let last = entry.lastActivity {
                            row("Last activity", dateText(last))
                        }
                    }
                    GridRow {
                        Text("Status").foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            StatusDot(phase: session.phase, size: 7)
                            Text(statusText).textSelection(.enabled).lineLimit(2)
                        }
                    }
                }
                .uiFont(.callout)
                if failed && session.phase.isOnline && entry?.created == nil {
                    Text("The host did not report this session's details.")
                        .uiFont(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .task(id: requestKey) { await load() }
    }

    private func row(_ k: String, _ v: String, limit: Int = 1, monospaced: Bool = false) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary)
            Text(v)
                .textSelection(.enabled)
                .lineLimit(limit)
                .truncationMode(.middle)
                .font(monospaced ? .system(.callout, design: .monospaced) : .callout)
        }
    }

    private func dateText(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    private func load() async {
        guard canQuery, let kind else {
            remote = nil
            loading = false
            failed = false
            return
        }
        loading = true
        failed = false
        let found = await monitor.sessionDetails(kind: kind, name: remoteName)
        guard !Task.isCancelled else { return }
        remote = found
        failed = found == nil
        loading = false
    }
}
