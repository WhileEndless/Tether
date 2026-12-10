import Foundation
import Testing
import TetherCore
import SSHTransport
@testable import FileTransferKit

/// "Edit with" saves: the uploaded copy takes the place of the file being edited, in one rename —
/// run with the local shell (a "local" target needs no ssh).
@Suite struct RemoteEditTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tether-edit-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func fileSystem() -> RemoteFileSystem {
        RemoteFileSystem(executor: RemoteExecutor(target: .local, options: SSHOptions()))
    }

    private func contents(_ url: URL) -> String? {
        try? String(contentsOf: url, encoding: .utf8)
    }

    private func mode(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? Int
    }

    /// The old file is replaced and keeps its permissions; the uploaded copy is gone afterwards.
    @Test func replacesTheFileAndKeepsItsPermissions() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("app config.conf")
        try "old".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: target.path)
        let temp = dir.appendingPathComponent(".tether-edit-1234.conf")
        try "new".write(to: temp, atomically: true, encoding: .utf8)

        try await fileSystem().installReplacement(temp.path, at: target.path)

        #expect(contents(target) == "new")
        #expect(mode(target) == 0o640)
        #expect(!FileManager.default.fileExists(atPath: temp.path))
    }

    /// Editing a link edits what it points to; the link itself stays a link.
    @Test func linkIsFollowed() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appendingPathComponent("release.txt"), link = dir.appendingPathComponent("current")
        try "v1".write(to: real, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "release.txt")
        let temp = dir.appendingPathComponent(".tether-edit-link.txt")
        try "v2".write(to: temp, atomically: true, encoding: .utf8)

        try await fileSystem().installReplacement(temp.path, at: link.path)

        #expect(contents(real) == "v2")
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == "release.txt")
        #expect(!FileManager.default.fileExists(atPath: temp.path))
    }

    /// A folder that took the name is never replaced. Nothing is changed (the copy stays for a retry).
    @Test func aFolderIsRefused() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("notes")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let temp = dir.appendingPathComponent(".tether-edit-notes.txt")
        try "new".write(to: temp, atomically: true, encoding: .utf8)

        await #expect(throws: (any Error).self) {
            try await fileSystem().installReplacement(temp.path, at: target.path)
        }
        #expect(FileManager.default.fileExists(atPath: target.path))
        #expect(FileManager.default.fileExists(atPath: temp.path))
    }

    /// A copy that did not arrive is never put in place of the file (which keeps its content).
    @Test func aMissingCopyChangesNothing() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("notes.txt")
        try "old".write(to: target, atomically: true, encoding: .utf8)

        await #expect(throws: (any Error).self) {
            try await fileSystem().installReplacement(dir.appendingPathComponent(".tether-edit-gone.txt").path, at: target.path)
        }
        #expect(contents(target) == "old")
    }
}
