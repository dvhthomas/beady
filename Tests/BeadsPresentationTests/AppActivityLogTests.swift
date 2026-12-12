import BeadsCore
import BeadsPresentation
import Foundation
import Testing

@MainActor
@Suite("App activity log")
struct AppActivityLogTests {
    private func makeEntry(
        sessionID: UUID = UUID(),
        sessionStartedAt: Date = t0,
        offset: TimeInterval = 0,
        workspaceName: String = "demo",
        workspacePath: String = "/tmp/demo",
        kind: AppLogEntry.Kind = .change,
        outcome: AppLogEntry.Outcome = .succeeded,
        summary: String = "Entry",
        detail: String? = nil,
        issueID: String? = nil,
        remoteName: String? = nil,
        remoteURL: String? = nil,
        isAutomatic: Bool = false
    ) -> AppLogEntry {
        AppLogEntry(
            sessionID: sessionID,
            sessionStartedAt: sessionStartedAt,
            date: sessionStartedAt.addingTimeInterval(offset),
            workspaceName: workspaceName,
            workspacePath: workspacePath,
            kind: kind,
            outcome: outcome,
            summary: summary,
            detail: detail,
            issueID: issueID,
            remoteName: remoteName,
            remoteURL: remoteURL,
            isAutomatic: isAutomatic
        )
    }

    @Test("built-in filter views classify syncs, failed syncs, changes, and failures")
    func filterViews() {
        let s = UUID()
        let syncOK = makeEntry(sessionID: s, kind: .sync, outcome: .succeeded, summary: "Synced")
        let syncFail = makeEntry(sessionID: s, kind: .sync, outcome: .failed, summary: "Sync failed")
        let syncStop = makeEntry(sessionID: s, kind: .sync, outcome: .stopped, summary: "Stopped")
        let shareFail = makeEntry(sessionID: s, kind: .sharing, outcome: .failed, summary: "Share failed")
        let changeOK = makeEntry(sessionID: s, kind: .change, outcome: .succeeded, summary: "Edited")
        let changeFail = makeEntry(sessionID: s, kind: .change, outcome: .failed, summary: "Edit failed")
        let backupOK = makeEntry(sessionID: s, kind: .backup, outcome: .succeeded, summary: "Backed up")
        let workspaceOK = makeEntry(sessionID: s, kind: .workspace, outcome: .succeeded, summary: "Journal on")

        let all = [syncOK, syncFail, syncStop, shareFail, changeOK, changeFail, backupOK, workspaceOK]

        #expect(all.filter { AppLogView.all.matches($0) }.count == 8)
        #expect(all.filter { AppLogView.syncs.matches($0) }.map(\.summary) == ["Synced", "Sync failed", "Stopped", "Share failed"])
        #expect(all.filter { AppLogView.failedSyncs.matches($0) }.map(\.summary) == ["Sync failed", "Share failed"])
        #expect(all.filter { AppLogView.changes.matches($0) }.map(\.summary) == ["Edited", "Edit failed", "Backed up", "Journal on"])
        #expect(all.filter { AppLogView.failures.matches($0) }.map(\.summary) == ["Sync failed", "Share failed", "Edit failed"])
    }

    @Test("sections order the current session first, then newer-to-older sessions, with workspace scoping and search")
    func sectionsGroupingAndFiltering() {
        let current = UUID()
        let older = UUID()
        let oldest = UUID()

        let entries = [
            makeEntry(sessionID: oldest, sessionStartedAt: t0.addingTimeInterval(-7200), offset: 10, workspaceName: "alpha", workspacePath: "/alpha", kind: .sync, outcome: .failed, summary: "Sync with origin", detail: "timeout"),
            makeEntry(sessionID: older, sessionStartedAt: t0.addingTimeInterval(-3600), offset: 20, workspaceName: "beta", workspacePath: "/beta", kind: .sync, outcome: .succeeded, summary: "Synced with origin", remoteName: "origin", remoteURL: "https://github.com/org/beta.git"),
            makeEntry(sessionID: current, sessionStartedAt: t0, offset: 5, workspaceName: "alpha", workspacePath: "/alpha", kind: .change, outcome: .succeeded, summary: "Edit a-1", issueID: "a-1"),
            makeEntry(sessionID: current, sessionStartedAt: t0, offset: 15, workspaceName: "alpha", workspacePath: "/alpha", kind: .sync, outcome: .failed, summary: "Sync with origin", detail: "Could not resolve host"),
        ]

        let allSections = AppActivityLogPolicy.sections(from: entries, currentSessionID: current, view: .all, workspacePath: nil, searchText: "")
        #expect(allSections.map(\.id) == [current, older, oldest])
        #expect(allSections.first?.isCurrent == true)
        #expect(allSections.first?.entries.map(\.summary) == ["Sync with origin", "Edit a-1"])

        let alphaOnly = AppActivityLogPolicy.sections(from: entries, currentSessionID: current, view: .failedSyncs, workspacePath: "/alpha", searchText: "resolve")
        #expect(alphaOnly.count == 1)
        #expect(alphaOnly.first?.entries.map(\.detail) == ["Could not resolve host"])
    }

