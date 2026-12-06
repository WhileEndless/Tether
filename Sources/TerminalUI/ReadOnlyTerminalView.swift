import AppKit
import SwiftTerm
import TetherCore
import TerminalText

/// Terminal view that only displays bytes; keyboard input is ignored.
public final class ReadOnlyTerminalView: TerminalView, TerminalViewDelegate {
    var pending: Data?
    /// After replaying, scroll to the line containing this text, preferring the occurrence closest
    /// to `fraction` of the transcript (used to open search results).
    var revealText: String?
    var revealFraction: Double = 0
    private var theme: TerminalTheme

    private var metricsScale: CGFloat = 1

    public override init(frame: CGRect) {
        let settings = SettingsStore.shared.settings
        theme = TerminalTheme.resolve(settings, appearance: NSApp.effectiveAppearance)
        var options = TerminalOptions.default
        options.scrollback = 100_000     // grown to what a replay holds (`replay`)
        super.init(frame: frame, font: settings.terminalFont, options: options)
        terminalDelegate = self
        // A transcript is for reading: a visible scroller, and the wheel always scrolls (a replayed
        // program may have turned on mouse reporting, which would otherwise swallow the wheel).
        scrollerStyle = .legacy
        allowMouseReporting = false
        metricsScale = NSScreen.main?.backingScaleFactor ?? 1
        applyTheme()
        getTerminal().registerOscHandler(code: 7771) { _ in }   // Tether's markers in the recording
    }

    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func applyTheme() {
        theme = TerminalTheme.resolve(SettingsStore.shared.settings, appearance: effectiveAppearance)
        installColors(theme.ansi)
        nativeForegroundColor = theme.foreground
        nativeBackgroundColor = theme.background
        selectedTextBackgroundColor = theme.selection
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = theme.background.cgColor
        needsDisplay = true
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        StyledTerminalCopy.menuItems(target: self, preferredFormat: SettingsStore.shared.settings.terminalCopyFormat,
                                     plain: #selector(copyPlainText(_:)), styled: #selector(copyWithStyles(_:)),
                                     ansi: #selector(copyAsANSI(_:))).forEach(menu.addItem)
        let selectAll = NSMenuItem(title: "Select All", action: #selector(selectAll(_:)), keyEquivalent: "a")
        selectAll.target = self
        menu.addItem(selectAll)
        return menu
    }

    public override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) || item.action == #selector(copyPlainText(_:)) ||
            item.action == #selector(copyWithStyles(_:)) || item.action == #selector(copyAsANSI(_:)) {
            return StyledTerminalCopy.hasSelection(in: self)
        }
        return super.validateUserInterfaceItem(item)
    }

    public override func copy(_ sender: Any) {
        guard StyledTerminalCopy.hasSelection(in: self) else { return }
        copySelectedText()
    }

    @objc private func copyPlainText(_ sender: Any?) { copySelectedText(format: .plain) }

    @objc private func copyWithStyles(_ sender: Any?) { copySelectedText(format: .styled) }

    private func copySelectedText(format: TerminalCopyFormat? = nil) {
        if !StyledTerminalCopy.writeSelection(from: self, theme: theme, settings: SettingsStore.shared.settings,
                                             format: format, to: .general) {
            NSSound.beep()
        }
    }

    @objc private func copyAsANSI(_ sender: Any?) {
        let encoding = SettingsStore.shared.settings.ansiCopyEncoding
        if !StyledTerminalCopy.writeANSI(from: self, theme: theme, encoding: encoding, to: .general) {
            NSSound.beep()
        }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateMetricsForScale()
    }

    private func updateMetricsForScale() {
        guard let scale = window?.backingScaleFactor, scale != metricsScale else { return }
        metricsScale = scale
        let size = frame.size
        let currentFont = font
        setFrameSize(.zero)
        font = currentFont
        setFrameSize(size)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateMetricsForScale()
        guard window != nil, let data = pending else { return }
        pending = nil
        // Wait one runloop so the view has its final size before replaying.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.replayChunked([UInt8](data)) { [weak self] in
                guard let self else { return }
                // Leave a full-screen program's screen (where there is no scrollback), stop any mouse
                // reporting or synchronized output it turned on, and hide the replay's cursor.
                self.feed(byteArray: Array("\u{1b}[?1049l\u{1b}[?1047l\u{1b}[?47l\u{1b}[?1000l\u{1b}[?1002l\u{1b}[?1003l\u{1b}[?1006l\u{1b}[?1016l\u{1b}[?2026l\u{1b}[r\u{1b}[?25l".utf8)[...])
                self.fitToView()
                self.scrollTo(row: Int.max / 2)
                self.revealPending()
            }
        }
    }

    /// The size the view had before a replay changed it to the recorded one.
    private var viewSize: (cols: Int, rows: Int)?

    /// Replays at the size the terminal had (`SizeMarker`s in the recording), so programs that
    /// place the cursor, and long lines, come out as they were shown. A slice that starts before
    /// its first marker uses that marker's size (Tether notes the size at least every megabyte).
    /// The most lines a transcript holds: within about 256 MB (a line costs about 24 bytes per
    /// column), and at least what it always held.
    public static func maxLines(cols: Int) -> Int { max(100_000, (256 << 20) / (max(cols, 20) * 24 + 160)) }

    /// Feeds small transcripts synchronously in one turn, and yields between 512 KiB / 8 ms slices
    /// on large transcripts (up to 16 MB) so opening Full History never freezes the app.
    private func replayChunked(_ raw: [UInt8], completion: @escaping () -> Void) {
        let filtered = ImageSequenceFilter.filtered(raw)
        if filtered.count <= 512 << 10 {
            replayFiltered(filtered[...])
            completion()
            return
        }
        let lines = filtered.withUnsafeBufferPointer { b in b.reduce(0) { $0 + ($1 == 0x0a ? 1 : 0) } }
        let t = getTerminal()
        if lines + t.rows > t.options.scrollback { t.changeScrollback(min(lines + t.rows + 1_000, Self.maxLines(cols: t.cols))) }
        let mayClear = SettingsStore.shared.settings.programsMayClearScrollback
        let keepRedraws = SettingsStore.shared.settings.keepRedrawnFrames
        var context = ScrollbackRule.Context(keepRedraws: keepRedraws, readsMarkers: true)
        var rest = filtered[...]
        if let (_, first) = SizeMarker.find(in: rest) { resizeForReplay(first) }
        func step() {
            guard window != nil else { return }
            let startTime = DispatchTime.now().uptimeNanoseconds
            while !rest.isEmpty {
                let sliceEnd = min(rest.startIndex + (256 << 10), rest.endIndex)
                var chunk = rest[rest.startIndex..<sliceEnd]
                // Avoid cutting right inside a SizeMarker sequence when slicing.
                if sliceEnd < rest.endIndex, let nl = chunk.lastIndex(of: 0x0a), nl > chunk.startIndex {
                    chunk = rest[rest.startIndex...nl]
                }
                var piece = chunk
                while let (range, size) = SizeMarker.find(in: piece) {
                    feedKeepingScrollback(piece[piece.startIndex..<range.lowerBound], programsMayClear: mayClear, context: &context)
                    resizeForReplay(size)
                    piece = piece[range.upperBound...]
                }
                feedKeepingScrollback(piece, programsMayClear: mayClear, context: &context)
                rest = rest[chunk.endIndex...]
                if DispatchTime.now().uptimeNanoseconds - startTime >= 8_000_000 { break }
            }
            if rest.isEmpty {
                completion()
            } else {
                DispatchQueue.main.async { [weak self] in guard self != nil else { return }; step() }
            }
        }
        step()
    }

    func replay(_ bytes: ArraySlice<UInt8>) {
        replayFiltered(ImageSequenceFilter.filtered(Array(bytes))[...])
    }

    private func replayFiltered(_ bytes: ArraySlice<UInt8>) {
        // Room for every line of what is shown, however long the session was: a transcript is for
        // reading all of it (its slice is bounded in bytes, `RecordingReader.tailMaxBytes`).
        let lines = bytes.withUnsafeBufferPointer { b in b.reduce(0) { $0 + ($1 == 0x0a ? 1 : 0) } }
        let t = getTerminal()
        if lines + t.rows > t.options.scrollback { t.changeScrollback(min(lines + t.rows + 1_000, Self.maxLines(cols: t.cols))) }
        let mayClear = SettingsStore.shared.settings.programsMayClearScrollback
        let keepRedraws = SettingsStore.shared.settings.keepRedrawnFrames
        var context = ScrollbackRule.Context(keepRedraws: keepRedraws, readsMarkers: true)
        var rest = bytes
        if let (_, first) = SizeMarker.find(in: rest) { resizeForReplay(first) }
        while let (range, size) = SizeMarker.find(in: rest) {
            feedKeepingScrollback(rest[rest.startIndex..<range.lowerBound], programsMayClear: mayClear, context: &context)
            resizeForReplay(size)
            rest = rest[range.upperBound...]
        }
        feedKeepingScrollback(rest, programsMayClear: mayClear, context: &context)
    }

    private func resizeForReplay(_ size: (cols: Int, rows: Int)) {
        let t = getTerminal()
        guard size.cols > 1, size.rows > 1, size.cols != t.cols || size.rows != t.rows else { return }
        if viewSize == nil { viewSize = (t.cols, t.rows) }
        t.resize(cols: size.cols, rows: size.rows)
    }

    /// Back to the window's size once replayed (long lines reflow to it).
    private func fitToView() {
        guard viewSize != nil else { return }
        viewSize = nil
        let current = frame.size
        if current.width >= 40, current.height >= 20 {
            super.setFrameSize(current)
        }
    }

    private func revealPending() {
        guard let text = revealText, !text.isEmpty else { return }
        let t = getTerminal()
        let base = t.buffer.totalLinesTrimmed
        var rows: [Int] = []
        var row = base
        while let line = t.getScrollInvariantLine(row: row) {
            if line.translateToString(trimRight: true).contains(text) { rows.append(row - base) }
            row += 1
        }
        let total = max(row - base, 1)
        guard let best = rows.min(by: { abs(Double($0) / Double(total) - revealFraction) < abs(Double($1) / Double(total) - revealFraction) })
        else { return }
        scrollTo(row: max(best - t.rows / 3, 0))
        selection.setSelection(start: Position(col: 0, row: best), end: Position(col: t.cols, row: best))
        needsDisplay = true
    }

    public func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    public func setTerminalTitle(source: TerminalView, title: String) {}
    public func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    public func send(source: TerminalView, data: ArraySlice<UInt8>) {}
    public func scrolled(source: TerminalView, position: Double) {}
    public func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    public func bell(source: TerminalView) {}
    public func clipboardCopy(source: TerminalView, content: Data) {}
    public func clipboardRead(source: TerminalView) -> Data? { nil }
    public func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    public func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
