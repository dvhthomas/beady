import BeadsCore
import Foundation

/// BeadsCore's `BeadsStore` port, implemented entirely through `BDGateway`. bd stays the authority
/// on its own storage (embedded or server Dolt, migrations), so nothing reads Dolt tables directly.
/// Only `ChangeRunner` should call `apply`; it wraps it in validation, conflict checks and verification.
public struct BDStore: BeadsStore {
    private final class CatalogCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entry: (catalog: StatusCatalog, fetchedAt: Date)?

        func get(ttl: TimeInterval, now: Date) -> StatusCatalog? {
            lock.withLock {
                guard let entry, now.timeIntervalSince(entry.fetchedAt) < ttl else { return nil }
                return entry.catalog
            }
        }

        func set(_ catalog: StatusCatalog, now: Date) {
            lock.withLock { entry = (catalog, now) }
        }
    }

    public let gateway: BDGateway
    private let catalogTTL: TimeInterval
    private let now: @Sendable () -> Date
    private let catalogCache = CatalogCache()

    public init(
        gateway: BDGateway,
        catalogTTL: TimeInterval = 300,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.gateway = gateway
        self.catalogTTL = catalogTTL
        self.now = now
    }

    public func loadSnapshot() async throws -> IssueSnapshot {
        // Sequential on purpose: embedded Dolt serialises access through a file lock.
        let decoded = try decodeIssueList(try await gateway.run(.list))
        let currentTime = now()
        let catalog: StatusCatalog?
        if let cached = catalogCache.get(ttl: catalogTTL, now: currentTime) {
            catalog = cached
        } else if let fetched = (try? await gateway.run(.statuses)).flatMap({ try? BDJSON.decodeStatusCatalog($0) }) {
            catalogCache.set(fetched, now: currentTime)
            catalog = fetched
        } else {
            catalog = nil
        }
        return IssueSnapshot(
            issues: decoded.issues,
            catalog: catalog ?? .builtIn,
            unreadableRecordCount: decoded.unreadableCount
        )
    }

    public func currentIssue(_ id: IssueID) async throws -> Issue? {
        let result = try await gateway.result(of: .show(id))
        guard result.exitCode == 0 else {
            // A missing bead is an answer, not a failure: ChangeRunner's disappeared-issue
            // path depends on the nil. bd has worded it "no issue found matching …" and
            // "Issue … not found" (1.3.2), so accept either; wording that names neither the
            // phrase nor this id stays an error.
            let message = result.stderr.lowercased()
            if message.contains("no issue found")
                || (message.contains("not found") && message.contains(id.rawValue.lowercased())) { return nil }
            throw BDGateway.failure(result)
        }
        return try decodeIssueList(result.stdout).issues.first { $0.id == id }
    }

    public func issuesCreated(titled title: String, since: Date) async throws -> [Issue] {
        try decodeIssueList(try await gateway.run(.listTitled(title))).issues
            .filter { $0.title == title && $0.createdAt >= since }
            .sorted { $0.id < $1.id }
    }

    public func apply(_ change: IssueChange) async throws -> IssueID {
        if case .create(let new) = change {
            // bd's own preflight catches things like a parent that doesn't exist.
            _ = try await gateway.run(.create(new, dryRun: true))
            let output = try await gateway.run(.create(new, dryRun: false))
            guard let id = BDJSON.createdID(output) else {
                throw BeadsDataError.unreadableOutput(detail: "bd create didn't report the new issue's id")
            }
            return id
        }
        for command in Self.commands(for: change) {
            _ = try await gateway.run(command)
        }
        return change.issueID!
    }

    public func commandPreview(for change: IssueChange) -> [String] {
        Self.commands(for: change).map(gateway.preview)
    }

    public func changeToken() async -> String {
        gateway.changeToken()
    }

    public func recentActivity(since: Date) async throws -> ActivityLog {
        try await gateway.recentActivity(since: since)
    }

    public func versions(of id: IssueID, limit: Int) async throws -> [IssueVersion] {
        try BDJSON.decodeHistory(try await gateway.run(.history(id, limit: limit)))
    }

    public func backupStatus() async throws -> BackupStatus {
        try BDJSON.decodeBackupStatus(try await gateway.run(.backupStatus))
    }

    public func configureBackup(folder: String) async throws {
        // The folder comes from an open panel today, but the contract is explicit: a relative
        // path would resolve against bd's working directory, not anywhere the user chose.
        guard folder.hasPrefix("/") else {
            throw BeadsDataError.commandFailed(exitCode: 1, message: "backup folder must be an absolute path")
        }
        _ = try await gateway.run(.backupInit(folder))
        _ = try await gateway.run(.backupSync)
    }

    public func syncBackup() async throws {
        _ = try await gateway.run(.backupSync)
    }

    /// Asked once per workspace: a bd older than 1.3 isn't asked about settings it doesn't have.
    public func journalStatus() async -> JournalStatus {
        guard let version = try? BDJSON.decodeVersion(try await gateway.run(.version)) else { return .unsupported(nil) }
        guard version.supportsEventsJournal else { return .unsupported(version) }
        func value(_ key: String) async -> String? {
            try? BDJSON.decodeConfigValue(try await gateway.run(.configGet(key)))
        }
        return .supported(version, JournalSettings(
            isEnabled: await value("events-journal") == "true",
            retainDays: await value("events-journal-retain-days").flatMap { Int($0) },
            retainRows: await value("events-journal-retain-rows").flatMap { Int($0) }
        ))
    }

    /// bd exits 1 when the checkpoint has been pruned past, with the details on stdout; that is
    /// an answer to act on rather than a failure.
    public func journalRecords(after checkpoint: Int64) async throws -> JournalRead {
        let result = try await gateway.result(of: .eventsTail(since: checkpoint))
        if result.exitCode != 0 {
            guard let read = try? BDJSON.decodeJournal(result.stdout), case .truncated = read else {
                throw BDGateway.failure(result)
            }
            return read
        }
        do {
            return try BDJSON.decodeJournal(result.stdout)
        } catch let failure as BDJSON.DecodingFailure {
            throw BeadsDataError.unreadableOutput(detail: failure.detail)
        }
    }

    public func writeJournalSettings(_ settings: [ConfigSetting]) async throws {
        _ = try await gateway.run(.configSet(settings))
    }

    public func journalCommandPreview(_ settings: [ConfigSetting]) -> [String] {
        [gateway.preview(.configSet(settings))]
    }

    // MARK: Sharing (plan 0006)

    public func sharingFacts() async throws -> SharingFacts {
        let remotes: [DoltRemote]
        do {
            remotes = try BDJSON.decodeRemotes(try await gateway.run(.remoteList))
        } catch let failure as BDJSON.DecodingFailure {
            throw BeadsDataError.unreadableOutput(detail: failure.detail)
        }
        let localOnly = (try? BDJSON.decodeConfigValue(try await gateway.run(.configGet("dolt.local-only")))) == "true"
        // Without bd's word on the storage, assume the kind where the least is offered.
        let storage = (try? BDJSON.decodeContext(try await gateway.run(.context)))?.storage ?? .other("")
        // The one step that goes to the network, and only when there is somewhere to go.
        var peers: [PeerStatus] = []
        if !remotes.isEmpty, !localOnly {
            peers = (try? BDJSON.decodePeers(try await gateway.run(.peerStatus))) ?? []
        }
        return SharingFacts(remotes: remotes, peers: peers, isLocalOnly: localOnly, storage: storage)
    }

    public func workspaceSetup() async -> WorkspaceSetup {
        WorkspaceSetup(
            context: try? BDJSON.decodeContext(try await gateway.run(.context)),
            checkouts: (try? BDJSON.decodeCheckouts(try await gateway.run(.worktrees))) ?? [],
            hooks: (try? BDJSON.decodeHooks(try await gateway.run(.hooks))) ?? [],
            exportsIssuesFile: (try? BDJSON.decodeConfigValue(try await gateway.run(.configGet("export.auto")))).map { $0 == "true" }
        )
    }

    public func gitOriginURL() async -> String? {
        await gateway.gitOriginURL()
    }

    /// bd's exit status is part of the answer here, so a non-zero one is decoded, not thrown.
    public func sync() async throws -> SyncOutcome {
        BDJSON.decodeSyncOutcome(try await gateway.result(of: .sync))
    }

    public func perform(_ step: SharingStep) async throws {
        _ = try await gateway.run(Self.command(for: step))
    }

    public func commandPreview(for step: SharingStep) -> String {
        gateway.preview(Self.command(for: step))
    }

    static func command(for step: SharingStep) -> BDCommand {
        switch step {
        case .addRemote(let name, let url, let allowGitOrigin): .remoteAdd(name: name, url: url, allowGitOrigin: allowGitOrigin)
        case .publish: .push
        case .sync: .sync
        case .settleConflict(let side): .pull(keeping: side)
        }
    }

    /// The bd commands a change runs, in order.
    static func commands(for change: IssueChange) -> [BDCommand] {
        switch change {
        case .edit(let id, let edit):
            return [.updateFields(id, edit)]
        case .setStatus(let id, let from, let to, let reason):
            if to == "closed" { return [.close(id, reason: reason)] }
            if from == "closed" {
                return to == "open" ? [.reopen(id, reason: reason)] : [.reopen(id, reason: reason), .setStatus(id, to)]
            }
            return [.setStatus(id, to)]
        case .setParent(let id, _, let to):
            return [.setParent(id, to)]
        case .setMark(let id, let mark, let on):
            return [on ? .addLabel(id, mark.label) : .removeLabel(id, mark.label)]
        case .setBlocker(let id, let blocker, let on):
            return [on ? .addBlocker(id, blocker: blocker) : .removeBlocker(id, blocker: blocker)]
        case .create(let new):
            return [.create(new, dryRun: true), .create(new, dryRun: false)]
        }
    }

    private func decodeIssueList(_ data: Data) throws -> BDJSON.DecodedIssues {
        do {
            return try BDJSON.decodeIssueList(data)
        } catch let failure as BDJSON.DecodingFailure {
            throw BeadsDataError.unreadableOutput(detail: failure.detail)
        }
    }
}
