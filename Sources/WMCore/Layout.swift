// Layout math: from a workspace tree to one frame per visible window. Pure, so the same tree and
// screen always give the same frames, and `wm-sim` can compare them with an expected file.

/// The frame the layout gives to one window.
public struct WindowFrame: Equatable, Sendable {
    public let window: WindowID
    public let frame: Rect

    public init(window: WindowID, frame: Rect) {
        self.window = window
        self.frame = frame
    }
}

/// One frame for each window inside the workspace's `viewRoot`, in tree order. Windows outside the
/// view get no frame; they are hidden.
///
/// Frames are in whole points. With no gaps they tile `screenRect` exactly: no overlap and no
/// hole, however deep the tree is. While the screen has room, each window gets at least its
/// smallest size (`minimumSizes`, else `Size.smallestWindow`) and its neighbors take the
/// difference. When it has no room, the windows share what there is by their smallest sizes, so
/// a frame can still be smaller than its window accepts; the platform layer reads back the frame
/// a real window took.
public func layout(_ workspace: Workspace, screenRect: Rect, gaps: Gaps, minimumSizes: [WindowID: Size] = [:]) -> [WindowFrame] {
    guard screenRect.isUsable, let viewRoot = workspace.viewRoot, let view = workspace.root?.find(viewRoot) else { return [] }
    // Each window is inset by half the inner gap, so two neighbors are one inner gap apart. The
    // screen is inset by the rest, so a window at the edge is one outer gap from it.
    let screen = Box(screenRect)
    let placement = Placement(halfInner: gaps.inner / 2, limit: screen, room: Room(minimumSizes: minimumSizes, inner: gaps.inner))
    var frames: [WindowFrame] = []
    placement.place(view, in: screen.inset(by: gaps.outer - placement.halfInner), into: &frames)
    return frames
}

/// True when the view of `workspace` has room for the smallest size of every window in it, on both
/// axes. The layout then owes each of them that size, which the state check holds it to. False
/// when the inner gap is more than twice the outer one: the first box is then larger than the
/// screen, and a window at the edge loses the part that lies outside.
func viewHasRoom(_ workspace: Workspace, screenRect: Rect, gaps: Gaps, minimumSizes: [WindowID: Size]) -> Bool {
    guard screenRect.isUsable, gaps.outer >= gaps.inner / 2,
          let viewRoot = workspace.viewRoot, let view = workspace.root?.find(viewRoot)
    else { return false }
    let room = Room(minimumSizes: minimumSizes, inner: gaps.inner)
    let inset = 2 * gaps.outer - gaps.inner
    return room.needed(by: view, along: .horizontal) <= screenRect.width - inset
        && room.needed(by: view, along: .vertical) <= screenRect.height - inset
}

/// The room a node needs so that every window below it gets its smallest size. It is asked again
/// for each layout and not kept in the tree: the tree would then hold a number that every edit
/// and every size report had to keep right.
struct Room {
    let minimumSizes: [WindowID: Size]
    /// A window's box holds half the inner gap on each side of its frame.
    let inner: Double

    /// Along its own axis a split needs the sum of its children, across it the largest of them.
    func needed(by node: Node, along axis: Axis) -> Double {
        switch node.content {
        case let .window(window):
            return (minimumSizes[window] ?? .smallestWindow).extent(along: axis) + inner
        case let .split(split):
            let parts = split.children.map { needed(by: $0.node, along: axis) }
            return split.axis == axis ? parts.reduce(0, +) : parts.max() ?? 0
        }
    }
}

/// What stays the same for every node of one layout.
private struct Placement {
    let halfInner: Double
    /// The screen; no frame leaves it. An inner gap larger than twice the outer gap makes the
    /// first box larger than the screen, and a part smaller than the gap closes at its middle,
    /// which can then lie outside the screen. Such a window gets an empty frame at the screen
    /// edge.
    let limit: Box
    let room: Room

    func place(_ node: Node, in box: Box, into frames: inout [WindowFrame]) {
        switch node.content {
        case let .window(window):
            frames.append(WindowFrame(window: window, frame: box.inset(by: halfInner).clamped(to: limit).snapped))
        case let .split(split):
            let needs = split.children.map { room.needed(by: $0.node, along: split.axis) }
            for (child, part) in zip(split.children, box.divided(along: split.axis, weights: split.children.map(\.weight), needs: needs)) {
                place(child.node, in: part, into: &frames)
            }
        }
    }
}

/// A rectangle held as its four edges. Two neighbors share one edge value, bit for bit, which a
/// rectangle held as an origin and a size cannot promise: `x + width` may round differently from
/// the next `x`. Shared edges are what make the frames tile with no overlap and no hole.
private struct Box {
    var minX: Double
    var minY: Double
    var maxX: Double
    var maxY: Double

