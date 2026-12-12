import AppKit
import BeadsCore
import BeadsData
import BeadsPresentation
import Foundation
import Observation
import UniformTypeIdentifiers

extension UTType {
    /// Declared in the bundle's Info.plist (scripts/bundle.sh) so Finder opens the files with
    /// Beady; the fallback keeps the bare SwiftPM binary working.
    static let beadyView = UTType("me.bitsby.beady.view") ?? UTType(filenameExtension: ViewLibrary.fileExtension) ?? .json
    static let beadyViews = UTType("me.bitsby.beady.views") ?? UTType(filenameExtension: ViewLibrary.bundleExtension) ?? .json
}

/// What the Get Beads alert shows: bd's bootstrap plan for the folder, and the exact command.
struct BootstrapOfferAlert {
    let offer: BootstrapOffer
    let command: String
}

/// What the Create Database alert shows: the plan, and the exact command line it will run.
struct NewDatabaseOffer {
    let plan: NewDatabasePlan
    let command: String
}

/// Composition root: turns a folder into a wired-up WorkspaceModel and remembers recents.
@MainActor
@Observable
final class AppSession {
    private(set) var model: WorkspaceModel? {
        // The window's undo manager holds unretained references into the model; a model being
        // replaced or closed must take its registrations with it.
        didSet { if oldValue !== model { oldValue?.detachUndoManager() } }
    }
    private(set) var workspace: BeadsWorkspace?
    private(set) var openError: String?
    private(set) var recentPaths: [String]
    /// A git repository without a database, waiting for the user's yes or no.
    private(set) var databaseOffer: NewDatabaseOffer?
    /// A folder with bd's configuration and no database, usually a fresh clone, waiting for a
    /// yes or no to bd's bootstrap plan.
    private(set) var bootstrapOffer: BootstrapOfferAlert?
    /// Non-nil while bd is creating or bootstrapping a database; lets the UI show progress and cancel.
    private(set) var databaseSetup: DatabaseSetupProgress? {
        didSet { ui.isSettingUpDatabase = databaseSetup != nil }
    }
    @ObservationIgnored private var databaseSetupTask: Task<Void, Never>?
    /// The setting: turn bd's change journal on in workspaces that don't have it. On by default;
    /// nil preferences (the offscreen snapshots) mean nothing is ever written.
    var turnsOnJournal: Bool {
        didSet { preferences?.set(turnsOnJournal, forKey: Self.turnsOnJournalKey) }
    }
    /// The language Beady is shown in, or nil for the system's. Stored under the key macOS
    /// itself reads for a per-app language, so this and System Settings can't disagree; bundles
    /// follow it from the next launch.
    var language: String? {
        didSet {
            guard let preferences else { return }
            if let stored = LanguageSetting.stored(for: language) {
                preferences.set(stored, forKey: LanguageSetting.key)
            } else {
                preferences.removeObject(forKey: LanguageSetting.key)
            }
        }
    }
    /// What this process launched with: when `language` differs, a relaunch is what applies it.
    private let languageAtLaunch: String?
    /// The setting: keep the Library the same on every Mac through iCloud's Key-Value Store. Off
    /// by default, and only a signed build can honour it.
    var syncsLibrary: Bool {
        didSet {
            preferences?.set(syncsLibrary, forKey: Self.syncsLibraryKey)
            updateLibrarySyncer()
        }
    }
    /// Whether this build carries the iCloud entitlement the setting needs.
    static var canSyncLibrary: Bool { UbiquitousLibraryStore.isEntitled }
    @ObservationIgnored private var librarySyncer: LibrarySyncer?
    /// Panels, sheets and column layout, shared with the menu bar.
    let ui: WorkspaceUI
    /// Appearance, themes and text size.
    let themes = ThemeStore()

    /// Reports bd's writes as they land, so the view refreshes without polling.
    @ObservationIgnored private var watcher: BDChangeWatcher?
    /// Reports changes to the view Library folder: a file dropped in, a sync, a hand edit.
    @ObservationIgnored private var libraryWatcher: BDChangeWatcher?
    /// A view file to import that arrived before a workspace was open.
    @ObservationIgnored private var pendingImports: [URL] = []
    /// What went wrong importing or exporting a view, for an alert.
    private(set) var viewFileError: String?

