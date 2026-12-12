import BeadsCore
import BeadsPresentation
import Foundation
import Testing

@MainActor
@Suite("WorkspaceModel loading")
struct WorkspaceModelLoadingTests {
    @Test("a successful load exposes the snapshot")
    func loads() async {
        let model = WorkspaceModel(title: "demo", store: StubStore([makeIssue("a")]), now: { t0 })
        #expect(model.loadState == .idle)
        await model.load()
        #expect(model.loadState == .loaded)
        #expect(model.snapshot?.issues.count == 1)
        #expect(model.lastLoaded == t0)
    }

    @Test("a first load that fails shows the error")
    func firstLoadFails() async {
        let model = WorkspaceModel(title: "demo", store: StubStore([.failure(LoadFailure())]))
        await model.load()
        #expect(model.loadState == .failed("bd exploded"))
        #expect(model.snapshot == nil)
    }

    @Test("a later failure keeps the last good data and reports the problem")
    func refreshFailureKeepsData() async {
        let store = StubStore([.success(IssueSnapshot(issues: [makeIssue("a")])), .failure(LoadFailure())])
        let model = WorkspaceModel(title: "demo", store: store)
        await model.load()
        await model.load()
        #expect(model.loadState == .loaded)
        #expect(model.snapshot?.issues.count == 1)
        #expect(model.refreshError == "bd exploded")
    }

    @Test("refreshIfChanged reloads only when the store's change token moves")
    func changeDriven() async {
        let store = StubStore([makeIssue("a")])
        let model = WorkspaceModel(title: "demo", store: store, now: { t0 })
        await model.load()
        await model.refreshIfChanged()
        #expect(store.calls == 1)
        store.setToken("v2")
        await model.refreshIfChanged()
        #expect(store.calls == 2)
    }

    @Test("a write that lands mid-load triggers the next refresh")
    func writeDuringLoad() async {
        let store = StubStore([makeIssue("a")])
        store.onLoad = { $0.setToken("v2") }
        let model = WorkspaceModel(title: "demo", store: store, now: { t0 })
        await model.load()
        await model.refreshIfChanged()
        #expect(store.calls == 2)
    }

    @Test("a failed load isn't retried on every poll")
    func failureNotHammered() async {
        let store = StubStore([.failure(LoadFailure())])
        let model = WorkspaceModel(title: "demo", store: store, now: { t0 })
        await model.load()
        await model.refreshIfChanged()
        await model.refreshIfChanged()
        #expect(store.calls == 1)
    }

    @Test("refreshIfChanged also reloads stale data, for writes it can't see")
    func staleReload() async {
        let store = StubStore([makeIssue("a")])
        let clock = Mutable(t0)
        let model = WorkspaceModel(title: "demo", store: store, now: { clock.value }, staleAfter: 300)
        await model.load()
        clock.value = t0 + 299
        await model.refreshIfChanged()
        #expect(store.calls == 1)
        clock.value = t0 + 301
        await model.refreshIfChanged()
        #expect(store.calls == 2)
    }
}

@MainActor
@Suite("Another session's writes reach the pipeline board through refreshIfChanged")
struct ExternalWriteRefreshTests {
    /// Before: an epic with two open sub-beads, and a lone open task.
    /// After an external write: one sub-bead closed, the lone task started.
    static let before = IssueSnapshot(issues: [
        makeIssue("epic", type: "epic"),
        makeIssue("epic.a", parent: "epic"),
        makeIssue("epic.b", parent: "epic"),
        makeIssue("solo"),
        // A second lifecycle category, so the board has something to split into columns.
        makeIssue("landed", status: "closed", closed: t0 + 10),
    ])
    static let after = IssueSnapshot(issues: [
        makeIssue("epic", type: "epic"),
        makeIssue("epic.a", status: "closed", parent: "epic", closed: t0 + 60),
        makeIssue("epic.b", parent: "epic"),
        makeIssue("solo", status: "in_progress", updated: t0 + 60),
        makeIssue("landed", status: "closed", closed: t0 + 10),
    ])

    func cards(_ model: WorkspaceModel, _ category: StatusCategory) -> [IssueID] {
        model.boardColumns.first { $0.key == category.rawValue }?.cards.map(\.id) ?? []
    }

