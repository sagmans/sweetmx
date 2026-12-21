// Bounded, fail-closed frecency schema and immutable lookup table for app-search ranking.
//
// Kept Foundation-only and nonisolated so both `@MainActor` persistence (`AppUsageStore`) and
// background scoring (`SearchService`) share identical math and validation with zero UI imports.

import Foundation

/// Persisted usage record for one application bundle path, storing both decaying ranking state
/// and a non-decaying lifetime pick counter for the inspector UI.
nonisolated struct AppUsageEntry: Codable, Equatable, Sendable {
    let totalPicks: Int
    let decayedWeight: Double
    let lastPickedAt: Date

    /// Verifies positive pick count, bounded finite weight, and bounded non-extreme timestamp.
    var isValid: Bool {
        totalPicks >= 1
            && decayedWeight.isFinite
            && decayedWeight > 0
            && decayedWeight <= AppUsageSnapshot.Limit.maxStoredWeight
            && lastPickedAt >= AppUsageSnapshot.Limit.minTimestamp
            && lastPickedAt <= AppUsageSnapshot.Limit.maxTimestamp
    }

    /// Evaluates exponential 30-day half-life decay at `now`, clamping negative clock skew.
    func effectiveWeight(at now: Date) -> Double {
        // Clamp backwards clock adjustments so future timestamps never amplify historical picks.
        let elapsed = max(0, now.timeIntervalSince(lastPickedAt))
        let decayFactor = pow(AppUsageSnapshot.Limit.decayBase, elapsed / AppUsageSnapshot.Limit.halfLifeSeconds)
        return min(decayedWeight * decayFactor, AppUsageSnapshot.Limit.maxStoredWeight)
    }

    /// Advances pick count and decays prior weight before adding a new launch pick at `now`.
    func recordingPick(at now: Date) -> AppUsageEntry {
        let nextTotal = totalPicks == Int.max ? Int.max : totalPicks + 1
        let nextWeight = min(
            effectiveWeight(at: now) + AppUsageSnapshot.Limit.pickIncrement,
            AppUsageSnapshot.Limit.maxStoredWeight
        )
        return AppUsageEntry(
            totalPicks: nextTotal,
            decayedWeight: nextWeight,
            lastPickedAt: max(lastPickedAt, now)
        )
    }
}

/// Immutable O(1) quantized milli-weight lookup snapshot pushed to `SearchService` off main.
nonisolated struct AppRankingWeights: Equatable, Sendable {
    private let weightsByPath: [String: Int]

    static let empty = AppRankingWeights(weightsByPath: [:])

    init(weightsByPath: [String: Int] = [:]) {
        self.weightsByPath = weightsByPath
    }

    var isEmpty: Bool {
        weightsByPath.isEmpty
    }

    /// Returns quantized milli-weight for `bundlePath`, or `0` when unpicked or decayed to noise.
    func weight(for bundlePath: String) -> Int {
        weightsByPath[bundlePath] ?? 0
    }
}

