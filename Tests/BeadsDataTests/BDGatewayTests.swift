import BeadsCore
import BeadsData
import Foundation
import Testing

@Suite("bd commands")
struct BDCommandTests {
    @Test("reads always carry --readonly")
    func reads() {
        #expect(BDCommand.list.arguments == ["--readonly", "list", "--json", "--all", "--limit", "0", "--flat"])
        #expect(BDCommand.listTitled("New").arguments == [
            "--readonly", "list", "--json", "--all", "--limit", "0", "--flat", "--title-contains=New",
        ])
        #expect(BDCommand.statuses.arguments == ["--readonly", "statuses", "--json"])
        #expect(BDCommand.show("demo-1").arguments == ["--readonly", "show", "--id=demo-1", "--json"])
        #expect(BDCommand.ready.arguments == ["--readonly", "ready", "--json", "--limit", "0"])
        #expect(BDCommand.blocked.arguments == ["--readonly", "blocked", "--json"])
    }

    @Test("writes pass values with = and put the id after --, so nothing can be read as a flag")
    func writes() {
        #expect(BDCommand.updateFields("demo-1", IssueEdit(title: "-p 0 --force", description: "two\nlines", priority: 1)).arguments == [
            "update", "--title=-p 0 --force", "--description=two\nlines", "--priority=1", "--json", "--", "demo-1",
        ])
        #expect(BDCommand.setStatus("demo-1", "in_progress").arguments == ["update", "--status=in_progress", "--json", "--", "demo-1"])
        #expect(BDCommand.setParent("demo-1", "epic-b").arguments == ["update", "--parent=epic-b", "--json", "--", "demo-1"])
        #expect(BDCommand.setParent("demo-1", nil).arguments == ["update", "--parent=", "--json", "--", "demo-1"])
        // --force: bd refuses a plain close when the bead's assignee isn't its actor, and the actor is
        // whatever the environment says ($USER from Finder, git user.name from a terminal), so a
        // human's own beads would fail to close. The app checks pinned beads itself first.
        #expect(BDCommand.close("demo-1", reason: "shipped").arguments == ["close", "--reason=shipped", "--force", "--json", "--", "demo-1"])
        #expect(BDCommand.close("demo-1", reason: nil).arguments == ["close", "--force", "--json", "--", "demo-1"])
        #expect(BDCommand.reopen("demo-1", reason: nil).arguments == ["reopen", "--json", "--", "demo-1"])
        // Marks ride on labels and blockers on dep edges; their values and ids must be as
        // injection-proof as every other write.
        #expect(BDCommand.addLabel("demo-1", "pinned").arguments == ["update", "--add-label=pinned", "--json", "--", "demo-1"])
        #expect(BDCommand.removeLabel("demo-1", "starred").arguments == ["update", "--remove-label=starred", "--json", "--", "demo-1"])
        #expect(BDCommand.addBlocker("demo-1", blocker: "demo-2").arguments == ["dep", "add", "--", "demo-1", "demo-2"])
        #expect(BDCommand.removeBlocker("demo-1", blocker: "demo-2").arguments == ["dep", "remove", "--", "demo-1", "demo-2"])
        let new = NewIssue(title: "New", type: "bug", priority: 1, description: "why", parent: "epic-a")
        #expect(BDCommand.create(new, dryRun: true).arguments == [
            "create", "--title=New", "--type=bug", "--priority=1", "--parent=epic-a", "--description=why", "--dry-run", "--json",
        ])
        #expect(BDCommand.create(new, dryRun: false).arguments.last == "--json")
    }

    @Test("init makes the database and nothing else: no prompts, no agent files, no git hooks")
    func initDatabase() {
        #expect(BDCommand.initDatabase(prefix: "tile-engine").arguments == [
            "init", "--non-interactive", "--skip-agents", "--skip-hooks", "--prefix=tile-engine",
        ])
    }

    @Test("exactly the mutating commands are writes, and no write claims --readonly")
    func classification() {
        let reads: [BDCommand] = [.list, .listTitled("x"), .statuses, .show("x"), .ready, .blocked]
        let writes: [BDCommand] = [
            .updateFields("x", IssueEdit(title: "t")),
            .setStatus("x", "open"), .setParent("x", "y"), .close("x", reason: "r"),
            .reopen("x", reason: nil), .create(NewIssue(title: "t"), dryRun: false),
            .addLabel("x", "pinned"), .removeLabel("x", "pinned"),
            .addBlocker("x", blocker: "y"), .removeBlocker("x", blocker: "y"),
            .initDatabase(prefix: "x"),
        ]
        #expect(reads.allSatisfy { $0.isReadOnly && $0.arguments.first == "--readonly" })
        #expect(writes.allSatisfy { !$0.isReadOnly && !$0.arguments.contains("--readonly") })
    }
}