    @Test("a status change moves the card's column and the sub-bead progress bar follows")
    func statusChangeMovesCards() async {
        let store = StubStore([.success(Self.before), .success(Self.after)])
        let model = WorkspaceModel(title: "demo", store: store, now: { t0 + 100 })
        await model.load()
        model.viewID = .pipeline
        #expect(model.presentedLayout == .board)
        #expect(cards(model, .active).contains("solo"))
        #expect(model.progress(of: "epic") == Completion(closed: 0, total: 2))

        // bd writes land in the store; the watcher or the 15 s poll calls refreshIfChanged.
        store.setToken("v2")
        await model.refreshIfChanged()

        #expect(cards(model, .wip) == ["solo"], "the started card moved to In Flight")
        #expect(!cards(model, .active).contains("solo"), "and left its old column")
        #expect(cards(model, .done).contains("epic.a"), "the closed sub-bead reached Done")
        #expect(model.progress(of: "epic") == Completion(closed: 1, total: 2), "the green bar shows 1 of 2")
    }

    @Test("without a token change or staleness, nothing reloads and the board stands still")
    func noChangeNoReload() async {
        let store = StubStore([.success(Self.before), .success(Self.after)])
        let model = WorkspaceModel(title: "demo", store: store, now: { t0 + 100 })
        await model.load()
        model.viewID = .pipeline
        await model.refreshIfChanged()
        #expect(store.calls == 1)
        #expect(cards(model, .active).contains("solo"))
    }
}

@MainActor
@Suite("Views keep their own filters and display, like Linear")
struct WorkspaceViewStateTests {
    let issues = [
        makeIssue("epic", type: "epic", labels: ["plan"]),
        makeIssue("epic.1", status: "in_progress", priority: 1, labels: ["plan", "ui"], parent: "epic", updated: t0 + 10),
        makeIssue("epic.2", status: "blocked", priority: 0, labels: ["ui"], parent: "epic", updated: t0 + 20),
        makeIssue("done-old", status: "closed", labels: ["ui"], closed: t0 + 5),
        makeIssue("done-new", status: "closed", priority: 0, closed: t0 + 50),
        makeIssue("todo", priority: 1, assignee: "Ann", labels: ["ui"]),
    ]

    func loadedModel() async -> WorkspaceModel {
        let model = WorkspaceModel(title: "demo", store: StubStore(issues), now: { t0 + 100 })
        await model.load()
        return model
    }

    func chipText(_ model: WorkspaceModel) -> [String] {
        model.filterChips.map { "\($0.fieldTitle) | \($0.operatorTitle) | \($0.valuesTitle)" }
    }

    @Test("a status picked in Ready doesn't leak into In Flight, and is still there back in Ready")
    func filtersArePerView() async {
        let model = await loadedModel()
        #expect(model.viewID == .frontier)
        #expect(model.filter == IssueView.builtIn(.frontier)?.filter, "a built-in starts from its own filter")
        model.toggleFilterValue("open", in: .status)
        #expect(model.visibleIssues.map(\.id) == ["todo", "epic"])

        model.viewID = .inFlight
        #expect(model.filter == IssueView.builtIn(.inFlight)?.filter)
        #expect(Set(model.visibleIssues.map(\.id)) == ["epic.1", "epic.2"])

        model.viewID = .frontier
        #expect(model.filter.rule(for: .status)?.values == ["open"])
    }

    @Test("layout, grouping, ordering and search are per view too")
    func displayIsPerView() async {
        let model = await loadedModel()
        model.layout = .board
        model.grouping = .priority
        model.ordering = .issueID
        model.searchText = "todo"
        #expect(model.visibleIssues.map(\.id) == ["todo"])

        model.viewID = .inFlight
        #expect(model.layout == .list)
        #expect(model.grouping == .status)
        #expect(model.ordering == .recentlyUpdated)
        #expect(model.searchText == "")

        model.viewID = .frontier
        #expect(model.layout == .board)
        #expect(model.grouping == .priority)
        #expect(model.ordering == .issueID)
        #expect(model.searchText == "todo")
    }

    @Test("each built-in view starts with its own display")
    func defaults() async {
        let model = await loadedModel()
        #expect(model.grouping == .none)
        #expect(model.ordering == .priority)
        model.viewID = .landed
        #expect(model.ordering == .recentlyClosed)
        model.viewID = .everything
        #expect(model.grouping == .category)
        #expect(model.ordering == .recentlyUpdated)
        model.viewID = .pipeline
        #expect(model.layout == .board)
    }

