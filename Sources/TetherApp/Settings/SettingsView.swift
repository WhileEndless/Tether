import AppKit
import SwiftUI
import UniformTypeIdentifiers
import MonitorKit
import TetherCore
import SSHTransport
import RecordingKit
import TerminalUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var selectedTab: SettingsTab = .general
    @State private var search = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Search settings", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search all settings")
                if !search.isEmpty { Button("Clear") { search = "" } }
            }
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 6)
            if search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                tabs
            } else {
                SettingsSearchResults(query: search) { target in
                    search = ""
                    // The TabView is recreated when search results disappear. Selecting after
                    // that transition keeps the chosen tab instead of falling back to General.
                    DispatchQueue.main.async { selectedTab = target.tab }
                }
            }
        }
        .frame(width: 660, height: 600)
    }

    private var tabs: some View {
        TabView(selection: $selectedTab) {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }.tag(SettingsTab.general)
            AppearanceSettings().tabItem { Label("Appearance", systemImage: "paintpalette") }.tag(SettingsTab.appearance)
            TerminalSettings().tabItem { Label("Terminal", systemImage: "terminal") }.tag(SettingsTab.terminal)
            KeyboardSettings().tabItem { Label("Keyboard", systemImage: "keyboard") }.tag(SettingsTab.keyboard)
            SessionSettings().tabItem { Label("Sessions", systemImage: "arrow.triangle.2.circlepath") }.tag(SettingsTab.sessions)
            RecordingSettings().tabItem { Label("Recordings", systemImage: "record.circle") }.tag(SettingsTab.recordings)
            TransferSettings().tabItem { Label("Transfers", systemImage: "arrow.up.arrow.down.circle") }.tag(SettingsTab.transfers)
            EditorSettings().tabItem { Label("Editor", systemImage: "square.and.pencil") }.tag(SettingsTab.editor)
            MonitoringSettings().tabItem { Label("Monitoring", systemImage: "gauge.with.dots.needle.33percent") }.tag(SettingsTab.monitoring)
            SecuritySettingsPane().tabItem { Label("Security", systemImage: "lock") }.tag(SettingsTab.security)
            PasswordSettings().tabItem { Label("Passwords", systemImage: "key") }.tag(SettingsTab.passwords)
            SSHSettings().tabItem { Label("SSH", systemImage: "lock.shield") }.tag(SettingsTab.ssh)
        }
        .background(SettingsToolbarTabFix(
            selectedIndex: SettingsTab.allCases.firstIndex(of: selectedTab) ?? 0,
            titles: SettingsTab.allCases.map(\.title)
        ) { index in
            guard SettingsTab.allCases.indices.contains(index) else { return }
            selectedTab = SettingsTab.allCases[index]
        })
    }
}

private enum SettingsTab: String, CaseIterable {
    case general, appearance, terminal, keyboard, sessions, recordings, transfers, editor, monitoring, security, passwords, ssh

    var title: String {
        switch self {
        case .general: "General"
        case .appearance: "Appearance"
        case .terminal: "Terminal"
        case .keyboard: "Keyboard"
        case .sessions: "Sessions"
        case .recordings: "Recordings"
        case .transfers: "Transfers"
        case .editor: "Editor"
        case .monitoring: "Monitoring"
        case .security: "Security"
        case .passwords: "Passwords"
        case .ssh: "SSH"
        }
    }
}

/// SwiftUI puts the settings tabs in the window toolbar in a `Settings` scene. When the window is
/// too narrow, AppKit moves the clipped tabs into the toolbar's `>>` overflow menu, but SwiftUI's
/// menu form items are disabled and have no action, so they look dim and cannot be clicked.
/// This keeps the native toolbar tabs and replaces only those overflow menu items with enabled
/// ones that select the matching tab.
private struct SettingsToolbarTabFix: NSViewRepresentable {
    var selectedIndex: Int
    var titles: [String]
    var select: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(select: select) }

    func makeNSView(context: Context) -> PatchView {
        let view = PatchView()
        view.coordinator = context.coordinator
        view.selectedIndex = selectedIndex
        view.titles = titles
        return view
    }

    func updateNSView(_ view: PatchView, context: Context) {
        context.coordinator.select = select
        view.coordinator = context.coordinator
        view.selectedIndex = selectedIndex
        view.titles = titles
        view.patch()
    }

    final class Coordinator: NSObject, NSMenuItemValidation {
        var select: (Int) -> Void
        init(select: @escaping (Int) -> Void) { self.select = select }
        @objc func choose(_ sender: NSMenuItem) { select(sender.tag) }
        func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
            menuItem.isEnabled = true
            return true
        }
    }

    final class PatchView: NSView {
        weak var coordinator: Coordinator?
        var selectedIndex = 0
        var titles: [String] = []
        private var observers: [NSObjectProtocol] = []
        private var timer: Timer?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopWatching()
            guard let window else {
                patch()
                return
            }
            // SwiftUI rewrites the toolbar items' menu forms when the app resigns or regains
            // focus. Patch on those notifications, and keep a light timer as a fallback so the
            // overflow menu stays usable after switching apps and coming back.
            let center = NotificationCenter.default
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.patch() }
                })
            }
            for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                         NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
                observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.patch()
                        DispatchQueue.main.async { [weak self] in self?.patch() }
                    }
                })
            }
            let timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.patch() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
            patch()
            DispatchQueue.main.async { [weak self] in self?.patch() }
        }

        private func stopWatching() {
            timer?.invalidate()
            timer = nil
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
        }

        deinit {
            timer?.invalidate()
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func patch() {
            guard let window, let toolbar = window.toolbar, let coordinator else { return }
            for (position, item) in toolbar.items.enumerated() {
                let index = titles.firstIndex(of: item.label) ?? (position < titles.count ? position : nil)
                guard let index else { continue }
                let title = titles[index]
                if let current = item.menuFormRepresentation, current.target === coordinator {
                    current.isEnabled = true
                    current.state = index == selectedIndex ? .on : .off
                    continue
                }
                let menuItem = NSMenuItem(title: title, action: #selector(Coordinator.choose(_:)), keyEquivalent: "")
                menuItem.target = coordinator
                menuItem.tag = index
                menuItem.image = item.menuFormRepresentation?.image
                menuItem.isEnabled = true
                menuItem.state = index == selectedIndex ? .on : .off
                item.menuFormRepresentation = menuItem
            }
        }
    }
}

private enum SettingsSearchTarget: Hashable { case tab(SettingsTab)
    var tab: SettingsTab {
        switch self { case .tab(let tab): tab }
    }
}