@Suite("bd gateway")
struct BDGatewayTests {
    let workspace = BeadsWorkspace(projectDirectory: URL(fileURLWithPath: "/tmp/project"))
    let bd = URL(fileURLWithPath: "/opt/homebrew/bin/bd")

    @Test("every command runs the one bd executable against the chosen workspace")
    func runsInWorkspace() async throws {
        let runner = FakeRunner { _ in ok("[]") }
        let gateway = BDGateway(workspace: workspace, executable: bd, runner: runner)
        _ = try await gateway.run(.list)
        _ = try await gateway.run(.close("demo-1", reason: "done"))
        #expect(runner.invocations.map(\.executable) == [bd, bd])
        #expect(runner.invocations.map { Array($0.arguments.prefix(2)) } == [["-C", "/tmp/project"], ["-C", "/tmp/project"]])
        #expect(runner.invocations.map { Array($0.arguments.dropFirst(2)) } == [
            BDCommand.list.arguments, BDCommand.close("demo-1", reason: "done").arguments,
        ])
        #expect(runner.invocations.allSatisfy { $0.directory == nil })
    }

    @Test("init runs inside the folder instead of pointing -C at it, which bd refuses before init")
    func initRunsInFolder() async throws {
        let runner = FakeRunner { _ in ok("") }
        _ = try await BDGateway(workspace: workspace, executable: bd, runner: runner).run(.initDatabase(prefix: "p"))
        #expect(runner.invocations.map(\.arguments) == [BDCommand.initDatabase(prefix: "p").arguments])
        #expect(runner.invocations.map(\.directory) == [workspace.projectDirectory])
    }

    @Test("a failing command surfaces bd's own error message")
    func failure() async {
        let runner = FakeRunner { _ in CommandResult(exitCode: 1, stdout: Data(), stderr: "Error: database locked\n") }
        await #expect(throws: BeadsDataError.commandFailed(exitCode: 1, message: "Error: database locked")) {
            try await BDGateway(workspace: workspace, executable: bd, runner: runner).run(.statuses)
        }
    }

    @Test("previews are the exact command lines, including -C, quoted for a shell")
    func preview() {
        let gateway = BDGateway(workspace: workspace, executable: bd, runner: FakeRunner { _ in ok("") })
        #expect(gateway.preview(.reopen("demo-1", reason: "it's back")) == "bd -C /tmp/project reopen '--reason=it'\\''s back' --json -- demo-1")
        #expect(gateway.preview(.setParent("demo-1", nil)) == "bd -C /tmp/project update --parent= --json -- demo-1")
        #expect(gateway.preview(.initDatabase(prefix: "tile-engine")) ==
            "cd /tmp/project && bd init --non-interactive --skip-agents --skip-hooks --prefix=tile-engine")
    }
}

@Suite("Workspace detection")
struct WorkspaceDetectionTests {
    /// A folder with whatever `.beads` and `.git` entries the case needs.
    private func folder(beads: [String]?, git: String?) throws -> URL {
        let dir = try makeTempDirectory()
        if let beads {
            let beadsDir = dir.appendingPathComponent(".beads")
            try FileManager.default.createDirectory(at: beadsDir, withIntermediateDirectories: true)
            for name in beads { try Data().write(to: beadsDir.appendingPathComponent(name)) }
        }
        switch git {
        case "directory": try FileManager.default.createDirectory(at: dir.appendingPathComponent(".git"), withIntermediateDirectories: true)
        case "file": try Data("gitdir: /elsewhere/.git/worktrees/x\n".utf8).write(to: dir.appendingPathComponent(".git"))
        default: break
        }
        return dir
    }

