import Foundation
import Testing
import TetherCore
@testable import SessionKit

/// Regression tests for the Reconnect Now / Retry button, backoff reset, countdown clearing,
/// and active-attempt status transitions.
@MainActor
@Suite(.serialized) struct ReconnectRetryTests {
    private func makeDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tether-reconnect-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func wait(_ label: String, timeout: TimeInterval = 10, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(condition(), "Timed out waiting for \(label)")
    }

    /// Clicking Reconnect Now while a long backoff countdown is running immediately clears `nextRetry`,
    /// resets `attempt` and `HostRetryClock`, marks `isAttemptingConnection`, and — if that manual
    /// attempt also fails — schedules the next retry from the fresh base delay instead of sticking
    /// to the old long backoff.
    @Test func manualRetryResetsCountdownAndHostBackoff() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let unreachable = dir.appendingPathComponent("ssh-fail")
        try """
        #!/bin/sh
        echo "ssh: connect to host retry-reset.invalid port 22: Operation timed out" >&2
        exit 255
        """.write(to: unreachable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unreachable.path)

        let host = "retry-reset-\(UUID().uuidString.prefix(6))"
        defer { HostRetryClock.shared.reset(host) }

        // Pre-seed HostRetryClock with a long escalated backoff (levels 1..6 -> 64s wait in the future).
        var sim = Date().addingTimeInterval(-200)
        for _ in 0..<5 {
            let r = HostRetryClock.shared.next(for: host, base: 2, longest: 120, now: sim)
            sim = r.at.addingTimeInterval(1)
        }
        let longRound = HostRetryClock.shared.next(for: host, base: 2, longest: 120, now: Date())
        #expect(longRound.at.timeIntervalSinceNow > 40, "pre-seeded backoff should be long (>40 s)")

        var settings = AppSettings()
        settings.sshBinary = unreachable.path
        settings.useControlMaster = false
        settings.recordingEnabled = false
        settings.autoReconnect = true
        settings.reconnectBaseDelay = 1.0
        settings.reconnectMaxDelay = 120.0
        let cfg = SessionConfiguration(settings: settings)

        let session = TerminalSession(descriptor: SessionDescriptor(target: .alias(host), persistence: .off)) { cfg }
        defer { session.close(killRemote: false) }
        session.attach(sink: RecordingSink())
        session.start()

        // Wait until first failure joins the pre-seeded long round.
        try await wait("waiting on long round") {
            if case .waiting(_, let next?) = session.phase { return next.timeIntervalSinceNow > 30 }
            return false
        }
        #expect(!session.isAttemptingConnection)

        // User clicks Reconnect Now (`restartAttempt(asked: true)`).
        session.restartAttempt(asked: true)
        // Immediately: attempt reset, active connection attempt flag set, no stale `nextRetry` countdown.
        #expect(session.isAttemptingConnection)
        if case .waiting(_, let next) = session.phase {
            #expect(next == nil, "manual retry must clear stale nextRetry immediately")
        }

        // Wait until this manual attempt fails and schedules the next retry.
        try await wait("fresh short backoff scheduled") {
            if case .waiting(let attempt, let next?) = session.phase, !session.isAttemptingConnection {
                return attempt == 1 && next.timeIntervalSinceNow > 0
            }
            return false
        }

        if case .waiting(let attempt, let next?) = session.phase {
            #expect(attempt == 1, "attempt counter should restart at 1 after manual retry")
            let remaining = next.timeIntervalSinceNow
            #expect(remaining <= 3.0, "backoff must reset to base delay (~1s), not keep old >40s round (got \(remaining)s)")
        } else {
            Issue.record("Expected waiting phase with fresh nextRetry, got \(session.phase)")
        }
    }

    /// `beginManualRetryCheck()` synchronously cancels any scheduled retry, clears `nextRetry`,
    /// resets `attempt` and `HostRetryClock`, and surfaces `checkingConnection` + `isAttemptingConnection`
    /// immediately before any async ControlMaster probe completes.
    @Test func beginManualRetryCheckUpdatesStateSynchronously() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let unreachable = dir.appendingPathComponent("ssh-fail-sync")
        try """
        #!/bin/sh
        echo "ssh: connect to host check-sync.invalid port 22: Operation timed out" >&2
        exit 255
        """.write(to: unreachable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unreachable.path)

        let host = "check-sync-\(UUID().uuidString.prefix(6))"
        defer { HostRetryClock.shared.reset(host) }

        var settings = AppSettings()
        settings.sshBinary = unreachable.path
        settings.useControlMaster = false
        settings.recordingEnabled = false
        settings.autoReconnect = true
        settings.reconnectBaseDelay = 30.0
        settings.reconnectMaxDelay = 120.0
        let cfg = SessionConfiguration(settings: settings)

        let session = TerminalSession(descriptor: SessionDescriptor(target: .alias(host), persistence: .off)) { cfg }
        defer { session.close(killRemote: false) }
        session.attach(sink: RecordingSink())
        session.start()

        try await wait("waiting with countdown") {
            if case .waiting(_, let next?) = session.phase, !session.isAttemptingConnection {
                return next.timeIntervalSinceNow > 10
            }
            return false
        }

        session.beginManualRetryCheck()
        #expect(session.checkingConnection)
        #expect(session.isAttemptingConnection)
        #expect(session.attempt == 0)
        #expect(HostRetryClock.shared.failedSince(.distantPast, host: host) == nil)
        if case .waiting(_, let next) = session.phase {
            #expect(next == nil)
        }
    }

    /// After `maxReconnectAttempts` is exhausted and automatic retries stop (`nextRetry == nil`),
    /// pressing Reconnect Now resets `attempt` and grants a fresh round of automatic retries.
    @Test func manualRetryAfterMaxAttemptsGrantsFreshRetries() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fail = dir.appendingPathComponent("ssh-max-fail")
        try """
        #!/bin/sh
        echo "ssh: connect to host max-retry.invalid port 22: Operation timed out" >&2
        exit 255
        """.write(to: fail, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fail.path)

        let host = "max-retry-\(UUID().uuidString.prefix(6))"
        defer { HostRetryClock.shared.reset(host) }

        var settings = AppSettings()
        settings.sshBinary = fail.path
        settings.useControlMaster = false
        settings.recordingEnabled = false
        settings.autoReconnect = true
        settings.maxReconnectAttempts = 1
        settings.reconnectBaseDelay = 0.5
        settings.reconnectMaxDelay = 5.0
        let cfg = SessionConfiguration(settings: settings)

        let session = TerminalSession(descriptor: SessionDescriptor(target: .alias(host), persistence: .off)) { cfg }
        defer { session.close(killRemote: false) }
        session.attach(sink: RecordingSink())
        session.start()

        // Attempt 1 schedules a retry, Attempt 2 exceeds maxReconnectAttempts (1) and stops (`nextRetry == nil`).
        try await wait("stopped after max attempts") {
            if case .waiting(let attempt, nil) = session.phase, !session.isAttemptingConnection {
                return attempt >= 2
            }
            return false
        }

        // Manual retry resets `attempt` to 0 -> if it fails, Attempt 1 <= 1 schedules a fresh retry!
        session.restartAttempt(asked: true)
        try await wait("fresh retry scheduled after manual restart") {
            if case .waiting(let attempt, let next?) = session.phase, !session.isAttemptingConnection {
                return attempt == 1 && next > Date()
            }
            return false
        }
    }
}
