import Foundation
import TetherCore

public struct DiskUsage: Identifiable, Hashable, Sendable {
    public var filesystem: String
    public var sizeKB: Int64
    public var usedKB: Int64
    public var availableKB: Int64
    public var mount: String
    public var id: String { mount }
    /// Used share as `df` reports it: used / (used + available), so blocks reserved for root on
    /// Linux file systems do not make a full disk look like 95 %.
    public var fraction: Double {
        let total = usedKB + availableKB
        return total > 0 ? Double(usedKB) / Double(total) : 0
    }
}

/// Raw cumulative CPU counters from /proc/stat, used to compute utilisation between samples.
public struct CPUTimes: Hashable, Sendable {
    public var busy: UInt64
    public var total: UInt64

    public func usage(since previous: CPUTimes) -> Double? {
        guard total > previous.total else { return nil }
        let dt = Double(total - previous.total)
        let db = Double(busy >= previous.busy ? busy - previous.busy : 0)
        return min(max(db / dt, 0), 1)
    }
}

public struct SystemSnapshot: Sendable {
    public var timestamp = Date()
    /// Server monotonic clock in seconds (e.g. Linux `/proc/uptime` or local `systemUptime`),
    /// used to compute accurate network rates independent of SSH arrival jitter.
    public var sampleClock: Double?
    public var hostname = ""
    public var kernel = ""
    public var osName = ""
    public var architecture = ""
    public var uptime: TimeInterval = 0
    public var load: [Double] = []
    public var cpuCount = 0
    /// 0...1, nil until two samples exist.
    public var cpuUsage: Double?
    public var cpuTimes: [CPUTimes] = []
    public var memTotal: Int64 = 0      // bytes
    public var memUsed: Int64 = 0
    public var memAvailable: Int64 = 0
    public var swapTotal: Int64 = 0
    public var swapUsed: Int64 = 0
    public var disks: [DiskUsage] = []
    public var gpus: [GPUInfo] = []
    public var connection: ConnectionInfo?
    public var interfaces: [NetworkInterface] = []
    /// Detailed operating system information (key → value: id, version, codename, build,
    /// kernelbuild, virt, hardware, shell…), filled from the first frame.
    public var osInfo: [String: String] = [:]
    /// Container and Kubernetes tools found on the host (`docker`, `kubectl`, …), looked for once
    /// per stream; nil until known.
    public var tools: Set<String>?
    public var hasContainerTool: Bool? { tools.map { !$0.isDisjoint(with: ["docker", "podman"]) } }
    public var hasKubernetesTool: Bool? { tools.map { !$0.isDisjoint(with: ["kubectl", "k3s", "microk8s", "oc"]) } }

    /// Total download / upload rate over physical (or, failing that, all non-loopback) interfaces.
    public var networkRates: (rx: Double, tx: Double)? {
        let real = interfaces.filter { $0.isPhysical || (!$0.looksVirtual && $0.name != "lo") }
        let use = real.isEmpty ? interfaces.filter { $0.name != "lo" && !$0.name.hasPrefix("lo") } : real
        let rx = use.compactMap(\.rxRate), tx = use.compactMap(\.txRate)
        guard !rx.isEmpty || !tx.isEmpty else { return nil }
        return (rx.reduce(0, +), tx.reduce(0, +))
    }

    public var memFraction: Double { memTotal > 0 ? Double(memUsed) / Double(memTotal) : 0 }
    public var swapFraction: Double { swapTotal > 0 ? Double(swapUsed) / Double(swapTotal) : 0 }

    public init() {}
}

public struct ProcessEntry: Identifiable, Hashable, Sendable {
    public var pid: Int
    public var user: String
    public var cpu: Double
    public var mem: Double
    public var rssKB: Int64
    public var elapsed: String
    public var command: String
    public var id: Int { pid }

    /// Executable name without path or arguments.
    public var name: String {
        let first = command.split(separator: " ").first.map(String.init) ?? command
        return (first as NSString).lastPathComponent
    }
}

