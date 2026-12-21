// Foundation-only case/diacritic folding and fzf-style fuzzy matching shared by app and clip search.
//
// Isolated from `SearchService` so `ApplicationIndexer`, `ClipSearchIndex`, and `ClipRowBuilder`
// share one scoring algorithm without pulling in `SearchService` or creating an indexer cycle.

import Foundation

/// Coarse match tier ensuring frecency only reorders comparable match qualities.
nonisolated enum MatchTier: UInt8, Comparable, Sendable {
    case none = 0
    case fuzzy = 1
    case interiorSubstring = 2
    case prefixOrWordStart = 3
    case exact = 4

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Result containing score, match tier, and matched character indices.
nonisolated struct FuzzyMatchResult: Sendable {
    /// Computed to avoid repeated static-initializer calls and ARC traffic across non-matching candidates.
    static var noMatch: FuzzyMatchResult {
        FuzzyMatchResult(score: 0, matchedIndices: [], tier: MatchTier.none)
    }

    let score: Int
    /// Zero-based grapheme (`Character`) indices in the original candidate string for UI highlighting.
    let matchedIndices: [Int]
    let tier: MatchTier

    init(score: Int, matchedIndices: [Int], tier: MatchTier? = nil) {
        self.score = score
        self.matchedIndices = matchedIndices
        self.tier = tier ?? (score > 0 ? .fuzzy : .none)
    }
}

/// Value types below cross the search and indexing queues, so they are nonisolated and Sendable.
/// Keep the original character positions when folding changes a name or clip.
nonisolated enum FuzzyText: Sendable {
    /// Fast byte representation for pure ASCII without carriage returns (offsets equal byte indices).
    case ascii(ContiguousArray<UInt8>)
    /// Folded Unicode characters paired with original grapheme indices when folding alters length or bytes.
    case unicode(ContiguousArray<Character>, sourceOffsets: ContiguousArray<Int>)

    private static let asciiLimit: UInt8 = 128
    private static let carriageReturn: UInt8 = 13
    /// Fixed POSIX locale prevents user locale rules from shifting ASCII folding or ranking.
    private static let foldingLocale = Locale(identifier: "en_US_POSIX")
    private static let dotlessI = "ı"
    private static let foldedI = "i"

    static func foldPOSIX(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: foldingLocale)
            .replacingOccurrences(of: dotlessI, with: foldedI)
    }

    init(_ text: String) {
        // CRLF is a single Swift character, so byte positions can differ even in ASCII text.
        if text.utf8.allSatisfy({ $0 < Self.asciiLimit && $0 != Self.carriageReturn }) {
            self = .ascii(ContiguousArray(text.lowercased().utf8))
            return
        }

        var characters: ContiguousArray<Character> = []
        var offsets: ContiguousArray<Int> = []
        for (index, character) in text.enumerated() {
            if let ascii = character.asciiValue {
                characters.append(Character(UnicodeScalar(FuzzyMatcher.asciiLowercase(ascii))))
                offsets.append(index)
                continue
            }
            // Find Turkish I variants across keyboard layouts without changing ASCII ranking by locale.
            let normalized = Self.foldPOSIX(String(character))
            for unit in normalized {
                characters.append(unit)
                offsets.append(index)
            }
        }
        self = .unicode(characters, sourceOffsets: offsets)
    }

    var characters: ContiguousArray<Character> {
        switch self {
        case let .ascii(bytes): ContiguousArray(bytes.map { Character(UnicodeScalar($0)) })
        case let .unicode(characters, _): characters
        }
    }

    /// Checks prefix equality on raw bytes when both sides are ASCII so refinement checks avoid expansion.
    func hasPrefix(_ prefix: Self) -> Bool {
        if case let .ascii(bytes) = self, case let .ascii(prefixBytes) = prefix {
            return bytes.starts(with: prefixBytes)
        }
        return characters.starts(with: prefix.characters)
    }
}