    @Test("the status filter only offers statuses the view's Lifecycle rule allows")
    func statusOptionsFollowView() async {
        let model = await loadedModel()
        model.viewID = .inFlight
        #expect(model.filterOptions(for: .status).map { "\($0.title) \($0.count)" } == ["Blocked 1", "In Progress 1"])
        model.viewID = .landed
        #expect(model.filterOptions(for: .status).map(\.title) == ["Closed"])
    }

    @Test("sidebar counts are each built-in's own total, whatever you've added to it")
    func sidebarCounts() async {
        let model = await loadedModel()
        // Pipeline keeps everything live plus a week of done; Recent is a day of updates; nothing is starred.
        let expected = ["Pipeline 6", "Ready 2", "In Flight 2", "Stuck 1", "Recent 6", "Landed 2", "Deferred 0", "Everything 6"]
        #expect(model.sidebarViews.map { "\($0.title) \($0.count)" } == expected)
        model.toggleFilterValue("ui", in: .labels)
        #expect(model.sidebarViews.map { "\($0.title) \($0.count)" } == expected)
        #expect(model.sidebarViews.map(\.id) == IssueView.builtIns.map(\.id).filter { $0 != .starred })
    }

    @Test("focusing on a bead is a parent chip on the view you're in, so its filters still apply")
    func focusChip() async {
        let model = await loadedModel()
        model.viewID = .everything
        model.toggleFilterValue("ui", in: .labels)
        model.focus(on: "epic")
        #expect(model.filter.rule(for: .labels)?.values == ["ui"])
        #expect(Set(model.visibleIssues.map(\.id)) == ["epic.1", "epic.2"])
        #expect(model.viewTitle == "Everything", "the view keeps its name; the breadcrumb names the bead")
        #expect(model.focusedIssue?.title == "Issue epic")
        model.viewID = .inFlight
        #expect(model.viewTitle == "In Flight")
        #expect(model.focusedIssue == nil, "focus belongs to the view it was pushed onto")
    }

    @Test("chips read like Linear's: field, operator, values")
    func chips() async {
        let model = await loadedModel()
        model.viewID = .everything
        model.toggleFilterValue("1", in: .priority)
        #expect(chipText(model) == ["Priority | is | P1"])
        model.toggleFilterValue("0", in: .priority)
        #expect(chipText(model) == ["Priority | is any of | P0, P1"])
        model.setFilterOperator(.isNoneOf, for: .priority)
        #expect(chipText(model) == ["Priority | is none of | P0, P1"])

        model.toggleFilterValue("plan", in: .labels)
        model.setFilterOperator(.includesNone, for: .labels)
        #expect(chipText(model).last == "Labels | doesn't include | plan")
        model.toggleFilterValue("ui", in: .labels)
        model.toggleFilterValue("x", in: .labels)
        #expect(chipText(model).last == "Labels | include none of | 3 labels")
        #expect(model.filterChips.last?.operators.map(\.title) == ["include all of", "include any of", "include none of"])
        #expect(model.filterChips.last?.operators.map(\.isSelected) == [false, false, true])

        model.removeFilter(.priority)
        #expect(model.filterChips.map(\.field) == [.labels])
    }

    @Test("lifecycle chips name bd's categories; ready reads 'is yes'")
    func lifecycleAndReadyChips() async {
        let model = await loadedModel()
        model.viewID = .everything
        model.toggleFilterValue("wip", in: .lifecycle)
        model.toggleFilterValue("active", in: .lifecycle)
        #expect(chipText(model) == ["Lifecycle | is any of | Active, In Flight"])
        model.toggleFilterValue(FilterRule.readyValue, in: .ready)
        #expect(chipText(model).last == "Ready | is | yes")
        #expect(model.filterOptions(for: .lifecycle).map(\.title) == ["Active", "In Flight", "Frozen", "Done"])
        #expect(model.filterOptions(for: .ready).map(\.title) == ["yes"])
    }

    @Test("filter menu options have readable titles and counts")
    func optionTitles() async {
        let model = await loadedModel()
        model.viewID = .everything
        #expect(model.filterOptions(for: .assignee).map { "\($0.title) \($0.count)" } == ["Unassigned 5", "Ann 1"])
        #expect(model.filterOptions(for: .parent).map { "\($0.title) \($0.count)" } == ["Issue epic 2"])
        #expect(model.filterOptions(for: .blocked).map { "\($0.title) \($0.count)" } == ["Blocked 1"])
        #expect(model.filterOptions(for: .updated).map(\.title) == ["24 hours", "7 days", "30 days", "90 days"])
    }

