import Foundation
import Testing
import RecordingKit
import TetherCore
@testable import SessionKit

@MainActor struct PendingRestoreSaveTests {
    struct Saved: Codable {
        var descriptor: SessionDescriptor
        var persistence: ActivePersistence
        var suspended: Bool
        var recording: String?
    }

    @Test func savingDuringReopenPreservesRecordingAndPause() async throws {
        try #require(AppPaths.isRunningTests)
        let folder = "pending-" + UUID().uuidString
        let descriptor = SessionDescriptor(target: .alias("fixture.invalid"), persistence: .tmux)
        let recorder = try #require(SessionRecorder(targetKey: folder, sessionID: descriptor.id, key: nil))
        recorder.append(Array("saved fixture\r\n".utf8))
        recorder.close()
        let recording = try #require(SessionManager.recordingName(recorder.url))
        let store = JSONStore<[Saved]>(url: recorder.url.deletingLastPathComponent().appendingPathComponent("saved.json"))
        defer { try? FileManager.default.removeItem(at: recorder.url.deletingLastPathComponent()) }
        store.save([Saved(descriptor: descriptor, persistence: .tmux, suspended: true, recording: recording)])
        let settings = SettingsStore()
        settings.settings.restoreSessionsOnLaunch = true
        settings.settings.recordingEnabled = true
        let manager = SessionManager(settings: settings, openSessionsURL: store.url)
        manager.restoreOpenSessions()
        let session = try #require(manager.sessions.first)
        try #require(session.recordingURL == nil)
        manager.saveOpenSessions()
        DeferredWrites.shared.flush()
        let saved = try #require(store.load()?.first)
        #expect(saved.recording == recording)
        #expect(saved.suspended)
        for _ in 0..<500 where !session.phase.isSuspended { try await Task.sleep(for: .milliseconds(5)) }
        #expect(session.recordingURL == recorder.url && session.phase.isSuspended)
        session.abandon()
    }
}
