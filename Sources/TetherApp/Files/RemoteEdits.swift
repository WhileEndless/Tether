import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers
import TetherCore
import SSHTransport
import FileTransferKit

/// "Edit with", as other file transfer clients do it: a remote file is downloaded, opened in an
/// editor on this Mac, and every time it is saved there the server's copy is updated in place.
///
/// The save is careful with the server's file: the edited copy is uploaded under a hidden temporary
/// name beside it and swapped in with one rename only once it has fully arrived (see
/// `RemoteFileSystem.installReplacement`), so a failed or interrupted save never leaves the file
/// half written. Saves are noticed by watching the folder the editor writes in (editors that write
/// a new file and rename it over the old one are seen too) and confirmed by a light poll, so a
/// burst of writes becomes one upload once the file has settled.
@MainActor
@Observable
final class RemoteEdits {
    /// Files at or above this size ask for confirmation before starting "Edit with", since every
    /// save uploads the entire file back to the server.
    static let largeFileThreshold: Int64 = 50 * 1024 * 1024

    /// One file being edited: where it is on the server, where its copy is on this Mac.
    struct Session: Identifiable {
        enum State: Equatable {
            case downloading
            case editing
            case saving
            case failed(String)

            var isSaving: Bool { self == .saving }
        }

        let id: UUID
        let target: ConnectionTarget
        let remotePath: String
        /// The private `<UUID>` folder created specifically for this session (never derived back from `localURL`).
        let folder: URL
        let localURL: URL
        let fileName: String
        /// Whether the remote item was a symbolic link when editing began (an unexpected swap from
        /// regular file to symlink on the server is refused on save).
        let wasSymlink: Bool
        /// The application the user picked (nil: the default one for the file).
        var appURL: URL?
        var state: State = .downloading
        var lastSavedAt: Date?
    }

    /// What happened, for the file manager to show (and the notification, when it went wrong).
    struct Notice: Identifiable, Equatable {
        let id = UUID()
        var text: String
        var isError: Bool
    }

    private(set) var sessions: [Session] = []
    private(set) var notice: Notice?

    private let transfers: TransferManager
    private let fs: (ConnectionTarget) -> RemoteFileSystem

    /// Where a copy was last seen and what was last uploaded, to tell a real save from a stray
    /// event, and to know a save is still needed after one finished.
    private struct Fingerprint: Equatable {
        var size: Int64
        var modified: TimeInterval
        var inode: UInt64
    }
    @ObservationIgnored private var seen: [UUID: Fingerprint] = [:]
    @ObservationIgnored private var uploaded: [UUID: Fingerprint] = [:]
    @ObservationIgnored private var saving: Set<UUID> = []
    @ObservationIgnored private var repeatSave: Set<UUID> = []
    @ObservationIgnored private var watchers: [UUID: FolderWatch] = [:]
    @ObservationIgnored private var saveTasks: [UUID: Task<Void, Never>] = [:]
    /// Pre-download check for symbolic links so a link to a folder is rejected before `scp -r`.
    @ObservationIgnored private var verifyTasks: [UUID: Task<Void, Never>] = [:]
    /// The download of a copy, or the upload of a save, so stopping the edit can stop it.
    @ObservationIgnored private var transferItems: [UUID: TransferItem] = [:]
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private static var iconCache: [String: NSImage] = [:]

    init(transfers: TransferManager, fs: @escaping (ConnectionTarget) -> RemoteFileSystem) {
        self.transfers = transfers
        self.fs = fs
    }

    /// Folder names currently owned by live editing sessions (excluded from leftover cleanup).
    var activeFolderNames: Set<String> {
        Set(sessions.map { $0.folder.lastPathComponent })
    }

    /// Active sessions whose latest local changes have not finished syncing to the server.
    var unsyncedCount: Int {
        sessions.filter { !isSynced($0) }.count
    }

    private func isSynced(_ session: Session) -> Bool {
        switch session.state {
        case .saving, .failed:
            return false
        case .downloading:
            return true
        case .editing:
            guard let current = Self.fingerprint(session.localURL) else { return true }
            return current == uploaded[session.id]
        }
    }

    // MARK: Editors

