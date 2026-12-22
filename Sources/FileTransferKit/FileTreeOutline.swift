import Foundation

/// The rows a file manager shows when folders are opened inside the list: each opened folder's
/// contents come right below it, indented — the tree FileZilla shows in its folder pane, in place.
/// Pure layout: the model keeps what was listed; the view draws it.
public enum FileTreeOutline {
    /// What a folder row says about its contents.
    public enum Disclosure: Equatable, Sendable {
        /// Never listed: the folder icon carries a question mark (its contents are unknown).
        case unknown
        /// Being listed right now.
        case loading
        /// Listed and open: a chevron pointing down.
        case open
        /// Listed and closed: a chevron pointing right.
        case closed
        /// Listed and empty, or not a folder: no mark (there is nothing to open).
        case none
    }

    /// The rows in display order, with the indentation of each (0: in the folder shown).
    ///
    /// - Parameters:
    ///   - files: the listing shown, already filtered by the caller.
    ///   - children: what was listed for every folder opened before.
    ///   - expanded: the folders open now.
    ///   - showHidden: hidden items are left out unless hidden files are shown.
    public static func rows(_ files: [RemoteFile], children: [String: [RemoteFile]],
                            expanded: Set<String>, showHidden: Bool) -> (rows: [RemoteFile], depths: [RemoteFile.ID: Int]) {
        var rows: [RemoteFile] = []
        var depths: [RemoteFile.ID: Int] = [:]
        // A path already shown is never shown again: a listing that names itself (or a cycle in
        // unexpected data) cannot make the list endless.
        func add(_ list: [RemoteFile], _ level: Int) {
            for f in list {
                if !showHidden, f.isHidden { continue }
                guard depths[f.id] == nil else { continue }
                rows.append(f)
                depths[f.id] = level
                if f.isDirectory, expanded.contains(f.path), let kids = children[f.path] {
                    add(kids, level + 1)
                }
            }
        }
        add(files, 0)
        return (rows, depths)
    }

    /// What the row of `folder` shows: a subtle question mark until it is opened once, then a
    /// chevron (down while open, right when closed). Respects `showHidden` so a folder containing
    /// only hidden items does not show a chevron when hidden files are off.
    public static func disclosure(of folder: RemoteFile, children: [String: [RemoteFile]],
                                  expanded: Set<String>, loading: Set<String>,
                                  showHidden: Bool = true) -> Disclosure {
        guard folder.isDirectory else { return .none }
        let hasVisible: ([RemoteFile]) -> Bool = { list in
            showHidden ? !list.isEmpty : list.contains { !$0.isHidden }
        }
        // An open folder keeps its chevron while it is listed again: it does not fold under the
        // cursor because a refresh started.
        if expanded.contains(folder.path), let kids = children[folder.path], hasVisible(kids) { return .open }
        if loading.contains(folder.path) { return .loading }
        guard let kids = children[folder.path] else { return .unknown }
        guard hasVisible(kids) else { return .none }
        return expanded.contains(folder.path) ? .open : .closed
    }

    /// The destination folder when dropping onto `hoveredRow` in a list rooted at `rootDirectory`:
    /// - Dropping onto a folder row (whether expanded or collapsed) targets that folder.
    /// - Dropping onto a file or symlink nested inside an expanded subfolder (`depth > 0`) targets
    ///   that enclosing subfolder.
    /// - Dropping onto a top-level file (`depth == 0`) or empty space (`nil`) targets `rootDirectory`.
    public static func dropDestination(for hoveredRow: RemoteFile?, rootDirectory: String, depth: Int) -> String {
        guard let hoveredRow else { return rootDirectory }
        if hoveredRow.isDirectory { return hoveredRow.path }
        if depth > 0 {
            let parent = (hoveredRow.path as NSString).deletingLastPathComponent
            if !parent.isEmpty { return parent }
        }
        return rootDirectory
    }
}
