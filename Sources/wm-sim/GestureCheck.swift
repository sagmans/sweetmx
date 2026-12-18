import Foundation
import WMCore

// Offline touch-recording replay and gesture recognizer fuzzing for `wm-sim`.
//
// Replays the real MacBook trackpad JSONL recordings from the S1 spike plus synthetic negative
// streams (2-finger scroll/pinch, 3-finger drag, 5-finger slide, repeated placements) through
// `WMCore.GestureRecognizer` with no hardware and no private framework.

/// Offline JSONL touch-stream replayer and seeded fuzzer for `WMCore.GestureRecognizer`.
enum GestureCheck {
    /// Input and synthesis bounds keeping replay and fuzz runs deterministic and memory-bounded.
    private enum Limit {
        /// Generous upper bound for recorded JSONL touch streams while guarding against huge inputs.
        static let fileBytes = 1024 * 1024
        static let maxFrames = 50000
        static let maximumFuzzSteps = 1_000_000
        static let maxSyntheticFingers = 8
        /// Exceeds `maximumContactsPerFrame` so oversized or corrupt frames must be dropped silently.
        static let extremeFingerCount = GestureRecognizer.Threshold.maximumContactsPerFrame + 4
        /// Approximates a brief hand gesture (~100 ms at 8 ms cadence) followed by a lift frame.
        static let placementFrames = 14
        /// Anchor, movement, and lift minimum; shorter remainders fall back to chaotic single frames.
        static let minimumStructuredFrames = 3
        static let extremeFrameOdds = 16
        static let specialCoordOdds = 10
        static let coordResolution = 1000
        static let timestampBuckets = 1000
    }

    /// Mixes chaotic frames with valid 4/5-finger gestures, ignored 2/3-finger motions, and arbitrary counts.
    private enum BatchKind: CaseIterable {
        case chaos
        case fourFinger
        case fiveFinger
        case twoOrThreeFinger
        case arbitrary
    }

    /// Geometry and sampling constants for synthetic trackpad placements (normalized 0...1 space, ~125 Hz).
    private enum Synthetic {
        static let touchingState: Int32 = GestureRecognizer.Threshold.touchingStates.lowerBound
        /// Spans states `0...8` so chaotic frames exercise non-touching, touching (`4...5`), and unknown values.
        static let stateUpperBound = 9
        static let frameInterval = 0.008
        static let baseX: Float = 0.5
        static let baseY: Float = 0.5
        static let radius: Float = 0.14
        static let swipeTravel: Float = 0.28
        static let pinchShrink: Float = 0.45
        static let pinchExpand: Float = 0.65
        static let twoFingerMinimum = 2
        static let twoOrThreeSpread = 2
        /// Non-finite and out-of-range coordinates guarding centroid and spread math against `NaN`/`Inf`.
        static let specialValues: [Float] = [.nan, .infinity, -.infinity, 0, -1, 2, 1e20]
    }

    private static let noneOutput = "none"

    /// Parses a bounded gesture fuzz step count; nil outside `1 ... Limit.maximumFuzzSteps`.
    static func stepCount(_ text: String) -> Int? {
        Int(text).flatMap { (1 ... Limit.maximumFuzzSteps).contains($0) ? $0 : nil }
    }

    /// Replays one JSONL touch recording file and returns each emitted gesture name (one per line),
    /// or `"none"` when the recording emits no gesture.
    static func replayFile(path: String) throws(SimulatorFailure) -> String {
        let text = try readUTF8(path: path, limit: Limit.fileBytes)
        let frames = try decodeFrames(text, path: path)
        var recognizer = GestureRecognizer()
        var recognized: [String] = []
        for frame in frames {
            if let gesture = recognizer.feed(frame) {
                recognized.append(gesture.displayName)
            }
        }
        if recognized.isEmpty {
            return "\(noneOutput)\n"
        }
        return recognized.joined(separator: "\n") + "\n"
    }

