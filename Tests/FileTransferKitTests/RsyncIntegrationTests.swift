import Foundation
import Testing
import TetherCore
import SSHTransport
@testable import FileTransferKit

/// End-to-end tests exercising real local `rsync` execution in isolated temporary directories.
/// Never touches real user data or network hosts.
@Suite struct RsyncIntegrationTests {
    @Test @MainActor func endToEndTwoWaySyncWithKeepBothConflictAndDeletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tether-sync-test-\(UUID())", isDirectory: true)
        let dirA = root.appendingPathComponent("dirA", isDirectory: true)
        let dirB = root.appendingPathComponent("dirB", isDirectory: true)
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let stageDir = root.appendingPathComponent("stage", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Initial seed on A and B.
        try "hello from A".write(to: dirA.appendingPathComponent("only-a.txt"), atomically: true, encoding: .utf8)
        try "hello from B".write(to: dirB.appendingPathComponent("only-b.txt"), atomically: true, encoding: .utf8)
        try "ignore me".write(to: dirA.appendingPathComponent("skip.log"), atomically: true, encoding: .utf8)

        var options = SyncOptions(deletionMode: .propagate)
        options.excludePatterns = ["*.log", ".DS_Store"]
        let profile = DirectorySyncProfile(
            name: "Integration Test",
            sourceTarget: .local,
            sourcePath: dirA.path,
            destinationTarget: .local,
            destinationPath: dirB.path,
            direction: .bidirectional,
            conflictPolicy: .keepBoth,
            alwaysPreview: false,
            options: options
        )

        let manager = SyncManager(options: { SSHOptions() }, stateDirectory: stateDir, stagingDirectory: stageDir)
        defer { manager.cancelAll() }

        // 1) Initial bidirectional sync.
        let run1 = manager.start(profile: profile, previewOnly: false, autoApplyIfClean: true)
        try await waitUntilFinished(run1)
        if case .failed(let msg) = run1.phase {
            Issue.record("First sync failed: \(msg)")
            return
        }
        #expect(FileManager.default.fileExists(atPath: dirB.appendingPathComponent("only-a.txt").path))
        #expect(FileManager.default.fileExists(atPath: dirA.appendingPathComponent("only-b.txt").path))
        #expect(!FileManager.default.fileExists(atPath: dirB.appendingPathComponent("skip.log").path))

        // 2) Create a real concurrent edit conflict on `only-a.txt` AND delete `only-b.txt` on A.
        try "version from A (newer)".write(to: dirA.appendingPathComponent("only-a.txt"), atomically: true, encoding: .utf8)
        try "version from B (conflicting content!)".write(to: dirB.appendingPathComponent("only-a.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: dirA.appendingPathComponent("only-b.txt"))

        let run2 = manager.start(profile: profile, previewOnly: false, autoApplyIfClean: true)
        try await waitUntilFinished(run2)
        if case .failed(let msg) = run2.phase {
            Issue.record("Second sync failed: \(msg)")
            return
        }

        // Deletion propagated from A to B:
        #expect(!FileManager.default.fileExists(atPath: dirB.appendingPathComponent("only-b.txt").path))

        // KeepBoth preserved BOTH versions on BOTH sides:
        let contentA = try String(contentsOf: dirA.appendingPathComponent("only-a.txt"), encoding: .utf8)
        let contentB = try String(contentsOf: dirB.appendingPathComponent("only-a.txt"), encoding: .utf8)
        #expect(contentA == "version from A (newer)")
        #expect(contentB == "version from A (newer)")

        let namesA = try FileManager.default.contentsOfDirectory(atPath: dirA.path)
        let namesB = try FileManager.default.contentsOfDirectory(atPath: dirB.path)
        let conflictOnA = namesA.first { $0.contains(".conflict-") }
        let conflictOnB = namesB.first { $0.contains(".conflict-") }
        #expect(conflictOnA != nil)
        #expect(conflictOnA == conflictOnB)
        if let c = conflictOnA {
            #expect((try? String(contentsOf: dirA.appendingPathComponent(c), encoding: .utf8)) == "version from B (conflicting content!)")
            #expect((try? String(contentsOf: dirB.appendingPathComponent(c), encoding: .utf8)) == "version from B (conflicting content!)")
        }

        // 3) Third sync should report already in sync (0 changes, 0 conflicts).
        let run3 = manager.start(profile: profile, previewOnly: true, autoApplyIfClean: false)
        try await waitUntilFinished(run3)
        #expect(run3.plan?.items.isEmpty == true)
    }

    @Test @MainActor func checksumModeAndSelectiveDirectorySyncRespectExcludesAndSkippedConflicts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tether-sync-checksum-\(UUID())", isDirectory: true)
        let dirA = root.appendingPathComponent("dirA", isDirectory: true)
        let dirB = root.appendingPathComponent("dirB", isDirectory: true)
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let stageDir = root.appendingPathComponent("stage", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA.appendingPathComponent("sub", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Create a subdirectory containing both an included file and an excluded `.log` file.
        try "included".write(to: dirA.appendingPathComponent("sub/keep.txt"), atomically: true, encoding: .utf8)
        try "excluded".write(to: dirA.appendingPathComponent("sub/debug.log"), atomically: true, encoding: .utf8)
        // Create a conflicting file on both sides with same size/different content to exercise checksum mode + `.skip`.
        try "AAAA".write(to: dirA.appendingPathComponent("same-size.txt"), atomically: true, encoding: .utf8)
        try "BBBB".write(to: dirB.appendingPathComponent("same-size.txt"), atomically: true, encoding: .utf8)

        var options = SyncOptions()
        options.compareMode = .checksum
        options.excludePatterns = ["*.log"]
        let profile = DirectorySyncProfile(
            name: "Checksum Test",
            sourceTarget: .local,
            sourcePath: dirA.path,
            destinationTarget: .local,
            destinationPath: dirB.path,
            direction: .bidirectional,
            conflictPolicy: .skip,
            alwaysPreview: false,
            options: options
        )

        let manager = SyncManager(options: { SSHOptions() }, stateDirectory: stateDir, stagingDirectory: stageDir)
        defer { manager.cancelAll() }

        let run1 = manager.start(profile: profile, previewOnly: false, autoApplyIfClean: true)
        try await waitUntilFinished(run1)
        if case .failed(let msg) = run1.phase {
            Issue.record("Checksum sync failed: \(msg)")
            return
        }

        // Included file inside `sub/` was synced, while excluded `sub/debug.log` was NOT leaked by `-d`!
        #expect(FileManager.default.fileExists(atPath: dirB.appendingPathComponent("sub/keep.txt").path))
        #expect(!FileManager.default.fileExists(atPath: dirB.appendingPathComponent("sub/debug.log").path))

        // Skipped conflict must remain untouched on both sides AND must still be reported on a subsequent scan
        // (i.e. baseline was NOT poisoned).
        #expect((try String(contentsOf: dirA.appendingPathComponent("same-size.txt"), encoding: .utf8)) == "AAAA")
        #expect((try String(contentsOf: dirB.appendingPathComponent("same-size.txt"), encoding: .utf8)) == "BBBB")

        let run2 = manager.start(profile: profile, previewOnly: true, autoApplyIfClean: false)
        try await waitUntilFinished(run2)
        #expect(run2.plan?.conflicts.contains(where: { $0.relativePath == "same-size.txt" }) == true)
    }

    @MainActor
    private func waitUntilFinished(_ run: SyncRun) async throws {
        let deadline = Date().addingTimeInterval(30)
        while !run.isFinished && run.phase != .reviewing && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(run.isFinished || run.phase == .reviewing, "SyncRun timed out in phase: \(run.phase)")
    }
}