public struct LoginEntry: Identifiable, Hashable, Sendable {
    public var user: String
    public var terminal: String
    public var since: String
    public var from: String
    public var id: String { user + terminal + since }
}

public struct ConnectionEntry: Identifiable, Hashable, Sendable {
    public var local: String
    public var peer: String
    public var state: String
    public var process: String
    /// Set by the parser when the local port is one sshd listens on (any port, not just 22).
    public var isSSH = false
    public var id: String { local + ">" + peer }

    /// Port part of an address like `10.0.0.1:22`, `[::1]:2222` or BSD-style `10.0.0.1.22`.
    static func port(of address: String) -> String {
        if let i = address.lastIndex(of: ":") { return String(address[address.index(after: i)...]) }
        if let i = address.lastIndex(of: ".") { return String(address[address.index(after: i)...]) }
        return ""
    }
}

public struct RemoteSessionEntry: Identifiable, Hashable, Sendable {
    public enum Kind: String, Sendable { case tmux, screen }
    public var kind: Kind
    public var name: String
    public var created: Date?
    public var attached: Bool
    public var windows: Int?
    public var lastActivity: Date?
    /// tmux panes with what runs in them (empty for screen or older probe output).
    public var panes: [RemoteSessionPane] = []
    public var id: String { kind.rawValue + ":" + name }
    /// Created by Tether (as opposed to the user's own tmux/screen sessions).
    public var isTether: Bool { Self.isTetherName(name) }

    /// The names Tether gives its sessions: `tether-` and 8 lowercase hex digits (see
    /// `SessionDescriptor`). Any other name is the user's own, however it starts.
    public static func isTetherName(_ name: String) -> Bool {
        let rest = name.utf8.dropFirst(7)
        return name.hasPrefix("tether-") && rest.count == 8 && rest.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }
    /// The pane the user sees when attaching: the active pane of the active window.
    public var activePane: RemoteSessionPane? {
        panes.first { $0.windowActive && $0.paneActive } ?? panes.first { $0.windowActive } ?? panes.first
    }

    /// The order sessions are listed under a host: those tabs closed on this Mac left running
    /// (`mine`) first, then Tether's other detached sessions, each the most recently used first;
    /// then the rest as the server lists them.
    public static func listOrder(_ entries: [RemoteSessionEntry], mine: (RemoteSessionEntry) -> Bool = { _ in false }) -> [RemoteSessionEntry] {
        let ranked = entries.enumerated().map { i, e in
            (offset: i, entry: e, rank: e.isTether && !e.attached ? (mine(e) ? 0 : 1) : 2)
        }
        return ranked.sorted { a, b in
            if a.rank != b.rank { return a.rank < b.rank }
            if a.rank < 2 {
                let x = a.entry.lastActivity ?? a.entry.created ?? .distantPast
                let y = b.entry.lastActivity ?? b.entry.created ?? .distantPast
                if x != y { return x > y }
            }
            return a.offset < b.offset
        }.map(\.entry)
    }

    public init(kind: Kind, name: String, created: Date?, attached: Bool, windows: Int? = nil,
                lastActivity: Date? = nil, panes: [RemoteSessionPane] = []) {
        self.kind = kind
        self.name = name
        self.created = created
        self.attached = attached
        self.windows = windows
        self.lastActivity = lastActivity
        self.panes = panes
    }
}

/// One tmux pane on the server and its foreground program.
public struct RemoteSessionPane: Hashable, Sendable {
    public var windowIndex: Int
    public var windowName: String
    public var windowActive: Bool
    public var paneActive: Bool
    /// Program name as tmux reports it (`vim`, `python3`).
    public var command: String
    /// Full command line of the foreground process, when `ps` could tell.
    public var commandLine: String?
    public var path: String
    /// Terminal title the program set (empty when it is tmux's default, the host name).
    public var title: String = ""
    /// A coding agent (Claude Code, Codex, opencode) runs in the foreground.
    public var agent: CodingAgent?

