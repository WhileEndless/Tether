import Foundation

/// Pure matching helpers for revealing newly dropped, pasted, or uploaded files in a file browser.
public enum FileBrowserReveal {
    public struct Match: Equatable, Sendable {
        public var selectedIDs: Set<RemoteFile.ID>
        public var firstID: RemoteFile.ID
        public var firstIndex: Int
        public var indexRange: ClosedRange<Int>

        public init(selectedIDs: Set<RemoteFile.ID>, firstID: RemoteFile.ID, firstIndex: Int, indexRange: ClosedRange<Int>) {
            self.selectedIDs = selectedIDs
            self.firstID = firstID
            self.firstIndex = firstIndex
            self.indexRange = indexRange
        }
    }

    /// Extracts the actual destination file names of completed transfer items, falling back to
    /// `fallbackNames` if an item recorded no explicit entry list.
    @MainActor
    public static func arrivedNames(from items: [TransferItem], fallback fallbackNames: [String]) -> [String] {
        let completed = items.filter { $0.state == .completed }
        guard !completed.isEmpty else { return [] }
        var result: [String] = []
        var seen = Set<String>()
        for item in completed {
            let names: [String]
            if !item.entries.isEmpty {
                names = item.entries.map { ($0.to as NSString).lastPathComponent }
            } else {
                names = [item.remoteName ?? item.localURL.lastPathComponent]
            }
            for name in names where !name.isEmpty && seen.insert(name).inserted {
                result.append(name)
            }
        }
        if result.isEmpty && completed.count == items.count {
            return fallbackNames
        }
        return result
    }

    /// Finds matching rows in `visibleFiles`, returning the set of IDs to select and the row index
    /// range to scroll into view. When `parentFolder` is given, only direct children of that folder
    /// match (so a same-named file inside an expanded subfolder never steals the reveal).
    public static func match(names: Set<String>, in visibleFiles: [RemoteFile], parentFolder: String? = nil) -> Match? {
        guard !names.isEmpty else { return nil }
        let normalizedParent: String? = parentFolder.map { p in
            p.count > 1 && p.hasSuffix("/") ? String(p.dropLast()) : p
        }
        var selectedIDs = Set<RemoteFile.ID>()
        var firstID: RemoteFile.ID?
        var firstIndex: Int?
        var lastIndex: Int?
        for (index, file) in visibleFiles.enumerated() where names.contains(file.name) {
            if let normalizedParent {
                let rawParent = (file.path as NSString).deletingLastPathComponent
                let fileParent = rawParent.count > 1 && rawParent.hasSuffix("/") ? String(rawParent.dropLast()) : rawParent
                guard fileParent == normalizedParent else { continue }
            }
            selectedIDs.insert(file.id)
            if firstID == nil {
                firstID = file.id
                firstIndex = index
            }
            lastIndex = index
        }
        guard let firstID, let firstIndex, let lastIndex else { return nil }
        return Match(selectedIDs: selectedIDs, firstID: firstID, firstIndex: firstIndex, indexRange: firstIndex...lastIndex)
    }
}
