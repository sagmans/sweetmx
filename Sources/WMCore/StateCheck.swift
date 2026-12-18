// The rules that every state must keep, written once and apart from the code that is meant to
// keep them. `wm-sim --fuzz` applies them after each random input, and the platform layer can
// apply them to a live state when a window ends up in the wrong place.

/// One rule that a state must keep. The raw value is the name a failure report prints.
public enum StateRule: String, CaseIterable, Sendable {
    /// Every window is in exactly one tree, once, and every node name is used once.
    case windowOnce = "window-once"
    /// `nodeIDs.next` stays strictly above every `NodeID` held in workspace trees or full-screen
    /// slots so future node allocations can never collide after replay or edits.
    case nodeIDSource = "node-id-source"
    /// `viewRoot` and `focus` name existing nodes, and the focus is a window inside the view.
    case references
    /// Every split has a child, and the weights keep one scale: their mean is one and none is
    /// below `Split.minimumShare`.
    case splitShape = "split-shape"
    /// Connected displays have valid geometry, valid `primaryDisplay` and `focusedDisplay`, no
    /// tree stored under a disconnected display, and clean reconnect evacuation records.
    case displays
    /// The synced active workspace cell exists, no inactive workspace cell is empty, and no empty
    /// display tree is stored inside a cell.
    case gridCells = "grid-cells"
    /// Full-screen slot entries never duplicate a tiled/hidden window or leak into presentation.
    case fullScreenSlots = "fullscreen-slots"
    /// Visible frames never overlap on a display.
    case overlap
    /// Visible frames stay on their display and, with no gaps, cover all of it.
    case coverage
    /// A size limit names a window the model holds and is a real size, and while a display's view
    /// has room every visible window on that display has at least its smallest size.
    case smallestSize = "smallest-size"
    /// Every window across all workspaces is either visible inside a connected display's view on
    /// `currentCoord` or hidden; no window on an inactive workspace or outside `viewRoot` may
    /// appear on screen.
    case workspaceVisibility = "workspace-visibility"
}

/// One broken rule, with enough detail to find the node or window.
public struct Violation: Equatable, Sendable {
    public let rule: StateRule
    public let detail: String
}

public extension WMState {
    /// Every rule this state breaks; empty for a sound state. A caller that already made the
    /// state's presentation passes it in, so a check after every input does the layout once.
    func violations(presentation: Presentation? = nil) -> [Violation] {
        let treeWindows = Set(grid.cells.values.flatMap(\.windows))
        var found = duplicateNames() + nodeIDSourceViolations() + displayViolations(treeWindows: treeWindows)
        if grid.cells[currentCoord] == nil {
            found.append(Violation(rule: .gridCells, detail: "active workspace cell \(currentCoord) is missing"))
        }
        for (coord, cell) in grid.cells {
            if cell.isEmpty, coord != currentCoord {
                found.append(Violation(rule: .gridCells, detail: "empty workspace kept at \(coord)"))
            }
            for (displayID, workspace) in cell.displays {
                if workspace.root == nil {
                    found.append(Violation(rule: .gridCells, detail: "empty display tree kept at \(coord) on display \(displayID.rawValue)"))
                }
                found += workspace.brokenReferences().map { Violation(rule: .references, detail: "\(coord)@\(displayID.rawValue): \($0)") }
                found += (workspace.root?.brokenSplits() ?? []).map { Violation(rule: .splitShape, detail: "\(coord)@\(displayID.rawValue): \($0)") }
            }
        }
        let presentation = presentation ?? Presentation(of: self)
        return found
            + fullScreenViolations(presentation, treeWindows: treeWindows)
            + displayFrameAndSizeViolations(presentation, treeWindows: treeWindows)
            + visibilityViolations(presentation, allWindows: treeWindows)
    }

