import SwiftUI
import TetherCore
import SessionKit
import MonitorKit
import SSHTransport

/// A thin live bar above the terminal: CPU, memory, disk, load, network, GPU and latency.
/// It adapts to the width (full → compact → essentials) instead of truncating labels.
/// Clicking an item opens the matching tab of the host panel.
struct HostStatusStrip: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowState.self) private var state
    let session: TerminalSession

    private enum Density { case full, compact, minimal }

    /// The bar's width, measured once per resize. Picking the density from it (instead of
    /// ViewThatFits) means each update lays out one row, not three.
    @State private var width: CGFloat = 1000

    private var density: Density {
        width >= 920 ? .full : width >= 620 ? .compact : .minimal
    }

    var body: some View {
        let monitor = model.monitor(for: session.descriptor.target)
        Group {
            if let s = monitor.stripSummary {
                // The row is an overlay of a flexible, empty container: the container's width is
                // measured, and the row can never change it (no layout feedback loop).
                Color.clear
                    .frame(maxWidth: .infinity)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { width = $0 }
                    .overlay(alignment: .leading) { row(s, monitor, density) }
                    .clipped()
                    // Not updated for a while (its connection may be gone): shown faded, with when.
                    .opacity(monitor.stale ? 0.45 : 1)
                    .help(monitor.stale ? "Not updated since \(monitor.lastUpdate?.formatted(date: .omitted, time: .standard) ?? "a while"); reconnecting" : "")
            } else {
                HStack {
                    let signIn = monitor.error?.hasPrefix(BackgroundSignIn.marker) == true
                    Label(monitor.error == nil ? "Loading host status…" : signIn ? "Sign in to see host status" : "Host status unavailable",
                          systemImage: signIn ? "lock" : "gauge.with.dots.needle.0percent")
                        .foregroundStyle(.secondary)
                        .help(monitor.error ?? "")
                    Spacer()
                }
            }
        }
        .buttonStyle(.plain)
        .font(.caption.monospacedDigit())
        .lineLimit(1)
        .padding(.horizontal, 12)
        .frame(height: 24)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .onAppear { monitor.retain(interval: model.settings.monitorRefreshInterval, detail: false) }
        .onDisappear { monitor.release(detail: false) }
        .task(id: "\(session.phase.isOnline)-\(monitor.paused)") {
            // Learn about other tmux sessions on remote servers once connected, then refresh
            // gently while visible (opening the Sessions panel asks fresh immediately, and
            // `startAgentWatch` handles active coding-agent tabs). Local sessions are not listed
            // in the sidebar's server-session section, so skip `.local`.
            guard session.phase.isOnline, !monitor.paused, !session.descriptor.target.isLocal else { return }
            await monitor.refreshRemoteSessions(maxAge: 15)
            model.checkKeyLogin(session.descriptor.target)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, !monitor.paused else { break }
                await monitor.refreshRemoteSessions(maxAge: 55)
            }
        }
    }

    private func row(_ s: RemoteMonitor.StripSummary, _ monitor: RemoteMonitor, _ density: Density) -> some View {
        HStack(spacing: density == .full ? 14 : 10) {
            if monitor.stale {
                Label {
                    if let last = monitor.lastUpdate { Text("Last sample \(last.formatted(date: .omitted, time: .standard))") }
                    else { Text("Waiting for host") }
                } icon: { Image(systemName: "clock") }
            }
            meter("CPU", "CPU", s.cpuPercent.map { Double($0) / 100.0 }, tab: .processes, density,
                  help: "CPU use of the whole server" + (s.cpuCount > 0 ? " (\(s.cpuCount) cores)" : "") + ". Click for its processes.")
            meter("Memory", "RAM", Double(s.memPercent) / 100.0, tab: .overview, density,
                  help: "Memory (RAM) in use on the server: \(s.memUsedBytes.byteString) of \(s.memTotalBytes.byteString).")
            if density != .minimal {
                if let mount = s.diskMount, let pct = s.diskPercent {
                    meter("Disk", "Disk", Double(pct) / 100.0, tab: .overview, density,
                          help: "Disk \(mount) in use, \((s.diskFreeBytes ?? 0).byteString) free.")
                }
                if let load1 = s.load1Text {
                    Button { open(.overview) } label: {
                        item("Load", "chart.line.uptrend.xyaxis", load1)
                    }
                    .help("Load average over 1, 5 and 15 minutes: " + (s.loadAllText ?? load1)
                          + (s.cpuCount > 0 ? " (\(s.cpuCount) cores: above \(s.cpuCount) means work is waiting)" : ""))
                }
                if let rx = s.rxRate, let tx = s.txRate {
                    Button { open(.connections) } label: {
                        HStack(spacing: 4) {
                            if density == .full { Text("Net").foregroundStyle(.secondary) }
                            Image(systemName: "arrow.down").foregroundStyle(.blue)
                            Text(rx.rateString)
                            Image(systemName: "arrow.up").foregroundStyle(.orange)
                            Text(tx.rateString)
                        }
                        .fixedSize()
                    }
                    .help("Network traffic of the whole server: download ↓ \(rx.rateString), upload ↑ \(tx.rateString). Click for traffic by process.")
                }
                ForEach(s.gpus) { g in
                    let name = "GPU\(s.gpus.count > 1 ? " \(g.index)" : "")"
                    meter(name, name, g.utilizationPercent.map { Double($0) / 100.0 }, tab: .gpu, density,
                          extra: density == .full ? g.temperatureC.map { " \($0)°" } : nil,
                          help: "\(name) use (\(g.name))" + (g.temperatureC.map { ", \($0) °C" } ?? "") + ".")
                }
            }
            Spacer(minLength: 8)
            let forwards = model.forwards.activeCount(for: session.descriptor.target)
            if forwards > 0 && density != .minimal {
                Button { open(.ports) } label: { item(nil, "arrow.left.arrow.right.circle.fill", "\(forwards)") }
                    .foregroundStyle(.green)
                    .help("\(forwards) active port forward\(forwards == 1 ? "" : "s")")
            }
            latency(monitor, density)
        }
    }

    // MARK: Pieces

    private func item(_ title: String?, _ symbol: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            if let title { Text(title).foregroundStyle(.secondary) } else { Image(systemName: symbol).foregroundStyle(.secondary) }
            Text(value)
        }
        .fixedSize()
    }

    /// A labelled value with a small bar. The label stays (shortened when narrow), so every value
    /// says what it is; the tooltip explains it.
    private func meter(_ title: String, _ short: String, _ value: Double?, tab: InspectorTab, _ density: Density,
                       extra: String? = nil, help: String) -> some View {
        let v = value ?? 0
        return Button { open(tab) } label: {
            HStack(spacing: 4) {
                Text(density == .full ? title : short).foregroundStyle(.secondary)
                if density != .minimal {
                    Capsule().fill(.quaternary)
                        .frame(width: 30, height: 5)
                        .overlay(alignment: .leading) {
                            Capsule().fill(color(v)).frame(width: 30 * min(max(v, 0), 1), height: 5)
                        }
                }
                Text((value.map { "\(Int(($0 * 100).rounded()))%" } ?? "—") + (extra ?? ""))
            }
            .fixedSize()
        }
        .help(help)
    }

    @ViewBuilder
    private func latency(_ monitor: RemoteMonitor, _ density: Density) -> some View {
        let stats = session.latency.samples.isEmpty ? model.latency(for: session.descriptor.target) : session.latency
        if let median = stats?.median ?? monitor.commandLatency {
            let quality = stats?.quality ?? .unknown
            Button { open(.overview) } label: {
                HStack(spacing: 4) {
                    Circle().fill(LatencyBadge(stats: stats).color(quality)).frame(width: 7, height: 7)
                    if stats?.median == nil { Text("Command").foregroundStyle(.secondary) }
                    else if density != .minimal { Text(density == .full ? "Latency" : "Ping").foregroundStyle(.secondary) }
                    Text(LatencyStats.format(median))
                }
                .fixedSize()
            }
            .help(stats?.median == nil ? "Last command response, including server processing." : "Latency: how long a round trip to the server takes, \(LatencyStats.format(median)) · \(quality.rawValue)"
                  + (stats?.jitter.map { " · jitter ±\(LatencyStats.format($0))" } ?? ""))
        }
    }

    private func color(_ v: Double) -> Color { v > 0.9 ? .red : v > 0.75 ? .orange : .green }

    private func open(_ tab: InspectorTab) {
        state.sidebarSelection = .session(session.id)
        state.inspectorTab = tab
        state.showInspectorRequest = true
    }
}
