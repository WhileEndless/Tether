import AppKit
import SwiftTerm
import TetherCore
import TerminalText
import RecordingKit
import SearchKit

/// What to find in a terminal.
public struct TerminalFindQuery: Equatable, Sendable {
    public var term: String
    public var isRegex = false
    public var caseSensitive = false
    public var wholeWord = false

    public init(term: String, isRegex: Bool = false, caseSensitive: Bool = false, wholeWord: Bool = false) {
        self.term = term
        self.isRegex = isRegex
        self.caseSensitive = caseSensitive
        self.wholeWord = wholeWord
    }
}

/// Where a find stands, for the find bar ("3 of 14").
public struct TerminalFindStatus: Equatable, Sendable {
    /// 1-based position of the current match (0: none).
    public var current = 0
    public var total = 0
    /// More matches than `TerminalFindSession.limit` exist: `total` is a lower bound.
    public var limited = false
    public var invalidPattern = false
    public var timedOut = false
    /// Row of the current match within the history, 0…1 from the top (nil without one).
    public var position: Double?
    /// Earlier output (in the recording) is still being searched: more may come.
    public var searchingRecording = false
    /// How far that search is (0…1), once it has started reading.
    public var recordingProgress: Double?
    /// Some earlier output could not be read (Tether locked, or recorded with another key): not
    /// all of it was searched.
    public var recordingUnreadable = false
    public init() {}
}

/// A find running in one terminal view: its matches, the current one and the overlay.
final class TerminalFindSession {
    static let limit = 10_000

    var query: TerminalFindQuery
    var regex: NSRegularExpression?
    var matcher: BufferSearch.FastMatcher?
    var matches: [BufferMatch] = []
    var current: Int?
    let overlay = FindOverlay()
    var rescanWork: DispatchWorkItem?
    var rescanScheduled: Bool { rescanWork != nil }
    var memoryTask: Task<Void, Never>?
    var rescanAfterMemory = false
    var timedOut = false
    /// Incremented on every user step or explicit search navigation so an in-flight background
    /// rescan never snaps `current` back to a stale match.
    var stepGeneration = 0
    /// Set when the user scrolls away with wheel/trackpad/scroller while Find is open, so the
    /// next ⌘G / ⇧⌘G continues from the area they are looking at instead of jumping back.
    var userScrolledWhileFinding = false
    /// How long the last scan took, so busy output is scanned less often.
    var scanDuration: TimeInterval = 0
    /// How long the last look through everything took (typing waits for a pause when it is long).
    var fullScanDuration: TimeInterval = 0
    /// Rows from here on may have changed since the last scan (the screen's top then): only they
    /// are looked through again. nil: everything is.
    var changedFrom: Int?
    /// The line just above `changedFrom` at that scan: another one there now means the buffer was
    /// rebuilt (cleared, replayed), and everything is looked through again.
    weak var lineAboveChanged: BufferLine?
    var scannedColumns = 0
    var scannedRows = 0
    /// The last scan looked only at what may have changed (for tests).
    var lastScanWasPartial = false
    var scannedAlternate = false
    /// A changed term waits for typing to pause when looking through the buffer takes a while.
    var typing: DispatchWorkItem?

    /// Cached matches inside the currently loaded `HistoryTerminalView` chunk so 60–120 Hz
    /// scrolling and repeated ⌘G steps do not rescan the entire chunk buffer on every event.
    struct HistoryMatchCacheKey: Equatable {
        var viewID: ObjectIdentifier
        var start: Int
        var end: Int
        var rows: Int
        var cols: Int
        var trimmed: Int
        var query: TerminalFindQuery
    }
    var historyMatchCache: (key: HistoryMatchCacheKey, matches: [BufferMatch])?
    /// The currently highlighted match inside `HistoryTerminalView` (for `FindOverlay`).
    var currentHistoryMatch: BufferMatch?

    /// Matches in the recording before what is in memory, oldest first: where they are (reader
    /// positions, within `SearchEngine.offsetPiece`) and as shares of the session for the scroller.
    struct Earlier {
        /// Where its line was finished (left the screen): its text is final by there.
        var offset: Int
        var share: CGFloat
        /// The line it is on and which match in that line, to find it in the history view.
        var line = ""
        var occurrence = 0
        /// Where its line's first row was made (its text was written there or after).
        var start = 0
        /// Stays the same while older matches are put in front (the recording is searched back).
        var id = 0
    }
    /// The next `Earlier.id`.
    var nextEarlierID = 0
    private(set) var earlier: [Earlier] = []
    /// Cached `earlier.map(\.share)` kept in sync in O(1) on single-element updates and
    /// incrementally on batch prepends.
    private(set) var earlierShares: [CGFloat] = []

    func replaceEarlier(_ list: [Earlier]) {
        earlier = list
        earlierShares = list.map(\.share)
    }

    func prependEarlier(_ older: [Earlier]) {
        guard !older.isEmpty else { return }
        earlier = older + earlier
        earlierShares = older.map(\.share) + earlierShares
    }

    func setEarlierShare(_ share: CGFloat, at index: Int) {
        guard earlier.indices.contains(index) else { return }
        earlier[index].share = share
        if earlierShares.indices.contains(index) {
            earlierShares[index] = share
        }
    }

    /// The current match is `earlier[i]` (shown in the history view) rather than one in memory.
    var currentEarlier: Int?
    var earlierTask: Task<Void, Never>?
    var searchingEarlier = false

    deinit {
        rescanWork?.cancel()
        memoryTask?.cancel()
        earlierTask?.cancel()
        typing?.cancel()
    }
    /// How far that look is (0…1), when it has started reading.
    var earlierProgress: Double?
    /// Lines the terminal had dropped when the recording was searched (more dropped since: again,
    /// at most every `researchInterval`), and when that was.
    var earlierDropped = -1
    var earlierSearchedAt: TimeInterval = 0
    static let researchInterval: TimeInterval = 30
    /// The earlier match to go to once the recording is searched: at (or near) this position and
    /// optional line text (a result opened from Search), or the first one from where the history
    /// view is (`fromView`).
    var pendingEarlier: (offset: Int?, line: String?, fromView: Bool)?
    /// The earlier match asked for while another part of the recording was being read (its id).
    var queuedEarlier: Int?
    /// The match selected at once in the part of the recording on screen (`markMatchInView`): its
    /// line's text and which occurrence on it, and where the view's top was in the recording.
    var viewPick: (line: String, occurrence: Int, from: Int)?
    /// The match of the recording's last selected: which, where in the part shown, and that part.
    /// Where in the text it is (found again in any part of the recording that holds it).
    var lastEarlierPick: (id: Int, place: HistoryTerminalView.Place?)?

    /// The place in `earlier` of the match `id`.
    func earlierIndex(of id: Int) -> Int? { earlier.firstIndex { $0.id == id } }
    /// The current match, when it is the earlier one `id` (it may have moved in `earlier`).
    func currentEarlier(is id: Int) -> Int? {
        currentEarlier.flatMap { earlier.indices.contains($0) && earlier[$0].id == id ? $0 : nil }
    }
    /// Some of the recording could not be read (see `TerminalFindStatus.recordingUnreadable`).
    var recordingUnreadable = false
    /// A step asked for before any match was found (the recording still being searched): taken
    /// once the first one is (forwards or not).
    var waitingStep: Bool?

    init(query: TerminalFindQuery) { self.query = query }
}

