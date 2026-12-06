import Foundation

/// A password prompt waiting at the end of a terminal's output (sudo, su, ssh to another host, …).
public struct PasswordPrompt: Equatable, Sendable {
    public enum Kind: String, Sendable {
        /// `[sudo] password for alice:`
        case sudo
        /// `alice@db.example.com's password:` (ssh from inside the session)
        case login
        /// `Enter passphrase for key '/home/user/.ssh/id_ed25519':`
        case passphrase
        /// `Password:` (su, login, mysql -p, …)
        case generic
    }

    public var kind: Kind
    /// The account the password is for, when the prompt says so.
    public var user: String?
    /// For `login` prompts: the host being logged in to.
    public var host: String?
    /// The prompt as shown (trimmed).
    public var text: String

    public init(kind: Kind, user: String? = nil, host: String? = nil, text: String) {
        self.kind = kind
        self.user = user
        self.host = host
        self.text = text
    }

    private static let sudoStandardRegex = try! NSRegularExpression(pattern: #"^\[sudo\] password for ([^:\s]+):$"#, options: [.caseInsensitive])
    private static let sudoAnyRegex = try! NSRegularExpression(pattern: #"^\[sudo[^\]]*\] .*:$"#, options: [.caseInsensitive])
    private static let sudoUserRegex = try! NSRegularExpression(pattern: #"\s(\S+):$"#, options: [.caseInsensitive])
    private static let loginRegex = try! NSRegularExpression(pattern: #"^([^@\s]+)@([^'\s]+)'s password:$"#, options: [.caseInsensitive])
    private static let passphraseRegex = try! NSRegularExpression(pattern: #"^Enter passphrase for (key )?'?[^']*'?:$"#, options: [.caseInsensitive])
    private static let passwordForRegex = try! NSRegularExpression(pattern: #"^Password for '?([^'\s]+?)'?:$"#, options: [.caseInsensitive])
    private static let genericRegex = try! NSRegularExpression(pattern: #"^(Enter )?(\S+ )?password:$"#, options: [.caseInsensitive])

    /// Recognizes a prompt from the last line of output (ANSI sequences already removed).
    public static func recognize(_ line: String) -> PasswordPrompt? {
        let text = line.trimmingCharacters(in: .whitespaces)
        guard text.count <= 200, text.hasSuffix(":") else { return nil }
        // Choosing a new password (passwd) is never filled from the keychain.
        let lower = text.lowercased()
        if ["new ", "retype", "confirm", "repeat", "again"].contains(where: lower.contains) { return nil }
        let range = NSRange(text.startIndex..., in: text)
        func match(_ re: NSRegularExpression) -> [String]? {
            guard let m = re.firstMatch(in: text, range: range) else { return nil }
            return (0..<m.numberOfRanges).map { i in
                Range(m.range(at: i), in: text).map { String(text[$0]) } ?? ""
            }
        }
        if let m = match(sudoStandardRegex) { return PasswordPrompt(kind: .sudo, user: m[1], text: text) }
        // Localized or sudo-rs style prompts: "[sudo] Passwort für alice:", "[sudo: authenticate] Password:".
        if sudoAnyRegex.firstMatch(in: text, range: range) != nil {
            let user = match(sudoUserRegex)?[1]
            return PasswordPrompt(kind: .sudo, user: user?.lowercased() == "password" ? nil : user, text: text)
        }
        if let m = match(loginRegex) {
            return PasswordPrompt(kind: .login, user: m[1], host: m[2], text: text)
        }
        if passphraseRegex.firstMatch(in: text, range: range) != nil { return PasswordPrompt(kind: .passphrase, text: text) }
        if let m = match(passwordForRegex) { return PasswordPrompt(kind: .generic, user: m[1], text: text) }
        if genericRegex.firstMatch(in: text, range: range) != nil { return PasswordPrompt(kind: .generic, text: text) }
        return nil
    }
}

/// Watches terminal output for a password prompt at the end of the current line.
public struct PasswordPromptDetector {
    private var line = ""
    private var inEscape = false
    private var escapeKind: Character?

    public init() {}

    /// Feeds output; returns the prompt now showing (nil if none).
    public mutating func feed(_ bytes: [UInt8]) -> PasswordPrompt? {
        // Only the current line matters: what comes before the chunk's last line break is skipped
        // without decoding it (a line break also ends any escape sequence: none spans lines).
        var rest = bytes[...]
        if let lastBreak = bytes.lastIndex(where: { $0 == 0x0a || $0 == 0x0d }) {
            rest = bytes[(lastBreak + 1)...]
            line = ""
            inEscape = false
            escapeKind = nil
        }
        for scalar in String(decoding: rest, as: UTF8.self).unicodeScalars {
            if inEscape {
                // CSI ends with a letter; OSC ends with BEL or ST (ESC \); nF escapes (ESC ( B) consume intermediate + final byte.
                if escapeKind == nil {
                    if scalar.value >= 0x20 && scalar.value <= 0x2f {
                        escapeKind = "("
                    } else {
                        escapeKind = Character(scalar)
                        if scalar != "[" && scalar != "]" { inEscape = false; escapeKind = nil }
                    }
                } else if escapeKind == "(" {
                    if !(scalar.value >= 0x20 && scalar.value <= 0x2f) { inEscape = false; escapeKind = nil }
                } else if escapeKind == "[" {
                    if scalar.value >= 0x40 && scalar.value <= 0x7e { inEscape = false; escapeKind = nil }
                } else if scalar == "\u{07}" || scalar == "\\" {
                    inEscape = false; escapeKind = nil
                }
                continue
            }
            switch scalar {
            case "\u{1b}": inEscape = true; escapeKind = nil
            case "\n", "\r": line = ""
            case "\u{08}": if !line.isEmpty { line.removeLast() }
            default:
                if scalar.value >= 0x20 { line.unicodeScalars.append(scalar) }
            }
        }
        if line.count > 300 { line = String(line.suffix(300)) }
        return PasswordPrompt.recognize(line)
    }

    public mutating func reset() {
        line = ""
        inEscape = false
        escapeKind = nil
    }
}
