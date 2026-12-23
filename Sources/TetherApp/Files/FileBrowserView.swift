import SwiftUI
import QuickLook
import UniformTypeIdentifiers
import TetherCore
import FileTransferKit
import SSHTransport
import TerminalUI

@MainActor
@Observable
final class FileBrowserModel {
    let target: ConnectionTarget
    /// Replaced when the ssh settings change (`FileTabStore.settingsChanged`).
    var fs: RemoteFileSystem
    private(set) var directory = ""
    private(set) var files: [RemoteFile] = [] { didSet { recomputeVisible() } }
    /// Sorted and filtered list, recomputed only when the files or the filter change.
    private(set) var visibleFiles: [RemoteFile] = []

    // MARK: The tree inside the list

    /// Folders opened in the list: their contents are shown below them, indented (FileZilla's
    /// folder tree, in place). A folder's contents are listed the first time it is clicked.
    private(set) var expandedFolders: Set<String> = []
    /// What was listed for every folder opened before, kept while the folder is shown.
    private(set) var folderChildren: [String: [RemoteFile]] = [:]
    /// Folders whose contents are known, oldest first (a folder seen by browsing into it also
    /// counts: its row then carries a chevron instead of a question mark). Bounded, so a long
    /// session browsing thousands of folders keeps the most recent ones only.
    @ObservationIgnored private var folderOrder: [String] = []
    /// Folders being listed right now.
    private(set) var folderLoading: Set<String> = []
    @ObservationIgnored private var folderTasks: [String: Task<Void, Never>] = [:]
    /// Folders a click asked to open while a background refresh was already listing them: they
    /// open as soon as that listing lands.
    @ObservationIgnored private var openWhenLoaded: Set<String> = []
    /// The rows shown: `visibleFiles`, with the contents of open folders below them.
    private(set) var rows: [RemoteFile] = []
    /// Each row's indentation (0: in the folder shown).
    private(set) var rowDepths: [RemoteFile.ID: Int] = [:]
    /// A folder that could not be opened: the view says so below the list.
    private(set) var treeError: String?
    /// No content to show yet (first visit of a directory).
    private(set) var loading = false
    /// Showing cached content while fetching a fresh listing.
    private(set) var refreshing = false
    var error: String?
    var showHidden = false { didSet { recomputeVisible() } }
    /// The search field: while typing it filters the folder shown (names containing it, or
    /// matching it as a pattern); ↩ searches the folders below too (`search`).
    var filterText = "" { didSet { if filterText != oldValue { recomputeVisible() } } }
    var searchMode: FileSearchQuery.Mode = .name { didSet { recomputeVisible() } }
    /// A search of the folder and the folders below it, shown instead of the folder's listing.
    private(set) var search: SearchState? { didSet { recomputeVisible() } }
    @ObservationIgnored private var filterTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?

    struct SearchState: Equatable {
        let id = UUID()
        var query: FileSearchQuery
        /// The folder searched (the one shown).
        var folder: String
        var running = true
        var results: [RemoteFile] = []
        var truncated = false
        var stopped = false
        var error: String?
    }
    private(set) var history: [String] = []
    /// Folders left with Back, for Forward.
    private(set) var forwardHistory: [String] = []
    /// Kept here (not in the view) so it survives tab switches and refreshes.
    var selection = Set<RemoteFile.ID>()
    /// Pending files to select and scroll into view once the listing (and async filter) settles.
    struct RevealRequest: Equatable {
        var folder: String
        var names: Set<String>
        var focusTable: Bool
        var awaitingListing: Bool
    }
    struct ScrollRequest: Equatable {
        var rowID: RemoteFile.ID
        var firstIndex: Int
        var indexRange: ClosedRange<Int>
        var expectedCount: Int
        var focusTable: Bool
        var nonce: UUID
    }
    @ObservationIgnored private var pendingReveal: RevealRequest?
    private(set) var scrollRequest: ScrollRequest?

    /// Directory listings per host and path, shared by every browser (tabs and the host panel).
    private static var cacheSerial = 0
    private static var cache: [String: (directory: String, files: [RemoteFile], serial: Int)] = [:]
    private var invalidatedBefore = 0
    private var loadToken = 0
    private(set) var pendingPath: String?

    init(target: ConnectionTarget, fs: RemoteFileSystem) {
        self.target = target
        self.fs = fs
        Self.live.add(self)
    }

    /// Every file view open now (tabs, the inspector, Files windows), held weakly.
    @ObservationIgnored nonisolated(unsafe) static let live = NSHashTable<FileBrowserModel>.weakObjects()
    /// The folder last asked for (nil: the home folder), loaded again when the first listing failed.
    @ObservationIgnored private var requested: String?

    /// The server is reachable again (signed in, the network back): a listing that failed loads again —
    /// also a first one, which has no folder yet. `host`: only views of that server (any of its names).
    /// Only views on screen with no listing on its way: one in the background loads when it is
    /// shown again (`shown`), and a flapping network does not pile up listings.
    static func reloadFailed(host: String? = nil) {
        for b in live.allObjects where b.error != nil && b.shownCount > 0 && !b.loading && !b.refreshing {
            if let host, !HostLinks.sameServer(b.target.key, host) { continue }
            Task { await b.load(b.directory.isEmpty ? b.requested : b.directory, pushHistory: false) }
        }
    }

    /// How many views show this browser now (a tab, the inspector).
    @ObservationIgnored private(set) var shownCount = 0
    /// A view shows it: a listing that failed while it was in the background tries again.
    func shown(initialPath: String? = nil) {
        shownCount += 1
        if shownCount == 1, error != nil || directory.isEmpty, !loading, !refreshing {
            Task { await load(directory.isEmpty ? initialPath ?? requested : directory, pushHistory: false) }
        }
    }
    func hidden() { shownCount = max(0, shownCount - 1) }

    /// The listing on its way: replaced by the next one asked for, and stopped (on the server too)
    /// when the view goes away.
    @ObservationIgnored private var listing: Task<Listing, Error>?
    private struct Listing: Sendable {
        var directory: String
        var files: [RemoteFile]
        /// The folder asked for was not there; this is the nearest one that is.
        var insteadOf: String?
    }

    /// Stops what this browser has under way on the server.
    func stopWork() {
        loadToken += 1
        loading = false
        refreshing = false
        pendingPath = nil
        stopSearch()
        listing?.cancel()
        listing = nil
        searchTask?.cancel()
        searchTask = nil
        for task in folderTasks.values { task.cancel() }
        folderTasks.removeAll()
        folderLoading.removeAll()
    }

    /// A folder asked for that is not there (any more): the banner offers the nearest one.
    private(set) var missingFolder: String?

    private func recomputeVisible() {
        filterTask?.cancel()
        filterTask = nil
        if let search {
            // Grouped by folder, as found below the one searched.
            visibleFiles = search.results
            rebuildRows()
            return
        }
        let text = filterText.trimmingCharacters(in: .whitespaces)
        let list = files, hidden = showHidden, mode = searchMode
        if list.count < 1000 {
            visibleFiles = Self.filtered(list, text: text, hidden: hidden, mode: mode)
            rebuildRows()
            applyPendingReveal()
        } else {
            let work = Task.detached(priority: .userInitiated) {
                Self.filtered(list, text: text, hidden: hidden, mode: mode)
            }
            filterTask = Task {
                let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                if !Task.isCancelled {
                    filterTask = nil
                    visibleFiles = result
                    rebuildRows()
                    applyPendingReveal()
                }
            }
        }
    }

    /// Selects and requests scrolling to `names` once `folder` is shown and filtered.
    func reveal(_ names: [String], in folder: String, focusTable: Bool = true, awaitingListing: Bool = false) {
        let wanted = Set(names.filter { !$0.isEmpty })
        guard !wanted.isEmpty else { return }
        pendingReveal = RevealRequest(folder: folder, names: wanted, focusTable: focusTable, awaitingListing: awaitingListing)
        if !awaitingListing { applyPendingReveal() }
    }

    private func applyPendingReveal() {
        guard let pending = pendingReveal else { return }
        guard !pending.awaitingListing else { return }
        guard search == nil else { pendingReveal = nil; return }
        let inRoot = directory == pending.folder
        let inOpenSubfolder = treeAvailable && expandedFolders.contains(pending.folder)
        guard inRoot || inOpenSubfolder else { return }
        if let matched = FileBrowserReveal.match(names: pending.names, in: rows, parentFolder: pending.folder) {
            selection = matched.selectedIDs
            scrollRequest = ScrollRequest(rowID: matched.firstID, firstIndex: matched.firstIndex,
                                          indexRange: matched.indexRange, expectedCount: rows.count,
                                          focusTable: pending.focusTable, nonce: UUID())
            pendingReveal = nil
        } else if !loading && !refreshing && filterTask == nil && folderTasks[pending.folder] == nil {
            pendingReveal = nil
        }
    }

