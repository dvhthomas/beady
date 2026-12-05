import BeadsCore
import CoreServices
import Foundation

// The one way the app reaches a beads database. Every bd invocation is a `BDCommand` run by
// `BDGateway`, and every direct read of bd's files (the change token, workspace detection) lives
// here too. An architecture test holds other files to that.

public struct BeadsWorkspace: Hashable, Sendable {
    public let projectDirectory: URL

    public init(projectDirectory: URL) {
        self.projectDirectory = projectDirectory.standardizedFileURL
    }

    public var beadsDirectory: URL { projectDirectory.appendingPathComponent(".beads", isDirectory: true) }
    public var displayName: String { projectDirectory.lastPathComponent }

    /// Accepts either a project folder or the `.beads` folder inside it. The `.beads` folder must
    /// be one bd has initialised: bd would silently use a parent folder's database for an empty one.
    public static func resolve(_ url: URL) throws -> BeadsWorkspace {
        let inspection = inspect(url)
        guard inspection.hasBeadsDatabase else { throw BeadsDataError.notAWorkspace(path: url.path) }
        return BeadsWorkspace(projectDirectory: inspection.projectDirectory)
    }

    /// What is at a chosen folder, for deciding whether to open it or offer to create a database
    /// in it. Accepts the same folders as `resolve`, and never throws: a folder with nothing in
    /// it is a plain answer, not an error.
    public static func inspect(_ url: URL) -> WorkspaceInspection {
        let standardized = url.standardizedFileURL
        let project = standardized.lastPathComponent == ".beads"
            ? standardized.deletingLastPathComponent()
            : standardized
        let beads = project.appendingPathComponent(".beads")
        var isDirectory: ObjCBool = false
        let hasBeads = FileManager.default.fileExists(atPath: beads.path, isDirectory: &isDirectory) && isDirectory.boolValue
        return WorkspaceInspection(
            projectDirectory: project,
            hasBeadsDatabase: hasBeads && isInitialised(beads),
            hasDatabaseFiles: hasBeads && holdsDatabase(beads),
            // A directory in a checkout, a file in a git worktree; either way the folder is a repository.
            isGitRepository: FileManager.default.fileExists(atPath: project.appendingPathComponent(".git").path)
        )
    }

    /// Only names are looked at, never what is inside: the database is bd's.
    private static func holdsDatabase(_ beads: URL) -> Bool {
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: beads.path)) ?? []
        return contents.contains { name in
            ["embeddeddolt", "dolt"].contains(name) || name.hasSuffix(".db")
        }
    }

    private static func isInitialised(_ beads: URL) -> Bool {
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: beads.path)) ?? []
        return contents.contains { name in
            ["metadata.json", "config.yaml", "embeddeddolt", "dolt"].contains(name) || name.hasSuffix(".db")
        }
    }
}

/// The facts `BeadsWorkspace.inspect` reports about a folder.
public struct WorkspaceInspection: Equatable, Sendable {
    /// The project folder: the chosen one, or the parent when `.beads` itself was chosen.
    public let projectDirectory: URL
    /// bd has initialised `.beads`: its configuration is there, or a database is.
    public let hasBeadsDatabase: Bool
    /// A database is in `.beads` itself. False on a fresh clone, where only the tracked
    /// configuration arrived, and for a database bd keeps somewhere else; which of those it is
    /// is bd's to say (`BDGateway.bootstrapPlan`).
    public let hasDatabaseFiles: Bool
    public let isGitRepository: Bool
}

/// Every bd invocation the app makes. Reads always carry `--readonly`; writes pass values as
/// `--flag=value` and put the issue id after `--`, so text that looks like a flag stays text.
public enum BDCommand: Equatable, Sendable {
    case list
    case listTitled(String)
    case statuses
    case show(IssueID)
    case ready
    case blocked
    case history(IssueID, limit: Int)
    case backupStatus
    case backupInit(String)
    case backupSync
    case version
    case configGet(String)
    case configSet([ConfigSetting])
    case eventsTail(since: Int64)
    case updateFields(IssueID, IssueEdit)
    case setStatus(IssueID, String)
    case setParent(IssueID, IssueID?)
    case addLabel(IssueID, String)
    case removeLabel(IssueID, String)
    case addBlocker(IssueID, blocker: IssueID)
    case removeBlocker(IssueID, blocker: IssueID)
    case close(IssueID, reason: String?)
    case reopen(IssueID, reason: String?)
    case create(NewIssue, dryRun: Bool)
    /// `bd init` with Beady's defaults; the reasoning is on `NewDatabasePlan` in BeadsPresentation.
    case initDatabase(prefix: String)
    // Sharing (plan 0006). Each is the command bd's own docs give for the step.
    case remoteList
    /// How this database stands against each remote. It fetches, so it is not a read to bd.
    case peerStatus
    case sync
    case remoteAdd(name: String, url: String, allowGitOrigin: Bool)
    case push
    /// A pull that settles what bd's own resolver declines for one side; embedded storage only.
    case pull(keeping: ConflictSide)
    case bootstrapPlan
    case bootstrap
    case context
    case worktrees
    case hooks