    /// Feeds `steps` seeded random and adversarial touch frames through `GestureRecognizer`,
    /// asserting every latch, finger-count, and numerical safety invariant after each frame.
    static func fuzz(steps: Int, seed: UInt64) throws(SimulatorFailure) -> String {
        var generator = SeededGenerator(seed: seed)
        var recognizer = GestureRecognizer()
        var firedInPlacement = false
        var gestures = 0
        var resets = 0
        var remaining = steps
        var step = 0

        while remaining > 0 {
            let batch = makePlacementBatch(&generator, maxFrames: remaining)
            for frame in batch {
                step += 1
                remaining -= 1
                let result = recognizer.feed(frame)
                if let problem = checkInvariants(frame: frame, result: result, firedInPlacement: &firedInPlacement, resets: &resets) {
                    throw SimulatorFailure(
                        message: "gesture fuzz failed at step \(step) of \(steps), seed \(seed): \(problem)",
                        status: EX_SOFTWARE
                    )
                }
                if result != nil {
                    gestures += 1
                }
            }
        }
        return "gesture fuzz ok: steps=\(steps) seed=\(seed) gestures=\(gestures) resets=\(resets)\n"
    }

    /// Decodes non-empty JSONL lines into `TouchFrame` values, rejecting empty streams, bad JSON, or excess frames.
    private static func decodeFrames(_ text: String, path: String) throws(SimulatorFailure) -> [TouchFrame] {
        let decoder = JSONDecoder()
        let rawLines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var frames: [TouchFrame] = []
        for (index, rawLine) in rawLines.enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                continue
            }
            guard frames.count < Limit.maxFrames else {
                throw SimulatorFailure(message: "\(path):\(index + 1): exceeds maximum of \(Limit.maxFrames) frames", status: EX_DATAERR)
            }
            do {
                try frames.append(decoder.decode(TouchFrame.self, from: Data(line.utf8)))
            } catch {
                throw SimulatorFailure(message: "\(path):\(index + 1): invalid touch frame", status: EX_DATAERR)
            }
        }
        guard !frames.isEmpty else {
            throw SimulatorFailure(message: "\(path): recording has no touch frames", status: EX_DATAERR)
        }
        return frames
    }

    /// Checks per-frame recognizer safety: silence on oversized/empty frames, single fire per placement,
    /// 4/5-finger limits (5-finger pinch-only to match palm rejection), and finite contact coordinates.
    private static func checkInvariants(
        frame: TouchFrame,
        result: TrackpadGesture?,
        firedInPlacement: inout Bool,
        resets: inout Int
    ) -> String? {
        if frame.fingers.count > GestureRecognizer.Threshold.maximumContactsPerFrame {
            return result == nil ? nil : "emitted gesture on oversized contact frame"
        }
        let touching = frame.fingers.filter { GestureRecognizer.Threshold.touchingStates.contains($0.state) }
        if touching.isEmpty {
            if firedInPlacement {
                resets += 1
            }
            firedInPlacement = false
            return result == nil ? nil : "emitted gesture with zero touching fingers"
        }
        guard let gesture = result else { return nil }
        if firedInPlacement {
            return "emitted second gesture before all fingers lifted"
        }
        if touching.count < GestureRecognizer.Threshold.minimumFingers || touching.count > GestureRecognizer.Threshold.maximumPinchFingers {
            return "emitted \(gesture.displayName) with \(touching.count) touching fingers"
        }
        if touching.count == GestureRecognizer.Threshold.maximumPinchFingers, !gesture.isPinch {
            return "emitted non-pinch \(gesture.displayName) with 5 fingers"
        }
        if touching.contains(where: { !$0.x.isFinite || !$0.y.isFinite }) {
            return "emitted gesture from non-finite coordinates"
        }
        firedInPlacement = true
        return nil
    }

    /// Generates either a structured multi-frame hand gesture (so swipes, pinches, and lifts are
    /// thoroughly exercised) or chaotic/adversarial frames (non-finite floats, huge counts, jitter).
    private static func makePlacementBatch(_ generator: inout SeededGenerator, maxFrames: Int) -> [TouchFrame] {
        guard maxFrames >= Limit.minimumStructuredFrames else {
            return [makeChaoticFrame(&generator)]
        }
        let kind = BatchKind.allCases[generator.index(below: BatchKind.allCases.count)]
        let fingerCount: Int
        switch kind {
        case .chaos:
            return [makeChaoticFrame(&generator)]
        case .fourFinger:
            fingerCount = GestureRecognizer.Threshold.swipeFingerCount
        case .fiveFinger:
            fingerCount = GestureRecognizer.Threshold.maximumPinchFingers
        case .twoOrThreeFinger:
            fingerCount = Synthetic.twoFingerMinimum + generator.index(below: Synthetic.twoOrThreeSpread)
        case .arbitrary:
            fingerCount = 1 + generator.index(below: Limit.maxSyntheticFingers)
        }
        let length = min(maxFrames, Limit.placementFrames)
        let gesture = TrackpadGesture.allCases[generator.index(below: TrackpadGesture.allCases.count)]
        return synthesizePlacement(fingerCount: fingerCount, gesture: gesture, length: length)
    }

    /// Synthesizes a circular finger ring performing `gesture`, ending with a lift frame to exercise latch reset.
    private static func synthesizePlacement(fingerCount: Int, gesture: TrackpadGesture, length: Int) -> [TouchFrame] {
        var frames: [TouchFrame] = []
        frames.reserveCapacity(length)
        let moveFrames = max(1, length - 1)
        for index in 0 ..< moveFrames {
            let progress = Float(index) / Float(max(1, moveFrames - 1))
            let fingers = (0 ..< fingerCount).map { slot -> TouchFinger in
                let angle = Float(slot) * (2 * Float.pi / Float(max(1, fingerCount)))
                let baseOffsetX = cosf(angle) * Synthetic.radius
                let baseOffsetY = sinf(angle) * Synthetic.radius
                let (x, y) = displaced(offsetX: baseOffsetX, offsetY: baseOffsetY, gesture: gesture, progress: progress)
                return TouchFinger(id: Int32(slot + 1), state: Synthetic.touchingState, x: x, y: y)
            }
            frames.append(TouchFrame(t: Double(index) * Synthetic.frameInterval, fingers: fingers))
        }
        // End every synthesized placement with a clean lift so subsequent placements exercise reset behavior.
        frames.append(TouchFrame(t: Double(moveFrames) * Synthetic.frameInterval, fingers: []))
        return frames
    }

    /// Maps normalized progress `0...1` onto linear centroid translation (swipes) or radial scaling (pinches).
    private static func displaced(offsetX: Float, offsetY: Float, gesture: TrackpadGesture, progress: Float) -> (Float, Float) {
        switch gesture {
        case .swipeLeft:
            return (Synthetic.baseX + offsetX - Synthetic.swipeTravel * progress, Synthetic.baseY + offsetY)
        case .swipeRight:
            return (Synthetic.baseX + offsetX + Synthetic.swipeTravel * progress, Synthetic.baseY + offsetY)
        case .swipeUp:
            return (Synthetic.baseX + offsetX, Synthetic.baseY + offsetY + Synthetic.swipeTravel * progress)
        case .swipeDown:
            return (Synthetic.baseX + offsetX, Synthetic.baseY + offsetY - Synthetic.swipeTravel * progress)
        case .pinchIn:
            let scale = 1 - Synthetic.pinchShrink * progress
            return (Synthetic.baseX + offsetX * scale, Synthetic.baseY + offsetY * scale)
        case .pinchOut:
            let scale = 1 + Synthetic.pinchExpand * progress
            return (Synthetic.baseX + offsetX * scale, Synthetic.baseY + offsetY * scale)
        }
    }

    /// Produces arbitrary finger counts (occasionally over the cap), contact states, and adversarial coordinates.
    private static func makeChaoticFrame(_ generator: inout SeededGenerator) -> TouchFrame {
        let count: Int = generator.index(below: Limit.extremeFrameOdds) == 0
            ? Limit.extremeFingerCount
            : generator.index(below: Limit.maxSyntheticFingers + 1)
        let fingers = (0 ..< count).map { slot -> TouchFinger in
            let state = Int32(generator.index(below: Synthetic.stateUpperBound))
            let x = randomCoord(&generator)
            let y = randomCoord(&generator)
            return TouchFinger(id: Int32(slot), state: state, x: x, y: y)
        }
        return TouchFrame(t: Double(generator.index(below: Limit.timestampBuckets)) * Synthetic.frameInterval, fingers: fingers)
    }

    private static func randomCoord(_ generator: inout SeededGenerator) -> Float {
        if generator.index(below: Limit.specialCoordOdds) == 0 {
            return Synthetic.specialValues[generator.index(below: Synthetic.specialValues.count)]
        }
        return Float(generator.index(below: Limit.coordResolution)) / Float(Limit.coordResolution)
    }
}
