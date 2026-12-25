import Foundation
import Observation

/// The single terminal theme setting of versions before 0.8, read only to carry it over to
/// `TerminalColorMode` and the light/dark themes.
enum TerminalThemeChoice: String, Codable {
    case system, light, dark, solarizedDark, solarizedLight
}

public enum CursorShape: String, Codable, CaseIterable, Identifiable, Sendable {
    case block, underline, bar
    public var id: String { rawValue }
    public var title: String { rawValue.capitalized }
}

public enum BellMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case none, visual, sound
    public var id: String { rawValue }
    public var title: String { rawValue.capitalized }
}

public enum TerminalCopyFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case plain, styled
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .plain: "Plain Text"
        case .styled: "Styled Text"
        }
    }
}

public enum TerminalANSICopyEncoding: String, Codable, CaseIterable, Identifiable, Sendable {
    case visible, raw
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .visible: "Visible Escape Codes"
        case .raw: "Raw ANSI"
        }
    }
}

public enum HostKeyPolicy: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Use whatever ssh config says (prompts for unknown keys).
    case ask
    /// Accept keys of new hosts automatically, still refuse changed keys.
    case acceptNew

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .ask: "Ask (ssh default)"
        case .acceptNew: "Accept new, reject changed"
        }
    }
}

/// A user-defined key binding that sends text to the terminal.
public struct KeyMapping: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    /// A single character (lowercased) or one of: left, right, up, down, delete, forwarddelete,
    /// home, end, pageup, pagedown, return, tab, escape, space.
    public var key: String
    public var command: Bool
    public var option: Bool
    public var control: Bool
    public var shift: Bool
    /// Text to send. Supports escapes: \e \n \r \t \\ \xHH \uHHHH.
    public var send: String
    public var enabled: Bool

    public init(id: UUID = UUID(), key: String, command: Bool = false, option: Bool = false,
                control: Bool = false, shift: Bool = false, send: String, enabled: Bool = true) {
        self.id = id
        self.key = key
        self.command = command
        self.option = option
        self.control = control
        self.shift = shift
        self.send = send
        self.enabled = enabled
    }

    public var shortcutDescription: String {
        var s = ""
        if control { s += "⌃" }
        if option { s += "⌥" }
        if shift { s += "⇧" }
        if command { s += "⌘" }
        let names: [String: String] = [
            "left": "←", "right": "→", "up": "↑", "down": "↓", "delete": "⌫", "forwarddelete": "⌦",
            "home": "↖", "end": "↘", "pageup": "⇞", "pagedown": "⇟", "return": "↩", "tab": "⇥",
            "escape": "⎋", "space": "Space",
        ]
        return s + (names[key] ?? key.uppercased())
    }

    /// Decodes the escape notation in `send` into raw bytes.
    public var bytes: [UInt8] { KeyMapping.decodeEscapes(send) }

    public static func decodeEscapes(_ text: String) -> [UInt8] {
        var out: [UInt8] = []
        var chars = Array(text.unicodeScalars)[...]
        while let c = chars.popFirst() {
            guard c == "\\", let n = chars.popFirst() else {
                out.append(contentsOf: Array(String(c).utf8))
                continue
            }
            switch n {
            case "e", "E": out.append(0x1b)
            case "n": out.append(0x0a)
            case "r": out.append(0x0d)
            case "t": out.append(0x09)
            case "\\": out.append(0x5c)
            case "x":
                let hex = String(String.UnicodeScalarView(chars.prefix(2)))
                if let v = UInt8(hex, radix: 16) { out.append(v); chars = chars.dropFirst(2) }
            case "u":
                let hex = String(String.UnicodeScalarView(chars.prefix(4)))
                if let v = UInt32(hex, radix: 16), let s = Unicode.Scalar(v) {
                    out.append(contentsOf: Array(String(s).utf8)); chars = chars.dropFirst(4)
                }
            default:
                out.append(0x5c)
                out.append(contentsOf: Array(String(n).utf8))
            }
        }
        return out
    }

    /// Sensible macOS-style navigation shortcuts for shells (readline/zle).
    public static let macDefaults: [KeyMapping] = [
        KeyMapping(key: "left", command: true, send: "\\x01"),        // beginning of line
        KeyMapping(key: "right", command: true, send: "\\x05"),       // end of line
        KeyMapping(key: "left", option: true, send: "\\eb"),          // word back
        KeyMapping(key: "right", option: true, send: "\\ef"),         // word forward
        KeyMapping(key: "delete", command: true, send: "\\x15"),      // kill line
        KeyMapping(key: "delete", option: true, send: "\\e\\x7f"),    // delete word
    ]
}

/// Whether many files travel as one tar stream (packed here, unpacked on the other side).
public enum TransferArchiveMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Pack when a transfer has many files (see `transferArchiveThreshold`).
    case auto
    case always
    /// Always send files one by one (in parallel).
    case never

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .auto: "When there are many files"
        case .always: "Always"
        case .never: "Never (send files one by one)"
        }
    }
}