extension TetherTerminalView {
    /// Starts, changes or (nil) ends the find. A new search starts at the match nearest the
    /// latest output on screen — or on `anchorRow` (scroll-invariant), e.g. a match picked in the
    /// search window; a changed term keeps the place of the current match where it can.
    /// `earlierOffset`: a match in the recording (a result opened from Search, at about that
    /// position) is to be the current one.
    /// `anchorText`: optional text of the line picked in Search (used to disambiguate inside a
    /// recording offset chunk or after a terminal resize/reflow).
    /// `immediate`: skip the internal 180 ms typing debounce (used when the caller already
    /// debounced or when the user pressed Return / picked a Search result).
    /// Returns false when nothing changed (the same term without an anchor).
    @discardableResult
    public func setFind(_ query: TerminalFindQuery?, anchorRow: Int? = nil, earlierOffset: Int? = nil,
                        anchorText: String? = nil, immediate: Bool = false) -> Bool {
        guard let query else {
            findSession?.rescanWork?.cancel()
            findSession?.rescanWork = nil
            findSession?.memoryTask?.cancel()
            findSession?.typing?.cancel()
            findSession?.earlierTask?.cancel()
            findSession?.overlay.remove()
            history?.findOverlay.remove()
            if history?.selectionIsFindHighlight == true {
                history?.selection.selectNone()
                history?.selectionIsFindHighlight = false
                history?.needsDisplay = true
            }
            findSession = nil
            notifyUpdateChanges = false
            reportFind()
            return true
        }
        let hasAnchor = anchorRow != nil || earlierOffset != nil
        if let s = findSession, s.query == query, !hasAnchor {
            drawFind()
            reportFind()
            return false
        }
        let previous = findSession.flatMap { s in s.current.flatMap { s.matches.indices.contains($0) ? s.matches[$0] : nil } }
        let session = findSession ?? TerminalFindSession(query: query)
        let sameQuery = findSession != nil && session.query == query
        let hadPendingScan = session.rescanWork != nil || session.memoryTask != nil
        let slow = findSession != nil && session.fullScanDuration > 0.03
        session.rescanWork?.cancel()
        session.rescanWork = nil
        session.memoryTask?.cancel()
        session.memoryTask = nil
        session.timedOut = false
        session.waitingStep = nil
        session.userScrolledWhileFinding = false
        session.stepGeneration &+= 1
        session.typing?.cancel()
        session.typing = nil
        if !sameQuery {
            session.earlierTask?.cancel()
            session.historyMatchCache = nil
            session.currentHistoryMatch = nil
        }
        session.query = query
        findSession = session
        notifyUpdateChanges = true

        // Fast path: same query already scanned (with no pending rescan for new output), just
        // jumping to a new Search anchor!
        if sameQuery, hasAnchor, !session.searchingEarlier || anchorRow != nil {
            if let earlierOffset, !session.searchingEarlier, !session.earlier.isEmpty {
                session.pendingEarlier = (earlierOffset, anchorText.map { String(Self.lineKey($0)) }, false)
                applyPendingEarlier()
                return true
            }
            if let anchorRow, !hadPendingScan, !session.matches.isEmpty {
                if isBrowsingHistory { leaveHistoryForFind() }
                session.currentEarlier = nil
                session.lastEarlierPick = nil
                session.currentHistoryMatch = nil
                session.pendingEarlier = nil
                session.current = Self.bestMatchIndex(in: session.matches, terminal: getTerminal(),
                                                      anchorRow: anchorRow, anchorText: anchorText)
                selection.selectNone()
                revealCurrentMatch(announce: true)
                return true
            }
        }

        // A long scrollback takes a moment to look through: while the term is being typed it is
        // looked through once typing pauses, not for every letter.
        if slow, !hasAnchor, !immediate {
            let work = DispatchWorkItem { [weak self, weak session] in
                guard let self, let session, self.findSession === session, session.query == query else { return }
                session.typing = nil
                self.applyFind(session, previous: previous, anchorRow: nil, earlierOffset: nil, anchorText: nil)
            }
            session.typing = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
            return true
        }
        applyFind(session, previous: previous, anchorRow: anchorRow, earlierOffset: earlierOffset, anchorText: anchorText)
        return true
    }

    private func applyFind(_ session: TerminalFindSession, previous: BufferMatch?, anchorRow: Int?,
                           earlierOffset: Int?, anchorText: String?) {
        let query = session.query
        if query.term.isEmpty {
            session.regex = nil
            session.matcher = nil
        } else if let m = try? BufferSearch.matcher(query.term, isRegex: query.isRegex,
                                                    caseSensitive: query.caseSensitive, wholeWord: query.wholeWord) {
            session.matcher = m
            session.regex = m.regex
        } else {
            session.matcher = nil
            session.regex = nil
        }
        scanFind(everything: true) { [self] in
            finishFind(session, previous: previous, anchorRow: anchorRow, earlierOffset: earlierOffset, anchorText: anchorText)
        }
    }

    private func finishFind(_ session: TerminalFindSession, previous: BufferMatch?, anchorRow: Int?,
                            earlierOffset: Int?, anchorText: String?) {
        session.currentEarlier = nil
        session.currentHistoryMatch = nil
        history?.selection.selectNone()
        history?.selectionIsFindHighlight = false
        // Explicit live anchor takes precedence even if the user was scrolled back in history:
        // leave history cleanly so the live match is actually revealed on screen.
        if let earlierOffset {
            session.pendingEarlier = (earlierOffset, anchorText.map { String(Self.lineKey($0)) }, false)
        } else if anchorRow != nil {
            session.pendingEarlier = nil
            if isBrowsingHistory { leaveHistoryForFind() }
        } else if isBrowsingHistory {
            session.pendingEarlier = (nil, nil, true)
        } else {
            session.pendingEarlier = nil
        }
        if session.timedOut {
            session.current = nil
            session.earlierTask?.cancel()
            drawFind()
            reportFind()
            return
        }
        searchRecordingForFind(restart: true)
        if session.pendingEarlier != nil {
            session.current = nil
            reportFind()
            drawFind()
            // Browsing: what the view shows is looked through at once (the recording's search can
            // take a while), from the top of the view.
            if session.pendingEarlier?.fromView == true { markMatchInView(session) }
            return
        }

        let m = session.matches
        if m.isEmpty {
            session.current = nil
        } else if let anchorRow {
            session.current = Self.bestMatchIndex(in: m, terminal: getTerminal(),
                                                  anchorRow: anchorRow, anchorText: anchorText)
            selection.selectNone()
        } else if let previous {
            let i = FindOverlay.firstIndex(in: m, atOrAfter: previous.row)
            session.current = m.indices.contains(i) ? i : m.count - 1
        } else {
            // The first match on screen, from the top (↩ / ⌘G then goes on downwards to the next
            // one there); with none on screen, the nearest one above it (the most recent output
            // before what is shown), else the first below.
            let top = findGeometry.topRow
            let bottom = top + getTerminal().rows
            let onScreen = FindOverlay.firstIndex(in: m, atOrAfter: top)
            if m.indices.contains(onScreen), m[onScreen].row < bottom {
                session.current = onScreen
            } else {
                session.current = onScreen > 0 ? onScreen - 1 : min(onScreen, m.count - 1)
            }
        }
        // Typing more of the term usually keeps the same match: it is shown again only when the
        // find lands somewhere else.
        let landed = session.current.map { m[$0].row }
        revealCurrentMatch(announce: anchorRow != nil || (landed != nil && landed != previous?.row))
    }

