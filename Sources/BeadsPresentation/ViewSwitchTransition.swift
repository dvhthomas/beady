import BeadsCore

/// Tracks a sidebar-initiated view switch so the sidebar highlight can move on frame 0 while the
/// center pane softens out of focus, swaps views underneath the blur, and refocuses once the new
/// view has laid out.
public struct ViewSwitchTransition: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case softening(target: IssueView.ID)
        case settling(target: IssueView.ID)
    }

    public private(set) var phase: Phase = .idle
    public private(set) var generation: Int = 0

    public init() {}

    /// True while the center pane should stay softened / out of focus.
    public var isSoftened: Bool { phase != .idle }

    public func isCurrent(generation: Int) -> Bool {
        self.generation == generation
    }

    /// Which view the sidebar highlights: the pending target right away, or `committed` at rest.
    public func displayedView(committed: IssueView.ID) -> IssueView.ID {
        switch phase {
        case .idle: committed
        case .softening(let target), .settling(let target): target
        }
    }

    /// Starts switching to `target`. Returns `true` when an async commit-and-settle task should run.
    @discardableResult
    public mutating func begin(to target: IssueView.ID, current committed: IssueView.ID) -> Bool {
        if phase == .idle && target == committed { return false }
        if case .softening(let existing) = phase, existing == target { return false }
        if case .settling(let existing) = phase, existing == target { return false }
        if target == committed {
            // The user clicked back to the still-committed view before the previous switch landed.
            generation += 1
            phase = .idle
            return false
        }
        generation += 1
        phase = .softening(target: target)
        return true
    }

    /// Advances from `.softening` to `.settling` just before committing `model.viewID = target`.
    @discardableResult
    public mutating func markCommitted(generation: Int) -> Bool {
        guard self.generation == generation, case .softening(let target) = phase else { return false }
        phase = .settling(target: target)
        return true
    }

    /// Ends the transition after the newly committed view has had a beat to lay out.
    public mutating func finish(generation: Int) {
        guard self.generation == generation, case .settling = phase else { return }
        phase = .idle
    }

    /// Keeps transition state honest when `model.viewID` changes outside `begin` (history, restore, etc.).
    /// Returns `true` if an in-flight transition was cancelled and its task should be cancelled too.
    @discardableResult
    public mutating func syncExternal(committed: IssueView.ID) -> Bool {
        if case .settling(let target) = phase, target == committed {
            return false
        }
        guard phase != .idle else { return false }
        generation += 1
        phase = .idle
        return true
    }

    public mutating func cancel() {
        guard phase != .idle else { return }
        generation += 1
        phase = .idle
    }
}
