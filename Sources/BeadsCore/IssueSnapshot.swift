import Foundation

public struct Completion: Equatable, Sendable {
    public let closed: Int
    public let total: Int

    public init(closed: Int, total: Int) {
        self.closed = closed
        self.total = total
    }

    public var fraction: Double { total == 0 ? 0 : Double(closed) / Double(total) }
}

/// Everything loaded from one beads database at one moment, indexed for the queries the views need.
public struct IssueSnapshot: Sendable {
    /// Sorted by natural id order.
    public let issues: [Issue]
    public let catalog: StatusCatalog
    public let labels: [String]
    public let assignees: [String]
    public let types: [String]
    public let statuses: [String]
    public let priorities: [Int]
    /// Records the data source couldn't turn into issues; they are not in `issues`.
    public let unreadableRecordCount: Int

    private let byID: [IssueID: Issue]
    private let childIDs: [IssueID: [IssueID]]
    private let dependentIDs: [IssueID: [IssueID]]
    private let completionByID: [IssueID: Completion]
    private let blockedReasonByID: [IssueID: BlockedReason]

    public init(issues: [Issue], catalog: StatusCatalog = .builtIn, unreadableRecordCount: Int = 0) {
        let sorted = issues.sorted { $0.id < $1.id }
        let index = Dictionary(sorted.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })

        var children: [IssueID: [IssueID]] = [:]
        var dependents: [IssueID: [IssueID]] = [:]
        for issue in sorted {
            if let parent = issue.parentID, parent != issue.id {
                children[parent, default: []].append(issue.id)
            }
            for dependency in issue.dependencies where dependency.kind == .blocks {
                dependents[dependency.dependsOnID, default: []].append(issue.id)
            }
        }

        // Computed once per load: views ask for progress on many rows on every render.
        var completion: [IssueID: Completion] = [:]
        var memo: [IssueID: Set<IssueID>] = [:]
        var visiting: Set<IssueID> = []
        func descendantIDs(of parent: IssueID) -> Set<IssueID>? {
            if let cached = memo[parent] { return cached }
            guard visiting.insert(parent).inserted else { return nil }
            defer { visiting.remove(parent) }
            var result: Set<IssueID> = []
            for child in children[parent] ?? [] where child != parent {
                guard index[child] != nil else { continue }
                result.insert(child)
                guard let sub = descendantIDs(of: child) else { return nil }
                result.formUnion(sub)
            }
            memo[parent] = result
            return result
        }
        for parent in children.keys {
            let allIDs: [IssueID]
            if let fast = descendantIDs(of: parent) {
                allIDs = Array(fast)
            } else {
                allIDs = Self.descendants(of: parent, childIDs: children, byID: index).map(\.id)
            }
            guard !allIDs.isEmpty else { continue }
            let closed = allIDs.filter { id in
                guard let issue = index[id] else { return false }
                return catalog.category(of: issue.status) == .done
            }.count
            completion[parent] = Completion(closed: closed, total: allIDs.count)
        }

        // Precompute blocked reasons once per load: list/board rows and filters ask on every render.
        var directBlockers: [IssueID: (open: [Issue], external: [String])] = [:]
        var dependencyBlocked: Set<IssueID> = []
        for issue in sorted where catalog.category(of: issue.status) != .done {
            let open = issue.dependencies
                .filter { $0.kind == .blocks && $0.dependsOnID != issue.id }
                .compactMap { index[$0.dependsOnID] }
                .filter { catalog.category(of: $0.status) != .done }
            let external = issue.dependencies
                .filter { $0.kind == .blocks && $0.dependsOnID.rawValue.hasPrefix("external:") }
                .map { String($0.dependsOnID.rawValue.dropFirst("external:".count)) }
            if !open.isEmpty || !external.isEmpty {
                directBlockers[issue.id] = (open, external)
                dependencyBlocked.insert(issue.id)
            }
        }
        var blockedReasons: [IssueID: BlockedReason] = [:]
        for issue in sorted where catalog.category(of: issue.status) != .done {
            let (open, external) = directBlockers[issue.id] ?? ([], [])
            var ancestor: Issue?
            if open.isEmpty && external.isEmpty {
                var seen: Set<IssueID> = [issue.id]
                var next = issue.parentID
                while let pid = next, seen.insert(pid).inserted, let parent = index[pid] {
                    if dependencyBlocked.contains(pid) {
                        ancestor = parent
                        break
                    }
                    next = parent.parentID
                }
            }
            let declared = issue.status == "blocked"
            guard !open.isEmpty || !external.isEmpty || ancestor != nil || declared else { continue }
            let kind: BlockedReason.Kind = if !open.isEmpty || ancestor != nil {
                .waitingOnBeads
            } else if !external.isEmpty {
                .waitingOnAnotherProject
            } else {
                .declared
            }
            let resolvedBlockers = !open.isEmpty ? open : (ancestor.map { [$0] } ?? [])
            blockedReasons[issue.id] = BlockedReason(
                kind: kind,
                blockers: resolvedBlockers.sorted { $0.id < $1.id },
                externalCapabilities: external.sorted(),
                isDeclared: declared
            )
        }

