import Foundation
import Testing
import TetherCore

@Suite struct SSHConfigSourceTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tether-sources-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func sourcesAreOrderedPrivateExternalThenShared() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let privateURL = dir.appendingPathComponent("private.conf")
        let first = ExternalSSHConfig(name: "Work", path: dir.appendingPathComponent("work.conf").path)
        let second = ExternalSSHConfig(name: "Disabled", path: dir.appendingPathComponent("off.conf").path, enabled: false)
        var settings = AppSettings()
        settings.sshConfigPath = dir.appendingPathComponent("shared").path
        settings.externalSSHConfigs = [first, second]
        let sources = settings.sshConfigSources(privateConfigURL: privateURL)
        #expect(sources.map(\.kind) == [.tetherPrivate, .external, .external, .shared])
        #expect(sources.map(\.id) == [SSHConfigSourceDescriptor.privateID, first.sourceID, second.sourceID, SSHConfigSourceDescriptor.sharedID])
        #expect(settings.activeSSHConfigSources(privateConfigURL: privateURL).map(\.id)
                == [SSHConfigSourceDescriptor.privateID, first.sourceID, SSHConfigSourceDescriptor.sharedID])
    }

    @Test func defaultNewHostSourceFallsBackWhenRemovedOrDisabled() {
        var settings = AppSettings()
        #expect(settings.resolvedDefaultNewHostSourceID == SSHConfigSourceDescriptor.privateID)
        let external = ExternalSSHConfig(path: "/tmp/example.conf")
        settings.externalSSHConfigs = [external]
        settings.defaultNewHostSourceID = external.sourceID
        #expect(settings.resolvedDefaultNewHostSourceID == external.sourceID)
        settings.externalSSHConfigs[0].enabled = false
        #expect(settings.resolvedDefaultNewHostSourceID == SSHConfigSourceDescriptor.privateID)
        settings.defaultNewHostSourceID = SSHConfigSourceDescriptor.sharedID
        #expect(settings.resolvedDefaultNewHostSourceID == SSHConfigSourceDescriptor.sharedID)
    }

    @Test func effectiveTextIncludesSystemConfigOnlyForTheDefaultSharedPath() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let privateURL = dir.appendingPathComponent("private/private.conf")
        let externalURL = dir.appendingPathComponent("with space/external.conf")
        let external = ExternalSSHConfig(name: "Extra", path: externalURL.path)
        var settings = AppSettings()
        settings.externalSSHConfigs = [external, ExternalSSHConfig(path: dir.appendingPathComponent("missing.conf").path, enabled: false)]
        let text = try SSHConfigComposer.text(for: settings, privateConfigURL: privateURL)
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines[1].hasPrefix("Include \""))
        #expect(lines[1].contains("private.conf"))
        #expect(lines[2].contains("with space/external.conf"))
        #expect(lines[3].contains("/.ssh/config"))
        #expect(lines[4] == "Include \"/etc/ssh/ssh_config\"")
        #expect(!text.contains("missing.conf"))

        settings.sshConfigPath = dir.appendingPathComponent("shared").path
        let custom = try SSHConfigComposer.text(for: settings, privateConfigURL: privateURL)
        #expect(custom.contains("shared"))
        #expect(!custom.contains("/etc/ssh/ssh_config"))
        #expect(!custom.contains("/.ssh/config"))
    }

    @Test func effectiveFileIsPrivateAndItsNameFollowsTheSourceList() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let privateURL = dir.appendingPathComponent("private.conf")
        var settings = AppSettings()
        settings.sshConfigPath = dir.appendingPathComponent("shared").path
        let firstURL = try SSHConfigComposer.writeEffectiveConfig(for: settings, directory: dir.appendingPathComponent("Effective"),
                                                                  privateConfigURL: privateURL)
        let attrs = try FileManager.default.attributesOfItem(atPath: firstURL.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: firstURL.deletingLastPathComponent().path)
        #expect((dirAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        let firstData = try Data(contentsOf: firstURL)

        let secondURL = try SSHConfigComposer.writeEffectiveConfig(for: settings, directory: dir.appendingPathComponent("Effective"),
                                                                   privateConfigURL: privateURL)
        #expect(secondURL == firstURL)
        #expect(try Data(contentsOf: secondURL) == firstData)

        settings.externalSSHConfigs = [ExternalSSHConfig(path: dir.appendingPathComponent("extra.conf").path)]
        let thirdURL = try SSHConfigComposer.writeEffectiveConfig(for: settings, directory: dir.appendingPathComponent("Effective"),
                                                                  privateConfigURL: privateURL)
        #expect(thirdURL != firstURL)
        #expect(try String(contentsOf: thirdURL, encoding: .utf8).contains("extra.conf"))
    }

    @Test func invalidExternalPathsAreIgnoredAndInvalidIncludePathsFailClosed() throws {
        var settings = AppSettings()
        settings.externalSSHConfigs = [ExternalSSHConfig(path: "bad\npath")]
        #expect(settings.sshConfigSources(privateConfigURL: URL(fileURLWithPath: "/tmp/private")).count == 2)
        #expect(settings.sshConfigSources(privateConfigURL: URL(fileURLWithPath: "/tmp/private")).allSatisfy { !$0.path.contains("\n") })
    }

    @Test func securitySettingsCarryTheNewSourceFields() throws {
        var settings = AppSettings()
        let external = ExternalSSHConfig(name: "Team", path: "/tmp/team.conf")
        settings.externalSSHConfigs = [external]
        settings.defaultNewHostSourceID = external.sourceID
        let security = SecuritySettings(settings)
        #expect(security.externalSSHConfigs == [external])
        #expect(security.defaultNewHostSourceID == external.sourceID)
        let decoded = try JSONDecoder().decode(SecuritySettings.self, from: JSONEncoder().encode(security))
        #expect(decoded == security)

        let old = try JSONDecoder().decode(SecuritySettings.self, from: Data(#"{"sshConfigPath":"/tmp/old"}"#.utf8))
        #expect(old.sshConfigPath == "/tmp/old")
        #expect(old.externalSSHConfigs.isEmpty)
        #expect(old.defaultNewHostSourceID == SSHConfigSourceDescriptor.privateID)
        #expect(security.differences(from: old).contains("External SSH config files"))
        #expect(security.differences(from: old).contains("Default SSH config source for new hosts"))
    }
}
