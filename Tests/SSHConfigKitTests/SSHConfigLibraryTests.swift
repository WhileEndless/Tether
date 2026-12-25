import Foundation
import Testing
@testable import SSHConfigKit

/// A config file that could not be read (no descriptor left, no permission, not UTF-8) is neither
/// emptied in the host list nor written over.
@Suite struct SSHConfigLibraryTests {
    private static func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tether-config-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private struct ReadFailed: Error {}

    @Test func aFailedReadKeepsTheHostsAndNeverWrites() throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config")
        let original = "Host alpha\n  HostName alpha.example.com\n\nHost beta\n  HostName 192.0.2.10\n"
        try Data(original.utf8).write(to: url)

        var library = SSHConfigLibrary(mainURL: url)
        #expect(library.aliases == ["alpha", "beta"])

        // The next read fails: the hosts stay, and the file is marked as not to be written.
        library.reload(read: { _ in throw ReadFailed() })
        #expect(library.aliases == ["alpha", "beta"])
        #expect(library.unreadable == [url.standardizedFileURL.path])
        #expect(throws: SSHConfigLibrary.UnreadableFile.self) {
            try library.edit(alias: nil, backupDirectory: nil) { doc in doc = SSHConfigDocument(text: "Host gamma\n", sourceURL: url) }
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == original)

        // Readable again: edits work.
        library.reload()
        #expect(library.unreadable.isEmpty)
        try library.edit(alias: nil, backupDirectory: nil) { doc in doc = SSHConfigDocument(text: original + "\nHost gamma\n", sourceURL: url) }
        #expect(SSHConfigLibrary(mainURL: url).aliases == ["alpha", "beta", "gamma"])
    }

    /// The kept copy's Include lines are still followed: the hosts of the files it includes stay too.
    @Test func aFailedReadKeepsTheIncludedHosts() throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config")
        let extra = dir.appendingPathComponent("extra")
        try Data("Host gamma\n  HostName gamma.example.com\n".utf8).write(to: extra)
        try Data("Include \(extra.path)\n\nHost alpha\n  HostName 192.0.2.11\n".utf8).write(to: url)

        var library = SSHConfigLibrary(mainURL: url)
        #expect(Set(library.aliases) == ["alpha", "gamma"])
        let main = url.standardizedFileURL.path
        library.reload(read: { u in
            if u.standardizedFileURL.path == main { throw ReadFailed() }
            return try String(contentsOf: u, encoding: .utf8)
        })
        #expect(Set(library.aliases) == ["alpha", "gamma"])
        #expect(library.unreadable == [main])
    }

    @Test func aFailedFirstReadShowsNothingAndWritesNothing() throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config")
        // Not UTF-8: unreadable as text.
        try Data([0x48, 0x6f, 0x73, 0x74, 0x20, 0xff, 0xfe, 0x0a]).write(to: url)
        var library = SSHConfigLibrary(mainURL: url)
        #expect(!library.unreadable.isEmpty)
        #expect(throws: SSHConfigLibrary.UnreadableFile.self) {
            try library.edit(alias: nil, backupDirectory: nil) { doc in doc = SSHConfigDocument(text: "Host gamma\n", sourceURL: url) }
        }
        #expect(try Data(contentsOf: url) == Data([0x48, 0x6f, 0x73, 0x74, 0x20, 0xff, 0xfe, 0x0a]))
    }

    @Test func aMissingFileIsSimplyEmpty() throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config")
        var library = SSHConfigLibrary(mainURL: url)
        #expect(library.unreadable.isEmpty && library.aliases.isEmpty)
        try library.edit(alias: nil, backupDirectory: nil) { doc in doc = SSHConfigDocument(text: "Host alpha\n", sourceURL: url) }
        #expect(SSHConfigLibrary(mainURL: url).aliases == ["alpha"])
    }
}

