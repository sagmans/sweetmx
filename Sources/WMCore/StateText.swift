// The text form of a state, for the tools that show one: the simulator prints it for scenario
// files, and the control socket sends the tree in it. One writer, so a tree reads the same in a
// scenario's expected file and in the answer of a running app.

/// The text form of a state. Short words and whole numbers, so an expected file reads like a
/// description of the screen and a diff shows which window moved.
public enum StateText {
    /// Marks the node that fills the screen, in front of it.
    private static let viewMark = "@"
    /// Marks the focused window, after it.
    private static let focusMark = "*"
    /// Stands for "none" where a list or a tree is empty, so no line ends in a bare keyword.
    private static let nothing = "-"

    /// Formats `state` into stable lines for scenario expectations and control responses.
    ///
    /// Emits per-display lines only when more than one display is connected (keeping single-display
    /// expectations compact) and emits `fullscreen` only when at least one window holds a slot.
    public static func lines(_ state: WMState) -> [String] {
        let workspace = state.currentWorkspace
        let presentation = Presentation(of: state)
        let hidden = presentation.hidden.map { String($0.rawValue) }
        var output = [
            "grid \(state.currentCoord.x),\(state.currentCoord.y) workspaces \(state.grid.cells.count) zoom \(workspace.zoomDepth)",
        ]
        let displays = state.orderedDisplays
        if displays.count > 1 {
            for display in displays {
                let mark = display.id == state.focusedDisplay ? focusMark : ""
                let displayTree = state.workspace(at: state.currentCoord, on: display.id)
                let treeText = displayTree.root.map { tree($0, in: displayTree) } ?? nothing
                output.append("display \(display.id.rawValue) \(rect(display.frame))\(mark) tree \(treeText)")
            }
        }
        output.append("tree \(workspace.root.map { tree($0, in: workspace) } ?? nothing)")
        output += presentation.frames.map { "frame \($0.window.rawValue) \(rect($0.frame))" }
        output.append("hidden \(hidden.isEmpty ? nothing : hidden.joined(separator: " "))")
        let fullScreenWindows = state.fullScreenWindows
        if !fullScreenWindows.isEmpty {
            let fullScreen = fullScreenWindows.map { String($0.rawValue) }.joined(separator: " ")
            output.append("fullscreen \(fullScreen)")
        }
        return output
    }

    /// Canonical one-line text for an emitted effect, matching scenario expectations.
    public static func effect(_ effect: Effect) -> String {
        switch effect {
        case let .setFrame(window, frame): "frame \(window.rawValue) \(rect(frame))"
        case let .hide(window): "hide \(window.rawValue)"
        case let .raiseAndFocus(window): "focus \(window.rawValue)"
        }
    }

    /// The tree on one line: `h(...)` and `v(...)` for the two kinds of split, window numbers for
    /// windows.
    public static func tree(_ node: Node, in workspace: Workspace) -> String {
        let view = node.id == workspace.viewRoot ? viewMark : ""
        switch node.content {
        case let .window(window):
            return "\(view)\(window.rawValue)\(node.id == workspace.focus ? focusMark : "")"
        case let .split(split):
            let children = split.children.map { tree($0.node, in: workspace) }.joined(separator: " ")
            return "\(view)\(split.axis == .horizontal ? "h" : "v")(\(children))"
        }
    }

    /// Formats a rectangle as `x y width height` in screen points.
    public static func rect(_ rect: Rect) -> String {
        [rect.x, rect.y, rect.width, rect.height].map(number).joined(separator: " ")
    }

    /// Frames are whole points, so they print as whole numbers. A value too large for that prints
    /// as it is; it can only come from a screen of that size.
    private static func number(_ value: Double) -> String {
        Int(exactly: value).map(String.init) ?? String(value)
    }
}