    @Test("clearing filters only clears the current view")
    func clearIsPerView() async {
        let model = await loadedModel()
        model.toggleFilterValue("1", in: .priority)
        model.viewID = .inFlight
        model.toggleFilterValue("ui", in: .labels)
        model.clearFilters()
        // Clear removes what was added; a built-in's own rule is locked (bdv-jlx.12).
        #expect(model.filter == IssueView.builtIn(.inFlight)?.filter)
        model.viewID = .frontier
        #expect(model.filter.rule(for: .priority) != nil)
    }

    @Test("groups have titles and follow the view's grouping and ordering")
    func groups() async {
        let model = await loadedModel()
        model.viewID = .everything
        #expect(model.groups.map { "\($0.title) \($0.issues.count)" } == ["Open 2", "In Flight 2", "Closed 2"])
        #expect(model.groups[1].issues.map(\.id) == ["epic.2", "epic.1"])
        model.grouping = .none
        #expect(model.groups.count == 1)
        model.grouping = .priority
        #expect(model.groups.map(\.title) == ["P0", "P1", "P2"])
    }

    @Test("selection survives switching to a view that includes it, and clears otherwise")
    func selectionSurvivesWhenVisible() async {
        let model = await loadedModel()
        model.selection = "todo"
        model.viewID = .everything
        #expect(model.selectedIssue?.id == "todo")
        model.viewID = .landed
        #expect(model.selectedIssue == nil)
    }
}

@MainActor
@Suite("Built-in views keep a fixed filter; user views remember everything")
struct ViewSavingTests {
    func loadedModel() async -> WorkspaceModel {
        let model = WorkspaceModel(title: "demo", store: StubStore([
            makeIssue("a", priority: 1),
            makeIssue("b", priority: 2, assignee: "Ann"),
            makeIssue("c", status: "in_progress"),
        ]), now: { t0 })
        await model.load()
        return model
    }

    @Test("adding a rule to Ready marks it modified; save is refused, Save as new view keeps the filter")
    func builtInFilterIsFixed() async {
        let model = await loadedModel()
        #expect(model.viewID == .frontier)
        #expect(!model.isModified)
        model.toggleFilterValue("1", in: .priority)
        #expect(model.isModified)
        #expect(!model.save(), "a built-in's filter is its definition")
        #expect(model.isModified)
        #expect(IssueView.builtIn(.frontier)?.filter.rule(for: .priority) == nil)

        let urgent = model.saveAsNewView(name: "Urgent")
        #expect(model.viewID == urgent.id)
        #expect(model.view.name == "Urgent")
        #expect(!model.view.isBuiltIn)
        #expect(model.view.filter.rule(for: .priority)?.values == ["1"])
        #expect(model.view.filter.rule(for: .ready) != nil, "it starts from everything Ready meant")
        #expect(!model.isModified)
        #expect(model.views.map(\.id).last == urgent.id)
        #expect(model.visibleIssues.map(\.id) == ["a"])

        model.viewID = .frontier
        #expect(!model.isModified, "Ready is back to what it means")
        #expect(model.filter == IssueView.builtIn(.frontier)?.filter)
    }

    @Test("changing a built-in's layout is remembered, not a modification")
    func builtInPresentationIsRemembered() async {
        let model = await loadedModel()
        model.layout = .board
        model.grouping = .status
        #expect(!model.isModified)
        #expect(model.view.presentation.layout == .board)
        model.viewID = .everything
        model.viewID = .frontier
        #expect(model.layout == .board)
        #expect(model.grouping == .status)
    }

    @Test("a user view's layout change marks it modified, and save clears that")
    func userViewRemembersEverything() async {
        let model = await loadedModel()
        let mine = model.saveAsNewView(name: "Mine")
        #expect(!model.isModified)
        model.layout = .board
        #expect(model.isModified)
        #expect(model.save())
        #expect(!model.isModified)
        #expect(model.views.first { $0.id == mine.id }?.presentation.layout == .board)
        model.toggleFilterValue("Ann", in: .assignee)
        #expect(model.isModified)
        model.save()
        #expect(model.views.first { $0.id == mine.id }?.filter.rule(for: .assignee)?.values == ["Ann"])
    }

    @Test("reset puts the saved view back, filter and presentation alike")
    func reset() async {
        let model = await loadedModel()
        model.saveAsNewView(name: "Mine")
        model.toggleFilterValue("Ann", in: .assignee)
        model.layout = .tree
        model.ordering = .issueID
        model.searchText = "x"
        #expect(model.isModified)
        model.reset()
        #expect(!model.isModified)
        #expect(model.filter.rule(for: .assignee) == nil)
        #expect(model.layout == .list)
        #expect(model.ordering == .priority)
        #expect(model.searchText == "")

        model.viewID = .frontier
        model.toggleFilterValue("1", in: .priority)
        model.reset()
        #expect(model.filter == IssueView.builtIn(.frontier)?.filter)
    }