    @Test("trimming drops whole oldest sessions when maxSessions is exceeded")
    func trimBySessions() {
        let s1 = UUID()
        let s2 = UUID()
        let s3 = UUID()
        let entries = [
            makeEntry(sessionID: s1, sessionStartedAt: t0.addingTimeInterval(-200), offset: 1, summary: "s1-a"),
            makeEntry(sessionID: s1, sessionStartedAt: t0.addingTimeInterval(-200), offset: 2, summary: "s1-b"),
            makeEntry(sessionID: s2, sessionStartedAt: t0.addingTimeInterval(-100), offset: 1, summary: "s2-a"),
            makeEntry(sessionID: s3, sessionStartedAt: t0, offset: 1, summary: "s3-a"),
        ]

        let trimmed = AppActivityLogPolicy.trim(
            entries: entries,
            encodedLineBytes: { _ in 100 },
            maxSessions: 2,
            maxBytes: 10_000
        )

        #expect(Set(trimmed.map(\.sessionID)) == [s2, s3])
        #expect(trimmed.map(\.summary) == ["s3-a", "s2-a"])
    }

    @Test("trimming drops whole oldest sessions first when maxBytes is exceeded, and trims single-session overflow oldest-first")
    func trimByBytes() {
        let s1 = UUID()
        let s2 = UUID()
        let multi = [
            makeEntry(sessionID: s1, sessionStartedAt: t0.addingTimeInterval(-100), offset: 1, summary: "old-1"),
            makeEntry(sessionID: s1, sessionStartedAt: t0.addingTimeInterval(-100), offset: 2, summary: "old-2"),
            makeEntry(sessionID: s2, sessionStartedAt: t0, offset: 1, summary: "new-1"),
        ]
        let droppedSession = AppActivityLogPolicy.trim(
            entries: multi,
            encodedLineBytes: { _ in 100 },
            maxSessions: 10,
            maxBytes: 150
        )
        #expect(droppedSession.map(\.summary) == ["new-1"])

        let single = [
            makeEntry(sessionID: s2, sessionStartedAt: t0, offset: 1, summary: "first"),
            makeEntry(sessionID: s2, sessionStartedAt: t0, offset: 2, summary: "second"),
            makeEntry(sessionID: s2, sessionStartedAt: t0, offset: 3, summary: "third"),
        ]
        let trimmedSingle = AppActivityLogPolicy.trim(
            entries: single,
            encodedLineBytes: { _ in 100 },
            maxSessions: 10,
            maxBytes: 150
        )
        #expect(trimmedSingle.map(\.summary) == ["third"])
    }

