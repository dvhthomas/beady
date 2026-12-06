import BeadsCore
import BeadsPresentation
import SwiftUI

/// The whole dependency graph, to move around in.
///
/// What can start now is on the left, and lines run toward what waits on it. Click a bead to
/// focus it: the view brings it to the middle, draws everything it's waiting on in bold, tints
/// everything waiting on it, and lets the rest recede.
struct DependencyGraphView: View {
    @Environment(\.theme) private var theme
    let model: WorkspaceModel
    let ui: WorkspaceUI
    /// Set when the graph is its own window: it needs nothing from you, so Escape closes it.
    var close: (() -> Void)?
    /// The Dependencies section of the details pane: the selection is the focus, a click
    /// selects, and the toolbar keeps to what fits a narrow pane.
    var embedded = false
    /// `State` as a plain DynamicProperty: Command Line Tools lack the @State macro plugin.
    private var monitor = State<Any?>(initialValue: nil)

    init(model: WorkspaceModel, ui: WorkspaceUI, close: (() -> Void)? = nil, embedded: Bool = false) {
        self.model = model
        self.ui = ui
        self.close = close
        self.embedded = embedded
    }

    private static let cell = CGSize(width: 230, height: 76)
    private static let gap = CGSize(width: 64, height: 16)
    private static let margin: CGFloat = 32

