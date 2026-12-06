import Foundation

/// Events produced by `TmuxControlParser`.
public enum TmuxEvent: Equatable, Sendable {
    /// Bytes received before tmux entered control mode (e.g. shell noise or errors).
    case passthrough([UInt8])
    /// Control mode started (DCS `ESC P 1000 p` seen).
    case enteredControlMode
    /// Output for a pane.
    case output(pane: String, data: [UInt8])
    /// Reply to a command: the lines between %begin and %end/%error.
    case commandReply(number: Int, success: Bool, lines: [[UInt8]])
    /// tmux is detaching or the session ended.
    case exit(reason: String?)
    /// Any other notification (%session-changed, %window-add, %layout-change, ...).
    case notification(name: String, arguments: String)
    /// The control mode DCS was terminated (ST received).
    case leftControlMode
}

/// Incremental parser for tmux control mode (`tmux -CC`).
///
/// Protocol reference: tmux(1), section "CONTROL MODE".
public struct TmuxControlParser: Sendable {
    private static let dcsStart: [UInt8] = [0x1b, 0x50, 0x31, 0x30, 0x30, 0x30, 0x70] // ESC P 1000 p
    private static let st: [UInt8] = [0x1b, 0x5c]                                        // ESC \

    public private(set) var inControlMode = false
    private var buffer: [UInt8] = []
    private var scanned = 0  // Offset within the unfinished record at the front.
    private var block: (number: Int, flags: Int, lines: [[UInt8]])?
    private var replyFlags: [Int: Int] = [:]
    private var lastPaneBytes: [UInt8] = []
    private var lastPaneString: String = ""

    /// Returns and removes the `%begin` flags field for a completed command reply (`0` = server /
    /// unsolicited initial block, `1` = reply to a command sent by this control client).
    public mutating func consumeReplyFlags(for number: Int) -> Int? {
        replyFlags.removeValue(forKey: number)
    }

    public init() {}

    public mutating func feed(_ bytes: some Sequence<UInt8>) -> [TmuxEvent] {
        buffer.append(contentsOf: bytes)
        var events: [TmuxEvent] = []
        while true {
            if !inControlMode {
                if let r = Self.find(Self.dcsStart, in: buffer) {
                    if r.lowerBound > 0 { events.append(.passthrough(Array(buffer[..<r.lowerBound]))) }
                    buffer.removeSubrange(..<r.upperBound)
                    inControlMode = true
                    events.append(.enteredControlMode)
                    continue
                }
                // Keep a possible partial DCS prefix at the end, pass the rest through.
                let keep = Self.partialSuffixLength(of: buffer, matching: Self.dcsStart)
                if buffer.count > keep {
                    events.append(.passthrough(Array(buffer[..<(buffer.count - keep)])))
                    buffer.removeSubrange(..<(buffer.count - keep))
                }
                return events
            }

            // Control mode: line by line, read with an index — removing each line from the front of
            // the buffer moved the rest every time (quadratic in a burst of output or a reattach's
            // history); the buffer is trimmed once at the end.
            var pos = 0
            var left = false
            while pos < buffer.count {
                // ST at the start of a line ends control mode.
                if buffer[pos...].starts(with: Self.st) {
                    pos += 2
                    inControlMode = false
                    block = nil
                    events.append(.leftControlMode)
                    left = true
                    break
                }
                // A control-mode client can receive a terminal OSC directly, outside a %output
                // line. In particular, tmux's native clipboard delivery (load-buffer -w) sends
                // OSC 52 this way. Keep it separate from the line protocol and let the terminal
                // delegate apply its ordinary clipboard policy.
                if buffer[pos] == 0x1b {
                    guard pos + 1 < buffer.count else { break }
                    if buffer[pos + 1] == 0x5d {
                        guard let end = Self.oscEnd(in: buffer, from: pos + max(2, scanned)) else {
                            scanned = max(0, buffer.count - pos - 1) // ST may straddle two chunks.
                            break
                        }
                        scanned = 0
                        events.append(.passthrough(Array(buffer[pos..<end])))
                        pos = end
                        continue
                    }
                }
                guard let nl = buffer[(pos + scanned)...].firstIndex(of: 0x0a) else {
                    scanned = buffer.count - pos
                    break
                }
                scanned = 0
                var start = pos, end = nl
                if end > start, buffer[end - 1] == 0x0d { end -= 1 }
                // Some terminals echo stray CRs before the line; drop leading CRs.
                while start < end, buffer[start] == 0x0d { start += 1 }
                if let e = handle(line: buffer[start..<end]) { events.append(e) }
                pos = nl + 1
            }
            if pos > 0 { buffer.removeSubrange(..<pos) }
            if !left { return events }
        }
    }

    private static let endPrefix = Array("%end ".utf8), errorPrefix = Array("%error ".utf8)

    /// The index immediately after an OSC that starts at `from`, or nil while it is incomplete.
    /// OSCs are terminated by BEL or ST. The latter is also a DCS terminator, but it only ends
    /// control mode when it begins a protocol line (handled above).
    private static func oscEnd(in bytes: [UInt8], from: Int) -> Int? {
        var i = from
        while i < bytes.count {
            if bytes[i] == 0x07 { return i + 1 }
            if bytes[i] == 0x1b, i + 1 < bytes.count, bytes[i + 1] == 0x5c { return i + 2 }
            i += 1
        }
        return nil
    }