    private func displayViolations(treeWindows: Set<WindowID>) -> [Violation] {
        var found: [Violation] = []
        guard !topology.screens.isEmpty else {
            return [Violation(rule: .displays, detail: "no connected display exists")]
        }
        if !topology.contains(primaryDisplay) {
            found.append(Violation(rule: .displays, detail: "primaryDisplay \(primaryDisplay.rawValue) is not connected"))
        }
        if !topology.contains(focusedDisplay) {
            found.append(Violation(rule: .displays, detail: "focusedDisplay \(focusedDisplay.rawValue) is not connected"))
        }
        for display in orderedDisplays where !display.frame.isUsable {
            found.append(Violation(rule: .displays, detail: "display \(display.id.rawValue) has an unusable screen"))
        }
        for (coord, cell) in grid.cells {
            for displayID in cell.displays.keys where !topology.contains(displayID) {
                found.append(Violation(rule: .displays, detail: "workspace \(coord) holds a tree for disconnected display \(displayID.rawValue)"))
            }
        }
        for (window, rememberedDisplay) in evacuatedDisplays {
            if !treeWindows.contains(window) {
                found.append(Violation(rule: .displays, detail: "evacuated display record names window \(window.rawValue), which is not in any tree"))
            }
            if topology.contains(rememberedDisplay) {
                found.append(Violation(rule: .displays, detail: "window \(window.rawValue) still awaits already-connected display \(rememberedDisplay.rawValue)"))
            }
        }
        for window in promotedSecondary.sorted() {
            if evacuatedDisplays[window] != nil {
                found.append(Violation(rule: .displays, detail: "promoted secondary window \(window.rawValue) also has an evacuated display record"))
            }
            // Promoted windows may enter native full screen while awaiting the former Main Display.
            let onPrimaryTree = location(of: window)?.display == primaryDisplay
            let onPrimaryFullScreen = fullScreenSlots[window]?.display == primaryDisplay
            if !onPrimaryTree, !onPrimaryFullScreen {
                found.append(Violation(rule: .displays, detail: "promoted secondary window \(window.rawValue) is not owned by primaryDisplay \(primaryDisplay.rawValue)"))
            }
        }
        return found
    }

    /// Ensures full-screen slots stay disjoint from trees and presentation. Intentionally permits
    /// `slot.display` to name a disconnected display; `exitFullScreen` falls back to `primaryDisplay`.
    private func fullScreenViolations(_ presentation: Presentation, treeWindows: Set<WindowID>) -> [Violation] {
        var found: [Violation] = []
        let presented = Set(presentation.frames.map(\.window)).union(presentation.hidden)
        for window in fullScreenWindows {
            if treeWindows.contains(window) {
                found.append(Violation(rule: .fullScreenSlots, detail: "window \(window.rawValue) is both in a workspace tree and in fullScreenSlots"))
            }
            if presented.contains(window) {
                found.append(Violation(rule: .fullScreenSlots, detail: "full-screen window \(window.rawValue) leaked into presentation"))
            }
        }
        return found
    }

    private func displayFrameAndSizeViolations(_ presentation: Presentation, treeWindows: Set<WindowID>) -> [Violation] {
        // Includes full-screen windows so OS minimum sizes survive full-screen enter/exit cycles.
        let held = treeWindows.union(fullScreenSlots.keys)
        var found = minimumSizeMetadataViolations(held: held)
        // Duplicates are reported independently by `visibilityViolations` and `duplicateNames`.
        let framesByWindow = Dictionary(presentation.frames.map { ($0.window, $0) }, uniquingKeysWith: { first, _ in first })
        for display in orderedDisplays {
            let workspace = grid.workspace(at: currentCoord, on: display.id)
            let displayFrames = workspace.visibleWindows.compactMap { framesByWindow[$0] }
            found += WMState.frameViolations(displayFrames, screen: display.frame, gaps: gaps)
            found += workspaceSizeViolations(displayFrames, workspace: workspace, screen: display.frame)
        }
        return found
    }

