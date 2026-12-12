import Foundation

/// Why a bead can't proceed, in the terms bd actually records.
///
/// bd uses one word, "blocked", for three different situations, and stores no free text about
/// any of them: `bd update` has no `--reason`, and a dependency carries a type but no note. So
/// the honest answer is the blocking bead itself, the other project, or the plain fact that
/// somebody set the status.
public struct BlockedReason: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// Unfinished beads have to land first. The actionable case.
        case waitingOnBeads
        /// An `external:<project>:<capability>` dependency: another project has to ship.
        case waitingOnAnotherProject
        /// Someone set the status to `blocked` and bd recorded no more than that.
        case declared
    }

    public let kind: Kind
    /// Unfinished beads in the way, nearest first.
    public let blockers: [Issue]
    /// `project:capability` for anything waiting on another project.
    public let externalCapabilities: [String]
    /// True when the status itself says blocked, whatever else is true.
    public let isDeclared: Bool

    /// Nothing upstream is recorded — so the app should say who marked it and when, and no more.
    public var isDeclaredOnly: Bool { kind == .declared }

    /// The shortest useful answer, for a row or a chip.
    public var summary: String {
        switch kind {
        case .waitingOnBeads:
            let names = blockers.prefix(2).map(\.id.rawValue).joined(separator: ", ")
            let extra = blockers.count > 2 ? " +\(blockers.count - 2)" : ""
            return String(localized: "Waiting on \(names)\(extra)", bundle: .module, comment: "Short: the bead ids it waits on, then an optional ‘ +N’ for any more")
        case .waitingOnAnotherProject:
            return String(localized: "Waiting on \(externalCapabilities.joined(separator: ", "))", bundle: .module, comment: "Short: the other projects’ capabilities it waits on")
        case .declared:
            return String(localized: "Marked blocked", bundle: .module, comment: "Short: the status was set to blocked by hand")
        }
    }

    /// Nil when the bead isn't waiting for anything — which includes a bead whose blockers have
    /// all been closed.
    public static func of(_ id: IssueID, in snapshot: IssueSnapshot) -> BlockedReason? {
        snapshot.blockedReason(for: id)
    }
}
