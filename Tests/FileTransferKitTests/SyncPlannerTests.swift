import Foundation
import Testing
import TetherCore
@testable import FileTransferKit

@Suite struct SyncPlannerTests {
    private func file(_ size: Int64, _ mtime: Int64, checksum: String? = nil) -> SyncFileFingerprint {
        SyncFileFingerprint(kind: .file, size: size, mtime: mtime, checksum: checksum)
    }

    @Test func detectsClockSkewIndependentChangesAndConflictsInTwoWaySync() {
        let profile = DirectorySyncProfile(
            sourceTarget: .alias("server-a"),
            sourcePath: "/srv/a",
            destinationTarget: .alias("server-b"),
            destinationPath: "/srv/b",
            direction: .bidirectional,
            conflictPolicy: .ask,
            options: SyncOptions(deletionMode: .propagate)
        )

        // Server A's clock is +300 seconds ahead of Server B's clock.
        let baseline = SyncBaselineSnapshot(profileID: profile.id, entries: [
            "unchanged.txt": SyncBaselineEntry(source: file(100, 1300), destination: file(100, 1000)),
            "only-a-edited.txt": SyncBaselineEntry(source: file(100, 1300), destination: file(100, 1000)),
            "only-b-edited.txt": SyncBaselineEntry(source: file(100, 1300), destination: file(100, 1000)),
            "both-edited.txt": SyncBaselineEntry(source: file(100, 1300), destination: file(100, 1000)),
            "deleted-on-a.txt": SyncBaselineEntry(source: file(50, 1300), destination: file(50, 1000)),
            "mod-a-del-b.txt": SyncBaselineEntry(source: file(50, 1300), destination: file(50, 1000)),
        ])

        let src = SyncManifest(directory: "/srv/a", serverEpoch: 2300, entries: [
            "unchanged.txt": file(100, 1300),
            "only-a-edited.txt": file(140, 1500),
            "only-b-edited.txt": file(100, 1300),
            "both-edited.txt": file(200, 1600),
            "mod-a-del-b.txt": file(90, 1650),
            "new-on-a.txt": file(12, 1700),
        ])
        let dst = SyncManifest(directory: "/srv/b", serverEpoch: 2000, entries: [
            "unchanged.txt": file(100, 1000),
            "only-a-edited.txt": file(100, 1000),
            "only-b-edited.txt": file(180, 1200),
            "both-edited.txt": file(250, 1350),
            "deleted-on-a.txt": file(50, 1000),
            "new-on-b.txt": file(24, 1400),
        ])

        let plan = SyncPlanner.plan(profile: profile, source: src, destination: dst, baseline: baseline)
        let byPath = Dictionary(uniqueKeysWithValues: plan.items.map { ($0.relativePath, $0) })

        #expect(byPath["unchanged.txt"] == nil)
        #expect(byPath["only-a-edited.txt"]?.action == .copyToDest)
        #expect(byPath["only-b-edited.txt"]?.action == .copyToSource)
        #expect(byPath["new-on-a.txt"]?.action == .copyToDest)
        #expect(byPath["new-on-b.txt"]?.action == .copyToSource)
        #expect(byPath["deleted-on-a.txt"]?.action == .deleteOnDest)

        #expect(byPath["both-edited.txt"]?.change == .conflict(.bothModified))
        #expect(byPath["both-edited.txt"]?.action == .unresolved)
        #expect(byPath["mod-a-del-b.txt"]?.change == .conflict(.modifiedOnSourceDeletedOnDest))
        #expect(byPath["mod-a-del-b.txt"]?.action == .unresolved)
        #expect(plan.conflicts.count == 2)
    }

    @Test func appliesConflictPoliciesAccuratelyWithClockOffset() {
        let baseProfile = DirectorySyncProfile(
            sourceTarget: .alias("a"),
            sourcePath: "/a",
            destinationTarget: .alias("b"),
            destinationPath: "/b",
            direction: .bidirectional
        )
        // A clock is +1000s ahead of B. A edited at 2050 (real 1050), B edited at 1100 (real 1100 -> B is newer!).
        let src = SyncManifest(directory: "/a", serverEpoch: 3000, entries: ["x.txt": file(10, 2050)])
        let dst = SyncManifest(directory: "/b", serverEpoch: 2000, entries: ["x.txt": file(20, 1100)])

        var pNewer = baseProfile; pNewer.conflictPolicy = .newerWins
        #expect(SyncPlanner.plan(profile: pNewer, source: src, destination: dst, baseline: nil).items.first?.action == .copyToSource)

        var pSource = baseProfile; pSource.conflictPolicy = .preferSource
        #expect(SyncPlanner.plan(profile: pSource, source: src, destination: dst, baseline: nil).items.first?.action == .copyToDest)

        var pTarget = baseProfile; pTarget.conflictPolicy = .preferTarget
        #expect(SyncPlanner.plan(profile: pTarget, source: src, destination: dst, baseline: nil).items.first?.action == .copyToSource)

        var pKeep = baseProfile; pKeep.conflictPolicy = .keepBoth
        #expect(SyncPlanner.plan(profile: pKeep, source: src, destination: dst, baseline: nil).items.first?.action == .keepBoth)

        var pSkip = baseProfile; pSkip.conflictPolicy = .skip
        #expect(SyncPlanner.plan(profile: pSkip, source: src, destination: dst, baseline: nil).items.first?.action == .skip)
    }

