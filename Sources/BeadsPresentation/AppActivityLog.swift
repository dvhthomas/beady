import BeadsCore
import Foundation
import Observation

/// One persisted entry in Beady's local application activity log (`activity.jsonl`).
public struct AppLogEntry: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case sync
        case sharing
        case change
        case backup
        case workspace
    }

    public enum Outcome: String, Codable, Equatable, Sendable {
        case succeeded
        case failed
        case stopped
    }

    public let id: UUID
    public let sessionID: UUID
    public let sessionStartedAt: Date
    public let date: Date
    public let workspaceName: String
    public let workspacePath: String
    public let kind: Kind
    public let outcome: Outcome
    public let summary: String
    public let detail: String?
    public let issueID: String?
    public let remoteName: String?
    public let remoteURL: String?
    public let isAutomatic: Bool

    public init(
        id: UUID = UUID(),
        sessionID: UUID,
        sessionStartedAt: Date,
        date: Date,
        workspaceName: String,
        workspacePath: String,
        kind: Kind,
        outcome: Outcome,
        summary: String,
        detail: String? = nil,
        issueID: String? = nil,
        remoteName: String? = nil,
        remoteURL: String? = nil,
        isAutomatic: Bool = false
    ) {
        self.id = id
        self.sessionID = sessionID
        self.sessionStartedAt = sessionStartedAt
        self.date = date
        self.workspaceName = workspaceName
        self.workspacePath = workspacePath
        self.kind = kind
        self.outcome = outcome
        self.summary = summary
        self.detail = detail
        self.issueID = issueID
        self.remoteName = remoteName
        self.remoteURL = remoteURL
        self.isAutomatic = isAutomatic
    }

    /// Browsable web URL for the remote, when one can be derived.
    public var remoteWebURL: URL? {
        remoteURL.flatMap(DoltRemote.webURL(for:))
    }

    /// Credential-free display string for the remote URL.
    public var remoteDisplayURL: String? {
        remoteURL.map { DoltRemote(name: remoteName ?? "", url: $0).displayURL }
    }
}

/// An unpersisted log event emitted by a `WorkspaceModel` to be stamped with session and
/// workspace metadata by the session's `AppActivityLog`.
public struct AppLogEvent: Equatable, Sendable {
    public let date: Date
    public let kind: AppLogEntry.Kind
    public let outcome: AppLogEntry.Outcome
    public let summary: String
    public let detail: String?
    public let issueID: IssueID?
    public let remoteName: String?
    public let remoteURL: String?
    public let isAutomatic: Bool

    public init(
        date: Date,
        kind: AppLogEntry.Kind,
        outcome: AppLogEntry.Outcome,
        summary: String,
        detail: String? = nil,
        issueID: IssueID? = nil,
        remoteName: String? = nil,
        remoteURL: String? = nil,
        isAutomatic: Bool = false
    ) {
        self.date = date
        self.kind = kind
        self.outcome = outcome
        self.summary = summary
        self.detail = detail
        self.issueID = issueID
        self.remoteName = remoteName
        self.remoteURL = remoteURL
        self.isAutomatic = isAutomatic
    }
}

/// Built-in filter views for the Activity window.
public enum AppLogView: String, CaseIterable, Identifiable, Sendable {
    case all
    case syncs
    case failedSyncs
    case changes
    case failures

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: String(localized: "All", bundle: .module, comment: "Activity log view")
        case .syncs: String(localized: "Syncs", bundle: .module, comment: "Activity log view")
        case .failedSyncs: String(localized: "Failed Syncs", bundle: .module, comment: "Activity log view")
        case .changes: String(localized: "Changes", bundle: .module, comment: "Activity log view")
        case .failures: String(localized: "Failures", bundle: .module, comment: "Activity log view")
        }
    }

    public var symbol: String {
        switch self {
        case .all: "list.bullet"
        case .syncs: "arrow.triangle.2.circlepath"
        case .failedSyncs: "exclamationmark.triangle"
        case .changes: "pencil.line"
        case .failures: "xmark.octagon"
        }
    }

    public func matches(_ entry: AppLogEntry) -> Bool {
        switch self {
        case .all:
            true
        case .syncs:
            entry.kind == .sync || entry.kind == .sharing
        case .failedSyncs:
            (entry.kind == .sync || entry.kind == .sharing) && entry.outcome == .failed
        case .changes:
            entry.kind == .change || entry.kind == .backup || entry.kind == .workspace
        case .failures:
            entry.outcome == .failed
        }
    }
}

