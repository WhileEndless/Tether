import Foundation
import Testing
import TetherCore
import TestSupport
@testable import SSHTransport

@Suite struct SSHConfigSourcesTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tether-options-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func settingsOptionsAlwaysPassTheDerivedConfig() {
        var settings = AppSettings()
        settings.sshConfigPath = "/tmp/tether-example-shared-config"
        let expected = SSHConfigComposer.effectiveURL(for: settings)
        let options = SSHOptions(settings: settings)
        #expect(options.configFile == expected)
        #expect(options.commonOptions().prefix(2) == ["-F", expected.path])
        #expect(options.resolveArguments(target: .alias("alpha")).prefix(2) == ["-F", expected.path])
        #expect(options.masterArguments(target: .alias("alpha"), controlPath: "/tmp/sock", logFile: nil, proxyCommand: nil).prefix(2)
                == ["-F", expected.path])
    }

    @Test func sourceOrderDecidesWhatSSHActuallyUses() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let privateURL = dir.appendingPathComponent("private.conf")
        let externalURL = dir.appendingPathComponent("external.conf")
        let sharedURL = dir.appendingPathComponent("shared.conf")
        try Data("Host alpha\n  HostName private.example.com\n  Port 2222\n".utf8).write(to: privateURL)
        try Data("Host beta\n  HostName external.example.com\n  User extuser\n".utf8).write(to: externalURL)
        try Data("Host *\n  User shareddefault\n  Port 2022\n".utf8).write(to: sharedURL)

        var settings = AppSettings()
        settings.sshConfigPath = sharedURL.path
        settings.externalSSHConfigs = [ExternalSSHConfig(name: "External", path: externalURL.path)]
        let effective = try SSHConfigComposer.writeEffectiveConfig(
            for: settings, directory: dir.appendingPathComponent("Effective"), privateConfigURL: privateURL
        )

        let ssh = "/usr/bin/ssh"
        guard FileManager.default.isExecutableFile(atPath: ssh) else { return }
        func resolved(_ alias: String) -> [String: String] {
            let result = BoundedProcess.run(ssh, ["-F", effective.path, "-G", alias], timeout: 10)
            var values: [String: String] = [:]
            for line in result.output.split(separator: "\n") {
                let parts = line.split(separator: " ", maxSplits: 1)
                if parts.count == 2 { values[String(parts[0])] = String(parts[1]) }
            }
            return values
        }

        let alpha = resolved("alpha")
        #expect(alpha["hostname"] == "private.example.com")
        #expect(alpha["port"] == "2222")
        #expect(alpha["user"] == "shareddefault")

        let beta = resolved("beta")
        #expect(beta["hostname"] == "external.example.com")
        #expect(beta["user"] == "extuser")
        #expect(beta["port"] == "2022")
    }
}
