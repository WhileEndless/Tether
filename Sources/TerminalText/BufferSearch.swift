import Foundation
import SwiftTerm

/// One match in a terminal buffer, as the cells it covers. A match on a wrapped line can run
/// over several rows: it has one segment per row.
public struct BufferMatch: Equatable, Sendable {
    public struct Segment: Equatable, Sendable {
        /// Scroll-invariant row (stays valid when old scrollback lines are trimmed).
        public var row: Int
        public var columns: Range<Int>
        public init(row: Int, columns: Range<Int>) {
            self.row = row
            self.columns = columns
        }
    }

    public var segments: [Segment]
    public init(segments: [Segment]) { self.segments = segments }

    /// First row of the match.
    public var row: Int { segments.first?.row ?? 0 }
    public var column: Int { segments.first?.columns.lowerBound ?? 0 }
    /// Every row the match touches.
    public var rows: ClosedRange<Int> { row...(segments.last?.row ?? row) }
}

/// Finds text in a terminal's scrollback and screen by cell position, so matches can be drawn
/// where the terminal shows them (wide characters take two cells, wrapped rows are joined into
/// the lines the program wrote before matching).
public enum BufferSearch {
    /// Precompiled matcher that uses zero-allocation UTF-8 / literal fast paths for plain-text
    /// queries (the vast majority of searches) and falls back to `NSRegularExpression` only for
    /// true regular expressions or whole-word boundary verification on lines that already match
    /// the literal precheck.
    public struct FastMatcher: Sendable {
        public let regex: NSRegularExpression
        public let isRegex: Bool
        public let caseSensitive: Bool
        public let wholeWord: Bool
        private let literal: String?
        /// Lowercased UTF-8 bytes when `!caseSensitive` and pure ASCII, or raw UTF-8 bytes when
        /// `caseSensitive`. Empty when regex-only or non-ASCII case-insensitive.
        private let needleBytes: [UInt8]
        /// True when `!caseSensitive` and `needleBytes` contains `k` or `s` (whose Unicode case
        /// foldings include non-ASCII `K` / `ſ`), requiring NSString fallback on non-ASCII lines.
        private let hasUnicodeFoldPartner: Bool

        public init(pattern: String, isRegex: Bool, caseSensitive: Bool, wholeWord: Bool, regex: NSRegularExpression) {
            self.regex = regex
            self.isRegex = isRegex
            self.caseSensitive = caseSensitive
            self.wholeWord = wholeWord
            if !isRegex && !pattern.isEmpty {
                self.literal = pattern
                if caseSensitive {
                    self.needleBytes = Array(pattern.utf8)
                    self.hasUnicodeFoldPartner = false
                } else if pattern.utf8.allSatisfy({ $0 < 0x80 }) {
                    let lower = pattern.utf8.map { ($0 >= 65 && $0 <= 90) ? ($0 | 32) : $0 }
                    self.needleBytes = lower
                    self.hasUnicodeFoldPartner = lower.contains(0x6b) || lower.contains(0x73) // 'k', 's'
                } else {
                    self.needleBytes = []
                    self.hasUnicodeFoldPartner = false
                }
            } else {
                self.literal = nil
                self.needleBytes = []
                self.hasUnicodeFoldPartner = false
            }
        }

        public init(regex: NSRegularExpression) {
            self.regex = regex
            self.isRegex = true
            self.caseSensitive = !regex.options.contains(.caseInsensitive)
            self.wholeWord = false
            self.literal = nil
            self.needleBytes = []
            self.hasUnicodeFoldPartner = false
        }

        /// True when `mayMatchUTF8` is an exact match (no whole-word check, no Unicode fold
        /// partner, non-empty literal bytes) so prefilters can return `true` without allocating a `String`.
        public var isExactUTF8Literal: Bool {
            !isRegex && !wholeWord && !needleBytes.isEmpty && !hasUnicodeFoldPartner
        }