    init(_ rect: Rect) {
        minX = rect.x
        minY = rect.y
        maxX = rect.maxX
        maxY = rect.maxY
    }

    /// Shrinks every side by `amount` (grows it when negative). A box too small for the inset
    /// closes at its middle, so a gap larger than the window gives an empty frame, never one
    /// turned inside out.
    func inset(by amount: Double) -> Box {
        var box = self
        (box.minX, box.maxX) = Box.inset(minX, maxX, by: amount)
        (box.minY, box.maxY) = Box.inset(minY, maxY, by: amount)
        return box
    }

    private static func inset(_ lower: Double, _ upper: Double, by amount: Double) -> (Double, Double) {
        let (low, high) = (lower + amount, upper - amount)
        guard low <= high else {
            let middle = lower + (upper - lower) / 2
            return (middle, middle)
        }
        return (low, high)
    }

    /// The part of this box inside `limit`. Each edge moves by itself and keeps its order, so two
    /// boxes that did not overlap before do not overlap after.
    func clamped(to limit: Box) -> Box {
        var box = self
        box.minX = min(max(minX, limit.minX), limit.maxX)
        box.maxX = min(max(maxX, limit.minX), limit.maxX)
        box.minY = min(max(minY, limit.minY), limit.maxY)
        box.maxY = min(max(maxY, limit.minY), limit.maxY)
        return box
    }

    /// One box per weight along `axis`. The first starts at this box's first edge and the last
    /// ends at its last edge exactly, so rounding can never leave a strip uncovered. `needs` is
    /// the room each part must have while this box is large enough for all of them.
    func divided(along axis: Axis, weights given: [Double], needs: [Double]) -> [Box] {
        let (lower, upper) = axis == .horizontal ? (minX, maxX) : (minY, maxY)
        let weights = Box.shares(weights: given, needs: needs, length: upper - lower)
        let total = weights.reduce(0, +)
        var parts: [Box] = []
        parts.reserveCapacity(weights.count)
        var start = lower
        var running = 0.0
        for (index, weight) in weights.enumerated() {
            running += weight
            // Weights that are not positive numbers are a fault; the children then share one
            // point, which the state check reports, instead of frames made from NaN.
            let share = total > 0 && total.isFinite ? running / total : 0
            let end = index == weights.count - 1 ? upper : min(max(lower + (upper - lower) * share, start), upper)
            var part = self
            if axis == .horizontal {
                (part.minX, part.maxX) = (start, end)
            } else {
                (part.minY, part.maxY) = (start, end)
            }
            parts.append(part)
            start = end
        }
        return parts
    }

    /// The weights to divide `length` by, so that each part gets the room it needs.
    ///
    /// A part whose share is below its need is set to that need and stays there; the others
    /// divide what is left by their weights. That can push one more part below its need, so it
    /// repeats, at most once for each part. When every share is large enough the weights come
    /// back as they are, so a tree with room to spare is laid out by its weights alone.
    ///
    /// When the needs do not fit at all, the parts divide the length by their needs: a window
    /// that accepts nothing below 900 points then still gets more than one that accepts 100.
    static func shares(weights: [Double], needs: [Double], length: Double) -> [Double] {
        let totalNeed = needs.reduce(0, +)
        guard totalNeed.isFinite, length.isFinite, needs.count == weights.count else { return weights }
        // Returning `weights` when `totalNeed == 0` avoids all-zero shares that would collapse
        // every child onto one point on degenerate zero-minimum inputs.
        guard totalNeed < length else { return totalNeed > 0 ? needs : weights }
        var pinned = Array(repeating: false, count: weights.count)
        var pinnedNeed = 0.0
        while true {
            let free = weights.indices.filter { !pinned[$0] }
            let freeWeight = free.reduce(0) { $0 + weights[$1] }
            // Weights that are not positive numbers are a fault the state check reports.
            guard freeWeight.isFinite, freeWeight > 0 else { return weights }
            let freeLength = length - pinnedNeed
            let low = free.filter { freeLength * weights[$0] / freeWeight < needs[$0] }
            guard !low.isEmpty else {
                guard free.count < weights.count else { return weights }
                return weights.indices.map { pinned[$0] ? needs[$0] : freeLength * weights[$0] / freeWeight }
            }
            for index in low {
                pinned[index] = true
                pinnedNeed += needs[index]
            }
        }
    }

    /// Whole points. Each edge is rounded by itself, so an edge that two boxes share rounds to
    /// the same point for both.
    var snapped: Rect {
        let (left, top) = (minX.rounded(), minY.rounded())
        return Rect(x: left, y: top, width: max(maxX.rounded() - left, 0), height: max(maxY.rounded() - top, 0))
    }
}
