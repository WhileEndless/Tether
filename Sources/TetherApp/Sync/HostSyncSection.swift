import SwiftUI
import TetherCore
import FileTransferKit

/// Wrapper for presenting `SyncProfileEditorView` as a sheet.
struct SyncEditorSheetRequest: Identifiable {
    let id = UUID()
    var profile: DirectorySyncProfile
    var isNew: Bool
}

/// Wrapper for presenting `SyncReviewSheet` as a sheet.
struct SyncReviewSheetRequest: Identifiable {
    let id = UUID()
    var profile: DirectorySyncProfile
    var run: SyncRun
}

/// Section embedded inside `HostEditorView` for managing directory sync pairs belonging to this host.
struct HostSyncSection: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowState.self) private var state
    let target: ConnectionTarget

    @State private var editing: SyncEditorSheetRequest?
    @State private var reviewing: SyncReviewSheetRequest?
    @State private var deleting: DirectorySyncProfile?

    private var profiles: [DirectorySyncProfile] {
        model.syncProfiles(for: target)
    }

    var body: some View {
        Section {
            if profiles.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No directory sync pairs configured for \(target.displayName).")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button {
                        addNew()
                    } label: {
                        Label("Add Sync Directory…", systemImage: "plus.circle")
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.vertical, 2)
            } else {
                ForEach(profiles) { profile in
                    profileRow(profile)
                }
                Button {
                    addNew()
                } label: {
                    Label("Add Sync Directory…", systemImage: "plus")
                }
            }
        } header: {
            Text("Directory Sync (rsync)")
        } footer: {
            Text("Sync folders between two servers or with this Mac using rsync. Conflicts are detected with 3-way baselines and never overwritten silently by default.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .sheet(item: $editing) { req in
            SyncProfileEditorView(profile: req.profile, isNew: req.isNew, openTerminal: { t in
                state.connect(t)
            }) { saved in
                model.saveSyncProfile(saved)
            }
            .appLockCover()
        }
        .sheet(item: $reviewing) { req in
            SyncReviewSheet(profile: req.profile, run: req.run, openTerminal: { t in
                state.connect(t)
            })
            .appLockCover()
        }
        .confirmationDialog(
            "Delete sync profile “\(deleting?.displayName ?? "")”?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })
        ) {
            Button("Delete Profile", role: .destructive) {
                if let p = deleting { model.deleteSyncProfile(p.id) }
                deleting = nil
            }
        } message: {
            Text("This removes the sync configuration and its saved state. No files on either server are deleted.")
        }
    }

    private func profileRow(_ profile: DirectorySyncProfile) -> some View {
        let activeRun = model.syncManager.run(for: profile.id)
        let running = activeRun?.isActive == true
        let drift = model.syncManager.drift[profile.id]
        let peer = profile.peer(for: target)

        return HStack(alignment: .center, spacing: 10) {
            Image(systemName: profile.arrowSymbol(from: target))
                .foregroundStyle(profile.lastFailed ? Color.orange : Color.accentColor)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(profile.displayName).font(.callout.weight(.medium)).lineLimit(1)
                    if profile.scheduleMode != .manual {
                        Text(profile.scheduleMode == .autoSync ? "Auto \(profile.scheduleIntervalMinutes)m" : "Check \(profile.scheduleIntervalMinutes)m")
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.14)))
                    }
                    if let drift, drift.conflictCount > 0 {
                        Text("\(drift.conflictCount) conflict\(drift.conflictCount == 1 ? "" : "s")")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.orange)
                    } else if let drift, drift.changeCount > 0 {
                        Text("\(drift.changeCount) pending")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.blue)
                    }
                }
                if let localPath = profile.path(for: target), let peer {
                    Text("\(localPath)  \(arrowGlyph(for: profile))  \(peer.target.displayName):\(peer.path)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let last = profile.lastSyncedAt {
                    Text("Last sync \(last.formatted(.relative(presentation: .named)))" + (profile.lastSummary.map { " · \($0)" } ?? ""))
                        .font(.caption2)
                        .foregroundStyle(profile.lastFailed ? .orange : .secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if running, let activeRun {
                Button {
                    reviewing = SyncReviewSheetRequest(profile: profile, run: activeRun)
                } label: {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini)
                        Text("Progress")
                    }
                }
                .controlSize(.small)
            } else {
                Button {
                    let run = model.syncManager.start(profile: profile, previewOnly: true, autoApplyIfClean: false)
                    reviewing = SyncReviewSheetRequest(profile: profile, run: run)
                } label: {
                    Image(systemName: "eye")
                }
                .buttonStyle(.borderless)
                .help("Preview changes (dry-run)")

                Button {
                    let run = model.syncManager.start(profile: profile, previewOnly: profile.alwaysPreview,
                                                      autoApplyIfClean: !profile.alwaysPreview)
                    reviewing = SyncReviewSheetRequest(profile: profile, run: run)
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.borderless)
                .help("Sync now")
            }

            Button {
                editing = SyncEditorSheetRequest(profile: profile, isNew: false)
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .buttonStyle(.borderless)
            .help("Edit sync settings")

            Button(role: .destructive) {
                deleting = profile
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Remove sync profile")
        }
        .padding(.vertical, 2)
    }

    private func arrowGlyph(for profile: DirectorySyncProfile) -> String {
        switch profile.direction {
        case .bidirectional: "↔"
        case .push: profile.sourceTarget.key == target.key ? "→" : "←"
        case .pull: profile.sourceTarget.key == target.key ? "←" : "→"
        }
    }

    private func addNew() {
        let defaultPeer: ConnectionTarget = model.hosts
            .compactMap(\.alias)
            .first(where: { $0 != target.key })
            .map { .alias($0) } ?? .local
        let defaultDir = model.metadata(for: target.key).lastRemoteDirectory ?? ""
        let draft = DirectorySyncProfile(
            sourceTarget: target,
            sourcePath: defaultDir,
            destinationTarget: defaultPeer,
            destinationPath: defaultDir
        )
        editing = SyncEditorSheetRequest(profile: draft, isNew: true)
    }
}

