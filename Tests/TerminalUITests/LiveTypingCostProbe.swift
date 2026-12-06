import AppKit
import Testing
import TetherCore
@testable import SessionKit
@testable import TerminalUI

/// Measures the main-actor cost of accepting identical output while a command typed ahead
/// is waiting for its shell echo. No shell, socket, recording or user input is needed.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["TETHER_TYPING_PROBE"] == "1"))
struct LiveTypingCostProbe {
    @Test func firstKeyWithQueuedOutput() {
        _ = NSApplication.shared
        for kib in [0, 64, 256, 1024] {
            for mapped in [false, true] {
                var settings = AppSettings()
                settings.recordingEnabled = false
                let session = TerminalSession(descriptor: SessionDescriptor(target: .local, persistence: .off)) {
                    SessionConfiguration(settings: settings)
                }
                let view = TetherTerminalView(session: session, settings: settings)
                defer { view.releaseCallbacks() }
                view.batchesWhileHidden = true
                view.sendsAreTyping = true
                let line = String(repeating: "a", count: 62) + "\r\n"
                let stream = String(repeating: line, count: kib * 16) + "queue-end"
                view.feed(Array(stream.utf8)[...])
                func hasEnd() -> Bool {
                    let terminal = view.getTerminal()
                    return terminal.getLine(row: terminal.getCursorLocation().y)?.translateToString(trimRight: true)
                        .contains("queue-end") == true
                }
                #expect(!hasEnd())
                let start = ProcessInfo.processInfo.systemUptime
                if mapped { view.sendMapped([0x61]) }
                else { view.send(source: view, data: [0x61]) }
                let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
                print("FIRST KEY queuedKiB=\(kib) mapped=\(mapped) endVisible=\(hasEnd()) mainMs=\(elapsed)")
                view.flushHiddenOutput()
                #expect(hasEnd())
            }
        }
    }

    @Test func outputWhileWaitingForEcho() async throws {
        _ = NSApplication.shared
        for enter in [false, true, true, false] {
            var settings = AppSettings()
            settings.recordingEnabled = false
            settings.scrollbackLines = 10_000
            let session = TerminalSession(descriptor: SessionDescriptor(target: .local, persistence: .off)) {
                SessionConfiguration(settings: settings)
            }
            let view = TetherTerminalView(session: session, settings: settings)
            view.batchesWhileHidden = true
            view.marksWhileOffline = true
            view.sendsAreTyping = true
            defer { view.releaseCallbacks() }
            view.feed(Array("program still running".utf8)[...])
            view.flushHiddenOutput()
            let keys = enter ? "pending-command\r" : "pending-command"
            view.send(source: view, data: Array(keys.utf8)[...])
            var ms: [Double] = []
            for batch in 0..<96 {
                let bytes = Array((0..<48).map { "batch \(batch) line \($0)\r\n" }.joined().utf8)
                let start = ProcessInfo.processInfo.systemUptime
                view.feed(bytes[...])
                ms.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                try await Task.sleep(for: .milliseconds(8))
            }
            view.flushHiddenOutput()
            let t = view.getTerminal()
            #expect(t.getScrollInvariantLine(row: t.buffer.totalLinesTrimmed + view.cursorRowInBuffer - 1)?
                .translateToString(trimRight: true).contains("batch 95 line 47") == true)
            let sorted = ms.sorted()
            print("LIVE INPUT enter=\(enter) first=\(ms[0]) last=\(ms.last ?? 0) p95=\(sorted[90]) max=\(sorted.last ?? 0) ms")
        }
    }
}
