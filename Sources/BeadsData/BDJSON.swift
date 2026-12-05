import BeadsCore
import Foundation

/// Translates bd's `--json` output into domain values. Unknown fields are ignored, missing
/// optional fields get defaults, and a record that can't be read at all is skipped and
/// counted, so one odd row never hides the whole database.
public enum BDJSON {
    /// `bd backup status --json`. Absent or false `configured` simply means no backup, which is
    /// a state to report rather than an error.
    public static func decodeBackupStatus(_ data: Data) throws -> BackupStatus {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DecodingFailure(detail: "bd backup status didn't return an object")
        }
        let dolt = root["dolt"] as? [String: Any] ?? [:]
        guard dolt["configured"] as? Bool == true, let url = dolt["backup_url"] as? String else {
            return .none
        }
        // bd reports a URL; people think in paths.
        let destination = URL(string: url).flatMap { $0.isFileURL ? $0.path : url } ?? url
        return BackupStatus(
            destination: destination,
            lastSync: parseDate(dolt["last_sync"] as? String),
            databaseSize: (root["database_size"] as? [String: Any])?["human"] as? String
        )
    }

    // MARK: Sharing (plan 0006)

    /// `bd dolt remote list --json`: an array of remotes; empty when there are none.
    public static func decodeRemotes(_ data: Data) throws -> [DoltRemote] {
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw DecodingFailure(detail: "bd dolt remote list didn't return a list")
        }
        return rows.compactMap { row in
            guard let name = row["name"] as? String, let url = row["url"] as? String else { return nil }
            return DoltRemote(name: name, url: url)
        }
    }

    /// `bd federation status --json`: one entry per remote. bd writes -1 for a count it couldn't
    /// work out, which is what a remote with nothing published to it gives.
    public static func decodePeers(_ data: Data) throws -> [PeerStatus] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DecodingFailure(detail: "bd federation status didn't return an object")
        }
        let peers = root["peers"] as? [[String: Any]] ?? []
        return peers.compactMap { peer in
            let status = peer["Status"] as? [String: Any] ?? [:]
            guard let name = status["Peer"] as? String else { return nil }
            func count(_ key: String) -> Int? {
                guard let value = status[key] as? Int, value >= 0 else { return nil }
                return value
            }
            let error = (peer["ReachError"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return PeerStatus(
                name: name,
                isReachable: peer["Reachable"] as? Bool ?? false,
                reachError: error?.isEmpty == false ? error : nil,
                ahead: count("LocalAhead"),
                behind: count("LocalBehind")
            )
        }
    }

    /// What one `bd sync --json` did, from its output and its exit status. bd documents the
    /// statuses 0 to 4; its JSON says the same thing in words, except for 3 and 4, which only
    /// the exit status tells apart from an ordinary failure.
    public static func decodeSyncOutcome(_ result: CommandResult) -> SyncOutcome {
        let root = (try? JSONSerialization.jsonObject(with: result.stdout)) as? [String: Any] ?? [:]
        let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = (root["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? stderr
        switch (result.exitCode, root["status"] as? String) {
        case (_, "conflict"), (2, _):
            return .conflict(tables: root["conflicts"] as? [String] ?? [])
        case (3, _):
            return .busy
        case (4, _):
            return .stuck(message)
        case (0, "ok"):
            return .synced
        case (0, "no-remote"):
            return .noRemote
        case (0, "disabled"):
            return .localOnly
        default:
            if SyncOutcome.isUnrelatedHistory(message) { return .unrelated(message) }
            return .failed(message.isEmpty ? "bd sync exited with status \(result.exitCode)" : message)
        }
    }

    /// `bd bootstrap --dry-run --json`.
    public static func decodeBootstrapPlan(_ data: Data) throws -> BootstrapPlan {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let action = root["action"] as? String else {
            throw DecodingFailure(detail: "bd bootstrap didn't report a plan")
        }
        return BootstrapPlan(
            action: action,
            hasExistingDatabase: root["has_existing"] as? Bool ?? false,
            reason: root["reason"] as? String ?? ""
        )
    }

    /// `bd context --json`. bd answers with an error object where it can't resolve the
    /// repository; that is thrown, and the caller goes without.
    public static func decodeContext(_ data: Data) throws -> WorkspaceContext {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any], root["error"] == nil else {
            throw DecodingFailure(detail: "bd context didn't describe the workspace")
        }
        return WorkspaceContext(
            bdVersion: root["bd_version"] as? String,
            storage: StorageMode(doltMode: root["dolt_mode"] as? String),
            role: root["role"] as? String,
            isWorktree: root["is_worktree"] as? Bool ?? false,
            repoRoot: root["repo_root"] as? String,
            beadsDirectory: root["beads_dir"] as? String,
            isRedirected: root["is_redirected"] as? Bool ?? false
        )
    }

    /// `bd worktree list --json`.
    public static func decodeCheckouts(_ data: Data) throws -> [Checkout] {
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw DecodingFailure(detail: "bd worktree list didn't return a list")
        }
        return rows.compactMap { row in
            guard let path = row["path"] as? String else { return nil }
            return Checkout(
                name: row["name"] as? String ?? URL(fileURLWithPath: path).lastPathComponent,
                path: path,
                branch: row["branch"] as? String ?? "",
                isMain: row["is_main"] as? Bool ?? false
            )
        }
    }

    /// `bd hooks list --json`.
    public static func decodeHooks(_ data: Data) throws -> [GitHook] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["hooks"] as? [[String: Any]] else {
            throw DecodingFailure(detail: "bd hooks list didn't return its hooks")
        }
        return rows.compactMap { row in
            guard let name = row["Name"] as? String else { return nil }
            return GitHook(name: name, isInstalled: row["Installed"] as? Bool ?? false, isOutdated: row["Outdated"] as? Bool ?? false)
        }
    }

    /// `bd history <id> --json`: one entry per Dolt commit, each with a snapshot of the issue.
    /// The commit date is used rather than the issue's `updated_at`, which several commits share.
    public static func decodeHistory(_ data: Data) throws -> [IssueVersion] {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let rows = try? decoder.decode([LenientHistoryCommit].self, from: data) else {
            throw DecodingFailure(detail: "bd history didn't return a list of commits")
        }
        return rows.compactMap { row in
            guard let commit = row.record,
                  let date = parseDate(commit.commitDate),
                  let issue = commit.issue?.record?.toDomain()
            else { return nil }
            return IssueVersion(date: date, issue: issue)
        }
    }

    /// `bd version --json`.
    public static func decodeVersion(_ data: Data) throws -> BeadsVersion {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = root["version"] as? String, let version = BeadsVersion(parsing: text) else {
            throw DecodingFailure(detail: "bd version didn't report a version number")
        }
        return version
    }

    /// `bd config get <key> --json`: the value, as text, whatever the setting's type.
    public static func decodeConfigValue(_ data: Data) throws -> String {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = root["value"] else {
            throw DecodingFailure(detail: "bd config get didn't report a value")
        }
        return "\(value)"
    }

    /// `bd events tail --json`: one record per line, or, for a checkpoint bd has pruned past,
    /// one error object naming the oldest record left. A line that isn't a record is skipped.
    public static func decodeJournal(_ data: Data) throws -> JournalRead {
        let text = String(decoding: data, as: UTF8.self)
        if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           root["code"] as? String == "events_journal_truncated" {
            guard let floor = (root["floor"] as? NSNumber)?.int64Value else {
                throw DecodingFailure(detail: "bd reported a pruned journal without saying what's left")
            }
            return .truncated(floor: floor)
        }
        let records = text.split(separator: "\n").compactMap { line -> JournalRecord? in
            guard let record = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let seq = (record["seq"] as? NSNumber)?.int64Value,
                  let date = parseDate(record["ts"] as? String),
                  let op = record["op"] as? String,
                  let id = record["issue_id"] as? String else { return nil }
            return JournalRecord(seq: seq, date: date, op: op, issueID: IssueID(id), actor: record["actor"] as? String)
        }
        return .records(records)
    }

    public struct DecodingFailure: Error, Equatable {
        public let detail: String
    }

    public struct DecodedIssues: Sendable {
        public let issues: [Issue]
        public let unreadableCount: Int
    }

    public static func decodeIssues(_ data: Data) throws -> [Issue] {
        try decodeIssueList(data).issues
    }

    public static func decodeIssueList(_ data: Data) throws -> DecodedIssues {
        if data.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }) {
            return DecodedIssues(issues: [], unreadableCount: 0)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            let records = try decoder.decode([LenientIssueRecord].self, from: data)
            let issues = records.compactMap { $0.record?.toDomain() }
            return DecodedIssues(issues: issues, unreadableCount: records.count - issues.count)
        } catch {
            throw DecodingFailure(detail: String(describing: error))
        }
    }

    public static func decodeStatusCatalog(_ data: Data) throws -> StatusCatalog {
        do {
            // bd groups statuses under keys like built_in_statuses / custom_statuses.
            let groups = try JSONDecoder().decode([String: LenientStatusList].self, from: data)
            var categories: [String: StatusCategory] = [:]
            for status in groups.values.flatMap(\.statuses) {
                if let category = StatusCategory(rawValue: status.category) {
                    categories[status.name] = category
                }
            }
            return StatusCatalog(categories)
        } catch {
            throw DecodingFailure(detail: String(describing: error))
        }
    }

    /// The id from `bd create --json`, which prints a single issue object.
    public static func createdID(_ data: Data) -> IssueID? {
        let object = try? JSONSerialization.jsonObject(with: data)
        let record = (object as? [String: Any]) ?? (object as? [[String: Any]])?.first
        guard let id = record?["id"] as? String, !id.isEmpty else { return nil }
        return IssueID(id)
    }

    static func parseDate(_ text: String?) -> Date? {
        guard let text, !text.isEmpty else { return nil }
        if let date = try? Date(text, strategy: .iso8601) { return date }
        return try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }
}