    private static let recentsKey = "recentWorkspaces"
    private static let syncsLibraryKey = "syncsLibraryWithiCloud"
    /// The bd issue prefix seen in each remembered workspace, by path, so the switcher can show
    /// it for workspaces that aren't open.
    private static let prefixesKey = "workspacePrefixes"
    private static let turnsOnJournalKey = "turnsOnEventsJournal"
    /// Workspaces where Beady turned bd's change journal on. One found off again later was
    /// turned off by hand (an Undo here, or `bd config` elsewhere), and is left that way.
    private static let journalsTurnedOnKey = "eventsJournalTurnedOn"

    /// Where view state is remembered; nil for the offscreen snapshots, which must not disturb
    /// the saved views.
    @ObservationIgnored private let preferences: UserDefaults?

    /// The Library tier of views: ~/Library/Application Support/Beady/views, one .beadyview each.
    /// Nil when preferences are off, so snapshots never touch it.
    @ObservationIgnored private let viewsDirectory: URL?
    /// Local JSONL activity log in ~/Library/Application Support/Beady/activity.jsonl.
    /// In-memory only when preferences are off (offscreen snapshots).
    let activityLog: AppActivityLog

    /// `--workspace <path>` on the command line wins over the most recent workspace.
    init(arguments: [String] = CommandLine.arguments, preferences: UserDefaults? = .standard) {
        self.preferences = preferences
        ui = WorkspaceUI(preferences: preferences)
        turnsOnJournal = preferences.map {
            $0.object(forKey: Self.turnsOnJournalKey) == nil || $0.bool(forKey: Self.turnsOnJournalKey)
        } ?? false
        // Read from Beady's own domain: `object(forKey:)` would answer with the system's list.
        let chosen = LanguageSetting.chosen(from: preferences?.persistentDomain(forName: Self.preferencesDomain)?[LanguageSetting.key])
        language = chosen
        languageAtLaunch = chosen
        syncsLibrary = preferences?.bool(forKey: Self.syncsLibraryKey) ?? false
        let supportDirectory = preferences == nil ? nil : FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Beady", isDirectory: true)
        viewsDirectory = supportDirectory?.appendingPathComponent("views", isDirectory: true)
        activityLog = AppActivityLog(fileURL: supportDirectory?.appendingPathComponent("activity.jsonl"))
        recentPaths = (UserDefaults.standard.stringArray(forKey: Self.recentsKey) ?? [])
            .filter { FileManager.default.fileExists(atPath: $0) }
        publishRecents()
        if let viewsDirectory {
            try? FileManager.default.createDirectory(at: viewsDirectory, withIntermediateDirectories: true)
            libraryWatcher = BDChangeWatcher(path: viewsDirectory.path) { [weak self] in
                Task { @MainActor in
                    self?.model?.reloadViews()
                    self?.librarySyncer?.sync()
                }
            }
        }
        updateLibrarySyncer()
        if let path = Self.value(of: "--workspace", in: arguments) ?? recentPaths.first {
            open(URL(fileURLWithPath: path))
        }
    }

    /// Opens a database, offers to make one in a git repository that has none, or says why
    /// neither can happen. The decision is `WorkspaceOpening`'s; this gathers the facts.
    func open(_ url: URL) {
        guard databaseSetup == nil else { return }
        let found = BeadsWorkspace.inspect(url)
        let folder = ChosenFolder(
            path: found.projectDirectory.path,
            hasBeadsDatabase: found.hasBeadsDatabase,
            isGitRepository: found.isGitRepository
        )
        switch WorkspaceOpening.decide(folder) {
        case .open:
            openWorkspace(url)
        case .askBootstrapPlan:
            askBootstrapPlan(url, path: found.projectDirectory.path)
        case .offerNewDatabase(let plan):
            forget(found.projectDirectory.path)
            offerNewDatabase(plan)
        case .refuse(let reason):
            forget(found.projectDirectory.path)
            openError = reason
        }
    }

    private func offerNewDatabase(_ plan: NewDatabasePlan) {
        do {
            // The same gateway that will run it builds the preview, so what's shown is what runs.
            let gateway = try BDGateway.forNewWorkspace(at: URL(fileURLWithPath: plan.projectPath))
            databaseOffer = NewDatabaseOffer(plan: plan, command: gateway.preview(.initDatabase(prefix: plan.prefix)))
            openError = nil
        } catch {
            openError = error.localizedDescription
        }
    }

