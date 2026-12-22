import Foundation
import Testing
import TetherCore
@testable import FileTransferKit

/// The tree inside the list: which rows are shown (a folder's contents below it, indented), and
/// what its row says about them (? until opened once, then a chevron).
@Suite struct FileTreeOutlineTests {
    private func folder(_ name: String, in parent: String) -> RemoteFile {
        RemoteFile(name: name, path: parent + "/" + name, kind: .directory)
    }

    private func file(_ name: String, in parent: String) -> RemoteFile {
        RemoteFile(name: name, path: parent + "/" + name, kind: .file)
    }

    @Test func openedFoldersShowTheirContentsIndented() {
        let docs = folder("docs", in: "/srv"), photos = folder("photos", in: "/srv")
        let inside = file("report.pdf", in: "/srv/docs"), picture = file("a.jpg", in: "/srv/photos")
        let files = [docs, photos, file("readme.txt", in: "/srv")]
        let children = ["/srv/docs": [file("notes.txt", in: "/srv/docs"), inside],
                        "/srv/photos": [picture]]

        let all = FileTreeOutline.rows(files, children: children, expanded: ["/srv/docs"], showHidden: true)
        #expect(all.rows.map(\.name) == ["docs", "notes.txt", "report.pdf", "photos", "readme.txt"])
        #expect(all.depths["/srv/docs"] == 0)
        #expect(all.depths["/srv/docs/notes.txt"] == 1)
        #expect(all.depths["/srv/photos"] == 0)

        let closed = FileTreeOutline.rows(files, children: children, expanded: [], showHidden: true)
        #expect(closed.rows.map(\.name) == ["docs", "photos", "readme.txt"])
    }

    /// A folder already open shows its own contents once: a listing that names an ancestor again
    /// cannot make the list endless.
    @Test func nestedFoldersNeverRepeatARow() {
        let a = folder("a", in: "/srv"), b = folder("b", in: "/srv/a")
        var children = ["/srv": [a], "/srv/a": [b], "/srv/a/b": [folder("loop", in: "/srv/a/b")]]
        children["/srv/a/b/loop"] = [a]    // bad data: names a folder already shown
        let rows = FileTreeOutline.rows([a], children: children,
                                        expanded: ["/srv/a", "/srv/a/b", "/srv/a/b/loop"], showHidden: true)
        #expect(rows.rows.map(\.path) == ["/srv/a", "/srv/a/b", "/srv/a/b/loop"])
    }

    @Test func hiddenItemsStayHiddenUnlessShown() {
        let docs = folder("docs", in: "/srv")
        let children = ["/srv/docs": [file(".env", in: "/srv/docs"), file("main.c", in: "/srv/docs")]]
        let visible = FileTreeOutline.rows([docs, file(".bashrc", in: "/srv")], children: children,
                                           expanded: ["/srv/docs"], showHidden: false)
        #expect(visible.rows.map(\.name) == ["docs", "main.c"])
        let all = FileTreeOutline.rows([docs, file(".bashrc", in: "/srv")], children: children,
                                       expanded: ["/srv/docs"], showHidden: true)
        #expect(all.rows.map(\.name) == ["docs", ".env", "main.c", ".bashrc"])
    }

    @Test func theRowSaysWhatIsKnown() {
        let docs = folder("docs", in: "/srv"), empty = folder("empty", in: "/srv")
        let readme = file("readme.txt", in: "/srv")
        let children = ["/srv/docs": [file("a.txt", in: "/srv/docs")], "/srv/empty": []]
        let expanded: Set<String> = ["/srv/docs"]
        let loading: Set<String> = ["/srv/many"]

        #expect(FileTreeOutline.disclosure(of: docs, children: children, expanded: expanded, loading: loading) == .open)
        #expect(FileTreeOutline.disclosure(of: docs, children: children, expanded: [], loading: []) == .closed)
        // An open folder keeps its chevron while a refresh lists it again.
        #expect(FileTreeOutline.disclosure(of: docs, children: children, expanded: expanded, loading: ["/srv/docs"]) == .open)
        #expect(FileTreeOutline.disclosure(of: folder("new", in: "/srv"), children: children, expanded: [], loading: []) == .unknown)
        #expect(FileTreeOutline.disclosure(of: folder("many", in: "/srv"), children: children, expanded: [], loading: loading) == .loading)
        #expect(FileTreeOutline.disclosure(of: empty, children: children, expanded: [], loading: []) == .none)
        #expect(FileTreeOutline.disclosure(of: readme, children: children, expanded: [], loading: []) == .none)
        // A symlink is listed as a link, not opened as a folder (its target may even loop).
        let link = RemoteFile(name: "current", path: "/srv/current", kind: .symlink, linkTarget: "/srv/docs")
        #expect(FileTreeOutline.disclosure(of: link, children: children, expanded: [], loading: []) == .none)

        // A folder holding only hidden items shows no chevron while hidden files are off.
        let hiddenOnly = folder("hidden", in: "/srv")
        let hiddenChildren = ["/srv/hidden": [file(".env", in: "/srv/hidden")]]
        #expect(FileTreeOutline.disclosure(of: hiddenOnly, children: hiddenChildren, expanded: [], loading: [], showHidden: false) == .none)
        #expect(FileTreeOutline.disclosure(of: hiddenOnly, children: hiddenChildren, expanded: ["/srv/hidden"], loading: [], showHidden: false) == .none)
        #expect(FileTreeOutline.disclosure(of: hiddenOnly, children: hiddenChildren, expanded: [], loading: [], showHidden: true) == .closed)
        #expect(FileTreeOutline.disclosure(of: hiddenOnly, children: hiddenChildren, expanded: ["/srv/hidden"], loading: [], showHidden: true) == .open)
    }

    @Test func dropDestinationTargetsHoveredFolderOrExpandedSubfolder() {
        let docs = folder("docs", in: "/srv")
        let nestedFile = file("notes.txt", in: "/srv/docs")
        let rootFile = file("readme.txt", in: "/srv")

        // Hovering a folder row (collapsed or expanded) targets that folder.
        #expect(FileTreeOutline.dropDestination(for: docs, rootDirectory: "/srv", depth: 0) == "/srv/docs")
        // Hovering a nested file inside an expanded subfolder targets that enclosing subfolder.
        #expect(FileTreeOutline.dropDestination(for: nestedFile, rootDirectory: "/srv", depth: 1) == "/srv/docs")
        // Hovering a top-level file or empty space targets the root directory.
        #expect(FileTreeOutline.dropDestination(for: rootFile, rootDirectory: "/srv", depth: 0) == "/srv")
        #expect(FileTreeOutline.dropDestination(for: nil, rootDirectory: "/srv", depth: 0) == "/srv")
    }
}