    public var isReadOnly: Bool {
        switch self {
        case .list, .listTitled, .statuses, .show, .ready, .blocked, .history, .backupStatus,
             .version, .configGet, .eventsTail, .remoteList, .bootstrapPlan, .context, .worktrees, .hooks: true
        case .updateFields, .setStatus, .setParent, .addLabel, .removeLabel, .addBlocker,
             .removeBlocker, .close, .reopen, .create, .backupInit, .backupSync, .configSet, .initDatabase,
             .peerStatus, .sync, .remoteAdd, .push, .pull, .bootstrap: false
        }
    }

    /// Commands bd only gets right from inside the folder. `bd -C <folder>` refuses init outright;
    /// with bootstrap it misses the git origin's data and plans a fresh database where it should
    /// clone the shared one; and `bd -C <folder> worktree list` and `context` look for the
    /// repository in the directory Beady was started from, which for an app is `/`: they report
    /// no repository, or another one's.
    public var runsInsideFolder: Bool {
        switch self {
        case .initDatabase, .bootstrapPlan, .bootstrap, .worktrees, .context: true
        default: false
        }
    }

    /// The one command a person can stop part-way. bd is asked with SIGINT and answers for
    /// itself (plan 0007): interrupted at any point of a sync it left nothing to repair. A first
    /// push and a conflict settlement run to the end, since each is the step that puts a
    /// database right.
    public var stopsGracefully: Bool {
        if case .sync = self { return true }
        return false
    }

    /// Commands that talk to a remote, which can take as long as the network does.
    public var usesNetwork: Bool {
        switch self {
        case .peerStatus, .sync, .push, .pull, .bootstrap, .bootstrapPlan: true
        default: false
        }
    }

