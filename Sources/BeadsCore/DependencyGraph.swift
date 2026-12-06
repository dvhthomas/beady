import Foundation

/// Where one bead stands in a drawn dependency graph: the starting point the rest is read from.
public enum DependencyStanding: Equatable, Sendable {
    /// It is drawn. `before` beads have to finish first and `after` are waiting on it, at any
    /// distance, counting only what the graph shows.
    case drawn(before: Int, after: Int)
    /// It has dependencies, but the graph as scoped draws none of them. The flags name the
    /// switches that have to change to show them: the view's scope, finished work, or both.
    case hidden(byView: Bool, byFinished: Bool)
    /// Nothing blocks it and nothing waits on it.
    case unconnected
}

/// Every `blocks` dependency in a database, laid out to be read left to right: what can start now
/// on the left, what waits on it further right — the same reading `bd graph` gives.
///
/// Dependency graphs in practice are small and sparse, so this favours being right and easy to
/// follow over being clever about scale.
public struct DependencyGraph: Sendable {
    /// `from` has to finish before `to` can start.
    public struct Edge: Hashable, Sendable {
        public let from: IssueID
        public let to: IssueID
    }

    /// A slot in the layout grid. Columns are layers; rows are assigned per group of work.
    public struct Position: Equatable, Sendable {
        public let column: Int
        public let row: Int
    }

    public let nodes: [Issue]
    public let edges: [Edge]
    /// Groups of beads connected by dependencies, largest first.
    public let components: [[IssueID]]
    /// Beads drawn for chain context that are not themselves in the `limitedTo` scope.
    public let outsideScope: Set<IssueID>

    private let blockers: [IssueID: Set<IssueID>]
    private let dependents: [IssueID: Set<IssueID>]
    private let layers: [IssueID: Int]

    /// `limitedTo` scopes the graph to chains connected to those beads: everything upstream or
    /// downstream of a bead in `visible` stays in the picture, and `outsideScope` records the
    /// drawn beads that lie outside `visible`. Nil means the whole database.
    public init(_ snapshot: IssueSnapshot, limitedTo visible: Set<IssueID>? = nil, includeFinished: Bool = true) {
        var candidates = Set<Edge>()
        for issue in snapshot.issues {
            for dependency in issue.dependencies where dependency.kind == .blocks {
                let blocker = dependency.dependsOnID
                guard blocker != issue.id, let blocking = snapshot.issue(blocker) else { continue }
                if !includeFinished, snapshot.isDone(issue) || snapshot.isDone(blocking) { continue }
                candidates.insert(Edge(from: blocker, to: issue.id))
            }
        }

        let kept: Set<Edge>
        if let visible {
            var allBlockers: [IssueID: Set<IssueID>] = [:]
            var allDependents: [IssueID: Set<IssueID>] = [:]
            for edge in candidates {
                allBlockers[edge.to, default: []].insert(edge.from)
                allDependents[edge.from, default: []].insert(edge.to)
            }
            let upReach = Self.reachable(from: visible, along: allBlockers)
            let downReach = Self.reachable(from: visible, along: allDependents)
            kept = candidates.filter { upReach.contains($0.to) || downReach.contains($0.from) }
        } else {
            kept = candidates
        }
        let sortedEdges = kept.sorted { ($0.from, $0.to) < ($1.from, $1.to) }

        var blockers: [IssueID: Set<IssueID>] = [:]
        var dependents: [IssueID: Set<IssueID>] = [:]
        var ids = Set<IssueID>()
        for edge in sortedEdges {
            blockers[edge.to, default: []].insert(edge.from)
            dependents[edge.from, default: []].insert(edge.to)
            ids.insert(edge.from)
            ids.insert(edge.to)
        }

        self.edges = sortedEdges
        self.blockers = blockers
        self.dependents = dependents
        nodes = ids.compactMap(snapshot.issue).sorted { $0.id < $1.id }
        outsideScope = visible.map { ids.subtracting($0) } ?? []
        layers = Self.layers(ids: ids, blockers: blockers, dependents: dependents)
        components = Self.components(ids: ids, blockers: blockers, dependents: dependents)
    }

    public func layer(of id: IssueID) -> Int? {
        layers[id]
    }

    /// Whether this bead is drawn: it is only when at least one of its dependencies is.
    public func contains(_ id: IssueID) -> Bool {
        layers[id] != nil
    }

