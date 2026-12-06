import AppKit
import Testing
import TetherCore
@testable import SessionKit
@testable import TerminalUI

/// Times synchronous UI entry points. The session stays offline and all output is synthetic.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["TETHER_INTERACTION_PROBE"] == "1"))
struct InteractionLatencyProbe {
    private func terminal(scrollback: Int) -> (TerminalSession, TetherTerminalView) {
        _ = NSApplication.shared
        var settings = AppSettings()
        settings.recordingEnabled = false
        settings.scrollbackLines = scrollback
        let session = TerminalSession(descriptor: SessionDescriptor(target: .local, persistence: .off)) {
            SessionConfiguration(settings: settings)
        }
        let view = TetherTerminalView(session: session, settings: settings)
        view.batchesWhileHidden = true
        return (session, view)
    }

    @Test func actionsWithQueuedOutput() throws {
        enum Action: String, CaseIterable { case reveal, clear, type, reattachTail }
        for action in Action.allCases {
            for kib in [0, 1024, 4096] {
                var elapsed = [Double]()
                for _ in 0..<3 {
                    let (session, view) = terminal(scrollback: 2000)
                    defer { view.releaseCallbacks(); withExtendedLifetime(session) {} }
                    view.sendsAreTyping = true
                    let line = String(repeating: "a", count: 62) + "\r\n"
                    let filler = String(repeating: line, count: kib * 16)
                    // The target is in the retained tail, even after the oldest rows are trimmed.
                    let target = kib * 16
                    view.feed(Array((filler + "probe-target\r\nqueue-end").utf8)[...])
                    func lastText() -> String {
                        let t = view.getTerminal()
                        return t.getLine(row: t.getCursorLocation().y)?.translateToString(trimRight: true) ?? ""
                    }
                    try #require(!lastText().contains("queue-end"))
                    let start = ProcessInfo.processInfo.systemUptime
                    var tail: [String]?
                    switch action {
                    case .reveal: view.reveal(invariantRow: target, columns: 0..<12)
                    case .clear: view.clearBuffer()
                    case .type: view.send(source: view, data: [0x61])
                    case .reattachTail: view.afterPendingOutput { active in
                        if active { tail = view.screenTail(maxRows: 16)?.lines }
                    }
                    }
                    elapsed.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                    #expect(!lastText().contains("queue-end"))
                    view.flushHiddenOutput()
                    if action == .reveal { #expect(view.getSelection() == "probe-target") }
                    if action == .reattachTail { #expect(tail?.last == "queue-end") }
                    #expect(lastText().contains("queue-end") == (action != .clear))
                }
                print("ACTION", action.rawValue, kib, "medianMs", elapsed.sorted()[1], "samplesMs", elapsed)
            }
        }
    }

    @Test func keyInOtherTabDuringReconnectRead() async throws {
        let (otherSession, other) = terminal(scrollback: 2000)
        defer { other.releaseCallbacks(); withExtendedLifetime(otherSession) {} }
        other.sendsAreTyping = true
        for kib in [0, 4096, 0, 4096] {
            let (session, busy) = terminal(scrollback: 2000)
            defer { busy.releaseCallbacks(); withExtendedLifetime(session) {} }
            let line = String(repeating: "a", count: 62) + "\r\n"
            busy.feed(Array((String(repeating: line, count: kib * 16) + "queue-end").utf8)[...])
            let start = ProcessInfo.processInfo.systemUptime
            var captured = false
            let keyStart = await withCheckedContinuation { (done: CheckedContinuation<Double, Never>) in
                DispatchQueue.main.async {
                    let began = ProcessInfo.processInfo.systemUptime
                    other.send(source: other, data: [0x61])
                    done.resume(returning: began)
                }
                busy.afterPendingOutput { active in
                    captured = active && busy.screenTail(maxRows: 16)?.lines.last == "queue-end"
                }
            }
            #expect(!captured || kib == 0)
            // Sample the other tab throughout the actual drain, not just the initiating turn.
            var gaps = [Double]()
            var last = ProcessInfo.processInfo.systemUptime
            for _ in 0..<1000 where !captured {
                try await Task.sleep(for: .milliseconds(5))
                let now = ProcessInfo.processInfo.systemUptime
                gaps.append((now - last) * 1000)
                last = now
                other.send(source: other, data: [0x61])
            }
            #expect(captured)
            let sorted = gaps.sorted()
            print("OTHER_TAB queuedKiB", kib, "keyWaitMs", (keyStart - start) * 1000,
                  "drainMs", (last - start) * 1000, "samples", gaps.count,
                  "tickP95Ms", sorted.isEmpty ? 0 : sorted[(sorted.count - 1) * 95 / 100], "tickMaxMs", sorted.last ?? 0)
        }
    }

    @Test func wheelWithFindOpen() async throws {
        let (session, view) = terminal(scrollback: 20_000)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 540),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.alphaValue = 0
        window.orderFrontRegardless()
        defer { view.releaseCallbacks(); window.orderOut(nil); window.close(); withExtendedLifetime(session) {} }
        view.feed(Array((0..<12_000).map { "match \($0)\r\n" }.joined().utf8)[...])
        view.flushHiddenOutput()
        for term in [nil, "match 11999", "match", nil] as [String?] {
            view.setFind(term.map { TerminalFindQuery(term: $0) })
            let expected = term == nil ? 0 : (term == "match" ? 10_000 : 1)
            for _ in 0..<1200 {
                if view.findSession?.memoryTask == nil && (view.findSession?.matches.count ?? 0) == expected { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let count = view.findSession?.matches.count ?? 0
            try #require(count == expected)
            view.scrollToBottom()
            let top = view.getTerminal().buffer.yDisp
            var ms = [Double]()
            var previousRow = top
            for step in 0..<100 {
                let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                              wheel1: 1, wheel2: 0, wheel3: 0))
                let event = try #require(NSEvent(cgEvent: cg))
                let before = view.getTerminal().buffer.yDisp
                let start = ProcessInfo.processInfo.systemUptime
                view.willHandleWheel(up: true)
                view.scrollWheel(with: event)
                ms.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                let after = view.getTerminal().buffer.yDisp
                if previousRow != before || before - after != 1 {
                    print("WHEEL_POSITION", step, previousRow, before, after, "matches", count)
                }
                previousRow = after
                try await Task.sleep(for: .milliseconds(8))
            }
            #expect(top - view.getTerminal().buffer.yDisp == 100)
            let costs = ms.sorted()
            print("WHEEL_HANDLER matches", count, "p50Ms", costs[49], "p95Ms", costs[94], "maxMs", costs.last!)
        }
    }
}