    /// Folders first, then names as Finder sorts them (also the order of what an open folder lists).
    nonisolated static func sorted(_ files: [RemoteFile]) -> [RemoteFile] {
        files.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    nonisolated private static func filtered(_ files: [RemoteFile], text: String, hidden: Bool,
                                             mode: FileSearchQuery.Mode) -> [RemoteFile] {
        var result: [RemoteFile] = []
        for (index, file) in files.enumerated() {
            if index.isMultiple(of: 128) && Task.isCancelled { break }
            if !hidden && file.isHidden { continue }
            if !text.isEmpty {
                switch mode {
                case .name: if !file.name.localizedCaseInsensitiveContains(text) { continue }
                case .pattern: if fnmatch(text, file.name, FNM_CASEFOLD) != 0 { continue }
                case .content: break
                }
            }
            result.append(file)
        }
        return result
    }

    /// The rows shown with these ids (the folder's, or the search's).
    func items(_ ids: Set<RemoteFile.ID>) -> [RemoteFile] { rows.filter { ids.contains($0.id) } }

    // MARK: The tree inside the list

    /// Controlled by Settings ▸ General ("Expand folders inline in the file browser").
    var treeEnabled = false {
        didSet {
            guard treeEnabled != oldValue else { return }
            if !treeEnabled {
                for task in folderTasks.values { task.cancel() }
                folderTasks.removeAll()
                folderLoading.removeAll()
                expandedFolders.removeAll()
                openWhenLoaded.removeAll()
            }
            rebuildRows()
        }
    }

    /// Whether rows can be opened in the list now. Off unless enabled in Settings, and always flat
    /// while the search field filters or a search runs.
    var treeAvailable: Bool {
        treeEnabled && search == nil && filterText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func hasVisibleItems(_ list: [RemoteFile]) -> Bool {
        showHidden ? !list.isEmpty : list.contains { !$0.isHidden }
    }

    /// The rows in display order: what is in the folder shown, with the contents of open folders
    /// below them, indented. While filtering or searching the list is flat (the folder's matches,
    /// or the search's), as it has always been.
    private func rebuildRows() {
        guard treeAvailable else {
            rows = visibleFiles
            rowDepths = [:]
            return
        }
        let outline = FileTreeOutline.rows(visibleFiles, children: folderChildren,
                                           expanded: expandedFolders, showHidden: showHidden)
        rows = outline.rows
        rowDepths = outline.depths
        // What is selected and no longer shown (a folder folded away, an item deleted or moved)
        // is let go; items inside an open folder keep their selection through a refresh.
        if !selection.isEmpty {
            let shown = Set(rows.lazy.map(\.id))
            selection = selection.filter { shown.contains($0) }
        }
    }

    /// What a folder's row shows: a subtle question mark until it has been listed once (its contents
    /// are unknown), then a chevron (down while open, right when closed); nothing for files or
    /// folders with no visible items.
    func disclosure(of f: RemoteFile) -> FileTreeOutline.Disclosure {
        FileTreeOutline.disclosure(of: f, children: folderChildren, expanded: expandedFolders,
                                   loading: folderLoading, showHidden: showHidden)
    }

    /// How far a row's name is indented (0: in the folder shown).
    func depth(of f: RemoteFile) -> Int { rowDepths[f.id] ?? 0 }

    /// A single click on a folder row: list its contents the first time and show them below it;
    /// another click folds them away. Files, and folders known to have no visible items, do nothing.
    func toggleFolder(_ f: RemoteFile) {
        guard f.isDirectory, treeAvailable else { return }
        if expandedFolders.contains(f.path) {
            collapseFolder(f)
        } else {
            expandFolder(f)
        }
    }

    /// Expands `f` inline in the tree (used by single-click and →).
    func expandFolder(_ f: RemoteFile) {
        guard f.isDirectory, treeAvailable, !expandedFolders.contains(f.path) else { return }
        guard let listed = folderChildren[f.path] else {
            loadFolderContents(f.path, open: true)
            return
        }
        guard hasVisibleItems(listed) else { return }
        expandedFolders.insert(f.path)
        rebuildRows()
        // What was listed when the folder was last seen may be out of date: read it again without
        // closing the row (the contents shown stay until the new listing lands).
        loadFolderContents(f.path, quiet: true)
    }

    /// Collapses `f` in the tree, keeping `f` itself selected (used by single-click and ←).
    func collapseFolder(_ f: RemoteFile) {
        guard f.isDirectory, expandedFolders.contains(f.path) else { return }
        expandedFolders.remove(f.path)
        let prefix = f.path.hasSuffix("/") ? f.path : f.path + "/"
        selection = selection.filter { !$0.hasPrefix(prefix) }
        rebuildRows()
    }

    /// Moves selection to the enclosing folder row of a nested item (used by ←).
    @discardableResult
    func selectParent(of f: RemoteFile) -> Bool {
        guard depth(of: f) > 0 else { return false }
        let parentPath = (f.path as NSString).deletingLastPathComponent
        guard let parentRow = rows.first(where: { $0.path == parentPath }) else { return false }
        selection = [parentRow.id]
        return true
    }

    /// Stops an in-flight inline listing for `path` (e.g. when a double-click navigates straight
    /// into that folder instead).
    func cancelFolderLoad(_ path: String) {
        folderTasks.removeValue(forKey: path)?.cancel()
        folderLoading.remove(path)
        openWhenLoaded.remove(path)
    }

    /// Drops remembered child listings for collapsed folders after files on this host changed
    /// elsewhere (keeping currently expanded folders visible until they refresh quietly).
    private func invalidateTreeCache() {
        let kept = expandedFolders
        folderChildren = folderChildren.filter { kept.contains($0.key) }
        folderOrder.removeAll { !kept.contains($0) }
    }

    /// Remembers what a folder holds: as soon as a folder is listed — shown as the folder itself,
    /// or opened in the tree — its row says its contents are known (a chevron rather than a
    /// question mark), also after going back to its parent. The oldest listings are forgotten
    /// past a limit, so a long session does not keep megabytes of every folder ever seen.
    private func rememberListing(_ path: String, _ list: [RemoteFile]) {
        guard !path.isEmpty else { return }
        folderChildren[path] = list
        folderOrder.removeAll { $0 == path }
        folderOrder.append(path)
        while folderOrder.count > 32 {
            let oldest = folderOrder.removeFirst()
            folderChildren[oldest] = nil
            expandedFolders.remove(oldest)
            folderLoading.remove(oldest)
        }
    }

    /// Lists one folder for the tree (a read-only listing, as opening it as the folder shown would
    /// do). A folder that cannot be listed says why below the list and stays closed. `open`: the
    /// click asked for it to open, so it opens once its contents are there (a refresh of an open
    /// folder does not need that: the user may have closed it meanwhile).
    private func loadFolderContents(_ path: String, open: Bool = false, quiet: Bool = false) {
        guard folderTasks[path] == nil else {
            // Already on its way: the click still opens it once the listing is there.
            if open { openWhenLoaded.insert(path) }
            return
        }
        // Only a folder the user just clicked says it is being listed; a background refresh does
        // not change how the row looks.
        if !quiet {
            folderLoading.insert(path)
            rebuildRows()
        }
        let fs = self.fs
        let task = Task { [weak self] in
            do {
                let found = try await fs.list(path, stopOnCancel: true)
                let sorted = await Task.detached { Self.sorted(found.files) }.value
                guard let self, !Task.isCancelled else { return }
                self.folderTasks[path] = nil
                self.folderLoading.remove(path)
                self.rememberListing(path, sorted)
                if open || self.openWhenLoaded.remove(path) != nil, self.hasVisibleItems(sorted) {
                    self.expandedFolders.insert(path)
                } else if !self.hasVisibleItems(sorted) {
                    // Its contents are gone (or only hidden): there is nothing visible to open.
                    self.expandedFolders.remove(path)
                }
                if self.pendingReveal?.folder == path { self.pendingReveal?.awaitingListing = false }
                self.rebuildRows()
                self.applyPendingReveal()
            } catch is CancellationError {
                guard let self else { return }
                self.folderTasks[path] = nil
                self.folderLoading.remove(path)
                self.openWhenLoaded.remove(path)
                self.rebuildRows()
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.folderTasks[path] = nil
                self.folderLoading.remove(path)
                self.openWhenLoaded.remove(path)
                if self.pendingReveal?.folder == path { self.pendingReveal = nil }
                if quiet {
                    // Gone (deleted, renamed or moved meanwhile): no longer part of the tree,
                    // and no error for a folder nobody asked to open right now.
                    self.folderChildren[path] = nil
                    self.folderOrder.removeAll { $0 == path }
                    self.expandedFolders.remove(path)
                } else {
                    self.treeError = "Could not open \u{201C}\((path as NSString).lastPathComponent)\u{201D}: \(error.localizedDescription)"
                }
                self.rebuildRows()
            }
        }
        folderTasks[path] = task
    }

    /// A folder that could not be opened (the view showed why).
    func clearTreeError() { treeError = nil }

    /// Lists what the open folders hold again after the folder shown was listed anew (a rename, a
    /// delete, a paste or a refresh can have changed any folder open in the list). Nothing is shown
    /// for a folder while it is listed, so the rows do not flicker; one that is gone is forgotten
    /// without a word.
    private func refreshOpenFolders() {
        guard shownCount > 0, !expandedFolders.isEmpty else { return }
        for path in expandedFolders { loadFolderContents(path, quiet: true) }
    }

    /// Refreshes either the current directory or a subfolder (expanded or collapsed) after an
    /// upload, drop, paste, move, or new-folder creation, revealing newly arrived items when shown.
    func refreshAfterMutation(in dir: String, reveal names: [String] = [], forceRootReload: Bool = false) async {
        let norm: (String) -> String = { $0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        let targetDir = norm(dir)
        let rootDir = norm(directory)
        if targetDir == rootDir {
            if !names.isEmpty { reveal(names, in: directory, awaitingListing: true) }
            await reload(force: true)
            return
        }
        if forceRootReload {
            await reload(force: true)
        }
        // Subfolder inside the current view: refresh its tree listing so expanded rows update
        // immediately and collapsed folders refresh their disclosure state.
        cancelFolderLoad(targetDir)
        let isExpanded = treeAvailable && expandedFolders.contains(targetDir)
        if isExpanded, !names.isEmpty {
            reveal(names, in: targetDir, awaitingListing: true)
        }
        if treeAvailable {
            loadFolderContents(targetDir, open: isExpanded, quiet: true)
        }
    }

    /// Nothing is open any more (another folder is shown). What each folder holds stays known, so
    /// returning to a folder shows a chevron for the folders browsed into while away.
    private func clearTree() {
        for task in folderTasks.values { task.cancel() }
        folderTasks.removeAll()
        folderLoading.removeAll()
        expandedFolders.removeAll()
        openWhenLoaded.removeAll()
        rows = []
        rowDepths = [:]
        treeError = nil
    }

    /// Searches the folder shown and the folders below it for the search field's text.
    func runSearch() {
        let text = filterText.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { endSearch(); return }
        // No folder yet (its first listing is on the way): ↩ again once it is shown.
        guard !directory.isEmpty else { NSSound.beep(); return }
        searchTask?.cancel()
        let query = FileSearchQuery(text: text, mode: searchMode, includeHidden: showHidden)
        let folder = directory
        selection = []
        let request = SearchState(query: query, folder: folder)
        search = request
        let fs = self.fs
        searchTask = Task { [weak self] in
            do {
                let found = try await fs.search(query, in: folder)
                guard !Task.isCancelled else { return }
                let sorted = await Task.detached { found.files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending } }.value
                guard let self, !Task.isCancelled, self.search?.id == request.id else { return }
                self.search?.results = sorted
                self.search?.truncated = found.truncated
                self.search?.running = false
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled, self.search?.id == request.id else { return }
                self.search?.error = error.localizedDescription
                self.search?.running = false
            }
        }
    }

    /// Stops a search under way (on the server too).
    func stopSearch() {
        searchTask?.cancel()
        searchTask = nil
        guard search?.running == true else { return }
        search?.running = false
        search?.stopped = true
    }

    /// Back to the folder's listing (the field emptied).
    func endSearch() {
        searchTask?.cancel()
        searchTask = nil
        if search != nil { selection = [] }
        search = nil
        filterText = ""
    }

    private func cacheKey(_ path: String?) -> String { target.key + "|" + (path ?? "~") }

    /// Shows a directory: instantly from the cache when it was visited before, then refreshed in the
    /// background. A refresh keeps the selection and scroll position (rows keep their identity).
    /// `force`: always start a fresh listing from the server even if one for the same path is
    /// already in flight (used after drops, pastes, uploads, renames, syncs).
    func load(_ path: String?, pushHistory: Bool = true, force: Bool = false) async {
        if !force, (loading || refreshing), pendingPath == path { return }
        pendingPath = path
        loading = false
        refreshing = false
        if directory.isEmpty { requested = path }
        loadToken += 1
        let token = loadToken
        Self.cacheSerial += 1
        let serial = Self.cacheSerial
        let previous = directory
        if !force, let cached = Self.cache[cacheKey(path)] {
            show(cached.directory, cached.files, from: previous, pushHistory: pushHistory)
            refreshing = true
        } else {
            loading = directory.isEmpty || path != directory
            refreshing = !loading
        }
        defer {
            if token == loadToken { loading = false; refreshing = false; pendingPath = nil }
        }
        missingFolder = nil
        // The view's first listing (a folder restored from the last run, or remembered) and the
        // folder shown going away (deleted on the server): the nearest folder that is there is
        // shown instead. A folder the user asked for just now is not replaced by another: they are
        // told, and offered the nearest.
        let fallBack = previous.isEmpty || path == previous
        listing?.cancel()
        let fs = self.fs
        // One piece of work, stopped as a whole (also on the server) when another folder is asked
        // for or the view goes away.
        let work = Task { () throws -> Listing in
            do {
                let r = try await fs.list(path, stopOnCancel: true)
                return Listing(directory: r.directory, files: r.files)
            } catch let missing as RemoteFileSystem.MissingDirectory where fallBack {
                let near = try await fs.nearestExisting(missing.path, stopOnCancel: true)
                try Task.checkCancellation()
                let r = try await fs.list(near, stopOnCancel: true)
                return Listing(directory: r.directory, files: r.files, insteadOf: missing.path)
            }
        }
        listing = work
        do {
            var r = try await work.value
            guard token == loadToken else { return }
            let unsorted = r.files
            r.files = await Task.detached { Self.sorted(unsorted) }.value
            guard token == loadToken else { return }
            if let missing = r.insteadOf, token == loadToken { note(movedFrom: missing, to: r.directory) }
            // Bounded: a listing of a big folder can be megabytes, and every folder visited on every
            // host would otherwise stay for as long as Tether runs.
            if Self.cache.count > 64 { Self.cache.removeAll() }
            if serial > invalidatedBefore {
                for key in [cacheKey(path), cacheKey(r.directory)] where (Self.cache[key]?.serial ?? 0) < serial {
                    Self.cache[key] = (r.directory, r.files, serial)
                }
            }
            // The user may have navigated elsewhere meanwhile.
            guard token == loadToken else { return }
            show(r.directory, r.files, from: previous, pushHistory: pushHistory && directory != r.directory)
            error = nil
            AppModel.shared.updateMetadata(for: target.key) { $0.lastRemoteDirectory = r.directory }
        } catch is CancellationError {
        } catch {
            guard token == loadToken else { return }
            if Task.isCancelled { return }
            pendingReveal = nil
            if let missing = error as? RemoteFileSystem.MissingDirectory { missingFolder = missing.path }
            self.error = error.localizedDescription
        }
    }

    /// Said once below the path: the folder asked for was not there, another is shown.
    private(set) var moved: (from: String, to: String)?
    private func note(movedFrom from: String, to: String) {
        moved = (from, to)
        let shownMove = (from, to)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            if let self, self.moved?.from == shownMove.0, self.moved?.to == shownMove.1 { self.moved = nil }
        }
    }

    /// Opens the nearest existing folder to the one that was not there.
    func openNearest() async {
        guard let missing = missingFolder else { return }
        do {
            let near = try await fs.nearestExisting(missing)
            await load(near)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func show(_ dir: String, _ list: [RemoteFile], from previous: String, pushHistory: Bool) {
        if pushHistory, !previous.isEmpty, previous != dir, history.last != previous {
            history.append(previous)
            forwardHistory.removeAll()   // a new path forgets where Forward would have gone
        }
        let changedDirectory = dir != directory
        if changedDirectory {
            clearTree()
            visibleFiles = []
            let first = directory.isEmpty
            directory = dir
            selection = []
            // A search belongs to the folder it was made in (what was typed before the first
            // listing arrived stays: it filters that listing).
            if !first { endSearch() }
        }
        if pendingReveal?.folder == dir {
            pendingReveal?.awaitingListing = false
        } else if changedDirectory {
            pendingReveal = nil
        }
        // Only replace the list when it changed, so the table keeps its scroll position.
        if changedDirectory || list != files {
            // This folder has now been seen: a row for it in its parent says its contents are
            // known (a chevron), not unknown (a question mark).
            rememberListing(dir, list)
            files = list
            if search == nil, !treeAvailable {
                let ids = Set(list.map(\.id))
                selection = selection.filter { ids.contains($0) }
            }
            if !changedDirectory { refreshOpenFolders() }
        } else {
            // A refresh of the same folder: what the open folders hold may have changed too.
            refreshOpenFolders()
            applyPendingReveal()
        }
    }

    /// Re-reads the current directory (after uploads, deletes, …).
    func reload(force: Bool = true) async {
        if force, !directory.isEmpty {
            Self.cache[cacheKey(directory)] = nil
        }
        await load(directory, pushHistory: false, force: force)
    }

    /// Forgets cached listings of a host (after changes made elsewhere).
    static func invalidate(_ target: ConnectionTarget) {
        for browser in live.allObjects where browser.target.key == target.key {
            browser.invalidatedBefore = cacheSerial
            browser.invalidateTreeCache()
        }
        cache = cache.filter { !$0.key.hasPrefix(target.key + "|") }
    }

    func back() async {
        guard let prev = history.popLast() else { return }
        if !directory.isEmpty { forwardHistory.append(directory) }
        await load(prev, pushHistory: false)
    }

    func forward() async {
        guard let next = forwardHistory.popLast() else { return }
        if !directory.isEmpty { history.append(directory) }
        await load(next, pushHistory: false)
    }

    /// The folders leading to the current one, for the clickable path ("/", "home", "user", …).
    var pathComponents: [(name: String, path: String)] {
        guard !directory.isEmpty else { return [] }
        var result: [(String, String)] = []
        var path = directory
        while true {
            let name = path == "/" ? "/" : (path as NSString).lastPathComponent
            result.insert((name.isEmpty ? path : name, path), at: 0)
            let up = (path as NSString).deletingLastPathComponent
            if path == "/" || up == path || up.isEmpty { break }
            if path.range(of: #"^[A-Za-z]:/?$"#, options: .regularExpression) != nil { break }
            path = up.range(of: #"^[A-Za-z]:$"#, options: .regularExpression) != nil ? up + "/" : up
        }
        return result.map { (name: $0.0, path: $0.1) }
    }

    var parent: String {
        // Windows: C:/Users → C:/, and a drive root goes up to the list of drives (/).
        if directory.range(of: #"^[A-Za-z]:/?$"#, options: .regularExpression) != nil { return "/" }
        let p = (directory as NSString).deletingLastPathComponent
        if p.range(of: #"^[A-Za-z]:$"#, options: .regularExpression) != nil { return p + "/" }
        return p.isEmpty ? "/" : p
    }
}

struct FileBrowserView: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowState.self) private var state: WindowState?
    @Environment(\.openWindow) private var openWindow
    let target: ConnectionTarget
    let standalone: Bool
    var initialPath: String? = nil
    /// Opens a terminal in the given directory ("Open Terminal Here").
    var openTerminal: ((String) -> Void)? = nil
    /// A browser owned elsewhere (file tabs keep theirs so state survives tab switches).
    var external: FileBrowserModel? = nil
    @State private var own: FileBrowserModel?
    private var browser: FileBrowserModel? { external ?? own }
    @AppStorage("files.detailWidth") private var detailWidth = 300.0
    @AppStorage("files.detailHeight") private var detailHeight = 200.0
    @State private var dropTargetPath: String?
    @State private var pathText = ""
    @State private var newFolderName = ""
    @State private var newFolderDirectory: String?
    @State private var showNewFolder = false
    @State private var showNewFile = false
    @State private var newFileName = ""
    @State private var newFileDirectory: String?
    @State private var renaming: RemoteFile?
    @State private var renameText = ""
    @State private var deleting: [RemoteFile] = []
    @State private var pendingLargeEdit: (file: RemoteFile, app: URL?)?
    @State private var previewURL: URL?
    @State private var bulk: BulkAction?
    @State private var pasteConflict: PasteConflictRequest?
    @State private var notice: Notice?
    @State private var width: CGFloat = 1000
    @State private var findHost = FileBrowserFindHost()
    @State private var tableController = FileTableController()
    @State private var syncEditor: SyncEditorSheetRequest?
    @State private var syncReview: SyncReviewSheetRequest?
    @FocusState private var searchFocused: Bool

    var body: some View {
        Group {
            if let browser {
                content(browser)
            } else {
                ProgressView()
            }
        }
        .onAppear {
            if let external {
                external.treeEnabled = model.settings.inlineFolderTree
                external.shown(initialPath: initialPath)
                findHost.onToggleHidden = { external.showHidden.toggle() }
                return
            }
            if let own {
                own.treeEnabled = model.settings.inlineFolderTree
                own.shown()
                findHost.onToggleHidden = { own.showHidden.toggle() }
                return
            }
            let b = FileBrowserModel(target: target, fs: RemoteFileSystem(executor: model.executor(for: target)))
            b.treeEnabled = model.settings.inlineFolderTree
            own = b
            let requested = model.fileBrowserRequests.removeValue(forKey: target.key)
            b.shown(initialPath: initialPath ?? requested)
            findHost.onToggleHidden = { b.showHidden.toggle() }
        }
        .onChange(of: model.settings.inlineFolderTree) { _, enabled in
            browser?.treeEnabled = enabled
        }
        .onDisappear {
            browser?.hidden()
            // A view of its own that goes away stops its work on the server (a tab's browser is
            // kept for when the tab is shown again; `FileTabStore.close` stops it).
            if external == nil { own?.stopWork() }
        }
        .onChange(of: model.fileBrowserRequests[target.key]) { _, path in
            guard let path, let browser else { return }
            model.fileBrowserRequests[target.key] = nil
            Task { await browser.load(path) }
        }
        .navigationTitle(standalone ? "Files — \(target.displayName)" : "")
    }

    private func content(_ b: FileBrowserModel) -> some View {
        contentActions(contentList(b), b)
    }

    private func contentList(_ b: FileBrowserModel) -> some View {
        let selected = b.items(b.selection)
        return VStack(spacing: 0) {
            toolbar(b)
            Divider()
            let matchingSyncs = b.directory.isEmpty ? [] : model.syncProfiles(matching: b.directory, on: target)
            if !matchingSyncs.isEmpty {
                FileBrowserSyncBar(
                    target: target,
                    profiles: matchingSyncs,
                    onPreview: { profile in
                        let run = model.syncManager.run(for: profile.id).flatMap { $0.isActive ? $0 : nil }
                            ?? model.syncManager.start(profile: profile, previewOnly: true, autoApplyIfClean: false)
                        syncReview = SyncReviewSheetRequest(profile: profile, run: run)
                    },
                    onSyncNow: { profile in
                        let run = model.syncManager.start(profile: profile, previewOnly: profile.alwaysPreview,
                                                          autoApplyIfClean: !profile.alwaysPreview)
                        syncReview = SyncReviewSheetRequest(profile: profile, run: run)
                    },
                    onEdit: { profile in
                        syncEditor = SyncEditorSheetRequest(profile: profile, isNew: false)
                    }
                )
                Divider()
            }
            TransferStatusBar(target: target)
            // The details column only stays beside the list while the list keeps room for all its
            // columns; on a small screen the details move below the list and show up only for a selection.
            // One pane either way: the list must stay the same view when the details come and go,
            // or a click that selects the first row rebuilds it and the keyboard focus is lost
            // (⌘C, ⌘V and the arrow keys then reach nothing).
            let beside = standalone && width >= detailWidth + 620
            ResizablePane(axis: beside ? .horizontal : .vertical, size: beside ? $detailWidth : $detailHeight,
                          range: beside ? 220...520 : 120...420, showsSecondary: beside || !selected.isEmpty) {
                table(b)
            } secondary: {
                FileDetailView(target: target, files: selected, browser: b, previewURL: $previewURL)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { width = $0 }
        .background(FileBrowserFindAnchor(host: findHost, role: .container, standalone: standalone, onFocus: { searchFocused = true }))
        .quickLookPreview($previewURL)
        // A save of a file being edited (or a failure) is shown where the file lives.
        .onChange(of: model.remoteEdits.notice) { _, notice in
            guard let notice else { return }
            show(notice.text, isError: notice.isError, ended: notice.isError)
            model.remoteEdits.clearNotice(notice.id)
        }
        .overlay(alignment: .bottom) {
            if let notice {
                GlassPill {
                    if notice.busy {
                        Label { Text(notice.text).lineLimit(2) } icon: { ProgressView().controlSize(.small) }
                    } else {
                        Label(notice.text, systemImage: notice.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(notice.isError ? Color.orange : .primary)
                            .lineLimit(2)
                    }
                }
                .padding(.bottom, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    private func contentActions<V: View>(_ base: V, _ b: FileBrowserModel) -> some View {
        base
        .sheet(item: $bulk) { action in
            BulkActionSheet(action: action) { perform($0, b) }.appLockCover()
        }
        .sheet(item: $pasteConflict) { request in
            PasteConflictSheet(request: request) { choice in
                pasteConflict = nil
                if let choice { request.resolve(choice) }
            }
            .appLockCover()
        }
        .sheet(item: $syncEditor) { req in
            SyncProfileEditorView(profile: req.profile, isNew: req.isNew, openTerminal: { t in
                openTerminalForTarget(t)
            }) { saved in
                model.saveSyncProfile(saved)
            }
            .appLockCover()
        }
        .sheet(item: $syncReview) { req in
            SyncReviewSheet(profile: req.profile, run: req.run, openTerminal: { t in
                openTerminalForTarget(t)
            })
            .appLockCover()
        }
        .alert(newFolderDirectory.flatMap { $0 != b.directory ? "New Folder in \((($0) as NSString).lastPathComponent)" : nil } ?? "New Folder",
               isPresented: $showNewFolder) {
            TextField("Name", text: $newFolderName)
            Button("Create") {
                let dir = newFolderDirectory ?? b.directory
                let name = newFolderName
                newFolderName = ""
                newFolderDirectory = nil
                createRemoteItem(named: name, folder: true, in: b, directory: dir)
            }
            .disabled(newFolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { newFolderDirectory = nil }
        }
        .alert(newFileDirectory.flatMap { $0 != b.directory ? "New File in \((($0) as NSString).lastPathComponent)" : nil } ?? "New File",
               isPresented: $showNewFile) {
            TextField("Name", text: $newFileName)
            Button("Create") {
                let dir = newFileDirectory ?? b.directory
                let name = newFileName
                newFileName = ""
                newFileDirectory = nil
                createRemoteItem(named: name, folder: false, in: b, directory: dir)
            }
            .disabled(newFileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { newFileDirectory = nil }
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                if let f = renaming {
                    let dest = (f.path as NSString).deletingLastPathComponent + "/" + renameText
                    Task {
                        do { try await b.fs.rename(f.path, to: dest) } catch { show("Could not rename \"\(f.name)\": \(error.localizedDescription)", isError: true) }
                        await b.load(b.directory, pushHistory: false)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete \(deleting.count == 1 ? "\"\(deleting[0].name)\"" : "\(deleting.count) items")?",
                            isPresented: Binding(get: { !deleting.isEmpty }, set: { if !$0 { deleting = [] } })) {
            Button("Delete", role: .destructive) {
                let items = deleting
                Task {
                    do {
                        try await b.fs.delete(items.map(\.path))
                    } catch {
                        b.error = error.localizedDescription
                    }
                    await b.load(b.directory, pushHistory: false)
                }
            }
        } message: {
            Text("This permanently deletes the item on the server. It cannot be undone.")
        }
        .alert("Edit \"\(pendingLargeEdit?.file.name ?? "")\" (\(pendingLargeEdit?.file.size.byteString ?? ""))?",
               isPresented: Binding(get: { pendingLargeEdit != nil }, set: { if !$0 { pendingLargeEdit = nil } })) {
            Button("Edit Anyway") {
                if let req = pendingLargeEdit {
                    pendingLargeEdit = nil
                    model.remoteEdits.start(req.file, on: target, application: req.app)
                }
            }
            Button("Cancel", role: .cancel) { pendingLargeEdit = nil }
        } message: {
            Text("This is a large file. Every save in the editor uploads the entire file back to the server, which also needs free space for a temporary copy beside it.")
        }
    }

    private func toolbar(_ b: FileBrowserModel) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 4) {
                NavButton(symbol: "chevron.left", help: "Back (⌘[ or the mouse's back button)", enabled: !b.history.isEmpty) {
                    Task { await b.back() }
                }
                NavButton(symbol: "chevron.right", help: "Forward (⌘])", enabled: !b.forwardHistory.isEmpty) {
                    Task { await b.forward() }
                }
                NavButton(symbol: "arrow.up", help: "Enclosing folder (⌘↑)", enabled: b.directory != "/") {
                    Task { await b.load(b.parent) }
                }
                NavButton(symbol: "house", help: "Home folder", enabled: true) { Task { await b.load(nil) } }
                TextField("Path", text: $pathText)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospaced())
                    .controlSize(.large)
                    .onSubmit { Task { await b.load(pathText) } }
                NavButton(symbol: "arrow.clockwise", help: "Refresh", enabled: true) { Task { await b.reload() } }
                if !model.remoteEdits.sessions.isEmpty { RemoteEditsMenu() }
                if let openTerminal {
                    NavButton(symbol: "apple.terminal", help: "Open Terminal Here", enabled: true) { openTerminal(b.directory) }
                }
                Menu {
                    Button("Upload Files…") { pickUpload(b) }
                    Button("New Folder…") { newFolderName = ""; newFolderDirectory = b.directory; showNewFolder = true }
                    Button("New File…") { newFileName = ""; newFileDirectory = b.directory; showNewFile = true }
                    Divider()
                    Button("Configure Directory Sync…") { configureSync(for: b.directory) }
                        .disabled(b.directory.isEmpty)
                    Divider()
                    Toggle("Show Hidden Files", isOn: Binding(get: { b.showHidden }, set: { v in b.showHidden = v }))
                    Toggle("Expand Folders Inline", isOn: Binding(
                        get: { model.settings.inlineFolderTree },
                        set: { model.settingsStore.settings.inlineFolderTree = $0 }
                    ))
                    if !standalone {
                        Divider()
                        OpenFilesWindowButton(target: target, path: b.directory)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: 15)).frame(width: 30, height: 28)
                }
                .menuIndicator(.hidden)
                .fixedSize()
            }
            .buttonStyle(.borderless)
            // Click any part of the path to go there.
            HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(Array(b.pathComponents.enumerated()), id: \.offset) { i, c in
                        if i > 0 { Image(systemName: "chevron.compact.right").font(.caption).foregroundStyle(.tertiary) }
                        Button { Task { await b.load(c.path) } } label: {
                            Text(c.name)
                                .font(.callout)
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(RoundedRectangle(cornerRadius: 5).fill(i == b.pathComponents.count - 1 ? Color.accentColor.opacity(0.15) : .clear))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            searchField(b)
            }
            searchStatus(b)
            if b.loading, !b.files.isEmpty {
                Text("Opening \(b.pendingPath ?? "home folder")…")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if b.refreshing {
                Text("Showing cached listing — refreshing…")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error = b.error {
                HStack(spacing: 8) {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.red)
                    if b.missingFolder != nil {
                        Button("Open Nearest Folder") { Task { await b.openNearest() } }
                            .controlSize(.small)
                    }
                    Spacer(minLength: 0)
                }
            } else if let moved = b.moved {
                Label("\u{2018}\(moved.from)\u{2019} no longer exists \u{2014} showing \u{2018}\(moved.to)\u{2019}", systemImage: "folder.badge.questionmark")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(8)
        .onChange(of: b.directory) { _, d in pathText = d }
    }

    /// The Name column: when inline folder tree is enabled, shows indentation and a quiet disclosure
    /// mark (`?` until listed once, then a chevron); otherwise stays a clean flat row.
    @ViewBuilder
    private func nameCell(_ f: RemoteFile, in b: FileBrowserModel) -> some View {
        let showTree = b.treeAvailable
        let level = showTree ? b.depth(of: f) : 0
        let disclosure = showTree ? b.disclosure(of: f) : FileTreeOutline.Disclosure.none
        let isDropFolder = f.isDirectory && dropTargetPath == f.path && dropTargetPath != b.directory
        HStack(spacing: 6) {
            if showTree {
                if level > 0 { Color.clear.frame(width: CGFloat(level) * 16, height: 1) }
                Group {
                    if f.isDirectory {
                        switch disclosure {
                        case .loading:
                            ProgressView().controlSize(.mini)
                        case .open:
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                        case .closed:
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                        case .unknown:
                            Text("?")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.tertiary)
                        case .none:
                            Color.clear
                        }
                    } else {
                        Color.clear
                    }
                }
                .frame(width: 14, height: 16)
            }
            Image(nsImage: icon(for: f)).resizable().frame(width: 22, height: 22)
            Text(f.name).lineLimit(1).foregroundStyle(f.isHidden ? .secondary : .primary)
            if f.kind == .symlink { Image(systemName: "arrow.turn.up.right").font(.caption2).foregroundStyle(.secondary) }
            if let s = b.search, let place = Self.place(of: f, below: s.folder) {
                Text(place).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    .help(f.path)
            }
        }
        .padding(.horizontal, isDropFolder ? 4 : 0)
        .padding(.vertical, isDropFolder ? 2 : 0)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(isDropFolder ? Color.accentColor.opacity(0.18) : .clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(isDropFolder ? Color.accentColor : .clear, lineWidth: 1.5)
        )
    }

    /// Destination folder for context-menu actions (Paste, Move, New Folder, New File, Upload): a
    /// single right-clicked folder row, the enclosing expanded subfolder of nested items, or the
    /// root folder.
    private func contextDirectory(for items: [RemoteFile], in b: FileBrowserModel) -> String {
        if items.count == 1, let f = items.first, f.isDirectory { return f.path }
        if !items.isEmpty, items.allSatisfy({ b.depth(of: $0) > 0 }) {
            let parents = Set(items.map { ($0.path as NSString).deletingLastPathComponent })
            if parents.count == 1, let parent = parents.first, !parent.isEmpty { return parent }
        }
        return b.directory
    }

    private func table(_ b: FileBrowserModel) -> some View {
        Table(of: RemoteFile.self, selection: Binding(get: { b.selection }, set: { b.selection = $0 })) {
            TableColumn("Name") { (f: RemoteFile) in
                nameCell(f, in: b)
            }
            .width(min: 140, ideal: 220)
            TableColumn("Size") { (f: RemoteFile) in
                Text(f.isDirectory ? "—" : f.size.byteString).monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 50, ideal: 70)
            TableColumn("Modified") { (f: RemoteFile) in
                Text(f.modified, format: .dateTime.year().month(.abbreviated).day().hour().minute())
                    .foregroundStyle(.secondary)
            }
            .width(min: 90, ideal: 130)
            // Owner and permissions join once the list is wide enough to show them without scrolling;
            // narrower, they stay in the details shown for the selection.
            if width >= 600 {
                TableColumn("Owner") { (f: RemoteFile) in
                    Text(f.owner == "-" || f.owner.isEmpty ? "—" : (f.group.isEmpty || f.group == "-" || f.group == f.owner ? f.owner : "\(f.owner):\(f.group)"))
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                .width(min: 60, ideal: 110)
                TableColumn("Permissions") { (f: RemoteFile) in
                    Text(f.permissionString).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                .width(min: 70, ideal: 90)
            }
        } rows: {
            ForEach(b.rows) { f in
                TableRow(f).itemProvider { dragProvider(for: f) }
            }
        }
        .environment(\.defaultMinListRowHeight, 30)
        .contextMenu(forSelectionType: RemoteFile.ID.self) { ids in
            let items = b.items(ids)
            if let openTerminal, items.count == 1, let f = items.first, f.isDirectory {
                Button("Open Terminal Here") { openTerminal(f.path) }
                Divider()
            }
            if items.count == 1, let f = items.first, !f.isDirectory {
                Button("Quick Look") { quickLook(f) }
                EditWithMenu(file: f, target: target) { file, app in
                    let alreadyOpen = model.remoteEdits.sessions.contains { $0.target.key == target.key && $0.remotePath == file.path }
                    if !alreadyOpen && file.size >= RemoteEdits.largeFileThreshold {
                        pendingLargeEdit = (file, app)
                    } else {
                        model.remoteEdits.start(file, on: target, application: app)
                    }
                }
            }
            if b.search != nil, items.count == 1, let f = items.first {
                Button("Show in Enclosing Folder") {
                    let parent = (f.path as NSString).deletingLastPathComponent
                    b.endSearch()
                    Task {
                        b.reveal([f.name], in: parent, awaitingListing: true)
                        await b.load(parent)
                    }
                }
            }
            let ctxDir = contextDirectory(for: items, in: b)
            let intoSubfolder = !ctxDir.isEmpty && ctxDir != b.directory
            let ctxName = (ctxDir as NSString).lastPathComponent
            Button(intoSubfolder ? "New Folder in \(ctxName)…" : "New Folder…") {
                newFolderName = ""
                newFolderDirectory = ctxDir
                showNewFolder = true
            }
            Button(intoSubfolder ? "New File in \(ctxName)…" : "New File…") {
                newFileName = ""
                newFileDirectory = ctxDir
                showNewFile = true
            }
            if !items.isEmpty {
                Button(items.count > 1 ? "Duplicate \(items.count) Items" : "Duplicate") { duplicate(items, b) }
                    .help("A copy beside each item, under a free name such as report-1.pdf — nothing is replaced")
            }
            Divider()
            if !items.isEmpty {
                Button(items.count > 1 ? "Copy \(items.count) Items" : "Copy") { copyItems(items) }
                    .help("Paste them in another folder here or on another server, in a terminal, or in Finder")
            }
            Button(intoSubfolder ? "Paste into \(ctxName)" : "Paste Here") { paste(into: b, directory: ctxDir) }
                .help("Files copied here or on another server, or in Finder (or an image) — asks if a name is already taken")
                .disabled(!clipboardHasFiles)
            if clipboardFromThisServer {
                Button(intoSubfolder ? "Move into \(ctxName)" : "Move Here") { paste(into: b, directory: ctxDir, move: true) }
                    .help("Moves the items copied on this server into this folder — asks if a name is already taken")
            }
            if intoSubfolder {
                Button("Upload Files to \(ctxName)…") { pickUpload(b, directory: ctxDir) }
            }
            Button("Copy Path\(items.count > 1 ? "s" : "")") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(items.map(\.path).joined(separator: "\n"), forType: .string)
            }
            Divider()
            Button(model.settings.askWhereToDownload ? "Download…" : "Download to \(model.downloadFolderName)") { download(items) }
            if !model.settings.askWhereToDownload {
                Button("Download To…") { download(items, ask: true) }
            }
            Button("Move To…") { bulk = BulkAction(kind: .move, items: items, value: b.directory) }
            Button("Copy To…") { bulk = BulkAction(kind: .copy, items: items, value: b.directory) }
            Button("Permissions…") {
                bulk = BulkAction(kind: .permissions, items: items,
                                  value: items.count == 1 ? String(items[0].permissions, radix: 8) : "644")
            }
            .disabled(PlatformCache.shared.cached(target.key)?.isWindows == true)
            Button("Compress to .tar.gz") { compress(items, b) }
            if items.count == 1, let f = items.first, f.isDirectory {
                Button("Configure Directory Sync…") { configureSync(for: f.path) }
            }
            if items.count == 1, let f = items.first {
                Button("Rename…") { renameText = f.name; renaming = f }
            }
            Divider()
            Button(items.count > 1 ? "Delete \(items.count) Items…" : "Delete…", role: .destructive) { deleting = items }
        }
        .overlay {
            if b.loading && b.files.isEmpty {
                ProgressView()
            } else if let dropDir = dropTargetPath, dropDir == b.directory {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .background(Color.accentColor.opacity(0.08))
                    .overlay {
                        Label("Drop into \((dropDir as NSString).lastPathComponent)", systemImage: "arrow.up.doc")
                            .font(.headline).padding().glassBackground()
                    }
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottom) {
            if let dropDir = dropTargetPath, dropDir != b.directory {
                GlassPill {
                    Label("Drop into \((dropDir as NSString).lastPathComponent)", systemImage: "folder.badge.plus")
                        .font(.callout.weight(.medium))
                }
                .padding(.bottom, 12)
                .allowsHitTesting(false)
            }
        }
        // Files from Finder are uploaded; rows dragged from a file manager on this server (this
        // window, another tab or window) are moved into another folder, and rows from another
        // server come through this Mac as a copy — nothing is downloaded for a drag that ends in the
        // folder it began in. Dropping onto any folder row (expanded or collapsed) or onto an item
        // inside an expanded subfolder targets that subfolder directly.
        .onDrop(of: [.tetherRemoteFiles, .fileURL], delegate: FileBrowserDropDelegate(
            resolveDestination: {
                guard !b.directory.isEmpty else { return nil }
                let row = tableController.rowIndexAtMouse()
                let hovered = row.flatMap { b.rows.indices.contains($0) ? b.rows[$0] : nil }
                let depth = hovered.map { b.depth(of: $0) } ?? 0
                return FileTreeOutline.dropDestination(for: hovered, rootDirectory: b.directory, depth: depth)
            },
            onTargetChange: { dropTargetPath = $0 },
            onDrop: { providers, dir in drop(providers, into: b, directory: dir) }
        ))
        // ⌘C / ⌘V (and Edit ▸ Copy / Paste) while the file list has focus; text fields (the path,
        // a rename) keep their own copy and paste.
        .onCopyCommand {
            let items = b.items(b.selection)
            guard !items.isEmpty else { return [] }
            copyItems(items)
            // What SwiftUI writes then replaces the pasteboard: the clip again, with its paths as text.
            let clip = RemoteClip(items, from: target)
            let provider = NSItemProvider(object: clip.text as NSString)
            if let data = RemoteClipboard.encode(clip) {
                provider.registerDataRepresentation(forTypeIdentifier: RemoteClipboard.typeIdentifier, visibility: .all) { done in
                    done(data, nil)
                    return nil
                }
            }
            return [provider]
        }
        .onPasteCommand(of: [.fileURL, .png, .tiff, .utf8PlainText]) { _ in   // a remote clip always has its paths as text
            paste(into: b)
        }
        // The keys themselves (Edit ▸ Copy / Paste come through the commands above).
        .background(FileListKeys(copy: {
            let items = b.items(b.selection)
            if items.isEmpty { NSSound.beep() } else { copyItems(items) }
        }, paste: { paste(into: b) },
           rowClicked: b.treeAvailable ? { row in
               guard b.rows.indices.contains(row) else { return }
               b.toggleFolder(b.rows[row])
           } : nil,
           rowOpened: { row in
               guard b.rows.indices.contains(row) else { return }
               let f = b.rows[row]
               if f.isDirectory || f.kind == .symlink {
                   b.cancelFolderLoad(f.path)
                   Task { await b.load(f.path) }
               } else {
                   quickLook(f)
               }
           },
           duplicate: {
               let items = b.items(b.selection)
               if items.isEmpty { NSSound.beep() } else { duplicate(items, b) }
           },
           newFolder: { newFolderName = ""; newFolderDirectory = b.directory; showNewFolder = true },
           newFile: { newFileName = ""; newFileDirectory = b.directory; showNewFile = true },
           find: { findHost.focusSearch() }, standalone: standalone, controller: tableController))
        .onChange(of: b.scrollRequest) { _, req in
            guard let req else { return }
            tableController.scroll(to: req.firstIndex, range: req.indexRange,
                                   expectedCount: req.expectedCount, focus: req.focusTable)
        }
        // A folder that could not be opened in the tree (permissions, deleted meanwhile).
        .onChange(of: b.treeError) { _, message in
            guard let message else { return }
            show(message, isError: true)
            b.clearTreeError()
        }
        .onKeyPress(.delete) {
            let items = b.items(b.selection)
            if !items.isEmpty { deleting = items }
            return .handled
        }
        // Finder keys: ↩ or ⌘↓ opens, ⌘↑ goes to the parent, ⌘[ / ⌘] go back and forward,
        // → / ← expand or collapse inline folders when tree mode is enabled.
        .onKeyPress(keys: [.return, .downArrow, .upArrow, .rightArrow, .leftArrow, "[", "]"]) { press in
            switch (press.key, press.modifiers) {
            case (.return, []), (.downArrow, .command):
                guard let f = b.items(b.selection).first else { return .ignored }
                if f.isDirectory || f.kind == .symlink {
                    b.cancelFolderLoad(f.path)
                    Task { await b.load(f.path) }
                } else {
                    quickLook(f)
                }
            case (.rightArrow, []):
                guard b.treeAvailable, b.selection.count == 1, let f = b.items(b.selection).first, f.isDirectory else { return .ignored }
                b.expandFolder(f)
            case (.leftArrow, []):
                guard b.treeAvailable, b.selection.count == 1, let f = b.items(b.selection).first else { return .ignored }
                if f.isDirectory, b.expandedFolders.contains(f.path) {
                    b.collapseFolder(f)
                } else if b.selectParent(of: f) {
                    return .handled
                } else {
                    return .ignored
                }
            case (.upArrow, .command): Task { await b.load(b.parent) }
            case ("[", .command): Task { await b.back() }
            case ("]", .command): Task { await b.forward() }
            default: return .ignored
            }
            return .handled
        }
        // The mouse's side buttons go back and forward, as in Finder.
        .background(MouseNavigationButtons(back: { Task { await b.back() } }, forward: { Task { await b.forward() } }))
        .onKeyPress(.space) {
            if let f = b.items(b.selection).first, !f.isDirectory { quickLook(f) }
            return .handled
        }
    }

    /// The search field: filters the folder as you type; ↩ searches the folders below it too.
    private func searchField(_ b: FileBrowserModel) -> some View {
        HStack(spacing: 4) {
            Menu {
                Picker("Search For", selection: Binding(get: { b.searchMode }, set: { b.searchMode = $0 })) {
                    ForEach(FileSearchQuery.Mode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                Divider()
                Toggle("Include Hidden Files", isOn: Binding(get: { b.showHidden }, set: { b.showHidden = $0 }))
            } label: {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            }
            .menuIndicator(.hidden)
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("What to search for: names containing the text, names matching a pattern (*.log), or files containing the text")
            TextField(searchPrompt(b.searchMode), text: Binding(get: { b.filterText }, set: { b.filterText = $0 }))
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onSubmit { b.runSearch() }
                .onExitCommand {
                    b.endSearch()
                    searchFocused = false
                }
                .help("Typing filters this folder; ↩ searches the folders below it too (on the server). Esc ends the search.")
            if !b.filterText.isEmpty || b.search != nil {
                Button { b.endSearch() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
                    .help("End the search")
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 24)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
        .background(FileBrowserFindAnchor(host: findHost, role: .searchField, standalone: standalone, onFocus: { searchFocused = true }))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
        .frame(width: standalone ? 260 : 200)
    }

    private func searchPrompt(_ mode: FileSearchQuery.Mode) -> String {
        switch mode {
        case .name: "Search names"
        case .pattern: "Pattern, e.g. *.log"
        case .content: "Text in files"
        }
    }

    /// What the search is doing or found, below the path.
    @ViewBuilder
    private func searchStatus(_ b: FileBrowserModel) -> some View {
        let folder = (b.directory as NSString).lastPathComponent.isEmpty ? b.directory : (b.directory as NSString).lastPathComponent
        if let s = b.search {
            HStack(spacing: 8) {
                if s.running {
                    ProgressView().controlSize(.small)
                    Text("Searching \(folder) and the folders below it for “\(s.query.text)”…")
                        .lineLimit(1).truncationMode(.middle)
                    Button("Stop") { b.stopSearch() }.controlSize(.small)
                } else if let error = s.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).lineLimit(2)
                } else {
                    let n = s.results.count
                    Text(n == 0 ? "Nothing found in \(folder) or below for “\(s.query.text)”"
                         : s.truncated ? "More than \(n.formatted()) found — the first \(n.formatted()) are shown; narrow the search"
                         : "\(n.formatted()) found in \(folder) and below" + (s.stopped ? " before the search was stopped" : ""))
                        .lineLimit(1).truncationMode(.middle)
                    if s.stopped && n == 0 { Text("(stopped)").foregroundStyle(.secondary) }
                }
                Spacer(minLength: 0)
                Button("Done") { b.endSearch() }.controlSize(.small)
                    .help("Back to the folder's contents (Esc in the search field)")
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if !b.filterText.trimmingCharacters(in: .whitespaces).isEmpty {
            Text(b.searchMode == .content ? "Press ↩ to search the files in \(folder) and the folders below it"
                 : "Showing matches in \(folder) — press ↩ to search the folders below it too")
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Where a search result lies below the folder searched ("in logs/2024"); nil right in it.
    static func place(of f: RemoteFile, below folder: String) -> String? {
        let parent = (f.path as NSString).deletingLastPathComponent
        let base = folder.hasSuffix("/") ? folder : folder + "/"
        guard parent.hasPrefix(base) else { return nil }
        return "in " + parent.dropFirst(base.count)
    }

    @MainActor private static let folderIcon: NSImage = NSWorkspace.shared.icon(for: .folder)
    @MainActor private static var extensionIconCache: [String: NSImage] = [:]

    private func icon(for f: RemoteFile) -> NSImage {
        if f.isDirectory { return Self.folderIcon }
        let ext = f.fileExtension.lowercased()
        if let cached = Self.extensionIconCache[ext] { return cached }
        let type = UTType(filenameExtension: ext) ?? .data
        let image = NSWorkspace.shared.icon(for: type)
        if Self.extensionIconCache.count > 256 { Self.extensionIconCache.removeAll() }
        Self.extensionIconCache[ext] = image
        return image
    }

    /// Lets the user drag remote files to Finder: they are downloaded when dropped. SwiftUI asks
    /// for one provider per dragged row; the rows dragged together share one `DragDownloadSession`,
    /// so the first item the drop asks for downloads them all together — many files as one packed
    /// stream, one row in Transfers — and each item is handed over once that download has ended
    /// (or fails then, when cancelled: nothing reaches the drop target).
    private func dragProvider(for f: RemoteFile) -> NSItemProvider {
        let provider = NSItemProvider()
        // The name as it is: a file is offered as plain data, not as the type its extension maps to
        // (macOS names the copy after that type's own extension: `go.mod` arrived as `go.mod.mod`,
        // a type the extension `mod` happens to belong to). A name starting with a dot is not
        // suggested at all (macOS turns `.env` into `_env`): the file's own name is used then.
        provider.suggestedName = f.name.hasPrefix(".") ? nil : f.name
        let type = f.isDirectory ? UTType.folder : UTType.data
        let session = dragSession(for: f)
        let path = f.path
        // Which server and paths, for a drop inside Tether (registered first: preferred there). It
        // costs nothing; only a drop that asks for the file itself downloads.
        if let data = DragSessions.clips[ObjectIdentifier(session)] {
            provider.registerDataRepresentation(forTypeIdentifier: RemoteClipboard.typeIdentifier, visibility: .all) { done in
                done(data, nil)
                return nil
            }
        }
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { completion in
            Task { @MainActor in
                session.request(path) { url, error in completion(url, false, error) }
            }
            return nil
        }
        return provider
    }

    /// The session of the drag `f` is part of: the selected rows when `f` is one of them (made once
    /// for the whole drag), otherwise `f` alone.
    private func dragSession(for f: RemoteFile) -> DragDownloadSession {
        let b = browser
        let dragged = b.flatMap { b in b.selection.contains(f.id) ? b.items(b.selection) : nil } ?? [f]
        // A row dragged without being selected gets selected, as in Finder (with ⌘: added). A click
        // that moves a pixel starts a drag; without this it selected nothing.
        if let b, !b.selection.contains(f.id) {
            let adding = NSEvent.modifierFlags.contains(.command)
            DispatchQueue.main.async {
                guard b.rows.contains(where: { $0.id == f.id }) else { return }
                if adding { b.selection.insert(f.id) } else { b.selection = [f.id] }
            }
        }
        let paths = dragged.map(\.path)
        if let current = DragSessions.current, current.matches(paths) { return current }
        let model = self.model
        let target = self.target
        let session = DragDownloadSession(paths: paths) { done in
            // Into a folder of its own; the drop target copies each item from there.
            let dir = AppPaths.previewDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            model.downloadRemoteItems(dragged, from: target, to: dir) { outcome in
                guard let outcome else { done(([:], "The download was cancelled.")); return }
                done((outcome.arrived, outcome.message))
            }
        }
        DragSessions.current = session
        // The whole drag's server and paths, once for all its rows.
        DragSessions.clips = [ObjectIdentifier(session): RemoteClipboard.encode(RemoteClip(dragged, from: target))].compactMapValues { $0 }
        return session
    }

    private func download(_ items: [RemoteFile], ask: Bool = false) {
        guard let folder = model.downloadFolder(ask: ask) else { return }
        show("Downloading \(items.count) item(s) to \(folder.lastPathComponent)…")
        downloadItems(items, to: folder) { urls, failed in
            if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
            if failed > 0 { show("\(failed) item(s) could not be downloaded — see Transfers", isError: true) }
        }
    }

    private func downloadItems(_ items: [RemoteFile], to local: URL, completion: @escaping ([URL], Int) -> Void) {
        model.downloadRemote(items, from: target, to: local, completion: completion)
    }

    private func quickLook(_ f: RemoteFile) {
        let dir = AppPaths.previewDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(f.name)
        model.transfers.download(f.path, to: dest, target: target) { item in
            if item.state == .completed { previewURL = dest }
        }
    }

    private func pickUpload(_ b: FileBrowserModel, directory: String? = nil) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        guard panel.runModal() == .OK else { return }
        perform(.upload(panel.urls), into: b, directory: directory)
    }

    // MARK: Uploads, clipboard and bulk actions

    private var clipboardHasFiles: Bool {
        let pb = NSPasteboard.general
        return model.pastedRemoteClip != nil || !PasteboardFiles.fileURLs(on: pb).isEmpty || PasteboardFiles.hasImageOnly(pb)
    }

    private var clipboardFromThisServer: Bool {
        model.pastedRemoteClip?.targetKey == target.key
    }

    /// Uploads into the current folder: names that are taken get a suffix (Rename), or — after
    /// Overwrite — the new copy is uploaded beside them and put in place once it has all arrived.
    /// Many files travel as one packed stream (see Settings ▸ Transfers).
    /// - Parameters:
    ///   - from: the server the files were copied on (a paste through this Mac), for the notices.
    ///   - missing: items of that paste that could not be downloaded (said with the outcome).
    ///   - skipped: items left out because their names were already there (Skip).
    ///   - choice: what you chose when names were taken; `.rename` when nothing was.
    ///   - replaced: how many existing items Overwrite replaces (for the notices).
    ///   - after: runs once when the upload has ended or will not happen.
    private func uploadSafely(_ urls: [URL], into b: FileBrowserModel, directory: String? = nil, from: String? = nil,
                              missing: Int = 0, skipped: Int = 0, choice: PasteConflictChoice = .rename, replaced: Int = 0,
                              after: (() -> Void)? = nil) {
        guard !urls.isEmpty else { after?(); return }
        let dir = directory ?? b.directory
        let fs = b.fs
        let transfers = model.transfers
        // Checking names and counting a large folder can take a while: shown above the list
        // ("Counting files… 12,345 files, 3.2 GB so far") and cancellable.
        let prep = transfers.beginPreparation(.upload, target: target,
                                              title: "Upload \(urls.count) item\(urls.count == 1 ? "" : "s") to \((dir as NSString).lastPathComponent)")
        Task {
            defer { transfers.endPreparation(prep) }
            do {
                let wanted = urls.map(\.lastPathComponent)
                guard let names = try await transfers.untilCancelled(prep, step: .checkingNames(urls.count), {
                    try await fs.uniqueNames(in: dir, for: wanted)
                }), let size = await transfers.measureLocal(urls, in: prep) else {
                    show("Upload cancelled — nothing was sent")
                    after?()
                    return
                }
                var reported = false
                let renamed = zip(urls, names).filter { $0.0.lastPathComponent != $0.1 }.count
                let made = model.transfers.uploadGroup(urls, names: names, to: dir, target: target,
                                                       fileCount: size.files, totalBytes: size.bytes) { items in
                    if !reported { reported = true; after?() }
                    let folder = (dir as NSString).lastPathComponent
                    let notAll = missing > 0 ? " — \(missing) of \(urls.count + missing) could not be downloaded from \(from ?? "the server")" : ""
                    let left = skipped > 0 ? " — \(skipped) left as \(skipped == 1 ? "it was" : "they were")" : ""
                    let arrived = FileBrowserReveal.arrivedNames(from: items, fallback: names)
                    let n = "\(urls.count) item\(urls.count == 1 ? "" : "s")"
                    let done = from.map { "Pasted \(n) from \($0) into \(folder)" } ?? "Uploaded \(n) to \(folder)"
                    let reveal: ([String]) -> Void = { shown in
                        FileBrowserModel.invalidate(target)
                        Task {
                            await b.refreshAfterMutation(in: dir, reveal: shown)
                        }
                    }
                    if items.allSatisfy({ $0.state == .completed }) {
                        if choice == .overwrite {
                            // The old items stay until every copy is complete: one swap each.
                            Task {
                                do {
                                    // A repeated name keeps the free name it was uploaded to.
                                    var final = wanted
                                    var seen = Set<String>()
                                    for i in final.indices where !seen.insert(final[i]).inserted { final[i] = arrived[i] }
                                    let pairs = zip(arrived, final).filter { $0 != $1 }
                                    if !pairs.isEmpty {
                                        try await fs.replace(pairs.map(\.0), with: pairs.map(\.1), in: dir)
                                    }
                                    show(done + (pairs.isEmpty ? "" : " — \(pairs.count) replaced") + notAll + left,
                                         isError: missing > 0, ended: true)
                                    reveal(final)
                                } catch {
                                    show("The items arrived but could not replace the existing ones — they are under the free names shown: \(error.localizedDescription)",
                                         isError: true, ended: true)
                                    reveal(arrived)
                                }
                            }
                        } else {
                            show(done + (renamed > 0 ? " — \(renamed) under a new name, nothing replaced" : "") + notAll + left,
                                 isError: missing > 0, ended: true)
                            reveal(arrived)
                        }
                    } else {
                        reveal(arrived)
                        if items.contains(where: { if case .failed = $0.state { return true } else { return false } }) {
                            show("Not everything arrived in \(folder) — see Transfers\(notAll)\(left)", isError: true, ended: true)
                        } else {
                            show("Cancelled — what had not arrived in \(folder) yet was not sent\(notAll)\(left)", isError: true)
                        }
                    }
                }
                let how = made.first?.method == .archive ? " as one stream" : ""
                show(choice == .overwrite && replaced > 0
                     ? "Uploading \(size.files.formatted()) file(s)\(how) — the existing ones are replaced once everything has arrived"
                     : renamed > 0 ? "Uploading \(size.files.formatted()) file(s)\(how) — \(renamed) renamed to avoid overwriting"
                                   : "Uploading \(size.files.formatted()) file(s)\(how) to \((dir as NSString).lastPathComponent)", busy: true)
            } catch {
                show(error.localizedDescription, isError: true)
                after?()
            }
        }
    }

    /// ⌘C: the items go on the clipboard (see `ClipboardCopy`).
    private func copyItems(_ items: [RemoteFile]) {
        let what = "\(items.count) item\(items.count == 1 ? "" : "s")"
        show("Copied \(what) — paste here, on another server or in a terminal; downloading for Finder…", busy: true)
        let shown = notice?.id
        model.copyRemoteFiles(items, from: target) { urls in
            // Something else was copied meanwhile: the spinner goes, nothing more is said.
            guard ClipboardCopy.current?.isOnPasteboard == true else {
                if notice?.id == shown { withAnimation(.snappy) { notice = nil } }
                return
            }
            if let urls {
                show(urls.count == items.count ? "\(what) ready to paste in Finder (⌘V)"
                     : "\(urls.count) of \(items.count) items ready to paste in Finder (⌘V) — the others could not be downloaded",
                     isError: urls.count != items.count)
            }
            else { show("\(what) could not be downloaded for Finder — see Transfers", isError: true) }
        }
    }

    /// New Folder (⇧⌘N) and New File (⌥⌘N): one empty item in the folder shown (or a chosen
    /// subfolder), under the name you typed. A name that is taken is refused — creating never
    /// replaces anything.
    private func createRemoteItem(named typed: String, folder: Bool, in b: FileBrowserModel, directory: String? = nil) {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let what = folder ? "folder" : "file"
        let dir = directory ?? b.directory
        guard !name.isEmpty, !dir.isEmpty else { return }
        // On Windows a backslash and a colon are path syntax too (and control characters break any
        // listing): such a name is refused rather than written somewhere else.
        let windows = PlatformCache.shared.cached(target.key)?.isWindows == true
        let invalid = name.contains("/") || name.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
            || (windows && (name.contains("\\") || name.contains(":")))
        guard name != ".", name != "..", !invalid else {
            show("\u{201C}\(name)\u{201D} cannot be the name of a \(what) here.", isError: true)
            return
        }
        let path = dir + (dir.hasSuffix("/") ? "" : "/") + name
        show("Creating the \(what) \u{201C}\(name)\u{201D}…", busy: true)
        Task {
            do {
                // Checked first for a clear answer (the server refuses too, in case it appeared meanwhile).
                guard try await b.fs.existingNames([name], in: dir).isEmpty else {
                    show("\u{201C}\(name)\u{201D} is already in \((dir as NSString).lastPathComponent) — nothing was created.",
                         isError: true, ended: true)
                    return
                }
                if folder { try await b.fs.makeDirectory(path) } else { try await b.fs.createFile(path) }
                show("Created the \(what) \u{201C}\(name)\u{201D}", ended: true)
                FileBrowserModel.invalidate(target)
                await b.refreshAfterMutation(in: dir, reveal: [name])
            } catch {
                show("Could not create the \(what) \u{201C}\(name)\u{201D}: \(error.localizedDescription)",
                     isError: true, ended: true)
            }
        }
    }

    /// Duplicate (⌘D): a copy of each selected item beside it, under the next free name
    /// (`report-1.pdf`). Nothing is replaced, as when pasting into the folder the items came from.
    private func duplicate(_ items: [RemoteFile], _ b: FileBrowserModel) {
        guard !items.isEmpty else { return }
        let what = "\(items.count) item\(items.count == 1 ? "" : "s")"
        show("Duplicating \(what)…", busy: true)
        Task {
            do {
                var made: [String] = []
                // Rows shown by a search can be in different folders: each copy goes beside its item.
                let groups = Dictionary(grouping: items) { ($0.path as NSString).deletingLastPathComponent }
                for (dir, group) in groups.sorted(by: { $0.key < $1.key }) {
                    let names = try await b.fs.copyWithFreeNames(group.map(\.path), to: dir)
                    if Self.plainPath(dir) == Self.plainPath(b.directory) { made += names }
                }
                show("Duplicated \(what) — nothing was replaced", ended: true)
                FileBrowserModel.invalidate(target)
                if !made.isEmpty {
                    b.reveal(made, in: b.directory, awaitingListing: true)
                }
                await b.reload(force: true)
            } catch {
                show("Could not duplicate \(what): \(error.localizedDescription)", isError: true, ended: true)
            }
        }
    }

    /// ⌘V into the folder shown (or a chosen subfolder): files copied on this server are copied
    /// (or moved) there on the server; from another server they come through this Mac (the temporary
    /// copy is removed afterwards); files from Finder or an image are uploaded. A name that is taken
    /// there is asked about first (Overwrite, Skip or Rename); otherwise nothing is replaced.
    private func paste(into b: FileBrowserModel, directory: String? = nil, move: Bool = false) {
        let pb = NSPasteboard.general
        let clip = model.pastedRemoteClip
        let local = clip == nil ? (PasteboardFiles.filesToPaste(from: pb) ?? []) : []
        perform(FilePaste.decide(clip: clip, localFiles: local, into: target), into: b, directory: directory, move: move)
    }

    /// A drop on the list (or on a subfolder row): rows dragged from a file manager (Tether's own
    /// type, read before any file is asked for, so nothing is downloaded for it) are moved when
    /// they are on this server, otherwise uploaded; files from Finder are uploaded.
    private func drop(_ providers: [NSItemProvider], into b: FileBrowserModel, directory: String? = nil) -> Bool {
        let directory = directory ?? b.directory
        guard !directory.isEmpty else { return false }
        let remote = providers.filter { $0.hasItemConformingToTypeIdentifier(RemoteClipboard.typeIdentifier) }
        guard remote.isEmpty else {
            let group = DispatchGroup()
            let lock = NSLock()
            var clips: [Int: RemoteClip] = [:]
            for (i, provider) in remote.enumerated() {
                group.enter()
                _ = provider.loadDataRepresentation(forTypeIdentifier: RemoteClipboard.typeIdentifier) { data, _ in
                    if let clip = data.flatMap(RemoteClipboard.decode) { lock.withLock { clips[i] = clip } }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                guard let clip = RemoteClipboard.merge(clips.sorted { $0.key < $1.key }.map(\.value)) else { return }
                let action = FilePaste.decideDrop(clip, into: target, directory: directory)
                // Dropped back where they came from: nothing to do, and nothing to say.
                if case .droppedInPlace = action { return }
                perform(action, into: b, directory: directory)
            }
            return true
        }
        let files = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !files.isEmpty else { return false }
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [Int: URL] = [:]
        for (i, provider) in files.enumerated() {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url, url.isFileURL { lock.withLock { urls[i] = url } }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            perform(.upload(urls.sorted { $0.key < $1.key }.map(\.value)), into: b, directory: directory)
        }
        return true
    }

    private func perform(_ action: FilePaste, into b: FileBrowserModel, directory: String? = nil, move: Bool = false) {
        let dir = directory ?? b.directory
        switch action {
        case .onServer(let paths):
            serverPaste(paths, into: dir, b: b, move: move)
        case .moveOnServer(let paths):
            serverPaste(paths, into: dir, b: b, move: true)
        case .fromOtherServer(let clip):
            if move { show("Moving works within one server; from \(clip.target.displayName) the items are copied.") }
            askAboutConflicts(clip.items.map(\.name), in: dir, fs: b.fs) { choice, taken in
                let kept = choice == .skip ? clip.items.filter { !taken.contains($0.name) } : clip.items
                guard !kept.isEmpty else {
                    showLeftAsTheyWere(taken.count, move: false)
                    return
                }
                let paste = kept.count == clip.items.count ? clip : RemoteClip(target: clip.target, items: kept)
                show("Copying \(kept.count) item\(kept.count == 1 ? "" : "s") from \(clip.target.displayName) through this Mac — downloading…",
                     busy: true)
                model.localCopies(of: paste) { urls, madeHere in
                    guard let urls else {
                        show("Nothing arrived from \(clip.target.displayName), so nothing was pasted — see Transfers", isError: true, ended: true)
                        return
                    }
                    uploadSafely(urls, into: b, directory: dir, from: clip.target.displayName,
                                 missing: max(kept.count - urls.count, 0), skipped: clip.items.count - kept.count,
                                 choice: choice, replaced: taken.count,
                                 after: { AppModel.removeTemporaryCopy(madeHere) })
                }
            }
        case .upload(let urls):
            let names = urls.map(\.lastPathComponent)
            askAboutConflicts(names, in: dir, fs: b.fs) { choice, taken in
                let kept = choice == .skip ? urls.filter { !taken.contains($0.lastPathComponent) } : urls
                guard !kept.isEmpty else {
                    showLeftAsTheyWere(taken.count, move: false, uploaded: true)
                    return
                }
                uploadSafely(kept, into: b, directory: dir, skipped: urls.count - kept.count,
                             choice: choice, replaced: taken.count)
            }
        case .nothing(let why):
            show(why, isError: true)
        case .droppedInPlace:
            break
        }
    }

    /// Copies (⌘V) or moves (a drag on the same server, or *Move Here*) items already on this
    /// server. A name that is taken in `dir` is asked about first (Overwrite, Skip or Rename).
    private func serverPaste(_ paths: [String], into dir: String, b: FileBrowserModel, move: Bool) {
        // Items already in the destination folder stay where they are when moving; the others move.
        let candidates = move
            ? paths.filter { Self.plainPath(($0 as NSString).deletingLastPathComponent) != Self.plainPath(dir) }
            : paths
        guard !candidates.isEmpty else {
            show("Already in this folder.", ended: true)
            return
        }
        let names = candidates.map { ($0 as NSString).lastPathComponent }
        // A paste into the folder the items came from is a duplicate: it keeps the old behavior
        // (free names) and asks nothing — Finder too.
        let sameFolder = !move && candidates.allSatisfy {
            Self.plainPath(($0 as NSString).deletingLastPathComponent) == Self.plainPath(dir)
        }
        guard !sameFolder else {
            copyOnServer(candidates, into: dir, b: b, move: false, choice: .rename, replaced: 0, skipped: 0)
            return
        }
        askAboutConflicts(names, in: dir, fs: b.fs) { choice, taken in
            let kept = choice == .skip
                ? zip(candidates, names).filter { !taken.contains($0.1) }.map(\.0) : candidates
            guard !kept.isEmpty else {
                showLeftAsTheyWere(taken.count, move: move)
                return
            }
            copyOnServer(kept, into: dir, b: b, move: move, choice: choice,
                         replaced: taken.count, skipped: candidates.count - kept.count)
        }
    }

    /// Asks the server which of `names` are already in `dir`: none — the paste goes on as it
    /// always did (free names; there is nothing to choose). Some — you are asked once what to do
    /// with all of them (Overwrite, Skip or Rename).
    private func askAboutConflicts(_ names: [String], in dir: String, fs: RemoteFileSystem,
                                   then: @escaping (PasteConflictChoice, Set<String>) -> Void) {
        Task {
            do {
                let taken = Set(try await fs.existingNames(names, in: dir))
                guard !taken.isEmpty else { then(.rename, []); return }
                var seen = Set<String>()
                let clashes = names.filter { taken.contains($0) && seen.insert($0).inserted }
                pasteConflict = PasteConflictRequest(directory: dir, names: clashes) { choice in
                    then(choice, taken)
                }
            } catch {
                show("Could not check the names in \((dir as NSString).lastPathComponent) — nothing was pasted: \(error.localizedDescription)",
                     isError: true, ended: true)
            }
        }
    }

    /// A server path as it is written, with only a trailing slash ignored (never resolved here:
    /// `~` or `/private` mean nothing on this Mac).
    nonisolated private static func plainPath(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    /// "Pasted nothing": everything this paste would have written has that name already.
    private func showLeftAsTheyWere(_ count: Int, move: Bool, uploaded: Bool = false) {
        let noun = count == 1 ? "item" : "items"
        show("\(move ? "Moved" : uploaded ? "Uploaded" : "Pasted") nothing — the existing \(noun) \(count == 1 ? "was" : "were") left as \(count == 1 ? "it is" : "they are").",
             ended: true)
    }

    /// Copies (or moves) items on the server: under free names, or — after Overwrite — under their
    /// own names, each complete copy swapped in only at the end.
    private func copyOnServer(_ paths: [String], into dir: String, b: FileBrowserModel, move: Bool,
                              choice: PasteConflictChoice, replaced: Int, skipped: Int) {
        let fs = b.fs
        let verb = move ? "Moving" : "Copying"
        show("\(verb) \(paths.count) item\(paths.count == 1 ? "" : "s") on the server…", busy: true)
        Task {
            do {
                let names = choice == .overwrite
                    ? try await fs.copyReplacing(paths, to: dir, move: move)
                    : try await fs.copyWithFreeNames(paths, to: dir, move: move)
                let wanted = paths.map { ($0 as NSString).lastPathComponent }
                let renamed = zip(wanted, names).filter { $0 != $1 }.count
                let how = choice == .overwrite && replaced > 0
                    ? " — \(replaced) replaced"
                    : renamed > 0 ? " — \(renamed) under a new name, nothing replaced" : ""
                let left = skipped > 0 ? " — \(skipped) left as \(skipped == 1 ? "it was" : "they were")" : ""
                show("\(move ? "Moved" : "Pasted") \(names.count) item\(names.count == 1 ? "" : "s") into \((dir as NSString).lastPathComponent)"
                     + how + left, ended: true)
                FileBrowserModel.invalidate(target)
                await b.refreshAfterMutation(in: dir, reveal: names, forceRootReload: move)
            } catch {
                show(error.localizedDescription, isError: true)
            }
        }
    }

    private func compress(_ items: [RemoteFile], _ b: FileBrowserModel) {
        guard !items.isEmpty else { return }
        let parents = Set(items.map { ($0.path as NSString).deletingLastPathComponent })
        let baseDir: String
        let targets: [String]
        if parents.count == 1, let parent = parents.first, !parent.isEmpty {
            baseDir = parent
            targets = items.map(\.name)
        } else {
            baseDir = b.directory
            let prefix = baseDir.hasSuffix("/") ? baseDir : baseDir + "/"
            targets = items.map { $0.path.hasPrefix(prefix) ? String($0.path.dropFirst(prefix.count)) : $0.name }
        }
        let name = (items.count == 1 ? items[0].name : (baseDir as NSString).lastPathComponent) + ".tar.gz"
        show("Compressing \(items.count) item(s)…")
        Task {
            do {
                let path = try await b.fs.compress(targets, in: baseDir, archiveName: name)
                show("Created \((path as NSString).lastPathComponent)")
                await b.reload()
            } catch { show(error.localizedDescription, isError: true) }
        }
    }

    private func perform(_ action: BulkAction, _ b: FileBrowserModel) {
        let paths = action.items.map(\.path)
        Task {
            do {
                switch action.kind {
                case .move:
                    let skipped = try await b.fs.move(paths, to: action.value)
                    show(skipped.isEmpty ? "Moved \(paths.count) item(s)" : "Moved; skipped existing: \(skipped.joined(separator: ", "))",
                         isError: !skipped.isEmpty)
                case .copy:
                    let skipped = try await b.fs.copy(paths, to: action.value)
                    show(skipped.isEmpty ? "Copied \(paths.count) item(s)" : "Copied; skipped existing: \(skipped.joined(separator: ", "))",
                         isError: !skipped.isEmpty)
                case .permissions:
                    try await b.fs.setPermissions(paths, mode: action.value, recursive: action.recursive)
                    show("Permissions set to \(action.value)")
                }
                await b.reload()
            } catch {
                show(error.localizedDescription, isError: true)
            }
        }
    }

    /// A notice below the list. `busy`: work under way — it stays (with a spinner) until the next
    /// notice says how it ended; errors stay longer than other notices.
    /// `ended`: how a paste or upload ended — also told by a macOS notification while Tether is
    /// not in front (it may have taken minutes).
    private func show(_ text: String, isError: Bool = false, busy: Bool = false, ended: Bool = false) {
        if ended { Notifier.shared.fileWorkEnded(text, on: target.displayName, failed: isError) }
        withAnimation(.snappy) { notice = Notice(text: text, isError: isError, busy: busy) }
        let current = notice?.id
        // A busy one goes in any case after a long while (its work never reports here, e.g. when
        // this view was rebuilt meanwhile).
        DispatchQueue.main.asyncAfter(deadline: .now() + (busy ? 1800 : isError ? 10 : 6)) {
            if notice?.id == current { withAnimation(.snappy) { notice = nil } }
        }
    }

    /// Selects and scrolls to the items just pasted/dropped into `b`'s folder, as Finder does.
    private func select(_ names: [String], in b: FileBrowserModel, folder: String) {
        b.reveal(names, in: folder)
    }

    private func configureSync(for directory: String) {
        guard !directory.isEmpty else { return }
        if let existing = model.syncProfiles(for: target).first(where: { $0.path(for: target) == DirectorySyncProfile.normalizePath(directory) }) {
            syncEditor = SyncEditorSheetRequest(profile: existing, isNew: false)
            return
        }
        let defaultPeer: ConnectionTarget = model.hosts
            .compactMap(\.alias)
            .first(where: { $0 != target.key })
            .map { .alias($0) } ?? .local
        let draft = DirectorySyncProfile(
            sourceTarget: target,
            sourcePath: directory,
            destinationTarget: defaultPeer,
            destinationPath: directory
        )
        syncEditor = SyncEditorSheetRequest(profile: draft, isNew: true)
    }

    private func openTerminalForTarget(_ target: ConnectionTarget) {
        if target.key == self.target.key, let openTerminal {
            openTerminal(browser?.directory ?? "")
        } else if let state {
            state.connect(target)
        } else {
            let session = model.sessions.open(target)
            openWindow(id: "workspace", value: session.id)
        }
    }
}

/// The drag being started (its rows' providers are made one after another).
@MainActor
enum DragSessions {
    static var current: DragDownloadSession?
    /// The current drag's clip (`RemoteClipboard`'s data), by session: only the latest is kept.
    static var clips: [ObjectIdentifier: Data] = [:]
}

struct RemoteErrorBox: Error, LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

struct OpenFilesWindowButton: View {
    @Environment(\.openWindow) private var openWindow
    let target: ConnectionTarget
    var path: String?
    var body: some View {
        Button("Open in Window") { openWindow(id: "files", value: FilesRequest(target: target, path: path)) }
    }
}

/// Value for a file browser window: which host, and where to start.
struct FilesRequest: Codable, Hashable {
    var target: ConnectionTarget
    var path: String?
}

/// Live transfers for this host with speed and progress, shown at the top of the file browser.
struct TransferStatusBar: View {
    @Environment(AppModel.self) private var model
    let target: ConnectionTarget

    var body: some View {
        let active = model.transfers.items.filter { $0.target == target && ($0.state == .running || $0.state == .queued) }
        let preparing = model.transfers.preparations.filter { $0.target == target }
        if !active.isEmpty || !preparing.isEmpty {
            VStack(spacing: 6) {
                ForEach(preparing) { prep in
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(prep.title).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(prep.statusText).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                        Button { model.transfers.cancel(prep) } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.borderless)
                            .help("Cancel")
                    }
                    .font(.caption)
                }
                ForEach(active) { item in
                    HStack(spacing: 8) {
                        Image(systemName: item.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                            .foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(item.currentFile.isEmpty ? item.name : item.currentFile).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(item.state == .queued ? "Queued" : item.isStopping ? "Stopping…" : "\(item.transferred)  \(item.speed)  \(item.eta)")
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            ProgressView(value: item.progress).animation(.smooth, value: item.progress)
                        }
                        Button { model.transfers.cancel(item) } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.borderless)
                    }
                    .font(.caption)
                }
            }
            .padding(8)
            .background(.quaternary.opacity(0.4))
        }
    }
}

/// Details for the selected file(s).
struct FileDetailView: View {
    @Environment(AppModel.self) private var model
    let target: ConnectionTarget
    let files: [RemoteFile]
    let browser: FileBrowserModel
    @Binding var previewURL: URL?
    @State private var details: (description: String?, totalSize: Int64?) = (nil, nil)

    var body: some View {
        ScrollView {
            if let f = files.first, files.count == 1 {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Image(nsImage: f.isDirectory ? NSWorkspace.shared.icon(for: .folder)
                              : NSWorkspace.shared.icon(for: UTType(filenameExtension: f.fileExtension) ?? .data))
                            .resizable().frame(width: 44, height: 44)
                        VStack(alignment: .leading) {
                            Text(f.name).font(.headline).lineLimit(2).textSelection(.enabled)
                            Text(details.description ?? kindText(f)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 5) {
                        row("Size", f.isDirectory ? (details.totalSize?.byteString ?? "Calculating…") : f.size.byteString)
                        row("Modified", f.modified.formatted(date: .abbreviated, time: .standard))
                        row("Permissions", "\(f.permissionString)  (\(String(f.permissions, radix: 8)))")
                        row("Owner", "\(f.owner):\(f.group)")
                        if let link = f.linkTarget { row("Link to", link) }
                        row("Path", f.path)
                    }
                    .font(.callout)
                    HStack {
                        Button("Download") { download([f]) }.prominentGlassButtonStyle()
                        if !f.isDirectory { Button("Quick Look") { quickLook(f) }.glassButtonStyle() }
                    }
                }
                .padding(12)
                .task(id: f.id) {
                    details = (nil, nil)
                    // A moment first: moving over rows with the arrow keys asks the server nothing.
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled else { return }
                    let found = await browser.fs.details(f)
                    if !Task.isCancelled { details = found }
                }
            } else if files.count > 1 {
                VStack(spacing: 10) {
                    Image(systemName: "doc.on.doc").font(.largeTitle).foregroundStyle(.secondary)
                    Text("\(files.count) items · \(files.reduce(0) { $0 + $1.size }.byteString)")
                    Button("Download All") { download(files) }.prominentGlassButtonStyle()
                }
                .frame(maxWidth: .infinity).padding(20)
            } else {
                EmptyStateView(symbol: "doc", title: "No Selection",
                               message: "Drop files here to upload. Drag files to Finder to download.")
            }
        }
    }

    private func kindText(_ f: RemoteFile) -> String {
        switch f.kind {
        case .directory: "Folder"
        case .symlink: "Symbolic link"
        case .file: (UTType(filenameExtension: f.fileExtension)?.localizedDescription) ?? "File"
        case .other: "Special file"
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary)
            Text(v).textSelection(.enabled).lineLimit(3)
        }
    }

    /// Never replaces anything in the folder (the same safe path as the file list's Download).
    private func download(_ files: [RemoteFile]) {
        guard let folder = model.downloadFolder() else { return }
        model.downloadRemote(files, from: target, to: folder) { urls, _ in
            if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
        }
    }

    private func quickLook(_ f: RemoteFile) {
        let dir = AppPaths.previewDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(f.name)
        model.transfers.download(f.path, to: dest, target: target) { item in
            if item.state == .completed { previewURL = dest }
        }
    }
}

/// A short message over the file list.
private struct Notice: Equatable {
    let id = UUID()
    var text: String
    var isError: Bool
    var busy = false
}

/// Move / copy / chmod for one or more files.
struct BulkAction: Identifiable {
    enum Kind { case move, copy, permissions }
    let id = UUID()
    var kind: Kind
    var items: [RemoteFile]
    var value: String
    var recursive = false
}

private struct BulkActionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var action: BulkAction
    let perform: (BulkAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            Text(action.items.prefix(4).map(\.name).joined(separator: ", ") + (action.items.count > 4 ? " and \(action.items.count - 4) more" : ""))
                .font(.callout).foregroundStyle(.secondary).lineLimit(2)
            TextField(action.kind == .permissions ? "755 or u+x" : "Destination folder", text: $action.value)
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .onSubmit(run)
            if action.kind == .permissions {
                Toggle("Apply to folder contents too (-R)", isOn: $action.recursive)
            } else {
                Text("Items whose name already exists in the destination are skipped, never overwritten.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(button) { run() }.keyboardShortcut(.defaultAction).prominentGlassButtonStyle()
            }
        }
        .padding(22)
        .frame(width: 440)
    }

    private var title: String {
        let n = action.items.count
        switch action.kind {
        case .move: return "Move \(n) item\(n == 1 ? "" : "s") to…"
        case .copy: return "Copy \(n) item\(n == 1 ? "" : "s") to…"
        case .permissions: return "Permissions for \(n) item\(n == 1 ? "" : "s")"
        }
    }

    private var button: String {
        switch action.kind {
        case .move: "Move"
        case .copy: "Copy"
        case .permissions: "Apply"
        }
    }

    private func run() {
        guard !action.value.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        perform(action)
        dismiss()
    }
}

/// A large, easy-to-hit navigation button for the file manager.
private struct NavButton: View {
    let symbol: String
    let help: String
    let enabled: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .frame(width: 32, height: 28)
                .background(RoundedRectangle(cornerRadius: 6).fill(hovering && enabled ? Color.primary.opacity(0.08) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? .primary : .tertiary)
        .disabled(!enabled)
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// Calls `back` / `forward` for the mouse's side buttons (3 and 4) pressed over this view.
private struct MouseNavigationButtons: NSViewRepresentable {
    var back: () -> Void
    var forward: () -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.back = back
        view.forward = forward
    }

    final class MonitorView: NSView {
        var back: () -> Void = {}
        var forward: () -> Void = {}
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseUp) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      self.bounds.contains(self.convert(event.locationInWindow, from: nil)) else { return event }
                switch event.buttonNumber {
                case 3: self.back(); return nil
                case 4: self.forward(); return nil
                default: return event
                }
            }
        }

        // Never takes clicks itself; it only watches.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Tracks the hovered table row during drag-and-drop so drops onto a folder row (expanded or
/// collapsed) or onto items inside an expanded subfolder target that subfolder directly.
private struct FileBrowserDropDelegate: DropDelegate {
    let resolveDestination: () -> String?
    let onTargetChange: (String?) -> Void
    let onDrop: ([NSItemProvider], String) -> Bool

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.tetherRemoteFiles, .fileURL]) && resolveDestination() != nil
    }

    func dropEntered(info: DropInfo) {
        onTargetChange(resolveDestination())
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard let dest = resolveDestination() else {
            onTargetChange(nil)
            return DropProposal(operation: .forbidden)
        }
        onTargetChange(dest)
        return DropProposal(operation: .copy)
    }

    func dropExited(info: DropInfo) {
        onTargetChange(nil)
    }

    func performDrop(info: DropInfo) -> Bool {
        let dest = resolveDestination()
        onTargetChange(nil)
        guard let dest else { return false }
        let providers = info.itemProviders(for: [.tetherRemoteFiles, .fileURL])
        return onDrop(providers, dest)
    }
}

/// Scrolls the SwiftUI `Table`'s backing `NSTableView` smoothly to newly dropped/pasted items
/// and focuses the table (when appropriate) so selection highlights like Finder.
@MainActor
final class FileTableController {
    weak var keyView: FileListKeys.KeyView?
    private var pendingScroll: Task<Void, Never>?

    /// The row currently under the pointer (used for drag-and-drop subfolder targeting).
    func rowIndexAtMouse() -> Int? {
        guard let keyView, let window = keyView.window else { return nil }
        return keyView.row(atScreen: NSEvent.mouseLocation, in: window)
    }

    func scroll(to index: Int, range: ClosedRange<Int>, expectedCount: Int, focus: Bool) {
        pendingScroll?.cancel()
        pendingScroll = Task { @MainActor [weak self] in
            // SwiftUI Table flushes row updates to its backing NSTableView asynchronously.
            // Wait at least one layout pass so newly inserted rows are reflected in `numberOfRows`.
            try? await Task.sleep(for: .milliseconds(16))
            for attempt in 0..<12 {
                guard !Task.isCancelled, let self, let keyView = self.keyView,
                      let window = keyView.window,
                      let table = keyView.table(in: window) else { return }
                let ready = table.numberOfRows >= expectedCount || (attempt >= 8 && index < table.numberOfRows)
                if ready && index < table.numberOfRows {
                    Self.reveal(row: index, range: range, in: table, window: window, focus: focus)
                    return
                }
                try? await Task.sleep(for: .milliseconds(attempt < 4 ? 16 : 35))
            }
        }
    }

    private static func reveal(row: Int, range: ClosedRange<Int>, in table: NSTableView, window: NSWindow, focus: Bool) {
        guard row >= 0, row < table.numberOfRows else { return }
        if let scrollView = table.enclosingScrollView {
            let clipView = scrollView.contentView
            let visible = clipView.documentVisibleRect
            let insets = clipView.contentInsets
            let visibleContent = NSRect(
                x: visible.origin.x,
                y: visible.origin.y + insets.top,
                width: visible.width,
                height: max(0, visible.height - insets.top - insets.bottom)
            )
            let firstRect = table.rect(ofRow: row)
            let lastRow = min(range.upperBound, table.numberOfRows - 1)
            let lastRect = table.rect(ofRow: max(row, lastRow))
            let combined = firstRect.union(lastRect)

            let targetRect = combined.height <= visibleContent.height ? combined : firstRect
            if !visibleContent.contains(targetRect) {
                let effectiveVisibleHeight = max(1, clipView.bounds.height - insets.top - insets.bottom)
                let minOriginY = -insets.top
                let maxOriginY = max(minOriginY, table.bounds.height - clipView.bounds.height + insets.bottom)
                let desiredOriginY = targetRect.midY - (insets.top + effectiveVisibleHeight / 2)
                let clampedY = max(minOriginY, min(maxOriginY, desiredOriginY))
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.22
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    clipView.animator().setBoundsOrigin(NSPoint(x: visible.origin.x, y: clampedY))
                }, completionHandler: {
                    Task { @MainActor in
                        scrollView.reflectScrolledClipView(clipView)
                    }
                })
            }
        } else {
            table.scrollRowToVisible(row)
        }

        if focus, window.isKeyWindow, !(window.firstResponder is NSTextView) {
            window.makeFirstResponder(table)
        }
    }
}

/// ⌘C, ⌘V, ⌘D, ⇧⌘N and ⌥⌘N for the file list straight from the keyboard (SwiftUI's copy and paste
/// commands do not reliably reach a table), and a plain single click on a folder row, which opens
/// or closes it in the list (the tree). They act only while this list's table has the keyboard
/// focus, so the path field, a rename and other text fields keep their own copy and paste. A click
/// in the list gives it the keyboard, as in Finder: SwiftUI's table selects the row but left the
/// keyboard with the window (a new tab) or the path field (⌘V then pasted the copied paths into it).
struct FileListKeys: NSViewRepresentable {
    var copy: () -> Void
    var paste: () -> Void
    /// A plain single click on a row (its index in the list): opens or closes that folder.
    var rowClicked: ((Int) -> Void)?
    /// A double click on a row: opens the folder as the folder shown, or shows a file.
    var rowOpened: ((Int) -> Void)?
    /// ⌘D: a copy of each selected item beside it.
    var duplicate: () -> Void
    /// ⇧⌘N / ⌥⌘N: an empty folder or file in the folder shown.
    var newFolder: () -> Void
    var newFile: () -> Void
    /// ⌘F (Find…) for this list: its search field.
    var find: () -> Void
    /// A Files tab or window (not the host panel beside a terminal).
    var standalone: Bool
    var controller: FileTableController?

    func makeNSView(context: Context) -> KeyView {
        let view = KeyView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: KeyView, context: Context) {
        view.copy = copy
        view.paste = paste
        view.rowClicked = rowClicked
        view.rowOpened = rowOpened
        view.duplicate = duplicate
        view.newFolder = newFolder
        view.newFile = newFile
        view.find = find
        view.standalone = standalone
        controller?.keyView = view
    }

    static func dismantleNSView(_ view: KeyView, coordinator: ()) {
        view.stopWatching()
    }

    final class KeyView: NSView {
        var copy: (() -> Void)?
        var paste: (() -> Void)?
        var rowClicked: ((Int) -> Void)?
        var rowOpened: ((Int) -> Void)?
        var duplicate: (() -> Void)?
        var newFolder: (() -> Void)?
        var newFile: (() -> Void)?
        var find: (() -> Void)?
        var standalone = false
        private var monitor: Any?
        private var clicks: Any?
        /// The click waiting to be committed (a row opened or closed): until it is known not to be
        /// the beginning of a drag or of a double click.
        private var pendingClick: DispatchWorkItem?
        private var pendingClickRow: Int?
        /// The row of the last single click, for the second press of a double click.
        private var lastClickRow: Int?
        /// The file lists in windows now (weakly).
        private static let live = NSHashTable<KeyView>.weakObjects()

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopWatching()
            guard window != nil else { return }
            Self.live.add(self)
            TerminalHost.keepsFocus = { responder in Self.live.allObjects.contains { $0.contains(responder) } }
            clicks = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged]) { [weak self] event in
                guard let self, let window = self.window, event.window === window else { return event }
                let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
                switch event.type {
                case .leftMouseDragged:
                    // A drag, not a click: the folder does not open under the item being dragged.
                    self.cancelPendingClick()
                case .leftMouseDown:
                    // The row under the press. A click outside this table (toolbar, path bar,
                    // terminal) clears `lastClickRow` so a double-click there can never open a row
                    // in this file list.
                    let row = self.row(at: event, in: window)
                    self.cancelPendingClick()
                    guard modifiers.isEmpty, let row else {
                        self.lastClickRow = nil
                        return event
                    }
                    if event.clickCount >= 2, let target = self.lastClickRow {
                        self.lastClickRow = nil
                        DispatchQueue.main.async { [weak self] in self?.rowOpened?(target) }
                        return event
                    }
                    guard event.clickCount == 1 else {
                        self.lastClickRow = nil
                        return event
                    }
                    self.lastClickRow = row
                    if self.rowClicked != nil {
                        self.pendingClickRow = row
                        let work = DispatchWorkItem { [weak self] in self?.commitClick(row, in: window) }
                        self.pendingClick = work
                        // The mouse up may never come back here (the table keeps it while it selects
                        // the row): after a moment, commit only if the button was released.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
                    }
                    // The click gives the list the keyboard (SwiftUI's table selects the row but can
                    // leave the keyboard with the window or the path field).
                    DispatchQueue.main.async { [weak self] in
                        guard let self, let window = self.window, let table = self.table(in: window),
                              !self.contains(window.firstResponder) else { return }
                        window.makeFirstResponder(table)
                    }
                case .leftMouseUp:
                    // When the up does arrive, the click acts at once (the deferred work is cancelled).
                    self.commitClickNow(at: event.locationInWindow, in: window)
                default:
                    break
                }
                return event
            }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      let key = event.charactersIgnoringModifiers?.lowercased(),
                      self.listHasFocus(in: window) else { return event }
                // Only ⌘ shortcuts (Caps Lock and the like do not count): the keys without ⌘ stay
                // with the terminal.
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                    .subtracting([.capsLock, .numericPad, .function])
                switch (key, flags) {
                case ("c", .command): self.copy?()
                case ("v", .command): self.paste?()
                case ("d", .command): self.duplicate?()
                case ("n", [.command, .shift]): self.newFolder?()
                case ("n", [.command, .option]): self.newFile?()
                default: return event
                }
                return nil
            }
        }

        func stopWatching() {
            cancelPendingClick()
            lastClickRow = nil
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let clicks { NSEvent.removeMonitor(clicks) }
            monitor = nil
            clicks = nil
            Self.live.remove(self)
        }

        /// Find… (⌘F) in `window`: the search field of the file list that has the keyboard, or —
        /// with no terminal shown (a Files tab or window) — of the list shown. false: none here
        /// (the terminal's find bar opens as usual).
        static func find(in window: NSWindow, terminalShown: Bool) -> Bool {
            let lists = live.allObjects.filter { $0.window === window && $0.table(in: window) != nil }
            if let list = lists.first(where: { $0.contains(window.firstResponder) }) { list.find?(); return true }
            guard !terminalShown, let list = lists.first(where: \.standalone) ?? lists.first else { return false }
            list.find?()
            return true
        }

        /// `responder` is this list's table (or inside it).
        func contains(_ responder: NSResponder?) -> Bool {
            var view = responder as? NSView
            while let v = view, !(v is NSTableView) { view = v.superview }
            guard let table = view as? NSTableView, table.window === window else { return false }
            return isOver(table)
        }

        /// The keyboard is in this list — or with nobody (the window itself) while this is the only
        /// file list shown in the window, as right after its tab opened.
        private func listHasFocus(in window: NSWindow) -> Bool {
            if contains(window.firstResponder) { return true }
            guard window.firstResponder == nil || window.firstResponder === window, table(in: window) != nil else { return false }
            return !Self.live.allObjects.contains { $0 !== self && $0.window === window && $0.table(in: window) != nil }
        }

        /// The row a click is on, if it is on one in this list (nil on the header or beside it).
        private func row(at event: NSEvent, in window: NSWindow) -> Int? {
            guard let table = table(in: window), let scroll = table.enclosingScrollView,
                  scroll.bounds.contains(scroll.convert(event.locationInWindow, from: nil)) else { return nil }
            let row = table.row(at: table.convert(event.locationInWindow, from: nil))
            return row >= 0 ? row : nil
        }

        /// Does what the click on `row` does, if the pointer is still on that row and the left
        /// mouse button is no longer held down (holding for a drag never expands a folder).
        private func commitClick(_ row: Int, in window: NSWindow) {
            pendingClick = nil
            guard pendingClickRow == row,
                  (NSEvent.pressedMouseButtons & 1) == 0,
                  self.row(atScreen: NSEvent.mouseLocation, in: window) == row else { return }
            pendingClickRow = nil
            rowClicked?(row)
        }

        /// The mouse up (at `point`, in window coordinates): the click acts at once, without
        /// waiting for the deferred work. An up on another row is the end of a drag.
        private func commitClickNow(at point: NSPoint, in window: NSWindow) {
            guard let row = pendingClickRow, let work = pendingClick else { return }
            work.cancel()
            pendingClick = nil
            pendingClickRow = nil
            guard let table = table(in: window), table.row(at: table.convert(point, from: nil)) == row else { return }
            rowClicked?(row)
        }

        private func cancelPendingClick() {
            pendingClick?.cancel()
            pendingClick = nil
            pendingClickRow = nil
        }

        /// `point` is in screen (mouse) coordinates.
        func row(atScreen point: NSPoint, in window: NSWindow) -> Int? {
            guard let table = table(in: window), let scroll = table.enclosingScrollView else { return nil }
            let inWindow = window.convertPoint(fromScreen: point)
            guard scroll.bounds.contains(scroll.convert(inWindow, from: nil)) else { return nil }
            let row = table.row(at: table.convert(inWindow, from: nil))
            return row >= 0 ? row : nil
        }

        /// This list's table: the one this view lies under.
        func table(in window: NSWindow) -> NSTableView? {
            func find(_ v: NSView) -> NSTableView? {
                if let t = v as? NSTableView, isOver(t) { return t }
                for sub in v.subviews { if let t = find(sub) { return t } }
                return nil
            }
            return window.contentView.flatMap(find)
        }

        private func isOver(_ table: NSTableView) -> Bool {
            guard !isHiddenOrHasHiddenAncestor, !table.isHiddenOrHasHiddenAncestor else { return false }
            let area = table.enclosingScrollView ?? table
            return convert(bounds, to: nil).intersects(area.convert(area.bounds, to: nil))
        }
    }
}

/// Routes Find (⌘F) directly to a `FileBrowserView`'s search `NSTextField` — even when the folder
/// is empty or loading (no `NSTableView` yet), when focus is on the path bar or toolbar, or when
/// SwiftUI's `@FocusState` fell out of sync with AppKit's `firstResponder`.
@MainActor
final class FileBrowserFindHost {
    private static let live = NSHashTable<FileBrowserFindHost>.weakObjects()
    weak var containerView: NSView?
    weak var searchAnchorView: NSView?
    var standalone = false
    var onFocus: (() -> Void)?
    var onToggleHidden: (() -> Void)?

    func register() { Self.live.add(self) }
    func unregister() { Self.live.remove(self) }

    /// Focuses the file browser's search box in `window` when the keyboard is inside a file
    /// browser or when no terminal is shown (a Files tab or standalone Files window).
    static func find(in window: NSWindow, terminalShown: Bool) -> Bool {
        let hosts = live.allObjects.filter { host in
            guard let v = host.containerView, v.window === window, !v.isHiddenOrHasHiddenAncestor else { return false }
            return !v.bounds.isEmpty
        }
        if let focused = hosts.first(where: { $0.contains(window.firstResponder) }) {
            focused.focusSearch()
            return true
        }
        guard !terminalShown, let host = hosts.first(where: \.standalone) ?? hosts.first else { return false }
        host.focusSearch()
        return true
    }

    /// Toggles hidden files in `window`'s active file browser (⇧⌘., as in Finder): the focused
    /// one when the keyboard is inside a file browser, or — with no terminal shown (a Files tab or
    /// window) — the visible standalone/first one. false: no file browser to act on.
    static func toggleHidden(in window: NSWindow, terminalShown: Bool) -> Bool {
        let hosts = live.allObjects.filter { host in
            guard let v = host.containerView, v.window === window, !v.isHiddenOrHasHiddenAncestor else { return false }
            return !v.bounds.isEmpty
        }
        if let focused = hosts.first(where: { $0.contains(window.firstResponder) }) {
            focused.onToggleHidden?()
            return true
        }
        guard !terminalShown, let host = hosts.first(where: \.standalone) ?? hosts.first else { return false }
        host.onToggleHidden?()
        return true
    }

    func contains(_ responder: NSResponder?) -> Bool {
        guard let container = containerView, let window = container.window,
              !container.isHiddenOrHasHiddenAncestor else { return false }
        let targetView: NSView? = if let text = responder as? NSTextView, let delegateView = text.delegate as? NSView {
            delegateView
        } else {
            responder as? NSView
        }
        guard let view = targetView, view.window === window, !view.isHiddenOrHasHiddenAncestor else { return false }
        let containerRect = container.convert(container.bounds, to: nil)
        let viewRect = view.convert(view.bounds, to: nil)
        return containerRect.intersects(viewRect)
    }

    func focusSearch() {
        onFocus?()
        guard let anchor = searchAnchorView, let window = anchor.window,
              let field = searchTextField(in: window, overlapping: anchor) else { return }
        window.makeFirstResponder(field)
        if let editor = field.currentEditor() {
            editor.selectAll(nil)
        } else {
            DispatchQueue.main.async { [weak field] in
                field?.currentEditor()?.selectAll(nil)
            }
        }
    }

    private func searchTextField(in window: NSWindow, overlapping anchor: NSView) -> NSTextField? {
        guard !anchor.isHiddenOrHasHiddenAncestor else { return nil }
        let target = anchor.convert(anchor.bounds, to: nil)
        func walk(_ view: NSView) -> NSTextField? {
            guard !view.isHiddenOrHasHiddenAncestor else { return nil }
            if let field = view as? NSTextField, field.isEditable, field.isEnabled,
               field.convert(field.bounds, to: nil).intersects(target) {
                return field
            }
            for sub in view.subviews {
                if let found = walk(sub) { return found }
            }
            return nil
        }
        return window.contentView.flatMap(walk)
    }
}

private struct FileBrowserFindAnchor: NSViewRepresentable {
    enum Role { case container, searchField }
    let host: FileBrowserFindHost
    let role: Role
    let standalone: Bool
    let onFocus: () -> Void

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: AnchorView, context: Context) {
        view.host = host
        view.role = role
        host.standalone = standalone
        host.onFocus = onFocus
        view.syncRegistration()
    }

    static func dismantleNSView(_ view: AnchorView, coordinator: ()) {
        view.detach()
    }

    final class AnchorView: NSView {
        weak var host: FileBrowserFindHost?
        var role: Role = .container

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            syncRegistration()
        }

        func syncRegistration() {
            guard let host else { return }
            switch role {
            case .container:
                if window != nil {
                    host.containerView = self
                    host.register()
                } else if host.containerView === self {
                    host.containerView = nil
                    host.unregister()
                }
            case .searchField:
                if window != nil {
                    host.searchAnchorView = self
                } else if host.searchAnchorView === self {
                    host.searchAnchorView = nil
                }
            }
        }

        func detach() {
            guard let host else { return }
            switch role {
            case .container:
                if host.containerView === self { host.containerView = nil }
                host.unregister()
            case .searchField:
                if host.searchAnchorView === self { host.searchAnchorView = nil }
            }
        }
    }
}