    /// Where one bead stands in the graph as scoped — the question to settle before drawing a
    /// graph that is supposed to be about that bead. `limitedTo` and `includeFinished` mean what
    /// they do in `init`.
    public static func standing(
        of id: IssueID,
        in snapshot: IssueSnapshot,
        limitedTo visible: Set<IssueID>? = nil,
        includeFinished: Bool = true
    ) -> DependencyStanding {
        guard let issue = snapshot.issue(id) else { return .unconnected }
        let incidentEdges: [(from: Issue, to: Issue)] = issue.dependencies
            .compactMap { dependency -> (Issue, Issue)? in
                guard dependency.kind == .blocks, dependency.dependsOnID != id,
                      let blocking = snapshot.issue(dependency.dependsOnID) else { return nil }
                return (blocking, issue)
            } + snapshot.dependents(of: id).compactMap { dependent -> (Issue, Issue)? in
                guard dependent.id != id else { return nil }
                return (issue, dependent)
            }
        guard !incidentEdges.isEmpty else { return .unconnected }

        let drawn = DependencyGraph(snapshot, limitedTo: visible, includeFinished: includeFinished)
        if drawn.contains(id) {
            return .drawn(before: drawn.upstream(of: id).count, after: drawn.downstream(of: id).count)
        }
        // Which switch brings it back. Finished work is tried first: it keeps to this view.
        if !includeFinished, DependencyGraph(snapshot, limitedTo: visible, includeFinished: true).contains(id) {
            return .hidden(byView: false, byFinished: true)
        }
        if visible != nil, DependencyGraph(snapshot, limitedTo: nil, includeFinished: includeFinished).contains(id) {
            return .hidden(byView: true, byFinished: false)
        }
        return .hidden(byView: true, byFinished: true)
    }

    /// The beads this one waits on directly.
    public func directUpstream(of id: IssueID) -> Set<IssueID> {
        blockers[id] ?? []
    }

    /// The beads waiting directly on this one.
    public func directDownstream(of id: IssueID) -> Set<IssueID> {
        dependents[id] ?? []
    }

    /// Everything that has to finish, at any distance, before this bead can start.
    public func upstream(of id: IssueID) -> Set<IssueID> {
        reach(from: id, along: blockers)
    }

    /// Everything that is waiting, at any distance, on this bead.
    public func downstream(of id: IssueID) -> Set<IssueID> {
        reach(from: id, along: dependents)
    }

    /// A grid slot for every node: columns by layer, rows per group of work, groups stacked with a
    /// blank row between them.
    public func layout() -> [IssueID: Position] {
        var positions: [IssueID: Position] = [:]
        var rowOffset = 0
        for component in components {
            let columns = orderedColumns(of: component)
            let height = columns.values.map(\.count).max() ?? 0
            for (column, members) in columns {
                for (row, id) in members.enumerated() {
                    positions[id] = Position(column: column, row: rowOffset + row)
                }
            }
            rowOffset += height + 1
        }
        return positions
    }

    // MARK: Walking with the arrow keys

    /// A step through the drawn grid. Named apart from the board's MoveDirection so a file that
    /// sees both modules never has to disambiguate.
    public enum Direction: Sendable {
        case up, down, left, right
    }

    /// Where the arrow keys land from `id`: left and right walk direct blockers and dependents,
    /// preferring the nearest row; up and down walk the same column of the laid-out grid, which
    /// steps across stacked groups of work. The top-left node when `id` is nil or not drawn;
    /// nil when there is nowhere to go, so the focus stays put at an edge.
    public func neighbour(of id: IssueID?, direction: Direction) -> IssueID? {
        neighbour(of: id, direction: direction, positions: layout())
    }

    public func neighbour(of id: IssueID?, direction: Direction, positions: [IssueID: Position]) -> IssueID? {
        guard let id, let place = positions[id] else {
            return positions.min { ($0.value.row, $0.value.column, $0.key) < ($1.value.row, $1.value.column, $1.key) }?.key
        }
        switch direction {
        case .left:
            return nearest(to: place.row, among: directUpstream(of: id), in: positions)
        case .right:
            return nearest(to: place.row, among: directDownstream(of: id), in: positions)
        case .up, .down:
            let column = positions.filter { $0.value.column == place.column && $0.key != id }
            let candidates = direction == .up
                ? column.filter { $0.value.row < place.row }
                : column.filter { $0.value.row > place.row }
            return candidates.min { (abs($0.value.row - place.row), $0.key) < (abs($1.value.row - place.row), $1.key) }?.key
        }
    }

