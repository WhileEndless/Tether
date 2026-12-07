import Foundation
import Testing
import TetherCore
import SSHTransport
@testable import FileTransferKit

@Suite struct RsyncCommandBuilderTests {
    @Test func gatesFlagsByRsyncVersion() {
        let gnu3 = RsyncCapabilities(path: "/opt/homebrew/bin/rsync", rawVersionLine: "", versionString: "3.2.7",
                                     majorVersion: 3, minorVersion: 2, isOpenRsync: false)
        let open = RsyncCapabilities(path: "/usr/bin/rsync", rawVersionLine: "", versionString: "2.6.9",
                                     majorVersion: 2, minorVersion: 6, isOpenRsync: true)

        var opts = SyncOptions()
        opts.compareMode = .checksum
        opts.bandwidthLimitKBps = 2048
        opts.backupOverwritten = true
        opts.backupDirName = ".sync-bak"
        opts.deletionMode = .propagate
        opts.respectGitignore = true
        opts.maxFileSize = "100M"
        opts.extraRsyncArgs = "--chmod=Du=rwx --exclude='secret file.txt'"

        let flags3 = RsyncCommandBuilder.baseFlags(options: opts, capabilities: gnu3, includeDelete: true, remoteRsyncPath: "sudo rsync")
        #expect(flags3.contains("--info=progress2"))
        #expect(!flags3.contains("--progress"))
        #expect(flags3.contains("-c"))
        #expect(flags3.contains("--bwlimit=2048"))
        #expect(flags3.contains("--backup"))
        #expect(flags3.contains("--backup-dir=.sync-bak"))
        #expect(flags3.contains("--delete"))
        #expect(flags3.contains("--filter=:- .gitignore"))
        #expect(flags3.contains("--max-size=100M"))
        #expect(flags3.contains("--rsync-path=sudo rsync"))
        #expect(flags3.contains("--chmod=Du=rwx"))
        #expect(flags3.contains("--exclude=secret file.txt"))

        let flagsOpen = RsyncCommandBuilder.baseFlags(options: opts, capabilities: open, includeDelete: true)
        #expect(!flagsOpen.contains("--info=progress2"))
        #expect(flagsOpen.contains("--progress"))
    }

    @Test func selectiveFilesFromOmitsDeleteAndUsesFrom0() {
        let gnu3 = RsyncCapabilities(path: "/usr/bin/rsync", rawVersionLine: "", versionString: "3.2.7",
                                     majorVersion: 3, minorVersion: 2, isOpenRsync: false)
        var opts = SyncOptions()
        opts.deletionMode = .propagate
        let inv = RsyncCommandBuilder.localInvocation(
            sourceSpec: "/tmp/a/",
            destinationSpec: "/tmp/b/",
            remoteTarget: nil,
            sshOptions: nil,
            options: opts,
            capabilities: gnu3,
            relativePaths: ["one.txt", "sub/two three.txt"]
        )
        #expect(inv.arguments.contains("-d"))
        #expect(!inv.arguments.contains("-r"))
        #expect(inv.arguments.contains("--files-from=-"))
        #expect(inv.arguments.contains("--from0"))
        #expect(!inv.arguments.contains("--delete"))
        #expect(inv.arguments.contains("--"))
        #expect(inv.filesFromInput == Data("one.txt\0sub/two three.txt\0".utf8))
    }

    @Test func sanitizesDangerousExtraArgsAndFormatsMultiWordRsyncPath() {
        let filtered = RsyncCommandBuilder.safeExtraRsyncArgs(
            "-v -e 'ssh -p 22' --rsh=evil --delete --delete-excluded --files-from=/etc/passwd --from0 --remove-source-files --rsync-path 'bad' --chmod=D755"
        )
        #expect(filtered == ["-v", "--chmod=D755"])

        let gnu3 = RsyncCapabilities(path: "/usr/bin/rsync", rawVersionLine: "", versionString: "3.2.7",
                                     majorVersion: 3, minorVersion: 2, isOpenRsync: false)
        var opts = SyncOptions()
        opts.sourceRsyncPath = "sudo rsync"
        let cmdProtected = RsyncCommandBuilder.directRemoteCommand(
            sourcePath: "/srv/src",
            peerHostSpec: "user@peer.example.com",
            peerPort: 2222,
            peerPath: "/srv/my dir",
            pull: false,
            options: opts,
            sourceCapabilities: gnu3,
            selectiveFilesFrom: true,
            peerSupportsProtectArgs: true
        )
        #expect(cmdProtected.hasPrefix("sudo rsync "))
        #expect(cmdProtected.contains("--protect-args"))
        #expect(cmdProtected.contains("--"))

        let cmdEscaped = RsyncCommandBuilder.directRemoteCommand(
            sourcePath: "/srv/src",
            peerHostSpec: "user@peer.example.com",
            peerPort: nil,
            peerPath: "/srv/my dir",
            pull: false,
            options: opts,
            sourceCapabilities: gnu3,
            selectiveFilesFrom: true,
            peerSupportsProtectArgs: false
        )
        #expect(!cmdEscaped.contains("--protect-args"))
        #expect(RsyncCommandBuilder.remoteShellEscapePath("/srv/my dir/") == #"/srv/my\ dir/"#)
        #expect(cmdEscaped.contains("user@peer.example.com:/srv/my") && cmdEscaped.contains("dir/"))
    }

    @Test func buildsSSHTransportWithControlMasterAndAdhocPort() {
        var ssh = SSHOptions()
        ssh.controlPath = "/tmp/tether-test/ctrl"
        let cmd = RsyncCommandBuilder.sshTransportCommand(
            for: .adhoc(user: "user", host: "192.0.2.10", port: 2222, jump: "jump.example.com"),
            sshOptions: ssh
        )
        #expect(cmd.contains("ControlPath=/tmp/tether-test/ctrl"))
        #expect(cmd.contains("-p"))
        #expect(cmd.contains("2222"))
        #expect(cmd.contains("-l"))
        #expect(cmd.contains("user"))
        // Shared connection carries jump host, so -J is omitted when controlPath is active.
        #expect(!cmd.contains("-J"))
    }

    @Test func splitsQuotedShellArguments() {
        let tokens = RsyncCommandBuilder.splitShellArguments(#"--exclude="my folder/*.tmp" --chmod='D755' -v --log-file=a\ b.log"#)
        #expect(tokens == ["--exclude=my folder/*.tmp", "--chmod=D755", "-v", "--log-file=a b.log"])
    }
}