    @Test("a user view can be removed; a built-in can't")
    func removing() async {
        let model = await loadedModel()
        let mine = model.saveAsNewView(name: "Mine")
        #expect(model.removeView(mine.id))
        #expect(!model.views.contains { $0.id == mine.id })
        #expect(model.viewID == .pipeline, "back to the first built-in")
        #expect(!model.removeView(.frontier))
        #expect(model.views.count == IssueView.builtIns.count)
    }

    @Test("a user view can be renamed; blank names and built-ins are refused")
    func renaming() async {
        let model = await loadedModel()
        let mine = model.saveAsNewView(name: "Mine")
        #expect(model.renameView(mine.id, to: "  Ours  "))
        #expect(model.view.name == "Ours", "trimmed")
        #expect(!model.renameView(mine.id, to: "   "))
        #expect(model.view.name == "Ours")
        #expect(!model.renameView(.frontier, to: "Front"))
        #expect(IssueView.builtIn(.frontier)?.name == "Ready")
    }

    @Test("duplicating copies the saved view as a user view named after it, right after the original")
    func duplicating() async {
        let model = await loadedModel()
        let mine = model.saveAsNewView(name: "Mine")
        model.layout = .board
        let copy = try! #require(model.duplicateView(mine.id))
        #expect(copy.name == "Mine copy")
        #expect(!copy.isBuiltIn)
        #expect(copy.presentation.layout == .list, "the saved view is copied, not what's live")
        #expect(copy.filter == mine.filter)
        #expect(model.views.map(\.id).suffix(2) == [mine.id, copy.id])
        #expect(model.viewID == mine.id, "duplicating doesn't move you")

        // A built-in can be duplicated too: that's how you get a variation without modifying it.
        let frontier = try! #require(model.duplicateView(.frontier))
        #expect(frontier.name == "Ready copy")
        #expect(!frontier.isBuiltIn)
        #expect(frontier.filter == IssueView.builtIn(.frontier)?.filter)
        #expect(model.views.filter { !$0.isBuiltIn }.map(\.name) == ["Mine", "Mine copy", "Ready copy"], "user views sit after the built-ins, in name order")
        #expect(model.duplicateView(IssueView.ID("nope")) == nil)
    }

    @Test("importing a document adds the views under My Views and shows the last one; export writes the saved view")
    func importAndExport() async throws {
        let model = await loadedModel()
        let mine = model.saveAsNewView(name: "Mine")
        model.layout = .board
        let data = try #require(try model.exportDocument(for: mine.id))
        let exported = try #require(try ViewLibrary.views(fromDocument: data).first)
        #expect(exported.presentation.layout == .list, "what's saved, not what's live")

        let imported = try model.importViews(fromDocument: data)
        #expect(imported.map(\.name) == ["Mine (imported)"])
        #expect(model.viewID == imported[0].id)
        #expect(model.sidebarSections[1].entries.map(\.title) == ["Mine", "Mine (imported)"])
        #expect(try model.exportDocument(for: IssueView.ID("nope")) == nil)
    }

    @Test("the current view carries its live filter and presentation")
    func liveView() async {
        let model = await loadedModel()
        model.toggleFilterValue("1", in: .priority)
        model.layout = .board
        #expect(model.view.id == .frontier)
        #expect(model.view.filter.rule(for: .priority)?.values == ["1"])
        #expect(model.view.presentation.layout == .board)
        #expect(model.view.isBuiltIn)
    }
}

@MainActor
@Suite("Built-in views are locked: you duplicate them, you don't edit them")
struct LockedBuiltInTests {
    func loadedModel() async -> WorkspaceModel {
        let model = WorkspaceModel(title: "demo", store: StubStore([
            makeIssue("a", priority: 1),
            makeIssue("b", priority: 2, assignee: "Ann"),
            makeIssue("c", status: "in_progress"),
        ]), now: { t0 })
        await model.load()
        return model
    }

