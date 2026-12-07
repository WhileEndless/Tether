import AppKit
import Testing
import TetherCore
import SwiftTerm
import TerminalText
@testable import RecordingKit
@testable import SessionKit
@testable import TerminalUI

@MainActor
@Suite(.serialized) struct FindAccuracyAndHistoryTests {
    typealias Fixture = HistoryBrowsingTests.Fixture

    func onScreen(cols: Int = 80, scrollback: Int = 5_000) -> (TetherTerminalView, NSWindow) {
        _ = NSApplication.shared
        var settings = AppSettings()
        settings.scrollbackLines = scrollback
        let session = TerminalSession(descriptor: SessionDescriptor(target: .local, persistence: .off)) {
            SessionConfiguration(settings: settings)
        }
        let view = TetherTerminalView(session: session, settings: settings)
        let width = CGFloat(cols) * 8 + 20
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: width, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        view.frame = NSRect(x: 0, y: 0, width: width, height: 400)
        window.contentView = view
        window.alphaValue = 0
        window.orderFrontRegardless()
        return (view, window)
    }

    func feed(_ view: TetherTerminalView, _ lines: [String]) {
        view.feed(Array(lines.map { $0 + "\r\n" }.joined().utf8)[...])
    }

    /// Wide characters (CJK, emoji) take 2 terminal cells; UTF-16 ranges must map to exact cell columns.
    @Test func mapsUtf16RangesToExactTerminalCellColumns() {
        let (view, window) = onScreen()
        defer { window.orderOut(nil) }
        // "日本" = 2 UTF-16 units, 4 terminal cells; " " = 1 cell -> "needle" starts at cell col 5, ends at 11.
        let lineText = "日本 needle end"
        feed(view, [lineText])
        let t = view.getTerminal()
        let base = t.buffer.totalLinesTrimmed
        let ns = lineText as NSString
        let utf16 = ns.range(of: "needle")
        #expect(utf16.location == 3)
        let cols = BufferSearch.cellRange(in: t, invariantRow: base, utf16Range: utf16)
        #expect(cols == 5..<11)
    }

    /// Lazy-cell BufferSearch.matches and matchesAsync produce identical results on wrapped and wide lines.
    @Test func lazyMatchesAndAsyncMatchesAgree() async throws {
        let (view, window) = onScreen(cols: 40)
        defer { window.orderOut(nil) }
        var lines: [String] = []
        for i in 0..<800 {
            if i == 120 {
                lines.append("prefix-日本-" + String(repeating: "a", count: 35) + "NEEDLE_WRAPPED" + "-suffix")
            } else if i == 500 {
                lines.append("first needle and second needle on same line")
            } else {
                lines.append("regular output line \(i) with filler text")
            }
        }
        feed(view, lines)
        let t = view.getTerminal()
        let regex = try BufferSearch.regex("needle", isRegex: false, caseSensitive: false, wholeWord: false)
        let sync = BufferSearch.matches(in: t, regex: regex, limit: 100)
        let asyncRes = try await BufferSearch.matchesAsync(in: t, regex: regex, limit: 100, from: t.buffer.totalLinesTrimmed)
        #expect(sync == asyncRes)
        #expect(sync.count == 3)
        // The wrapped needle spans across rows (or lands accurately past wide chars).
        #expect(sync[0].segments.count >= 1)
    }

    /// Clicking the same live Search anchor repeatedly always re-reveals the match (never returns false).
    @Test func repeatedAnchorJumpAlwaysReveals() {
        let (view, window) = onScreen()
        defer { window.orderOut(nil) }
        var lines = (0..<200).map { "line \($0)" }
        lines[20] = "target alpha"
        lines[180] = "target beta"
        feed(view, lines)
        let base = view.getTerminal().buffer.totalLinesTrimmed
        let q = TerminalFindQuery(term: "target")

        #expect(view.setFind(q, anchorRow: base + 20, anchorText: "target alpha", immediate: true))
        let top1 = view.getTerminal().getTopVisibleRow()
        // Scroll away to the bottom.
        view.scrollToBottom()
        #expect(view.getTerminal().getTopVisibleRow() != top1)
        // Clicking the EXACT same anchor again must re-scroll to row 20.
        #expect(view.setFind(q, anchorRow: base + 20, anchorText: "target alpha", immediate: true))
        #expect(abs(view.getTerminal().getTopVisibleRow() - top1) <= 1)
    }

