import SwiftUI
import AppKit
import TetherCore
import FileTransferKit
import SSHTransport

/// Rich configuration editor for a directory sync profile (reachable from Host Settings and File Browser).
struct SyncProfileEditorView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case endpoints = "Endpoints"
        case conflicts = "Conflicts & Schedule"
        case filters = "Filters"
        case advanced = "Advanced rsync"
        var id: String { rawValue }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var draft: DirectorySyncProfile
    @State private var tab: Tab = .endpoints
    @State private var newExclude = ""
    @State private var newInclude = ""
    @State private var adhocPeer = ""
    @State private var peerMode: PeerMode = .knownHost
    @State private var checking = false
    @State private var prereqReport: SyncPrerequisiteReport?
    @State private var copiedCommand = false
    @State private var validationError: String?
    /// Opens a terminal on a host (e.g. to install missing rsync).
    var openTerminal: ((ConnectionTarget) -> Void)?

    private enum PeerMode: String, CaseIterable, Identifiable {
        case knownHost = "Saved Host / This Mac"
        case adhoc = "Custom Address"
        var id: String { rawValue }
    }

    let isNew: Bool
    let onSave: (DirectorySyncProfile) -> Void

    init(profile: DirectorySyncProfile, isNew: Bool, openTerminal: ((ConnectionTarget) -> Void)? = nil,
         onSave: @escaping (DirectorySyncProfile) -> Void) {
        self._draft = State(initialValue: profile)
        self.isNew = isNew
        self.openTerminal = openTerminal
        self.onSave = onSave
        if case .adhoc = profile.destinationTarget {
            self._peerMode = State(initialValue: .adhoc)
            self._adhocPeer = State(initialValue: profile.destinationTarget.key)
        }
    }

    private var availablePeers: [ConnectionTarget] {
        var targets: [ConnectionTarget] = [.local]
        for entry in model.hosts {
            if let alias = entry.alias, !alias.isEmpty {
                targets.append(.alias(alias))
            }
        }
        return targets
    }

    private var canSave: Bool {
        let src = draft.normalizedSourcePath
        let dst = draft.normalizedDestinationPath
        guard !src.isEmpty, !dst.isEmpty else { return false }
        if peerMode == .adhoc {
            guard ConnectionTarget.parse(adhocPeer, knownAliases: model.aliases) != nil else { return false }
        }
        if draft.sourceTarget.key == resolvedPeerTarget.key && src == dst { return false }
        return true
    }

    private var resolvedPeerTarget: ConnectionTarget {
        if peerMode == .adhoc, let parsed = ConnectionTarget.parse(adhocPeer, knownAliases: model.aliases) {
            return parsed
        }
        return draft.destinationTarget
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header + Tab Picker
            VStack(spacing: 10) {
                HStack {
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(isNew ? "New Directory Sync" : "Edit Directory Sync")
                            .font(.headline)
                        Text("Configure rsync synchronization, conflict resolution, filters, and schedule.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                Picker("", selection: $tab) {
                    ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 10)

            Divider()

            Form {
                switch tab {
                case .endpoints: endpointsTab
                case .conflicts: conflictsAndScheduleTab
                case .filters: filtersTab
                case .advanced: advancedTab
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                if let validationError {
                    Label(validationError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } else if draft.sourceTarget.key == resolvedPeerTarget.key
                            && !draft.normalizedSourcePath.isEmpty
                            && draft.normalizedSourcePath == draft.normalizedDestinationPath {
                    Label("Source and peer directories must be different.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Add Sync Pair" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .prominentGlassButtonStyle()
                    .disabled(!canSave)
            }
            .padding(14)
        }
        .frame(width: 660, height: 640)
    }

    // MARK: Tab 1 — Endpoints & Prerequisites

    @ViewBuilder
    private var endpointsTab: some View {
        Section("Profile") {
            TextField("Name (optional)", text: $draft.name, prompt: Text("e.g. Web Assets Sync"))
            Picker("Direction", selection: $draft.direction) {
                ForEach(SyncDirection.allCases) { d in
                    Label(d.title, systemImage: d.symbol).tag(d)
                }
            }
        }

        Section("Source (\(draft.sourceTarget.displayName))") {
            HStack {
                TextField("Directory path", text: $draft.sourcePath, prompt: Text("/var/www/app"))
                    .font(.body.monospaced())
                if draft.sourceTarget.isLocal {
                    Button("Browse…") { browseLocalFolder { draft.sourcePath = $0 } }
                }
            }
        }

        Section("Peer Host & Directory") {
            Picker("Host selection", selection: $peerMode) {
                ForEach(PeerMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)

            if peerMode == .knownHost {
                Picker("Peer host", selection: $draft.destinationTarget) {
                    ForEach(availablePeers, id: \.self) { t in
                        Text(t.displayName).tag(t)
                    }
                    if !availablePeers.contains(draft.destinationTarget) {
                        Text(draft.destinationTarget.displayName).tag(draft.destinationTarget)
                    }
                }
            } else {
                TextField("Address", text: $adhocPeer, prompt: Text("user@peer.example.com:22"))
                    .font(.body.monospaced())
            }

            HStack {
                TextField("Peer directory path", text: $draft.destinationPath, prompt: Text("/var/www/app"))
                    .font(.body.monospaced())
                if resolvedPeerTarget.isLocal {
                    Button("Browse…") { browseLocalFolder { draft.destinationPath = $0 } }
                }
            }
        }

        if !draft.sourceTarget.isLocal && !resolvedPeerTarget.isLocal {
            Section {
                Picker("Transport", selection: $draft.transport) {
                    ForEach(SyncTransport.allCases) { Text($0.title).tag($0) }
                }
                Text(draft.transport.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if draft.transport == .direct {
                    Toggle("Forward SSH agent (-A)", isOn: $draft.options.directForwardAgent)
                    TextField("Peer target as seen by \(draft.sourceTarget.displayName)",
                              text: $draft.options.directTargetOverride,
                              prompt: Text("Auto-resolved from SSH config (or user@host)"))
                        .font(.body.monospaced())
                }
            } header: {
                Text("Server-to-Server Transport")
            }
        }

        Section {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Check rsync, SSH, and directories")
                        .font(.callout.weight(.medium))
                    Text("Verifies required commands are installed on every machine involved (Tether never installs packages automatically).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    runPrerequisiteCheck()
                } label: {
                    if checking {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Checking…")
                        }
                    } else {
                        Label("Check Now", systemImage: "checkmark.shield")
                    }
                }
                .disabled(checking || draft.normalizedSourcePath.isEmpty || draft.normalizedDestinationPath.isEmpty)
            }

            if let report = prereqReport {
                PrerequisiteReportView(report: report, openTerminal: openTerminal)
            }
        } header: {
            Text("Prerequisites & Connectivity")
        }
    }

    // MARK: Tab 2 — Conflicts, Safety & Schedule

    @ViewBuilder
    private var conflictsAndScheduleTab: some View {
        Section {
            Picker("When files conflict", selection: $draft.conflictPolicy) {
                ForEach(SyncConflictPolicy.allCases) { Text($0.title).tag($0) }
            }
            Text(draft.conflictPolicy.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("Always preview changes (dry-run) before syncing", isOn: $draft.alwaysPreview)
        } header: {
            Text("Conflict Resolution")
        } footer: {
            Text("Tether tracks each endpoint's own baseline snapshot from the last sync so server clock skew does not create false conflicts.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Section("Deletions & Safety Backups") {
            Picker("Deletions", selection: $draft.options.deletionMode) {
                ForEach(SyncDeletionMode.allCases) { Text($0.title).tag($0) }
            }
            Toggle("Back up overwritten or deleted files (--backup)", isOn: $draft.options.backupOverwritten)
            if draft.options.backupOverwritten {
                TextField("Backup folder name", text: $draft.options.backupDirName, prompt: Text(".tether-sync-backup"))
                    .font(.body.monospaced())
                Text("Saved relative to the modified directory and automatically excluded from future syncs.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        Section {
            Picker("Refresh mode", selection: $draft.scheduleMode) {
                ForEach(SyncScheduleMode.allCases) { Text($0.title).tag($0) }
            }
            Text(draft.scheduleMode.detail)
                .font(.caption)
                .foregroundStyle(.secondary)

            if draft.scheduleMode != .manual {
                Picker("Interval", selection: $draft.scheduleIntervalMinutes) {
                    Text("Every 5 minutes").tag(5)
                    Text("Every 15 minutes").tag(15)
                    Text("Every 30 minutes").tag(30)
                    Text("Every 1 hour").tag(60)
                    Text("Every 3 hours").tag(180)
                    Text("Every 6 hours").tag(360)
                    Text("Every 12 hours").tag(720)
                    Text("Every 24 hours").tag(1440)
                }
            }
        } header: {
            Text("Schedule & Refresh")
        } footer: {
            Text("Manual Only is recommended so rsync never runs unexpectedly. Even with Periodic Auto-Sync, unresolved conflicts under “Ask Me” pause safely for review.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Tab 3 — Filters & Exclusions

    @ViewBuilder
    private var filtersTab: some View {
        Section("Exclude Patterns") {
            HStack {
                TextField("Pattern (e.g. *.log, build/, .env)", text: $newExclude)
                    .font(.body.monospaced())
                    .onSubmit(addExclude)
                Button("Add") { addExclude() }
                    .disabled(newExclude.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            // Quick preset chips
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(SyncOptions.presetExcludes, id: \.self) { preset in
                        let active = draft.options.excludePatterns.contains(preset)
                        Button {
                            if active {
                                draft.options.excludePatterns.removeAll { $0 == preset }
                            } else {
                                draft.options.excludePatterns.append(preset)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: active ? "checkmark" : "plus")
                                    .font(.caption2)
                                Text(preset)
                                    .font(.caption.monospaced())
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(active ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12)))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }

            if !draft.options.excludePatterns.isEmpty {
                ForEach(draft.options.excludePatterns, id: \.self) { pattern in
                    HStack {
                        Text(pattern).font(.callout.monospaced())
                        Spacer()
                        Button {
                            draft.options.excludePatterns.removeAll { $0 == pattern }
                        } label: {
                            Image(systemName: "minus.circle")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        }

        Section {
            HStack {
                TextField("Include pattern (overrides excludes)", text: $newInclude)
                    .font(.body.monospaced())
                    .onSubmit(addInclude)
                Button("Add") { addInclude() }
                    .disabled(newInclude.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            ForEach(draft.options.includePatterns, id: \.self) { pattern in
                HStack {
                    Text(pattern).font(.callout.monospaced())
                    Spacer()
                    Button {
                        draft.options.includePatterns.removeAll { $0 == pattern }
                    } label: {
                        Image(systemName: "minus.circle")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
            }
        } header: {
            Text("Include Overrides")
        }

        Section("File Size Bounds") {
            TextField("Maximum file size (--max-size)", text: $draft.options.maxFileSize, prompt: Text("e.g. 500M or 2G (empty = unlimited)"))
                .font(.body.monospaced())
            TextField("Minimum file size (--min-size)", text: $draft.options.minFileSize, prompt: Text("e.g. 1K (empty = no minimum)"))
                .font(.body.monospaced())
        }
    }

    // MARK: Tab 4 — Advanced rsync Options

    @ViewBuilder
    private var advancedTab: some View {
        Section("Comparison & Performance") {
            Picker("Change detection", selection: $draft.options.compareMode) {
                ForEach(SyncCompareMode.allCases) { Text($0.title).tag($0) }
            }
            Toggle("Compress data during transfer (-z)", isOn: $draft.options.compress)
            HStack {
                Text("Bandwidth limit (KB/s)")
                Spacer()
                TextField("0", value: $draft.options.bandwidthLimitKBps, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 90)
                    .multilineTextAlignment(.trailing)
                Text(draft.options.bandwidthLimitKBps <= 0 ? "Unlimited" : "KB/s")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        Section("Preserved Attributes") {
            Toggle("Preserve permissions (-p)", isOn: $draft.options.preservePermissions)
            Toggle("Preserve modification times (-t)", isOn: $draft.options.preserveTimestamps)
            Toggle("Preserve symbolic links (-l)", isOn: $draft.options.preserveSymlinks)
                .disabled(draft.options.copySymlinkTargets)
            Toggle("Follow symlinks and copy targets (-L)", isOn: $draft.options.copySymlinkTargets)
            Toggle("Preserve owner and group (-o -g, usually requires root)", isOn: $draft.options.preserveOwnerGroup)
            Toggle("Preserve hard links (-H)", isOn: $draft.options.preserveHardLinks)
            Toggle("Preserve extended attributes (-X)", isOn: $draft.options.preserveExtendedAttrs)
        }

        Section("Transfer Behavior") {
            Toggle("Keep partially transferred files for resume (--partial)", isOn: $draft.options.partialResume)
            Toggle("Update destination files in-place (--inplace)", isOn: $draft.options.inPlace)
            Toggle("Do not cross filesystem boundaries (-x)", isOn: $draft.options.oneFileSystem)
        }

        Section("Custom Paths & Extra Flags") {
            TextField("Local rsync path (This Mac)", text: $draft.options.localRsyncPath,
                      prompt: Text("Auto-detect (/opt/homebrew/bin/rsync, /usr/bin/rsync)"))
                .font(.body.monospaced())
            if !draft.sourceTarget.isLocal {
                TextField("\(draft.sourceTarget.displayName) --rsync-path", text: $draft.options.sourceRsyncPath,
                          prompt: Text("Default: rsync (or e.g. sudo rsync)"))
                    .font(.body.monospaced())
            }
            if !resolvedPeerTarget.isLocal {
                TextField("\(resolvedPeerTarget.displayName) --rsync-path", text: $draft.options.targetRsyncPath,
                          prompt: Text("Default: rsync (or e.g. sudo rsync)"))
                    .font(.body.monospaced())
            }
            if !draft.sourceTarget.isLocal && !resolvedPeerTarget.isLocal && draft.transport == .direct {
                TextField("Direct SSH extra arguments", text: $draft.options.directSSHExtraArgs,
                          prompt: Text("e.g. -o StrictHostKeyChecking=accept-new"))
                    .font(.body.monospaced())
            }
            TextField("Extra rsync arguments", text: $draft.options.extraRsyncArgs,
                      prompt: Text("e.g. --no-perms --chmod=Du=rwx,Dg=rx"))
                .font(.body.monospaced())
        }

        Section {
            let preview = RsyncCommandBuilder.previewCommand(profile: previewProfile)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Generated rsync preview")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(preview, forType: .string)
                        copiedCommand = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedCommand = false }
                    } label: {
                        Label(copiedCommand ? "Copied" : "Copy", systemImage: copiedCommand ? "checkmark" : "doc.on.doc")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                }
                Text(preview)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
            }
        }
    }

    private var previewProfile: DirectorySyncProfile {
        var copy = draft
        copy.destinationTarget = resolvedPeerTarget
        return copy
    }

    // MARK: Actions

    private func addExclude() {
        let trimmed = newExclude.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !draft.options.excludePatterns.contains(trimmed) {
            draft.options.excludePatterns.append(trimmed)
        }
        newExclude = ""
    }

    private func addInclude() {
        let trimmed = newInclude.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !draft.options.includePatterns.contains(trimmed) {
            draft.options.includePatterns.append(trimmed)
        }
        newInclude = ""
    }

    private func browseLocalFolder(_ assign: (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            assign(url.path)
        }
    }

    private func runPrerequisiteCheck() {
        let profileToCheck = previewProfile
        checking = true
        prereqReport = nil
        let options = SSHOptions(settings: model.settings)
        Task {
            let report = await RsyncProbe.checkProfile(profileToCheck, options: options)
            prereqReport = report
            checking = false
        }
    }

    private func save() {
        var final = draft
        final.destinationTarget = resolvedPeerTarget
        final.sourcePath = final.normalizedSourcePath
        final.destinationPath = final.normalizedDestinationPath
        final.options.bandwidthLimitKBps = max(0, final.options.bandwidthLimitKBps)
        guard !final.sourcePath.isEmpty, !final.destinationPath.isEmpty else {
            validationError = "Both source and peer directory paths are required."
            return
        }
        if final.sourceTarget.key == final.destinationTarget.key && final.sourcePath == final.destinationPath {
            validationError = "Source and peer directories cannot be identical."
            return
        }
        if final.options.backupOverwritten {
            let trimmedBackup = final.options.backupDirName.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            if trimmedBackup.isEmpty || !SyncPlanner.isSafeRelativePath(trimmedBackup) {
                validationError = "Backup folder name must be a safe relative folder name (no '..' or leading '/')."
                return
            }
            final.options.backupDirName = trimmedBackup
        }
        onSave(final)
        dismiss()
    }
}

/// Reusable status card displaying local/remote rsync availability, versions, and install commands.
struct PrerequisiteReportView: View {
    let report: SyncPrerequisiteReport
    var openTerminal: ((ConnectionTarget) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let local = report.local {
                hostRow(title: "This Mac (Local)", env: local, needsDirectory: false)
            }
            hostRow(title: "Source: \(report.source.target.displayName)", env: report.source, needsDirectory: true)
            hostRow(title: "Peer: \(report.destination.target.displayName)", env: report.destination, needsDirectory: true)
            if let direct = report.directConnectivity {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: direct.reachable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(direct.reachable ? .green : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Direct SSH (\(report.source.target.displayName) → \(direct.targetSpec))")
                            .font(.callout.weight(.medium))
                        Text(direct.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func hostRow(title: String, env: HostSyncEnvironment, needsDirectory: Bool) -> some View {
        let ok = env.error == nil && env.rsync != nil && (!needsDirectory || env.directoryExists)
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(ok ? .green : .red)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(title).font(.callout.weight(.medium))
                        if let caps = env.rsync {
                            Text(caps.summary)
                                .font(.caption.monospaced())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.secondary.opacity(0.14)))
                        }
                    }
                    if let err = env.error {
                        Text(err).font(.caption).foregroundStyle(.red)
                    } else if env.rsync == nil {
                        Text("rsync is not installed on this host.").font(.caption).foregroundStyle(.red)
                    } else if needsDirectory && !env.directoryWritable {
                        Text("Directory exists but is not writable by this user.").font(.caption).foregroundStyle(.orange)
                    } else if let resolved = env.resolvedDirectory {
                        Text("Ready · \(resolved)").font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                }
            }
            if let suggestion = env.rsyncInstallSuggestion {
                installSuggestionBox(suggestion, target: env.target)
            }
        }
    }

    private func installSuggestionBox(_ suggestion: RsyncInstallSuggestion, target: ConnectionTarget) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(suggestion.note)
                .font(.caption)
                .foregroundStyle(.secondary)
            if let cmd = suggestion.command {
                HStack(spacing: 8) {
                    Text(cmd)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: .textBackgroundColor)))
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(cmd, forType: .string)
                    }
                    .controlSize(.small)
                    if let openTerminal {
                        Button("Open Terminal") { openTerminal(target) }
                            .controlSize(.small)
                    }
                }
            }
        }
        .padding(.leading, 24)
    }
}