    private func visibilityViolations(_ presentation: Presentation, allWindows: Set<WindowID>) -> [Violation] {
        let expectedVisible = Set(orderedDisplays.flatMap { grid.workspace(at: currentCoord, on: $0.id).visibleWindows })
        let visible = Set(presentation.frames.map(\.window))
        let hidden = Set(presentation.hidden)
        var found: [Violation] = []
        if presentation.frames.count != visible.count {
            found.append(Violation(rule: .workspaceVisibility, detail: "a window appears more than once in presentation frames"))
        }
        if !visible.isDisjoint(with: hidden) {
            found.append(Violation(rule: .workspaceVisibility, detail: "a window appears in both frames and hidden"))
        }
        if visible != expectedVisible {
            found.append(Violation(rule: .workspaceVisibility, detail: "visible frames do not match the active display views"))
        }
        if hidden != allWindows.subtracting(expectedVisible) {
            found.append(Violation(rule: .workspaceVisibility, detail: "hidden windows do not cover every window outside active display views"))
        }
        return found
    }

    private func minimumSizeMetadataViolations(held: Set<WindowID>) -> [Violation] {
        var found: [Violation] = []
        for (window, size) in minimumSizes {
            if !held.contains(window) {
                found.append(Violation(rule: .smallestSize, detail: "a size limit names window \(window.rawValue), which the model does not hold"))
            }
            if size.raised(to: .smallestWindow) != size {
                found.append(Violation(rule: .smallestSize, detail: "window \(window.rawValue) has a size limit that is not a real size"))
            }
        }
        return found
    }

    private func workspaceSizeViolations(_ frames: [WindowFrame], workspace: Workspace, screen: Rect) -> [Violation] {
        guard viewHasRoom(workspace, screenRect: screen, gaps: gaps, minimumSizes: minimumSizes) else { return [] }
        var found: [Violation] = []
        for placed in frames {
            let smallest = minimumSize(of: placed.window)
            // Each edge is rounded to a whole point by itself, so a frame can lose up to one.
            if placed.frame.width < smallest.width - WMState.snapTolerance || placed.frame.height < smallest.height - WMState.snapTolerance {
                found.append(Violation(rule: .smallestSize, detail: "window \(placed.window.rawValue) is below its smallest size with room on the screen"))
            }
        }
        return found
    }

    private func duplicateNames() -> [Violation] {
        var windows: Set<WindowID> = []
        var nodes: Set<NodeID> = []
        var found: [Violation] = []
        for cell in grid.cells.values {
            for workspace in cell.displays.values {
                workspace.root?.visit { node in
                    if !nodes.insert(node.id).inserted {
                        found.append(Violation(rule: .windowOnce, detail: "node \(node.id.rawValue) appears twice"))
                    }
                    if let window = node.window, !windows.insert(window).inserted {
                        found.append(Violation(rule: .windowOnce, detail: "window \(window.rawValue) appears twice"))
                    }
                }
            }
        }
        return found
    }

    private func nodeIDSourceViolations() -> [Violation] {
        var found: [Violation] = []
        for cell in grid.cells.values {
            for workspace in cell.displays.values {
                workspace.root?.visit { node in
                    if node.id.rawValue >= nodeIDs.next {
                        found.append(Violation(rule: .nodeIDSource, detail: "node \(node.id.rawValue) reaches or exceeds nodeIDs.next \(nodeIDs.next)"))
                    }
                }
            }
        }
        // Checks full-screen slot node references too so stale IDs cannot collide after replay or edits.
        for (window, slot) in fullScreenSlots {
            if case let .split(parentNode, _, anchorNode, _, _, _) = slot.location {
                if parentNode.rawValue >= nodeIDs.next {
                    found.append(Violation(rule: .nodeIDSource, detail: "full-screen slot for window \(window.rawValue) has parentNode \(parentNode.rawValue) >= nodeIDs.next \(nodeIDs.next)"))
                }
                if let anchorNode, anchorNode.rawValue >= nodeIDs.next {
                    found.append(Violation(rule: .nodeIDSource, detail: "full-screen slot for window \(window.rawValue) has anchorNode \(anchorNode.rawValue) >= nodeIDs.next \(nodeIDs.next)"))
                }
            }
        }
        return found
    }
}

extension WMState {
    /// What rounding both edges of a frame to whole points can take from its size.
    static let snapTolerance = 1.0