private struct SettingsSearchResults: View {
    struct Entry: Identifiable { let target: SettingsSearchTarget; let title: String; let detail: String; var id: String { target.tab.rawValue + title } }
    let query: String
    let choose: (SettingsSearchTarget) -> Void
    private let entries: [Entry] = [
        .init(target: .tab(.general), title: "Startup and updates", detail: "restore sessions, menu bar, update checks and downloads"),
        .init(target: .tab(.general), title: "Tabs and windows", detail: "new tab placement, closing, naming and Finder browsing"),
        .init(target: .tab(.appearance), title: "Appearance and sidebar", detail: "theme, accent color, text size, sidebar details, counts and archive"),
        .init(target: .tab(.terminal), title: "Terminal font and cursor", detail: "font, size, cursor shape and blinking"),
        .init(target: .tab(.terminal), title: "Terminal behavior", detail: "scrollback, bell, mouse reporting and notifications"),
        .init(target: .tab(.terminal), title: "Terminal copying", detail: "copy format, plain text, styled text, ANSI escape codes, terminal background and copy on selection"),
        .init(target: .tab(.terminal), title: "Terminal find", detail: "highlight, match colors, scroller marks and search delay"),
        .init(target: .tab(.keyboard), title: "Keyboard mappings", detail: "Option as Meta and custom terminal key bindings"),
        .init(target: .tab(.sessions), title: "Session persistence and reconnect", detail: "tmux, screen, history, retries, keep-alives and timeouts"),
        .init(target: .tab(.recordings), title: "Recordings", detail: "record terminal output, storage limit, compression, retention and free space"),
        .init(target: .tab(.transfers), title: "Transfers", detail: "upload destination, download location, archive mode, compression and parallelism"),
        .init(target: .tab(.editor), title: "Editor for Edit with", detail: "preferred editor, Edit with menu filter, always use this application and editor list"),
        .init(target: .tab(.monitoring), title: "Host monitoring", detail: "host panel, background monitoring, status bar, processes, history, traffic and logs"),
        .init(target: .tab(.security), title: "Security and app lock", detail: "encryption, lock, privacy and protected app access"),
        .init(target: .tab(.passwords), title: "Passwords and sign-in memory", detail: "Keychain, password prompts, remembered sign-ins and lock behavior"),
        .init(target: .tab(.ssh), title: "SSH configuration", detail: "ssh config, host keys, connection sharing, keys, control master and Cyberduck import"),
    ]
    var body: some View {
        let words = query.lowercased().split(whereSeparator: { $0.isWhitespace })
        let matches = entries.filter { entry in
            let haystack = (entry.title + " " + entry.detail + " " + entry.target.tab.rawValue).lowercased()
            return words.allSatisfy { haystack.contains($0) }
        }
        List(matches) { entry in
            Button { choose(entry.target) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title)
                    Text("\(entry.target.tab.rawValue.capitalized) · \(entry.detail)").font(.caption).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
        }
        .overlay { if matches.isEmpty { ContentUnavailableView("No settings found", systemImage: "magnifyingglass", description: Text("Try a different term.")) } }
    }
}

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model
    @State private var confirmReset = false

    var body: some View {
        @Bindable var store = model.settingsStore
        Form {
            Section {
                Toggle("Re-attach persistent sessions on launch", isOn: $store.settings.restoreSessionsOnLaunch)
                Toggle("Keep running in the menu bar when the window is closed", isOn: $store.settings.keepRunningInMenuBar)
            } header: {
                Text("Startup")
            } footer: {
                Text("In the menu bar, closing the window hides Tether from the Dock while every session keeps running; click the menu bar icon to open it again with its tabs. ⌘Q quits (persistent sessions re-attach next time).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Check for a new version at launch and once a day", isOn: $store.settings.checkForUpdates)
                Toggle("Download updates in the background", isOn: $store.settings.installUpdatesAutomatically)
                    .onChange(of: store.settings.installUpdatesAutomatically) { _, on in if !on { Updater.shared.stop() } }
                UpdateStatusPanel(compact: true)
            } header: {
                Text("Updates")
            } footer: {
                Text("The check is one request to GitHub; nothing about you is sent. A newer release's source is downloaded into a temporary folder and built in the background (a few minutes the first time, much less later: only what changed is compiled again; at low priority; it needs Apple's command line tools — without them you get the release page), then installed with make install only when you choose Restart to Update and confirm — never by itself, also not when Tether quits. Tabs in tmux or screen re-attach after the restart.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Tabs & Windows") {
                Toggle("Open new sessions in a separate window", isOn: $store.settings.openNewSessionsInWindow)
                Picker("New tabs open", selection: $store.settings.newTabPosition) {
                    ForEach(NewTabPosition.allCases) { Text($0.title).tag($0) }
                }
                Picker("New tabs to the same host start in", selection: $store.settings.newTabDirectory) {
                    ForEach(NewTabDirectory.allCases) { Text($0.title).tag($0) }
                }
                .help("⌘T and New Session to Same Host: the folder the current tab's shell is in, or the home folder")
                Toggle("Ask before closing an online session", isOn: $store.settings.confirmCloseOnlineSessions)
                Toggle("Name tabs after coding agent sessions", isOn: $store.settings.tabTitleFromAgent)
                    .help("A tab running Claude Code, Codex or opencode (in tmux) takes the name of its session, unless you renamed the tab yourself")
                Toggle("Browse folders of this Mac in Finder", isOn: $store.settings.browseLocalInFinder)
                    .help("Browse (⌘E) in a terminal of this Mac opens its folder in Finder; off, in Tether's file manager. Hosts always use the file manager.")
                Toggle("Expand folders inline in the file browser", isOn: $store.settings.inlineFolderTree)
                    .help("Show a folder's contents right below it, indented, on a single click (or → / ←). Off by default; double-click, Return or ⌘↓ still opens folders.")
                Picker("Sort sessions under a host", selection: $store.settings.sessionSortOrder) {
                    ForEach(SessionSortOrder.allCases) { Text($0.title).tag($0) }
                }
            }
            Section {
                Button("Restore All Settings to Defaults…", role: .destructive) { confirmReset = true }
                    .confirmationDialog("Restore all settings to their defaults?", isPresented: $confirmReset) {
                        Button("Restore Defaults", role: .destructive) { store.resetToDefaults() }
                    } message: {
                        Text("Security settings (App Lock, encryption, saved-password checks, the ssh program and config) are kept; change those in their own sections.")
                    }
            }
            Section {
                HStack {
                    Text("Tether \(AppInfo.bundleVersion)")
                    Spacer()
                    Link("GitHub", destination: AppInfo.repository)
                    Link("Report an Issue", destination: AppInfo.issues)
                }
                .font(.callout)
            }
        }
        .formStyle(.grouped)
    }
}