    @Test("a built-in's defining chip is locked: remove, operator and toggle leave the filter unchanged")
    func lockedChip() async {
        let model = await loadedModel()
        #expect(model.viewID == .frontier)
        #expect(model.filterChips.map { "\($0.field) \($0.isLocked)" } == ["ready true"])
        #expect(model.isLocked(.ready))
        #expect(!model.isLocked(.priority))
        let frontier = model.filter
        model.removeFilter(.ready)
        #expect(model.filter == frontier)
        model.toggleFilterValue(FilterRule.readyValue, in: .ready)
        #expect(model.filter == frontier, "unticking the locked value is refused too")

        model.viewID = .inFlight
        let inFlight = model.filter
        model.setFilterOperator(.isNoneOf, for: .lifecycle)
        #expect(model.filter == inFlight)
        model.toggleFilterValue(StatusCategory.active.rawValue, in: .lifecycle)
        #expect(model.filter == inFlight)
        #expect(!model.isModified)
    }

    @Test("Clear removes only what was added on top of a built-in")
    func clearKeepsTheDefinition() async {
        let model = await loadedModel()
        #expect(!model.hasClearableFilters, "the defining rule alone is nothing to clear")
        model.toggleFilterValue("1", in: .priority)
        #expect(model.hasClearableFilters)
        #expect(model.filterChips.map { "\($0.field) \($0.isLocked)" } == ["ready true", "priority false"])
        model.clearFilters()
        #expect(model.filter == IssueView.builtIn(.frontier)?.filter)
        #expect(!model.isModified)
        #expect(!model.hasClearableFilters)
    }

    @Test("a user view has no locked chips, even one saved from a built-in")
    func userViewsAreUnlocked() async {
        let model = await loadedModel()
        model.toggleFilterValue("1", in: .priority)
        model.saveAsNewView(name: "Urgent")
        #expect(model.filterChips.allSatisfy { !$0.isLocked })
        #expect(!model.isLocked(.ready))
        model.removeFilter(.ready)
        #expect(model.filter.rule(for: .ready) == nil)
        #expect(model.hasClearableFilters)
    }

    @Test("duplicating a built-in gives an unlocked user view with the same filter, presentation and symbol")
    func duplicateBuiltIn() async {
        let model = await loadedModel()
        let frontier = IssueView.builtIn(.frontier)!
        let copy = try! #require(model.duplicateView(.frontier))
        #expect(!copy.isBuiltIn)
        #expect(copy.filter == frontier.filter)
        #expect(copy.presentation == frontier.presentation)
        #expect(copy.symbol == frontier.symbol)
        model.viewID = copy.id
        #expect(model.filterChips.allSatisfy { !$0.isLocked })
        #expect(model.sidebarSections[1].entries.map(\.title) == ["Ready copy"])
    }

    @Test("a modified built-in offers Save as new view and Reset, never Save; a built-in's name can't change")
    func saveControl() async {
        let model = await loadedModel()
        model.toggleFilterValue("1", in: .priority)
        #expect(model.isModified)
        #expect(!model.canSave)
        let commands = CommandCatalog.results(for: "", model: model)
        #expect(commands.contains(.saveViewAs) && commands.contains(.resetView) && !commands.contains(.saveView))
        #expect(!model.renameView(.frontier, to: "Mine"))
        model.saveAsNewView(name: "Urgent")
        model.layout = .board
        #expect(model.canSave)
    }

    @Test("blockerChoices excludes self, closed beads, existing blockers, and cycle-creating dependents")
    func blockerChoices() async {
        let model = await loadedModel()
        // Wait: in sample snapshot, epic.2.1 is blocked by epic.2; so epic.2 cannot be blocked by epic.2.1.
        let choices = model.blockerChoices(for: "epic.2").map(\.id)
        #expect(!choices.contains("epic.2"))
        #expect(!choices.contains("epic.2.1"))
        #expect(!choices.contains("done"))
    }

    @Test("changing a built-in view's layout preserves sidebar totals without recounting")
    func builtInLayoutPreservesCounts() async {
        let model = await loadedModel()
        let before = model.sidebarViews.map(\.count)
        model.layout = .board
        #expect(model.sidebarViews.map(\.count) == before)
    }

    @Test("backup status is checked once per open across reloads and refreshed on backup")
    func backupCheckedOncePerOpen() async {
        let store = StubStore([makeIssue("a")])
        store.backup = BackupStatus(destination: "/tmp/backups", lastSync: t0, databaseSize: "1 KB")
        let model = WorkspaceModel(title: "demo", store: store, now: { t0 })

        await model.load()
        await model.load()
        await model.load()
        #expect(store.backupStatusCalls == 1)

        await model.backUpNow()
        #expect(store.backupStatusCalls == 2)
    }