    /// The rules about frames, on their own so they can be checked against any list of frames:
    /// the layout can only break them through a fault, and a checker that was never shown a broken
    /// list could not be trusted to notice one.
    static func frameViolations(_ frames: [WindowFrame], screen: Rect, gaps: Gaps) -> [Violation] {
        var found: [Violation] = []
        for (index, first) in frames.enumerated() {
            for second in frames[(index + 1)...] where first.frame.overlaps(second.frame) {
                found.append(Violation(rule: .overlap, detail: "windows \(first.window.rawValue) and \(second.window.rawValue) overlap"))
            }
            let frame = first.frame
            // Every comparison with a value that is not a number is false, so such a frame would
            // pass the checks below.
            if ![frame.x, frame.y, frame.width, frame.height].allSatisfy(\.isFinite) {
                found.append(Violation(rule: .coverage, detail: "window \(first.window.rawValue) has a frame that is not a number"))
            } else if frame.x < screen.x.rounded() || frame.y < screen.y.rounded() || frame.maxX > screen.maxX.rounded() || frame.maxY > screen.maxY.rounded() {
                found.append(Violation(rule: .coverage, detail: "window \(first.window.rawValue) leaves the screen"))
            }
        }
        // With no overlap and nothing off screen, equal areas mean the frames tile the screen
        // exactly. Frames and screen are in whole points, so the sum is exact.
        let covered = frames.reduce(0) { $0 + $1.frame.area }
        let whole = (screen.maxX.rounded() - screen.x.rounded()) * (screen.maxY.rounded() - screen.y.rounded())
        if gaps == .none, !frames.isEmpty, covered != whole {
            found.append(Violation(rule: .coverage, detail: "frames cover \(covered) of \(whole) square points"))
        }
        return found
    }
}

private extension Workspace {
    func brokenReferences() -> [String] {
        guard let root else {
            return viewRoot == nil && focus == nil ? [] : ["an empty workspace has a view or a focus"]
        }
        guard let viewRoot, let viewPath = root.path(to: viewRoot) else { return ["viewRoot names no node"] }
        guard let focus, let focusPath = root.path(to: focus) else { return ["focus names no node"] }
        var broken: [String] = []
        if root.node(at: focusPath)?.window == nil {
            broken.append("focus is not a window")
        }
        // Prefix check encodes tree ancestry: `focus` must lie within the `viewRoot` subtree.
        if !focusPath.starts(with: viewPath) {
            broken.append("focus is outside the view")
        }
        return broken
    }
}

private extension Node {
    func brokenSplits() -> [String] {
        var broken: [String] = []
        visit { node in
            guard let split = node.split else { return }
            if split.children.isEmpty {
                broken.append("split \(node.id.rawValue) has no child")
            }
            let count = Double(split.children.count)
            // Allows floating-point rounding drift from `settleWeights`/`grow` while catching underflow.
            let floor = Split.minimumShare * (1 - Split.weightTolerance)
            if !split.children.allSatisfy({ $0.weight.isFinite && $0.weight >= floor }) {
                broken.append("split \(node.id.rawValue) has bad weights")
            } else if abs(split.totalWeight - count) > count * Split.weightTolerance {
                broken.append("split \(node.id.rawValue) has weights that left their scale")
            }
        }
        return broken
    }
}

public extension StateRule {
    /// The rules that the check fails to report on a state made to break them, plus any rule with
    /// no broken example. A caller runs this before it trusts a clean check: a checker that cannot
    /// see a broken state would pass every run. It lives here, beside the rules, because only this
    /// module can build a state that breaks one.
    static func undetected() -> [StateRule] {
        let missed = BrokenExample.all.filter { example in !example.violations.contains { $0.rule == example.rule } }.map(\.rule)
        let untested = allCases.filter { rule in !BrokenExample.all.contains { $0.rule == rule } }
        return missed + untested
    }
}

/// States and frames that break one rule each, made by hand.
private enum BrokenExample {
    private static let screen = Rect(x: 0, y: 0, width: 100, height: 100)
    private static let half = Rect(x: 0, y: 0, width: 50, height: 100)
    /// Half of it lies past the right edge of the screen.
    private static let aside = Rect(x: 75, y: 0, width: 50, height: 100)
    private static let notANumber = Rect(x: .nan, y: 0, width: 50, height: 100)
    /// With gaps the frames need not cover the screen, so an example checked with them proves
    /// the other frame checks only.
    private static let someGaps = Gaps(inner: 1, outer: 1)