    /// The applications the "Edit with" menu offers for `fileName`: the default handler, the editor
    /// chosen in Settings, recent choices, and applications that support this file type. With
    /// `alwaysUseEditor` on and a valid preferred app, only that app is left (the view always adds
    /// "Other Application…"). `menuMode` chooses between editors only (the default) and the system
    /// list of every compatible application, as before.
    func editorMenu(for fileName: String, preferredEditorPath: String,
                    alwaysUseEditor: Bool, menuMode: EditWithMenuMode) -> EditorMenuPlan {
        let type = EditorSelection.contentType(forFileName: fileName)
        let defaultApp = defaultEditor(for: fileName)
        let defaultIsEditor = defaultApp.map { Self.isEditorApp($0, forFileName: fileName) } ?? false
        var defaultOption: EditorAppOption?
        if let defaultApp, !isUnsafeDefaultOpen(fileName: fileName, defaultApp: defaultApp) {
            defaultOption = Self.option(for: defaultApp)
        }
        var preferred: EditorAppOption?
        if !preferredEditorPath.isEmpty {
            let app = URL(fileURLWithPath: preferredEditorPath, isDirectory: true)
            if Self.isValidEditorApp(app) { preferred = Self.option(for: app) }
        }
        let recents = recentEditors().compactMap { path -> EditorAppOption? in
            let app = URL(fileURLWithPath: path, isDirectory: true)
            guard Self.isValidEditorApp(app) else { return nil }
            return Self.option(for: app)
        }
        let apps = NSWorkspace.shared.urlsForApplications(toOpen: type)
            .filter { Self.isValidEditorApp($0) }
        let compatible = apps.map { Self.option(for: $0) }
        let editors = apps.filter { Self.isEditorApp($0, forFileName: fileName) }
            .map { Self.option(for: $0) }
        return EditorSelection.menuPlan(mode: menuMode, alwaysUse: alwaysUseEditor, preferred: preferred,
                                        defaultApplication: defaultOption, defaultIsEditor: defaultIsEditor,
                                        recent: recents, compatible: compatible, editors: editors)
    }