/// Multiple source roots: order, editing a chosen destination and moving hosts.
@Suite struct SSHConfigMultiSourceTests {
    private static func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tether-multi-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return dir
    }

    private static func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @Test func readsRootsInOrderAndFirstDefinitionWins() throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let privateURL = dir.appendingPathComponent("private/private.conf")
        let externalURL = dir.appendingPathComponent("external.conf")
        let sharedURL = dir.appendingPathComponent("shared/config")
        try Self.write("Host shared-only\n  HostName shared.example.com\nHost private\n  HostName private.example.com\n", to: privateURL)
        try Self.write("Host external-only\n  HostName external.example.com\nHost shared-only\n  HostName external.example.com\n", to: externalURL)
        try Self.write("Host shared-only\n  HostName other.example.com\nHost shared\n  HostName shared.example.com\n", to: sharedURL)

        let roots: [SSHConfigRoot] = [
            SSHConfigRoot(id: "private", kind: .tetherPrivate, name: "Tether Private", url: privateURL),
            SSHConfigRoot(id: "external:a", kind: .external, name: "External", url: externalURL),
            SSHConfigRoot.shared(url: sharedURL),
        ]
        let library = SSHConfigLibrary(roots: roots)
        #expect(library.aliases == ["shared-only", "private", "external-only", "shared"])
        #expect(library.entry(for: "shared-only")?.hostName == "shared.example.com")
        #expect(library.entry(for: "private")?.hostName == "private.example.com")
        #expect(library.entry(for: "external-only")?.hostName == "external.example.com")
        #expect(library.entry(for: "shared")?.hostName == "shared.example.com")
        #expect(library.rootID(for: "private") == "private")
        #expect(library.rootID(for: "external-only") == "external:a")
        #expect(library.rootID(for: "shared") == "shared")
    }

    @Test func newHostsGoToTheChosenRoot() throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let privateURL = dir.appendingPathComponent("private/private.conf")
        let sharedURL = dir.appendingPathComponent("shared/config")
        let externalURL = dir.appendingPathComponent("external.conf")
        try Self.write("Host shared\n  HostName shared.example.com\n", to: sharedURL)
        let roots: [SSHConfigRoot] = [
            SSHConfigRoot(id: "private", kind: .tetherPrivate, name: "Tether Private", url: privateURL),
            SSHConfigRoot(id: "external:a", kind: .external, name: "External", url: externalURL),
            SSHConfigRoot.shared(url: sharedURL),
        ]
        var library = SSHConfigLibrary(roots: roots)
        try library.edit(alias: nil, rootID: "external:a", backupDirectory: nil) { doc in
            try doc.addHost("new-host", options: [("HostName", "new.example.com")])
        }
        #expect(library.aliases == ["new-host", "shared"])
        #expect(library.rootID(for: "new-host") == "external:a")
        #expect(try String(contentsOf: externalURL, encoding: .utf8).contains("Host new-host"))
        #expect(((try? String(contentsOf: privateURL, encoding: .utf8)) ?? "").contains("new-host") == false)

        try library.edit(alias: nil, rootID: "private", backupDirectory: nil) { doc in
            try doc.addHost("private-host", options: [("HostName", "192.0.2.10")])
        }
        #expect(library.aliases == ["private-host", "new-host", "shared"])
        let attrs = try FileManager.default.attributesOfItem(atPath: privateURL.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: privateURL.deletingLastPathComponent().path)
        #expect((dirAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o700)
    }

    @Test func movingAHostKeepsItsOptionsAndWritesBackups() throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let privateURL = dir.appendingPathComponent("private/private.conf")
        let sharedURL = dir.appendingPathComponent("shared/config")
        try Self.write("Host existing\n  HostName existing.example.com\n", to: privateURL)
        try Self.write("Host moved\n  HostName moved.example.com\n  User deploy\n  Port 2222\n  IdentityFile ~/.ssh/id_ed25519\n\nHost stay\n  HostName stay.example.com\n", to: sharedURL)
        let backups = dir.appendingPathComponent("backups")
        let roots: [SSHConfigRoot] = [
            SSHConfigRoot(id: "private", kind: .tetherPrivate, name: "Tether Private", url: privateURL),
            SSHConfigRoot.shared(url: sharedURL),
        ]
        var library = SSHConfigLibrary(roots: roots)
        try library.saveHost(oldAlias: "moved", newAlias: "moved-new", rootID: "private",
                              options: library.entry(for: "moved")!.options.map { ($0.key, $0.value) },
                              backupDirectory: backups)
        #expect(library.aliases == ["existing", "moved-new", "stay"])
        #expect(library.rootID(for: "moved-new") == "private")
        #expect(library.entry(for: "moved-new")?.hostName == "moved.example.com")
        #expect(library.entry(for: "moved-new")?.user == "deploy")
        #expect(library.entry(for: "moved-new")?.port == 2222)
        let sharedText = try String(contentsOf: sharedURL, encoding: .utf8)
        #expect(!sharedText.contains("Host moved"))
        #expect(sharedText.contains("Host stay"))
        let privateText = try String(contentsOf: privateURL, encoding: .utf8)
        #expect(privateText.contains("Host moved-new"))
        #expect(!privateText.contains("Host moved\n"))
        let backupFiles = try FileManager.default.contentsOfDirectory(atPath: backups.path)
        #expect(backupFiles.filter { $0.hasSuffix(".bak") }.count == 2)
    }

    @Test func movingToAnExistingAliasChangesNothing() throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let privateURL = dir.appendingPathComponent("private.conf")
        let sharedURL = dir.appendingPathComponent("config")
        try Self.write("Host private\n  HostName 192.0.2.20\n", to: privateURL)
        let sharedText = "Host source\n  HostName source.example.com\n"
        try Self.write(sharedText, to: sharedURL)
        let roots: [SSHConfigRoot] = [
            SSHConfigRoot(id: "private", kind: .tetherPrivate, name: "Tether Private", url: privateURL),
            SSHConfigRoot.shared(url: sharedURL),
        ]
        var library = SSHConfigLibrary(roots: roots)
        let privateBefore = try String(contentsOf: privateURL, encoding: .utf8)
        #expect(throws: SSHConfigDocument.EditError.self) {
            try library.saveHost(oldAlias: "source", newAlias: "private", rootID: "private",
                                  options: [("HostName", "192.0.2.30")], backupDirectory: nil)
        }
        #expect(try String(contentsOf: privateURL, encoding: .utf8) == privateBefore)
        #expect(try String(contentsOf: sharedURL, encoding: .utf8) == sharedText)
    }

    @Test func editingInTheSameRootKeepsAHostInItsIncludedFile() throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sharedURL = dir.appendingPathComponent("config")
        let included = dir.appendingPathComponent("extra.conf")
        try Self.write("Include \(included.path)\n", to: sharedURL)
        try Self.write("Host included\n  HostName old.example.com\n", to: included)
        let roots: [SSHConfigRoot] = [
            SSHConfigRoot(id: "private", kind: .tetherPrivate, name: "Tether Private", url: dir.appendingPathComponent("private.conf")),
            SSHConfigRoot.shared(url: sharedURL),
        ]
        var library = SSHConfigLibrary(roots: roots)
        #expect(library.rootID(for: "included") == "shared")
        try library.saveHost(oldAlias: "included", newAlias: "included", rootID: "shared",
                              options: [("HostName", "new.example.com")], backupDirectory: nil)
        #expect(try String(contentsOf: included, encoding: .utf8).contains("new.example.com"))
        #expect(try String(contentsOf: sharedURL, encoding: .utf8) == "Include \(included.path)\n")
        #expect(library.entry(for: "included")?.hostName == "new.example.com")
    }
}