    var body: some View {
        let (graph, positions) = Self.currentGraph(model: model, ui: ui)
        // In the pane, a selected bead the graph doesn't draw leaves nothing to read, zoom or
        // scope: the statement says what's true of it, and carries its own way to the rest.
        let notDrawnID = embedded ? model.selection.flatMap { graph.contains($0) ? nil : $0 } : nil
        VStack(spacing: 0) {
            if !embedded {
                toolbar(graph)
                Divider()
            }
            if let id = notDrawnID {
                // The pane is about the selected bead. With it nowhere in the picture, other
                // beads' dependencies say nothing about it, so say what is true of it instead.
                notDrawn(id)
            } else if graph.nodes.isEmpty {
                ContentUnavailableView {
                    Label("No Dependencies", systemImage: "point.3.connected.trianglepath.dotted")
                } description: {
                    if ui.graphFollowsView {
                        Text("Nothing connected to this view waits on anything else. Turn off This View Only to see the whole database.")
                    } else if ui.graphIncludesFinished {
                        Text("Nothing in this database waits on anything else.")
                    } else {
                        Text("Nothing unfinished waits on anything else. Show finished work to see the rest.")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                canvas(graph, positions)
            }
            if embedded, notDrawnID == nil {
                Divider()
                embeddedBar
            }
        }
        .background(theme.background)
        .onAppear(perform: startWatchingKeys)
        .onDisappear(perform: stopWatchingKeys)
        .onChange(of: ObjectIdentifier(model)) {
            stopWatchingKeys()
            startWatchingKeys()
        }
    }

    /// The graph as currently asked for: the view's beads or the whole database, with or
    /// without finished work. Static so the key monitor can reuse the cached graph outside the view.
    private static func currentGraph(
        model: WorkspaceModel,
        ui: WorkspaceUI
    ) -> (graph: DependencyGraph, positions: [IssueID: DependencyGraph.Position]) {
        model.dependencyGraph(limitedToView: ui.graphFollowsView, includeFinished: ui.graphIncludesFinished)
    }

    /// Where the selected bead stands in the graph as the pane would draw it; nil with nothing
    /// selected. The pane's header reads it open or closed.
    static func standing(model: WorkspaceModel, ui: WorkspaceUI) -> DependencyStanding? {
        guard let id = model.selection, model.snapshot != nil else { return nil }
        return model.dependencyStanding(
            of: id,
            limitedToView: ui.graphFollowsView,
            includeFinished: ui.graphIncludesFinished
        )
    }

    /// The selected bead takes part in nothing the graph draws: either it has no dependencies,
    /// or the scope leaves them out, and then one button brings them back.
    private func notDrawn(_ id: IssueID) -> some View {
        let standing = Self.standing(model: model, ui: ui)
        return VStack(spacing: 8) {
            if case .hidden(let byView, let byFinished) = standing {
                Text("Dependencies Hidden")
                    .font(.headline)
                Text("\(id.rawValue) has dependencies, but they are finished or outside this view.")
                    .font(.callout)
                    .foregroundStyle(theme.secondaryText)
                Button("Show Them") {
                    if byView { ui.graphFollowsView = false }
                    if byFinished { ui.graphIncludesFinished = true }
                }
                .controlSize(.small)
            } else {
                Text("No Dependencies")
                    .font(.headline)
                Text("Nothing has to finish before \(id.rawValue), and nothing is waiting on it.")
                    .font(.callout)
                    .foregroundStyle(theme.secondaryText)
            }
        }
        .multilineTextAlignment(.center)
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Arrow keys walk the drawn graph, but only while the dependency window itself has the
    /// keyboard: everywhere else the arrows belong to the board and the lists, so the embedded
    /// pane installs nothing.
    private func startWatchingKeys() {
        guard !embedded, monitor.wrappedValue == nil else { return }
        let model = model
        let ui = ui
        monitor.wrappedValue = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { @MainActor event in
            guard event.window?.identifier?.rawValue.contains("dependencies") == true,
                  !ui.isSheetOpen, !(NSApp.keyWindow?.firstResponder is NSTextView) else { return event }
            let direction: DependencyGraph.Direction
            switch event.keyCode {
            case 126: direction = .up
            case 125: direction = .down
            case 123: direction = .left
            case 124: direction = .right
            default: return event
            }
            let (graph, positions) = Self.currentGraph(model: model, ui: ui)
            guard let next = graph.neighbour(of: ui.graphFocus, direction: direction, positions: positions) else { return nil }
            ui.graphFocus = next
            model.selection = next
            return nil
        }
    }

    private func stopWatchingKeys() {
        if let monitor = monitor.wrappedValue { NSEvent.removeMonitor(monitor) }
        monitor.wrappedValue = nil
    }

    /// What the pane shows: the focused bead, the legend and the finished-work switch. Zoom
    /// keeps the window's shortcuts there; here it is two buttons.
    private var embeddedBar: some View {
        HStack(spacing: 10) {
            legend
            Spacer()
            Toggle("This view only", isOn: binding(\.graphFollowsView))
                .toggleStyle(.checkbox)
                .help("Only chains connected to this view; off for every dependency in the database")
            Toggle("Finished work", isOn: binding(\.graphIncludesFinished))
                .toggleStyle(.checkbox)
                .help("Closed beads, drawn faded")
            HStack(spacing: 2) {
                Button { zoom(by: -0.15) } label: { Image(systemName: "minus.magnifyingglass") }
                Button { zoom(by: 0.15) } label: { Image(systemName: "plus.magnifyingglass") }
            }
            .buttonStyle(.accessoryBar)
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    /// Which bead the graph is about: the window's own focus, or the selection in the pane.
    private var focusID: IssueID? {
        embedded ? model.selection : ui.graphFocus
    }

    // MARK: Toolbar

    private func toolbar(_ graph: DependencyGraph) -> some View {
        HStack(spacing: 12) {
            if let focus = ui.graphFocus, let issue = model.snapshot?.issue(focus) {
                Label {
                    Text(verbatim: "\(issue.id.rawValue)  \(issue.title)")
                        .lineLimit(1)
                } icon: {
                    Image(systemName: "scope")
                }
                .font(.callout)
                Button("Show in Main Window") {
                    model.selection = focus
                }
                .help("Select this bead in the main window")
            } else {
                Text("Click a bead to follow it")
                    .foregroundStyle(theme.secondaryText)
            }
            Spacer()
            legend
            Toggle("This view only", isOn: binding(\.graphFollowsView))
                .toggleStyle(.checkbox)
                .help("Only chains connected to this view; off for every dependency in the database")
            Toggle("Finished work", isOn: binding(\.graphIncludesFinished))
                .toggleStyle(.checkbox)
                .help("Closed beads, drawn faded")
            HStack(spacing: 2) {
                Button { zoom(by: -0.15) } label: { Image(systemName: "minus.magnifyingglass") }
                    .keyboardShortcut("-", modifiers: .command)
                Button { ui.graphZoom = 1 } label: { Text(ui.graphZoom, format: .percent.precision(.fractionLength(0))).monospacedDigit() }
                    .keyboardShortcut("0", modifiers: .command)
                Button { zoom(by: 0.15) } label: { Image(systemName: "plus.magnifyingglass") }
                    .keyboardShortcut("=", modifiers: .command)
            }
            .buttonStyle(.accessoryBar)
            if let close {
                Button("Close", action: close)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var legend: some View {
        HStack(spacing: 10) {
            legendItem(width: 3, color: theme.text, "has to finish first")
            legendItem(width: 2, color: theme.accent, "waiting on it")
        }
        .font(.caption)
        .foregroundStyle(theme.secondaryText)
        // The focus the graph actually draws with: in the pane, that's the selection.
        .opacity(focusID == nil ? 0 : 1)
    }

    private func legendItem(width: CGFloat, color: Color, _ title: LocalizedStringKey) -> some View {
        HStack(spacing: 4) {
            Capsule().fill(color).frame(width: 16, height: width)
            Text(title)
        }
    }

    // MARK: The graph

    private func canvas(_ graph: DependencyGraph, _ positions: [IssueID: DependencyGraph.Position]) -> some View {
        let focus = focusID.flatMap { id in graph.contains(id) ? id : nil }
        let upstream = focus.map(graph.upstream(of:)) ?? []
        let downstream = focus.map(graph.downstream(of:)) ?? []
        let upstreamChain = focus.map { upstream.union([$0]) } ?? []
        let downstreamCluster = focus.map { downstream.union([$0]) } ?? []
        let zoom = ui.graphZoom
        let columns = (positions.values.map(\.column).max() ?? 0) + 1
        let rows = (positions.values.map(\.row).max() ?? 0) + 1
        let size = CGSize(
            width: (CGFloat(columns) * (Self.cell.width + Self.gap.width) + Self.margin * 2) * zoom,
            height: (CGFloat(rows) * (Self.cell.height + Self.gap.height) + Self.margin * 2) * zoom
        )

        return ScrollViewReader { scroller in
            ScrollView([.horizontal, .vertical]) {
                ZStack(alignment: .topLeading) {
                    Canvas { context, _ in
                        for edge in graph.edges {
                            guard let from = positions[edge.from], let to = positions[edge.to] else { continue }
                            let style = edgeStyle(
                                edge,
                                focus: focus,
                                upstream: upstream,
                                upstreamChain: upstreamChain,
                                downstream: downstream,
                                downstreamCluster: downstreamCluster
                            )
                            drawEdge(from: from, to: to, style: style, zoom: zoom, in: &context)
                        }
                    }
                    .frame(width: size.width, height: size.height)

                    ForEach(graph.nodes) { issue in
                        if let position = positions[issue.id] {
                            let origin = origin(of: position, zoom: zoom)
                            node(
                                issue,
                                role: role(of: issue.id, focus: focus, upstream: upstream, downstream: downstream),
                                isOutsideView: graph.outsideScope.contains(issue.id)
                            )
                                .frame(width: Self.cell.width * zoom, height: Self.cell.height * zoom)
                                // Alignment guides, not .position(): they move the card's layout
                                // frame, which is what scrollTo aims at. .position() only moved
                                // the drawing, and recentring landed somewhere else entirely.
                                .alignmentGuide(.leading) { _ in -origin.x }
                                .alignmentGuide(.top) { _ in -origin.y }
                                .id(issue.id)
                        }
                    }
                }
                .frame(width: size.width, height: size.height, alignment: .topLeading)
            }
            .onAppear {
                if let focus { scroller.scrollTo(focus, anchor: .center) }
            }
            .onChange(of: focusID) {
                guard let focus = focusID else { return }
                withAnimation(.easeInOut(duration: 0.35)) {
                    scroller.scrollTo(focus, anchor: .center)
                }
            }
        }
    }

    private enum Role {
        case focus, upstream, downstream, unrelated, idle
    }

    private func role(of id: IssueID, focus: IssueID?, upstream: Set<IssueID>, downstream: Set<IssueID>) -> Role {
        guard let focus else { return .idle }
        if id == focus { return .focus }
        if upstream.contains(id) { return .upstream }
        if downstream.contains(id) { return .downstream }
        return .unrelated
    }

    private func node(_ issue: Issue, role: Role, isOutsideView: Bool) -> some View {
        let category = model.snapshot?.category(of: issue) ?? .active
        let finished = category == .done
        let zoom = ui.graphZoom
        let lineWidth: CGFloat = role == .focus ? 3 : (role == .upstream ? 2 : 1)
        let strokeStyle = StrokeStyle(
            lineWidth: lineWidth,
            dash: isOutsideView ? [5 * zoom, 3 * zoom] : []
        )
        return Button {
            // In the pane, the graph follows the selection, so following a bead means selecting it.
            // In the window too, a click selects — that records the step in Go Back — and the
            // window keeps its own focus so it stays on what you're following.
            if embedded {
                model.selection = issue.id
            } else {
                ui.graphFocus = issue.id
                model.selection = issue.id
            }
        } label: {
            VStack(alignment: .leading, spacing: 4 * zoom) {
                HStack(spacing: 6 * zoom) {
                    Image(systemName: category.symbolName)
                        .foregroundStyle(theme.color(category))
                    Text(issue.id.rawValue)
                        .font(.system(size: 11 * zoom, design: .monospaced))
                        .foregroundStyle(theme.secondaryText)
                    Spacer(minLength: 0)
                    MarkGlyphs(issue: issue)
                }
                .font(.system(size: 12 * zoom))
                Text(issue.title)
                    .font(.system(size: 13 * zoom, weight: role == .focus || role == .upstream ? .semibold : .regular))
                    .strikethrough(finished, color: theme.secondaryText)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(10 * zoom)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(background(for: role), in: RoundedRectangle(cornerRadius: 8 * zoom))
            .overlay(
                RoundedRectangle(cornerRadius: 8 * zoom)
                    .strokeBorder(border(for: role), style: strokeStyle)
            )
            .overlay(alignment: .topLeading) {
                if role == .focus { startTag(zoom: zoom) }
            }
            .opacity(role == .unrelated ? 0.3 : (finished && role == .idle ? 0.6 : 1))
        }
        .buttonStyle(.plain)
        .help(nodeTooltip(for: issue, isOutsideView: isOutsideView))
        .contextMenu {
            if embedded {
                Button("Open in Graph Window") { ui.openGraph(focusing: issue.id) }
            } else {
                Button("Follow This Bead") { ui.graphFocus = issue.id }
                Button("Show in Main Window") { model.selection = issue.id }
            }
        }
    }

    private func nodeTooltip(for issue: Issue, isOutsideView: Bool) -> String {
        switch (embedded, isOutsideView) {
        case (true, false):
            String(localized: "\(issue.id.rawValue) \(issue.title)\nClick to select it", comment: "Tooltip on a graph card in the details pane")
        case (true, true):
            String(localized: "\(issue.id.rawValue) \(issue.title) (outside this view)\nClick to select it", comment: "Tooltip on an out-of-view graph card in the details pane")
        case (false, false):
            String(localized: "\(issue.id.rawValue) \(issue.title)\nClick to follow it, here and in the main window", comment: "Tooltip on a graph card in the dependency window")
        case (false, true):
            String(localized: "\(issue.id.rawValue) \(issue.title) (outside this view)\nClick to follow it, here and in the main window", comment: "Tooltip on an out-of-view graph card in the dependency window")
        }
    }

    /// The bead the graph is read from, named on its card. Its border and the tint of what waits
    /// on it are the same accent, so the outline alone doesn't say which card is the start: the
    /// tag does, in words, and the bold and tinted chains lead away from it either side.
    private func startTag(zoom: CGFloat) -> some View {
        HStack(spacing: 3 * zoom) {
            Image(systemName: "scope")
            if embedded {
                Text("Selected", comment: "Tag on the card of the selected bead in the details pane's dependency graph: the one the highlighted chains start from")
            } else {
                Text("Following", comment: "Tag on the card of the bead the dependency window is following: the one the highlighted chains start from")
            }
        }
        .font(.system(size: 10 * zoom, weight: .semibold))
        .foregroundStyle(Color(RGB.legibleForeground(on: theme.colors.accent)))
        .padding(.horizontal, 6 * zoom)
        .padding(.vertical, 2 * zoom)
        .background(theme.accent, in: Capsule())
        // Astride the top edge, so it reads as a label on the card rather than part of its text.
        .offset(x: 10 * zoom, y: -8 * zoom)
    }

    private func background(for role: Role) -> Color {
        switch role {
        case .downstream: theme.accent.opacity(0.16)
        case .focus: theme.selection
        default: theme.surface
        }
    }

    private func border(for role: Role) -> Color {
        switch role {
        case .focus: theme.accent
        case .upstream: theme.text
        case .downstream: theme.accent.opacity(0.7)
        default: theme.border
        }
    }

    // MARK: Edges

    private struct EdgeStyle {
        let color: Color
        let width: CGFloat
        let opacity: Double
    }

    /// Bold for the chain that has to finish first, tinted for what's waiting, faint otherwise.
    private func edgeStyle(
        _ edge: DependencyGraph.Edge,
        focus: IssueID?,
        upstream: Set<IssueID>,
        upstreamChain: Set<IssueID>,
        downstream: Set<IssueID>,
        downstreamCluster: Set<IssueID>
    ) -> EdgeStyle {
        guard focus != nil else { return EdgeStyle(color: theme.secondaryText, width: 1.2, opacity: 0.7) }
        if upstream.contains(edge.from), upstreamChain.contains(edge.to) {
            return EdgeStyle(color: theme.text, width: 3, opacity: 1)
        }
        if downstreamCluster.contains(edge.from), downstream.contains(edge.to) {
            return EdgeStyle(color: theme.accent, width: 2, opacity: 0.9)
        }
        return EdgeStyle(color: theme.border, width: 1, opacity: 0.35)
    }

    private func drawEdge(
        from: DependencyGraph.Position,
        to: DependencyGraph.Position,
        style: EdgeStyle,
        zoom: CGFloat,
        in context: inout GraphicsContext
    ) {
        let start = CGPoint(x: center(of: from, zoom: zoom).x + Self.cell.width * zoom / 2, y: center(of: from, zoom: zoom).y)
        let end = CGPoint(x: center(of: to, zoom: zoom).x - Self.cell.width * zoom / 2, y: center(of: to, zoom: zoom).y)
        let bend = max((end.x - start.x) * 0.5, 30 * zoom)
        var path = Path()
        path.move(to: start)
        path.addCurve(
            to: end,
            control1: CGPoint(x: start.x + bend, y: start.y),
            control2: CGPoint(x: end.x - bend, y: end.y)
        )
        let shading = GraphicsContext.Shading.color(style.color.opacity(style.opacity))
        context.stroke(path, with: shading, style: StrokeStyle(lineWidth: style.width * zoom, lineCap: .round))

        // An arrowhead where the line meets the waiting bead.
        let head = 7 * zoom
        var arrow = Path()
        arrow.move(to: end)
        arrow.addLine(to: CGPoint(x: end.x - head, y: end.y - head * 0.6))
        arrow.addLine(to: CGPoint(x: end.x - head, y: end.y + head * 0.6))
        arrow.closeSubpath()
        context.fill(arrow, with: shading)
    }

    private func origin(of position: DependencyGraph.Position, zoom: CGFloat) -> CGPoint {
        let middle = center(of: position, zoom: zoom)
        return CGPoint(x: middle.x - Self.cell.width * zoom / 2, y: middle.y - Self.cell.height * zoom / 2)
    }

    private func center(of position: DependencyGraph.Position, zoom: CGFloat) -> CGPoint {
        CGPoint(
            x: (Self.margin + CGFloat(position.column) * (Self.cell.width + Self.gap.width) + Self.cell.width / 2) * zoom,
            y: (Self.margin + CGFloat(position.row) * (Self.cell.height + Self.gap.height) + Self.cell.height / 2) * zoom
        )
    }

    private func zoom(by delta: Double) {
        ui.graphZoom = min(max(ui.graphZoom + delta, 0.4), 2)
    }

    private func binding(_ keyPath: ReferenceWritableKeyPath<WorkspaceUI, Bool>) -> Binding<Bool> {
        Binding(get: { ui[keyPath: keyPath] }, set: { ui[keyPath: keyPath] = $0 })
    }
}

/// The dependency window: follows the open workspace, and the main window's selection.
struct DependencyWindow: View {
    let session: AppSession
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Group {
            if let model = session.model {
                DependencyGraphView(model: model, ui: session.ui) { dismissWindow(id: "dependencies") }
                    .onChange(of: model.selection) {
                        // Picking a bead in the main window moves the graph too.
                        if let id = model.selection { session.ui.graphFocus = id }
                    }
            } else {
                ContentUnavailableView("No Workspace", systemImage: "folder", description: Text("Open a beads workspace to see its dependencies."))
            }
        }
        .frame(minWidth: 700, minHeight: 420)
        .themed(session.themes)
    }
}
