import SwiftUI

/// What to do when a paste would land on names that are already there.
enum PasteConflictChoice: Equatable, Sendable {
    /// Put the new item in place of the existing one (a folder and all it holds goes).
    case overwrite
    /// Leave the existing item, and paste nothing under its name.
    case skip
    /// Keep both: the new item gets a free name (`report-1.pdf`).
    case rename
}

/// One paste's conflict prompt: which names are taken in which folder, and what you chose.
struct PasteConflictRequest: Identifiable {
    let id = UUID()
    let directory: String
    /// The taken names, in the order pasted.
    let names: [String]
    let resolve: (PasteConflictChoice) -> Void
}

/// Asks before a paste replaces anything: Overwrite, Skip or Rename — one answer for all the
/// names of this paste. Dismissing it (Escape, Cancel) pastes nothing.
struct PasteConflictSheet: View {
    let request: PasteConflictRequest
    /// nil: dismissed without a choice.
    let choose: (PasteConflictChoice?) -> Void

    private var one: Bool { request.names.count == 1 }
    private var what: String { one ? "This item is" : "These \(request.names.count) items are" }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(one ? "“\(request.names[0])” already exists" : "\(request.names.count) items already exist")
                        .font(.headline)
                    Text("in \(request.directory)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }

            if !one {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(request.names, id: \.self) { name in
                            Text(name).font(.callout).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 130)
                .padding(8)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            }

            VStack(alignment: .leading, spacing: 7) {
                Text("**Overwrite** replaces \(one ? "it" : "them"), including everything inside a folder.")
                Text("**Skip** leaves \(one ? "it" : "them") as \(one ? "it is" : "they are") and pastes nothing under \(one ? "its name" : "those names").")
                Text("**Rename** keeps both: \(one ? "the pasted item gets" : "pasted items get") a free name, such as report-1.pdf.")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Button("Cancel", role: .cancel) { choose(nil) }
                    .keyboardShortcut(.cancelAction)
                Spacer(minLength: 12)
                Button("Skip") { choose(.skip) }
                    .help("Leave what is there and paste nothing under \(one ? "its name" : "those names")")
                Button("Rename") { choose(.rename) }
                    .keyboardShortcut(.defaultAction)
                    .help("Keep both — the pasted item gets a free name")
                Button("Overwrite", role: .destructive) { choose(.overwrite) }
                    .help("Replace what is there — a folder and everything inside it is deleted")
            }
        }
        .padding(22)
        .frame(width: 480)
    }
}