    /// Picks the best match index for a live Search anchor, tolerating reflow/resize shifts via
    /// `anchorText` when available.
    private static func bestMatchIndex(in matches: [BufferMatch], terminal: Terminal,
                                       anchorRow: Int, anchorText: String?) -> Int {
        if let exact = matches.firstIndex(where: { $0.rows.contains(anchorRow) }) {
            if let anchorText, !anchorText.isEmpty {
                let want = lineKey(anchorText)
                let start = BufferSearch.lineStart(in: terminal, row: matches[exact].row)
                let key = lineKey(BufferSearch.lineText(in: terminal, row: start))
                if key == want || key.contains(want) {
                    return exact
                }
                // Terminal resized/reflowed since the search snapshot: locate the matching line closest to `anchorRow`.
                if let nearby = nearestMatch(withLineKey: want, to: anchorRow, in: matches, terminal: terminal) {
                    return nearby
                }
            }
            return exact
        }
        if let anchorText, !anchorText.isEmpty,
           let nearby = nearestMatch(withLineKey: lineKey(anchorText), to: anchorRow, in: matches, terminal: terminal) {
            return nearby
        }
        return min(FindOverlay.firstIndex(in: matches, atOrAfter: anchorRow), matches.count - 1)
    }

    private static func nearestMatch(withLineKey want: Substring, to anchorRow: Int,
                                     in matches: [BufferMatch], terminal: Terminal) -> Int? {
        var best: (idx: Int, dist: Int)?
        // Check a generous window around `anchorRow` so reflow shifts are caught without scanning 10k rows.
        let pivot = min(FindOverlay.firstIndex(in: matches, atOrAfter: anchorRow), matches.count)
        let lo = max(0, pivot - 80)
        let hi = min(matches.count, pivot + 80)
        var checkedLineStart = -1
        var checkedMatched = false
        for i in lo..<hi {
            let lineStart = BufferSearch.lineStart(in: terminal, row: matches[i].row)
            if lineStart != checkedLineStart {
                checkedLineStart = lineStart
                let key = lineKey(BufferSearch.lineText(in: terminal, row: lineStart))
                checkedMatched = key == want || key.contains(want)
            }
            if checkedMatched {
                let d = abs(matches[i].row - anchorRow)
                if best == nil || d < best!.dist { best = (i, d) }
            }
        }
        return best?.idx
    }

    /// ⌘G / ⇧⌘G: the next or previous match, round the end.
    /// Matches in the recording come first (the oldest output), then those in memory.
    public func findStep(forward: Bool) {
        flushPendingFind()
        guard let s = findSession else { NSSound.beep(); return }
        s.stepGeneration &+= 1
        if s.memoryTask != nil { s.waitingStep = forward; return }
        if s.matches.isEmpty && s.earlier.isEmpty {
            // Still looking through the recording: the step is taken when a match turns up.
            if s.searchingEarlier { s.waitingStep = forward } else { NSSound.beep() }
            return
        }
        s.waitingStep = nil
        let e = s.earlier.count, n = s.matches.count
        let all = e + n

        // If the user scrolled away (e.g. scrolled up into history or dragged the scroller thumb)
        // since the last find jump, continue from where they are looking now instead of yanking
        // them back to the old match.
        if s.userScrolledWhileFinding {
            s.userScrolledWhileFinding = false
            if isBrowsingHistory, let h = history, !h.loading, !h.feeding, e > 0,
               let topOff = h.offsetAtTop ?? h.shown?.start {
                s.lastEarlierPick = nil
                let target: Int
                if forward {
                    if let idx = s.earlier.firstIndex(where: { $0.offset >= topOff }) {
                        target = idx
                    } else if n > 0 {
                        stepToMemoryMatch(0, session: s)
                        return
                    } else {
                        target = 0
                    }
                } else {
                    if let idx = s.earlier.lastIndex(where: { $0.start <= topOff }) {
                        target = idx
                    } else if n > 0 {
                        stepToMemoryMatch(n - 1, session: s)
                        return
                    } else {
                        target = e - 1
                    }
                }
                showEarlierMatch(target, fromMemory: false, forward: forward)
                return
            } else if !isBrowsingHistory, n > 0 {
                let top = findGeometry.topRow
                let bottom = top + getTerminal().rows
                let currentVisible = s.current.flatMap { s.matches.indices.contains($0) ? s.matches[$0] : nil }
                    .map { $0.rows.upperBound >= top && $0.rows.lowerBound < bottom } ?? false
                if !currentVisible {
                    let target: Int
                    if forward {
                        let i = FindOverlay.firstIndex(in: s.matches, atOrAfter: top)
                        target = i < n ? i : 0
                    } else {
                        let i = FindOverlay.firstIndex(in: s.matches, atOrAfter: bottom)
                        if i == 0, e > 0 {
                            showEarlierMatch(e - 1, fromMemory: true, forward: false)
                            return
                        }
                        target = i > 0 ? i - 1 : n - 1
                    }
                    stepToMemoryMatch(target, session: s)
                    return
                }
            }
        }

        let position = s.currentEarlier ?? s.current.map { e + $0 }
        // Nothing current yet: forwards from the first match in memory, backwards from the newest;
        // with none in memory, the newest of the recording's (nearest; it is searched from its end).
        let next = position.map { ($0 + (forward ? 1 : -1) + all) % all } ?? (forward && n > 0 ? e : all - 1)
        if next < e {
            showEarlierMatch(next, fromMemory: position.map { $0 >= e } ?? true, forward: forward)
            return
        }
        stepToMemoryMatch(next - e, session: s)
    }

    private func stepToMemoryMatch(_ index: Int, session s: TerminalFindSession) {
        s.currentEarlier = nil
        s.lastEarlierPick = nil
        s.currentHistoryMatch = nil
        s.current = index
        if isBrowsingHistory { leaveHistoryForFind() }
        revealCurrentMatch(announce: true)
    }

    /// Leaves `HistoryTerminalView` specifically for jumping to a live find match, without
    /// clearing `findSession`'s live state or bumping `revealGeneration`.
    private func leaveHistoryForFind() {
        guard isBrowsingHistory else { return }
        history?.selection.selectNone()
        history?.selectionIsFindHighlight = false
        leaveHistory(scrollTo: nil, fromFind: true)
    }

    /// A term still waiting for typing to pause, or output not looked through yet: done now, so a
    /// step goes on from the matches of the term shown (a deferred look would otherwise put the
    /// current match back where it was and the step was lost).
    private func flushPendingFind() {
        guard let s = findSession else { return }
        if let typing = s.typing {
            typing.cancel()
            s.typing = nil
            let prev = s.current.flatMap { s.matches.indices.contains($0) ? s.matches[$0] : nil }
            applyFind(s, previous: prev, anchorRow: nil, earlierOffset: nil, anchorText: nil)
        } else if let work = s.rescanWork, s.regex != nil, s.currentEarlier == nil, s.pendingEarlier == nil {
            work.cancel()
            s.rescanWork = nil
            let stepGen = s.stepGeneration
            let previous = s.current.flatMap { s.matches.indices.contains($0) ? s.matches[$0] : nil }
            scanFind {
                guard s.stepGeneration == stepGen else { return }
                if let previous, !s.matches.isEmpty {
                    let i = FindOverlay.firstIndex(in: s.matches, atOrAfter: previous.row)
                    s.current = s.matches.firstIndex(of: previous) ?? (s.matches.indices.contains(i) ? i : s.matches.count - 1)
                } else {
                    s.current = s.matches.isEmpty ? nil : s.matches.count - 1
                }
            }
        }
    }