/// Entries grouped under one app-launch session.
public struct AppLogSession: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let startedAt: Date
    public let isCurrent: Bool
    public let entries: [AppLogEntry]

    public init(id: UUID, startedAt: Date, isCurrent: Bool, entries: [AppLogEntry]) {
        self.id = id
        self.startedAt = startedAt
        self.isCurrent = isCurrent
        self.entries = entries
    }
}

/// Pure rules for bounding and grouping the Activity log across sessions.
public enum AppActivityLogPolicy {
    public static let defaultMaxSessions = 10
    public static let defaultMaxBytes = 256 * 1024

    /// Trims entries so at most `maxSessions` sessions and at most `maxBytes` remain.
    /// Oldest whole sessions are dropped first; only if a single session exceeds `maxBytes`
    /// are its oldest individual entries dropped (always keeping at least the newest entry).
    public static func trim(
        entries: [AppLogEntry],
        encodedLineBytes: (AppLogEntry) -> Int,
        maxSessions: Int = defaultMaxSessions,
        maxBytes: Int = defaultMaxBytes
    ) -> [AppLogEntry] {
        guard !entries.isEmpty else { return [] }
        let sessionLimit = max(1, maxSessions)
        let byteLimit = max(0, maxBytes)

        struct SessionBucket {
            let id: UUID
            let startedAt: Date
            let earliestDate: Date
            var entries: [AppLogEntry]
            var bytes: Int
        }

        let grouped = Dictionary(grouping: entries, by: \.sessionID)
        var buckets: [SessionBucket] = grouped.compactMap { id, items in
            guard let first = items.first else { return nil }
            let sorted = items.sorted { $0.date > $1.date }
            let startedAt = items.map(\.sessionStartedAt).min() ?? first.sessionStartedAt
            let earliest = items.map(\.date).min() ?? first.date
            let bytes = sorted.reduce(0) { $0 + encodedLineBytes($1) }
            return SessionBucket(id: id, startedAt: startedAt, earliestDate: earliest, entries: sorted, bytes: bytes)
        }

        // Oldest session first.
        buckets.sort { lhs, rhs in
            if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
            if lhs.earliestDate != rhs.earliestDate { return lhs.earliestDate < rhs.earliestDate }
            return lhs.id.uuidString < rhs.id.uuidString
        }

        var totalBytes = buckets.reduce(0) { $0 + $1.bytes }

        while buckets.count > sessionLimit {
            let removed = buckets.removeFirst()
            totalBytes -= removed.bytes
        }

        while totalBytes > byteLimit && buckets.count > 1 {
            let removed = buckets.removeFirst()
            totalBytes -= removed.bytes
        }

        if buckets.count == 1, totalBytes > byteLimit {
            var bucket = buckets[0]
            while bucket.entries.count > 1 && totalBytes > byteLimit {
                // `entries` is sorted newest-first, so the oldest entry is at the end.
                let dropped = bucket.entries.removeLast()
                totalBytes -= encodedLineBytes(dropped)
            }
            buckets[0] = bucket
        }

        return buckets
            .flatMap(\.entries)
            .sorted { $0.date > $1.date }
    }

    /// Filters and groups log entries by session (current session first, then newest-to-oldest).
    public static func sections(
        from entries: [AppLogEntry],
        currentSessionID: UUID,
        view: AppLogView,
        workspacePath: String?,
        searchText: String
    ) -> [AppLogSession] {
        let tokens = searchText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)

        let filtered = entries.filter { entry in
            guard view.matches(entry) else { return false }
            if let workspacePath, entry.workspacePath != workspacePath { return false }
            guard !tokens.isEmpty else { return true }
            let haystack = [
                entry.summary,
                entry.detail,
                entry.workspaceName,
                entry.issueID,
                entry.remoteName,
                entry.remoteDisplayURL,
            ]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")
            return tokens.allSatisfy { haystack.contains($0) }
        }

        let grouped = Dictionary(grouping: filtered, by: \.sessionID)
        return grouped.compactMap { sessionID, items in
            guard let first = items.first else { return nil }
            let startedAt = items.map(\.sessionStartedAt).min() ?? first.sessionStartedAt
            let sorted = items.sorted { $0.date > $1.date }
            return AppLogSession(
                id: sessionID,
                startedAt: startedAt,
                isCurrent: sessionID == currentSessionID,
                entries: sorted
            )
        }
        .sorted { lhs, rhs in
            if lhs.isCurrent != rhs.isCurrent { return lhs.isCurrent }
            if lhs.startedAt != rhs.startedAt { return lhs.startedAt > rhs.startedAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }
}

/// Locally persisted JSONL activity log bounded by session count and total byte size.
@MainActor
@Observable
public final class AppActivityLog {
    public private(set) var entries: [AppLogEntry]
    public private(set) var storedBytes: Int