    /// Jumping to a live Search result while browsing history leaves history and shows the live match.
    @Test func liveAnchorLeavesHistoryAndRevealsMatch() async throws {
        let f = try Fixture(lines: (0..<1200).map { "old \($0)" } + ["old needle"], scrollback: 300, maxLines: 1500, chunk: 400, cols: 100)
        for i in 0..<350 {
            let s = (i == 250 ? "live needle here\r\n" : "recent \(i)\r\n")
            let b = Array(s.utf8)
            f.view.feed(b[...]); f.recorder.append(b)
        }
        // Enter history browsing view.
        var entered = false
        #expect(f.view.enterHistoryAtSeam { _ in entered = true })
        for _ in 0..<300 where !entered { try await Task.sleep(for: .milliseconds(10)) }
        #expect(f.view.isBrowsingHistory)

        let t = f.view.getTerminal()
        let base = t.buffer.totalLinesTrimmed
        var liveNeedleRow: Int?
        var r = base
        while let line = t.getScrollInvariantLine(row: r) {
            if line.translateToString(trimRight: true).contains("live needle here") {
                liveNeedleRow = r
                break
            }
            r += 1
        }
        let targetRow = try #require(liveNeedleRow)

        let q = TerminalFindQuery(term: "needle")
        f.view.setFind(q, anchorRow: targetRow, anchorText: "live needle here", immediate: true)
        #expect(!f.view.isBrowsingHistory, "must leave history view for a live Search match")
        #expect(f.view.currentFindMatchText == "needle")
        let cur = try #require(f.view.findSession?.current)
        #expect(f.view.findSession?.matches[cur].row == targetRow)
    }

    /// Leaving history view clears `currentEarlier` so Find Bar & ⌘G do not teleport back into history.
    @Test func leavingHistoryClearsCurrentEarlierAndHighlightsInHistory() async throws {
        let f = try Fixture(lines: [], scrollback: 300, maxLines: 1500, chunk: 400, cols: 100)
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 900, height: 413),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = f.view
        window.alphaValue = 0
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        window.layoutIfNeeded()
        for i in 0..<600 {
            let s = (i == 100 ? "history needle alpha\r\n" : "hist \(i)\r\n")
            let b = Array(s.utf8)
            f.view.feed(b[...]); f.recorder.append(b)
        }
        for i in 0..<350 {
            let s = (i == 200 ? "live needle beta\r\n" : "live \(i)\r\n")
            let b = Array(s.utf8)
            f.view.feed(b[...]); f.recorder.append(b)
        }