    /// Text and source-code editors installed on this Mac, for Settings ▸ Editor. The list is only
    /// a shortcut: the app picker still accepts any `.app` bundle.
    static func detectedEditors() -> [URL] {
        let sampleFiles = ["Untitled.txt", "Untitled.swift", "Untitled.json"]
        var candidates = Set<URL>()
        for name in sampleFiles {
            let type = EditorSelection.contentType(forFileName: name)
            for app in NSWorkspace.shared.urlsForApplications(toOpen: type) {
                candidates.insert(app.standardizedFileURL)
            }
        }
        for identifier in EditorSelection.knownEditorBundleIDs {
            if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) {
                candidates.insert(app.standardizedFileURL)
            }
        }
        return candidates.filter { app in
            guard isValidEditorApp(app) else { return false }
            let metadata = editorMetadata(of: app)
            if EditorSelection.isKnownEditor(bundleIdentifier: metadata.bundleIdentifier) { return true }
            return sampleFiles.contains { name in
                EditorSelection.isEditor(bundleIdentifier: metadata.bundleIdentifier,
                                         documentTypes: metadata.documentTypes, forFileName: name)
            }
        }.sorted { appName($0).localizedCaseInsensitiveCompare(appName($1)) == .orderedAscending }
    }

    /// The application macOS would open this file with.
    func defaultEditor(for fileName: String) -> URL? {
        NSWorkspace.shared.urlForApplication(toOpen: Self.contentType(for: fileName))
    }

    /// True when opening `fileName` with macOS's default handler would execute or install it
    /// (e.g. `.terminal`, `.jar`, `.pkg`, `.webloc`) rather than opening an editor.
    func isUnsafeDefaultOpen(fileName: String, defaultApp: URL?) -> Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        if Self.unsafeDefaultExtensions.contains(ext) { return true }
        if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
            if Self.unsafeDefaultTypes.contains(where: { type.conforms(to: $0) }) { return true }
        }
        if let defaultApp, let bundleID = Bundle(url: defaultApp)?.bundleIdentifier,
           Self.unsafeDefaultBundleIDs.contains(bundleID) {
            return true
        }
        return false
    }

    private static let unsafeDefaultExtensions: Set<String> = [
        "app", "action", "applescript", "command", "dmg", "inetloc", "iso", "jar",
        "jnlp", "mobileconfig", "mpkg", "pkg", "scpt", "scptd", "terminal",
        "tool", "webloc", "workflow", "xip",
    ]

    private static let unsafeDefaultTypes: [UTType] = [
        .application, .applicationBundle, .executable, .unixExecutable,
        .diskImage, .internetLocation, .appleScript,
    ]

    private static let unsafeDefaultBundleIDs: Set<String> = [
        "com.apple.Terminal",
        "com.apple.installer",
        "com.apple.JarLauncher",
        "com.apple.DiskImageMounter",
        "com.apple.Automator",
        "com.apple.shortcuts",
        "com.apple.ScriptEditor2",
        "org.python.PythonLauncher",
        "com.apple.systempreferences",
    ]

    static func appName(_ url: URL) -> String {
        (Bundle(url: url)?.infoDictionary?["CFBundleName"] as? String)
            ?? FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    /// The icon a menu shows in front of an application's name, at menu size (16 points) and in its
    /// own colors rather than as a template. `nil` is the generic application icon, for "Other
    /// Application…".
    static func menuIcon(for app: URL?) -> NSImage {
        let key = app?.standardizedFileURL.path ?? "<generic>"
        if let cached = iconCache[key] { return cached }
        let source = app.map { NSWorkspace.shared.icon(forFile: $0.path) }
            ?? NSWorkspace.shared.icon(for: .application)
        let icon = (source.copy() as? NSImage) ?? source
        icon.size = NSSize(width: 16, height: 16)
        icon.isTemplate = false
        if iconCache.count > 128 { iconCache.removeAll() }
        iconCache[key] = icon
        return icon
    }

    private static func identity(of app: URL) -> String {
        Bundle(url: app)?.bundleIdentifier ?? app.standardizedFileURL.path
    }

    private static func option(for app: URL) -> EditorAppOption {
        EditorAppOption(url: app.standardizedFileURL, key: identity(of: app))
    }

    private static func editorMetadata(of app: URL) -> (bundleIdentifier: String?, documentTypes: [[String: Any]]) {
        guard let bundle = Bundle(url: app) else { return (nil, []) }
        let documentTypes = bundle.infoDictionary?["CFBundleDocumentTypes"] as? [[String: Any]] ?? []
        return (bundle.bundleIdentifier, documentTypes)
    }

    private static func isEditorApp(_ app: URL, forFileName fileName: String) -> Bool {
        guard app.standardizedFileURL != Bundle.main.bundleURL.standardizedFileURL else { return false }
        let metadata = editorMetadata(of: app)
        return EditorSelection.isEditor(bundleIdentifier: metadata.bundleIdentifier,
                                        documentTypes: metadata.documentTypes, forFileName: fileName)
    }

    private static func contentType(for fileName: String) -> UTType {
        EditorSelection.contentType(forFileName: fileName)
    }

    /// Ensures a path remembered in preferences still points to a real `.app` bundle outside
    /// shared temporary directories. Tether itself is not offered as an editor.
    static func isValidEditorApp(_ url: URL) -> Bool {
        let std = url.standardizedFileURL
        guard std != Bundle.main.bundleURL.standardizedFileURL else { return false }
        guard std.pathExtension.lowercased() == "app" else { return false }
        let path = std.path
        let tempDirs = ["/tmp/", "/private/tmp/", "/var/tmp/", "/private/var/tmp/",
                        FileManager.default.temporaryDirectory.standardizedFileURL.path + "/"]
        guard !tempDirs.contains(where: { path.hasPrefix($0) }) else { return false }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return false }
        return Bundle(url: std)?.executableURL != nil
    }

    /// Rejects untrusted remote names that could escape the session folder (`.`, `..`, `/`, `\0`).
    static func isSafeFileName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    /// Asks for an application (after "Other Application…"). nil when cancelled.
    func chooseApplication(for fileName: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.prompt = "Edit With"
        panel.message = "Choose the application that opens \(fileName). Saves there update the file on the server."
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func recentEditors() -> [String] {
        AppPaths.defaults.stringArray(forKey: Self.recentEditorsKey) ?? []
    }

    private func remember(_ app: URL?) {
        guard let app, Self.isValidEditorApp(app) else { return }
        var paths = recentEditors().filter { $0 != app.path }
        paths.insert(app.path, at: 0)
        AppPaths.defaults.set(Array(paths.prefix(5)), forKey: Self.recentEditorsKey)
    }
    private static let recentEditorsKey = "files.editAppRecents"

    // MARK: Starting and stopping

    /// Downloads `file` into a private folder, opens it in `application` (nil: the default one for
    /// the file) and starts following its saves. Editing the same server file again brings the
    /// copy already here back instead of downloading it again.
    func start(_ file: RemoteFile, on target: ConnectionTarget, application: URL? = nil) {
        if let index = sessions.firstIndex(where: { $0.target.key == target.key && $0.remotePath == file.path }) {
            if let application { sessions[index].appURL = application }
            // Still downloading: it opens automatically once the download finishes.
            if sessions[index].state == .downloading { return }
            open(sessions[index], in: application)
            return
        }
        guard Self.isSafeFileName(file.name) else {
            notice = Notice(text: "Refused to edit a file with an unsafe name.", isError: true)
            return
        }
        if application == nil, isUnsafeDefaultOpen(fileName: file.name, defaultApp: defaultEditor(for: file.name)) {
            notice = Notice(text: "Choose a specific editor for \(file.name) instead of Default Application.", isError: true)
            return
        }
        let folder = AppPaths.remoteEditDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let local = folder.appendingPathComponent(file.name)
        guard local.standardizedFileURL.deletingLastPathComponent() == folder.standardizedFileURL else {
            notice = Notice(text: "Refused to edit a file with an unsafe name.", isError: true)
            return
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            notice = Notice(text: "Could not make a folder for the edit: \(error.localizedDescription)", isError: true)
            return
        }
        let session = Session(id: UUID(), target: target, remotePath: file.path, folder: folder,
                              localURL: local, fileName: file.name, wasSymlink: file.kind == .symlink,
                              appURL: application)
        sessions.append(session)
        if file.kind == .symlink {
            // Confirm the symlink resolves to a regular file before `scp -r` could pull a folder.
            let fileSystem = fs(target)
            verifyTasks[session.id] = Task { @MainActor [weak self] in
                do {
                    try await fileSystem.verifyEditableFile(file.path)
                } catch {
                    guard let self, let idx = self.index(session.id) else { return }
                    let dir = self.sessions[idx].folder
                    self.finishSession(session.id, notice: "Could not edit \(file.name): \(error.localizedDescription)", isError: true)
                    LocalFiles.discard(dir)
                    return
                }
                guard let self, self.index(session.id) != nil else { return }
                self.verifyTasks[session.id] = nil
                self.beginDownload(session.id, remotePath: file.path, to: local, target: target)
            }
        } else {
            beginDownload(session.id, remotePath: file.path, to: local, target: target)
        }
    }

    private func beginDownload(_ id: UUID, remotePath: String, to local: URL, target: ConnectionTarget) {
        transferItems[id] = transfers.download(remotePath, to: local, target: target) { [weak self] item in
            Task { @MainActor in self?.downloaded(id, item: item) }
        }
    }

    private func downloaded(_ id: UUID, item: TransferItem) {
        transferItems[id] = nil
        guard let index = index(id) else { return }
        guard item.state == .completed, let print = Self.fingerprint(sessions[index].localURL) else {
            let reason: String
            switch item.state {
            case .cancelled: reason = "The download was cancelled."
            case .failed(let why): reason = why
            default: reason = "The file did not arrive."
            }
            let folder = sessions[index].folder
            finishSession(id, notice: "Could not open \(sessions[index].fileName): \(reason)", isError: true)
            LocalFiles.discard(folder)
            return
        }
        chmod(sessions[index].localURL.path, 0o600)
        seen[id] = print
        uploaded[id] = print
        sessions[index].state = .editing
        watch(id)
        startPolling()
        open(sessions[index])
    }

    private func open(_ session: Session, in chosen: URL? = nil) {
        let app = chosen ?? session.appURL
        remember(app)
        let local = session.localURL
        guard FileManager.default.fileExists(atPath: local.path) else {
            notice = Notice(text: "The local copy of \(session.fileName) is gone.", isError: true)
            return
        }
        guard let app else {
            if isUnsafeDefaultOpen(fileName: session.fileName, defaultApp: defaultEditor(for: session.fileName)) {
                notice = Notice(text: "Choose a specific editor for \(session.fileName) instead of Default Application.", isError: true)
                return
            }
            if !NSWorkspace.shared.open(local) {
                notice = Notice(text: "No application on this Mac opens \(session.fileName). Choose one with Edit with ▸ Other Application…",
                                isError: true)
            }
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([local], withApplicationAt: app, configuration: configuration) { [weak self] _, error in
            guard let error else { return }
            Task { @MainActor in
                self?.notice = Notice(text: "Could not open \(session.fileName) in \(Self.appName(app)): \(error.localizedDescription)",
                                      isError: true)
            }
        }
    }

    /// Stops following a file and removes its local copy (the server's file is left as it is).
    func stop(_ id: UUID) {
        guard let index = index(id) else { return }
        let folder = sessions[index].folder
        if let item = transferItems[id] { transfers.cancel(item) }
        finishSession(id, notice: nil, isError: false)
        LocalFiles.discard(folder)
    }

    func stopAll() {
        for session in sessions { stop(session.id) }
    }

    /// Called as Tether quits: stops watching every file and cancels in-flight edit transfers,
    /// leaving local copies on disk (cleaned up after a week by `AppPaths.removeLeftovers`) so an
    /// editor that still has a file open never loses unsaved work or recovery state.
    func cleanUpForQuit() {
        let current = sessions
        for session in current {
            if let item = transferItems[session.id] { transfers.cancel(item) }
            finishSession(session.id, notice: nil, isError: false)
        }
    }

    func reveal(_ id: UUID) {
        guard let session = session(id) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([session.localURL])
    }

    func openAgain(_ id: UUID) {
        guard let session = session(id) else { return }
        open(session)
    }

    /// Uploads what is on disk now, without waiting for the save to settle ("Save Again" after a
    /// failure).
    func saveNow(_ id: UUID) {
        guard !AppLock.shared.isLocked else { return }
        guard let index = index(id), let print = Self.fingerprint(sessions[index].localURL) else { return }
        seen[id] = print
        save(id)
    }

    func clearNotice(_ id: Notice.ID) {
        if notice?.id == id { notice = nil }
    }

    private func finishSession(_ id: UUID, notice text: String?, isError: Bool) {
        verifyTasks.removeValue(forKey: id)?.cancel()
        saveTasks.removeValue(forKey: id)?.cancel()
        watchers.removeValue(forKey: id)?.stop()
        transferItems[id] = nil
        saving.remove(id)
        repeatSave.remove(id)
        seen[id] = nil
        uploaded[id] = nil
        sessions.removeAll { $0.id == id }
        if let text { notice = Notice(text: text, isError: isError) }
        if sessions.isEmpty {
            pollTimer?.invalidate()
            pollTimer = nil
        }
    }

    // MARK: Watching for saves

    private func watch(_ id: UUID) {
        guard let session = session(id) else { return }
        // Editors that replace the file (a new file renamed over the old one) change the folder,
        // not the old file: the folder is what is watched. A light poll covers missed events.
        watchers[id] = FolderWatch(folder: session.folder) { [weak self] in
            self?.check(id)
        }
    }

    private func startPolling() {
        guard pollTimer == nil else { return }
        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for session in self.sessions { self.check(session.id) }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    /// A change was noticed (an event or a poll): a save that has settled is uploaded.
    private func check(_ id: UUID) {
        guard !AppLock.shared.isLocked else { return }
        guard let index = index(id), !sessions[index].state.isSaving,
              let print = Self.fingerprint(sessions[index].localURL) else { return }
        // Also catch edits made while Tether was locked (seen != uploaded once unlocked).
        let changed = print != seen[id] || (print != uploaded[id] && saveTasks[id] == nil && sessions[index].state == .editing)
        guard changed else { return }
        seen[id] = print
        guard sessions[index].state != .downloading else { return }
        scheduleSave(id)
    }

    /// Waits for the editor to stop writing (an editor may write in several steps, or take a few
    /// seconds for a large file), then uploads only once the file has settled.
    private func scheduleSave(_ id: UUID) {
        saveTasks.removeValue(forKey: id)?.cancel()
        guard let index = index(id) else { return }
        let local = sessions[index].localURL
        saveTasks[id] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.saveTasks[id] = nil }
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            var last: Fingerprint?
            var settled = false
            for _ in 0..<120 {
                guard let print = Self.fingerprint(local) else { return }
                if print == last { settled = true; break }
                last = print
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
            }
            guard settled, !Task.isCancelled, !AppLock.shared.isLocked,
                  let print = Self.fingerprint(local), self.index(id) != nil else { return }
            self.seen[id] = print
            self.save(id)
        }
    }

    // MARK: Saving

    private func save(_ id: UUID) {
        guard !AppLock.shared.isLocked else { return }
        guard let index = index(id), let print = Self.fingerprint(sessions[index].localURL) else { return }
        guard print != uploaded[id] else { return }
        if saving.contains(id) {
            repeatSave.insert(id)
            return
        }
        saving.insert(id)
        sessions[index].state = .saving
        let session = sessions[index]
        // Editors that save atomically replace the file with the user's umask (typically 0644):
        // tighten permissions before `scp -p` so a temporary copy on a multi-user server is never
        // created world-readable while uploading.
        chmod(session.localURL.path, 0o600)
        let directory = (session.remotePath as NSString).deletingLastPathComponent
        let tempName = ".tether-edit-\(UUID().uuidString)"
        let fileSystem = fs(session.target)
        transferItems[id] = transfers.upload(session.localURL, to: directory, as: tempName, target: session.target) { [weak self] item in
            Task { @MainActor in
                await self?.finishUpload(id, item: item, print: print, fs: fileSystem)
            }
        }
    }

    private func finishUpload(_ id: UUID, item: TransferItem, print: Fingerprint, fs: RemoteFileSystem) async {
        guard let session = session(id) else {
            // Editing was stopped while the copy was on its way: if the upload finished, remove the
            // orphaned temporary copy on the server (failed/cancelled uploads are cleaned by
            // `TransferManager` when they wrote anything).
            saving.remove(id)
            transferItems[id] = nil
            if item.state == .completed { try? await fs.delete(item.uploadedPath) }
            return
        }
        guard item.state == .completed else {
            saving.remove(id)
            transferItems[id] = nil
            let reason = if case .failed(let why) = item.state { why } else { "the copy did not arrive" }
            if let index = index(id) { sessions[index].state = .failed("The server was not updated: \(reason)") }
            notice = Notice(text: "Could not save \(session.fileName) on \(session.target.displayName): \(reason)",
                            isError: true)
            Notifier.shared.fileWorkEnded("Could not save an edited file on \(session.target.displayName)",
                                          on: session.target.displayName, failed: true)
            return
        }
        let temp = item.uploadedPath
        do {
            try await fs.installReplacement(temp, at: session.remotePath, followSymlink: session.wasSymlink)
        } catch {
            // The uploaded copy is not the file itself; it is removed, and the server's file stays as
            // it was (never half replaced).
            try? await fs.delete(temp)
            saving.remove(id)
            transferItems[id] = nil
            if let index = index(id) { sessions[index].state = .failed("The server was not updated: \(error.localizedDescription)") }
            notice = Notice(text: "Could not update \(session.fileName) on \(session.target.displayName): \(error.localizedDescription)",
                            isError: true)
            Notifier.shared.fileWorkEnded("Could not save an edited file on \(session.target.displayName)",
                                          on: session.target.displayName, failed: true)
            return
        }
        uploaded[id] = print
        saving.remove(id)
        transferItems[id] = nil
        // Stopped while the swap ran: the file was saved all the same, and there is nothing to tell.
        guard let index = index(id) else { return }
        sessions[index].lastSavedAt = Date()
        sessions[index].state = .editing
        notice = Notice(text: "Saved \(sessions[index].fileName) on \(session.target.displayName)", isError: false)
        // The listing showed the old size and date: it is fetched again where that folder is open.
        FileBrowserModel.invalidate(session.target)
        let folder = (session.remotePath as NSString).deletingLastPathComponent
        for browser in FileBrowserModel.live.allObjects
        where browser.shownCount > 0 && browser.target.key == session.target.key && browser.directory == folder {
            Task { await browser.reload(force: true) }
        }
        // Saved again while this upload ran (an editor that writes twice): schedule a settled save.
        if repeatSave.remove(id) != nil || (Self.fingerprint(sessions[index].localURL) != uploaded[id]) {
            scheduleSave(id)
        }
    }

    // MARK: Helpers

    private func index(_ id: UUID) -> Int? {
        sessions.firstIndex { $0.id == id }
    }

    private func session(_ id: UUID) -> Session? {
        sessions.first { $0.id == id }
    }

    private static func fingerprint(_ url: URL) -> Fingerprint? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let modified = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        return Fingerprint(size: Int64(info.st_size), modified: modified, inode: UInt64(info.st_ino))
    }
}

/// Watches a folder (not only one file): editors that save by writing a new file and renaming it
/// over the old one replace the file's inode, which a file-only watch would lose.
private final class FolderWatch {
    private let source: DispatchSourceFileSystemObject
    private var stopped = false

    init?(folder: URL, onChange: @escaping @MainActor () -> Void) {
        let descriptor = open(folder.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                                                           eventMask: [.write, .rename, .delete, .extend, .attrib],
                                                           queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated { onChange() }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
    }

    deinit {
        stop()
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        source.cancel()
    }
}