    public let sessionID: UUID
    public let sessionStartedAt: Date
    public let fileURL: URL?
    public let maxSessions: Int
    public let maxBytes: Int

    public init(
        fileURL: URL? = nil,
        sessionID: UUID = UUID(),
        sessionStartedAt: Date = Date(),
        maxSessions: Int = AppActivityLogPolicy.defaultMaxSessions,
        maxBytes: Int = AppActivityLogPolicy.defaultMaxBytes
    ) {
        self.fileURL = fileURL
        self.sessionID = sessionID
        self.sessionStartedAt = sessionStartedAt
        self.maxSessions = maxSessions
        self.maxBytes = maxBytes

        let loaded = Self.loadEntries(from: fileURL)
        let trimmed = AppActivityLogPolicy.trim(
            entries: loaded,
            encodedLineBytes: Self.encodedLineByteCount,
            maxSessions: maxSessions,
            maxBytes: maxBytes
        )
        self.entries = trimmed
        self.storedBytes = Self.encodedData(for: trimmed).count
    }

    public func append(_ event: AppLogEvent, workspaceName: String, workspacePath: String) {
        let cleanRemoteURL = event.remoteURL.map(DoltRemote.strippedCredentials(from:))
        let entry = AppLogEntry(
            sessionID: sessionID,
            sessionStartedAt: sessionStartedAt,
            date: event.date,
            workspaceName: workspaceName,
            workspacePath: workspacePath,
            kind: event.kind,
            outcome: event.outcome,
            summary: event.summary,
            detail: event.detail,
            issueID: event.issueID?.rawValue,
            remoteName: event.remoteName,
            remoteURL: cleanRemoteURL,
            isAutomatic: event.isAutomatic
        )
        var next = entries
        next.insert(entry, at: 0)
        let trimmed = AppActivityLogPolicy.trim(
            entries: next,
            encodedLineBytes: Self.encodedLineByteCount,
            maxSessions: maxSessions,
            maxBytes: maxBytes
        )
        entries = trimmed
        persist(trimmed)
    }

    public func clear() {
        entries = []
        storedBytes = 0
        if let fileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    public func sections(view: AppLogView, workspacePath: String?, searchText: String) -> [AppLogSession] {
        AppActivityLogPolicy.sections(
            from: entries,
            currentSessionID: sessionID,
            view: view,
            workspacePath: workspacePath,
            searchText: searchText
        )
    }

    public func count(for view: AppLogView, workspacePath: String?) -> Int {
        entries.reduce(into: 0) { count, entry in
            if let workspacePath, entry.workspacePath != workspacePath { return }
            if view.matches(entry) { count += 1 }
        }
    }

    public var sessionCount: Int {
        Set(entries.map(\.sessionID)).count
    }

    public func hasFailedSyncInCurrentSession(workspacePath: String?) -> Bool {
        entries.contains { entry in
            guard entry.sessionID == sessionID else { return false }
            if let workspacePath, entry.workspacePath != workspacePath { return false }
            return AppLogView.failedSyncs.matches(entry)
        }
    }

    private func persist(_ entries: [AppLogEntry]) {
        let data = Self.encodedData(for: entries)
        storedBytes = data.count
        guard let fileURL else { return }
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }

    private nonisolated static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(iso8601WithFractional.string(from: date))
        }
        return encoder
    }

    private nonisolated static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let date = iso8601WithFractional.date(from: string) ?? iso8601Plain.date(from: string) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO8601 date: \(string)")
        }
        return decoder
    }

    private nonisolated static var iso8601WithFractional: ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }

    private nonisolated static var iso8601Plain: ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }

    private nonisolated static func encodedLineByteCount(_ entry: AppLogEntry) -> Int {
        guard let data = try? makeEncoder().encode(entry) else { return 0 }
        return data.count + 1
    }

    private nonisolated static func encodedData(for entries: [AppLogEntry]) -> Data {
        let encoder = makeEncoder()
        var data = Data()
        for entry in entries {
            guard let line = try? encoder.encode(entry) else { continue }
            data.append(line)
            data.append(0x0A)
        }
        return data
    }

    private nonisolated static func loadEntries(from fileURL: URL?) -> [AppLogEntry] {
        guard let fileURL,
              let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
        let decoder = makeDecoder()
        var decoded: [AppLogEntry] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let entry = try? decoder.decode(AppLogEntry.self, from: data) else {
                continue
            }
            decoded.append(entry)
        }
        return decoded
    }
}