/// How a packed transfer's stream is compressed. It is compressed and uncompressed as it flows
/// (no archive is written anywhere), so only stream formats are used — zip and 7z need a file to
/// seek in. Both ends need the program; `auto` takes the fastest one both have.
public enum TransferCompression: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto, zstd, lz4, gzip, xz, bzip2, off

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .auto: "Automatic (the fastest both ends have)"
        case .zstd: "zstd (fast, good)"
        case .lz4: "lz4 (fastest, lighter)"
        case .gzip: "gzip (everywhere)"
        case .xz: "xz (smallest, slow)"
        case .bzip2: "bzip2 (small, slow)"
        case .off: "Off"
        }
    }

    /// The order `auto` tries them in (xz and bzip2 only when chosen: too slow to win).
    public static let automaticOrder: [TransferCompression] = [.zstd, .lz4, .gzip]
    /// Every program a stream can be compressed with.
    public static let methods: [TransferCompression] = [.zstd, .lz4, .gzip, .xz, .bzip2]

    /// The program's name (nil for `auto` and `off`).
    public var program: String? {
        switch self {
        case .auto, .off: nil
        default: rawValue
        }
    }

    /// What to use, given the programs each end has; nil: not compressed. A method chosen that one
    /// end lacks falls back to the fastest both have (rather than to nothing).
    public func resolved(local: Set<String>, remote: Set<String>) -> TransferCompression? {
        func both(_ m: TransferCompression) -> Bool { m.program.map { local.contains($0) && remote.contains($0) } ?? false }
        switch self {
        case .off: return nil
        case .auto: return Self.automaticOrder.first(where: both)
        default: return both(self) ? self : Self.automaticOrder.first(where: both)
        }
    }
}

/// Where a new tab appears in the tab bar.
public enum NewTabPosition: String, Codable, CaseIterable, Identifiable, Sendable {
    case afterCurrent
    case end

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .afterCurrent: "Next to the Current Tab"
        case .end: "At the End"
        }
    }
}

/// Where a new tab to the same host starts (⌘T).
public enum NewTabDirectory: String, Codable, CaseIterable, Identifiable, Sendable {
    /// The folder the current tab's shell is in, like Terminal.app.
    case current
    case home

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .current: "Same Folder as the Current Tab"
        case .home: "Home Folder"
        }
    }
}

/// Where files pasted or dropped into a terminal go on the server.
public enum UploadDestination: String, Codable, CaseIterable, Identifiable, Sendable {
    /// The folder the terminal's shell is in (asked when it cannot be told).
    case currentFolder
    /// /tmp (the temp folder on Windows).
    case tmp
    /// Ask every time, suggesting the current folder.
    case ask

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .currentFolder: "The terminal's current folder"
        case .tmp: "/tmp"
        case .ask: "Ask every time"
        }
    }
}

/// How the open sessions under a host are ordered in the sidebar.
public enum SessionSortOrder: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Online first, then connecting, suspended; each in the manual order.
    case status
    case name
    case newest
    case oldest
    /// Exactly the order the user dragged them into.
    case manual

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .status: "Active First"
        case .name: "Name"
        case .newest: "Newest First"
        case .oldest: "Oldest First"
        case .manual: "Manual (Drag to Reorder)"
        }
    }
}

/// How Tether is unlocked when it opens.
public enum AppLockMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    /// Touch ID, an Apple Watch or the Mac's login password (whatever macOS offers).
    case system
    /// A password only for Tether. It also protects the key of encrypted recordings.
    case password

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .off: "Off"
        case .system: "Touch ID or Mac Password"
        case .password: "Tether Password"
        }
    }
}

/// What the file manager's "Edit with" menu lists.
public enum EditWithMenuMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Only applications that declare an editor role for the file's type (viewers and browsers are left out).
    case editorsOnly
    /// Every application macOS offers for the file's type, and the default handler, as before.
    case systemDefault

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .editorsOnly: "Editors Only"
        case .systemDefault: "System Default (All Applications)"
        }
    }
}

/// All user preferences. Persisted as JSON in UserDefaults.
public struct AppSettings: Codable, Equatable, Sendable {
    // General
    public var restoreSessionsOnLaunch = true
    public var confirmCloseOnlineSessions = true
    /// Quitting asks first when it would end something: plain shells, transfers, port forwards.
    public var confirmQuitWhenWorkWouldEnd = true
    public var openNewSessionsInWindow = false
    public var newTabDirectory: NewTabDirectory = .current
    public var newTabPosition: NewTabPosition = .afterCurrent
    public var showSidebarArchive = false
    public var sessionSortOrder: SessionSortOrder = .status
    /// Closing the last window keeps Tether (and every session) running in the menu bar.
    public var keepRunningInMenuBar = true

