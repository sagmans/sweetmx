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
    static let preferenceKey = "Scratchpad.frame"

    enum Limit {
        static let anchorRange: ClosedRange<Double> = 0 ... 1
        static let widthRange: ClosedRange<Double> = 320 ... 960
        static let heightRange: ClosedRange<Double> = 260 ... 960
    }

    let relX: Double
    let relY: Double
    let width: Double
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

    /// Encodes a validated frame for `UserDefaults` storage.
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
