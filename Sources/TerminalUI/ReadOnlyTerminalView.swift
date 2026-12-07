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
    /// Optional search query opened from the Search window so the exact term is highlighted.
    var revealQuery: TerminalFindQuery?
    /// Called whenever the find state changes ("3 of 14").
    public var onFindStatus: ((TerminalFindStatus) -> Void)?
    private var theme: TerminalTheme
    private var findQuery: TerminalFindQuery?
    private var findMatches: [BufferMatch] = []
    private var findCurrent: Int?
    private var findInvalidPattern = false
    private let findOverlay = FindOverlay()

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
        drawFind()
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard findQuery != nil, !isReplaying else { return }
        if inLiveResize {
            drawFind()
        } else {
            rescanFind(keepCurrentRow: findCurrent.flatMap { findMatches.indices.contains($0) ? findMatches[$0].row : nil })
        }
    }

    public override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        if findQuery != nil, !isReplaying {
            rescanFind(keepCurrentRow: findCurrent.flatMap { findMatches.indices.contains($0) ? findMatches[$0].row : nil })
        }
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
    private var isReplaying = false
    private var findTimedOut = false

    private func replayChunked(_ raw: [UInt8], completion: @escaping () -> Void) {
        isReplaying = true
        let finish: () -> Void = { [weak self] in
            self?.isReplaying = false
            completion()
        }
        let filtered = ImageSequenceFilter.filtered(raw)
        if filtered.count <= 512 << 10 {
            replayFiltered(filtered[...])
            finish()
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
            guard window != nil else { isReplaying = false; return }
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
                finish()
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
        let t = getTerminal()
        let base = t.buffer.totalLinesTrimmed
        // Find total buffer rows for fraction calculation.
        var totalRows = 0
        while t.getScrollInvariantLine(row: base + totalRows) != nil { totalRows += 1 }
        let total = max(totalRows, 1)

        if let text = revealText, !text.isEmpty {
            let trimmedTarget = text.trimmingCharacters(in: .whitespaces)
            var candidates: [(startRow: Int, endRow: Int)] = []
            var row = base
            while let line = t.getScrollInvariantLine(row: row) {
                if !line.isWrapped || row == base {
                    let logical = BufferSearch.lineText(in: t, row: row)
                    if logical.contains(text) || (!trimmedTarget.isEmpty && logical.contains(trimmedTarget)) {
                        var endRow = row
                        while let next = t.getScrollInvariantLine(row: endRow + 1), next.isWrapped { endRow += 1 }
                        candidates.append((row, endRow))
                    }
                }
                row += 1
            }
            if let best = candidates.min(by: {
                abs(Double($0.startRow - base) / Double(total) - revealFraction)
                    < abs(Double($1.startRow - base) / Double(total) - revealFraction)
            }) {
                scrollTo(row: max(best.startRow - base - t.rows / 3, 0))
                if let q = findQuery ?? revealQuery, !q.term.isEmpty {
                    setFind(q, anchorRow: best.startRow)
                    return
                }
                selection.setSelection(start: Position(col: 0, row: best.startRow - base),
                                       end: Position(col: t.cols, row: best.endRow - base))
                needsDisplay = true
                return
            }
        }
        if let q = findQuery ?? revealQuery, !q.term.isEmpty {
            setFind(q)
        }
    }

    // MARK: In-transcript Find (⌘F / ⌘G / ⇧⌘G)

    public func setFind(_ query: TerminalFindQuery?, anchorRow: Int? = nil) {
        guard let query else {
            findQuery = nil
            findMatches = []
            findCurrent = nil
            findInvalidPattern = false
            findTimedOut = false
            findOverlay.remove()
            reportFind()
            return
        }
        findQuery = query
        guard !isReplaying else { return }
        rescanFind(keepCurrentRow: anchorRow)
    }

    public func findStep(forward: Bool) {
        guard !findMatches.isEmpty else { NSSound.beep(); return }
        let n = findMatches.count
        let next = findCurrent.map { ($0 + (forward ? 1 : -1) + n) % n } ?? (forward ? 0 : n - 1)
        findCurrent = next
        revealCurrentFind(announce: true)
    }

    private func rescanFind(keepCurrentRow: Int?) {
        guard let q = findQuery, !q.term.isEmpty else {
            findMatches = []
            findCurrent = nil
            findInvalidPattern = false
            findOverlay.remove()
            reportFind()
            return
        }
        guard let matcher = try? BufferSearch.matcher(q.term, isRegex: q.isRegex, caseSensitive: q.caseSensitive, wholeWord: q.wholeWord) else {
            findMatches = []
            findCurrent = nil
            findInvalidPattern = true
            findOverlay.remove()
            reportFind()
            return
        }
        findInvalidPattern = false
        findTimedOut = false
        let t = getTerminal()
        if q.isRegex {
            findMatches = BufferSearch.matches(in: t, regex: matcher.regex, limit: 10_000, matcher: matcher, onTimeout: { [weak self] in
                self?.findTimedOut = true
            })
        } else {
            findMatches = BufferSearch.matches(in: t, regex: matcher.regex, limit: 10_000, matcher: matcher)
        }
        if findMatches.isEmpty {
            findCurrent = nil
        } else if let anchor = keepCurrentRow {
            findCurrent = findMatches.firstIndex { $0.rows.contains(anchor) }
                ?? min(FindOverlay.firstIndex(in: findMatches, atOrAfter: anchor), findMatches.count - 1)
        } else {
            let top = t.buffer.totalLinesTrimmed + t.getTopVisibleRow()
            let i = FindOverlay.firstIndex(in: findMatches, atOrAfter: top)
            findCurrent = findMatches.indices.contains(i) ? i : 0
        }
        revealCurrentFind(announce: false)
    }

    private func revealCurrentFind(announce: Bool) {
        if let c = findCurrent, findMatches.indices.contains(c) {
            let t = getTerminal()
            let rows = findMatches[c].rows
            let trimmed = t.buffer.totalLinesTrimmed
            let top = trimmed + t.getTopVisibleRow()
            if rows.lowerBound < top || rows.upperBound >= top + t.rows {
                scrollTo(row: max(rows.lowerBound - trimmed - t.rows / 3, 0))
            }
        }
        drawFind()
        if announce {
            findOverlay.announce(SettingsStore.shared.settings.findHighlight.jumpEffect)
        }
        reportFind()
    }

    private func drawFind() {
        guard window != nil, findQuery != nil, let layer else { return }
        if findOverlay.root.superlayer !== layer || layer.sublayers?.last !== findOverlay.root {
            layer.addSublayer(findOverlay.root)
        }
        let t = getTerminal()
        let trimmed = t.buffer.totalLinesTrimmed
        let scrollerWidth = subviews.compactMap { $0 as? NSScroller }.first(where: { !$0.isHidden })?.frame.width ?? 0
        let textWidth = max(bounds.width - scrollerWidth, 1)
        let caret = caretFrame.size
        let roughWidth = textWidth / CGFloat(max(t.cols, 1))
        let cellWidth = (caret.width > 0 && caret.width < roughWidth * 1.5) ? caret.width : roughWidth
        let cellHeight = caret.height > 0 ? caret.height : bounds.height / CGFloat(max(t.rows, 1))
        let g = FindOverlay.Geometry(
            bounds: bounds,
            cell: CGSize(width: cellWidth, height: cellHeight),
            topRow: trimmed + t.getTopVisibleRow(),
            rows: t.rows,
            textWidth: textWidth,
            scroller: nil,
            firstRow: trimmed,
            lineCount: 1
        )
        let style = SettingsStore.shared.settings.findHighlight
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        findOverlay.update(matches: findMatches, current: findCurrent, geometry: g, style: style,
                           font: font, scale: scale, appearance: effectiveAppearance) { [unowned self] row, columns in
            let term = self.getTerminal()
            guard let line = term.getScrollInvariantLine(row: row) else { return [] }
            var out: [(Int, String)] = []
            for col in columns where col < line.count {
                let cell = line[col]
                if cell.width == 0 { continue }
                let ch = term.getCharacter(for: cell)
                out.append((col, ch == "\0" ? " " : String(ch)))
            }
            return out
        }
    }

    private func reportFind() {
        var status = TerminalFindStatus()
        status.total = findMatches.count
        status.limited = findMatches.count >= 10_000
        status.invalidPattern = findInvalidPattern
        status.timedOut = findTimedOut
        if let c = findCurrent, findMatches.indices.contains(c) {
            status.current = c + 1
        }
        onFindStatus?(status)
    }

    public func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    public func setTerminalTitle(source: TerminalView, title: String) {}
    public func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    public func send(source: TerminalView, data: ArraySlice<UInt8>) {}
    public func scrolled(source: TerminalView, position: Double) { drawFind() }
    public func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    public func bell(source: TerminalView) {}
    public func clipboardCopy(source: TerminalView, content: Data) {}
    public func clipboardRead(source: TerminalView) -> Data? { nil }
    public func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    public func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