    // Appearance
    public var appearance: AppAppearance = .system
    /// Accent for selections and buttons; `.none` follows the system accent colour.
    public var accentColor: TagColor = .none
    public var uiTextSize: UITextSize = .standard
    public var sidebarStyle: SidebarStyle = .detailed
    /// user@host:port under host names (styles with room for it).
    public var sidebarShowDetails = true
    /// Terminal / Files / Close buttons when the pointer is over a row.
    public var sidebarShowRowButtons = true
    public var sidebarShowFavorites = true
    /// Online and session counts on group, folder and host rows.
    public var sidebarShowCounts = true
    /// The terminal's colours, chosen apart from the app's appearance.
    public var terminalColors: TerminalColorMode = .followApp
    public var terminalLightTheme: TerminalPalette = .tetherLight
    public var terminalDarkTheme: TerminalPalette = .tetherDark

    // Terminal
    public var fontName: String = ""          // empty = system monospaced
    public var fontSize: Double = 12
    /// Terminal.app profile to mirror when `terminalColors == .terminalApp`; empty = Terminal's default profile.
    public var terminalProfile: String = ""
    /// Use the Terminal.app profile's font and size.
    public var fontFromProfile = true
    public var cursorShape: CursorShape = .block
    public var cursorBlink = false            // Terminal.app default; blinking costs CPU in every tab
    public var scrollbackLines = 10_000
    /// Programs may erase the scrollback (`clear`, `ESC[3J`) as in other terminals. Off: output never
    /// erases the history on screen (the recording keeps everything either way).
    public var programsMayClearScrollback = false
    /// Every frame a program redraws in place from the top of the screen (a build's progress, a
    /// package manager) is kept in the scrollback; off, only what it leaves on screen.
    public var keepRedrawnFrames = false
    /// "Browse" in a terminal of this Mac opens its folder in Finder (off: Tether's file manager).
    public var browseLocalInFinder = true
    /// Expand folders inline in the file browser (like a tree); off by default.
    public var inlineFolderTree = false
    /// Tabs not renamed by hand are named after the coding agent session in them (Claude Code,
    /// Codex, opencode).
    public var tabTitleFromAgent = true
    /// New keys with a passphrase: Tether keeps the passphrase in its keychain (askpass answers ssh
    /// with it, after Touch ID when that is on).
    public var rememberKeyPassphrases = true
    /// New keys are also added to the macOS ssh-agent (passphrase in the macOS keychain, the host's
    /// config gets `AddKeysToAgent` and `UseKeychain`), for Terminal, git and other programs.
    public var addNewKeysToAgent = false
    public var bell: BellMode = .visual
    /// Notifications programs send (OSC 9/777/99 — Claude Code when it finishes or asks).
    public var notifyFromPrograms = true
    /// The bell in a tab that is not being looked at notifies too.
    public var notifyOnBell = true
    public var allowMouseReporting = true
    public var copyOnSelect = false
    public var terminalCopyFormat: TerminalCopyFormat = .plain
    public var copyTerminalBackground = false
    public var ansiCopyEncoding: TerminalANSICopyEncoding = .visible
    public var findHighlight = FindHighlightStyle()
    /// System-wide switches of host features not covered by a setting of their own (see
    /// `HostFeature`); only the ones switched off are stored.
    public var hostFeatures: [String: Bool] = [:]
    /// Host panel tabs for tools a host does not have (no docker, no kubectl) are not shown.
    public var hideAbsentToolPanels = true
    /// Seconds between looks at coding agents' status on hosts where one runs in a tab.
    public var agentPollInterval: Double = 4
    /// Notify when a coding agent waits for you / when it is done.
    public var notifyAgentWaiting = true
    public var notifyAgentDone = false
    /// Tabs: a mark while the command works; idle programs (vim, less) get a faint dot or nothing.
    public var markIdlePrograms = false
    /// CPU (% of a core) above which a quiet command counts as working; seconds without output
    /// before a command counts as quiet again.
    public var workingCPUThreshold: Double = 5
    public var workingQuietDelay: Double = 3
    /// Coding agents get their own symbol on tabs and in the sidebar.
    public var showAgentIcons = true
    /// Container tools in a terminal (Docker, Docker Compose, Podman) get their own symbol on the tab.
    public var showToolIcons = true
    /// Hosts (keys) where Tether no longer suggests installing tmux to keep shells running.
    public var noTmuxSuggestion: [String] = []
    /// Servers (`SharedConnections` identity, or the host key) whose "no tmux here" notice was shown:
    /// once per server, ever.
    public var tmuxNoticeShown: [String] = []
    /// Port forwards that were running (or waiting for their connection) when Tether last ran: those
    /// listening only on this Mac come back by themselves, the others are asked about.
    public var openForwards: [UUID] = []
    /// File ▸ Save Session… (⌘S): what is chosen first, and the folder it opens in (empty: the
    /// Downloads folder).
    public var saveSessionContents: SaveSessionContents = .whole
    public var saveSessionFolder = ""
    public var floatingBars = FloatingBarSettings()
    /// Secrets masked in recordings once their session is archived.
    public var secretRedaction = SecretRedactionSettings()

    // Keyboard
    /// Off by default, like Terminal.app: Option types the characters of the keyboard layout
    /// (⌥Q is @ on Turkish and other layouts, ⌥5/⌥6 are [ ] on German, …).
    public var optionAsMeta = false
    public var keyMappings: [KeyMapping] = KeyMapping.macDefaults