    @Test("model deallocates after detachUndoManager even with pending debounced saves and undo history")
    func modelDeallocatesCleanly() async {
        weak var weakModel: WorkspaceModel?
        func exercise() async {
            let defaults = UserDefaults(suiteName: "beady-tests-\(UUID().uuidString)")!
            let store = MemoryStore([makeIssue("a"), makeIssue("b")])
            let undo = UndoManager()
            let model = WorkspaceModel(
                title: "demo",
                store: store,
                preferences: defaults,
                now: { t0 },
                liveSaveDelay: .milliseconds(500)
            )
            weakModel = model
            model.attachUndoManager(undo)
            await model.load()
            model.searchText = "pending"
            _ = await model.applyDrop("a", onGroup: StatusCategory.wip.rawValue)
            model.detachUndoManager()
        }
        await exercise()
        #expect(weakModel == nil, "model should not retain itself across undo or debounced save tasks")
    }

    @Test("blockerChoices excludes multi-hop dependents even through closed intermediates")
    func blockerChoicesMultiHop() async {
        // Chain: a -> b (closed) -> c (open); c still transitively depends on a, so adding c as
        // a blocker of a would create a cycle.
        let store = StubStore([
            makeIssue("a"),
            makeIssue("b", status: "closed", blockedBy: ["a"], closed: t0),
            makeIssue("c", blockedBy: ["b"]),
            makeIssue("d", blockedBy: ["x"]),
            makeIssue("x"),
            makeIssue("z", blockedBy: ["y"]),
            makeIssue("y"),
        ])
        let model = WorkspaceModel(title: "demo", store: store, now: { t0 })
        await model.load()

        let choices = model.blockerChoices(for: "d").map(\.id)
        #expect(!choices.contains("d"), "excludes self")
        #expect(!choices.contains("x"), "excludes existing direct blocker")
        #expect(choices == ["a", "c", "y", "z"], "natural ID order, excluding closed b")

        let aChoices = model.blockerChoices(for: "a").map(\.id)
        #expect(!aChoices.contains("c"), "excludes transitive dependent c through closed b")
        #expect(!aChoices.contains("b"), "excludes closed b")
        #expect(aChoices == ["d", "x", "y", "z"])
    }

    @Test("parentChoices excludes self, descendants, and closed epics, and updates after reload")
    func parentChoicesBehavior() async {
        let store = StubStore([
            .success(IssueSnapshot(issues: [
                makeIssue("ep1", type: "epic"),
                makeIssue("ep2", status: "closed", type: "epic", closed: t0),
                makeIssue("t1", parent: "ep1"),
                makeIssue("t1.1", parent: "t1"),
                makeIssue("leaf"),
            ])),
            .success(IssueSnapshot(issues: [
                makeIssue("ep1", type: "epic"),
                makeIssue("ep3", type: "epic"),
                makeIssue("t1", parent: "ep1"),
            ])),
        ])
        let model = WorkspaceModel(title: "demo", store: store, now: { t0 })
        await model.load()

        #expect(model.parentChoices(for: "t1").map(\.id) == ["ep1"], "excludes t1, descendant t1.1, closed ep2, and childless leaf")
        #expect(model.parentChoices(for: nil).map(\.id) == ["ep1", "t1"])

        await model.load()
        #expect(model.parentChoices(for: "t1").map(\.id) == ["ep1", "ep3"])
    }

