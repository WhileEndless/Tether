import Foundation
import TetherCore

/// OSC 7501, the Program Status Protocol: a program (Claude Code 2.1.295 and later) says whether it
/// is working, blocked on the user, done or idle. The program first asks whether the terminal
/// understands it (`OSC 7501 ; ? ST`); Tether answers, then gets an update on every change:
/// `OSC 7501 ; state=blocked:kind=question:msg=<base64> ST`.
public enum ProgramStatus: Equatable, Sendable {
    case query
    case update(state: String, kind: String?, message: String?, app: String?)

    /// The terminal's answer to the query: the states and kinds it shows.
    public static let reply = Array("\u{1b}]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\u{1b}\\".utf8)

    public static func parse(_ payload: [UInt8]) -> ProgramStatus? {
        let text = String(decoding: payload, as: UTF8.self)
        if text == "?" || text.hasPrefix("?:") { return .query }
        var fields: [String: String] = [:]
        for part in text.split(separator: ":") {
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { fields[kv[0]] = kv[1] }
        }
        guard let state = fields["state"], !state.isEmpty else { return nil }
        // Records below the root (`id=…`, a program's sub-tasks) are not shown on the tab.
        if let id = fields["id"], !id.isEmpty { return nil }
        func decoded(_ key: String) -> String? {
            guard let b64 = fields[key], let data = Data(base64Encoded: b64) else { return nil }
            let s = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : String(s.prefix(200))
        }
        return .update(state: state, kind: fields["kind"], message: decoded("msg") ?? decoded("title"), app: fields["app"])
    }

    /// True when the program explicitly cleared its status (`state=clear`).
    public var isClear: Bool {
        if case .update(let state, _, _, _) = self { return state == "clear" }
        return false
    }

    /// What the update means for the tab (nil: nothing to show, e.g. `clear`).
    public var activity: AgentActivity? {
        guard case .update(let state, let kind, let message, _) = self else { return nil }
        switch state {
        case "working": return .working
        case "blocked": return .waiting(message ?? Self.describe(kind))
        case "done": return .done
        case "idle", "error": return .idle
        default: return nil
        }
    }

    static func describe(_ kind: String?) -> String {
        switch kind {
        case "permission": "needs your permission"
        case "question": "has a question"
        case "auth": "needs you to sign in"
        default: "is waiting for you"
        }
    }
}

/// Unwraps tmux passthrough (`ESC P tmux ; … ESC \`, with every ESC inside doubled), which programs
/// in tmux use to reach the outer terminal — notifications (OSC 9/777/99) and OSC 7501 then work in
/// tmux tabs too. A wrapper cut across chunks is held back until it ends. Codex sends up to
/// 100 KB of raw text through OSC 52; after Base64 this needs roughly 134 KB, so leave room for
/// the complete supported Codex payload as well as its small DCS wrapper.
public struct TmuxPassthrough {
    private var held: [UInt8] = []
    /// Incremental state while inside an active `ESC P tmux;` payload so multi-chunk payloads
    /// (e.g. 134 KiB Codex OSC 52 clipboard transfers arriving in 2 KiB slices) are scanned in O(N)
    /// total instead of rescanning the accumulated prefix from byte 0 on every chunk.
    private var inPayload = false
    private var rawHeld: [UInt8] = []
    private var decoded: [UInt8] = []
    private var pendingEsc = false
    private static let start = Array("\u{1b}Ptmux;".utf8)
    static let limit = 256 * 1024

    public init() {}