    @Test func oneWayPushDetectsDestinationDriftWhenAskPolicySet() {
        let profile = DirectorySyncProfile(
            sourceTarget: .alias("a"),
            sourcePath: "/a",
            destinationTarget: .alias("b"),
            destinationPath: "/b",
            direction: .push,
            conflictPolicy: .ask
        )
        let baseline = SyncBaselineSnapshot(profileID: profile.id, entries: [
            "app.conf": SyncBaselineEntry(source: file(100, 1000), destination: file(100, 1000)),
            "clean.conf": SyncBaselineEntry(source: file(100, 1000), destination: file(100, 1000)),
        ])
        let src = SyncManifest(directory: "/a", serverEpoch: 2000, entries: [
            "app.conf": file(120, 1500),
            "clean.conf": file(150, 1500),
        ])
        let dst = SyncManifest(directory: "/b", serverEpoch: 2000, entries: [
            "app.conf": file(130, 1400), // drifted externally on peer!
            "clean.conf": file(100, 1000), // untouched since baseline
        ])
        let plan = SyncPlanner.plan(profile: profile, source: src, destination: dst, baseline: baseline)
        let byPath = Dictionary(uniqueKeysWithValues: plan.items.map { ($0.relativePath, $0) })
        #expect(byPath["clean.conf"]?.change == .updateDest)
        #expect(byPath["clean.conf"]?.action == .copyToDest)
        #expect(byPath["app.conf"]?.change == .conflict(.destinationDrifted))
        #expect(byPath["app.conf"]?.action == .unresolved)
    }

    @Test func pathFilterMatchesExcludesIncludesAndSizes() {
        var opts = SyncOptions()
        opts.excludePatterns = [".git/", "node_modules/", "*.log", ".DS_Store"]
        opts.includePatterns = ["important.log"]
        opts.maxFileSize = "1M"
        let filter = SyncPathFilter(options: opts)

        #expect(!filter.shouldInclude(relativePath: ".git/HEAD", kind: .file, size: 20))
        #expect(!filter.shouldInclude(relativePath: "web/node_modules/pkg/index.js", kind: .file, size: 20))
        #expect(!filter.shouldInclude(relativePath: "debug.log", kind: .file, size: 20))
        #expect(filter.shouldInclude(relativePath: "important.log", kind: .file, size: 20))
        #expect(!filter.shouldInclude(relativePath: "huge.bin", kind: .file, size: 2 * 1024 * 1024))
        #expect(filter.shouldInclude(relativePath: "src/main.swift", kind: .file, size: 500))
    }

    @Test func formatsConflictCopyPathsSafely() {
        #expect(
            SyncPlanner.conflictCopyPath(for: "config/app.yaml", hostLabel: "prod-2.example.com", timestamp: "20261207-001000")
            == "config/app.conflict-prod-2-example-com-20261207-001000.yaml"
        )
        #expect(
            SyncPlanner.conflictCopyPath(for: ".env", hostLabel: "peer", timestamp: "20261207-001000")
            == ".env.conflict-peer-20261207-001000"
        )
    }

    @Test func parseManifestRejectsHeaderSpoofingAndUnsafePaths() {
        let raw = """
        @@EPOCH 1700000000
        @@DIR /srv/real-root
        @@END_HEADER
        f\t12\t1700000000\t\t\tok.txt
        @@DIR /etc
        @@EPOCH 9999999999
        f\t10\t1700000000\t\t\t../escape.txt
        f\t10\t1700000000\t\t\t/abs.txt
        f\t10\t1700000000\t\t\tsub/./bad.txt
        """
        let m = SyncPlanner.parseManifest(raw)
        #expect(m.directory == "/srv/real-root")
        #expect(m.serverEpoch == 1_700_000_000)
        #expect(Set(m.entries.keys) == ["ok.txt"])
    }

    @Test func buildBaselinePreservesPreviousEntryForExcludedPaths() {
        let profileID = UUID()
        let prev = SyncBaselineSnapshot(profileID: profileID, entries: [
            "conflict.txt": SyncBaselineEntry(source: file(10, 100), destination: file(10, 100)),
            "synced.txt": SyncBaselineEntry(source: file(10, 100), destination: file(10, 100)),
        ])
        let src = SyncManifest(directory: "/a", serverEpoch: 200, entries: [
            "conflict.txt": file(50, 200),
            "synced.txt": file(20, 200),
            "new-skipped.txt": file(30, 200),
        ])
        let dst = SyncManifest(directory: "/b", serverEpoch: 200, entries: [
            "conflict.txt": file(99, 200),
            "synced.txt": file(20, 200),
            "new-skipped.txt": file(44, 200),
        ])
        let next = SyncPlanner.buildBaseline(
            profileID: profileID,
            source: src,
            destination: dst,
            previous: prev,
            excludedPaths: ["conflict.txt", "new-skipped.txt"]
        )
        #expect(next.entries["synced.txt"]?.source.size == 20)
        #expect(next.entries["conflict.txt"]?.source.size == 10)
        #expect(next.entries["conflict.txt"]?.destination.size == 10)
        #expect(next.entries["new-skipped.txt"] == nil)
    }

    @Test func pathFilterRespectsPathnameGlobsAndByteSizeSuffixes() {
        #expect(SyncPathFilter.matches(pattern: "logs/*.log", path: "logs/app.log", isDirectory: false))
        #expect(!SyncPathFilter.matches(pattern: "logs/*.log", path: "logs/nested/app.log", isDirectory: false))
        #expect(SyncPathFilter.matches(pattern: "logs/**/*.log", path: "logs/nested/app.log", isDirectory: false))
        #expect(SyncPathFilter.parseByteSize("500B") == 500)
        #expect(SyncPathFilter.parseByteSize("10KB") == 10_240)
        #expect(SyncPathFilter.parseByteSize("2MB") == 2_097_152)
        #expect(SyncPathFilter.parseByteSize("999999999999999999T") == Int64.max)
    }
}