    @Test("an initialised .beads folder is a database; an empty one is not, since bd would use a parent's")
    func database() throws {
        #expect(try BeadsWorkspace.inspect(folder(beads: ["metadata.json"], git: nil)).hasBeadsDatabase)
        #expect(try BeadsWorkspace.inspect(folder(beads: ["config.yaml"], git: nil)).hasBeadsDatabase)
        #expect(try BeadsWorkspace.inspect(folder(beads: ["beads.db"], git: nil)).hasBeadsDatabase)
        #expect(try !BeadsWorkspace.inspect(folder(beads: [], git: nil)).hasBeadsDatabase)
        #expect(try !BeadsWorkspace.inspect(folder(beads: nil, git: nil)).hasBeadsDatabase)
    }

    @Test("a git repository is a folder with .git inside it: a directory, or a worktree's .git file")
    func git() throws {
        #expect(try BeadsWorkspace.inspect(folder(beads: nil, git: "directory")).isGitRepository)
        #expect(try BeadsWorkspace.inspect(folder(beads: nil, git: "file")).isGitRepository)
        #expect(try !BeadsWorkspace.inspect(folder(beads: nil, git: nil)).isGitRepository)
    }

    @Test("choosing the .beads folder itself means its parent project, even before it is initialised")
    func beadsFolderChosen() throws {
        let project = try folder(beads: [], git: "directory")
        let inspection = BeadsWorkspace.inspect(project.appendingPathComponent(".beads"))
        #expect(inspection.projectDirectory == project.standardizedFileURL)
        #expect(!inspection.hasBeadsDatabase)
        #expect(inspection.isGitRepository)
    }

    @Test("resolve and inspect agree on what is a workspace")
    func resolveAgrees() throws {
        let yes = try folder(beads: ["metadata.json"], git: nil)
        let no = try folder(beads: [], git: "directory")
        #expect(try BeadsWorkspace.resolve(yes).projectDirectory == BeadsWorkspace.inspect(yes).projectDirectory)
        #expect(throws: BeadsDataError.notAWorkspace(path: no.path)) { try BeadsWorkspace.resolve(no) }
    }

    @Test("a gateway for a folder that is not yet a workspace points bd at the project, ready for init")
    func gatewayForNewWorkspace() throws {
        let project = try folder(beads: nil, git: "directory")
        let locator = BDExecutableLocator(environment: ["BD_PATH": "/usr/bin/true"], isExecutable: { _ in true })
        let gateway = try BDGateway.forNewWorkspace(at: project.appendingPathComponent(".beads"), locator: locator)
        #expect(gateway.workspace.projectDirectory == project.standardizedFileURL)
        #expect(gateway.preview(.initDatabase(prefix: "p")).hasPrefix("cd "))
    }
}

@Suite("Architecture: one way in and out of beads data")
struct ArchitectureTests {
    static let sources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Sources")

    /// Source files (relative to Sources/) whose text contains `needle`.
    func files(containing needle: String) throws -> [String] {
        let enumerator = FileManager.default.enumerator(at: Self.sources, includingPropertiesForKeys: nil)
        var hits: [String] = []
        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            if try String(contentsOf: url, encoding: .utf8).contains(needle) {
                hits.append(String(url.standardizedFileURL.path.dropFirst(Self.sources.standardizedFileURL.path.count + 1)))
            }
        }
        return hits.sorted()
    }

    @Test("only the process runner spawns processes")
    func processes() throws {
        #expect(try files(containing: "Process()") == ["BeadsData/CommandRunner.swift"])
    }

    @Test("only the gateway runs commands and builds bd arguments")
    func gatewayOnly() throws {
        #expect(try files(containing: "runner.run(") == ["BeadsData/BDGateway.swift"])
        #expect(try files(containing: "ProcessCommandRunner(") == ["BeadsData/BDGateway.swift"])
        #expect(try files(containing: "\"--readonly\"") == ["BeadsData/BDGateway.swift"])
    }

    @Test("only the gateway reads bd's storage files")
    func storageFiles() throws {
        #expect(try files(containing: "embeddeddolt") == ["BeadsData/BDGateway.swift"])
        #expect(try files(containing: "last-touched") == ["BeadsData/BDGateway.swift"])
    }

    @Test("only the composition root knows the data layer exists")
    func compositionRoot() throws {
        #expect(try files(containing: "import BeadsData") == ["Beady/AppSession.swift"])
    }
}

