// The rules that every state must keep, written once and apart from the code that is meant to
// keep them. `wm-sim --fuzz` applies them after each random input, and the platform layer can
// apply them to a live state when a window ends up in the wrong place.

/// One rule that a state must keep. The raw value is the name a failure report prints.
public enum StateRule: String, CaseIterable, Sendable {
    /// Every window is in exactly one tree, once, and every node name is used once.
    case windowOnce = "window-once"
    /// `viewRoot` and `focus` name existing nodes, and the focus is a window inside the view.
    case references
    /// Every split has a child, and the weights keep one scale: their mean is one and none is
    /// below `Split.minimumShare`.
    case splitShape = "split-shape"
    /// Every connected display has a valid entry, a distinct active workspace, and `focusedDisplay`
    /// stays synchronized with `grid.current` and `screen`.
    case displays
    /// Every active display cell exists, and no inactive workspace is empty.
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
    /// Every window across all workspaces is either visible inside a display's active view or
    /// hidden; no window on an inactive workspace or outside `viewRoot` may appear on screen.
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
        var found = duplicateNames() + displayViolations()
        let active = activeCoords
        for coord in active where grid.cells[coord] == nil {
            found.append(Violation(rule: .gridCells, detail: "active display cell \(coord) has no workspace"))
        }
        for (coord, workspace) in grid.cells {
            if workspace.root == nil, !active.contains(coord) {
                found.append(Violation(rule: .gridCells, detail: "empty workspace kept at \(coord)"))
            }
            found += workspace.brokenReferences().map { Violation(rule: .references, detail: "\(coord): \($0)") }
            found += (workspace.root?.brokenSplits() ?? []).map { Violation(rule: .splitShape, detail: "\(coord): \($0)") }
        }
        let presentation = presentation ?? Presentation(of: self)
        let treeWindows = Set(grid.cells.values.flatMap(\.windows))
        return found
            + fullScreenViolations(presentation, treeWindows: treeWindows)
            + displayFrameAndSizeViolations(presentation, treeWindows: treeWindows)
            + visibilityViolations(presentation, allWindows: treeWindows)
    }

    private func displayViolations() -> [Violation] {
        var found: [Violation] = []
        guard !displays.isEmpty else {
            return [Violation(rule: .displays, detail: "no connected display exists")]
        }
        guard let focused = displays[focusedDisplay] else {
            found.append(Violation(rule: .displays, detail: "focusedDisplay \(focusedDisplay.rawValue) is not connected"))
            return found
        }
        if focused.current != grid.current {
            found.append(Violation(rule: .displays, detail: "grid.current \(grid.current) disagrees with focused display \(focused.current)"))
        }
        if focused.screen != screen {
            found.append(Violation(rule: .displays, detail: "screen disagrees with focused display screen"))
        }
        var seenCoords: [Coord: DisplayID] = [:]
        for (key, display) in displays {
            if key != display.id {
                found.append(Violation(rule: .displays, detail: "display key \(key.rawValue) mismatches display id \(display.id.rawValue)"))
            }
            if let existing = seenCoords[display.current] {
                found.append(Violation(
                    rule: .displays,
                    detail: "displays \(existing.rawValue) and \(display.id.rawValue) both show workspace \(display.current)"
                ))
            } else {
                seenCoords[display.current] = display.id
            }
        }
        return found
    }

    private func fullScreenViolations(_ presentation: Presentation, treeWindows: Set<WindowID>) -> [Violation] {
        var found: [Violation] = []
        let presented = Set(presentation.frames.map(\.window)).union(presentation.hidden)
        for window in fullScreenSlots.keys.sorted() {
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
        let held = treeWindows.union(fullScreenSlots.keys)
        var found = minimumSizeMetadataViolations(held: held)
        let ordered = orderedDisplays
        if ordered.count <= 1 {
            found += WMState.frameViolations(presentation.frames, screen: screen, gaps: gaps)
            found += workspaceSizeViolations(presentation.frames, workspace: grid.currentWorkspace, screen: screen)
            return found
        }
        let framesByWindow = Dictionary(presentation.frames.map { ($0.window, $0) }, uniquingKeysWith: { first, _ in first })
        for display in ordered {
            let workspace = grid.cells[display.current] ?? Workspace()
            let displayFrames = workspace.visibleWindows.compactMap { framesByWindow[$0] }
            found += WMState.frameViolations(displayFrames, screen: display.screen, gaps: gaps)
            found += workspaceSizeViolations(displayFrames, workspace: workspace, screen: display.screen)
        }
        return found
    }

    private func visibilityViolations(_ presentation: Presentation, allWindows: Set<WindowID>) -> [Violation] {
        let expectedVisible = Set(orderedDisplays.flatMap { (grid.cells[$0.current] ?? Workspace()).visibleWindows })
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
        for workspace in grid.cells.values {
            workspace.root?.visit { node in
                if !nodes.insert(node.id).inserted {
                    found.append(Violation(rule: .windowOnce, detail: "node \(node.id.rawValue) appears twice"))
                }
                if let window = node.window, !windows.insert(window).inserted {
                    found.append(Violation(rule: .windowOnce, detail: "window \(window.rawValue) appears twice"))
                }
            }
        }
        return found
    }
}