    /// Arguments after `bd -C <project>`.
    public var arguments: [String] {
        switch self {
        case .list:
            return Self.readOnly(["list", "--json", "--all", "--limit", "0", "--flat"])
        case .listTitled(let title):
            return Self.readOnly(["list", "--json", "--all", "--limit", "0", "--flat", "--title-contains=\(title)"])
        case .statuses:
            return Self.readOnly(["statuses", "--json"])
        case .show(let id):
            return Self.readOnly(["show", "--id=\(id.rawValue)", "--json"])
        case .ready:
            return Self.readOnly(["ready", "--json", "--limit", "0"])
        case .blocked:
            return Self.readOnly(["blocked", "--json"])
        case .history(let id, let limit):
            return Self.readOnly(["history", "--limit", String(limit), "--json", "--", id.rawValue])
        case .backupStatus:
            // Not --readonly: bd rejects that flag here, and reading status writes nothing.
            return ["backup", "status", "--json"]
        case .backupInit(let path):
            return ["backup", "init", "--", path]
        case .backupSync:
            return ["backup", "sync"]
        case .version:
            // Neither of these opens the database, so there is nothing for --readonly to guard.
            return ["version", "--json"]
        case .configGet(let key):
            return ["config", "get", key, "--json"]
        case .configSet(let settings):
            // One write for all of them, as one `bd config set` would be per key.
            return ["config", "set-many"] + settings.map { "\($0.key)=\($0.value)" }
        case .eventsTail(let since):
            return Self.readOnly(["events", "tail", "--since", String(since), "--json"])
        case .updateFields(let id, let edit):
            // One write for the whole edit: bd takes every field on a single update, so two
            // people editing different fields don't get interleaved half-changes.
            var flags: [String] = []
            if let title = edit.title { flags.append("--title=\(title)") }
            if let description = edit.description { flags.append("--description=\(description)") }
            if let notes = edit.notes { flags.append("--notes=\(notes)") }
            if let priority = edit.priority { flags.append("--priority=\(priority)") }
            if let type = edit.type { flags.append("--type=\(type)") }
            if let assignee = edit.assignee { flags.append("--assignee=\(assignee)") }
            flags += edit.addedLabels.sorted().map { "--add-label=\($0)" }
            flags += edit.removedLabels.sorted().map { "--remove-label=\($0)" }
            return ["update"] + flags + ["--json", "--", id.rawValue]
        case .setStatus(let id, let status):
            return ["update", "--status=\(status)", "--json", "--", id.rawValue]
        case .setParent(let id, let parent):
            return ["update", "--parent=\(parent?.rawValue ?? "")", "--json", "--", id.rawValue]
        case .addLabel(let id, let label):
            return ["update", "--add-label=\(label)", "--json", "--", id.rawValue]
        case .removeLabel(let id, let label):
            return ["update", "--remove-label=\(label)", "--json", "--", id.rawValue]
        case .addBlocker(let id, let blocker):
            // bd's own wording: this bead depends on that one.
            return ["dep", "add", "--", id.rawValue, blocker.rawValue]
        case .removeBlocker(let id, let blocker):
            return ["dep", "remove", "--", id.rawValue, blocker.rawValue]
        case .close(let id, let reason):
            // --force: bd refuses a plain close when the bead's assignee isn't its actor, and the
            // actor is whatever the environment supplies ($USER under Finder, git user.name in a
            // terminal), so the person at the keyboard can't close their own beads without it. The
            // other thing it overrides, closing a pinned bead, the validator refuses before bd runs.
            return ["close"] + Self.reasonFlag(reason) + ["--force", "--json", "--", id.rawValue]
        case .reopen(let id, let reason):
            return ["reopen"] + Self.reasonFlag(reason) + ["--json", "--", id.rawValue]
        case .create(let new, let dryRun):
            var arguments = ["create", "--title=\(new.title)", "--type=\(new.type)", "--priority=\(new.priority)"]
            if let parent = new.parent { arguments.append("--parent=\(parent.rawValue)") }
            if !new.description.isEmpty { arguments.append("--description=\(new.description)") }
            return arguments + (dryRun ? ["--dry-run", "--json"] : ["--json"])
        case .initDatabase(let prefix):
            // No wizards (there is no terminal to answer them), no agent instruction files, no
            // git hooks: the database and nothing else. Embedded Dolt is bd's own default.
            return ["init", "--non-interactive", "--skip-agents", "--skip-hooks", "--prefix=\(prefix)"]
        case .remoteList:
            return Self.readOnly(["dolt", "remote", "list", "--json"])
        case .peerStatus:
            // Not --readonly: bd then skips the fetch and reports every remote unreachable.
            return ["federation", "status", "--json"]
        case .sync:
            return ["sync", "--json"]
        case .remoteAdd(let name, let url, let allowGitOrigin):
            // bd refuses the git origin's own URL without the flag, as a guard against sharing
            // by accident; the Share Beads sheet is where that decision is made.
            return ["dolt", "remote", "add"] + (allowGitOrigin ? ["--allow-git-origin"] : []) + ["--", name, url]
        case .push:
            return ["dolt", "push"]
        case .pull(let side):
            return ["dolt", "pull", "--strategy=\(side.rawValue)"]
        case .bootstrapPlan:
            return Self.readOnly(["bootstrap", "--dry-run", "--json"])
        case .bootstrap:
            return ["bootstrap", "--yes"]
        case .context:
            return Self.readOnly(["context", "--json"])
        case .worktrees:
            return Self.readOnly(["worktree", "list", "--json"])
        case .hooks:
            return Self.readOnly(["hooks", "list", "--json"])
        }
    }

    private static func readOnly(_ arguments: [String]) -> [String] {
        ["--readonly"] + arguments
    }

    private static func reasonFlag(_ reason: String?) -> [String] {
        guard let reason, !reason.isEmpty else { return [] }
        return ["--reason=\(reason)"]
    }
}

public struct BDGateway: Sendable {
    public let workspace: BeadsWorkspace
    private let executable: URL
    private let runner: any CommandRunning
    private let timeout: TimeInterval
    /// For commands that move a database over the network: a first clone or push of a large one.
    private let networkTimeout: TimeInterval

    public init(
        workspace: BeadsWorkspace,
        executable: URL,
        runner: any CommandRunning = ProcessCommandRunner(),
        timeout: TimeInterval = 60,
        networkTimeout: TimeInterval = 300
    ) {
        self.workspace = workspace
        self.executable = executable
        self.runner = runner
        self.timeout = timeout
        self.networkTimeout = networkTimeout
    }

    /// Resolves a folder to a workspace and finds the bd executable.
    public static func open(_ url: URL, locator: BDExecutableLocator = BDExecutableLocator()) throws -> BDGateway {
        BDGateway(workspace: try BeadsWorkspace.resolve(url), executable: try locator.locate())
    }