/// Versioned local-only frecency snapshot validated strictly before trusting disk bytes.
nonisolated struct AppUsageSnapshot: Codable, Equatable, Sendable {
    /// Bounds, schema pin, and 30-day exponential decay parameters shared across store and matcher.
    enum Limit {
        static let currentVersion = 1
        static let fileName = "app_usage.json"
        /// Temp-file prefix used for atomic same-directory replacement via `WMPlatform.PrivateFileStore`.
        static let tempPrefix = ".app-usage-"
        static let bundlePathExtension = "app"
        static let maxBytes = 128 * 1024
        static let maxEntries = 500
        static let halfLifeDays = 30.0
        static let secondsPerDay = 86400.0
        static let halfLifeSeconds: TimeInterval = halfLifeDays * secondsPerDay
        static let decayBase = 0.5
        static let pickIncrement = 1.0
        /// Scales weights to integer milli-weights so background sorting avoids floating-point jitter.
        static let quantizationScale = 1000.0
        static let maxStoredWeight = 1_000_000.0
        static let minTimestamp = Date(timeIntervalSince1970: 0)
        /// Caps deserialized or recorded timestamps at 2100-01-01 UTC to bound skewed clocks and date formatting.
        static let maxTimestamp = Date(timeIntervalSince1970: 4_102_444_800)
        static let asciiPrintableMin: UInt32 = 0x20
        static let asciiDelete: UInt32 = 0x7F
        static let maxPathBytes = Int(PATH_MAX)
        /// Coalesces rapid repeated app launches into one background write while explicit resets flush immediately.
        static let saveCoalesceDelay: Duration = .seconds(5)
    }

    static let empty = AppUsageSnapshot(version: Limit.currentVersion, entries: [:])

    let version: Int
    let entries: [String: AppUsageEntry]

    /// True only when schema version, entry cap, bundle paths, and every usage entry are valid.
    var isValid: Bool {
        guard version == Limit.currentVersion, entries.count <= Limit.maxEntries else {
            return false
        }
        return entries.allSatisfy { path, entry in
            Self.isValidBundlePath(path) && entry.isValid
        }
    }

    /// Accepts only lexically clean absolute local `.app` bundle paths without control characters or trailing slashes.
    static func isValidBundlePath(_ path: String) -> Bool {
        // Check segments lexically rather than comparing `URL.standardizedFileURL`, which strips `/private`
        // only for existing entries under `/private/var` and would reject indexed sandbox bundles.
        guard !path.isEmpty,
              path.utf8.count <= Limit.maxPathBytes,
              !path.hasSuffix("/"),
              !path.contains("//"),
              !path.unicodeScalars.contains(where: { $0.value < Limit.asciiPrintableMin || $0.value == Limit.asciiDelete })
        else {
            return false
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.contains("."), !segments.contains("..") else {
            return false
        }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        return url.pathExtension.lowercased() == Limit.bundlePathExtension
            && url.isLocalAbsoluteFileURL
            && url.path == path
    }

    /// Encodes a validated snapshot deterministically within `Limit.maxBytes`.
    func encode() -> Data? {
        guard isValid else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self), data.count <= Limit.maxBytes else { return nil }
        return data
    }

    /// Fail-closed decode enforcing byte cap, schema version, path checks, and bounded numeric values.
    static func decode(from data: Data) -> AppUsageSnapshot? {
        guard data.count <= Limit.maxBytes,
              let snapshot = try? JSONDecoder().decode(AppUsageSnapshot.self, from: data),
              snapshot.isValid
        else { return nil }
        return snapshot
    }

    /// Records a SweetMX app pick at `now`, evicting weakest entries when entry count or byte budget overflows.
    func recordingPick(bundlePath: String, at now: Date) -> AppUsageSnapshot {
        guard Self.isValidBundlePath(bundlePath) else { return self }
        let boundedNow = min(max(now, Limit.minTimestamp), Limit.maxTimestamp)
        var updated = entries
        if let existing = updated[bundlePath] {
            updated[bundlePath] = existing.recordingPick(at: boundedNow)
        } else {
            updated[bundlePath] = AppUsageEntry(totalPicks: 1, decayedWeight: Limit.pickIncrement, lastPickedAt: boundedNow)
        }
        while updated.count > Limit.maxEntries,
              let victim = weakestEntryPath(in: updated, excluding: bundlePath, at: boundedNow)
        {
            updated.removeValue(forKey: victim)
        }
        var candidate = AppUsageSnapshot(version: Limit.currentVersion, entries: updated)
        while candidate.encode() == nil {
            guard let victim = weakestEntryPath(in: updated, excluding: bundlePath, at: boundedNow) else {
                return self
            }
            updated.removeValue(forKey: victim)
            candidate = AppUsageSnapshot(version: Limit.currentVersion, entries: updated)
        }
        return candidate
    }

    /// Drops one bundle path from history.
    func removing(bundlePath: String) -> AppUsageSnapshot {
        guard entries[bundlePath] != nil else { return self }
        var updated = entries
        updated.removeValue(forKey: bundlePath)
        return AppUsageSnapshot(version: Limit.currentVersion, entries: updated)
    }

    /// Removes entries missing from `validBundlePaths`; ignores empty sets so pre-scan startup preserves data.
    func pruning(keeping validBundlePaths: Set<String>) -> AppUsageSnapshot {
        guard !validBundlePaths.isEmpty, !entries.isEmpty else { return self }
        let filtered = entries.filter { validBundlePaths.contains($0.key) }
        guard filtered.count != entries.count else { return self }
        return AppUsageSnapshot(version: Limit.currentVersion, entries: filtered)
    }

    /// Builds an immutable O(1) lookup table for `SearchService` without retaining mutable model state.
    func rankingWeights(at now: Date) -> AppRankingWeights {
        guard !entries.isEmpty else { return .empty }
        var quantized: [String: Int] = [:]
        quantized.reserveCapacity(entries.count)
        for (path, entry) in entries {
            let scaled = (entry.effectiveWeight(at: now) * Limit.quantizationScale).rounded()
            let weight = Int(min(scaled, Limit.maxStoredWeight * Limit.quantizationScale))
            if weight > 0 {
                quantized[path] = weight
            }
        }
        return quantized.isEmpty ? .empty : AppRankingWeights(weightsByPath: quantized)
    }

    private func weakestEntryPath(
        in candidates: [String: AppUsageEntry],
        excluding keptPath: String,
        at now: Date
    ) -> String? {
        candidates
            .filter { $0.key != keptPath }
            .min { lhs, rhs in
                let leftWeight = lhs.value.effectiveWeight(at: now)
                let rightWeight = rhs.value.effectiveWeight(at: now)
                if leftWeight != rightWeight {
                    return leftWeight < rightWeight
                }
                if lhs.value.lastPickedAt != rhs.value.lastPickedAt {
                    return lhs.value.lastPickedAt < rhs.value.lastPickedAt
                }
                return lhs.key < rhs.key
            }?.key
    }
}