@Suite("bd update carries a whole edit")
struct UpdateFlagsTests {
    @Test("every changed field rides on one command, with values kept out of flag position")
    func flags() {
        let edit = IssueEdit(
            title: "Tile cache",
            notes: "note",
            priority: 0,
            type: "bug",
            assignee: "Ada",
            addedLabels: ["urgent", "offline"],
            removedLabels: ["stale"]
        )
        #expect(BDCommand.updateFields("demo-1", edit).arguments == [
            "update",
            "--title=Tile cache",
            "--notes=note",
            "--priority=0",
            "--type=bug",
            "--assignee=Ada",
            "--add-label=offline",
            "--add-label=urgent",
            "--remove-label=stale",
            "--json",
            "--",
            "demo-1",
        ])
    }

    @Test("clearing the assignee is an empty value, not a missing flag")
    func clearing() {
        #expect(BDCommand.updateFields("demo-1", IssueEdit(assignee: "")).arguments.contains("--assignee="))
    }

}

@Suite("bd history")
struct BDHistoryTests {
    @Test("commits carrying a snapshot each become versions, newest-first order preserved")
    func decodeHistory() throws {
        let json = """
        [
          {
            "CommitHash": "abc",
            "Committer": "root",
            "CommitDate": "2026-09-15T21:29:09.591-07:00",
            "Issue": {"id": "demo-1", "title": "Crash on cancel", "status": "in_progress", "priority": 0,
                      "issue_type": "bug", "assignee": "agent-tiles",
                      "created_at": "2026-09-16T04:26:56Z", "updated_at": "2026-09-16T04:29:09Z"}
          },
          {
            "CommitHash": "def",
            "Committer": "root",
            "CommitDate": "2026-09-15T21:26:56.000-07:00",
            "Issue": {"id": "demo-1", "title": "Crash on cancel", "status": "open", "priority": 2,
                      "issue_type": "bug",
                      "created_at": "2026-09-16T04:26:56Z", "updated_at": "2026-09-16T04:26:56Z"}
          },
          {"CommitHash": "ghi", "Committer": "root", "CommitDate": "not a date", "Issue": {}}
        ]
        """
        let versions = try BDJSON.decodeHistory(Data(json.utf8))
        #expect(versions.count == 2, "the unreadable commit is skipped, not fatal")
        #expect(versions.first?.issue.status == "in_progress")
        #expect(versions.first?.issue.priority == 0)
        #expect(versions.last?.issue.status == "open")
        // The commit date is what orders history; several commits can share an updated_at.
        #expect(versions.first!.date > versions.last!.date)

        let events = History.events(from: versions, activity: .empty)
        #expect(events.map(\.field) == ["status", "priority", "assignee", "created"])
    }

    @Test("the history command is read-only and asks bd for JSON")
    func historyCommand() {
        #expect(BDCommand.history("demo-1", limit: 50).isReadOnly)
        #expect(BDCommand.history("demo-1", limit: 50).arguments == ["--readonly", "history", "--limit", "50", "--json", "--", "demo-1"])
    }
}

