// What a state looks like on the screen, and the effects that take the screen from one state to
// the next. The reducer changes the state only; effects are always the difference between two
// presentations, so no rule can forget to move, hide or focus a window.

/// What the screen must show for one state: a frame for each visible window across all connected
/// displays, the windows that are hidden, and the window with the focus.
public struct Presentation: Equatable, Sendable {
    /// Windows inside each connected display's active view, ordered by display then tree order.
    public let frames: [WindowFrame]
    /// Every other window the model knows, in ascending order: windows outside zoomed views and
    /// windows on workspaces not currently shown on any display.
    public let hidden: [WindowID]
    /// Focused window on `focusedDisplay` inside `currentCoord`, or nil when that display is empty.
    public let focus: WindowID?

    /// Computes frames across all connected displays and sorts `hidden` ascending so output never
    /// depends on dictionary iteration order.
    public init(of state: WMState) {
        var placed: [WindowFrame] = []
        for display in state.orderedDisplays {
            let workspace = state.workspace(at: state.currentCoord, on: display.id)
            placed += layout(workspace, screenRect: display.frame, gaps: state.gaps, minimumSizes: state.minimumSizes)
        }
        frames = placed
        let visible = Set(placed.map(\.window))
        hidden = state.grid.cells.values.flatMap(\.windows).filter { !visible.contains($0) }.sorted()
        focus = state.currentWorkspace.focusedWindow
    }

    /// A presentation made by hand, for the state check's examples of a broken layout.
    init(frames: [WindowFrame], hidden: [WindowID] = [], focus: WindowID? = nil) {
        self.frames = frames
        self.hidden = hidden
        self.focus = focus
    }

    /// The effects that turn `self` on the screen into `newer`: hides first, so a window never
    /// shows over the ones about to move, then frames, then the focus.
    ///
    /// `reportedFocus` is a window that the system itself just focused. Raising it again would
    /// only send the same event back, so it gets no focus effect.
    ///
    /// `invalidated` names windows whose backing instance was destroyed and recreated within the
    /// same batch (for example a retained window reopened under the same ID); their physical frame
    /// and hidden state cannot be assumed to match `self`.
    public func effects(
        to newer: Presentation,
        reportedFocus: WindowID? = nil,
        invalidated: Set<WindowID> = []
    ) -> [Effect] {
        let wasHidden = Set(hidden)
        let oldFrames = Dictionary(frames.map { ($0.window, $0.frame) }) { first, _ in first }
        var effects: [Effect] = newer.hidden
            .filter { invalidated.contains($0) || !wasHidden.contains($0) }
            .map(Effect.hide)
        effects += newer.frames
            .filter { invalidated.contains($0.window) || oldFrames[$0.window] != $0.frame }
            .map { .setFrame($0.window, $0.frame) }
        if let focus = newer.focus, focus != self.focus || invalidated.contains(focus), focus != reportedFocus {
            effects.append(.raiseAndFocus(focus))
        }
        return effects
    }
}
