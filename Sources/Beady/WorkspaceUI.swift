import AppKit
import BeadsCore
import BeadsPresentation
import Foundation
import Observation
import SwiftUI

/// View state that both the window and the menu bar need to reach: which panels are open, and
/// the saved column layout. The model owns the data; this owns what's on screen around it.
@MainActor
@Observable
final class WorkspaceUI {
    /// Where the pinned pane's state is remembered between launches; nil for the offscreen
    /// snapshots, which must leave the saved layout alone.
    @ObservationIgnored private let preferences: UserDefaults?
    private static let graphPaneKey = "inspectorShowsGraph"
    private static let graphPaneHeightKey = "inspectorGraphHeight"

    init(preferences: UserDefaults? = nil) {
        self.preferences = preferences
        showsGraphPane = preferences?.bool(forKey: Self.graphPaneKey) ?? false
        let height = preferences?.double(forKey: Self.graphPaneHeightKey) ?? 0
        graphPaneHeight = height > 0 ? height : 280
    }

    /// The details pane: hidden, pinned open, or open only for the bead that was just selected.
    /// The rules for moving between those are `DetailsPane`'s.
    var details = DetailsPane.pinned
    /// Whether the pane is on screen. Setting it true is asking for the pane by name, which pins
    /// a hidden one.
    var showsInspector: Bool {
        get { details.isOpen }
        set { details = newValue ? details.shown() : .closed }
    }

    /// The bead the pane last showed. A floating pane goes on showing it while it slides away,
    /// after the selection that brought it has already been let go.
    var lastShownBead: IssueID?

    /// The selection changed: a hidden pane comes up for a bead, and one that came up for a
    /// bead goes when the bead is let go.
    func follow(selection: IssueID?) {
        if let selection { lastShownBead = selection }
        details = details.following(selection: selection)
    }

    /// Where the pane is in the window, for telling a click inside it from a click away: floating,
    /// it lies over the end of the filter bar.
    @ObservationIgnored weak var detailsPaneView: NSView?

    /// True when `point`, in `window`'s coordinates, is on the details pane.
    func detailsCover(_ point: CGPoint, in window: NSWindow) -> Bool {
        guard details.isOpen, let pane = detailsPaneView, pane.window === window else { return false }
        return pane.convert(pane.bounds, to: nil).contains(point)
    }

    /// The pane's own close button: the pane goes, and so does its hold on the bead — a card
    /// left highlighted with nothing showing it would need a second click to bring back.
    func closeDetails(of model: WorkspaceModel) {
        model.selection = nil
        details = .closed
    }

    /// A click somewhere that isn't the pane or a bead. A pane that came with the bead lets go
    /// of it, and closes as the selection empties; a pinned one stays. Like Escape, it stands
    /// down while an edit is open, so a stray click can't throw away what was typed.
    func clickedAway(in model: WorkspaceModel) {
        guard details.letsGoOnClickAway, model.draft == nil else { return }
        model.selection = nil
    }

    /// The Dependencies section of the details pane open, its graph following the selected bead. A pane
    /// rather than a window when the chain matters while you work down a list.
    var showsGraphPane: Bool {
        didSet { preferences?.set(showsGraphPane, forKey: Self.graphPaneKey) }
    }
    /// How tall the open section is; dragged, and kept.
    var graphPaneHeight: Double

    func saveGraphPaneHeight() {
        preferences?.set(graphPaneHeight, forKey: Self.graphPaneHeightKey)
    }
    var showsNewBead = false
    var showsPalette = false
    var showsShortcuts = false
    var showsThemes = false
    /// The Reset Configuration sheet, from ⌘P or Settings.
    var showsResetConfiguration = false
    /// True while `bd init` or `bd bootstrap` is running in `RootView`'s overlay.
    var isSettingUpDatabase = false
    /// Sharing (plan 0006): the toolbar's popover and the two sheets behind it.
    var showsSharingPopover = false
    var showsShareBeads = false
    var showsWorkspaceSetup = false
    /// The Share Beads sheet's answers. They live here for the reason the palette's query does:
    /// view-local state under Command Line Tools has proved not to receive what is typed.
    var shareAudience = ShareAudience.severalMacs
    var shareURL = ""
    /// The side of a conflict the popover is asking about a second time.
    var confirmingConflictSide: ConflictSide?

    /// Opens Share Beads on the repository's own origin, which is where bd puts beads by default.
    func promptShareBeads(origin: String?) {
        showsSharingPopover = false
        showsWorkspaceSetup = false
        shareURL = origin.map(DoltRemote.strippedCredentials(from:)) ?? ""
        showsShareBeads = true
    }

