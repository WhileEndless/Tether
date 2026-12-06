/// Whether a stream of terminal output stands between escape sequences and complete UTF-8
/// characters (so something can be put in there, such as a `SizeMarker` or command mark, without
/// cutting an escape sequence or multi-byte character in two).
public struct EscapeState: Sendable {
    private enum State: Sendable { case text, escape, csi, string, stringEscape }
    private var state = State.text
    private var utf8Remaining = 0

    public init() {}

    /// Inside an escape sequence or multi-byte UTF-8 character at the end of what was fed.
    public var isInside: Bool { state != .text || utf8Remaining > 0 }

    /// Every chunk of every recorded terminal goes through here: a concrete buffer, not a generic
    /// sequence (which, called from another module, walked byte by byte through witness tables).
    public mutating func feed(_ bytes: [UInt8]) {
        bytes.withUnsafeBufferPointer { feed(buffer: $0) }
    }

    public mutating func feed(_ bytes: ArraySlice<UInt8>) {
        bytes.withUnsafeBufferPointer { feed(buffer: $0) }
    }

    public mutating func feed(_ bytes: some Sequence<UInt8>) {
        feed(Array(bytes))
    }

    private mutating func feed(buffer bytes: UnsafeBufferPointer<UInt8>) {
        for b in bytes {
            switch state {
            case .text:
                if b == 0x1b {
                    utf8Remaining = 0
                    state = .escape
                } else if utf8Remaining > 0 {
                    if (b & 0xc0) == 0x80 {
                        utf8Remaining -= 1
                    } else {
                        utf8Remaining = Self.utf8TrailingCount(for: b)
                    }
                } else if b >= 0x80 {
                    utf8Remaining = Self.utf8TrailingCount(for: b)
                }
            case .escape:
                switch b {
                case 0x5b: state = .csi                                   // [
                case 0x5d, 0x50, 0x58, 0x5e, 0x5f: state = .string        // ] P X ^ _
                case 0x20...0x2f: break                                   // intermediates (ESC ( B)
                default: state = .text
                }
            case .csi:
                if (0x40...0x7e).contains(b) { state = .text }
            case .string:
                if b == 0x07 { state = .text } else if b == 0x1b { state = .stringEscape }
            case .stringEscape:
                state = b == 0x5c ? .text : .string
            }
        }
    }

    private static func utf8TrailingCount(for lead: UInt8) -> Int {
        if (lead & 0xe0) == 0xc0 { return 1 }
        if (lead & 0xf0) == 0xe0 { return 2 }
        if (lead & 0xf8) == 0xf0 { return 3 }
        return 0
    }
}