        self.issues = sorted
        self.catalog = catalog
        self.unreadableRecordCount = unreadableRecordCount
        byID = index
        childIDs = children
        dependentIDs = dependents
        completionByID = completion
        blockedReasonByID = blockedReasons
        labels = Set(sorted.flatMap(\.labels)).sorted()
        assignees = Set(sorted.compactMap(\.assignee)).sorted()
        types = Set(sorted.map(\.type)).sorted()
        statuses = Set(sorted.map(\.status)).sorted()
        priorities = Set(sorted.map(\.priority)).sorted()
    }

    public func issue(_ id: IssueID) -> Issue? { byID[id] }

    public func category(of issue: Issue) -> StatusCategory { catalog.category(of: issue.status) }

    public func isDone(_ issue: Issue) -> Bool { category(of: issue) == .done }

    /// What bd calls ready: active, not blocked, and not deferred into the future.
    public func isReady(_ issue: Issue, now: Date) -> Bool {
        let deferred = issue.deferUntil.map { $0 > now } ?? false
        return category(of: issue) == .active && !deferred && !isBlocked(issue)
    }

    public func children(of id: IssueID) -> [Issue] {
        (childIDs[id] ?? []).compactMap { byID[$0] }
    }

    /// Issues that list `id` as a blocker.
    public func dependents(of id: IssueID) -> [Issue] {
        (dependentIDs[id] ?? []).compactMap { byID[$0] }
    }

    /// Nearest parent first. Stops at missing parents and at cycles.
    public func ancestors(of issue: Issue) -> [Issue] {
        var result: [Issue] = []
        var seen: Set<IssueID> = [issue.id]
        var next = issue.parentID
        while let id = next, seen.insert(id).inserted, let parent = byID[id] {
            result.append(parent)
            next = parent.parentID
        }
        return result
    }

    public func isDescendant(_ issue: Issue, of ancestorID: IssueID) -> Bool {
        ancestors(of: issue).contains { $0.id == ancestorID }
    }

    /// All descendants, breadth first, cycle safe.
    public func descendants(of id: IssueID) -> [Issue] {
        Self.descendants(of: id, childIDs: childIDs, byID: byID)
    }

    private static func descendants(
        of id: IssueID,
        childIDs: [IssueID: [IssueID]],
        byID: [IssueID: Issue]
    ) -> [Issue] {
        var result: [Issue] = []
        var seen: Set<IssueID> = [id]
        var queue = childIDs[id] ?? []
        var position = 0
        while position < queue.count {
            let next = queue[position]
            position += 1
            guard seen.insert(next).inserted, let issue = byID[next] else { continue }
            result.append(issue)
            queue.append(contentsOf: childIDs[next] ?? [])
        }
        return result
    }

    /// Blockers present in this snapshot, finished or not.
    public func blockers(of issue: Issue) -> [Issue] {
        issue.dependencies
            .filter { $0.kind == .blocks && $0.dependsOnID != issue.id }
            .compactMap { byID[$0.dependsOnID] }
    }

    /// Blockers that have not reached the done category. Unknown local ids don't block.
    public func openBlockers(of issue: Issue) -> [Issue] {
        blockers(of: issue).filter { !isDone($0) }
    }

    /// Cross-project dependencies (`external:<project>:<capability>`). bd treats them as
    /// blocking until the other project ships, which this snapshot can't see.
    public func externalBlockers(of issue: Issue) -> [IssueID] {
        issue.dependencies
            .filter { $0.kind == .blocks && $0.dependsOnID.rawValue.hasPrefix("external:") }
            .map(\.dependsOnID)
    }

    private func hasDependencyBlocker(_ issue: Issue) -> Bool {
        !isDone(issue) && (!openBlockers(of: issue).isEmpty || !externalBlockers(of: issue).isEmpty)
    }

    /// The nearest unfinished ancestor blocked by an open or external `blocks` dependency.
    /// bd propagates dependency blocking down the parent-child tree.
    public func blockedAncestor(of issue: Issue) -> Issue? {
        guard !isDone(issue) else { return nil }
        return ancestors(of: issue).first(where: hasDependencyBlocker)
    }

    public func isBlocked(_ issue: Issue) -> Bool {
        if let cached = byID[issue.id],
           cached.status == issue.status,
           cached.parentID == issue.parentID,
           cached.dependencies == issue.dependencies {
            return blockedReasonByID[issue.id] != nil
        }
        guard !isDone(issue) else { return false }
        return issue.status == "blocked"
            || !openBlockers(of: issue).isEmpty
            || !externalBlockers(of: issue).isEmpty
            || blockedAncestor(of: issue) != nil
    }

    public func blockedReason(for id: IssueID) -> BlockedReason? {
        blockedReasonByID[id]
    }

    /// The same snapshot with one bead replaced. Indexes are rebuilt, so blocked flags and
    /// completion stay consistent; it's cheap enough to do on a keystroke.
    public func replacing(_ issue: Issue) -> IssueSnapshot {
        guard byID[issue.id] != nil else { return self }
        return IssueSnapshot(
            issues: issues.map { $0.id == issue.id ? issue : $0 },
            catalog: catalog,
            unreadableRecordCount: unreadableRecordCount
        )
    }

    /// Replaces several issues in a single snapshot rebuild.
    public func replacing(_ replacements: [Issue]) -> IssueSnapshot {
        let byReplacement = Dictionary(
            replacements.filter { byID[$0.id] != nil }.map { ($0.id, $0) },
            uniquingKeysWith: { _, last in last }
        )
        guard !byReplacement.isEmpty else { return self }
        return IssueSnapshot(
            issues: issues.map { byReplacement[$0.id] ?? $0 },
            catalog: catalog,
            unreadableRecordCount: unreadableRecordCount
        )
    }

    public func progress(of id: IssueID) -> Completion? {
        completionByID[id]
    }
}
