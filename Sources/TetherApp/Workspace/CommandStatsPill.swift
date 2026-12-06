import SwiftUI
import MonitorKit
import SessionKit

/// The command running in a terminal, in the bar below it: name, running time, PID, CPU, memory
/// and network. Shown only while something other than the shell runs; a click opens the details.
struct CommandStatsPill: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowState.self) private var state
    let session: TerminalSession
    @State private var full = true

    var body: some View {
        if model.settings.showCommandStats, let sampler = model.commandSamplers[session.id],
           sampler.status == .running, let leader = sampler.frame?.leader {
            Button {
                state.showRunningCommand(session)
            } label: {
                // Single TimelineView instead of ViewThatFits (which instantiated two 1-Hz timers
                // and evaluated Sparkline twice on every sample).
                content(leader, sampler, full: full)
            }
            .buttonStyle(.plain)
            .onGeometryChange(for: Bool.self) { $0.size.width >= 260 } action: { isWide in
                if full != isWide { full = isWide }
            }
            .accessibilityLabel("Running command \(leader.name), click for details")
        }
    }

    private func content(_ leader: CommandProcess, _ sampler: CommandSampler, full: Bool) -> some View {
        let s = sampler.latest
        return HStack(spacing: 6) {
            Image(systemName: "play.circle.fill").foregroundStyle(.green)
            Text(leader.name).fontWeight(.medium).lineLimit(1)
                .help("Running command: \(leader.commandLine.isEmpty ? leader.name : leader.commandLine)")
            if let started = leader.started {
                ElapsedBadge(started: started)
                    .help("Running for this long (since \(started.formatted(date: .omitted, time: .standard)))")
            }
            if full {
                item("PID", String(leader.pid), help: "Process ID of \(leader.name) on the host")
                if let cpu = s?.cpu {
                    item("CPU", CommandFormat.percent(cpu), help: "CPU use of the command and the processes it started (100% = one core)")
                }
                if let memory = s?.memory {
                    item("RAM", memory.byteString, help: "Memory in use (resident) by the command and its processes")
                }
                if let rx = s?.received, let tx = s?.sent, rx + tx >= 1 {
                    item("Net", "↓\(rx.rateString) ↑\(tx.rateString)", help: "Network: download ↓ and upload ↑ per second")
                }
                if sampler.samples.count > 2 {
                    Sparkline(values: CommandFormat.cpuSeries(sampler.samples), tint: .green, filled: false)
                        .frame(width: 36, height: 12)
                        .help("CPU over the last \(sampler.samples.count) readings")
                }
            }
        }
        .fixedSize()
    }

    /// "CPU 37%": a dim label before its value, with what it means on hover.
    private func item(_ label: String, _ value: String, help: String) -> some View {
        HStack(spacing: 3) {
            Text(label).foregroundStyle(.secondary)
            Text(value).monospacedDigit()
        }
        .help(help)
    }
}

/// Adaptive elapsed time for the thin status footer: ticks every second during the first minute
/// (`0:42`), then relaxes to 30 s (`12m`, `1h 24m`) so long-running idle TUIs and coding agents
/// do not trigger 1 Hz SwiftUI redraws forever.
private struct ElapsedBadge: View {
    let started: Date
    @State private var overMinute: Bool

    init(started: Date) {
        self.started = started
        _overMinute = State(initialValue: Date().timeIntervalSince(started) >= 60)
    }

    var body: some View {
        if overMinute {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                Text(context.date.timeIntervalSince(started).uptimeString).monospacedDigit()
            }
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let elapsed = context.date.timeIntervalSince(started)
                Text(elapsed.clockString).monospacedDigit()
                    .onChange(of: elapsed >= 60) { _, passed in if passed { overMinute = true } }
            }
        }
    }
}
