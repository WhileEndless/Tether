import AppKit
import SwiftUI
import UniformTypeIdentifiers
import TetherCore

/// Preview and import SFTP bookmarks from Cyberduck into the current SSH config.
/// Only host settings are imported: passwords, passphrases and key contents are never read.
struct CyberduckImportView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var rows: [ImportRow] = []
    @State private var failures: [String] = []
    @State private var sourceDescription = ""
    @State private var destinationID = ""
    @State private var loading = true
    @State private var didLoad = false
    @State private var error: String?
    @State private var importedCount = 0
    @State private var showSuccess = false
    @State private var showFailures = true

    private struct ImportRow: Identifiable {
        let id = UUID()
        let bookmark: CyberduckBookmark
        var alias: String
        var selected: Bool
        let identityFile: String?
        let warnings: [String]
        let blockedReason: String?
        let possibleDuplicate: Bool
        let aliasWasTaken: Bool
    }

    private struct LoadedBookmarks: Sendable {
        let source: String
        let result: CyberduckReadResult
    }

    private enum RowIssue {
        case ready
        case warning(String)
        case blocked(String)

        var isBlocked: Bool {
            if case .blocked = self { return true }
            return false
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if loading {
                ProgressView("Reading Cyberduck bookmarks…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows.isEmpty {
                emptyState
            } else {
                table
            }
            if !failures.isEmpty {
                Divider()
                failureList
            }
            Divider()
            footer
        }
        .frame(width: 980, height: 620)
        .task {
            guard !didLoad else { return }
            didLoad = true
            destinationID = model.settings.resolvedDefaultNewHostSourceID
            await loadDefault()
        }
        .alert("Import Complete", isPresented: $showSuccess) {
            Button("OK") { dismiss() }
        } message: {
            Text(importedCount == 1
                 ? "1 host was added to the SSH config. Passwords and passphrases were not imported."
                 : "\(importedCount) hosts were added to the SSH config. Passwords and passphrases were not imported.")
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Import from Cyberduck").font(.title3.weight(.semibold))
                Text(sourceDescription.isEmpty
                     ? "Choose exported .duck files or Cyberduck’s Bookmarks folder."
                     : sourceDescription)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button("Reload Cyberduck") { Task { await loadDefault() } }
                .disabled(loading)
            Button("Choose Files…") { chooseFiles() }
                .disabled(loading)
            Button("Choose Folder…") { chooseFolder() }
                .disabled(loading)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No Cyberduck bookmarks found", systemImage: "square.and.arrow.down")
        } description: {
            Text("Choose exported .duck files or Cyberduck’s Bookmarks folder. Only SFTP bookmarks can be imported; Tether never changes Cyberduck’s files.")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var table: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Color.clear.frame(width: 20)
                Text("Alias").frame(width: 145, alignment: .leading)
                Text("Bookmark").frame(width: 145, alignment: .leading)
                Text("Protocol").frame(width: 54, alignment: .leading)
                Text("Server").frame(width: 175, alignment: .leading)
                Text("Key").frame(width: 135, alignment: .leading)
                Text("Status").frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 12).padding(.vertical, 7)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach($rows) { $row in
                        rowView($row)
                        Divider()
                    }
                }
            }
        }
    }

    private func rowView(_ row: Binding<ImportRow>) -> some View {
        let value = row.wrappedValue
        let issue = issue(for: value)
        return HStack(alignment: .top, spacing: 8) {
            Toggle("Import \(value.alias)", isOn: row.selected)
                .labelsHidden()
                .toggleStyle(.checkbox)
                .disabled(value.blockedReason != nil)
                .frame(width: 20)
            TextField("Alias", text: row.alias)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 145)
                .disabled(value.blockedReason != nil)
            VStack(alignment: .leading, spacing: 2) {
                Text(value.bookmark.nickname.isEmpty ? value.bookmark.hostname : value.bookmark.nickname)
                    .lineLimit(1)
                Text(value.bookmark.sourceFile)
                    .font(.caption2).foregroundStyle(.tertiary)
                    .lineLimit(1).truncationMode(.middle)
                    .help(value.bookmark.sourceFile)
            }
            .frame(width: 145, alignment: .leading)
            Text(value.bookmark.isSFTP ? "SFTP" : value.bookmark.protocolName.uppercased())
                .font(.caption.monospaced())
                .frame(width: 54, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(value.bookmark.hostname.isEmpty ? "—" : value.bookmark.hostname)
                    .lineLimit(1)
                Text(userPortText(value.bookmark))
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: 175, alignment: .leading)
            Text(value.identityFile ?? "SSH agent / default keys")
                .font(.caption)
                .lineLimit(2)
                .truncationMode(.middle)
                .help(value.identityFile ?? "No SSH key file from Cyberduck; ssh uses your agent and default keys.")
                .frame(width: 135, alignment: .leading)
            issueView(issue)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .opacity(value.blockedReason == nil ? 1 : 0.62)
    }

    @ViewBuilder
    private func issueView(_ issue: RowIssue) -> some View {
        switch issue {
        case .ready:
            Label("Ready", systemImage: "checkmark.circle")
                .foregroundStyle(.green)
        case .warning(let text):
            Label(text, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        case .blocked(let text):
            Label(text, systemImage: "xmark.circle")
                .foregroundStyle(.red)
        }
    }

    private var failureList: some View {
        DisclosureGroup(isExpanded: $showFailures) {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(failures.enumerated()), id: \.offset) { _, failure in
                        Text(failure).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
            }
            .frame(maxHeight: 90)
        } label: {
            Label("Files that could not be imported (\(failures.count))", systemImage: "exclamationmark.triangle")
                .font(.caption)
        }
        .padding(.horizontal, 16).padding(.vertical, 6)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red).font(.caption).lineLimit(2)
            }
            Text("\(selectedCount) selected")
                .font(.caption).foregroundStyle(.secondary)
            Text("Passwords and passphrases are not imported.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Picker("Save to", selection: $destinationID) {
                ForEach(model.settings.activeSSHConfigSources) { source in
                    Text(source.name).tag(source.id)
                }
            }
            .labelsHidden()
            .frame(width: 170)
            .help("Where the imported hosts are saved.")
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Import") { importSelected() }
                .keyboardShortcut(.defaultAction)
                .prominentGlassButtonStyle()
                .disabled(selectedCount == 0 || hasBlockedSelection)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var selectedCount: Int {
        rows.filter(\.selected).count
    }

    private var hasBlockedSelection: Bool {
        rows.contains { $0.selected && issue(for: $0).isBlocked }
    }

    private func userPortText(_ bookmark: CyberduckBookmark) -> String {
        let user = bookmark.username.isEmpty ? "Default user" : bookmark.username
        return "\(user) · port \(bookmark.port ?? 22)"
    }

    /// Alias validity, collisions with existing hosts and collisions within the selection.
    private func issue(for row: ImportRow) -> RowIssue {
        if let blocked = row.blockedReason { return .blocked(blocked) }
        let alias = normalizedAlias(row.alias)
        guard CyberduckImportRules.isValidAlias(alias) else {
            return .blocked("Enter a valid alias without spaces, quotes or #.")
        }
        if model.aliases.contains(alias) {
            return .blocked("A host with this alias already exists.")
        }
        if rows.contains(where: { other in
            other.id != row.id && other.selected && normalizedAlias(other.alias) == alias
        }) {
            return .blocked("Another selected bookmark uses this alias.")
        }
        if !row.warnings.isEmpty {
            return .warning(row.warnings.joined(separator: " "))
        }
        return .ready
    }

    private func normalizedAlias(_ alias: String) -> String {
        alias.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @MainActor
    private func loadDefault() async {
        loading = true
        error = nil
        let home = FileManager.default.homeDirectoryForCurrentUser
        let loaded = await Task.detached(priority: .userInitiated) {
            let directories = CyberduckBookmarkReader.defaultBookmarkDirectories(home: home)
            var firstExisting: LoadedBookmarks?
            for directory in directories {
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                      isDirectory.boolValue else { continue }
                let result = CyberduckBookmarkReader.read(directory: directory)
                let item = LoadedBookmarks(source: Self.abbreviated(directory.path, home: home), result: result)
                if firstExisting == nil { firstExisting = item }
                if !result.bookmarks.isEmpty { return item }
            }
            return firstExisting ?? LoadedBookmarks(source: "", result: CyberduckReadResult())
        }.value
        apply(loaded)
    }

    @MainActor
    private func loadFiles(_ urls: [URL]) async {
        loading = true
        error = nil
        let home = FileManager.default.homeDirectoryForCurrentUser
        let loaded = await Task.detached(priority: .userInitiated) {
            let result = CyberduckBookmarkReader.read(files: urls)
            let source: String
            if urls.count == 1 {
                source = Self.abbreviated(urls[0].path, home: home)
            } else {
                source = "\(urls.count) selected files"
            }
            return LoadedBookmarks(source: source, result: result)
        }.value
        apply(loaded)
    }

    @MainActor
    private func loadFolder(_ url: URL) async {
        loading = true
        error = nil
        let home = FileManager.default.homeDirectoryForCurrentUser
        let loaded = await Task.detached(priority: .userInitiated) {
            LoadedBookmarks(source: Self.abbreviated(url.path, home: home),
                            result: CyberduckBookmarkReader.read(directory: url))
        }.value
        apply(loaded)
    }

    @MainActor
    private func apply(_ loaded: LoadedBookmarks) {
        sourceDescription = loaded.source
        failures = loaded.result.failures
        rows = makeRows(from: loaded.result.bookmarks)
        loading = false
    }

    private func makeRows(from bookmarks: [CyberduckBookmark]) -> [ImportRow] {
        let existingAliases = model.aliases
        let existingHosts = Set(model.hosts.compactMap { host -> String? in
            guard let name = host.hostName else { return nil }
            return hostSignature(hostname: name, username: host.user ?? "", port: host.port ?? 22)
        })
        var assigned = Set<String>()
        var output: [ImportRow] = []
        for bookmark in bookmarks {
            let blocked = CyberduckImportRules.validationIssue(for: bookmark)
            let base = CyberduckImportRules.aliasBase(nickname: bookmark.nickname, hostname: bookmark.hostname)
            let baseWasTaken = existingAliases.contains(base) || assigned.contains(base)
            let alias = blocked == nil
                ? CyberduckImportRules.uniqueAlias(base: base, taken: existingAliases.union(assigned))
                : base
            if blocked == nil { assigned.insert(alias) }
            let key = CyberduckImportRules.identityFile(for: bookmark.privateKeyPath)
            var warnings: [String] = []
            if baseWasTaken {
                warnings.append("“\(base)” is already used; suggested “\(alias)”.")
            }
            if let keyWarning = key.warning { warnings.append(keyWarning) }
            let sameHost = existingHosts.contains(hostSignature(hostname: bookmark.hostname,
                                                                username: bookmark.username,
                                                                port: bookmark.port ?? 22))
            if sameHost {
                warnings.append("A host with the same server, user and port already exists.")
            }
            let selected = blocked == nil && !baseWasTaken && !sameHost
            output.append(ImportRow(bookmark: bookmark, alias: alias, selected: selected,
                                    identityFile: key.identityFile, warnings: warnings,
                                    blockedReason: blocked, possibleDuplicate: sameHost,
                                    aliasWasTaken: baseWasTaken))
        }
        return output
    }

    private func hostSignature(hostname: String, username: String, port: Int) -> String {
        hostname.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            + "\u{0}" + username + "\u{0}" + String(port)
    }

    private func importSelected() {
        let chosen = rows.filter(\.selected)
        guard !chosen.isEmpty else { return }
        if let blocked = chosen.first(where: { issue(for: $0).isBlocked }) {
            if case .blocked(let reason) = issue(for: blocked) {
                error = reason
            }
            return
        }
        let hosts = chosen.map { row -> CyberduckImportHost in
            let bookmark = row.bookmark
            var options: [(String, String)] = [("HostName", bookmark.hostname.trimmingCharacters(in: .whitespacesAndNewlines))]
            let user = bookmark.username.trimmingCharacters(in: .whitespacesAndNewlines)
            if !user.isEmpty { options.append(("User", user)) }
            if let port = bookmark.port, port != 22 { options.append(("Port", String(port))) }
            if let key = row.identityFile {
                options.append(("IdentityFile", key))
                options.append(("IdentitiesOnly", "yes"))
            }
            return CyberduckImportHost(alias: normalizedAlias(row.alias), options: options,
                                       notes: CyberduckImportRules.notes(bookmark.comment),
                                       initialDirectory: CyberduckImportRules.initialDirectory(bookmark.initialPath))
        }
        do {
            let target = model.settings.activeSSHConfigSources.contains { $0.id == destinationID }
                ? destinationID
                : model.settings.resolvedDefaultNewHostSourceID
            importedCount = try model.importCyberduckHosts(hosts, rootID: target)
            error = nil
            showSuccess = true
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.title = "Choose Cyberduck Bookmarks"
        panel.prompt = "Choose"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        let types = ["duck", "cyberduck"].compactMap { UTType(filenameExtension: $0) }
        if !types.isEmpty { panel.allowedContentTypes = types }
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task { await loadFiles(urls) }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Cyberduck Bookmarks Folder"
        panel.prompt = "Choose"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await loadFolder(url) }
    }

    private nonisolated static func abbreviated(_ path: String, home: URL) -> String {
        let prefix = home.path.hasSuffix("/") ? home.path : home.path + "/"
        if path.hasPrefix(prefix) { return "~" + path.dropFirst(home.path.count) }
        return path
    }
}