    /// bd's configuration is in the folder and its database isn't. bd says what that means: a
    /// fresh clone whose beads are on the remote, a database kept elsewhere, or nothing at all.
    /// Whatever it is, the answer is bd's; with none, the folder opens as it always did.
    private func askBootstrapPlan(_ url: URL, path: String) {
        Task {
            let gateway = try? BDGateway.forNewWorkspace(at: url)
            let plan = try? await gateway?.bootstrapPlan()
            switch WorkspaceOpening.decide(plan, for: path) {
            case .open:
                openWorkspace(url)
            case .offer(let offer):
                forget(path)
                bootstrapOffer = BootstrapOfferAlert(offer: offer, command: gateway?.preview(.bootstrap) ?? "bd bootstrap --yes")
                openError = nil
            }
        }
    }

    /// Yes to bd's bootstrap plan: run it off the main thread, then open the folder.
    func runBootstrap() {
        guard let alert = bootstrapOffer, databaseSetup == nil else { return }
        bootstrapOffer = nil
        let url = URL(fileURLWithPath: alert.offer.projectPath)
        let progress = DatabaseSetupProgress(
            kind: .bootstrapping(clonesFromRemote: alert.offer.plan.clonesFromRemote),
            folderName: alert.offer.folderName,
            command: alert.command
        )
        startDatabaseSetup(
            progress,
            command: .bootstrap,
            at: url,
            errorMessage: { error in
                String(localized: "Couldn't set up the beads database in \(alert.offer.folderName): \(error.localizedDescription)", comment: "The folder's name, then bd's error")
            },
            onSuccess: { [weak self] in
                self?.openWorkspace(url)
            }
        )
    }

    /// No to the plan: nothing is written, and nothing is remembered.
    func declineBootstrap() {
        bootstrapOffer = nil
    }

    /// Yes to the offer: run bd init off the main thread, then open the folder like any other workspace.
    func createDatabase() {
        guard let offer = databaseOffer, databaseSetup == nil else { return }
        databaseOffer = nil
        let url = URL(fileURLWithPath: offer.plan.projectPath)
        let progress = DatabaseSetupProgress(
            kind: .creating,
            folderName: offer.plan.folderName,
            command: offer.command
        )
        startDatabaseSetup(
            progress,
            command: .initDatabase(prefix: offer.plan.prefix),
            at: url,
            errorMessage: { error in
                String(localized: "Couldn't create a beads database in \(offer.plan.folderName): \(error.localizedDescription)", comment: "The folder's name, then bd's error")
            },
            onSuccess: { [weak self] in
                self?.open(url)
            }
        )
    }

    /// Cancels an in-flight `bd init` or `bd bootstrap` (which terminates the child process) and clears the overlay.
    func cancelDatabaseSetup() {
        databaseSetupTask?.cancel()
        databaseSetupTask = nil
        databaseSetup = nil
    }

    private func startDatabaseSetup(
        _ progress: DatabaseSetupProgress,
        command: BDCommand,
        at url: URL,
        errorMessage: @escaping (Error) -> String,
        onSuccess: @escaping () -> Void
    ) {
        databaseSetup = progress
        openError = nil
        databaseSetupTask = Task {
            do {
                try await Self.runNewWorkspaceCommand(command, at: url)
                guard !Task.isCancelled, self.databaseSetup?.id == progress.id else { return }
                self.databaseSetup = nil
                self.databaseSetupTask = nil
                onSuccess()
            } catch {
                guard self.databaseSetup?.id == progress.id else { return }
                self.databaseSetup = nil
                self.databaseSetupTask = nil
                if error is CancellationError || Task.isCancelled { return }
                self.openError = errorMessage(error)
            }
        }
    }

    /// Runs `BDGateway.forNewWorkspace` and `gateway.run` off the main actor while inheriting
    /// structured task cancellation from the caller.
    private nonisolated static func runNewWorkspaceCommand(_ command: BDCommand, at url: URL) async throws {
        try Task.checkCancellation()
        let gateway = try BDGateway.forNewWorkspace(at: url)
        _ = try await gateway.run(command)
    }

    /// No to the offer: nothing is written, and nothing is remembered.
    func declineDatabase() {
        databaseOffer = nil
    }