    private mutating func handle(line: ArraySlice<UInt8>) -> TmuxEvent? {
        if let number = block?.number {
            if line.starts(with: Self.endPrefix) || line.starts(with: Self.errorPrefix) {
                let parts = String(decoding: line, as: UTF8.self).split(separator: " ")
                if parts.count >= 3, Int(parts[2]) == number {
                    let lines = block?.lines ?? []
                    let flags = block?.flags ?? 1
                    block = nil
                    if replyFlags.count > 256 { replyFlags.removeAll(keepingCapacity: true) }
                    replyFlags[number] = flags
                    return .commandReply(number: number, success: parts[0] == "%end", lines: lines)
                }
            }
            // In place: a copy of the block per line made a long reply (capture-pane of the
            // history on re-attach) take seconds to minutes.
            block?.lines.append(Array(line))
            return nil
        }

        guard line.first == 0x25 /* % */ else { return nil }
        let afterPercent = line.index(after: line.startIndex)
        let spaceIndex = line[afterPercent...].firstIndex(of: 0x20) ?? line.endIndex
        let nameSlice = line[afterPercent..<spaceIndex]
        let rest = spaceIndex < line.endIndex ? line[line.index(after: spaceIndex)...] : line[line.endIndex...]

        // Fast path for `%output` (the hot path in tmux control mode): avoid allocating a command
        // name String, copying the line, or reallocating the pane String on every line.
        if nameSlice.elementsEqual(Self.outputTag) {
            guard let sp = rest.firstIndex(of: 0x20) else { return nil }
            let paneSlice = rest[..<sp]
            let pane: String
            if paneSlice.elementsEqual(lastPaneBytes) {
                pane = lastPaneString
            } else {
                pane = String(decoding: paneSlice, as: UTF8.self)
                lastPaneBytes = Array(paneSlice)
                lastPaneString = pane
            }
            return .output(pane: pane, data: Self.unescape(rest[rest.index(after: sp)...]))
        }
        if nameSlice.elementsEqual(Self.beginTag) {
            let parts = String(decoding: rest, as: UTF8.self).split(separator: " ")
            let num = parts.count >= 2 ? Int(parts[1]) ?? -1 : -1
            let flags = parts.count >= 3 ? Int(parts[2]) ?? 1 : 1
            block = (num, flags, [])
            return nil
        }

        let name = String(decoding: nameSlice, as: UTF8.self)
        switch name {
        case "extended-output":
            // %extended-output %pane age ... : data
            guard let sp = rest.firstIndex(of: 0x20) else { return nil }
            let pane = String(decoding: rest[..<sp], as: UTF8.self)
            guard let colon = Self.find(Self.colonSeparator, in: rest)?.upperBound else { return nil }
            return .output(pane: pane, data: Self.unescape(rest[colon...]))
        case "exit":
            let reason = String(decoding: rest, as: UTF8.self)
            return .exit(reason: reason.isEmpty ? nil : reason)
        default:
            return .notification(name: name, arguments: String(decoding: rest, as: UTF8.self))
        }
    }

    private static let outputTag: [UInt8] = Array("output".utf8)
    private static let beginTag: [UInt8] = Array("begin".utf8)
    private static let colonSeparator: [UInt8] = [0x20, 0x3a, 0x20]

    /// Decodes tmux's octal escaping (`\ooo`) used in %output lines.
    public static func unescape(_ bytes: some Collection<UInt8>) -> [UInt8] {
        guard let firstSlash = bytes.firstIndex(of: 0x5c) else { return Array(bytes) }
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        out.append(contentsOf: bytes[..<firstSlash])
        var i = firstSlash
        let end = bytes.endIndex
        while i < end {
            let b = bytes[i]
            if b == 0x5c,
               let i1 = bytes.index(i, offsetBy: 1, limitedBy: end), i1 < end,
               let i2 = bytes.index(i1, offsetBy: 1, limitedBy: end), i2 < end,
               let i3 = bytes.index(i2, offsetBy: 1, limitedBy: end), i3 < end,
               let v = octal(bytes[i1], bytes[i2], bytes[i3]) {
                out.append(v)
                i = bytes.index(after: i3)
            } else {
                out.append(b)
                i = bytes.index(after: i)
            }
        }
        return out
    }

    private static func octal(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> UInt8? {
        guard a >= 0x30, a <= 0x37, b >= 0x30, b <= 0x37, c >= 0x30, c <= 0x37 else { return nil }
        let v = Int(a - 0x30) * 64 + Int(b - 0x30) * 8 + Int(c - 0x30)
        return v <= 255 ? UInt8(v) : nil
    }

    static func find(_ needle: [UInt8], in hay: [UInt8]) -> Range<Int>? {
        find(needle, in: hay[...])
    }

    static func find(_ needle: [UInt8], in hay: ArraySlice<UInt8>) -> Range<Int>? {
        let count = needle.count
        guard count > 0, count <= hay.count else { return nil }
        let first = needle[0]
        var i = hay.startIndex
        let limit = hay.endIndex - count
        while i <= limit {
            if hay[i] == first, hay[i..<(i + count)].elementsEqual(needle) { return i..<(i + count) }
            i += 1
        }
        return nil
    }

    /// Length of the longest suffix of `buffer` that is a proper prefix of `needle`.
    static func partialSuffixLength(of buffer: [UInt8], matching needle: [UInt8]) -> Int {
        var n = min(needle.count - 1, buffer.count)
        while n > 0 {
            if buffer.suffix(n).elementsEqual(needle.prefix(n)) { return n }
            n -= 1
        }
        return 0
    }
}
