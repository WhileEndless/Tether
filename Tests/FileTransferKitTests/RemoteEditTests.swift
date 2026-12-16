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

    /// A symlink loop is refused rather than overwriting the symlink itself.
    @Test func symlinkLoopIsRefused() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a"), b = dir.appendingPathComponent("b")
        try FileManager.default.createSymbolicLink(atPath: a.path, withDestinationPath: "b")
        try FileManager.default.createSymbolicLink(atPath: b.path, withDestinationPath: "a")
        let temp = dir.appendingPathComponent(".tether-edit-loop")
        try "new".write(to: temp, atomically: true, encoding: .utf8)

        await #expect(throws: (any Error).self) {
            try await fileSystem().installReplacement(temp.path, at: a.path, followSymlink: true)
        }
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: a.path)) == "b")
        #expect(FileManager.default.fileExists(atPath: temp.path))
    }

    /// If a regular file was swapped for a symlink on the server after download, saving refuses to
    /// follow the unexpected symlink.
    @Test func unexpectedSymlinkSwapIsRefused() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let secret = dir.appendingPathComponent("secret.txt")
        let link = dir.appendingPathComponent("notes.txt")
        try "untouched".write(to: secret, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: secret.path)
        let temp = dir.appendingPathComponent(".tether-edit-swap")
        try "overwritten".write(to: temp, atomically: true, encoding: .utf8)

        await #expect(throws: (any Error).self) {
            try await fileSystem().installReplacement(temp.path, at: link.path, followSymlink: false)
        }
        #expect(contents(secret) == "untouched")
        #expect(FileManager.default.fileExists(atPath: temp.path))
    }

    /// `verifyEditableFile` accepts a regular file (and a symlink to one) but refuses a folder or
    /// a symlink pointing to a folder.
    @Test func verifyEditableFileRefusesFoldersAndFolderLinks() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ok.txt")
        let sub = dir.appendingPathComponent("sub")
        let fileLink = dir.appendingPathComponent("link-file")
        let dirLink = dir.appendingPathComponent("link-dir")
        try "hi".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: fileLink.path, withDestinationPath: "ok.txt")
        try FileManager.default.createSymbolicLink(atPath: dirLink.path, withDestinationPath: "sub")

        try await fileSystem().verifyEditableFile(file.path)
        try await fileSystem().verifyEditableFile(fileLink.path)
        await #expect(throws: (any Error).self) {
            try await fileSystem().verifyEditableFile(sub.path)
        }
        await #expect(throws: (any Error).self) {
            try await fileSystem().verifyEditableFile(dirLink.path)
        }
    }

    /// Listing parser rejects unsafe traversal names like `..` or `sub/..`.
    @Test func listingRejectsTraversalNames() {
        #expect(RemoteFileSystem.entry("f\t644\tuser\tuser\t10\t1700000000\t\t..", in: "/tmp") == nil)
        #expect(RemoteFileSystem.entry("f\t644\tuser\tuser\t10\t1700000000\t\tsub/..", in: "/tmp") == nil)
        #expect(RemoteFileSystem.entry("f\t644\tuser\tuser\t10\t1700000000\t\tsub/.", in: "/tmp") == nil)
        #expect(RemoteFileSystem.entry("f\t644\tuser\tuser\t10\t1700000000\t\t/", in: "/tmp") == nil)
        #expect(RemoteFileSystem.entry("f\t644\tuser\tuser\t10\t1700000000\t\tnotes.txt", in: "/tmp")?.name == "notes.txt")
    }

    /// PowerShell single-quote escaping doubles typographic quotes too, matching `ShellQuote.swift`.
    @Test func powerShellQuoteEscapesTypographicQuotes() {
        let input = "a'b\u{2018}c\u{2019}d\u{201A}e\u{201B}f"
        #expect(PowerShell.quote(input) == "'a''b\u{2018}\u{2018}c\u{2019}\u{2019}d\u{201A}\u{201A}e\u{201B}\u{201B}f'")
    }
}