    /// Searches the recording for what is no longer in memory, in the background, a moment after
    /// the term was typed (not for every letter). `restart`: the term changed; otherwise only when
    /// more lines left memory since, and at most every `researchInterval`.
    func searchRecordingForFind(restart: Bool) {
        guard let s = findSession else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if !restart {
            guard !s.searchingEarlier, s.earlierDropped != linesDropped,
                  now - s.earlierSearchedAt >= TerminalFindSession.researchInterval else { return }
        }
        s.earlierTask?.cancel()
        if restart {
            s.replaceEarlier([])
            s.currentEarlier = nil
            s.lastEarlierPick = nil
            s.currentHistoryMatch = nil
            s.recordingUnreadable = false
        }
        guard let regex = s.regex, hasOlderOutput, hasHistoryOnDisk, let reader = historyReader else {
            s.searchingEarlier = false
            applyPendingEarlier()
            return
        }
        s.searchingEarlier = true
        s.earlierProgress = nil
        s.earlierDropped = linesDropped
        let index = exactIndex
        let term = s.query
        let fastMatcher = s.matcher
        s.earlierTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(restart ? 350 : 0))
            guard !Task.isCancelled, let self else { return }
            // Where memory starts in the recording is found by its first lines, without copying
            // or double-decoding the entire scrollback buffer.
            let (skip, head) = self.memoryLinesForFind()
            guard !Task.isCancelled else { return }
            // The recording made current; the search itself is a child task at `.utility` priority
            // so background disk/emulation work never starves typing or rendering on the main thread.
            let target: RecordingSnapshot? = await withCheckedContinuation { done in
                if !reader({ done.resume(returning: $0) }) { done.resume(returning: nil) }
            }
            guard let snap = target, !Task.isCancelled else { return }
            let found: [TerminalFindSession.Earlier] = await withTaskGroup(of: [TerminalFindSession.Earlier].self) { group in
                group.addTask(priority: .utility) { [weak self] in
                    let base = index.map { $0.partLengths.isEmpty ? 0 : $0.removedLength(firstPart: RecordingParts.parts(of: snap.url).first?.number) } ?? 0
                    let totalLines = max((index?.lines ?? 0) + 1, 1)
                    let removedLines = index.map { base > 0 ? min(Int($0.line(near: base)), max(totalLines - 1, 0)) : 0 } ?? 0
                    let effectiveLines = max(totalLines - removedLines, 1)
                    func earlier(_ found: [FoundLine]) -> [TerminalFindSession.Earlier] {
                        var all: [TerminalFindSession.Earlier] = []
                        for m in found {
                            // On the scroller where its line was written (aligned with removedSessionLines).
                            let share: CGFloat = index.map {
                                let adjusted = max($0.line(near: m.start + base) - Double(removedLines), 0)
                                return CGFloat(adjusted) / CGFloat(effectiveLines)
                            } ?? CGFloat(m.start) / CGFloat(max(snap.length, 1))
                            // One per occurrence (a line can hold several), as in memory.
                            for n in m.ranges.indices {
                                all.append(.init(offset: m.end, share: share, line: String(TetherTerminalView.lineKey(m.text)), occurrence: n, start: m.start))
                            }
                        }
                        return all
                    }
                    // From the end back: accumulate batches in reverse and flatten once at the end
                    // (avoids O(K²) array prepending on large recordings).
                    var batches: [[TerminalFindSession.Earlier]] = []
                    let complete: Bool
                    do {
                        complete = try SearchEngine.findBackward(read: { snap.bytes(from: $0, to: $1) }, length: snap.length, regex: regex,
                                                   matcher: fastMatcher,
                                                   memoryLines: skip, memoryHead: head, limit: TerminalFindSession.limit,
                                                   progress: { share in Task { @MainActor in self?.noteRecordingSearched(share, term: term) } }) { batch in
                        let older = earlier(batch)
                        batches.append(older)
                        if restart { Task { @MainActor in self?.noteEarlierBatch(older, term: term) } }
                        return !Task.isCancelled
                        }
                    } catch is BufferSearch.SearchTimeout {
                        await self?.noteFindTimeout(term: term)
                        return []
                    } catch { return [] }
                    if !complete { Task { @MainActor in self?.noteRecordingUnreadable(term: term) } }
                    var all: [TerminalFindSession.Earlier] = []
                    all.reserveCapacity(batches.reduce(0) { $0 + $1.count })
                    for b in batches.reversed() { all.append(contentsOf: b) }
                    return Array(all.suffix(TerminalFindSession.limit))
                }
                return await group.next() ?? []
            }
            guard !Task.isCancelled, let s = self.findSession, s.query == term else { return }
            s.searchingEarlier = false
            s.earlierProgress = nil
            s.earlierSearchedAt = ProcessInfo.processInfo.systemUptime
            self.settleEarlier(found)
            self.applyPendingEarlier()
            self.drawFind()
            self.reportFind()
            if let forward = s.waitingStep {
                s.waitingStep = nil
                if !found.isEmpty || !s.matches.isEmpty { self.findStep(forward: forward) } else { NSSound.beep() }
            }
        }
    }

    /// Positions in the recording the history view is to know the rows of: where each match's
    /// piece of output starts and ends.
    func findCutOffsets() -> [Int] {
        guard let s = findSession, !s.earlier.isEmpty else { return [] }
        var cuts = Set<Int>()
        for e in s.earlier {
            cuts.insert(e.offset)
            cuts.insert(e.start)
        }
        return Array(cuts)
    }

    /// What identifies a line for finding it again: its text without trailing blanks, at most
    /// 400 characters (ten thousand matches keep it).
    nonisolated static func lineKey(_ s: String) -> Substring {
        var t = Substring(s)
        while let c = t.last, c == " " || c == "\t" || c == "\0" { t = t.dropLast() }
        return t.prefix(400)
    }

    /// Matches found in the recording, older than those found before (it is searched from its
    /// end back): put in front, counted and marked at once, and ⌘G reaches them while the rest is
    /// still being looked for. What points into the list moves with it.
    func noteEarlierBatch(_ older: [TerminalFindSession.Earlier], term: TerminalFindQuery) {
        guard let s = findSession, s.query == term, s.searchingEarlier, !older.isEmpty else { return }
        var older = older
        for k in older.indices { older[k].id = s.nextEarlierID; s.nextEarlierID += 1 }
        s.prependEarlier(older)
        if let c = s.currentEarlier { s.currentEarlier = c + older.count }
        drawFind()
        reportFind()
        if let forward = s.waitingStep { findStep(forward: forward) }
    }

    /// The search of the recording ended with `found` (oldest first): the list shown becomes it,
    /// keeping the ids (and so the current match) of those already shown.
    private func settleEarlier(_ found: [TerminalFindSession.Earlier]) {
        guard let s = findSession else { return }
        func key(_ e: TerminalFindSession.Earlier) -> String { "\(e.start)|\(e.offset)|\(e.occurrence)|\(e.line)" }
        var known: [String: [Int]] = [:]
        for e in s.earlier { known[key(e), default: []].append(e.id) }
        let currentID = s.currentEarlier.flatMap { s.earlier.indices.contains($0) ? s.earlier[$0].id : nil }
        let currentStart = s.currentEarlier.flatMap { s.earlier.indices.contains($0) ? s.earlier[$0].start : nil }
        var settled = found
        for k in settled.indices {
            if var ids = known[key(settled[k])], !ids.isEmpty {
                settled[k].id = ids.removeFirst()
                known[key(settled[k])] = ids
            } else {
                settled[k].id = s.nextEarlierID
                s.nextEarlierID += 1
            }
        }
        s.replaceEarlier(settled)
        if let currentID {
            s.currentEarlier = settled.firstIndex { $0.id == currentID } ?? currentStart.flatMap { start in settled.firstIndex { $0.start >= start } }
        }
    }

    private func noteFindTimeout(term: TerminalFindQuery) {
        guard let session = findSession, session.query == term else { return }
        session.timedOut = true
        reportFind()
    }

    /// Some of the recording could not be read while `term` was looked for there.
    func noteRecordingUnreadable(term: TerminalFindQuery) {
        guard let s = findSession, s.query == term else { return }
        s.recordingUnreadable = true
        reportFind()
    }

    /// How far the look into the recording for `term` is (0…1), for the find bar.
    func noteRecordingSearched(_ share: Double, term: TerminalFindQuery) {
        guard let s = findSession, s.query == term, s.searchingEarlier else { return }
        let percent = (share * 100).rounded(.down) / 100
        guard s.earlierProgress != percent else { return }
        s.earlierProgress = percent
        reportFind()
    }

    /// The recording is searched: the match a result or a change of term while browsing asked for.
    private func applyPendingEarlier() {
        guard let s = findSession, let pending = s.pendingEarlier else { return }
        s.pendingEarlier = nil
        var target: Int?
        if let offset = pending.offset {
            // Prefer exact line-text match nearest to `offset` so multiple matches inside the same
            // 16 KB `SearchEngine.offsetPiece` jump to the exact line the user clicked.
            if let wantLine = pending.line, !wantLine.isEmpty {
                let matchingIndices = s.earlier.indices.filter { s.earlier[$0].line == wantLine && s.earlier[$0].occurrence == 0 }
                target = matchingIndices.min(by: { abs(s.earlier[$0].offset - offset) < abs(s.earlier[$1].offset - offset) })
            }
            if target == nil {
                target = s.earlier.firstIndex { $0.offset >= offset } ?? s.earlier.indices.last
            }
        } else if pending.fromView, let pick = s.viewPick,
                  let i = s.earlier.firstIndex(where: { $0.offset >= pick.from && $0.line == pick.line && $0.occurrence == pick.occurrence }) {
            // The one already selected on screen: it is the current one now, and stays where it is.
            s.viewPick = nil
            if isBrowsingHistory, let h = history, h.selection.active {
                s.lastEarlierPick = (s.earlier[i].id, h.place(ofRow: h.selection.start.row + h.getTerminal().buffer.totalLinesTrimmed, column: h.selection.start.col))
                s.currentEarlier = i
                s.current = nil
                reportFind()
                drawFind()
                return
            }
            target = i
        } else if pending.fromView, let h = history, let start = h.offsetAtTop ?? h.shown?.start {
            // From the top of the view (the line looked at).
            target = s.earlier.firstIndex { $0.offset >= start }
        }
        s.viewPick = nil
        if let target {
            showEarlierMatch(target)
        } else {
            // None there: the find goes on in memory, from the most recent output.
            if isBrowsingHistory, pending.offset == nil { leaveHistoryForFind() }
            s.current = s.matches.isEmpty ? nil : s.matches.count - 1
            revealCurrentMatch(announce: false)
        }
    }

    private func cachedHistoryMatches(in h: HistoryTerminalView, session: TerminalFindSession,
                                      regex: NSRegularExpression, limit: Int = TerminalFindSession.limit) -> [BufferMatch] {
        guard !session.timedOut, let shown = h.shown else { return [] }
        let t = h.getTerminal()
        let key = TerminalFindSession.HistoryMatchCacheKey(
            viewID: ObjectIdentifier(h),
            start: shown.start,
            end: shown.end,
            rows: h.bufferRows,
            cols: t.cols,
            trimmed: t.buffer.totalLinesTrimmed,
            query: session.query
        )
        if let cached = session.historyMatchCache, cached.key == key {
            return limit < cached.matches.count ? Array(cached.matches.prefix(limit)) : cached.matches
        }
        let found: [BufferMatch]
        if session.query.isRegex {
            found = BufferSearch.matches(in: t, regex: regex, limit: TerminalFindSession.limit, matcher: session.matcher, onTimeout: { [self] in
                noteFindTimeout(term: session.query)
            })
        } else {
            found = BufferSearch.matches(in: t, regex: regex, limit: TerminalFindSession.limit, matcher: session.matcher)
        }
        if !session.timedOut {
            session.historyMatchCache = (key, found)
        }
        return limit < found.count ? Array(found.prefix(limit)) : found
    }

    /// The first match in what the history view holds, from the top of the view (else the last one
    /// above it): selected and shown, before the recording's search has said which one it is.
    private func markMatchInView(_ s: TerminalFindSession) {
        guard isBrowsingHistory, let h = history, !h.loading, !h.feeding, let regex = s.regex else { return }
        let t = h.getTerminal()
        let found = cachedHistoryMatches(in: h, session: s, regex: regex)
        let trimmed = t.buffer.totalLinesTrimmed
        let top = t.buffer.yDisp + trimmed
        guard let m = found.first(where: { $0.row >= top }) ?? found.last,
              let first = m.segments.first, let last = m.segments.last else { return }
        // Remembered by its line, as the recording's matches are (see `applyPendingEarlier`).
        let lineStart = BufferSearch.lineStart(in: t, row: m.row)
        let occurrence = found.filter { BufferSearch.lineStart(in: t, row: $0.row) == lineStart && $0.row <= m.row }
            .firstIndex { $0.row == m.row && $0.segments.first?.columns == first.columns } ?? 0
        s.viewPick = (String(Self.lineKey(BufferSearch.lineText(in: t, row: lineStart))), occurrence, h.offsetAtTop ?? h.shown?.start ?? 0)
        s.currentHistoryMatch = m
        h.selection.setSelection(start: Position(col: first.columns.lowerBound, row: first.row - trimmed),
                                 end: Position(col: last.columns.upperBound, row: last.row - trimmed))
        h.selectionIsFindHighlight = true
        h.notePlaced()
        if !Self.inSight(m.rows, top: top, rows: t.rows, coveredAtTop: findBarCoveredRows) {
            h.placeView(row: max(m.row - trimmed - t.rows / 3, 0))
        }
        h.flashRows((m.row - trimmed)...(m.rows.upperBound - trimmed))
        drawFind()
    }

    /// Shows match `i` of the recording's in the history view, with the matched text selected:
    /// in place when the view holds that part, otherwise read (after a read under way).
    /// `fromMemory`: the step came from memory (or from no match), backwards (`forward` false: the
    /// last match above where memory starts) or round to the recording's first match.
    func showEarlierMatch(_ i: Int, fromMemory: Bool = false, forward: Bool = true) {
        guard let s = findSession, s.earlier.indices.contains(i), let regex = s.regex else { return }
        let target = s.earlier[i]
        let offset = target.offset, id = target.id
        // Matches whose lines were made in the same piece of output, up to this one.
        let piece = s.earlier[(s.earlier.firstIndex { $0.start == target.start } ?? i)...i]
        // Which of the matches in the same piece this is, and which of the lines with its text there.
        let nth = piece.count - 1
        let sameLine = piece.filter { $0.line == target.line && $0.occurrence == 0 }.count - (target.occurrence == 0 ? 1 : 0)
        let last = s.lastEarlierPick
        s.currentEarlier = i
        s.current = nil
        s.queuedEarlier = nil
        reportFind()
        drawFind()
        if let h = history, isBrowsingHistory, h.loading { s.queuedEarlier = id; return }

        // One step from the match selected before: the next (previous) match in the text from it.
        // The recording's search knows a line only by the piece of output it left the screen in —
        // long after it was written where a program redrew below it — so places from it would
        // pick other lines with the same text, or the same ones again.
        if let last, let place = last.place, let lastIndex = s.earlierIndex(of: last.id), abs(lastIndex - i) == 1 {
            let forward = i > lastIndex
            if isBrowsingHistory, let h = history,
               let m = neighbour(in: h, session: s, regex: regex, of: place, forward: forward, expectedLine: target.line) {
                showPick(m, in: h, index: i)
                return
            }
            // Not in the part shown: the part from there on is read, through the match; back, a
            // part reaching further back each time until it holds one (output redrawn in place
            // gives few rows for its lines).
            var span = Self.backSpan
            func read(at start: Int, through end: Int?) {
                let shown = showRecording(at: start, through: end) { [weak self] row in
                    guard let self, let h = self.history, let s = self.findSession, let i = s.currentEarlier(is: id) else { return }
                    // Whether the part read holds the match: a part holds only so many lines, and
                    // long output between two matches leaves it short of the next one.
                    let holds = h.shown.map { forward ? $0.end >= offset : $0.start <= target.start } ?? false
                    if let m = self.neighbour(in: h, session: s, regex: regex, of: place, forward: forward, expectedLine: target.line) {
                        self.showPick(m, in: h, index: i)
                    } else if !forward, !holds, let first = h.shown?.start, first > 0, span < Self.backSpan << 6, h.row(of: place) != nil {
                        span *= 2
                        read(at: max(place.cut - span, 0), through: place.cut)
                    } else if holds, let m = self.pick(in: h, session: s, regex: regex, target: target, sameLine: sameLine, nth: nth, from: row) {
                        self.showPick(m, in: h, index: i)
                    } else {
                        // Not in it: read from where its line was made (another line with the same
                        // text in the part read is not it).
                        s.lastEarlierPick = nil
                        self.showEarlierMatch(i)
                    }
                }
                if !shown { s.queuedEarlier = id }
            }
            if forward {
                read(at: place.cut, through: offset)
            } else {
                let near = place.cut - target.start <= Self.backSpan << 6
                read(at: near ? min(target.start, max(place.cut - span, 0)) : max(place.cut - span, 0), through: place.cut)
            }
            return
        }
        // From memory, back: the last match above where memory starts.
        // (The recording is searched from its end: the newest of its matches is known first.)
        if fromMemory, !forward, i == s.earlier.count - 1, !isBrowsingHistory,
           enterHistoryAtSeam(then: { [weak self] h in
               guard let self, let s = self.findSession, let i = s.currentEarlier(is: id) else { return }
               let found = self.cachedHistoryMatches(in: h, session: s, regex: regex)
               let seam = h.seamRow ?? Int.max
               if let m = found.last(where: { $0.row < seam }) { self.showPick(m, in: h, index: i) } else { self.showEarlierMatch(i) }
           }) {
            return
        }
        // From where its line was made (round from the end: the recording's first match).
        let start = fromMemory && forward && i == 0 && !s.searchingEarlier ? 0 : target.start
        // The part shown holds it: no reading (the piece's row is where a cut was made).
        if isBrowsingHistory, let h = history, let cut = h.snapped(start), h.knowsRow(atOffset: cut), let row = h.row(atOffset: cut), let w = h.shown, w.end >= offset,
           let m = pick(in: h, session: s, regex: regex, target: target, sameLine: sameLine, nth: nth, from: row + h.getTerminal().buffer.totalLinesTrimmed) {
            showPick(m, in: h, index: i)
            return
        }
        let shown = showRecording(at: start, through: offset) { [weak self] row in
            guard let self, let h = self.history, let s = self.findSession, let i = s.currentEarlier(is: id) else { return }
            let first = start == 0 ? self.cachedHistoryMatches(in: h, session: s, regex: regex, limit: 1).first : nil
            if let m = first ?? self.pick(in: h, session: s, regex: regex, target: target, sameLine: sameLine, nth: nth, from: row) {
                self.showPick(m, in: h, index: i)
            }
        }
        if !shown { s.queuedEarlier = id }
    }

    /// How far back a part is read first for the previous match (bytes; doubled while it holds none).
    static let backSpan = 64 * 1024

    /// The match after (before) `place` in the history view, when the part shown holds the place.
    /// Verifies that the neighbour's line text agrees with `expectedLine` when provided so a count
    /// discrepancy between `LineLayout` and `HistoryTerminalView` cannot cause cumulative drift.
    private func neighbour(in h: HistoryTerminalView, session: TerminalFindSession, regex: NSRegularExpression,
                           of place: HistoryTerminalView.Place, forward: Bool, expectedLine: String) -> BufferMatch? {
        guard let row = h.row(of: place) else { return nil }
        let found = cachedHistoryMatches(in: h, session: session, regex: regex)
        func at(_ x: BufferMatch) -> (Int, Int) { (x.row, x.segments.first?.columns.lowerBound ?? 0) }
        guard let candidate = (forward ? found.first { at($0) > (row, place.column) } : found.last { at($0) < (row, place.column) }) else {
            return nil
        }
        if !expectedLine.isEmpty {
            let t = h.getTerminal()
            let lineStart = BufferSearch.lineStart(in: t, row: candidate.row)
            let actual = Self.lineKey(BufferSearch.lineText(in: t, row: lineStart))
            if actual != Substring(expectedLine) {
                // Only reject if `expectedLine` actually appears in the requested direction within this chunk
                // (meaning the neighbour drifted onto a spurious/extra match).
                let want = Substring(expectedLine)
                let matching = found.filter { m in
                    let inDir = forward ? at(m) > (row, place.column) : at(m) < (row, place.column)
                    guard inDir else { return false }
                    let s = BufferSearch.lineStart(in: t, row: m.row)
                    return Self.lineKey(BufferSearch.lineText(in: t, row: s)) == want
                }
                if let exact = (forward ? matching.first : matching.last) {
                    return exact
                }
            }
        }
        return candidate
    }

    /// A match of the recording's found about where its piece starts (scroll-invariant `row`):
    /// by its line's text — counting matches from where the piece starts goes wrong where a
    /// program moved the cursor around (a progress line, a full-screen chat redrawn).
    private func pick(in h: HistoryTerminalView, session: TerminalFindSession, regex: NSRegularExpression,
                      target: TerminalFindSession.Earlier, sameLine: Int, nth: Int, from row: Int) -> BufferMatch? {
        let t = h.getTerminal()
        let found = cachedHistoryMatches(in: h, session: session, regex: regex)
        let want = Substring(target.line)
        var byLine: [(start: Int, matches: [BufferMatch])] = []
        for m in found {
            let first = BufferSearch.lineStart(in: t, row: m.row)
            if byLine.last?.start == first { byLine[byLine.count - 1].matches.append(m) } else { byLine.append((first, [m])) }
        }
        let lines = byLine.filter { Self.lineKey(BufferSearch.lineText(in: t, row: $0.start)) == want }
        let onLine = lines.filter { $0.start >= row }.dropFirst(max(sameLine, 0)).first ?? lines.last { $0.start < row } ?? lines.first
        if let onLine {
            return onLine.matches.indices.contains(target.occurrence) ? onLine.matches[target.occurrence] : onLine.matches.first
        }
        let after = found.filter { $0.row >= row }
        return after.indices.contains(nth) ? after[nth] : after.first ?? found.last
    }

    /// Selects match `m` of the recording's (its `index`) in the history view and shows it.
    private func showPick(_ m: BufferMatch, in h: HistoryTerminalView, index: Int) {
        let t = h.getTerminal()
        let trimmed = t.buffer.totalLinesTrimmed
        guard let first = m.segments.first, let last = m.segments.last else { return }
        if let s = findSession, s.earlier.indices.contains(index) {
            s.lastEarlierPick = (s.earlier[index].id, h.place(ofRow: m.row, column: first.columns.lowerBound))
            s.currentHistoryMatch = m
            // The mark on the scroller where the view shows it (O(1) update).
            if let share = historyShare(ofRow: m.row, in: h) { s.setEarlierShare(share, at: index) }
        }
        h.selection.setSelection(start: Position(col: first.columns.lowerBound, row: first.row - trimmed),
                                 end: Position(col: last.columns.upperBound, row: last.row - trimmed))
        h.selectionIsFindHighlight = true
        h.notePlaced()
        // Use `placeView(row:)` (`isPlacing = true`) so scrolling near a chunk edge or seam
        // never accidentally triggers `leaveIfLiveReached()` or `slide()`.
        if !Self.inSight(m.rows, top: t.buffer.yDisp + trimmed, rows: t.rows, coveredAtTop: findBarCoveredRows) {
            h.placeView(row: max(m.row - trimmed - t.rows / 3, 0))
        }
        // Where it is, as a match in memory shows it.
        h.flashRows((m.row - trimmed)...(m.rows.upperBound - trimmed))
        h.needsDisplay = true
        drawFind()
        h.findOverlay.announce(settingsFindStyle.jumpEffect)
        scrollerNeedsUpdate(fast: true)
    }

    /// A part of the recording finished loading: a match asked for meanwhile is shown now.
    func showQueuedEarlierMatch() {
        guard let s = findSession, let id = s.queuedEarlier else { return }
        s.queuedEarlier = nil
        if let i = s.earlierIndex(of: id) { showEarlierMatch(i) }
    }

    /// The text of the current match (for "Use Selection for Find" and copying).
    public var currentFindMatchText: String? {
        guard let s = findSession else { return nil }
        if isBrowsingHistory, let h = history, let m = s.currentHistoryMatch {
            let ht = h.getTerminal()
            return m.segments.map { seg in findCells(in: ht, row: seg.row, columns: seg.columns).map(\.1).joined() }.joined()
        }
        guard let c = s.current, s.matches.indices.contains(c) else { return nil }
        return s.matches[c].segments.map { seg in
            findCells(row: seg.row, columns: seg.columns).map(\.1).joined()
        }.joined()
    }

    // MARK: Internals

    /// Output or size changed: matches are found again a moment later (coalesced).
    func findBufferChanged() {
        // Off screen nothing is drawn: the find catches up when the tab is shown (`noteShown`).
        guard window != nil, let s = findSession, s.rescanWork == nil, !s.timedOut else { return }
        let delay = max(0.2, s.scanDuration * 5)
        let work = DispatchWorkItem { [weak self, weak s] in
            guard let self, let s, self.findSession === s else { return }
            s.rescanWork = nil
            let stepGen = s.stepGeneration
            let previous = s.current.flatMap { s.matches.indices.contains($0) ? s.matches[$0] : nil }
            self.scanFind {
                if s.currentEarlier != nil || s.pendingEarlier != nil {
                    s.current = nil         // the current match is in the recording
                } else if s.stepGeneration != stepGen {
                    // The user stepped while an async rescan was running: clamp `s.current` safely
                    // instead of snapping back to the stale `previous` match.
                    if let c = s.current, !s.matches.indices.contains(c) {
                        s.current = s.matches.isEmpty ? nil : min(c, s.matches.count - 1)
                    }
                } else if let previous, !s.matches.isEmpty {
                    // The same match if it is still there, otherwise the next one.
                    let i = FindOverlay.firstIndex(in: s.matches, atOrAfter: previous.row)
                    s.current = s.matches.firstIndex(of: previous) ?? (s.matches.indices.contains(i) ? i : s.matches.count - 1)
                } else {
                    s.current = s.matches.isEmpty ? nil : s.matches.count - 1
                }
                self.drawFind()
                self.reportFind()
                // Lines left memory meanwhile (into the recording): they are searched there too.
                self.searchRecordingForFind(restart: false)
            }
        }
        s.rescanWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Scrolled, resized or restyled: the overlay follows (both live terminal AND history view).
    func drawFind() {
        guard window != nil, let s = findSession, let layer else { return }
        // Above the history view and the scroller (their layers come after it otherwise).
        if s.overlay.root.superlayer !== layer || layer.sublayers?.last !== s.overlay.root { layer.addSublayer(s.overlay.root) }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let earlier = sessionScaleIndex == nil ? [] : s.earlierShares

        // The live terminal's own overlay draws ONLY scroller marks while browsing history
        // (never live memory boxes over the recording).
        var liveGeometry = findGeometry
        if isBrowsingHistory { liveGeometry.rows = 0 }
        s.overlay.update(matches: s.matches, current: s.current, geometry: liveGeometry, style: settingsFindStyle,
                         font: font, scale: scale, appearance: effectiveAppearance,
                         earlier: earlier, currentEarlier: s.currentEarlier,
                         text: { [unowned self] row, columns in self.findCells(row: row, columns: columns) })

        // History matches render on `HistoryTerminalView`'s own `findOverlay` layer so scrolling
        // through the recording keeps every match highlighted without leaking live memory boxes.
        if isBrowsingHistory, let h = history, let hLayer = h.layer, !h.loading, !h.feeding, let regex = s.regex {
            if h.findOverlay.root.superlayer !== hLayer || hLayer.sublayers?.last !== h.findOverlay.root {
                hLayer.addSublayer(h.findOverlay.root)
            }
            let ht = h.getTerminal()
            let hMatches = cachedHistoryMatches(in: h, session: s, regex: regex)
            var currentIdx: Int?
            if let cur = s.currentHistoryMatch {
                currentIdx = hMatches.firstIndex(of: cur)
            }
            if currentIdx == nil, h.selection.active, h.selectionIsFindHighlight {
                let trimmed = ht.buffer.totalLinesTrimmed
                let selRow = h.selection.start.row + trimmed
                let selCol = h.selection.start.col
                currentIdx = hMatches.firstIndex { $0.row == selRow && $0.column == selCol }
            }
            var hg = findGeometry
            hg.bounds = h.bounds
            hg.topRow = h.topInvariantRow
            hg.rows = ht.rows
            hg.scroller = nil
            h.findOverlay.update(
                matches: hMatches,
                current: currentIdx,
                geometry: hg,
                style: settingsFindStyle,
                font: font,
                scale: scale,
                appearance: effectiveAppearance,
                earlier: [],
                currentEarlier: nil,
                text: { [unowned self] row, columns in self.findCells(in: ht, row: row, columns: columns) }
            )
        } else {
            history?.findOverlay.remove()
        }
    }

    /// Finds the matches: only in the rows that may have changed since the last look (output
    /// arrives at the screen; what scrolled above it stays as it was), or `everything`.
    private func scanFind(everything: Bool = false, completion: @escaping () -> Void) {
        guard let s = findSession else { return }
        if s.memoryTask != nil { s.rescanAfterMemory = true; return }
        let start = ProcessInfo.processInfo.systemUptime
        let t = getTerminal()
        let trimmed = t.buffer.totalLinesTrimmed
        func recordScanBoundary() {
            s.scanDuration = ProcessInfo.processInfo.systemUptime - start
            var end = t.buffer.totalLinesTrimmed, hi = end + 4_000_000
            while end < hi {
                let mid = (end + hi) / 2
                if t.getScrollInvariantLine(row: mid) != nil { end = mid + 1 } else { hi = mid }
            }
            let curTrimmed = t.buffer.totalLinesTrimmed
            let top = max(end - t.rows, curTrimmed)
            s.changedFrom = s.regex == nil ? nil : top
            s.lineAboveChanged = top > curTrimmed ? t.getScrollInvariantLine(row: top - 1) : nil
            s.scannedColumns = t.cols
            s.scannedRows = t.rows
            s.scannedAlternate = t.isCurrentBufferAlternate
        }
        guard let regex = s.regex else {
            s.matches = []
            recordScanBoundary()
            completion()
            return
        }
        var from = trimmed
        var kept: [BufferMatch] = []
        // At the limit, the rows after the last match kept were never looked through: all again.
        if !everything, s.matches.count < TerminalFindSession.limit, let changed = s.changedFrom, changed > trimmed, s.scannedColumns == t.cols, s.scannedRows == t.rows,
           s.scannedAlternate == t.isCurrentBufferAlternate, let above = s.lineAboveChanged,
           t.getScrollInvariantLine(row: changed - 1) === above {
            s.lastScanWasPartial = true
            from = BufferSearch.lineStart(in: t, row: changed)
            kept = s.matches.filter { $0.row >= trimmed && $0.rows.upperBound < from }
        } else {
            s.lastScanWasPartial = false
        }
        let limit = TerminalFindSession.limit - kept.count
        // A wide terminal can contain substantial work in only a few hundred rows.
        let synchronousRows = max(640, min(4096, 48_000 / max(t.cols, 1)))
        if s.query.isRegex || t.getScrollInvariantLine(row: from + synchronousRows) != nil {
            let startTrimmed = trimmed
            let startCols = t.cols
            let startRows = t.rows
            let startAlt = t.isCurrentBufferAlternate
            let fastMatcher = s.matcher
            s.memoryTask = Task { @MainActor [weak self] in
                do {
                    let matches = try await BufferSearch.matchesAsync(in: t, regex: regex, limit: limit, from: from, matcher: fastMatcher)
                    try Task.checkCancellation()
                    guard let self, self.findSession === s else { return }
                    // If the buffer trimmed, resized, or switched screens while yielding across frames,
                    // the computed row indices are stale: discard and rescan cleanly.
                    if t.buffer.totalLinesTrimmed != startTrimmed || t.cols != startCols
                        || t.rows != startRows || t.isCurrentBufferAlternate != startAlt {
                        s.memoryTask = nil
                        s.changedFrom = nil
                        self.scanFind(everything: true, completion: completion)
                        return
                    }
                    s.matches = kept + matches
                } catch {
                    guard !Task.isCancelled else { return }
                    s.timedOut = true
                    s.matches = []
                }
                guard let self, self.findSession === s else { return }
                s.memoryTask = nil
                recordScanBoundary()
                if !s.lastScanWasPartial { s.fullScanDuration = s.scanDuration }
                completion()
                if let step = s.waitingStep, !s.matches.isEmpty || !s.earlier.isEmpty {
                    s.waitingStep = nil
                    self.findStep(forward: step)
                }
                if s.rescanAfterMemory { s.rescanAfterMemory = false; self.findBufferChanged() }
            }
            reportFind()
            return
        }
        s.matches = kept + BufferSearch.matches(in: t, regex: regex, limit: limit, from: from, matcher: s.matcher)
        recordScanBoundary()
        if !s.lastScanWasPartial { s.fullScanDuration = s.scanDuration }
        completion()
    }

    private func revealCurrentMatch(announce: Bool) {
        if let s = findSession, let c = s.current, s.matches.indices.contains(c) {
            let t = getTerminal()
            let rows = s.matches[c].rows
            let top = findGeometry.topRow
            // Only scroll when the match is not in sight: rows under the find bar do not count.
            if !Self.inSight(rows, top: top, rows: t.rows, coveredAtTop: findBarCoveredRows) {
                placeView(row: max(rows.lowerBound - t.buffer.totalLinesTrimmed - t.rows / 3, 0))
            }
        }
        drawFind()
        if announce { findSession?.overlay.announce(settingsFindStyle.jumpEffect) }
        reportFind()
    }

    /// Whether rows `rows` (scroll-invariant) are on screen and not under what covers its top (the
    /// find bar), nor on its last row.
    nonisolated static func inSight(_ rows: ClosedRange<Int>, top: Int, rows screen: Int, coveredAtTop: Int) -> Bool {
        let first = top + min(coveredAtTop, max(screen / 3, 0))
        let last = top + screen - (screen > 4 ? 2 : 1)
        return rows.lowerBound >= first && rows.upperBound <= last
    }

    /// Rows the floating find bar covers at the top of the terminal.
    var findBarCoveredRows: Int {
        guard findSession != nil, findBarHeight > 0 else { return 0 }
        let height = findGeometry.cell.height
        return height > 0 ? Int((findBarHeight / height).rounded(.up)) : 0
    }

    func reportFind() {
        var status = TerminalFindStatus()
        if let s = findSession {
            let e = s.earlier.count
            status.total = e + s.matches.count
            status.limited = s.matches.count >= TerminalFindSession.limit || e >= TerminalFindSession.limit
            status.invalidPattern = s.regex == nil && !s.query.term.isEmpty
            status.timedOut = s.timedOut
            status.searchingRecording = s.searchingEarlier || s.memoryTask != nil
            status.recordingProgress = s.searchingEarlier ? s.earlierProgress : nil
            status.recordingUnreadable = s.recordingUnreadable
            if let i = s.currentEarlier, s.earlier.indices.contains(i) {
                status.current = i + 1
                status.position = Double(s.earlier[i].share)
            } else if let c = s.current, s.matches.indices.contains(c) {
                status.current = e + c + 1
                status.position = min(max(findGeometry.share(row: s.matches[c].row), 0), 1)
            }
        }
        onFindStatus?(status)
    }

    var findGeometry: FindOverlay.Geometry {
        let t = getTerminal()
        let trimmed = t.buffer.totalLinesTrimmed
        let caret = caretFrame.size
        // The caret is a cell — but two cells wide over a wide character: then the width last seen
        // on a single cell is used (only while still consistent with the current font/column geometry).
        let roughWidth = bounds.width / CGFloat(max(t.cols, 1))
        if let cached = lastCellWidth, abs(cached - roughWidth) > roughWidth * 0.25 {
            lastCellWidth = nil
        }
        if caret.width > 0, caret.width < roughWidth * 1.5 { lastCellWidth = caret.width }
        let width = lastCellWidth ?? (caret.width > 0 && caret.width < roughWidth * 1.5 ? caret.width : roughWidth)
        let cell = CGSize(width: width, height: caret.height > 0 ? caret.height : bounds.height / CGFloat(max(t.rows, 1)))
        let scroller = historyScroller.isHidden ? nil : historyScroller.frame
        // The scroller stands for the whole session (memory is its last part), in lines, as its
        // knob does (`updateHistoryScroller`); without an index, for the rows in memory.
        var g = FindOverlay.Geometry(bounds: bounds, cell: cell, topRow: trimmed + t.getTopVisibleRow(), rows: t.rows,
                                     textWidth: scroller.map { $0.minX } ?? bounds.width,
                                     scroller: scroller, firstRow: trimmed, lineCount: unflushedBufferLineCount())
        g.visibleLines = historyScroller.visible
        if let index = sessionScaleIndex, !isAlternateScreen || isBrowsingHistory {
            let total = index.lines + 1
            let removed = removedSessionLinesForMarks
            g.lineBefore = Double(max(liveFirstLineForMarks - removed, 0))
            g.rowsPerLine = displayedRowsPerLine
            g.lineCount = max(total - removed, 1)
        }
        return g
    }

    /// The characters of a row's cells (start column, text), wide characters once.
    func findCells(row: Int, columns: Range<Int>) -> [(Int, String)] {
        findCells(in: getTerminal(), row: row, columns: columns)
    }

    func findCells(in t: Terminal, row: Int, columns: Range<Int>) -> [(Int, String)] {
        guard let line = t.getScrollInvariantLine(row: row) else { return [] }
        var out: [(Int, String)] = []
        for col in columns where col < line.count {
            let cell = line[col]
            if cell.width == 0 { continue }
            let ch = t.getCharacter(for: cell)
            out.append((col, ch == "\0" ? " " : String(ch)))
        }
        return out
    }
}