    private static func leaf(_ window: UInt32, node: UInt64) -> Node {
        Node(id: NodeID(node), content: .window(WindowID(window)))
    }

    private static func cell(_ workspace: Workspace, on display: DisplayID = .main) -> WorkspaceCell {
        workspace.root == nil && workspace.viewRoot == nil && workspace.focus == nil
            ? WorkspaceCell()
            : WorkspaceCell(displays: [display: workspace])
    }

    private static func state(_ workspace: Workspace, extra: [Coord: WorkspaceCell] = [:], screen: Rect = screen) -> WMState {
        var state = WMState(screen: screen)
        state.grid = Grid(cells: extra.merging([.origin: cell(workspace)]) { _, current in current })
        state.nodeIDs = NodeIDSource(next: 100)
        return state
    }

    private static func row(_ nodes: [Node], weights: [Double] = []) -> Workspace {
        var split = Split(axis: .horizontal, nodes: nodes)
        for (index, weight) in weights.enumerated() {
            split.children[index].weight = weight
        }
        return Workspace(root: Node(id: NodeID(0), content: .split(split)), viewRoot: NodeID(0), focus: nodes.first?.id)
    }

    static let all: [(rule: StateRule, violations: [Violation])] = [
        (.windowOnce, state(row([leaf(1, node: 1), leaf(1, node: 2)])).violations()),
        (.nodeIDSource, collidingNodeIDSource.violations()),
        (.references, state(Workspace(root: leaf(1, node: 1), viewRoot: NodeID(1), focus: NodeID(9))).violations()),
        (.references, state(Workspace(root: leaf(1, node: 1), viewRoot: NodeID(9), focus: NodeID(1))).violations()),
        // The focus is a split, the focus is outside the view, and an empty workspace has a view.
        (.references, state(Workspace(root: row([leaf(1, node: 1), leaf(2, node: 2)]).root, viewRoot: NodeID(0), focus: NodeID(0))).violations()),
        (.references, state(Workspace(root: row([leaf(1, node: 1), leaf(2, node: 2)]).root, viewRoot: NodeID(1), focus: NodeID(2))).violations()),
        (.references, state(Workspace(root: nil, viewRoot: NodeID(1), focus: nil)).violations()),
        (.splitShape, state(row([leaf(1, node: 1), leaf(2, node: 2)], weights: [0, 2])).violations()),
        (.splitShape, state(row([leaf(1, node: 1), leaf(2, node: 2)], weights: [0.5, 0.5])).violations()),
        (.splitShape, state(Workspace(root: Node(id: NodeID(0), content: .split(Split(axis: .horizontal, nodes: []))), viewRoot: NodeID(0), focus: nil)).violations()),
        (.gridCells, state(Workspace(), extra: [Coord(x: 1, y: 0): WorkspaceCell()]).violations()),
        (.gridCells, emptyDisplayTreeInCell.violations()),
        // Disconnected display holding a tree, stale evacuation record, evacuated to connected
        // display, and stale promoted-secondary record.
        (.displays, windowOnDisconnectedDisplay.violations()),
        (.displays, staleEvacuatedDisplayRecord.violations()),
        (.displays, evacuatedToConnectedDisplay.violations()),
        (.displays, stalePromotedSecondaryRecord.violations()),
        (.fullScreenSlots, duplicateFullScreenWindow.violations()),
        (.overlap, WMState.frameViolations([WindowFrame(window: WindowID(1), frame: screen), WindowFrame(window: WindowID(2), frame: half)], screen: screen, gaps: .none)),
        (.coverage, WMState.frameViolations([WindowFrame(window: WindowID(1), frame: half)], screen: screen, gaps: .none)),
        (.coverage, WMState.frameViolations([WindowFrame(window: WindowID(1), frame: aside)], screen: screen, gaps: someGaps)),
        (.coverage, WMState.frameViolations([WindowFrame(window: WindowID(1), frame: notANumber)], screen: screen, gaps: someGaps)),
        // A limit for a window that is gone, a limit below the smallest size, and a frame below
        // its window's limit on a screen with room for it.
        (.smallestSize, limited(state(Workspace(root: leaf(1, node: 1), viewRoot: NodeID(1), focus: NodeID(1))), window: 2, wide).violations()),
        (.smallestSize, limited(state(Workspace(root: leaf(1, node: 1), viewRoot: NodeID(1), focus: NodeID(1))), window: 1, Size(width: 1, height: 1)).violations()),
        (.smallestSize, limited(state(row([leaf(1, node: 1), leaf(2, node: 2)]), screen: roomy), window: 1, wide)
            .violations(presentation: Presentation(frames: [WindowFrame(window: WindowID(1), frame: narrow), WindowFrame(window: WindowID(2), frame: beside)]))),
        // A window on another workspace leaking onto screen, and a hidden window omitted from `hidden`.
        (.workspaceVisibility, twoWorkspaces.violations(presentation: Presentation(frames: [WindowFrame(window: WindowID(1), frame: half), WindowFrame(window: WindowID(2), frame: half)]))),
        (.workspaceVisibility, twoWorkspaces.violations(presentation: Presentation(frames: [WindowFrame(window: WindowID(1), frame: screen)], hidden: []))),
    ]