/// Use the same scoring for ASCII bytes and folded Unicode characters.
nonisolated enum FuzzyMatcher {
    private enum ASCII {
        static let upperA: UInt8 = 65
        static let upperZ: UInt8 = 90
        static let caseDelta: UInt8 = 32
        static let space: UInt8 = 32
        static let hyphen: UInt8 = 45
        static let underscore: UInt8 = 95
    }

    /// Scoring weights separating contiguous substrings far above scattered subsequences while
    /// rewarding word-boundary and start-of-string matches.
    private enum Weight {
        static let substringBase = 1_000_000
        static let characterMatch = 10
        static let consecutiveStep = 5
        static let startOfString = 20
        static let wordBoundary = 15
    }

    /// fzf-style fuzzy matching score.
    /// Returns `0` if `query` is not a subsequence of `candidate`.
    static func score(query: String, candidate: String) -> Int {
        matchWithIndices(query: query, candidate: candidate).score
    }

    /// fzf-style fuzzy matching with score and match indices.
    /// Returns score `0` and empty indices if `query` is not a subsequence of `candidate`.
    static func matchWithIndices(query: String, candidate: String) -> FuzzyMatchResult {
        matchWithIndices(query: FuzzyText(query), candidate: FuzzyText(candidate))
    }

    /// Evaluates score and match tier only, skipping `[Int]` index allocations for filename fallbacks.
    static func matchScoreAndTier(query: FuzzyText, candidate: FuzzyText) -> (score: Int, tier: MatchTier) {
        let result = match(query: query, candidate: candidate, collectIndices: false)
        return (result.score, result.tier)
    }

    /// Matches pre-folded values, rejecting non-ASCII queries against ASCII candidates up front
    /// because no non-ASCII character can match an ASCII byte.
    static func matchWithIndices(query: FuzzyText, candidate: FuzzyText) -> FuzzyMatchResult {
        match(query: query, candidate: candidate, collectIndices: true)
    }

    private static func match(
        query: FuzzyText,
        candidate: FuzzyText,
        collectIndices: Bool
    ) -> FuzzyMatchResult {
        if case let .ascii(candidateBytes) = candidate {
            switch query {
            case let .ascii(queryBytes):
                return matchUnits(
                    query: queryBytes,
                    candidate: candidateBytes,
                    normalize: asciiLowercase,
                    isBoundary: asciiWordBoundary,
                    collectIndices: collectIndices
                )
            case let .unicode(characters, _):
                return matchUnicodeQueryAgainstASCII(
                    characters: characters,
                    candidateBytes: candidateBytes,
                    collectIndices: collectIndices
                )
            }
        }

        let matched = matchUnits(
            query: query.characters,
            candidate: candidate.characters,
            normalize: { $0 },
            isBoundary: unicodeWordBoundaries.contains,
            collectIndices: collectIndices
        )
        guard collectIndices, case let .unicode(_, offsets) = candidate else { return matched }
        return FuzzyMatchResult(
            score: matched.score,
            matchedIndices: originalIndices(matched.matchedIndices, offsets: offsets),
            tier: matched.tier
        )
    }

    private static func matchUnicodeQueryAgainstASCII(
        characters: ContiguousArray<Character>,
        candidateBytes: ContiguousArray<UInt8>,
        collectIndices: Bool
    ) -> FuzzyMatchResult {
        let queryBytes = ContiguousArray(characters.compactMap(\.asciiValue))
        guard queryBytes.count == characters.count else {
            return .noMatch
        }
        return matchUnits(
            query: queryBytes,
            candidate: candidateBytes,
            normalize: asciiLowercase,
            isBoundary: asciiWordBoundary,
            collectIndices: collectIndices
        )
    }

    /// Maps folded positions back to the text the user sees. Several folded characters can come from
    /// one original character, which is highlighted once. Shared with clip search's compact folds so
    /// both report the same highlights.
    static func originalIndices(_ foldedIndices: [Int], offsets: ContiguousArray<some BinaryInteger>) -> [Int] {
        var result: [Int] = []
        for index in foldedIndices {
            let original = Int(offsets[index])
            if result.last != original {
                result.append(original)
            }
        }
        return result
    }

    /// Avoids re-folding and `Character` iteration on the hot ASCII byte path.
    /// - Parameters:
    ///   - queryBytes: Lowercased UTF-8 bytes of query
    ///   - candidateBytes: Lowercased UTF-8 bytes of candidate
    static func matchWithIndicesUTF8(
        queryBytes: ContiguousArray<UInt8>,
        candidateBytes: ContiguousArray<UInt8>
    ) -> FuzzyMatchResult {
        matchUnits(query: queryBytes, candidate: candidateBytes, normalize: asciiLowercase, isBoundary: asciiWordBoundary)
    }

    /// Shared with clip search's compact folds, so both score word starts the same way.
    /// Mirrors `asciiWordBoundary` for folded characters. An array: three equality checks are cheaper
    /// than hashing a `Character` at every matched position.
    static let unicodeWordBoundaries: [Character] = [" ", "-", "_"]

    fileprivate static func asciiLowercase(_ byte: UInt8) -> UInt8 {
        (byte >= ASCII.upperA && byte <= ASCII.upperZ) ? byte + ASCII.caseDelta : byte
    }

    private static func asciiWordBoundary(_ byte: UInt8) -> Bool {
        byte == ASCII.space || byte == ASCII.hyphen || byte == ASCII.underscore
    }

    /// Internal so clip search can match its compact cached folds with exactly this scoring.
    static func matchUnits<Unit: Equatable>(
        query: ContiguousArray<Unit>,
        candidate: ContiguousArray<Unit>,
        normalize: (Unit) -> Unit,
        isBoundary: (Unit) -> Bool,
        collectIndices: Bool = true
    ) -> FuzzyMatchResult {
        guard !query.isEmpty, query.count <= candidate.count else {
            return .noMatch
        }

        // PHASE 1: Try to find an exact contiguous substring match (case-insensitive).
        // This ensures queries like "[main]" match the exact substring rather than
        // scattered characters across the candidate.
        if let substringResult = findExactSubstring(
            query: query,
            candidate: candidate,
            normalize: normalize,
            isBoundary: isBoundary,
            collectIndices: collectIndices
        ) {
            return substringResult
        }

        // PHASE 2: Fall back to greedy subsequence matching.
        return fuzzySubsequenceMatch(
            query: query,
            candidate: candidate,
            normalize: normalize,
            isBoundary: isBoundary,
            collectIndices: collectIndices
        )
    }

    /// Finds the earliest exact contiguous substring match (case-insensitive).
    /// Returns nil if no exact substring match exists.
    private static func findExactSubstring<Unit: Equatable>(
        query: ContiguousArray<Unit>,
        candidate: ContiguousArray<Unit>,
        normalize: (Unit) -> Unit,
        isBoundary: (Unit) -> Bool,
        collectIndices: Bool
    ) -> FuzzyMatchResult? {
        let queryCount = query.count
        let searchLimit = candidate.count - queryCount

        outer: for startIdx in 0 ... searchLimit {
            for qIdx in 0 ..< queryCount {
                if normalize(query[qIdx]) != normalize(candidate[startIdx + qIdx]) {
                    continue outer
                }
            }

            var matchedIndices: [Int] = []
            if collectIndices {
                matchedIndices.reserveCapacity(queryCount)
                for i in 0 ..< queryCount {
                    matchedIndices.append(startIdx + i)
                }
            }

            // Large base score ensures contiguous substring matches always outrank scattered matches.
            var bonusScore = Weight.characterMatch * queryCount
            if queryCount > 1 {
                bonusScore += Weight.consecutiveStep * (queryCount - 1) * queryCount / 2
            }
            if startIdx == 0 {
                bonusScore += Weight.startOfString
            }
            if startIdx > 0, isBoundary(candidate[startIdx - 1]) {
                bonusScore += Weight.wordBoundary
            }

            let tier: MatchTier = if startIdx == 0 && queryCount == candidate.count {
                .exact
            } else if startIdx == 0 || isBoundary(candidate[startIdx - 1]) {
                .prefixOrWordStart
            } else {
                .interiorSubstring
            }

            return FuzzyMatchResult(score: Weight.substringBase + bonusScore, matchedIndices: matchedIndices, tier: tier)
        }

        return nil
    }

    /// Greedy left-to-right subsequence fallback trading optimal dynamic-programming alignment for
    /// predictable linear latency when no contiguous substring exists.
    private static func fuzzySubsequenceMatch<Unit: Equatable>(
        query: ContiguousArray<Unit>,
        candidate: ContiguousArray<Unit>,
        normalize: (Unit) -> Unit,
        isBoundary: (Unit) -> Bool,
        collectIndices: Bool
    ) -> FuzzyMatchResult {
        let queryCount = query.count
        let candidateCount = candidate.count
        var queryIdx = 0
        var candidateIdx = 0
        var score = 0
        var consecutiveMatches = 0
        var previousCharWasMatch = false

        while queryIdx < queryCount, candidateIdx < candidateCount {
            if normalize(query[queryIdx]) == normalize(candidate[candidateIdx]) {
                score += Weight.characterMatch

                if previousCharWasMatch {
                    consecutiveMatches += 1
                    score += Weight.consecutiveStep * consecutiveMatches
                } else {
                    consecutiveMatches = 0
                }

                if candidateIdx == 0 {
                    score += Weight.startOfString
                }
                if candidateIdx > 0, isBoundary(candidate[candidateIdx - 1]) {
                    score += Weight.wordBoundary
                }

                queryIdx += 1
                previousCharWasMatch = true
            } else {
                previousCharWasMatch = false
            }

            candidateIdx += 1
        }

        if queryIdx < queryCount {
            return .noMatch
        }

        let matchedIndices = collectIndices
            ? collectSubsequenceIndices(query: query, candidate: candidate, normalize: normalize)
            : []
        return FuzzyMatchResult(score: score, matchedIndices: matchedIndices, tier: .fuzzy)
    }

    /// Reconstructs greedy left-to-right indices only after a full match so non-matches allocate nothing.
    private static func collectSubsequenceIndices<Unit: Equatable>(
        query: ContiguousArray<Unit>,
        candidate: ContiguousArray<Unit>,
        normalize: (Unit) -> Unit
    ) -> [Int] {
        var matchedIndices: [Int] = []
        matchedIndices.reserveCapacity(query.count)
        var queryIdx = 0
        for candidateIdx in 0 ..< candidate.count where normalize(query[queryIdx]) == normalize(candidate[candidateIdx]) {
            matchedIndices.append(candidateIdx)
            queryIdx += 1
            if queryIdx == query.count {
                break
            }
        }
        return matchedIndices
    }
}