        var status = TerminalFindStatus()
        f.view.onFindStatus = { status = $0 }
        f.view.setFind(TerminalFindQuery(term: "needle"), immediate: true)
        for _ in 0..<500 where status.total < 2 || status.searchingRecording {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(status.total == 2)

        // Step backward into history match #1.
        f.view.findStep(forward: false)
        for _ in 0..<300 where f.view.history?.loading == true || !f.view.isBrowsingHistory {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(f.view.isBrowsingHistory)
        #expect(f.view.findSession?.currentEarlier == 0)
        // Live memory overlay must NOT draw over history, while HistoryTerminalView's own overlay DOES!
        #expect(f.view.findSession?.overlay.drawsOverText == false)
        #expect(f.view.history?.findOverlay.drawsOverText == true)

        // User leaves history back to live terminal.
        f.view.returnToLive()
        #expect(!f.view.isBrowsingHistory)
        #expect(f.view.findSession?.currentEarlier == nil)

        // Pressing Next in live terminal stays on the live match (does NOT teleport back to history!).
        f.view.findStep(forward: true)
        #expect(!f.view.isBrowsingHistory)
        #expect(f.view.findSession?.current == 0)
    }

    /// ReadOnlyTerminalView reveals wrapped logical lines and supports ⌘F / ⌘G stepping.
    @Test func readOnlyTranscriptRevealsWrappedLineAndStepsFind() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 420, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let view = ReadOnlyTerminalView(frame: NSRect(x: 0, y: 0, width: 420, height: 300))
        let longLine = "prefix " + String(repeating: "w", count: 70) + " TARGET_WRAPPED_TOKEN " + String(repeating: "z", count: 30)
        var text = ""
        for i in 0..<120 {
            if i == 30 { text += longLine + "\r\n" }
            else if i == 90 { text += "second TARGET_WRAPPED_TOKEN here\r\n" }
            else { text += "ordinary line \(i)\r\n" }
        }
        view.pending = Data(text.utf8)
        view.revealText = longLine
        view.revealFraction = 0.25
        view.revealQuery = TerminalFindQuery(term: "TARGET_WRAPPED_TOKEN")
        var status = TerminalFindStatus()
        view.onFindStatus = { status = $0 }
        window.contentView = view
        window.alphaValue = 0
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        for _ in 0..<200 where status.total < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(status.total == 2)
        #expect(status.current == 1)
        view.findStep(forward: true)
        #expect(status.current == 2)
    }

    /// `BufferSearch.FastMatcher` must produce identical UTF-16 ranges to `NSRegularExpression`
    /// across ASCII, Unicode surrogate pairs (emoji), CJK, whole-word, and case folding, and
    /// `SizeMarker.first(in: Data)` must match `SizeMarker.find(in:)` without copying.
    @Test func fastMatcherMatchesRegexAcrossUnicodeAndWholeWord() throws {
        let lines = [
            "plain ERROR and error and Error on one line",
            "🚀 emoji prefix ERROR middle 日本語 error suffix",
            "suberror error_token error!",
            "Türkçe şğıöüç ERROR ve Kelvin kelvin",
            "no hits anywhere in this line at all"
        ]
        let configs: [(String, Bool, Bool)] = [
            ("error", false, false),
            ("error", true, false),
            ("error", false, true),
            ("kelvin", false, false),
            ("Türkçe", false, false),
            ("日本語", true, false),
            ("🚀", false, false),
        ]
        for (pattern, caseSensitive, wholeWord) in configs {
            let regex = try BufferSearch.regex(pattern, isRegex: false, caseSensitive: caseSensitive, wholeWord: wholeWord)
            let fast = try BufferSearch.matcher(pattern, isRegex: false, caseSensitive: caseSensitive, wholeWord: wholeWord)
            for line in lines {
                let expected = try BufferSearch.ranges(in: line, regex: regex, includingEmpty: false)
                let actual = try fast.ranges(in: line, includingEmpty: false)
                #expect(actual == expected, "mismatch for '\(pattern)' cs=\(caseSensitive) ww=\(wholeWord) on '\(line)'")
            }
        }

        var blob = Data("header text ".utf8)
        blob.append(contentsOf: SizeMarker.bytes(cols: 142, rows: 39))
        blob.append(contentsOf: " middle ".utf8)
        blob.append(contentsOf: SizeMarker.bytes(cols: 80, rows: 24))
        let first = SizeMarker.first(in: blob)
        #expect(first?.cols == 142 && first?.rows == 39)
        #expect(SizeMarker.first(in: Data("plain output without markers".utf8)) == nil)
    }