    public mutating func filter(_ bytes: [UInt8]) -> [UInt8] {
        // Nearly every chunk: nothing held and no `ESC P` in it — passed on without copying.
        if !inPayload, held.isEmpty, !Self.holdsDCS(bytes), Self.partialStart(bytes) == nil { return bytes }
        var out: [UInt8] = []
        var i = 0
        let input: [UInt8]
        if inPayload {
            input = bytes
        } else if held.isEmpty {
            input = bytes
        } else {
            var combined = held
            combined.append(contentsOf: bytes)
            held = []
            input = combined
        }
        out.reserveCapacity(input.count)
        while i < input.count {
            if inPayload {
                var ended = false
                let rawStart = i
                while i < input.count {
                    let b = input[i]
                    if pendingEsc {
                        pendingEsc = false
                        if b == 0x1b {
                            decoded.append(0x1b)
                            i += 1
                            continue
                        }
                        if b == 0x5c {
                            i += 1
                            ended = true
                            break
                        }
                        decoded.append(0x1b)
                        decoded.append(b)
                        i += 1
                        continue
                    }
                    if b == 0x1b {
                        pendingEsc = true
                        i += 1
                        continue
                    }
                    decoded.append(b)
                    i += 1
                }
                if ended {
                    out.append(contentsOf: decoded)
                    inPayload = false
                    pendingEsc = false
                    rawHeld.removeAll(keepingCapacity: false)
                    decoded.removeAll(keepingCapacity: false)
                } else {
                    rawHeld.append(contentsOf: input[rawStart..<i])
                    if rawHeld.count > Self.limit {
                        out.append(contentsOf: rawHeld)
                        inPayload = false
                        pendingEsc = false
                        rawHeld.removeAll(keepingCapacity: false)
                        decoded.removeAll(keepingCapacity: false)
                    }
                    return out
                }
            }
            if i >= input.count { break }
            if let s = Self.find(Self.start, in: input, from: i) {
                out.append(contentsOf: input[i..<s])
                inPayload = true
                pendingEsc = false
                rawHeld = Self.start
                decoded.removeAll(keepingCapacity: true)
                i = s + Self.start.count
            } else {
                if let p = Self.partialStart(input), p >= i {
                    out.append(contentsOf: input[i..<p])
                    held = Array(input[p...])
                    return out
                }
                out.append(contentsOf: input[i...])
                break
            }
        }
        return out
    }

    private static func find(_ needle: [UInt8], in hay: [UInt8], from: Int) -> Int? {
        guard hay.count >= needle.count, from <= hay.count - needle.count else { return nil }
        var i = from
        while i <= hay.count - needle.count {
            if hay[i] == needle[0], hay[i..<(i + needle.count)].elementsEqual(needle) { return i }
            i += 1
        }
        return nil
    }

    private static func holdsDCS(_ bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBufferPointer { b in
            var i = 0
            while i + 1 < b.count {
                if b[i] == 0x1b, b[i + 1] == 0x50 { return true }
                i += 1
            }
            return false
        }
    }

    /// Where the end of `bytes` may be the start of a wrapper cut short (`ESC`, `ESC P t`, …).
    private static func partialStart(_ bytes: [UInt8]) -> Int? {
        for n in stride(from: min(start.count - 1, bytes.count), through: 1, by: -1) {
            if bytes.suffix(n).elementsEqual(start.prefix(n)) { return bytes.count - n }
        }
        return nil
    }
}

/// Whether a tab's command is doing something worth a "working" mark, or just open (vim, less,
/// a quiet `tail -f`, a REPL), or the shell is at its prompt.
public enum TabActivity: Equatable, Sendable {
    case idle
    case quiet
    case working(String)

    /// - Parameters:
    ///   - running: the command watcher's view (nil when unknown: no watcher for the host).
    ///   - foreground: the foreground program's name, as a fallback when `running` is unknown.
    ///   - outputActive: output arrived recently (not the echo of typing).
    ///   - cpu: the command's CPU use in % of one core (nil until measured).
    ///   - io: network and disk bytes per second of the command (nil until measured).
    public static func decide(running: Bool?, foreground: String?, outputActive: Bool, cpu: Double?, io: Double?,
                              cpuThreshold: Double = 5, ioThreshold: Double = 20_000) -> TabActivity {
        let runs = running ?? foreground.map { !$0.isEmpty && !ShellNames.contains($0) } ?? false
        guard runs else { return .idle }
        if outputActive { return .working("output") }
        if let cpu, cpu.isFinite, cpu >= cpuThreshold { return .working("\(Int(cpu.rounded())) % CPU") }
        if let io, io >= ioThreshold { return .working("network or disk") }
        return .quiet
    }
}