    /// The pane sits at a shell prompt.
    public var isShell: Bool { ShellNames.contains(command) }

    /// What runs here: the agent and its session name, the full command line, or the program name.
    public var displayCommand: String {
        if let agent { return agent.label(fallbackTitle: title) }
        return commandLine ?? command
    }

    /// `python train.py — /srv/ml`
    public var summary: String { path.isEmpty ? displayCommand : "\(displayCommand) — \(DisplayText.clean(path, limit: 300))" }
}

/// A coding agent running in a pane and the name of its session.
public struct CodingAgent: Hashable, Sendable {
    public enum Kind: String, Sendable {
        case claude, codex, opencode, cursor, gemini, aider, agy
        public var title: String {
            switch self {
            case .claude: "Claude Code"
            case .codex: "Codex"
            case .opencode: "opencode"
            case .cursor: "Cursor Agent"
            case .gemini: "Gemini CLI"
            case .aider: "Aider"
            case .agy: "Antigravity"
            }
        }
    }
    public var kind: Kind
    /// Session name: set by the user, or generated by the agent.
    public var sessionName: String?
    /// The user named the session (Claude Code `/rename`, Codex thread name).
    public var namedByUser = false
    /// Claude Code reports `busy` / `idle` / `waiting`.
    public var status: String?
    /// True when `status` came from the agent's own status record (not inferred from a title spinner).
    public var hasExplicitStatus = false
    /// What it waits for (Claude Code: "permission prompt", …) while `status` is `waiting`.
    public var waitingFor: String?
    /// When the agent last changed its status.
    public var statusUpdatedAt: Date?
    /// The tmux pane the agent says it runs in (Claude Code: `session:@window.%pane`).
    var paneID: String?

    public init(kind: Kind, sessionName: String? = nil, namedByUser: Bool = false, status: String? = nil) {
        self.kind = kind
        self.sessionName = sessionName
        self.namedByUser = namedByUser
        self.status = status
        self.hasExplicitStatus = status != nil
    }

    public var isWorking: Bool { status == "busy" }

    /// The status as the tab shows it.
    public var activity: AgentActivity {
        switch status {
        case "busy": .working
        case "waiting": .waiting(waitingFor.map { "is waiting: \(DisplayText.clean($0, limit: 100))" } ?? "is waiting for you")
        case "idle": .idle
        default: .active
        }
    }

    /// The same agent kind for tabs.
    public var agentKind: AgentKind {
        switch kind {
        case .claude: .claude
        case .codex: .codex
        case .opencode: .opencode
        case .cursor: .cursor
        case .gemini: .gemini
        case .aider: .aider
        case .agy: .agy
        }
    }

    /// `Claude Code: Fix login bug` — the terminal title stands in when no name is known.
    public func label(fallbackTitle: String = "") -> String {
        let name = DisplayText.clean(sessionName ?? Self.cleanTitle(fallbackTitle))
        return name.isEmpty ? kind.title : "\(kind.title): \(name)"
    }

    /// Drops spinner and status symbols agents put in front of their terminal title.
    static func cleanTitle(_ title: String) -> String {
        var t = Substring(title)
        while let c = t.first, !(c.isLetter || c.isNumber) { t = t.dropFirst() }
        let s = String(t).trimmingCharacters(in: .whitespaces)
        return Kind.allTitles.contains(s.lowercased()) ? "" : s
    }
}

extension CodingAgent.Kind {
    static let allTitles: Set<String> = ["claude code", "claude", "codex", "opencode", "cursor agent", "gemini cli", "aider", "antigravity", "antigravity cli", "agy"]
}

public enum LogSource: Hashable, Sendable, CaseIterable, Identifiable {
    case system, auth, kernel
    case file(String)

    public static var allCases: [LogSource] { [.system, .auth, .kernel] }
    public var id: String { title }

