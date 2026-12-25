import Foundation
import Testing
import TetherCore

@Suite struct CyberduckImportTests {
    private func plist(_ values: [String: Any], binary: Bool = false) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: values, format: binary ? .binary : .xml, options: 0)
    }

    private func withTemporaryDirectory(_ body: (URL) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tether-cyberduck-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        try body(url)
    }

    @Test func parsesSFTPBookmarkWithNewKeyField() throws {
        let data = try plist([
            "Protocol": "sftp",
            "Hostname": "prod.example.com",
            "Username": "deploy",
            "Port": 2222,
            "Nickname": "Production",
            "Comment": "Web server",
            "Path": "/var/www",
            "Private Key File Dictionary": ["Path": "~/.ssh/deploy_ed25519"],
        ])
        let bookmark = try CyberduckBookmarkReader.parse(data: data, sourceFile: "prod.duck")
        #expect(bookmark.isSFTP)
        #expect(bookmark.hostname == "prod.example.com")
        #expect(bookmark.username == "deploy")
        #expect(bookmark.port == 2222)
        #expect(bookmark.nickname == "Production")
        #expect(bookmark.comment == "Web server")
        #expect(bookmark.initialPath == "/var/www")
        #expect(bookmark.privateKeyPath == "~/.ssh/deploy_ed25519")
        #expect(CyberduckImportRules.validationIssue(for: bookmark) == nil)
    }

    @Test func parsesLegacyKeyFieldAndStringPort() throws {
        let data = try plist([
            "Protocol": "sftp",
            "Hostname": "legacy.example.com",
            "Username": "user",
            "Port": "2200",
            "Private Key File": " /home/user/.ssh/id_rsa ",
        ], binary: true)
        let bookmark = try CyberduckBookmarkReader.parse(data: data, sourceFile: "legacy.duck")
        #expect(bookmark.port == 2200)
        #expect(bookmark.privateKeyPath == "/home/user/.ssh/id_rsa")
        #expect(CyberduckImportRules.validationIssue(for: bookmark) == nil)
    }

    @Test func rejectsMalformedAndMissingProtocol() {
        #expect(throws: CyberduckBookmarkParseError.invalidPropertyList) {
            try CyberduckBookmarkReader.parse(data: Data("not a plist".utf8), sourceFile: "bad.duck")
        }
        #expect(throws: CyberduckBookmarkParseError.invalidPropertyList) {
            let notADictionary = try PropertyListSerialization.data(fromPropertyList: ["a", "b"], format: .xml, options: 0)
            try CyberduckBookmarkReader.parse(data: notADictionary, sourceFile: "array.duck")
        }
        #expect(throws: CyberduckBookmarkParseError.missingProtocol) {
            try CyberduckBookmarkReader.parse(data: try plist(["Hostname": "x.example.com"]), sourceFile: "none.duck")
        }
    }

    @Test func nonSFTPAndInvalidFieldsAreBlocked() throws {
        let ftp = CyberduckBookmark(sourceFile: "ftp.duck", nickname: "FTP", protocolName: "ftp",
                                    hostname: "ftp.example.com", username: "u", port: nil,
                                    privateKeyPath: nil, comment: "", initialPath: nil)
        #expect(CyberduckImportRules.validationIssue(for: ftp) != nil)

        let noHost = CyberduckBookmark(sourceFile: "x.duck", nickname: "X", protocolName: "sftp",
                                       hostname: " ", username: "u", port: nil,
                                       privateKeyPath: nil, comment: "", initialPath: nil)
        #expect(CyberduckImportRules.validationIssue(for: noHost) != nil)

        let badPort = CyberduckBookmark(sourceFile: "x.duck", nickname: "X", protocolName: "sftp",
                                        hostname: "x.example.com", username: "u", port: nil,
                                        portIsInvalid: true, privateKeyPath: nil, comment: "", initialPath: nil)
        #expect(CyberduckImportRules.validationIssue(for: badPort) != nil)

        let control = CyberduckBookmark(sourceFile: "x.duck", nickname: "X", protocolName: "sftp",
                                        hostname: "x.example.com", username: "user\nHost evil",
                                        port: nil, privateKeyPath: nil, comment: "", initialPath: nil)
        #expect(CyberduckImportRules.validationIssue(for: control) != nil)
    }

    @Test func aliasSuggestionsAreSafeAndUnique() {
        #expect(CyberduckImportRules.aliasBase(nickname: "  My Server #1 ", hostname: "x.example.com") == "My-Server-1")
        #expect(CyberduckImportRules.aliasBase(nickname: "", hostname: "box.example.com") == "box.example.com")
        #expect(CyberduckImportRules.aliasBase(nickname: "   ", hostname: "   ") == "cyberduck")
        #expect(CyberduckImportRules.uniqueAlias(base: "prod", taken: ["prod"]) == "prod-2")
        #expect(CyberduckImportRules.uniqueAlias(base: "prod", taken: ["prod", "prod-2"]) == "prod-3")
        #expect(!CyberduckImportRules.isValidAlias("bad alias"))
        #expect(!CyberduckImportRules.isValidAlias("bad#alias"))
    }

    @Test func keyPathsAreCheckedWithoutReadingKeyContents() throws {
        try withTemporaryDirectory { directory in
            let key = directory.appendingPathComponent("id_ed25519")
            try Data("not a real key".utf8).write(to: key)
            let publicKey = directory.appendingPathComponent("id_ed25519.pub")
            try Data("ssh-ed25519 AAAA".utf8).write(to: publicKey)
            let home = directory

            let good = CyberduckImportRules.identityFile(for: "~/id_ed25519", home: home)
            #expect(good.identityFile == "~/id_ed25519")
            #expect(good.warning == nil)

            let missing = CyberduckImportRules.identityFile(for: "~/missing", home: home)
            #expect(missing.identityFile == nil)
            #expect(missing.warning != nil)

            let pub = CyberduckImportRules.identityFile(for: "~/id_ed25519.pub", home: home)
            #expect(pub.identityFile == nil)
            #expect(pub.warning != nil)

            let directoryPath = CyberduckImportRules.identityFile(for: "~", home: home)
            #expect(directoryPath.identityFile == nil)

            let control = CyberduckImportRules.identityFile(for: "~/id\u{0000}", home: home)
            #expect(control.identityFile == nil)
        }
    }

    @Test func initialDirectoryAndNotesAreSanitized() {
        #expect(CyberduckImportRules.initialDirectory("/srv/app") == "/srv/app")
        #expect(CyberduckImportRules.initialDirectory("relative") == nil)
        #expect(CyberduckImportRules.initialDirectory("/bad\npath") == nil)
        #expect(CyberduckImportRules.notes("  hello  ") == "hello")
        #expect(CyberduckImportRules.notes(String(repeating: "a", count: 5_000)).count == 4_000)
    }

    @Test func readsDirectoryAndReportsInvalidFiles() throws {
        try withTemporaryDirectory { directory in
            let good = try plist([
                "Protocol": "sftp", "Hostname": "one.example.com", "Username": "u", "Nickname": "One",
            ])
            try good.write(to: directory.appendingPathComponent("one.duck"))
            let bad = try plist(["Protocol": "ftp", "Hostname": "two.example.com"])
            try bad.write(to: directory.appendingPathComponent("two.duck"))
            try Data("broken".utf8).write(to: directory.appendingPathComponent("three.duck"))
            try Data("ignored".utf8).write(to: directory.appendingPathComponent("readme.txt"))

            let result = CyberduckBookmarkReader.read(directory: directory)
            #expect(result.bookmarks.count == 2)
            #expect(result.bookmarks.contains { $0.hostname == "one.example.com" })
            #expect(result.bookmarks.contains { $0.hostname == "two.example.com" })
            #expect(result.failures.count == 1)
            #expect(!result.failures[0].contains(directory.path))
        }
    }

    @Test func defaultDirectoriesUseTheGroupContainerFirst() {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("example", isDirectory: true)
        let dirs = CyberduckBookmarkReader.defaultBookmarkDirectories(home: home)
        #expect(dirs.count == 2)
        #expect(dirs[0].path.hasSuffix("G69SCX94XU.duck/Library/Application Support/duck/Bookmarks"))
        #expect(dirs[1].path.hasSuffix("Application Support/Cyberduck/Bookmarks"))
    }
}
