import Foundation
import Testing
import TetherCore
import SSHTransport
@testable import FileTransferKit

/// Paste conflicts: which names are taken, and Overwrite putting the complete copy in place — run
/// with the local shell (a "local" target needs no ssh).
@Suite struct PasteConflictTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tether-paste-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func fileSystem() -> RemoteFileSystem {
        RemoteFileSystem(executor: RemoteExecutor(target: .local, options: SSHOptions()))
    }

    private func names(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }

    private func contents(_ url: URL) -> String? {
        try? String(contentsOf: url, encoding: .utf8)
    }

    /// Only the names that are there: files, folders and a link to nowhere count; the rest not.
    @Test func existingNamesListsWhatIsTaken() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try "x".write(to: dir.appendingPathComponent("report.pdf"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("docs"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("broken").path,
                                                   withDestinationPath: "nowhere")

        let taken = try await fileSystem().existingNames(["missing.txt", "docs", "report.pdf", "broken"], in: dir.path)

        #expect(taken == ["docs", "report.pdf", "broken"])
    }

    /// Overwrite: the completed copy takes the name; nothing is left beside it.
    @Test func replacesAFile() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try folder()
        defer { try? FileManager.default.removeItem(at: source) }
        try "old".write(to: dir.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        try "new".write(to: source.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)

        let used = try await fileSystem().copyReplacing([source.appendingPathComponent("notes.txt").path], to: dir.path)

        #expect(used == ["notes.txt"])
        #expect(contents(dir.appendingPathComponent("notes.txt")) == "new")
        #expect(names(dir) == ["notes.txt"])
    }

    /// Overwrite of a folder replaces it whole (what was inside it is gone).
    @Test func replacesAFolderWhole() async throws {
        let dir = try folder(), source = try folder()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: source) }
        let old = dir.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try "old".write(to: old.appendingPathComponent("old.txt"), atomically: true, encoding: .utf8)
        let fresh = source.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
        try "new".write(to: fresh.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)

        let used = try await fileSystem().copyReplacing([fresh.path], to: dir.path)

        #expect(used == ["docs"])
        #expect(names(dir) == ["docs"])
        #expect(names(old) == ["new.txt"])
        #expect(contents(old.appendingPathComponent("new.txt")) == "new")
    }

    /// A file takes the place of a folder, and a folder the place of a file.
    @Test func replacesAcrossKinds() async throws {
        let dir = try folder(), source = try folder()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: source) }
        let asFolder = dir.appendingPathComponent("thing")
        try FileManager.default.createDirectory(at: asFolder, withIntermediateDirectories: true)
        try "in folder".write(to: asFolder.appendingPathComponent("inside.txt"), atomically: true, encoding: .utf8)
        try "as file".write(to: source.appendingPathComponent("thing"), atomically: true, encoding: .utf8)

        _ = try await fileSystem().copyReplacing([source.appendingPathComponent("thing").path], to: dir.path)
        #expect(contents(dir.appendingPathComponent("thing")) == "as file")

        let asFile = source.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: asFile, withIntermediateDirectories: true)
        try "folder now".write(to: asFile.appendingPathComponent("inside.txt"), atomically: true, encoding: .utf8)
        try "was a file".write(to: dir.appendingPathComponent("other"), atomically: true, encoding: .utf8)

        _ = try await fileSystem().copyReplacing([asFile.path], to: dir.path)
        #expect(names(dir.appendingPathComponent("other")) == ["inside.txt"])
    }

    /// Overwrite with a move: the source is gone and the name holds the moved item.
    @Test func replacingMoveUsesTheName() async throws {
        let dir = try folder(), source = try folder()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: source) }
        try "old".write(to: dir.appendingPathComponent("run.sh"), atomically: true, encoding: .utf8)
        let item = source.appendingPathComponent("run.sh")
        try "new".write(to: item, atomically: true, encoding: .utf8)

        let used = try await fileSystem().copyReplacing([item.path], to: dir.path, move: true)

        #expect(used == ["run.sh"])
        #expect(contents(dir.appendingPathComponent("run.sh")) == "new")
        #expect(!FileManager.default.fileExists(atPath: item.path))
        #expect(names(dir) == ["run.sh"])
    }

    /// A link with that name is replaced as a link: what it points to is not touched.
    @Test func replacesALinkNotItsTarget() async throws {
        let dir = try folder(), source = try folder()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: source) }
        let real = dir.appendingPathComponent("real.txt")
        try "keep".write(to: real, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("current").path,
                                                   withDestinationPath: "real.txt")
        let item = source.appendingPathComponent("current")
        try "new".write(to: item, atomically: true, encoding: .utf8)

        _ = try await fileSystem().copyReplacing([item.path], to: dir.path)

        #expect(contents(real) == "keep")
        #expect(contents(dir.appendingPathComponent("current")) == "new")
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: dir.appendingPathComponent("current").path)) == nil)
    }

    /// Two pasted items with one name cannot both take it: the second keeps the free name it got,
    /// so neither is lost.
    @Test func aRepeatedNameKeepsItsFreeCopy() async throws {
        let dir = try folder(), first = try folder(), second = try folder()
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        try "there".write(to: dir.appendingPathComponent("same.txt"), atomically: true, encoding: .utf8)
        try "one".write(to: first.appendingPathComponent("same.txt"), atomically: true, encoding: .utf8)
        try "two".write(to: second.appendingPathComponent("same.txt"), atomically: true, encoding: .utf8)

        let used = try await fileSystem().copyReplacing([first.appendingPathComponent("same.txt").path,
                                                         second.appendingPathComponent("same.txt").path], to: dir.path)

        #expect(used[0] == "same.txt")
        #expect(contents(dir.appendingPathComponent("same.txt")) == "one")
        #expect(contents(dir.appendingPathComponent(used[1])) == "two")
        #expect(names(dir).sorted() == [used[0], used[1]].sorted())
    }

    /// A copy that did not arrive is refused, and what has the name is left alone.
    @Test func aMissingCopyChangesNothing() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try "old".write(to: dir.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)

        await #expect(throws: (any Error).self) {
            try await fileSystem().replace([".tether-transfer-gone"], with: ["notes.txt"], in: dir.path)
        }
        #expect(contents(dir.appendingPathComponent("notes.txt")) == "old")
    }

    /// A name that could leave the folder is refused (only plain names are swapped).
    @Test func aPathIsNotAName() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try "keep".write(to: dir.appendingPathComponent("keep.txt"), atomically: true, encoding: .utf8)

        await #expect(throws: (any Error).self) {
            try await fileSystem().replace(["../keep.txt"], with: ["keep.txt"], in: dir.path)
        }
        #expect(contents(dir.appendingPathComponent("keep.txt")) == "keep")
    }

    /// A folder that is not there has no taken names (an upload makes it).
    @Test func aMissingFolderHasNoTakenNames() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let taken = try await fileSystem().existingNames(["notes.txt"], in: dir.appendingPathComponent("later").path)
        #expect(taken.isEmpty)
    }

    /// Overwrite replaces only the names that are taken; a free name in the same paste keeps it,
    /// and no staging name is left behind.
    @Test func overwriteTouchesOnlyTakenNames() async throws {
        let dir = try folder(), source = try folder()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: source) }
        try "old".write(to: dir.appendingPathComponent("taken.txt"), atomically: true, encoding: .utf8)
        try "new".write(to: source.appendingPathComponent("taken.txt"), atomically: true, encoding: .utf8)
        try "fresh".write(to: source.appendingPathComponent("free.txt"), atomically: true, encoding: .utf8)

        let used = try await fileSystem().copyReplacing([
            source.appendingPathComponent("taken.txt").path,
            source.appendingPathComponent("free.txt").path,
        ], to: dir.path)

        #expect(used == ["taken.txt", "free.txt"])
        #expect(contents(dir.appendingPathComponent("taken.txt")) == "new")
        #expect(contents(dir.appendingPathComponent("free.txt")) == "fresh")
        #expect(names(dir) == ["free.txt", "taken.txt"])
    }

    /// Names with spaces and a leading dash work through every script (they are arguments, never
    /// options or word-split shell text).
    @Test func namesWithSpacesAndDashesWork() async throws {
        let dir = try folder(), source = try folder()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: source) }
        let fs = fileSystem()
        let folderName = "-draft folder"
        let fileName = "-notes with spaces.txt"
        try await fs.makeDirectory(dir.appendingPathComponent(folderName).path)
        let madeFile = dir.appendingPathComponent(fileName)
        try await fs.createFile(madeFile.path)
        #expect(contents(madeFile) == "")
        #expect(try await fs.existingNames([fileName, folderName, "free"], in: dir.path) == [fileName, folderName])

        let incoming = source.appendingPathComponent(fileName)
        try "incoming".write(to: incoming, atomically: true, encoding: .utf8)
        let used = try await fs.copyReplacing([incoming.path], to: dir.path)
        #expect(used == [fileName])
        #expect(contents(madeFile) == "incoming")
        #expect(names(dir) == [folderName, fileName].sorted())
    }
}
