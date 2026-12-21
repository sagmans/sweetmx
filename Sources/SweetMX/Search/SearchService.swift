// Concurrent application search service with incremental prefix-refinement caching.
//
// Consumes `ApplicationIndexer` snapshots and `FuzzyMatcher` scoring off the main actor so
// launcher typing stays responsive and never stalls waiting for superseded searches to unwind.

import Foundation
import Synchronization

/// Represents a search result with relevance score, tier, usage weight, and match indices.
nonisolated struct SearchResult: Sendable {
    let application: ApplicationInfo
    let score: Int
    /// Character indices in `application.name` that matched the query (empty when only filename matched).
    let matchedIndices: [Int]
    let tier: MatchTier
    let usageWeight: Int

    init(
        application: ApplicationInfo,
        score: Int,
        matchedIndices: [Int],
        tier: MatchTier? = nil,
        usageWeight: Int = 0
    ) {
        self.application = application
        self.score = score
        self.matchedIndices = matchedIndices
        self.tier = tier ?? (score > 0 ? .fuzzy : .none)
        self.usageWeight = usageWeight
    }
}

/// Match-position outcome computed by `SearchService` before the model attaches usage history.
nonisolated struct SearchMatchPosition: Equatable, Sendable {
    let query: String
    let tier: MatchTier
    let score: Int
    let rank: Int?
    let totalMatches: Int
}

/// Couples an indexed application with its quantized weight so matching avoids per-hit dictionary lookups.
private nonisolated struct WeightedCandidate {
    let application: ApplicationInfo
    let weight: Int
}

/// Holds both pre-weighted snapshot candidates and the latest prefix-refinement slice inside `SearchService.lock`.
private nonisolated struct CandidateCache {
    private var snapshotRevision: UInt64?
    private var weightsRevision: UInt64 = 0
    private var snapshotCandidates: [WeightedCandidate] = []
    private var query: FuzzyText?
    private var refinedCandidates: [WeightedCandidate] = []

    /// Drops the prefix-refinement slice on query reset while keeping pre-weighted snapshot entries warm.
    mutating func clearRefinement() {
        query = nil
        refinedCandidates = []
    }

    /// Returns either the narrowed prefix-refinement list or the full pre-weighted index snapshot.
    mutating func candidates(
        for nextQuery: FuzzyText,
        snapshot: (applications: [ApplicationInfo], revision: UInt64),
        weights: AppRankingWeights,
        currentWeightsRevision: UInt64
    ) -> [WeightedCandidate] {
        // A rename or move can change the candidate set without changing its size.
        if snapshot.revision != snapshotRevision {
            clearRefinement()
            snapshotCandidates = Self.buildWeighted(from: snapshot.applications, using: weights) { $0 }
            snapshotRevision = snapshot.revision
            weightsRevision = currentWeightsRevision
        } else if currentWeightsRevision != weightsRevision {
            snapshotCandidates = Self.buildWeighted(from: snapshot.applications, using: weights) { $0 }
            refinedCandidates = Self.buildWeighted(from: refinedCandidates, using: weights, application: \.application)
            weightsRevision = currentWeightsRevision
        }

        // Reuse refined candidates only when the prior match list was non-empty and the query extends it.
        if let query, !refinedCandidates.isEmpty, nextQuery.hasPrefix(query) {
            return refinedCandidates
        }
        return snapshotCandidates
    }

    mutating func storeRefinement(query nextQuery: FuzzyText, results: [SearchResult]) {
        query = nextQuery
        refinedCandidates = results.map { WeightedCandidate(application: $0.application, weight: $0.usageWeight) }
    }

    private static func buildWeighted<S: Sequence>(
        from items: S,
        using weights: AppRankingWeights,
        application: (S.Element) -> ApplicationInfo
    ) -> [WeightedCandidate] {
        if weights.isEmpty {
            return items.map { WeightedCandidate(application: application($0), weight: 0) }
        }
        return items.map {
            let app = application($0)
            return WeightedCandidate(application: app, weight: weights.weight(for: app.bundlePath))
        }
    }
}