        /// Fast check on raw UTF-8 bytes without allocating a `String`. Returns `true` if a match
        /// is possible (exact for ASCII/case-sensitive literals; conservative when non-ASCII
        /// case-folding or regex is required).
        public func mayMatchUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
            guard !needleBytes.isEmpty else { return true }
            let nLen = needleBytes.count
            let hLen = bytes.count
            guard hLen >= nLen else { return false }
            if hasUnicodeFoldPartner {
                // If haystack contains any non-ASCII byte, let the full matcher check `K` / `ſ`.
                for i in 0..<hLen where bytes[i] >= 0x80 { return true }
            }
            return Self.findFirst(needle: needleBytes, in: bytes, from: 0, caseSensitive: caseSensitive) != nil
        }

        /// Exact UTF-16 `NSRange` matches in `text`. Plain-text queries bypass ICU regex and
        /// `.reportProgress` / clock syscalls completely.
        public func ranges(in text: String, limit: Int = .max, includingEmpty: Bool = true,
                           deadline: ContinuousClock.Instant? = nil) throws -> [NSRange] {
            guard limit > 0 else { return [] }
            if let literal {
                if !needleBytes.isEmpty {
                    let utf8Result = text.utf8.withContiguousStorageIfAvailable { buf -> [NSRange]? in
                        if !caseSensitive && hasUnicodeFoldPartner {
                            for i in 0..<buf.count where buf[i] >= 0x80 { return nil }
                        }
                        if wholeWord {
                            // Ultra-fast rejection when the literal doesn't even appear in the line.
                            guard Self.findFirst(needle: needleBytes, in: buf, from: 0, caseSensitive: caseSensitive) != nil else {
                                return []
                            }
                            return nil // fall through to regex for exact `\b` word boundaries
                        }
                        return Self.findAllUTF16Ranges(needle: needleBytes, in: buf, caseSensitive: caseSensitive, limit: limit)
                    }
                    if let inner = utf8Result, let ranges = inner { return ranges }
                }
                if !wholeWord {
                    // Use regex for non-ASCII case-insensitive / fold-partner lines so canonical
                    // equivalence never diverges from ICU `NSRegularExpression`.
                    if !caseSensitive {
                        return try BufferSearch.ranges(in: text, regex: regex, limit: limit,
                                                       includingEmpty: includingEmpty, deadline: deadline)
                    }
                    return Self.findAllLiteralNSString(literal, in: text, caseSensitive: true, limit: limit)
                }
                // Non-ASCII whole-word literal: quick `.literal` precheck before ICU regex (only safe for case-sensitive).
                if caseSensitive {
                    let ns = text as NSString
                    guard ns.range(of: literal, options: [.literal]).location != NSNotFound else { return [] }
                }
                return try BufferSearch.ranges(in: text, regex: regex, limit: limit,
                                               includingEmpty: includingEmpty, deadline: deadline)
            }
            return try BufferSearch.ranges(in: text, regex: regex, limit: limit,
                                           includingEmpty: includingEmpty, deadline: deadline)
        }

        /// Finds UTF-16 ranges directly from a UTF-8 buffer when possible (avoids allocating a
        /// Swift `String` for non-matching lines during terminal buffer scans).
        /// Returns `nil` when the caller must decode `String` and call `ranges(in:)`.
        func fastRanges(inUTF8 buf: UnsafeBufferPointer<UInt8>, limit: Int) -> [NSRange]? {
            guard limit > 0 else { return [] }
            guard !needleBytes.isEmpty else { return nil }
            if !caseSensitive && hasUnicodeFoldPartner {
                for i in 0..<buf.count where buf[i] >= 0x80 { return nil }
            }
            if wholeWord {
                return Self.findFirst(needle: needleBytes, in: buf, from: 0, caseSensitive: caseSensitive) == nil ? [] : nil
            }
            return Self.findAllUTF16Ranges(needle: needleBytes, in: buf, caseSensitive: caseSensitive, limit: limit)
        }

        @inline(__always)
        private static func foldASCII(_ b: UInt8) -> UInt8 {
            (b >= 65 && b <= 90) ? (b | 32) : b
        }