    func promptWorkspaceSetup() {
        showsSharingPopover = false
        showsWorkspaceSetup = true
    }
    /// Offers a relaunch after the language changed from ⌘P; Settings shows its own button.
    var showsRelaunchPrompt = false
    /// The workspaces the switcher and the palette offer, in Open Recent's order, and which one
    /// is open. The session keeps both current; the sidebar and the palette only read them.
    var recentWorkspaces: [RecentWorkspace] = []
    var currentWorkspacePath: String?
    var showsFilterMenu = false
    var showsDisplayOptions = false
    /// The Save as New View sheet: name and icon live here so the sheet's fields are observable.
    var showsSaveAsNewView = false
    var newViewName = ""
    var newViewSymbol = ViewIcon.defaultUserChoice
    /// The user view being renamed, with the name as typed so far.
    var renamingView: IssueView.ID?
    var renameText = ""
    /// The user view whose icon is being changed, and the choice so far.
    var changingIconOf: IssueView.ID?
    var chosenIcon = ViewIcon.defaultUserChoice

    func promptSaveAsNewView(suggesting name: String) {
        newViewName = name
        newViewSymbol = ViewIcon.defaultUserChoice
        showsSaveAsNewView = true
    }

    func promptChangeIcon(of view: IssueView) {
        chosenIcon = view.symbol
        changingIconOf = view.id
    }

    func promptRename(_ view: IssueView) {
        renameText = view.name
        renamingView = view.id
    }
    /// True while the search field has the keyboard. Single-key shortcuts stand down then, so
    /// typing "?" into a search reaches the field instead of opening the shortcut sheet.
    var isSearchFocused = false
    /// Bumped to ask the search field to take focus; the view watches it.
    private(set) var searchFocusRequests = 0

    /// The palette's own state. It lives here rather than in the view because a
    /// `State(initialValue:)` stored property — this project's workaround for the @State macro
    /// missing under Command Line Tools — didn't reliably receive what was typed, leaving the
    /// list unfiltered while the field showed the text.
    var paletteQuery = ""
    /// The dependency window's state, here for the same reason as the palette's.
    var graphFocus: IssueID?
    var graphIncludesFinished = true
    /// Scoped to the beads the current view shows, or the whole database.
    var graphFollowsView = true
    var graphZoom: Double = 1
    /// Bumped to ask the root view to open the dependency window; only a view can do that.
    private(set) var graphWindowRequests = 0

    func openGraph(focusing id: IssueID?) {
        if let id { graphFocus = id }
        graphWindowRequests += 1
    }

    /// The Activity window's filter and search state, kept here so views stay free of `@State`
    /// macros and zero extra `UserDefaults` keys are written.
    var activityView: AppLogView = .all
    var activityShowsAllWorkspaces = false
    var activitySearchText = ""
    /// Bumped to ask the root view to open the Activity window; only a view can do that.
    private(set) var activityWindowRequests = 0

    func openActivity(view: AppLogView? = nil) {
        if let view { activityView = view }
        activityWindowRequests += 1
    }
    var paletteHighlight = 0

    @ObservationIgnored let columns = ColumnLayout()

    /// True while anything modal is up, so background key handling stands down.
    var isSheetOpen: Bool {
        showsPalette || showsThemes || showsNewBead || showsShortcuts || showsSaveAsNewView || renamingView != nil || changingIconOf != nil || showsResetConfiguration
            || showsShareBeads || showsWorkspaceSetup || isSettingUpDatabase
    }

    /// Opens the palette empty, wherever it was left last time.
    func openPalette() {
        paletteQuery = ""
        paletteHighlight = 0
        showsPalette = true
    }

    var viewTransition = ViewSwitchTransition()
    @ObservationIgnored private var viewSwitchTask: Task<Void, Never>?

    /// Switches the active view with immediate sidebar feedback while softening the center pane
    /// until the new view is committed and laid out.
    func switchView(to target: IssueView.ID, in model: WorkspaceModel) {
        let started = viewTransition.begin(to: target, current: model.viewID)
        guard started else {
            if viewTransition.phase == .idle {
                viewSwitchTask?.cancel()
                viewSwitchTask = nil
            }
            return
        }
        viewSwitchTask?.cancel()
        let generation = viewTransition.generation
        viewSwitchTask = Task { @MainActor [weak self, weak model] in
            // Let frame 0 paint the instant sidebar highlight and begin the blur-out, while also
            // coalescing rapid clicks before committing heavy table/board diffs.
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled, let self else { return }
            guard let model else {
                self.viewTransition.cancel()
                return
            }
            guard self.viewTransition.markCommitted(generation: generation) else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                model.viewID = target
            }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(35))
            guard !Task.isCancelled else { return }
            self.viewTransition.finish(generation: generation)
        }
    }

    func syncCommittedView(_ id: IssueView.ID) {
        if viewTransition.syncExternal(committed: id) {
            viewSwitchTask?.cancel()
            viewSwitchTask = nil
        }
    }

    func cancelViewSwitch() {
        viewSwitchTask?.cancel()
        viewSwitchTask = nil
        viewTransition.cancel()
    }

    func focusSearch() {
        searchFocusRequests += 1
    }
}