/// Searches run off the main actor so typing never waits on matching; the lock exists because the
/// refinement cache is shared by every in-flight search and a superseded one may still be unwinding
/// while its replacement starts.
final nonisolated class SearchService: @unchecked Sendable {
    /// Pre-sizes typical result arrays without over-allocating on broad single-letter queries.
    private static let initialResultsCapacity = 50

    private let indexer: ApplicationIndexer
    /// Guards `cache`, `cachedResetGeneration`, `rankingWeights`, and `weightsRevision`.
    private let lock = NSLock()
    private var rankingWeights: AppRankingWeights = .empty
    private var weightsRevision: UInt64 = 0
    private var cache = CandidateCache()
    /// Bumped by `resetCache()` without the lock (`.releasing` paired with `.acquiring` loads). The
    /// main actor calls the reset, and taking the lock there would wait for a cancelled background
    /// search to reach its next cancellation check.
    private let resetGeneration = Atomic<UInt64>(0)
    /// The reset generation the cache was filled under; a different current value means it is stale.
    private var cachedResetGeneration: UInt64 = 0

    init(indexer: ApplicationIndexer) {
        self.indexer = indexer
    }

    /// Pairs the apps with the index revision, so callers that derive data from the list (the
    /// empty-query rows) know when their copy went stale.
    func applicationSnapshot() -> (applications: [ApplicationInfo], revision: UInt64) {
        indexer.snapshot
    }

    /// Returns indexed bundle paths only when every root finished without enumeration errors or truncation.
    func completeApplicationPaths() -> Set<String>? {
        guard let applications = indexer.completeApplicationsSnapshot else { return nil }
        return Set(applications.map(\.bundlePath))
    }

    /// Marks the cache stale for the next search instead of clearing it in place, so the caller never
    /// waits on a search that holds the lock.
    func resetCache() {
        resetGeneration.add(1, ordering: .releasing)
    }

    /// Replaces pre-resolved ranking weights without invalidating prefix-refinement candidates.
    func updateRankingWeights(_ weights: AppRankingWeights) {
        lock.withLock {
            rankingWeights = weights
            weightsRevision &+= 1
        }
    }

    /// Computes active-query match tier, score, and 1-based result rank on demand without reading disk.
    func matchPosition(query: String, bundlePath: String) -> SearchMatchPosition {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = trimmed.isEmpty ? [] : search(trimmed)
        let index = matches.firstIndex { $0.application.bundlePath == bundlePath }
        let matched = index.map { matches[$0] }
        return SearchMatchPosition(
            query: trimmed,
            tier: matched?.tier ?? .none,
            score: matched?.score ?? 0,
            rank: index.map { $0 + 1 },
            totalMatches: matches.count
        )
    }

    /// Search applications using fuzzy matching.
    /// - Parameter query: The search query
    /// - Returns: Sorted search results by relevance score (higher is better)
    func search(_ query: String) -> [SearchResult] {
        search(query) { false }
    }

    /// Searches applications with cooperative cancellation checked between candidates.
    /// Wraps the lock wait together with matching inside the signpost so contention appears in traces.
    func search(_ query: String, isCancelled: () -> Bool) -> [SearchResult] {
        let signpost = PerformanceSignposts.begin(PerformanceSignposts.Name.appSearch)
        defer { signpost.end() }
        return lock.withLock { searchLocked(query, isCancelled: isCancelled) }
    }

    private func searchLocked(_ query: String, isCancelled: () -> Bool) -> [SearchResult] {
        let generation = resetGeneration.load(ordering: .acquiring)
        if generation != cachedResetGeneration {
            cache.clearRefinement()
            cachedResetGeneration = generation
        }
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            cache.clearRefinement()
            return []
        }

        if isCancelled() {
            return []
        }

        let query = FuzzyText(trimmedQuery)
        let candidates = cache.candidates(
            for: query,
            snapshot: indexer.snapshot,
            weights: rankingWeights,
            currentWeightsRevision: weightsRevision
        )

        var results: [SearchResult] = []
        results.reserveCapacity(min(candidates.count, Self.initialResultsCapacity))

        for candidate in candidates {
            if isCancelled() {
                return []
            }
            if let result = Self.bestMatch(for: candidate, query: query) {
                results.append(result)
            }
        }

        if isCancelled() {
            return []
        }

        Self.sortResults(&results)

        // A reset during this search means the session it belonged to is over; its results must not
        // seed the next session's refinements.
        if resetGeneration.load(ordering: .acquiring) == generation {
            cache.storeRefinement(query: query, results: results)
        }

        return results
    }

    private static func bestMatch(
        for candidate: WeightedCandidate,
        query: FuzzyText
    ) -> SearchResult? {
        let application = candidate.application
        let displayMatch = FuzzyMatcher.matchWithIndices(query: query, candidate: application.searchableName)
        var bestTier = displayMatch.tier
        var score = displayMatch.score
        if let searchableFilename = application.searchableFilename {
            let filenameMatch = FuzzyMatcher.matchScoreAndTier(query: query, candidate: searchableFilename)
            if filenameMatch.tier > bestTier || (filenameMatch.tier == bestTier && filenameMatch.score > score) {
                bestTier = filenameMatch.tier
                score = filenameMatch.score
            }
        }

        guard score > 0 else { return nil }
        // Filename offsets do not address the localized string shown in the results list.
        return SearchResult(
            application: application,
            score: score,
            matchedIndices: displayMatch.matchedIndices,
            tier: bestTier,
            usageWeight: candidate.weight
        )
    }

    private static func sortResults(_ results: inout [SearchResult]) {
        results.sort {
            if $0.tier != $1.tier {
                return $0.tier > $1.tier
            }
            if $0.usageWeight != $1.usageWeight {
                return $0.usageWeight > $1.usageWeight
            }
            if $0.score != $1.score {
                return $0.score > $1.score
            }
            // Deterministic tie-break when two apps score identically.
            return $0.application.isOrderedBefore($1.application)
        }
    }
}
