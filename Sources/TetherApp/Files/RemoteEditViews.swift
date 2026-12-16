import SwiftUI
import AppKit
import TetherCore
import FileTransferKit

/// The "Edit with" submenu of the file manager: download the file, open it here, and update the
/// server's copy every time it is saved (`RemoteEdits`).
struct EditWithMenu: View {
    @Environment(AppModel.self) private var model
    let file: RemoteFile
    let target: ConnectionTarget
    var requestEdit: (RemoteFile, URL?) -> Void

    var body: some View {
        let edits = model.remoteEdits
        let apps = edits.editors(for: file.name)
        let defaultApp = edits.defaultEditor(for: file.name)
        let unsafeDefault = edits.isUnsafeDefaultOpen(fileName: file.name, defaultApp: defaultApp)
        let defaultName = defaultApp.map { " (\(RemoteEdits.appName($0)))" } ?? ""
        Menu("Edit with") {
            if !unsafeDefault {
                Button { requestEdit(file, nil) } label: {
                    AppMenuLabel(title: "Default Application\(defaultName)", app: defaultApp)
                }
            } else {
                Text("Choose an editor below (default handler runs this file type)")
            }
            if !apps.isEmpty {
                Divider()
                ForEach(apps, id: \.self) { app in
                    Button {
                        requestEdit(file, app)
                    } label: {
                        AppMenuLabel(title: RemoteEdits.appName(app), app: app)
                    }
                }
            }
            Divider()
            Button {
                if let app = edits.chooseApplication(for: file.name) {
                    requestEdit(file, app)
                }
            } label: {
                AppMenuLabel(title: "Other Application…", app: nil)
            }
        }
        .help("Open a copy of this file in an editor here; saving there updates the file on the server")
        .disabled(file.isDirectory || file.kind == .other)
    }
}

/// A menu item with the application's icon in front, as Finder's "Open With" shows it.
/// `.labelStyle(.titleAndIcon)` keeps the icon visible in menus that would otherwise hide it
/// (macOS 26 and later). `nil` (beside "Other Application…") gets the generic application icon.
private struct AppMenuLabel: View {
    let title: String
    let app: URL?

    var body: some View {
        Label {
            Text(title)
        } icon: {
            Image(nsImage: RemoteEdits.menuIcon(for: app))
        }
        .labelStyle(.titleAndIcon)
    }
}

/// The toolbar's list of files being edited: how each save is going, and how to stop following one.
struct RemoteEditsMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let edits = model.remoteEdits
        Menu {
            ForEach(edits.sessions) { session in
                Section("\(session.fileName) — \(session.target.displayName)") {
                    Text(Self.status(of: session))
                    Text(session.remotePath)
                    Button("Show in Finder") { edits.reveal(session.id) }
                    Button("Open Again") { edits.openAgain(session.id) }
                    Button("Save Now") { edits.saveNow(session.id) }
                        .disabled(session.state == .downloading || session.state == .saving)
                    Button("Stop Editing") { edits.stop(session.id) }
                        .help("Stops following this file and removes the copy on this Mac. The server's file is left as it is.")
                }
            }
            if edits.sessions.count > 1 {
                Divider()
                Button("Stop All Editing") { edits.stopAll() }
            }
        } label: {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 15))
                .frame(width: 30, height: 28)
                .overlay(alignment: .topTrailing) {
                    Text("\(edits.sessions.count)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.accentColor))
                        .offset(x: -1, y: 1)
                }
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Files being edited: saving the local copy updates the server")
    }

    static func status(of session: RemoteEdits.Session) -> String {
        switch session.state {
        case .downloading: return "Downloading…"
        case .saving: return "Saving…"
        case .editing:
            guard let at = session.lastSavedAt else { return "Editing" }
            return "Saved " + at.formatted(date: .omitted, time: .shortened)
        case .failed(let why): return "Not saved: \(why)"
        }
    }
}
