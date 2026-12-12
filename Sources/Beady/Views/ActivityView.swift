import AppKit
import BeadsCore
import BeadsPresentation
import SwiftUI

/// Separate Activity window: a read-only, filterable log of syncs, changes, and failures
/// persisted locally in ~/Library/Application Support/Beady/activity.jsonl.
struct ActivityWindow: View {
    let session: AppSession
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        ActivityView(
            log: session.activityLog,
            model: session.model,
            remote: session.model?.sharingState?.remote,
            ui: session.ui,
            onUndoJournal: { record in session.undo(record) },
            onClose: { dismissWindow(id: "activity") }
        )
        .frame(minWidth: 700, minHeight: 440)
        .themed(session.themes)
    }
}

struct ActivityView: View {
    @Environment(\.theme) private var theme
    let log: AppActivityLog
    let model: WorkspaceModel?
    var remote: DoltRemote? = nil
    @Bindable var ui: WorkspaceUI
    let onUndoJournal: (ChangeRecord) -> Void
    var onClose: (() -> Void)?

    private var activeWorkspacePath: String? {
        ui.activityShowsAllWorkspaces ? nil : ui.currentWorkspacePath
    }

    private var sections: [AppLogSession] {
        log.sections(
            view: ui.activityView,
            workspacePath: activeWorkspacePath,
            searchText: ui.activitySearchText
        )
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detailPane
        }
        .background(theme.background)
        // Escape closes the Activity window, matching DependencyGraphView.
        .background {
            if let onClose {
                Button("Close", action: onClose)
                    .keyboardShortcut(.cancelAction)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Activity")
                .font(.headline)
                .padding(.horizontal, 12)
                .padding(.top, 14)

            VStack(alignment: .leading, spacing: 2) {
                ForEach(AppLogView.allCases) { view in
                    sidebarRow(view)
                }
            }
            .padding(.horizontal, 8)

            if ui.currentWorkspacePath != nil {
                Divider()
                    .padding(.horizontal, 12)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Scope")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.secondaryText)
                    Picker("Scope", selection: $ui.activityShowsAllWorkspaces) {
                        Text("This Workspace").tag(false)
                        Text("All Workspaces").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.radioGroup)
                }
                .padding(.horizontal, 12)
            }

            Spacer()
        }
        .frame(width: 196)
        .frame(maxHeight: .infinity)
        .background(theme.surface)
    }

    private func sidebarRow(_ view: AppLogView) -> some View {
        let isSelected = ui.activityView == view
        let count = log.count(for: view, workspacePath: activeWorkspacePath)
        let isAlertBadge = (view == .failedSyncs || view == .failures) && count > 0

        return Button {
            ui.activityView = view
        } label: {
            HStack(spacing: 8) {
                Image(systemName: view.symbol)
                    .foregroundStyle(isAlertBadge ? theme.blocked : (isSelected ? theme.accent : theme.secondaryText))
                    .frame(width: 16)
                Text(verbatim: view.title)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if count > 0 {
                    Text(verbatim: "\(count)")
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .foregroundStyle(isAlertBadge ? .white : theme.secondaryText)
                        .background(
                            isAlertBadge ? theme.blocked : theme.border.opacity(0.6),
                            in: Capsule()
                        )
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? theme.selection : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var detailPane: some View {
        VStack(spacing: 0) {
            header
            if let remote {
                Divider()
                remoteBanner(remote)
            }
            Divider()
            content
            Divider()
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: ui.activityView.title)
                    .font(.headline)
                Text("Read-only log of saves, syncs, and workspace changes.")
                    .font(.caption)
                    .foregroundStyle(theme.secondaryText)
            }
            Spacer(minLength: 12)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(theme.secondaryText)
                TextField("Filter log", text: $ui.activitySearchText)
                    .textFieldStyle(.plain)
                    .frame(width: 190)
                if !ui.activitySearchText.isEmpty {
                    Button {
                        ui.activitySearchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(theme.secondaryText)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear filter")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(theme.surface, in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(theme.border, lineWidth: 1)
            )
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func remoteBanner(_ remote: DoltRemote) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "externaldrive.connected.to.line.below")
                .foregroundStyle(theme.secondaryText)
            Text(verbatim: remote.name)
                .font(.caption.weight(.semibold))
            Text(verbatim: remote.displayURL)
                .font(.caption.monospaced())
                .foregroundStyle(theme.secondaryText)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            if remote.isGitHosted {
                Text(verbatim: "refs/dolt/data")
                    .font(.caption2.monospaced())
                    .foregroundStyle(theme.secondaryText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(theme.surface, in: Capsule())
                    .overlay(Capsule().strokeBorder(theme.border, lineWidth: 1))
                    .help("Beads syncs Dolt history to refs/dolt/data on this git remote, separate from your code branches.")
            }
            Spacer()
            if let webURL = remote.webURL {
                Button {
                    NSWorkspace.shared.open(webURL)
                } label: {
                    Label("Open Remote", systemImage: "arrow.up.right.square")
                }
                .buttonStyle(.link)
                .controlSize(.small)
                .help("Open repository in browser (beads sync to refs/dolt/data)")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(theme.surface.opacity(0.6))
    }

    @ViewBuilder
    private var content: some View {
        let currentSections = sections
        if currentSections.isEmpty {
            ContentUnavailableView {
                Label(emptyTitle, systemImage: ui.activityView.symbol)
            } description: {
                Text(emptyDescription)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(currentSections) { section in
                        VStack(alignment: .leading, spacing: 8) {
                            sessionHeader(section)
                            VStack(spacing: 0) {
                                ForEach(Array(section.entries.enumerated()), id: \.element.id) { index, entry in
                                    if index > 0 { Divider() }
                                    entryRow(entry)
                                }
                            }
                            .background(theme.surface, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(theme.border, lineWidth: 1)
                            )
                        }
                    }
                }
                .padding(16)
            }
        }
    }

    private func sessionHeader(_ session: AppLogSession) -> some View {
        HStack(spacing: 8) {
            if session.isCurrent {
                Text("Current session · started \(session.startedAt.formatted(date: .omitted, time: .shortened))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.text)
            } else {
                Text("Session · \(session.startedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.secondaryText)
            }
        }
    }

    private func entryRow(_ entry: AppLogEntry) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol(for: entry.outcome))
                .foregroundStyle(color(for: entry.outcome))
                .frame(width: 18)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(verbatim: entry.summary)
                        .font(.body)
                        .textSelection(.enabled)

                    if entry.isAutomatic {
                        Text("Automatic")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(theme.secondaryText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(theme.background, in: Capsule())
                            .overlay(Capsule().strokeBorder(theme.border, lineWidth: 1))
                    }

                    if activeWorkspacePath == nil || entry.workspacePath != activeWorkspacePath {
                        Text(verbatim: entry.workspaceName)
                            .font(.caption2)
                            .foregroundStyle(theme.secondaryText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(theme.background, in: Capsule())
                    }

                    Spacer(minLength: 8)

                    Text(verbatim: entry.date.formatted(date: .omitted, time: .standard))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(theme.secondaryText)
                }

                if let detail = entry.detail, !detail.isEmpty {
                    Text(verbatim: detail)
                        .font(.callout)
                        .foregroundStyle(entry.outcome == .failed ? theme.blocked : theme.secondaryText)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let remoteDisplay = entry.remoteDisplayURL, entry.remoteWebURL == nil {
                    Text(verbatim: remoteDisplay)
                        .font(.caption.monospaced())
                        .foregroundStyle(theme.secondaryText)
                        .textSelection(.enabled)
                }
            }

            trailingActions(for: entry)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func trailingActions(for entry: AppLogEntry) -> some View {
        let showsBeadButton = entry.issueID != nil && entry.workspacePath == ui.currentWorkspacePath
        let undoRecord = activeJournalUndo(for: entry)
        let webURL = entry.remoteWebURL

        if showsBeadButton || undoRecord != nil || webURL != nil {
            HStack(spacing: 6) {
                if let issueID = entry.issueID, showsBeadButton {
                    Button("Show \(issueID)") {
                        jumpToIssue(IssueID(issueID))
                    }
                    .controlSize(.small)
                }
                if let undoRecord {
                    Button("Undo: turn journal off") {
                        onUndoJournal(undoRecord)
                    }
                    .controlSize(.small)
                    .help("Writes the journal settings back to off, in this workspace's bd config")
                }
                if let webURL {
                    Button {
                        NSWorkspace.shared.open(webURL)
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                    }
                    .buttonStyle(.borderless)
                    .help("Open repository in browser")
                }
            }
        }
    }

    private var footer: some View {
        let sessionCountText = String(localized: "\(log.sessionCount) sessions", comment: "Activity log footer: number of recorded sessions")
        let sizeText = ByteCountFormatter.string(fromByteCount: Int64(log.storedBytes), countStyle: .file)

        return HStack(spacing: 10) {
            Text(verbatim: "\(sessionCountText) · \(sizeText)")
                .font(.caption)
                .foregroundStyle(theme.secondaryText)
                .help("Stored locally in ~/Library/Application Support/Beady/activity.jsonl, trimmed to 10 sessions or 256 KB, and removed if Beady is uninstalled.")
            Spacer()
            Button("Clear Log", role: .destructive) {
                log.clear()
            }
            .controlSize(.small)
            .disabled(log.entries.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func symbol(for outcome: AppLogEntry.Outcome) -> String {
        switch outcome {
        case .succeeded: "checkmark.circle.fill"
        case .failed: "xmark.octagon.fill"
        case .stopped: "stop.circle"
        }
    }

    private func color(for outcome: AppLogEntry.Outcome) -> Color {
        switch outcome {
        case .succeeded: theme.color(.done)
        case .failed: theme.blocked
        case .stopped: theme.secondaryText
        }
    }

    private var emptyTitle: LocalizedStringKey {
        if !ui.activitySearchText.isEmpty { return "No Matching Activity" }
        return switch ui.activityView {
        case .all: "No Activity Yet"
        case .syncs: "No Syncs Recorded"
        case .failedSyncs: "No Failed Syncs"
        case .changes: "No Changes Recorded"
        case .failures: "No Failures Recorded"
        }
    }

    private var emptyDescription: LocalizedStringKey {
        if !ui.activitySearchText.isEmpty {
            return "Clear the search filter or widen the workspace scope."
        }
        return switch ui.activityView {
        case .all: "Syncs, bead edits, and backups appear here as you work."
        case .syncs: "Manual and automatic syncs with a remote appear here."
        case .failedSyncs: "Sync failures and conflicts appear here when they occur."
        case .changes: "Bead edits, backups, and workspace settings changes appear here."
        case .failures: "Failed writes and sync errors appear here."
        }
    }

    private func jumpToIssue(_ id: IssueID) {
        model?.selection = id
        ui.follow(selection: id)
        if let mainWindow = NSApp.windows.first(where: { window in
            let id = window.identifier?.rawValue ?? ""
            return !id.contains("activity") && !id.contains("dependencies") && window.canBecomeMain
        }) {
            mainWindow.makeKeyAndOrderFront(nil)
        }
    }

    private func activeJournalUndo(for entry: AppLogEntry) -> ChangeRecord? {
        guard entry.sessionID == log.sessionID,
              entry.kind == .workspace,
              entry.outcome == .succeeded,
              entry.workspacePath == ui.currentWorkspacePath,
              let model else { return nil }
        return model.activity.first { record in
            record.undo != nil && record.summary == entry.summary
        }
    }
}