    public var title: String {
        switch self {
        case .system: "System"
        case .auth: "Authentication"
        case .kernel: "Kernel"
        case .file(let p): p
        }
    }
}

/// How serious the log lines shown must be. Chosen on the server (journalctl's priorities, the
/// event log's levels, the words a plain log file uses), so "Errors" brings the last errors — not
/// the errors among the last few hundred lines.
public enum LogLevel: String, Hashable, Sendable, CaseIterable, Identifiable {
    case all, warnings, errors
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .all: "All"
        case .warnings: "Warnings and Errors"
        case .errors: "Errors"
        }
    }
}

/// One GPU as reported by nvidia-smi, rocm-smi or sysfs. Fields are nil when the driver does not
/// report them (e.g. unified-memory GPUs report no dedicated memory).
public struct GPUInfo: Identifiable, Hashable, Sendable {
    public enum Vendor: String, Sendable { case nvidia = "NVIDIA", amd = "AMD", other = "GPU" }
    public var index: Int
    public var vendor: Vendor
    public var name: String
    public var utilization: Double?      // 0...1
    public var memoryUsed: Int64?        // bytes
    public var memoryTotal: Int64?       // bytes
    public var temperature: Double?      // °C
    public var power: Double?            // W
    public var powerLimit: Double?       // W
    /// NVIDIA's GPU id (`GPU-…`), which `GPUProcess.gpu` refers to.
    public var uuid: String? = nil
    public var id: String { "\(vendor.rawValue)-\(index)" }
    public var memoryFraction: Double? {
        guard let u = memoryUsed, let t = memoryTotal, t > 0 else { return nil }
        return Double(u) / Double(t)
    }
}

public struct GPUProcess: Identifiable, Hashable, Sendable {
    public var pid: Int
    public var name: String
    public var memoryUsed: Int64?
    public var gpu: String
    public var id: String { "\(gpu)-\(pid)" }
}

/// A network interface with its traffic counters and (derived) current rates.
public struct NetworkInterface: Identifiable, Hashable, Sendable {
    public var name: String
    public var rxBytes: UInt64
    public var txBytes: UInt64
    /// Bytes per second since the previous snapshot (nil on the first one).
    public var rxRate: Double?
    public var txRate: Double?
    public var addresses: [String] = []
    public var mac = ""
    public var state = ""          // up / down / unknown
    public var speedMbps: Int?
    /// Backed by real hardware (has a device); false for lo, docker, veth, bridges, tunnels…
    public var isPhysical = false
    public var id: String { name }

    /// Interfaces that are usually virtual, by name, when sysfs does not tell us.
    static let virtualPrefixes = ["lo", "docker", "veth", "br-", "virbr", "vnet", "tun", "tap", "wg", "tailscale",
                                  "zt", "cni", "flannel", "cali", "kube", "vxlan", "genev", "dummy", "bond", "team",
                                  "utun", "awdl", "llw", "bridge", "gif", "stf", "anpi", "ap"]
    public var looksVirtual: Bool { Self.virtualPrefixes.contains { name.hasPrefix($0) } }

    /// Sort key: real, up, busy interfaces first; virtual and idle ones last.
    public var priority: (Int, Int, Double) {
        let physical = isPhysical || (!looksVirtual && state != "down") ? 0 : 1
        let up = state == "down" ? 1 : 0
        return (physical, up, -((rxRate ?? 0) + (txRate ?? 0)))
    }
}

/// Information about the SSH connection as seen from the server.
public struct ConnectionInfo: Hashable, Sendable {
    /// From $SSH_CONNECTION: the address the server sees us coming from, and its own address/port.
    public var clientAddress = ""
    public var clientPort = ""
    public var serverAddress = ""
    public var serverPort = ""
    /// All addresses of the server.
    public var addresses: [String] = []
    /// Ports sshd listens on (from ss/netstat, or sshd_config).
    public var sshPorts: [String] = []
    public var cpuModel = ""
}

