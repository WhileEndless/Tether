import SwiftUI
import TetherCore
import SSHConfigKit

/// Raw editor for the ssh config file, with a backup on every save.
struct ConfigFileEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var hostCount = 0
    @State private var original = ""
    @State private var error: String?
    /// The file is there but could not be read: an empty editor saved would replace it.
    @State private var readFailed = false
    @State private var loadedURL: URL?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading) {
                    Text("SSH Config").font(.headline)
                    Text(model.settings.resolvedSSHConfigURL.path(percentEncoded: false)
                        .replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false), with: "~/"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let error { Text(error).foregroundStyle(.red).font(.caption) }
            }
            .padding()
            TextEditor(text: $text)
                .font(.system(.body, design: .monospaced))
                .disabled(loadedURL != model.settings.resolvedSSHConfigURL || readFailed)
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(Color(nsColor: .textBackgroundColor))
            HStack {
                Text("\(hostCount) host blocks")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Open Backups Folder") { NSWorkspace.shared.open(model.configBackupDirectory) }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .keyboardShortcut("s")
                    .prominentGlassButtonStyle()
                    .disabled(text == original || readFailed || loadedURL != model.settings.resolvedSSHConfigURL)
            }
            .padding()
        }
        .frame(width: 720, height: 560)
        .task(id: text) {
            let snapshot = text
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let count = await Task.detached { SSHConfigDocument(text: snapshot).hosts.count }.value
            if !Task.isCancelled { hostCount = count }
        }
        .task(id: model.settings.resolvedSSHConfigURL) {
            let url = model.settings.resolvedSSHConfigURL
            loadedURL = nil
            readFailed = false
            error = nil
            let result = await Task.detached {
                Result { try String(contentsOf: url, encoding: .utf8) }
            }.value
            guard !Task.isCancelled, url == model.settings.resolvedSSHConfigURL else { return }
            switch result {
            case .success(let value): original = value
            case .failure(let failure as NSError) where failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoSuchFileError:
                original = ""
            case .failure:
                original = ""
                readFailed = true
                error = "The file could not be read, so it cannot be edited here."
            }
            text = original
            loadedURL = url
        }
    }

    private func save() {
        do {
            let doc = SSHConfigDocument(text: text, sourceURL: model.settings.resolvedSSHConfigURL)
            try SSHConfigLibrary.write(doc, backupDirectory: model.configBackupDirectory)
            model.reloadConfig()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