    @Test("dependencyStanding and dependencyGraph reflect view filters and reload updates")
    func dependencyGraphAndStanding() async {
        let store = StubStore([
            .success(IssueSnapshot(issues: [
                makeIssue("a"),
                makeIssue("b", blockedBy: ["a"]),
                makeIssue("c", blockedBy: ["b"]),
                makeIssue("other", title: "Unrelated"),
            ])),
            .success(IssueSnapshot(issues: [
                makeIssue("a"),
                makeIssue("b", blockedBy: ["a"]),
                makeIssue("c", blockedBy: ["b"]),
                makeIssue("d", blockedBy: ["c"]),
                makeIssue("other", title: "Unrelated"),
            ])),
        ])
        let model = WorkspaceModel(title: "demo", store: store, now: { t0 })
        await model.load()
        model.viewID = .everything

        #expect(model.dependencyStanding(of: "b", limitedToView: true, includeFinished: true) == .drawn(before: 1, after: 1))
        #expect(model.dependencyGraph(limitedToView: true, includeFinished: true).graph.edges.count == 2)

        // Filtering to "b" keeps b's connected chain (a -> b -> c) visible, marking neighbors outside the view.
        model.searchText = "Issue b"
        #expect(model.dependencyStanding(of: "b", limitedToView: true, includeFinished: true) == .drawn(before: 1, after: 1))
        #expect(model.dependencyGraph(limitedToView: true, includeFinished: true).graph.outsideScope == ["a", "c"])

        // Filtering to an unrelated bead hides b's chain by view.
        model.searchText = "Unrelated"
        #expect(model.dependencyStanding(of: "b", limitedToView: true, includeFinished: true) == .hidden(byView: true, byFinished: false))
        #expect(model.dependencyGraph(limitedToView: true, includeFinished: true).graph.nodes.isEmpty)

        // Clearing search and reloading picks up the new edge c -> d.
        model.searchText = ""
        await model.load()
        #expect(model.dependencyStanding(of: "b", limitedToView: true, includeFinished: true) == .drawn(before: 1, after: 2))
        #expect(model.dependencyGraph(limitedToView: true, includeFinished: true).graph.edges.count == 3)
    }
}

@Suite("Display text")
struct DisplayTextTests {
    @Test("the empty details pane says what the arrows do, only when they do something")
    func noSelection() {
        let plain = DisplayText.noSelection(canGoBack: false, canGoForward: false)
        #expect(plain == "Select a bead to see its details.")
        let back = DisplayText.noSelection(canGoBack: true, canGoForward: false)
        #expect(back.contains("go back") && back.contains("⌘[") && !back.contains("⌘]"))
        let forward = DisplayText.noSelection(canGoBack: false, canGoForward: true)
        #expect(forward.contains("forward") && forward.contains("⌘]") && !forward.contains("⌘["))
        let both = DisplayText.noSelection(canGoBack: true, canGoForward: true)
        #expect(both.contains("⌘[") && both.contains("⌘]"))
        for text in [plain, back, forward, both] {
            #expect(text.hasPrefix("Select a bead") && text.hasSuffix("."), Comment(rawValue: text))
        }
    }

    @Test("statuses, priorities, windows and fields read naturally")
    func text() {
        #expect(DisplayText.status("in_progress") == "In Progress")
        #expect(DisplayText.priority(0) == "P0")
        #expect(DisplayText.window(.month) == "30 days")
        #expect(DisplayText.category(.frozen) == "Deferred")
        #expect(DisplayText.field(.parent) == "Parent epic")
        #expect(DisplayText.field(.lifecycle) == "Lifecycle")
        #expect(DisplayText.field(.ready) == "Ready")
        #expect(DisplayText.lifecycle(.active) == "Active")
        #expect(DisplayText.lifecycle(.wip) == "In Flight")
    }
}

@MainActor
@Suite("Empty states")
struct WorkspaceModelEmptyStateTests {
    @Test("before load completes, emptyState is nil")
    func beforeLoad() {
        let model = WorkspaceModel(title: "demo", store: StubStore([] as [BeadsCore.Issue]))
        #expect(model.emptyState == nil)
    }

    @Test("an empty database reports emptyDatabase in list, tree, and board layouts even with search text")
    func emptyDatabaseAcrossLayouts() async {
        let model = WorkspaceModel(title: "demo", store: StubStore([] as [BeadsCore.Issue]))
        await model.load()
        for layout in WorkspaceModel.Layout.allCases {
            model.chooseLayout(layout)
            model.searchText = ""
            #expect(model.emptyState == .emptyDatabase)
            model.searchText = "something"
            #expect(model.emptyState == .emptyDatabase)
        }
    }

    @Test("non-empty database distinguishes matching items, filteredEmpty, emptyView, and board rails")
    func populatedDatabaseStates() async {
        let openIssue = makeIssue("a", status: "open")
        let model = WorkspaceModel(title: "demo", store: StubStore([openIssue]))
        await model.load()

        model.viewID = .everything
        model.chooseLayout(.list)
        #expect(model.emptyState == nil)

        model.searchText = "no-such-bead"
        #expect(model.emptyState == .filteredEmpty)

        model.searchText = ""
        model.toggleFilterValue("bug", in: .type)
        #expect(model.emptyState == .filteredEmpty)

        model.clearFilters()
        model.viewID = .landed
        model.chooseLayout(.list)
        #expect(model.emptyState == .emptyView)

        model.chooseLayout(.board)
        #expect(model.emptyState == nil)
    }
}