        private static func findFirst(needle: [UInt8], in hay: UnsafeBufferPointer<UInt8>,
                                      from start: Int, caseSensitive: Bool) -> Int? {
            let nLen = needle.count
            let hLen = hay.count
            guard nLen > 0, start + nLen <= hLen else { return nil }
            let last = hLen - nLen
            let first = needle[0]
            if caseSensitive {
                var i = start
                while i <= last {
                    if hay[i] == first {
                        var j = 1
                        while j < nLen && hay[i + j] == needle[j] { j += 1 }
                        if j == nLen { return i }
                    }
                    i += 1
                }
            } else {
                var i = start
                while i <= last {
                    if foldASCII(hay[i]) == first {
                        var j = 1
                        while j < nLen && foldASCII(hay[i + j]) == needle[j] { j += 1 }
                        if j == nLen { return i }
                    }
                    i += 1
                }
            }
            return nil
        }

        private static func findAllUTF16Ranges(needle: [UInt8], in hay: UnsafeBufferPointer<UInt8>,
                                               caseSensitive: Bool, limit: Int) -> [NSRange] {
            guard let firstHit = findFirst(needle: needle, in: hay, from: 0, caseSensitive: caseSensitive) else {
                return []
            }
            let nLen = needle.count
            let hLen = hay.count
            // Check once if the haystack is pure ASCII (UTF-8 offset == UTF-16 offset).
            var isASCII = true
            for i in 0..<hLen where hay[i] >= 0x80 { isASCII = false; break }
            var out: [NSRange] = []
            if isASCII {
                var pos = firstHit
                while true {
                    out.append(NSRange(location: pos, length: nLen))
                    if out.count >= limit { break }
                    guard let next = findFirst(needle: needle, in: hay, from: pos + nLen, caseSensitive: caseSensitive) else { break }
                    pos = next
                }
                return out
            }
            // Non-ASCII line: track running UTF-16 offset across byte positions without Foundation bridging.
            var byteCursor = 0
            var utf16Cursor = 0
            func utf16Offset(at targetByte: Int) -> Int {
                while byteCursor < targetByte {
                    let b = hay[byteCursor]
                    if b < 0x80 {
                        utf16Cursor += 1
                    } else if b >= 0xF0 {
                        utf16Cursor += 2
                    } else if b >= 0xC0 {
                        utf16Cursor += 1
                    }
                    byteCursor += 1
                }
                return utf16Cursor
            }
            var pos = firstHit
            while true {
                let lo = utf16Offset(at: pos)
                let hi = utf16Offset(at: pos + nLen)
                out.append(NSRange(location: lo, length: hi - lo))
                if out.count >= limit { break }
                guard let next = findFirst(needle: needle, in: hay, from: pos + nLen, caseSensitive: caseSensitive) else { break }
                pos = next
            }
            return out
        }