    // Sessions
    public var defaultPersistence: PersistenceMode = .auto
    public var autoReconnect = true
    public var maxReconnectAttempts = 0       // 0 = unlimited
    public var reconnectBaseDelay: Double = 2
    public var reconnectMaxDelay: Double = 120
    /// Seconds a sign-in waits for an unreachable server before it counts as failed (ssh's
    /// ConnectTimeout); the server's waiting tabs then try again together, further apart each time.
    public var connectTimeout = 20
    /// Keep-alives on the shared connection, so firewalls and NAT routers do not forget an idle
    /// one: every 60 s, and patient — a connection ends only after about ten minutes without any
    /// answer (`SSHOptions.keepAliveTolerance`), so a Wi-Fi hand-over or waking from sleep does not
    /// end it. An interval set in ssh_config is kept (only its count raised). 0 sends none.
    public var serverAliveInterval = 60
    public var serverAliveCountMax = 10
    public var historyLinesOnReattach = 5_000
    /// Scrollback the server keeps for Tether's tmux/screen sessions, so output printed while
    /// disconnected can be fetched on reconnect.
    public var serverHistoryLines = 100_000
    /// Seconds without any answer from the server (awake, with the network there) before a tmux
    /// tab re-attaches through its shared connection and that connection is checked.
    public var stallTimeout: Double = 15
    /// How long the network may be away before tmux/screen tabs let go of their server sessions
    /// (they re-attach when it is back). Shorter gaps go unnoticed, as with plain ssh.
    public var networkLossGraceSeconds: Double = 20
    /// How long a shared connection may stay without an answer while the network is there before it
    /// counts as dead and is closed (its tabs then sign in again, once for the server).
    public var deadAfterSeconds: Double = 20
    /// Remember sign-in passwords typed (or unlocked from the keychain) while Tether runs, sealed by
    /// a Secure Enclave key of this run, so one password signs in every connection the server needs.
    public var rememberSignInPasswords = true
    /// Remembered sign-in passwords are forgotten this many hours after they were typed (0: only
    /// when Tether quits).
    public var forgetSignInPasswordsAfterHours = 24
    /// Also forget remembered sign-in passwords when the screen locks or the Mac sleeps.
    public var forgetSignInPasswordsOnLock = false
    /// Shared connections stay open after quitting (for `controlPersistSeconds`), so relaunching
    /// signs in nobody; off: quitting ends them at once.
    public var keepConnectionsAfterQuit = false

    // Recordings
    public var recordingEnabled = true
    public var recordingQuotaMB = 1024
    public var recordingRetentionDays = 0     // 0 = keep until quota
    /// Compress recordings older than this many days (0 = never).
    public var compressRecordingsAfterDays = 7
    /// A session's recording moves its earlier output aside as a compressed part every this many MB
    /// while the session runs (0 = never). The latest output stays uncompressed for scrolling back.
    public var recordingPartMB = 16
    /// When the storage limit is reached, a session holding more than half of it loses its oldest
    /// output first, before any other recording is removed.
    public var recordingShortenLargestFirst = true
    /// Recordings never fill the disk: below this much free space (GB) on its volume, the oldest
    /// closed recordings go — also while Tether is locked with encryption on, when they cannot be
    /// compressed (then at most twice the storage limit is kept for the unlock).
    public var recordingProtectFreeSpace = true
    public var recordingMinFreeGB = 5

    // Monitoring
    public var monitorRefreshInterval: Double = 5
    public var monitorAutoLoad = true
    /// Compact live CPU / memory / disk / GPU / latency bar above each terminal.
    public var showStatusStrip = true
    public var confirmKill = true
    public var logLines = 300
    /// The command running in a terminal (PID, time, CPU, memory, network) in the bar below it.
    public var showCommandStats = true
    /// Remember the commands run in Tether's terminals with their duration and usage (on this Mac only).
    public var keepCommandHistory = true
    /// Also keep the processes each command ran (name, PID, CPU and memory of each).
    public var keepCommandProcesses = true
    /// Also keep the connections each command had (remote addresses, bytes moved).
    public var keepCommandConnections = true
    /// A tiny watcher on each host notices commands the moment they start or end (also short ones),
    /// so nothing is looked at while shells wait. Off: terminals are looked at every few seconds.
    public var commandWatchEnabled = true
    /// How often the watcher checks the shells, in seconds.
    public var commandWatchInterval: Double = 0.5
    /// How often a running command is measured, in seconds.
    public var commandLookInterval: Double = 3
    /// How often traffic by process is sampled, in seconds.
    public var trafficInterval: Double = 2
    /// Days the command history is kept (0 = until the per-host limit).
    public var commandHistoryDays = 90
    /// Disk space the command history may take; the oldest commands go first.
    public var commandHistoryMaxMB = 50