extension WMState {
    /// How far the weights of a split may be from their scale, as a part of it. Each edit leaves a
    /// rounding error of a few bits; this is far above that and far below any real drift.
    static let weightTolerance = 1e-9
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
            let floor = Split.minimumShare * (1 - WMState.weightTolerance)
            if !split.children.allSatisfy({ $0.weight.isFinite && $0.weight >= floor }) {
                broken.append("split \(node.id.rawValue) has bad weights")
            } else if abs(split.totalWeight - count) > count * WMState.weightTolerance {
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

    private static func state(_ workspace: Workspace, extra: [Coord: Workspace] = [:], screen: Rect = screen) -> WMState {
        var state = WMState(screen: screen)
        state.grid = Grid(cells: extra.merging([.origin: workspace]) { _, current in current })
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
        (.references, state(Workspace(root: leaf(1, node: 1), viewRoot: NodeID(1), focus: NodeID(9))).violations()),
        (.references, state(Workspace(root: leaf(1, node: 1), viewRoot: NodeID(9), focus: NodeID(1))).violations()),
        // The focus is a split, the focus is outside the view, and an empty workspace has a view.
        (.references, state(Workspace(root: row([leaf(1, node: 1), leaf(2, node: 2)]).root, viewRoot: NodeID(0), focus: NodeID(0))).violations()),
        (.references, state(Workspace(root: row([leaf(1, node: 1), leaf(2, node: 2)]).root, viewRoot: NodeID(1), focus: NodeID(2))).violations()),
        (.references, state(Workspace(root: nil, viewRoot: NodeID(1), focus: nil)).violations()),
        (.splitShape, state(row([leaf(1, node: 1), leaf(2, node: 2)], weights: [0, 2])).violations()),
        (.splitShape, state(row([leaf(1, node: 1), leaf(2, node: 2)], weights: [0.5, 0.5])).violations()),
        (.splitShape, state(Workspace(root: Node(id: NodeID(0), content: .split(Split(axis: .horizontal, nodes: []))), viewRoot: NodeID(0), focus: nil)).violations()),
        (.gridCells, state(Workspace(), extra: [Coord(x: 1, y: 0): Workspace()]).violations()),
        // Two displays showing the same workspace, and a full-screen window duplicated in the tree.
        (.displays, duplicateDisplayWorkspace.violations()),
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
        extra: [Coord(x: 1, y: 0): Workspace(root: leaf(2, node: 2), viewRoot: NodeID(2), focus: NodeID(2))]
    )

    private static let duplicateDisplayWorkspace: WMState = {
        var broken = state(Workspace(root: leaf(1, node: 1), viewRoot: NodeID(1), focus: NodeID(1)))
        broken.displays[DisplayID(2)] = DisplayState(id: DisplayID(2), screen: screen, current: .origin)
        return broken
    }()

    private static let duplicateFullScreenWindow: WMState = {
        var broken = state(Workspace(root: leaf(1, node: 1), viewRoot: NodeID(1), focus: NodeID(1)))
        broken.fullScreenSlots[WindowID(1)] = FullScreenSlot(
            workspace: .origin,
            parentNode: nil,
            parentAxis: nil,
            anchorNode: nil,
            anchorWindow: nil,
            insertAfterAnchor: true,
            weight: Split.unitWeight
        )
        return broken
    }()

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