        private static func findAllLiteralNSString(_ literal: String, in text: String,
                                                   caseSensitive: Bool, limit: Int) -> [NSRange] {
            let ns = text as NSString
            let len = ns.length
            guard len > 0, limit > 0 else { return [] }
            let opts: NSString.CompareOptions = caseSensitive ? [.literal] : [.caseInsensitive, .literal]
            var out: [NSRange] = []
            var loc = 0
            while loc < len && out.count < limit {
                let r = ns.range(of: literal, options: opts, range: NSRange(location: loc, length: len - loc))
                guard r.location != NSNotFound, r.length > 0 else { break }
                out.append(r)
                loc = NSMaxRange(r)
            }
            return out
        }
    }

    /// Builds the matcher for a pattern (the same rules as the search window).
    public static func regex(_ pattern: String, isRegex: Bool, caseSensitive: Bool, wholeWord: Bool) throws -> NSRegularExpression {
        var p = isRegex ? pattern : NSRegularExpression.escapedPattern(for: pattern)
        if wholeWord { p = "\\b(?:\(p))\\b" }
        var options: NSRegularExpression.Options = []
        if !caseSensitive { options.insert(.caseInsensitive) }
        return try NSRegularExpression(pattern: p, options: options)
    }

    /// Builds a `FastMatcher` for a pattern (identical semantics to `regex(...)`, with fast paths
    /// for plain-text queries).
    public static func matcher(_ pattern: String, isRegex: Bool, caseSensitive: Bool, wholeWord: Bool) throws -> FastMatcher {
        let re = try regex(pattern, isRegex: isRegex, caseSensitive: caseSensitive, wholeWord: wholeWord)
        return FastMatcher(pattern: pattern, isRegex: isRegex, caseSensitive: caseSensitive, wholeWord: wholeWord, regex: re)
    }

    /// Appends a single row's characters (0..<end) into a reusable UTF-8 byte buffer, avoiding
    /// per-character `String.append(Character)` grapheme checks for ASCII cells.
    @inline(__always)
    private static func appendRowUTF8(_ line: BufferLine, end: Int, terminal: Terminal, into utf8: inout [UInt8]) {
        for col in 0..<end {
            let cell = line[col]
            if cell.width == 0 { continue }        // second half of a wide character
            let ch = cell.isSimpleRune ? cell.getCharacter() : terminal.getCharacter(for: cell)
            if let ascii = ch.asciiValue {
                utf8.append(ascii == 0 ? 0x20 : ascii)
            } else {
                utf8.append(contentsOf: ch.utf8)
            }
        }
    }

    @inline(__always)
    private static func trimmedRowEnd(_ line: BufferLine, cols: Int, isWrappedNext: Bool, terminal: Terminal) -> Int {
        var end = min(line.count, cols)
        if !isWrappedNext {
            end = min(end, line.getTrimmedLength())
            while end > 0 {
                let cell = line[end - 1]
                let ch = cell.isSimpleRune ? cell.getCharacter() : terminal.getCharacter(for: cell)
                if ch != " " && ch != "\0" { break }
                end -= 1
            }
        }
        return end
    }

    /// All matches in the terminal's current buffer, top to bottom, at most `limit`. `from`: only
    /// lines from the one holding that scroll-invariant row on (the rows before did not change
    /// since the last look, see `TerminalFindSession`).
    ///
    /// Cell coordinate maps and `String`s are constructed lazily only for lines that actually
    /// contain a match, avoiding millions of per-character allocations on large scrollbacks.
    public static func matches(in terminal: Terminal, regex: NSRegularExpression, limit: Int = 10_000,
                               from: Int? = nil, matcher: FastMatcher? = nil,
                               onTimeout: (() -> Void)? = nil) -> [BufferMatch] {
        var results: [BufferMatch] = []
        guard limit > 0 else { return results }
        let fast = matcher
        var utf8: [UInt8] = []
        utf8.reserveCapacity(max(terminal.cols, 128))
        var lineRows: [(row: Int, line: BufferLine, end: Int)] = []
        let cols = terminal.cols

        let deadline = onTimeout.map { _ in ContinuousClock.now + .milliseconds(50) }
        var expired = false
        var checkedLines = 0
        func flush() {
            defer {
                utf8.removeAll(keepingCapacity: true)
                lineRows.removeAll(keepingCapacity: true)
            }
            guard !expired, !utf8.isEmpty, results.count < limit else { return }
            let remaining = limit - results.count
            let matchedRanges: [NSRange]
            if let fast, let direct = utf8.withUnsafeBufferPointer({ fast.fastRanges(inUTF8: $0, limit: remaining) }) {
                if direct.isEmpty { return }
                matchedRanges = direct
            } else {
                let text = String(decoding: utf8, as: UTF8.self)
                if let fast {
                    do {
                        if let deadline {
                            checkedLines += 1
                            if checkedLines & 63 == 0, ContinuousClock.now >= deadline { throw SearchTimeout() }
                        }
                        matchedRanges = try fast.ranges(in: text, limit: remaining, includingEmpty: false, deadline: deadline)
                    } catch {
                        expired = true
                        results.removeAll()
                        onTimeout?()
                        return
                    }
                } else if let deadline {
                    do {
                        checkedLines += 1
                        if checkedLines & 31 == 0, ContinuousClock.now >= deadline { throw SearchTimeout() }
                        matchedRanges = try ranges(in: text, regex: regex, limit: remaining,
                                                   includingEmpty: false, deadline: deadline)
                    } catch {
                        expired = true
                        results.removeAll()
                        onTimeout?()
                        return
                    }
                } else {
                    let ns = text as NSString
                    let found = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
                    guard !found.isEmpty else { return }
                    matchedRanges = found.compactMap { $0.range.length > 0 ? $0.range : nil }
                }
            }
            guard !matchedRanges.isEmpty else { return }
            let cells = buildCells(for: lineRows, in: terminal)
            for range in matchedRanges {
                let upper = min(NSMaxRange(range), cells.count)
                guard range.location < upper else { continue }
                results.append(match(cells[range.location..<upper]))
                if results.count >= limit { return }
            }
        }

        var row = lineStart(in: terminal, row: max(from ?? 0, terminal.buffer.totalLinesTrimmed))
        var line = terminal.getScrollInvariantLine(row: row)
        while let current = line {
            if !current.isWrapped { flush() }
            if expired || results.count >= limit { break }
            let next = terminal.getScrollInvariantLine(row: row + 1)
            let end = trimmedRowEnd(current, cols: cols, isWrappedNext: next?.isWrapped == true, terminal: terminal)
            appendRowUTF8(current, end: end, terminal: terminal, into: &utf8)
            lineRows.append((row, current, end))
            row += 1
            line = next
        }
        flush()
        return results
    }

    private static func buildCells(for lineRows: [(row: Int, line: BufferLine, end: Int)],
                                   in terminal: Terminal) -> [(row: Int, columns: Range<Int>)] {
        var cells: [(row: Int, columns: Range<Int>)] = []
        let estimated = lineRows.reduce(0) { $0 + $1.end }
        cells.reserveCapacity(estimated)
        for (r, line, end) in lineRows {
            for col in 0..<end {
                let cell = line[col]
                if cell.width == 0 { continue }
                var ch = cell.isSimpleRune ? cell.getCharacter() : terminal.getCharacter(for: cell)
                if ch == "\0" { ch = " " }
                let span = col..<(col + max(Int(cell.width), 1))
                for _ in 0..<ch.utf16.count { cells.append((r, span)) }
            }
        }
        return cells
    }

    /// Maps a UTF-16 `NSRange` within a single physical row's right-trimmed text to its exact
    /// terminal cell column range (correctly accounting for wide characters and combining sequences).
    public static func cellRange(in terminal: Terminal, invariantRow: Int, utf16Range: NSRange) -> Range<Int>? {
        guard utf16Range.length > 0, let line = terminal.getScrollInvariantLine(row: invariantRow) else { return nil }
        let end = min(line.count, terminal.cols)
        let cells = buildCells(for: [(invariantRow, line, end)], in: terminal)
        let lo = utf16Range.location
        let hi = NSMaxRange(utf16Range)
        guard lo >= 0, lo < cells.count else { return nil }
        let clampedHi = min(hi, cells.count)
        guard lo < clampedHi else { return nil }
        let startCol = cells[lo].columns.lowerBound
        var endCol = cells[lo].columns.upperBound
        for idx in (lo + 1)..<clampedHi {
            endCol = max(endCol, cells[idx].columns.upperBound)
        }
        return startCol..<endCol
    }

    /// Frozen text lines sent to the serial matching worker (cell coordinates are only built
    /// on the main actor for the rare lines that actually match).
    private struct TextBatchItem: Sendable {
        var lineIndex: Int
        var text: String
        var precomputedRanges: [NSRange]? = nil
    }

    private struct TextMatchResult: Sendable {
        var lineIndex: Int
        var ranges: [NSRange]
    }

    public struct SearchTimeout: LocalizedError {
        public var errorDescription: String? { "Search took too long on one line. Try a simpler expression." }
    }

    /// Foundation calls back during backtracking even when no match has been found yet.
    public static func ranges(in text: String, regex: NSRegularExpression, limit: Int = .max,
                              includingEmpty: Bool = true, deadline: ContinuousClock.Instant? = nil) throws -> [NSRange] {
        try Task.checkCancellation()
        let until = deadline ?? (ContinuousClock.now + .milliseconds(50))
        var expired = false
        var ranges: [NSRange] = []
        regex.enumerateMatches(in: text, options: .reportProgress,
                               range: NSRange(location: 0, length: text.utf16.count)) { match, _, stop in
            if Task.isCancelled || ContinuousClock.now >= until {
                expired = true
                stop.pointee = true
            } else if let match, includingEmpty || match.range.length > 0 {
                ranges.append(match.range)
                if ranges.count >= limit { stop.pointee = true }
            }
        }
        try Task.checkCancellation()
        if expired { throw SearchTimeout() }
        return ranges
    }

    private actor Matcher {
        static let shared = Matcher()
        func scan(_ items: [TextBatchItem], regex: NSRegularExpression, matcher: FastMatcher?, limit: Int) throws -> [TextMatchResult] {
            var found: [TextMatchResult] = []
            var count = 0
            for (idx, item) in items.enumerated() where !item.text.isEmpty || item.precomputedRanges != nil {
                if idx & 63 == 0 { try Task.checkCancellation() }
                let remaining = limit - count
                guard remaining > 0 else { break }
                let ranges: [NSRange]
                if let pre = item.precomputedRanges {
                    ranges = pre.count > remaining ? Array(pre.prefix(remaining)) : pre
                } else if let matcher {
                    ranges = try matcher.ranges(in: item.text, limit: remaining, includingEmpty: false)
                } else {
                    ranges = try BufferSearch.ranges(in: item.text, regex: regex, limit: remaining,
                                                     includingEmpty: false)
                }
                if !ranges.isEmpty {
                    found.append(TextMatchResult(lineIndex: item.lineIndex, ranges: ranges))
                    count += ranges.count
                }
                if count >= limit { break }
            }
            return found
        }
    }

    @MainActor public static func matchesAsync(in terminal: Terminal, regex: NSRegularExpression, limit: Int,
                                                from: Int, matcher: FastMatcher? = nil) async throws -> [BufferMatch] {
        guard limit > 0 else { return [] }
        let base = lineStart(in: terminal, row: max(from, terminal.buffer.totalLinesTrimmed))
        let cols = terminal.cols
        var found: [BufferMatch] = []
        var batch: [TextBatchItem] = []
        var batchRows: [[(row: Int, line: BufferLine, end: Int)]] = []
        var utf8: [UInt8] = []
        utf8.reserveCapacity(max(cols, 128))
        var currentRows: [(row: Int, line: BufferLine, end: Int)] = []
        var began = ContinuousClock.now
        var rowsVisited = 0

        func commitCurrentLine() {
            defer {
                utf8.removeAll(keepingCapacity: true)
                currentRows.removeAll(keepingCapacity: true)
            }
            guard !utf8.isEmpty, found.count < limit else { return }
            let remaining = limit - found.count
            // Ultra-fast zero-String, zero-actor-hop path for plain literal queries.
            // Preserve strict top-to-bottom row ordering: only append directly to `found` when
            // `batch` is empty; otherwise queue the precomputed ranges in `batch` so `FindOverlay`
            // binary search and `limit` truncation never observe out-of-order rows.
            if let matcher, let direct = utf8.withUnsafeBufferPointer({ matcher.fastRanges(inUTF8: $0, limit: remaining) }) {
                if direct.isEmpty { return }
                if batch.isEmpty {
                    let cells = buildCells(for: currentRows, in: terminal)
                    for range in direct {
                        let upper = min(NSMaxRange(range), cells.count)
                        guard range.location < upper else { continue }
                        found.append(BufferSearch.match(cells[range.location..<upper]))
                        if found.count >= limit { return }
                    }
                } else {
                    let idx = batchRows.count
                    let clonedRows = currentRows.map { (row: $0.row, line: BufferLine(from: $0.line), end: $0.end) }
                    batchRows.append(clonedRows)
                    batch.append(TextBatchItem(lineIndex: idx, text: "", precomputedRanges: direct))
                }
                return
            }
            let idx = batchRows.count
            // Clone BufferLine only for lines going off-actor so we never clone 10,000 lines upfront.
            let clonedRows = currentRows.map { (row: $0.row, line: BufferLine(from: $0.line), end: $0.end) }
            batchRows.append(clonedRows)
            batch.append(TextBatchItem(lineIndex: idx, text: String(decoding: utf8, as: UTF8.self)))
        }

        func drainBatch() async throws {
            guard !batch.isEmpty else { return }
            let results = try await Matcher.shared.scan(batch, regex: regex, matcher: matcher, limit: limit - found.count)
            try Task.checkCancellation()
            for r in results {
                let cells = buildCells(for: batchRows[r.lineIndex], in: terminal)
                for range in r.ranges {
                    let upper = min(NSMaxRange(range), cells.count)
                    guard range.location < upper else { continue }
                    found.append(BufferSearch.match(cells[range.location..<upper]))
                    if found.count >= limit { return }
                }
            }
            batch.removeAll(keepingCapacity: true)
            batchRows.removeAll(keepingCapacity: true)
        }

        var rowIndex = base
        var currentLine = terminal.getScrollInvariantLine(row: rowIndex)
        while let row = currentLine {
            if !row.isWrapped {
                commitCurrentLine()
                if found.count >= limit { return found }
                // Yield only at logical-line boundaries (when `currentRows` is empty) and check
                // wall time only every 64 rows to avoid thousands of clock syscalls on MainActor.
                if batch.count >= 512 || (rowsVisited >= 64 && began.duration(to: .now) >= .milliseconds(3)) {
                    rowsVisited = 0
                    try Task.checkCancellation()
                    try await drainBatch()
                    if found.count >= limit { return found }
                    await Task.yield()
                    began = .now
                    currentLine = terminal.getScrollInvariantLine(row: rowIndex)
                    continue
                }
            }
            let nextLine = terminal.getScrollInvariantLine(row: rowIndex + 1)
            let end = trimmedRowEnd(row, cols: cols, isWrappedNext: nextLine?.isWrapped == true, terminal: terminal)
            appendRowUTF8(row, end: end, terminal: terminal, into: &utf8)
            currentRows.append((rowIndex, row, end))
            rowIndex += 1
            rowsVisited += 1
            currentLine = nextLine
        }
        commitCurrentLine()
        try await drainBatch()
        return found
    }

    /// The text of the line (wrapped rows joined) that starts at `row`, as `matches` reads it.
    public static func lineText(in terminal: Terminal, row: Int) -> String {
        var text = ""
        var r = row
        while let line = terminal.getScrollInvariantLine(row: r), r == row || line.isWrapped {
            for col in 0..<min(line.count, terminal.cols) where line[col].width != 0 {
                let ch = terminal.getCharacter(for: line[col])
                text.append(ch == "\0" ? " " : ch)
            }
            r += 1
        }
        return text
    }

    /// The first row of the line (as the program wrote it, before wrapping) holding `row`.
    public static func lineStart(in terminal: Terminal, row: Int) -> Int {
        var r = row
        let first = terminal.buffer.totalLinesTrimmed
        while r > first, terminal.getScrollInvariantLine(row: r)?.isWrapped == true { r -= 1 }
        return r
    }

    private static func match(_ cells: ArraySlice<(row: Int, columns: Range<Int>)>) -> BufferMatch {
        var segments: [BufferMatch.Segment] = []
        for c in cells {
            if let last = segments.last, last.row == c.row {
                segments[segments.count - 1].columns = last.columns.lowerBound..<max(last.columns.upperBound, c.columns.upperBound)
            } else {
                segments.append(.init(row: c.row, columns: c.columns))
            }
        }
        return BufferMatch(segments: segments)
    }
}
