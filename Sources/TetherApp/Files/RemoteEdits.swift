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
        let localURL: URL
        let fileName: String
        /// The application the user picked (nil: the default one for the file).
        let appURL: URL?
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
    /// The download of a copy, or the upload of a save, so stopping the edit can stop it.
    @ObservationIgnored private var transferItems: [UUID: TransferItem] = [:]
    @ObservationIgnored private var pollTimer: Timer?

    init(transfers: TransferManager, fs: @escaping (ConnectionTarget) -> RemoteFileSystem) {
        self.transfers = transfers
        self.fs = fs
    }

    // MARK: Editors

    /// The applications that can open this file (a recent one first), for the "Edit with" menu.
    func editors(for fileName: String) -> [URL] {
        let probe = Self.probeURL(for: fileName)
        var apps = NSWorkspace.shared.urlsForApplications(toOpen: probe)
        // Tether itself is not an editor here.
        apps.removeAll { $0.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL }
        var ordered: [URL] = []
        var known = Set<String>()
        for path in recentEditors() {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let key = Self.identity(of: url)
            guard known.insert(key).inserted else { continue }
            ordered.append(url)
        }
        for app in apps {
            let key = Self.identity(of: app)
            guard known.insert(key).inserted else { continue }
            ordered.append(app)
        }
        return Array(ordered.prefix(10))
    }

    /// The application macOS would open this file with.
    func defaultEditor(for fileName: String) -> URL? {
        NSWorkspace.shared.urlForApplication(toOpen: Self.probeURL(for: fileName))
    }

    static func appName(_ url: URL) -> String {
        (Bundle(url: url)?.infoDictionary?["CFBundleName"] as? String)
            ?? FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    /// The icon a menu shows in front of an application's name, at menu size (16 points) and in its
    /// own colors rather than as a template. `nil` is the generic application icon, for "Other
    /// Application…".
    static func menuIcon(for app: URL?) -> NSImage {
        let source = app.map { NSWorkspace.shared.icon(forFile: $0.path) }
            ?? NSWorkspace.shared.icon(for: .application)
        let icon = (source.copy() as? NSImage) ?? source
        icon.size = NSSize(width: 16, height: 16)
        icon.isTemplate = false
        return icon
    }

    private static func identity(of app: URL) -> String {
        Bundle(url: app)?.bundleIdentifier ?? app.standardizedFileURL.path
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
        guard let app else { return }
        var paths = recentEditors().filter { $0 != app.path }
        paths.insert(app.path, at: 0)
        AppPaths.defaults.set(Array(paths.prefix(5)), forKey: Self.recentEditorsKey)
    }
    private static let recentEditorsKey = "files.editAppRecents"

    /// A small empty file with the same extension, so LaunchServices can say which applications
    /// open this kind of file. Lives with the previews, removed with them after a day.
    private static func probeURL(for fileName: String) -> URL {
        let ext = (fileName as NSString).pathExtension.lowercased()
        let folder = AppPaths.previewDirectory.appendingPathComponent("EditProbe", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = ext.isEmpty ? "probe" : "probe.\(ext)"
        let url = folder.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: Data())
        }
        return url
    }

    // MARK: Starting and stopping

    /// Downloads `file` into a private folder, opens it in `application` (nil: the default one for
    /// the file) and starts following its saves. Editing the same server file again brings the
    /// copy already here back instead of downloading it again.
    func start(_ file: RemoteFile, on target: ConnectionTarget, application: URL? = nil) {
        if let existing = sessions.first(where: { $0.target.key == target.key && $0.remotePath == file.path }) {
            open(existing, in: application)
            return
        }
        let folder = AppPaths.remoteEditDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            notice = Notice(text: "Could not make a folder for the edit: \(error.localizedDescription)", isError: true)
            return
        }
        let local = folder.appendingPathComponent(file.name)
        let session = Session(id: UUID(), target: target, remotePath: file.path, localURL: local,
                              fileName: file.name, appURL: application)
        sessions.append(session)
        transferItems[session.id] = transfers.download(file.path, to: local, target: target) { [weak self] item in
            Task { @MainActor in self?.downloaded(session.id, item: item) }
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
            let folder = sessions[index].localURL.deletingLastPathComponent()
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
        let folder = sessions[index].localURL.deletingLastPathComponent()
        if let item = transferItems[id] { transfers.cancel(item) }
        finishSession(id, notice: nil, isError: false)
        LocalFiles.discard(folder)
    }

    func stopAll() {
        for session in sessions { stop(session.id) }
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
        guard let index = index(id), let print = Self.fingerprint(sessions[index].localURL) else { return }
        seen[id] = print
        save(id)
    }

    func clearNotice(_ id: Notice.ID) {
        if notice?.id == id { notice = nil }
    }

    private func finishSession(_ id: UUID, notice text: String?, isError: Bool) {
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
        watchers[id] = FolderWatch(folder: session.localURL.deletingLastPathComponent()) { [weak self] in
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
        guard let index = index(id), !sessions[index].state.isSaving,
              let print = Self.fingerprint(sessions[index].localURL) else { return }
        guard print != seen[id] else { return }
        seen[id] = print
        guard sessions[index].state != .downloading else { return }
        scheduleSave(id)
    }

    /// Waits for the editor to stop writing (an editor may write in several steps), then uploads.
    private func scheduleSave(_ id: UUID) {
        saveTasks.removeValue(forKey: id)?.cancel()
        guard let index = index(id) else { return }
        let local = sessions[index].localURL
        saveTasks[id] = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            var last: Fingerprint?
            for _ in 0..<40 {
                guard let print = Self.fingerprint(local) else { return }
                if print == last { break }
                last = print
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
            }
            guard !Task.isCancelled, let print = Self.fingerprint(local), self.index(id) != nil else { return }
            self.seen[id] = print
            self.save(id)
        }
    }

    // MARK: Saving

    private func save(_ id: UUID) {
        guard let index = index(id), let print = Self.fingerprint(sessions[index].localURL) else { return }
        guard print != uploaded[id] else { return }
        if saving.contains(id) {
            repeatSave.insert(id)
            return
        }
        saving.insert(id)
        sessions[index].state = .saving
        let session = sessions[index]
        let directory = (session.remotePath as NSString).deletingLastPathComponent
        let ext = (session.fileName as NSString).pathExtension
        let tempName = ".tether-edit-\(UUID().uuidString)" + (ext.isEmpty ? "" : ".\(ext)")
        let fileSystem = fs(session.target)
        transferItems[id] = transfers.upload(session.localURL, to: directory, as: tempName, target: session.target) { [weak self] item in
            Task { @MainActor in
                await self?.finishUpload(id, item: item, print: print, fs: fileSystem)
            }
        }
    }

    private func finishUpload(_ id: UUID, item: TransferItem, print: Fingerprint, fs: RemoteFileSystem) async {
        guard let session = session(id) else {
            // Editing was stopped while the copy was on its way: the copy is not the file, and it is
            // not left behind on the server.
            saving.remove(id)
            transferItems[id] = nil
            try? await fs.delete(item.uploadedPath)
            return
        }
        guard item.state == .completed else {
            saving.remove(id)
            transferItems[id] = nil
            // A copy that stopped on the way is removed too: it is not the file.
            try? await fs.delete(item.uploadedPath)
            let reason = if case .failed(let why) = item.state { why } else { "the copy did not arrive" }
            if let index = index(id) { sessions[index].state = .failed("The server was not updated: \(reason)") }
            notice = Notice(text: "Could not save \(session.fileName) on \(session.target.displayName): \(reason)",
                            isError: true)
            Notifier.shared.fileWorkEnded("Could not save \(session.fileName) on \(session.target.displayName)",
                                          on: session.target.displayName, failed: true)
            return
        }
        let temp = item.uploadedPath
        do {
            try await fs.installReplacement(temp, at: session.remotePath)
        } catch {
            // The uploaded copy is not the file itself; it is removed, and the server's file stays as
            // it was (never half replaced).
            try? await fs.delete(temp)
            saving.remove(id)
            transferItems[id] = nil
            if let index = index(id) { sessions[index].state = .failed("The server was not updated: \(error.localizedDescription)") }
            notice = Notice(text: "Could not update \(session.fileName) on \(session.target.displayName): \(error.localizedDescription)",
                            isError: true)
            Notifier.shared.fileWorkEnded("Could not save \(session.fileName) on \(session.target.displayName)",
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
        // Saved again while this upload ran (an editor that writes twice): one more.
        if repeatSave.remove(id) != nil || (Self.fingerprint(sessions[index].localURL) != uploaded[id]) {
            save(id)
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

    init?(folder: URL, onChange: @escaping @MainActor () -> Void) {
        let descriptor = open(folder.path, O_EVTONLY)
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

    func stop() {
        source.cancel()
    }
}