    /// Scrolling all the way to the bottom of history (via wheel or scroller drag) must always
    /// leave history and snap cleanly to the live terminal's bottom — even if new live output
    /// arrived and trimmed lines while the user was browsing history.
    @Test func scrollingToBottomLeavesHistoryAndSnapsToLiveEvenAfterNewOutput() async throws {
        let lines = (0..<2_000).map { "history line \($0)" }
        let f = try HistoryBrowsingTests.Fixture(lines: lines, scrollback: 300, maxLines: 1500, chunk: 400)
        // Enter history near the seam (`liveTop != nil`).
        let entered = await f.slide(up: true)
        #expect(entered && f.view.isBrowsingHistory)

        // While browsing history, stream 600 new lines into the live terminal so `live.linesDropped`
        // moves far ahead of `liveTop.liveDropped`.
        for i in 2_000..<2_600 {
            let bytes = Array("live new output \(i)\r\n".utf8)
            f.view.feed(bytes[...])
            f.recorder.append(bytes)
        }

        // Scroll history all the way to the bottom (as trackpad/wheel scrolling does).
        let h = try #require(f.view.history)
        h.scrollTo(row: Int.max / 2)
        f.view.requestNewerHistory()
        for _ in 0..<100 where f.view.isBrowsingHistory {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!f.view.isBrowsingHistory, "scrolling to bottom of history must return to live without clicking Back to Live")
        let t = f.view.getTerminal()
        let maxScrollback = max(f.view.bufferLineCount - t.rows, 0)
        #expect(t.buffer.yDisp == maxScrollback, "must snap to the live bottom (yDisp=\(t.buffer.yDisp) vs \(maxScrollback))")
        // Verify the live terminal sticks to the bottom as new output arrives.
        for i in 0..<10 {
            let bytes = Array("after snap \(i)\r\n".utf8)
            f.view.feed(bytes[...])
            f.recorder.append(bytes)
        }
        #expect(t.buffer.yDisp == max(f.view.bufferLineCount - t.rows, 0), "live terminal must follow new output once snapped to bottom")

        // Re-enter history far back and drag the scroller all the way to the bottom.
        let enteredAgain = await f.slide(up: true)
        #expect(enteredAgain && f.view.isBrowsingHistory)
        f.view.updateHistoryScroller()
        let bottomTarget = max(f.view.historyScroller.total - f.view.historyScroller.visible, 0)
        f.view.scrollHistory(toLine: bottomTarget)
        #expect(!f.view.isBrowsingHistory, "dragging scroller to bottom must leave history immediately")
        #expect(t.buffer.yDisp == max(f.view.bufferLineCount - t.rows, 0))
        for i in 0..<10 {
            let bytes = Array("after scroller snap \(i)\r\n".utf8)
            f.view.feed(bytes[...])
            f.recorder.append(bytes)
        }
        #expect(t.buffer.yDisp == max(f.view.bufferLineCount - t.rows, 0), "live terminal must keep following after scroller drag to bottom")
    }

    /// `BufferSearch.matchesAsync` must return matches in strict top-to-bottom row order even when
    /// ASCII fast-path rows are interleaved with non-ASCII Unicode rows that wait in the batch buffer.
    @Test func matchesAsyncPreservesTopToBottomOrderAcrossMixedASCIIAndUnicodeRows() async throws {
        let (view, window) = onScreen(cols: 80)
        defer { window.orderOut(nil) }
        var lines: [String] = []
        for i in 0..<25 {
            if i.isMultiple(of: 2) {
                lines.append("🚀 unicode prefix needle row \(i)")
            } else {
                lines.append("plain ascii needle row \(i)")
            }
        }
        feed(view, lines)
        let t = view.getTerminal()
        let regex = try BufferSearch.regex("needle", isRegex: false, caseSensitive: false, wholeWord: false)
        let matcher = try BufferSearch.matcher("needle", isRegex: false, caseSensitive: false, wholeWord: false)
        let matches = try await BufferSearch.matchesAsync(in: t, regex: regex, limit: 1000, from: 0, matcher: matcher)
        #expect(matches.count == 25)
        let rowIndices = matches.map(\.row)
        #expect(rowIndices == rowIndices.sorted(), "matchesAsync must never emit rows out of order: \(rowIndices)")
    }
}