    @Test("JSONL persistence strips credentials, survives corrupt lines, reloads across sessions, and clears cleanly")
    func persistenceAndClearing() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("beady-log-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("activity.jsonl")

        let firstSession = UUID()
        let log1 = AppActivityLog(fileURL: fileURL, sessionID: firstSession, sessionStartedAt: t0)
        log1.append(
            AppLogEvent(
                date: t0.addingTimeInterval(5),
                kind: .sync,
                outcome: .failed,
                summary: "Sync with origin",
                detail: "401 Unauthorized",
                remoteName: "origin",
                remoteURL: "git+https://x-access-token:ghp_secret@github.com/org/repo.git",
                isAutomatic: true
            ),
            workspaceName: "demo",
            workspacePath: "/tmp/demo"
        )
        #expect(log1.storedBytes > 0)
        let rawText = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(!rawText.contains("ghp_secret"))
        #expect(rawText.contains("https://github.com/org/repo.git"))

        // Append a corrupt line to ensure resilience on reload.
        try (rawText + "{not valid json\n").write(to: fileURL, atomically: true, encoding: .utf8)

        let secondSession = UUID()
        let log2 = AppActivityLog(fileURL: fileURL, sessionID: secondSession, sessionStartedAt: t0.addingTimeInterval(60))
        #expect(log2.entries.count == 1)
        #expect(log2.entries.first?.sessionID == firstSession)
        #expect(log2.entries.first?.remoteWebURL == URL(string: "https://github.com/org/repo"))
        #expect(log2.hasFailedSyncInCurrentSession(workspacePath: "/tmp/demo") == false)

        log2.append(
            AppLogEvent(date: t0.addingTimeInterval(65), kind: .sync, outcome: .failed, summary: "Sync with origin"),
            workspaceName: "demo",
            workspacePath: "/tmp/demo"
        )
        #expect(log2.hasFailedSyncInCurrentSession(workspacePath: "/tmp/demo") == true)
        #expect(log2.sessionCount == 2)

        log2.clear()
        #expect(log2.entries.isEmpty)
        #expect(log2.storedBytes == 0)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test("in-memory log with nil fileURL writes nothing to disk")
    func nilFileURL() {
        let log = AppActivityLog(fileURL: nil, sessionID: UUID(), sessionStartedAt: t0)
        log.append(
            AppLogEvent(date: t0, kind: .change, outcome: .succeeded, summary: "Create demo-1", issueID: "demo-1"),
            workspaceName: "demo",
            workspacePath: "/tmp/demo"
        )
        #expect(log.entries.count == 1)
        #expect(log.count(for: .changes, workspacePath: "/tmp/demo") == 1)
    }

    @Test("WorkspaceModel emits AppLogEvents for manual sync, automatic sync, failures, conflicts, edits, and backups")
    func workspaceModelEmission() async {
        let origin = DoltRemote(name: "origin", url: "git+https://github.com/org/repo.git")
        let store = StubStore([makeIssue("a")])
        store.sharing = SharingFacts(
            remotes: [origin],
            peers: [PeerStatus(name: "origin", isReachable: true, ahead: 1, behind: 0)],
            isLocalOnly: false,
            storage: .embedded
        )
        store.sharingAfterAction = SharingFacts(
            remotes: [origin],
            peers: [PeerStatus(name: "origin", isReachable: true, ahead: 0, behind: 0)],
            isLocalOnly: false,
            storage: .embedded
        )
        store.syncOutcomes = [.synced, .synced, .failed("offline"), .conflict(tables: ["issues"])]

        let clock = Clock(t0)
        var events: [AppLogEvent] = []
        let model = WorkspaceModel(
            title: "engine",
            store: store,
            now: { clock.now },
            syncCadence: .everyMinute,
            onLogEvent: { events.append($0) }
        )
        await model.load()
        await model.refreshSharing()

        // 1. Manual sync succeeds.
        await model.syncNow()
        #expect(events.last?.kind == .sync)
        #expect(events.last?.outcome == .succeeded)
        #expect(events.last?.isAutomatic == false)
        #expect(events.last?.remoteURL == origin.url)

        // 2. Automatic sync succeeds (recorded to log even though quiet in model.activity).
        clock.advance(60)
        await model.autoSyncTick()
        #expect(events.last?.kind == .sync)
        #expect(events.last?.outcome == .succeeded)
        #expect(events.last?.isAutomatic == true)
        #expect(model.activity.count == 1, "quiet automatic tick still stays out of session activity")

        // 3. Automatic sync fails.
        clock.advance(60)
        await model.autoSyncTick()
        #expect(events.last?.kind == .sync)
        #expect(events.last?.outcome == .failed)
        #expect(events.last?.isAutomatic == true)
        #expect(events.last?.detail?.contains("offline") == true)

        // 4. Manual sync hits a conflict.
        await model.syncNow()
        #expect(events.last?.kind == .sync)
        #expect(events.last?.outcome == .failed)
        #expect(events.last?.summary == "Sync with origin stopped on a conflict")

        // 5. Bead edit and backup via MemoryStore.
        let memStore = MemoryStore([makeIssue("a")])
        var editEvents: [AppLogEvent] = []
        let editModel = WorkspaceModel(title: "engine", store: memStore, now: { t0 }, onLogEvent: { editEvents.append($0) })
        await editModel.load()
        await editModel.toggleMark(.pinned, on: "a")
        #expect(editEvents.last?.kind == .change)
        #expect(editEvents.last?.outcome == .succeeded)
        #expect(editEvents.last?.issueID == "a")

        _ = await editModel.startBackingUp(to: "/tmp/backups")
        #expect(editEvents.last?.kind == .backup)
        #expect(editEvents.last?.outcome == .succeeded)
        #expect(editEvents.last?.detail == "/tmp/backups")
    }
}
