import AppKit
import Testing
import TetherCore
@testable import SessionKit
@testable import TerminalUI

/// Times the wheel path and the actual terminal text renderer without posting system input.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["TETHER_SCROLL_PROBE"] == "1"))
struct ScrollFrameCostProbe {
    @Test func eventToBitmap() async throws {
        _ = NSApplication.shared
        var settings = AppSettings()
        settings.recordingEnabled = false
        let session = TerminalSession(descriptor: SessionDescriptor(target: .local, persistence: .off)) {
            SessionConfiguration(settings: settings)
        }
        let view = TetherTerminalView(session: session, settings: settings)
        let rect = CGRect(x: 0, y: 0, width: 960, height: 540)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = view
        window.orderFrontRegardless()
        defer {
            TetherTerminalView.drawHoldOverride = nil
            view.releaseCallbacks()
            window.orderOut(nil)
            window.close()
        }
        let text = (1...2000).map { i in
            "\u{1b}[3\(1 + i % 7)mrow \(i) \u{1b}[0m" + String(repeating: "abc界 ", count: 15) + "\r\n"
        }.joined()
        view.feed(Array(text.utf8)[...])
        view.flushHiddenOutput()
        view.scrollToBottom()
        let bitmap = try #require(CGContext(data: nil, width: 1920, height: 1080, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.scaleBy(x: 2, y: 2)
        let graphics = NSGraphicsContext(cgContext: bitmap, flipped: view.isFlipped)
        func draw() {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            view.draw(rect)
            bitmap.flush()
            NSGraphicsContext.restoreGraphicsState()
        }
        draw()
        let initial = try #require(bitmap.makeImage()?.dataProvider?.data) as Data
        let now = { ProcessInfo.processInfo.systemUptime }
        TetherTerminalView.drawHoldOverride = 0.1
        var waits = [Double](), draws = [Double](), totals = [Double]()
        let top = view.getTerminal().buffer.yDisp
        for _ in 0..<60 {
            let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                          wheel1: 1, wheel2: 0, wheel3: 0))
            let event = try #require(NSEvent(cgEvent: cg))
            let start = now()
            view.willHandleWheel(up: true)
            view.scrollWheel(with: event)
            await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
            while view.heldDirty != nil && now() - start < 1 {
                try await Task.sleep(for: .milliseconds(1))
            }
            try #require(view.heldDirty == nil)
            let ready = now()
            draw()
            let end = now()
            waits.append((ready - start) * 1000)
            draws.append((end - ready) * 1000)
            totals.append((end - start) * 1000)
            try await Task.sleep(for: .milliseconds(8))
        }
        #expect(top - view.getTerminal().buffer.yDisp == 60)
        let final = try #require(bitmap.makeImage()?.dataProvider?.data) as Data
        #expect(initial != final)
        for (name, samples) in [("ready", waits), ("draw", draws), ("total", totals)] {
            let sorted = samples.sorted()
            print("SCROLL_BITMAP", name, "medianMs", sorted[sorted.count / 2],
                  "p95Ms", sorted[(sorted.count - 1) * 95 / 100])
        }
    }
}
