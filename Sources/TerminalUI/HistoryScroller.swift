import AppKit

/// A terminal's scroller, standing for the whole session: every line of its recording (from the
/// first), with what is in memory at the bottom. Dragging it anywhere shows that part — from memory,
/// or read from the recording as it is reached (`TetherTerminalView.scrollHistory(toLine:)`).
/// Without a recording it stands for what is in memory, like any scroller.
final class HistoryScroller: NSView {
    /// Lines in the session, the first line on screen, and about how many are on screen.
    private(set) var total = 1
    private(set) var top = 0
    private(set) var visible = 1
    /// Visual knob span (stabilised against local inline-redraw spikes while `visible` keeps the
    /// exact logical range of session lines on screen for scroller marks and clamping).
    private var knobVisible = 1
    /// Called with the line the user moved the scroller to (as the first line on screen).
    var onScroll: ((Int) -> Void)?
    /// Called when a drag ends.
    var onScrollEnded: (() -> Void)?
    /// Called when the scroll wheel moves while the pointer is over the scroller.
    var onWheel: ((NSEvent) -> Void)?
    private var grab: CGFloat?
    var isDragging: Bool { grab != nil }
    private var hovering = false
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }

    // A scroll bar for VoiceOver: where the view is in the session.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .scrollBar }
    override func accessibilityOrientation() -> NSAccessibilityOrientation { .vertical }
    override func accessibilityValue() -> Any? {
        NSNumber(value: total > visible ? Double(top) / Double(total - visible) : 0)
    }
    override func accessibilityLabel() -> String? { "Session history" }

    static var width: CGFloat { NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) }

    func set(total: Int, top: Int, visible: Int, knobVisible: Int? = nil) {
        let total = max(total, 1), visible = max(min(visible, total), 1), top = min(max(top, 0), max(total - visible, 0))
        let displayVisible = max(min(knobVisible ?? visible, total), 1)
        // While dragging, let the user's cursor own `top` so async loads never snap the thumb back.
        let nextTop = grab != nil ? min(max(self.top, 0), max(total - visible, 0)) : top
        guard total != self.total || nextTop != self.top || visible != self.visible || displayVisible != self.knobVisible else { return }
        self.total = total
        self.top = nextTop
        self.visible = visible
        self.knobVisible = displayVisible
        needsDisplay = true
    }

    /// Where a mark for session line `line` (fractional) sits, from the scroller's top: where the
    /// knob's middle is when that line is in the middle of the screen — so a match on screen is
    /// marked inside the knob, whatever its size (it is at least 28 points tall).
    static func markOffset(line: Double, total: Int, visible: Int, height: CGFloat, knobVisible: Int? = nil) -> CGFloat {
        let total = max(total, 1), visible = max(min(visible, total), 1)
        let displayVisible = max(min(knobVisible ?? visible, total), 1)
        let knobHeight = min(max(height * CGFloat(displayVisible) / CGFloat(total), 28), height)
        guard total > visible else { return height * CGFloat(min(max(line / Double(total), 0), 1)) }
        let f = min(max((line - Double(visible) / 2) / Double(total - visible), 0), 1)
        return knobHeight / 2 + (height - knobHeight) * CGFloat(f)
    }

    /// Nothing to scroll: drawn empty.
    private var scrolls: Bool { total > visible }

    private var knobHeight: CGFloat {
        let h = bounds.height
        return min(max(h * CGFloat(knobVisible) / CGFloat(total), 28), h)
    }

    private var knobTop: CGFloat {
        let room = bounds.height - knobHeight
        return total > visible ? room * CGFloat(top) / CGFloat(total - visible) : 0
    }

    private var knob: NSRect {
        NSRect(x: 3, y: knobTop, width: bounds.width - 6, height: knobHeight).insetBy(dx: 0, dy: 1)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard scrolls else { return }
        let path = NSBezierPath(roundedRect: knob, xRadius: (bounds.width - 6) / 2, yRadius: (bounds.width - 6) / 2)
        (hovering || grab != nil ? NSColor.secondaryLabelColor : NSColor.tertiaryLabelColor).setFill()
        path.fill()
    }

    /// The first line on screen for a knob whose top is at `y`.
    private func line(forKnobTop y: CGFloat) -> Int {
        let room = bounds.height - knobHeight
        guard room > 0 else { return 0 }
        let fraction = min(max(y / room, 0), 1)
        return Int((Double(fraction) * Double(total - visible)).rounded())
    }

    override func mouseDown(with event: NSEvent) {
        guard scrolls else { return }
        let p = convert(event.locationInWindow, from: nil)
        if knob.contains(p) {
            grab = p.y - knobTop
        } else {
            // A click on the track: the knob centred there, then dragged from its middle.
            let half = knobHeight / 2
            grab = half
            let target = line(forKnobTop: p.y - half)
            top = target
            onScroll?(target)
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let grab else { return }
        let p = convert(event.locationInWindow, from: nil)
        let offset = min(max(grab, 0), knobHeight)
        let target = line(forKnobTop: p.y - offset)
        if target != top {
            top = target
            needsDisplay = true
        }
        onScroll?(target)
    }

    override func mouseUp(with event: NSEvent) {
        guard grab != nil else { return }
        grab = nil
        needsDisplay = true
        onScrollEnded?()
    }

    override func scrollWheel(with event: NSEvent) {
        if let onWheel { onWheel(event) } else { super.scrollWheel(with: event) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }

    /// The terminal's own scroller (SwiftTerm's) is not drawn: this one is shown in its place. It
    /// stays in the view (only invisible), so the text keeps leaving room for a scroller.
    static func hideNativeScroller(of view: NSView) {
        for case let scroller as NSScroller in view.subviews { scroller.alphaValue = 0 }
    }
}