private struct AppearanceSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var store = model.settingsStore
        let style = store.settings.sidebarStyle
        Form {
            Section {
                AppearanceModePicker(settings: $store.settings)
                    .padding(.vertical, 4)
                LabeledContent("Accent color") { AccentPicker(accent: $store.settings.accentColor) }
                TextSizePicker(size: $store.settings.uiTextSize)
            } header: {
                Text("Window")
            } footer: {
                Text("Automatic follows the Mac's light or dark setting. The text and icon size applies to the sidebar, tabs and host panel (⌥⌘+ and ⌥⌘− change it from anywhere).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Sidebar") {
                SidebarStylePicker(style: $store.settings.sidebarStyle, accent: store.settings.accentColor.color ?? .accentColor)
                    .padding(.vertical, 4)
                Toggle("Show user and address under host names", isOn: $store.settings.sidebarShowDetails)
                    .disabled(!style.canShowDetails)
                Toggle("Show buttons when the pointer is over a row", isOn: $store.settings.sidebarShowRowButtons)
                    .disabled(!style.canShowRowButtons)
                Toggle("Show counts on groups and hosts", isOn: $store.settings.sidebarShowCounts)
                    .disabled(!style.canShowCounts)
                Toggle("Show Favorites", isOn: $store.settings.sidebarShowFavorites)
                Toggle("Show archive", isOn: $store.settings.showSidebarArchive)
                if !style.canShowDetails || !style.canShowRowButtons {
                    Text("\(style.title) keeps rows short, so some of these have no room. Pick Detailed or Flat to see addresses.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                TerminalColorsPicker(settings: $store.settings)
                    .padding(.vertical, 4)
            } header: {
                Text("Terminal Colors")
            } footer: {
                Text("The terminal's colors are separate from the window's: a light window can keep a dark terminal.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Terminal Font") {
                if !(store.settings.terminalColors == .terminalApp && store.settings.fontFromProfile) {
                    HStack {
                        TextField("Font", text: $store.settings.fontName, prompt: Text("System monospaced (SF Mono)"))
                        Button("Choose…") { FontPicker.show(current: store.settings.terminalFontName) { store.settings.fontName = $0 } }
                    }
                    Stepper("Size: \(Int(store.settings.fontSize)) pt", value: $store.settings.fontSize, in: 8...40)
                } else {
                    Text("The font comes from the Terminal.app profile (see Terminal Colors).")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Picker("Cursor", selection: $store.settings.cursorShape) {
                    ForEach(CursorShape.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Blinking cursor", isOn: $store.settings.cursorBlink)
            }
            Section {
                Button("Set Up Appearance Again…") { openWindow(id: "setup") }
            }
        }
        .formStyle(.grouped)
    }
}

private struct TerminalSettings: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var store = model.settingsStore
        Form {
            Section("Behavior") {
                Stepper("Lines kept in memory: \(store.settings.scrollbackLines.formatted())",
                        value: $store.settings.scrollbackLines, in: 1_000...200_000, step: 5_000)
                Text("Older output stays in the session recording on disk: it is still searchable and can be opened with “Open Full History” when you scroll to the top. Fewer lines in memory keep long sessions light.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Keep every frame a program redraws in place", isOn: $store.settings.keepRedrawnFrames)
                Text("Off: a build's progress (docker compose build, npm install) leaves in the history what it shows at the end, not each update on the way. On: every update is kept, as it was drawn.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Programs may clear the scrollback", isOn: $store.settings.programsMayClearScrollback)
                Text("Off: `clear`, and programs that redraw everything (Claude Code), clear the screen but never erase the history above it. On: they erase it as in other terminals. Either way the recording keeps everything, for search, export and the transcript, where repeated redraws appear once.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Bell", selection: $store.settings.bell) {
                    ForEach(BellMode.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Show notifications from programs (Claude Code, builds…)", isOn: $store.settings.notifyFromPrograms)
                Toggle("Notify when the bell rings in a tab you are not looking at", isOn: $store.settings.notifyOnBell)
                Text("Programs can ask for attention — `printf '\\e]9;Done\\a'` after a long job. Tether understands the common sequences (OSC 9, OSC 777, OSC 99, the bell, also passed through tmux), marks the tab with a bell and, when you are not looking at it, shows a macOS notification.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Allow programs to use the mouse (vim, htop, tmux…)", isOn: $store.settings.allowMouseReporting)
                Text("Hold ⌥ while selecting to select text even when a program captures the mouse.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Copying") {
                Picker("Default copy format", selection: $store.settings.terminalCopyFormat) {
                    ForEach(TerminalCopyFormat.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Include terminal background", isOn: $store.settings.copyTerminalBackground)
                Picker("ANSI copy encoding", selection: $store.settings.ansiCopyEncoding) {
                    ForEach(TerminalANSICopyEncoding.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Copy text on selection", isOn: $store.settings.copyOnSelect)
            }
            Section("Tabs") {
                Toggle("Show coding agents' symbols (Claude Code, Codex, …)", isOn: $store.settings.showAgentIcons)
                Toggle("Show container tools' symbols (Docker, Docker Compose, Podman)", isOn: $store.settings.showToolIcons)
                Toggle("Mark programs that are open but idle (vim, less)", isOn: $store.settings.markIdlePrograms)
                Picker("A quiet command is working above", selection: $store.settings.workingCPUThreshold) {
                    Text("2 % CPU").tag(2.0)
                    Text("5 % CPU").tag(5.0)
                    Text("15 % CPU").tag(15.0)
                    Text("40 % CPU").tag(40.0)
                }
                Picker("Back to quiet after no output for", selection: $store.settings.workingQuietDelay) {
                    Text("2 s").tag(2.0)
                    Text("3 s").tag(3.0)
                    Text("5 s").tag(5.0)
                    Text("10 s").tag(10.0)
                }
                Text("A tab's mark moves while its command works: printing output, using CPU, or moving data over the network or disk. A program that is only open — an editor, a pager, a quiet `tail -f` — gets no mark (or a faint dot), and a shell at its prompt shows the connection's state. Coding agents get their own symbol, which moves while they work and turns into a raised hand when they wait for you. Switch the mark off for every host in Settings ▸ Monitoring, or per host.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Find in Terminal") {
                Toggle("Highlight the line of the current match", isOn: $store.settings.findHighlight.highlightLine)
                if store.settings.findHighlight.highlightLine {
                    Picker("Line color", selection: $store.settings.findHighlight.lineColor) {
                        ForEach(FindHighlightColor.allCases) { Text($0.title).tag($0) }
                    }
                }
                Picker("Match color", selection: $store.settings.findHighlight.matchColor) {
                    ForEach(FindHighlightColor.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Tint the other matches", isOn: $store.settings.findHighlight.showOtherMatches)
                Toggle("Mark matches beside the scroller", isOn: $store.settings.findHighlight.showScrollerMarks)
                Picker("Search after typing pauses for", selection: $store.settings.findHighlight.searchDelay) {
                    ForEach([0, 150, 300, 500, 800, 1200], id: \.self) { Text($0 == 0 ? "No delay" : "\($0) ms").tag($0) }
                }
                Picker("When a match is reached", selection: $store.settings.findHighlight.jumpEffect) {
                    ForEach(FindJumpEffect.allCases) { Text($0.title).tag($0) }
                }
                Text("⌘F finds in the terminal, ↩ / ⌘G goes to the next match, ⇧↩ / ⇧⌘G to the previous one. The bar shows which match you are on and how many there are; the marks beside the scroller show where they are in the whole history. With Reduce Motion on, matches do not bounce or blink.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Saving a Session") {
                Picker("⌘S saves first", selection: $store.settings.saveSessionContents) {
                    ForEach(SaveSessionContents.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                LabeledContent("Save into") {
                    HStack {
                        Text(store.settings.saveSessionFolder.isEmpty ? "Downloads"
                             : (store.settings.saveSessionFolder as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button("Choose…") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            panel.canCreateDirectories = true
                            panel.directoryURL = SessionSave.folder
                            if panel.runModal() == .OK, let url = panel.url { store.settings.saveSessionFolder = url.path }
                        }
                        if !store.settings.saveSessionFolder.isEmpty {
                            Button("Use Downloads") { store.settings.saveSessionFolder = "" }
                        }
                    }
                }
                Text("File ▸ Save Session… (⌘S) asks what to save — the whole session, what the terminal holds now, or the last command and its output — and where; this is what it starts with.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Floating Bars") {
                Picker("Close the find bar when unused for", selection: $store.settings.floatingBars.findBarHideAfter) {
                    ForEach([0, 5, 10, 20, 30, 60, 120], id: \.self) { Text($0 == 0 ? "Never" : "\($0) seconds").tag($0) }
                }
                Stepper("Show a finished upload for \(store.settings.floatingBars.uploadDoneHideAfter) s",
                        value: $store.settings.floatingBars.uploadDoneHideAfter, in: 1...30)
                Stepper("Show a failed upload for \(store.settings.floatingBars.uploadFailedHideAfter) s",
                        value: $store.settings.floatingBars.uploadFailedHideAfter, in: 2...60)
                Text("The find bar stays while you type, step through matches or keep the pointer over it; when it closes, the highlights go too.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

}

private extension AppSettings {
    var terminalFontName: String { fontName }
}

/// Opens the system font panel restricted to fixed-pitch fonts.
@MainActor
enum FontPicker {
    private final class Receiver: NSObject {
        var onChange: ((String) -> Void)?
        @objc func changeFont(_ sender: NSFontManager?) {
            guard let sender else { return }
            let f = sender.convert(NSFont.monospacedSystemFont(ofSize: 12, weight: .regular))
            onChange?(f.fontName)
        }
    }
    private static let receiver = Receiver()

    static func show(current: String, onChange: @escaping (String) -> Void) {
        receiver.onChange = onChange
        let manager = NSFontManager.shared
        manager.target = receiver
        manager.action = #selector(Receiver.changeFont(_:))
        if let f = NSFont(name: current, size: 12) { manager.setSelectedFont(f, isMultiple: false) }
        manager.orderFrontFontPanel(nil)
    }
}

private struct KeyboardSettings: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var store = model.settingsStore
        Form {
            Section {
                Toggle("Use Option as Meta key", isOn: $store.settings.optionAsMeta)
                Text("Off: ⌥ types the characters of your keyboard layout (⌥Q → @ on Turkish keyboards, [ ] { } | \\ ~ on many others), like Terminal.app. On: ⌥ sends Meta for Alt shortcuts in emacs, readline (⌥B / ⌥F) and many TUI apps — those characters can then not be typed with ⌥.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                ForEach($store.settings.keyMappings) { $m in
                    HStack {
                        Toggle("", isOn: $m.enabled).labelsHidden()
                        Text(m.shortcutDescription).font(.body.monospaced()).frame(width: 70, alignment: .leading)
                        if let clash = Shortcut.all.first(where: { $0.key != nil && $0.display == m.shortcutDescription }) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .help("In terminals this replaces \u{201C}\(clash.title)\u{201D}")
                        }
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        TextField("Sends", text: $m.send).font(.body.monospaced())
                        Button {
                            store.settings.keyMappings.removeAll { $0.id == m.id }
                        } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                    }
                }
                HStack {
                    Button("Add Mapping…") { addMapping() }
                    Spacer()
                    Button("Restore macOS Defaults") { store.settings.keyMappings = KeyMapping.macDefaults }
                }
            } header: {
                Text("Key Mappings")
            } footer: {
                Text("Escapes: \\e (Esc), \\x01 (Ctrl-A), \\r, \\n, \\t, \\u2603. Unmapped keys — including all Ctrl keys — go straight to the remote program.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                ShortcutsView(compact: true)
                    .frame(height: 320)
                HStack {
                    Text("Menu shortcuts can be changed in System Settings.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Open Keyboard Settings…") { ShortcutsView.openSystemShortcuts() }
                }
            } header: {
                Text("App Shortcuts")
            }
        }
        .formStyle(.grouped)
    }

    private func addMapping() {
        KeyCaptureWindow.capture { mapping in
            model.settingsStore.settings.keyMappings.append(mapping)
        }
    }
}

/// Small panel that records the next key combination.
@MainActor
enum KeyCaptureWindow {
    private static var monitor: Any?

    static func capture(_ done: @escaping (KeyMapping) -> Void) {
        let alert = NSAlert()
        alert.messageText = "Press a key combination"
        alert.informativeText = "The next key you press will be mapped. Edit what it sends in the list afterwards."
        alert.addButton(withTitle: "Cancel")
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let names: [UInt16: String] = [123: "left", 124: "right", 125: "down", 126: "up", 51: "delete",
                                           117: "forwarddelete", 115: "home", 119: "end", 116: "pageup",
                                           121: "pagedown", 36: "return", 48: "tab", 53: "escape", 49: "space"]
            let key = names[event.keyCode] ?? (event.charactersIgnoringModifiers ?? "").lowercased()
            let f = event.modifierFlags
            done(KeyMapping(key: key, command: f.contains(.command), option: f.contains(.option),
                            control: f.contains(.control), shift: f.contains(.shift), send: ""))
            NSApp.stopModal()
            alert.window.orderOut(nil)
            return nil
        }
        alert.runModal()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

private struct TransferSettings: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var store = model.settingsStore
        Form {
            Section {
                Picker("Files pasted or dropped into a terminal go to", selection: $store.settings.uploadDestination) {
                    ForEach(UploadDestination.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Type the uploaded paths into the terminal", isOn: $store.settings.uploadTypesPaths)
            } header: {
                Text("Uploading from a Terminal")
            } footer: {
                Text("Paste (⌘V) or drop files or folders on a terminal of a server to upload them. The current folder is asked from tmux or the shell at that moment; when it cannot be told (screen, Windows, a shell that does not report it), or a program in front connects elsewhere (ssh, docker exec), Tether asks. To choose the folder anyway, use Edit ▸ Paste Files To… (⌥⌘V) or hold ⌥ while dropping. If the folder cannot take the files, Tether asks before sending anything. A full-screen program gets the paths too when it takes pastes as pastes (vim, an agent's prompt); otherwise they are copied, and the terminal says so. Nothing is overwritten: clashing names get a number (name-1.ext). Terminals of this Mac get the files' paths, without copying; a server's files pasted there are saved in the terminal's folder (or Downloads, or the folder chosen), as name 2.ext when the name is taken.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("Download to") {
                    HStack {
                        Text(store.settings.downloadFolder.isEmpty ? "Downloads"
                             : store.settings.downloadFolder.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button("Choose…") {
                            let panel = NSOpenPanel()
                            panel.canChooseFiles = false
                            panel.canChooseDirectories = true
                            panel.canCreateDirectories = true
                            panel.directoryURL = model.defaultDownloadFolder
                            if panel.runModal() == .OK, let url = panel.url { store.settings.downloadFolder = url.path }
                        }
                        if !store.settings.downloadFolder.isEmpty {
                            Button("Use Downloads") { store.settings.downloadFolder = "" }
                        }
                    }
                }
                Toggle("Ask where to download every time", isOn: $store.settings.askWhereToDownload)
            } header: {
                Text("Downloading")
            } footer: {
                Text("For Download in the file manager. Dragging files to Finder puts them where you drop them; Copy, then ⌘V in Finder, pastes them there. “Download To…” in the file list's menu picks a folder once. Nothing is overwritten: clashing names get a number (name 2).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Picker("Pack many files into one stream", selection: $store.settings.transferArchiveMode) {
                    ForEach(TransferArchiveMode.allCases) { Text($0.title).tag($0) }
                }
                if store.settings.transferArchiveMode == .auto {
                    Stepper("Pack when a transfer has \(store.settings.transferArchiveThreshold) or more files",
                            value: $store.settings.transferArchiveThreshold, in: 2...10_000, step: 5)
                }
                Picker("Compress packed transfers", selection: $store.settings.transferCompression) {
                    ForEach(TransferCompression.allCases) { Text($0.title).tag($0) }
                }
            } header: {
                Text("Many Files")
            } footer: {
                Text("Packed transfers are made with tar on one side and unpacked on the other in a single stream — no temporary archive is written, and nothing at the destination is overwritten. This is much faster than copying many small files one by one; Always packs single files too. The stream is compressed as it flows with a program both ends have: automatically the fastest (zstd, then lz4, then gzip); xz and bzip2 are smaller but slow. zip and 7z cannot work this way (they need a whole archive file to be written first). Compression helps on slow connections; turn it off on fast local networks. The server needs tar (it almost always has it). You can also choose per upload.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Stepper("Transfer \(store.settings.transferParallel) item\(store.settings.transferParallel == 1 ? "" : "s") at the same time",
                        value: $store.settings.transferParallel, in: 1...8)
            } header: {
                Text("Parallel Transfers")
            } footer: {
                Text("Items that are not packed are copied with scp, several at once, in the order they were added. All of them share one authenticated connection to the host.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct EditorSettings: View {
    @Environment(AppModel.self) private var model
    @State private var detectedEditors: [URL] = []

    var body: some View {
        @Bindable var store = model.settingsStore
        let path = store.settings.editorAppPath
        let editorURL = path.isEmpty ? nil : URL(fileURLWithPath: path, isDirectory: true)
        let editorIsValid = editorURL.map { RemoteEdits.isValidEditorApp($0) } ?? false
        Form {
            Section {
                LabeledContent("Editor") {
                    HStack(spacing: 8) {
                        if let editorURL, editorIsValid {
                            Image(nsImage: RemoteEdits.menuIcon(for: editorURL))
                                .frame(width: 18, height: 18)
                            Text(RemoteEdits.appName(editorURL)).lineLimit(1)
                        } else if editorURL != nil {
                            Label("Application not found", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        } else {
                            Text("Not set").foregroundStyle(.secondary)
                        }
                        Menu {
                            if !detectedEditors.isEmpty {
                                ForEach(detectedEditors, id: \.self) { app in
                                    Button {
                                        store.settings.editorAppPath = app.path
                                    } label: {
                                        AppMenuLabel(title: RemoteEdits.appName(app), app: app)
                                    }
                                }
                                Divider()
                            }
                            Button {
                                if let app = chooseEditorApplication() {
                                    store.settings.editorAppPath = app.path
                                }
                            } label: {
                                AppMenuLabel(title: "Other Application…", app: nil)
                            }
                        } label: {
                            Text("Choose Editor…")
                        }
                        if editorURL != nil {
                            Button("Clear") {
                                store.settings.editorAppPath = ""
                                store.settings.alwaysUseEditor = false
                            }
                        }
                    }
                }
                if let editorURL, editorIsValid {
                    Text((editorURL.path as NSString).abbreviatingWithTildeInPath)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Toggle("Always use this application", isOn: $store.settings.alwaysUseEditor)
                    .disabled(!editorIsValid)
                Picker("Edit with menu", selection: $store.settings.editWithMenuMode) {
                    ForEach(EditWithMenuMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                if let editorURL, !editorIsValid {
                    Text("“\(editorURL.lastPathComponent)” is no longer available. Choose another application, or clear the selection. If it is on an external disk, mount the disk again.")
                        .font(.caption).foregroundStyle(.orange)
                }
            } header: {
                Text("Edit with")
            } footer: {
                Text("Edit with opens a local copy of a remote file in the chosen application and updates the server when you save. Editors Only lists applications that support the file's type as editors, leaving out viewers and browsers. System Default lists every application macOS offers for the file's type and the default handler, as before. Always use this application leaves only the selected editor and Other Application… in the menu and takes precedence over this choice, without changing Quick Look or double-click.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { detectedEditors = RemoteEdits.detectedEditors() }
    }

    private func chooseEditorApplication() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.prompt = "Choose Editor"
        panel.message = "Choose the application to use with Edit with. Saves in that application update the file on the server."
        guard panel.runModal() == .OK, let url = panel.url,
              RemoteEdits.isValidEditorApp(url) else { return nil }
        return url
    }
}

private struct SessionSettings: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var store = model.settingsStore
        Form {
            Section {
                Picker("Default persistence", selection: $store.settings.defaultPersistence) {
                    ForEach(PersistenceMode.allCases) { Text($0.title).tag($0) }
                }
                Text("Automatic uses tmux (control mode) if the server has it, then GNU screen, then a plain shell. Nothing is installed on the server.")
                    .font(.caption).foregroundStyle(.secondary)
                Stepper("History restored on re-attach: \(store.settings.historyLinesOnReattach.formatted()) lines",
                        value: $store.settings.historyLinesOnReattach, in: 0...50_000, step: 1_000)
                Stepper("History kept on the server: \(store.settings.serverHistoryLines.formatted()) lines",
                        value: $store.settings.serverHistoryLines, in: 10_000...1_000_000, step: 10_000)
                Text("For new tmux and screen sessions Tether starts (only those). Output printed while you are not connected stays on the server up to this limit, and Tether adds what you missed to the terminal and its recording when it reconnects.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("Persistence") }

            Section {
                Toggle("Reconnect automatically", isOn: $store.settings.autoReconnect)
                Stepper(store.settings.maxReconnectAttempts == 0 ? "Attempts: unlimited"
                        : "Attempts: \(store.settings.maxReconnectAttempts)",
                        value: $store.settings.maxReconnectAttempts, in: 0...100)
                Stepper("Wait \(store.settings.connectTimeout) s for a server to answer",
                        value: $store.settings.connectTimeout, in: 5...120, step: 5)
                Stepper("First retry after \(Int(store.settings.reconnectBaseDelay)) s",
                        value: $store.settings.reconnectBaseDelay, in: 1...30)
                Stepper("Longest wait between retries: \(Int(store.settings.reconnectMaxDelay)) s",
                        value: $store.settings.reconnectMaxDelay, in: 5...600, step: 5)
            } header: {
                Text("Reconnecting")
            } footer: {
                Text("A server that does not answer is tried once for all its tabs, however many there are: they wait together, twice as long after each failed try, up to the longest wait. Reconnect on a tab tries at once, and so does every waiting tab when the network comes back or another tab to that server connects. With connection sharing on, a ConnectTimeout set in your ssh_config is used instead of the wait set here.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Send keep-alives", isOn: Binding(
                    get: { store.settings.serverAliveInterval > 0 },
                    set: {
                        store.settings.serverAliveInterval = $0 ? 60 : 0
                        if $0 { store.settings.serverAliveCountMax = max(store.settings.serverAliveCountMax, 10) }
                    }))
                if store.settings.serverAliveInterval > 0 {
                    Stepper("Keep-alive every \(store.settings.serverAliveInterval) s",
                            value: $store.settings.serverAliveInterval, in: 5...300, step: 5)
                    Stepper("End the connection after \(store.settings.serverAliveCountMax) missed keep-alives",
                            value: $store.settings.serverAliveCountMax, in: 1...120)
                }
                Stepper("Re-attach a tmux tab after \(Int(store.settings.stallTimeout)) s without an answer",
                        value: $store.settings.stallTimeout, in: 5...120, step: 5)
                Stepper(store.settings.networkLossGraceSeconds == 0
                        ? "Detach tmux and screen tabs as soon as the network is gone"
                        : "Detach tmux and screen tabs when the network is gone for \(Int(store.settings.networkLossGraceSeconds)) s",
                        value: $store.settings.networkLossGraceSeconds, in: 0...300, step: 5)
                Stepper("Close a connection that stays silent for \(Int(store.settings.deadAfterSeconds)) s",
                        value: $store.settings.deadAfterSeconds, in: 10...600, step: 5)
            } header: {
                Text("Connection Health")
            } footer: {
                Text("A connection is not given up because the network went away for a moment or the Mac slept: it usually survives, and nobody has to sign in again. Keep-alives (on by default, every 60 s) stop firewalls and routers from forgetting an idle connection; they end one only after at least 10 minutes without any answer, whatever count is set. An interval set in your ssh_config is kept, with its count raised to last as long. Before the Mac sleeps, tmux and screen tabs detach from their server sessions (they keep running) so the server sends nothing; after waking, each connection is checked over its own link and closed only if it is dead. The silence and dead-connection times count only while the Mac is awake and online.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct RecordingSettings: View {
    @Environment(AppModel.self) private var model
    @State private var recordings: [RecordingInfo] = []

    var body: some View {
        @Bindable var store = model.settingsStore
        let total = recordings.reduce(0) { $0 + $1.size }
        let quota = Int64(store.settings.recordingQuotaMB) * 1024 * 1024
        Form {
            Section {
                Toggle("Record terminal output", isOn: $store.settings.recordingEnabled)
                Picker("Storage limit", selection: $store.settings.recordingQuotaMB) {
                    ForEach([128, 256, 512, 1024, 2048, 4096], id: \.self) { mb in
                        Text(Int64(mb * 1024 * 1024).byteString).tag(mb)
                    }
                }
                Picker("Compress recordings older than", selection: $store.settings.compressRecordingsAfterDays) {
                    Text("Never").tag(0)
                    ForEach([1, 3, 7, 14, 30], id: \.self) { Text("\($0) day\($0 == 1 ? "" : "s")").tag($0) }
                }
                Picker("Keep recordings", selection: $store.settings.recordingRetentionDays) {
                    Text("Until the limit is reached").tag(0)
                    ForEach([7, 30, 90, 365], id: \.self) { Text("\($0) days").tag($0) }
                }
                Picker("Compress long sessions while they run", selection: $store.settings.recordingPartMB) {
                    Text("Never").tag(0)
                    ForEach([8, 16, 32, 64], id: \.self) { mb in Text("Every \(Int64(mb * 1024 * 1024).byteString)").tag(mb) }
                }
                .help("A session's earlier output is moved aside in pieces of this size while it runs and compressed when the Mac is idle; the latest output stays as it is, so scrolling back stays fast")
                Toggle("When space runs out, shorten the largest session first", isOn: $store.settings.recordingShortenLargestFirst)
                    .help("A session holding more than half of the storage limit loses its oldest output before any other recording is removed (sessions compressed while they run, in pieces; not with Never above)")
                Toggle("Keep free space on the disk", isOn: $store.settings.recordingProtectFreeSpace)
                    .help("Recordings never fill the disk: when less than this is free, they are compressed and the oldest removed — also while Tether is locked with encryption on, when they cannot be compressed (then at most twice the storage limit waits for the unlock)")
                if store.settings.recordingProtectFreeSpace {
                    Picker("Free space to keep", selection: $store.settings.recordingMinFreeGB) {
                        ForEach([1, 2, 5, 10, 20, 50], id: \.self) { Text("\($0) GB").tag($0) }
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: Double(total), total: Double(max(quota, 1)))
                        .animation(.smooth, value: total)
                    Text("\(total.byteString) of \(quota.byteString) used · old recordings are compressed (about 5–10× smaller), then the oldest are removed")
                        .font(.caption).foregroundStyle(.secondary)
                }
                CompressionStatusRow()
            } header: {
                Text("Session Backups")
            } footer: {
                Text("Every session's output is saved so you can read the history even after the session is gone.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    Button("Open Folder") { NSWorkspace.shared.open(AppPaths.recordingsDirectory) }
                    Spacer()
                    Button("Delete All Inactive…", role: .destructive) {
                        Task {
                            recordings = await RecordingStore.perform {
                                RecordingStore.deleteAll()
                                return RecordingStore.all()
                            }
                        }
                    }
                }
                ForEach(recordings.prefix(50)) { r in
                    HStack {
                        Image(systemName: r.isActive ? "record.circle.fill" : r.isCompressed ? "doc.zipper" : "doc.text")
                            .foregroundStyle(r.isActive ? .red : .secondary)
                        VStack(alignment: .leading) {
                            Text(r.targetKey)
                            Text(r.modified.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(r.size.byteString).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        // On the maintenance queue, in order with "Delete All": a listing never comes back after it.
        .task { recordings = await RecordingStore.perform { RecordingStore.all() } }
    }
}

/// What compression does: it runs while the Mac is idle (`IdleMaintenance`), so it says when it
/// last ran, what waits and why it waits.
private struct CompressionStatusRow: View {
    @State private var status = IdleCompression.status

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(headline)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if status.running {
                ProgressView().controlSize(.small)
            } else {
                Button("Compress Now") { IdleMaintenance.shared.compressNow() }
                    .disabled(status.waiting == 0)
                    .help("Compress what waits now instead of when the Mac is idle")
            }
        }
        .task { await IdleCompression.countWaiting() }
        .onReceive(NotificationCenter.default.publisher(for: IdleCompression.statusChanged).receive(on: RunLoop.main)) { _ in
            status = IdleCompression.status
        }
    }

    private var headline: String {
        if status.running { return "Compressing… \(status.waiting) left" }
        if status.waiting == 0 { return "Nothing waits to be compressed" }
        return "\(status.waiting) recording file\(status.waiting == 1 ? "" : "s") wait\(status.waiting == 1 ? "s" : "") to be compressed"
    }

    private var detail: String {
        var parts = ["Done while the Mac is idle (keyboard and mouse left alone for 2 minutes), at once only when the storage limit is reached"]
        if let reason = status.waitingBecause, !status.running, status.waiting > 0 { parts.append("waiting: \(reason)") }
        if let last = status.lastRun {
            var text = "last run \(last.formatted(date: .abbreviated, time: .shortened))"
            if status.done > 0 { text += ", \(status.done) compressed, \(status.saved.byteString) saved" }
            parts.append(text)
        }
        return parts.joined(separator: " · ")
    }
}

private struct MonitoringSettings: View {
    @Environment(AppModel.self) private var model
    @State private var confirmClear = false
    @State private var showRemoteCommands = false
    var body: some View {
        @Bindable var store = model.settingsStore
        Form {
            Section {
                FeatureToggle(feature: .monitoring, settings: $store.settings)
            } header: {
                Text("Hosts")
            } footer: {
                Text("Off: Tether runs nothing on hosts to watch them — no status bar, no panels that read the system, no command tracking. Browsing files and your port forwards still work. Each host can be set on its own in its editor, from the sidebar menu or the host panel's menu; that choice comes first.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Host Panel Tabs") {
                ForEach(HostFeature.panels) { FeatureToggle(feature: $0, settings: $store.settings) }
                Toggle("Hide tabs for tools a host does not have", isOn: $store.settings.hideAbsentToolPanels)
                    .help("Containers without Docker or Podman, Kubernetes without kubectl, k3s, microk8s or oc. A host can still show them when it turns the tab on itself.")
            }
            .disabled(!store.settings.monitorAutoLoad)
            Section("In the Background") {
                ForEach([HostFeature.serverSessions, .keyLoginCheck, .processTraffic, .agentStatus, .tabActivity]) {
                    FeatureToggle(feature: $0, settings: $store.settings)
                }
            }
            .disabled(!store.settings.monitorAutoLoad)
            CodingAgentSettings()
            Section("Status Bar") {
                Toggle("Show host status above each terminal", isOn: $store.settings.showStatusStrip)
                Text("CPU, memory, disk, load, GPU and latency, streamed over the existing connection.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Running Commands") {
                Toggle("Show the running command below each terminal", isOn: $store.settings.showCommandStats)
                Text("Name, running time, PID, CPU, memory and network of what runs in the terminal (⌥⌘U for details).")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Notice commands the moment they start", isOn: $store.settings.commandWatchEnabled)
                    .help("One small watcher per host for all its terminals: it only reads the shells' state, writes nothing and ends by itself when Tether stops reading")
                Picker("Check every", selection: $store.settings.commandWatchInterval) {
                    Text("0.5 s").tag(0.5)
                    Text("1 s").tag(1.0)
                    Text("2 s").tag(2.0)
                }
                .disabled(!store.settings.commandWatchEnabled)
                .padding(.leading, 18)
                Picker("Measure running commands every", selection: $store.settings.commandLookInterval) {
                    Text("2 s").tag(2.0)
                    Text("3 s").tag(3.0)
                    Text("5 s").tag(5.0)
                    Text("10 s").tag(10.0)
                }
                Picker("Sample traffic by process every", selection: $store.settings.trafficInterval) {
                    Text("1 s").tag(1.0)
                    Text("2 s").tag(2.0)
                    Text("5 s").tag(5.0)
                }
                Text("All terminals of a host share one watcher and one measurement. Commands shorter than the check interval are not seen; commands that end before they are measured are kept with their command line and duration only.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Keep a history of commands", isOn: $store.settings.keepCommandHistory)
                Toggle("With the processes each command ran", isOn: $store.settings.keepCommandProcesses)
                    .disabled(!store.settings.keepCommandHistory)
                    .padding(.leading, 18)
                Toggle("With the connections each command had", isOn: $store.settings.keepCommandConnections)
                    .disabled(!store.settings.keepCommandHistory)
                    .padding(.leading, 18)
                    .help("Remote addresses and bytes moved, up to \(CommandRecord.maxDetails) per command")
                Picker("Keep for", selection: $store.settings.commandHistoryDays) {
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                    Text("90 days").tag(90)
                    Text("1 year").tag(365)
                    Text("Until 500 per host").tag(0)
                }
                .disabled(!store.settings.keepCommandHistory)
                Picker("Disk space", selection: $store.settings.commandHistoryMaxMB) {
                    Text("10 MB").tag(10)
                    Text("50 MB").tag(50)
                    Text("200 MB").tag(200)
                    Text("1 GB").tag(1024)
                }
                .disabled(!store.settings.keepCommandHistory)
                LabeledContent("In use") {
                    Text("\(Int64(model.commandHistory.storageBytes).byteString) · \(model.commandHistory.records.count) commands")
                }
                .help("Compressed on disk; the oldest commands go first when the limit is reached")
                HStack {
                    Text("Duration and lowest, average and peak use of each command, kept on this Mac only (encrypted when recordings are). Secrets in command lines are masked.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Export…") {
                        let all = model.commandHistory.records()
                        ExportPanel.save(title: "Export Command History", baseName: "tether-command-history",
                                         formats: MonitorExport.Format.allCases) { MonitorExport.history(all, format: $0) }
                    }
                    Button("Clear History…", role: .destructive) { confirmClear = true }
                }
            }
            Section("Host Panel") {
                Stepper("Refresh every \(Int(store.settings.monitorRefreshInterval)) s",
                        value: $store.settings.monitorRefreshInterval, in: 1...60)
                Toggle("Confirm before sending signals to processes", isOn: $store.settings.confirmKill)
                Stepper("Log lines: \(store.settings.logLines)", value: $store.settings.logLines, in: 50...5_000, step: 50)
            }
            Section {
                Text("Monitoring runs small read-only shell commands over the existing SSH connection (/proc, ps, df, journalctl). Nothing is installed on the server.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("What Runs on Hosts…") { showRemoteCommands = true }
                    .help("Every script the host panel and the running-command features run on a host, when, and what it reads or changes")
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showRemoteCommands) { RemoteCommandsView() }
        .confirmationDialog("Clear the whole command history?", isPresented: $confirmClear) {
            Button("Clear History", role: .destructive) { model.commandHistory.clear() }
        } message: {
            Text("Commands still running are kept. This cannot be undone.")
        }
    }
}

private struct CodingAgentSettings: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var store = model.settingsStore
        Section("Coding Agents") {
            Toggle("Notify when a coding agent waits for you", isOn: $store.settings.notifyAgentWaiting)
            Toggle("Notify when a coding agent is done", isOn: $store.settings.notifyAgentDone)
            Picker("Look at coding agents every", selection: $store.settings.agentPollInterval) {
                Text("2 s").tag(2.0); Text("4 s").tag(4.0); Text("10 s").tag(10.0)
            }
        }
    }
}

private struct SSHSettings: View {
    @Environment(AppModel.self) private var model
    @State private var showCyberduckImport = false
    @State private var sourceError: String?

    var body: some View {
        @Bindable var store = model.settingsStore
        Form {
            Section("Configuration") {
                GuardedPathRow(title: "Shared config file", keyPath: \.sshConfigPath, placeholder: "~/.ssh/config", defaultValue: "")
                GuardedPathRow(title: "ssh program", keyPath: \.sshBinary, placeholder: "/usr/bin/ssh", defaultValue: "/usr/bin/ssh")
                GuardedPathRow(title: "scp program", keyPath: \.scpBinary, placeholder: "/usr/bin/scp", defaultValue: "/usr/bin/scp")
                Picker("Unknown host keys", selection: model.guardedSetting(\.hostKeyPolicy, reason: "accept new host keys automatically") { _, new in new == .acceptNew }) {
                    ForEach(HostKeyPolicy.allCases) { Text($0.title).tag($0) }
                }
            }
            Section {
                ForEach(model.settings.sshConfigSources()) { source in
                    sourceRow(source)
                }
                HStack {
                    Button("Add Config File…") { addExternalConfig() }
                    Spacer()
                    Picker("New hosts go to", selection: defaultSourceBinding) {
                        ForEach(model.settings.activeSSHConfigSources) { source in
                            Text(source.name).tag(source.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 190)
                }
                if let sourceError {
                    Label(sourceError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.red)
                }
                if let configError = model.configError {
                    Label(configError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.red)
                }
            } header: {
                Text("Config Sources")
            } footer: {
                Text("ssh reads these files in order: Tether Private, enabled external files, then the shared config. Relative Include paths resolve from ~/.ssh; when the shared config is the default, the system /etc/ssh/ssh_config is read last. Tether passes the combined file to its own ssh and scp commands only.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Share one connection per host (ControlMaster)", isOn: $store.settings.useControlMaster)
                Toggle("Keep connections open after quitting",
                       isOn: model.guardedSetting(\.keepConnectionsAfterQuit, reason: "keep signed-in connections open after Tether quits") { _, new in new })
                    .disabled(!store.settings.useControlMaster)
                Stepper(store.settings.keepConnectionsAfterQuit
                        ? "Close them \(store.settings.controlPersistSeconds / 60) min after quitting"
                        : "If Tether ends unexpectedly, close them after \(store.settings.controlPersistSeconds / 60) min",
                        value: $store.settings.controlPersistSeconds, in: 60...3600, step: 60)
                    .disabled(!store.settings.useControlMaster)
            } header: {
                Text("Multiplexing")
            } footer: {
                Text("Terminals, file transfers, port forwards and monitoring reuse one signed-in connection per server, so you sign in (and pass jump hosts) only once, however many tabs are open. It stays open while Tether runs. Quitting closes it (the sessions on the server keep running), unless you keep it open: then relaunching within that time signs in nobody.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Import SFTP hosts from Cyberduck")
                        Text("Reads Cyberduck .duck files or its Bookmarks folder. Passwords, passphrases and key files are not imported.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Import from Cyberduck…") { showCyberduckImport = true }
                }
            } header: {
                Text("Import")
            }
            SSHKeysSection()
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showCyberduckImport) {
            CyberduckImportView().appLockCover()
        }
    }

    @ViewBuilder
    private func sourceRow(_ source: SSHConfigSourceDescriptor) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: source.enabled ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(source.enabled ? .green : .secondary)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(source.name)
                Text(displayPath(source.path))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .help(source.path)
                if source.kind == .tetherPrivate {
                    Text("Private to Tether; other apps do not read this file.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if source.kind == .external, let index = externalIndex(source.id) {
                Toggle("Enabled", isOn: Binding(
                    get: { model.settings.externalSSHConfigs.indices.contains(index) ? model.settings.externalSSHConfigs[index].enabled : false },
                    set: { value in updateExternals { list in
                        guard list.indices.contains(index) else { return }
                        list[index].enabled = value
                    } }))
                    .labelsHidden()
                    .help("Read this file in the combined SSH config")
                Button { moveExternal(index, by: -1) } label: {
                    Image(systemName: "arrow.up")
                }
                .buttonStyle(.borderless)
                .disabled(index == 0)
                .help("Read earlier")
                Button { moveExternal(index, by: 1) } label: {
                    Image(systemName: "arrow.down")
                }
                .buttonStyle(.borderless)
                .disabled(index >= model.settings.externalSSHConfigs.count - 1)
                .help("Read later")
                Button(role: .destructive) { removeExternal(at: index) } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .help("Remove this source from Tether (the file itself is not deleted)")
            }
        }
    }

    private func externalIndex(_ id: String) -> Int? {
        model.settings.externalSSHConfigs.firstIndex { $0.sourceID == id }
    }

    private var defaultSourceBinding: Binding<String> {
        Binding(
            get: { model.settings.resolvedDefaultNewHostSourceID },
            set: { newValue in
                model.guardedSetting(\.defaultNewHostSourceID,
                                     reason: "change where new hosts are saved") { _, _ in true }.wrappedValue = newValue
            })
    }

    private func updateExternals(_ change: (inout [ExternalSSHConfig]) -> Void) {
        let binding = model.guardedSetting(\.externalSSHConfigs,
                                           reason: "change the SSH config files Tether reads") { _, _ in true }
        var list = binding.wrappedValue
        change(&list)
        sourceError = nil
        binding.wrappedValue = list
    }

    private func addExternalConfig() {
        let panel = NSOpenPanel()
        panel.title = "Add SSH Config File"
        panel.prompt = "Add"
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        guard panel.runModal() == .OK else { return }
        let existing = Set(model.settings.externalSSHConfigs.map { $0.resolvedURL.standardizedFileURL.path })
        var additions: [ExternalSSHConfig] = []
        var seen = existing
        for url in panel.urls {
            let path = url.standardizedFileURL.path
            guard !seen.contains(path) else { continue }
            seen.insert(path)
            additions.append(ExternalSSHConfig(name: url.lastPathComponent, path: path))
        }
        guard !additions.isEmpty else {
            sourceError = "That config file is already in the list."
            return
        }
        updateExternals { $0.append(contentsOf: additions) }
    }

    private func moveExternal(_ index: Int, by delta: Int) {
        let destination = index + delta
        guard model.settings.externalSSHConfigs.indices.contains(destination) else { return }
        updateExternals { list in
            guard list.indices.contains(index), list.indices.contains(destination) else { return }
            list.swapAt(index, destination)
        }
    }

    private func removeExternal(at index: Int) {
        let removed = model.settings.externalSSHConfigs.indices.contains(index)
            ? model.settings.externalSSHConfigs[index] : nil
        updateExternals { list in
            guard list.indices.contains(index) else { return }
            list.remove(at: index)
        }
        if let removed, model.settings.defaultNewHostSourceID == removed.sourceID {
            model.guardedSetting(\.defaultNewHostSourceID,
                                 reason: "change where new hosts are saved") { _, _ in true }
                .wrappedValue = SSHConfigSourceDescriptor.privateID
        }
    }

    private func displayPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let prefix = home.hasSuffix("/") ? home : home + "/"
        return path.hasPrefix(prefix) ? "~" + path.dropFirst(home.count) : path
    }
}

private struct PasswordSettings: View {
    @Environment(AppModel.self) private var model
    @State private var accounts: [String] = []
    @State private var replacing: String?
    @State private var locked = false

    var body: some View {
        @Bindable var store = model.settingsStore
        Form {
            Section {
                Toggle("Ask for \(SecretGate.shared.methodName) before using a saved password",
                       isOn: model.guardedSetting(\.requireAuthForSavedPasswords, reason: "stop asking before saved passwords are used") { _, new in !new })
                if store.settings.requireAuthForSavedPasswords {
                    Picker("Ask again after", selection: model.guardedSetting(\.authGraceSeconds, reason: "ask less often before saved passwords are used") { old, new in new > old }) {
                        Text("Every time").tag(0)
                        Text("1 minute").tag(60)
                        Text("5 minutes").tag(300)
                        Text("15 minutes").tag(900)
                        Text("1 hour").tag(3600)
                    }
                    HStack {
                        Text("Locking the screen or sleeping always asks again before the keychain is read. A password already remembered under Signing In Again is not asked for again.").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button(locked ? "Locked" : "Lock Now") { SecretGate.shared.lock(); locked = true }
                            .disabled(locked)
                    }
                }
            } header: {
                Text("Touch ID")
            } footer: {
                Text("Saving is always optional: tick “Remember in Keychain” when signing in, or save a password from the bar that appears when a terminal asks for one. Passwords stay in your login keychain, encrypted by macOS, and are sent only to the host they belong to.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            SignInMemorySection()
            Section {
                Toggle("Offer to fill passwords in terminals", isOn: $store.settings.detectPasswordPrompts)
                Toggle("Fill saved passwords automatically",
                       isOn: model.guardedSetting(\.autoFillPasswordPrompts, reason: "fill saved passwords automatically") { _, new in new })
                    .disabled(!store.settings.detectPasswordPrompts)
            } header: {
                Text("sudo, su and other prompts")
            } footer: {
                Text("When a terminal asks for a password (“[sudo] password for alice:”, “Password:” for su, “alice@host's password:”), a bar offers the saved one (⌥⌘P), or a secure field to type one and save it. Only sudo is filled automatically, and only when sudo itself is waiting; a password is never typed into a shell. A saved password that is not accepted is not sent again: you are asked for the current one, which replaces it. Saved passwords can also be replaced or removed below.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Saved in Keychain") {
                if accounts.isEmpty {
                    Text("No passwords saved").foregroundStyle(.secondary)
                }
                ForEach(accounts, id: \.self) { a in
                    let d = CredentialKey.describe(a)
                    HStack {
                        Image(systemName: d.symbol).foregroundStyle(.secondary).frame(width: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(d.title)
                            Text(d.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        // A wrong or outdated password is corrected here (or when it is next rejected).
                        Button("Replace…") { replacing = a }
                        Button("Remove", role: .destructive) {
                            Credentials.remove(a)
                            accounts = PasswordVault.allAccounts()
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { accounts = PasswordVault.allAccounts(); locked = false }
        .sheet(item: Binding(get: { replacing.map(ReplaceTarget.init) }, set: { replacing = $0?.account })) { target in
            ReplacePasswordSheet(account: target.account).appLockCover()
        }
    }
}

private struct ReplaceTarget: Identifiable {
    let account: String
    var id: String { account }
}

/// Replaces a saved password (typed twice). The old one is never shown.
private struct ReplacePasswordSheet: View {
    @Environment(\.dismiss) private var dismiss
    let account: String
    @State private var password = ""
    @State private var repeated = ""
    @State private var failed = false

    var body: some View {
        let d = CredentialKey.describe(account)
        VStack(alignment: .leading, spacing: 12) {
            Text("Replace Saved Password").font(.headline)
            Text("\(d.title) — \(d.detail)").font(.callout).foregroundStyle(.secondary).lineLimit(2)
            SecureField("New password", text: $password).textFieldStyle(.roundedBorder)
            SecureField("Repeat it", text: $repeated).textFieldStyle(.roundedBorder)
            if !repeated.isEmpty && password != repeated {
                Text("The passwords do not match.").font(.caption).foregroundStyle(.red)
            }
            if failed { Text("It could not be saved in the keychain.").font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Replace") {
                    if Credentials.save(password, for: account) {
                        dismiss()
                    } else { failed = true }
                }
                .keyboardShortcut(.defaultAction)
                .prominentGlassButtonStyle()
                .disabled(password.isEmpty || password != repeated)
            }
        }
        .padding(22)
        .frame(width: 420)
    }
}

/// A host feature's system-wide switch, with what it runs on hosts.
private struct FeatureToggle: View {
    let feature: HostFeature
    @Binding var settings: AppSettings
    var body: some View {
        Toggle(isOn: Binding(get: { settings.isEnabled(feature) }, set: { settings.setEnabled(feature, $0) })) {
            VStack(alignment: .leading, spacing: 1) {
                Text(feature.title)
                Text(feature.detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// Settings ▸ Passwords: sign-in passwords remembered while Tether runs (see `SealedPasswordCache`).
private struct SignInMemorySection: View {
    @Environment(AppModel.self) private var model
    @State private var items: [SealedPasswordCache.Item] = []

    var body: some View {
        @Bindable var store = model.settingsStore
        let cache = model.passwordCache
        Section {
            Toggle("Remember sign-in passwords while Tether runs",
                   isOn: model.guardedSetting(\.rememberSignInPasswords, reason: "remember sign-in passwords while Tether runs") { _, new in new })
                .disabled(!cache.isAvailable)
            if store.settings.rememberSignInPasswords && cache.isAvailable {
                Picker("Forget them", selection: model.guardedSetting(\.forgetSignInPasswordsAfterHours, reason: "keep remembered sign-in passwords longer") { old, new in
                    (old != 0 && new == 0) || (new > old && old != 0)
                }) {
                    Text("After 1 hour").tag(1)
                    Text("After 8 hours").tag(8)
                    Text("After 1 day").tag(24)
                    Text("Only when Tether quits").tag(0)
                }
                Toggle("Also forget them when the screen locks or the Mac sleeps", isOn: model.guardedSetting(\.forgetSignInPasswordsOnLock, reason: "keep remembered sign-in passwords when the screen locks") { _, new in !new })
            }
            if !cache.isAvailable {
                Text("This Mac has no Secure Enclave, so nothing is remembered.").font(.caption).foregroundStyle(.secondary)
            } else if !cache.sshChecked {
                Text("Checking the ssh program…").font(.caption).foregroundStyle(.secondary)
            } else if !cache.sshNamesItsQuestions {
                Text("The ssh program is older than OpenSSH 8.4, so nothing is remembered.").font(.caption).foregroundStyle(.secondary)
            } else if items.isEmpty {
                Text("None remembered now.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(items) { item in
                HStack {
                    Image(systemName: "lock.fill").foregroundStyle(.secondary).frame(width: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.login)
                        Text((item.fromKeychain ? "Saved password, " : "Typed, ") + "since " + item.since.formatted(date: .omitted, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Forget") { cache.forget(item.id); items = cache.items() }
                }
            }
            if items.count > 1 {
                HStack {
                    Spacer()
                    Button("Forget All") { cache.removeAll(reason: "Forget All in Settings ▸ Passwords"); items = cache.items() }
                }
            }
        } header: {
            Text("Signing In Again")
        } footer: {
            Text("A password the server accepted signs that connection in again while Tether runs — another connection for many tabs, a reconnect after the connection really ended — without asking. It is sealed by a Secure Enclave key that exists only while Tether runs, never written anywhere, and never used for sudo or one-time codes. It stays through sleep and a locked screen (a saved one too, once read with Touch ID), is not used while Tether is locked, and is forgotten when the server refuses it and as set above. Even with this off, a password you type answers the same server's other sign-ins for a minute, so many tabs ask once. Details in docs/connections-and-passwords.md.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { items = cache.items() }
    }
}