/// Compact bar shown below the File Browser toolbar whenever the open directory belongs to one
/// or more configured sync profiles, giving one-click Preview and Sync Now refresh controls.
struct FileBrowserSyncBar: View {
    @Environment(AppModel.self) private var model
    let target: ConnectionTarget
    let profiles: [DirectorySyncProfile]
    let onPreview: (DirectorySyncProfile) -> Void
    let onSyncNow: (DirectorySyncProfile) -> Void
    let onEdit: (DirectorySyncProfile) -> Void

    @State private var selectedID: UUID?

    private var activeProfile: DirectorySyncProfile? {
        if let selectedID, let found = profiles.first(where: { $0.id == selectedID }) { return found }
        return profiles.first
    }

    var body: some View {
        if let profile = activeProfile {
            let run = model.syncManager.run(for: profile.id)
            let isRunning = run?.isActive == true
            let drift = model.syncManager.drift[profile.id]
            let peer = profile.peer(for: target)

            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(drift?.conflictCount ?? 0 > 0 ? Color.orange : Color.accentColor)

                if profiles.count > 1 {
                    Menu {
                        ForEach(profiles) { p in
                            Button(p.displayName) { selectedID = p.id }
                        }
                    } label: {
                        Text(profile.displayName).font(.caption.weight(.semibold))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                } else {
                    Text(profile.displayName)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }

                if let peer {
                    Image(systemName: profile.arrowSymbol(from: target))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Text("\(peer.target.displayName):\(peer.path)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if isRunning, let run {
                    ProgressView().controlSize(.mini)
                    if case .syncing(let step) = run.phase {
                        Text(step).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    } else {
                        Text("Checking…").font(.caption).foregroundStyle(.secondary)
                    }
                } else if let drift, drift.conflictCount > 0 {
                    Text("\(drift.conflictCount) conflict\(drift.conflictCount == 1 ? "" : "s")")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.orange.opacity(0.14)))
                } else if let drift, drift.changeCount > 0 {
                    Text(drift.summary)
                        .font(.caption)
                        .foregroundStyle(.blue)
                        .lineLimit(1)
                } else if let last = profile.lastSyncedAt {
                    Text("Synced \(last.formatted(.relative(presentation: .named)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if isRunning {
                    Button("View") { onPreview(profile) }
                        .controlSize(.small)
                    Button("Cancel") { model.syncManager.cancel(profileID: profile.id) }
                        .controlSize(.small)
                } else {
                    Button {
                        onPreview(profile)
                    } label: {
                        Label("Preview", systemImage: "eye")
                    }
                    .controlSize(.small)
                    .help("Dry-run check for changes and conflicts")

                    Button {
                        onSyncNow(profile)
                    } label: {
                        Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .controlSize(.small)
                    .help("Refresh / synchronize this directory with rsync")

                    Button {
                        onEdit(profile)
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .buttonStyle(.borderless)
                    .help("Edit directory sync settings")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.35))
        }
    }
}