    /// The candidate whose drawn row is closest to `row`; ties go to the lower id, so a step is
    /// the same every time.
    private func nearest(to row: Int, among candidates: Set<IssueID>, in positions: [IssueID: Position]) -> IssueID? {
        candidates
            .compactMap { id in positions[id].map { (id, $0) } }
            .min { (abs($0.1.row - row), $0.0) < (abs($1.1.row - row), $1.0) }?
            .0
    }

    // MARK: Workings

    private func reach(from start: IssueID, along neighbours: [IssueID: Set<IssueID>]) -> Set<IssueID> {
        var seen = Set<IssueID>()
        var queue = Array(neighbours[start] ?? [])
        while let next = queue.popLast() {
            guard next != start, seen.insert(next).inserted else { continue }
            queue.append(contentsOf: neighbours[next] ?? [])
        }
        return seen
    }

    private static func reachable(from seeds: Set<IssueID>, along neighbours: [IssueID: Set<IssueID>]) -> Set<IssueID> {
        var seen = seeds
        var queue = Array(seeds)
        while let current = queue.popLast() {
            for next in neighbours[current] ?? [] where seen.insert(next).inserted {
                queue.append(next)
            }
        }
        return seen
    }

    /// Nodes of one component grouped into columns, with rows ordered to keep lines from crossing:
    /// each bead sits near the average row of the beads it's connected to (the barycentre
    /// heuristic), swept left to right and back a few times.
    private func orderedColumns(of component: [IssueID]) -> [Int: [IssueID]] {
        var columns: [Int: [IssueID]] = [:]
        for id in component.sorted() {
            columns[layers[id] ?? 0, default: []].append(id)
        }
        let order = columns.keys.sorted()
        func rows() -> [IssueID: Double] {
            var result: [IssueID: Double] = [:]
            for members in columns.values {
                for (row, id) in members.enumerated() { result[id] = Double(row) }
            }
            return result
        }
        for _ in 0..<4 {
            for column in order.dropFirst() {
                let current = rows()
                columns[column]?.sort { barycentre($0, blockers, current) < barycentre($1, blockers, current) }
            }
            for column in order.reversed().dropFirst() {
                let current = rows()
                columns[column]?.sort { barycentre($0, dependents, current) < barycentre($1, dependents, current) }
            }
        }
        return columns
    }

    private func barycentre(_ id: IssueID, _ neighbours: [IssueID: Set<IssueID>], _ rows: [IssueID: Double]) -> Double {
        let values = (neighbours[id] ?? []).compactMap { rows[$0] }
        guard !values.isEmpty else { return rows[id] ?? 0 }
        // Ties fall back to the current row, so the sort is stable between sweeps.
        return values.reduce(0, +) / Double(values.count) + (rows[id] ?? 0) * 0.001
    }

    /// Longest path from a bead nothing blocks. Beads caught in a loop are placed after whatever
    /// of their blockers could be placed, so a loop is drawn rather than dropped.
    private static func layers(
        ids: Set<IssueID>,
        blockers: [IssueID: Set<IssueID>],
        dependents: [IssueID: Set<IssueID>]
    ) -> [IssueID: Int] {
        var remaining = Dictionary(uniqueKeysWithValues: ids.map { ($0, blockers[$0]?.count ?? 0) })
        var queue = ids.filter { remaining[$0] == 0 }.sorted()
        var layers: [IssueID: Int] = [:]
        var head = 0
        while head < queue.count {
            let id = queue[head]
            head += 1
            layers[id] = ((blockers[id] ?? []).compactMap { layers[$0] }.max() ?? -1) + 1
            for next in (dependents[id] ?? []).sorted() {
                remaining[next, default: 0] -= 1
                if remaining[next] == 0 { queue.append(next) }
            }
        }
        for id in ids.subtracting(layers.keys).sorted() {
            layers[id] = ((blockers[id] ?? []).compactMap { layers[$0] }.max() ?? -1) + 1
        }
        return layers
    }

    private static func components(
        ids: Set<IssueID>,
        blockers: [IssueID: Set<IssueID>],
        dependents: [IssueID: Set<IssueID>]
    ) -> [[IssueID]] {
        var seen = Set<IssueID>()
        var groups: [[IssueID]] = []
        for start in ids.sorted() where !seen.contains(start) {
            var group: [IssueID] = []
            var queue = [start]
            while let next = queue.popLast() {
                guard seen.insert(next).inserted else { continue }
                group.append(next)
                queue.append(contentsOf: blockers[next] ?? [])
                queue.append(contentsOf: dependents[next] ?? [])
            }
            groups.append(group.sorted())
        }
        return groups.sorted { $0.count != $1.count ? $0.count > $1.count : $0[0] < $1[0] }
    }
}