    // Transfers
    /// Files sent at the same time (each with its own scp).
    public var transferParallel = 3
    /// When several files are packed into one tar stream instead of being sent one by one.
    public var transferArchiveMode: TransferArchiveMode = .auto
    /// `.auto` packs transfers with at least this many files.
    public var transferArchiveThreshold = 5
    /// Compress packed transfers (before 0.9: a switch, read once into `transferCompression`).
    public var transferCompress = true
    /// How packed transfers are compressed. Helps on slow links, costs CPU on fast ones.
    public var transferCompression: TransferCompression = .auto
    /// Where files pasted or dropped into a terminal are uploaded (hold ⌥ to be asked anyway).
    public var uploadDestination: UploadDestination = .currentFolder
    /// After such an upload, type the uploaded paths into the terminal.
    public var uploadTypesPaths = true
    /// Downloads from the file manager go here; empty = the Downloads folder.
    public var downloadFolder = ""
    /// Ask for a folder every time something is downloaded.
    public var askWhereToDownload = false

    // Editing
    /// The application chosen in Settings ▸ Editor for the file manager's "Edit with" menu (path to
    /// a `.app` bundle; empty = none). Kept even when the app is on an unmounted disk.
    public var editorAppPath = ""
    /// Offer only `editorAppPath` in "Edit with" (plus Other Application…); off shows the other
    /// editors and the default handler when it is an editor too.
    public var alwaysUseEditor = false
    /// Which applications the "Edit with" menu lists when "Always use this application" is off.
    public var editWithMenuMode: EditWithMenuMode = .editorsOnly

    // Updates
    /// At launch (and once a day), ask GitHub whether a newer release exists (one request to api.github.com).
    public var checkForUpdates = true
    /// A newer release is fetched and built in the background; it is installed only when the user
    /// chooses Restart to Update and confirms (never on quit).
    public var installUpdatesAutomatically = true

    // Passwords
    /// Ask for Touch ID (or the Mac's password) before a saved password is used.
    // Security
    public var appLockMode: AppLockMode = .off
    /// Lock again when the Mac sleeps or its screen locks.
    public var lockOnSleep = true
    /// With a Tether password: Touch ID (or the Mac password) unlocks too. The key of encrypted
    /// recordings is then also kept in the login keychain.
    public var unlockWithTouchID = false
    /// New recordings are encrypted (AES-256-GCM, key in the keychain or behind the Tether password).
    public var encryptRecordings = false
    /// macOS Secure Keyboard Entry while a terminal waits for a password, so no other app can read the keys.
    public var secureKeyboardAtPasswordPrompts = true

    public var requireAuthForSavedPasswords = true
    /// After a successful check, saved passwords can be used without asking again for this long (seconds).
    public var authGraceSeconds = 300
    /// Notice password prompts in terminals (sudo, su, ssh, …) and offer to fill a saved password.
    public var detectPasswordPrompts = true
    /// Fill a saved password into a terminal prompt as soon as it appears (after Touch ID, if required).
    public var autoFillPasswordPrompts = true

    // SSH
    public var sshConfigPath: String = ""     // empty = ~/.ssh/config
    /// Extra ssh_config files read after Tether Private and before the shared config.
    public var externalSSHConfigs: [ExternalSSHConfig] = []
    /// Source ID where Add Host saves by default ("private", "shared" or "external:<uuid>").
    public var defaultNewHostSourceID: String = "private"
    public var sshBinary = "/usr/bin/ssh"
    public var scpBinary = "/usr/bin/scp"
    public var useControlMaster = true
    public var controlPersistSeconds = 600
    public var hostKeyPolicy: HostKeyPolicy = .ask

    /// Bumped when defaults change in a way existing users should get too (see `migrate`).
    public var version = AppSettings.currentVersion
    public static let currentVersion = 9

    public init() {}

    /// Applies changed defaults to settings saved by older versions.
    public mutating func migrate() {
        if version < 2 {
            cursorBlink = false
            if monitorRefreshInterval < 5 { monitorRefreshInterval = 5 }
        }
        if version < 3 {
            showSidebarArchive = false
        }
        if version < 4 {
            // Option as Meta swallowed characters typed with Option (⌥Q → @ on Turkish keyboards).
            optionAsMeta = false
        }
        if version < 5 {
            // Forced keep-alives (10 s × 3) and a 6 s stall limit ended connections that plain ssh
            // keeps — after sleep, on a Wi-Fi hand-over — and every tab then asked for the password.
            if serverAliveInterval == 10 && serverAliveCountMax == 3 { serverAliveInterval = 0 }
            if stallTimeout == 6 { stallTimeout = 15 }
            stallTimeout = min(max(stallTimeout, 5), 120)    // the range Settings offers now
        }
        if version < 6 {
            // 45 s of silence before a connection counted as dead kept tabs waiting with no word
            // after a network change; a live connection answers within seconds.
            if deadAfterSeconds == 45 { deadAfterSeconds = 20 }
        }
        if version < 7 {
            // Small files one by one cost a copy each: from 5 files on they go as one stream.
            if transferArchiveThreshold == 20 { transferArchiveThreshold = 5 }
            // The switch became a choice of method; off stays off.
            transferCompression = transferCompress ? .auto : .off
        }
        if version < 8 {
            // A server that cannot be reached was tried every 30 s by each of its tabs; now its
            // tabs try together, further apart each time, up to 2 minutes.
            if reconnectMaxDelay == 30 { reconnectMaxDelay = 120 }
        }
        if version < 9 {
            // No keep-alives let firewalls and NAT routers forget idle connections; patient ones
            // (60 s, ending only after ten minutes without an answer) keep them without ending any
            // on a short outage.
            if serverAliveInterval == 0 && serverAliveCountMax == 3 { serverAliveInterval = 60; serverAliveCountMax = 10 }
        }
        version = Self.currentVersion
    }

