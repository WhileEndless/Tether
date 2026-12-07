import SwiftUI
import AppKit
import TetherCore
import FileTransferKit

/// Interactive dry-run preview, per-file conflict resolver, and live rsync progress/log sheet.
struct SyncReviewSheet: View {
    enum Filter: String, CaseIterable, Identifiable {
        case all = "All"
        case conflicts = "Conflicts"
        case transfers = "Transfers"
        case deletes = "Deletes"
        var id: String { rawValue }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let profile: DirectorySyncProfile
    @State private var run: SyncRun
    var openTerminal: ((ConnectionTarget) -> Void)?

    @State private var editablePlan: SyncPlan?
    @State private var filter: Filter = .all
    @State private var showLog = false
    @State private var copiedLog = false

    init(profile: DirectorySyncProfile, run: SyncRun, openTerminal: ((ConnectionTarget) -> Void)? = nil) {
        self.profile = profile
        self._run = State(initialValue: run)
        self.openTerminal = openTerminal
    }

    private var currentPlan: SyncPlan? { editablePlan ?? run.plan }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            bodyContent
            Divider()
            footer
        }
        .frame(width: 760, height: 580)
        .onChange(of: run.plan, initial: true) { _, newPlan in
            if let newPlan { editablePlan = newPlan }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: headerIcon)
                .font(.title2)
                .foregroundStyle(headerTint)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(profile.displayName).font(.headline)
                    Text(profile.direction.shortTitle)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                    if profile.isServerToServer {
                        Text(profile.transport == .direct ? "Direct" : "Via This Mac")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 4) {
                    Text("\(profile.sourceTarget.displayName):\(profile.normalizedSourcePath)")
                        .lineLimit(1).truncationMode(.middle)
                    Image(systemName: profile.direction.symbol)
                        .font(.caption2).foregroundStyle(.tertiary)
                    Text("\(profile.destinationTarget.displayName):\(profile.normalizedDestinationPath)")
                        .lineLimit(1).truncationMode(.middle)
                }
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(14)
    }

    private var headerIcon: String {
        switch run.phase {
        case .completed: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .cancelled: "xmark.circle.fill"
        default: "arrow.triangle.2.circlepath.circle.fill"
        }
    }

    private var headerTint: Color {
        switch run.phase {
        case .completed: .green
        case .failed: .red
        case .cancelled: .secondary
        default: .accentColor
        }
    }

    // MARK: Main Content

    @ViewBuilder
    private var bodyContent: some View {
        switch run.phase {
        case .checking:
            busyState(title: "Checking prerequisites…", subtitle: "Verifying rsync availability and directories on each host.")
        case .scanning:
            busyState(title: "Scanning directories…", subtitle: "Comparing file manifests and 3-way sync baseline.")
        case .reviewing:
            if let plan = currentPlan {
                reviewContent(plan)
            } else {
                busyState(title: "Preparing plan…", subtitle: "")
            }
        case .syncing(let step):
            syncingContent(step: step)
        case .completed(let summary):
            resultContent(symbol: "checkmark.circle.fill", tint: .green, title: "Sync Completed", message: summary)
        case .failed(let message):
            failedContent(message: message)
        case .cancelled:
            resultContent(symbol: "xmark.circle.fill", tint: .secondary, title: "Sync Cancelled",
                          message: "The operation was stopped before completion.")
        }
    }

    private func busyState(title: String, subtitle: String) -> some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.large)
            Text(title).font(.headline)
            if !subtitle.isEmpty {
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    @ViewBuilder
    private func reviewContent(_ plan: SyncPlan) -> some View {
        VStack(spacing: 0) {
            // Summary + Filter bar
            HStack(spacing: 10) {
                Text(plan.summaryText)
                    .font(.callout.weight(.medium))
                if plan.totalTransferBytes > 0 {
                    Text("· \(plan.totalTransferBytes.byteString)")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Picker("", selection: $filter) {
                    ForEach(Filter.allCases) { f in
                        Text(filterLabel(f, in: plan)).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 340)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if !plan.conflicts.isEmpty {
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("\(plan.conflicts.count) conflict\(plan.conflicts.count == 1 ? "" : "s") detected\(plan.unresolvedConflicts.isEmpty ? " (all resolved)" : " — choose how to resolve:")")
                        .font(.caption.weight(.medium))
                    Spacer()
                    Button("All Use Source") { resolveAllConflicts(.copyToDest) }
                    Button("All Use Peer") { resolveAllConflicts(.copyToSource) }
                    Button("All Keep Both") { resolveAllConflicts(.keepBoth) }
                    Button("All Skip") { resolveAllConflicts(.skip) }
                }
                .controlSize(.small)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.08))
            }

            Divider()

            let items = filteredItems(in: plan)
            if items.isEmpty {
                EmptyStateView(symbol: "checkmark.circle", title: "Nothing in this filter",
                               message: "Switch filters or click Apply Sync to proceed.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(items) { item in
                        planRow(item: item)
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private func planRow(item: SyncPlanItem) -> some View {
        let path = item.relativePath
        return HStack(spacing: 10) {
            Toggle("", isOn: Binding(
                get: { currentPlan?.items.first(where: { $0.relativePath == path })?.included ?? item.included },
                set: { val in
                    if let idx = editablePlan?.items.firstIndex(where: { $0.relativePath == path }) {
                        editablePlan?.items[idx].included = val
                    }
                }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()

            Image(systemName: icon(for: item))
                .foregroundStyle(tint(for: item))
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.relativePath)
                    .font(.callout.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 8) {
                    Text(changeDescription(item.change))
                        .font(.caption)
                        .foregroundStyle(item.change.isConflict ? .orange : .secondary)
                    if let s = item.source {
                        Text("\(profile.sourceTarget.displayName): \(metaSummary(s))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if let d = item.destination {
                        Text("\(profile.destinationTarget.displayName): \(metaSummary(d))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer(minLength: 8)

            if item.change.isConflict {
                Picker("", selection: Binding(
                    get: { currentPlan?.items.first(where: { $0.relativePath == path })?.action ?? item.action },
                    set: { val in
                        if let idx = editablePlan?.items.firstIndex(where: { $0.relativePath == path }) {
                            editablePlan?.items[idx].action = val
                        }
                    }
                )) {
                    Text("Choose…").tag(SyncItemAction.unresolved)
                    if item.source != nil {
                        Text("Use \(profile.sourceTarget.displayName) →").tag(SyncItemAction.copyToDest)
                    } else {
                        Text("Delete on \(profile.destinationTarget.displayName)").tag(SyncItemAction.deleteOnDest)
                    }
                    if item.destination != nil {
                        Text("← Use \(profile.destinationTarget.displayName)").tag(SyncItemAction.copyToSource)
                    } else {
                        Text("Delete on \(profile.sourceTarget.displayName)").tag(SyncItemAction.deleteOnSource)
                    }
                    if item.source != nil && item.destination != nil {
                        Text("Keep Both").tag(SyncItemAction.keepBoth)
                    }
                    Text("Skip").tag(SyncItemAction.skip)
                }
                .labelsHidden()
                .frame(width: 180)
            } else {
                Text(actionBadge(item.action))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(tint(for: item))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(tint(for: item).opacity(0.12)))
            }
        }
        .padding(.vertical, 2)
    }

    private func syncingContent(step: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(step).font(.headline)
                    Spacer()
                    if !run.speedText.isEmpty {
                        Text(run.speedText).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                ProgressView(value: run.progress)
                if !run.currentFile.isEmpty {
                    Text(run.currentFile)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(16)

            logBox
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func failedContent(message: String) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title2)
                        .foregroundStyle(.red)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Sync Failed").font(.headline)
                        Text(message)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                if let report = run.prerequisites, report.hasBlockingIssues {
                    Divider()
                    PrerequisiteReportView(report: report, openTerminal: openTerminal)
                }
                if !run.logLines.isEmpty {
                    Divider()
                    DisclosureGroup("rsync Output Log (\(run.logLines.count) lines)", isExpanded: $showLog) {
                        logBox.frame(height: 200)
                    }
                }
            }
            .padding(18)
        }
    }

    private func resultContent(symbol: String, tint: Color, title: String, message: String) -> some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: symbol).font(.system(size: 38)).foregroundStyle(tint)
            Text(title).font(.title3.weight(.semibold))
            Text(message).font(.callout).foregroundStyle(.secondary)
            if !run.logLines.isEmpty {
                DisclosureGroup("Show rsync Log (\(run.logLines.count) lines)", isExpanded: $showLog) {
                    logBox.frame(height: 180)
                }
                .padding(.horizontal, 24)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(18)
    }

    private var logBox: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Output Log").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(run.logLines.joined(separator: "\n"), forType: .string)
                    copiedLog = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedLog = false }
                } label: {
                    Label(copiedLog ? "Copied" : "Copy Log", systemImage: copiedLog ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .disabled(run.logLines.isEmpty)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(run.logLines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.caption.monospaced())
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .textSelection(.enabled)
                .padding(8)
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            if run.isActive {
                Button("Cancel Sync", role: .destructive) {
                    model.syncManager.cancel(profileID: profile.id)
                }
                Spacer()
                Button("Hide") { dismiss() }
            } else if case .reviewing = run.phase, let plan = currentPlan {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Re-Scan") {
                    editablePlan = nil
                    run = model.syncManager.start(profile: profile, previewOnly: true, autoApplyIfClean: false)
                }
                Spacer()
                if !plan.unresolvedConflicts.isEmpty {
                    Text("\(plan.unresolvedConflicts.count) unresolved conflict\(plan.unresolvedConflicts.count == 1 ? "" : "s")")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Button("Apply Sync") {
                    model.syncManager.apply(plan: plan, profile: profile, run: run)
                }
                .keyboardShortcut(.defaultAction)
                .prominentGlassButtonStyle()
                .disabled(!plan.unresolvedConflicts.isEmpty || !plan.hasChanges)
            } else {
                Button("Run Again") {
                    editablePlan = nil
                    run = model.syncManager.start(profile: profile, previewOnly: profile.alwaysPreview, autoApplyIfClean: !profile.alwaysPreview)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .prominentGlassButtonStyle()
            }
        }
        .padding(14)
    }

    // MARK: Helpers

    private func filteredItems(in plan: SyncPlan) -> [SyncPlanItem] {
        plan.items.filter { item in
            switch filter {
            case .all: return true
            case .conflicts: return item.change.isConflict
            case .transfers: return !item.change.isConflict && !item.change.isDeletion
            case .deletes: return item.change.isDeletion
            }
        }
    }

    private func filterLabel(_ f: Filter, in plan: SyncPlan) -> String {
        switch f {
        case .all: return "All (\(plan.items.count))"
        case .conflicts: return "Conflicts (\(plan.conflicts.count))"
        case .transfers: return "Transfers (\(plan.items.filter { !$0.change.isConflict && !$0.change.isDeletion }.count))"
        case .deletes: return "Deletes (\(plan.items.filter { $0.change.isDeletion }.count))"
        }
    }

    private func resolveAllConflicts(_ action: SyncItemAction) {
        guard var plan = editablePlan ?? run.plan else { return }
        for i in plan.items.indices where plan.items[i].change.isConflict {
            let item = plan.items[i]
            switch action {
            case .copyToDest:
                plan.items[i].action = item.source != nil ? .copyToDest : .deleteOnDest
            case .copyToSource:
                plan.items[i].action = item.destination != nil ? .copyToSource : .deleteOnSource
            case .keepBoth:
                if item.source != nil && item.destination != nil {
                    plan.items[i].action = .keepBoth
                } else if item.source != nil {
                    plan.items[i].action = .copyToDest
                } else if item.destination != nil {
                    plan.items[i].action = .copyToSource
                }
            default:
                plan.items[i].action = action
            }
        }
        editablePlan = plan
    }

    private func icon(for item: SyncPlanItem) -> String {
        if item.change.isConflict { return "exclamationmark.triangle.fill" }
        switch item.action {
        case .copyToDest: return "arrow.right.circle.fill"
        case .copyToSource: return "arrow.left.circle.fill"
        case .deleteOnDest, .deleteOnSource: return "trash.circle.fill"
        case .keepBoth: return "doc.on.doc.fill"
        case .skip: return "minus.circle"
        case .unresolved: return "questionmark.circle.fill"
        }
    }

    private func tint(for item: SyncPlanItem) -> Color {
        if item.change.isConflict { return item.action == .unresolved ? .orange : .yellow }
        switch item.action {
        case .copyToDest: return .blue
        case .copyToSource: return .green
        case .deleteOnDest, .deleteOnSource: return .red
        case .keepBoth: return .purple
        case .skip, .unresolved: return .secondary
        }
    }

    private func changeDescription(_ change: SyncChangeKind) -> String {
        switch change {
        case .addToDest: "New on \(profile.sourceTarget.displayName)"
        case .updateDest: "Updated on \(profile.sourceTarget.displayName)"
        case .deleteOnDest: "Deleted on \(profile.sourceTarget.displayName)"
        case .addToSource: "New on \(profile.destinationTarget.displayName)"
        case .updateSource: "Updated on \(profile.destinationTarget.displayName)"
        case .deleteOnSource: "Deleted on \(profile.destinationTarget.displayName)"
        case .conflict(let reason): reason.title
        }
    }

    private func actionBadge(_ action: SyncItemAction) -> String {
        switch action {
        case .copyToDest: "→ \(profile.destinationTarget.displayName)"
        case .copyToSource: "← \(profile.sourceTarget.displayName)"
        case .deleteOnDest: "Delete on \(profile.destinationTarget.displayName)"
        case .deleteOnSource: "Delete on \(profile.sourceTarget.displayName)"
        case .keepBoth: "Keep Both"
        case .skip: "Skip"
        case .unresolved: "Unresolved"
        }
    }

    private func metaSummary(_ m: SyncFileFingerprint) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(m.mtime))
        let ts = date.formatted(date: .abbreviated, time: .shortened)
        switch m.kind {
        case .directory: return "folder"
        case .symlink: return "symlink"
        case .file: return "\(m.size.byteString) · \(ts)"
        }
    }
}
