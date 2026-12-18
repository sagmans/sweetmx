// Concurrent application search service with incremental prefix-refinement caching.
//
// Consumes `ApplicationIndexer` snapshots and `FuzzyMatcher` scoring off the main actor so
// launcher typing stays responsive and never stalls waiting for superseded searches to unwind.

import Foundation
import Synchronization

/// Represents a search result with a relevance score and match indices.
nonisolated struct SearchResult: Sendable {
    let application: ApplicationInfo
    let score: Int
    /// Character indices in `application.name` that matched the query (empty when only filename matched).
    let matchedIndices: [Int]
}

/// Searches run off the main actor so typing never waits on matching; the lock exists because the
/// refinement cache is shared by every in-flight search and a superseded one may still be unwinding
/// while its replacement starts.
final nonisolated class SearchService: @unchecked Sendable {
    /// Pre-sizes typical result arrays without over-allocating on broad single-letter queries.
    private static let initialResultsCapacity = 50

    private let indexer: ApplicationIndexer
    /// Guards `cachedQuery`, `cachedCandidates`, `cachedIndexerRevision`, and `cachedResetGeneration`.
    private let lock = NSLock()
    private var cachedQuery: FuzzyText?
    private var cachedCandidates: [ApplicationInfo] = []
    /// Index revision matching `cachedCandidates`; a change invalidates refinements even at equal count.
    private var cachedIndexerRevision: UInt64?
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

    /// Marks the cache stale for the next search instead of clearing it in place, so the caller never
    /// waits on a search that holds the lock.
    func resetCache() {
        resetGeneration.add(1, ordering: .releasing)
    }

    /// The cache is only valid inside `lock`; this unlocked variant lets a search that already holds
    /// the lock reset it without deadlocking on the non-recursive mutex.
    private func clearCache() {
        cachedQuery = nil
        cachedCandidates = []
        cachedIndexerRevision = nil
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
            clearCache()
            cachedResetGeneration = generation
        }
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            clearCache()
            return []
        }

        if isCancelled() {
            return []
        }

        let query = FuzzyText(trimmedQuery)
        let snapshot = indexer.snapshot
        let candidates: [ApplicationInfo]

        // A rename or move can change the candidate set without changing its size.
        if snapshot.revision != cachedIndexerRevision {
            cachedQuery = nil
            cachedCandidates = []
            cachedIndexerRevision = snapshot.revision
        }

        // Reuse cached candidates only when the prior match list was non-empty and the query extends it.
        if let cachedQuery, !cachedCandidates.isEmpty, query.hasPrefix(cachedQuery) {
            candidates = cachedCandidates
        } else {
            candidates = snapshot.applications
        }

        if isCancelled() {
            return []
        }

        var results: [SearchResult] = []
        results.reserveCapacity(min(candidates.count, Self.initialResultsCapacity))

        for app in candidates {
            if isCancelled() {
                return []
            }

            let displayMatch = FuzzyMatcher.matchWithIndices(query: query, candidate: app.searchableName)
            let filenameScore = app.searchableFilename.map {
                FuzzyMatcher.matchWithIndices(query: query, candidate: $0).score
            } ?? 0
            let score = max(displayMatch.score, filenameScore)

            if score > 0 {
                // Filename offsets do not address the localized string shown in the results list.
                results.append(SearchResult(application: app, score: score, matchedIndices: displayMatch.matchedIndices))
            }
        }

        if isCancelled() {
            return []
        }

        results.sort {
            if $0.score != $1.score {
                return $0.score > $1.score
            }
            // Deterministic tie-break when two apps score identically.
            return $0.application.isOrderedBefore($1.application)
        }

        // A reset during this search means the session it belonged to is over; its results must not
        // seed the next session's refinements.
        if resetGeneration.load(ordering: .acquiring) == generation {
            cachedQuery = query
            cachedCandidates = results.map(\.application)
        }

        return results
    }
}