    public var resolvedSSHConfigURL: URL {
        if sshConfigPath.isEmpty { return AppPaths.defaultSSHConfig }
        return URL(fileURLWithPath: (sshConfigPath as NSString).expandingTildeInPath)
    }

    private enum LegacyKeys: String, CodingKey { case theme }

    mutating func adoptLegacyTheme(_ theme: TerminalThemeChoice) {
        switch theme {
        case .system: terminalColors = .terminalApp
        case .light: terminalColors = .alwaysLight; terminalLightTheme = .basicLight
        case .dark: terminalColors = .alwaysDark; terminalDarkTheme = .basicDark
        case .solarizedLight: terminalColors = .alwaysLight; terminalLightTheme = .solarizedLight
        case .solarizedDark: terminalColors = .alwaysDark; terminalDarkTheme = .solarizedDark
        }
    }

    // Decode tolerantly so that new settings never wipe old ones.
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func d<T: Decodable>(_ key: CodingKeys, _ into: inout T) {
            if let v = try? c.decode(T.self, forKey: key) { into = v }
        }
        version = (try? c.decode(Int.self, forKey: .version)) ?? 1
        d(.restoreSessionsOnLaunch, &restoreSessionsOnLaunch)
        d(.confirmCloseOnlineSessions, &confirmCloseOnlineSessions)
        d(.confirmQuitWhenWorkWouldEnd, &confirmQuitWhenWorkWouldEnd)
        d(.openNewSessionsInWindow, &openNewSessionsInWindow)
        d(.newTabDirectory, &newTabDirectory)
        d(.newTabPosition, &newTabPosition)
        d(.showSidebarArchive, &showSidebarArchive)
        d(.sessionSortOrder, &sessionSortOrder)
        d(.keepRunningInMenuBar, &keepRunningInMenuBar)
        d(.fontName, &fontName)
        d(.fontSize, &fontSize)
        d(.appearance, &appearance)
        d(.accentColor, &accentColor)
        d(.uiTextSize, &uiTextSize)
        d(.sidebarStyle, &sidebarStyle)
        d(.sidebarShowDetails, &sidebarShowDetails)
        d(.sidebarShowRowButtons, &sidebarShowRowButtons)
        d(.sidebarShowFavorites, &sidebarShowFavorites)
        d(.sidebarShowCounts, &sidebarShowCounts)
        d(.terminalLightTheme, &terminalLightTheme)
        d(.terminalDarkTheme, &terminalDarkTheme)
        if let mode = try? c.decode(TerminalColorMode.self, forKey: .terminalColors) {
            terminalColors = mode
        } else {
            // Saved before 0.8: keep the colours the terminal had (the old default was the profile).
            let legacy = try? decoder.container(keyedBy: LegacyKeys.self).decode(TerminalThemeChoice.self, forKey: .theme)
            adoptLegacyTheme(legacy ?? .system)
        }
        d(.terminalProfile, &terminalProfile)
        d(.fontFromProfile, &fontFromProfile)
        d(.cursorShape, &cursorShape)
        d(.cursorBlink, &cursorBlink)
        d(.scrollbackLines, &scrollbackLines)
        d(.programsMayClearScrollback, &programsMayClearScrollback)
        d(.keepRedrawnFrames, &keepRedrawnFrames)
        d(.browseLocalInFinder, &browseLocalInFinder)
        d(.inlineFolderTree, &inlineFolderTree)
        d(.tabTitleFromAgent, &tabTitleFromAgent)
        d(.rememberKeyPassphrases, &rememberKeyPassphrases)
        d(.addNewKeysToAgent, &addNewKeysToAgent)
        d(.bell, &bell)
        d(.notifyFromPrograms, &notifyFromPrograms)
        d(.notifyOnBell, &notifyOnBell)
        d(.allowMouseReporting, &allowMouseReporting)
        d(.copyOnSelect, &copyOnSelect)
        d(.terminalCopyFormat, &terminalCopyFormat)
        d(.copyTerminalBackground, &copyTerminalBackground)
        d(.ansiCopyEncoding, &ansiCopyEncoding)
        d(.findHighlight, &findHighlight)
        d(.hostFeatures, &hostFeatures)
        d(.hideAbsentToolPanels, &hideAbsentToolPanels)
        d(.agentPollInterval, &agentPollInterval)
        d(.notifyAgentWaiting, &notifyAgentWaiting)
        d(.notifyAgentDone, &notifyAgentDone)
        d(.markIdlePrograms, &markIdlePrograms)
        d(.workingCPUThreshold, &workingCPUThreshold)
        d(.workingQuietDelay, &workingQuietDelay)
        d(.showAgentIcons, &showAgentIcons)
        d(.showToolIcons, &showToolIcons)
        d(.noTmuxSuggestion, &noTmuxSuggestion)
        d(.tmuxNoticeShown, &tmuxNoticeShown)
        d(.openForwards, &openForwards)
        d(.saveSessionContents, &saveSessionContents)
        d(.saveSessionFolder, &saveSessionFolder)
        d(.floatingBars, &floatingBars)
        d(.secretRedaction, &secretRedaction)
        d(.optionAsMeta, &optionAsMeta)
        d(.keyMappings, &keyMappings)
        d(.defaultPersistence, &defaultPersistence)
        d(.autoReconnect, &autoReconnect)
        d(.maxReconnectAttempts, &maxReconnectAttempts)
        d(.reconnectBaseDelay, &reconnectBaseDelay)
        d(.reconnectMaxDelay, &reconnectMaxDelay)
        d(.connectTimeout, &connectTimeout)
        d(.serverAliveInterval, &serverAliveInterval)
        d(.serverAliveCountMax, &serverAliveCountMax)
        d(.historyLinesOnReattach, &historyLinesOnReattach)
        d(.serverHistoryLines, &serverHistoryLines)
        d(.stallTimeout, &stallTimeout)
        d(.networkLossGraceSeconds, &networkLossGraceSeconds)
        d(.deadAfterSeconds, &deadAfterSeconds)
        d(.rememberSignInPasswords, &rememberSignInPasswords)
        d(.forgetSignInPasswordsAfterHours, &forgetSignInPasswordsAfterHours)
        d(.forgetSignInPasswordsOnLock, &forgetSignInPasswordsOnLock)
        d(.keepConnectionsAfterQuit, &keepConnectionsAfterQuit)
        d(.recordingEnabled, &recordingEnabled)
        d(.recordingQuotaMB, &recordingQuotaMB)
        d(.recordingRetentionDays, &recordingRetentionDays)
        d(.compressRecordingsAfterDays, &compressRecordingsAfterDays)
        d(.recordingPartMB, &recordingPartMB)
        d(.recordingShortenLargestFirst, &recordingShortenLargestFirst)
        d(.recordingProtectFreeSpace, &recordingProtectFreeSpace)
        d(.recordingMinFreeGB, &recordingMinFreeGB)
        d(.monitorRefreshInterval, &monitorRefreshInterval)
        d(.monitorAutoLoad, &monitorAutoLoad)
        d(.showStatusStrip, &showStatusStrip)
        d(.confirmKill, &confirmKill)
        d(.logLines, &logLines)
        d(.showCommandStats, &showCommandStats)
        d(.keepCommandHistory, &keepCommandHistory)
        d(.commandHistoryDays, &commandHistoryDays)
        d(.commandHistoryMaxMB, &commandHistoryMaxMB)
        d(.keepCommandProcesses, &keepCommandProcesses)
        d(.commandWatchEnabled, &commandWatchEnabled)
        d(.commandWatchInterval, &commandWatchInterval)
        d(.commandLookInterval, &commandLookInterval)
        d(.trafficInterval, &trafficInterval)
        d(.keepCommandConnections, &keepCommandConnections)
        d(.transferParallel, &transferParallel)
        d(.transferArchiveMode, &transferArchiveMode)
        d(.transferArchiveThreshold, &transferArchiveThreshold)
        d(.transferCompress, &transferCompress)
        d(.transferCompression, &transferCompression)
        d(.uploadDestination, &uploadDestination)
        d(.uploadTypesPaths, &uploadTypesPaths)
        d(.downloadFolder, &downloadFolder)
        d(.askWhereToDownload, &askWhereToDownload)
        d(.editorAppPath, &editorAppPath)
        d(.alwaysUseEditor, &alwaysUseEditor)
        d(.editWithMenuMode, &editWithMenuMode)
        d(.checkForUpdates, &checkForUpdates)
        d(.installUpdatesAutomatically, &installUpdatesAutomatically)
        d(.appLockMode, &appLockMode)
        d(.lockOnSleep, &lockOnSleep)
        d(.unlockWithTouchID, &unlockWithTouchID)
        d(.encryptRecordings, &encryptRecordings)
        d(.secureKeyboardAtPasswordPrompts, &secureKeyboardAtPasswordPrompts)
        d(.requireAuthForSavedPasswords, &requireAuthForSavedPasswords)
        d(.authGraceSeconds, &authGraceSeconds)
        d(.detectPasswordPrompts, &detectPasswordPrompts)
        d(.autoFillPasswordPrompts, &autoFillPasswordPrompts)
        d(.sshConfigPath, &sshConfigPath)
        d(.externalSSHConfigs, &externalSSHConfigs)
        d(.defaultNewHostSourceID, &defaultNewHostSourceID)
        d(.sshBinary, &sshBinary)
        d(.scpBinary, &scpBinary)
        d(.useControlMaster, &useControlMaster)
        d(.controlPersistSeconds, &controlPersistSeconds)
        d(.hostKeyPolicy, &hostKeyPolicy)
    }
}