public struct ServiceEntry: Identifiable, Hashable, Sendable {
    public var name: String
    public var load: String
    public var active: String
    public var sub: String
    public var description: String
    public var id: String { name }
    public var isRunning: Bool { sub == "running" }
    public var isFailed: Bool { active == "failed" }
}

public struct ContainerEntry: Identifiable, Hashable, Sendable {
    public var id: String
    public var image: String
    public var name: String
    public var status: String
    public var state: String
    public var ports: String
    public var engine: String
    public var isRunning: Bool { state.lowercased() == "running" }

    /// Published ports parsed from Docker's `0.0.0.0:8080->80/tcp, :::8080->80/tcp, 9000/tcp` notation.
    public var portMappings: [PortMapping] { PortMapping.parse(ports) }
}

/// Where a listening socket can be reached from.
public enum Exposure: String, Sendable, Comparable {
    /// Bound to all addresses (0.0.0.0 / ::): reachable from any network the host is on.
    case allInterfaces = "All interfaces"
    /// Bound to a specific (non-loopback) address.
    case interface = "One interface"
    /// Loopback only: reachable from the host itself (or through a port forward).
    case localOnly = "Local only"

    public static func of(address: String) -> Exposure {
        let stripped = address.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        // Strip IPv6 zone suffixes (`[::]%lo`, `::%eth0`, `fe80::1%en0`) before matching.
        let base = stripped.split(separator: "%", maxSplits: 1).first.map {
            String($0).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        } ?? stripped
        if base.isEmpty || base == "*" || base == "0.0.0.0" || base == "::" { return .allInterfaces }
        if base.hasPrefix("127.") || base == "::1" || base == "localhost" || base.hasPrefix("::ffff:127.") { return .localOnly }
        return .interface
    }

    private var rank: Int { self == .allInterfaces ? 0 : self == .interface ? 1 : 2 }
    public static func < (a: Exposure, b: Exposure) -> Bool { a.rank < b.rank }
}

/// A published container port: host side → container side.
public struct PortMapping: Hashable, Sendable, Identifiable {
    public var hostAddress: String
    public var hostPort: Int?
    public var containerPort: Int
    public var proto: String
    public var id: String { "\(hostAddress):\(hostPort ?? 0)->\(containerPort)/\(proto)" }
    public var isPublished: Bool { hostPort != nil }
    public var exposure: Exposure { isPublished ? Exposure.of(address: hostAddress) : .localOnly }

    public static func parse(_ text: String) -> [PortMapping] {
        var result: [PortMapping] = []
        for part in text.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !part.isEmpty {
            let pieces = part.components(separatedBy: "->")
            let containerSide = pieces.last ?? ""
            let cp = containerSide.split(separator: "/")
            guard let containerPort = Int(cp.first?.split(separator: "-").first ?? "") else { continue }
            let proto = cp.count > 1 ? String(cp[1]) : "tcp"
            var m = PortMapping(hostAddress: "", hostPort: nil, containerPort: containerPort, proto: proto)
            if pieces.count == 2 {
                let host = pieces[0]
                if let colon = host.lastIndex(of: ":") {
                    m.hostAddress = String(host[..<colon])
                    m.hostPort = Int(host[host.index(after: colon)...].split(separator: "-").first ?? "")
                }
            }
            // Docker lists IPv4 and IPv6 bindings separately; keep one per port.
            if !result.contains(where: { $0.hostPort == m.hostPort && $0.containerPort == m.containerPort && $0.proto == m.proto }) {
                result.append(m)
            }
        }
        return result
    }
}

/// A socket listening on the server.
public struct ListeningSocket: Identifiable, Hashable, Sendable {
    public var proto: String          // tcp / udp
    public var address: String
    public var port: Int
    public var process: String
    public var pid: Int?
    /// Set when the port is published by a container.
    public var container: String?
    public var id: String { "\(proto)-\(address)-\(port)" }
    public var exposure: Exposure { Exposure.of(address: address) }
}
