import Foundation
import Testing
import TetherCore
@testable import FileTransferKit

@Suite struct RsyncProbeTests {
    @Test func parsesGnuRsync3Capabilities() {
        let output = """
        rsync  version 3.2.7  protocol version 31
        Copyright (C) 1996-2022 by Andrew Tridgell, Wayne Davison, and others.
        """
        let caps = RsyncCapabilities.parse(versionOutput: output, path: "/opt/homebrew/bin/rsync")
        #expect(caps.majorVersion == 3)
        #expect(caps.minorVersion == 2)
        #expect(caps.versionString == "3.2.7")
        #expect(!caps.isOpenRsync)
        #expect(caps.supportsInfoProgress2)
        #expect(caps.supportsProtectArgs)
        #expect(caps.supportsMkpath)
    }

    @Test func parsesLegacyRsync269AndOpenRsyncCapabilities() {
        let legacy = RsyncCapabilities.parse(
            versionOutput: "rsync  version 2.6.9  protocol version 29\n",
            path: "/usr/bin/rsync"
        )
        #expect(legacy.majorVersion == 2)
        #expect(legacy.minorVersion == 6)
        #expect(!legacy.isOpenRsync)
        #expect(!legacy.supportsInfoProgress2)
        #expect(!legacy.supportsProtectArgs)
        #expect(!legacy.supportsMkpath)

        let open = RsyncCapabilities.parse(
            versionOutput: "openrsync: protocol version 29\nrsync version 2.6.9 compatible\n",
            path: "/usr/bin/rsync"
        )
        #expect(open.isOpenRsync)
        #expect(!open.supportsInfoProgress2)
        #expect(!open.supportsProtectArgs)
    }

    @Test func parsesRemoteProbeOutputAndGeneratesInstallSuggestions() {
        let missingOutput = """
        os=Linux
        uid=1000
        sudo=1
        pm=apt-get
        ssh=1
        dir_exists=1
        dir_writable=1
        dir_resolved=/srv/app
        """
        let env = RsyncProbe.parseRemoteOutput(missingOutput, target: .alias("app"))
        #expect(env.rsync == nil)
        #expect(env.hasSSH)
        #expect(env.directoryExists)
        #expect(env.directoryWritable)
        #expect(env.resolvedDirectory == "/srv/app")
        #expect(env.rsyncInstallSuggestion?.command == "sudo apt-get update && sudo apt-get install -y rsync")

        let noSudo = RsyncInstallSuggestion.build(package: "rsync", os: "Linux", pm: "dnf", isRoot: false, hasSudo: false)
        #expect(noSudo.command == "dnf install -y rsync")
        #expect(noSudo.note.contains("as root"))

        let brew = RsyncInstallSuggestion.build(package: "rsync", os: "Darwin", pm: "brew", isRoot: false, hasSudo: true)
        #expect(brew.command == "brew install rsync")

        let rootApk = RsyncInstallSuggestion.build(package: "rsync", os: "Linux", pm: "apk", isRoot: true, hasSudo: false)
        #expect(rootApk.command == "apk add rsync")
    }
}