    private func openWorkspace(_ url: URL) {
        do {
            // Everything that reads or writes beads goes through this one gateway.
            let gateway = try BDGateway.open(url)
            let store = BDStore(gateway: gateway)
            workspace = gateway.workspace
            let path = gateway.workspace.projectDirectory.path
            let workspaceName = gateway.workspace.displayName
            model = WorkspaceModel(
                title: workspaceName,
                store: store,
                preferences: preferences,
                viewsDirectory: viewsDirectory,
                journalPolicy: JournalPolicy(
                    turnsOnAutomatically: turnsOnJournal,
                    wasTurnedOffByHand: journalsTurnedOn.contains(path),
                    noteTurnedOn: { [weak self] in self?.rememberJournalTurnedOn(at: path) }
                ),
                syncCadence: syncCadence(at: path),
                noteSyncCadence: { [weak self] in self?.rememberSyncCadence($0, at: path) },
                liveSaveDelay: .milliseconds(300),
                onLogEvent: { [weak self] event in
                    self?.activityLog.append(event, workspaceName: workspaceName, workspacePath: path)
                }
            )
            openError = nil
            ui.currentWorkspacePath = path
            if let model { rememberPrefix(of: model, at: path) }
            watcher?.stop()
            // Passive FSEvents on bd's folder: every write touches a marker file and grows Dolt's
            // storage, so this fires within a moment of any agent's change. It stays the wake-up
            // even with bd's events journal on: following that journal would mean a bd process
            // held open for as long as the window is, and FSEvents costs nothing. The events
            // journal is read after the wake-up, to say who made the change.
            watcher = gateway.watchChanges { [weak self] in
                Task { @MainActor in
                    // The same folder holds the workspace's views: a pull or a hand edit shows up.
                    self?.model?.reloadViews()
                    await self?.model?.refreshIfChanged()
                }
            }
            remember(gateway.workspace.projectDirectory.path)
            if !pendingImports.isEmpty {
                let urls = pendingImports
                pendingImports = []
                importViews(from: urls)
            }
        } catch {
            openError = error.localizedDescription
        }
    }

    /// Workspace-level: remembered by path, because the journal is this database's setting,
    /// not this window's.
    private var journalsTurnedOn: [String] {
        preferences?.stringArray(forKey: Self.journalsTurnedOnKey) ?? []
    }

    /// How often each workspace syncs by itself (plan 0007), by folder, in seconds. This Mac's
    /// choice: it is not in bd's configuration, so no teammate or agent inherits it.
    private static let syncCadencesKey = "syncCadences"

    private func syncCadence(at path: String) -> SyncCadence {
        let saved = preferences?.dictionary(forKey: Self.syncCadencesKey) as? [String: Int] ?? [:]
        return SyncCadence(seconds: saved[path] ?? 0)
    }

    private func rememberSyncCadence(_ cadence: SyncCadence, at path: String) {
        guard let preferences else { return }
        var saved = preferences.dictionary(forKey: Self.syncCadencesKey) as? [String: Int] ?? [:]
        saved[path] = cadence == .manual ? nil : cadence.rawValue
        preferences.set(saved, forKey: Self.syncCadencesKey)
    }

    private func rememberJournalTurnedOn(at path: String) {
        guard let preferences else { return }
        preferences.set(JournalPolicy.remembering(path, in: journalsTurnedOn), forKey: Self.journalsTurnedOnKey)
    }

    /// ⌘P, for a workspace the setting left alone: the same write, listed under Changes with
    /// its Undo.
    func turnOnJournal() {
        guard let model else { return }
        Task { await report(await model.enableJournal()) }
    }

    func undo(_ entry: ChangeRecord) {
        guard let model else { return }
        Task { await report(await model.undo(entry)) }
    }

    func dismissOpenError() {
        openError = nil
    }

    func dismissViewFileError() {
        viewFileError = nil
    }

    // MARK: Library sync

    /// Runs the syncer while the setting is on and the build can; stops it otherwise.
    private func updateLibrarySyncer() {
        librarySyncer?.stop()
        librarySyncer = nil
        guard syncsLibrary, Self.canSyncLibrary, let preferences, let viewsDirectory else { return }
        let syncer = LibrarySyncer(directory: viewsDirectory, store: UbiquitousLibraryStore(), preferences: preferences) { [weak self] in
            self?.model?.reloadViews()
        }
        librarySyncer = syncer
        syncer.start()
    }

