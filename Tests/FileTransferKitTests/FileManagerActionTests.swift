import Foundation
import Testing
import TetherCore
import SSHTransport
@testable import FileTransferKit

/// New Folder, New File and Duplicate: the scripts behind them, run with the local shell (a
/// "local" target needs no ssh).
@Suite struct FileManagerActionTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tether-actions-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func fileSystem() -> RemoteFileSystem {
        RemoteFileSystem(executor: RemoteExecutor(target: .local, options: SSHOptions()))
    }

    private func names(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }

    /// New Folder makes the folder; a name that is taken is refused and nothing in it changes.
    @Test func newFolderNeverReplaces() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fs = fileSystem()
        let made = dir.appendingPathComponent("reports")

        try await fs.makeDirectory(made.path)
        #expect(FileManager.default.fileExists(atPath: made.path))
        #expect(names(dir) == ["reports"])

        try "keep".write(to: made.appendingPathComponent("inside.txt"), atomically: true, encoding: .utf8)
        await #expect(throws: (any Error).self) { try await fs.makeDirectory(made.path) }
        #expect(names(made) == ["inside.txt"])

        // Also refused where a file or a link to nowhere has the name.
        try "file".write(to: dir.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        await #expect(throws: (any Error).self) { try await fs.makeDirectory(dir.appendingPathComponent("notes.txt").path) }
        try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("broken").path,
                                                   withDestinationPath: "nowhere")
        await #expect(throws: (any Error).self) { try await fs.makeDirectory(dir.appendingPathComponent("broken").path) }
        #expect(names(dir) == ["broken", "notes.txt", "reports"])
    }

    /// New File makes an empty file; a name that is taken is refused and its contents are kept.
    @Test func newFileNeverReplaces() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fs = fileSystem()
        let made = dir.appendingPathComponent("untitled.txt")

        try await fs.createFile(made.path)
        #expect(names(dir) == ["untitled.txt"])
        #expect((try Data(contentsOf: made)).isEmpty)

        try "keep".write(to: made, atomically: true, encoding: .utf8)
        await #expect(throws: (any Error).self) { try await fs.createFile(made.path) }
        #expect((try? String(contentsOf: made, encoding: .utf8)) == "keep")

        try FileManager.default.createDirectory(at: dir.appendingPathComponent("docs"), withIntermediateDirectories: true)
        await #expect(throws: (any Error).self) { try await fs.createFile(dir.appendingPathComponent("docs").path) }
        #expect(names(dir) == ["docs", "untitled.txt"])
    }

    /// Duplicate is a copy beside the item under the next free name: both stay, the old one intact.
    @Test func duplicateKeepsBoth() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fs = fileSystem()
        let original = dir.appendingPathComponent("draft.pdf")
        try "one".write(to: original, atomically: true, encoding: .utf8)

        let used = try await fs.copyWithFreeNames([original.path], to: dir.path)
        #expect(used == ["draft-1.pdf"])
        #expect(names(dir) == ["draft-1.pdf", "draft.pdf"])
        #expect((try? String(contentsOf: dir.appendingPathComponent("draft-1.pdf"), encoding: .utf8)) == "one")

        // Again, a third name; a folder is duplicated with what is inside it.
        let again = try await fs.copyWithFreeNames([original.path], to: dir.path)
        #expect(again == ["draft-2.pdf"])
        let docs = dir.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try "in".write(to: docs.appendingPathComponent("in.txt"), atomically: true, encoding: .utf8)
        let copied = try await fs.copyWithFreeNames([docs.path], to: dir.path)
        #expect(copied == ["docs-1"])
        #expect(names(dir.appendingPathComponent("docs-1")) == ["in.txt"])
        #expect(names(docs) == ["in.txt"])
    }

    /// What the list asks before creating: the name is free or it is not (a link to nowhere counts).
    @Test func existingNamesSeesWhatIsThere() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try "x".write(to: dir.appendingPathComponent("taken.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("broken").path,
                                                   withDestinationPath: "nowhere")
        let taken = try await fileSystem().existingNames(["free.txt", "taken.txt", "broken"], in: dir.path)
        #expect(taken == ["taken.txt", "broken"])
    }
}
