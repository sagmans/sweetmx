// Retention limits and size ceilings for clipboard history storage and caches.
//
// Isolated as a leaf file with zero dependencies on `ClipboardItem` or `ClipboardImageStore`
// so image storage, archiving, caches, and retention logic share one source of truth without
// introducing intra-target dependency cycles.

import Foundation

/// Retention rules and size budgets of the clipboard history. Internal, not private, so caches
/// that mirror the history derive their bounds from `itemCount` instead of drifting.
nonisolated enum ClipboardHistoryLimits {
    private static let kibibyte = 1024
    private static let mebibyte = kibibyte * kibibyte
    private static let secondsPerDay: TimeInterval = 24 * 60 * 60
    private static let retentionDays: TimeInterval = 30

    /// Worst-case UTF-8 expansion of one byte under JSON `\uXXXX` escaping, used to budget without encoding.
    static let maximumJSONEscapeBytes = 6
    /// Base64 emits 4 bytes per 3-byte input group; retained so image costing matches the old inline-Base64 format.
    static let base64GroupWidth = 4
    static let base64GroupBytes = 3
    /// Caps history length and bounds derived cache sizes and search work.
    static let itemCount = 50
    /// Caps a single text clip to bound memory, archive growth, and fuzzy-fold latency.
    static let textBytes = 256 * kibibyte
    /// Caps a single image clip and sets the private-file read ceiling in `ClipboardImageStore`.
    static let imageBytes = 8 * mebibyte
    /// Internal so archive loading can stop reading image files once retention could keep no more.
    static let payloadBudget = 32 * mebibyte
    /// Hard ceiling on reading or writing `clipboard_history.json`, leaving headroom above `payloadBudget` for metadata.
    static let archiveReadLimit = 64 * mebibyte
    /// Hourly on-disk expiry sweep; reads already hide expired clips immediately via `cutoff(at:)`.
    static let expirySweepInterval: TimeInterval = 60 * 60

    /// Earliest timestamp still eligible to remain in history at `now`.
    static func cutoff(at now: Date = Date()) -> Date {
        now.addingTimeInterval(-retentionDays * secondsPerDay)
    }
}
