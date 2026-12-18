// Normalized screen-relative panel geometry for Quick Scratchpad.
//
// Owned beside the scratchpad subsystem (matching `UninstallSettings` and `HotkeyManager`) so
// `ScratchpadFrame.Limit` is the single source of truth for panel size and anchor bounds shared
// across `AppSettingsStore`, `ScratchpadTokens`, `ScratchpadPanel`, and `ScratchpadController`.

import Foundation

/// Normalized screen-relative anchor and size of the floating Quick Scratchpad panel.
///
/// Storing relative `[0, 1]` coordinates beside point dimensions lets SweetMX reopen or summon the
/// scratchpad onto any connected display while staying inside that display's visible bounds.
struct ScratchpadFrame: Codable, Equatable, Sendable {
    /// `UserDefaults` and `app-settings.json` key storing encoded panel geometry.
    static let preferenceKey = "Scratchpad.frame"

    /// Bounds shared across decoding, settings validation, and `NSPanel` resize limits.
    enum Limit {
        /// Valid normalized `[0, 1]` anchor range inside a display's available slack.
        static let anchorRange: ClosedRange<Double> = 0 ... 1
        /// Permitted panel width range in points.
        static let widthRange: ClosedRange<Double> = 320 ... 960
        /// Permitted panel height range in points.
        static let heightRange: ClosedRange<Double> = 260 ... 960
    }

    /// Horizontal slack fraction from left (`0`) to right (`1`) of `visibleFrame`.
    let relX: Double
    /// Vertical slack fraction from top (`0`) to bottom (`1`) of `visibleFrame`.
    let relY: Double
    /// Panel width in points, clamped to `Limit.widthRange`.
    let width: Double
    /// Panel height in points, clamped to `Limit.heightRange`.
    let height: Double

    /// Validates finite bounds so corrupted defaults or settings cannot place the panel off-screen
    /// or collapse it below usable dimensions.
    var isValid: Bool {
        relX.isFinite && relY.isFinite && width.isFinite && height.isFinite
            && Limit.anchorRange.contains(relX)
            && Limit.anchorRange.contains(relY)
            && Limit.widthRange.contains(width)
            && Limit.heightRange.contains(height)
    }

    /// Encodes a validated frame for `UserDefaults` storage with sorted keys for deterministic output.
    func encodedData() -> Data? {
        guard isValid else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(self)
    }

    /// Decodes and validates a stored frame from `UserDefaults` data.
    static func decode(from data: Data) -> ScratchpadFrame? {
        guard let frame = try? JSONDecoder().decode(ScratchpadFrame.self, from: data),
              frame.isValid
        else { return nil }
        return frame
    }
}