    /// A gateway on a folder that is not a workspace yet, for `.initDatabase`, `.bootstrapPlan`
    /// and `.bootstrap` and nothing else; once one has run, `open` the folder for a gateway that
    /// has checked it. Accepts the same folders as `open`.
    public static func forNewWorkspace(at url: URL, locator: BDExecutableLocator = BDExecutableLocator()) throws -> BDGateway {
        BDGateway(workspace: BeadsWorkspace(projectDirectory: BeadsWorkspace.inspect(url).projectDirectory), executable: try locator.locate())
    }

    /// Runs a command and returns its output, throwing bd's own error message when it fails.
    public func run(_ command: BDCommand) async throws -> Data {
        let result = try await result(of: command)
        guard result.exitCode == 0 else { throw Self.failure(result) }
        return result.stdout
    }

    /// Runs a command and returns the raw result, for callers that interpret failures themselves.
    public func result(of command: BDCommand) async throws -> CommandResult {
        let project = workspace.projectDirectory
        let timeout = command.usesNetwork ? networkTimeout : timeout
        let stop: StopStyle = command.stopsGracefully ? .interrupt : .terminate
        if command.runsInsideFolder {
            return try await runner.run(executable, arguments: command.arguments, directory: project, timeout: timeout, stop: stop)
        }
        return try await runner.run(executable, arguments: ["-C", project.path] + command.arguments, directory: nil, timeout: timeout, stop: stop)
    }

    /// The URL of the repository's git `origin`, or nil when there is none. The one question in
    /// sharing that is git's to answer, not bd's: bd needs the URL handed to it.
    public func gitOriginURL() async -> String? {
        let result = try? await runner.run(
            URL(fileURLWithPath: "/usr/bin/env"),
            arguments: ["git", "-C", workspace.projectDirectory.path, "remote", "get-url", "origin"],
            directory: nil, timeout: timeout
        )
        guard let result, result.exitCode == 0 else { return nil }
        let url = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return url.isEmpty ? nil : url
    }

    /// What `bd bootstrap` would do here, for a folder with bd's configuration and no database.
    public func bootstrapPlan() async throws -> BootstrapPlan {
        do {
            return try BDJSON.decodeBootstrapPlan(try await run(.bootstrapPlan))
        } catch let failure as BDJSON.DecodingFailure {
            throw BeadsDataError.unreadableOutput(detail: failure.detail)
        }
    }

    /// The exact command line, quoted the way a shell would need.
    public func preview(_ command: BDCommand) -> String {
        let project = Self.shellQuoted(workspace.projectDirectory.path)
        let arguments = command.arguments.map(Self.shellQuoted).joined(separator: " ")
        return command.runsInsideFolder ? "cd \(project) && bd \(arguments)" : "bd -C \(project) \(arguments)"
    }

    /// A cheap summary of the files bd changes when it writes.
    ///
    /// Even `bd --readonly` bumps the modification time of Dolt's manifest and journal, so Dolt
    /// storage contributes file sizes only (its journal is append-only on writes); lock files and
    /// derived indexes are ignored. Otherwise every reload would look like a change.
    public func changeToken() -> String {
        let fileManager = FileManager.default
        let beads = workspace.beadsDirectory
        var parts = ["last-touched", "issues.jsonl"].map {
            Self.describe(beads.appendingPathComponent($0), includeModificationDate: true)
        }
        for store in ["embeddeddolt", "dolt"] {
            let storeRoot = beads.appendingPathComponent(store)
            let databases = (try? fileManager.contentsOfDirectory(atPath: storeRoot.path)) ?? []
            for database in databases.sorted() {
                let noms = storeRoot.appendingPathComponent(database).appendingPathComponent(".dolt/noms")
                let files = (try? fileManager.contentsOfDirectory(atPath: noms.path)) ?? []
                for file in files.sorted() where file != "LOCK" && !file.hasSuffix(".idx") {
                    parts.append(Self.describe(noms.appendingPathComponent(file), includeModificationDate: false))
                }
            }
        }
        return parts.joined(separator: "|")
    }

