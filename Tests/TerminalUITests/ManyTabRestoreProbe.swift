import AppKit
import Foundation
import RecordingKit
import Testing
import TetherCore
@testable import SessionKit
@testable import TerminalUI

@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["TETHER_MANY_TAB_PROBE"] == "1"))
struct ManyTabRestoreProbe {
    @Test func restoringAndStreamingAcrossTabs() async throws {
        _ = NSApplication.shared
        try #require(AppPaths.isRunningTests)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = AppSettings()
        settings.recordingEnabled = true
        settings.scrollbackLines = 1000
        let config = SessionConfiguration(settings: settings)
        let line = Array((String(repeating: "abcdefgh", count: 7) + "\u{1b}[32mx\u{1b}[0m\r\n").utf8)
        let history = Array(repeating: line, count: 16_000).flatMap { $0 }
        let stream = Array(repeating: line, count: 8000).flatMap { $0 }
        let now = { ProcessInfo.processInfo.systemUptime }
        for count in [1, 24] {
            var sessions = [TerminalSession](), urls = [URL]()
            var views = [TetherTerminalView]()
            for i in 0..<count {
                let descriptor = SessionDescriptor(target: .local, persistence: .off)
                let recorder = try #require(SessionRecorder(targetKey: "fixture", sessionID: descriptor.id, directory: root, key: nil))
                recorder.append(history + Array("old-\(i)-end".utf8))
                recorder.close()
                urls.append(recorder.url)
                sessions.append(TerminalSession(descriptor: descriptor) { config })
            }
            func pump(_ name: String, until done: () -> Bool) async throws {
                let began = now()
                var tick = began
                var gaps = [Double]()
                repeat {
                    try await Task.sleep(for: .milliseconds(5))
                    let sample = now()
                    gaps.append((sample - tick) * 1000)
                    tick = sample
                } while !done() && now() - began < 90
                try #require(done())
                gaps.sort()
                print("TAB_LOAD", count, name, "totalMs", (now()-began)*1000,
                      "timerP95Ms", gaps[(gaps.count-1)*95/100], "timerMaxMs", gaps.last!)
            }
            var opened = 0
            for (s, url) in zip(sessions, urls) { s.continueRecording(url) { opened += 1 } }
            try await pump("reopen") { opened == count }
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 500),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.ignoresMouseEvents = true
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            defer { window.orderOut(nil); window.close() }
            for (i, s) in sessions.enumerated() {
                try #require(s.recordingURL == urls[i])
                let v = TetherTerminalView(session: s, settings: settings)
                v.batchesWhileHidden = true
                s.attach(sink: v)
                v.historyReader = { [weak s] cb in s?.readRecording(cb) ?? false }
                v.historyIndex = { [weak s] in s?.recordingIndex }
                try #require(v.screenTail(maxRows: 2)?.lines.last == "old-\(i)-end")
                if i == 0 { window.contentView = v; window.orderFrontRegardless() }
                views.append(v)
            }
            for v in views { v.scrollToTop(); try #require(v.loadOlderHistory()) }
            try await pump("disk-history") { views.allSatisfy { $0.isBrowsingHistory && $0.history?.loading == false } }
            for (i, v) in views.enumerated() {
                v.returnToLive()
                v.feed((Array("\r\n".utf8) + stream + Array("new-\(i)-end".utf8))[...])
            }
            func arrived(_ i: Int) -> Bool {
                let t = views[i].getTerminal()
                return t.getLine(row: t.getCursorLocation().y)?.translateToString(trimRight: true).contains("new-\(i)-end") == true
            }
            let first = now()
            try await pump("front-output") { arrived(0) }
            try await pump("all-output") { views.indices.allSatisfy(arrived) }
            print("ALL_TABS_MS", count, (now()-first)*1000)
            for (i, s) in sessions.enumerated() {
                #expect(arrived(i))
                views[i].releaseCallbacks()
                s.abandon()
            }
            await TerminalSession.finishPendingRecordings()
        }
    }
}
