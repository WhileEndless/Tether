import SwiftUI
import AppKit
import TetherCore
import TerminalUI
import RecordingKit

/// Weak reference box so SwiftUI `@State` in `TranscriptWindow` never forms strong retain cycles
/// with `NSWindow` or `ReadOnlyTerminalView` (which can hold up to 256 MB of scrollback).
@MainActor
private final class WeakBox<T: AnyObject> {
    weak var value: T?
    init(_ value: T? = nil) { self.value = value }
}

/// Routes Edit ▸ Find (⌘F / ⌘G / ⇧⌘G / ⌘E) to the key `TranscriptWindow` (read-only recordings).
@MainActor
enum TranscriptWindowFindBridge {
    private static var handlers: [ObjectIdentifier: (NSTextFinder.Action) -> Void] = [:]
    private static var closeObservers: [ObjectIdentifier: NSObjectProtocol] = [:]

    static func register(window: NSWindow, handler: @escaping (NSTextFinder.Action) -> Void) {
        let id = ObjectIdentifier(window)
        handlers[id] = handler
        if closeObservers[id] == nil {
            closeObservers[id] = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    handlers[id] = nil
                    if let obs = closeObservers.removeValue(forKey: id) {
                        NotificationCenter.default.removeObserver(obs)
                    }
                }
            }
        }
    }

    static func unregister(window: NSWindow) {
        let id = ObjectIdentifier(window)
        handlers[id] = nil
        if let obs = closeObservers.removeValue(forKey: id) {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    static func handle(_ action: NSTextFinder.Action, in window: NSWindow) -> Bool {
        guard let handler = handlers[ObjectIdentifier(window)] else { return false }
        handler(action)
        return true
    }
}

/// Which transcript to show: an archived session or any recording file, optionally scrolled to a line.
struct TranscriptRequest: Codable, Hashable {
    var archiveID: UUID?
    var path: String?
    /// Text of the line to reveal, and roughly where it is (0…1), for opening search results.
    var revealText: String?
    var revealFraction: Double = 0
    /// Optional search query opened from the Search window so the match is highlighted and steppable.
    var revealTerm: String? = nil
    var revealRegex: Bool = false
    var revealCaseSensitive: Bool = false
    var revealWholeWord: Bool = false
}

/// Read-only replay of a recorded session, with built-in Find (⌘F / ⌘G / ⇧⌘G).
struct TranscriptWindow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let request: TranscriptRequest
    @State private var data: Data?
    @State private var fraction: Double = 0
    /// Position of the loaded slice in the file (0 = start, 1 = end); only used for large files.
    @State private var position: Double = 1
    @State private var fileSize: Int64 = 0
    @State private var reloadToken = 0
    @State private var sliceBytes = 16 * 1024 * 1024
    private static let maxSliceBytes = 16 * 1024 * 1024

    // In-transcript Find state (weak boxes prevent NSWindow / ReadOnlyTerminalView retain cycles)
    @State private var windowBox = WeakBox<NSWindow>()
    @State private var terminalViewBox = WeakBox<ReadOnlyTerminalView>()
    @State private var showFind = false
    @State private var findQuery = TerminalFindQuery(term: "")
    @State private var findStatus = TerminalFindStatus()
    @FocusState private var findFocused: Bool

    private var window: NSWindow? { windowBox.value }
    private var terminalView: ReadOnlyTerminalView? { terminalViewBox.value }

    private var archived: ArchivedSession? {
        request.archiveID.flatMap { id in model.sessions.archive.first { $0.id == id } }
    }

    /// Current file of the recording (it may have been compressed since it was archived).
    private var path: String? {
        (request.path ?? archived?.recordingPath).flatMap { RecordingStore.resolve($0)?.path ?? $0 }
    }

    private var initialRevealQuery: TerminalFindQuery? {
        guard let term = request.revealTerm, !term.isEmpty else { return nil }
        return TerminalFindQuery(term: term, isRegex: request.revealRegex,
                                 caseSensitive: request.revealCaseSensitive, wholeWord: request.revealWholeWord)
    }

    var body: some View {
        VStack(spacing: 0) {
            if fileSize > Int64(sliceBytes) {
                sliceBar
            }
            transcriptContent
            bottomBar
        }
        .background(WindowAccessor { win in
            if let old = windowBox.value, old !== win { TranscriptWindowFindBridge.unregister(window: old) }
            windowBox.value = win
            TranscriptWindowFindBridge.register(window: win) { action in
                handleFindAction(action)
            }
        })
        .onAppear {
            if let initial = initialRevealQuery {
                findQuery = initial
                showFind = true
            }
        }
        .onDisappear {
            if let win = windowBox.value { TranscriptWindowFindBridge.unregister(window: win) }
            terminalViewBox.value?.onFindStatus = nil
            terminalViewBox.value = nil
            windowBox.value = nil
            data = nil
        }
        .onChange(of: findQuery) { _, q in
            guard showFind else { return }
            terminalView?.setFind(q)
        }
        .navigationTitle(archived?.title ?? "Recording")
        .navigationSubtitle("Read-only transcript")
        .task(id: reloadToken) {
            await loadSlice()
        }
    }

    private var sliceBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text.magnifyingglass").foregroundStyle(.secondary)
            Text("Large recording (\(fileSize.byteString)) — showing \(Int64(sliceBytes).byteString) around")
            Slider(value: $position, in: 0...1) { editing in if !editing { reloadToken += 1 } }
                .frame(maxWidth: 260)
            Text("\(Int(position * 100))%").monospacedDigit().frame(width: 40)
            Button("Earlier") { position = max(position - Double(sliceBytes) / Double(fileSize), 0); reloadToken += 1 }
            Button("Later") { position = min(position + Double(sliceBytes) / Double(fileSize), 1); reloadToken += 1 }
        }
        .font(.caption)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.bar)
    }

    private var activeRevealQuery: TerminalFindQuery? {
        if showFind && !findQuery.term.isEmpty { return findQuery }
        return reloadToken == 0 ? initialRevealQuery : nil
    }

    private var transcriptContent: some View {
        ZStack(alignment: .topTrailing) {
            if let data {
                TranscriptView(
                    data: data,
                    revealText: reloadToken == 0 ? request.revealText : nil,
                    revealFraction: fraction,
                    revealQuery: activeRevealQuery,
                    onViewReady: { view in
                        terminalViewBox.value?.onFindStatus = nil
                        terminalViewBox.value = view
                        view.onFindStatus = { findStatus = $0 }
                    }
                )
                .padding(.leading, 6)
                .id(reloadToken)
            } else if path == nil {
                EmptyStateView(symbol: "record.circle", title: "No Recording",
                               message: archived?.reason.hasPrefix("Opened") == true
                                   ? "Nothing was run in this session, so only its opening is kept."
                                   : "Recording was turned off for this session.")
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if showFind {
                transcriptFindBar
                    .padding(.top, 10)
                    .padding(.trailing, 24)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.18), value: showFind)
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "archivebox")
            if let item = archived {
                Text("\(item.startedAt.formatted(date: .abbreviated, time: .shortened)) – \(item.endedAt.formatted(date: .omitted, time: .shortened))")
                Text(item.reason).foregroundStyle(.secondary).lineLimit(1)
            } else if let path {
                Text((path as NSString).lastPathComponent).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                showFind = true
                findFocused = true
            } label: {
                Image(systemName: "magnifyingglass")
            }
            .buttonStyle(.borderless)
            .help("Find in transcript (⌘F)")
            if let path {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
            }
            if let item = archived {
                Button("New Session") {
                    let s = model.sessions.open(item.target)
                    openWindow(id: "workspace", value: s.id)
                }
                .prominentGlassButtonStyle()
            }
        }
        .font(.caption)
        .padding(10)
        .background(.bar)
    }

    private func loadSlice() async {
        guard let path else { return }
        let url = URL(fileURLWithPath: path)
        if reloadToken == 0 { position = request.revealText != nil ? request.revealFraction : 1 }
        let target = position, most = Self.maxSliceBytes
        let maxLines = ReadOnlyTerminalView.maxLines(cols: 80)
        let (size, d, local, used) = await Task.detached {
            let file = Int64((try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0)
            let size = RecordingParts.parts(of: url).reduce(file) { $0 + Int64($1.length) }
            var bytes = most
            var (d, local) = RecordingStore.slice(of: url, around: target, maxBytes: bytes)
            let lines = d.reduce(0) { $0 + ($1 == 0x0a ? 1 : 0) }
            if lines > maxLines {
                bytes = max(Int(Double(bytes) * Double(maxLines) / Double(lines) * 0.9), 256 * 1024)
                (d, local) = RecordingStore.slice(of: url, around: target, maxBytes: bytes)
            }
            return (size, d, local, bytes)
        }.value
        fileSize = size
        sliceBytes = used
        fraction = request.revealText != nil && reloadToken == 0 ? local : 0
        data = d
    }

    private var transcriptFindBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find", text: $findQuery.term)
                .textFieldStyle(.plain)
                .font(.callout.monospaced().weight(.medium))
                .frame(width: 180)
                .focused($findFocused)
                .onSubmit {
                    FindPasteboard.set(findQuery.term)
                    terminalView?.findStep(forward: !NSEvent.modifierFlags.contains(.shift))
                }
                .onExitCommand { closeFind() }
            HStack(spacing: 3) {
                toggleChip("Aa", help: "Match case", isOn: $findQuery.caseSensitive)
                toggleChip("W", help: "Whole words", isOn: $findQuery.wholeWord)
                toggleChip(".*", help: "Regular expression", isOn: $findQuery.isRegex)
            }
            if !findQuery.term.isEmpty {
                Text(findStatus.invalidPattern ? "Invalid pattern"
                     : findStatus.total == 0 ? "No matches"
                     : "\(findStatus.current) of \(findStatus.total)\(findStatus.limited ? "+" : "")")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(findStatus.invalidPattern ? .red : findStatus.total == 0 ? .orange : .secondary)
            }
            Divider().frame(height: 14)
            Button { terminalView?.findStep(forward: false) } label: { Image(systemName: "chevron.up") }
                .help("Previous match (⇧⌘G)")
                .disabled(findStatus.total == 0)
            Button { terminalView?.findStep(forward: true) } label: { Image(systemName: "chevron.down") }
                .help("Next match (⌘G)")
                .disabled(findStatus.total == 0)
            Button { closeFind() } label: { Image(systemName: "xmark") }
                .help("Close (esc)")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .glassBackground()
    }

    private func toggleChip(_ label: String, help: String, isOn: Binding<Bool>) -> some View {
        Button { isOn.wrappedValue.toggle() } label: {
            Text(label).font(.caption2.monospaced())
                .padding(.horizontal, 4)
                .foregroundStyle(isOn.wrappedValue ? Color.primary : Color.secondary.opacity(0.7))
                .background(Capsule().fill(Color.accentColor.opacity(isOn.wrappedValue ? 0.2 : 0)))
        }
        .help(help)
    }

    private func handleFindAction(_ action: NSTextFinder.Action) {
        let selected = terminalView?.getSelection().flatMap { $0.isEmpty || $0.contains("\n") ? nil : $0 }
        let previousQuery = findQuery
        let wasShowing = showFind
        switch action {
        case .nextMatch, .previousMatch:
            if showFind, !findQuery.term.isEmpty {
                terminalView?.findStep(forward: action == .nextMatch)
                return
            }
            guard let term = FindPasteboard.get(), !term.isEmpty else { NSSound.beep(); return }
            findQuery.term = term
            showFind = true
            if findQuery == previousQuery && !wasShowing { terminalView?.setFind(findQuery) }
        case .setSearchString:
            guard let selected else { NSSound.beep(); return }
            FindPasteboard.set(selected)
            findQuery.term = selected
            showFind = true
            if findQuery == previousQuery && !wasShowing { terminalView?.setFind(findQuery) }
        default:
            if let selected { findQuery.term = selected }
            else if findQuery.term.isEmpty { findQuery.term = FindPasteboard.get() ?? "" }
            showFind = true
            findFocused = true
            if !findQuery.term.isEmpty, findQuery == previousQuery && !wasShowing {
                terminalView?.setFind(findQuery)
            }
        }
    }

    private func closeFind() {
        showFind = false
        terminalView?.setFind(nil)
        if let terminalView { window?.makeFirstResponder(terminalView) }
    }
}
