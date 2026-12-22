import Foundation
import Testing
import TetherCore
@testable import FileTransferKit

@Suite struct FileBrowserRevealLogicTests {
    @Test func matchesSingleAndMultipleRowsAndReturnsRange() {
        let files = [
            RemoteFile(name: "alpha.txt", path: "/srv/alpha.txt", kind: .file),
            RemoteFile(name: "beta.txt", path: "/srv/beta.txt", kind: .file),
            RemoteFile(name: "gamma.txt", path: "/srv/gamma.txt", kind: .file),
            RemoteFile(name: "zeta.txt", path: "/srv/zeta.txt", kind: .file),
        ]

        let single = FileBrowserReveal.match(names: ["gamma.txt"], in: files)
        #expect(single?.firstID == "/srv/gamma.txt")
        #expect(single?.firstIndex == 2)
        #expect(single?.indexRange == 2...2)
        #expect(single?.selectedIDs == ["/srv/gamma.txt"])

        let multi = FileBrowserReveal.match(names: ["zeta.txt", "beta.txt"], in: files)
        #expect(multi?.firstID == "/srv/beta.txt")
        #expect(multi?.firstIndex == 1)
        #expect(multi?.indexRange == 1...3)
        #expect(multi?.selectedIDs == ["/srv/beta.txt", "/srv/zeta.txt"])

        #expect(FileBrowserReveal.match(names: ["missing.txt"], in: files) == nil)
        #expect(FileBrowserReveal.match(names: [], in: files) == nil)

        // With parentFolder set, a same-named file inside an expanded subfolder does not steal reveal.
        let treeRows = [
            RemoteFile(name: "sub", path: "/srv/sub", kind: .directory),
            RemoteFile(name: "report.txt", path: "/srv/sub/report.txt", kind: .file),
            RemoteFile(name: "report.txt", path: "/srv/report.txt", kind: .file),
        ]
        let direct = FileBrowserReveal.match(names: ["report.txt"], in: treeRows, parentFolder: "/srv")
        #expect(direct?.firstID == "/srv/report.txt")
        #expect(direct?.firstIndex == 2)
        #expect(direct?.selectedIDs == ["/srv/report.txt"])
    }

    @Test @MainActor func extractsArrivedNamesIncludingRenamedAndPartialSuccess() {
        let completed1 = TransferItem(
            direction: .upload,
            method: .scp,
            target: .alias("web"),
            localURL: URL(fileURLWithPath: "/tmp/report.pdf"),
            remotePath: "/srv/docs",
            remoteName: "report-2.pdf",
            entries: [TransferEntry(from: "/tmp/report.pdf", to: "/srv/docs/report-2.pdf", renamed: true)]
        )
        completed1.state = .completed

        let failed = TransferItem(
            direction: .upload,
            method: .scp,
            target: .alias("web"),
            localURL: URL(fileURLWithPath: "/tmp/broken.bin"),
            remotePath: "/srv/docs",
            remoteName: "broken.bin",
            entries: [TransferEntry(from: "/tmp/broken.bin", to: "/srv/docs/broken.bin")]
        )
        failed.state = .failed("disconnected")

        let archive = TransferItem(
            direction: .upload,
            method: .archive,
            target: .alias("web"),
            localURL: URL(fileURLWithPath: "/tmp/batch"),
            remotePath: "/srv/docs",
            entries: [
                TransferEntry(from: "/tmp/a.txt", to: "/srv/docs/a.txt"),
                TransferEntry(from: "/tmp/b.txt", to: "/srv/docs/b-1.txt", renamed: true),
            ]
        )
        archive.state = .completed

        let arrived = FileBrowserReveal.arrivedNames(from: [completed1, failed, archive], fallback: ["fallback.txt"])
        #expect(arrived == ["report-2.pdf", "a.txt", "b-1.txt"])
    }
}