    /// bd appends every field change to `.beads/interactions.jsonl` (actor, time, field). Reading
    /// the tail of that file is far cheaper than asking bd, and touches nothing.
    public func recentActivity(since: Date) async throws -> ActivityLog {
        let url = workspace.beadsDirectory.appendingPathComponent("interactions.jsonl")
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .empty }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > Self.activityTailBytes ? size - Self.activityTailBytes : 0)
        let data = (try? handle.readToEnd()) ?? Data()

        // The whole tail is parsed rather than stopping at the first old record: the log is
        // append-only in practice, but a clock skew or an out-of-order write would then silently
        // hide another session's work, which is the one thing this is here to report. The
        // byte cap above is what bounds the cost.
        var entries: [ActivityEntry] = []
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n").reversed() {
            guard let record = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let date = BDJSON.parseDate(record["created_at"] as? String), date >= since,
                  let id = record["issue_id"] as? String else { continue }
            let extra = record["extra"] as? [String: Any]
            entries.append(ActivityEntry(
                issueID: IssueID(id),
                actor: (record["actor"] as? String) ?? "another session",
                date: date,
                field: extra?["field"] as? String
            ))
        }
        return ActivityLog(entries: entries.sorted { $0.date > $1.date })
    }

    /// Reports writes as they happen, by watching bd's folder with FSEvents. Purely passive: it
    /// opens nothing and writes nothing, so it can't disturb the agents using the same database.
    /// bd rewrites `issues.jsonl` (export.auto), appends to `interactions.jsonl` and grows Dolt's
    /// journal on every change, so every write shows up here.
    public func watchChanges(_ onChange: @escaping @Sendable () -> Void) -> BDChangeWatcher {
        BDChangeWatcher(path: workspace.beadsDirectory.path, onChange: onChange)
    }

    /// How much of the interaction log to read; enough for a busy hour, cheap to parse.
    private static let activityTailBytes: UInt64 = 256 * 1024

    static func failure(_ result: CommandResult) -> BeadsDataError {
        .commandFailed(exitCode: result.exitCode, message: result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func shellQuoted(_ argument: String) -> String {
        ShellQuoting.quoted(argument)
    }

    private static func describe(_ url: URL, includeModificationDate: Bool) -> String {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return "\(url.lastPathComponent):missing"
        }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
        guard includeModificationDate else { return "\(url.lastPathComponent):\(size)" }
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(url.lastPathComponent):\(size):\(modified)"
    }
}


/// An FSEvents subscription to a folder — bd's, or the view Library's. Hold on to it; releasing
/// or stopping it ends the watch.
///
/// Events are coalesced: one bd write touches several files (the Dolt journal, `issues.jsonl`,
/// the interaction log) and an agent often writes a batch, so the handler runs once the folder
/// has been quiet for `settle` seconds rather than once per file.
public final class BDChangeWatcher: @unchecked Sendable {
    /// Callback state retained by the FSEventStream through its context callbacks and mutated
    /// exclusively on `queue`, so `stop()` can never race with an in-flight event or leak.
    private final class State: @unchecked Sendable {
        let queue = DispatchQueue(label: "me.bitsby.beady.change-watch")
        let settle: TimeInterval
        let onChange: @Sendable () -> Void
        private let lock = NSLock()
        private var pending: DispatchWorkItem?
        private var stopped = false

        init(settle: TimeInterval, onChange: @escaping @Sendable () -> Void) {
            self.settle = settle
            self.onChange = onChange
        }

        private var isStopped: Bool { lock.withLock { stopped } }

        /// Runs the handler once the writes stop coming. Called on `queue`.
        func schedule() {
            lock.withLock {
                guard !stopped else { return }
                pending?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.isStopped else { return }
                    self.onChange()
                }
                pending = work
                queue.asyncAfter(deadline: .now() + settle, execute: work)
            }
        }

        func stop() {
            lock.withLock {
                stopped = true
                pending?.cancel()
                pending = nil
            }
        }
    }

    private let state: State
    private let streamLock = NSLock()
    private var stream: FSEventStreamRef?

    public init(path: String, settle: TimeInterval = 0.4, onChange: @escaping @Sendable () -> Void) {
        let state = State(settle: settle, onChange: onChange)
        self.state = state

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(state).toOpaque(),
            retain: { ptr in
                guard let ptr else { return nil }
                return UnsafeRawPointer(Unmanaged<State>.fromOpaque(ptr).retain().toOpaque())
            },
            release: { ptr in
                guard let ptr else { return }
                Unmanaged<State>.fromOpaque(ptr).release()
            },
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<State>.fromOpaque(info).takeUnretainedValue().schedule()
        }
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            [path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            settle / 2,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        ) else { return }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, state.queue)
        FSEventStreamStart(stream)
    }

    public func stop() {
        state.stop()
        let activeStream: FSEventStreamRef? = streamLock.withLock {
            let current = stream
            stream = nil
            return current
        }
        guard let activeStream else { return }
        FSEventStreamStop(activeStream)
        FSEventStreamInvalidate(activeStream)
        FSEventStreamRelease(activeStream)
    }

    deinit { stop() }
}