/// An array element that is `nil` when it isn't a readable issue record.
private struct LenientIssueRecord: Decodable {
    let record: IssueRecord?

    init(from decoder: Decoder) throws {
        record = try? IssueRecord(from: decoder)
    }
}

private struct LenientHistoryCommit: Decodable {
    let record: HistoryCommitRecord?

    init(from decoder: Decoder) throws {
        record = try? HistoryCommitRecord(from: decoder)
    }
}

private struct HistoryCommitRecord: Decodable {
    let commitDate: String?
    let issue: LenientIssueRecord?

    private enum CodingKeys: String, CodingKey {
        case commitDate = "CommitDate"
        case issue = "Issue"
    }
}

private struct IssueRecord: Decodable {
    let id: String
    let title: String?
    let description: String?
    let notes: String?
    let status: String?
    let priority: Int?
    let issueType: String?
    let assignee: String?
    let owner: String?
    let labels: [String]?
    let createdAt: String?
    let updatedAt: String?
    let startedAt: String?
    let closedAt: String?
    let closeReason: String?
    let deferUntil: String?
    let externalRef: String?
    let commentCount: Int?
    let parent: String?
    let dependencies: [DependencyRecord]?

    func toDomain() -> Issue {
        let id = IssueID(id)
        // A dependency without a target or a type can't be interpreted, so it is dropped.
        let dependencies = (dependencies ?? []).compactMap { record -> Dependency? in
            // `bd list` uses depends_on_id/type; `bd show` nests the target issue with id/dependency_type.
            guard let target = record.dependsOnId ?? record.id, let type = record.type ?? record.dependencyType else {
                return nil
            }
            return Dependency(
                issueID: IssueID(record.issueId ?? id.rawValue),
                dependsOnID: IssueID(target),
                kind: DependencyKind(rawValue: type)
            )
        }
        let parentID = parent.map { IssueID($0) }
            ?? dependencies.first { $0.kind == .parentChild && $0.issueID == id }?.dependsOnID
        let created = BDJSON.parseDate(createdAt) ?? BDJSON.parseDate(updatedAt) ?? .distantPast
        return Issue(
            id: id,
            title: title ?? "(untitled)",
            description: description ?? "",
            notes: notes ?? "",
            status: status ?? "open",
            priority: priority ?? 2,
            type: issueType ?? "task",
            assignee: nonEmpty(assignee),
            owner: nonEmpty(owner),
            labels: labels ?? [],
            createdAt: created,
            updatedAt: BDJSON.parseDate(updatedAt) ?? created,
            startedAt: BDJSON.parseDate(startedAt),
            closedAt: BDJSON.parseDate(closedAt),
            closeReason: nonEmpty(closeReason),
            deferUntil: BDJSON.parseDate(deferUntil),
            parentID: parentID,
            dependencies: dependencies,
            externalRef: nonEmpty(externalRef),
            commentCount: commentCount ?? 0
        )
    }

    private func nonEmpty(_ text: String?) -> String? {
        text.flatMap { $0.isEmpty ? nil : $0 }
    }
}

private struct DependencyRecord: Decodable {
    let issueId: String?
    let dependsOnId: String?
    let type: String?
    let id: String?
    let dependencyType: String?
}

private struct StatusRecord: Decodable {
    let name: String
    let category: String
}

/// Decodes a status array, or nothing for non-array values such as `schema_version`.
private struct LenientStatusList: Decodable {
    let statuses: [StatusRecord]

    init(from decoder: Decoder) throws {
        statuses = (try? [StatusRecord](from: decoder)) ?? []
    }
}