@Suite("bd gateway: activity and change events")
struct BDGatewayActivityTests {
    /// A `.beads` folder with an interactions log, as bd writes one.
    func makeWorkspace(interactions: String) throws -> (BeadsWorkspace, BDGateway) {
        let dir = try makeTempDirectory()
        let beads = dir.appendingPathComponent(".beads")
        try FileManager.default.createDirectory(at: beads, withIntermediateDirectories: true)
        try Data(#"{"backend": "dolt"}"#.utf8).write(to: beads.appendingPathComponent("metadata.json"))
        try Data(interactions.utf8).write(to: beads.appendingPathComponent("interactions.jsonl"))
        let workspace = BeadsWorkspace(projectDirectory: dir)
        return (workspace, BDGateway(
            workspace: workspace,
            executable: URL(fileURLWithPath: "/usr/bin/false"),
            runner: FakeRunner { _ in ok("") }
        ))
    }

    @Test("reads bd's interaction log, newest first, skipping anything unreadable")
    func recentActivity() async throws {
        let interactions = """
        {"id": "int-1", "kind": "field_change", "created_at": "2026-09-15T14:00:00Z", "actor": "Dylan Thomas", "issue_id": "demo-1", "extra": {"field": "status"}}
        not json at all
        {"id": "int-2", "kind": "field_change", "created_at": "2026-09-15T14:05:00Z", "actor": "agent-7", "issue_id": "demo-2", "extra": {"field": "title"}}
        {"id": "int-3", "created_at": "2026-09-15T13:00:00Z", "actor": "Dylan Thomas", "issue_id": "demo-3"}

        """
        let (_, gateway) = try makeWorkspace(interactions: interactions)
        let since = try #require(ISO8601DateFormatter().date(from: "2026-09-15T13:30:00Z"))
        let log = try await gateway.recentActivity(since: since)
        #expect(log.entries.map(\.issueID) == ["demo-2", "demo-1"])
        #expect(log.entries.first?.actor == "agent-7")
        #expect(log.entries.first?.field == "title")
    }

    @Test("a missing interaction log is simply no activity")
    func missingLog() async throws {
        let dir = try makeTempDirectory()
        let beads = dir.appendingPathComponent(".beads")
        try FileManager.default.createDirectory(at: beads, withIntermediateDirectories: true)
        let gateway = BDGateway(
            workspace: BeadsWorkspace(projectDirectory: dir),
            executable: URL(fileURLWithPath: "/usr/bin/false"),
            runner: FakeRunner { _ in ok("") }
        )
        #expect(try await gateway.recentActivity(since: Date()).entries.isEmpty)
    }

    @Test("watching the workspace reports writes without touching the database")
    func watchesForChanges() async throws {
        let (workspace, gateway) = try makeWorkspace(interactions: "")
        let hits = Mutable(0)
        let watcher = gateway.watchChanges { hits.value += 1 }
        defer { watcher.stop() }

        // Let the stream start before writing, as bd would.
        try await Task.sleep(for: .milliseconds(300))
        let tokenBefore = gateway.changeToken()
        try Data("touched".utf8).write(to: workspace.beadsDirectory.appendingPathComponent("last-touched"))

        #expect(await waitUntil(seconds: 5) { hits.value > 0 }, "no change event arrived")
        #expect(gateway.changeToken() != tokenBefore)
    }

    @Test("a burst of writes wakes the app once, not once per file")
    func watchCoalescesBursts() async throws {
        let (workspace, _) = try makeWorkspace(interactions: "")
        let hits = Mutable(0)
        // A settle well above the burst's own spread, so a slow machine (a shared CI runner)
        // can't stretch six writes across two settle windows and make the test lie.
        let watcher = BDChangeWatcher(path: workspace.beadsDirectory.path, settle: 1.5) { hits.value += 1 }
        defer { watcher.stop() }
        try await Task.sleep(for: .milliseconds(300))

        // What an agent writing several beads looks like on disk.
        for index in 0..<6 {
            try Data("write \(index)".utf8).write(to: workspace.beadsDirectory.appendingPathComponent("issues.jsonl"))
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await waitUntil(seconds: 8) { hits.value > 0 })
        try await Task.sleep(for: .milliseconds(1800))
        #expect(hits.value == 1, "six file writes in a burst should mean one reload, not six")
    }

    @Test("stopping a watcher during a pending settle window drops the callback cleanly and releases the watcher")
    func stopCancelsPendingSettle() async throws {
        let (workspace, _) = try makeWorkspace(interactions: "")
        let hits = Mutable(0)
        weak var weakWatcher: BDChangeWatcher?
        func startAndStop() async throws {
            let watcher = BDChangeWatcher(path: workspace.beadsDirectory.path, settle: 0.4) { hits.value += 1 }
            weakWatcher = watcher
            try await Task.sleep(for: .milliseconds(200))
            try Data("write".utf8).write(to: workspace.beadsDirectory.appendingPathComponent("last-touched"))
            try await Task.sleep(for: .milliseconds(100))
            watcher.stop()
        }
        try await startAndStop()
        try await Task.sleep(for: .milliseconds(500))
        #expect(hits.value == 0)
        #expect(weakWatcher == nil, "watcher should deallocate once stopped and released")
    }

    @Test("writes after stop never invoke the callback")
    func writesAfterStopIgnored() async throws {
        let (workspace, _) = try makeWorkspace(interactions: "")
        let armed = Mutable(false)
        let hitsAfterStop = Mutable(0)
        let watcher = BDChangeWatcher(path: workspace.beadsDirectory.path, settle: 0.2) {
            if armed.value { hitsAfterStop.value += 1 }
        }
        try await Task.sleep(for: .milliseconds(100))
        watcher.stop()
        armed.value = true
        try Data("after-stop".utf8).write(to: workspace.beadsDirectory.appendingPathComponent("last-touched"))
        try await Task.sleep(for: .milliseconds(500))
        #expect(hitsAfterStop.value == 0)
    }
}

@Suite("bd's chatter stays out of the app")
struct BDNoiseTests {
    @Test("warnings on a successful command are ignored, not shown")
    func warningsIgnored() async throws {
        // bd prints an auto-export warning on every write when no Dolt remote is configured.
        // It goes to stderr with exit code 0, and the app must carry on as if it hadn't.
        let runner = FakeRunner { _ in
            CommandResult(
                exitCode: 0,
                stdout: Data(sampleListJSON.utf8),
                stderr: "beads: auto-export warning: no Dolt remote configured.\n"
            )
        }
        let gateway = BDGateway(
            workspace: BeadsWorkspace(projectDirectory: URL(fileURLWithPath: "/tmp/project")),
            executable: URL(fileURLWithPath: "/usr/bin/true"),
            runner: runner
        )
        let store = BDStore(gateway: gateway)
        let snapshot = try await store.loadSnapshot()
        #expect(snapshot.issues.count == 4, "the warning is noise, and the data is what matters")
    }
}

@Suite("What is in a chosen folder")
struct WorkspaceInspectionTests {
    func folder(_ names: [String]) throws -> URL {
        let project = try makeTempDirectory()
        let beads = project.appendingPathComponent(".beads")
        try FileManager.default.createDirectory(at: beads, withIntermediateDirectories: true)
        for name in names {
            if name.hasSuffix("/") {
                try FileManager.default.createDirectory(at: beads.appendingPathComponent(name), withIntermediateDirectories: true)
            } else {
                try Data().write(to: beads.appendingPathComponent(name))
            }
        }
        return project
    }

    @Test("a fresh clone has bd's tracked configuration and no database: initialised, with nothing to open yet")
    func freshClone() throws {
        let project = try folder(["config.yaml", "metadata.json", ".gitignore", "README.md"])
        defer { try? FileManager.default.removeItem(at: project) }
        let found = BeadsWorkspace.inspect(project)
        #expect(found.hasBeadsDatabase)
        #expect(!found.hasDatabaseFiles)
    }

    @Test("embedded storage, server storage and a legacy database file each count as a database being there")
    func databases() throws {
        for name in ["embeddeddolt/", "dolt/", "beads.db"] {
            let project = try folder(["config.yaml", name])
            defer { try? FileManager.default.removeItem(at: project) }
            #expect(BeadsWorkspace.inspect(project).hasDatabaseFiles, "\(name)")
        }
    }

    @Test("no .beads at all is neither")
    func nothing() throws {
        let project = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: project) }
        let found = BeadsWorkspace.inspect(project)
        #expect(!found.hasBeadsDatabase && !found.hasDatabaseFiles)
    }
}