    /// Two workspaces holding one window each, to test visibility partitioning across cells.
    private static let twoWorkspaces = state(
        Workspace(root: leaf(1, node: 1), viewRoot: NodeID(1), focus: NodeID(1)),
        extra: [Coord(x: 1, y: 0): cell(Workspace(root: leaf(2, node: 2), viewRoot: NodeID(2), focus: NodeID(2)))]
    )

    private static let emptyDisplayTreeInCell: WMState = {
        var broken = WMState(screen: screen)
        broken.grid = Grid(cells: [.origin: WorkspaceCell(displays: [.main: Workspace()])])
        return broken
    }()

    private static let windowOnDisconnectedDisplay: WMState = {
        var broken = WMState(screen: screen)
        broken.grid = Grid(cells: [
            .origin: WorkspaceCell(displays: [DisplayID(2): Workspace(root: leaf(1, node: 1), viewRoot: NodeID(1), focus: NodeID(1))]),
        ])
        return broken
    }()

    private static func singleWindowBroken(_ mutate: (inout WMState) -> Void) -> WMState {
        var broken = state(Workspace(root: leaf(1, node: 1), viewRoot: NodeID(1), focus: NodeID(1)))
        mutate(&broken)
        return broken
    }

    private static let staleEvacuatedDisplayRecord = singleWindowBroken {
        $0.evacuatedDisplays[WindowID(99)] = DisplayID(2)
    }

    private static let evacuatedToConnectedDisplay = singleWindowBroken {
        $0.evacuatedDisplays[WindowID(1)] = .main
    }

    private static let stalePromotedSecondaryRecord = singleWindowBroken {
        $0.promotedSecondary.insert(WindowID(99))
    }

    private static let duplicateFullScreenWindow = singleWindowBroken {
        $0.fullScreenSlots[WindowID(1)] = FullScreenSlot(workspace: .origin, display: .main, location: .soleRoot)
    }

    private static let collidingNodeIDSource = singleWindowBroken {
        $0.nodeIDs = NodeIDSource(next: 1)
    }

    /// A screen with room for `wide` and one window of the smallest size beside it.
    private static let roomy = Rect(x: 0, y: 0, width: 1000, height: 100)
    private static let wide = Size(width: 600, height: 60)
    /// Half of `roomy`: less than `wide`, so a window with that limit is too small in it.
    private static let narrow = Rect(x: 0, y: 0, width: 500, height: 100)
    private static let beside = Rect(x: 500, y: 0, width: 500, height: 100)

    private static func limited(_ state: WMState, window: UInt32, _ size: Size) -> WMState {
        var state = state
        state.minimumSizes[WindowID(window)] = size
        return state
    }
}
