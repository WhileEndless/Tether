import Foundation

/// Coding agents Tether recognises in a terminal (by the program's name), with the symbol tabs show
/// for them. Symbols are system ones in each agent's colour, not the products' logos.
public enum AgentKind: String, CaseIterable, Codable, Sendable {
    case claude, codex, opencode, gemini, aider, cursor, agy, other

    public var title: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .opencode: "opencode"
        case .gemini: "Gemini CLI"
        case .aider: "Aider"
        case .cursor: "Cursor Agent"
        case .agy: "Antigravity"
        case .other: "Coding agent"
        }
    }

    /// SF Symbol for tabs and sidebar rows.
    public var symbol: String {
        switch self {
        case .claude: "staroflife.fill"
        case .codex: "hexagon.fill"
        case .opencode: "curlybraces"
        case .gemini: "sparkle"
        case .aider: "wand.and.stars"
        case .cursor: "cursorarrow.rays"
        case .agy: "atom"
        case .other: "sparkles"
        }
    }

    /// The symbol's colour (sRGB), close to each agent's own.
    public var tint: (red: Double, green: Double, blue: Double) {
        switch self {
        case .claude: (0.85, 0.47, 0.34)
        case .codex: (0.45, 0.45, 0.50)
        case .opencode: (0.30, 0.55, 0.95)
        case .gemini: (0.35, 0.55, 0.98)
        case .aider: (0.20, 0.70, 0.45)
        case .cursor: (0.55, 0.55, 0.60)
        case .agy: (0.38, 0.48, 0.98)
        case .other: (0.60, 0.45, 0.90)
        }
    }

    /// The agent a program name belongs to (`claude`, `codex`, `opencode`, `gemini`, `aider`,
    /// `cursor-agent`, `agy`), or nil. Agents started through node show their own name to tmux and ps.
    public init?(program: String) {
        var name = (program as NSString).lastPathComponent.lowercased()
        if name.hasSuffix(".exe") { name.removeLast(4) }
        switch name {
        case "claude", "claude-code": self = .claude
        case "codex", "codex-cli": self = .codex
        case "opencode", ".opencode": self = .opencode
        case "gemini", "gemini-cli": self = .gemini
        case "aider": self = .aider
        case "cursor-agent": self = .cursor
        case "agy", "antigravity", "antigravity-cli": self = .agy
        default: return nil
        }
    }

    /// Runtimes that often wrap coding agents (`node .../codex.js`, `python3 -m aider`).
    public static func isRuntimeWrapper(_ program: String) -> Bool {
        var name = (program as NSString).lastPathComponent.lowercased()
        if name.hasSuffix(".exe") { name.removeLast(4) }
        return ["node", "bun", "deno", "python", "python3"].contains(name)
    }

    /// Finds the agent in a full command line, unwrapping `env`, `node`, `bun`, `python3`, etc. and
    /// skipping runtime flags (e.g. `node --no-warnings .../claude-code/cli.js`, `python3 -u -m aider`).
    public static func from(commandLine: String) -> AgentKind? {
        let tokens = commandLine.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return nil }
        var i = 0
        var prog = Self.baseName(tokens[i])
        if let direct = AgentKind(program: prog) { return direct }
        var unwraps = 0
        while unwraps < 4 && i < tokens.count {
            unwraps += 1
            if prog == "env" {
                i += 1
                while i < tokens.count && (tokens[i].hasPrefix("-") || tokens[i].contains("=")) { i += 1 }
            } else if ["caffeinate", "stdbuf", "nohup"].contains(prog) {
                i += 1
                while i < tokens.count && tokens[i].hasPrefix("-") { i += 1 }
            } else if prog == "timeout" {
                i += 1
                while i < tokens.count && tokens[i].hasPrefix("-") { i += 1 }
                if i < tokens.count { i += 1 } // skip duration
            } else if ["node", "bun", "deno", "sh", "bash", "zsh", "python", "python3", "npx", "bunx", "tsx", "pnpm", "yarn", "uv", "mise"].contains(prog) {
                i += 1
                while i < tokens.count {
                    let tok = tokens[i]
                    if tok == "-m" || tok == "run" || tok == "exec" || tok == "dlx" {
                        i += 1
                        break
                    }
                    if tok.hasPrefix("-") {
                        i += 1
                        continue
                    }
                    break
                }
            } else {
                break
            }
            guard i < tokens.count else { return nil }
            let target = tokens[i]
            if let matched = Self.matchScriptToken(target) { return matched }
            prog = Self.baseName(target)
        }
        return nil
    }

    private static func baseName(_ token: String) -> String {
        var name = (token as NSString).lastPathComponent.lowercased()
        if name.hasSuffix(".exe") { name.removeLast(4) }
        return name
    }

    private static func matchScriptToken(_ token: String) -> AgentKind? {
        var base = Self.baseName(token)
        for ext in [".js", ".mjs", ".cjs", ".ts", ".py", ".sh"] where base.hasSuffix(ext) {
            base.removeLast(ext.count)
            break
        }
        if let kind = AgentKind(program: base) { return kind }
        // Check directory components for wrapper scripts like `.../claude-code/cli.js` or `.../@openai/codex/bin/codex.js`.
        let parts = token.lowercased().split(separator: "/").map(String.init)
        for part in parts.reversed() {
            if let kind = AgentKind(program: part) { return kind }
        }
        return nil
    }
}

/// Where a coding agent in a terminal stands, from whichever signal said so last.
public enum AgentActivity: Equatable, Sendable {
    /// The provider is present, but has not published a stronger lifecycle state. This must not
    /// be represented as idle: interactive CLIs often have no public status API.
    case active
    case working
    /// Waiting for the user: a permission, a question, plan approval, a login (what the agent said).
    case waiting(String)
    case idle
    case done

    public var isWaiting: Bool { if case .waiting = self { true } else { false } }

    /// Whether a coding agent's tab should show as working.
    /// Explicit lifecycle states (`.working`, `.idle`, `.done`, `.waiting`) are authoritative;
    /// only `.active` (agent present with no status feed) or `nil` falls back to live output.
    public static func isWorking(reported: AgentActivity?, outputActive: Bool) -> Bool {
        switch reported {
        case .working: true
        case .idle, .done, .waiting: false
        case .active, nil: outputActive
        }
    }
}

/// Shell names: a terminal whose foreground program is one of these sits at its prompt.
public enum ShellNames {
    public static let all: Set<String> = ["sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh", "ash", "nu",
                                          "pwsh", "powershell", "cmd"]

    /// `-zsh` (a login shell) and `pwsh.exe` count too.
    public static func contains(_ program: String) -> Bool {
        var name = (program as NSString).lastPathComponent.lowercased()
        if name.hasPrefix("-") { name.removeFirst() }
        if name.hasSuffix(".exe") { name.removeLast(4) }
        return all.contains(name)
    }
}