    // MARK: Language

    /// True once the language setting differs from the one this process launched with.
    var needsRelaunchForLanguage: Bool { language != languageAtLaunch }

    /// Starts a fresh copy of the app and quits this one, which is how a language change takes
    /// effect: bundles pick their language once, at launch. The bare SwiftPM binary has no
    /// bundle to reopen, so it only quits.
    func relaunch() {
        let url = Bundle.main.bundleURL
        guard url.pathExtension == "app" else {
            NSApp.terminate(nil)
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    // MARK: Reset Configuration

    /// The preferences domain a reset removes: the bundle's, or the inventory's name when running
    /// the bare binary.
    private static var preferencesDomain: String {
        Bundle.main.bundleIdentifier ?? ConfigurationInventory.preferencesDomain
    }

    /// What a reset would remove, counted from what is actually stored right now.
    func configurationInventory() -> ConfigurationInventory {
        let stored = preferences?.persistentDomain(forName: Self.preferencesDomain) ?? [:]
        return ConfigurationInventory(
            presentKeys: Set(stored.keys),
            recentWorkspaces: (stored[Self.recentsKey] as? [String])?.count ?? recentPaths.count,
            journalWorkspaces: (stored[Self.journalsTurnedOnKey] as? [String])?.count ?? 0,
            libraryViews: libraryViews.count
        )
    }

    /// The user's own views in the Library folder, read from disk so this works with no
    /// workspace open.
    private var libraryViews: [IssueView] {
        guard let viewsDirectory else { return [] }
        return ViewLibrary.load(from: viewsDirectory, preferences: nil).views.filter { !$0.isBuiltIn }
    }

    /// Writes every saved view to one .beadyviews file, for before a reset that deletes them.
    func exportLibraryViews() {
        let views = libraryViews
        guard !views.isEmpty else { return }
        let panel = NSSavePanel()
        panel.title = String(localized: "Export Saved Views")
        panel.nameFieldStringValue = "\(String(localized: "Beady views", comment: "Default file name for an export of every saved view")).\(ViewLibrary.bundleExtension)"
        panel.allowedContentTypes = [.beadyViews]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try ViewLibrary.documentData(for: views).write(to: url, options: .atomic)
        } catch {
            viewFileError = "\(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    /// Removes Beady's own settings on this Mac — the preferences domain, and the Library when
    /// asked — and returns to the welcome screen with defaults. In-memory state is put back first
    /// and the stores wiped last, so nothing written on the way back survives. No relaunch: the
    /// window and the stores reload in place.
    func resetConfiguration(deletingLibrary: Bool) {
        let plan = configurationInventory().plan(deletingLibrary: deletingLibrary)
        ui.showsResetConfiguration = false
        close()
        recentPaths = []
        pendingImports = []
        themes.restoreDefaults()
        turnsOnJournal = true
        language = nil
        syncsLibrary = false
        if plan.removesLibrary { activityLog.clear() }
        do {
            try ConfigurationReset.perform(
                plan,
                defaults: preferences ?? .standard,
                domain: Self.preferencesDomain,
                libraryFolder: viewsDirectory?.deletingLastPathComponent()
            )
        } catch {
            openError = String(localized: "Couldn't remove the Library folder: \(error.localizedDescription)")
        }
        // An empty Library folder is recreated so views can be saved again, and watched again,
        // since the watch died with the folder.
        if plan.removesLibrary, let viewsDirectory {
            try? FileManager.default.createDirectory(at: viewsDirectory, withIntermediateDirectories: true)
            libraryWatcher?.stop()
            libraryWatcher = BDChangeWatcher(path: viewsDirectory.path) { [weak self] in
                Task { @MainActor in
                    self?.model?.reloadViews()
                    self?.librarySyncer?.sync()
                }
            }
        }
    }

    // MARK: View files

    /// Imports every .beadyview / .beadyviews given — from Finder, a drop on the sidebar, or
    /// Import Views…. With no workspace open yet they wait for one: the Library is the user's,
    /// but the model that holds it comes with a workspace.
    func importViews(from urls: [URL]) {
        guard let model else {
            pendingImports += urls
            return
        }
        var failures: [String] = []
        for url in urls {
            do {
                try model.importViews(fromDocument: ViewLibrary.readDocument(at: url))
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        if !failures.isEmpty { viewFileError = failures.joined(separator: "\n") }
    }

    func chooseViewsToImport() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Import Views")
        panel.message = String(localized: "Choose .beadyview or .beadyviews files.")
        panel.prompt = String(localized: "Import", comment: "Open panel button")
        panel.allowedContentTypes = [.beadyView, .beadyViews]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK { importViews(from: panel.urls) }
    }

    /// Writes a view as saved to a file of the user's choosing.
    func exportView(_ id: IssueView.ID) {
        guard let model, let view = model.views.first(where: { $0.id == id }) else { return }
        let panel = NSSavePanel()
        panel.title = String(localized: "Export View")
        panel.nameFieldStringValue = view.exportFilename
        panel.allowedContentTypes = [.beadyView]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard let data = try model.exportDocument(for: id) else { return }
            try data.write(to: url, options: .atomic)
        } catch {
            viewFileError = "\(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    /// The view's filter and ordering as a `bd query` line, on the pasteboard.
    func copyAsBDCommand(_ id: IssueView.ID) {
        guard let model, let view = model.views.first(where: { $0.id == id }) else { return }
        let query = BDQueryRendering.query(for: view, catalog: model.snapshot?.catalog ?? .builtIn)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(query.commandLine, forType: .string)
    }

    #if DEBUG
    /// SnapshotMode's refresh harness only: one status change made through a second gateway — a
    /// separate bd process, the way an agent outside this app writes. Lives here because the
    /// composition root is the one place that may touch the data layer.
    func makeAgentWrite(settingStatusOf id: IssueID, to status: String) async throws {
        guard let workspace else { return }
        _ = try await BDGateway.open(workspace.projectDirectory).run(.setStatus(id, status))
    }
    #endif

    func close() {
        model?.flushLiveState()
        watcher?.stop()
        watcher = nil
        model = nil
        workspace = nil
        ui.currentWorkspacePath = nil
    }

    /// A folder to back up into — anywhere Time Machine or a sync service already reaches.
    func chooseBackupFolder() {
        guard let model else { return }
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose a Backup Folder")
        panel.message = String(localized: "bd will push this database there: tables, branches and history, not just the issues.")
        panel.prompt = String(localized: "Back Up Here", comment: "Open panel button")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await report(await model.startBackingUp(to: url.path)) }
    }

    /// Backup failures surface in the same alert as a workspace that wouldn't open.
    private func report(_ failure: String?) {
        guard let failure else { return }
        openError = failure
    }

    func chooseWorkspace() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Open Beads Workspace")
        panel.message = String(localized: "Choose a project folder containing .beads, or a git repository to create one in.")
        panel.prompt = String(localized: "Open", comment: "Open panel button")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        if panel.runModal() == .OK, let url = panel.url {
            open(url)
        }
    }

    private func remember(_ path: String) {
        recentPaths = WorkspaceSwitching.remembering(path, in: recentPaths)
        UserDefaults.standard.set(recentPaths, forKey: Self.recentsKey)
        publishRecents()
    }

    private func forget(_ path: String) {
        recentPaths = WorkspaceSwitching.forgetting(path, in: recentPaths)
        UserDefaults.standard.set(recentPaths, forKey: Self.recentsKey)
        publishRecents()
    }

    // MARK: The workspace switcher

    /// What the sidebar's switcher and the palette list: the recents with the prefixes seen in them.
    private func publishRecents() {
        let prefixes = preferences?.dictionary(forKey: Self.prefixesKey) as? [String: String] ?? [:]
        ui.recentWorkspaces = WorkspaceSwitching.recents(paths: recentPaths, prefixes: prefixes)
    }

    /// The prefix is read off the beads, which arrive after the open; watch the model's snapshot
    /// and note the prefix once it's there, and again when it changes.
    private func rememberPrefix(of model: WorkspaceModel, at path: String) {
        withObservationTracking {
            _ = model.snapshot
        } onChange: { [weak self, weak model] in
            Task { @MainActor in
                guard let self, let model, self.model === model else { return }
                if let prefix = model.issuePrefix, let preferences = self.preferences {
                    var prefixes = preferences.dictionary(forKey: Self.prefixesKey) as? [String: String] ?? [:]
                    if prefixes[path] != prefix {
                        prefixes[path] = prefix
                        preferences.set(prefixes, forKey: Self.prefixesKey)
                        self.publishRecents()
                    }
                }
                self.rememberPrefix(of: model, at: path)
            }
        }
    }

    /// ⌃⌘O: the next recent workspace, round the list.
    func switchToNextWorkspace() {
        guard let next = WorkspaceSwitching.next(after: ui.currentWorkspacePath, in: recentPaths) else { return }
        open(URL(fileURLWithPath: next))
    }

    /// The one place a command turns into an action, whether it came from the palette, a menu
    /// or a key. Anything the app can do is in `AppCommand`, so nothing can be reachable one way
    /// and missing the other.
    func run(_ command: AppCommand) {
        ui.showsPalette = false
        switch command {
        case .openWorkspace: chooseWorkspace()
        case .closeWorkspace: close()
        case .switchWorkspace(let path): open(URL(fileURLWithPath: path))
        case .nextWorkspace: switchToNextWorkspace()
        case .refresh: if let model { Task { await model.load() } }
        case .newBead: if model?.canEdit == true { ui.showsNewBead = true }
        case .editSelected: model?.beginEditingSelection()
        case .focusSearch: ui.focusSearch()
        case .addFilter: ui.showsFilterMenu = true
        case .clearFilters:
            model?.clearFilters()
            model?.searchText = ""
        case .displayOptions: ui.showsDisplayOptions = true
        case .toggleDetails: ui.details = ui.details.toggled()
        case .toggleGraphPane:
            ui.showsGraphPane.toggle()
            if ui.showsGraphPane { ui.showsInspector = true }
        case .showShortcuts: ui.showsShortcuts = true
        case .showView(let id): if let model { ui.switchView(to: id, in: model) }
        case .saveView: model?.save()
        case .saveViewAs: ui.promptSaveAsNewView(suggesting: model.map { $0.view.isBuiltIn ? "" : $0.view.name } ?? "")
        case .resetView: model?.reset()
        case .exportView(let id): exportView(id)
        case .copyAsBDCommand(let id): copyAsBDCommand(id)
        case .importViews: chooseViewsToImport()
        case .resetConfiguration:
            ui.showsResetConfiguration = true
            NSApp.activate(ignoringOtherApps: true)
        case .setLayout(let layout): model?.layout = layout
        case .setGrouping(let grouping): model?.grouping = grouping
        case .setOrdering(let sort): model?.ordering = sort
        case .goToIssue(let id, _):
            model?.selection = id
            // Not left to the view's onChange: going to the bead already selected changes nothing
            // there, and the pane should still come up for it.
            ui.follow(selection: id)
        case .toggleMark(let mark):
            if let model, let id = model.selection {
                Task { await model.toggleMark(mark, on: id) }
            }
        case .showGraph: ui.openGraph(focusing: model?.selection)
        case .goBack: model?.goBack()
        case .goForward: model?.goForward()
        case .focusSelected: if let id = model?.selection { model?.focus(on: id) }
        case .unfocus: model?.unfocus()
        case .expandAll: model?.expandAll()
        case .collapseAll: model?.collapseAll()
        case .toggleColumn(let column): ui.columns.setVisible(column, !ui.columns.isVisible(column))
        case .resetColumns: ui.columns.reset()
        case .setSidebarStyle(let style): themes.sidebarStyle = style
        case .backUpNow:
            if let model { Task { await report(await model.backUpNow()) } }
        case .setUpBackup: chooseBackupFolder()
        case .turnOnJournal: turnOnJournal()
        case .shareBeads:
            guard let model else { return }
            // The sheet starts from the repository's origin, which has to be asked for.
            Task {
                await model.refreshSetup()
                model.dismissSharingNotice()
                ui.promptShareBeads(origin: model.gitOrigin)
            }
        case .syncNow:
            if let model { Task { await model.syncNow() } }
        case .stopSync:
            model?.stopSync()
        case .workspaceSetup:
            if model != nil { ui.promptWorkspaceSetup() }
        case .showActivity:
            ui.openActivity()
        case .openSettings: NSApp?.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        case .chooseTheme: ui.showsThemes = true
        case .setTextSize(let size): themes.textSize = size
        case .setLanguage(let code):
            language = code
            if needsRelaunchForLanguage { ui.showsRelaunchPrompt = true }
        }
    }

    private static func value(of flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
}