/// Observable wrapper that persists `AppSettings` on every change.
@MainActor
@Observable
public final class SettingsStore {
    public static let shared = SettingsStore()
    private static let defaultsKey = "TetherSettings.v1"

    /// Optional observer invoked after `settings` actually changes (used by `AppModel` to run
    /// settings side effects once centrally instead of once per open SwiftUI window).
    @ObservationIgnored public var onDidChange: (() -> Void)?

    public var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            if let data = try? JSONEncoder().encode(settings) {
                defaults.set(data, forKey: Self.defaultsKey)
            }
            let pinned = SecuritySettings(settings)
            if pinned != SecuritySettings(oldValue) { SecuritySettings.pin(pinned) }
            onDidChange?()
        }
    }

    /// Security settings found changed outside Tether (and put back) at launch, if any.
    public private(set) var tamperedSecuritySettings: [String] = []

    /// Separate defaults suite for tests (TETHER_DEFAULTS_SUITE), otherwise the app's own defaults.
    private let defaults: UserDefaults = AppPaths.defaults

    /// Settings were saved before this launch (false on the very first launch: the place to ask
    /// how Tether should look).
    public let hadSavedSettings: Bool

    public init() {
        let savedData = defaults.data(forKey: Self.defaultsKey)
        hadSavedSettings = savedData != nil
        if let data = savedData,
           var decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            decoded.migrate()
            settings = decoded
        } else {
            settings = AppSettings()
        }
        // "Type the uploaded paths" used to be a preference of the upload sheet alone: carried over once.
        if let typed = defaults.object(forKey: "upload.pastePaths") as? Bool {
            settings.uploadTypesPaths = typed
            defaults.removeObject(forKey: "upload.pastePaths")
        }
        // Never run an ssh/scp that is missing, not executable or in a temporary folder.
        let defaults = AppSettings()
        settings.sshBinary = SecuritySettings.usableProgram(settings.sshBinary, fallback: defaults.sshBinary)
        settings.scpBinary = SecuritySettings.usableProgram(settings.scpBinary, fallback: defaults.scpBinary)
        // The keychain copy of the security settings wins over the preferences file.
        switch SecuritySettings.pinned() {
        case .pinned(var pinned):
            pinned.sshBinary = SecuritySettings.usableProgram(pinned.sshBinary, fallback: defaults.sshBinary)
            pinned.scpBinary = SecuritySettings.usableProgram(pinned.scpBinary, fallback: defaults.scpBinary)
            tamperedSecuritySettings = pinned.differences(from: SecuritySettings(settings))
            if !tamperedSecuritySettings.isEmpty { pinned.apply(to: &settings) }
        case .missing:
            // No keychain copy yet (first launch of this version, or it was removed): keep what the
            // preferences say, but list what differs from the defaults so the user can check it.
            unpinnedNonDefaults = SecuritySettings(AppSettings()).differences(from: SecuritySettings(settings))
            SecuritySettings.pin(SecuritySettings(settings))
        case .unavailable, .unreadable:
            // Keep the existing pin intact when it could not be verified. A later launch
            // can read it again once the keychain becomes available.
            break
        }
    }

    /// Security settings that differed from the defaults when no keychain copy existed (to review).
    public private(set) var unpinnedNonDefaults: [String] = []

    /// Writes the settings even when nothing changed (the first-launch setup was seen, also when
    /// the user kept every default).
    public func save() {
        if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    /// Ask how Tether should look: nothing was saved before this launch (never for test and demo
    /// runs, which use their own defaults suite, unless TETHER_SHOW_SETUP asks for it).
    public var wantsFirstLaunchSetup: Bool {
        if AppPaths.debugOverride("TETHER_SHOW_SETUP") != nil { return true }
        return !hadSavedSettings && AppPaths.debugOverride("TETHER_DEFAULTS_SUITE") == nil
    }

    /// Everything back to defaults except the security settings (App Lock, encryption, where
    /// passwords go …): those change only in their own places, with confirmation.
    public func resetToDefaults() {
        var fresh = AppSettings()
        SecuritySettings(settings).apply(to: &fresh)
        settings = fresh
    }
}

/// What File ▸ Save Session… (⌘S) saves.
public enum SaveSessionContents: String, Codable, CaseIterable, Sendable {
    /// Everything the session has shown since it started (its recording), however long.
    case whole
    /// What the terminal holds now.
    case terminal
    /// The last command run in it: its line and all it printed.
    case lastCommand

    public var title: String {
        switch self {
        case .whole: "Whole session"
        case .terminal: "What the terminal holds now"
        case .lastCommand: "The last command and its output"
        }
    }
}
